#lang racket/base

;; =============================================================================
;; Stage 3 Controller: Worker, Expansion & TownHall Governor
;; (`lib/macro/worker-and-expand-governor.rkt`)
;;
;;   1. Computes posture and OWM arrival safety floor (`army-safety-floor`).
;;   2. Computes `W* = min(bo_cap, endgame_cap, ceil(pro_curve), W_phys + W_buf)`,
;;      eliminating 1-base/2-base worker overproduction under pressure.
;;   3. Enforces Zerg shared-larva safety yielding vs P/T disjoint-townhall training.
;;   4. Runs the 4-trigger expansion controller (pro/OWM curve, exact patch-halving
;;      horizon `fp-base-half-depletion-horizon-sec`, `owm-offensive-map-pin?`
;;      saturation, and >= 1000M bank surge), bare-CC Orbital/PF morphs, and
;;      demand-driven Vespene geyser construction (`pro-target-geysers-at`).
;; =============================================================================

(require (for-syntax racket/base)
         racket/flonum
         racket/list
         racket/math
         "../../builds/schema.rkt"
         "../sc2-game-constants.rkt"
         "../perception/frame-perception.rkt"
         "../opponent-world-model.rkt"
         (only-in "../pro-corpus-data.rkt"
                  infer-owm-scenario-weights
                  pro-scenario-band-p25
                  pro-scenario-band-p50
                  pro-scenario-metric-band-at)
         "../plan/pro-curves.rkt"
         "../plan/endgame-supply-cycling.rkt"
         "../neural/goal-cortex.rkt"
         "macro-types.rkt"
         "tech-dag.rkt"
         "resource-ledger.rkt"
         (only-in "bo-executor.rkt"
                  BO-HOME-THREAT-VAL-34
                  fp-home-threat-values
                  fp-inner-home-threat-values
                  dedup-in-progress-th-morph-bldgs
                  verified-proxy-or-missing-prod?
                  verified-enemy-stopped-expanding?))

(provide (struct-out worker-expand-plan)
         construction-walk-expired?
         expansion-pad-claimed?
         record-fatal-expansion-walk!
         estimate-ally-army-supply
         extract-bilateral-attrition
         compute-imminent-power-spike-eta-sec
         compute-early-survival-army-floor
         compute-early-confirmation-scout-priority
         compute-continuous-worker-capacity
         macro-unit-counts-with-worker-supply
         worker-expand-plan-confirm-scout-due?
         worker-expand-plan-confirm-scout-priority
         worker-expand-plan-early-survival-deficit?
         worker-expand-plan-holding-third?
         expansion-mining-summary
         pvz-forge-headroom
         zvz-splash-step
         splash-step-minerals
         schedule-first-raid-detector!
         schedule-per-base-anti-harass-static-def!
         plan-worker-and-expand!
         run-worker-training!)

;; Against eight supply of Zerglings, 11 of 20 comparable Hatchery-first
;; pro sides had a pair of Banelings within a minute. Plan only the next
;; usable step. Existing morphs count and half the Zerglings keep fighting.
(define (zvz-splash-step ledger input)
  (define fp (macro-step-input-perception input))
  (define owm (macro-step-input-owm input))
  (define rdy (macro-step-input-ready-bldg-counts input))
  (define tot (macro-step-input-total-bldg-counts input))
  (define units (macro-step-input-unit-counts input))
  (define (enemy sym) (owm-or-fp-enemy-count owm fp sym))
  (and (eq? (macro-step-input-race input) 'Zerg)
       (eq? (macro-step-input-enemy-race input) 'Zerg)
       (>= (count-equivalent-structures rdy 'hatchery) 2)
       (< (count-equivalent-units units 'drone) WE-ZVZ-SAFE-DRONE-MAX-CAP)
       (positive? (count-equivalent-structures rdy 'spawning-pool))
       (< (count-equivalent-units units 'baneling) 2) ; pro-data: first pair
       (>= (enemy 'zergling) 16) ; physics: eight supply of Zerglings
       (zero? (+ (enemy 'roach) (enemy 'ravager) (enemy 'mutalisk)))
       (let* ([need (- 2 (count-equivalent-units units 'baneling))]
              [screen (quotient (ledger-open-slot-count ledger 'zergling) 2)]
              [gas (resource-ledger-avail-gas ledger)]
              [morph (lookup-sc2-tech-node 'baneling)]
              [affordable (quotient gas (sc2-tech-node-gas-cost morph))])
         (cond
           [(zero? (count-equivalent-structures tot 'baneling-nest))
            (and (>= (count-equivalent-units units 'drone) 19) ; pro-data: same Pool tech unlock as the composition solver
                 (>= gas (sc2-tech-node-gas-cost (lookup-sc2-tech-node 'baneling-nest)))
                 (cons 'baneling-nest 1))]
           [(or (zero? (count-equivalent-structures rdy 'baneling-nest))
                (not (positive? affordable))) #f]
           [(positive? screen) (cons 'baneling (min need screen affordable))]
           [(and (< (count-equivalent-units units 'zergling) 2)
                 (positive? (ledger-open-slot-count ledger 'larva))
                 (positive? (resource-ledger-avail-supply ledger)))
            (cons 'zergling 1)] ; physics: one Larva produces two Zerglings
           [else #f]))))

(define (splash-step-minerals step)
  (if step (* (cdr step) (sc2-tech-node-min-cost (lookup-sc2-tech-node (car step)))) 0))

;; A one-base defense can stay below the normal 26-worker upgrade threshold
;; through several waves. Against unarmored Zerglings, +1 takes a Zealot
;; from three attacks to two (four 9-damage hits against 35 HP). Protect a
;; fresh Zealot as well as research. Never save for this through a breach.
(define (pvz-forge-headroom ledger input)
  (define fp (macro-step-input-perception input))
  (define owm (macro-step-input-owm input))
  (define rdy (macro-step-input-ready-bldg-counts input))
  (define tot (macro-step-input-total-bldg-counts input))
  (define units (macro-step-input-unit-counts input))
  (define done (macro-step-input-researched-upgrades input))
  (define pending (macro-step-input-pending-upgrades input))
  (and (eq? (macro-step-input-race input) 'Protoss)
       (eq? (macro-step-input-enemy-race input) 'Zerg)
       (frame-perception? fp)
       (not (fp-enemy-near-th-26? fp))
       (= (count-equivalent-structures tot 'nexus) 1)
       (positive? (count-equivalent-structures rdy 'nexus))
       (<= 16 (count-equivalent-units units 'probe) 25) ; physics: one mineral line, below normal 26-worker upgrade policy
       (positive? (count-equivalent-structures rdy 'gateway))
       (>= (count-equivalent-structures tot 'gateway) 2) ; physics: second production line started
       (positive? (count-equivalent-structures rdy 'photon-cannon))
       (positive? (count-equivalent-structures rdy 'forge))
       (positive? (ledger-open-slot-count ledger 'forge))
       (positive? (count-equivalent-units units 'zealot))
       (tech-satisfied? 'warp-gate-research rdy tot units done pending)
       (not (tech-satisfied? 'protoss-ground-weapons-1 rdy tot units done pending))
       (>= (owm-recent-unit-peak-count owm 'zergling) 16) ; physics: eight supply across opening waves
       (not (for/or ([up (in-list (owm-calibrated-upgrades owm))])
              (memq up '(zerg-ground-carapace-1 zerg-ground-carapace-2 zerg-ground-carapace-3
                         zerg-ground-armor-1 zerg-ground-armor-2 zerg-ground-armor-3))))
       (let* ([weapons (lookup-sc2-tech-node 'protoss-ground-weapons-1)]
              [guard (lookup-sc2-tech-node 'zealot)]
              [cost (+ (sc2-tech-node-min-cost weapons) (sc2-tech-node-min-cost guard))])
         (and (>= (resource-ledger-avail-min ledger) cost)
              (>= (resource-ledger-avail-gas ledger) (sc2-tech-node-gas-cost weapons))
              (>= (resource-ledger-avail-supply ledger) (sc2-tech-node-supply-cost guard))
              cost))))

;; The unit table already includes training orders. PlayerCommon gives a
;; second count even when workers are missing from raw units. Only add the
;; shortfall, leaving harvesting rates and the visible worker tags alone.
(define (macro-unit-counts-with-worker-supply race counts supply)
  (define units (for/hasheq ([(k v) (in-hash counts)]) (values k v)))
  (define sym (race-worker-sym race))
  (define known (count-equivalent-units units sym))
  (if (and (exact-positive-integer? supply) (> supply known))
      (hash-update units sym (lambda (n) (+ n (- supply known))) 0)
      units))

;; Before a foundation is visible, apply the same site radius as
;; pad-already-owned? to live orders, this step's orders and camera holds.
(define (expansion-pad-claimed? x y construction staged hold [radius 7.0]) ; physics: 7t ownership radius
  (define (near? tx ty)
    (<= (+ (sqr (- x tx)) (sqr (- y ty))) (sqr radius)))
  (define (claimed? rec)
    (and (eq? (vector-ref rec 2) 'expand)
         (memq (vector-ref rec 0) '(walking-to-reveal issued-build))
         (near? (vector-ref rec 5) (vector-ref rec 6))))
  (or (and (vector? hold) (near? (vector-ref hold 2) (vector-ref hold 3)))
      (ormap claimed? staged)
      (for/or ([rec (in-hash-values construction)]) (claimed? rec))))

;; Cliffs can make a nearby expansion a long walk. Keep the existing
;; timeout for stalled workers and the cross-map limit for every builder.
(define LOCAL-WALK-LIMIT (SC2-SECONDS->FRAMES 20.0))
(define REMOTE-WALK-LIMIT (SC2-SECONDS->FRAMES 45.0))

;; A safe destination can have a lethal approach. Rotate away from it for
;; one full remote walk. From a single base the next builder may have to
;; use the same exit, so release the expansion budget for one local walk.
;; With no surviving base, never delay an emergency rebuild.
(define (record-fatal-expansion-walk! rejected ready-bases frame x y)
  (when (pair? ready-bases)
    (define key (cons (exact-round x) (exact-round y)))
    (hash-set! rejected key (max (hash-ref rejected key 0) (+ frame REMOTE-WALK-LIMIT))))
  (and (pair? ready-bases) (null? (cdr ready-bases)) LOCAL-WALK-LIMIT))

;; A worker at 3.94 tiles/s covers the 14-tile final approach in about 3.6s.
(define APPROACH-GRACE (SC2-SECONDS->FRAMES 4.0))
(struct approach (worker start best improved-at) #:transparent)

(define (construction-walk-expired? scratch site worker start frame remote? expansion-distance)
  (define elapsed (- frame start))
  (cond
    [(or (negative? elapsed) (> elapsed REMOTE-WALK-LIMIT)) #t]
    [remote? #f]
    [(not expansion-distance) (> elapsed LOCAL-WALK-LIMIT)]
    [else
     ;; The construction table owns the key. Releasing the site or resetting
     ;; the runtime releases its history, including aborted placements.
     (define walks (hash-ref! scratch 'expansion-approaches make-weak-hasheq))
     (define prev (hash-ref walks site #f))
     (define current
       (cond
         [(or (not prev) (not (= worker (approach-worker prev)))
              (not (= start (approach-start prev))) (< frame (approach-improved-at prev)))
          (approach worker start expansion-distance start)]
         ;; Require a new low by a whole map tile. Circling never renews the claim.
         [(<= expansion-distance (- (approach-best prev) 1.0))
          (approach worker start expansion-distance frame)]
         [else prev]))
     (unless (eq? current prev) (hash-set! walks site current))
     (and (> elapsed LOCAL-WALK-LIMIT)
          (or (> (- frame (approach-improved-at current)) APPROACH-GRACE)
              ;; Walking away by more than a town hall half-width loses the grace.
              (> expansion-distance (+ (approach-best current) 2.5))))]))

(define-syntax (owm-bilateral-attrition-if-bound stx)
  (syntax-case stx ()
    [(_ expr)
     (if (identifier-binding #'owm-bilateral-attrition)
         #'(owm-bilateral-attrition expr)
         #'#f)]))

(define WE-SAFETY-PARITY-FACTOR       0.90)   ; governor-param: 0.90 Lanchester defender advantage parity
(define WE-PASSIVE-FOG-ARMY-WEIGHT    0.35)   ; governor-param: 0.35 passive fog-army discount vs imminent arrival threat
(define WE-TIMING-FOG-ARMY-WEIGHT-LO  0.78)   ; governor-param: 0.78 fog-army safety weight floor vs 2-base timing push
(define WE-TIMING-FOG-ARMY-WEIGHT-HI  0.90)   ; governor-param: 0.90 fog-army safety weight ceiling vs +2/splash timing push
(define WE-ACTIVE-ARMY-WEIGHT         0.85)   ; governor-param: 0.85 active pressure army weight
(define WE-TWO-BASE-TIMING-SEC        270.0)  ; pro-data: 4:30 (270s) horizon past which <= 2 enemy bases signals timing
(define WE-TIMING-SURGE-ARMY-VAL      2200.0) ; pro-data: >= 2200 believed enemy army value marks midgame timing surge
(define WE-TIMING-SPLASH-MIN-VAL      350.0)  ; physics: >= 350 T2/T3 splash/immortal value (Immortal/Colossus/Archon/Tanks)
(define WE-ZERG-TIMING-WORKER-FLOOR   46)     ; pro-data: 46-Drone lower band under heavy 2-base/+2 timing hold
(define WE-ZERG-TIMING-WORKER-CAP     52)     ; pro-data: <= 52-Drone upper cap until >= 0.85x safety parity
(define WE-PT-RAMP-WORKER-CAP         66)     ; pro-data: 66w 3-base mineral+gas saturation ceiling for disjoint P/T ramp
(define WE-MASS-PRIM-PROD-EARLY-SEC   390.0)  ; pro-data: <= 6:30 (390s) horizon where >= 4 Rax/Gateways marks mass flood
(define WE-MASS-PRIM-PROD-EARLY-MIN   4)      ; pro-data: >= 4 primary production facilities by 390s triggers timing brake
(define WE-MASS-PRIM-PROD-MID-SEC     480.0)  ; pro-data: <= 8:00 (480s) horizon where >= 6 Rax/Gateways marks mass flood
(define WE-MASS-PRIM-PROD-MID-MIN     6)      ; pro-data: >= 6 primary production facilities by 480s triggers timing brake
(define WE-DEFICIT-SURGE-ARMY-RATIO   1.65)   ; physics: >= 1.65x enemy-to-ally combat value ratio triggers timing brake
(define WE-DEFICIT-SURGE-MIN-ARMY-VAL 1100.0) ; physics: >= 1100 believed enemy army value confirms real timing push
(define WE-CAP-AIR-TURTLE-COUNT       2.0)    ; physics: >= 2 capital ships (BC/Carrier/Tempest/BL) marks capital-air fleet
(define WE-CAP-AIR-SHARE-THRESH       0.42)   ; governor-param: >= 0.42 enemy air value share marks air-dominant opponent
(define WE-PASSIVE-TURTLE-THREAT-MAX  0.25)   ; governor-param: < 0.25 imminent home threat confirms passive turtle map
(define WE-CAP-AIR-BANK-SURGE-MIN     650)    ; governor-param: >= 650M bank surge unlocks proactive 5th-7th base vs turtle
(define WE-CATCHUP-SAFE-HOME-VAL      200.0)  ; physics: < 200 home perimeter enemy value allows post-pressure econ recovery
(define WE-PINNED-SAT-THRESH          0.68)   ; pro-data: 0.68 mineral saturation expand trigger when pinning enemy
(define WE-STANDARD-SAT-THRESH        0.85)   ; pro-data: 0.85 mineral saturation expand trigger
(define WE-BANK-SURGE-EXPAND-MIN      1000)   ; physics: >= 1000M on >= 2 bases triggers surge expansion
(define WE-DUAL-EXPAND-BANK-MIN       1800)   ; physics: >= 1800M bank allows 2 concurrent expansions
(define WE-PT-SURVIVAL-MIN-CUTOFF     100)    ; physics: < 100M under acute home breach pauses Probe/SCV for defender
(define WE-GOAL-WORKER-FLOOR          0.35)   ; governor-param: >= 0.35 neural worker activation enables continuous TownHall training
(define WE-GEYSER-MIN-STARVED-CUTOFF  135)    ; physics: < 135M with surplus gas suppresses new geyser builds
(define WE-GEYSER-SURPLUS-GAS-CUTOFF  260)    ; physics: >= 260G surplus gas while mineral-poor pauses geysers
(define WE-ORBITAL-MAX-BASES          3)      ; pro-data: bases 1..3 morph to Orbital Command; 4th+ frontier -> PF
(define WE-SPIKE-HOLD-MAX-ETA-SEC     18.0)   ; physics: <= 18.0s remaining ETA holds pre-spike push for synchronization
(define WE-SPIKE-HOLD-MIN-PROGRESS    0.75)   ; physics: >= 75% completion threshold for imminent power-spike hold
(define WE-SPIKE-HOLD-MAX-HOME-THR    0.20)   ; governor-param: < 0.20 imminent home threat enables peaceful pre-spike hold
(define WE-ECON-LEAD-NET-WORKERS      6)      ; pro-data: >= 6 net enemy workers killed marks significant economic lead
(define WE-ECON-LEAD-NET-RES-DIFF     500.0)  ; physics: > 500 net resources lost advantage confirms economic lead
(define WE-ATTRITION-BLEED-LOST-VAL   750.0)  ; physics: >= 750 own resources lost in rolling 60s marks heavy bleed
(define WE-ATTRITION-BLEED-MAX-RATIO  0.55)   ; governor-param: < 0.55x rolling-60s trade ratio triggers circuit-breaker
(define WE-WORKER-LOSS-RECOVERY-MIN   6)      ; physics: >= 6 own workers lost triggers replacement priority when safe
(define WE-CONFIRMED-RUSH-COMBAT-SUP  4.0)    ; physics: >= 4.0 enemy combat supply near home bases confirms real early rush
(define WE-UNBREACHED-NAT-MAX-COMBAT  3.0)    ; physics: < 3.0 local enemy combat supply allows on-schedule Natural expansion
(define WE-EARLY-PROXY-CHECK-RADIUS   36.0)   ; physics: 36.0t confirmed early proxy production / cannon-rush perimeter
(define WE-EARLY-NAT-REACTIVE-SEC     105.0)  ; pro-data: 1:45 (105s) unbreached P/T Natural expansion recovery horizon
(define WE-EARLY-NAT-SCHEDULE-SEC     118.0)  ; pro-data: 1:58 (118s) universal unbreached P/T Natural expansion safeguard
(define WE-ZVZ-SAFE-LARVA-MAX-S-SAFE  15.0)   ; governor-param: < 15.0 moderate ZvZ safety floor permits >= 0.55 Drone Larva split
(define WE-ZVZ-SAFE-DRONE-MIN-CAP     38)     ; pro-data: 38 Drones saturates 2 mineral lines + 2 Extractors in safe ZvZ
(define WE-ZVZ-SAFE-DRONE-MAX-CAP     44)     ; pro-data: 44 Drones saturates 2-to-3-base ZvZ economy before army surge
(define WE-ZVZ-SAFE-DRONE-FRAC-FLOOR  0.55)   ; governor-param: >= 0.55 Larva Drone floor prevents 1-Larva floor(0.5+f)=0 freeze
(define WE-LATE-PARITY-EXPAND-FRAME   10752)  ; pro-data: >= 8:00 (10752f) late-game expansion parity onset
(define WE-LATE-PARITY-MIN-ARMY-SUP   38.0)   ; pro-data: >= 38.0 standing army supply secures 4th/5th/6th expansion
(define WE-LATE-PATCH-DEPLETION-RATIO 0.60)   ; physics: < 60% remaining optimal mineral slots per active base requires expansion
(define WE-DEPLETION-HORIZON-MIN-VAL  4500.0) ; physics: < 4500 remaining M + 2*G value across active owned bases triggers proactive replacement expand
(define WE-ECON-HORIZON-RATIO-THRESH  0.80)   ; governor-param: < 0.80 ally-to-enemy mining-horizon ratio advances safe expansion before patch starvation
(define WE-ZERG-3RD-HATCH-EARLY-FRAME 3696)   ; pro-data: >= 2:45 (3696f) standard unbreached Zerg 3rd Hatchery window
(define WE-ZERG-3RD-HATCH-BAIL-FRAME  5376)   ; pro-data: >= 4:00 (5376f) post-vc bailout/graduation Zerg 3rd Hatchery deadline
(define WE-ZERG-3RD-HATCH-MIN-DRONES  26)     ; pro-data: >= 26 Drones on 2 Hatcheries sustains prompt Zerg 3rd Hatchery
(define WE-POST10M-DEF-ECON-SEC       600.0)  ; pro-data: >= 10:00 (600.0s) post-10m defend-rush economy recovery horizon
(define WE-POST10M-DEF-ECON-TRIG-W    40)     ; pro-data: < 40 workers under prolonged post-10m choke hold triggers recovery
(define WE-POST10M-DEF-ECON-FLOOR-W   42)     ; pro-data: >= 42-worker recovery floor behind an unbreached post-10m choke hold
(define WE-POST10M-DEF-LARVA-FLOOR    0.35)   ; governor-param: >= 0.35 Larva Drone share during unbreached post-10m choke hold
(define WE-MINED-OUT-PATCH-MIN-CNT    12)     ; physics: < 12 remaining live mineral patches (<= 1.5 bases) triggers emergency expand
(define WE-VC-T-POST-BAIL-NAT-FRAME   3696)   ; pro-data: >= 2:45 (3696f) post-bailout Terran Natural CC deadline (<= 3:15)
(define WE-MIDGAME-TEMPO-START-FRAME  4032)   ; pro-data: 3:00 (4032f) midgame continuous worker tempo ramp onset
(define WE-MIDGAME-TEMPO-END-FRAME    8736)   ; pro-data: 6:30 (8736f) midgame continuous worker tempo ramp ceiling
(define WE-ACUTE-EARLY-PROXY-FRAME    4704)   ; pro-data: < 3:30 (4704f) acute early worker-rush/proxy survival window
(define WE-TEMPO-ZERG-DEFRUSH-LARVA   0.62)   ; governor-param: >= 0.62 Larva Drone floor under unbreached non-crisis defend-rush
(define WE-TEMPO-ZERG-MACRO-LARVA     0.72)   ; governor-param: >= 0.72 Larva Drone floor under unbreached 3:00..6:30 macro ramp
(define WE-DEFEND-RUSH-ESCROW-RATIO   1.30)   ; physics: W66-P1-4 >= 1.30x enemy-to-ally army value/supply suppresses expand escrow under defend-rush
(define WE-EARLY-SURVIVAL-START-SEC   150.0)  ; pro-data: 2:30 (150s) early all-in survival floor onset
(define WE-EARLY-SURVIVAL-END-SEC     390.0)  ; pro-data: 6:30 (390s) early all-in survival floor ceiling
(define WE-EARLY-SURVIVAL-PARITY-RATIO 0.70)  ; governor-param: >= 0.70x believed enemy combat value standing-army floor
(define WE-EARLY-SURVIVAL-MIN-THREAT  600.0)  ; physics: >= 600 believed enemy combat value activates 2:30..6:30 survival floor
(define WE-CONFIRM-SCOUT-START-SEC    210.0)  ; pro-data: 3:30 (210s) confirmation scout trigger for unconfirmed enemy bases/tech
(define WE-CONFIRM-SCOUT-3RD-SEC      270.0)  ; pro-data: 4:30 (270s) confirmation scout trigger for unconfirmed enemy 3rd base
(define WE-CONFIRM-SCOUT-END-SEC      420.0)  ; pro-data: 7:00 (420s) early/midgame confirmation scout window ceiling
(define WE-CONFIRM-SCOUT-STALE-SEC    45.0)   ; pro-data: >= 45.0s OWM staleness flags unconfirmed tech/production for confirmation scout
(define WE-GREEDY-PARITY-START-SEC    330.0)  ; pro-data: 5:30 (330s) anti-greedy-macro worker parity window start
(define WE-GREEDY-PARITY-END-SEC      570.0)  ; pro-data: 9:30 (570s) anti-greedy-macro worker parity window end
(define WE-GREEDY-PARITY-ENEMY-BASES  3)      ; pro-data: >= 3 enemy bases marks greedy macro opponent
(define WE-GREEDY-PARITY-ENEMY-WORKERS 55)    ; pro-data: >= 55 believed enemy workers marks greedy macro opponent
(define WE-GREEDY-PARITY-MIN-TARGET   68)     ; pro-data: >= 68-worker floor vs greedy 3-base macro opponent

;; Continuous Zero-Hard-Ceiling Worker Capacity Model:
;; Derives steady-state and multi-base harvester capacity strictly from physical undepleted
;; mineral-patch geometry (2/patch optimal + diminishing-return 3rd-worker slots under high
;; turnover/econ drive), active Vespene geysers, continuous Orbital Command MULE mineral-equivalent
;; offset (~2.35..2.80 SCVs per OC past the 2nd), composition turnover + Drone structure-morph
;; replacement stream, neural `goal-directive` flow-simplex & shadow-price differential
;; (`nabla Phi_theta['workers] - nabla Phi_theta['army-parity]`), and physical 200-supply
;; combat reserve feasibility (plus >= 184-supply high-bank endgame taper).
(define (compute-continuous-worker-capacity
         race enemy-race sec
         #:optimal-live-mineral-slots optimal-live-mineral-slots
         #:r-bases r-bases
         #:pend-bases [pend-bases 0]
         #:pretrain-pend [pretrain-pend 0]
         #:exp-active? [exp-active? #f]
         #:std-geysers [std-g 0]
         #:rich-geysers [rich-geysers 0]
         #:active-orbitals [active-ocs 0]
         #:units [units (hasheq)]
         #:supply-used [supply-used 0]
         #:minerals [minerals 0]
         #:gas [gas 0]
         #:neural-present? [neural-present? #f]
         #:g-workers [g-workers-raw 0.70]
         #:w-workers-sim [w-workers-sim 0.18]
         #:sp-workers [sp-workers 0.0]
         #:sp-army [sp-army 0.0]
         #:own-recent-lost [own-recent-lost 0.0]
         #:enemy-est-workers [enemy-est-workers 0]
         #:enemy-est-bases [enemy-est-bases 2])
  (define undepleted-bases
    (/ (exact->inexact (max 0 optimal-live-mineral-slots))
       (exact->inexact SC2-IDEAL-WORKERS-PER-MINERAL-LINE)))
  ;; 1. Physical active mineral-patch & active geyser capacity across undepleted bases
  (define base-min-slots
    (+ (* 16.0 (min 3.0 undepleted-bases)) ; physics: 16 optimal mineral harvesters/base across first 3 active bases
       (* 8.5 (clamp-fl (- undepleted-bases 3.0) 0.0 1.0)) ; physics: 4th active line net rotation mineral capacity
       (* 6.5 (max 0.0 (- undepleted-bases 4.0))))) ; physics: 5th..8th+ active lines add +6.5 net rotation mineral harvesters/base
  (define exp-transfer-slots
    (cond
      [(and (< r-bases 4) exp-active?)
       (exact->inexact (max pretrain-pend (if (> pend-bases 0) 6 8)))] ; physics: 6..8 pre-transfer workers while <4b expansion starts/builds
      [(and (= r-bases 2) (>= (exact->inexact sec) 240.0))
       4.0] ; physics: +4 builder/pre-transfer headroom on 2 active bases past 4:00
      [(> pend-bases 0)
       (* 0.5 (exact->inexact pretrain-pend))] ; physics: half-weight pretrain lead on 5th+ pending TownHall
      [else 0.0]))
  (define gas-slots
    (+ (* 3.0 (exact->inexact (min 6 std-g))) ; physics: 3 harvesters/geyser across first 6 active Vespene geysers
       (* 2.0 (exact->inexact (max 0 (min 2 (- std-g 6))))) ; pro-data: geysers 7..8 average ~2.0 net active harvesters
       (* 1.5 (exact->inexact (max 0 (- std-g 8)))) ; physics: 9th+ frontier geysers offset depleting main geysers
       (* 2.0 (exact->inexact rich-geysers)))) ; physics: 2 harvesters saturate rich Vespene geysers

  ;; 2. Continuous Orbital Command MULE mineral-equivalent offset (~2.35..2.80 SCVs per OC past 2nd)
  (define surplus-ocs
    (if (> active-ocs 2)
        (+ (exact->inexact (- active-ocs 2))
           (if (<= active-ocs 3)
               (* 0.65 (max 0.0 (- undepleted-bases 3.0))) ; physics: 3 OCs dropping MULEs onto fresh 4th/5th PF mineral patches
               0.0))
        0.0))
  (define mule-scv-equiv-per-oc
    (+ 2.35 (* 0.45 (clamp-fl (/ (exact->inexact minerals) 1200.0) 0.0 1.0)))) ; physics: ~210 M/min MULE vs ~58 M/min SCV net of scan reserve
  (define mule-offset
    (if (>= undepleted-bases 4.5) ; physics: 4.5+ undepleted bases bounds MULE mineral discount by active gas-staffing slots
        (min (* surplus-ocs mule-scv-equiv-per-oc)
             (+ (* 0.60 gas-slots) 0.5)) ; physics: MULEs offset mineral SCVs transferred into active gas geysers
        (* surplus-ocs mule-scv-equiv-per-oc)))

  ;; 3. Continuous composition turnover, Drone structure-morph stream, & neural shadow-price shift
  (define (u-cnt s) (count-equivalent-units units s))
  (define hi-turn-sup
    (+ (* 0.5 (exact->inexact (+ (u-cnt 'zergling) (u-cnt 'baneling)))) ; physics: 0.5 supply high-attrition Zerglings/Banelings
       (* 1.0 (exact->inexact (u-cnt 'marine))) ; physics: 1.0 supply Marine attrition stream
       (* 2.0 (exact->inexact (+ (u-cnt 'hydralisk) (u-cnt 'mutalisk)
                                 (u-cnt 'zealot) (u-cnt 'adept)
                                 (u-cnt 'phoenix) (u-cnt 'high-templar)))))) ; physics: 2.0 supply high-turnover light/gateway/caster stream
  (define lo-turn-sup
    (+ (* 2.0 (exact->inexact (+ (u-cnt 'roach) (u-cnt 'stalker) (u-cnt 'sentry)))) ; physics: 2.0 supply dense armored/ranged core
       (* 3.0 (exact->inexact (+ (u-cnt 'ravager) (u-cnt 'lurker) (u-cnt 'siege-tank) (u-cnt 'disruptor)))) ; physics: 3.0 supply dense siege core
       (* 4.0 (exact->inexact (u-cnt 'immortal))) ; physics: 4.0 supply Immortal core
       (* 6.0 (exact->inexact (+ (u-cnt 'colossus) (u-cnt 'carrier) (u-cnt 'tempest)
                                 (u-cnt 'thor) (u-cnt 'battlecruiser) (u-cnt 'ultralisk)))))) ; physics: 6.0 supply capital/T3 core
  (define tot-turn-sup (+ hi-turn-sup lo-turn-sup))
  (define prior-turnover
    (cond
      [(and (eq? race enemy-race) (memq race '(Zerg Protoss))) 0.22] ; pro-data: dense Roach/Stalker mirror prior
      [(eq? race enemy-race) 0.32] ; pro-data: TvT Tank-Marine-Viking mirror prior
      [(or (eq? race 'Zerg) (eq? enemy-race 'Zerg)) 0.58] ; pro-data: high-turnover asymmetric Zerg matchup prior
      [else 0.46])) ; pro-data: balanced PvT/TvP macro turnover prior
  (define obs-w (clamp-fl (/ tot-turn-sup 24.0) 0.0 1.0)) ; physics: 24 combat supply blends prior into live army composition
  (define turnover-share
    (+ (* (- 1.0 obs-w) prior-turnover)
       (* obs-w (if (> tot-turn-sup 0.0) (/ hi-turn-sup tot-turn-sup) prior-turnover))))
  (define morph-buf
    (if (eq? race 'Zerg)
        (+ 1.9 (* 1.8 turnover-share) (* 0.35 (min 6.0 undepleted-bases))) ; physics: continuous Zerg Drone->structure morph stream coupled to turnover
        0.0))
  (define sp-diff (- (exact->inexact sp-workers) (exact->inexact sp-army)))
  (define neural-drive
    (clamp-fl (if neural-present?
                  (+ (* 0.55 (- (exact->inexact g-workers-raw) 0.50)) ; governor-param: workers head activation centered at 0.50
                     (* 1.40 (- (exact->inexact w-workers-sim) 0.16)) ; governor-param: 6-way conserved flow-simplex worker share
                     (* 0.60 sp-diff)) ; governor-param: worker vs army-parity shadow-price differential
                  0.08)
              -0.85 0.95))
  (define bank-scarcity
    (clamp-fl (/ (- 1650.0 (exact->inexact minerals)) 900.0) 0.0 1.0)) ; physics: 3rd-worker slots taper to 0 above 1650M bank
  (define hyper-opp-drive
    (clamp-fl (/ (- (exact->inexact (max enemy-est-workers (* 15 enemy-est-bases))) 68.0) 24.0)
              0.0 0.45)) ; pro-data: scale 3rd-worker parity smoothly against >= 5b / 70+w hyper-macro opponents
  (define oversat-intensity
    (* bank-scarcity
       (clamp-fl (+ (* 0.55 (- turnover-share 0.30))
                    (* 0.65 (max -0.25 neural-drive))
                    hyper-opp-drive
                    (if (> own-recent-lost 600.0) 0.15 0.0)) ; physics: >= 600 rolling-60s attrition lifts replacement drive
                 -0.35 1.0)))
  (define third-worker-slots
    (if (>= oversat-intensity 0.0)
        (* (min 6.0 undepleted-bases) 1.15 oversat-intensity) ; physics: diminishing-return 3rd-worker slots/base across 4..6 active bases
        (* (min 4.0 undepleted-bases) 1.60 oversat-intensity))) ; physics: dense low-turnover comps stay lean on 2/patch lines
  (define neural-shift (* 1.8 neural-drive)) ; governor-param: direct continuous shadow-price shift

  (define greedy-3b-early-parity-bonus
    (if (and (>= enemy-est-workers 68) (< r-bases 4) (< (exact->inexact sec) 575.0)) ; pro-data: match >= 68w greedy 3b opponent during 5:30..9:35 window
        (if (> active-ocs 2) 4.5 2.0) ; physics: offsets MULE discount on <4b Terran/Protoss to hold 68..70 parity
        0.0))
  (define raw-multi-base-cap
    (max 30.0 ; physics: >= 30w 1.5-base opening floor ensures race-macro-cap never chokes 19-22w Natural opening BOs
         (- (+ base-min-slots exp-transfer-slots gas-slots morph-buf third-worker-slots neural-shift greedy-3b-early-parity-bonus)
            mule-offset)))

  ;; Smooth pre-10:05 army-first ramp into 4th/5th+-base worker extensions:
  ;; Below 605s (10:05), cap active mineral+gas+transfer base slots at 3-base full saturation (66)
  ;; plus Zerg morph stream / Orbital MULE offset so <= 10:00 midgame builds hit full standing-army
  ;; benchmarks without premature 78..85-worker bloat, then unlock full 4-6b histogram capacity cleanly by 12:00.
  (define three-base-core
    (min 66.0 ; pro-data: 3 saturated mineral lines (48) + 6 Vespene geysers (18) = 66 core slots at <= 10:00
         (+ (min 48.0 base-min-slots)
            (min 18.0 gas-slots)
            (if (< r-bases 4) exp-transfer-slots 0.0))))
  (define three-base-anchor
    (max 30.0 ; physics: >= 30w 1.5-base opening floor
         (- (+ three-base-core
               morph-buf
               greedy-3b-early-parity-bonus
               (min 1.5 (* 0.4 neural-shift)))
            (min 2.0 mule-offset))))
  (define alpha-post10m
    (if (and (>= r-bases 4) (>= enemy-est-bases 5)) ; pro-data: >= 4 ready bases vs >= 5-base hyper-macro opponent unlocks full base capacity
        1.0
        (clamp-fl (/ (- (exact->inexact sec) 570.0) 150.0) 0.0 1.0))) ; pro-data: 9:30..12:00 smooth transition into 4-6b late economy
  (define time-paced-cap
    (if (> raw-multi-base-cap three-base-anchor)
        (+ three-base-anchor (* alpha-post10m (- raw-multi-base-cap three-base-anchor)))
        raw-multi-base-cap))

  ;; Keep space to rebuild the army even before the high-bank taper kicks in.
  ;; Of 153 pro Protoss games lasting >=12 min and reaching >=160 supply,
  ;; the 95th percentile peak was 89 Probes. Turnover and worker demand
  ;; still move the reserve around that reference on a split map.
  (define min-combat-supply-reserve
    (+ (if (eq? race 'Protoss)
           (- SC2-MAX-SUPPLY 89.0) ; pro-data: 2024+ Protoss peak worker p95
           98.0) ; physics: existing Terran and Zerg combat reserve
       (* 8.0 (clamp-fl (- 0.45 turnover-share) -0.25 0.45)) ; physics: dense siege comps reserve +3.6 more supply; high-turnover -2.0
       (* -4.0 (max 0.0 neural-drive)))) ; governor-param: strong neural worker drive permits up to ~104 workers
  (define supply-feasible-max
    (- (exact->inexact SC2-MAX-SUPPLY) min-combat-supply-reserve))
  (define untapered-cap
    (clamp-fl time-paced-cap (exact->inexact SC2-STARTING-WORKERS) supply-feasible-max))

  ;; 4. Continuous Endgame Supply & High-Bank Taper (`supply_used >= 184` with `>= 1400M + >= 700G` OR `>= 1200M` mineral-heavy cap):
  ;; Smoothly taper `target-workers` down by 1 per 250 excess bank toward 60..66 so max-out army/splash headroom is never choked.
  (cond
    [(and (>= supply-used 184) ; physics: >= 184 supply remax bank taper window
          (or (and (>= minerals 1400) (>= gas 700)) ; physics: >= 1400M & >= 700G triggers remax bank taper
              (and (>= minerals 1200) (< gas 200)))) ; physics: >= 1200M mineral glut & < 200G stops mineral-worker bloat
     (define gas-starved-maxout? (and (>= minerals 1200) (< gas 200))) ; physics: mineral-glut / gas-starved near 200 supply
     (define alpha-taper
       (if gas-starved-maxout?
           1.0 ; physics: immediate worker ceiling freeze when mineral-glutted & gas-starved at >= 184/200 supply
           (clamp-fl (/ (- (exact->inexact supply-used) 183.0) 5.0) 0.0 1.0))) ; physics: smooth onset across 184..188 supply
     (define excess-bank
       (+ (max 0.0 (- (exact->inexact minerals) (if gas-starved-maxout? 1000.0 1400.0)))
          (max 0.0 (- (exact->inexact gas) 700.0))))
     (define bank-taper (/ excess-bank 250.0)) ; physics: -1 worker per 250 excess banked resources
     (define taper-floor
       (- (if gas-starved-maxout? 61.5 65.5) (min 3.5 (* 1.3 surplus-ocs)))) ; physics: 61.5..65.5 MULE-adjusted endgame remax floor
     (define remax-target
       (max taper-floor
            (- (+ (if gas-starved-maxout? 61.5 65.5)
                  (if gas-starved-maxout? 0.0 (* 1.8 (min 2.0 (max 0.0 (- undepleted-bases 3.0)))))
                  (if (and (eq? race 'Zerg) (not gas-starved-maxout?)) 1.5 0.0))
               (min 3.8 (* 1.3 surplus-ocs))
               bank-taper)))
     (inexact->exact (round (+ (* (- 1.0 alpha-taper) untapered-cap)
                               (* alpha-taper (min untapered-cap remax-target)))))]
    [else
     (inexact->exact (round untapered-cap))]))

(define WE-IMMINENT-SPIKE-UPG-SYMS
  (hasheq 'stimpack #t 'combat-shield #t 'combat-shields #t
          'charge #t 'blink #t 'blink-tech #t
          'extended-thermal-lance #t 'psi-storm #t
          'terran-infantry-weapons-1 #t 'terran-infantry-armor-1 #t
          'terran-infantry-weapons-2 #t 'terran-infantry-armor-2 #t
          'terran-vehicle-weapons-1 #t 'terran-vehicle-weapons-2 #t
          'protoss-ground-weapons-1 #t 'protoss-ground-armor-1 #t
          'protoss-ground-weapons-2 #t 'protoss-ground-armor-2 #t
          'zerg-melee-weapons-1 #t 'zerg-melee-weapons-2 #t
          'zerg-missile-weapons-1 #t 'zerg-missile-weapons-2 #t
          'zerg-ground-armor-1 #t 'zerg-ground-armor-2 #t))

(struct worker-expand-plan
  (posture               ;; Symbol
   worker-target         ;; Exact-Nonnegative-Integer
   target-bases          ;; Exact-Positive-Integer
   army-safety-floor     ;; Flonum
   ally-army-supply      ;; Flonum
   zerg-worker-frac      ;; Flonum in [0.0, 1.0]
   pt-workers-committed? ;; Boolean
   imminent-home-threat  ;; Flonum in [0.0, 1.0]
   goals)                ;; #f or goal-activations
  #:transparent)

;; Weak metadata table attached to returned `worker-expand-plan` structs so callers
;; can read confirmation-scout priority and early survival deficit without altering struct arity.
(define *we-plan-meta-table* (make-weak-hasheq))

(define (worker-expand-plan-confirm-scout-due? plan)
  (define v (and (worker-expand-plan? plan) (hash-ref *we-plan-meta-table* plan #f)))
  (and (vector? v) (vector-ref v 0)))

(define (worker-expand-plan-confirm-scout-priority plan)
  (define v (and (worker-expand-plan? plan) (hash-ref *we-plan-meta-table* plan #f)))
  (if (vector? v) (vector-ref v 1) 0.0))

(define (worker-expand-plan-early-survival-deficit? plan)
  (define v (and (worker-expand-plan? plan) (hash-ref *we-plan-meta-table* plan #f)))
  (and (vector? v) (vector-ref v 2)))

(define (worker-expand-plan-holding-third? plan)
  (define v (and (worker-expand-plan? plan) (hash-ref *we-plan-meta-table* plan #f)))
  (and (vector? v) (vector-ref v 3)))

;; Keep expansion diagnostics with the step's ledger. This records the
;; original decision inputs even if the worker policy changes later.
(define expansion-mining-samples (make-weak-hasheq))
(define (expansion-mining-summary ledger)
  (define v (hash-ref expansion-mining-samples ledger #f))
  (if v
      (format "live=~a/~a mineral_slots=~a" (vector-ref v 0) (vector-ref v 1) (vector-ref v 2))
      "live=unknown"))

;; Pure 2:30..6:30 (150..390s) All-In Survival Floor:
;; Computes dynamic standing-army floor proportional to confirmed/OWM enemy army + production count
;; (>= 0.70x believed enemy combat value) when opponent is on <= 2 bases (or actively threatening home),
;; while returning #f for unthreatened macro openings when opponent is macroing cleanly.
(define (compute-early-survival-army-floor sec bel-enemy-val bel-enemy-sup imm-enemy-sup home-val-34
                                           enemy-est-bases enemy-prod-cnt confirmed-rush?
                                           enemy-stopped-exp? under-attack? active-perim-threat?
                                           cap-air-turtle? posture [enemy-race #f])
  (define in-window?
    (and (>= sec WE-EARLY-SURVIVAL-START-SEC)
         (<= sec WE-EARLY-SURVIVAL-END-SEC)
         (not cap-air-turtle?)
         (not (eq? posture 'cheese-commit))))
  (define enemy-macroing-peacefully?
    (and (>= enemy-est-bases 3) ; pro-data: >= 3 enemy bases without home threat marks macro opponent
         (not confirmed-rush?)
         (not under-attack?)
         (not active-perim-threat?)
         (< home-val-34 BO-HOME-THREAT-VAL-34)))
  (define prod-implied-val
    (if (and (<= enemy-est-bases 2) (not (eq? enemy-race 'Zerg)))
        (* 225.0 (exact->inexact (max 0 (- enemy-prod-cnt 1)))) ; physics: ~225 combat value per active non-opening P/T production wave on <= 2 bases
        0.0))
  (define believed-threat-val
    (max (exact->inexact (max 0.0 bel-enemy-val))
         (* 75.0 (exact->inexact (max 0.0 bel-enemy-sup))) ; physics: ~75 M+G combat value per supply
         (* 75.0 (exact->inexact (max 0.0 imm-enemy-sup))) ; physics: ~75 M+G combat value per imminent supply
         (exact->inexact (max 0.0 home-val-34))
         prod-implied-val))
  (define aggression-present?
    (or confirmed-rush?
        enemy-stopped-exp?
        under-attack?
        active-perim-threat?
        (and (<= enemy-est-bases 1)
             (or (>= believed-threat-val WE-EARLY-SURVIVAL-MIN-THREAT) ; physics: >= 600 combat value on 1 base signals 1-base all-in/flood
                 (and (not (eq? enemy-race 'Zerg)) (>= enemy-prod-cnt 2)))) ; pro-data: >= 2 P/T production facilities on 1 base signals 1-base pressure
        (and (<= enemy-est-bases 2)
             (or (and (not (eq? enemy-race 'Zerg))
                      (>= enemy-prod-cnt 3) ; pro-data: >= 3 P/T production facilities on <= 2 bases signals 2-base timing
                      (>= believed-threat-val 800.0)) ; physics: >= 800 believed combat value confirms 2-base timing army
                 (>= believed-threat-val 1550.0))))) ; physics: >= 1550 believed combat value on <= 2 bases confirms heavy 2-base timing push without false-gating passive 2-base macro/turtle
  (if (and in-window? (not enemy-macroing-peacefully?) aggression-present?)
      (let* ([floor-val (* WE-EARLY-SURVIVAL-PARITY-RATIO believed-threat-val)]
             [floor-sup (/ floor-val 75.0)]) ; physics: ~75 M+G combat value per supply
        (values #t floor-val floor-sup))
      (values #f 0.0 0.0)))

;; Pure 3:30+ Confirmation Scout Trigger:
;; At sec >= 210s (3:30), raises confirmation-scout flag & priority whenever opponent 2nd/3rd base
;; or T2/T3 tech tier remains unconfirmed in OWM so hidden 2-base Tank/Bio timings and 1-base ZvZ
;; Roach/Ling floods are scouted >= 45s before impact.
(define (compute-early-confirmation-scout-priority sec owm-present? enemy-conf-bases
                                                   enemy-confirmed-t23-cnt enemy-prod-stale-sec
                                                   enemy-owm-prod-cnt scouted-enemy-main?
                                                   enemy-third-pro-sec cap-air-turtle? posture)
  (cond
    [(or (not owm-present?)
         (< sec WE-CONFIRM-SCOUT-START-SEC)
         (> sec WE-CONFIRM-SCOUT-END-SEC)
         cap-air-turtle?
         (eq? posture 'defend-worker-rush))
     (values #f 0.0)]
    [else
     (define unconf-2nd? (< enemy-conf-bases 2)) ; pro-data: < 2 confirmed enemy bases at >= 3:30 risks 1-base all-in
     (define unconf-3rd?
       (and (>= sec (min WE-CONFIRM-SCOUT-3RD-SEC (max WE-CONFIRM-SCOUT-START-SEC enemy-third-pro-sec)))
            (< enemy-conf-bases 3))) ; pro-data: < 3 confirmed enemy bases past 3rd-base horizon risks 2-base timing
     (define unconf-tech?
       (and (= enemy-confirmed-t23-cnt 0) ; physics: 0 confirmed T2/T3 tech structures or units
            (or (>= enemy-prod-stale-sec WE-CONFIRM-SCOUT-STALE-SEC)
                (<= enemy-owm-prod-cnt 1)
                (not scouted-enemy-main?))))
     (define due? (or unconf-2nd? unconf-3rd? unconf-tech?))
     (if due?
         (let* ([base-u (cond [unconf-2nd? 0.70] [unconf-3rd? 0.52] [else 0.0])] ; governor-param: base-confirmation scout urgency
                [tech-u (if unconf-tech? 0.25 0.0)] ; governor-param: unconfirmed tech-tier scout urgency
                [stale-u (* 0.20 (clamp-fl (/ (- (exact->inexact enemy-prod-stale-sec) 30.0) 90.0) 0.0 1.0))] ; governor-param: fog staleness ramp
                [prio (clamp-fl (+ base-u tech-u stale-u) 0.45 1.0)])
           (values #t prio))
         (values #f 0.0))]))

(define (ht-int ht k [d 0])
  (if (hash? ht)
      (let ([v (hash-ref ht k d)])
        (if (real? v) (max 0 (inexact->exact (floor v))) d))
      d))

(define (ht-fl ht k [d 0.0])
  (if (hash? ht)
      (let ([v (hash-ref ht k d)])
        (if (and (real? v) (< v +inf.0) (> v -inf.0))
            (max 0.0 (exact->inexact v))
            d))
      d))

(define (ht-signed-fl ht k [d 0.0])
  (if (hash? ht)
      (let ([v (hash-ref ht k d)])
        (if (and (real? v) (< v +inf.0) (> v -inf.0))
            (exact->inexact v)
            d))
      d))

(define (ht-signed-int ht k [d 0])
  (if (hash? ht)
      (let ([v (hash-ref ht k d)])
        (if (and (real? v) (< v +inf.0) (> v -inf.0))
            (inexact->exact (round v))
            d))
      d))

(define (clamp-fl v lo hi)
  (max lo (min hi (exact->inexact v))))

(define (resolve-owm-summary owm)
  (cond
    [(opponent-world-summary? owm) owm]
    [(opponent-world-model? owm) (opponent-world-model-last-summary owm)]
    [else #f]))

(define (extract-bilateral-attrition input)
  (define owm (macro-step-input-owm input))
  (define sum (resolve-owm-summary owm))
  (define anchors-ht (macro-step-input-anchors-xy input))
  (define raw-ht
    (or (and (hash? anchors-ht)
             (let ([sub (hash-ref anchors-ht 'bilateral-attrition #f)])
               (if (hash? sub)
                   sub
                   (and (or (hash-has-key? anchors-ht 'own-workers-lost)
                            (hash-has-key? anchors-ht 'net-resources-lost-diff)
                            (hash-has-key? anchors-ht 'own-recent-60s-lost-val)
                            (hash-has-key? anchors-ht 'rolling-60s-trade-ratio))
                        anchors-ht))))
        (and (hash? owm)
             (let ([sub (hash-ref owm 'bilateral-attrition #f)])
               (if (hash? sub) sub owm)))
        (and owm
             (let ([res (owm-bilateral-attrition-if-bound owm)])
               (and (hash? res) res)))))
  (define own-w-lost (ht-int raw-ht 'own-workers-lost 0))
  (define enemy-w-killed
    (max (ht-int raw-ht 'enemy-workers-killed (ht-int raw-ht 'workers-killed 0))
         (if sum (opponent-world-summary-workers-killed sum) 0)))
  (define own-army-lost
    (ht-fl raw-ht 'own-army-val-lost (ht-fl raw-ht 'own-army-lost 0.0)))
  (define own-struct-lost (ht-fl raw-ht 'own-struct-val-lost 0.0))
  (define own-tot-lost
    (if (and (hash? raw-ht)
             (or (hash-has-key? raw-ht 'own-total-resources-lost)
                 (hash-has-key? raw-ht 'own-resources-lost)))
        (ht-fl raw-ht 'own-total-resources-lost (ht-fl raw-ht 'own-resources-lost 0.0))
        (+ own-army-lost
           own-struct-lost
           (* 50.0 (exact->inexact own-w-lost))))) ; physics: 50M cost per lost worker
  (define enemy-army-killed
    (ht-fl raw-ht 'enemy-army-val-killed (ht-fl raw-ht 'enemy-army-killed 0.0)))
  (define enemy-struct-dest (ht-fl raw-ht 'enemy-struct-val-destroyed 0.0))
  (define sum-dest-val
    (if sum
        (exact->inexact (+ (opponent-world-summary-destroyed-min sum)
                           (opponent-world-summary-destroyed-gas sum)))
        0.0))
  (define enemy-tot-lost
    (max (if (and (hash? raw-ht)
                  (or (hash-has-key? raw-ht 'enemy-total-resources-lost)
                      (hash-has-key? raw-ht 'enemy-resources-lost)))
             (ht-fl raw-ht 'enemy-total-resources-lost (ht-fl raw-ht 'enemy-resources-lost 0.0))
             (+ enemy-army-killed
                enemy-struct-dest
                (* 50.0 (exact->inexact enemy-w-killed)))) ; physics: 50M cost per killed enemy worker
         sum-dest-val))
  (define own-60s-lost
    (ht-fl raw-ht 'own-recent-60s-lost-val (ht-fl raw-ht 'own-recent-60s-lost 0.0)))
  (define enemy-60s-killed
    (ht-fl raw-ht 'enemy-recent-60s-killed-val (ht-fl raw-ht 'enemy-recent-60s-killed 0.0)))
  (define net-w-diff
    (if (and (hash? raw-ht) (hash-has-key? raw-ht 'net-workers-killed-diff))
        (ht-signed-int raw-ht 'net-workers-killed-diff)
        (- enemy-w-killed own-w-lost)))
  (define net-army-diff
    (if (and (hash? raw-ht) (hash-has-key? raw-ht 'net-army-trade-diff))
        (ht-signed-fl raw-ht 'net-army-trade-diff)
        (- enemy-army-killed own-army-lost)))
  (define net-res-diff
    (if (and (hash? raw-ht) (hash-has-key? raw-ht 'net-resources-lost-diff))
        (ht-signed-fl raw-ht 'net-resources-lost-diff)
        (- enemy-tot-lost own-tot-lost)))
  (define roll-60s-ratio
    (if (and (hash? raw-ht) (hash-has-key? raw-ht 'rolling-60s-trade-ratio))
        (ht-fl raw-ht 'rolling-60s-trade-ratio 1.0)
        (if (> own-60s-lost 0.0)
            (/ (+ enemy-60s-killed 50.0) (+ own-60s-lost 50.0)) ; physics: 50.0 single-worker smoothing prior
            1.0)))
  (hasheq 'own-workers-lost own-w-lost
          'own-army-val-lost own-army-lost
          'own-struct-val-lost own-struct-lost
          'own-total-resources-lost own-tot-lost
          'own-recent-60s-lost-val own-60s-lost
          'enemy-workers-killed enemy-w-killed
          'enemy-army-val-killed enemy-army-killed
          'enemy-struct-val-destroyed enemy-struct-dest
          'enemy-total-resources-lost enemy-tot-lost
          'enemy-recent-60s-killed-val enemy-60s-killed
          'net-workers-killed-diff net-w-diff
          'net-army-trade-diff net-army-diff
          'net-resources-lost-diff net-res-diff
          'rolling-60s-trade-ratio roll-60s-ratio))

(define (estimate-ally-army-supply input [workers #f])
  (define fp (macro-step-input-perception input))
  (cond
    ;; Mining stops during a pull. Use standing army supply when we can
    ;; see our workers and subtract the full worker count in partial frames.
    [(and (frame-perception? fp)
          (or (positive? (fp-ally-army-supply fp))
              (pair? (frame-perception-ally-workers fp))))
     (exact->inexact (fp-ally-army-supply fp))]
    [else
     (define occupied (or workers (effective-worker-count-with-th-orders input)))
     (max 0.0 (exact->inexact (- (macro-step-input-supply-used input) occupied)))]))

(define (estimate-ally-army-value input ally-sup)
  (define fp (macro-step-input-perception input))
  (define fp-val
    (if (and (frame-perception? fp) (> (fp-ally-army-val fp) 0.0))
        (exact->inexact (fp-ally-army-val fp))
        0.0))
  (define uht (macro-step-input-unit-counts input))
  (define unit-val
    (if (hash? uht)
        (for/sum ([(u cnt) (in-hash uht)]
                  #:when (and (symbol? u) (real? cnt) (> cnt 0)))
          (* (exact->inexact cnt)
             (exact->inexact (sc2-combat-unit-resource-value u))))
        0.0))
  (define best-val (max fp-val unit-val))
  (if (> best-val 0.0)
      best-val
      (* 75.0 ally-sup))) ; physics: ~75 resource value per army supply fallback

(define (upgrade-combat-tier-score upgs)
  (if (list? upgs)
      (for/sum ([u (in-list upgs)] #:when (symbol? u))
        (define s (symbol->string u))
        (cond
          [(regexp-match? #rx"(?:-level)?-3$" s) 2] ; physics: +3 weapon/armor/shield spike
          [(regexp-match? #rx"(?:-level)?-2$" s) 2] ; physics: +2 weapon/armor/shield timing spike
          [(regexp-match?
            #rx"(?:-level)?-1$|charge|blink|thermal-lance|stimpack|combat-shield|concussive|glaives|glial|muscular|grooved|centrifugal|centrifical|anabolic|chitinous"
            s)
           1]
          [else 0]))
      0))

(define (reservation-has-expand? ledger)
  (for/or ([r (in-list (resource-ledger-reservations ledger))])
    (eq? (ledger-request-action-kind (ledger-reservation-req r)) 'expand)))

(define (spike-item-duration-sec sym)
  (define nd (lookup-sc2-tech-node
              (case sym
                [(combat-shields) 'combat-shield]
                [(blink-tech)     'blink]
                [else             sym])))
  (if nd
      (/ (exact->inexact (max 1 (sc2-tech-node-build-frames nd))) SC2-FASTER-FPS)
      100.0)) ; physics: 100.0s default LotV combat research duration

;; Returns minimum remaining completion ETA in `(0.0, 18.0]` seconds when an impactful
;; in-progress upgrade (`Stimpack`, `Combat Shield`, `Charge`, `Blink`, `ETL`, `Psi Storm`, `+1/+2`)
;; or 1st splash unit (`Colossus`, `Siege Tank`, `Lurker`) is `>= 75%` complete; otherwise `#f`.
(define (compute-imminent-power-spike-eta-sec input)
  (define units (macro-step-input-unit-counts input))
  (define r-upgs (macro-step-input-researched-upgrades input))
  (define p-upgs (macro-step-input-pending-upgrades input))
  (define etas (macro-step-input-in-progress-etas-sec input))
  (define next-free (macro-step-input-slot-next-free-sec input))
  (define fp (macro-step-input-perception input))
  (define best-eta #f)
  (define (record-spike-eta! sym eta-val prog-opt)
    (when (and (real? eta-val) (> eta-val 0.0) (<= eta-val WE-SPIKE-HOLD-MAX-ETA-SEC))
      (define dur (spike-item-duration-sec sym))
      (define eff-prog
        (if (real? prog-opt)
            (exact->inexact prog-opt)
            (- 1.0 (/ (exact->inexact eta-val) (max 1.0 dur)))))
      (when (>= eff-prog (- WE-SPIKE-HOLD-MIN-PROGRESS 1e-6))
        (define ev (exact->inexact eta-val))
        (when (or (not best-eta) (< ev best-eta))
          (set! best-eta ev)))))
  (define (eligible-first-splash-unit? sym)
    (or (and (eq? sym 'colossus) (= (count-equivalent-units units 'colossus) 0))
        (and (eq? sym 'siege-tank) (= (count-equivalent-units units 'siege-tank) 0))
        (and (memq sym '(lurker lurker-egg)) (= (count-equivalent-units units 'lurker) 0))))
  (define (eligible-spike-sym? sym)
    (and (symbol? sym)
         (or (and (hash-ref WE-IMMINENT-SPIKE-UPG-SYMS sym #f)
                  (not (memq sym r-upgs)))
             (eligible-first-splash-unit? sym))))

  (when (hash? etas)
    (for ([(sym eta-v) (in-hash etas)])
      (when (eligible-spike-sym? sym)
        (record-spike-eta! sym eta-v #f))))

  (for ([up (in-list p-upgs)]
        #:when (eligible-spike-sym? up))
    (define nd (lookup-sc2-tech-node up))
    (define slot (and nd (sc2-tech-node-producer-slot nd)))
    (define rslot
      (and slot (string->symbol (string-append (symbol->string slot) "-research"))))
    (define s-eta
      (or (and (hash? etas) (hash-ref etas up #f))
          (and rslot (hash? next-free) (hash-ref next-free rslot #f))
          (and slot (hash? next-free) (hash-ref next-free slot #f))))
    (when s-eta
      (record-spike-eta! up s-eta #f)))

  (when (frame-perception? fp)
    (define ag (frame-perception-ally-all-grid fp))
    (define av (spatial-grid-entries ag))
    (for ([i (in-range (spatial-grid-count ag))])
      (define ae (vector-ref av i))
      (define asym (fp-entry-sym ae))
      (when (and (not (eq? asym 'creep-tumor-burrowed))
                 (not (eq? asym 'creep-tumor))
                 (not (eq? asym 'creep-tumor-queen))
                 (or (fp-entry-bldg? ae)
                     (eq? asym 'colossus)
                     (eq? asym 'siege-tank)
                     (eq? asym 'lurker)
                     (eq? asym 'lurker-egg)))
        (define uh (fp-entry-unit ae))
        (when (hash? uh)
          (define bprog (hash-ref uh 'build-progress 1.0))
          (when (and (eligible-first-splash-unit? asym)
                     (real? bprog)
                     (>= (exact->inexact bprog) WE-SPIKE-HOLD-MIN-PROGRESS)
                     (< (exact->inexact bprog) SC2-BUILD-COMPLETE-PROGRESS))
            (define canon-s (if (eq? asym 'lurker-egg) 'lurker asym))
            (define dur (spike-item-duration-sec canon-s))
            (record-spike-eta! canon-s (* (- 1.0 (exact->inexact bprog)) dur) bprog))
          (define ords (hash-ref uh 'orders '()))
          (when (and (list? ords) (pair? ords))
            (for ([ord (in-list ords)] #:when (hash? ord))
              (define osym
                (or (hash-ref ord 'ability-sym #f)
                    (hash-ref ord 'sym #f)
                    (hash-ref ord 'upgrade #f)
                    (hash-ref ord 'unit #f)
                    (case asym
                      [(barracks-techlab barracks-tech-lab)
                       (if (not (memq 'stimpack r-upgs)) 'stimpack 'combat-shield)]
                      [(twilight-council)
                       (if (not (memq 'charge r-upgs)) 'charge 'blink)]
                      [(robotics-bay robotics-support-bay) 'extended-thermal-lance]
                      [(templar-archive templar-archives)  'psi-storm]
                      [(engineering-bay)                   'terran-infantry-weapons-1]
                      [(forge)                             'protoss-ground-weapons-1]
                      [(evolution-chamber)                 'zerg-missile-weapons-1]
                      [else #f])))
              (when (eligible-spike-sym? osym)
                (define p0 (or (hash-ref ord 'progress #f) (hash-ref uh 'order-progress #f)))
                (define e0 (hash-ref ord 'eta-sec #f))
                (cond
                  [(real? e0)
                   (record-spike-eta! osym e0 (if (real? p0) p0 #f))]
                  [(and (real? p0) (>= (exact->inexact p0) WE-SPIKE-HOLD-MIN-PROGRESS) (< (exact->inexact p0) 1.0))
                   (define dur (spike-item-duration-sec osym))
                   (record-spike-eta! osym (* (- 1.0 (exact->inexact p0)) dur) p0)]))))))))
  best-eta)

;; Returns `(values dedup-ready-th-pts raw-th-cnt live-mining-bases)` for completed grounded TownHalls.
(define *live-mining-bases-fp-memo-ht* (make-weak-hasheq))

(define (compute-live-mining-bases-and-th-pts/raw input fp r-bases r-geysers mw workers sec)
  (define anchors-ht (macro-step-input-anchors-xy input))
  (define mps (if (and (hash? anchors-ht) (list? (hash-ref anchors-ht 'mineral-patches #f)))
                  (hash-ref anchors-ht 'mineral-patches) '()))
  (define raw-ths
    (if (frame-perception? fp)
        (filter-map (lambda (th)
                      (and (hash? th) (not (eq? (hash-ref th 'flying? #f) #t)) (not (eq? (hash-ref th 'is-flying #f) #t))
                           (>= (exact->inexact (hash-ref th 'build-progress 1.0)) SC2-BUILD-COMPLETE-PROGRESS)
                           (real? (hash-ref th 'x #f)) (real? (hash-ref th 'y #f))
                           (list th (exact->inexact (hash-ref th 'x)) (exact->inexact (hash-ref th 'y)))))
                    (frame-perception-ally-ths fp))
        '()))
  (define dedup-ths
    (reverse (for/fold ([acc '()]) ([rec (in-list raw-ths)])
               (if (for/or ([ex (in-list acc)])
                     (<= (+ (sqr (- (second rec) (second ex))) (sqr (- (third rec) (third ex)))) 196.0)) ; physics: 14.0t^2 pad sep
                   acc (cons rec acc)))))
  (define gas-bldgs (if (frame-perception? fp) (frame-perception-ally-gas-bldgs fp) '()))
  (define live-cnt
    (cond
      [(and (hash? anchors-ht) (real? (hash-ref anchors-ht 'live-mining-bases #f)))
       (ht-int anchors-ht 'live-mining-bases 0)]
      [(pair? dedup-ths)
       (for/sum ([rec (in-list dedup-ths)])
         (define th (first rec)) (define tx (second rec)) (define ty (third rec))
         (define min-ok?
           (cond
             [(pair? mps)
              (>= (for/sum ([mp (in-list mps)] #:when (and (hash? mp) (real? (hash-ref mp 'x #f)) (real? (hash-ref mp 'y #f))))
                    (if (<= (+ (sqr (- (exact->inexact (hash-ref mp 'x)) tx)) (sqr (- (exact->inexact (hash-ref mp 'y)) ty))) 144.0) ; physics: 12.0t^2
                        (max 0.0 (exact->inexact (or (hash-ref mp 'mineral-contents #f) (hash-ref mp 'minerals #f) 0))) 0.0))
                  300.0)] ; physics: >= 300 local remaining minerals
             [(real? (or (hash-ref th 'remaining-minerals #f) (hash-ref th 'mineral-contents #f)))
              (>= (exact->inexact (or (hash-ref th 'remaining-minerals #f) (hash-ref th 'mineral-contents 0))) 300.0)] ; physics: >= 300M
             [(real? (hash-ref th 'ideal-harvesters #f)) (>= (ht-int th 'ideal-harvesters 16) 2)] ; physics: >= 1 live patch
             [else (not (and (= mw 0) (= r-geysers 0) (>= workers 6) (>= sec 480.0)))])) ; physics: depleted check
         (define gas-ok?
           (for/or ([gb (in-list gas-bldgs)]
                    #:when (and (hash? gb) (>= (exact->inexact (hash-ref gb 'build-progress 1.0)) SC2-BUILD-COMPLETE-PROGRESS)
                                (real? (hash-ref gb 'x #f)) (real? (hash-ref gb 'y #f))))
             (and (<= (+ (sqr (- (exact->inexact (hash-ref gb 'x)) tx)) (sqr (- (exact->inexact (hash-ref gb 'y)) ty))) 144.0) ; physics: 12.0t^2
                  (> (exact->inexact (or (hash-ref gb 'vespene #f) (hash-ref gb 'vespene-contents #f) 1500)) 0.0)
                  (> (ht-int gb 'ideal-harvesters 3) 0))))
         (if (or min-ok? gas-ok?) 1 0))]
      [(and (= mw 0) (= r-geysers 0) (>= workers 6) (>= sec 480.0)) 0] ; physics: all patches & geysers depleted
      [else (max 1 r-bases)]))
  (values (map (lambda (rec) (cons (second rec) (third rec))) dedup-ths) (length raw-ths) live-cnt))

(define (grounded-ths-memo-sig fp)
  (let loop ([ls (frame-perception-ally-ths fp)] [acc 0] [cnt 0]) ; physics: 0 initial hash accumulator
    (if (null? ls)
        (bitwise-xor acc (* 1009 cnt)) ; governor-param: 1009 grounded TownHall count multiplier
        (let ([th (car ls)])
          (if (and (hash? th)
                   (not (eq? (hash-ref th 'flying? #f) #t))
                   (not (eq? (hash-ref th 'is-flying #f) #t))
                   (>= (exact->inexact (hash-ref th 'build-progress 1.0)) SC2-BUILD-COMPLETE-PROGRESS)
                   (real? (hash-ref th 'x #f))
                   (real? (hash-ref th 'y #f)))
              (loop (cdr ls)
                    (bitwise-xor acc
                                 (+ (* 131 (inexact->exact (round (* 2.0 (exact->inexact (hash-ref th 'x)))))) ; physics: 0.5t lattice X
                                    (inexact->exact (round (* 2.0 (exact->inexact (hash-ref th 'y))))))) ; physics: 0.5t lattice Y
                    (add1 cnt))
              (loop (cdr ls) acc cnt))))))

(define (compute-live-mining-bases-and-th-pts input fp r-bases r-geysers mw workers sec)
  (define anchors-ht (macro-step-input-anchors-xy input))
  (if (not (frame-perception? fp))
      (compute-live-mining-bases-and-th-pts/raw input fp r-bases r-geysers mw workers sec)
      (let* ([mps (if (and (hash? anchors-ht) (list? (hash-ref anchors-ht 'mineral-patches #f)))
                      (hash-ref anchors-ht 'mineral-patches) '())]
             [lmb-ov (and (hash? anchors-ht) (hash-ref anchors-ht 'live-mining-bases #f))]
             [key-obj (if (pair? mps) mps fp)]
             [th-sig (if (pair? mps) (grounded-ths-memo-sig fp) 0)]
             [g-cnt (length (frame-perception-ally-gas-bldgs fp))]
             [cached (hash-ref *live-mining-bases-fp-memo-ht* key-obj #f)])
        (if (and (vector? cached)
                 (= (vector-ref cached 0) th-sig)
                 (= (vector-ref cached 1) g-cnt)
                 (eqv? (vector-ref cached 2) lmb-ov)
                 (= (vector-ref cached 3) r-bases))
            (values (vector-ref cached 4) (vector-ref cached 5) (vector-ref cached 6))
            (let-values ([(pts cnt lcnt)
                          (compute-live-mining-bases-and-th-pts/raw input fp r-bases r-geysers mw workers sec)])
              (hash-set! *live-mining-bases-fp-memo-ht* key-obj
                         (vector th-sig g-cnt lmb-ov r-bases pts cnt lcnt))
              (values pts cnt lcnt))))))

;; Computes total optimal live mineral harvester slots across owned ready grounded TownHalls
;; (`2 * live_patches` from `mineral-patches` or `ideal-harvesters`, falling back to `16 * live_bases`).
(define *optimal-live-mineral-slots-fp-memo-ht* (make-weak-hasheq))

(define (compute-optimal-live-mineral-slots/raw input fp dedup-ready-th-pts raw-grounded-th-cnt r-bases live-mining-bases)
  (define anchors-ht (macro-step-input-anchors-xy input))
  (define mps (if (and (hash? anchors-ht) (list? (hash-ref anchors-ht 'mineral-patches #f)))
                  (hash-ref anchors-ht 'mineral-patches) '()))
  (define fp-complete-ths? (>= raw-grounded-th-cnt r-bases))
  (cond
    [(and (hash? anchors-ht) (real? (hash-ref anchors-ht 'optimal-mineral-slots #f)))
     (max 0 (ht-int anchors-ht 'optimal-mineral-slots 0))]
    [(and fp-complete-ths? (pair? dedup-ready-th-pts) (pair? mps))
     (for/sum ([pt (in-list dedup-ready-th-pts)])
       (define tx (car pt))
       (define ty (cdr pt))
       (define live-p
         (for/sum ([mp (in-list mps)]
                   #:when (and (hash? mp) (real? (hash-ref mp 'x #f)) (real? (hash-ref mp 'y #f))))
           (if (and (<= (+ (sqr (- (exact->inexact (hash-ref mp 'x)) tx))
                           (sqr (- (exact->inexact (hash-ref mp 'y)) ty)))
                        144.0) ; physics: 12.0t^2 local mineral line radius
                    (> (exact->inexact (or (hash-ref mp 'mineral-contents #f)
                                           (hash-ref mp 'minerals #f) 0))
                       0.0))
               1 0)))
       (min SC2-IDEAL-WORKERS-PER-MINERAL-LINE (* 2 live-p)))] ; physics: 2 optimal harvesters per live patch
    [(and fp-complete-ths? (frame-perception? fp) (pair? (frame-perception-ally-ths fp))
          (ormap (lambda (th) (and (hash? th) (real? (hash-ref th 'ideal-harvesters #f))))
                 (frame-perception-ally-ths fp)))
     (define dedup-ths
       (reverse
        (for/fold ([acc '()]) ([th (in-list (frame-perception-ally-ths fp))]
                               #:when (and (hash? th)
                                           (not (eq? (hash-ref th 'flying? #f) #t))
                                           (not (eq? (hash-ref th 'is-flying #f) #t))
                                           (>= (exact->inexact (hash-ref th 'build-progress 1.0)) SC2-BUILD-COMPLETE-PROGRESS)
                                           (real? (hash-ref th 'x #f)) (real? (hash-ref th 'y #f))))
          (define tx (exact->inexact (hash-ref th 'x)))
          (define ty (exact->inexact (hash-ref th 'y)))
          (if (for/or ([ex (in-list acc)])
                (<= (+ (sqr (- tx (second ex))) (sqr (- ty (third ex)))) 196.0)) ; physics: 14.0t^2 pad sep
              acc (cons (list th tx ty) acc)))))
     (for/sum ([rec (in-list dedup-ths)])
       (max 0 (ht-int (first rec) 'ideal-harvesters SC2-IDEAL-WORKERS-PER-MINERAL-LINE)))]
    [(and (frame-perception? fp) (not fp-complete-ths?))
     (* SC2-IDEAL-WORKERS-PER-MINERAL-LINE (max r-bases live-mining-bases))] ; physics: incomplete synthetic fp falls back to r-bases
    [else
     (* SC2-IDEAL-WORKERS-PER-MINERAL-LINE live-mining-bases)]))

(define (compute-optimal-live-mineral-slots input fp dedup-ready-th-pts raw-grounded-th-cnt r-bases live-mining-bases)
  (define anchors-ht (macro-step-input-anchors-xy input))
  (if (not (frame-perception? fp))
      (compute-optimal-live-mineral-slots/raw input fp dedup-ready-th-pts raw-grounded-th-cnt r-bases live-mining-bases)
      (let* ([mps (if (and (hash? anchors-ht) (list? (hash-ref anchors-ht 'mineral-patches #f)))
                      (hash-ref anchors-ht 'mineral-patches) '())]
             [opt-ov (and (hash? anchors-ht) (hash-ref anchors-ht 'optimal-mineral-slots #f))]
             [key-obj (if (pair? mps) mps fp)]
             [cached (hash-ref *optimal-live-mineral-slots-fp-memo-ht* key-obj #f)])
        (if (and (vector? cached)
                 (equal? (vector-ref cached 0) dedup-ready-th-pts)
                 (eqv? (vector-ref cached 1) opt-ov)
                 (= (vector-ref cached 2) raw-grounded-th-cnt)
                 (= (vector-ref cached 3) r-bases)
                 (= (vector-ref cached 4) live-mining-bases))
            (vector-ref cached 5)
            (let ([res (compute-optimal-live-mineral-slots/raw input fp dedup-ready-th-pts raw-grounded-th-cnt r-bases live-mining-bases)])
              (hash-set! *optimal-live-mineral-slots-fp-memo-ht* key-obj
                         (vector dedup-ready-th-pts opt-ov raw-grounded-th-cnt r-bases live-mining-bases res))
              res)))))

;; Counts living grounded TownHalls with remaining mineral patches for W* physical capacity.
;; Never subtracts bases merely because threatened?=#t; discounts a TownHall ONLY if HP < 25%
;; under active lethal siege with 0 allied defenders.
(define (count-wstar-living-mineral-ths input fp r-bases exp-recovering?)
  (define anchors-ht (macro-step-input-anchors-xy input))
  (define mps (if (and (hash? anchors-ht) (list? (hash-ref anchors-ht 'mineral-patches #f)))
                  (hash-ref anchors-ht 'mineral-patches) '()))
  (define raw-ths
    (if (frame-perception? fp)
        (filter-map (lambda (th)
                      (and (hash? th) (not (eq? (hash-ref th 'flying? #f) #t)) (not (eq? (hash-ref th 'is-flying #f) #t))
                           (>= (exact->inexact (hash-ref th 'build-progress 1.0)) SC2-BUILD-COMPLETE-PROGRESS)
                           (real? (hash-ref th 'x #f)) (real? (hash-ref th 'y #f))
                           (list th (exact->inexact (hash-ref th 'x)) (exact->inexact (hash-ref th 'y)))))
                    (frame-perception-ally-ths fp))
        '()))
  (define dedup-ths
    (reverse (for/fold ([acc '()]) ([rec (in-list raw-ths)])
               (if (for/or ([ex (in-list acc)])
                     (<= (+ (sqr (- (second rec) (second ex))) (sqr (- (third rec) (third ex)))) 196.0)) ; physics: 14.0t^2 pad sep
                   acc (cons rec acc)))))
  (cond
    [(or (not (frame-perception? fp)) (null? dedup-ths) (< (length raw-ths) r-bases))
     (max 1 r-bases)]
    [else
     (define egrid (frame-perception-enemy-all-grid fp))
     (define agrid (frame-perception-ally-all-grid fp))
     (define cnt
       (for/sum ([rec (in-list dedup-ths)])
         (define th (first rec)) (define tx (second rec)) (define ty (third rec))
         (define has-mins?
           (cond
             [(pair? mps)
              (for/or ([mp (in-list mps)] #:when (and (hash? mp) (real? (hash-ref mp 'x #f)) (real? (hash-ref mp 'y #f))))
                (and (<= (+ (sqr (- (exact->inexact (hash-ref mp 'x)) tx)) (sqr (- (exact->inexact (hash-ref mp 'y)) ty))) 210.25) ; physics: 14.5t^2 gather radius
                     (> (exact->inexact (or (hash-ref mp 'mineral-contents #f) (hash-ref mp 'minerals 0))) 0.0)))] ; physics: >0 remaining minerals
             [(real? (or (hash-ref th 'remaining-minerals #f) (hash-ref th 'mineral-contents #f)))
              (> (exact->inexact (or (hash-ref th 'remaining-minerals #f) (hash-ref th 'mineral-contents 0))) 0.0)] ; physics: >0 remaining minerals
             [(real? (hash-ref th 'ideal-harvesters #f)) (> (ht-int th 'ideal-harvesters 16) 0)] ; physics: >=1 remaining mineral slot
             [else #t]))
         (define hp (exact->inexact (or (hash-ref th 'hp #f) (hash-ref th 'health 1500.0)))) ; physics: 1500 default TH HP
         (define mhp (max 1.0 (exact->inexact (or (hash-ref th 'max-hp #f) (hash-ref th 'health-max hp))))) ; physics: >=1.0 max HP
         (define doomed-under-siege?
           (and (< (/ hp mhp) 0.25) ; physics: <25% HP critical TownHall threshold
                (not (eq? (or (hash-ref th 'type #f) (hash-ref th 'unit-type #f)) 'planetary-fortress))
                (fp-grid-ormap-within egrid tx ty 14.0 ; physics: 14.0t active siege radius
                  (lambda (e _d2) (and (not (fp-entry-bldg? e)) (not (fp-entry-true-worker? e)))) #:include-bldgs? #f)
                (not (fp-grid-ormap-within agrid tx ty 18.0 ; physics: 18.0t local defender radius
                       (lambda (a _d2)
                         (and (not (fp-entry-true-worker? a))
                              (or (not (fp-entry-bldg? a))
                                  (memq (fp-entry-sym a) '(photon-cannon bunker spine-crawler planetary-fortress)))))
                       #:include-bldgs? #t))))
         (if (and has-mins? (not doomed-under-siege?)) 1 0)))
     (if (and (= cnt 0) exp-recovering?) (max 1 r-bases) cnt)]))

(define (count-protoss-home-gateways input fp n-gw)
  (cond
    [(not (frame-perception? fp)) n-gw]
    [else
     (define anchors-ht (macro-step-input-anchors-xy input))
     (define fp-nxs
       (filter-map
        (lambda (th)
          (and (hash? th) (real? (hash-ref th 'x #f)) (real? (hash-ref th 'y #f))
               (cons (exact->inexact (hash-ref th 'x)) (exact->inexact (hash-ref th 'y)))))
        (frame-perception-ally-ths fp)))
     (define nexus-pts
       (if (pair? fp-nxs)
           fp-nxs
           (if (hash? anchors-ht)
               (filter-map
                (lambda (k)
                  (define p (hash-ref anchors-ht k #f))
                  (and (pair? p) (real? (car p)) (real? (cdr p))
                       (cons (exact->inexact (car p)) (exact->inexact (cdr p)))))
                '(main base natural))
               '())))
     (define spatial-gws
       (filter
        (lambda (b)
          (and (hash? b)
               (memq (or (hash-ref b 'type #f) (hash-ref b 'unit-type #f)) '(gateway warp-gate))
               (real? (hash-ref b 'x #f)) (real? (hash-ref b 'y #f))))
        (frame-perception-ally-prod-bldgs fp)))
     (if (null? nexus-pts)
         n-gw
         (let ([home-spatial
                (for/sum ([b (in-list spatial-gws)])
                  (define bx (exact->inexact (hash-ref b 'x)))
                  (define by (exact->inexact (hash-ref b 'y)))
                  (if (for/or ([np (in-list nexus-pts)])
                        (<= (+ (sqr (- bx (car np))) (sqr (- by (cdr np)))) 900.0)) ; physics: <= 30.0t^2 home-territory Nexus radius
                      1
                      0))])
           (+ home-spatial (max 0 (- n-gw (length spatial-gws))))))]))

(define WE-BESIEGED-GEYSER-COOLDOWN-FRAMES 2688) ; physics: 120.0s (2688f at 22.4 fps) besieged-geyser rebuild cooldown
(define *geyser-base-history-table* (make-weak-hasheq))

(define (parse-dead-geyser-rec rec)
  (cond
    [(and (list? rec) (>= (length rec) 3) (real? (first rec)) (real? (second rec)) (real? (third rec)))
     (list (inexact->exact (round (first rec))) (exact->inexact (second rec)) (exact->inexact (third rec)))]
    [(and (hash? rec) (real? (hash-ref rec 'frame #f)) (real? (hash-ref rec 'x #f)) (real? (hash-ref rec 'y #f)))
     (list (inexact->exact (round (hash-ref rec 'frame)))
           (exact->inexact (hash-ref rec 'x))
           (exact->inexact (hash-ref rec 'y)))]
    [else #f]))

(define (compute-besieged-vents-from-deaths frame input fp dedup-ready-th-pts live-gs tracked-deaths)
  (define anchors-ht (macro-step-input-anchors-xy input))
  (define explicit-raw
    (if (hash? anchors-ht)
        (let ([r1 (hash-ref anchors-ht 'recent-dead-geysers '())]
              [r2 (hash-ref anchors-ht 'dead-geysers '())])
          (append (if (list? r1) r1 '()) (if (list? r2) r2 '())))
        '()))
  (define all-deaths
    (filter (lambda (d) (and (>= (- frame (first d)) 0) (< (- frame (first d)) WE-BESIEGED-GEYSER-COOLDOWN-FRAMES)))
            (append tracked-deaths (filter-map parse-dead-geyser-rec explicit-raw))))
  (cond
    [(null? all-deaths) (values 0 #f)]
    [else
     (define egrid (frame-perception-enemy-all-grid fp))
     (define agrid (frame-perception-ally-all-grid fp))
     (define (siege-outmatches-at? qx qy)
       (define has-siege-or-pf? #f)
       (define enemy-thr 0.0)
       (define local-def 0.0)
       (fp-grid-for-each-within egrid qx qy 15.0 ; physics: 15.0t Sieged Tank (13.0t) / PF contain threat radius
         (lambda (e _d2)
           (define esym (fp-entry-sym e))
           (when (memq esym '(siege-tank-sieged planetary-fortress))
             (set! has-siege-or-pf? #t))
           (when (or (fp-entry-combat? e)
                     (memq esym '(siege-tank-sieged siege-tank planetary-fortress bunker photon-cannon spine-crawler)))
             (set! enemy-thr (+ enemy-thr (fp-entry-val e)))))
         #:include-bldgs? #t)
       (when has-siege-or-pf?
         (fp-grid-for-each-within agrid qx qy 16.0 ; physics: 16.0t local base defender radius
           (lambda (a _d2)
             (when (and (not (fp-entry-true-worker? a))
                        (or (fp-entry-combat? a)
                            (memq (fp-entry-sym a) '(spine-crawler photon-cannon bunker planetary-fortress))))
               (set! local-def (+ local-def (fp-entry-val a)))))
           #:include-bldgs? #t))
       (and has-siege-or-pf? (> enemy-thr local-def)))
     (for/fold ([blocked 0] [safe-xy #f]) ([pt (in-list dedup-ready-th-pts)])
       (define tx (car pt)) (define ty (cdr pt))
       (define base-live-g
         (count (lambda (g)
                  (and (hash? g) (real? (hash-ref g 'x #f)) (real? (hash-ref g 'y #f))
                       (<= (+ (sqr (- (exact->inexact (hash-ref g 'x)) tx))
                              (sqr (- (exact->inexact (hash-ref g 'y)) ty))) 156.25))) ; physics: 12.5t^2 geyser-to-TH radius
                live-gs))
       (define free-v (max 0 (- SC2-GEYSERS-PER-BASE base-live-g)))
       (define base-ds
         (filter (lambda (d) (<= (+ (sqr (- (second d) tx)) (sqr (- (third d) ty))) 182.25)) ; physics: 13.5t^2 dead-geyser-to-TH radius
                 all-deaths))
       (if (and (> free-v 0) (pair? base-ds)
                (or (siege-outmatches-at? tx ty)
                    (for/or ([d (in-list base-ds)]) (siege-outmatches-at? (second d) (third d)))))
           (values (+ blocked free-v) safe-xy)
           (values blocked (if (and (> free-v 0) (not safe-xy)) pt safe-xy))))]))

(define (compute-besieged-geyser-cooldown-vents st input fp dedup-ready-th-pts)
  (define frame (macro-step-input-frame input))
  (cond
    [(or (not (frame-perception? fp)) (null? dedup-ready-th-pts))
     (values 0 #f)]
    [else
     (define live-gs (frame-perception-ally-gas-bldgs fp))
     (define cur-live-ht
       (for/hash ([g (in-list live-gs)]
                  #:when (and (hash? g) (real? (hash-ref g 'x #f)) (real? (hash-ref g 'y #f))))
         (define gx (exact->inexact (hash-ref g 'x)))
         (define gy (exact->inexact (hash-ref g 'y)))
         (define vesp (exact->inexact (or (hash-ref g 'vespene-contents #f) (hash-ref g 'vespene #f) 1000.0)))
         (values (or (hash-ref g 'tag #f) (cons gx gy)) (list gx gy vesp))))
     (define prev-rec (and st (hash-ref *geyser-base-history-table* st #f)))
     (define tracked-deaths
       (if (and (list? prev-rec) (= (length prev-rec) 3) (<= (first prev-rec) frame))
           (let* ([prev-ht (second prev-rec)]
                  [old-ds (third prev-rec)]
                  [new-ds (for/list ([(k v) (in-hash prev-ht)]
                                     #:when (and (not (hash-has-key? cur-live-ht k))
                                                 (> (third v) 20.0))) ; physics: > 20G remaining excludes natural depletion
                            (list frame (first v) (second v)))])
             (filter (lambda (d) (< (- frame (first d)) WE-BESIEGED-GEYSER-COOLDOWN-FRAMES))
                     (append new-ds old-ds)))
           '()))
     (when st
       (hash-set! *geyser-base-history-table* st (list frame cur-live-ht tracked-deaths)))
     (compute-besieged-vents-from-deaths frame input fp dedup-ready-th-pts live-gs tracked-deaths)]))

(define (plan-worker-and-expand! st ledger input bo-front #:goals [goals #f])
  (define race (macro-step-input-race input))
  (define enemy-race (macro-step-input-enemy-race input))
  (define frame (macro-step-input-frame input))
  (define sec (/ (exact->inexact frame) SC2-FASTER-FPS))
  (define rdy (macro-step-input-ready-bldg-counts input))
  (define tot (macro-step-input-total-bldg-counts input))
  (define etas (macro-step-input-in-progress-etas-sec input))
  (define fp (macro-step-input-perception input))
  (define owm (macro-step-input-owm input))
  (define sum (resolve-owm-summary owm))
  (define sig (if (owm-control-signals? owm) owm (owm-build-control-signals owm)))
  (define owm-present? (not (not owm)))

  (define mw (max 0 (macro-step-input-mineral-harvesters input)))
  (define workers (effective-worker-count-with-th-orders input))

  (define dedup-tot
    (dedup-in-progress-th-morph-bldgs rdy tot fp (macro-step-input-in-progress-etas-sec input)))
  (define r-bases
    (case race
      [(Zerg)    (count-equivalent-structures rdy 'hatchery)]
      [(Protoss) (count-equivalent-structures rdy 'nexus)]
      [else      (count-equivalent-structures rdy 'command-center)]))
  (define t-bases
    (case race
      [(Zerg)    (count-equivalent-structures dedup-tot 'hatchery)]
      [(Protoss) (count-equivalent-structures dedup-tot 'nexus)]
      [else      (count-equivalent-structures dedup-tot 'command-center)]))
  (define pend-bases (max 0 (- t-bases r-bases)))

  (define geyser-sym (race-geyser-sym race))
  (define-values (r-geysers pend-geysers occ-geyser-vents)
    (active-geyser-counts-for-input input))
  (define active-t-geysers (+ r-geysers pend-geysers))
  (define rich-geysers
    (min r-geysers
         (+ (if (frame-perception? fp) (fp-ally-rich-geyser-count fp) 0)
            (ht-int rdy (string->symbol (string-append (symbol->string geyser-sym) "-rich"))))))

  ;; 0b. Canonical Layer-3 -> Layer-4 Neural Directive (`goal-flow-simplex` + `goal-posture-simplex` + `nabla Phi_theta`)
  (define (build-fallback-we-goal-features)
    (define ally-sup-fb (estimate-ally-army-supply input workers))
    (define ally-val-fb (estimate-ally-army-value input ally-sup-fb))
    (define vis-val-fb (if (frame-perception? fp) (exact->inexact (fp-enemy-visible-army-val fp)) 0.0))
    (define bel-val-fb
      (max vis-val-fb
           (exact->inexact (owm-control-signals-believed-army-value sig))
           (exact->inexact (if sum (opponent-world-summary-believed-total-army-value sum) 0))))
    (define eb-fb
      (max 1
           (owm-estimated-enemy-bases owm)
           (if sum (opponent-world-summary-confirmed-bases sum) 1)))
    (define t2-fb
      (if (> (+ (count-equivalent-structures rdy 'lair)
                (count-equivalent-structures rdy 'factory)
                (count-equivalent-structures rdy 'twilight-council)
                (count-equivalent-structures rdy 'robotics-facility)
                (count-equivalent-structures rdy 'stargate))
             0)
          1.0 0.0)) ; physics: T2 tech unlocked
    (define t3-fb
      (if (> (+ (count-equivalent-structures rdy 'hive)
                (count-equivalent-structures rdy 'armory)
                (count-equivalent-structures rdy 'fusion-core)
                (count-equivalent-structures rdy 'ghost-academy)
                (count-equivalent-structures rdy 'robotics-bay)
                (count-equivalent-structures rdy 'templar-archive)
                (count-equivalent-structures rdy 'fleet-beacon))
             0)
          1.0 0.0)) ; physics: T3 tech unlocked
    (define r-upgs-fb (macro-step-input-researched-upgrades input))
    (make-belief-consistent-goal-features
     #:race race
     #:workers workers
     #:ready-bases (max 1 r-bases)
     #:ready-geysers r-geysers
     #:avail-min (resource-ledger-avail-min ledger)
     #:avail-gas (resource-ledger-avail-gas ledger)
     #:min-rate-sec (resource-ledger-m-rate-sec ledger)
     #:gas-rate-sec (resource-ledger-g-rate-sec ledger)
     #:our-bases (max 1 t-bases)
     #:enemy-estimated-bases eb-fb
     #:t2-ready t2-fb
     #:t3-ready t3-fb
     #:our-upgrade-count (if (list? r-upgs-fb) (length r-upgs-fb) 0)
     #:requires-anti-air? (or (owm-control-signals-requires-anti-air? sig)
                              (and sum (opponent-world-summary-requires-anti-air? sum)))
     #:ally-army-supply ally-sup-fb
     #:supply-used (macro-step-input-supply-used input)
     #:ally-army-val ally-val-fb
     #:visible-enemy-val vis-val-fb
     #:believed-enemy-val bel-val-fb
     #:imminent-enemy-supply (max (owm-control-signals-imminent-reachable-supply sig)
                                  (if sum (opponent-world-summary-imminent-reachable-supply sum) 0))
     #:power-spike-active (if (and (pair? r-upgs-fb) (>= ally-sup-fb 20.0)) 1.0 0.0) ; pro-data: researched upgrade + >= 20 army supply
     #:elapsed-sec sec))
  (define ledger-ndir-we (ledger-neural-directive ledger))
  (define eff-ndir-we
    (cond
      [(and (goal-activations? goals)
            (or (not (goal-directive? ledger-ndir-we))
                (not (eq? (goal-directive-activations ledger-ndir-we) goals))))
       (define fb-feats
         (or (and (goal-directive? ledger-ndir-we) (goal-directive-features ledger-ndir-we))
             (build-fallback-we-goal-features)))
       (define custom-dir
         (evaluate-canonical-goal-directive
          goals
          #:features fb-feats))
       (set-ledger-neural-directive! ledger custom-dir)
       custom-dir]
      [(goal-directive? ledger-ndir-we) ledger-ndir-we]
      [(goal-activations? goals)
       (define custom-dir
         (evaluate-canonical-goal-directive goals #:features (build-fallback-we-goal-features)))
       (set-ledger-neural-directive! ledger custom-dir)
       custom-dir]
      [else #f]))
  (define eff-goals-we
    (cond
      [(goal-activations? goals) goals]
      [(goal-directive? eff-ndir-we) (goal-directive-activations eff-ndir-we)]
      [else #f]))
  (define fsim-we (and (goal-directive? eff-ndir-we) (goal-directive-flow-simplex eff-ndir-we)))
  (define psim-we (and (goal-directive? eff-ndir-we) (goal-directive-posture-simplex eff-ndir-we)))
  (define sp-we   (and (goal-directive? eff-ndir-we) (goal-directive-shadow-prices eff-ndir-we)))
  (define w-workers-sim (if (and (flvector? fsim-we) (>= (flvector-length fsim-we) 6)) (flvector-ref fsim-we 0) 0.20)) ; governor-param: neutral 6-way worker share
  (define w-expand-sim  (if (and (flvector? fsim-we) (>= (flvector-length fsim-we) 6)) (flvector-ref fsim-we 1) 0.16)) ; governor-param: neutral 6-way expand share
  (define w-army-sim    (if (and (flvector? fsim-we) (>= (flvector-length fsim-we) 6)) (flvector-ref fsim-we 2) 0.20)) ; governor-param: neutral 6-way army share
  (define w-tinf-sim    (if (and (flvector? fsim-we) (>= (flvector-length fsim-we) 6)) (flvector-ref fsim-we 4) 0.15)) ; governor-param: neutral 6-way tech-infra share
  (define w-tupg-sim    (if (and (flvector? fsim-we) (>= (flvector-length fsim-we) 6)) (flvector-ref fsim-we 5) 0.15)) ; governor-param: neutral 6-way tech-upgrades share
  (define p-push-sim    (if (and (flvector? psim-we) (>= (flvector-length psim-we) 3)) (flvector-ref psim-we 0) 0.33)) ; governor-param: neutral 3-way push probability
  (define g-workers-raw (if (goal-activations? eff-goals-we) (goal-activations-workers eff-goals-we) 0.80)) ; governor-param: default 0.80 worker activation
  (define g-expand-raw  (if (goal-activations? eff-goals-we) (goal-activations-expand eff-goals-we) 0.55))  ; governor-param: default 0.55 expand activation
  (define g-push-raw    (if (goal-activations? eff-goals-we) (goal-activations-push eff-goals-we) 0.45))    ; governor-param: default 0.45 push activation
  (define g-hold-raw    (if (goal-activations? eff-goals-we) (goal-activations-hold eff-goals-we) 0.45))    ; governor-param: default 0.45 hold activation
  (define sp-workers-we (if (hash? sp-we) (exact->inexact (hash-ref sp-we 'workers 0.0)) 0.0))
  (define sp-army-we    (if (hash? sp-we) (exact->inexact (hash-ref sp-we 'army-parity 0.0)) 0.0))
  (define neural-combat-tech-share (+ w-army-sim w-tinf-sim w-tupg-sim))

  ;; 1. OWM Arrival Safety Floor (`S_safe`) & Continuous Situation Regime Inference
  (define ally-army-sup (estimate-ally-army-supply input workers))
  (define ally-val-est (estimate-ally-army-value input ally-army-sup))
  (define bel-enemy-val-raw
    (exact->inexact
     (max (owm-control-signals-believed-army-value sig)
          (if sum (opponent-world-summary-believed-total-army-value sum) 0))))
  (define bel-enemy-sup
    (max (/ bel-enemy-val-raw 75.0) ; physics: 100-val/1-sup raiders (Reapers/Banelings) weighted at true resource threat
         (exact->inexact
          (max (owm-control-signals-believed-army-supply sig)
               (if sum (opponent-world-summary-believed-total-army-supply sum) 0)))))
  (define imm-enemy-sup
    (exact->inexact
     (max (owm-control-signals-imminent-reachable-supply sig)
          (if sum (opponent-world-summary-imminent-reachable-supply sum) 0))))
  (define-values (home-val-34 home-val-18 home-sup-34 real-home-threat?)
    (fp-inner-home-threat-values fp (macro-step-input-anchors-xy input)))
  (define vis-near-sup
    (if real-home-threat?
        (max home-sup-34 (/ home-val-34 75.0)) ; physics: ~75 val/supply visible perimeter threat
        0.0))
  (define under-attack? real-home-threat?)
  (define imm-home-thr
    (if real-home-threat?
        (tanh (/ home-val-34 (max 200.0 (+ (* 0.70 ally-val-est) 150.0)))) ; physics: normalized perimeter threat ratio
        0.0))
  (define nat-pro-sec
    (/ (exact->inexact (pro-natural-frame enemy-race race)) SC2-FASTER-FPS))
  (define enemy-stopped-exp?
    (and (>= sec nat-pro-sec)
         (or (owm-control-signals-stopped-expanding? sig)
             (and sum (opponent-world-summary-stopped-expanding? sum)))
         (verified-enemy-stopped-expanding? owm fp race enemy-race frame)))
  (define owm-known-units
    (if sum (opponent-world-summary-known-unit-counts sum) (hasheq)))
  (define owm-cal-units (owm-calibrated-unit-counts owm))
  (define fp-enemy-units
    (if (and (frame-perception? fp) (hash? (frame-perception-enemy-counts fp)))
        (frame-perception-enemy-counts fp)
        (hasheq)))
  (define (enemy-unit-cnt sym)
    (max (ht-int owm-cal-units sym 0)
         (ht-int owm-known-units sym 0)
         (ht-int fp-enemy-units sym 0)))
  (define enemy-kb-we (if sum (opponent-world-summary-known-bldg-counts sum) (hasheq)))
  (define (enemy-bldg-cnt-we sym)
    (max (ht-int enemy-kb-we sym 0)
         (if (frame-perception? fp) (fp-enemy-count fp sym) 0)))
  (define anchors-ht (macro-step-input-anchors-xy input))
  (define enemy-est-bases
    (max 1
         (owm-estimated-enemy-bases owm)
         (owm-control-signals-estimated-bases sig)
         (if sum (opponent-world-summary-confirmed-bases sum) 1)))
  (define enemy-est-workers
    (max 0
         (owm-control-signals-estimated-workers sig)
         (if sum (opponent-world-summary-estimated-workers sum) 0)))
  (define raw-owm-rush-floor
    (max (owm-inferred-proxy-rush-floor owm)
         (owm-control-signals-inferred-proxy-rush-floor sig)
         (if sum (opponent-world-summary-rush-posterior-floor sum) 0.0)))
  (define e-rax-we (owm-or-fp-enemy-count owm fp 'barracks))
  (define e-rax-tl-we (owm-or-fp-enemy-count owm fp 'barracks-techlab))
  (define e-rax-rx-we (enemy-bldg-cnt-we 'barracks-reactor))
  (define e-reaper-we (enemy-unit-cnt 'reaper))
  (define e-marauder-we (enemy-unit-cnt 'marauder))
  (define confirmed-reaper-rush?
    (or (confirmed-early-reaper-rush? frame e-reaper-we e-rax-we e-rax-tl-we e-rax-rx-we e-marauder-we)
        (and (>= e-reaper-we 2) ; pro-data: >= 2 observed Reapers confirms multi-Reaper pressure
             (>= raw-owm-rush-floor 0.78))))  ; pro-data: >= 0.78 calibrated Reaper rush floor
  (define terran-reaper-rush-hold-we?
    (and (not (eq? (and (bo-front-result? bo-front) (bo-front-result-forced-posture bo-front)) 'cheese-commit))
         (terran-defer-starport-vs-reaper-rush?
          race frame (macro-step-input-unit-counts input)
          e-reaper-we e-rax-we e-rax-tl-we e-rax-rx-we e-marauder-we)))
  (define protoss-reaper-rush-hold-we?
    (protoss-early-reaper-rush-active?
     race frame (macro-step-input-unit-counts input)
     e-reaper-we e-rax-we e-rax-tl-we e-rax-rx-we e-marauder-we))
  ;; W52-P0-1A: Distinguish real confirmed early proxy/rush (>= 4.0 enemy combat supply near bases,
  ;; confirmed proxy production/cannon building <= 36t, worker rush, or confirmed 1-base high-prod scout)
  ;; from a harmless 1-worker scout or unconfirmed fog prior so Natural CC/Nexus/Hatch never stalls to 305s.
  (define home-combat-sup-36
    (if (frame-perception? fp)
        (let ([egrid (frame-perception-enemy-all-grid fp)]
              [seen (make-hasheq)]
              [sup-acc 0.0])
          (define (accum-combat-within! qx qy rad)
            (fp-grid-for-each-within
             egrid qx qy rad
             (lambda (e _d2)
               (when (and (fp-entry-combat? e)
                          (not (fp-entry-bldg? e))
                          (not (hash-has-key? seen e)))
                 (hash-set! seen e #t)
                 (set! sup-acc (+ sup-acc (max 0.5 (fp-entry-sup e))))))
             #:include-bldgs? #f))
          (for ([th (in-list (frame-perception-ally-ths fp))]
                #:when (and (hash? th)
                            (not (eq? (hash-ref th 'flying? #f) #t))
                            (not (eq? (hash-ref th 'is-flying #f) #t))
                            (real? (hash-ref th 'x #f))
                            (real? (hash-ref th 'y #f))))
            (accum-combat-within! (exact->inexact (hash-ref th 'x))
                                  (exact->inexact (hash-ref th 'y))
                                  WE-EARLY-PROXY-CHECK-RADIUS))
          (define nat-pt (and (hash? anchors-ht) (hash-ref anchors-ht 'natural #f)))
          (when (and (pair? nat-pt) (real? (car nat-pt)) (real? (cdr nat-pt)))
            (accum-combat-within! (exact->inexact (car nat-pt))
                                  (exact->inexact (cdr nat-pt))
                                  20.0)) ; physics: 20.0t Natural expansion pad combat check radius
          sup-acc)
        home-sup-34))
  (define confirmed-proxy-bldg-36?
    (or (and (frame-perception? fp)
             (let ([ts (frame-perception-threat-summary fp)])
               (and ts (threat-summary-proxy? ts))))
        (and (opponent-world-model? owm)
             (for/or ([rec (in-hash-values (opponent-world-model-known-bldgs owm))])
               (and (tracked-enemy-bldg-is-proxy? rec)
                    (not (memq (tracked-enemy-bldg-canon-type rec)
                               '(pylon engineering-bay))))))))
  (define worker-rush-confirmed?
    (or (and (bo-front-result? bo-front)
             (eq? (bo-front-result-forced-posture bo-front) 'defend-worker-rush))
        (and (frame-perception? fp)
             (let ([ts (frame-perception-threat-summary fp)])
               (and ts (threat-summary-worker-rush? ts))))))
  (define early-enemy-prim-prod-obs
    (+ e-rax-we
       (enemy-bldg-cnt-we 'gateway)
       (enemy-bldg-cnt-we 'warp-gate)))
  (define confirmed-1base-high-prod?
    (and (<= enemy-est-bases 1)
         (or (>= early-enemy-prim-prod-obs 3) ; pro-data: >= 3 confirmed 1-base Rax/Gateways marks real 1-base rush
             (and (eq? enemy-race 'Zerg)
                  (< sec 240.0) ; pro-data: < 4:00 1-base Zergling/Roach rush confirmation
                  (or (>= (enemy-unit-cnt 'zergling) 6) ; physics: >= 6 Zerglings on 1 base = 12-Pool rush
                      (>= (enemy-unit-cnt 'roach) 2)))))) ; physics: >= 2 Roaches on 1 base = 1-base Roach rush
  (define confirmed-early-proxy-or-rush?
    (or worker-rush-confirmed?
        confirmed-proxy-bldg-36?
        confirmed-reaper-rush?
        (>= home-combat-sup-36 WE-CONFIRMED-RUSH-COMBAT-SUP)
        confirmed-1base-high-prod?))
  (define unconfirmed-early-false-rush?
    (and (frame-perception? fp)
         (<= t-bases 1) ; pro-data: strictly 1-base early opening Natural expansion safeguard
         (< frame 6720) ; pro-data: < 5:00 early opening window (stale-blind-defend-rush? handles >= 5:00)
         (not confirmed-early-proxy-or-rush?)
         (< home-combat-sup-36 WE-UNBREACHED-NAT-MAX-COMBAT)
         (< imm-enemy-sup WE-CONFIRMED-RUSH-COMBAT-SUP)
         (not under-attack?)))
  (define proxy-p
    (cond
      [confirmed-reaper-rush? raw-owm-rush-floor]
      [unconfirmed-early-false-rush? 0.0] ; physics: 0 proxy bldgs & <3 combat sup near home never pins rush=0.99 from fog prior
      [(verified-proxy-or-missing-prod? owm fp enemy-race frame)
       (max 0.70 ; pro-data: >= 0.70 arrival probability on verified physical/scouted proxy
            raw-owm-rush-floor)]
      [else 0.0]))
  (define owm-raider-val
    (+ (* 100.0 (exact->inexact (enemy-unit-cnt 'reaper)))   ; physics: 50M/50G cliff-jumping Reaper raider value
       (* 200.0 (exact->inexact (enemy-unit-cnt 'mutalisk))) ; physics: 100M/100G flying Mutalisk pack value
       (* 75.0  (exact->inexact (enemy-unit-cnt 'baneling))) ; physics: 50M/25G volatile Baneling bust value
       (* 100.0 (exact->inexact (enemy-unit-cnt 'hellion)))  ; physics: 100M 4.25-speed Hellion runby value
       (* 80.0  (exact->inexact (enemy-unit-cnt 'adept)))))  ; physics: shade-transfer Adept harass weight
  (define raider-arrival-p
    (clamp-fl (/ owm-raider-val 700.0) 0.0 0.90)) ; physics: >= 700 mobile-raider value reaches any base with ~0.90 certainty
  (define sat-ramp (clamp-fl (/ (exact->inexact (- workers 20)) 40.0) 0.15 0.85)) ; pro-data: 20->60 worker safety ramp

  ;; Situation Regime Inference from OWM (2-base/sharp timing vs capital-air/passive turtle)
  (define enemy-static-fort-cnt
    (+ (enemy-bldg-cnt-we 'photon-cannon)
       (enemy-bldg-cnt-we 'shield-battery)
       (enemy-bldg-cnt-we 'planetary-fortress)
       (enemy-bldg-cnt-we 'bunker)
       (enemy-bldg-cnt-we 'spine-crawler)))
  (define turtle-cnt
    (max (owm-control-signals-enemy-siege-or-turtle-count sig)
         (if sum (opponent-world-summary-enemy-siege-or-turtle-count sum) 0)
         (quotient enemy-static-fort-cnt 2))) ; pro-data: >= 6 static fortifications (>= 3 pairs) marks fortified turtle wall
  (define cap-breakdown (owm-capital-and-siege-breakdown owm))
  (define cap-air-cnt
    (max (ht-fl cap-breakdown 'capital-air-count 0.0)
         (if (hash? anchors-ht) (ht-fl anchors-ht 'enemy-capital-air-count 0.0) 0.0)
         (exact->inexact
          (+ (enemy-unit-cnt 'battlecruiser)
             (enemy-unit-cnt 'carrier)
             (enemy-unit-cnt 'tempest)
             (enemy-unit-cnt 'brood-lord)
             (enemy-unit-cnt 'broodlord)
             (enemy-unit-cnt 'mothership)))))
  (define enemy-air-share (owm-signals-enemy-air-share owm))
  (define cap-air-turtle-regime?
    (and (or (>= cap-air-cnt WE-CAP-AIR-TURTLE-COUNT)
             ;; Harassment can account for all visible air value. Keep the
             ;; survival floor until we also see capital tech or fortifications.
             (and (>= enemy-air-share WE-CAP-AIR-SHARE-THRESH)
                  (or (>= (owm-signals-capital-air-share owm) 0.25) ; governor-param: same capital share as the ledger
                      (>= turtle-cnt 3)) ; pro-data: same siege threshold as anti-turtle posture
                  (< owm-raider-val 450.0))) ; physics: exclude fast Mutalisk/raider flocks when < 2 capital ships
         (< imm-home-thr WE-PASSIVE-TURTLE-THREAT-MAX)
         (not under-attack?)))

  (define enemy-t23-splash-val
    (+ (* 350.0 (exact->inexact (enemy-unit-cnt 'immortal))) ; physics: 275M/100G Immortal armored-breaker value
       (* 500.0 (exact->inexact (enemy-unit-cnt 'colossus))) ; physics: 300M/200G Colossus thermal-lance splash value
       (* 450.0 (exact->inexact (enemy-unit-cnt 'archon)))   ; physics: 100M/300G Archon psionic splash value
       (* 275.0 (exact->inexact (+ (enemy-unit-cnt 'siege-tank) ; physics: 150M/125G Siege Tank artillery value
                                   (enemy-unit-cnt 'siege-tank-sieged))))
       (* 375.0 (exact->inexact (+ (enemy-unit-cnt 'disruptor)  ; physics: 150M/150G Disruptor purification-nova value
                                   (enemy-unit-cnt 'disruptor-phased))))
       (* 300.0 (exact->inexact (+ (enemy-unit-cnt 'lurker)     ; physics: 150M/150G Lurker spine splash value
                                   (enemy-unit-cnt 'lurker-mp)
                                   (enemy-unit-cnt 'lurker-burrowed)
                                   (enemy-unit-cnt 'lurker-mp-burrowed))))))
  (define e-upgs
    (remove-duplicates
     (append (owm-calibrated-upgrades owm)
             (if (and (hash? owm) (list? (hash-ref owm 'upgrades #f)))
                 (hash-ref owm 'upgrades)
                 '())
             (if (and (hash? anchors-ht) (list? (hash-ref anchors-ht 'enemy-upgrades #f)))
                 (hash-ref anchors-ht 'enemy-upgrades)
                 '()))))
  (define anchor-max-upg
    (if (hash? anchors-ht)
        (max (ht-int anchors-ht 'enemy-max-atk-upg 0)
             (ht-int anchors-ht 'enemy-max-arm-upg 0)
             (ht-int anchors-ht 'enemy-max-shd-upg 0))
        0))
  (define ally-upg-score
    (upgrade-combat-tier-score (macro-step-input-researched-upgrades input)))
  (define enemy-upg-score
    (max (upgrade-combat-tier-score e-upgs)
         (if (>= anchor-max-upg 2) 2 anchor-max-upg))) ; physics: >= +2 observed weapon/armor/shield upgrade level
  (define enemy-upg-adv
    (max (exact->inexact (- enemy-upg-score ally-upg-score))
         (owm-control-signals-enemy-upgrade-advantage sig)))
  (define raw-scen-weights (owm-scenario-weights owm race))
  (define scen-weights
    (if (and (pair? raw-scen-weights) (memq enemy-race '(Protoss Terran Zerg)))
        raw-scen-weights
        (if (and owm-present? (memq enemy-race '(Protoss Terran Zerg)))
            (let* ([conf-g (max (owm-control-signals-confirmed-geysers sig)
                                (if sum (opponent-world-summary-confirmed-geysers sum) 0))]
                   [ebldgs (if sum (opponent-world-summary-known-bldg-counts sum) (hasheq))]
                   [tech-syms (for/list ([(k v) (in-hash ebldgs)]
                                         #:when (and (symbol? k) (real? v) (> v 0)))
                                k)])
              (infer-owm-scenario-weights race enemy-race sec enemy-est-bases conf-g
                                          tech-syms (>= proxy-p 0.45))) ; pro-data: >= 0.45 proxy posterior marks rush
            '())))
  (define p-timing-post
    (for/sum ([sc (in-list '(two-base-timing one-base-pressure-or-cheese defensive-anti-allin))])
      (define kv (assq sc scen-weights))
      (if kv (exact->inexact (cdr kv)) 0.0)))
  (define enemy-third-pro-sec
    (/ (exact->inexact (pro-third-frame enemy-race race)) SC2-FASTER-FPS))
  (define stalled-2base-timing?
    (and owm-present?
         (not cap-air-turtle-regime?)
         (>= sec WE-TWO-BASE-TIMING-SEC)
         (<= enemy-est-bases 2)
         (or enemy-stopped-exp?
             (and (>= sec (max WE-TWO-BASE-TIMING-SEC (+ enemy-third-pro-sec 30.0))) ; pro-data: >= 30s past enemy pro 3rd-base timing
                  (or (>= bel-enemy-val-raw 900.0) ; pro-data: >= 900 believed combat value marks real 2-base timing
                      (>= p-timing-post 0.45)))))) ; pro-data: >= 0.45 OWM posterior on <=2-base timing/all-in
  (define timing-home-breach?
    (and under-attack?
         (or (and (frame-perception? fp) (fp-enemy-near-th-26? fp))
             (>= home-val-18 100.0)))) ; physics: >= 100 inner-18t combat value marks active home breach
  (define enemy-greedy-econ-pre?
    (and owm-present?
         (>= sec WE-GREEDY-PARITY-START-SEC)
         (<= sec WE-GREEDY-PARITY-END-SEC)
         (>= enemy-est-workers WE-GREEDY-PARITY-ENEMY-WORKERS)
         (not timing-home-breach?)))
  (define army-upg-density-surge?
    (and owm-present?
         (not cap-air-turtle-regime?)
         (not enemy-greedy-econ-pre?)
         (<= enemy-est-bases 3) ; pro-data: <= 3 enemy bases marks genuine 2-to-3-base timing window (4+b is macro)
         (or (< frame 14784) ; pro-data: < 11:00 (14784f) timing ceiling prevents late-game W*=52 clamp
             (and timing-home-breach? (< r-bases 4))) ; physics: active breach on <4 own bases extends <=3b timing hold
         (>= bel-enemy-val-raw WE-TIMING-SURGE-ARMY-VAL)
         (or (>= enemy-upg-adv 1)
             (>= enemy-upg-score 2) ; pro-data: >= +2 enemy combat upgrades marks midgame power spike
             (>= enemy-t23-splash-val WE-TIMING-SPLASH-MIN-VAL))))
  (define enemy-explicit-prim-prod
    (+ e-rax-we
       (enemy-bldg-cnt-we 'gateway)
       (enemy-bldg-cnt-we 'warp-gate)))
  (define enemy-owm-prod-cnt
    (max (owm-control-signals-production-facility-count sig)
         (if sum (opponent-world-summary-production-facility-count sum) 0)))
  (define enemy-prim-prod
    (cond
      [(> enemy-explicit-prim-prod 0) enemy-explicit-prim-prod]
      [(memq enemy-race '(Terran Protoss))
       (max 0 (- enemy-owm-prod-cnt
                 (+ (enemy-bldg-cnt-we 'factory)
                    (enemy-bldg-cnt-we 'factory-flying)
                    (enemy-bldg-cnt-we 'starport)
                    (enemy-bldg-cnt-we 'starport-flying)
                    (enemy-bldg-cnt-we 'robotics-facility)
                    (enemy-bldg-cnt-we 'stargate))))]
      [else 0]))
  (define enemy-mass-prim-prod-surge?
    (and owm-present?
         (not cap-air-turtle-regime?)
         (<= enemy-est-bases 3) ; pro-data: <= 3 enemy bases marks genuine timing window (4+ bases is macro)
         (or (< workers 60) timing-home-breach?) ; pro-data: >= 60 unbreached workers never down-clamps W* to 46..52
         (or (< frame 9184) ; pro-data: < 6:50 (9184f) early/mid flood brake window before 7:00 3-4b macro Drone recovery
             (and timing-home-breach? (< r-bases 3))) ; physics: active breach on <3 own bases extends hold
         (or (and (<= sec WE-MASS-PRIM-PROD-EARLY-SEC) (>= enemy-prim-prod WE-MASS-PRIM-PROD-EARLY-MIN))
             (and (<= sec WE-MASS-PRIM-PROD-MID-SEC) (>= enemy-prim-prod WE-MASS-PRIM-PROD-MID-MIN))
             (and (<= enemy-est-bases 2) (>= enemy-prim-prod 8))))) ; pro-data: >= 8 Rax/Gateways on <=2b
  (define enemy-army-deficit-surge?
    (and owm-present?
         (not cap-air-turtle-regime?)
         (not enemy-greedy-econ-pre?)
         (<= enemy-est-bases 3) ; pro-data: <= 3 enemy bases marks genuine timing window (4+ bases is macro)
         (or (< workers 60) timing-home-breach?) ; pro-data: >= 60 unbreached workers never down-clamps W* to 46..52
         (or (< frame 9184) ; pro-data: < 6:50 (9184f) early/mid timing window (past 6:50 macro requires 3-4b saturation)
             (and timing-home-breach? (< r-bases 3))) ; physics: active breach on <3 own bases extends hold
         (>= bel-enemy-val-raw WE-DEFICIT-SURGE-MIN-ARMY-VAL)
         (>= bel-enemy-val-raw (* WE-DEFICIT-SURGE-ARMY-RATIO ally-val-est))))
  (define mass-prod-or-deficit-timing-surge?
    (or enemy-mass-prim-prod-surge? enemy-army-deficit-surge?))
  (define enemy-conf-bases-we
    (max (if sum (opponent-world-summary-confirmed-bases sum) 0)
         (owm-control-signals-confirmed-bases sig)))
  (define enemy-prod-stale-sec
    (max (owm-enemy-production-staleness-sec owm frame)
         (if (hash? anchors-ht) (ht-fl anchors-ht 'enemy-prod-staleness-sec 0.0) 0.0)))
  (define enemy-confirmed-t23-cnt
    (if (and owm-present?
             (>= sec WE-CONFIRM-SCOUT-START-SEC)
             (<= sec (max WE-CONFIRM-SCOUT-END-SEC 380.0))) ; pro-data: early/mid confirmation-scout & epistemic-caution window only
        (+ (for/sum ([bs (in-list '(lair hive hydralisk-den lurker-den lurker-den-mp spire greater-spire
                                    infestation-pit ultralisk-cavern nydus-network factory factory-flying
                                    starport starport-flying armory ghost-academy fusion-core
                                    twilight-council robotics-facility robotics-bay stargate fleet-beacon
                                    templar-archive dark-shrine))])
             (enemy-bldg-cnt-we bs))
           (for/sum ([us (in-list '(hydralisk lurker lurker-mp lurker-burrowed lurker-mp-burrowed
                                    mutalisk corruptor swarm-host infestor viper ultralisk brood-lord overseer
                                    hellion hellbat widow-mine widow-mine-burrowed cyclone siege-tank
                                    siege-tank-sieged thor medivac viking viking-fighter liberator
                                    liberator-ag banshee raven battlecruiser immortal warp-prism observer
                                    colossus disruptor oracle void-ray carrier tempest
                                    high-templar dark-templar archon mothership))])
             (enemy-unit-cnt us))
           (if (and (> (enemy-unit-cnt 'phoenix) 0)
                    (or (owm-real-phoenix-verified? owm) (>= (enemy-unit-cnt 'phoenix) 2)))
               (enemy-unit-cnt 'phoenix)
               0))
        0))
  (define forced-p-pre (and (bo-front-result? bo-front) (bo-front-result-forced-posture bo-front)))
  (define scouted-enemy-main-we?
    (and (opponent-world-model? owm) (owm-scouted-enemy-main? owm)))
  (define-values (confirm-scout-due? confirm-scout-priority)
    (compute-early-confirmation-scout-priority
     sec owm-present? enemy-conf-bases-we enemy-confirmed-t23-cnt
     enemy-prod-stale-sec enemy-owm-prod-cnt scouted-enemy-main-we?
     enemy-third-pro-sec cap-air-turtle-regime? forced-p-pre))
  ;; W70-P0-2: Safe-OWM Early Zerg Macro Window (2:15..4:30 / 135..270s):
  ;; When OWM confirms standard opponent macro (<= 1 1-base prod / <= 2 2-base prod, 0 proxy/rush/breach,
  ;; < 0.35 rush threat, < 600 believed army, and healthy goal-cortex econ+expand share), suppress
  ;; unconfirmed fog W*=25 down-clamping so Zerg paces smoothly to 31..34 Drones & 3 Hatcheries by 4:00,
  ;; while snapping immediately to W68's survival floor if OWM detects any aggression.
  (define zerg-safe-early-owm-macro-pre?
    (and (eq? race 'Zerg)
         (>= sec 135.0) ; pro-data: 2:15 (135s) post-Natural Zerg 2-to-3-base Drone ramp onset
         (<= sec 270.0) ; pro-data: 4:30 (270s) early Zerg 3-Hatchery 32..36 Drone benchmark ceiling
         (not worker-rush-confirmed?)
         (not confirmed-early-proxy-or-rush?)
         (not under-attack?)
         (<= home-val-18 0.0) ; physics: 0.0 inner-18t combat value confirms unbreached mineral lines
         (< home-val-34 BO-HOME-THREAT-VAL-34)
         (< home-combat-sup-36 WE-UNBREACHED-NAT-MAX-COMBAT)
         (not enemy-stopped-exp?)
         (<= proxy-p 0.0)
         (< raw-owm-rush-floor 0.35) ; governor-param: < 0.35 OWM rush posterior confirms safe macro opening
         (<= enemy-prim-prod (if (>= enemy-est-bases 2) 2 1)) ; pro-data: <= 1 normal 1-base prod (<= 2 on >=2 bases)
         (<= enemy-owm-prod-cnt (if (>= enemy-est-bases 2) 2 1)) ; pro-data: <= 1 total 1-base prod facility
         (< bel-enemy-val-raw WE-EARLY-SURVIVAL-MIN-THREAT)
         (< owm-raider-val 250.0) ; physics: < 250 raider value excludes multi-Reaper/Adepts/Lings raid
         (< imm-enemy-sup 4.0) ; physics: < 4.0 imminent enemy combat supply
         (not (memq forced-p-pre '(defend-worker-rush defend-rush cheese-commit)))
         (let ([pb-pre (and (bo-front-result? bo-front) (bo-front-result-active-playbook bo-front))])
           (not (and (bo-playbook? pb-pre) (bo-playbook-cheese-meta pb-pre))))
         (or (not eff-goals-we)
             (and (>= g-workers-raw WE-GOAL-WORKER-FLOOR)
                  (>= (+ w-workers-sim w-expand-sim) 0.14))))) ; governor-param: >= 0.14 combined simplex econ+expand share
  (define epistemic-unseen-prod-caution
    (if (and owm-present?
             (not cap-air-turtle-regime?)
             (not zerg-safe-early-owm-macro-pre?)
             (>= sec 210.0) ; pro-data: >= 3:30 opening scout expiry timing window
             (<= sec 380.0) ; pro-data: <= 6:20 1-to-2-base unseen flood arrival window
             (<= enemy-conf-bases-we 2) ; pro-data: <= 2 confirmed enemy bases
             (= enemy-confirmed-t23-cnt 0) ; physics: 0 confirmed T2/T3 tech implies mineral/T1 production focus
             (or (> enemy-prod-stale-sec 90.0) ; pro-data: > 90s production fog blackout
                 (and confirm-scout-due?
                      (<= enemy-conf-bases-we 1) ; pro-data: <= 1 confirmed enemy base past 3:30 with >= 45s fog risks 1-base flood
                      (>= enemy-prod-stale-sec WE-CONFIRM-SCOUT-STALE-SEC))))
        (let* ([stale-base (if (<= enemy-conf-bases-we 1) WE-CONFIRM-SCOUT-STALE-SEC 90.0)]
               [stale-r (clamp-fl (/ (- enemy-prod-stale-sec stale-base) 75.0) 0.0 1.0)]
               [win-r (min (clamp-fl (/ (- sec 210.0) 20.0) 0.0 1.0)
                           (clamp-fl (/ (- 395.0 sec) 25.0) 0.0 1.0))]
               [sig-f (owm-epistemic-fog-uncertainty
                       owm #:fog-staleness (clamp-fl (/ enemy-prod-stale-sec 150.0) 0.0 1.0))])
          (clamp-fl (* win-r (+ 0.60 (* 0.24 stale-r) (* 0.16 sig-f))) 0.0 0.92)) ; governor-param: continuous epistemic timing caution
        0.0))
  (define base-w-timing-regime
    (cond
      [mass-prod-or-deficit-timing-surge? 1.0]
      [(and stalled-2base-timing? army-upg-density-surge?) 1.0]
      [army-upg-density-surge?
       (clamp-fl (+ 0.72 ; governor-param: base timing weight on >= 2200 army + upgrade/splash surge
                    (if (>= enemy-upg-adv 1) 0.14 0.0)
                    (if (>= enemy-t23-splash-val 700.0) 0.14 0.0)) ; physics: >= 700 heavy splash/Immortal mass
                 0.0 1.0)]
      [stalled-2base-timing?
       (clamp-fl (+ 0.65 ; governor-param: base timing weight on <= 2 enemy bases past 4:30
                    (* 0.35 (clamp-fl (/ (- bel-enemy-val-raw 900.0) 1500.0) 0.0 1.0))) ; pro-data: 900->2400 army ramp
                 0.0 1.0)]
      [else 0.0]))
  (define w-timing-regime (max base-w-timing-regime epistemic-unseen-prod-caution))
  (define eff-fog-army-weight
    (cond
      [mass-prod-or-deficit-timing-surge? 1.0] ; physics: 100% fog-army weight under confirmed mass-prod or >=1.65x deficit
      [(> w-timing-regime 0.0)
       (+ WE-TIMING-FOG-ARMY-WEIGHT-LO
          (* (- WE-TIMING-FOG-ARMY-WEIGHT-HI WE-TIMING-FOG-ARMY-WEIGHT-LO)
             w-timing-regime))]
      [else WE-PASSIVE-FOG-ARMY-WEIGHT]))

  (define enemy-active-pressure?
    (or under-attack? (> proxy-p 0.0) enemy-stopped-exp? (>= owm-raider-val 450.0))) ; physics: >= 450 raider pack = active pressure
  (define p-arrival
    (max (if under-attack? 1.0 0.0)
         proxy-p
         raider-arrival-p
         (if enemy-stopped-exp? 0.95 0.0) ; pro-data: stopped-expanding opponent funnels resources to army
         (* 0.94 w-timing-regime) ; pro-data: sharp 2-base / +2 timing marches across map with high certainty
         sat-ramp))
  (define s-prim-prod-cap
    (max (if enemy-mass-prim-prod-surge?
             (* 4.5 (exact->inexact enemy-prim-prod)) ; physics: ~4.5 active combat supply output per mass Rax/Gateway wave
             0.0)
         (if (> epistemic-unseen-prod-caution 0.0)
             (* epistemic-unseen-prod-caution
                (max (/ (owm-upper-quantile-fog-army-value
                         owm #:risk-weight 0.75
                         #:fog-staleness (clamp-fl (/ enemy-prod-stale-sec 150.0) 0.0 1.0))
                        75.0) ; physics: ~75 resource value per unseen T1 combat supply
                     (+ 14.0 (* 0.16 (max 0.0 (- sec 210.0)))))) ; pro-data: 1-2 base unseen T1 production supply curve
             0.0)))
  (define s-enemy-eff
    (if enemy-active-pressure?
        (max vis-near-sup imm-enemy-sup s-prim-prod-cap (* (max WE-ACTIVE-ARMY-WEIGHT eff-fog-army-weight) bel-enemy-sup))
        (max vis-near-sup imm-enemy-sup s-prim-prod-cap (* eff-fog-army-weight bel-enemy-sup))))
  (define s-safe-base (* WE-SAFETY-PARITY-FACTOR s-enemy-eff p-arrival))
  (define s-safe-val-base (* 75.0 s-safe-base)) ; physics: 75 resource value per safety-floor supply unit
  (define-values (early-survival-pre? early-survival-pre-val early-survival-pre-sup)
    (compute-early-survival-army-floor
     sec bel-enemy-val-raw bel-enemy-sup imm-enemy-sup home-val-34
     enemy-est-bases enemy-owm-prod-cnt confirmed-early-proxy-or-rush?
     enemy-stopped-exp? under-attack? (>= home-combat-sup-36 WE-CONFIRMED-RUSH-COMBAT-SUP)
     cap-air-turtle-regime? forced-p-pre enemy-race))
  (define s-safe (max s-safe-base (if early-survival-pre? early-survival-pre-sup 0.0)))
  (define s-safe-val (max s-safe-val-base (if early-survival-pre? early-survival-pre-val 0.0)))

  ;; ZvP / ZvZ / ZvT 2-Base No-3rd-Base All-In Drone Brake (#5190961, #5191931, #5191935):
  ;; During 4:30..7:00 (270..420s -- preserving <= 4:00 32-Drone safe tempo), when the opponent
  ;; stays on <= 2 bases (0 confirmed/estimated 3rd TownHall) with explicit 2-base all-in tells
  ;; (>= 4 Gates/Rax, 2-Robo/Colossus, >= 3 Rax+Fact, Roach/Bane push, or <= 36 confirmed enemy workers),
  ;; exit peaceful droning, cap W* at 41..44 Drones, and shift Larvae immediately into combat units.
  (define zerg-2base-allin-tell?
    (or (>= enemy-prim-prod 4) ; pro-data: >= 4 Gateways/Barracks on <= 2 bases signals 2-base all-in
        (>= (enemy-bldg-cnt-we 'robotics-facility) 2) ; pro-data: >= 2 Robotics Facilities on <= 2 bases
        (> (enemy-bldg-cnt-we 'robotics-bay) 0) ; pro-data: 2-base Robotics Bay Colossus timing (#5191931)
        (> (enemy-unit-cnt 'colossus) 0) ; pro-data: active 2-base Colossus push (#5191931)
        (and (eq? enemy-race 'Terran)
             (>= (+ e-rax-we
                    (enemy-bldg-cnt-we 'factory)
                    (enemy-bldg-cnt-we 'factory-flying))
                 3)) ; pro-data: >= 3 Barracks+Factory on <= 2 bases without 3rd CC
        (and (eq? enemy-race 'Zerg)
             (or (>= (enemy-unit-cnt 'roach) 5) ; pro-data: >= 5 Roaches on <= 2 bases signals 2-base Roach push
                 (>= (enemy-unit-cnt 'baneling) 6) ; pro-data: >= 6 Banelings on <= 2 bases signals 2-base bust
                 (and (> (enemy-bldg-cnt-we 'roach-warren) 0)
                      (> (enemy-bldg-cnt-we 'baneling-nest) 0))))
        (and (> enemy-est-workers 0)
             (<= enemy-est-workers 36) ; pro-data: <= 36 enemy workers on <= 2 bases marks 2-base worker cut (#5190961)
             (or (<= enemy-est-workers 32) ; pro-data: <= 32 workers is an immediate 1.5-to-2-base worker cut
                 (>= sec 315.0) ; pro-data: >= 5:15 with <= 36 workers & 0 3rd base confirms stopped Probe/SCV scaling
                 enemy-stopped-exp?
                 scouted-enemy-main-we?
                 (>= enemy-owm-prod-cnt 4)
                 (>= bel-enemy-val-raw 900.0))))) ; pro-data: >= 900 believed combat value confirms 2-base build-up
  (define zerg-2base-allin-req-sup
    (max 28.0 ; pro-data: >= 28 standing combat supply minimum to hold 2-base 4-6 Gate / 3-Rax-Fact push
         s-safe
         bel-enemy-sup
         (/ bel-enemy-val-raw 70.0) ; physics: ~70 M+G combat value per supply on 2-base timing compositions
         (* 4.5 (exact->inexact enemy-prim-prod)))) ; physics: ~4.5 combat supply wave per active Gateway/Barracks
  (define zerg-2base-allin-drone-brake?
    (and (eq? race 'Zerg)
         owm-present?
         (not cap-air-turtle-regime?)
         (>= sec 270.0) ; pro-data: >= 4:30 (270s) keeps <= 4:00 32-Drone safe opening tempo intact
         (<= sec 420.0) ; pro-data: <= 7:00 (420s) 2-base all-in impact window
         (<= enemy-est-bases 2)
         (<= enemy-conf-bases-we 2)
         zerg-2base-allin-tell?
         (< ally-army-sup zerg-2base-allin-req-sup)))
  (define zerg-2base-allin-w-cap
    (min 44 (max 41 (+ 39 (min 5 r-geysers))))) ; pro-data: 41..44 Drone 2-base all-in defense ceiling
  ;; ZvZ post-13-12 / early <= 23-Drone mass-Roach counter-push brake (#5191935):
  (define zvz-low-drone-roach-counter-brake?
    (and (eq? race 'Zerg)
         (eq? enemy-race 'Zerg)
         owm-present?
         (>= sec 180.0) ; pro-data: >= 3:00 post-opening ZvZ Roach counter-push window
         (<= sec 420.0) ; pro-data: <= 7:00 early/mid ZvZ counter-push window
         (<= enemy-est-bases 2)
         (> enemy-est-workers 0)
         (<= enemy-est-workers 23) ; pro-data: <= 23 enemy Drones marks committed 1-to-2-base Roach counter-all-in
         (or (>= (enemy-unit-cnt 'roach) 5) ; physics: >= 5 Roaches confirms committed Roach wave
             (>= bel-enemy-val-raw 900.0)) ; physics: >= 900 believed combat value on <= 23 Drones
         (< ally-army-sup (max 16.0 s-safe bel-enemy-sup)))) ; pro-data: hold <= 24 Drones until standing Roach parity

  ;; 2. Strategic Posture & Bounded Playbook Lifecycle / Disrupted Catch-Up Resolution
  (define pb (and (bo-front-result? bo-front) (bo-front-result-active-playbook bo-front)))
  (define cheese-meta (and (bo-playbook? pb) (bo-playbook-cheese-meta pb)))
  (define handoff (and (bo-front-result? bo-front) (bo-front-result-handoff bo-front)))
  (define (valid-non-origin-pt? x y)
    (and (real? x)
         (real? y)
         (> (+ (sqr (exact->inexact x)) (sqr (exact->inexact y))) 9.0))) ; physics: > 3.0t from (0,0) excludes dummy origin coords
  (define (dedup-map-pts pts [min-sep-d2 100.0]) ; physics: 10.0t^2 deduplicates same-pad TownHall records
    (for/fold ([acc '()])
              ([pt (in-list pts)]
               #:when (and (pair? pt) (valid-non-origin-pt? (car pt) (cdr pt))))
      (define px (exact->inexact (car pt)))
      (define py (exact->inexact (cdr pt)))
      (if (for/or ([q (in-list acc)])
            (<= (+ (sqr (- px (car q))) (sqr (- py (cdr q)))) min-sep-d2))
          acc
          (cons (cons px py) acc))))
  (define explicit-enemy-main-pt
    (and (hash? anchors-ht)
         (let ([em (or (hash-ref anchors-ht 'enemy-main #f)
                       (hash-ref anchors-ht 'enemy-start #f)
                       (and (real? (hash-ref anchors-ht 'enemy-x #f))
                            (real? (hash-ref anchors-ht 'enemy-y #f))
                            (cons (hash-ref anchors-ht 'enemy-x) (hash-ref anchors-ht 'enemy-y))))])
           (and (pair? em)
                (valid-non-origin-pt? (car em) (cdr em))
                (cons (exact->inexact (car em)) (exact->inexact (cdr em)))))))
  (define explicit-enemy-nat-pt
    (and (hash? anchors-ht)
         (let ([en (hash-ref anchors-ht 'enemy-natural #f)])
           (and (pair? en)
                (valid-non-origin-pt? (car en) (cdr en))
                (or (not explicit-enemy-main-pt)
                    (> (+ (sqr (- (exact->inexact (car en)) (car explicit-enemy-main-pt)))
                          (sqr (- (exact->inexact (cdr en)) (cdr explicit-enemy-main-pt))))
                       196.0)) ; physics: > 14.0t^2 from explicit enemy main pad
                (cons (exact->inexact (car en)) (exact->inexact (cdr en)))))))
  (define fp-enemy-nat-alive?
    (and (frame-perception? fp)
         (let* ([raw-eth-pts
                 (for/list ([eth (in-list (frame-perception-enemy-ths fp))]
                            #:when (and (hash? eth)
                                        (valid-non-origin-pt? (hash-ref eth 'x #f)
                                                              (hash-ref eth 'y #f))))
                   (cons (exact->inexact (hash-ref eth 'x))
                         (exact->inexact (hash-ref eth 'y))))]
                [eth-pts (dedup-map-pts raw-eth-pts)])
           (or (>= (length eth-pts) 2) ; physics: >= 2 distinct visible enemy TownHalls confirms Natural/expansion
               (and explicit-enemy-nat-pt
                    (for/or ([pt (in-list eth-pts)])
                      (<= (+ (sqr (- (car pt) (car explicit-enemy-nat-pt)))
                             (sqr (- (cdr pt) (cdr explicit-enemy-nat-pt))))
                          100.0))) ; physics: <= 10.0t^2 from explicit enemy natural pad
               (and explicit-enemy-main-pt
                    (for/or ([pt (in-list eth-pts)])
                      (define d2 (+ (sqr (- (car pt) (car explicit-enemy-main-pt)))
                                    (sqr (- (cdr pt) (cdr explicit-enemy-main-pt)))))
                      (and (> d2 196.0) ; physics: > 14.0t^2 away from verified enemy main pad (never dummy 152,152!)
                           (<= d2 3025.0)))))))) ; physics: <= 55.0t^2 keeps check within enemy expansion cluster
  (define enemy-natural-alive?
    (or (if cheese-meta
            (>= enemy-conf-bases-we 2) ; pro-data: cheese-commit requires >= 2 confirmed enemy bases (not unconfirmed fog prior)
            (>= enemy-est-bases 2))
        fp-enemy-nat-alive?
        (and (hash? anchors-ht)
             (or (eq? (hash-ref anchors-ht 'enemy-natural-alive? #f) #t)
                 (and (list? (hash-ref anchors-ht 'enemy-base-pts #f))
                      (>= (length (dedup-map-pts (hash-ref anchors-ht 'enemy-base-pts))) 2))))))
  (define cheese-hit-ht (and cheese-meta (bo-cheese-meta-hit-trigger cheese-meta)))
  (define cheese-hit-min-sec
    (if (hash? cheese-hit-ht)
        (ht-fl cheese-hit-ht 'min-sec (ht-fl cheese-hit-ht 'hit-min-sec 0.0))
        0.0))
  (define cheese-key-unit-req
    (and (hash? cheese-hit-ht)
         (let ([ku (hash-ref cheese-hit-ht 'key-unit-req #f)])
           (and (symbol? ku) ku))))
  (define cheese-min-pivot-frame
    (max 4480 ; pro-data: >= 200.0s (4480f) baseline earliest 1-base cheese natural-pivot floor
         (inexact->exact (ceiling (* (+ cheese-hit-min-sec 20.0) SC2-FASTER-FPS))))) ; pro-data: >= (hit-min-sec + 20s) * 22.4 preserves 1st timing wave
  (define cheese-first-key-unit-in-flight?
    (and cheese-key-unit-req
         (= (max (count-equivalent-units (macro-step-input-unit-counts input) cheese-key-unit-req)
                 (ht-int (macro-step-input-produced-unit-counts input) cheese-key-unit-req 0)
                 (ht-int (macro-engine-state-produced-units st) cheese-key-unit-req 0))
            0)
         (hash? etas)
         (> (ht-fl etas cheese-key-unit-req 0.0) 0.0)))
  (define cheese-nat-pivot-due?
    (and cheese-meta
         ;; Matching an enemy natural is a recovery rule for one-base play.
         ;; An established two-base timing already has its natural. Keep its
         ;; budget until the build branches, hands off or reaches its deadline.
         (not (and (memq (bo-playbook-archetype pb) '(two-base-timing roach-ravager-timing))
                   (>= r-bases 2))) ; physics: Main and completed Natural
         (>= frame cheese-min-pivot-frame)
         (not cheese-first-key-unit-in-flight?)
         enemy-natural-alive?))
  (define forced-p (and (bo-front-result? bo-front) (bo-front-result-forced-posture bo-front)))
  (define handoff-cap-expired?
    (or cheese-nat-pivot-due?
        (eq? forced-p 'macro-expand)
        (and handoff
             (> (bo-handoff-spec-worker-cap-release-sec handoff) 0.0)
             (>= sec (bo-handoff-spec-worker-cap-release-sec handoff)))
        (and cheese-meta
             (> (bo-cheese-meta-fallback-macro-sec cheese-meta) 0.0)
             (>= sec (bo-cheese-meta-fallback-macro-sec cheese-meta)))))
  (define handoff-active?
    (or (not (bo-front-result? bo-front))
        (bo-front-result-handoff-active? bo-front)))
  (define br-reason (and (bo-front-result? bo-front) (bo-front-result-branched-reason bo-front)))
  (define cheese-followup?
    (not (not (memq br-reason '(cheese-fallback-followup cheese-deflected-followup cheese-rush-defend enemy-air-or-cloak-tech?)))))
  (define own-nat-pro-sec
    (/ (exact->inexact (pro-natural-frame race enemy-race)) SC2-FASTER-FPS))
  (define graduated-early-pressure?
    (or cheese-followup?
        (and cheese-meta handoff-cap-expired?)
        (and handoff
             (> (bo-handoff-spec-worker-cap-release-sec handoff) 0.0)
             handoff-cap-expired?)
        (and handoff-active?
             (< r-bases 2)
             (>= sec (+ own-nat-pro-sec 35.0))))) ; pro-data: >= 35s past pro natural on 1 ready base = delayed graduation
  (define post-pressure-catchup?
    (and graduated-early-pressure?
         (not (eq? forced-p 'defend-worker-rush))
         (< home-val-34 WE-CATCHUP-SAFE-HOME-VAL)
         (or (< r-bases 2)
             (< t-bases (if (eq? race 'Zerg)
                            (max enemy-est-bases (min 3 (+ enemy-est-bases 1))) ; pro-data: Zerg post-pressure catch-up targets 3rd Hatchery parity
                            enemy-est-bases)))))

  (define bilat (extract-bilateral-attrition input))
  (define own-workers-lost (ht-int bilat 'own-workers-lost 0))
  (define enemy-happy-bases
    (max 1 (if sum (opponent-world-summary-happy-expected-bases sum) enemy-est-bases)))
  (define enemy-workers-killed
    (max (ht-int bilat 'enemy-workers-killed 0)
         (if sum (opponent-world-summary-workers-killed sum) 0)))
  (define net-workers-killed-diff
    (ht-signed-int bilat 'net-workers-killed-diff (- enemy-workers-killed own-workers-lost)))
  (define net-resources-lost-diff
    (ht-signed-fl bilat 'net-resources-lost-diff 0.0))
  (define own-recent-60s-lost
    (ht-fl bilat 'own-recent-60s-lost-val 0.0))
  (define rolling-60s-trade-ratio
    (ht-fl bilat 'rolling-60s-trade-ratio 1.0))
  (define econ-lead-consolidating?
    (and (>= net-workers-killed-diff WE-ECON-LEAD-NET-WORKERS)
         (> net-resources-lost-diff WE-ECON-LEAD-NET-RES-DIFF)
         (not under-attack?)
         (< imm-home-thr WE-PASSIVE-TURTLE-THREAT-MAX)))
  (define attrition-bleeding-breaker?
    (and (>= own-recent-60s-lost WE-ATTRITION-BLEED-LOST-VAL)
         (< rolling-60s-trade-ratio WE-ATTRITION-BLEED-MAX-RATIO)
         (not under-attack?)
         (< imm-home-thr WE-PASSIVE-TURTLE-THREAT-MAX)))
  (void enemy-happy-bases)

  (define spike-eta-sec (compute-imminent-power-spike-eta-sec input))
  (define pre-spike-hold-active?
    (and spike-eta-sec
         (> spike-eta-sec 0.0)
         (<= spike-eta-sec WE-SPIKE-HOLD-MAX-ETA-SEC)
         (< imm-home-thr WE-SPIKE-HOLD-MAX-HOME-THR)
         (< (macro-step-input-supply-used input) 180))) ; pro-data: < 180 supply holds push for <=18s power spike

  (define enemy-combat-val-within-32t-of-bases
    (if (frame-perception? fp)
        (let ([egrid (frame-perception-enemy-all-grid fp)]
              [ths (frame-perception-ally-ths fp)]
              [seen (make-hasheq)]
              [tot-v 0.0])
          (for ([th (in-list ths)]
                #:when (and (hash? th)
                            (not (eq? (hash-ref th 'flying? #f) #t))
                            (not (eq? (hash-ref th 'is-flying #f) #t))
                            (real? (hash-ref th 'x #f))
                            (real? (hash-ref th 'y #f))))
            (fp-grid-for-each-within
             egrid
             (exact->inexact (hash-ref th 'x))
             (exact->inexact (hash-ref th 'y))
             32.0 ; physics: 32.0t active base-perimeter rush threat radius
             (lambda (e _d2)
               (when (and (not (fp-entry-bldg? e))
                          (not (fp-entry-true-worker? e))
                          (not (hash-has-key? seen e)))
                 (hash-set! seen e #t)
                 (set! tot-v (+ tot-v (fp-entry-val e)))))
             #:include-bldgs? #f))
          tot-v)
        0.0))
  (define active-base-perim-rush-threat?
    (or (>= enemy-combat-val-within-32t-of-bases BO-HOME-THREAT-VAL-34)
        (and under-attack?
             (or (>= home-val-34 BO-HOME-THREAT-VAL-34)
                 (> home-val-18 0.0)))
        (and (> home-sup-34 0.0)
             (> home-sup-34 ally-army-sup)))) ; physics: enemy army locally superior at home
  (define stale-blind-defend-rush?
    (and (eq? forced-p 'defend-rush)
         (>= frame 6720) ; pro-data: >= 5:00 (6720f) requires active base-perimeter threat to hold defend-rush
         (not active-base-perim-rush-threat?)
         (or (frame-perception? fp)
             (>= ally-army-sup bel-enemy-sup)
             (>= (resource-ledger-avail-min ledger) 400)) ; physics: verified empty perimeter, army parity, or >= 400M bank
         (or (>= ally-army-sup (if (>= enemy-est-bases 3) 12.0 16.0)) ; pro-data: >= 12/16 standing army supply breaks blind defend-rush freeze
             (and (>= (resource-ledger-avail-min ledger) 400) ; physics: >= 400M bank with saturated bases
                  (>= workers (* SC2-IDEAL-WORKERS-PER-MINERAL-LINE (max 1 r-bases)))))))
  (define rush-scope-inner-or-midgame?
    (or (<= r-bases 3) ; pro-data: <= 3 bases early/midgame rush defense window
        (< sec 600.0) ; pro-data: < 10:00 midgame timing window (outer >38t already filtered by fp-inner-home-threat-values)
        (>= home-val-34 BO-HOME-THREAT-VAL-34))) ; physics: >= 175 combat value within 34t of inner <=38t home bases
  (define neural-hold-override?
    (and (goal-activations? eff-goals-we)
         (>= g-hold-raw 0.72) ; governor-param: >= 0.72 neural hold head requests defensive consolidation
         (< g-push-raw 0.28))) ; governor-param: < 0.28 suppressed push head inhibits premature counter-timing
  (define posture
    (cond
      [(eq? forced-p 'defend-worker-rush) 'defend-worker-rush]
      [(and rush-scope-inner-or-midgame?
            (or (not post-pressure-catchup?)
                (and (eq? forced-p 'defend-rush) active-base-perim-rush-threat?) ; physics: active home perimeter breach never yields defend-rush to catchup
                (and (eq? br-reason 'cheese-rush-defend)
                     (eq? forced-p 'defend-rush)
                     (>= imm-enemy-sup 6.0) ; physics: >= 6 imminent enemy supply keeps emergency rush defense active
                     (< ally-army-sup (* 0.85 s-safe)))) ; governor-param: uncovered rush deficit
            (or (and (eq? forced-p 'defend-rush)
                     (not stale-blind-defend-rush?)
                     (not unconfirmed-early-false-rush?)
                     (or (<= r-bases 3) ; pro-data: <= 3 bases allows forced BO rush posture
                         (< sec 600.0) ; pro-data: < 10:00 allows forced BO rush posture
                         (>= home-val-34 BO-HOME-THREAT-VAL-34)))
                (and under-attack?
                     (>= home-val-34 BO-HOME-THREAT-VAL-34)
                     (< ally-army-sup (max 4.0 s-safe))))) ; physics: >= 175 val rush outnumbering local defenders
       'defend-rush]
      [(and cheese-meta
            (not handoff-cap-expired?)
            (< sec (bo-cheese-meta-fallback-macro-sec cheese-meta)))
       'cheese-commit]
      [(and (or (and (>= turtle-cnt 3) (>= t-bases enemy-est-bases)) ; pro-data: >= 3 static/siege = turtle
                (and (>= cap-air-cnt WE-CAP-AIR-TURTLE-COUNT) (>= r-bases 3) (< imm-home-thr WE-PASSIVE-TURTLE-THREAT-MAX)))
            (not under-attack?))
       'anti-turtle]
      [(and (not pre-spike-hold-active?)
            (not attrition-bleeding-breaker?)
            (or (and (not econ-lead-consolidating?)
                     (goal-activations? eff-goals-we)
                     (> bel-enemy-sup 0.0)
                     (or (and (>= g-push-raw 0.56) ; governor-param: >= 0.56 neural push activation timing
                              (>= ally-army-sup (max 24.0 (* 1.20 bel-enemy-sup)))) ; pro-data: >= 24 supply & >= 1.20x army lead
                         (and (>= g-push-raw 0.74) ; governor-param: >= 0.74 strong neural push timing spike
                              (>= p-push-sim 0.55) ; governor-param: >= 0.55 posture-simplex push dominance
                              (>= ally-army-sup (max 22.0 (* 0.95 bel-enemy-sup)))))) ; pro-data: >= 22 supply & >= 0.95x parity on active spike
                (and (not neural-hold-override?)
                     (>= workers 40)                         ; pro-data: >= 40 workers mature 2-3 base timing
                     (> bel-enemy-sup 0.0)
                     (>= ally-army-sup
                         (max 36.0
                              (* (if econ-lead-consolidating? 1.55 1.35) ; pro-data: consolidate econ lead until >= 1.55x lead
                                 (max 16.0 bel-enemy-sup)))))
                (and (not neural-hold-override?)
                     (not econ-lead-consolidating?)
                     (>= net-workers-killed-diff 8) ; pro-data: >= 8 net worker kills punish window when army leads
                     (> bel-enemy-sup 0.0)
                     (>= ally-army-sup (max 24.0 (* 1.25 bel-enemy-sup)))) ; pro-data: >= 24 supply & >= 1.25x army lead
                (owm-control-signals-swarm-host-cooldown-window? sig)))
       'counter-timing]
      [else 'macro-expand]))
  (set-macro-engine-state-last-posture! st posture)

  ;; 3. Target Bases (`B*`) & Situation-Conditioned Worker Target (`W*`)
  (define max-bases-cap
    (cond
      [(and (eq? posture 'cheese-commit) cheese-meta (not handoff-cap-expired?))
       (bo-cheese-meta-max-bases cheese-meta)]
      [(and handoff (bo-handoff-spec-max-bases handoff) (not handoff-cap-expired?))
       (bo-handoff-spec-max-bases handoff)]
      [else (max 8 (min 12 enemy-est-bases))])) ; sc2-constant: 8-base standard map cap, up to 12 to match split-map opponent

  (define-values (early-survival-active? early-survival-val-floor _early-survival-sup-floor)
    (compute-early-survival-army-floor
     sec bel-enemy-val-raw bel-enemy-sup imm-enemy-sup home-val-34
     enemy-est-bases enemy-owm-prod-cnt confirmed-early-proxy-or-rush?
     enemy-stopped-exp? under-attack? active-base-perim-rush-threat?
     cap-air-turtle-regime? posture enemy-race))
  (define early-survival-deficit?
    (and early-survival-active?
         (< ally-val-est early-survival-val-floor)))
  (define zerg-safe-early-owm-macro?
    (and zerg-safe-early-owm-macro-pre?
         (not early-survival-deficit?)
         (not active-base-perim-rush-threat?)
         (not (memq posture '(defend-worker-rush defend-rush cheese-commit)))))
  (define threat-covered?
    (and (not early-survival-deficit?)
         (>= ally-army-sup (* 0.85 s-safe)) ; governor-param: >= 0.85x safety supply parity
         (or (<= w-timing-regime 0.0)
             (>= ally-val-est (* 0.85 s-safe-val))))) ; governor-param: >= 0.85x resource-value parity vs timing push
  (define timing-hold-active?
    (and (> w-timing-regime 0.0) (not threat-covered?)))
  (define confirmed-timing-hold-pre?
    (and (> base-w-timing-regime 0.0) (not threat-covered?)))
  (define zerg-4b-unpressured-5th-ok?
    (and (eq? race 'Zerg)
         (>= r-bases 4)
         (>= enemy-est-bases 3) ; pro-data: >= 3-base opponent is macro war, unlocking Zerg 5th macro Hatchery
         (>= workers 56) ; pro-data: >= 56 Drones on 4 bases (87.5% mineral sat) funds 5th Hatchery Larva production
         (or (>= r-bases 5)
             (< bel-enemy-val-raw 3400.0)) ; pro-data: < 3400 enemy army value before 5th Hatchery (yields to upgrades vs >= 3400 deathball)
         (not under-attack?)
         (not active-base-perim-rush-threat?)
         (<= home-val-34 0.0))) ; physics: 0.0 enemy value within 34t of home bases
  (define zerg-unpressured-curve-ok?
    (and (eq? race 'Zerg)
         (not early-survival-deficit?)
         (or (not confirmed-timing-hold-pre?) zerg-4b-unpressured-5th-ok?)
         (not zerg-2base-allin-drone-brake?)
         (not zvz-low-drone-roach-counter-brake?)
         (not under-attack?)
         (not active-base-perim-rush-threat?)
         (not (memq posture '(defend-rush defend-worker-rush cheese-commit)))
         (<= home-val-34 0.0))) ; physics: 0.0 enemy value within 34t of home bases
  (define pro-bases
    (pro-target-bases-at race enemy-race frame
                         #:scenario-weights (and (pair? scen-weights) scen-weights)
                         #:threat-covered? (or threat-covered? zerg-unpressured-curve-ok?)))
  (define pro-w-now (pro-target-workers-at race enemy-race frame))
  (define zerg-fourth-min-w
    (min 44 (max 38 (inexact->exact (floor (- pro-w-now 2.0)))))) ; pro-data: 38..44w before 4th Hatch (respects 41w ZvZ curve)
  (define zerg-ahead-bonus
    (if (and (eq? race 'Zerg)
             (not timing-hold-active?)
             (or (< t-bases 3)
                 (>= workers (if (= t-bases 3) zerg-fourth-min-w 48)))) ; pro-data: 48w before 5th+ Hatch
        1
        0))
  (define econ-lead-base-bonus
    (if (and econ-lead-consolidating?
             threat-covered?
             (>= workers 28)) ; pro-data: >= 28w with >= 6 net worker lead consolidates +1 safe expansion
        1
        0))
  (define owm-match-bases
    (+ enemy-est-bases
       (max zerg-ahead-bonus econ-lead-base-bonus (if (eq? posture 'anti-turtle) 1 0))))

  (define anchor-mps-we
    (if (and (hash? anchors-ht) (list? (hash-ref anchors-ht 'mineral-patches #f)))
        (hash-ref anchors-ht 'mineral-patches)
        '()))
  (define anchor-geysers-we
    (if (and (hash? anchors-ht) (list? (hash-ref anchors-ht 'geysers #f)))
        (hash-ref anchors-ht 'geysers)
        '()))
  (define eff-mps-we
    (if (pair? anchor-mps-we)
        anchor-mps-we
        (if (frame-perception? fp)
            (let* ([ag (frame-perception-ally-all-grid fp)]
                   [av (spatial-grid-entries ag)])
              (for/fold ([acc '()]) ([i (in-range (spatial-grid-count ag))])
                (define ae (vector-ref av i))
                (define uh (fp-entry-unit ae))
                (if (and (hash? uh)
                         (memq (or (hash-ref uh 'type #f) (hash-ref uh 'unit-type #f) (fp-entry-sym ae))
                               '(mineral-field mineral-field-750 rich-mineral-field rich-mineral-field-750
                                 purifier-mineral-field purifier-mineral-field-750
                                 purifier-rich-mineral-field purifier-rich-mineral-field-750
                                 lab-mineral-field lab-mineral-field-750
                                 battle-station-mineral-field battle-station-mineral-field-750)))
                    (cons uh acc)
                    acc)))
            '())))
  (define-values (min-half-deplete-sec expiring-bases tot-rem-min)
    (if (frame-perception? fp)
        (if (pair? eff-mps-we)
            (fp-base-half-depletion-horizon-sec fp eff-mps-we)
            (fp-base-half-depletion-horizon-sec fp))
        (values +inf.0 0 +inf.0)))
  (define-values (dedup-ready-th-pts raw-grounded-th-cnt live-mining-bases)
    (compute-live-mining-bases-and-th-pts input fp r-bases r-geysers mw workers sec))
  (define optimal-live-mineral-slots
    (compute-optimal-live-mineral-slots input fp dedup-ready-th-pts raw-grounded-th-cnt r-bases live-mining-bases))
  (define optimal-live-mineral-plus-gas-slots
    (+ optimal-live-mineral-slots
       (* SC2-IDEAL-WORKERS-PER-GEYSER (max 0 (- r-geysers rich-geysers)))
       (* 2 rich-geysers))) ; physics: live mineral slots + 3/std + 2/rich geyser slots
  (define uncamped-exp-pad-available?
    (and (not (and (hash? anchors-ht)
                   (or (eq? (hash-ref anchors-ht 'uncamped-expand-available? #t) #f)
                       (eq? (hash-ref anchors-ht 'all-exp-pads-camped? #f) #t))))
         #t))
  (define check-depletion-horizon-we?
    (and (= pend-bases 0)
         (< t-bases max-bases-cap)
         (>= sec 240.0))) ; pro-data: >= 4:00 (240s) active expansion-eligible depletion-horizon check
  (define ally-rem-mining-val
    (if (and check-depletion-horizon-we? (frame-perception? fp) (pair? eff-mps-we))
        (fp-ally-remaining-mining-value fp eff-mps-we anchor-geysers-we)
        +inf.0))
  (define econ-horizon-ratio
    (if (and check-depletion-horizon-we? owm-present? (< ally-rem-mining-val +inf.0))
        (owm-economic-horizon-ratio
         owm
         #:ally-remaining-mining-val ally-rem-mining-val
         #:ally-minerals (macro-step-input-minerals input)
         #:ally-gas (macro-step-input-gas input)
         #:frame frame)
        1.0)) ; physics: 1.0 neutral horizon parity when OWM or patch inventory is absent
  (define map-mp-cnt-we
    (max (length eff-mps-we)
         (if (hash? anchors-ht) (ht-int anchors-ht 'map-mp-count 0) 0))) ; physics: full-map mineral patch count
  (define any-mp-below-880?
    (and check-depletion-horizon-we?
         (for/or ([mp (in-list eff-mps-we)] #:when (hash? mp))
           (define mc (or (hash-ref mp 'mineral-contents #f)
                          (hash-ref mp 'minerals #f)
                          (hash-ref mp 'contents #f)))
           (and (real? mc) (> mc 0) (< (exact->inexact mc) 880.0))))) ; physics: < 880M confirms active harvest below fresh 900M/1500M/1800M patch start
  (define patch-depletion-sample-valid?
    (and (pair? eff-mps-we)
         (> ally-rem-mining-val 0.0) ; physics: 0.0 = absent patch contents in synthetic fixtures (0-patch bases use mined-out-emergency-expand?)
         (or (>= map-mp-cnt-we 24) ; physics: >= 24 patches confirms full multi-base map mineral inventory
             (>= (length eff-mps-we) (* 6 (max 1 r-bases))) ; physics: >= 6 patches/base confirms full local mineral-line fixture
             (> expiring-bases 0)
             (< min-half-deplete-sec 180.0)))) ; physics: < 180s half-depletion horizon confirms active base depletion
  (define critical-depletion-horizon-due?
    (and patch-depletion-sample-valid?
         (= pend-bases 0)
         (< t-bases max-bases-cap)
         (< (macro-step-input-supply-used input) SC2-MAX-SUPPLY) ; sc2-constant: < 200 max supply
         uncamped-exp-pad-available?
         (not early-survival-deficit?)
         (not active-base-perim-rush-threat?)
         (not (and under-attack? (>= home-val-18 100.0))) ; physics: < 100 inner-18t enemy value confirms unbreached bases
         (not (memq posture '(defend-worker-rush cheese-commit)))
         (>= r-bases 1)
         (>= sec 240.0) ; pro-data: >= 4:00 post-opening critical mining-depletion horizon check
         (or (> expiring-bases 0)
             (< min-half-deplete-sec 150.0) ; physics: < 150s half-depletion horizon confirms active line exhaustion
             (< optimal-live-mineral-slots (* SC2-IDEAL-WORKERS-PER-MINERAL-LINE r-bases))) ; physics: >= 1 patch physically mined out
         (< ally-rem-mining-val WE-DEPLETION-HORIZON-MIN-VAL)))
  (define depletion-horizon-expand-due?
    (or critical-depletion-horizon-due?
        (and patch-depletion-sample-valid?
             (= pend-bases 0)
             (< t-bases max-bases-cap)
             (< (macro-step-input-supply-used input) SC2-MAX-SUPPLY) ; sc2-constant: < 200 max supply
             uncamped-exp-pad-available?
             (not early-survival-deficit?)
             (not active-base-perim-rush-threat?)
             (not (and under-attack? (>= home-val-18 100.0))) ; physics: < 100 inner-18t enemy value confirms unbreached bases
             (not (memq posture '(defend-worker-rush cheese-commit)))
             (>= r-bases 2)
             (or handoff-active? (>= sec 360.0)) ; pro-data: >= 6:00 or post-BO handoff split-map mining-horizon asymmetry window
             threat-covered?
             (or any-mp-below-880?
                 (> expiring-bases 0)
                 (< min-half-deplete-sec 150.0)) ; physics: < 150s half-depletion horizon or active harvest confirms depleting bases
             (< (/ ally-rem-mining-val (exact->inexact (max 1 r-bases))) 8500.0) ; physics: < 8500 remaining M+2G/base confirms active depletion
             (< econ-horizon-ratio WE-ECON-HORIZON-RATIO-THRESH))))
  (define enemy-within-24t-of-th?
    (if (and (frame-perception? fp) (pair? dedup-ready-th-pts))
        (let ([egrid (frame-perception-enemy-all-grid fp)])
          (for/or ([pt (in-list dedup-ready-th-pts)])
            (fp-grid-ormap-within
             egrid (car pt) (cdr pt) 24.0 ; physics: 24.0t TownHall defense perimeter
             (lambda (e _d2)
               (and (not (fp-entry-bldg? e)) (not (fp-entry-true-worker? e))))
             #:include-bldgs? #f)))
        (and under-attack? (>= home-val-18 100.0)))) ; physics: >= 100 inner-18t combat value fallback
  (define total-live-mineral-patches
    (quotient optimal-live-mineral-slots 2)) ; physics: 2 optimal mineral harvesters per live mineral patch
  ;; A newly completed natural can have a partial mineral sample. Apply
  ;; the same post-opening check as the depletion forecast before giving
  ;; a replacement base survival priority over the first defenders.
  (define mined-out-emergency-expand?
    (and check-depletion-horizon-we?
         (>= r-bases 1)
         (or (< live-mining-bases (min 2 t-bases)) ; physics: initial bases mined out (< 2 live mining bases)
             (and (>= r-bases 2)
                  (< total-live-mineral-patches WE-MINED-OUT-PATCH-MIN-CNT) ; physics: < 12 live patches (<= 1.5 mining bases left)
                  (>= (resource-ledger-avail-min ledger) 300) ; physics: >= 300M funds Hatchery/expand immediately
                  (<= home-val-18 0.0) ; physics: 0.0 inner-18t enemy value confirms unbreached mineral lines
                  uncamped-exp-pad-available?)
             (and (>= r-bases 2)
                  (or (< optimal-live-mineral-slots (* SC2-IDEAL-WORKERS-PER-MINERAL-LINE r-bases)) ; physics: patches physically depleted below full line
                      (< live-mining-bases r-bases))
                  (< (exact->inexact optimal-live-mineral-slots)
                     (* 0.70 (exact->inexact workers))) ; physics: optimal mineral slots < 70% of live workers
                  (>= (resource-ledger-avail-min ledger) 300) ; physics: >= 300M funds expansion immediately
                  uncamped-exp-pad-available?)
             (and (>= t-bases 2) (= r-geysers 0) (> (ht-int tot geyser-sym 0) 0) (>= sec 480.0))))) ; physics: all built geysers depleted
  (define th-lead-sec (race-townhall-half-deplete-lead-sec race))
  (define raw-halving?
    (or (<= min-half-deplete-sec th-lead-sec) (> expiring-bases 0)))
  (define post-halving-slots
    (+ (* 16.0 (max 0.5 (- (exact->inexact t-bases)
                           (* 0.5 (exact->inexact (max 1 expiring-bases)))))) ; physics: -8 mineral slots per halving base
       (* 3.0 (exact->inexact r-geysers)))) ; physics: 3 Vespene harvesters per ready geyser
  (define patch-halving-due?
    (and raw-halving?
         (>= (exact->inexact workers) (* 0.90 post-halving-slots)))) ; physics: expand when workers fill >=90% of post-halving slots

  (define map-pinned? (owm-offensive-map-pin? fp owm))
  (define sat-ratio
    (/ (exact->inexact workers)
       (exact->inexact (max 1 (* SC2-IDEAL-WORKERS-PER-MINERAL-LINE (max 1 r-bases))))))
  (define neural-proactive-expand-pre?
    (and eff-ndir-we
         (>= t-bases 2)
         (not early-survival-deficit?)
         (not active-base-perim-rush-threat?)
         (>= g-expand-raw 0.72) ; governor-param: >= 0.72 strong neural expand head activation
         (>= w-expand-sim 0.20))) ; governor-param: >= 0.20 conserved 6-way simplex expand share
  (define base-eff-sat-thresh
    (if (or map-pinned? cap-air-turtle-regime? econ-lead-consolidating?)
        WE-PINNED-SAT-THRESH
        WE-STANDARD-SAT-THRESH))
  (define eff-sat-thresh
    (cond
      [neural-proactive-expand-pre?
       (max 0.62 (- base-eff-sat-thresh 0.12))] ; governor-param: -0.12 saturation threshold acceleration under strong neural expand drive
      [(and (eq? race 'Zerg) (= r-bases 4) (>= sec 445.0) zerg-unpressured-curve-ok?) ; pro-data: >= 7:25 unpressured 4b Zerg unlocks 5th Hatch at >= 56w (87.5% mineral sat)
       (min base-eff-sat-thresh 0.87)]
      [else base-eff-sat-thresh]))
  (define sat-expand-due?
    (and (>= r-bases 1)
         (= pend-bases 0)
         (cond
           [(< r-bases 3) #t]
           [(and (or cap-air-turtle-regime?
                     (and econ-lead-consolidating?
                          threat-covered?
                          (or (eq? race 'Zerg)
                              (>= sec 365.0) ; pro-data: >= 6:05 post-benchmark 4th TH window
                              (>= workers 54) ; pro-data: >= 54w full 3-base mineral+gas saturation
                              (>= net-workers-killed-diff WE-ECON-LEAD-NET-WORKERS)))) ; pro-data: confirmed >= 6 net worker kill lead unlocks 4th base consolidation
                 (= r-bases 3))
            (and (or (>= sec 330.0) (>= workers 42)) ; pro-data: >= 5:30 or >= 42w proactive 4th base on turtle or Zerg econ lead
                 (>= ally-army-sup (* 0.45 s-safe)))] ; governor-param: >= 0.45x safety floor before non-surge 4th base
           [(and cap-air-turtle-regime? (< t-bases 7))
            (and (or (>= sec 420.0) (>= workers 50)) ; pro-data: >= 7:00 or >= 50w proactive 5th-7th base vs passive turtle
                 (>= ally-army-sup (* 0.60 s-safe)))] ; governor-param: >= 0.60x safety floor before non-surge 5th-7th base
           [(= r-bases 3) (or (and (eq? race 'Zerg) (>= workers 46)) (>= sec 365.0) (>= workers 54))] ; pro-data: P/T 4th TH waits past 6:05 army benchmark unless >= 54w
           [else          (or (>= sec (if zerg-4b-unpressured-5th-ok? 445.0 455.0)) (>= workers 60))]) ; pro-data: >= 7:25 unpressured Zerg / >= 7:35 or >= 60w unlocks 5th base saturation
         (>= sat-ratio eff-sat-thresh)))
  ;; Zerg open Larvae represent ~60M/Larva of immediate production capacity, not idle float!
  (define larva-spend-headroom
    (if (eq? race 'Zerg)
        (* 60 (ledger-open-slot-count ledger 'larva)) ; physics: ~60M/larva immediate morph capacity
        0))
  (define eff-bank-surge-min
    (if cap-air-turtle-regime?
        WE-CAP-AIR-BANK-SURGE-MIN
        WE-BANK-SURGE-EXPAND-MIN))
  (define bank-surge-due?
    (and (>= r-bases 2)
         (>= (- (resource-ledger-avail-min ledger) larva-spend-headroom)
             (if (and (or enemy-active-pressure? timing-hold-active?) (not threat-covered?))
                 WE-DUAL-EXPAND-BANK-MIN ; physics: under active enemy pressure without parity, expand only on >= 1800M surge
                 eff-bank-surge-min))))

  ;; Proactive 5th-7th base map-control curve vs passive capital-air / turtle
  (define cap-air-proactive-bases
    (if (and cap-air-turtle-regime?
             (>= r-bases 2)
             (or threat-covered?
                 (and (< t-bases 4) (>= ally-army-sup (* 0.45 s-safe))) ; governor-param: proactive 3rd-4th base vs slow capital fleet
                 (and (< t-bases 7) (>= ally-army-sup (* 0.60 s-safe)) (>= sat-ratio WE-PINNED-SAT-THRESH)) ; governor-param: saturated 5th-7th base map control
                 bank-surge-due?))
        (min 7
             (if bank-surge-due?
                 (max (add1 t-bases)
                      (min 7 (+ enemy-est-bases (if (>= cap-air-cnt WE-CAP-AIR-TURTLE-COUNT) 1 0))))
                 (add1 r-bases)))
        1))
  (define catchup-desired-bases
    (if post-pressure-catchup?
        (max 2 (min max-bases-cap
                    (if (eq? race 'Zerg)
                        (max enemy-est-bases (min 3 (+ enemy-est-bases 1))) ; pro-data: Zerg catch-up targets 3rd Hatchery parity
                        enemy-est-bases)))
        1))
  (define unbreached-terran-3rd-cc-due?
    (and (eq? race 'Terran)
         (= t-bases 2)
         (= pend-bases 0)
         (not early-survival-deficit?)
         (or (>= frame 7392) ; pro-data: >= 5:30 (7392f) universal unbreached Terran 3rd CC timing window
             (and (>= frame 6720) ; pro-data: >= 5:00 (6720f) when opponent is already on >= 3 bases (e.g. TvZ macro)
                  (>= enemy-est-bases 3)))
         (not active-base-perim-rush-threat?)
         (not (and under-attack? (>= home-val-18 100.0))) ; physics: < 100 inner-18t combat value confirms unbreached bases
         (not enemy-stopped-exp?)
         (or (and (>= ally-army-sup (if (>= enemy-est-bases 3) 12.0 16.0)) ; pro-data: >= 12..16 standing army supply holds Terran 2-base ramp
                  (>= workers (if (>= enemy-est-bases 3) 32 34))) ; pro-data: >= 32..34 SCVs on 2 bases sustains 3rd CC
             (and (>= (- (resource-ledger-avail-min ledger) larva-spend-headroom) 400) ; physics: >= 400M funded CC with saturated 2 bases
                  (>= workers (* SC2-IDEAL-WORKERS-PER-MINERAL-LINE (max 1 r-bases)))))
         (< (macro-step-input-supply-used input) SC2-MAX-SUPPLY))) ; sc2-constant: < 200 max supply
  ;; W58-P1-4D (#5185277) + W70-P0-2: Ensure unbreached Zerg on 2 Hatcheries places its 3rd Hatchery
  ;; promptly (at >= 24 Drones & >= 2:40 when OWM confirms safe macro, or >= 26 Drones / >= 4:00 post-bailout).
  (define unbreached-zerg-3rd-hatch-due?
    (and (eq? race 'Zerg)
         (= t-bases 2)
         (= pend-bases 0)
         (not early-survival-deficit?)
         (not (memq posture '(defend-worker-rush cheese-commit)))
         (or (not cheese-meta) handoff-cap-expired?)
         (not active-base-perim-rush-threat?)
         (not (and under-attack? (>= home-val-18 100.0))) ; physics: < 100 inner-18t combat value confirms unbreached bases
         (> (count-equivalent-structures tot 'spawning-pool) 0)
         (or (and (not enemy-stopped-exp?)
                  (or (not timing-hold-active?)
                      (>= ally-army-sup (max 8.0 (* 0.55 s-safe))))) ; governor-param: >= 0.55x parity or no timing hold
             (>= ally-army-sup (max 10.0 (* 0.85 s-safe)))) ; governor-param: >= 0.85x parity unlocks 3rd Hatch even vs stalled enemy
         (or (and zerg-safe-early-owm-macro?
                  (>= workers 24) ; pro-data: >= 24 Drones under confirmed safe OWM starts 3rd Hatchery on tempo
                  (>= frame 3584)) ; pro-data: >= 2:40 (3584f) LotV Pro 3rd Hatchery timing
             (and (>= workers WE-ZERG-3RD-HATCH-MIN-DRONES)
                  (or graduated-early-pressure?
                      (>= frame WE-ZERG-3RD-HATCH-EARLY-FRAME)))
             (and graduated-early-pressure?
                  (>= frame WE-ZERG-3RD-HATCH-BAIL-FRAME))
             (and (>= (count-zerg-extra-tech-structures tot) ZERG-PRE3RD-MAX-EXTRA-TECH)
                  (>= frame WE-ZERG-3RD-HATCH-BAIL-FRAME)))
         (< (macro-step-input-supply-used input) SC2-MAX-SUPPLY))) ; sc2-constant: < 200 max supply
  ;; W55-P1-4B (#5185274 6 vs 12 bases): Past 8:00 (10752f), whenever unbreached at home
  ;; with healthy standing army (ally-army-sup >= 38), boost 4th/5th/6th+ expansion target B*
  ;; to match max(pro-bases, enemy-est-bases) or replace depleted mineral lines (< 60% slots/base).
  (define active-base-mineral-slot-ratio
    (/ (exact->inexact optimal-live-mineral-slots)
       (exact->inexact (max 1 (* SC2-IDEAL-WORKERS-PER-MINERAL-LINE (max 1 r-bases))))))
  (define late-patches-below-60pct?
    (and (>= r-bases 2)
         (< active-base-mineral-slot-ratio WE-LATE-PATCH-DEPLETION-RATIO)))
  (define late-expansion-parity-due?
    (and (>= frame WE-LATE-PARITY-EXPAND-FRAME)
         (not active-base-perim-rush-threat?)
         (not (memq posture '(defend-worker-rush cheese-commit)))
         (>= ally-army-sup WE-LATE-PARITY-MIN-ARMY-SUP)
         (< (macro-step-input-supply-used input) SC2-MAX-SUPPLY) ; sc2-constant: < 200 max supply
         (or (and owm-present? (> enemy-est-bases t-bases))
             late-patches-below-60pct?)))
  (define late-parity-target-bases
    (if late-expansion-parity-due?
        (max pro-bases
             enemy-est-bases
             (if late-patches-below-60pct? (add1 t-bases) t-bases))
        1))
  ;; W70-P0-2: Layer-3 -> Layer-4 Neural Expansion Delegation (`goal-activations-expand` + `goal-flow-simplex`):
  ;; Defer non-emergency 3rd/4th+ expansions when neural cortex demands immediate army/tech/upgrade timing
  ;; spike (preventing unconditional 400M/300M `B*` locks from starving combat & tech queues!).
  (define net-avail-min-we (- (resource-ledger-avail-min ledger) larva-spend-headroom))
  (define explicit-neural-expand-inhibit?
    (and (< g-expand-raw 0.18) ; governor-param: < 0.18 strong neural expand inhibition during timing/defense spike
         (< w-expand-sim 0.06) ; governor-param: < 0.06 conserved 6-way simplex expand share
         (>= neural-combat-tech-share 0.68))) ; governor-param: >= 0.68 combined army+tech+upgrade simplex share
  (define outnumbered-ahead-expand-spike?
    (and (< g-expand-raw 0.28) ; governor-param: < 0.28 neural expand inhibition required before deferring macro-expand base curve
         (not unbreached-terran-3rd-cc-due?)
         (not unbreached-zerg-3rd-hatch-due?)
         (not zerg-4b-unpressured-5th-ok?)
         (>= t-bases (max 2 (inexact->exact (ceiling enemy-est-bases)))) ; physics: already equal or ahead in base count on >= 2 bases
         (>= bel-enemy-val-raw 1500.0) ; pro-data: >= 1500 midgame believed enemy army value
         (< ally-val-est (* 0.85 bel-enemy-val-raw)) ; governor-param: < 0.85x army value deficit defers greedy extra base ahead of opponent
         (< net-avail-min-we 650) ; governor-param: >= 650M surplus mineral float allows concurrent expand
         (< w-expand-sim 0.11) ; governor-param: < 0.11 conserved 6-way simplex expand share
         (>= neural-combat-tech-share 0.78))) ; governor-param: >= 0.78 combined army+tech+upgrade simplex share
  (define neural-defer-expand?
    (and eff-ndir-we
         (>= t-bases 2) ; physics: never defer 1-base Natural expansion
         (or handoff-active? (>= t-bases 3)) ; pro-data: preserve declarative opening 3rd-base BO steps pre-handoff
         (not econ-lead-consolidating?)
         (or (not unbreached-terran-3rd-cc-due?)
             (and explicit-neural-expand-inhibit? (< net-avail-min-we 400))) ; physics: < 400M unfunded 3rd CC yields to explicit < 0.18 neural timing spike
         (or (not unbreached-zerg-3rd-hatch-due?)
             zerg-2base-allin-drone-brake?
             zvz-low-drone-roach-counter-brake?) ; pro-data: unbreached safe Zerg 3rd Hatchery only defers on explicit 2-base all-in brake
         (not zerg-4b-unpressured-5th-ok?)
         (not mined-out-emergency-expand?)
         (not depletion-horizon-expand-due?)
         (not patch-halving-due?)
         (not late-patches-below-60pct?)
         (not cap-air-turtle-regime?)
         (< net-avail-min-we 850) ; governor-param: >= 850M surplus mineral float allows concurrent expand
         (or explicit-neural-expand-inhibit?
             outnumbered-ahead-expand-spike?)))
  (define desired-bases-unclamped0
    (max 1
         pro-bases
         cap-air-proactive-bases
         catchup-desired-bases
         late-parity-target-bases
         (if (or unbreached-terran-3rd-cc-due? unbreached-zerg-3rd-hatch-due?) 3 1)
         (if (or threat-covered? zerg-unpressured-curve-ok?) owm-match-bases 1)
         (if (and neural-proactive-expand-pre? threat-covered?) (add1 t-bases) 1)
         (if (or mined-out-emergency-expand? depletion-horizon-expand-due? patch-halving-due? sat-expand-due? bank-surge-due?)
             (add1 t-bases)
             t-bases)))
  (define enemy-2base-tech-prod-active?
    (or (> (+ (enemy-bldg-cnt-we 'robotics-facility)
              (enemy-bldg-cnt-we 'stargate)
              (enemy-bldg-cnt-we 'twilight-council)
              (enemy-bldg-cnt-we 'dark-shrine)
              (enemy-bldg-cnt-we 'factory)
              (enemy-bldg-cnt-we 'starport)
              (enemy-bldg-cnt-we 'roach-warren)
              (enemy-bldg-cnt-we 'baneling-nest)
              (enemy-bldg-cnt-we 'hydralisk-den)
              (enemy-bldg-cnt-we 'spire)
              (enemy-bldg-cnt-we 'nydus-network))
           0)
        (>= (max (owm-control-signals-production-facility-count sig)
                 (if sum (opponent-world-summary-production-facility-count sum) 0))
            3))) ; pro-data: >= 3 active 2-base production facilities
  (define two-base-tech-army-deficit?
    (and owm-present?
         (not cap-air-turtle-regime?)
         (>= sec 180.0) ; pro-data: >= 3:00 post-natural 2-base timing assessment window
         (<= enemy-est-bases 2)
         enemy-2base-tech-prod-active?
         (>= bel-enemy-val-raw 900.0) ; pro-data: >= 900 2-base tech army marks active timing build-up
         (> (max bel-enemy-val-raw (* 75.0 bel-enemy-sup))
            (* 1.15 (max 150.0 ally-val-est))))) ; governor-param: > 1.15x enemy army lead on <=2 bases
  (define eff-b3-s-safe
    (max s-safe
         (if two-base-tech-army-deficit?
             (* WE-SAFETY-PARITY-FACTOR WE-ACTIVE-ARMY-WEIGHT bel-enemy-sup)
             0.0)))
  (define enemy-nat-pro-sec
    (/ (exact->inexact (pro-natural-frame enemy-race race)) SC2-FASTER-FPS))
  (define hold-3rd-vs-1base?
    (and owm-present?
         (not cap-air-turtle-regime?)
         (not unbreached-terran-3rd-cc-due?)
         (>= r-bases 2)
         (<= enemy-est-bases 1) ; physics: <= 1 estimated enemy base
         (or enemy-stopped-exp?
             (>= sec (+ enemy-nat-pro-sec 30.0))) ; pro-data: >= 30s past enemy pro Natural timing without 2nd base
         (not (and (>= ally-val-est (* 1.6 (max 600.0 bel-enemy-val-raw))) ; governor-param: >= 1.6x army value overmatch
                   (>= (- (resource-ledger-avail-min ledger) larva-spend-headroom) 650))) ; governor-param: >= 650M safe bank
         (not (and (not enemy-stopped-exp?)
                   (>= ally-army-sup (max 28.0 (* 1.5 bel-enemy-sup))))))) ; pro-data: >= 28 supply & >= 1.5x parity vs unscouted 1-base
  ;; After early pressure, the opponent's projected third can make us rush
  ;; our own. If only their main is confirmed, check the army already seen
  ;; before spending the recovery bank. Leave natural rebuilds alone.
  (define hold-unconfirmed-catchup?
    (and post-pressure-catchup? sum
         (= r-bases 2) (= t-bases 2)
         (< enemy-conf-bases-we r-bases)
         (> enemy-est-bases r-bases)
         (not cap-air-turtle-regime?)
         (not mined-out-emergency-expand?)
         (not critical-depletion-horizon-due?)
         (not patch-halving-due?)
         (not bank-surge-due?)
         (>= (opponent-world-summary-known-army-value sum) WE-DEFICIT-SURGE-MIN-ARMY-VAL)
         (< ally-army-sup (* WE-ACTIVE-ARMY-WEIGHT (opponent-world-summary-known-army-supply sum)))))
  (define hold-3rd-vs-2base-timing?
    (and (= t-bases 2)
         (not unbreached-terran-3rd-cc-due?)
         (not unbreached-zerg-3rd-hatch-due?)
         (<= enemy-est-bases 2)
         (or timing-hold-active? two-base-tech-army-deficit?)
         (< ally-army-sup (* 0.85 eff-b3-s-safe)))) ; governor-param: >= 0.85x parity unlocks 3rd base vs 2-base push
  ;; Hold greedy 3rd base vs 1-base opponent or uncovered 2-base timing (and 4th+ base while uncovered)
  (define desired-bases-unclamped
    (cond
      [hold-unconfirmed-catchup? t-bases]
      [(and early-survival-deficit?
            (or (and under-attack? (>= home-val-18 150.0)) ; physics: >= 150 inner-18t combat value confirms real home breach (not distant outer poke)
                confirmed-early-proxy-or-rush?
                enemy-stopped-exp?
                (< ally-val-est (* 0.55 early-survival-val-floor))) ; governor-param: only freeze 3rd base on inner breach/proxy/stopped-exp or <0.55x severe deficit
            (>= t-bases 2)
            (>= desired-bases-unclamped0 3)
            (not mined-out-emergency-expand?)
            (not critical-depletion-horizon-due?)
            (not patch-halving-due?)
            (not bank-surge-due?))
       t-bases]
      [(and hold-3rd-vs-1base?
            (>= desired-bases-unclamped0 3)
            (not mined-out-emergency-expand?)
            (not critical-depletion-horizon-due?)
            (not patch-halving-due?))
       (max 2 t-bases)]
      [(and hold-3rd-vs-2base-timing?
            (>= desired-bases-unclamped0 3)
            (not mined-out-emergency-expand?)
            (not critical-depletion-horizon-due?)
            (not patch-halving-due?)
            (not bank-surge-due?))
       t-bases]
      [(and (or confirmed-timing-hold-pre? zerg-2base-allin-drone-brake?)
            (>= desired-bases-unclamped0 4)
            (not mined-out-emergency-expand?)
            (not critical-depletion-horizon-due?)
            (not patch-halving-due?)
            (not late-expansion-parity-due?)
            (< (- (resource-ledger-avail-min ledger) larva-spend-headroom) WE-DUAL-EXPAND-BANK-MIN))
       (max (if (and zerg-4b-unpressured-5th-ok?
                     (not zerg-2base-allin-drone-brake?))
                5
                3)
            t-bases)]
      [(and zvz-low-drone-roach-counter-brake?
            (>= desired-bases-unclamped0 3)
            (not mined-out-emergency-expand?)
            (not critical-depletion-horizon-due?)
            (not patch-halving-due?))
       (max 2 t-bases)]
      [(and neural-defer-expand?
            (> desired-bases-unclamped0 t-bases))
       t-bases]
      [else desired-bases-unclamped0]))

  ;; Law D: Enforce facility backbone starting at `B* >= 3` (`>= 3` combat facilities in P/T),
  ;; and gate `B* >= 4` on `fac_drain_sec >= 0.75 * (m_rate + g_rate)` + `>= 6` facilities
  ;; (requiring `>= 4` primary combat facilities even on the `avail_min >= 900` bank escape).
  (define-values (b4-fac-drain-sec b3-backbone-ok? b4-backbone-ok? b4-min900-primary-ok?)
    (case race
      [(Terran)
       (define n-rax (count-equivalent-structures tot 'barracks))
       (define n-fac (count-equivalent-structures tot 'factory))
       (define n-sp  (count-equivalent-structures tot 'starport))
       (define n-addons
         (+ (count-equivalent-structures tot 'barracks-techlab)
            (count-equivalent-structures tot 'barracks-reactor)
            (count-equivalent-structures tot 'factory-techlab)
            (count-equivalent-structures tot 'factory-reactor)
            (count-equivalent-structures tot 'starport-techlab)
            (count-equivalent-structures tot 'starport-reactor)))
       (values (+ (* 4.2 (exact->inexact n-rax))    ; physics: base Barracks cycle burn
                  (* 6.2 (exact->inexact n-fac))    ; physics: base Factory cycle burn
                  (* 6.8 (exact->inexact n-sp))     ; physics: base Starport cycle burn
                  (* 3.2 (exact->inexact n-addons))); physics: Reactor/TechLab extra throughput
               (>= (+ n-rax n-fac n-sp) 3) ; pro-data: >= 3 combat facilities before 3rd Command Center
               (>= (+ n-rax n-fac n-sp) (* 2 (min (max 1 r-bases) 3))) ; pro-data: >= 6 total combat facilities on 3 bases
               (or (>= n-rax 4) (>= n-fac 3) (>= (+ n-rax n-fac n-sp) 6)))] ; pro-data: >= 4 primary Rax / >= 3 Fac before 900M 4th CC
      [(Protoss)
       (define n-gw    (count-equivalent-structures tot 'gateway))
       (define home-gw (count-protoss-home-gateways input fp n-gw))
       (define n-robo  (count-equivalent-structures tot 'robotics-facility))
       (define n-sg    (count-equivalent-structures tot 'stargate))
       (values (+ (* 5.8 (exact->inexact home-gw))  ; physics: ~5.8 M+G/sec per home Gateway/WarpGate
                  (* 10.0 (exact->inexact n-robo))  ; physics: ~10.0 M+G/sec per Robotics Facility
                  (* 9.7 (exact->inexact n-sg)))    ; physics: ~9.7 M+G/sec per Stargate
               (and (>= home-gw 2) ; pro-data: >= 2 home-territory (<= 30.0t) Gateways/WarpGates before 3rd Nexus
                    (>= (+ home-gw n-robo n-sg) 3)) ; pro-data: >= 3 home combat facilities before 3rd Nexus
               (>= (+ home-gw n-robo n-sg) (* 2 (min (max 1 r-bases) 3))) ; pro-data: >= 6 total combat facilities on 3 bases
               (or (>= home-gw 4) (>= (+ home-gw n-robo n-sg) 6)))] ; pro-data: >= 4 primary Gateways before 900M 4th Nexus
      [else
       ;; Zerg Hatcheries ARE Larva production facilities; verify Spawning Pool + Queens before 4th+ Hatchery
       (define n-h (max 1 (count-equivalent-structures tot 'hatchery)))
       (define queens (count-equivalent-units (macro-step-input-unit-counts input) 'queen))
       (define pool-ok? (> (count-equivalent-structures tot 'spawning-pool) 0))
       (values (+ (* 16.0 (exact->inexact n-h))     ; physics: natural Larva Roach/Hydra M+G spend capacity
                  (* 18.0 (exact->inexact (min n-h queens)))) ; physics: Queen-injected Larva M+G spend capacity
               pool-ok?
               (and (>= n-h (min (max 1 r-bases) 3))
                    (> (count-equivalent-structures rdy 'spawning-pool) 0))
               pool-ok?)]))
  (define have-combat-facs
    (case race
      [(Terran)  (+ (count-equivalent-structures tot 'barracks)
                    (count-equivalent-structures tot 'factory)
                    (count-equivalent-structures tot 'starport))]
      [(Protoss) (+ (count-equivalent-structures tot 'gateway)
                    (count-equivalent-structures tot 'robotics-facility)
                    (count-equivalent-structures tot 'stargate))]
      [else      6])) ; physics: Zerg Larva production scales directly on Hatcheries + Queens
  (define b4-high-bank-5fac-ok?
    (and (>= (resource-ledger-avail-min ledger) 950) ; physics: >= 950M high bank surge escape hatch
         (>= have-combat-facs 5) ; pro-data: >= 5 combat facilities required even on >= 950M 4th-base escape
         b4-min900-primary-ok?))
  (define b4-fac-gate-ok?
    (or b4-backbone-ok? b4-high-bank-5fac-ok?))
  (define b4-patches-low?
    (or (and patch-halving-due?
             (or (eq? race 'Zerg) (>= sec 365.0) (>= workers 50))) ; pro-data: P/T 4th TH waits past 6m spike unless <1.5 patches/base
        (< tot-rem-min (* 1350.0 (exact->inexact (max 1 r-bases)))))) ; physics: < 1.5 * 900M patches per base
  (define protoss-home-gw-b3-cnt
    (if (eq? race 'Protoss)
        (count-protoss-home-gateways input fp (count-equivalent-structures tot 'gateway))
        2))
  (define protoss-home-gw-b3-ok? (>= protoss-home-gw-b3-cnt 2)) ; pro-data: >= 2 home-territory Gateways before Nexus #3
  (define b3-unlocked?
    (or (and protoss-home-gw-b3-ok?
             (or b3-backbone-ok?
                 mined-out-emergency-expand?
                 depletion-horizon-expand-due?
                 b4-patches-low?))
        (>= (resource-ledger-avail-min ledger) WE-DUAL-EXPAND-BANK-MIN)))
  (define b4-drain-ok?
    (>= b4-fac-drain-sec
        (* (if neural-proactive-expand-pre? 0.62 0.75) ; governor-param: >= 0.75x facility drain (0.62x under strong neural expand drive with >= 6 facs)
           (+ (resource-ledger-m-rate-sec ledger)
              (resource-ledger-g-rate-sec ledger)))))
  (define owm-enemy-army-p50-we
    (let ([owm-v (max bel-enemy-val-raw (* 75.0 bel-enemy-sup))]) ; physics: ~75 val/sup believed enemy army
      (if (>= owm-v 600.0) ; physics: >= 600 believed enemy army confirms non-blind OWM estimate
          owm-v
          (max owm-v
               (* 75.0 (pro-target-army-supply-at enemy-race race frame)))))) ; pro-data: p50 enemy army value prior when OWM is blind
  (define b4-mobile-army-sup
    (if (eq? race 'Zerg)
        (let ([live-sup (if (frame-perception? fp)
                            (min ally-army-sup (exact->inexact (fp-ally-army-supply fp)))
                            ally-army-sup)])
          (max 0.0 (- live-sup (* 2.0 (exact->inexact (count-equivalent-units (macro-step-input-unit-counts input) 'queen)))))) ; sc2-constant: exclude unhatched Eggs & 2.0-sup Queens from 4th-Hatch standing combat floor
        ally-army-sup))
  (define zerg-unpressured-hatch-larva-expand-ok?
    (and (eq? race 'Zerg)
         (<= t-bases 4)
         (or (< t-bases 3)
             (>= sec 450.0) ; pro-data: >= 7:30 (450s) post-early Zerg 4th-base window
             (< bel-enemy-val-raw 1800.0)) ; pro-data: < 1800 believed enemy army marks unpressured map for < 7:30 4th Hatchery
         (not zerg-2base-allin-drone-brake?)
         (not zvz-low-drone-roach-counter-brake?)
         (or (not confirmed-timing-hold-pre?) zerg-4b-unpressured-5th-ok?)
         (not under-attack?)
         (not active-base-perim-rush-threat?)
         (not (memq posture '(defend-rush defend-worker-rush cheese-commit)))
         (>= workers (if (= t-bases 3) 44 52)) ; pro-data: >= 44w unlocks 4th Hatchery, >= 52w unlocks 5th Hatchery Larva production
         (or (>= b4-mobile-army-sup 10.0)      ; pro-data: >= 10.0 mobile combat supply on unpressured map
             (>= ally-army-sup 16.0))          ; pro-data: >= 16.0 total defender supply (Queens + mobile units)
         (or (<= owm-enemy-army-p50-we 0.0)
             (>= ally-val-est (* 0.65 owm-enemy-army-p50-we))))) ; governor-param: >= 0.65x unpressured Zerg defense value before <34-sup 4th/5th Hatch
  (define b4-midgame-army-floor-ok?
    (or (>= sec 720.0) ; pro-data: >= 12:00 late-game expansions unconstrained by midgame army floor
        (and (>= t-bases 4) (>= workers 64) (>= sec 600.0)) ; pro-data: >= 10:00 4-base saturated >= 64w economy unlocks 5th replacement base
        (< t-bases 3) ; pro-data: combat-supply floor applies strictly to 4th+ TownHall (`t-bases >= 3`)
        (>= (resource-ledger-avail-min ledger) 900) ; physics: >= 900M bank overflow escape
        (and (> tot-rem-min 0.0) (< tot-rem-min 4000.0)) ; physics: < 4000 remaining minerals across existing bases forces replacement expand (0.0 = absent patch telemetry)
        mined-out-emergency-expand?
        critical-depletion-horizon-due?
        cap-air-turtle-regime?
        zerg-unpressured-hatch-larva-expand-ok?
        (>= b4-mobile-army-sup 34.0) ; pro-data: >= 34.0 standing mobile combat supply before midgame 4th+ base
        (and (or (not (eq? race 'Zerg))
                 (>= b4-mobile-army-sup 34.0) ; pro-data: >= 34.0 mobile combat supply under pressure
                 (>= sec 450.0) ; pro-data: >= 7:30 (450s) post-early Zerg 4th-base window
                 (and (< bel-enemy-val-raw 1800.0) ; pro-data: < 1800 believed enemy army marks unpressured map
                      (not zerg-2base-allin-drone-brake?)
                      (not zvz-low-drone-roach-counter-brake?)
                      (not timing-hold-active?)
                      (not under-attack?)
                      (>= b4-mobile-army-sup 12.0))) ; pro-data: >= 12.0 unpressured Zerg mobile combat supply unlocks 6:00 4th Hatchery
             (> owm-enemy-army-p50-we 0.0)
             (>= ally-val-est (* 0.72 owm-enemy-army-p50-we))))) ; governor-param: >= 0.72x believed enemy army value parity
  (define b4-unlocked?
    (and b4-midgame-army-floor-ok?
         (or mined-out-emergency-expand?
             (and depletion-horizon-expand-due? (or (eq? race 'Zerg) b3-backbone-ok?))
             (and b4-patches-low? (or (eq? race 'Zerg) b4-fac-gate-ok?))
             (>= (resource-ledger-avail-min ledger) WE-DUAL-EXPAND-BANK-MIN)
             b4-high-bank-5fac-ok?
             (and econ-lead-consolidating?
                  threat-covered?
                  b4-fac-gate-ok?
                  (>= r-bases 3)
                  (or (eq? race 'Zerg)
                      (>= sec 365.0) ; pro-data: >= 6:05 post-benchmark 4th TH window
                      (>= workers 54) ; pro-data: >= 54w full 3-base mineral+gas saturation
                      (>= net-workers-killed-diff WE-ECON-LEAD-NET-WORKERS)) ; pro-data: confirmed >= 6 net worker kill lead unlocks 4th base consolidation
                  (>= workers 42)) ; pro-data: >= 42w with >= 6 net worker lead unlocks 4th base once >= 6 facilities exist
             (and cap-air-turtle-regime?
                  (or b4-fac-gate-ok?
                      (and (eq? race 'Terran) (>= t-bases 4) b3-backbone-ok?)) ; pro-data: 4+ base Terran Reactor fleet unlocks 5th+ CC
                  (>= r-bases 3)
                  (or (>= sec 345.0) ; pro-data: >= 5:45 proactive 4th+ base unlock vs passive capital-air turtle
                      (>= workers 42) ; pro-data: >= 42w 3-base mineral saturation unlocks anti-turtle 4th+ base
                      bank-surge-due?))
             (and late-expansion-parity-due?
                  (or (eq? race 'Zerg) b3-backbone-ok?)) ; pro-data: >= 8:00 unbreached >= 38 sup with >= 3 combat facilities matches enemy 4th+ base
             (and b4-backbone-ok?
                  b4-drain-ok?
                  (or (eq? race 'Zerg)
                      (>= sec 365.0) ; pro-data: >= 6:05 P/T 4th Nexus/CC after 6m 3-base standing-army spike
                      (>= workers 54)))))) ; pro-data: >= 54w 3-base full saturation unlocks P/T 4th base
  (define have-prod-slots-b5
    (case race
      [(Terran)  (+ have-combat-facs
                    (count-equivalent-structures tot 'barracks-reactor)
                    (count-equivalent-structures tot 'factory-reactor)
                    (count-equivalent-structures tot 'starport-reactor))]
      [(Protoss) have-combat-facs]
      [else      8])) ; physics: Zerg Larva queues scale directly across Hatcheries + Queens
  (define b5-bank-escape?
    (>= (- (resource-ledger-avail-min ledger) larva-spend-headroom) 1200)) ; governor-param: >= 1200M mineral bank surge unlocks 5th+ base
  (define b5-army-parity-ok?
    (if cap-air-turtle-regime?
        (or threat-covered?
            (>= ally-army-sup (* 0.60 s-safe)) ; governor-param: >= 0.60x safety floor vs passive capital-air turtle
            bank-surge-due?)
        (and threat-covered?
             (or (<= bel-enemy-sup 0.0)
                 (>= ally-army-sup
                     (* (if (<= enemy-est-bases 3) 0.85 0.70) ; governor-param: >= 0.85x parity vs <=3b timing flood, >= 0.70x vs 4+b
                        bel-enemy-sup))))))
  ;; W70-P0-2: Moderate 5th/6th Base Bloat Past 9:00 (12096f):
  ;; Once 4 bases exist (`t-bases >= 4`), require either genuine mineral-patch depletion
  ;; (`active_saturated_bases < 3.5`), passive capital-air turtle / >= 1200M bank surge, OR high
  ;; `goal-flow-simplex` expand drive + (`>= 150` supply or healthy >= 56-sup army parity) before
  ;; taking 5th/6th bases, channeling 8:00..12:00 income into hitting 190+ max-out 2 minutes faster!
  (define active-saturated-bases-we
    (/ (exact->inexact optimal-live-mineral-slots)
       (exact->inexact SC2-IDEAL-WORKERS-PER-MINERAL-LINE)))
  (define neural-high-expand-drive?
    (if eff-ndir-we
        (or (>= w-expand-sim 0.16) ; governor-param: >= 0.16 conserved 6-way simplex expand share
            (>= g-expand-raw 0.56)) ; governor-param: >= 0.56 neural expand head activation
        #t))
  (define post9m-5th6th-moderation-ok?
    (or (< frame 12096) ; pro-data: < 9:00 (12096f) standard opening/midgame curve
        (< t-bases 4)   ; pro-data: moderation applies strictly to starting 5th/6th+ bases once 4 bases exist
        (< active-saturated-bases-we 3.5) ; pro-data: < 3.5 active saturated bases (< 56 mineral slots) needs replacement 5th/6th
        patch-halving-due?
        late-patches-below-60pct?
        mined-out-emergency-expand?
        critical-depletion-horizon-due?
        cap-air-turtle-regime?
        b5-bank-escape?
        (and sat-expand-due?
             (> (macro-step-input-mineral-harvesters input) optimal-live-mineral-slots) ; physics: strictly over-saturated mineral lines (>16/base) require overflow 5th/6th base
             (>= g-expand-raw 0.38)) ; governor-param: >= 0.38 non-inhibited neural expand activation
        (and (eq? race 'Zerg)
             (= t-bases 4) ; pro-data: >= 11:00 Zerg 5th macro Hatchery vs >= 4-base opponent once >= 52 army supply & parity met
             (>= frame 14784) ; pro-data: >= 11:00 (14784f) late-game Zerg 5th-Hatchery benchmark
             (>= enemy-est-bases 4)
             (>= g-expand-raw 0.38) ; governor-param: >= 0.38 non-inhibited neural expand activation
             b5-army-parity-ok?
             (>= ally-army-sup 52.0))
        (and neural-high-expand-drive?
             (or (>= (macro-step-input-supply-used input) 150) ; pro-data: >= 150 supply maxout push unlocks 5th/6th base
                 (and b5-army-parity-ok? (>= ally-army-sup 48.0)))))) ; pro-data: >= 48 standing army supply with parity + neural expand drive
  (define b5-unlocked?
    (and post9m-5th6th-moderation-ok?
         (or (and (eq? race 'Zerg) b4-unlocked? (or threat-covered? zerg-unpressured-curve-ok?)) ; physics: Zerg Hatcheries scale Larva production directly once home threat covered
             mined-out-emergency-expand?
             (and depletion-horizon-expand-due? b4-unlocked? (or (eq? race 'Zerg) (>= have-prod-slots-b5 6))) ; pro-data: >= 6 production slots unlocks horizon-depletion 5th base
             b5-bank-escape?
             (and late-expansion-parity-due?
                  b4-unlocked?
                  (or (eq? race 'Zerg) (>= have-prod-slots-b5 6))) ; pro-data: >= 6 production slots unlocks 5th base parity past 8:00
             (and b4-patches-low?
                  (or (eq? race 'Zerg) (>= have-prod-slots-b5 8))) ; pro-data: >= 8 production slots required before P/T 5th base
             (and b4-unlocked?
                  (>= have-prod-slots-b5 8) ; pro-data: >= 8 production slots required before P/T 5th base
                  b5-army-parity-ok?))))
  (define b6-unlocked?
    (and post9m-5th6th-moderation-ok?
         (or (and (eq? race 'Zerg) b5-unlocked?)
             mined-out-emergency-expand?
             (and depletion-horizon-expand-due? b5-unlocked? (or (eq? race 'Zerg) (>= have-prod-slots-b5 8))) ; pro-data: >= 8 production slots unlocks horizon-depletion 6th+ base
             b5-bank-escape?
             (and late-expansion-parity-due?
                  b5-unlocked?
                  (or (eq? race 'Zerg) (>= have-prod-slots-b5 8))) ; pro-data: >= 8 production slots unlocks 6th+ base parity past 8:00
             (and b5-unlocked?
                  (or cap-air-turtle-regime?
                      (>= have-prod-slots-b5 10)))))) ; pro-data: >= 10 production slots required before P/T 6th+ non-turtle base
  (define desired-bases-raw
    (cond
      [(and (>= desired-bases-unclamped 3) (not b3-unlocked?))
       (max 2 t-bases)]
      [(and (>= desired-bases-unclamped 4) (not b4-unlocked?))
       (max 3 t-bases)]
      [(and (>= desired-bases-unclamped 5) (not b5-unlocked?))
       (max 4 t-bases)]
      [(and (>= desired-bases-unclamped 6) (not b6-unlocked?))
       (max 5 t-bases)]
      [else desired-bases-unclamped]))
  (define root-tech-ready-for-expand?
    (case race
      [(Zerg)    (> (count-equivalent-structures tot 'spawning-pool) 0)]
      [(Protoss) (> (count-equivalent-structures tot 'cybernetics-core) 0)]
      [else      (> (count-equivalent-structures tot 'barracks) 0)]))
  (define same-step-exp-cnt
    (+ (for/sum ([r (in-list (ledger-committed-requests ledger))]
                 #:when (eq? (ledger-request-action-kind r) 'expand))
         (ledger-request-count r))
       (for/sum ([rv (in-list (resource-ledger-reservations ledger))]
                 #:when (eq? (ledger-request-action-kind (ledger-reservation-req rv)) 'expand))
         (ledger-request-count (ledger-reservation-req rv)))))
  (define reactive-anti-allin-pb?
    (and (bo-playbook? pb)
         (eq? (bo-playbook-archetype pb) 'defensive-anti-allin)))
  (define early-nat-min-sec
    (cond
      [(eq? race 'Zerg) (min own-nat-pro-sec 70.0)] ; pro-data: unbreached Zerg Natural Hatchery <= 70s
      [(or handoff-active? reactive-anti-allin-pb?) WE-EARLY-NAT-REACTIVE-SEC]
      [else WE-EARLY-NAT-SCHEDULE-SEC]))
  ;; W52-P0-1A: Unbreached 1-base Natural expansion safeguard (`~105-125s`, never stalling to 208..305s)
  ;; when 0 proxy buildings lie within <= 36t and < 3.0 enemy combat supply threatens home.
  (define unbreached-early-nat-due?
    (and (= t-bases 1)
         (= pend-bases 0)
         (= same-step-exp-cnt 0)
         (not (memq posture '(cheese-commit defend-worker-rush)))
         (or (not cheese-meta) handoff-cap-expired?)
         (not confirmed-early-proxy-or-rush?)
         (< home-combat-sup-36 WE-UNBREACHED-NAT-MAX-COMBAT)
         (not (and under-attack? (>= home-val-18 100.0))) ; physics: >= 100 inner-18t combat value = main mineral-line breach
         (>= sec early-nat-min-sec)
         (>= workers SC2-IDEAL-WORKERS-PER-MINERAL-LINE) ; physics: >= 16 workers ready for Natural expansion
         root-tech-ready-for-expand?))
  ;; W59-P1-5A (#5188717 / #5187320): Ensure post-bailout vc Terran on 1 base with unbreached home
  ;; commits Natural CC promptly by <= 2:45..3:15 instead of stalling to 4:15+.
  (define vc-terran-post-bailout-nat-due?
    (and (eq? race 'Terran)
         (= t-bases 1)
         (= pend-bases 0)
         (= same-step-exp-cnt 0)
         (not (memq posture '(cheese-commit defend-worker-rush)))
         (or (not cheese-meta) handoff-cap-expired?)
         (or cheese-followup?
             (and graduated-early-pressure? (>= frame WE-VC-T-POST-BAIL-NAT-FRAME)))
         (>= frame 3024) ; pro-data: >= 2:15 (3024f) post-bailout Terran Natural CC window
         (<= home-val-18 0.0) ; physics: 0.0 inner-18t combat value confirms home mineral line is unbreached
         (not active-base-perim-rush-threat?)
         (>= workers SC2-IDEAL-WORKERS-PER-MINERAL-LINE) ; physics: >= 16 SCVs sustain Natural CC
         root-tech-ready-for-expand?))
  (define one-base-stabilized-nat-due?
    (and (= t-bases 1)
         (= pend-bases 0)
         (not (eq? posture 'cheese-commit))
         (>= sec 255.0) ; pro-data: >= 4:15 1-base harass stabilization break-out window
         (>= ally-army-sup 12.0) ; pro-data: >= 12 standing defender supply (>= 6 Stalkers) stabilizes 1-base perimeter
         (or (< home-val-18 BO-HOME-THREAT-VAL-34)
             (>= ally-army-sup 18.0) ; physics: >= 18 standing 1-base defender supply breaks cliff-Reaper lock
             (>= ally-army-sup (* 1.25 (max 1.0 imm-enemy-sup)))))) ; physics: >= 1.25x defender overmatch breaks 1-base harass lock
  ;; W60-P0-3C (#5188432): Clamp post-collapse `B*` (`<= live-bases + 1`, and `<= live-bases` once
  ;; >= 3 live bases already cover >= 48 worker slots) whenever `workers < 32` under active home
  ;; deficit, while preserving `W59-P1-4B` (`mined-out-emergency-expand?`) when < 12 patches remain.
  (define active-home-deficit-bstar?
    (or (memq posture '(defend-rush defend-worker-rush))
        under-attack?
        active-base-perim-rush-threat?
        (and (>= sec 360.0) ; pro-data: >= 6:00 mid/late-game collapse check
             (>= s-safe 12.0) ; physics: >= 12.0 reachable enemy army supply
             (< ally-army-sup (* 0.85 s-safe))))) ; governor-param: < 0.85x home defense parity
  (define post-collapse-bstar-clamp?
    (and (< workers (* 2 SC2-IDEAL-WORKERS-PER-MINERAL-LINE)) ; physics: < 32 workers = < 2 saturated mineral lines
         active-home-deficit-bstar?
         (not mined-out-emergency-expand?)))
  (define target-bases-pre-collapse
    (min max-bases-cap
         (max desired-bases-raw
              (if (or unbreached-early-nat-due? vc-terran-post-bailout-nat-due? one-base-stabilized-nat-due? cheese-nat-pivot-due?) 2 1)))) ; pro-data: unlock Natural B*>=2 on unbreached 105..118s schedule, post-bailout Terran, 1-base stabilization, or 200s cheese pivot
  (define target-bases
    (if post-collapse-bstar-clamp?
        (let ([live-b (max 1 live-mining-bases)])
          (min target-bases-pre-collapse
               (if (>= live-b 3) live-b (add1 live-b)))) ; physics: 3+ live bases (>= 48 slots) needs 0 extra THs at < 32 workers under deficit
        target-bases-pre-collapse))

  (define max-pend-exp
    (if (>= (resource-ledger-avail-min ledger) WE-DUAL-EXPAND-BANK-MIN) 2 1))
  (define high-bank-expand-override?
    (and (or (and (>= t-bases 2)
                  (>= (- (resource-ledger-avail-min ledger) larva-spend-headroom)
                      WE-DUAL-EXPAND-BANK-MIN)
                  (< home-val-18 BO-HOME-THREAT-VAL-34))
             (and one-base-stabilized-nat-due?
                  (>= (- (resource-ledger-avail-min ledger) larva-spend-headroom)
                      275))) ; physics: >= 275M funds 400M Natural Nexus/CC within <= 10s
         (< (macro-step-input-supply-used input) SC2-MAX-SUPPLY))) ; sc2-constant: < 200 max supply
  (define mined-out-expand-safe?
    (and mined-out-emergency-expand?
         (not (eq? posture 'defend-worker-rush))
         (< home-val-18 BO-HOME-THREAT-VAL-34))) ; physics: safe to replace mined-out base when inner TH is unbreached
  (define eff-ally-def-sup-we
    (+ ally-army-sup
       (if (eq? race 'Zerg)
           (* 2.0 (exact->inexact (max 0 (- (count-equivalent-units (macro-step-input-unit-counts input) 'queen) r-bases)))) ; physics: 2.0 supply per creep/defense Queen beyond 1 inject Queen/base
           0.0)))
  (define contested-inner-breach?
    (cond
      [(frame-perception? fp)
       (and under-attack?
            (if (>= r-bases 3)
                (and (or (fp-enemy-near-th-14? fp)
                         (>= home-val-18 150.0)) ; physics: >= 150 inner-18t enemy army value marks real TH breach on 3+ bases
                     (< eff-ally-def-sup-we (* 0.85 (max 6.0 home-sup-34)))) ; governor-param: < 0.85 local defender parity
                (and (fp-enemy-near-th-26? fp) ; physics: <= 26t 1-2 base natural/ramp defense
                     (< eff-ally-def-sup-we (* 0.85 (max 6.0 s-safe))))))] ; governor-param: < 0.85 rush safety parity
      [else
       (and under-attack? (>= home-val-18 100.0))])) ; physics: >= 100 inner-18t combat value fallback
  (define unbreached-terran-3rd-cc-ok?
    (and unbreached-terran-3rd-cc-due?
         b3-unlocked?
         (not contested-inner-breach?)))
  (define unbreached-zerg-3rd-hatch-ok?
    (and unbreached-zerg-3rd-hatch-due?
         b3-unlocked?
         (not hold-3rd-vs-1base?)
         (not contested-inner-breach?)))
  (define saturated-3rd-expand-override?
    (and (= t-bases 2)
         (= pend-bases 0)
         (not (and early-survival-deficit?
                   (or contested-inner-breach?
                       confirmed-early-proxy-or-rush?
                       (< ally-val-est (* 0.55 early-survival-val-floor))))) ; governor-param: preserve saturated 3rd expand unless inner breach/proxy or <0.55x severe deficit
         (not contested-inner-breach?)
         (not hold-3rd-vs-1base?)
         (not hold-3rd-vs-2base-timing?)
         b3-unlocked?
         (>= workers 42) ; pro-data: >= 42w saturated 2-base economy needs 3rd TownHall
         (>= (- (resource-ledger-avail-min ledger) larva-spend-headroom) 450) ; physics: >= 450M covers 400M Nexus/CC + worker buffer
         (< (macro-step-input-supply-used input) SC2-MAX-SUPPLY))) ; sc2-constant: < 200 max supply
  (define blind-air-cloak-3rd-hold?
    (and (>= t-bases 2)
         (or under-attack? (>= home-val-34 BO-HOME-THREAT-VAL-34))
         (or (owm-control-signals-requires-detection? sig)
             (and sum (opponent-world-summary-requires-detection? sum))
             (owm-control-signals-requires-anti-air? sig)
             (and sum (opponent-world-summary-requires-anti-air? sum)))
         (= (count-equivalent-units (macro-step-input-unit-counts input)
                                    (case race [(Zerg) 'overseer] [(Protoss) 'observer] [else 'raven]))
            0)
         (< workers (+ (* 2 SC2-IDEAL-WORKERS-PER-MINERAL-LINE) SC2-IDEAL-WORKERS-PER-GEYSER))
         (not bank-surge-due?)))
  ;; W66-P1-4 (#5190069): Suppress command-center / nexus / hatchery expansion escrow during active
  ;; defend-rush whenever believed/visible enemy army value or supply exceeds 1.30x our home army.
  (define defend-rush-enemy-army-val-we
    (max bel-enemy-val-raw home-val-34 enemy-combat-val-within-32t-of-bases))
  (define defend-rush-enemy-army-sup-we
    (max bel-enemy-sup imm-enemy-sup vis-near-sup home-sup-34))
  (define defend-rush-exp-escrow-suppressed?
    (and (eq? posture 'defend-rush)
         (>= t-bases 2) ; physics: >= 2 living TownHalls suppresses 3rd+ expansion escrow while outnumbered (1-base escapes via stabilized/unbreached Natural #5198873)
         (or (and (> defend-rush-enemy-army-val-we 0.0)
                  (>= defend-rush-enemy-army-val-we
                      (* WE-DEFEND-RUSH-ESCROW-RATIO ally-val-est)))
             (and (> defend-rush-enemy-army-sup-we 0.0)
                  (>= defend-rush-enemy-army-sup-we
                      (* WE-DEFEND-RUSH-ESCROW-RATIO ally-army-sup))))))
  (define expand-safe?
    (or mined-out-expand-safe?
        (and (not blind-air-cloak-3rd-hold?)
             (not (and protoss-reaper-rush-hold-we? (>= t-bases 1))) ; physics: W65-P0-2 prioritize Stalker/Adept & Main Battery over greedy Nexus vs >= 3 early Reapers
             (not (and terran-reaper-rush-hold-we? (>= t-bases 2))) ; physics: W65-P0-2 stabilize >= 6 Marines + >= 4 Hellions (or Cyclone) before 3rd CC under 3-Rax Reaper
             (not (and post-collapse-bstar-clamp? (>= t-bases 3))) ; physics: never expand to 4th+ base with < 32 workers under active deficit
             (or (not (memq posture '(defend-worker-rush defend-rush cheese-commit)))
                 (and (eq? posture 'defend-rush)
                      (or high-bank-expand-override?
                          (and (not defend-rush-exp-escrow-suppressed?) ; physics: W66-P1-4 block expansion escrow when enemy >= 1.30x home army in defend-rush
                               (or unbreached-early-nat-due?
                                   vc-terran-post-bailout-nat-due?
                                   one-base-stabilized-nat-due?
                                   saturated-3rd-expand-override?
                                   unbreached-terran-3rd-cc-ok?
                                   unbreached-zerg-3rd-hatch-ok?
                                   (and depletion-horizon-expand-due? (not contested-inner-breach?))
                                   (and late-expansion-parity-due? (not contested-inner-breach?))
                                   (and post-pressure-catchup? (not active-base-perim-rush-threat?)))))))
             (or (not cheese-followup?) root-tech-ready-for-expand?)
             (or (= t-bases 0)
                 (and (= t-bases 1) (not under-attack?)) ; pro-data: never lock peaceful 1-base macro out of natural
                 unbreached-early-nat-due?
                 vc-terran-post-bailout-nat-due?
                 (and post-pressure-catchup?
                      (or (< t-bases 2)
                          (and (< t-bases enemy-est-bases)
                               (or (not active-base-perim-rush-threat?)
                                   (>= ally-army-sup (* 0.35 s-safe)) ; governor-param: >= 0.35x parity catch-up 3rd base
                                   (< imm-enemy-sup 6.0))))) ; physics: < 6 reachable enemy supply allows catch-up expand
                 threat-covered?
                 (and cap-air-turtle-regime?
                      (or (>= ally-army-sup (* 0.35 s-safe)) ; governor-param: proactive map control vs slow capital fleet
                          bank-surge-due?))
                 (and (not under-attack?)
                      (not timing-hold-active?)
                      (not hold-3rd-vs-1base?)
                      (not hold-3rd-vs-2base-timing?)
                      (< owm-raider-val 450.0) ; physics: hold 3rd+ expand vs >= 450 raider pack until threat-covered?
                      (>= ally-army-sup (* 0.50 s-safe))) ; governor-param: peaceful map allows >= 0.50x s-safe expand
                 map-pinned?
                 bank-surge-due?
                 one-base-stabilized-nat-due?
                 high-bank-expand-override?
                 saturated-3rd-expand-override?
                 unbreached-terran-3rd-cc-ok?
                 unbreached-zerg-3rd-hatch-ok?
                 (and depletion-horizon-expand-due? (not contested-inner-breach?))
                 (and late-expansion-parity-due? (not contested-inner-breach?))))))
  (define want-expand-now?
    (or (= t-bases 0)
        (and (or handoff-active? cheese-followup? post-pressure-catchup? cheese-nat-pivot-due?
                 unbreached-early-nat-due? vc-terran-post-bailout-nat-due? one-base-stabilized-nat-due?
                 unbreached-zerg-3rd-hatch-ok? mined-out-emergency-expand? depletion-horizon-expand-due?)
             expand-safe?
             (< t-bases target-bases)
             (< pend-bases max-pend-exp))))

  ;; Compute `W*` physical base capacity from ALL living grounded TownHalls with remaining
  ;; mineral patches (plus 0.5 weight = 8 workers per TownHall at >= 55% build progress),
  ;; discounting a TownHall ONLY if HP < 25% under active lethal siege with 0 defenders.
  (when (or want-expand-now? (positive? same-step-exp-cnt))
    (hash-set! expansion-mining-samples ledger
               (vector live-mining-bases r-bases optimal-live-mineral-slots)))
  (define exp-active? (or (> pend-bases 0) want-expand-now? (reservation-has-expand? ledger)))
  (define exp-sym (race-expand-sym race))
  (define th-build-sec
    (/ (exact->inexact (sc2-tech-node-build-frames (lookup-sc2-tech-node exp-sym)))
       SC2-FASTER-FPS))
  (define half-base-workers
    (inexact->exact (round (* 0.5 (exact->inexact SC2-IDEAL-WORKERS-PER-MINERAL-LINE))))) ; physics: 0.5 base weight = 8 mineral workers
  (define (prog->pretrain prog)
    (if (>= prog 0.55) ; physics: >= 55% TownHall build progress grants 0.5 base weight (8 workers)
        half-base-workers
        (inexact->exact
         (round (* (exact->inexact half-base-workers)
                   (clamp-fl (/ (- prog 0.35) 0.65) 0.0 1.0)))))) ; physics: smooth pre-train lead from 35% to 55%
  (define fp-inprog-th-progs
    (if (frame-perception? fp)
        (filter-map
         (lambda (th)
           (and (hash? th)
                (not (eq? (hash-ref th 'flying? #f) #t))
                (not (eq? (hash-ref th 'is-flying #f) #t))
                (let ([bp (exact->inexact (hash-ref th 'build-progress 1.0))])
                  (and (< bp SC2-BUILD-COMPLETE-PROGRESS) bp))))
         (frame-perception-ally-ths fp))
        '()))
  (define pretrain-pend
    (cond
      [(<= pend-bases 0) 0]
      [(pair? fp-inprog-th-progs)
       (for/sum ([bp (in-list fp-inprog-th-progs)])
         (prog->pretrain bp))]
      [(and (hash? etas) (hash-has-key? etas exp-sym))
       (define pend-eta (ht-fl etas exp-sym th-build-sec))
       (if (> pend-eta th-build-sec)
           0 ; physics: walking builder (eta > th_build_sec) gets 0 pretrain
           (prog->pretrain (clamp-fl (- 1.0 (/ pend-eta (max 1.0 th-build-sec))) 0.0 1.0)))]
      [else
       (prog->pretrain 0.55)])) ; physics: 55% progress fallback for 1 completing TH when perception is omitted
  (define std-g (max 0 (- r-geysers rich-geysers)))
  (define active-mining-bases
    (count-wstar-living-mineral-ths input fp r-bases (or mined-out-emergency-expand? exp-active?)))
  (define ready-safe-bases active-mining-bases)
  (define w-phys
    (+ (* SC2-IDEAL-WORKERS-PER-MINERAL-LINE active-mining-bases)
       (* SC2-IDEAL-WORKERS-PER-GEYSER std-g)
       (* 2 rich-geysers) ; physics: rich geyser saturates efficiently with ~2 harvesters
       pretrain-pend))
  ;; Opening pre-natural 1-base grace (plus post-pressure catch-up natural buffer once Natural TH starts)
  (define opening-nat-grace
    (cond
      [(and (= r-bases 1) (< frame 3696) (not (eq? posture 'defend-rush))) ; pro-data: <= 2:45 1-base FE ramp
       (max 0 (- 21 w-phys))] ; pro-data: 20-21 worker 1-base FE natural timing
      [(and post-pressure-catchup? (= r-bases 1) (> pend-bases 0))
       6] ; physics: 6-worker catch-up transfer buffer while Natural TownHall completes
      [else 0]))
  (define midgame-raider-buf
    (if (and (>= sec 300.0)
             (= active-mining-bases 2)
             (or (eq? posture 'defend-rush)
                 (>= owm-raider-val 100.0)
                 (and (not handoff-active?) (>= own-workers-lost 1)))) ; pro-data: 2-base raider/rush recovery buffer
        4 ; physics: +2 workers per base on 2 bases (38 + 4 = 42)
        0))
  (define drone-opening?
    (and cheese-meta (eq? race 'Zerg) (eq? posture 'cheese-commit)
         (not handoff-active?) (not handoff-cap-expired?)
         (>= (bo-cheese-meta-worker-cap cheese-meta) SC2-IDEAL-WORKERS-PER-MINERAL-LINE)
         (not under-attack?) (not confirmed-early-proxy-or-rush?)
         (not active-base-perim-rush-threat?)))
  (define zerg-morph-lead
    (cond
      [(and (eq? race 'Zerg) (or zerg-safe-early-owm-macro? drone-opening?))
       (if (>= t-bases 2) 4.0 3.0)] ; physics: 3..4-Drone pre-handoff structure-morph buffer for Pool/Extractors/3rd Hatchery
      [(and (eq? race 'Zerg) handoff-active? (not timing-hold-active?))
       3.0] ; physics: 3-Drone structure-morph replacement buffer
      [else 0.0]))
  (define confirmed-timing-hold?
    (and (> base-w-timing-regime 0.0) (not threat-covered?)))
  (define active-rush-threat?
    (or (memq posture '(defend-worker-rush defend-rush))
        enemy-within-24t-of-th?
        active-base-perim-rush-threat?
        (and (eq? race 'Zerg) timing-hold-active?)
        (and (memq race '(Terran Protoss))
             confirmed-timing-hold?
             (< sec 365.0) ; pro-data: <= 6:05 confirmed timing hold
             (or enemy-stopped-exp?
                 (>= imm-enemy-sup (* 0.85 (max 8.0 ally-army-sup))))))) ; physics: imminent enemy army >= 0.85x standing army under timing hold
  (define unbreached-macro-sat?
    (and (not active-rush-threat?)
         (not (eq? posture 'cheese-commit))
         (or (>= active-mining-bases 2)
             (and (>= active-mining-bases 1) (> pend-bases 0)))))
  ;; W62-P1-4B: Unbreached 3:00..6:30 (4032..8736f) worker tempo continuity window.
  ;; Prevents transient non-crisis defend-rush flags or early scouting pings from stalling
  ;; continuous saturation toward 38..44w @ 5:00 while mineral lines remain unbreached.
  (define acute-early-proxy-breach?
    (or (eq? posture 'defend-worker-rush)
        worker-rush-confirmed?
        (> home-val-18 0.0) ; physics: > 0.0 inner-18t combat value confirms mineral-line breach
        (and (< frame WE-ACUTE-EARLY-PROXY-FRAME)
             (or confirmed-proxy-bldg-36?
                 confirmed-reaper-rush?
                 (>= home-combat-sup-36 WE-CONFIRMED-RUSH-COMBAT-SUP)
                 confirmed-1base-high-prod?))))
  (define unbreached-tempo-window?
    (and (>= frame WE-MIDGAME-TEMPO-START-FRAME)
         (<= frame WE-MIDGAME-TEMPO-END-FRAME)
         (not (eq? posture 'cheese-commit))
         (not acute-early-proxy-breach?)
         (not hold-3rd-vs-1base?)
         (not (and (> epistemic-unseen-prod-caution 0.0) (not threat-covered?)))
         (<= home-val-18 0.0) ; physics: 0.0 inner-18t enemy value confirms unbreached mineral lines
         (>= active-mining-bases 2))) ; physics: >= 2 living bases saturate cleanly toward 38..44w @ 5:00
  (define macro-sat-transfer-buf
    (if (and (or unbreached-macro-sat?
                 (and unbreached-tempo-window? (not active-base-perim-rush-threat?)))
             (= active-mining-bases 2)
             (>= sec 240.0)) ; pro-data: >= 4:00 2-base continuous saturation buffer
        (cond
          [(memq race '(Terran Protoss))
           (* 2 active-mining-bases)] ; physics: +2 builders/pre-transfer buffer per active P/T base on 2 bases (42 on 2b+2g)
          [(eq? race 'Zerg)
           (inexact->exact (round zerg-morph-lead))] ; physics: +3 Drone structure-morph buffer on unbreached 2b Zerg
          [else 0])
        0))
  ;; W59-P1-4A (#5187910): Past 10:00 (600s) with < 40 workers and 0 inner-18t mineral-line breach
  ;; (choke defenders holding cleanly), lift defend-rush worker caps to >= 42w and >= 0.35 Larva Drone share.
  (define post10m-def-econ-recovery?
    (and (eq? posture 'defend-rush)
         (>= sec WE-POST10M-DEF-ECON-SEC)
         (< workers WE-POST10M-DEF-ECON-TRIG-W)
         (<= home-val-18 0.0))) ; physics: 0.0 inner-18t enemy value confirms choke holds cleanly without mineral-line breach
  (define post10m-rec-w-buf
    (if (and post10m-def-econ-recovery? (or (>= t-bases 2) exp-active?))
        (max 0 (- WE-POST10M-DEF-ECON-FLOOR-W w-phys))
        0))
  (define active-home-siege-or-overrun?
    (and under-attack?
         (or (>= home-val-18 (max 450.0 (* 0.65 ally-val-est))) ; physics: >= 450.0 & >= 0.65x standing army inner-18t siege force (ignores 1-2 unit harass #5198872/#5201867)
             (> vis-near-sup ally-army-sup) ; physics: visible <= 34t siege force outnumbers standing army
             (not (frame-perception? fp)))))
  (define besieged-army-depleted?
    (and active-home-siege-or-overrun?
         (< ally-army-sup (* 0.45 s-safe)))) ; physics: < 0.45x safety floor under active siege pauses worker replacement
  ;; W69-P0-2: Anti-Greedy-Macro Worker Parity Floor (5:30..9:30):
  ;; When scouting a greedy 3-base macro opponent (`enemy_bases >= 3` or `believed_enemy_workers >= 55`),
  ;; maintain uninterrupted SCV/Probe/Drone production up to 68..74 workers (`min(74, enemy_workers + 4)`)
  ;; unless actively in `defend-rush` with local home breach!
  (define defend-rush-local-home-breach?
    (and (eq? posture 'defend-rush)
         (or active-base-perim-rush-threat?
             enemy-within-24t-of-th?
             (> home-val-18 0.0)
             (>= home-val-34 BO-HOME-THREAT-VAL-34))))
  (define continuous-worker-cap
    (compute-continuous-worker-capacity
     race enemy-race sec
     #:optimal-live-mineral-slots optimal-live-mineral-slots
     #:r-bases (max 1 r-bases)
     #:pend-bases pend-bases
     #:pretrain-pend pretrain-pend
     #:exp-active? exp-active?
     #:std-geysers std-g
     #:rich-geysers rich-geysers
     #:active-orbitals (count-equivalent-structures rdy 'orbital-command)
     #:units (macro-step-input-unit-counts input)
     #:supply-used (macro-step-input-supply-used input)
     #:minerals (macro-step-input-minerals input)
     #:gas (macro-step-input-gas input)
     #:neural-present? (not (not eff-ndir-we))
     #:g-workers g-workers-raw
     #:w-workers-sim w-workers-sim
     #:sp-workers sp-workers-we
     #:sp-army sp-army-we
     #:own-recent-lost own-recent-60s-lost
     #:enemy-est-workers enemy-est-workers
     #:enemy-est-bases enemy-est-bases))
  (define greedy-macro-parity-active?
    (and owm-present?
         (>= sec WE-GREEDY-PARITY-START-SEC)
         (<= sec WE-GREEDY-PARITY-END-SEC)
         (or (>= enemy-est-workers WE-GREEDY-PARITY-ENEMY-WORKERS)
             (and (>= enemy-conf-bases-we WE-GREEDY-PARITY-ENEMY-BASES)
                  (>= sec 420.0) ; pro-data: >= 7:00 unscouted-worker 3-base macro opponent activates parity ramp
                  (not mass-prod-or-deficit-timing-surge?)
                  (or (>= ally-army-sup (* 0.75 s-safe)) ; governor-param: >= 0.75x army parity confirms non-crisis 3b macro race
                      (< workers 56)))) ; pro-data: < 56w keeps ramping vs unbreached 3-base opponent without over-replacing >= 66w under army deficit
         (>= t-bases 2) ; physics: >= 2 own bases prevents 1-base worker over-saturation before Natural starts
         (not (memq posture '(defend-worker-rush cheese-commit)))
         (not defend-rush-local-home-breach?)
         (not besieged-army-depleted?)
         (< (macro-step-input-supply-used input) 184))) ; physics: < 184/200 preserves late-game army headroom
  (define greedy-macro-parity-target-w
    (if greedy-macro-parity-active?
        (min continuous-worker-cap
             (max WE-GREEDY-PARITY-MIN-TARGET
                  (+ enemy-est-workers 4))) ; pro-data: match believed_enemy_workers + 4 bounded continuously by physical mining capacity
        0))
  (define greedy-parity-w-buf
    (cond
      [(not greedy-macro-parity-active?) 0]
      [(>= t-bases 3) (max 0 (- greedy-macro-parity-target-w w-phys))] ; physics: 3+ bases sustains parity + 4th transfer buffer
      [else (min 12 (max 0 (- greedy-macro-parity-target-w w-phys)))])) ; physics: 2 bases holds <= +12 pre-transfer buffer while 3rd TH starts
  (define continuous-oversat-buf
    (if (and unbreached-macro-sat?
             (or (>= sec 575.0) ; pro-data: >= 9:35 unlocks continuous multi-base 3rd-worker & morph capacity
                 (and (>= r-bases 4) (>= sec 485.0)))) ; pro-data: >= 4 ready bases past 8:05 tracks multi-base capacity
        (max 0 (- continuous-worker-cap w-phys))
        0))
  (define w-buf
    (max post10m-rec-w-buf
         greedy-parity-w-buf
         continuous-oversat-buf
         (if exp-active?
             (max opening-nat-grace midgame-raider-buf macro-sat-transfer-buf (* 3 (max 1 r-bases))) ; physics: 3-worker transfer buffer per ready base
             (max opening-nat-grace midgame-raider-buf macro-sat-transfer-buf))))

  ;; Condition `pro-w0` on the active strategic regime (`two-base-timing` / `defensive-anti-allin`
  ;; worker band when uncovered against a sharp timing push; clean pro macro curve in standard macro).
  (define pro-w-macro (pro-target-workers-at race enemy-race frame))
  (define pt-safe-townhall-ramp?
    (and (memq race '(Terran Protoss))
         (>= r-bases 2) ; pro-data: >= 2 bases P/T disjoint TownHall throughput saturates continuously
         (< workers WE-PT-RAMP-WORKER-CAP)
         (>= ally-army-sup (* 0.75 s-safe)) ; governor-param: >= 0.75x safety parity prevents Probe/SCV over-replacement
         (or (>= sec 365.0) (not timing-hold-active?)) ; pro-data: >= 6:05 overrides timing-hold stall while preserving 6:00 push
         (not enemy-within-24t-of-th?)
         (not (memq posture '(defend-worker-rush cheese-commit)))))
  (define pro-w0
    (cond
      [(memq posture '(defend-worker-rush defend-rush cheese-commit))
       (define rush-w
         (pro-target-workers-at race enemy-race frame
                                #:scenario-weights (and (pair? scen-weights) scen-weights)))
       (cond
         [(and (eq? race 'Zerg)
               timing-hold-active?
               (eq? posture 'defend-rush)
               (or (< sec 420.0) ; pro-data: < 7:00 early rush brake
                   (and (<= enemy-conf-bases-we 2) (< ally-val-est (* 0.85 s-safe-val))))) ; pro-data: <= 2-base timing push holds <= 52w until >= 0.85x safety parity
          (min (exact->inexact WE-ZERG-TIMING-WORKER-CAP) rush-w)]
         [(and (eq? race 'Zerg)
               (eq? posture 'defend-rush)
               (>= sec 420.0) ; pro-data: >= 7:00 post-early defend-rush outgunned worker cap
               (< ally-army-sup (* 0.65 s-safe))) ; governor-param: < 0.65x safe army halts Zerg over-droning
          (min rush-w
               (exact->inexact
                (max (if post10m-def-econ-recovery? WE-POST10M-DEF-ECON-FLOOR-W 0)
                     workers
                     optimal-live-mineral-plus-gas-slots)))]
         [else rush-w])]
      [(and timing-hold-active? (not pt-safe-townhall-ramp?))
       (define mu-key (pro-matchup-key race enemy-race))
       (define tb-band (pro-scenario-metric-band-at mu-key 'two-base-timing 'workers sec))
       (define da-band (pro-scenario-metric-band-at mu-key 'defensive-anti-allin 'workers sec))
       (define p25-w
         (if stalled-2base-timing?
             (pro-scenario-band-p25 tb-band)
             (min (pro-scenario-band-p25 tb-band) (pro-scenario-band-p25 da-band))))
       (define p50-w
         (if stalled-2base-timing?
             (pro-scenario-band-p50 tb-band)
             (min (pro-scenario-band-p50 tb-band) (pro-scenario-band-p50 da-band))))
       (define sit-tb-w
         (pro-situational-target-workers-at race enemy-race frame
                                            #:situation 'two-base-timing
                                            #:quantile 'p50))
       (define band-w
         (min sit-tb-w
              (+ p25-w (* (- 1.0 (clamp-fl (/ (- w-timing-regime 0.55) 0.45) 0.0 1.0))
                          (- p50-w p25-w)))))
       (define zerg-bounded-w
         (if (eq? race 'Zerg)
             (min (exact->inexact WE-ZERG-TIMING-WORKER-CAP)
                  (if (>= sec 330.0) ; pro-data: >= 5:30 3-base timing defense window
                      (max (exact->inexact WE-ZERG-TIMING-WORKER-FLOOR) band-w)
                      band-w))
             band-w))
       (min pro-w-macro zerg-bounded-w)]
      [post-pressure-catchup?
       (max pro-w-macro
            (pro-situational-target-workers-at race enemy-race frame
                                               #:situation 'post-pressure-catchup
                                               #:quantile 'p50))]
      [else pro-w-macro]))
  (define zerg-safe-owm-w-ramp
    (if zerg-safe-early-owm-macro?
        (+ 23.0 (* 10.5 (clamp-fl (/ (- sec 135.0) 105.0) 0.0 1.0))) ; pro-data: 23.0@2:15 -> 33.5@4:00 LotV Pro 3-base Zerg Drone ramp
        0.0))
  ;; A supply-triggered Hatchery or Pool cannot start if the curve between
  ;; pro samples leaves larvae idle below its trigger. Use the opening ramp
  ;; for safe Zerg timings that plan to saturate at least one mineral line.
  ;; The build's worker cap and the existing survival limits still apply.
  (define pro-w
    (max zerg-safe-owm-w-ramp
         (if (and (not handoff-active?)
                  (or (not cheese-meta) drone-opening?)
                  (not (eq? posture 'defend-rush))
                  (< frame 2912)) ; pro-data: < 2:10 opening continuous worker ramp
             (max pro-w0 (+ 2.0 (pro-target-workers-at race enemy-race 2688))) ; pro-data: 2:00 knot + morph margin
             pro-w0)))
  (define bo-w-cap
    (cond
      [(and (eq? posture 'cheese-commit) cheese-meta (not handoff-cap-expired?))
       (bo-cheese-meta-worker-cap cheese-meta)]
      [(and handoff
            (bo-handoff-spec-worker-cap handoff)
            (not handoff-cap-expired?))
       (bo-handoff-spec-worker-cap handoff)]
      [else #f]))
  ;; W72-P0-1: Zero-Hard-Ceiling Continuous Worker Curve:
  ;; `race-macro-cap` is now strictly the continuous physical + MULE-offset + turnover + neural
  ;; shadow-price capacity (`continuous-worker-cap`), with zero hardcoded 66/68/70/72 scalar clamps,
  ;; tapering smoothly once `supply_used >= 184` with `minerals >= 1400` and `gas >= 700`.
  (define sup-used-we (macro-step-input-supply-used input))
  (define mins-we (macro-step-input-minerals input))
  (define gas-we (macro-step-input-gas input))
  (define race-macro-cap
    (if (and post10m-def-econ-recovery?
             (>= t-bases 2)
             (< sup-used-we 184)) ; physics: < 184 supply preserves >= 42w post-10m recovery floor even on depleted patches
        (max WE-POST10M-DEF-ECON-FLOOR-W continuous-worker-cap)
        continuous-worker-cap))
  (define endgame-high-bank-taper?
    (and (>= sup-used-we 184) ; physics: >= 184/200 near-maxout supply onset
         (>= mins-we 1400)    ; physics: >= 1400M unspent mineral bank
         (>= gas-we 700)))    ; physics: >= 700G unspent Vespene bank
  (define end-w-cap
    (cond
      [endgame-high-bank-taper?
       continuous-worker-cap]
      [(and (>= sup-used-we 188) (>= workers 62)) ; physics: >= 188/200 maxout supply pinch pauses adding extra workers when bank is low
       (min continuous-worker-cap workers)]
      [(and post10m-def-econ-recovery? (>= t-bases 2) (< sup-used-we 184)) ; physics: < 184 supply preserves >= 42w post-10m recovery floor
       (max WE-POST10M-DEF-ECON-FLOOR-W continuous-worker-cap)]
      [else continuous-worker-cap]))

  ;; When unbreached (`unbreached-macro-sat?`), target full physical mineral+gas saturation
  ;; of active+constructing bases via `pro-macro-target-workers-at` so 1-base-skewed mirror
  ;; curves never clamp TownHall worker production at 32..34@5m or 42..44@7m!
  (define g-workers-prelim
    (if (goal-activations? goals) (goal-activations-workers goals) 0.80)) ; governor-param: default 0.80 worker activation
  (define base-pro-ceil
    (inexact->exact (ceiling (+ pro-w zerg-morph-lead))))
  (define macro-pro-ceil
    (inexact->exact (ceiling (+ pro-w-macro zerg-morph-lead))))
  (define terran-multi-base-floor
    (cond
      [(and (>= r-bases 4) cap-air-turtle-regime?) 60] ; pro-data: 60 SCVs on 4+ bases funds 6-8 gas anti-capital air
      [cap-air-turtle-regime?                      52] ; pro-data: 52 SCVs on 3 bases funds 6-gas Starport transition
      [else                                        46])) ; pro-data: >= 46w floor on 3+ bases fixes 1-base-skewed TvT curve
  (define midgame-sat-floor-active?
    (and (not (memq posture '(defend-worker-rush cheese-commit)))
         (or unbreached-macro-sat?
             unbreached-tempo-window?
             (>= sec 300.0) ; pro-data: >= 5:00 midgame saturation floor prevents 16..22 W* collapse even pre-handoff
             (and handoff-active? (>= active-mining-bases 3))
             (and pt-safe-townhall-ramp? (>= sec 240.0))))) ; pro-data: >= 4:00 continuous P/T TownHall worker ramp
  (define midgame-base-sat-floor
    (if midgame-sat-floor-active?
        (let* ([raw-fl (min race-macro-cap
                            (max (if (and post10m-def-econ-recovery? (or (>= t-bases 2) exp-active?))
                                     WE-POST10M-DEF-ECON-FLOOR-W
                                     0)
                                 (if (and (>= sec 570.0) (or unbreached-macro-sat? zerg-4b-unpressured-5th-ok?)) ; pro-data: >= 9:30 allows 4-6b 3rd-worker/morph capacity up to continuous-worker-cap
                                     race-macro-cap
                                     0)
                                 (+ (* SC2-IDEAL-WORKERS-PER-MINERAL-LINE ready-safe-bases)
                                    (* SC2-IDEAL-WORKERS-PER-GEYSER std-g)
                                    (* 2 rich-geysers)
                                    pretrain-pend
                                    (inexact->exact (round zerg-morph-lead))
                                    (if (and (memq race '(Terran Protoss)) (>= sec 240.0) (= ready-safe-bases 2))
                                        (* 2 ready-safe-bases) ; physics: +2 P/T builder/transfer buffer per base on 2 bases (42 on 2b)
                                        0))))]
               [curve-paced-fl
                (cond
                  [(and (>= sec 570.0) (or unbreached-macro-sat? zerg-4b-unpressured-5th-ok?)) ; pro-data: >= 9:30 unbreached multi-base macro tracks continuous physical capacity
                   raw-fl]
                  [(or unbreached-macro-sat?
                       (and unbreached-tempo-window?
                            (not active-base-perim-rush-threat?)
                            (not confirmed-timing-hold?)))
                   (min raw-fl
                        (inexact->exact
                         (ceiling (+ (pro-macro-target-workers-at
                                      race enemy-race frame
                                      #:active-bases ready-safe-bases
                                      #:active-geysers r-geysers
                                      #:rich-geysers rich-geysers
                                      #:pretrain-pend pretrain-pend
                                      #:macro-cap race-macro-cap)
                                     zerg-morph-lead))))]
                  [(and (>= sec 510.0) ; pro-data: >= 8:30 saturates all active bases up to race_macro_cap when covered
                        (or (eq? race 'Zerg)
                            (and (not timing-hold-active?) (>= ally-army-sup (* 0.75 s-safe)))))
                   raw-fl]
                  [pt-safe-townhall-ramp?
                   (min raw-fl
                        (max base-pro-ceil
                             macro-pro-ceil
                             (if (and (>= sec 365.0) (>= ready-safe-bases 3))
                                 48 ; pro-data: >= 48w post-6:05 3-base P/T floor fixes 31w PvP/TvT mirror stall
                                 0)))] ; pro-data: unbreached P/T TownHalls track full pro worker ramp
                  [(eq? posture 'defend-rush)
                   (min raw-fl (max (if (>= ready-safe-bases 3) 48 42) base-pro-ceil))] ; pro-data: >= 42w on 2b / >= 48w on 3b under defend-rush
                  [(and (memq race '(Terran Protoss)) (>= sec 300.0))
                   (min raw-fl (max (if (>= ready-safe-bases 2) 40 22) base-pro-ceil))] ; pro-data: >= 40w P/T floor on 2+ bases past 5:00
                  [else
                   (min raw-fl (max (if (>= ready-safe-bases 2) 34 19) base-pro-ceil))])]) ; pro-data: >= 34w 2+-base floor preserves ZvZ Roach curve
          (cond
            [(and (eq? race 'Zerg)
                  timing-hold-active?
                  (not unbreached-macro-sat?)
                  (not zerg-4b-unpressured-5th-ok?)
                  (or (not (eq? posture 'defend-rush))
                      (< sec 420.0)
                      timing-home-breach?
                      (and (<= enemy-conf-bases-we 2) (< ally-val-est (* 0.85 s-safe-val))))) ; pro-data: >= 7:00 >=3b defend-rush unlocks recovery; <=2b timing holds <=52w
             (min WE-ZERG-TIMING-WORKER-CAP curve-paced-fl)]
            [(and (>= sec 210.0) ; pro-data: 3:30..7:30 <=2-base timing army-parity window (#5197581)
                  (<= sec 450.0)
                  (not unbreached-macro-sat?)
                  (<= enemy-conf-bases-we 2) ; pro-data: <=2 enemy bases marks timing push (never self-cap vs >=3b macro)
                  (>= ready-safe-bases 3)
                  (>= s-safe 16.0) ; physics: >=16.0-supply OWM enemy army threat (0 effect on peaceful 0-threat macro)
                  (< ally-army-sup (* 0.80 s-safe)) ; governor-param: <0.80x OWM safety floor
                  (< ally-army-sup (* 0.80 (pro-target-army-supply-at race enemy-race frame)))) ; pro-data: <0.80x pro army curve
             (min WE-ZERG-TIMING-WORKER-CAP curve-paced-fl)] ; pro-data: hold <=52w 2.5-base saturation vs <=2b timing until >=0.80x parity
            [(and (memq race '(Terran Protoss))
                  (not unbreached-macro-sat?)
                  (< ally-army-sup (* 0.75 s-safe)))
             (min (sub1 WE-PT-RAMP-WORKER-CAP) curve-paced-fl)] ; pro-data: < 66w ceiling when P/T under threat & < 0.75 * s_safe
            [else curve-paced-fl]))
        0))
  (define eff-pro-ceil
    (max midgame-base-sat-floor
         (if greedy-macro-parity-active? greedy-macro-parity-target-w 0)
         (if (and (memq race '(Terran Protoss))
                  handoff-active?
                  (memq posture '(macro-expand counter-timing anti-turtle))
                  (>= r-bases 3)     ; pro-data: >= 3 ready bases unlocks multi-base mirror worker floor
                  (>= sec 365.0)     ; pro-data: >= 6:05 3-base saturation window
                  (>= g-workers-prelim 0.50)) ; governor-param: >= 0.50 neural worker activation
             (max base-pro-ceil (min w-phys terran-multi-base-floor))
             base-pro-ceil)))
  (define besieged-worker-floor
    (cond
      [post10m-def-econ-recovery? WE-POST10M-DEF-ECON-FLOOR-W]
      [(>= active-mining-bases 2) 24] ; physics: >= 24w 1.5-line survival floor across >= 2 living bases prevents W*=16 collapse (#5201867/#5201872/#5201873)
      [else SC2-IDEAL-WORKERS-PER-MINERAL-LINE]))
  (define besieged-w-cap
    (if besieged-army-depleted?
        (max besieged-worker-floor workers)
        race-macro-cap))
  (define zerg-66plus-severely-outgunned?
    (and (eq? race 'Zerg)
         (>= workers 66) ; pro-data: >= 66 Drones already saturates 3.5-4 bases before emergency army catchup
         (>= bel-enemy-val-raw 2500.0) ; physics: >= 2500 believed enemy army marks heavy mid/late combat force
         (or (< ally-army-sup (* 0.60 s-safe)) ; governor-param: < 0.60x safety army halts >= 66w over-droning
             (< ally-val-est (* 0.50 bel-enemy-val-raw))))) ; physics: < 0.50x believed enemy army value halts >66w droning until army catches up
  (define zerg-defend-rush-outgunned-w-cap
    (cond
      [zerg-66plus-severely-outgunned?
       workers]
      [(and (eq? race 'Zerg)
            (eq? posture 'defend-rush)
            (not greedy-macro-parity-active?)
            (>= sec 420.0) ; pro-data: >= 7:00 post-early defend-rush outgunned worker ceiling
            (< ally-army-sup (* 0.65 s-safe))) ; governor-param: < 0.65x safe army halts Zerg over-droning on depleted patches
       (min (inexact->exact (ceiling pro-w0))
            (max (if post10m-def-econ-recovery? WE-POST10M-DEF-ECON-FLOOR-W 0)
                 workers
                 optimal-live-mineral-plus-gas-slots))]
      [else race-macro-cap]))
  (define early-survival-w-cap
    (if (and early-survival-deficit?
             (not greedy-macro-parity-active?)
             (>= workers SC2-IDEAL-WORKERS-PER-MINERAL-LINE)) ; physics: preserve >= 1 saturated mineral line
        (if (eq? race 'Zerg)
            (let ([surv-r (/ ally-val-est (max 1.0 early-survival-val-floor))])
              (max workers
                   (min WE-ZERG-TIMING-WORKER-FLOOR
                        (+ workers (if (< surv-r 0.55) 2 4))))) ; governor-param: cap extra Zerg Drones until standing army meets >= 0.70x survival floor
            (max workers
                 (+ (* SC2-IDEAL-WORKERS-PER-MINERAL-LINE (max 1 r-bases))
                    (* SC2-IDEAL-WORKERS-PER-GEYSER std-g)
                    (* 2 rich-geysers)))) ; physics: pause P/T oversaturation/pretrain extra workers until standing army meets >= 0.70x floor
        race-macro-cap))
  (define zerg-allin-brake-w-cap
    (cond
      [zvz-low-drone-roach-counter-brake?
       (min 24 (max SC2-IDEAL-WORKERS-PER-MINERAL-LINE workers))] ; pro-data: <= 24 Drones vs <= 23-Drone mass-Roach counter-all-in (#5191935)
      [zerg-2base-allin-drone-brake?
       zerg-2base-allin-w-cap]
      [else race-macro-cap]))
  (define raw-w-star
    (max SC2-STARTING-WORKERS
         (min (or bo-w-cap race-macro-cap)
              besieged-w-cap
              zerg-defend-rush-outgunned-w-cap
              zerg-allin-brake-w-cap
              early-survival-w-cap
              end-w-cap
              eff-pro-ceil
              (+ w-phys w-buf))))
  ;; W70-P0-2: Layer-3 -> Layer-4 Neural Worker Target Delegation (`workers` head + `w-workers` simplex + `nabla Phi_theta`):
  ;; Above the 38-worker 2-base safety backbone (preserving W62's <38..42w transient scout-ping protection and W69's
  ;; greedy-macro parity floor unless workers head is strongly suppressed < 0.25), continuously modulate `W*` by `-6..+3`.
  (define w62-protected-tempo-backbone?
    (and unbreached-tempo-window?
         (not zerg-2base-allin-drone-brake?)
         (not zvz-low-drone-roach-counter-brake?)
         (or (< workers 38) ; pro-data: < 38w 2-base saturation backbone protected from transient early scout dips
             (and (eq? posture 'defend-rush) (< workers 44))))) ; pro-data: W62 < 44w 3-base transient defend-rush continuity
  (define neural-w-star-delta
    (if (and eff-ndir-we
             (not (and (or unbreached-macro-sat? zerg-4b-unpressured-5th-ok?) (>= sec 570.0))) ; governor-param: post-9:30 continuous-worker-cap already integrates neural-shift directly
             (>= raw-w-star 40) ; pro-data: >= 40w post-2-base saturation delegates target pacing to goal-cortex
             (not timing-hold-active?)
             (not zerg-2base-allin-drone-brake?)
             (not zvz-low-drone-roach-counter-brake?)
             (not (memq posture '(defend-rush defend-worker-rush cheese-commit)))
             (not w62-protected-tempo-backbone?)
             (not (and greedy-macro-parity-active? (>= g-workers-raw 0.25))))
        (let ([w-drive (+ (* 0.65 (- g-workers-raw 0.55)) ; governor-param: centered workers head sensitivity
                          (* 1.45 (- w-workers-sim 0.18)) ; governor-param: 6-way conserved flow-simplex worker share sensitivity
                          (* 0.80 sp-workers-we))])       ; governor-param: analytical worker shadow-price sensitivity
          (inexact->exact (round (clamp-fl (* 10.0 w-drive) -6.0 3.0)))) ; governor-param: -6..+3 neural W* modulation
        0))
  (define neural-w-star-floor
    (if (and (>= r-bases (if (eq? race 'Zerg) 3 4)) ; pro-data: >= 3-base Zerg / >= 4-base T/P macro saturation floor
             (>= raw-w-star 66)) ; pro-data: >= 66w 3+ mineral-line + 6-gas pro saturation floor
        66
        38)) ; pro-data: >= 38w 2-base mineral+gas floor preserved under neural trim
  (define w-star
    (if (= neural-w-star-delta 0)
        raw-w-star
        (min (or bo-w-cap race-macro-cap)
             besieged-w-cap
             zerg-defend-rush-outgunned-w-cap
             zerg-allin-brake-w-cap
             early-survival-w-cap
             end-w-cap
             (+ w-phys w-buf)
             (max neural-w-star-floor (+ raw-w-star neural-w-star-delta)))))

  ;; Continuous Neural Larva Split (`zerg-worker-frac` in [0.0, 1.0])
  (define zerg-acute-breach?
    (or (eq? posture 'defend-worker-rush)
        (and besieged-army-depleted?
             (not post10m-def-econ-recovery?)
             (>= workers besieged-worker-floor))
        (and under-attack? (< ally-army-sup 6.0)) ; physics: < 6 army supply during active in-base attack
        (and (not post10m-def-econ-recovery?)
             (> imm-home-thr 0.70)))) ; governor-param: > 0.70 imminent home threat yields 100% Larvae to defenders
  (define peaceful-drone-surge-cap
    (if (eq? enemy-race 'Zerg) 43 50)) ; pro-data: 43w ZvZ / 50w ZvP-ZvT opening surge before blended Drone+Army ramp
  (define zerg-gas-bank-flush-due?
    (and (eq? race 'Zerg)
         (or handoff-active? (>= frame 5600)) ; pro-data: >= 4:10 (5600f) or post-handoff flushes surplus Vespene into combat units
         (>= workers (if (eq? enemy-race 'Zerg) 38 43)) ; pro-data: >= 38w ZvZ / >= 43w ZvP-ZvT starts gas-army hatch lead time
         (>= (resource-ledger-avail-gas ledger) 220))) ; physics: >= 220G unspent Vespene shifts Larvae into gas army
  (define zerg-unpressured-early-macro?
    (and (eq? race 'Zerg)
         (<= frame 7952) ; pro-data: <= 5:55 (7952f) early-midgame Zerg Drone ramp window
         (< bel-enemy-val-raw 2000.0) ; physics: < 2000 believed enemy army excludes mid/late deathballs
         (not early-survival-deficit?)
         (not zerg-2base-allin-drone-brake?)
         (not zvz-low-drone-roach-counter-brake?)
         (not under-attack?)
         (not active-base-perim-rush-threat?)
         (not enemy-within-24t-of-th?)
         (not confirmed-timing-hold?)
         (not enemy-stopped-exp?)
         (<= proxy-p 0.0)
         (not (memq posture '(defend-worker-rush defend-rush cheese-commit)))
         (< owm-raider-val 300.0) ; physics: < 300 mobile-raider pack excludes active harass waves
         (or (< imm-enemy-sup 4.0) ; physics: < 4 reachable enemy supply = passive opening
             (and (<= imm-enemy-sup (max 8.0 (* 1.15 ally-army-sup))) ; physics: distant passive force covered by standing army
                  (< home-val-34 100.0))))) ; physics: < 100 enemy value within 34t of home bases
  (define zerg-peaceful-droning?
    (and (not under-attack?)
         (not confirmed-timing-hold?)
         (not zerg-2base-allin-drone-brake?)
         (not zvz-low-drone-roach-counter-brake?)
         (not zerg-gas-bank-flush-due?)
         (< workers peaceful-drone-surge-cap)
         (or (< workers 24) ; pro-data: < 24w 1.5-base opening Drone ramp
             (not eff-goals-we)
             (>= g-workers-raw WE-GOAL-WORKER-FLOOR)) ; governor-param: >= 24w yields 1.0 override when neural cortex inhibits workers
         (or (< imm-enemy-sup 4.0) ; physics: < 4 reachable enemy supply = passive opening/natural posture
             zerg-unpressured-early-macro?)
         (>= ally-army-sup (max 6.0 (if zerg-unpressured-early-macro? (* 0.85 s-safe) s-safe))))) ; pro-data: >= 6 standing army supply & safety floor covered
  (define worker-loss-recovery-active?
    (and (>= own-workers-lost WE-WORKER-LOSS-RECOVERY-MIN)
         (not zerg-acute-breach?)
         (not under-attack?)
         (< imm-home-thr 0.35) ; governor-param: < 0.35 perimeter threat allows immediate worker replacement
         (< workers (- w-star 2)))) ; physics: active worker deficit after worker losses
  (define zvz-safe-drone-cap
    (max WE-ZVZ-SAFE-DRONE-MIN-CAP
         (min WE-ZVZ-SAFE-DRONE-MAX-CAP
              (+ (* 2 SC2-IDEAL-WORKERS-PER-MINERAL-LINE)
                 (* SC2-IDEAL-WORKERS-PER-GEYSER (min 4 r-geysers))
                 (if (>= t-bases 3) 6 0))))) ; physics: 2 mineral lines (32) + active geysers + 3rd Hatch transfer lead
  (define raw-goal-larva-frac
    (if (goal-activations? eff-goals-we)
        (let* ([hlf (goal-larva-worker-fraction eff-goals-we)]
               [slf (if fsim-we
                        (/ w-workers-sim (max 1e-6 (+ w-workers-sim w-army-sim)))
                        hlf)])
          (clamp-fl (+ (* 0.60 hlf) (* 0.40 slf)) 0.0 1.0)) ; governor-param: 60/40 blend of cubic larva head & conserved flow-simplex worker/army ratio
        0.75)) ; governor-param: default 0.75 Drone Larva share when goals omitted
  (define surv-larva-cap
    (if (and early-survival-deficit?
             (>= workers SC2-IDEAL-WORKERS-PER-MINERAL-LINE)) ; physics: >= 16 Drones shifts Larva to standing army until >= 0.70x enemy value
        (let ([surv-ratio (/ ally-val-est (max 1.0 early-survival-val-floor))])
          (cond
            [(and (< surv-ratio 0.35) (>= workers 20)) 0.0] ; physics: severe <0.35x survival floor collapse routes 100% Larvae to army
            [(< surv-ratio 0.70) (min 0.25 raw-goal-larva-frac)] ; governor-param: <0.70x survival floor deficit caps Drone Larva share <= 0.25
            [else (min 0.35 raw-goal-larva-frac)])) ; governor-param: approaching survival floor caps Drone Larva share <= 0.35
        1.0))
  (define allin-brake-larva-cap
    (cond
      [zvz-low-drone-roach-counter-brake?
       (if (>= workers 24) ; pro-data: >= 24 Drones halts droning against <= 23-Drone mass-Roach counter-all-in
           0.0
           (min 0.15 raw-goal-larva-frac))] ; governor-param: <= 0.15 Drone Larva share routes >= 85% Larvae to Roaches/Spines
      [zerg-2base-allin-drone-brake?
       (cond
         [(>= workers zerg-2base-allin-w-cap) 0.0] ; physics: 0% Drone Larva share once 41..44 Drone ceiling is reached
         [(>= workers 38) ; pro-data: >= 38 Drones (2 saturated lines + 2 gas) shifts >= 82% Larvae into combat units
          (min 0.18 raw-goal-larva-frac)] ; governor-param: <= 0.18 Drone Larva share above 38 Drones vs 2-base all-in
         [else
          (min 0.30 raw-goal-larva-frac)])] ; governor-param: <= 0.30 Drone Larva share below 38 Drones vs 2-base all-in
      [else 1.0]))
  (define zerg-worker-frac
    (cond
      [(not (eq? race 'Zerg)) 1.0]
      [zerg-acute-breach? 0.0]
      [zerg-66plus-severely-outgunned? 0.0]
      [(or (and early-survival-deficit? (>= workers SC2-IDEAL-WORKERS-PER-MINERAL-LINE))
           zvz-low-drone-roach-counter-brake?
           zerg-2base-allin-drone-brake?)
       (min surv-larva-cap allin-brake-larva-cap)] ; physics: stricter of survival-floor brake and 2-base all-in brake governs Larva split
      [(and zerg-safe-early-owm-macro?
            (< workers 35)) ; pro-data: 2:15..4:30 safe-OWM Zerg ramps smoothly to 31..34 Drones & 3 Hatcheries by 4:00
       (max (if (< imm-enemy-sup 2.0) 0.88 0.82) raw-goal-larva-frac)] ; governor-param: >= 0.82..0.88 Drone Larva share under safe OWM
      [(or (and (not handoff-active?)
                (not under-attack?)
                (not zerg-gas-bank-flush-due?)
                (< imm-enemy-sup 4.0)
                (or (< workers 24) (not eff-goals-we) (>= g-workers-raw WE-GOAL-WORKER-FLOOR)) ; pro-data: < 24w opening or healthy neural worker drive
                (< workers peaceful-drone-surge-cap)) ; physics: < 4 supply peaceful opening up to Drone benchmark
           zerg-peaceful-droning?)
       1.0]
      [(and worker-loss-recovery-active? (< workers 38)) ; pro-data: < 38w raid recovery prioritizes Drone replacement
       (max 0.68 raw-goal-larva-frac)] ; governor-param: >= 0.68 Drone Larva share after losing >= 6 workers
      [confirmed-timing-hold?
       (cond
         [(>= workers WE-ZERG-TIMING-WORKER-FLOOR)
          (min 0.25 raw-goal-larva-frac)] ; governor-param: <= 0.25 Larva Drone share once >= 46w under timing hold
         [(and unbreached-tempo-window?
               (>= enemy-est-bases 3) ; pro-data: >= 3 enemy bases is macro opponent, not 1-2b timing all-in
               (not active-base-perim-rush-threat?)
               (not confirmed-reaper-rush?)
               (< owm-raider-val 300.0) ; physics: < 300 mobile-raider pack excludes active Reaper/Baneling/Mutalisk raids
               (< workers 44)) ; pro-data: ramp to 44w 3-base floor vs unbreached >= 3b opponent
          (max WE-TEMPO-ZERG-DEFRUSH-LARVA raw-goal-larva-frac)]
         [else
          (min 0.55 (max 0.35 raw-goal-larva-frac))])] ; governor-param: balanced 35..55% Drone+Army split below 46w
      [worker-loss-recovery-active?
       (max 0.68 raw-goal-larva-frac)] ; governor-param: >= 0.68 Drone Larva share replaces lost workers when safe
      [(and post-pressure-catchup? (< workers 32)) ; pro-data: < 32w post-cheese catch-up prioritizes steady Drone recovery
       (max 0.65 raw-goal-larva-frac)] ; governor-param: >= 0.65 Drone Larva recovery floor when home is safe
      [(and post10m-def-econ-recovery?
            (or (>= t-bases 2) exp-active?))
       (max WE-POST10M-DEF-LARVA-FLOOR raw-goal-larva-frac)]
      ;; W62-P1-4B: Unbreached 3:00..6:30 (home-val-18 == 0, zero active perimeter rush threat)
      ;; keeps Zerg Larva Drone continuity through transient defend-rush or scouting pings.
      [(and unbreached-tempo-window?
            (not active-base-perim-rush-threat?)
            (not confirmed-timing-hold?)
            (not confirmed-reaper-rush?)
            (< owm-raider-val 300.0) ; physics: < 300 mobile-raider pack excludes active Reaper/Baneling/Mutalisk raids
            (eq? posture 'defend-rush)
            (< workers (if (eq? enemy-race 'Zerg) 44 48))) ; pro-data: 44w ZvZ / 48w ZvT-ZvP 5:00..6:00 saturation target
       (max WE-TEMPO-ZERG-DEFRUSH-LARVA raw-goal-larva-frac)]
      [(and (eq? posture 'defend-rush)
            (>= active-mining-bases 3)
            (< workers (if (>= sec 420.0) 58 44))) ; pro-data: <44w (<7m) / <58w (>=7m) on 3+ bases prevents Drone collapse
       (max WE-POST10M-DEF-LARVA-FLOOR raw-goal-larva-frac)] ; governor-param: >= 0.35 Larva Drone share on under-saturated 3+ bases
      [zerg-gas-bank-flush-due?
       (cond
         [(and (<= frame 10800) ; pro-data: <= 8:02 (10800f) 8m worker & army benchmark window
               (>= workers (if (eq? enemy-race 'Zerg) 56 65)) ; pro-data: 56w ZvZ vs 65w ZvT/ZvP 8m Drone target (accounts for morphs)
               (< (resource-ledger-avail-min ledger) 450)) ; physics: < 450M preserves 5th Hatchery + Roach/Hydra/Lurker morphs
          0.0] ; physics: 0.0 converts Larvae into gas army once 8m worker target is met
         [(and (<= frame 10800) ; pro-data: <= 8:02 (10800f) 8m worker & army benchmark window
               (>= workers (if (eq? enemy-race 'Zerg) 56 65))) ; pro-data: 56w ZvZ vs 65w ZvT/ZvP 8m Drone target (accounts for morphs)
          (min 0.15 raw-goal-larva-frac)] ; governor-param: <= 0.15 Drone Larva share above 450M once 8m Drone target met
         [(and (<= frame 8064) ; pro-data: <= 6:00 (8064f) 6m army & 4th-base benchmark window
               (>= workers (if (eq? enemy-race 'Zerg) 42 50)) ; pro-data: 42w ZvZ / 50w ZvP-ZvT 6m hatched Drone target met
               (< (resource-ledger-avail-min ledger) 220)) ; physics: < 220M preserves minerals for gas army & 300M 4th Hatchery
          0.0] ; physics: 0.0 breaks <220M Zeno Drone nibble while >= 220G Vespene awaits Roach/Hydra morphs
         [(and (<= frame 8064) ; pro-data: <= 6:00 (8064f) 6m army & 4th-base benchmark window
               (>= workers (if (eq? enemy-race 'Zerg) 42 50))) ; pro-data: 42w ZvZ / 50w ZvP-ZvT 6m hatched Drone target met
          (min 0.20 raw-goal-larva-frac)] ; governor-param: <= 0.20 Drone Larva share pours >= 80% Larvae into 6m gas army
         [(< (resource-ledger-avail-min ledger) 200) ; physics: < 200M mineral liquidity floor
          (min (if (<= frame 10800) 0.35 0.50) raw-goal-larva-frac)] ; governor-param: 0.35 blends Drones + gas army cleanly toward 8m
         [else
          (min 0.45 raw-goal-larva-frac)])]
      [(and greedy-macro-parity-active?
            (< workers greedy-macro-parity-target-w))
       (max (if (< workers 64) 0.50 0.40) raw-goal-larva-frac)] ; governor-param: uninterrupted Zerg Drone parity ramp vs greedy 3b opponent
      [(and zerg-unpressured-early-macro?
            (<= frame 7952) ; pro-data: <= 5:55 (7952f) 6:00 Zerg pro Drone ramp window
            (< workers (if (eq? enemy-race 'Zerg) 43 50))) ; pro-data: 43w ZvZ mirror vs 50w ZvP/ZvT 6m Drone target
       (max 0.82 raw-goal-larva-frac)] ; governor-param: >= 0.82 Drone Larva share hits 6:00 pro Drone benchmark without idle safety army bloat
      [(and unbreached-tempo-window?
            (not active-base-perim-rush-threat?)
            (not confirmed-timing-hold?)
            (not confirmed-reaper-rush?)
            (< owm-raider-val 300.0) ; physics: < 300 mobile-raider pack excludes active Reaper/Baneling/Mutalisk raids
            (< workers (if (eq? enemy-race 'Zerg) 44 48))) ; pro-data: 44w ZvZ / 48w ZvT-ZvP 5:00..6:00 saturation floor
       (max WE-TEMPO-ZERG-MACRO-LARVA raw-goal-larva-frac)]
      ;; W54-P0-3 (`#5185883` 20->22 Drone freeze fix): in safe unbreached ZvZ (`s-safe < 15.0`),
      ;; keep >= 0.55 Drone Larva share until saturating 2 mineral lines (`38..44` Drones).
      [(and (eq? enemy-race 'Zerg)
            (not active-rush-threat?)
            (not under-attack?)
            (not (eq? posture 'cheese-commit))
            (< s-safe WE-ZVZ-SAFE-LARVA-MAX-S-SAFE)
            (< workers zvz-safe-drone-cap))
       (max WE-ZVZ-SAFE-DRONE-FRAC-FLOOR raw-goal-larva-frac)] ; governor-param: safe ZvZ keeps >= 0.55 Drone Larva split up to 38..44 Drones
      [(and (>= workers peaceful-drone-surge-cap) (not worker-loss-recovery-active?))
       (min (cond
              [(>= frame 10800) 0.55] ; governor-param: post-8:02 climbs 64w -> 72w+ for 10m saturation
              [(>= workers (if (eq? enemy-race 'Zerg) 54 64)) 0.15] ; governor-param: once 64w met, pour Larvae into 8m army
              [else 0.48]) ; governor-param: 53->64w blended ramp hits 64w + 5th base + 3100+ army by 8m
            raw-goal-larva-frac)]
      [else raw-goal-larva-frac]))

  ;; 4 & 5. Paced Expansion Escrow vs Disjoint TownHall Worker Continuity (Law B):
  ;;   - When `workers >= 16 * r_bases` OR recovering Natural on `< 2` bases in `post-pressure-catchup?`,
  ;;     evaluate expansion commit/save BEFORE top-off workers so `50..150M` worker waves never nibble
  ;;     a Natural or nearly-ready expansion save into a 40-80s freeze (`TERRAN_111_STALL` fix)!
  ;;   - Only place `'T1-core` `sav=nexus/cc/hatchery` when `missing_min / max(4.0, m_rate) <= 12.0s`
  ;;     (unless <= 1 base or patch halving!).
  ;; Protect foundational T1 Bio upgrades (`Stimpack`/`Combat Shield`, `#5174561`) and ready
  ;; 0-count primary splash units (`Colossus #1` / `High Templar #1` / `Lurker #1`, `#5175397`)
  ;; from having their last 100..300M siphoned or escrowed by a 3rd/4th+ expansion!
  (define r-upgs (macro-step-input-researched-upgrades input))
  (define p-upgs (macro-step-input-pending-upgrades input))
  (define units (macro-step-input-unit-counts input))
  (define live-bio-sup-we
    (+ (count-equivalent-units units 'marine)
       (* 2 (count-equivalent-units units 'marauder))))
  (define protoss-total-splash
    (+ (count-equivalent-units units 'colossus)
       (count-equivalent-units units 'high-templar)
       (count-equivalent-units units 'archon)
       (count-equivalent-units units 'disruptor)))
  (define protoss-splash-inprog?
    (and (hash? etas)
         (or (hash-has-key? etas 'colossus)
             (hash-has-key? etas 'high-templar)
             (hash-has-key? etas 'archon)
             (hash-has-key? etas 'disruptor))))
  (define splash-step (and handoff-active? (zvz-splash-step ledger input)))
  (define urgent-combat-spike-min-headroom
    (cond
      [(and handoff-active? (not (eq? posture 'defend-worker-rush))
            (pvz-forge-headroom ledger input)) => values]
      [(< r-bases 2) 0]
      [(and (eq? race 'Terran)
            (or handoff-active? graduated-early-pressure?)
            (>= live-bio-sup-we 12) ; physics: >= 12 standing Bio supply needs Stimpack/Combat Shield ASAP
            (>= (resource-ledger-avail-gas ledger) 100) ; physics: 100G ready in hand for Stimpack/Shield
            (or (not (or (memq 'stimpack r-upgs) (memq 'stimpack p-upgs)))
                (not (or (memq 'combat-shield r-upgs) (memq 'combat-shield p-upgs))))
            (or (= (count-equivalent-structures tot 'barracks-techlab) 0)
                (> (ledger-open-slot-count ledger 'barracks-techlab-research) 0)))
       (if (= (count-equivalent-structures tot 'barracks-techlab) 0)
           250 ; physics: 150M 2nd Barracks + 100M SCV headroom when Reactor-locked
           200)] ; physics: 100M Stimpack/Shield + 100M SCV headroom
      [(and (>= t-bases 2) ; pro-data: fund Immortal #1-#2 on idle Robo with >=250G gas float before 3rd+ Nexus siphons 400M
            (eq? race 'Protoss)
            (> (count-equivalent-structures rdy 'robotics-facility) 0)
            (> (ledger-open-slot-count ledger 'robotics-facility) 0)
            (< (count-equivalent-units units 'immortal) 2) ; pro-data: first 2 Immortals anchor 2-base/3-base ground core
            (>= (resource-ledger-avail-gas ledger) 250)) ; physics: >= 250G surplus gas float while Robo sits idle
       275] ; physics: 275M Immortal mineral headroom on idle Robotics Facility
      [(and (= t-bases 3) ; pro-data: hold 4th Nexus until Splash #1 starts; never block 5th+ base
            (>= bel-enemy-val-raw 1200.0) ; physics: active midgame enemy army requires Splash #1 before 4th base
            (eq? race 'Protoss)
            (= protoss-total-splash 0)
            (not protoss-splash-inprog?)
            (or (and (> (count-equivalent-structures rdy 'robotics-bay) 0)
                     (> (ledger-open-slot-count ledger 'robotics-facility) 0)
                     (>= (resource-ledger-avail-gas ledger) 180)) ; physics: ~200G ready for Colossus #1
                (and (> (count-equivalent-structures rdy 'templar-archive) 0)
                     (>= (resource-ledger-avail-gas ledger) 150)))) ; physics: 150G ready for High Templar #1
       350] ; physics: 300M Colossus #1 + 50M Probe headroom before 4th Nexus
      [(and (eq? race 'Zerg)
            (>= r-bases 3)
            (> (count-equivalent-structures rdy 'hive) 0)
            (>= (resource-ledger-avail-gas ledger) 150) ; physics: >= 150G ready in hand for Hive combat upgrades
            (or (and (> (count-equivalent-structures rdy 'ultralisk-cavern) 0)
                     (> (ledger-open-slot-count ledger 'ultralisk-cavern) 0)
                     (not (or (memq 'chitinous-plating r-upgs) (memq 'chitinous-plating p-upgs))))
                (and (> (count-equivalent-structures rdy 'spawning-pool) 0)
                     (> (ledger-open-slot-count ledger 'spawning-pool) 0)
                     (not (or (memq 'zergling-attackspeed r-upgs) (memq 'zergling-attackspeed p-upgs)
                              (memq 'adrenal-glands r-upgs) (memq 'adrenal-glands p-upgs))))))
       350] ; physics: 150M Chitinous Plating + 200M Adrenal Glands headroom before 5th+ Hatchery siphons 300M
      [(and (eq? race 'Zerg)
            (>= r-bases 3)
            (>= bel-enemy-val-raw 1200.0)
            (> (count-equivalent-structures rdy 'hive) 0)
            (> (count-equivalent-structures rdy 'ultralisk-cavern) 0)
            (= (count-equivalent-units units 'ultralisk) 0)
            (>= (resource-ledger-avail-gas ledger) 180)) ; physics: >= 180G ready in hand for 275M/200G Ultralisk #1
       275] ; physics: 275M Ultralisk #1 headroom before 4th+ Hatchery siphons 300M
      [(and (eq? race 'Zerg)
            (= t-bases 3)
            (>= bel-enemy-val-raw 1200.0)
            (> (count-equivalent-structures rdy 'lurker-den) 0)
            (> (count-equivalent-units units 'hydralisk) 0)
            (= (count-equivalent-units units 'lurker) 0)
            (>= (resource-ledger-avail-gas ledger) 100)) ; physics: 100G ready for Lurker #1
       150] ; physics: 50M Lurker #1 + 100M Drone headroom before 4th Hatchery
      [else 0]))
  (define overdue-first-bay-commit-headroom
    (if (and (>= frame 5936) ; pro-data: >= 4:25 (5936f @ 22.4fps) overdue 4:15 1st upgrade bay commit window
             (<= frame 6384) ; pro-data: <= 4:45 (6384f @ 22.4fps) bounded 4:25..4:45 bay-before-3rd-commit window
             (>= t-bases 2)
             (>= workers 28) ; pro-data: >= 28 workers on >= 2 bases funds 1st upgrade bay
             (not (memq posture '(defend-worker-rush cheese-commit)))
             (not cap-air-turtle-regime?)
             (= (count-equivalent-structures
                 tot
                 (case race
                   [(Protoss) 'forge]
                   [(Terran) 'engineering-bay]
                   [else 'evolution-chamber]))
                0))
        (case race
          [(Protoss) 150] ; sc2-constant: 150M Forge mineral headroom before 3rd+ Nexus commit
          [(Terran) 125]  ; sc2-constant: 125M Engineering Bay mineral headroom before 3rd+ CC commit
          [else 75])      ; sc2-constant: 75M Evolution Chamber mineral headroom before 3rd+ Hatchery commit
        0))

  (define catchup-nat-urgent?
    (or (and (or post-pressure-catchup? unbreached-early-nat-due? vc-terran-post-bailout-nat-due? one-base-stabilized-nat-due?)
             (< t-bases 2)
             (= pend-bases 0))
        mined-out-emergency-expand?))
  (define catchup-3rd-urgent?
    (and post-pressure-catchup?
         (>= t-bases 2)
         (< t-bases 4) ; pro-data: post-vc-fallback catchup recovers smoothly to 3-4 bases
         (< t-bases (+ enemy-est-bases (if (eq? race 'Zerg) 1 0))) ; pro-data: Zerg catch-up parity is enemy_bases+1
         (= pend-bases 0)
         (not active-base-perim-rush-threat?)))
  (define (try-commit-or-reserve-expansion!)
    ;; Both stages select the next site from the same observed base count.
    ;; Honor an expansion the build order already funded or reserved. Once
    ;; construction is observed, the next site can be funded as usual.
    (when (and want-expand-now? (zero? same-step-exp-cnt)
               (or (not splash-step) mined-out-emergency-expand? patch-halving-due?
                   (>= (resource-ledger-avail-min ledger)
                       (+ (sc2-tech-node-min-cost (lookup-sc2-tech-node exp-sym))
                          (splash-step-minerals splash-step))))
               (or (= urgent-combat-spike-min-headroom 0)
                   mined-out-emergency-expand?
                   patch-halving-due?
                   bank-surge-due?
                   (and (or catchup-3rd-urgent? unbreached-terran-3rd-cc-ok? unbreached-zerg-3rd-hatch-ok? late-expansion-parity-due?)
                        (>= (resource-ledger-avail-min ledger)
                            (sc2-tech-node-min-cost (lookup-sc2-tech-node exp-sym)))) ; physics: funded 3rd/parity expand commits immediately without spike deadlock
                   (>= (resource-ledger-avail-min ledger)
                       (+ (sc2-tech-node-min-cost (lookup-sc2-tech-node exp-sym))
                          urgent-combat-spike-min-headroom))))
      (define exp-node (lookup-sc2-tech-node exp-sym))
      (define exp-cost (sc2-tech-node-min-cost exp-node))
      (define bay-defer-commit?
        (and (> overdue-first-bay-commit-headroom 0)
             (not mined-out-emergency-expand?)
             (not patch-halving-due?)
             (not bank-surge-due?)
             (< (resource-ledger-avail-min ledger)
                (+ exp-cost overdue-first-bay-commit-headroom))))
      (define anchors (macro-step-input-anchors-xy input))
      (define raw-exp-xy
        (and (hash? anchors)
             (cond
               [(= t-bases 1) (hash-ref anchors 'natural #f)]
               [(= t-bases 2) (hash-ref anchors 'third #f)]
               [else #f])))
      (define exp-xy
        (cond
          ;; W52-P0-1A: When an early Reaper/Ling/Stalker poke (<3 sup) contests Terran low ground,
          ;; drop Natural CC safely in-base on high ground instead of stalling to 305s!
          [(and (eq? race 'Terran)
                (= t-bases 1)
                (or (> home-combat-sup-36 0.0)
                    (and (pair? raw-exp-xy)
                         (real? (car raw-exp-xy))
                         (real? (cdr raw-exp-xy))
                         (frame-perception? fp)
                         (fp-grid-ormap-within
                          (frame-perception-enemy-all-grid fp)
                          (exact->inexact (car raw-exp-xy))
                          (exact->inexact (cdr raw-exp-xy))
                          16.0 ; physics: 16.0t early poke on Natural pad redirects Terran CC to main high ground
                          (lambda (e _d2) (not (fp-entry-true-worker? e)))
                          #:include-bldgs? #t))))
           (and (hash? anchors) (hash-ref anchors 'main #f))]
          [(and (pair? raw-exp-xy)
                (real? (car raw-exp-xy))
                (real? (cdr raw-exp-xy))
                (or (and mined-out-emergency-expand? (>= t-bases 2)) ; physics: mined-out recovery selects safest uncontested pad
                    (and (eq? race 'Terran) (= t-bases 2) (eq? posture 'defend-rush)) ; pro-data: build in-base 3rd CC under defend-rush
                    (and (frame-perception? fp)
                         (fp-grid-ormap-within
                          (frame-perception-enemy-all-grid fp)
                          (exact->inexact (car raw-exp-xy))
                          (exact->inexact (cdr raw-exp-xy))
                          16.0 ; physics: 16.0t visibly camped expansion pad clears rigid hint to pick alternate safe pad
                          (lambda (e _d2) (not (fp-entry-true-worker? e)))
                          #:include-bldgs? #t))))
           #f]
          [else raw-exp-xy]))
      (define zerg-idle-evo-lvl1-yield?
        (and unbreached-zerg-3rd-hatch-ok?
             (not graduated-early-pressure?)
             (< (resource-ledger-avail-min ledger) exp-cost) ; physics: < 300M Hatchery yields T0-survival escrow to funded idle Evo +1 Weapons
             (>= (resource-ledger-avail-min ledger) 100) ; sc2-constant: 100M +1 Weapons mineral cost
             (>= (resource-ledger-avail-gas ledger) 100) ; sc2-constant: 100G +1 Weapons gas cost
             (> (count-equivalent-structures rdy 'evolution-chamber) 0)
             (> (ledger-open-slot-count ledger 'evolution-chamber) 0)
             (not (or (memq 'zerg-missile-weapons-1 r-upgs) (memq 'zerg-missile-weapons-1 p-upgs)
                      (memq 'zerg-melee-weapons-1 r-upgs) (memq 'zerg-melee-weapons-1 p-upgs)))))
      (define catchup-mid-escrow?
        (and (or catchup-3rd-urgent?
                 unbreached-terran-3rd-cc-ok?
                 (and unbreached-zerg-3rd-hatch-ok? (not zerg-idle-evo-lvl1-yield?)))
             (or (and unbreached-zerg-3rd-hatch-ok?
                      (or (>= (macro-step-input-minerals input) 50) ; physics: >= 50M pre-topoff holds Zerg 3rd Hatchery escrow ahead of Spore panic
                          (>= (resource-ledger-avail-min ledger) 25))) ; physics: >= 25M post-topoff retains Zerg 3rd Hatchery escrow
                 (>= (macro-step-input-minerals input) (if (eq? race 'Zerg) 100 150)) ; physics: >= 100M (Z) / 150M (P/T) pre-topoff bank holds 3rd TH escrow
                 (>= (resource-ledger-avail-min ledger) (if (eq? race 'Zerg) 75 100))))) ; physics: >= 75M (Z) / 100M (P/T) post-topoff bank retains 3rd TH escrow
      (define exp-tier
        (if (and (or catchup-nat-urgent? catchup-mid-escrow?)
                 (not bay-defer-commit?))
            'T0-survival
            'T1-core))
      (define exp-req
        (ledger-request exp-sym
                        'worker-expand
                        exp-tier
                        'expand
                        exp-cost
                        0
                        0
                        'worker
                        0.0
                        1
                        exp-xy
                        (cond
                          [mined-out-emergency-expand? 'expand-mined-out-recovery]
                          [catchup-nat-urgent?         'expand-catchup-natural]
                          [catchup-3rd-urgent?         'expand-catchup-midgame]
                          [unbreached-terran-3rd-cc-ok? 'expand-terran-3rd-cc]
                          [unbreached-zerg-3rd-hatch-ok? 'expand-zerg-3rd-hatch]
                          [depletion-horizon-expand-due? 'expand-horizon-depletion]
                          [late-expansion-parity-due?  'expand-late-base-parity]
                          [patch-halving-due?          'expand-patch-depletion]
                          [bank-surge-due?             'expand-bank-surge]
                          [sat-expand-due?             'expand-saturation]
                          [else                        'expand-pro-curve])))
      (define (evict-non-t0-reservations!)
        (define kept-rs
          (filter (lambda (rv)
                    (define rreq (ledger-reservation-req rv))
                    (or (eq? (ledger-request-tier rreq) 'T0-survival)
                        (eq? (ledger-request-reason rreq) 'supply-unblock)))
                  (resource-ledger-reservations ledger)))
        (and (< (length kept-rs) (length (resource-ledger-reservations ledger)))
             (let-values ([(_cm _cg rebuilt-rs)
                           (for/fold ([cm 0.0] [cg 0.0] [acc '()]) ([rv (in-list kept-rs)])
                             (define rq (ledger-reservation-req rv))
                             (define ncm (+ cm (exact->inexact (ledger-request-min-cost rq))))
                             (define ncg (+ cg (exact->inexact (ledger-request-gas-cost rq))))
                             (values ncm ncg
                                     (cons (ledger-reservation rq ncm ncg 0.0 (ledger-reservation-locks-slot? rv))
                                           acc)))])
               (set-resource-ledger-reservations! ledger (reverse rebuilt-rs))
               (set-resource-ledger-reservations! ledger (recompute-reservations-etas ledger))
               #t)))
      (define committed-exp
        (and (not bay-defer-commit?)
             (or (ledger-try-commit! ledger exp-req)
                 ;; Release competing non-T0-survival mineral reservations once >= 400M/300M is funded
                 ;; for an unbreached Natural/3rd TH or catchup expansion so TH commits immediately!
                 (and (or catchup-nat-urgent? catchup-3rd-urgent? unbreached-terran-3rd-cc-ok? unbreached-zerg-3rd-hatch-ok? late-expansion-parity-due?)
                      (>= (resource-ledger-avail-min ledger) exp-cost)
                      (> (ledger-open-slot-count ledger 'worker) 0)
                      (not (refusal-active? (resource-ledger-physical-refusals ledger) exp-sym frame))
                      (pair? (resource-ledger-reservations ledger))
                      (evict-non-t0-reservations!)
                      (ledger-try-commit! ledger exp-req)))))
      (unless committed-exp
        ;; W61-P0-1D (#5188723): Give `vc-terran-post-bailout-nat-due?` strict `'T0-survival`
        ;; mineral escrow ahead of `barracks-reactor` / `barracks-techlab` so addons never stall Natural CC.
        (when vc-terran-post-bailout-nat-due?
          (evict-non-t0-reservations!))
        (define avail-m (resource-ledger-avail-min ledger))
        (define missing-sec
          (/ (max 0.0 (- (exact->inexact exp-cost) (exact->inexact avail-m)))
             (max 4.0 (resource-ledger-m-rate-sec ledger)))) ; physics: 4.0 M/s harvest floor
        (when (and (not zerg-idle-evo-lvl1-yield?) ; physics: let funded idle Evo Chamber start +1 Weapons on this tick before 300M 3rd Hatch escrow
                   (not bay-defer-commit?) ; pro-data: never lock 300M/400M 3rd TH reservation ahead of overdue 4:25..4:45 1st Forge/EBay/Evo
                   (not defend-rush-exp-escrow-suppressed?) ; physics: W66-P1-4 suppress CC/Nexus/Hatchery escrow during defend-rush when enemy >= 1.30x home army
                   (or (<= r-bases 1)
                       mined-out-emergency-expand?
                       critical-depletion-horizon-due?
                       (and depletion-horizon-expand-due? (<= missing-sec 18.0)) ; governor-param: <= 18.0s bounded horizon-depletion save window
                       patch-halving-due?
                       (and catchup-mid-escrow? (<= missing-sec 30.0)) ; governor-param: <= 30.0s catchup / unbreached 3rd CC expand save window
                       (and cap-air-turtle-regime? (<= missing-sec 18.0)) ; governor-param: <= 18.0s save window for 5th-7th base vs turtle
                       (and late-expansion-parity-due? (<= missing-sec 18.0)) ; governor-param: <= 18.0s save window for 4th/5th/6th parity expand
                       (<= missing-sec 12.0))) ; governor-param: <= 12.0s bounded midgame expansion save window
          (unless (ledger-reserve! ledger exp-req)
            (when vc-terran-post-bailout-nat-due?
              (ledger-reserve! ledger (struct-copy ledger-request exp-req [controller 'bo]))))))))

  ;; W66-P1-4 (#5190069) + W70-P0-2: Also evict any pre-existing Stage-2 BO 3rd/4th+ expansion reservation
  ;; when active defend-rush faces >= 1.30x enemy army OR when `neural-defer-expand?` inhibits
  ;; greedy expansion on >= 2 bases during an active neural army/tech spike!
  (when (or defend-rush-exp-escrow-suppressed?
            hold-unconfirmed-catchup?
            (and neural-defer-expand?
                 (>= t-bases 2)
                 (or (< g-expand-raw 0.25) outnumbered-ahead-expand-spike?))) ; governor-param: < 0.25 expand inhibition or outnumbered <11% simplex clears >=3rd TH escrow
    (define cur-exp-resvs (resource-ledger-reservations ledger))
    (define kept-non-exp-resvs
      (filter (lambda (rv)
                (define rq (ledger-reservation-req rv))
                (not (or (eq? (ledger-request-action-kind rq) 'expand)
                         (memq (ledger-request-id rq) '(command-center nexus hatchery)))))
              cur-exp-resvs))
    (when (< (length kept-non-exp-resvs) (length cur-exp-resvs))
      (define-values (_cm-dr _cg-dr rebuilt-dr)
        (for/fold ([cm 0.0] [cg 0.0] [acc '()]) ([rv (in-list kept-non-exp-resvs)])
          (define rq (ledger-reservation-req rv))
          (define ncm (+ cm (exact->inexact (ledger-request-min-cost rq))))
          (define ncg (+ cg (exact->inexact (ledger-request-gas-cost rq))))
          (values ncm ncg
                  (cons (ledger-reservation rq ncm ncg 0.0 (ledger-reservation-locks-slot? rv)) acc))))
      (set-resource-ledger-reservations! ledger (reverse rebuilt-dr))
      (set-resource-ledger-reservations! ledger (recompute-reservations-etas ledger))))

  (define pt-unbreached-tempo-ok?
    (and unbreached-tempo-window?
         (memq race '(Terran Protoss))
         (not active-base-perim-rush-threat?)
         (not besieged-army-depleted?)
         (< workers (+ (* SC2-IDEAL-WORKERS-PER-MINERAL-LINE active-mining-bases)
                       (* SC2-IDEAL-WORKERS-PER-GEYSER std-g)
                       (* 2 rich-geysers)
                       4)))) ; physics: 4-worker builder/transfer headroom on unbreached 2..3b mineral+gas lines
  (define neural-pt-worker-pause?
    (and (goal-activations? eff-goals-we)
         (>= workers 38) ; pro-data: >= 38w 2-base saturation backbone met; delegate extra P/T workers to goal-cortex
         (< r-bases 5) ; pro-data: >= 5-base hyper-macro keeps disjoint TownHall worker production continuous up to W*
         (< (macro-step-input-minerals input) 950) ; physics: >= 950M mineral bank keeps disjoint TownHall slots fed
         (not worker-loss-recovery-active?)
         (not (and greedy-macro-parity-active? (>= g-workers-raw 0.25))) ; governor-param: W69 greedy parity active unless workers head < 0.25
         (< g-workers-raw 0.25))) ; governor-param: < 0.25 strong neural worker inhibition pauses extra P/T workers for timing spike
  (define g-workers
    (if neural-pt-worker-pause?
        g-workers-raw
        (max (if worker-loss-recovery-active? 0.65 0.0) ; governor-param: >= 0.65 worker replacement floor after >= 6 lost workers
             (if (or pt-safe-townhall-ramp?
                     pt-unbreached-tempo-ok?
                     greedy-macro-parity-active?
                     (and unbreached-macro-sat? (memq race '(Terran Protoss))))
                 0.55 0.0) ; governor-param: >= 0.55 continuous P/T TownHall worker ramp when unbreached
             g-workers-raw)))
  (define pt-acute-survival-deficit?
    (or (eq? posture 'defend-worker-rush)
        (and besieged-army-depleted?
             (not post10m-def-econ-recovery?)
             (or (>= workers besieged-worker-floor)
                 (< (resource-ledger-avail-min ledger) WE-PT-SURVIVAL-MIN-CUTOFF)))
        (and under-attack?
             (< (resource-ledger-avail-min ledger) WE-PT-SURVIVAL-MIN-CUTOFF)
             (< ally-army-sup s-safe))))
  (define pre-plan
    (worker-expand-plan posture w-star target-bases s-safe ally-army-sup
                        zerg-worker-frac #f imm-home-thr goals))
  (define expand-before-topoff?
    (and want-expand-now?
         (or catchup-nat-urgent?
             one-base-stabilized-nat-due?
             (and (or catchup-3rd-urgent? unbreached-terran-3rd-cc-ok? unbreached-zerg-3rd-hatch-ok? late-expansion-parity-due? depletion-horizon-expand-due?)
                  (>= (resource-ledger-avail-min ledger)
                      (sc2-tech-node-min-cost (lookup-sc2-tech-node exp-sym)))) ; physics: commit funded 3rd/parity/depletion expand before worker top-off nibbles bank
             (and econ-lead-consolidating?
                  (>= (resource-ledger-avail-min ledger)
                      (sc2-tech-node-min-cost (lookup-sc2-tech-node exp-sym)))) ; physics: funded econ-lead expand commits before top-off
             (>= workers (* SC2-IDEAL-WORKERS-PER-MINERAL-LINE (max 1 r-bases)))))) ; physics: >= 16*r_bases full mineral saturation

  ;; W64-P0-3 + W65-P0-2: Prune Stage-2 BO Protoss early (< 6:30, < 24 army sup) 3rd+ non-Gateway
  ;; tech structures, Zerg pre-3rd-Hatchery 4th+ extra tech structures, and unstabilized
  ;; 3-Rax Mass Reaper greed (Terran Starport/Viking/Medivac/Reaper/non-Cyclone FactoryTechLab;
  ;; Protoss greedy Stargate/Nexus) before Stage 3 expansion & workers run.
  (when (or terran-reaper-rush-hold-we?
            protoss-reaper-rush-hold-we?
            (and (eq? race 'Protoss)
                 (< frame PROTOSS-EARLY-TECH-THROTTLE-FRAME)
                 (< ally-army-sup PROTOSS-EARLY-TECH-MIN-ARMY-SUP))
            (and (eq? race 'Zerg)
                 (< t-bases 3) ; pro-data: pre-3rd Hatchery extra Zerg tech cap
                 (not (memq posture '(defend-worker-rush cheese-commit)))))
    (define cal-u-we (owm-calibrated-unit-counts owm))
    (define kn-u-we (if sum (opponent-world-summary-known-unit-counts sum) (hasheq)))
    (define kn-b-we (if sum (opponent-world-summary-known-bldg-counts sum) (hasheq)))
    (define (en-u-we s)
      (max (ht-fl cal-u-we s 0.0)
           (ht-fl kn-u-we s 0.0)
           (if (frame-perception? fp) (exact->inexact (fp-enemy-count fp s)) 0.0)))
    (define (en-b-we s)
      (max (ht-int kn-b-we s 0)
           (if (frame-perception? fp) (fp-enemy-count fp s) 0)))
    (define confirmed-cloak-we?
      (or (and (frame-perception? fp) (pair? (frame-perception-enemy-cloaked-or-burrowed fp)))
          (for/or ([s (in-list '(dark-templar banshee ghost lurker lurker-mp lurker-burrowed
                                 lurker-mp-burrowed widow-mine widow-mine-burrowed))])
            (>= (en-u-we s) 1.0)) ; physics: >= 1 confirmed cloaked/burrowed threat unit
          (for/or ([bs (in-list '(dark-shrine ghost-academy lurker-den lurker-den-mp))])
            (> (en-b-we bs) 0))))
    (define confirmed-air-we?
      (or (for/or ([s (in-list '(mutalisk battlecruiser carrier tempest brood-lord broodlord mothership
                                 void-ray voidray phoenix oracle banshee liberator liberator-ag
                                 viking viking-fighter corruptor))])
            (>= (en-u-we s) 1.0)) ; physics: >= 1 confirmed enemy combat air unit
          (for/or ([bs (in-list '(spire greater-spire fleet-beacon fusion-core stargate starport-techlab))])
            (> (en-b-we bs) 0))))
    (define urgent-spire-we?
      (or (for/or ([s (in-list '(battlecruiser carrier tempest brood-lord broodlord mothership mutalisk void-ray voidray))])
            (>= (en-u-we s) 1.0)) ; physics: >= 1 confirmed capital/mass-air unit unlocks urgent Spire
          (> (+ (en-b-we 'spire) (en-b-we 'greater-spire) (en-b-we 'fleet-beacon) (en-b-we 'fusion-core)) 0)
          (>= (en-b-we 'stargate) 2))) ; pro-data: >= 2 enemy Stargates unlocks urgent Spire
    (define (refund-pruned-we! rq)
      (set-resource-ledger-avail-min! ledger (+ (resource-ledger-avail-min ledger) (ledger-request-min-cost rq)))
      (set-resource-ledger-avail-gas! ledger (+ (resource-ledger-avail-gas ledger) (ledger-request-gas-cost rq)))
      (set-resource-ledger-avail-supply! ledger (+ (resource-ledger-avail-supply ledger) (ledger-request-supply-cost rq)))
      (define pslot-we (ledger-request-producer-slot rq))
      (when (symbol? pslot-we)
        (define slots-we (resource-ledger-open-slots ledger))
        (hash-set! slots-we pslot-we (+ (ht-int slots-we pslot-we 0) (max 1 (ledger-request-count rq))))))
    (define (should-prune-req-we? rq extra-kept)
      (define rid (ledger-request-id rq))
      (define rkind (ledger-request-action-kind rq))
      (or (and terran-reaper-rush-hold-we?
               (or (memq rid '(starport starport-techlab starport-reactor
                               viking-fighter viking medivac banshee liberator raven reaper))
                   (and (eq? rid 'factory-techlab)
                        (not (eq? (ledger-request-reason rq) 'reaper-cyclone-techlab)))))
          (and protoss-reaper-rush-hold-we?
               (or (and (eq? rkind 'expand) (eq? rid 'nexus) (>= t-bases 1))
                   (and (not confirmed-air-we?)
                        (memq rid '(stargate fleet-beacon void-ray phoenix oracle tempest carrier)))))
          (and (memq rkind '(build morph-bldg))
               (cond
                 [(eq? race 'Protoss)
                  (protoss-early-tech-throttled? race frame ally-army-sup tot rid
                                                 #:confirmed-cloak-threat? confirmed-cloak-we?
                                                 #:confirmed-air-threat? confirmed-air-we?
                                                 #:extra-active extra-kept
                                                 #:avail-min (max (macro-step-input-minerals input)
                                                                  (resource-ledger-avail-min ledger)))]
                 [(eq? race 'Zerg)
                  (zerg-pre3rd-tech-throttled? race t-bases posture tot rid
                                               #:urgent-spire? urgent-spire-we?
                                               #:urgent-hydra? confirmed-air-we?
                                               #:urgent-lair? (or confirmed-cloak-we? confirmed-air-we? urgent-spire-we?)
                                               #:extra-active extra-kept)]
                 [else #f]))))
    (define (counts-toward-tech-we? rq)
      (define rid (ledger-request-id rq))
      (and (memq (ledger-request-action-kind rq) '(build morph-bldg))
           (if (eq? race 'Protoss)
               (protoss-non-gw-tech-bldg? rid)
               (zerg-extra-tech-bldg? rid))))
    (define rev-ords-we (reverse (resource-ledger-committed-orders ledger)))
    (define-values (kept-ords-we extra-after-ords)
      (for/fold ([acc '()] [ek 0]) ([rq (in-list rev-ords-we)])
        (cond
          [(should-prune-req-we? rq ek)
           (refund-pruned-we! rq)
           (values acc ek)]
          [else
           (values (cons rq acc)
                   (if (counts-toward-tech-we? rq) (+ ek (max 1 (ledger-request-count rq))) ek))])))
    (when (< (length kept-ords-we) (length rev-ords-we))
      (set-resource-ledger-committed-orders! ledger kept-ords-we))
    (define cur-resvs-we (resource-ledger-reservations ledger))
    (define-values (kept-resvs-rev _ek2)
      (for/fold ([acc '()] [ek extra-after-ords]) ([rv (in-list cur-resvs-we)])
        (define rq (ledger-reservation-req rv))
        (cond
          [(should-prune-req-we? rq ek)
           (values acc ek)]
          [else
           (values (cons rv acc)
                   (if (counts-toward-tech-we? rq) (+ ek (max 1 (ledger-request-count rq))) ek))])))
    (define kept-resvs-we (reverse kept-resvs-rev))
    (when (< (length kept-resvs-we) (length cur-resvs-we))
      (define-values (_cm _cg rebuilt-we)
        (for/fold ([cm 0.0] [cg 0.0] [acc '()]) ([rv (in-list kept-resvs-we)])
          (define rq (ledger-reservation-req rv))
          (define ncm (+ cm (exact->inexact (ledger-request-min-cost rq))))
          (define ncg (+ cg (exact->inexact (ledger-request-gas-cost rq))))
          (values ncm ncg
                  (cons (ledger-reservation rq ncm ncg 0.0 (ledger-reservation-locks-slot? rv)) acc))))
      (set-resource-ledger-reservations! ledger (reverse rebuilt-we))
      (set-resource-ledger-reservations! ledger (recompute-reservations-etas ledger))))

  (when expand-before-topoff?
    (try-commit-or-reserve-expansion!))

  ;; Run disjoint P/T worker training ahead of Stage 4-6 while saturating mineral lines
  ;; (<= 2 bases or < 16*r_bases); once >= 3 full mineral lines (>= 48w) are saturated,
  ;; defer gas-slot worker top-off (`48 -> W*`) to Stage 6 so urgent AA/splash/upgrade
  ;; bays never lose their last 100..150M while TownHalls still train continuously every tick.
  (define pt-early-mineral-priority?
    (or (< workers (* SC2-IDEAL-WORKERS-PER-MINERAL-LINE (min 3 (max 1 r-bases))))
        (and (<= r-bases 2)
             protoss-home-gw-b3-ok?
             (or (>= ally-army-sup (* 0.75 s-safe)) ; governor-param: >= 0.75x safety parity & home GW backbone keeps 2-base top-off early
                 (and pt-unbreached-tempo-ok?
                      (< workers (+ (* SC2-IDEAL-WORKERS-PER-MINERAL-LINE r-bases)
                                    (* SC2-IDEAL-WORKERS-PER-GEYSER std-g)
                                    (* 2 rich-geysers)))))))) ; physics: unbreached 2-base mineral+gas saturation (38..44w) stays early-priority
  (define pt-ran-early?
    (if (and (memq race '(Terran Protoss))
             pt-early-mineral-priority?
             (>= g-workers WE-GOAL-WORKER-FLOOR)
             (not pt-acute-survival-deficit?))
        (begin
          (run-worker-training! ledger input pre-plan #:tier 'T1-core #:preserve-bare-for-oc? #t)
          #t)
        #f))

  (unless expand-before-topoff?
    (try-commit-or-reserve-expansion!))

  ;; 6. Terran Bare Command Center Morphs (`orbital-command` on 1..3, `planetary-fortress` on 4+)
  ;; Pause greedy 150M Orbital morphs during active rush defense unless bank >= 350M (`econ-20..22`),
  ;; and avoid stealing minerals from an unplaced post-pressure Natural CC save!
  (when (and (eq? race 'Terran)
             ;; Committed morphs already consume a slot. Savings leave it
             ;; open, but the same CC cannot morph twice.
             (> (ledger-open-slot-count ledger 'townhall-bare)
                (for/sum ([rv (in-list (resource-ledger-reservations ledger))]
                          #:when (eq? (ledger-request-producer-slot (ledger-reservation-req rv))
                                      'townhall-bare))
                  (ledger-request-count (ledger-reservation-req rv))))
             (not (and catchup-nat-urgent? (reservation-has-expand? ledger)))
             (or (not (memq posture '(defend-worker-rush defend-rush)))
                 (>= (resource-ledger-avail-min ledger) 350) ; physics: >= 350M covers defenders + Bunker + OC
                 (and (eq? posture 'defend-rush)
                      (>= (resource-ledger-avail-min ledger) 150) ; physics: 150M exact Orbital/PF morph cost
                      (>= ally-army-sup 16.0)))) ; pro-data: >= 16 standing army supply unlocks midgame CC #2-#4 morph
    (define anch-cc (macro-step-input-anchors-xy input))
    (define main-p-cc
      (or (and (hash? anch-cc)
               (let ([mp (or (hash-ref anch-cc 'main #f) (hash-ref anch-cc 'base #f))])
                 (and (pair? mp) (real? (car mp)) (real? (cdr mp))
                      (cons (exact->inexact (car mp)) (exact->inexact (cdr mp))))))
          (and (frame-perception? fp)
               (for/first ([th (in-list (frame-perception-ally-ths fp))]
                           #:when (and (hash? th)
                                       (memq (or (hash-ref th 'type #f) (hash-ref th 'unit-type #f))
                                             '(orbital-command planetary-fortress))
                                       (real? (hash-ref th 'x #f)) (real? (hash-ref th 'y #f))))
                 (cons (exact->inexact (hash-ref th 'x)) (exact->inexact (hash-ref th 'y)))))))
    (define main-already-morphed?
      (and main-p-cc
           (frame-perception? fp)
           (for/or ([th (in-list (frame-perception-ally-ths fp))])
             (and (hash? th)
                  (memq (or (hash-ref th 'type #f) (hash-ref th 'unit-type #f))
                        '(orbital-command planetary-fortress))
                  (real? (hash-ref th 'x #f)) (real? (hash-ref th 'y #f))
                  (<= (+ (sqr (- (exact->inexact (hash-ref th 'x)) (car main-p-cc)))
                         (sqr (- (exact->inexact (hash-ref th 'y)) (cdr main-p-cc))))
                      256.0))))) ; physics: <= 16.0t^2 main-base TownHall footprint
    (define bare-ccs
      (if (frame-perception? fp)
          (filter-map
           (lambda (th)
             (and (hash? th)
                  (eq? (or (hash-ref th 'type #f) (hash-ref th 'unit-type #f)) 'command-center)
                  (not (eq? (hash-ref th 'flying? #f) #t))
                  (>= (exact->inexact (hash-ref th 'build-progress 1.0)) SC2-BUILD-COMPLETE-PROGRESS)
                  (real? (hash-ref th 'x #f)) (real? (hash-ref th 'y #f))
                  (cons (exact->inexact (hash-ref th 'x)) (exact->inexact (hash-ref th 'y)))))
           (frame-perception-ally-ths fp))
          '()))
    (define non-main-safe-bare-ccs
      (if (and main-p-cc main-already-morphed?)
          (filter (lambda (p)
                    (> (+ (sqr (- (car p) (car main-p-cc)))
                          (sqr (- (cdr p) (cdr main-p-cc))))
                       256.0)) ; physics: > 16.0t^2 excludes in-main-safe macro Command Centers from PF morph
                  bare-ccs)
          bare-ccs))
    (define outer-bare-cc-gt42t?
      (and main-p-cc
           (for/or ([p (in-list non-main-safe-bare-ccs)])
             (> (+ (sqr (- (car p) (car main-p-cc)))
                   (sqr (- (cdr p) (cdr main-p-cc))))
                1764.0)))) ; physics: > 42.0t^2 (1764.0) exposed outer Command Center requires Planetary Fortress
    (define pf-eligible-now?
      (and (> (count-equivalent-structures rdy 'engineering-bay) 0)
           (or (null? bare-ccs) (pair? non-main-safe-bare-ccs))
           (or (>= r-bases (add1 WE-ORBITAL-MAX-BASES))
               outer-bare-cc-gt42t?)))
    (define morph-sym
      (if pf-eligible-now?
          'planetary-fortress
          (and (> (count-equivalent-structures rdy 'barracks) 0)
               'orbital-command)))
    (when morph-sym
      (define mnode (lookup-sc2-tech-node morph-sym))
      (define pf-hint-xy
        (and (eq? morph-sym 'planetary-fortress)
             (cond
               [(and (pair? non-main-safe-bare-ccs) main-p-cc)
                (car (sort non-main-safe-bare-ccs >
                           #:key (lambda (p)
                                   (+ (sqr (- (car p) (car main-p-cc)))
                                      (sqr (- (cdr p) (cdr main-p-cc)))))))]
               [(pair? non-main-safe-bare-ccs) (last non-main-safe-bare-ccs)]
               [(hash? anch-cc)
                (or (hash-ref anch-cc 'fourth #f) (hash-ref anch-cc 'third #f))]
               [else #f])))
      (define mreq
        (ledger-request morph-sym
                        'worker-expand
                        'T1-core
                        'morph-bldg
                        (sc2-tech-node-min-cost mnode)
                        (sc2-tech-node-gas-cost mnode)
                        0
                        'townhall-bare
                        (tech-node-slot-duration-sec mnode)
                        1
                        pf-hint-xy
                        'morph-bare-townhall))
      (unless (ledger-try-commit! ledger mreq)
        (ledger-reserve! ledger mreq))))

  ;; 7. Post-Handoff & Catch-Up Demand-Driven Vespene Geysers (Scaled Against Active Non-Depleted Geysers!)
  (define gas-pull-active?
    (and (bo-front-result? bo-front)
         (> (bo-front-result-active-gas-pull-count bo-front) 0)))
  (define prev-flow (macro-engine-state-last-flow-report st))
  (define max-rdy-gas-rate-min (* 54.0 3.0 (exact->inexact r-geysers))) ; physics: 162 G/min per active saturated geyser
  (define min-surplus-gas-starved-we?
    (and (> (macro-step-input-minerals input) 900) ; governor-param: > 900M mineral float unlocks missing geysers
         (< (macro-step-input-gas input) 200)))     ; governor-param: < 200G gas scarcity under > 900M surplus
  (define flow-wants-geyser?
    (or min-surplus-gas-starved-we?
        (and (>= r-bases 2) (= active-t-geysers 0) (< (macro-step-input-gas input) 300)) ; physics: 0 active geysers on >=2b needs replacement
        (and post-pressure-catchup?
             (< active-t-geysers (if (>= t-bases 2) 2 1))
             (< (macro-step-input-gas input) 200)) ; physics: < 200G post-pressure catch-up restores 1-2 active geysers
        (and (flow-stoichiometry-report? prev-flow)
             (> (flow-stoichiometry-report-gas-demand-rate prev-flow)
                (* 1.12 (max 50.0 max-rdy-gas-rate-min))))))
  (define pro-geysers0 (pro-target-geysers-at race enemy-race frame workers t-bases))
  (define grounded-th-vent-bases
    (max 1
         active-mining-bases
         (if (and (pair? dedup-ready-th-pts) (>= raw-grounded-th-cnt r-bases))
             (length dedup-ready-th-pts)
             r-bases)))
  (define-values (besieged-cooldown-vents safe-geyser-th-xy)
    (compute-besieged-geyser-cooldown-vents st input fp dedup-ready-th-pts))
  (define max-vents-on-active-bases
    (max 0 (- (* SC2-GEYSERS-PER-BASE grounded-th-vent-bases) besieged-cooldown-vents)))
  (define same-step-geysers
    (+ (for/sum ([req (in-list (ledger-committed-requests ledger))]
                 #:when (eq? (ledger-request-id req) geyser-sym))
         (ledger-request-count req))
       (for/sum ([res (in-list (resource-ledger-reservations ledger))]
                 #:when (eq? (ledger-request-id (ledger-reservation-req res)) geyser-sym))
         (ledger-request-count (ledger-reservation-req res)))))
  (define post10m-gas-recovery-we?
    (and post10m-def-econ-recovery?
         (>= r-bases 2)
         (>= workers SC2-IDEAL-WORKERS-PER-MINERAL-LINE) ; physics: >= 16 workers sustains replacement geyser recovery
         (< (macro-step-input-gas input) 250))) ; physics: < 250G low gas under unbreached post-10m choke hold
  (define pro-geysers
    (cond
      [min-surplus-gas-starved-we?
       (max pro-geysers0 max-vents-on-active-bases)]
      [(and cap-air-turtle-regime? (>= r-bases 4) (< (macro-step-input-gas input) 450)) ; physics: < 450G funds heavy Starport/FleetBeacon/Spire fleet
       (max pro-geysers0 8)]
      [(and cap-air-turtle-regime? (>= r-bases 3) (< (macro-step-input-gas input) 450)) ; physics: < 450G funds 3-base 6-gas anti-capital tech
       (max pro-geysers0 6)]
      [post10m-gas-recovery-we?
       (max pro-geysers0 (min max-vents-on-active-bases (if (>= workers 28) 4 2)))] ; pro-data: 2..4 active geysers matching post-10m recovery bases
      [(and (eq? race 'Terran) (>= r-bases 2) (>= t-bases 3) (>= workers 34)) ; pro-data: >= 34 SCVs with 3rd Terran CC unlocks 3rd-4th Refineries
       (max pro-geysers0 4)]
      [post-pressure-catchup?
       (max pro-geysers0 (if (and (>= t-bases 2) (>= workers 18)) 2 1))] ; pro-data: >= 18w on 2 started bases recovers 2nd geyser
      [else pro-geysers0]))
  (define min-starved-surplus-gas?
    (and (< (macro-step-input-minerals input) WE-GEYSER-MIN-STARVED-CUTOFF)
         (>= (macro-step-input-gas input) WE-GEYSER-SURPLUS-GAS-CUTOFF)))
  (define max-geysers-by-workers0
    (cond
      [(>= workers 66) 8] ; pro-data: >= 66 workers unlocks 7th-8th late-game geysers
      [(and (>= workers 52) (>= r-bases 4) cap-air-turtle-regime?) 8] ; pro-data: >= 52w on 4+ bases funds 8-gas anti-capital fleet
      [(and (>= workers 50) (>= r-bases 4) (< (macro-step-input-gas input) 200)) ; pro-data: >= 50w on 4+ bases with <200G replaces depleted vents
       8]
      [(>= workers 50) 6] ; pro-data: >= 50 workers unlocks 5th-6th geysers (preserving 32+ mineral workers)
      [(and (>= workers 45) (>= r-bases 3) cap-air-turtle-regime?) 6] ; pro-data: >= 45w on 3+ bases funds 6-gas anti-capital fleet
      [(or (>= workers 37) ; pro-data: >= 37 workers unlocks 3rd-4th geysers
           (and post10m-gas-recovery-we? (>= workers 28)) ; pro-data: >= 28w post-10m recovery restores 3rd-4th geysers
           (and (eq? race 'Terran) (>= r-bases 2) (>= t-bases 3) (>= workers 34))) ; pro-data: >= 34 SCVs with 3rd Terran CC unlocks 3rd-4th Refineries
       4]
      [(or (>= workers 20) post10m-gas-recovery-we?) 2] ; pro-data: >= 20w (or >= 16w post-10m recovery) unlocks 2nd geyser
      [(and post-pressure-catchup? (>= workers 18) (>= t-bases 2)) 2] ; pro-data: >= 18w with Natural started unlocks 2nd geyser
      [else            1]))
  (define max-geysers-by-workers
    (min max-vents-on-active-bases
         (if min-surplus-gas-starved-we?
             (max max-geysers-by-workers0
                  (quotient (max 0 (- workers 10)) SC2-IDEAL-WORKERS-PER-GEYSER)) ; physics: preserve >=10 mineral workers
             max-geysers-by-workers0)))
  (define-values (free-geyser-vents-on-ready-bases? free-vent-th-xy)
    (let* ([ally-gs (and (frame-perception? fp) (frame-perception-ally-gas-bldgs fp))]
           [has-spatial-gs?
            (and (pair? dedup-ready-th-pts) (list? ally-gs)
                 (or (null? ally-gs)
                     (ormap (lambda (g) (and (hash? g) (real? (hash-ref g 'x #f)) (real? (hash-ref g 'y #f))))
                            ally-gs)))]
           [anch-g (macro-step-input-anchors-xy input)]
           [neutral-gs (and (hash? anch-g)
                            (or (hash-ref anch-g 'neutral-geysers #f)
                                (hash-ref anch-g 'geysers #f)))])
      (cond
        [(and has-spatial-gs? (list? neutral-gs) (pair? neutral-gs))
         (define free-pt
           (for/or ([pt (in-list dedup-ready-th-pts)])
             (define tx (car pt)) (define ty (cdr pt))
             (and (for/or ([ng (in-list neutral-gs)] #:when (hash? ng))
                    (define gx (hash-ref ng 'x #f)) (define gy (hash-ref ng 'y #f))
                    (define vesp (exact->inexact (or (hash-ref ng 'vespene-contents #f) (hash-ref ng 'vespene 1500))))
                    (and (real? gx) (real? gy) (> vesp 0.5) ; physics: > 0.5G non-depleted neutral geyser
                         (<= (+ (sqr (- (exact->inexact gx) tx)) (sqr (- (exact->inexact gy) ty))) 156.25) ; physics: 12.5t^2 base geyser radius
                         (not (for/or ([ag (in-list ally-gs)] #:when (and (hash? ag) (real? (hash-ref ag 'x #f)) (real? (hash-ref ag 'y #f))))
                                (<= (+ (sqr (- (exact->inexact (hash-ref ag 'x)) (exact->inexact gx)))
                                       (sqr (- (exact->inexact (hash-ref ag 'y)) (exact->inexact gy))))
                                    6.25))))) ; physics: 2.5t^2 geyser occupancy match
                  pt)))
         (values (and free-pt (< same-step-geysers max-vents-on-active-bases)) free-pt)]
        [has-spatial-gs?
         (define-values (occ-on-rdy open-pt)
           (for/fold ([occ 0] [pt-out #f]) ([pt (in-list dedup-ready-th-pts)])
             (define tx (car pt)) (define ty (cdr pt))
             (define near-cnt
               (min SC2-GEYSERS-PER-BASE
                    (count (lambda (g)
                             (and (hash? g) (real? (hash-ref g 'x #f)) (real? (hash-ref g 'y #f))
                                  (<= (+ (sqr (- (exact->inexact (hash-ref g 'x)) tx))
                                         (sqr (- (exact->inexact (hash-ref g 'y)) ty)))
                                      156.25))) ; physics: 12.5t^2 base geyser radius (excludes depleted vents at dead bases)
                           ally-gs)))
             (values (+ occ near-cnt) (if (and (not pt-out) (< near-cnt SC2-GEYSERS-PER-BASE)) pt pt-out))))
         (values (< (+ occ-on-rdy same-step-geysers) max-vents-on-active-bases) open-pt)]
        [else
         (values (< (+ occ-geyser-vents same-step-geysers) max-vents-on-active-bases) #f)])))
  (define eff-active-t-geysers (+ active-t-geysers same-step-geysers))
  (define eff-pend-geysers (+ pend-geysers same-step-geysers))
  (define gnode-we (lookup-sc2-tech-node geyser-sym))
  (define geyser-min-cost-we (if gnode-we (sc2-tech-node-min-cost gnode-we) 75)) ; sc2-constant: 25M Zerg / 75M P&T geyser cost
  (define emergency-zero-gas-we?
    (and (= eff-active-t-geysers 0)
         (>= workers 15) ; pro-data: >= 15 workers can spare 1 geyser without collapsing mineral defense
         (< (macro-step-input-gas input) 150))) ; physics: < 150G depleted gas reserve requires T1-core recovery
  (define low-gas-2nd-geyser-we?
    (and (= eff-active-t-geysers 1)
         (>= r-bases 2)
         (or (and (>= workers 24) ; pro-data: >= 24 workers on >= 2 bases sustains 2nd geyser recovery under defend-rush
                  (< (macro-step-input-gas input) 150)) ; physics: < 150G reserve lowers defend-rush gate from 350M to geyser_min_cost+75
             post10m-gas-recovery-we?)))
  (define posture-allows-geyser?
    (and (not (eq? posture 'defend-worker-rush))
         (or (not (eq? posture 'defend-rush))
             emergency-zero-gas-we? ; physics: cost-exact T1-core emergency 0-gas recovery (reserves if avail-min < geyser_min_cost)
             (and (= eff-active-t-geysers 0)
                  (>= workers 15)
                  (>= (resource-ledger-avail-min ledger) 150)) ; physics: >= 150M emergency 0-gas recovery when gas >= 150G
             (and (or low-gas-2nd-geyser-we? post10m-gas-recovery-we?)
                  (>= (resource-ledger-avail-min ledger) (+ geyser-min-cost-we 75))) ; physics: geyser_min_cost + 75M defend-rush gate
             (and (>= r-bases 2) ; pro-data: >= 2 bases midgame rush-hold replaces depleted/missing geysers
                  (>= (resource-ledger-avail-min ledger)
                      (if (= eff-active-t-geysers 0) 150 350)))))) ; physics: 150M emergency 0-gas replacement; 350M preserves Tank+Medivac liquidity

  ;; Promote a Stage-2 BO 3rd geyser reservation (`assimilator`/`refinery`/`extractor`) stuck behind
  ;; a 250-300M combat reservation once the 3rd TownHall has already started (`<= 4:05 / 5488f`)
  ;; so 3-geyser 4:00 stoichiometry completes on curve (`PvZ @240s`).
  (when (and (<= frame 5488) ; pro-data: <= 4:05 (5488f) on-curve 3rd Vespene geyser window once 3rd TH starts
             (>= t-bases 3)
             (< active-t-geysers 3)
             (not gas-pull-active?)
             posture-allows-geyser?
             (< occ-geyser-vents max-vents-on-active-bases)
             (>= (resource-ledger-avail-min ledger) geyser-min-cost-we)
             (= (for/sum ([req (in-list (ledger-committed-requests ledger))]
                          #:when (eq? (ledger-request-id req) geyser-sym))
                  (ledger-request-count req))
                0)
             (for/or ([res (in-list (resource-ledger-reservations ledger))])
               (eq? (ledger-request-id (ledger-reservation-req res)) geyser-sym)))
    (define orig-resvs-bo3 (resource-ledger-reservations ledger))
    (define kept-no-dup-g
      (let loop-g ([rs orig-resvs-bo3] [dropped? #f] [acc '()])
        (cond
          [(null? rs) (reverse acc)]
          [(and (not dropped?)
                (eq? (ledger-request-id (ledger-reservation-req (car rs))) geyser-sym))
           (loop-g (cdr rs) #t acc)]
          [else
           (loop-g (cdr rs) dropped? (cons (car rs) acc))])))
    (define-values (_cmg _cgg rebuilt-g)
      (for/fold ([cm 0.0] [cg 0.0] [acc '()]) ([rv (in-list kept-no-dup-g)])
        (define rq (ledger-reservation-req rv))
        (define ncm (+ cm (exact->inexact (ledger-request-min-cost rq))))
        (define ncg (+ cg (exact->inexact (ledger-request-gas-cost rq))))
        (values ncm ncg (cons (ledger-reservation rq ncm ncg 0.0 (ledger-reservation-locks-slot? rv)) acc))))
    (set-resource-ledger-reservations! ledger (reverse rebuilt-g))
    (set-resource-ledger-reservations! ledger (recompute-reservations-etas ledger))
    (define gnode-bo3 (or gnode-we (lookup-sc2-tech-node geyser-sym)))
    (define greq-bo3
      (ledger-request geyser-sym 'worker-expand 'T0-survival 'build
                      (sc2-tech-node-min-cost gnode-bo3) 0 0 'worker 0.0 1
                      (or safe-geyser-th-xy free-vent-th-xy) 'geyser-stoichiometry))
    (unless (ledger-try-commit! ledger greq-bo3)
      (set-resource-ledger-reservations! ledger orig-resvs-bo3)
      (set-resource-ledger-reservations! ledger (recompute-reservations-etas ledger))))

  (when (and (or handoff-active?
                 (and post-pressure-catchup?
                      (or (not cheese-followup?) root-tech-ready-for-expand?)))
             (not gas-pull-active?)
             (not min-starved-surplus-gas?)
             (or (and emergency-zero-gas-we? (>= frame 5376)) ; pro-data: >= 4:00 0-gas blackout overrides expand reservation
                 (not (and catchup-nat-urgent? (reservation-has-expand? ledger))))
             posture-allows-geyser?
             free-geyser-vents-on-ready-bases?
             (< eff-active-t-geysers max-geysers-by-workers)
             (< eff-pend-geysers 2)
             (or (< eff-active-t-geysers pro-geysers)
                 emergency-zero-gas-we?
                 post10m-gas-recovery-we?
                 (and flow-wants-geyser? (< (macro-step-input-gas input) 300)))) ; physics: avoid extra geysers when floating >= 300G
    (define gnode (or gnode-we (lookup-sc2-tech-node geyser-sym)))
    (define on-curve-early-3rd-geyser?
      (and (<= frame 5488) ; pro-data: <= 4:05 (5488f) on-curve 3rd Vespene geyser window once 3rd TH starts
           (>= t-bases 3)
           (< eff-active-t-geysers 3)
           (< eff-active-t-geysers pro-geysers)))
    (define g-tier
      (cond
        [on-curve-early-3rd-geyser? 'T0-survival]
        [(or (= active-t-geysers 0) emergency-zero-gas-we? (and post10m-gas-recovery-we? (< eff-active-t-geysers 2))) 'T1-core]
        [else 'T2-macro]))
    (define greq
      (ledger-request geyser-sym
                      'worker-expand
                      g-tier
                      'build
                      (sc2-tech-node-min-cost gnode)
                      0
                      0
                      'worker
                      0.0
                      1
                      (or safe-geyser-th-xy free-vent-th-xy)
                      'geyser-stoichiometry))
    (unless (ledger-try-commit! ledger greq)
      (when emergency-zero-gas-we?
        (ledger-reserve! ledger greq))))

  ;; 8. W65-P0-2: Protoss Main mineral-line Shield Battery vs >= 3 early Reapers (< 5:00)
  ;;    + Stage-3 urgent per-base anti-drop / anti-Banshee mineral-line static defense!
  (when (and (eq? race 'Protoss)
             (<= frame EARLY-REAPER-RUSH-MAX-FRAME)
             (>= e-reaper-we PROTOSS-REAPER-BATTERY-MIN-REAPERS)
             (> (count-equivalent-structures rdy 'cybernetics-core) 0))
    (define main-xy-pwe (and (hash? anchors-ht) (hash-ref anchors-ht 'main #f)))
    (define has-main-batt-we?
      (or (for/or ([cr (in-list (ledger-committed-requests ledger))])
            (eq? (ledger-request-id cr) 'shield-battery))
          (for/or ([rv (in-list (resource-ledger-reservations ledger))])
            (eq? (ledger-request-id (ledger-reservation-req rv)) 'shield-battery))
          (if (and (frame-perception? fp)
                   (pair? main-xy-pwe) (real? (car main-xy-pwe)) (real? (cdr main-xy-pwe)))
              (fp-grid-ormap-within
               (frame-perception-ally-all-grid fp)
               (exact->inexact (car main-xy-pwe))
               (exact->inexact (cdr main-xy-pwe))
               16.0 ; physics: 16.0t Main mineral-line Shield Battery radius
               (lambda (e _d2) (eq? (fp-entry-sym e) 'shield-battery))
               #:include-bldgs? #t)
              (> (count-equivalent-structures tot 'shield-battery) 0))))
    (unless has-main-batt-we?
      (define sbnode-we (lookup-sc2-tech-node 'shield-battery))
      (when sbnode-we
        (define sbreq-we
          (ledger-request 'shield-battery 'worker-expand 'T0-survival 'build
                          (sc2-tech-node-min-cost sbnode-we) 0 0 'worker 0.0 1
                          main-xy-pwe 'reaper-rush-main-battery))
        (unless (ledger-try-commit! ledger sbreq-we)
          (ledger-reserve! ledger (struct-copy ledger-request sbreq-we [tier 'T1-core]))))))
  (schedule-per-base-anti-harass-static-def!
   ledger input fp owm sum rdy dedup-tot (macro-step-input-unit-counts input)
   (macro-step-input-researched-upgrades input)
   race r-bases t-bases workers posture frame
   #:urgent-only? #t
   #:reaper-rush-hold? (or terran-reaper-rush-hold-we? protoss-reaper-rush-hold-we?)
   #:home-drop-pressure? (or under-attack? (>= own-workers-lost 4)) ; physics: >= 4 lost workers or active home threat signals drop pressure
   #:controller 'worker-expand)

  (define final-plan
    (worker-expand-plan
     posture
     w-star
     target-bases
     s-safe
     ally-army-sup
     zerg-worker-frac
     pt-ran-early?
     imm-home-thr
     goals))
  (hash-set! *we-plan-meta-table*
             final-plan
             (vector confirm-scout-due? confirm-scout-priority early-survival-deficit?
                     hold-unconfirmed-catchup?))
  final-plan)

;; Commits batched worker training up to `worker-target` subject to safety, Larva quota, & ledger slack.
(define (run-worker-training! ledger input plan
                              #:max-larva-quota [max-larva-quota #f]
                              #:tier [tier 'T2-macro]
                              #:preserve-bare-for-oc? [preserve-bare-for-oc? #f])
  (define race (macro-step-input-race input))
  (define rdy (macro-step-input-ready-bldg-counts input))
  (define posture (worker-expand-plan-posture plan))
  (define w-star (worker-expand-plan-worker-target plan))
  (define s-safe (worker-expand-plan-army-safety-floor plan))
  (define ally-sup (worker-expand-plan-ally-army-supply plan))
  (define fp (macro-step-input-perception input))
  (define w-sym (race-worker-sym race))
  (define workers (effective-worker-count-with-th-orders input))
  (define committed-this-step (ledger-committed-unit-count ledger w-sym))
  (define deficit (- w-star (+ workers committed-this-step)))

  (define-values (_hv34 _hv18 _hs34 home-under-attack?)
    (fp-inner-home-threat-values fp (macro-step-input-anchors-xy input)))
  ;; P/T disjoint-TownHall pause during acute in-base survival deficit (< 100M & ally-sup < s-safe)
  ;; OR post-38w neural timing-spike worker inhibition (`goal-activations-workers < 0.25`)
  (define plan-goals (worker-expand-plan-goals plan))
  (define pt-neural-pause?
    (and (not (eq? race 'Zerg))
         (>= workers 38) ; pro-data: >= 38w 2-base saturation backbone met
         (< (count-equivalent-structures rdy 'command-center) 5) ; pro-data: >= 5-base hyper-macro keeps disjoint TownHalls active
         (< (macro-step-input-minerals input) 950) ; physics: >= 950M mineral bank keeps disjoint TownHalls active
         (not (eq? posture 'defend-rush))
         (goal-activations? plan-goals)
         (< (goal-activations-workers plan-goals) 0.25))) ; governor-param: < 0.25 neural worker inhibition yields minerals to timing push
  (define pt-acute-pause?
    (and (not (eq? race 'Zerg))
         (or (eq? posture 'defend-worker-rush)
             pt-neural-pause?
             (and home-under-attack?
                  (< (resource-ledger-avail-min ledger) WE-PT-SURVIVAL-MIN-CUTOFF)
                  (< ally-sup s-safe)))))

  (define zerg-topoff-larva-resv-blocked?
    (and (eq? race 'Zerg)
         (not max-larva-quota)
         (for/or ([rv (in-list (resource-ledger-reservations ledger))])
           (define rq (ledger-reservation-req rv))
           (and (eq? (ledger-request-producer-slot rq) 'larva)
                (> (ledger-request-supply-cost rq) (resource-ledger-avail-supply ledger))))))
  (define total-workers-inc-eggs
    (+ (max workers (count-equivalent-units (macro-step-input-unit-counts input) w-sym))
       committed-this-step))
  (define ally-sup-inc-eggs
    (max ally-sup
         (for/fold ([s 0.0]) ([(u c) (in-hash (macro-step-input-unit-counts input))]
                              #:when (and (symbol? u) (real? c) (> c 0)
                                          (not (memq u '(drone scv probe mule overlord overseer overseer-siege-mode larva egg)))))
           (define nd (lookup-sc2-tech-node u))
           (+ s (* (exact->inexact c) (if nd (exact->inexact (sc2-tech-node-supply-cost nd)) 0.0))))))
  (define zerg-pre6m-gas-flush-hold?
    (and (eq? race 'Zerg)
         (> (ledger-open-slot-count ledger 'larva) 0)
         (or (and (<= (macro-step-input-frame input) 7560) ; pro-data: <= 5:37.5 (7560f) 24.1s Hydra/Roach hatch lead-time before 12.1s Drone sprint
                  (>= total-workers-inc-eggs
                      (if (eq? (macro-step-input-enemy-race input) 'Zerg) 41 44)) ; pro-data: >= 41w ZvZ / >= 44w ZvP-ZvT (hatched + morphing eggs)
                  (< ally-sup-inc-eggs
                     (if (eq? (macro-step-input-enemy-race input) 'Zerg) 19.5 23.5)) ; pro-data: queue 19.5 ZvZ / 23.5 ZvP-ZvT army supply (inc eggs) before 6m sprint
                  (>= (resource-ledger-avail-gas ledger) 200) ; physics: >= 200G banked Vespene funds immediate Roach/Hydra wave
                  (< (resource-ledger-avail-min ledger) 450)) ; physics: < 450M routes Larvae + minerals to Roaches/Hydras
             (and (<= (macro-step-input-frame input) 8100) ; pro-data: <= 6:01 (8100f) 6m army & 4th-Hatchery benchmark window
                  (>= total-workers-inc-eggs
                      (if (eq? (macro-step-input-enemy-race input) 'Zerg) 43 51)) ; pro-data: >= 43w ZvZ / >= 51w ZvP-ZvT (42-43 / 49-50 hatched net of morphs)
                  (>= (resource-ledger-avail-gas ledger) 200) ; physics: >= 200G unspent Vespene waiting on Larvae & minerals for Roaches/Hydras
                  (< (resource-ledger-avail-min ledger) 450)) ; physics: < 450M preserves 300M 4th Hatchery + 100-150M Roach/Hydralisk morphs
             (and (<= (macro-step-input-frame input) 10800) ; pro-data: <= 8:02 (10800f) 8m army & 5th-Hatchery benchmark window
                  (>= (+ workers committed-this-step)
                      (if (eq? (macro-step-input-enemy-race input) 'Zerg) 56 65)) ; pro-data: >= 56w hatched ZvZ / >= 65w hatched ZvP-ZvT
                  (>= (resource-ledger-avail-gas ledger) 240) ; physics: >= 240G unspent Vespene waiting on Larvae & minerals for Hydras/Roaches
                  (< (resource-ledger-avail-min ledger) 450))))) ; physics: < 450M preserves 300M 5th Hatchery + combat unit morphs
  (define zerg-topoff-gas-nibble-pause?
    (and (eq? race 'Zerg)
         (or zerg-pre6m-gas-flush-hold?
             (and (not max-larva-quota) ; physics: post-Step-6 leftover Larva top-off pass
                  (or zerg-topoff-larva-resv-blocked?
                      (and (>= workers (if (eq? (macro-step-input-enemy-race input) 'Zerg) 42 50)) ; pro-data: 42w ZvZ / 50w ZvP-ZvT 6m hatched Drone baseline reached
                           (>= (resource-ledger-avail-gas ledger) 200) ; physics: >= 200G unspent Vespene waiting on minerals for gas army
                           (< (resource-ledger-avail-min ledger) 220))))))) ; physics: < 220M post-6m prevents 50M Zeno Drone nibbles
  (cond
    [(or (<= deficit 0)
         (eq? posture 'defend-worker-rush)
         pt-acute-pause?
         zerg-topoff-gas-nibble-pause?
         (and max-larva-quota (<= max-larva-quota 0)))
     0]
    [else
     (define w-node (lookup-sc2-tech-node w-sym))
     (define slot (resolve-producer-slot-for-node ledger w-sym))
     (define open-cnt0 (ledger-open-slot-count ledger slot))
     (define open-bare (ledger-open-slot-count ledger 'townhall-bare))
     (define r-bases (count-equivalent-structures rdy 'command-center))
     (define w-min-cost (max 1 (sc2-tech-node-min-cost w-node)))
     (define bare-morph-posture-ok?
       (or (not (memq posture '(defend-worker-rush defend-rush)))
           (>= (resource-ledger-avail-min ledger) 350) ; physics: >= 350M covers defenders + Bunker + OC
           (and (eq? posture 'defend-rush)
                (>= ally-sup 16.0)))) ; pro-data: >= 16 standing army supply unlocks midgame CC #2-#4 morph
     (define outer-bare-cc-w?
       (and (eq? race 'Terran)
            (> open-bare 0)
            (frame-perception? fp)
            (let* ([anch-w (macro-step-input-anchors-xy input)]
                   [main-pw
                    (or (and (hash? anch-w)
                             (let ([mp (or (hash-ref anch-w 'main #f) (hash-ref anch-w 'base #f))])
                               (and (pair? mp) (real? (car mp)) (real? (cdr mp))
                                    (cons (exact->inexact (car mp)) (exact->inexact (cdr mp))))))
                        (for/first ([th (in-list (frame-perception-ally-ths fp))]
                                    #:when (and (hash? th)
                                                (memq (or (hash-ref th 'type #f) (hash-ref th 'unit-type #f))
                                                      '(orbital-command planetary-fortress))
                                                (real? (hash-ref th 'x #f)) (real? (hash-ref th 'y #f))))
                          (cons (exact->inexact (hash-ref th 'x)) (exact->inexact (hash-ref th 'y)))))])
              (and main-pw
                   (for/or ([th (in-list (frame-perception-ally-ths fp))])
                     (and (hash? th)
                          (eq? (or (hash-ref th 'type #f) (hash-ref th 'unit-type #f)) 'command-center)
                          (not (eq? (hash-ref th 'flying? #f) #t))
                          (>= (exact->inexact (hash-ref th 'build-progress 1.0)) SC2-BUILD-COMPLETE-PROGRESS)
                          (real? (hash-ref th 'x #f)) (real? (hash-ref th 'y #f))
                          (> (+ (sqr (- (exact->inexact (hash-ref th 'x)) (car main-pw)))
                                (sqr (- (exact->inexact (hash-ref th 'y)) (cdr main-pw))))
                             1764.0))))))) ; physics: > 42.0t^2 outer bare CC morphed into Planetary Fortress
     (define pf-due-on-bare?
       (and (> (count-equivalent-structures rdy 'engineering-bay) 0)
            (or (> r-bases WE-ORBITAL-MAX-BASES)
                outer-bare-cc-w?)))
     (define hold-bare-oc-slot?
       (and preserve-bare-for-oc?
            (eq? race 'Terran)
            (> open-bare 0)
            bare-morph-posture-ok?
            (> (count-equivalent-structures rdy 'barracks) 0)
            (if pf-due-on-bare?
                (and (>= (resource-ledger-avail-min ledger) 135) ; governor-param: >= 135M approaching 150M PF morph
                     (>= (resource-ledger-avail-gas ledger) 130)) ; governor-param: >= 130G approaching 150G PF morph
                (and (<= r-bases WE-ORBITAL-MAX-BASES)
                     (>= (resource-ledger-avail-min ledger) 150))))) ; physics: 150M exact Orbital Command morph cost
     (define open-cnt
       (if hold-bare-oc-slot?
           (min (max 0 (- open-cnt0 open-bare))
                (quotient (max 0 (- (resource-ledger-avail-min ledger) 150)) w-min-cost)) ; physics: preserve 150M for OC/PF
           open-cnt0))
     (define zerg-gas-larva-blend-cap
       (if (and (eq? race 'Zerg)
                (eq? slot 'larva)
                (<= (macro-step-input-frame input) 8100) ; pro-data: <= 6:01 (8100f) pre-6m Roach/Hydra hatch window
                (>= workers (if (eq? (macro-step-input-enemy-race input) 'Zerg) 38 41)) ; pro-data: >= 38w ZvZ / >= 41w ZvP-ZvT blends Drones + gas army
                (>= (resource-ledger-avail-gas ledger) 240)) ; physics: >= 240G banked Vespene shares Larva wave with Roaches/Hydras
           (max 1 (inexact->exact (floor (* 0.45 (exact->inexact open-cnt))))) ; governor-param: <= 45% Larvae to Drones leaves >= 55% for gas army
           open-cnt))
     (define capped-open
       (if (and max-larva-quota (eq? slot 'larva))
           (min open-cnt max-larva-quota zerg-gas-larva-blend-cap)
           (min open-cnt zerg-gas-larva-blend-cap)))
     (define r-bases-any
       (case race
         [(Zerg)    (count-equivalent-structures rdy 'hatchery)]
         [(Protoss) (count-equivalent-structures rdy 'nexus)]
         [else      (count-equivalent-structures rdy 'command-center)]))
     (define idle-combat-slots-w
       (+ (ledger-open-slot-count ledger 'robotics-facility)
          (ledger-open-slot-count ledger 'stargate)
          (ledger-open-slot-count ledger 'factory-techlab)
          (ledger-open-slot-count ledger 'starport-techlab)
          (ledger-open-slot-count ledger 'starport-reactor)
          (ledger-open-slot-count ledger 'barracks-reactor)
          (ledger-open-slot-count ledger 'barracks-techlab)
          (ledger-open-slot-count ledger 'warp-gate)))
     (define saturated-3b-idle-tech-throttle?
       (and (memq race '(Terran Protoss))
            (>= r-bases-any 3)
            (or (and (>= workers (* SC2-IDEAL-WORKERS-PER-MINERAL-LINE r-bases-any)) ; physics: >= 16*r_bases mineral lines already full
                     (< (resource-ledger-avail-min ledger) 500) ; physics: < 500M preserves 250-300M for idle tech slot before multi-worker batch
                     (> (+ (ledger-open-slot-count ledger 'robotics-facility)
                           (ledger-open-slot-count ledger 'stargate)
                           (ledger-open-slot-count ledger 'factory-techlab)
                           (ledger-open-slot-count ledger 'starport-techlab))
                        0))
                (and (>= workers 60) ; pro-data: >= 60w already has 3-base+ economy; pace 1 worker/step when combat slots are idle
                     (> idle-combat-slots-w 0)))))
     (define terran-pre6m-combat-slot-yield?
       (and (eq? race 'Terran)
            (>= (macro-step-input-frame input) 6720) ; pro-data: >= 5:00 (6720f) pre-6m 3-Rax standing-army surge window
            (<= (macro-step-input-frame input) 8064) ; pro-data: <= 6:00 (8064f) 6m standing-army benchmark
            (>= (+ workers committed-this-step) 42)  ; pro-data: >= 42 SCVs (matching 6:00 Terran Pro SCV target)
            (< ally-sup 28.0)                        ; pro-data: < 28.0 combat supply fills open Barracks/Factory/Starport slots first
            (< (resource-ledger-avail-min ledger) 360) ; physics: < 360M yields minerals to idle combat production slots
            (> (+ idle-combat-slots-w (ledger-open-slot-count ledger 'barracks-naked)) 0)))
     (define heavy-tech-slot-yield-above-66w?
       (and (memq race '(Terran Protoss))
            (>= (+ workers committed-this-step)
                (if (eq? posture 'anti-turtle) 62 66)) ; pro-data: >= 62w anti-turtle / >= 66w macro fills idle heavy tech queues before extra workers
            (< (resource-ledger-avail-min ledger) 520) ; physics: < 520M preserves 300-400M Thor/BC/Colossus/Carrier + 50M TechLab
            (> (+ (ledger-open-slot-count ledger 'robotics-facility)
                  (ledger-open-slot-count ledger 'stargate)
                  (ledger-open-slot-count ledger 'factory-techlab)
                  (ledger-open-slot-count ledger 'starport-techlab)
                  (ledger-open-slot-count ledger 'starport-reactor)
                  (ledger-open-slot-count ledger 'factory-bare)
                  (ledger-open-slot-count ledger 'starport-bare))
               0)))
     (define batch
       (let ([raw-b (min deficit (max 0 capped-open))])
         (cond
           [(or terran-pre6m-combat-slot-yield? heavy-tech-slot-yield-above-66w?) 0]
           [saturated-3b-idle-tech-throttle? (min 1 raw-b)]
           [else raw-b])))
     (cond
       [(<= batch 0) 0]
       [else
        (define req
          (ledger-request w-sym
                          'worker-expand
                          tier
                          'train
                          (* batch (sc2-tech-node-min-cost w-node))
                          0
                          (* batch (sc2-tech-node-supply-cost w-node))
                          slot
                          (tech-node-slot-duration-sec w-node)
                          batch
                          #f
                          'worker-saturation))
        (define committed (ledger-try-commit! ledger req))
        (if committed (ledger-request-count committed) 0)])]))

;; A raid at a mineral line is time critical. Fund the first static detector
;; at the threatened base before discretionary opening and gas commitments.
;; A detector at a different base cannot reveal this mineral line.
;; The normal per-base planner still handles scouting evidence.
(define (schedule-first-raid-detector! ledger input)
  (define fp (macro-step-input-perception input))
  (define race (macro-step-input-race input))
  (define tower (race-static-aa-sym race))
  (when (and (frame-perception? fp)
             (fp-enemy-near-th-14? fp)
             (pair? (frame-perception-ally-workers fp))
             (positive? (count-equivalent-units (macro-step-input-unit-counts input) (race-worker-sym race)))
             (tech-prereqs-ready? tower (macro-step-input-ready-bldg-counts input)
                                  (macro-step-input-unit-counts input)
                                  (macro-step-input-researched-upgrades input)))
    (define (raider? e _d2)
      (and (not (fp-entry-hallucination? e))
           (not (eqv? (hash-ref (fp-entry-unit e) 'display-type 1) 2)) ; sc2-constant: exclude fog snapshots
           (memq (fp-entry-sym e) '(banshee dark-templar widow-mine-burrowed lurker-burrowed))))
    (define allies (frame-perception-ally-all-grid fp))
    (define anchors (macro-step-input-anchors-xy input))
    (define walking
      (if (hash? anchors) (hash-ref (hash-ref anchors 'walking-sites (hasheq)) tower '()) '()))
    ;; A command can precede its foundation. Keep the existing hold when
    ;; the order ledger has a pending detector with no known destination.
    (define unlocated?
      (> (count-equivalent-structures (macro-step-input-total-bldg-counts input) tower)
         (+ (fp-ally-total-count fp tower) (length walking))))
    (define (already-planned? x y)
      (define radius 16.0) ; physics: same local radius as per-base static defense
      (or unlocated?
          (fp-grid-ormap-within allies x y radius (lambda (e _d2) (eq? (fp-entry-sym e) tower)))
          (for/or ([pt (in-list walking)])
            (<= (+ (sqr (- x (car pt))) (sqr (- y (cdr pt)))) (sqr radius)))))
    (define site
      (for/or ([th (in-list (frame-perception-ally-ths fp))]
               #:when (and (hash? th)
                           (not (hash-ref th 'flying? #f))
                           (not (hash-ref th 'is-flying #f))
                           (>= (hash-ref th 'build-progress 1.0) SC2-BUILD-COMPLETE-PROGRESS)))
        (define x (hash-ref th 'x #f))
        (define y (hash-ref th 'y #f))
        (and (real? x) (real? y)
             (fp-grid-ormap-within (frame-perception-enemy-all-grid fp) x y 14.0 raider?) ; physics: inner TH perimeter
             (not (already-planned? x y))
             (or (not (eq? race 'Protoss))
                 (fp-grid-ormap-within
                  allies x y 10.0 ; physics: same local power check as per-base static defense
                  (lambda (e _d2)
                    (and (memq (fp-entry-sym e) '(pylon warp-prism-phasing))
                         (fp-entry-ready-ally? e)))))
             (cons (exact->inexact x) (exact->inexact y)))))
    (when site
      (define node (lookup-sc2-tech-node tower))
      (define req
        (ledger-request tower 'worker-expand 'T0-survival 'build
                        (sc2-tech-node-min-cost node) (sc2-tech-node-gas-cost node)
                        0 'worker (tech-node-slot-duration-sec node) 1 site 'first-raid-detector))
      (unless (ledger-try-commit! ledger req)
        (ledger-reserve! ledger req)))))


;; =============================================================================
;; W65-P0-2: Midgame Per-Base Anti-Drop & Anti-Banshee Mineral-Line Static Defense
;; (`#5187371` 156 SCVs, `#5187624` 147 SCVs, `#5187372` 122 Probes, `#5187373` 109 Drones)
;;
;; Scales 1 mineral-line detector/AA static defense per active base (3rd/4th+ bases included!)
;; strictly when opponent exhibits active drop/air-harass/cloak capability, bounded cleanly by
;; active base count and mineral income headroom (0 when opponent has 0 drop/air/cloak threat!).
;; =============================================================================
(define (schedule-per-base-anti-harass-static-def!
         ledger input fp owm sum rdy tot units r-upgs race r-bases t-bases workers posture frame
         #:urgent-only? [urgent-only? #f]
         #:skip-zerg-pre3rd-exp-save? [skip-zerg-pre3rd-exp-save? #t]
         #:reaper-rush-hold? [reaper-rush-hold? #f]
         #:home-drop-pressure? [home-drop-pressure? #f]
         #:controller [controller 'infra])
  (when (and (>= r-bases 2) ; pro-data: midgame >= 2 active bases per-base mineral-line anti-harass coverage
             (not reaper-rush-hold?)
             (not (memq posture '(defend-worker-rush cheese-commit))))
    (define cal-u (if owm (owm-calibrated-unit-counts owm) (hasheq)))
    (define kn-u (if sum (opponent-world-summary-known-unit-counts sum) (hasheq)))
    (define kn-b (if sum (opponent-world-summary-known-bldg-counts sum) (hasheq)))
    (define (en-u sym)
      (max (ht-int cal-u sym 0)
           (ht-int kn-u sym 0)
           (if (frame-perception? fp) (fp-enemy-count fp sym) 0)))
    (define (en-b sym)
      (max (ht-int kn-b sym 0)
           (if (frame-perception? fp) (fp-enemy-count fp sym) 0)))
    (define medivacs (en-u 'medivac))
    (define banshees (en-u 'banshee))
    (define widow-mines (+ (en-u 'widow-mine) (en-u 'widow-mine-burrowed)))
    (define oracles (en-u 'oracle))
    (define mutalisks (en-u 'mutalisk))
    (define warp-prisms (en-u 'warp-prism))
    (define warp-prisms-phasing (en-u 'warp-prism-phasing))
    (define dark-templars (en-u 'dark-templar))
    (define liberators (+ (en-u 'liberator) (en-u 'liberator-ag)))
    (define battlecruisers (en-u 'battlecruiser))
    (define cloak-or-air-tech-bldgs
      (+ (en-b 'starport-techlab) (en-b 'starport-tech-lab)
         (en-b 'dark-shrine) (en-b 'spire) (en-b 'greater-spire)
         (en-b 'fusion-core) (en-b 'ghost-academy)))
    (define cloaked-or-burrowed-vis?
      (and (frame-perception? fp)
           (pair? (frame-perception-enemy-cloaked-or-burrowed fp))))
    (define zerg-medivac-only-pre730?
      (and (eq? race 'Zerg)
           (< frame 10080) ; pro-data: < 7:30 (10080f @ 22.4fps) frontal 2-Medivac Bio-Tank push defended by Queens (preserves w49-open2a1)
           (< medivacs 4) ; sc2-constant: >= 4 Medivacs confirms dedicated multi-prong drop fleet even before 7:30
           (= banshees 0)
           (< widow-mines 4)
           (= oracles 0)
           (= mutalisks 0)
           (= dark-templars 0)
           (< liberators 2)
           (= battlecruisers 0)
           (= cloak-or-air-tech-bldgs 0)
           (not cloaked-or-burrowed-vis?)))
    (define threat-active?
      (and (not zerg-medivac-only-pre730?)
           (enemy-active-drop-or-air-harass-threat?
            #:medivacs medivacs
            #:banshees banshees
            #:widow-mines widow-mines
            #:oracles oracles
            #:mutalisks mutalisks
            #:warp-prisms warp-prisms
            #:warp-prisms-phasing warp-prisms-phasing
            #:warp-prism-drop-pressure? home-drop-pressure?
            #:dark-templars dark-templars
            #:liberators liberators
            #:battlecruisers battlecruisers
            #:cloak-or-air-tech-bldgs cloak-or-air-tech-bldgs
            #:cloaked-or-burrowed-vis? cloaked-or-burrowed-vis?)))
    ;; Active mineral-mining base count: scales 1 static anchor per active base (3rd/4th+ included)
    ;; while excluding mined-out late-game husks (`min(r-bases, ceil(mineral_harvesters / 16))`, preserving w54-p0-4a3).
    (define active-mining-bases-sd
      (let ([mh (macro-step-input-mineral-harvesters input)])
        (if (> mh 0)
            (min r-bases
                 (max 1 (inexact->exact (ceiling (/ (exact->inexact mh)
                                                    (exact->inexact SC2-IDEAL-WORKERS-PER-MINERAL-LINE))))))
            r-bases)))
    (define protoss-many-open-combat-slots?
      (and (eq? race 'Protoss)
           (>= (+ (ledger-open-slot-count ledger 'warp-gate)
                  (ledger-open-slot-count ledger 'gateway)
                  (ledger-open-slot-count ledger 'robotics-facility)
                  (ledger-open-slot-count ledger 'stargate))
               6) ; physics: >= 6 open WarpGate/Robo/Stargate slots need Step-6 army spend before extra static def
           (>= (count-equivalent-structures tot 'photon-cannon) active-mining-bases-sd)
           (>= (count-equivalent-structures tot 'shield-battery) active-mining-bases-sd)))
    (define acute-cloak-or-banshee?
      (or (>= banshees 1) ; physics: >= 1 enemy Banshee threatens mineral-line wipe (#5198871/#5198878)
          (>= dark-templars 1) ; physics: >= 1 enemy Dark Templar
          (>= widow-mines 4) ; sc2-constant: >= 4 enemy Widow Mines
          (>= oracles 1) ; physics: >= 1 enemy Oracle
          (>= mutalisks 1) ; physics: >= 1 enemy Mutalisk
          cloaked-or-burrowed-vis?))
    (define zero-static-aa-emerg?
      (and acute-cloak-or-banshee?
           (= (count-equivalent-structures
               tot
               (case race
                 [(Zerg) 'spore-crawler]
                 [(Terran) 'missile-turret]
                 [else 'photon-cannon]))
              0))) ; physics: 0 active mineral-line static AA/detection structures under confirmed raider/cloak
    (define zerg-pre3rd-exp-block?
      (and (eq? race 'Zerg)
           skip-zerg-pre3rd-exp-save?
           (< t-bases 3) ; pro-data: W60-P0-3C preserve 3rd Hatchery escrow ahead of pre-3rd Spores
           (reservation-has-expand? ledger)
           (not (and (frame-perception? fp)
                     (let ([eg (frame-perception-enemy-all-grid fp)])
                       (for/or ([th (in-list (frame-perception-ally-ths fp))]
                                #:when (and (hash? th) (real? (hash-ref th 'x #f)) (real? (hash-ref th 'y #f))))
                         (fp-grid-ormap-within
                          eg (exact->inexact (hash-ref th 'x)) (exact->inexact (hash-ref th 'y))
                          28.0 ; physics: 28.0t active air/cloak raid radius around Hatchery
                          (lambda (e _d2)
                            (and (fp-entry-combat? e)
                                 (or (fp-entry-air? e)
                                     (memq (fp-entry-sym e)
                                           '(dark-templar banshee oracle mutalisk liberator liberator-ag
                                                          void-ray phoenix battlecruiser))))))))))))
    (define urgent-stage3-ok?
      (or (not urgent-only?)
          (and (or home-drop-pressure? cloaked-or-burrowed-vis? zero-static-aa-emerg?)
               (>= (resource-ledger-avail-min ledger)
                   (cond
                     [zero-static-aa-emerg? 150] ; sc2-constant: >= 150M covers 1st emergency Spore (75M) / Turret (100M) / Cannon (150M) (#5198871)
                     [acute-cloak-or-banshee? 350]
                     [else 450]))))) ; physics: preserve Stage-3 worker/tech-unit headroom before Stage 4-6
    (when (and threat-active?
               urgent-stage3-ok?
               (not protoss-many-open-combat-slots?)
               (not zerg-pre3rd-exp-block?)
               (or (not (eq? race 'Zerg))
                   (>= workers (if zero-static-aa-emerg? 15 24)))) ; pro-data: >= 15w allows 1st emergency Spore; >= 24w sustains full per-base Spores
      (define (same-step-cnt sym)
        (+ (for/sum ([r (in-list (ledger-committed-requests ledger))]
                     #:when (eq? (ledger-request-id r) sym))
             (ledger-request-count r))
           (for/sum ([rv (in-list (resource-ledger-reservations ledger))]
                     #:when (eq? (ledger-request-id (ledger-reservation-req rv)) sym))
             (ledger-request-count (ledger-reservation-req rv)))))
      ;; Preserve mineral headroom for any ready, gas-funded open tech production slot
      ;; so static defense never starves an idle Stargate/Robo/FactoryTechLab/Starport on the same tick!
      (define open-tech-min-hm
        (let* ([ag (resource-ledger-avail-gas ledger)]
               [tech-hm
                (max (if (and (> (ledger-open-slot-count ledger 'stargate) 0) (>= ag 150)) 250 0) ; sc2-constant: 250M/150G VoidRay/Tempest
                     (if (> (ledger-open-slot-count ledger 'robotics-facility) 0)
                         (if (>= ag 100) 275 250) ; sc2-constant: 275M/100G Immortal or 250M/0G Warp Prism on open Robo
                         0)
                     (if (and (> (ledger-open-slot-count ledger 'factory-techlab) 0) (>= ag 125)) 150 0) ; sc2-constant: 150M/125G Siege Tank
                     (if (and (> (+ (ledger-open-slot-count ledger 'starport)
                                    (ledger-open-slot-count ledger 'starport-reactor)
                                    (ledger-open-slot-count ledger 'starport-techlab))
                                 0)
                              (>= ag 75))
                         150 ; sc2-constant: 150M/75G Viking/Medivac/Raven
                         0))]
               [prim-hm
                (if (or acute-cloak-or-banshee? home-drop-pressure?)
                    0
                    (cond
                      [(and (eq? race 'Protoss)
                            (> (+ (ledger-open-slot-count ledger 'warp-gate)
                                  (ledger-open-slot-count ledger 'gateway))
                               0))
                       100] ; sc2-constant: 100M Zealot cycle on open WarpGate before preventative static defense
                      [(and (eq? race 'Terran)
                            (> (+ (ledger-open-slot-count ledger 'barracks)
                                  (ledger-open-slot-count ledger 'barracks-naked)
                                  (ledger-open-slot-count ledger 'barracks-reactor)
                                  (ledger-open-slot-count ledger 'barracks-techlab))
                               0))
                       50] ; sc2-constant: 50M Marine cycle on open Barracks before preventative static defense
                      [else 0]))])
          (+ tech-hm prim-hm)))
      ;; Unlock missing Engineering Bay / Forge prerequisite on >= 2 bases when facing drop/air/cloak threat
      (when (and (not urgent-only?) (>= workers 30)) ; pro-data: >= 30 workers funds EBay/Forge static-defense prereq
        (cond
          [(and (eq? race 'Terran)
                (= (+ (count-equivalent-structures tot 'engineering-bay) (same-step-cnt 'engineering-bay)) 0)
                (tech-prereqs-ready? 'engineering-bay rdy units r-upgs))
           (define ebnd (lookup-sc2-tech-node 'engineering-bay))
           (when (and ebnd (>= (resource-ledger-avail-min ledger) (+ (sc2-tech-node-min-cost ebnd) (max 50 open-tech-min-hm)))) ; physics: preserve 50M or open tech slot
             (ledger-try-commit!
              ledger
              (ledger-request 'engineering-bay controller 'T1-core 'build
                              (sc2-tech-node-min-cost ebnd) 0 0 'worker 0.0 1 #f
                              'anti-harass-ebay-prereq)))]
          [(and (eq? race 'Protoss)
                (= (+ (count-equivalent-structures tot 'forge) (same-step-cnt 'forge)) 0)
                (tech-prereqs-ready? 'forge rdy units r-upgs))
           (define fgnd (lookup-sc2-tech-node 'forge))
           (when (and fgnd (>= (resource-ledger-avail-min ledger) (+ (sc2-tech-node-min-cost fgnd) (max 100 open-tech-min-hm)))) ; physics: preserve 100M or open tech slot
             (ledger-try-commit!
              ledger
              (ledger-request 'forge controller 'T1-core 'build
                              (sc2-tech-node-min-cost fgnd) 0 0 'worker 0.0 1 #f
                              'anti-harass-forge-prereq)))]))
      ;; Collect active base positions ordered outer-bases-first (4th, 3rd, Natural, Main)
      (define anchors-sd (macro-step-input-anchors-xy input))
      (define main-pt-sd
        (and (hash? anchors-sd)
             (let ([mp (or (hash-ref anchors-sd 'main #f) (hash-ref anchors-sd 'base #f))])
               (and (pair? mp) (real? (car mp)) (real? (cdr mp))
                    (cons (exact->inexact (car mp)) (exact->inexact (cdr mp)))))))
      (define fp-base-pts
        (if (frame-perception? fp)
            (let* ([raw-pts
                    (filter-map
                     (lambda (th)
                       (and (hash? th)
                            (not (eq? (hash-ref th 'flying? #f) #t))
                            (not (eq? (hash-ref th 'is-flying #f) #t))
                            (>= (exact->inexact (hash-ref th 'build-progress 1.0)) SC2-BUILD-COMPLETE-PROGRESS)
                            (real? (hash-ref th 'x #f)) (real? (hash-ref th 'y #f))
                            (cons (exact->inexact (hash-ref th 'x))
                                  (exact->inexact (hash-ref th 'y)))))
                     (frame-perception-ally-ths fp))]
                   [dedup-pts
                    (let loop ([rem raw-pts] [acc '()])
                      (cond
                        [(null? rem) (reverse acc)]
                        [else
                         (define p (car rem))
                         (define dup?
                           (for/or ([q (in-list acc)])
                             (<= (+ (sqr (- (car p) (car q))) (sqr (- (cdr p) (cdr q)))) 64.0))) ; physics: 8.0t^2 base pad dedup
                         (loop (cdr rem) (if dup? acc (cons p acc)))]))]
                   [ref-main (or main-pt-sd (and (pair? dedup-pts) (car dedup-pts)))])
              (if (and ref-main (> (length dedup-pts) 1))
                  (sort dedup-pts >
                        #:key (lambda (p) (+ (sqr (- (car p) (car ref-main)))
                                             (sqr (- (cdr p) (cdr ref-main))))))
                  dedup-pts))
            '()))
      (define anchor-fallback-pts
        (if (hash? anchors-sd)
            (filter-map
             (lambda (k)
               (define p (hash-ref anchors-sd k #f))
               (and (pair? p) (real? (car p)) (real? (cdr p))
                    (cons (exact->inexact (car p)) (exact->inexact (cdr p)))))
             '(sixth fifth fourth third natural main))
            '()))
      (define agrid-sd (and (frame-perception? fp) (frame-perception-ally-all-grid fp)))
      (define (local-struct-sd? bx by syms rad)
        (or (and agrid-sd
                 (fp-grid-ormap-within
                  agrid-sd bx by rad
                  (lambda (e _d2) (not (not (memq (fp-entry-sym e) syms))))
                  #:include-bldgs? #t))
            (for/or ([req (in-list (ledger-committed-requests ledger))])
              (define hxy (ledger-request-hint-xy req))
              (and (memq (ledger-request-id req) syms)
                   (pair? hxy) (real? (car hxy)) (real? (cdr hxy))
                   (<= (+ (sqr (- (exact->inexact (car hxy)) bx))
                          (sqr (- (exact->inexact (cdr hxy)) by)))
                       (* rad rad))))))
      (define (local-ready-pylon-sd? bx by)
        (and agrid-sd
             (fp-grid-ormap-within
              agrid-sd bx by 10.0 ; physics: <= 10.0t matches `has-pyl?` outer-base Pylon placement radius (avoids 8.5..10.0t dead zone)
              (lambda (e _d2)
                (and (memq (fp-entry-sym e) '(pylon warp-prism-phasing))
                     (let ([uh (fp-entry-unit e)])
                       (or (not (hash? uh))
                           (>= (exact->inexact (hash-ref uh 'build-progress 1.0)) SC2-BUILD-COMPLETE-PROGRESS)))))
              #:include-bldgs? #t)))
      (define max-commits (if urgent-only? 1 2)) ; governor-param: <= 1 in Stage 3, <= 2 in Stage 5 per tick
      (define commits-done
        (for/sum ([r (in-list (ledger-committed-requests ledger))]
                  #:when (memq (ledger-request-id r) '(missile-turret spore-crawler photon-cannon shield-battery)))
          (ledger-request-count r)))
      (define (try-commit-static! bsym hxy reason)
        (define bnd (lookup-sc2-tech-node bsym))
        (when (and bnd
                   (< commits-done max-commits)
                   (tech-prereqs-ready? bsym rdy units r-upgs))
          (define cost (sc2-tech-node-min-cost bnd))
          (define tgt
            (compute-per-base-anti-harass-static-target
             active-mining-bases-sd #t (resource-ledger-avail-min ledger) (resource-ledger-m-rate-sec ledger) cost
             #:acute-cloak-or-banshee? acute-cloak-or-banshee?))
          (define reserved-min-sd
            (for/sum ([rv (in-list (resource-ledger-reservations ledger))])
              (ledger-request-min-cost (ledger-reservation-req rv))))
          (define free-min-sd (max 0 (- (resource-ledger-avail-min ledger) reserved-min-sd)))
          (define cur-have (+ (count-equivalent-structures tot bsym) (same-step-cnt bsym)))
          (when (and (> tgt 0)
                     (>= free-min-sd (+ cost open-tech-min-hm))
                     (or (eq? bsym 'pylon) (< cur-have tgt)))
            (define tier (if acute-cloak-or-banshee? 'T1-core 'T2-macro))
            (define req
              (ledger-request bsym controller tier 'build cost 0 0 'worker 0.0 1 hxy reason))
            (when (ledger-try-commit! ledger req)
              (set! commits-done (add1 commits-done))))))
      (define (pick-non-spatial-hint idx)
        (if (< idx (length anchor-fallback-pts))
            (list-ref anchor-fallback-pts idx)
            #f))
      (case race
        [(Terran)
         (cond
           [(pair? fp-base-pts)
            (for ([bp (in-list fp-base-pts)] #:when (< commits-done max-commits))
              (unless (local-struct-sd? (car bp) (cdr bp) '(missile-turret) 16.0) ; physics: 16.0t base mineral-line Turret coverage radius
                (try-commit-static! 'missile-turret bp 'per-base-anti-harass-turret)))]
           [else
            (for ([i (in-range max-commits)] #:when (< commits-done max-commits))
              (try-commit-static! 'missile-turret (pick-non-spatial-hint i) 'per-base-anti-harass-turret))])]
        [(Zerg)
         ;; Strictly <= r-bases (<= 1 Spore Crawler per active base; preserves W61 post-6m Spore efficiency!)
         (cond
           [(pair? fp-base-pts)
            (for ([bp (in-list fp-base-pts)] #:when (< commits-done max-commits))
              (unless (local-struct-sd? (car bp) (cdr bp) '(spore-crawler spore-crawler-uprooted) 16.0) ; physics: 16.0t base mineral-line Spore coverage radius
                (try-commit-static! 'spore-crawler bp 'per-base-anti-harass-spore)))]
           [else
            (for ([i (in-range max-commits)] #:when (< commits-done max-commits))
              (try-commit-static! 'spore-crawler (pick-non-spatial-hint i) 'per-base-anti-harass-spore))])]
        [(Protoss)
         (cond
           [(pair? fp-base-pts)
            (for ([bp (in-list fp-base-pts)] #:when (< commits-done max-commits))
              (define bx (car bp))
              (define by (cdr bp))
              (define has-pyl? (local-struct-sd? bx by '(pylon warp-prism-phasing) 10.0)) ; physics: 10.0t outer-base Pylon radius
              (cond
                [(not has-pyl?)
                 (try-commit-static! 'pylon bp 'per-base-anti-harass-pylon)]
                [(local-ready-pylon-sd? bx by)
                 (unless (local-struct-sd? bx by '(photon-cannon) 16.0) ; physics: 16.0t mineral-line Cannon coverage radius
                   (try-commit-static! 'photon-cannon bp 'per-base-anti-harass-cannon))
                 (unless (local-struct-sd? bx by '(shield-battery) 16.0) ; physics: 16.0t mineral-line Battery coverage radius
                   (try-commit-static! 'shield-battery bp 'per-base-anti-harass-battery))]))]
           [else
            (for ([i (in-range max-commits)] #:when (< commits-done max-commits))
              (define hxy (pick-non-spatial-hint i))
              (try-commit-static! 'photon-cannon hxy 'per-base-anti-harass-cannon)
              (try-commit-static! 'shield-battery hxy 'per-base-anti-harass-battery))])]))))
