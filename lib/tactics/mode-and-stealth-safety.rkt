#lang racket/base

;; =============================================================================
;; `lib/tactics/mode-and-stealth-safety.rkt`
;; Layer 4 Pure Tactical Mode-Toggle, Emergency Stealth Safety & Mobile Detector
;; Cloak/Escort Controller
;;
;; Layer Purity: L0 (`../sc2-game-constants.rkt`, `../sc2-common.rkt`),
;; L1 (`../perception/frame-perception.rkt`), and `../engine/arbiter.rkt`.
;; Zero imports of `bot-runtime.rkt`, `sc2-protobuf-ws.rkt`,
;; `priority-macro-brain.rkt`, `econ-ledger.rkt`, or `plan/*`.
;;
;; Encapsulates:
;;   - Section 12: Terran Supply Depot raise/lower hysteresis (with urgent
;;     friendly-transit multi-tag batch lower), Siege Tank auto-unsiege,
;;     Lurker auto-unburrow, and Widow Mine burrow/unburrow (`358f` dwell,
;;     `> 20.0t` visible/remembered enemy clear, & defense/army guard).
;;   - Section 12a: Pre-translation Emergency Mobile Detector Intercept
;;     (`Overseer 129`, `Observer 82`, unmorph `1912 -> 3745` / `1911 -> 3739`)
;;     and Emergency Terran OC Scanner Sweep (`399`) arbitrated through
;;     `arbiter-resolve!` so the wire codec blocks competing scout MOVE `16`
;;     and MULE `171` upfront with zero retroactive `raw-cmds` filtering.
;;   - Section 12b: Mobile Detector Army Escort (`plan-mobile-detector-army-escort`)
;;     and unified Phase-7 Cloak-Intercept, Home-Stealth & Multi-Base Observer
;;     Split Controller (`plan-mobile-detector-cloak-and-home-escort`).
;; =============================================================================

(require racket/list
         racket/math
         racket/set
         racket/flonum
         racket/string
         (only-in "../sc2-common.rkt"
                  safe-tile-coord)
         (only-in "../sc2-game-constants.rkt"
                  SC2-BUILD-COMPLETE-PROGRESS
                  SC2-SECONDS->FRAMES
                  sc2-canonical-order-ability
                  sc2-order-protection-class
                  sc2-canonical-unit-sym
                  sc2-canonical-structure-sym
                  sc2-supply-cost
                  sc2-unit-can-attack-air?
                  sc2-non-combat-or-summon-sym?
                  unit-role-lease?
                  unit-role-lease-expires-frame)
         (only-in "../perception/frame-perception.rkt"
                  frame-perception?
                  frame-perception-ally-queens
                  frame-perception-ally-detectors
                  frame-perception-ally-ths
                  frame-perception-enemy-detectors
                  frame-perception-enemy-cloaked-or-burrowed
                  fp-enemy-count)
         (only-in "../opponent-world-model.rkt"
                  owm-or-fp-enemy-count
                  opponent-world-model?
                  opponent-world-model-last-summary
                  opponent-world-summary?
                  opponent-world-summary-requires-detection?
                  owm-control-signals?
                  owm-control-signals-requires-detection?)
         (only-in "../engine/arbiter.rkt"
                  make-proposal-claim
                  make-proposal-energy
                  make-proposal
                  proposal-action
                  make-arbiter-budget-snapshot
                  make-arbiter-ledger
                  reset-arbiter-ledger!
                  arbiter-ledger?
                  arbiter-ledger-role-leases
                  arbiter-resolve!
                  arbiter-result-accepted-proposals
                  arbiter-result-override-signals))

(provide
 (struct-out mode-stealth-state)
 make-mode-stealth-state
 reset-mode-stealth-state!
 clear-mode-stealth-depot-cooldown!
 (struct-out ms-unit-info)
 (struct-out ms-directive)
 (struct-out mode-stealth-plan)
 friendly-unit-on-depot-footprint-info?
 friendly-unit-requesting-depot-transit-info?
 plan-mode-and-stealth-safety!
 plan-mobile-detector-army-escort
 plan-mobile-detector-cloak-and-home-escort
 MODE-STEALTH-MINE-DWELL-LOOPS
 MODE-STEALTH-MINE-EMERGENCY-UNBURROW-HP-FRAC
 mode-stealth-widow-mine-emergency-escape?
 mode-stealth-widow-mine-unburrow-allowed?
 ARCHON-MERGE-NONCOMBAT-SYMS
 ARCHON-MERGE-DEFENSIVE-BLDG-SYMS
 archon-merge-targetable-enemy-combat?
 templar-energy-allows-archon-merge?
 archon-merge-midpoint-safe?
 archon-merge-pair-safe?)

;; =============================================================================
;; Frozen Cross-Lane Struct Contracts (Loop 66 Section 2.2)
;; =============================================================================

(struct mode-stealth-state
  ([last-loop #:mutable]
   depot-toggle-cooldown   ;; mutable hasheqv: tag -> ready-loop
   mode-toggle-cooldown    ;; mutable hasheqv: tag -> ready-loop
   mine-clear-since-loop   ;; mutable hasheqv: tag -> clear-start-loop
   mine-last-type          ;; mutable hasheqv: tag -> 498|500
   scan-cell-cooldown      ;; mutable hash: (list cx cy) -> ready-loop
   fallback-ledger)        ;; arbiter-ledger used when #:arbiter-ledger is #f
  #:transparent)

;; Weak per-state side-table tracking first loop of blind 0-enemy visibility for Siege Tank
;; `tank-unsiege-clear` dwell (`>= 16f`), preserving frozen `mode-stealth-state` struct ABI.
(define tank-zero-enemy-clear-table (make-weak-hasheq))
;; W52-P1-4: Weak per-state side-table tracking last non-cloak tactical scan loop
;; (`>= 30s` cooldown), preserving frozen `mode-stealth-state` struct ABI.
(define non-cloak-scan-last-loop-table (make-weak-hasheq))
;; W59-P0-3A: Weak per-state side-table tracking recently-seen enemy positions (15s TTL)
;; so Widow Mine unburrow aligns strictly with `unit-mode-micro.rkt` (`>= 358f` dwell, `> 20.0t` clear).
(define mine-remembered-enemies-table (make-weak-hasheq))
;; W70-P0-1: Weak per-state side-table tracking 90.0s (2016f) remembered stealth/WarpPrism threat
;; timestamps `(vector last-frame wp-f stealth-unit-f stealth-bldg-f)` so detector escort holds across fog exits.
(define stealth-escort-memory-table (make-weak-hasheq))

(define (make-mode-stealth-state)
  (mode-stealth-state
   -1
   (make-hasheqv)
   (make-hasheqv)
   (make-hasheqv)
   (make-hasheqv)
   (make-hash)
   (make-arbiter-ledger)))

(define (reset-mode-stealth-state! st)
  (when (mode-stealth-state? st)
    (set-mode-stealth-state-last-loop! st -1)
    (hash-clear! (mode-stealth-state-depot-toggle-cooldown st))
    (hash-clear! (mode-stealth-state-mode-toggle-cooldown st))
    (hash-clear! (mode-stealth-state-mine-clear-since-loop st))
    (hash-clear! (mode-stealth-state-mine-last-type st))
    (hash-clear! (mode-stealth-state-scan-cell-cooldown st))
    (hash-remove! tank-zero-enemy-clear-table st)
    (hash-remove! non-cloak-scan-last-loop-table st)
    (hash-remove! mine-remembered-enemies-table st)
    (hash-remove! stealth-escort-memory-table st)
    (reset-arbiter-ledger! (mode-stealth-state-fallback-ledger st))))

(define (clear-mode-stealth-depot-cooldown! st [tag #f])
  (when (mode-stealth-state? st)
    (define ht (mode-stealth-state-depot-toggle-cooldown st))
    (cond
      [(not tag) (hash-clear! ht)]
      [(list? tag)
       (for ([t (in-list tag)])
         (hash-remove! ht t))]
      [else (hash-remove! ht tag)])))

;; Lightweight unit descriptor (ally or enemy)
(struct ms-unit-info
  (tag unit-type x y vx vy radius flying? burrowed? cloaked? detected?
   energy build-progress order-ability-id order-target-x order-target-y
   is-structure? is-worker? is-townhall? is-combat?)
  #:transparent)

;; Typed tactical mode/stealth directive translated 1:1 by wire codec:
;;   ability-id in '(556 558 390 2110 2095 2097 3745 3739 16 399)
;;   target-x/y = flonum or #f (point target for MOVE 16 / SCAN 399; #f for no-target toggles)
(struct ms-directive
  (ability-id unit-tags target-x target-y urgent? reason)
  #:transparent)

;; Pre-translation plan result so wire codec NEVER needs retroactive `(set! raw-cmds (filter-map ...))`!
(struct mode-stealth-plan
  (directives                 ;; (listof ms-directive?)
   claimed-detector-tags      ;; (seteqv of exact-integer?) -> block scout MOVE 16 upfront!
   claimed-scan-oc-tags       ;; (seteqv of exact-integer?) -> block MULE 171 upfront!
   claimed-mode-unit-tags     ;; (seteqv of exact-integer?) -> depots/tanks/lurkers/mines toggled
   uncovered-stealth-present? ;; boolean?
   arbiter-overrides)         ;; (listof override-signal?)
  #:transparent)

;; =============================================================================
;; Fast Flonum Geometry & Unit Classification Helpers
;; =============================================================================

(define-syntax-rule (to-fl x)
  (let ([v x])
    (if (flonum? v) v (exact->inexact v))))

(define (dist2d-fl ax ay bx by)
  (define dx (fl- ax bx))
  (define dy (fl- ay by))
  (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))

(define (clamp-fl v lo hi)
  (flmax lo (flmin hi v)))

(define MS-ACTIVE-SCAN-COVER-RADIUS 10.5) ; physics: inner detection core inside 13.0t Scanner Sweep
(define MS-SCAN-FOCUS-FIRE-RANGE 14.0)    ; physics: ground combat engagement radius around scanned DTs
(define MS-RAVEN-DT-ANCHOR-STANDOFF 8.0)  ; physics: 7-9t rear anchor behind Marines inside 11.0t Raven detection
(define MS-RAVEN-DT-ANCHOR-MIN 6.8)       ; physics: minimum safe Raven rear standoff vs DT raids
(define MS-RAVEN-DT-ANCHOR-MAX 9.2)       ; physics: maximum Raven anchor distance keeping DTs inside 11.0t detection
(define MS-RAVEN-MINERAL-BREACH-RADIUS 7.5) ; physics: cloaked threat distance inside mineral-line worker cluster needing close detection
(define MS-RAVEN-MINERAL-CLOSE-MAX 5.0)     ; physics: <= 5.0t direct Raven closure keeps entire 6-7t mineral line inside 11.0t detection
(define MS-RAVEN-MINERAL-CLOSE-TARGET 3.5)  ; physics: nominal 3.5t closure standoff over breached mineral line (0 AA)
(define MS-RAVEN-UNSEEN-ENEMY-CLEAR 10.0)   ; physics: no visible non-cloaked combat enemy within 10.0t implies unseen cloak damage
(define MS-WIDOW-MINE-DWELL-MIN-FRAMES 358) ; pro-data: 16.0s (358f) minimum burrowed Widow Mine dwell matching unit-mode-micro.rkt
(define MODE-STEALTH-MINE-DWELL-LOOPS MS-WIDOW-MINE-DWELL-MIN-FRAMES) ; pro-data: canonical 358f single-authority Widow Mine dwell
(define MODE-STEALTH-MINE-EMERGENCY-UNBURROW-HP-FRAC 0.25) ; physics: <25% HP reloading Widow Mine emergency unburrow exception
(define MS-WIDOW-MINE-UNBURROW-CLEAR-RADIUS 20.0) ; physics: >20.0t clear of visible & remembered enemies before Widow Mine unburrow
(define MS-WIDOW-MINE-MEMORY-TTL-FRAMES 336) ; physics: 15.0s (336f) remembered enemy combat memory window
(define MS-WIDOW-MINE-UNBURROW-ARMY-DIST 18.0) ; physics: >18.0t main army separation before loaded Widow Mine unburrows
(define MS-WIDOW-MINE-DEFENSE-STRUCT-TYPES '(24 23 25 19 47)) ; physics: Bunker, MissileTurret, SensorTower, SupplyDepot(raised/lowered)

;; Single-authority Widow Mine unburrow emergency escape & >= 358f dwell guard
(define (mode-stealth-widow-mine-emergency-escape? weapon-cooldown hp hp-max cloak-state)
  (and (> (exact->inexact weapon-cooldown) 0.0) ; physics: weapon on 29s Sentinel Missile reload cooldown
       (let* ([fhp (exact->inexact hp)]
              [fmhp (max 1.0 (exact->inexact hp-max))]) ; physics: >=1.0 max-HP divisor guard
         (or (< (/ fhp fmhp) MODE-STEALTH-MINE-EMERGENCY-UNBURROW-HP-FRAC)
             (and (= cloak-state 2) ; sc2-constant: CloakState 2 CloakedDetected
                  (< fhp (- fmhp 0.5))))))) ; physics: actively taking damage while detected

(define (mode-stealth-widow-mine-unburrow-allowed?
         state mine-tag cur-loop
         #:has-unit? [has-unit? #t]
         #:is-burrowed-mine? [burrowed? #t]
         #:weapon-cooldown [cd 0.0]
         #:hp [hp 90.0]
         #:hp-max [hp-max 90.0]
         #:cloak-state [cloak 0]
         #:require-loaded? [require-loaded? #f])
  (define mine-clr-ht (and (mode-stealth-state? state)
                           (mode-stealth-state-mine-clear-since-loop state)))
  (define cs (and (hash? mine-clr-ht) (hash-ref mine-clr-ht mine-tag #f)))
  (define dwell-ok?
    (and (or (not cs)
             (< cur-loop cs)
             (>= (- cur-loop cs) MODE-STEALTH-MINE-DWELL-LOOPS)) ; pro-data: >= 358f minimum dwell
         (or (not has-unit?)
             (not burrowed?)
             (and cs (>= (- cur-loop cs) MODE-STEALTH-MINE-DWELL-LOOPS))))) ; pro-data: >= 358f minimum dwell
  (if require-loaded?
      (and dwell-ok?
           (or (not has-unit?)
               (<= (exact->inexact cd) 0.0))) ; physics: 0.0 weapon cooldown = loaded Sentinel Missile
      (or dwell-ok?
          (and has-unit?
               (mode-stealth-widow-mine-emergency-escape? cd hp hp-max cloak)))))

;; Single-authority High Templar -> Archon merge energy & cocoon safety policy
(define ARCHON-MERGE-NONCOMBAT-SYMS
  '(larva egg cocoon
    overlord overlord-cocoon overlord-transport overlord-transport-cocoon
    overseer overseer-siege-mode
    observer observer-siege-mode
    warp-prism warp-prism-phasing medivac
    changeling changeling-zealot changeling-marine-shield changeling-marine
    changeling-zergling-wings changeling-zergling
    creep-tumor creep-tumor-burrowed creep-tumor-queen
    nydus-canal mule))

(define ARCHON-MERGE-DEFENSIVE-BLDG-SYMS
  '(photon-cannon spine-crawler spore-crawler bunker missile-turret planetary-fortress))

(define (archon-merge-targetable-enemy-combat? esym is-worker? is-structure? display-type cloak)
  (and (not (= display-type 4)) ; sc2-constant: DisplayType 4 Placeholder
       (not (= display-type 2)) ; sc2-constant: DisplayType 2 Snapshot
       (not (= cloak 1))        ; sc2-constant: CloakState 1 CloakedUndetected
       (not is-worker?)
       (not (memq esym ARCHON-MERGE-NONCOMBAT-SYMS))
       (or (not is-structure?)
           (memq esym ARCHON-MERGE-DEFENSIVE-BLDG-SYMS))))

(define (templar-energy-allows-archon-merge? usym energy has-visible-enemy-combat? visible-mutalisk-count)
  (cond
    [(not (eq? usym 'high-templar)) #t]
    [(>= visible-mutalisk-count 3) #t] ; pro-data: >= 3 Mutalisks emergency AA-Archon fusion override
    [(> (exact->inexact energy) 50.0) #f] ; sc2-constant: > 50.0e HT saves energy for Storm / Feedback
    [(and (>= (exact->inexact energy) 50.0) has-visible-enemy-combat?) #f] ; sc2-constant: 50.0e Feedback ready
    [else #t]))

(define (archon-merge-midpoint-safe? x1 y1 x2 y2 enemy-combat-descriptors visible-mutalisk-count)
  (define mx (fl* 0.5 (fl+ (to-fl x1) (to-fl x2))))
  (define my (fl* 0.5 (fl+ (to-fl y1) (to-fl y2))))
  (not (ormap (lambda (ed)
                (define ex (to-fl (vector-ref ed 0)))
                (define ey (to-fl (vector-ref ed 1)))
                (define esym (vector-ref ed 2))
                (define danger-r
                  (if (and (>= visible-mutalisk-count 3) (eq? esym 'mutalisk)) ; pro-data: >= 3 Mutalisks AA-Archon override
                      4.5  ; physics: 4.5t (> 3.0t Mutalisk glaive range) cocoon safety floor
                      8.5)) ; physics: 8.5t general combat cocoon safety standoff
                (fl<= (dist2d-fl mx my ex ey) danger-r))
              enemy-combat-descriptors)))

(define (archon-merge-pair-safe? usym1 en1 x1 y1 usym2 en2 x2 y2 enemy-combat-descriptors
                                 #:allow-excess-under-75e? [allow-excess? #f]
                                 #:psi-storm-researched? [psi-storm-researched? #t]
                                 #:allow-combat-merge-when-dry-or-pre-storm? [allow-combat-dry-or-pre-storm? #f])
  (define has-combat? (pair? enemy-combat-descriptors))
  (define muta-cnt
    (count (lambda (ed) (eq? (vector-ref ed 2) 'mutalisk))
           enemy-combat-descriptors))
  (define (ht-energy-ok? usym en)
    (cond
      [(not (eq? usym 'high-templar)) #t]
      [(>= muta-cnt 3) #t] ; pro-data: >= 3 Mutalisks emergency AA-Archon fusion override
      [(not psi-storm-researched?) #t]
      [(and allow-excess? (< (exact->inexact en) 75.0)) #t] ; sc2-constant: < 75.0e excess HT below Storm threshold
      [else (templar-energy-allows-archon-merge? usym en has-combat? muta-cnt)]))
  (define skip-combat-standoff?
    (and allow-combat-dry-or-pre-storm?
         (or (not psi-storm-researched?)
             (and (< (exact->inexact en1) 50.0) ; sc2-constant: < 50.0e dry Templars carry 0 usable spells in combat
                  (< (exact->inexact en2) 50.0)))))
  (and (ht-energy-ok? usym1 en1)
       (ht-energy-ok? usym2 en2)
       (or skip-combat-standoff?
           (archon-merge-midpoint-safe? x1 y1 x2 y2 enemy-combat-descriptors muta-cnt))))

;; Ground-attacking combat unit type IDs eligible for active-scan DT focus-fire lock
;; (never includes workers, structures, detectors, sieged/burrowed units, or weaponless casters).
(define MS-GROUND-DT-FOCUS-FIRE-TYPES
  '(48 51 50 49 53 484 692 52 691 74 311 83 73 110 107 688))

;; Visible enemy anti-air unit & structure type IDs for Raven rear-anchor standoff safety.
(define MS-ENEMY-AA-TYPES
  '(48 50 52 691 35 34 55 54 57 692 23 24
    74 78 80 86 79 141 75 77 10 66
    107 126 108 112 99))

(define (ms-active-raven-spell-order? ab)
  (and (exact-integer? ab) (memv ab '(3747 3753 1764 349)) #t))

(define (ms-hash-raven-active-spell? u)
  (and (hash? u)
       (or (ms-active-raven-spell-order? (hash-ref u 'order-ability-id 0))
           (and (memq (hash-ref u 'order-ability-sym #f)
                      '(interference-matrix anti-armor-missile auto-turret))
                #t)
           (let ([ords (hash-ref u 'orders '())])
             (and (list? ords) (pair? ords) (hash? (car ords))
                  (let ([o0 (car ords)])
                    (or (ms-active-raven-spell-order?
                         (hash-ref o0 'ability-id (lambda () (hash-ref o0 'ability_id 0))))
                        (and (memq (hash-ref o0 'ability-sym (lambda () (hash-ref o0 'ability #f)))
                                   '(interference-matrix anti-armor-missile auto-turret))
                             #t))))))))

;; Computes a safe defensive Raven anchor point from enemy cloaked threat(s):
;;   - Screened frontline approach (defenders screening in front of unbreached mineral line):
;;     holds 7-9t (8.0t nominal) behind defending Marines over the mineral line while keeping
;;     every local DT inside 11.0t detection (<= 10.0t).
;;   - Mineral-line breach / unscreened raid (DT <= 7.5t from mineral-line workers, OR zero
;;     screening defenders ahead of the mineral line): closes to <= 5.0t (0..3.5t nominal)
;;     directly over the threatened mineral line so moving DTs never slip outside 11.0t detection.
;; Always enforces >= 9.5t standoff from visible enemy anti-air threats.
;; Returns `(values tx ty rx ry close-mode?)`.
(define (compute-raven-dt-mineral-anchor-pt
         dt-x dt-y cluster-dt-pts defender-pts mineral-pts aa-pts fmin fmax)
  (define (pts-centroid pts)
    (let-values ([(sx sy n)
                  (for/fold ([sx 0.0] [sy 0.0] [n 0]) ([p (in-list pts)])
                    (values (fl+ sx (car p)) (fl+ sy (cdr p)) (add1 n)))])
      (if (= n 0)
          (values #f #f)
          (values (fl/ sx (exact->inexact n)) (fl/ sy (exact->inexact n))))))
  (define-values (dcx dcy) (pts-centroid defender-pts))
  (define-values (mcx mcy) (pts-centroid mineral-pts))
  (define d-min-cent (if (and mcx mcy) (dist2d-fl dt-x dt-y mcx mcy) +inf.0))
  (define d-def-cent (if (and dcx dcy) (dist2d-fl dt-x dt-y dcx dcy) +inf.0))
  (define min-worker-dist
    (if (null? mineral-pts)
        +inf.0
        (let ([check-dts (if (pair? cluster-dt-pts) cluster-dt-pts (list (cons dt-x dt-y)))])
          (for/fold ([md +inf.0]) ([dp (in-list check-dts)])
            (for/fold ([md2 md]) ([mp (in-list mineral-pts)])
              (flmin md2 (dist2d-fl (car dp) (cdr dp) (car mp) (cdr mp))))))))
  (define mineral-breach-close?
    (and (pair? mineral-pts)
         (or (fl<= min-worker-dist MS-RAVEN-MINERAL-BREACH-RADIUS)
             (null? defender-pts)
             (fl> d-def-cent d-min-cent))))
  (define-values (ref-x ref-y)
    (cond
      [(and mineral-breach-close? mcx mcy)
       (values mcx mcy)]
      [(and dcx dcy mcx mcy)
       (if (fl>= d-min-cent d-def-cent)
           (values (fl+ (fl* 0.65 mcx) (fl* 0.35 dcx))
                   (fl+ (fl* 0.65 mcy) (fl* 0.35 dcy)))
           (values dcx dcy))]
      [(and mcx mcy) (values mcx mcy)]
      [(and dcx dcy) (values dcx dcy)]
      [else (values (fl- dt-x 8.0) dt-y)]))
  (define vdx (fl- ref-x dt-x))
  (define vdy (fl- ref-y dt-y))
  (define vd (dist2d-fl dt-x dt-y ref-x ref-y))
  (define-values (rx ry)
    (if (fl> vd 0.1)
        (values (fl/ vdx vd) (fl/ vdy vd))
        (values -1.0 0.0)))
  (define eff-standoff
    (if mineral-breach-close?
        (flmin MS-RAVEN-MINERAL-CLOSE-TARGET vd)
        MS-RAVEN-DT-ANCHOR-STANDOFF))
  (define raw-tx (clamp-fl (fl+ dt-x (fl* eff-standoff rx)) fmin fmax))
  (define raw-ty (clamp-fl (fl+ dt-y (fl* eff-standoff ry)) fmin fmax))
  ;; Keep every local DT in `cluster-dt-pts` strictly inside 11.0t detection
  ;; (<= 7.5t in close mineral-line mode, <= 10.0t in rear-anchor mode).
  (define cluster-cover-lim (if mineral-breach-close? 7.5 10.0))
  (define-values (cx0 cy0)
    (if (> (length cluster-dt-pts) 1)
        (let-values ([(clx cly) (pts-centroid cluster-dt-pts)])
          (define max-dt-d
            (for/fold ([md 0.0]) ([p (in-list cluster-dt-pts)])
              (flmax md (dist2d-fl raw-tx raw-ty (car p) (cdr p)))))
          (if (and clx cly (fl> max-dt-d cluster-cover-lim))
              (let* ([pull (flmin 3.5 (fl- max-dt-d (fl- cluster-cover-lim 0.2)))]
                     [pdx (fl- clx raw-tx)]
                     [pdy (fl- cly raw-ty)]
                     [pd (flmax 0.1 (dist2d-fl raw-tx raw-ty clx cly))])
                (values (clamp-fl (fl+ raw-tx (fl* pull (fl/ pdx pd))) fmin fmax)
                        (clamp-fl (fl+ raw-ty (fl* pull (fl/ pdy pd))) fmin fmax)))
              (values raw-tx raw-ty)))
        (values raw-tx raw-ty)))
  ;; Maintain `>= 9.5t` standoff from visible enemy anti-air threats if any exist.
  (define-values (tx ty)
    (if (null? aa-pts)
        (values cx0 cy0)
        (let loop ([ax cx0] [ay cy0] [iter 0])
          (if (>= iter 4)
              (values ax ay)
              (let-values ([(px py moved?)
                            (for/fold ([sx 0.0] [sy 0.0] [mv? #f]) ([ap (in-list aa-pts)])
                              (define d (dist2d-fl ax ay (car ap) (cdr ap)))
                              (if (fl< d 9.5)
                                  (let* ([need (fl- 9.6 d)]
                                         [ad (flmax 0.05 d)]
                                         [vx (if (fl> d 0.05) (fl/ (fl- ax (car ap)) ad) rx)]
                                         [vy (if (fl> d 0.05) (fl/ (fl- ay (cdr ap)) ad) ry)])
                                    (values (fl+ sx (fl* need vx)) (fl+ sy (fl* need vy)) #t))
                                  (values sx sy mv?)))])
                (if (not moved?)
                    (values ax ay)
                    (loop (clamp-fl (fl+ ax px) fmin fmax)
                          (clamp-fl (fl+ ay py) fmin fmax)
                          (add1 iter))))))))
  (values tx ty rx ry mineral-breach-close?))

;; Fast-breach ground threats: Zergling(105), Baneling(9), Reaper(49), Hellion(53),
;; Hellbat(484), Adept(311), Zealot(73), DarkTemplar(76)
(define (fast-breach-type? ut)
  (or (memv ut '(105 9 49 53 484 311 73 76))
      (and (symbol? ut)
           (memq ut '(zergling baneling reaper hellion hellbat adept zealot dark-templar)))))

;; Creep Tumors (87, 137, 138) & ephemeral invulnerable shades/projectiles (801, 830, 733)
(define (non-combat-tumor-or-ephemeral? ut)
  (not (not (memv ut '(87 137 138 801 830 733)))))

;; Excluded from uncovered stealth threats: Creep Tumors (87, 137, 138) & Larva (151)
(define (stealth-ignored-type? ut)
  (not (not (memv ut '(87 137 138 151)))))

;; Ally detector unit types: Observer(82), ObserverSiege(1911), Overseer(129),
;; OverseerSiege(1912), Raven(56), MissileTurret(23), PhotonCannon(66), SporeCrawler(99)
(define (ally-detector-type? ut)
  (not (not (memv ut '(82 1911 129 1912 56 23 66 99)))))

(define (mobile-or-sieged-detector-type? ut)
  (not (not (memv ut '(129 82 56 1912 1911)))))

(define (active-raider-cloak-type? ut)
  (not (not (memv ut '(55 76 50)))))

;; W52-P1-4: Active cloaked/burrowed combat or blocking threats that justify immediate
;; emergency Scanner Sweep (399) at >= 50e without waiting on MULE-first OC reserve:
;; DarkTemplar(76), Banshee(55), Ghost(50), Lurker(502/503/912), WidowMine(498/500),
;; Observer(82/1911), burrowed combat/expansion-blocking Zerg (115/116/117/118/119/125/127/131/493/690),
;; or any cloaked combat unit (e.g. Mothership-cloaked army).
(define MS-ACTIVE-CLOAK-OR-BURROW-TYPES
  '(76 55 50 502 503 912 498 500 82 1911 115 116 117 118 119 125 127 131 493 690))

(define (active-cloak-or-burrow-combat-threat? se)
  (define ut (ms-unit-info-unit-type se))
  (and (not (stealth-ignored-type? ut))
       (not (ms-unit-info-detected? se))
       (or (and (memv ut MS-ACTIVE-CLOAK-OR-BURROW-TYPES) #t)
           (and (or (ms-unit-info-cloaked? se) (ms-unit-info-burrowed? se))
                (ms-unit-info-is-combat? se)))))

(define (order-ability-transit-or-build? ab)
  (and (exact-integer? ab)
       (> ab 0)
       (not (= ab 18))
       (or (memv ab '(16 23 295 296 298 299 1183 1184 3666 3667))
           (eq? (sc2-order-protection-class (sc2-canonical-order-ability ab))
                'build-structure))))

;; =============================================================================
;; Depot Footprint & Transit Helpers (`ms-unit-info` pure analogs)
;; =============================================================================

(define (friendly-unit-on-depot-footprint-info? dx dy self-infos)
  (define fdx (to-fl dx))
  (define fdy (to-fl dy))
  (for/or ([u (in-list self-infos)])
    (and (not (ms-unit-info-is-structure? u))
         (not (ms-unit-info-flying? u))
         (fl<= (flabs (fl- (to-fl (ms-unit-info-x u)) fdx)) 1.40)
         (fl<= (flabs (fl- (to-fl (ms-unit-info-y u)) fdy)) 1.40))))

(define (friendly-unit-requesting-depot-transit-info?
         dx dy self-infos
         [builder-worker-tags (seteqv)]
         [commanded-combat-tags (seteqv)])
  (define fdx (to-fl dx))
  (define fdy (to-fl dy))
  (define (worker-active-non-hold-transit? u ux uy)
    (define ab (ms-unit-info-order-ability-id u))
    (and (order-ability-transit-or-build? ab)
         (let ([tx0 (ms-unit-info-order-target-x u)]
               [ty0 (ms-unit-info-order-target-y u)])
           (if (and (real? tx0) (real? ty0)
                    (not (and (= tx0 0.0) (= ty0 0.0))))
               (let ([tx (to-fl tx0)]
                     [ty (to-fl ty0)])
                 (or (fl> (dist2d-fl ux uy tx ty) 2.0)
                     (fl< (fl+ (fl* (fl- tx fdx) (fl- ux fdx))
                               (fl* (fl- ty fdy) (fl- uy fdy)))
                          0.0)))
               #t))))
  (for/or ([u (in-list self-infos)])
    (and (not (ms-unit-info-is-structure? u))
         (not (ms-unit-info-flying? u))
         (let* ([ux (to-fl (ms-unit-info-x u))]
                [uy (to-fl (ms-unit-info-y u))]
                [utag (ms-unit-info-tag u)]
                [ab (ms-unit-info-order-ability-id u)]
                [has-ord? (and (exact-integer? ab) (> ab 0))])
           (and (fl<= (dist2d-fl ux uy fdx fdy) 4.2)
                (or (and (fl<= (flabs (fl- ux fdx)) 1.45)
                         (fl<= (flabs (fl- uy fdy)) 1.45))
                    (and (ms-unit-info-is-worker? u)
                         (or (and (set? builder-worker-tags) (set-member? builder-worker-tags utag))
                             (and has-ord?
                                  (eq? (sc2-order-protection-class (sc2-canonical-order-ability ab))
                                       'build-structure))
                             (worker-active-non-hold-transit? u ux uy)))
                    (and (or (and (set? commanded-combat-tags) (set-member? commanded-combat-tags utag))
                             has-ord?)
                         (or (not has-ord?)
                             (not (= ab 18))))))))))

;; =============================================================================
;; Main Pre-Translation Planner (`plan-mode-and-stealth-safety!`)
;; =============================================================================

(define (plan-mode-and-stealth-safety!
         st
         #:loop cur-loop
         #:self-units self-infos                     ;; (listof ms-unit-info?)
         #:enemy-units enemy-infos                   ;; (listof ms-unit-info?)
         #:explicit-combat-tags [explicit-tags (seteqv)]
         #:explicit-scan-oc-tags [explicit-scan-ocs (seteqv)]
         #:explicit-depot-tags [explicit-depot-tags (seteqv)]
         #:role-leases [role-leases (hasheqv)]
         #:arbiter-ledger [ledger #f]
         #:depot-cooldown-ht [depot-cd-ht #f]        ;; optional shared hasheqv for legacy SC2-DEPOT-TOGGLE-COOLDOWN sync
         #:map-min-coord [map-min 2.0]
         #:map-max-coord [map-max 198.0]
         #:active-scan-pts [active-scan-pts '()]
         #:emitted-scan-pts [emitted-scan-pts '()]
         #:builder-worker-tags [builder-worker-tags (seteqv)]
         #:already-heading-pts [initial-heading-pts '()]
         #:uphill-reserve-oc-tag [uphill-reserve-oc-tag #f]
         #:avail-min [avail-min 0]
         #:non-cloak-scan-cooldown [non-cloak-scan-cooldown 672]) ; pro-data: >=30.0s (672f) non-cloak tactical scan cooldown
  (define fmin (to-fl map-min))
  (define fmax (to-fl map-max))
  (define prev-loop (mode-stealth-state-last-loop st))
  (when (and (>= prev-loop 0)
             (or (< cur-loop prev-loop)
                 (and (<= cur-loop 8) (> prev-loop 8))))
    (reset-mode-stealth-state! st)
    (when (and (hash? depot-cd-ht)
               (not (eq? depot-cd-ht (mode-stealth-state-depot-toggle-cooldown st))))
      (hash-clear! depot-cd-ht)))
  (set-mode-stealth-state-last-loop! st cur-loop)

  (define eff-depot-cd
    (if (hash? depot-cd-ht)
        depot-cd-ht
        (mode-stealth-state-depot-toggle-cooldown st)))
  (define mode-cd (mode-stealth-state-mode-toggle-cooldown st))
  (define mine-clear-since (mode-stealth-state-mine-clear-since-loop st))
  (define mine-last-type (mode-stealth-state-mine-last-type st))
  (define scan-cell-cd (mode-stealth-state-scan-cell-cooldown st))
  (define mine-rem-enemies
    (hash-ref! mine-remembered-enemies-table st make-hasheqv))
  (for ([k (in-list (hash-keys mine-rem-enemies))])
    (define rec (hash-ref mine-rem-enemies k #f))
    (when (or (not (vector? rec))
              (< cur-loop (vector-ref rec 2))
              (> (- cur-loop (vector-ref rec 2)) MS-WIDOW-MINE-MEMORY-TTL-FRAMES))
      (hash-remove! mine-rem-enemies k)))

  ;; Single-pass partition of `self-infos`
  (define self-mode-units '())
  (define self-ground-nonstruct '())
  (define workers '())
  (define townhalls '())
  (define mine-def-structs '())
  (define combat-units '())
  (define ally-detectors '())
  (define mobile-or-sieged-detectors '())
  (define ally-ravens '())
  (define ready-scan-ocs '())
  (for ([u (in-list self-infos)])
    (define ut (ms-unit-info-unit-type u))
    (define complete? (fl>= (to-fl (ms-unit-info-build-progress u)) SC2-BUILD-COMPLETE-PROGRESS))
    (when (and (not (ms-unit-info-is-structure? u))
               (not (ms-unit-info-flying? u)))
      (set! self-ground-nonstruct (cons u self-ground-nonstruct)))
    (when (memv ut '(19 47 32 503 498 500))
      (set! self-mode-units (cons u self-mode-units)))
    (when (ms-unit-info-is-worker? u)
      (set! workers (cons u workers)))
    (when (ms-unit-info-is-townhall? u)
      (set! townhalls (cons u townhalls)))
    (when (memv ut MS-WIDOW-MINE-DEFENSE-STRUCT-TYPES)
      (set! mine-def-structs (cons u mine-def-structs)))
    (when (ms-unit-info-is-combat? u)
      (set! combat-units (cons u combat-units)))
    (when (and complete? (ally-detector-type? ut))
      (set! ally-detectors (cons u ally-detectors))
      (when (mobile-or-sieged-detector-type? ut)
        (set! mobile-or-sieged-detectors (cons u mobile-or-sieged-detectors)))
      (when (= ut 56)
        (set! ally-ravens (cons u ally-ravens))))
    (when (and (= ut 132)
               complete?
               (not (ms-unit-info-flying? u))
               (fl>= (to-fl (ms-unit-info-energy u)) 50.0)
               (not (set-member? explicit-scan-ocs (ms-unit-info-tag u))))
      (set! ready-scan-ocs (cons u ready-scan-ocs))))

  ;; Single-pass partition of `enemy-infos`
  (define enemy-ground-units '())
  (define enemy-fast-breach-units '())
  (define raw-stealth-candidates '())
  (define enemy-dts '())
  (define enemy-aa-pts-ms '())
  (define has-active-scans? (pair? active-scan-pts))
  (define scanned-dt-enemies '())
  (for ([e (in-list enemy-infos)])
    (define et (ms-unit-info-unit-type e))
    (when (and (not (non-combat-tumor-or-ephemeral? et))
               (or (ms-unit-info-is-combat? e) (not (ms-unit-info-is-structure? e))))
      (hash-set! mine-rem-enemies (ms-unit-info-tag e)
                 (vector (to-fl (ms-unit-info-x e)) (to-fl (ms-unit-info-y e)) cur-loop)))
    (when (and (not (ms-unit-info-flying? e))
               (not (non-combat-tumor-or-ephemeral? et)))
      (set! enemy-ground-units (cons e enemy-ground-units))
      (when (fast-breach-type? et)
        (set! enemy-fast-breach-units (cons e enemy-fast-breach-units))))
    (when (memv et MS-ENEMY-AA-TYPES)
      (set! enemy-aa-pts-ms (cons (cons (to-fl (ms-unit-info-x e)) (to-fl (ms-unit-info-y e)))
                                  enemy-aa-pts-ms)))
    (when (= et 76)
      (set! enemy-dts (cons e enemy-dts))
      (when (and has-active-scans?
                 (let ([ex (to-fl (ms-unit-info-x e))]
                       [ey (to-fl (ms-unit-info-y e))])
                   (for/or ([pt (in-list active-scan-pts)])
                     (fl<= (dist2d-fl ex ey (to-fl (car pt)) (to-fl (cdr pt)))
                           MS-ACTIVE-SCAN-COVER-RADIUS))))
        (set! scanned-dt-enemies (cons e scanned-dt-enemies))))
    (when (and (not (stealth-ignored-type? et))
               (or (and (ms-unit-info-cloaked? e) (not (ms-unit-info-detected? e)))
                   (and (ms-unit-info-burrowed? e) (not (ms-unit-info-detected? e)))))
      (set! raw-stealth-candidates (cons e raw-stealth-candidates))))

  ;; Filter stealth candidates: enemies already inside an active Scanner Sweep (`<= 10.5t`)
  ;; are revealed/covered; cloaked & undetected outside active scans is uncovered;
  ;; burrowed & undetected is uncovered unless within <= 10.5t (110.25 dist^2) of an ally detector.
  (define uncovered-stealth-enemies
    (if (null? raw-stealth-candidates)
        '()
        (filter
         (lambda (e)
           (define ex (to-fl (ms-unit-info-x e)))
           (define ey (to-fl (ms-unit-info-y e)))
           (define covered-by-active-scan?
             (and has-active-scans?
                  (for/or ([pt (in-list active-scan-pts)])
                    (fl<= (dist2d-fl ex ey (to-fl (car pt)) (to-fl (cdr pt)))
                          MS-ACTIVE-SCAN-COVER-RADIUS))))
           (cond
             [covered-by-active-scan? #f]
             [(and (ms-unit-info-cloaked? e) (not (ms-unit-info-detected? e))) #t]
             [else
              (not (for/or ([d (in-list ally-detectors)])
                     (define dx (fl- ex (to-fl (ms-unit-info-x d))))
                     (define dy (fl- ey (to-fl (ms-unit-info-y d))))
                     (and (fl<= (flabs dx) 10.5)
                          (fl<= (flabs dy) 10.5)
                          (fl<= (fl+ (fl* dx dx) (fl* dy dy)) 110.25))))]))
         raw-stealth-candidates)))
  (define uncovered-stealth-present? (pair? uncovered-stealth-enemies))

  ;; Loop 89B (`sc2-rmp-h06`): Track active/pending Scanner Sweeps and blind 0-enemy dwell
  ;; (`>= 16f`, reset on visible enemy, scan, or frame rewind) so uphill Scans never trigger
  ;; frame-1 Siege Tank `tank-unsiege-clear (390)`!
  (define scan-active-or-pending?
    (or (and (set? explicit-scan-ocs) (not (set-empty? explicit-scan-ocs)))
        (pair? emitted-scan-pts)
        has-active-scans?))
  (define blind-zero-enemy-dwell-ok?
    (cond
      [(or (pair? enemy-infos) scan-active-or-pending?)
       (hash-remove! tank-zero-enemy-clear-table st)
       (not scan-active-or-pending?)]
      [else
       (define clear-start (hash-ref tank-zero-enemy-clear-table st #f))
       (cond
         [(not clear-start)
          (hash-set! tank-zero-enemy-clear-table st cur-loop)
          #f]
         [else
          (>= (- cur-loop clear-start) 16)])]))

  (define need-raven-dt-anchor? (and (pair? ally-ravens) (pair? enemy-dts)))
  ;; Early-exit fast path: zero mode-toggleable units, zero uncovered stealth,
  ;; zero active-scan DT targets, and zero defensive Raven-vs-DT anchoring needed!
  (if (and (null? self-mode-units)
           (not uncovered-stealth-present?)
           (null? scanned-dt-enemies)
           (not need-raven-dt-anchor?))
      (mode-stealth-plan '() (seteqv) (seteqv) (seteqv) #f '())
      (let ()
        (define directives-rev '())
        (define mode-tags-acc (mutable-seteqv))
        (define det-tags-acc (mutable-seteqv))
        (define scan-oc-tags-acc (mutable-seteqv))

        ;; ---------------------------------------------------------------------
        ;; Section 12: Depot Hysteresis, Siege Tank Unsiege, Lurker Unburrow,
        ;;             and Widow Mine Burrow/Unburrow
        ;; ---------------------------------------------------------------------
        (define depot-lower-tags '())
        (define depot-lower-urgent? #f)
        (for ([u (in-list (reverse self-mode-units))])
          (define prog (to-fl (ms-unit-info-build-progress u)))
          (define ord-ab (ms-unit-info-order-ability-id u))
          (define idle? (or (not (exact-integer? ord-ab)) (<= ord-ab 0)))
          (when (and (fl>= prog SC2-BUILD-COMPLETE-PROGRESS) idle?)
            (define ut (ms-unit-info-unit-type u))
            (define utag (ms-unit-info-tag u))
            (define ux (to-fl (ms-unit-info-x u)))
            (define uy (to-fl (ms-unit-info-y u)))
            ;; (a) Supply Depot raised(19) / lowered(47)
            (when (and (or (= ut 19) (= ut 47))
                       (not (set-member? explicit-depot-tags utag))
                       (not (set-member? explicit-tags utag))
                       (>= cur-loop (hash-ref eff-depot-cd utag 0)))
              (define min-ground-enemy-dist
                (for/fold ([best +inf.0]) ([e (in-list enemy-ground-units)])
                  (flmin best (dist2d-fl ux uy (to-fl (ms-unit-info-x e)) (to-fl (ms-unit-info-y e))))))
              (define fast-breach-near?
                (for/or ([e (in-list enemy-fast-breach-units)])
                  (fl<= (dist2d-fl ux uy (to-fl (ms-unit-info-x e)) (to-fl (ms-unit-info-y e))) 17.0)))
              (define depot-raise-dist (if fast-breach-near? 16.0 14.0))
              (define depot-lower-clear-dist (if fast-breach-near? 17.5 15.5))
              (define friendly-on-footprint?
                (friendly-unit-on-depot-footprint-info? ux uy self-ground-nonstruct))
              (define friendly-transit?
                (friendly-unit-requesting-depot-transit-info?
                 ux uy self-ground-nonstruct builder-worker-tags explicit-tags))
              (cond
                [(and (= ut 19)
                      (fl> min-ground-enemy-dist depot-lower-clear-dist))
                 (hash-set! eff-depot-cd utag (+ cur-loop (if friendly-transit? 36 44)))
                 (set-add! mode-tags-acc utag)
                 (set! depot-lower-tags (cons utag depot-lower-tags))
                 (when friendly-transit?
                   (set! depot-lower-urgent? #t))]
                [(and (= ut 47)
                      (fl<= min-ground-enemy-dist depot-raise-dist)
                      (not friendly-on-footprint?)
                      (or (fl<= min-ground-enemy-dist 5.5) (not friendly-transit?)))
                 (hash-set! eff-depot-cd utag (+ cur-loop (if (fl<= min-ground-enemy-dist 5.5) 40 44)))
                 (set-add! mode-tags-acc utag)
                 (set! directives-rev
                       (cons (ms-directive 558 (list utag) #f #f #f 'depot-raise-enemy-near)
                             directives-rev))]))
            ;; (b) Siege Tank sieged (32 -> 390 unsiege when no enemy <= 15.5t;
            ;;     suppressed while any Scanner Sweep is active/pending and requires
            ;;     >= 16f blind 0-enemy dwell before auto-unsiege)
            (when (and (= ut 32)
                       (not (set-member? explicit-tags utag))
                       (>= cur-loop (hash-ref mode-cd utag -1))
                       (not scan-active-or-pending?)
                       blind-zero-enemy-dwell-ok?)
              (define enemy-in-siege-range?
                (for/or ([e (in-list enemy-infos)])
                  (fl<= (dist2d-fl ux uy (to-fl (ms-unit-info-x e)) (to-fl (ms-unit-info-y e))) 15.5)))
              (unless enemy-in-siege-range?
                (hash-set! mode-cd utag (+ cur-loop 44))
                (set-add! mode-tags-acc utag)
                (set! directives-rev
                      (cons (ms-directive 390 (list utag) #f #f #f 'tank-unsiege-clear)
                            directives-rev))))
            ;; (c) Lurker burrowed (503 -> 2110 unburrow when no ground enemy <= 12.5t)
            (when (and (= ut 503)
                       (not (set-member? explicit-tags utag))
                       (>= cur-loop (hash-ref mode-cd utag -1)))
              (define ground-enemy-in-range?
                (for/or ([e (in-list enemy-ground-units)])
                  (fl<= (dist2d-fl ux uy (to-fl (ms-unit-info-x e)) (to-fl (ms-unit-info-y e))) 12.5)))
              (unless ground-enemy-in-range?
                (hash-set! mode-cd utag (+ cur-loop 44))
                (set-add! mode-tags-acc utag)
                (set! directives-rev
                      (cons (ms-directive 2110 (list utag) #f #f #f 'lurker-unburrow-clear)
                            directives-rev))))
            ;; (d) W59-P0-3A: Widow Mine (498 -> 2095 burrow <= 11.0t; 500 -> 2097 unburrow
            ;;     strictly aligned with `unit-mode-micro.rkt`: >= 358f dwell, > 20.0t clear of
            ;;     both visible and 15s remembered enemies, not defending TH/choke, army > 18.0t)
            (when (or (= ut 498) (= ut 500))
              (define prev-mt (hash-ref mine-last-type utag #f))
              (hash-set! mine-last-type utag ut)
              (define min-enemy-dist
                (for/fold ([best +inf.0]) ([e (in-list enemy-infos)])
                  (flmin best (dist2d-fl ux uy (to-fl (ms-unit-info-x e)) (to-fl (ms-unit-info-y e))))))
              (define min-rem-enemy-dist
                (for/fold ([best +inf.0]) ([rec (in-hash-values mine-rem-enemies)])
                  (flmin best (dist2d-fl ux uy (vector-ref rec 0) (vector-ref rec 1)))))
              (when (and (= ut 500)
                         (or (fl<= min-enemy-dist MS-WIDOW-MINE-UNBURROW-CLEAR-RADIUS)
                             (not (hash-has-key? mine-clear-since utag))))
                (hash-set! mine-clear-since utag cur-loop))
              (cond
                [(and (= ut 498)
                      (not (set-member? explicit-tags utag))
                      (>= cur-loop (hash-ref mode-cd utag -1))
                      (fl<= min-enemy-dist 11.0)) ; physics: <=11.0t enemy proximity burrow safety net
                 (hash-set! mode-cd utag (+ cur-loop 44)) ; physics: 44f mode toggle cooldown
                 (hash-set! mine-clear-since utag cur-loop)
                 (set-add! mode-tags-acc utag)
                 (set! directives-rev
                       (cons (ms-directive 2095 (list utag) #f #f #f 'widow-mine-burrow-enemy-near)
                             directives-rev))]
                [(and (= ut 500)
                      (not (set-member? explicit-tags utag))
                      (>= cur-loop (hash-ref mode-cd utag -1))
                      (fl> min-enemy-dist MS-WIDOW-MINE-UNBURROW-CLEAR-RADIUS)
                      (fl> min-rem-enemy-dist MS-WIDOW-MINE-UNBURROW-CLEAR-RADIUS))
                 (define clear-since (hash-ref mine-clear-since utag #f))
                 (define clear-duration-ok?
                   (and clear-since
                        (>= (- cur-loop clear-since) MS-WIDOW-MINE-DWELL-MIN-FRAMES)))
                 (define defending-position?
                   (or (for/or ([th (in-list townhalls)])
                         (fl<= (dist2d-fl ux uy (to-fl (ms-unit-info-x th)) (to-fl (ms-unit-info-y th))) 12.0)) ; physics: <=12.0t TH mineral-line defense
                       (for/or ([ds (in-list mine-def-structs)])
                         (fl<= (dist2d-fl ux uy (to-fl (ms-unit-info-x ds)) (to-fl (ms-unit-info-y ds))) 7.5)))) ; physics: <=7.5t defensive choke structure
                 (define-values (asx asy acnt)
                   (for/fold ([sx 0.0] [sy 0.0] [n 0]) ([cu (in-list combat-units)])
                     (define cut (ms-unit-info-unit-type cu))
                     (if (or (= cut 498) (= cut 500))
                         (values sx sy n)
                         (values (fl+ sx (to-fl (ms-unit-info-x cu)))
                                 (fl+ sy (to-fl (ms-unit-info-y cu)))
                                 (+ n 1)))))
                 (define army-far-or-absent?
                   (or (= acnt 0)
                       (fl> (dist2d-fl ux uy
                                       (fl/ asx (exact->inexact acnt))
                                       (fl/ asy (exact->inexact acnt)))
                            MS-WIDOW-MINE-UNBURROW-ARMY-DIST)))
                 (when (and clear-duration-ok? (not defending-position?) army-far-or-absent?)
                   (hash-set! mode-cd utag (+ cur-loop 44)) ; physics: 44f mode toggle cooldown
                   (hash-remove! mine-clear-since utag)
                   (set-add! mode-tags-acc utag)
                   (set! directives-rev
                         (cons (ms-directive 2097 (list utag) #f #f #f 'widow-mine-unburrow-clear)
                               directives-rev)))]))))

        ;; Emit batched multi-tag Supply Depot lower (`556`) once per step
        (when (pair? depot-lower-tags)
          (set! directives-rev
                (cons (ms-directive 556
                                    (reverse depot-lower-tags)
                                    #f #f
                                    depot-lower-urgent?
                                    (if depot-lower-urgent?
                                        'depot-lower-urgent-transit
                                        'depot-lower-clear))
                      directives-rev)))

        ;; ---------------------------------------------------------------------
        ;; Section 12a: Pre-Translation Emergency Detector Intercept & Terran
        ;;              OC Scanner Sweep (`399`) via `arbiter-resolve!`
        ;; ---------------------------------------------------------------------
        (define arbiter-overrides '())
        (when uncovered-stealth-present?
          (define det-proposals-rev '())
          (define scan-proposals '())
          (define pending-scan-cell-key #f)

          ;; (12a-i) Emergency Mobile Detector Intercept (`prio 960`, `'detector-escort`)
          (when (pair? mobile-or-sieged-detectors)
            (define already-heading-pts
              (for/fold ([pts initial-heading-pts]) ([d (in-list mobile-or-sieged-detectors)])
                (define dtag (ms-unit-info-tag d))
                (define ab (ms-unit-info-order-ability-id d))
                (define otx (ms-unit-info-order-target-x d))
                (define oty (ms-unit-info-order-target-y d))
                (if (and (set-member? explicit-tags dtag)
                         (eqv? ab 16)
                         (real? otx) (real? oty)
                         (not (and (= otx 0.0) (= oty 0.0))))
                    (cons (cons (to-fl otx) (to-fl oty)) pts)
                    pts)))
            (define assigned-det-tags (mutable-seteqv))
            (for ([d (in-list mobile-or-sieged-detectors)])
              (define dt (ms-unit-info-tag d))
              (when (set-member? explicit-tags dt)
                (set-add! assigned-det-tags dt)))

            (define (stealth-priority-dist se)
              (define ex (to-fl (ms-unit-info-x se)))
              (define ey (to-fl (ms-unit-info-y se)))
              (define th-d
                (for/fold ([best +inf.0]) ([th (in-list townhalls)])
                  (flmin best (dist2d-fl ex ey (to-fl (ms-unit-info-x th)) (to-fl (ms-unit-info-y th))))))
              (define army-d
                (for/fold ([best +inf.0]) ([cu (in-list combat-units)])
                  (flmin best (dist2d-fl ex ey (to-fl (ms-unit-info-x cu)) (to-fl (ms-unit-info-y cu))))))
              (define worker-d
                (for/fold ([best +inf.0]) ([w (in-list workers)])
                  (flmin best (dist2d-fl ex ey (to-fl (ms-unit-info-x w)) (to-fl (ms-unit-info-y w))))))
              (define se-ut (ms-unit-info-unit-type se))
              (define active-cloak-on-workers?
                (and (active-raider-cloak-type? se-ut)
                     (fl<= worker-d 12.0)))
              (fl- (flmin th-d (flmin army-d worker-d))
                   (cond
                     [active-cloak-on-workers? 10.0]
                     [(= se-ut 500) 4.0]
                     [else 0.0])))

            (define sorted-stealth
              (sort uncovered-stealth-enemies fl< #:key stealth-priority-dist))

            (for ([se (in-list sorted-stealth)])
              (define ex (to-fl (ms-unit-info-x se)))
              (define ey (to-fl (ms-unit-info-y se)))
              (define covered-by-heading?
                (for/or ([pt (in-list already-heading-pts)])
                  (fl<= (dist2d-fl ex ey (to-fl (car pt)) (to-fl (cdr pt))) 10.5)))
              (unless covered-by-heading?
                (define free-dets
                  (filter (lambda (d)
                            (and (not (set-member? assigned-det-tags (ms-unit-info-tag d)))
                                 (not (and (= (ms-unit-info-unit-type d) 56)
                                           (ms-active-raven-spell-order? (ms-unit-info-order-ability-id d))))))
                          mobile-or-sieged-detectors))
                (when (pair? free-dets)
                  (define chosen-det
                    (argmin (lambda (d)
                              (define base-d (dist2d-fl ex ey (to-fl (ms-unit-info-x d)) (to-fl (ms-unit-info-y d))))
                              (if (memv (ms-unit-info-unit-type d) '(129 82 56))
                                  base-d
                                  (fl+ base-d 15.0)))
                            free-dets))
                  (define dtag (ms-unit-info-tag chosen-det))
                  (define dutype (ms-unit-info-unit-type chosen-det))
                  (set-add! assigned-det-tags dtag)
                  (define-values (cand-dir dup-exec?)
                    (cond
                      [(= dutype 1912)
                       (set! already-heading-pts (cons (cons ex ey) already-heading-pts))
                       (values (ms-directive 3745 (list dtag) #f #f #t 'emergency-overseer-unmorph) #f)]
                      [(= dutype 1911)
                       (set! already-heading-pts (cons (cons ex ey) already-heading-pts))
                       (values (ms-directive 3739 (list dtag) #f #f #t 'emergency-observer-unmorph) #f)]
                      [else
                       (define cluster-members
                         (filter (lambda (o)
                                   (define ox (to-fl (ms-unit-info-x o)))
                                   (define oy (to-fl (ms-unit-info-y o)))
                                   (and (fl<= (dist2d-fl ex ey ox oy) 9.5)
                                        (not (for/or ([pt (in-list already-heading-pts)])
                                               (fl<= (dist2d-fl ox oy (to-fl (car pt)) (to-fl (cdr pt))) 10.5)))))
                                 sorted-stealth))
                       (define-values (aim-x aim-y)
                         (if (> (length cluster-members) 1)
                             (let* ([n (exact->inexact (length cluster-members))]
                                    [cx (fl/ (for/fold ([s 0.0]) ([o (in-list cluster-members)])
                                               (fl+ s (to-fl (ms-unit-info-x o))))
                                             n)]
                                    [cy (fl/ (for/fold ([s 0.0]) ([o (in-list cluster-members)])
                                               (fl+ s (to-fl (ms-unit-info-y o))))
                                             n)])
                               (if (for/and ([o (in-list cluster-members)])
                                     (fl<= (dist2d-fl cx cy (to-fl (ms-unit-info-x o)) (to-fl (ms-unit-info-y o))) 9.5))
                                   (values cx cy)
                                   (values ex ey)))
                             (values ex ey)))
                       (define near-ally
                         (for/fold ([best-u #f] [best-d 20.0] #:result best-u)
                                   ([cu (in-list combat-units)])
                           (define cd (dist2d-fl aim-x aim-y (to-fl (ms-unit-info-x cu)) (to-fl (ms-unit-info-y cu))))
                           (if (fl< cd best-d) (values cu cd) (values best-u best-d))))
                       (define-values (tx ty)
                         (cond
                           [(and (= dutype 56) (= (ms-unit-info-unit-type se) 76))
                            (define dt-pts
                              (for/list ([o (in-list cluster-members)])
                                (cons (to-fl (ms-unit-info-x o)) (to-fl (ms-unit-info-y o)))))
                            (define def-pts
                              (for/list ([cu (in-list combat-units)]
                                         #:when (and (not (= (ms-unit-info-unit-type cu) 56))
                                                     (fl<= (dist2d-fl aim-x aim-y
                                                                      (to-fl (ms-unit-info-x cu))
                                                                      (to-fl (ms-unit-info-y cu)))
                                                           22.0)))
                                (cons (to-fl (ms-unit-info-x cu)) (to-fl (ms-unit-info-y cu)))))
                            (define min-pts
                              (for/list ([u (in-list (if (pair? workers) workers townhalls))]
                                         #:when (fl<= (dist2d-fl aim-x aim-y
                                                                 (to-fl (ms-unit-info-x u))
                                                                 (to-fl (ms-unit-info-y u)))
                                                      24.0))
                                (cons (to-fl (ms-unit-info-x u)) (to-fl (ms-unit-info-y u)))))
                            (let-values ([(ax ay _rx _ry _close?)
                                          (compute-raven-dt-mineral-anchor-pt
                                           aim-x aim-y dt-pts def-pts min-pts enemy-aa-pts-ms fmin fmax)])
                              (values ax ay))]
                           [near-ally
                            (let* ([ax (to-fl (ms-unit-info-x near-ally))]
                                   [ay (to-fl (ms-unit-info-y near-ally))]
                                   [d (flmax 1.0 (dist2d-fl aim-x aim-y ax ay))]
                                   [pull (flmin 2.0 (fl* 0.4 d))]
                                   [px (clamp-fl (fl+ aim-x (fl* pull (fl/ (fl- ax aim-x) d))) fmin fmax)]
                                   [py (clamp-fl (fl+ aim-y (fl* pull (fl/ (fl- ay aim-y) d))) fmin fmax)])
                              (if (for/and ([o (in-list cluster-members)])
                                    (fl<= (dist2d-fl px py (to-fl (ms-unit-info-x o)) (to-fl (ms-unit-info-y o))) 10.0))
                                  (values px py)
                                  (values (clamp-fl aim-x fmin fmax) (clamp-fl aim-y fmin fmax))))]
                           [else
                            (values (clamp-fl aim-x fmin fmax) (clamp-fl aim-y fmin fmax))]))
                       (set! already-heading-pts (cons (cons tx ty) already-heading-pts))
                       (define oab (ms-unit-info-order-ability-id chosen-det))
                       (define otx (ms-unit-info-order-target-x chosen-det))
                       (define oty (ms-unit-info-order-target-y chosen-det))
                       (define already-exec?
                         (and (eqv? oab 16)
                              (real? otx) (real? oty)
                              (not (and (= otx 0.0) (= oty 0.0)))
                              (fl<= (dist2d-fl (to-fl otx) (to-fl oty) tx ty) 1.5)))
                       (values (ms-directive 16 (list dtag) tx ty #t 'emergency-detector-intercept)
                               already-exec?)]))
                  (set! det-proposals-rev
                        (cons (make-proposal
                               (list 'emerg-detector-intercept dtag)
                               'mode-and-stealth-safety
                               'tactics
                               960.0
                               (list 'ms-det dtag cand-dir dup-exec?)
                               #:claim (make-proposal-claim (list dtag) #:role 'detector-escort #:lease-ttl 0)
                               #:attention-tier 0
                               #:rationale 'emergency-detector-intercept)
                              det-proposals-rev))))))

          ;; (12a-ii) Emergency Terran Orbital Command Scanner Sweep (`399`, `prio 980`, `50e`)
          ;; W52-P1-4: Always allow immediate scan at >= 50e for active cloaked/burrowed combat threats
          ;; (DT, Banshee, Ghost, Lurker, Widow Mine, Observer, burrowed combat/blocker) with 0 local detector;
          ;; gate non-cloak/non-combat tactical scans strictly behind Wave 50's MULE-first OC reserve + cooldown!
          (define pending-scan-non-cloak? #f)
          (when (pair? ready-scan-ocs)
            (define sorted-ocs
              (sort ready-scan-ocs fl> #:key (lambda (u) (to-fl (ms-unit-info-energy u)))))
            (define total-ready-oc-cnt
              (for/sum ([u (in-list self-infos)])
                (if (and (= (ms-unit-info-unit-type u) 132)
                         (fl>= (to-fl (ms-unit-info-build-progress u)) SC2-BUILD-COMPLETE-PROGRESS)
                         (not (ms-unit-info-flying? u)))
                    1
                    0)))
            (define threat-stealth
              (filter (lambda (se)
                        (define ex (to-fl (ms-unit-info-x se)))
                        (define ey (to-fl (ms-unit-info-y se)))
                        (and (for/or ([su (in-list self-infos)])
                               (fl<= (dist2d-fl ex ey (to-fl (ms-unit-info-x su)) (to-fl (ms-unit-info-y su))) 18.0))
                             (not (for/or ([pt (in-list active-scan-pts)])
                                    (fl<= (dist2d-fl ex ey (to-fl (car pt)) (to-fl (cdr pt))) 10.5)))
                             (not (for/or ([pt (in-list emitted-scan-pts)])
                                    (fl<= (dist2d-fl ex ey (to-fl (car pt)) (to-fl (cdr pt))) 10.0)))))
                      uncovered-stealth-enemies))
            (define active-cloak-threats
              (filter active-cloak-or-burrow-combat-threat? threat-stealth))
            (define has-active-cloak-threat? (pair? active-cloak-threats))
            (define scan-targets
              (if has-active-cloak-threat? active-cloak-threats threat-stealth))
            (define last-nc-scan-loop (hash-ref non-cloak-scan-last-loop-table st -9999))
            (define nc-scan-cd-ok?
              (or (< cur-loop last-nc-scan-loop)
                  (>= (- cur-loop last-nc-scan-loop) non-cloak-scan-cooldown)))
            (define eligible-scan-oc
              (cond
                [has-active-cloak-threat?
                 ;; Immediate emergency scan at >= 50e; prefer designated reserve OC if available
                 (or (and (exact-integer? uphill-reserve-oc-tag)
                          (findf (lambda (oc) (= (ms-unit-info-tag oc) uphill-reserve-oc-tag)) sorted-ocs))
                     (first sorted-ocs))]
                [(not nc-scan-cd-ok?) #f]
                [else
                 ;; Non-cloak tactical scan: require EITHER (a) designated reserve OC >= 100e,
                 ;; OR (b) >= 3 OCs + (>= 12:00 / >= 1500M / >= 150e overflow) with >= 100e!
                 (define late-or-rich?
                   (or (>= cur-loop 16128) ; pro-data: >=12:00 (16128f) late-game tactical scan unlock
                       (and (real? avail-min) (>= avail-min 1500)))) ; physics: >=1500M surplus mineral bank unlock
                 (or (and (exact-integer? uphill-reserve-oc-tag)
                          (findf (lambda (oc)
                                   (and (= (ms-unit-info-tag oc) uphill-reserve-oc-tag)
                                        (fl>= (to-fl (ms-unit-info-energy oc)) 100.0))) ; sc2-constant: 100e reserve OC preserves 50e
                                 sorted-ocs))
                     (and (>= total-ready-oc-cnt 3) ; physics: >=3 active OCs before non-reserve tactical scans
                          (findf (lambda (oc)
                                   (define en (to-fl (ms-unit-info-energy oc)))
                                   (and (fl>= en 100.0) ; sc2-constant: >=100e leaves 50e reserve after scan
                                        (or late-or-rich?
                                            (fl>= en 150.0)))) ; physics: >=150e OC overflow unlocks tactical scan
                                 sorted-ocs)))]))
            (when (and (pair? scan-targets) eligible-scan-oc)
              (define (scan-threat-weight se)
                (define se-ut (ms-unit-info-unit-type se))
                (define sx (to-fl (ms-unit-info-x se)))
                (define sy (to-fl (ms-unit-info-y se)))
                (define (near-worker?)
                  (for/or ([w (in-list workers)])
                    (fl<= (dist2d-fl sx sy (to-fl (ms-unit-info-x w)) (to-fl (ms-unit-info-y w))) 12.0)))
                (cond
                  [(and (active-raider-cloak-type? se-ut) (near-worker?)) 1.6]
                  [(= se-ut 500)
                   (if (or (near-worker?)
                           (>= (count (lambda (cu)
                                        (fl<= (dist2d-fl sx sy (to-fl (ms-unit-info-x cu)) (to-fl (ms-unit-info-y cu))) 12.0))
                                      combat-units)
                               3))
                       1.5
                       1.0)]
                  [else 1.0]))
              (define weighted-stealth
                (for/list ([se (in-list scan-targets)])
                  (vector (to-fl (ms-unit-info-x se))
                          (to-fl (ms-unit-info-y se))
                          (scan-threat-weight se))))
              (define ref-units (if (pair? townhalls) townhalls self-infos))
              (define-values (best-cx best-cy _best-sc _best-d)
                (for/fold ([bcx 0.0] [bcy 0.0] [bsc -1.0] [bd +inf.0])
                          ([anchor (in-list weighted-stealth)])
                  (define ax (vector-ref anchor 0))
                  (define ay (vector-ref anchor 1))
                  (define raw-cl
                    (filter (lambda (v)
                              (fl<= (dist2d-fl ax ay (vector-ref v 0) (vector-ref v 1)) 11.0))
                            weighted-stealth))
                  (define wsum (for/fold ([s 0.0]) ([v (in-list raw-cl)]) (fl+ s (vector-ref v 2))))
                  (define cx (fl/ (for/fold ([s 0.0]) ([v (in-list raw-cl)])
                                    (fl+ s (fl* (vector-ref v 0) (vector-ref v 2))))
                                  (flmax 1e-6 wsum)))
                  (define cy (fl/ (for/fold ([s 0.0]) ([v (in-list raw-cl)])
                                    (fl+ s (fl* (vector-ref v 1) (vector-ref v 2))))
                                  (flmax 1e-6 wsum)))
                  (define in-cl
                    (filter (lambda (v)
                              (fl<= (dist2d-fl cx cy (vector-ref v 0) (vector-ref v 1)) 10.5))
                            raw-cl))
                  (define eff-cl (if (pair? in-cl) in-cl (list anchor)))
                  (define eff-wsum (for/fold ([s 0.0]) ([v (in-list eff-cl)]) (fl+ s (vector-ref v 2))))
                  (define ecx (fl/ (for/fold ([s 0.0]) ([v (in-list eff-cl)])
                                     (fl+ s (fl* (vector-ref v 0) (vector-ref v 2))))
                                   (flmax 1e-6 eff-wsum)))
                  (define ecy (fl/ (for/fold ([s 0.0]) ([v (in-list eff-cl)])
                                     (fl+ s (fl* (vector-ref v 1) (vector-ref v 2))))
                                   (flmax 1e-6 eff-wsum)))
                  (define near-d
                    (for/fold ([md +inf.0]) ([u (in-list ref-units)])
                      (flmin md (dist2d-fl ecx ecy (to-fl (ms-unit-info-x u)) (to-fl (ms-unit-info-y u))))))
                  (if (or (fl> eff-wsum bsc)
                          (and (fl= eff-wsum bsc) (fl< near-d bd)))
                      (values ecx ecy eff-wsum near-d)
                      (values bcx bcy bsc bd))))
              (define ex (clamp-fl best-cx fmin fmax))
              (define ey (clamp-fl best-cy fmin fmax))
              (define cell-key
                (list (quotient (inexact->exact (round ex)) 6)
                      (quotient (inexact->exact (round ey)) 6)))
              (when (>= cur-loop (hash-ref scan-cell-cd cell-key 0))
                (define chosen-oc-tag (ms-unit-info-tag eligible-scan-oc))
                (set! pending-scan-cell-key cell-key)
                (set! pending-scan-non-cloak? (not has-active-cloak-threat?))
                (set! scan-proposals
                      (list (make-proposal
                             (list 'emerg-scanner-sweep chosen-oc-tag)
                             'mode-and-stealth-safety
                             'tactics
                             980.0
                             (list 'ms-scan chosen-oc-tag
                                   (ms-directive 399 (list chosen-oc-tag) ex ey #t 'emergency-scanner-sweep))
                             #:claim (make-proposal-claim (list chosen-oc-tag) #:role 'detector-escort #:lease-ttl 0)
                             #:energy (make-proposal-energy chosen-oc-tag 'orbital-command 50.0)
                             #:attention-tier 0
                             #:rationale 'emergency-scanner-sweep))))))

          ;; (12a-iii) Resolve competing Scan (`980`) & Detector Intercept (`960`) via `arbiter-resolve!`
          (define all-stealth-proposals (append scan-proposals (reverse det-proposals-rev)))
          (when (pair? all-stealth-proposals)
            (define use-fallback? (not (arbiter-ledger? ledger)))
            (define eff-ledger
              (if use-fallback?
                  (mode-stealth-state-fallback-ledger st)
                  ledger))
            (when (and use-fallback? (hash? role-leases))
              (define fl-leases (arbiter-ledger-role-leases eff-ledger))
              (hash-clear! fl-leases)
              (for ([(t lease) (in-hash role-leases)]
                    #:when (and (unit-role-lease? lease)
                                (> (unit-role-lease-expires-frame lease) cur-loop)))
                (hash-set! fl-leases t lease)))
            (define oc-energy-ht
              (for/hasheqv ([oc (in-list ready-scan-ocs)])
                (values (ms-unit-info-tag oc) (to-fl (ms-unit-info-energy oc)))))
            (define budget-snap
              (make-arbiter-budget-snapshot
               #:caster-energy-by-tag oc-energy-ht))
            (define arb-res
              (arbiter-resolve! eff-ledger cur-loop budget-snap all-stealth-proposals))
            (set! arbiter-overrides (arbiter-result-override-signals arb-res))
            (for ([acc-p (in-list (arbiter-result-accepted-proposals arb-res))])
              (define payload (proposal-action acc-p))
              (when (pair? payload)
                (case (car payload)
                  [(ms-scan)
                   (define oc-tag (second payload))
                   (define sdir (third payload))
                   (when pending-scan-cell-key
                     (hash-set! scan-cell-cd pending-scan-cell-key (+ cur-loop 160)))
                   (when pending-scan-non-cloak?
                     (hash-set! non-cloak-scan-last-loop-table st cur-loop))
                   (set-add! scan-oc-tags-acc oc-tag)
                   (set! directives-rev (cons sdir directives-rev))]
                  [(ms-det)
                   (define dtag (second payload))
                   (define ddir (third payload))
                   (define dup-exec? (fourth payload))
                   (set-add! det-tags-acc dtag)
                   (unless dup-exec?
                     (set! directives-rev (cons ddir directives-rev)))])))))

        ;; (12a-iv) Active-Scan DT Focus-Fire Override:
        ;; Suppress anti-stealth Marine/ground kite/retreat against DTs inside `active-scan-pts`
        ;; (`<= 10.5t` of a live Scanner Sweep) by claiming nearby ground-attacking combat units
        ;; in `mode-tags-acc` (blocking downstream `kite`/`move` while preserving off-GCD Stimpack)
        ;; and issuing a batched urgent `ATTACK (23)` on the nearest revealed DT!
        (when (and (pair? scanned-dt-enemies) (pair? combat-units))
          (define near-combat-units
            (filter (lambda (u)
                      (and (memv (ms-unit-info-unit-type u) MS-GROUND-DT-FOCUS-FIRE-TYPES)
                           (not (set-member? mode-tags-acc (ms-unit-info-tag u)))
                           (let ([ux (to-fl (ms-unit-info-x u))]
                                 [uy (to-fl (ms-unit-info-y u))])
                             (for/or ([dt (in-list scanned-dt-enemies)])
                               (fl<= (dist2d-fl ux uy (to-fl (ms-unit-info-x dt)) (to-fl (ms-unit-info-y dt)))
                                     MS-SCAN-FOCUS-FIRE-RANGE)))))
                    (reverse combat-units)))
          (when (pair? near-combat-units)
            (define-values (cx-c cy-c)
              (let-values ([(sx sy n)
                            (for/fold ([sx 0.0] [sy 0.0] [n 0]) ([u (in-list near-combat-units)])
                              (values (fl+ sx (to-fl (ms-unit-info-x u)))
                                      (fl+ sy (to-fl (ms-unit-info-y u)))
                                      (add1 n)))])
                (values (fl/ sx (exact->inexact n)) (fl/ sy (exact->inexact n)))))
            (define primary-dt
              (argmin (lambda (dt)
                        (dist2d-fl cx-c cy-c (to-fl (ms-unit-info-x dt)) (to-fl (ms-unit-info-y dt))))
                      scanned-dt-enemies))
            (define dtx (clamp-fl (to-fl (ms-unit-info-x primary-dt)) fmin fmax))
            (define dty (clamp-fl (to-fl (ms-unit-info-y primary-dt)) fmin fmax))
            (define need-atk-tags '())
            (for ([u (in-list near-combat-units)])
              (define utag (ms-unit-info-tag u))
              (set-add! mode-tags-acc utag)
              (define oab (ms-unit-info-order-ability-id u))
              (define otx (ms-unit-info-order-target-x u))
              (define oty (ms-unit-info-order-target-y u))
              (define already-attacking-dt?
                (and (eqv? oab 23)
                     (or (not (and (real? otx) (real? oty)))
                         (and (= otx 0.0) (= oty 0.0))
                         (fl<= (dist2d-fl (to-fl otx) (to-fl oty) dtx dty) 2.5))))
              (unless already-attacking-dt?
                (set! need-atk-tags (cons utag need-atk-tags))))
            (when (pair? need-atk-tags)
              (set! directives-rev
                    (cons (ms-directive 23 (reverse need-atk-tags) dtx dty #t 'active-scan-dt-focus-fire)
                          directives-rev)))))

        ;; (12a-v) Defensive Raven Mineral-Line Anchor vs Dark Templars:
        ;; Keep completed Ravens within `<= 26t` of enemy DTs anchored `7-9t` (`8.0t` nominal)
        ;; behind defending Marines over the threatened mineral line so they never drift ahead
        ;; of defenders or get sniped while keeping all local DTs inside `11.0t` detection!
        (when need-raven-dt-anchor?
          (for ([rv (in-list ally-ravens)])
            (define rtag (ms-unit-info-tag rv))
            (define roab (ms-unit-info-order-ability-id rv))
            (unless (or (set-member? det-tags-acc rtag)
                        (ms-active-raven-spell-order? roab))
              (define rvx (to-fl (ms-unit-info-x rv)))
              (define rvy (to-fl (ms-unit-info-y rv)))
              (define near-dts
                (filter (lambda (dt)
                          (define ex (to-fl (ms-unit-info-x dt)))
                          (define ey (to-fl (ms-unit-info-y dt)))
                          (or (fl<= (dist2d-fl rvx rvy ex ey) 26.0)
                              (for/or ([th (in-list townhalls)])
                                (fl<= (dist2d-fl ex ey (to-fl (ms-unit-info-x th)) (to-fl (ms-unit-info-y th))) 24.0))
                              (for/or ([w (in-list workers)])
                                (fl<= (dist2d-fl ex ey (to-fl (ms-unit-info-x w)) (to-fl (ms-unit-info-y w))) 14.0))))
                        enemy-dts))
              (when (pair? near-dts)
                (define primary-dt
                  (argmin (lambda (dt)
                            (define ex (to-fl (ms-unit-info-x dt)))
                            (define ey (to-fl (ms-unit-info-y dt)))
                            (define w-d
                              (for/fold ([md +inf.0]) ([w (in-list workers)])
                                (flmin md (dist2d-fl ex ey (to-fl (ms-unit-info-x w)) (to-fl (ms-unit-info-y w))))))
                            (define th-d
                              (for/fold ([md +inf.0]) ([th (in-list townhalls)])
                                (flmin md (dist2d-fl ex ey (to-fl (ms-unit-info-x th)) (to-fl (ms-unit-info-y th))))))
                            (cond
                              [(fl<= w-d MS-RAVEN-MINERAL-BREACH-RADIUS) (fl- w-d 20.0)]
                              [(pair? townhalls) th-d]
                              [(pair? workers) w-d]
                              [else (dist2d-fl rvx rvy ex ey)]))
                          near-dts))
                (define dtx (to-fl (ms-unit-info-x primary-dt)))
                (define dty (to-fl (ms-unit-info-y primary-dt)))
                (define local-dt-pts
                  (for/list ([dt (in-list near-dts)]
                             #:when (fl<= (dist2d-fl dtx dty (to-fl (ms-unit-info-x dt)) (to-fl (ms-unit-info-y dt))) 9.5))
                    (cons (to-fl (ms-unit-info-x dt)) (to-fl (ms-unit-info-y dt)))))
                (define def-pts
                  (for/list ([cu (in-list combat-units)]
                             #:when (and (not (= (ms-unit-info-unit-type cu) 56))
                                         (fl<= (dist2d-fl dtx dty (to-fl (ms-unit-info-x cu)) (to-fl (ms-unit-info-y cu))) 22.0)))
                    (cons (to-fl (ms-unit-info-x cu)) (to-fl (ms-unit-info-y cu)))))
                (define min-src (if (pair? workers) workers townhalls))
                (define min-pts
                  (for/list ([u (in-list min-src)]
                             #:when (fl<= (dist2d-fl dtx dty (to-fl (ms-unit-info-x u)) (to-fl (ms-unit-info-y u))) 24.0))
                    (cons (to-fl (ms-unit-info-x u)) (to-fl (ms-unit-info-y u)))))
                (when (or (pair? def-pts) (pair? min-pts))
                  (define-values (ax ay rx ry close-mode?)
                    (compute-raven-dt-mineral-anchor-pt
                     dtx dty local-dt-pts def-pts min-pts enemy-aa-pts-ms fmin fmax))
                  ;; Always claim `rtag` so downstream runtime moves never drift Raven away from anchor!
                  (set-add! det-tags-acc rtag)
                  (define d-rv-dt (dist2d-fl rvx rvy dtx dty))
                  (define rear-proj (fl+ (fl* (fl- rvx dtx) rx) (fl* (fl- rvy dty) ry)))
                  (define rv-aa-safe?
                    (not (for/or ([ap (in-list enemy-aa-pts-ms)])
                           (fl< (dist2d-fl rvx rvy (car ap) (cdr ap)) 9.5))))
                  (define all-dts-detected?
                    (for/and ([p (in-list local-dt-pts)])
                      (fl<= (dist2d-fl rvx rvy (car p) (cdr p)) 10.0)))
                  (define already-anchored?
                    (if close-mode?
                        (and rv-aa-safe?
                             all-dts-detected?
                             (or (fl<= d-rv-dt MS-RAVEN-MINERAL-CLOSE-MAX)
                                 (and (pair? enemy-aa-pts-ms)
                                      (fl<= (dist2d-fl rvx rvy ax ay) 2.0)))
                             (fl<= (dist2d-fl rvx rvy ax ay) 2.0))
                        (and rv-aa-safe?
                             all-dts-detected?
                             (fl>= d-rv-dt MS-RAVEN-DT-ANCHOR-MIN)
                             (fl<= d-rv-dt MS-RAVEN-DT-ANCHOR-MAX)
                             (fl> rear-proj 0.0)
                             (fl<= (dist2d-fl rvx rvy ax ay) 2.2))))
                  (define otx (ms-unit-info-order-target-x rv))
                  (define oty (ms-unit-info-order-target-y rv))
                  (define already-moving-to-anchor?
                    (and (eqv? roab 16)
                         (real? otx) (real? oty)
                         (not (and (= otx 0.0) (= oty 0.0)))
                         (fl<= (dist2d-fl (to-fl otx) (to-fl oty) ax ay) 1.5)))
                  (unless (or already-anchored? already-moving-to-anchor?)
                    (set! directives-rev
                          (cons (ms-directive 16 (list rtag) ax ay #t 'defensive-raven-dt-anchor)
                                directives-rev))))))))

        (mode-stealth-plan
         (reverse directives-rev)
         (for/seteqv ([t (in-set det-tags-acc)]) t)
         (for/seteqv ([t (in-set scan-oc-tags-acc)]) t)
         (for/seteqv ([t (in-set mode-tags-acc)]) t)
         uncovered-stealth-present?
         arbiter-overrides))))

;; =============================================================================
;; Loop 86 Track 3C: Mobile Detector Army Escort (`plan-mobile-detector-army-escort`)
;;
;; Race-agnostic mobile detector escort for Observer (82 / 1911), Overseer (129 / 1912),
;; and Raven (56):
;;   - Keeps 1 home detector + 1 army detector when active home stealth exists and >= 2 detectors
;;   - Sends even a sole mobile detector with a deployed army when home has zero stealth threats
;;   - Unmorphs distant sieged Observer/Overseer (> 12t from army centroid)
;;   - Defaults to -2.0t behind army centroid (nudging +1.5t forward ONLY on burrowed
;;     Mines/Lurkers with zero visible AA within 13t), enforcing >= 9.5t AA & >= 6.8t Mine standoff
;;   - Applies 2.2t deadband when already positioned safely (zero move-command spam)
;; =============================================================================

(define ESCORT-AIR-UNIT-SYMS
  (seteq 'mutalisk 'corruptor 'brood-lord 'broodlord 'viper
         'phoenix 'oracle 'void-ray 'voidray 'carrier 'tempest 'mothership
         'warp-prism 'warp-prism-phasing
         'viking-fighter 'viking 'banshee 'medivac 'liberator 'liberator-ag 'raven 'battlecruiser
         'overlord 'overlord-transport 'overseer 'overseer-siege-mode 'observer 'observer-siege-mode))

(define ESCORT-NON-MINE-AA-SYMS
  (seteq 'missile-turret 'thor 'thor-ap 'viking-fighter 'viking 'cyclone 'ghost 'battlecruiser 'liberator
         'phoenix 'stalker 'void-ray 'voidray 'archon 'carrier 'tempest 'sentry 'high-templar 'photon-cannon
         'marine 'bunker
         'hydralisk 'queen 'mutalisk 'corruptor 'spore-crawler))

(define ESCORT-MINE-SYMS
  (seteq 'widow-mine 'widow-mine-burrowed))

(define ESCORT-BURROW-SIEGE-SYMS
  (seteq 'widow-mine 'widow-mine-burrowed
         'lurker 'lurker-burrowed 'lurker-mp 'lurker-mp-burrowed))

(define (escort-rec-id u)
  (cond
    [(hash? u)
     (define v (hash-ref u 'id (lambda () (hash-ref u 'tag #f))))
     (and (exact-integer? v) (> v 0) v)]
    [(ms-unit-info? u) (ms-unit-info-tag u)]
    [else #f]))

(define (escort-rec-x u [def 0.0])
  (cond
    [(hash? u)
     (define v (hash-ref u 'x #f))
     (if (real? v) (exact->inexact v) (exact->inexact def))]
    [(ms-unit-info? u) (to-fl (ms-unit-info-x u))]
    [else (exact->inexact def)]))

(define (escort-rec-y u [def 0.0])
  (cond
    [(hash? u)
     (define v (hash-ref u 'y #f))
     (if (real? v) (exact->inexact v) (exact->inexact def))]
    [(ms-unit-info? u) (to-fl (ms-unit-info-y u))]
    [else (exact->inexact def)]))

(define (escort-rec-xy? u)
  (cond
    [(hash? u) (and (real? (hash-ref u 'x #f)) (real? (hash-ref u 'y #f)))]
    [(ms-unit-info? u) #t]
    [else #f]))

(define (escort-rec-raw-type u)
  (cond
    [(hash? u) (hash-ref u 'type (lambda () (hash-ref u 'unit-type 'unknown)))]
    [(ms-unit-info? u) (ms-unit-info-unit-type u)]
    [else 'unknown]))

(define (escort-rec-sym u)
  (define raw (escort-rec-raw-type u))
  (cond
    [(symbol? raw) (sc2-canonical-unit-sym raw)]
    [(exact-integer? raw)
     (case raw
       [(82 1911) 'observer]
       [(129 1912) 'overseer]
       [(56) 'raven]
       [(498 500) 'widow-mine]
       [(23) 'missile-turret]
       [(66) 'photon-cannon]
       [(99) 'spore-crawler]
       [(24) 'bunker]
       [(48) 'marine]
       [(52 691) 'thor]
       [(35) 'viking-fighter]
       [(78) 'phoenix]
       [(74) 'stalker]
       [(107) 'hydralisk]
       [(126) 'queen]
       [else 'unknown])]
    [else 'unknown]))

(define (escort-rec-struct-sym u)
  (define raw (escort-rec-raw-type u))
  (cond
    [(symbol? raw) (sc2-canonical-structure-sym raw)]
    [else (escort-rec-sym u)]))

(define (escort-det-kind u)
  (define raw (escort-rec-raw-type u))
  (cond
    [(or (eq? raw 'observer-siege-mode) (eqv? raw 1911)) 'observer-siege-mode]
    [(or (eq? raw 'overseer-siege-mode) (eqv? raw 1912)) 'overseer-siege-mode]
    [(or (eq? raw 'observer) (eqv? raw 82)) 'observer]
    [(or (eq? raw 'overseer) (eqv? raw 129)) 'overseer]
    [(or (eq? raw 'raven) (eqv? raw 56)) 'raven]
    [else #f]))

(define (escort-rec-completed? u)
  (cond
    [(hash? u)
     (define bp (hash-ref u 'build-progress 1.0))
     (or (not (real? bp)) (>= bp 0.99))]
    [(ms-unit-info? u) (>= (ms-unit-info-build-progress u) 0.99)]
    [else #t]))

(define (escort-rec-flying? u)
  (cond
    [(hash? u)
     (or (eq? (hash-ref u 'flying? #f) #t)
         (set-member? ESCORT-AIR-UNIT-SYMS (escort-rec-sym u)))]
    [(ms-unit-info? u) (ms-unit-info-flying? u)]
    [else #f]))

(define (escort-pt->xy p)
  (cond
    [(and (pair? p) (real? (car p)) (real? (cdr p)))
     (values (exact->inexact (car p)) (exact->inexact (cdr p)))]
    [(and (list? p) (>= (length p) 2) (real? (first p)) (real? (second p)))
     (values (exact->inexact (first p)) (exact->inexact (second p)))]
    [(and (hash? p) (real? (hash-ref p 'x #f)) (real? (hash-ref p 'y #f)))
     (values (exact->inexact (hash-ref p 'x)) (exact->inexact (hash-ref p 'y)))]
    [else (values #f #f)]))

(define (escort-centroid units)
  (let-values ([(sx sy n)
                (for/fold ([sx 0.0] [sy 0.0] [n 0]) ([u (in-list units)])
                  (values (fl+ sx (escort-rec-x u 0.0))
                          (fl+ sy (escort-rec-y u 0.0))
                          (add1 n)))])
    (if (= n 0)
        (values 0.0 0.0)
        (values (fl/ sx (exact->inexact n))
                (fl/ sy (exact->inexact n))))))

(define (plan-mobile-detector-army-escort
         #:detectors detectors
         #:combat-units combat-units
         #:enemy-units enemy-units
         #:enemy-buildings enemy-buildings
         #:own-townhall-pts own-th-pts
         #:attack-target-xy [atk-xy #f]
         #:active-home-stealth? [home-stealth? #f]
         #:escort-required? [escort-req? #t]
         #:claimed-ids [claimed-ids (seteqv)]
         #:map-width [map-w 200.0]
         #:map-height [map-h 200.0])
  (define safe-combat
    (if (list? combat-units) (filter escort-rec-xy? combat-units) '()))
  (define safe-claimed (if (set? claimed-ids) claimed-ids (seteqv)))
  (define avail-dets
    (if (and escort-req? (>= (length safe-combat) 3) (list? detectors))
        (filter (lambda (d)
                  (define tid (escort-rec-id d))
                  (and tid
                       (not (set-member? safe-claimed tid))
                       (escort-rec-xy? d)
                       (escort-rec-completed? d)
                       (escort-det-kind d)))
                detectors)
        '()))
  (cond
    [(null? avail-dets)
     (values '() (seteqv))]
    [else
     (define mw (flmax 40.0 (to-fl map-w)))
     (define mh (flmax 40.0 (to-fl map-h)))
     (define margin 4.0)
     (define-values (atx aty) (escort-pt->xy atk-xy))

     ;; Main army centroid (prefer forward ground combat cluster when >= 3 ground units)
     (define ground-combat (filter (lambda (u) (not (escort-rec-flying? u))) safe-combat))
     (define base-cluster (if (>= (length ground-combat) 3) ground-combat safe-combat))
     (define focus-cluster
       (if (and atx aty (> (length base-cluster) 3))
           (let* ([sorted-by-atk
                   (sort base-cluster fl<
                         #:key (lambda (u) (dist2d-fl (escort-rec-x u 0.0) (escort-rec-y u 0.0) atx aty)))]
                  [lead (first sorted-by-atk)]
                  [lx (escort-rec-x lead 0.0)]
                  [ly (escort-rec-y lead 0.0)]
                  [near-lead
                   (filter (lambda (u) (fl<= (dist2d-fl (escort-rec-x u 0.0) (escort-rec-y u 0.0) lx ly) 18.0))
                           sorted-by-atk)])
             (if (>= (length near-lead) 3)
                 near-lead
                 (take sorted-by-atk (max 3 (inexact->exact (ceiling (* 0.6 (length sorted-by-atk))))))))
           base-cluster))
     (define-values (acx acy) (escort-centroid focus-cluster))
     (define army-supply
       (for/fold ([s 0.0]) ([u (in-list safe-combat)])
         (define sym (escort-rec-sym u))
         (define u-sup
           (cond
             [(or (eq? sym 'zergling) (eq? sym 'baneling)) 0.5]
             [else (max 0.5 (exact->inexact (sc2-supply-cost sym 1)))]))
         (fl+ s u-sup)))

     ;; Normalized home townhall points
     (define th-pts
       (for/list ([p (in-list (if (list? own-th-pts) own-th-pts '()))]
                  #:do [(define-values (px py) (escort-pt->xy p))]
                  #:when (and px py))
         (cons px py)))
     (define (min-dist-to-pts x y pts)
       (if (null? pts)
           999.0
           (for/fold ([md +inf.0]) ([tp (in-list pts)])
             (flmin md (dist2d-fl x y (car tp) (cdr tp))))))
     (define (min-dist-to-home x y)
       (min-dist-to-pts x y th-pts))
     (define d-army-home (min-dist-to-home acx acy))
     (define army-deployed?
       (or (null? th-pts) (fl> d-army-home 26.0) (fl>= army-supply 12.0)))

     ;; Loop 87 Track 3: Identify threatened home TownHalls (within 28t of visible stealth/burrow/drop
     ;; enemy units) so `home-det` stays pinned to the threatened home base without oscillating!
     (define home-stealth-threat-pts
       (if (and home-stealth? (pair? th-pts) (list? enemy-units))
           (for/list ([e (in-list enemy-units)]
                      #:when (and (escort-rec-xy? e)
                                  (let* ([s1 (escort-rec-sym e)]
                                         [cloak-st (and (hash? e) (hash-ref e 'cloak 0))]
                                         [stealth?
                                          (or (memq s1 '(banshee dark-templar ghost
                                                         lurker lurker-burrowed lurker-mp-burrowed
                                                         widow-mine widow-mine-burrowed
                                                         warp-prism warp-prism-phasing))
                                              (and (hash? e)
                                                   (or (eq? (hash-ref e 'cloaked? #f) #t)
                                                       (eq? (hash-ref e 'burrowed? #f) #t)
                                                       (and (exact-integer? cloak-st)
                                                            (or (= cloak-st 1) (= cloak-st 2))))))])
                                    (and stealth?
                                         (fl<= (min-dist-to-home (escort-rec-x e 9999.0)
                                                                 (escort-rec-y e 9999.0))
                                               28.0)))))
             (cons (escort-rec-x e 0.0) (escort-rec-y e 0.0)))
           '()))
     (define threatened-th-pts
       (if (null? home-stealth-threat-pts)
           '()
           (filter (lambda (tp)
                     (fl<= (min-dist-to-pts (car tp) (cdr tp) home-stealth-threat-pts) 28.0))
                   th-pts)))
     (define home-guard-pts
       (if (pair? threatened-th-pts) threatened-th-pts th-pts))

     ;; Strict total-order comparator for home detector retention (2.0t bucket + 4.0t in-home
     ;; guard hysteresis + deterministic ID tie-break so two detectors never oscillate!).
     (define (home-det-rank-bucket d)
       (define dh (min-dist-to-pts (escort-rec-x d 0.0) (escort-rec-y d 0.0) home-guard-pts))
       (define score (if (fl<= dh 16.0) (fl- dh 4.0) dh))
       (inexact->exact (floor (fl/ score 2.0))))
     (define (det-better-home? d1 d2)
       (define b1 (home-det-rank-bucket d1))
       (define b2 (home-det-rank-bucket d2))
       (or (< b1 b2)
           (and (= b1 b2)
                (< (escort-rec-id d1) (escort-rec-id d2)))))
     (define (det-better-army? d1 d2)
       (define da1 (dist2d-fl (escort-rec-x d1 0.0) (escort-rec-y d1 0.0) acx acy))
       (define da2 (dist2d-fl (escort-rec-x d2 0.0) (escort-rec-y d2 0.0) acx acy))
       (or (fl< da1 da2)
           (and (fl= da1 da2)
                (< (escort-rec-id d1) (escort-rec-id d2)))))

     ;; Total completed detectors (never steal our sole detector under active home stealth!)
     (define total-completed-dets
       (for/sum ([d (in-list (if (list? detectors) detectors '()))]
                 #:when (and (escort-rec-id d)
                             (escort-rec-xy? d)
                             (escort-rec-completed? d)
                             (escort-det-kind d)))
         1))

     ;; Home vs Army detector allocation
     (define chosen-det
       (cond
         [home-stealth?
          (if (or (< total-completed-dets 2) (< (length avail-dets) 2))
              #f
              (let* ([home-det (car (sort avail-dets det-better-home?))]
                     [home-id (escort-rec-id home-det)]
                     [rem (filter (lambda (d) (not (eqv? (escort-rec-id d) home-id))) avail-dets)])
                (and (pair? rem)
                     (car (sort rem det-better-army?)))))]
         [army-deployed?
          (car (sort avail-dets det-better-army?))]
         [else #f]))

     (cond
       [(not chosen-det)
        (values '() (seteqv))]
       [else
        (define det-id (escort-rec-id chosen-det))
        (define det-kind (escort-det-kind chosen-det))
        (define dx0 (escort-rec-x chosen-det acx))
        (define dy0 (escort-rec-y chosen-det acy))
        (define d-det-army (dist2d-fl dx0 dy0 acx acy))
        (cond
          ;; Unmorph distant sieged Observer/Overseer (> 12.0t behind main army)
          [(and (or (eq? det-kind 'observer-siege-mode)
                    (eq? det-kind 'overseer-siege-mode))
                (fl> d-det-army 12.0))
           (define spell (if (eq? det-kind 'observer-siege-mode) 'morph-observer-mode 'morph-overseer-mode))
           (values (list (list 'cast-spell det-id spell)) (seteqv det-id))]
          [else
           ;; Forward unit vector toward atk-xy (else away from nearest home TH)
           (define-values (ux uy)
             (cond
               [(and atx aty (fl> (dist2d-fl acx acy atx aty) 1.0))
                (define d (dist2d-fl acx acy atx aty))
                (values (fl/ (fl- atx acx) d) (fl/ (fl- aty acy) d))]
               [(pair? th-pts)
                (define near-th (car (sort th-pts fl< #:key (lambda (tp) (dist2d-fl acx acy (car tp) (cdr tp))))))
                (define d (dist2d-fl (car near-th) (cdr near-th) acx acy))
                (if (fl> d 1.0)
                    (values (fl/ (fl- acx (car near-th)) d) (fl/ (fl- acy (cdr near-th)) d))
                    (values 1.0 0.0))]
               [else (values 1.0 0.0)]))

           ;; Collect visible enemy non-mine AA, Widow Mines, and burrowed siege threats (Mines/Lurkers)
           (define aa-pts '())
           (define mine-pts '())
           (define burrow-siege-pts '())
           (for ([lst (in-list (list (if (list? enemy-units) enemy-units '())
                                     (if (list? enemy-buildings) enemy-buildings '())))])
             (for ([e (in-list lst)]
                   #:when (escort-rec-xy? e))
               (define s1 (escort-rec-sym e))
               (define s2 (escort-rec-struct-sym e))
               (define ex (escort-rec-x e 0.0))
               (define ey (escort-rec-y e 0.0))
               (define is-burrowed?
                 (and (hash? e) (eq? (hash-ref e 'burrowed? #f) #t)))
               (when (or is-burrowed?
                         (set-member? ESCORT-BURROW-SIEGE-SYMS s1)
                         (set-member? ESCORT-BURROW-SIEGE-SYMS s2))
                 (set! burrow-siege-pts (cons (cons ex ey) burrow-siege-pts)))
               (cond
                 [(or (set-member? ESCORT-MINE-SYMS s1) (set-member? ESCORT-MINE-SYMS s2))
                  (set! mine-pts (cons (cons ex ey) mine-pts))]
                 [(or (set-member? ESCORT-NON-MINE-AA-SYMS s1) (set-member? ESCORT-NON-MINE-AA-SYMS s2))
                  (set! aa-pts (cons (cons ex ey) aa-pts))])))

           ;; Loop 86E: Default to -2.0t BEHIND army centroid (toward home/retreat vector) so
           ;; Observers/Overseers/Ravens never fly ahead into fog/Spores/Queens/Turrets!
           ;; Nudge slightly forward (+1.5t) ONLY when burrowed Mines/Lurkers are present AND
           ;; zero visible enemy AA exists within 13.0t of army centroid.
           (define aa-within-13?
             (ormap (lambda (p) (fl<= (dist2d-fl acx acy (car p) (cdr p)) 13.0)) aa-pts))
           (define forward-probe-safe?
             (and (pair? burrow-siege-pts) (not aa-within-13?)))
           (define base-x
             (clamp-fl (if forward-probe-safe?
                           (fl+ acx (fl* 1.5 ux))
                           (fl- acx (fl* 2.0 ux)))
                       margin (fl- mw margin)))
           (define base-y
             (clamp-fl (if forward-probe-safe?
                           (fl+ acy (fl* 1.5 uy))
                           (fl- acy (fl* 2.0 uy)))
                       margin (fl- mh margin)))

           ;; Always enforce safe >= 9.5t AA standoff & >= 6.8t Widow Mine standoff (well inside 11.0t sight)
           (define need-relax?
             (or (ormap (lambda (p) (fl< (dist2d-fl base-x base-y (car p) (cdr p)) 9.6)) aa-pts)
                 (ormap (lambda (p) (fl< (dist2d-fl base-x base-y (car p) (cdr p)) 6.9)) mine-pts)))
           (define-values (tx ty)
             (cond
               [(not need-relax?)
                (values base-x base-y)]
               [else
                (define bx0 (clamp-fl (fl- acx (fl* 2.0 ux)) margin (fl- mw margin)))
                (define by0 (clamp-fl (fl- acy (fl* 2.0 uy)) margin (fl- mh margin)))
                (let loop ([rx bx0] [ry by0] [iter 0])
                  (if (>= iter 5)
                      (values rx ry)
                      (let ()
                        (define push-x 0.0)
                        (define push-y 0.0)
                        (define moved? #f)
                        (for ([ap (in-list aa-pts)])
                          (define d (dist2d-fl rx ry (car ap) (cdr ap)))
                          (when (fl< d 9.6)
                            (set! moved? #t)
                            (define need (fl- 9.65 d))
                            (define-values (vx vy)
                              (if (fl> d 0.05)
                                  (values (fl/ (fl- rx (car ap)) d) (fl/ (fl- ry (cdr ap)) d))
                                  (values (fl- 0.0 ux) (fl- 0.0 uy))))
                            (set! push-x (fl+ push-x (fl* need vx)))
                            (set! push-y (fl+ push-y (fl* need vy)))))
                        (for ([mp (in-list mine-pts)])
                          (define d (dist2d-fl rx ry (car mp) (cdr mp)))
                          (when (fl< d 6.9)
                            (set! moved? #t)
                            (define need (fl- 6.95 d))
                            (define-values (vx vy)
                              (if (fl> d 0.05)
                                  (values (fl/ (fl- rx (car mp)) d) (fl/ (fl- ry (cdr mp)) d))
                                  (values (fl- 0.0 ux) (fl- 0.0 uy))))
                            (set! push-x (fl+ push-x (fl* need vx)))
                            (set! push-y (fl+ push-y (fl* need vy)))))
                        (if (not moved?)
                            (values rx ry)
                            (loop (clamp-fl (fl+ rx push-x) margin (fl- mw margin))
                                  (clamp-fl (fl+ ry push-y) margin (fl- mh margin))
                                  (add1 iter))))))]))

           ;; Deadband: skip move if already <= 2.2t from target AND safe from AA/Mines
           (define cur-safe?
             (and (not (ormap (lambda (p) (fl< (dist2d-fl dx0 dy0 (car p) (cdr p)) 9.5)) aa-pts))
                  (not (ormap (lambda (p) (fl< (dist2d-fl dx0 dy0 (car p) (cdr p)) 6.8)) mine-pts))))
           (if (and (fl<= (dist2d-fl dx0 dy0 tx ty) 2.2) cur-safe?)
               (values '() (seteqv det-id))
               (values (list (list 'move det-id tx ty)) (seteqv det-id)))])])]))

;; =============================================================================
;; Section 12b: Unified Mobile Detector Cloak-Intercept, Home-Stealth &
;; Multi-Base Observer Split Controller (Layer 4, backed by Layer 1 FramePerception)
;; =============================================================================

(define MS-NONCOMBAT-EXCLUDED-SET
  (hasheq
   'drone #t 'probe #t 'scv #t 'overlord #t 'overseer #t 'queen #t 'larva #t 'egg #t
   'cocoon #t 'mule #t 'observer #t 'overlord-cocoon #t 'transport-overlord-cocoon #t
   'baneling-cocoon #t 'ravager-cocoon #t 'brood-lord-cocoon #t 'lurker-egg #t 'lurker-mp-egg #t
   'creep-tumor #t 'creep-tumor-burrowed #t 'creep-tumor-queen #t
   'warp-prism #t 'warp-prism-phasing #t 'observer-siege-mode #t 'overseer-siege-mode #t
   'medivac #t 'overlord-transport #t
   'interceptor #t 'auto-turret #t 'point-defense-drone #t 'raven-repair-drone #t
   'adept-phase-shift #t 'disruptor-phased #t
   'changeling #t 'changeling-zealot #t 'changeling-marine #t 'changeling-marine-shield #t
   'changeling-zergling #t 'changeling-zergling-wings #t
   'kd8-charge #t 'parasitic-bomb-dummy #t 'oracle-stasis-trap #t 'stasis-ward #t
   'force-field #t 'broodling-escort #t))

(define (ms-hash-unit-type-sym u)
  (cond
    [(hash? u)
     (define raw (hash-ref u 'type 'unknown))
     (cond
       [(symbol? raw) raw]
       [(string? raw) (string->symbol (string-downcase raw))]
       [else 'unknown])]
    [(symbol? u) u]
    [(string? u) (string->symbol (string-downcase u))]
    [else 'unknown]))

(define (ms-combat-unit-record? u)
  (and (hash? u)
       (let ([t (ms-hash-unit-type-sym u)])
         (and (not (hash-ref MS-NONCOMBAT-EXCLUDED-SET t #f))
              (not (sc2-non-combat-or-summon-sym? t))
              (not (eq? (hash-ref u 'is-hallucination #f) #t))
              (not (eq? (hash-ref u 'hallucination #f) #t))
              (not (eq? (hash-ref u 'hallucination? #f) #t))))))

(define (ms-mobile-detector-sym? s)
  (and (memq s '(observer observer-siege-mode overseer overseer-siege-mode raven)) #t))

(define (ms-observer-sym? s)
  (and (memq s '(observer observer-siege-mode)) #t))

(define (ms-th-struct-sym? s)
  (and (memq (sc2-canonical-structure-sym s)
             '(nexus hatchery lair hive command-center orbital-command planetary-fortress))
       #t))

(define (ms-cloak1-undetected? ce)
  (let ([cv (hash-ref ce 'cloak #f)])
    (or (eqv? cv 1) (eq? cv 'cloaked))))

;; Pure Layer-4 mobile detector cloak-intercept, army-escort, and home-stealth controller.
;; Consumes Layer 1 `frame-perception` (`#:perception`) when provided, falling back cleanly
;; to raw unit/building lists when `#f`.
;;
;; Returns `(values commands claimed-det-ids escorted-det-ids)`:
;;   - `commands`: ordered list of S-expression tactical commands to emit
;;   - `claimed-det-ids`: list of mobile detector tag IDs claimed by cloak/home/escort logic
;;   - `escorted-det-ids`: `seteqv` of detector tag IDs dispatched for army escort (for lease updates)
(define (plan-mobile-detector-cloak-and-home-escort
         #:perception [fp #f]
         #:owm [owm #f]
         #:stealth-state [stealth-st #f]
         #:ally-units ally-units
         #:ally-buildings ally-bldgs
         #:combat-units combat-units
         #:enemy-units enemy-units
         #:enemy-buildings enemy-bldgs
         #:base-x base-x
         #:base-y base-y
         #:enemy-x enemy-x
         #:enemy-y enemy-y
         #:frame frame
         #:enemy-race [obs-enemy-race 'Unknown]
         #:shimmer-ripples [raw-shimmer-ripples '()]
         #:requires-detection? [tech-requires-detection? #f]
         #:turtle-posterior [turtle-post 0.0]
         #:burrow-mine-count [burrow-mine-cnt 0]
         #:has-enemy-burrow-or-sh-counter? [has-enemy-burrow-or-sh-counter? #f]
         #:attack-target-xy [escort-atk-xy #f]
         #:already-claimed-ids [already-claimed-ids (seteqv)]
         #:map-width [map-w 200.0]
         #:map-height [map-h 200.0])
  (define has-fp? (frame-perception? fp))
  (define fbx (to-fl base-x))
  (define fby (to-fl base-y))
  (define safe-ally-units (if (list? ally-units) ally-units '()))
  (define safe-ally-bldgs (if (list? ally-bldgs) ally-bldgs '()))
  (define safe-combat-units (if (list? combat-units) combat-units '()))
  (define safe-enemy-units (if (list? enemy-units) enemy-units '()))
  (define safe-enemy-bldgs (if (list? enemy-bldgs) enemy-bldgs '()))
  (define safe-already-claimed (if (set? already-claimed-ids) already-claimed-ids (seteqv)))
  (define eff-atk-xy
    (or escort-atk-xy (cons (to-fl enemy-x) (to-fl enemy-y))))
  (define eff-map-w (flmax 64.0 (to-fl map-w)))
  (define eff-map-h (flmax 64.0 (to-fl map-h)))

  (define emitted-rev '())
  (define (emit-all! cmds)
    (for ([c (in-list cmds)])
      (set! emitted-rev (cons c emitted-rev))))

  ;; Step 1: Undetected/detected cloaked units & Widow Mines (high-ground/mineral-line illumination).
  ;; Queens are outside `combat-units`, so include `has-ally-queen?` so Overseers illuminate
  ;; mineral-line Widow Mines for defending Queens.
  (define has-ally-queen?
    (if has-fp?
        (pair? (frame-perception-ally-queens fp))
        (for/or ([u (in-list safe-ally-units)])
          (and (hash? u) (eq? (ms-hash-unit-type-sym u) 'queen)))))
  (define has-ally-raven?
    (if has-fp?
        (for/or ([d (in-list (frame-perception-ally-detectors fp))])
          (and (hash? d) (eq? (sc2-canonical-unit-sym (ms-hash-unit-type-sym d)) 'raven)))
        (for/or ([u (in-list safe-ally-units)])
          (and (hash? u) (eq? (sc2-canonical-unit-sym (ms-hash-unit-type-sym u)) 'raven)))))
  (define any-cloak-or-wm-candidate?
    (if has-fp?
        (or (pair? (frame-perception-enemy-cloaked-or-burrowed fp))
            (> (fp-enemy-count fp 'widow-mine) 0)
            (> (fp-enemy-count fp 'widow-mine-burrowed) 0))
        (pair? safe-enemy-units)))
  (define undetected-cloak-enemies
    (if (and any-cloak-or-wm-candidate?
             (or (pair? safe-combat-units) has-ally-queen? has-ally-raven?))
        (for/list ([e (in-list safe-enemy-units)]
                   #:when (and (hash? e)
                               (real? (hash-ref e 'x #f))
                               (real? (hash-ref e 'y #f))
                               (let ([cv (hash-ref e 'cloak #f)]
                                     [cs (sc2-canonical-unit-sym (ms-hash-unit-type-sym e))])
                                 (or (eqv? cv 1) (eqv? cv 2)
                                     (eq? cv 'cloaked) (eq? cv 'cloaked-detected)
                                     (memq cs '(widow-mine widow-mine-burrowed))))))
          e)
        '()))
  (define cloak-det-ids '())
  (define escorted-ids-acc (seteqv))

  (define enemy-aa-pts
    (if (pair? undetected-cloak-enemies)
        (append
         (for/list ([e (in-list safe-enemy-units)]
                    #:when (and (hash? e)
                                (ms-combat-unit-record? e)
                                (real? (hash-ref e 'x #f))
                                (real? (hash-ref e 'y #f))
                                (sc2-unit-can-attack-air?
                                 (sc2-canonical-unit-sym (ms-hash-unit-type-sym e)))))
           (list (exact->inexact (hash-ref e 'x 9999.0))
                 (exact->inexact (hash-ref e 'y 9999.0))
                 (and (memq (sc2-canonical-unit-sym (ms-hash-unit-type-sym e))
                            '(widow-mine widow-mine-burrowed))
                      #t)))
         (for/list ([eb (in-list safe-enemy-bldgs)]
                    #:when (and (hash? eb)
                                (real? (hash-ref eb 'x #f))
                                (real? (hash-ref eb 'y #f))
                                (memq (sc2-canonical-structure-sym (ms-hash-unit-type-sym eb))
                                      '(missile-turret photon-cannon spore-crawler bunker))))
           (list (exact->inexact (hash-ref eb 'x 9999.0))
                 (exact->inexact (hash-ref eb 'y 9999.0))
                 #f)))
        '()))

  (define owned-th-coords
    (for/list ([b (in-list (if has-fp? (frame-perception-ally-ths fp) safe-ally-bldgs))]
               #:when (and (hash? b)
                           (real? (hash-ref b 'x #f))
                           (real? (hash-ref b 'y #f))
                           (or has-fp? (ms-th-struct-sym? (ms-hash-unit-type-sym b)))))
      (cons (exact->inexact (hash-ref b 'x fbx))
            (exact->inexact (hash-ref b 'y fby)))))
  (define spread-multi-base?
    (and (>= (length owned-th-coords) 2)
         (for/or ([a (in-list owned-th-coords)])
           (for/or ([b (in-list owned-th-coords)])
             (fl> (dist2d-fl (car a) (cdr a) (car b) (cdr b)) 14.0)))))

  (define det-source-list
    (if has-fp? (frame-perception-ally-detectors fp) safe-ally-units))

  ;; Step 2: Direct mobile detector intercept & AA standoff against visible cloaked / Mine threats
  (when (pair? undetected-cloak-enemies)
    (define true-undet-cloaks (filter ms-cloak1-undetected? undetected-cloak-enemies))
    (define other-cloaks
      (filter (lambda (ce) (not (ms-cloak1-undetected? ce))) undetected-cloak-enemies))
    (define enemy-det-pts
      (if has-fp?
          (for/list ([d (in-list (frame-perception-enemy-detectors fp))]
                     #:when (and (hash? d)
                                 (real? (hash-ref d 'x #f))
                                 (real? (hash-ref d 'y #f))))
            (cons (exact->inexact (hash-ref d 'x 9999.0))
                  (exact->inexact (hash-ref d 'y 9999.0))))
          (append
           (for/list ([d (in-list safe-enemy-units)]
                      #:when (and (hash? d)
                                  (real? (hash-ref d 'x #f))
                                  (real? (hash-ref d 'y #f))
                                  (ms-mobile-detector-sym? (ms-hash-unit-type-sym d))))
             (cons (exact->inexact (hash-ref d 'x 9999.0))
                   (exact->inexact (hash-ref d 'y 9999.0))))
           (for/list ([d (in-list safe-enemy-bldgs)]
                      #:when (and (hash? d)
                                  (real? (hash-ref d 'x #f))
                                  (real? (hash-ref d 'y #f))
                                  (memq (sc2-canonical-structure-sym (ms-hash-unit-type-sym d))
                                        '(missile-turret photon-cannon spore-crawler))))
             (cons (exact->inexact (hash-ref d 'x 9999.0))
                   (exact->inexact (hash-ref d 'y 9999.0)))))))
    (define det-candidates-raw
      (for/list ([u (in-list det-source-list)]
                 #:when (and (hash? u)
                             (ms-mobile-detector-sym? (ms-hash-unit-type-sym u))
                             (real? (hash-ref u 'x #f))
                             (real? (hash-ref u 'y #f))
                             (not (and (eq? (sc2-canonical-unit-sym (ms-hash-unit-type-sym u)) 'raven)
                                       (ms-hash-raven-active-spell? u)))))
        u))
    (define obs-split-active?
      (and spread-multi-base?
           (>= (count (lambda (u) (ms-observer-sym? (ms-hash-unit-type-sym u)))
                      det-candidates-raw)
               2)))
    (define det-sort-targets
      (if (pair? true-undet-cloaks) true-undet-cloaks undetected-cloak-enemies))
    (define det-candidates
      (if obs-split-active?
          (sort det-candidates-raw <
                #:key (lambda (u)
                        (define ux0 (exact->inexact (hash-ref u 'x fbx)))
                        (define uy0 (exact->inexact (hash-ref u 'y fby)))
                        (for/fold ([m +inf.0]) ([ce (in-list det-sort-targets)])
                          (flmin m (dist2d-fl ux0 uy0
                                              (exact->inexact (hash-ref ce 'x 9999.0))
                                              (exact->inexact (hash-ref ce 'y 9999.0)))))))
          det-candidates-raw))
    (define-values (det-cloak-cmds claimed-det-ids _obs-pts)
      (for/fold ([acc '()] [cids '()] [obs-pts '()])
                ([u (in-list det-candidates)])
        (define did (hash-ref u 'id -1))
        (define dx0 (exact->inexact (hash-ref u 'x fbx)))
        (define dy0 (exact->inexact (hash-ref u 'y fby)))
        (define is-obs-u? (ms-observer-sym? (ms-hash-unit-type-sym u)))
        (define is-raven-u? (eq? (sc2-canonical-unit-sym (ms-hash-unit-type-sym u)) 'raven))
        (define (scan-cloak-pool pool max-d2)
          (for/fold ([bx 0.0] [by 0.0] [bd2 max-d2] [twm? #f] [tdt? #f] [found? #f])
                    ([ce (in-list pool)])
            (define ex0 (exact->inexact (hash-ref ce 'x 9999.0)))
            (define ey0 (exact->inexact (hash-ref ce 'y 9999.0)))
            (define covered-by-other-obs?
              (and obs-split-active?
                   is-obs-u?
                   (pair? obs-pts)
                   (for/or ([pt (in-list obs-pts)])
                     (fl<= (dist2d-fl ex0 ey0 (car pt) (cdr pt)) 12.0))))
            (if covered-by-other-obs?
                (values bx by bd2 twm? tdt? found?)
                (let* ([ddx (fl- ex0 dx0)]
                       [ddy (fl- ey0 dy0)]
                       [d2 (fl+ (fl* ddx ddx) (fl* ddy ddy))]
                       [csym (sc2-canonical-unit-sym (ms-hash-unit-type-sym ce))]
                       [is-wm? (and (memq csym '(widow-mine widow-mine-burrowed)) #t)]
                       [is-dt? (eq? csym 'dark-templar)])
                  (if (fl< d2 bd2)
                      (values ex0 ey0 d2 is-wm? is-dt? #t)
                      (values bx by bd2 twm? tdt? found?))))))
        (define-values (cx cy bd2 target-is-wm? target-is-dt? found-cloak?)
          (let ([undet-max-d2 (if (or is-obs-u? is-raven-u?) 3600.0 576.0)]
                [other-max-d2 (if is-obs-u? 784.0 (if is-raven-u? 2500.0 576.0))])
            (let-values ([(ux1 uy1 ud2 uwm? udt? ufound?)
                          (scan-cloak-pool true-undet-cloaks undet-max-d2)])
              (if ufound?
                  (values ux1 uy1 ud2 uwm? udt? #t)
                  (scan-cloak-pool other-cloaks other-max-d2)))))
        (if (and (exact-integer? did) (> did 0) found-cloak?)
            (let* ([non-wm-aa-near?
                    (and (pair? enemy-aa-pts)
                         (for/or ([ap (in-list enemy-aa-pts)])
                           (and (not (third ap))
                                (let ([adx (fl- cx (first ap))]
                                      [ady (fl- cy (second ap))])
                                  (fl<= (fl+ (fl* adx adx) (fl* ady ady)) 110.25)))))]
                   [aa-near-cloak?
                    (and (pair? enemy-aa-pts)
                         (for/or ([ap (in-list enemy-aa-pts)])
                           (define adx (fl- cx (first ap)))
                           (define ady (fl- cy (second ap)))
                           (fl<= (fl+ (fl* adx adx) (fl* ady ady)) 110.25)))]
                   [obs-enemy-det-near?
                    (and is-obs-u?
                         (pair? enemy-det-pts)
                         (for/or ([dp (in-list enemy-det-pts)])
                           (define ddx (fl- cx (car dp)))
                           (define ddy (fl- cy (cdr dp)))
                           (define ddx0 (fl- dx0 (car dp)))
                           (define ddy0 (fl- dy0 (cdr dp)))
                           (or (fl<= (fl+ (fl* ddx ddx) (fl* ddy ddy)) 196.0)
                               (fl<= (fl+ (fl* ddx0 ddx0) (fl* ddy0 ddy0)) 196.0))))]
                   [det-needs-aa-standoff? (or (not is-obs-u?) obs-enemy-det-near?)]
                   [eff-non-wm-aa-near? (and det-needs-aa-standoff? non-wm-aa-near?)]
                   [eff-aa-near-cloak? (and det-needs-aa-standoff? aa-near-cloak?)]
                   ;; Uncloaked Overseer/Raven (or detected Observer within 14t of enemy detector)
                   ;; holds 9.5t (standoff-r2=96.04, lim2=67.24) vs non-WM AA; Raven with 0 AA
                   ;; closes to <= 5.0t (3.5t nominal); cloaked Observer without enemy detectors
                   ;; holds 5.5t (or 6.8t vs Mines).
                   [wm-only-drop? (and target-is-wm? (not eff-non-wm-aa-near?))]
                   [standoff-r (cond [eff-non-wm-aa-near? 9.5]
                                     [wm-only-drop? 6.8]
                                     [eff-aa-near-cloak? 9.5]
                                     [is-raven-u? MS-RAVEN-MINERAL-CLOSE-TARGET]
                                     [else 5.5])]
                   [standoff-r2 (cond [eff-non-wm-aa-near? 96.04]
                                      [wm-only-drop? 56.25]
                                      [eff-aa-near-cloak? 96.04]
                                      [is-raven-u? 25.0] ; physics: 5.0t^2 closure threshold
                                      [else 36.0])]
                   [closest-violating-aa
                    (and eff-aa-near-cloak?
                         (let ([lim2 (if wm-only-drop? 33.64 67.24)])
                           (for/fold ([best #f] [best-d2 +inf.0] #:result best)
                                     ([ap (in-list enemy-aa-pts)])
                             (define adx (fl- dx0 (first ap)))
                             (define ady (fl- dy0 (second ap)))
                             (define ad2 (fl+ (fl* adx adx) (fl* ady ady)))
                             (if (and (fl<= ad2 lim2) (fl< ad2 best-d2))
                                 (values ap ad2)
                                 (values best best-d2)))))]
                   [too-close-aa? (and closest-violating-aa #t)]
                   [next-obs-pts (if is-obs-u? (cons (cons cx cy) obs-pts) obs-pts)]
                   ;; Defensive Raven mineral-line anchor (`7-9t` behind Marines over mineral line
                   ;; while enemy DTs are present) prevents forward Raven drift/snipes!
                   [raven-dt-anchor
                    (and is-raven-u?
                         target-is-dt?
                         (let* ([dt-pts
                                 (for/list ([ce (in-list undetected-cloak-enemies)]
                                            #:when (and (eq? (sc2-canonical-unit-sym (ms-hash-unit-type-sym ce)) 'dark-templar)
                                                        (fl<= (dist2d-fl cx cy
                                                                         (exact->inexact (hash-ref ce 'x 9999.0))
                                                                         (exact->inexact (hash-ref ce 'y 9999.0)))
                                                              9.5)))
                                   (cons (exact->inexact (hash-ref ce 'x cx))
                                         (exact->inexact (hash-ref ce 'y cy))))]
                                [def-pts
                                 (for/list ([cu (in-list safe-combat-units)]
                                            #:when (and (hash? cu)
                                                        (not (eqv? (hash-ref cu 'id -1) did))
                                                        (real? (hash-ref cu 'x #f)) (real? (hash-ref cu 'y #f))
                                                        (fl<= (dist2d-fl cx cy
                                                                         (exact->inexact (hash-ref cu 'x fbx))
                                                                         (exact->inexact (hash-ref cu 'y fby)))
                                                              22.0)))
                                   (cons (exact->inexact (hash-ref cu 'x fbx))
                                         (exact->inexact (hash-ref cu 'y fby))))]
                                [wrk-pts
                                 (for/list ([au (in-list safe-ally-units)]
                                            #:when (and (hash? au)
                                                        (memq (sc2-canonical-unit-sym (ms-hash-unit-type-sym au)) '(scv probe drone))
                                                        (real? (hash-ref au 'x #f)) (real? (hash-ref au 'y #f))
                                                        (fl<= (dist2d-fl cx cy
                                                                         (exact->inexact (hash-ref au 'x fbx))
                                                                         (exact->inexact (hash-ref au 'y fby)))
                                                              24.0)))
                                   (cons (exact->inexact (hash-ref au 'x fbx))
                                         (exact->inexact (hash-ref au 'y fby))))]
                                [min-pts
                                 (if (pair? wrk-pts)
                                     wrk-pts
                                     (filter (lambda (th) (fl<= (dist2d-fl cx cy (car th) (cdr th)) 24.0))
                                             owned-th-coords))]
                                [aa-xy-pts (map (lambda (ap) (cons (first ap) (second ap))) enemy-aa-pts)])
                           (and (or (pair? def-pts) (pair? min-pts))
                                (let-values ([(ax ay rx ry close-mode?)
                                              (compute-raven-dt-mineral-anchor-pt
                                               cx cy dt-pts def-pts min-pts aa-xy-pts 4.0 (fl- (flmin eff-map-w eff-map-h) 4.0))])
                                  (vector ax ay rx ry dt-pts aa-xy-pts close-mode?)))))]
                   ;; Shelter Observer +1.5t behind friendly AA defenders when all cloaked threats
                   ;; are already revealed and defenders sit within 9.0t of target.
                   [behind-aa-pt
                    (and (not eff-aa-near-cloak?)
                         is-obs-u?
                         (null? true-undet-cloaks)
                         (let ([aa-def
                                (filter (lambda (au)
                                          (and (hash? au)
                                               (real? (hash-ref au 'x #f))
                                               (real? (hash-ref au 'y #f))
                                               (memq (sc2-canonical-unit-sym (ms-hash-unit-type-sym au))
                                                     '(stalker phoenix archon void-ray))))
                                        safe-combat-units)])
                           (and (pair? aa-def)
                                (let* ([n (exact->inexact (length aa-def))]
                                       [acx (/ (for/sum ([au (in-list aa-def)])
                                                 (exact->inexact (hash-ref au 'x fbx)))
                                               n)]
                                       [acy (/ (for/sum ([au (in-list aa-def)])
                                                 (exact->inexact (hash-ref au 'y fby)))
                                               n)]
                                       [d-aa-e (dist2d-fl acx acy cx cy)]
                                       [d-obs-e (flsqrt bd2)])
                                  (and (fl<= d-aa-e 9.0)
                                       (fl< d-obs-e (fl- d-aa-e 0.5))
                                       (let* ([vx (fl- acx cx)]
                                              [vy (fl- acy cy)]
                                              [vd (flmax 0.1 d-aa-e)])
                                         (cons (safe-tile-coord (fl+ acx (fl* 1.5 (fl/ vx vd))) acx)
                                               (safe-tile-coord (fl+ acy (fl* 1.5 (fl/ vy vd))) acy))))))))])
              (cond
                [too-close-aa?
                 (define rx (first closest-violating-aa))
                 (define ry (second closest-violating-aa))
                 (define rdx (fl- dx0 rx))
                 (define rdy (fl- dy0 ry))
                 (define rd (flmax 0.5 (flsqrt (fl+ (fl* rdx rdx) (fl* rdy rdy)))))
                 (define back-step (flmin 2.5 (flmax 0.8 (fl- (if wm-only-drop? 7.5 10.0) rd))))
                 (define tx (safe-tile-coord (fl+ dx0 (fl* back-step (fl/ rdx rd))) dx0))
                 (define ty (safe-tile-coord (fl+ dy0 (fl* back-step (fl/ rdy rd))) dy0))
                 (values (cons (list 'move did tx ty) acc) (cons did cids) next-obs-pts)]
                [raven-dt-anchor
                 (define ax (vector-ref raven-dt-anchor 0))
                 (define ay (vector-ref raven-dt-anchor 1))
                 (define rx (vector-ref raven-dt-anchor 2))
                 (define ry (vector-ref raven-dt-anchor 3))
                 (define dt-pts (vector-ref raven-dt-anchor 4))
                 (define aa-xy (vector-ref raven-dt-anchor 5))
                 (define close-mode? (vector-ref raven-dt-anchor 6))
                 (define d-rv-dt (flsqrt bd2))
                 (define rear-proj (fl+ (fl* (fl- dx0 cx) rx) (fl* (fl- dy0 cy) ry)))
                 (define rv-aa-safe?
                   (not (for/or ([ap (in-list aa-xy)]) (fl< (dist2d-fl dx0 dy0 (car ap) (cdr ap)) 9.5))))
                 (define all-dts-det?
                   (for/and ([p (in-list dt-pts)]) (fl<= (dist2d-fl dx0 dy0 (car p) (cdr p)) 10.0)))
                 (define rv-safe-here?
                   (if close-mode?
                       (and rv-aa-safe?
                            all-dts-det?
                            (or (fl<= d-rv-dt MS-RAVEN-MINERAL-CLOSE-MAX)
                                (and (pair? aa-xy)
                                     (fl<= (dist2d-fl dx0 dy0 ax ay) 2.0)))
                            (fl<= (dist2d-fl dx0 dy0 ax ay) 2.0))
                       (and rv-aa-safe?
                            all-dts-det?
                            (fl>= d-rv-dt MS-RAVEN-DT-ANCHOR-MIN)
                            (fl<= d-rv-dt MS-RAVEN-DT-ANCHOR-MAX)
                            (fl> rear-proj 0.0)
                            (fl<= (dist2d-fl dx0 dy0 ax ay) 2.2))))
                 (if rv-safe-here?
                     (values acc (cons did cids) next-obs-pts)
                     (values (cons (list 'move did (safe-tile-coord ax dx0) (safe-tile-coord ay dy0)) acc)
                             (cons did cids)
                             next-obs-pts))]
                [behind-aa-pt
                 (values (cons (list 'move did (car behind-aa-pt) (cdr behind-aa-pt)) acc)
                         (cons did cids)
                         next-obs-pts)]
                [(fl> bd2 standoff-r2)
                 (let* ([d (flsqrt bd2)]
                        [step (flmax 1.0 (fl- d standoff-r))]
                        [tx (safe-tile-coord (fl+ dx0 (fl* step (fl/ (fl- cx dx0) d))) dx0)]
                        [ty (safe-tile-coord (fl+ dy0 (fl* step (fl/ (fl- cy dy0) d))) dy0)])
                   (values (cons (list 'move did tx ty) acc) (cons did cids) next-obs-pts))]
                [else
                 (values acc (cons did cids) next-obs-pts)]))
            (values acc cids obs-pts))))
    (set! cloak-det-ids claimed-det-ids)
    (when (pair? det-cloak-cmds)
      (emit-all! det-cloak-cmds)))

  ;; Step 3: Mobile Detector Army Escort & Home Stealth Defense (including Multi-Base Observer Split)
  (let* ([ally-all-dets
          (for/list ([u (in-list det-source-list)]
                     #:when (and (hash? u)
                                 (not (eq? (hash-ref u 'is-hallucination #f) #t))
                                 (not (eq? (hash-ref u 'hallucination? #f) #t))
                                 (not (eq? (hash-ref u 'hallucination #f) #t))
                                 (ms-mobile-detector-sym? (ms-hash-unit-type-sym u))
                                 (real? (hash-ref u 'x #f))
                                 (real? (hash-ref u 'y #f))))
            u)]
         [ally-obs-list
          (filter (lambda (u) (ms-observer-sym? (ms-hash-unit-type-sym u)))
                  ally-all-dets)]
         [eff-th-coords-obs
          (if (pair? owned-th-coords)
              owned-th-coords
              (list (cons fbx fby)))]
         [home-cloak-or-drop-enemies
          (if (null? ally-all-dets)
              '()
              (for/list ([e (in-list safe-enemy-units)]
                         #:when (and (hash? e)
                                     (real? (hash-ref e 'x #f))
                                     (real? (hash-ref e 'y #f))
                                     (let ([esym (sc2-canonical-unit-sym (ms-hash-unit-type-sym e))]
                                           [cv (hash-ref e 'cloak #f)])
                                       (or (memq esym '(banshee dark-templar ghost lurker-burrowed lurker-mp-burrowed
                                                        warp-prism warp-prism-phasing))
                                           (eq? (hash-ref e 'cloaked #f) #t)
                                           (eqv? cv 1) (eqv? cv 2)
                                           (eq? cv 'cloaked) (eq? cv 'cloaked-detected)
                                           (= (hash-ref e 'display-type 1) 3)))
                                     (let ([ex (exact->inexact (hash-ref e 'x 9999.0))]
                                           [ey (exact->inexact (hash-ref e 'y 9999.0))])
                                       (for/or ([th (in-list eff-th-coords-obs)])
                                         (fl<= (dist2d-fl ex ey (car th) (cdr th)) 24.0)))))
                e))]
         [obs-shimmer-ripples
          (if (list? raw-shimmer-ripples)
              (filter (lambda (r)
                        (and (hash? r) (real? (hash-ref r 'x #f)) (real? (hash-ref r 'y #f))))
                      raw-shimmer-ripples)
              '())]
         [home-shimmer-near?
          (for/or ([r (in-list obs-shimmer-ripples)])
            (let ([rx (exact->inexact (hash-ref r 'x 9999.0))]
                  [ry (exact->inexact (hash-ref r 'y 9999.0))])
              (for/or ([th (in-list eff-th-coords-obs)])
                (fl<= (dist2d-fl rx ry (car th) (cdr th)) 24.0))))]
         [owm-req-det?
          (cond
            [(opponent-world-model? owm)
             (define s (opponent-world-model-last-summary owm))
             (and (opponent-world-summary? s)
                  (opponent-world-summary-requires-detection? s))]
            [(opponent-world-summary? owm)
             (opponent-world-summary-requires-detection? owm)]
            [(owm-control-signals? owm)
             (owm-control-signals-requires-detection? owm)]
            [else #f])]
         [eff-requires-detection?
          (or tech-requires-detection? owm-req-det?)]
         [enemy-warp-prism-now?
          (or (> (owm-or-fp-enemy-count owm fp 'warp-prism) 0)
              (and (not has-fp?)
                   (for/or ([e (in-list safe-enemy-units)])
                     (and (hash? e)
                          (memq (sc2-canonical-unit-sym (ms-hash-unit-type-sym e))
                                '(warp-prism warp-prism-phasing))))))]
         [proactive-pvp-home-obs?
          (and (>= (length ally-obs-list) 2)
               (pair? owned-th-coords)
               (eq? obs-enemy-race 'Protoss)
               (>= frame (SC2-SECONDS->FRAMES 187.5)))] ; pro-data: ~3:07 PvP Dark Shrine arrival window
         [any-enemy-stealth-unit-now?
          (or (> (+ (owm-or-fp-enemy-count owm fp 'banshee)
                    (owm-or-fp-enemy-count owm fp 'dark-templar)
                    (owm-or-fp-enemy-count owm fp 'ghost)
                    (owm-or-fp-enemy-count owm fp 'widow-mine)
                    (owm-or-fp-enemy-count owm fp 'lurker))
                 0)
              (and (not has-fp?)
                   (for/or ([e (in-list safe-enemy-units)])
                     (and (hash? e)
                          (memq (sc2-canonical-unit-sym (ms-hash-unit-type-sym e))
                                '(banshee dark-templar ghost widow-mine widow-mine-burrowed
                                  lurker lurker-mp lurker-burrowed lurker-mp-burrowed))))))]
         [any-enemy-stealth-bldg-now?
          (or (> (+ (owm-or-fp-enemy-count owm fp 'dark-shrine)
                    (owm-or-fp-enemy-count owm fp 'lurker-den)
                    (owm-or-fp-enemy-count owm fp 'ghost-academy))
                 0)
              (and (not has-fp?)
                   (for/or ([eb (in-list safe-enemy-bldgs)])
                     (and (hash? eb)
                          (memq (sc2-canonical-structure-sym (ms-hash-unit-type-sym eb))
                                '(dark-shrine lurker-den lurker-den-mp ghost-academy))))))]
         [stealth-mem-vec
          (if (not (mode-stealth-state? stealth-st))
              #f
              (let* ([cur-f (if (real? frame) (inexact->exact (truncate frame)) 0)]
                     [ttl-f (SC2-SECONDS->FRAMES 90.0)] ; physics: 90.0s stealth-escort fog memory TTL
                     [prev (hash-ref stealth-escort-memory-table stealth-st #f)]
                     [ok? (and (vector? prev)
                               (= (vector-length prev) 4)
                               (>= cur-f (vector-ref prev 0)))]
                     [wp-f (if enemy-warp-prism-now? cur-f (if ok? (vector-ref prev 1) -99999))]
                     [su-f (if any-enemy-stealth-unit-now? cur-f (if ok? (vector-ref prev 2) -99999))]
                     [sb-f (if any-enemy-stealth-bldg-now? cur-f (if ok? (vector-ref prev 3) -99999))]
                     [nv (vector cur-f wp-f su-f sb-f)])
                (hash-set! stealth-escort-memory-table stealth-st nv)
                (vector (<= (- cur-f wp-f) ttl-f)
                        (<= (- cur-f su-f) ttl-f)
                        (<= (- cur-f sb-f) ttl-f))))]
         [enemy-warp-prism-any?
          (or enemy-warp-prism-now?
              (and stealth-mem-vec (vector-ref stealth-mem-vec 0)))]
         [any-enemy-stealth-unit?
          (or any-enemy-stealth-unit-now?
              (and stealth-mem-vec (vector-ref stealth-mem-vec 1)))]
         [any-enemy-stealth-bldg?
          (or any-enemy-stealth-bldg-now?
              (and stealth-mem-vec (vector-ref stealth-mem-vec 2)))]
         [confirmed-cloak-threat?
          (and (pair? ally-obs-list)
               (or (pair? home-cloak-or-drop-enemies)
                   (pair? obs-shimmer-ripples)
                   enemy-warp-prism-any?
                   proactive-pvp-home-obs?
                   eff-requires-detection?
                   (pair? undetected-cloak-enemies)
                   any-enemy-stealth-unit?
                   any-enemy-stealth-bldg?))]
         [ally-raven-list
          (filter (lambda (u)
                    (and (eq? (sc2-canonical-unit-sym (ms-hash-unit-type-sym u)) 'raven)
                         (not (ms-hash-raven-active-spell? u))))
                  ally-all-dets)]
         [raven-unseen-mineral-pts
          (if (null? ally-raven-list)
              '()
              (let* ([vis-noncloak-pts
                      (append
                       (for/list ([e (in-list safe-enemy-units)]
                                  #:when (and (hash? e)
                                              (real? (hash-ref e 'x #f))
                                              (real? (hash-ref e 'y #f))
                                              (not (= (hash-ref e 'display-type 1) 4))
                                              (ms-combat-unit-record? e)
                                              (let ([cv (hash-ref e 'cloak #f)])
                                                (and (not (eqv? cv 1)) (not (eqv? cv 2))
                                                     (not (eq? cv 'cloaked)) (not (eq? cv 'cloaked-detected))
                                                     (not (eq? (hash-ref e 'cloaked #f) #t))
                                                     (not (eq? (hash-ref e 'burrowed #f) #t))))))
                         (cons (exact->inexact (hash-ref e 'x 9999.0))
                               (exact->inexact (hash-ref e 'y 9999.0))))
                       (for/list ([eb (in-list safe-enemy-bldgs)]
                                  #:when (and (hash? eb)
                                              (real? (hash-ref eb 'x #f))
                                              (real? (hash-ref eb 'y #f))
                                              (not (= (hash-ref eb 'display-type 1) 4))
                                              (memq (sc2-canonical-structure-sym (ms-hash-unit-type-sym eb))
                                                    '(photon-cannon bunker spine-crawler planetary-fortress))))
                         (cons (exact->inexact (hash-ref eb 'x 9999.0))
                               (exact->inexact (hash-ref eb 'y 9999.0)))))]
                     [dmg-workers
                      (for/list ([u (in-list safe-ally-units)]
                                 #:when (and (hash? u)
                                             (real? (hash-ref u 'x #f))
                                             (real? (hash-ref u 'y #f))
                                             (memq (sc2-canonical-unit-sym (ms-hash-unit-type-sym u))
                                                   '(scv probe drone))
                                             (let ([wx (exact->inexact (hash-ref u 'x fbx))]
                                                   [wy (exact->inexact (hash-ref u 'y fby))]
                                                   [ua? (or (eq? (hash-ref u 'under-attack? #f) #t)
                                                            (eq? (hash-ref u 'under-attack #f) #t))]
                                                   [hp (or (hash-ref u 'hp #f) (hash-ref u 'health #f))]
                                                   [mhp (or (hash-ref u 'max-hp #f) (hash-ref u 'health-max #f))])
                                               (and (or ua?
                                                        (and (real? hp) (real? mhp)
                                                             (> mhp 0)
                                                             (< (exact->inexact hp) (- (exact->inexact mhp) 0.5))))
                                                    (for/or ([th (in-list eff-th-coords-obs)])
                                                      (fl<= (dist2d-fl wx wy (car th) (cdr th)) 12.0))
                                                    (not (for/or ([ep (in-list vis-noncloak-pts)])
                                                           (fl<= (dist2d-fl wx wy (car ep) (cdr ep))
                                                                 MS-RAVEN-UNSEEN-ENEMY-CLEAR)))))))
                        (cons (exact->inexact (hash-ref u 'x fbx))
                              (exact->inexact (hash-ref u 'y fby))))])
                (if (null? dmg-workers)
                    '()
                    (let ([n (exact->inexact (length dmg-workers))])
                      (list (cons (/ (for/sum ([p (in-list dmg-workers)]) (car p)) n)
                                  (/ (for/sum ([p (in-list dmg-workers)]) (cdr p)) n)))))))]
         [home-stealth-active?
          (and (or (pair? home-cloak-or-drop-enemies)
                   home-shimmer-near?
                   (pair? raven-unseen-mineral-pts))
               #t)]
         [escort-required?
          (and (pair? ally-all-dets)
               (or (>= turtle-post 0.45)
                   (>= burrow-mine-cnt 1)
                   has-enemy-burrow-or-sh-counter?
                   confirmed-cloak-threat?
                   eff-requires-detection?
                   enemy-warp-prism-any?
                   any-enemy-stealth-unit?
                   any-enemy-stealth-bldg?))]
         [run-army-escort!
          (lambda (eff-home-stealth?)
            (when escort-required?
              (define claimed-det-set
                (for/fold ([s (for/seteqv ([did (in-list cloak-det-ids)]) did)])
                          ([d (in-list ally-all-dets)])
                  (define did (hash-ref d 'id -1))
                  (if (and (exact-integer? did) (> did 0) (set-member? safe-already-claimed did))
                      (set-add s did)
                      s)))
              (define-values (escort-cmds escorted-ids)
                (plan-mobile-detector-army-escort
                 #:detectors ally-all-dets
                 #:combat-units safe-combat-units
                 #:enemy-units safe-enemy-units
                 #:enemy-buildings safe-enemy-bldgs
                 #:own-townhall-pts eff-th-coords-obs
                 #:attack-target-xy eff-atk-xy
                 #:active-home-stealth? eff-home-stealth?
                 #:escort-required? #t
                 #:claimed-ids claimed-det-set
                 #:map-width eff-map-w
                 #:map-height eff-map-h))
              (when (pair? escort-cmds)
                (emit-all! escort-cmds))
              (when (and (set? escorted-ids) (> (set-count escorted-ids) 0))
                (for ([did (in-set escorted-ids)])
                  (when (and (exact-integer? did) (> did 0))
                    (unless (memv did cloak-det-ids)
                      (set! cloak-det-ids (cons did cloak-det-ids)))
                    (set! escorted-ids-acc (set-add escorted-ids-acc did)))))))])
    (define escort-ran? #f)
    ;; When home has ZERO active stealth/drop threats, escort the forward main army FIRST
    ;; (even with sole Observer/Overseer/Raven), leaving remaining Observers for home guard.
    (when (not home-stealth-active?)
      (run-army-escort! #f)
      (set! escort-ran? #t))
    (when confirmed-cloak-threat?
      (define def-aa-units
        (for/list ([u (in-list safe-combat-units)]
                   #:when (and (hash? u)
                               (real? (hash-ref u 'x #f))
                               (real? (hash-ref u 'y #f))
                               (memq (sc2-canonical-unit-sym (ms-hash-unit-type-sym u))
                                     '(stalker phoenix archon high-templar void-ray sentry))))
          u))
      (define home-def-aa-units
        (filter (lambda (u)
                  (define ux (exact->inexact (hash-ref u 'x fbx)))
                  (define uy (exact->inexact (hash-ref u 'y fby)))
                  (for/or ([th (in-list eff-th-coords-obs)])
                    (fl<= (dist2d-fl ux uy (car th) (cdr th)) 26.0)))
                def-aa-units))
      (define primary-home-threat
        (and (pair? home-cloak-or-drop-enemies)
             (argmin (lambda (e)
                       (define ex (exact->inexact (hash-ref e 'x fbx)))
                       (define ey (exact->inexact (hash-ref e 'y fby)))
                       (define esym (sc2-canonical-unit-sym (ms-hash-unit-type-sym e)))
                       (define prio-bias (if (memq esym '(dark-templar banshee)) -8.0 0.0))
                       (+ prio-bias
                          (for/fold ([m +inf.0]) ([th (in-list eff-th-coords-obs)])
                            (flmin m (dist2d-fl ex ey (car th) (cdr th))))))
                     home-cloak-or-drop-enemies)))
      (define-values (ax ay leash-dist)
        (cond
          [primary-home-threat
           (define ptx (exact->inexact (hash-ref primary-home-threat 'x fbx)))
           (define pty (exact->inexact (hash-ref primary-home-threat 'y fby)))
           (define aa-cx
             (and (pair? home-def-aa-units)
                  (/ (for/sum ([u (in-list home-def-aa-units)])
                       (exact->inexact (hash-ref u 'x fbx)))
                     (exact->inexact (length home-def-aa-units)))))
           (define aa-cy
             (and (pair? home-def-aa-units)
                  (/ (for/sum ([u (in-list home-def-aa-units)])
                       (exact->inexact (hash-ref u 'y fby)))
                     (exact->inexact (length home-def-aa-units)))))
           (define all-cloak-within-aa?
             (and aa-cx aa-cy
                  (fl<= (dist2d-fl aa-cx aa-cy ptx pty) 9.5)
                  (for/and ([ce (in-list undetected-cloak-enemies)])
                    (fl<= (dist2d-fl aa-cx aa-cy
                                     (exact->inexact (hash-ref ce 'x ptx))
                                     (exact->inexact (hash-ref ce 'y pty)))
                          9.5))))
           (define pht-sym (sc2-canonical-unit-sym (ms-hash-unit-type-sym primary-home-threat)))
           (define pht-ground-only-cloak? (and (memq pht-sym '(banshee dark-templar)) #t))
           (cond
             [pht-ground-only-cloak?
              (if (and aa-cx aa-cy)
                  (let* ([dx (fl- aa-cx ptx)]
                         [dy (fl- aa-cy pty)]
                         [d (flmax 0.1 (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))]
                         [pull (flmin 3.5 d)])
                    (values (safe-tile-coord (fl+ ptx (fl* pull (fl/ dx d))) ptx)
                            (safe-tile-coord (fl+ pty (fl* pull (fl/ dy d))) pty)
                            2.5))
                  (values ptx pty 2.5))]
             [all-cloak-within-aa?
              (let* ([dx (fl- aa-cx ptx)]
                     [dy (fl- aa-cy pty)]
                     [d (flmax 0.1 (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))])
                (values (safe-tile-coord (fl+ aa-cx (fl* 1.5 (fl/ dx d))) aa-cx)
                        (safe-tile-coord (fl+ aa-cy (fl* 1.5 (fl/ dy d))) aa-cy)
                        2.5))]
             [else
              (values ptx pty 4.0)])]
          [(pair? obs-shimmer-ripples)
           (define sr0
             (argmin (lambda (r)
                       (for/fold ([m +inf.0]) ([th (in-list eff-th-coords-obs)])
                         (flmin m (dist2d-fl (exact->inexact (hash-ref r 'x fbx))
                                             (exact->inexact (hash-ref r 'y fby))
                                             (car th) (cdr th)))))
                     obs-shimmer-ripples))
           (values (exact->inexact (hash-ref sr0 'x fbx))
                   (exact->inexact (hash-ref sr0 'y fby))
                   4.0)]
          [(pair? home-def-aa-units)
           (define n (exact->inexact (length home-def-aa-units)))
           (values (/ (for/sum ([u (in-list home-def-aa-units)])
                        (exact->inexact (hash-ref u 'x fbx)))
                      n)
                   (/ (for/sum ([u (in-list home-def-aa-units)])
                        (exact->inexact (hash-ref u 'y fby)))
                      n)
                   5.5)]
          [(and (<= (length ally-obs-list) 1)
                (not enemy-warp-prism-any?)
                (or (pair? undetected-cloak-enemies) any-enemy-stealth-unit?))
           ;; Sole Observer with 0 home threats / 0 home defenders and an active mid-map stealth
           ;; enemy: do NOT yank back to an empty safe Nexus; let counter-burrow fly onto it.
           (values #f #f 0.0)]
          [(pair? owned-th-coords)
           (define front-th
             (argmax (lambda (th) (dist2d-fl (car th) (cdr th) fbx fby))
                     owned-th-coords))
           (values (car front-th) (cdr front-th) 5.5)]
          [(pair? def-aa-units)
           (define n (exact->inexact (length def-aa-units)))
           (values (/ (for/sum ([u (in-list def-aa-units)])
                        (exact->inexact (hash-ref u 'x fbx)))
                      n)
                   (/ (for/sum ([u (in-list def-aa-units)])
                        (exact->inexact (hash-ref u 'y fby)))
                      n)
                   5.5)]
          [else
           (values fbx fby 5.5)]))
      (when (and ax ay)
        (define closest-any-obs
          (and (pair? ally-obs-list)
               (argmin (lambda (o)
                         (dist2d-fl (exact->inexact (hash-ref o 'x fbx))
                                    (exact->inexact (hash-ref o 'y fby))
                                    ax ay))
                       ally-obs-list)))
        (define closest-any-oid (if closest-any-obs (hash-ref closest-any-obs 'id -1) -1))
        (define home-already-covered-by-cloak-det?
          (and home-stealth-active?
               (exact-integer? closest-any-oid)
               (> closest-any-oid 0)
               (memv closest-any-oid cloak-det-ids)
               #t))
        (define avail-home-obs
          (if home-already-covered-by-cloak-det?
              '()
              (filter (lambda (o)
                        (define oid (hash-ref o 'id -1))
                        (and (exact-integer? oid) (> oid 0) (not (memv oid cloak-det-ids))))
                      ally-obs-list)))
        (define home-obs
          (and (pair? avail-home-obs)
               (argmin (lambda (o)
                         (dist2d-fl (exact->inexact (hash-ref o 'x fbx))
                                    (exact->inexact (hash-ref o 'y fby))
                                    ax ay))
                       avail-home-obs)))
        (define hoid
          (cond
            [home-already-covered-by-cloak-det? closest-any-oid]
            [home-obs (hash-ref home-obs 'id -1)]
            [else -1]))
        (define home-obs-claimed? home-already-covered-by-cloak-det?)
        (when (and home-obs
                   (exact-integer? hoid)
                   (> hoid 0)
                   (not (memv hoid cloak-det-ids)))
          (define ox (exact->inexact (hash-ref home-obs 'x fbx)))
          (define oy (exact->inexact (hash-ref home-obs 'y fby)))
          (when (fl> (dist2d-fl ox oy ax ay) leash-dist)
            (emit-all! (list (list 'move hoid
                                   (safe-tile-coord ax ox)
                                   (safe-tile-coord ay oy)))))
          (set! cloak-det-ids (cons hoid cloak-det-ids))
          (set! home-obs-claimed? #t))
        ;; Under active home stealth, now that Detector #1 guards home, dispatch Detector #2 to
        ;; escort the forward main army BEFORE the secondary empty-base Observer #2 pull.
        (when (not escort-ran?)
          (run-army-escort! (not home-obs-claimed?))
          (set! escort-ran? #t))
        ;; Multi-Base Observer Split: anchor any remaining unclaimed Observer over the second
        ;; threatened/unattended Nexus (> 14t from (ax, ay)).
        (when (and (>= (length ally-obs-list) 2)
                   (>= (length owned-th-coords) 2))
          (define free-obs-2
            (filter (lambda (o)
                      (define oid (hash-ref o 'id -1))
                      (and (exact-integer? oid)
                           (> oid 0)
                           (not (eqv? oid hoid))
                           (not (memv oid cloak-det-ids))))
                    ally-obs-list))
          (when (pair? free-obs-2)
            (define sec-threats
              (filter (lambda (e)
                        (fl> (dist2d-fl (exact->inexact (hash-ref e 'x ax))
                                        (exact->inexact (hash-ref e 'y ay))
                                        ax ay)
                             14.0))
                      home-cloak-or-drop-enemies))
            (define sec-shimmers
              (filter (lambda (r)
                        (fl> (dist2d-fl (exact->inexact (hash-ref r 'x ax))
                                        (exact->inexact (hash-ref r 'y ay))
                                        ax ay)
                             14.0))
                      obs-shimmer-ripples))
            (define sec-bases
              (filter (lambda (th)
                        (fl> (dist2d-fl (car th) (cdr th) ax ay) 14.0))
                      owned-th-coords))
            (define-values (ax2 ay2 leash2)
              (cond
                [(pair? sec-threats)
                 (define st0
                   (argmin (lambda (e)
                             (define ex (exact->inexact (hash-ref e 'x ax)))
                             (define ey (exact->inexact (hash-ref e 'y ay)))
                             (for/fold ([m +inf.0]) ([th (in-list owned-th-coords)])
                               (flmin m (dist2d-fl ex ey (car th) (cdr th)))))
                           sec-threats))
                 (values (exact->inexact (hash-ref st0 'x ax))
                         (exact->inexact (hash-ref st0 'y ay))
                         4.0)]
                [(pair? sec-shimmers)
                 (define sr2 (car sec-shimmers))
                 (values (exact->inexact (hash-ref sr2 'x ax))
                         (exact->inexact (hash-ref sr2 'y ay))
                         4.0)]
                [(pair? sec-bases)
                 (define b2
                   (argmax (lambda (th) (dist2d-fl (car th) (cdr th) ax ay))
                           sec-bases))
                 (values (car b2) (cdr b2) 5.5)]
                [else (values #f #f 0.0)]))
            (when (and ax2 ay2)
              (define home-obs-2
                (argmin (lambda (o)
                          (dist2d-fl (exact->inexact (hash-ref o 'x fbx))
                                     (exact->inexact (hash-ref o 'y fby))
                                     ax2 ay2))
                        free-obs-2))
              (define hoid2 (hash-ref home-obs-2 'id -1))
              (when (and (exact-integer? hoid2) (> hoid2 0))
                (define o2x (exact->inexact (hash-ref home-obs-2 'x fbx)))
                (define o2y (exact->inexact (hash-ref home-obs-2 'y fby)))
                (when (fl> (dist2d-fl o2x o2y ax2 ay2) leash2)
                  (emit-all! (list (list 'move hoid2
                                         (safe-tile-coord ax2 o2x)
                                         (safe-tile-coord ay2 o2y)))))
                (set! cloak-det-ids (cons hoid2 cloak-det-ids))))))))
    ;; Living Raven shimmer-ripple & unseen-mineral-line-damage closure (<= 5.0t over
    ;; threatened mineral line / shimmer with >= 9.5t enemy AA standoff and active-spell guard).
    (when (and (pair? ally-raven-list)
               (or (pair? obs-shimmer-ripples) (pair? raven-unseen-mineral-pts)))
      (define free-ravens
        (filter (lambda (rv)
                  (define rid (hash-ref rv 'id -1))
                  (and (exact-integer? rid) (> rid 0)
                       (not (memv rid cloak-det-ids))
                       (not (set-member? safe-already-claimed rid))))
                ally-raven-list))
      (when (pair? free-ravens)
        (define target-pt
          (cond
            [(pair? obs-shimmer-ripples)
             (define sr0
               (argmin (lambda (r)
                         (for/fold ([m +inf.0]) ([th (in-list eff-th-coords-obs)])
                           (flmin m (dist2d-fl (exact->inexact (hash-ref r 'x fbx))
                                               (exact->inexact (hash-ref r 'y fby))
                                               (car th) (cdr th)))))
                       obs-shimmer-ripples))
             (cons (exact->inexact (hash-ref sr0 'x fbx))
                   (exact->inexact (hash-ref sr0 'y fby)))]
            [else (car raven-unseen-mineral-pts)]))
        (define stx (car target-pt))
        (define sty (cdr target-pt))
        (define chosen-rv
          (argmin (lambda (rv)
                    (dist2d-fl (exact->inexact (hash-ref rv 'x fbx))
                               (exact->inexact (hash-ref rv 'y fby))
                               stx sty))
                  free-ravens))
        (define rid (hash-ref chosen-rv 'id -1))
        (define rvx (exact->inexact (hash-ref chosen-rv 'x fbx)))
        (define rvy (exact->inexact (hash-ref chosen-rv 'y fby)))
        (define aa-xy-all
          (append
           (for/list ([e (in-list safe-enemy-units)]
                      #:when (and (hash? e)
                                  (ms-combat-unit-record? e)
                                  (real? (hash-ref e 'x #f))
                                  (real? (hash-ref e 'y #f))
                                  (not (= (hash-ref e 'display-type 1) 4))
                                  (sc2-unit-can-attack-air?
                                   (sc2-canonical-unit-sym (ms-hash-unit-type-sym e)))))
             (cons (exact->inexact (hash-ref e 'x 9999.0))
                   (exact->inexact (hash-ref e 'y 9999.0))))
           (for/list ([eb (in-list safe-enemy-bldgs)]
                      #:when (and (hash? eb)
                                  (real? (hash-ref eb 'x #f))
                                  (real? (hash-ref eb 'y #f))
                                  (not (= (hash-ref eb 'display-type 1) 4))
                                  (memq (sc2-canonical-structure-sym (ms-hash-unit-type-sym eb))
                                        '(missile-turret photon-cannon spore-crawler bunker))))
             (cons (exact->inexact (hash-ref eb 'x 9999.0))
                   (exact->inexact (hash-ref eb 'y 9999.0))))))
        (define min-pts-rv
          (let ([wrks (for/list ([au (in-list safe-ally-units)]
                                 #:when (and (hash? au)
                                             (memq (sc2-canonical-unit-sym (ms-hash-unit-type-sym au)) '(scv probe drone))
                                             (real? (hash-ref au 'x #f)) (real? (hash-ref au 'y #f))
                                             (fl<= (dist2d-fl stx sty
                                                              (exact->inexact (hash-ref au 'x fbx))
                                                              (exact->inexact (hash-ref au 'y fby)))
                                                   24.0)))
                        (cons (exact->inexact (hash-ref au 'x fbx))
                              (exact->inexact (hash-ref au 'y fby))))])
            (if (pair? wrks) wrks (list (cons stx sty)))))
        (define-values (ax ay _rx _ry _close?)
          (compute-raven-dt-mineral-anchor-pt
           stx sty (list (cons stx sty)) '() min-pts-rv aa-xy-all
           4.0 (fl- (flmin eff-map-w eff-map-h) 4.0)))
        (define rv-aa-safe?
          (not (for/or ([ap (in-list aa-xy-all)])
                 (fl< (dist2d-fl rvx rvy (car ap) (cdr ap)) 9.5))))
        (define already-close?
          (and rv-aa-safe?
               (or (fl<= (dist2d-fl rvx rvy stx sty) MS-RAVEN-MINERAL-CLOSE-MAX)
                   (and (pair? aa-xy-all)
                        (fl<= (dist2d-fl rvx rvy ax ay) 2.0)))
               (fl<= (dist2d-fl rvx rvy ax ay) 2.0)))
        (unless already-close?
          (emit-all! (list (list 'move rid (safe-tile-coord ax rvx) (safe-tile-coord ay rvy)))))
        (set! cloak-det-ids (cons rid cloak-det-ids))))
    ;; Non-Observer races (Terran Raven / Zerg Overseer) under active home stealth
    (when (not escort-ran?)
      (run-army-escort! home-stealth-active?)))

  (values (reverse emitted-rev) cloak-det-ids escorted-ids-acc))
