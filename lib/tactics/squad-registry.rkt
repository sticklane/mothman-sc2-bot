#lang racket/base

;; =============================================================================
;; `lib/tactics/squad-registry.rkt`
;; Single-Owner Squad Partition, Convoy Merge Law & 4-State Schmitt-Trigger FSM
;;
;; Enforces bijective unit-tag ownership across bounded canonical squads:
;;   - 'home-defense      (CG 2)
;;   - 'main-army         (CG 1)
;;   - 'reinforce-staging (CG 3)
;;   - 'harass-prong-a    (CG 4)
;;   - 'harass-prong-b    (CG 5)
;;   - 'detectors-support (tethered to 'main-army or 'home-defense)
;; =============================================================================

(require racket/flonum
         racket/list
         racket/math
         racket/set
         "../sc2-game-constants.rkt"
         "../perception/frame-perception.rkt"
         "../opponent-world-model.rkt"
         "tactics-types.rkt"
         "combat-sim.rkt"
         (only-in "concave-positioning.rkt"
                  compute-active-mining-spine-anchor))

(provide
 SQUAD-TENURE-MIN-FRAMES
 HOME-CLEAR-MERGE-FRAMES
 SQUAD-STAGE-DWELL-FRAMES
 SQUAD-COMMIT-DWELL-FRAMES
 SQUAD-RETREAT-DWELL-FRAMES
 OWN-TERRITORY-RADIUS-TILES
 CONVOY-LINK-DIST-TILES
 CONVOY-MIN-SUPPLY
 (struct-out squad-record)
 (struct-out squad-registry)
 (struct-out owm-tactical-context)
 make-squad-registry
 reset-squad-registry!
 extract-owm-tactical-context
 squad-registry-owner-of
 squad-registry-tags-for
 verify-squad-partition-disjoint!
 step-squad-registry!)

;; -----------------------------------------------------------------------------
;; 1. Constants (Physics & Governor Parameters)
;; -----------------------------------------------------------------------------

(define SQUAD-TENURE-MIN-FRAMES 68)        ; governor-param: 3.0s anti-thrash squad assignment lockout
(define HOME-CLEAR-MERGE-FRAMES 64)        ; governor-param: 2.86s clear dwell before merging HomeDefense
(define SQUAD-STAGE-DWELL-FRAMES 18)       ; governor-param: 0.80s minimum dwell in Stage before Commit
(define SQUAD-COMMIT-DWELL-FRAMES 45)      ; governor-param: 2.01s minimum dwell in Commit before Retreat
(define SQUAD-RETREAT-DWELL-FRAMES 56)     ; governor-param: 2.50s minimum dwell in Retreat before Regroup
(define OWN-TERRITORY-RADIUS-TILES 38.0)   ; physics: 38.0t own-base defense perimeter (non-retreat zone)
(define CONVOY-LINK-DIST-TILES 14.0)       ; physics: 14.0t proximity at which ReinforceStaging merges
(define CONVOY-INTERDICT-RADIUS 18.0)      ; physics: 18.0t corridor enemy interdiction scan radius
(define CONVOY-MIN-SUPPLY 6.0)             ; governor-param: minimum quantum supply for cross-map convoy
(define CONVOY-MAIN-FRAC 0.25)             ; governor-param: convoy supply fraction relative to MainArmy
(define CONVOY-CORRIDOR-RATIO 1.35)        ; governor-param: trade-ratio floor to march convoy past enemies
(define HARASS-MAX-SUPPLY-FRAC 0.20)       ; governor-param: max fraction of combat supply in HarassProngs
(define COHERE-BASE-RADIUS 4.5)            ; physics: base squad gathering radius in tiles
(define COHERE-PER-UNIT-SLOPE 0.16)        ; physics: gathering radius growth per squad member
(define COHERE-MIN-RADIUS 5.0)             ; physics: minimum p80 cohesion radius in tiles
(define COHERE-MAX-RADIUS 10.5)            ; physics: maximum p80 cohesion radius in tiles

(define SQUAD-EXCLUDED-SYMS
  (hasheq 'larva #t 'egg #t 'cocoon #t 'overlord-cocoon #t 'baneling-cocoon #t
          'ravager-cocoon #t 'lurker-egg #t 'brood-lord-cocoon #t
          'transport-overlord-cocoon #t 'overseer-cocoon #t
          'creep-tumor #t 'creep-tumor-burrowed #t 'creep-tumor-queen #t
          'oracle-stasis-trap #t 'stasis-ward #t 'adept-phase-shift #t
          'disruptor-phased #t 'force-field #t 'kd8-charge #t
          'parasitic-bomb-dummy #t 'interceptor #t 'broodling #t
          'locust #t 'locust-flying #t 'auto-turret #t 'point-defense-drone #t
          'changeling #t 'changeling-zealot #t 'changeling-marine #t
          'changeling-marine-shield #t 'changeling-zergling #t 'changeling-zergling-wings #t
          'mule #t))

(define DETECTOR-OR-SUPPORT-SYMS
  (hasheq 'observer #t 'observer-siege-mode #t
          'overseer #t 'overseer-siege-mode #t
          'overlord #t 'raven #t))

(define HARASS-CANDIDATE-SYMS
  (hasheq 'oracle #t 'banshee #t 'reaper #t 'mutalisk #t 'phoenix #t))

(define SLOW-NON-RETREATABLE-SYMS
  (hasheq 'siege-tank #t 'siege-tank-sieged #t 'immortal #t 'colossus #t
          'roach #t 'ravager #t 'thor #t 'thor-ap #t 'lurker #t 'lurker-burrowed #t
          'hydralisk #t 'high-templar #t 'sentry #t 'disruptor #t 'infestor #t 'brood-lord #t))

(define POWER-SPIKE-UPGRADE-SYMS
  (hasheq 'stimpack #t 'combat-shield #t 'combat-shields #t 'concussive-shells #t
          'blink #t 'blink-tech #t 'charge #t 'extended-thermal-lance #t 'psi-storm #t
          'resonating-glaives #t 'glial-reconstitution #t
          'grooved-spines #t 'muscular-augments #t 'centrifugal-hooks #t
          'terran-infantry-weapons-1 #t 'terran-infantry-weapons-2 #t 'terran-infantry-weapons-3 #t
          'protoss-ground-weapons-1 #t 'protoss-ground-weapons-2 #t 'protoss-ground-weapons-3 #t
          'zerg-missile-weapons-1 #t 'zerg-missile-weapons-2 #t 'zerg-melee-weapons-1 #t))

(define ENDGAME-NOISE-SYMS
  (hasheq 'creep-tumor #t 'creep-tumor-burrowed #t 'creep-tumor-queen #t
          'overlord #t 'overseer #t 'overseer-siege-mode #t
          'observer #t 'observer-siege-mode #t 'changeling #t
          'changeling-zealot #t 'changeling-marine #t 'changeling-marine-shield #t
          'changeling-zergling #t 'changeling-zergling-wings #t
          'larva #t 'egg #t))

;; -----------------------------------------------------------------------------
;; 2. Registry & Per-Squad Mutable State Structs (Instance-Scoped)
;; -----------------------------------------------------------------------------

(struct squad-record
  (id
   state
   state-entered-frame
   anchor-x
   anchor-y
   objective-x
   objective-y
   last-offscreen-frame
   last-offscreen-x
   last-offscreen-y
   last-micro-frame
   verdict)
  #:mutable
  #:transparent)

(struct squad-registry
  (tag-owner           ;; hasheqv: unit-tag -> squad-id
   tag-assigned-frame  ;; hasheqv: unit-tag -> frame
   tether-map          ;; hasheqv: unit-tag -> parent-squad-id
   squads              ;; hasheq: squad-id -> squad-record
   visited-sweep-pads  ;; hash: (cons qx qy) -> visited-frame
   last-home-threat-frame
   seen-upgrades       ;; mutable-seteq: previously observed ally upgrades
   prev-step-frame     ;; exact-integer: previous tactical step frame
   power-spike-until)  ;; exact-integer: frame until fresh upgrade timing push stays active
  #:mutable
  #:transparent)

(struct owm-tactical-context
  (confirmed-bases
   confirmed-geysers
   estimated-workers
   unaccounted-bank
   hidden-cloak-risk?
   imminent-supply
   believed-army-val
   siege-count
   requires-detection?
   requires-anti-air?
   enemy-upgrades
   urgent-scout-xy)
  #:transparent)

(define (make-fresh-squad-record id)
  (squad-record id 'regroup 0
                SC2-DEFAULT-NATURAL-X SC2-DEFAULT-NATURAL-Y
                SC2-DEFAULT-ENEMY-BASE-X SC2-DEFAULT-ENEMY-BASE-Y
                -9999 -999.0 -999.0 -9999 #f))

(define (make-squad-registry)
  (define sq-ht (make-hasheq))
  (for ([id (in-list CANONICAL-SQUAD-IDS)])
    (hash-set! sq-ht id (make-fresh-squad-record id)))
  (squad-registry (make-hasheqv) (make-hasheqv) (make-hasheqv) sq-ht (make-hash)
                  -9999 (mutable-seteq) 0 -9999))

(define (reset-squad-registry! reg)
  (hash-clear! (squad-registry-tag-owner reg))
  (hash-clear! (squad-registry-tag-assigned-frame reg))
  (hash-clear! (squad-registry-tether-map reg))
  (hash-clear! (squad-registry-visited-sweep-pads reg))
  (for ([id (in-list CANONICAL-SQUAD-IDS)])
    (hash-set! (squad-registry-squads reg) id (make-fresh-squad-record id)))
  (set-squad-registry-last-home-threat-frame! reg -9999)
  (set-clear! (squad-registry-seen-upgrades reg))
  (set-squad-registry-prev-step-frame! reg 0)
  (set-squad-registry-power-spike-until! reg -9999))

;; -----------------------------------------------------------------------------
;; 3. 7-Dimension OWM Tactical Context Extraction
;; -----------------------------------------------------------------------------

(define (to-fl v fallback)
  (cond
    [(flonum? v) (if (or (nan? v) (infinite? v)) fallback v)]
    [(real? v)
     (define f (exact->inexact v))
     (if (or (nan? f) (infinite? f)) fallback f)]
    [else fallback]))

(define (clamp-fl v lo hi)
  (flmax lo (flmin hi v)))

(define (dist2d x1 y1 x2 y2)
  (define dx (fl- x1 x2))
  (define dy (fl- y1 y2))
  (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))

(define (rec-x r [def 0.0])
  (cond
    [(fp-entry? r) (fp-entry-x r)]
    [(hash? r) (to-fl (hash-ref r 'x def) def)]
    [else def]))

(define (rec-y r [def 0.0])
  (cond
    [(fp-entry? r) (fp-entry-y r)]
    [(hash? r) (to-fl (hash-ref r 'y def) def)]
    [else def]))

(define (rec-sym r)
  (cond
    [(fp-entry? r) (fp-entry-sym r)]
    [(hash? r)
     (define raw (or (hash-ref r 'type #f) (hash-ref r 'unit-type 'unknown)))
     (if (symbol? raw) (sc2-canonical-unit-sym raw) 'unknown)]
    [else 'unknown]))

(define (rec-hash r)
  (if (fp-entry? r) (fp-entry-unit r) r))

(define (extract-owm-tactical-context owm [frame 0])
  (cond
    [(opponent-world-summary? owm)
     (define cb (opponent-world-summary-confirmed-bases owm))
     (define cg (opponent-world-summary-confirmed-geysers owm))
     (define ew (opponent-world-summary-estimated-workers owm))
     (define um (to-fl (opponent-world-summary-unaccounted-minerals owm) 0.0))
     (define ug (to-fl (opponent-world-summary-unaccounted-gas owm) 0.0))
     (define hrisk? (eq? (opponent-world-summary-hidden-gas-tech-risk? owm) #t))
     (define ims (to-fl (opponent-world-summary-imminent-reachable-supply owm) 0.0))
     (define bav (to-fl (opponent-world-summary-believed-total-army-value owm) 0.0))
     (define scnt (opponent-world-summary-enemy-siege-or-turtle-count owm))
     (define rdet? (eq? (opponent-world-summary-requires-detection? owm) #t))
     (define raa? (eq? (opponent-world-summary-requires-anti-air? owm) #t))
     (define pad (opponent-world-summary-urgent-scout-pad owm))
     (owm-tactical-context cb cg ew (fl+ um (fl* 1.5 ug)) hrisk? ims bav scnt rdet? raa? '() pad)]
    [(opponent-world-model? owm)
     (define sum (opponent-world-model-last-summary owm))
     (define upg-set (opponent-world-model-observed-upgrades-set owm))
     (define upgs (if (set-mutable? upg-set) (for/list ([u (in-set upg-set)]) u) '()))
     (cond
       [(opponent-world-summary? sum)
        (define base-ctx (extract-owm-tactical-context sum frame))
        (struct-copy owm-tactical-context base-ctx [enemy-upgrades upgs])]
       [else
        (define cb (owm-estimated-enemy-bases owm))
        (define cg (owm-estimated-enemy-gases owm))
        (define mrate (to-fl (owm-estimated-min-rate owm) 0.0))
        (define hprod (owm-home-prod-count owm))
        (define rdet? (owm-enemy-1base-double-gas? owm))
        (void mrate hprod)
        (owm-tactical-context cb cg 16 0.0 rdet? 0.0 0.0 0 rdet? #f upgs (owm-next-stale-ring-pad owm frame))])]
    [else
     (owm-tactical-context 1 0 12 0.0 #f 0.0 0.0 0 #f #f '() #f)]))

;; -----------------------------------------------------------------------------
;; 4. Bijective Unit-Tag Partition & Reassignment
;; -----------------------------------------------------------------------------

(define (squad-registry-owner-of reg tag)
  (hash-ref (squad-registry-tag-owner reg) tag #f))

(define (squad-registry-tags-for reg squad-id)
  (sort
   (for/list ([(t sid) (in-hash (squad-registry-tag-owner reg))]
              #:when (eq? sid squad-id))
     t)
   <))

(define (assign-tag! reg tag squad-id frame [tether-id #f])
  (define owner-ht (squad-registry-tag-owner reg))
  (define prev (hash-ref owner-ht tag #f))
  (unless (eq? prev squad-id)
    (hash-set! owner-ht tag squad-id)
    (hash-set! (squad-registry-tag-assigned-frame reg) tag frame))
  (if tether-id
      (hash-set! (squad-registry-tether-map reg) tag tether-id)
      (hash-remove! (squad-registry-tether-map reg) tag)))

(define (tenure-unlocked? reg tag frame)
  (define af (hash-ref (squad-registry-tag-assigned-frame reg) tag -9999))
  (>= (- frame af) SQUAD-TENURE-MIN-FRAMES))

(define (unit-has-cargo? u-hash)
  (and (hash? u-hash)
       (or (> (to-fl (hash-ref u-hash 'cargo-space-taken 0) 0.0) 0.0)
           (let ([ps (hash-ref u-hash 'passengers #f)])
             (and (pair? ps) #t)))))

(define (extract-cycling-raid-tags raid)
  (cond
    [(not raid) '()]
    [(hash? raid)
     (define ts (hash-ref raid 'unit-tags (hash-ref raid 'tags '())))
     (if (list? ts) (filter exact-positive-integer? ts) '())]
    [(list? raid) (filter exact-positive-integer? raid)]
    [else '()]))

(define (collect-eligible-ally-entries fp leased-worker-set home-breach?)
  (define seen (make-hasheqv))
  (define out '())
  (define ths (frame-perception-ally-ths fp))
  (define all-grid (frame-perception-ally-all-grid fp))
  (define all-vec (spatial-grid-entries all-grid))
  (for ([i (in-range (spatial-grid-count all-grid))])
    (define ee (vector-ref all-vec i))
    (define tag (fp-entry-tag ee))
    (when (and (> tag 0) (not (fp-entry-bldg? ee)) (not (hash-has-key? seen tag)))
      (define sym (fp-entry-sym ee))
      (define u (fp-entry-unit ee))
      (define is-worker? (memq sym '(scv probe drone drone-burrowed)))
      (define hallu?
        (and (hash? u) (eq? (hash-ref u 'hallucination? (hash-ref u 'is-hallucination #f)) #t)))
      (unless (or (hash-ref SQUAD-EXCLUDED-SYMS sym #f)
                  hallu?
                  (and is-worker? (not (hash-has-key? leased-worker-set tag))))
        (define skip-inject-queen?
          (and (not home-breach?)
               (eq? sym 'queen)
               (for/or ([th (in-list ths)])
                 (fl<= (dist2d (fp-entry-x ee) (fp-entry-y ee) (rec-x th) (rec-y th))
                       10.0)))) ; physics: 10.0t Queen inject tether radius around Hatchery
        (unless skip-inject-queen?
          (hash-set! seen tag #t)
          (set! out (cons ee out))))))
  (reverse out))

;; -----------------------------------------------------------------------------
;; 5. Spatial Metrics, Anchors & Schmitt-Trigger Transitions
;; -----------------------------------------------------------------------------

(define (entries-centroid-and-supply entries fallback-x fallback-y)
  (cond
    [(null? entries) (values fallback-x fallback-y 0.0 0.0)]
    [else
     (define n (exact->inexact (length entries)))
     (define-values (sx sy sup)
       (for/fold ([sx 0.0] [sy 0.0] [sup 0.0]) ([ee (in-list entries)])
         (values (fl+ sx (fp-entry-x ee))
                 (fl+ sy (fp-entry-y ee))
                 (fl+ sup (flmax 0.5 (fp-entry-sup ee))))))
     (define cx (fl/ sx n))
     (define cy (fl/ sy n))
     (define dists
       (sort (for/list ([ee (in-list entries)])
               (dist2d (fp-entry-x ee) (fp-entry-y ee) cx cy))
             fl<))
     (define idx80 (min (sub1 (length dists))
                        (exact-floor (* 0.80 (exact->inexact (length dists)))))) ; physics: p80 cohesion quantile
     (values cx cy sup (list-ref dists idx80))]))

(define (point-territory-voronoi-margin x y base-pts enemy-x enemy-y)
  (define d-ours
    (if (null? base-pts)
        (dist2d x y SC2-DEFAULT-HOME-BASE-X SC2-DEFAULT-HOME-BASE-Y)
        (for/fold ([md 9999.0]) ([pt (in-list base-pts)])
          (flmin md (dist2d x y (car pt) (cdr pt))))))
  (define d-enemy (dist2d x y enemy-x enemy-y))
  (values (fl- d-enemy d-ours) d-ours))

(define (point-in-own-territory? x y base-pts [enemy-x SC2-DEFAULT-ENEMY-BASE-X] [enemy-y SC2-DEFAULT-ENEMY-BASE-Y])
  (or (for/or ([pt (in-list base-pts)])
        (fl<= (dist2d x y (car pt) (cdr pt)) OWN-TERRITORY-RADIUS-TILES))
      (let-values ([(margin d-ours) (point-territory-voronoi-margin x y base-pts enemy-x enemy-y)])
        (and (fl<= d-ours 48.0) (fl> margin 40.0))))) ; physics: <=48t Voronoi pocket with >40t base-distance advantage

(define (resolve-base-anchors fp intent)
  (define intent-pts (macro-tactical-intent-defend-bases-xy intent))
  (define fp-pts
    (for/list ([th (in-list (frame-perception-ally-ths fp))])
      (cons (rec-x th) (rec-y th))))
  (define pts (if (pair? fp-pts) fp-pts intent-pts))
  pts)

(define (compute-safe-staging-anchor fp base-pts enemy-x enemy-y)
  (define th-hashes
    (for/list ([th (in-list (frame-perception-ally-completed-ths fp))])
      (rec-hash th)))
  (define default-fb
    (cond
      [(null? base-pts) (cons SC2-DEFAULT-NATURAL-X SC2-DEFAULT-NATURAL-Y)]
      [(= (length base-pts) 1)
       (define bx (caar base-pts))
       (define by (cdar base-pts))
       (define dx (fl- enemy-x bx))
       (define dy (fl- enemy-y by))
       (define d (flmax 1.0 (flsqrt (fl+ (fl* dx dx) (fl* dy dy)))))
       (cons (fl+ bx (fl* 7.0 (fl/ dx d))) (fl+ by (fl* 7.0 (fl/ dy d))))] ; physics: 7.0t forward natural pocket
      [else
       ;; Pick owned base closest to enemy as forward defensive pocket
       (for/fold ([best (car base-pts)] [bd 9999.0] #:result best) ([pt (in-list base-pts)])
         (define d (dist2d (car pt) (cdr pt) enemy-x enemy-y))
         (if (fl< d bd) (values pt d) (values best bd)))]))
  (or (compute-active-mining-spine-anchor th-hashes enemy-x enemy-y #:fallback-pt default-fb)
      default-fb))

(define SWEEP-VISIT-TTL-FRAMES 2800) ; physics: 125.0s visited expansion sweep memory TTL across 4+ timeout cycles
(define SWEEP-WAYPOINT-TIMEOUT-FRAMES 672) ; physics: 30.0s (672f) stuck sweep waypoint timeout before marking visited
(define SWEEP-CLEAR-RADIUS-TILES 9.0) ; physics: 9.0t ground-unit sight clearance radius

(define (pad-bucket-key x y)
  (cons (exact-round (fl/ x 6.0)) (exact-round (fl/ y 6.0)))) ; physics: 6.0t spatial hash bucket for expansion pads

(define REAL-ENEMY-BLDG-EXTRA-SYMS
  (hasheq 'supply-depot #t 'supply-depot-lowered #t
          'barracks #t 'barracks-flying #t
          'factory #t 'factory-flying #t
          'starport #t 'starport-flying #t
          'command-center-flying #t 'orbital-command-flying #t
          'spine-crawler-uprooted #t 'spore-crawler-uprooted #t
          'pylon #t 'pylon-overcharged #t))

(define (entry-is-real-enemy-bldg? ee)
  (define sym (fp-entry-sym ee))
  (and (not (hash-ref ENDGAME-NOISE-SYMS sym #f))
       (or (fp-entry-bldg? ee)
           (hash-ref REAL-ENEMY-BLDG-EXTRA-SYMS sym #f))))

(define (enemy-grid-has-real-buildings? fp)
  (define g (frame-perception-enemy-all-grid fp))
  (define vec (spatial-grid-entries g))
  (for/or ([i (in-range (spatial-grid-count g))])
    (entry-is-real-enemy-bldg? (vector-ref vec i))))

(define (enemy-grid-has-real-combat-or-buildings? fp)
  (define g (frame-perception-enemy-all-grid fp))
  (define vec (spatial-grid-entries g))
  (for/or ([i (in-range (spatial-grid-count g))])
    (define ee (vector-ref vec i))
    (define sym (fp-entry-sym ee))
    (and (not (hash-ref ENDGAME-NOISE-SYMS sym #f))
         (or (entry-is-real-enemy-bldg? ee)
             (not (memq sym '(scv probe drone drone-burrowed)))))))

(define (enemy-grid-has-real-targets? fp)
  (define g (frame-perception-enemy-all-grid fp))
  (define vec (spatial-grid-entries g))
  (for/or ([i (in-range (spatial-grid-count g))])
    (define ee (vector-ref vec i))
    (not (hash-ref ENDGAME-NOISE-SYMS (fp-entry-sym ee) #f))))

(define (nearest-real-enemy-entry fp cx cy radius #:building-hunt-only? [bldg-hunt? #f])
  (define cands (fp-grid-query-radius (frame-perception-enemy-all-grid fp) cx cy radius))
  (for/fold ([best #f] [bd 1e9] #:result best) ([ee (in-list cands)])
    (define sym (fp-entry-sym ee))
    (cond
      [(hash-ref ENDGAME-NOISE-SYMS sym #f) (values best bd)]
      [(and bldg-hunt?
            (not (entry-is-real-enemy-bldg? ee))
            (memq sym '(scv probe drone drone-burrowed)))
       (values best bd)]
      [else
       (define d (dist2d cx cy (fp-entry-x ee) (fp-entry-y ee)))
       (if (fl< d bd) (values ee d) (values best bd))])))

(define (find-nearest-real-enemy-target-xy fp ref-x ref-y #:ally-has-aa? [ally-has-aa? #t])
  (define g (frame-perception-enemy-all-grid fp))
  (define vec (spatial-grid-entries g))
  (define cnt (spatial-grid-count g))
  (define (best-matching pred)
    (for/fold ([best-pt #f] [bd 1e9] #:result best-pt) ([i (in-range cnt)])
      (define ee (vector-ref vec i))
      (define sym (fp-entry-sym ee))
      (if (and (not (hash-ref ENDGAME-NOISE-SYMS sym #f))
               (or ally-has-aa? (not (fp-entry-air? ee)))
               (pred ee sym))
          (let ([d (dist2d ref-x ref-y (fp-entry-x ee) (fp-entry-y ee))])
            (if (fl< d bd)
                (values (cons (fp-entry-x ee) (fp-entry-y ee)) d)
                (values best-pt bd)))
          (values best-pt bd))))
  (or (best-matching (lambda (ee sym)
                       (or (entry-is-real-enemy-bldg? ee)
                           (not (memq sym '(scv probe drone drone-burrowed))))))
      (best-matching (lambda (_ee _sym) #t))
      (and (not ally-has-aa?)
           (find-nearest-real-enemy-target-xy fp ref-x ref-y #:ally-has-aa? #t))))

(define (dedup-sweep-pts pts)
  (for/fold ([acc '()] #:result (reverse acc)) ([pt (in-list pts)])
    (if (and (pair? pt) (real? (car pt)) (real? (cdr pt)))
        (let ([px (to-fl (car pt) SC2-DEFAULT-ENEMY-BASE-X)]
              [py (to-fl (cdr pt) SC2-DEFAULT-ENEMY-BASE-Y)])
          (if (for/or ([q (in-list acc)])
                (fl<= (dist2d px py (car q) (cdr q)) 4.0)) ; physics: 4.0t sweep candidate dedup radius
              acc
              (cons (cons px py) acc)))
        acc)))

(define (mark-currently-visible-pads-cleared! reg fp candidate-pts frame)
  (define v-ht (squad-registry-visited-sweep-pads reg))
  (define ally-g (frame-perception-ally-all-grid fp))
  (define ally-v (spatial-grid-entries ally-g))
  (define ally-n (spatial-grid-count ally-g))
  (define enemy-g (frame-perception-enemy-all-grid fp))
  (for ([pt (in-list candidate-pts)]
        #:when (and (pair? pt) (real? (car pt)) (real? (cdr pt))))
    (define px (to-fl (car pt) SC2-DEFAULT-ENEMY-BASE-X))
    (define py (to-fl (cdr pt) SC2-DEFAULT-ENEMY-BASE-Y))
    (define bk (pad-bucket-key px py))
    (define has-vis-bldg-here?
      (fp-grid-ormap-within enemy-g px py 10.0 ; physics: 10.0t base structure presence radius
                            (lambda (ee _d2) (entry-is-real-enemy-bldg? ee))))
    (cond
      [has-vis-bldg-here?
       (hash-remove! v-ht (cons 'cleared bk))]
      [else
       (define seen-by-ally?
         (for/or ([ae-i (in-range ally-n)])
           (define ae (vector-ref ally-v ae-i))
           (fl<= (dist2d (fp-entry-x ae) (fp-entry-y ae) px py)
                 SWEEP-CLEAR-RADIUS-TILES)))
       (when seen-by-ally?
         (hash-set! v-ht bk frame)
         (hash-set! v-ht (cons 'cleared bk) frame))])))

(define (update-and-select-endgame-sweep-pad! reg fp owm owm-ctx base-pts ref-x ref-y explicit-pt frame)
  (define v-ht (squad-registry-visited-sweep-pads reg))
  (define main-sq-rec (hash-ref (squad-registry-squads reg) 'main-army #f))
  (define main-actively-sweeping?
    (and main-sq-rec (eq? (squad-record-state main-sq-rec) 'commit)))
  ;; Prune expired spatial bucket marks while keeping active-waypoint timeout & permanent 'cleared keys
  (for ([k (in-list (hash-keys v-ht))])
    (when (and (pair? k) (exact-integer? (car k))
               (> (- frame (hash-ref v-ht k -9999)) SWEEP-VISIT-TTL-FRAMES))
      (hash-remove! v-ht k)))
  ;; Rotate timed-out active sweep target (>672f = 30s without arrival) ONLY when MainArmy is actively committing
  (define prev-target (hash-ref v-ht 'active-sweep-pt #f))
  (define prev-since  (hash-ref v-ht 'active-sweep-since -9999))
  (cond
    [(not main-actively-sweeping?)
     (when (pair? prev-target)
       (hash-set! v-ht 'active-sweep-since frame))]
    [(and (pair? prev-target)
          (> (- frame prev-since) SWEEP-WAYPOINT-TIMEOUT-FRAMES))
     (hash-set! v-ht (pad-bucket-key (car prev-target) (cdr prev-target)) frame)
     (hash-remove! v-ht 'active-sweep-pt)]
    [else (void)])

  (define ally-g (frame-perception-ally-all-grid fp))
  (define ally-v (spatial-grid-entries ally-g))
  (define (ally-clears-pad? px py)
    (for/or ([ae-i (in-range (spatial-grid-count ally-g))])
      (define ae (vector-ref ally-v ae-i))
      (fl<= (dist2d (fp-entry-x ae) (fp-entry-y ae) px py)
            SWEEP-CLEAR-RADIUS-TILES)))

  ;; Build candidate tiers: (1) explicit objective, (2) confirmed OWM enemy bases, (3) other OWM pads + urgent scout, (4) fallback grid
  (define explicit-cands
    (if (and (pair? explicit-pt) (real? (car explicit-pt)) (real? (cdr explicit-pt)))
        (dedup-sweep-pts (list explicit-pt))
        '()))
  (define owm-pads
    (if (opponent-world-model? owm) (opponent-world-model-pads owm) '()))
  (define confirmed-owm-cands
    (dedup-sweep-pts
     (append
      (for/list ([p (in-list owm-pads)]
                 #:when (eq? (pad-belief-entry-state p) 'confirmed-base))
        (cons (pad-belief-entry-x p) (pad-belief-entry-y p)))
      (if (opponent-world-model? owm) (owm-confirmed-enemy-base-pts owm) '()))))
  (define other-owm-cands
    (dedup-sweep-pts
     (append
      (for/list ([p (in-list owm-pads)]
                 #:when (not (eq? (pad-belief-entry-state p) 'confirmed-base)))
        (cons (pad-belief-entry-x p) (pad-belief-entry-y p)))
      (let ([up (owm-tactical-context-urgent-scout-xy owm-ctx)])
        (if (and (pair? up) (real? (car up)) (real? (cdr up)))
            (list up)
            '())))))
  ;; Derive dynamic safe interior map bounds from observed pads, bases & units (never exceeds actual map width/height)
  (define enemy-g (frame-perception-enemy-all-grid fp))
  (define enemy-v (spatial-grid-entries enemy-g))
  (define-values (max-obs-x max-obs-y)
    (let* ([mx0 0.0]
           [my0 0.0]
           [upd (lambda (px py mx my)
                  (values (if (and (real? px) (fl> (to-fl px 0.0) mx)) (to-fl px 0.0) mx)
                          (if (and (real? py) (fl> (to-fl py 0.0) my)) (to-fl py 0.0) my)))])
      (define-values (mx1 my1)
        (for/fold ([mx mx0] [my my0]) ([bp (in-list (append base-pts explicit-cands confirmed-owm-cands other-owm-cands))])
          (upd (car bp) (cdr bp) mx my)))
      (define-values (mx2 my2)
        (for/fold ([mx mx1] [my my1]) ([i (in-range (spatial-grid-count ally-g))])
          (define ae (vector-ref ally-v i))
          (upd (fp-entry-x ae) (fp-entry-y ae) mx my)))
      (for/fold ([mx mx2] [my my2]) ([i (in-range (spatial-grid-count enemy-g))])
        (define ee (vector-ref enemy-v i))
        (upd (fp-entry-x ee) (fp-entry-y ee) mx my))))
  (define safe-min-c 28.0) ; physics: 28.0t safe interior playable floor
  (define safe-cap-x (flmax 124.0 (flmin 220.0 max-obs-x))) ; physics: dynamic safe interior X cap
  (define safe-cap-y (flmax 124.0 (flmin 220.0 max-obs-y))) ; physics: dynamic safe interior Y cap
  (define span-x (flmax 128.0 (flmin 220.0 (fl+ max-obs-x 4.0)))) ; physics: inferred playable X span without overshooting 144/152-wide maps
  (define span-y (flmax 128.0 (flmin 220.0 (fl+ max-obs-y 4.0)))) ; physics: inferred playable Y span without overshooting map height
  (define fallback-grid-cands
    ;; Symmetric 9-point interior sweep grid (0.22, 0.50, 0.78 along X and Y, including SW corner!)
    (for*/list ([fx (in-list '(0.22 0.50 0.78))] ; physics: symmetric 22%/50%/78% interior X sweep quantiles
                [fy (in-list '(0.22 0.50 0.78))]) ; physics: symmetric 22%/50%/78% interior Y sweep quantiles
      (cons (clamp-fl (fl* fx span-x) safe-min-c safe-cap-x)
            (clamp-fl (fl* fy span-y) safe-min-c safe-cap-y))))
  (define all-cands
    (dedup-sweep-pts (append explicit-cands confirmed-owm-cands other-owm-cands fallback-grid-cands)))

  (define (mark-own-and-cleared-pads!)
    ;; Mark own bases as visited so sweep never targets our own bases
    (for ([bp (in-list base-pts)])
      (hash-set! v-ht (pad-bucket-key (car bp) (cdr bp)) frame))
    ;; Mark candidate pads only when a friendly unit actually enters <=9.0t sight clearance radius
    (for ([pt (in-list all-cands)])
      (when (ally-clears-pad? (car pt) (cdr pt))
        (define bk (pad-bucket-key (car pt) (cdr pt)))
        (hash-set! v-ht bk frame)
        (hash-set! v-ht (cons 'cleared bk) frame))))

  (mark-own-and-cleared-pads!)

  (define (unvisited-in pts)
    (filter (lambda (pt)
              (and (not (hash-has-key? v-ht (pad-bucket-key (car pt) (cdr pt))))
                   (not (ally-clears-pad? (car pt) (cdr pt)))))
            pts))

  (define (select-from-tiers)
    (define u-exp  (unvisited-in explicit-cands))
    (define u-conf (unvisited-in confirmed-owm-cands))
    (define u-oth  (unvisited-in other-owm-cands))
    (define u-fb   (unvisited-in fallback-grid-cands))
    (cond
      [(pair? u-exp)  (car u-exp)]
      [(pair? u-conf) (argmin (lambda (pt) (dist2d ref-x ref-y (car pt) (cdr pt))) u-conf)]
      [(pair? u-oth)  (argmin (lambda (pt) (dist2d ref-x ref-y (car pt) (cdr pt))) u-oth)]
      [(pair? u-fb)   (argmin (lambda (pt) (dist2d ref-x ref-y (car pt) (cdr pt))) u-fb)]
      [else #f]))

  (define chosen
    (or (select-from-tiers)
        (begin
          ;; Full sweep ring exhausted while match is still live: reset visited spatial buckets and re-select
          (for ([k (in-list (hash-keys v-ht))])
            (when (and (pair? k) (exact-integer? (car k)))
              (hash-remove! v-ht k)))
          (mark-own-and-cleared-pads!)
          (or (select-from-tiers)
              (if (pair? explicit-cands)
                  (car explicit-cands)
                  (if (pair? all-cands)
                      (argmax (lambda (pt) (dist2d ref-x ref-y (car pt) (cdr pt))) all-cands)
                      (cons SC2-DEFAULT-ENEMY-BASE-X SC2-DEFAULT-ENEMY-BASE-Y)))))))

  (when (or (not (pair? prev-target))
            (fl> (dist2d (car chosen) (cdr chosen) (car prev-target) (cdr prev-target)) 4.0)) ; physics: 4.0t new waypoint reset
    (hash-set! v-ht 'active-sweep-pt chosen)
    (hash-set! v-ht 'active-sweep-since frame))
  chosen)

(define (fp-all-enemy-townhall-entries fp)
  (define g (frame-perception-enemy-all-grid fp))
  (define vec (spatial-grid-entries g))
  (for/fold ([acc '()]) ([i (in-range (spatial-grid-count g))])
    (define ee (vector-ref vec i))
    (if (memq (fp-entry-sym ee)
              '(nexus command-center command-center-flying
                orbital-command orbital-command-flying planetary-fortress
                hatchery lair hive))
        (cons ee acc)
        acc)))

(define (resolve-primary-objective reg fp intent owm owm-ctx base-pts stage-pt army-ref-x army-ref-y frame)
  (define explicit (macro-tactical-intent-primary-objective-xy intent))
  (define ally-g (frame-perception-ally-all-grid fp))
  (define ally-v (spatial-grid-entries ally-g))
  (define ally-has-aa?
    (for/or ([i (in-range (spatial-grid-count ally-g))])
      (fp-entry-anti-air? (vector-ref ally-v i))))
  (define dominating-bldg-hunt?
    (and (not (enemy-grid-has-real-combat-or-buildings? fp))
         (fl>= (fp-ally-army-supply fp) 24.0))) ; pro-data: >=24 supply with 0 enemy buildings/combat hunts hidden bases
  (define has-real-enemies?
    (or (enemy-grid-has-real-combat-or-buildings? fp)
        (and (not dominating-bldg-hunt?)
             (enemy-grid-has-real-targets? fp))))
  (define in-prog-eths
    (if has-real-enemies?
        (filter (lambda (ee)
                  (fl< (to-fl (hash-ref (fp-entry-unit ee) 'build-progress 1.0) 1.0) 1.0)) ; physics: <1.0 unfinished expansion
                (fp-all-enemy-townhall-entries fp))
        '()))
  (cond
    [(not has-real-enemies?)
     ;; Zero real enemy buildings or combat units visible (only fog, lone worker, or noise tumors/overlords):
     ;; sweep explicit objective + OWM expansion pads + corner pads directly!
     (update-and-select-endgame-sweep-pad! reg fp owm owm-ctx base-pts army-ref-x army-ref-y explicit frame)]
    [(pair? in-prog-eths)
     ;; Prioritize punishing an exposed in-progress enemy TownHall closest to our army
     (define eth
       (argmin (lambda (ee) (dist2d army-ref-x army-ref-y (fp-entry-x ee) (fp-entry-y ee)))
               in-prog-eths))
     (cons (fp-entry-x eth) (fp-entry-y eth))]
    [(frame-perception-softest-enemy-base-hint fp)
     => (lambda (pt)
          (if (and (pair? pt) (real? (car pt)) (real? (cdr pt)))
              (cons (to-fl (car pt) SC2-DEFAULT-ENEMY-BASE-X)
                    (to-fl (cdr pt) SC2-DEFAULT-ENEMY-BASE-Y))
              (cons SC2-DEFAULT-ENEMY-BASE-X SC2-DEFAULT-ENEMY-BASE-Y)))]
    [(pair? (frame-perception-enemy-ths fp))
     ;; Target the enemy TownHall closest to our army (naturally prioritizes exposed 3rd/natural bases)
     (define eth
       (argmin (lambda (b)
                 (dist2d army-ref-x army-ref-y
                         (rec-x b SC2-DEFAULT-ENEMY-BASE-X)
                         (rec-y b SC2-DEFAULT-ENEMY-BASE-Y)))
               (frame-perception-enemy-ths fp)))
     (cons (rec-x eth SC2-DEFAULT-ENEMY-BASE-X) (rec-y eth SC2-DEFAULT-ENEMY-BASE-Y))]
    [(find-nearest-real-enemy-target-xy fp army-ref-x army-ref-y #:ally-has-aa? ally-has-aa?)
     => (lambda (pt) pt)]
    [(and (pair? explicit) (real? (car explicit)) (real? (cdr explicit)))
     (cons (to-fl (car explicit) SC2-DEFAULT-ENEMY-BASE-X)
           (to-fl (cdr explicit) SC2-DEFAULT-ENEMY-BASE-Y))]
    [(fp-best-enemy-cluster fp (car stage-pt) (cdr stage-pt) 256.0 8.0) ; physics: full-map 256t scan with 8t AoE cluster kernel
     => (lambda (cv)
          (cons (to-fl (vector-ref cv 0) SC2-DEFAULT-ENEMY-BASE-X)
                (to-fl (vector-ref cv 1) SC2-DEFAULT-ENEMY-BASE-Y)))]
    [(owm-tactical-context-urgent-scout-xy owm-ctx)
     => (lambda (pt) (cons (to-fl (car pt) SC2-DEFAULT-ENEMY-BASE-X)
                           (to-fl (cdr pt) SC2-DEFAULT-ENEMY-BASE-Y)))]
    [else
     (void stage-pt)
     (cons SC2-DEFAULT-ENEMY-BASE-X SC2-DEFAULT-ENEMY-BASE-Y)]))

(define (verify-squad-partition-disjoint! reg squad-views)
  (define seen (make-hasheqv))
  (for ([sv (in-list squad-views)])
    (define sid (squad-view-id sv))
    (for ([t (in-list (squad-view-unit-tags sv))])
      (when (hash-has-key? seen t)
        (error 'verify-squad-partition-disjoint!
               "unit tag ~a appears in both ~a and ~a"
               t (hash-ref seen t) sid))
      (define reg-sid (squad-registry-owner-of reg t))
      (unless (eq? reg-sid sid)
        (error 'verify-squad-partition-disjoint!
               "unit tag ~a owned by ~a in registry but listed in ~a"
               t reg-sid sid))
      (hash-set! seen t sid)))
  #t)

;; -----------------------------------------------------------------------------
;; 6. Main Per-Step Squad Registry Reconciliation & State Transition
;; -----------------------------------------------------------------------------

(define (step-squad-registry! reg fp owm intent
                              #:ally-upgrades [ally-upgrades '()]
                              #:chokes [chokes '()])
  (define frame (frame-perception-frame fp))
  (define owm-ctx (extract-owm-tactical-context owm frame))
  (define enemy-upgs (owm-tactical-context-enemy-upgrades owm-ctx))
  (define base-pts (resolve-base-anchors fp intent))
  (define skirmish-mode? (and (null? base-pts) (not (fp-has-home-economy-base? fp))))

  (define raw-home-enemies (frame-perception-enemies-within-38-of-th fp))
  ;; Include cliff-jumping Reapers/Adepts or raiders within 26.0t of any defended base/mineral-line anchor
  (define extra-base-raiders
    (if (null? base-pts)
        '()
        (let ([seen-he (make-hasheqv)]
              [eg (frame-perception-enemy-all-grid fp)])
          (for ([he (in-list raw-home-enemies)])
            (define ht (if (fp-entry? he) (fp-entry-tag he) (if (hash? he) (hash-ref he 'id 0) 0)))
            (when (exact-positive-integer? ht) (hash-set! seen-he ht #t)))
          (for*/fold ([acc '()])
                     ([bp (in-list base-pts)]
                      [ee (in-list (fp-grid-query-radius eg (car bp) (cdr bp) 26.0))]) ; physics: 26.0t owned-base + mineral-line intercept radius
            (define et (fp-entry-tag ee))
            (define es (fp-entry-sym ee))
            (if (or (hash-has-key? seen-he et)
                    (hash-ref ENDGAME-NOISE-SYMS es #f))
                acc
                (begin
                  (when (> et 0) (hash-set! seen-he et #t))
                  (cons ee acc)))))))
  (define (min-dist-to-own-bases x y)
    (if (null? base-pts)
        (dist2d x y SC2-DEFAULT-HOME-BASE-X SC2-DEFAULT-HOME-BASE-Y)
        (for/fold ([md 9999.0]) ([bp (in-list base-pts)])
          (flmin md (dist2d x y (car bp) (cdr bp))))))
  (define (home-threat-sort-key he)
    (define s (rec-sym he))
    (define d (min-dist-to-own-bases (rec-x he SC2-DEFAULT-HOME-BASE-X)
                                     (rec-y he SC2-DEFAULT-HOME-BASE-Y)))
    (cond
      [(and (memq s '(reaper adept banshee oracle dark-templar mutalisk hellion))
            (fl<= d 26.0)) ; physics: 26.0t cliff-jumping Reaper/Adept mineral-line priority
       (fl- d 200.0)] ; governor-param: top intercept priority for cliff/mineral-line raiders
      [(not (or (hash-ref ENDGAME-NOISE-SYMS s #f)
                (memq s '(scv probe drone drone-burrowed))))
       (fl- d 100.0)] ; governor-param: real combat invaders ahead of scouting workers
      [else d]))
  (define home-enemies
    (sort (append raw-home-enemies (reverse extra-base-raiders))
          fl<
          #:key home-threat-sort-key))
  (define home-raider-within-26?
    (or (fp-enemy-near-th-26? fp)
        (for/or ([he (in-list home-enemies)])
          (define s (rec-sym he))
          (and (not (hash-ref ENDGAME-NOISE-SYMS s #f))
               (not (memq s '(scv probe drone drone-burrowed)))
               (fl<= (min-dist-to-own-bases (rec-x he SC2-DEFAULT-HOME-BASE-X)
                                            (rec-y he SC2-DEFAULT-HOME-BASE-Y))
                     26.0))))) ; physics: 26.0t owned-base + mineral-line intercept perimeter
  (define home-breach?
    (or (fp-enemy-near-th-38? fp)
        home-raider-within-26?
        (pair? home-enemies)
        (let ([ts (fp-threat-summary fp)])
          (and (threat-summary? ts) (threat-summary-ally-bldg-under-attack? ts)))))
  (when home-breach?
    (set-squad-registry-last-home-threat-frame! reg frame))
  (define home-recently-threatened?
    (<= (- frame (squad-registry-last-home-threat-frame reg)) HOME-CLEAR-MERGE-FRAMES))

  (define leased-set (make-hasheqv))
  (for ([wt (in-list (macro-tactical-intent-leased-worker-tags intent))])
    (when (exact-positive-integer? wt)
      (hash-set! leased-set wt #t)))

  (define raid-set (make-hasheqv))
  (for ([rt (in-list (extract-cycling-raid-tags (macro-tactical-intent-cycling-raid intent)))])
    (hash-set! raid-set rt #t))

  (define eligible-entries (collect-eligible-ally-entries fp leased-set home-breach?))
  (define alive-map (make-hasheqv))
  (for ([ee (in-list eligible-entries)])
    (hash-set! alive-map (fp-entry-tag ee) ee))

  ;; 1. Prune dead or released tags
  (for ([t (in-list (hash-keys (squad-registry-tag-owner reg)))])
    (unless (hash-has-key? alive-map t)
      (hash-remove! (squad-registry-tag-owner reg) t)
      (hash-remove! (squad-registry-tag-assigned-frame reg) t)
      (hash-remove! (squad-registry-tether-map reg) t)))

  ;; 2. Track fresh upgrade power-spike windows (30s = 672f timing push when major combat tech finishes)
  (define seen-upgs (squad-registry-seen-upgrades reg))
  (define prev-f (squad-registry-prev-step-frame reg))
  (for ([u (in-list ally-upgrades)] #:when (symbol? u))
    (unless (set-member? seen-upgs u)
      (set-add! seen-upgs u)
      (when (and (> prev-f 0) (> frame 100) (hash-ref POWER-SPIKE-UPGRADE-SYMS u #f))
        (set-squad-registry-power-spike-until! reg (+ frame 672))))) ; pro-data: 30.0s (672f) upgrade timing push window
  (set-squad-registry-prev-step-frame! reg frame)
  (define active-power-spike? (<= frame (squad-registry-power-spike-until reg)))

  ;; 2b. Assign new or role-constrained units
  (define total-combat-sup (flmax 1.0 (fp-ally-army-supply fp)))
  (define has-non-harass-core?
    (for/or ([ee (in-list eligible-entries)])
      (define s (fp-entry-sym ee))
      (and (not (hash-ref DETECTOR-OR-SUPPORT-SYMS s #f))
           (not (hash-ref HARASS-CANDIDATE-SYMS s #f))
           (not (memq s '(scv probe drone medivac warp-prism warp-prism-phasing overlord-transport))))))
  (define total-harass-cand-cnt
    (for/sum ([ee (in-list eligible-entries)])
      (if (hash-ref HARASS-CANDIDATE-SYMS (fp-entry-sym ee) #f) 1 0)))
  (define cur-harass-sup 0.0)
  (for ([(t sid) (in-hash (squad-registry-tag-owner reg))])
    (when (or (eq? sid 'harass-prong-a) (eq? sid 'harass-prong-b))
      (define ee (hash-ref alive-map t #f))
      (when ee (set! cur-harass-sup (fl+ cur-harass-sup (fp-entry-sup ee))))))

  (define home-has-stealth-threat?
    (for/or ([he (in-list home-enemies)])
      (define s (rec-sym he))
      (memq s '(dark-templar banshee lurker lurker-burrowed widow-mine-burrowed roach-burrowed observer))))
  (define assigned-home-det? #f)

  (for ([ee (in-list eligible-entries)])
    (define tag (fp-entry-tag ee))
    (define sym (fp-entry-sym ee))
    (define u-hash (fp-entry-unit ee))
    (define cur-sid (squad-registry-owner-of reg tag))
    (cond
      ;; Leased workers strictly stay in 'home-defense
      [(hash-has-key? leased-set tag)
       (assign-tag! reg tag 'home-defense frame)]
      ;; Mobile detectors, Overlords & unarmed support escorts -> 'detectors-support
      [(or (hash-ref DETECTOR-OR-SUPPORT-SYMS sym #f)
           (and (memq sym '(medivac warp-prism warp-prism-phasing overlord-transport))
                (or (not (unit-has-cargo? u-hash))
                    (not (macro-tactical-intent-harass-enabled? intent)))
                (not (eq? cur-sid 'harass-prong-a))
                (not (eq? cur-sid 'harass-prong-b))))
       (define tether-target
         (if (and home-breach? home-has-stealth-threat? (not assigned-home-det?)
                  (not (eq? sym 'overlord)))
             (begin (set! assigned-home-det? #t) 'home-defense)
             'main-army))
       (assign-tag! reg tag 'detectors-support frame tether-target)]
      ;; Maxout cycling raid or loaded drop transports -> 'harass-prong-a / b
      [(and (macro-tactical-intent-harass-enabled? intent)
            (not home-breach?)
            (or (hash-has-key? raid-set tag)
                (and (memq sym '(medivac warp-prism overlord-transport))
                     (unit-has-cargo? u-hash))))
       (define target-prong
         (if (eq? cur-sid 'harass-prong-b) 'harass-prong-b 'harass-prong-a))
       (assign-tag! reg tag target-prong frame)]
      ;; Newly spawned combat units (no current owner)
      [(not cur-sid)
       (cond
         [skirmish-mode?
          (assign-tag! reg tag 'main-army frame)]
         [home-breach?
          (assign-tag! reg tag 'home-defense frame)]
         [(and (macro-tactical-intent-harass-enabled? intent)
               (hash-ref HARASS-CANDIDATE-SYMS sym #f)
               (not (fp-active-enemy-combat-within? fp (fp-entry-x ee) (fp-entry-y ee) 20.0)) ; physics: never split units in active local combat
               (or (not (memq sym '(reaper hellion)))
                   (>= total-combat-sup 24.0) ; pro-data: keep early <24 supply ground armies cohesive against lone 1-2 unit peel
                   (>= total-harass-cand-cnt 3)) ; pro-data: >=3 dedicated harassers form a full harass squad
               (or has-non-harass-core?
                   (and (fl< (fl+ cur-harass-sup (fp-entry-sup ee))
                             (fl* HARASS-MAX-SUPPLY-FRAC total-combat-sup))
                        (>= total-combat-sup 24.0)))) ; pro-data: split mobile harassers when ground core exists or >=24 sup
          (set! cur-harass-sup (fl+ cur-harass-sup (fp-entry-sup ee)))
          (assign-tag! reg tag 'harass-prong-a frame)]
         [else
          (assign-tag! reg tag 'reinforce-staging frame)])]
      [else (void)]))

  ;; 3. Emergency Home-Defense Escalation & Post-Threat Re-Merge
  (define (entries-for sid)
    (for/fold ([acc '()]) ([t (in-list (squad-registry-tags-for reg sid))])
      (define ee (hash-ref alive-map t #f))
      (if ee (cons ee acc) acc)))

  (define secondary-home-breach-pt
    (and (pair? home-enemies)
         (let ([s1 (rec-sym (car home-enemies))]
               [hx1 (rec-x (car home-enemies) SC2-DEFAULT-HOME-BASE-X)]
               [hy1 (rec-y (car home-enemies) SC2-DEFAULT-HOME-BASE-Y)])
           (and (not (memq s1 '(scv probe drone drone-burrowed)))
                (not (hash-ref ENDGAME-NOISE-SYMS s1 #f))
                (for/or ([he (in-list (cdr home-enemies))])
                  (define s2 (rec-sym he))
                  (define hx2 (rec-x he hx1))
                  (define hy2 (rec-y he hy1))
                  (and (not (memq s2 '(scv probe drone drone-burrowed)))
                       (not (hash-ref ENDGAME-NOISE-SYMS s2 #f))
                       (fl> (dist2d hx1 hy1 hx2 hy2) 24.0) ; physics: >= 24.0t separates distinct base drop/raid fronts
                       (cons hx2 hy2)))))))

  (when home-breach?
    ;; Pull all ReinforceStaging units immediately into HomeDefense
    (for ([ee (in-list (entries-for 'reinforce-staging))])
      (assign-tag! reg (fp-entry-tag ee) 'home-defense frame))
    ;; Evaluate whether HomeDefense alone holds the breach
    (define hd-tags (squad-registry-tags-for reg 'home-defense))
    (define hd-enemy-x (if (pair? home-enemies) (rec-x (car home-enemies) SC2-DEFAULT-HOME-BASE-X) SC2-DEFAULT-HOME-BASE-X))
    (define hd-enemy-y (if (pair? home-enemies) (rec-y (car home-enemies) SC2-DEFAULT-HOME-BASE-Y) SC2-DEFAULT-HOME-BASE-Y))
    (define hd-verdict
      (evaluate-perception-engagement fp hd-tags hd-enemy-x hd-enemy-y
                                      #:ally-upgrades ally-upgrades
                                      #:enemy-upgrades enemy-upgs
                                      #:chokes chokes
                                      #:allow-orbital-scan? (macro-tactical-intent-allow-orbital-scan? intent)
                                      #:posture 'defend-rush))
    (when (or (null? hd-tags)
              (fl< (sim-verdict-trade-ratio hd-verdict) 1.0)
              (fl< (sim-verdict-surviving-value-frac hd-verdict) 0.35)) ; governor-param: home defense emergency threshold
      ;; Recall MainArmy unless it is actively wiping enemy townhall in cheese-commit
      (unless (eq? (macro-tactical-intent-posture intent) 'cheese-commit)
        (for ([ee (in-list (entries-for 'main-army))])
          (assign-tag! reg (fp-entry-tag ee) 'home-defense frame))))
    ;; When two own bases are breached > 24t apart by real combat raiders, split closer defenders into MainArmy
    (when secondary-home-breach-pt
      (define hx2 (car secondary-home-breach-pt))
      (define hy2 (cdr secondary-home-breach-pt))
      (for ([ee (in-list (entries-for 'home-defense))])
        (define t (fp-entry-tag ee))
        (when (and (not (hash-has-key? leased-set t))
                   (fl<= (dist2d (fp-entry-x ee) (fp-entry-y ee) hx2 hy2) 22.0) ; physics: 22.0t local base defender radius
                   (fl< (dist2d (fp-entry-x ee) (fp-entry-y ee) hx2 hy2)
                        (dist2d (fp-entry-x ee) (fp-entry-y ee) hd-enemy-x hd-enemy-y)))
          (assign-tag! reg t 'main-army frame)))))

  (when (and (not home-breach?) (not home-recently-threatened?))
    (for ([ee (in-list (entries-for 'home-defense))])
      (define t (fp-entry-tag ee))
      (when (and (not (hash-has-key? leased-set t))
                 (tenure-unlocked? reg t frame))
        (assign-tag! reg t 'main-army frame))))

  ;; 4. Convoy Merge Law ('reinforce-staging -> 'main-army, eliminating DRIP_FEED_COLLAPSE)
  (define stage-anchor0
    (compute-safe-staging-anchor fp base-pts SC2-DEFAULT-ENEMY-BASE-X SC2-DEFAULT-ENEMY-BASE-Y))
  (define-values (all-cx0 all-cy0 _all-sup0 _all-sp0)
    (entries-centroid-and-supply eligible-entries (car stage-anchor0) (cdr stage-anchor0)))
  (define obj-xy
    (resolve-primary-objective reg fp intent owm owm-ctx base-pts stage-anchor0 all-cx0 all-cy0 frame))
  (define stage-anchor
    (compute-safe-staging-anchor fp base-pts (car obj-xy) (cdr obj-xy)))

  (define main-entries0 (entries-for 'main-army))
  (define reinf-entries0 (entries-for 'reinforce-staging))
  (define-values (mcx0 mcy0 msup0 mspread0)
    (entries-centroid-and-supply main-entries0 (car stage-anchor) (cdr stage-anchor)))
  (define-values (rcx0 rcy0 rsup0 rspread0)
    (entries-centroid-and-supply reinf-entries0 (car stage-anchor) (cdr stage-anchor)))
  (void mspread0)

  (define reinf-cohere-r
    (clamp-fl (fl+ COHERE-BASE-RADIUS (fl* COHERE-PER-UNIT-SLOPE (exact->inexact (length reinf-entries0))))
              COHERE-MIN-RADIUS COHERE-MAX-RADIUS))
  (define mid-x (fl* 0.5 (fl+ rcx0 mcx0)))
  (define mid-y (fl* 0.5 (fl+ rcy0 mcy0)))
  (define corridor-blocked?
    (and (fl> (dist2d rcx0 rcy0 mcx0 mcy0) CONVOY-LINK-DIST-TILES)
         (fp-active-enemy-combat-within? fp mid-x mid-y CONVOY-INTERDICT-RADIUS)))

  (cond
    [(and (pair? reinf-entries0) (fl< msup0 CONVOY-MIN-SUPPLY)
          (or (fl>= rsup0 CONVOY-MIN-SUPPLY) (fl<= rspread0 reinf-cohere-r)))
     ;; Promote cohesive initial wave directly to MainArmy
     (for ([ee (in-list reinf-entries0)])
       (assign-tag! reg (fp-entry-tag ee) 'main-army frame))]
    [(and (pair? reinf-entries0)
          (fl<= (dist2d rcx0 rcy0 mcx0 mcy0) CONVOY-LINK-DIST-TILES)
          (not corridor-blocked?))
     ;; Link-up complete: merge convoy seamlessly into MainArmy
     (for ([ee (in-list reinf-entries0)])
       (assign-tag! reg (fp-entry-tag ee) 'main-army frame))]
    [(and (pair? reinf-entries0)
          (pair? main-entries0)
          (not corridor-blocked?))
     ;; Per-unit arrival merge: forward reinforcements already near MainArmy merge even when home spawns shift rcx0/rcy0
     (for ([ee (in-list reinf-entries0)])
       (when (fl<= (dist2d (fp-entry-x ee) (fp-entry-y ee) mcx0 mcy0) 22.0) ; physics: 22.0t per-unit convoy arrival merge radius
         (assign-tag! reg (fp-entry-tag ee) 'main-army frame)))]
    [else (void)])

  ;; 5. Update Per-Squad FSM & Physics Verdicts
  (define posture (macro-tactical-intent-posture intent))
  (define timing-go?
    (or active-power-spike?
        (macro-tactical-intent-timing-attack-ready? intent)
        (>= (frame-perception-supply-used fp) 194))) ; pro-data: >= 194 supply maxout push threshold

  (define views-rev '())
  (for ([sid (in-list CANONICAL-SQUAD-IDS)])
    (define sq (hash-ref (squad-registry-squads reg) sid))
    (define tags (squad-registry-tags-for reg sid))
    (define ents (entries-for sid))
    (cond
      [(null? ents)
       (set-squad-record-state! sq 'regroup)
       (set-squad-record-verdict! sq #f)]
      [(eq? sid 'detectors-support)
       (define-values (cx cy sup _sp) (entries-centroid-and-supply ents (car stage-anchor) (cdr stage-anchor)))
       (set-squad-record-state! sq 'stage)
       (set-squad-record-anchor-x! sq cx)
       (set-squad-record-anchor-y! sq cy)
       (set! views-rev (cons (squad-view sid 'stage tags 'main-army cx cy sup #f) views-rev))]
      [else
       (define-values (cx cy sup sp80) (entries-centroid-and-supply ents (car stage-anchor) (cdr stage-anchor)))
       (define cohere-r
         (clamp-fl (fl+ COHERE-BASE-RADIUS (fl* COHERE-PER-UNIT-SLOPE (exact->inexact (length ents))))
                   COHERE-MIN-RADIUS COHERE-MAX-RADIUS))
       (define main-ents-now (entries-for 'main-army))
       (define-values (mx my msup _ms)
         (entries-centroid-and-supply main-ents-now (car stage-anchor) (cdr stage-anchor)))
       (define convoy-ready?
         (and (fl>= sup (flmax CONVOY-MIN-SUPPLY (fl* CONVOY-MAIN-FRAC msup)))
              (not corridor-blocked?)))
       (define squad-in-own-terr?
         (or (eq? sid 'home-defense)
             (and (not skirmish-mode?) (point-in-own-territory? cx cy base-pts))))
       (define squad-obj
         (cond
           [(eq? sid 'home-defense)
            (if (pair? home-enemies)
                (cons (rec-x (car home-enemies) (car stage-anchor))
                      (rec-y (car home-enemies) (cdr stage-anchor)))
                stage-anchor)]
           [(eq? sid 'reinforce-staging)
            (if convoy-ready?
                (cons mx my)
                stage-anchor)]
           [(and (memq sid '(harass-prong-a harass-prong-b))
                 (owm-tactical-context-urgent-scout-xy owm-ctx))
            (owm-tactical-context-urgent-scout-xy owm-ctx)]
           [(and (eq? sid 'main-army) secondary-home-breach-pt)
            secondary-home-breach-pt]
           [(and (eq? sid 'main-army)
                 squad-in-own-terr?
                 home-raider-within-26?
                 (pair? home-enemies))
            (cons (rec-x (car home-enemies) (car stage-anchor))
                  (rec-y (car home-enemies) (cdr stage-anchor)))]
           [else obj-xy]))

       ;; Query local combat simulation around nearest real threat (ignoring noise tumors/overlords/lone workers in sweep)
       (define bldg-hunt-mode?
         (and (not (enemy-grid-has-real-combat-or-buildings? fp))
              (fl>= sup 24.0))) ; pro-data: >=24 supply endgame building hunt ignores lone fleeing workers
       (define skip-worker-distraction?
         (or bldg-hunt-mode?
             (and home-raider-within-26?
                  (memq sid '(home-defense main-army)))))
       (define near-e
         (nearest-real-enemy-entry fp cx cy SIM-ENGAGE-HORIZON-TILES #:building-hunt-only? skip-worker-distraction?))
       (define best-clus
         (and (not near-e)
              (not bldg-hunt-mode?)
              (enemy-grid-has-real-targets? fp)
              (fp-best-enemy-cluster fp cx cy 256.0 8.0))) ; physics: full-map 256t scan with 8t AoE kernel
       (define-values (eval-x eval-y)
         (cond
           [near-e
            (values (fp-entry-x near-e) (fp-entry-y near-e))]
           [(and best-clus
                 (let ([bx (to-fl (vector-ref best-clus 0) (car squad-obj))]
                       [by (to-fl (vector-ref best-clus 1) (cdr squad-obj))])
                   (fl<= (dist2d cx cy bx by)
                         (fl+ 12.0 (dist2d cx cy (car squad-obj) (cdr squad-obj)))))) ; physics: blocking enemy force
            (values (to-fl (vector-ref best-clus 0) (car squad-obj))
                    (to-fl (vector-ref best-clus 1) (cdr squad-obj)))]
           [else
            (values (car squad-obj) (cdr squad-obj))]))
       (define verdict0
         (evaluate-perception-engagement fp tags eval-x eval-y
                                         #:ally-upgrades ally-upgrades
                                         #:enemy-upgrades enemy-upgs
                                         #:chokes chokes
                                         #:allow-orbital-scan? (macro-tactical-intent-allow-orbital-scan? intent)
                                         #:posture posture
                                         #:timing-commit? timing-go?))
       ;; Compute exact mineral+1.5*gas squad combat value (handles gas-heavy Mech/Robo/Tech accurately)
       (define squad-est-val
         (flmax (fl* sup 62.5) ; physics: 62.5 fallback floor per supply
                (for/fold ([vsum 0.0]) ([ee (in-list ents)])
                  (fl+ vsum (sim-unit-profile-value (lookup-sim-unit-profile (fp-entry-sym ee)))))))
       (define fog-believed-val
         (flmax (owm-tactical-context-believed-army-val owm-ctx)
                (fl* 0.55 (owm-tactical-context-unaccounted-bank owm-ctx)))) ; governor-param: discounted unseen bank threat
       (define has-blink? (not (not (or (memq 'blink ally-upgrades) (memq 'blink-tech ally-upgrades)))))
       (define has-charge? (not (not (memq 'charge ally-upgrades))))
       (define slow-non-retreatable?
         (for/or ([ee (in-list ents)])
           (define s (fp-entry-sym ee))
           (or (hash-ref SLOW-NON-RETREATABLE-SYMS s #f)
               (and (eq? s 'stalker) (not has-blink?))
               (and (eq? s 'zealot) (not has-charge?)))))
       (define vanguard-enemy-dist
         (for/fold ([md 999.0]) ([ee (in-list ents)])
           (define ne (nearest-real-enemy-entry fp (fp-entry-x ee) (fp-entry-y ee) 26.0
                                                #:building-hunt-only? bldg-hunt-mode?))
           (if ne
               (flmin md (dist2d (fp-entry-x ee) (fp-entry-y ee) (fp-entry-x ne) (fp-entry-y ne)))
               md)))
       (define active-combat-contact?
         (for/or ([ee (in-list ents)])
           (fp-active-enemy-combat-within? fp (fp-entry-x ee) (fp-entry-y ee) 18.0))) ; physics: 18.0t active combat / Tempest shell contact
       ;; Resolve actual enemy main coordinates from farthest visible enemy TownHall, OWM enemy-main pad, or explicit objective
       (define eths (fp-all-enemy-townhall-entries fp))
       (define-values (enemy-main-x enemy-main-y)
         (cond
           [(pair? eths)
            (define best-eth
              (argmax (lambda (eth)
                        (define ex0 (rec-x eth SC2-DEFAULT-ENEMY-BASE-X))
                        (define ey0 (rec-y eth SC2-DEFAULT-ENEMY-BASE-Y))
                        (if (null? base-pts)
                            (dist2d ex0 ey0 SC2-DEFAULT-HOME-BASE-X SC2-DEFAULT-HOME-BASE-Y)
                            (apply min (map (lambda (bp) (dist2d ex0 ey0 (car bp) (cdr bp))) base-pts))))
                      eths))
            (values (rec-x best-eth SC2-DEFAULT-ENEMY-BASE-X)
                    (rec-y best-eth SC2-DEFAULT-ENEMY-BASE-Y))]
           [(and (opponent-world-model? owm)
                 (pair? (opponent-world-model-pads owm)))
            (define p0 (car (opponent-world-model-pads owm)))
            (values (to-fl (pad-belief-entry-x p0) SC2-DEFAULT-ENEMY-BASE-X)
                    (to-fl (pad-belief-entry-y p0) SC2-DEFAULT-ENEMY-BASE-Y))]
           [else
            (define exp-xy (macro-tactical-intent-primary-objective-xy intent))
            (if (and (pair? exp-xy) (real? (car exp-xy)) (real? (cdr exp-xy)))
                (values (to-fl (car exp-xy) SC2-DEFAULT-ENEMY-BASE-X)
                        (to-fl (cdr exp-xy) SC2-DEFAULT-ENEMY-BASE-Y))
                (values SC2-DEFAULT-ENEMY-BASE-X SC2-DEFAULT-ENEMY-BASE-Y))]))
       (define our-base-cnt (max 1 (length base-pts)))
       (define enemy-base-cnt (max (length eths) (owm-tactical-context-confirmed-bases owm-ctx)))
       (define exposed-expand-override?
         (and (fl>= sup 18.0) ; pro-data: >=18 supply cohesive punish squad
              (> enemy-base-cnt our-base-cnt)
              (fl>= squad-est-val (fl* 0.88 fog-believed-val)) ; governor-param: >=0.88x parity punishes greedy 3rd
              (for/or ([eth (in-list eths)])
                (define ex0 (rec-x eth enemy-main-x))
                (define ey0 (rec-y eth enemy-main-y))
                (and (fl> (dist2d ex0 ey0 enemy-main-x enemy-main-y) 26.0) ; physics: >26.0t exposed expansion outside main+nat
                     (fl<= (dist2d eval-x eval-y ex0 ey0) 16.0))))) ; physics: squad is targeting that exposed base
       (define desperation-eco-override?
         (and (fl>= sup 18.0) ; pro-data: >=18 supply desperation timing squad
              (>= (- enemy-base-cnt our-base-cnt) 2) ; pro-data: >=2-base eco deficit forces timing commit
              (fl>= squad-est-val (fl* 0.84 fog-believed-val)))) ; governor-param: >=0.84x parity floor for eco-behind timing
       (define-values (obj-voronoi-margin _obj-d-ours)
         (point-territory-voronoi-margin eval-x eval-y base-pts enemy-main-x enemy-main-y))
       (define deep-enemy-zone? (fl< obj-voronoi-margin -10.0)) ; physics: >10t closer to enemy main than any owned base
       (void slow-non-retreatable?)

       ;; Verify whether known enemy main & confirmed OWM bases have actually been cleared before sweeping
       (define owm-known-real-bldg-cnt
         (cond
           [(opponent-world-model? owm)
            (for/sum ([rec (in-hash-values (opponent-world-model-known-bldgs owm))])
              (if (hash-ref ENDGAME-NOISE-SYMS (tracked-enemy-bldg-canon-type rec) #f) 0 1))]
           [(opponent-world-summary? owm)
            (for/sum ([(sym cnt) (in-hash (opponent-world-summary-known-bldg-counts owm))])
              (if (hash-ref ENDGAME-NOISE-SYMS sym #f) 0 cnt))]
           [else 0]))
       (define owm-confirmed-th-pts
         (if (opponent-world-model? owm)
             (dedup-sweep-pts
              (append
               (for/list ([p (in-list (opponent-world-model-pads owm))]
                          #:when (eq? (pad-belief-entry-state p) 'confirmed-base))
                 (cons (pad-belief-entry-x p) (pad-belief-entry-y p)))
               (owm-confirmed-enemy-base-pts owm)))
             '()))
       (mark-currently-visible-pads-cleared!
        reg fp (cons (cons enemy-main-x enemy-main-y) owm-confirmed-th-pts) frame)
       (define (pad-cleared-in-reg? px py)
         (define bk (pad-bucket-key px py))
         (define v-ht (squad-registry-visited-sweep-pads reg))
         (or (hash-has-key? v-ht (cons 'cleared bk))
             (hash-has-key? v-ht bk)))
       (define all-known-enemy-bases-cleared?
         (cond
           [(or (null? base-pts) skirmish-mode?)
            #t]
           [(opponent-world-model? owm)
            (and (= owm-known-real-bldg-cnt 0)
                 (or (and (pad-cleared-in-reg? enemy-main-x enemy-main-y)
                          (for/and ([pt (in-list owm-confirmed-th-pts)])
                            (pad-cleared-in-reg? (car pt) (cdr pt))))
                     (and (>= frame 8064) ; pro-data: 6:00 (8064f) fallback when OWM confirms 0 enemy bases & 0 buildings
                          (or (not (opponent-world-model-pads-initialized? owm))
                              (null? owm-confirmed-th-pts)))))]
           [(opponent-world-summary? owm)
            (and (= owm-known-real-bldg-cnt 0)
                 (or (= (opponent-world-summary-confirmed-bases owm) 0)
                     (pad-cleared-in-reg? enemy-main-x enemy-main-y)))]
           [else
            (or (pad-cleared-in-reg? enemy-main-x enemy-main-y)
                (>= frame 8064))])) ; pro-data: 6:00 (8064f) synthetic owm=#f endgame sweep clock

       (define endgame-sweep-go?
         (and (not (enemy-grid-has-real-combat-or-buildings? fp))
              (or (not (enemy-grid-has-real-targets? fp))
                  bldg-hunt-mode?)
              all-known-enemy-bases-cleared?
              (fl>= sup 14.0))) ; pro-data: >=14 army supply sweeps hidden expansions once known bases are cleared

       ;; Finish undefended remnant enemy structures promptly once all enemy TownHalls are gone (#15 EndgameStall)
       (define owm-has-known-th?
         (and (opponent-world-model? owm)
              (for/or ([rec (in-hash-values (opponent-world-model-known-bldgs owm))])
                (memq (tracked-enemy-bldg-canon-type rec)
                      '(nexus command-center orbital-command planetary-fortress hatchery lair hive)))))
       (define undefended-remnant-bldg-cleanup?
         (and (enemy-grid-has-real-buildings? fp)
              (null? eths)
              (opponent-world-model? owm)
              (opponent-world-model-pads-initialized? owm)
              (null? owm-confirmed-th-pts)
              (not owm-has-known-th?)
              (not (fp-active-enemy-combat-within? fp eval-x eval-y 22.0)) ; physics: 22.0t undefended remnant structure check
              (fl>= sup 14.0))) ; pro-data: >=14 supply cleanup squad finishes undefended structures

       ;; Universal anti-drip-feed fog caution for ALL main-army compositions (fast & slow)
       (define power-spike-push-ok?
         (and active-power-spike?
              (fl>= sup 18.0) ; pro-data: >=18.0 army supply cohesive timing push floor
              (or (fl<= fog-believed-val 500.0) ; governor-param: non-trivial fog army belief threshold
                  (fl>= squad-est-val (fl* 0.78 fog-believed-val))))) ; governor-param: >=0.78x parity floor during upgrade spike
       (define cohesive-deep-push-ready?
         (or (>= (frame-perception-supply-used fp) 168) ; pro-data: >=168 total supply late-game push
             exposed-expand-override?
             desperation-eco-override?
             undefended-remnant-bldg-cleanup?
             power-spike-push-ok?
             (and (fl>= sup 26.0) ; pro-data: >=26.0 army supply cohesive staging threshold
                  (or (fl<= fog-believed-val 500.0) ; governor-param: non-trivial fog army belief threshold
                      (fl>= squad-est-val (fl* 1.10 fog-believed-val)))))) ; governor-param: >=1.10x parity required for deep push
       (define unseen-caution?
         (and (eq? sid 'main-army)
              (pair? base-pts)
              (not skirmish-mode?)
              (not (eq? posture 'cheese-commit))
              (not endgame-sweep-go?)
              (not undefended-remnant-bldg-cleanup?)
              (not active-combat-contact?)
              (if deep-enemy-zone?
                  (not cohesive-deep-push-ready?)
                  (and (not power-spike-push-ok?)
                       (not (>= (frame-perception-supply-used fp) 168)) ; pro-data: >=168 total supply contests midline freely
                       (fl> fog-believed-val 500.0) ; governor-param: non-trivial fog army belief threshold
                       (fl< squad-est-val (fl* 0.80 fog-believed-val)))))) ; governor-param: >=0.80x parity contests midline frontline

       (define own-terr? squad-in-own-terr?)
       (define local-vis-enemy-val
         (for/fold ([vv 0.0])
                   ([ee (in-list (fp-grid-query-radius (frame-perception-enemy-all-grid fp)
                                                       eval-x eval-y SIM-ENGAGE-HORIZON-TILES))])
           (define esym (fp-entry-sym ee))
           (if (or (hash-ref ENDGAME-NOISE-SYMS esym #f)
                   (memq esym '(scv probe drone drone-burrowed))
                   (and (entry-is-real-enemy-bldg? ee)
                        (not (memq esym '(bunker planetary-fortress photon-cannon spine-crawler
                                          spore-crawler missile-turret auto-turret)))))
               vv
               (fl+ vv (sim-unit-profile-value (lookup-sim-unit-profile esym))))))
       (define vis-val (flmax (fp-enemy-visible-army-val fp) local-vis-enemy-val))
       (define fog-overhang-enemy-val
         (fl+ vis-val (fl* 0.50 (flmax 0.0 (fl- fog-believed-val vis-val))))) ; governor-param: 50% unseen fog overhang weight
       (define sim-trade-ratio (sim-verdict-trade-ratio verdict0))
       (define raw-rec (sim-verdict-recommended-action verdict0))
       (define fog-overhang-retreat?
         (and (not own-terr?)
              (not skirmish-mode?)
              (not (eq? posture 'cheese-commit))
              (not (>= (frame-perception-supply-used fp) 188)) ; pro-data: >=188 maxed supply breaks PF/Tank turtle stalemates
              active-combat-contact?
              deep-enemy-zone?
              (or (fl< sim-trade-ratio 0.65) ; governor-param: <0.65x losing local trade in deep zone triggers retreat
                  (and (fl> fog-overhang-enemy-val (fl* 1.40 squad-est-val)) ; governor-param: >1.40x local+overhang enemy advantage
                       (or (not (eq? raw-rec 'commit))
                           (and (< (frame-perception-supply-used fp) 180) ; pro-data: <180 supply respects massive fog overhang
                                (fl< vis-val squad-est-val)
                                (fl> fog-overhang-enemy-val (fl* 2.00 squad-est-val)))))))) ; governor-param: >2.0x overhang vs front screen

       (define fast-commit-override?
         (or endgame-sweep-go?
             undefended-remnant-bldg-cleanup?
             power-spike-push-ok?
             exposed-expand-override?
             desperation-eco-override?
             (>= (frame-perception-supply-used fp) 168))) ; pro-data: >=168 supply late-game dominating army commits cleanly
       (define eff-rec
         (cond
           [endgame-sweep-go? 'commit]
           [undefended-remnant-bldg-cleanup? 'commit]
           [fog-overhang-retreat? 'retreat]
           [(and (memq sid '(harass-prong-a harass-prong-b))
                 (not active-combat-contact?))
            ;; Mobile harass prongs cross deep fog territory freely until actual defender contact
            'commit]
           [(and unseen-caution? (eq? raw-rec 'commit))
            'standoff]
           [(and (eq? raw-rec 'await-detector) (fl<= vanguard-enemy-dist 11.0)) ; physics: <=11.0t undetected stealth threat forces pullback
            'retreat]
           [else raw-rec]))

       (define prev-state (squad-record-state sq))
       (define dwell (- frame (squad-record-state-entered-frame sq)))
       (define standoff-r (sim-verdict-standoff-radius verdict0))
       (define enemy-dist
         (flmin vanguard-enemy-dist
                (if near-e
                    (dist2d cx cy (fp-entry-x near-e) (fp-entry-y near-e))
                    (dist2d cx cy eval-x eval-y))))
       ;; Check if any enemy threatens an owned structure within 16.0t (natural wall, cannons, production)
       (define enemy-near-any-bldg?
         (and home-breach?
              (let ([ag (frame-perception-ally-all-grid fp)]
                    [eg (frame-perception-enemy-all-grid fp)])
                (define av (spatial-grid-entries ag))
                (for/or ([i (in-range (spatial-grid-count ag))])
                  (define ae (vector-ref av i))
                  (and (fp-entry-bldg? ae)
                       (pair? (fp-grid-query-radius eg (fp-entry-x ae) (fp-entry-y ae) 16.0))))))) ; physics: 16.0t structure defense perimeter
       (define emergency-retreat-dwell?
         (and (not own-terr?)
              (or fog-overhang-retreat?
                  (fl< sim-trade-ratio 0.65)))) ; governor-param: heavily outgunned <0.65x uses <=8f emergency retreat dwell
       (define req-commit-dwell
         (if emergency-retreat-dwell?
             8 ; governor-param: 8-frame (0.36s) emergency retreat dwell outside own territory
             SQUAD-COMMIT-DWELL-FRAMES))

       (define next-state
         (cond
           [(eq? sid 'reinforce-staging)
            (cond
              [(and convoy-ready? (not (eq? eff-rec 'retreat)))
               'commit]
              [(and (fl<= sp80 cohere-r)
                    (fl>= sup CONVOY-MIN-SUPPLY)
                    (not corridor-blocked?)
                    (not (eq? eff-rec 'retreat)))
               'stage]
              [else 'regroup])]
           [(eq? sid 'home-defense)
            ;; Own-Territory Non-Retreat Law: defend structures, mineral lines, wall, and <=26t home breaches
            (if (or (and (pair? home-enemies) (eq? eff-rec 'commit))
                    home-raider-within-26?
                    (fp-enemy-near-th-26? fp)
                    enemy-near-any-bldg?
                    (fl<= enemy-dist 26.0)) ; physics: 26.0t base/mineral-line cliff-jump intercept radius
                'commit
                'stage)]
           [skirmish-mode?
            (cond
              [(eq? eff-rec 'commit) 'commit]
              [(and (eq? eff-rec 'retreat) (not own-terr?)) 'retreat]
              [else 'stage])]
           [else
            (case prev-state
              [(regroup)
               (cond
                 [(or (and (eq? eff-rec 'commit)
                           (or fast-commit-override?
                               (memq sid '(harass-prong-a harass-prong-b))
                               (fl<= enemy-dist 18.0))) ; physics: immediate combat contact skips pre-march stage dwell
                      (and own-terr?
                           (or home-raider-within-26?
                               (fl<= enemy-dist 26.0)))) ; physics: 26.0t own-territory Reaper/Adept/invader intercept
                  'commit]
                 [(and (eq? eff-rec 'retreat) (not own-terr?)) 'retreat]
                 [(or (fl<= sp80 cohere-r) (fl<= enemy-dist 20.0)) ; physics: never yank frontline units home in regroup
                  'stage]
                 [else 'regroup])]
              [(stage)
               (cond
                 [(or (and own-terr?
                           (or home-raider-within-26?
                               (fl<= enemy-dist 26.0))) ; physics: 26.0t own-territory Reaper/Adept/invader intercept
                      (and (eq? eff-rec 'commit)
                           (or (>= dwell SQUAD-STAGE-DWELL-FRAMES)
                               fast-commit-override?
                               (memq sid '(harass-prong-a harass-prong-b))
                               (fl<= enemy-dist 18.0)) ; physics: immediate combat contact commits without 16f wait
                           (or timing-go?
                               fast-commit-override?
                               (memq sid '(harass-prong-a harass-prong-b))
                               (>= sup (macro-tactical-intent-army-safety-floor intent))
                               (fl<= enemy-dist (flmax 18.0 standoff-r)))))
                  'commit]
                 [(and (eq? eff-rec 'retreat) (not own-terr?))
                  'retreat]
                 [else 'stage])]
              [(commit)
               (cond
                 [(and (eq? eff-rec 'retreat)
                       (not own-terr?)
                       (>= dwell req-commit-dwell))
                  'retreat]
                 [(and (not (eq? eff-rec 'commit))
                       (fl> enemy-dist standoff-r)
                       (>= dwell SQUAD-STAGE-DWELL-FRAMES))
                  'stage]
                 [else 'commit])]
              [(retreat)
               (cond
                 [(and (eq? eff-rec 'commit)
                       (fl<= enemy-dist 14.0)) ; physics: punish newly exposed close host/siege target immediately
                  'commit]
                 [(and (for/or ([pt (in-list base-pts)])
                         (fl<= (dist2d cx cy (car pt) (cdr pt)) 30.0)) ; physics: 30.0t inner base arrival exits retreat cleanly
                       (>= dwell SQUAD-RETREAT-DWELL-FRAMES))
                  'stage]
                 [(and (fl<= (dist2d cx cy (car stage-anchor) (cdr stage-anchor)) 12.0) ; physics: arrived at staging pocket
                       (>= dwell SQUAD-RETREAT-DWELL-FRAMES))
                  'stage]
                 [(and (eq? eff-rec 'commit)
                       (>= dwell SQUAD-RETREAT-DWELL-FRAMES))
                  'stage]
                 [(and (fl> enemy-dist 30.0) ; physics: 30.0t safe pursuit break-off clearance
                       (not (eq? eff-rec 'retreat))
                       (>= dwell SQUAD-RETREAT-DWELL-FRAMES))
                  'regroup]
                 [else 'retreat])]
              [else 'stage])]))

       (unless (eq? next-state prev-state)
         (set-squad-record-state! sq next-state)
         (set-squad-record-state-entered-frame! sq frame))

       ;; Compute standoff or retreat anchor coordinates (never stage across map into deep fog!)
       (define hold-home-pocket?
         (and (not skirmish-mode?)
              (not (eq? eff-rec 'commit))
              (fl> enemy-dist SIM-ENGAGE-HORIZON-TILES)
              (or (and unseen-caution? deep-enemy-zone?)
                  (and (not timing-go?)
                       (not (memq posture '(counter-timing cheese-commit)))))))
       (define-values (ax ay)
         (case next-state
           [(regroup retreat)
            (values (car stage-anchor) (cdr stage-anchor))]
           [(stage)
            (define tx eval-x)
            (define ty eval-y)
            (define dx (fl- cx tx))
            (define dy (fl- cy ty))
            (define d (flmax 1.0 (flsqrt (fl+ (fl* dx dx) (fl* dy dy)))))
            (cond
              [(and (eq? sid 'home-defense) (not (pair? home-enemies)))
               (values (car stage-anchor) (cdr stage-anchor))]
              [hold-home-pocket?
               (values (car stage-anchor) (cdr stage-anchor))]
              [else
               (values (fl+ tx (fl* standoff-r (fl/ dx d)))
                       (fl+ ty (fl* standoff-r (fl/ dy d))))])]
           [(commit)
            (values eval-x eval-y)]
           [else
            (values (car stage-anchor) (cdr stage-anchor))]))

       (set-squad-record-anchor-x! sq ax)
       (set-squad-record-anchor-y! sq ay)
       (set-squad-record-objective-x! sq (if (eq? next-state 'commit) eval-x (car squad-obj)))
       (set-squad-record-objective-y! sq (if (eq? next-state 'commit) eval-y (cdr squad-obj)))
       (define eff-verdict
         (cond
           [fog-overhang-retreat?
            (struct-copy sim-verdict verdict0 [recommended-action 'retreat])]
           [(and unseen-caution? (eq? raw-rec 'commit))
            (struct-copy sim-verdict verdict0 [recommended-action 'standoff])]
           [else verdict0]))
       (set-squad-record-verdict! sq eff-verdict)
       (set! views-rev (cons (squad-view sid next-state tags #f cx cy sup eff-verdict) views-rev))]))

  (define views (reverse views-rev))
  (verify-squad-partition-disjoint! reg views)

  (define needs-det?
    (and (zero? (length (frame-perception-ally-detectors fp)))
         (or (owm-tactical-context-requires-detection? owm-ctx)
             (owm-tactical-context-hidden-cloak-risk? owm-ctx)
             (pair? (frame-perception-enemy-cloaked-or-burrowed fp))
             (for/or ([sv (in-list views)])
               (define v (squad-view-verdict sv))
               (and v (sim-verdict-blocked-by-stealth? v))))))

  (values views needs-det? home-breach?))
