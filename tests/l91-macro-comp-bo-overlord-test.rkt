#lang racket/base

;; =============================================================================
;; Loop 91 Unit Test Suite: Layer-2 Unified Composition, Multi-Base Scaling,
;; Scenario-Bucketed Pro Curves, Build Orders, Creep Arcs & Overlord Network
;; =============================================================================

(require racket/list
         racket/math
         "../lib/sc2-types.rkt"
         "../lib/sc2-game-constants.rkt"
         "../lib/perception/frame-perception.rkt"
         "../lib/plan/pro-curves.rkt"
         "../lib/plan/situational-counter.rkt"
         "../lib/plan/macro-game-plan.rkt"
         "../lib/priority-macro-brain.rkt"
         "../lib/build-orders.rkt"
         "../lib/build-orders/cheese.rkt"
         "../lib/plan/creep-and-changeling.rkt"
         "../lib/tactics/overlord-vision-network.rkt")

(define pass-count 0)
(define fail-count 0)

(define (check! ok? msg)
  (if ok?
      (set! pass-count (add1 pass-count))
      (begin
        (set! fail-count (add1 fail-count))
        (eprintf "FAIL: ~a\n" msg))))

(printf "=== Loop 91 Macro Comp / Build Orders / Overlord Vision Network Tests ===\n")

;; -----------------------------------------------------------------------------
;; 1. sc2-game-constants.rkt: 18s Cycle-Predictive Supply Buffer & Hydralisk Frenzy
;; -----------------------------------------------------------------------------
(let ()
  (define base-buf
    (compute-production-coupled-supply-buffer
     #:active-bases 2 #:production-facilities 2 #:workers 28 #:target-workers 44))
  (define zerg-egg-buf
    (compute-production-coupled-supply-buffer
     #:active-bases 3 #:production-facilities 3 #:workers 46 #:target-workers 66
     #:race 'Zerg #:in-progress-egg-supply 6 #:max-buffer 24))
  (define protoss-wg-buf
    (compute-production-coupled-supply-buffer
     #:active-bases 2 #:production-facilities 2 #:workers 28 #:target-workers 44
     #:race 'Protoss #:ready-warp-gates 4 #:max-buffer 24))
  (define terran-rx-buf
    (compute-production-coupled-supply-buffer
     #:active-bases 2 #:production-facilities 2 #:workers 28 #:target-workers 44
     #:race 'Terran #:reactor-facilities 2 #:completing-facilities 1 #:max-buffer 24))
  (check! (and (>= base-buf 2)
               (> zerg-egg-buf base-buf)
               (> protoss-wg-buf base-buf)
               (> terran-rx-buf base-buf))
          (format "1a. Cycle-predictive supply buffer failed: base=~a z=~a p=~a t=~a"
                  base-buf zerg-egg-buf protoss-wg-buf terran-rx-buf))

  (define frenzy-cost (hash-ref SC2-LOTV-COST-TABLE 'hydralisk-frenzy #f))
  (define frenzy-spec (sc2-spell-spec-ref 'hydralisk-frenzy))
  (check! (and (equal? frenzy-cost '(100 100 0))
               frenzy-spec
               (= (sc2-spell-ability-id 'hydralisk-frenzy) 4109)
               (= (sc2-spell-energy 'hydralisk-frenzy) 0.0)
               (= (sc2-spell-cooldown-frames 'hydralisk-frenzy) (SC2-SECONDS->FRAMES 0.71))
               (= (sc2-spell-duration-frames 'hydralisk-frenzy) (SC2-SECONDS->FRAMES 0.71)))
          (format "1b. hydralisk-frenzy cost/spell registration failed: cost=~s spec=~s"
                  frenzy-cost frenzy-spec)))

;; -----------------------------------------------------------------------------
;; 2. pro-curves.rkt: Scenario-Bucketed Lookups & 46/54/62/70 Infra Knots
;; -----------------------------------------------------------------------------
(let ()
  (define f-8m (SC2-SECONDS->FRAMES 480.0))
  (define w-default (pro-target-workers-at 'Zerg 'Terran f-8m))
  (define w-macro (pro-target-workers-at 'Zerg 'Terran f-8m #:scenario 'macro-3base))
  (define w-cheese (pro-target-workers-at 'Zerg 'Terran f-8m #:scenario 'one-base-pressure-or-cheese))
  (define w-blend
    (pro-target-workers-at 'Zerg 'Terran f-8m
                           #:scenario-weights '((macro-3base . 0.8) (two-base-timing . 0.2))))
  (check! (and (> w-default 50.0)
               (> w-macro w-cheese)
               (> w-blend 40.0)
               (equal? PRO-MULTI-BASE-INFRA-WORKER-KNOTS '(46 54 62 70))
               (= (pro-terran-target-barracks 4 64 540.0) 8)
               (= (pro-protoss-target-gateways 4 56 490.0) 11)
               (= (pro-protoss-target-gateways 5 66 560.0) 14)
               (= (pro-desired-upgrade-bays 'Terran 3 48) 2)
               (= (pro-desired-upgrade-bays 'Protoss 3 48) 2))
          (format "2. pro-curves scenario & 4-5 base knots failed: def=~a mac=~a chz=~a bl=~a"
                  w-default w-macro w-cheese w-blend)))

;; -----------------------------------------------------------------------------
;; 3. situational-counter.rkt (#31 Item 2): Zero Frame-0 s13 False-Fire & OWM/Wall Wiring
;; -----------------------------------------------------------------------------
(let ()
  (define p-frame0
    (evaluate-situational-counter-plan
     (hasheq 'workers 12 'frame 0 'minerals 50 'gas 0)
     'Zerg 'Terran 0))
  (define p-open-wall
    (evaluate-situational-counter-plan
     (hasheq 'workers 20 'owm-est-workers 20 'owm-est-bases 2 'enemy-wall-open? #t 'frame 2400)
     'Zerg 'Protoss 2400))
  (check! (not (memq 'our-eco-deficit-comeback-harass
                     (situational-counter-plan-active-situations p-frame0)))
          (format "3a. s13 eco-deficit must NOT false-fire at 12 workers on frame 0: ~s"
                  (situational-counter-plan-active-situations p-frame0)))
  (check! (not (not (memq 'opponent-unwalled-punish
                          (situational-counter-plan-active-situations p-open-wall))))
          (format "3b. enemy-wall-open? must activate opponent-unwalled-punish: ~s"
                  (situational-counter-plan-active-situations p-open-wall))))

;; -----------------------------------------------------------------------------
;; 4. macro-game-plan.rkt & priority-macro-brain.rkt: Unified Comp, Scaling & Parity
;; -----------------------------------------------------------------------------
(let ()
  ;; 4a. ZvT vs Bio eliminates blind 0.28 Roach weight and promotes Ling/Bane/Hydra/Ultra
  (define zvt-bio-mix
    (compute-target-comp-mix 'Zerg 'Terran
                             (hasheq 'marine 18 'marauder 4 'medivac 2)
                             (hasheq 'barracks 5)
                             (hasheq) #f #f
                             #:frame (SC2-SECONDS->FRAMES 420.0)))
  (check! (and (= (hash-ref zvt-bio-mix 'roach 0.0) 0.0)
               (> (hash-ref zvt-bio-mix 'zergling 0.0) 0.15)
               (> (hash-ref zvt-bio-mix 'baneling 0.0) 0.10))
          (format "4a. ZvT vs Bio must drop Roach weight to 0.0: ~s" zvt-bio-mix))

  ;; 4b. Protoss Colossus cap decays vs >= 5 Vikings & promotes Disruptor; PvP promotes Disruptor
  (define pvt-vs-vikings-mix
    (compute-target-comp-mix 'Protoss 'Terran
                             (hasheq 'marine 12 'marauder 6 'viking-fighter 6)
                             (hasheq 'starport 2)
                             (hasheq) #f #f
                             #:frame (SC2-SECONDS->FRAMES 480.0)))
  (define roots-pvp
    (comp-mix->tech-roots 'Protoss
                          (compute-target-comp-mix 'Protoss 'Protoss
                                                   (hasheq 'stalker 10 'immortal 3)
                                                   (hasheq) (hasheq) #f #f
                                                   #:frame (SC2-SECONDS->FRAMES 420.0))))
  (check! (and (> (hash-ref pvt-vs-vikings-mix 'disruptor 0.0)
                  (hash-ref pvt-vs-vikings-mix 'colossus 0.0))
               (not (not (memq 'robotics-bay roots-pvp))))
          (format "4b. Colossus decay vs >=5 Vikings & PvP Disruptor tech roots failed: mix=~s roots=~s"
                  pvt-vs-vikings-mix roots-pvp))

  ;; 4c. Dynamic plan synthesis checks:
  ;;     - Terran 4-base Planetary Fortress, Sensor Tower, Dual Starports vs Hive, 8 Rax, 420s TvZ Ghost Academy
  (define t-4base-plan
    (synthesize-dynamic-macro-plan
     (make-macro-world-state
      #:race 'Terran #:enemy-race 'Zerg #:frame (SC2-SECONDS->FRAMES 540.0)
      #:minerals 600 #:gas 400 #:supply-used 140 #:supply-cap 170
      #:workers 64 #:active-bases 4
      #:army-supply 70 #:enemy-threat-supply 20 #:under-attack? #f
      #:ready-building-counts (hasheq 'orbital-command 3 'command-center 1 'barracks 5 'factory 2
                                      'starport 1 'engineering-bay 1 'supply-depot 14 'refinery 6)
      #:total-building-counts (hasheq 'orbital-command 3 'command-center 1 'barracks 5 'factory 2
                                      'starport 1 'engineering-bay 1 'supply-depot 14 'refinery 6)
      #:unit-counts (hasheq 'scv 64 'marine 30 'marauder 8 'siege-tank 4 'medivac 4)
      #:enemy-unit-counts (hasheq 'zergling 20 'baneling 8 'viper 2 'ultralisk 2)
      #:enemy-building-counts (hasheq 'hive 1))))
  (define t-goal-ids (map plan-goal-node-id (dynamic-macro-plan-active-goals t-4base-plan)))
  (check! (and (not (not (memq 'planetary-fortress t-goal-ids)))
               (not (not (memq 'sensor-tower t-goal-ids)))
               (not (not (memq 'ghost-academy t-goal-ids)))
               (not (not (memq 'starport t-goal-ids)))
               (not (not (memq 'barracks t-goal-ids)))
               (not (not (memq 'engineering-bay t-goal-ids))))
          (format "4c. Terran 4-base PF/SensorTower/GhostAcademy/DualStarport/8Rax/2EBay failed: ~s"
                  t-goal-ids))

  ;; 4d. Protoss 3-base Gravitic Drive w/ Prism & 4-base Mothership w/ Fleet Beacon
  (define p-4base-plan
    (synthesize-dynamic-macro-plan
     (make-macro-world-state
      #:race 'Protoss #:enemy-race 'Zerg #:frame (SC2-SECONDS->FRAMES 560.0)
      #:minerals 600 #:gas 500 #:supply-used 148 #:supply-cap 180
      #:workers 66 #:active-bases 4
      #:army-supply 76 #:enemy-threat-supply 20 #:under-attack? #f
      #:ready-building-counts (hasheq 'nexus 4 'gateway 8 'cybernetics-core 1 'robotics-facility 1
                                      'robotics-bay 1 'stargate 1 'fleet-beacon 1 'forge 1
                                      'twilight-council 1 'templar-archive 1 'pylon 14 'assimilator 6)
      #:total-building-counts (hasheq 'nexus 4 'gateway 8 'cybernetics-core 1 'robotics-facility 1
                                      'robotics-bay 1 'stargate 1 'fleet-beacon 1 'forge 1
                                      'twilight-council 1 'templar-archive 1 'pylon 14 'assimilator 6)
      #:unit-counts (hasheq 'probe 66 'zealot 12 'immortal 4 'archon 3 'high-templar 2 'warp-prism 1))))
  (define p-goal-ids (map plan-goal-node-id (dynamic-macro-plan-active-goals p-4base-plan)))
  (check! (and (not (not (memq 'gravitic-drive p-goal-ids)))
               (not (not (memq 'mothership p-goal-ids)))
               (not (not (memq 'gateway p-goal-ids)))
               (not (not (memq 'forge p-goal-ids))))
          (format "4d. Protoss 3-base gravitic-drive + 4-base mothership/11-gate/2-forge failed: ~s"
                  p-goal-ids))

  ;; 4e. Zerg Hive Hydralisk Frenzy live-data gate (5.0.14 enabled vs 4.10 suppressed) + 3-4 Vipers vs >=4 Siege
  (reset-sc2-live-availability-tables!)
  (define (mk-zerg-hive-ws)
    (make-macro-world-state
     #:race 'Zerg #:enemy-race 'Terran #:frame (SC2-SECONDS->FRAMES 540.0)
     #:minerals 500 #:gas 400 #:supply-used 140 #:supply-cap 180
     #:workers 66 #:active-bases 4
     #:army-supply 70 #:enemy-threat-supply 30 #:under-attack? #f
     #:ready-building-counts (hasheq 'hatchery 3 'hive 1 'spawning-pool 1 'hydralisk-den 1
                                     'infestation-pit 1 'evolution-chamber 1 'extractor 6)
     #:total-building-counts (hasheq 'hatchery 3 'hive 1 'spawning-pool 1 'hydralisk-den 1
                                     'infestation-pit 1 'evolution-chamber 1 'extractor 6)
     #:unit-counts (hasheq 'drone 66 'queen 5 'hydralisk 8 'zergling 20 'viper 1)
     #:enemy-unit-counts (hasheq 'siege-tank 4 'liberator 2 'marine 16)))
  (define z-plan-5014 (synthesize-dynamic-macro-plan (mk-zerg-hive-ws)))
  (define z-ids-5014 (map plan-goal-node-id (dynamic-macro-plan-active-goals z-plan-5014)))
  ;; Simulate SC2 4.10 live data loaded without hydralisk-frenzy defined
  (set-sc2-live-data-loaded! #t)
  (register-sc2-live-defined-upgrade! 'grooved-spines 74)
  (define z-plan-410 (synthesize-dynamic-macro-plan (mk-zerg-hive-ws)))
  (define z-ids-410 (map plan-goal-node-id (dynamic-macro-plan-active-goals z-plan-410)))
  (reset-sc2-live-availability-tables!)
  (check! (and (not (not (memq 'hydralisk-frenzy z-ids-5014)))
               (not (memq 'hydralisk-frenzy z-ids-410))
               (not (not (memq 'viper z-ids-5014))))
          (format "4e. Hydralisk Frenzy 5.0.14 vs 4.10 gate or Viper >=4 siege failed: 5014=~s 410=~s"
                  z-ids-5014 z-ids-410))

  ;; 4f. Peaceful ZvT at 5:00 / 48 workers has ZERO static 30-35 army brake when OWM threat == 0,
  ;;     yet pauses droning continuously when OWM arrival-weighted enemy army exceeds our 16 supply!
  (reset-macro-escrow-tracker!)
  (define (mk-zvt-5m-ws [mirror-ht #f])
    (make-macro-world-state
     #:race 'Zerg #:enemy-race 'Terran #:frame (SC2-SECONDS->FRAMES 300.0)
     #:minerals 250 #:gas 50 #:supply-used 68 #:supply-cap 86
     #:workers 48 #:active-bases 3 #:mineral-harvesters 45 #:gas-harvesters 3
     #:army-supply 16 #:enemy-threat-supply 0 #:under-attack? #f
     #:ready-building-counts (hasheq 'hatchery 2 'lair 1 'spawning-pool 1
                                     'baneling-nest 1 'roach-warren 1 'hydralisk-den 1 'extractor 2)
     #:total-building-counts (hasheq 'hatchery 2 'lair 1 'spawning-pool 1
                                     'baneling-nest 1 'roach-warren 1 'hydralisk-den 1 'extractor 2)
     #:unit-counts (hasheq 'drone 48 'queen 6 'zergling 12 'overlord 9)
     #:open-facility-slots (hasheq 'townhall 3 'larva 4)
     #:mirror-signals mirror-ht))
  (define peaceful-zvt-dec (step-priority-macro-brain (mk-zvt-5m-ws)))
  (reset-macro-escrow-tracker!)
  (define owm-threat-zvt-dec
    (step-priority-macro-brain
     (mk-zvt-5m-ws (hasheq 'believed-enemy-army-supply 36.0 'rush-prob 0.90))))
  (check! (and (not (not (memq 'drone (macro-brain-decision-scheduled-ids peaceful-zvt-dec))))
               (not (memq 'drone (macro-brain-decision-scheduled-ids owm-threat-zvt-dec))))
          (format "4f. Continuous OWM safety floor failed: peaceful=~s owm-threat=~s"
                  (macro-brain-decision-scheduled-ids peaceful-zvt-dec)
                  (macro-brain-decision-scheduled-ids owm-threat-zvt-dec))))

;; -----------------------------------------------------------------------------
;; 5. Build Orders & Cheese Playbooks (#31 Item 3 & ABI=15)
;; -----------------------------------------------------------------------------
(let ()
  (define pvz-syms (map pro-bo-goal-target-sym (build-order-spec-steps PvZ-BUILD-ORDER)))
  (define zvt-syms (map pro-bo-goal-target-sym (build-order-spec-steps ZvT-BUILD-ORDER)))
  (define zvp-syms (map pro-bo-goal-target-sym (build-order-spec-steps ZvP-BUILD-ORDER)))
  (define tvz-ebays
    (count (lambda (g) (eq? (pro-bo-goal-target-sym g) 'engineering-bay))
           (build-order-spec-steps TvZ-BUILD-ORDER)))
  (define tvp-stim
    (findf (lambda (g) (eq? (pro-bo-goal-target-sym g) 'stimpack))
           (build-order-spec-steps TvP-BUILD-ORDER)))
  (check! (and (not (not (memq 'stargate pvz-syms)))
               (not (not (memq 'oracle pvz-syms)))
               (not (not (memq 'roach-warren zvt-syms)))
               (not (not (memq 'zerg-melee-weapons-1 zvt-syms)))
               (not (not (memq 'seismic-spines zvt-syms)))
               (not (not (memq 'seismic-spines zvp-syms)))
               (>= tvz-ebays 2)
               tvp-stim
               (<= (pro-bo-goal-target-sec tvp-stim) 250.0))
          (format "5a. Build order updates failed: pvz=~s zvt=~s tvz-ebays=~a tvp-stim=~s"
                  pvz-syms zvt-syms tvz-ebays tvp-stim))

  (define pvt-react (select-reactive-build-order-spec 'Protoss 'Terran #:early-pool-or-rush? #t))
  (define pvp-react (select-reactive-build-order-spec 'Protoss 'Protoss #:early-pool-or-rush? #t))
  (check! (and (eq? pvt-react PvT-ANTI-1BASE-PROXY-OR-MINE-DROP)
               (eq? pvp-react PvP-ANTI-1BASE-ALLIN))
          "5b. select-reactive-build-order-spec must route PvT and PvP on early-pool-or-rush?")

  (define zvt-rr (lookup-cheese-build-spec 'zvt-26d-roach-ravager-bust))
  (define tvt-bk (lookup-cheese-build-spec 'tvt-1base-111-tank-bunker))
  (define t-rand (select-cheese-build-spec 'Terran 'Unknown 'auto 0 #:started-as-random? #t))
  (check! (and (not (not (memq 'metabolic-boost (cheese-build-spec-key-upgrades zvt-rr))))
               (not (not (memq 'bunker (map pro-bo-goal-target-sym
                                            (build-order-spec-steps (cheese-build-spec-bo-spec tvt-bk))))))
               (eq? (cheese-build-spec-proxy-kind t-rand) 'none)
               (not (not (memq 'reaper (cheese-build-spec-army-comp t-rand))))
               (not (not (memq 'cyclone (cheese-build-spec-army-comp t-rand)))))
          (format "5c. Cheese updates failed: zvt-upgs=~s tvt-bk=~s t-rand=~s"
                  (cheese-build-spec-key-upgrades zvt-rr)
                  (cheese-build-spec-id tvt-bk)
                  (cheese-build-spec-id t-rand))))

;; -----------------------------------------------------------------------------
;; 6. Overlord Vision Network & Ground-Walkable Creep Arcs + Consume Anchor
;; -----------------------------------------------------------------------------
(let ()
  (define ovs
    (for/list ([i (in-range 10)])
      (hash 'id (+ 200 i) 'type 'overlord 'x (+ 32.5 (* 0.5 i)) 'y 32.5 'hp 200 'max-hp 200)))
  (define pillars '((142.0 . 146.0) (146.0 . 124.0)))
  ;; Negative guard: low OWM tech entropy (< 0.85) in 3:35-4:15 keeps OV #1 on pillar
  (define plan-low-ent
    (plan-overlord-vision-network
     ovs
     #:frame (SC2-SECONDS->FRAMES 225.0)
     #:base-x 32.5 #:base-y 32.5 #:nat-x 45.0 #:nat-y 45.0
     #:enemy-x 160.5 #:enemy-y 160.5 #:enemy-nat-x 148.0 #:enemy-nat-y 148.0
     #:enemy-third-x 148.0 #:enemy-third-y 128.0
     #:pillars pillars
     #:owm-tech-entropy 0.30))
  (define roles-low (map overlord-vision-assignment-role (overlord-vision-plan-assignments plan-low-ent)))
  (define perim-asns
    (filter (lambda (a) (eq? (overlord-vision-assignment-role a) 'drop-perimeter))
            (overlord-vision-plan-assignments plan-low-ent)))
  ;; Verify 18-26t perimeter bounds and >= 16t pairwise spacing across perimeter Overlords
  (define perim-bounds-ok?
    (for/and ([a (in-list perim-asns)])
      (define tx (overlord-vision-assignment-target-x a))
      (define ty (overlord-vision-assignment-target-y a))
      (define d-min
        (min (sqrt (+ (sqr (- tx 32.5)) (sqr (- ty 32.5))))
             (sqrt (+ (sqr (- tx 45.0)) (sqr (- ty 45.0))))))
      (and (>= d-min (- OVERLORD-DROP-PERIMETER-MIN-DIST 0.01))
           (<= d-min (+ OVERLORD-DROP-PERIMETER-MAX-DIST 0.01)))))
  (define perim-spacing-ok?
    (for*/and ([i (in-range (length perim-asns))]
               [j (in-range (add1 i) (length perim-asns))])
      (define a (list-ref perim-asns i))
      (define b (list-ref perim-asns j))
      (define d (sqrt (+ (sqr (- (overlord-vision-assignment-target-x a)
                                 (overlord-vision-assignment-target-x b)))
                         (sqr (- (overlord-vision-assignment-target-y a)
                                 (overlord-vision-assignment-target-y b))))))
      (>= d (- OVERLORD-MIN-PAIR-SPACING 0.01))))
  (check! (and (not (not (memq 'pillar-enemy-nat roles-low)))
               (not (not (memq 'pillar-enemy-third roles-low)))
               (not (memq 'main-tech-scout roles-low))
               (>= (length perim-asns) 4)
               perim-bounds-ok?
               perim-spacing-ok?)
          (format "6a. Pillar + 18-26t (>=16t spaced) drop-perimeter failed: roles=~s bounds=~a spacing=~a"
                  roles-low perim-bounds-ok? perim-spacing-ok?))

  ;; Positive trigger: high OWM tech entropy (>= 0.85) in 3:35-4:15 dispatches main-tech-scout!
  (define plan-high-ent
    (plan-overlord-vision-network
     ovs
     #:frame (SC2-SECONDS->FRAMES 225.0)
     #:base-x 32.5 #:base-y 32.5 #:nat-x 45.0 #:nat-y 45.0
     #:enemy-x 160.5 #:enemy-y 160.5 #:enemy-nat-x 148.0 #:enemy-nat-y 148.0
     #:pillars pillars
     #:owm-tech-entropy 1.25))
  (check! (not (not (memq 'main-tech-scout
                          (map overlord-vision-assignment-role
                               (overlord-vision-plan-assignments plan-high-ent)))))
          "6b. High OWM tech entropy in 3:35-4:15 must trigger main-tech-scout")

  ;; Local AA flee via Layer-1 FramePerception
  (define enemy-marine (list (hash 'id 901 'type 'marine 'x 36.0 'y 34.0 'hp 45 'max-hp 45)))
  (define fp
    (build-frame-perception 1000 ovs '() enemy-marine '()
                            #:race 'Zerg #:minerals 200 #:vespene 100
                            #:supply-used 20.0 #:supply-cap 30.0))
  (define plan-aa
    (plan-overlord-vision-network
     (list (car ovs))
     #:frame 1000 #:base-x 32.5 #:base-y 32.5 #:enemy-x 160.5 #:enemy-y 160.5
     #:enemy-units enemy-marine
     #:perception fp))
  (check! (and (pair? (overlord-vision-plan-retreated-ids plan-aa))
               (eq? (caar (overlord-vision-plan-actions plan-aa)) 'kite))
          (format "6c. Overlord must flee local AA via FramePerception: ~s" plan-aa))

  ;; Creep ground-walkable base-connection arcs + forward creep Viper-Consume anchor
  (define chasm-pathable?
    (lambda (x y)
      ;; Simulate unwalkable chasm right on the straight chord midpoint (38.75, 38.75)
      (> (sqrt (+ (sqr (- x 38.75)) (sqr (- y 38.75)))) 3.0)))
  (define arcs
    (compute-base-connection-arc-waypoints 32.5 32.5 45.0 45.0 60.5 40.5 76.0 44.0
                                           #:pathable? chasm-pathable?))
  (define anchor-obs
    (hash 'base-x 32.5 'base-y 32.5 'enemy-x 160.5 'enemy-y 160.5
          'ally-units (list (hash 'id 501 'type 'viper 'x 70.0 'y 70.0 'energy 50.0))
          'ally-buildings (list (hash 'id 601 'type 'hive 'x 32.5 'y 32.5 'build-progress 1.0)
                                (hash 'id 602 'type 'spore-crawler 'x 35.0 'y 35.0 'build-progress 1.0)
                                (hash 'id 603 'type 'spore-crawler 'x 44.0 'y 44.0 'build-progress 1.0)
                                (hash 'id 701 'type 'creep-tumor-burrowed 'x 82.0 'y 82.0 'build-progress 1.0))))
  (define consume-anc (compute-forward-creep-consume-anchor anchor-obs))
  (define consume-acts (plan-forward-creep-consume-anchor anchor-obs))
  (check! (and (pair? arcs)
               (for/and ([pt (in-list arcs)]) (chasm-pathable? (car pt) (cdr pt)))
               consume-anc
               (> (car consume-anc) 70.0)
               (pair? consume-acts))
          (format "6d. Creep ground-walkable arcs or forward Consume anchor failed: arcs=~s anc=~s acts=~s"
                  arcs consume-anc consume-acts)))

(printf "=== Loop 91 Macro/BO/Overlord Results: ~a/~a passed (~a failed) ===\n"
        pass-count (+ pass-count fail-count) fail-count)
(unless (= fail-count 0)
  (exit 1))
