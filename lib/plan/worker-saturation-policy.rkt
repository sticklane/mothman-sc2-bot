#lang racket/base

;; =============================================================================
;; `lib/plan/worker-saturation-policy.rkt`
;; Architecture Phase C2 (Loop 66) -- Pure L2a Worker, Gas, Rally & MULE
;; Saturation Policy Leaf (L0-Only)
;;
;; Architectural Purity (Guard `9h`):
;;   - Pure `#lang racket/base` L2a leaf importing ONLY Racket stdlib + L0
;;     (`../sc2-game-constants.rkt`, `../sc2-common.rkt`).
;;   - ZERO imports of `sc2-protobuf-ws.rkt`, `bot-runtime.rkt`,
;;     `priority-macro-brain.rkt`, `econ-ledger.rkt`, `engine/*`, `tactics/*`,
;;     or any other `plan/*` module.
;;   - Encapsulates ALL 20 mutable saturation trackers cleanly inside
;;     `worker-sat-state` (with automatic frame-rewind reset) so callers/tests
;;     can isolate multiple states with zero module-global interference.
;;
;; Sub-sections preserved with 100% parity + Loop 66 hysteresis feedback:
;;   - Sec 0 : 3-Race TownHall `RALLY_WORKERS` (`'rally-workers`, 3690)
;;   - Sec 0a: Zero-gas-freeze rescue (300f latch, rotation, 180f stuck refresh)
;;             & 8s (`180f`) 0-worker live-geyser auto-resat
;;   - Sec 0b: Offline/mined-out base worker evacuation (`'harvest-gather`, urgent)
;;   - Sec 1 : Idle worker recovery onto under-saturated online bases (or safe
;;             map minerals when owned bases are mined out)
;;   - Sec 2 : Flow-balanced gas building refill toward `G*` (`compute-flow-balanced-gas-target`,
;;             respecting physical mined-out / 6w mineral backbone, `112f` pull->fill
;;             opposite cooldown, and `#:gas-starvation-boost?` 2w/step fallback)
;;   - Sec 3 : Inter-base over-saturated mineral transfer (`<= 6048` early natural
;;             split + `> 6048` strict `>= +2` over-sat, `2x` cd on APM backoff)
;;   - Sec 4 : Flow-balanced gas pullback toward `G*` (`+-1w` deadband hysteresis +
;;             `112f` opposite cooldown, preserving mined-out evacuation)
;;   - Sec 5 : Idle MULE re-tasking onto nearby safe mineral patches
;; =============================================================================

(require "../perception/worker-route.rkt"
         (only-in "../perception/frame-perception.rkt"
                  frame-perception-enemy-all-grid fp-grid-for-each-within
                  fp-entry-bldg? fp-entry-unit fp-entry-sym fp-entry-hallucination?)
         racket/flonum
         racket/list
         racket/math
         racket/set
         (only-in "../macro/macro-types.rkt"
                  macro-step-output-flow-report macro-step-output-bo-front
                  flow-stoichiometry-report-mineral-demand-rate
                  flow-stoichiometry-report-gas-demand-rate
                  flow-stoichiometry-report-target-gas-workers)
         (only-in "../../builds/schema.rkt"
                  bo-front-result? bo-front-result-active-gas-pull-count)
         (only-in "../sc2-game-constants.rkt"
                  SC2-SECONDS->FRAMES sc2-min-cost sc2-supply-cost sc2-unit-total-cost-pair
                  SC2-IDEAL-WORKERS-PER-MINERAL-LINE
                  SC2-IDEAL-WORKERS-PER-GEYSER
                  SC2-BASE-RESOURCE-RADIUS
                  SC2-GAS-HARVESTER-EXCLUSION-RADIUS)
         (only-in "../sc2-common.rkt"
                  safe-int
                  safe-real))

(provide
 mineral-line-pressure update-mineral-line-threat!
 worker-rush-defender-cost worker-rush-miner-floor pool-miner-reserve prepool-worker-budget
 worker-defense-miner-reserve
 (struct-out worker-sat-state)
 make-worker-sat-state
 reset-worker-sat-state!
 (struct-out sat-worker-info)
 (struct-out sat-base-info)
 (struct-out sat-gas-info)
 (struct-out sat-mineral-info)
 (struct-out sat-mule-info)
 (struct-out sat-directive)
 builder-candidates make-builder-selector reachable-defense-anchor
 worker-return-batches
 compute-flow-balanced-gas-target
 evaluate-worker-saturation-policy!
 evaluate-worker-saturation-proposals
 commit-worker-saturation-directives!
 worker-sat-gas-pull-latch-box
 mineral-starved-gas-pull-active?
 mineral-starved-gas-target-harvesters
 SC2-LEGAL-MINERAL-OWN-TH-MAX-DIST
 SC2-LEGAL-MINERAL-ENEMY-TH-MIN-DIST
 mineral-legal-for-gather?)

;; Apply the same weapon eligibility to the immediate mining line and
;; the wider siege perimeter. A nearby flight must not close the only
;; destination to which mineral-line defense can send workers.
(define (mineral-line-pressure fp x y combat-unit-record?)
  (define workers 0)
  (define inner 0.0)
  (define outer 0.0)
  (fp-grid-for-each-within
   (frame-perception-enemy-all-grid fp) x y 16.0 ; physics: outer siege radius
   (lambda (entry d2)
     (define near? (fl<= d2 169.0)) ; physics: 13 tile anti-worker radius squared
     (define unit (fp-entry-unit entry))
     (define sym (fp-entry-sym entry))
     (cond
       [(fp-entry-hallucination? entry) (void)]
       [(fp-entry-bldg? entry)
        (when (and (memq sym '(photon-cannon bunker spine-crawler planetary-fortress))
                   (>= (hash-ref unit 'build-progress 1.0) 0.85)) ; pro-data: active static threat
          (set! outer (+ outer (if (eq? sym 'planetary-fortress) 400.0 200.0))) ; physics: static siege weight
          (when near? (set! inner (+ inner 200.0))))] ; physics: static pressure weight
       [(air-only-weapons? sym) (void)]
       [(memq sym '(probe scv drone))
        (when near? (set! workers (add1 workers)))]
       [(eq? sym 'disruptor-phased)
        (set! outer (+ outer 300.0)) ; physics: purification nova
        (when near? (set! inner (+ inner 300.0)))]
       [else
        (define cost (sc2-unit-total-cost-pair sym '(100 . 0)))
        (define value (max 50.0 (+ (car cost) (* 1.5 (cdr cost))))) ; physics: gas-weighted combat value
        (when (combat-unit-record? unit #f) (set! outer (+ outer value)))
        (when (and near?
                   (not (memq sym '(overlord overseer overseer-siege-mode overlord-transport
                                    observer observer-siege-mode warp-prism warp-prism-phasing
                                    medivac viper raven larva egg cocoon adept-phase-shift
                                    changeling changeling-zealot changeling-marine
                                    changeling-marine-shield changeling-zergling changeling-zergling-wings))))
          (set! inner (+ inner value)))])))
  (values (+ inner (if (>= workers 3) (* 40.0 workers) 0.0)) ; pro-data: ignore isolated enemy workers
          outer workers))

;; Macro assigns builders before defense updates its worker assignments.
;; An evacuating worker stays unavailable until defense releases it, even
;; when the only other workers are returning cargo or on retry cooldown.
(define (builder-candidates workers frame claimed-builders evacuating
                            active-scout-wid pending-scout-wid proxy-wtags
                            prefer-proxy? ret-wht failed-builder-cd-ht)
  (define avail
    (filter (lambda (w)
              (define wid (hash-ref w 'id 0)) ; physics: 0 null tag
              (and (> wid 0) ; physics: positive worker tag
                   (not (set-member? claimed-builders wid))
                   (not (hash-has-key? evacuating wid))
                   (not (and active-scout-wid (= wid active-scout-wid)))
                   (not (and pending-scout-wid (= wid pending-scout-wid)))
                   (or prefer-proxy? (not (set-member? proxy-wtags wid)))))
            workers))
  (define non-ret-avail
    (if (and (not prefer-proxy?)
             (or (> (hash-count ret-wht) 0)
                 (> (hash-count failed-builder-cd-ht) 0))) ; physics: >0 returning or stalled-cooldown builders
        (let ([hw (filter (lambda (w)
                            (define wid (hash-ref w 'id 0)) ; physics: 0 null tag
                            (and (not (hash-has-key? ret-wht wid))
                                 (> frame (hash-ref failed-builder-cd-ht wid -1)))) ; governor-param: rotate away from stalled builder for 448f (#5198877)
                          avail)])
          (if (pair? hw) hw avail))
        avail))
  (if (and prefer-proxy? (not (set-empty? proxy-wtags)))
      (let ([pw (filter (lambda (w) (set-member? proxy-wtags (hash-ref w 'id 0))) non-ret-avail)])
        (if (pair? pw) pw non-ret-avail))
      non-ret-avail))

;; A map's natural stays in the plan even after its town hall falls.
;; Defend the nearest remaining base if the approach is under fire.
;; Final placement can move the site, so check the actual builder too.
(define (reachable-defense-anchor fp bases target)
  (cond
    [(and (pair? bases) (pair? target) (real? (car target)) (real? (cdr target)))
     (define x (fl-num (car target)))
     (define y (fl-num (cdr target)))
     (define (distance p) (fl-dist (fl-num (car p)) (fl-num (cdr p)) x y))
     (define nearest (argmin distance bases))
     (if (and (> (distance nearest) SC2-BASE-RESOURCE-RADIUS)
              (worker-route-exposed? fp (car nearest) (cdr nearest) x y))
         nearest
         target)]
    [else target]))

;; Select before claiming a worker. A local construction site can also be
;; under fire, even when the chosen town hall is still safe.
;; Scouts and dedicated proxies have their own mission and abort rules.
(define (make-builder-selector fp home base-x base-y carrying? #:siege-zones [zones null])
  (define exposed? (make-worker-route-check fp home #:siege-zones zones))
  (lambda (candidates tx ty mission)
    (define x (fl-num tx))
    (define y (fl-num ty))
    (define (wx w) (fl-num (hash-ref w 'x base-x)))
    (define (wy w) (fl-num (hash-ref w 'y base-y)))
    (define (distance w) (fl-dist (wx w) (wy w) x y))
    (define (cost w)
      (+ (if (carrying? w) 18.0 0.0) ; physics: allow a worker to return cargo
         (if (< (+ (hash-ref w 'hp 40.0) (hash-ref w 'shield 0.0)) 20.0) 60.0 0.0) ; physics: protect wounded builders
         (distance w)))
    (define (reachable? w)
      (or (memq mission '(scout proxy))
          (not (exposed? (wx w) (wy w) x y #:gas-end (and (eq? mission 'geyser) 'destination)))))
    (and (pair? candidates)
         (let ([best (argmin cost candidates)])
           (if (reachable? best)
               best
               (for/first ([w (in-list (sort candidates < #:key cost #:cache-keys? #t))]
                           #:when (and (not (eq? best w)) (reachable? w)))
                 w))))))

(define (worker-rush-defender-cost race posture slots supply-left
                                   #:ready [ready (hasheq)] #:larvae [larvae 0] #:units [units (hasheq)])
  ;; Use the same producer and observed order counts as the macro engine.
  ;; The caller applies the income floor only during worker melee.
  (cond
    [(and (eq? race 'Zerg) (memq posture '(defend-rush defend-worker-rush))
          (positive? (hash-ref ready 'spawning-pool 0)))
     ;; Fund the four-Ling surround used by pool-miner-reserve. Each egg
     ;; already contributes two to the observed count. Price one Larva
     ;; and one supply per remaining pair against the pre-spend bank.
     (define missing (max 0 (- 4 (hash-ref units 'zergling 0)))) ; physics: two pairs
     (define pairs (min (quotient (+ missing 1) 2) larvae
                        (quotient (max 0 supply-left) (max 1 (sc2-supply-cost 'zergling)))))
     (* pairs (sc2-min-cost 'zergling))]
    [else
     (define unit
       (and (eq? posture 'defend-worker-rush)
            (case race
              [(Protoss) (and (positive? (hash-ref slots 'gateway 0)) 'zealot)]
              [(Terran) (and (positive? (hash-ref slots 'barracks 0)) 'marine)]
              [else #f])))
     (if (and unit (>= supply-left (sc2-supply-cost unit))) (sc2-min-cost unit) 0)]))

(define (worker-rush-miner-floor available minerals cost worker-melee? pool-floor)
  ;; Leave a patch staffed only while the defense still needs income.
  (define keep
    (if (and worker-melee? (< minerals cost))
        (min 2 (max 0 (- available 6))) ; governor-param: two per patch, six for the cohesive surround
        0))
  (min available (max keep pool-floor)))

(define (prepool-worker-budget pool? minerals available minimum #:engaged? engaged? #:nearby nearby)
  ;; Keep an existing surround staffed while a group is still inside the
  ;; base. A retreating pair or an isolated scout cannot draw replacements.
  (define defenders
    (if (and engaged? (>= nearby 3)) minimum 0)) ; governor-param: worker rush threshold
  (define miners
    (if (or pool? (>= minerals (sc2-min-cost 'spawning-pool)))
        0
        (min 2 (max 0 (- available defenders))))) ; physics: two miners per patch
  (values defenders miners))

(define (pool-miner-reserve
         race cur-mins-def
         #:pool? zerg-has-pool? #:ready? zerg-pool-ready?
         #:lings zerg-live-lings #:pending-and-live zerg-live-or-morphing-lings
         #:kite? zerg-prepool-kite-preserve? #:evacuating? zerg-prepool-all-evac?
         #:surround-budget surround-budget
         #:surround? zerg-prepool-surround-fight? #:force? prepool-pure-wr-surround-override?
         #:hold? active-worker-rush-hold? #:drones n-plateau-drones-pre
         #:rushers n-rushers-pre #:nearby-workers enemy-w-cnt-15t #:enemies eff-in-base-enemies)
  (cond
    [(not (eq? race 'Zerg)) 0] ; physics: 0 Zerg pool reserve on Terran/Protoss
    [zerg-prepool-kite-preserve?
     (if zerg-prepool-all-evac?
         0 ; physics: 0 stationary miners once Pool is down & funded or mineral pocket is invaded
         5)] ; pro-data: keep >=5 unthreatened miners harvesting toward Pool + 100M 4-Ling fund while kiting pre-Pool
    [(and zerg-prepool-surround-fight? (or prepool-pure-wr-surround-override? (>= n-rushers-pre 8)))
     surround-budget]
    [(and zerg-pool-ready?
          active-worker-rush-hold?
          (< zerg-live-lings 4) ; physics: <4 live Zerglings (wait for 4..6 Ling synchronized surround)
          (< (+ n-plateau-drones-pre (* 2 zerg-live-lings)) ; physics: Drones + 2*Zerglings fighting strength
             (max enemy-w-cnt-15t (length eff-in-base-enemies))))
     4] ; pro-data: keep >=4 miners when outnumbered post-Pool until >=4 Zerglings hatch
    [(and (not zerg-has-pool?)
          (< cur-mins-def 200) ; sc2-constant: 200M SpawningPool build cost
          (< zerg-live-or-morphing-lings 2)) ; physics: <2 live or morphing Zerglings
     3] ; pro-data: keep >=3 Zerg miners before SpawningPool exists so Pool starts <=48s
    [(and zerg-has-pool?
          (not zerg-pool-ready?)
          (< cur-mins-def 100) ; sc2-constant: 100M for 2x50M (4 Zerglings) on Pool completion
          (< zerg-live-or-morphing-lings 4)) ; physics: <4 live or morphing Zerglings
     2] ; pro-data: keep >=2 Zerg miners while SpawningPool is incomplete up to 100M
    [(and zerg-pool-ready?
          (< cur-mins-def 50) ; sc2-constant: 50M needed to morph 1st Zergling pair
          (< zerg-live-or-morphing-lings 2)) ; physics: <2 live or morphing Zerglings
     2] ; physics: keep >=2 Zerg miners when Pool is complete and <50M
    [else 0]))

;; The economic floor may reclaim idle capacity as a rush thins. Do not
;; dissolve an existing defense just because the eighth attacker died.
(define (worker-defense-miner-reserve available rushers previous
                                      #:minimum-defenders [minimum 0]
                                      #:funding-floor funding-floor
                                      #:cannon? cannon?
                                      #:evacuating? evacuating?
                                      #:worker-melee? worker-melee?)
  (define floor (min available funding-floor))
  (cond
    [cannon? (min 4 available)] ; governor-param: keep four miners during a cannon pull
    [(or evacuating? (>= rushers 8)) floor] ; governor-param: full evacuation or mass all-in
    [else
     (define retain
       (cond
         [(or (not worker-melee?) (zero? rushers)) 0]
         ;; An ongoing melee can outlast the mass rush. Keep up to two
         ;; defenders per remaining attacker while leaving a miner free.
         [(< rushers 3) ; governor-param: below the worker rush threshold
          (min previous (* 2 rushers) (max 0 (sub1 available)))]
         ;; Replace casualties before releasing spare workers back to mining.
         [else (min available (max minimum previous) (+ rushers 2))])) ; governor-param: rushers plus two defenders
     (max floor (min 6 (- available retain)))])) ; governor-param: restore up to six miners


;; =============================================================================
;; 1. Frozen Descriptor Structs & Per-Match Mutable State (`worker-sat-state`)
;; =============================================================================

(struct sat-worker-info
  (tag unit-type x y order-ability-id order-target-tag carrying-minerals? carrying-gas?
   excluded? lease-protected?)
  #:transparent)

(struct sat-base-info
  (tag unit-type x y ready? flying? assigned-harvesters ideal-harvesters
   enemy-threat-near? mineral-patch-tags)
  #:transparent)

(struct sat-gas-info
  (tag unit-type x y ready? vespene-contents assigned-harvesters ideal-harvesters
   nearest-base-tag enemy-threat-near?)
  #:transparent)

(struct sat-mineral-info
  (tag x y mineral-contents owner-base-tag safe-for-mule?)
  #:transparent)

(struct sat-mule-info
  (tag x y idle?)
  #:transparent)

;; Typed policy outputs translated 1:1 by wire codec into SC2 raw commands:
;;   kind = 'rally-workers   -> ability 3690 (unit-tags = (list th-tag), target-tag = patch-tag)
;;   kind = 'harvest-gather  -> ability 3666 (unit-tags = worker/mule tags, target-tag = target-tag)
(struct sat-directive
  (kind unit-tags target-tag urgent? reason)
  #:transparent)

(struct worker-sat-state
  (last-loop                      ;; (box exact-integer?)
   transfer-cooldown-until        ;; hasheqv: worker-tag -> loop
   gas-pull-hysteresis-latch      ;; (box boolean?)
   zero-gas-streak-start-loop     ;; (box (or/c #f exact-integer?))
   zero-gas-last-vespene          ;; (box (or/c #f exact-integer?))
   zero-gas-rescue-latch          ;; (box boolean?)
   zero-gas-rescue-rotation-idx   ;; (box exact-integer?)
   zero-gas-rescue-last-rotate    ;; (box (or/c #f exact-integer?))
   zero-gas-rescue-last-refresh   ;; (box (or/c #f exact-integer?))
   gas-bldg-zero-workers-since    ;; hasheqv: gas-tag -> loop
   th-worker-rally-target         ;; hasheqv: th-tag -> (vector dst-th-tag patch-tag last-loop was-flying?)
   evac-last-loop                 ;; hasheqv: grp-key -> loop
   idle-last-loop                 ;; hasheqv: worker-tag -> loop
   xfer-base-cooldown             ;; hasheqv: src-th-tag -> loop
   gas-rescue-last-loop           ;; hasheqv: gas-tag -> loop
   gas-fill-last-loop             ;; hasheqv: gas-tag -> (cons loop eff-assigned)
   gas-pull-last-loop             ;; (box (cons loop eff-active-gas-workers))
   gas-last-fill-global           ;; (box exact-integer?)
   gas-last-pull-global           ;; (box exact-integer?)
   mule-idle-last-loop            ;; hasheqv: mule-tag -> loop
   hazard-until                  ;; hall tag -> independent siege, mine or nuke deadline
   worker-patch-assignment)       ;; hasheqv: worker-tag -> mineral-tag
  #:transparent)

(define (make-worker-sat-state)
  (worker-sat-state
   (box 0)
   (make-hasheqv)
   (box #f)
   (box #f)
   (box #f)
   (box #f)
   (box 0)
   (box #f)
   (box #f)
   (make-hasheqv)
   (make-hasheqv)
   (make-hasheqv)
   (make-hasheqv)
   (make-hasheqv)
   (make-hasheqv)
   (make-hasheqv)
   (box (cons -1000 0))
   (box -1000)
   (box -1000)
   (make-hasheqv)
   (make-hasheqv)
   (make-hasheqv)))

(define PENDING-SAT-COMMITS-HT (make-weak-hasheq))
(define MIN-STARVED-LATCH-HT (make-weak-hasheq))
;; Unsent patch choices are neither cooldowns nor mining assignments.
(struct idle-request (base patch since))
(define idle-proposals (make-weak-hasheq))

(define (sat-sig-admitted? emitted-cmd-sigs actor-tag ability-id)
  (define ability-sym
    (if (= ability-id 3690) 'rally-workers 'harvest-gather)) ; physics: 3690=RALLY_WORKERS, 3666=HARVEST_GATHER
  (cond
    [(eq? emitted-cmd-sigs 'all) #t]
    [(not emitted-cmd-sigs) #f]
    [(procedure? emitted-cmd-sigs)
     (and (emitted-cmd-sigs actor-tag ability-id) #t)]
    [(hash? emitted-cmd-sigs)
     (or (and (hash-ref emitted-cmd-sigs (cons actor-tag ability-id) #f) #t)
         (and (hash-ref emitted-cmd-sigs (cons actor-tag ability-sym) #f) #t))]
    [(set? emitted-cmd-sigs)
     (or (set-member? emitted-cmd-sigs (cons actor-tag ability-id))
         (set-member? emitted-cmd-sigs (cons actor-tag ability-sym)))]
    [(list? emitted-cmd-sigs)
     (or (and (member (cons actor-tag ability-id) emitted-cmd-sigs) #t)
         (and (member (cons actor-tag ability-sym) emitted-cmd-sigs) #t))]
    [else #f]))

(define (commit-worker-saturation-directives! st emitted-cmd-sigs)
  (define staged (hash-ref PENDING-SAT-COMMITS-HT st '()))
  (hash-remove! PENDING-SAT-COMMITS-HT st)
  (define committed-count 0) ; governor-param: initial committed directive counter
  (for ([rec (in-list staged)])
    (define actor-tags (vector-ref rec 0)) ; governor-param: staged actor-tags slot
    (define ability-id (vector-ref rec 1)) ; governor-param: staged ability-id slot
    (define commit-proc (vector-ref rec 2)) ; governor-param: staged commit thunk slot
    (define admitted-tags
      (if (eq? emitted-cmd-sigs 'all)
          actor-tags
          (filter (lambda (t) (sat-sig-admitted? emitted-cmd-sigs t ability-id))
                  actor-tags)))
    (when (pair? admitted-tags)
      (set! committed-count (add1 committed-count))
      (commit-proc admitted-tags)))
  committed-count)

(define WSAT-SUBTICK-MEMO-HT (make-weak-hasheq))

(define (reset-worker-sat-state! st)
  (hash-remove! PENDING-SAT-COMMITS-HT st)
  (hash-remove! MIN-STARVED-LATCH-HT st)
  (hash-remove! idle-proposals st)
  (hash-remove! WSAT-SUBTICK-MEMO-HT st)
  (set-box! (worker-sat-state-last-loop st) 0) ; physics: frame 0 reset
  (hash-clear! (worker-sat-state-transfer-cooldown-until st))
  (set-box! (worker-sat-state-gas-pull-hysteresis-latch st) #f)
  (set-box! (worker-sat-state-zero-gas-streak-start-loop st) #f)
  (set-box! (worker-sat-state-zero-gas-last-vespene st) #f)
  (set-box! (worker-sat-state-zero-gas-rescue-latch st) #f)
  (set-box! (worker-sat-state-zero-gas-rescue-rotation-idx st) 0)
  (set-box! (worker-sat-state-zero-gas-rescue-last-rotate st) #f)
  (set-box! (worker-sat-state-zero-gas-rescue-last-refresh st) #f)
  (hash-clear! (worker-sat-state-gas-bldg-zero-workers-since st))
  (hash-clear! (worker-sat-state-th-worker-rally-target st))
  (hash-clear! (worker-sat-state-evac-last-loop st))
  (hash-clear! (worker-sat-state-idle-last-loop st))
  (hash-clear! (worker-sat-state-xfer-base-cooldown st))
  (hash-clear! (worker-sat-state-gas-rescue-last-loop st))
  (hash-clear! (worker-sat-state-gas-fill-last-loop st))
  (set-box! (worker-sat-state-gas-pull-last-loop st) (cons -1000 0))
  (set-box! (worker-sat-state-gas-last-fill-global st) -1000)
  (set-box! (worker-sat-state-gas-last-pull-global st) -1000)
  (hash-clear! (worker-sat-state-mule-idle-last-loop st))
  (hash-clear! (worker-sat-state-hazard-until st))
  (hash-clear! (worker-sat-state-worker-patch-assignment st))
  (void))

(define (worker-sat-gas-pull-latch-box st)
  (worker-sat-state-gas-pull-hysteresis-latch st))

;; =============================================================================
;; 2. Fast Flonum Geometry & Ability Predicates
;; =============================================================================

(define (fl-num v)
  (if (flonum? v)
      v
      (exact->inexact (safe-real v 0.0))))

(define (fl-dist x1 y1 x2 y2)
  (define dx (fl- x1 x2))
  (define dy (fl- y1 y2))
  (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))

(define (gather-ability-id? ab)
  (and (exact-integer? ab)
       (memv ab '(166 295 298 1183 3666))
       #t))

(define (return-ability-id? ab)
  (and (exact-integer? ab)
       (memv ab '(296 299 302 1184 3667))
       #t))

(define (attack-ability-id? ab)
  (and (exact-integer? ab)
       (memv ab '(23 3674 3675))
       #t))

;; The shared deadline also guides larva selection. A completed evacuation
;; can end the ordinary hold early, but cannot erase a separate hazard.
(define (update-mineral-line-threat! st deadlines tid frame
                                     #:x x #:y y #:home-x home-x #:home-y home-y
                                     #:pressure pressure
                                     #:outer-pressure outer #:enemy-workers workers
                                     #:defense defense #:damage? damage?
                                     #:evacuating? evacuating? #:cleared? cleared?
                                     #:mines? mines? #:nuke? nuke?)
  (define remote?
    (fl> (fl-dist (fl-num x) (fl-num y) (fl-num home-x) (fl-num home-y)) 16.0)) ; physics: outer town hall
  (define siege? (and remote? (>= outer 800.0) (> outer defense))) ; governor-param: heavy siege entry
  (define extended? (or siege? mines?))
  (define lethal? (or evacuating? extended? nuke?))
  (define prior (hash-ref deadlines tid #f))
  (define hazards (worker-sat-state-hazard-until st))
  (define hazard (hash-ref hazards tid #f))
  (define (remember! until)
    (when (positive? tid) (hash-set! deadlines tid until)))
  (define lower (* 0.85 (max 40.0 defense))) ; governor-param: lower pressure band
  (when (and hazard (<= hazard frame)) (hash-remove! hazards tid))
  (cond
    [(or lethal? damage? (and (> pressure 50.0) (> pressure (* 1.25 defense)))) ; governor-param: upper pressure band
     (define until (max (or hazard frame) (+ frame (if extended? 224 112)))) ; pro-data: siege/mine and ordinary evacuation holds
     (when (and (positive? tid) (or extended? nuke?)) (hash-set! hazards tid until))
     (remember! until)
     (if lethal? 'lethal #t)]
    [(and cleared? (zero? pressure) (zero? outer) (zero? workers))
     (cond
       [(and hazard (< frame hazard)) (remember! hazard) #t]
       [else (hash-remove! deadlines tid) #f])]
    [(and prior (< frame prior))
     (if (and remote? (>= outer 600.0) (> outer lower)) 'lethal #t)] ; governor-param: sustained siege
    [(and prior (> pressure lower))
     (remember! (+ frame 48)) ; governor-param: brief hold at the lower pressure band
     #t]
    [else (hash-remove! deadlines tid) #f]))

(define (threat-flag? v)
  (cond
    [(real? v) (> v 0.0)]
    [else (and v #t)]))

(define (threat-score v)
  (cond
    [(real? v) (fl-num v)]
    [v 1000.0]
    [else 0.0]))

(define (base-is-flying? b)
  (or (sat-base-info-flying? b)
      (memq (sat-base-info-unit-type b) '(command-center-flying orbital-command-flying))
      (memv (sat-base-info-unit-type b) '(136 134))))

(define (th-lethal-evac? th)
  (define v (sat-base-info-enemy-threat-near? th))
  (or (eq? v 'lethal)
      (and (real? v) (>= v 5000.0)))) ; physics: confirmed lethal overrun or HP-loss evacuation

;; A scout and workers displaced by different raids can be on opposite sides
;; of the same fight. Choose a route per worker before batching MOVE orders.
(define (worker-return-batches workers bases returning frame fp home
                               #:evacuating [evacuating (seteqv)] #:circles [circles null]
                               #:siege-zones [zones null])
  (define anchors
    (for/list ([b (in-list bases)]
               #:when (and (sat-base-info-ready? b)
                           (not (base-is-flying? b))
                           (not (th-lethal-evac? b))))
      b))
  (define exposed? (make-worker-route-check fp home #:circles circles #:siege-zones zones))
  (define groups (make-hasheq))
  (for ([w (in-list workers)] #:when (pair? anchors))
    (define id (sat-worker-info-tag w))
    (define last-frame (hash-ref returning id #f))
    (when (and last-frame (not (set-member? evacuating id))
               (>= (- frame last-frame)
                   (if (zero? (worker-ab w))
                       (SC2-SECONDS->FRAMES 2.14) ; governor-param: idle recovery
                       (SC2-SECONDS->FRAMES 5.0)))) ; governor-param: minimap cruise
      (define sx (sat-worker-info-x w))
      (define sy (sat-worker-info-y w))
      (define (distance b)
        (fl-dist (fl-num sx) (fl-num sy)
                 (fl-num (sat-base-info-x b)) (fl-num (sat-base-info-y b))))
      (define ordered (if (null? (cdr anchors)) anchors (sort anchors < #:key distance)))
      ;; After the origin falls a whole mineral line can become stranded
      ;; at once. Keep each worker pending until a route clears, even when
      ;; there is just one hall left. Only a sent order starts the retry timer.
      (define-values (quiet threatened)
        (partition (lambda (b) (not (threat-flag? (sat-base-info-enemy-threat-near? b)))) ordered))
      (define (clear? b)
        (not (exposed? sx sy (sat-base-info-x b) (sat-base-info-y b))))
      (define target (or (findf clear? quiet) (findf clear? threatened)))
      (when target
        (hash-update! groups target (lambda (ids) (cons id ids)) '()))))
  (for/list ([b (in-list anchors)] #:when (hash-has-key? groups b))
    (cons b (reverse (hash-ref groups b)))))

(define (worker-ab w)
  (safe-int (sat-worker-info-order-ability-id w) 0))

(define (worker-tgt w)
  (safe-int (sat-worker-info-order-target-tag w) 0))

(define (worker-idle? w)
  (= (worker-ab w) 0))

(define (classify-base-minerals b min-infos min-by-tag [radius 11.5] [max-patches 8])
  (define bx (fl-num (sat-base-info-x b)))
  (define by (fl-num (sat-base-info-y b)))
  (define btag (sat-base-info-tag b))
  (define explicit-tags (sat-base-info-mineral-patch-tags b))
  (define raw-mins
    (cond
      [(and (list? explicit-tags) (pair? explicit-tags))
       (for/list ([mtag (in-list explicit-tags)]
                  #:when (hash-has-key? min-by-tag mtag))
         (hash-ref min-by-tag mtag))]
      [else
       (for/list ([m (in-list min-infos)]
                  #:when (or (equal? (sat-mineral-info-owner-base-tag m) btag)
                             (fl<= (fl-dist bx by
                                            (fl-num (sat-mineral-info-x m))
                                            (fl-num (sat-mineral-info-y m)))
                                   radius)))
         m)]))
  (define with-dist
    (for/list ([m (in-list raw-mins)])
      (cons (fl-dist bx by (fl-num (sat-mineral-info-x m)) (fl-num (sat-mineral-info-y m))) m)))
  (define sorted-pairs (sort with-dist fl< #:key car))
  (define capped
    (map cdr (if (> (length sorted-pairs) max-patches)
                 (take sorted-pairs max-patches)
                 sorted-pairs)))
  (define near-cnt (quotient (length capped) 2))
  (values (take capped near-cnt) (drop capped near-cnt) capped))

;; =============================================================================
;; 2b. Closed-Form SC2 Flow-Balanced Gas Worker Target (Loop 88A)
;;     Replaces brittle static bank-threshold valves with pure SC2 harvest physics:
;;     r_M ~ 58 M/min per mineral worker, r_G ~ 54 G/min per gas worker, over a
;;     30s flow-balance horizon (60s when saving under gas-starvation-boost).
;; =============================================================================

(define SC2-MINERAL-FLOW-PER-WORKER 58.0) ; physics: SC2 2/patch mineral harvest rate (M/min/worker)
(define SC2-GAS-FLOW-PER-WORKER 54.0)     ; physics: SC2 3/geyser gas harvest rate (G/min/worker)
(define SC2-RICH-GAS-FLOW-MULT 2.0)       ; physics: Rich Vespene (`tid=344` / `*-rich`) yields 2.0x gas/worker
(define SC2-FLOW-HORIZON-MIN 0.5)         ; physics: 30s flow-balance horizon

(define (sat-gas-info-rich? gb)
  (and (sat-gas-info? gb)
       (or (memq (sat-gas-info-unit-type gb)
                 '(extractor-rich assimilator-rich refinery-rich rich-vespene-geyser))
           (memv (sat-gas-info-unit-type gb) '(1943 1994 1995 344)))
       #t))

(define (compute-flow-balanced-gas-target
         total-workers
         ready-gas-count
         cur-min
         cur-gas
         #:mineral-demand-rate [m-dem #f]
         #:gas-demand-rate [g-dem #f]
         #:desired-gas-workers [desired-gas-w #f]
         #:gas-starvation-boost? [gas-boost? #f]
         #:owned-mineral-count [owned-mins 8]
         #:rich-gas-count [rich-gas-count 0])
  (define n-w (max 0 (safe-int total-workers 0)))
  (define n-g (max 0 (safe-int ready-gas-count 0)))
  (define n-rich (min n-g (max 0 (safe-int rich-gas-count 0))))
  (define n-std (max 0 (- n-g n-rich)))
  (define max-slots
    (if (and (> n-rich 0) (not gas-boost?))
        (+ (* SC2-IDEAL-WORKERS-PER-GEYSER n-std)
           (inexact->exact (ceiling (* 0.5 SC2-IDEAL-WORKERS-PER-GEYSER n-rich))))
        (* SC2-IDEAL-WORKERS-PER-GEYSER n-g)))
  (define eff-gas-flow-per-w
    (if (> n-g 0)
        (fl* SC2-GAS-FLOW-PER-WORKER
             (fl/ (fl+ (exact->inexact n-std)
                       (fl* SC2-RICH-GAS-FLOW-MULT (exact->inexact n-rich)))
                  (exact->inexact n-g)))
        SC2-GAS-FLOW-PER-WORKER))
  (define m-bank (exact->inexact (max 0 (safe-int cur-min 0))))
  (define g-bank (exact->inexact (max 0 (safe-int cur-gas 0))))
  (define min-backbone-cap
    (if (and (> owned-mins 0) (> n-w 6))
        (- n-w 6)
        n-w))
  (define hard-cap-slots (min max-slots min-backbone-cap))
  (cond
    [(or (<= max-slots 0) (<= n-w 0)) 0]
    ;; Physical mined-out guard: no local base minerals left while holding surplus gas -> evacuate gas
    [(and (<= owned-mins 0) (fl> g-bank (fl* 2.0 (flmax 1.0 m-bank))) (fl>= g-bank 100.0)) ; physics: mined-out gas skew
     0]
    ;; Explicit declarative target from Layer 3 Escrow Engine
    [(and (real? desired-gas-w) (rational? desired-gas-w))
     (max 0 (min hard-cap-slots (inexact->exact (round (exact->inexact desired-gas-w)))))]
    [else
     (define has-explicit-dem?
       (and (real? m-dem) (rational? m-dem)
            (real? g-dem) (rational? g-dem)
            (fl> (fl+ (exact->inexact m-dem) (exact->inexact g-dem)) 0.0)))
     (define econ-cap (fl* (exact->inexact (max 1 n-w)) SC2-MINERAL-FLOW-PER-WORKER))
     (define-values (eff-m-dem eff-g-dem)
       (if has-explicit-dem?
           (values (flmax 1.0 (exact->inexact m-dem))
                   (flmax 0.0 (exact->inexact g-dem)))
           (let* ([g-share (if gas-boost? 0.36 0.25)]
                  [gd (fl* g-share econ-cap)]
                  [md (flmax 1.0 (fl- econ-cap gd))])
             (values md gd))))
     (define horizon-min
       (if (and gas-boost? (not has-explicit-dem?))
           (fl* 2.0 SC2-FLOW-HORIZON-MIN)
           SC2-FLOW-HORIZON-MIN))
     (define ratio (fl/ eff-g-dem eff-m-dem))
     (define excess-gas (flmax 0.0 (fl- g-bank (fl* m-bank ratio))))
     (define excess-min
       (if (fl> ratio 0.01)
           (flmax 0.0 (fl- m-bank (fl/ g-bank ratio)))
           0.0))
     (define m-need (flmax 0.0 (fl- (fl* eff-m-dem horizon-min) excess-min)))
     (define g-need (flmax 0.0 (fl- (fl* eff-g-dem horizon-min) excess-gas)))
     (define m-we (fl/ m-need SC2-MINERAL-FLOW-PER-WORKER))
     (define g-we (fl/ g-need eff-gas-flow-per-w))
     (define denom (fl+ m-we g-we))
     (define raw-g-frac
       (if (fl> denom 0.0)
           (fl/ g-we denom)
           (let ([fm (fl/ eff-m-dem SC2-MINERAL-FLOW-PER-WORKER)]
                 [fg (fl/ eff-g-dem eff-gas-flow-per-w)])
             (if (fl> (fl+ fm fg) 0.0) (fl/ fg (fl+ fm fg)) 0.0))))
     (define raw-target
       (inexact->exact (round (fl* (exact->inexact n-w) raw-g-frac))))
     (max 0 (min hard-cap-slots raw-target))]))

;; Proportional mineral-starved gas-harvester Schmitt trigger (pure L0):
;; Pulls surplus gas workers onto minerals on >= 2 geysers when minerals < 115
;; and gas >= 260 (keeping 1 worker/geyser, min 3 total) while never pulling
;; when saving for >= 150G core tech/units.
(define SC2-MIN-STARVED-PULL-ENTER-GEYSERS  2)    ; pro-data: >=2 active geysers multi-gas mineral starvation
(define SC2-MIN-STARVED-PULL-ENTER-MIN      115)  ; pro-data: <115M enter mineral-starved gas pull
(define SC2-MIN-STARVED-PULL-ENTER-GAS      260)  ; pro-data: >=260G surplus gas ceiling while <115M
(define SC2-MIN-STARVED-PULL-ENTER-RATIO    2.25) ; pro-data: gas >= 2.25 * max(1, minerals) skew gate
(define SC2-MIN-STARVED-PULL-STAY-MIN       185)  ; governor-param: <185M Schmitt recovery ceiling
(define SC2-MIN-STARVED-PULL-STAY-GAS       195)  ; governor-param: >=195G Schmitt gas floor
(define SC2-MIN-STARVED-TECH-PROTECT-GAS    150)  ; physics: >=150G core tech/unit save floor
(define SC2-MIN-STARVED-MIN-GAS-WORKERS     3)    ; physics: >=3 total gas workers floor (1 full geyser minimum)
(define SC2-LEGAL-MINERAL-OWN-TH-MAX-DIST   14.5) ; physics: <=14.5t owned ready TownHall gather radius inside FP-4a 15.0t bound
(define SC2-LEGAL-MINERAL-ENEMY-TH-MIN-DIST 19.0) ; physics: >19.0t enemy TownHall clearance outside FP-4a 18.0t exclusion

(define (normalize-enemy-th-coords raw-coords)
  (if (not (list? raw-coords))
      '()
      (for/fold ([acc '()]) ([pt (in-list raw-coords)])
        (cond
          [(and (pair? pt) (real? (car pt)) (real? (cdr pt)))
           (cons (cons (fl-num (car pt)) (fl-num (cdr pt))) acc)]
          [(and (hash? pt) (real? (hash-ref pt 'x #f)) (real? (hash-ref pt 'y #f)))
           (cons (cons (fl-num (hash-ref pt 'x 0.0)) (fl-num (hash-ref pt 'y 0.0))) acc)] ; physics: 0.0 fallback coord
          [else acc]))))

(define (mineral-legal-for-gather? m legal-ths [enemy-base-coords '()])
  (and (sat-mineral-info? m)
       (> (safe-int (sat-mineral-info-mineral-contents m) 0) 0) ; physics: >0 positive remaining mineral contents
       (pair? legal-ths)
       (let ([mx (fl-num (sat-mineral-info-x m))]
             [my (fl-num (sat-mineral-info-y m))]
             [ene-pts (normalize-enemy-th-coords enemy-base-coords)])
         (and (for/or ([th (in-list legal-ths)])
                (and (sat-base-info? th)
                     (not (base-is-flying? th))
                     (or (sat-base-info-ready? th)
                         (and (pair? (sat-base-info-mineral-patch-tags th))
                              (not (threat-flag? (sat-base-info-enemy-threat-near? th)))))
                     (fl<= (fl-dist mx my
                                    (fl-num (sat-base-info-x th))
                                    (fl-num (sat-base-info-y th)))
                           SC2-LEGAL-MINERAL-OWN-TH-MAX-DIST)))
              (for/and ([ep (in-list ene-pts)])
                (fl> (fl-dist mx my (car ep) (cdr ep))
                     SC2-LEGAL-MINERAL-ENEMY-TH-MIN-DIST))))))

;; =============================================================================
;; 3. Main Pure Policy Evaluator (`evaluate-worker-saturation-policy!`)
;; =============================================================================

(define (evaluate-worker-saturation-policy!
         st
         #:perception [fp #f]
         #:our-ground-bfs [home #f]
         #:siege-zones [zones null]
         #:loop cur-loop-raw
         #:race race-sym
         #:minerals cur-min-raw
         #:gas cur-gas-raw
         #:workers worker-infos
         #:bases base-infos
         #:gas-buildings gas-infos
         #:minerals-fields min-infos
         #:mules [mule-infos '()]
         #:heavy-worker-rush-active? [heavy-rush? #f]
         #:gas-starvation-boost? [gas-starvation-boost? #f]
         #:apm-pressure-backoff? [apm-pressure-backoff? #f]
         #:macro-output [output #f]
         #:mineral-demand-rate [fallback-m-rate #f]
         #:gas-demand-rate [fallback-g-rate #f]
         #:desired-gas-workers [fallback-target #f]
         #:closed-loop? [closed-loop? #f]
         #:th-rally-targets [th-rally-targets #f]
         #:enemy-base-coords [enemy-base-coords '()])
  ;; Keep demand and the build instruction on the same macro step.
  ;; Standalone callers without a plan can supply their own estimates.
  (define flow (and output (macro-step-output-flow-report output)))
  (define front (and output (macro-step-output-bo-front output)))
  (define mineral-demand-rate (if flow (flow-stoichiometry-report-mineral-demand-rate flow) fallback-m-rate))
  (define gas-demand-rate (if flow (flow-stoichiometry-report-gas-demand-rate flow) fallback-g-rate))
  (define desired-gas-workers (if flow (flow-stoichiometry-report-target-gas-workers flow) fallback-target))
  (define gas-pull-active?
    (and flow (bo-front-result? front) (positive? (bo-front-result-active-gas-pull-count front))))
  (define cur-loop (safe-int cur-loop-raw 0)) ; physics: nonnegative game loop
  (define cur-min (safe-int cur-min-raw 0)) ; physics: nonnegative mineral count
  (define cur-gas (safe-int cur-gas-raw 0)) ; physics: nonnegative vespene count
  (define prev-loop (unbox (worker-sat-state-last-loop st)))
  (when (or (< cur-loop prev-loop)
            (and (<= cur-loop 8) (> prev-loop 8))) ; physics: match restart rewind threshold (<=8f)
    (reset-worker-sat-state! st))
  (set-box! (worker-sat-state-last-loop st) cur-loop)
  (hash-remove! PENDING-SAT-COMMITS-HT st)
  (define previous-idle (hash-ref idle-proposals st #hasheqv()))
  (hash-remove! idle-proposals st)
  (define pending-commits-rev '())
  (define (stage-commit! actor-tags ability-id commit-proc)
    (when (pair? actor-tags)
      (set! pending-commits-rev
            (cons (vector actor-tags ability-id commit-proc)
                  pending-commits-rev))))

  (define xfer-cd-ht (worker-sat-state-transfer-cooldown-until st))
  (define gas-pull-latch-box (worker-sat-state-gas-pull-hysteresis-latch st))
  (define zg-streak-box (worker-sat-state-zero-gas-streak-start-loop st))
  (define zg-last-v-box (worker-sat-state-zero-gas-last-vespene st))
  (define zg-rescue-box (worker-sat-state-zero-gas-rescue-latch st))
  (define zg-rot-idx-box (worker-sat-state-zero-gas-rescue-rotation-idx st))
  (define zg-last-rot-box (worker-sat-state-zero-gas-rescue-last-rotate st))
  (define zg-last-ref-box (worker-sat-state-zero-gas-rescue-last-refresh st))
  (define gas-zero-since-ht (worker-sat-state-gas-bldg-zero-workers-since st))
  (define th-rally-ht (worker-sat-state-th-worker-rally-target st))
  (define evac-last-ht (worker-sat-state-evac-last-loop st))
  (define idle-last-ht (worker-sat-state-idle-last-loop st))
  (define xfer-base-cd-ht (worker-sat-state-xfer-base-cooldown st))
  (define gas-rescue-last-ht (worker-sat-state-gas-rescue-last-loop st))
  (define gas-fill-last-ht (worker-sat-state-gas-fill-last-loop st))
  (define gas-pull-last-box (worker-sat-state-gas-pull-last-loop st))
  (define gas-last-fill-box (worker-sat-state-gas-last-fill-global st))
  (define gas-last-pull-box (worker-sat-state-gas-last-pull-global st))
  (define mule-idle-ht (worker-sat-state-mule-idle-last-loop st))
  (define patch-assign-ht (worker-sat-state-worker-patch-assignment st))

  (define safe-workers (if (list? worker-infos) worker-infos '()))
  (define safe-bases (if (list? base-infos) base-infos '()))
  (define safe-gas (if (list? gas-infos) gas-infos '()))
  (define raw-safe-mins (if (list? min-infos) (filter sat-mineral-info? min-infos) '()))
  (define safe-mules (if (list? mule-infos) mule-infos '()))
  (define norm-enemy-th-pts (normalize-enemy-th-coords enemy-base-coords))

  ;; Active eligible workers: exclude commanded/excluded and lease-protected workers upfront
  (define workers
    (filter (lambda (w)
              (and (sat-worker-info? w)
                   (not (sat-worker-info-excluded? w))
                   (not (sat-worker-info-lease-protected? w))))
            safe-workers))
  (define idle-workers (filter worker-idle? workers))
  (define wsat-subtick-sig
    (and closed-loop?
         (> cur-loop 112) ; pro-data: > 5.0s (112f) post-spawn sub-tick memo window when 0 workers are idle
         (not heavy-rush?)
         (null? idle-workers)
         (not (ormap sat-mule-info-idle? safe-mules))
         (not (ormap sat-base-info-enemy-threat-near? safe-bases))
         (not (ormap sat-gas-info-enemy-threat-near? safe-gas))
         (vector (length workers)
                 (length safe-bases)
                 (length safe-gas)
                 (if (list? min-infos) (length min-infos) 0) ; physics: 0 non-list mineral count
                 gas-starvation-boost?
                 desired-gas-workers gas-pull-active?
                 (quotient cur-min 50) ; physics: 50M coarse bank bucket
                 (quotient cur-gas 50)))) ; physics: 50G coarse bank bucket
  (define wsat-prev-memo (and wsat-subtick-sig (hash-ref WSAT-SUBTICK-MEMO-HT st #f)))
  (if (and (vector? wsat-prev-memo)
           (<= 1 (- cur-loop (vector-ref wsat-prev-memo 0)) 4) ; governor-param: <= 4f (0.18s) 1-hit sub-tick reuse
           (equal? wsat-subtick-sig (vector-ref wsat-prev-memo 1)))
      (begin
        (hash-remove! WSAT-SUBTICK-MEMO-HT st)
        '())
      (let ()

  ;; Classify TownHalls (grounded ready, flying, and coming-online) upfront so
  ;; universal FP-4a mineral-gather legality (`<= 14.5t` own ready TH, `> 19.0t` enemy TH)
  ;; gates every mineral candidate before any section runs.
  (define flying-townhalls (filter base-is-flying? safe-bases))
  (define grounded-townhalls (filter (lambda (b) (not (base-is-flying? b))) safe-bases))
  (define ready-townhalls (filter sat-base-info-ready? grounded-townhalls))
  (define legal-gather-ths
    (filter (lambda (b)
              (or (sat-base-info-ready? b)
                  (and (pair? (sat-base-info-mineral-patch-tags b))
                       (not (threat-flag? (sat-base-info-enemy-threat-near? b))))))
            grounded-townhalls))
  (define strict-fp4a-lock?
    (or closed-loop? (pair? norm-enemy-th-pts)))

  (define safe-mins
    (if strict-fp4a-lock?
        (filter (lambda (m) (mineral-legal-for-gather? m legal-gather-ths norm-enemy-th-pts))
                raw-safe-mins)
        raw-safe-mins))

  ;; Index legal mineral fields by tag
  (define min-by-tag
    (for/hasheqv ([m (in-list safe-mins)])
      (values (sat-mineral-info-tag m) m)))

  ;; Per-base mineral patch classification (near/far/all, cached once per step)
  (define th-mins-classified-ht (make-hasheqv))
  (define (classify-th-mins-cached th)
    (define ttag (sat-base-info-tag th))
    (or (hash-ref th-mins-classified-ht ttag #f)
        (let-values ([(n f s) (classify-base-minerals th safe-mins min-by-tag 11.5 8)])
          (define v (vector n f s))
          (hash-set! th-mins-classified-ht ttag v)
          v)))
  (define (minerals-near-th th)
    (vector-ref (classify-th-mins-cached th) 2))

  (define (th-combat-unsafe? th)
    (threat-flag? (sat-base-info-enemy-threat-near? th)))
  (define (th-evac-cooldown-active? th)
    (< (- cur-loop (hash-ref evac-last-ht (sat-base-info-tag th) -1000)) 112)) ; governor-param: 112f (5.0s) base-evacuation hysteresis cooldown
  (define (th-safety-score th)
    (threat-score (sat-base-info-enemy-threat-near? th)))
  (define (th-local-offline? th)
    (or (null? (minerals-near-th th))
        (th-combat-unsafe? th)))

  ;; Keep geysers in safe-ready-gas-bldgs across transient pokes unless base is under lethal evacuation
  (define safe-gas-ready-townhalls
    (filter (lambda (th) (not (th-lethal-evac? th))) ready-townhalls))

  (define-values (offline-townhalls online-ready-townhalls)
    (let lp ([rem ready-townhalls] [off '()] [on '()])
      (cond
        [(null? rem) (values (reverse off) (reverse on))]
        [(th-local-offline? (car rem))
         (lp (cdr rem) (cons (car rem) off) on)]
        [else
         (lp (cdr rem) off (cons (car rem) on))])))

  (define coming-online-townhalls
    (filter (lambda (th)
              (and (not (sat-base-info-ready? th))
                   (not (null? (minerals-near-th th)))
                   (not (th-combat-unsafe? th))))
            grounded-townhalls))

  (define online-townhalls (append online-ready-townhalls coming-online-townhalls))
  (define safe-online-townhalls
    (sort online-townhalls fl< #:key th-safety-score))
  (define post-hold-3rd-sat-window?
    (and (>= (length online-townhalls) 3)
         (>= cur-loop (SC2-SECONDS->FRAMES (if (eq? race-sym 'Zerg) 175.0 245.0))) ; pro-data: Zerg 2:55 / P-T 4:05 post-hold 3rd-base window
         (>= (length safe-workers) (if (eq? race-sym 'Zerg) 28 34)))) ; pro-data: ~0.68 2-base saturation rebound threshold

  ;; Gas buildings: filter out depleted geysers (`vespene-contents <= 0` when live
  ;; contents exist, or `vespene-contents <= 0 && ideal-harvesters <= 0` per SC2 raw.proto
  ;; when all geysers deplete simultaneously while keeping synthetic `#:vespene 0 #:ideal 3` fixtures live)
  (define all-ready-gas-bldgs (filter sat-gas-info-ready? safe-gas))
  (define has-live-gas-contents?
    (ormap (lambda (g) (> (safe-int (sat-gas-info-vespene-contents g) 0) 0)) ; physics: >0 live vespene reserve
           all-ready-gas-bldgs))
  (define (gas-bldg-depleted? g)
    (define vc (safe-int (sat-gas-info-vespene-contents g) 0)) ; physics: 0 default vespene contents
    (define ih (safe-int (sat-gas-info-ideal-harvesters g) 0)) ; physics: 0 default ideal harvesters
    (if has-live-gas-contents?
        (<= vc 0) ; physics: <=0 vespene contents marks depleted geyser
        (and (<= vc 0) (<= ih 0)))) ; physics: SC2 raw.proto sets ideal_harvesters=0 when geyser depletes
  (define depleted-gas-bldgs
    (filter gas-bldg-depleted? all-ready-gas-bldgs))
  ;; The nearest base tag can refer to the far side of the map after a
  ;; town hall falls. Check actual distance before reserving its miners.
  (define exposed? (make-worker-route-check fp home #:siege-zones zones))
  (define (gas-distance g th)
    (fl-dist (fl-num (sat-gas-info-x g)) (fl-num (sat-gas-info-y g))
             (fl-num (sat-base-info-x th)) (fl-num (sat-base-info-y th))))
  (define (local-gas? g bases)
    (for/or ([th (in-list bases)]) (fl<= (gas-distance g th) SC2-BASE-RESOURCE-RADIUS)))
  (define-values (local-sites distant-sites)
    (partition (lambda (g) (local-gas? g ready-townhalls))
               (filter-not gas-bldg-depleted? all-ready-gas-bldgs)))
  (define (emergency-return-possible? g)
    ;; The legacy wire adapter supplies site scores only. With a live
    ;; perception snapshot, check the return leg as well as the outbound trip.
    (and (pair? ready-townhalls)
         (not (local-gas? g safe-bases))
         (or (not fp)
             (let ([th (argmin (lambda (b) (gas-distance g b)) ready-townhalls)])
               (and (not (th-lethal-evac? th))
                    (not (exposed? (fl-num (sat-gas-info-x g)) (fl-num (sat-gas-info-y g))
                                   (fl-num (sat-base-info-x th)) (fl-num (sat-base-info-y th))
                                   #:gas-end 'source)))))))
  (define (can-harvest-locally? g)
    (define danger (sat-gas-info-enemy-threat-near? g))
    (and (not (eq? danger 'lethal))
         (not (and (real? danger) (>= danger 5000.0))) ; physics: lethal evacuation flag
         (local-gas? g safe-gas-ready-townhalls)))
  ;; Keep the emergency alternative when every local geyser is camped.
  ;; Losing a base alone is never a reason to start long-distance mining.
  (define ready-gas-bldgs
    (let ([local (filter can-harvest-locally? local-sites)])
      (if (and (pair? distant-sites) (pair? local-sites)
               (< cur-gas 150) ; pro-data: existing zero-gas rescue window
               (andmap (lambda (g) (threat-flag? (sat-gas-info-enemy-threat-near? g))) local-sites))
          (append local
                  (filter (lambda (g)
                            (and (not (threat-flag? (sat-gas-info-enemy-threat-near? g)))
                                 (emergency-return-possible? g)))
                          distant-sites))
          local)))
  (define depleted-gas-tags
    (for/seteqv ([g (in-list all-ready-gas-bldgs)]
                 #:when (gas-bldg-depleted? g))
      (sat-gas-info-tag g)))
  (define all-gas-tags
    (for/seteqv ([g (in-list ready-gas-bldgs)])
      (sat-gas-info-tag g)))

  ;; Single-pass worker target index
  (define in-flight-target-counts (make-hasheqv))
  (for ([w (in-list workers)])
    (define tt (worker-tgt w))
    (when (> tt 0)
      (hash-set! in-flight-target-counts tt (add1 (hash-ref in-flight-target-counts tt 0)))))
  (define (in-flight-targeting tag)
    (hash-ref in-flight-target-counts tag 0))

  ;; Worker cargo predicates
  (define (worker-carrying-gas? w)
    (or (and (sat-worker-info-carrying-gas? w) #t)
        (and (return-ability-id? (worker-ab w))
             (set-member? all-gas-tags (worker-tgt w)))))
  (define (worker-carrying-cargo? w)
    (or (and (sat-worker-info-carrying-minerals? w) #t)
        (worker-carrying-gas? w)))
  (define (worker-returning-cargo? w)
    (or (worker-carrying-cargo? w)
        (return-ability-id? (worker-ab w))))

  ;; Owned base minerals & near/far maps (strictly requires owned ready/coming-online TownHall within <= 14.5t in closed-loop)
  (define owned-base-minerals
    (cond
      [(and (not strict-fp4a-lock?) (null? ready-townhalls) (null? legal-gather-ths))
       safe-mins]
      [(pair? online-townhalls)
       (remove-duplicates (append* (map minerals-near-th online-townhalls))
                          (lambda (a b) (= (sat-mineral-info-tag a) (sat-mineral-info-tag b))))]
      [else '()]))

  (define th-near-ht (make-hasheqv))
  (define th-far-ht (make-hasheqv))
  (define th-min-tags-ht (make-hasheqv))
  (define min-is-far-ht (make-hasheqv))
  (define min-th-dist-online (make-hasheqv))
  (for ([th (in-list online-townhalls)])
    (define th-tag (sat-base-info-tag th))
    (define tx (fl-num (sat-base-info-x th)))
    (define ty (fl-num (sat-base-info-y th)))
    (define mc-v (classify-th-mins-cached th))
    (define near-m (vector-ref mc-v 0))
    (define far-m (vector-ref mc-v 1))
    (define all-m (vector-ref mc-v 2))
    (hash-set! th-near-ht th-tag near-m)
    (hash-set! th-far-ht th-tag far-m)
    (hash-set! th-min-tags-ht th-tag (for/seteqv ([m (in-list all-m)]) (sat-mineral-info-tag m)))
    (for ([m (in-list all-m)])
      (define mtag (sat-mineral-info-tag m))
      (define d (fl-dist tx ty (fl-num (sat-mineral-info-x m)) (fl-num (sat-mineral-info-y m))))
      (define prev-d (hash-ref min-th-dist-online mtag +inf.0))
      (when (fl< d prev-d)
        (hash-set! min-th-dist-online mtag d)
        (hash-set! min-is-far-ht mtag (and (memq m far-m) #t)))))

  (define (th-effective-ideal th)
    (define ih (safe-int (sat-base-info-ideal-harvesters th) 0))
    (if (> ih 0)
        ih
        (min SC2-IDEAL-WORKERS-PER-MINERAL-LINE
             (* 2 (length (minerals-near-th th))))))

  (define (th-workers-targeting-mins th)
    (define tset (hash-ref th-min-tags-ht (sat-base-info-tag th) (seteqv)))
    (count (lambda (w)
             (and (gather-ability-id? (worker-ab w))
                  (set-member? tset (worker-tgt w))))
           workers))

  (define (th-effective-assigned th)
    (define asgn (safe-int (sat-base-info-assigned-harvesters th) 0))
    (if (not (sat-base-info-ready? th))
        (max asgn (th-workers-targeting-mins th))
        asgn))

  (define (gas-eff-assigned g)
    (max (safe-int (sat-gas-info-assigned-harvesters g) 0)
         (in-flight-targeting (sat-gas-info-tag g))))

  (define active-gas-worker-count
    (count (lambda (w)
             (or (worker-carrying-gas? w)
                 (set-member? all-gas-tags (worker-tgt w))))
           workers))
  (define eff-active-gas-workers
    (max active-gas-worker-count
         (for/sum ([g (in-list ready-gas-bldgs)]) (gas-eff-assigned g))))

  (define (gas-bldg-threat-score gb)
    (threat-score (sat-gas-info-enemy-threat-near? gb)))

  ;; Zero-gas-freeze rescue state machine (300f streak -> latch until >= 150G; 224f rotate; 180f refresh)
  (define explicit-des-gas-w?
    (and (real? desired-gas-workers) (rational? desired-gas-workers)))
  (define zero-gas-monitor-active?
    (and (or (not explicit-des-gas-w?) (positive? desired-gas-workers))
         (< cur-gas 150) ; governor-param: existing low-bank freeze recovery window
         (>= (length workers) 12)
         (pair? ready-gas-bldgs)
         (not heavy-rush?)))
  (define prev-zero-gas-vespene (unbox zg-last-v-box))
  (cond
    [(not zero-gas-monitor-active?)
     (set-box! zg-streak-box #f)
     (set-box! zg-rescue-box #f)
     (set-box! zg-rot-idx-box 0)
     (set-box! zg-last-rot-box #f)
     (set-box! zg-last-ref-box #f)
     (set-box! zg-last-v-box cur-gas)]
    [(and (real? prev-zero-gas-vespene) (> cur-gas prev-zero-gas-vespene))
     (set-box! zg-streak-box #f)
     (set-box! zg-last-ref-box #f)
     (when (unbox zg-rescue-box)
       (set-box! zg-last-rot-box cur-loop))
     (set-box! zg-last-v-box cur-gas)]
    [else
     (define start-loop
       (or (unbox zg-streak-box)
           (begin
             (set-box! zg-streak-box cur-loop)
             cur-loop)))
     (cond
       [(not (unbox zg-rescue-box))
        (when (>= (- cur-loop start-loop) 300)
          (set-box! zg-rescue-box #t)
          (set-box! zg-rot-idx-box 0)
          (set-box! zg-last-rot-box cur-loop)
          (set-box! zg-last-ref-box cur-loop))]
       [else
        (define rot-base (or (unbox zg-last-rot-box) start-loop))
        (when (>= (- cur-loop rot-base) 224)
          (set-box! zg-rot-idx-box (add1 (unbox zg-rot-idx-box)))
          (set-box! zg-last-rot-box cur-loop))])
     (set-box! zg-last-v-box cur-gas)])

  (define sorted-rescue-gas-bldgs
    (if (unbox zg-rescue-box)
        (sort ready-gas-bldgs
              (lambda (a b)
                (define sa (gas-bldg-threat-score a))
                (define sb (gas-bldg-threat-score b))
                (if (fl= sa sb)
                    (< (sat-gas-info-tag a) (sat-gas-info-tag b))
                    (fl< sa sb))))
        '()))
  (define-values (gas-zero-freeze-rescue-bldg
                  gas-zero-freeze-backup-bldg
                  gas-zero-freeze-protected-bldgs)
    (cond
      [(null? sorted-rescue-gas-bldgs) (values #f #f '())]
      [else
       (define n-res (length sorted-rescue-gas-bldgs))
       (define rot-idx (unbox zg-rot-idx-box))
       (define act-idx (modulo rot-idx n-res))
       (define act-gb (list-ref sorted-rescue-gas-bldgs act-idx))
       (define bkp-cand
         (and (>= n-res 2)
              (list-ref sorted-rescue-gas-bldgs (modulo (add1 act-idx) n-res))))
       (define bkp-gb
         (and bkp-cand
              (or (> rot-idx 0)
                  (fl< (gas-bldg-threat-score bkp-cand) 5000.0))
              bkp-cand))
       (define top2-safe (take sorted-rescue-gas-bldgs (min 2 n-res)))
       (define prot-list
         (remove-duplicates
          (append top2-safe (filter values (list act-gb bkp-gb)))
          (lambda (a b) (= (sat-gas-info-tag a) (sat-gas-info-tag b)))))
       (values act-gb bkp-gb prot-list)]))
  (define gas-zero-freeze-rescue? (and gas-zero-freeze-rescue-bldg #t))

  ;; Safe vs emergency under-saturated gas buildings (decoupled from transient TH poke flags)
  (define safe-ready-gas-bldgs
    (filter (lambda (u) (not (threat-flag? (sat-gas-info-enemy-threat-near? u))))
            ready-gas-bldgs))
  (define safe-under-gas
    (sort
     (filter (lambda (u)
               (< (gas-eff-assigned u)
                  (max SC2-IDEAL-WORKERS-PER-GEYSER (safe-int (sat-gas-info-ideal-harvesters u) 0))))
             safe-ready-gas-bldgs)
     (lambda (a b)
       (define sa (gas-bldg-threat-score a))
       (define sb (gas-bldg-threat-score b))
       (if (fl< (flabs (fl- sa sb)) 200.0)
           (< (gas-eff-assigned a) (gas-eff-assigned b))
           (fl< sa sb)))))

  (define emergency-protected-gas-bldgs
    (if (and (null? safe-ready-gas-bldgs)
             (< cur-gas 300)
             (pair? ready-gas-bldgs))
        (let ([sorted (sort ready-gas-bldgs fl< #:key gas-bldg-threat-score)])
          (take sorted (min 2 (length sorted))))
        '()))
  (define under-gas
    (cond
      [(pair? safe-under-gas) safe-under-gas]
      [(and (< cur-gas 250)
            (< eff-active-gas-workers 3)
            (pair? emergency-protected-gas-bldgs))
       (sort
        (filter (lambda (u)
                  (< (gas-eff-assigned u)
                     (max SC2-IDEAL-WORKERS-PER-GEYSER (safe-int (sat-gas-info-ideal-harvesters u) 0))))
                emergency-protected-gas-bldgs)
        (lambda (a b)
          (define sa (gas-bldg-threat-score a))
          (define sb (gas-bldg-threat-score b))
          (if (fl< (flabs (fl- sa sb)) 200.0)
              (< (gas-eff-assigned a) (gas-eff-assigned b))
              (fl< sa sb))))]
      [else '()]))

  (define non-evac-cd-online-ths
    (filter (lambda (th) (not (th-evac-cooldown-active? th))) online-townhalls))
  (define non-evac-cd-safe-online-ths
    (sort non-evac-cd-online-ths fl< #:key th-safety-score))
  (define under-townhalls
    (sort
     (filter (lambda (th)
               (and (pair? (minerals-near-th th))
                    (< (th-effective-assigned th) (th-effective-ideal th))))
             non-evac-cd-online-ths)
     fl<
     #:key th-safety-score))
  (define over-townhalls
    (filter (lambda (th)
              (> (safe-int (sat-base-info-assigned-harvesters th) 0)
                 (th-effective-ideal th)))
            online-ready-townhalls))

  ;; Output directive accumulator (hard FP-4a gate: 'harvest-gather targets ONLY
  ;; owned ready gas structures in `all-gas-tags` or legal owned minerals in `min-by-tag`)
  (define commanded-this-frame (mutable-seteqv))
  (define directives-rev '())
  (define (emit-dir! kind tags target-tag urgent? reason)
    (when (and (pair? tags)
               (or (not (eq? kind 'harvest-gather))
                   (set-member? all-gas-tags target-tag)
                   (hash-has-key? min-by-tag target-tag)))
      (set! directives-rev
            (cons (sat-directive kind tags target-tag (and urgent? #t) reason)
                  directives-rev))))
  (define (issue-gather! w target-tag
                         #:urgent? [urgent? #f]
                         #:reason [reason 'gather]
                         #:allow-carrying-mineral? [allow-carrying-mineral? #f]
                         #:allow-carrying-gas? [allow-carrying-gas? #f])
    (when (or (not (worker-carrying-cargo? w))
              (and allow-carrying-mineral? (not (worker-carrying-gas? w)))
              allow-carrying-gas?)
      (define wtag (sat-worker-info-tag w))
      (set-add! commanded-this-frame wtag)
      (emit-dir! 'harvest-gather (list wtag) target-tag urgent? reason)))

  (define owned-min-by-tag
    (for/hasheqv ([m (in-list owned-base-minerals)])
      (values (sat-mineral-info-tag m) m)))
  ;; ===========================================================================
  ;; Sec 0: 3-Race Automatic TownHall Worker-Rally Manager (`'rally-workers` 3690)
  ;;   Loop 66: `apm-pressure-backoff?` doubles routine saturation cooldown (224 -> 448f)
  ;; ===========================================================================
  (for ([fth (in-list flying-townhalls)])
    (hash-set! th-rally-ht (sat-base-info-tag fth) (vector 0 0 -1000 #t)))
  (when (and (not heavy-rush?)
             (pair? ready-townhalls)
             (pair? online-townhalls))
    (define has-live-min-contents?
      (ormap (lambda (m) (> (safe-int (sat-mineral-info-mineral-contents m) 0) 0)) safe-mins))
    (define live-rally-min-by-tag
      (for/hasheqv ([m (in-list safe-mins)]
                    #:when (or (not has-live-min-contents?)
                               (> (safe-int (sat-mineral-info-mineral-contents m) 0) 0)))
        (values (sat-mineral-info-tag m) m)))
    (define under-th-by-tag
      (for/hasheqv ([u (in-list under-townhalls)])
        (values (sat-base-info-tag u) u)))
    (define (th-not-rallied-to? cand-th src-tag)
      (define cprev (hash-ref th-rally-ht (sat-base-info-tag cand-th) #f))
      (not (and cprev (= (vector-ref cprev 0) src-tag))))
    (define open-under-townhalls
      (filter (lambda (u)
                (>= (- (th-effective-ideal u) (th-effective-assigned u)) 1)) ; physics: >=1 open harvester slot on destination base
              under-townhalls))
    (define (pick-best-under-for src-th-tag)
      (define cands
        (filter (lambda (u)
                  (and (not (= (sat-base-info-tag u) src-th-tag))
                       (th-not-rallied-to? u src-th-tag)))
                open-under-townhalls))
      (and (pair? cands)
           (argmin (lambda (u)
                     (fl+ (fl* 1000.0 (th-safety-score u))
                          (exact->inexact (th-effective-assigned u))))
                   cands)))
    (define safe-online-by-tag
      (for/hasheqv ([u (in-list safe-online-townhalls)])
        (values (sat-base-info-tag u) u)))
    (define best-safe-th
      (or (and (pair? under-townhalls)
               (argmin (lambda (u)
                         (fl+ (fl* 1000.0 (th-safety-score u))
                              (exact->inexact (th-effective-assigned u))))
                       under-townhalls))
          (and (pair? safe-online-townhalls) (first safe-online-townhalls))))
    (for ([th (in-list ready-townhalls)])
      (define th-tag (sat-base-info-tag th))
      (define prev (hash-ref th-rally-ht th-tag #f))
      (define prev-dst-th-tag (if prev (vector-ref prev 0) 0))
      (define cur-ptag (if prev (vector-ref prev 1) 0))
      (define last-set-loop (if prev (vector-ref prev 2) -1000))
      (define was-flying? (and prev (vector-ref prev 3)))
      (define rallied-elsewhere? (and (> prev-dst-th-tag 0) (not (= prev-dst-th-tag th-tag))))
      (define sticky-under-th
        (let ([u (and rallied-elsewhere? (hash-ref under-th-by-tag prev-dst-th-tag #f))])
          (and u (th-not-rallied-to? u th-tag) u)))
      (define best-under-for-th (pick-best-under-for th-tag))
      (define best-safe-for-th
        (or best-under-for-th
            (let ([safe-others
                   (filter (lambda (u)
                             (and (not (= (sat-base-info-tag u) th-tag))
                                  (th-not-rallied-to? u th-tag)))
                           safe-online-townhalls)])
              (and (pair? safe-others) (first safe-others)))
            best-safe-th))
      (define th-asgn (th-effective-assigned th))
      (define th-idl (th-effective-ideal th))
      (define th-off? (th-local-offline? th))
      (define preferred-th
        (cond
          [th-off?
           (or sticky-under-th
               (and rallied-elsewhere?
                    (let ([su (hash-ref safe-online-by-tag prev-dst-th-tag #f)])
                      (and su (th-not-rallied-to? su th-tag) su)))
               best-safe-for-th)]
          ;; Rally any saturated (>= ideal, e.g. 16/16) TownHall straight onto an under-saturated
          ;; Natural/3rd/4th mineral line at all game times (including pre-4:30 openings).
          [(and (>= th-asgn th-idl)
                (> th-idl 0) ; physics: >0 ideal harvesters confirms non-depleted source base
                (or sticky-under-th best-under-for-th))
           (or sticky-under-th best-under-for-th)]
          [(and rallied-elsewhere?
                (or sticky-under-th best-under-for-th)
                (> th-asgn (max 0 (- th-idl 3))))
           (or sticky-under-th best-under-for-th)]
          [else th]))
      ;; Rally orders also transfer miners. A safe destination does not
      ;; guarantee a safe trip for the next worker trained at this base.
      (define (clear-rally? m)
        (or (not fp)
            (not (exposed? (fl-num (sat-base-info-x th)) (fl-num (sat-base-info-y th))
                           (fl-num (sat-mineral-info-x m)) (fl-num (sat-mineral-info-y m))))))
      (define (available-patches dst)
        (filter (lambda (m)
                  (and (hash-has-key? live-rally-min-by-tag (sat-mineral-info-tag m))
                       (or (eq? dst th) (clear-rally? m))))
                (minerals-near-th dst)))
      (define options
        (cond
          [(not preferred-th) '()]
          [(or (not fp) (eq? preferred-th th)) (list preferred-th)]
          [(not th-off?) (list preferred-th th)]
          [else
           (cons preferred-th
                 (filter (lambda (u)
                           (and (not (eq? u preferred-th)) (th-not-rallied-to? u th-tag)))
                         safe-online-townhalls))]))
      (define choice
        (for/or ([u (in-list options)])
          (define patches (available-patches u))
          (and (pair? patches) (cons u patches))))
      (define dst-th (and choice (car choice)))
      (when dst-th
        (define dst-th-tag (sat-base-info-tag dst-th))
        (define dst-live-mins (cdr choice))
        (define dst-min-tags (for/seteqv ([m (in-list dst-live-mins)]) (sat-mineral-info-tag m)))
        (define has-obs-rally-key?
          (and (hash? th-rally-targets) (hash-has-key? th-rally-targets th-tag)))
        (define obs-rally-ptag
          (cond
            [(not has-obs-rally-key?) #f]
            [else
             (define raw-rt (hash-ref th-rally-targets th-tag '()))
             (cond
               [(and (exact-integer? raw-rt) (> raw-rt 0)) raw-rt] ; physics: positive SC2 unit tag
               [(list? raw-rt)
                (or (for/or ([re (in-list raw-rt)])
                      (cond
                        [(and (exact-integer? re) (> re 0) (hash-has-key? min-by-tag re)) re] ; physics: mineral patch tag
                        [(hash? re)
                         (define rtag (safe-int (hash-ref re 'tag 0) 0)) ; physics: rally record unit tag
                         (cond
                           [(and (> rtag 0) (hash-has-key? min-by-tag rtag)) rtag] ; physics: direct mineral rally tag
                           [(and (real? (hash-ref re 'x #f)) (real? (hash-ref re 'y #f)))
                            (define rx (fl-num (hash-ref re 'x 0.0))) ; physics: rally point x
                            (define ry (fl-num (hash-ref re 'y 0.0))) ; physics: rally point y
                            (for/first ([m (in-list safe-mins)]
                                        #:when (fl<= (fl-dist rx ry
                                                              (fl-num (sat-mineral-info-x m))
                                                              (fl-num (sat-mineral-info-y m)))
                                                     2.0)) ; physics: <=2.0t mineral footprint snap radius
                              (sat-mineral-info-tag m))]
                           [else #f])]
                        [else #f]))
                    0)] ; physics: 0 when TownHall has no mineral worker rally
               [else 0])])) ; physics: 0 fallback when un-rallied
        (define recent-wire-rally-pending?
          (and (> cur-ptag 0) ; physics: positive cached mineral tag
               (< (- cur-loop last-set-loop) 16))) ; governor-param: 16f (~0.7s) wire-to-obs round-trip debounce
        (define eff-ptag
          (cond
            [(and obs-rally-ptag (> obs-rally-ptag 0)) obs-rally-ptag] ; physics: engine ground-truth rally tag
            [(and (equal? obs-rally-ptag 0) (not recent-wire-rally-pending?)) 0] ; physics: engine confirms un-rallied TH
            [else cur-ptag]))
        (when (and obs-rally-ptag
                   (> obs-rally-ptag 0) ; physics: engine has valid mineral rally
                   (not was-flying?)
                   (set-member? dst-min-tags obs-rally-ptag)
                   (hash-has-key? live-rally-min-by-tag obs-rally-ptag)
                   (not (= cur-ptag obs-rally-ptag)))
          (hash-set! th-rally-ht th-tag (vector dst-th-tag obs-rally-ptag (max 0 last-set-loop) #f))) ; physics: sync ground-truth rally
        (define cur-valid?
          (and (not was-flying?)
               (> eff-ptag 0) ; physics: positive mineral patch tag
               (set-member? dst-min-tags eff-ptag)
               (hash-has-key? live-rally-min-by-tag eff-ptag)))
        (unless cur-valid?
          (define prev-patch-dead?
            (and (> eff-ptag 0) ; physics: positive mineral patch tag
                 (not (hash-has-key? live-rally-min-by-tag eff-ptag))))
          (define urgent-rerally?
            (or (not prev)
                was-flying?
                (= eff-ptag 0) ; physics: un-rallied TownHall requires immediate worker rally
                prev-patch-dead?
                (and fp rallied-elsewhere?
                     (let ([old (hash-ref live-rally-min-by-tag eff-ptag #f)])
                       (and old (not (clear-rally? old)))))))
          (define base-rally-cd
            (cond
              [(and has-obs-rally-key? (= eff-ptag 0) (not recent-wire-rally-pending?)) 16] ; governor-param: 16f retry when engine confirms un-rallied
              [urgent-rerally? 32] ; governor-param: 32f (~1.4s) urgent rerally cooldown
              [(and (= prev-dst-th-tag th-tag) (not (= dst-th-tag th-tag))) 48] ; governor-param: 48f (~2.1s) fast cross-base expansion rally shift
              [th-off? 112] ; governor-param: 112f (~5.0s) threatened-base rally cooldown
              [else 224])) ; governor-param: 224f (~10.0s) routine rebalance rally cooldown
          (define rally-cd
            (if (and apm-pressure-backoff? (not urgent-rerally?) (not th-off?))
                (* 2 base-rally-cd) ; governor-param: 2x cooldown under APM pressure
                base-rally-cd))
          (when (and (pair? dst-live-mins)
                     (>= (- cur-loop last-set-loop) rally-cd))
            (define dst-near-set
              (for/seteqv ([m (in-list (hash-ref th-near-ht dst-th-tag '()))])
                (sat-mineral-info-tag m)))
            (define best-rally-min
              (argmax (lambda (m)
                        (define mtag (sat-mineral-info-tag m))
                        (fl+ (fl* 10.0 (exact->inexact (safe-int (sat-mineral-info-mineral-contents m) 0))) ; governor-param: mineral reserve tie-break weight
                             (if (set-member? dst-near-set mtag) 500.0 0.0))) ; physics: near-patch mining efficiency bonus
                      dst-live-mins))
            (define dst-ptag (sat-mineral-info-tag best-rally-min))
            (stage-commit!
             (list th-tag)
             3690 ; physics: AbilityId.RALLY_WORKERS = 3690
             (lambda (_admitted)
               (hash-set! th-rally-ht th-tag (vector dst-th-tag dst-ptag cur-loop #f))))
            (emit-dir! 'rally-workers
                       (list th-tag)
                       dst-ptag
                       urgent-rerally?
                       (cond
                         [was-flying? 'rally-cc-landed]
                         [prev-patch-dead? 'rally-patch-mined-out]
                         [th-off? 'rally-combat-divert]
                         [(not prev) 'rally-initial]
                         [else 'rally-rebalance])))))))

  ;; Patch worker counts & distance index for slot pairing
  (define min-th-dist
    (for/hasheqv ([m (in-list owned-base-minerals)])
      (define mtag (sat-mineral-info-tag m))
      (define mx (fl-num (sat-mineral-info-x m)))
      (define my (fl-num (sat-mineral-info-y m)))
      (define th-d
        (if (hash-has-key? min-th-dist-online mtag)
            (hash-ref min-th-dist-online mtag)
            (if (null? ready-townhalls)
                0.0
                (for/fold ([best +inf.0]) ([th (in-list ready-townhalls)])
                  (flmin best (fl-dist (fl-num (sat-base-info-x th))
                                       (fl-num (sat-base-info-y th))
                                       mx my))))))
      (values mtag th-d)))
  (define patch-worker-counts (make-hasheqv))
  (for ([w (in-list workers)])
    (define wtag (sat-worker-info-tag w))
    (define ord-tgt
      (and (gather-ability-id? (worker-ab w))
           (hash-has-key? owned-min-by-tag (worker-tgt w))
           (worker-tgt w)))
    (define eff-tgt
      (or ord-tgt
          (let ([a (hash-ref patch-assign-ht wtag #f)])
            (and a (hash-has-key? owned-min-by-tag a) a))))
    (when eff-tgt
      (hash-set! patch-worker-counts eff-tgt (add1 (hash-ref patch-worker-counts eff-tgt 0)))))

  ;; A miner just outside weapon range can be only a few tiles from
  ;; the patch it fled. Check every new approach, including local ones.
  (define (can-reach-gas? w g)
    (or (not fp)
        (not (exposed? (fl-num (sat-worker-info-x w)) (fl-num (sat-worker-info-y w))
                       (fl-num (sat-gas-info-x g)) (fl-num (sat-gas-info-y g))
                       #:gas-end 'destination))))
  (define (can-reach-patch? w m)
    (or (not fp)
        (not (exposed? (fl-num (sat-worker-info-x w)) (fl-num (sat-worker-info-y w))
                       (fl-num (sat-mineral-info-x m)) (fl-num (sat-mineral-info-y m))))))
  (define (reachable-patches w preferred [fallback '()])
    (define (clear? m) (can-reach-patch? w m))
    (cond
      [(not fp) preferred]
      [else
       (define available (filter clear? preferred))
       (if (pair? available) available (filter clear? fallback))]))

  ;; Priority slot selector: 1st Near -> 1st Far -> 2nd Near -> 2nd Far
  (define (pick-best-slot-patch w cand-mins)
    (define wx (fl-num (sat-worker-info-x w)))
    (define wy (fl-num (sat-worker-info-y w)))
    (define under2-mins
      (filter (lambda (m) (< (hash-ref patch-worker-counts (sat-mineral-info-tag m) 0) 2))
              cand-mins))
    (if (pair? under2-mins)
        (argmin (lambda (m)
                  (define mtag (sat-mineral-info-tag m))
                  (define cnt (hash-ref patch-worker-counts mtag 0))
                  (define far? (hash-ref min-is-far-ht mtag #f))
                  (fl+ (fl* 100.0 (exact->inexact cnt))
                       (fl+ (if far? 25.0 0.0)
                            (fl+ (hash-ref min-th-dist mtag 0.0)
                                 (fl* 0.05 (fl-dist wx wy
                                                    (fl-num (sat-mineral-info-x m))
                                                    (fl-num (sat-mineral-info-y m))))))))
                under2-mins)
        (argmin (lambda (m)
                  (define mtag (sat-mineral-info-tag m))
                  (define cnt (hash-ref patch-worker-counts mtag 0))
                  (define far? (hash-ref min-is-far-ht mtag #f))
                  (fl+ (fl* 100.0 (exact->inexact cnt))
                       (fl+ (if far? 25.0 0.0)
                            (fl* 0.1 (fl-dist wx wy
                                              (fl-num (sat-mineral-info-x m))
                                              (fl-num (sat-mineral-info-y m)))))))
                cand-mins)))

  ;; Loop 88A: Single closed-form flow-balanced gas worker target `G*` driven by
  ;; Layer 3 `(mineral-demand-rate, gas-demand-rate, desired-gas-workers)` & SC2 physics!
  (define ready-rich-gas-cnt (count sat-gas-info-rich? ready-gas-bldgs))
  (define active-geyser-cnt (length ready-gas-bldgs))
  (define min-surplus-gas-starved?
    (and (not explicit-des-gas-w?)
         (> cur-min 900) ; governor-param: >900M mineral surplus triggers symmetric gas refill
         (< cur-gas 200) ; governor-param: <200G low gas bank under mineral surplus
         (> active-geyser-cnt 0)
         (> (length workers) 10))) ; physics: >10 workers preserves minimum mineral line
  (define gas-boost-active?
    ;; Priority can speed up an outstanding refill, never raise the target.
    (and (or gas-starvation-boost? min-surplus-gas-starved?
             (and flow (< eff-active-gas-workers desired-gas-workers)
                  (or (< eff-active-gas-workers SC2-IDEAL-WORKERS-PER-GEYSER)
                      (for/or ([g (in-list ready-gas-bldgs)]) (zero? (gas-eff-assigned g))))))
         (< cur-gas 300))) ; governor-param: <300G arbiter/surplus gas-boost window
  (define raw-flow-gas-target
    (compute-flow-balanced-gas-target
     (length workers)
     active-geyser-cnt
     cur-min
     cur-gas
     #:mineral-demand-rate mineral-demand-rate
     #:gas-demand-rate gas-demand-rate
     #:desired-gas-workers desired-gas-workers
     #:gas-starvation-boost? gas-boost-active?
     #:owned-mineral-count (length owned-base-minerals)
     #:rich-gas-count ready-rich-gas-cnt))
  (define min-starved-harv-cap (max SC2-MIN-STARVED-MIN-GAS-WORKERS active-geyser-cnt)) ; physics: 1w/geyser, min 3 total
  (define eff-saving-gas-cost
    (if (or gas-boost-active?
            (and explicit-des-gas-w? (> raw-flow-gas-target min-starved-harv-cap)))
        SC2-MIN-STARVED-TECH-PROTECT-GAS
        0))
  (define prev-min-starved-pull? (eq? (hash-ref MIN-STARVED-LATCH-HT st #f) #t))
  (define deep-gas-glut-pull?
    (and (> active-geyser-cnt 0)
         (or (and (> cur-gas 700) (< cur-min 220)) ; governor-param: >700G & <220M deep gas glut pullback
             (and prev-min-starved-pull?
                  (> cur-gas 500) ; governor-param: >500G Schmitt hysteresis stay floor
                  (< cur-min 260))))) ; governor-param: <260M Schmitt hysteresis stay ceiling
  (define non-gas-worker-cnt (max 0 (- (length workers) eff-active-gas-workers))) ; physics: >=0 non-gas mineral workers
  (define glut-harv-cap
    (cond
      [(and (< cur-min 75) (>= cur-gas 600) (< non-gas-worker-cnt 8)) 0] ; physics: severe mineral-starvation emergency (<75M, >=600G, <8 mineral workers)
      [(> cur-gas 850) (min 1 active-geyser-cnt)] ; governor-param: >850G pulls down to <=1 gas worker (never 0)
      [else (min 2 active-geyser-cnt)])) ; governor-param: >700G (or latched >500G) pulls down to <=2 gas workers
  (define eff-min-starved-cap
    (if deep-gas-glut-pull? glut-harv-cap min-starved-harv-cap))
  (define min-starved-pull-now?
    (or deep-gas-glut-pull?
        (mineral-starved-gas-pull-active?
         active-geyser-cnt
         cur-min
         cur-gas
         #:saving-gas-cost eff-saving-gas-cost
         #:currently-pulled? prev-min-starved-pull?)))
  (unless (eq? prev-min-starved-pull? min-starved-pull-now?)
    (hash-set! MIN-STARVED-LATCH-HT st min-starved-pull-now?))
  (define base-flow-gas-target
    (if explicit-des-gas-w?
        raw-flow-gas-target
        (mineral-starved-gas-target-harvesters
         active-geyser-cnt
         raw-flow-gas-target
         cur-min
         cur-gas
         #:saving-gas-cost eff-saving-gas-cost
         #:currently-pulled? prev-min-starved-pull?)))
  (define flow-gas-target
    (cond
      [deep-gas-glut-pull?
       (min base-flow-gas-target glut-harv-cap)]
      [min-surplus-gas-starved?
       (max base-flow-gas-target
            (min (max 0 (- (length workers) 8)) ; physics: preserve >=8 mineral workers
                 (* SC2-IDEAL-WORKERS-PER-GEYSER active-geyser-cnt)))]
      [else base-flow-gas-target]))
  (define min-starved-surplus-pull?
    (and (or min-starved-pull-now?
             (and explicit-des-gas-w?
                  (<= flow-gas-target eff-min-starved-cap)
                  (>= active-geyser-cnt SC2-MIN-STARVED-PULL-ENTER-GEYSERS)
                  (< cur-min SC2-MIN-STARVED-PULL-STAY-MIN)
                  (>= cur-gas SC2-MIN-STARVED-PULL-STAY-GAS)))
         (> eff-active-gas-workers eff-min-starved-cap)))
  (define eff-m-dem-rate ; physics: expected mineral consumption rate (M/min)
    (cond
      [(and (real? mineral-demand-rate) (rational? mineral-demand-rate)
            (fl> (exact->inexact mineral-demand-rate) 0.0))
       (exact->inexact mineral-demand-rate)]
      [else
       (fl* 0.75 (fl* (exact->inexact (max 1 (length workers))) SC2-MINERAL-FLOW-PER-WORKER))]))
  (define eff-g-dem-rate ; physics: expected gas consumption rate (G/min)
    (cond
      [(and (real? gas-demand-rate) (rational? gas-demand-rate)
            (fl> (exact->inexact gas-demand-rate) 0.0))
       (exact->inexact gas-demand-rate)]
      [else
       (fl* 0.25 (fl* (exact->inexact (max 1 (length workers))) SC2-MINERAL-FLOW-PER-WORKER))]))
  (define horizon-gas-demand ; physics: expected gas consumption over flow horizon
    (fl* eff-g-dem-rate SC2-FLOW-HORIZON-MIN))
  (define eff-gas-ratio ; physics: stoichiometry gas/mineral burn ratio
    (flmin 0.85 (fl/ eff-g-dem-rate (flmax 1.0 eff-m-dem-rate))))
  (define gas-surplus-pre (max 0 (- eff-active-gas-workers flow-gas-target)))
  ;; Loop 88D: Mineral-paired gas overflow (pure SC2 physics, zero static bank ceiling!).
  ;; Fires when cur-gas exceeds 2x horizon gas demand OR when Layer 3 requests a pullback
  ;; (G*=0 with >=2 gas workers, or gas-surplus >= 3) and cur-gas exceeds both 1 full geyser's
  ;; 60s output (3 * SC2-GAS-FLOW-PER-WORKER = 162G) and 1.5x mineral-paired bank burn.
  (define mineral-paired-gas-overflow?
    (and (> cur-gas 0)
         (or (>= gas-surplus-pre 3)
             (and (= flow-gas-target 0) (>= eff-active-gas-workers 2)))
         (fl> (exact->inexact cur-gas)
              (flmax (fl* 3.0 SC2-GAS-FLOW-PER-WORKER) ; physics: 1 full geyser 60s buffer
                     (fl* 1.5 (exact->inexact (max 0 cur-min)) eff-gas-ratio)))))
  (define genuine-gas-overflow?
    (and (> cur-gas 0)
         (or (fl> (exact->inexact cur-gas)
                  (fl* 2.0 (flmax SC2-GAS-FLOW-PER-WORKER horizon-gas-demand)))
             mineral-paired-gas-overflow?)))
  ;; A timed build directive can take several trips to complete. Finish
  ;; the last transfer even when just one donor is outside the geyser.
  (define gas-pull-needed?
    (or min-starved-surplus-pull?
        (and gas-pull-active? (> eff-active-gas-workers flow-gas-target))
        (> eff-active-gas-workers (+ flow-gas-target 1))
        (and (= flow-gas-target 0)
             (> eff-active-gas-workers 0)
             (or (null? owned-base-minerals)
                 genuine-gas-overflow?))))

  ;; ===========================================================================
  ;; Sec 0a: Zero-Gas-Freeze Rescue & 8s (`180f`) 0-Worker Geyser Auto-Resat
  ;; ===========================================================================
  (define gas-8s-resat-blocked?
    (or heavy-rush?
        (>= eff-active-gas-workers flow-gas-target)))
  (define live-ready-gas-tag-set all-gas-tags)
  (for ([k (in-list (hash-keys gas-zero-since-ht))]
        #:unless (set-member? live-ready-gas-tag-set k))
    (hash-remove! gas-zero-since-ht k))
  (define zero-worker-8s-resat-bldgs
    (for/list ([gb (in-list ready-gas-bldgs)]
               #:when (let* ([gtag (sat-gas-info-tag gb)]
                             [eligible?
                              (and (= (gas-eff-assigned gb) 0)
                                   (< eff-active-gas-workers flow-gas-target)
                                   (not gas-8s-resat-blocked?)
                                   (fl< (gas-bldg-threat-score gb) 5000.0))])
                        (cond
                          [eligible?
                           (define since-l (hash-ref! gas-zero-since-ht gtag cur-loop))
                           (>= (- cur-loop since-l) 180)]
                          [else
                           (hash-remove! gas-zero-since-ht gtag)
                           #f])))
      gb))

  (define online-gas-tags
    (for/seteqv ([gb (in-list (append safe-ready-gas-bldgs
                                      emergency-protected-gas-bldgs
                                      gas-zero-freeze-protected-bldgs
                                      zero-worker-8s-resat-bldgs))])
      (sat-gas-info-tag gb)))

  ;; Share the shortfall across empty sites. A stalled full geyser can
  ;; still refresh its assignments when the plan calls for that many.
  (define gas-deficit (max 0 (- flow-gas-target eff-active-gas-workers)))
  (define remaining-rescue (and explicit-des-gas-w? gas-deficit))
  (define rescue-issued-this-frame? #f)
  (define (assign-rescue-workers! rgb cap #:force-stuck-refresh? [force-stuck-refresh? #f])
    (when rgb
      (define rtag (sat-gas-info-tag rgb))
      (define rgx (fl-num (sat-gas-info-x rgb)))
      (define rgy (fl-num (sat-gas-info-y rgb)))
      (define target-w (min cap (max SC2-IDEAL-WORKERS-PER-GEYSER
                                     (safe-int (sat-gas-info-ideal-harvesters rgb) 0))))
      (define cur-assigned (gas-eff-assigned rgb))
      (define vacancy (max 0 (- target-w cur-assigned)))
      ;; Reissue a stalled job to its actual miners. Recruiting replacements
      ;; for a full site would take fresh workers outside the plan.
      (define refresh-assigned? (and force-stuck-refresh? explicit-des-gas-w?))
      (define need
        (cond
          [refresh-assigned? (if (>= flow-gas-target eff-active-gas-workers) target-w 0)]
          [force-stuck-refresh? target-w]
          [remaining-rescue (min remaining-rescue vacancy)]
          [else vacancy]))
      (define last-res-loop (hash-ref gas-rescue-last-ht rtag -1000))
      (when (and (> need 0)
                 (or force-stuck-refresh?
                     (>= (- cur-loop last-res-loop) 48)))
        (define rescue-cands
          (filter (lambda (w)
                    (and (not (set-member? commanded-this-frame (sat-worker-info-tag w)))
                         (not (worker-carrying-gas? w))
                         (cond
                           [refresh-assigned? (= (worker-tgt w) rtag)]
                           [force-stuck-refresh? (not (= (worker-tgt w) rtag))]
                           [else (not (set-member? online-gas-tags (worker-tgt w)))])
                         (can-reach-gas? w rgb)))
                  workers))
        (define ranked-rescue
          (sort rescue-cands
                fl<
                #:key (lambda (w)
                        (fl+ (cond
                               [(and (not (worker-carrying-cargo? w))
                                     (or (worker-idle? w)
                                         (set-member? depleted-gas-tags (worker-tgt w))))
                                0.0] ; physics: 0.0 priority cost for idle or depleted-geyser worker
                               [(not (worker-carrying-cargo? w)) 100.0] ; governor-param: 100.0 active mineral worker penalty
                               [else 500.0]) ; governor-param: 500.0 cargo-carrying worker penalty
                             (fl-dist rgx rgy
                                      (fl-num (sat-worker-info-x w))
                                      (fl-num (sat-worker-info-y w)))))))
        (define chosen-rescue (take ranked-rescue (min need (length ranked-rescue))))
        (define rescue-wtags
          (for/list ([rw (in-list chosen-rescue)]
                     #:when (not (worker-carrying-gas? rw)))
            (sat-worker-info-tag rw)))
        (when (pair? rescue-wtags)
          (define rescue-p1?
            (or (<= cur-loop 2688) ; pro-data: <=2:00 early-game gas priority window
                (and gas-zero-freeze-rescue? (= eff-active-gas-workers 0)))) ; physics: 0 active gas workers
          (stage-commit!
           rescue-wtags
           3666 ; physics: AbilityId.HARVEST_GATHER = 3666
           (lambda (_admitted)
             (hash-set! gas-rescue-last-ht rtag cur-loop)
             (when force-stuck-refresh?
               (set-box! zg-last-ref-box cur-loop))))
          (when (and remaining-rescue (not refresh-assigned?))
            (set! remaining-rescue (max 0 (- remaining-rescue (length rescue-wtags)))))
          (set! rescue-issued-this-frame? #t)
          (if closed-loop?
              (begin
                (for ([wtag (in-list rescue-wtags)])
                  (set-add! commanded-this-frame wtag))
                (emit-dir! 'harvest-gather rescue-wtags rtag rescue-p1? 'gas-zero-freeze-rescue))
              (for ([rw (in-list chosen-rescue)])
                (issue-gather! rw rtag
                               #:urgent? rescue-p1?
                               #:reason 'gas-zero-freeze-rescue
                               #:allow-carrying-mineral? #t)))))))

  (when gas-zero-freeze-rescue?
    (define stuck-refresh-due?
      (let ([ref-base (or (unbox zg-last-ref-box) (unbox zg-streak-box))])
        (and (real? ref-base)
             (>= (- cur-loop ref-base) 180) ; governor-param: 180f (~8.0s) stuck-worker refresh window
             (>= (gas-eff-assigned gas-zero-freeze-rescue-bldg)
                 (min 3 (max SC2-IDEAL-WORKERS-PER-GEYSER ; physics: 3 workers/geyser saturation cap
                             (safe-int (sat-gas-info-ideal-harvesters gas-zero-freeze-rescue-bldg) 0))))))) ; physics: fallback 0 ideal harvesters
    (assign-rescue-workers! gas-zero-freeze-rescue-bldg 3 #:force-stuck-refresh? stuck-refresh-due?) ; physics: 3 workers/geyser primary rescue
    (assign-rescue-workers! gas-zero-freeze-backup-bldg 2)) ; governor-param: 2 workers backup geyser rescue
  (when (and (pair? zero-worker-8s-resat-bldgs) (not gas-zero-freeze-rescue?))
    (define sorted-8s (sort zero-worker-8s-resat-bldgs fl< #:key gas-bldg-threat-score))
    (for ([gb (in-list sorted-8s)])
      (assign-rescue-workers! gb 3)))

  ;; FP-4a guard: NEVER long-distance-mine unowned distant map minerals in live/closed-loop mode;
  ;; preserve legacy `#:closed-loop? #f` wire-test fallback only when no enemy bases are specified.
  (define safe-map-minerals
    (if strict-fp4a-lock?
        '()
        (let ([has-pos-m?
               (ormap (lambda (x) (> (safe-int (sat-mineral-info-mineral-contents x) 0) 0)) ; physics: >0 live reserve
                      safe-mins)])
          (filter (lambda (m)
                    (and (sat-mineral-info-safe-for-mule? m)
                         (or (not has-pos-m?)
                             (> (safe-int (sat-mineral-info-mineral-contents m) 0) 0)))) ; physics: >0 live reserve
                  safe-mins))))
  (define (pick-nearest-safe-map-mineral w cand-mins)
    (define wx (fl-num (sat-worker-info-x w)))
    (define wy (fl-num (sat-worker-info-y w)))
    (argmin (lambda (m)
              (define cnt (hash-ref patch-worker-counts (sat-mineral-info-tag m) 0)) ; physics: 0 base patch count
              (fl+ (fl-dist wx wy (fl-num (sat-mineral-info-x m)) (fl-num (sat-mineral-info-y m)))
                   (fl* 1.5 (exact->inexact cnt)))) ; governor-param: 1.5t crowding penalty per assigned worker
            cand-mins))

  ;; ===========================================================================
  ;; Sec 0b: Offline Base Evacuation & Depleted Geyser Worker Evacuation
  ;;   (NEVER throttled by APM backoff!)
  ;; ===========================================================================
  (define has-online-evac-base?
    (and (pair? owned-base-minerals) (pair? safe-online-townhalls)))
  ;; Share proposed destinations across evacuation, idle recovery and
  ;; ordinary transfers. Only admitted orders persist into the next frame.
  (define vacancies (make-hasheqv))
  (for ([th (in-list under-townhalls)])
    (hash-set! vacancies (sat-base-info-tag th) (- (th-effective-ideal th) (th-effective-assigned th))))
  (define (vacant? th)
    (positive? (hash-ref vacancies (sat-base-info-tag th) 0)))
  (when (and (not heavy-rush?)
             (or has-online-evac-base?
                 (and (pair? depleted-gas-bldgs)
                      (or (pair? safe-map-minerals) (pair? under-gas)))))
    (define evac-dst-th
      (cond
        [(and has-online-evac-base? (pair? under-townhalls)) (first under-townhalls)]
        [(and has-online-evac-base? (pair? non-evac-cd-safe-online-ths)) (first non-evac-cd-safe-online-ths)]
        [has-online-evac-base? (first safe-online-townhalls)]
        [else #f]))
    (define evac-cand-mins
      (if (and evac-dst-th (pair? (minerals-near-th evac-dst-th)))
          (minerals-near-th evac-dst-th)
          '()))
    (define offline-min-tags
      (for/fold ([s (seteqv)]) ([oth (in-list offline-townhalls)])
        (for/fold ([s2 s]) ([m (in-list (minerals-near-th oth))])
          (define mtag (sat-mineral-info-tag m))
          (if (hash-has-key? owned-min-by-tag mtag) s2 (set-add s2 mtag)))))
    (define all-owned-ths (append ready-townhalls coming-online-townhalls))
    (when (or (pair? evac-cand-mins)
              (pair? safe-map-minerals)
              (pair? under-gas))
      (define evac-groups (make-hasheqv))
      (for ([w (in-list workers)]
            #:when (let* ([wtag (sat-worker-info-tag w)]
                          [wx (fl-num (sat-worker-info-x w))]
                          [wy (fl-num (sat-worker-info-y w))]
                          [ab (worker-ab w)]
                          [tgt (worker-tgt w)]
                          [targeting-online-min?
                           (and (gather-ability-id? ab)
                                (hash-has-key? owned-min-by-tag tgt))]
                          [targeting-online-gas?
                           (and (> tgt 0) (set-member? online-gas-tags tgt))] ; physics: >0 positive geyser tag
                          [targeting-depleted-gas?
                           (and (> tgt 0) (set-member? depleted-gas-tags tgt))] ; physics: >0 positive depleted geyser tag
                          [stuck-gather-at-depleted-gas?
                           (and (gather-ability-id? ab)
                                (= tgt 0) ; physics: 0 cleared target tag on empty geyser shell
                                (pair? depleted-gas-bldgs)
                                (ormap (lambda (dg)
                                         (fl<= (fl-dist wx wy
                                                        (fl-num (sat-gas-info-x dg))
                                                        (fl-num (sat-gas-info-y dg)))
                                               (fl-num SC2-GAS-HARVESTER-EXCLUSION-RADIUS)))
                                       depleted-gas-bldgs))]
                          [unleashed-attack-chase?
                           (and (pair? all-owned-ths)
                                (attack-ability-id? ab)
                                (for/and ([th (in-list all-owned-ths)])
                                  (fl> (fl-dist wx wy
                                                (fl-num (sat-base-info-x th))
                                                (fl-num (sat-base-info-y th)))
                                       22.0)))] ; physics: >22.0t outside owned base leash
                          [targeting-offline-or-orphan-min?
                           (and (gather-ability-id? ab)
                                (or (set-member? offline-min-tags tgt)
                                    (and (> tgt 0) ; physics: >0 positive target tag
                                         (not (set-member? all-gas-tags tgt))
                                         (not (hash-has-key? owned-min-by-tag tgt)))))]
                          [near-offline-th?
                           (and (pair? offline-townhalls)
                                (ormap (lambda (oth)
                                         (fl<= (fl-dist wx wy
                                                        (fl-num (sat-base-info-x oth))
                                                        (fl-num (sat-base-info-y oth)))
                                               (fl-num SC2-BASE-RESOURCE-RADIUS)))
                                       offline-townhalls)
                                (for/and ([onth (in-list online-townhalls)])
                                  (fl> (fl-dist wx wy
                                                (fl-num (sat-base-info-x onth))
                                                (fl-num (sat-base-info-y onth)))
                                       (fl-num SC2-BASE-RESOURCE-RADIUS))))])
                     (and (not (set-member? commanded-this-frame wtag))
                          (not (worker-carrying-cargo? w))
                          (not (worker-carrying-gas? w))
                          (not targeting-online-gas?)
                          (not targeting-online-min?)
                          (or (and (or targeting-depleted-gas? stuck-gather-at-depleted-gas?)
                                   (not (worker-returning-cargo? w)))
                              (and has-online-evac-base?
                                   (>= cur-loop (hash-ref xfer-cd-ht wtag 0)) ; governor-param: 112f (5.0s) per-worker evacuation ping-pong hysteresis
                                   (or targeting-offline-or-orphan-min?
                                       unleashed-attack-chase?
                                       (and near-offline-th? (not (worker-returning-cargo? w)))))))))
        (define wx (fl-num (sat-worker-info-x w)))
        (define wy (fl-num (sat-worker-info-y w)))
        (define tgt (worker-tgt w))
        (define near-dg-tag
          (cond
            [(and (> tgt 0) (set-member? depleted-gas-tags tgt)) tgt] ; physics: >0 depleted geyser target tag
            [else
             (for/first ([dg (in-list depleted-gas-bldgs)]
                         #:when (fl<= (fl-dist wx wy
                                               (fl-num (sat-gas-info-x dg))
                                               (fl-num (sat-gas-info-y dg)))
                                      (fl-num SC2-GAS-HARVESTER-EXCLUSION-RADIUS)))
               (sat-gas-info-tag dg))]))
        (define src-oth
          (and (not near-dg-tag)
               (for/first ([oth (in-list offline-townhalls)]
                           #:when (fl<= (fl-dist wx wy
                                                 (fl-num (sat-base-info-x oth))
                                                 (fl-num (sat-base-info-y oth)))
                                        (fl-num SC2-BASE-RESOURCE-RADIUS)))
                 (sat-base-info-tag oth))))
        (define grp-key
          (cond
            [(and near-dg-tag (> near-dg-tag 0)) (- near-dg-tag)] ; physics: negative geyser tag key isolates depleted-gas evac cd
            [src-oth src-oth]
            [else 0])) ; physics: 0 generic orphan group key
        (hash-update! evac-groups grp-key (lambda (prev) (cons w prev)) '()))
      (define evac-cd (if (> cur-loop 4032) 32 24)) ; governor-param: 32f post-3:00 vs 24f early evac retry cd
      (define rem-evac-gas-def (max 0 (- flow-gas-target eff-active-gas-workers))) ; physics: >=0 active gas worker deficit
      (for ([(grp-key grp-ws-rev) (in-hash evac-groups)])
        (when (or (> grp-key 0) ; physics: >0 offline TownHall group uses per-worker 112f hysteresis so unadmitted cohorts evacuate next beat
                  (>= (- cur-loop (hash-ref evac-last-ht grp-key -1000)) evac-cd)) ; governor-param: -1000 never-issued sentinel
          (define grp-ws (reverse grp-ws-rev))
          (define-values (gas-xfer-ws min-evac-ws)
            (if (and (< grp-key 0) ; physics: <0 depleted-geyser group key
                     (null? evac-cand-mins)
                     (null? safe-map-minerals)
                     (not rescue-issued-this-frame?)
                     (pair? under-gas)
                     (> rem-evac-gas-def 0)) ; physics: >=1 open gas demand slot
                (let* ([gb (first under-gas)]
                       [gb-ideal (min 3 (max SC2-IDEAL-WORKERS-PER-GEYSER ; physics: 3 workers/geyser cap
                                             (safe-int (sat-gas-info-ideal-harvesters gb) 0)))] ; physics: 0 fallback ideal
                       [gb-open (max 0 (- gb-ideal (gas-eff-assigned gb)))] ; physics: >=0 open slots on replacement geyser
                       [reachable (filter (lambda (w) (can-reach-gas? w gb)) grp-ws)]
                       [n-gas (min (length reachable) gb-open rem-evac-gas-def)])
                  (values (take reachable n-gas) '()))
                (values '() grp-ws)))
          (when (pair? gas-xfer-ws)
            (define gb (first under-gas))
            (define gtag (sat-gas-info-tag gb))
            (define gb-asgn (gas-eff-assigned gb))
            (define g-wtags
              (for/list ([w (in-list gas-xfer-ws)])
                (define wtag (sat-worker-info-tag w))
                (set-add! commanded-this-frame wtag)
                wtag))
            (set! rem-evac-gas-def (max 0 (- rem-evac-gas-def (length g-wtags)))) ; physics: deduct transferred gas workers
            (stage-commit!
             g-wtags
             3666 ; physics: AbilityId.HARVEST_GATHER = 3666
             (lambda (_admitted)
               (hash-set! evac-last-ht grp-key cur-loop)
               (hash-set! gas-fill-last-ht gtag (cons cur-loop gb-asgn))
               (set-box! gas-last-fill-box cur-loop)))
            (emit-dir! 'harvest-gather g-wtags gtag #t 'gas-refill))
          (when (and (pair? min-evac-ws)
                     (or (pair? evac-cand-mins) (pair? safe-map-minerals)))
            (define use-ldm? (null? evac-cand-mins))
            (define (fallback-for w)
              (if use-ldm?
                  (reachable-patches w safe-map-minerals)
                  (reachable-patches w evac-cand-mins owned-base-minerals)))
            ;; A stable order keeps pending transfers together when SC2
            ;; reorders the same workers. Skip a blocked leader without
            ;; denying the other workers their own route checks.
            (define ordered-evac (sort min-evac-ws < #:key sat-worker-info-tag))
            (define fallback-pool (fallback-for (first ordered-evac)))
            (define per-patch-cap
              (cond
                [(and (not closed-loop?) (<= (length fallback-pool) 1))
                 (length min-evac-ws)]
                [(and (<= (length fallback-pool) 2) (<= (length min-evac-ws) 5)) ; physics: <=2 remnant patches with <=5 workers coalesce into 1 urgent gather
                 (length min-evac-ws)]
                [else
                 3])) ; physics: <=3 workers per mineral patch batch prevents 6+-on-1 clumping
            (let split-evac ([rem-ws ordered-evac])
              ;; Prefer safe lines with space in the existing safety order.
              ;; Evacuate even when every reachable line is already full.
              (define destination
                (and (pair? rem-ws) (not use-ldm?)
                     (for/or ([th (in-list under-townhalls)] #:when (vacant? th))
                       (define pool (reachable-patches (first rem-ws) (minerals-near-th th)))
                       (and (pair? pool) (cons (sat-base-info-tag th) pool)))))
              (define cand-pool
                (cond [destination (cdr destination)]
                      [(null? rem-ws) '()]
                      [(eq? rem-ws ordered-evac) fallback-pool]
                      [else (fallback-for (first rem-ws))]))
              (when (and (pair? rem-ws) (null? cand-pool))
                (split-evac (cdr rem-ws)))
              (when (pair? cand-pool)
                (define best-min
                  (if use-ldm?
                      (pick-nearest-safe-map-mineral (first rem-ws) cand-pool)
                      (pick-best-slot-patch (first rem-ws) cand-pool)))
                (define cap (if destination (min per-patch-cap (hash-ref vacancies (car destination))) per-patch-cap))
                (define k
                  (for/sum ([w (in-list rem-ws)] [i (in-range cap)]
                            #:break (and (positive? i) (not (can-reach-patch? w best-min))))
                    1))
                (define-values (batch-ws rest-ws) (split-at rem-ws k))
                (define bmtag (sat-mineral-info-tag best-min))
                (define evac-wtags
                  (for/list ([w (in-list batch-ws)])
                    (define wtag (sat-worker-info-tag w))
                    (set-add! commanded-this-frame wtag)
                    (hash-set! patch-worker-counts bmtag (add1 (hash-ref patch-worker-counts bmtag 0))) ; physics: 0 base patch count
                    wtag))
                (when (pair? evac-wtags)
                  (when destination
                    (hash-update! vacancies (car destination) (lambda (n) (- n (length evac-wtags)))))
                  (stage-commit!
                   evac-wtags
                   3666 ; physics: AbilityId.HARVEST_GATHER = 3666
                   (lambda (admitted)
                     (hash-set! evac-last-ht grp-key cur-loop)
                     (for ([wtag (in-list admitted)])
                       (hash-set! xfer-cd-ht wtag (+ cur-loop 112)) ; governor-param: 112f (5.0s) base-evacuation hysteresis cooldown
                       (unless use-ldm?
                         (hash-set! patch-assign-ht wtag bmtag)))))
                  (emit-dir! 'harvest-gather evac-wtags bmtag (not use-ldm?) 'offline-base-evac))
                (split-evac rest-ws))))))))

  ;; ===========================================================================
  ;; Sec 1: Idle Worker Recovery (NEVER throttled by APM backoff!)
  ;; ===========================================================================
  ;; A large defense pull at one line does not own idle workers at
  ;; another. Keep the single-base rush hold. During a multi-base pull
  ;; allow only local jobs at completed, unthreatened lines with a
  ;; per-worker route check. The roster already excludes tactical leases.
  (define local-recovery?
    (and heavy-rush? fp (pair? ready-townhalls) (pair? (cdr ready-townhalls))
         (pair? online-ready-townhalls)))
  (cond
    [(and (or (not heavy-rush?) local-recovery?) (pair? idle-workers) (pair? owned-base-minerals))
     (cond
       [(and (not local-recovery?) (<= cur-loop 2688)) ; pro-data: <=2:00 early-game immediate idle worker recovery
        (define candidate-mins
          (if (pair? under-townhalls)
              (minerals-near-th (first under-townhalls))
              owned-base-minerals))
        (define sorted-cand-mins
          (sort candidate-mins fl< #:key (lambda (m) (hash-ref min-th-dist (sat-mineral-info-tag m) 999.0)))) ; physics: 999t unindexed mineral fallback
        ;; An evacuation MOVE can end with cargo still on the worker.
        ;; Only empty order queues reach this branch. Active returns,
        ;; leases and tactical evacuees remain under their current orders.
        (define early-idle-ws
          (filter (lambda (w)
                    (not (set-member? commanded-this-frame (sat-worker-info-tag w))))
                  idle-workers))
        (define-values (locked-fp3-ws fresh-early-idle-ws)
          (if (<= cur-loop 336) ; physics: <=336f (15.0s) FP-3 opening close-patch lock returns post-build Probes to prior patch
              (partition (lambda (w)
                           (define prev (hash-ref patch-assign-ht (sat-worker-info-tag w) #f))
                           (define patch (and prev (hash-ref owned-min-by-tag prev #f)))
                           (and patch (can-reach-patch? w patch)))
                         early-idle-ws)
              (values '() early-idle-ws)))
        (define (assign-early! wtags bmtag)
          (for ([wtag (in-list wtags)])
            (set-add! commanded-this-frame wtag)
            (hash-update! patch-worker-counts bmtag add1 0))
          (stage-commit!
           wtags
           3666 ; physics: AbilityId.HARVEST_GATHER = 3666
           (lambda (admitted)
             (for ([wtag (in-list admitted)])
               (hash-set! idle-last-ht wtag cur-loop)
               (hash-set! patch-assign-ht wtag bmtag))))
          (emit-dir! 'harvest-gather wtags bmtag #t 'idle-worker-recovery))
        (for ([w (in-list locked-fp3-ws)])
          (define wtag (sat-worker-info-tag w))
          (assign-early! (list wtag) (hash-ref patch-assign-ht wtag)))
        (when (and (pair? fresh-early-idle-ws) (pair? sorted-cand-mins))
          (define best-min (pick-best-slot-patch (first fresh-early-idle-ws) sorted-cand-mins))
          ;; Keep the opening group click when possible. A worker on the
          ;; other flank can have a different safe approach to the line.
          (define (target w)
            (cond
              [(can-reach-patch? w best-min) (sat-mineral-info-tag best-min)]
              [else
               (define clear
                 (reachable-patches w (remq best-min sorted-cand-mins)
                                    (remq* sorted-cand-mins owned-base-minerals)))
               (and (pair? clear) (sat-mineral-info-tag (pick-best-slot-patch w clear)))]))
          (define jobs
            (for/list ([w (in-list fresh-early-idle-ws)]
                       #:do [(define tag (target w))] #:when tag)
              (cons tag (sat-worker-info-tag w))))
          (for ([batch (in-list (group-by car jobs eqv?))])
            (define bmtag (caar batch))
            (define wtags (map cdr batch))
            (assign-early! wtags bmtag)))]
       [else
        (define idle-cd (if (> cur-loop 4032) 32 24)) ; governor-param: 32f post-3:00 vs 24f early idle retry cd
        (define idle-by-dst (make-hasheqv))
        (define proposals (make-hasheqv))
        (when closed-loop? (hash-set! idle-proposals st proposals))
        ;; SC2 observation order changes between frames. Keep each worker's
        ;; pending job stable while the camera is busy elsewhere.
        (for ([w (in-list (sort idle-workers < #:key sat-worker-info-tag))]
              #:when (let ([wtag (sat-worker-info-tag w)])
                       (and (not (set-member? commanded-this-frame wtag))
                            (>= (- cur-loop (hash-ref idle-last-ht wtag -1000)) idle-cd)))) ; governor-param: never-issued sentinel
          (define wx (fl-num (sat-worker-info-x w)))
          (define wy (fl-num (sat-worker-info-y w)))
          (define (distance th)
            (fl-dist wx wy (fl-num (sat-base-info-x th)) (fl-num (sat-base-info-y th))))
          ;; Claim a vacancy only after finding a route for this worker.
          ;; Overflow can still mine at a reachable full base.
          (define (assign! dkey patches)
            (define clear (reachable-patches w patches))
            (and (pair? clear)
                 (begin
                   (hash-update! idle-by-dst dkey (lambda (prev) (cons (cons w clear) prev)) '())
                   #t)))
          (cond
            [(null? safe-online-townhalls) (assign! 0 owned-base-minerals)]
            [else
             (define destinations
               (if local-recovery?
                   (filter (lambda (th) (fl<= (distance th) SC2-LEGAL-MINERAL-OWN-TH-MAX-DIST))
                           online-ready-townhalls)
                   safe-online-townhalls))
             (define ordered (sort destinations fl< #:key distance #:cache-keys? #t))
             (for*/or ([open? '(#t #f)] [th (in-list ordered)] #:when (eq? open? (vacant? th)))
               (define key (sat-base-info-tag th))
               (and (assign! key (minerals-near-th th))
                    (begin (when open? (hash-update! vacancies key sub1)) #t)))]))
        ;; Keep workers waiting for the same patch together. Recutting the
        ;; whole line into triples after one departure changes other workers'
        ;; targets and restarts their camera waits. Recheck occupancy below.
        (define (pending-groups dkey entries)
          (define (pending-batch entry)
            (define old (hash-ref previous-idle (sat-worker-info-tag (car entry)) #f))
            (and old (= (idle-request-base old) dkey)
                 (for/or ([m (in-list (cdr entry))])
                   (and (= (sat-mineral-info-tag m) (idle-request-patch old)) old))))
          (define-values (waiting fresh) (partition pending-batch entries))
          ;; Each batch shares one proposal. Two batches sent to the same
          ;; patch can be separated by other claims on the line.
          ;; Rebuild an empty line in arrival order. Otherwise a small
          ;; click budget repeatedly serves the lowest tags while the last
          ;; miners never receive their first order. Keep established lines
          ;; stable so miners already in flight retain their slots.
          (define batches (group-by pending-batch waiting eq?))
          (define restart?
            (and (pair? batches) (pair? (cdr batches))
                 (for/or ([th (in-list online-ready-townhalls)])
                   (and (= (sat-base-info-tag th) dkey)
                        (zero? (th-effective-assigned th))
                        (zero? (th-workers-targeting-mins th))))))
          (define (since group)
            (idle-request-since (hash-ref previous-idle (sat-worker-info-tag (caar group)))))
          (append (if restart? (sort batches < #:key since) batches) (list fresh)))
        (for* ([(dkey grp-rev) (in-hash idle-by-dst)]
               [group (in-list (pending-groups dkey (reverse grp-rev)))])
          (let slice-loop ([rem group])
            (when (pair? rem)
              (define lead (caar rem))
              (define clear (cdar rem))
              (define best (pick-best-slot-patch lead clear))
              (define old (hash-ref previous-idle (sat-worker-info-tag lead) #f))
              (define best-min
                (or (and old (= (idle-request-base old) dkey)
                         (<= (hash-ref patch-worker-counts (idle-request-patch old) 0)
                             (add1 (hash-ref patch-worker-counts (sat-mineral-info-tag best) 0)))
                         (findf (lambda (m) (= (sat-mineral-info-tag m) (idle-request-patch old))) clear))
                    best))
              (define bmtag (sat-mineral-info-tag best-min))
              ;; End the batch at an incompatible route. The next worker
              ;; leads its own batch instead of losing its turn.
              (define k
                (for/sum ([entry (in-list rem)] [i (in-range 3)] ; pro-data: up to three workers per patch
                          #:break (not (memq best-min (cdr entry))))
                  1))
              (define-values (chunk rest) (split-at rem k))
              ;; Split groups keep their place. A new route starts a new wait.
              (define proposal
                (idle-request dkey bmtag
                              (if (and old (= (idle-request-base old) dkey)
                                       (= (idle-request-patch old) bmtag))
                                  (idle-request-since old) cur-loop)))
              (define wtags
                (for/list ([entry (in-list chunk)])
                  (define wtag (sat-worker-info-tag (car entry)))
                  (when closed-loop? (hash-set! proposals wtag proposal))
                  (set-add! commanded-this-frame wtag)
                  wtag))
              (hash-update! patch-worker-counts bmtag (lambda (n) (+ n k)) 0)
              (stage-commit!
               wtags
               3666 ; physics: AbilityId.HARVEST_GATHER = 3666
               (lambda (admitted)
                 (for ([wtag (in-list admitted)])
                   (hash-remove! proposals wtag)
                   (hash-set! idle-last-ht wtag cur-loop)
                   (hash-set! patch-assign-ht wtag bmtag))))
              (emit-dir! 'harvest-gather wtags bmtag #t 'idle-worker-recovery)
              (slice-loop rest))))])]
    [(and (not heavy-rush?) (null? owned-base-minerals) (pair? safe-map-minerals))
     (define ldm-ws
       (filter (lambda (w)
                 (define wtag (sat-worker-info-tag w))
                 (and (not (set-member? commanded-this-frame wtag))
                      (not (worker-carrying-cargo? w))
                      (not (worker-returning-cargo? w))
                      (or (<= cur-loop 2688) ; pro-data: <=2:00 early long-distance mine window
                          (>= (- cur-loop (hash-ref idle-last-ht wtag -1000)) 24)))) ; governor-param: 24f retry cd
               idle-workers))
     (when (pair? ldm-ws)
       (let ldm-loop ([rem-ws ldm-ws])
         (when (pair? rem-ws)
           (define k (min 3 (length rem-ws))) ; pro-data: <=3 workers per distant mineral patch
           (define chunk (take rem-ws k))
           (define best-min (pick-nearest-safe-map-mineral (first chunk) safe-map-minerals))
           (define bmtag (sat-mineral-info-tag best-min))
           (define ldm-wtags
             (for/list ([w (in-list chunk)] #:when (can-reach-patch? w best-min))
               (define wtag (sat-worker-info-tag w))
               (set-add! commanded-this-frame wtag)
               (hash-set! patch-worker-counts bmtag (add1 (hash-ref patch-worker-counts bmtag 0))) ; physics: 0 base patch count
               wtag))
           (stage-commit!
            ldm-wtags
            3666 ; physics: AbilityId.HARVEST_GATHER = 3666
            (lambda (admitted)
              (for ([wtag (in-list admitted)])
                (hash-set! idle-last-ht wtag cur-loop))))
           (emit-dir! 'harvest-gather ldm-wtags bmtag #f 'idle-long-distance-mine)
           (ldm-loop (drop rem-ws k)))))])

  ;; ===========================================================================
  ;; Sec 2: Flow-Balanced Gas Building Refill (Loop 88A)
  ;;   Refills toward `flow-gas-target` (`G*`) with zero static bank ladders!
  ;; ===========================================================================
  (set-box! gas-pull-latch-box gas-pull-needed?)
  (define mined-out-gas-starved?
    (and (null? owned-base-minerals)
         (= flow-gas-target 0)))
  (define mined-out-safe-map-minerals
    (if mined-out-gas-starved? safe-map-minerals '()))
  (define mined-out-gas-evac?
    (and mined-out-gas-starved?
         (pair? mined-out-safe-map-minerals)))
  (define gas-resaturate-blocked?
    (or heavy-rush?
        mined-out-gas-starved?
        (<= gas-deficit 0)))

  ;; Try the next site if the first has no worker with a clear route.
  (define filled? #f)
  (for ([gb (in-list under-gas)]
        #:break (or filled? rescue-issued-this-frame? gas-resaturate-blocked?))
    (define gtag (sat-gas-info-tag gb))
    (define gb-asgn (gas-eff-assigned gb))
    (define gx (fl-num (sat-gas-info-x gb)))
    (define gy (fl-num (sat-gas-info-y gb)))
    (define zero-gas-workers-now? (= eff-active-gas-workers 0))
    (define prev-fill (hash-ref gas-fill-last-ht gtag #f))
    (define fill-retry-cd (if (and zero-gas-workers-now? (< cur-gas 100)) 24 32))
    (define fill-retry-throttled?
      (and prev-fill
           (< (- cur-loop (car prev-fill)) fill-retry-cd)
           (<= gb-asgn (cdr prev-fill))))
    (define fill-opp-throttled?
      (and (< (- cur-loop (unbox gas-last-pull-box)) 112)
           (not (and zero-gas-workers-now? (< cur-gas 100)))
           (not gas-boost-active?)))
    (when (and (not fill-retry-throttled?) (not fill-opp-throttled?))
      (define (eligible-for-gas? w)
        (and (not (set-member? commanded-this-frame (sat-worker-info-tag w)))
             (not (worker-carrying-cargo? w))
             (not (worker-carrying-gas? w))
             (not (worker-returning-cargo? w))
             (not (set-member? all-gas-tags (worker-tgt w)))
             (or zero-gas-workers-now?
                 (worker-idle? w)
                 (set-member? depleted-gas-tags (worker-tgt w))
                 (for/and ([other-gb (in-list ready-gas-bldgs)])
                   (fl> (fl-dist (fl-num (sat-gas-info-x other-gb))
                                 (fl-num (sat-gas-info-y other-gb))
                                 (fl-num (sat-worker-info-x w))
                                 (fl-num (sat-worker-info-y w)))
                        (fl-num SC2-GAS-HARVESTER-EXCLUSION-RADIUS))))
             (can-reach-gas? w gb)))
      (define eligible-idle (filter eligible-for-gas? idle-workers))
      (define eligible-all (filter eligible-for-gas? workers))
      (define fallback-carrying-min
        (if (and (null? eligible-idle)
                 (null? eligible-all)
                 zero-gas-workers-now?
                 (> flow-gas-target 0))
            (filter (lambda (w)
                      (and (not (set-member? commanded-this-frame (sat-worker-info-tag w)))
                           (not (worker-carrying-gas? w))
                           (not (set-member? all-gas-tags (worker-tgt w)))
                           (can-reach-gas? w gb)))
                    workers)
            '()))
      (define-values (candidate-workers allow-carry?)
        (cond
          [(pair? eligible-idle) (values eligible-idle #f)]
          [(pair? eligible-all) (values eligible-all #f)]
          [else (values fallback-carrying-min #t)]))
      (when (pair? candidate-workers)
        (define gb-ideal (min 3 (max SC2-IDEAL-WORKERS-PER-GEYSER
                                     (safe-int (sat-gas-info-ideal-harvesters gb) 0))))
        (define gb-need (min 3 (max 0 (- gb-ideal gb-asgn))))
        (define max-fill-by-target (min gb-need gas-deficit))
        (define fill-cap
          (cond
            [gas-boost-active?
             (min (if allow-carry? 2 3) max-fill-by-target)]
            [allow-carry?
             (min 1 max-fill-by-target)]
            [else max-fill-by-target]))
        (when (> fill-cap 0)
          (define ranked-gas-ws
            (sort candidate-workers
                  fl<
                  #:key (lambda (w)
                          (fl-dist gx gy
                                   (fl-num (sat-worker-info-x w))
                                   (fl-num (sat-worker-info-y w))))))
          (define chosen-gas-ws (take ranked-gas-ws (min fill-cap (length ranked-gas-ws))))
          (define fill-wtags
            (for/list ([w (in-list chosen-gas-ws)]
                       #:when (or (not (worker-carrying-cargo? w))
                                  (and allow-carry? (not (worker-carrying-gas? w)))))
              (define wtag (sat-worker-info-tag w))
              (set-add! commanded-this-frame wtag)
              wtag))
          (when (pair? fill-wtags)
            (set! filled? #t)
            (stage-commit!
             fill-wtags
             3666 ; physics: AbilityId.HARVEST_GATHER = 3666
             (lambda (_admitted)
               (hash-set! gas-fill-last-ht gtag (cons cur-loop gb-asgn))
               (set-box! gas-last-fill-box cur-loop)))
            (define fill-p1?
              (or (<= cur-loop 2688) ; pro-data: <=2:00 early gas fill priority window
                  zero-gas-workers-now?
                  gas-boost-active?
                  (>= gas-deficit 2))) ; governor-param: >=2 gas-worker deficit priority threshold
            (emit-dir! 'harvest-gather fill-wtags gtag fill-p1?
                       (if gas-boost-active? 'gas-refill-boosted 'gas-refill)))))))

  ;; ===========================================================================
  ;; Sec 3: Inter-Base Over-Saturated Mineral Transfer
  ;;   Loop 66: `apm-pressure-backoff?` doubles per-base cooldown (`48 -> 96f`)
  ;; ===========================================================================
  (define vacant-townhalls (filter vacant? under-townhalls))
  (when (and (not heavy-rush?)
             (pair? vacant-townhalls)
             (pair? owned-base-minerals))
    (define workers-by-patch (make-hasheqv))
    (for ([w (in-list workers)])
      (define target (worker-tgt w))
      (hash-set! workers-by-patch target (cons w (hash-ref workers-by-patch target '()))))
    (define (destination-score th)
      (fl+ (fl* 1000.0 (th-safety-score th))
           (exact->inexact (th-effective-assigned th))))
    (define (try-transfer! dst-th)
      (define dx (fl-num (sat-base-info-x dst-th)))
      (define dy (fl-num (sat-base-info-y dst-th)))
      (define dst-tag (sat-base-info-tag dst-th))
      (define dst-deficit (hash-ref vacancies dst-tag))
      (define dst-mins (minerals-near-th dst-th))
      (define dst-near-mins (hash-ref th-near-ht dst-tag '()))
      (define dst-min-tags (for/seteqv ([m (in-list dst-mins)]) (sat-mineral-info-tag m)))
      (define dst-near-slots-needed
        (for/sum ([m (in-list dst-near-mins)])
          (max 0 (- 2 (hash-ref patch-worker-counts (sat-mineral-info-tag m) 0)))))
      (define early-natural-split?
        (and (<= cur-loop 6048) ; pro-data: opening split through 4:30
             (>= (length dst-mins) 4)
             (< (th-effective-assigned dst-th) 8)))
      ;; Loop 72 A2: Post-4:30 (> 6048f) safe 3rd/4th-base kickstart (never drop any donor < 12!)
      (define midgame-newbase-kickstart?
        (and (or (> cur-loop 6048) post-hold-3rd-sat-window?) ; pro-data: 4:30 or post-hold 3rd-base kickstart window
             (>= (if post-hold-3rd-sat-window?
                     (length online-townhalls)
                     (length online-ready-townhalls))
                 3)
             (>= (length dst-mins) 6)
             (< (th-effective-assigned dst-th) 6)))
      (define midgame-donors
        (if midgame-newbase-kickstart?
            (filter (lambda (th)
                      (and (not (= (sat-base-info-tag th) dst-tag))
                           (>= (th-effective-assigned th) 15)))
                    online-ready-townhalls)
            '()))
      (define donor-min-workers (if early-natural-split? 12 14))
      (define donor-keep-workers (if early-natural-split? 10 13))
      (define donor-candidates
        (if (<= cur-loop 6048) ; pro-data: opening donor window through 4:30
            (filter (lambda (th)
                      (and (not (= (sat-base-info-tag th) dst-tag))
                           (>= (th-effective-assigned th) donor-min-workers)))
                    online-ready-townhalls)
            '()))
      ;; An unavailable source must not block a safe transfer from another
      ;; line. Prefer the largest surplus, retaining the existing donor floors
      ;; when no line has surplus workers.
      (define (surplus th) (- (th-effective-assigned th) (th-effective-ideal th)))
      (define early-donor? (and (pair? donor-candidates) (> dst-near-slots-needed 0)))
      (define sources
        (cond
          [(pair? over-townhalls) (sort over-townhalls > #:key surplus)]
          [early-donor? (sort donor-candidates > #:key th-effective-assigned)]
          [else (sort midgame-donors > #:key th-effective-assigned)]))
      (define in-flight-to-dst
        (for*/sum ([tag (in-set dst-min-tags)]
                   [w (in-list (hash-ref workers-by-patch tag '()))])
          (if (fl> (fl-dist dx dy (fl-num (sat-worker-info-x w)) (fl-num (sat-worker-info-y w)))
                   8.0) 1 0))) ; physics: outside the receiving mineral line
      (define (transfer-budget sth)
        (define extra
          (cond [(pair? over-townhalls) (surplus sth)]
                [early-donor? (- (th-effective-assigned sth) donor-keep-workers)]
                [else (- (th-effective-assigned sth) 12)])) ; pro-data: retain 12 workers per midgame donor
        (define post-opening? (or (> cur-loop 6048) post-hold-3rd-sat-window?)) ; pro-data: 4:30 or post-hold third
        (define rem-surp (max 0 (- extra in-flight-to-dst)))
        (define rem-def (max 0 (- dst-deficit in-flight-to-dst)))
        (define cap
          (cond
            [(pair? over-townhalls)
             (cond
               [(and post-opening? (< extra 2) (>= (th-effective-assigned dst-th) 8)) 0] ; pro-data: reserve small surplus
               [(and post-opening? (>= rem-surp 4) (>= rem-def 4)) 4] ; pro-data: 4-worker transfer batch
               [(or early-natural-split? (>= rem-surp 2)) 2]
               [else 1])]
            [early-donor?
             (min (if (or early-natural-split? (>= rem-surp 2)) 2 1)
                  (- dst-near-slots-needed in-flight-to-dst))]
            [else (min 4 (- 6 (th-effective-assigned dst-th) in-flight-to-dst))])) ; pro-data: seed up to 6 miners
        (values extra (min cap rem-surp rem-def)))
      (define xfer-base-cd (if apm-pressure-backoff? 96 48))
      (for/or ([src-th (in-list sources)]
               #:when (or (> cur-loop 336) ; physics: preserve first 15s opening patch lock
                          (>= (length online-ready-townhalls) 2))
               #:when (>= (- cur-loop (hash-ref xfer-base-cd-ht (sat-base-info-tag src-th) -1000))
                          xfer-base-cd)
               #:do [(define-values (src-surplus transfer-limit) (transfer-budget src-th))]
               #:when (positive? transfer-limit))
        (define sx (fl-num (sat-base-info-x src-th)))
        (define sy (fl-num (sat-base-info-y src-th)))
        (define transferable
          (filter (lambda (w)
                    (define wtag (sat-worker-info-tag w))
                    (define wx (fl-num (sat-worker-info-x w)))
                    (define wy (fl-num (sat-worker-info-y w)))
                    (define tgt (worker-tgt w))
                    (and (not (set-member? commanded-this-frame wtag))
                         (>= cur-loop (hash-ref xfer-cd-ht wtag 0))
                         (not (worker-carrying-cargo? w))
                         (not (worker-returning-cargo? w))
                         (not (set-member? all-gas-tags tgt))
                         (not (set-member? dst-min-tags tgt))
                         (fl<= (fl-dist sx sy wx wy) (fl-num SC2-BASE-RESOURCE-RADIUS))
                         (for/and ([gb (in-list ready-gas-bldgs)])
                           (fl> (fl-dist (fl-num (sat-gas-info-x gb))
                                         (fl-num (sat-gas-info-y gb))
                                         wx wy)
                                (fl-num SC2-GAS-HARVESTER-EXCLUSION-RADIUS)))))
                  (append* (hash-ref workers-by-patch 0 '())
                           (for/list ([m (in-list (minerals-near-th src-th))])
                             (hash-ref workers-by-patch (sat-mineral-info-tag m) '())))))
        (define (xfer-worker-score w)
          (define wtag (sat-worker-info-tag w))
          (define wx (fl-num (sat-worker-info-x w)))
          (define wy (fl-num (sat-worker-info-y w)))
          (define ord-tgt (and (gather-ability-id? (worker-ab w)) (worker-tgt w)))
          (define eff-tgt (or ord-tgt (hash-ref patch-assign-ht wtag #f)))
          (define patch-far?
            (if (and eff-tgt (hash-has-key? min-is-far-ht eff-tgt))
                (hash-ref min-is-far-ht eff-tgt #f)
                (fl>= (fl-dist sx sy wx wy) 6.75)))
          (fl+ (if patch-far? -25.0 25.0)
               (fl+ (if (worker-idle? w) -5.0 0.0)
                    (fl* 0.1 (fl-dist dx dy wx wy)))))
        (define ranked-xfers (sort transferable fl< #:key xfer-worker-score))
        ;; Check each worker before spending a place in the batch. The
        ;; highest-ranked worker can be on the wrong side of a threat.
        (define chosen-xfers
          (for/fold ([chosen '()] #:result (reverse chosen))
                    ([w (in-list ranked-xfers)]
                     #:break (= (length chosen) transfer-limit)
                     #:do [(define patches (reachable-patches w dst-mins))]
                     #:when (pair? patches))
            (cons (cons w patches) chosen)))
        (define depleted-base-urgent-xfer?
          (and (> cur-loop 6048) ; pro-data: post-opening depleted-base resaturation window
               (>= src-surplus 6))) ; pro-data: 6 surplus workers warrant urgent resaturation
        (let split-xfer ([rem chosen-xfers])
          (when (pair? rem)
            (define lead (car rem))
            (define patch (pick-best-slot-patch (car lead) (cdr lead)))
            (define batch-size
              (cond [(null? (cdr dst-mins)) (length rem)]
                    [(and (pair? (cdr rem)) (memq patch (cdr (cadr rem)))) 2] ; physics: pair miners on one patch
                    [else 1]))
            (define-values (batch rest) (split-at rem batch-size))
            (define bmtag (sat-mineral-info-tag patch))
            (define tags
              (for/list ([entry (in-list batch)])
                (define tag (sat-worker-info-tag (car entry)))
                (set-add! commanded-this-frame tag)
                tag))
            (hash-update! patch-worker-counts bmtag (lambda (n) (+ n batch-size)) 0)
            (stage-commit!
             tags
             3666 ; physics: AbilityId.HARVEST_GATHER
             (lambda (admitted)
               (hash-set! xfer-base-cd-ht (sat-base-info-tag src-th) cur-loop)
               (for ([tag (in-list admitted)])
                 (hash-set! patch-assign-ht tag bmtag)
                 (hash-set! xfer-cd-ht tag (+ cur-loop 96))))) ; governor-param: per-worker transfer cooldown
            (emit-dir! 'harvest-gather tags bmtag
                       (or early-natural-split? depleted-base-urgent-xfer?)
                       (if early-natural-split? 'early-natural-transfer 'inter-base-transfer))
            (split-xfer rest)))
        (pair? chosen-xfers)))
    ;; Stop at the first feasible batch. A blocked or already supplied
    ;; destination must not prevent work at another safe line.
    (ormap try-transfer! (sort vacant-townhalls fl< #:key destination-score)))

  ;; ===========================================================================
  ;; Sec 4: Flow-Balanced Gas Pullback Back to Minerals (Loop 88A)
  ;;   Pulls surplus gas workers down to `flow-gas-target` (`G*`) with +-1w
  ;;   deadband hysteresis & 112f opposite cooldown (zero static bank ladders!).
  ;; ===========================================================================
  (define gas-surplus (max 0 (- eff-active-gas-workers flow-gas-target)))
  (define grms-urgent-pull?
    (and gas-pull-needed?
         (or min-starved-surplus-pull?
             genuine-gas-overflow?
             mined-out-gas-evac?)))
  ;; Smooth pullback cap (<= 2 workers per 112f cooldown unless cur-gas genuinely
  ;; exceeds 2x horizon gas demand, mineral-starved pull is active, or local minerals are mined out).
  (define max-gas-pulls-this-step
    (if (and (or gas-pull-active? (not gas-zero-freeze-rescue?))
             gas-pull-needed?)
        (let* ([base-cap (if (or genuine-gas-overflow? mined-out-gas-evac?)
                             (if (and (= flow-gas-target 0) (>= gas-surplus 4)) 4 3) ; governor-param: overflow pull batch
                             2)] ; governor-param: routine pull batch
               [per-step-cap (if min-starved-surplus-pull?
                                 (min 8 (max base-cap (- eff-active-gas-workers eff-min-starved-cap))) ; governor-param: <=8w mineral-starved surplus transfer
                                 base-cap)])
          (min per-step-cap gas-surplus))
        0))
  (define gas-pull-cand-mins
    (cond
      [(and (pair? under-townhalls) (pair? owned-base-minerals))
       (minerals-near-th (first under-townhalls))]
      [(pair? owned-base-minerals) owned-base-minerals]
      [mined-out-gas-evac? mined-out-safe-map-minerals]
      [else '()]))
  (define prev-pull-state (unbox gas-pull-last-box))
  (define pull-retry-throttled?
    (and (< (- cur-loop (car prev-pull-state)) 32) ; governor-param: 32f retry guard
         (>= eff-active-gas-workers (cdr prev-pull-state))))
  (define pull-same-cd (if (or min-starved-surplus-pull? genuine-gas-overflow? mined-out-gas-evac?) 48 112)) ; governor-param: 48f urgent vs 112f routine pull cd
  (define pull-same-cd-throttled?
    (and (< (- cur-loop (unbox gas-last-pull-box)) pull-same-cd)
         (not mined-out-gas-evac?)))
  (define pull-opp-throttled?
    (and (< (- cur-loop (unbox gas-last-fill-box)) 112)
         (not grms-urgent-pull?)
         (not mined-out-gas-evac?)))
  (when (and (> max-gas-pulls-this-step 0)
             (not pull-retry-throttled?)
             (not pull-same-cd-throttled?)
             (not pull-opp-throttled?)
             (pair? gas-pull-cand-mins)
             (pair? ready-gas-bldgs))
    (define cand-mins gas-pull-cand-mins)
    (define (targeting-gas-bldg? w)
      (set-member? all-gas-tags (worker-tgt w)))
    (define allow-carrying-gas-pull?
      (or grms-urgent-pull?
          mined-out-gas-evac?))
    (define non-carrying-gas-workers
      (filter (lambda (w)
                (and (not (set-member? commanded-this-frame (sat-worker-info-tag w)))
                     (not (worker-carrying-cargo? w))
                     (not (worker-returning-cargo? w))
                     (targeting-gas-bldg? w)))
              workers))
    (define carrying-gas-workers
      (if allow-carrying-gas-pull?
          (filter (lambda (w)
                    (and (not (set-member? commanded-this-frame (sat-worker-info-tag w)))
                         (or (worker-carrying-gas? w)
                             (and (or (worker-carrying-cargo? w) (worker-returning-cargo? w))
                                  (targeting-gas-bldg? w)))))
                  workers)
          '()))
    (define pull-candidates (append non-carrying-gas-workers carrying-gas-workers))
    (define chosen-pulls
      (take pull-candidates (min max-gas-pulls-this-step (length pull-candidates))))
    (when (pair? chosen-pulls)
      (define eligible-pulls
        (filter (lambda (gw)
                  (or (not (worker-carrying-cargo? gw))
                      allow-carrying-gas-pull?))
                chosen-pulls))
      (when (pair? eligible-pulls)
        (define mined-out-evac-mode?
          (and (null? owned-base-minerals) mined-out-gas-evac?))
        (define pull-urgent?
          (or (<= cur-loop 2688) ; pro-data: <=2:00 early gas pullback priority window
              (and (not mined-out-evac-mode?) grms-urgent-pull?)))
        (define pull-reason
          (cond
            [mined-out-evac-mode? 'gas-pull-mined-out-evac]
            [(<= cur-loop 2688) 'gas-pull-early] ; pro-data: <=2:00 early gas pullback label
            [grms-urgent-pull? 'gas-pull-grms-urgent]
            [else 'gas-pull-routine]))
        (define pull-patch-cap
          (if (and (not closed-loop?) (<= (length cand-mins) 1)) (length eligible-pulls) 3)) ; governor-param: <=3 workers per mineral patch
        (let split-pulls ([rem-pulls eligible-pulls])
          (when (pair? rem-pulls)
            (define-values (batch-pulls rest-pulls)
              (split-at rem-pulls (min pull-patch-cap (length rem-pulls))))
            (define best-min
              (if mined-out-evac-mode?
                  (pick-nearest-safe-map-mineral (first batch-pulls) cand-mins)
                  (pick-best-slot-patch (first batch-pulls) cand-mins)))
            (define bmtag (sat-mineral-info-tag best-min))
            (define pull-wtags
              (for/list ([gw (in-list batch-pulls)])
                (define wtag (sat-worker-info-tag gw))
                (set-add! commanded-this-frame wtag)
                (hash-set! patch-worker-counts bmtag (add1 (hash-ref patch-worker-counts bmtag 0))) ; physics: 0 base patch count
                wtag))
            (stage-commit!
             pull-wtags
             3666 ; physics: AbilityId.HARVEST_GATHER = 3666
             (lambda (admitted)
               (set-box! gas-pull-last-box (cons cur-loop eff-active-gas-workers))
               (set-box! gas-last-pull-box cur-loop)
               (unless mined-out-evac-mode?
                 (for ([wtag (in-list admitted)])
                   (hash-set! patch-assign-ht wtag bmtag)))))
            (emit-dir! 'harvest-gather pull-wtags bmtag pull-urgent? pull-reason)
            (split-pulls rest-pulls))))))

  ;; ===========================================================================
  ;; Sec 5: Idle MULE Re-Tasking Onto Nearby Safe Mineral Patches
  ;; ===========================================================================
  (when (and (pair? owned-base-minerals) (pair? safe-mules))
    (for ([m (in-list safe-mules)]
          #:when (and (sat-mule-info? m)
                      (sat-mule-info-idle? m)
                      (>= (- cur-loop (hash-ref mule-idle-ht (sat-mule-info-tag m) -1000)) 24))) ; governor-param: 24f (~1.1s) idle MULE retask cd
      (define mtag (sat-mule-info-tag m))
      (define ux (fl-num (sat-mule-info-x m)))
      (define uy (fl-num (sat-mule-info-y m)))
      (define near-owned-mins
        (filter (lambda (mp)
                  (define mx (fl-num (sat-mineral-info-x mp)))
                  (define my (fl-num (sat-mineral-info-y mp)))
                  (and (sat-mineral-info-safe-for-mule? mp)
                       (fl<= (fl-dist ux uy mx my) 14.0) ; physics: <=14.0t MULE local base search radius
                       (or (null? ready-townhalls)
                           (ormap (lambda (th)
                                    (fl<= (fl-dist mx my
                                                   (fl-num (sat-base-info-x th))
                                                   (fl-num (sat-base-info-y th)))
                                          12.0)) ; physics: <=12.0t owned TownHall mineral line radius
                                  ready-townhalls))))
                owned-base-minerals))
      (when (pair? near-owned-mins)
        (define best-m
          (argmin (lambda (mp)
                    (fl-dist ux uy (fl-num (sat-mineral-info-x mp)) (fl-num (sat-mineral-info-y mp))))
                  near-owned-mins))
        (stage-commit!
         (list mtag)
         3666 ; physics: AbilityId.HARVEST_GATHER = 3666
         (lambda (_admitted)
           (hash-set! mule-idle-ht mtag cur-loop)))
        (emit-dir! 'harvest-gather
                   (list mtag)
                   (sat-mineral-info-tag best-m)
                   (<= cur-loop 2688) ; pro-data: <=2:00 early MULE priority window
                   'mule-idle-retask))))

  (hash-set! PENDING-SAT-COMMITS-HT st (reverse pending-commits-rev))
  (unless closed-loop?
    (commit-worker-saturation-directives! st 'all))
  (if (and wsat-subtick-sig (null? directives-rev))
      (hash-set! WSAT-SUBTICK-MEMO-HT st (vector cur-loop wsat-subtick-sig))
      (hash-remove! WSAT-SUBTICK-MEMO-HT st))
  (reverse directives-rev))))

(define (evaluate-worker-saturation-proposals
         st
         #:loop cur-loop-raw
         #:race race-sym
         #:minerals cur-min-raw
         #:gas cur-gas-raw
         #:workers worker-infos
         #:bases base-infos
         #:gas-buildings gas-infos
         #:minerals-fields min-infos
         #:mules [mule-infos '()]
         #:heavy-worker-rush-active? [heavy-rush? #f]
         #:gas-starvation-boost? [gas-starvation-boost? #f]
         #:apm-pressure-backoff? [apm-pressure-backoff? #f]
         #:mineral-demand-rate [mineral-demand-rate #f]
         #:gas-demand-rate [gas-demand-rate #f]
         #:desired-gas-workers [desired-gas-workers #f]
         #:th-rally-targets [th-rally-targets #f]
         #:enemy-base-coords [enemy-base-coords '()])
  (evaluate-worker-saturation-policy!
   st
   #:loop cur-loop-raw
   #:race race-sym
   #:minerals cur-min-raw
   #:gas cur-gas-raw
   #:workers worker-infos
   #:bases base-infos
   #:gas-buildings gas-infos
   #:minerals-fields min-infos
   #:mules mule-infos
   #:heavy-worker-rush-active? heavy-rush?
   #:gas-starvation-boost? gas-starvation-boost?
   #:apm-pressure-backoff? apm-pressure-backoff?
   #:mineral-demand-rate mineral-demand-rate
   #:gas-demand-rate gas-demand-rate
   #:desired-gas-workers desired-gas-workers
   #:closed-loop? #t
   #:th-rally-targets th-rally-targets
   #:enemy-base-coords enemy-base-coords))

(define (mineral-starved-gas-pull-active?
         active-geysers
         minerals
         gas
         #:saving-gas-cost [saving-gas 0]
         #:currently-pulled? [pulled? #f])
  (and (real? active-geysers)
       (>= active-geysers 1) ; physics: >=1 active geyser required to pull from gas
       (let ([cur-m (flmax 0.0 (exact->inexact (safe-real minerals 0.0)))]
             [cur-g (flmax 0.0 (exact->inexact (safe-real gas 0.0)))])
         (or (and (fl> cur-g 700.0) (fl< cur-m 220.0)) ; governor-param: >700G & <220M deep gas glut pullback
             (and pulled? (fl> cur-g 500.0) (fl< cur-m 260.0)) ; governor-param: >500G & <260M Schmitt stay
             (and (>= active-geysers SC2-MIN-STARVED-PULL-ENTER-GEYSERS) ; pro-data: >=2 active geysers
                  (or (not (real? saving-gas))
                      (< saving-gas SC2-MIN-STARVED-TECH-PROTECT-GAS) ; physics: protect >=150G tech saves until gas banked
                      (fl>= cur-g (fl+ (exact->inexact saving-gas) 160.0))) ; physics: >= saving_gas + 160G surplus means mineral-bottlenecked
                  (if pulled?
                      (and (fl< cur-m (exact->inexact SC2-MIN-STARVED-PULL-STAY-MIN)) ; governor-param: stay pulled <185M
                           (fl>= cur-g (exact->inexact SC2-MIN-STARVED-PULL-STAY-GAS))) ; governor-param: stay pulled >=195G
                      (and (fl< cur-m (exact->inexact SC2-MIN-STARVED-PULL-ENTER-MIN)) ; pro-data: enter <115M
                           (fl>= cur-g (exact->inexact SC2-MIN-STARVED-PULL-ENTER-GAS)) ; pro-data: enter >=260G
                           (fl>= cur-g (fl* SC2-MIN-STARVED-PULL-ENTER-RATIO (flmax 1.0 cur-m)))))))))) ; pro-data: >=2.25x gas/min skew

(define (mineral-starved-gas-target-harvesters
         active-geysers
         normal-target
         minerals
         gas
         #:saving-gas-cost [saving-gas 0]
         #:currently-pulled? [pulled? #f])
  (define n-geysers (max 0 (safe-int active-geysers 0)))
  (define norm-tgt (max 0 (safe-int normal-target 0)))
  (define cur-m (flmax 0.0 (exact->inexact (safe-real minerals 0.0))))
  (define cur-g (flmax 0.0 (exact->inexact (safe-real gas 0.0))))
  (if (mineral-starved-gas-pull-active?
       n-geysers
       minerals
       gas
       #:saving-gas-cost saving-gas
       #:currently-pulled? pulled?)
      (if (or (and (fl> cur-g 700.0) (fl< cur-m 220.0)) ; governor-param: >700G & <220M deep gas glut pullback
              (and pulled? (fl> cur-g 500.0) (fl< cur-m 260.0))) ; governor-param: >500G & <260M Schmitt stay
          (min norm-tgt
               (cond
                 [(and (fl< cur-m 75.0) (fl>= cur-g 600.0)) 0] ; physics: severe mineral-starvation emergency (<75M & >=600G)
                 [(fl> cur-g 850.0) (min 1 n-geysers)] ; governor-param: >850G -> <=1 gas worker
                 [else (min 2 n-geysers)])) ; governor-param: >700G -> <=2 gas workers
          (min norm-tgt (max SC2-MIN-STARVED-MIN-GAS-WORKERS n-geysers))) ; physics: 1 worker/geyser, min 3 total
      norm-tgt))
