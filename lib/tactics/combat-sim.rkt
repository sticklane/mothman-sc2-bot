#lang racket/base

;; =============================================================================
;; `lib/tactics/combat-sim.rkt`
;; Fast Physics-First Local Combat Simulator (16-Step x 0.5s Archetype Rollout)
;;
;; Models seven SC2 physical laws without unit-name override tables:
;;   1. Weapon range & closing-time transit attrition
;;   2. Exact per-hit armor, shield, attribute bonus & upgrade scaling
;;   3. Radial & linear AoE splash density multiplication
;;   4. Choke & ramp aperture firing-width cap
;;   5. Cliff high-ground vision & spotter gating
;;   6. Cloak & burrow detection gating
;;   7. Active sustain (Medivac, Shield Battery, Queen) & spell impulse
;;
;; Runs two counterfactual 8.0s trajectories (Commit vs Retreat) in < 0.12 ms
;; using preallocated flonum vectors and cached unit profiles.
;; =============================================================================

(require racket/promise
         racket/set
         racket/fixnum
         racket/flonum
         racket/list
         racket/math
         "../sc2-game-constants.rkt"
         (only-in "../sc2-tech-graph.rkt" sc2-entity-cumulative-cost)
         (only-in "../sc2-pathing.rkt"
                  choke-point?
                  choke-point-x
                  choke-point-y
                  choke-point-radius
                  DEFAULT-CHOKE-POINTS)
         (only-in "../sc2-placement.rkt"
                  sc2-ground-bfs-dist-at
                  sc2-ground-territory-margin)
         (only-in "../opponent-world-model.rkt"
                  owm-upper-quantile-fog-army-value
                  owm-epistemic-fog-uncertainty)
         "../perception/frame-perception.rkt"
         (only-in "retreat-route.rkt" walkable-segment?)
         "tactics-types.rkt")

(provide
 LIGHT-GROUND-SYMS splash-contacts splash-focus
 SIM-DETECTOR-RADIUS
 SIM-STEP-DT-SEC
 SIM-STEPS
 SIM-HORIZON-SEC
 SIM-ENGAGE-HORIZON-TILES
 SIM-ATTACK-RAY-HORIZON-TILES
 SIM-STANDOFF-BUFFER-TILES
 (struct-out sim-unit-profile)
 lookup-sim-unit-profile
 effective-weapon-range
 weapon-in-reach?
 SIM-LONG-RANGE-STANDOFF-TILES
 bunker-manned?
 upgrade-levels-for-unit
 compute-side-sustain-and-spells
 add-caster-energy-key
 point-segment-dist-sq
 resolve-local-choke-width
 sim-verdict-cvar-net-delta
 sim-verdict-cvar-survive-frac
 sim-verdict-cvar-trade-ratio
 sim-verdict-screen-parity
 sim-verdict-avoidable-wipe?
 negative-trade-slope-breakoff?
 simulate-squad-engagement
 evaluate-perception-engagement)

;; -----------------------------------------------------------------------------
;; 1. Physics & Governor Constants
;; -----------------------------------------------------------------------------

(define SIM-STEP-DT-SEC 0.5)            ; physics: 0.5 game-second integration step
(define SIM-STEPS 16)                   ; physics: 16 steps x 0.5s = 8.0s tactical horizon
(define SIM-HORIZON-SEC 8.0)            ; physics: 8.0 game-second combat rollout window
(define SIM-MAX-BUCKETS 16)             ; governor-param: max archetype buckets per side
(define SIM-ENGAGE-HORIZON-TILES 26.0)  ; physics: 26.0t local combat evaluation radius
(define SIM-ATTACK-RAY-HORIZON-TILES 34.0) ; physics: 34.0t attack-ray enemy cluster horizon behind outer structures
(define SIM-VANGUARD-TRAIL-CUTOFF-TILES 12.0) ; physics: 12.0t tight vanguard cohesion radius before trailing walk-in delay filter
(define SIM-STANDOFF-BUFFER-TILES 3.0)  ; physics: 3.0t safety margin outside max enemy weapon range (>15.5t vs Tank)
(define SIM-LONG-RANGE-STANDOFF-TILES 16.5) ; physics: long weapon reach plus muster clearance
(define SIM-DEFAULT-STANDOFF-TILES 9.5) ; physics: default staging standoff radius vs short-range army
(define SIM-OPEN-CHOKE-WIDTH 24.0)      ; physics: unobstructed open-field aperture width in tiles
(define SIM-NARROW-CHOKE-MAX 9.0)       ; physics: choke width below which short-range ground units funnel
(define SIM-SHORT-RANGE-CHOKE-MAX 5.5)  ; physics: ground weapon range subject to choke aperture cap
(define SIM-HIGH-GROUND-DELTA-Z 1.5)    ; physics: SC2 cliff level height difference requiring vision
(define SIM-DETECTOR-RADIUS 11.0)       ; physics: SC2 Observer/Overseer/Raven/Turret detection radius
(define SIM-BATTERY-RADIUS 6.0)         ; physics: Protoss Shield Battery restore range in tiles
(define SIM-MEDIVAC-HEAL-HPS 12.6)      ; physics: SC2 Medivac Caduceus Reactor heal rate (HP/sec)
(define SIM-BATTERY-HEAL-SPS 50.4)      ; physics: SC2 Shield Battery restore rate (shields/sec)
(define SIM-BATTERY-OVERCHARGE-SPS 150.0) ; physics: SC2 Nexus Battery Overcharge restore rate (150 shields/sec)
(define SIM-BATTERY-OVERCHARGE-RADIUS 12.0) ; physics: 8.0t Nexus Overcharge range + 3.75t Nexus/Battery radii
(define SIM-BATTERY-SHIELDS-PER-ENERGY 3.0) ; physics: SC2 Shield Battery 3.0 shields restored per 1.0 energy
(define SIM-SCV-REPAIR-HPS 13.8)        ; physics: ~13.8 HP/sec SC2 SCV mechanical repair rate on PF/Bunker/Thor
(define SIM-BUNKER-LOADED-BIO-VALUE 200.0) ; physics: 4 loaded Marines (4 x 50M = 200) inside manned Bunker
(define SIM-BUNKER-LOADED-BIO-HP 180.0) ; physics: 4 loaded Marines (4 x 45 HP = 180) emerging when manned Bunker breaks
(define SIM-QUEEN-TRANSFUSE-HP 125.0)   ; physics: SC2 Transfusion total heal per 50 energy
(define SIM-QUEEN-TRANSFUSE-COST 50.0)  ; physics: SC2 Transfusion energy cost
(define SIM-GUARDIAN-SHIELD-RED 2.0)    ; physics: Sentry Guardian Shield ranged damage reduction
(define SIM-CREEP-SPEED-MULT 1.30)      ; physics: Zerg ground movement multiplier on creep
(define SIM-MIN-HIT-DAMAGE 0.5)         ; physics: SC2 minimum post-armor damage per weapon hit
(define SIM-COMMIT-RATIO-BASE 1.22)     ; governor-param: standard commit trade-ratio floor
(define SIM-COMMIT-RATIO-TIMING 0.95)   ; governor-param: timing/maxout commit trade-ratio floor
(define SIM-COMMIT-RATIO-CHOKE 1.40)    ; governor-param: uphill/narrow-choke commit trade-ratio floor
(define SIM-SURVIVE-FRAC-FLOOR 0.30)    ; governor-param: minimum surviving army value fraction on commit
(define SIM-FIRST-SHOT-LOSS-CAP 0.42)   ; governor-param: per-bucket pre-fire closing-loss cap before commit rejection
(define SIM-RETREAT-ADV-MARGIN 0.15)    ; governor-param: net value margin required to turn back mid-fight
(define SIM-RETREAT-SURVIVE-MIN 0.25)   ; governor-param: minimum escape survival fraction to justify retreat
(define SIM-MOBILE-PURSUIT-HORIZON 18.0) ; physics: 18.0t mobile enemy closing threat horizon
(define SIM-TIMED-SUMMON-VALUE 2.0)     ; physics: timed summons expire automatically with near-zero permanent kill value

(define TIMED-SUMMON-SYMS
  (hasheq 'locust #t 'locust-mp #t 'locust-flying #t 'locust-mp-flying #t
          'broodling #t 'auto-turret #t 'infested-terran #t))

;; Keep placement BFS/territory helpers referenced cleanly.
(define _placement-terrain-refs
  (list sc2-ground-bfs-dist-at sc2-ground-territory-margin))
(void _placement-terrain-refs)

;; -----------------------------------------------------------------------------
;; 2. Pre-Cached Unit Physics Profile (Zero Typed/Untyped Inner-Loop Crossings)
;; -----------------------------------------------------------------------------

(struct sim-unit-profile
  (sym
   max-hp
   max-shield
   armor
   speed
   radius
   value
   flying?
   detector?
   innate-cloak?
   splash-radius
   linear-splash?
   attr-mask
   gnd-hits gnd-base gnd-upg gnd-bmask gnd-bonus gnd-ubonus gnd-period gnd-range gnd-ranged?
   air-hits air-base air-upg air-bmask air-bonus air-ubonus air-period air-range air-ranged?)
  #:transparent)

(define MODE-PRESERVE-SYMS
  (hasheq
   'siege-tank-sieged 'siege-tank-sieged
   'liberator-ag 'liberator-ag
   'lurker-burrowed 'lurker-burrowed
   'lurker-mp-burrowed 'lurker-burrowed
   'lurker-mp 'lurker
   'widow-mine-burrowed 'widow-mine-burrowed
   'thor-ap 'thor-ap
   'viking-assault 'viking-assault
   'viking-fighter 'viking
   'roach-burrowed 'roach-burrowed
   'infestor-burrowed 'infestor-burrowed
   'swarm-host-burrowed 'swarm-host-burrowed
   'swarm-host-mp 'swarm-host
   'locust-mp 'locust
   'locust-mp-flying 'locust-flying
   'voidray 'void-ray
   'broodlord 'brood-lord
   'observer-siege-mode 'observer-siege-mode
   'overseer-siege-mode 'overseer-siege-mode
   'warp-prism-phasing 'warp-prism-phasing
   'nydus-canal 'nydus-worm
   'nydus-worm 'nydus-worm
   'pylon-overcharged 'pylon-overcharged
   'creep-tumor 'creep-tumor
   'creep-tumor-burrowed 'creep-tumor-burrowed
   'creep-tumor-queen 'creep-tumor-queen))

(define LINEAR-SPLASH-SYMS
  (hasheq 'lurker #t 'lurker-burrowed #t 'colossus #t 'hellion #t 'hellbat #t))

(define CREEP-TUMOR-SYMS
  (hasheq 'creep-tumor #t 'creep-tumor-burrowed #t 'creep-tumor-queen #t))

(define NON-COMBAT-SKIP-SYMS
  (hasheq 'larva #t 'egg #t 'cocoon #t 'overlord-cocoon #t 'baneling-cocoon #t
          'ravager-cocoon #t 'lurker-egg #t 'brood-lord-cocoon #t
          'transport-overlord-cocoon #t 'overseer-cocoon #t
          'adept-phase-shift #t 'kd8-charge #t 'parasitic-bomb-dummy #t
          'force-field #t 'mule #t 'interceptor #t 'broodling-escort #t))

(define (to-fl v fallback)
  (cond
    [(flonum? v) (if (or (nan? v) (infinite? v)) fallback v)]
    [(real? v)
     (define f (exact->inexact v))
     (if (or (nan? f) (infinite? f)) fallback f)]
    [else fallback]))

(define (clamp-fl v lo hi)
  (flmax lo (flmin hi v)))

(define NORM-SYM-CACHE (make-hasheq))

(define (normalize-mode-sym raw burrowed?)
  (define s0
    (cond
      [(symbol? raw) raw]
      [(string? raw) (string->symbol (string-downcase raw))]
      [else 'unknown]))
  (define s1
    (or (hash-ref MODE-PRESERVE-SYMS s0 #f)
        (hash-ref NORM-SYM-CACHE s0 #f)
        (let ([c (sc2-canonical-unit-sym s0)])
          (hash-set! NORM-SYM-CACHE s0 c)
          c)))
  (cond
    [(and burrowed? (eq? s1 'lurker)) 'lurker-burrowed]
    [(and burrowed? (eq? s1 'widow-mine)) 'widow-mine-burrowed]
    [(and burrowed? (eq? s1 'roach)) 'roach-burrowed]
    [(and burrowed? (eq? s1 'infestor)) 'infestor-burrowed]
    [(and burrowed? (eq? s1 'swarm-host)) 'swarm-host-burrowed]
    [else s1]))

;; ABI-preserving weak side-table storing upper-quantile / CVaR tail rollout moments
;; `#(cvar-net-delta cvar-survive-frac cvar-trade-ratio screen-parity)` on each `sim-verdict`.
(define sim-verdict-cvar-table (make-weak-hasheq))

(define (attach-sim-verdict-cvar! v cvar-net cvar-surv cvar-trade screen-parity)
  (hash-set! sim-verdict-cvar-table v (vector cvar-net cvar-surv cvar-trade screen-parity))
  v)

(define (sim-verdict-avoidable-wipe? v)
  (and (fl<= (sim-verdict-surviving-value-frac v) 0.0)
       (fl> (sim-verdict-retreat-net-delta v) (sim-verdict-commit-net-delta v))))

(define (sim-verdict-screen-parity v)
  (define rec (hash-ref sim-verdict-cvar-table v #f))
  (if rec (vector-ref rec 3) 0.0))

(define (sim-verdict-cvar-net-delta v)
  (define rec (and (sim-verdict? v) (hash-ref sim-verdict-cvar-table v #f)))
  (if (vector? rec) (vector-ref rec 0) (if (sim-verdict? v) (sim-verdict-commit-net-delta v) 0.0)))

(define (sim-verdict-cvar-survive-frac v)
  (define rec (and (sim-verdict? v) (hash-ref sim-verdict-cvar-table v #f)))
  (if (vector? rec) (vector-ref rec 1) (if (sim-verdict? v) (sim-verdict-surviving-value-frac v) 1.0)))

(define (sim-verdict-cvar-trade-ratio v)
  (define rec (and (sim-verdict? v) (hash-ref sim-verdict-cvar-table v #f)))
  (if (vector? rec) (vector-ref rec 2) (if (sim-verdict? v) (sim-verdict-trade-ratio v) 1.0)))

(define SIM-PROFILE-CACHE (make-hasheq))
(define profile-cost-revision (sc2-current-unit-cost-revision))

(define (build-sim-unit-profile sym)
  (define empty-bunker? (eq? sym 'bunker-empty))
  (define lookup-sym
    (cond
      [(eq? sym 'locust-mp) 'locust]
      [(eq? sym 'locust-mp-flying) 'locust-flying]
      [empty-bunker? 'bunker]
      [else sym]))
  (define stats (hash-ref SC2-UNIT-COMBAT-STATS-TABLE lookup-sym (lambda () #f)))
  (define nydus-fb? (memq sym '(nydus-worm nydus-canal)))
  (define overcharged-pylon? (eq? sym 'pylon-overcharged))
  (define max-hp
    (cond
      [stats (flmax 1.0 (to-fl (hash-ref stats 'max-hp 50.0) 50.0))]
      [(or nydus-fb? overcharged-pylon?) 200.0] ; physics: LotV Nydus Worm / Pylon 200 hull HP
      [else 50.0]))
  (define max-sh
    (cond
      [stats (flmax 0.0 (to-fl (hash-ref stats 'max-shield 0.0) 0.0))]
      [overcharged-pylon? 200.0] ; physics: LotV Pylon 200 shields
      [else 0.0]))
  (define armor
    (cond
      [stats (to-fl (hash-ref stats 'armor 0.0) 0.0)]
      [nydus-fb? 1.0] ; physics: LotV Nydus Worm 1 base armor
      [else 0.0]))
  (define speed (if stats (flmax 0.0 (to-fl (hash-ref stats 'speed 0.0) 0.0)) 0.0))
  (define radius
    (hash-ref SC2-UNIT-COLLISION-RADIUS-TABLE lookup-sym
              (lambda () (if stats (flmax 0.25 (to-fl (hash-ref stats 'radius 0.5) 0.5)) 0.5))))
  ;; A combatant is one unit on the field. A production order can buy
  ;; multiple units or pay only the extra cost of a morph.
  (define-values (_minerals _gas total _weighted)
    (sc2-entity-cumulative-cost lookup-sym))
  (define base-cost-val
    (flmax 15.0 (exact->inexact ; physics: preserve the simulation floor and unknown-unit fallback
                 (if (positive? total) total (sc2-unit-total-value lookup-sym 50)))))
  (define val
    (cond
      [(hash-ref TIMED-SUMMON-SYMS sym #f) SIM-TIMED-SUMMON-VALUE]
      [nydus-fb? 300.0] ; governor-param: emerging Nydus Worm strategic reinforcement conduit value
      [(eq? sym 'bunker) (fl+ base-cost-val SIM-BUNKER-LOADED-BIO-VALUE)] ; physics: 100M Bunker + 200M manned 4-Marine bio value
      [else base-cost-val]))
  (define flying? (if stats (eq? (hash-ref stats 'flying? #f) #t) #f))
  (define detector? (if stats (eq? (hash-ref stats 'detector? #f) #t) #f))
  (define widow-unburrowed? (eq? sym 'widow-mine))
  (define cloak? (if widow-unburrowed? #f (if stats (eq? (hash-ref stats 'can-cloak? #f) #t) #f)))
  (define splash-r (if stats (flmax 0.0 (to-fl (hash-ref stats 'splash-radius 0.0) 0.0)) 0.0))
  (define linear? (hash-ref LINEAR-SPLASH-SYMS sym #f))
  (define amask (unit-attribute-mask lookup-sym))
  (define g-rng0
    (cond
      [empty-bunker? 0.0]
      [(eq? sym 'carrier)
       (flmax 12.5 (if stats (to-fl (hash-ref stats 'ground-range 12.5) 12.5) 12.5))] ; physics: 12.5t LotV Carrier Interceptor leash
      [stats (flmax 0.0 (to-fl (hash-ref stats 'ground-range 0.0) 0.0))]
      [overcharged-pylon? 7.0] ; physics: Photon Overcharge 7.0t weapon range
      [else 0.0]))
  (define a-rng0
    (cond
      [empty-bunker? 0.0]
      [(eq? sym 'tempest)
       (flmax 14.0 (if stats (to-fl (hash-ref stats 'air-range 14.0) 14.0) 14.0))] ; physics: 14.0t LotV Tempest Kinetic Overload air range
      [(eq? sym 'carrier)
       (flmax 12.5 (if stats (to-fl (hash-ref stats 'air-range 12.5) 12.5) 12.5))] ; physics: 12.5t LotV Carrier Interceptor leash
      [stats (flmax 0.0 (to-fl (hash-ref stats 'air-range 0.0) 0.0))]
      [overcharged-pylon? 7.0] ; physics: Photon Overcharge 7.0t air range
      [else 0.0]))
  (define gw (and (not empty-bunker?) (hash-ref SC2-GROUND-WEAPON-TABLE lookup-sym (lambda () (sc2-ground-weapon lookup-sym)))))
  (define aw (and (not empty-bunker?) (hash-ref SC2-AIR-WEAPON-TABLE lookup-sym (lambda () (sc2-air-weapon lookup-sym)))))
  ;; Unburrowed Lurker (~1s burrow), Fighter Liberator (~2.9s Defender Zone morph), and
  ;; unburrowed Widow Mine (~2.0s burrow) deploy ground/missile mode inside an 8.0s commit fight
  (define lurker-unburrowed? (eq? sym 'lurker))
  (define liberator-fighter? (eq? sym 'liberator))
  (define-values (gh gb gub gbm gbo gubo gp gr grng?)
    (cond
      [lurker-unburrowed?
       (values 1 16.0 1.6 2 8.0 0.8 1.50 8.0 #t)] ; physics: 0.80x amortized Lurker spine DPS after 1s burrow
      [liberator-fighter?
       (values 1 45.0 3.0 0 0.0 0.0 1.14 8.5 #t)] ; physics: 0.60x amortized Liberator Defender Zone ground DPS after 2.9s morph
      [widow-unburrowed?
       (values 1 125.0 0.0 0 0.0 0.0 29.0 5.0 #f)] ; physics: LotV Sentinel Missile 125 dmg / 29.0s cycle after 2.0s burrow
      [overcharged-pylon?
       (values 1 30.0 0.0 0 0.0 0.0 0.89 7.0 #t)] ; physics: Photon Overcharge 30 dmg / 0.89s period
      [gw
       (values (sc2-weapon-spec-hits gw)
               (sc2-weapon-spec-base gw)
               (sc2-weapon-spec-upg-base gw)
               (sc2-weapon-spec-bonus-mask gw)
               (sc2-weapon-spec-bonus gw)
               (sc2-weapon-spec-upg-bonus gw)
               (flmax 0.10 (sc2-weapon-spec-period gw))
               (flmax 0.10 g-rng0)
               (sc2-weapon-spec-ranged? gw))]
      [else
       (values 0 0.0 0.0 0 0.0 0.0 1.0 0.0 #f)]))
  (define-values (ah ab aub abm abo aubo ap ar arng?)
    (cond
      [overcharged-pylon?
       (values 1 30.0 0.0 0 0.0 0.0 0.89 7.0 #t)] ; physics: Photon Overcharge air beam
      [widow-unburrowed?
       (values 1 125.0 0.0 0 0.0 0.0 29.0 5.0 #f)] ; physics: LotV Sentinel Missile 5.0t air range after 2.0s burrow
      [aw
       (values (sc2-weapon-spec-hits aw)
               (sc2-weapon-spec-base aw)
               (sc2-weapon-spec-upg-base aw)
               (sc2-weapon-spec-bonus-mask aw)
               (sc2-weapon-spec-bonus aw)
               (sc2-weapon-spec-upg-bonus aw)
               (flmax 0.10 (sc2-weapon-spec-period aw))
               (flmax 0.10 a-rng0)
               (sc2-weapon-spec-ranged? aw))]
      [else
       (values 0 0.0 0.0 0 0.0 0.0 1.0 0.0 #f)]))
  (sim-unit-profile sym max-hp max-sh armor speed radius val flying? detector? cloak?
                    splash-r linear? amask
                    gh gb gub gbm gbo gubo gp gr grng?
                    ah ab aub abm abo aubo ap ar arng?))

(define (lookup-sim-unit-profile sym)
  (define revision (sc2-current-unit-cost-revision))
  (unless (= revision profile-cost-revision)
    (hash-clear! SIM-PROFILE-CACHE)
    (set! profile-cost-revision revision))
  (or (hash-ref SIM-PROFILE-CACHE sym #f)
      (let ([p (build-sim-unit-profile sym)])
        (hash-set! SIM-PROFILE-CACHE sym p)
        p)))

;; -----------------------------------------------------------------------------
;; 3. Local Choke Width Geometry (`lib/sc2-pathing.rkt`)
;; -----------------------------------------------------------------------------

(define (point-segment-dist-sq px py ax ay bx by)
  (define vx (fl- bx ax))
  (define vy (fl- by ay))
  (define len2 (fl+ (fl* vx vx) (fl* vy vy)))
  (cond
    [(fl<= len2 0.01)
     (define dx (fl- px ax))
     (define dy (fl- py ay))
     (fl+ (fl* dx dx) (fl* dy dy))]
    [else
     (define t (clamp-fl (fl/ (fl+ (fl* (fl- px ax) vx) (fl* (fl- py ay) vy)) len2) 0.0 1.0))
     (define qx (fl+ ax (fl* t vx)))
     (define qy (fl+ ay (fl* t vy)))
     (define dx (fl- px qx))
     (define dy (fl- py qy))
     (fl+ (fl* dx dx) (fl* dy dy))]))

(define (resolve-local-choke-width ax ay ex ey [chokes #f] [explicit-width #f])
  (cond
    [(and (real? explicit-width) (> explicit-width 0.0))
     (flmax 1.5 (to-fl explicit-width SIM-OPEN-CHOKE-WIDTH))]
    [(not (pair? chokes))
     SIM-OPEN-CHOKE-WIDTH]
    [else
     (for/fold ([best-w SIM-OPEN-CHOKE-WIDTH]) ([c (in-list chokes)])
       (cond
         [(choke-point? c)
          (define cx (to-fl (choke-point-x c) 0.0))
          (define cy (to-fl (choke-point-y c) 0.0))
          (define cr (flmax 1.0 (to-fl (choke-point-radius c) 4.5)))
          (define corridor-r (fl+ cr 3.5)) ; physics: choke corridor intersection margin
          (if (fl<= (point-segment-dist-sq cx cy ax ay ex ey) (fl* corridor-r corridor-r))
              (flmin best-w (fl* 2.0 cr))
              best-w)]
         [(hash? c)
          (define cx (to-fl (hash-ref c 'x 0.0) 0.0))
          (define cy (to-fl (hash-ref c 'y 0.0) 0.0))
          (define cw
            (if (hash-has-key? c 'width)
                (flmax 1.5 (to-fl (hash-ref c 'width SIM-OPEN-CHOKE-WIDTH) SIM-OPEN-CHOKE-WIDTH))
                (fl* 2.0 (flmax 1.0 (to-fl (hash-ref c 'radius 4.5) 4.5)))))
          (define corridor-r (fl+ (fl* 0.5 cw) 3.5))
          (if (fl<= (point-segment-dist-sq cx cy ax ay ex ey) (fl* corridor-r corridor-r))
              (flmin best-w cw)
              best-w)]
         [else best-w]))]))

(void DEFAULT-CHOKE-POINTS)

;; -----------------------------------------------------------------------------
;; 4. Unit Extraction, Upgrade Scaling & Archetype Bucketing
;; -----------------------------------------------------------------------------

(struct sim-bucket
  (prof
   count0
   hp-tot0
   sh-tot0
   cx
   cy
   cz
   spread
   flying?
   undetected?
   energies                  ;; Positive observations, one per unit. Never pool cast costs.
   rep-tag
   min-ehp-frac
   shrouded-frac)
  #:transparent)

(define (u-tag u)
  (cond
    [(fp-entry? u) (fp-entry-tag u)]
    [(hash? u)
     (define id (or (hash-ref u 'id #f) (hash-ref u 'tag 0)))
     (if (exact-integer? id) id 0)]
    [else 0]))

(define (u-xy u def-x def-y)
  (cond
    [(fp-entry? u) (values (fp-entry-x u) (fp-entry-y u))]
    [(hash? u)
     (values (to-fl (hash-ref u 'x def-x) def-x)
             (to-fl (hash-ref u 'y def-y) def-y))]
    [else (values def-x def-y)]))

(define (u-raw-hash u)
  (if (fp-entry? u) (fp-entry-unit u) u))

(define (u-z u)
  (define h (u-raw-hash u))
  (if (hash? h)
      (to-fl (or (hash-ref h 'z #f) (hash-ref h 'pos-z #f) 0.0) 0.0)
      0.0))

(define (u-burrowed? u)
  (define h (u-raw-hash u))
  (and (hash? h)
       (or (eq? (hash-ref h 'burrowed #f) #t)
           (eq? (hash-ref h 'is-burrowed #f) #t))))

(define (u-sym u)
  (cond
    [(fp-entry? u)
     (define fs (fp-entry-sym u))
     (if (and (fp-entry-bldg? u) (eq? fs 'creep-tumor-burrowed))
         'creep-tumor-burrowed
         (let* ([h (fp-entry-unit u)]
                [raw (if (hash? h) (or (hash-ref h 'type #f) (hash-ref h 'unit-type #f) fs) fs)]
                [s1 (normalize-mode-sym raw #f)])
           (if (and (memq s1 '(lurker widow-mine roach infestor swarm-host)) (u-burrowed? h))
               (normalize-mode-sym s1 #t)
               s1)))]
    [(hash? u)
     (define raw (or (hash-ref u 'type #f) (hash-ref u 'unit-type 'unknown)))
     (define s1 (normalize-mode-sym raw #f))
     (if (and (memq s1 '(lurker widow-mine roach infestor swarm-host)) (u-burrowed? u))
         (normalize-mode-sym s1 #t)
         s1)]
    [else 'unknown]))

(define U-ENERGY-MISSING-SENTINEL (gensym 'no-energy))

(define (u-hp-sh u prof)
  (define h (u-raw-hash u))
  (define def-hp (sim-unit-profile-max-hp prof))
  (define def-sh (sim-unit-profile-max-shield prof))
  (if (hash? h)
      (let ([hp (to-fl (or (hash-ref h 'hull-hp #f) (hash-ref h 'hp #f) (hash-ref h 'health #f) def-hp) def-hp)]
            [sh (to-fl (or (hash-ref h 'shield #f) (hash-ref h 'shields #f) def-sh) def-sh)])
        (values (flmax 1.0 hp) (flmax 0.0 sh)))
      (values def-hp def-sh)))

(define (u-energy u sym)
  (define h (u-raw-hash u))
  (cond
    [(not (hash? h)) 0.0]
    [else
     (define ev (hash-ref h 'energy U-ENERGY-MISSING-SENTINEL))
     (cond
       [(not (eq? ev U-ENERGY-MISSING-SENTINEL)) (flmax 0.0 (to-fl ev 0.0))]
       [(eq? sym 'shield-battery)
        50.0] ; physics: LotV Shield Battery 50.0 starting energy when energy field is omitted
       [else 0.0])]))

;; The simulated spells have costs in multiples of 25. Keep each caster
;; separate so two partial charges cannot look like one ready spell.
(define (add-caster-energy-key key ee)
  (define sym (if (fp-entry? ee) (fp-entry-sym ee) (u-sym ee)))
  (case sym
    [(queen sentry high-templar ghost infestor infestor-burrowed viper raven)
     (define energy (u-energy ee sym))
     (cons (vector (u-tag ee) sym (flfloor (fl/ energy 25.0))) key)] ; physics: spell energy quantum
    [else key]))

(define (u-hallucination? u)
  (define h (u-raw-hash u))
  (and (hash? h) (eq? (hash-ref h 'hallucination? (hash-ref h 'is-hallucination #f)) #t)))

(define (u-undetected-stealth? u prof opp-has-detection? revealed-tags)
  (define h (u-raw-hash u))
  (define cloak-val (and (hash? h) (hash-ref h 'cloak (hash-ref h 'cloak-state #f))))
  (define explicit-detected? (and (hash? h) (fp-explicitly-detected? h)))
  (define explicitly-undetected?
    (or (eqv? cloak-val 1) ; sc2-constant: CloakState Cloaked (undetected = 1, CloakedDetected = 2)
        (eq? cloak-val 'cloaked-undetected)
        (eq? cloak-val 'undetected)
        (and (hash? h) (eq? (hash-ref h 'cloaked? #f) #t) (not explicit-detected?))))
  (define innate-or-burrowed-stealth?
    (or (eq? (sim-unit-profile-sym prof) 'dark-templar)
        (eq? (sim-unit-profile-sym prof) 'observer)
        (eq? (sim-unit-profile-sym prof) 'observer-siege-mode)
        (eq? (sim-unit-profile-sym prof) 'lurker-burrowed)
        (eq? (sim-unit-profile-sym prof) 'widow-mine-burrowed)
        (eq? (sim-unit-profile-sym prof) 'roach-burrowed)
        (eq? (sim-unit-profile-sym prof) 'infestor-burrowed)
        (and (sim-unit-profile-innate-cloak? prof) (u-burrowed? u))))
  (cond
    [explicit-detected? #f]
    [(or explicitly-undetected? innate-or-burrowed-stealth?)
     (not (or (hash-ref revealed-tags (u-tag u) #f) (force opp-has-detection?)))]
    [else #f]))

(define (has-upgrade-sym? upgs sym)
  (and (pair? upgs) (not (not (memq sym upgs)))))

(define (max-upg-tier upgs s1 s2 s3)
  (cond
    [(for/or ([s (in-list s3)]) (memq s upgs)) 3.0] ; physics: +3 upgrade tier
    [(for/or ([s (in-list s2)]) (memq s upgs)) 2.0] ; physics: +2 upgrade tier
    [(for/or ([s (in-list s1)]) (memq s upgs)) 1.0] ; physics: +1 upgrade tier
    [else 0.0]))

(define (unit-record-explicit-upgrades rec prof)
  (define h (if (fp-entry? rec) (fp-entry-unit rec) rec))
  (if (not (hash? h))
      (values 0.0 0.0)
      (let* ([atk (clamp-fl (to-fl (or (hash-ref h 'attack-upgrade-level #f)
                                       (hash-ref h 'atk-upg #f)
                                       0.0)
                                   0.0)
                            0.0 3.0)] ; physics: SC2 0..3 weapon upgrade tier
             [arm0 (clamp-fl (to-fl (or (hash-ref h 'armor-upgrade-level #f)
                                        (hash-ref h 'arm-upg #f)
                                        0.0)
                                    0.0)
                             0.0 3.0)] ; physics: SC2 0..3 armor upgrade tier
             [sh0 (clamp-fl (to-fl (or (hash-ref h 'shield-upgrade-level #f)
                                       (hash-ref h 'sh-upg #f)
                                       0.0)
                                   0.0)
                            0.0 3.0)] ; physics: SC2 0..3 plasma shield upgrade tier
             [mhp (sim-unit-profile-max-hp prof)]
             [msh (sim-unit-profile-max-shield prof)]
             [tot (flmax 1.0 (fl+ mhp msh))]
             [eff-arm (if (and (fl> msh 0.0) (fl> sh0 arm0))
                          (fl/ (fl+ (fl* mhp arm0) (fl* msh sh0)) tot)
                          arm0)])
        (values atk eff-arm))))

(define (upgrade-levels-for-unit unit-or-prof upgs)
  (define prof
    (cond
      [(sim-unit-profile? unit-or-prof) unit-or-prof]
      [(symbol? unit-or-prof) (lookup-sim-unit-profile unit-or-prof)]
      [else (lookup-sim-unit-profile (u-sym unit-or-prof))]))
  (define-values (rec-w rec-a)
    (if (or (hash? unit-or-prof) (fp-entry? unit-or-prof))
        (unit-record-explicit-upgrades unit-or-prof prof)
        (values 0.0 0.0)))
  (cond
    [(not (pair? upgs)) (values rec-w rec-a)]
    [else
     (define sym (sim-unit-profile-sym prof))
     (define fly? (sim-unit-profile-flying? prof))
     (define-values (list-w list-a)
       (cond
         [fly?
          (values (max-upg-tier upgs
                                '(terran-ship-weapons-1 protoss-air-weapons-1 zerg-flyer-weapons-1 zerg-flyer-attacks-1)
                                '(terran-ship-weapons-2 protoss-air-weapons-2 zerg-flyer-weapons-2 zerg-flyer-attacks-2)
                                '(terran-ship-weapons-3 protoss-air-weapons-3 zerg-flyer-weapons-3 zerg-flyer-attacks-3))
                  (max-upg-tier upgs
                                '(terran-vehicle-and-ship-plating-1 terran-ship-plating-1 terran-ship-armor-1
                                  protoss-air-armor-1 zerg-flyer-armor-1 zerg-flyer-carapace-1)
                                '(terran-vehicle-and-ship-plating-2 terran-ship-plating-2 terran-ship-armor-2
                                  protoss-air-armor-2 zerg-flyer-armor-2 zerg-flyer-carapace-2)
                                '(terran-vehicle-and-ship-plating-3 terran-ship-plating-3 terran-ship-armor-3
                                  protoss-air-armor-3 zerg-flyer-armor-3 zerg-flyer-carapace-3)))]
         [else
          (define w
            (cond
              [(memq sym '(zergling baneling baneling-burrowed ultralisk broodling))
               (max-upg-tier upgs '(zerg-melee-weapons-1 zerg-melee-attacks-1)
                                  '(zerg-melee-weapons-2 zerg-melee-attacks-2)
                                  '(zerg-melee-weapons-3 zerg-melee-attacks-3))]
              [(memq sym '(roach ravager hydralisk lurker lurker-burrowed queen swarm-host swarm-host-burrowed locust locust-mp))
               (max-upg-tier upgs '(zerg-missile-weapons-1 zerg-missile-attacks-1 missile-attacks-1)
                                  '(zerg-missile-weapons-2 zerg-missile-attacks-2)
                                  '(zerg-missile-weapons-3 zerg-missile-attacks-3))]
              [else
               (max-upg-tier upgs '(terran-infantry-weapons-1 infantry-weapons-1 terran-vehicle-weapons-1 vehicle-weapons-1
                                    protoss-ground-weapons-1 ground-weapons-1 zerg-melee-weapons-1 zerg-missile-weapons-1)
                                  '(terran-infantry-weapons-2 terran-vehicle-weapons-2 protoss-ground-weapons-2
                                    zerg-melee-weapons-2 zerg-missile-weapons-2)
                                  '(terran-infantry-weapons-3 terran-vehicle-weapons-3 protoss-ground-weapons-3
                                    zerg-melee-weapons-3 zerg-missile-weapons-3))]))
          (define base-a
            (max-upg-tier upgs '(terran-infantry-armor-1 infantry-armor-1 terran-vehicle-and-ship-plating-1 terran-vehicle-plating-1
                                 protoss-ground-armor-1 ground-armor-1 zerg-ground-armor-1 zerg-ground-carapace-1 ground-carapace-1)
                               '(terran-infantry-armor-2 terran-vehicle-and-ship-plating-2 terran-vehicle-plating-2
                                 protoss-ground-armor-2 zerg-ground-armor-2 zerg-ground-carapace-2)
                               '(terran-infantry-armor-3 terran-vehicle-and-ship-plating-3 terran-vehicle-plating-3
                                 protoss-ground-armor-3 zerg-ground-armor-3 zerg-ground-carapace-3)))
          (define chit-a (if (and (eq? sym 'ultralisk) (has-upgrade-sym? upgs 'chitinous-plating)) 2.0 0.0)) ; physics: Chitinous +2 armor
          (values w (fl+ base-a chit-a))]))
     (values (flmax rec-w list-w) (flmax rec-a list-a))]))

(define (side-has-detection-near? units bldgs ref-x ref-y allow-scan-or-rev?)
  (or allow-scan-or-rev?
      (let ([r2 (fl* 18.0 18.0)]) ; physics: detector reach envelope around engagement locus
        (or (for/or ([u (in-list units)])
              (define s (u-sym u))
              (define p (lookup-sim-unit-profile s))
              (and (or (sim-unit-profile-detector? p)
                       (and (eq? s 'oracle) (fl>= (u-energy u s) 25.0))) ; physics: Oracle Revelation 25 energy
                   (let-values ([(ux uy) (u-xy u ref-x ref-y)])
                     (define dx (fl- ux ref-x))
                     (define dy (fl- uy ref-y))
                     (fl<= (fl+ (fl* dx dx) (fl* dy dy)) r2))))
            (for/or ([b (in-list bldgs)])
              (define s (u-sym b))
              (define p (lookup-sim-unit-profile s))
              (and (sim-unit-profile-detector? p)
                   (let-values ([(bx by) (u-xy b ref-x ref-y)])
                     (define dx (fl- bx ref-x))
                     (define dy (fl- by ref-y))
                     (fl<= (fl+ (fl* dx dx) (fl* dy dy)) (fl* SIM-DETECTOR-RADIUS SIM-DETECTOR-RADIUS)))))))))

(define (bunker-manned? rec enemy-side?)
  (define h (u-raw-hash rec))
  (cond
    [(not (hash? h)) #t]
    [(eq? (hash-ref h 'empty? #f) #t) #f]
    [enemy-side? #t]
    [(or (pair? (hash-ref h 'passengers '()))
         (> (to-fl (hash-ref h 'cargo-space-taken 0) 0.0) 0.0)) #t]
    [(hash-has-key? h 'cargo-space-taken) #f]
    [else #t]))

(define (build-side-buckets units bldgs locus-x locus-y opp-has-det? revealed-tags include-workers?
                            [horizon-tiles SIM-ENGAGE-HORIZON-TILES]
                            #:enemy-side? [enemy-side? #f]
                            #:ref-enemy-xy [ref-enemy-xy #f]
                            #:side-upgrades [side-upgs '()])
  (define acc-ht (make-hash))
  ;; Groups often arrive together. Reuse the last accumulator for an exact
  ;; match, preserving the hash iteration order for ties between groups.
  (define last-group #f)
  (define last-height #f)
  (define last-trailing? #f)
  (define r2-max (fl* horizon-tiles horizon-tiles))
  (define ref-ex (if (pair? ref-enemy-xy) (car ref-enemy-xy) 0.0))
  (define ref-ey (if (pair? ref-enemy-xy) (cdr ref-enemy-xy) 0.0))
  (define vang-d-to-ref
    (if (pair? ref-enemy-xy)
        (let ([dx (fl- locus-x ref-ex)] [dy (fl- locus-y ref-ey)])
          (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))
        0.0))
  (define (in-horizon? rec)
    (define-values (ux uy) (u-xy rec locus-x locus-y))
    (define dx (fl- ux locus-x))
    (define dy (fl- uy locus-y))
    (fl<= (fl+ (fl* dx dx) (fl* dy dy)) r2-max))
  ;; Only check parent damage for Broodlings. Share one result per side.
  (define has-brood-lord?
    (delay
      (for/or ([u (in-list units)])
        (and (not (u-hallucination? u)) (eq? (u-sym u) 'brood-lord) (in-horizon? u)))))
  (define has-bio-unit?
    (for/or ([u (in-list units)])
      (and (not (u-hallucination? u))
           (in-horizon? u)
           (let ([p (lookup-sim-unit-profile (u-sym u))])
             (and (not (sim-unit-profile-flying? p))
                  (fx> (fxand (sim-unit-profile-attr-mask p) SC2-UNIT-ATTR-BIOLOGICAL) 0))))))
  (define (rec-has-cargo? rec)
    (and (hash? rec)
         (or (fl> (to-fl (or (hash-ref rec 'cargo-space-taken #f)
                             (hash-ref rec 'cargo_space_taken #f)
                             0)
                         0.0)
                  0.0)
             (pair? (hash-ref rec 'passengers '())))))
  (define has-armed-non-tumor?
    (or (for/or ([u (in-list units)])
          (and (not (u-hallucination? u))
               (let ([s (u-sym u)])
                 (and (not (eq? s 'unknown))
                      (not (hash-ref NON-COMBAT-SKIP-SYMS s #f))
                      (not (hash-ref CREEP-TUMOR-SYMS s #f))
                      (not (and (not include-workers?) (memq s '(scv probe drone))))
                      (in-horizon? u)
                      (let ([p (lookup-sim-unit-profile s)])
                        (or (fx> (sim-unit-profile-gnd-hits p) 0)
                            (fx> (sim-unit-profile-air-hits p) 0)
                            (and (eq? s 'medivac)
                                 (or (not enemy-side?) has-bio-unit? (rec-has-cargo? u)))
                            (memq s '(high-templar ghost ravager disruptor
                                      viper infestor infestor-burrowed raven sentry queen
                                      widow-mine-burrowed swarm-host swarm-host-mp swarm-host-burrowed
                                      nydus-worm nydus-canal))))))))
        (for/or ([b (in-list bldgs)])
          (and (not (u-hallucination? b))
               (let ([s (u-sym b)])
                 (and (memq s '(bunker missile-turret planetary-fortress auto-turret
                                photon-cannon shield-battery spine-crawler spore-crawler
                                nydus-worm nydus-canal pylon-overcharged))
                      (in-horizon? b)))))))
  (define (ingest! rec is-bldg?)
    (unless (or (and is-bldg? has-armed-non-tumor?
                     (if (fp-entry? rec)
                         (eq? (fp-entry-sym rec) 'creep-tumor-burrowed)
                         (and (hash? rec) (eq? (hash-ref rec 'type #f) 'creep-tumor-burrowed))))
                (u-hallucination? rec))
      (define raw-sym (u-sym rec))
      (define sym
        (if (and (eq? raw-sym 'bunker) (not (bunker-manned? rec enemy-side?)))
            'bunker-empty
            raw-sym))
      (define is-tumor? (hash-ref CREEP-TUMOR-SYMS sym #f))
      ;; Brood Lords already model their attack. Swarm Hosts have no direct
      ;; attack in the simulator, so landed Locusts supply all wave damage.
      (unless (or (eq? sym 'unknown)
                  (hash-ref NON-COMBAT-SKIP-SYMS sym #f)
                  (and (eq? sym 'broodling) (force has-brood-lord?))
                  (and is-tumor? has-armed-non-tumor?)
                  (and (not include-workers?) (memq sym '(scv probe drone)))
                  (and is-bldg?
                       (not is-tumor?)
                       (not (memq sym '(bunker bunker-empty missile-turret planetary-fortress auto-turret
                                        photon-cannon shield-battery spine-crawler spore-crawler
                                        nydus-worm nydus-canal pylon-overcharged)))))
        (define-values (ux uy) (u-xy rec locus-x locus-y))
        (define dx (fl- ux locus-x))
        (define dy (fl- uy locus-y))
        (when (fl<= (fl+ (fl* dx dx) (fl* dy dy)) r2-max)
          (define prof (lookup-sim-unit-profile sym))
          (define trail-dist
            (if (and (pair? ref-enemy-xy) (not is-bldg?))
                (let ([edx (fl- ux ref-ex)] [edy (fl- uy ref-ey)])
                  (fl- (flsqrt (fl+ (fl* edx edx) (fl* edy edy))) vang-d-to-ref))
                0.0))
          (define trailing-band? (fl> trail-dist SIM-VANGUARD-TRAIL-CUTOFF-TILES))
          (define trail-too-late?
            (and trailing-band?
                 (let ([spd (effective-bucket-speed prof side-upgs #f)])
                   (or (fl<= spd 0.1)
                       (fl>= (fl/ trail-dist spd) 4.5))))) ; physics: >= 4.5s walk-in delay misses frontline vanguard clash
          (define undet? (u-undetected-stealth? rec prof opp-has-det? revealed-tags))
          ;; Skip non-weapon, non-caster, non-sustain support hulls (and unloaded enemy Medivacs with 0 bio) from bucket dilution
          (when (and (not trail-too-late?)
                     (or (not is-tumor?) (not undet?))
                     (or (fx> (sim-unit-profile-gnd-hits prof) 0)
                         (fx> (sim-unit-profile-air-hits prof) 0)
                         is-tumor?
                         (and (eq? sym 'medivac)
                              (or (not enemy-side?) has-bio-unit? (rec-has-cargo? rec)))
                         (memq sym '(shield-battery bunker-empty high-templar ghost ravager disruptor
                                     viper infestor infestor-burrowed raven sentry queen widow-mine-burrowed
                                     swarm-host swarm-host-mp swarm-host-burrowed
                                     nydus-worm nydus-canal pylon-overcharged))))
            (define z (u-z rec))
            (define z-band (exact-round (fl* 0.5 z)))
            (define-values (hp sh) (u-hp-sh rec prof))
            (define u-max-ehp (flmax 10.0 (fl+ (sim-unit-profile-max-hp prof) (sim-unit-profile-max-shield prof))))
            (define u-ehp-frac (clamp-fl (fl/ (flmax 1.0 (fl+ hp sh)) u-max-ehp) 0.01 1.0))
            (define en (u-energy rec sym))
            (define tag (u-tag rec))
            (define aligned? (and (eq? sym 'void-ray) (fp-prismatic-aligned? (u-raw-hash rec))))
            (define shrouded?
              (and (not (sim-unit-profile-flying? prof)) (fp-microbial-shroud? (u-raw-hash rec))))
            (define same-group?
              (and last-group (eq? (vector-ref last-group 0) prof)
                   (eq? (vector-ref last-group 9) undet?)
                   (= last-height z-band) (eq? last-trailing? trailing-band?)))
            (define key (and (not same-group?)
                             (list sym (sim-unit-profile-flying? prof) undet? z-band trailing-band?)))
            (define cur (if same-group? last-group (hash-ref acc-ht key #f)))
            (if cur
                (begin
                  (vector-set! cur 1 (+ (vector-ref cur 1) 1))
                  (vector-set! cur 2 (fl+ (vector-ref cur 2) hp))
                  (vector-set! cur 3 (fl+ (vector-ref cur 3) sh))
                  (vector-set! cur 4 (fl+ (vector-ref cur 4) ux))
                  (vector-set! cur 5 (fl+ (vector-ref cur 5) uy))
                  (vector-set! cur 6 (fl+ (vector-ref cur 6) z))
                  (when (fl> en 0.0) (vector-set! cur 7 (cons en (vector-ref cur 7))))
                  (vector-set! cur 8 (cons (cons ux uy) (vector-ref cur 8)))
                  (when shrouded? (vector-set! cur 13 (add1 (vector-ref cur 13))))
                  (when aligned? (vector-set! cur 12 (add1 (vector-ref cur 12))))
                  (when (and (> tag 0) (fl< u-ehp-frac (vector-ref cur 11)))
                    (vector-set! cur 10 tag)
                    (vector-set! cur 11 u-ehp-frac)))
                (let ([fresh (vector prof 1 hp sh ux uy z (if (fl> en 0.0) (list en) '())
                                     (list (cons ux uy)) undet? tag u-ehp-frac
                                     (if aligned? 1 0) (if shrouded? 1 0))])
                  (hash-set! acc-ht key fresh)
                  (set! last-group fresh)))
            (unless same-group?
              (when cur (set! last-group cur))
              (set! last-height z-band)
              (set! last-trailing? trailing-band?)))))))
  (for ([u (in-list units)]) (ingest! u #f))
  (for ([b (in-list bldgs)]) (ingest! b #t))
  (define raw-buckets
    (for/list ([(_ v) (in-hash acc-ht)])
      (define prof (vector-ref v 0))
      (define cnt (vector-ref v 1))
      (define fcnt (exact->inexact cnt))
      (define cx (fl/ (vector-ref v 4) fcnt))
      (define cy (fl/ (vector-ref v 5) fcnt))
      (define cz (fl/ (vector-ref v 6) fcnt))
      (define pts (vector-ref v 8))
      (define mean-r
        (if (<= cnt 1)
            (sim-unit-profile-radius prof)
            (flmax (sim-unit-profile-radius prof)
                   (fl/ (for/fold ([s 0.0]) ([pt (in-list pts)])
                          (define dx (fl- (car pt) cx))
                          (define dy (fl- (cdr pt) cy))
                          (fl+ s (flsqrt (fl+ (fl* dx dx) (fl* dy dy)))))
                        fcnt))))
      ;; Preserve the cached profile and its Armored masks. Only the observed
      ;; fraction of this bucket gets the temporary bonus on either weapon.
      (define aligned-count (vector-ref v 12))
      (define effective-prof
        (if (zero? aligned-count)
            prof
            (let ([bonus (fl/ (fl* 6.0 (exact->inexact aligned-count)) fcnt)]) ; physics: Prismatic Alignment +6 vs Armored
              (struct-copy sim-unit-profile prof
                           [gnd-bonus (fl+ (sim-unit-profile-gnd-bonus prof) bonus)]
                           [air-bonus (fl+ (sim-unit-profile-air-bonus prof) bonus)]))))
      (sim-bucket effective-prof cnt (vector-ref v 2) (vector-ref v 3)
                  cx cy cz mean-r (sim-unit-profile-flying? prof)
                  (vector-ref v 9) (vector-ref v 7) (vector-ref v 10) (vector-ref v 11)
                  (fl/ (exact->inexact (vector-ref v 13)) fcnt))))
  (define sorted
    (sort raw-buckets
          (lambda (a b)
            (fl> (fl* (exact->inexact (sim-bucket-count0 a))
                      (sim-unit-profile-value (sim-bucket-prof a)))
                 (fl* (exact->inexact (sim-bucket-count0 b))
                      (sim-unit-profile-value (sim-bucket-prof b)))))))
  (if (> (length sorted) SIM-MAX-BUCKETS)
      (take sorted SIM-MAX-BUCKETS)
      sorted))

;; -----------------------------------------------------------------------------
;; 5. Exact Weapon DPS, Sustain, Spell Impulse & 16-Step ODE Rollout
;; -----------------------------------------------------------------------------

(define (effective-bucket-speed prof upgs on-creep?)
  (define s0 (sim-unit-profile-speed prof))
  (define sym (sim-unit-profile-sym prof))
  (define s1
    (cond
      [(and (eq? sym 'zergling) (has-upgrade-sym? upgs 'metabolic-boost)) (fl* s0 1.60)] ; physics: Metabolic Boost +60%
      [(and (eq? sym 'roach) (has-upgrade-sym? upgs 'glial-reconstitution)) (fl+ s0 1.05)] ; physics: Glial Reconstitution +1.05
      [(and (eq? sym 'hydralisk) (has-upgrade-sym? upgs 'muscular-augments)) (fl+ s0 0.79)] ; physics: Muscular Augments
      [(and (eq? sym 'zealot) (has-upgrade-sym? upgs 'charge)) (fl+ s0 1.57)] ; physics: Charge closing boost
      [(and (memq sym '(marine marauder)) (has-upgrade-sym? upgs 'stimpack)) (fl* s0 1.35)] ; physics: amortized Stim speed
      [else s0]))
  (if (and on-creep?
           (not (sim-unit-profile-flying? prof))
           (memq sym '(zergling baneling roach ravager hydralisk lurker queen infestor ultralisk swarm-host)))
      (fl* s1 SIM-CREEP-SPEED-MULT)
      s1))

(define (effective-weapon-range prof vs-air? upgs)
  (define sym (sim-unit-profile-sym prof))
  (define base-r
    (if vs-air?
        (sim-unit-profile-air-range prof)
        (sim-unit-profile-gnd-range prof)))
  (cond
    [(fl<= base-r 0.0) 0.0]
    ;; The profile already includes Grooved Spines. Needles use the
    ;; same weapon on both planes, with five tiles of reach before research.
    [(eq? sym 'hydralisk)
     (if (has-upgrade-sym? upgs 'grooved-spines) base-r (fl- base-r 1.0))]
    [(and vs-air? (eq? sym 'phoenix) (has-upgrade-sym? upgs 'anion-pulse-crystals))
     (fl+ base-r 2.0)] ; physics: Anion Pulse-Crystals +2 air range
    [(and (memq sym '(planetary-fortress missile-turret auto-turret))
          (has-upgrade-sym? upgs 'hi-sec-auto-tracking))
     (fl+ base-r 1.0)] ; physics: Hi-Sec Auto Tracking +1 range
    [(and (not vs-air?) (eq? sym 'lurker-burrowed) (has-upgrade-sym? upgs 'seismic-spines))
     (fl+ base-r 2.0)] ; physics: Seismic Spines Lurker range 8 -> 10
    [else base-r]))

(define (weapon-in-reach? profile target-sym airborne? d2 ground-range air-range)
  (define weapon
    (cond [airborne? air-range]
          [(eq? target-sym 'colossus) (flmax ground-range air-range)]
          [else ground-range]))
  (define reach (fl+ weapon (fl+ (sim-unit-profile-radius profile)
                                  (unit-collision-radius target-sym))))
  (and (fl> weapon 0.0) (fl<= d2 (fl* reach reach))))

(define (forecast-weapon-range attacker target upgs)
  ;; A Colossus walks on the ground but either weapon can reach it.
  (cond
    [(sim-unit-profile-flying? target) (effective-weapon-range attacker #t upgs)]
    [(eq? (sim-unit-profile-sym attacker) 'disruptor) 11.0] ; physics: Purification Nova travel
    [(eq? (sim-unit-profile-sym target) 'colossus)
     (flmax (effective-weapon-range attacker #f upgs)
            (effective-weapon-range attacker #t upgs))]
    [else (effective-weapon-range attacker #f upgs)]))

(define (weapon-dps-and-period atk-prof tgt-prof w-lvl tgt-arm-lvl tgt-has-gs? atk-upgs use-air-wpn?)
  (define atk-sym (sim-unit-profile-sym atk-prof))
  (cond
    [(eq? atk-sym 'disruptor)
     (if use-air-wpn?
         (values 0.0 0.0 21.4) ; physics: Purification Nova hits ground targets only (21.4s cd)
         (let ([nova-dmg (if (fl> (sim-unit-profile-max-shield tgt-prof) 0.0) 200.0 145.0)]) ; physics: 145 + 55 vs shields
           (values (fl/ nova-dmg 21.4) (forecast-weapon-range atk-prof tgt-prof atk-upgs) 21.4)))]
    [else
     (define hits (if use-air-wpn? (sim-unit-profile-air-hits atk-prof) (sim-unit-profile-gnd-hits atk-prof)))
     (cond
       [(fx<= hits 0) (values 0.0 0.0 1.0)]
       [else
        (define base (if use-air-wpn? (sim-unit-profile-air-base atk-prof) (sim-unit-profile-gnd-base atk-prof)))
        (define ubase (if use-air-wpn? (sim-unit-profile-air-upg atk-prof) (sim-unit-profile-gnd-upg atk-prof)))
        (define bmask (if use-air-wpn? (sim-unit-profile-air-bmask atk-prof) (sim-unit-profile-gnd-bmask atk-prof)))
        (define bonus (if use-air-wpn? (sim-unit-profile-air-bonus atk-prof) (sim-unit-profile-gnd-bonus atk-prof)))
        (define ubonus (if use-air-wpn? (sim-unit-profile-air-ubonus atk-prof) (sim-unit-profile-gnd-ubonus atk-prof)))
        (define period0 (if use-air-wpn? (sim-unit-profile-air-period atk-prof) (sim-unit-profile-gnd-period atk-prof)))
        (define ranged? (if use-air-wpn? (sim-unit-profile-air-ranged? atk-prof) (sim-unit-profile-gnd-ranged? atk-prof)))
        (define period
          (cond
            [(and (memq atk-sym '(marine marauder)) (has-upgrade-sym? atk-upgs 'stimpack))
             (fl/ period0 1.40)] ; physics: Stimpack attack-speed multiplier
            [(memq atk-sym '(lurker lurker-burrowed lurker-mp-burrowed))
             1.43] ; physics: 1.43s LotV Lurker spine volley cooldown
            [else period0]))
        (define tmask (sim-unit-profile-attr-mask tgt-prof))
        (define has-bonus? (and (fx> bmask 0) (fx> (fxand tmask bmask) 0)))
        (define raw-shot
          (fl+ base
               (fl* w-lvl ubase)
               (if has-bonus? (fl+ bonus (fl* w-lvl ubonus)) 0.0)))
        (define gs-red (if (and tgt-has-gs? ranged?) SIM-GUARDIAN-SHIELD-RED 0.0))
        (define eff-armor (fl+ (sim-unit-profile-armor tgt-prof) tgt-arm-lvl gs-red))
        (define per-hit (flmax SIM-MIN-HIT-DAMAGE (fl- raw-shot eff-armor)))
        (define eff-prd (flmax 0.10 period))
        (define dps (fl/ (fl* (exact->inexact hits) per-hit) eff-prd))
        (define rng (effective-weapon-range atk-prof use-air-wpn? atk-upgs))
        (values dps rng eff-prd)])]))

;; Project current coverage until the next observation. Scale only
;; weapon damage from aircraft, including a Colossus's alternate weapon.
(define (bucket-weapons atk bucket weapons armor shield? upgs)
  (define-values (d r p close)
    (pair-weapons atk (sim-bucket-prof bucket) weapons armor shield? upgs))
  (define protected (sim-bucket-shrouded-frac bucket))
  (if (and (sim-unit-profile-flying? atk) (fl> protected 0.0))
      (let ([scale (fl- 1.0 (fl* 0.5 protected))]) ; physics: Shroud halves damage from aircraft
        (when close (flvector-set! close 0 (fl* scale (flvector-ref close 0))))
        (values (fl* scale d) r p close))
      (values d r p close)))

(define (pair-weapons atk tgt weapons armor shield? upgs)
  ;; Use the longest legal shot for approach. When both weapons can
  ;; fire, count one attack, keeping its own damage and period together.
  (define air? (sim-unit-profile-flying? tgt))
  (cond
    [(and (eq? (sim-unit-profile-sym tgt) 'colossus)
          (fx> (sim-unit-profile-air-hits atk) 0))
     (define-values (ad ar ap) (weapon-dps-and-period atk tgt weapons armor shield? upgs #t))
     (define-values (gd gr gp) (weapon-dps-and-period atk tgt weapons armor shield? upgs #f))
     (if (or (fl> ar gr) (and (fl= ar gr) (fl>= ad gd)))
         (values ad ar ap (and (fl> gd ad) (flvector gd gr gp)))
         (values gd gr gp (and (fl> ad gd) (flvector ad ar ap))))]
    [else
     (define-values (d r p) (weapon-dps-and-period atk tgt weapons armor shield? upgs air?))
     (values d r p #f)]))

(define (closer-weapon choices idx distance)
  (and choices
       (let ([shot (vector-ref choices idx)])
         (and shot (fl<= distance (flvector-ref shot 1)) shot))))

(define (splash-multiplier atk-prof tgt-density)
  (define asym (sim-unit-profile-sym atk-prof))
  (define sr
    (if (eq? asym 'disruptor)
        1.5 ; physics: 1.5t Purification Nova blast radius
        (sim-unit-profile-splash-radius atk-prof)))
  (cond
    [(fl<= sr 0.05) 1.0]
    [(sim-unit-profile-linear-splash? atk-prof)
     ;; Linear beam/spine geometry (Lurker, Colossus, Hellion, Hellbat)
     (clamp-fl (fl+ 1.0 (fl* 4.5 (fl* sr tgt-density))) 1.0 4.5)] ; physics: linear AoE packing bound
    [else
     ;; Radial splash geometry (Siege Tank, Baneling, Archon, PF, Widow Mine, Disruptor, Thor-Air)
     (clamp-fl (fl+ 1.0 (fl* 2.04 (fl* (fl* sr sr) tgt-density))) 1.0 5.0)])) ; physics: 0.65 * pi * r^2 * rho

(define (battery-bucket-sps b side-bldgs)
  (define cnt-i (sim-bucket-count0 b))
  (define cnt (exact->inexact cnt-i))
  (define en (for/fold ([total 0.0]) ([e (in-list (sim-bucket-energies b))]) (fl+ total e)))
  (define bx (sim-bucket-cx b))
  (define by (sim-bucket-cy b))
  (define r2-oc (fl* SIM-BATTERY-OVERCHARGE-RADIUS SIM-BATTERY-OVERCHARGE-RADIUS))
  (define-values (buff-oc nexus-oc)
    (for/fold ([boc 0] [noc 0]) ([rec (in-list side-bldgs)])
      (define h (u-raw-hash rec))
      (define s (u-sym rec))
      (cond
        [(eq? s 'shield-battery)
         (define bfs (if (hash? h) (let ([v (hash-ref h 'buffs '())]) (if (list? v) v '())) '()))
         (if (or (memq 'battery-overcharge bfs) (memv 297 bfs)) ; physics: SC2 BuffId 297 BatteryOvercharge
             (values (+ boc 1) noc)
             (values boc noc))]
        [(eq? s 'nexus)
         (define-values (nx ny) (u-xy rec bx by))
         (define dx (fl- nx bx))
         (define dy (fl- ny by))
         (define nen (if (and (hash? h) (hash-has-key? h 'energy))
                         (to-fl (hash-ref h 'energy 0.0) 0.0)
                         50.0)) ; physics: 50.0 Nexus energy threshold for Overcharge when omitted
         (if (and (fl<= (fl+ (fl* dx dx) (fl* dy dy)) r2-oc)
                  (fl>= nen 50.0)) ; physics: 50.0 Nexus energy required for Battery Overcharge
             (values boc (+ noc 1))
             (values boc noc))]
        [else (values boc noc)])))
  (define n-oc (min cnt-i (max buff-oc nexus-oc)))
  (define oc-fl (exact->inexact n-oc))
  (define rem-cnt (flmax 0.0 (fl- cnt oc-fl)))
  (define rem-en (if (fl> cnt 0.0) (fl* en (fl/ rem-cnt cnt)) 0.0))
  (define norm-sps
    (flmin (fl* rem-cnt SIM-BATTERY-HEAL-SPS)
           (fl/ (fl* SIM-BATTERY-SHIELDS-PER-ENERGY rem-en) 6.0))) ; physics: 3.0 sh/energy over 6.0s contact
  (fl+ (fl* oc-fl SIM-BATTERY-OVERCHARGE-SPS) norm-sps))

(define (adjacent-repair-scv-hps buckets side-units)
  (define anchors
    (for/list ([b (in-list buckets)]
               #:when (memq (sim-unit-profile-sym (sim-bucket-prof b))
                            '(planetary-fortress bunker thor thor-ap siege-tank-sieged battlecruiser missile-turret)))
      b))
  (cond
    [(null? anchors) 0.0]
    [else
     (define max-slots
       (for/sum ([ab (in-list anchors)])
         (define c (sim-bucket-count0 ab))
         (case (sim-unit-profile-sym (sim-bucket-prof ab))
           [(planetary-fortress) (* 12 c)] ; physics: up to 12 SCVs around 5x5 Planetary Fortress
           [(bunker) (* 5 c)]              ; physics: up to 5 SCVs around 3x3 Bunker
           [(thor thor-ap battlecruiser) (* 4 c)] ; physics: up to 4 SCVs around capital mech hull
           [else (* 3 c)])))               ; physics: up to 3 SCVs around Tank/Turret
     (define (near-anchor? ux uy)
       (for/or ([ab (in-list anchors)])
         (define reach (fl+ (sim-bucket-spread ab) 4.5)) ; physics: 4.5t adjacent SCV repair envelope
         (define dx (fl- ux (sim-bucket-cx ab)))
         (define dy (fl- uy (sim-bucket-cy ab)))
         (fl<= (fl+ (fl* dx dx) (fl* dy dy)) (fl* reach reach))))
     (define n-scvs
       (if (pair? side-units)
           (for/sum ([u (in-list side-units)])
             (if (and (not (u-hallucination? u)) (eq? (u-sym u) 'scv))
                 (let-values ([(ux uy) (u-xy u 0.0 0.0)])
                   (if (near-anchor? ux uy) 1 0))
                 0))
           (for/sum ([b (in-list buckets)])
             (if (and (eq? (sim-unit-profile-sym (sim-bucket-prof b)) 'scv)
                      (near-anchor? (sim-bucket-cx b) (sim-bucket-cy b)))
                 (sim-bucket-count0 b)
                 0))))
     (fl* (exact->inexact (min max-slots n-scvs)) SIM-SCV-REPAIR-HPS)]))

;; The public summary has no opposing formation. Preserve its aggregate
;; estimate while the rollout below assigns Bomb damage to aircraft only.
(define (compute-side-sustain-and-spells buckets #:units [side-units '()] #:buildings [side-bldgs '()])
  (define-values (heal burst area disables shield? bomb-hits)
    (forecast-spells buckets side-units side-bldgs #t))
  (values heal burst (fl+ area (fl* (exact->inexact bomb-hits) (sc2-spell-base-damage 'parasitic-bomb)))
          disables shield?))

(define (forecast-spells buckets side-units side-bldgs air-target?)
  (define bomb-hits 0)
  (define heal-hps (adjacent-repair-scv-hps buckets side-units))
  (define burst-pool 0.0)
  (define untargeted-aoe-dmg 0.0)
  (define disable-siege-count 0)
  (define has-gs? #f)
  (define (add-damage! amount)
    (set! untargeted-aoe-dmg (fl+ untargeted-aoe-dmg amount)))
  (for ([b (in-list buckets)])
    (define sym (sim-unit-profile-sym (sim-bucket-prof b)))
    (define cnt (exact->inexact (sim-bucket-count0 b)))
    (case sym
      [(medivac)
       (set! heal-hps (fl+ heal-hps (fl* cnt SIM-MEDIVAC-HEAL-HPS)))]
      [(shield-battery)
       (set! heal-hps (fl+ heal-hps (battery-bucket-sps b side-bldgs)))]
      [(ravager)
       (add-damage! (fl* cnt 60.0))] ; physics: Corrosive Bile
      [else
       ;; Count only future casts. Missing or depleted observations do not
       ;; establish a cast, and one charged caster cannot fund another.
       (for ([en (in-list (sim-bucket-energies b))])
         (case sym
           [(queen)
            (define casts (flfloor (fl/ en SIM-QUEEN-TRANSFUSE-COST)))
            (set! burst-pool (fl+ burst-pool (fl* casts SIM-QUEEN-TRANSFUSE-HP)))]
           [(sentry)
            (when (fl>= en (sc2-spell-energy 'guardian-shield)) (set! has-gs? #t))]
           [(high-templar)
            (when (fl>= en (sc2-spell-energy 'psi-storm)) (add-damage! 180.0))] ; physics: Storm on a cluster
           [(ghost)
            (when (fl>= en (sc2-spell-energy 'emp-round)) (add-damage! 160.0))] ; physics: EMP impulse
           [(infestor infestor-burrowed)
            (when (fl>= en (sc2-spell-energy 'fungal-growth)) (add-damage! 110.0))] ; physics: Fungal on a cluster
           [(viper)
            (define bomb (sc2-spell-energy 'parasitic-bomb))
            (define bomb? (and air-target? (fl>= en bomb)))
            (when bomb? (set! bomb-hits (+ 2 bomb-hits))) ; physics: estimate two clumped aircraft per Bomb
            (when (fl>= (if bomb? (fl- en bomb) en) (sc2-spell-energy 'abduct))
              (set! disable-siege-count (add1 disable-siege-count)))]
           [(raven)
            (when (fl>= en (sc2-spell-energy 'interference-matrix))
              (set! disable-siege-count (add1 disable-siege-count)))]))]))
  (values heal-hps burst-pool untargeted-aoe-dmg disable-siege-count has-gs? bomb-hits))

;; Buckets are ordered by value. Spend each estimated hit on a distinct
;; living aircraft. Ground units cannot absorb surplus Bomb damage.
(define (apply-bomb-hits! hits buckets hp damage)
  (when (> hits 0)
    (define per-unit (sc2-spell-base-damage 'parasitic-bomb))
    (for/fold ([left hits]) ([b (in-vector buckets)] [i (in-naturals)]
                             #:break (zero? left)
                             #:when (and (sim-bucket-flying? b) (fl> (flvector-ref hp i) 0.0)))
      (define n (min left (sim-bucket-count0 b)))
      (flvector-set! damage i (fl+ (flvector-ref damage i) (fl* per-unit (exact->inexact n))))
      (- left n))))

(define (precompute-engagement-tables a-buckets e-buckets
                                       a-upgs e-upgs
                                       choke-width
                                       ally-uphill-vision?
                                       on-creep?
                                       #:ally-units [ally-units '()]
                                       #:ally-buildings [ally-bldgs '()]
                                       #:enemy-units [enemy-units '()]
                                       #:enemy-buildings [enemy-bldgs '()])
  (define na (length a-buckets))
  (define ne (length e-buckets))
  (define a-vec (list->vector a-buckets))
  (define e-vec (list->vector e-buckets))

  (define a-ehp0 (make-flvector na 0.0))
  (define a-val  (make-flvector na 0.0))
  (define a-spd  (make-flvector na 0.0))
  (define a-spl  (make-flvector na 1.0))
  (define a-wvec (make-flvector na 0.0))
  (define a-avec (make-flvector na 0.0))

  (define e-ehp0 (make-flvector ne 0.0))
  (define e-val  (make-flvector ne 0.0))
  (define e-spd  (make-flvector ne 0.0))
  (define e-spl  (make-flvector ne 1.0))
  (define e-wvec (make-flvector ne 0.0))
  (define e-avec (make-flvector ne 0.0))

  (define a-tot-val0 0.0)
  (define e-tot-val0 0.0)
  (define a-gnd-cnt0 0.0)
  (define e-gnd-cnt0 0.0)

  (define (build-explicit-upg-map recs)
    (if (not (pair? recs))
        #f
        (let ([ht #f])
          (for ([r (in-list recs)])
            (define s (u-sym r))
            (unless (eq? s 'unknown)
              (define p (lookup-sim-unit-profile s))
              (define-values (rw ra) (unit-record-explicit-upgrades r p))
              (when (or (fl> rw 0.0) (fl> ra 0.0))
                (unless ht (set! ht (make-hasheq)))
                (define prev (hash-ref ht s #f))
                (hash-set! ht s (if prev
                                    (cons (flmax rw (car prev)) (flmax ra (cdr prev)))
                                    (cons rw ra))))))
          ht)))
  (define a-rec-upgs (build-explicit-upg-map ally-units))
  (define e-rec-upgs (build-explicit-upg-map enemy-units))

  (for ([i (in-range na)])
    (define b (vector-ref a-vec i))
    (define p (sim-bucket-prof b))
    (define psym (sim-unit-profile-sym p))
    (define fcnt (exact->inexact (sim-bucket-count0 b)))
    (define bio-hp (if (eq? psym 'bunker) (fl* fcnt SIM-BUNKER-LOADED-BIO-HP) 0.0))
    (define ehp (fl+ (sim-bucket-hp-tot0 b) (fl+ (sim-bucket-sh-tot0 b) bio-hp)))
    (define v (fl* fcnt (sim-unit-profile-value p)))
    (define-values (uw0 ua0) (upgrade-levels-for-unit p a-upgs))
    (define rec-pair (and a-rec-upgs (hash-ref a-rec-upgs psym #f)))
    (define uw (if rec-pair (flmax uw0 (car rec-pair)) uw0))
    (define ua (if rec-pair (flmax ua0 (cdr rec-pair)) ua0))
    (flvector-set! a-ehp0 i (flmax 1.0 ehp))
    (flvector-set! a-val  i v)
    (flvector-set! a-spd  i (effective-bucket-speed p a-upgs on-creep?))
    (flvector-set! a-wvec i uw)
    (flvector-set! a-avec i ua)
    (set! a-tot-val0 (fl+ a-tot-val0 v))
    (unless (sim-bucket-flying? b)
      (set! a-gnd-cnt0 (fl+ a-gnd-cnt0 fcnt))))

  ;; Target priority stays fixed across both rollouts and all attackers.
  (define e-armed (make-flvector ne 0.0))
  (define n-e-queens 0)
  (for ([j (in-range ne)])
    (define b (vector-ref e-vec j))
    (define p (sim-bucket-prof b))
    (define psym (sim-unit-profile-sym p))
    (define fcnt (exact->inexact (sim-bucket-count0 b)))
    (define bio-hp (if (eq? psym 'bunker) (fl* fcnt SIM-BUNKER-LOADED-BIO-HP) 0.0))
    (define ehp (fl+ (sim-bucket-hp-tot0 b) (fl+ (sim-bucket-sh-tot0 b) bio-hp)))
    (define v (fl* fcnt (sim-unit-profile-value p)))
    (define-values (uw0 ua0) (upgrade-levels-for-unit p e-upgs))
    (define rec-pair (and e-rec-upgs (hash-ref e-rec-upgs psym #f)))
    (define uw (if rec-pair (flmax uw0 (car rec-pair)) uw0))
    (define ua (if rec-pair (flmax ua0 (cdr rec-pair)) ua0))
    (when (or (fx> (sim-unit-profile-gnd-hits p) 0)
              (fx> (sim-unit-profile-air-hits p) 0)
              (eq? psym 'disruptor))
      (flvector-set! e-armed j 2000.0)) ; physics: A-move prioritizes armed targets
    (flvector-set! e-ehp0 j (flmax 1.0 ehp))
    (flvector-set! e-val  j v)
    (flvector-set! e-spd  j (effective-bucket-speed p e-upgs #f))
    (flvector-set! e-wvec j uw)
    (flvector-set! e-avec j ua)
    (set! e-tot-val0 (fl+ e-tot-val0 v))
    (when (eq? psym 'queen)
      (set! n-e-queens (+ n-e-queens (sim-bucket-count0 b))))
    (unless (sim-bucket-flying? b)
      (set! e-gnd-cnt0 (fl+ e-gnd-cnt0 fcnt))))

  (define ally-has-anti-queen-spell?
    (and (> n-e-queens 0)
         (for/or ([b (in-list a-buckets)])
           (case (sim-unit-profile-sym (sim-bucket-prof b))
             [(ghost)
              (for/or ([en (in-list (sim-bucket-energies b))])
                (fl>= en (sc2-spell-energy 'emp-round)))]
             [(high-templar)
              ;; Reserve Storm first. Feedback can use the remainder.
              (define storm (sc2-spell-energy 'psi-storm))
              (for/or ([en (in-list (sim-bucket-energies b))])
                (fl>= (if (fl>= en storm) (fl- en storm) en) (sc2-spell-energy 'feedback)))]
             [else #f]))))
  (define ready-queens
    (if (>= n-e-queens 8) ; pro-data: mass Queen sustain threshold
        (for*/sum ([b (in-list e-buckets)] #:when (eq? (sim-unit-profile-sym (sim-bucket-prof b)) 'queen)
                   [en (in-list (sim-bucket-energies b))] #:when (fl>= en SIM-QUEEN-TRANSFUSE-COST))
          1)
        0))
  (when (and (>= ready-queens 8) (not ally-has-anti-queen-spell?)) ; pro-data: mass Queens sustain via chained Transfuse
    (define queen-ehp-mult
      (fl+ 1.0 (fl* 0.65 (clamp-fl (fl/ (fl- (exact->inexact ready-queens) 6.0) 18.0) 0.0 1.0)))) ; physics: mass Queen EHP multiplier
    (for ([j (in-range ne)])
      (when (eq? (sim-unit-profile-sym (sim-bucket-prof (vector-ref e-vec j))) 'queen)
        (flvector-set! e-ehp0 j (fl* (flvector-ref e-ehp0 j) queen-ehp-mult)))))

  (define-values (a-heal-hps a-burst a-aoe-imp a-disables a-gs? a-bomb-hits)
    (forecast-spells a-buckets ally-units ally-bldgs (ormap sim-bucket-flying? e-buckets)))
  (define-values (e-heal-hps e-burst e-aoe-imp e-disables e-gs? e-bomb-hits)
    (forecast-spells e-buckets enemy-units enemy-bldgs (ormap sim-bucket-flying? a-buckets)))
  (void e-disables)

  (define eff-e-burst (if ally-has-anti-queen-spell? (fl* 0.25 e-burst) e-burst)) ; physics: EMP/Feedback drains Queen burst pool
  (when (and (fl> a-burst 0.0) (> na 0))
    (flvector-set! a-ehp0 0 (fl+ (flvector-ref a-ehp0 0) a-burst)))
  (when (and (fl> eff-e-burst 0.0) (> ne 0))
    (flvector-set! e-ehp0 0 (fl+ (flvector-ref e-ehp0 0) eff-e-burst)))

  (define a-density (clamp-fl (fl/ a-gnd-cnt0 28.0) 0.05 1.25)) ; physics: local ground hull packing
  (define e-density (clamp-fl (fl/ e-gnd-cnt0 28.0) 0.05 1.25)) ; physics: local enemy hull packing

  (for ([i (in-range na)])
    (flvector-set! a-spl i (splash-multiplier (sim-bucket-prof (vector-ref a-vec i)) e-density)))
  (for ([j (in-range ne)])
    (flvector-set! e-spl j (splash-multiplier (sim-bucket-prof (vector-ref e-vec j)) a-density)))

  (define n-pairs (max 1 (* na ne)))
  (define pair-dist0 (make-flvector n-pairs 0.0))
  (define ae-dps (make-flvector n-pairs 0.0))
  (define ae-rng (make-flvector n-pairs 0.0))
  (define ae-prd (make-flvector n-pairs 1.0))
  (define ea-dps (make-flvector n-pairs 0.0))
  (define ea-rng (make-flvector n-pairs 0.0))
  (define ea-prd (make-flvector n-pairs 1.0))
  ;; Only allocate alternate shots for a stronger short-range weapon.
  (define ae-close #f)
  (define ea-close #f)

  (for ([i (in-range na)])
    (define bi (vector-ref a-vec i))
    (define pi (sim-bucket-prof bi))
    (define bi-air? (sim-bucket-flying? bi))
    (define bi-undet? (sim-bucket-undetected? bi))
    (for ([j (in-range ne)])
      (define idx (+ (* i ne) j))
      (define bj (vector-ref e-vec j))
      (define pj (sim-bucket-prof bj))
      (define dx (fl- (sim-bucket-cx bi) (sim-bucket-cx bj)))
      (define dy (fl- (sim-bucket-cy bi) (sim-bucket-cy bj)))
      (define center-d (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))
      (define edge-d
        (flmax 0.1 (fl- center-d (fl* 0.5 (fl+ (sim-bucket-spread bi) (sim-bucket-spread bj))))))
      (flvector-set! pair-dist0 idx edge-d)

      (define uphill-blocked?
        (and (not bi-air?)
             (not (sim-bucket-flying? bj))
             (fl>= (fl- (sim-bucket-cz bj) (sim-bucket-cz bi)) SIM-HIGH-GROUND-DELTA-Z)
             (not ally-uphill-vision?)))
      (define cliff-reaper-deny-melee?
        (and (not bi-air?)
             (fl<= (sim-unit-profile-gnd-range pi) 1.5) ; physics: <= 1.5t ground melee weapon range
             (eq? (sim-unit-profile-sym pj) 'reaper)
             (fl>= (flabs (fl- (sim-bucket-cz bj) (sim-bucket-cz bi))) 1.4))) ; physics: >= 1.4z SC2 cliff step
      (unless (or uphill-blocked? (sim-bucket-undetected? bj))
        (define-values (ud urng uprd close)
          (bucket-weapons pi bj (flvector-ref a-wvec i) (flvector-ref e-avec j) e-gs? a-upgs))
        (define eff-ud
          (if cliff-reaper-deny-melee?
              (fl* 0.08 ud) ; physics: cliff-jumping Reaper denies melee contact across >= 1.4z cliff
              ud))
        (when close
          (unless ae-close (set! ae-close (make-vector n-pairs #f)))
          (vector-set! ae-close idx close))
        (flvector-set! ae-dps idx eff-ud)
        (flvector-set! ae-rng idx urng)
        (flvector-set! ae-prd idx uprd))

      (unless bi-undet?
        (define-values (ed erng eprd close)
          (bucket-weapons pj bi (flvector-ref e-wvec j) (flvector-ref a-avec i) a-gs? e-upgs))
        (when close
          (unless ea-close (set! ea-close (make-vector n-pairs #f)))
          (vector-set! ea-close idx close))
        (flvector-set! ea-dps idx ed)
        (flvector-set! ea-rng idx erng)
        (flvector-set! ea-prd idx eprd))))

  (define a-choke-cap (make-flvector na 9999.0))
  (when (fl< choke-width SIM-NARROW-CHOKE-MAX)
    (for ([i (in-range na)])
      (define bi (vector-ref a-vec i))
      (define pi (sim-bucket-prof bi))
      (define grng (sim-unit-profile-gnd-range pi))
      (when (and (not (sim-bucket-flying? bi))
                 (fl<= grng SIM-SHORT-RANGE-CHOKE-MAX))
        (define rad (flmax 0.35 (sim-unit-profile-radius pi)))
        (define ranks (clamp-fl (flceiling (fl/ (flmax 0.5 grng) 1.5)) 1.0 3.0))
        (flvector-set! a-choke-cap i (fl* (fl/ choke-width (fl* 2.0 rad)) ranks)))))

  (define ally-escape-speed
    (if (= na 0)
        3.15
        (let-values ([(ws wt)
                      (for/fold ([ws 0.0] [wt 0.0]) ([i (in-range na)])
                        (define sp (flvector-ref a-spd i))
                        (define v (flvector-ref a-val i))
                        (if (fl> sp 0.1)
                            (values (fl+ ws (fl* sp v)) (fl+ wt v))
                            (values ws wt)))])
          (if (fl> wt 0.0) (fl/ ws wt) 0.0))))

  ;; Translate commit starting separation to the engagement contact boundary (max_range + 1.5t)
  ;; while preserving exact front-to-back formation offsets and raw retreat separation.
  (define min-pair-d0
    (if (or (= na 0) (= ne 0))
        0.0
        (for/fold ([md 9999.0]) ([idx (in-range (* na ne))])
          (flmin md (flvector-ref pair-dist0 idx)))))
  (define distant-march? (fl> min-pair-d0 22.0)) ; physics: >22.0t cross-map march arrives as cohesive squad
  (define comp-dist (make-flvector n-pairs 0.0))
  (for ([i (in-range na)])
    (for ([j (in-range ne)])
      (define idx (+ (* i ne) j))
      (define raw-d (flvector-ref pair-dist0 idx))
      (define esym (sim-unit-profile-sym (sim-bucket-prof (vector-ref e-vec j))))
      (define max-depth-slack
        (if (memq esym '(siege-tank-sieged lurker lurker-burrowed lurker-mp-burrowed liberator-ag tempest carrier))
            12.0 ; physics: up to 12.0t back-row siege depth behind forward screeners
            3.5)) ; physics: 3.5t max arrival column depth
      (define cd
        (if distant-march?
            (fl+ min-pair-d0 (flmin max-depth-slack (flmax 0.0 (fl- raw-d min-pair-d0))))
            raw-d))
      (flvector-set! comp-dist idx cd)))
  ;; Detect un-mustered trickle or 10..15.5t poke-bleed deadzone exposure against enemy Tempests
  (define-values (e-tempest-cnt e-tempest-wx e-tempest-wy e-tempest-wsum)
    (for/fold ([tc 0] [twx 0.0] [twy 0.0] [tws 0.0]) ([j (in-range ne)])
      (define bj (vector-ref e-vec j))
      (if (eq? (sim-unit-profile-sym (sim-bucket-prof bj)) 'tempest)
          (let* ([cj (sim-bucket-count0 bj)]
                 [vj (flmax 1.0 (flvector-ref e-val j))])
            (values (+ tc cj)
                    (fl+ twx (fl* vj (sim-bucket-cx bj)))
                    (fl+ twy (fl* vj (sim-bucket-cy bj)))
                    (fl+ tws vj)))
          (values tc twx twy tws))))
  (define tempest-poke-bleed?
    (if (not (and (>= e-tempest-cnt 1) (> na 0) (fl> e-tempest-wsum 0.0)))
        #f
        (let* ([tcx (fl/ e-tempest-wx e-tempest-wsum)]
               [tcy (fl/ e-tempest-wy e-tempest-wsum)]
               [max-ally-aa-or-gnd-rng
                (for/fold ([mr 0.0]) ([i (in-range na)])
                  (define pi (sim-bucket-prof (vector-ref a-vec i)))
                  (flmax mr (flmax (sim-unit-profile-gnd-range pi) (sim-unit-profile-air-range pi))))]
               [cohesion-and-min-d
                (if (pair? ally-units)
                    (let ([u-ds
                           (for/fold ([acc '()]) ([u (in-list ally-units)])
                             (define s (u-sym u))
                             (define p (lookup-sim-unit-profile s))
                             (if (or (u-hallucination? u)
                                     (memq s '(scv probe drone observer overseer warp-prism medivac)))
                                 acc
                                 (let-values ([(ux uy) (u-xy u tcx tcy)])
                                   (define dx (fl- ux tcx))
                                   (define dy (fl- uy tcy))
                                   (define ud (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))
                                   (cons (cons ud (flmax 25.0 (sim-unit-profile-value p))) acc))))])
                      (if (null? u-ds)
                          (cons 1.0 999.0)
                          (let* ([vd (for/fold ([md 999.0]) ([pr (in-list u-ds)]) (flmin md (car pr)))]
                                 [tot-v (for/fold ([sv 0.0]) ([pr (in-list u-ds)]) (fl+ sv (cdr pr)))]
                                 [in-v (for/fold ([iv 0.0]) ([pr (in-list u-ds)])
                                         (if (fl<= (car pr) (fl+ vd 8.5)) ; physics: 8.5t cohesive dive wave depth behind vanguard
                                             (fl+ iv (cdr pr))
                                             iv))])
                            (cons (fl/ in-v (flmax 1.0 tot-v)) vd))))
                    (let* ([min-bd
                            (for/fold ([md 999.0]) ([i (in-range na)])
                              (define bi (vector-ref a-vec i))
                              (define dx (fl- (sim-bucket-cx bi) tcx))
                              (define dy (fl- (sim-bucket-cy bi) tcy))
                              (flmin md (flsqrt (fl+ (fl* dx dx) (fl* dy dy)))))]
                           [max-bd
                            (for/fold ([xd 0.0]) ([i (in-range na)])
                              (define bi (vector-ref a-vec i))
                              (define dx (fl- (sim-bucket-cx bi) tcx))
                              (define dy (fl- (sim-bucket-cy bi) tcy))
                              (flmax xd (flsqrt (fl+ (fl* dx dx) (fl* dy dy)))))]
                           [max-spr
                            (for/fold ([ms 0.0]) ([i (in-range na)])
                              (flmax ms (sim-bucket-spread (vector-ref a-vec i))))])
                      (cons (if (or (fl> (fl- max-bd min-bd) 8.5) (fl>= max-spr 5.0)) 0.55 1.0) ; physics: >8.5t band gap or >=5.0t spread signals trickle
                            min-bd)))]
               [coh-frac (car cohesion-and-min-d)]
               [min-td (cdr cohesion-and-min-d)]
               [in-poke-deadzone? (and (fl>= min-td 9.5) (fl<= min-td 15.8))]) ; physics: 9.5..15.8t Tempest free-shot poke deadzone
          (and (fl< max-ally-aa-or-gnd-rng 13.5) ; physics: shorter-range (<13.5t) chargers outranged by 14.0t Tempest
               (or (and (fl<= min-td 16.5) (fl< coh-frac 0.80)) ; pro-data: <80% cohort cohesion inside <=16.5t Tempest envelope trickles
                   (and in-poke-deadzone?
                        (fl> e-heal-hps 0.0) ; physics: Shield Battery / active sustain backing Tempest poke line
                        (or (fl< coh-frac 0.80)
                            (fl< a-tot-val0 (fl* 1.12 (flmax 1.0 e-tot-val0)))))))))) ; governor-param: <1.12x sub-parity poke into Battery-Tempest

  (define eff-commit-shift
    (if (or (= na 0) (= ne 0) (and tempest-poke-bleed? (not distant-march?)))
        0.0
        (flmax 0.0
               (for/fold ([ms 9999.0]) ([idx (in-range (* na ne))])
                 (define pr (flmax 6.0 (flmax (flvector-ref ae-rng idx) (flvector-ref ea-rng idx))))
                 (flmin ms (fl- (flvector-ref comp-dist idx) (fl+ pr 1.5))))))) ; physics: 1.5t pre-contact margin
  (define pair-dist-commit (make-flvector n-pairs 0.0))
  (for ([idx (in-range (* na ne))])
    (flvector-set! pair-dist-commit idx (flmax 0.1 (fl- (flvector-ref comp-dist idx) eff-commit-shift))))

  ;; W68-P0-2: Detect un-flanked frontal ground charge into entrenched Siege Tanks, burrowed Lurkers,
  ;; or Liberator-AG freedom zones without splash/siege-breaker advantage using exact circular
  ;; resultant length R around the entrenched siege centroid (R > 0.82 = narrow single-angle cone).
  (define-values (ent-cnt ent-val ent-wx ent-wy max-ent-rng)
    (for/fold ([ec 0] [ev 0.0] [wx 0.0] [wy 0.0] [mr 0.0]) ([j (in-range ne)])
      (define bj (vector-ref e-vec j))
      (define pj (sim-bucket-prof bj))
      (define sj (sim-unit-profile-sym pj))
      (if (memq sj '(siege-tank-sieged lurker-burrowed lurker-mp-burrowed liberator-ag))
          (let* ([cnt-j (sim-bucket-count0 bj)]
                 [vj (flvector-ref e-val j)]
                 [rj (cond
                       [(eq? sj 'siege-tank-sieged) 13.0] ; physics: 13.0t Siege Tank artillery range
                       [(eq? sj 'liberator-ag) 10.0]      ; physics: 10.0t Liberator Defender Mode zone envelope
                       [else (flmax 8.0 (effective-weapon-range pj #f e-upgs))])]) ; physics: 8.0..10.0t Lurker spine range
            (values (+ ec cnt-j)
                    (fl+ ev vj)
                    (fl+ wx (fl* vj (sim-bucket-cx bj)))
                    (fl+ wy (fl* vj (sim-bucket-cy bj)))
                    (flmax mr rj)))
          (values ec ev wx wy mr))))
  (define frontal-siege-charge?
    (if (not (and (or (>= ent-cnt 2) (fl>= ent-val 400.0)) ; pro-data: >=2 entrenched Tanks/Lurkers/Liberator-AGs
                  (> na 0)
                  (fl> ent-val 0.0)))
        #f
        (let* ([ent-cx (fl/ ent-wx ent-val)]
               [ent-cy (fl/ ent-wy ent-val)]
               [a-gnd-val
                (for/fold ([gv 0.0]) ([i (in-range na)])
                  (if (sim-bucket-flying? (vector-ref a-vec i)) gv (fl+ gv (flvector-ref a-val i))))]
               [a-siege-breaker-val
                (for/fold ([sv 0.0]) ([i (in-range na)])
                  (define si (sim-unit-profile-sym (sim-bucket-prof (vector-ref a-vec i))))
                  (if (memq si '(siege-tank-sieged siege-tank brood-lord tempest carrier battlecruiser
                                 disruptor colossus liberator liberator-ag banshee void-ray
                                 lurker-burrowed lurker-mp-burrowed high-templar viper raven))
                      (fl+ sv (flvector-ref a-val i))
                      sv))]
               ;; Circular resultant length R across attacking ground hulls around entrenched siege centroid
               [res-len
                (let-values ([(svx svy gn)
                              (if (pair? ally-units)
                                  (for/fold ([vx 0.0] [vy 0.0] [n 0]) ([u (in-list ally-units)])
                                    (define p (lookup-sim-unit-profile (u-sym u)))
                                    (if (or (u-hallucination? u) (sim-unit-profile-flying? p)
                                            (memq (u-sym u) '(scv probe drone)))
                                        (values vx vy n)
                                        (let-values ([(ux uy) (u-xy u ent-cx ent-cy)])
                                          (define dx (fl- ux ent-cx))
                                          (define dy (fl- uy ent-cy))
                                          (define dd (flmax 0.5 (flsqrt (fl+ (fl* dx dx) (fl* dy dy)))))
                                          (values (fl+ vx (fl/ dx dd)) (fl+ vy (fl/ dy dd)) (+ n 1)))))
                                  (for/fold ([vx 0.0] [vy 0.0] [n 0]) ([i (in-range na)])
                                    (define bi (vector-ref a-vec i))
                                    (if (sim-bucket-flying? bi)
                                        (values vx vy n)
                                        (let* ([dx (fl- (sim-bucket-cx bi) ent-cx)]
                                               [dy (fl- (sim-bucket-cy bi) ent-cy)]
                                               [dd (flmax 0.5 (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))]
                                               [ci (sim-bucket-count0 bi)]
                                               [cfl (exact->inexact ci)])
                                          (values (fl+ vx (fl* cfl (fl/ dx dd)))
                                                  (fl+ vy (fl* cfl (fl/ dy dd)))
                                                  (+ n ci))))))])
                  (if (>= gn 2)
                      (fl/ (flsqrt (fl+ (fl* svx svx) (fl* svy svy))) (exact->inexact gn))
                      1.0))])
          (and (fl>= a-gnd-val (fl* 0.50 (flmax 1.0 a-tot-val0))) ; physics: >=50% ground attacking force
               (fl> res-len 0.82) ; physics: circular resultant length R > 0.82 confirms narrow single-angle frontal charge (not multi-angle flank)
               (fl< a-siege-breaker-val (fl* 0.25 (flmax 1.0 a-tot-val0))) ; governor-param: <25% long-range siege-breaker/splash share
               (<= a-disables 0) ; physics: 0 Viper/Raven siege disables
               (fl< a-aoe-imp 180.0))))) ; physics: <180 AoE spell impulse (no Storm/Fungal/multi-Bile splash advantage)

  (vector na ne a-vec e-vec
          a-ehp0 a-val a-spd a-spl a-choke-cap a-tot-val0
          e-ehp0 e-val e-spd e-spl e-tot-val0
          pair-dist0 ae-dps ae-rng ea-dps ea-rng
          a-heal-hps a-aoe-imp a-disables
          e-heal-hps e-aoe-imp ally-escape-speed
          pair-dist-commit ae-prd ea-prd
          frontal-siege-charge? max-ent-rng tempest-poke-bleed?
          a-bomb-hits e-bomb-hits ae-close ea-close e-armed))

(define (ground-melee-bucket? b)
  (define p (sim-bucket-prof b))
  (and (not (sim-bucket-flying? b))
       (fx> (sim-unit-profile-gnd-hits p) 0)
       (fl<= (sim-unit-profile-gnd-range p) 1.8))) ; physics: melee contact range

;; The distance matrix moves an entire row or column at once. When two
;; melee fronts meet, stop at reach so the rest of the step cannot also
;; put a slower back line in reach.
(define (melee-advance movement d reach)
  (flmin movement (flmax 0.0 (fl- d reach))))

;; Estimate the target disk from its spread and combined footprint.
;; Each attacker occupies twice its angular half-width on the perimeter.
;; A closing group gets the near semicircle on its first hit. Once in
;; contact, allow a surround. A group already in range may start wrapped.
(define (contact-count n attacker target reach closing?)
  (define r (sim-unit-profile-radius (sim-bucket-prof attacker)))
  (cond
    [(or (fl<= n 1.0) (fl<= r 0.0) (not (ground-melee-bucket? attacker))
         (not (ground-melee-bucket? target))) n]
    [else
     (define tr (sim-unit-profile-radius (sim-bucket-prof target)))
     (define target-radius
       (flmax (sim-bucket-spread target)
              (fl* tr (flsqrt (exact->inexact (sim-bucket-count0 target))))))
     (define ring (fl+ reach (fl+ target-radius r)))
     (define half-angle (flasin (fl/ r ring)))
     (define arc (if closing? (fl* 0.5 pi) pi))
     ;; Include exact fits despite rounding and always admit the first attacker.
     (flmin n (flmax 1.0 (flfloor (fl+ 1e-9 (fl/ arc half-angle)))))]))

(define (run-rollout-trajectory mode pre)
  (define na        (vector-ref pre 0))
  (define ne        (vector-ref pre 1))
  (define a-vec     (vector-ref pre 2))
  (define e-vec     (vector-ref pre 3))
  (define a-ehp0    (vector-ref pre 4))
  (define a-val     (vector-ref pre 5))
  (define a-spd     (vector-ref pre 6))
  (define a-spl     (vector-ref pre 7))
  (define a-ccap    (vector-ref pre 8))
  (define a-tot-val0 (vector-ref pre 9))
  (define e-ehp0    (vector-ref pre 10))
  (define e-val     (vector-ref pre 11))
  (define e-spd     (vector-ref pre 12))
  (define e-spl     (vector-ref pre 13))
  (define e-tot-val0 (vector-ref pre 14))
  (define initial-dist (if (eq? mode 'commit) (vector-ref pre 26) (vector-ref pre 15)))
  (define pair-dist (flvector-copy initial-dist))
  (define ae-dps    (vector-ref pre 16))
  (define ae-rng    (vector-ref pre 17))
  (define ea-dps    (vector-ref pre 18))
  (define ea-rng    (vector-ref pre 19))
  (define a-heal-hps (vector-ref pre 20))
  (define a-aoe-imp  (vector-ref pre 21))
  (define a-disables (vector-ref pre 22))
  (define e-heal-hps (vector-ref pre 23))
  (define e-aoe-imp  (vector-ref pre 24))
  (define ally-escape-speed (vector-ref pre 25))
  (define ae-prd    (vector-ref pre 27))
  (define ea-prd    (vector-ref pre 28))
  (define frontal-siege-charge? (vector-ref pre 29))
  (define max-ent-rng (vector-ref pre 30))
  (define tempest-poke-bleed? (vector-ref pre 31))
  (define a-bomb-hits (vector-ref pre 32))
  (define e-bomb-hits (vector-ref pre 33))
  (define ae-close (vector-ref pre 34))
  (define ea-close (vector-ref pre 35))
  (define e-armed (vector-ref pre 36))

  (define a-ehp (flvector-copy a-ehp0))
  (define e-ehp (flvector-copy e-ehp0))
  (define commit? (eq? mode 'commit))
  (define a-next-fire-t (make-flvector (max 1 na) 0.0))
  (define e-next-fire-t (make-flvector (max 1 ne) 0.0))
  (for ([i (in-range na)])
    (define si (sim-unit-profile-sym (sim-bucket-prof (vector-ref a-vec i))))
    (cond
      [(eq? si 'widow-mine) (flvector-set! a-next-fire-t i (if commit? 2.0 999.0))] ; physics: 2.0s Widow Mine burrow delay
      [(eq? si 'lurker)     (flvector-set! a-next-fire-t i (if commit? 1.0 999.0))] ; physics: 1.0s Lurker burrow delay
      [else (void)]))
  (for ([j (in-range ne)])
    (define sj (sim-unit-profile-sym (sim-bucket-prof (vector-ref e-vec j))))
    (cond
      [(eq? sj 'widow-mine) (flvector-set! e-next-fire-t j (if commit? 2.0 999.0))]
      [(eq? sj 'lurker)     (flvector-set! e-next-fire-t j (if commit? 1.0 999.0))]
      [else (void)]))

  (define e-disabled (make-flvector (max 1 ne) 0.0))
  (when (and commit? (> a-disables 0) (> ne 0))
    (define rem a-disables)
    (for ([j (in-range ne)] #:when (> rem 0))
      (define bj (vector-ref e-vec j))
      (define sj (sim-unit-profile-sym (sim-bucket-prof bj)))
      (when (memq sj '(siege-tank-sieged colossus lurker-burrowed lurker-mp-burrowed liberator-ag tempest carrier brood-lord battlecruiser thor thor-ap))
        (define cnt-j (sim-bucket-count0 bj))
        (define dis-cnt (min rem cnt-j))
        (flvector-set! e-disabled j (fl/ (exact->inexact dis-cnt) (exact->inexact (max 1 cnt-j))))
        (set! rem (- rem dis-cnt)))))

  (define bucket-fired-vec (make-vector (max 1 na) #f))
  (define ally-lost-pre-first-shot 0.0)

  (define dmg-to-e (make-flvector (max 1 ne) 0.0))
  (define dmg-to-a (make-flvector (max 1 na) 0.0))
  ;; When both fronts close to melee, test reach at the same instant.
  ;; Otherwise moving first gives the opponent a free half-second of damage.
  (define pending-close
    (and commit? (for/and ([b (in-vector e-vec)]) (ground-melee-bucket? b))
         (for/or ([b (in-vector a-vec)]) (ground-melee-bucket? b))
         (make-flvector na 0.0)))
  (define enemy-first-hit? (and pending-close (make-vector ne #t)))
  (define support-caught? #f)
  (define (close-row! i distance)
    (define row (* i ne))
    (for ([j (in-range ne)])
      (define idx (+ row j))
      (flvector-set! pair-dist idx (flmax 0.1 (fl- (flvector-ref pair-dist idx) distance)))))

  (for ([step (in-range SIM-STEPS)])
    (define t-elapsed (fl* (exact->inexact step) SIM-STEP-DT-SEC))
    (for ([j (in-range ne)]) (flvector-set! dmg-to-e j 0.0))
    (for ([i (in-range na)]) (flvector-set! dmg-to-a i 0.0))

    ;; 1. Friendly buckets act (unboxed flvector lookups only)
    (when commit?
      (for ([i (in-range na)])
        (define ehp-i (flvector-ref a-ehp i))
        (when (fl> ehp-i 0.0)
          (define bi (vector-ref a-vec i))
          (define sym-i (sim-unit-profile-sym (sim-bucket-prof bi)))
          (define alive-frac (clamp-fl (fl/ ehp-i (flvector-ref a-ehp0 i)) 0.0 1.0))
          (define n-alive (fl* (exact->inexact (sim-bucket-count0 bi)) alive-frac))
          (define row (* i ne))
          (define best-j -1)
          (define best-score -1e9)
          (define best-dps 0.0)
          (define best-rng 0.0)
          (define best-prd 1.0)
          (for ([j (in-range ne)])
            (when (fl> (flvector-ref e-ehp j) 0.0)
              (define idx (+ row j))
              (define base-dps (flvector-ref ae-dps idx))
              (when (fl> base-dps 0.0)
                (define d (flvector-ref pair-dist idx))
                (define close (closer-weapon ae-close idx d))
                (define u-dps (if close (flvector-ref close 0) base-dps))
                (define u-rng (if close (flvector-ref close 1) (flvector-ref ae-rng idx)))
                (define sc (fl+ (flvector-ref e-armed j)
                                (fl+ (if (fl<= d u-rng) 1000.0 (fl* -20.0 (fl- d u-rng))) u-dps)))
                (when (fl> sc best-score)
                  (set! best-j j)
                  (set! best-score sc)
                  (set! best-dps u-dps)
                  (set! best-rng u-rng)
                  (set! best-prd (if close (flvector-ref close 2) (flvector-ref ae-prd idx)))))))
          (when (>= best-j 0)
            (define d (flvector-ref pair-dist (+ row best-j)))
            (cond
              [(fl<= d best-rng)
               (define eff-n (flmin n-alive (flvector-ref a-ccap i)))
               (define spl (flvector-ref a-spl i))
                (cond
                  [(eq? sym-i 'baneling)
                   (vector-set! bucket-fired-vec i #t)
                   (define frontal-bane-mult (if frontal-siege-charge? 0.85 1.0)) ; physics: frontal Banelings detonate prematurely in Tank/Lurker kill zone
                   (define det-dmg (fl* eff-n (fl* 35.0 (fl* spl frontal-bane-mult)))) ; physics: Baneling splash burst
                   (flvector-set! dmg-to-e best-j (fl+ (flvector-ref dmg-to-e best-j) det-dmg))
                   (flvector-set! dmg-to-a i (fl+ (flvector-ref dmg-to-a i) ehp-i))]
                  [(memq sym-i '(siege-tank-sieged lurker-burrowed lurker-mp-burrowed lurker
                                 widow-mine-burrowed widow-mine tempest disruptor))
                   (define nxt (flvector-ref a-next-fire-t i))
                   (when (fl>= (fl+ t-elapsed 1e-6) nxt)
                     (vector-set! bucket-fired-vec i #t)
                     (define shot-dmg
                       (cond
                         [(memq sym-i '(widow-mine widow-mine-burrowed)) 125.0] ; physics: Sentinel Missile 125 single shot
                         [(eq? sym-i 'lurker) (fl* best-dps 1.875)] ; physics: unamortize 0.80x/1.50s Lurker spine shot
                         [else (fl* best-dps best-prd)]))
                     (define volley-dmg (fl* eff-n (fl* shot-dmg spl)))
                     (flvector-set! dmg-to-e best-j (fl+ (flvector-ref dmg-to-e best-j) volley-dmg))
                     (flvector-set! a-next-fire-t i
                                    (if (fl> (fl- t-elapsed nxt) SIM-STEP-DT-SEC)
                                        (fl+ t-elapsed best-prd)
                                        (fl+ nxt best-prd))))]
                  [else
                   (define striking
                     (if pending-close
                         (contact-count eff-n bi (vector-ref e-vec best-j) best-rng
                                        (and (not (vector-ref bucket-fired-vec i))
                                             (fl> (flvector-ref initial-dist (+ row best-j)) best-rng)))
                         eff-n))
                   (vector-set! bucket-fired-vec i #t)
                   (define frontal-surf-mult
                     (cond
                       [(and tempest-poke-bleed? (fl<= best-rng 9.5)) ; physics: <=9.5t fragmented/poking chargers dribbling into 14.0t Tempest
                        0.80] ; physics: 0.80x piecemeal trickle firing-surface loss into Tempest focus-fire
                       [(and frontal-siege-charge? (not (sim-bucket-flying? bi)) (fl<= best-rng 7.0))
                        0.88] ; physics: single-angle frontal column firing-surface congestion into entrenched siege zone
                       [else 1.0]))
                   (define step-dmg (fl* striking (fl* best-dps (fl* spl (fl* frontal-surf-mult SIM-STEP-DT-SEC)))))
                   (flvector-set! dmg-to-e best-j (fl+ (flvector-ref dmg-to-e best-j) step-dmg))])]
               [else
                (define frontal-close-mult
                  (cond
                    [(and tempest-poke-bleed? (fl<= best-rng 9.5) (fl<= d 16.5)) ; physics: <=16.5t Tempest poke-bleed deadzone
                     0.82] ; physics: staggered poke-kite closing bleed under 14.0t Kinetic Overload volleys
                    [(and frontal-siege-charge?
                          (not (sim-bucket-flying? bi))
                          (fl<= best-rng 7.0) ; physics: <=7.0t short-range ground charger funneling through siege zone
                          (fl<= d (fl+ max-ent-rng 1.5))) ; physics: inside entrenched Tank/Lurker/Liberator fire envelope
                     0.88] ; physics: frontal body-blocking/pathing slowdown under entrenched artillery/zone fire
                    [else 1.0]))
                (define step-close (fl* (flvector-ref a-spd i) (fl* frontal-close-mult SIM-STEP-DT-SEC)))
                (if pending-close
                    (flvector-set! pending-close i
                                   (if (ground-melee-bucket? bi)
                                       (melee-advance step-close d best-rng)
                                       step-close))
                    (close-row! i step-close))]))))
      (when (and (= step 1) (> ne 0))
        (apply-bomb-hits! a-bomb-hits e-vec e-ehp dmg-to-e)
        (when (fl> a-aoe-imp 0.0)
          (flvector-set! dmg-to-e 0 (fl+ (flvector-ref dmg-to-e 0) a-aoe-imp)))))

    ;; 2. Enemy buckets act (unboxed flvector lookups only)
    (define enemy-siege-anchor-alive?
      (and commit?
           (for/or ([k (in-range ne)])
             (and (fl> (flvector-ref e-ehp k) 0.0)
                  (memq (sim-unit-profile-sym (sim-bucket-prof (vector-ref e-vec k)))
                        '(siege-tank-sieged lurker-burrowed lurker-mp-burrowed liberator-ag
                          planetary-fortress bunker photon-cannon tempest))))))
    (for ([j (in-range ne)])
      (define ehp-j (flvector-ref e-ehp j))
      (when (fl> ehp-j 0.0)
        (define bj (vector-ref e-vec j))
        (define sym-j (sim-unit-profile-sym (sim-bucket-prof bj)))
        (define dis-frac (flvector-ref e-disabled j))
        (define alive-frac (clamp-fl (fl/ ehp-j (flvector-ref e-ehp0 j)) 0.0 1.0))
        (define n-alive (fl* (fl- 1.0 dis-frac)
                             (fl* (exact->inexact (sim-bucket-count0 bj)) alive-frac)))
        (when (fl> n-alive 0.01)
          (define best-i -1)
          (define best-score -1e9)
          (define best-dps 0.0)
          (define best-rng 0.0)
          (define best-prd 1.0)
          (for ([i (in-range na)])
            (when (fl> (flvector-ref a-ehp i) 0.0)
              (define idx (+ (* i ne) j))
              (define base-dps (flvector-ref ea-dps idx))
              (when (fl> base-dps 0.0)
                (define d (flvector-ref pair-dist idx))
                (define close (closer-weapon ea-close idx d))
                (define u-dps (if close (flvector-ref close 0) base-dps))
                (define u-rng (if close (flvector-ref close 1) (flvector-ref ea-rng idx)))
                (define sc (fl+ (if (fl<= d u-rng) 1000.0 (fl* -20.0 (fl- d u-rng))) u-dps))
                (when (fl> sc best-score)
                  (set! best-i i)
                  (set! best-score sc)
                  (set! best-dps u-dps)
                  (set! best-rng u-rng)
                  (set! best-prd (if close (flvector-ref close 2) (flvector-ref ea-prd idx)))))))
          (when (>= best-i 0)
            (define idx (+ (* best-i ne) j))
            (define d (flvector-ref pair-dist idx))
            (define tank-deadzone?
              (and (eq? sym-j 'siege-tank-sieged) (fl< d 2.0))) ; physics: SC2 Siege Tank 2.0t minimum range deadzone
            (cond
              [(and (fl<= d best-rng) (not tank-deadzone?))
               (when (and (not commit?) (not support-caught?)
                          (ground-melee-bucket? bj)
                          (fl> (flvector-ref e-spd j) (flvector-ref a-spd best-i))
                          (fl> (flvector-ref a-spd best-i) 0.0)
                          (not (sim-bucket-flying? (vector-ref a-vec best-i)))
                          (fl> (flvector-ref ae-rng idx) 1.8)) ; physics: mobile ranged support
                 (set! support-caught? #t))
               (define base-spl (flvector-ref e-spl j))
               (define spl
                 (cond
                   [(and commit? tempest-poke-bleed? (eq? sym-j 'tempest))
                    (fl* base-spl 1.22)] ; physics: 1.22x Tempest Kinetic Overload focus-snipe concentration on trickling/poking targets
                   [(and commit?
                         frontal-siege-charge?
                         (memq sym-j '(siege-tank-sieged lurker-burrowed lurker-mp-burrowed)))
                    (flmin 5.0 (fl* base-spl 1.18))] ; physics: 1.18x frontal-column clumping amplification for Siege Tank / Lurker splash
                   [else base-spl]))
               (cond
                 [(eq? sym-j 'baneling)
                  (define det-dmg (fl* n-alive (fl* 35.0 spl)))
                  (flvector-set! dmg-to-a best-i (fl+ (flvector-ref dmg-to-a best-i) det-dmg))
                  (flvector-set! dmg-to-e j (fl+ (flvector-ref dmg-to-e j) ehp-j))]
                 [(memq sym-j '(siege-tank-sieged lurker-burrowed lurker-mp-burrowed lurker
                                widow-mine-burrowed widow-mine tempest disruptor))
                  (define nxt (flvector-ref e-next-fire-t j))
                  (when (fl>= (fl+ t-elapsed 1e-6) nxt)
                    (define shot-dmg
                      (cond
                        [(memq sym-j '(widow-mine widow-mine-burrowed)) 125.0] ; physics: 125 Sentinel Missile single shot
                        [(eq? sym-j 'lurker) (fl* best-dps 1.875)] ; physics: unamortize 0.80x/1.50s Lurker spine shot
                        [else (fl* best-dps best-prd)]))
                    (define volley-dmg (fl* n-alive (fl* shot-dmg spl)))
                    (flvector-set! dmg-to-a best-i (fl+ (flvector-ref dmg-to-a best-i) volley-dmg))
                    (flvector-set! e-next-fire-t j
                                   (if (fl> (fl- t-elapsed nxt) SIM-STEP-DT-SEC)
                                       (fl+ t-elapsed best-prd)
                                       (fl+ nxt best-prd))))]
                 [else
                  (define lib-zone-mult
                    (if (and commit? frontal-siege-charge? (eq? sym-j 'liberator-ag))
                        1.30 ; physics: 1.30x overlapping Liberator Defender Mode freedom-zone kill-funnel amplification
                        1.0))
                  (define striking
                    (if enemy-first-hit?
                        (contact-count n-alive bj (vector-ref a-vec best-i) best-rng
                                       (and (vector-ref enemy-first-hit? j)
                                            (fl> (flvector-ref initial-dist idx) best-rng)))
                        n-alive))
                  (when enemy-first-hit? (vector-set! enemy-first-hit? j #f))
                  (define step-dmg (fl* striking (fl* best-dps (fl* spl (fl* lib-zone-mult SIM-STEP-DT-SEC)))))
                  (flvector-set! dmg-to-a best-i (fl+ (flvector-ref dmg-to-a best-i) step-dmg))])]
              [commit?
               (define guard-screener?
                 (and enemy-siege-anchor-alive?
                      (memq sym-j '(marine marauder hellbat zealot stalker hydralisk))
                      (fl> d (flvector-ref ae-rng idx)) ; physics: screener holds guard line only while outside allied fire
                      (for/or ([k (in-range ne)])
                        (and (fl> (flvector-ref e-ehp k) 0.0)
                             (memq (sim-unit-profile-sym (sim-bucket-prof (vector-ref e-vec k)))
                                   '(siege-tank-sieged lurker-burrowed lurker-mp-burrowed liberator-ag
                                     planetary-fortress bunker photon-cannon))
                             (let* ([ak-idx (+ (* best-i ne) k)]
                                    [d-ak (flvector-ref pair-dist ak-idx)])
                               (and (fl<= d (fl+ d-ak 1.0)) ; physics: screener stands at or ahead of siege anchor
                                    (fl> d-ak (flvector-ref ae-rng ak-idx)))))))) ; physics: step in if anchor is exposed
               (unless guard-screener?
                 (define advance (fl* (flvector-ref e-spd j) SIM-STEP-DT-SEC))
                 (define step-close
                   (if (and pending-close (ground-melee-bucket? (vector-ref a-vec best-i)))
                       (melee-advance advance d best-rng)
                       advance))
                 (for ([i (in-range na)])
                   (define k (+ (* i ne) j))
                   (flvector-set! pair-dist k (flmax 0.1 (fl- (flvector-ref pair-dist k) step-close)))))]
              [else (void)])))))

    (when pending-close
      (for ([i (in-range na)])
        (define movement (flvector-ref pending-close i))
        (when (fl> movement 0.0)
          (close-row! i movement)
          (flvector-set! pending-close i 0.0))))
    (when (and (= step 1) (or (fl> e-aoe-imp 0.0) (> e-bomb-hits 0)) (> na 0))
      (define any-close?
        (for/or ([i (in-range na)] #:when (fl> (flvector-ref a-ehp i) 0.0))
          (define row (* i ne))
          (for/or ([j (in-range ne)] #:when (fl> (flvector-ref e-ehp j) 0.0))
            (fl<= (flvector-ref pair-dist (+ row j)) 10.5)))) ; physics: Storm/EMP/Nova cast envelope
      (when any-close?
        (apply-bomb-hits! e-bomb-hits a-vec a-ehp dmg-to-a)
        (flvector-set! dmg-to-a 0 (fl+ (flvector-ref dmg-to-a 0) e-aoe-imp))))

    ;; 3. Under Retreat mode, separation grows by escape velocity delta (accounting for turnaround under artillery)
    (unless commit?
      (for ([j (in-range ne)])
        (define espd (flvector-ref e-spd j))
        (define ground-melee? (ground-melee-bucket? (vector-ref e-vec j)))
        (for ([i (in-range na)])
          (define aspd (flvector-ref a-spd i))
          (define k (+ (* i ne) j))
          (define erng-k (flvector-ref ea-rng k))
          (define pi (sim-bucket-prof (vector-ref a-vec i)))
          (define ally-melee-in-pursuit?
            (and (fl<= (sim-unit-profile-gnd-range pi) 1.8) ; physics: <=1.8t melee/Baneling contact range
                 (fl< erng-k 9.0) ; physics: short-range mobile pursuit (not stationary artillery)
                 (fl> espd 0.5)
                 (fl<= (flvector-ref pair-dist k) (fl+ erng-k 1.5))))
          (define in-artillery?
            (and (fl>= erng-k 9.0) ; physics: >= 9.0t siege/capital artillery envelope
                 (fl<= (flvector-ref pair-dist k) erng-k)))
          (define eff-open
            (cond
              [(fl<= aspd 0.05) (fl- 0.0 (fl* 0.5 espd))]
              ;; A faster melee pursuer closes on the slower member of a
              ;; retreating formation even if its escort can match the chase.
              ;; Use this pair's speeds and let the existing rollout bound
              ;; how many swings can land after contact.
              [(and ground-melee? (fl> espd aspd)
                    (not (sim-bucket-flying? (vector-ref a-vec i)))
                    (fl> (flvector-ref ea-dps k) 0.0))
               (fl- aspd espd)]
              [ally-melee-in-pursuit?
               (if (= step 0)
                   0.0 ; physics: melee turn-around inside ranged fire
                   (flmax 0.0 (fl- aspd (fl* 0.95 espd))))] ; physics: exact pursuit closing differential
              [(= step 0) ; physics: 0.5s initial turn/congestion transient
               (flmax 0.35 (fl- (fl* 0.55 ally-escape-speed) (fl* 0.55 espd)))]
              [in-artillery?
               (flmax 0.45 (fl- (fl* 0.80 ally-escape-speed) (fl* 0.55 espd)))] ; physics: congested retreat speed out of splash zone
              [else (flmax 0.45 (fl- ally-escape-speed (fl* 0.55 espd)))]))
          (flvector-set! pair-dist k (flmax 0.1 (fl+ (flvector-ref pair-dist k) (fl* eff-open SIM-STEP-DT-SEC)))))))

    ;; 4. Apply damage & active healing simultaneously at end of step
    (define a-heal-step (fl* a-heal-hps SIM-STEP-DT-SEC))
    (define e-heal-step (fl* e-heal-hps SIM-STEP-DT-SEC))
    (for ([i (in-range na)])
      (define cur (flvector-ref a-ehp i))
      (when (fl> cur 0.0)
        (define ehp0-i (flvector-ref a-ehp0 i))
        (define frac-before (clamp-fl (fl/ cur ehp0-i) 0.0 1.0))
        (define raw-next (fl- cur (flvector-ref dmg-to-a i)))
        (define healed
          (if (and (fl> raw-next 0.0) (fl> a-heal-step 0.0))
              (let ([give (flmin a-heal-step (flmax 0.0 (fl- ehp0-i raw-next)))])
                (set! a-heal-step (fl- a-heal-step give))
                (fl+ raw-next give))
              raw-next))
        (define new-ehp (flmax 0.0 healed))
        (flvector-set! a-ehp i new-ehp)
        (unless (or (vector-ref bucket-fired-vec i)
                    (eq? (sim-unit-profile-sym (sim-bucket-prof (vector-ref a-vec i))) 'baneling))
          (define frac-after (clamp-fl (fl/ new-ehp ehp0-i) 0.0 1.0))
          (set! ally-lost-pre-first-shot
                (fl+ ally-lost-pre-first-shot
                     (flmax 0.0 (fl* (flvector-ref a-val i) (fl- frac-before frac-after))))))))
    (for ([j (in-range ne)])
      (define cur (flvector-ref e-ehp j))
      (when (fl> cur 0.0)
        (define raw-next (fl- cur (flvector-ref dmg-to-e j)))
        (define healed
          (if (and (fl> raw-next 0.0) (fl> e-heal-step 0.0))
              (let ([give (flmin e-heal-step (flmax 0.0 (fl- (flvector-ref e-ehp0 j) raw-next)))])
                (set! e-heal-step (fl- e-heal-step give))
                (fl+ raw-next give))
              raw-next))
        (flvector-set! e-ehp j (flmax 0.0 healed)))))

  (define a-surv-val
    (for/fold ([s 0.0]) ([i (in-range na)])
      (fl+ s (fl* (flvector-ref a-val i)
                  (clamp-fl (fl/ (flvector-ref a-ehp i) (flvector-ref a-ehp0 i)) 0.0 1.0)))))
  (define e-surv-val
    (for/fold ([s 0.0]) ([j (in-range ne)])
      (fl+ s (fl* (flvector-ref e-val j)
                  (clamp-fl (fl/ (flvector-ref e-ehp j) (flvector-ref e-ehp0 j)) 0.0 1.0)))))
  (define a-lost (flmax 0.0 (fl- a-tot-val0 a-surv-val)))
  (define e-killed (flmax 0.0 (fl- e-tot-val0 e-surv-val)))
  (values a-tot-val0 e-tot-val0 a-surv-val a-lost e-killed ally-lost-pre-first-shot support-caught?))

;; -----------------------------------------------------------------------------
;; 6. Public Entry Points
;; -----------------------------------------------------------------------------

(define (build-fog-reserve-buckets fog-val enemy-race fx fy [fz 8.0])
  (define fv (to-fl fog-val 0.0))
  (cond
    [(fl< fv 50.0) '()] ; governor-param: minimum non-trivial unseen defender value
    [else
     (define mix
       (case enemy-race
         [(Terran terran)   '((cyclone . 0.45) (marauder . 0.30) (marine . 0.25))] ; pro-data: unit-value-balanced Terran defender mix
         [(Zerg zerg)       '((roach . 0.55) (ravager . 0.25) (hydralisk . 0.20))] ; pro-data: unit-value-balanced Zerg defender mix
         [(Protoss protoss) '((stalker . 0.55) (zealot . 0.25) (adept . 0.20))]    ; pro-data: unit-value-balanced Protoss defender mix
         [else              '((stalker . 0.55) (roach . 0.45))]))
     (for/fold ([acc '()] #:result (reverse acc)) ([pr (in-list mix)])
       (define sym (car pr))
       (define share (cdr pr))
       (define prof (lookup-sim-unit-profile sym))
       (define uval (flmax 25.0 (sim-unit-profile-value prof)))
       (define cnt (max 1 (exact-round (fl/ (fl* share fv) uval))))
       (define fcnt (exact->inexact cnt))
       (define hp-tot (fl* fcnt (sim-unit-profile-max-hp prof)))
       (define sh-tot (fl* fcnt (sim-unit-profile-max-shield prof)))
       (define spread (flmax (sim-unit-profile-radius prof) (fl* 0.55 (flsqrt fcnt)))) ; physics: 2D formation spread
       (cons (sim-bucket prof cnt hp-tot sh-tot fx fy fz spread
                         (sim-unit-profile-flying? prof) #f '() 0 1.0 0.0)
             acc))]))

(define (compute-enemy-conflict-locus enemy-units enemy-buildings eval-x eval-y)
  (define asx 0.0)
  (define asy 0.0)
  (define an 0)
  (define tsx 0.0)
  (define tsy 0.0)
  (define tn 0)
  (define (scan! rec is-bldg?)
    (unless (u-hallucination? rec)
      (define s (u-sym rec))
      (unless (or (eq? s 'unknown)
                  (hash-ref NON-COMBAT-SKIP-SYMS s #f)
                  (memq s '(scv probe drone)))
        (define-values (ex ey) (u-xy rec 88.0 88.0)) ; physics: 88.0 map-center fallback
        (set! tsx (fl+ tsx ex))
        (set! tsy (fl+ tsy ey))
        (set! tn (+ tn 1))
        (define armed-or-tac?
          (if is-bldg?
              (memq s '(bunker missile-turret planetary-fortress auto-turret
                        photon-cannon shield-battery spine-crawler spore-crawler
                        nydus-worm nydus-canal pylon-overcharged))
              (let ([p (lookup-sim-unit-profile s)])
                (or (fx> (sim-unit-profile-gnd-hits p) 0)
                    (fx> (sim-unit-profile-air-hits p) 0)
                    (memq s '(medivac high-templar ghost ravager disruptor
                              viper infestor infestor-burrowed raven sentry queen
                              widow-mine-burrowed swarm-host swarm-host-mp swarm-host-burrowed
                              nydus-worm nydus-canal))))))
        (when armed-or-tac?
          (set! asx (fl+ asx ex))
          (set! asy (fl+ asy ey))
          (set! an (+ an 1))))))
  (for ([e (in-list enemy-units)]) (scan! e #f))
  (for ([b (in-list enemy-buildings)]) (scan! b #t))
  (cond
    [(> an 0)
     (values (fl/ asx (exact->inexact an)) (fl/ asy (exact->inexact an)) tn)]
    [(> tn 0)
     (values (fl/ tsx (exact->inexact tn)) (fl/ tsy (exact->inexact tn)) tn)]
    [else
     (values (to-fl (or eval-x 160.0) 160.0) ; physics: 160.0 default enemy-corner fallback
             (to-fl (or eval-y 160.0) 160.0)
             0)]))

(define (vanguard-fallback-cluster xs ys vs armed-vec any-armed? n)
  (define best-i 0)
  (define best-v -1.0)
  (define r2 (fl* 18.0 18.0)) ; physics: 18.0t cohesive pre-march staging cluster radius
  (for ([i (in-range n)])
    (when (or (not any-armed?) (vector-ref armed-vec i))
      (define xi (flvector-ref xs i))
      (define yi (flvector-ref ys i))
      (define cv
        (for/fold ([sv 0.0]) ([j (in-range n)])
          (if (or (not any-armed?) (vector-ref armed-vec j))
              (let ([dx (fl- xi (flvector-ref xs j))]
                    [dy (fl- yi (flvector-ref ys j))])
                (if (fl<= (fl+ (fl* dx dx) (fl* dy dy)) r2)
                    (fl+ sv (flvector-ref vs j))
                    sv))
              sv)))
      (when (fl> cv best-v)
        (set! best-v cv)
        (set! best-i i))))
  (values (flvector-ref xs best-i) (flvector-ref ys best-i)))

(define (vanguard-medoid-from-vecs xs ys ds vs armed-vec any-armed? n)
  (cond
    [(= n 0) (values 32.0 32.0 0)] ; physics: default home-corner fallback
    [else
     (define d-min 99999.0)
     (define tot-val 0.0)
     (for ([i (in-range n)])
       (when (or (not any-armed?) (vector-ref armed-vec i))
         (define di (flvector-ref ds i))
         (when (fl< di d-min) (set! d-min di))
         (set! tot-val (fl+ tot-val (flvector-ref vs i)))))
     (define front-cut (fl+ d-min 14.0)) ; physics: 14.0t cohesive forward vanguard depth envelope
     (define front-val 0.0)
     (for ([i (in-range n)])
       (when (and (or (not any-armed?) (vector-ref armed-vec i))
                  (fl<= (flvector-ref ds i) front-cut))
         (set! front-val (fl+ front-val (flvector-ref vs i)))))
     (define use-front?
       (or (fl<= d-min 30.0) ; physics: <= 30.0t active front-line contact horizon
           (fl>= front-val (fl* 0.25 (flmax 1.0 tot-val))))) ; governor-param: >= 25% vanguard mass share
     (define-values (cx cy)
       (if use-front?
           (let ([wx 0.0] [wy 0.0] [wsum 0.0])
             (for ([i (in-range n)])
               (when (and (or (not any-armed?) (vector-ref armed-vec i))
                          (fl<= (flvector-ref ds i) front-cut))
                 (define w (flvector-ref vs i))
                 (set! wx (fl+ wx (fl* w (flvector-ref xs i))))
                 (set! wy (fl+ wy (fl* w (flvector-ref ys i))))
                 (set! wsum (fl+ wsum w))))
             (if (fl> wsum 0.0)
                 (values (fl/ wx wsum) (fl/ wy wsum))
                 (values (flvector-ref xs 0) (flvector-ref ys 0))))
           (vanguard-fallback-cluster xs ys vs armed-vec any-armed? n)))
     (define med-x cx)
     (define med-y cy)
     (define best-d2 1e18)
     (for ([i (in-range n)])
       (when (and (or (not any-armed?) (vector-ref armed-vec i))
                  (or (not use-front?) (fl<= (flvector-ref ds i) front-cut)))
         (define dx (fl- (flvector-ref xs i) cx))
         (define dy (fl- (flvector-ref ys i) cy))
         (define d2 (fl+ (fl* dx dx) (fl* dy dy)))
         (when (fl< d2 best-d2)
           (set! best-d2 d2)
           (set! med-x (flvector-ref xs i))
           (set! med-y (flvector-ref ys i)))))
     (values med-x med-y n)]))

(define (compute-allied-vanguard-medoid ally-units ref-ex ref-ey include-workers?)
  (define cap (length ally-units))
  (cond
    [(= cap 0) (values 32.0 32.0 0)] ; physics: default home-corner fallback
    [else
     (define xs (make-flvector cap 0.0))
     (define ys (make-flvector cap 0.0))
     (define ds (make-flvector cap 0.0))
     (define vs (make-flvector cap 0.0))
     (define armed-vec (make-vector cap #f))
     (define n 0)
     (define any-armed? #f)
     (for ([a (in-list ally-units)])
       (unless (u-hallucination? a)
         (define s (u-sym a))
         (unless (or (eq? s 'unknown)
                     (hash-ref NON-COMBAT-SKIP-SYMS s #f)
                     (and (not include-workers?) (memq s '(scv probe drone))))
           (define-values (ax ay) (u-xy a 32.0 32.0)) ; physics: 32.0 default home fallback
           (define p (lookup-sim-unit-profile s))
           (define arm?
             (or (fx> (sim-unit-profile-gnd-hits p) 0)
                 (fx> (sim-unit-profile-air-hits p) 0)
                 (memq s '(medivac high-templar ghost ravager disruptor
                           viper infestor infestor-burrowed raven sentry queen
                           widow-mine-burrowed swarm-host swarm-host-mp swarm-host-burrowed))))
           (define dx (fl- ax ref-ex))
           (define dy (fl- ay ref-ey))
           (flvector-set! xs n ax)
           (flvector-set! ys n ay)
           (flvector-set! ds n (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))
           (flvector-set! vs n (flmax 15.0 (sim-unit-profile-value p))) ; physics: 15.0 min value weight
           (vector-set! armed-vec n arm?)
           (when arm? (set! any-armed? #t))
           (set! n (+ n 1)))))
     (vanguard-medoid-from-vecs xs ys ds vs armed-vec any-armed? n)]))

(define (negative-trade-slope-breakoff? ally-lost-4s enemy-lost-4s local-parity
                                        #:defending-home? [defending-home? #f])
  (define al (to-fl ally-lost-4s 0.0))
  (define el (to-fl enemy-lost-4s 0.0))
  (define lp (to-fl local-parity 1.0))
  (and (not defending-home?)
       (fl>= al 150.0) ; governor-param: >= 150.0 meaningful 4.0s combat loss floor
       (fl> al (fl* 1.55 (flmax 0.0 el))) ; pro-data: > 1.55x allied/enemy loss slope over 4.0s (90f)
       (fl< lp 0.80))) ; pro-data: < 0.80 local parity breakoff threshold

(define (simulate-squad-engagement ally-units enemy-units
                                   #:revealed-tags [revealed-tags #hasheqv()]
                                   #:ally-buildings [ally-buildings '()]
                                   #:enemy-buildings [enemy-buildings '()]
                                   #:ally-upgrades [ally-upgrades '()]
                                   #:enemy-upgrades [enemy-upgrades '()]
                                   #:chokes [chokes '()]
                                   #:choke-width [choke-width #f]
                                   #:allow-orbital-scan? [allow-orbital-scan? #f]
                                   #:has-uphill-vision? [has-uphill-vision? 'auto]
                                   #:on-creep? [on-creep? #f]
                                   #:posture [posture 'macro-expand]
                                   #:timing-commit? [timing-commit? #f]
                                   #:maxed-supply? [maxed-supply? #f]
                                   #:supply-used [supply-used 0]
                                   #:include-ally-workers? [include-ally-workers? #f]
                                   #:can-reinforce? [can-reinforce? #t]
                                   #:fog-reserve-val [fog-reserve-val 0.0]
                                   #:fog-upper-reserve-val [fog-upper-reserve-val #f]
                                   #:fog-staleness [fog-staleness 0.0]
                                   #:owm [owm #f]
                                   #:off-base-push? [off-base-push? #f]
                                   #:snowball-closeout? [snowball-closeout? #f]
                                   #:recent-ally-lost-4s [recent-ally-lost-4s 0.0]
                                   #:recent-enemy-lost-4s [recent-enemy-lost-4s 0.0]
                                   #:fog-sigma [fog-sigma 0.0]
                                   #:neural-risk-weight [neural-risk-weight #f]
                                   #:enemy-race [enemy-race 'Unknown]
                                   #:eval-x [eval-x #f]
                                   #:eval-y [eval-y #f]
                                   #:defending-last-th? [defending-last-th? #f])
  ;; Compute conflict locus from armed/tactical enemy cluster & forward allied vanguard medoid
  (define-values (emx emy ecnt)
    (compute-enemy-conflict-locus enemy-units enemy-buildings eval-x eval-y))
  (define-values (amx amy acnt)
    (compute-allied-vanguard-medoid ally-units emx emy include-ally-workers?))
  (define eff-fog-val (to-fl fog-reserve-val 0.0))
  (define eff-fog-stale (clamp-fl (to-fl fog-staleness 0.20) 0.0 1.0)) ; governor-param: [0.0, 1.0] fog staleness prior
  (define owm-sig-raw
    (if owm (to-fl (owm-epistemic-fog-uncertainty owm #:fog-staleness eff-fog-stale) 0.0) 0.0))
  (define eff-fog-sigma
    (clamp-fl (flmax (to-fl fog-sigma 0.0) owm-sig-raw) 0.0 1.0))
  (define eff-p80-risk
    (if (real? neural-risk-weight)
        (clamp-fl (to-fl neural-risk-weight 0.65) 0.50 1.0) ; governor-param: >=0.50 neutral P80 quantile floor for fog overhang
        0.65)) ; governor-param: default P80 push-initiation risk weight
  (define owm-p80-raw
    (if owm
        (to-fl (owm-upper-quantile-fog-army-value owm
                                                  #:sigma-fog eff-fog-sigma
                                                  #:risk-weight eff-p80-risk
                                                  #:fog-staleness eff-fog-stale)
               0.0)
        0.0))
  (define fog-stale-w
    (clamp-fl (flmax 0.35 (flmax eff-fog-stale (fl* 0.75 eff-fog-sigma))) 0.0 1.0)) ; governor-param: fog staleness / epistemic overhang weight
  (define precheck-p80-val
    (cond
      [(or snowball-closeout? (not off-base-push?)) 0.0]
      [(real? fog-upper-reserve-val) (flmax 0.0 (to-fl fog-upper-reserve-val 0.0))]
      [(fl> owm-p80-raw 0.0) (fl* fog-stale-w owm-p80-raw)]
      [else 0.0]))
  (cond
    [(and (= ecnt 0) (fl< (flmax eff-fog-val precheck-p80-val) 50.0))
     (sim-verdict 0.0 0.0 9.99 1.0 0.0 SIM-DEFAULT-STANDOFF-TILES #f 'commit 0)]
    [(= acnt 0)
     (sim-verdict -500.0 0.0 0.0 0.0 1.0 16.0 #f 'retreat 0)]
    [else
     ;; Check detector reach once, and only for a side facing stealth.
     (define ally-has-det?
       (delay (side-has-detection-near? ally-units ally-buildings emx emy allow-orbital-scan?)))
     (define enemy-has-det?
       (delay (side-has-detection-near? enemy-units enemy-buildings amx amy #f)))

     ;; Ally static defense only participates if located within engagement range of enemy centroid
     (define local-ally-bldgs
       (filter (lambda (b)
                 (let-values ([(bx by) (u-xy b amx amy)])
                   (define dx (fl- bx emx))
                   (define dy (fl- by emy))
                   (fl<= (fl+ (fl* dx dx) (fl* dy dy))
                         (fl* 20.0 20.0)))) ; physics: 20.0t static defense participation radius
               ally-buildings))
     (define a-buckets
       (build-side-buckets ally-units local-ally-bldgs amx amy enemy-has-det? revealed-tags include-ally-workers?
                           SIM-ENGAGE-HORIZON-TILES
                           #:ref-enemy-xy (cons emx emy)
                           #:side-upgrades ally-upgrades))
     (define real-e-buckets
       (build-side-buckets enemy-units enemy-buildings emx emy ally-has-det? revealed-tags #f
                           SIM-ATTACK-RAY-HORIZON-TILES
                           #:enemy-side? #t
                           #:side-upgrades enemy-upgrades))
     (define-values (fog-fx fog-fy)
       (if (> ecnt 0)
           (let* ([dx (fl- emx amx)]
                  [dy (fl- emy amy)]
                  [d (flmax 1.0 (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))])
             (values (fl+ emx (fl* 1.5 (fl/ dx d))) ; physics: 1.5t fog reserve behind visible vanguard
                     (fl+ emy (fl* 1.5 (fl/ dy d)))))
           (values emx emy)))
     (define fog-fz
       (cond
         [(pair? real-e-buckets) (sim-bucket-cz (car real-e-buckets))]
         [(pair? a-buckets) (sim-bucket-cz (car a-buckets))]
         [else 8.0])) ; physics: match local ground plane so fog buckets never invent high-ground blindness
     (define fog-buckets (build-fog-reserve-buckets eff-fog-val enemy-race fog-fx fog-fy fog-fz))
     (define raw-e-buckets (append real-e-buckets fog-buckets))
     (define e-buckets
       (if (> (length raw-e-buckets) SIM-MAX-BUCKETS)
           (take raw-e-buckets SIM-MAX-BUCKETS)
           raw-e-buckets))

     (cond
       [(null? e-buckets)
        (define a-val-only
          (for/fold ([av 0.0]) ([ab (in-list a-buckets)])
            (fl+ av (fl* (exact->inexact (sim-bucket-count0 ab))
                         (sim-unit-profile-value (sim-bucket-prof ab))))))
        (define p80-empty-ratio
          (if (fl> precheck-p80-val 0.0)
              (flmin 9.99 (fl/ a-val-only (flmax 1.0 precheck-p80-val)))
              9.99))
        (if (and off-base-push?
                 (not snowball-closeout?)
                 (not maxed-supply?)
                 (not (eq? posture 'cheese-commit))
                 (pair? a-buckets)
                 (fl>= precheck-p80-val 150.0) ; governor-param: >= 150.0 unseen P80 fog overhang
                 (fl< p80-empty-ratio 0.85)) ; pro-data: < 0.85x P80 fog parity push-initiation block
            (attach-sim-verdict-cvar!
             (sim-verdict 0.0 0.0 p80-empty-ratio 1.0 0.0 SIM-DEFAULT-STANDOFF-TILES #f 'standoff 0)
             (fl- a-val-only precheck-p80-val)
             (clamp-fl p80-empty-ratio 0.0 1.0)
             p80-empty-ratio
             0.0) ; No visible enemy screen to break through.
            (sim-verdict 0.0 0.0 9.99 1.0 0.0 SIM-DEFAULT-STANDOFF-TILES #f 'commit 0))]
       [(null? a-buckets)
        (sim-verdict -300.0 0.0 0.0 0.0 1.0 16.0 #f 'retreat 0)]
       [else
        (define ally-ths
          (filter (lambda (b)
                    (memq (u-sym b) '(command-center orbital-command planetary-fortress
                                      nexus hatchery lair hive)))
                  ally-buildings))
        (define eff-last-th?
          (or (and (boolean? defending-last-th?) defending-last-th?)
              (and (= (length ally-ths) 1)
                   (let-values ([(bx by) (u-xy (car ally-ths) amx amy)])
                     (define dx (fl- amx bx))
                     (define dy (fl- amy by))
                     (fl<= (fl+ (fl* dx dx) (fl* dy dy)) (fl* 16.0 16.0)))))) ; physics: <= 16.0t last TownHall defense
        (define max-enemy-rng
          (for/fold ([mr 0.0]) ([eb (in-list e-buckets)])
            (define ep (sim-bucket-prof eb))
            (define d-rng (if (eq? (sim-unit-profile-sym ep) 'disruptor) 11.0 0.0)) ; physics: 11.0t Purification Nova range
            (flmax mr (flmax d-rng
                             (flmax (effective-weapon-range ep #f enemy-upgrades)
                                    (effective-weapon-range ep #t enemy-upgrades))))))
        ;; Count enemy capital-air, static-defense & entrenched multi-siege threat mass across visible + fog buckets
        (define-values (cap-air-cnt cap-air-val siege-cnt wm-cnt static-def-cnt has-pf? max-standoff-threat-rng)
          (for/fold ([cc 0] [cv 0.0] [sc 0] [wc 0] [sdc 0] [pf? #f] [msr max-enemy-rng]) ([eb (in-list e-buckets)])
            (define ep (sim-bucket-prof eb))
            (define esym (sim-unit-profile-sym ep))
            (define cnt (sim-bucket-count0 eb))
            (define bval (fl* (exact->inexact cnt) (sim-unit-profile-value ep)))
            (define is-cap? (not (not (memq esym '(tempest carrier battlecruiser brood-lord mothership)))))
            (define is-siege?
              (not (not (memq esym '(siege-tank-sieged planetary-fortress photon-cannon bunker spine-crawler
                                     lurker-burrowed colossus liberator-ag disruptor)))))
            (define is-sdef?
              (not (not (memq esym '(photon-cannon shield-battery bunker planetary-fortress
                                     spine-crawler spore-crawler missile-turret pylon-overcharged)))))
            (define is-wm? (not (not (memq esym '(widow-mine widow-mine-burrowed)))))
            (define spec-rng
              (cond
                [(eq? esym 'tempest) 14.0] ; physics: 14.0t Tempest Kinetic Overload air range
                [(eq? esym 'siege-tank-sieged) 13.0] ; physics: 13.0t Sieged Tank artillery range
                [(eq? esym 'carrier) 12.5] ; physics: 12.5t Carrier Interceptor leash envelope
                [(eq? esym 'disruptor) 11.0] ; physics: 11.0t Purification Nova range
                [(memq esym '(brood-lord liberator-ag battlecruiser)) 10.0] ; physics: 10.0t Brood Lord / Liberator-AG / Yamato range
                [else 0.0]))
            (values (if is-cap? (+ cc cnt) cc)
                    (if is-cap? (fl+ cv bval) cv)
                    (if is-siege? (+ sc cnt) sc)
                    (if is-wm? (+ wc cnt) wc)
                    (if is-sdef? (+ sdc cnt) sdc)
                    (or pf? (eq? esym 'planetary-fortress))
                    (flmax msr spec-rng))))
        (define mass-cap-or-siege?
          (or (>= cap-air-cnt 4) ; pro-data: >= 4 capital ships form long-range poke/focus ball
              (fl>= cap-air-val 1400.0) ; pro-data: >= 1400 resource capital-air fleet
              (>= siege-cnt 4))) ; pro-data: >= 4 entrenched siege structures/units
        (define fortified-turtle?
          (or mass-cap-or-siege?
              (>= static-def-cnt 2) ; pro-data: >= 2 static defenses / Shield Batteries form fortified position
              (and (>= static-def-cnt 1) (>= (+ siege-cnt cap-air-cnt) 2)) ; pro-data: static defense + >=2 siege/capital anchors
              has-pf?)) ; physics: Planetary Fortress 1500-HP 3-armor splash fortification
        ;; Critical-Mass Standoff Law: stage strictly outside max_enemy_weapon_range + 4.5..5.0t
        ;; (>= 18.5..19.0t vs range-14 Tempests, >= 17.5..18.0t vs range-13 Sieged Tanks) so enemy gets zero free pokes!
        (define has-enemy-tempest?
          (for/or ([eb (in-list e-buckets)])
            (eq? (sim-unit-profile-sym (sim-bucket-prof eb)) 'tempest)))
        (define standoff-r
          (cond
            [mass-cap-or-siege?
             (flmax 18.0 (fl+ max-standoff-threat-rng 5.0))] ; physics: >= max_rng + 5.0t (>=19.0t vs Tempest, >=18.0t vs Tank)
            [has-enemy-tempest?
             (flmax SIM-LONG-RANGE-STANDOFF-TILES (fl+ max-standoff-threat-rng 2.5))] ; physics: >=16.5t safe muster clearance outside 14.0t Tempest Kinetic Overload
            [(fl>= max-enemy-rng 9.0) ; physics: >= 9.0t long-range siege/capital artillery envelope
             (flmax SIM-LONG-RANGE-STANDOFF-TILES (fl+ max-enemy-rng 4.5))] ; physics: >= max_rng + 4.5t outside 10-14t Tempest/Tank range + spread
            [else
             (flmax SIM-DEFAULT-STANDOFF-TILES (fl+ max-enemy-rng SIM-STANDOFF-BUFFER-TILES))]))

        ;; Priority enemy tag: (threat_or_spawn_val + 0.4 * unit_val) / max(0.18, ehp_frac)
        (define best-pri-tag
          (for/fold ([btag 0] [bsc -1.0] #:result btag) ([eb (in-list e-buckets)])
            (cond
              [(sim-bucket-undetected? eb) (values btag bsc)]
              [else
               (define ep (sim-bucket-prof eb))
               (define esym (sim-unit-profile-sym ep))
               (define dps0 (flmax (if (fx> (sim-unit-profile-gnd-hits ep) 0)
                                       (fl/ (fl* (exact->inexact (sim-unit-profile-gnd-hits ep))
                                                 (sim-unit-profile-gnd-base ep))
                                            (sim-unit-profile-gnd-period ep))
                                       0.0)
                                   (if (fx> (sim-unit-profile-air-hits ep) 0)
                                       (fl/ (fl* (exact->inexact (sim-unit-profile-air-hits ep))
                                                 (sim-unit-profile-air-base ep))
                                            (sim-unit-profile-air-period ep))
                                       0.0)))
               (define spawn-or-tac-val
                 (cond
                   [(memq esym '(nydus-worm nydus-canal)) 480.0] ; governor-param: Nydus Worm infinite-reinforcement conduit priority
                   [(eq? esym 'pylon-overcharged) 240.0] ; governor-param: overcharged Pylon defensive battery priority
                   [(memq esym '(warp-prism warp-prism-phasing medivac)) 220.0] ; governor-param: drop/sustain force-multiplier priority
                   [(memq esym '(high-templar viper infestor ghost raven disruptor)) 260.0] ; governor-param: high-impact spellcaster priority
                   [(hash-ref CREEP-TUMOR-SYMS esym #f) 90.0] ; governor-param: safe detected Creep Tumor cleanup
                   [else 0.0]))
               (define threat-val
                 (flmax spawn-or-tac-val
                        (fl* 12.0 (fl* dps0 (splash-multiplier ep 0.35))))) ; physics: 12.0s combat horizon DPS-to-value scale
               (define ehp-frac (sim-bucket-min-ehp-frac eb))
               (define sc
                 (fl/ (fl+ threat-val (fl* 0.40 (sim-unit-profile-value ep))) ; governor-param: 0.40 unit-value finish weight
                      (flmax 0.18 ehp-frac))) ; physics: 1 / max(0.18, ehp_frac) hyperbolic finish-off urgency
               (if (and (> (sim-bucket-rep-tag eb) 0) (fl> sc bsc))
                   (values (sim-bucket-rep-tag eb) sc)
                   (values btag bsc))])))

        ;; Check uphill vision availability automatically if 'auto (only ground enemies create SC2 high-ground cliff fog!)
        (define max-ez
          (for/fold ([mz -999.0]) ([eb (in-list e-buckets)] #:when (not (sim-bucket-flying? eb)))
            (flmax mz (sim-bucket-cz eb))))
        (define uphill-vis?
          (cond
            [(boolean? has-uphill-vision?) has-uphill-vision?]
            [(fl< max-ez -900.0) #t]
            [else
             (or allow-orbital-scan?
                 (for/or ([ab (in-list a-buckets)])
                   (or (sim-bucket-flying? ab)
                       (fl>= (sim-bucket-cz ab) (fl- max-ez 0.5))))
                 (for/or ([u (in-list ally-units)])
                   (define p (lookup-sim-unit-profile (u-sym u)))
                   (sim-unit-profile-flying? p)))]))

        (define eff-choke (resolve-local-choke-width amx amy emx emy chokes choke-width))

        (define pre
          (precompute-engagement-tables a-buckets e-buckets
                                        ally-upgrades enemy-upgrades
                                        eff-choke uphill-vis? on-creep?
                                        #:ally-units ally-units
                                        #:ally-buildings local-ally-bldgs
                                        #:enemy-units enemy-units
                                        #:enemy-buildings enemy-buildings))
        (define-values (a-val0 e-val0 a-surv-c0 a-lost-c0 e-kill-c0 pre-shot-lost _caught-c)
          (run-rollout-trajectory 'commit pre))
        (define-values (_av0 _ev0 a-surv-r a-lost-r e-kill-r _psl support-caught?)
          (run-rollout-trajectory 'retreat pre))
        (void _av0 _ev0 e-kill-r _psl)

        (define commit-net-exp (fl- e-kill-c0 a-lost-c0))
        (define retreat-net (fl- 0.0 a-lost-r))
        (define trade-ratio-exp
          (cond
            [(and (fl<= a-lost-c0 1.0) (fl> e-kill-c0 0.0)) 9.99]
            [(fl<= a-lost-c0 1.0) 1.0]
            [else (flmin 9.99 (fl/ e-kill-c0 a-lost-c0))]))
        (define surv-frac-exp (clamp-fl (fl/ a-surv-c0 (flmax 1.0 a-val0)) 0.0 1.0))

        ;; Two-point stochastic combat rollout: evaluate downside tail / CVaR at upper-quantile P80 fog draw
        (define sig-fl eff-fog-sigma)
        (define vis-e-val0
          (for/fold ([vv 0.0]) ([eb (in-list real-e-buckets)])
            (fl+ vv (fl* (exact->inexact (sim-bucket-count0 eb))
                         (sim-unit-profile-value (sim-bucket-prof eb))))))
        (define explicit-p80-fog
          (cond
            [(real? fog-upper-reserve-val)
             (flmax eff-fog-val (to-fl fog-upper-reserve-val 0.0))]
            [(fl> owm-p80-raw 0.0)
             (define p80-overhang (flmax 0.0 (fl- owm-p80-raw (fl+ vis-e-val0 eff-fog-val))))
             (fl+ eff-fog-val (fl* fog-stale-w p80-overhang))]
            [else -1.0]))
        (define-values (cvar-net cvar-trade cvar-surv e-kill-c e-val-eff tail-e-val tail-fog-used)
          (cond
            [(or (fl>= explicit-p80-fog 50.0)
                 (and (fl>= eff-fog-val 50.0) (fl> sig-fl 0.02))) ; physics: >=50.0 unseen fog reserve with P80 overhang or positive epistemic sigma
             (define upper-fog-val
               (if (fl>= explicit-p80-fog 0.0)
                   explicit-p80-fog
                   (fl+ (fl* eff-fog-val (fl+ 1.0 (fl* 0.75 sig-fl))) ; governor-param: 0.75 * sigma proportional fog tail
                        (fl* 200.0 sig-fl)))) ; governor-param: +200 * sigma unseen unit spawn quantum
             (define upper-fog-b (build-fog-reserve-buckets upper-fog-val enemy-race fog-fx fog-fy fog-fz))
             (define raw-tail-eb (append real-e-buckets upper-fog-b))
             (define tail-eb
               (if (> (length raw-tail-eb) SIM-MAX-BUCKETS)
                   (take raw-tail-eb SIM-MAX-BUCKETS)
                   raw-tail-eb))
             (define pre-tail
               (precompute-engagement-tables a-buckets tail-eb
                                             ally-upgrades enemy-upgrades
                                             eff-choke uphill-vis? on-creep?
                                             #:ally-units ally-units
                                             #:ally-buildings local-ally-bldgs
                                             #:enemy-units enemy-units
                                             #:enemy-buildings enemy-buildings))
             (define-values (_avt evt a-surv-t a-lost-t e-kill-t _pslt _caught-t)
               (run-rollout-trajectory 'commit pre-tail))
             (void _avt _pslt)
             (define tr-t
               (cond
                 [(and (fl<= a-lost-t 1.0) (fl> e-kill-t 0.0)) 9.99]
                 [(fl<= a-lost-t 1.0) 1.0]
                 [else (flmin 9.99 (fl/ e-kill-t a-lost-t))]))
             (values (fl- e-kill-t a-lost-t)
                     tr-t
                     (clamp-fl (fl/ a-surv-t (flmax 1.0 a-val0)) 0.0 1.0)
                     e-kill-c0
                     (flmax e-val0 (fl* 0.50 (fl+ e-val0 evt))) ; physics: blended expected/tail enemy value
                     evt
                     upper-fog-val)]
            [else
             (values commit-net-exp trade-ratio-exp surv-frac-exp e-kill-c0 e-val0 e-val0 eff-fog-val)]))
        (void e-val-eff)

        ;; Neural -> Stochastic alignment via continuous `lambda_risk(d)`:
        ;; Upper-quantile CVaR moments (`cvar-net`, `cvar-surv`, `cvar-trade`) feed the Goal-Activation
        ;; Cortex (`Stochastic -> Neural`), while `lambda_risk(d)` smoothly modulates `req-ratio` over
        ;; `[0.95, 1.22]` (`Neural -> Stochastic`) without double-counting `eff-fog-val` overhang!
        (define has-neural-lam? (real? neural-risk-weight))
        (define lam-fl
          (if has-neural-lam?
              (clamp-fl (to-fl neural-risk-weight 0.65) 0.10 1.0) ; governor-param: [0.10, 1.0] neural risk-aversion clamp
              0.85)) ; governor-param: 0.85 baseline risk weight
        (define commit-net commit-net-exp)
        (define trade-ratio trade-ratio-exp)
        (define surv-frac surv-frac-exp)
        (define escape-frac (clamp-fl (fl/ a-surv-r (flmax 1.0 a-val0)) 0.0 1.0))
        (define first-loss-frac (clamp-fl (fl/ pre-shot-lost (flmax 1.0 a-val0)) 0.0 1.0))

        ;; Stealth block detection
        (define undetected-threat?
          (and (for/or ([eb (in-list e-buckets)])
                 (define ep (sim-bucket-prof eb))
                 (and (sim-bucket-undetected? eb)
                      (or (fx> (sim-unit-profile-gnd-hits ep) 0)
                          (fx> (sim-unit-profile-air-hits ep) 0)
                          (eq? (sim-unit-profile-sym ep) 'widow-mine-burrowed))))
               (not (force ally-has-det?))))

        ;; Compute both clearance tests in one pass over visible pairs.
        (define-values (in-danger-ring? min-enemy-weapon-margin)
          (for*/fold ([danger? #f] [margin 999.0])
                     ([eb (in-list real-e-buckets)] [ab (in-list a-buckets)])
            (define ep (sim-bucket-prof eb))
            (define erng (forecast-weapon-range ep (sim-bucket-prof ab) enemy-upgrades))
            (cond
              [(fl<= erng 0.0) (values danger? margin)]
              [else
               (define dx (fl- (sim-bucket-cx ab) (sim-bucket-cx eb)))
               (define dy (fl- (sim-bucket-cy ab) (sim-bucket-cy eb)))
               (define d (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))
               (define ring
                 (cond
                   [(eq? (sim-unit-profile-sym ep) 'tempest) 16.5] ; physics: Kinetic Overload plus approach
                   [(fl>= erng 9.0) (fl+ erng 2.0)] ; physics: artillery fire plus two tiles
                   [else (fl+ erng 0.5)])) ; physics: close weapon buffer
               (values (or danger? (fl<= d ring)) (flmin margin (fl- d erng)))])))

        ;; Mobile pursuit check: whether a predominantly mobile enemy force can close onto us within 18.0t
        (define ally-esc-spd0 (vector-ref pre 25))
        (define (can-pursue-ally? ep)
          (define espd (sim-unit-profile-speed ep))
          (and (fl> espd 0.5) ; physics: mobile combat unit speed > 0.5 tps
               (or (fl> espd 2.75) ; physics: > 2.75 tps mobile pursuit hull (excludes <=2.62 slow capital/Queen anchors)
                   (fl>= espd (fl- ally-esc-spd0 0.25))))) ; physics: matches retreating squad escape speed
        (define mobile-e-val
          (for/fold ([mv 0.0]) ([eb (in-list e-buckets)])
            (define ep (sim-bucket-prof eb))
            (if (can-pursue-ally? ep)
                (fl+ mv (fl* (exact->inexact (sim-bucket-count0 eb))
                             (flmax 25.0 (sim-unit-profile-value ep))))
                mv)))
        (define total-e-presence
          (for/fold ([tv 0.0]) ([eb (in-list e-buckets)])
            (define ep (sim-bucket-prof eb))
            (fl+ tv (fl* (exact->inexact (sim-bucket-count0 eb))
                         (flmax 25.0 (sim-unit-profile-value ep))))))
        (define min-mobile-enemy-dist
          (for/fold ([md 999.0]) ([eb (in-list e-buckets)])
            (define ep (sim-bucket-prof eb))
            (if (can-pursue-ally? ep)
                (for/fold ([md2 md]) ([ab (in-list a-buckets)])
                  (define dx (fl- (sim-bucket-cx ab) (sim-bucket-cx eb)))
                  (define dy (fl- (sim-bucket-cy ab) (sim-bucket-cy eb)))
                  (flmin md2 (flsqrt (fl+ (fl* dx dx) (fl* dy dy)))))
                md)))
        (define mobile-pursuit-threat?
          (and (fl>= mobile-e-val (fl* 0.50 (flmax 1.0 total-e-presence))) ; governor-param: >= 50% mobile enemy force
               (fl<= min-mobile-enemy-dist SIM-MOBILE-PURSUIT-HORIZON)
               (fl< trade-ratio 0.72) ; governor-param: decisively unfavorable trade vs mobile pursuers
               (fl> retreat-net (fl+ commit-net (fl* SIM-RETREAT-ADV-MARGIN a-val0)))
               (fl>= escape-frac SIM-RETREAT-SURVIVE-MIN)))

        (define uphill-blind?
          (and (not uphill-vis?)
               (for/or ([eb (in-list real-e-buckets)])
                 (and (not (sim-bucket-flying? eb))
                      (for/or ([ab (in-list a-buckets)])
                        (and (not (sim-bucket-flying? ab))
                             (fl>= (fl- (sim-bucket-cz eb) (sim-bucket-cz ab)) SIM-HIGH-GROUND-DELTA-Z)))))))

        (define ling-bane-val
          (for/fold ([lv 0.0]) ([ab (in-list a-buckets)])
            (define ap (sim-bucket-prof ab))
            (if (memq (sim-unit-profile-sym ap) '(zergling baneling))
                (fl+ lv (fl* (exact->inexact (sim-bucket-count0 ab)) (sim-unit-profile-value ap)))
                lv)))
        (define enemy-armored-ranged-val
          (for/fold ([ev 0.0]) ([eb (in-list e-buckets)])
            (define ep (sim-bucket-prof eb))
            (if (and (sim-unit-profile-gnd-ranged? ep)
                     (fx> (fxand (sim-unit-profile-attr-mask ep) SC2-UNIT-ATTR-ARMORED) 0))
                (fl+ ev (fl* (exact->inexact (sim-bucket-count0 eb)) (sim-unit-profile-value ep)))
                ev)))
        (define defending-own-th-18?
          (for/or ([th (in-list ally-ths)])
            (let-values ([(bx by) (u-xy th amx amy)])
              (define dx (fl- emx bx))
              (define dy (fl- emy by))
              (fl<= (fl+ (fl* dx dx) (fl* dy dy)) (fl* 18.0 18.0))))) ; physics: <=18.0t defending own TownHall creep
        (define zerg-offcreep-melee-vs-armored-ranged?
          (and (not on-creep?)
               (not defending-own-th-18?)
               (not maxed-supply?)
               (< supply-used 180) ; pro-data: <180 supply holds off-creep melee waves until >=1.12 parity
               (fl> ling-bane-val (fl* 0.40 (flmax 1.0 a-val0))) ; pro-data: >40% Ling/Bane melee-heavy squad
               (fl>= enemy-armored-ranged-val (fl* 0.35 (flmax 1.0 total-e-presence))))) ; physics: >=35% Armored ranged ball
        (define neural-base-ratio
          (if has-neural-lam?
              (clamp-fl (fl+ 0.92 (fl* 0.30 lam-fl)) 0.95 SIM-COMMIT-RATIO-BASE) ; governor-param: continuous neural commit ratio in [0.95, 1.22]
              SIM-COMMIT-RATIO-BASE))
        (define req-ratio
          (cond
            [(and (or timing-commit? (memq posture '(counter-timing cheese-commit)))
                  (not fortified-turtle?))
             (if zerg-offcreep-melee-vs-armored-ranged?
                 1.12 ; governor-param: >=1.12x off-creep Zerg melee commit floor vs Armored ranged balls (<180 supply)
                 SIM-COMMIT-RATIO-TIMING)]
            [(fl< eff-choke SIM-NARROW-CHOKE-MAX)
             (if has-neural-lam? (flmax 1.18 (fl+ 0.18 neural-base-ratio)) SIM-COMMIT-RATIO-CHOKE)] ; governor-param: narrow-choke premium
            [fortified-turtle?
             (flmax 1.12 neural-base-ratio)] ; governor-param: >=1.12x commit floor against fortified static-defense/siege turtles
            [else
             (if zerg-offcreep-melee-vs-armored-ranged?
                 (flmax 1.12 neural-base-ratio) ; governor-param: >=1.12x off-creep Zerg melee floor
                 neural-base-ratio)]))

        (define closing-loss-veto?
          (and (fl>= first-loss-frac SIM-FIRST-SHOT-LOSS-CAP)
               (not eff-last-th?)))
        (define p80-fog-overhang-veto?
          (and off-base-push?
               (not defending-own-th-18?)
               (not eff-last-th?)
               (not snowball-closeout?)
               (not maxed-supply?)
               (not (eq? posture 'cheese-commit))
               (fl>= tail-fog-used 150.0) ; governor-param: >= 150.0 unseen P80 fog overhang required to gate off-base push initiation
               (or (fl< (fl/ a-val0 (flmax 1.0 tail-e-val)) 0.85) ; pro-data: < 0.85x P80 fog parity off-base push-initiation block
                   (fl< cvar-trade 0.85)))) ; pro-data: < 0.85x P80 downside trade ratio block
        (define local-val-parity (fl/ a-val0 (flmax 1.0 e-val0)))
        (define neg-slope-breakoff?
          (negative-trade-slope-breakoff? recent-ally-lost-4s
                                          recent-enemy-lost-4s
                                          (flmin local-val-parity trade-ratio)
                                          #:defending-home? (or defending-own-th-18? eff-last-th?)))

        ;; With a melee screen and slower ranged support, pulling everyone
        ;; back can cost more than fighting. Compare both rollouts, including
        ;; downside risk, without changing the reported exchange ratio.
        (define hold-screen?
          (and support-caught?
               (fl>= cvar-surv SIM-SURVIVE-FRAC-FLOOR)
               (fl> (flmin cvar-net commit-net)
                    (fl+ retreat-net (fl* SIM-RETREAT-ADV-MARGIN a-val0)))
               (andmap ground-melee-bucket? e-buckets)
               (ormap ground-melee-bucket? a-buckets)))
        (define commit-favorable?
          (and (not undetected-threat?)
               (not uphill-blind?)
               (not closing-loss-veto?)
               (not p80-fog-overhang-veto?)
               (not neg-slope-breakoff?)
               (or hold-screen?
                   (and (fl>= e-kill-c (fl* 0.92 e-val0)) ; physics: decisive wipe clears enemy force
                        (or (not zerg-offcreep-melee-vs-armored-ranged?)
                            (fl>= trade-ratio req-ratio)))
                   (and (fl>= trade-ratio req-ratio)
                        (fl>= surv-frac SIM-SURVIVE-FRAC-FLOOR)
                        (fl< first-loss-frac SIM-FIRST-SHOT-LOSS-CAP)))))

        ;; Counterfactual capital-air & artillery dive gating:
        ;; Against mass capital-air (>=4 ships or >=1400 value) or entrenched multi-siege (>=4 siege),
        ;; NEVER suicide piecemeal on raw AA unit count -- require >= 1.08x trade (or maxed >= 0.88x)!
        (define ally-aa-cnt
          (for/sum ([ab (in-list a-buckets)])
            (if (fl> (sim-unit-profile-air-range (sim-bucket-prof ab)) 0.0)
                (sim-bucket-count0 ab)
                0)))
        (define ally-aa-val
          (for/fold ([av 0.0]) ([ab (in-list a-buckets)])
            (define ap (sim-bucket-prof ab))
            (if (fl> (sim-unit-profile-air-range ap) 0.0)
                (fl+ av (fl* (exact->inexact (sim-bucket-count0 ab)) (sim-unit-profile-value ap)))
                av)))
        (define-values (cap-air-dps tot-real-dps min-cap-air-dist)
          (for/fold ([cdps 0.0] [tdps 0.0] [mcd 999.0]) ([eb (in-list real-e-buckets)])
            (define ep (sim-bucket-prof eb))
            (define esym (sim-unit-profile-sym ep))
            (define cnt-fl (exact->inexact (sim-bucket-count0 eb)))
            (define gdps
              (if (fx> (sim-unit-profile-gnd-hits ep) 0)
                  (fl/ (fl* (exact->inexact (sim-unit-profile-gnd-hits ep))
                            (fl+ (sim-unit-profile-gnd-base ep) (sim-unit-profile-gnd-bonus ep)))
                       (sim-unit-profile-gnd-period ep))
                  0.0))
            (define adps
              (if (fx> (sim-unit-profile-air-hits ep) 0)
                  (fl/ (fl* (exact->inexact (sim-unit-profile-air-hits ep))
                            (fl+ (sim-unit-profile-air-base ep) (sim-unit-profile-air-bonus ep)))
                       (sim-unit-profile-air-period ep))
                  0.0))
            (define bdps (fl* cnt-fl (flmax gdps adps)))
            (define is-cap-air? (not (not (memq esym '(tempest brood-lord carrier battlecruiser liberator-ag)))))
            (define next-mcd
              (if is-cap-air?
                  (for/fold ([md mcd]) ([ab (in-list a-buckets)])
                    (define dx (fl- (sim-bucket-cx ab) (sim-bucket-cx eb)))
                    (define dy (fl- (sim-bucket-cy ab) (sim-bucket-cy eb)))
                    (flmin md (flsqrt (fl+ (fl* dx dx) (fl* dy dy)))))
                  mcd))
            (values (if is-cap-air? (fl+ cdps bdps) cdps)
                    (fl+ tdps bdps)
                    next-mcd)))
        (define capital-air-dive?
          (and (not undetected-threat?)
               (not uphill-blind?)
               (not p80-fog-overhang-veto?)
               (not neg-slope-breakoff?)
               (or (not can-reinforce?) (not closing-loss-veto?))
               (pair? real-e-buckets)
               (> ally-aa-cnt 0)
               (fl> cap-air-dps 0.0)
               (fl>= cap-air-dps (fl* 0.35 (flmax 1.0 tot-real-dps))) ; governor-param: >= 35% enemy threat DPS in capital/siege air
               (fl<= min-cap-air-dist 18.5) ; physics: 18.5t Tempest/Carrier/BroodLord/Liberator-AG engagement envelope
               ;; Bellman reinforcement gating: when `can-reinforce?` is #f (zero combat production/tech & <600 bank,
               ;; d(Army)/dt = 0), waiting cannot grow critical mass so >=6 AA units inside 18.5t dive immediately;
               ;; when `can-reinforce?` is #t, mass capital-air strictly requires >=1.08x trade (or maxed >=0.88x)!
               (if (and can-reinforce? (or mass-cap-or-siege? fortified-turtle?))
                   (or (fl>= trade-ratio 1.08) ; governor-param: >= 1.08x required before diving fortified capital-air fleet
                       (and (= static-def-cnt 0) ; physics: 0 static defense open-field capital-air engagement
                            (fl>= trade-ratio 0.92) ; governor-param: >= 0.92x parity trade with dedicated AA counter-ball
                            (>= ally-aa-cnt 6) ; pro-data: >= 6 dedicated AA units
                            (fl>= ally-aa-val (fl* 1.25 (flmax 1.0 cap-air-val)))) ; governor-param: >= 1.25x AA value over capital hulls
                       (and maxed-supply?
                            (fl>= trade-ratio (if (>= static-def-cnt 4) 1.02 0.88)))) ; pro-data: maxed siege-breaker capital dive floor
                   (or (fl>= trade-ratio 0.85) ; governor-param: >= 0.85x rollout trade dive
                       (and (>= ally-aa-cnt 6) ; pro-data: >= 6 AA units dive when d(Army)/dt = 0 or vs <=3 unfortified capital ships
                            (or (not can-reinforce?)
                                (fl>= ally-aa-val (fl* 1.25 (flmax 1.0 cap-air-val)))))))))
        (define favorable-artillery-dive?
          (and (not undetected-threat?)
               (not uphill-blind?)
               (not closing-loss-veto?)
               (not p80-fog-overhang-veto?)
               (not neg-slope-breakoff?)
               (fl>= eff-choke SIM-NARROW-CHOKE-MAX)
               (or (and (fl>= trade-ratio (if mass-cap-or-siege? 1.08 (fl* 0.85 req-ratio))) ; governor-param: >=1.08x vs entrenched multi-siege
                        (fl>= surv-frac SIM-SURVIVE-FRAC-FLOOR))
                   (and (fl>= e-kill-c (fl* 0.88 e-val0)) ; physics: >=88% enemy wipe breaks entrenched PF/Tank stalemate
                        (fl>= surv-frac 0.25)) ; governor-param: >=25% surviving force after breaking fortification
                   (and (or maxed-supply? (eq? posture 'anti-turtle))
                        (fl>= a-val0 (fl* 1.65 e-val0)) ; pro-data: >=188 maxed supply with >=1.65x value breaks turtle PF/Tank
                        (fl>= surv-frac 0.25)))
               (for/or ([eb (in-list real-e-buckets)])
                 (define esym (sim-unit-profile-sym (sim-bucket-prof eb)))
                 (and (memq esym '(siege-tank-sieged colossus lurker-burrowed tempest planetary-fortress))
                      (for/or ([ab (in-list a-buckets)])
                        (define dx (fl- (sim-bucket-cx ab) (sim-bucket-cx eb)))
                        (define dy (fl- (sim-bucket-cy ab) (sim-bucket-cy eb)))
                        (fl<= (flsqrt (fl+ (fl* dx dx) (fl* dy dy))) 13.5)))))) ; physics: <=13.5t active artillery range

        (define ally-escape-spd (vector-ref pre 25))
        (define can-mobile-retreat? (fl> ally-escape-spd 0.5)) ; physics: immobile sieged/burrowed squads hold zone

        (define pure-timed-summons?
          (and (pair? real-e-buckets)
               (for/and ([eb (in-list real-e-buckets)])
                 (hash-ref TIMED-SUMMON-SYMS (sim-unit-profile-sym (sim-bucket-prof eb)) #f))))
        (define exposed-host-punish?
          (and (not undetected-threat?)
               (not closing-loss-veto?)
               (for/or ([eb (in-list real-e-buckets)])
                 (and (memq (sim-unit-profile-sym (sim-bucket-prof eb)) '(swarm-host swarm-host-mp))
                      (for/or ([ab (in-list a-buckets)])
                        (define dx (fl- (sim-bucket-cx ab) (sim-bucket-cx eb)))
                        (define dy (fl- (sim-bucket-cy ab) (sim-bucket-cy eb)))
                        (fl<= (flsqrt (fl+ (fl* dx dx) (fl* dy dy))) 10.5)))))) ; physics: <=10.5t exposed Swarm Host punish window

        (define artillery-outgunned?
          (and (fl>= max-enemy-rng 9.0) ; physics: >= 9.0t Siege Tank / Colossus / Lurker / Tempest line
               (or (fl< commit-net retreat-net)
                   (and mass-cap-or-siege? (fl< trade-ratio 1.08)) ; governor-param: < 1.08x outgunned vs mass capital-air / multi-siege
                   (and (>= siege-cnt 3) (>= wm-cnt 4) (fl< trade-ratio 1.05)) ; governor-param: < 1.05x vs Tank + Widow Mine kill zone
                   (and (fl> first-loss-frac 0.25) ; physics: >= 25% closing loss into artillery kill zone
                        (fl< trade-ratio 0.70))))) ; governor-param: < 0.70x outgunned artillery trade ratio

        (define has-fortification-or-siege?
          (or fortified-turtle?
              (>= static-def-cnt 1) ; physics: >= 1 defensive structure / battery
              (>= siege-cnt 1)      ; physics: >= 1 siege anchor
              (>= cap-air-cnt 1)))  ; physics: >= 1 capital ship
        (define max-ally-poke-rng
          (for/fold ([mr 0.0]) ([ab (in-list a-buckets)])
            (define ap (sim-bucket-prof ab))
            (define asym (sim-unit-profile-sym ap))
            (define pr
              (case asym
                [(tempest) (if (> cap-air-cnt 0) 14.0 10.0)] ; physics: 14.0t air / 10.0t ground Tempest poke
                [(viper) 13.5] ; physics: 9.0t cast + Blinding Cloud / Abduct perimeter reach
                [(disruptor) 13.5] ; physics: 13.5t Purification Nova travel + blast reach
                [(swarm-host swarm-host-mp swarm-host-burrowed) 14.0] ; physics: 14.0t Locust wave siege poke
                [(siege-tank-sieged) 13.0] ; physics: 13.0t Sieged Tank artillery poke
                [(liberator liberator-ag) (if (has-upgrade-sym? ally-upgrades 'advanced-ballistics) 13.5 10.5)] ; physics: Defender Zone reach
                [(brood-lord) 10.5] ; physics: 10.0t Brood Lord strike + lunge reach
                [(colossus) 9.0] ; physics: 9.0t Thermal Lance poke reach
                [(lurker-burrowed lurker-mp-burrowed) (if (has-upgrade-sym? ally-upgrades 'seismic-spines) 10.0 8.0)] ; physics: Lurker spine reach
                [else 0.0]))
            (flmax mr pr)))
        (define siege-breaker-perimeter-poke?
          (and has-fortification-or-siege?
               (fl>= max-ally-poke-rng 8.0) ; physics: >= 8.0t long-range siege-breaker present
               (not (and has-enemy-tempest? (fl< max-ally-poke-rng 13.5))) ; physics: <13.5t units cannot safely perimeter-poke 14.0t Tempests
               (or (fl> min-enemy-weapon-margin 0.25) ; physics: outside enemy weapon fire inside danger buffer
                   (and (fl>= max-ally-poke-rng (fl- max-enemy-rng 0.5)) ; physics: siege-breaker matches/outranges fortification
                        (fl>= min-enemy-weapon-margin -0.75) ; physics: grazing perimeter
                        (fl<= a-lost-r (fl* 0.08 (flmax 1.0 a-val0))))))) ; governor-param: <= 8% perimeter exposure

        (define rec-action
          (cond
            [pure-timed-summons?
             'retreat]
            [(and can-mobile-retreat? neg-slope-breakoff?)
             'retreat]
            [(and undetected-threat? (not commit-favorable?))
             'await-detector]
            [(or commit-favorable?
                 capital-air-dive?
                 favorable-artillery-dive?
                 (and exposed-host-punish? (not p80-fog-overhang-veto?)))
             'commit]
            [(and can-mobile-retreat? mobile-pursuit-threat?)
             'retreat]
            [(or (not in-danger-ring?) siege-breaker-perimeter-poke?)
             'standoff]
            [(and can-mobile-retreat?
                  (not eff-last-th?)
                  (or (and closing-loss-veto?
                           (or (fl> retreat-net commit-net)
                               (fl>= escape-frac 0.05) ; governor-param: >= 5% escapable closing-veto retreat
                               (fl>= max-enemy-rng 9.0))) ; physics: >= 9.0t artillery closing-veto retreat
                      (and artillery-outgunned?
                           (or (fl>= escape-frac SIM-RETREAT-SURVIVE-MIN)
                               (fl> escape-frac surv-frac)))
                      (and fortified-turtle?
                           (fl< trade-ratio req-ratio)
                           (or (fl>= escape-frac SIM-RETREAT-SURVIVE-MIN)
                               (fl> retreat-net commit-net)))
                      (and (fl>= escape-frac SIM-RETREAT-SURVIVE-MIN)
                           (or (and (fl< trade-ratio 0.70) ; governor-param: decisive losing local trade ratio threshold
                                    (fl> retreat-net commit-net))
                               (fl> retreat-net (fl+ commit-net (fl* SIM-RETREAT-ADV-MARGIN a-val0)))))))
             'retreat]
            [(or uphill-blind?
                 (and fortified-turtle?
                      (fl< trade-ratio req-ratio)
                      (or (not can-mobile-retreat?)
                          (fl<= a-lost-r (fl* 0.05 (flmax 1.0 a-val0)))))) ; governor-param: <= 5% perimeter hold
             'standoff]
            [p80-fog-overhang-veto?
             (if (and can-mobile-retreat? (fl>= escape-frac SIM-RETREAT-SURVIVE-MIN))
                 'retreat
                 'standoff)]
            [else
             'commit]))

        (attach-sim-verdict-cvar!
         (sim-verdict commit-net
                      retreat-net
                      trade-ratio
                      surv-frac
                      first-loss-frac
                      standoff-r
                      undetected-threat?
                      rec-action
                      best-pri-tag)
         cvar-net
         cvar-surv
         cvar-trade
         ;; Normalize the advantage by all friendly value at risk. A neutral
         ;; trade has parity 1 in the squad arbiter.
         (if (and hold-screen? (eq? rec-action 'commit))
             (fl+ 1.0 (fl/ (fl- (flmin cvar-net commit-net) retreat-net) (flmax 1.0 a-val0)))
             0.0))])]))

(define (collect-perception-enemy-entries fp squad-cx squad-cy has-squad? locus-x locus-y radius)
  (define e-grid (frame-perception-enemy-all-grid fp))
  (define seen (make-hasheqv))
  (define acc '())
  (define (add-list! lst [fort-only? #f])
    (for ([ee (in-list lst)])
      (define tag (fp-entry-tag ee))
      (when (not (hash-has-key? seen tag))
        (define keep?
          (or (not fort-only?)
              (not (fp-entry-bldg? ee))
              (memq (fp-entry-sym ee)
                    '(photon-cannon shield-battery bunker planetary-fortress missile-turret
                      spine-crawler spore-crawler auto-turret nydus-worm nydus-canal
                      pylon-overcharged nexus))))
        (when keep?
          (hash-set! seen tag #t)
          (set! acc (cons ee acc))))))
  (add-list! (fp-grid-query-radius e-grid locus-x locus-y radius) #f)
  (add-list! (fp-grid-query-radius e-grid locus-x locus-y (flmax radius SIM-ATTACK-RAY-HORIZON-TILES)) #t)
  (when has-squad?
    (add-list! (fp-grid-query-radius e-grid squad-cx squad-cy SIM-ENGAGE-HORIZON-TILES) #t)
    (define rdx (fl- locus-x squad-cx))
    (define rdy (fl- locus-y squad-cy))
    (define rlen (flsqrt (fl+ (fl* rdx rdx) (fl* rdy rdy))))
    (when (fl>= rlen 1.0) ; physics: >= 1.0t well-defined attack-ray vector
      (define ray-x (fl+ locus-x (fl* 12.0 (fl/ rdx rlen)))) ; physics: 12.0t step behind outer target
      (define ray-y (fl+ locus-y (fl* 12.0 (fl/ rdy rlen))))
      (add-list! (fp-grid-query-radius e-grid ray-x ray-y 22.0) #t))) ; physics: 12+22 = 34.0t ray reach
  ;; Connected static-defense / siege / capital cluster extension behind outer structure
  (define-values (csx csy ccnt)
    (for/fold ([sx 0.0] [sy 0.0] [n 0]) ([ee (in-list acc)])
      (if (memq (fp-entry-sym ee)
                '(photon-cannon shield-battery bunker planetary-fortress spine-crawler spore-crawler
                  carrier tempest siege-tank-sieged colossus liberator-ag lurker-burrowed lurker-mp-burrowed brood-lord))
          (values (fl+ sx (fp-entry-x ee)) (fl+ sy (fp-entry-y ee)) (+ n 1))
          (values sx sy n))))
  (when (> ccnt 0)
    (add-list! (fp-grid-query-radius e-grid (fl/ csx (exact->inexact ccnt)) (fl/ csy (exact->inexact ccnt)) 16.0) #t)) ; physics: 16.0t cluster link
  acc)

(define LIGHT-GROUND-SYMS
  (hasheq 'marine #t 'zergling #t 'zealot #t 'adept #t 'hydralisk #t
          'scv #t 'probe #t 'drone #t 'high-templar #t 'ghost #t 'reaper #t 'hellion #t 'hellbat #t))

(define (splash-distance x y tx ty)
  (define dx (fl- x tx))
  (define dy (fl- y ty))
  (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))

;; Share the contact horizon, density ranking and destination between the
;; squad forecast and the orders sent to the Banelings.
(define (splash-contacts fp raw-bane-u gnd-enemies)
  (define light-es-all
    (if (null? raw-bane-u)
        '()
        (filter (lambda (ee) (hash-ref LIGHT-GROUND-SYMS (fp-entry-sym ee) #f)) gnd-enemies)))
  ;; Check contact across the whole formation. The first Baneling
  ;; in the selection can be behind a different set of Marines.
  (define contact-distance (and (pair? raw-bane-u) (make-hasheq)))
  (define closest-light #f)
  (define closest-distance +inf.0)
  (define near-light-es
    (let ([bane-tags (for/hasheqv ([u (in-list raw-bane-u)]) (values (u-tag u) #t))])
      (for/list ([le (in-list light-es-all)]
                 #:do [(define lx (fp-entry-x le))
                       (define ly (fp-entry-y le))
                       (define near
                         (fp-grid-nearest
                          (frame-perception-ally-ground-grid fp) lx ly
                          14.0 ; physics: Light intercept horizon
                          #:include-bldgs? #f
                          #:pred (lambda (a) (hash-ref bane-tags (fp-entry-tag a) #f))))]
                 #:when near)
        (define d (splash-distance (fp-entry-x near) (fp-entry-y near) lx ly))
        (hash-set! contact-distance le d)
        (when (fl< d closest-distance)
          (set! closest-distance d)
          (set! closest-light le))
        le)))
  (values light-es-all near-light-es contact-distance closest-light))

(define (splash-focus fp bane-u eff-light-es contact-distance scx scy)
  (define b0 (car bane-u))
  (define-values (b0x b0y) (u-xy b0 scx scy))
  (define light-set (list->seteq eff-light-es))
  (define (eligible-light? ee) (set-member? light-set ee))
  ;; Rank from the nearest member of the formation. A front
  ;; runner can be in contact even when the first tag is far
  ;; behind. Outside the intercept horizon keep the old approach.
  (define (travel le)
    (hash-ref contact-distance le
              (lambda () (splash-distance b0x b0y (fp-entry-x le) (fp-entry-y le)))))
  (define best-le
    (argmax (lambda (le)
              (define lx0 (fp-entry-x le))
              (define ly0 (fp-entry-y le))
              (define clump-cnt
                (fp-grid-count-within (frame-perception-enemy-all-grid fp)
                                      lx0 ly0 2.5 #:pred eligible-light?)) ; physics: 2.5t Baneling splash clump
              (fl- (exact->inexact clump-cnt)
                   (fl* 0.15 (travel le)))) ; governor-param: splash density vs travel distance
            eff-light-es))
  (define blx (fp-entry-x best-le))
  (define bly (fp-entry-y best-le))
  (define clump-es
    (filter (lambda (le) (fl<= (splash-distance blx bly (fp-entry-x le) (fp-entry-y le)) 3.5)) ; physics: 3.5t Light clump centroid
            eff-light-es))
  (define ln (exact->inexact (max 1 (length clump-es))))
  (define-values (lsx lsy)
    (for/fold ([sx 0.0] [sy 0.0]) ([le (in-list clump-es)])
      (values (fl+ sx (fp-entry-x le)) (fl+ sy (fp-entry-y le)))))
  (define lcx (fl/ lsx ln))
  (define lcy (fl/ lsy ln))
  (values best-le (travel best-le) lcx lcy))

(define (screen-crossing? fp banes contacts tx ty upgs enemy-upgs)
  (define profile (lookup-sim-unit-profile 'baneling))
  (define walk (frame-perception-pathing-ref fp))
  (define speed (effective-bucket-speed profile upgs #f))
  (define-values (bx by farthest hp open?)
    (for/fold ([sx 0.0] [sy 0.0] [far 0.0] [weak +inf.0] [clear? #t])
              ([u (in-list banes)])
      (define-values (x y) (u-xy u tx ty))
      (define-values (h _) (u-hp-sh u profile))
      (values (fl+ sx x) (fl+ sy y) (flmax far (splash-distance x y tx ty))
              (flmin weak h)
              (and clear? (or (not walk) (walkable-segment? walk x y (fl- tx x) (fl- ty y)))))))
  (define n (exact->inexact (length banes)))
  (define x (fl/ bx n))
  (define y (fl/ by n))
  (define seconds (fl/ (flmax 0.0 (fl- farthest 2.2)) speed)) ; physics: blast contact
  (and open? (fl<= farthest 14.0) ; physics: entire group in intercept horizon
       (fl< (for/fold ([damage 0.0]) ([e (in-list contacts)]
                                      #:unless (fp-entry-true-worker? e)
                                      #:break (fl>= damage hp))
              (define ep (lookup-sim-unit-profile (fp-entry-sym e)))
              (define-values (weapon _) (upgrade-levels-for-unit e enemy-upgs))
              (define-values (dps reach period) (weapon-dps-and-period ep profile weapon 0.0 #f enemy-upgs #f))
              (define radius (fl+ reach (fl+ (sim-unit-profile-radius ep) (sim-unit-profile-radius profile))))
              (if (and (positive? dps)
                       (fl<= (point-segment-dist-sq (fp-entry-x e) (fp-entry-y e) x y tx ty)
                              (fl* radius radius)))
                  (fl+ damage (fl* dps (flmax period seconds)))
                  damage))
            hp)))

;; Evaluate the escort separately only when the payload has its own
;; viable target. Do not credit worker damage before contact.
(define (visible-worker? e)
  (and (fp-entry-true-worker? e)
       (not (fp-entry-hallucination? e))
       (eqv? (hash-ref (fp-entry-unit e) 'display-type 1) 1)))

(define (screen-escort fp allies contacts x y upgs enemy-upgs)
  (and (>= (fp-ally-count fp 'baneling) 2)
       (pair? (frame-perception-enemy-workers fp))
       (let-values ([(banes core) (partition (lambda (u) (eq? (u-sym u) 'baneling)) allies)])
         (and (>= (length banes) 2)
              (>= (for/sum ([u (in-list core)])
                    (define p (lookup-sim-unit-profile (u-sym u)))
                    (if (and (not (sim-unit-profile-flying? p))
                             (sim-unit-profile-gnd-ranged? p)) 1 0)) 2)
              (let-values ([(all near distances closest)
                            (splash-contacts fp banes (filter-not fp-entry-air? contacts))])
                (and (pair? near)
                     (let-values ([(best travel tx ty) (splash-focus fp banes near distances x y)])
                       (and (visible-worker? best)
                            (>= (* 50 (fp-grid-count-within ; physics: worker mineral cost
                                       (frame-perception-enemy-ground-grid fp) tx ty 2.2
                                       #:pred visible-worker?))
                                (* (length banes)
                                   (sim-unit-profile-value (lookup-sim-unit-profile 'baneling))))
                            (screen-crossing? fp banes contacts tx ty upgs enemy-upgs)
                            core))))))))

(define (evaluate-perception-engagement fp squad-tags locus-x locus-y
                                        #:radius [radius SIM-ENGAGE-HORIZON-TILES]
                                        #:recent-contacts [recent-contacts '()]
                                        #:ally-upgrades [ally-upgrades '()]
                                        #:enemy-upgrades [enemy-upgrades '()]
                                        #:chokes [chokes '()]
                                        #:allow-orbital-scan? [allow-orbital-scan? #f]
                                        #:posture [posture 'macro-expand]
                                        #:timing-commit? [timing-commit? #f]
                                        #:fog-reserve-val [fog-reserve-val 0.0]
                                        #:fog-upper-reserve-val [fog-upper-reserve-val #f]
                                        #:fog-staleness [fog-staleness 0.0]
                                        #:owm [owm #f]
                                        #:off-base-push? [off-base-push? #f]
                                        #:snowball-closeout? [snowball-closeout? #f]
                                        #:recent-ally-lost-4s [recent-ally-lost-4s 0.0]
                                        #:recent-enemy-lost-4s [recent-enemy-lost-4s 0.0]
                                        #:fog-sigma [fog-sigma 0.0]
                                        #:neural-risk-weight [neural-risk-weight #f]
                                        #:enemy-race [enemy-race 'Unknown])
  (cond
    [(not (frame-perception? fp))
     (sim-verdict 0.0 0.0 1.0 1.0 0.0 SIM-DEFAULT-STANDOFF-TILES #f 'standoff 0)]
    [else
     (define seen-squad-tags (make-hasheqv))
     (define ally-recs
       (for/fold ([acc '()]) ([t (in-list squad-tags)])
         (hash-set! seen-squad-tags t #t)
         (define u (fp-ally-unit-by-tag fp t))
         (if u (cons u acc) acc)))
     (define-values (med-cx med-cy scnt)
       (compute-allied-vanguard-medoid ally-recs locus-x locus-y #f))
     (define squad-cx (if (> scnt 0) med-cx locus-x))
     (define squad-cy (if (> scnt 0) med-cy locus-y))
     (define nearby-medivacs
       (if (zero? scnt)
           '()
           (for/fold ([macc '()])
                     ([ae (in-list (fp-grid-query-radius (frame-perception-ally-all-grid fp)
                                                         squad-cx squad-cy 16.0))]) ; physics: 16.0t tethered Medivac sustain radius
             (if (and (not (fp-entry-bldg? ae))
                      (eq? (fp-entry-sym ae) 'medivac)
                      (not (hash-has-key? seen-squad-tags (fp-entry-tag ae))))
                 (cons (fp-entry-unit ae) macc)
                 macc))))
     (define enemy-entries
       (collect-perception-enemy-entries fp squad-cx squad-cy (> scnt 0) locus-x locus-y radius))
     (define enemy-units
       (for/list ([ee (in-list enemy-entries)] #:when (not (fp-entry-bldg? ee)))
         (fp-entry-unit ee)))
     (define enemy-bldgs
       (for/list ([ee (in-list enemy-entries)] #:when (fp-entry-bldg? ee))
         (fp-entry-unit ee)))
     (define ally-dets
       (for/list ([ee (in-list (frame-perception-ally-detectors fp))]
                  #:unless (hash-has-key? seen-squad-tags (u-tag ee)))
         (if (fp-entry? ee) (fp-entry-unit ee) ee)))
     (define ally-sdef
       (for/list ([ee (in-list (frame-perception-ally-static-def fp))])
         (if (fp-entry? ee) (fp-entry-unit ee) ee)))
     (define ths (frame-perception-ally-ths fp))
     (define fp-last-th?
       (and (= (length ths) 1)
            (let ([th (car ths)])
              (define thx (if (fp-entry? th) (fp-entry-x th) (let-values ([(bx _) (u-xy th squad-cx squad-cy)]) bx)))
              (define thy (if (fp-entry? th) (fp-entry-y th) (let-values ([(_ by) (u-xy th squad-cx squad-cy)]) by)))
              (define dx (fl- squad-cx thx))
              (define dy (fl- squad-cy thy))
              (fl<= (fl+ (fl* dx dx) (fl* dy dy)) (fl* 16.0 16.0))))) ; physics: <= 16.0t last TownHall defense
     (define fp-can-reinforce?
       (or (pair? (frame-perception-ally-tech-bldgs fp))
           (for/or ([pe (in-list (frame-perception-ally-prod-bldgs fp))])
             (define psym (if (fp-entry? pe) (fp-entry-sym pe) 'unknown))
             (not (memq psym '(command-center orbital-command planetary-fortress
                               nexus hatchery lair hive unknown))))
           (>= (length ths) 3) ; pro-data: >=3 bases active macro economy
           (>= (+ (frame-perception-minerals fp) (* 2 (frame-perception-vespene fp))) 600))) ; pro-data: >=600 weighted bank
     (define fp-on-creep?
       (or (for/or ([th (in-list ths)])
             (define thx (if (fp-entry? th) (fp-entry-x th) (let-values ([(bx _) (u-xy th squad-cx squad-cy)]) bx)))
             (define thy (if (fp-entry? th) (fp-entry-y th) (let-values ([(_ by) (u-xy th squad-cx squad-cy)]) by)))
             (define tsym (if (fp-entry? th) (fp-entry-sym th) (u-sym th)))
             (and (memq tsym '(hatchery lair hive))
                  (let ([dx (fl- locus-x thx)] [dy (fl- locus-y thy)])
                    (fl<= (fl+ (fl* dx dx) (fl* dy dy)) (fl* 20.0 20.0))))) ; physics: <=20.0t Zerg Hatchery creep aura
           (for/or ([ae (in-list (fp-grid-query-radius (frame-perception-ally-all-grid fp) locus-x locus-y 10.5))]) ; physics: 10.5t Creep Tumor aura
             (hash-ref CREEP-TUMOR-SYMS (fp-entry-sym ae) #f))))
     (define fp-sup-used (exact-round (to-fl (frame-perception-supply-used fp) 0.0)))
     (define escort
       (and (not fp-last-th?) (null? recent-contacts)
            (screen-escort fp ally-recs enemy-entries squad-cx squad-cy ally-upgrades enemy-upgrades)))
     (define (forecast participants)
       (simulate-squad-engagement (append participants nearby-medivacs ally-dets)
                                  (append recent-contacts enemy-units)
                                  #:revealed-tags (frame-perception-revealed-tags fp)
                                  #:ally-buildings ally-sdef
                                  #:enemy-buildings enemy-bldgs
                                  #:ally-upgrades ally-upgrades
                                  #:enemy-upgrades enemy-upgrades
                                  #:chokes chokes
                                  #:allow-orbital-scan? allow-orbital-scan?
                                  #:on-creep? fp-on-creep?
                                  #:posture posture
                                  #:timing-commit? timing-commit?
                                  #:maxed-supply? (>= fp-sup-used 175) ; pro-data: >=175 near-maxed supply turtle break
                                  #:supply-used fp-sup-used
                                  #:can-reinforce? fp-can-reinforce?
                                  #:fog-reserve-val fog-reserve-val
                                  #:fog-upper-reserve-val fog-upper-reserve-val
                                  #:fog-staleness fog-staleness
                                  #:owm owm
                                  #:off-base-push? off-base-push?
                                  #:snowball-closeout? snowball-closeout?
                                  #:recent-ally-lost-4s recent-ally-lost-4s
                                  #:recent-enemy-lost-4s recent-enemy-lost-4s
                                  #:fog-sigma fog-sigma
                                  #:neural-risk-weight neural-risk-weight
                                  #:enemy-race enemy-race
                                  #:eval-x locus-x
                                  #:eval-y locus-y
                                  #:defending-last-th? fp-last-th?))
     ;; A failed escort forecast must not displace a viable joint attack.
     (define split (and escort (forecast escort)))
     (if (and split (eq? (sim-verdict-recommended-action split) 'commit)
              (not (sim-verdict-avoidable-wipe? split))
              (fl> (sim-verdict-commit-net-delta split)
                   (flmax 0.0 (sim-verdict-retreat-net-delta split))))
         split
         (forecast ally-recs))]))
