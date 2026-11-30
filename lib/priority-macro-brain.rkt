#lang racket/base

(require (for-syntax racket/base racket/struct-info)
         racket/list
         racket/match
         racket/math
         racket/string
         "sc2-common.rkt"
         "sc2-game-constants.rkt"
         "build-orders.rkt"
         "build-orders/cheese.rkt"
         "econ-ledger.rkt"
         "stall-watchdog.rkt"
         "plan/situational-counter.rkt"
         "plan/pro-curves.rkt"
         "plan/macro-game-plan.rkt"
         (only-in "plan/worker-saturation-policy.rkt" mineral-starved-gas-pull-active? mineral-starved-gas-target-harvesters)
         (only-in "plan/endgame-supply-cycling.rkt"
                  SC2-ENDGAME-MAX-SUPPLY
                  SC2-ENDGAME-SUPPLY-PINCH-LO
                  SC2-ENDGAME-GAS-RICH-MAX-MINERALS
                  SC2-ENDGAME-GAS-RICH-MIN-GAS
                  SC2-ENDGAME-ORTHO-HINT-MIN-SUPPLY
                  score-unit-endgame-lagrangian)
         "econ/escrow-engine.rkt"
         "perception/frame-perception.rkt")

(provide
 ;; 1. Declarative SC2 Tech, Cost, Build-Time, Facility-Slot & Prerequisite DAG
 (struct-out sc2-tech-node)
 SC2-TECH-GRAPH
 lookup-sc2-tech-node
 sc2-upgrade-researcher-slot
 sc2-tech-prereqs-ready?
 sc2-tech-already-satisfied?
 resolve-missing-prereq-chain
 find-all-broken-tech-dependencies

 ;; 2. Decoupled Macro World State, Dynamic Goal-Plan & Priority Macro Brain
 (struct-out plan-goal-node)
 (struct-out dynamic-macro-plan)
 (struct-out macro-world-state)
 (struct-out macro-brain-decision)
 macro-world-state-enemy-unit-counts
 macro-world-state-enemy-building-counts
 translate-goal-to-next-action
 synthesize-dynamic-macro-plan
 macro-brain-decision-dynamic-plan
 make-macro-world-state
 obs-hash->macro-world-state
 step-priority-macro-brain
 evaluate-cheese-bo-next-step
 macro-brain-can-spend?
 pro-min-workers-for-next-gas-bldg
 min-workers-for-next-gas-bldg
 zerg-queen-target
 creep-self-sustaining?
 (struct-out bo-tactical-phase-plan)
 (struct-out bo-active-tactical-plan)
 PRO-BO-TACTICAL-PHASE-PLANS
 pro-tactical-phases-for-matchup
 evaluate-build-order-tactical-plan
 compute-enemy-comp-attrs
 detect-build-order-deviation
 evaluate-post-bo-strategic-goals
 bo-active-tactical-plan-target-location
 bo-active-tactical-plan-micro-profile
 bo-active-tactical-plan-abort-condition
 bo-active-tactical-plan-strategic-goals
 macro-world-state-mirror-signals
 macro-world-state-depleting-bases
 macro-world-state-natural-blocked?
 macro-world-state-enemy-wall-open?
 macro-world-state-enemy-wall-assessment
 macro-world-state-total-adepts-produced
 macro-world-state-total-zerglings-produced
 enemy-wall-assessment->open?
 protoss-unwalled-adept-target
 macro-world-state->ledger-hash
 reset-macro-escrow-tracker!
 macro-escrow-sync-entry!
 macro-escrow-record-decision!
 macro-escrow-in-backoff?
 macro-brain-decision-watchdog-info
 macro-brain-decision-game-plan
 macro-brain-decision-flow-report
 macro-brain-decision-flow-demand
 macro-brain-decision-desired-addons
 T3-TECH-STRUCT-SYMS
 t3-struct-payoff-syms
 t3-core-production-ready?
 t3-authorization-tier
 t3-tech-authorized?
 has-started-t3-tech-struct?
 post-t3-tech-expand-due?

 ;; 3. Fast Standalone Macro Simulator & Chaos Monkey Engine
 (struct-out macro-sim-task)
 (struct-out macro-sim-state)
 (struct-out chaos-monkey-event)
 (struct-out chaos-monkey-trial-result)
 make-initial-macro-sim-state
 step-macro-sim!
 chaos-monkey-delete!
 run-chaos-monkey-build-order-trial
 run-chaos-monkey-campaign)

;; =============================================================================
;; 1. Declarative SC2 Tech, Cost, Build-Time, Facility-Slot & Prerequisite DAG
;; =============================================================================
;; Centralizes all SC2 LotV rules for costs, supply, producer slots, and tech
;; prerequisites so that build-order evaluation, priority scheduling, and
;; Chaos Monkey self-healing recovery operate from a single source of truth.

(struct raw-sc2-tech-node
  (id                   ;; symbol (e.g., 'zergling, 'barracks-techlab, 'stimpack)
   race                 ;; 'Zerg | 'Terran | 'Protoss
   kind                 ;; 'train | 'build | 'expand | 'morph | 'research | 'addon
   category             ;; 'supply | 'worker | 'expansion | 'counter-tech | 'tech-upgrade | 'production-scaling | 'combat-unit
   static-min-cost      ;; exact nonnegative integer (static 5.0.14 fallback)
   static-gas-cost      ;; exact nonnegative integer (static 5.0.14 fallback)
   static-supply-cost   ;; exact nonnegative integer (static 5.0.14 fallback)
   supply-provided      ;; exact nonnegative integer
   static-build-frames  ;; exact positive integer (at 22.4 fps faster game speed)
   producer-slot        ;; symbol: 'larva | 'townhall | 'worker | 'barracks | 'barracks-techlab | ...
   static-prereqs       ;; list of structure/addon symbols that must be READY (static 5.0.14 fallback)
   unique?)             ;; boolean: #t for single-instance tech structures or upgrades
  #:transparent)

(define struct:sc2-tech-node struct:raw-sc2-tech-node)
(define make-sc2-tech-node raw-sc2-tech-node)
(define sc2-tech-node? raw-sc2-tech-node?)
(define sc2-tech-node-id raw-sc2-tech-node-id)
(define sc2-tech-node-race raw-sc2-tech-node-race)
(define sc2-tech-node-kind raw-sc2-tech-node-kind)
(define sc2-tech-node-category raw-sc2-tech-node-category)
(define sc2-tech-node-supply-provided raw-sc2-tech-node-supply-provided)
(define sc2-tech-node-producer-slot raw-sc2-tech-node-producer-slot)
(define sc2-tech-node-unique? raw-sc2-tech-node-unique?)

;; Live-hydrated `sc2-tech-node` accessors backed by `sc2-game-constants.rkt` overlays with offline compatibility.
(define (sc2-tech-node-min-cost n)
  (if (unbox SC2-LIVE-DATA-ACTIVE?)
      (sc2-min-cost (raw-sc2-tech-node-id n) (raw-sc2-tech-node-static-min-cost n))
      (raw-sc2-tech-node-static-min-cost n)))

(define (sc2-tech-node-gas-cost n)
  (if (unbox SC2-LIVE-DATA-ACTIVE?)
      (sc2-gas-cost (raw-sc2-tech-node-id n) (raw-sc2-tech-node-static-gas-cost n))
      (raw-sc2-tech-node-static-gas-cost n)))

(define (sc2-tech-node-supply-cost n)
  (if (unbox SC2-LIVE-DATA-ACTIVE?)
      (sc2-supply-cost (raw-sc2-tech-node-id n) (raw-sc2-tech-node-static-supply-cost n))
      (raw-sc2-tech-node-static-supply-cost n)))

(define (sc2-tech-node-build-frames n)
  (if (unbox SC2-LIVE-DATA-ACTIVE?)
      (let ([live (sc2-unit-build-frames (raw-sc2-tech-node-id n) 0)])
        (if (> live 0) live (raw-sc2-tech-node-static-build-frames n)))
      (raw-sc2-tech-node-static-build-frames n)))

(define (sc2-tech-node-prereqs n)
  (define base (raw-sc2-tech-node-static-prereqs n))
  (if (and (unbox SC2-LIVE-DATA-ACTIVE?)
           (eq? (raw-sc2-tech-node-race n) 'Terran)
           (eq? (raw-sc2-tech-node-kind n) 'train))
      (let ([tl-sym (case (raw-sc2-tech-node-producer-slot n)
                      [(barracks) 'barracks-techlab]
                      [(factory)  'factory-techlab]
                      [(starport) 'starport-techlab]
                      [else #f])])
        (if tl-sym
            (if (sc2-unit-requires-techlab? (raw-sc2-tech-node-id n))
                (if (memq tl-sym base) base (append base (list tl-sym)))
                (remq tl-sym base))
            base))
      base))

(begin-for-syntax
  (struct sc2-tech-node-transformer (info ctor-id)
    #:property prop:struct-info (lambda (self) (sc2-tech-node-transformer-info self))
    #:property prop:procedure
    (lambda (self stx)
      (syntax-case stx ()
        [(_ arg ...) #`(#,(sc2-tech-node-transformer-ctor-id self) arg ...)]
        [_ (sc2-tech-node-transformer-ctor-id self)]))))

(define-syntax sc2-tech-node
  (sc2-tech-node-transformer
   (list #'struct:sc2-tech-node
         #'make-sc2-tech-node
         #'sc2-tech-node?
         (list #'sc2-tech-node-unique?
               #'sc2-tech-node-prereqs
               #'sc2-tech-node-producer-slot
               #'sc2-tech-node-build-frames
               #'sc2-tech-node-supply-provided
               #'sc2-tech-node-supply-cost
               #'sc2-tech-node-gas-cost
               #'sc2-tech-node-min-cost
               #'sc2-tech-node-category
               #'sc2-tech-node-kind
               #'sc2-tech-node-race
               #'sc2-tech-node-id)
         (list #f #f #f #f #f #f #f #f #f #f #f #f)
         #t)
   #'make-sc2-tech-node))

(define SC2-TECH-NODES-LIST
  (list
   (sc2-tech-node 'gravitic-drive 'Protoss 'research 'tech-upgrade 100 100 0 0 1280 'robotics-bay '(robotics-bay) #t)
   (sc2-tech-node 'hyperflight-rotors 'Terran 'research 'tech-upgrade 150 150 0 0 2240 'starport-techlab '(starport-techlab) #t)
   (sc2-tech-node 'cyclone-lock-on-damage 'Terran 'research 'tech-upgrade 100 100 0 0 1760 'factory-techlab '(factory-techlab) #t)
   ;; -------------------------------------------------------------------------
   ;; ZERG
   ;; -------------------------------------------------------------------------
   (sc2-tech-node 'hatchery            'Zerg 'expand   'expansion          275   0 0 6 1590 'worker            '()                                 #f)
   (sc2-tech-node 'drone               'Zerg 'train    'worker              50   0 1 0  270 'larva             '()                                 #f)
   (sc2-tech-node 'overlord            'Zerg 'train    'supply             100   0 0 8  400 'larva             '()                                 #f)
   (sc2-tech-node 'extractor           'Zerg 'build    'production-scaling  25   0 0 0  480 'worker            '()                                 #f)
   (sc2-tech-node 'spawning-pool       'Zerg 'build    'production-scaling 200   0 0 0 1040 'worker            '(hatchery)                         #t)
   (sc2-tech-node 'queen               'Zerg 'train    'counter-tech       175   0 2 0  800 'townhall          '(spawning-pool)                    #f)
   (sc2-tech-node 'zergling            'Zerg 'train    'combat-unit         50   0 1 0  380 'larva             '(spawning-pool)                    #f)
   (sc2-tech-node 'spine-crawler       'Zerg 'build    'counter-tech       100   0 0 0  800 'worker            '(spawning-pool)                    #f)
   (sc2-tech-node 'spore-crawler       'Zerg 'build    'counter-tech        75   0 0 0  480 'worker            '(spawning-pool)                    #f)
   (sc2-tech-node 'roach-warren        'Zerg 'build    'production-scaling 150   0 0 0  880 'worker            '(spawning-pool)                    #t)
   (sc2-tech-node 'baneling-nest       'Zerg 'build    'production-scaling 100  50 0 0  960 'worker            '(spawning-pool)                    #t)
   (sc2-tech-node 'evolution-chamber   'Zerg 'build    'production-scaling  75   0 0 0  560 'worker            '(hatchery)                         #t)
   (sc2-tech-node 'roach               'Zerg 'train    'combat-unit         75  25 2 0  430 'larva             '(roach-warren)                     #f)
   (sc2-tech-node 'ravager             'Zerg 'morph    'combat-unit         25  75 1 0  190 'roach             '(roach-warren)                     #f)
   (sc2-tech-node 'baneling            'Zerg 'morph    'combat-unit         25  25 0 0  320 'zergling          '(baneling-nest)                    #f)
   (sc2-tech-node 'lair                'Zerg 'morph    'tech-upgrade       150 100 0 0 1280 'townhall          '(spawning-pool)                    #t)
   (sc2-tech-node 'overseer            'Zerg 'morph    'counter-tech        50  50 0 0  270 'overlord          '(lair)                             #f)
   (sc2-tech-node 'overlord-transport  'Zerg 'morph    'combat-unit         25  25 0 0  270 'overlord          '(lair)                             #f)
   (sc2-tech-node 'hydralisk-den       'Zerg 'build    'counter-tech       100 100 0 0  640 'worker            '(lair)                             #t)
   (sc2-tech-node 'hydralisk           'Zerg 'train    'combat-unit        100  50 2 0  540 'larva             '(hydralisk-den)                    #f)
   (sc2-tech-node 'lurker-den          'Zerg 'build    'counter-tech       100 150 0 0 1288 'worker            '(hydralisk-den lair)               #t)
   (sc2-tech-node 'lurker              'Zerg 'morph    'combat-unit         50 100 1 0  403 'hydralisk         '(lurker-den)                       #f)
   (sc2-tech-node 'infestation-pit     'Zerg 'build    'tech-upgrade       100 100 0 0  800 'worker            '(lair)                             #t)
   (sc2-tech-node 'infestor            'Zerg 'train    'combat-unit        100 150 2 0  670 'larva             '(infestation-pit)                  #f)
   (sc2-tech-node 'hive                'Zerg 'morph    'tech-upgrade       200 150 0 0 1600 'townhall          '(infestation-pit lair)             #t)
   (sc2-tech-node 'viper               'Zerg 'train    'combat-unit        100 200 3 0  640 'larva             '(hive)                             #f)
   (sc2-tech-node 'ultralisk-cavern    'Zerg 'build    'tech-upgrade       150 200 0 0 1040 'worker            '(hive)                             #t)
   (sc2-tech-node 'ultralisk           'Zerg 'train    'combat-unit        275 200 6 0  880 'larva             '(ultralisk-cavern)                 #f)
   (sc2-tech-node 'spire               'Zerg 'build    'tech-upgrade       200 200 0 0 1600 'worker            '(lair)                             #t)
   (sc2-tech-node 'greater-spire       'Zerg 'morph    'tech-upgrade       100 150 0 0 1600 'spire             '(spire hive)                       #t)
   (sc2-tech-node 'mutalisk            'Zerg 'train    'combat-unit        100 100 2 0  540 'larva             '(spire)                            #f)
   (sc2-tech-node 'corruptor           'Zerg 'train    'combat-unit        150 100 2 0  640 'larva             '(spire)                            #f)
   (sc2-tech-node 'brood-lord          'Zerg 'morph    'combat-unit        150 150 2 0  540 'corruptor         '(greater-spire)                    #f)
   (sc2-tech-node 'metabolic-boost     'Zerg 'research 'tech-upgrade       100 100 0 0 1760 'spawning-pool     '(spawning-pool)                    #t)
   (sc2-tech-node 'zergling-attackspeed 'Zerg 'research 'tech-upgrade      200 200 0 0 2080 'spawning-pool     '(spawning-pool hive)               #t)
   (sc2-tech-node 'burrow              'Zerg 'research 'tech-upgrade       100 100 0 0 1600 'townhall          '(hatchery)                         #t)
   (sc2-tech-node 'pneumatized-carapace 'Zerg 'research 'tech-upgrade      100 100 0 0  960 'townhall          '(hatchery)                         #t)
   (sc2-tech-node 'glial-reconstitution 'Zerg 'research 'tech-upgrade      100 100 0 0 1760 'roach-warren      '(roach-warren lair)                #t)
   (sc2-tech-node 'tunneling-claws     'Zerg 'research 'tech-upgrade       100 100 0 0 1760 'roach-warren      '(roach-warren lair)                #t)
   (sc2-tech-node 'centrifical-hooks   'Zerg 'research 'tech-upgrade       150 150 0 0 1760 'baneling-nest     '(baneling-nest lair)               #t)
   (sc2-tech-node 'zerg-melee-weapons-1 'Zerg 'research 'tech-upgrade      100 100 0 0 2560 'evolution-chamber '(evolution-chamber)                #t)
   (sc2-tech-node 'zerg-melee-weapons-2 'Zerg 'research 'tech-upgrade      150 150 0 0 3040 'evolution-chamber '(evolution-chamber lair)           #t)
   (sc2-tech-node 'zerg-melee-weapons-3 'Zerg 'research 'tech-upgrade      200 200 0 0 3520 'evolution-chamber '(evolution-chamber hive)           #t)
   (sc2-tech-node 'zerg-missile-weapons-1 'Zerg 'research 'tech-upgrade    100 100 0 0 2560 'evolution-chamber '(evolution-chamber)                #t)
   (sc2-tech-node 'zerg-missile-weapons-2 'Zerg 'research 'tech-upgrade    150 150 0 0 3040 'evolution-chamber '(evolution-chamber lair)           #t)
   (sc2-tech-node 'zerg-missile-weapons-3 'Zerg 'research 'tech-upgrade    200 200 0 0 3520 'evolution-chamber '(evolution-chamber hive)           #t)
   (sc2-tech-node 'zerg-ground-armor-1 'Zerg 'research 'tech-upgrade       150 150 0 0 2560 'evolution-chamber '(evolution-chamber)                #t)
   (sc2-tech-node 'zerg-ground-armor-2 'Zerg 'research 'tech-upgrade       225 225 0 0 3040 'evolution-chamber '(evolution-chamber lair)           #t)
   (sc2-tech-node 'zerg-ground-armor-3 'Zerg 'research 'tech-upgrade       300 300 0 0 3520 'evolution-chamber '(evolution-chamber hive)           #t)
   (sc2-tech-node 'zerg-flyer-weapons-1 'Zerg 'research 'tech-upgrade      100 100 0 0 2560 'spire             '(spire)                            #t)
   (sc2-tech-node 'zerg-flyer-weapons-2 'Zerg 'research 'tech-upgrade      175 175 0 0 3040 'spire             '(spire lair)                       #t)
   (sc2-tech-node 'zerg-flyer-weapons-3 'Zerg 'research 'tech-upgrade      250 250 0 0 3520 'spire             '(spire hive)                       #t)
   (sc2-tech-node 'zerg-flyer-armor-1   'Zerg 'research 'tech-upgrade      150 150 0 0 2560 'spire             '(spire)                            #t)
   (sc2-tech-node 'zerg-flyer-armor-2   'Zerg 'research 'tech-upgrade      225 225 0 0 3040 'spire             '(spire lair)                       #t)
   (sc2-tech-node 'zerg-flyer-armor-3   'Zerg 'research 'tech-upgrade      300 300 0 0 3520 'spire             '(spire hive)                       #t)
   (sc2-tech-node 'grooved-spines      'Zerg 'research 'tech-upgrade       100 100 0 0 1120 'hydralisk-den     '(hydralisk-den)                    #t)
   (sc2-tech-node 'muscular-augments   'Zerg 'research 'tech-upgrade       100 100 0 0 1120 'hydralisk-den     '(hydralisk-den lair)               #t)
   (sc2-tech-node 'hydralisk-frenzy    'Zerg 'research 'tech-upgrade       100 100 0 0 1440 'hydralisk-den     '(hydralisk-den hive)               #t) ; physics: Hive Lunge/Frenzy upgrade
   (sc2-tech-node 'adaptive-talons     'Zerg 'research 'tech-upgrade       150 150 0 0 1120 'lurker-den        '(lurker-den hive)                  #t)
   (sc2-tech-node 'seismic-spines      'Zerg 'research 'tech-upgrade       150 150 0 0 1280 'lurker-den        '(lurker-den hive)                  #t)
   (sc2-tech-node 'neural-parasite     'Zerg 'research 'tech-upgrade       150 150 0 0 1760 'infestation-pit   '(infestation-pit)                  #t)
   (sc2-tech-node 'chitinous-plating   'Zerg 'research 'tech-upgrade       150 150 0 0 1760 'ultralisk-cavern  '(ultralisk-cavern)                 #t)
   (sc2-tech-node 'anabolic-synthesis  'Zerg 'research 'tech-upgrade       150 150 0 0  960 'ultralisk-cavern  '(ultralisk-cavern hive)            #t)

   ;; -------------------------------------------------------------------------
   ;; TERRAN
   ;; -------------------------------------------------------------------------
   (sc2-tech-node 'command-center      'Terran 'expand   'expansion          400   0 0 15 1600 'worker            '()                                 #f)
   (sc2-tech-node 'scv                 'Terran 'train    'worker              50   0 1  0  270 'townhall          '()                                 #f)
   (sc2-tech-node 'supply-depot        'Terran 'build    'supply             100   0 0  8  480 'worker            '()                                 #f)
   (sc2-tech-node 'refinery            'Terran 'build    'production-scaling  75   0 0  0  480 'worker            '()                                 #f)
   (sc2-tech-node 'barracks            'Terran 'build    'production-scaling 150   0 0  0 1040 'worker            '(supply-depot)                     #f)
   (sc2-tech-node 'orbital-command     'Terran 'morph    'tech-upgrade       150   0 0  0  560 'townhall          '(barracks)                         #f)
   (sc2-tech-node 'planetary-fortress  'Terran 'morph    'counter-tech       150 150 0  0  800 'townhall          '(engineering-bay)                  #f)
   (sc2-tech-node 'barracks-techlab    'Terran 'addon    'production-scaling  50  25 0  0  400 'barracks          '(barracks)                         #f)
   (sc2-tech-node 'barracks-reactor    'Terran 'addon    'production-scaling  50  50 0  0  800 'barracks          '(barracks)                         #f)
   (sc2-tech-node 'marine              'Terran 'train    'combat-unit         50   0 1  0  400 'barracks          '(barracks)                         #f)
   (sc2-tech-node 'marauder            'Terran 'train    'combat-unit        100  25 2  0  480 'barracks          '(barracks barracks-techlab)        #f)
   (sc2-tech-node 'reaper              'Terran 'train    'combat-unit         50  50 1  0  720 'barracks          '(barracks)                         #f)
   (sc2-tech-node 'ghost-academy       'Terran 'build    'tech-upgrade       150  50 0  0  640 'worker            '(barracks)                         #t)
   (sc2-tech-node 'ghost               'Terran 'train    'combat-unit        150 125 2  0  640 'barracks          '(barracks barracks-techlab ghost-academy) #f)
   (sc2-tech-node 'factory             'Terran 'build    'production-scaling 150 100 0  0  960 'worker            '(barracks)                         #t)
   (sc2-tech-node 'factory-techlab     'Terran 'addon    'counter-tech        50  25 0  0  400 'factory           '(factory)                          #t)
   (sc2-tech-node 'factory-reactor     'Terran 'addon    'production-scaling  50  50 0  0  800 'factory           '(factory)                          #f)
   (sc2-tech-node 'hellion             'Terran 'train    'combat-unit        100   0 2  0  480 'factory           '(factory)                          #f)
   (sc2-tech-node 'hellbat             'Terran 'train    'combat-unit        100   0 2  0  480 'factory           '(factory armory)                   #f)
   (sc2-tech-node 'widow-mine          'Terran 'train    'combat-unit         75  25 2  0  450 'factory           '(factory)                          #f)
   (sc2-tech-node 'cyclone             'Terran 'train    'combat-unit        150 100 3  0  720 'factory           '(factory factory-techlab)          #f)
   (sc2-tech-node 'siege-tank          'Terran 'train    'combat-unit        150 125 3  0  720 'factory           '(factory factory-techlab)          #f)
   (sc2-tech-node 'thor                'Terran 'train    'combat-unit        300 200 6  0  960 'factory           '(factory factory-techlab armory)   #f)
   (sc2-tech-node 'starport            'Terran 'build    'production-scaling 150 100 0  0  800 'worker            '(factory)                          #t)
   (sc2-tech-node 'starport-reactor    'Terran 'addon    'production-scaling  50  50 0  0  800 'starport          '(starport)                         #t)
   (sc2-tech-node 'starport-techlab    'Terran 'addon    'production-scaling  50  25 0  0  400 'starport          '(starport)                         #t)
   (sc2-tech-node 'medivac             'Terran 'train    'combat-unit        100 100 2  0  670 'starport          '(starport)                         #f)
   (sc2-tech-node 'viking-fighter      'Terran 'train    'counter-tech       150  75 2  0  670 'starport          '(starport)                         #f)
   (sc2-tech-node 'liberator           'Terran 'train    'combat-unit        150 125 3  0  960 'starport          '(starport)                         #f)
   (sc2-tech-node 'banshee             'Terran 'train    'combat-unit        150 100 3  0  960 'starport          '(starport starport-techlab)        #f)
   (sc2-tech-node 'raven               'Terran 'train    'counter-tech       100 150 2  0  760 'starport          '(starport starport-techlab)        #f)
   (sc2-tech-node 'fusion-core         'Terran 'build    'tech-upgrade       150 150 0  0 1040 'worker            '(starport)                         #t)
   (sc2-tech-node 'battlecruiser       'Terran 'train    'combat-unit        400 300 6  0 1440 'starport          '(starport starport-techlab fusion-core) #f)
   (sc2-tech-node 'engineering-bay     'Terran 'build    'counter-tech       125   0 0  0  560 'worker            '(command-center)                   #t)
   (sc2-tech-node 'bunker              'Terran 'build    'counter-tech       100   0 0  0  640 'worker            '(barracks)                         #f)
   (sc2-tech-node 'missile-turret      'Terran 'build    'counter-tech       100   0 0  0  400 'worker            '(engineering-bay)                  #f)
   (sc2-tech-node 'sensor-tower        'Terran 'build    'counter-tech       100  50 0  0  400 'worker            '(engineering-bay)                  #f) ; physics: Sensor Tower 100M/50G
   (sc2-tech-node 'armory              'Terran 'build    'tech-upgrade       150 100 0  0 1040 'worker            '(factory)                          #t)
   (sc2-tech-node 'stimpack            'Terran 'research 'tech-upgrade       100 100 0  0 2240 'barracks-techlab  '(barracks-techlab)                 #t)
   (sc2-tech-node 'combat-shield       'Terran 'research 'tech-upgrade       100 100 0  0 1760 'barracks-techlab  '(barracks-techlab)                 #t)
   (sc2-tech-node 'concussive-shells   'Terran 'research 'tech-upgrade        50  50 0  0  960 'barracks-techlab  '(barracks-techlab)                 #t)
   (sc2-tech-node 'terran-infantry-weapons-1 'Terran 'research 'tech-upgrade 100 100 0  0 2560 'engineering-bay   '(engineering-bay)                  #t)
   (sc2-tech-node 'terran-infantry-weapons-2 'Terran 'research 'tech-upgrade 175 175 0  0 3040 'engineering-bay   '(engineering-bay armory)           #t)
   (sc2-tech-node 'terran-infantry-weapons-3 'Terran 'research 'tech-upgrade 250 250 0  0 3520 'engineering-bay   '(engineering-bay armory)           #t)
   (sc2-tech-node 'terran-infantry-armor-1   'Terran 'research 'tech-upgrade 100 100 0  0 2560 'engineering-bay   '(engineering-bay)                  #t)
   (sc2-tech-node 'terran-infantry-armor-2   'Terran 'research 'tech-upgrade 175 175 0  0 3040 'engineering-bay   '(engineering-bay armory)           #t)
   (sc2-tech-node 'terran-infantry-armor-3   'Terran 'research 'tech-upgrade 250 250 0  0 3520 'engineering-bay   '(engineering-bay armory)           #t)
   (sc2-tech-node 'terran-vehicle-weapons-1  'Terran 'research 'tech-upgrade 100 100 0  0 2560 'armory            '(armory)                           #t)
   (sc2-tech-node 'terran-vehicle-weapons-2  'Terran 'research 'tech-upgrade 175 175 0  0 3040 'armory            '(armory)                           #t)
   (sc2-tech-node 'terran-vehicle-weapons-3  'Terran 'research 'tech-upgrade 250 250 0  0 3520 'armory            '(armory)                           #t)
   (sc2-tech-node 'terran-ship-weapons-1     'Terran 'research 'tech-upgrade 100 100 0  0 2560 'armory            '(armory)                           #t)
   (sc2-tech-node 'terran-ship-weapons-2     'Terran 'research 'tech-upgrade 175 175 0  0 3040 'armory            '(armory)                           #t)
   (sc2-tech-node 'terran-ship-weapons-3     'Terran 'research 'tech-upgrade 250 250 0  0 3520 'armory            '(armory)                           #t)
   (sc2-tech-node 'terran-vehicle-and-ship-plating-1 'Terran 'research 'tech-upgrade 100 100 0 0 2560 'armory     '(armory)                           #t)
   (sc2-tech-node 'terran-vehicle-and-ship-plating-2 'Terran 'research 'tech-upgrade 175 175 0 0 3040 'armory     '(armory)                           #t)
   (sc2-tech-node 'terran-vehicle-and-ship-plating-3 'Terran 'research 'tech-upgrade 250 250 0 0 3520 'armory     '(armory)                           #t)
   (sc2-tech-node 'infernal-pre-igniter 'Terran 'research 'tech-upgrade      100 100 0  0 1760 'factory-techlab   '(factory-techlab)                  #t)
   (sc2-tech-node 'drilling-claws      'Terran 'research 'tech-upgrade        75  75 0  0 1760 'factory-techlab   '(factory-techlab)                  #t)
   (sc2-tech-node 'smart-servos        'Terran 'research 'tech-upgrade       100 100 0  0 1760 'factory-techlab   '(factory-techlab armory)           #t)
   (sc2-tech-node 'hi-sec-auto-tracking 'Terran 'research 'tech-upgrade      100 100 0  0 1280 'engineering-bay   '(engineering-bay)                  #t)
   (sc2-tech-node 'banshee-cloak       'Terran 'research 'tech-upgrade       100 100 0  0 1760 'starport-techlab  '(starport-techlab)                 #t)
   (sc2-tech-node 'interference-matrix 'Terran 'research 'tech-upgrade        50  50 0  0 1280 'starport-techlab  '(starport-techlab)                 #t)
   (sc2-tech-node 'advanced-ballistics 'Terran 'research 'tech-upgrade       150 150 0  0 1280 'fusion-core       '(fusion-core)                      #t)
   (sc2-tech-node 'weapon-refit        'Terran 'research 'tech-upgrade       150 150 0  0  960 'fusion-core       '(fusion-core)                      #t)
   (sc2-tech-node 'personal-cloaking   'Terran 'research 'tech-upgrade       150 150 0  0 1920 'ghost-academy     '(ghost-academy)                    #t)

   ;; -------------------------------------------------------------------------
   ;; PROTOSS
   ;; -------------------------------------------------------------------------
   (sc2-tech-node 'nexus               'Protoss 'expand   'expansion          400   0 0 15 1600 'worker            '()                                 #f)
   (sc2-tech-node 'probe               'Protoss 'train    'worker              50   0 1  0  270 'townhall          '()                                 #f)
   (sc2-tech-node 'pylon               'Protoss 'build    'supply             100   0 0  8  400 'worker            '()                                 #f)
   (sc2-tech-node 'assimilator         'Protoss 'build    'production-scaling  75   0 0  0  480 'worker            '()                                 #f)
   (sc2-tech-node 'gateway             'Protoss 'build    'production-scaling 150   0 0  0 1040 'worker            '(pylon)                            #f)
   (sc2-tech-node 'cybernetics-core    'Protoss 'build    'production-scaling 150   0 0  0  800 'worker            '(pylon gateway)                    #t)
   (sc2-tech-node 'shield-battery      'Protoss 'build    'counter-tech       100   0 0  0  400 'worker            '(pylon cybernetics-core)           #f)
   (sc2-tech-node 'zealot              'Protoss 'train    'combat-unit        100   0 2  0  600 'gateway           '(gateway)                          #f)
   (sc2-tech-node 'stalker             'Protoss 'train    'combat-unit        125  50 2  0  670 'gateway           '(gateway cybernetics-core)         #f)
   (sc2-tech-node 'sentry              'Protoss 'train    'combat-unit         50 100 2  0  580 'gateway           '(gateway cybernetics-core)         #f)
   (sc2-tech-node 'adept               'Protoss 'train    'combat-unit        100  25 2  0  670 'gateway           '(gateway cybernetics-core)         #f)
   (sc2-tech-node 'robotics-facility   'Protoss 'build    'counter-tech       150 100 0  0 1040 'worker            '(pylon cybernetics-core)           #t)
   (sc2-tech-node 'observer            'Protoss 'train    'counter-tech        25  75 1  0  480 'robotics-facility '(robotics-facility)                #f)
   (sc2-tech-node 'warp-prism          'Protoss 'train    'combat-unit        250   0 2  0  800 'robotics-facility '(robotics-facility)                #f)
   (sc2-tech-node 'immortal            'Protoss 'train    'combat-unit        250 100 4  0  880 'robotics-facility '(robotics-facility)                #f)
   (sc2-tech-node 'robotics-bay        'Protoss 'build    'tech-upgrade       150 150 0  0 1040 'worker            '(pylon robotics-facility)          #t)
   (sc2-tech-node 'colossus            'Protoss 'train    'combat-unit        300 200 6  0 1200 'robotics-facility '(robotics-facility robotics-bay)   #f)
   (sc2-tech-node 'disruptor           'Protoss 'train    'combat-unit        150 150 3  0  800 'robotics-facility '(robotics-facility robotics-bay)   #f)
   (sc2-tech-node 'stargate            'Protoss 'build    'production-scaling 150 150 0  0  960 'worker            '(pylon cybernetics-core)           #t)
   (sc2-tech-node 'phoenix             'Protoss 'train    'counter-tech       150 100 2  0  560 'stargate          '(stargate)                         #f)
   (sc2-tech-node 'oracle              'Protoss 'train    'combat-unit        150 150 3  0  830 'stargate          '(stargate)                         #f)
   (sc2-tech-node 'void-ray            'Protoss 'train    'combat-unit        250 150 4  0  960 'stargate          '(stargate)                         #f)
   (sc2-tech-node 'fleet-beacon        'Protoss 'build    'tech-upgrade       300 200 0  0  960 'worker            '(pylon stargate)                   #t)
   (sc2-tech-node 'carrier             'Protoss 'train    'combat-unit        350 250 6  0 1440 'stargate          '(stargate fleet-beacon)            #f)
   (sc2-tech-node 'tempest             'Protoss 'train    'combat-unit        250 175 4  0  960 'stargate          '(stargate fleet-beacon)            #f)
   (sc2-tech-node 'mothership          'Protoss 'train    'combat-unit        400 400 8  0 1994 'townhall          '(nexus fleet-beacon)               #f) ; physics: Mothership 400M/400G/8sup
   (sc2-tech-node 'twilight-council    'Protoss 'build    'tech-upgrade       150 100 0  0  800 'worker            '(pylon cybernetics-core)           #t)
   (sc2-tech-node 'templar-archive     'Protoss 'build    'tech-upgrade       150 200 0  0  800 'worker            '(pylon twilight-council)           #t)
   (sc2-tech-node 'dark-shrine         'Protoss 'build    'tech-upgrade       150 150 0  0 1600 'worker            '(pylon twilight-council)           #t)
   (sc2-tech-node 'high-templar        'Protoss 'train    'combat-unit         50 150 2  0  880 'gateway           '(gateway templar-archive)          #f)
   (sc2-tech-node 'dark-templar        'Protoss 'train    'combat-unit        125 125 2  0  880 'gateway           '(gateway dark-shrine)              #f)
   (sc2-tech-node 'archon              'Protoss 'morph    'combat-unit          0   0 0  0  270 'high-templar      '(templar-archive)                  #f)
   (sc2-tech-node 'forge               'Protoss 'build    'tech-upgrade       150   0 0  0  720 'worker            '(pylon gateway)                    #t)
   (sc2-tech-node 'photon-cannon       'Protoss 'build    'counter-tech       150   0 0  0  640 'worker            '(pylon forge)                      #f)
   (sc2-tech-node 'warp-gate-research  'Protoss 'research 'tech-upgrade        50  50 0  0 2240 'cybernetics-core  '(cybernetics-core)                 #t)
   (sc2-tech-node 'charge              'Protoss 'research 'tech-upgrade       100 100 0  0 2240 'twilight-council  '(twilight-council)                 #t)
   (sc2-tech-node 'blink               'Protoss 'research 'tech-upgrade       150 150 0  0 2240 'twilight-council  '(twilight-council)                 #t)
   (sc2-tech-node 'resonating-glaives  'Protoss 'research 'tech-upgrade       100 100 0  0 2240 'twilight-council  '(twilight-council)                 #t)
   (sc2-tech-node 'protoss-ground-weapons-1 'Protoss 'research 'tech-upgrade  100 100 0  0 2880 'forge             '(forge)                            #t)
   (sc2-tech-node 'protoss-ground-weapons-2 'Protoss 'research 'tech-upgrade  150 150 0  0 3440 'forge             '(forge twilight-council)           #t)
   (sc2-tech-node 'protoss-ground-weapons-3 'Protoss 'research 'tech-upgrade  200 200 0  0 4000 'forge             '(forge twilight-council)           #t)
   (sc2-tech-node 'protoss-ground-armor-1   'Protoss 'research 'tech-upgrade  100 100 0  0 2880 'forge             '(forge)                            #t)
   (sc2-tech-node 'protoss-ground-armor-2   'Protoss 'research 'tech-upgrade  150 150 0  0 3440 'forge             '(forge twilight-council)           #t)
   (sc2-tech-node 'protoss-ground-armor-3   'Protoss 'research 'tech-upgrade  200 200 0  0 4000 'forge             '(forge twilight-council)           #t)
   (sc2-tech-node 'protoss-shields-1        'Protoss 'research 'tech-upgrade  150 150 0  0 2880 'forge             '(forge)                            #t)
   (sc2-tech-node 'protoss-shields-2        'Protoss 'research 'tech-upgrade  225 225 0  0 3440 'forge             '(forge twilight-council)           #t)
   (sc2-tech-node 'protoss-shields-3        'Protoss 'research 'tech-upgrade  300 300 0  0 4000 'forge             '(forge twilight-council)           #t)
   (sc2-tech-node 'protoss-air-weapons-1    'Protoss 'research 'tech-upgrade  100 100 0  0 2880 'cybernetics-core  '(cybernetics-core)                 #t)
   (sc2-tech-node 'protoss-air-weapons-2    'Protoss 'research 'tech-upgrade  175 175 0  0 3440 'cybernetics-core  '(cybernetics-core fleet-beacon)    #t)
   (sc2-tech-node 'protoss-air-weapons-3    'Protoss 'research 'tech-upgrade  250 250 0  0 4000 'cybernetics-core  '(cybernetics-core fleet-beacon)    #t)
   (sc2-tech-node 'protoss-air-armor-1      'Protoss 'research 'tech-upgrade  150 150 0  0 2880 'cybernetics-core  '(cybernetics-core)                 #t)
   (sc2-tech-node 'protoss-air-armor-2      'Protoss 'research 'tech-upgrade  225 225 0  0 3440 'cybernetics-core  '(cybernetics-core fleet-beacon)    #t)
   (sc2-tech-node 'protoss-air-armor-3      'Protoss 'research 'tech-upgrade  300 300 0  0 4000 'cybernetics-core  '(cybernetics-core fleet-beacon)    #t)
   (sc2-tech-node 'extended-thermal-lance   'Protoss 'research 'tech-upgrade  150 150 0  0 2240 'robotics-bay      '(robotics-bay)                     #t)
   (sc2-tech-node 'gravitic-booster         'Protoss 'research 'tech-upgrade  100 100 0  0 1280 'robotics-bay      '(robotics-bay)                     #t)
   (sc2-tech-node 'psi-storm                'Protoss 'research 'tech-upgrade  200 200 0  0 1760 'templar-archive   '(templar-archive)                  #t)
   (sc2-tech-node 'shadow-strike            'Protoss 'research 'tech-upgrade  100 100 0  0 2240 'dark-shrine       '(dark-shrine)                      #t)
   (sc2-tech-node 'flux-vanes               'Protoss 'research 'tech-upgrade  100 100 0  0 1280 'fleet-beacon      '(fleet-beacon)                     #t)
   (sc2-tech-node 'anion-pulse-crystals     'Protoss 'research 'tech-upgrade  150 150 0  0 1440 'fleet-beacon      '(fleet-beacon)                     #t)))

(define SC2-TECH-GRAPH
  (for/hasheq ([n (in-list SC2-TECH-NODES-LIST)])
    (values (sc2-tech-node-id n) n)))

(define (normalize-brain-sym s) (hash-ref SC2-BRAIN-SYM-NORM-HT s s))
(define (same-brain-sym? a b) (and (symbol? a) (symbol? b) (eq? (normalize-brain-sym a) (normalize-brain-sym b))))

(define (creep-self-sustaining? active-creep-tumors active-bases)
  (define tumors
    (if (real? active-creep-tumors)
        (max 0 (inexact->exact (floor active-creep-tumors)))
        0))
  (define bases
    (if (real? active-bases)
        (max 1 (inexact->exact (floor active-bases)))
        1))
  (>= tumors (min 6 (* 2 bases))))

(define *tech-node-cache* (make-hasheq))

(define (lookup-sc2-tech-node sym)
  (and (symbol? sym)
       (let ([hit (hash-ref *tech-node-cache* sym 'miss)])
         (if (eq? hit 'miss)
             (let ([v (hash-ref SC2-TECH-GRAPH (normalize-brain-sym sym) #f)])
               (hash-set! *tech-node-cache* sym v)
               v)
             hit))))

;; Single-source upgrade researcher slot authority; maps `'warp-gate`/`'warpgate` aliases only here.
(define (sc2-upgrade-researcher-slot upg-sym)
  (define eff-sym
    (if (memq upg-sym '(warp-gate warpgate))
        'warp-gate-research
        upg-sym))
  (define node (lookup-sc2-tech-node eff-sym))
  (and node
       (eq? (sc2-tech-node-kind node) 'research)
       (sc2-tech-node-producer-slot node)))

(define current-ready-bldg-cache (make-parameter #f))
(define current-total-bldg-cache (make-parameter #f))
(define current-unit-count-cache (make-parameter #f))

(define *struct-equiv-syms-cache* (make-hasheq))

(define (cached-struct-equiv-syms sym)
  (or (hash-ref *struct-equiv-syms-cache* sym #f)
      (let ([lst (sc2-structure-equivalent-syms sym #f)])
        (hash-set! *struct-equiv-syms-cache* sym lst)
        lst)))

(define (sum-equiv-bldg-ht ht sym)
  (if (hash? ht)
      (let ([syms (cached-struct-equiv-syms sym)])
        (if (and (pair? syms) (null? (cdr syms)))
            (let ([v (hash-ref ht (car syms) 0)])
              (if (exact-integer? v) v 0))
            (for/sum ([s (in-list syms)])
              (define v (hash-ref ht s 0))
              (if (exact-integer? v) v 0))))
      0))

;; Delegates structure equivalence to `sc2-count-equivalent-structures` with `include-free-addons? = #f`.
(define (bldg-count-equivalent ht sym)
  (if (or (not (hash? ht)) (hash-empty? ht))
      0 ; physics: 0 count on empty building table
      (let ([rc (current-ready-bldg-cache)])
        (cond
          [(and rc (eq? ht (car rc)) (symbol? sym))
           (define cht (cdr rc))
           (or (hash-ref cht sym #f)
               (let ([v (sum-equiv-bldg-ht ht sym)]) (hash-set! cht sym v) v))]
          [else
           (define tc (current-total-bldg-cache))
           (if (and tc (eq? ht (car tc)) (symbol? sym))
               (let ([cht (cdr tc)])
                 (or (hash-ref cht sym #f)
                     (let ([v (sum-equiv-bldg-ht ht sym)]) (hash-set! cht sym v) v)))
               (sum-equiv-bldg-ht ht sym))]))))

;; Counts equivalent unit modes (fighter/assault, tank/sieged, burrowed, phasing, transport).
(define *unit-equiv-syms-cache* (make-hasheq))

(define (cached-unit-equiv-syms sym)
  (or (hash-ref *unit-equiv-syms-cache* sym #f)
      (let ([lst (remove-duplicates (sc2-unit-equivalent-syms sym) eq?)])
        (hash-set! *unit-equiv-syms-cache* sym lst)
        lst)))

(define (unit-count-equivalent-uncached ht sym)
  (if (not (hash? ht))
      0
      (let ([syms (cached-unit-equiv-syms sym)])
        (cond
          [(null? syms) 0]
          [(null? (cdr syms)) (hash-ref ht (car syms) 0)]
          [else (for/sum ([s (in-list syms)]) (hash-ref ht s 0))]))))

(define (unit-count-equivalent ht sym)
  (if (or (not (hash? ht)) (hash-empty? ht))
      0 ; physics: 0 count on empty unit table
      (let ([uc (current-unit-count-cache)])
        (if (and uc (eq? ht (car uc)) (symbol? sym))
            (let ([cht (cdr uc)])
              (or (hash-ref cht sym #f)
                  (let ([v (unit-count-equivalent-uncached ht sym)]) (hash-set! cht sym v) v)))
            (unit-count-equivalent-uncached ht sym)))))

(define (addon-parent-facility sym)
  (case (normalize-brain-sym sym)
    [(barracks-techlab barracks-reactor) 'barracks]
    [(factory-techlab factory-reactor)   'factory]
    [(starport-techlab starport-reactor) 'starport]
    [else #f]))

(define (parent-attached-addon-count parent-fac bldg-counts)
  (case parent-fac
    [(barracks)
     (+ (bldg-count-equivalent bldg-counts 'barracks-techlab)
        (bldg-count-equivalent bldg-counts 'barracks-reactor))]
    [(factory)
     (+ (bldg-count-equivalent bldg-counts 'factory-techlab)
        (bldg-count-equivalent bldg-counts 'factory-reactor))]
    [(starport)
     (+ (bldg-count-equivalent bldg-counts 'starport-techlab)
        (bldg-count-equivalent bldg-counts 'starport-reactor))]
    [else 0]))

(define (terr-free-addons-saturate-all-facilities? total-bldg-counts)
  (define free-addons
    (+ (hash-ref total-bldg-counts 'tech-lab 0)
       (hash-ref total-bldg-counts 'techlab 0)
       (hash-ref total-bldg-counts 'reactor 0)))
  (if (<= free-addons 0)
      #f
      (let ([total-attached-addons
             (+ (parent-attached-addon-count 'barracks total-bldg-counts)
                (parent-attached-addon-count 'factory total-bldg-counts)
                (parent-attached-addon-count 'starport total-bldg-counts))]
            [total-terr-facilities
             (+ (bldg-count-equivalent total-bldg-counts 'barracks)
                (bldg-count-equivalent total-bldg-counts 'factory)
                (bldg-count-equivalent total-bldg-counts 'starport))])
        (and (> total-terr-facilities 0)
             (>= (+ free-addons total-attached-addons) total-terr-facilities)))))

;; Returns #f for non-addons, or 'ready-slot-free / 'parent-in-progress / 'needs-new-parent.
(define (addon-parent-slot-state sym ready-bldg-counts total-bldg-counts)
  (define parent-fac (addon-parent-facility sym))
  (cond
    [(not parent-fac) #f]
    [(terr-free-addons-saturate-all-facilities? total-bldg-counts) 'needs-new-parent]
    [else
     (define ready-facs (bldg-count-equivalent ready-bldg-counts parent-fac))
     (define total-facs (bldg-count-equivalent total-bldg-counts parent-fac))
     (define fac-addons (parent-attached-addon-count parent-fac total-bldg-counts))
     (cond
       [(> ready-facs fac-addons) 'ready-slot-free]
       [(> total-facs fac-addons) 'parent-in-progress]
       [else 'needs-new-parent])]))

;; Checks whether all ready parent facilities for `sym` already have attached add-ons.
(define (facility-addon-slot-occupied? sym ready-bldg-counts total-bldg-counts
                                       #:min-ready-floor [min-ready-floor 0])
  (define parent-fac (addon-parent-facility sym))
  (cond
    [(not parent-fac) #f]
    [else
     (define ready-facs (bldg-count-equivalent ready-bldg-counts parent-fac))
     (define fac-addons (parent-attached-addon-count parent-fac total-bldg-counts))
     (or (>= fac-addons (max min-ready-floor ready-facs))
         (terr-free-addons-saturate-all-facilities? total-bldg-counts))]))

;; Distinguishes genuine anti-air/detection/static-defense responses under attack from non-defensive tech.
(define (is-aa-or-detection-answer? sym requires-anti-air? requires-detection?)
  (define csym (normalize-brain-sym sym))
  (or (memq csym '(spine-crawler bunker shield-battery planetary-fortress))
      (and requires-anti-air?
           (memq csym '(queen spore-crawler lair hydralisk-den hydralisk spire corruptor mutalisk
                        marine missile-turret engineering-bay viking-fighter starport thor cyclone
                        stalker blink cybernetics-core photon-cannon stargate fleet-beacon phoenix void-ray tempest carrier)))
      (and requires-detection?
           (memq csym '(spore-crawler overseer lair
                        missile-turret engineering-bay orbital-command raven starport starport-techlab
                        observer robotics-facility photon-cannon forge)))))

(define (single-prereq-ready? ready-bldg-counts prereq-sym)
  (or (not prereq-sym)
      (> (bldg-count-equivalent ready-bldg-counts prereq-sym) 0)))

(define UNIT-MORPH-SOURCE-SLOTS
  '(zergling hydralisk roach corruptor overlord high-templar))

;; Plain morph-source unit count so `'overlord-transport` never masks or satisfies `'overlord` morph capacity.
(define (morph-source-unit-count unit-counts slot-sym)
  (if (eq? slot-sym 'overlord)
      (hash-ref unit-counts 'overlord 0)
      (unit-count-equivalent unit-counts slot-sym)))

;; Goal count accessor: keeps `'overlord-transport` separate from plain Overlords.
(define (unit-count-for-goal unit-counts sym)
  (define csym (normalize-brain-sym sym))
  (if (eq? csym 'overlord-transport)
      (+ (hash-ref unit-counts 'overlord-transport 0)
         (hash-ref unit-counts 'transport-overlord-cocoon 0)
         (hash-ref unit-counts 'overlord-transport-cocoon 0)
         (hash-ref unit-counts 'dropperlord 0))
      (unit-count-equivalent unit-counts sym)))

(define (unit-morph-slot-ready? slot-sym unit-counts [used-counts #f])
  (define needed (if (eq? slot-sym 'high-templar) 2 1))
  (define avail
    (- (morph-source-unit-count unit-counts slot-sym)
       (if used-counts (hash-ref used-counts slot-sym 0) 0)))
  (>= avail needed))

(define (sc2-tech-prereqs-ready? sym ready-bldg-counts [unit-counts (hash)])
  (define node (lookup-sc2-tech-node sym))
  (cond
    [(not node) #t]
    [else
     (define csym (sc2-tech-node-id node))
     (define prereqs-ok?
       (for/and ([p (in-list (sc2-tech-node-prereqs node))])
         (single-prereq-ready? ready-bldg-counts p)))
     (define morph-source-ok?
       (case (sc2-tech-node-kind node)
         [(morph)
          (define pslot (sc2-tech-node-producer-slot node))
          (cond
            [(eq? pslot 'townhall)
             (case csym
               [(lair) (> (hash-ref ready-bldg-counts 'hatchery 0) 0)]
               [(hive) (> (hash-ref ready-bldg-counts 'lair 0) 0)]
               [(orbital-command planetary-fortress)
                (> (+ (hash-ref ready-bldg-counts 'command-center 0)
                      (hash-ref ready-bldg-counts 'command-center-flying 0))
                   0)]
               [else (> (bldg-count-equivalent ready-bldg-counts 'hatchery) 0)])]
            [(eq? pslot 'spire)
             (> (hash-ref ready-bldg-counts 'spire 0) 0)]
            [(eq? csym 'archon)
             (>= (unit-count-equivalent unit-counts 'high-templar) 2)]
            [else
             (> (morph-source-unit-count unit-counts pslot) 0)])]
         [else #t]))
     (and prereqs-ok? morph-source-ok?)]))

(define (sc2-tech-already-satisfied? sym total-bldg-counts researched-upgs pending-upgs [target-count 1])
  (define node (lookup-sc2-tech-node sym))
  (cond
    [(not node) #f]
    [(eq? (sc2-tech-node-kind node) 'research)
     (define csym (sc2-tech-node-id node))
     (or (not (not (memq sym researched-upgs)))
         (not (not (memq sym pending-upgs)))
         (has-upgrade-sym? csym researched-upgs)
         (has-upgrade-sym? csym pending-upgs))]
    [(sc2-tech-node-unique? node)
     (>= (bldg-count-equivalent total-bldg-counts (sc2-tech-node-id node))
         (max 1 target-count))]
    [else #f]))

;; Walks SC2-TECH-GRAPH recursively to return ordered missing prerequisites (root -> immediate).
(define (resolve-missing-prereq-chain sym ready-bldg-counts total-bldg-counts
                                     [visited '()]
                                     #:expand-occupied-addons? [expand-occupied-addons? #t])
  (define csym (normalize-brain-sym sym))
  (define node (lookup-sc2-tech-node csym))
  (cond
    [(or (not node) (memq csym visited)) '()]
    [else
     (define next-vis (cons csym visited))
     (remove-duplicates
      (apply append
             (for/list ([p (in-list (sc2-tech-node-prereqs node))])
               (cond
                 [(and expand-occupied-addons?
                       (eq? p (addon-parent-facility csym))
                       (= (bldg-count-equivalent total-bldg-counts csym) 0))
                  ;; Missing Terran add-on needs an open parent slot; surface parent if all slots are full.
                  (case (addon-parent-slot-state csym ready-bldg-counts total-bldg-counts)
                    [(ready-slot-free) '()]
                    [(parent-in-progress)
                     (resolve-missing-prereq-chain p ready-bldg-counts total-bldg-counts next-vis
                                                   #:expand-occupied-addons? expand-occupied-addons?)]
                    [else
                     (append (resolve-missing-prereq-chain p ready-bldg-counts total-bldg-counts next-vis
                                                           #:expand-occupied-addons? expand-occupied-addons?)
                             (list p))])]
                 [(single-prereq-ready? ready-bldg-counts p)
                  '()]
                 [(> (bldg-count-equivalent total-bldg-counts p) 0)
                  ;; Prereq already building/morphing; wait unless it has a broken upstream prereq.
                  (resolve-missing-prereq-chain p ready-bldg-counts total-bldg-counts next-vis
                                                #:expand-occupied-addons? expand-occupied-addons?)]
                 [else
                  ;; Prerequisite is completely missing (never built or destroyed by Chaos Monkey)!
                  (append (resolve-missing-prereq-chain p ready-bldg-counts total-bldg-counts next-vis
                                                        #:expand-occupied-addons? expand-occupied-addons?)
                          (list p))])))
      eq?)]))

(define LATE-TECH-SPECULATIVE-STRUCTS
  '(armory ghost-academy fusion-core fleet-beacon robotics-bay templar-archive dark-shrine
    lair hive infestation-pit spire greater-spire hydralisk-den lurker-den ultralisk-cavern))

;; Returns #t when `sym` either is or requires building an unbuilt late-tech structure.
(define (speculative-late-tech-unit-deferred? sym ready-bldg-counts total-bldg-counts)
  (define nsym (normalize-brain-sym sym))
  (or (and (memq nsym LATE-TECH-SPECULATIVE-STRUCTS)
           (= (bldg-count-equivalent total-bldg-counts nsym) 0))
      (ormap (lambda (req)
               (and (memq (normalize-brain-sym req) LATE-TECH-SPECULATIVE-STRUCTS)
                    (= (bldg-count-equivalent total-bldg-counts req) 0)))
             (resolve-missing-prereq-chain nsym ready-bldg-counts total-bldg-counts))))

;; =============================================================================
;; 1B. W15-P0-1: 3-Tier Flexible T3 Authorization & Post-T3 Expand Coupling
;; =============================================================================
;; Replaces the rigid 3-base `t3-foundation-ready?` wall with:
;;   - Tier A: Explicit plan-intent exemption (active BO / post-bo-goals / strategic
;;             commitment targeting a T3 rush or its payoff unit) + post-T3 expand coupling
;;   - Tier B: Continuous opportunity-cost / throughput gate (3-base 44W/22A OR saturated
;;             2-base 38W, >=3 gas bldgs or >=250G, core prod ready, army >= max(16, 0.70*believed-opp))
;;   - Tier C: Emergency counter overrides (DAG prereq repair, capital-air, anti-caster Ghost)
(define T3-TECH-STRUCT-SYMS
  '(ghost-academy fusion-core templar-archive templar-archives
    fleet-beacon ultralisk-cavern greater-spire dark-shrine))

(define T3-CANONICAL-STRUCT-SYMS
  '(ghost-academy fusion-core templar-archive
    fleet-beacon ultralisk-cavern greater-spire dark-shrine))

(define (t3-struct-payoff-syms sym)
  (case (normalize-brain-sym sym)
    [(ghost-academy)    '(ghost-academy ghost personal-cloaking)]
    [(fusion-core)      '(fusion-core battlecruiser advanced-ballistics weapon-refit)]
    [(templar-archive)  '(templar-archive templar-archives high-templar archon psi-storm)]
    [(fleet-beacon)     '(fleet-beacon carrier tempest mothership anion-pulse-crystals)]
    [(dark-shrine)      '(dark-shrine dark-templar shadow-stride)]
    [(ultralisk-cavern) '(ultralisk-cavern ultralisk chitinous-plating anabolic-synthesis)]
    [(greater-spire)    '(greater-spire brood-lord)]
    [else               '()]))

(define (t3-locked-path->struct path-sym)
  (case path-sym
    [(terran-ghost-academy-late)   'ghost-academy]
    [(terran-fusion-battlecruiser) 'fusion-core]
    [(protoss-templar-archive-archon) 'templar-archive]
    [(protoss-dark-shrine-dt)      'dark-shrine]
    [(protoss-fleet-beacon-carrier) 'fleet-beacon]
    [(zerg-ultralisk-cavern)       'ultralisk-cavern]
    [(zerg-greater-spire-broodlord) 'greater-spire]
    [else #f]))

(define (extract-believed-opp-army-supply raw-mirror-signals)
  (if (hash? raw-mirror-signals)
      (max 0.0 (exact->inexact (hash-ref raw-mirror-signals 'believed-enemy-army-supply 0)))
      0.0))

(define (extract-explicit-t3-target-syms ht)
  (if (not (hash? ht))
      '()
      (for/fold ([acc '()]) ([k (in-list '(strategic-t3-target explicit-t3-targets
                                           bo-t3-rush-target t3-tech-rush-targets))])
        (define v (hash-ref ht k #f))
        (cond
          [(symbol? v) (cons (normalize-brain-sym v) acc)]
          [(list? v) (append (map normalize-brain-sym (filter symbol? v)) acc)]
          [else acc]))))

(define (t3-core-production-ready? race ready-bldg-counts total-bldg-counts)
  (case race
    [(Terran)
     (and (>= (bldg-count-equivalent total-bldg-counts 'barracks) 2)
          (or (>= (bldg-count-equivalent total-bldg-counts 'factory) 1)
              (>= (bldg-count-equivalent total-bldg-counts 'starport) 1)))]
    [(Protoss)
     (and (>= (+ (bldg-count-equivalent total-bldg-counts 'gateway)
                 (bldg-count-equivalent total-bldg-counts 'warp-gate))
              3)
          (or (> (bldg-count-equivalent total-bldg-counts 'robotics-facility) 0)
              (> (bldg-count-equivalent total-bldg-counts 'twilight-council) 0)
              (> (bldg-count-equivalent total-bldg-counts 'stargate) 0)))]
    [(Zerg)
     (and (> (bldg-count-equivalent ready-bldg-counts 'spawning-pool) 0)
          (>= (bldg-count-equivalent total-bldg-counts 'hatchery) 2)
          (or (> (bldg-count-equivalent total-bldg-counts 'lair) 0)
              (> (bldg-count-equivalent total-bldg-counts 'hive) 0)))]
    [else #f]))

;; True when strategic T3 commitment, 2+ base locked T3 path, or early T3 BO step targets `sym`.
(define (t3-explicit-rush-intent-matches? sym steps-so-far post-bo-goals raw-mirror-signals
                                          effective-phase-supply workers [active-bases 2])
  (define nsym (normalize-brain-sym sym))
  (define payoffs (t3-struct-payoff-syms nsym))
  (and (pair? payoffs)
       (>= workers 14)
       (or
        ;; 1. Explicit strategic T3 target / commitment in mirror-signals or post-bo-goals (1- or 2-base rush)
        (ormap (lambda (s) (and (memq s payoffs) #t))
               (append (extract-explicit-t3-target-syms raw-mirror-signals)
                       (extract-explicit-t3-target-syms post-bo-goals)))
        ;; 2. Locked tech-tree strategic path targeting this T3 node (requires >= 2 bases).
        (and (>= active-bases 2)
             (let ([lp1 (and (hash? post-bo-goals) (hash-ref post-bo-goals 'locked-path #f))]
                   [lp2 (and (hash? raw-mirror-signals) (hash-ref raw-mirror-signals 'locked-path #f))])
               (or (eq? (t3-locked-path->struct lp1) nsym)
                   (eq? (t3-locked-path->struct lp2) nsym))))
        ;; 3. Explicit 1-/2-base T3 rush BO step (min-sup <= 50 or target-sec <= 270s)
        (ormap (lambda (g)
                 (and (pro-bo-goal? g)
                      (let ([gsym (normalize-brain-sym (pro-bo-goal-target-sym g))]
                            [msup (pro-bo-goal-min-supply g)]
                            [tsec (exact->inexact (pro-bo-goal-target-sec g))])
                        (and (memq gsym payoffs)
                             (>= effective-phase-supply msup)
                             (or (<= msup 50) (and (> tsec 0.0) (<= tsec 270.0)))))))
               steps-so-far))))

(define (t3-plan-intent-matches? sym steps-so-far post-bo-goals raw-mirror-signals
                                 effective-phase-supply workers active-bases)
  (define nsym (normalize-brain-sym sym))
  (define payoffs (t3-struct-payoff-syms nsym))
  (and (pair? payoffs)
       (>= workers 14)
       (or
        (t3-explicit-rush-intent-matches? nsym steps-so-far post-bo-goals raw-mirror-signals
                                          effective-phase-supply workers active-bases)
        (ormap (lambda (g)
                 (and (pro-bo-goal? g)
                      (let ([gsym (normalize-brain-sym (pro-bo-goal-target-sym g))]
                            [msup (pro-bo-goal-min-supply g)])
                        (and (memq gsym payoffs)
                             (> msup 50)
                             (>= effective-phase-supply msup)
                             (>= workers 34)
                             (>= active-bases 2)))))
               steps-so-far))))

(define (t3-authorization-tier sym
                               #:race race
                               #:enemy-race [enemy-race 'Unknown]
                               #:active-bases active-bases
                               #:workers workers
                               #:army-supply army-supply
                               #:gas [gas 0]
                               #:total-gas-bldgs [total-gas-bldgs 0]
                               #:believed-opp-army [believed-opp-army 0.0]
                               #:ready-bldg-counts [ready-bldg-counts (hasheq)]
                               #:total-bldg-counts [total-bldg-counts (hasheq)]
                               #:enemy-unit-counts [enemy-u-counts (hasheq)]
                               #:steps-so-far [steps-so-far '()]
                               #:post-bo-goals [post-bo-goals (hasheq)]
                               #:mirror-signals [raw-mirror-signals #f]
                               #:effective-phase-supply [effective-phase-supply 0]
                               #:under-attack? [under-attack? #f]
                               #:enemy-threat-supply [enemy-threat-supply 0]
                               #:under-early-rush-crisis? [under-early-rush-crisis? #f]
                               #:crisis-defer? [crisis-defer? #f]
                               #:enemy-cap-air? [enemy-cap-air? #f]
                               #:opp-cap-air-override? [opp-cap-air-override? #f]
                               #:repaired-prereq? [repaired-prereq? #f])
  (define nsym (normalize-brain-sym sym))
  (cond
    [(not (memq nsym T3-TECH-STRUCT-SYMS)) 'non-t3]
    ;; Tier C: Emergency Counter Overrides & Broken-Tech DAG Repair
    [(or repaired-prereq?
         (and (memq nsym '(fleet-beacon greater-spire fusion-core))
              (or enemy-cap-air? opp-cap-air-override?))
         (and (eq? nsym 'greater-spire)
              (eq? race 'Zerg)
              (>= active-bases 3) ; pro-data: >=3 active bases Zerg T3 economy
              (>= (+ (unit-count-equivalent enemy-u-counts 'siege-tank)
                     (unit-count-equivalent enemy-u-counts 'siege-tank-sieged))
                  4)) ; pro-data: >=4 enemy Siege Tanks authorize Greater Spire
         (and (eq? nsym 'templar-archive) (eq? race 'Protoss) (>= active-bases 2) ; pro-data: 2+ base anti-sustain Templar Archive
              (enemy-sustained-bio-caster-ground? enemy-u-counts))
         (and (eq? nsym 'ghost-academy)
              (eq? race 'Terran)
              (or (enemy-high-sustain-ground-mass? enemy-u-counts)
                  (and (>= active-bases 2) ; pro-data: 2+ base standard Ghost Academy counter gate
                       (if (eq? enemy-race 'Zerg)
                           (and (>= army-supply 40) ; pro-data: >=40 army TvZ T3 Ghost timing
                                (or (> (unit-count-equivalent enemy-u-counts 'infestor) 0)
                                    (> (unit-count-equivalent enemy-u-counts 'viper) 0)
                                    (> (unit-count-equivalent enemy-u-counts 'ultralisk) 0)
                                    (> (unit-count-equivalent enemy-u-counts 'brood-lord) 0)))
                           (or (and (>= army-supply 20) (>= active-bases 3) (terran-enemy-needs-ghost? enemy-u-counts)) ; pro-data: 3b/20a Ghost gate
                               (and (>= army-supply 12) ; pro-data: >=12 army emergency anti-HT/Archon Ghost
                                    (>= (+ (unit-count-equivalent enemy-u-counts 'high-templar)
                                           (unit-count-equivalent enemy-u-counts 'archon)) 2)))))))) ; pro-data: >=2 HT/Archon EMP trigger
     'tier-c-counter-override]
    ;; Survival / Crisis Guard blocks non-counter T3 tech (Tier A & Tier B)
    [(or under-early-rush-crisis?
         crisis-defer?
         (and under-attack? (< army-supply (+ enemy-threat-supply 4))))
     #f]
    ;; Tier A: Explicit Plan-Intent Exemption (1-/2-base BC/DT/Storm/SkyToss timings & active BO steps)
    [(t3-plan-intent-matches? nsym steps-so-far post-bo-goals raw-mirror-signals
                              effective-phase-supply workers active-bases)
     'tier-a-plan-intent]
    ;; Tier B1: Standard 3-Base Foundation (including worker-trimmed maxed endgame)
    [(and (>= active-bases 3)
          (or (>= workers 44) (>= effective-phase-supply SC2-ENDGAME-ORTHO-HINT-MIN-SUPPLY)) ; pro-data: 3-base foundation or post-maxout worker-trimmed T3 unlock
          (>= army-supply 22))
     'tier-b-3base-foundation]
    ;; Tier B2: Saturated 2-Base Gas-Throughput Opportunity-Cost Gate
    [(and (>= active-bases 2)
          (>= workers 38)
          (or (>= total-gas-bldgs 3) (>= gas 250))
          (t3-core-production-ready? race ready-bldg-counts total-bldg-counts)
          (>= (exact->inexact army-supply)
              (max 16.0 (* 0.70 (exact->inexact believed-opp-army)))))
     'tier-b-2base-saturated]
    [else #f]))

(define (t3-tech-authorized? sym
                             #:race race
                             #:enemy-race [enemy-race 'Unknown]
                             #:active-bases active-bases
                             #:workers workers
                             #:army-supply army-supply
                             #:gas [gas 0]
                             #:total-gas-bldgs [total-gas-bldgs 0]
                             #:believed-opp-army [believed-opp-army 0.0]
                             #:ready-bldg-counts [ready-bldg-counts (hasheq)]
                             #:total-bldg-counts [total-bldg-counts (hasheq)]
                             #:enemy-unit-counts [enemy-u-counts (hasheq)]
                             #:steps-so-far [steps-so-far '()]
                             #:post-bo-goals [post-bo-goals (hasheq)]
                             #:mirror-signals [raw-mirror-signals #f]
                             #:effective-phase-supply [effective-phase-supply 0]
                             #:under-attack? [under-attack? #f]
                             #:enemy-threat-supply [enemy-threat-supply 0]
                             #:under-early-rush-crisis? [under-early-rush-crisis? #f]
                             #:crisis-defer? [crisis-defer? #f]
                             #:enemy-cap-air? [enemy-cap-air? #f]
                             #:opp-cap-air-override? [opp-cap-air-override? #f]
                             #:repaired-prereq? [repaired-prereq? #f])
  (not (not (t3-authorization-tier
             sym
             #:race race #:enemy-race enemy-race
             #:active-bases active-bases #:workers workers
             #:army-supply army-supply #:gas gas
             #:total-gas-bldgs total-gas-bldgs
             #:believed-opp-army believed-opp-army
             #:ready-bldg-counts ready-bldg-counts
             #:total-bldg-counts total-bldg-counts
             #:enemy-unit-counts enemy-u-counts
             #:steps-so-far steps-so-far
             #:post-bo-goals post-bo-goals
             #:mirror-signals raw-mirror-signals
             #:effective-phase-supply effective-phase-supply
             #:under-attack? under-attack?
             #:enemy-threat-supply enemy-threat-supply
             #:under-early-rush-crisis? under-early-rush-crisis?
             #:crisis-defer? crisis-defer?
             #:enemy-cap-air? enemy-cap-air?
             #:opp-cap-air-override? opp-cap-air-override?
             #:repaired-prereq? repaired-prereq?))))

;; Exclude in-progress TownHall morphs (`orbital-command`/`planetary-fortress`/`lair`/`hive`) from double-counting bases.
(define (count-effective-townhalls race active-bases ready-bldg-counts total-bldg-counts)
  (define (rc sym) (if (hash? ready-bldg-counts) (hash-ref ready-bldg-counts sym 0) 0))
  (define (tc sym) (if (hash? total-bldg-counts) (hash-ref total-bldg-counts sym 0) 0))
  (case race
    [(Terran)
     (define raw (bldg-count-equivalent total-bldg-counts 'command-center))
     (define morph-oc (max 0 (- (tc 'orbital-command) (rc 'orbital-command))))
     (define morph-pf (max 0 (- (tc 'planetary-fortress) (rc 'planetary-fortress))))
     (define cc-src (+ (tc 'command-center) (tc 'command-center-flying)))
     (max active-bases (- raw (min (+ morph-oc morph-pf) cc-src)))]
    [(Zerg)
     (define raw (bldg-count-equivalent total-bldg-counts 'hatchery))
     (define morph-lair (max 0 (- (tc 'lair) (rc 'lair))))
     (define morph-hive (max 0 (- (tc 'hive) (rc 'hive))))
     (define dedup (+ (min morph-lair (tc 'hatchery))
                      (min morph-hive (tc 'lair))))
     (max active-bases (- raw dedup))]
    [else
     (max active-bases (bldg-count-equivalent total-bldg-counts 'nexus))]))

;; Detect true 0-TownHall destruction from raw building counts + `open-facility-slots` (since `active-bases` clamps to 1).
(define (zero-townhall-destroyed-state? race workers ready-bldg-counts total-bldg-counts open-facility-slots)
  (define th-sym (case race [(Zerg) 'hatchery] [(Terran) 'command-center] [else 'nexus]))
  (and (>= workers 1)
       (hash? open-facility-slots)
       (= (bldg-count-equivalent total-bldg-counts th-sym) 0)
       (= (bldg-count-equivalent ready-bldg-counts th-sym) 0)
       (= (hash-ref open-facility-slots 'townhall 0) 0)
       (or (not (eq? race 'Zerg))
           (= (hash-ref open-facility-slots 'larva 0) 0))))

(define (has-started-t3-tech-struct? race total-bldg-counts)
  (define syms
    (case race
      [(Terran)  '(fusion-core ghost-academy)]
      [(Protoss) '(templar-archive dark-shrine fleet-beacon)]
      [(Zerg)    '(ultralisk-cavern greater-spire)]
      [else      '()]))
  (ormap (lambda (s) (> (bldg-count-equivalent total-bldg-counts s) 0)) syms))

(define (post-t3-tech-expand-due? race active-bases total-townhalls-incl-pending workers
                                  army-supply enemy-threat-supply total-bldg-counts
                                  #:under-attack? [under-attack? #f]
                                  #:under-early-rush-crisis? [under-early-rush-crisis? #f]
                                  #:early-rush-override? [early-rush-override? #f]
                                  #:crisis-defer? [crisis-defer? #f]
                                  #:supply-preempt-now? [supply-preempt-now? #f]
                                  #:natural-blocked? [ws-natural-blocked? #f])
  (and (has-started-t3-tech-struct? race total-bldg-counts)
       (<= active-bases 2)
       (= total-townhalls-incl-pending active-bases)
       (< total-townhalls-incl-pending 3)
       (not under-attack?)
       (not under-early-rush-crisis?)
       (not early-rush-override?)
       (not crisis-defer?)
       (not supply-preempt-now?)
       (or (not ws-natural-blocked?) (eq? race 'Zerg))
       (<= enemy-threat-supply 0)
       (or (= active-bases 1)
           (>= army-supply (if (eq? race 'Terran) 14 12)))
       (>= workers (if (= active-bases 1) 16 30))))

;; Scans existing structures/units/upgrades and active BO goals for broken tech-tree prerequisites.
(define *tech-build-node-ids-by-race*
  (for/hasheq ([r (in-list '(Zerg Terran Protoss))])
    (values r
            (for/list ([n (in-list SC2-TECH-NODES-LIST)]
                       #:when (and (eq? (sc2-tech-node-race n) r)
                                   (memq (sc2-tech-node-kind n) '(build expand morph addon))))
              (sc2-tech-node-id n)))))

(define (find-all-broken-tech-dependencies race ready-bldg-counts total-bldg-counts
                                           #:active-goals [active-goals '()])
  (define r-sym
    (case race
      [(Zerg zerg ZvZ ZvT ZvP) 'Zerg]
      [(Terran terran TvZ TvT TvP) 'Terran]
      [else 'Protoss]))
  (define (compute)
    ;; 1. Check any structure currently owned by the player whose upstream prerequisite was destroyed
    (define race-node-ids (hash-ref *tech-build-node-ids-by-race* r-sym '()))
    (define owned-syms
      (for/list ([nid (in-list race-node-ids)]
                 #:when (> (bldg-count-equivalent total-bldg-counts nid) 0))
        nid))
    ;; 2. Check all active build-order goal symbols
    (define goal-syms
      (for/fold ([acc '()] #:result (reverse acc)) ([g (in-list active-goals)])
        (cond
          [(pro-bo-goal? g) (cons (pro-bo-goal-target-sym g) acc)]
          [(symbol? g) (cons g acc)]
          [else acc])))
    (remove-duplicates
     (apply append
            (for/list ([sym (in-list (append owned-syms goal-syms))])
              (resolve-missing-prereq-chain sym ready-bldg-counts total-bldg-counts
                                            #:expand-occupied-addons? #f)))
     eq?))
  (if (and (current-ready-bldg-cache) (current-total-bldg-cache))
      (compute)
      (parameterize ([current-ready-bldg-cache (cons ready-bldg-counts (make-hasheq))]
                     [current-total-bldg-cache (cons total-bldg-counts (make-hasheq))])
        (compute))))

;; =============================================================================
;; 2. Decoupled Macro World State & Priority Macro Brain
;; =============================================================================

(struct macro-world-state
  (race                  ;; 'Zerg | 'Terran | 'Protoss
   enemy-race            ;; 'Zerg | 'Terran | 'Protoss | 'Unknown
   frame                 ;; exact nonnegative integer
   minerals              ;; exact nonnegative integer
   gas                   ;; exact nonnegative integer
   supply-used           ;; exact nonnegative integer
   supply-cap            ;; exact nonnegative integer
   supply-left           ;; exact integer (can be <= 0 when supply-blocked after Chaos Monkey deletion)
   pending-supply        ;; exact nonnegative integer (number of in-progress supply providers)
   workers               ;; exact nonnegative integer
   active-bases          ;; exact nonnegative integer
   gas-harvesters        ;; exact nonnegative integer or #f (when unknown in synthetic states)
   mineral-harvesters    ;; exact nonnegative integer or #f (when unknown in synthetic states)
   ready-building-counts ;; immutable hash: symbol -> count
   total-building-counts ;; immutable hash: symbol -> count (ready + in-progress + pending)
   unit-counts           ;; immutable hash: symbol -> count (alive + in-progress)
   researched-upgrades   ;; list of symbols
   pending-upgrades      ;; list of symbols
   open-facility-slots   ;; immutable hash: slot-symbol -> count (or #f for unconstrained synthetic mode)
   army-supply           ;; exact nonnegative integer
   enemy-threat-supply   ;; exact nonnegative integer
   under-attack?         ;; boolean
   requires-anti-air?    ;; boolean
   requires-detection?   ;; boolean
   supply-at-risk?       ;; boolean
   peak-supply-reached   ;; exact nonnegative integer (watermark so unit deaths don't regress tech phase)
   base-x                ;; flonum
   base-y                ;; flonum
   nat-x                 ;; flonum
   nat-y                 ;; flonum
   third-x               ;; flonum
   third-y)              ;; flonum
  #:transparent)

(struct macro-brain-decision
  (scheduled-actions     ;; list of action s-expressions approved for immediate execution
   scheduled-ids         ;; list of candidate symbols approved for immediate execution
   saving-for            ;; symbol of top escrowed candidate or 'none
   reserved-min-floor    ;; exact nonnegative integer
   reserved-gas-floor    ;; exact nonnegative integer
   reserved-slots        ;; list of facility slot symbols reserved by escrowed higher-priority items
   bo-active-goal        ;; pro-bo-goal or #f
   repaired-prereqs      ;; list of missing prerequisite symbols promoted by DAG self-healing
   priority-schedule     ;; priority-schedule-result from econ-ledger
   log-line)             ;; formatted [SCBOT_PRIORITY] string
  #:transparent)

(define macro-world-state-enemy-units-table (make-weak-hasheq))
(define macro-world-state-enemy-buildings-table (make-weak-hasheq))
(define macro-world-state-mirror-signals-table (make-weak-hasheq))
(define macro-world-state-depleting-bases-table (make-weak-hasheq))
(define macro-world-state-natural-blocked-table (make-weak-hasheq))
(define macro-world-state-enemy-wall-open-table (make-weak-hasheq))
(define macro-world-state-enemy-wall-assessment-table (make-weak-hasheq))
(define macro-world-state-total-adepts-produced-table (make-weak-hasheq))
(define macro-world-state-total-zerglings-produced-table (make-weak-hasheq))

(define (macro-world-state-enemy-unit-counts ws)
  (and (macro-world-state? ws)
       (hash-ref macro-world-state-enemy-units-table ws #f)))

(define (macro-world-state-enemy-building-counts ws)
  (and (macro-world-state? ws)
       (hash-ref macro-world-state-enemy-buildings-table ws #f)))

(define (macro-world-state-mirror-signals ws)
  (if (macro-world-state? ws)
      (hash-ref macro-world-state-mirror-signals-table ws #f)
      #f))

(define (macro-world-state-depleting-bases ws)
  (if (macro-world-state? ws)
      (hash-ref macro-world-state-depleting-bases-table ws 0)
      0))

(define (macro-world-state-natural-blocked? ws)
  (and (macro-world-state? ws)
       (not (not (hash-ref macro-world-state-natural-blocked-table ws #f)))))

(define (macro-world-state-enemy-wall-assessment ws)
  (and (macro-world-state? ws)
       (let ([direct (hash-ref macro-world-state-enemy-wall-assessment-table ws #f)])
         (or direct
             (let ([ms (macro-world-state-mirror-signals ws)])
               (and (hash? ms) (hash-ref ms 'enemy-wall-assessment #f)))))))

(define (macro-world-state-enemy-wall-open? ws)
  (and (macro-world-state? ws)
       (let ([direct (hash-ref macro-world-state-enemy-wall-open-table ws 'unset)])
         (cond
           [(boolean? direct) direct]
           [else
            (define ms (macro-world-state-mirror-signals ws))
            (define ms-open
              (if (and (hash? ms) (hash-has-key? ms 'enemy-wall-open?))
                  (hash-ref ms 'enemy-wall-open? 'unset)
                  'unset))
            (if (boolean? ms-open)
                ms-open
                (enemy-wall-assessment->open? (macro-world-state-enemy-wall-assessment ws)))]))))

(define (macro-world-state-total-adepts-produced ws)
  (and (macro-world-state? ws)
       (let ([direct (hash-ref macro-world-state-total-adepts-produced-table ws #f)])
         (cond
           [(exact-nonnegative-integer? direct) direct]
           [else
            (define ms (macro-world-state-mirror-signals ws))
            (define v (and (hash? ms) (hash-ref ms 'total-adepts-produced #f)))
            (and (real? v) (max 0 (inexact->exact (floor v))))]))))

(define (macro-world-state-total-zerglings-produced ws)
  (and (macro-world-state? ws)
       (let ([direct (hash-ref macro-world-state-total-zerglings-produced-table ws #f)])
         (cond
           [(exact-nonnegative-integer? direct) direct]
           [else
            (define ms (macro-world-state-mirror-signals ws))
            (define v (and (hash? ms) (hash-ref ms 'total-zerglings-produced #f)))
            (and (real? v) (max 0 (inexact->exact (floor v))))]))))

(define (macro-world-state->ledger-hash ws)
  (cond
    [(hash? ws) ws]
    [(not (macro-world-state? ws)) (hasheq)]
    [else
     (define ms (macro-world-state-mirror-signals ws))
     (define base-ht
       (hasheq
        'race (macro-world-state-race ws)
        'enemy-race (macro-world-state-enemy-race ws)
        'frame (macro-world-state-frame ws)
        'minerals (macro-world-state-minerals ws)
        'gas (macro-world-state-gas ws)
        'supply-used (macro-world-state-supply-used ws)
        'supply-cap (macro-world-state-supply-cap ws)
        'supply-left (macro-world-state-supply-left ws)
        'pending-supply (macro-world-state-pending-supply ws)
        'workers (macro-world-state-workers ws)
        'active-bases (macro-world-state-active-bases ws)
        'depleting-bases (macro-world-state-depleting-bases ws)
        'natural-blocked? (macro-world-state-natural-blocked? ws)
        'enemy-wall-open? (macro-world-state-enemy-wall-open? ws)
        'enemy-wall-assessment (macro-world-state-enemy-wall-assessment ws)
        'building-counts (macro-world-state-total-building-counts ws)
        'ready-building-counts (macro-world-state-ready-building-counts ws)
        'unit-counts (macro-world-state-unit-counts ws)
        'enemy-unit-counts (or (macro-world-state-enemy-unit-counts ws) (hasheq))
        'enemy-building-counts (or (macro-world-state-enemy-building-counts ws) (hasheq))
        'researched-upgrades (macro-world-state-researched-upgrades ws)
        'pending-upgrades (macro-world-state-pending-upgrades ws)
        'army-supply (macro-world-state-army-supply ws)
        'enemy-threat-supply (macro-world-state-enemy-threat-supply ws)
        'under-attack? (macro-world-state-under-attack? ws)
        'requires-anti-air? (macro-world-state-requires-anti-air? ws)
        'requires-detection? (macro-world-state-requires-detection? ws)
        'supply-at-risk? (macro-world-state-supply-at-risk? ws)
        'peak-supply-reached (macro-world-state-peak-supply-reached ws)
        'base-x (macro-world-state-base-x ws)
        'base-y (macro-world-state-base-y ws)
        'nat-x (macro-world-state-nat-x ws)
        'nat-y (macro-world-state-nat-y ws)
        'third-x (macro-world-state-third-x ws)
        'third-y (macro-world-state-third-y ws)
        'mirror-signals (if (hash? ms) ms (hasheq))))
     (if (hash? ms)
         (for/fold ([h base-ht]) ([(k v) (in-hash ms)])
           (if (hash-has-key? h k) h (hash-set h k v)))
         base-ht)]))

(register-macro-world-state-extractor! macro-world-state->ledger-hash)

(define (make-macro-world-state
         #:race [race 'Zerg]
         #:enemy-race [enemy-race 'Unknown]
         #:frame [frame 0]
         #:minerals [minerals 50]
         #:gas [gas 0]
         #:supply-used [supply-used 12]
         #:supply-cap [supply-cap 14]
         #:supply-left [supply-left (- supply-cap supply-used)]
         #:pending-supply [pending-supply 0]
         #:workers [workers 12]
         #:active-bases [active-bases 1]
         #:gas-harvesters [gas-harvesters #f]
         #:mineral-harvesters [mineral-harvesters #f]
         #:ready-building-counts [ready-bldg-counts (hash)]
         #:total-building-counts [total-bldg-counts ready-bldg-counts]
         #:unit-counts [unit-counts (hash)]
         #:researched-upgrades [researched-upgrades '()]
         #:pending-upgrades [pending-upgrades '()]
         #:open-facility-slots [open-facility-slots #f]
         #:army-supply [army-supply 0]
         #:enemy-threat-supply [enemy-threat-supply 0]
         #:under-attack? [under-attack? #f]
         #:requires-anti-air? [requires-anti-air? #f]
         #:requires-detection? [requires-detection? #f]
         #:supply-at-risk? [supply-at-risk? #f]
         #:peak-supply-reached [peak-supply-reached supply-used]
         #:enemy-unit-counts [enemy-unit-counts #f]
         #:enemy-building-counts [enemy-building-counts #f]
         #:base-x [base-x 32.5]
         #:base-y [base-y 32.5]
         #:nat-x [nat-x 50.5]
         #:nat-y [nat-y 50.5]
         #:third-x [third-x 60.5]
         #:third-y [third-y 40.5]
         #:mirror-signals [mirror-signals #f]
         #:depleting-bases [depleting-bases 0]
         #:natural-blocked? [natural-blocked? #f]
         #:enemy-wall-open? [enemy-wall-open? 'unset]
         #:enemy-wall-assessment [enemy-wall-assessment #f]
         #:total-adepts-produced [total-adepts-produced #f]
         #:total-zerglings-produced [total-zerglings-produced #f]
         #:opp-commitment-ht [opp-commitment-ht #f]
         #:loss-recovery-ht [loss-recovery-ht #f]
         #:peak-workers [peak-workers #f]
         #:peak-bases [peak-bases #f]
         #:peak-army-supply [peak-army-supply #f]
         #:enemy-gas-count [enemy-gas-count #f])
  (define r-sym
    (case race
      [(Zerg zerg "Zerg" "zerg" ZvZ ZvT ZvP) 'Zerg]
      [(Terran terran "Terran" "terran" TvZ TvT TvP) 'Terran]
      [else 'Protoss]))
  (define ws
    (macro-world-state
     r-sym enemy-race
     (max 0 (exact-round frame))
     (max 0 (exact-round minerals))
     (max 0 (exact-round gas))
     (max 0 (exact-round supply-used))
     (min 200 (max 0 (exact-round supply-cap)))
     (exact-round supply-left)
     (max 0 (exact-round pending-supply))
     (max 0 (exact-round workers))
     (max 1 (exact-round active-bases))
     (and (real? gas-harvesters) (max 0 (exact-round gas-harvesters)))
     (and (real? mineral-harvesters) (max 0 (exact-round mineral-harvesters)))
     ready-bldg-counts
     total-bldg-counts
     unit-counts
     researched-upgrades
     pending-upgrades
     open-facility-slots
     (max 0 (exact-round army-supply))
     (max 0 (exact-round enemy-threat-supply))
     (not (not under-attack?))
     (not (not requires-anti-air?))
     (not (not requires-detection?))
     (not (not supply-at-risk?))
     (max (exact-round supply-used) (exact-round peak-supply-reached))
     (exact->inexact base-x)
     (exact->inexact base-y)
     (exact->inexact nat-x)
     (exact->inexact nat-y)
     (exact->inexact third-x)
     (exact->inexact third-y)))
  (when (hash? enemy-unit-counts)
    (hash-set! macro-world-state-enemy-units-table ws enemy-unit-counts))
  (when (hash? enemy-building-counts)
    (hash-set! macro-world-state-enemy-buildings-table ws enemy-building-counts))
  (when (hash? mirror-signals)
    (hash-set! macro-world-state-mirror-signals-table ws mirror-signals))
  (when (or opp-commitment-ht loss-recovery-ht peak-workers peak-bases peak-army-supply enemy-gas-count)
    (define base-ms (or (and (hash? mirror-signals) mirror-signals) (hasheq)))
    (define merged-ms
      (let* ([h base-ms]
             [h (if (hash? opp-commitment-ht) (hash-set h 'opp-commitment-ht opp-commitment-ht) h)]
             [h (if (hash? loss-recovery-ht) (hash-set h 'loss-recovery-ht loss-recovery-ht) h)]
             [h (if (real? peak-workers) (hash-set h 'peak-workers peak-workers) h)]
             [h (if (real? peak-bases) (hash-set h 'peak-bases peak-bases) h)]
             [h (if (real? peak-army-supply) (hash-set h 'peak-army-supply peak-army-supply) h)]
             [h (if (real? enemy-gas-count) (hash-set h 'enemy-gas-count enemy-gas-count) h)])
        h))
    (hash-set! macro-world-state-mirror-signals-table ws merged-ms))
  (when (and (exact-integer? depleting-bases) (> depleting-bases 0))
    (hash-set! macro-world-state-depleting-bases-table ws depleting-bases))
  (when (eq? natural-blocked? #t)
    (hash-set! macro-world-state-natural-blocked-table ws #t))
  (when (boolean? enemy-wall-open?)
    (hash-set! macro-world-state-enemy-wall-open-table ws enemy-wall-open?))
  (when enemy-wall-assessment
    (hash-set! macro-world-state-enemy-wall-assessment-table ws enemy-wall-assessment))
  (when (real? total-adepts-produced)
    (hash-set! macro-world-state-total-adepts-produced-table ws
               (max 0 (inexact->exact (floor total-adepts-produced)))))
  (when (real? total-zerglings-produced)
    (hash-set! macro-world-state-total-zerglings-produced-table ws
               (max 0 (inexact->exact (floor total-zerglings-produced)))))
  ws)

;; =============================================================================
;; Slice 1.5A: Opportunity-Cost & Loss-Recovery Tables & Candidate Adjustment
;; =============================================================================

(define dyn-plan-ctx-slice15-table (make-weak-hasheq))

(define *slice15-cap-air-suppressed-syms*
  '(roach ravager zergling baneling lurker ultralisk
    marauder siege-tank siege-tank-sieged hellion hellbat
    zealot colossus disruptor immortal adept))

(define (slice15-cap-air-counter-utility-table race)
  (case race
    [(Zerg)
     (hasheq 'corruptor 514.0
             'spire 510.0
             'queen 502.0
             'spore-crawler 496.0
             'hive 494.0
             'infestation-pit 492.0
             'viper 490.0
             'zerg-flyer-armor-1 488.0
             'zerg-flyer-armor-2 488.0)]
    [(Terran)
     (hasheq 'viking-fighter 514.0
             'starport 510.0
             'thor 502.0
             'cyclone 496.0
             'missile-turret 495.0
             'raven 490.0)]
    [else
     (hasheq 'tempest 516.0
             'carrier 514.0
             'blink 512.0
             'fleet-beacon 510.0
             'void-ray 508.0
             'stargate 504.0
             'stalker 498.0
             'archon 494.0
             'shield-battery 492.0
             'photon-cannon 490.0
             'high-templar 488.0)]))

(define (slice15-cap-air-extra-syms race ready-bldg-counts unit-counts [total-bldg-counts ready-bldg-counts])
  (case race
    [(Zerg)
     (define corr6? (>= (unit-count-equivalent unit-counts 'corruptor) 6))
     (append '(spire corruptor queen spore-crawler)
             (if (and corr6? (> (bldg-count-equivalent ready-bldg-counts 'hive) 0)) '(viper) '())
             (if (and corr6?
                      (or (> (bldg-count-equivalent ready-bldg-counts 'lair) 0)
                          (> (bldg-count-equivalent ready-bldg-counts 'hive) 0))
                      (= (max (bldg-count-equivalent total-bldg-counts 'infestation-pit)
                              (bldg-count-equivalent ready-bldg-counts 'infestation-pit)) 0)
                      (= (bldg-count-equivalent total-bldg-counts 'hive) 0))
                 '(infestation-pit)
                 '())
             (if (and corr6?
                      (> (bldg-count-equivalent ready-bldg-counts 'infestation-pit) 0)
                      (= (bldg-count-equivalent total-bldg-counts 'hive) 0))
                 '(hive) '())
             (if (or (> (bldg-count-equivalent ready-bldg-counts 'spire) 0)
                     (> (bldg-count-equivalent ready-bldg-counts 'greater-spire) 0))
                 (if corr6? '(zerg-flyer-armor-1 zerg-flyer-armor-2) '(zerg-flyer-armor-1))
                 '()))]
    [(Terran)
     (append '(starport viking-fighter cyclone missile-turret)
             (if (> (bldg-count-equivalent ready-bldg-counts 'armory) 0) '(thor) '())
             (if (> (bldg-count-equivalent ready-bldg-counts 'starport-techlab) 0) '(raven) '()))]
    [else
     (append '(stargate fleet-beacon carrier tempest void-ray stalker shield-battery photon-cannon)
             (if (and (> (bldg-count-equivalent ready-bldg-counts 'twilight-council) 0)
                      (> (bldg-count-equivalent total-bldg-counts 'stargate) 0)) ; physics: Stargate #1 started before Blink cap-air extra
                 '(blink) '())
             (if (> (bldg-count-equivalent ready-bldg-counts 'templar-archive) 0) ; physics: ready Templar Archive check
                 (if (>= (unit-count-equivalent unit-counts 'high-templar) 2)
                     '(archon high-templar)
                     '(high-templar))
                 '()))]))

(define (slice15-mineral-line-static-def-syms race)
  (case race
    [(Zerg) '(spore-crawler)]
    [(Terran) '(missile-turret)]
    [else '(photon-cannon shield-battery)]))

(define (slice15-choke-static-def-syms race)
  (case race
    [(Zerg) '(spine-crawler spore-crawler)]
    [(Terran) '(bunker missile-turret)]
    [else '(shield-battery photon-cannon)]))

(define (slice15-race-counter-list-from-opp race opp-rec-syms ready-bldg-counts unit-counts)
  (define ht (make-hasheq))
  (define idx 0)
  (for ([raw (in-list opp-rec-syms)])
    (define nsym (normalize-brain-sym raw))
    (define nd (lookup-sc2-tech-node nsym))
    (when (and nd (eq? (sc2-tech-node-race nd) race))
      (define base-u (max 488.0 (- 512.0 (* 2.5 idx))))
      (set! idx (add1 idx))
      (unless (hash-has-key? ht nsym)
        (hash-set! ht nsym base-u))))
  (when (= (hash-count ht) 0)
    (for ([fallback (in-list (case race
                               [(Zerg) '(corruptor hydralisk ravager queen)]
                               [(Terran) '(viking-fighter siege-tank marauder cyclone)]
                               [else '(immortal stalker void-ray colossus)]))]
          [i (in-naturals 0)])
      (hash-set! ht fallback (max 490.0 (- 508.0 (* 3.0 i))))))
  ;; Only keep archon if >= 2 HT or keep high-templar/etc. clean
  (when (and (eq? race 'Protoss)
             (hash-has-key? ht 'archon)
             (< (unit-count-equivalent unit-counts 'high-templar) 2))
    (hash-remove! ht 'archon))
  (void ready-bldg-counts)
  ht)

(define (slice15-nonessential-tech-preemptable? c is-repaired? is-bo-goal? is-timing-bo? workers severe-crisis?)
  (define sym (normalize-brain-sym (priority-candidate-id c)))
  (define cat (priority-candidate-category c))
  (define node (lookup-sc2-tech-node sym))
  (define kind (and node (sc2-tech-node-kind node)))
  (and (not is-repaired?)
       (or (not is-timing-bo?) (< workers 18))
       (not (memq sym '(spawning-pool barracks gateway cybernetics-core orbital-command queen
                        spire starport stargate fleet-beacon)))
       (not (memq cat '(worker supply expansion)))
       (or (not is-bo-goal?) severe-crisis? (< workers 14))
       (or (eq? kind 'research)
           (and (eq? cat 'tech-upgrade)
                (or severe-crisis? (< workers 18)))
           (memq sym '(fusion-core dark-shrine templar-archive infestation-pit
                       greater-spire robotics-bay twilight-council ghost-academy)))))

;; Extracts a pure `macro-world-state` from runtime `obs` using O(1) Layer-1 structure-symbol projection.
(define FP-STRUCTURE-SYM-SET
  (hasheq
   ;; Terran
   'command-center #t 'command-center-flying #t
   'orbital-command #t 'orbital-command-flying #t
   'planetary-fortress #t
   'supply-depot #t 'supply-depot-lowered #t
   'refinery #t 'refinery-rich #t
   'barracks #t 'barracks-flying #t 'barracks-techlab #t 'barracks-reactor #t
   'factory #t 'factory-flying #t 'factory-techlab #t 'factory-reactor #t
   'starport #t 'starport-flying #t 'starport-techlab #t 'starport-reactor #t
   'techlab #t 'reactor #t
   'engineering-bay #t 'armory #t 'ghost-academy #t 'fusion-core #t
   'bunker #t 'missile-turret #t 'sensor-tower #t 'auto-turret #t
   ;; Protoss
   'nexus #t 'pylon #t 'assimilator #t 'assimilator-rich #t
   'gateway #t 'warp-gate #t 'forge #t 'cybernetics-core #t
   'photon-cannon #t 'shield-battery #t
   'twilight-council #t 'robotics-facility #t 'robotics-bay #t
   'stargate #t 'fleet-beacon #t 'templar-archive #t 'dark-shrine #t
   ;; Zerg
   'hatchery #t 'lair #t 'hive #t
   'extractor #t 'extractor-rich #t
   'spawning-pool #t 'evolution-chamber #t 'roach-warren #t 'baneling-nest #t
   'hydralisk-den #t 'lurker-den #t 'lurker-den-mp #t
   'infestation-pit #t 'spire #t 'greater-spire #t 'ultralisk-cavern #t
   'nydus-network #t 'nydus-canal #t 'nydus-worm #t
   'spine-crawler #t 'spine-crawler-uprooted #t
   'spore-crawler #t 'spore-crawler-uprooted #t))

(define (fp-split-unit-and-bldg-counts combined-ht)
  (for/fold ([u-ht (hasheq)] [b-ht (hasheq)])
            ([(sym cnt) (in-hash combined-ht)]
             #:when (> cnt 0))
    (if (hash-ref FP-STRUCTURE-SYM-SET sym #f)
        (values u-ht (hash-set b-ht sym cnt))
        (values (hash-set u-ht sym cnt) b-ht))))

(define (fp-extract-ready-bldg-counts fp race)
  (define raw-ready
    (for/fold ([b-ht (hasheq)])
              ([(sym cnt) (in-hash (frame-perception-ally-counts fp))]
               #:when (and (> cnt 0) (hash-ref FP-STRUCTURE-SYM-SET sym #f)))
      (hash-set b-ht sym cnt)))
  (if (not (eq? race 'Protoss))
      raw-ready
      ;; Match fallback semantics: exclude completed unpowered Protoss structures.
      (let ([unpowered-bldg-lists (list (frame-perception-ally-prod-bldgs fp)
                                        (frame-perception-ally-tech-bldgs fp)
                                        (frame-perception-ally-static-def fp))])
        (for/fold ([ht raw-ready]) ([blist (in-list unpowered-bldg-lists)])
          (for/fold ([ht2 ht]) ([b (in-list blist)])
            (define bsym (hash-ref b 'type 'unknown))
            (if (and (>= (hash-ref b 'build-progress 1.0) 0.999)
                     (sc2-structure-requires-pylon-power? bsym)
                     (eq? (hash-ref b 'powered? #t) #f))
                (let* ([csym (normalize-brain-sym bsym)]
                       [k (if (hash-has-key? ht2 csym) csym bsym)]
                       [cur (hash-ref ht2 k 0)])
                  (if (> cur 1)
                      (hash-set ht2 k (sub1 cur))
                      (hash-remove ht2 k)))
                ht2))))))

(define (obs-hash->macro-world-state obs [default-race 'Zerg])
  (define fp
    (let ([v (hash-ref obs 'frame-perception #f)])
      (and (frame-perception? v) v)))
  (define raw-race
    (hash-ref obs 'actual-race
              (hash-ref obs 'race (if fp (frame-perception-race fp) default-race))))
  (define race
    (case raw-race
      [(Zerg zerg "Zerg" "zerg") 'Zerg]
      [(Terran terran "Terran" "terran") 'Terran]
      [(Protoss protoss "Protoss" "protoss") 'Protoss]
      [else default-race]))
  (define ally-units (if fp '() (hash-ref obs 'ally-units '())))
  (define ally-bldgs (if fp '() (hash-ref obs 'ally-buildings '())))
  (define enemy-units (if fp '() (hash-ref obs 'enemy-units '())))
  (define enemy-bldgs (hash-ref obs 'enemy-buildings '()))
  (define-values (unit-counts ready-counts total-counts enemy-u-counts enemy-b-counts ready-gas-bldg-list)
    (if fp
        (let ()
          ;; Layer 1 O(1) projection from pre-computed `frame-perception` snapshot (zero unit-list scans!).
          (define-values (u-cnts tot-b-cnts)
            (fp-split-unit-and-bldg-counts (frame-perception-ally-total-counts fp)))
          (define rdy-b-cnts (fp-extract-ready-bldg-counts fp race))
          (define-values (eu-cnts eb-cnts)
            (fp-split-unit-and-bldg-counts (frame-perception-enemy-counts fp)))
          (define rdy-gas
            (filter (lambda (b) (>= (hash-ref b 'build-progress 1.0) 0.999))
                    (frame-perception-ally-gas-bldgs fp)))
          (values u-cnts rdy-b-cnts tot-b-cnts eu-cnts eb-cnts rdy-gas))
        (let ()
          (define ready-bldgs
            (filter (lambda (b)
                      (and (>= (hash-ref b 'build-progress 1.0) 0.999)
                           (or (not (sc2-structure-requires-pylon-power? (hash-ref b 'type 'unknown)))
                               (not (eq? (hash-ref b 'powered? #t) #f)))))
                    ally-bldgs))
          (define rdy-b-cnts
            (for/fold ([ht (hasheq)]) ([b (in-list ready-bldgs)])
              (hash-update ht (hash-ref b 'type 'unknown) add1 0)))
          (define tot-b-cnts
            (for/fold ([ht (hasheq)]) ([b (in-list ally-bldgs)])
              (hash-update ht (hash-ref b 'type 'unknown) add1 0)))
          (define u-cnts
            (for/fold ([ht (hasheq)]) ([u (in-list ally-units)])
              (hash-update ht (hash-ref u 'type 'unknown) add1 0)))
          (define eu-cnts
            (for/fold ([ht (hasheq)]) ([eu (in-list enemy-units)])
              (hash-update ht (unit-type-sym eu) add1 0)))
          (define eb-cnts
            (for/fold ([ht (hasheq)]) ([eb (in-list enemy-bldgs)])
              (hash-update ht (unit-type-sym eb) add1 0)))
          (define rdy-gas
            (filter (lambda (b)
                      (memq (hash-ref b 'type 'unknown)
                            '(extractor extractor-rich refinery refinery-rich assimilator assimilator-rich)))
                    ready-bldgs))
          (values u-cnts rdy-b-cnts tot-b-cnts eu-cnts eb-cnts rdy-gas))))
  (define w-sym
    (case race [(Zerg) 'drone] [(Terran) 'scv] [else 'probe]))
  (define workers
    (+ (unit-count-equivalent unit-counts w-sym)
       (hash-ref obs 'pending-workers 0)))
  (define th-sym
    (case race [(Zerg) 'hatchery] [(Terran) 'command-center] [else 'nexus]))
  (define active-bases
    (cond [(exact-positive-integer? (hash-ref obs 'active-bases #f)) (hash-ref obs 'active-bases)]
          [(and fp (fp-has-home-economy-base? fp)) (max 1 (length (frame-perception-ally-ths fp)))]
          [else (max 1 (bldg-count-equivalent total-counts th-sym))]))
  (define obs-gas-harvesters
    (cond
      [(hash-ref obs 'gas-harvesters #f) => values]
      [(hash-ref obs 'vespene-harvesters #f) => values]
      [(and (pair? ready-gas-bldg-list)
            (ormap (lambda (b) (hash-has-key? b 'assigned-harvesters)) ready-gas-bldg-list))
       (for/sum ([b (in-list ready-gas-bldg-list)])
         (hash-ref b 'assigned-harvesters 0))]
      [else #f]))
  (define obs-min-harvesters
    (hash-ref obs 'mineral-harvesters #f))
  (define sup-used (hash-ref obs 'supply-used 12))
  (define sup-cap (hash-ref obs 'supply-cap (if (eq? race 'Zerg) 14 15)))
  (define sup-left (hash-ref obs 'supply-left (- sup-cap sup-used)))
  (define fp-ts (and fp (fp-threat-summary fp)))
  (define passive-non-combat-air-syms
    '(medivac overlord overlord-cocoon overlord-transport transport-overlord-cocoon dropperlord
      overseer overseer-siege-mode observer observer-siege-mode warp-prism warp-prism-phasing
      changeling changeling-zealot changeling-marine changeling-marine-shield changeling-zergling
      changeling-zergling-wings locust locust-mp locustmp locust-flying locust-mp-flying
      locust-precursor locustmpprecursor broodling broodling-escort
      larva egg cocoon baneling-cocoon ravager-cocoon lurker-egg mule))
  (define enemy-lifted-bldg?
    (ormap (lambda (eb)
             (or (hash-ref eb 'flying? #f) (hash-ref eb 'flying #f) (hash-ref eb 'is-flying #f)
                 (memq (hash-ref eb 'type 'unknown)
                       '(command-center-flying orbital-command-flying barracks-flying factory-flying starport-flying))))
           enemy-bldgs))
  (define obs-req-aa?
    (or enemy-lifted-bldg?
        (if fp
            (or (> (threat-summary-air-combat-cnt fp-ts) 0)
                (> (fp-enemy-count fp 'viper) 0)
                (> (fp-enemy-count fp 'raven) 0)
                (> (fp-enemy-count fp 'colossus) 0)
                (ormap (lambda (e) (not (memq (unit-type-sym e) passive-non-combat-air-syms)))
                       (frame-perception-enemy-air-combat fp)))
            (ormap (lambda (e)
                     (define ut (unit-type-sym e))
                     (and (not (memq ut passive-non-combat-air-syms))
                          (or (hash-ref e 'flying? #f) (hash-ref e 'flying #f) (hash-ref e 'is-flying #f)
                              (memq ut '(mutalisk corruptor brood-lord broodlord viper
                                         viking viking-fighter liberator liberator-ag banshee raven battlecruiser
                                         phoenix oracle void-ray voidray carrier tempest mothership colossus)))))
                   enemy-units))))
  (define obs-req-det?
    (let ([src-units (if fp (frame-perception-enemy-cloaked-or-burrowed fp) enemy-units)])
      (not (null? (filter (lambda (e)
                            (and (not (memq (unit-type-sym e)
                                            '(creep-tumor creep-tumor-burrowed creep-tumor-queen
                                              observer observer-siege-mode)))
                                 (or (hash-ref e 'cloaked #f)
                                     (hash-ref e 'cloaked? #f)
                                     (hash-ref e 'burrowed #f)
                                     (hash-ref e 'burrowed? #f)
                                     (hash-ref e 'is-burrowed #f))))
                          src-units)))))
  (make-macro-world-state
   #:race race
   #:enemy-race (hash-ref obs 'enemy-race 'Unknown)
   #:enemy-unit-counts enemy-u-counts
   #:enemy-building-counts enemy-b-counts
   #:frame (hash-ref obs 'frame 0)
   #:minerals (hash-ref obs 'minerals 50)
   #:gas (hash-ref obs 'gas 0)
   #:supply-used sup-used
   #:supply-cap sup-cap
   #:supply-left sup-left
   #:pending-supply (hash-ref obs 'pending-supply 0)
   #:workers workers
   #:active-bases active-bases
   #:gas-harvesters obs-gas-harvesters
   #:mineral-harvesters obs-min-harvesters
   #:ready-building-counts ready-counts
   #:total-building-counts total-counts
   #:unit-counts unit-counts
   #:researched-upgrades (hash-ref obs 'researched-upgrades '())
   #:pending-upgrades (hash-ref obs 'pending-upgrades '())
   #:open-facility-slots (hash-ref obs 'open-facility-slots #f)
   #:army-supply (hash-ref obs 'army-supply 0)
   #:enemy-threat-supply (hash-ref obs 'enemy-threat-supply 0)
   #:under-attack? (hash-ref obs 'under-attack? #f)
   #:requires-anti-air? obs-req-aa?
   #:requires-detection? obs-req-det?
   #:supply-at-risk? (hash-ref obs 'supply-at-risk #f)
   #:peak-supply-reached (hash-ref obs 'peak-supply-reached sup-used)
   #:base-x (hash-ref obs 'base-x 32.5)
   #:base-y (hash-ref obs 'base-y 32.5)
   #:nat-x (hash-ref obs 'natural-x 50.5)
   #:nat-y (hash-ref obs 'natural-y 50.5)
   #:third-x (hash-ref obs 'third-x 60.5)
   #:third-y (hash-ref obs 'third-y 40.5)
   #:mirror-signals
   (let* ([raw-sub (hash-ref obs 'mirror-signals #f)]
          [sub (if (hash? raw-sub) raw-sub (hasheq))]
          [mget (lambda (k default)
                  (cond
                    [(hash-has-key? obs k) (hash-ref obs k default)]
                    [(hash-has-key? sub k) (hash-ref sub k default)]
                    [else default]))])
     (hasheq
      'mirror-preemptive-unit (mget 'mirror-preemptive-unit #f)
      'mirror-predicted-enemy-unit (mget 'mirror-predicted-enemy-unit #f)
      'mirror-recommended-min-bases (let ([v (mget 'mirror-recommended-min-bases 0)])
                                      (if (exact-nonnegative-integer? v) v 0))
      'mirror-macro-verdict (mget 'mirror-macro-verdict 'pace-Macro-And-Disrupt)
      'mirror-requires-detection? (not (not (mget 'mirror-requires-detection? #f)))
      'mirror-requires-anti-air? (not (not (mget 'mirror-requires-anti-air? #f)))
      'mirror-enemy-upgrade-advantage (let ([v (mget 'mirror-enemy-upgrade-advantage 0)])
                                        (if (exact-integer? v) v 0))
      'mirror-trust-mode (mget 'mirror-trust-mode 'balanced-bayesian-hedged)
      'mirror-strategy (mget 'mirror-strategy #f)
      'opp-commitment-ht (mget 'opp-commitment-ht #f)
      'loss-recovery-ht (mget 'loss-recovery-ht #f)
      'peak-workers (mget 'peak-workers #f)
      'peak-bases (mget 'peak-bases #f)
      'peak-army-supply (mget 'peak-army-supply #f)
      'enemy-gas-count (mget 'enemy-gas-count #f)
      'enemy-bases (mget 'enemy-bases #f)
      'enemy-confirmed-bases (let ([v (mget 'enemy-confirmed-bases #f)]) (if (exact-nonnegative-integer? v) v 0))
      'enemy-estimated-bases (let ([v (mget 'enemy-estimated-bases #f)] [cb (mget 'enemy-confirmed-bases #f)])
                               (cond [(exact-nonnegative-integer? v) v] [(exact-nonnegative-integer? cb) cb] [else 0]))
      'enemy-estimated-gases (let ([v (mget 'enemy-estimated-gases #f)]) (if (exact-nonnegative-integer? v) v 0))
      'enemy-siege-or-turtle-count (let ([v (mget 'enemy-siege-or-turtle-count 0)]) (if (exact-nonnegative-integer? v) v 0))
      'enemy-turtle-posterior (let ([v (mget 'enemy-turtle-posterior 0.0)]) (if (real? v) (exact->inexact v) 0.0))
      'enemy-static-def-count (let ([v (mget 'enemy-static-def-count 0)]) (if (exact-nonnegative-integer? v) v 0))
      'enemy-burrow-mine-count (let ([v (mget 'enemy-burrow-mine-count 0)]) (if (exact-nonnegative-integer? v) v 0))
      'hidden-expand-posterior (let ([v (mget 'hidden-expand-posterior 0.14)]) (if (real? v) (exact->inexact v) 0.14))
      'win-prob (let ([v (mget 'win-prob 0.50)]) (if (real? v) (exact->inexact v) 0.50))
      'proxy-all-in-posterior (let ([v (mget 'proxy-all-in-posterior #f)]) (if (real? v) (exact->inexact v) 0.0))
      'third-base-progress
      (let ([explicit-bp (mget 'third-base-progress #f)])
        (if (real? explicit-bp)
            (exact->inexact explicit-bp)
            (for/fold ([mx 0.0])
                      ([b (in-list (append (hash-ref obs 'ally-buildings '())
                                           (if fp (frame-perception-ally-ths fp) '())))])
              (define bp (hash-ref b 'build-progress 1.0))
              (if (and (memq (hash-ref b 'type 'unknown) '(hatchery nexus command-center))
                       (real? bp) (> bp 0.0) (< bp 0.999))
                  (max mx (exact->inexact bp))
                  mx))))
      'ally-army-ehp (mget 'ally-army-ehp #f)
      'imminent-enemy-ehp (mget 'imminent-enemy-ehp #f)
      'defender-bonus (mget 'defender-bonus #f)
      'enemy-one-base-allin? (mget 'enemy-one-base-allin? 'unset)
      'scenario-weights (mget 'scenario-weights #f)
      'enemy-1base-double-gas? (not (not (mget 'enemy-1base-double-gas? #f)))
      'enemy-missing-main-prod? (not (not (mget 'enemy-missing-main-prod? #f)))
      'enemy-early-pool? (not (not (mget 'enemy-early-pool? #f)))
      'protoss-wall-needs-slot3? (not (not (mget 'protoss-wall-needs-slot3? #f)))
      'wall-buildings-damaged?
      (or (not (not (mget 'wall-buildings-damaged? #f)))
          (not (not (hash-ref obs 'supply-at-risk #f)))
          (ormap (lambda (b)
                   (and (memq (hash-ref b 'type 'unknown)
                              '(supply-depot supply-depot-lowered barracks bunker))
                        (>= (hash-ref b 'build-progress 1.0) 0.999)
                        (let ([hp (hash-ref b 'hp #f)]
                              [mhp (hash-ref b 'max-hp #f)])
                          (and (real? hp) (real? mhp) (> mhp 0) (< hp (* 0.99 mhp))))))
                 (if fp
                     (append (frame-perception-ally-prod-bldgs fp)
                             (frame-perception-ally-static-def fp))
                     ally-bldgs)))
      'rush-prob (let ([v (or (mget 'rush-prob #f) (mget 'bayesian-rush #f))]
                       [p (mget 'proxy-all-in-posterior #f)])
                   (max (if (real? v) (exact->inexact v) 0.0)
                        (if (real? p) (exact->inexact p) 0.0)))))
   #:depleting-bases (let ([d (hash-ref obs 'depleting-bases 0)])
                       (if (exact-nonnegative-integer? d) d 0))
   #:natural-blocked? (eq? (hash-ref obs 'natural-blocked? #f) #t)
   #:enemy-wall-open? (let* ([raw-sub (hash-ref obs 'mirror-signals #f)]
                             [sub (if (hash? raw-sub) raw-sub (hasheq))])
                        (cond
                          [(hash-has-key? obs 'enemy-wall-open?)
                           (eq? (hash-ref obs 'enemy-wall-open? #f) #t)]
                          [(hash-has-key? sub 'enemy-wall-open?)
                           (eq? (hash-ref sub 'enemy-wall-open? #f) #t)]
                          [else 'unset]))
   #:enemy-wall-assessment (let* ([raw-sub (hash-ref obs 'mirror-signals #f)]
                                  [sub (if (hash? raw-sub) raw-sub (hasheq))])
                             (cond
                               [(hash-has-key? obs 'enemy-wall-assessment)
                                (hash-ref obs 'enemy-wall-assessment #f)]
                               [(hash-has-key? sub 'enemy-wall-assessment)
                                (hash-ref sub 'enemy-wall-assessment #f)]
                               [else #f]))
   #:total-adepts-produced (let* ([raw-sub (hash-ref obs 'mirror-signals #f)]
                                  [sub (if (hash? raw-sub) raw-sub (hasheq))]
                                  [v (cond
                                       [(hash-has-key? obs 'total-adepts-produced)
                                        (hash-ref obs 'total-adepts-produced #f)]
                                       [(hash-has-key? sub 'total-adepts-produced)
                                        (hash-ref sub 'total-adepts-produced #f)]
                                       [else #f])])
                             (and (real? v) (max 0 (inexact->exact (floor v)))))
   #:total-zerglings-produced (let* ([raw-sub (hash-ref obs 'mirror-signals #f)]
                                     [sub (if (hash? raw-sub) raw-sub (hasheq))]
                                     [v (cond
                                          [(hash-has-key? obs 'total-zerglings-produced)
                                           (hash-ref obs 'total-zerglings-produced #f)]
                                          [(hash-has-key? sub 'total-zerglings-produced)
                                           (hash-ref sub 'total-zerglings-produced #f)]
                                          [else #f])])
                                (and (real? v) (max 0 (inexact->exact (floor v)))))))

;; =============================================================================
;; 2b. Dynamic Multi-Track Goal Plan & Next-Action Translator
;; =============================================================================

;; Translates a high-level plan goal into a `plan-goal-node` with lifecycle status and `next-action-sym`.
(define (translate-goal-to-next-action id track kind target-count priority-weight reason
                                       ready-bldg-counts total-bldg-counts unit-counts
                                       researched-upgrades pending-upgrades)
  (define cid (normalize-brain-sym id))
  (define unit-morph?
    (and (eq? kind 'morph)
         (memq cid '(ravager baneling lurker brood-lord overseer overlord-transport archon))))
  (define current-ready
    (cond
      [(eq? kind 'research)
       (if (sc2-tech-already-satisfied? cid (hash) researched-upgrades '() 1) 1 0)]
      [(or (eq? kind 'train) unit-morph?)
       (unit-count-for-goal unit-counts cid)]
      [else
       (bldg-count-equivalent ready-bldg-counts cid)]))
  (define current-total
    (cond
      [(eq? kind 'research)
       (if (sc2-tech-already-satisfied? cid (hash) researched-upgrades pending-upgrades 1) 1 0)]
      [(or (eq? kind 'train) unit-morph?)
       (unit-count-for-goal unit-counts cid)]
      [else
       (bldg-count-equivalent total-bldg-counts cid)]))

  (define-values (status next-action-sym)
    (cond
      ;; 1. Goal is already completely ready/satisfied
      [(>= current-ready target-count)
       (values 'satisfied #f)]

      ;; 2. Goal is already under construction / morphing / researching (`total >= target > ready`)
      [(>= current-total target-count)
       (define missing-up
        (resolve-missing-prereq-chain cid ready-bldg-counts total-bldg-counts))
       (if (and (pair? missing-up)
                (sc2-tech-prereqs-ready? (first missing-up) ready-bldg-counts unit-counts))
           (values 'needs-prereq (first missing-up))
           (values 'in-progress #f))]

      ;; 3. Goal has all prerequisites (and open add-on parent slot, if add-on) ready right now -> `cid`!
      [(let ([cid-slot-st (addon-parent-slot-state cid ready-bldg-counts total-bldg-counts)])
         (and (sc2-tech-prereqs-ready? cid ready-bldg-counts unit-counts)
              (or (not cid-slot-st) (eq? cid-slot-st 'ready-slot-free))))
       (values 'actionable-now cid)]

      ;; 4. Goal is missing one or more prerequisites -> resolve via backward-chaining over SC2-TECH-GRAPH
      [else
       (define cid-slot-st (addon-parent-slot-state cid ready-bldg-counts total-bldg-counts))
       (define cid-parent-fac (addon-parent-facility cid))
       (define missing-chain
         (cond
           [(and cid-parent-fac (eq? cid-slot-st 'needs-new-parent))
            (append (resolve-missing-prereq-chain cid-parent-fac ready-bldg-counts total-bldg-counts)
                    (list cid-parent-fac))]
           [(and cid-parent-fac (eq? cid-slot-st 'parent-in-progress))
            (resolve-missing-prereq-chain cid-parent-fac ready-bldg-counts total-bldg-counts)]
           [else
            (resolve-missing-prereq-chain cid ready-bldg-counts total-bldg-counts)]))
       (cond
         [(pair? missing-chain)
          (define root-missing (first missing-chain))
          (define root-slot-st (addon-parent-slot-state root-missing ready-bldg-counts total-bldg-counts))
          (if (and (sc2-tech-prereqs-ready? root-missing ready-bldg-counts unit-counts)
                   (or (not root-slot-st) (eq? root-slot-st 'ready-slot-free)))
              (values 'needs-prereq root-missing)
              (values 'waiting-on-in-progress-prereq #f))]
         [unit-morph?
          ;; Structure prerequisites for unit morph are present; check if morph source unit is missing
          (define node (lookup-sc2-tech-node cid))
          (define src-sym (and node (sc2-tech-node-producer-slot node)))
          (define struct-prereqs-ready?
            (and node
                 (for/and ([p (in-list (sc2-tech-node-prereqs node))])
                   (single-prereq-ready? ready-bldg-counts p))))
          (define min-src-needed (if (eq? cid 'archon) 2 1))
          (if (and struct-prereqs-ready?
                   src-sym
                   (< (morph-source-unit-count unit-counts src-sym) min-src-needed)
                   (sc2-tech-prereqs-ready? src-sym ready-bldg-counts unit-counts))
              (values 'needs-prereq src-sym)
              (values 'waiting-on-in-progress-prereq #f))]
         [else
          ;; Required prerequisite structure is already under construction (`total > 0, ready == 0`)
          (values 'waiting-on-in-progress-prereq #f)])]))

  (plan-goal-node cid track kind target-count current-ready current-total
                  status next-action-sym (exact->inexact priority-weight) reason))

;; Scales Terran `desired-factories` to 2 on >=2 bases in TvT (or vs >=2 Tanks) once FactTL ready & gas >= 150.
(define (terran-effective-desired-factories race enemy-race active-bases effective-phase-supply
                                            ready-bldg-counts enemy-u-counts gas)
  (define base-df
    (terran-desired-factories race enemy-race active-bases effective-phase-supply))
  (define enemy-tank-cnt (unit-count-equivalent enemy-u-counts 'siege-tank))
  (define ready-fac-cnt (bldg-count-equivalent ready-bldg-counts 'factory))
  (if (and (eq? race 'Terran)
           (or (eq? enemy-race 'Terran) (>= enemy-tank-cnt 2))
           (or (>= ready-fac-cnt 2)
               (and (>= active-bases 2)
                    (> (bldg-count-equivalent ready-bldg-counts 'factory-techlab) 0)
                    (>= gas 100))))
      (max 2 base-df)
      base-df))
(define (pro-min-workers-for-next-gas-bldg r e c) (mgp-pro-min-workers-gas r e c))
(define (min-workers-for-next-gas-bldg n [r 'Terran] [e 'Unknown]) (mgp-min-workers-gas n r e))
(define (pmb-cheese-allowed-opt c [p 'build]) (cheese-spec-allowed-sym-hash c p))
(define (evaluate-cheese-bo-next-step raw-cspec
                                      #:cheese-phase [cheese-phase 'build]
                                      #:frame [raw-frame 0]
                                      #:minerals [raw-minerals 200]
                                      #:gas [raw-gas 0]
                                      #:supply-used [raw-supply-used 12]
                                      #:supply-left [raw-supply-left 4]
                                      #:pending-supply [raw-pending-supply 0]
                                      #:active-bases [raw-active-bases 1]
                                      #:ready-building-counts [ready-bldg-counts (hash)]
                                      #:total-building-counts [total-bldg-counts (hash)]
                                      #:unit-counts [unit-counts (hash)]
                                      #:researched-upgrades [researched-upgrades '()]
                                      #:pending-upgrades [pending-upgrades '()]
                                      #:base-x [raw-base-x 32.5]
                                      #:base-y [raw-base-y 32.5]
                                      #:nat-x [raw-nat-x 50.5]
                                      #:nat-y [raw-nat-y 50.5]
                                      #:third-x [raw-third-x 60.5]
                                      #:third-y [raw-third-y 40.5])
  (define cspec
    (if (and (cheese-build-spec? raw-cspec) (eq? cheese-phase 'follow-up))
        (or (cheese-build-spec-for-followup raw-cspec) raw-cspec)
        raw-cspec))
  (define bo-spec (cheese-build-spec-bo-spec cspec))
  (define frame (max 0 (if (exact-integer? raw-frame) raw-frame 0)))
  (define elapsed-sec (/ (exact->inexact frame) 22.4))
  (define supply-used (max 0 (if (exact-integer? raw-supply-used) raw-supply-used 12)))
  (define active-bases (max 1 (if (exact-integer? raw-active-bases) raw-active-bases 1)))
  (define minerals (max 0 (if (real? raw-minerals) (inexact->exact (floor raw-minerals)) 0)))
  (define gas (max 0 (if (real? raw-gas) (inexact->exact (floor raw-gas)) 0)))
  (define supply-left (if (real? raw-supply-left) (inexact->exact (floor raw-supply-left)) 0))
  (define pending-supply (max 0 (if (real? raw-pending-supply) (inexact->exact (floor raw-pending-supply)) 0)))
  (define base-x (if (real? raw-base-x) (exact->inexact raw-base-x) 32.5))
  (define base-y (if (real? raw-base-y) (exact->inexact raw-base-y) 32.5))
  (define nat-x (if (real? raw-nat-x) (exact->inexact raw-nat-x) 50.5))
  (define nat-y (if (real? raw-nat-y) (exact->inexact raw-nat-y) 50.5))
  (define third-x (if (real? raw-third-x) (exact->inexact raw-third-x) 60.5))
  (define third-y (if (real? raw-third-y) (exact->inexact raw-third-y) 40.5))
  (define-values (raw-tw target-army)
    (pro-supply-curve-target-for-spec bo-spec frame active-bases))
  (define wcap (max 12 (cheese-build-spec-worker-cap cspec)))
  (define target-workers (min wcap raw-tw))
  (define all-upgs
    (append (if (list? researched-upgrades) researched-upgrades '())
            (if (list? pending-upgrades) pending-upgrades '())))
  (define (count-total-bldg sym)
    (define nsym (normalize-cheese-bo-sym sym))
    (max (bldg-count-equivalent total-bldg-counts nsym)
         (bldg-count-equivalent total-bldg-counts sym)))
  (define (prereq-ready? prereq-sym)
    (or (not prereq-sym)
        (let ([nsym (normalize-cheese-bo-sym prereq-sym)])
          (or (> (bldg-count-equivalent ready-bldg-counts nsym) 0)
              (> (bldg-count-equivalent ready-bldg-counts prereq-sym) 0)))))
  (define (goal-satisfied? g)
    (match-define (pro-bo-goal kind raw-sym tgt-cnt _ _ _) g)
    (define sym (normalize-cheese-bo-sym raw-sym))
    (case kind
      [(build expand)
       (>= (count-total-bldg sym) tgt-cnt)]
      [(morph)
       (if (memq sym '(baneling ravager lurker brood-lord overseer archon))
           (>= (unit-count-equivalent unit-counts sym) tgt-cnt)
           (>= (count-total-bldg sym) tgt-cnt))]
      [(train)
       (if (eq? sym 'overlord)
           (or (>= (+ (unit-count-equivalent unit-counts 'overlord)
                      (inexact->exact (floor (/ pending-supply 8))))
                   tgt-cnt)
               (>= (+ supply-left pending-supply) 10))
           (>= (unit-count-equivalent unit-counts sym) tgt-cnt))]
      [(research)
       (define upg-syms
         (case sym
           [(metabolic-boost zergling-movementspeed) '(metabolic-boost zergling-movementspeed)]
           [(centrifical-hooks centrifugal-hooks) '(centrifical-hooks centrifugal-hooks)]
           [(warp-gate-research warpgate) '(warp-gate-research warpgate)]
           [(banshee-cloak cloaking-field) '(banshee-cloak cloaking-field)]
           [(concussive-shells punisher-grenades) '(concussive-shells punisher-grenades)]
           [else (list sym)]))
       (ormap (lambda (u) (not (not (memq u all-upgs)))) upg-syms)]
      [else #t]))
  (define (goal-due? g)
    (define kind (pro-bo-goal-kind g))
    (define min-sup (pro-bo-goal-min-supply g))
    (define tgt-sec (exact->inexact (pro-bo-goal-target-sec g)))
    (or (and (>= supply-used min-sup)
             (or (<= frame 0)
                 (<= tgt-sec 0.0)
                 (not (memq kind '(build expand)))
                 (>= elapsed-sec (- tgt-sec 20.0))))
        (and (> frame 0) (> tgt-sec 0.0) (>= elapsed-sec tgt-sec))))
  (define (goal->action g)
    (match-define (pro-bo-goal kind raw-sym tgt-cnt _ _ _) g)
    (define sym (normalize-cheese-bo-sym raw-sym))
    (case kind
      [(expand)
       (list 'expand (if (>= tgt-cnt 3) third-x nat-x) (if (>= tgt-cnt 3) third-y nat-y))]
      [(morph) (list 'morph sym)]
      [(research) (list 'research sym)]
      [(train) (list 'train sym)]
      [(build)
       (if (memq sym '(extractor refinery assimilator
                       barracks-techlab barracks-reactor
                       factory-techlab factory-reactor
                       starport-techlab starport-reactor))
           (list 'build sym)
           (list 'build sym (+ base-x 4.0) (+ base-y 4.0)))]
      [else (list 'build sym)]))
  (define active-goal
    (for/first ([g (in-list (build-order-spec-steps bo-spec))]
                #:when (and (not (goal-satisfied? g))
                            (goal-due? g)
                            (prereq-ready? (pro-bo-goal-prereq-ready-sym g))))
      g))
  (define-values (ready-acts res-min res-gas)
    (if (not active-goal)
        (values '() 0 0)
        (let* ([nsym (normalize-cheese-bo-sym (pro-bo-goal-target-sym active-goal))]
               [m-cost (sc2-min-cost nsym 0)]
               [g-cost (sc2-gas-cost nsym 0)]
               [s-cost (if (eq? (pro-bo-goal-kind active-goal) 'train) (sc2-supply-cost nsym 0) 0)])
          (if (and (>= minerals m-cost)
                   (>= gas g-cost)
                   (or (<= s-cost 0) (>= supply-left s-cost)))
              (values (list (goal->action active-goal)) 0 0)
              (values '() m-cost g-cost)))))
  (pro-bo-eval-result
   (cheese-build-spec-matchup cspec)
   active-goal
   ready-acts
   res-min
   res-gas
   target-workers
   target-army))

;; Filters BO steps by supply/clock time and selects reactive anti-rush BO specs when scouted.
(define (collect-due-bo-context race enemy-race frame effective-phase-supply
                                #:early-pool-or-rush? [early-pool-or-rush? #f]
                                #:variant [variant #f]
                                #:cheese-spec [cheese-spec #f])
  (define elapsed-sec (/ (exact->inexact frame) 22.4))
  (define active-spec
    (if (cheese-build-spec? cheese-spec)
        (cheese-build-spec-bo-spec cheese-spec)
        (select-reactive-build-order-spec
         race enemy-race
         #:early-pool-or-rush? (and early-pool-or-rush? #t)
         #:variant variant)))
  (define steps-so-far
    (filter (lambda (g)
              (or (>= effective-phase-supply (pro-bo-goal-min-supply g))
                  (and (> frame 0)
                       (> (exact->inexact (pro-bo-goal-target-sec g)) 0.0)
                       (>= elapsed-sec (exact->inexact (pro-bo-goal-target-sec g))))))
            (build-order-spec-steps active-spec)))
  (define due-upgs
    (if (and (> frame 0) (not (cheese-build-spec? cheese-spec)))
        (due-pro-upgrade-timings race enemy-race frame effective-phase-supply)
        '()))
  (define due-units
    (if (and (> frame 0) (not (cheese-build-spec? cheese-spec)))
        (due-pro-unit-timings race enemy-race frame effective-phase-supply)
        '()))
  (define due-timing-goals
    (append (map pro-upgrade-timing->bo-goal due-upgs)
            (map pro-unit-timing->bo-goal due-units)))
  (values elapsed-sec steps-so-far due-upgs due-units due-timing-goals))

(define (zerg-hive-t3-online? race bldg-counts)
  (and (eq? race 'Zerg)
       (> (bldg-count-equivalent bldg-counts 'hive) 0)
       (or (> (bldg-count-equivalent bldg-counts 'ultralisk-cavern) 0)
           (> (bldg-count-equivalent bldg-counts 'greater-spire) 0))))

(define (zerg-t3-obsolete-unbuilt? sym total-bldg-counts)
  (define nsym (normalize-brain-sym sym))
  (or (and (memq nsym '(roach-warren baneling-nest evolution-chamber))
           (= (bldg-count-equivalent total-bldg-counts nsym) 0))
      (eq? nsym 'burrow)
      (and (memq nsym '(glial-reconstitution tunneling-claws ravager roach))
           (= (bldg-count-equivalent total-bldg-counts 'roach-warren) 0))
      (and (memq nsym '(centrifical-hooks baneling))
           (= (bldg-count-equivalent total-bldg-counts 'baneling-nest) 0))
      (and (memq nsym '(zerg-melee-weapons-1 zerg-melee-weapons-2 zerg-melee-weapons-3
                        zerg-ground-armor-1 zerg-ground-armor-2 zerg-ground-armor-3
                        zerg-missile-weapons-1 zerg-missile-weapons-2 zerg-missile-weapons-3))
           (= (bldg-count-equivalent total-bldg-counts 'evolution-chamber) 0))))

;; Protoss T3 Robotics-Bay branch commitment: unbuilt orthogonal opening BO branches skip prereq repair.
(define (protoss-robo-t3-online? race bldg-counts)
  (and (eq? race 'Protoss)
       (> (bldg-count-equivalent bldg-counts 'robotics-bay) 0)))

(define (protoss-robo-t3-obsolete-unbuilt? sym total-bldg-counts)
  (define nsym (normalize-brain-sym sym))
  (or (and (memq nsym '(stargate oracle phoenix void-ray carrier tempest fleet-beacon))
           (= (bldg-count-equivalent total-bldg-counts 'stargate) 0))
      (and (memq nsym '(templar-archive high-templar archon psi-storm))
           (= (bldg-count-equivalent total-bldg-counts 'templar-archive) 0))))

;; Guards premature 3rd+ base Mirror-Mind expand directives before Protoss/Terran stabilize army & econ.
(define (depletion-or-mirror-expand-due? race active-bases workers depleting-bases
                                        mirror-min-bases under-attack? army-supply minerals)
  (and (not under-attack?)
       (>= workers (if (eq? race 'Zerg) 16 20))
       (or (> depleting-bases 0)
           (and (> mirror-min-bases active-bases)
                (or (< active-bases 2)
                    (eq? race 'Zerg)
                    (and (>= workers 42)
                         (>= army-supply 10))
                    (>= minerals 550))))))

;; Earlier Colossus tech unlock in PvT once >=52 supply and >=1 Immortal with Robotics Facility ready.
(define (pvt-immortal-robo-bay-due? race enemy-race eff-supply
                                    ready-bldg-counts total-bldg-counts unit-counts)
  (and (eq? race 'Protoss)
       (eq? enemy-race 'Terran)
       (>= eff-supply 52)
       (>= (unit-count-equivalent unit-counts 'immortal) 1)
       (> (bldg-count-equivalent ready-bldg-counts 'robotics-facility) 0)
       (= (bldg-count-equivalent total-bldg-counts 'robotics-bay) 0)))

;; Early worker-rush detector (`enemy-worker-cnt >= 4`, `enemy-combat-cnt == 0`, active local threat).
(define (compute-early-worker-rush-active? frame army-supply enemy-u-counts
                                           under-attack? enemy-threat-supply
                                           raw-mirror-signals)
  (define explicit-wr?
    (and (hash? raw-mirror-signals)
         (not (not (hash-ref raw-mirror-signals 'worker-rush-active? #f)))))
  (define opp-stopped-exp?
    (and (hash? raw-mirror-signals)
         (not (not (hash-ref raw-mirror-signals 'opp-stopped-expanding? #f)))))
  (define owm-wr-near
    (if (hash? raw-mirror-signals)
        (let ([v (hash-ref raw-mirror-signals 'enemy-workers-near-us 0)])
          (if (exact-integer? v) v 0))
        0))
  (define enemy-worker-cnt
    (+ (unit-count-equivalent enemy-u-counts 'probe)
       (unit-count-equivalent enemy-u-counts 'scv)
       (unit-count-equivalent enemy-u-counts 'drone)))
  (define enemy-combat-cnt
    (for/sum ([u (in-list '(zealot stalker adept immortal colossus disruptor high-templar dark-templar
                            archon sentry phoenix void-ray oracle tempest carrier mothership
                            marine marauder reaper siege-tank siege-tank-sieged hellion hellbat
                            cyclone widow-mine thor ghost viking-fighter banshee liberator battlecruiser
                            zergling baneling roach ravager hydralisk lurker lurker-burrowed
                            ultralisk mutalisk corruptor brood-lord))])
      (unit-count-equivalent enemy-u-counts u)))
  (and (= enemy-combat-cnt 0)
       (< army-supply 6)
       (or (and (< frame 5376)
                (or explicit-wr? (>= owm-wr-near 4)))
           (and (< frame 3360)
                (>= enemy-worker-cnt 4)
                (or under-attack?
                    (> enemy-threat-supply 0)
                    opp-stopped-exp?)))))

(define (early-worker-rush-suppressed-sym? race sym unit-counts army-supply [total-bldg-counts #f])
  (define nsym (normalize-brain-sym sym))
  (case race
    [(Terran)
     (or (not (not (memq nsym '(refinery command-center orbital-command factory
                                starport barracks-reactor barracks-techlab
                                engineering-bay armory reaper))))
         (and (hash? total-bldg-counts)
              (eq? nsym 'barracks)
              (>= (bldg-count-equivalent total-bldg-counts 'barracks) 1)
              (< (unit-count-equivalent unit-counts 'marine) 4)))]
    [(Zerg)
     (or (not (not (memq nsym '(hatchery extractor queen roach-warren baneling-nest
                                lair evolution-chamber spore-crawler))))
         (and (eq? nsym 'spine-crawler)
              (< (unit-count-equivalent unit-counts 'zergling) 6)))]
    [(Protoss)
     (or (and (< (unit-count-equivalent unit-counts 'zealot) 2)
              (not (not (memq nsym '(assimilator cybernetics-core nexus
                                     forge stargate twilight-council robotics-facility
                                     warp-gate-research)))))
         (and (hash? total-bldg-counts)
              (eq? nsym 'gateway)
              (>= (+ (bldg-count-equivalent total-bldg-counts 'gateway)
                     (bldg-count-equivalent total-bldg-counts 'warp-gate)) 1)
              (< (unit-count-equivalent unit-counts 'zealot) 3)))]
    [else #f]))

;; Protoss air upgrades require both `stargate > 0` and `protoss-air-combat-cnt >= 3`.
(define (protoss-air-upgrade-gate-ok? sym total-bldg-counts unit-counts)
  (define nsym (normalize-brain-sym sym))
  (if (memq nsym '(protoss-air-weapons-1 protoss-air-weapons-2 protoss-air-weapons-3
                   protoss-air-armor-1 protoss-air-armor-2 protoss-air-armor-3))
      (and (> (bldg-count-equivalent total-bldg-counts 'stargate) 0)
           (>= (+ (unit-count-equivalent unit-counts 'void-ray)
                  (unit-count-equivalent unit-counts 'carrier)
                  (unit-count-equivalent unit-counts 'tempest)
                  (unit-count-equivalent unit-counts 'phoenix)
                  (unit-count-equivalent unit-counts 'oracle))
               3))
      #t))

(struct dyn-plan-ctx
  (all-upgs benchmark-targets
   has-robo? has-ready-armory? enemy-cap-air? enemy-cap-air-ground-aa?
   desired-thors air-fleet-cnt ship-weap-due?
   zvp-stargate-threat? keep-spire-aa? aa-effective? pvt-fast-kiter-threat? tvp-cannon-contain?
   desired-spores has-lair-or-hive-ready? desired-overseers desired-droppers
   gas-bldg-sym total-gas-bldgs suppress-tvp-extra-rax?
   crisis-defer? severe-crisis-static-def? defer-stargate?
   early-zero-army-attack? root-combat-facility-ready? early-worker-rush-active? under-early-rush-crisis?
   supply-sym hard-supply-block? zero-supply-provider-lockout? supply-lockout-active?
   total-townhalls steps-so-far due-timing-goals repaired-prereqs
   post-bo-goals post-bo-deviation))

;; Non-cloak lone-StarportTechLab suppression (0 cloak units + <= 1 SPTL + Raven/heavy ground/past 6:00).
(define (enemy-noncloak-terran-sptl-only? enemy-race frame enemy-u-counts enemy-b-counts)
  (and (eq? enemy-race 'Terran)
       (= (unit-count-equivalent enemy-u-counts 'banshee) 0)
       (= (unit-count-equivalent enemy-u-counts 'ghost) 0)
       (= (bldg-count-equivalent enemy-b-counts 'ghost-academy) 0)
       (= (+ (unit-count-equivalent enemy-u-counts 'widow-mine)
             (unit-count-equivalent enemy-u-counts 'widow-mine-burrowed))
          0)
       (not (and (hash? enemy-u-counts)
                 (ormap (lambda (s) (> (hash-ref enemy-u-counts s 0) 0))
                        '(lurker-burrowed widow-mine-burrowed roach-burrowed baneling-burrowed
                          zergling-burrowed infestor-burrowed swarm-host-burrowed ultralisk-burrowed
                          drone-burrowed queen-burrowed hydralisk-burrowed ravager-burrowed))))
       (let ([sptl-cnt (bldg-count-equivalent enemy-b-counts 'starport-techlab)]
             [ground-cnt
              (for/sum ([u (in-list '(marine marauder reaper hellion hellbat cyclone
                                      siege-tank siege-tank-sieged thor))])
                (unit-count-equivalent enemy-u-counts u))])
         (and (<= sptl-cnt 1)
              (or (> (unit-count-equivalent enemy-u-counts 'raven) 0)
                  (>= ground-cnt 12)
                  (and (= sptl-cnt 1) (> frame 8064)))))))

;; Pure Zerg opponent with observed units and zero flying combat units or Spire never triggers Spire escrow.
(define (enemy-zvz-passive-air-only? enemy-race enemy-u-counts enemy-b-counts)
  (and (eq? enemy-race 'Zerg)
       (hash? enemy-u-counts)
       (> (hash-count enemy-u-counts) 0)
       (= (for/sum ([u (in-list '(mutalisk corruptor brood-lord broodlord viper))])
            (unit-count-equivalent enemy-u-counts u))
          0)
       (or (not (hash? enemy-b-counts))
           (and (= (bldg-count-equivalent enemy-b-counts 'spire) 0)
                (= (bldg-count-equivalent enemy-b-counts 'greater-spire) 0)))))

;; Synthesizes the live 5-track `dynamic-macro-plan` plus reusable per-step context.
(define (synthesize-dynamic-macro-plan/ctx state
                                         #:enemy-unit-counts [override-enemy-unit-counts #f]
                                         #:enemy-building-counts [override-enemy-building-counts #f]
                                         #:enemy-wall-open? [override-enemy-wall-open? 'unset]
                                         #:enemy-wall-assessment [override-enemy-wall-assessment #f]
                                         #:total-adepts-produced [override-total-adepts-produced #f]
                                         #:total-zerglings-produced [override-total-zerglings-produced #f]
                                         #:cheese-spec [cheese-spec #f]
                                         #:min-base-half-deplete-sec [override-min-half-deplete-sec #f]
                                         #:expiring-base-count [override-expiring-bases #f]
                                         #:enemy-anti-counter-hint [override-anti-counter-hint #f])
  (define enemy-u-counts
    (or (and (hash? override-enemy-unit-counts) override-enemy-unit-counts)
        (macro-world-state-enemy-unit-counts state)))
  (define enemy-b-counts
    (or (and (hash? override-enemy-building-counts) override-enemy-building-counts)
        (macro-world-state-enemy-building-counts state)))
  (define ws-enemy-wall-assessment
    (or override-enemy-wall-assessment
        (macro-world-state-enemy-wall-assessment state)))
  (define ws-enemy-wall-open?
    (cond
      [(boolean? override-enemy-wall-open?) override-enemy-wall-open?]
      [override-enemy-wall-assessment
       (enemy-wall-assessment->open? override-enemy-wall-assessment)]
      [else (macro-world-state-enemy-wall-open? state)]))
  (define ws-total-adepts-produced
    (or (and (real? override-total-adepts-produced)
             (max 0 (inexact->exact (floor override-total-adepts-produced))))
        (macro-world-state-total-adepts-produced state)))
  (define ws-total-zerglings-produced
    (or (and (real? override-total-zerglings-produced)
             (max 0 (inexact->exact (floor override-total-zerglings-produced))))
        (macro-world-state-total-zerglings-produced state)))
  (match-define (macro-world-state
                 race enemy-race frame minerals gas
                 supply-used supply-cap supply-left pending-supply
                 workers active-bases
                 gas-harvesters mineral-harvesters
                 ready-bldg-counts total-bldg-counts unit-counts
                 researched-upgrades pending-upgrades open-facility-slots
                 army-supply enemy-threat-supply
                 under-attack? requires-anti-air? requires-detection? supply-at-risk?
                 peak-supply-reached
                 base-x base-y nat-x nat-y third-x third-y)
    state)

  (define (u# s) (unit-count-equivalent unit-counts s))
  (define (eu# s) (unit-count-equivalent enemy-u-counts s))
  (define (rb# s) (bldg-count-equivalent ready-bldg-counts s))
  (define (tb# s) (bldg-count-equivalent total-bldg-counts s))
  (define (eb# s) (bldg-count-equivalent enemy-b-counts s))
  (define (u? s) (> (u# s) 0))
  (define (eu? s) (> (eu# s) 0))
  (define (rb? s) (> (rb# s) 0))
  (define (tb? s) (> (tb# s) 0))
  (define (eb? s) (> (eb# s) 0))
  (define (u#sum . syms) (for/sum ([s (in-list syms)]) (u# s)))
  (define (eu#sum . syms) (for/sum ([s (in-list syms)]) (eu# s)))
  (define (ready-gw#) (+ (rb# 'gateway) (rb# 'warp-gate)))
  (define (total-gw#) (+ (tb# 'gateway) (tb# 'warp-gate)))
  (define (spire-ready?) (or (rb? 'spire) (rb? 'greater-spire)))
  (define (spire-total?) (or (tb? 'spire) (tb? 'greater-spire)))
  (define effective-phase-supply (max supply-used peak-supply-reached))
  (define all-upgs (remove-duplicates (append researched-upgrades pending-upgrades) eq?))
  (define raw-mirror-signals (macro-world-state-mirror-signals state))
  (define ws-depleting-bases (macro-world-state-depleting-bases state))
  (define ws-natural-blocked? (macro-world-state-natural-blocked? state))
  (define eff-req-aa?
    (and (or requires-anti-air?
             (and (hash? raw-mirror-signals)
                  (eq? (hash-ref raw-mirror-signals 'mirror-requires-anti-air? #f) #t)))
         (not (enemy-passive-only-air? enemy-u-counts enemy-b-counts))
         (not (enemy-zvz-passive-air-only? enemy-race enemy-u-counts enemy-b-counts))))
  (define eff-req-det?
    (and (or requires-detection?
             (and (hash? raw-mirror-signals)
                  (eq? (hash-ref raw-mirror-signals 'mirror-requires-detection? #f) #t)))
         (not (enemy-passive-only-cloak? enemy-u-counts enemy-b-counts))
         (not (enemy-noncloak-terran-sptl-only? enemy-race frame enemy-u-counts enemy-b-counts))))
  (define enemy-bases-est
    (max 1
         (if (and (hash? raw-mirror-signals) (real? (hash-ref raw-mirror-signals 'enemy-bases #f)))
             (inexact->exact (floor (hash-ref raw-mirror-signals 'enemy-bases 1)))
             1)
         (eb# 'hatchery)
         (eb# 'lair)
         (eb# 'hive)
         (eb# 'command-center)
         (eb# 'orbital-command)
         (eb# 'planetary-fortress)
         (eb# 'nexus)))
  (define enemy-gas-est
    (max (if (and (hash? raw-mirror-signals) (real? (hash-ref raw-mirror-signals 'enemy-gas-count #f)))
             (inexact->exact (floor (hash-ref raw-mirror-signals 'enemy-gas-count 0)))
             0)
         (eb# 'extractor)
         (eb# 'refinery)
         (eb# 'assimilator)))
  (define opp-commitment-ht
    (let ([ext (and (hash? raw-mirror-signals) (hash-ref raw-mirror-signals 'opp-commitment-ht #f))])
      (if (hash? ext)
          ext
          (evaluate-opponent-opportunity-cost-commitment
           enemy-u-counts enemy-b-counts frame enemy-bases-est enemy-gas-est))))
  (define opp-dominant-path (hash-ref opp-commitment-ht 'dominant-path 'none))
  (define opp-hard-override? (eq? (hash-ref opp-commitment-ht 'hard-override-build-order? #f) #t))
  (define opp-cap-air-override?
    (and opp-hard-override? (eq? opp-dominant-path 'capital-air-fleet)))
  (define opp-rec-counters (hash-ref opp-commitment-ht 'recommended-counter-units '()))
  (define opp-suppressed-units
    (map normalize-brain-sym (hash-ref opp-commitment-ht 'suppressed-non-counter-units '())))
  (define raw-peak-workers (and (hash? raw-mirror-signals) (hash-ref raw-mirror-signals 'peak-workers #f)))
  (define raw-peak-bases (and (hash? raw-mirror-signals) (hash-ref raw-mirror-signals 'peak-bases #f)))
  (define raw-peak-army (and (hash? raw-mirror-signals) (hash-ref raw-mirror-signals 'peak-army-supply #f)))
  (define loss-metrics-ht
    (hasheq 'workers workers
            'peak-workers (if (real? raw-peak-workers) (max workers raw-peak-workers) workers)
            'active-bases active-bases
            'peak-bases (if (real? raw-peak-bases) (max active-bases raw-peak-bases) active-bases)
            'supply-used supply-used
            'peak-supply-reached peak-supply-reached
            'army-supply army-supply
            'peak-army-supply (if (real? raw-peak-army) (max army-supply raw-peak-army) army-supply)
            'enemy-threat-supply enemy-threat-supply
            'frame frame))
  (define loss-recovery-ht
    (let ([ext (and (hash? raw-mirror-signals) (hash-ref raw-mirror-signals 'loss-recovery-ht #f))])
      (if (hash? ext)
          ext
          (evaluate-loss-recovery-macro-mode loss-metrics-ht))))
  (define loss-recovery-mode (hash-ref loss-recovery-ht 'mode 'none))
  (define lr-unlock-locked-path? (eq? (hash-ref loss-recovery-ht 'unlock-locked-path? #f) #t))
  (define slice15-unlock-locked-path? (or lr-unlock-locked-path? opp-hard-override?))
  (define sg-world-ht
    (let* ([h0 (macro-world-state->ledger-hash state)]
           [h1 (hash-set h0 'requires-anti-air? (or eff-req-aa? opp-cap-air-override?))]
           [h2 (hash-set h1 'requires-detection? eff-req-det?)])
      (if slice15-unlock-locked-path?
          (hash-set (hash-set h2 'unlock-locked-path? #t) 'opp-commitment-ht opp-commitment-ht)
          h2)))
  (define raw-post-bo-goals
    (evaluate-post-bo-strategic-goals sg-world-ht enemy-u-counts raw-mirror-signals))
  (define post-bo-goals
    (if (or slice15-unlock-locked-path? opp-cap-air-override?)
        (let* ([cur-supp (hash-ref raw-post-bo-goals 'suppressed-units '())]
               [keep-syms (if opp-cap-air-override?
                              (append (map normalize-brain-sym opp-rec-counters)
                                      '(spire corruptor queen spore-crawler viper zerg-flyer-armor-1
                                        starport viking-fighter raven thor cyclone missile-turret
                                        stargate void-ray tempest stalker high-templar archon shield-battery photon-cannon))
                              (map normalize-brain-sym opp-rec-counters))]
               [new-supp (filter (lambda (s) (not (memq (normalize-brain-sym s) keep-syms))) cur-supp)]
               [g1 (hash-set raw-post-bo-goals 'suppressed-units new-supp)]
               [g2 (if slice15-unlock-locked-path?
                       (hash-set (hash-set g1 'unlock-locked-path? #t) 'locked-path #f)
                       g1)])
          g2)
        raw-post-bo-goals))
  (define post-bo-deviation (hash-ref post-bo-goals 'deviation (hasheq)))
  (define post-bo-deviated? (eq? (hash-ref post-bo-goals 'deviated? #f) #t))
  (define post-bo-phase? (eq? (hash-ref post-bo-goals 'post-bo-phase? #f) #t))
  (define suppress-opening-harass?
    (eq? (hash-ref post-bo-goals 'suppress-opening-harass? #f) #t))
  (define sg-suppressed-units (hash-ref post-bo-goals 'suppressed-units '()))
  (define sg-unit-caps (hash-ref post-bo-goals 'unit-caps (hasheq)))
  (define sg-rec-units (hash-ref post-bo-goals 'recommended-units (hasheq)))
  (define sg-rec-upgs (hash-ref post-bo-goals 'recommended-upgrades '()))
  (define sg-desired-bases (hash-ref post-bo-goals 'desired-bases active-bases))
  (define sg-upg-escalation? (eq? (hash-ref post-bo-goals 'upgrade-escalation-active? #f) #t))
  (define sg-upg-mult (exact->inexact (hash-ref post-bo-goals 'upgrade-priority-multiplier 1.0)))
  (define sg-scenario-weights
    (and (hash? raw-mirror-signals)
         (let ([sw (hash-ref raw-mirror-signals 'scenario-weights #f)])
           (and (pair? sw) sw))))
  (define sg-threat-covered?
    (if (and (hash? raw-mirror-signals)
             (boolean? (hash-ref raw-mirror-signals 'threat-covered? 'unset)))
        (hash-ref raw-mirror-signals 'threat-covered?)
        #t))
  (define sg-desired-upg-bays
    (max (hash-ref post-bo-goals 'desired-upgrade-bays 1)
         (pro-desired-upgrade-bays race active-bases workers
                                   #:scenario-weights sg-scenario-weights
                                   #:threat-covered? sg-threat-covered?)))
  (define sg-desired-upg-bay-sym (hash-ref post-bo-goals 'desired-upgrade-bay-sym #f))
  (define sg-high-bank-inject? (eq? (hash-ref post-bo-goals 'high-bank-macro-inject? #f) #t))
  (define sg-macro-inject-structs (hash-ref post-bo-goals 'macro-inject-structures '()))
  (define sg-mirror-min-bases (hash-ref post-bo-goals 'mirror-recommended-min-bases 0))
  (define raw-enemy-heavy-cap-air-plan?
    (or (protoss-enemy-capital-air? enemy-u-counts)
        opp-cap-air-override?
        (eu? 'tempest)
        (eu? 'carrier)
        (eu? 'battlecruiser)
        (eu? 'mothership)
        (eb? 'fusion-core)
        (eb? 'fleet-beacon)))
  (define enemy-heavy-cap-air-plan?
    (enemy-cap-air-latch-update! race enemy-race frame raw-enemy-heavy-cap-air-plan?))
  (define (sg-unit-allowed? raw-sym [cur-cnt #f])
    (define nsym (normalize-brain-sym raw-sym))
    (define phoenix-vs-banshee-exempt?
      (and (eq? race 'Protoss)
           (eq? nsym 'phoenix)
           (not enemy-heavy-cap-air-plan?)
           (or (>= (eu# 'banshee) 1) (>= (eu#sum 'phoenix 'mutalisk 'oracle) 4)
               (and (eq? enemy-race 'Protoss) (or (>= (eu# 'phoenix) 1) (eb? 'stargate)))
               (and eff-req-det? eff-req-aa?))))
    (define zerg-anti-tank-exempt?
      (and (eq? race 'Zerg)
           (>= (+ (eu# 'siege-tank) (eu# 'siege-tank-sieged)) 2) ; pro-data: >=2 enemy Siege Tanks exempt Roach/Ravager/T3 counters
           (memq nsym '(roach ravager viper brood-lord corruptor))))
    (and (not (and (eq? race 'Protoss) (eq? nsym 'phoenix) enemy-heavy-cap-air-plan?))
         (or phoenix-vs-banshee-exempt?
             zerg-anti-tank-exempt?
             (not (memq nsym sg-suppressed-units)))
         (or phoenix-vs-banshee-exempt?
             zerg-anti-tank-exempt?
             (not (hash-has-key? sg-unit-caps nsym))
             (let ([cap (hash-ref sg-unit-caps nsym 999)]
                   [have (or cur-cnt (u# nsym))])
               (< have cap)))))
  (define benchmark-targets
    (normalized-pro-unit-benchmarks race enemy-race frame active-bases))
  (define has-robo? (tb? 'robotics-facility))
  (define has-ready-armory? (rb? 'armory))
  (define enemy-cap-air? enemy-heavy-cap-air-plan?)
  (define enemy-cap-air-ground-aa? (terran-enemy-capital-air-with-ground-aa? enemy-u-counts))
  (define desired-thors (terran-desired-thor-cap enemy-u-counts))
  (define air-fleet-cnt (terran-air-fleet-count unit-counts))
  (define ship-weap-due?
    (terran-ship-weapons-due? race air-fleet-cnt has-ready-armory? all-upgs))
  (define zvp-stargate-threat?
    (and (eq? race 'Zerg)
         (zerg-enemy-stargate-air-threat? enemy-u-counts enemy-b-counts enemy-race eff-req-aa?)))
  (define keep-spire-aa?
    (and (eq? race 'Zerg)
         (zerg-enemy-air-spire-needed? enemy-u-counts enemy-b-counts enemy-race eff-req-aa?)))
  (define aa-effective?
    (or eff-req-aa?
        zvp-stargate-threat?
        (and (eq? race 'Zerg) (or keep-spire-aa? enemy-cap-air?))))
  (define pvt-fast-kiter-threat?
    (and (eq? race 'Protoss)
         (eq? enemy-race 'Terran)
         (protoss-enemy-fast-kiter-threat? enemy-u-counts)))
  (define tvp-cannon-contain?
    (terran-enemy-cannon-contain? race enemy-race enemy-u-counts enemy-b-counts))
  (define desired-spores
    (if (eq? race 'Zerg)
        (desired-zerg-spore-count active-bases enemy-u-counts enemy-b-counts enemy-race
                                  eff-req-aa? eff-req-det?)
        0))
  (define has-lair-or-hive-ready? (or (rb? 'lair) (rb? 'hive)))
  (define enemy-widow-mine-cnt-plan (+ (eu# 'widow-mine) (eu# 'widow-mine-burrowed)))
  (define desired-overseers
    (if (eq? race 'Zerg)
        (desired-zerg-overseer-count active-bases army-supply has-lair-or-hive-ready? eff-req-det?
                                     #:enemy-widow-mines enemy-widow-mine-cnt-plan)
        0))
  (define desired-droppers
    (if (eq? race 'Zerg)
        (let ([raw (desired-zerg-overlord-transport-count active-bases army-supply workers has-lair-or-hive-ready? under-attack?)])
          (if (eq? enemy-race 'Zerg)
              (if (and (>= active-bases 3)
                       (>= army-supply 75)
                       (<= enemy-threat-supply 0)
                       (not under-attack?))
                  (min 2 raw)
                  0)
              (min 3 raw)))
        0))
  (define gas-bldg-sym
    (case race [(Zerg) 'extractor] [(Terran) 'refinery] [else 'assimilator]))
  (define total-gas-bldgs (tb# gas-bldg-sym))
  (define suppress-tvp-extra-rax?
    (suppress-terran-extra-barracks-for-tvp-factory?
     race enemy-race
     (tb# 'barracks)
     (tb# 'factory)
     (u# 'siege-tank)
     minerals frame total-gas-bldgs gas
     enemy-u-counts enemy-b-counts))
  (define crisis-defer?
    (crisis-defense-tech-defer-active? under-attack? army-supply enemy-threat-supply workers))
  (define severe-crisis-static-def?
    (and crisis-defer?
         (or (>= army-supply 4) (>= minerals 200))
         (or (< workers 32)
             (< army-supply (* 0.8 enemy-threat-supply))
             (< army-supply 16))))
  (define enemy-air-combat-cnt-plan
    (for/sum ([u (in-list '(mutalisk corruptor brood-lord phoenix oracle void-ray
                            carrier tempest mothership banshee liberator
                            viking-fighter battlecruiser))])
      (eu# u)))
  (define defer-stargate?
    (and (not (and (eq? race 'Protoss)
                   (or enemy-cap-air?
                       (>= (+ (eu# 'swarm-host) (eu# 'swarm-host-mp) (eu# 'swarm-host-burrowed-mp)) 3) ; physics: >=3 Swarm Hosts require mobile air punishers
                       (and eff-req-aa? (>= enemy-air-combat-cnt-plan 3)))))
         (or has-robo? (and (not eff-req-aa?) (not enemy-cap-air?)))))
  (define live-slots? (hash? open-facility-slots))
  (define peaceful? (and (not under-attack?) (<= enemy-threat-supply 0)))
  (define early-zero-army-attack?
    (and (or under-attack? (> enemy-threat-supply 0))
         (= army-supply 0)))
  (define root-combat-facility-ready?
    (case race
      [(Zerg) (rb? 'spawning-pool)]
      [(Terran) (rb? 'barracks)]
      [else (> (ready-gw#) 0)]))
  (define early-enemy-combat-arrived?
    (and (< frame 3360)
         (or under-attack?
             (>= enemy-threat-supply 2)
             (>= (eu# 'zergling) 6)
             (and (>= (eu# 'zergling) 4)
                  (or (> enemy-threat-supply 0) (< frame 2688)))
             (and (>= (eu# 'zergling) 2) (> enemy-threat-supply 0))
             (>= (eu# 'zealot) 2)
             (and (>= (eu# 'zealot) 1) (> enemy-threat-supply 0))
             (>= (eu# 'marine) 2)
             (>= (eu# 'marauder) 1))))
  (define tvz-sealed-wall-light-lings-ok?
    (and (eq? race 'Terran)
         (eq? enemy-race 'Zerg)
         (>= frame 1680)
         (not under-attack?)
         (<= enemy-threat-supply 3.0)
         (<= (eu# 'zergling) 6)
         (= (eu# 'roach) 0)
         (= (eu# 'ravager) 0)
         (= (eu# 'baneling) 0)
         (>= (tb# 'supply-depot) 2)
         (>= (tb# 'barracks) 1)
         (>= (tb# 'refinery) 1)
         (or (>= (u# 'marine) 1)
             (>= minerals 200))))
  (define early-worker-rush-active?
    (compute-early-worker-rush-active?
     frame army-supply enemy-u-counts under-attack? enemy-threat-supply raw-mirror-signals))
  (define under-early-rush-crisis?
    (or early-worker-rush-active?
        (and (< frame 3360)
             (not tvz-sealed-wall-light-lings-ok?)
             (or under-attack?
                 (>= enemy-threat-supply 3.0)
                 (>= (eu# 'zergling) 6)
                 (and (>= (eu# 'zergling) 4)
                      (or (> enemy-threat-supply 0)
                          (< frame 2688)))
                 (and (>= (eu# 'zergling) 2) (>= enemy-threat-supply 1.0) (< army-supply 4))))))
  (define plan-supply-sym
    (case race [(Zerg) 'overlord] [(Terran) 'supply-depot] [else 'pylon]))
  (define plan-cur-supply-cnt
    (case race
      [(Zerg) (u# 'overlord)]
      [(Terran) (tb# 'supply-depot)]
      [else (tb# 'pylon)]))
  (define plan-total-townhalls
    (count-effective-townhalls race active-bases ready-bldg-counts total-bldg-counts))
  (define plan-zero-townhall-rebuild?
    (zero-townhall-destroyed-state? race workers ready-bldg-counts total-bldg-counts open-facility-slots))
  (define hard-supply-block?
    (and (not plan-zero-townhall-rebuild?)
         (< supply-cap 200)
         (<= pending-supply 0)
         (or (<= supply-left 0)
             (>= supply-used supply-cap))))
  (define zero-supply-provider-lockout?
    (and (not plan-zero-townhall-rebuild?)
         (< supply-cap 200)
         (<= pending-supply 0)
         (<= supply-left 1)
         (<= supply-cap (* 15 (max 1 active-bases)))
         (or (and (eq? race 'Protoss) (= (tb# 'pylon) 0) (>= supply-used 14))
             (and (eq? race 'Terran) (= (tb# 'supply-depot) 0) (>= supply-used 14)))))
  (define supply-lockout-active?
    (or hard-supply-block? zero-supply-provider-lockout?))

  (define scouted-early-pool-or-rush?
    (or under-early-rush-crisis?
        (and (< frame 1904)
             (eb? 'spawning-pool))
        (and (< frame 3200)
             (or (>= enemy-threat-supply 2.0)
                 (and (>= (eu# 'zergling) 4)
                      (or (< frame 2688) (> enemy-threat-supply 0)))))))
  (define-values (elapsed-sec raw-steps-so-far due-upgs due-units due-timing-goals)
    (collect-due-bo-context race enemy-race frame effective-phase-supply
                            #:early-pool-or-rush? scouted-early-pool-or-rush?
                            #:cheese-spec cheese-spec))
  (define custom-due-bo-steps
    (if (and (hash? raw-mirror-signals) (list? (hash-ref raw-mirror-signals 'bo-steps #f)))
        (filter (lambda (g)
                  (and (pro-bo-goal? g)
                       (or (>= effective-phase-supply (pro-bo-goal-min-supply g))
                           (and (> frame 0)
                                (> (exact->inexact (pro-bo-goal-target-sec g)) 0.0)
                                (>= elapsed-sec (exact->inexact (pro-bo-goal-target-sec g)))))))
                (hash-ref raw-mirror-signals 'bo-steps '()))
        '()))
  (define steps-so-far (append raw-steps-so-far custom-due-bo-steps))
  (define plan-believed-opp-army (extract-believed-opp-army-supply raw-mirror-signals))
  (define zerg-t3-on? (zerg-hive-t3-online? race ready-bldg-counts))
  (define protoss-robo-t3-on? (protoss-robo-t3-online? race ready-bldg-counts))
  (define (plan-repair-goal-obsolete? g)
    (define gsym (pro-bo-goal-target-sym g))
    (or (and zerg-t3-on? (zerg-t3-obsolete-unbuilt? gsym total-bldg-counts))
        (and protoss-robo-t3-on? (protoss-robo-t3-obsolete-unbuilt? gsym total-bldg-counts))))
  (define filtered-repair-goals
    (if (or zerg-t3-on? protoss-robo-t3-on?)
        (filter (lambda (g) (not (plan-repair-goal-obsolete? g))) steps-so-far)
        steps-so-far))
  (define repaired-prereqs
    (filter (lambda (sym)
              (and (not (and zerg-t3-on? (zerg-t3-obsolete-unbuilt? sym total-bldg-counts)))
                   (not (crisis-deferred-sym? (normalize-brain-sym sym) crisis-defer?
                                              #:defer-stargate? defer-stargate?
                                              #:keep-ship-weapons? ship-weap-due?
                                              #:keep-spire-aa? keep-spire-aa?))))
            (find-all-broken-tech-dependencies
             race ready-bldg-counts total-bldg-counts
             #:active-goals filtered-repair-goals)))
  (define ctx-out
    (dyn-plan-ctx
     all-upgs benchmark-targets
     has-robo? has-ready-armory? enemy-cap-air? enemy-cap-air-ground-aa?
     desired-thors air-fleet-cnt ship-weap-due?
     zvp-stargate-threat? keep-spire-aa? aa-effective? pvt-fast-kiter-threat? tvp-cannon-contain?
     desired-spores has-lair-or-hive-ready? desired-overseers desired-droppers
     gas-bldg-sym total-gas-bldgs suppress-tvp-extra-rax?
     crisis-defer? severe-crisis-static-def? defer-stargate?
     early-zero-army-attack? root-combat-facility-ready? early-worker-rush-active? under-early-rush-crisis?
     plan-supply-sym hard-supply-block? zero-supply-provider-lockout? supply-lockout-active?
     plan-total-townhalls steps-so-far due-timing-goals repaired-prereqs
     post-bo-goals post-bo-deviation))

  (define terran-bio-sup-plan
    (if (eq? race 'Terran)
        (+ (u# 'marine) (* 2 (u# 'marauder)) (* 2 (u# 'ghost)) (u# 'reaper))
        0))
  (define terran-medivac-bio-cap-plan
    (let ([raw (min 6 (max (if (>= terran-bio-sup-plan 6) 1 0)
                           (quotient terran-bio-sup-plan 5)))])
      (if (< terran-bio-sup-plan 14) (min 2 raw) raw)))
  (define-values (raw-goal-specs slice15-defense-stabilized?)
    (synthesize-plan-goal-specs
     *PMB-PLAN-SYNTH-OPS*
     (plan-synth-input
      race
      enemy-race
      frame
      minerals
      gas
      supply-used
      workers
      active-bases
      ready-bldg-counts
      total-bldg-counts
      unit-counts
      researched-upgrades
      pending-upgrades
      open-facility-slots
      army-supply
      enemy-threat-supply
      under-attack?
      requires-detection?
      enemy-u-counts
      enemy-b-counts
      ws-enemy-wall-assessment
      ws-enemy-wall-open?
      ws-total-adepts-produced
      ws-total-zerglings-produced
      effective-phase-supply
      all-upgs
      raw-mirror-signals
      ws-depleting-bases
      ws-natural-blocked?
      eff-req-aa?
      eff-req-det?
      opp-cap-air-override?
      opp-rec-counters
      loss-recovery-ht
      loss-recovery-mode
      post-bo-goals
      post-bo-deviated?
      suppress-opening-harass?
      sg-unit-caps
      sg-rec-units
      sg-rec-upgs
      sg-desired-bases
      sg-upg-escalation?
      sg-upg-mult
      sg-desired-upg-bays
      sg-desired-upg-bay-sym
      sg-high-bank-inject?
      sg-macro-inject-structs
      sg-mirror-min-bases
      sg-unit-allowed?
      benchmark-targets
      has-ready-armory?
      enemy-cap-air?
      enemy-cap-air-ground-aa?
      desired-thors
      ship-weap-due?
      zvp-stargate-threat?
      keep-spire-aa?
      aa-effective?
      pvt-fast-kiter-threat?
      tvp-cannon-contain?
      desired-spores
      has-lair-or-hive-ready?
      desired-overseers
      desired-droppers
      total-gas-bldgs
      suppress-tvp-extra-rax?
      crisis-defer?
      severe-crisis-static-def?
      enemy-air-combat-cnt-plan
      defer-stargate?
      live-slots?
      peaceful?
      early-zero-army-attack?
      root-combat-facility-ready?
      early-enemy-combat-arrived?
      early-worker-rush-active?
      under-early-rush-crisis?
      plan-supply-sym
      plan-cur-supply-cnt
      plan-total-townhalls
      plan-zero-townhall-rebuild?
      supply-lockout-active?
      steps-so-far
      elapsed-sec
      due-upgs
      due-units
      plan-believed-opp-army
      zerg-t3-on?
      repaired-prereqs
      terran-medivac-bio-cap-plan)
     #:min-base-half-deplete-sec override-min-half-deplete-sec
     #:expiring-base-count override-expiring-bases
     #:enemy-anti-counter-hint override-anti-counter-hint))
  (define all-nodes
    (for/list ([spec (in-list (reverse raw-goal-specs))])
      (match-define (list id track kind tgt-cnt w reason) spec)
      (define base-node
        (translate-goal-to-next-action id track kind tgt-cnt w reason
                                       ready-bldg-counts total-bldg-counts unit-counts
                                       researched-upgrades pending-upgrades))
      (define w-sym (case race [(Zerg) 'drone] [(Terran) 'scv] [else 'probe]))
      (define th-sym (case race [(Zerg) 'hatchery] [(Terran) 'command-center] [else 'nexus]))
      (define min-exp-workers (if (eq? race 'Zerg) 14 16))
      (cond
        ;; If expansion goal is structurally ready below `min-exp-workers`, translate into worker recovery.
        [(and (eq? kind 'expand)
              (eq? (plan-goal-node-status base-node) 'actionable-now)
              (< workers min-exp-workers))
         (struct-copy plan-goal-node base-node
                      [status 'needs-prereq]
                      [next-action-sym w-sym])]
        ;; If a gas-building goal exceeds `2 * active-bases` available geysers, it requires an expansion first!
        [(and (memq id '(extractor refinery assimilator))
              (not (eq? (plan-goal-node-status base-node) 'satisfied))
              (> tgt-cnt (gas-building-cap active-bases)))
         (struct-copy plan-goal-node base-node
                      [status 'needs-prereq]
                      [next-action-sym (if (< workers min-exp-workers) w-sym th-sym)])]
        ;; Below 13 workers with Pool ready, translate non-survival build goals into Drone recovery first.
        [(and (eq? race 'Zerg)
              (eq? kind 'build)
              (eq? (plan-goal-node-status base-node) 'actionable-now)
              (< workers 13)
              (tb? 'spawning-pool)
              (not (memq id '(spawning-pool spine-crawler spore-crawler)))
              (or (not (eq? id 'extractor)) (tb? 'extractor)))
         (struct-copy plan-goal-node base-node
                      [status 'needs-prereq]
                      [next-action-sym 'drone])]
        [else base-node])))

  ;; Filter unauthorized T3 tech nodes before building `plan-next-actions-ht` / `bo-goal-sym`.
  (define (plan-node-t3-authorized? n)
    (define (sym-ok? s)
      (or (not s)
          (not live-slots?)
          (let ([ns (normalize-brain-sym s)])
            (or (not (memq ns T3-TECH-STRUCT-SYMS))
                (t3-tech-authorized?
                 ns
                 #:race race #:enemy-race enemy-race
                 #:active-bases active-bases #:workers workers
                 #:army-supply army-supply #:gas gas
                 #:total-gas-bldgs total-gas-bldgs
                 #:believed-opp-army plan-believed-opp-army
                 #:ready-bldg-counts ready-bldg-counts
                 #:total-bldg-counts total-bldg-counts
                 #:enemy-unit-counts enemy-u-counts
                 #:steps-so-far steps-so-far
                 #:post-bo-goals post-bo-goals
                 #:mirror-signals raw-mirror-signals
                 #:effective-phase-supply effective-phase-supply
                 #:under-attack? under-attack?
                 #:enemy-threat-supply enemy-threat-supply
                 #:under-early-rush-crisis? under-early-rush-crisis?
                 #:crisis-defer? crisis-defer?
                 #:enemy-cap-air? enemy-cap-air?
                 #:opp-cap-air-override? opp-cap-air-override?
                 #:repaired-prereq? (and (ormap (lambda (r) (same-brain-sym? ns r)) repaired-prereqs) #t))))))
    (and (sym-ok? (plan-goal-node-id n))
         (sym-ok? (plan-goal-node-next-action-sym n))))

  (define active-nodes
    (filter (lambda (n)
              (and (not (eq? (plan-goal-node-status n) 'satisfied))
                   (plan-node-t3-authorized? n)
                   (not (crisis-deferred-sym?
                         (normalize-brain-sym (plan-goal-node-id n))
                         crisis-defer?
                         #:defer-stargate? defer-stargate?
                         #:keep-ship-weapons? ship-weap-due?
                         #:keep-spire-aa? keep-spire-aa?))
                   (not (crisis-deferred-sym?
                         (normalize-brain-sym (plan-goal-node-next-action-sym n))
                         crisis-defer?
                         #:defer-stargate? defer-stargate?
                         #:keep-ship-weapons? ship-weap-due?
                         #:keep-spire-aa? keep-spire-aa?))))
            all-nodes))

  (define in-prog-syms
    (remove-duplicates
     (for/list ([n (in-list active-nodes)]
                #:when (memq (plan-goal-node-status n) '(in-progress waiting-on-in-progress-prereq)))
       (plan-goal-node-id n))
     eq?))

  (define actionable-nodes
    (sort (filter (lambda (n) (symbol? (plan-goal-node-next-action-sym n)))
                  active-nodes)
          >
          #:key plan-goal-node-priority-weight))

  (define translated-map
    (for/fold ([ht (hasheq)]) ([n (in-list actionable-nodes)])
      (define act-sym (plan-goal-node-next-action-sym n))
      (define prev (hash-ref ht act-sym #f))
      (if (or (not prev)
              (> (plan-goal-node-priority-weight n)
                 (plan-goal-node-priority-weight prev)))
          (hash-set ht act-sym n)
          ht)))

  (hash-set! dyn-plan-ctx-slice15-table ctx-out
             (hasheq 'opp-commitment-ht opp-commitment-ht
                     'loss-recovery-ht loss-recovery-ht
                     'opp-dominant-path opp-dominant-path
                     'opp-hard-override? opp-hard-override?
                     'opp-cap-air-override? opp-cap-air-override?
                     'opp-rec-counters opp-rec-counters
                     'opp-suppressed-units opp-suppressed-units
                     'loss-recovery-mode loss-recovery-mode
                     'unlock-locked-path? slice15-unlock-locked-path?
                     'defense-stabilized? slice15-defense-stabilized?))
  (values
   (dynamic-macro-plan
    race frame effective-phase-supply
    all-nodes active-nodes actionable-nodes
    translated-map in-prog-syms)
   ctx-out))

;; Synthesizes the live 5-track `dynamic-macro-plan` from `macro-world-state` on every frame.
(define (synthesize-dynamic-macro-plan state
                                     #:enemy-unit-counts [override-enemy-unit-counts #f]
                                     #:enemy-building-counts [override-enemy-building-counts #f]
                                     #:cheese-spec [cheese-spec #f]
                                     #:min-base-half-deplete-sec [override-min-half-deplete-sec #f]
                                     #:expiring-base-count [override-expiring-bases #f]
                                     #:enemy-anti-counter-hint [override-anti-counter-hint #f])
  (define rbc (macro-world-state-ready-building-counts state))
  (define tbc (macro-world-state-total-building-counts state))
  (define uc (macro-world-state-unit-counts state))
  (define-values (dp _ctx)
    (if (current-ready-bldg-cache)
        (synthesize-dynamic-macro-plan/ctx state
                                           #:enemy-unit-counts override-enemy-unit-counts
                                           #:enemy-building-counts override-enemy-building-counts
                                           #:cheese-spec cheese-spec
                                           #:min-base-half-deplete-sec override-min-half-deplete-sec
                                           #:expiring-base-count override-expiring-bases
                                           #:enemy-anti-counter-hint override-anti-counter-hint)
        (parameterize ([current-ready-bldg-cache (cons rbc (make-hasheq))]
                       [current-total-bldg-cache (cons tbc (make-hasheq))]
                       [current-unit-count-cache (cons uc (make-hasheq))])
          (synthesize-dynamic-macro-plan/ctx state
                                             #:enemy-unit-counts override-enemy-unit-counts
                                             #:enemy-building-counts override-enemy-building-counts
                                             #:cheese-spec cheese-spec
                                             #:min-base-half-deplete-sec override-min-half-deplete-sec
                                             #:expiring-base-count override-expiring-bases
                                             #:enemy-anti-counter-hint override-anti-counter-hint))))
  dp)

(define (macro-brain-decision-dynamic-plan decision)
  (define sched (macro-brain-decision-priority-schedule decision))
  (define cat-ht (priority-schedule-result-category-utilities sched))
  (and (hash? cat-ht) (hash-ref cat-ht 'dynamic-plan #f)))

;; Shared single-source prerequisite-unit/upgrade table for Bug 5 gated BO research goals.
(define (bug5-gated-upgrade-prereq-spec race gsym ready-bldg-counts researched-upgrades pending-upgrades)
  (case gsym
    [(grooved-spines muscular-augments) '(train hydralisk 3 hydralisk-den)]
    [(centrifical-hooks) '(morph baneling 3 baneling-nest)]
    [(blink) '(train stalker 3 gateway)]
    [(charge) '(train zealot 3 gateway)]
    [(resonating-glaives) '(train adept 3 gateway)]
    [(gravitic-drive) '(train warp-prism 1 robotics-facility)]
    [(gravitic-booster) '(train observer 1 robotics-facility)]
    [(protoss-air-weapons-1 protoss-air-armor-1)
     (and (> (bldg-count-equivalent ready-bldg-counts 'stargate) 0)
          '(train void-ray 2 stargate))]
    [(infernal-pre-igniter) '(train hellion 3 factory)]
    [(drilling-claws) '(train widow-mine 3 factory)]
    [(cyclone-lock-on-damage) '(train cyclone 2 factory)]
    [(banshee-cloak hyperflight-rotors) '(train banshee 2 starport)]
    [(interference-matrix) '(train raven 1 starport)]
    [(combat-shield) '(research stimpack 1 barracks-techlab)]
    [(concussive-shells)
     (if (not (or (memq 'stimpack researched-upgrades)
                  (memq 'stimpack pending-upgrades)))
         '(research stimpack 1 barracks-techlab)
         '(research combat-shield 1 barracks-techlab))]
    [(burrow)
     (and (eq? race 'Zerg)
          (> (bldg-count-equivalent ready-bldg-counts 'spawning-pool) 0)
          (not (or (memq 'metabolic-boost researched-upgrades)
                   (memq 'zergling-movementspeed researched-upgrades)
                   (memq 'zerg-ling-metabolic-boost researched-upgrades)
                   (memq 'metabolic-boost pending-upgrades)
                   (memq 'glial-reconstitution researched-upgrades)
                   (memq 'glial-reconstitution pending-upgrades)))
          '(research metabolic-boost 1 spawning-pool))]
    [else #f]))

;; Singleton tech-graph operation table passed to `synthesize-plan-goal-specs`.
(define *PMB-PLAN-SYNTH-OPS*
  (plan-synth-ops
   sc2-tech-node-race
   sc2-tech-node-kind
   sc2-tech-node-category
   sc2-tech-node-prereqs
   normalize-brain-sym
   same-brain-sym?
   lookup-sc2-tech-node
   bldg-count-equivalent
   unit-count-equivalent
   addon-parent-facility
   addon-parent-slot-state
   facility-addon-slot-occupied?
   is-aa-or-detection-answer?
   morph-source-unit-count
   unit-count-for-goal
   sc2-tech-prereqs-ready?
   sc2-tech-already-satisfied?
   resolve-missing-prereq-chain
   speculative-late-tech-unit-deferred?
   T3-TECH-STRUCT-SYMS
   T3-CANONICAL-STRUCT-SYMS
   t3-explicit-rush-intent-matches?
   t3-tech-authorized?
   post-t3-tech-expand-due?
   enemy-wall-assessment-static-defense-count
   protoss-unwalled-adept-target
   slice15-choke-static-def-syms
   slice15-race-counter-list-from-opp
   pro-min-workers-for-next-gas-bldg
   terran-effective-desired-factories
   zerg-t3-obsolete-unbuilt?
   depletion-or-mirror-expand-due?
   pvt-immortal-robo-bay-due?
   early-worker-rush-suppressed-sym?
   protoss-air-upgrade-gate-ok?
   bug5-gated-upgrade-prereq-spec))

;; Pivot blocked BO research goals to the missing unit/prereq upgrade so build orders never stall.
(define (resolve-gated-upgrade-prereq-goal race raw-goal frame workers
                                           ready-bldg-counts total-bldg-counts unit-counts
                                           researched-upgrades pending-upgrades)
  (and (pro-bo-goal? raw-goal)
       (eq? (pro-bo-goal-kind raw-goal) 'research)
       (let* ([gsym (normalize-brain-sym (pro-bo-goal-target-sym raw-goal))]
              [ready? (sc2-tech-prereqs-ready? gsym ready-bldg-counts unit-counts)])
         (and ready?
              (not (and (upgrade-allowed-by-unit-and-order-gates?
                         race gsym frame workers
                         ready-bldg-counts total-bldg-counts unit-counts
                         researched-upgrades pending-upgrades)
                        (protoss-air-upgrade-gate-ok? gsym total-bldg-counts unit-counts)))
              (let ([sub (bug5-gated-upgrade-prereq-spec
                          race gsym ready-bldg-counts researched-upgrades pending-upgrades)])
                (and sub
                     (pro-bo-goal (first sub) (second sub) (third sub)
                                  (pro-bo-goal-min-supply raw-goal)
                                  (fourth sub)
                                  (pro-bo-goal-target-sec raw-goal))))))))

(define (build-brain-situational-weights race enemy-race frame minerals gas workers active-bases
                                         ready-bldg-counts unit-counts enemy-u-counts enemy-b-counts
                                         researched-upgrades pending-upgrades
                                         eff-req-aa? enemy-cap-air? enemy-threat-supply
                                         #:owm-est-workers [owm-est-workers #f]
                                         #:owm-est-bases [owm-est-bases #f]
                                         #:enemy-wall-open? [enemy-wall-open? 'unset])
  (define ready-th-cnt
    (for/sum ([th-sym (in-list '(hatchery lair hive nexus command-center orbital-command planetary-fortress))])
      (bldg-count-equivalent ready-bldg-counts th-sym)))
  (define base-obs0
    (hasheq 'race race
            'enemy-race enemy-race
            'frame frame
            'minerals minerals
            'gas gas
            'workers workers
            'ally-bases active-bases
            'natural-ready? (>= ready-th-cnt 2)
            'ally-units (counts-ht->obs-pairs unit-counts)
            'ally-buildings (counts-ht->obs-pairs ready-bldg-counts)
            'enemy-units (counts-ht->obs-pairs enemy-u-counts)
            'enemy-buildings (counts-ht->obs-pairs enemy-b-counts)
            'researched-upgrades (if (list? researched-upgrades) researched-upgrades '())
            'pending-upgrades (if (list? pending-upgrades) pending-upgrades '())))
  (define base-obs1
    (if (and (real? owm-est-workers) (> owm-est-workers 0))
        (hash-set base-obs0 'owm-est-workers owm-est-workers)
        base-obs0))
  (define base-obs2
    (if (and (real? owm-est-bases) (> owm-est-bases 0))
        (hash-set base-obs1 'owm-est-bases owm-est-bases)
        base-obs1))
  (define base-obs
    (if (boolean? enemy-wall-open?)
        (hash-set base-obs2 'enemy-wall-open? enemy-wall-open?)
        base-obs2))
  ;; Heuristic air-supply fallback only when `requires-anti-air?` is set without `enemy-u-counts`.
  (define sit-obs
    (if (and (or eff-req-aa? enemy-cap-air?)
             (or (not (hash? enemy-u-counts)) (= (hash-count enemy-u-counts) 0)))
        (hash-set base-obs 'enemy-air-supply (max 8.0 (* 2.0 (max 1.0 (exact->inexact enemy-threat-supply)))))
        base-obs))
  (evaluate-situational-unit-weights sit-obs race enemy-race frame))

;; Pure Core Priority & Dynamic Plan Brain Step: plan synthesis, prereq repair, escrow, Braun-heap scheduling.
(define (step-priority-macro-brain state
                                   #:enemy-unit-counts [override-enemy-unit-counts #f]
                                   #:enemy-building-counts [override-enemy-building-counts #f]
                                   #:enemy-wall-open? [override-enemy-wall-open? 'unset]
                                   #:enemy-wall-assessment [override-enemy-wall-assessment #f]
                                   #:total-adepts-produced [override-total-adepts-produced #f]
                                   #:total-zerglings-produced [override-total-zerglings-produced #f]
                                   #:arbiter-gas-override-count [arbiter-gas-overrides 0]
                                   #:arbiter-facility-override-count [arbiter-fac-overrides 0]
                                   #:cheese-spec [cheese-spec #f]
                                   #:cheese-phase [raw-cheese-phase #f]
                                   #:owm-summary [override-owm-summary #f]
                                   #:physical-refusals [override-physical-refusals #f]
                                   #:in-progress-tech-etas [override-in-progress-tech-etas #f]
                                   #:min-base-half-deplete-sec [override-min-half-deplete-sec #f]
                                   #:expiring-base-count [override-expiring-bases #f]
                                   #:enemy-anti-counter-hint [override-anti-counter-hint #f]
                                   #:scenario-weights [override-scenario-weights #f]
                                   #:threat-covered? [override-threat-covered? 'unset])
  (define enemy-u-counts
    (or (and (hash? override-enemy-unit-counts) override-enemy-unit-counts)
        (macro-world-state-enemy-unit-counts state)))
  (define enemy-b-counts
    (or (and (hash? override-enemy-building-counts) override-enemy-building-counts)
        (macro-world-state-enemy-building-counts state)))
  (define ws-enemy-wall-assessment
    (or override-enemy-wall-assessment
        (macro-world-state-enemy-wall-assessment state)))
  (define ws-enemy-wall-open?
    (cond
      [(boolean? override-enemy-wall-open?) override-enemy-wall-open?]
      [override-enemy-wall-assessment
       (enemy-wall-assessment->open? override-enemy-wall-assessment)]
      [else (macro-world-state-enemy-wall-open? state)]))
  (define ws-total-adepts-produced
    (or (and (real? override-total-adepts-produced)
             (max 0 (inexact->exact (floor override-total-adepts-produced))))
        (macro-world-state-total-adepts-produced state)))
  (define ws-total-zerglings-produced
    (or (and (real? override-total-zerglings-produced)
             (max 0 (inexact->exact (floor override-total-zerglings-produced))))
        (macro-world-state-total-zerglings-produced state)))
  (match-define (macro-world-state
                 race enemy-race frame minerals gas
                 supply-used supply-cap supply-left pending-supply
                 workers active-bases
                 gas-harvesters mineral-harvesters
                 ready-bldg-counts total-bldg-counts unit-counts
                 researched-upgrades pending-upgrades open-facility-slots
                 army-supply enemy-threat-supply
                 under-attack? requires-anti-air? requires-detection? supply-at-risk?
                 peak-supply-reached
                 base-x base-y nat-x nat-y third-x third-y)
    state)

  (parameterize ([current-ready-bldg-cache (cons ready-bldg-counts (make-hasheq))]
                 [current-total-bldg-cache (cons total-bldg-counts (make-hasheq))]
                 [current-unit-count-cache (cons unit-counts (make-hasheq))])
    (define (u# s) (unit-count-equivalent unit-counts s))
    (define (eu# s) (unit-count-equivalent enemy-u-counts s))
    (define (rb# s) (bldg-count-equivalent ready-bldg-counts s))
    (define (tb# s) (bldg-count-equivalent total-bldg-counts s))
    (define (eb# s) (bldg-count-equivalent enemy-b-counts s))
    (define (u? s) (> (u# s) 0))
    (define (eu? s) (> (eu# s) 0))
    (define (rb? s) (> (rb# s) 0))
    (define (tb? s) (> (tb# s) 0))
    (define (eb? s) (> (eb# s) 0))
    (define (u#sum . syms) (for/sum ([s (in-list syms)]) (u# s)))
    (define (eu#sum . syms) (for/sum ([s (in-list syms)]) (eu# s)))
    (define (rb#sum . syms) (for/sum ([s (in-list syms)]) (rb# s)))
    (define (tb#sum . syms) (for/sum ([s (in-list syms)]) (tb# s)))
    (define (eb#sum . syms) (for/sum ([s (in-list syms)]) (eb# s)))
    (define (ready-gw#) (+ (rb# 'gateway) (rb# 'warp-gate)))
    (define (total-gw#) (+ (tb# 'gateway) (tb# 'warp-gate)))
    (define (spire-ready?) (or (rb? 'spire) (rb? 'greater-spire)))
    (define (spire-total?) (or (tb? 'spire) (tb? 'greater-spire)))
    (define (slot# s) (if (hash? open-facility-slots) (hash-ref open-facility-slots s 0) 0))
    (define (slot-open? s) (or (not (hash? open-facility-slots)) (> (hash-ref open-facility-slots s 0) 0)))
    (define effective-phase-supply (max supply-used peak-supply-reached))

    ;; 1. Evaluate pro supply curve targets & synthesize live Dynamic Macro Plan
    (define raw-mirror-signals-top (macro-world-state-mirror-signals state))
    (define raw-mirror-cheese-phase
      (and (hash? raw-mirror-signals-top)
           (hash-ref raw-mirror-signals-top 'cheese-phase #f)))
    (define eff-cheese-phase
      (cond
        [(symbol? raw-cheese-phase) raw-cheese-phase]
        [(symbol? raw-mirror-cheese-phase) raw-mirror-cheese-phase]
        [else 'build]))
    (define cheese-followup-active?
      (and (cheese-build-spec? cheese-spec)
           (eq? eff-cheese-phase 'follow-up)))
    (define eff-cheese-spec
      (cond
        [(not (cheese-build-spec? cheese-spec)) #f]
        [(memq eff-cheese-phase '(fallback macro)) #f]
        [cheese-followup-active?
         (or (cheese-build-spec-for-followup cheese-spec) cheese-spec)]
        [else cheese-spec]))
    (define cheese-active? (cheese-build-spec? eff-cheese-spec))
    (define cheese-opening-lock? (and cheese-active? (not cheese-followup-active?)))
    (define cheese-worker-cap (and cheese-active? (cheese-build-spec-worker-cap eff-cheese-spec)))
    (define cheese-max-bases (and cheese-active? (cheese-build-spec-max-bases eff-cheese-spec)))
    (define cheese-allowed-syms
      (and cheese-active? (cheese-spec-allowed-sym-hash eff-cheese-spec eff-cheese-phase)))
    (define bo-eval
      (if cheese-active?
          (evaluate-cheese-bo-next-step
           eff-cheese-spec
           #:cheese-phase eff-cheese-phase
           #:frame frame
           #:minerals minerals
           #:gas gas
           #:supply-used effective-phase-supply
           #:supply-left (max 0 supply-left)
           #:pending-supply pending-supply
           #:active-bases active-bases
           #:ready-building-counts ready-bldg-counts
           #:total-building-counts total-bldg-counts
           #:unit-counts unit-counts
           #:researched-upgrades researched-upgrades
           #:pending-upgrades pending-upgrades
           #:base-x base-x #:base-y base-y
           #:nat-x nat-x #:nat-y nat-y
           #:third-x third-x #:third-y third-y)
          (evaluate-build-order-next-step
           #:race race
           #:enemy-race enemy-race
           #:frame frame
           #:minerals minerals
           #:gas gas
           #:supply-used effective-phase-supply
           #:supply-left (max 0 supply-left)
           #:active-bases active-bases
           #:ready-building-counts ready-bldg-counts
           #:total-building-counts total-bldg-counts
           #:unit-counts unit-counts
           #:researched-upgrades researched-upgrades
           #:pending-upgrades pending-upgrades
           #:base-x base-x #:base-y base-y
           #:nat-x nat-x #:nat-y nat-y
           #:third-x third-x #:third-y third-y)))

    (define bo-raw-goal (pro-bo-eval-result-active-goal bo-eval))
    (define target-workers
      (if cheese-active?
          (min cheese-worker-cap (pro-bo-eval-result-target-workers bo-eval))
          (pro-bo-eval-result-target-workers bo-eval)))
    (define-values (dyn-plan dp-ctx)
      (synthesize-dynamic-macro-plan/ctx state
                                         #:enemy-unit-counts enemy-u-counts
                                         #:enemy-building-counts enemy-b-counts
                                         #:enemy-wall-open? ws-enemy-wall-open?
                                         #:enemy-wall-assessment ws-enemy-wall-assessment
                                         #:total-adepts-produced ws-total-adepts-produced
                                         #:total-zerglings-produced ws-total-zerglings-produced
                                         #:cheese-spec eff-cheese-spec
                                         #:min-base-half-deplete-sec override-min-half-deplete-sec
                                         #:expiring-base-count override-expiring-bases
                                         #:enemy-anti-counter-hint override-anti-counter-hint))
    (define plan-active-nodes (dynamic-macro-plan-active-goals dyn-plan))
    (define plan-actionable-nodes (dynamic-macro-plan-actionable-goals dyn-plan))
    (define plan-next-actions-ht (dynamic-macro-plan-translated-next-actions dyn-plan))

    ;; Unpack reusable per-step context from synthesize-dynamic-macro-plan/ctx
    (match-define (dyn-plan-ctx
                   all-upgs benchmark-targets
                   has-robo? has-ready-armory? enemy-cap-air? enemy-cap-air-ground-aa?
                   desired-thors _ ship-weap-due?
                   zvp-stargate-threat? keep-spire-aa? aa-effective? pvt-fast-kiter-threat? tvp-cannon-contain?
                   desired-spores has-lair-or-hive-ready? desired-overseer-cnt desired-dropper-cnt
                   gas-bldg-sym total-gas-bldgs suppress-tvp-extra-rax?
                   crisis-defer? severe-crisis-static-def? defer-stargate?
                   early-zero-army-attack? root-combat-facility-ready? early-worker-rush-active? under-early-rush-crisis?
                   race-supply-sym _ _ supply-lockout-active?
                   total-townhalls-incl-pending steps-so-far due-timing-goals _
                   post-bo-goals post-bo-deviation)
      dp-ctx)
    (define raw-mirror-signals (macro-world-state-mirror-signals state))
    (define ws-wall-buildings-damaged?
      (or supply-at-risk?
          (and (hash? raw-mirror-signals)
               (not (not (hash-ref raw-mirror-signals 'wall-buildings-damaged? #f))))))
    (define enemy-lifted-terran-bldg-cnt
      (if (hash? enemy-b-counts)
          (for/sum ([sym (in-list '(command-center-flying orbital-command-flying
                                    barracks-flying factory-flying starport-flying))])
            (let ([v (hash-ref enemy-b-counts sym 0)])
              (if (exact-integer? v) v 0)))
          0))
    (define enemy-lifted-terran-cc?
      (and (hash? enemy-b-counts)
           (> (+ (let ([v (hash-ref enemy-b-counts 'command-center-flying 0)]) (if (exact-integer? v) v 0))
                 (let ([v (hash-ref enemy-b-counts 'orbital-command-flying 0)]) (if (exact-integer? v) v 0)))
              0)))
    (define mirror-enemy-lifted-bldg?
      (and (hash? raw-mirror-signals)
           (eq? (hash-ref raw-mirror-signals 'enemy-has-lifted-bldg? #f) #t)))
    (define zerg-lifted-terran-closeout?
      (and (eq? race 'Zerg)
           (eq? enemy-race 'Terran)
           (>= frame 4032)
           (or (> enemy-lifted-terran-bldg-cnt 0) mirror-enemy-lifted-bldg?)
           (or (>= frame 5376)
               enemy-lifted-terran-cc?
               (>= (exact->inexact army-supply) (* 1.5 (max 8.0 (exact->inexact enemy-threat-supply)))))))
    (define zerg-lifted-lair-due?
      (and zerg-lifted-terran-closeout?
           (= (tb# 'lair) 0)
           (= (tb# 'hive) 0)
           (rb? 'spawning-pool)
           (rb? 'hatchery)))
    (define zerg-lifted-spire-due?
      (and zerg-lifted-terran-closeout?
           has-lair-or-hive-ready?
           (= (tb# 'spire) 0)
           (= (tb# 'greater-spire) 0)))
    (define zerg-lifted-flyer-due?
      (and zerg-lifted-terran-closeout? (spire-ready?) (< (+ (u# 'mutalisk) (u# 'corruptor)) 4)))
    (define ws-depleting-bases (macro-world-state-depleting-bases state))
    (define ws-natural-blocked? (macro-world-state-natural-blocked? state))
    (define ws-owm-summary
      (or override-owm-summary
          (and (hash? raw-mirror-signals)
               (hash-ref raw-mirror-signals 'owm-summary #f))))
    (define ws-physical-refusals
      (or (and (or (hash? override-physical-refusals) (list? override-physical-refusals))
               override-physical-refusals)
          (and (hash? raw-mirror-signals)
               (or (hash-ref raw-mirror-signals 'physical-refusals #f)
                   (hash-ref raw-mirror-signals 'wire-placement-refusals #f)))))
    (define ws-in-progress-tech-etas
      (or (and (hash? override-in-progress-tech-etas) override-in-progress-tech-etas)
          (and (hash? raw-mirror-signals)
               (let ([v (hash-ref raw-mirror-signals 'in-progress-tech-etas #f)])
                 (and (hash? v) v)))))
    (define ws-third-bp (extract-third-base-progress raw-mirror-signals ws-in-progress-tech-etas race))
    (define vespene-ramp-5-6?
      (and (not cheese-active?)
           (not (and (eq? race 'Zerg) enemy-cap-air? (= (tb# 'spire) 0) (= (tb# 'greater-spire) 0)
                     (>= (tb# 'extractor) 4) (>= gas 140) (< minerals 225))) ; physics: Spire(200M)+Extractor(25M)=225M
           (third-base-vespene-ramp-ready?
            race #:active-bases active-bases #:total-bases total-townhalls-incl-pending
            #:third-base-progress ws-third-bp #:workers workers #:minerals minerals #:gas gas
            #:under-immediate-attack? under-attack? #:early-crisis? (or under-early-rush-crisis? crisis-defer?))))
    (define eff-gas-bldg-cap
      (if (mineral-starved-extra-geyser-suppressed? 2 minerals gas) ; pro-data: <135M & >=260G caps geysers <=2
          (min 2 (gas-building-cap active-bases)) ; pro-data: suppress 3rd+ geyser when mineral-starved
          (max (gas-building-cap active-bases) (if vespene-ramp-5-6? 6 0))))
    (define-values (live-m-rate-sec live-g-rate-sec)
      (compute-live-income-rates mineral-harvesters gas-harvesters workers ready-bldg-counts race))
    (define ws-min-half-deplete-sec
      (cond
        [(real? override-min-half-deplete-sec) (exact->inexact override-min-half-deplete-sec)]
        [(and (hash? raw-mirror-signals) (real? (hash-ref raw-mirror-signals 'min-base-half-deplete-sec #f)))
         (exact->inexact (hash-ref raw-mirror-signals 'min-base-half-deplete-sec +inf.0))]
        [else +inf.0]))
    (define ws-expiring-bases
      (cond
        [(real? override-expiring-bases) (max 0 (inexact->exact (floor (exact->inexact override-expiring-bases))))]
        [(and (hash? raw-mirror-signals) (real? (hash-ref raw-mirror-signals 'expiring-base-count #f)))
         (max 0 (inexact->exact (floor (exact->inexact (hash-ref raw-mirror-signals 'expiring-base-count 0)))))]
        [else 0]))
    (define ws-anti-counter-hint
      (or override-anti-counter-hint
          (and (hash? raw-mirror-signals) (hash-ref raw-mirror-signals 'enemy-anti-counter-hint #f))))
    (define ws-scenario-weights
      (cond
        [(and (list? override-scenario-weights) (pair? override-scenario-weights))
         override-scenario-weights]
        [(and (hash? raw-mirror-signals) (pair? (hash-ref raw-mirror-signals 'scenario-weights #f)))
         (hash-ref raw-mirror-signals 'scenario-weights)]
        [else #f]))
    (define ws-threat-covered?
      (cond
        [(boolean? override-threat-covered?) override-threat-covered?]
        [(and (hash? raw-mirror-signals) (boolean? (hash-ref raw-mirror-signals 'threat-covered? 'unset)))
         (hash-ref raw-mirror-signals 'threat-covered?)]
        [else #t]))
    (define game-plan
      (build-macro-game-plan
       #:race race
       #:enemy-race enemy-race
       #:frame frame
       #:workers workers
       #:active-bases active-bases
       #:total-bases total-townhalls-incl-pending
       #:army-supply army-supply
       #:enemy-threat-supply enemy-threat-supply
       #:under-attack? under-attack?
       #:enemy-unit-counts enemy-u-counts
       #:enemy-building-counts enemy-b-counts
       #:ready-bldg-counts ready-bldg-counts
       #:total-bldg-counts total-bldg-counts
       #:unit-counts unit-counts
       #:owm-summary ws-owm-summary
       #:mirror-signals raw-mirror-signals
       #:cheese-spec (and cheese-active? eff-cheese-spec)
       #:supply-used supply-used
       #:minerals minerals
       #:gas gas
       #:min-base-half-deplete-sec ws-min-half-deplete-sec
       #:expiring-base-count ws-expiring-bases
       #:enemy-anti-counter-hint ws-anti-counter-hint
       #:scenario-weights ws-scenario-weights
       #:threat-covered? ws-threat-covered?))
    (define flow-report
      (compute-flow-balance
       #:plan game-plan
       #:race race
       #:minerals minerals
       #:gas gas
       #:workers workers
       #:active-bases active-bases
       #:total-bases total-townhalls-incl-pending
       #:mineral-harvesters mineral-harvesters
       #:gas-harvesters gas-harvesters
       #:ready-bldg-counts ready-bldg-counts
       #:total-bldg-counts total-bldg-counts
       #:depleting-bases ws-depleting-bases
       #:min-base-half-deplete-sec ws-min-half-deplete-sec
       #:expiring-base-count ws-expiring-bases
       #:in-progress-tech-etas ws-in-progress-tech-etas))
    (define desired-addons-ht (macro-game-plan-desired-addons game-plan))
    (define fwd-tech-gas-reserve (escrow-flow-report-forward-tech-gas-reserve flow-report))
    (define race-worker-sym
      (case race [(Zerg) 'drone] [(Terran) 'scv] [else 'probe]))
    (define alive-workers-in-counts (if (hash? unit-counts) (u# race-worker-sym) 0))
    (define zero-alive-workers?
      (or (<= workers 0)
          (and (hash? unit-counts)
               (= alive-workers-in-counts 0)
               (exact-integer? mineral-harvesters)
               (= mineral-harvesters 0)
               (exact-integer? gas-harvesters)
               (= gas-harvesters 0)
               (or (> (hash-count unit-counts) 0)
                   (hash? open-facility-slots)))))
    (define (zero-worker-suppressed-bldg? csym cat act)
      (and zero-alive-workers?
           (not (eq? cat 'supply))
           (not (eq? cat 'expansion))
           (not (memq csym '(command-center orbital-command planetary-fortress nexus hatchery lair hive)))
           (or (and (pair? act) (eq? (car act) 'build))
               (let ([nd (lookup-sc2-tech-node csym)])
                 (and nd
                      (eq? (sc2-tech-node-kind nd) 'build)
                      (eq? (sc2-tech-node-producer-slot nd) 'worker))))))
    (define eff-req-aa?
      (and (or requires-anti-air?
               (and (hash? raw-mirror-signals)
                    (eq? (hash-ref raw-mirror-signals 'mirror-requires-anti-air? #f) #t)))
           (not (enemy-passive-only-air? enemy-u-counts enemy-b-counts))
           (not (enemy-zvz-passive-air-only? enemy-race enemy-u-counts enemy-b-counts))))
    (define eff-req-det?
      (and (or requires-detection?
               (and (hash? raw-mirror-signals)
                    (eq? (hash-ref raw-mirror-signals 'mirror-requires-detection? #f) #t)))
           (not (enemy-passive-only-cloak? enemy-u-counts enemy-b-counts))
           (not (enemy-noncloak-terran-sptl-only? enemy-race frame enemy-u-counts enemy-b-counts))))
    (define post-bo-deviated? (eq? (hash-ref post-bo-goals 'deviated? #f) #t))
    (define suppress-opening-harass? (eq? (hash-ref post-bo-goals 'suppress-opening-harass? #f) #t))
    (define sg-suppressed-units (hash-ref post-bo-goals 'suppressed-units '()))
    (define sg-unit-caps (hash-ref post-bo-goals 'unit-caps (hasheq)))
    (define sg-rec-units (hash-ref post-bo-goals 'recommended-units (hasheq)))
    (define sg-rec-upgs (hash-ref post-bo-goals 'recommended-upgrades '()))
    (define sg-desired-bases (hash-ref post-bo-goals 'desired-bases active-bases))
    (define sg-upg-escalation? (eq? (hash-ref post-bo-goals 'upgrade-escalation-active? #f) #t))
    (define sg-upg-mult (exact->inexact (hash-ref post-bo-goals 'upgrade-priority-multiplier 1.0)))
    (define sg-desired-upg-bays
      (max (hash-ref post-bo-goals 'desired-upgrade-bays 1)
           (pro-desired-upgrade-bays race active-bases workers
                                     #:scenario-weights ws-scenario-weights
                                     #:threat-covered? ws-threat-covered?)))
    (define sg-desired-upg-bay-sym (hash-ref post-bo-goals 'desired-upgrade-bay-sym #f))
    (define sg-high-bank-inject? (eq? (hash-ref post-bo-goals 'high-bank-macro-inject? #f) #t))
    (define sg-macro-inject-structs (hash-ref post-bo-goals 'macro-inject-structures '()))
    (define sg-mirror-min-bases (hash-ref post-bo-goals 'mirror-recommended-min-bases 0))
    (define sg-enemy-sup
      (exact->inexact (hash-ref (hash-ref post-bo-goals 'enemy-comp-attrs (hasheq)) 'total-supply 0.0)))
    (define sg-mirror-pre (hash-ref post-bo-goals 'mirror-preemptive-unit #f))
    (define sg-counter-inject-active?
      (or post-bo-deviated?
          (> sg-enemy-sup 0.0)
          (>= active-bases 2)
          (>= workers 24)
          (and (symbol? sg-mirror-pre) (>= workers 16))))
    (define (sg-unit-allowed? raw-sym [cur-cnt #f] [add-sched 0])
      (define nsym (normalize-brain-sym raw-sym))
      (define phoenix-vs-banshee-exempt?
        (and (eq? race 'Protoss)
             (eq? nsym 'phoenix)
             (or (>= (eu# 'banshee) 1) (>= (eu#sum 'phoenix 'mutalisk 'oracle) 4)
                 (and (eq? enemy-race 'Protoss) (or (>= (eu# 'phoenix) 1) (eb? 'stargate)))
                 (and eff-req-det? eff-req-aa?))))
      (define zerg-high-bank-no-aa-exempt?
        (and (eq? race 'Zerg)
             (memq nsym '(roach ravager baneling zergling))
             (= (rb# 'hydralisk-den) 0)
             (= (rb# 'spire) 0)
             (= (rb# 'greater-spire) 0)
             (or (>= minerals 600)
                 (and (>= minerals 400)
                      (hash? open-facility-slots)
                      (>= (hash-ref open-facility-slots 'larva 0) 8)))))
      (define zerg-high-gas-morph-exempt?
        (and (eq? race 'Zerg)
             (>= gas 600)
             (memq nsym '(ravager baneling mutalisk))))
      (define cheese-army-comp-exempt?
        (and cheese-active?
             (memq nsym (cheese-build-spec-army-comp eff-cheese-spec))))
      (define zerg-lifted-flyer-exempt?
        (and zerg-lifted-flyer-due?
             (memq nsym '(mutalisk corruptor))))
      (define swarm-host-counter-exempt?
        (and (>= (+ (eu# 'swarm-host) (eu# 'swarm-host-mp) (eu# 'swarm-host-burrowed-mp)) 3) ; physics: >=3 Swarm Hosts sustain Locust waves
             (memq nsym (case race
                          [(Zerg) '(mutalisk baneling zergling)]
                          [(Terran) '(hellbat banshee viking-fighter)]
                          [else '(phoenix void-ray oracle zealot)]))))
      (define zerg-anti-tank-exempt?
        (and (eq? race 'Zerg)
             (>= (+ (eu# 'siege-tank) (eu# 'siege-tank-sieged)) 2) ; pro-data: >=2 enemy Siege Tanks exempt Roach/Ravager/T3 counters
             (memq nsym '(roach ravager viper brood-lord corruptor))))
      (and (or phoenix-vs-banshee-exempt?
               zerg-high-bank-no-aa-exempt?
               zerg-high-gas-morph-exempt?
               cheese-army-comp-exempt?
               zerg-lifted-flyer-exempt?
               swarm-host-counter-exempt?
               zerg-anti-tank-exempt?
               (not (memq nsym sg-suppressed-units)))
           (or phoenix-vs-banshee-exempt?
               zerg-high-bank-no-aa-exempt?
               zerg-high-gas-morph-exempt?
               cheese-army-comp-exempt?
               zerg-lifted-flyer-exempt?
               swarm-host-counter-exempt?
               zerg-anti-tank-exempt?
               (not (hash-has-key? sg-unit-caps nsym))
               (let ([cap (hash-ref sg-unit-caps nsym 999)]
                     [have (+ (or cur-cnt (u# nsym)) add-sched)])
                 (< have cap)))))

    (define gp-owm-ht (macro-game-plan-owm-signals-used game-plan))
    (define gp-has-owm? (eq? (hash-ref gp-owm-ht 'has-owm? #f) #t))
    (define sit-owm-est-workers
      (cond
        [gp-has-owm? (hash-ref gp-owm-ht 'estimated-workers #f)]
        [(and (hash? raw-mirror-signals) (hash-has-key? raw-mirror-signals 'owm-est-workers))
         (hash-ref raw-mirror-signals 'owm-est-workers #f)]
        [(and (hash? raw-mirror-signals) (hash-has-key? raw-mirror-signals 'enemy-workers))
         (hash-ref raw-mirror-signals 'enemy-workers #f)]
        [else #f]))
    (define sit-owm-est-bases
      (cond
        [gp-has-owm? (hash-ref gp-owm-ht 'estimated-bases #f)]
        [(and (hash? raw-mirror-signals) (hash-has-key? raw-mirror-signals 'owm-est-bases))
         (hash-ref raw-mirror-signals 'owm-est-bases #f)]
        [(and (hash? raw-mirror-signals) (hash-has-key? raw-mirror-signals 'enemy-bases))
         (hash-ref raw-mirror-signals 'enemy-bases #f)]
        [else #f]))
    (define sit-weights
      (build-brain-situational-weights
       race enemy-race frame minerals gas workers active-bases
       ready-bldg-counts unit-counts enemy-u-counts enemy-b-counts
       researched-upgrades pending-upgrades
       eff-req-aa? enemy-cap-air? enemy-threat-supply
       #:owm-est-workers sit-owm-est-workers
       #:owm-est-bases sit-owm-est-bases
       #:enemy-wall-open? ws-enemy-wall-open?))
    (define sit-recommended-units (hash-ref sit-weights 'recommended-units '()))
    (define sit-suppressed-units (hash-ref sit-weights 'suppressed-units '()))
    (define sit-unit-caps (hash-ref sit-weights 'unit-caps (hasheq)))
    (define sit-penalties (hash-ref sit-weights 'penalties (hasheq)))

    ;; 2. Self-Healing Tech Prerequisite DAG Check & O(1) due-goal tables:
    (define all-due-goals
      (append (if bo-raw-goal (list bo-raw-goal) '())
              steps-so-far
              due-timing-goals))
    (define timing-sec-ht (make-hasheq))
    (define goal-target-count-ht (make-hasheq))
    (define bo-unit-target-ht (make-hasheq))
    (for ([g (in-list all-due-goals)]
          #:when (pro-bo-goal? g))
      (define key (normalize-brain-sym (pro-bo-goal-target-sym g)))
      (define tsec (pro-bo-goal-target-sec g))
      (when (and (> (exact->inexact tsec) 0.0)
                 (not (hash-has-key? timing-sec-ht key)))
        (hash-set! timing-sec-ht key tsec))
      (hash-set! goal-target-count-ht key
                 (max (hash-ref goal-target-count-ht key 1)
                      (pro-bo-goal-target-count g)))
      (when (eq? (pro-bo-goal-kind g) 'train)
        (hash-set! bo-unit-target-ht key
                   (max (hash-ref bo-unit-target-ht key 0)
                        (pro-bo-goal-target-count g)))))
    (for ([n (in-list plan-active-nodes)])
      (define key (normalize-brain-sym (plan-goal-node-id n)))
      (hash-set! goal-target-count-ht key
                 (max (hash-ref goal-target-count-ht key 1)
                      (plan-goal-node-target-count n)))
      (define next-act (plan-goal-node-next-action-sym n))
      (define defer-extra-addon-parent?
        (and (hash? open-facility-slots)
             (< minerals 250)
             (or (< army-supply 10)
                 (and (< army-supply 16)
                      (>= (+ (hash-ref open-facility-slots 'barracks 0)
                             (hash-ref open-facility-slots 'gateway 0)
                             (hash-ref open-facility-slots 'warp-gate 0))
                          2)))))
      (when (and (eq? (plan-goal-node-status n) 'needs-prereq)
                 (symbol? next-act)
                 (memq next-act '(barracks factory starport))
                 (tb? next-act)
                 (not defer-extra-addon-parent?))
        ;; Allow building another parent facility when existing add-on slots are full (unless tight < 250M).
        (define needed-facs (add1 (tb# next-act)))
        (hash-set! goal-target-count-ht next-act
                   (max (hash-ref goal-target-count-ht next-act 1) needed-facs))))
    (define (lookup-timing-sec-for-sym sym)
      (hash-ref timing-sec-ht (normalize-brain-sym sym) 0.0))
    (define goal-enemy-air-dom-now?
      (let ([air-cnt (for/sum ([u (in-list '(mutalisk corruptor brood-lord phoenix oracle void-ray voidray
                                             carrier tempest mothership banshee liberator liberator-ag
                                             viking-fighter battlecruiser))])
                       (eu# u))]
            [gnd-cnt (for/sum ([u (in-list '(zealot stalker adept immortal colossus archon high-templar dark-templar sentry
                                             marine marauder siege-tank siege-tank-sieged hellion hellbat cyclone thor ghost
                                             zergling baneling roach ravager hydralisk lurker lurker-burrowed ultralisk))])
                       (eu# u))])
        (and (>= air-cnt 4) (>= air-cnt gnd-cnt))))
    (define (goal-target-count-for sym)
      (define nsym (normalize-brain-sym sym))
      (define base (hash-ref goal-target-count-ht nsym 1))
      (cond
        [(and (eq? race 'Terran)
              (eq? nsym 'starport)
              (or enemy-cap-air? goal-enemy-air-dom-now?))
         (max base (if (>= active-bases 3) 3 2))]
        [(and (eq? race 'Terran)
              (eq? nsym 'starport-reactor)
              (or enemy-cap-air? goal-enemy-air-dom-now?))
         (max base (if (>= active-bases 3) 2 1))]
        [(and (eq? race 'Protoss)
              (eq? nsym 'robotics-facility)
              (>= active-bases 3)
              (tb? 'robotics-bay)
              (or (>= (+ (eu# 'marine) (eu# 'marauder)) 16)
                  (and (>= (+ (eu# 'marine) (eu# 'marauder)) 12) (>= (eu# 'medivac) 2))))
         (max base 2)]
        [(memq nsym '(extractor refinery assimilator))
         (max base eff-gas-bldg-cap)]
        [else base]))

    (define has-armory? (tb? 'armory))
    (define tvp-worker-recovery?
      (worker-recovery-after-cannon-or-contain?
       race enemy-race workers active-bases army-supply under-attack?
       enemy-threat-supply enemy-u-counts enemy-b-counts))
    (define early-aggro? (or under-attack? (> enemy-threat-supply 0) under-early-rush-crisis?))
    (define zerg-mass-banshee-step?
      (and (eq? race 'Zerg)
           (or (>= (eu# 'banshee) 3)
               (and (>= (eu# 'banshee) 2) (or (>= (eb# 'starport) 2) (>= (eb# 'starport-techlab) 2))))))
    (define zerg-anti-muta-step?
      (and (eq? race 'Zerg)
           (or (>= (eu# 'mutalisk) 2)
               (and (or (eb? 'spire) (eb? 'greater-spire))
                    (>= frame 5376)))))
    (define zerg-banshee-queen-surge-step?
      (and (eq? race 'Zerg)
           (or (>= (eu# 'banshee) 1)
               (>= (eb# 'starport-techlab) 2)
               (and (>= (eb# 'starport-techlab) 1)
                    (<= frame 8064))
               zerg-anti-muta-step?)
           (or (= (tb#sum 'hydralisk-den 'spire 'greater-spire) 0)
               (< (+ (u# 'hydralisk) (u# 'corruptor))
                  (if zerg-mass-banshee-step? 12 (if zerg-anti-muta-step? 8 6))))))
    (define zerg-queen-hard-cap
      (min 8 SC2-MAX-QUEENS-CAP
           (max (cond [zerg-mass-banshee-step? 8]
                      [zerg-banshee-queen-surge-step? 7]
                      [else 0])
                (+ (max 1 active-bases) 3))))
    (define desired-queens
      (min zerg-queen-hard-cap
           (cond
             [(and (eq? race 'Zerg) enemy-cap-air?) SC2-MAX-QUEENS-CAP]
             [zerg-mass-banshee-step? 8]
             [zerg-banshee-queen-surge-step? 7]
             [else (desired-zerg-queen-count active-bases zvp-stargate-threat? early-aggro?)])))
    (define ready-gas-bldgs (rb# gas-bldg-sym))
    (define zerg-step-t3-on? (zerg-hive-t3-online? race ready-bldg-counts))
    (define protoss-step-robo-t3-on? (protoss-robo-t3-online? race ready-bldg-counts))
    (define (step-repair-goal-obsolete? g)
      (define gsym (pro-bo-goal-target-sym g))
      (or (and zerg-step-t3-on? (zerg-t3-obsolete-unbuilt? gsym total-bldg-counts))
          (and protoss-step-robo-t3-on? (protoss-robo-t3-obsolete-unbuilt? gsym total-bldg-counts))))
    (define repaired-prereqs
      (let ([plan-repaired (dyn-plan-ctx-repaired-prereqs dp-ctx)])
        (if (or (not bo-raw-goal)
                (memq bo-raw-goal steps-so-far)
                (memq bo-raw-goal due-timing-goals))
            plan-repaired
            (let ([bo-repaired
                   (filter (lambda (sym)
                             (and (not (and zerg-step-t3-on?
                                            (zerg-t3-obsolete-unbuilt? sym total-bldg-counts)))
                                  (not (crisis-deferred-sym? (normalize-brain-sym sym) crisis-defer?
                                                             #:defer-stargate? defer-stargate?
                                                             #:keep-ship-weapons? ship-weap-due?
                                                             #:keep-spire-aa? keep-spire-aa?))))
                           (find-all-broken-tech-dependencies
                            race ready-bldg-counts total-bldg-counts
                            #:active-goals (if (step-repair-goal-obsolete? bo-raw-goal)
                                               '()
                                               (list bo-raw-goal))))])
              (if (or (null? bo-repaired)
                      (andmap (lambda (s)
                                (ormap (lambda (r) (same-brain-sym? s r)) plan-repaired))
                              bo-repaired))
                  plan-repaired
                  (filter (lambda (sym)
                            (and (not (and zerg-step-t3-on?
                                           (zerg-t3-obsolete-unbuilt? sym total-bldg-counts)))
                                 (not (crisis-deferred-sym? (normalize-brain-sym sym) crisis-defer?
                                                            #:defer-stargate? defer-stargate?
                                                            #:keep-ship-weapons? ship-weap-due?
                                                            #:keep-spire-aa? keep-spire-aa?))))
                          (find-all-broken-tech-dependencies
                           race ready-bldg-counts total-bldg-counts
                           #:active-goals (if (or zerg-step-t3-on? protoss-step-robo-t3-on?)
                                              (filter (lambda (g) (not (step-repair-goal-obsolete? g)))
                                                      (cons bo-raw-goal steps-so-far))
                                              (cons bo-raw-goal steps-so-far)))))))))
    (define repaired-prereq-set (make-hasheq))
    (for ([r (in-list repaired-prereqs)]
          #:when (symbol? r))
      (hash-set! repaired-prereq-set (normalize-brain-sym r) #t))
    (define (is-repaired-prereq? sym)
      (and (symbol? sym)
           (hash-ref repaired-prereq-set (normalize-brain-sym sym) #f)))

    ;; Derive top actionable goal from Dynamic Plan (translating blocked goals into ready `next-action-sym`).
    (define emergency-army-before-workers?
      (and (not tvp-worker-recovery?)
           (or under-attack? (> enemy-threat-supply 0))
           (< army-supply (if (and (< frame 3000) (>= enemy-threat-supply 4))
                              (max 8 (+ enemy-threat-supply 4))
                              4))
           root-combat-facility-ready?
           (>= workers 1)))
  (define top-plan-node
    (and (pair? plan-actionable-nodes)
         (first plan-actionable-nodes)))
  (define (bo-fallback-goal-allowed? g)
    (and (pro-bo-goal? g)
         (let ([gsym (pro-bo-goal-target-sym g)])
           (and (not (crisis-deferred-sym? (normalize-brain-sym gsym) crisis-defer?
                                           #:defer-stargate? defer-stargate?
                                           #:keep-ship-weapons? ship-weap-due?
                                           #:keep-spire-aa? keep-spire-aa?))
                (not (and early-worker-rush-active?
                          (early-worker-rush-suppressed-sym? race gsym unit-counts army-supply total-bldg-counts)))
                (not (and supply-lockout-active?
                          (memq gsym '(extractor refinery assimilator
                                       hatchery nexus command-center))))
                (or (not (memq gsym '(extractor refinery assimilator)))
                    (let ([cur-gb (tb# gsym)])
                      (and (gas-building-cap-ok? cur-gb active-bases)
                           (>= workers (pro-min-workers-for-next-gas-bldg race enemy-race cur-gb))
                           (or (= cur-gb 0) (< gas (if (>= workers 42) 450 250)))
                           (not early-zero-army-attack?))))
                (not (and (eq? gsym 'queen)
                          (or under-attack? (> enemy-threat-supply 2))
                          (< army-supply 4)))))))
  (define (plan-node->pro-bo-goal pnode)
    (define node (and pnode (lookup-sc2-tech-node (plan-goal-node-next-action-sym pnode))))
    (and node
         (let* ([next-sym (sc2-tech-node-id node)]
                [p-list (sc2-tech-node-prereqs node)])
           (pro-bo-goal (if (eq? (sc2-tech-node-kind node) 'addon) 'build (sc2-tech-node-kind node))
                        next-sym
                        (max 1 (safe-exact-int (plan-goal-node-target-count pnode) 1))
                        0
                        (and (pair? p-list) (first p-list))
                        (lookup-timing-sec-for-sym next-sym)))))
  (define raw-effective-bo-goal
    (if (and cheese-active? (pro-bo-goal? bo-raw-goal))
        bo-raw-goal
        (or (plan-node->pro-bo-goal top-plan-node)
            (and (bo-fallback-goal-allowed? bo-raw-goal) bo-raw-goal))))
  (define timed-bo-display-goal
    (and top-plan-node
         (eq? (plan-goal-node-reason top-plan-node) 'worker-loss-recovery)
         (or (and (pair? plan-actionable-nodes)
                  (let ([n (findf (lambda (cand-n)
                                    (and (not (eq? (plan-goal-node-reason cand-n) 'worker-loss-recovery))
                                         (> (lookup-timing-sec-for-sym (plan-goal-node-next-action-sym cand-n)) 0.0)
                                         (lookup-sc2-tech-node (plan-goal-node-next-action-sym cand-n))))
                                  plan-actionable-nodes)])
                    (plan-node->pro-bo-goal n)))
             (and (pro-bo-goal? bo-raw-goal)
                  (> (pro-bo-goal-target-sec bo-raw-goal) 0.0)
                  bo-raw-goal))))
  (define effective-bo-goal
    (cond
      [(and (pro-bo-goal? raw-effective-bo-goal)
            (eq? (pro-bo-goal-kind raw-effective-bo-goal) 'train))
       (let* ([g-sym (pro-bo-goal-target-sym raw-effective-bo-goal)]
              [g-node (lookup-sc2-tech-node g-sym)]
              [prereq-sym (or (pro-bo-goal-prereq-ready-sym raw-effective-bo-goal)
                              (and g-node
                                   (pair? (sc2-tech-node-prereqs g-node))
                                   (first (sc2-tech-node-prereqs g-node))))])
         (if (and prereq-sym (= (tb# prereq-sym) 0))
             (let* ([p-node (lookup-sc2-tech-node prereq-sym)]
                    [p-prereqs (and p-node (sc2-tech-node-prereqs p-node))])
               (pro-bo-goal (if (and p-node (eq? (sc2-tech-node-kind p-node) 'morph)) 'morph 'build)
                            prereq-sym
                            1
                            (pro-bo-goal-min-supply raw-effective-bo-goal)
                            (and (pair? p-prereqs) (first p-prereqs))
                            (pro-bo-goal-target-sec raw-effective-bo-goal)))
             raw-effective-bo-goal))]
      [(resolve-gated-upgrade-prereq-goal
        race raw-effective-bo-goal frame workers
        ready-bldg-counts total-bldg-counts unit-counts
        researched-upgrades pending-upgrades)
       => values]
      [else raw-effective-bo-goal]))

  (define bo-goal-sym
    (and (pro-bo-goal? effective-bo-goal)
         (pro-bo-goal-target-sym effective-bo-goal)))

  ;; 3. Income Feasibility & Anti-Starvation Diagnostics:
  (define has-mineral-income?
    (and (> workers 0)
         (if (exact-integer? mineral-harvesters)
             (> mineral-harvesters 0)
             #t)))
  (define has-gas-income?
    (if (exact-integer? gas-harvesters)
        (and (> gas-harvesters 0) (> ready-gas-bldgs 0))
        (and (> workers 3) (> ready-gas-bldgs 0))))

  ;; Facility count for production scaling (needed early to size dynamic supply lead-time buffer)
  (define prod-fac-count
    (case race
      [(Zerg) (+ (tb# 'hatchery) (tb# 'roach-warren))]
      [(Terran) (tb#sum 'barracks 'factory 'starport)]
      [else (tb#sum 'gateway 'robotics-facility 'stargate)]))
  (define max-fac-count (max 2 (* 3 active-bases)))

  (define supply-buffer
    (if (hash? open-facility-slots)
        (let ([base-buf
               (compute-production-coupled-supply-buffer
                #:active-bases active-bases
                #:production-facilities prod-fac-count
                #:workers workers
                #:target-workers target-workers
                #:min-buffer 1
                #:max-buffer 16)])
          (cond
            [(and (memq race '(Terran Protoss)) (>= supply-cap 30))
             (max base-buf
                  (min 14
                       (max 6 (quotient supply-cap 7))
                       (+ 4 (exact-ceiling (* 1.5 prod-fac-count)))))]
            [(and (eq? race 'Zerg) (>= active-bases 3) (>= supply-cap 44))
             (max base-buf (if (>= active-bases 4) 16 12))]
            [else base-buf]))
        (compute-production-coupled-supply-buffer
         #:active-bases active-bases
         #:production-facilities (min 2 prod-fac-count)
         #:workers workers
         #:target-workers target-workers
         #:min-buffer 1
         #:max-buffer 6)))

  (define eff-desired-bases
    (if cheese-active?
        cheese-max-bases
        (max sg-desired-bases
             (cond [(>= effective-phase-supply 108) 5]
                   [(>= effective-phase-supply 64) 4]
                   [(>= effective-phase-supply 40) 3]
                   [else 2]))))

  (define base-metrics
    (compute-state-pressure-metrics
     #:race race
     #:frame frame
     #:minerals minerals
     #:gas gas
     #:supply-left (max 0 supply-left)
     #:supply-cap (max 1 supply-cap)
     #:pending-supply pending-supply
     #:workers workers
     #:target-workers target-workers
     #:active-bases active-bases
     #:desired-bases eff-desired-bases
     #:production-facilities (max 1 prod-fac-count)
     #:max-facilities max-fac-count
     #:army-supply army-supply
     #:enemy-threat-supply enemy-threat-supply
     #:under-attack? under-attack?
     #:requires-anti-air? eff-req-aa?
     #:requires-detection? eff-req-det?
     #:supply-at-risk? (or supply-at-risk? (< supply-left 0) supply-lockout-active?)
     #:supply-buffer supply-buffer))

  (define metrics
    (enrich-priority-metrics
     base-metrics
     #:race race
     #:enemy-race enemy-race
     #:minerals minerals
     #:active-bases active-bases
     #:under-attack? under-attack?
     #:requires-anti-air? eff-req-aa?
     #:army-supply army-supply
     #:enemy-threat-supply enemy-threat-supply
     #:workers workers
     #:has-barracks-techlab? (rb? 'barracks-techlab)
     #:has-twilight-or-charge? (or (rb? 'twilight-council) (memq 'charge all-upgs))
     #:has-hydralisk-den? (rb? 'hydralisk-den)
     #:has-robo? has-robo?
     #:has-armory? has-armory?
     #:crisis-defense-defer? crisis-defer?
     #:enemy-capital-air-ground-aa? enemy-cap-air-ground-aa?
     #:terran-ship-weapons-due? ship-weap-due?
     #:stalker-count (u# 'stalker)
     #:roach-count (u# 'roach)
     #:enemy-unit-counts enemy-u-counts
     #:enemy-building-counts enemy-b-counts
     #:benchmark-targets benchmark-targets
     #:unit-counts unit-counts
     #:bo-goal-sym bo-goal-sym
     #:strategic-goals post-bo-goals))

  ;; Check if a producer facility/research slot is open
  (define (slot-available? slot-sym)
    (cond
      [(eq? slot-sym 'worker) (> workers 0)]
      [(memq slot-sym UNIT-MORPH-SOURCE-SLOTS)
       (unit-morph-slot-ready? slot-sym unit-counts)]
      [(not (hash? open-facility-slots)) #t]
      [else (> (hash-ref open-facility-slots slot-sym 0) 0)]))

  (define prereqs-ready-cache (make-hasheq))
  (define (step-prereqs-ready? sym)
    (if (symbol? sym)
        (hash-ref! prereqs-ready-cache sym
                   (lambda () (sc2-tech-prereqs-ready? sym ready-bldg-counts unit-counts)))
        (sc2-tech-prereqs-ready? sym ready-bldg-counts unit-counts)))

  (define already-satisfied-cache (make-hasheq))
  (define (step-already-satisfied? sym)
    (if (symbol? sym)
        (hash-ref! already-satisfied-cache sym
                   (lambda ()
                     (sc2-tech-already-satisfied? sym total-bldg-counts researched-upgrades pending-upgrades
                                                   (goal-target-count-for sym))))
        (sc2-tech-already-satisfied? sym total-bldg-counts researched-upgrades pending-upgrades
                                     (goal-target-count-for sym))))

  (define can-escrow-cache (make-hasheq))
  (define eff-th-total-cnt
    (count-effective-townhalls race active-bases ready-bldg-counts total-bldg-counts))
  (define zero-townhall-rebuild-due?
    (zero-townhall-destroyed-state? race workers ready-bldg-counts total-bldg-counts open-facility-slots))
  (define zerg-no-larva-supply-impossible?
    (and (eq? race 'Zerg) zero-townhall-rebuild-due? (<= (slot# 'larva) 0)))
  (define escrow-state-entry
    (macro-escrow-sync-entry! race enemy-race frame minerals eff-th-total-cnt
                              #:workers workers #:gas gas))
  (define prev-escrow-active-id
    (and (hash? escrow-state-entry)
         (hash-ref escrow-state-entry 'active-id #f)))
  (define wd-st (macro-stall-watchdog-sync! race enemy-race frame))
  (define wd-prev-goals (hash-ref wd-st 'last-tracked-goals '()))
  (define (wd-goal-current-cnt gsym)
    (define node (lookup-sc2-tech-node gsym))
    (cond
      [(not node) (tb# gsym)]
      [(eq? (sc2-tech-node-kind node) 'research)
       (if (memq gsym all-upgs) 1 0)]
      [(memq (sc2-tech-node-kind node) '(build expand addon))
       (tb# gsym)]
      [else (u# gsym)]))
  (define (wd-stage-rank stg)
    (case stg
      [(stage3-release-escrow) 3]
      [(stage2-expand-ring)    2]
      [(stage1-check-builder)  1]
      [else                    0]))
  (define-values (wd-goal-stage wd-stalled-goal)
    (for/fold ([best-stg 'ok] [best-goal #f])
              ([g (in-list wd-prev-goals)])
      (define aff? (and (>= minerals (sc2-min-cost g 0))
                        (>= gas (sc2-gas-cost g 0))))
      (define stg (wd-update-goal-progress! wd-st g aff? (wd-goal-current-cnt g) frame))
      (if (> (wd-stage-rank stg) (wd-stage-rank best-stg))
          (values stg g)
          (values best-stg best-goal))))
  (define (wd-sym-on-cooldown? sym)
    (define nsym (normalize-brain-sym sym))
    (and (not (memq nsym '(overlord pylon supply-depot)))
         (not (and zero-townhall-rebuild-due?
                   (eq? nsym (case race [(Zerg) 'hatchery] [(Terran) 'command-center] [else 'nexus]))))
         (wd-goal-on-cooldown? wd-st nsym frame)))
  (define confirmed-cloak-threat-early?
    (or (eu? 'dark-templar) (eb? 'dark-shrine) (eu? 'banshee) (eu? 'lurker) (eu? 'lurker-burrowed) (eb? 'lurker-den)))
  (define terran-1base-cc-lock-broken?
    (and (eq? race 'Terran)
         (= active-bases 1)
         (<= total-townhalls-incl-pending 1)
         (or (and (or confirmed-cloak-threat-early? eff-req-det?) (= (tb# 'missile-turret) 0) (= (u# 'raven) 0))
             (and ws-natural-blocked? (< minerals 350))
             (and (>= frame 5376)
                  (or (macro-escrow-in-backoff? escrow-state-entry frame 'command-center)
                      (wd-sym-on-cooldown? 'command-center))
                  (or (< minerals 350)
                      ws-natural-blocked?
                      (> enemy-threat-supply 0)
                      (< army-supply 16))))))
  (define (cand-can-escrow? sym)
    (define (compute)
      (define node (lookup-sc2-tech-node sym))
      (define nsym (normalize-brain-sym sym))
      (define supply-sym? (memq nsym '(overlord pylon supply-depot)))
      (define nat-exp-sym? (and natural-exp-window? (eq? nsym race-expand-sym)))
      (define tvt-core-tank-escrow?
        (and (eq? race 'Terran)
             (eq? enemy-race 'Terran)
             (eq? nsym 'siege-tank)
             (rb? 'factory-techlab)
             (slot-open? 'factory)
             (< (u# 'siege-tank) (if (>= active-bases 2) 6 4))
             (>= gas (if (< (u# 'siege-tank) 2) 75 100))
             (>= supply-left 3)))
      (define emergency-cloak-escrow?
        (let ([ecd (emergency-cloak-det-boost-info nsym)])
          (and ecd (cdr ecd))))
      (define tvt-factl-escrow?
        (and (or terran-tvt-factl-priority-due? terran-first-factl-priority-due?)
             (eq? nsym 'factory-techlab)))
      (define core-or-bo-escrow?
        (and node
             (or tvt-core-tank-escrow?
                 emergency-cloak-escrow?
                 tvt-factl-escrow?
                 (and protoss-colossus-core2-due? (eq? nsym 'colossus))
                 (and terran-tvt-tank4-lock-due? (eq? nsym 'siege-tank))
                 (and terran-tvt-viking-control-due? (eq? nsym 'viking-fighter))
                 (and terran-rush-survival-rax-reactor-due? (eq? nsym 'barracks-reactor))
                 (and terran-ling-flood-fac-reactor-due? (eq? nsym 'factory-reactor))
                 (and terran-ling-flood-rax-reactor-due? (eq? nsym 'barracks-reactor))
                 (and zerg-t3-siege-tech-active?
                      (memq nsym '(infestation-pit hive spire greater-spire viper brood-lord)))
                 (and zerg-anti-lib-banshee-spire-due? (eq? nsym 'spire))
                 (and zerg-anti-lib-banshee-corruptor-due? (eq? nsym 'corruptor))
                 (and protoss-pvz-mass-roach-immortal-due? (eq? nsym 'immortal))
                 (and protoss-pvz-mass-roach-robo-due? (eq? nsym 'robotics-facility))
                 (and terran-det-starport-due? (eq? nsym 'starport))
                 (and terran-det-viking-due? terran-enemy-banshee-starport-tl? (eq? nsym 'viking-fighter))
                 (and protoss-confirmed-banshee-or-sptl? protoss-urgent-aa-reaper-stalker-due? (eq? nsym 'stalker))
                 (and protoss-banshee-gate3-due? (eq? nsym 'gateway))
                 (and protoss-anti-tempest-stargate-due? (eq? nsym 'stargate))
                 (and protoss-anti-tempest-fleet-beacon-due? (eq? nsym 'fleet-beacon))
                 (and protoss-anti-tempest-blink-due? (eq? nsym 'blink))
                 (and terran-overdue-first-factory-unlock? (eq? nsym 'factory))
                 (and protoss-pvp-blink-priority-due? (eq? nsym 'blink))
                 (and protoss-pvp-weapons1-priority-due? (eq? nsym 'protoss-ground-weapons-1))
                 (and protoss-pvp-twilight-for-blink-due? (eq? nsym 'twilight-council))
                 (and protoss-pvp-forge-for-w1-due? (eq? nsym 'forge))
                 (and protoss-mandatory-templar-archive-due? (eq? nsym 'templar-archive))
                 (and protoss-midgame-disruptor-due? (eq? nsym 'disruptor))
                 (and protoss-pvt-2nd-robo-due? (eq? nsym 'robotics-facility))
                 (and (or zerg-zvp-dt-lair-due? zerg-emergency-cloak-lair-due?) (eq? nsym 'lair))
                 (and (or zerg-zvp-dt-overseer-due? zerg-emergency-cloak-overseer-due?) (eq? nsym 'overseer))
                 (and zerg-zvp-dt-rw-due? (eq? nsym 'roach-warren))
                 (and zerg-zvp-dt-roach-due? (eq? nsym 'roach))
                 (and bo-goal-sym (same-brain-sym? sym bo-goal-sym))
                 (is-repaired-prereq? sym)
                 (eq? (sc2-tech-node-category node) 'expansion)
                 (and (memq nsym '(hatchery nexus command-center
                                   spawning-pool barracks gateway cybernetics-core
                                   roach-warren baneling-nest lair hive orbital-command
                                   factory starport robotics-facility stargate
                                   twilight-council forge engineering-bay armory
                                   fleet-beacon greater-spire fusion-core robotics-bay
                                   templar-archive dark-shrine lurker-den ultralisk-cavern))
                      #t))))
      (and node
           (not (wd-sym-on-cooldown? nsym))
           (not (zerg-2base-3rd-hatch-deferred-sym? nsym))
           (not (and zvz-no-enemy-air-combat? (eq? nsym 'spire)))
           (or supply-sym?
               (and zero-townhall-rebuild-due? (eq? nsym race-expand-sym))
               (not supply-preempt-now?))
           (or supply-sym?
               (and zero-townhall-rebuild-due? (eq? nsym race-expand-sym))
               (and (eq? nsym race-expand-sym)
                    (= active-bases 1)
                    (<= total-townhalls-incl-pending 1)
                    (not terran-1base-cc-lock-broken?)
                    (not protoss-pvz-12pool-block-nexus2?)
                    (or (>= minerals 250)
                        (and pvp-early-nat-nexus-due? (>= minerals 50))
                        (and (eq? race 'Protoss)
                             (>= minerals 150)
                             (not under-early-rush-crisis?)
                             (not early-ling-rush-defense-active?)
                             (not early-proxy-marauder-rush-active?)
                             (<= enemy-threat-supply (* 0.75 (max 4 army-supply))))
                        (and (>= minerals 150)
                             (not under-attack?)
                             (not under-early-rush-crisis?)
                             (not early-ling-rush-defense-active?)
                             (not early-proxy-marauder-rush-active?))))
               (and zerg-late-low-min-high-gas-3rd-hatch-due? (eq? nsym 'hatchery))
               (and (or zerg-cap-air-spire-due? zerg-anti-lib-banshee-spire-due?) (eq? nsym 'spire))
               (and protoss-anti-tempest-fleet-beacon-due? (eq? nsym 'fleet-beacon))
               (and zerg-t3-siege-tech-active?
                    (memq nsym '(hive greater-spire spire infestation-pit)))
               (and (or zerg-cap-air-corruptor-priority-due? zerg-anti-lib-banshee-corruptor-due?) (eq? nsym 'corruptor))
               (and protoss-colossus-core2-due? (eq? nsym 'colossus))
               (and protoss-midgame-robo-bay-due? (eq? nsym 'robotics-bay))
               (and terran-overdue-first-factory-unlock? (eq? nsym 'factory))
               (and protoss-mandatory-templar-archive-due? (eq? nsym 'templar-archive))
               (and zerg-mass-air-aa-tech-due? (eq? nsym 'hydralisk-den))
               (and midgame-1base-natural-due? (not terran-1base-cc-lock-broken?) (eq? nsym race-expand-sym)
                    (or late-1base-commit-expand-due? (>= minerals 175)))
               (and (or terran-1base-nat-cc-lock? terran-1base-past-315-nat-cc-due?)
                    (not terran-1base-cc-lock-broken?)
                    (eq? nsym 'command-center))
               tvt-core-tank-escrow?
               emergency-cloak-escrow?
               tvt-factl-escrow?
               (and (or terran-3rd-cc-due? terran-4th-cc-due?)
                    (eq? nsym 'command-center)
                    (or (> ws-depleting-bases 0) (>= minerals 200)))
               (and protoss-3rd-nexus-oversat-urgent?
                    (eq? nsym 'nexus)
                    (or (> ws-depleting-bases 0) (>= minerals 150)))
               (not (macro-escrow-in-backoff? escrow-state-entry frame nsym)))
           (or (not (eq? (sc2-tech-node-kind node) 'research))
               (and (not (protoss-pvp-upgrade-blocked-now? nsym))
                    (upgrade-allowed-by-unit-and-order-gates?
                     race nsym frame workers ready-bldg-counts total-bldg-counts
                     unit-counts researched-upgrades pending-upgrades)
                    (protoss-air-upgrade-gate-ok? nsym total-bldg-counts unit-counts)))
           (or (>= workers 6)
               zero-townhall-rebuild-due?
               emergency-cloak-escrow?
               (and early-worker-rush-active?
                    (>= workers 2)
                    (memq nsym '(spawning-pool spine-crawler zergling
                                 supply-depot barracks marine
                                 pylon gateway zealot)))
               (and emergency-army-before-workers?
                    (eq? (sc2-tech-node-category node) 'combat-unit)))
           (or (>= minerals (sc2-tech-node-min-cost node))
               has-mineral-income?
               (and zero-townhall-rebuild-due? (eq? nsym race-expand-sym))
               (and zerg-late-low-min-high-gas-3rd-hatch-due? (eq? nsym 'hatchery)))
           (or (>= gas (sc2-tech-node-gas-cost node)) has-gas-income?)
           (or supply-sym?
               nat-exp-sym?
               (and zero-townhall-rebuild-due? (eq? nsym race-expand-sym))
               (and zerg-late-low-min-high-gas-3rd-hatch-due? (eq? nsym 'hatchery))
               (can-fund-within-frames?
                minerals gas
                (sc2-tech-node-min-cost node) (sc2-tech-node-gas-cost node)
                mineral-harvesters gas-harvesters
                workers ready-bldg-counts race
                #:frames (if core-or-bo-escrow? 480 120)))
           (not (step-already-satisfied? sym))
           (step-prereqs-ready? sym)))
    (if (symbol? sym)
        (hash-ref! can-escrow-cache sym compute)
        (compute)))

  (define enemy-surplus-queens (enemy-surplus-queen-combat-cnt enemy-u-counts))
  (define enemy-sustain-gnd? (enemy-sustained-bio-caster-ground? enemy-u-counts))
  (define enemy-high-sustain-gnd? (enemy-high-sustain-ground-mass? enemy-u-counts))
  (define terran-need-ghost? (or (terran-enemy-needs-ghost? enemy-u-counts) enemy-high-sustain-gnd?))
  (define terran-need-lib? (terran-enemy-needs-liberator? enemy-u-counts))
  (define desired-rax-tl
    (max (if enemy-high-sustain-gnd? 1 0) ; physics: >=1 Barracks TechLab required for EMP Ghosts
         (terran-desired-barracks-techlabs race enemy-race (tb# 'barracks))))
  (define desired-factories
    (terran-effective-desired-factories
     race enemy-race active-bases effective-phase-supply ready-bldg-counts enemy-u-counts gas))
  (define desired-ghosts
    (terran-anti-sustain-ghost-target
     enemy-u-counts (terran-desired-ghost-cap active-bases supply-used enemy-race enemy-u-counts)))
  (define desired-libs
    (terran-desired-liberator-cap active-bases enemy-u-counts))
  ;; OWM belief signals (`believed-enemy-army-supply` & `opp-stopped-expanding?`) for standing army parity.
  (define believed-opp-army-sup
    (hash-ref (macro-game-plan-owm-signals-used game-plan) 'believed-army-supply 0.0))
  (define opp-stopped-expanding?
    (hash-ref (macro-game-plan-owm-signals-used game-plan) 'stopped-expanding? #f))
  ;; Declarative all-3-race army parity floor from `macro-game-plan` (lifts Zerg-only gate!)
  (define belief-army-floor (macro-game-plan-army-parity-floor game-plan))
  (define belief-army-deficit? (macro-game-plan-army-deficit? game-plan))
  (define zerg-known-or-believed-enemy-sup
    (max (exact->inexact enemy-threat-supply) believed-opp-army-sup))
  (define zerg-midgame-enemy-army-drone-brake?
    (and (eq? race 'Zerg)
         (>= frame 7392)
         (rb? 'spawning-pool)
         (or (and (>= workers 55)
                  (>= zerg-known-or-believed-enemy-sup
                      (* 1.15 (max 20.0 (exact->inexact army-supply)))))
             (and opp-stopped-expanding?
                  (>= workers 50)
                  (>= believed-opp-army-sup
                      (* 1.10 (max 20.0 (exact->inexact army-supply))))))))

  ;; Continuous OWM arrival-weighted Zerg safety controller + volatile ZvZ mirror army prior.
  (define zerg-owm-rush-p
    (hash-ref (macro-game-plan-owm-signals-used game-plan) 'rush-prob 0.0))
  (define zerg-owm-proxy-p
    (hash-ref (macro-game-plan-owm-signals-used game-plan) 'proxy-prob 0.0))
  (define zerg-zvz-mirror-prior-army
    (if (and (eq? race 'Zerg)
             (eq? enemy-race 'Zerg)
             (hash? open-facility-slots)
             (>= workers 44)) ; pro-data: 2-base ZvZ saturation threshold
        (pro-target-army-supply-at 'Zerg 'Zerg frame)
        0.0))
  (define zerg-continuous-arrival-floor
    (compute-owm-arrival-safety-floor
     #:race race
     #:enemy-race enemy-race
     #:frame frame
     #:nat-frame (pro-natural-frame race enemy-race)
     #:workers workers
     #:believed-army-supply (max believed-opp-army-sup zerg-zvz-mirror-prior-army)
     #:enemy-threat-supply enemy-threat-supply
     #:under-attack? under-attack?
     #:stopped-expanding? opp-stopped-expanding?
     #:rush-prob (max zerg-owm-rush-p (if (> zerg-zvz-mirror-prior-army 0.0) 0.95 0.0))
     #:proxy-prob zerg-owm-proxy-p))
  (define zerg-wave-safety-floor
    (cond
      [(not (eq? race 'Zerg)) 0.0]
      [(<= (rb# 'spawning-pool) 0) 0.0]
      [(or under-attack? (> enemy-threat-supply 0))
       (max belief-army-floor
            zerg-continuous-arrival-floor
            (exact->inexact (max 6 (exact-ceiling (* 1.15 enemy-threat-supply)))))]
      [(> zerg-continuous-arrival-floor 0.0)
       (max belief-army-floor zerg-continuous-arrival-floor)]
      [(> belief-army-floor 0.0)
       (max belief-army-floor
            (cond [(>= workers PRO-INFRA-WORKERS-KNOT-2) 10.0]
                  [(>= workers 44)  6.0] ; pro-data: 2-base minimal safety lings
                  [(>= workers 24)  2.0] ; pro-data: natural minimal scouting pair
                  [else 0.0]))]
      [(>= workers PRO-INFRA-WORKERS-KNOT-2) 10.0]
      [(>= workers 44)  6.0] ; pro-data: 2-base minimal safety lings
      [(>= workers 24)  2.0] ; pro-data: natural minimal scouting pair
      [else 0.0]))
  (define zerg-army-step-ok?
    (or (not (eq? race 'Zerg))
        (>= (exact->inexact army-supply) zerg-wave-safety-floor)))

  ;; 4. Generate econ-ledger candidates + inject dyn-plan next-actions, prereq repairs, and emergency recovery.
  (define race-max-workers
    (if cheese-active?
        (min cheese-worker-cap (race-macro-worker-cap race))
        (race-macro-worker-cap race)))
  (define raw-cands
    (map (lambda (c)
           (define a0 (priority-candidate-action c))
           (define a1 (reproject-sw-build-action-symmetric a0 base-x base-y nat-x nat-y))
           (if (eq? a1 a0) c (struct-copy priority-candidate c [action a1])))
         (generate-race-priority-candidates
          #:race race #:frame frame #:minerals minerals #:gas gas
          #:supply-left (max 0 supply-left) #:supply-cap (max 1 supply-cap) #:pending-supply pending-supply ; physics: non-negative supply clamp
          #:workers workers #:target-workers (min race-max-workers target-workers)
          #:active-bases active-bases #:desired-bases eff-desired-bases
          #:production-facilities (max 1 prod-fac-count) #:max-facilities max-fac-count ; physics: >=1 facility baseline
          #:army-supply army-supply #:enemy-threat-supply enemy-threat-supply #:under-attack? under-attack?
          #:requires-anti-air? eff-req-aa? #:requires-detection? eff-req-det?
          #:supply-at-risk? (or supply-at-risk? (< supply-left 0) supply-lockout-active?) #:supply-buffer supply-buffer ; physics: <0 supply deficit check
          #:ally-buildings '() #:ready-buildings '() #:ally-units '() #:researched-upgrades all-upgs
          #:open-prod-slots open-facility-slots #:bo-active-goal effective-bo-goal #:enemy-race enemy-race
          #:enemy-unit-counts enemy-u-counts #:enemy-building-counts enemy-b-counts #:benchmark-targets benchmark-targets
          #:unit-counts unit-counts #:total-building-counts total-bldg-counts #:ready-building-counts ready-bldg-counts
          #:base-x base-x #:base-y base-y #:nat-x nat-x #:nat-y nat-y #:third-x third-x #:third-y third-y
          #:depleting-bases ws-depleting-bases #:natural-blocked? ws-natural-blocked? #:mirror-signals raw-mirror-signals
          #:strategic-goals post-bo-goals #:post-bo-deviation post-bo-deviation)))

  (define slice15-meta (hash-ref dyn-plan-ctx-slice15-table dp-ctx (hasheq)))
  (define opp-commitment-ht (hash-ref slice15-meta 'opp-commitment-ht (hasheq)))
  (define loss-recovery-ht (hash-ref slice15-meta 'loss-recovery-ht (hasheq)))
  (define opp-cap-air-override? (eq? (hash-ref slice15-meta 'opp-cap-air-override? #f) #t))
  (define opp-rec-counters (map normalize-brain-sym (hash-ref slice15-meta 'opp-rec-counters '())))
  (define opp-suppressed-units (map normalize-brain-sym (hash-ref slice15-meta 'opp-suppressed-units '())))
  (define loss-recovery-mode (hash-ref slice15-meta 'loss-recovery-mode 'none))
  (define lr-unlock-locked-path? (eq? (hash-ref slice15-meta 'unlock-locked-path? #f) #t))
  (define lr-preempt-greedy-tech? (eq? (hash-ref loss-recovery-ht 'preempt-greedy-tech? #f) #t))
  (define lr-boost-workers? (eq? (hash-ref loss-recovery-ht 'boost-workers? #f) #t))
  (define lr-boost-expand? (eq? (hash-ref loss-recovery-ht 'boost-expand? #f) #t))
  (define lr-boost-static-def? (eq? (hash-ref loss-recovery-ht 'boost-static-defense? #f) #t))
  (define slice15-defense-stabilized?
    (eq? (hash-ref slice15-meta 'defense-stabilized? #t) #t))
  (define slice15-base-loss-expand-now?
    (and (eq? loss-recovery-mode 'base-loss-recovery)
         lr-boost-expand?
         slice15-defense-stabilized?))
  (define cap-air-boost-table
    (if opp-cap-air-override? (slice15-cap-air-counter-utility-table race) (hasheq)))
  (define wipe-counter-boost-table
    (if (and (eq? loss-recovery-mode 'army-wipe-counter-pivot-recovery)
             (not opp-cap-air-override?))
        (slice15-race-counter-list-from-opp race opp-rec-counters ready-bldg-counts unit-counts)
        (hasheq)))
  (define wipe-suppressed-units
    (if (eq? loss-recovery-mode 'army-wipe-counter-pivot-recovery)
        (let* ([has-ready-counter?
                (for/or ([k (in-hash-keys wipe-counter-boost-table)])
                  (sc2-tech-prereqs-ready? k ready-bldg-counts unit-counts))]
               [core-backbone-syms
                '(marine marauder siege-tank medivac viking-fighter zealot stalker immortal colossus archon high-templar
                  zergling baneling roach ravager hydralisk lurker corruptor)]
               [ally-prev-failing
                (if has-ready-counter?
                    (for/list ([(u cnt) (in-hash unit-counts)]
                               #:when (and (real? cnt) (> cnt 0) ; physics: positive unit count check
                                           (let ([nu (normalize-brain-sym u)]
                                                 [nd (lookup-sc2-tech-node (normalize-brain-sym u))])
                                             (and nd
                                                  (eq? (sc2-tech-node-category nd) 'combat-unit)
                                                  (not (memq nu core-backbone-syms))
                                                  (not (memq nu opp-rec-counters))
                                                  (not (hash-has-key? wipe-counter-boost-table nu))))))
                      (normalize-brain-sym u))
                    '())])
          (remove-duplicates (append opp-suppressed-units ally-prev-failing) eq?))
        '()))
  (define cap-air-gas-starved-mineral-sink?
    (and opp-cap-air-override? (>= minerals 800) (< gas 150))) ; governor-param: >=800M/<150G mineral sink release
  (define slice15-all-suppressed-units
    (filter
     (lambda (s)
       (not (counter-role-exempt-from-suppression?
             race s enemy-u-counts
             #:opp-cap-air-override? opp-cap-air-override?
             #:total-bldg-counts total-bldg-counts #:minerals minerals #:gas gas)))
     (remove-duplicates
      (append (if opp-cap-air-override?
                  (if cap-air-gas-starved-mineral-sink?
                      (filter (lambda (s) (not (memq s '(zergling marine zealot)))) *slice15-cap-air-suppressed-syms*)
                      *slice15-cap-air-suppressed-syms*)
                  '())
              wipe-suppressed-units)
      eq?)))
  (define slice15-mineral-def-syms (slice15-mineral-line-static-def-syms race))
  (define slice15-choke-def-syms (slice15-choke-static-def-syms race))
  (define slice15-worker-sym (case race [(Zerg) 'drone] [(Terran) 'scv] [else 'probe]))

  (define mirror-proxy-post
    (if (hash? raw-mirror-signals)
        (let ([p (hash-ref raw-mirror-signals 'proxy-all-in-posterior 0.0)])
          (if (real? p) (exact->inexact p) 0.0))
        0.0))
  (define mirror-rush-prob
    (max (if early-worker-rush-active? 0.91 0.0)
         mirror-proxy-post
         (if (hash? raw-mirror-signals)
             (let ([v (or (hash-ref raw-mirror-signals 'rush-prob #f)
                          (hash-ref raw-mirror-signals 'bayesian-rush #f)
                          0.0)])
               (if (real? v) (exact->inexact v) 0.0))
             0.0)))
  (define mirror-enemy-1base-double-gas?
    (and (hash? raw-mirror-signals)
         (not (not (hash-ref raw-mirror-signals 'enemy-1base-double-gas? #f)))))
  (define mirror-enemy-missing-main-prod?
    (and (hash? raw-mirror-signals)
         (not (not (hash-ref raw-mirror-signals 'enemy-missing-main-prod? #f)))))
  (define mirror-enemy-early-pool?
    (and (hash? raw-mirror-signals)
         (not (not (hash-ref raw-mirror-signals 'enemy-early-pool? #f)))))
  (define mirror-protoss-wall-needs-slot3?
    (and (hash? raw-mirror-signals)
         (not (not (hash-ref raw-mirror-signals 'protoss-wall-needs-slot3? #f)))))
  (define l85-cyclone-needs-techlab? (sc2-unit-requires-techlab? 'cyclone))
  (define l85-proxy-or-1base-aggro-active?
    (and (< frame 7392)
         (not early-worker-rush-active?)
         (or (>= mirror-rush-prob 0.55)
             mirror-enemy-1base-double-gas?
             mirror-enemy-missing-main-prod?)))
  (define l85-protoss-rush-immortal-first?
    (and (eq? race 'Protoss)
         (< frame 7392)
         (not early-worker-rush-active?)
         (or (>= mirror-rush-prob 0.45)
             mirror-enemy-1base-double-gas?
             mirror-enemy-missing-main-prod?
             mirror-enemy-early-pool?)
         (< (u# 'immortal) (if (eq? enemy-race 'Zerg) 1 2))))
  ;; In peaceful PvP (win >= 0.70, 0 threat), speculative Bayesian rush posteriors do not suppress Natural Nexus.
  (define pvp-win-prob-early
    (if (hash? raw-mirror-signals)
        (let ([v (hash-ref raw-mirror-signals 'win-prob 0.50)])
          (if (real? v) (exact->inexact v) 0.50))
        0.50))
  (define pvp-forward-proxy-detected?
    (and (hash? raw-mirror-signals)
         (not (not (or (hash-ref raw-mirror-signals 'forward-proxy-detected? #f)
                       (hash-ref raw-mirror-signals 'proxy-building-detected? #f))))))
  (define pvp-concrete-aggro?
    (or under-attack?
        pvp-forward-proxy-detected?
        (> enemy-threat-supply 0)))
  (define pvp-speculative-rush-ignored?
    (and (eq? race 'Protoss)
         (eq? enemy-race 'Protoss)
         (not pvp-concrete-aggro?)
         (>= pvp-win-prob-early 0.70)))
  (define l85-protoss-proxy-def-active?
    (and l85-proxy-or-1base-aggro-active?
         (not pvp-speculative-rush-ignored?)
         (eq? race 'Protoss)
         (memq enemy-race '(Terran Protoss))
         (< army-supply 26)))
  (define l85-protoss-post-hold-expand-ok?
    (and l85-protoss-proxy-def-active?
         (>= frame 4928) ; pro-data: >=3:40 post-proxy-hold natural window
         (or (tb? 'shield-battery)
             (one-base-oversaturated-hold-release?
              #:active-bases active-bases #:total-bases total-townhalls-incl-pending
              #:workers workers #:army-supply army-supply
              #:enemy-threat-supply enemy-threat-supply #:under-attack? under-attack?))
         (>= army-supply 8) ; pro-data: >=8 army supply post-hold floor
         (>= army-supply (* 0.9 enemy-threat-supply)) ; physics: >=0.9x threat coverage
         (or (not under-attack?) (>= army-supply (max 12 (* 1.1 enemy-threat-supply)))))) ; physics: >=1.1x threat coverage under attack
  (define l85-protoss-proxy-hold-nexus?
    (and l85-protoss-proxy-def-active?
         (not l85-protoss-post-hold-expand-ok?)
         (<= total-townhalls-incl-pending 1) ; physics: single-Nexus 1-base hold check
         (or (and (= (tb# 'shield-battery) 0) ; physics: zero Shield Battery check
                  (not (one-base-oversaturated-hold-release?
                        #:active-bases active-bases #:total-bases total-townhalls-incl-pending
                        #:workers workers #:army-supply army-supply
                        #:enemy-threat-supply enemy-threat-supply #:under-attack? under-attack?
                        #:min-army-supply 14))) ; pro-data: >=24w + >=14 army releases 1-base battery hold
             (and (< (u# 'immortal) 1) (< army-supply 14)) ; pro-data: >=14 army supply releases non-Robo branch Nexus hold
             (< army-supply 10)))) ; pro-data: <10 army supply minimum proxy hold
  (define l85-tvp-proxy-def-active?
    (and l85-proxy-or-1base-aggro-active? (eq? race 'Terran) (eq? enemy-race 'Protoss) (< army-supply 26))) ; governor-param: <26 army proxy window
  (define l85-tvp-post-hold-expand-ok?
    (and l85-tvp-proxy-def-active? (>= frame 4928) (tb? 'bunker) (>= army-supply 8) ; pro-data: >=3:40 Bunker + >=8 army post-hold
         (>= army-supply (* 0.9 enemy-threat-supply)) ; physics: >=0.9x threat coverage
         (or (not under-attack?) (>= army-supply (max 12 (* 1.1 enemy-threat-supply)))))) ; physics: >=1.1x threat coverage under attack
  (define early-enemy-combat-seen?
    (or (eu? 'zergling) (eu? 'zealot) (eu? 'adept) (eu? 'stalker) (eu? 'marine) (eu? 'marauder) (eu? 'reaper) (eu? 'roach)))
  (define early-enemy-combat-arrived?
    (and (< frame 3360)
         (or under-attack?
             (>= enemy-threat-supply 2)
             (>= (eu# 'zergling) 6)
             (and (>= (eu# 'zergling) 4)
                  (or (> enemy-threat-supply 0) (< frame 2688)))
             (and (>= (eu# 'zergling) 2) (> enemy-threat-supply 0))
             (>= (eu# 'zealot) 2)
             (and (>= (eu# 'zealot) 1) (> enemy-threat-supply 0))
             (>= (eu# 'marine) 2)
             (>= (eu# 'marauder) 1))))
  (define terran-tvz-post-wall-nat-ready?
    (and (eq? race 'Terran)
         (eq? enemy-race 'Zerg)
         (>= frame 1680)
         (>= (tb# 'supply-depot) 2)
         (>= (tb# 'barracks) 1)
         (>= (tb# 'refinery) 1)))
  (define terran-walled-now?
    (and (eq? race 'Terran)
         (>= (tb# 'supply-depot) 2)
         (>= (tb# 'barracks) 1)
         (or (tb? 'bunker)
             (>= (+ (u# 'marine) (u# 'reaper)) 1))))
  (define terran-tvz-sealed-wall-holds-light-lings?
    (and terran-tvz-post-wall-nat-ready?
         (<= active-bases 2)
         (<= total-townhalls-incl-pending 2)
         (not under-attack?)
         (not under-early-rush-crisis?)
         (<= (eu# 'zergling) 6)
         (= (eu# 'roach) 0)
         (= (eu# 'ravager) 0)
         (= (eu# 'baneling) 0)
         (or (and (< (eu# 'zergling) 6)
                  (< enemy-threat-supply 3.0)
                  (or (tb? 'bunker) (>= (+ (u# 'marine) (u# 'reaper)) 1) (>= minerals 200))) ; physics: walled Terran calm vs <6 non-attacking Lings
             (and (<= enemy-threat-supply 3.0)
                  (or (<= (eu# 'zergling) 2) (tb? 'bunker) (>= (u# 'marine) 2))
                  (or (>= (+ (u# 'marine) (u# 'reaper)) 1) (>= minerals 200)))))) ; physics: walled Terran fortified vs <=6 non-attacking Lings
  (define early-enemy-real-combat-arrived?
    (and (< frame 3360)
         (not terran-tvz-sealed-wall-holds-light-lings?)
         (or under-attack?
             (> enemy-threat-supply 2.0)
             (>= (eu# 'marauder) 1)
             (>= (eu# 'zealot) 2)
             (>= (eu# 'zergling) 4)
             (>= (eu# 'marine) 4)
             (and (> enemy-threat-supply 0)
                  (or (>= (eu# 'zergling) 2) (>= (eu# 'zealot) 1) (>= (eu# 'marine) 2))))))
  (define enemy-worker-cnt-early (eu#sum 'probe 'scv 'drone))
  (define enemy-combat-cnt-early
    (for/sum ([u (in-list '(zealot stalker adept immortal colossus disruptor high-templar dark-templar
                            archon sentry phoenix void-ray oracle tempest carrier mothership
                            marine marauder reaper siege-tank siege-tank-sieged hellion hellbat
                            cyclone widow-mine thor ghost viking-fighter banshee liberator battlecruiser
                            zergling baneling roach ravager hydralisk lurker lurker-burrowed
                            ultralisk mutalisk corruptor brood-lord))])
      (eu# u)))
  (define protoss-post-worker-rush-release-cyber?
    (and (eq? race 'Protoss)
         (not (eq? enemy-race 'Zerg))
         (= enemy-combat-cnt-early 0)
         (not eff-req-aa?)
         (not eff-req-det?)
         (or (and (> enemy-worker-cnt-early 0)
                  (< enemy-worker-cnt-early 3)
                  (<= enemy-threat-supply 3.0)
                  (or (>= (u# 'zealot) 1)
                      (>= frame 2240)))
             (and (= enemy-worker-cnt-early 0)
                  (<= enemy-threat-supply 2.0)
                  (or (>= (u# 'zealot) 1)
                      (>= frame 2400)))
             (and (>= (u# 'zealot) 2)
                  (>= frame 2400)
                  (<= enemy-threat-supply 6.0)))))
  (define early-rush-override-active?
    (or (and early-worker-rush-active?
             (not protoss-post-worker-rush-release-cyber?))
        (and (< frame 5040)
             (not terran-tvz-sealed-wall-holds-light-lings?)
             (not protoss-post-worker-rush-release-cyber?)
             (not eff-req-det?)
             (or under-early-rush-crisis?
                 (and (or under-attack?
                          (>= enemy-threat-supply 4)
                          (and (>= mirror-rush-prob 0.50) early-enemy-combat-seen?)
                          (and (< frame 3360)
                               (or (>= (eu# 'zergling) 6)
                                   (and (>= (eu# 'zergling) 4)
                                        (or (> enemy-threat-supply 0) (< frame 2688)))
                                   (and (>= (eu# 'zergling) 2) (> enemy-threat-supply 0))
                                   (>= (eu# 'zealot) 2)
                                   (and (>= (eu# 'zealot) 1) (> enemy-threat-supply 0))
                                   (>= (eu# 'marauder) 1)
                                   (>= (eu# 'reaper) 2))))
                      (< army-supply (max 10 (+ enemy-threat-supply 4))))))))
  (define early-rush-root-sym
    (case race [(Zerg) 'spawning-pool] [(Terran) 'barracks] [else 'gateway]))
  (define protoss-pure-ling-swarm-rush?
    (and (eq? race 'Protoss)
         (not eff-req-aa?)
         (not pvt-fast-kiter-threat?)
         (>= (eu# 'zergling) 6)
         (= (eu#sum 'roach 'ravager 'hydralisk 'marauder 'reaper 'stalker 'mutalisk 'banshee 'oracle) 0)))
  (define early-rush-core-unit-sym
    (case race
      [(Zerg) 'zergling]
      [(Terran) 'marine]
      [else
       (cond
         [(and early-worker-rush-active? (< (u# 'zealot) 2))
          'zealot]
         [protoss-pure-ling-swarm-rush?
          (if (and (rb? 'cybernetics-core) (>= gas 25))
              'adept
              'zealot)]
         [(and (rb? 'cybernetics-core) (or (>= gas 50) pvt-fast-kiter-threat? (eu? 'marauder) (eu? 'reaper)))
          'stalker]
         [else 'zealot])]))
  (define early-rush-def-bldg-sym
    (case race [(Zerg) 'spine-crawler] [(Terran) 'bunker] [else 'shield-battery]))
  (define early-worker-rush-has-breakout-prod?
    (case race
      [(Zerg)    (tb? 'spawning-pool)]
      [(Terran)  (tb? 'barracks)]
      [(Protoss) (> (total-gw#) 0)]
      [else #f]))
  (define early-worker-rush-combat-unit-cnt
    (case race
      [(Zerg)
       (+ (quotient (u# 'zergling) 2) (u# 'roach) (u# 'baneling) (u# 'queen))]
      [(Terran)
       (u#sum 'marine 'marauder 'reaper 'hellion)]
      [(Protoss)
       (u#sum 'zealot 'stalker 'adept)]
      [else 0]))
  (define early-worker-rush-pause-workers?
    (and early-worker-rush-active?
         early-worker-rush-has-breakout-prod?
         (< early-worker-rush-combat-unit-cnt 3)
         (>= workers 5)))
  (define zvz-early-ling-defense-due?
    (and (eq? race 'Zerg)
         (not early-worker-rush-active?)
         (< frame 3360)
         (or (>= (eu# 'zergling) 2)
             (and (eq? enemy-race 'Zerg)
                  (or under-early-rush-crisis?
                      under-attack?
                      (> enemy-threat-supply 0)
                      (and (< frame 2688)
                           (eb? 'spawning-pool)
                           (<= (eb# 'hatchery) 1)))))))
  (define zvz-safe-pool-first-due?
    (and (eq? race 'Zerg)
         (eq? enemy-race 'Zerg)
         (< frame 2016)
         (= (tb# 'spawning-pool) 0)
         (<= total-townhalls-incl-pending 1)
         (>= supply-used 15)))
  (define tvz-early-wall-marine-before-cc-escrow?
    (and (eq? race 'Terran)
         (eq? enemy-race 'Zerg)
         (< frame 4032)
         (<= total-townhalls-incl-pending 1)
         (< (u# 'marine) 2)
         (< (tb# 'supply-depot) 2)))
  (define terran-early-rush-hold?
    (and (eq? race 'Terran) (not terran-tvz-sealed-wall-holds-light-lings?)
         (or under-early-rush-crisis?
             (and (< frame 4000) (or early-enemy-real-combat-arrived? under-attack? (> enemy-threat-supply army-supply)))) ; pro-data: pre-3:00 Terran rush hold
         (or (< (u# 'marine) 6) (and (< frame 3360) (< (tb# 'supply-depot) 2))))) ; pro-data: pre-2:30 wall depot2 hold
  (define post-pressure-rebound-3rd?
    (and (not cheese-active?) (not early-rush-override-active?) (not terran-early-rush-hold?) (not ws-wall-buildings-damaged?)
         (derive-post-pressure-third-base-rebound?
          race #:frame frame #:active-bases active-bases #:total-bases total-townhalls-incl-pending
          #:workers workers #:army-supply army-supply #:enemy-threat-supply enemy-threat-supply
          #:under-attack? under-attack? #:early-crisis? (or under-early-rush-crisis? crisis-defer?)
          #:unit-counts unit-counts #:ready-bldg-counts ready-bldg-counts
          #:enemy-unit-counts enemy-u-counts #:enemy-building-counts enemy-b-counts
          #:owm-summary ws-owm-summary #:mirror-signals raw-mirror-signals
          #:scenario-weights ws-scenario-weights)))
  (define terran-peaceful-5m-scv-first?
    (and (eq? race 'Terran) (>= frame 6720) (< frame 8736) (>= workers 36) (< workers 42) (< minerals 400) ; pro-data: 5:00-6:30 36-41w SCV-first window (<400M)
         (not (scenario-weights-has-defensive-lock? ws-scenario-weights raw-mirror-signals))))
  (define rebound-3rd-yields-to-core-tech?
    (case race
      [(Protoss)
       (or (and (rb? 'cybernetics-core) (not (memq 'warp-gate-research all-upgs)) (>= gas 50) (< minerals 450)) ; physics: Nexus(400M)+WarpGate(50M/50G)
           (and (rb? 'robotics-facility) (rb? 'robotics-bay) (< (u# 'colossus) 2) (>= gas 150) (< minerals 700)) ; physics: Nexus(400M)+Colossus(300M)
           (and (>= (eu# 'tempest) 1) (or (= (tb# 'fleet-beacon) 0) (not (memq 'blink all-upgs))) (< minerals 700)))] ; physics: Nexus(400M)+FleetBeacon(300M)
      [(Terran)
       (or (and (rb? 'barracks-techlab) (not (memq 'stimpack all-upgs))
                (or (not (hash? open-facility-slots)) (> (hash-ref open-facility-slots 'barracks-techlab 0) 0))
                (>= gas 100) (< minerals 500)) ; physics: CC(400M)+Stimpack(100M/100G)
           (and (<= (tb# 'orbital-command) 1) (>= (eb# 'photon-cannon) 1) (< (u# 'siege-tank) 2) (< minerals 550)))] ; physics: CC(400M)+SiegeTank(150M)
      [(Zerg)
       (or (and (rb? 'spawning-pool) (not (memq 'metabolic-boost all-upgs)) (>= gas 100) (< minerals 375)) ; physics: Hatch(275M)+LingSpeed(100M/100G)
           (and (rb? 'spawning-pool) (rb? 'hatchery) (= (tb# 'lair) 0) (= (tb# 'hive) 0)
                (or (eq? enemy-race 'Terran) (>= frame (SC2-SECONDS->FRAMES 300.0)) eff-req-aa? eff-req-det?) ; pro-data: ZvT / >=5:00 / AA-det Lair window
                (>= gas 100) (< minerals 425)))] ; physics: Hatch(275M)+Lair(150M/100G)
      [else #f]))
  (define active-rebound-3rd?
    (and post-pressure-rebound-3rd?
         (not rebound-3rd-yields-to-core-tech?)
         (or (not eff-req-aa?) (<= enemy-threat-supply 0) (>= minerals 400)))) ; physics: avoid <400M expansion escrow lock while AA counter drains bank
  (define two-base-oversat-3rd?
    (and (not early-rush-override-active?) (not terran-early-rush-hold?) (not under-early-rush-crisis?)
         (two-base-oversaturated-third-due?
          race #:active-bases active-bases #:total-bases total-townhalls-incl-pending
          #:workers workers #:army-supply army-supply #:enemy-threat-supply enemy-threat-supply
          #:under-attack? under-attack? #:cheese-active? cheese-active?)))
  (define enemy-marauder-cnt (eu# 'marauder))
  (define enemy-early-rax-cnt (eb# 'barracks))
  (define enemy-early-rax-tl-cnt (eb# 'barracks-techlab))
  (define terran-tvt-early-mass-marauder-hold?
    (and (eq? race 'Terran) (eq? enemy-race 'Terran) (< frame 8736) ; pro-data: pre-6:30 TvT Marauder rush hold
         (not eff-req-det?) (not opp-cap-air-override?)
         (not (and (>= active-bases 2) (>= workers 36) (>= army-supply 20) (not under-attack?) ; pro-data: 36w/20sup stabilized 2-base
                   (<= enemy-threat-supply army-supply) (>= (eu# 'marine) (* 2 (max 1 enemy-marauder-cnt)))))
         (or (>= enemy-marauder-cnt 4)
             (and (< frame 6048) (>= enemy-marauder-cnt 2) (>= enemy-early-rax-tl-cnt 2) ; pro-data: pre-4:30 2-TechLab proxy/rush
                  (<= (eb# 'command-center) 1) (< army-supply 20))) ; pro-data: <20 army supply 1-base alert
         (< army-supply (max 28 (+ (* 2 enemy-marauder-cnt) enemy-threat-supply 6))))) ; pro-data: 28 army supply Marauder hold cap
  (define terran-tvt-marauder-concussive-due?
    (and terran-tvt-early-mass-marauder-hold?
         (rb? 'barracks-techlab)
         (slot-open? 'barracks-techlab)
         (>= (u# 'marauder) 1)
         (>= (tb# 'bunker) 1)
         (or (tb? 'factory)
             (>= gas 100))
         (not (step-already-satisfied? 'concussive-shells))))
  (define early-proxy-marauder-rush-active?
    (and (< frame 7392)
         (memq race '(Terran Protoss))
         (not eff-req-det?)
         (not opp-cap-air-override?)
         (not (protoss-enemy-capital-air? enemy-u-counts))
         (not (and (>= active-bases 2)
                   (>= workers 36)
                   (>= army-supply 16)
                   (not under-attack?)
                   (<= enemy-threat-supply army-supply)
                   (>= (eu# 'marine) (* 2 (max 1 enemy-marauder-cnt)))))
         (or (>= enemy-marauder-cnt 3)
             (and (< frame 5600) (>= enemy-marauder-cnt 2))
             (and (< frame 4480)
                  (>= enemy-early-rax-cnt 2)
                  (<= (eb# 'command-center) 1)
                  (< army-supply 16)))
         (< army-supply (max 22 (+ (* 2 enemy-marauder-cnt) enemy-threat-supply 6)))))
  (define (early-proxy-marauder-suppressed-sym? nsym)
    (or (and early-proxy-marauder-rush-active?
             (or (memq nsym '(starport robotics-bay twilight-council forge engineering-bay armory
                              reaper widow-mine hellion command-center nexus))
                 (and (eq? race 'Protoss)
                      (or (and (eq? nsym 'gateway)
                               (>= (total-gw#) 2) ; pro-data: >=2 Gateways cap before Robo/Immortal vs proxy Marauder
                               (or (and (= (tb# 'robotics-facility) 0) (rb? 'cybernetics-core) (< minerals 350)) ; physics: 200M/100G funds Robo->Immortal before GW#3
                                   (and (< (u# 'stalker) 6) ; pro-data: <6 Stalkers early 2-Gate cap
                                        (or (< minerals 275) ; physics: Gateway(150M) + Stalker(125M)
                                            (and (hash? open-facility-slots)
                                                 (> (+ (hash-ref open-facility-slots 'gateway 0) (hash-ref open-facility-slots 'warp-gate 0)) 0)))))) ; physics: open GW slot
                          (and (eq? nsym 'robotics-facility)
                               (not (protoss-anti-armored-rush-robo-ready? ready-bldg-counts total-bldg-counts unit-counts))
                               (not requires-detection?)
                               (= (eu# 'banshee) 0) ; physics: zero Banshee cloak check
                               (= (+ (eu# 'widow-mine) (eu# 'widow-mine-burrowed)) 0)))) ; physics: zero Widow Mine check
                 (and (eq? race 'Terran)
                      (eq? nsym 'barracks)
                      (>= (tb# 'barracks) 2)
                      (tb? 'factory)
                      (= (u# 'siege-tank) 0))))
        (and terran-tvt-early-mass-marauder-hold?
             (or (memq nsym '(starport engineering-bay armory reaper widow-mine hellion))
                 (and (eq? nsym 'barracks) (>= (tb# 'barracks) 2) (tb? 'factory) (= (u# 'siege-tank) 0))))))
  (define (early-proxy-marauder-boost-info nsym)
    (and (or early-proxy-marauder-rush-active? terran-tvt-early-mass-marauder-hold?)
         (case race
           [(Terran)
            (define bio-cnt (+ (u# 'marine) (u# 'marauder)))
            (cond
              [(and (eq? nsym 'siege-tank) (rb? 'factory-techlab))
               (cons 1150.0 (and (>= gas 75) (>= minerals 100)))]
              [(and terran-tvt-marauder-concussive-due?
                    (eq? nsym 'concussive-shells))
               (cons 906.0 (and (>= minerals 50) (>= gas 50)))]
              [(and (eq? nsym 'marauder) (>= enemy-marauder-cnt 2) (rb? 'barracks-techlab))
               (cons 905.0 (>= gas 25))]
              [(and terran-tvt-early-mass-marauder-hold?
                    (eq? nsym 'factory)
                    (rb? 'barracks)
                    (= (tb# 'factory) 0)
                    (>= gas 75)
                    (or (>= (tb# 'bunker) 1) (>= army-supply 4)))
               (cons 902.0 (and (>= minerals 150) (>= gas 100)))]
              [(and (eq? nsym 'factory-techlab)
                    (rb? 'factory)
                    (= (tb# 'factory-techlab) 0)
                    (not (facility-addon-slot-occupied? 'factory-techlab ready-bldg-counts total-bldg-counts #:min-ready-floor 1)))
               (cons 900.0 (and (>= army-supply 4) (>= (tb# 'bunker) 1) (>= minerals 50) (>= gas 25)))]
              [(and (eq? nsym 'bunker) (rb? 'barracks) (= (tb# 'bunker) 0) (>= bio-cnt 2))
               (if (and (>= army-supply 4) (not supply-preempt-now?))
                   (cons 898.0 #t)
                   (cons 885.0 #f))]
              [(and (eq? nsym 'marine) (rb? 'barracks))
               (cons 895.0 #t)]
              [(and (eq? nsym 'barracks)
                    (tb? 'factory)
                    (< (tb# 'barracks) 2)
                    (>= minerals 150))
               (cons 883.0 #f)]
              [(and (eq? nsym 'bunker) (rb? 'barracks) (= (tb# 'bunker) 1) under-attack? (>= bio-cnt 6))
               (cons 878.0 #f)]
              [(and (eq? nsym 'factory)
                    (rb? 'barracks)
                    (= (tb# 'factory) 0)
                    (>= gas 100)
                    (>= army-supply 6))
               (cons 870.0 #t)]
              [(and (eq? nsym 'marauder) (rb? 'barracks-techlab))
               (cons 855.0 (>= gas 25))]
              [else #f])]
           [(Protoss)
            (cond
              [(and (eq? nsym 'immortal) (rb? 'robotics-facility)
                    (or (not (hash? open-facility-slots)) (> open-robo-slots 0))
                    (< (u# 'immortal) 4) (>= workers 8)) ; physics: Immortal hard-counters Armored Marauders (50 dmg + Barrier)
               (cons 1160.0 (and (>= gas 75) (or (>= minerals 150) (>= army-supply 4))))] ; physics: Immortal 275M/100G escrow
              [(and (eq? nsym 'robotics-facility) (rb? 'cybernetics-core) (= (tb# 'robotics-facility) 0) ; physics: singleton Robo #1
                    (protoss-anti-armored-rush-robo-ready? ready-bldg-counts total-bldg-counts unit-counts)
                    (or (step-already-satisfied? 'warp-gate-research)
                        (not (slot-open? 'cybernetics-core))
                        (>= (+ (u# 'stalker) (u# 'zealot) (u# 'adept)) 3) ; pro-data: >=3 GW units Robo outranks Stalker
                        (< (u# 'stalker) 2))) ; pro-data: Zealot/Battery opener unlocks Robo immediately
               (cons 912.0 (or (>= gas 50) has-gas-income?))] ; governor-param: outrank Stalker(895) so gas funds 150M/100G Robo
              [(and (eq? nsym 'stalker) (rb? 'cybernetics-core))
               (cons 895.0 (and (>= gas 50) ; physics: Stalker 50G cost
                                (not (and (rb? 'robotics-facility)
                                          (or (not (hash? open-facility-slots)) (> open-robo-slots 0))
                                          (>= gas 75) (>= minerals 150)))))] ; physics: yield bank to Immortal(275M/100G)
              [(and (eq? nsym 'warp-gate-research) (rb? 'cybernetics-core) (slot-open? 'cybernetics-core)
                    (not (step-already-satisfied? 'warp-gate-research)) (>= (u# 'stalker) 2) (>= gas 50)) ; physics: WarpGate 50M/50G
               (cons 888.0 #t)] ; governor-param: 50M/50G WarpGate completes before Robo escrow lock
              [(and (eq? nsym 'shield-battery) (rb? 'cybernetics-core)
                    (< (tb# 'shield-battery) 2) ; pro-data: 2 Shield Batteries vs proxy Marauder push
                    (or (>= army-supply 2) (>= minerals 150))) ; physics: Battery 100M + Probe 50M
               (cons 885.0 (or (>= army-supply 4) (= (tb# 'shield-battery) 0)))] ; pro-data: 1st Battery or >=4 army supply escrow
              [(and (eq? nsym 'robotics-facility) (rb? 'cybernetics-core) (= (tb# 'robotics-facility) 0) ; physics: singleton Robo #1
                    (protoss-anti-armored-rush-robo-ready? ready-bldg-counts total-bldg-counts unit-counts))
               (cons 880.0 (or (>= gas 50) has-gas-income?))] ; physics: Robo 150M/100G escrow once gas active
              [(and (eq? nsym 'gateway) (rb? 'cybernetics-core) (rb? 'pylon) (< (total-gw#) 2) (>= army-supply 2)) ; pro-data: 2nd GW
               (cons 865.0 (>= minerals 150))] ; physics: Gateway 150M cost for 2nd production gate vs proxy rush
              [(and (eq? nsym 'zealot) (> (ready-gw#) 0) (or (< gas 50) (= (rb# 'cybernetics-core) 0) (>= minerals 200))) ; physics: <50G or >=200M mineral dump
               (cons 855.0 (< gas 50))] ; physics: Zealot mineral dump when gas < 50G
              [else #f])]
           [else #f])))
  (define enemy-zergling-cnt (eu# 'zergling))
  (define enemy-roach-ravager-cnt (+ (eu# 'roach) (eu# 'ravager)))
  (define protoss-pvz-12pool-block-nexus2?
    (and (eq? race 'Protoss)
         (eq? enemy-race 'Zerg)
         (<= total-townhalls-incl-pending 1)
         (< frame 3600)
         (< army-supply 8)
         (< (u# 'zealot) 3)
         (or under-attack?
             mirror-enemy-early-pool?
             (>= mirror-rush-prob 0.55)
             (>= enemy-threat-supply 3.0)
             (>= enemy-zergling-cnt 6)
             (and (>= enemy-zergling-cnt 4)
                  (or (> enemy-threat-supply 0)
                      (< frame 2688)))
             (and (< frame 1904)
                  (eb? 'spawning-pool))
             (and (< frame 2576)
                  (>= enemy-zergling-cnt 2)
                  (> enemy-threat-supply 0)))))
  (define terran-sustained-1base-ling-flood?
    (and (eq? race 'Terran)
         (eq? enemy-race 'Zerg)
         (<= active-bases 1)
         (<= total-townhalls-incl-pending 1)
         (< frame (SC2-SECONDS->FRAMES 360.0)) ; pro-data: sustained 1-base Ling flood window (<6:00)
         (not early-worker-rush-active?)
         (not eff-req-det?)
         (>= enemy-zergling-cnt 10)
         (or (< army-supply (max 16 (+ enemy-threat-supply 6)))
             under-attack?
             ws-wall-buildings-damaged?)))
  (define early-ling-rush-defense-active?
    (and (not early-worker-rush-active?)
         (or protoss-pvz-12pool-block-nexus2?
             terran-sustained-1base-ling-flood?
             (and (or (< frame 4704)
                      (and (eq? race 'Protoss) (< frame 5376)))
                  (not terran-tvz-sealed-wall-holds-light-lings?)
                  (not (and terran-walled-now? (not under-attack?) (not under-early-rush-crisis?)
                            (< enemy-zergling-cnt 6) (< enemy-threat-supply 3.0)
                            (= (eu# 'roach) 0) (= (eu# 'ravager) 0) (= (eu# 'baneling) 0)))
                  (not eff-req-det?)
             ;; Do NOT lock Protoss into pure-Ling Zealot/Adept spam once Zerg has Roaches/Ravagers!
             (not (and (eq? race 'Protoss)
                       (or (>= enemy-roach-ravager-cnt 2)
                           (and (>= enemy-roach-ravager-cnt 1) (rb? 'cybernetics-core) (>= (u# 'zealot) 2)))))
             (or (>= enemy-zergling-cnt 6)
                 (and (>= enemy-zergling-cnt 4)
                      (or (> enemy-threat-supply 0)
                          (< frame 2688)))
                 (and (eq? race 'Zerg)
                      (eq? enemy-race 'Zerg)
                      (< frame (SC2-SECONDS->FRAMES 120.0)) ; pro-data: <2:00 12-Pool Ling arrival window
                      (or (>= enemy-zergling-cnt 2)
                          (and (>= enemy-zergling-cnt 1) under-attack?)))
                 (and (< frame 1904)
                      (eb? 'spawning-pool))
                 (and (eq? enemy-race 'Zerg)
                      (< frame 3600)
                      mirror-enemy-early-pool?)
                 (and (< frame 2688)
                      (eb? 'spawning-pool)
                      (> enemy-threat-supply 0))
                 (and (eq? race 'Protoss)
                      (eq? enemy-race 'Zerg)
                      (< frame 5376)
                      (or (and (>= enemy-zergling-cnt 2)
                               (or under-attack? (>= enemy-threat-supply 1.0)))
                          (and (< frame 3600)
                               (>= mirror-rush-prob 0.65)
                               (or (> enemy-threat-supply 0)
                                   (>= enemy-zergling-cnt 4)))))
                 (and (eq? enemy-race 'Zerg)
                      (< frame 3600)
                      (or under-early-rush-crisis?
                          (and under-attack? (>= enemy-zergling-cnt 1))
                          (and (>= mirror-rush-prob 0.65)
                               (or (>= enemy-threat-supply 1.0)
                                   (>= enemy-zergling-cnt 4))))))
             (< army-supply (max 16 (+ enemy-threat-supply 6)))))))
  (define enemy-early-marine-cnt (eu# 'marine))
  (define early-cheese-flood-active?
    (and (not early-worker-rush-active?)
         (not protoss-post-worker-rush-release-cyber?)
         (not terran-tvz-sealed-wall-holds-light-lings?)
         (not eff-req-det?)
         (or early-ling-rush-defense-active?
             (and (< frame (SC2-SECONDS->FRAMES 210.0)) ; pro-data: <3:30 early combat flood window
                  (or (if terran-walled-now?
                          (and (>= enemy-zergling-cnt 4)
                               (or under-attack? (>= enemy-zergling-cnt 6) (>= enemy-threat-supply 3.0)))
                          (>= enemy-zergling-cnt 4))
                      (and (>= enemy-early-marine-cnt 6)
                           (or under-attack? (> enemy-threat-supply 0) (>= enemy-early-marine-cnt 10)))
                      (and (>= (- enemy-combat-cnt-early (eu# 'reaper)) 4)
                           (or (not terran-walled-now?) under-attack? (>= enemy-zergling-cnt 6) (>= enemy-threat-supply 3.0))
                           (or (<= active-bases 1) (< army-supply enemy-threat-supply))
                           (or under-attack?
                               (>= enemy-threat-supply 3.0)
                               under-early-rush-crisis?)))
                  (< army-supply (max 12 (+ enemy-threat-supply 6))))
             (and (eq? race 'Zerg)
                  (< frame (SC2-SECONDS->FRAMES 270.0)) ; pro-data: <4:30 early Marine/Ling flood vs Zerg
                  (or (and (>= enemy-early-marine-cnt 8)
                           (or under-attack? (> enemy-threat-supply 0) (>= enemy-early-marine-cnt 10)))
                      (and (eq? enemy-race 'Zerg) (>= enemy-zergling-cnt 8)))
                  (< army-supply (max 14 (+ enemy-threat-supply 6)))))))
  ;; Under < 4:00 (`5376f`) confirmed Ling/pool rush, prioritize Zealot #1-#2 BEFORE CyberCore/Nexus/Gate2.
  (define protoss-early-rush-zealot-first?
    (and (eq? race 'Protoss)
         (< frame 5376)
         (< (u# 'zealot) 2)
         (not early-proxy-marauder-rush-active?)
         (not eff-req-aa?)
         (not eff-req-det?)
         (or early-ling-rush-defense-active?
             (and (eq? enemy-race 'Zerg)
                  (or (and (< frame 1904)
                           (eb? 'spawning-pool))
                      (and (>= enemy-zergling-cnt 2)
                           (or under-attack? (>= enemy-threat-supply 1.0)))
                      (and early-enemy-combat-arrived?
                           (< frame 3600)
                           (or under-attack? (>= enemy-threat-supply 2.0)))
                      under-early-rush-crisis?)))))
  (define zvz-early-ling-wave2-hold?
    (and (eq? race 'Zerg)
         (eq? enemy-race 'Zerg)
         (not early-worker-rush-active?)
         (< frame 5376)
         (<= total-townhalls-incl-pending 1)
         (or zvz-early-ling-defense-due?
             early-ling-rush-defense-active?
             under-early-rush-crisis?
             under-attack?
             (> enemy-threat-supply 0)
             (>= enemy-zergling-cnt 4))
         (or (< (u# 'zergling) 10) (and (= (u# 'queen) 0) (= (tb# 'spine-crawler) 0)))))
  (define zerg-zvz-rush-suppress-t15-tech?
    (and (eq? race 'Zerg)
         (eq? enemy-race 'Zerg)
         (< frame 6048)
         (or (>= enemy-zergling-cnt 6)
             zvz-early-ling-defense-due?
             zvz-early-ling-wave2-hold?
             early-ling-rush-defense-active?)
         (not (and (>= (u# 'queen) 1) (>= (tb# 'spine-crawler) 1) (>= (u# 'zergling) 12)))))
  (define zerg-zvz-ling-flood-bn-allowed?
    (and (eq? race 'Zerg)
         (eq? enemy-race 'Zerg)
         (rb? 'spawning-pool)
         (>= (tb# 'spine-crawler) 1)
         (>= gas 50))) ; physics: Baneling Nest costs 100M/50G
  (define protoss-12pool-2gate-cap-active?
    (and (eq? race 'Protoss)
         (eq? enemy-race 'Zerg)
         (< frame 3360)
         (>= enemy-zergling-cnt 6)
         (<= (u# 'zealot) 2)
         (< minerals 275)))
  (define protoss-early-flood-idle-bank-break?
    (and (eq? race 'Protoss)
         (< frame 4704)
         early-ling-rush-defense-active?
         (>= minerals 200)
         (or (and (hash? open-facility-slots)
                  (<= (+ (hash-ref open-facility-slots 'gateway 0)
                         (hash-ref open-facility-slots 'warp-gate 0))
                      0))
             (= (ready-gw#) 0))))
  (define (early-ling-rush-suppressed-sym? nsym)
    (and early-ling-rush-defense-active?
         (or (eq? nsym race-expand-sym)
             (and (memq nsym '(extractor refinery assimilator
                               factory starport robotics-facility twilight-council
                               forge engineering-bay armory lair evolution-chamber
                               reaper barracks-techlab barracks-reactor
                               warp-gate-research))
                  (not (and terran-pure-ling-flood-reactor-mode?
                            (or (and (eq? nsym 'barracks-reactor) terran-ling-flood-rax-reactor-due?)
                                (and (eq? nsym 'factory) (= (tb# 'factory) 0)
                                     (or (>= (tb# 'bunker) 1) (>= (u# 'marine) 4))
                                     (>= gas 100)) ; physics: Factory 100G cost
                                (and (eq? nsym 'refinery) (= (tb# 'refinery) 0)
                                     (>= (tb# 'bunker) 1) (>= (u# 'marine) 4))))))
             (and terran-pure-ling-flood-reactor-mode?
                  (memq nsym '(factory-techlab barracks-techlab marauder siege-tank)))
             (and (eq? race 'Protoss)
                  (eq? nsym 'stalker)
                  (or protoss-pure-ling-swarm-rush?
                      (and (>= enemy-zergling-cnt 4) (= enemy-air-combat-cnt 0) (= (eu# 'roach) 0) (= (eu# 'ravager) 0))))
             (and (eq? race 'Protoss)
                  (eq? nsym 'cybernetics-core)
                  (not eff-req-aa?)
                  (not eff-req-det?)
                  (not (and protoss-early-flood-idle-bank-break?
                            (>= minerals 200) ; physics: CyberCore(150M) idle-bank threshold when GWs busy
                            (>= (u# 'zealot) 1)
                            (> (ready-gw#) 0)))
                  (not (and (>= (total-gw#) 2)
                            (>= (u# 'zealot) 1)
                            (>= minerals 200) ; physics: CyberCore(150M) idle-bank threshold when GWs busy
                            (hash? open-facility-slots)
                            (= (+ (hash-ref open-facility-slots 'gateway 0)
                                  (hash-ref open-facility-slots 'warp-gate 0)) 0)))
                  (or protoss-early-rush-zealot-first?
                      (and (< (u# 'zealot) 4)
                           (< minerals 300)))) ; physics: hold CyberCore under 4 Zealots unless 300M banked
             (and protoss-12pool-2gate-cap-active? (eq? nsym 'gateway) (>= (total-gw#) 2))
             (and (eq? race 'Protoss)
                  (eq? nsym 'gateway)
                  protoss-early-rush-zealot-first?
                  (> (ready-gw#) 0)
                  (or (not (hash? open-facility-slots))
                      (> (+ (hash-ref open-facility-slots 'gateway 0)
                            (hash-ref open-facility-slots 'warp-gate 0)) 0))
                  (< minerals 250))
             (and (eq? race 'Zerg)
                  (or (eq? nsym 'roach-warren)
                      (and (eq? nsym 'baneling-nest) (not zerg-zvz-ling-flood-bn-allowed?)))
                  (< (u# 'zergling) 8)
                  (< minerals 250)))))
  (define (early-ling-rush-boost-info nsym)
    (and early-ling-rush-defense-active?
         (case race
           [(Zerg)
            (cond
              [(and (eq? nsym 'spawning-pool) (= (tb# 'spawning-pool) 0))
               (cons 980.0 #t)]
              [(and (eq? nsym 'zergling) (rb? 'spawning-pool))
               (cons 960.0 #t)]
              [(and (eq? nsym 'spine-crawler)
                    (rb? 'spawning-pool)
                    (< (tb# 'spine-crawler)
                       (if (>= minerals 200) 2 1))
                    (or (>= (u# 'zergling) 4)
                        (>= minerals 150)))
               (cons 900.0 (>= minerals 100))]
              [else #f])]
           [(Terran)
            (cond
              [(and (eq? nsym 'barracks)
                    (= (tb# 'barracks) 0)
                    (> (+ (rb# 'supply-depot) (rb# 'supply-depot-lowered)) 0))
               (cons 980.0 #t)]
              [(and (eq? nsym 'marine) (rb? 'barracks))
               (cons 960.0 #t)]
              [(and (eq? nsym 'bunker)
                    (rb? 'barracks)
                    (or (not terran-walled-now?) under-attack? (>= enemy-zergling-cnt 6) (>= enemy-threat-supply 3.0))
                    (< (tb# 'bunker)
                       (if (>= minerals 250) 2 1)) ; physics: 2nd bunker surplus mineral floor
                    (or (>= (u# 'marine) 1)
                        (>= minerals 150))) ; physics: Bunker(100M) + Marine(50M)
               (cons (if (= (tb# 'bunker) 0) 940.0 900.0)
                     (or (= (tb# 'bunker) 0) (>= (u# 'marine) 2)))]
              [(and (eq? nsym 'barracks)
                    (> (+ (rb# 'supply-depot) (rb# 'supply-depot-lowered)) 0)
                    (or (and (= (tb# 'barracks) 1)
                             (>= minerals 200)) ; physics: Barracks(150M) + Marine(50M)
                        (and (= (tb# 'barracks) 2)
                             (>= minerals 350)))) ; physics: 3rd Barracks surplus bank
               (cons 925.0 #t)]
              [else #f])]
           [(Protoss)
            (cond
              [(and (eq? nsym 'gateway) (= (total-gw#) 0) (rb? 'pylon))
               (cons 980.0 #t)]
              [(and (eq? nsym 'zealot) (> (ready-gw#) 0))
               (cons (if protoss-early-rush-zealot-first? 975.0 960.0) #t)]
              [(and (eq? nsym 'adept) (not protoss-early-rush-zealot-first?) (rb? 'cybernetics-core) (>= gas 25))
               (cons 955.0 #f)]
              [(and (eq? nsym 'gateway)
                    (rb? 'pylon)
                    (or (not protoss-early-rush-zealot-first?)
                        (>= minerals 250) ; physics: Gateway(150M) + Zealot(100M)
                        (and (>= enemy-zergling-cnt 6) (< frame (SC2-SECONDS->FRAMES 135.0)) (>= minerals 150) ; physics: Gateway 150M early 12-pool
                             (or (not (hash? open-facility-slots))
                                 (<= (+ (hash-ref open-facility-slots 'gateway 0)
                                        (hash-ref open-facility-slots 'warp-gate 0)) 0)))
                        (and (hash? open-facility-slots)
                             (<= (+ (hash-ref open-facility-slots 'gateway 0)
                                    (hash-ref open-facility-slots 'warp-gate 0)) 0)))
                    (or (and (= (total-gw#) 1)
                             (or (>= minerals 250) ; physics: Gateway(150M) + Zealot(100M)
                                 (and (>= minerals 150) ; physics: Gateway 150M when GW slots busy
                                      (hash? open-facility-slots)
                                      (<= (+ (hash-ref open-facility-slots 'gateway 0)
                                             (hash-ref open-facility-slots 'warp-gate 0)) 0))))
                        (and (not protoss-12pool-2gate-cap-active?)
                             (= (total-gw#) 2)
                             (>= minerals (if protoss-early-flood-idle-bank-break? 250 275))) ; physics: GW3(150M) + Zealot(100M)
                        (and protoss-early-flood-idle-bank-break?
                             (= (total-gw#) 3)
                             (>= minerals 300)))) ; physics: GW4 idle-bank break
               (cons 925.0 #t)]
              [(and (eq? nsym 'cybernetics-core)
                    (= (tb# 'cybernetics-core) 0)
                    (or eff-req-aa?
                        eff-req-det?
                        (>= (u# 'zealot) 4)
                        (and (hash? open-facility-slots)
                             (= (+ (hash-ref open-facility-slots 'gateway 0)
                                   (hash-ref open-facility-slots 'warp-gate 0)) 0)
                             (>= minerals 200)) ; physics: CyberCore(150M) only when GWs busy & >=200M
                        (>= minerals 300)) ; physics: CyberCore(150M) + Zealot reserve
                    (or (and protoss-early-flood-idle-bank-break? (>= (u# 'zealot) 1) (> (ready-gw#) 0) (rb? 'pylon))
                        (and (or protoss-12pool-2gate-cap-active?
                                 (and (eq? enemy-race 'Zerg)
                                      (< frame (SC2-SECONDS->FRAMES 150.0))
                                      (>= enemy-zergling-cnt 6)
                                      (<= (u# 'zealot) 2)))
                             (>= (total-gw#) 2)
                             (>= (u# 'zealot) 1)
                             (>= minerals 200) ; physics: CyberCore(150M) when 2 GWs busy
                             (hash? open-facility-slots)
                             (= (+ (hash-ref open-facility-slots 'gateway 0)
                                   (hash-ref open-facility-slots 'warp-gate 0)) 0))))
               (cons (if protoss-early-flood-idle-bank-break? 910.0 600.0) #t)]
              [(and (eq? nsym 'shield-battery)
                    (rb? 'cybernetics-core)
                    (rb? 'pylon)
                    (< (tb# 'shield-battery)
                       (if (or (and protoss-12pool-2gate-cap-active? (not protoss-early-flood-idle-bank-break?))
                               (< minerals 200))
                           1
                           2))
                    (or protoss-early-flood-idle-bank-break?
                        (>= (u# 'zealot) 1)
                        (>= minerals 100)))
               (cons (if protoss-early-flood-idle-bank-break? 930.0 915.0)
                     (or protoss-early-flood-idle-bank-break?
                         (>= (u# 'zealot) 1)
                         (>= minerals 100)))]
              [(and protoss-early-flood-idle-bank-break?
                    (eq? nsym 'pylon)
                    (< (tb# 'pylon) 4)
                    (or (<= (rb# 'pylon) 1)
                        (and (>= (total-gw#) 2)
                             (>= minerals 250))))
               (cons 905.0 #t)]
              [else #f])]
           [else #f])))
  (define terran-suppress-reaper-now?
    (and (eq? race 'Terran)
         (not (and cheese-active?
                   (memq 'reaper (cheese-build-spec-army-comp eff-cheese-spec))))
         (or (>= frame 3360)
             under-attack?
             (> enemy-threat-supply 0)
             early-enemy-combat-seen?
             (>= (u# 'reaper) 1))))
  (define pvz-first-zealot-wall-due?
    (and (eq? race 'Protoss)
         (eq? enemy-race 'Zerg)
         (<= active-bases 1)
         (> (ready-gw#) 0)
         (< army-supply 2)
         (= (u# 'zealot) 0)
         (not pvt-fast-kiter-threat?)))
  (define pvz-early-ling-flood-active?
    (and (eq? race 'Protoss)
         (eq? enemy-race 'Zerg)
         (not early-worker-rush-active?)
         (< frame 4200)
         (not pvt-fast-kiter-threat?)
         (or (and (< frame 1904)
                  (eb? 'spawning-pool))
             (and (< frame 2688)
                  (eb? 'spawning-pool)
                  (> enemy-threat-supply 0))
             (>= (eu# 'zergling) 6)
             (and (>= (eu# 'zergling) 4)
                  (or (> enemy-threat-supply 0) (< frame 2688)))
             (and early-enemy-combat-arrived?
                  (< frame 3600)
                  (or under-attack? (>= enemy-threat-supply 2.0)))
             under-early-rush-crisis?)))
  (define pvz-early-ling-zealot-pump?
    (and pvz-early-ling-flood-active? (> (ready-gw#) 0) (< (u# 'zealot) 4)))
  (define pvz-ling-extra-gate-due?
    (and pvz-early-ling-zealot-pump?
         (let ([cur-gw (total-gw#)])
           (and (< cur-gw (if protoss-12pool-2gate-cap-active? 2 3))
                (>= minerals (if (< cur-gw 2) 150 240))
                (if (hash? open-facility-slots)
                    (= (+ (hash-ref open-facility-slots 'gateway 0)
                          (hash-ref open-facility-slots 'warp-gate 0))
                       0)
                    (>= (u# 'zealot) 1))))))
  (define pvz-ling-allow-cyber-now?
    (and pvz-early-ling-zealot-pump?
         (= (tb# 'cybernetics-core) 0)
         (>= (total-gw#) 2)
         (or (>= minerals 220)
             (and (>= (u# 'zealot) 1)
                  (>= minerals 150)))
         (hash? open-facility-slots)
         (= (+ (hash-ref open-facility-slots 'gateway 0)
               (hash-ref open-facility-slots 'warp-gate 0))
            0)))
  (define protoss-12pool-pause-probe-for-zealot?
    (and (eq? race 'Protoss)
         (eq? enemy-race 'Zerg)
         (< frame 3360)
         (or early-ling-rush-defense-active? pvz-early-ling-zealot-pump?)
         (>= workers 16)
         (> (ready-gw#) 0)
         (< (u# 'zealot) 4)
         (< minerals 150)))
  (define pvz-suppress-nonurgent-pylon?
    (and pvz-early-ling-zealot-pump?
         (or (>= supply-left 4)
             (> pending-supply 0))))
  (define zvz-suppress-nonurgent-overlord?
    (and zvz-early-ling-defense-due? (>= supply-left 2) (< (u# 'zergling) 8)))
  (define enemy-air-combat-cnt
    (for/sum ([u (in-list '(mutalisk corruptor brood-lord viper phoenix oracle void-ray
                            carrier tempest mothership banshee liberator
                            viking-fighter battlecruiser))])
      (eu# u)))
  (define enemy-stargate-air-cnt
    (eu#sum 'phoenix 'oracle 'void-ray 'voidray 'carrier 'tempest 'mothership))
  ;; Ground static-defense proxy with zero air threat: Terran breaks via FactoryTechLab + Siege Tank before Starport.
  (define l85-terran-ground-static-proxy?
    (and (eq? race 'Terran)
         (or (< frame (SC2-SECONDS->FRAMES 330.0))
             (and (= active-bases 1) (< (u# 'siege-tank) 2) (< frame (SC2-SECONDS->FRAMES 480.0))))
         (not early-worker-rush-active?)
         (< army-supply 26) ; governor-param: early proxy breakout supply cap
         (= enemy-air-combat-cnt 0)
         (= (eb# 'stargate) 0)
         (= (eb# 'starport) 0)
         (= (eb# 'spire) 0)
         (not enemy-cap-air?)
         (not eff-req-aa?)
         (or l85-proxy-or-1base-aggro-active?
             under-attack?
             (> enemy-threat-supply 0)
             (and (eq? enemy-race 'Protoss) (< frame (SC2-SECONDS->FRAMES 165.0)) (>= (eb# 'photon-cannon) 1)))
         (or (>= (eb# 'photon-cannon) 1)
             (and (eq? enemy-race 'Protoss) (eb? 'forge) (>= (eb# 'pylon) 1))
             (and (eq? enemy-race 'Terran) (>= (eb# 'bunker) 1))
             (and (eq? enemy-race 'Zerg) (>= (eb# 'spine-crawler) 1)))))
  (define l85-tvp-proxy-hold-cc?
    (and l85-tvp-proxy-def-active?
         (not l85-tvp-post-hold-expand-ok?)
         (<= total-townhalls-incl-pending 1)
         (if l85-terran-ground-static-proxy?
             (or (= (tb# 'bunker) 0) (< (u# 'siege-tank) 2)) ; pro-data: 2 Siege Tanks break Cannon Rush before Nat CC
             (or (= (tb# 'bunker) 0) (= (tb# 'starport) 0) (< (+ (u# 'viking-fighter) (u# 'cyclone)) 1)))))
  (define zerg-stargate-mass-air-active?
    (and (eq? race 'Zerg)
         (or (>= enemy-stargate-air-cnt 6)
             (and (>= enemy-stargate-air-cnt 4)
                  (> (* 2 enemy-stargate-air-cnt)
                     (for/sum ([u (in-list '(zealot stalker adept sentry immortal colossus archon
                                             high-templar dark-templar disruptor))])
                       (eu# u))))
             (and (eb? 'stargate) (>= enemy-stargate-air-cnt 2)))))
  (define enemy-void-ray-cnt (+ (eu# 'void-ray) (eu# 'voidray)))
  (define zerg-heavy-air-aa-freeze?
    (and (eq? race 'Zerg)
         (or (>= enemy-void-ray-cnt 3)
             zerg-stargate-mass-air-active?
             enemy-cap-air?
             (>= enemy-air-combat-cnt 6))))
  (define zerg-heavy-air-ov-capped?
    (and zerg-heavy-air-aa-freeze?
         (>= pending-supply 2)))
  (define (zerg-heavy-air-frozen-sym? nsym)
    (and zerg-heavy-air-aa-freeze?
         (< (+ (u# 'hydralisk) (u# 'corruptor)) 10)
         (or (memq nsym '(zerg-ground-armor-1 zerg-ground-armor-2 zerg-ground-armor-3
                          zerg-melee-weapons-1 zerg-melee-weapons-2 zerg-melee-weapons-3
                          burrow baneling-nest roach-warren lurker-den ultralisk-cavern
                          centrifical-hooks glial-reconstitution tunneling-claws
                          adaptive-talons seismic-spines chitinous-plating anabolic-synthesis))
             (and (eq? nsym 'evolution-chamber) (or (>= (tb# 'evolution-chamber) 1) (= (u# 'hydralisk) 0)))
             (and (eq? nsym 'hatchery)
                  (>= active-bases 3)))))
  (define zerg-heavy-air-queen-due?
    (and zerg-heavy-air-aa-freeze?
         (rb? 'spawning-pool)
         (< (u# 'queen) (min 10 (max 8 (+ active-bases 5))))
         (not supply-lockout-active?)
         (not zero-townhall-rebuild-due?)))
  (define zerg-heavy-air-spore-due?
    (and zerg-heavy-air-aa-freeze?
         (rb? 'spawning-pool)
         (< (tb# 'spore-crawler) (min 4 (max 2 active-bases)))
         (not zero-townhall-rebuild-due?)))
  (define zerg-mass-air-aa-tech-due?
    (and zerg-stargate-mass-air-active?
         has-lair-or-hive-ready?
         (= (tb# 'hydralisk-den) 0)
         (or (not enemy-cap-air?) (and (= (tb# 'spire) 0) (= (tb# 'greater-spire) 0)))
         (not (and (or enemy-cap-air? opp-cap-air-override? (eu? 'battlecruiser) (eb? 'fusion-core))
                   (>= minerals 180)
                   (>= gas 180)))))
  (define zerg-mass-air-hydra-target
    (if (>= enemy-stargate-air-cnt 6)
        (max 12 (min 28 enemy-stargate-air-cnt))
        16))
  (define zerg-mass-air-hydra-due?
    (and zerg-stargate-mass-air-active?
         (rb? 'hydralisk-den)
         (< (u# 'hydralisk) zerg-mass-air-hydra-target)))
  (define raw-supply-left (- supply-cap supply-used))
  (define supply-deficit (max 0 (- supply-used supply-cap)))
  (define zerg-midgame-supply-wave-due?
    (and (eq? race 'Zerg)
         (>= active-bases 2)
         (< supply-cap 200) ; physics: max SC2 supply cap
         (< (+ supply-cap (* 8 pending-supply)) 200) ; physics: max SC2 supply cap
         (not zero-townhall-rebuild-due?)
         (not zerg-heavy-air-ov-capped?)
         (not early-worker-rush-active?)
         (not early-ling-rush-defense-active?)
         (or (> army-supply 0) (<= raw-supply-left 2))
         (<= (+ raw-supply-left (* 8 pending-supply)) (* 3 active-bases))))
  (define zerg-tight-supply-block-preempt?
    (and (eq? race 'Zerg)
         (<= raw-supply-left 2)
         (< supply-cap 200) ; physics: max SC2 supply cap
         (not zero-townhall-rebuild-due?)
         (not zerg-heavy-air-ov-capped?)))
  (define emergency-supply-target-concurrent
    (if (and (not zero-townhall-rebuild-due?)
             (not zerg-heavy-air-ov-capped?)
             (< supply-cap 200)
             (>= supply-used supply-cap)
             (<= (+ raw-supply-left (* 8 pending-supply)) 2))
        (max 1 (min (if zerg-heavy-air-aa-freeze? 2 4) (quotient (+ supply-deficit 6 7) 8)))
        0))
  (define emergency-supply-needed-now
    (if (> emergency-supply-target-concurrent 0)
        (max 1 (- emergency-supply-target-concurrent pending-supply))
        0))
  (define emergency-supply-deficit-active? (> emergency-supply-needed-now 0))
  (define zerg-mass-air-suppress-overlord?
    (and zerg-stargate-mass-air-active?
         (not supply-lockout-active?)
         (not emergency-supply-deficit-active?)
         (>= supply-left 2)
         (or zerg-mass-air-aa-tech-due?
             (and zerg-mass-air-hydra-due? (< (+ (u# 'hydralisk) (u# 'corruptor)) 8) (>= supply-left 4)))))
  (define zerg-overlord-overbuilt-suppress?
    (and (eq? race 'Zerg)
         (not supply-lockout-active?)
         (not emergency-supply-deficit-active?)
         (not zerg-midgame-supply-wave-due?)
         (not zerg-tight-supply-block-preempt?)
         (or (>= (+ raw-supply-left (* 8 pending-supply))
                 (cond
                   [(>= active-bases 4) 22] ; physics: 4-base larva supply headroom
                   [(>= active-bases 3) 18] ; physics: 3-base larva supply headroom
                   [else 14]))
             (and (>= frame (SC2-SECONDS->FRAMES 240.0))
                  (<= army-supply 0)
                  (>= (+ raw-supply-left (* 8 pending-supply)) 6)
                  (rb? 'spawning-pool)))))
  (define protoss-pylon-overbuilt-suppress?
    (and (eq? race 'Protoss)
         (>= (tb# 'pylon) 2)
         (not supply-lockout-active?)
         (not emergency-supply-deficit-active?)
         (> raw-supply-left 6)
         (> supply-left 6)
         (>= (+ raw-supply-left (* 8 pending-supply))
             (cond
               [(>= active-bases 4) 20]
               [(>= active-bases 3) 16]
               [else 12]))))
  (define protoss-early-breach-combat-cnt
    (if (eq? race 'Protoss)
        (for/sum ([u (in-list '(zealot stalker adept sentry immortal colossus disruptor
                                high-templar dark-templar archon phoenix void-ray oracle
                                tempest carrier mothership))])
          (u# u))
        0))
  (define pvp-benign-opening-scout?
    (and (eq? race 'Protoss)
         (eq? enemy-race 'Protoss)
         (not under-attack?)
         (not under-early-rush-crisis?)
         (= (eb# 'forge) 0)
         (= (eb# 'photon-cannon) 0)
         (= (eu# 'zealot) 0)
         (<= enemy-threat-supply (max 2.0 army-supply))
         (>= army-supply enemy-threat-supply)))
  (define l85-protoss-proxy-ready-for-robo?
    (and l85-protoss-proxy-def-active?
         (not early-worker-rush-active?)
         (= (eu# 'zergling) 0)
         (rb? 'cybernetics-core)
         (>= (tb# 'shield-battery) 1)
         (>= protoss-early-breach-combat-cnt 2)
         (>= gas 50)
         (not (and (eq? enemy-race 'Terran)
                   (<= (eb# 'command-center) 1)
                   (not eff-req-det?)
                   (= (eu# 'banshee) 0)
                   (= (+ (eu# 'widow-mine) (eu# 'widow-mine-burrowed)) 0)
                   (= (eb# 'starport-techlab) 0)
                   (or (< (total-gw#) 2) (< army-supply 6)))))) ; physics: >=2 Gateways and >=6 army supply before 150M/100G Robo vs non-cloak Terran proxy
  (define protoss-early-breach-zealot-due?
    (and (eq? race 'Protoss)
         (not protoss-post-worker-rush-release-cyber?)
         (not pvp-benign-opening-scout?)
         (not l85-protoss-proxy-ready-for-robo?)
         (or early-worker-rush-active? under-attack? (>= enemy-threat-supply 2.0))
         (> (ready-gw#) 0)
         (< protoss-early-breach-combat-cnt 4)
         (< frame 6720)
         (not early-proxy-marauder-rush-active?)
         (not eff-req-aa?)
         (not eff-req-det?)
         ;; Do not force Zealot@940 ahead of Stalker when CyberCore + >=50G are ready against ranged/air threats!
         (not (and (rb? 'cybernetics-core)
                   (>= gas 50)
                   (or (>= (eu# 'reaper) 2)
                       (>= enemy-roach-ravager-cnt 3)
                       (and (>= enemy-roach-ravager-cnt 1) (>= (u# 'zealot) 2)))))))
  (define protoss-early-breach-no-tech?
    (and (eq? race 'Protoss)
         (not protoss-post-worker-rush-release-cyber?)
         (not pvp-benign-opening-scout?)
         (< protoss-early-breach-combat-cnt 4)
         (not early-proxy-marauder-rush-active?)
         (or (and early-worker-rush-active? (< (u# 'zealot) 2))
             early-ling-rush-defense-active?
             (and (< frame 5376)
                  (or under-attack? (>= enemy-threat-supply 2.0))
                  (not eff-req-aa?)
                  (not eff-req-det?)))))
  (define (protoss-early-breach-suppressed-sym? nsym)
    (and (or protoss-early-breach-zealot-due? protoss-early-breach-no-tech?)
         (not (and (eq? nsym 'robotics-facility) (or l85-protoss-proxy-ready-for-robo? l85-protoss-proxy-robo-due?)))
         (not (and (eq? nsym 'cybernetics-core)
                   (or pvz-ling-allow-cyber-now? (and protoss-early-flood-idle-bank-break? (>= (u# 'zealot) 1)))))
         (or (eq? nsym 'nexus)
             (memq nsym '(cybernetics-core stargate twilight-council robotics-facility
                          robotics-bay forge templar-archive dark-shrine fleet-beacon
                          assimilator warp-gate-research))
             (and (eq? nsym 'immortal) (= (rb# 'robotics-facility) 0)))))
  (define protoss-cyber-core-exists? (> (max (tb# 'cybernetics-core) (rb# 'cybernetics-core)) 0))
  (define protoss-root-cyber-due?
    (and (eq? race 'Protoss)
         (> (ready-gw#) 0)
         (rb? 'pylon)
         (not protoss-cyber-core-exists?)
         (or (not pvz-early-ling-zealot-pump?)
             pvz-ling-allow-cyber-now?)
         (or pvz-ling-allow-cyber-now?
             (and (not protoss-early-breach-zealot-due?)
                  (not protoss-early-breach-no-tech?)))
         (not (and early-worker-rush-active? (< (u# 'zealot) 2)))
         (or protoss-post-worker-rush-release-cyber? (not (and under-early-rush-crisis? (< (u# 'zealot) 1))))))
  (define protoss-pvt-peaceful-no-pre-cyber-zealot?
    (and (eq? race 'Protoss)
         (eq? enemy-race 'Terran)
         (not protoss-cyber-core-exists?)
         (not under-attack?)
         (not under-early-rush-crisis?)
         (not early-worker-rush-active?)
         (not early-rush-override-active?)
         (<= enemy-threat-supply 0)
         (< minerals 275)))
  (define protoss-cyber-before-pylon2?
    (and protoss-root-cyber-due?
         (= (tb# 'pylon) 1)
         (>= supply-left 4)
         (not supply-lockout-active?)
         (>= minerals 100)))

  (define max-crisis-pending-supply
    (cond
      [emergency-supply-deficit-active? (max 4 emergency-supply-target-concurrent)]
      [(< raw-supply-left 0) 3]
      [(and (hash? open-facility-slots) (or (>= supply-cap 66) (>= prod-fac-count 5))) 3]
      [else 2]))
  (define wd-supply-urgent?
    (wd-preemptive-supply-urgent?
     supply-used supply-cap pending-supply
     (cond
       [(eq? race 'Zerg) active-bases]
       [(and (eq? race 'Protoss) (= supply-cap 23))
        (ready-gw#)]
       [else prod-fac-count])
     race))
  (define supply-preempt-now?
    (and (not zero-townhall-rebuild-due?)
         (or ;; L31-P0-2 (`#14/#18/#19/H2H#02`): Deficit-aware emergency supply replacement whenever
             ;; supply-used >= supply-cap AND (+ (- supply-cap supply-used) (* 8 pending-supply)) <= 2!
             emergency-supply-deficit-active?
             (and (< supply-cap 200)
                  (or (and (< raw-supply-left 0) (< pending-supply 3))
                      (and (<= raw-supply-left 0) (>= supply-cap 20) (< pending-supply 2))))
             (and early-rush-override-active?
                  (not early-ling-rush-defense-active?)
                  (not early-worker-rush-active?)
                  (< supply-cap 200)
                  (<= pending-supply 0)
                  (<= supply-left 3))
             (and early-worker-rush-active?
                  (< supply-cap 200)
                  (<= pending-supply 0)
                  (<= supply-left 1))
             (and early-ling-rush-defense-active?
                  (< supply-cap 200)
                  (<= pending-supply 0)
                  (<= supply-left 2))
             (and (not zvz-suppress-nonurgent-overlord?)
                  (not zerg-mass-air-suppress-overlord?)
                  (not zerg-overlord-overbuilt-suppress?)
                  (not protoss-pylon-overbuilt-suppress?)
                  (not pvz-suppress-nonurgent-pylon?)
                  (not early-ling-rush-defense-active?)
                  (not early-worker-rush-active?)
                  (not protoss-cyber-before-pylon2?)
                  (or (supply-preemption-needed? supply-used supply-cap pending-supply #:race race)
                      wd-supply-urgent?)))))
  (define supply-crisis?
    (and (not zero-townhall-rebuild-due?)
         (or supply-lockout-active?
             supply-preempt-now?
             (and zerg-midgame-supply-wave-due?
                  (not zerg-mass-air-suppress-overlord?))
             (and (not zvz-suppress-nonurgent-overlord?)
                  (not zerg-mass-air-suppress-overlord?)
                  (not zerg-overlord-overbuilt-suppress?)
                  (not protoss-pylon-overbuilt-suppress?)
                  (not pvz-suppress-nonurgent-pylon?)
                  (not early-worker-rush-active?)
                  (not protoss-cyber-before-pylon2?)
                  (< supply-cap 200) ; physics: max SC2 supply cap
                  (< (+ supply-cap (* 8 pending-supply)) 200) ; physics: max SC2 supply cap
                  (< pending-supply max-crisis-pending-supply)
                  (or (and (= pending-supply 0) (<= supply-left supply-buffer))
                      (<= (+ supply-left (* 8 pending-supply)) (max 0 (quotient supply-buffer 2)))
                      (and (eq? race 'Protoss)
                           (>= supply-cap 80) ; pro-data: midgame 5-facility Protoss supply buffer
                           (>= prod-fac-count 5)
                           (<= raw-supply-left 6)
                           (<= pending-supply 1))
                      (and (>= active-bases 3)
                           (>= minerals 400) ; physics: 3-base surplus mineral buffer
                           (<= (+ supply-left (* 8 pending-supply)) (max 8 supply-buffer))))))))

  (define race-expand-sym
    (case race [(Zerg) 'hatchery] [(Terran) 'command-center] [else 'nexus]))
  (define active-1base-t3-rush-pending?
    (and (= active-bases 1)
         (<= total-townhalls-incl-pending 1)
         (not under-early-rush-crisis?)
         (not crisis-defer?)
         (not (and under-attack? (< army-supply (+ enemy-threat-supply 4))))
         (not (has-started-t3-tech-struct? race total-bldg-counts))
         (ormap (lambda (s)
                  (define nd (lookup-sc2-tech-node s))
                  (and nd
                       (eq? (sc2-tech-node-race nd) race)
                       (t3-explicit-rush-intent-matches?
                        s steps-so-far post-bo-goals raw-mirror-signals
                        effective-phase-supply workers active-bases)))
                T3-CANONICAL-STRUCT-SYMS)))
  (define step-post-t3-tech-expand-due?
    (and (not early-enemy-combat-arrived?)
         (not terran-early-rush-hold?)
         (not pvz-early-ling-flood-active?)
         (post-t3-tech-expand-due?
          race active-bases total-townhalls-incl-pending workers
          army-supply enemy-threat-supply total-bldg-counts
          #:under-attack? under-attack?
          #:under-early-rush-crisis? under-early-rush-crisis?
          #:early-rush-override? early-rush-override-active?
          #:crisis-defer? crisis-defer?
          #:supply-preempt-now? supply-preempt-now?
          #:natural-blocked? ws-natural-blocked?)))
  ;; Commit peaceful PvP natural Nexus with escrow hysteresis; suppress only on concrete combat aggression.
  (define pvp-nat-escrow-committed?
    (and (eq? race 'Protoss)
         (eq? enemy-race 'Protoss)
         (= active-bases 1)
         (<= total-townhalls-incl-pending 1)
         (>= (tb# 'pylon) 1)
         (>= (tb# 'gateway) 1)
         (>= (tb# 'cybernetics-core) 1)
         (>= minerals 150) ; physics: >=37.5% of 400M Nexus committed to escrow
         (eq? prev-escrow-active-id 'nexus)
         (not pvp-forward-proxy-detected?)
         (or (>= frame (SC2-SECONDS->FRAMES 135.0)) ; pro-data: 2:15 early Stargate proxy guard
             (= (eb# 'stargate) 0))
         (= (eb# 'dark-shrine) 0) ; physics: zero Dark Shrine cloak threat
         (or (= enemy-air-combat-cnt 0) (and (not under-attack?) (>= (u# 'stalker) (* 2 enemy-air-combat-cnt)))) ; physics: >=2 Stalkers per flyer cover light air
         (not early-worker-rush-active?)
         (not early-ling-rush-defense-active?)
         (not early-proxy-marauder-rush-active?)
         (not eff-req-det?)
         (not requires-detection?)
         (not enemy-cap-air?)
         (< enemy-threat-supply 4.0)
         (< enemy-combat-cnt-early 3)))
  (define pvp-early-nat-nexus-due?
    (or pvp-nat-escrow-committed?
        (and (eq? race 'Protoss)
             (eq? enemy-race 'Protoss)
             (not pvp-forward-proxy-detected?)
             (or (not l85-protoss-proxy-hold-nexus?)
                 pvp-speculative-rush-ignored?)
             (= active-bases 1)
             (<= total-townhalls-incl-pending 1)
             (or (>= frame (SC2-SECONDS->FRAMES 95.0))
                 (and (>= frame (SC2-SECONDS->FRAMES 85.0)) (>= workers 19))) ; pro-data: 19-probe PvP natural window
             (>= (tb# 'pylon) 1)
             (>= (tb# 'gateway) 1)
             (>= (tb# 'cybernetics-core) 1)
             (>= (tb# 'assimilator) 1)
             (or (>= workers 18) (>= frame (SC2-SECONDS->FRAMES 120.0))) ; pro-data: 18-probe PvP natural floor
             (not under-attack?)
             (not under-early-rush-crisis?)
             (or (not early-enemy-combat-arrived?)
                 (and (not under-attack?)
                      (or (and (<= enemy-threat-supply 0) (<= (eu# 'zealot) 1))
                          (and (= (eb# 'photon-cannon) 0)
                               (= (eb# 'forge) 0)
                               (<= (eu# 'zealot) 0)
                               (<= enemy-threat-supply (max 2.0 army-supply))
                               (>= army-supply enemy-threat-supply)))))
             (or (not eff-req-aa?)
                 (and (= enemy-air-combat-cnt 0) (not pvp-concrete-aggro?)) ; physics: zero enemy air units
                 (and (not under-attack?) (>= (u# 'stalker) (* 2 enemy-air-combat-cnt)))) ; physics: >=2 Stalkers per flyer cover PvP Phoenix/Oracle
             (not eff-req-det?)
             (not requires-detection?)
             (not enemy-cap-air?)
             ;; Passive home Stargate/Forge/Cannons with 0 threat & 0 enemy air combat never block
             ;; Natural Nexus past 2:15; an ultra-early (< 2:15) enemy Stargate still pauses greedy Nat!
             (or (>= frame (SC2-SECONDS->FRAMES 135.0)) ; pro-data: 2:15 early Stargate proxy window
                 (= (eb# 'stargate) 0)) ; physics: zero enemy Stargate
             (= (eb# 'dark-shrine) 0) ; physics: zero enemy Dark Shrine
             (or (= enemy-air-combat-cnt 0) (and (not under-attack?) (>= (u# 'stalker) (* 2 enemy-air-combat-cnt)))) ; physics: >=2 Stalkers per flyer cover PvP air
             (<= enemy-threat-supply
                 (if (or (= (eb# 'forge) 0) (>= frame (SC2-SECONDS->FRAMES 135.0)))
                     (max 2.0 army-supply)
                     0)))))
  ;; While still on 1 base in unpressured PvP (1904f..6720f), defer Gateway #3+, PhotonCannon #2+,
  ;; TwilightCouncil, non-detection Forge, and peaceful RoboticsFacility/Stargate strictly behind Natural Nexus #2!
  (define pvp-nat-defer-gate3-cannon2?
    (and (eq? race 'Protoss)
         (eq? enemy-race 'Protoss)
         (= active-bases 1)
         (<= total-townhalls-incl-pending 1)
         (>= frame 1904)
         (< frame 6720)
         (>= (tb# 'cybernetics-core) 1)
         (not under-attack?)
         (not pvp-forward-proxy-detected?)
         (not under-early-rush-crisis?)
         (or (= (eb# 'photon-cannon) 0) (<= enemy-threat-supply 0))
         (= (eu# 'dark-templar) 0)
         (<= enemy-threat-supply
             (if (or (= (eb# 'forge) 0)
                     (>= frame 3024))
                 (max 2.0 army-supply)
                 0))))
  (define terran-early-reaper2-defer-oc-cc?
    (and (eq? race 'Terran)
         (< frame 6720)
         (= (tb# 'bunker) 0)
         (= (u# 'hellion) 0)
         (or (and (>= (eu# 'reaper) 2) (< (u# 'marine) 6))
             (and (eq? enemy-race 'Terran)
                  (< frame 5376)
                  (>= (eu# 'reaper) 1)
                  (or under-attack?
                      (> enemy-threat-supply 0)
                      early-enemy-combat-arrived?)
                  (< (u# 'marine) 4)))))
  (define (terran-early-reaper2-deferred-sym? nsym)
    (and terran-early-reaper2-defer-oc-cc?
         (or (eq? nsym 'orbital-command)
             (and (eq? nsym 'command-center)
                  (>= total-townhalls-incl-pending 1)))))
  (define zvz-hatchery-nonblocking-now?
    (and (eq? race 'Zerg)
         (eq? enemy-race 'Zerg)
         (> total-townhalls-incl-pending 0)
         (not zero-townhall-rebuild-due?)
         (or (<= supply-left 2)
             (and (> enemy-threat-supply 0)
                  (< army-supply (+ enemy-threat-supply 4))))))
  (define raw-terran-anti-mass-reaper-deficit?
    (and (eq? race 'Terran) (< frame 9000) ; pro-data: <9000f mass-Reaper window
         (let ([erc (eu# 'reaper)])
           (and (>= erc 4) ; pro-data: >=4 enemy Reapers
                (terran-anti-mass-reaper-deficit?
                 race #:frame frame #:enemy-reapers erc
                 #:hellions (u# 'hellion) #:marauders (u# 'marauder) #:siege-tanks (u# 'siege-tank))))))
  (define natural-exp-window?
    (and (<= total-townhalls-incl-pending 1)
         (not terran-1base-cc-lock-broken?)
         (not terran-early-reaper2-defer-oc-cc?)
         (not (and raw-terran-anti-mass-reaper-deficit? (or under-attack? (< army-supply 8)) (< minerals 600))) ; physics: hold 1-base CC2 <600M only under Reaper attack or <8 army supply
         (not active-1base-t3-rush-pending?)
         (or pvp-nat-escrow-committed? (not early-rush-override-active?))
         (not early-ling-rush-defense-active?)
         (not early-cheese-flood-active?)
         (not protoss-pvz-12pool-block-nexus2?)
         (or (not l85-protoss-proxy-hold-nexus?)
             pvp-speculative-rush-ignored?
             pvp-nat-escrow-committed?)
         (not l85-tvp-proxy-hold-cc?)
         (not early-proxy-marauder-rush-active?)
         (not terran-early-rush-hold?)
         (not pvz-early-ling-flood-active?)
         (not zvz-safe-pool-first-due?)
         (or pvp-early-nat-nexus-due?
             (natural-expansion-window-active?
              race frame workers (max eff-th-total-cnt total-townhalls-incl-pending)
              ready-bldg-counts total-bldg-counts
              under-attack? enemy-threat-supply
              (or under-early-rush-crisis?
                  (and early-enemy-combat-arrived?
                       (not (and (eq? race 'Protoss)
                                 (eq? enemy-race 'Protoss)
                                 (not under-attack?)
                                 (<= enemy-threat-supply 0)
                                 (<= (eu# 'zealot) 1)
                                 (= (eb# 'photon-cannon) 0))))
                  (and (> enemy-threat-supply 0)
                       (< army-supply (+ enemy-threat-supply 2))))
              #:enemy-race enemy-race))))
  (define early-nat-exp-window?
    (and natural-exp-window?
         (< frame (SC2-SECONDS->FRAMES 241.07))
         (or (< supply-used 36) ; pro-data: early opening natural expansion window
             (and (eq? race 'Protoss) (< supply-used 46) (>= minerals 250)) ; physics: >60% of 400M Nexus banked
             (and pvp-early-nat-nexus-due? (< supply-used 46))))) ; pro-data: 1-base PvP natural supply window
  (define mid-nat-exp-window?
    (and natural-exp-window?
         (< frame (SC2-SECONDS->FRAMES 321.43))
         (or (not under-attack?) pvp-nat-escrow-committed?)))
  (define terran-tvt-1base-tank-core-due?
    (and (eq? race 'Terran)
         (eq? enemy-race 'Terran)
         (rb? 'factory)
         (or (and (= (tb# 'factory-techlab) 0)
                  (not (facility-addon-slot-occupied? 'factory-techlab ready-bldg-counts total-bldg-counts #:min-ready-floor 1)))
             (and (rb? 'factory-techlab)
                  (< (u# 'siege-tank) 2)
                  (slot-open? 'factory)
                  (>= gas 100)))))
  (define terran-1base-past-315-nat-cc-due?
    (and (eq? race 'Terran)
         (= active-bases 1)
         (<= total-townhalls-incl-pending 1)
         (>= frame 4368)
         (>= workers 20)
         (not terran-1base-cc-lock-broken?)
         (not terran-early-reaper2-defer-oc-cc?)
         (not (and raw-terran-anti-mass-reaper-deficit? (or under-attack? (< army-supply 8)) (< minerals 600))) ; physics: hold 1-base CC2 <600M only under Reaper attack or <8 army supply
         (not terran-tvt-1base-tank-core-due?)
         (not (and l85-terran-ground-static-proxy? (< (u# 'siege-tank) 2)))
         (not under-attack?)
         (not under-early-rush-crisis?)
         (not early-ling-rush-defense-active?)
         (not early-cheese-flood-active?)
         (not early-proxy-marauder-rush-active?)
         (not terran-early-rush-hold?)
         (not active-1base-t3-rush-pending?)
         (<= enemy-threat-supply (if (< army-supply 8) 2.0 (* 1.15 army-supply)))))
  (define late-1base-commit-expand-due?
    (and (= active-bases 1)
         (<= total-townhalls-incl-pending 1)
         (>= frame 6048)
         (>= workers 18) ; pro-data: prevent 400M CC escrow starving <18w crippled recovery
         (not (and l85-terran-ground-static-proxy? (< (u# 'siege-tank) 2)))
         (not zero-townhall-rebuild-due?)
         (not zvz-hatchery-nonblocking-now?)
         (not terran-1base-cc-lock-broken?)
         (not terran-early-reaper2-defer-oc-cc?)
         (not (and raw-terran-anti-mass-reaper-deficit? (or under-attack? (< army-supply 8)) (< minerals 600))) ; physics: hold 1-base CC2 <600M only under Reaper attack or <8 army supply
         (not (and ws-natural-blocked? (not (eq? race 'Zerg)) (< minerals 350)))
         (not terran-tvt-1base-tank-core-due?)
         (not under-attack?)
         (not under-early-rush-crisis?)
         (not early-ling-rush-defense-active?)
         (not early-cheese-flood-active?)
         (not early-proxy-marauder-rush-active?)
         (not terran-early-rush-hold?)
         (not active-1base-t3-rush-pending?)
         (not supply-preempt-now?)
         (<= enemy-threat-supply (max 2.0 army-supply))))
  (define late-1base-commit-pause-units?
    (and late-1base-commit-expand-due?
         (>= workers 20)
         (>= army-supply 16)
         (< minerals 400)))
  (define midgame-1base-natural-due?
    (and (>= workers 18) ; pro-data: require >=18 workers before 910.0 1-base CC/Nexus escrow
         (not (and raw-terran-anti-mass-reaper-deficit? (or under-attack? (< army-supply 8)) (< minerals 600))) ; physics: hold 1-base CC2 <600M only under Reaper attack or <8 army supply
         (not (and l85-terran-ground-static-proxy? (< (u# 'siege-tank) 2)))
         (or late-1base-commit-expand-due?
             (and pvp-early-nat-nexus-due?
                  (not (and l85-protoss-proxy-def-active? (rb? 'robotics-facility) (< (u# 'immortal) 1) (< army-supply 14))) ; physics: finish Immortal #1 if Robo ready & <14 army
                  (one-base-oversaturated-hold-release?
                   #:active-bases active-bases #:total-bases total-townhalls-incl-pending
                   #:workers workers #:army-supply army-supply
                   #:enemy-threat-supply enemy-threat-supply #:under-attack? under-attack?)
                  (not supply-preempt-now?))
             (and (or l85-tvp-post-hold-expand-ok? l85-protoss-post-hold-expand-ok?)
                  (= active-bases 1)
                  (<= total-townhalls-incl-pending 1)
                  (>= minerals 175) ; physics: 400M expansion near-ready mineral escrow threshold
                  (not terran-1base-cc-lock-broken?)
                  (not terran-sustained-1base-ling-flood?)
                  (not (and ws-natural-blocked? (< minerals 350))) ; physics: 400M CC/Nexus near-ready when natural blocked
                  (not supply-preempt-now?))
             (and (memq race '(Protoss Terran))
                  (= active-bases 1)
                  (<= total-townhalls-incl-pending 1)
                  (or (and (>= frame (SC2-SECONDS->FRAMES 200.0))
                           (>= minerals 175) ; physics: 400M expansion near-ready mineral escrow threshold
                           (>= army-supply (if (eq? race 'Protoss) 8 10)))
                      (and (eq? race 'Protoss)
                           (>= frame (SC2-SECONDS->FRAMES 180.0))
                           (>= minerals 250) ; physics: 400M Nexus >60% mineral bank ready
                           (>= army-supply 8)))
                  (not terran-1base-cc-lock-broken?)
                  (not terran-sustained-1base-ling-flood?)
                  (not (and ws-natural-blocked? (< minerals 350))) ; physics: 400M CC/Nexus near-ready when natural blocked
                  (not terran-tvt-1base-tank-core-due?)
                  (or (not under-attack?)
                      (and (eq? race 'Protoss)
                           (>= minerals 275) ; physics: 400M Nexus ~70% bank under light harass
                           (<= enemy-threat-supply (* 0.75 (max 4 army-supply)))))
                  (not under-early-rush-crisis?)
                  (not early-ling-rush-defense-active?)
                  (not early-proxy-marauder-rush-active?)
                  (not terran-early-rush-hold?)
                  (not active-1base-t3-rush-pending?)
                  (<= enemy-threat-supply (* 1.25 (max 10 army-supply)))))))
  (define has-protoss-mid-tech? (or (tb? 'robotics-facility) (tb? 'twilight-council) (tb? 'stargate)))
  (define enemy-armored-air-cnt
    (for/sum ([u (in-list '(void-ray voidray carrier tempest battlecruiser corruptor brood-lord mothership))])
      (eu# u)))
  (define protoss-gateway-hard-cap (min 12 (+ (* 3 (max 1 active-bases)) 2)))
  (define enemy-ground-combat-cnt
    (+ enemy-surplus-queens ; pro-data: >3 enemy Queens exceed macro Hatchery injectors
       (for/sum ([u (in-list '(zealot stalker adept immortal colossus archon high-templar dark-templar sentry
                               marine marauder siege-tank siege-tank-sieged hellion hellbat cyclone thor ghost
                               zergling baneling roach ravager hydralisk lurker lurker-burrowed ultralisk))])
         (eu# u))))
  (define enemy-reaper-cnt (eu# 'reaper))
  (define enemy-tvt-ground-attack-air-cnt (eu#sum 'banshee 'liberator 'liberator-ag 'battlecruiser))
  (define enemy-air-dominant?
    (or enemy-cap-air?
        (and (>= enemy-air-combat-cnt 4)
             (>= (* 2 enemy-air-combat-cnt) enemy-ground-combat-cnt))))
  (define enemy-bc-present? (or (eu? 'battlecruiser) (eb? 'fusion-core)))
  (define raw-enemy-heavy-cap-air?
    (or enemy-cap-air?
        opp-cap-air-override?
        enemy-bc-present?
        (eu? 'carrier)
        (eu? 'tempest)
        (eu? 'mothership)
        (eb? 'fleet-beacon)))
  (define enemy-heavy-cap-air?
    (enemy-cap-air-latch-update! race enemy-race frame raw-enemy-heavy-cap-air?))
  (define enemy-air-dominated-now?
    (if (and (eq? race 'Terran) (eq? enemy-race 'Terran))
        (or enemy-heavy-cap-air?
            (and (>= enemy-tvt-ground-attack-air-cnt 4)
                 (>= enemy-tvt-ground-attack-air-cnt enemy-ground-combat-cnt)))
        (and (>= enemy-air-combat-cnt 4)
             (>= enemy-air-combat-cnt enemy-ground-combat-cnt))))
  (define enemy-siege-tank-cnt (+ (eu# 'siege-tank) (eu# 'siege-tank-sieged)))
  (define enemy-swarm-host-cnt
    (+ (eu# 'swarm-host) (eu# 'swarm-host-mp) (eu# 'swarm-host-burrowed-mp)))
  (define enemy-swarm-host-active?
    (and (>= enemy-swarm-host-cnt 3) ; physics: >=3 Swarm Hosts sustain free Locust attrition waves
         (not early-worker-rush-active?)
         (not under-early-rush-crisis?)
         (not zero-townhall-rebuild-due?)
         (not supply-preempt-now?)))
  (define zerg-anti-tank-comp-due?
    (and (eq? race 'Zerg)
         (>= enemy-siege-tank-cnt 2) ; pro-data: >=2 enemy Siege Tanks unlock Ravager/anti-tank comp
         (not enemy-air-dominant?)
         (not opp-cap-air-override?)
         (not enemy-heavy-cap-air?)))
  (define enemy-banshee-cnt (eu# 'banshee))
  (define enemy-explicit-cloaked-threat?
    (or (>= enemy-banshee-cnt 1)
        (eu? 'dark-templar)
        (eb? 'dark-shrine)
        (eu? 'lurker)
        (eb? 'lurker-den)
        (eu? 'ghost)
        (and (hash? enemy-u-counts)
             (ormap (lambda (s) (> (hash-ref enemy-u-counts s 0) 0))
                    '(lurker-burrowed widow-mine-burrowed roach-burrowed baneling-burrowed
                      zergling-burrowed infestor-burrowed swarm-host-burrowed ultralisk-burrowed
                      drone-burrowed queen-burrowed hydralisk-burrowed ravager-burrowed)))))
  (define passive-only-cloak-here?
    (enemy-passive-only-cloak? enemy-u-counts enemy-b-counts))
  (define enemy-starport-cnt (eb# 'starport))
  (define enemy-starport-tl-cnt (eb# 'starport-techlab))
  (define enemy-widow-mine-cnt-now (+ (eu# 'widow-mine) (eu# 'widow-mine-burrowed)))
  (define terran-noncloak-sptl-only?
    (and (not enemy-explicit-cloaked-threat?)
         (enemy-noncloak-terran-sptl-only? enemy-race frame enemy-u-counts enemy-b-counts)))
  (define enemy-cloaked-threat-active?
    (or enemy-explicit-cloaked-threat?
        (and eff-req-det?
             (not passive-only-cloak-here?)
             (not terran-noncloak-sptl-only?))))
  (define enemy-real-air-harass-cnt
    (for/sum ([u (in-list '(banshee oracle mutalisk liberator liberator-ag))])
      (eu# u)))
  (define terran-enemy-banshee-starport-tl?
    (and (eq? race 'Terran)
         (or (>= enemy-banshee-cnt 1)
             (and (>= enemy-starport-tl-cnt 1) (<= frame 8064))
             (>= enemy-starport-tl-cnt 2))))
  (define terran-anti-mass-reaper-active?
    (and raw-terran-anti-mass-reaper-deficit?
         (not enemy-cloaked-threat-active?)
         (not terran-enemy-banshee-starport-tl?)
         (not enemy-air-dominated-now?)))
  (define terran-anti-mass-reaper-need
    (if terran-anti-mass-reaper-active?
        (max 3 (inexact->exact (ceiling (* 0.65 (exact->inexact enemy-reaper-cnt))))) ; physics: ceil(0.65 * enemy_reapers) counter target
        0))
  (define zerg-anti-tank-ravager-tgt
    (if (eq? race 'Zerg) (zerg-anti-tank-ravager-target enemy-siege-tank-cnt) 0))
  (define zerg-anti-tank-ravager-morph-due?
    (and (eq? race 'Zerg)
         (>= enemy-siege-tank-cnt 2) ; pro-data: >=2 enemy Siege Tanks trigger Corrosive Bile Ravager morph
         (rb? 'roach-warren)
         (>= (u# 'roach) 2) ; pro-data: >=2 Roaches morph source floor
         (< (u# 'ravager) zerg-anti-tank-ravager-tgt)
         (>= gas 75) ; physics: 75G Ravager morph cost
         (not (and (>= active-bases 2) ; pro-data: >=2-base Lair non-starvation guard
                   (rb? 'spawning-pool)
                   (= (tb# 'lair) 0)
                   (= (tb# 'hive) 0)
                   (< gas 175))) ; physics: 100G Lair + 75G Ravager floor
         (not (and (or enemy-cap-air? opp-cap-air-override? enemy-heavy-cap-air?)
                   (not (spire-total?))
                   (or (< minerals 225) (< gas 275)))) ; physics: 200M/200G Spire + 25M/75G Ravager floor
         (not supply-preempt-now?)))
  (define zerg-zvt-banshee-aa-rush?
    (and (eq? race 'Zerg)
         (or (>= enemy-banshee-cnt 1)
             (>= enemy-starport-tl-cnt 2)
             (and (= enemy-starport-tl-cnt 1)
                  (<= frame 8064)
                  (not (or (eu? 'raven) (>= enemy-ground-combat-cnt 12)))))))
  (define enemy-muta-cnt-now (eu# 'mutalisk))
  (define enemy-spire-seen-now? (or (eb? 'spire) (eb? 'greater-spire)))
  (define zerg-anti-muta-escalation?
    (and (eq? race 'Zerg)
         (or (>= enemy-muta-cnt-now 2)
             (and enemy-spire-seen-now? (>= frame 5376)))))
  (define zerg-anti-muta-spore-due?
    (and zerg-anti-muta-escalation?
         (rb? 'spawning-pool)
         (< (tb# 'spore-crawler) (min 4 (max 1 active-bases)))))
  (define zerg-anti-muta-lair-due?
    (and zerg-anti-muta-escalation? (= (tb# 'lair) 0) (= (tb# 'hive) 0) (rb? 'spawning-pool)))
  (define zerg-mass-banshee-escalation?
    (and (eq? race 'Zerg)
         (or (>= enemy-banshee-cnt 3)
             (and (>= enemy-banshee-cnt 2)
                  (or (>= enemy-starport-cnt 2)
                      (>= enemy-starport-tl-cnt 2))))))
  (define enemy-liberator-cnt (eu# 'liberator))
  (define zerg-anti-lib-banshee-cnt (+ enemy-liberator-cnt enemy-banshee-cnt))
  (define zerg-anti-lib-banshee-escalation?
    (and (eq? race 'Zerg) (>= zerg-anti-lib-banshee-cnt 2)))
  (define zerg-anti-lib-banshee-lair-due?
    (and zerg-anti-lib-banshee-escalation? (= (tb# 'lair) 0) (= (tb# 'hive) 0) (rb? 'spawning-pool) (rb? 'hatchery)))
  (define zerg-anti-lib-banshee-spire-due?
    (and zerg-anti-lib-banshee-escalation? has-lair-or-hive-ready?
         (= (tb# 'spire) 0) (= (tb# 'greater-spire) 0)
         (or (>= enemy-liberator-cnt 2)
             (and (>= minerals 200) (>= gas 200) ; physics: Spire 200M/200G immediately affordable
                  (or (= (tb# 'hydralisk-den) 0) (< (u# 'hydralisk) (* 3 zerg-anti-lib-banshee-cnt))))
             (and (tb? 'hydralisk-den)
                  (or (>= enemy-banshee-cnt 3)
                      (and (>= (u# 'hydralisk) 4) (< (u# 'hydralisk) (* 3 zerg-anti-lib-banshee-cnt))))))))
  (define zerg-anti-lib-banshee-hydra-due?
    (and zerg-anti-lib-banshee-escalation? (rb? 'hydralisk-den)
         (< (u# 'hydralisk) (min 16 (max 8 (* 2 zerg-anti-lib-banshee-cnt)))) (not supply-preempt-now?)))
  (define zerg-mass-banshee-aa-target
    (if zerg-mass-banshee-escalation?
        (min 24 (max 12 (* 2 enemy-banshee-cnt)))
        0))
  (define zerg-mass-banshee-throttle-drone?
    (and zerg-mass-banshee-escalation?
         (>= workers 40)
         (< (u#sum 'hydralisk 'corruptor 'queen) 12)))
  (define zerg-banshee-spore-floor-needed?
    (or (and zerg-zvt-banshee-aa-rush?
             (rb? 'spawning-pool)
             (< (tb# 'spore-crawler) (min (if zerg-mass-banshee-escalation? 5 3) (max 1 active-bases))))
        zerg-anti-muta-spore-due?))
  (define zerg-ready-t2-aa-affordable-now?
    (and (>= (u# 'queen) 4)
         (or (and (rb? 'hydralisk-den)
                  (>= minerals 100)
                  (>= gas 50))
             (and (> (+ (rb# 'spire) (rb# 'greater-spire)) 0)
                  (>= minerals 150)
                  (>= gas 100)))))
  (define zerg-banshee-queen5-floor-needed?
    (and (or zerg-zvt-banshee-aa-rush?
             zerg-anti-muta-escalation?
             (and (eq? race 'Zerg) enemy-cap-air?))
         (rb? 'spawning-pool)
         (not zerg-ready-t2-aa-affordable-now?)
         (< (u# 'queen)
            (if (and (or zerg-mass-banshee-escalation?
                         zerg-anti-muta-escalation?
                         (and (eq? race 'Zerg) enemy-cap-air?))
                     (or (not has-lair-or-hive-ready?) (tb? 'hydralisk-den) (tb? 'spire)))
                6
                5))))
  (define zerg-has-lair-aa-struct-started? (> (tb#sum 'hydralisk-den 'spire 'greater-spire) 0))
  (define zerg-banshee-suppress-ground-t15-tech?
    (and zerg-zvt-banshee-aa-rush?
         (not zerg-has-lair-aa-struct-started?)))
  (define zerg-banshee-hydra-target
    (if zerg-mass-banshee-escalation?
        zerg-mass-banshee-aa-target
        (min 16 (max 8 (* 2 (max 1 enemy-banshee-cnt))))))
  (define zerg-banshee-aa-gas-protect?
    (and zerg-zvt-banshee-aa-rush?
         (or zerg-mass-banshee-escalation?
             (and (or (>= enemy-banshee-cnt 2)
                      (and (>= enemy-banshee-cnt 1) (< enemy-ground-combat-cnt 6))
                      (and (>= enemy-starport-tl-cnt 1) (<= frame 8064) (< enemy-ground-combat-cnt 6)))
                  (< enemy-ground-combat-cnt 6)))
         (< (+ (u# 'hydralisk) (u# 'corruptor)) zerg-banshee-hydra-target)
         (or has-lair-or-hive-ready? (tb? 'lair) (tb? 'hydralisk-den) (tb? 'spire))))
  (define (zerg-banshee-defer-ground-gas-sym? nsym)
    (define cur-zerg-aa-units (+ (u# 'hydralisk) (u# 'corruptor)))
    (and (not (and (>= enemy-siege-tank-cnt 2) ; pro-data: >=2 Siege Tanks exempt Roach/Ravager unless real Banshee/CapAir
                   (= enemy-banshee-cnt 0)
                   (not enemy-cap-air?)
                   (not opp-cap-air-override?)
                   (memq nsym '(roach ravager roach-warren))))
         (or (and zerg-banshee-aa-gas-protect?
             (or (< gas 250)
                 (< minerals 225)
                 (= (tb# 'hydralisk-den) 0))
             ;; Under mass Banshees + >= 12 Marines, allow Banelings while deferring other ground gas drains.
             (not (and zerg-mass-banshee-escalation? (eq? nsym 'baneling) (>= (eu# 'marine) 12)))
             (memq nsym '(baneling roach ravager evolution-chamber
                          zerg-melee-weapons-1 zerg-missile-weapons-1 zerg-ground-armor-1
                          centrifical-hooks glial-reconstitution)))
        (and zerg-mass-banshee-escalation?
             (< cur-zerg-aa-units zerg-banshee-hydra-target)
             (memq nsym '(baneling-nest roach-warren roach ravager burrow))
             (not (and (>= (eu# 'marine) 18) (>= cur-zerg-aa-units 6))))
        (and (or zerg-anti-lib-banshee-spire-due? zerg-anti-lib-banshee-corruptor-due?)
             (< cur-zerg-aa-units (min 14 (max 6 (* 2 zerg-anti-lib-banshee-cnt))))
             (or zerg-anti-lib-banshee-spire-due? (< gas 250) (< minerals 225)) ; physics: Spire(200M/200G) + Corruptor(150M/100G)
             (memq nsym '(baneling baneling-nest roach ravager evolution-chamber
                          zerg-melee-weapons-1 zerg-missile-weapons-1 zerg-ground-armor-1
                          centrifical-hooks glial-reconstitution)))
        (and (eq? race 'Zerg)
             enemy-cap-air?
             (< cur-zerg-aa-units 8)
             (memq nsym '(roach ravager roach-warren baneling baneling-nest burrow
                          evolution-chamber zerg-melee-weapons-1 zerg-missile-weapons-1
                          zerg-ground-armor-1 centrifical-hooks glial-reconstitution)))
        (and zerg-zvt-banshee-aa-rush?
             (< cur-zerg-aa-units zerg-banshee-hydra-target)
             (or (and (memq nsym '(baneling baneling-nest roach-warren))
                      (< enemy-ground-combat-cnt 12))
                 (and (eq? nsym 'spine-crawler) (>= (tb# 'spine-crawler) 1) (< enemy-ground-combat-cnt 10)))))))
  (define zerg-banshee-lair-rush-due?
    (and zerg-zvt-banshee-aa-rush?
         (= (tb# 'lair) 0)
         (= (tb# 'hive) 0)
         (rb? 'spawning-pool)
         (rb? 'hatchery)))
  (define zerg-cloaked-air-crisis?
    (and (eq? race 'Zerg)
         (or (>= enemy-real-air-harass-cnt 1)
             zerg-zvt-banshee-aa-rush?
             (and enemy-cloaked-threat-active?
                  (or (>= enemy-air-combat-cnt 1)
                      (and eff-req-aa?
                           (= (hash-count enemy-u-counts) 0)
                           (= (hash-count enemy-b-counts) 0))))
             enemy-cap-air?)))
  (define protoss-confirmed-banshee-or-sptl?
    (and (eq? race 'Protoss)
         (or (>= enemy-banshee-cnt 1)
             (and (>= enemy-starport-tl-cnt 1) (<= frame 8064))
             (>= enemy-starport-tl-cnt 2))))
  (define protoss-enemy-starport-banshee-threat?
    (and (eq? race 'Protoss)
         (or protoss-confirmed-banshee-or-sptl?
             (>= enemy-starport-tl-cnt 1)
             (and (eb? 'starport)
                  (<= frame 8064)))))
  (define enemy-ground-combat-supply-early
    (+ (* 2 enemy-surplus-queens) ; physics: 2 supply per surplus combat Queen
       (for/sum ([pair (in-list '((zealot . 2) (stalker . 2) (adept . 2) (sentry . 2)
                                  (immortal . 4) (colossus . 6) (archon . 4) (high-templar . 2)
                                  (dark-templar . 2) (disruptor . 3)
                                  (marine . 1) (marauder . 2) (reaper . 1) (hellion . 2) (hellbat . 2)
                                  (widow-mine . 2) (cyclone . 3) (siege-tank . 3) (thor . 6) (ghost . 2)
                                  (zergling . 0.5) (baneling . 0.5) (roach . 2) (ravager . 3)
                                  (hydralisk . 2) (lurker . 3) (ultralisk . 6)))])
         (* (cdr pair) (eu# (car pair))))))
  (define protoss-cloaked-air-crisis?
    (and (eq? race 'Protoss)
         (or (>= enemy-banshee-cnt 2)
             (and (>= enemy-banshee-cnt 1) (< (u# 'phoenix) 3) (< enemy-ground-combat-supply-early 20))
             (and enemy-cloaked-threat-active?
                  (> (+ enemy-muta-cnt-now
                        (eu# 'oracle)
                        (eu# 'void-ray)
                        (eu# 'battlecruiser)
                        (eu# 'carrier)
                        (eu# 'tempest))
                     0))
             enemy-air-dominant?)))
  (define terran-cloaked-det-crisis?
    (and (eq? race 'Terran)
         (or enemy-cloaked-threat-active?
             terran-enemy-banshee-starport-tl?)))
  (define protoss-anti-muta-escalation?
    (and (eq? race 'Protoss)
         (or (>= enemy-muta-cnt-now 2)
             (and enemy-spire-seen-now? (>= frame 5376)))))
  (define protoss-shield-battery-hard-cap
    (cond
      [protoss-anti-muta-escalation?
       (min 3 (max 1 active-bases))]
      [(or enemy-air-dominant?
           protoss-cloaked-air-crisis?
           (and (eq? race 'Protoss) (>= enemy-reaper-cnt 2) (or (< (total-gw#) 2) (< (u# 'stalker) 2))))
       1]
      [early-proxy-marauder-rush-active? (min 3 (max 2 active-bases))] ; pro-data: allow 2 Shield Batteries on 1 base vs Proxy Marauders
      [else (min 3 (max 1 active-bases))]))
  (define protoss-observer-cap
    (cond
      [(and (< army-supply 8)
            (not enemy-cloaked-threat-active?)
            (not eff-req-det?)
            (< enemy-widow-mine-cnt-now 2))
       0]
      [(and enemy-cloaked-threat-active? (>= enemy-widow-mine-cnt-now 3)) 3]
      [(>= enemy-widow-mine-cnt-now 2) 2]
      [(or enemy-air-dominant?
           enemy-cap-air?
           (>= enemy-air-combat-cnt 4)
           (and (or protoss-cloaked-air-crisis? protoss-enemy-starport-banshee-threat?) (< (u# 'stalker) 6))
           (and (eq? enemy-race 'Terran)
                (rb? 'robotics-bay)
                (= (u# 'colossus) 0)
                (not enemy-cloaked-threat-active?)
                (< enemy-widow-mine-cnt-now 2))
           (and (memq enemy-race '(Terran Protoss))
                (< enemy-widow-mine-cnt-now 2)
                (= (+ (u# 'immortal) (u# 'colossus)) 0)
                (= enemy-banshee-cnt 0)
                (not enemy-cloaked-threat-active?)))
       1]
      [(or enemy-cloaked-threat-active?
           (>= active-bases 3)
           (and (hash? raw-mirror-signals)
                (>= (safe-exact-int (hash-ref raw-mirror-signals 'enemy-burrow-mine-count 0) 0) 2)))
       2]
      [else 1]))
  (define protoss-warp-prism-heavy-air-crisis?
    (or enemy-cap-air?
        enemy-heavy-cap-air?
        enemy-air-dominant?
        (>= enemy-banshee-cnt 2)
        (>= enemy-air-combat-cnt 4)))
  (define protoss-warp-prism-cap
    (cond
      [(and cheese-active?
            (hash-ref cheese-allowed-syms 'warp-prism #f)
            (not protoss-warp-prism-heavy-air-crisis?))
       1]
      [(or protoss-warp-prism-heavy-air-crisis?
           under-attack?
           (< active-bases 2)
           (< army-supply 20))
       0]
      [else 1]))
  (define open-stargate-slots (slot# 'stargate))
  (define open-starport-slots (slot# 'starport))
  (define open-robo-slots (slot# 'robotics-facility))
  (define open-gw-slots-live
    (if (hash? open-facility-slots)
        (+ (hash-ref open-facility-slots 'gateway 0)
           (hash-ref open-facility-slots 'warp-gate 0))
        0))
  (define open-larva-cnt (slot# 'larva))
  (define open-townhall-slots
    (if (hash? open-facility-slots)
        (hash-ref open-facility-slots 'townhall 0)
        active-bases))
  (define zerg-townhall-morph-slot-open?
    (or (not (hash? open-facility-slots))
        (> open-townhall-slots 0)))
  (define protoss-pvz-wall-slot3-gate2-due?
    (and (eq? race 'Protoss)
         (eq? enemy-race 'Zerg)
         mirror-protoss-wall-needs-slot3?
         (< frame 4500)
         (tb? 'cybernetics-core)
         (rb? 'pylon)
         (< (total-gw#) 2)
         (not supply-preempt-now?)
         (not early-worker-rush-active?)
         (not protoss-early-breach-zealot-due?)))
  (define l85-protoss-confirmed-cloak-or-mine?
    (or enemy-cloaked-threat-active? (eu? 'dark-templar) (eb? 'dark-shrine)
        (eu? 'banshee) (eu? 'widow-mine) (eu? 'widow-mine-burrowed) (eb? 'starport-techlab)))
  (define l85-protoss-proxy-battery-due?
    (and l85-protoss-proxy-def-active? (rb? 'cybernetics-core) (rb? 'pylon)
         (< (tb# 'shield-battery) (if (>= total-townhalls-incl-pending 2) 2 1)) (not supply-preempt-now?))) ; pro-data: 1-2 Batteries
  (define l85-protoss-pvt-1base-proxy-needs-gw-army?
    (and (eq? race 'Protoss) (eq? enemy-race 'Terran)
         (not l85-protoss-confirmed-cloak-or-mine?)
         (not (and (>= enemy-marauder-cnt 2) ; pro-data: >=2 Marauders unlock Robo immediately once minimal screen ready
                   (protoss-anti-armored-rush-robo-ready? ready-bldg-counts total-bldg-counts unit-counts)))
         (<= (eb# 'command-center) 1) ; physics: 1-base Terran check
         (or (< (total-gw#) 2) (< army-supply 6)))) ; physics: >=2 Gateways and >=6 army supply before 150M/100G Robo vs 1-base Terran proxy
  (define l85-protoss-proxy-robo-due?
    (and (or l85-protoss-proxy-def-active? l85-protoss-rush-immortal-first?)
         (not l85-protoss-pvt-1base-proxy-needs-gw-army?)
         (rb? 'cybernetics-core)
         (rb? 'pylon)
         (= (tb# 'robotics-facility) 0)
         (or (>= army-supply 2)
             (<= open-gw-slots-live 0)
             (>= minerals 150))
         (or (>= (tb# 'shield-battery) 1)
             (>= gas 100))
         (or (>= gas 75) has-gas-income?)
         (not supply-preempt-now?)))
  (define l85-protoss-pvt-proxy-gate2-due?
    (and (or l85-protoss-proxy-def-active? l85-protoss-rush-immortal-first?)
         l85-protoss-pvt-1base-proxy-needs-gw-army?
         (rb? 'cybernetics-core)
         (rb? 'pylon)
         (< (total-gw#) 2)
         (or (>= army-supply 2) (>= minerals 150)) ; physics: Gateway 150M after first unit vs Terran proxy
         (not supply-preempt-now?)))
  (define l85-protoss-proxy-immortal-due?
    (and (or l85-protoss-proxy-def-active? l85-protoss-rush-immortal-first?)
         (rb? 'robotics-facility)
         (or (not (hash? open-facility-slots)) (> open-robo-slots 0))
         (< (u# 'immortal) (if (eq? enemy-race 'Zerg) 2 3))
         (not (and (= (u# 'observer) 0) l85-protoss-confirmed-cloak-or-mine?))
         (>= minerals 100)
         (or (>= gas 75)
             (and (>= gas 50) has-gas-income?))
         (>= supply-left 4)
         (not supply-preempt-now?)))
  (define (l85-protoss-proxy-defer-sym? nsym)
    (or (and l85-protoss-rush-immortal-first?
             (or (and (eq? nsym 'observer)
                      (not l85-protoss-confirmed-cloak-or-mine?))
                 (eq? nsym 'warp-prism)
                 (and (eq? nsym 'forge)
                      (not l85-protoss-confirmed-cloak-or-mine?))
                 (memq nsym '(twilight-council robotics-bay templar-archive
                              dark-shrine blink charge resonating-glaives))))
        (and l85-protoss-proxy-def-active?
             (or (= (tb# 'shield-battery) 0) (< (u# 'immortal) 2) (< army-supply 12))
             (or (and (eq? nsym 'observer)
                      (not l85-protoss-confirmed-cloak-or-mine?))
                 (eq? nsym 'warp-prism)
                 (memq nsym '(twilight-council forge robotics-bay templar-archive
                              dark-shrine stargate blink charge resonating-glaives))
                 (and (eq? nsym 'phoenix) (< enemy-air-combat-cnt 2))
                 (and (eq? enemy-race 'Terran)
                      (rb? 'cybernetics-core)
                      (>= gas 50)
                      (< minerals 300)
                      (< (u# 'immortal) 2)
                      (or (and (eq? nsym 'zealot) (>= (u# 'zealot) 1)) (and (eq? nsym 'adept) (>= (u# 'adept) 1))))
                 (and (eq? nsym 'nexus)
                      (or l85-protoss-proxy-hold-nexus?
                          (>= total-townhalls-incl-pending 2)))))))
  (define l85-tvp-proxy-bunker-due?
    (and l85-tvp-proxy-def-active?
         (tb? 'barracks)
         (< (tb# 'bunker) 1)
         (or (>= (u# 'marine) 1)
             (>= minerals 150))
         (not supply-preempt-now?)))
  (define l85-tvp-proxy-factory-due?
    (and (or l85-tvp-proxy-def-active? l85-terran-ground-static-proxy?)
         (rb? 'barracks)
         (= (tb# 'factory) 0)
         (or (>= (tb# 'bunker) 1)
             (>= gas 100))
         (or (>= gas 75) has-gas-income?)
         (not supply-preempt-now?)))
  (define l85-tvp-proxy-starport-due?
    (and l85-tvp-proxy-def-active?
         (rb? 'factory)
         (= (tb# 'starport) 0)
         (or (not l85-terran-ground-static-proxy?)
             (and (tb? 'factory-techlab)
                  (or (>= (u# 'siege-tank) 1)
                      (>= gas 225)))) ; physics: Starport(100G) + SiegeTank(125G) gas budget
         (or (>= gas 50) has-gas-income?)
         (not supply-preempt-now?)))
  (define l85-tvp-proxy-viking-due?
    (and l85-tvp-proxy-def-active?
         (rb? 'starport)
         (or (not (hash? open-facility-slots)) (> open-starport-slots 0))
         (< (u# 'viking-fighter) (if (>= enemy-air-combat-cnt 1) 4 2))
         (>= gas 50)
         (>= supply-left 2)
         (not supply-preempt-now?)))
  (define l85-tvp-proxy-factl-due?
    (and (or (and l85-tvp-proxy-def-active? l85-cyclone-needs-techlab? (tb? 'starport))
             l85-terran-ground-static-proxy?)
         (rb? 'factory)
         (= (tb# 'factory-techlab) 0)
         (>= gas 25) ; physics: Factory TechLab 25G cost
         (not supply-preempt-now?)))
  (define l85-terran-ground-static-proxy-tank-due?
    (and l85-terran-ground-static-proxy?
         (rb? 'factory-techlab)
         (slot-open? 'factory)
         (< (u# 'siege-tank) 3) ; pro-data: 2-3 Siege Tanks break ground static-defense proxy
         (>= gas 75) ; physics: Siege Tank 125G near-ready escrow
         (>= supply-left 3) ; physics: Siege Tank 3 supply
         (not supply-preempt-now?)))
  (define l85-tvp-proxy-cyclone-due?
    (and l85-tvp-proxy-def-active?
         (tb? 'starport)
         (rb? 'factory)
         (or (not l85-cyclone-needs-techlab?) (rb? 'factory-techlab))
         (slot-open? 'factory)
         (< (u# 'cyclone) 2)
         (>= gas 75)
         (>= supply-left 3)
         (not supply-preempt-now?)))
  (define l85-tvp-proxy-turret-due?
    (and l85-tvp-proxy-def-active?
         (rb? 'engineering-bay)
         (< (tb# 'missile-turret) 1)
         (or (>= enemy-air-combat-cnt 1) (>= frame 4032))
         (not supply-preempt-now?)))
  (define (l85-tvp-proxy-defer-sym? nsym)
    (and l85-tvp-proxy-def-active?
         (or (= (tb# 'starport) 0) (< (u# 'viking-fighter) 1) (< (u# 'cyclone) 1))
         (or (and (eq? nsym 'engineering-bay) (not enemy-cloaked-threat-active?))
             (and (eq? nsym 'starport) l85-terran-ground-static-proxy? (< (u# 'siege-tank) 1) (< gas 225)) ; physics: reserve gas for Tank #1 before Starport
             (and (eq? nsym 'factory-techlab) (not l85-terran-ground-static-proxy?) (or (= (tb# 'starport) 0) (not l85-cyclone-needs-techlab?)))
             (and (eq? nsym 'siege-tank) (not l85-terran-ground-static-proxy?))
             (memq nsym '(armory barracks-techlab barracks-reactor
                          stimpack combat-shield concussive-shells
                          medivac widow-mine hellion))
             (and (eq? nsym 'marauder)
                  (= (tb# 'starport) 0)
                  (< gas 150)
                  (not under-attack?))
             (and (eq? nsym 'command-center)
                  (or l85-tvp-proxy-hold-cc?
                      (>= total-townhalls-incl-pending 2))))))
  (define terran-tvz-proxy-hatch-early?
    (and (eq? race 'Terran)
         (eq? enemy-race 'Zerg)
         (< frame (SC2-SECONDS->FRAMES 420.0))
         (eb? 'hatchery)
         (or ws-natural-blocked? mirror-enemy-missing-main-prod?)))
  (define terran-tvz-roach-bust-detected?
    (and (eq? race 'Terran)
         (eq? enemy-race 'Zerg)
         (or (eb? 'roach-warren)
             (>= enemy-roach-ravager-cnt 1)
             terran-tvz-proxy-hatch-early?
             (and (< frame 7392)
                  (or mirror-enemy-1base-double-gas?
                      (>= mirror-rush-prob 0.55))))))
  (define terran-tvz-ground-proxy-no-air?
    (and terran-tvz-roach-bust-detected?
         (< frame (SC2-SECONDS->FRAMES 420.0))
         (= enemy-air-combat-cnt 0)
         (= (eb# 'spire) 0) (= (eb# 'greater-spire) 0)
         (not enemy-cap-air?) (not opp-cap-air-override?)
         (not enemy-swarm-host-active?) (not enemy-cloaked-threat-active?)
         (not (and (>= enemy-zergling-cnt 12) (= enemy-roach-ravager-cnt 0) (not (eb? 'roach-warren))))
         (or (>= enemy-roach-ravager-cnt 4) terran-tvz-proxy-hatch-early?
             mirror-enemy-1base-double-gas? (>= mirror-rush-prob 0.55))))
  (define terran-tvz-ground-proxy-marauder-due?
    (and terran-tvz-ground-proxy-no-air?
         (rb? 'barracks-techlab)
         (or (not (hash? open-facility-slots)) (> (hash-ref open-facility-slots 'barracks 0) 0))
         (< (u# 'marauder) 6) ; pro-data: armored anti-Roach Marauder frontline
         (>= gas 25) ; physics: Marauder 25G cost
         (not supply-preempt-now?)))
  (define l85-tvz-roach-tank-target
    (if terran-tvz-roach-bust-detected?
        (if (>= enemy-roach-ravager-cnt 4) 4 3)
        0))
  (define l85-tvz-roach-bunker-due?
    (and terran-tvz-roach-bust-detected?
         (< frame 9408)
         (tb? 'barracks)
         (< (tb# 'bunker) 1)
         (or (>= (u# 'marine) 2)
             (and terran-tvz-ground-proxy-no-air? (>= (+ (u# 'marine) (u# 'marauder)) 1)))
         (not supply-preempt-now?)))
  (define l85-tvz-roach-factl-due?
    (and terran-tvz-roach-bust-detected?
         (rb? 'factory)
         (= (tb# 'factory-techlab) 0)
         (>= gas 25)
         (not supply-preempt-now?)))
  (define (l85-tvz-roach-tank-defer-sym? nsym)
    (and terran-tvz-roach-bust-detected?
         (< (u# 'siege-tank) l85-tvz-roach-tank-target)
         (not enemy-cloaked-threat-active?)
         (or (memq nsym '(widow-mine barracks-reactor starport-reactor armory))
             (and terran-tvz-ground-proxy-no-air?
                  (memq nsym '(starport starport-techlab viking-fighter)))
             (and (eq? nsym 'stimpack)
                  (< (u# 'siege-tank) 2)
                  (< gas 175))
             (and (eq? nsym 'hellion) (< enemy-zergling-cnt 16))
             (and (eq? nsym 'engineering-bay) (or (< gas 150) (< minerals 250)))
             (and (eq? nsym 'medivac)
                  (< (u# 'siege-tank) 2)
                  (< gas 200)))))
  (define zerg-zvp-dt-threat? (and (eq? race 'Zerg) (or (eu? 'dark-templar) (eb? 'dark-shrine))))
  (define zerg-zvp-dt-lair-due?
    (and zerg-zvp-dt-threat? (= (tb# 'lair) 0) (= (tb# 'hive) 0) (rb? 'spawning-pool) (rb? 'hatchery)))
  (define zerg-zvp-dt-overseer-due?
    (and zerg-zvp-dt-threat? has-lair-or-hive-ready? (< (u# 'overseer) 2) (u? 'overlord)))
  (define zerg-emergency-cloak-lair-due?
    (and (eq? race 'Zerg)
         (or enemy-cloaked-threat-active?
             (>= enemy-banshee-cnt 1)
             zerg-zvt-banshee-aa-rush?)
         (= (tb# 'lair) 0)
         (= (tb# 'hive) 0)
         (rb? 'spawning-pool)
         (rb? 'hatchery)))
  (define zerg-defer-ov2-for-aa?
    (and (>= (u# 'overseer) 1)
         (or (>= enemy-banshee-cnt 1) zerg-zvt-banshee-aa-rush?)
         (< gas 150)
         (or (and (rb? 'hydralisk-den) (< (u# 'hydralisk) 4)) (and (spire-ready?) (< (u# 'corruptor) 4)))))
  (define zerg-confirmed-cloak-for-ov2?
    (or enemy-explicit-cloaked-threat?
        (>= enemy-banshee-cnt 1)
        (and enemy-cloaked-threat-active?
             (or (not (hash? enemy-u-counts)) (= (hash-count enemy-u-counts) 0))
             (or (not (hash? enemy-b-counts)) (= (hash-count enemy-b-counts) 0)))))
  (define zerg-emergency-cloak-overseer-due?
    (and (eq? race 'Zerg)
         (or enemy-cloaked-threat-active?
             (>= enemy-banshee-cnt 1)
             zerg-zvt-banshee-aa-rush?)
         has-lair-or-hive-ready?
         (< (u# 'overseer) (if zerg-confirmed-cloak-for-ov2? 2 1))
         (not zerg-defer-ov2-for-aa?)
         (> (morph-source-unit-count unit-counts 'overlord) 0)))
  (define zerg-zvp-dt-rw-due?
    (and zerg-zvp-dt-threat?
         (not zerg-zvp-dt-lair-due?)
         (= (tb# 'roach-warren) 0)
         (rb? 'spawning-pool)
         (tb? 'spore-crawler)
         (not supply-preempt-now?)))
  (define zerg-zvp-dt-roach-due?
    (and zerg-zvp-dt-threat?
         (not zerg-zvp-dt-lair-due?)
         (not (and has-lair-or-hive-ready? (= (u# 'overseer) 0)))
         (rb? 'roach-warren)
         (< (u# 'roach) 8)
         (or (not (hash? open-facility-slots)) (> open-larva-cnt 0))
         (>= gas 25)
         (not supply-preempt-now?)))
  (define (zerg-zvp-dt-defer-gas-sym? nsym)
    (and zerg-zvp-dt-threat?
         (or (and zerg-zvp-dt-lair-due? (< gas 125))
             (and has-lair-or-hive-ready? (= (u# 'overseer) 0) (< gas 75)))
         (memq nsym '(baneling roach ravager hydralisk evolution-chamber
                      metabolic-boost zerg-melee-weapons-1 zerg-missile-weapons-1
                      zerg-ground-armor-1 glial-reconstitution centrifical-hooks))))
  (define ready-protoss-gateways (if (eq? race 'Protoss) (rb# 'gateway) 0))
  (define terran-total-depots (if (eq? race 'Terran) (tb# 'supply-depot) 0))
  (define terran-early-tvt-mass-reaper-stabilized?
    (or (>= (u#sum 'marine 'hellion 'cyclone) 8)
        (and (>= (+ (u# 'hellion) (u# 'cyclone)) 4) (>= (tb# 'bunker) 1))))
  (define terran-early-tvt-mass-reaper-defer-tech?
    (and (eq? race 'Terran)
         (eq? enemy-race 'Terran)
         (< frame 7392)
         (or (>= enemy-reaper-cnt 3)
             (and (>= enemy-reaper-cnt 2)
                  (or (= active-bases 1)
                      (< (u#sum 'marine 'hellion 'cyclone) 6)
                      (< workers 21)))
             (and (>= enemy-reaper-cnt 1)
                  (< frame 5376)
                  (< workers 20)
                  (or under-attack? (> enemy-threat-supply 0))))
         (not enemy-cloaked-threat-active?)
         (not terran-enemy-banshee-starport-tl?)
         (not enemy-air-dominated-now?)
         (not terran-early-tvt-mass-reaper-stabilized?)))
  (define terran-pure-ling-flood-reactor-mode?
    (and (eq? race 'Terran)
         (eq? enemy-race 'Zerg)
         (< frame (SC2-SECONDS->FRAMES 360.0)) ; pro-data: early/mid sustained pure-Ling flood window
         (<= active-bases 1)
         (<= total-townhalls-incl-pending 1)
         (or (>= enemy-zergling-cnt 6) ; physics: 6-Ling wave triggers 1-base Reactor Hellion/Marine mode
             (and (>= enemy-zergling-cnt 4)
                  (or under-attack?
                      early-ling-rush-defense-active?
                      ws-wall-buildings-damaged?)))
         (= (eu# 'roach) 0)
         (= (eu# 'ravager) 0)
         (= enemy-air-combat-cnt 0)
         (not enemy-cloaked-threat-active?)
         (not eff-req-det?)
         (not early-worker-rush-active?)
         (or (< army-supply (max 16 (+ enemy-threat-supply 6)))
             under-attack?
             ws-wall-buildings-damaged?)))
  (define terran-ling-flood-fac-reactor-due?
    (and terran-pure-ling-flood-reactor-mode?
         (rb? 'factory)
         (= (tb# 'factory-reactor) 0)
         (not (facility-addon-slot-occupied? 'factory-reactor ready-bldg-counts total-bldg-counts #:min-ready-floor 0))
         (not supply-preempt-now?)
         (or (>= gas 25) has-gas-income?)))
  (define terran-ling-flood-rax-reactor-due?
    (and terran-pure-ling-flood-reactor-mode?
         (rb? 'barracks)
         (= (tb# 'barracks-reactor) 0)
         (not (facility-addon-slot-occupied? 'barracks-reactor ready-bldg-counts total-bldg-counts #:min-ready-floor 0))
         (or (>= (tb# 'bunker) 1)
             (>= (rb# 'barracks) 2)
             (>= (u# 'hellion) 2)
             (and (not under-attack?) (>= (u# 'marine) 4)))
         (not supply-preempt-now?)
         (or (>= gas 25) has-gas-income?)))
  (define terran-early-ground-rush-defense-met? (or (>= (u# 'hellion) 4) (>= (u# 'marine) 10)))
  (define terran-early-ground-rush-survival-due?
    (and (eq? race 'Terran)
         (or (< frame 6720)
             terran-pure-ling-flood-reactor-mode?
             (and (eq? enemy-race 'Terran) (>= enemy-reaper-cnt 3) (< frame 7392)))
         (or (not terran-early-ground-rush-defense-met?)
             (and terran-pure-ling-flood-reactor-mode? (< (u# 'hellion) 8)))
         (not enemy-cloaked-threat-active?)
         (not terran-enemy-banshee-starport-tl?)
         (not enemy-air-dominated-now?)
         (not early-proxy-marauder-rush-active?)
         (or (>= enemy-reaper-cnt 3)
             (>= enemy-zergling-cnt 12)
             terran-pure-ling-flood-reactor-mode?
             (and under-attack?
                  (< army-supply 12)
                  (= enemy-air-combat-cnt 0)
                  (< enemy-siege-tank-cnt 1)
                  (or (not (eq? enemy-race 'Terran))
                      (and (>= enemy-threat-supply 4)
                           (or (>= enemy-reaper-cnt 3)
                               (>= (- enemy-ground-combat-cnt enemy-reaper-cnt) 4)))
                      (and (= (tb# 'factory) 0) (>= enemy-reaper-cnt 2)))))))
  (define terran-anti-reaper-factl1-ready?
    (and terran-anti-mass-reaper-active? (rb? 'factory) (= (tb# 'factory-techlab) 0) (>= (u# 'hellion) 2) (>= gas 50)
         (or terran-early-tvt-mass-reaper-stabilized? (>= (tb# 'bunker) 1)))) ; physics: unlock TechLab #1 after 2 Hellions + 50G
  (define terran-rush-survival-hellion-due?
    (and terran-early-ground-rush-survival-due?
         (rb? 'factory)
         (slot-open? 'factory)
         (< (u# 'hellion)
            (cond [terran-pure-ling-flood-reactor-mode? 8]
                  [(and (eq? enemy-race 'Terran) (= (tb# 'factory-techlab) 0) (< enemy-reaper-cnt 3)) 1]
                  [terran-anti-reaper-factl1-ready? 2] ; pro-data: pause bare-Factory Hellion #3 so TechLab #1 attaches
                  [else 4]))
         (>= supply-left 2)))
  (define enemy-early-protoss-rush-cnt (eu#sum 'zealot 'stalker 'adept))
  (define terran-sealed-wall-vs-light-lings?
    (and (eq? enemy-race 'Zerg)
         (not under-attack?)
         (<= enemy-zergling-cnt 6)
         (<= enemy-threat-supply 3)
         (>= (rb# 'supply-depot) 2)
         (>= (rb# 'barracks) 1)))
  (define terran-early-proxy-ground-rush-due?
    (and (eq? race 'Terran)
         (< frame 5376)
         (not terran-sealed-wall-vs-light-lings?)
         (not enemy-cloaked-threat-active?)
         (not terran-enemy-banshee-starport-tl?)
         (not enemy-air-dominated-now?)
         (not early-proxy-marauder-rush-active?)
         (rb? 'barracks)
         (or under-attack? (>= enemy-threat-supply 2))
         (or (>= enemy-early-protoss-rush-cnt 2)
             (>= enemy-zergling-cnt 4))
         (not (and (>= (tb# 'bunker) 1) (>= (u# 'marine) 4)))))
  (define terran-early-proxy-bunker1-due?
    (and terran-early-proxy-ground-rush-due? (= (tb# 'bunker) 0) (>= (u# 'marine) 2)))
  (define terran-rush-survival-marine-due?
    (and (or terran-early-ground-rush-survival-due?
             terran-early-reaper2-defer-oc-cc?
             terran-early-proxy-ground-rush-due?)
         (rb? 'barracks)
         (slot-open? 'barracks)
         (< (u# 'marine) 10)
         (>= supply-left 1)))
  (define terran-rush-survival-bunker-due?
    (or terran-early-proxy-bunker1-due?
        (and (or terran-early-ground-rush-survival-due? terran-early-reaper2-defer-oc-cc?)
             (rb? 'barracks)
             (< (tb# 'bunker)
                (if (and (or (>= frame 5376) under-attack?)
                         (>= (u# 'marine)
                             (if (< frame 5376) 6 4)))
                    2
                    1))
             (or (>= (u# 'marine) 2) (and (>= enemy-reaper-cnt 2) (= (tb# 'bunker) 0) (>= (u# 'marine) 1))))))
  (define terran-rush-survival-rax-reactor-due?
    (and terran-early-ground-rush-survival-due?
         (>= enemy-reaper-cnt 4)
         (rb? 'barracks)
         (= (tb# 'barracks-reactor) 0)
         (not (facility-addon-slot-occupied? 'barracks-reactor ready-bldg-counts total-bldg-counts #:min-ready-floor 0))
         (or (>= (tb# 'bunker) 1) (>= (u# 'marine) 4) (>= (rb# 'barracks) 2))
         (>= gas 50)))
  (define terran-early-reaper-fac1-unlock?
    (and (eq? race 'Terran)
         (eq? enemy-race 'Terran)
         (< frame 6048)
         (>= enemy-reaper-cnt 2)
         (= (tb# 'factory) 0)
         (rb? 'barracks)
         (>= gas 100)
         (or (>= (tb# 'bunker) 1) (>= (u# 'marine) 2))))
  (define terran-reaper-oc1-unlock?
    (and (eq? race 'Terran)
         (eq? enemy-race 'Terran)
         (< frame 6048)
         (>= enemy-reaper-cnt 2)
         (= (tb# 'orbital-command) 0)
         (rb? 'command-center)
         (rb? 'barracks)
         (or (>= (tb# 'bunker) 1) (>= (u# 'hellion) 1))
         (>= (u# 'marine) 3)
         (not supply-preempt-now?)))
  (define terran-tvt-tank1-hard-lock?
    (and (eq? race 'Terran)
         (eq? enemy-race 'Terran)
         (not enemy-air-dominated-now?)
         (not (and (< frame 6048)
                   (>= enemy-reaper-cnt 3)
                   (not terran-early-tvt-mass-reaper-stabilized?)))
         (= (u# 'siege-tank) 0)
         (rb? 'factory-techlab)
         (slot-open? 'factory)
         (>= gas 100)
         (>= supply-left 3)
         (not supply-preempt-now?)))
  (define (terran-rush-survival-defer-tech-sym? nsym)
    (and (not (or (and l85-tvp-proxy-factory-due? (eq? nsym 'factory))
                  (and l85-tvp-proxy-starport-due? (eq? nsym 'starport))
                  (and l85-tvp-proxy-viking-due? (eq? nsym 'viking-fighter))
                  (and l85-tvp-proxy-factl-due? (eq? nsym 'factory-techlab))
                  (and l85-terran-ground-static-proxy-tank-due? (eq? nsym 'siege-tank))
                  (and terran-anti-reaper-factl1-ready? (eq? nsym 'factory-techlab))
                  (and terran-anti-mass-reaper-active? (rb? 'factory-techlab) (eq? nsym 'siege-tank))
                  (and terran-anti-mass-reaper-active? (rb? 'barracks-techlab) (eq? nsym 'marauder))
                  (and l85-tvp-proxy-cyclone-due? (eq? nsym 'cyclone))
                  (and l85-tvz-roach-factl-due? (eq? nsym 'factory-techlab))
                  (and terran-tvz-roach-bust-detected?
                       terran-core-tank-floor-due?
                       (eq? nsym 'siege-tank))
                  (and terran-ling-flood-fac-reactor-due? (eq? nsym 'factory-reactor))
                  (and terran-ling-flood-rax-reactor-due? (eq? nsym 'barracks-reactor))))
         (or (and terran-early-proxy-ground-rush-due?
                  (or (memq nsym '(factory barracks-techlab engineering-bay
                                   starport factory-techlab barracks-reactor armory))
                      (and (eq? nsym 'orbital-command) (< (u# 'marine) 2))
                      (and (eq? nsym 'command-center)
                           (<= total-townhalls-incl-pending 1)
                           (not (and (>= minerals 350) (not under-attack?))))))
             (and terran-early-tvt-mass-reaper-defer-tech?
                  (or (memq nsym '(engineering-bay factory-techlab barracks-techlab armory))
                      (and (eq? nsym 'factory) (>= (tb# 'factory) 1))
                      (and (eq? nsym 'barracks-reactor)
                           (not (and terran-rush-survival-rax-reactor-due? (>= minerals 150))))))
             (and terran-early-ground-rush-survival-due?
                  (or (and (eq? nsym 'siege-tank) (not terran-tvt-tank1-hard-lock?))
                      (memq nsym '(starport viking-fighter factory-techlab
                                   engineering-bay marauder widow-mine barracks-techlab
                                   stimpack combat-shield concussive-shells armory))
                      (and (eq? nsym 'orbital-command) (= (tb# 'bunker) 0) (= (u# 'hellion) 0))
                      (and (eq? nsym 'cyclone)
                           (< (u# 'hellion) 4)
                           (< minerals 200))
                      (and (eq? nsym 'refinery) (>= (tb# 'refinery) 1))
                      (and (eq? nsym 'barracks)
                           (>= (tb# 'barracks) 1)
                           (= (tb# 'bunker) 0)
                           (< minerals 225)))))))
  (define zerg-suppress-spine-vs-air?
    (and (eq? race 'Zerg)
         (or enemy-air-dominant?
             (and (>= enemy-banshee-cnt 2) (< enemy-ground-combat-cnt 4)))))
  (define enemy-ground-combat-supply enemy-ground-combat-supply-early)
  (define zerg-zvp-proactive-spore-due?
    (and (eq? race 'Zerg)
         (or (and (memq enemy-race '(Protoss Random Unknown)) (>= frame 4928))
             (and (eq? enemy-race 'Terran)
                  (>= frame 5264)
                  (<= enemy-ground-combat-supply 8.0)))
         (not has-lair-or-hive-ready?)
         (= (u# 'overseer) 0)
         (rb? 'spawning-pool)
         (< (tb# 'spore-crawler) (min 2 (max 1 active-bases)))
         (not under-early-rush-crisis?)
         (not early-rush-override-active?)
         (not early-ling-rush-defense-active?)
         (not (and under-attack?
                   (>= enemy-ground-combat-supply 8.0)
                   (< army-supply (max 8 enemy-ground-combat-supply))))))
  (define zerg-reactive-cloak-spore-due?
    (and (eq? race 'Zerg)
         (= (u# 'overseer) 0)
         (rb? 'spawning-pool)
         (< (tb# 'spore-crawler) (min 2 (max 1 active-bases)))
         (or (eb? 'starport-techlab)
             (eb? 'starport)
             (eb? 'twilight-council)
             (eb? 'dark-shrine)
             (eb? 'stargate)
             (eu? 'warp-prism)
             (eu? 'warp-prism-phasing))
         (not under-early-rush-crisis?)
         (not early-rush-override-active?)
         (not early-ling-rush-defense-active?)
         (not (and under-attack? (< army-supply 8) (>= enemy-ground-combat-supply 8.0)))))
  (define zerg-zvt-late-lair-emergency-spore-due?
    (and (eq? race 'Zerg)
         (eq? enemy-race 'Terran)
         (= (tb# 'spore-crawler) 0)
         (= (u# 'overseer) 0)
         (rb? 'spawning-pool)
         (not under-early-rush-crisis?)
         (not early-rush-override-active?)
         (not early-ling-rush-defense-active?)
         (or (and (>= frame 6384)
                  (or (>= enemy-banshee-cnt 1)
                      (> enemy-starport-tl-cnt 0)))
             (and (>= frame 6720)
                  (not has-lair-or-hive-ready?)))))
  (define zerg-spore-demoted-now?
    (and (eq? race 'Zerg)
         (not zerg-zvp-proactive-spore-due?)
         (not zerg-reactive-cloak-spore-due?)
         (not zerg-zvt-late-lair-emergency-spore-due?)
         (or (>= (tb# 'spore-crawler) (max 1 active-bases))
             (and (>= enemy-ground-combat-supply 4.0)
                  (not (and (or enemy-cloaked-threat-active?
                                zerg-zvt-banshee-aa-rush?
                                (>= enemy-banshee-cnt 1))
                            (or (= (u# 'overseer) 0) zerg-zvt-banshee-aa-rush? (>= enemy-banshee-cnt 1))
                            (< (tb# 'spore-crawler) (min 2 (max 1 active-bases)))))))))
  (define enemy-cap-air-cnt (eu#sum 'tempest 'carrier 'battlecruiser 'mothership 'brood-lord))
  (define enemy-corruptor-target-cnt (+ enemy-air-combat-cnt (eu# 'colossus)))
  (define zerg-medivac-only-air?
    (and (= enemy-corruptor-target-cnt 0)
         (not enemy-cap-air?)
         (not opp-cap-air-override?)
         (not enemy-bc-present?)
         (not enemy-heavy-cap-air?)
         (= (eb# 'stargate) 0)
         (= (eb# 'fleet-beacon) 0)
         (= (eb# 'spire) 0)
         (= (eb# 'greater-spire) 0)
         (= (eb# 'fusion-core) 0)
         (or (eu? 'medivac) (eu? 'warp-prism) (> enemy-ground-combat-cnt 0) (not eff-req-aa?))))
  (define zerg-zvt-heavy-air-present?
    (and (eq? race 'Zerg)
         (eq? enemy-race 'Terran)
         (or (>= (eu# 'battlecruiser) 2) (>= (eu# 'liberator) 4))))
  (define zerg-zvp-cap-air-present?
    (and (eq? race 'Zerg)
         (eq? enemy-race 'Protoss)
         (>= (eu#sum 'carrier 'tempest 'void-ray 'voidray 'mothership) 2)))
  (define zerg-corruptor-hard-cap
    (let ([raw-cap
           (cond
             [(and zerg-anti-tank-comp-due? (rb? 'greater-spire))
              (max 6 (min 16 (inexact->exact (ceiling (* 1.2 (max enemy-corruptor-target-cnt enemy-cap-air-cnt))))))]
             [zerg-medivac-only-air? 0]
             [(or enemy-cap-air? opp-cap-air-override? enemy-bc-present? enemy-heavy-cap-air? (eb? 'fleet-beacon))
              (min (if (>= enemy-cap-air-cnt 10) 24 18)
                   (max 8 (inexact->exact (ceiling (* 1.3 (max enemy-corruptor-target-cnt enemy-cap-air-cnt))))))]
             [(> enemy-corruptor-target-cnt 0)
              (max 6 (inexact->exact (ceiling (* 1.2 enemy-corruptor-target-cnt))))]
             [(or eff-req-aa? keep-spire-aa?) 6]
             [else 0])])
      (cond
        [(and (eq? race 'Zerg)
              (eq? enemy-race 'Terran)
              (not zerg-zvt-heavy-air-present?))
         (min 12 raw-cap)]
        [(and (eq? race 'Zerg)
              (eq? enemy-race 'Protoss)
              (not zerg-zvp-cap-air-present?))
         (min 12 raw-cap)]
        [else raw-cap])))
  (define zerg-corruptor-capped? (and (eq? race 'Zerg) (>= (u# 'corruptor) zerg-corruptor-hard-cap)))
  (define zerg-anti-lib-banshee-corruptor-due?
    (and zerg-anti-lib-banshee-escalation? (not zerg-corruptor-capped?) (not supply-preempt-now?)
         (spire-ready?) (< (u# 'corruptor) (min 14 (max 6 (* 2 zerg-anti-lib-banshee-cnt))))))
  (define zerg-cap-air-corruptor-target zerg-corruptor-hard-cap)
  (define zerg-skytoss-cap-confirmed?
    (and (eq? race 'Zerg)
         (or enemy-cap-air?
             opp-cap-air-override?
             enemy-bc-present?
             enemy-heavy-cap-air?
             (eb? 'fleet-beacon)
             (>= (eb# 'stargate) 2)
             (and (>= (+ (eu# 'void-ray) (eu# 'voidray)) 2) (eb? 'stargate)))))
  (define zerg-cap-air-corruptor-priority-due?
    (and (eq? race 'Zerg)
         (not zerg-corruptor-capped?)
         zerg-skytoss-cap-confirmed?
         (spire-ready?)
         (< (u# 'corruptor) zerg-cap-air-corruptor-target)
         (or (not (hash? open-facility-slots)) (> open-larva-cnt 0))))
  (define zerg-cloak-air-spore-due?
    (and (eq? race 'Zerg)
         (not zerg-spore-demoted-now?)
         (or zerg-cloaked-air-crisis? enemy-cloaked-threat-active?)
         (rb? 'spawning-pool)
         (< (tb# 'spore-crawler)
            (min (max 1 active-bases)
                 (if (or has-lair-or-hive-ready? zerg-zvt-banshee-aa-rush?)
                     active-bases
                     (min active-bases 2))))))
  (define terran-early-marine-pump-due?
    (and (eq? race 'Terran)
         (rb? 'barracks)
         (slot-open? 'barracks)
         (< army-supply 8)
         (>= supply-left 1)
         (or (>= supply-left 3) (> pending-supply 0) under-attack?)
         (not supply-preempt-now?)
         (not (and early-nat-exp-window? (>= minerals 325) (not under-attack?) (<= enemy-threat-supply 0)))))
  (define terran-need-3rd-cc-over-tech-air?
    (and (eq? race 'Terran)
         (< total-townhalls-incl-pending 3)
         (>= frame 6048)
         (not under-attack?)
         (not enemy-cap-air?)
         (not enemy-air-dominated-now?)))
  (define protoss-gas-rich-suppress-zealot?
    (and (eq? race 'Protoss)
         (rb? 'cybernetics-core)
         (>= ready-protoss-gateways 3)
         (>= gas 100)
         (not pvz-early-ling-zealot-pump?)
         (not pvz-first-zealot-wall-due?)
         (not (and (eq? enemy-race 'Terran)
                   (>= active-bases 2)
                   (or (memq 'charge researched-upgrades)
                       (memq 'charge pending-upgrades)
                       (memq 'zealot-charge researched-upgrades)
                       (memq 'zealot-charge pending-upgrades))
                   (< (u# 'zealot) 10)
                   (not enemy-air-dominant?)
                   (not enemy-heavy-cap-air?)))
         (not (and (eq? enemy-race 'Zerg) (< frame 3600) (< army-supply 6)))))
  (define zerg-skytoss-cap-direct?
    (and (eq? race 'Zerg) (or (eu? 'tempest) (eu? 'carrier) (eu? 'mothership) (eb? 'fleet-beacon))))
  (define spire-min (sc2-min-cost 'spire 200))
  (define spire-gas (sc2-gas-cost 'spire 200))
  (define zerg-cap-air-spire-due?
    (and (eq? race 'Zerg)
         has-lair-or-hive-ready?
         zerg-skytoss-cap-confirmed?
         (not (and zerg-stargate-mass-air-active?
                   (= enemy-cap-air-cnt 0)
                   (not enemy-bc-present?)
                   (= (eb# 'fleet-beacon) 0)
                   (= (eb# 'fusion-core) 0)
                   (< (u# 'hydralisk) zerg-mass-air-hydra-target)
                   (not (and (>= minerals spire-min) (>= gas spire-gas)))))
         (= (tb# 'spire) 0)
         (= (tb# 'greater-spire) 0)
         (or (tb? 'hydralisk-den)
             (and (>= minerals (min 180 spire-min)) (>= gas (min 180 spire-gas)))
             (and enemy-bc-present? (>= minerals (min 150 spire-min)) (>= gas (min 150 spire-gas)))
             (and zerg-skytoss-cap-direct?
                  (not (and (= (tb# 'hydralisk-den) 0)
                            (>= minerals 100) (< minerals 180)
                            (>= gas 100) (< gas 180)))))))
  (define zerg-cap-air-corruptor-gas-guard?
    (and zerg-skytoss-cap-confirmed?
         has-lair-or-hive-ready?
         (not zerg-corruptor-capped?)
         (or zerg-cap-air-spire-due? (and (spire-total?) (< (u# 'corruptor) zerg-cap-air-corruptor-target)))))
  (define zerg-air-lair-remorph-due?
    (and (eq? race 'Zerg)
         (= (tb# 'lair) 0)
         (= (tb# 'hive) 0)
         (rb? 'spawning-pool)
         (rb? 'hatchery)
         (or zerg-skytoss-cap-confirmed?
             zerg-skytoss-cap-direct?
             (eb? 'stargate)
             (> (+ (eu# 'void-ray) (eu# 'voidray)) 0))))
  (define (zerg-cap-air-defer-gas-drain-sym? nsym)
    (and (or (and zerg-cap-air-corruptor-gas-guard?
                  (< gas (if zerg-cap-air-spire-due? (+ spire-gas 50) 175)))
             (and zerg-air-lair-remorph-due?
                  (< gas 125)
                  (or (>= gas 50) (< enemy-ground-combat-supply 16.0))))
         (not (memq nsym '(spire greater-spire corruptor lair overlord overseer
                           spore-crawler extractor queen hatchery zergling)))
         (not (and (>= (u# 'corruptor) 6)
                   (memq nsym '(zerg-flyer-weapons-1 zerg-flyer-weapons-2 zerg-flyer-weapons-3
                                zerg-flyer-armor-1 zerg-flyer-armor-2 zerg-flyer-armor-3
                                infestation-pit hive viper))))
         (let ([nd (lookup-sc2-tech-node nsym)])
           (and nd (> (sc2-tech-node-gas-cost nd) 0)))))
  (define zerg-air-hydraden-before-spire?
    (and (eq? race 'Zerg)
         has-lair-or-hive-ready?
         (not zerg-cap-air-spire-due?)
         (not zerg-cap-air-corruptor-priority-due?)
         (not zerg-anti-lib-banshee-spire-due?)
         (not zerg-anti-lib-banshee-corruptor-due?)
         (not (and (>= active-bases 3) ; pro-data: 3+ base T3 anti-siege stage
                   (>= enemy-siege-tank-cnt 4) ; pro-data: >=4 Siege Tanks T3 escalation threshold
                   (= enemy-banshee-cnt 0) ; physics: zero Banshees so cloak-air HydraDen not needed
                   (= enemy-muta-cnt-now 0) ; physics: zero Mutalisks
                   (not enemy-cap-air?)
                   (not opp-cap-air-override?)))
         (= (tb# 'hydralisk-den) 0)
         (or zerg-cloaked-air-crisis? enemy-cap-air? opp-cap-air-override? eff-req-aa?)))
  (define zerg-rebuild-t15-tech-due?
    (and (eq? race 'Zerg)
         (not zerg-zvz-rush-suppress-t15-tech?)
         (not zerg-banshee-suppress-ground-t15-tech?)
         (rb? 'spawning-pool)
         (= (tb# 'roach-warren) 0)
         (= (tb# 'baneling-nest) 0)
         (>= frame 4480)
         (>= workers 22)
         (not under-early-rush-crisis?)
         (not early-rush-override-active?)
         (not enemy-air-dominant?)
         (not opp-cap-air-override?)
         (or (>= active-bases 2) (>= frame 6048))))
  (define zerg-enemy-fast-harass-pressure?
    (and (eq? race 'Zerg) (>= (+ (eu# 'reaper) (eu# 'hellion)) 2)))
  (define zerg-enemy-early-ranged-harass?
    (and (eq? race 'Zerg)
         (or zerg-enemy-fast-harass-pressure?
             (>= (for/sum ([u (in-list '(adept stalker marine roach))]) (eu# u)) 3))))
  (define zerg-2base-rw-allowed-with-bn?
    (and (eq? race 'Zerg)
         (or (>= enemy-siege-tank-cnt 2) ; pro-data: >=2 Siege Tanks unlock Roach Warren alongside Baneling Nest
             (and (>= frame 4032) (>= workers 26)) ; pro-data: 3:00 / 26-drone 2-base dual-T1.5 timing
             (and zerg-enemy-early-ranged-harass? (>= frame 3360) (>= workers 20)))
         (or (>= enemy-siege-tank-cnt 2) (= (tb# 'hydralisk-den) 0)) ; pro-data: >=2 Siege Tanks allow RW for Ravagers
         (= (tb# 'spire) 0)
         (or (>= enemy-siege-tank-cnt 2) ; pro-data: >=2 Siege Tanks keep RW unlocked under pressure
             (not (and under-attack? (> enemy-threat-supply 0)
                       (or (< active-bases 3) (< army-supply 24))
                       (or (not zerg-enemy-early-ranged-harass?)
                           (>= enemy-threat-supply 12)
                           (>= frame 5376))))) ; pro-data: 4:00 early harass cutoff
         (not zerg-zvz-rush-suppress-t15-tech?)))
  (define zerg-zvt-skip-rw-when-bn-hydra-ready?
    (and (eq? race 'Zerg)
         (memq enemy-race '(Terran Protoss))
         (< enemy-siege-tank-cnt 2) ; pro-data: never skip RW when >=2 enemy Siege Tanks require Ravagers
         (tb? 'baneling-nest)
         (tb? 'hydralisk-den)
         (= (tb# 'roach-warren) 0)))
  (define protoss-unwalled-adept-target-cnt
    (protoss-unwalled-adept-target enemy-race))
  (define protoss-total-adepts-so-far
    (max (u# 'adept)
         (if (exact-nonnegative-integer? ws-total-adepts-produced)
             ws-total-adepts-produced
             0)))
  (define protoss-unwalled-adept-window?
    (and (eq? race 'Protoss)
         ws-enemy-wall-open?
         (>= frame 2352) ;; 1:45
         (<= frame 6048) ;; 4:30
         (not under-attack?)
         (<= enemy-threat-supply 0)
         (not under-early-rush-crisis?)
         (not early-ling-rush-defense-active?)
         (not early-worker-rush-active?)
         (not pvz-early-ling-flood-active?)
         (not early-proxy-marauder-rush-active?)
         (not pvt-fast-kiter-threat?)
         (< (eu# 'reaper) 2)
         (= enemy-air-combat-cnt 0)
         (not protoss-early-rush-zealot-first?)
         (not protoss-early-breach-zealot-due?)
         (not eff-req-aa?)
         (not eff-req-det?)
         (not protoss-cloaked-air-crisis?)
         (not enemy-cap-air?)
         (not supply-preempt-now?)))
  (define protoss-unwalled-adept-punish-due?
    (and protoss-unwalled-adept-window?
         (rb? 'cybernetics-core)
         (> (ready-gw#) 0)
         (or (not (hash? open-facility-slots))
             (> open-gw-slots-live 0))
         (not early-nat-exp-window?)
         (not midgame-1base-natural-due?)
         (not late-1base-commit-expand-due?)
         (not pvz-first-zealot-wall-due?)
         (>= gas 25)
         (>= supply-left 2)
         (< protoss-total-adepts-so-far protoss-unwalled-adept-target-cnt)))
  (define zerg-cur-lings (u# 'zergling))
  (define zerg-total-lings-so-far
    (max zerg-cur-lings
         (if (exact-nonnegative-integer? ws-total-zerglings-produced)
             ws-total-zerglings-produced
             0)))
  (define zerg-metabolic-boost-started-or-ready?
    (or (has-upgrade-sym? 'metabolic-boost all-upgs)
        (memq 'metabolic-boost researched-upgrades)
        (memq 'metabolic-boost pending-upgrades)
        (memq 'zergling-movementspeed researched-upgrades)
        (memq 'zergling-movementspeed pending-upgrades)
        (memq 'zerg-ling-metabolic-boost researched-upgrades)
        (memq 'zerg-ling-metabolic-boost pending-upgrades)))
  (define zerg-unwalled-choke-static-def?
    (or (> (enemy-wall-assessment-static-defense-count ws-enemy-wall-assessment) 0)
        (eb? 'photon-cannon)
        (eb? 'bunker)))
  (define zerg-unwalled-punish-eligible?
    (and (eq? race 'Zerg)
         (memq enemy-race '(Protoss Terran))
         ws-enemy-wall-open?
         (not zerg-unwalled-choke-static-def?)
         (>= frame 2688) ;; 2:00
         (<= frame 5712) ;; 4:15
         (>= total-townhalls-incl-pending 2)
         (>= workers 19)
         (not under-attack?)
         (<= enemy-threat-supply 0)
         (not under-early-rush-crisis?)
         (not early-ling-rush-defense-active?)
         (not early-worker-rush-active?)
         (not eff-req-aa?)
         (not eff-req-det?)
         (not zerg-cloaked-air-crisis?)
         (not enemy-cap-air?)
         (not enemy-air-dominant?)
         (not supply-preempt-now?)))
  (define zerg-unwalled-speed-upgrade-due?
    (and zerg-unwalled-punish-eligible?
         (rb? 'spawning-pool)
         (not zerg-metabolic-boost-started-or-ready?)
         (>= gas 75)
         (slot-open? 'spawning-pool)))
  (define zerg-unwalled-speedling-punish-due?
    (and zerg-unwalled-punish-eligible?
         (rb? 'spawning-pool)
         zerg-metabolic-boost-started-or-ready?
         (>= supply-left 1)
         (or (not (hash? open-facility-slots))
             (> open-larva-cnt 0))
         (< zerg-total-lings-so-far 16)))
  (define zerg-unwalled-speedling-pause-drones?
    (and zerg-unwalled-speedling-punish-due?
         (< minerals 450)))
  (define zerg-roach-warren-1-priority-due?
    (and (eq? race 'Zerg)
         (not zerg-unwalled-speedling-punish-due?)
         (not zerg-zvt-skip-rw-when-bn-hydra-ready?)
         (not zerg-zvz-rush-suppress-t15-tech?)
         (not zerg-banshee-suppress-ground-t15-tech?)
         (rb? 'spawning-pool)
         (= (tb# 'roach-warren) 0)
         (or (>= active-bases 3) (= (tb# 'baneling-nest) 0) zerg-2base-rw-allowed-with-bn?)
         (>= workers (if zerg-enemy-early-ranged-harass? 20 24))
         (>= frame 3360)
         (or (>= (u# 'queen) (min 2 active-bases))
             (>= frame 4480)
             zerg-enemy-early-ranged-harass?)
         (or zerg-enemy-early-ranged-harass?
             (and (not under-early-rush-crisis?)
                  (not early-rush-override-active?)))
         (not early-ling-rush-defense-active?)
         (not enemy-air-dominant?)
         (not opp-cap-air-override?)
         (or (>= active-bases 2) (>= frame 4480) zerg-enemy-fast-harass-pressure?)))
  (define zerg-cloak-air-hydraden-due?
    (or zerg-air-hydraden-before-spire?
        (and zerg-cloaked-air-crisis?
             (not zerg-cap-air-spire-due?)
             (not zerg-cap-air-corruptor-priority-due?)
             (not zerg-anti-lib-banshee-spire-due?)
             (not zerg-anti-lib-banshee-corruptor-due?)
             has-lair-or-hive-ready?
             (= (tb# 'hydralisk-den) 0)
             (= (tb# 'spire) 0))))
  (define zerg-cloak-air-aa-unit-sym
    (cond
      [(and (or enemy-cap-air? opp-cap-air-override? enemy-bc-present?)
            (not zerg-corruptor-capped?)
            (spire-ready?))
       'corruptor]
      [(rb? 'hydralisk-den)
       'hydralisk]
      [else 'corruptor]))
  (define zerg-cloak-air-aa-unit-due?
    (and (eq? race 'Zerg)
         (or zerg-cloaked-air-crisis? enemy-cap-air? opp-cap-air-override? enemy-bc-present?)
         (or (not (eq? zerg-cloak-air-aa-unit-sym 'corruptor))
             (not zerg-corruptor-capped?))
         (or (not (eq? zerg-cloak-air-aa-unit-sym 'hydralisk))
             (< (u# 'hydralisk)
                (if zerg-mass-banshee-escalation?
                    zerg-mass-banshee-aa-target
                    (min 16 (max 8 (* 2 (max 1 enemy-real-air-harass-cnt enemy-air-combat-cnt)))))))
         (or (rb? 'hydralisk-den) (rb? 'spire) (rb? 'greater-spire))
         (or (not (hash? open-facility-slots)) (> open-larva-cnt 0))))
  (define zerg-cloak-air-queen-due?
    (and zerg-cloaked-air-crisis? (rb? 'spawning-pool) (< (u# 'queen) desired-queens)))
  (define zerg-no-lair-aa-tech-ready?
    (and (eq? race 'Zerg) (= (rb# 'hydralisk-den) 0) (= (rb# 'spire) 0) (= (rb# 'greater-spire) 0)))
  (define zerg-high-bank-or-larva-overflow?
    (and (eq? race 'Zerg)
         (not under-early-rush-crisis?)
         (or (>= minerals 400)
             (and (hash? open-facility-slots) (>= open-larva-cnt 8)))))
  (define zerg-no-aa-high-bank-combat-fallback?
    (and zerg-no-lair-aa-tech-ready?
         (not under-early-rush-crisis?)
         (or (>= minerals 600)
             (and (>= minerals 400)
                  (hash? open-facility-slots)
                  (>= open-larva-cnt 8)))))
  (define zerg-midgame-gas-army-cnt
    (if (eq? race 'Zerg)
        (u#sum 'roach 'ravager 'hydralisk 'lurker 'baneling 'ultralisk 'mutalisk 'corruptor)
        0))
  (define enemy-terran-marine-cnt (eu# 'marine))
  (define enemy-terran-bio-cnt (+ enemy-terran-marine-cnt (eu# 'marauder)))
  (define zerg-enemy-heavy-bio?
    (and (eq? race 'Zerg)
         (or (>= enemy-terran-marine-cnt 12)
             (>= enemy-terran-bio-cnt 14))
         (not enemy-air-dominated-now?)
         (not opp-cap-air-override?)
         (not enemy-heavy-cap-air?)))
  (define zerg-anti-bio-baneling-target
    (if zerg-enemy-heavy-bio?
        (let ([min-floor (cond
                           [(>= enemy-terran-marine-cnt 24) 18]
                           [(>= enemy-terran-marine-cnt 18) 14]
                           [else 12])])
          (min 24 (max min-floor (inexact->exact (ceiling (* 0.55 enemy-terran-bio-cnt))))))
        0))
  (define zerg-anti-bio-baneling-nest-due?
    (and zerg-enemy-heavy-bio?
         (not zerg-banshee-suppress-ground-t15-tech?)
         (= (tb# 'baneling-nest) 0)
         (rb? 'spawning-pool)
         (>= workers 24)
         (not under-early-rush-crisis?)
         (not zerg-zvz-rush-suppress-t15-tech?)
         (not (and (or under-attack? (> enemy-threat-supply 0))
                   (< minerals 225)
                   (> (+ (rb# 'roach-warren) (rb# 'hydralisk-den)) 0)))))
  (define zerg-anti-bio-baneling-due?
    (and zerg-enemy-heavy-bio?
         (rb? 'baneling-nest)
         (>= (u# 'zergling) 2)
         (< (u# 'baneling) zerg-anti-bio-baneling-target)))
  (define zerg-anti-bio-needs-morph-lings?
    (and zerg-enemy-heavy-bio?
         (rb? 'baneling-nest)
         (< (u# 'baneling) zerg-anti-bio-baneling-target)
         (< (u# 'zergling) (if (>= enemy-terran-marine-cnt 18) 12 8))))
  (define zerg-unwalled-speedling-cap-reached?
    (and (eq? race 'Zerg)
         (memq enemy-race '(Protoss Terran))
         ws-enemy-wall-open?
         (>= frame 2688)
         (<= frame 6048)
         (>= zerg-total-lings-so-far 16)
         (< workers 47)
         (not under-attack?)
         (<= enemy-threat-supply 0)
         (not under-early-rush-crisis?)
         (not early-ling-rush-defense-active?)
         (not early-worker-rush-active?)
         (not zerg-anti-bio-needs-morph-lings?)))
  (define zerg-zvt-heavy-marine-baneling-due?
    (and zerg-anti-bio-baneling-due?
         (>= enemy-terran-marine-cnt 18)
         (not zerg-zvt-banshee-aa-rush?)
         (not zerg-anti-lib-banshee-spire-due?)
         (not zerg-anti-lib-banshee-corruptor-due?)
         (not supply-preempt-now?)))
  (define zerg-zvt-heavy-marine-morph-lings-due?
    (and zerg-anti-bio-needs-morph-lings?
         (>= enemy-terran-marine-cnt 18)
         (not zerg-zvt-banshee-aa-rush?)
         (not zerg-anti-lib-banshee-spire-due?)
         (not zerg-anti-lib-banshee-corruptor-due?)
         (>= gas 25)
         (or (not (hash? open-facility-slots)) (> open-larva-cnt 0))
         (not supply-preempt-now?)))
  (define zerg-midgame-combat-army-supply
    (if (eq? race 'Zerg)
        (+ (* 0.5 (u# 'zergling))
           (* 0.5 (u# 'baneling))
           (* 2.0 (u# 'roach))
           (* 3.0 (u# 'ravager))
           (* 2.0 (u# 'hydralisk))
           (* 3.0 (u# 'lurker))
           (* 2.0 (u# 'mutalisk))
           (* 2.0 (u# 'corruptor))
           (* 6.0 (u# 'ultralisk))
           (* 4.0 (u# 'brood-lord))
           (* 3.0 (u# 'viper))
           (* 2.0 (u# 'infestor))
           (* 3.0 (u# 'swarm-host)))
        0.0))
  (define zerg-midgame-combat-supply-now
    (if (eq? race 'Zerg)
        (max zerg-midgame-combat-army-supply (max 0.0 (- (exact->inexact army-supply) (* 2.0 (u# 'queen)))))
        0.0))
  (define zerg-enemy-confirmed-tiny?
    (and (not under-attack?)
         (< enemy-threat-supply 8.0)
         (<= believed-opp-army-sup 8.0)
         (hash? enemy-u-counts)
         (> (hash-count enemy-u-counts) 0)
         (< (+ enemy-ground-combat-supply (* 2.5 enemy-air-combat-cnt)) 8.0)))
  (define zerg-midgame-army-floor-due?
    (and (eq? race 'Zerg)
         (>= workers 46)
         (>= active-bases 3)
         (< zerg-midgame-combat-supply-now 28.0)
         (not zerg-enemy-confirmed-tiny?)
         (not under-early-rush-crisis?)
         (not enemy-air-dominated-now?)
         (not opp-cap-air-override?)
         (or (rb? 'roach-warren) (rb? 'hydralisk-den) (rb? 'baneling-nest))))
  (define zerg-midgame-floor-defer-hatch4?
    (and zerg-midgame-army-floor-due?
         (>= total-townhalls-incl-pending 3)
         (< army-supply 20)
         (< minerals 600)))
  (define zerg-zvz-midgame-hydraden-due?
    (and (eq? race 'Zerg)
         (eq? enemy-race 'Zerg)
         has-lair-or-hive-ready?
         (= (tb# 'hydralisk-den) 0)
         (not zerg-midgame-army-floor-due?)
         (>= army-supply 20)
         (not keep-spire-aa?)
         (not zerg-cap-air-spire-due?)
         (not zerg-cap-air-corruptor-priority-due?)
         (not under-early-rush-crisis?)
         (not early-rush-override-active?)
         (not supply-preempt-now?)
         (>= workers 38)
         (or (>= frame 7056)
             (and (>= active-bases 3) (>= workers 42)))
         (>= gas 50)))
  (define zerg-defer-infestation-pit-for-hydras?
    (and (eq? race 'Zerg)
         (not enemy-cap-air?)
         (not opp-cap-air-override?)
         (not enemy-heavy-cap-air?)
         (< (+ (eu# 'siege-tank) (eu# 'siege-tank-sieged)) 3)
         (< gas 250)
         (or zerg-zvz-midgame-hydraden-due? (and (rb? 'hydralisk-den) (< (u# 'hydralisk) 8)))))
  (define zerg-tech-ready-ling-cap
    (cond
      [(not (eq? race 'Zerg)) 999]
      [zerg-unwalled-speedling-cap-reached? 16]
      [zerg-unwalled-speedling-punish-due? 16]
      [(or under-early-rush-crisis?
           early-ling-rush-defense-active?
           zvz-early-ling-defense-due?
           zvz-early-ling-wave2-hold?
           zerg-anti-bio-needs-morph-lings?
           (and (or under-attack? (> enemy-threat-supply army-supply))
                (< army-supply (min 20 enemy-threat-supply))
                (< (u# 'zergling) 16)))
       999]
      [(and (or (rb? 'roach-warren) (rb? 'hydralisk-den)) (not zerg-no-aa-high-bank-combat-fallback?))
       (cond
         [(and (>= minerals 400)
               (or (< gas 25)
                   (and (< gas 100)
                        (= (tb# 'lair) 0)
                        (= (tb# 'hive) 0)
                        (or eff-req-aa? eff-req-det? (>= enemy-banshee-cnt 1)
                            keep-spire-aa? enemy-cap-air? enemy-cloaked-threat-active?
                            (>= frame 5376)))))
          (min 16 (max 12 (* 2 zerg-midgame-gas-army-cnt)))]
         [(>= gas 25)
          (min 20 (max 8 (inexact->exact (floor (* 1.5 zerg-midgame-gas-army-cnt)))))]
         [(>= minerals 1000) 36]
         [else (min 24 (max 12 (* 2 zerg-midgame-gas-army-cnt)))])]
      [else 999]))
  (define terran-tvt-protect-tank-over-spec-turret?
    (and (eq? race 'Terran)
         (eq? enemy-race 'Terran)
         (not enemy-explicit-cloaked-threat?)
         (not terran-enemy-banshee-starport-tl?)
         (= enemy-air-combat-cnt 0)
         (rb? 'factory-techlab)
         (< (u# 'siege-tank) 2)))
  (define terran-confirmed-cloak-threat?
    (and (eq? race 'Terran)
         (or (eu? 'dark-templar)
             (eb? 'dark-shrine)
             (>= enemy-banshee-cnt 1)
             terran-enemy-banshee-starport-tl?
             (eu? 'lurker)
             (eb? 'lurker-den))))
  (define terran-confirmed-cloak-ebay-lock?
    (and terran-confirmed-cloak-threat?
         (= (tb# 'engineering-bay) 0)
         (= (tb# 'missile-turret) 0)
         (rb? 'barracks)
         (or terran-enemy-banshee-starport-tl?
             (tb? 'orbital-command)
             (= (+ (hash-ref ready-bldg-counts 'command-center 0)
                   (hash-ref ready-bldg-counts 'command-center-flying 0))
                0))))
  (define terran-turret-low-econ-nonblocking?
    (and (eq? race 'Terran)
         (< minerals 100)
         (or (< workers 18) (< army-supply 6))
         (not (and (>= enemy-banshee-cnt 2) (< (tb# 'missile-turret) 2)))
         (or (>= (tb# 'missile-turret) 1)
             (and (not terran-enemy-banshee-starport-tl?) (= enemy-banshee-cnt 0) (rb? 'orbital-command)))))
  (define terran-cloak-pre-turret1-defer-starport-tank?
    (and terran-cloaked-det-crisis?
         (= (tb# 'missile-turret) 0)
         (or (>= enemy-banshee-cnt 1)
             terran-enemy-banshee-starport-tl?
             terran-confirmed-cloak-threat?)
         (or (= (tb# 'engineering-bay) 0) (rb? 'engineering-bay))))
  (define terran-banshee-marine-aa-urgent?
    (and terran-cloaked-det-crisis?
         (>= enemy-banshee-cnt 1)
         (< (u# 'marine) 8)
         (rb? 'barracks)
         (slot-open? 'barracks)
         (>= supply-left 1)
         (not supply-preempt-now?)))
  (define terran-cloak-turret-target-now
    (cond
      [(>= enemy-banshee-cnt 2)
       (min 4 (max 2 (+ (max 1 active-bases) (if (and (>= enemy-banshee-cnt 4) (= (u# 'raven) 0)) 1 0))))]
      [else
       (min (if terran-enemy-banshee-starport-tl? 3 2) (max 1 active-bases))]))
  (define terran-confirmed-cloak-turret-lock?
    (and terran-confirmed-cloak-threat?
         (not terran-tvt-protect-tank-over-spec-turret?)
         (not terran-turret-low-econ-nonblocking?)
         (rb? 'engineering-bay)
         (< (tb# 'missile-turret) terran-cloak-turret-target-now)))
  (define terran-tvt-turrets-stabilized?
    (and (eq? race 'Terran)
         (eq? enemy-race 'Terran)
         (< enemy-banshee-cnt 3)
         (< enemy-air-combat-cnt 4)
         (not enemy-air-dominated-now?)
         (not enemy-heavy-cap-air?)
         (or (>= (tb# 'missile-turret) 2) (and (>= (tb# 'missile-turret) 1) (>= (u# 'viking-fighter) 1)))
         (or (< enemy-banshee-cnt 2)
             (>= (u# 'viking-fighter) 2)
             (= (rb# 'starport) 0)
             (and (hash? open-facility-slots)
                  (<= open-starport-slots 0)))))
  (define terran-tvt-tank1-with-factl-due?
    (and (eq? race 'Terran)
         (eq? enemy-race 'Terran)
         (rb? 'factory-techlab)
         (= (u# 'siege-tank) 0)
         (>= (tb# 'missile-turret) 1)
         (or (= (rb# 'starport) 0)
             (and (hash? open-facility-slots) (<= open-starport-slots 0))
             (>= gas 200))))
  (define terran-tvt-turrets-tank2-needed?
    (or (and terran-tvt-turrets-stabilized? (< (u# 'siege-tank) 2)) terran-tvt-tank1-with-factl-due?))
  (define terran-det-starport-due?
    (and terran-cloaked-det-crisis?
         (or (>= enemy-banshee-cnt 1) terran-enemy-banshee-starport-tl?)
         (= (tb# 'starport) 0)
         (rb? 'factory)
         (>= (tb# 'missile-turret) 1)))
  (define (terran-confirmed-cloak-defer-prod-sym? nsym)
    (or (and terran-cloak-pre-turret1-defer-starport-tank?
             (memq nsym '(starport siege-tank cyclone factory medivac liberator
                          factory-techlab factory-reactor
                          starport-techlab starport-reactor
                          barracks-techlab barracks-reactor
                          stimpack combat-shield concussive-shells)))
        (and terran-confirmed-cloak-turret-lock?
             (< minerals 225)
             (not (and terran-tvt-turrets-tank2-needed?
                       (>= (tb# 'missile-turret) 2)
                       (memq nsym '(factory-techlab siege-tank))))
             (not (and terran-det-starport-due? (eq? nsym 'starport)))
             (memq nsym '(barracks starport factory siege-tank hellion marauder
                          barracks-reactor barracks-techlab
                          factory-techlab factory-reactor
                          starport-techlab starport-reactor
                          stimpack combat-shield concussive-shells)))
        (and terran-enemy-banshee-starport-tl?
             terran-confirmed-cloak-ebay-lock?
             (< minerals 275)
             (memq nsym '(viking-fighter siege-tank starport barracks factory hellion marauder
                          barracks-reactor barracks-techlab
                          factory-techlab factory-reactor
                          starport-techlab starport-reactor
                          stimpack combat-shield concussive-shells)))
        (and terran-enemy-banshee-starport-tl?
             (rb? 'starport)
             (< (u# 'viking-fighter) 4)
             (or (< gas 150) (< minerals 225))
             (not (and terran-tvt-turrets-tank2-needed?
                       (memq nsym '(factory-techlab siege-tank))))
             (memq nsym '(siege-tank cyclone barracks hellion marauder medivac liberator
                          factory factory-techlab factory-reactor
                          barracks-reactor barracks-techlab
                          starport-techlab starport-reactor
                          stimpack combat-shield concussive-shells)))))
  (define terran-det-ebay-due?
    (and terran-cloaked-det-crisis? (= (tb# 'engineering-bay) 0) (rb? 'barracks)))
  (define terran-det-turret-due?
    (and terran-cloaked-det-crisis?
         (not terran-tvt-protect-tank-over-spec-turret?)
         (rb? 'engineering-bay)
         (< (tb# 'missile-turret) (max terran-cloak-turret-target-now (min 3 (max 1 active-bases))))))
  (define terran-enemy-air-tech-scouted?
    (or (eb? 'stargate)
        (eb? 'fleet-beacon)
        (eb? 'spire)
        (eb? 'greater-spire)
        (eb? 'starport)
        (eb? 'starport-techlab)
        (eb? 'fusion-core)))
  (define terran-viking-justified?
    (or (>= enemy-air-combat-cnt 1)
        l85-tvp-proxy-viking-due?
        (eq? enemy-race 'Terran)
        terran-enemy-air-tech-scouted?
        (eu? 'colossus)
        (eb? 'robotics-bay)
        enemy-cap-air?
        opp-cap-air-override?
        terran-enemy-banshee-starport-tl?
        enemy-swarm-host-active?
        (and eff-req-aa?
             (= (hash-count enemy-u-counts) 0)
             (= (hash-count enemy-b-counts) 0))))
  (define terran-zero-air-suppress-viking?
    (and (eq? race 'Terran)
         (not terran-viking-justified?)))
  (define terran-tvt-mech-or-viking-seen?
    (and (eq? enemy-race 'Terran)
         (or (>= (eu# 'siege-tank) 1)
             (>= (eu# 'siege-tank-sieged) 1)
             (>= (eb# 'factory) 1)
             (>= (eu# 'viking-fighter) 1))))
  (define terran-viking-no-air-combat-cap?
    (and (eq? race 'Terran)
         (= enemy-air-combat-cnt 0)
         (= (eu# 'colossus) 0)
         (= (eb# 'robotics-bay) 0)
         (not terran-tvt-mech-or-viking-seen?)
         (not enemy-cap-air?)
         (not opp-cap-air-override?)
         (not terran-enemy-banshee-starport-tl?)
         (not enemy-swarm-host-active?)
         (not l85-tvp-proxy-viking-due?)))
  (define terran-viking-unscouted-tvt?
    (and (eq? enemy-race 'Terran)
         (or (not (hash? enemy-u-counts)) (= (hash-count enemy-u-counts) 0))
         (or (not (hash? enemy-b-counts)) (= (hash-count enemy-b-counts) 0))))
  (define terran-viking-medivac-only-capped?
    (and terran-viking-no-air-combat-cap?
         (>= (u# 'viking-fighter) (if terran-viking-unscouted-tvt? 1 0))))
  (define terran-viking-obs-air-or-colossus (+ enemy-air-combat-cnt (eu# 'colossus)))
  (define terran-viking-mass-air-unlock?
    (or enemy-cap-air? opp-cap-air-override? (>= enemy-air-combat-cnt 8) (>= (eu# 'colossus) 3)))
  (define terran-tvt-healthy-tank-vision?
    (and (eq? race 'Terran)
         (eq? enemy-race 'Terran)
         (>= enemy-siege-tank-cnt 3)
         (>= (u# 'siege-tank) 5)
         (>= (u# 'medivac) 3)
         (>= army-supply 48)
         (>= (exact->inexact army-supply) (* 1.25 (exact->inexact enemy-threat-supply)))))
  (define terran-viking-hard-cap
    (cond
      [terran-viking-no-air-combat-cap?
       (if terran-viking-unscouted-tvt? 1 0)]
      [terran-viking-mass-air-unlock?
       (min 24 (max 10 (inexact->exact
                        (ceiling (max (* 1.5 enemy-air-combat-cnt) (* 3 (eu# 'colossus)) (if enemy-cap-air? 20.0 0.0))))))]
      [else
       (min 8 (max (if terran-tvt-healthy-tank-vision? 6 4)
                   (inexact->exact (ceiling (* 1.25 terran-viking-obs-air-or-colossus)))
                   (if (>= enemy-banshee-cnt 2) (* 2 enemy-banshee-cnt) 0)
                   (if enemy-swarm-host-active? (min 6 enemy-swarm-host-cnt) 0)
                   (* 3 (eu# 'colossus))))]))
  (define terran-viking-ratio-capped?
    (and (eq? race 'Terran) (>= (u# 'viking-fighter) terran-viking-hard-cap)))
  (define terran-det-viking-due?
    (and (eq? race 'Terran)
         (or (>= enemy-banshee-cnt 1)
             terran-enemy-banshee-starport-tl?
             (>= enemy-air-combat-cnt 3)
             (and terran-cloaked-det-crisis?
                  eff-req-aa?
                  (= (hash-count enemy-u-counts) 0)))
         terran-viking-justified?
         (or eff-req-aa? (>= enemy-banshee-cnt 1) (>= enemy-air-combat-cnt 3) terran-enemy-banshee-starport-tl?)
         (rb? 'starport)
         (or (not (hash? open-facility-slots)) (> open-starport-slots 0))
         (< (u# 'viking-fighter)
            (min terran-viking-hard-cap
                 (min 12 (max 6 (+ 2 (max (if (>= enemy-banshee-cnt 2)
                                              (* 2 enemy-banshee-cnt)
                                              enemy-banshee-cnt)
                                          enemy-air-combat-cnt))))))))
  (define terran-banshee-sptl-due?
    (and (eq? race 'Terran)
         (>= enemy-banshee-cnt 3)
         (= (u# 'raven) 0)
         (>= (u# 'viking-fighter) 4)
         (rb? 'starport)
         (= (tb# 'starport-techlab) 0)
         (not (facility-addon-slot-occupied? 'starport-techlab ready-bldg-counts total-bldg-counts #:min-ready-floor 1))
         (not supply-preempt-now?)))
  (define terran-banshee-raven-due?
    (and (eq? race 'Terran)
         (>= enemy-banshee-cnt 3)
         (= (u# 'raven) 0)
         (>= (u# 'viking-fighter) 2)
         (rb? 'starport)
         (rb? 'starport-techlab)
         (or (not (hash? open-facility-slots)) (> open-starport-slots 0))
         (>= supply-left 2)
         (not supply-preempt-now?)))
  (define protoss-1base-near-nat-defer-spec-det?
    (and (eq? race 'Protoss)
         (= active-bases 1)
         (<= total-townhalls-incl-pending 1)
         (>= minerals 300)
         (= (eu# 'dark-templar) 0)
         (= (eb# 'dark-shrine) 0)
         (= (eu# 'banshee) 0)
         (= (eu# 'lurker) 0)
         (= (eu# 'lurker-burrowed) 0)
         (<= enemy-threat-supply army-supply)))
  (define protoss-confirmed-dt-shrine-threat?
    (and (eq? race 'Protoss) (or (eu? 'dark-templar) (eb? 'dark-shrine))))
  (define protoss-dt-shrine-prism-threat?
    (and (eq? race 'Protoss)
         (or protoss-confirmed-dt-shrine-threat?
             (and (eq? enemy-race 'Protoss) (or (eu? 'warp-prism) (eu? 'warp-prism-phasing))))))
  (define (protoss-dt-greedy-tech-deferred-sym? nsym)
    (and (or (and protoss-confirmed-dt-shrine-threat? (or (= (u# 'observer) 0) (= (tb# 'photon-cannon) 0)))
             (and protoss-dt-shrine-prism-threat? (= (u# 'observer) 0)))
         (or (memq nsym '(twilight-council templar-archive dark-shrine robotics-bay
                          stargate fleet-beacon charge blink colossus disruptor))
             (and (eq? nsym 'immortal) (= (u# 'observer) 0))
             (and (eq? nsym 'nexus)
                  (>= total-townhalls-incl-pending 2)))))
  (define protoss-anti-muta-battery-due?
    (and protoss-anti-muta-escalation?
         (rb? 'cybernetics-core)
         (< (tb# 'shield-battery) (min 3 (max 1 active-bases)))
         (not supply-preempt-now?)))
  (define protoss-det-forge-due?
    (and (eq? race 'Protoss)
         (not protoss-1base-near-nat-defer-spec-det?)
         (= (tb# 'forge) 0)
         (rb? 'gateway)
         (or (and enemy-cloaked-threat-active? (= (tb# 'robotics-facility) 0))
             (and protoss-confirmed-dt-shrine-threat?
                  (= (tb# 'photon-cannon) 0)
                  (or (= (tb# 'robotics-facility) 0) (u? 'observer) (< gas 75))))))
  (define protoss-det-cannon-due?
    (and (eq? race 'Protoss)
         (or enemy-cloaked-threat-active?
             protoss-confirmed-dt-shrine-threat?
             (and protoss-dt-shrine-prism-threat? (rb? 'forge)))
         (rb? 'forge)
         (< (tb# 'photon-cannon) (min 3 (max 1 active-bases)))))
  (define protoss-anti-dt-or-prism-obs1-urgent?
    (and (eq? race 'Protoss)
         (= (u# 'observer) 0)
         (or enemy-cloaked-threat-active?
             protoss-dt-shrine-prism-threat?)))
  (define (emergency-cloak-det-boost-info nsym)
    (and (or enemy-cloaked-threat-active?
             protoss-anti-dt-or-prism-obs1-urgent?
             protoss-confirmed-dt-shrine-threat?
             terran-enemy-banshee-starport-tl?
             zerg-zvt-banshee-aa-rush?
             zerg-zvt-late-lair-emergency-spore-due?
             (and (eq? race 'Zerg) (>= enemy-banshee-cnt 1)))
         (case race
           [(Protoss)
            (let ([obs-cnt (u# 'observer)]
                  [cannon-cnt (tb# 'photon-cannon)]
                  [robo-cnt (tb# 'robotics-facility)]
                  [ready-robo-cnt (rb# 'robotics-facility)]
                  [forge-cnt (tb# 'forge)]
                  [ready-forge-cnt (rb# 'forge)]
                  [cannon-tgt (if (or under-attack? (> enemy-threat-supply 0))
                                  (min 2 (max 1 active-bases))
                                  1)])
              (cond
                [(= obs-cnt 0)
                 (case nsym
                   [(observer)
                    (and (> ready-robo-cnt 0)
                         (or (not (hash? open-facility-slots)) (> open-robo-slots 0))
                         (cons 1240.0 #t))]
                   [(photon-cannon)
                    (and (or enemy-cloaked-threat-active? protoss-confirmed-dt-shrine-threat?)
                         (> ready-forge-cnt 0)
                         (rb? 'pylon)
                         (< cannon-cnt cannon-tgt)
                         (cons 1200.0 #t))]
                   [(robotics-facility)
                    (and (= robo-cnt 0)
                         (= cannon-cnt 0)
                         (or (>= gas 60) (> forge-cnt 0))
                         (rb? 'cybernetics-core)
                         (not protoss-1base-near-nat-defer-spec-det?)
                         (cons 1185.0 #t))]
                   [(forge)
                    (and (or enemy-cloaked-threat-active? protoss-confirmed-dt-shrine-threat?)
                         (= forge-cnt 0)
                         (= cannon-cnt 0)
                         (not protoss-1base-near-nat-defer-spec-det?)
                         (rb? 'gateway)
                         (or (and (= robo-cnt 0) (< gas 60))
                             (and (= ready-robo-cnt 0)
                                  (or under-attack? (> enemy-threat-supply 0) protoss-confirmed-dt-shrine-threat?)))
                         (cons (if (< gas 60) 1190.0 1160.0) #t))]
                   [else #f])]
                [(and protoss-confirmed-dt-shrine-threat? (= cannon-cnt 0))
                 (case nsym
                   [(photon-cannon)
                    (and (> ready-forge-cnt 0)
                         (rb? 'pylon)
                         (cons 885.0 (>= minerals 150)))]
                   [(forge)
                    (and (= forge-cnt 0)
                         (not protoss-1base-near-nat-defer-spec-det?)
                         (rb? 'gateway)
                         (cons 875.0 (>= minerals 150)))]
                   [else #f])]
                [else #f]))]
           [(Zerg)
            (let ([overseer-cnt (u# 'overseer)]
                  [spore-cnt (tb# 'spore-crawler)]
                  [lair-cnt (tb# 'lair)]
                  [hive-cnt (tb# 'hive)]
                  [spore-tgt (cond
                               [zerg-mass-banshee-escalation? (min 5 (max 2 active-bases))]
                               [zerg-anti-muta-escalation? (min 4 (max 1 active-bases))]
                               [else (min 2 (max 1 active-bases))])])
              (cond
                [(and (eq? nsym 'spore-crawler)
                      (or (= overseer-cnt 0)
                          zerg-zvt-banshee-aa-rush?
                          zerg-anti-muta-escalation?
                          zerg-zvt-late-lair-emergency-spore-due?
                          (>= enemy-banshee-cnt 1))
                      (rb? 'spawning-pool)
                      (< spore-cnt (if zerg-zvt-late-lair-emergency-spore-due? (max 1 spore-tgt) spore-tgt)))
                 (cons (if (and zerg-banshee-spore-floor-needed?
                                (or has-lair-or-hive-ready?
                                    (> lair-cnt 0)
                                    (< gas 100)))
                           1640.0
                           1190.0)
                       #t)]
                [(< overseer-cnt 2)
                 (case nsym
                   [(overseer)
                    (and (not zerg-tight-supply-block-preempt?)
                         has-lair-or-hive-ready?
                         (or (= overseer-cnt 0) zerg-confirmed-cloak-for-ov2?)
                         (not zerg-defer-ov2-for-aa?)
                         (> (morph-source-unit-count unit-counts 'overlord) 0)
                         (cons (if (= overseer-cnt 0) 1240.0 1030.0) #t))]
                   [(lair)
                    (and zerg-townhall-morph-slot-open?
                         (= overseer-cnt 0)
                         (= lair-cnt 0)
                         (= hive-cnt 0)
                         (rb? 'spawning-pool)
                         (rb? 'hatchery)
                         (cons (if (>= gas 100) 1210.0 1165.0) #t))] ; physics: Lair 100G cost
                   [else #f])]
                [else #f]))]
           [(Terran)
            (let* ([raven-cnt (u# 'raven)]
                   [turret-cnt (tb# 'missile-turret)]
                   [oc-cnt (tb# 'orbital-command)]
                   [ready-cc-cnt (+ (hash-ref ready-bldg-counts 'command-center 0)
                                    (hash-ref ready-bldg-counts 'command-center-flying 0))]
                   [ebay-cnt (tb# 'engineering-bay)]
                   [ready-ebay-cnt (rb# 'engineering-bay)]
                   [turret-tgt (if (or terran-confirmed-cloak-threat?
                                       (= oc-cnt 0)
                                       under-attack?
                                       (> enemy-threat-supply 0))
                                   terran-cloak-turret-target-now
                                   1)])
              (cond
                [(and terran-confirmed-cloak-threat?
                      (eq? nsym 'missile-turret)
                      (not terran-tvt-protect-tank-over-spec-turret?)
                      (> ready-ebay-cnt 0)
                      (< turret-cnt turret-tgt))
                 (cons 1260.0 (not terran-turret-low-econ-nonblocking?))]
                [(and terran-confirmed-cloak-ebay-lock?
                      (eq? nsym 'engineering-bay))
                 (cons 1255.0 #t)]
                [(= raven-cnt 0)
                 (case nsym
                   [(raven)
                    (and (= turret-cnt 0)
                         (rb? 'starport)
                         (rb? 'starport-techlab)
                         (or (not (hash? open-facility-slots)) (> open-starport-slots 0))
                         (cons (if (>= gas 150) 1230.0 1165.0) #t))]
                   [(missile-turret)
                    (and (not terran-tvt-protect-tank-over-spec-turret?)
                         (> ready-ebay-cnt 0)
                         (< turret-cnt turret-tgt)
                         (cons 1200.0 (not terran-turret-low-econ-nonblocking?)))]
                   [(orbital-command)
                    (and (= oc-cnt 0) (= turret-cnt 0) (> ready-cc-cnt 0) (rb? 'barracks) (cons 1185.0 #t))]
                   [(engineering-bay)
                    (and (= ebay-cnt 0) (= turret-cnt 0) (rb? 'barracks) (cons 1175.0 #t))]
                   [else #f])]
                [else #f]))]
           [else #f])))
  (define terran-suppress-rax2-before-depot2?
    (and (eq? race 'Terran)
         (= terran-total-depots 1)
         (>= (tb# 'barracks) 1)
         (not terran-early-rush-hold?)
         (not early-ling-rush-defense-active?)
         (not early-worker-rush-active?)
         (not under-early-rush-crisis?)))
  (define terran-tvz-wall-depot2-due?
    (and terran-suppress-rax2-before-depot2?
         (eq? enemy-race 'Zerg)
         (>= supply-used 16)
         (< minerals 400)))
  (define terran-depot2-before-rax2?
    (and terran-suppress-rax2-before-depot2?
         (or terran-tvz-wall-depot2-due?
             (and (or (>= total-townhalls-incl-pending 2)
                      (<= supply-left 1))
                  (or (<= supply-left 5) (>= supply-used 19))))))
  (define terran-bunker-cap
    (let ([m-cnt (u# 'marine)]
          [bio-cnt (+ (u# 'marine) (u# 'marauder))])
      (cond
        [(< frame 5376)
         (if (and under-attack? (>= bio-cnt 6)) 2 1)]
        [(and terran-early-ground-rush-survival-due? (>= m-cnt 4)) 2]
        [(and early-ling-rush-defense-active? (>= m-cnt 4) (>= minerals 250)) 2]
        [(and early-proxy-marauder-rush-active? under-attack? (>= bio-cnt 6)) 2]
        [(and under-attack? (>= bio-cnt 4) (> enemy-threat-supply (* 1.25 (max 4 army-supply)))) 2]
        [else 1])))
  (define terran-missile-turret-cap
    (if (or terran-cloaked-det-crisis? eff-req-det? requires-detection?
            enemy-cloaked-threat-active? enemy-cap-air? enemy-air-dominant?
            eff-req-aa? (> enemy-air-combat-cnt 0))
        (min 3 (max 2 active-bases))
        1))
  (define terran-1base-nat-cc-lock?
    (and (eq? race 'Terran)
         (not cheese-opening-lock?)
         (= active-bases 1)
         (<= total-townhalls-incl-pending 1)
         (or (>= frame 1800) terran-tvz-post-wall-nat-ready?)
         (>= minerals (if (or terran-tvz-post-wall-nat-ready?
                              (tb? 'orbital-command)
                              (>= frame 2240))
                          150
                          200))
         (>= (tb# 'barracks) 1)
         (not terran-1base-cc-lock-broken?)
         (not terran-early-reaper2-defer-oc-cc?)
         (not (and terran-anti-mass-reaper-active? (< minerals 600) ; physics: hold 2nd CC only under attack or <8 army supply or 0 bunkers
                   (or under-attack? (< army-supply 8) (= (tb# 'bunker) 0))))
         (not terran-tvt-1base-tank-core-due?)
         (not (and l85-terran-ground-static-proxy? (< (u# 'siege-tank) 2)))
         (not under-attack?)
         (not under-early-rush-crisis?)
         (not early-ling-rush-defense-active?)
         (not (and terran-pure-ling-flood-reactor-mode?
                   (or (tb? 'factory) (>= enemy-zergling-cnt 8) (not terran-tvz-sealed-wall-holds-light-lings?))))
         (not early-cheese-flood-active?)
         (not early-proxy-marauder-rush-active?)
         (not terran-early-rush-hold?)
         (not early-enemy-real-combat-arrived?)
         (not active-1base-t3-rush-pending?)
         (not terran-tvz-wall-depot2-due?)
         (not (and tvz-early-wall-marine-before-cc-escrow? (< minerals 400)))
         (<= enemy-threat-supply (if terran-tvz-sealed-wall-holds-light-lings? 3.0 2.0))))
  (define protoss-first-gateway-due?
    (and (eq? race 'Protoss)
         (not cheese-opening-lock?)
         (= (tb# 'gateway) 0)
         (rb? 'pylon)
         (>= workers 16)))
  (define terran-maxed-suppress-extra-prod?
    (and (eq? race 'Terran)
         (>= supply-used 194)))
  (define terran-tvt-rax-cap-for-tanks?
    (and (eq? race 'Terran)
         (eq? enemy-race 'Terran)
         (not enemy-air-dominated-now?)
         (< (u# 'siege-tank) 2)
         (< (tb# 'factory) 2)
         (< minerals 500)))
  (define terran-2base-rax4-capped?
    (and (eq? race 'Terran)
         (<= active-bases 2)
         (<= total-townhalls-incl-pending 2)
         (>= (tb# 'barracks) 4)
         (< minerals 800)))
  (define terran-rax-hard-cap-reached?
    (or (and (eq? race 'Terran)
             (>= (tb# 'barracks) 8)
             (< minerals 1000))
        terran-2base-rax4-capped?))
  (define terran-ebay-cap
    (if (>= active-bases 3) 2 1))
  (define terran-ebay-capped?
    (and (eq? race 'Terran) (>= (max (tb# 'engineering-bay) (rb# 'engineering-bay)) terran-ebay-cap)))
  (define terran-tvt-medivac-tank4-capped?
    (and (eq? race 'Terran) (eq? enemy-race 'Terran) (< (u# 'siege-tank) 4) (>= (u# 'medivac) 2)))
  (define protoss-cyber-core-cap
    (if (and (eq? race 'Protoss)
             (>= active-bases 3)
             (or enemy-cap-air? enemy-heavy-cap-air?)
             (tb? 'stargate)
             (>= minerals 400))
        2
        1))
  (define protoss-cyber-core-capped?
    (and (eq? race 'Protoss)
         (>= (max (tb# 'cybernetics-core) (rb# 'cybernetics-core)) protoss-cyber-core-cap)))
  (define (pvp-nat-deferred-bldg-sym? nsym)
    (and pvp-nat-defer-gate3-cannon2?
         (not (emergency-cloak-det-boost-info nsym))
         (or (and (eq? nsym 'gateway) (>= (tb# 'gateway) 2))
             (and (eq? nsym 'photon-cannon) (>= (tb# 'photon-cannon) 1))
             (eq? nsym 'twilight-council)
             (and pvp-early-nat-nexus-due?
                  (< minerals 525)
                  (or (and (< frame 5376)
                           (not protoss-anti-dt-or-prism-obs1-urgent?)
                           (memq nsym '(robotics-facility stargate)))
                      (and (eq? nsym 'zealot) (>= (u# 'zealot) 2))
                      (eq? nsym 'sentry)
                      (and (eq? nsym 'shield-battery)
                           (not under-attack?)
                           (<= enemy-threat-supply 0))))
             (and (eq? nsym 'forge)
                  (not enemy-cloaked-threat-active?)
                  (not requires-detection?)
                  (not eff-req-det?)))))
  (define terran-tvp-widow-mine-cap
    (if (or (< frame 6720) (< active-bases 3)) 2 3))
  (define terran-tvp-widow-mine-capped?
    (and (eq? race 'Terran) (eq? enemy-race 'Protoss) (>= (u# 'widow-mine) terran-tvp-widow-mine-cap)))
  (define terran-tvp-block-2nd-factory?
    (and (eq? race 'Terran)
         (eq? enemy-race 'Protoss)
         (>= (tb# 'factory) 1)
         (or (= (tb# 'starport) 0) (< total-townhalls-incl-pending 2))
         (not (and (>= minerals 600) (>= gas 300)))))
  (define terran-block-extra-factory-before-techlab1?
    (and (eq? race 'Terran)
         (>= (tb# 'factory) 1)
         (= (tb# 'factory-techlab) 0)
         (not terran-early-ground-rush-survival-due?)
         (not (and (>= minerals 600) (>= gas 300)))))
  (define terran-2nd-factory-due?
    (and (eq? race 'Terran)
         (not terran-maxed-suppress-extra-prod?)
         (not terran-tvp-block-2nd-factory?)
         (not terran-block-extra-factory-before-techlab1?)
         (not terran-early-tvt-mass-reaper-defer-tech?)
         (not terran-cloak-pre-turret1-defer-starport-tank?)
         (>= desired-factories 2)
         (= (tb# 'factory) 1)
         (rb? 'factory-techlab)
         ;; Never steal minerals/gas from Factory #1 before Tank #1 (unless >=2 enemy Tanks or 300M/225G)!
         (or (not (hash? open-facility-slots))
             (<= (hash-ref open-facility-slots 'factory 0) 0)
             (and (or (eq? enemy-race 'Terran) (>= enemy-siege-tank-cnt 2))
                  (or (>= (u# 'siege-tank) 1) (>= enemy-siege-tank-cnt 2)))
             (and (>= minerals 300) (>= gas 225)))
         (>= gas (if (or (eq? enemy-race 'Terran) (>= enemy-siege-tank-cnt 2)) 100 150))
         (or (not (eq? enemy-race 'Terran))
             (>= minerals 100))
         (not under-early-rush-crisis?)
         (not terran-early-rush-hold?)
         (not early-ling-rush-defense-active?)
         (not early-proxy-marauder-rush-active?)
         (not terran-cloaked-det-crisis?)
         (not enemy-cap-air?)
         (not enemy-air-dominated-now?)))
  (define terran-tvt-factl-target
    (if (and (eq? race 'Terran)
             (or (eq? enemy-race 'Terran) (>= enemy-siege-tank-cnt 2)))
        (min 3 (max desired-factories (rb# 'factory)))
        desired-factories))
  (define terran-tvp-anti-stalker-tank-due?
    (and (eq? race 'Terran)
         (eq? enemy-race 'Protoss)
         (or (>= (eu# 'stalker) 4) (and (>= (eu# 'stalker) 2) (eb? 'twilight-council)))
         (not early-worker-rush-active?)
         (not terran-confirmed-cloak-turret-lock?)
         (not enemy-air-dominated-now?)))
  (define terran-tvp-anti-stalker-tank-train-due?
    (and terran-tvp-anti-stalker-tank-due?
         (rb? 'factory-techlab)
         (slot-open? 'factory)
         (< (u# 'siege-tank) 3)
         (not (and (rb? 'starport)
                   (< (u# 'medivac) 2)
                   (>= (+ (u# 'marine) (u# 'marauder)) 6)
                   (< minerals 150)))
         (not supply-preempt-now?)))
  (define terran-mass-reaper-hold-bare-fac?
    (and terran-anti-mass-reaper-active?
         (<= (rb# 'factory) 1) ; physics: lone ready Factory cannot build TechLab and Hellion simultaneously
         (or (< gas 50) (< (u# 'hellion) 2)))) ; physics: TechLab(25G)+25G buffer (mines 90G during 18s build) and >=2 Hellions
  (define terran-factory-techlab-due?
    (and (eq? race 'Terran)
         (not terran-early-tvt-mass-reaper-defer-tech?)
         (not terran-mass-reaper-hold-bare-fac?)
         (not terran-pure-ling-flood-reactor-mode?)
         (rb? 'factory)
         (< (tb# 'factory-techlab) (min terran-tvt-factl-target (rb# 'factory)))
         (not (facility-addon-slot-occupied? 'factory-techlab ready-bldg-counts total-bldg-counts #:min-ready-floor 1))
         (or early-proxy-marauder-rush-active?
             (and terran-tvp-anti-stalker-tank-due? (>= workers 16))
             (and (eq? enemy-race 'Terran)
                  (= (tb# 'factory-techlab) 0)
                  (not early-worker-rush-active?)
                  (not terran-early-ground-rush-survival-due?))
             (and (or (eq? enemy-race 'Terran) (>= workers 22))
                  (not under-early-rush-crisis?)
                  (not terran-early-rush-hold?)))))
  (define terran-tvt-factl-priority-due?
    (and terran-factory-techlab-due?
         (eq? enemy-race 'Terran)
         (not enemy-air-dominated-now?) (not terran-early-ground-rush-survival-due?)
         (not terran-early-tvt-mass-reaper-defer-tech?) (not terran-mass-reaper-hold-bare-fac?)
         (not early-proxy-marauder-rush-active?)
         (or (and (not under-attack?)
                  (<= enemy-threat-supply army-supply))
             (and (= (tb# 'factory-techlab) 0)
                  (not terran-1base-nat-cc-lock?)
                  (not early-worker-rush-active?)
                  (>= gas 25)))))
  (define terran-first-factl-priority-due?
    (and terran-factory-techlab-due?
         (= (tb# 'factory-techlab) 0)
         (not terran-tvt-factl-priority-due?) (not terran-1base-nat-cc-lock?)
         (not terran-early-ground-rush-survival-due?) (not terran-pure-ling-flood-reactor-mode?)
         (not terran-cloaked-det-crisis?) (not terran-confirmed-cloak-turret-lock?)
         (not enemy-air-dominated-now?) (not supply-preempt-now?)
         (>= gas 25)))
  (define (terran-defer-extra-rax-tl-for-factl1? nsym)
    (and (or terran-first-factl-priority-due? terran-tvt-factl-priority-due?)
         (eq? nsym 'barracks-techlab)
         (>= (tb# 'barracks-techlab) 1)))
  (define terran-tvt-block-widow-mine?
    (and (eq? race 'Terran)
         (or (and (eq? enemy-race 'Terran)
                  (or (= (tb# 'factory-techlab) 0) terran-factory-techlab-due? (< (u# 'siege-tank) 4)))
             (and terran-tvp-anti-stalker-tank-due? (or (= (tb# 'factory-techlab) 0) (< (u# 'siege-tank) 3))))))
  (define terran-tvt-no-hellion-wm?
    (and (eq? race 'Terran)
         (not terran-pure-ling-flood-reactor-mode?)
         (not terran-anti-mass-reaper-active?)
         (or (and (not terran-early-ground-rush-survival-due?)
                  (or (and (eq? enemy-race 'Terran) (or terran-factory-techlab-due? (< (u# 'siege-tank) 4)))
                      (and terran-tvp-anti-stalker-tank-due? (or (= (tb# 'factory-techlab) 0) (< (u# 'siege-tank) 3)))
                      (and terran-factory-techlab-due? (<= (rb# 'factory) 1) (< (eu# 'zergling) 16))))
             (and (eq? enemy-race 'Terran)
                  (= (tb# 'factory-techlab) 0)
                  (>= (u# 'hellion) 1)
                  (< enemy-reaper-cnt 3)))))
  (define terran-interference-matrix-due?
    (and (eq? race 'Terran)
         (>= (u# 'raven) 1)
         (rb? 'starport-techlab)
         (slot-open? 'starport-techlab)
         (not (step-already-satisfied? 'interference-matrix))
         (not supply-preempt-now?)
         (not zero-townhall-rebuild-due?)
         (not early-worker-rush-active?)
         (not terran-early-ground-rush-survival-due?)
         (>= gas 50)))
  (define terran-siege-tank-core-due?
    (and (eq? race 'Terran)
         (not terran-early-ground-rush-survival-due?)
         (not terran-pure-ling-flood-reactor-mode?)
         (not enemy-air-dominated-now?)
         (rb? 'factory-techlab)
         (or early-proxy-marauder-rush-active?
             (not terran-early-rush-hold?))
         ;; Preserve #5122349 Medivac #1 priority for Bio in TvP/TvZ (>=6 bio, open ready Starport, 0 Medivacs, <225G),
         ;; NEVER starving TvT core Siege Tanks (<4) or firing when Starport slot is busy!
         (not (and (not early-proxy-marauder-rush-active?)
                   (not (and (eq? enemy-race 'Terran) (< (u# 'siege-tank) 4)))
                   (rb? 'starport)
                   (or (not (hash? open-facility-slots))
                       (> open-starport-slots 0))
                   (= (u# 'medivac) 0)
                   (>= (+ (u# 'marine) (u# 'marauder)) 6)
                   (< gas 225)))
         (< (u# 'siege-tank) (if (>= active-bases 2) 8 3))))
  (define protoss-phoenix-cnt (if (eq? race 'Protoss) (u# 'phoenix) 0))
  (define protoss-ground-hitting-combat-supply
    (if (eq? race 'Protoss)
        (+ (* 2 (u# 'zealot))
           (* 2 (u# 'stalker))
           (* 2 (u# 'adept))
           (* 2 (u# 'sentry))
           (* 2 (u# 'dark-templar))
           (* 2 (u# 'high-templar))
           (* 4 (u# 'immortal))
           (* 4 (u# 'archon))
           (* 4 (u# 'void-ray))
           (* 3 (u# 'oracle))
           (* 6 (u# 'carrier))
           (* 5 (u# 'tempest))
           (* 6 (u# 'colossus))
           (* 3 (u# 'disruptor)))
        0))
  (define protoss-phoenix-closure-needed?
    (and (eq? race 'Protoss)
         (>= protoss-phoenix-cnt 6)
         (or (< protoss-ground-hitting-combat-supply 10)
             (and (>= frame 12096) (>= minerals 800)))))
  (define protoss-pvp-mass-stalker-no-air?
    (and (eq? race 'Protoss)
         (eq? enemy-race 'Protoss)
         (>= (eu# 'stalker) 15)
         (= enemy-air-combat-cnt 0)
         (= (eb# 'stargate) 0)
         (= (eb# 'fleet-beacon) 0)))
  (define protoss-phoenix-cap
    (cond
      [(or enemy-heavy-cap-air?
           enemy-cap-air?
           (> (+ (eu# 'tempest) (eu# 'carrier) (eu# 'battlecruiser) (eu# 'mothership) (eb# 'fleet-beacon)) 0))
       0]
      [protoss-pvp-mass-stalker-no-air? 2]
      [(and (eq? enemy-race 'Terran)
            (>= enemy-siege-tank-cnt 4)
            (< enemy-banshee-cnt 3))
       2]
      [(and (eq? enemy-race 'Terran)
            (< enemy-banshee-cnt 4)
            (>= enemy-ground-combat-supply 10))
       4]
      [protoss-phoenix-closure-needed? 6]
      [(>= enemy-air-combat-cnt 12) 12]
      [else 8]))
  (define protoss-phoenix-capped?
    (and (eq? race 'Protoss)
         (>= protoss-phoenix-cnt protoss-phoenix-cap)))
  (define (protoss-phoenix-closure-finisher-u nsym)
    (and protoss-phoenix-closure-needed?
         (case nsym
           [(tempest)
            (and (rb? 'stargate)
                 (rb? 'fleet-beacon)
                 (or (not (hash? open-facility-slots)) (> open-stargate-slots 0))
                 910.0)]
           [(void-ray)
            (and (rb? 'stargate) (or (not (hash? open-facility-slots)) (> open-stargate-slots 0)) 900.0)]
           [(immortal)
            (and (rb? 'robotics-facility) (or (not (hash? open-facility-slots)) (> open-robo-slots 0)) 890.0)]
           [(stalker)
            (and (rb? 'cybernetics-core) (or (not (hash? open-facility-slots)) (> open-gw-slots-live 0)) 880.0)]
           [(zealot)
            (and (> ready-protoss-gateways 0)
                 (or (not (hash? open-facility-slots)) (> open-gw-slots-live 0))
                 850.0)]
           [else #f])))
  (define protoss-heavy-armored-ground-immortal-needed?
    (and (eq? race 'Protoss)
         (not enemy-heavy-cap-air?)
         (rb? 'robotics-facility)
         (or (not (hash? open-facility-slots)) (> open-robo-slots 0))
         (>= (+ (eu# 'siege-tank) (eu# 'siege-tank-sieged)) 2)
         (>= (u# 'stalker) 6)
         (or (not (eq? enemy-race 'Terran)) (>= (u# 'observer) 1))
         (< (u# 'immortal) 4)))
  (define protoss-robo-immortal-due?
    (and (eq? race 'Protoss)
         (not protoss-anti-dt-or-prism-obs1-urgent?)
         (rb? 'robotics-facility)
         (or (not (hash? open-facility-slots)) (> open-robo-slots 0))
         (or protoss-phoenix-closure-needed?
             protoss-heavy-armored-ground-immortal-needed?
             (and (not enemy-air-dominant?)
                  (not protoss-cloaked-air-crisis?)))
         (or protoss-phoenix-closure-needed?
             protoss-heavy-armored-ground-immortal-needed?
             (eq? enemy-race 'Protoss)
             (> (eu#sum 'stalker 'immortal 'roach 'marauder 'siege-tank) 0)
             (< (u# 'immortal) 3))
         (< (u# 'immortal)
            (if (eq? enemy-race 'Protoss)
                (if (>= active-bases 3) 10 8)
                (if (>= active-bases 3) 8 5)))))
  (define protoss-pvz-mass-roach-immortal-lock?
    (and (eq? race 'Protoss) (eq? enemy-race 'Zerg) (>= enemy-roach-ravager-cnt 6) (< (u# 'immortal) 4)
         (not enemy-air-dominant?) (not enemy-heavy-cap-air?) (not protoss-cloaked-air-crisis?) (not supply-preempt-now?)))
  (define protoss-pvz-mass-roach-robo-due?
    (and protoss-pvz-mass-roach-immortal-lock? (rb? 'cybernetics-core) (= (tb# 'robotics-facility) 0)))
  (define protoss-pvz-mass-roach-immortal-due?
    (and protoss-pvz-mass-roach-immortal-lock?
         (not (and enemy-swarm-host-active? (>= (u# 'immortal) 2) (rb? 'stargate) (slot-open? 'stargate)
                   (< (+ (u# 'oracle) (u# 'void-ray) (u# 'phoenix)) 4)))
         (rb? 'robotics-facility) (or (not (hash? open-facility-slots)) (> open-robo-slots 0))
         (>= supply-left 4) (or (>= gas 50) has-gas-income?)))
  (define (protoss-pvz-mass-roach-defer-sym? nsym)
    (and protoss-pvz-mass-roach-immortal-lock?
         (not (and enemy-swarm-host-active? (memq nsym '(stargate zealot))))
         (not (and (>= (+ (eu# 'queen) (eu# 'infestor) (eu# 'ravager)) 8) (memq nsym '(twilight-council templar-archive))))
         (or (memq nsym '(twilight-council charge blink forge robotics-bay templar-archive dark-shrine stargate))
             (and (eq? nsym 'nexus) (>= total-townhalls-incl-pending 2) (< workers 42) (< minerals 550)) ; physics: >=42w saturates 2 bases; unlock 3rd Nexus
             (and (eq? nsym 'zealot) (>= (u# 'zealot) 2) (< minerals 350)) ; physics: Immortal(275M) + 75M reserve
             (and (eq? nsym 'shield-battery)
                  (>= (tb# 'shield-battery) 1)
                  (< minerals 350))
             (and (eq? nsym 'stalker)
                  (or protoss-pvz-mass-roach-robo-due?
                      protoss-pvz-mass-roach-immortal-due?)
                  (< gas 150)
                  (>= (u# 'stalker) 2)))))
  (define enemy-roach-hydra-cnt (eu#sum 'roach 'ravager 'hydralisk))
  (define protoss-anti-roach-hydra-ranged-focus?
    (and (eq? race 'Protoss)
         (>= enemy-roach-hydra-cnt 6)
         (rb? 'cybernetics-core)
         (not enemy-air-dominant?)
         (not enemy-heavy-cap-air?)
         (not protoss-cloaked-air-crisis?)))
  (define protoss-anti-roach-hydra-stalker-target
    (min 14 (max 8 (inexact->exact (ceiling (* 0.5 enemy-roach-hydra-cnt))))))
  (define protoss-anti-roach-hydra-stalker-due?
    (and protoss-anti-roach-hydra-ranged-focus?
         (< (u# 'stalker) protoss-anti-roach-hydra-stalker-target)
         (> (ready-gw#) 0)
         (or (not (hash? open-facility-slots)) (> open-gw-slots-live 0))
         (>= gas 50)
         (>= supply-left 2)
         (not supply-preempt-now?)))
  (define protoss-anti-roach-hydra-suppress-zealot?
    (and protoss-anti-roach-hydra-ranged-focus?
         (not enemy-swarm-host-active?)
         (not protoss-early-breach-zealot-due?)
         (not protoss-early-rush-zealot-first?)
         (not pvz-early-ling-zealot-pump?)
         (not pvz-first-zealot-wall-due?)
         (>= gas 50)
         (or (< (u# 'stalker) 8) (>= (u# 'zealot) (max 4 (u# 'stalker))))
         (< minerals 500)))
  (define protoss-pvz-robo-immortal-priority-due?
    (and (eq? race 'Protoss)
         (eq? enemy-race 'Zerg)
         protoss-robo-immortal-due?
         (not supply-preempt-now?)
         (>= minerals (if (< (u# 'immortal) 3) 100 175))
         (or (>= gas 100)
             (and (< (u# 'immortal) 3) (or (>= gas 75) (and (>= gas 50) has-gas-income?))))
         (< (u# 'immortal)
            (cond
              [(>= enemy-roach-ravager-cnt 3) 6]
              [(or (>= enemy-roach-ravager-cnt 1) (eb? 'roach-warren) (>= active-bases 2))
               4]
              [else 2]))))
  (define protoss-pvz-ranged-stalker-core-due?
    (and (eq? race 'Protoss)
         (eq? enemy-race 'Zerg)
         (not (and protoss-unwalled-adept-punish-due? (= enemy-roach-ravager-cnt 0)))
         (rb? 'cybernetics-core)
         (> ready-protoss-gateways 0)
         (or (not (hash? open-facility-slots)) (> open-gw-slots-live 0))
         (not pvz-early-ling-zealot-pump?)
         (not (protoss-pvz-mass-roach-defer-sym? 'stalker))
         (not early-nat-exp-window?)
         (not supply-preempt-now?)
         (>= gas 50)
         (or (>= enemy-roach-ravager-cnt 1)
             (>= frame 4368)
             (>= workers 24))
         (< (u# 'stalker) (if (>= enemy-roach-ravager-cnt 3) 6 4))))
  (define enemy-tempest-cnt (eu# 'tempest))
  (define protoss-pure-tempest-air? (and (eq? race 'Protoss) (enemy-pure-outranging-kiter-air? enemy-u-counts 1))) ; physics: >=1 pure Tempest kiter
  (define protoss-pure-tempest2-air? (and (eq? race 'Protoss) (enemy-pure-outranging-kiter-air? enemy-u-counts 2))) ; pro-data: >=2 pure Tempests
  (define protoss-pure-tempest3-vr-zero-cap? (and (eq? race 'Protoss) (enemy-pure-outranging-kiter-air? enemy-u-counts 3))) ; physics: >=3 Tempests shred Void Rays
  (define protoss-blink-done-or-twilight-busy?
    (or (step-already-satisfied? 'blink)
        (and (rb? 'twilight-council) (hash? open-facility-slots) (<= (hash-ref open-facility-slots 'twilight-council 0) 0)))) ; physics: Twilight busy or Blink done
  (define protoss-anti-tempest-pvp-due?
    (and (eq? race 'Protoss) (or (>= enemy-tempest-cnt 2) (eb? 'fleet-beacon)))) ; pro-data: >=2 Tempests or enemy FleetBeacon
  (define protoss-cap-air-tech-active?
    (and (eq? race 'Protoss) (or enemy-cap-air? opp-cap-air-override? protoss-anti-tempest-pvp-due?)))
  (define protoss-cap-air-6stalker-tech-due?
    (and protoss-cap-air-tech-active? (>= (u# 'stalker) 6) (not supply-preempt-now?))) ; pro-data: >=6 Stalkers anti-air core
  (define protoss-anti-tempest-stargate-due?
    (and protoss-cap-air-tech-active? (rb? 'cybernetics-core)
         (let ([cur-sg (tb# 'stargate)])
           (and (< cur-sg (if (>= active-bases 2) 2 1)) (or (= cur-sg 0) (>= (u# 'stalker) 6)))) ; pro-data: 1-2 Stargates after 6 Stalkers
         (not supply-preempt-now?) (>= gas 100))) ; physics: Stargate 150G near-ready
  (define protoss-anti-tempest-blink-due?
    (and (or protoss-cap-air-6stalker-tech-due?
             (and protoss-pure-tempest-air? (not supply-preempt-now?))) ; physics: unlock Blink vs pure Tempests once SG#1 exists
         (rb? 'twilight-council) (slot-open? 'twilight-council)
         (or (tb? 'stargate) (not protoss-anti-tempest-stargate-due?) (>= gas 300)) ; physics: Stargate #1 first when <300G
         (not (step-already-satisfied? 'blink))
         (or (>= gas 25) has-gas-income?))) ; physics: Blink 150G escrow once gas income active
  (define protoss-anti-tempest-vr-capped?
    (or protoss-pure-tempest3-vr-zero-cap?
        (and protoss-anti-tempest-pvp-due? (>= (u# 'void-ray) 2)))) ; pro-data: cap VoidRays <=2 vs 2 Tempests, 0 vs >=3 Tempests
  (define protoss-anti-tempest-fleet-beacon-due?
    (and protoss-cap-air-tech-active? (rb? 'stargate) (= (tb# 'fleet-beacon) 0) ; physics: singleton Fleet Beacon
         (or (not protoss-pure-tempest2-air?)
             (and protoss-blink-done-or-twilight-busy? (>= (u# 'stalker) 12) (>= active-bases 3)) ; pro-data: Blink + 12 Stalkers + 3b before FleetBeacon
             (and (>= active-bases 3) (>= (u# 'stalker) 10) (rb? 'twilight-council) (>= minerals 450) (>= gas 350)) ; physics: Blink(150/150)+FB(300/200) both funded
             (and (= (tb# 'twilight-council) 0) (>= (u# 'void-ray) 1) (>= minerals 300) (>= gas 200))) ; physics: Stargate-only cash-ready 300M/200G FB
         (or (>= (u# 'stalker) 4) protoss-anti-tempest-vr-capped? (and (hash? open-facility-slots) (= open-stargate-slots 0))) ; pro-data: >=4 Stalkers or busy SG
         (not supply-preempt-now?)
         (or (>= gas 25) has-gas-income?))) ; physics: FleetBeacon 300M/200G escrow once gas income active
  (define protoss-anti-reaper-macro-active?
    (and (eq? race 'Protoss) (>= enemy-reaper-cnt 2) (rb? 'cybernetics-core) (< (u# 'stalker) 4)))
  (define protoss-early-mass-reaper-3plus?
    (and (eq? race 'Protoss)
         (< frame 6048)
         (>= enemy-reaper-cnt 3)
         (< (u# 'stalker) (min 12 (max 6 enemy-reaper-cnt)))
         (not enemy-cloaked-threat-active?)
         (not eff-req-det?)))
  (define protoss-early-reaper-battery-due?
    (and protoss-early-mass-reaper-3plus?
         (rb? 'cybernetics-core)
         (>= (total-gw#) 2)
         (= (tb# 'shield-battery) 0)
         (>= (u# 'stalker) 1)
         (not supply-preempt-now?)))
  (define protoss-early-mass-reaper-defer-tech?
    (or protoss-early-mass-reaper-3plus?
        (and (eq? race 'Protoss)
             (< frame 6720)
             (>= enemy-reaper-cnt 2)
             (< (u# 'stalker) 6)
             (not enemy-cloaked-threat-active?)
             (not eff-req-det?))))
  (define (protoss-early-mass-reaper-deferred-tech-sym? nsym)
    (and protoss-early-mass-reaper-defer-tech?
         (not (emergency-cloak-det-boost-info nsym))
         (or (memq nsym '(twilight-council stargate forge robotics-bay templar-archive dark-shrine nexus))
             (and (eq? nsym 'gateway)
                  (>= (total-gw#) 2)
                  (< (u# 'stalker) 6)
                  (or (< minerals 275)
                      (and (hash? open-facility-slots) (> open-gw-slots-live 0))))
             (and (eq? nsym 'robotics-facility) (or protoss-early-mass-reaper-3plus? (< (u# 'stalker) 4))))))
  (define (protoss-anti-reaper-deferred-sym? nsym)
    (or (and protoss-anti-reaper-macro-active?
             (not (emergency-cloak-det-boost-info nsym))
             (or (and (eq? nsym 'zealot)
                      (< (- enemy-ground-combat-cnt enemy-reaper-cnt) 4))
                 (and (eq? nsym 'gateway)
                      (>= (total-gw#) 2)
                      (< (u# 'stalker) 6)
                      (or (< minerals 275)
                          (and (hash? open-facility-slots) (> open-gw-slots-live 0))))
                 (and (eq? nsym 'robotics-facility) (< (u# 'stalker) 4))))
        (protoss-early-mass-reaper-deferred-tech-sym? nsym)))
  (define enemy-phoenix-cnt (eu# 'phoenix))
  (define protoss-pvp-anti-phoenix-active?
    (and (eq? race 'Protoss)
         (eq? enemy-race 'Protoss)
         (or (>= enemy-phoenix-cnt 2)
             (and (eb? 'stargate)
                  (or (>= enemy-phoenix-cnt 1)
                      (>= total-townhalls-incl-pending 2))))
         (not enemy-heavy-cap-air?)
         (not protoss-anti-tempest-pvp-due?)
         (< (u# 'stalker) (min 18 (max 10 (* 2 (max 2 enemy-phoenix-cnt)))))))
  (define protoss-pvp-anti-phoenix-battery-due?
    (and protoss-pvp-anti-phoenix-active?
         (rb? 'cybernetics-core)
         (< (tb# 'shield-battery) (min 3 (max 1 active-bases)))
         (>= (u# 'stalker) (if (= (tb# 'shield-battery) 0) 2 4))
         (not supply-preempt-now?)))
  (define protoss-pvp-anti-phoenix-gate-due?
    (and protoss-pvp-anti-phoenix-active?
         (rb? 'cybernetics-core)
         (< (total-gw#) (min 4 (+ (max 1 active-bases) 2)))
         (>= (u# 'stalker) 2)
         (or (and (hash? open-facility-slots) (<= open-gw-slots-live 0) (>= minerals 150))
             (>= minerals 275))
         (not supply-preempt-now?)))
  (define protoss-pvp-anti-phoenix-stargate-due?
    (and protoss-pvp-anti-phoenix-active?
         (rb? 'cybernetics-core)
         (= (tb# 'stargate) 0)
         (>= (u# 'stalker) 4)
         (or (>= gas 150) (and (tb? 'twilight-council) (>= gas 100))) ; physics: Stargate 150G cost
         (not supply-preempt-now?)))
  (define protoss-pvp-anti-phoenix-phoenix-due?
    (and protoss-pvp-anti-phoenix-active?
         (rb? 'stargate)
         (or (not (hash? open-facility-slots)) (> open-stargate-slots 0))
         (< protoss-phoenix-cnt (min protoss-phoenix-cap (max 4 (+ enemy-phoenix-cnt 2))))
         (>= gas 75) ; physics: Phoenix 100G near-ready
         (not supply-preempt-now?)))
  (define (protoss-pvp-anti-phoenix-deferred-sym? nsym)
    (and protoss-pvp-anti-phoenix-active?
         (not (emergency-cloak-det-boost-info nsym))
         (or (memq nsym '(zealot adept immortal colossus disruptor robotics-bay
                          charge dark-shrine templar-archive archon))
             (and (eq? nsym 'forge)
                  (not protoss-dt-shrine-prism-threat?)
                  (not enemy-cloaked-threat-active?)
                  (not eff-req-det?))
             (and (eq? nsym 'robotics-facility)
                  (not protoss-dt-shrine-prism-threat?)
                  (not enemy-cloaked-threat-active?)
                  (< (u# 'stalker) 8))
             (and (eq? nsym 'nexus) (>= total-townhalls-incl-pending 2) (< (u# 'stalker) 10)))))
  (define protoss-urgent-aa-stalker-target
    (cond
      [protoss-anti-tempest-pvp-due?
       (max 18 (min 24 (* 2 (max 9 enemy-tempest-cnt))))]
      [protoss-pvp-anti-phoenix-active?
       (min 18 (max 10 (* 2 enemy-phoenix-cnt)))]
      [protoss-confirmed-banshee-or-sptl?
       (min 14 (max 10 (* 2 enemy-banshee-cnt)))]
      [protoss-early-mass-reaper-3plus?
       (min 12 (max 6 enemy-reaper-cnt))]
      [(>= enemy-air-combat-cnt 4)
       (min 12 (max 6 (* 2 (quotient enemy-air-combat-cnt 2))))]
      [(or (>= enemy-air-combat-cnt 2)
           protoss-cloaked-air-crisis?
           protoss-enemy-starport-banshee-threat?)
       6]
      [else 4]))
  (define protoss-light-air-yield-for-immortal?
    (and (eq? race 'Protoss)
         (< enemy-air-combat-cnt 3)
         (< enemy-reaper-cnt 2)
         (not enemy-air-dominant?)
         (not enemy-heavy-cap-air?)
         (not protoss-cloaked-air-crisis?)
         (not protoss-confirmed-banshee-or-sptl?)
         (not protoss-anti-tempest-pvp-due?)
         (not protoss-pvp-anti-phoenix-active?)
         (>= (u# 'stalker) 4)
         (rb? 'robotics-facility)
         (or (not (hash? open-facility-slots)) (> open-robo-slots 0))
         (< (u# 'immortal) 2)
         (or l85-protoss-proxy-def-active?
             (> (eu#sum 'cyclone 'marauder 'siege-tank 'siege-tank-sieged 'roach 'ravager 'stalker 'immortal) 0))))
  (define protoss-urgent-aa-reaper-stalker-due?
    (and (eq? race 'Protoss)
         (not protoss-light-air-yield-for-immortal?)
         (rb? 'cybernetics-core)
         (> (ready-gw#) 0)
         (or (not (hash? open-facility-slots)) (> open-gw-slots-live 0))
         (or (and protoss-confirmed-banshee-or-sptl? has-gas-income?)
             (>= gas (if (or (>= enemy-air-combat-cnt 1)
                             protoss-anti-reaper-macro-active?
                             protoss-anti-tempest-pvp-due?
                             protoss-cloaked-air-crisis?
                             protoss-enemy-starport-banshee-threat?)
                         25
                         50)))
         (or (>= enemy-reaper-cnt 2)
             (>= enemy-air-combat-cnt 1)
             protoss-anti-tempest-pvp-due?
             protoss-cloaked-air-crisis?
             protoss-enemy-starport-banshee-threat?)
         (< (u# 'stalker) protoss-urgent-aa-stalker-target)
         (not supply-preempt-now?)))
  (define protoss-active-air-cloak-raid?
    (and (eq? race 'Protoss)
         (or (>= enemy-banshee-cnt 1)
             protoss-cloaked-air-crisis?
             protoss-confirmed-banshee-or-sptl?
             enemy-air-dominated-now?)))
  (define protoss-air-cloak-raid-pause-probes?
    (and protoss-active-air-cloak-raid?
         protoss-urgent-aa-reaper-stalker-due?
         (< (u# 'stalker) 6)
         (>= workers 4)
         (or (>= gas 50) has-gas-income?)))
  (define eff-home-enemy-army-sup
    (exact->inexact enemy-threat-supply))
  (define known-air-threat-active?
    (or (>= enemy-banshee-cnt 1)
        (>= enemy-muta-cnt-now 2)
        (>= (eu# 'oracle) 1)
        (>= (eu# 'void-ray) 2)
        enemy-cap-air?
        enemy-air-dominated-now?
        protoss-cloaked-air-crisis?
        zerg-cloaked-air-crisis?))
  (define severe-home-army-deficit?
    (and (or under-attack? (> enemy-threat-supply 0))
         (>= eff-home-enemy-army-sup 12.0)
         (< (exact->inexact army-supply) (* 0.55 eff-home-enemy-army-sup))))
  (define crisis-worker-throttle-floor
    (min 55 (max 40 (* 16 (max 1 active-bases)))))
  (define severe-home-crisis-throttle-workers?
    (and severe-home-army-deficit?
         (>= workers 40)
         (>= workers crisis-worker-throttle-floor)))
  (define (home-crisis-suppressed-tech-or-exp-sym? nsym)
    (and (not zero-townhall-rebuild-due?)
         (not (and (eq? nsym race-expand-sym) (< total-townhalls-incl-pending 2)))
         (or
          ;; Case A: Protoss active air/cloak/Banshee crisis suppresses luxury tech/Stargate before AA + Observer
          (and (eq? race 'Protoss)
               (or protoss-active-air-cloak-raid?
                   known-air-threat-active?
                   protoss-confirmed-banshee-or-sptl?)
               (not enemy-heavy-cap-air?)
               (not protoss-anti-tempest-pvp-due?)
               (let ([st-cnt (u# 'stalker)]
                     [obs-cnt (u# 'observer)]
                     [banshee-or-cloak? (or (>= enemy-banshee-cnt 1)
                                            protoss-cloaked-air-crisis?
                                            protoss-confirmed-banshee-or-sptl?
                                            enemy-cloaked-threat-active?)])
                 (and (or (< st-cnt (if banshee-or-cloak? 10 8))
                          (and banshee-or-cloak? (< obs-cnt 1)))
                      (or (memq nsym '(twilight-council templar-archive dark-shrine fleet-beacon))
                          (and (eq? nsym 'stargate)
                               (or (and banshee-or-cloak? (< obs-cnt 1))
                                   (< st-cnt 8)
                                   (and (< st-cnt 10)
                                        (or under-attack?
                                            (> open-gw-slots-live 0)))))
                          (and (< minerals 750)
                               (eq? nsym 'forge)
                               (not (emergency-cloak-det-boost-info 'forge))
                               (or (>= (tb# 'forge) 1) (tb? 'robotics-facility) (> obs-cnt 0)))
                          (and (< minerals 750)
                               (eq? nsym 'nexus)
                               (>= total-townhalls-incl-pending 3))))))
          ;; Case B: All 3 races under severe home army deficit suppress luxury tech & 4th+ TH
          (and severe-home-army-deficit?
               (< minerals 800)
               (case race
                 [(Protoss)
                  (or (memq nsym '(twilight-council templar-archive dark-shrine fleet-beacon))
                      (and (eq? nsym 'stargate)
                           (not enemy-heavy-cap-air?)
                           (not protoss-anti-tempest-pvp-due?))
                      (and (eq? nsym 'forge)
                           (not (emergency-cloak-det-boost-info 'forge))
                           (or (>= (tb# 'forge) 1) (tb? 'robotics-facility) (u? 'observer)))
                      (and (eq? nsym 'nexus)
                           (>= total-townhalls-incl-pending 3)))]
                 [(Terran)
                  (or (eq? nsym 'fusion-core)
                      (and (eq? nsym 'armory) (not enemy-cap-air?))
                      (and (eq? nsym 'ghost-academy)
                           (not enemy-high-sustain-gnd?)
                           (= (eu# 'high-templar) 0) ; physics: zero High Templar check
                           (= (eu# 'archon) 0) ; physics: zero Archon check
                           (= (eb# 'templar-archive) 0)) ; physics: zero Templar Archive check
                      (and (eq? nsym 'engineering-bay) (>= (tb# 'engineering-bay) 1))
                      (and (eq? nsym 'command-center)
                           (>= total-townhalls-incl-pending 3)))]
                 [(Zerg)
                  (or (memq nsym '(infestation-pit nydus-network ultralisk-cavern))
                      (and (eq? nsym 'evolution-chamber) (>= (tb# 'evolution-chamber) 1))
                      (and (eq? nsym 'hatchery)
                           (>= total-townhalls-incl-pending 3)))]
                 [else #f])))))
  (define protoss-banshee-gate3-due?
    (and protoss-confirmed-banshee-or-sptl?
         (rb? 'cybernetics-core)
         (< (tb# 'gateway) 3)
         (>= (u# 'stalker) 2)
         (not supply-preempt-now?)
         (or (and (hash? open-facility-slots)
                  (<= open-gw-slots-live 0)
                  (>= minerals 100))
             (and (< gas 50) (>= minerals 150))
             (>= minerals 275))))
  (define (protoss-banshee-hard-block-sym? nsym)
    (and protoss-confirmed-banshee-or-sptl?
         (< (u# 'stalker) protoss-urgent-aa-stalker-target)
         (or (memq nsym '(dark-shrine templar-archive archon high-templar dark-templar))
             (and (eq? nsym 'assimilator) (>= (tb# 'assimilator) 2)))))
  (define (protoss-banshee-defer-non-aa-sym? nsym)
    (and protoss-confirmed-banshee-or-sptl?
         (< (u# 'stalker) protoss-urgent-aa-stalker-target)
         (not (and (eq? nsym 'immortal) protoss-heavy-armored-ground-immortal-needed?))
         (or (memq nsym '(charge twilight-council blink templar-archive dark-shrine
                          archon high-templar dark-templar robotics-bay
                          immortal warp-prism zealot adept sentry))
             (and (eq? nsym 'nexus) (>= total-townhalls-incl-pending 2))
             (and (eq? nsym 'assimilator) (>= (tb# 'assimilator) 2))
             (and (eq? nsym 'shield-battery) (>= (tb# 'shield-battery) 1))
             (and (eq? nsym 'forge)
                  (not (emergency-cloak-det-boost-info 'forge))
                  (or (tb? 'robotics-facility) (u? 'observer)))
             (and (eq? nsym 'stargate)
                  (or (< (u# 'observer) 1)
                      (< (u# 'stalker) 8)
                      (and (< (u# 'stalker) 10) (or under-attack? (> open-gw-slots-live 0))))))))
  (define protoss-pure-reaper-or-air-demote-zealot?
    (and (eq? race 'Protoss)
         (not protoss-phoenix-closure-needed?)
         (rb? 'cybernetics-core)
         (or (>= enemy-reaper-cnt 2)
             (>= enemy-air-combat-cnt 1)
             protoss-cloaked-air-crisis?)
         (<= (- enemy-ground-combat-cnt enemy-reaper-cnt) 1)
         (>= gas 25)))
  (define protoss-enemy-heavy-bio?
    (and (eq? race 'Protoss)
         (or (>= enemy-terran-bio-cnt 16) (and (>= enemy-terran-bio-cnt 12) (>= (eu# 'medivac) 2)))
         (not enemy-heavy-cap-air?)
         (not opp-cap-air-override?)
         (not (and (>= enemy-air-combat-cnt 4)
                   (>= enemy-air-combat-cnt enemy-terran-bio-cnt)))))
  (define protoss-pvt-bio-tank-observed?
    (and (eq? race 'Protoss)
         (eq? enemy-race 'Terran)
         (or protoss-enemy-heavy-bio?
             (>= enemy-terran-bio-cnt 8)
             (and (>= enemy-terran-bio-cnt 4)
                  (>= enemy-siege-tank-cnt 1)))
         (not enemy-heavy-cap-air?)
         (not opp-cap-air-override?)
         (not enemy-air-dominated-now?)))
  (define protoss-pvt-anti-bio-colossus-target
    (if (>= (eu# 'viking-fighter) 5)
        1
        (if (>= active-bases 3) 4 3)))
  (define protoss-pvt-anti-bio-colossus-due?
    (and protoss-enemy-heavy-bio?
         (rb? 'robotics-facility)
         (rb? 'robotics-bay)
         (or (not (hash? open-facility-slots)) (> open-robo-slots 0))
         (< (u# 'colossus) protoss-pvt-anti-bio-colossus-target)))
  (define protoss-pvt-anti-bio-lance-due?
    (and protoss-enemy-heavy-bio?
         (rb? 'robotics-bay)
         (>= (u# 'colossus) 1)
         (not (step-already-satisfied? 'extended-thermal-lance))))
  (define protoss-pvt-2nd-robo-due?
    (and (eq? race 'Protoss)
         (>= active-bases 3)
         (= (tb# 'robotics-facility) 1)
         (rb? 'robotics-facility)
         (or (>= army-supply 22) (>= minerals 550))
         (not under-early-rush-crisis?)
         (not enemy-heavy-cap-air?)
         (not opp-cap-air-override?)
         (not enemy-air-dominated-now?)
         (not protoss-anti-tempest-pvp-due?)
         (not supply-preempt-now?)
         (or (and protoss-enemy-heavy-bio?
                  (tb? 'robotics-bay)
                  (>= workers 42)
                  (or (<= open-robo-slots 0)
                      (>= minerals 300)))
             (and (or (>= frame 10080)
                      (and (tb? 'robotics-bay)
                           (>= workers 48)
                           (>= (tb# 'gateway) 7)))
                  (>= workers 42)
                  (>= (tb# 'gateway) 5)
                  (>= gas 100)
                  (or (<= open-robo-slots 0)
                      (>= minerals 200))))))
  (define protoss-pvp-blink-done-or-pending?
    (step-already-satisfied? 'blink))
  (define protoss-pvp-weapons1-done-or-pending?
    (step-already-satisfied? 'protoss-ground-weapons-1))
  (define protoss-has-splash-tech-started? (or (tb? 'robotics-bay) (tb? 'templar-archive)))
  (define protoss-pvp-twilight-for-blink-due?
    (and (eq? race 'Protoss)
         (eq? enemy-race 'Protoss)
         (or (>= active-bases 2) protoss-pvp-anti-phoenix-active?)
         (= (tb# 'twilight-council) 0)
         (rb? 'cybernetics-core)
         (or (and protoss-pvp-anti-phoenix-active? (>= (u# 'stalker) 4))
             (and (>= workers 28) ; pro-data: 2-base PvP Twilight worker floor
                  (or (>= frame (SC2-SECONDS->FRAMES 240.0)) (>= workers 30)) ; pro-data: 4:00 or 30w Twilight unlock
                  (>= (tb# 'gateway) 2)
                  (>= (u# 'stalker) 2)
                  (not under-attack?)
                  (<= enemy-threat-supply (* 0.85 (max 1.0 army-supply)))))
         (>= gas 75)
         (not supply-preempt-now?)
         (not under-early-rush-crisis?)
         (not early-rush-override-active?)
         (not protoss-early-breach-no-tech?)
         (not protoss-anti-dt-or-prism-obs1-urgent?)
         (not protoss-cloaked-air-crisis?)))
  (define protoss-pvp-blink-priority-due?
    (and (eq? race 'Protoss)
         (eq? enemy-race 'Protoss)
         (rb? 'twilight-council)
         (slot-open? 'twilight-council)
         (>= (u# 'stalker) 3)
         (not protoss-pvp-blink-done-or-pending?)
         (not supply-preempt-now?)
         (not under-early-rush-crisis?)
         (not protoss-anti-dt-or-prism-obs1-urgent?)
         (or (>= gas 100)
             (and (>= frame 5376) has-gas-income?))))
  (define protoss-pvp-forge-for-w1-due?
    (and (eq? race 'Protoss)
         (eq? enemy-race 'Protoss)
         (>= active-bases 2)
         (= (tb# 'forge) 0)
         (>= (tb# 'gateway) 4)
         (or (>= frame 6384) (>= active-bases 3))
         (>= army-supply 14)
         (or (tb? 'twilight-council)
             (>= frame 7392))
         (not supply-preempt-now?)
         (not under-attack?)
         (<= enemy-threat-supply (* 0.65 (max 1.0 army-supply)))
         (not under-early-rush-crisis?)
         (not protoss-anti-dt-or-prism-obs1-urgent?)
         (not protoss-pvp-anti-phoenix-active?)))
  (define protoss-pvp-weapons1-priority-due?
    (and (eq? race 'Protoss)
         (eq? enemy-race 'Protoss)
         (>= active-bases 2)
         (rb? 'forge)
         (slot-open? 'forge)
         (not protoss-pvp-weapons1-done-or-pending?)
         (not supply-preempt-now?)
         (not under-early-rush-crisis?)
         (not protoss-anti-dt-or-prism-obs1-urgent?)
         (or (>= gas 75)
             (and (>= frame 6048) has-gas-income?))))
  (define (protoss-pvp-upgrade-blocked-now? nsym)
    (and (eq? race 'Protoss)
         (eq? enemy-race 'Protoss)
         (cond
           [(eq? nsym 'charge)
            (and (not protoss-pvp-blink-done-or-pending?) (not (and (>= (u# 'zealot) 8) (< (u# 'stalker) 2))))]
           [(eq? nsym 'resonating-glaives)
            (and (not protoss-pvp-blink-done-or-pending?) (not (and (>= (u# 'adept) 6) (< (u# 'stalker) 2))))]
           [(memq nsym '(gravitic-booster gravitic-drive))
            (or (not protoss-pvp-blink-done-or-pending?)
                (not protoss-pvp-weapons1-done-or-pending?)
                (not protoss-has-splash-tech-started?))]
           [else #f])))
  (define (protoss-pvp-upgrade-demoted-now? nsym)
    (and (eq? race 'Protoss)
         (eq? enemy-race 'Protoss)
         (memq nsym '(charge resonating-glaives gravitic-booster gravitic-drive))
         (or (protoss-pvp-upgrade-blocked-now? nsym)
             protoss-pvp-blink-priority-due?
             protoss-pvp-weapons1-priority-due?)))
  (define protoss-mandatory-splash-due?
    (and (eq? race 'Protoss)
         (not protoss-has-splash-tech-started?)
         (>= active-bases 2)
         (or (and (>= active-bases 3) (>= frame 8736))
             (and (>= active-bases 2) (>= frame 9408)))
         (>= (tb# 'gateway)
             (if (>= frame 10752) 3 4))
         (or (>= army-supply 14) (>= minerals 400))
         (>= gas 100)
         (not enemy-air-dominated-now?)
         (not enemy-heavy-cap-air?)
         (not protoss-cloaked-air-crisis?)
         (not protoss-anti-tempest-pvp-due?)
         (not early-proxy-marauder-rush-active?)
         (not under-early-rush-crisis?)
         (not supply-preempt-now?)))
  (define enemy-mass-bio-caster-cnt (+ (eu# 'queen) (eu# 'infestor) (eu# 'ravager)))
  (define protoss-anti-mass-caster-active?
    (and (eq? race 'Protoss)
         (or (>= enemy-mass-bio-caster-cnt 8) enemy-high-sustain-gnd?) ; physics: >=8 Queens/Infestors/Ravagers/casters demand splash + Feedback
         (or (>= active-bases 2) (and enemy-high-sustain-gnd? (rb? 'cybernetics-core))) ; pro-data: unlock counter-tech even on 1-2 bases vs >=8 Queens
         (not under-early-rush-crisis?) (not early-proxy-marauder-rush-active?) (not protoss-anti-tempest-pvp-due?)
         (not enemy-air-dominated-now?) (not enemy-heavy-cap-air?) (not supply-preempt-now?)))
  (define protoss-psi-storm-done-or-pending?
    (or (memq 'psi-storm researched-upgrades) (memq 'psi-storm pending-upgrades)
        (memq 'psionic-storm researched-upgrades) (memq 'psionic-storm pending-upgrades)))
  (define protoss-mandatory-templar-archive-due?
    (and (rb? 'twilight-council)
         (= (tb# 'templar-archive) 0)
         (>= gas 125) ; physics: TemplarArchive costs 150M/200G
         (or (not (eq? enemy-race 'Protoss))
             (tb? 'robotics-bay)
             (>= (eu# 'high-templar) 2)
             (and protoss-mandatory-splash-due? (= (tb# 'robotics-facility) 0))) ; pro-data: PvP keeps RoboticsBay/Colossus ahead of Archon when Robo exists
         (or protoss-anti-mass-caster-active?
             (and protoss-mandatory-splash-due?
                  (or (= (rb# 'robotics-facility) 0) (and (>= (eu# 'viking-fighter) 5) (= (u# 'colossus) 0))))
             (and (eq? race 'Protoss)
                  (eq? enemy-race 'Protoss)
                  (>= active-bases 2)
                  (not supply-preempt-now?)
                  (not protoss-anti-tempest-pvp-due?)
                  (or (>= (eu# 'high-templar) 2)
                      (and (not protoss-pvp-mass-stalker-no-air?)
                           (tb? 'robotics-bay)
                           (>= (eu#sum 'zealot 'stalker 'adept 'archon) 10))))))) ; pro-data: PvP heavy Gateway >= 10 units post-RoboBay triggers Archon tech
  (define protoss-midgame-disruptor-due?
    (and (eq? race 'Protoss)
         (rb? 'robotics-facility)
         (rb? 'robotics-bay)
         (or (not (hash? open-facility-slots)) (> open-robo-slots 0))
         (< (u# 'disruptor) (if (eq? enemy-race 'Protoss) 4 3))
         (>= gas 125) ; physics: Disruptor costs 150M/150G
         (not enemy-air-dominant?)
         (not protoss-cloaked-air-crisis?)
         (not protoss-anti-tempest-pvp-due?)
         (not supply-preempt-now?)
         (or (and (>= (eu# 'viking-fighter) 5)
                  (>= (u# 'colossus) 1)
                  (or (< enemy-siege-tank-cnt 4) (>= (u# 'immortal) 3)))
             (and protoss-pvp-mass-stalker-no-air? (>= (u# 'colossus) 1))
             (and (= (u# 'colossus) 0)
                  (< gas 200) ; physics: Colossus costs 200G
                  (>= frame (SC2-SECONDS->FRAMES 420.0))))))
  (define (protoss-pvt-anti-bio-demote-sym? nsym)
    (and protoss-enemy-heavy-bio?
         (rb? 'robotics-bay)
         (< (u# 'colossus) protoss-pvt-anti-bio-colossus-target)
         (not (and (eq? nsym 'disruptor) protoss-midgame-disruptor-due?))
         (memq nsym '(disruptor oracle adept))))
  (define protoss-midgame-colossus-due?
    (and (eq? race 'Protoss)
         (rb? 'robotics-facility)
         (rb? 'robotics-bay)
         (or (not (hash? open-facility-slots)) (> open-robo-slots 0))
         (not (and (>= (eu# 'viking-fighter) 5) (>= (u# 'colossus) 1)))
         (or protoss-enemy-heavy-bio?
             protoss-pvt-bio-tank-observed?
             (and (not enemy-air-dominant?)
                  (not protoss-cloaked-air-crisis?)))
         (< (u# 'colossus) (if (>= (eu# 'viking-fighter) 5) 1 4))))
  (define protoss-midgame-warp-prism-due?
    (and (eq? race 'Protoss) (> protoss-warp-prism-cap 0) (>= active-bases 2) (= (u# 'warp-prism) 0) ; pro-data: singleton 2-base Warp Prism
         (or (memq 'charge researched-upgrades) (memq 'charge pending-upgrades)
             (memq 'zealot-charge researched-upgrades) (memq 'zealot-charge pending-upgrades)
             (and (>= frame 6048) (>= (rb# 'warp-gate) 4))) ; pro-data: >=4:30 + 4 WarpGates Prism unlock
         (or (>= (rb# 'warp-gate) 4)
             (and (or (memq 'warp-gate-research researched-upgrades) (memq 'warp-gate researched-upgrades)) (>= (rb# 'gateway) 4))) ; pro-data: 4 Gateways
         (rb? 'robotics-facility) (or (not (hash? open-facility-slots)) (> open-robo-slots 0))
         (or (>= (u# 'immortal) 1) (>= (u# 'colossus) 1)) ; physics: >=1 Robo combat anchor before Prism
         (not supply-preempt-now?) (not protoss-anti-dt-or-prism-obs1-urgent?)
         (not protoss-early-rush-zealot-first?) (not under-early-rush-crisis?) (not early-rush-override-active?)
         (not (and (eq? enemy-race 'Protoss) (< (u# 'immortal) 2))) (>= supply-left 2))) ; physics: 2-supply Warp Prism
  (define protoss-anti-tempest-defer-beacon?
    (or (and protoss-pure-tempest2-air? (not protoss-anti-tempest-fleet-beacon-due?))
        (and (eq? race 'Protoss) protoss-anti-tempest-pvp-due? (rb? 'stargate)
             (or (not (hash? open-facility-slots)) (> open-stargate-slots 0))
             (< (u# 'stalker) 4) (< (u# 'void-ray) 2)))) ; pro-data: defer FleetBeacon before Blink+12Stalker+3b or 4-Stalker floor
  (define protoss-pvt-midgame-chargelot-due?
    (and (eq? race 'Protoss) (eq? enemy-race 'Terran) (>= active-bases 2) ; pro-data: 2-base PvT Chargelot window
         (or (memq 'charge researched-upgrades) (memq 'charge pending-upgrades)
             (memq 'zealot-charge researched-upgrades) (memq 'zealot-charge pending-upgrades))
         (< (u# 'zealot) 10) ; pro-data: 10-Chargelot buffer floor
         (not (and (>= enemy-siege-tank-cnt 3) (< (u# 'immortal) 3) (rb? 'robotics-facility) (< minerals 275))) ; physics: Immortal 275M reserve
         (> (ready-gw#) 0) (or (not (hash? open-facility-slots)) (> open-gw-slots-live 0))
         (not enemy-air-dominant?) (not enemy-heavy-cap-air?)
         (not protoss-early-mass-reaper-defer-tech?) (not supply-preempt-now?) (>= supply-left 2))) ; physics: 2-supply Zealot
  (define protoss-midgame-archon-due? (and (eq? race 'Protoss) (>= (u# 'high-templar) 2)))
  (define protoss-midgame-ht-due?
    (and (eq? race 'Protoss)
         (rb? 'templar-archive)
         (or (not (hash? open-facility-slots)) (> open-gw-slots-live 0))
         (>= workers 34)
         (>= gas 150)
         (< (u# 'high-templar) 4)))
  (define protoss-gas-sink-ht-due?
    (and (eq? race 'Protoss)
         (rb? 'templar-archive)
         (or (not (hash? open-facility-slots)) (> open-gw-slots-live 0))
         (>= gas 175)
         (< minerals 140)
         (not supply-preempt-now?)
         (not enemy-air-dominant?)
         (< (u# 'high-templar) 6)))
  (define protoss-1base-nat-nexus-floor-yield?
    (and (eq? race 'Protoss)
         (<= total-townhalls-incl-pending 1)
         (or early-nat-exp-window?
             mid-nat-exp-window?
             midgame-1base-natural-due?
             late-1base-commit-expand-due?)
         (not under-attack?)
         (not under-early-rush-crisis?)
         (not early-ling-rush-defense-active?)
         (not early-worker-rush-active?)
         (not pvz-early-ling-flood-active?)
         (not early-proxy-marauder-rush-active?)
         (not protoss-pvz-12pool-block-nexus2?)
         (not protoss-anti-reaper-macro-active?)
         (not protoss-confirmed-banshee-or-sptl?)
         (not protoss-cloaked-air-crisis?)
         (not supply-preempt-now?)
         (>= (u#sum 'zealot 'stalker 'adept 'sentry 'immortal) 2)
         (>= minerals 225)))
  (define (protoss-1base-nat-floor-deferred-sym? nsym)
    (and protoss-1base-nat-nexus-floor-yield?
         (not (emergency-cloak-det-boost-info nsym))
         (or (eq? nsym 'robotics-facility)
             (and (eq? nsym 'gateway) (not protoss-pvz-wall-slot3-gate2-due?) (>= (total-gw#) 1))
             (eq? nsym 'twilight-council))))
  (define protoss-early-core-stalker-due?
    (and (eq? race 'Protoss)
         (rb? 'cybernetics-core)
         (> (ready-gw#) 0)
         (or (not (hash? open-facility-slots)) (> open-gw-slots-live 0))
         (not early-nat-exp-window?)
         (not protoss-1base-nat-nexus-floor-yield?)
         (not protoss-unwalled-adept-punish-due?)
         (not pvz-early-ling-zealot-pump?)
         (not pvz-first-zealot-wall-due?)
         (not early-worker-rush-active?)
         (not early-ling-rush-defense-active?)
         (not protoss-early-breach-zealot-due?)
         (not supply-preempt-now?)
         (>= gas 50)
         (< (+ (u# 'stalker) (u# 'adept)) 2)))
  (define protoss-ranged-combat-cnt (if (eq? race 'Protoss) (+ (u# 'stalker) (u# 'adept)) 0))
  (define protoss-first-ranged-unit-urgent?
    (and (eq? race 'Protoss)
         (= protoss-ranged-combat-cnt 0)
         (rb? 'cybernetics-core)
         (> (ready-gw#) 0)
         (or (not (hash? open-facility-slots)) (> open-gw-slots-live 0))
         (not early-nat-exp-window?)
         (not protoss-1base-nat-nexus-floor-yield?)
         (not protoss-unwalled-adept-punish-due?)
         (not pvz-early-ling-zealot-pump?)
         (not pvz-first-zealot-wall-due?)
         (not early-worker-rush-active?)
         (not early-ling-rush-defense-active?)
         (not protoss-early-breach-zealot-due?)
         (not supply-preempt-now?)
         (>= supply-left 2)
         (>= gas 25)))
  (define protoss-first-ranged-sym
    (if (or protoss-unwalled-adept-punish-due?
            (and (< gas 50) (>= gas 25)))
        'adept
        'stalker))
  (define protoss-midgame-stalker-pump-due?
    (and (eq? race 'Protoss)
         (rb? 'cybernetics-core)
         (not early-nat-exp-window?)
         (not protoss-1base-nat-nexus-floor-yield?)
         (not pvz-early-ling-zealot-pump?)
         (>= workers 26)
         (or (>= frame 4032) (>= workers 30))
         (< army-supply (if (>= active-bases 3) 80 48))
         (or (not (hash? open-facility-slots)) (> open-gw-slots-live 0))
         (or (>= gas 50)
             (and (>= minerals 200) (>= gas 25)))))
  (define protoss-stalker-nonblocking-now?
    (and (eq? race 'Protoss)
         (not enemy-air-dominated-now?)
         (not protoss-urgent-aa-reaper-stalker-due?)
         (not protoss-first-ranged-unit-urgent?)
         (not (and protoss-early-core-stalker-due? (>= minerals 90)))
         (not (and protoss-pvz-ranged-stalker-core-due?
                   (or (>= enemy-roach-ravager-cnt 1)
                       (and (< (u# 'stalker) 2)
                            (>= minerals 100)))))
         (or (and (< workers 44)
                  (not under-attack?)
                  (not under-early-rush-crisis?)
                  (not pvz-early-ling-flood-active?)
                  (not pvt-fast-kiter-threat?)
                  (<= enemy-threat-supply army-supply))
             (and (or protoss-robo-immortal-due? protoss-midgame-colossus-due?)
                  (>= minerals 150)
                  (>= gas 75)))))
  (define protoss-aa-stalker-over-heavy-escrow?
    (and (eq? race 'Protoss)
         (or eff-req-aa? enemy-cap-air?)
         (rb? 'cybernetics-core)
         (>= ready-protoss-gateways 3)))
  (define zerg-early-pro-queen-target
    (cond
      [(< total-townhalls-incl-pending 2) 2]
      [zerg-unwalled-speedling-punish-due? 2]
      [(>= total-townhalls-incl-pending 3) 4]
      [(or (> (+ (tb# 'roach-warren) (tb# 'baneling-nest)) 0)
           (and (< gas 100)
                (or (>= workers 22) (>= frame 3584))))
       3]
      [else 2]))
  (define zerg-early-peaceful-queen-window?
    (and (eq? race 'Zerg)
         (rb? 'spawning-pool)
         (not under-attack?)
         (not under-early-rush-crisis?)
         (<= enemy-threat-supply 0)
         (>= workers 16)
         (< (u# 'queen) zerg-early-pro-queen-target)
         (or (and (< frame 4928) (>= minerals 75))
             (and (< frame 6272)
                  (> army-supply 0)
                  (or (and (< (u# 'queen) active-bases)
                           (>= minerals 100))
                      (>= minerals 150))))))
  (define queen-non-blocking-now?
    (and (eq? race 'Zerg)
         (not zerg-early-peaceful-queen-window?)
         (not zerg-banshee-queen5-floor-needed?)
         (not zerg-heavy-air-queen-due?)
         (or (>= (u# 'queen) (max 1 active-bases))
             (and (hash? open-facility-slots)
                  (>= open-larva-cnt 3)
                  (< minerals 150)
                  (< army-supply 20)))))
  (define zerg-has-ready-gas-combat-tech?
    (and (eq? race 'Zerg)
         (or (rb? 'roach-warren)
             (rb? 'hydralisk-den)
             (rb? 'baneling-nest)
             (and (rb? 'spire) (or eff-req-aa? enemy-cap-air? keep-spire-aa?)))))
  (define protoss-aa-priority-active?
    (and (eq? race 'Protoss)
         (or eff-req-aa? enemy-cap-air? enemy-heavy-cap-air? protoss-cloaked-air-crisis?
             protoss-enemy-starport-banshee-threat? protoss-anti-tempest-pvp-due?)
         (rb? 'cybernetics-core)))
  (define protoss-aa-stargate-due?
    (and protoss-aa-priority-active?
         (not (home-crisis-suppressed-tech-or-exp-sym? 'stargate))
         (or (>= enemy-air-combat-cnt 3)
             enemy-heavy-cap-air?
             protoss-anti-tempest-pvp-due?
             protoss-cloaked-air-crisis?
             (and protoss-enemy-starport-banshee-threat?
                  (or (>= (u# 'stalker) 4)
                      (>= gas 150))))
         (or (= (tb# 'robotics-facility) 0)
             enemy-air-dominant?
             enemy-heavy-cap-air?
             protoss-anti-tempest-pvp-due?
             protoss-cloaked-air-crisis?
             protoss-enemy-starport-banshee-threat?
             (>= enemy-armored-air-cnt 3))
         (< (tb# 'stargate)
            (if (and (>= active-bases 2)
                     (or (>= enemy-air-combat-cnt 6) enemy-heavy-cap-air? protoss-anti-tempest-pvp-due?))
                2
                1))))
  (define protoss-aa-air-unit-sym
    (cond
      [(and (or protoss-anti-tempest-pvp-due? protoss-cap-air-6stalker-tech-due?) (rb? 'fleet-beacon))
       'tempest] ; physics: Tempest (+22 vs Massive air, 14 range) counters capital air without Carrier/Tempest escrow deadlock
      [(and (or enemy-heavy-cap-air? protoss-phoenix-closure-needed? protoss-phoenix-capped?)
            (rb? 'fleet-beacon)
            (>= (u# 'void-ray) 3))
       'tempest]
      [(or enemy-heavy-cap-air?
           protoss-anti-tempest-pvp-due?
           protoss-phoenix-closure-needed?
           protoss-phoenix-capped?
           (and (> enemy-armored-air-cnt 0) (= enemy-banshee-cnt 0)))
       'void-ray]
      [else 'phoenix]))
  (define protoss-total-gw-cnt (if (eq? race 'Protoss) (tb# 'gateway) 0))
  (define protoss-tech-gw-floor (if (>= active-bases 3) 6 4))
  (define protoss-forge-threat-exception?
    (or eff-req-det?
        requires-detection?
        enemy-cloaked-threat-active?
        (enemy-any-counts-have?
         enemy-u-counts enemy-b-counts
         '(photon-cannon forge dark-templar dark-shrine banshee
           lurker lurker-burrowed widow-mine widow-mine-burrowed))))
  (define protoss-defer-forge-robobay?
    (and (eq? race 'Protoss)
         (>= active-bases 2)
         (not protoss-forge-threat-exception?)
         (not protoss-mandatory-splash-due?)
         (not protoss-anti-mass-caster-active?)
         (not protoss-pvp-forge-for-w1-due?)
         (or (< protoss-total-gw-cnt protoss-tech-gw-floor)
             (< army-supply 16))))
  (define protoss-robo-bay-unsafe-defer?
    (and (eq? race 'Protoss)
         (< army-supply 14)
         (< minerals 400)))
  ;; Keep 2-base RoboticsBay after 3rd Nexus / 2nd Robo / `>= 6:00` (`8064f`), unless confirmed
  ;; Terran heavy Bio (`>= 16` Bio or `>= 12` w/ 2 Medivacs) or PvP 3-Immortal >=30 army unlock!
  (define protoss-2base-robo-bay-timing-ok?
    (or (>= total-townhalls-incl-pending 3)
        (>= (tb# 'robotics-facility) 2)
        (>= frame 8064) ; pro-data: >=6:00 2-base RoboBay unlock
        protoss-enemy-heavy-bio?
        protoss-anti-mass-caster-active?
        (and (eq? enemy-race 'Protoss) (>= (u# 'immortal) 3) (>= army-supply 30)))) ; pro-data: PvP 3-Immortal 30-supply RoboBay unlock
  (define protoss-pvt-robo-bay-gas-reserve-due?
    (and (eq? race 'Protoss)
         (>= active-bases 2)
         protoss-2base-robo-bay-timing-ok?
         (rb? 'robotics-facility)
         (= (tb# 'robotics-bay) 0)
         (>= army-supply 16)
         (not (and (eq? enemy-race 'Protoss)
                   protoss-pvp-mass-stalker-no-air?
                   (not protoss-mandatory-splash-due?)))
         (or (and (eq? enemy-race 'Terran) (>= (u# 'immortal) 1) (>= gas 75))
             (and (eq? enemy-race 'Protoss)
                  (not protoss-anti-tempest-pvp-due?)
                  (or protoss-mandatory-splash-due?
                      (>= (u# 'immortal) 3)
                      (and (>= (u# 'immortal) 2)
                           (or (and (hash? open-facility-slots) (<= open-robo-slots 0))
                               (>= effective-phase-supply 72))))
                  (>= protoss-total-gw-cnt 4)
                  (>= gas 100)))))
  (define protoss-midgame-robo-bay-due?
    (and (eq? race 'Protoss)
         (memq enemy-race '(Terran Zerg Protoss))
         (>= active-bases 2)
         protoss-2base-robo-bay-timing-ok?
         (rb? 'robotics-facility)
         (= (tb# 'robotics-bay) 0)
         (not enemy-air-dominated-now?)
         (not enemy-heavy-cap-air?)
         (not protoss-cloaked-air-crisis?)
         (not protoss-anti-tempest-pvp-due?)
         (not (and (>= active-bases 3)
                   (tb? 'stargate)
                   (>= (u# 'immortal) 2)
                   (< (u# 'tempest) 4)
                   (let ([tk (+ (eu# 'siege-tank) (eu# 'siege-tank-sieged))]
                         [lb (+ (eu# 'liberator) (eu# 'liberator-ag))]
                         [pf (eb# 'planetary-fortress)])
                     (or (>= (+ tk lb pf) 6)
                         (and (>= tk 4) (or (>= lb 2) (>= pf 1)))))))
         (or protoss-enemy-heavy-bio?
             protoss-pvt-bio-tank-observed?
             (not protoss-aa-priority-active?)
             (and (eq? enemy-race 'Terran)
                  (not enemy-cap-air?)
                  (= enemy-banshee-cnt 0)
                  (or (<= enemy-air-combat-cnt 2)
                      (>= enemy-ground-combat-supply 12)))
             (and (eq? enemy-race 'Protoss)
                  (not enemy-cap-air?)
                  (= (eu# 'void-ray) 0)
                  (= (eu# 'oracle) 0)
                  (<= enemy-air-combat-cnt 2)))
         (not protoss-defer-forge-robobay?)
         (not protoss-robo-bay-unsafe-defer?)
         (not early-proxy-marauder-rush-active?)
         (not under-early-rush-crisis?)
         (not supply-preempt-now?)
         (or (>= army-supply 14) (>= minerals 400))
         (or (>= gas 125) ; physics: Robotics Bay 150G near-ready
             protoss-anti-mass-caster-active?
             protoss-pvt-robo-bay-gas-reserve-due?
             protoss-pvt-bio-tank-observed?
             protoss-mandatory-splash-due?)
         (cond
           [(eq? enemy-race 'Terran) #t]
           [(eq? enemy-race 'Protoss)
            (or protoss-mandatory-splash-due?
                (and (not protoss-pvp-mass-stalker-no-air?)
                     (or (>= (u# 'immortal) 3)
                         (and (>= (u# 'immortal) 2)
                              (or (and (hash? open-facility-slots) (<= open-robo-slots 0))
                                  (>= effective-phase-supply 72))))
                     (>= protoss-total-gw-cnt 4)
                     (>= army-supply 16)))]
           [else
            (or enemy-high-sustain-gnd?
                (and (or (>= (u# 'immortal) 2) (>= frame 10752) (>= (eu#sum 'zergling 'hydralisk 'baneling) 16)) ; pro-data: PvZ RoboBay unlock
                     (or protoss-mandatory-splash-due? (>= (u# 'immortal) 3) (>= effective-phase-supply 72))))]))) ; pro-data: PvZ splash supply floor
  (define (protoss-pvt-robo-bay-defer-forge? nsym)
    (and protoss-midgame-robo-bay-due?
         protoss-pvt-robo-bay-gas-reserve-due?
         (eq? nsym 'forge)
         (not enemy-cloaked-threat-active?)
         (>= gas 100)
         (< minerals 300)))
  (define protoss-colossus-release-for-defense?
    (and (eq? race 'Protoss)
         (not (and protoss-pvt-bio-tank-observed?
                   (= (u# 'colossus) 0)
                   (>= gas 120)
                   (>= army-supply 12)))
         (or (and under-attack? (< gas 180) (< army-supply 20))
             (and (>= minerals 350) (< gas 140) (< army-supply 16)))))
  (define protoss-colossus-core2-gas-guard?
    (and (eq? race 'Protoss)
         (not protoss-colossus-release-for-defense?)
         (memq enemy-race '(Terran Zerg Protoss))
         (rb? 'robotics-facility)
         (rb? 'robotics-bay)
         (not protoss-anti-tempest-pvp-due?)
         (not (and (>= (eu# 'viking-fighter) 5) (>= (u# 'colossus) 1)))
         (or protoss-enemy-heavy-bio?
             protoss-pvt-bio-tank-observed?
             (and (not enemy-air-dominant?)
                  (not protoss-cloaked-air-crisis?)
                  (not protoss-aa-priority-active?))
             (and (memq enemy-race '(Terran Zerg Protoss))
                  (not enemy-cap-air?)
                  (not enemy-air-dominated-now?)
                  (not protoss-cloaked-air-crisis?)
                  (= enemy-banshee-cnt 0)
                  (cond
                    [(eq? enemy-race 'Terran)
                     (or (<= enemy-air-combat-cnt 2)
                         (>= enemy-ground-combat-supply 12))]
                    [(eq? enemy-race 'Protoss)
                     (and (= (eu# 'void-ray) 0) (= (eu# 'oracle) 0) (<= enemy-air-combat-cnt 2))]
                    [else (= enemy-air-combat-cnt 0)])))
         (not early-proxy-marauder-rush-active?)
         (not supply-preempt-now?)
         (< (u# 'colossus) (if (>= (eu# 'viking-fighter) 5) 1 2))
         (not (and (>= active-bases 3)
                   (>= (u# 'colossus) 1)
                   (= (tb# 'robotics-facility) 1)
                   (hash? open-facility-slots)
                   (<= open-robo-slots 0)))
         (>= gas (if (= (u# 'colossus) 0) 40 60))))
  (define protoss-colossus-core2-due?
    (and protoss-midgame-colossus-due?
         protoss-colossus-core2-gas-guard?))
  (define (protoss-colossus-core2-robo-block-sym? nsym)
    (and protoss-colossus-core2-gas-guard?
         (or (eq? nsym 'disruptor)
             (and (eq? nsym 'warp-prism) (= (u# 'colossus) 0))
             (and (eq? nsym 'immortal)
                  (= (u# 'colossus) 0)
                  (>= (u# 'immortal) (if protoss-pvt-bio-tank-observed? 1 2)))
             (and (eq? nsym 'observer)
                  (>= (u# 'observer)
                      (if (and (not protoss-pvt-bio-tank-observed?)
                               (or enemy-cloaked-threat-active?
                                   (>= enemy-widow-mine-cnt-now 2)
                                   (and (hash? raw-mirror-signals)
                                        (>= (safe-exact-int (hash-ref raw-mirror-signals 'enemy-burrow-mine-count 0) 0) 2))))
                          2
                          1))))))
  (define protoss-pvt-anti-tank-immortal-due?
    (and (eq? race 'Protoss)
         (eq? enemy-race 'Terran)
         (>= active-bases 2)
         (>= enemy-siege-tank-cnt 3)
         (< (u# 'immortal) 3)
         (rb? 'robotics-facility)
         (or (not (hash? open-facility-slots)) (> open-robo-slots 0))
         (not (protoss-colossus-core2-robo-block-sym? 'immortal))
         (not enemy-air-dominated-now?)
         (not enemy-heavy-cap-air?)
         (not protoss-cloaked-air-crisis?)
         (not protoss-confirmed-banshee-or-sptl?)
         (not protoss-anti-dt-or-prism-obs1-urgent?)
         (not supply-preempt-now?)
         (not under-early-rush-crisis?)
         (>= supply-left 4)
         (or (>= gas 75) (and (>= gas 50) has-gas-income?))))
  (define (protoss-colossus-core2-defer-sym? nsym)
    (and protoss-colossus-core2-gas-guard?
         (not (and (or protoss-anti-tempest-pvp-due? protoss-pure-tempest-air?)
                   (memq nsym '(stargate stalker blink void-ray tempest gateway twilight-council))))
         (not (and protoss-anti-mass-caster-active? (memq nsym '(twilight-council templar-archive))
                   (or (= (rb# 'robotics-bay) 0) (and (hash? open-facility-slots) (<= open-robo-slots 0)))))
         (or (protoss-colossus-core2-robo-block-sym? nsym)
             (and (memq nsym '(phoenix void-ray))
                  (not enemy-cap-air?) (not enemy-heavy-cap-air?)
                  (not enemy-air-dominated-now?) (not protoss-cloaked-air-crisis?))
             (and protoss-colossus-core2-due?
                  (eq? nsym 'gateway)
                  (>= (tb# 'gateway) 4)
                  (< minerals 450)
                  (or (= (u# 'colossus) 0) (< active-bases 3)))
             (and (< gas 250)
                  (or (and (memq nsym '(stargate stalker immortal sentry adept
                                        templar-archive dark-shrine twilight-council charge blink
                                        gravitic-booster gravitic-boosters observer-gravitic-booster gravitic-drive))
                           (not (and (eq? nsym 'blink) protoss-pvp-blink-priority-due? (>= (u# 'colossus) 1)))
                           (or (< gas 200) (< minerals 300)))
                      (and (eq? nsym 'robotics-facility) (= (u# 'colossus) 0) (>= (tb# 'robotics-facility) 1))
                      (and (eq? nsym 'gateway)
                           (< active-bases 3)
                           (>= (tb# 'gateway) 4)
                           (< minerals 450))
                      (and (eq? nsym 'forge)
                           (not (emergency-cloak-det-boost-info 'forge))
                           (or (< gas 200) (< minerals 450)))
                      (and (eq? nsym 'observer)
                           (not enemy-cloaked-threat-active?)
                           (not protoss-anti-dt-or-prism-obs1-urgent?)
                           (< gas 250))
                      (and protoss-colossus-core2-due?
                           (not protoss-3rd-nexus-oversat-urgent?)
                           (not (and (>= active-bases 4)
                                     (or (> ws-depleting-bases 0) (>= frame 12096))))
                           (eq? nsym 'nexus)
                           (>= total-townhalls-incl-pending 2)
                           (< minerals 450))
                      (and (eq? nsym 'extended-thermal-lance)
                           (or (= (u# 'colossus) 0)
                               (and protoss-colossus-core2-due? (< gas 200)))))))))
  (define protoss-pvp-immortal-cadence-due?
    (and (eq? race 'Protoss)
         (eq? enemy-race 'Protoss)
         (>= total-townhalls-incl-pending 2)
         (not protoss-anti-dt-or-prism-obs1-urgent?)
         protoss-robo-immortal-due?
         (>= (tb# 'gateway) 2)
         (< (u# 'immortal) (if (>= active-bases 3) 10 8))
         (>= workers 22)
         (or (>= gas 50)
             (and (< (u# 'immortal) 4)
                  has-gas-income?
                  (>= minerals 150)))
         (not enemy-air-dominant?)
         (not protoss-anti-tempest-pvp-due?)
         (not protoss-cloaked-air-crisis?)
         (not protoss-urgent-aa-reaper-stalker-due?)
         (not early-ling-rush-defense-active?)
         (not under-early-rush-crisis?)
         (not supply-preempt-now?)
         (not natural-exp-window?)
         (not (and pvp-nat-defer-gate3-cannon2? (>= minerals 300)))
         (not midgame-1base-natural-due?)))
  (define (protoss-pvp-immortal-defer-sym? nsym)
    (and protoss-pvp-immortal-cadence-due?
         (not (and protoss-anti-tempest-pvp-due?
                   (memq nsym '(stargate stalker blink void-ray tempest gateway twilight-council))))
         (not (and protoss-pvp-blink-priority-due? (eq? nsym 'blink)))
         (not (and protoss-pvp-twilight-for-blink-due? (eq? nsym 'twilight-council)))
         (not (and protoss-pvp-forge-for-w1-due? (eq? nsym 'forge)))
         (not (and protoss-mandatory-templar-archive-due? (eq? nsym 'templar-archive)))
         (or (< minerals 350)
             (and (< (u# 'immortal) 4)
                  (< gas 150)))
         (or (memq nsym '(charge blink forge sentry twilight-council templar-archive dark-shrine))
             (and (eq? nsym 'observer)
                  (>= (u# 'observer) 1)
                  (not enemy-cloaked-threat-active?)
                  (not protoss-anti-dt-or-prism-obs1-urgent?))
             (and (or (not under-attack?)
                      (<= enemy-threat-supply army-supply))
                  (rb? 'robotics-facility)
                  (or (and (< (u# 'immortal) 4)
                           (eq? nsym 'stalker)
                           (>= (u# 'stalker) 4)
                           (not protoss-urgent-aa-reaper-stalker-due?)
                           (not enemy-air-dominant?))
                      (and (< (u# 'immortal) 4)
                           (eq? nsym 'zealot)
                           (>= (u# 'zealot) 2)
                           (< minerals 350))
                      (and (eq? nsym 'gateway)
                           (< active-bases 3)
                           (< frame 8064)
                           (>= (tb# 'gateway) (if (< (u# 'immortal) 4) 3 4)))))
             (and (eq? nsym 'nexus)
                  (not protoss-3rd-nexus-oversat-urgent?)
                  (not protoss-peaceful-3rd-nexus-priority-now?)
                  (>= total-townhalls-incl-pending 2)
                  (< (u# 'immortal) 4)))))
  (define (protoss-colossus-defer-zealot-spam? nsym)
    (and (eq? nsym 'zealot)
         (not enemy-swarm-host-active?)
         (not protoss-early-breach-zealot-due?)
         (not protoss-early-rush-zealot-first?)
         (not pvz-early-ling-zealot-pump?)
         (not pvz-first-zealot-wall-due?)
         (or (and protoss-colossus-core2-due?
                  (or (>= (u# 'zealot) 6)
                      (< minerals 400)))
             (and protoss-midgame-robo-bay-due?
                  (not (and protoss-pvt-midgame-chargelot-due?
                            (< (u# 'zealot) 6)
                            (>= minerals 200)))
                  (or (>= (u# 'zealot) 6)
                      (< minerals 250))))))
  (define protoss-early-t2-cap-window?
    (and (eq? race 'Protoss)
         (<= active-bases 2)
         (< frame 5376)
         (< workers 30)
         (< minerals 450)))
  (define protoss-existing-t2-tech-cnt
    (if (eq? race 'Protoss)
        (tb#sum 'robotics-facility 'twilight-council 'stargate)
        0))
  (define (protoss-early-2nd-t2-tech-deferred? nsym [extra-t2-cnt 0])
    (and protoss-early-t2-cap-window?
         (not (and (or protoss-anti-tempest-pvp-due? protoss-pure-tempest-air?)
                   (memq nsym '(stargate twilight-council))))
         (not (and protoss-anti-mass-caster-active?
                   (memq nsym '(twilight-council robotics-facility))))
         (> (+ protoss-existing-t2-tech-cnt extra-t2-cnt) 0)
         (or (eq? nsym 'twilight-council)
             (and (eq? nsym 'robotics-facility)
                  (not enemy-cloaked-threat-active?)
                  (not eff-req-det?)
                  (not early-proxy-marauder-rush-active?)))))
  (define protoss-fast-warpgate-due?
    (and (eq? race 'Protoss)
         (rb? 'cybernetics-core)
         (slot-open? 'cybernetics-core)
         (= (hash-ref total-bldg-counts 'warp-gate 0) 0)
         (not (step-already-satisfied? 'warp-gate-research))
         (not under-early-rush-crisis?)
         (not early-ling-rush-defense-active?)
         (or (not early-proxy-marauder-rush-active?) (and (>= (u# 'stalker) 2) (>= gas 50)))
         (not protoss-early-breach-zealot-due?)
         (not protoss-early-breach-no-tech?)
         (not (and natural-exp-window?
                   (or (not (eq? enemy-race 'Protoss))
                       (>= minerals 200))))
         (not midgame-1base-natural-due?)
         (or (>= gas 25) has-gas-income?)
         (or (not under-attack?)
             (>= army-supply 6)
             (and early-proxy-marauder-rush-active? (>= (u# 'stalker) 2) (>= gas 50)))))
  (define protoss-forge-gated-off?
    (and (eq? race 'Protoss)
         (not protoss-forge-threat-exception?)
         (not (and (>= active-bases 2)
                   (>= army-supply 16)
                   (>= protoss-total-gw-cnt protoss-tech-gw-floor)))))
  (define protoss-early-flood-defer-robo?
    (and (eq? race 'Protoss)
         (< frame 4704)
         (<= protoss-early-breach-combat-cnt 4)
         (not pvp-benign-opening-scout?)
         (not early-proxy-marauder-rush-active?)
         (not (and l85-protoss-proxy-robo-due?
                   (>= (tb# 'shield-battery) 1)
                   (>= protoss-early-breach-combat-cnt 2)
                   (= (eu# 'zergling) 0)
                   (< (eu# 'marine) 4)))
         (not enemy-cloaked-threat-active?)
         (not l85-protoss-confirmed-cloak-or-mine?)
         (not eff-req-det?)
         (or under-attack?
             under-early-rush-crisis?
             early-ling-rush-defense-active?
             (> enemy-threat-supply 0)
             (>= (eu# 'zergling) 6)
             (>= (eu# 'marine) 4))))
  (define protoss-early-flood-battery-due?
    (and protoss-early-flood-defer-robo?
         (< (eu# 'reaper) 2)
         (rb? 'cybernetics-core)
         (rb? 'pylon)
         (= (tb# 'shield-battery) 0)
         (not supply-preempt-now?)))
  (define protoss-early-flood-ranged-sym
    (if (>= gas 50) 'stalker 'adept))
  (define protoss-early-flood-ranged-due?
    (and protoss-early-flood-defer-robo?
         (rb? 'cybernetics-core)
         (> (ready-gw#) 0)
         (or (not (hash? open-facility-slots))
             (> (+ (hash-ref open-facility-slots 'gateway 0)
                   (hash-ref open-facility-slots 'warp-gate 0))
                0))
         (>= supply-left 2)
         (not supply-preempt-now?)
         (or (>= gas 50) (and (>= gas 25) (or (eq? enemy-race 'Zerg) (>= (eu# 'marine) 4))))))
  (define protoss-2base-robo-due?
    (and (eq? race 'Protoss)
         (not protoss-early-flood-defer-robo?)
         (not (and protoss-unwalled-adept-punish-due?
                   (or (< minerals 275) (< gas 125))))
         (not (protoss-early-2nd-t2-tech-deferred? 'robotics-facility))
         (or (>= active-bases 2)
             (>= workers 28)
             (and (eq? enemy-race 'Zerg)
                  (or (>= total-townhalls-incl-pending 2)
                      (>= workers 22)
                      (>= frame 3136))))
         (rb? 'cybernetics-core)
         (= (tb# 'robotics-facility) 0)
         (= (tb# 'stargate) 0)
         (not protoss-aa-stargate-due?)
         (>= gas 75)
         (not under-early-rush-crisis?)
         (not pvz-early-ling-zealot-pump?)
         (or (and (not under-attack?) (<= enemy-threat-supply 0))
             (and (>= army-supply 6) (>= gas 100))
             (and (eq? enemy-race 'Zerg) (>= army-supply 4) (>= gas 100)))))
  (define protoss-pvz-fast-robo-due?
    (and (eq? race 'Protoss)
         (eq? enemy-race 'Zerg)
         (not protoss-early-flood-defer-robo?)
         (not (and protoss-unwalled-adept-punish-due?
                   (or (< minerals 275) (< gas 125))))
         (rb? 'cybernetics-core)
         (= (tb# 'robotics-facility) 0)
         (= (tb# 'stargate) 0)
         (not protoss-aa-stargate-due?)
         (not under-early-rush-crisis?)
         (not early-ling-rush-defense-active?)
         (not pvz-early-ling-zealot-pump?)
         (not protoss-early-breach-zealot-due?)
         (not protoss-early-breach-no-tech?)
         (not supply-preempt-now?)
         (not (and natural-exp-window? (< total-townhalls-incl-pending 2)))
         (or (not (protoss-early-2nd-t2-tech-deferred? 'robotics-facility))
             (>= enemy-roach-ravager-cnt 1)
             (eb? 'roach-warren))
         (or (>= total-townhalls-incl-pending 2)
             (>= workers 22)
             (>= frame 3136)
             (>= enemy-roach-ravager-cnt 1)
             (eb? 'roach-warren))
         (>= gas 75)
         (or (>= gas 100)
             (step-already-satisfied? 'warp-gate-research)
             (> (hash-ref total-bldg-counts 'warp-gate 0) 0))
         (or (and (not under-attack?) (<= enemy-threat-supply 0))
             (>= army-supply 4)
             (>= enemy-roach-ravager-cnt 1))))
  (define (protoss-pvz-fast-robo-defer-sym? nsym)
    (and protoss-pvz-fast-robo-due?
         (or (eq? nsym 'twilight-council)
             (and (eq? nsym 'stalker)
                  (>= (u# 'stalker) 1)
                  (< gas 150)
                  (not under-attack?)
                  (<= enemy-threat-supply 0)
                  (not protoss-urgent-aa-reaper-stalker-due?)))))
  (define protoss-pvz-peaceful-3rd-nexus-due?
    (and (eq? race 'Protoss)
         (eq? enemy-race 'Zerg)
         (= active-bases 2)
         (= total-townhalls-incl-pending 2)
         (not under-attack?)
         (not under-early-rush-crisis?)
         (not early-rush-override-active?)
         (not early-proxy-marauder-rush-active?)
         (not early-enemy-combat-arrived?)
         (not protoss-cloaked-air-crisis?)
         (not protoss-confirmed-banshee-or-sptl?)
         (not protoss-pvz-mass-roach-immortal-lock?)
         (not (and (>= (eu# 'mutalisk) 2) (< (u# 'phoenix) 3)))
         (<= enemy-threat-supply (* 1.25 (max 10 army-supply)))
         (not severe-home-army-deficit?)
         (>= frame 6720)
         (>= workers 36)
         (>= army-supply 10)
         (>= (tb# 'gateway) 3)
         (or (>= minerals 250)
             (and (>= frame 7392)
                  (>= workers 40)
                  (>= (u# 'immortal) 1)
                  (>= minerals 150)))
         (or (>= (u# 'immortal) 1)
             (>= frame 7392))))
  (define protoss-rebound-min-floor (if (and eff-req-aa? (> enemy-threat-supply 0)) 275 220)) ; physics: yield early Nexus escrow while AA emergency drains minerals
  (define protoss-3rd-nexus-pro-due?
    (or protoss-pvz-peaceful-3rd-nexus-due?
        (and (eq? race 'Protoss) active-rebound-3rd? (> (total-gw#) 0)
             (not protoss-cloaked-air-crisis?) (not protoss-confirmed-banshee-or-sptl?)
             (not protoss-pvz-mass-roach-immortal-lock?) (not (and (>= (eu# 'mutalisk) 2) (< (u# 'phoenix) 3)))
             (>= minerals protoss-rebound-min-floor))
        (and (eq? race 'Protoss) (= active-bases 2) (= total-townhalls-incl-pending 2)
             (not under-attack?) (not under-early-rush-crisis?) (not early-rush-override-active?)
             (not early-proxy-marauder-rush-active?) (not early-enemy-combat-arrived?)
             (not protoss-cloaked-air-crisis?) (not protoss-confirmed-banshee-or-sptl?)
             (not protoss-pvz-mass-roach-immortal-lock?) (not (and (>= (eu# 'mutalisk) 2) (< (u# 'phoenix) 3)))
             (<= enemy-threat-supply (* 1.25 (max 10 army-supply)))
             (>= frame 6048) (>= workers 34) (>= army-supply 12) (>= (tb# 'gateway) 3) ; pro-data: 4:30 / 34w Protoss 3rd Nexus curve
             (>= minerals (if (and (>= (tb# 'gateway) 4) (>= workers 40) ; pro-data: 4-GW 40w 3rd Nexus discount across all matchups
                                   (not protoss-midgame-warp-prism-due?)
                                   (or (>= (u# 'immortal) 1) (>= (u# 'colossus) 1) (>= frame 8064))) ; pro-data: 6:00 fallback timing
                              250 275))))) ; physics: Nexus escrow bank floor
  (define protoss-3rd-nexus-yields-to-robo?
    (or protoss-colossus-core2-due? protoss-midgame-colossus-due?
        (and protoss-pvp-immortal-cadence-due? (or (< (u# 'immortal) 2) (< (tb# 'gateway) 4) (< workers 42))) ; pro-data: 42w 2-base saturation cap
        (and (memq enemy-race '(Protoss Terran))
             (or protoss-midgame-robo-bay-due? protoss-pvt-robo-bay-gas-reserve-due?)
             (rb? 'robotics-facility) (= (tb# 'robotics-bay) 0) (>= gas 150) (< minerals 300)) ; physics: RoboBay 150M/150G reserve floor
        (and protoss-robo-immortal-due?
             (or protoss-heavy-armored-ground-immortal-needed?
                 (and (not protoss-pvz-peaceful-3rd-nexus-due?) (= (u# 'immortal) 0) (>= gas 100)))))) ; physics: Immortal 100G cost
  (define protoss-peaceful-3rd-nexus-priority-now?
    (and protoss-3rd-nexus-pro-due? (not protoss-3rd-nexus-yields-to-robo?)
         (or protoss-pvz-peaceful-3rd-nexus-due?
             (and (>= (tb# 'gateway) 4) (>= workers 40) (>= minerals 250) ; pro-data: 40w 4-GW 3rd Nexus priority
                  (not (and protoss-midgame-warp-prism-due? (< frame 7392))) ; pro-data: pre-5:30 Warp Prism window
                  (or (>= (u# 'immortal) 1) (>= (u# 'colossus) 1) (>= frame 8064)))))) ; pro-data: 6:00 fallback timing
  (define protoss-3rd-nexus-oversat-urgent?
    (and (eq? race 'Protoss) (= active-bases 2) (= total-townhalls-incl-pending 2)
         (or (>= workers 45) ; physics: >=45 Probes exceeds 44-slot 2-base physical capacity (32M+12G)
             (and (>= workers 44) (>= minerals 275) ; physics: 44w full 2-base saturation + >=275M near-ready Nexus
                  (not (and (>= (eu# 'mutalisk) 2) (< (u# 'phoenix) 3)))))
         (>= army-supply 16) (not severe-home-army-deficit?) ; pro-data: 16 army supply defended 2-base floor
         (not (and protoss-colossus-core2-gas-guard? (= (u# 'colossus) 0) (>= gas 60) (< workers 46))) ; physics: yield only <46w for Colossus #1
         (not under-attack?) (not under-early-rush-crisis?) (not early-rush-override-active?)
         (not early-ling-rush-defense-active?) (not early-proxy-marauder-rush-active?)
         (or (not protoss-cloaked-air-crisis?)
             (and (not enemy-cloaked-threat-active?) (= enemy-banshee-cnt 0) (>= (u# 'stalker) 8))) ; pro-data: >=8 Stalkers AA cover
         (not protoss-confirmed-banshee-or-sptl?)
         (not (and enemy-cloaked-threat-active? (= (u# 'observer) 0)))
         (or (>= workers 44) ; physics: at >=44w 2-base hard cap, 3rd Nexus economy is mandatory even vs Skytoss/Roach
             (and (not protoss-anti-tempest-pvp-due?)
                  (or (not enemy-air-dominated-now?) (and (>= (u# 'stalker) 10) (not enemy-heavy-cap-air?)))
                  (not enemy-heavy-cap-air?)
                  (or (not protoss-pvz-mass-roach-immortal-lock?) (>= (u# 'immortal) 2)))) ; pro-data: >=2 Immortals anchor vs Roach
         (<= enemy-threat-supply (* 1.25 (max 16 army-supply)))))
  (define protoss-twilight-upg-count
    (if (eq? race 'Protoss)
        (+ (if (or (has-upgrade-sym? 'blink researched-upgrades) (has-upgrade-sym? 'blink pending-upgrades)) 1 0)
           (if (or (has-upgrade-sym? 'charge researched-upgrades) (has-upgrade-sym? 'charge pending-upgrades)) 1 0)
           (if (or (has-upgrade-sym? 'resonating-glaives researched-upgrades) (has-upgrade-sym? 'resonating-glaives pending-upgrades)) 1 0))
        0))
  (define protoss-idle-robo-immortal-cadence-due?
    (and (eq? race 'Protoss) protoss-robo-immortal-due? (< (u# 'immortal) 3)
         (not supply-preempt-now?) (not early-worker-rush-active?) (not early-ling-rush-defense-active?)
         (not protoss-early-breach-zealot-due?) (not protoss-anti-dt-or-prism-obs1-urgent?)
         (not (and (eq? enemy-race 'Terran) (= (u# 'observer) 0)
                   (or enemy-cloaked-threat-active? (> enemy-widow-mine-cnt-now 0))))
         (not enemy-air-dominant?) (not enemy-heavy-cap-air?) (not protoss-cloaked-air-crisis?)
         (not (and (or protoss-peaceful-3rd-nexus-priority-now? protoss-3rd-nexus-oversat-urgent?)
                   (not protoss-3rd-nexus-yields-to-robo?) (>= (u# 'immortal) 1) (>= minerals 250))) ; physics: 250M 3rd Nexus escrow yield
         (>= minerals 100) (or (>= gas 75) (and (>= gas 50) has-gas-income?)) (>= supply-left 4))) ; physics: Immortal 275M/100G/4sup pre-bank
  (define (protoss-idle-robo-immortal-defer-sym? nsym)
    (and protoss-idle-robo-immortal-cadence-due?
         (not protoss-pvp-anti-phoenix-active?)
         (not (emergency-cloak-det-boost-info nsym))
         (or (< minerals 350) (< gas 150))
         (or (eq? nsym 'twilight-council)
             (and (eq? nsym 'forge)
                  (not enemy-cloaked-threat-active?)
                  (not protoss-confirmed-dt-shrine-threat?))
             (and (eq? nsym 'robotics-bay) (< (u# 'immortal) 1))
             (and (memq nsym '(blink charge resonating-glaives))
                  (or (= (u# 'immortal) 0) (>= protoss-twilight-upg-count 1)))
             (and (eq? nsym 'stalker)
                  (< (u# 'immortal) 2)
                  (>= (u# 'stalker) 4)
                  (< gas 150)
                  (< enemy-air-combat-cnt 3)
                  (not (and under-attack?
                            (> enemy-threat-supply army-supply)
                            (>= (u# 'immortal) 1)
                            (< gas 100)))
                  (not enemy-air-dominant?)
                  (not protoss-cloaked-air-crisis?)))))
  (define protoss-gw-core-tech-hold-active?
    (and (eq? race 'Protoss)
         (< active-bases 3)
         (not protoss-anti-tempest-pvp-due?)
         (not (and (>= frame 8064) (>= workers 34)))
         (< minerals 400)
         (or protoss-pvp-immortal-cadence-due?
             protoss-colossus-core2-due?
             protoss-3rd-nexus-pro-due?
             protoss-3rd-nexus-oversat-urgent?
             (and (eq? enemy-race 'Protoss) (< (u# 'immortal) 4))
             (and (tb? 'robotics-bay) (< (u# 'colossus) 2))
             (and (< frame 6720)
                  (< minerals 350)))))
  (define protoss-gw-scale-defer-for-core-tech?
    (and protoss-gw-core-tech-hold-active? (>= (tb# 'gateway) 4)))
  (define l86-enemy-turtle-post
    (if (hash? raw-mirror-signals)
        (let ([v (hash-ref raw-mirror-signals 'enemy-turtle-posterior 0.0)])
          (if (real? v) (exact->inexact v) 0.0))
        0.0))
  (define l86-win-prob
    (if (hash? raw-mirror-signals)
        (let ([v (hash-ref raw-mirror-signals 'win-prob 0.50)])
          (if (real? v) (exact->inexact v) 0.50))
        0.50))
  (define l86-direct-static-def-cnt
    (+ (eb# 'bunker)
       (eb# 'shield-battery)
       (eb# 'photon-cannon)
       (eb# 'spine-crawler)
       (* 2 (eb# 'planetary-fortress))
       (if (>= (+ (eb# 'missile-turret) (eb# 'spore-crawler)) 4)
           2
           0)))
  (define l86-direct-burrow-mine-cnt (+ (eu# 'widow-mine) (eu# 'lurker)))
  (define l86-direct-siege-zone-cnt
    (+ l86-direct-burrow-mine-cnt
       (if (hash? enemy-u-counts)
           (+ (safe-exact-int (hash-ref enemy-u-counts 'siege-tank-sieged 0) 0)
              (safe-exact-int (hash-ref enemy-u-counts 'liberator-ag 0) 0))
           0)
       (eu# 'tempest)
       (eu# 'swarm-host)))
  (define l86-eff-static-def-cnt
    (max l86-direct-static-def-cnt
         (if (hash? raw-mirror-signals)
             (safe-exact-int (hash-ref raw-mirror-signals 'enemy-static-def-count 0) 0)
             0)))
  (define l86-eff-burrow-mine-cnt
    (max l86-direct-burrow-mine-cnt
         (if (hash? raw-mirror-signals)
             (safe-exact-int (hash-ref raw-mirror-signals 'enemy-burrow-mine-count 0) 0)
             0)))
  (define l86-eff-siege-or-turtle-cnt
    (max l86-direct-siege-zone-cnt
         (if (hash? raw-mirror-signals)
             (safe-exact-int (hash-ref raw-mirror-signals 'enemy-siege-or-turtle-count 0) 0)
             0)))
  (define l86-enemy-confirmed-bases
    (max (eb#sum 'nexus 'command-center 'orbital-command 'planetary-fortress 'hatchery 'lair 'hive)
         (if (hash? raw-mirror-signals)
             (max (safe-exact-int (hash-ref raw-mirror-signals 'enemy-confirmed-bases 0) 0)
                  (safe-exact-int (hash-ref raw-mirror-signals 'enemy-bases 0) 0))
             0)))
  (define l86-enemy-estimated-bases
    (max l86-enemy-confirmed-bases
         (if (hash? raw-mirror-signals)
             (safe-exact-int (hash-ref raw-mirror-signals 'enemy-estimated-bases 0) 0)
             0)))
  (define ready-townhalls-now (rb# race-expand-sym))
  (define pending-townhalls
    (if (> ready-townhalls-now 0)
        (max 0 (- total-townhalls-incl-pending ready-townhalls-now))
        0))
  (define l86-safe-expand-env?
    (and (not under-attack?)
         (not under-early-rush-crisis?)
         (not early-rush-override-active?)
         (not early-worker-rush-active?)
         (not early-ling-rush-defense-active?)
         (not early-proxy-marauder-rush-active?)
         (not zero-townhall-rebuild-due?)
         (< mirror-rush-prob 0.45)
         (<= enemy-threat-supply (* 0.80 (max 12 army-supply)))))
  (define l86-anti-turtle-expand-pressure?
    (and l86-safe-expand-env?
         (>= frame 8736)
         (or (>= l86-enemy-turtle-post 0.45)
             (>= l86-eff-static-def-cnt 4)
             (>= (eb# 'planetary-fortress) 1)
             (>= l86-eff-siege-or-turtle-cnt 6)
             (and (>= l86-eff-siege-or-turtle-cnt 4)
                  (>= l86-eff-static-def-cnt 2))
             (and (>= l86-enemy-confirmed-bases 3)
                  (>= l86-enemy-confirmed-bases (+ active-bases 1)))
             (and (>= frame 11424)
                  (< mirror-rush-prob 0.35)
                  (>= l86-enemy-estimated-bases 4)
                  (>= l86-enemy-estimated-bases (+ active-bases 1)))
             (> ws-depleting-bases 0)
             (and (>= frame 9408)
                  (>= l86-win-prob 0.70)
                  (<= enemy-threat-supply (* 0.40 (max 10 army-supply)))))))
  (define (l86-gas-rich-defer-extra-gas? nsym)
    (and (not zero-townhall-rebuild-due?)
         (memq nsym '(assimilator refinery extractor))
         (let ([cur-gas-bldgs (tb# nsym)])
           (and (>= cur-gas-bldgs 2)
                (or (and (>= gas 275) (< minerals 300))
                    (and (>= cur-gas-bldgs (max 2 (- (* 2 active-bases) 1)))
                         (>= gas 200)
                         (< minerals 250)))))))
  (define protoss-4th-nexus-anti-turtle-due?
    (and (eq? race 'Protoss)
         (= active-bases 3)
         (= total-townhalls-incl-pending 3)
         (= pending-townhalls 0)
         l86-safe-expand-env?
         has-protoss-mid-tech?
         (not protoss-anti-tempest-pvp-due?)
         (not protoss-cloaked-air-crisis?)
         (not enemy-heavy-cap-air?)
         (not (and (not l86-anti-turtle-expand-pressure?)
                   (= ws-depleting-bases 0)
                   (not (and (>= gas 500) (< minerals 250)))
                   (or protoss-pvt-anti-bio-lance-due?
                       protoss-pvt-2nd-robo-due?)))
         (>= (tb# 'gateway) 4)
         (>= workers 52)
         (or (>= army-supply 32)
             (and (> ws-depleting-bases 0) (>= army-supply 24)))
         (or (>= frame 10080)
             (and (>= frame 9408) l86-anti-turtle-expand-pressure?)
             (> ws-depleting-bases 0))
         (>= minerals 225)))
  (define protoss-5th-nexus-due?
    (and (eq? race 'Protoss)
         (>= active-bases 4)
         (= total-townhalls-incl-pending 4)
         (= pending-townhalls 0)
         l86-safe-expand-env?
         has-protoss-mid-tech?
         (not protoss-anti-tempest-pvp-due?)
         (not protoss-cloaked-air-crisis?)
         (not enemy-heavy-cap-air?)
         (>= (tb# 'gateway) 6)
         (>= workers 56)
         (>= army-supply 48)
         (or (>= frame 13440)
             (and (>= frame 12096) l86-anti-turtle-expand-pressure?)
             (>= ws-depleting-bases 1))
         (>= minerals 250)))
  (define protoss-6th-nexus-due?
    (and (eq? race 'Protoss)
         (>= active-bases 5)
         (= total-townhalls-incl-pending 5)
         (= pending-townhalls 0)
         l86-safe-expand-env?
         has-protoss-mid-tech?
         (not protoss-anti-tempest-pvp-due?)
         (not protoss-cloaked-air-crisis?)
         (not enemy-heavy-cap-air?)
         (>= (tb# 'gateway) 6)
         (>= workers 55)
         (>= army-supply 64)
         (or (>= frame 16800)
             (and (>= frame 15456) l86-anti-turtle-expand-pressure?)
             (>= ws-depleting-bases 2))
         (>= minerals 250)))
  (define protoss-l86-late-nexus-due?
    (or protoss-4th-nexus-anti-turtle-due?
        protoss-5th-nexus-due?
        protoss-6th-nexus-due?))
  ;; Cap Protoss Nexuses smoothly at 6 (7 if >=3 depleting bases), allowing 5th/6th when due.
  (define protoss-5th-plus-nexus-capped?
    (and (eq? race 'Protoss)
         (or (>= total-townhalls-incl-pending (if (>= ws-depleting-bases 3) 7 6))
             (and (>= total-townhalls-incl-pending 4)
                  (> pending-townhalls 0))
             (and (>= total-townhalls-incl-pending 4)
                  (not protoss-5th-nexus-due?)
                  (not protoss-6th-nexus-due?)
                  (or (< (tb# 'gateway) 8) (< army-supply 75))))))
  (define protoss-gw-army-cap-now
    (cond
      [(or protoss-anti-tempest-pvp-due?
           enemy-cap-air?
           (>= minerals 800)
           (>= army-supply 32))
       protoss-gateway-hard-cap]
      [(or (>= minerals 650)
           (>= army-supply 20))
       (min 6 protoss-gateway-hard-cap)]
      [else
       (min 4 protoss-gateway-hard-cap)]))
  (define protoss-peaceful-pvt-no-static-def?
    (and (eq? race 'Protoss)
         (eq? enemy-race 'Terran)
         (not under-attack?)
         (not under-early-rush-crisis?)
         (not early-rush-override-active?)
         (not early-worker-rush-active?)
         (not early-proxy-marauder-rush-active?)
         (not l85-protoss-proxy-def-active?)
         (not pvt-fast-kiter-threat?)
         (not enemy-cloaked-threat-active?)
         (not protoss-cloaked-air-crisis?)
         (not protoss-confirmed-banshee-or-sptl?)
         (not eff-req-det?)
         (not enemy-cap-air?)
         (not opp-cap-air-override?)
         (not enemy-air-dominant?)
         (= enemy-reaper-cnt 0)
         (= (eu# 'medivac) 0)
         (= (eu# 'widow-mine) 0)
         (= (eu# 'liberator) 0)
         (< mirror-rush-prob 0.40)
         (<= enemy-threat-supply 0)
         (< minerals 700)))
  ;; Scale Protoss Gateways cleanly: 4 on 2b (>= 24w / 3:00), 6 on 2-3b (>= 32w / 4:30), 8 on 3b (>= 7:00)!
  (define protoss-midgame-gateway-scale-due?
    (and (eq? race 'Protoss)
         (not protoss-gw-scale-defer-for-core-tech?)
         (not (and (< army-supply 4)
                   (> open-gw-slots-live 0)
                   (< minerals 200)))
         (not (and under-attack?
                   (> enemy-threat-supply army-supply)
                   (> open-gw-slots-live 0)))
         (or (>= active-bases 2)
             (and (>= frame 4032)
                  (>= workers 22)
                  (or under-attack? (> enemy-threat-supply 0) (>= minerals 350))))
         (rb? 'cybernetics-core)
         (not under-early-rush-crisis?)
         (not early-rush-override-active?)
         (not pvz-early-ling-zealot-pump?)
         (>= workers 22)
         (or (tb? 'robotics-facility)
             (tb? 'stargate)
             protoss-anti-tempest-pvp-due?
             (>= frame 4480)
             (>= workers 26))
         (let* ([cur-gw (tb# 'gateway)]
                [open-gw open-gw-slots-live]
                [tgt-gw (min protoss-gw-army-cap-now
                             (cond
                               [(and (or (>= active-bases 3)
                                         (and (>= workers 52) (>= minerals 350)))
                                     (or (< cur-gw 6)
                                         (>= frame 9408)
                                         (>= (u# 'immortal) 2)
                                         (>= (u# 'colossus) 1)
                                         (>= (u# 'disruptor) 1)
                                         (>= (u# 'archon) 1)
                                         (>= minerals 400)
                                         protoss-anti-tempest-pvp-due?))
                                8]
                               [(or protoss-anti-tempest-pvp-due?
                                    (>= active-bases 3)
                                    (and (>= active-bases 2) (>= workers 32))
                                    (and (>= active-bases 2) (>= frame 6048) (>= workers 28))
                                    (and (>= workers 40) (>= minerals 300)))
                                6]
                               [(or (>= workers 24) (>= frame 4032))
                                4]
                               [else 3]))])
           (and (< cur-gw tgt-gw)
                (not (and (>= cur-gw 5)
                          (< active-bases 3)
                          (< frame 6720)
                          (not protoss-anti-tempest-pvp-due?)
                          (= (tb# 'forge) 0)
                          (not protoss-forge-gated-off?)))
                (or (<= open-gw 0)
                    (and (< cur-gw 4) (or (and (<= open-gw 1) (>= minerals 100)) (>= minerals 150)))
                    (and (< cur-gw 6) (>= active-bases 2) (>= workers 28)
                         (or (and (<= open-gw 1) (>= minerals 125)) (>= minerals 150)))
                    (and protoss-anti-tempest-pvp-due? (<= open-gw 1) (>= minerals 175))
                    (and (>= active-bases 3) (< cur-gw 8) (>= minerals 150))
                    (and (<= open-gw 1) (< cur-gw 6) (>= minerals 150))
                    (>= minerals (if (< cur-gw 6) 200 250)))))))
  (define (protoss-gw-scale-defer-tech-sym? nsym)
    (let ([cur-gw (tb# 'gateway)])
      (and protoss-midgame-gateway-scale-due?
           (>= active-bases 2)
           (>= workers 28)
           (< cur-gw 6)
           (< minerals 400)
           (not enemy-cloaked-threat-active?)
           (not protoss-confirmed-dt-shrine-threat?)
           (not (emergency-cloak-det-boost-info nsym))
           (or (and (eq? nsym 'robotics-facility) (>= (tb# 'robotics-facility) 1))
               (and (eq? nsym 'robotics-bay) (< cur-gw 4))
               (and (eq? nsym 'forge) (< cur-gw 5))
               (and (memq nsym '(blink charge resonating-glaives))
                    (>= protoss-twilight-upg-count 1))))))
  (define zerg-air-tech-needed?
    (or enemy-cap-air? opp-cap-air-override? eff-req-aa? keep-spire-aa?
        zvp-stargate-threat? enemy-air-dominant? (> enemy-air-combat-cnt 0)
        zerg-lifted-terran-closeout? enemy-swarm-host-active?))
  (define (zerg-quad-tech-deferred-sym? nsym)
    (and (eq? race 'Zerg)
         (not (and (>= active-bases 3) ; pro-data: >=3 active bases Zerg T3 economy
                   has-lair-or-hive-ready?
                   (>= enemy-siege-tank-cnt 4) ; pro-data: >=4 enemy Siege Tanks unlock Pit/Spire
                   (memq nsym '(infestation-pit spire))))
         (or (< total-townhalls-incl-pending 3)
             (< army-supply 20)
             (and (eq? nsym 'spire) (tb? 'hydralisk-den) (< army-supply 24)))
         (or (and (eq? nsym 'lurker-den) (not enemy-sustain-gnd?))
             (memq nsym '(infestation-pit burrow))
             (and (eq? nsym 'evolution-chamber) (>= (tb# 'evolution-chamber) 1))
             (and (eq? nsym 'spire)
                  (not zerg-anti-lib-banshee-spire-due?)
                  (if (tb? 'hydralisk-den)
                      (not (or enemy-cap-air? opp-cap-air-override? enemy-air-dominant? zerg-cap-air-spire-due? zerg-lifted-spire-due? enemy-swarm-host-active?))
                      (not zerg-air-tech-needed?))))))
  (define zerg-5th-6th-hatch-anti-turtle-due?
    (and (eq? race 'Zerg)
         (= pending-townhalls 0)
         l86-safe-expand-env?
         (not zerg-midgame-enemy-army-drone-brake?)
         (or (and (>= active-bases 4)
                  (= total-townhalls-incl-pending 4)
                  (>= frame 12096)
                  (>= workers 56)
                  (>= army-supply (if (or l86-anti-turtle-expand-pressure? (>= ws-depleting-bases 1)) 26 30))
                  (or (>= frame 13440) l86-anti-turtle-expand-pressure? (>= ws-depleting-bases 1)))
             (and (>= active-bases 5)
                  (= total-townhalls-incl-pending 5)
                  (>= frame 15456)
                  (>= workers 56)
                  (>= army-supply 36)
                  (or (>= frame 16800) l86-anti-turtle-expand-pressure? (>= ws-depleting-bases 2))))))
  (define zerg-hard-hatch-cap?
    (and (eq? race 'Zerg)
         (>= total-townhalls-incl-pending
             (if (and l86-safe-expand-env?
                      (or (>= frame 16800)
                          (>= ws-depleting-bases 2)
                          l86-anti-turtle-expand-pressure?))
                 7
                 6))))
  (define zerg-4base-hatch-capped?
    (or zerg-hard-hatch-cap?
        (and (eq? race 'Zerg)
             (>= total-townhalls-incl-pending 4)
             (> pending-townhalls 0))
        (and (eq? race 'Zerg)
             (not zerg-5th-6th-hatch-anti-turtle-due?)
             (>= (max active-bases total-townhalls-incl-pending) 4)
             (< army-supply 45))))
  (define zerg-2base-second-t15-tech-blocked?
    (and (eq? race 'Zerg)
         (or (< active-bases 3)
             (< army-supply 24))))
  (define zerg-zvz-heavy-roach-enemy?
    (and (eq? race 'Zerg)
         (eq? enemy-race 'Zerg)
         (>= enemy-roach-ravager-cnt 8)
         (= enemy-air-combat-cnt 0)
         (not enemy-cloaked-threat-active?)
         (not enemy-air-dominated-now?)))
  (define (zerg-zvz-heavy-roach-deferred-sym? nsym)
    (and zerg-zvz-heavy-roach-enemy?
         (not (emergency-cloak-det-boost-info nsym))
         (or (memq nsym '(baneling-nest baneling
                          zerg-melee-weapons-1 zerg-melee-weapons-2 zerg-melee-weapons-3))
             (and (eq? nsym 'spine-crawler) (>= (tb# 'spine-crawler) 1))
             (and (eq? nsym 'spore-crawler) (>= (tb# 'spore-crawler) 1))
             (and (eq? nsym 'zergling) (rb? 'roach-warren) (or (>= gas 25) (>= (u# 'zergling) 10))))))
  (define zerg-zvz-heavy-roach-rw-due?
    (and zerg-zvz-heavy-roach-enemy? (= (tb# 'roach-warren) 0) (rb? 'spawning-pool)))
  (define zerg-zvz-heavy-roach-unit-due?
    (and zerg-zvz-heavy-roach-enemy?
         (rb? 'roach-warren)
         (< (+ (u# 'roach) (u# 'ravager)) 8)
         (= (rb# 'hydralisk-den) 0)
         (not zerg-zvz-midgame-hydraden-due?)
         (not supply-preempt-now?)))
  (define zerg-3rd-hatch-pro-due?
    (and (eq? race 'Zerg) (= active-bases 2) (= total-townhalls-incl-pending 2)
         (not (and zerg-unwalled-speedling-punish-due? (< minerals 450)))
         (not under-attack?) (not under-early-rush-crisis?)
         (or (not early-enemy-combat-arrived?) (<= enemy-threat-supply 2) active-rebound-3rd?)
         (or active-rebound-3rd? (<= enemy-threat-supply (* 1.25 (max 6 army-supply))))
         (tb? 'spawning-pool)
         (if (memq enemy-race '(Protoss Terran))
             (or (>= workers 24) (and (>= frame 3808) (>= workers 22))) ; pro-data: ZvP/ZvT 2:50 3rd Hatchery curve
             (or (>= workers 28) (and (>= frame 4032) (>= workers 24)))))) ; pro-data: ZvZ 3:00 3rd Hatchery curve
  (define zerg-4th-hatch-pro-due?
    (and (eq? race 'Zerg) (= active-bases 3) (= total-townhalls-incl-pending 3)
         (not under-attack?) (not under-early-rush-crisis?) (not early-rush-override-active?)
         (not zerg-midgame-enemy-army-drone-brake?) (not zerg-4base-hatch-capped?)
         (or (not zerg-midgame-floor-defer-hatch4?) (and l86-anti-turtle-expand-pressure? (>= workers 54))) ; pro-data: 54w 3-base saturation
         (<= enemy-threat-supply (* 0.85 (max 10 army-supply))) (>= frame 9072) (>= workers 54) ; pro-data: 6:45 / 54w 4th Hatchery curve
         (>= army-supply (if l86-anti-turtle-expand-pressure? 22 28)))) ; pro-data: 4th Hatchery army floor
  (define zerg-zvp-peaceful-3rd-hatch-ready?
    (and (eq? race 'Zerg) (eq? enemy-race 'Protoss) zerg-3rd-hatch-pro-due?
         (not under-attack?) (not under-early-rush-crisis?) (not early-rush-override-active?)
         (>= frame 4368) (>= workers 28) (<= enemy-threat-supply (* 0.75 army-supply)) ; pro-data: 3:15 / 28w peaceful ZvP 3rd Hatch
         (or (tb? 'roach-warren) (and (>= frame 4704) (>= minerals 180))))) ; pro-data: 3:30 / 180M ZvP 3rd Hatch unlock
  (define zerg-zvt-peaceful-3rd-hatch-ready?
    (and (eq? race 'Zerg) (eq? enemy-race 'Terran) zerg-3rd-hatch-pro-due?
         (not under-attack?) (not under-early-rush-crisis?) (not early-rush-override-active?)
         (<= enemy-threat-supply 2) (>= workers 26) ; pro-data: 2-base ZvT 3rd Hatchery worker trigger
         (>= frame (SC2-SECONDS->FRAMES 165.0)))) ; pro-data: 2:45 peaceful ZvT 3rd Hatch
  (define zerg-3rd-hatch-rw-ready-or-early?
    (or (eq? enemy-race 'Zerg) (< frame 2688) (tb? 'roach-warren) (tb? 'hydralisk-den) ; pro-data: pre-2:00 hatch-first window
        (>= workers 36) ; physics: >=36 Drones exceeds 32-Drone 2-base mineral saturation
        active-rebound-3rd? zerg-zvp-peaceful-3rd-hatch-ready? zerg-zvt-peaceful-3rd-hatch-ready?))
  (define zerg-3rd-hatch-pro-u
    (if (and zerg-3rd-hatch-pro-due? zerg-3rd-hatch-rw-ready-or-early?
             (not zerg-anti-bio-baneling-nest-due?)
             (or active-rebound-3rd? (memq enemy-race '(Protoss Terran)))
             (or (tb? 'roach-warren) (tb? 'hydralisk-den) (>= minerals 160) (>= workers 26) (>= frame 3920))) ; pro-data: 2:55 / 26w / 160M Zerg 3rd Hatch
        608.0
        505.0))
  ;; Defer premature unpressured 2-base BanelingNest (< 4:30 unless early Bio/Zealot/Adept/Ling pressure),
  ;; EvolutionChamber (< 3 bases & < 5:00), and Lair (< 3 bases & < 5:00 unless air/cloak threat) behind 3rd Hatch!
  (define zerg-early-light-ground-pressure?
    (and (eq? race 'Zerg)
         (or zerg-enemy-heavy-bio?
             (>= (eu#sum 'marine 'zealot 'adept 'zergling) 4)
             under-attack?
             under-early-rush-crisis?
             early-ling-rush-defense-active?)))
  (define zerg-2base-defer-baneling-nest?
    (and (eq? race 'Zerg)
         (memq enemy-race '(Protoss Terran Random Unknown))
         (not zerg-early-light-ground-pressure?)
         (not zerg-anti-bio-baneling-nest-due?)
         (or (< frame 6048)
             (and (< total-townhalls-incl-pending 3) (< frame 7392)))))
  (define zerg-2base-defer-evo-for-3rd-hatch?
    (and (eq? race 'Zerg)
         (memq enemy-race '(Protoss Terran))
         (< total-townhalls-incl-pending 3)
         (or (< frame 6720)
             (< workers 36))
         (not under-attack?)
         (not under-early-rush-crisis?)
         (not zerg-cloaked-air-crisis?)
         (not enemy-air-dominant?)))
  (define zerg-zvt-early-lair-due?
    (and (eq? race 'Zerg)
         (eq? enemy-race 'Terran)
         (>= active-bases 2)
         (>= workers 26)
         (>= frame 3696)
         (>= gas 75) ; physics: Lair 100G escrow window
         (rb? 'spawning-pool)
         (rb? 'hatchery)
         (= (tb# 'lair) 0)
         (= (tb# 'hive) 0)
         (or (>= army-supply 8) (tb? 'roach-warren))
         (< enemy-reaper-cnt 2)
         (not under-attack?)
         (not early-rush-override-active?)
         (not zerg-anti-bio-baneling-nest-due?)
         (not supply-preempt-now?)
         (not under-early-rush-crisis?)
         (not early-worker-rush-active?)
         (not early-ling-rush-defense-active?)
         (<= enemy-threat-supply (max 4.0 army-supply))
         (not (and (< total-townhalls-incl-pending 3) (>= frame 10000) (>= gas 600) (< minerals 400)))))
  (define zerg-2base-defer-lair-for-3rd-hatch?
    (and (eq? race 'Zerg)
         (memq enemy-race '(Protoss Terran))
         (< total-townhalls-incl-pending 3)
         (< frame 6720)
         (not zerg-zvt-early-lair-due?)
         (not zerg-anti-lib-banshee-lair-due?)
         (not zerg-cloaked-air-crisis?)
         (not zerg-zvt-banshee-aa-rush?)
         (not zerg-zvp-dt-lair-due?)
         (not zerg-cap-air-spire-due?)
         (not (dyn-plan-ctx-keep-spire-aa? dp-ctx))
         (not enemy-air-dominant?)
         (not enemy-cap-air?)
         (not opp-cap-air-override?)
         (not eff-req-aa?)
         (not eff-req-det?)
         (not enemy-cloaked-threat-active?)))
  (define (zerg-2base-3rd-hatch-deferred-sym? sym)
    (define nsym (normalize-brain-sym sym))
    (or (and zerg-2base-defer-baneling-nest? (eq? nsym 'baneling-nest))
        (and zerg-2base-defer-evo-for-3rd-hatch? (eq? nsym 'evolution-chamber))
        (and zerg-2base-defer-lair-for-3rd-hatch? (eq? nsym 'lair))))
  (define zerg-late-low-min-high-gas-3rd-hatch-due?
    (and (eq? race 'Zerg)
         (< total-townhalls-incl-pending 3)
         (>= frame 10000)
         (>= gas 600)
         (< minerals 400)
         (not under-early-rush-crisis?)
         (not (and under-attack? (> enemy-threat-supply army-supply)))))
  (define zerg-excess-gas-spend-due?
    (and (eq? race 'Zerg)
         (>= gas 600)
         (not under-early-rush-crisis?)))
  (define (zerg-late-3rd-hatch-suppressed? nsym act)
    (and zerg-late-low-min-high-gas-3rd-hatch-due?
         (< minerals 300)
         (or (memq nsym '(lair evolution-chamber spine-crawler))
             (and (eq? nsym 'spore-crawler) (or (not enemy-cloaked-threat-active?) (tb? 'spore-crawler)))
             (and (pair? act) (eq? (car act) 'research)))))
  (define zerg-early-pro-queen-due?
    (and (eq? race 'Zerg)
         (rb? 'spawning-pool)
         (not under-attack?)
         (not under-early-rush-crisis?)
         (<= enemy-threat-supply 0)
         (>= workers 16)
         (< (u# 'queen) zerg-early-pro-queen-target)))
  (define zerg-post-hatch-pool-due?
    (and (eq? race 'Zerg)
         (>= total-townhalls-incl-pending 2)
         (= (tb# 'spawning-pool) 0)
         (or (tb? 'extractor)
             (>= supply-used 18))))
  (define zerg-macro-lair-due?
    (and (eq? race 'Zerg)
         (not zerg-2base-defer-lair-for-3rd-hatch?)
         (>= active-bases 2)
         (or (>= workers 32) (>= frame 4480))
         (rb? 'spawning-pool)
         (rb? 'hatchery)
         (= (tb# 'lair) 0)
         (= (tb# 'hive) 0)
         (not under-attack?)
         (not crisis-defer?)))
  (define zerg-bo-lair-due?
    (and (eq? race 'Zerg) bo-goal-sym (same-brain-sym? 'lair bo-goal-sym)
         (rb? 'spawning-pool) (rb? 'hatchery) (= (tb# 'lair) 0) (= (tb# 'hive) 0)
         (not zerg-2base-defer-lair-for-3rd-hatch?)
         (not under-early-rush-crisis?) (not early-worker-rush-active?) (not early-ling-rush-defense-active?)
         (not (and under-attack? (> enemy-threat-supply army-supply)))))
  (define zerg-midgame-extractor-due?
    (and (eq? race 'Zerg)
         (not zerg-tight-supply-block-preempt?)
         (>= active-bases 2)
         (not under-attack?)
         (not crisis-defer?)
         (< gas 250)
         (let ([cur-ext (tb# 'extractor)])
           (and (gas-building-cap-ok? cur-ext active-bases)
                (or (and (< cur-ext 2) (>= workers 30))
                    (and (< cur-ext 3) (>= workers 40)))))))
  (define terran-overdue-first-factory-unlock?
    (and (eq? race 'Terran)
         (>= frame 4704)
         (= (tb# 'factory) 0)
         (rb? 'barracks)
         (>= gas 100)
         (not (and cheese-followup-active?
                   (<= total-townhalls-incl-pending 1)
                   (>= minerals 400)
                   (pro-bo-goal? bo-raw-goal)
                   (eq? (pro-bo-goal-target-sym bo-raw-goal) 'command-center)))
         (not supply-preempt-now?)
         (not zero-townhall-rebuild-due?)
         (not (and under-early-rush-crisis? (< army-supply 4)))))
  ;; Terran Factory #1 strictly above Barracks #2+/Bunker #2+/EBay/Marauder once gas >= 100.
  (define terran-first-factory-gas-ready?
    (and (eq? race 'Terran)
         (= (tb# 'factory) 0)
         (rb? 'barracks)
         (>= gas 100)
         (or (not early-nat-exp-window?)
             terran-overdue-first-factory-unlock?)
         (not terran-early-rush-hold?)
         (not (and under-early-rush-crisis? (< army-supply 4)))))
  (define terran-factory-gas-protect?
    (and (eq? race 'Terran)
         (= (tb# 'factory) 0)
         (rb? 'barracks)
         (tb? 'refinery)
         (>= workers 18)
         (>= gas 60)
         (< gas 150)
         (not terran-early-rush-hold?)
         (not under-early-rush-crisis?)))
  (define terran-first-factory-due?
    (or terran-first-factory-gas-ready?
        (and (eq? race 'Terran)
             (= (tb# 'factory) 0)
             (rb? 'barracks)
             (tb? 'refinery)
             (>= workers 18)
             (>= gas 80)
             (not under-attack?)
             (not under-early-rush-crisis?)
             (not terran-early-rush-hold?)
             (or (not natural-exp-window?)
                 terran-overdue-first-factory-unlock?))))
  (define terran-first-starport-due?
    (or l85-tvp-proxy-starport-due?
        (and (eq? race 'Terran)
             (not terran-early-ground-rush-survival-due?)
             (not (and terran-tvz-ground-proxy-no-air? (< (u# 'siege-tank) l85-tvz-roach-tank-target)))
             (not terran-cloak-pre-turret1-defer-starport-tank?)
             (not (and terran-tvt-tank1-hard-lock? (< minerals 300)))
             (= (tb# 'starport) 0)
             (rb? 'factory)
             (>= workers 22)
             (>= gas 75)
             (not under-attack?)
             (not under-early-rush-crisis?)
             (not early-proxy-marauder-rush-active?)
             (not terran-early-rush-hold?))))
  (define terran-starport-escrow-ok?
    (or l85-tvp-proxy-starport-due?
        (and terran-first-starport-due?
             (or (>= gas 95) (< minerals 300)))))
  (define enemy-colossus-cnt (eu# 'colossus))
  (define enemy-robo-bay-cnt (eb# 'robotics-bay))
  (define terran-tvp-anti-colossus-viking-target
    (if (eq? race 'Terran)
        (min 12 (max (if (> enemy-robo-bay-cnt 0) 3 0)
                     (* 3 enemy-colossus-cnt)))
        0))
  (define terran-tvp-anti-colossus-viking-due?
    (and (eq? race 'Terran)
         (> terran-tvp-anti-colossus-viking-target 0)
         (rb? 'starport)
         (or (not (hash? open-facility-slots)) (> open-starport-slots 0))
         (< (u# 'viking-fighter) terran-tvp-anti-colossus-viking-target)
         (not supply-preempt-now?)))
  (define terran-tvp-starport-priority-due?
    (and (eq? race 'Terran)
         (eq? enemy-race 'Protoss)
         (not terran-early-ground-rush-survival-due?)
         (not (and l85-terran-ground-static-proxy? (< (u# 'siege-tank) 2)))
         (= (tb# 'starport) 0)
         (rb? 'factory)
         (>= workers 20)
         (not under-early-rush-crisis?)
         (not terran-early-rush-hold?)
         (not early-proxy-marauder-rush-active?)
         (not supply-preempt-now?)
         (or (> terran-tvp-anti-colossus-viking-target 0)
             (and (not under-attack?)
                  (or (and (>= frame 4704) (>= gas 50))
                      (and (>= total-townhalls-incl-pending 2) (>= gas 75)))))))
  (define terran-tvp-medivac1-priority-due?
    (and (eq? race 'Terran)
         (eq? enemy-race 'Protoss)
         (not terran-early-ground-rush-survival-due?)
         (not enemy-air-dominated-now?)
         (not enemy-cap-air?)
         (not terran-tvp-anti-colossus-viking-due?)
         (not terran-cloaked-det-crisis?)
         (rb? 'starport)
         (or (not (hash? open-facility-slots)) (> open-starport-slots 0))
         (= (u# 'medivac) 0)
         (>= (+ (u# 'marine) (u# 'marauder)) 4)
         (or (>= frame 4704)
             (>= (+ (u# 'marine) (u# 'marauder)) 6))
         (>= gas 75)
         (not under-early-rush-crisis?)
         (not terran-early-rush-hold?)
         (not supply-preempt-now?)))
  (define terran-tvp-starport-medivac-gas-protect?
    (and (or terran-tvp-starport-priority-due?
             terran-tvp-medivac1-priority-due?)
         (< gas 175)
         (not terran-early-ground-rush-survival-due?)
         (not terran-cloaked-det-crisis?)
         (not terran-tvp-anti-colossus-viking-due?)))
  (define (terran-tvp-starport-medivac-defer-sym? nsym)
    (and terran-tvp-starport-medivac-gas-protect?
         (or (memq nsym '(widow-mine cyclone hellion))
             (and (memq nsym '(barracks-techlab factory-techlab starport-techlab))
                  (< gas 125))
             (and (eq? nsym 'siege-tank)
                  (< gas 225)
                  (not under-attack?)
                  (not early-proxy-marauder-rush-active?)
                  (not (and terran-tvp-anti-stalker-tank-train-due? (= (u# 'siege-tank) 0)))))))
  (define terran-core-tank-floor-target
    (cond
      [(eq? enemy-race 'Terran) (if (>= active-bases 2) 6 4)]
      [(eq? enemy-race 'Protoss) 3]
      [(and (eq? enemy-race 'Zerg) terran-tvz-roach-bust-detected?)
       l85-tvz-roach-tank-target]
      [else 0]))
  (define terran-core-tank-floor-due?
    (and (eq? race 'Terran)
         (> terran-core-tank-floor-target 0)
         (or terran-tvz-ground-proxy-no-air? (not terran-early-ground-rush-survival-due?))
         (not enemy-air-dominated-now?)
         (not terran-cloaked-det-crisis?)
         (not terran-confirmed-cloak-turret-lock?)
         (or terran-tvz-ground-proxy-no-air?
             (and (not terran-1base-nat-cc-lock?) (not midgame-1base-natural-due?)))
         (not supply-preempt-now?)
         (not terran-tvp-starport-priority-due?)
         (not terran-tvp-medivac1-priority-due?)
         (not terran-tvp-anti-colossus-viking-due?)
         (not (and terran-tvt-factl-priority-due?
                   (< (tb# 'factory-techlab) 2)
                   (>= (u# 'siege-tank) 1)
                   (< minerals 150)))
         (rb? 'factory-techlab)
         (slot-open? 'factory)
         (< (u# 'siege-tank) terran-core-tank-floor-target)
         (>= gas (if terran-tvz-roach-bust-detected? 75 125))
         (>= minerals 75)
         (>= supply-left 3)
         (or early-proxy-marauder-rush-active?
             terran-tvz-roach-bust-detected?
             (not terran-early-rush-hold?))))
  (define terran-tvt-tank4-air-override?
    (and (not terran-tvt-turrets-tank2-needed?)
         (or (>= enemy-tvt-ground-attack-air-cnt 2)
             terran-cloaked-det-crisis?
             terran-enemy-banshee-starport-tl?
             enemy-air-dominated-now?
             enemy-heavy-cap-air?)))
  (define terran-tvt-tank4-gas-lock?
    (and (eq? race 'Terran)
         (eq? enemy-race 'Terran)
         (rb? 'factory-techlab)
         (< (u# 'siege-tank) 4)
         (not terran-tvt-tank4-air-override?)
         (not terran-early-ground-rush-survival-due?)
         (not early-proxy-marauder-rush-active?)
         (not terran-1base-nat-cc-lock?)
         (not midgame-1base-natural-due?)
         (not supply-preempt-now?)))
  (define terran-tvt-tank4-lock-due?
    (and terran-tvt-tank4-gas-lock?
         (not (and terran-2nd-factory-due?
                   (>= (u# 'siege-tank) 1)
                   (< gas 125)))
         (slot-open? 'factory)
         (>= supply-left 3)
         (or (>= gas 50) (>= minerals 100))))
  (define (terran-tvt-tank4-defer-air-sym? nsym)
    (and terran-tvt-tank4-gas-lock?
         (not (and terran-enemy-banshee-starport-tl?
                   (eq? nsym 'viking-fighter)
                   (< (u# 'viking-fighter) (max 1 enemy-banshee-cnt))))
         (or (and (memq nsym '(viking-fighter liberator medivac raven banshee battlecruiser cyclone))
                  (or (< gas 250)
                      (and (eq? nsym 'medivac) (>= (u# 'medivac) 1))))
             (eq? nsym 'widow-mine)
             (and (eq? nsym 'armory)
                  (< gas 250)
                  (not (and (>= frame 10080)
                            (or (has-upgrade-sym? 'terran-infantry-weapons-1 researched-upgrades)
                                (has-upgrade-sym? 'terran-infantry-weapons-1 pending-upgrades)))))
             (and (eq? nsym 'engineering-bay) (>= (tb# 'engineering-bay) 1))
             (and (memq nsym '(starport-techlab starport-reactor))
                  (< gas 225)))))
  (define enemy-tvt-viking-cnt (eu# 'viking-fighter))
  (define terran-tvt-viking-control-target
    (if (and (eq? race 'Terran)
             (eq? enemy-race 'Terran)
             (or (>= enemy-tvt-viking-cnt 2)
                 (>= enemy-siege-tank-cnt 3)))
        (min terran-viking-hard-cap
             (if terran-viking-no-air-combat-cap?
                 0
                 (min 20 (max (if terran-tvt-healthy-tank-vision? 6 4)
                              (+ enemy-tvt-viking-cnt 2)))))
        0))
  (define terran-tvt-viking-control-due?
    (and (eq? race 'Terran)
         (eq? enemy-race 'Terran)
         (>= (u# 'siege-tank) 4)
         (> terran-tvt-viking-control-target 0)
         (rb? 'starport)
         (or (not (hash? open-facility-slots)) (> open-starport-slots 0))
         (< (u# 'viking-fighter) terran-tvt-viking-control-target)
         (>= gas 75)
         (>= supply-left 2)
         (not terran-early-ground-rush-survival-due?)
         (not supply-preempt-now?)))
  (define enemy-ht-archon-cnt (+ (eu# 'high-templar) (eu# 'archon)))
  (define terran-anti-ht-archon-threat?
    (and (eq? race 'Terran)
         (or (>= enemy-ht-archon-cnt 2) ; pro-data: >=2 HT/Archon EMP trigger
             enemy-high-sustain-gnd?
             (and (eq? enemy-race 'Protoss) (eb? 'templar-archive))
             (and (rb? 'ghost-academy) (>= enemy-ht-archon-cnt 1))))) ; physics: >=1 HT/Archon with ready Ghost Academy
  (define terran-anti-ht-archon-ghost-target
    (if terran-anti-ht-archon-threat?
        (max (terran-anti-sustain-ghost-target enemy-u-counts 0) ; pro-data: >=4 Ghosts vs high-sustain ground
             (min 10 (max 4 (inexact->exact (ceiling (* 0.5 enemy-ht-archon-cnt)))))) ; pro-data: 4..10 Ghosts vs HT/Archon
        0)) ; governor-param: 0 Ghost floor without psionic/sustain threat
  (define terran-anti-ht-archon-ghost-academy-due?
    (and terran-anti-ht-archon-threat?
         (= (tb# 'ghost-academy) 0) ; physics: singleton Ghost Academy
         (rb? 'barracks)
         (or (>= active-bases 2) enemy-high-sustain-gnd?) ; pro-data: unlock Ghost Academy vs >=8 sustain casters
         (not under-early-rush-crisis?)
         (not terran-confirmed-cloak-turret-lock?)
         (not supply-preempt-now?)))
  (define terran-anti-ht-archon-rax-tl-due?
    (and terran-anti-ht-archon-threat?
         (tb? 'ghost-academy)
         (= (tb# 'barracks-techlab) 0)
         (rb? 'barracks)
         (not (facility-addon-slot-occupied? 'barracks-techlab ready-bldg-counts total-bldg-counts #:min-ready-floor 1))
         (not under-early-rush-crisis?)
         (not terran-confirmed-cloak-turret-lock?)
         (not supply-preempt-now?)))
  (define terran-anti-ht-archon-ghost-due?
    (and terran-anti-ht-archon-threat?
         (rb? 'ghost-academy)
         (rb? 'barracks-techlab)
         (slot-open? 'barracks)
         (< (u# 'ghost) terran-anti-ht-archon-ghost-target)
         (not terran-confirmed-cloak-turret-lock?)
         (not supply-preempt-now?)))
  (define enemy-turtle-tank-cnt (+ (eu# 'siege-tank) (eu# 'siege-tank-sieged)))
  (define enemy-turtle-lib-cnt (+ (eu# 'liberator) (eu# 'liberator-ag)))
  (define enemy-turtle-pf-cnt (eb# 'planetary-fortress))
  (define enemy-turtle-mech?
    (and (>= active-bases 3)
         (not under-early-rush-crisis?)
         (not zero-townhall-rebuild-due?)
         (or (>= (+ enemy-turtle-tank-cnt enemy-turtle-lib-cnt enemy-turtle-pf-cnt) 6)
             (>= enemy-turtle-pf-cnt 2)
             (and (>= l86-enemy-turtle-post 0.70)
                  (>= l86-eff-siege-or-turtle-cnt 6))
             (and (>= enemy-turtle-tank-cnt 4)
                  (or (>= enemy-turtle-lib-cnt 2) (>= enemy-turtle-pf-cnt 1))))))
  (define zerg-anti-turtle-mech-active?
    (and (eq? race 'Zerg) enemy-turtle-mech?))
  (define zerg-anti-tank-t3-active?
    (and (eq? race 'Zerg)
         (>= active-bases 3)
         (not under-early-rush-crisis?)
         (not zero-townhall-rebuild-due?)
         (not enemy-cap-air?)
         (or (>= enemy-turtle-tank-cnt 3)
             (>= (+ enemy-turtle-tank-cnt enemy-turtle-lib-cnt) 4))))
  (define zerg-t3-siege-tech-active?
    (or zerg-anti-turtle-mech-active? zerg-anti-tank-t3-active?))
  (define zvz-no-enemy-air-combat?
    (and (eq? race 'Zerg)
         (eq? enemy-race 'Zerg)
         (= enemy-air-combat-cnt 0)
         (= (eb# 'spire) 0)
         (= (eb# 'greater-spire) 0)
         (not eff-req-aa?)
         (not keep-spire-aa?)
         (not enemy-cap-air?)
         (not opp-cap-air-override?)
         (not zerg-t3-siege-tech-active?)
         (not enemy-swarm-host-active?)
         (not cheese-followup-active?)
         (< (+ (eu# 'lurker) (eu# 'lurker-burrowed)) 4)))
  (define (zerg-turtle-mech-curb-ground? nsym)
    (and zerg-anti-turtle-mech-active?
         (tb? 'greater-spire)
         (< (+ (u# 'brood-lord) (u# 'viper)) 8)
         (< gas 400) ; governor-param: reserve gas for BroodLord/Viper
         (memq nsym '(lurker lurker-den roach ravager hydralisk))))
  (define protoss-anti-turtle-mech-active?
    (and (eq? race 'Protoss) enemy-turtle-mech?))
  (define (protoss-turtle-mech-curb-stalker? nsym)
    (and protoss-anti-turtle-mech-active?
         (< (+ (u# 'tempest) (u# 'carrier)) 6)
         (< gas 400) ; governor-param: reserve gas for Tempest/Carrier
         (or (and (eq? nsym 'stalker) (>= (u# 'stalker) 12))
             (and (eq? nsym 'robotics-bay) (tb? 'stargate) (>= (u# 'immortal) 2) (< (u# 'tempest) 4)))))
  ;; Early static-defense / burrowed-mine / siege-breaker & mobile detector macro (P/T/Z)
  (define l86-enemy-turtle-siege-active?
    (and (>= frame (SC2-SECONDS->FRAMES 300.0))
         (>= active-bases 2)
         (not zero-townhall-rebuild-due?)
         (not under-early-rush-crisis?)
         (not early-rush-override-active?)
         (< mirror-rush-prob 0.50)
         (or (>= l86-enemy-turtle-post 0.45)
             (>= l86-eff-static-def-cnt 4)
             (>= (eb# 'planetary-fortress) 1)
             (>= l86-eff-burrow-mine-cnt 4)
             (>= l86-eff-siege-or-turtle-cnt 6)
             (and (>= l86-eff-siege-or-turtle-cnt 4)
                  (>= l86-eff-static-def-cnt 2))
             enemy-turtle-mech?)))
  (define l86-protoss-peaceful-3rd-yield?
    (or protoss-peaceful-3rd-nexus-priority-now?
        (and (eq? race 'Protoss)
             (= active-bases 2)
             (= total-townhalls-incl-pending 2)
             (not under-attack?)
             (not under-early-rush-crisis?)
             (>= workers 40) ; pro-data: 2-base Protoss 3rd Nexus probe count
             (>= minerals 250)))) ; physics: 3rd Nexus near-ready bank
  (define l86-pvz-enemy-air-absent?
    (and (not enemy-air-dominated-now?)
         (not enemy-cap-air?)
         (= (eu# 'mutalisk) 0)
         (= (eu# 'corruptor) 0)
         (= (eu# 'brood-lord) 0)
         (= (eb# 'spire) 0)
         (= (eb# 'greater-spire) 0)))
  (define l86-pvz-needs-immortals-first?
    (and (eq? race 'Protoss) (eq? enemy-race 'Zerg) l86-pvz-enemy-air-absent? (< (u# 'immortal) 2)))
  (define l86-zerg-turtle-overseer-due?
    (and l86-enemy-turtle-siege-active?
         (eq? race 'Zerg)
         has-lair-or-hive-ready?
         (or (>= l86-eff-burrow-mine-cnt 1)
             (>= l86-enemy-turtle-post 0.45)
             enemy-cloaked-threat-active?)
         (< (u# 'overseer) 2)
         (not supply-preempt-now?)))
  ;; Terran Stimpack pace: BarracksTechLab #1 -> Stimpack
  (define terran-fast-rax-tl1-due?
    (and (eq? race 'Terran)
         (>= total-townhalls-incl-pending 2)
         (tb? 'factory)
         (>= (tb# 'barracks) 2)
         (rb? 'barracks)
         (= (tb# 'barracks-techlab) 0)
         (not (facility-addon-slot-occupied? 'barracks-techlab ready-bldg-counts total-bldg-counts #:min-ready-floor 1))
         (not supply-preempt-now?)
         (not zero-townhall-rebuild-due?)
         (not early-worker-rush-active?)
         (not under-early-rush-crisis?)
         (not terran-early-ground-rush-survival-due?)
         (not terran-confirmed-cloak-turret-lock?)
         (not terran-first-factl-priority-due?)
         (not terran-tvt-factl-priority-due?)
         (>= gas 25)))
  (define terran-fast-stimpack-due?
    (and (eq? race 'Terran)
         (not (l85-tvp-proxy-defer-sym? 'stimpack))
         (not (l85-tvz-roach-tank-defer-sym? 'stimpack))
         (>= total-townhalls-incl-pending 2)
         (tb? 'factory)
         (or (tb? 'starport) (>= gas 200) ; physics: Starport(100G)+Stimpack(100G) surplus gas
             (and (>= active-bases 2) (>= workers 30) (>= gas 100))) ; pro-data: 2-base 30w+ cash-ready Stimpack unlock
         (rb? 'barracks-techlab)
         (slot-open? 'barracks-techlab)
         (>= workers 24)
         (not (step-already-satisfied? 'stimpack))
         (not supply-preempt-now?)
         (not zero-townhall-rebuild-due?)
         (not early-worker-rush-active?)
         (not under-early-rush-crisis?)
         (not terran-early-ground-rush-survival-due?)
         (not terran-confirmed-cloak-turret-lock?)
         (not terran-tvt-tank4-gas-lock?)
         (>= gas 50)))
  (define terran-midgame-rax-open-slots (slot# 'barracks))
  (define terran-midgame-rax-scale-due?
    (and (eq? race 'Terran)
         (not terran-rax-hard-cap-reached?)
         (>= total-townhalls-incl-pending 2)
         (>= terran-total-depots 2)
         (tb? 'factory)
         (not under-early-rush-crisis?)
         (not early-rush-override-active?)
         (not terran-early-rush-hold?)
         (>= workers 20)
         (let* ([cur-rax (tb# 'barracks)]
                [raw-tgt-rax (cond
                               [(and (or (>= total-townhalls-incl-pending 4)
                                         (and (>= active-bases 3) (>= minerals 500)))
                                     (or (>= workers 54) (>= frame 10080)))
                                8]
                               [(and (>= total-townhalls-incl-pending 3) (or (>= workers 46) (>= frame 8736))) 6]
                               [(or (>= total-townhalls-incl-pending 3)
                                    (and (>= active-bases 2) (or (>= workers 36) (>= frame 6720))))
                                5]
                               [(or (>= frame 5800) (>= workers 28)) 3]
                               [else 2])]
                [tgt-rax (if terran-tvt-rax-cap-for-tanks? (min 2 raw-tgt-rax) raw-tgt-rax)])
           (and (< cur-rax tgt-rax)
                (not (and (< total-townhalls-incl-pending 3) (>= cur-rax 4) (>= workers 42) (< minerals 500)))
                (not (and (< total-townhalls-incl-pending 4) (>= cur-rax 6) (>= workers 48) (< minerals 500)))
                (or (<= terran-midgame-rax-open-slots 0)
                    (and (< cur-rax 3) (>= minerals 100))
                    (and (<= terran-midgame-rax-open-slots 1) (< cur-rax 5) (>= minerals 175))
                    (and (<= terran-midgame-rax-open-slots 1) (>= total-townhalls-incl-pending 3) (< cur-rax 6) (>= minerals 200))
                    (and (<= terran-midgame-rax-open-slots 1) (>= total-townhalls-incl-pending 4) (< cur-rax 8) (>= minerals 200))
                    (>= minerals 250))))))
  (define terran-3rd-cc-due?
    (and (eq? race 'Terran) (< total-townhalls-incl-pending 3) (>= active-bases 2)
         (or (not under-attack?)
             (and (>= frame 7392) (>= army-supply 18) (>= army-supply (* 1.5 (max 1 enemy-threat-supply))))) ; pro-data: 5:30 army lead expand
         (not under-early-rush-crisis?) (not early-rush-override-active?)
         (not early-proxy-marauder-rush-active?) (not terran-early-rush-hold?)
         (or (>= frame 6048) active-rebound-3rd?) ; pro-data: 4:30 or post-hold 3rd CC window
         (or (and active-rebound-3rd? (tb? 'barracks) (>= minerals 200)) ; physics: 50% of 400M CC cost for post-hold rebound
             (and (>= frame 6720) (>= workers 32) (>= army-supply 10) (>= (tb# 'barracks) 2) ; pro-data: 5:00 / 32w peaceful 3rd CC
                  (<= enemy-threat-supply (* 0.75 (max 10 army-supply)))
                  (or (>= minerals 150) (>= frame 7056))) ; pro-data: 5:15 mineral floor relax
             (and (>= workers 32) (>= army-supply 8) ; pro-data: 32w 2-base Terran saturation
                  (or (>= (tb# 'barracks) 2) (>= frame 7392) (>= workers 38) (>= minerals 400))) ; physics: 400M CC / 5:30 / 38w
             (and (>= frame 7392) (>= workers 28) (>= minerals 175)) ; pro-data: 5:30 / 28w 3rd CC floor
             (and (>= frame 8064) (or (> ws-depleting-bases 0) (>= gas 400) (>= minerals 350))) ; pro-data: 6:00 mined-out rescue
             (and (>= frame 9408) (>= workers 18))) ; pro-data: 7:00 late 2-base rescue
         (or active-rebound-3rd? (<= enemy-threat-supply (* 1.35 (max 10 army-supply))))))
  (define terran-tvp-3rd-cc-priority-now?
    (and terran-3rd-cc-due?
         (eq? enemy-race 'Protoss)
         (not under-attack?)
         (>= frame 7056)
         (>= workers 34)
         (>= army-supply 10)
         (>= (tb# 'barracks) 2)
         (<= enemy-threat-supply (* 0.75 army-supply))))
  (define terran-tvt-defer-ghost?
    (and (eq? race 'Terran)
         (eq? enemy-race 'Terran)
         (not enemy-heavy-cap-air?)
         (or under-attack? (< (u# 'siege-tank) 2) (not terran-need-ghost?))))
  (define terran-scouted-ht-archon-or-ta?
    (and (eq? race 'Terran) (or (eu? 'high-templar) (eu? 'archon) (eb? 'templar-archive))))
  (define terran-block-premature-ghost-academy?
    (and (eq? race 'Terran)
         (not enemy-high-sustain-gnd?) ; physics: >=8 Queens/sustain casters unlock Ghost Academy EMP immediately
         (cond
           [(eq? enemy-race 'Zerg)
            (not (and (>= frame 11424) (>= army-supply 40) ; pro-data: >=8:30 + 40 army standard TvZ Ghost Academy timing
                      (or (eu? 'infestor) (eu? 'viper) (eu? 'ultralisk) (eu? 'brood-lord))))]
           [else (and (< active-bases 3) (< frame 9408) (not terran-scouted-ht-archon-or-ta?))]))) ; pro-data: 3b or 7:00 TvP/TvT Ghost gate
  (define terran-defer-ghost-acad-any?
    (or terran-tvt-defer-ghost?
        terran-block-premature-ghost-academy?))
  (define terran-tvt-defer-4th-cc?
    (and (eq? race 'Terran)
         (eq? enemy-race 'Terran)
         (>= total-townhalls-incl-pending 3)
         (or (and under-attack?
                  (not (and (>= army-supply 20)
                            (>= army-supply (* 1.35 (max 1 enemy-threat-supply)))))
                  (= ws-depleting-bases 0))
             (< (u# 'siege-tank) 2))))
  (define terran-4th-cc-target-cap
    (cond
      [(or (>= frame 16800)
           (and (>= frame 15456) l86-anti-turtle-expand-pressure?)
           (>= ws-depleting-bases 2))
       6]
      [(or (>= frame 12768)
           (and (>= frame 12096) l86-anti-turtle-expand-pressure?)
           (>= ws-depleting-bases 1))
       5]
      [else 4]))
  (define terran-4th-cc-due?
    (and (eq? race 'Terran)
         (>= active-bases 3)
         (= pending-townhalls 0)
         (< total-townhalls-incl-pending terran-4th-cc-target-cap)
         (not severe-home-army-deficit?)
         (not terran-tvt-defer-4th-cc?)
         (not terran-anti-ht-archon-ghost-academy-due?)
         (not under-early-rush-crisis?)
         (not early-rush-override-active?)
         (not early-proxy-marauder-rush-active?)
         (not terran-early-rush-hold?)
         (< mirror-rush-prob 0.50)
         (or (not under-attack?)
             (and (>= army-supply 20)
                  (>= army-supply (* 1.35 (max 1 enemy-threat-supply))))
             (and (> ws-depleting-bases 0)
                  (<= enemy-threat-supply army-supply)))
         (<= enemy-threat-supply (* 1.35 (max 10 army-supply)))
         (cond
           [(>= total-townhalls-incl-pending 5)
            ;; 6th CC (~12:30 normal, ~11:30 under anti-turtle or >=2 depleting bases)
            (and (not under-attack?)
                 (>= workers 52)
                 (>= army-supply 34)
                 (or (>= frame 16800)
                     (and (>= frame 15456) l86-anti-turtle-expand-pressure?)
                     (>= ws-depleting-bases 2)))]
           [(>= total-townhalls-incl-pending 4)
            ;; 5th CC (~9:30 normal, ~9:00 under anti-turtle or >=1 depleting base; MULE-adjusted 48w floor)
            (and (or (not under-attack?)
                     (<= enemy-threat-supply (* 0.75 (max 10 army-supply))))
                 (>= workers 48)
                 (>= army-supply 26)
                 (or (>= frame 12768)
                     (and (>= frame 12096) l86-anti-turtle-expand-pressure?)
                     (>= ws-depleting-bases 1)))]
           [else
            (or (and (>= frame 9408) (> ws-depleting-bases 0))
                (and (>= frame 9408)
                     l86-anti-turtle-expand-pressure?
                     (not terran-tvt-tank4-lock-due?)
                     (>= workers 50)
                     (>= army-supply 22))
                ;; Fire cleanly on 3b at >= 7:00 w/ >= 54w, >= 7:30 w/ >= 46w, >= 8:00 w/ >= 42w,
                ;; or >= 8:30 w/ >= 36w (strictly yielding to TvT Tank4 lock!).
                (and (>= frame 9408)
                     (not under-attack?)
                     (not terran-tvt-tank4-lock-due?)
                     (>= workers 54)
                     (>= army-supply 20))
                (and (>= frame 10080)
                     (not under-attack?)
                     (not terran-tvt-tank4-lock-due?)
                     (>= workers 46)
                     (>= army-supply 24))
                (and (>= frame 10752)
                     (not under-attack?)
                     (not terran-tvt-tank4-lock-due?)
                     (>= workers 42)
                     (>= army-supply 20))
                (and (>= frame 11424)
                     (not terran-tvt-tank4-lock-due?)
                     (or (>= workers 36) (>= gas 400) (>= minerals 250)))
                (and (>= frame 14784) (>= workers 28)))])))
  (define terran-3rd-cc-min-floor
    (cond
      [(or (>= workers 54) (> ws-depleting-bases 0)) 75] ; pro-data: heavy 2-base oversaturation CC floor
      [(or (>= workers 48) (and (>= frame 8736) (>= workers 44)) ; pro-data: 48w / 6:30 44w CC floor
           (and (>= frame 10080) (>= (unit-count-equivalent unit-counts 'viking-fighter) 6))) 125] ; pro-data: 7:30 air-control CC floor
      [(or (and active-rebound-3rd? (not terran-peaceful-5m-scv-first?))
           (and (eq? enemy-race 'Terran) (>= frame 7392) (>= (u# 'siege-tank) 2) (>= workers 40))) 200] ; pro-data: 5:30 TvT 40w 2-Tank CC floor
      [terran-tvp-3rd-cc-priority-now? 225]
      [(>= workers 42) 225]
      [else 250]))
  (define terran-4th-cc-min-floor
    (cond
      [(or (>= workers 58) (> ws-depleting-bases 0) (>= frame 12096)) 75]
      [(>= workers 48) 125]
      [else 175]))
  (define (air-dom-demoted-ground-only? nsym)
    (and enemy-air-dominated-now?
         (case nsym
           [(siege-tank) (eq? race 'Terran)]
           [(roach baneling)
            (and (eq? race 'Zerg)
                 (not zerg-no-aa-high-bank-combat-fallback?))]
           [(immortal)
            (and (eq? race 'Protoss)
                 (not protoss-phoenix-closure-needed?)
                 (not protoss-heavy-armored-ground-immortal-needed?))]
           [else #f])))
  (define terran-air-dom-starport-target
    (cond
      [(and (eq? race 'Terran) (eq? enemy-race 'Terran) (not enemy-heavy-cap-air?))
       (if (or enemy-cap-air? enemy-air-dominated-now?) 2 1)]
      [(and (eq? race 'Terran) (or enemy-cap-air? enemy-air-dominated-now?))
       (if (>= active-bases 3) 3 2)]
      [else 1]))
  (define terran-air-dom-starport-scale-due?
    (and (eq? race 'Terran)
         enemy-air-dominated-now?
         (not terran-maxed-suppress-extra-prod?)
         (not terran-cloak-pre-turret1-defer-starport-tank?)
         (rb? 'factory)
         (>= workers 20)
         (< (tb# 'starport) terran-air-dom-starport-target)
         (or (= (tb# 'starport) 0) (>= gas 75))))
  (define terran-air-dom-viking-due?
    (and (eq? race 'Terran)
         enemy-air-dominated-now?
         (rb? 'starport)
         (or (not (hash? open-facility-slots)) (> open-starport-slots 0))
         (< (u# 'viking-fighter)
            (min terran-viking-hard-cap
                 (max 8 (min 24 (inexact->exact (ceiling (* 1.5 enemy-air-combat-cnt)))))))))
  (define terran-air-dom-marine-due?
    (and (eq? race 'Terran) enemy-air-dominated-now? (rb? 'barracks) (slot-open? 'barracks)))
  (define zerg-air-dom-corruptor-due?
    (and (eq? race 'Zerg)
         enemy-air-dominated-now?
         (not zerg-corruptor-capped?)
         (spire-ready?)
         (or (not (hash? open-facility-slots)) (> open-larva-cnt 0))))
  (define zerg-air-dom-hydra-due?
    (and (eq? race 'Zerg)
         enemy-air-dominated-now?
         (not zerg-cap-air-corruptor-priority-due?)
         (not zerg-cap-air-spire-due?)
         (rb? 'hydralisk-den)
         (or (not (hash? open-facility-slots)) (> open-larva-cnt 0))))
  (define protoss-air-dom-stalker-due?
    (and (eq? race 'Protoss)
         enemy-air-dominated-now?
         (rb? 'cybernetics-core)
         (or (not (hash? open-facility-slots)) (> open-gw-slots-live 0))))
  (define protoss-air-dom-phoenix-due?
    (and (eq? race 'Protoss)
         enemy-air-dominated-now?
         (not enemy-heavy-cap-air?)
         (not protoss-phoenix-capped?)
         (not protoss-phoenix-closure-needed?)
         (rb? 'stargate)
         (or (not (hash? open-facility-slots)) (> open-stargate-slots 0))))
  (define terran-proactive-ebay-due?
    (and (eq? race 'Terran)
         (memq enemy-race '(Protoss Terran))
         (>= frame 5040)
         (not terran-early-ground-rush-survival-due?)
         (>= total-townhalls-incl-pending 2)
         (>= workers 20)
         (= (tb# 'engineering-bay) 0)
         (rb? 'barracks)
         (not under-early-rush-crisis?)
         (not early-rush-override-active?)
         (not early-ling-rush-defense-active?)
         (not early-proxy-marauder-rush-active?)
         (not terran-early-rush-hold?)
         (not (and under-attack? (< army-supply 12)))
         (not terran-tvt-factl-priority-due?)
         (not terran-first-factory-gas-ready?)
         (not (and terran-first-factory-due? (= (tb# 'factory) 0)))
         (not (and (or (and terran-3rd-cc-due? (>= frame 8064))
                       terran-4th-cc-due?)
                   (< minerals 400)))))
  (define zerg-cap-air-extractor-boost?
    (and (eq? race 'Zerg)
         (not zerg-tight-supply-block-preempt?)
         (or enemy-cap-air? opp-cap-air-override?)
         (< gas 200)
         (< (tb# 'extractor) 4)
         (gas-building-cap-ok? (tb# 'extractor) active-bases)))
  (define overdue-1base-expand?
    (or natural-exp-window?
        (and (>= minerals 400)
             (= active-bases 1)
             (<= total-townhalls-incl-pending 1)
             (>= frame 2688)
             (not under-attack?)
             (not under-early-rush-crisis?)
             (not early-ling-rush-defense-active?)
             (not early-proxy-marauder-rush-active?)
             (not early-enemy-combat-arrived?)
             (not (and under-attack? (> enemy-threat-supply army-supply)))
             (< enemy-threat-supply 6.0)
             (>= workers 12))))

  (define emergency-rush-syms
    (if under-early-rush-crisis?
        (append
         (if (not root-combat-facility-ready?)
             (case race
               [(Zerg) (if (= (tb# 'spawning-pool) 0)
                           '(spawning-pool)
                           '())]
               [(Terran) (if (tb? 'supply-depot)
                             '(barracks)
                             '(supply-depot barracks))]
               [else (if (tb? 'pylon)
                         '(gateway)
                         '(pylon gateway))])
             '())
         (if (and root-combat-facility-ready?
                  (< army-supply (max 8 (+ enemy-threat-supply 4))))
             (case race
               [(Zerg) (if (< (tb# 'spine-crawler) 1)
                           '(zergling spine-crawler)
                           '(zergling))]
               [(Terran) (if (< (tb# 'bunker) 1)
                             '(marine bunker)
                             '(marine))]
               [else
                (let ([need-sb? (< (tb# 'shield-battery) 1)])
                  (if (rb? 'cybernetics-core)
                      (if pvt-fast-kiter-threat?
                          (if need-sb?
                              '(stalker adept shield-battery)
                              '(stalker adept))
                          (if need-sb?
                              '(stalker adept shield-battery zealot)
                              '(stalker adept zealot)))
                      (if need-sb?
                          (if (= (tb# 'cybernetics-core) 0)
                              '(cybernetics-core zealot shield-battery)
                              '(zealot shield-battery))
                          (if (= (tb# 'cybernetics-core) 0)
                              '(cybernetics-core zealot)
                              '(zealot)))))])
             '()))
        '()))

  (define keep-lair-aa?
    (and (eq? race 'Zerg)
         (or eff-req-aa? eff-req-det? (>= enemy-banshee-cnt 1) keep-spire-aa? enemy-cap-air?
             zerg-air-lair-remorph-due?)
         (= (tb# 'lair) 0)
         (= (tb# 'hive) 0)))
  (define existing-id-norms-ht
    (for/fold ([ht (hasheq)]) ([eid (in-list (map priority-candidate-id raw-cands))])
      (if (symbol? eid) (hash-set ht (normalize-brain-sym eid) #t) ht)))
  (define plan-translated-syms (map plan-goal-node-next-action-sym plan-actionable-nodes))
  ;; Declarative 4-State Macro Regime: survival-defense | timing-cut | zerg-army-wave | happy-path-macro (default).
  (define pending-townhalls-cnt
    (max 0 (- (max eff-th-total-cnt total-townhalls-incl-pending) active-bases)))
  (define zerg-2base-hard-drone-cap
    (cond
      [(not (eq? race 'Zerg)) 80]
      [(and (= active-bases 2) (= pending-townhalls-cnt 0)) 40]
      [(and (= active-bases 1) (= pending-townhalls-cnt 0)) 22]
      [(and (<= active-bases 2) (> pending-townhalls-cnt 0))
       (min 44 (+ (* 20 active-bases) (* 10 pending-townhalls-cnt)))]
      [else 80]))
  (define zerg-live-low-army-drone-cap
    (if (and (eq? race 'Zerg) (hash? open-facility-slots) (< army-supply 40)) 66 80))
  (define zerg-midgame-drone-brake-cap
    (if zerg-midgame-enemy-army-drone-brake? (min 55 workers) 80))
  (define worker-cap-now
    (if cheese-active?
        cheese-worker-cap
        (min race-max-workers
             zerg-2base-hard-drone-cap
             zerg-live-low-army-drone-cap
             zerg-midgame-drone-brake-cap
             (max target-workers
                  (+ (* 22 active-bases) (* 10 pending-townhalls-cnt))))))
  (define macro-regime
    (cond
      [(or emergency-army-before-workers?
           under-early-rush-crisis?
           (and under-attack? (< army-supply (* 1.15 (max 4 enemy-threat-supply)))))
       'survival-defense]
      [(>= workers worker-cap-now)
       'timing-cut]
      [(not zerg-army-step-ok?)
       'zerg-army-wave]
      [else
       'happy-path-macro]))

  (define zerg-passive-sat-ok?
    (and (eq? race 'Zerg)
         (eq? macro-regime 'happy-path-macro)
         (< workers worker-cap-now)))

  (define wd-th-or-larva-avail?
    (if (hash? open-facility-slots)
        (if (eq? race 'Zerg)
            (> (hash-ref open-facility-slots 'larva 0) 0)
            (> (hash-ref open-facility-slots 'townhall 0) 0))
        (> active-bases 0)))
  (define wd-worker-target (min worker-cap-now target-workers))
  (define wd-worker-plateau?
    (wd-worker-plateau-floor? wd-st workers wd-worker-target wd-th-or-larva-avail?
                              (or early-worker-rush-active? early-worker-rush-pause-workers?)
                              frame))
  (define wd-worker-plateau-boost?
    (and wd-worker-plateau?
         (not supply-preempt-now?)
         (not zero-townhall-rebuild-due?)
         (not early-worker-rush-active?)
         (not early-ling-rush-defense-active?)
         (not early-cheese-flood-active?)
         (not protoss-12pool-pause-probe-for-zealot?)
         (not late-1base-commit-pause-units?)
         (not zerg-midgame-enemy-army-drone-brake?)
         (not (eq? macro-regime 'survival-defense))
         (or (not (eq? race 'Zerg))
             (and (not under-attack?)
                  (or (<= enemy-threat-supply 0)
                      (>= army-supply (* 0.85 enemy-threat-supply)))))))
  (define wd-supply-capped?
    (or (<= supply-left 0)
        supply-lockout-active?
        emergency-supply-deficit-active?))
  (define wd-idle-prod-or-larva?
    (if (hash? open-facility-slots)
        (or (> (hash-ref open-facility-slots 'larva 0) 0)
            (> (hash-ref open-facility-slots 'barracks 0) 0)
            (> (hash-ref open-facility-slots 'factory 0) 0)
            (> (hash-ref open-facility-slots 'starport 0) 0)
            (> (hash-ref open-facility-slots 'gateway 0) 0)
            (> (hash-ref open-facility-slots 'warp-gate 0) 0)
            (> (hash-ref open-facility-slots 'robotics-facility 0) 0)
            (> (hash-ref open-facility-slots 'stargate 0) 0))
        (> prod-fac-count 0)))
  (define wd-early-rush?
    (or under-early-rush-crisis?
        early-worker-rush-active?
        early-ling-rush-defense-active?
        early-proxy-marauder-rush-active?
        (and (< frame 4032)
             (or under-attack? (> enemy-threat-supply 0)))))
  (define wd-idle-bank-flush-now?
    (wd-idle-bank-flush? wd-st minerals wd-supply-capped?
                         wd-idle-prod-or-larva? wd-early-rush? frame))

  (define terran-ready-unmorphed-ccs
    (if (eq? race 'Terran)
        (+ (hash-ref ready-bldg-counts 'command-center 0)
           (hash-ref ready-bldg-counts 'command-center-flying 0))
        0))
  (define terran-total-orbitals (if (eq? race 'Terran) (tb# 'orbital-command) 0))
  (define terran-orbital-1-urgent?
    (and (eq? race 'Terran)
         (not terran-early-ground-rush-survival-due?)
         (not terran-early-reaper2-defer-oc-cc?)
         (= terran-total-orbitals 0)
         (> terran-ready-unmorphed-ccs 0)
         (rb? 'barracks)
         (>= workers 16)
         (not under-early-rush-crisis?)
         (not terran-early-rush-hold?)
         (not early-ling-rush-defense-active?)
         (not early-proxy-marauder-rush-active?)
         (not terran-tvz-wall-depot2-due?)
         (not (and terran-depot2-before-rax2? (<= supply-left 5)))
         (not terran-1base-nat-cc-lock?)
         (not (and natural-exp-window? (= active-bases 1) (<= total-townhalls-incl-pending 1) (>= minerals 200)))
         (not under-attack?)
         (<= enemy-threat-supply army-supply)))
  (define terran-orbital-2-urgent?
    (and (eq? race 'Terran)
         (not terran-early-ground-rush-survival-due?)
         (not terran-early-reaper2-defer-oc-cc?)
         (= terran-total-orbitals 1)
         (> terran-ready-unmorphed-ccs 0)
         (rb? 'barracks)
         (>= active-bases 2)
         (>= workers 18)
         (>= minerals 100)
         (or (tb? 'factory) (< gas 75))
         (not under-early-rush-crisis?)
         (not terran-early-rush-hold?)
         (not early-ling-rush-defense-active?)
         (not under-attack?)
         (<= enemy-threat-supply army-supply)
         (or (>= (tb# 'barracks) 2)
             (>= minerals 300))))
  (define terran-111-factory-due?
    (and (eq? race 'Terran) (= (tb# 'factory) 0) (rb? 'barracks) (>= gas 75)))
  (define terran-111-starport-due?
    (and (eq? race 'Terran)
         (not (and terran-tvt-tank1-hard-lock? (< minerals 300)))
         (= (tb# 'starport) 0)
         (rb? 'factory)
         (>= gas 75)))
  (define terran-111-rax2-due?
    (and (eq? race 'Terran) (<= (tb# 'barracks) 1) (>= active-bases 2) (tb? 'factory)))
  (define terran-111-tvt-tank-due?
    (or terran-tvt-tank1-hard-lock?
        (and (eq? race 'Terran)
             (not terran-early-ground-rush-survival-due?)
             (eq? enemy-race 'Terran)
             (not enemy-air-dominated-now?)
             (rb? 'factory-techlab)
             (slot-open? 'factory)
             (< (u# 'siege-tank) (if (>= active-bases 2) 6 4))
             (>= gas (if (< (u# 'siege-tank) 2) 75 100))
             (>= supply-left 3)
             (not supply-preempt-now?)
             (not terran-1base-nat-cc-lock?)
             (not midgame-1base-natural-due?)
             (not (and terran-factory-techlab-due?
                       (>= (u# 'siege-tank) 1)
                       (< minerals 150)))
             (or early-proxy-marauder-rush-active? (not terran-early-rush-hold?)))))
  (define (terran-tvt-tank-defer-addon? nsym)
    (or (and terran-tvt-tank1-hard-lock?
             (eq? nsym 'starport)
             (not terran-det-starport-due?)
             (not terran-air-dom-starport-scale-due?)
             (< minerals 300))
        (and (or terran-111-tvt-tank-due? terran-tvt-factl-priority-due?)
             (memq nsym '(starport-techlab starport-reactor barracks-techlab barracks-reactor))
             (or (< minerals 200) (< gas 150)))))
  (define terran-tvt-tank-before-3rd-cc?
    (and (eq? race 'Terran)
         (eq? enemy-race 'Terran)
         (or terran-core-tank-floor-due? terran-111-tvt-tank-due?)
         (= ws-depleting-bases 0)
         (< minerals 400)
         (not (and (>= frame 8064)
                   (>= (u# 'siege-tank) 4)
                   (>= workers 44)
                   (or (>= minerals 250)
                       (>= (u# 'siege-tank) enemy-siege-tank-cnt))))))
  (define terran-tvt-3rd-cc-priority-now?
    (and terran-3rd-cc-due?
         (eq? enemy-race 'Terran)
         (>= frame 7392)
         (>= (u# 'siege-tank) 2)
         (or (>= workers 40) (>= minerals 250))
         (not (and terran-tvt-tank-before-3rd-cc?
                   (< minerals 250)
                   (< (u# 'siege-tank) enemy-siege-tank-cnt)))))
  (define terran-2base-rax3-before-3rd-cc?
    (and (eq? race 'Terran)
         (not (and terran-anti-mass-reaper-active? (< minerals 600))) ; physics: hold naked 3rd Rax <600M under mass Reapers
         (= active-bases 2)
         (< total-townhalls-incl-pending 3)
         (< (tb# 'barracks) 3) ; pro-data: 2-base Terran needs 3rd Barracks floor before urgent 3rd CC under pressure
         (not terran-tvt-rax-cap-for-tanks?)
         (rb? 'factory)
         (= ws-depleting-bases 0)
         (< minerals 400) ; physics: Command Center 400M cost
         (or (< army-supply 24) ; governor-param: low midgame army floor
             (< army-supply (* 1.25 (max 1.0 enemy-threat-supply))))
         (or under-attack?
             (> enemy-threat-supply 0)
             (>= enemy-ground-combat-supply 8.0)
             (>= enemy-air-combat-cnt 2))))
  (define terran-3rd-cc-urgent-rescue-now?
    (and terran-3rd-cc-due?
         (not terran-tvt-tank-before-3rd-cc?)
         (not terran-2base-rax3-before-3rd-cc?)
         (or (>= workers 48)
             (> ws-depleting-bases 0)
             (>= gas 500)
             (>= frame 9000))))
  (define terran-3rd-cc-mined-out-air-rescue?
    (and terran-3rd-cc-urgent-rescue-now?
         (<= active-bases 2)
         (or (> ws-depleting-bases 0) (>= frame 10080))
         (>= (u# 'viking-fighter) 6)))
  (define (terran-tvt-tank-defer-marauder? nsym)
    (and (eq? race 'Terran)
         (eq? enemy-race 'Terran)
         (not terran-anti-mass-reaper-active?)
         (or terran-core-tank-floor-due? terran-111-tvt-tank-due?)
         (eq? nsym 'marauder)
         (not early-proxy-marauder-rush-active?)))
  (define terran-missing-111-milestone-due?
    (or terran-orbital-1-urgent?
        terran-orbital-2-urgent?
        terran-111-factory-due?
        terran-111-starport-due?
        terran-111-rax2-due?
        terran-111-tvt-tank-due?))
  (define terran-111-factory-priority-due?
    (or terran-overdue-first-factory-unlock?
        (and terran-111-factory-due?
             (>= total-townhalls-incl-pending 2)
             (not terran-1base-nat-cc-lock?)
             (not terran-orbital-1-urgent?)
             (not terran-early-rush-hold?)
             (not under-early-rush-crisis?)
             (not early-ling-rush-defense-active?)
             (not early-proxy-marauder-rush-active?)
             (not terran-tvz-wall-depot2-due?)
             (not (and terran-depot2-before-rax2? (<= supply-left 5))))))
  (define (terran-defer-for-111-sym? nsym)
    (and (eq? race 'Terran)
         (not under-attack?)
         (<= enemy-threat-supply (if terran-tvz-sealed-wall-holds-light-lings? 3.0 2.0))
         (not under-early-rush-crisis?)
         (not terran-early-rush-hold?)
         (not early-ling-rush-defense-active?)
         (not (and terran-pure-ling-flood-reactor-mode?
                   (or (tb? 'factory) (>= enemy-zergling-cnt 8) (not terran-tvz-sealed-wall-holds-light-lings?))))
         (not early-proxy-marauder-rush-active?)
         (or (and terran-1base-nat-cc-lock?
                  (or (and (eq? nsym 'factory)
                           (not terran-overdue-first-factory-unlock?))
                      (memq nsym '(barracks-techlab barracks-reactor bunker))
                      (and (eq? nsym 'barracks) (>= (tb# 'barracks) 1))
                      (and (eq? nsym 'refinery) (>= (tb# 'refinery) 1))))
             (and (or terran-orbital-1-urgent? terran-111-factory-priority-due?)
                  (or (memq nsym '(barracks-techlab barracks-reactor bunker))
                      (and (eq? nsym 'refinery) (>= (tb# 'refinery) 1)))))))
  (define terran-factory-2nd-refinery-due?
    (and (eq? race 'Terran)
         (= (tb# 'refinery) 1)
         (tb? 'factory)
         (gas-building-cap-ok? 1 active-bases)
         (>= workers (if (memq enemy-race '(Terran Zerg)) 17 20)) ; pro-data: TvT/TvZ 17w vs TvP 20w 2nd Refinery worker floor
         (< gas 200) ; governor-param: skip urgent 2nd Refinery when gas is already banked
         (or (memq enemy-race '(Terran Zerg))
             (and (= (rb# 'factory-techlab) 0) (= (rb# 'starport) 0)))
         (not supply-preempt-now?)
         (not under-early-rush-crisis?)
         (not early-worker-rush-active?)
         (not early-ling-rush-defense-active?)
         (not early-proxy-marauder-rush-active?)
         (not terran-early-ground-rush-survival-due?)
         (not terran-1base-nat-cc-lock?)
         (not natural-exp-window?)
         (not terran-orbital-1-urgent?)
         (not terran-tvz-wall-depot2-due?)))

  (define protoss-nat-probe-interleave?
    (and (eq? race 'Protoss)
         (eq? macro-regime 'happy-path-macro)
         (= active-bases 1)
         (<= total-townhalls-incl-pending 1)
         (< workers (if pvp-early-nat-nexus-due? 22 24))
         (< minerals (if pvp-early-nat-nexus-due? 220 260))
         (not (and pvp-early-nat-nexus-due? (>= frame 2128) (>= minerals 180)))
         (not under-attack?)
         (not under-early-rush-crisis?)
         (not early-ling-rush-defense-active?)
         (not early-cheese-flood-active?)
         (not early-proxy-marauder-rush-active?)
         (not protoss-early-breach-zealot-due?)
         (not protoss-early-breach-no-tech?)
         (not supply-preempt-now?)
         (not supply-lockout-active?)
         (not midgame-1base-natural-due?)
         (not (and protoss-first-gateway-due? (< minerals 200)))
         (not (and protoss-root-cyber-due? (< minerals 200)))))
  (define pt-undersat-bases-thresh
    (min race-max-workers (+ (* 19 active-bases) (* 8 pending-townhalls-cnt))))
  (define pt-continuous-worker-due?
    (and (memq race '(Terran Protoss))
         (eq? macro-regime 'happy-path-macro)
         (not under-attack?)
         (not under-early-rush-crisis?)
         (not early-ling-rush-defense-active?)
         (not early-cheese-flood-active?)
         (not early-proxy-marauder-rush-active?)
         (not terran-early-rush-hold?)
         (not protoss-early-breach-zealot-due?)
         (not protoss-early-breach-no-tech?)
         (not supply-preempt-now?)
         (not supply-lockout-active?)
         (or (< workers (min (if (eq? race 'Protoss) 54 48) pt-undersat-bases-thresh))
             protoss-nat-probe-interleave?)
         (not terran-orbital-1-urgent?)
         (not terran-1base-nat-cc-lock?)
         (not (and terran-111-tvt-tank-due? (< minerals 200)))
         (not (and natural-exp-window? (= active-bases 1) (<= total-townhalls-incl-pending 1)
                   (>= minerals (cond
                                  [(and pvp-early-nat-nexus-due? (>= frame 2128)) 180]
                                  [pvp-early-nat-nexus-due? 220]
                                  [(eq? race 'Protoss) 260]
                                  [else 250]))))
         (not midgame-1base-natural-due?)
         (not late-1base-commit-pause-units?)
         (not (and terran-tvz-wall-depot2-due? (< minerals 150)))
         (not (and protoss-first-gateway-due? (< minerals 200)))
         (not (and terran-depot2-before-rax2? (<= supply-left 5) (< minerals 150)))
         (not (and protoss-root-cyber-due? (< minerals 200)))))

  (define zerg-3base-interleave-ok?
    (and (eq? race 'Zerg)
         (eq? macro-regime 'happy-path-macro)
         (>= active-bases 3)
         (< workers race-max-workers)))

  (define worker-army-curve-ok?
    (or (not (hash? open-facility-slots))
        (and (eq? macro-regime 'happy-path-macro)
             (or (< workers 24)
                 zerg-3base-interleave-ok?
                 (<= enemy-threat-supply 0)
                 (<= enemy-threat-supply (max 6 army-supply))
                 (>= army-supply (required-army-supply-for-worker-growth workers enemy-threat-supply))))))

  (define need-worker-saturation?
    (and (eq? macro-regime 'happy-path-macro)
         (< workers worker-cap-now)))

  (define nat-exp-min-reserve
    (compute-natural-expansion-mineral-reserve
     #:race race
     #:frame frame
     #:active-bases active-bases
     #:pending-bases (max 0 (- total-townhalls-incl-pending active-bases))
     #:workers workers
     #:under-attack? under-attack?
     #:enemy-threat-supply enemy-threat-supply))

  (define zerg-16-hatch-pending?
    (and (eq? race 'Zerg)
         (< total-townhalls-incl-pending 2)
         (not under-attack?)
         (not under-early-rush-crisis?)
         (not early-ling-rush-defense-active?)
         (not zvz-safe-pool-first-due?)
         (<= enemy-threat-supply 1.5)
         (<= frame 2400)
         (or (same-brain-sym? bo-goal-sym 'hatchery)
             (not (not (hash-ref plan-next-actions-ht 'hatchery #f))))))
  (define terran-contained-breakout-cc?
    (and (eq? race 'Terran)
         (<= active-bases 3)
         (<= total-townhalls-incl-pending 3)
         (>= minerals 1500)
         (>= workers 18)))

  ;; ===========================================================================
  ;; Unified Crisis-Regime Deferral & Suppression Helpers (Loop 90 Wave 3B)
  ;; Single source of truth across `exp-defer-cap`, `can-esc?`, `boosted-u`,
  ;; `slice15-adjusted-cands`, `final-bo-eligible-for-saving-fallback?`, and
  ;; `reported-effective-bo-goal` for the 5 crisis regimes:
  ;;   worker-rush, early-cheese-hold, cloak-air-crisis, siege-t3-counter, steady-macro
  ;; ===========================================================================
  (define (regime-defer-cap-t1a nsym #:include-viking-ratio? [include-viking-ratio? #t])
    (cond
      [(and terran-tvt-protect-tank-over-spec-turret? (eq? nsym 'missile-turret)) 460.0]
      [(and protoss-pure-reaper-or-air-demote-zealot? (eq? nsym 'zealot)) 420.0]
      [(and protoss-urgent-aa-reaper-stalker-due? (eq? nsym 'adept)) 450.0]
      [(protoss-pvt-anti-bio-demote-sym? nsym) 420.0]
      [(and terran-3rd-cc-urgent-rescue-now? (eq? nsym 'thor)) 700.0]
      [(and protoss-anti-tempest-defer-beacon? (eq? nsym 'fleet-beacon)) 495.0]
      [(and (or terran-zero-air-suppress-viking?
                terran-viking-medivac-only-capped?
                (and include-viking-ratio? terran-viking-ratio-capped?))
            (eq? nsym 'viking-fighter))
       30.0]
      [(terran-rush-survival-defer-tech-sym? nsym) 520.0]
      [(air-dom-demoted-ground-only? nsym) 420.0]
      [(and terran-suppress-reaper-now? (eq? nsym 'reaper)) 20.0]
      [(and terran-pure-ling-flood-reactor-mode?
            (memq nsym '(factory-techlab barracks-techlab marauder siege-tank)))
       40.0]
      [(and terran-tvt-no-hellion-wm? (memq nsym '(widow-mine hellion))) 40.0]
      [(and terran-tvp-widow-mine-capped? (eq? nsym 'widow-mine)) 40.0]
      [(and (or terran-tvp-block-2nd-factory? terran-block-extra-factory-before-techlab1?)
            (eq? nsym 'factory))
       40.0]
      [(protoss-pvt-robo-bay-defer-forge? nsym) 520.0]
      [(and zerg-banshee-suppress-ground-t15-tech? (memq nsym '(roach-warren baneling-nest))) 220.0]
      [(zerg-banshee-defer-ground-gas-sym? nsym) 380.0]
      [(zerg-zvz-heavy-roach-deferred-sym? nsym) 220.0]
      [else #f]))

  (define (regime-defer-cap-t1b nsym
                                #:include-home-crisis? [include-home-crisis? #t]
                                #:include-rh-zealot? [include-rh-zealot? #t])
    (cond
      [(terran-confirmed-cloak-defer-prod-sym? nsym) 420.0]
      [(and include-home-crisis? (home-crisis-suppressed-tech-or-exp-sym? nsym)) 35.0]
      [(and include-rh-zealot? protoss-anti-roach-hydra-suppress-zealot? (eq? nsym 'zealot)) 380.0]
      [(and protoss-peaceful-pvt-no-static-def? (memq nsym '(photon-cannon shield-battery))) 40.0]
      [(terran-tvt-tank4-defer-air-sym? nsym) 440.0]
      [(protoss-banshee-defer-non-aa-sym? nsym) 380.0]
      [(and protoss-gw-scale-defer-for-core-tech? (eq? nsym 'gateway)) 440.0]
      [(protoss-colossus-core2-defer-sym? nsym) 420.0]
      [(zerg-zvp-dt-defer-gas-sym? nsym) 380.0]
      [(and (eq? nsym 'engineering-bay) terran-ebay-capped?) 40.0]
      [(and (eq? nsym 'medivac) terran-tvt-medivac-tank4-capped?) 40.0]
      [(terran-early-reaper2-deferred-sym? nsym) 360.0]
      [(pvp-nat-deferred-bldg-sym? nsym) 420.0]
      [(protoss-1base-nat-floor-deferred-sym? nsym) 420.0]
      [(protoss-anti-reaper-deferred-sym? nsym) 380.0]
      [(protoss-pvp-anti-phoenix-deferred-sym? nsym) 360.0]
      [(protoss-dt-greedy-tech-deferred-sym? nsym) 360.0]
      [(and zerg-mass-banshee-throttle-drone? (eq? nsym 'drone)) 420.0]
      [(and terran-tvt-block-widow-mine? (eq? nsym 'widow-mine)) 40.0]
      [(protoss-pvp-immortal-defer-sym? nsym) 440.0]
      [(terran-tvp-starport-medivac-defer-sym? nsym) 420.0]
      [(terran-defer-extra-rax-tl-for-factl1? nsym) 520.0]
      [(zerg-heavy-air-frozen-sym? nsym) 120.0]
      [(zerg-turtle-mech-curb-ground? nsym) 440.0]
      [(protoss-turtle-mech-curb-stalker? nsym) 435.0]
      [(l86-gas-rich-defer-extra-gas? nsym) 60.0]
      [(protoss-pvz-fast-robo-defer-sym? nsym) (if (eq? nsym 'twilight-council) 420.0 480.0)]
      [(protoss-pvz-mass-roach-defer-sym? nsym) 420.0]
      [(l85-protoss-proxy-defer-sym? nsym) 240.0]
      [(l85-tvp-proxy-defer-sym? nsym) 240.0]
      [(l85-tvz-roach-tank-defer-sym? nsym) 220.0]
      [(and (eq? nsym 'baneling) zerg-2base-baneling-yield-for-3rd-hatch?) 560.0]
      [(protoss-idle-robo-immortal-defer-sym? nsym) 420.0]
      [(protoss-gw-scale-defer-tech-sym? nsym) 440.0]
      [else #f]))

  (define (regime-defer-cap-t2 nsym)
    (cond
      [(zerg-quad-tech-deferred-sym? nsym) 420.0]
      [(and zerg-zvz-rush-suppress-t15-tech?
            (or (eq? nsym 'roach-warren)
                (and (eq? nsym 'baneling-nest) (not zerg-zvz-ling-flood-bn-allowed?))))
       300.0]
      [(terran-defer-for-111-sym? nsym) 520.0]
      [(terran-tvt-tank-defer-addon? nsym) 520.0]
      [(terran-tvt-tank-defer-marauder? nsym) 490.0]
      [(protoss-colossus-defer-zealot-spam? nsym) 420.0]
      [(zerg-cap-air-defer-gas-drain-sym? nsym) 380.0]
      [(and protoss-forge-gated-off? (eq? nsym 'forge)) 0.0]
      [(and protoss-defer-forge-robobay? (memq nsym '(forge robotics-bay templar-archive))) 440.0]
      [(protoss-early-2nd-t2-tech-deferred? nsym) 420.0]
      [else #f]))

  (define (regime-early-rush-defer-cap nsym #:include-2base-3rd? [include-2base-3rd? #t])
    (cond
      [(and include-2base-3rd? (zerg-2base-3rd-hatch-deferred-sym? nsym)) 150.0]
      [(and early-worker-rush-active?
            (early-worker-rush-suppressed-sym? race nsym unit-counts army-supply total-bldg-counts))
       150.0]
      [(early-ling-rush-suppressed-sym? nsym) 160.0]
      [(protoss-early-breach-suppressed-sym? nsym) 160.0]
      [(early-proxy-marauder-suppressed-sym? nsym) 180.0]
      [else #f]))

  (define (regime-slice15-defer-cap csym)
    (cond
      [(home-crisis-suppressed-tech-or-exp-sym? csym) 35.0]
      [(and terran-viking-ratio-capped? (eq? csym 'viking-fighter)) 30.0]
      [(and protoss-anti-roach-hydra-suppress-zealot? (eq? csym 'zealot)) 380.0]
      [(zerg-cap-air-defer-gas-drain-sym? csym) 380.0]
      [(zerg-banshee-defer-ground-gas-sym? csym) 380.0]
      [(terran-confirmed-cloak-defer-prod-sym? csym) 420.0]
      [(terran-tvt-tank4-defer-air-sym? csym) 440.0]
      [(protoss-banshee-defer-non-aa-sym? csym) 380.0]
      [(and protoss-gw-scale-defer-for-core-tech? (eq? csym 'gateway)) 440.0]
      [(protoss-colossus-core2-defer-sym? csym) 420.0]
      [(zerg-zvp-dt-defer-gas-sym? csym) 380.0]
      [(and (eq? csym 'engineering-bay) terran-ebay-capped?) 40.0]
      [(and (eq? csym 'medivac) terran-tvt-medivac-tank4-capped?) 40.0]
      [(terran-early-reaper2-deferred-sym? csym) 360.0]
      [(pvp-nat-deferred-bldg-sym? csym) 420.0]
      [(and zvz-hatchery-nonblocking-now? (eq? csym 'hatchery)) 450.0]
      [(protoss-pvp-immortal-defer-sym? csym) 440.0]
      [(protoss-colossus-defer-zealot-spam? csym) 420.0]
      [(terran-tvt-tank-defer-marauder? csym) 490.0]
      [(air-dom-demoted-ground-only? csym) 420.0]
      [(and protoss-pure-reaper-or-air-demote-zealot? (eq? csym 'zealot)) 420.0]
      [(and protoss-urgent-aa-reaper-stalker-due? (eq? csym 'adept)) 450.0]
      [(protoss-pvt-anti-bio-demote-sym? csym) 420.0]
      [(terran-rush-survival-defer-tech-sym? csym) 520.0]
      [(and terran-tvt-protect-tank-over-spec-turret? (eq? csym 'missile-turret)) 460.0]
      [else #f]))

  ;; ===========================================================================
  ;; Unified 5-Regime Crisis Rule Engine (Loop 90 Wave 3B)
  ;; Single declarative registration across 5 named regimes:
  ;;   1. worker-rush        2. cloak-air-crisis    3. early-cheese-hold
  ;;   4. siege-t3-counter   5. steady-macro
  ;; Populates O(1) per-step tables for `extra-syms`, `cand-wanted-now?`,
  ;; `can-esc?`, and ordered utility bands in `boosted-u`.
  ;; ===========================================================================
  (define step-cur-queens (u# 'queen))
  (define zerg-2base-queen-yield-for-3rd-hatch?
    (and (eq? race 'Zerg)
         (<= total-townhalls-incl-pending 2)
         zerg-3rd-hatch-pro-due?
         (or (and (>= step-cur-queens 2) (or (>= workers 26) (>= minerals 185)) ; pro-data: yield Queen #3+ once 3rd Hatchery is due
                  (not under-attack?) (<= enemy-threat-supply 0)
                  (not zerg-banshee-queen5-floor-needed?) (not zerg-cloaked-air-crisis?) (not enemy-air-dominant?))
             (and (>= step-cur-queens 5)
                  (or (tb? 'hydralisk-den)
                      (not (and under-attack? (> enemy-air-combat-cnt 0)
                                (= (u# 'hydralisk) 0) (= (u# 'corruptor) 0))))))))
  (define zerg-2base-baneling-yield-for-3rd-hatch?
    (and (eq? race 'Zerg) (<= total-townhalls-incl-pending 2) zerg-3rd-hatch-pro-due?
         (not under-attack?) (<= enemy-threat-supply 0) (>= step-cur-queens 2) (< minerals 325))) ; physics: Hatchery(275M) + Baneling(50M)
  (define step-queen-defer-for-first-lings?
    (or (and (or under-attack? (> enemy-threat-supply 2)) (< army-supply 4))
        (and under-early-rush-crisis? (< (u# 'zergling) 8))
        (and early-cheese-flood-active?
             (>= step-cur-queens 1)
             (not (or eff-req-aa? keep-spire-aa? enemy-cap-air? zvp-stargate-threat?)))
        (and (not (or eff-req-aa? keep-spire-aa? enemy-cap-air? zvp-stargate-threat?))
             (rb? 'spawning-pool)
             (or under-attack? (> enemy-threat-supply army-supply)))))
  (define (static-det-repeat-nonblk? s)
    (and (memq s '(spore-crawler photon-cannon missile-turret))
         (not (emergency-cloak-det-boost-info s))
         (not (and (eq? s 'spore-crawler) zerg-banshee-spore-floor-needed?))
         (>= (tb# s) 1)))
  (define (protoss-stargate-nonblk? s)
    (and (eq? race 'Protoss) (eq? s 'stargate)
         (or (and (>= (tb# 'stargate) 1)
                  (or (< minerals 250) (< gas 125))) ; physics: Stargate(150M/150G) + unit buffer
             (and (>= ready-protoss-gateways 3) (>= gas 100) (or (< gas 150) (< minerals 150))) ; physics: Stargate 150M/150G cost
             (and (>= minerals 250) (< gas 75))))) ; physics: Stargate 150G gas floor
  (define (protoss-aa-heavy-escrow-unblk? s)
    (and protoss-aa-stalker-over-heavy-escrow?
         (or (and (memq s '(void-ray tempest)) (or (>= minerals 250) (<= open-stargate-slots 0))) ; physics: Void Ray 250M cost
             (and (eq? s 'robotics-bay) (not protoss-midgame-robo-bay-due?)
                  (or (>= minerals 250) (< gas 150) (< army-supply 20) (>= enemy-air-combat-cnt 4)))))) ; physics: RoboBay 150G cost
  (define (sym-cap-air-plan-bo? sym)
    (define pnode (or (hash-ref plan-next-actions-ht sym #f)
                      (hash-ref plan-next-actions-ht (normalize-brain-sym sym) #f)))
    (and pnode
         (memq (plan-goal-node-reason pnode) '(anti-capital-air opp-cap-air-override))
         (or (and bo-goal-sym (same-brain-sym? sym bo-goal-sym))
             (and (not (memq (plan-goal-node-reason pnode) '(timing-upgrade-plan timing-unit-plan benchmark-unit-plan)))
                  (>= (plan-goal-node-priority-weight pnode) 440.0)))
         #t))
  (define step-terran-proactive-ebay-u
    (cond
      [(and (eq? enemy-race 'Terran) terran-midgame-rax-scale-due? (< (tb# 'barracks) 3))
       539.0] ; governor-param: defer EBay behind TvT 3rd Barracks
      [(and (= (tb# 'barracks-techlab) 0) (= (tb# 'factory-techlab) 0))
       620.0] ; governor-param: outrank simultaneous secondary Factory TechLab when 1st Rax TechLab also due
      [else
       574.0])) ; governor-param: standard proactive 3:45 TvP/TvT EBay priority
  (define step-zerg-aa-lair-survival? (and keep-lair-aa? (rb? 'spawning-pool) (rb? 'hatchery)))
  (define zerg-any-lair-due?
    (and (eq? race 'Zerg)
         (= (tb# 'lair) 0)
         (= (tb# 'hive) 0)
         (or step-zerg-aa-lair-survival? zerg-banshee-lair-rush-due? zerg-anti-muta-lair-due?
             zerg-anti-lib-banshee-lair-due? zerg-bo-lair-due?
             zerg-zvp-dt-lair-due? zerg-emergency-cloak-lair-due? zerg-lifted-lair-due?
             zerg-macro-lair-due? zerg-zvt-early-lair-due? enemy-swarm-host-active?)))
  (define zerg-pause-queen-for-lair?
    (and zerg-any-lair-due?
         (>= minerals 100) ; physics: Lair 150M near-ready
         (>= gas 75) ; physics: Lair 100G near-ready
         (>= step-cur-queens 1)
         (<= open-townhall-slots 1)
         (not zerg-banshee-queen5-floor-needed?)
         (not zerg-heavy-air-queen-due?)
         (not early-worker-rush-active?)
         (not early-ling-rush-defense-active?)))
  (define (singleton-tech-exists? s)
    (or (> (max (tb# s) (rb# s)) 0)
        (and (hash? ws-in-progress-tech-etas)
             (let ([eta (hash-ref ws-in-progress-tech-etas s #f)])
               (and (real? eta) (> eta 0.0))))))
  (define zerg-cap-air-6corruptor-tech-due?
    (and (eq? race 'Zerg)
         (or enemy-cap-air? zerg-skytoss-cap-confirmed? enemy-bc-present?)
         (>= (u# 'corruptor) 6)
         (not supply-preempt-now?)))
  (define zerg-cap-air-open-spire-slot?
    (or (not (hash? open-facility-slots))
        (> (+ (hash-ref open-facility-slots 'spire 0)
              (hash-ref open-facility-slots 'greater-spire 0))
           0)))

  (define regime-extra-rev '())
  (define regime-wanted-ht (make-hasheq))
  (define regime-escrow-ht (make-hasheq))
  (define regime-u-b1-ht   (make-hasheq))
  (define regime-u-b2a-ht  (make-hasheq))
  (define regime-u-b2b-ht  (make-hasheq))
  (define regime-u-b2c1-ht (make-hasheq))
  (define regime-u-b2c2a-ht (make-hasheq))
  (define regime-u-b2c2b-ht (make-hasheq))

  (define (reg! sym active?
                #:band [band #f] #:u [u-floor #f] #:esc? [esc-ok? #f]
                #:extra? [extra? #t] #:wanted? [wanted? #t])
    (when active?
      (when extra? (set! regime-extra-rev (cons sym regime-extra-rev)))
      (when wanted? (hash-set! regime-wanted-ht sym #t))
      (when esc-ok? (hash-set! regime-escrow-ht sym #t))
      (when (and band u-floor)
        (define ht
          (case band
            [(b1)    regime-u-b1-ht]
            [(b2a)   regime-u-b2a-ht]
            [(b2b)   regime-u-b2b-ht]
            [(b2c1)  regime-u-b2c1-ht]
            [(b2c2a) regime-u-b2c2a-ht]
            [else    regime-u-b2c2b-ht]))
        (unless (hash-has-key? ht sym)
          (hash-set! ht sym u-floor)))))

  (define zvz-rush-spine-due?
    (and zvz-early-ling-defense-due? (rb? 'spawning-pool) (< (tb# 'spine-crawler) 1)
         (or (>= (u# 'zergling) 4) (>= minerals 100)))) ; physics: Spine Crawler 100M

  (define (early-worker-rush-core-sym? s #:strict-spine? [strict-spine? #t])
    (and early-worker-rush-active?
         (case race
           [(Zerg) (or (and (= (tb# 'spawning-pool) 0) (eq? s 'spawning-pool))
                       (and (rb? 'spawning-pool)
                            (or (eq? s 'zergling)
                                (and (eq? s 'spine-crawler) (< (tb# 'spine-crawler) 1)
                                     (or (not strict-spine?) (>= (u# 'zergling) 6))))))]
           [(Terran) (or (and (= (tb# 'supply-depot) 0) (eq? s 'supply-depot))
                         (and (= (tb# 'barracks) 0) (> (+ (rb# 'supply-depot) (rb# 'supply-depot-lowered)) 0) (eq? s 'barracks))
                         (and (rb? 'barracks) (eq? s 'marine)))]
           [(Protoss) (or (and (= (tb# 'pylon) 0) (eq? s 'pylon))
                          (and (= (total-gw#) 0) (rb? 'pylon) (eq? s 'gateway))
                          (and (> (ready-gw#) 0) (eq? s 'zealot)))]
           [else #f])))

  ;; Regime 1: worker-rush & zero-townhall rebuild
  (define (register-worker-rush-regime!)
    (reg! race-expand-sym zero-townhall-rebuild-due? #:wanted? #f)
    (reg! race-supply-sym (or supply-crisis? emergency-supply-deficit-active?) #:wanted? #f)
    (when early-worker-rush-active?
      (for ([s (in-list (case race [(Zerg) '(spawning-pool zergling spine-crawler)]
                              [(Terran) '(supply-depot barracks marine)]
                              [(Protoss) '(pylon gateway zealot)] [else '()]))])
        (when (early-worker-rush-core-sym? s #:strict-spine? #f)
          (reg! s #t #:wanted? #f
                #:esc? (or (and (= (tb# early-rush-root-sym) 0) (eq? s early-rush-root-sym))
                           (and root-combat-facility-ready?
                                (or (eq? s early-rush-core-unit-sym)
                                    (and (eq? race 'Zerg) (eq? s 'spine-crawler) (>= (u# 'zergling) 6) (< (tb# 'spine-crawler) 1))))))))))

  ;; Regime 2: cloak-air-crisis (cloak/det, banshee, DT, muta, tempest, cap-air, air-dom)
  (define (register-cloak-air-crisis-regime!)
    ;; Band b2a (highest non-override cloak/air urgency)
    (reg! 'lair (and zerg-townhall-morph-slot-open?
                     (or step-zerg-aa-lair-survival? zerg-banshee-lair-rush-due? zerg-anti-muta-lair-due? zerg-anti-lib-banshee-lair-due?))
          #:band 'b2a #:u (if (or (>= step-cur-queens active-bases) (>= gas 100) zerg-banshee-lair-rush-due? zerg-anti-muta-lair-due? zerg-anti-lib-banshee-lair-due?) 1260.0 920.0) #:esc? zerg-townhall-morph-slot-open?) ; physics: Lair 100G cost
    (reg! 'lair (and zerg-townhall-morph-slot-open? keep-lair-aa?) #:extra? #f)
    (reg! 'engineering-bay terran-det-ebay-due? #:band 'b2a #:u (if terran-confirmed-cloak-ebay-lock? 1255.0 1080.0) #:esc? #t)
    (reg! 'missile-turret terran-det-turret-due? #:band 'b2a
          #:u (cond [terran-confirmed-cloak-turret-lock? 1260.0] [(static-det-repeat-nonblk? 'missile-turret) 860.0] [else 1060.0])
          #:esc? (and (not terran-turret-low-econ-nonblocking?) (or terran-confirmed-cloak-turret-lock? (not (static-det-repeat-nonblk? 'missile-turret)))))
    (reg! 'marine terran-banshee-marine-aa-urgent? #:band 'b2a #:u 1100.0 #:esc? #t #:wanted? #f)
    (reg! 'spore-crawler zerg-cloak-air-spore-due? #:band 'b2a
          #:u (cond [(and zerg-banshee-spore-floor-needed? (or has-lair-or-hive-ready? (> (bldg-count-equivalent total-bldg-counts 'lair) 0) (< gas 100))) 1640.0] ; physics: Lair 100G gas budget
                    [(static-det-repeat-nonblk? 'spore-crawler) 520.0] [enemy-cloaked-threat-active? 1040.0] [else 940.0])
          #:esc? (not (static-det-repeat-nonblk? 'spore-crawler)))
    (reg! 'spore-crawler zerg-zvt-late-lair-emergency-spore-due? #:wanted? #f)
    ;; Anti-capital-air tech promotions: Zerg Flyer Armor + Hive/Viper above Corruptor@1650;
    ;; Protoss Stargate#1@930 > Blink@920 > FleetBeacon@910 > Tempest/Carrier above Stalker@840.
    (reg! 'zerg-flyer-armor-1
          (and zerg-cap-air-6corruptor-tech-due?
               (spire-ready?)
               zerg-cap-air-open-spire-slot?
               (not (step-already-satisfied? 'zerg-flyer-armor-1))
               (>= gas 100)) ; physics: Flyer Carapace 1 costs 150G
          #:band 'b2a #:u 1680.0 #:esc? #t)
    (reg! 'zerg-flyer-armor-2
          (and zerg-cap-air-6corruptor-tech-due?
               has-lair-or-hive-ready?
               (spire-ready?)
               zerg-cap-air-open-spire-slot?
               (memq 'zerg-flyer-armor-1 researched-upgrades)
               (not (step-already-satisfied? 'zerg-flyer-armor-2))
               (>= gas 150)) ; physics: Flyer Carapace 2 costs 225G
          #:band 'b2a #:u 1680.0 #:esc? #t)
    (reg! 'infestation-pit
          (and zerg-cap-air-6corruptor-tech-due?
               has-lair-or-hive-ready?
               (not (singleton-tech-exists? 'infestation-pit))
               (= (tb# 'hive) 0)
               (or (not under-attack?) (>= gas 200)) ; physics: Pit(100G) + Corruptor(100G) under attack
               (>= gas 75))
          #:band 'b2a #:u 1660.0 #:esc? #t)
    (reg! 'hive
          (and zerg-cap-air-6corruptor-tech-due?
               (rb? 'infestation-pit)
               (= (tb# 'hive) 0)
               zerg-townhall-morph-slot-open?
               (or (not under-attack?) (>= gas 200)) ; physics: Hive(150G) + Corruptor gas buffer under attack
               (>= gas 100)) ; physics: Hive costs 150G
          #:band 'b2a #:u 1660.0 #:esc? zerg-townhall-morph-slot-open?)
    (reg! 'viper
          (and zerg-cap-air-6corruptor-tech-due?
               (rb? 'hive)
               (< (u# 'viper) 3)
               (or (not (hash? open-facility-slots)) (> open-larva-cnt 0))
               (>= gas 100)) ; physics: Viper costs 200G
          #:band 'b2a #:u 1660.0 #:esc? #t)
    (reg! 'stargate protoss-anti-tempest-stargate-due? #:band 'b2a
          #:u (if (= (tb# 'stargate) 0) 985.0 885.0) #:esc? #t) ; governor-param: Stargate #1/#2 anti-air priority
    (reg! 'twilight-council
          (and protoss-pure-tempest-air? (tb? 'stargate) (= (tb# 'twilight-council) 0) (= (u# 'void-ray) 0) ; physics: Twilight after Stargate #1 vs Tempests
               (rb? 'cybernetics-core) (>= (u# 'stalker) 4) (not supply-preempt-now?)) ; pro-data: >=4 Stalkers unlock Twilight vs Tempests
          #:band 'b2a #:u 945.0 #:esc? (>= gas 75)) ; physics: Twilight Council 150M/100G near-ready
    (reg! 'blink protoss-anti-tempest-blink-due? #:band 'b2a
          #:u (if (and protoss-pure-tempest-air? (or (tb? 'stargate) (not protoss-anti-tempest-stargate-due?) (>= gas 300))) ; physics: SG#1 or >=300G gate
                  1720.0 920.0) #:esc? #t) ; governor-param: Blink(1720) outranks FleetBeacon(1660) once SG#1 exists
    (reg! 'fleet-beacon protoss-anti-tempest-fleet-beacon-due? #:band 'b2a
          #:u (if (>= (u# 'stalker) 4) 1660.0 910.0) #:esc? #t) ; governor-param: FleetBeacon priority once Blink/Stalker gate met
    (reg! 'gateway protoss-banshee-gate3-due? #:band 'b2a #:u 845.0 #:esc? #t)
    (reg! 'phoenix protoss-pvp-anti-phoenix-phoenix-due? #:band 'b2a #:u 846.0 #:esc? (>= gas 100)) ; physics: Phoenix 100G cost
    (reg! 'stargate protoss-pvp-anti-phoenix-stargate-due? #:band 'b2a #:u 843.0 #:esc? (>= gas 150)) ; physics: Stargate 150G cost
    (reg! 'shield-battery protoss-pvp-anti-phoenix-battery-due? #:band 'b2a #:u 842.0
          #:esc? (and (= (bldg-count-equivalent total-bldg-counts 'shield-battery) 0) (>= minerals 100))) ; physics: Shield Battery 100M
    (reg! 'gateway protoss-pvp-anti-phoenix-gate-due? #:band 'b2a #:u 838.0 #:esc? (>= minerals 150)) ; physics: Gateway 150M
    (reg! 'stalker protoss-urgent-aa-reaper-stalker-due? #:band 'b2a
          #:u (if (or (>= enemy-air-combat-cnt 1) protoss-anti-tempest-pvp-due? protoss-pvp-anti-phoenix-active? protoss-cloaked-air-crisis? protoss-enemy-starport-banshee-threat?)
                  840.0 (if (or early-rush-override-active? protoss-early-mass-reaper-3plus?) 735.0 665.0))
          #:esc? #t)
    (reg! 'phoenix (and protoss-anti-muta-escalation? (rb? 'stargate)
                        (or (not (hash? open-facility-slots)) (> open-stargate-slots 0))
                        (< (u# 'phoenix) (min 10 (max 5 enemy-muta-cnt-now))) (not supply-preempt-now?))
          #:band 'b2a #:u 850.0 #:esc? (>= gas 75))
    (reg! 'archon (and protoss-anti-muta-escalation? (>= (u# 'high-templar) 2)
                       (< (u# 'archon) 4) (not supply-preempt-now?))
          #:band 'b2a #:u 845.0 #:esc? #t)
    (reg! 'shield-battery protoss-anti-muta-battery-due? #:band 'b2a #:u 842.0 #:esc? (>= minerals 100)) ; physics: Shield Battery 100M
    (reg! 'stalker (and protoss-anti-muta-escalation? (rb? 'cybernetics-core)
                        (or (not (hash? open-facility-slots)) (> open-gw-slots-live 0))
                        (< (u# 'stalker) (min 16 (max 8 (* 2 (max 2 enemy-muta-cnt-now))))) (not supply-preempt-now?))
          #:band 'b2a #:u 840.0 #:esc? (>= gas 25))
    (reg! 'photon-cannon (and protoss-anti-muta-escalation? (rb? 'forge)
                              (< (tb# 'photon-cannon) (min 3 (max 1 active-bases))) (not supply-preempt-now?))
          #:band 'b2a #:u 835.0 #:esc? (>= minerals 150)) ; physics: Photon Cannon 150M
    ;; Band b2b (cap-air, anti-muta Zerg, det, air-dom, banshee-raven, ZvP DT, lifted)
    (reg! 'spire zerg-cap-air-spire-due? #:band 'b2b #:u 1660.0 #:esc? #t)
    (reg! 'lair (and zerg-townhall-morph-slot-open? zerg-anti-muta-lair-due?) #:band 'b2b #:u 1260.0 #:esc? zerg-townhall-morph-slot-open? #:extra? #f #:wanted? #f)
    (reg! 'spore-crawler zerg-anti-muta-spore-due? #:band 'b2b
          #:u (if (or has-lair-or-hive-ready? (> (bldg-count-equivalent total-bldg-counts 'lair) 0) (< gas 100)) 1640.0 1190.0) #:esc? #t) ; physics: Lair 100G check
    (reg! 'hydralisk-den (or zerg-cloak-air-hydraden-due?
                             (and zerg-anti-muta-escalation? has-lair-or-hive-ready? (= (tb# 'hydralisk-den) 0)))
          #:band 'b2b #:u 1020.0 #:esc? #t)
    (reg! 'spire (and has-lair-or-hive-ready?
                      (= (tb# 'spire) 0) (= (tb# 'greater-spire) 0)
                      (or zerg-anti-lib-banshee-spire-due?
                          (and (or (= (rb# 'hydralisk-den) 0) (>= (u# 'hydralisk) 4))
                               (or (and zerg-mass-banshee-escalation? (or (tb? 'hydralisk-den) (>= enemy-banshee-cnt 5)))
                                   (and zerg-anti-muta-escalation? (>= enemy-muta-cnt-now 3) (tb? 'hydralisk-den))))))
          #:band 'b2b #:u 1010.0 #:esc? (or (and zerg-anti-lib-banshee-spire-due? (>= gas 100)) (and (>= minerals 150) (>= gas 150)))) ; physics: Spire 200M/200G escrow
    (reg! 'corruptor (and (not zerg-corruptor-capped?) (not supply-preempt-now?)
                          (spire-ready?)
                          (or zerg-anti-lib-banshee-corruptor-due?
                              (and zerg-mass-banshee-escalation? (< (u# 'corruptor) (min 14 (max 6 enemy-banshee-cnt))))
                              (and zerg-anti-muta-escalation? (< (u# 'corruptor) (min 12 (max 6 enemy-muta-cnt-now))))))
          #:band 'b2b #:u 1005.0 #:esc? (>= gas 75))
    (reg! zerg-cloak-air-aa-unit-sym zerg-cloak-air-aa-unit-due? #:band 'b2b
          #:u (if (and (eq? zerg-cloak-air-aa-unit-sym 'corruptor) (or enemy-cap-air? opp-cap-air-override? enemy-bc-present?)) 1650.0 990.0)
          #:esc? (>= gas 25))
    (reg! 'hydralisk (or zerg-anti-lib-banshee-hydra-due?
                         (and zerg-anti-muta-escalation? (rb? 'hydralisk-den)
                              (< (u# 'hydralisk) (min 20 (max 8 (* 2 (max 2 enemy-muta-cnt-now))))) (not supply-preempt-now?)))
          #:band 'b2b #:u 990.0 #:esc? (>= gas 25))
    (reg! 'queen zerg-cloak-air-queen-due?
          #:esc? (and (not zerg-2base-queen-yield-for-3rd-hatch?)
                      (not (and (not zerg-banshee-queen5-floor-needed?)
                                (or zerg-anti-lib-banshee-spire-due? zerg-anti-lib-banshee-corruptor-due? zerg-anti-lib-banshee-hydra-due?)
                                (>= step-cur-queens (max 2 active-bases))))
                      (< step-cur-queens (cond [zerg-mass-banshee-step? 8] [zerg-banshee-queen-surge-step? 7] [else 4]))
                      (or (< step-cur-queens (max 1 active-bases)) zerg-banshee-queen5-floor-needed?
                          (and zerg-banshee-queen-surge-step? (>= minerals 100)) (>= minerals 150)))) ; physics: Queen 150M cost
    (reg! 'starport terran-det-starport-due? #:band 'b2b #:u 945.0 #:esc? #t)
    (reg! 'viking-fighter terran-det-viking-due? #:band 'b2b #:u (and (not (sym-cap-air-plan-bo? 'viking-fighter)) 940.0)
          #:esc? (or (>= gas 75) (and terran-enemy-banshee-starport-tl? (< (u# 'viking-fighter) 4) (>= gas 25))))
    (reg! 'stargate protoss-aa-stargate-due? #:band 'b2b
          #:u (and (or (not protoss-urgent-aa-reaper-stalker-due?) (>= (u# 'stalker) 6))
                   (or protoss-cloaked-air-crisis? enemy-heavy-cap-air?)
                   (= (tb# 'stargate) 0) (>= gas 150) 880.0) ; physics: Stargate 150G cost
          #:esc? (not (protoss-stargate-nonblk? 'stargate)))
    (reg! 'photon-cannon protoss-det-cannon-due? #:band 'b2b #:u (if (static-det-repeat-nonblk? 'photon-cannon) 516.0 870.0)
          #:esc? (not (static-det-repeat-nonblk? 'photon-cannon)))
    (reg! 'forge protoss-det-forge-due? #:band 'b2b #:u 870.0 #:esc? #t)
    (reg! protoss-aa-air-unit-sym
          (and protoss-aa-priority-active?
               (or (>= enemy-air-combat-cnt 3) enemy-heavy-cap-air? protoss-anti-tempest-pvp-due? protoss-cloaked-air-crisis? protoss-confirmed-banshee-or-sptl?)
               (rb? 'stargate)
               (not (and protoss-anti-tempest-vr-capped? (eq? protoss-aa-air-unit-sym 'void-ray))))
          #:band 'b2b
          #:u (and (or (not (hash? open-facility-slots)) (> open-stargate-slots 0))
                   (not (and (eq? protoss-aa-air-unit-sym 'phoenix) protoss-phoenix-capped?))
                   (cond [(or enemy-heavy-cap-air? protoss-anti-tempest-pvp-due?) 1520.0]
                         [(or protoss-cloaked-air-crisis? (and protoss-confirmed-banshee-or-sptl? (< protoss-phoenix-cnt 3))) 860.0]
                         [else 540.0]))
          #:esc? (and (or (not (hash? open-facility-slots)) (> open-stargate-slots 0))
                      (or (not (protoss-aa-heavy-escrow-unblk? protoss-aa-air-unit-sym))
                          (and protoss-confirmed-banshee-or-sptl? (eq? protoss-aa-air-unit-sym 'phoenix) (< protoss-phoenix-cnt 3)))))
    (reg! 'stalker protoss-aa-priority-active? #:band 'b2b
          #:u (and (or protoss-cloaked-air-crisis? enemy-heavy-cap-air?) 820.0)
          #:esc? (and (not protoss-stalker-nonblocking-now?) (>= gas 25)))
    (reg! 'corruptor zerg-air-dom-corruptor-due? #:band 'b2b
          #:u (and (not (sym-cap-air-plan-bo? 'corruptor)) (if (or (> enemy-armored-air-cnt 0) (> enemy-cap-air-cnt 0)) 695.0 680.0)) #:esc? (>= gas 50))
    (reg! 'hydralisk zerg-air-dom-hydra-due? #:band 'b2b #:u (and (not (sym-cap-air-plan-bo? 'hydralisk)) 690.0) #:esc? (>= gas 25))
    (reg! 'phoenix protoss-air-dom-phoenix-due? #:band 'b2b #:u (and (not (sym-cap-air-plan-bo? 'phoenix)) 690.0) #:esc? (>= gas 50))
    (reg! 'stalker protoss-air-dom-stalker-due? #:band 'b2b #:u (and (not (sym-cap-air-plan-bo? 'stalker)) 680.0) #:esc? (>= gas 25))
    (reg! 'viking-fighter terran-air-dom-viking-due? #:band 'b2b #:u (and (not (sym-cap-air-plan-bo? 'viking-fighter)) 680.0) #:esc? (>= gas 50))
    (reg! 'starport terran-air-dom-starport-scale-due? #:band 'b2b #:u (and (not (sym-cap-air-plan-bo? 'starport)) 665.0) #:esc? (>= gas 75))
    (reg! 'raven terran-banshee-raven-due? #:band 'b2b #:u 680.0 #:esc? (>= gas 100)) ; physics: Raven 200G floor
    (reg! 'starport-techlab terran-banshee-sptl-due? #:band 'b2b #:u 670.0 #:esc? (>= gas 25))
    (reg! 'spore-crawler zerg-heavy-air-spore-due? #:band 'b2b #:u 620.0 #:esc? (= (tb# 'spore-crawler) 0) #:wanted? #f)
    (reg! 'queen (and zerg-heavy-air-queen-due? (not zerg-2base-queen-yield-for-3rd-hatch?))
          #:band 'b2b #:u 610.0 #:esc? (>= minerals 100) #:wanted? #f) ; physics: Queen near-ready floor
    (reg! 'overseer (and (not zerg-tight-supply-block-preempt?)
                         (or zerg-zvp-dt-overseer-due? zerg-emergency-cloak-overseer-due?)) #:band 'b2b
          #:u (if (= (u# 'overseer) 0) 1240.0 1030.0) #:esc? (not zerg-tight-supply-block-preempt?))
    (reg! 'lair (and zerg-townhall-morph-slot-open?
                     (or zerg-zvp-dt-lair-due? zerg-emergency-cloak-lair-due?)) #:band 'b2b #:u 1210.0 #:esc? zerg-townhall-morph-slot-open?)
    (reg! 'spire zerg-lifted-spire-due? #:band 'b2b #:u 715.0 #:esc? (>= gas 125)) ; physics: Spire lifted counter gas floor
    (reg! 'lair (and zerg-townhall-morph-slot-open? zerg-lifted-lair-due?) #:band 'b2b #:u 705.0 #:esc? (and zerg-townhall-morph-slot-open? (>= gas 75)))
    (reg! 'mutalisk zerg-lifted-flyer-due? #:band 'b2b #:u 695.0 #:esc? (>= gas 75))
    (reg! 'corruptor zerg-lifted-flyer-due? #:band 'b2b #:u 675.0 #:esc? (>= gas 75))
    (reg! 'roach zerg-zvp-dt-roach-due? #:band 'b2b #:u 660.0 #:esc? #t)
    (reg! 'roach-warren zerg-zvp-dt-rw-due? #:band 'b2b #:u 640.0 #:esc? #t)
    ;; Secondary cloak/air rules (b2c2a/b2c2b & early cap-air/mass-air)
    (reg! 'marine terran-air-dom-marine-due? #:band 'b2c2a #:u 560.0 #:esc? (>= supply-left 1))
    (reg! 'spore-crawler zerg-reactive-cloak-spore-due? #:band 'b2c2a #:u 620.0 #:esc? (= (tb# 'spore-crawler) 0))
    (reg! 'spore-crawler zerg-zvp-proactive-spore-due? #:band 'b2c2a #:u 560.0)
    (reg! 'stargate protoss-aa-stargate-due? #:band 'b2c2b #:u 605.0 #:extra? #f #:wanted? #f)
    (reg! 'stalker protoss-aa-priority-active? #:band 'b2c2b #:u 530.0 #:extra? #f #:wanted? #f)
    (reg! 'extractor zerg-cap-air-extractor-boost? #:band 'b2c2b #:u 525.0 #:esc? #t)
    (reg! 'corruptor zerg-cap-air-corruptor-priority-due? #:esc? #t #:wanted? #f)
    (reg! 'hydralisk-den zerg-mass-air-aa-tech-due? #:esc? (and (not zerg-cap-air-spire-due?) (not zerg-cap-air-corruptor-priority-due?) (not zerg-anti-lib-banshee-spire-due?) (not zerg-anti-lib-banshee-corruptor-due?)) #:wanted? #f)
    (reg! 'hydralisk zerg-mass-air-hydra-due? #:esc? (and (not zerg-cap-air-spire-due?) (not zerg-cap-air-corruptor-priority-due?) (>= gas 25)) #:wanted? #f)
    ;; Cloak-det, Phoenix-closure, and Zerg/Terran anti-capital-air extra candidates
    (when (or enemy-cloaked-threat-active? protoss-anti-dt-or-prism-obs1-urgent?)
      (for ([s (in-list (case race [(Protoss) '(observer photon-cannon robotics-facility forge)]
                              [(Zerg) '(overseer lair spore-crawler)]
                              [(Terran) '(raven missile-turret orbital-command engineering-bay)] [else '()]))])
        (reg! s (and (emergency-cloak-det-boost-info s) #t) #:wanted? #f)))
    (when protoss-phoenix-closure-needed?
      (for ([s (in-list '(tempest void-ray immortal stalker zealot))])
        (reg! s (and (protoss-phoenix-closure-finisher-u s) #t) #:wanted? #f)))
    (when (and (eq? race 'Zerg) enemy-cap-air?)
      (reg! 'queen (and (rb? 'spawning-pool) (< (u# 'queen) desired-queens)) #:wanted? #f)
      (reg! 'spire (and has-lair-or-hive-ready? (= (tb# 'spire) 0) (= (tb# 'greater-spire) 0)) #:wanted? #f)
      (when (spire-ready?)
        (reg! 'corruptor (< (u# 'corruptor) (zerg-enemy-capital-air-corruptor-cap enemy-u-counts eff-req-aa? enemy-race)) #:wanted? #f)
        (reg! 'zerg-flyer-armor-1 #t #:wanted? #f))
      (reg! 'hydralisk (rb? 'hydralisk-den) #:wanted? #f))
    (when (and (eq? race 'Terran) enemy-cap-air?)
      (reg! 'armory (and (or enemy-cap-air-ground-aa? (tb? 'factory-techlab)) (rb? 'factory) (= (tb# 'armory) 0)) #:wanted? #f)
      (reg! 'thor (and (rb? 'factory-techlab) has-ready-armory? (< (u# 'thor) desired-thors)) #:wanted? #f)))

  (define (register-early-cheese-hold-regime!)
    ;; Confirmed early Ling/Marine flood defense above expansion/CyberCore/Drone/Queen
    (when early-cheese-flood-active?
      (case race
        [(Terran)
         (reg! 'marine (and (not terran-tvt-tank1-hard-lock?)
                            (not terran-tvt-factl-priority-due?)
                            (rb? 'barracks)
                            (< army-supply (if terran-pure-ling-flood-reactor-mode? 16 12)))
               #:band 'b2a #:u 955.0 #:esc? #t #:wanted? #f)
         (reg! 'bunker (and (not terran-tvt-tank1-hard-lock?)
                            (not terran-tvt-factl-priority-due?)
                            (or (not terran-walled-now?) under-attack? (>= enemy-zergling-cnt 6) (>= enemy-threat-supply 3.0))
                            (rb? 'barracks)
                            (= (tb# 'bunker) 0))
               #:band 'b2a #:u 910.0 #:esc? #t)]
        [(Protoss)
         (reg! 'zealot (and (> (ready-gw#) 0) (not eff-req-aa?) (not protoss-early-flood-ranged-due?) (< (u# 'zealot) 6))
               #:band 'b2a #:u 965.0 #:esc? #t #:wanted? #f)
         (reg! 'shield-battery (and (rb? 'cybernetics-core) (rb? 'pylon) (< (tb# 'shield-battery) 2))
               #:band 'b2a #:u 920.0 #:esc? #t)]
        [(Zerg)
         (reg! 'zergling (and (rb? 'spawning-pool) (< (u# 'zergling) 18)) ; pro-data: early flood Ling wave target
               #:band 'b2a #:u 960.0 #:esc? #t #:wanted? #f)
         (reg! 'baneling-nest (and (rb? 'spawning-pool)
                                   (= (tb# 'baneling-nest) 0)
                                   (or (not zerg-zvz-rush-suppress-t15-tech?)
                                       zerg-zvz-ling-flood-bn-allowed?)
                                   (or (>= enemy-early-marine-cnt 6)
                                       (and (eq? enemy-race 'Zerg) (>= enemy-zergling-cnt 8)))
                                   (>= gas 25))
               #:band 'b2a #:u (if zerg-zvz-ling-flood-bn-allowed? 965.0 940.0) #:esc? #t)]))
    (when terran-pure-ling-flood-reactor-mode?
      (reg! 'factory-reactor terran-ling-flood-fac-reactor-due? #:band 'b2a
            #:u (if (or (>= (u# 'hellion) 1) (>= (tb# 'bunker) 1) (>= (u# 'marine) 4)) 975.0 930.0) #:esc? #t)
      (reg! 'hellion (and (rb? 'factory) (slot-open? 'factory) (< (u# 'hellion) 8)
                          (>= supply-left 2) (not supply-preempt-now?))
            #:band 'b2a #:u 970.0 #:esc? #t)
      (reg! 'barracks-reactor terran-ling-flood-rax-reactor-due? #:band 'b2a #:u 965.0 #:esc? #t))
    (when (and zerg-zvz-ling-flood-bn-allowed?
               (= (tb# 'baneling-nest) 0)
               (or early-ling-rush-defense-active? (>= enemy-zergling-cnt 8)))
      (reg! 'baneling-nest #t #:band 'b2a #:u 965.0 #:esc? #t))
    (reg! 'immortal l85-protoss-proxy-immortal-due? #:band 'b1
          #:u (and (not (early-proxy-marauder-boost-info 'immortal)) (not (early-ling-rush-boost-info 'immortal)) 750.0) #:esc? #t)
    (reg! 'shield-battery l85-protoss-proxy-battery-due? #:band 'b1
          #:u (and (not (early-proxy-marauder-boost-info 'shield-battery)) (not (early-ling-rush-boost-info 'shield-battery))
                   (not protoss-early-flood-battery-due?) (not protoss-pvp-anti-phoenix-battery-due?)
                   (not protoss-anti-muta-battery-due?) (not protoss-early-reaper-battery-due?) 660.0) #:esc? #t)
    (reg! 'robotics-facility l85-protoss-proxy-robo-due? #:band 'b1 #:u (if l85-protoss-proxy-ready-for-robo? 735.0 640.0) #:esc? #t)
    (reg! 'gateway l85-protoss-pvt-proxy-gate2-due? #:band 'b1 #:u 635.0 #:esc? #t)
    (reg! 'siege-tank l85-terran-ground-static-proxy-tank-due? #:band 'b1 #:u 755.0 #:esc? #t)
    (reg! 'viking-fighter l85-tvp-proxy-viking-due? #:band 'b1 #:u (and (not terran-det-viking-due?) 755.0) #:esc? #t)
    (reg! 'starport l85-tvp-proxy-starport-due? #:band 'b1
          #:u (cond [l85-terran-ground-static-proxy? 635.0]
                    [(and (>= (tb# 'bunker) 1) (>= (u# 'marine) 4)) 745.0]
                    [else 665.0])
          #:esc? (or (not l85-terran-ground-static-proxy?) (>= (u# 'siege-tank) 2)))
    (reg! 'cyclone l85-tvp-proxy-cyclone-due? #:band 'b1 #:u 742.0 #:esc? #t)
    (reg! 'bunker l85-tvp-proxy-bunker-due? #:band 'b1 #:u (and (not terran-early-proxy-bunker1-due?) 650.0) #:esc? #t)
    (reg! 'factory l85-tvp-proxy-factory-due? #:band 'b1 #:u (and (not terran-early-reaper-fac1-unlock?) (not terran-overdue-first-factory-unlock?) 645.0) #:esc? #t)
    (reg! 'factory-techlab l85-tvp-proxy-factl-due? #:band 'b1
          #:u (cond [l85-terran-ground-static-proxy? 750.0]
                    [(and terran-first-factl-priority-due? (>= (tb# 'barracks-techlab) 1)) #f]
                    [else 642.0])
          #:esc? #t)
    (reg! 'missile-turret l85-tvp-proxy-turret-due? #:band 'b1 #:u (and (not terran-det-turret-due?) 640.0) #:esc? #t)
    (reg! 'factory-techlab l85-tvz-roach-factl-due? #:band 'b1
          #:u (cond [terran-tvz-ground-proxy-no-air? 750.0]
                    [(and terran-first-factl-priority-due? (>= (tb# 'barracks-techlab) 1)) #f]
                    [else 655.0]) #:esc? #t)
    (reg! 'bunker l85-tvz-roach-bunker-due? #:band 'b1
          #:u (cond [terran-tvz-ground-proxy-no-air? 745.0]
                    [(or terran-early-proxy-bunker1-due? terran-rush-survival-bunker-due?) #f]
                    [else 650.0]) #:esc? #t)
    (reg! 'gateway protoss-pvz-wall-slot3-gate2-due? #:band 'b1
          #:u (and (not (early-proxy-marauder-boost-info 'gateway)) (not (early-ling-rush-boost-info 'gateway)) 594.0) #:esc? #t)
    ;; Band b2a (early reaper & Terran rush survival)
    (reg! 'shield-battery protoss-early-reaper-battery-due? #:band 'b2a #:u 680.0 #:esc? (>= minerals 100)) ; physics: Shield Battery 100M
    (reg! 'marine (and terran-early-proxy-ground-rush-due? (< (u# 'marine) 4)) #:band 'b2a #:u 740.0 #:extra? #f #:wanted? #f)
    (reg! 'bunker terran-early-proxy-bunker1-due? #:band 'b2a #:u 735.0 #:extra? #f #:wanted? #f)
    (reg! 'bunker (or terran-rush-survival-bunker-due?
                      (and terran-anti-mass-reaper-active?
                           under-attack?
                           (= (tb# 'bunker) 0)
                           (rb? 'barracks)
                           (>= (+ (u# 'marine) (u# 'marauder)) 1))) ; physics: >=1 bio occupant for 1st defensive Bunker
          #:band 'b2a
          #:u (let ([bunk-ok? (and (= (tb# 'bunker) 0)
                                   (or (= (rb# 'factory) 0)
                                       (and (hash? open-facility-slots) (<= (hash-ref open-facility-slots 'factory 0) 0))
                                       (>= minerals 200)))]) ; physics: Bunker(100M) + unit(100M)
                (cond [(and (or (>= enemy-reaper-cnt 4) (and (< frame (SC2-SECONDS->FRAMES 270.0)) (>= enemy-reaper-cnt 3))) bunk-ok?) 735.0]
                      [(and (>= enemy-reaper-cnt 2) bunk-ok?) 660.0]
                      [else 640.0]))
          #:esc? #t #:wanted? #f)
    (reg! 'siege-tank (and terran-anti-mass-reaper-active?
                           (rb? 'factory-techlab)
                           (slot-open? 'factory)
                           (>= supply-left 3)) ; physics: Siege Tank 3-supply cost
          #:band 'b2a
          #:u (if (and (>= gas 125) ; physics: Siege Tank 125G cash-ready
                       (or (>= (u# 'hellion) 2) ; pro-data: >=2 Hellions mobile screen before Tank
                           (>= minerals 200) ; physics: Tank(150M) + Marine(50M) bundle bank
                           (>= enemy-reaper-cnt 6))) ; pro-data: >=6 Reapers require Siege Tank anchor immediately
                  745.0 ; governor-param: Siege Tank outranks Hellion once cash-ready or >=6 Reapers
                  642.0) ; governor-param: outrank 3rd Rax/CC while preserving 160M Hellion+Marine bundle
          #:esc? (and (>= gas 125) ; physics: Siege Tank 125G cost
                      (or (>= (u# 'hellion) 2) (>= minerals 200) (>= enemy-reaper-cnt 6)))) ; pro-data: anti-Reaper Tank escrow gate
    (reg! 'factory-techlab (and terran-anti-mass-reaper-active?
                                (rb? 'factory)
                                (= (tb# 'factory-techlab) 0)
                                (slot-open? 'factory)
                                (>= (u# 'hellion) 2) ; pro-data: attach FactoryTechLab after 2 Hellions for Siege Tank #1
                                (>= gas 50)) ; physics: 50M/25G TechLab + 25G buffer
          #:band 'b2a #:u 742.0 #:esc? (>= minerals 50)) ; governor-param: outrank Hellion #3 so Tank #1 unlocks
    (reg! 'hellion (or terran-rush-survival-hellion-due?
                       (and terran-anti-mass-reaper-active?
                            (rb? 'factory)
                            (slot-open? 'factory)
                            (not (and (= (tb# 'factory-techlab) 0) (>= (u# 'hellion) 2) (>= gas 50))) ; physics: yield bare Factory to TechLab
                            (>= supply-left 2))) ; physics: Hellion 2-supply cost
          #:band 'b2a
          #:u (cond [early-ling-rush-defense-active? 970.0]
                    [(or terran-anti-mass-reaper-active?
                         (and (< frame (SC2-SECONDS->FRAMES 270.0)) (>= enemy-reaper-cnt 3))) 740.0] ; governor-param: Hellion anti-Reaper priority
                    [early-rush-override-active? 730.0] [else 675.0])
          #:esc? #t)
    (reg! 'marauder (and terran-anti-mass-reaper-active?
                         (rb? 'barracks-techlab)
                         (slot-open? 'barracks)
                         (>= supply-left 2)) ; physics: Marauder 2-supply cost
          #:band 'b2a #:u 672.0 #:esc? (and (>= minerals 100) (>= gas 25))) ; physics: Marauder 100M/25G anti-Reaper priority
    (reg! 'factory terran-early-reaper-fac1-unlock? #:band 'b2a #:u 668.0 #:esc? (and (>= minerals 150) (>= gas 100))) ; physics: Factory 150M/100G cost
    (reg! 'orbital-command terran-reaper-oc1-unlock? #:band 'b2a #:u 645.0)
    (reg! 'barracks-reactor terran-rush-survival-rax-reactor-due? #:band 'b2a #:u 662.0 #:esc? #t)
    (reg! 'marine terran-rush-survival-marine-due? #:band 'b2a
          #:u (if (and (< frame (SC2-SECONDS->FRAMES 270.0)) (>= enemy-reaper-cnt 3) (not terran-rush-survival-rax-reactor-due?)) 660.0 655.0) #:esc? #t)
    ;; Early flood / wall / mass-roach / unwalled punish
    (reg! 'zealot protoss-early-breach-zealot-due? #:esc? #t #:wanted? #f)
    (reg! 'shield-battery protoss-early-flood-battery-due? #:esc? #t #:wanted? #f)
    (reg! protoss-early-flood-ranged-sym protoss-early-flood-ranged-due? #:esc? #t #:wanted? #f)
    (reg! 'spawning-pool zvz-safe-pool-first-due? #:esc? #t #:wanted? #f)
    (reg! 'roach-warren zerg-zvz-heavy-roach-rw-due?)
    (reg! 'robotics-facility protoss-pvz-mass-roach-robo-due? #:esc? #t)
    (reg! 'immortal protoss-pvz-mass-roach-immortal-due? #:esc? #t)
    (reg! 'concussive-shells terran-tvt-marauder-concussive-due?)
    (reg! 'zealot pvz-early-ling-zealot-pump? #:band 'b2c2a #:u 660.0 #:esc? #t)
    (reg! 'gateway pvz-ling-extra-gate-due? #:band 'b2c2a #:u 585.0)
    (reg! 'zealot pvz-first-zealot-wall-due? #:band 'b2c2a #:u 580.0 #:esc? #t)
    (reg! 'adept protoss-unwalled-adept-punish-due? #:band 'b2c2b #:u 562.0
          #:esc? (and (>= minerals 90) (or (not (hash? open-facility-slots)) (= (hash-ref open-facility-slots 'townhall 0) 0) (>= minerals 150))) #:wanted? #f) ; physics: Adept(100M) + Probe(50M)
    (reg! 'metabolic-boost zerg-unwalled-speed-upgrade-due? #:band 'b2c2b #:u 525.0 #:esc? (>= gas 75))
    (reg! 'zergling zerg-unwalled-speedling-punish-due? #:band 'b2c2b #:u 510.0 #:esc? #t #:wanted? #f)
    ;; Consolidated early-cheese extra/wanted/escrow/b2c1 rules
    (when protoss-early-flood-idle-bank-break?
      (for ([s (in-list '(shield-battery gateway cybernetics-core pylon))]) (reg! s #t #:wanted? #f)))
    (when (and tvz-early-wall-marine-before-cc-escrow? (< minerals 400) (rb? 'barracks)) ; physics: CC 400M bank check
      (reg! 'marine #t #:esc? #t #:wanted? #f)
      (reg! 'supply-depot #t #:wanted? #f))
    (reg! 'zealot (and protoss-early-rush-zealot-first? (> (ready-gw#) 0)) #:esc? #t)
    (when early-rush-override-active?
      (reg! early-rush-root-sym (= (tb# early-rush-root-sym) 0) #:esc? #t)
      (when root-combat-facility-ready?
        (reg! early-rush-core-unit-sym #t #:esc? #t)
        (let ([def-ok? (and (< (tb# early-rush-def-bldg-sym) 1) (or (>= army-supply 2) (>= minerals 150)))]) ; physics: def bldg(100M) + unit(50M)
          (reg! early-rush-def-bldg-sym (< (tb# early-rush-def-bldg-sym) 1) #:extra? def-ok?
                #:esc? (and def-ok? (not (and early-worker-rush-active? (eq? race 'Zerg) (< (u# 'zergling) 6))))))))
    (when terran-early-rush-hold?
      (reg! 'marine #t #:extra? (and (rb? 'barracks) (< (u# 'marine) 6))
            #:band 'b2c1 #:u (and (< (u# 'marine) 6) 640.0) #:esc? (< (u# 'marine) 6))
      (reg! 'supply-depot (and (not early-worker-rush-active?) (or (< (tb# 'supply-depot) 2) (<= supply-left 4)))
            #:extra? (< (tb# 'supply-depot) 2) #:wanted? (<= supply-left 4)))
    (when (and zvz-early-ling-wave2-hold? (rb? 'spawning-pool))
      (reg! 'zergling #t #:esc? #t #:wanted? #f)
      (reg! 'spine-crawler (= (tb# 'spine-crawler) 0) #:esc? (>= (u# 'zergling) 4) #:wanted? #f)
      (reg! 'queen (= (u# 'queen) 0) #:esc? (>= (u# 'zergling) 6) #:wanted? #f))
    (when zvz-early-ling-defense-due?
      (reg! 'spawning-pool (= (tb# 'spawning-pool) 0) #:band 'b2c1 #:u 720.0 #:esc? #t)
      (let ([ling-ok? (and (rb? 'spawning-pool) (< (u# 'zergling) 8))])
        (reg! 'zergling #t #:extra? ling-ok? #:band 'b2c1 #:u (and ling-ok? 660.0) #:esc? ling-ok?))
      (reg! 'spine-crawler #t #:extra? (and (rb? 'spawning-pool) (< (tb# 'spine-crawler) 1))
            #:band 'b2c1 #:u (and zvz-rush-spine-due? 650.0) #:esc? zvz-rush-spine-due?))
    (when early-ling-rush-defense-active?
      (for ([s (in-list (case race [(Zerg) '(spawning-pool zergling spine-crawler)] [(Terran) '(barracks marine bunker)] [(Protoss) '(gateway zealot adept shield-battery)] [else '()]))])
        (reg! s (and (early-ling-rush-boost-info s) #t) #:wanted? #f)))
    (when (or early-proxy-marauder-rush-active? terran-tvt-early-mass-marauder-hold?)
      (for ([s (in-list (case race [(Terran) '(siege-tank bunker factory-techlab barracks factory marine marauder)] [(Protoss) '(immortal robotics-facility warp-gate-research shield-battery stalker zealot gateway)] [else '()]))])
        (reg! s (and (early-proxy-marauder-boost-info s) #t) #:wanted? #f)))
    (reg! 'cybernetics-core (and (eq? race 'Protoss) under-early-rush-crisis? (not pvz-early-ling-zealot-pump?)
                                 (not (and early-worker-rush-active? (< (u# 'zealot) 2)))
                                 root-combat-facility-ready? (= (tb# 'cybernetics-core) 0)) #:wanted? #f)
    (reg! 'spawning-pool (and (eq? race 'Zerg) (or under-early-rush-crisis? under-attack? (> enemy-threat-supply 0))
                              (>= workers 2) (= (tb# 'spawning-pool) 0)) #:wanted? #f))

  (define (register-siege-t3-counter-regime!)
    (reg! 'immortal protoss-pvt-anti-tank-immortal-due? #:band 'b1
          #:u (and (not (early-proxy-marauder-boost-info 'immortal)) (not (early-ling-rush-boost-info 'immortal)) 635.0) #:esc? #t)
    (reg! 'viking-fighter terran-tvp-anti-colossus-viking-due? #:band 'b2b #:u (if (> enemy-colossus-cnt 0) 645.0 615.0) #:esc? (>= gas 50))
    (reg! 'siege-tank terran-tvt-tank4-lock-due? #:band 'b2b #:u 660.0 #:esc? #t)
    (reg! 'viking-fighter terran-tvt-viking-control-due? #:band 'b2b #:u 635.0 #:esc? (>= gas 75))
    (reg! 'siege-tank terran-core-tank-floor-due? #:band 'b2b
          #:u (cond [terran-tvz-ground-proxy-no-air? 755.0] [(eq? enemy-race 'Terran) 645.0] [terran-tvz-roach-bust-detected? 660.0] [else 605.0]) #:esc? #t)
    (reg! 'marauder terran-tvz-ground-proxy-marauder-due? #:band 'b2b #:u 670.0 #:esc? (and (>= minerals 100) (>= gas 25))) ; physics: Marauder 100M/25G anti-Roach
    (reg! 'siege-tank terran-tvp-anti-stalker-tank-train-due? #:band 'b2b #:u 635.0 #:esc? (>= gas 75) #:wanted? #f)
    (reg! 'baneling zerg-zvt-heavy-marine-baneling-due? #:band 'b2b #:u 625.0 #:esc? (>= gas 25) #:extra? #f #:wanted? #f)
    (reg! 'zergling zerg-zvt-heavy-marine-morph-lings-due? #:band 'b2b #:u 605.0 #:esc? (< (u# 'zergling) 6) #:extra? #f #:wanted? #f)
    (reg! 'ghost-academy terran-anti-ht-archon-ghost-academy-due? #:band 'b2b
          #:u (if enemy-high-sustain-gnd? 628.0 610.0) #:esc? (>= gas 50)) ; governor-param: Ghost Academy EMP counter priority
    (reg! 'ghost terran-anti-ht-archon-ghost-due? #:band 'b2b #:u 665.0 #:esc? (>= gas 75)) ; physics: Ghost 150M/125G EMP counter
    (reg! 'barracks-techlab terran-anti-ht-archon-rax-tl-due? #:band 'b2b
          #:u (if enemy-high-sustain-gnd? 612.0 595.0) #:esc? (>= gas 25)) ; physics: BarracksTechLab 50M/25G unlocks Ghost
    (when (and (eq? race 'Terran) enemy-high-sustain-gnd? (not enemy-cap-air?) (not supply-preempt-now?))
      (reg! 'factory-techlab (and (rb? 'factory) (= (tb# 'factory-techlab) 0)
                                  (not (facility-addon-slot-occupied? 'factory-techlab ready-bldg-counts total-bldg-counts #:min-ready-floor 1)))
            #:band 'b2b #:u 632.0 #:esc? (>= gas 25)) ; physics: FactoryTechLab 50M/25G unlocks Siege Tank
      (reg! 'siege-tank (and (rb? 'factory-techlab) (slot-open? 'factory) (< (u# 'siege-tank) 8)) ; pro-data: 8-Tank 13t splash vs sustain ground
            #:band 'b2b #:u 650.0 #:esc? (>= gas 100))) ; physics: Siege Tank 150M/125G near-ready
    ;; Protoss anti-mass-biological-caster ladder (Queens/Infestors/casters -> Robo Colossus + Templar Feedback/Storm/Archon)
    (when protoss-anti-mass-caster-active?
      (reg! 'robotics-facility (and (rb? 'cybernetics-core) (= (tb# 'robotics-facility) 0)) ; physics: singleton Robo root
            #:band 'b2b #:u 626.0 #:esc? (and (>= minerals 150) (>= gas 75))) ; physics: Robotics Facility 200M/100G near-ready
      (reg! 'immortal (and (rb? 'robotics-facility) (or (not (hash? open-facility-slots)) (> open-robo-slots 0))
                           (= (rb# 'robotics-bay) 0) (< (u# 'immortal) 4)) ; pro-data: <=4 Immortals before RoboBay ready
            #:band 'b2b #:u 624.0 #:esc? (and (>= minerals 200) (>= gas 75))) ; physics: Immortal 275M/100G anchor
      (reg! 'robotics-bay (and (rb? 'robotics-facility) (= (tb# 'robotics-bay) 0) (>= gas 100)) ; physics: Robotics Bay 150M/150G near-ready
            #:band 'b2b #:u 636.0 #:esc? (and (>= minerals 125) (>= gas 100))) ; physics: Robotics Bay unlocks Colossus splash
      (reg! 'colossus (and (rb? 'robotics-bay) (rb? 'robotics-facility) (or (not (hash? open-facility-slots)) (> open-robo-slots 0))
                           (< (u# 'colossus) (if (>= (eu# 'viking-fighter) 5) 1 4))) ; pro-data: 4 Colossi (1 vs >=5 Vikings)
            #:band 'b2b #:u 644.0 #:esc? (and (>= minerals 225) (>= gas 150))) ; physics: Colossus 300M/200G outranges 5t Queens
      (reg! 'extended-thermal-lance (and (rb? 'robotics-bay) (>= (u# 'colossus) 1) (slot-open? 'robotics-bay)
                                         (not (step-already-satisfied? 'extended-thermal-lance)))
            #:band 'b2b #:u 646.0 #:esc? (and (>= minerals 125) (>= gas 125))) ; physics: Thermal Lance 150M/150G gives 9t splash
      (reg! 'twilight-council (and (rb? 'cybernetics-core) (= (tb# 'twilight-council) 0) (>= gas 75))
            #:band 'b2b #:u 616.0 #:esc? (and (>= minerals 100) (>= gas 75))) ; physics: Twilight Council 150M/100G near-ready
      (reg! 'templar-archive (and (rb? 'twilight-council) (= (tb# 'templar-archive) 0) (>= gas 125)) ; physics: Templar Archive 200G near-ready
            #:band 'b2b #:u 632.0 #:esc? (and (>= minerals 100) (>= gas 125))) ; physics: Templar Archive 150M/200G unlocks Feedback/Storm
      (reg! 'psi-storm (and (rb? 'templar-archive) (not protoss-psi-storm-done-or-pending?)
                            (slot-open? 'templar-archive) (>= gas 150)) ; physics: Psi Storm 200G near-ready
            #:band 'b2b #:u 635.0 #:esc? (and (>= minerals 150) (>= gas 150))) ; physics: Psi Storm 200M/200G near-ready
      (reg! 'archon (and (rb? 'templar-archive)
                         (>= (u# 'high-templar) (if (memq 'psi-storm researched-upgrades) 4 2))
                         (< (u# 'archon) 6)) ; pro-data: 6-Archon 35-dmg biological splash ceiling
            #:band 'b2b #:u 630.0) ; physics: Archon biological splash counter vs Queens/Ravagers
      (reg! 'high-templar (and (rb? 'templar-archive)
                               (or (not (hash? open-facility-slots)) (> open-gw-slots-live 0))
                               (>= gas 100) (< (u# 'high-templar) 6)) ; physics: High Templar 50M/150G Feedback counter
            #:band 'b2b #:u 628.0 #:esc? (and (>= minerals 50) (>= gas 100)))) ; physics: High Templar 50M/150G near-ready
    ;; Zerg anti-sustained-caster ground ladder (Queens/Infestors/casters -> Hydra + Lurker 9-10t linear AoE + Ravager Bile)
    (when (and (eq? race 'Zerg) enemy-sustain-gnd? (not enemy-cap-air?) (not supply-preempt-now?))
      (reg! 'lair (and (rb? 'spawning-pool) (= (tb# 'lair) 0) (= (tb# 'hive) 0) zerg-townhall-morph-slot-open?)
            #:band 'b2b #:u 625.0 #:esc? (and zerg-townhall-morph-slot-open? (>= gas 75))) ; physics: Lair 150M/100G unlocks Hydra/Lurker Den
      (reg! 'hydralisk-den (and has-lair-or-hive-ready? (= (tb# 'hydralisk-den) 0))
            #:band 'b2b #:u 634.0 #:esc? (and (>= minerals 75) (>= gas 75))) ; physics: Hydralisk Den 100M/100G unlocks Hydra/Lurker
      (reg! 'lurker-den (and (rb? 'hydralisk-den) (= (tb# 'lurker-den) 0))
            #:band 'b2b #:u 640.0 #:esc? (and (>= minerals 75) (>= gas 100))) ; physics: Lurker Den 100M/150G unlocks Lurker
      (reg! 'lurker (and (rb? 'lurker-den) (>= (u# 'hydralisk) 1) (< (u# 'lurker) 10)) ; pro-data: 10-Lurker 9-10t linear AoE line
            #:band 'b2b #:u 646.0 #:esc? (and (>= minerals 50) (>= gas 75))) ; physics: Lurker morph 50M/100G outranges Queens
      (reg! 'hydralisk (and (rb? 'hydralisk-den) (< (u# 'hydralisk) 18)) ; pro-data: 18-Hydra DPS + Lurker morph pool
            #:band 'b2b #:u 628.0 #:esc? (>= gas 25)) ; physics: Hydralisk 100M/50G ranged DPS
      (reg! 'ravager (and (rb? 'roach-warren) (>= (u# 'roach) 1) (< (u# 'ravager) 6)) ; pro-data: 6-Ravager Corrosive Bile support
            #:band 'b2b #:u 624.0 #:esc? (>= gas 50))) ; physics: Ravager morph 25M/75G Corrosive Bile
    ;; 3-race anti-Swarm-Host mobile air/splash counter ladder (>=3 Swarm Hosts)
    (when enemy-swarm-host-active?
      (case race
        [(Zerg)
         (reg! 'lair (and (rb? 'spawning-pool) (= (tb# 'lair) 0) (= (tb# 'hive) 0) zerg-townhall-morph-slot-open?)
               #:band 'b2b #:u 625.0 #:esc? (and zerg-townhall-morph-slot-open? (>= gas 75))) ; physics: Lair 150M/100G unlocks Spire
         (reg! 'spire (and has-lair-or-hive-ready? (= (tb# 'spire) 0) (= (tb# 'greater-spire) 0))
               #:band 'b2b #:u 630.0 #:esc? (and (>= minerals 150) (>= gas 150))) ; physics: Spire 200M/200G unlocks Mutalisk
         (reg! 'mutalisk (and (spire-ready?) (< (u# 'mutalisk) (min 14 (max 8 (* 2 enemy-swarm-host-cnt)))))
               #:band 'b2b #:u 640.0 #:esc? (and (>= minerals 100) (>= gas 75))) ; physics: Mutalisk 100M/100G hunts Swarm Hosts on CD
         (reg! 'baneling-nest (and (rb? 'spawning-pool) (= (tb# 'baneling-nest) 0))
               #:band 'b2b #:u 612.0 #:esc? (>= gas 25)) ; physics: Baneling Nest 100M/50G clears Locust waves
         (reg! 'baneling (and (rb? 'baneling-nest) (>= (u# 'zergling) 2) (< (u# 'baneling) (min 12 (max 6 (* 2 enemy-swarm-host-cnt)))))
               #:band 'b2b #:u 622.0 #:esc? (>= gas 25)) ; physics: Baneling splash clears Locust waves
         (reg! 'zergling (and (rb? 'spawning-pool) (rb? 'baneling-nest) (< (u# 'zergling) 8) (< (u# 'baneling) 6))
               #:band 'b2b #:u 595.0)]
        [(Terran)
         (reg! 'armory (and (rb? 'factory) (= (tb# 'armory) 0))
               #:band 'b2b #:u 626.0 #:esc? (and (>= minerals 100) (>= gas 75))) ; physics: Armory 150M/100G unlocks Hellbat
         (reg! 'hellbat (and (rb? 'factory) (rb? 'armory) (slot-open? 'factory)
                             (< (u# 'hellbat) (min 10 (max 4 enemy-swarm-host-cnt))))
               #:band 'b2b #:u (if (and (>= (u# 'siege-tank) 2) (< (u# 'hellbat) 4)) 665.0 634.0) #:esc? (>= minerals 100)) ; physics: Hellbat 100M splash clears Locust waves
         (reg! 'starport (and (rb? 'factory) (= (tb# 'starport) 0))
               #:band 'b2b #:u 625.0 #:esc? (and (>= minerals 100) (>= gas 75))) ; physics: Starport 150M/100G unlocks Banshee/Viking
         (reg! 'starport-techlab (and (rb? 'starport) (= (tb# 'starport-techlab) 0)
                                      (not (facility-addon-slot-occupied? 'starport-techlab ready-bldg-counts total-bldg-counts #:min-ready-floor 1)))
               #:band 'b2b #:u 622.0 #:esc? (>= gas 25)) ; physics: StarportTechLab unlocks Banshee
         (reg! 'banshee (and (rb? 'starport-techlab) (slot-open? 'starport)
                             (< (u# 'banshee) (min 6 (max 3 enemy-swarm-host-cnt))))
               #:band 'b2b #:u 638.0 #:esc? (and (>= minerals 100) (>= gas 75))) ; physics: Banshee 150M/100G hunts Swarm Hosts on CD
         (reg! 'viking-fighter (and (rb? 'starport) (slot-open? 'starport)
                                    (< (u# 'viking-fighter) (min 6 (max 3 enemy-swarm-host-cnt))))
               #:band 'b2b #:u 620.0 #:esc? (and (>= minerals 100) (>= gas 50)))] ; physics: Viking intercepts flying Locusts/spotters
        [(Protoss)
         (reg! 'stargate (and (rb? 'cybernetics-core) (< (tb# 'stargate) (if (>= active-bases 3) 2 1)))
               #:band 'b2b #:u 625.0 #:esc? (and (>= minerals 100) (>= gas 100))) ; physics: Stargate 150M/150G unlocks air punishers
         (reg! 'oracle (and (rb? 'stargate) (slot-open? 'stargate) (< (u# 'oracle) 2))
               #:band 'b2b #:u 638.0 #:esc? (and (>= minerals 125) (>= gas 125))) ; physics: Oracle Revelation + Pulsar Beam vs Swarm Hosts
         (reg! 'void-ray (and (rb? 'stargate) (slot-open? 'stargate)
                              (< (u# 'void-ray) (min 6 (max 3 enemy-swarm-host-cnt))))
               #:band 'b2b #:u 632.0 #:esc? (and (>= minerals 175) (>= gas 125))) ; physics: VoidRay 250M/150G snipes Swarm Hosts
         (reg! 'phoenix (and (rb? 'stargate) (slot-open? 'stargate)
                             (< (u# 'phoenix) (min 6 (max 3 enemy-swarm-host-cnt))))
               #:band 'b2b #:u 624.0 #:esc? (and (>= minerals 125) (>= gas 75))) ; physics: Phoenix lifts Swarm Hosts and controls flanks
         (reg! 'zealot (and (> (ready-gw#) 0)
                            (or (not (hash? open-facility-slots)) (> open-gw-slots-live 0))
                            (< (u# 'zealot) (min 10 (max 6 enemy-swarm-host-cnt))))
               #:band 'b2b #:u 610.0 #:esc? (>= minerals 100))])) ; physics: Zealot 100M runby punishes Swarm Hosts on CD
    ;; Zerg T3 anti-turtle-mech / anti-tank ladder
    (when zerg-t3-siege-tech-active?
      (define zt3-heavy-tank? (or enemy-turtle-mech? (>= enemy-turtle-tank-cnt 4))) ; pro-data: >=4 Siege Tanks heavy siege threshold
      (define zt3-beat-single-lib?
        (and zt3-heavy-tank? (= enemy-banshee-cnt 0) (= enemy-muta-cnt-now 0) ; physics: zero cloak/muta air crisis
             (not enemy-cap-air?) (not opp-cap-air-override?)))
      (define zt3-ground-core-ready?
        (or (>= (+ (u# 'ravager) (u# 'baneling)) 2)
            (>= (+ (u# 'ravager) (u# 'baneling) (u# 'hydralisk) (u# 'lurker)
                   (u# 'corruptor) (u# 'viper) (u# 'brood-lord))
                4)
            (>= gas 150))) ; physics: Hive(150G) already funded or midgame gas-army floor ready
      (define zt3-hive-urgent? (and zt3-heavy-tank? zt3-ground-core-ready?))
      (reg! 'brood-lord (and (rb? 'greater-spire) (u? 'corruptor)
                             (< (u# 'brood-lord) (if (>= active-bases 4) 12 8)) (not supply-preempt-now?))
            #:band 'b2b #:u (cond [zt3-beat-single-lib? 1060.0] [zt3-heavy-tank? 920.0] [else 680.0]) ; governor-param: outrank single-Lib Corruptor
            #:esc? (>= gas (if zt3-heavy-tank? 50 100))) ; physics: Brood Lord T3 siege breaker
      (reg! 'viper (and (rb? 'hive) (< (u# 'viper) 4) (not supply-preempt-now?))
            #:band 'b2b #:u (cond [zt3-beat-single-lib? 1055.0] [zt3-heavy-tank? 910.0] [else 670.0]) ; governor-param: Viper outranks single-Lib AA
            #:esc? (>= gas (if zt3-heavy-tank? 50 150))) ; physics: Viper Blinding Cloud/Abduct vs Tanks
      (reg! 'greater-spire (and (rb? 'hive) (rb? 'spire) (= (tb# 'greater-spire) 0))
            #:band 'b2b #:u (cond [(and zt3-hive-urgent? zt3-beat-single-lib?) 1050.0] [zt3-hive-urgent? 895.0] [else 635.0]) ; governor-param: Greater Spire priority
            #:esc? (>= gas (if zt3-hive-urgent? 50 150))) ; physics: Greater Spire T3 morph
      (reg! 'hive (and (rb? 'infestation-pit) (= (tb# 'hive) 0) zerg-townhall-morph-slot-open?)
            #:band 'b2b #:u (cond [(and zt3-hive-urgent? zt3-beat-single-lib?) 1045.0] [zt3-hive-urgent? 885.0] [else 620.0]) ; governor-param: Hive priority
            #:esc? (and zerg-townhall-morph-slot-open? (>= gas (if zt3-hive-urgent? 50 150)))) ; physics: Hive T3 unlock
      (reg! 'spire (and has-lair-or-hive-ready? (= (tb# 'spire) 0) (= (tb# 'greater-spire) 0))
            #:band 'b2b #:u (cond [(and zt3-hive-urgent? zt3-beat-single-lib?) 1040.0] [zt3-hive-urgent? 875.0] [else 615.0]) ; governor-param: Spire prereq priority
            #:esc? (>= gas (if zt3-hive-urgent? 50 150))) ; physics: Spire prereq for Brood Lord
      (reg! 'infestation-pit (and (rb? 'lair) (= (tb# 'hive) 0) (not (singleton-tech-exists? 'infestation-pit)))
            #:band 'b2b #:u (cond [(and zt3-hive-urgent? zt3-beat-single-lib?) 1042.0] [zt3-hive-urgent? 880.0] [else 610.0]) ; governor-param: Infestation Pit priority
            #:esc? (>= gas (if zt3-hive-urgent? 50 100))) ; physics: Infestation Pit critical path to Hive/Viper
      (reg! 'corruptor (and (spire-ready?)
                            (< (+ (u# 'corruptor) (u# 'brood-lord)) (if (>= active-bases 4) 14 10)) (not supply-preempt-now?))
            #:band 'b2b #:u (if (and zt3-heavy-tank? (or (tb? 'hive) (tb? 'greater-spire))) 855.0 600.0)
            #:esc? (>= gas (if zt3-heavy-tank? 50 100)))) ; physics: Corruptor morph base for Brood Lord
    ;; Protoss T3 anti-turtle-mech ladder
    (when protoss-anti-turtle-mech-active?
      (define sg-rdy? (and (rb? 'stargate) (rb? 'fleet-beacon) (slot-open? 'stargate) (not supply-preempt-now?)))
      (reg! 'tempest (and sg-rdy? (< (u# 'tempest) (if (>= active-bases 4) 8 6)))
            #:band 'b2b #:u 680.0 #:esc? (>= gas 125) #:wanted? #f) ; physics: Tempest 175G near-ready
      (reg! 'fleet-beacon (and (rb? 'stargate) (= (tb# 'fleet-beacon) 0))
            #:band 'b2b #:u 635.0 #:esc? (>= gas 150) #:wanted? #f) ; physics: Fleet Beacon 200G near-ready
      (reg! 'stargate (and (rb? 'cybernetics-core) (< (tb# 'stargate) 2))
            #:band 'b2b #:u 620.0 #:esc? (>= gas 100) #:wanted? #f) ; physics: Stargate 150G near-ready
      (reg! 'carrier (and sg-rdy? (>= (u# 'tempest) 4) (< (u# 'carrier) 4))
            #:band 'b2b #:u 620.0 #:esc? (>= gas 200) #:wanted? #f) ; physics: Carrier 250G near-ready
      (reg! 'disruptor (and (rb? 'robotics-facility) (rb? 'robotics-bay)
                            (slot-open? 'robotics-facility)
                            (< (u# 'disruptor) 3) (not supply-preempt-now?))
            #:band 'b2b #:u 610.0 #:esc? (>= gas 125) #:wanted? #f)) ; physics: Disruptor 150G near-ready
    ;; Anti-turtle siege-breaker & mobile detector ladder (P/T/Z)
    (when (and l86-enemy-turtle-siege-active? (not supply-preempt-now?))
      (case race
        [(Protoss)
         (define robo-open? (and (rb? 'robotics-facility) (or (not (hash? open-facility-slots)) (> open-robo-slots 0))))
         (reg! 'observer (and robo-open? (or (>= l86-eff-burrow-mine-cnt 1) (>= l86-enemy-turtle-post 0.45) eff-req-det?)
                              (< (u# 'observer) (if (or enemy-cloaked-threat-active? (>= l86-eff-burrow-mine-cnt 2)) 2 1))
                              (not (and l86-protoss-peaceful-3rd-yield? (>= (u# 'observer) 1))))
               #:band 'b2b #:u (if (= (u# 'observer) 0) 640.0 585.0) #:esc? (>= gas 50))
         (reg! 'colossus (and robo-open? (not protoss-colossus-core2-due?) (not enemy-air-dominated-now?) (not l86-pvz-needs-immortals-first?)
                              (rb? 'robotics-bay) (< (u# 'colossus) (if (>= (eu# 'viking-fighter) 5) 1 3)))
               #:band 'b2b #:u 620.0 #:esc? (>= gas 150)) ; physics: Colossus 200G near-ready
         (reg! 'robotics-bay (and (not enemy-air-dominated-now?) (not l86-protoss-peaceful-3rd-yield?) (not l86-pvz-needs-immortals-first?)
                                  (not (and protoss-anti-turtle-mech-active? (tb? 'stargate) (>= (u# 'immortal) 2)))
                                  (rb? 'robotics-facility) (= (tb# 'robotics-bay) 0))
               #:band 'b2b #:u 615.0 #:esc? (>= gas 100)) ; physics: RoboBay 150G near-ready
         (reg! 'disruptor (and robo-open? (not enemy-air-dominated-now?) (rb? 'robotics-bay)
                               (>= (u# 'colossus) 1) (< (u# 'disruptor) 2))
               #:band 'b2b #:u 605.0 #:esc? (>= gas 125))] ; physics: Disruptor 150G near-ready
        [(Terran)
         (define raven-need? (and (= (u# 'raven) 0)
                                  (or (>= l86-eff-burrow-mine-cnt 2) (>= l86-eff-static-def-cnt 4) enemy-cloaked-threat-active?)))
         (reg! 'raven (and raven-need? (rb? 'starport-techlab)
                           (or (not (hash? open-facility-slots)) (> open-starport-slots 0)))
               #:band 'b2b #:u 625.0 #:esc? (>= gas 150)) ; physics: Raven 200G near-ready
         (reg! 'siege-tank (and (not enemy-air-dominated-now?) (rb? 'factory-techlab)
                                (slot-open? 'factory)
                                (< (u# 'siege-tank) (if (>= active-bases 3) 6 4)))
               #:band 'b2b #:u 615.0 #:esc? (>= gas 100)) ; physics: Siege Tank 125G near-ready
         (reg! 'starport-techlab (and raven-need? (rb? 'starport) (= (tb# 'starport-techlab) 0)
                                      (or (>= (u# 'medivac) 1) (>= (u# 'siege-tank) 1) (>= active-bases 3))
                                      (not (facility-addon-slot-occupied? 'starport-techlab ready-bldg-counts total-bldg-counts #:min-ready-floor 1)))
               #:band 'b2b #:u 612.0 #:esc? (>= gas 25))
         (reg! 'factory-techlab (and (not enemy-air-dominated-now?) (rb? 'factory) (= (tb# 'factory-techlab) 0)
                                     (not (facility-addon-slot-occupied? 'factory-techlab ready-bldg-counts total-bldg-counts #:min-ready-floor 1)))
               #:band 'b2b #:u 610.0 #:esc? (>= gas 25))
         (reg! 'liberator (and (rb? 'starport) (or (not (hash? open-facility-slots)) (> open-starport-slots 0))
                               (or (>= (u# 'medivac) 2) (>= active-bases 3)) (< (u# 'liberator) 3))
               #:band 'b2b #:u 605.0 #:esc? (>= gas 125))] ; physics: Liberator 150G near-ready
        [(Zerg)
         (define no-gspire-ground? (and (not enemy-air-dominated-now?) (= (tb# 'greater-spire) 0)))
         (reg! 'overseer l86-zerg-turtle-overseer-due? #:band 'b2b #:u (if (= (u# 'overseer) 0) 635.0 580.0) #:esc? (>= gas 50))
         (reg! 'ravager (and no-gspire-ground? (rb? 'roach-warren) (u? 'roach) (< (u# 'ravager) 5))
               #:band 'b2b #:u 605.0 #:esc? (>= gas 75))
         (reg! 'lurker (and no-gspire-ground? (rb? 'lurker-den) (u? 'hydralisk) (< (u# 'lurker) 4))
               #:band 'b2b #:u 598.0 #:esc? (>= gas 100)) ; physics: Lurker 100G cost
         (reg! 'lurker-den (and no-gspire-ground? (>= active-bases 3) (rb? 'hydralisk-den) (= (tb# 'lurker-den) 0))
               #:band 'b2b #:u 595.0 #:esc? (>= gas 150))])) ; physics: Lurker Den 150G cost
    (reg! 'stalker protoss-anti-roach-hydra-stalker-due? #:band 'b2b #:u 605.0 #:esc? #t)
    (reg! 'colossus protoss-colossus-core2-due? #:band 'b2b #:u 880.0 #:esc? #t #:extra? #f)
    (reg! 'baneling zerg-anti-bio-baneling-due? #:band 'b2c2a #:u 568.0 #:esc? (>= gas 25))
    (reg! 'baneling-nest zerg-anti-bio-baneling-nest-due? #:band 'b2c2a #:u 506.0 #:esc? (>= gas 25))
    (reg! 'zergling zerg-anti-bio-needs-morph-lings?)
    (reg! 'interference-matrix terran-interference-matrix-due? #:band 'b2c2b #:u 585.0)
    (when zerg-zvz-heavy-roach-unit-due?
      (reg! 'roach #t)
      (reg! 'ravager #t #:extra? (>= (u# 'roach) 4))))

  ;; Regime 5: steady-macro (openings, tech/upgrade milestones, production & expansion cadence)
  (define (register-steady-macro-regime!)
    (reg! 'immortal protoss-idle-robo-immortal-cadence-due? #:band 'b1
          #:u (and (not (early-proxy-marauder-boost-info 'immortal)) (not (early-ling-rush-boost-info 'immortal))
                   (not protoss-pvz-mass-roach-immortal-due?)
                   (if (= (u# 'immortal) 0) 625.0 612.0)) #:esc? #t)
    (reg! 'starport terran-tvp-starport-priority-due? #:band 'b2b #:u 595.0 #:esc? #t)
    (reg! 'medivac terran-tvp-medivac1-priority-due? #:band 'b2b #:u 590.0 #:esc? #t)
    ;; Band b2c1 (below PvP upgrade demote, above emergency-rush-root-boost?)
    (reg! 'factory terran-overdue-first-factory-unlock? #:band 'b2c1 #:u 925.0 #:esc? (and (>= minerals 100) (>= gas 100))) ; physics: Factory 150M/100G near-ready
    (reg! 'blink protoss-pvp-blink-priority-due? #:band 'b2c1
          #:u (cond [(and protoss-pvp-anti-phoenix-active? (>= (u# 'stalker) 4)) 845.0]
                    [(and (>= enemy-threat-supply 30.0) (> enemy-threat-supply (* 0.65 (max 1.0 army-supply)))) 530.0]
                    [(and protoss-pvp-immortal-cadence-due? (< (u# 'immortal) 3)
                          (= (u# 'colossus) 0) (>= minerals 275) (>= gas 100)) 608.0] ; physics: Immortal 275M/100G
                    [else 630.0])
          #:esc? (and (>= minerals 100) (>= gas 100))) ; physics: Blink 150M/150G near-ready
    (reg! 'protoss-ground-weapons-1 protoss-pvp-weapons1-priority-due? #:band 'b2c1
          #:u (if (and protoss-pvp-immortal-cadence-due? (< (u# 'immortal) 3)
                       (= (u# 'colossus) 0) (>= minerals 275) (>= gas 100)) 604.0 618.0) ; physics: Immortal 275M/100G
          #:esc? (and (>= minerals 75) (>= gas 75)))
    (reg! 'templar-archive protoss-mandatory-templar-archive-due? #:band 'b2c1 #:u 615.0 #:esc? (and (>= minerals 125) (>= gas 150))) ; physics: Templar Archive 150M/200G near-ready
    (reg! 'twilight-council protoss-pvp-twilight-for-blink-due? #:esc? (and (>= minerals 100) (>= gas 75))) ; physics: Twilight Council 150M/100G near-ready
    (reg! 'disruptor protoss-midgame-disruptor-due? #:band 'b2c1 #:u 595.0 #:esc? (and (>= minerals 125) (>= gas 125))) ; physics: Disruptor 150M/150G near-ready
    (reg! 'forge protoss-pvp-forge-for-w1-due? #:band 'b2c1 #:u 576.0 #:esc? (>= minerals 100)) ; physics: Forge 150M near-ready
    (reg! 'robotics-bay protoss-midgame-robo-bay-due? #:esc? #t)
    (reg! 'robotics-facility protoss-pvz-fast-robo-due? #:band 'b2c1 #:u 588.0 #:esc? (>= gas 75))
    (reg! 'immortal protoss-pvz-robo-immortal-priority-due? #:band 'b2c1 #:u 588.0 #:esc? #t #:extra? #f #:wanted? #f)
    (reg! 'stalker (and protoss-pvz-ranged-stalker-core-due? (>= enemy-roach-ravager-cnt 1)) #:band 'b2c1 #:u 586.0 #:extra? #f #:wanted? #f)
    (reg! 'immortal protoss-pvp-immortal-cadence-due? #:band 'b2c1
          #:u (and (not (and protoss-peaceful-3rd-nexus-priority-now? (>= frame (SC2-SECONDS->FRAMES 330.0)) (>= (u# 'immortal) 2)))
                   (if (< (u# 'immortal) 3) 610.0 585.0))
          #:esc? #t #:extra? #f #:wanted? #f)
    ;; Band b2c2a (above protoss-root-cyber-due? defer)
    (reg! 'supply-depot terran-depot2-before-rax2? #:band 'b2c2a #:u (if terran-tvz-wall-depot2-due? 650.0 605.0) #:esc? #t)
    (reg! 'siege-tank terran-111-tvt-tank-due? #:band 'b2c2a #:u (if terran-tvt-tank1-hard-lock? 750.0 645.0) #:esc? #t #:extra? #f #:wanted? #f)
    (reg! 'siege-tank terran-tvt-tank1-hard-lock?)
    (reg! protoss-first-ranged-sym protoss-first-ranged-unit-urgent? #:band 'b2c2a #:u 626.0 #:esc? #t #:wanted? (not (eq? protoss-first-ranged-sym 'adept)))
    (reg! 'warp-gate-research protoss-fast-warpgate-due? #:band 'b2c2a
          #:u (if (and (>= minerals 50) (>= gas 50)) 855.0 620.0) #:esc? #t) ; physics: cash-ready WarpGate (50M/50G) never starved
    (reg! 'metabolic-boost (and (eq? race 'Zerg) (rb? 'spawning-pool) (slot-open? 'spawning-pool)
                                (not zerg-metabolic-boost-started-or-ready?) (>= gas 100) ; physics: LingSpeed 100G cash-ready
                                (not under-early-rush-crisis?) (not supply-preempt-now?))
          #:band 'b2c2a #:u 615.0)
    (reg! 'orbital-command terran-orbital-1-urgent? #:band 'b2c2a #:u 605.0 #:esc? #t #:extra? #f #:wanted? #f)
    (reg! 'refinery terran-factory-2nd-refinery-due? #:band 'b2c2a #:u 588.0 #:esc? #t) ; governor-param: 2nd Refinery above EBay/RaxReactor once Factory starts
    (reg! 'factory terran-111-factory-priority-due? #:band 'b2c2a #:u 585.0 #:esc? #t #:extra? #f)
    (reg! 'orbital-command terran-orbital-2-urgent? #:band 'b2c2a #:u 580.0 #:esc? #t #:extra? #f #:wanted? #f)
    (reg! 'engineering-bay terran-proactive-ebay-due? #:band 'b2c2a #:u step-terran-proactive-ebay-u)
    (reg! 'lair (and zerg-townhall-morph-slot-open? (or zerg-macro-lair-due? zerg-zvt-early-lair-due? zerg-bo-lair-due?))
          #:band 'b2c2a #:u (if (and (>= minerals 150) (>= gas 100)) 612.0 ; physics: cash-ready Lair (150M/100G) morph
                                (if (or zerg-macro-lair-due? zerg-bo-lair-due?) 585.0 525.0))
          #:esc? (and zerg-townhall-morph-slot-open? (>= gas 75))) ; physics: Lair 100G escrow window
    (reg! 'ravager zerg-anti-tank-ravager-morph-due? #:band 'b2c2a #:u 576.0 #:esc? #t) ; governor-param: Ravager morph vs >=2 Siege Tanks above Baneling/Roach
    (reg! 'colossus protoss-midgame-colossus-due? #:band 'b2c2a #:u (if protoss-pvt-anti-bio-colossus-due? 600.0 566.0)
          #:esc? (and (not protoss-colossus-release-for-defense?)
                      (or (and protoss-pvt-anti-bio-colossus-due? (>= minerals 150) (>= gas 125)) (and (>= minerals 200) (>= gas 150))))) ; physics: Colossus 300M/200G near-ready
    (reg! 'warp-prism protoss-midgame-warp-prism-due? #:band 'b2c2a #:u 565.0 #:esc? (>= minerals 175)) ; physics: Warp Prism 250M near-ready
    (reg! 'zealot protoss-pvt-midgame-chargelot-due? #:band 'b2c2a #:u (and (not protoss-peaceful-3rd-nexus-priority-now?) 555.0))
    (reg! 'extended-thermal-lance protoss-pvt-anti-bio-lance-due? #:band 'b2c2a #:u 592.0 #:esc? (and (>= minerals 100) (>= gas 100))) ; physics: Thermal Lance 150M/150G near-ready
    (reg! 'robotics-facility protoss-pvt-2nd-robo-due? #:band 'b2c2a #:u 585.0 #:esc? (and (>= minerals 150) (>= gas 100))) ; physics: Robo 150M/100G cost
    (reg! 'cybernetics-core protoss-root-cyber-due? #:band 'b2c2a #:u (if protoss-post-worker-rush-release-cyber? 590.0 565.0) #:esc? #t)
    (reg! 'archon protoss-midgame-archon-due? #:band 'b2c2a #:u 564.0)
    (reg! 'stalker protoss-pvz-ranged-stalker-core-due? #:band 'b2c2a #:u 560.0 #:esc? (not protoss-stalker-nonblocking-now?))
    (reg! 'immortal protoss-robo-immortal-due? #:esc? (and (>= minerals 175) (>= gas 75) (>= workers 24))) ; physics: Immortal 275M/100G near-ready on 2-base econ
    (reg! 'roach-warren zerg-rebuild-t15-tech-due? #:band 'b2c2a #:u (if (>= minerals 150) 760.0 560.0) #:esc? (or (>= minerals 100) (not under-attack?))) ; physics: Roach Warren 150M cost
    (reg! 'roach-warren zerg-roach-warren-1-priority-due? #:band 'b2c2a
          #:u (cond [(and zerg-enemy-fast-harass-pressure? (or (>= army-supply 4) (>= minerals 150))) 740.0] ; physics: Roach Warren 150M cost
                    [(or zerg-enemy-early-ranged-harass? (and (>= frame (SC2-SECONDS->FRAMES 180.0)) (>= workers 26))) 555.0] ; pro-data: 3:00/26w Roach Warren floor
                    [else 525.0]) #:esc? #t)
    ;; Band b2c2b (below protoss-root-cyber-due? defer & midgame Gateway/Barracks scaling)
    (reg! 'factory-techlab terran-factory-techlab-due? #:band 'b2c2b
          #:u (cond [terran-tvt-factl-priority-due? 890.0]
                    [(and terran-first-factl-priority-due? (not terran-orbital-1-urgent?) (not terran-orbital-2-urgent?))
                     (if (>= (tb# 'barracks-techlab) 1) 795.0 615.0)]
                    [(or (eq? enemy-race 'Terran) (>= (bldg-count-equivalent total-bldg-counts 'starport) 1) (< gas 100) (>= gas 125)) 565.0] ; physics: Starport(100G)/Tank(125G) window
                    [else 496.0])
          #:esc? (or (>= gas 25) terran-tvt-factl-priority-due?))
    (reg! 'factory terran-2nd-factory-due? #:band 'b2c2b
          #:u (if (and (eq? enemy-race 'Terran)
                       (or (not (hash? open-facility-slots)) (<= (hash-ref open-facility-slots 'factory 0) 0)
                           (< gas 125) (and (>= minerals 300) (>= gas 225)))) 660.0 585.0) ; physics: Factory(150M/100G) + Tank(150M/125G)
          #:esc? (and (>= gas 100) (or (>= minerals 150) (and (eq? enemy-race 'Terran) (>= (unit-count-equivalent unit-counts 'siege-tank) 1) (>= minerals 100))))) ; physics: Factory 150M/100G cost
    (reg! 'gateway protoss-first-gateway-due? #:band 'b2c2b #:u 585.0 #:esc? (>= minerals 125)) ; physics: Gateway 150M near-ready
    (reg! 'spawning-pool zerg-post-hatch-pool-due? #:band 'b2c2b #:u 545.0 #:esc? #t)
    (reg! 'factory terran-first-factory-gas-ready? #:band 'b2c2b #:u 545.0 #:esc? #t #:extra? #f #:wanted? #f)
    (reg! 'siege-tank terran-siege-tank-core-due? #:band 'b2c2b
          #:u (let ([cur-tanks (u# 'siege-tank)]
                    [core-tanks (if (or (eq? enemy-race 'Terran) (>= enemy-siege-tank-cnt 1)) 6 4)])
                (cond [terran-111-tvt-tank-due? 645.0] [terran-tvt-1base-tank-core-due? 562.0]
                      [(< cur-tanks core-tanks) 560.0] [(< cur-tanks 6) 544.0] [else 488.0]))
          #:esc? (or (and (>= gas 125) (or (>= minerals 150) under-attack? (> enemy-threat-supply 0))) terran-111-tvt-tank-due?)) ; physics: Siege Tank 150M/125G cost
    (reg! 'gateway protoss-midgame-gateway-scale-due?)
    (reg! 'barracks terran-midgame-rax-scale-due?)
    (reg! 'extended-thermal-lance (and (eq? race 'Protoss) (>= (u# 'colossus) 1) (rb? 'robotics-bay)) #:band 'b2c2b #:u 528.0 #:extra? #f #:wanted? #f)
    (when zerg-anti-tank-comp-due?
      (reg! 'roach-warren #t #:extra? (and (rb? 'spawning-pool) (= (tb# 'roach-warren) 0)))
      (reg! 'brood-lord #t #:extra? (and (rb? 'greater-spire) (u? 'corruptor)) #:band 'b2c2b #:u (and (rb? 'greater-spire) (u? 'corruptor) 600.0))
      (reg! 'viper #t #:extra? (rb? 'hive) #:band 'b2c2b #:u (and (rb? 'hive) 575.0))
      (reg! 'ravager #t #:extra? (and (rb? 'roach-warren) (u? 'roach)) #:band 'b2c2b #:u (and (u? 'roach) 565.0))
      (reg! 'baneling #t #:extra? (and (rb? 'baneling-nest) (>= (u# 'zergling) 2)) #:band 'b2c2b #:u (and (>= (u# 'zergling) 2) 555.0))
      (reg! 'hydralisk #t #:extra? (rb? 'hydralisk-den) #:band 'b2c2b #:u (and (>= gas 50) 525.0))
      (reg! 'roach #t #:extra? (rb? 'roach-warren) #:band 'b2c2b #:u (and (< (u# 'roach) 8) 520.0)))
    (when zerg-excess-gas-spend-due?
      (reg! 'ravager (u? 'roach) #:band 'b2c2b #:u 545.0 #:extra? #f #:wanted? #f)
      (reg! 'baneling (and (rb? 'baneling-nest) (>= (u# 'zergling) 2)) #:band 'b2c2b #:u 540.0 #:extra? #f #:wanted? #f)
      (reg! 'mutalisk (spire-ready?) #:band 'b2c2b #:u 538.0 #:extra? #f #:wanted? #f)
      (reg! 'corruptor (and (not zerg-corruptor-capped?) (spire-ready?) (or eff-req-aa? enemy-cap-air? keep-spire-aa? (>= gas 800))) #:band 'b2c2b #:u 536.0 #:extra? #f #:wanted? #f)) ; governor-param: gas dump at extreme surplus
    (reg! 'stalker (and protoss-gas-rich-suppress-zealot? (or (not (hash? open-facility-slots)) (> open-gw-slots-live 0))) #:band 'b2c2b #:u 522.0 #:extra? #f #:wanted? #f)
    (reg! 'starport terran-first-starport-due? #:band 'b2c2b
          #:u (if (or (not (eq? enemy-race 'Terran)) (>= (tb# 'factory-techlab) 1)) 552.0 520.0) #:esc? terran-starport-escrow-ok?)
    (reg! 'marine terran-early-marine-pump-due? #:band 'b2c2b #:u 515.0)
    (when zerg-midgame-army-floor-due?
      (reg! 'hydralisk (rb? 'hydralisk-den) #:extra? (>= gas 50) #:band 'b2c2b #:u (and (>= gas 50) 518.0))
      (reg! 'baneling (and (rb? 'baneling-nest) (>= (u# 'zergling) 2)) #:extra? (>= gas 25) #:band 'b2c2b #:u (and (>= gas 25) 516.0))
      (reg! 'roach (rb? 'roach-warren) #:extra? (>= gas 25) #:band 'b2c2b #:u (and (>= gas 25) 515.0)))
    (reg! 'extractor zerg-midgame-extractor-due? #:band 'b2c2b #:u 505.0 #:esc? #t)
    (reg! 'robotics-facility protoss-2base-robo-due? #:band 'b2c2b #:u (if (eq? enemy-race 'Zerg) 548.0 505.0) #:esc? #t)
    (reg! 'factory terran-first-factory-due? #:band 'b2c2b #:u 505.0 #:esc? #t)
    (reg! 'high-templar (or protoss-midgame-ht-due? protoss-gas-sink-ht-due?) #:band 'b2c2b
          #:u (cond [protoss-gas-sink-ht-due? 535.0]
                    [(and (= (u# 'colossus) 0) (= (u# 'disruptor) 0) (< (+ (u# 'high-templar) (u# 'archon)) 2)) 560.0]
                    [else 498.0]))
    (reg! 'hydralisk-den zerg-zvz-midgame-hydraden-due? #:band 'b2c2b #:u 560.0 #:esc? #t)
    (reg! 'stimpack terran-fast-stimpack-due? #:band 'b2c2b #:u 605.0 #:esc? (>= gas 75))
    (reg! 'barracks-techlab terran-fast-rax-tl1-due? #:band 'b2c2b #:u 486.0)
    (reg! 'stalker protoss-early-core-stalker-due? #:band 'b2c2b #:u 525.0 #:esc? (>= minerals 90))
    (reg! 'stalker protoss-midgame-stalker-pump-due? #:band 'b2c2b
          #:u (cond [(or (>= workers 44) under-attack? (> enemy-threat-supply 0)) 496.0] ; pro-data: 2-base saturated worker count
                    [(>= open-gw-slots-live 2) 488.0] [else 482.0]))
    (reg! 'queen zerg-early-pro-queen-due?
          #:band 'b2c2b #:u (and (not step-queen-defer-for-first-lings?)
                                 (not (and zerg-unwalled-speedling-punish-due? (>= step-cur-queens 2)))
                                 518.0)
          #:esc? (and (not step-queen-defer-for-first-lings?) (not queen-non-blocking-now?)
                      (or (>= minerals 150) zerg-early-peaceful-queen-window? ; physics: Queen 150M cost
                          (and (< step-cur-queens (max 1 active-bases)) (< open-larva-cnt 3) (>= minerals 75)))))
    ;; Terran OC priority, Protoss anti-Reaper GW#2, steady macro / crisis-defer / Zerg bank dump extras
    (let* ([oc-extra? (and (eq? race 'Terran) (rb? 'barracks)
                           (> (+ (hash-ref ready-bldg-counts 'command-center 0) (hash-ref ready-bldg-counts 'command-center-flying 0)) 0)
                           (< (tb# 'orbital-command) (min 3 (max 1 active-bases))))]
           [oc-prio? (and oc-extra? (>= workers 16) (not terran-early-reaper2-defer-oc-cc?) ; physics: 1-base mineral saturation
                          (not under-early-rush-crisis?) (not terran-early-rush-hold?) (not under-attack?)
                          (<= enemy-threat-supply army-supply) (not natural-exp-window?))])
      (reg! 'orbital-command oc-extra? #:band 'b2c2b #:u (and oc-prio? 512.0) #:esc? oc-prio? #:wanted? #f))
    (reg! 'gateway (and protoss-anti-reaper-macro-active? (< (total-gw#) 2)) #:band 'b2c2b #:u 504.0 #:wanted? #f)
    (reg! 'factory (and (eq? race 'Terran) (= (tb# 'factory) 0) (rb? 'barracks) (>= gas 75) (>= total-townhalls-incl-pending 2)) #:wanted? #f)
    (reg! race-expand-sym overdue-1base-expand? #:wanted? #f)
    (when (and (eq? race 'Zerg) (not under-early-rush-crisis?)
               (or (and (>= minerals 600) (>= gas 50)) zerg-high-bank-or-larva-overflow? zerg-excess-gas-spend-due?)) ; governor-param: high-bank larva dump
      (reg! 'hydralisk (and (rb? 'hydralisk-den) (>= gas 50)) #:wanted? #f)
      (when (and (spire-ready?) (>= gas 100)) ; physics: Muta/Corruptor 100G cost
        (reg! 'corruptor (and (not zerg-corruptor-capped?) (or eff-req-aa? enemy-cap-air? keep-spire-aa?)) #:wanted? #f)
        (reg! 'mutalisk #t #:wanted? #f))
      (when (and (rb? 'roach-warren) (>= gas 25))
        (reg! 'ravager (and (u? 'roach) (>= gas 75)) #:wanted? #f)
        (reg! 'roach #t #:wanted? #f))
      (reg! 'baneling (and (rb? 'baneling-nest) (>= (u# 'zergling) 2) (>= gas 25)) #:wanted? #f)
      (reg! 'zergling (and (rb? 'spawning-pool)
                           (or (>= minerals 800) ; governor-param: extreme mineral surplus zergling flush
                               (and (>= minerals 400) (hash? open-facility-slots) (>= open-larva-cnt 8)) ; governor-param: larva overflow flush
                               (and zerg-no-aa-high-bank-combat-fallback? (= (rb# 'roach-warren) 0)))) #:wanted? #f))
    (when crisis-defer?
      (case race
        [(Zerg) (when (rb? 'spawning-pool)
                  (reg! 'queen #t #:wanted? #f)
                  (reg! 'spine-crawler (and severe-crisis-static-def? (< (tb# 'spine-crawler) 2)) #:wanted? #f))
                (when (rb? 'roach-warren)
                  (reg! 'roach #t #:wanted? #f)
                  (reg! 'ravager (u? 'roach) #:wanted? #f))]
        [(Protoss) (when (rb? 'cybernetics-core)
                     (reg! 'stalker #t #:wanted? #f)
                     (reg! 'shield-battery (and severe-crisis-static-def? (< (tb# 'shield-battery) 2)) #:wanted? #f))
                   (reg! 'immortal (rb? 'robotics-facility) #:wanted? #f)
                   (reg! 'zealot (and (not pvt-fast-kiter-threat?) (> (ready-gw#) 0)) #:wanted? #f)]
        [else (reg! 'siege-tank (rb? 'factory-techlab) #:wanted? #f)
              (reg! 'marauder (rb? 'barracks-techlab) #:wanted? #f)
              (reg! 'bunker (and severe-crisis-static-def? (rb? 'barracks) (< (tb# 'bunker) 2)) #:wanted? #f)]))
    ;; Expansion & misc steady-macro forced symbols
    (reg! 'hatchery (or zerg-3rd-hatch-pro-due? zerg-4th-hatch-pro-due? zerg-5th-6th-hatch-anti-turtle-due? zerg-late-low-min-high-gas-3rd-hatch-due?))
    (reg! 'nexus (or pvp-nat-escrow-committed? protoss-l86-late-nexus-due? protoss-3rd-nexus-pro-due? protoss-3rd-nexus-oversat-urgent?))
    (reg! 'command-center (or terran-3rd-cc-due? terran-4th-cc-due?))
    (reg! race-expand-sym (or midgame-1base-natural-due? terran-1base-nat-cc-lock? terran-1base-past-315-nat-cc-due?) #:wanted? #f)
    (reg! race-expand-sym step-post-t3-tech-expand-due?)
    (reg! 'terran-ship-weapons-1 ship-weap-due? #:wanted? #f))

  (register-worker-rush-regime!)
  (register-cloak-air-crisis-regime!)
  (register-early-cheese-hold-regime!)
  (register-siege-t3-counter-regime!)
  (register-steady-macro-regime!)

  (define (step-zerg-2base-t15-blocked? s [extra-rw 0] [extra-bn 0])
    (and zerg-2base-second-t15-tech-blocked?
         (or (and (not zerg-2base-rw-allowed-with-bn?) (eq? s 'roach-warren) (> (+ (tb# 'baneling-nest) extra-bn) 0))
             (and (not zerg-anti-bio-baneling-nest-due?) (eq? s 'baneling-nest) (> (+ (tb# 'roach-warren) extra-rw) 0)))))
  (define step-spore-crawler-cap
    (min (max 1 active-bases)
         (max 1 desired-spores
              (if zerg-zvt-banshee-aa-rush? (min 3 (max 1 active-bases)) 0)
              (if (or zerg-zvp-proactive-spore-due? zerg-reactive-cloak-spore-due?
                      (and enemy-cloaked-threat-active? (= (u# 'overseer) 0)))
                  (min 2 (max 1 active-bases)) 0))))
  (define step-forge-cap (if (or (< active-bases 3) enemy-air-dominant? (< army-supply 30)) 1 2))
  (define (step-terran-reaper-defer-tech? s #:include-ground-rush? [inc-gr? #t])
    (and (not (and terran-anti-reaper-factl1-ready? (eq? s 'factory-techlab)))
         (or (and terran-anti-mass-reaper-active?
                  (or (memq s '(engineering-bay armory))
                      (and terran-mass-reaper-hold-bare-fac? (eq? s 'factory-techlab))))
             (and (or (and inc-gr? terran-early-ground-rush-survival-due? (>= enemy-reaper-cnt 3))
                      terran-early-tvt-mass-reaper-defer-tech?)
                  (or (memq s '(engineering-bay factory-techlab barracks-techlab armory))
                      (and terran-early-tvt-mass-reaper-defer-tech?
                           (or (and (eq? s 'factory) (>= (tb# 'factory) 1))
                               (and (eq? s 'barracks-reactor)
                                    (not (and terran-rush-survival-rax-reactor-due? (>= minerals 150))))))))))) ; physics: Reactor(50M) + reserve
  (define (step-shared-defer-blocked? s)
    (or (zerg-zvz-heavy-roach-deferred-sym? s)
        (terran-early-reaper2-deferred-sym? s)
        (pvp-nat-deferred-bldg-sym? s)
        (and protoss-robo-bay-unsafe-defer? (eq? s 'robotics-bay))
        (and zerg-banshee-suppress-ground-t15-tech? (memq s '(roach-warren baneling-nest)))
        (zerg-banshee-defer-ground-gas-sym? s)
        (terran-confirmed-cloak-defer-prod-sym? s)
        (and protoss-5th-plus-nexus-capped? (eq? s 'nexus))
        (protoss-banshee-hard-block-sym? s)))

  (define extra-syms
    (remove-duplicates
     (filter (lambda (s)
               (let ([ns (and (symbol? s) (normalize-brain-sym s))])
                 (and ns (sg-unit-allowed? s)
                      (not (hash-has-key? existing-id-norms-ht ns))
                      (lookup-sc2-tech-node s)
                      (or (and (emergency-cloak-det-boost-info ns) #t)
                          (and protoss-anti-reaper-macro-active? (eq? ns 'gateway) (< (total-gw#) 2))
                          (and (not (crisis-deferred-sym? ns crisis-defer?
                                                          #:defer-stargate? defer-stargate?
                                                          #:keep-ship-weapons? ship-weap-due?
                                                          #:keep-spire-aa? keep-spire-aa?
                                                          #:keep-lair-aa? (or keep-lair-aa? zerg-zvt-early-lair-due?)))
                               (not (and protoss-forge-gated-off? (eq? ns 'forge)))))
                      (not (step-zerg-2base-t15-blocked? ns))
                      (not (and zerg-step-t3-on? (zerg-t3-obsolete-unbuilt? s total-bldg-counts)))
                      (not (and (eq? ns 'spore-crawler) (>= (tb# 'spore-crawler) (max 1 active-bases))))
                      (not (and (eq? ns 'corruptor) zerg-corruptor-capped?))
                      (not (and terran-maxed-suppress-extra-prod? (memq ns '(factory starport)) (>= (tb# ns) 1)))
                      (not (and (eq? ns 'barracks)
                                (or terran-rax-hard-cap-reached? (and terran-tvt-rax-cap-for-tanks? (>= (tb# 'barracks) 2)))))
                      (not (and (memq ns SC2-SINGLETON-TECH-BUILDINGS) (not (eq? ns 'cybernetics-core)) (singleton-tech-exists? ns)))
                      (not (zero-worker-suppressed-bldg? ns (if (memq ns '(supply-depot pylon overlord)) 'supply 'other) #f))
                      (or (not (step-already-satisfied? s))
                          (and protoss-pvt-2nd-robo-due? (eq? ns 'robotics-facility))))))
             (append (reverse regime-extra-rev)
                     emergency-rush-syms
                     repaired-prereqs
                     plan-translated-syms
                     (if bo-goal-sym (list bo-goal-sym) '())
                     (if (and sg-upg-escalation? (not crisis-defer?) (symbol? sg-desired-upg-bay-sym)
                              (< (tb# sg-desired-upg-bay-sym) sg-desired-upg-bays)
                              (or (= (tb# sg-desired-upg-bay-sym) 0) (not (hash? open-facility-slots))
                                  (>= army-supply 12) (>= active-bases 3) (>= minerals 300))) ; governor-param: surplus bank upgrade bay
                         (list sg-desired-upg-bay-sym) '())
                     (if (and sg-counter-inject-active? (not crisis-defer?))
                         (filter (lambda (u) (and (not (sc2-tech-already-satisfied? u total-bldg-counts researched-upgrades pending-upgrades 1))
                                                  (or sg-upg-escalation? (sc2-tech-prereqs-ready? u ready-bldg-counts unit-counts))))
                                 sg-rec-upgs) '())
                     (if (and sg-high-bank-inject? (>= workers 20) (not under-attack?)) sg-macro-inject-structs '()) ; pro-data: 1-base+ econ before bank inject
                     (if sg-counter-inject-active?
                         (let ([defer-blind-rec? (and (hash? open-facility-slots) (<= sg-enemy-sup 0.0) (<= enemy-threat-supply 0)
                                                      (< army-supply 18) (< active-bases 3) (not enemy-cap-air?) (not eff-req-det?))])
                           (if defer-blind-rec?
                               (filter (lambda (u) (not (speculative-late-tech-unit-deferred? u ready-bldg-counts total-bldg-counts))) (hash-keys sg-rec-units))
                               (hash-keys sg-rec-units)))
                         '())
                     (if opp-cap-air-override? (slice15-cap-air-extra-syms race ready-bldg-counts unit-counts total-bldg-counts) '())
                     (case loss-recovery-mode
                       [(worker-loss-recovery)
                        (append (list slice15-worker-sym)
                                (cond [(and (eq? race 'Zerg) (rb? 'spawning-pool) (< (u# 'queen) desired-queens)) '(queen)]
                                      [(and (eq? race 'Terran) (rb? 'barracks) (< (tb# 'orbital-command) active-bases)) '(orbital-command)]
                                      [else '()])
                                (if lr-boost-static-def?
                                    (filter (lambda (sd) (and (or (not (memq sd '(spore-crawler missile-turret photon-cannon))) eff-req-aa? eff-req-det?)
                                                              (sc2-tech-prereqs-ready? sd ready-bldg-counts unit-counts))) slice15-mineral-def-syms) '()))]
                       [(base-loss-recovery)
                        (if slice15-defense-stabilized? (list race-expand-sym)
                            (if lr-boost-static-def?
                                (filter (lambda (sd) (and (or (not (memq sd '(spore-crawler missile-turret))) eff-req-aa? eff-req-det?)
                                                          (sc2-tech-prereqs-ready? sd ready-bldg-counts unit-counts))) slice15-choke-def-syms) '()))]
                       [(army-wipe-counter-pivot-recovery)
                        (append (filter (lambda (sd) (and (or (not (memq sd '(spore-crawler missile-turret))) eff-req-aa? eff-req-det?)
                                                          (sc2-tech-prereqs-ready? sd ready-bldg-counts unit-counts))) slice15-choke-def-syms)
                                (filter (lambda (u) (sc2-tech-prereqs-ready? u ready-bldg-counts unit-counts)) (hash-keys wipe-counter-boost-table)))]
                       [else '()])
                     (if (and (not early-ling-rush-defense-active?)
                              (not (and early-worker-rush-active? (early-worker-rush-suppressed-sym? race gas-bldg-sym unit-counts army-supply total-bldg-counts)))
                              (or (= total-gas-bldgs 0)
                                  (and (eq? race 'Protoss) (memq enemy-race '(Protoss Random)) (= total-gas-bldgs 1) (>= workers 17) (< gas 250)) ; pro-data: PvP 2nd Assimilator timing
                                  (and (exact-integer? arbiter-gas-overrides) (>= arbiter-gas-overrides 3) (< gas 150) ; governor-param: arbiter gas override threshold
                                       (< total-gas-bldgs (* 2 (max 1 active-bases))) (not (and bo-raw-goal (<= (pro-bo-goal-min-supply bo-raw-goal) 19))))
                                  (and vespene-ramp-5-6? (< total-gas-bldgs 6))
                                  (and (< total-gas-bldgs (* 2 (max 1 active-bases)))
                                       (or (escrow-flow-report-need-more-gas-geysers? flow-report) (< gas 200)) ; governor-param: synthesize missing geyser when gas-short
                                       (>= workers (pro-min-workers-for-next-gas-bldg race enemy-race total-gas-bldgs))))
                              (< total-gas-bldgs eff-gas-bldg-cap) (>= workers 14) (not early-zero-army-attack?)
                              (or (not (hash? open-facility-slots)) (eq? race 'Zerg)
                                  (and (eq? race 'Terran) (tb? 'barracks))
                                  (and (eq? race 'Protoss) (> (total-gw#) 0))))
                         (list gas-bldg-sym) '())))
     eq?))

  (define (build-scored-candidate id category action min-cost gas-cost supply-cost blocking-allowed? m-ht)
    (define blk-bool (not (not blocking-allowed?)))
    (define c0 (priority-candidate id category action min-cost gas-cost supply-cost 0.0 'medium blk-bool))
    (define score (compute-candidate-marginal-utility c0 m-ht))
    (define tier
      (cond [(>= score 1000.0) 'critical-supply] [(>= score 230.0) 'high-priority]
            [(>= score 110.0) 'standard-macro] [else 'background-economy]))
    (priority-candidate id category action min-cost gas-cost supply-cost score tier blk-bool))

  (define extra-cands
    (for/list ([sym (in-list extra-syms)])
      (define node (lookup-sc2-tech-node sym))
      (define csym (sc2-tech-node-id node))
      (define cat (sc2-tech-node-category node))
      (define act (tech-node->action csym (sc2-tech-node-kind node) base-x base-y nat-x nat-y third-x third-y active-bases))
      (define raw-cand
        (build-scored-candidate csym cat act (sc2-tech-node-min-cost node) (sc2-tech-node-gas-cost node)
                                (sc2-tech-node-supply-cost node) (cand-can-escrow? csym) metrics))
      (if (is-repaired-prereq? csym)
          (struct-copy priority-candidate raw-cand [utility-score (+ 300.0 (priority-candidate-utility-score raw-cand))])
          raw-cand)))

  (define (cand-wanted-now? c)
    (define id (priority-candidate-id c))
    (define c-norm (normalize-brain-sym id))
    (define cat (priority-candidate-category c))
    (define act (priority-candidate-action c))
    (define blk0 (priority-candidate-blocking-allowed? c))
    (define research-allowed?
      (or (not (and (pair? act) (eq? (car act) 'research)))
          (and terran-tvt-marauder-concussive-due? (eq? c-norm 'concussive-shells))
          (and (not (protoss-pvp-upgrade-blocked-now? c-norm))
               (upgrade-allowed-by-unit-and-order-gates?
                race c-norm frame workers ready-bldg-counts total-bldg-counts
                unit-counts researched-upgrades pending-upgrades)
               (protoss-air-upgrade-gate-ok? c-norm total-bldg-counts unit-counts))))
    (define nat-exp-defers-cand?
      (and early-nat-exp-window?
           (not (emergency-cloak-det-boost-info c-norm))
           (not (eq? c-norm race-expand-sym))
           (not (memq c-norm '(overlord pylon supply-depot drone probe scv)))
           (case race
             [(Zerg) (or (and (eq? c-norm 'spawning-pool)
                              (or (not (pro-bo-goal? effective-bo-goal))
                                  (not (eq? (pro-bo-goal-target-sym effective-bo-goal) 'spawning-pool))
                                  (>= (pro-bo-goal-min-supply effective-bo-goal) 16)))
                         (memq c-norm '(roach-warren extractor queen zergling)))]
             [(Protoss) (or (and (eq? c-norm 'gateway) (>= (tb# 'gateway) 1))
                            (and (eq? c-norm 'photon-cannon) (>= (tb# 'photon-cannon) 1))
                            (memq c-norm '(robotics-facility twilight-council forge stargate shield-battery))
                            (and (eq? c-norm 'assimilator)
                                 (>= (tb# 'assimilator)
                                     (if (and (eq? enemy-race 'Protoss) (< minerals 200)) 2 1)))
                            (and (eq? cat 'tech-upgrade)
                                 (pair? act)
                                 (eq? (car act) 'research))
                            (and (eq? cat 'combat-unit)
                                 (memq c-norm '(zealot stalker adept sentry immortal))
                                 (>= army-supply 2)))]
             [(Terran) (or (and (eq? c-norm 'barracks) (>= (tb# 'barracks) 1))
                           (and (eq? c-norm 'factory)
                                (not terran-overdue-first-factory-unlock?))
                           (and (eq? c-norm 'marine) (>= (u# 'marine) 1)))]
             [else #f])))
    (define unpressured-nat-300m-unit-defer?
      (and (= active-bases 1)
           (<= total-townhalls-incl-pending 1)
           (>= minerals 300)
           (not under-attack?)
           (not under-early-rush-crisis?)
           (not early-ling-rush-defense-active?)
           (not early-proxy-marauder-rush-active?)
           (not terran-early-rush-hold?)
           (not terran-early-reaper2-defer-oc-cc?)
           (not (emergency-cloak-det-boost-info c-norm))
           (not (eq? c-norm race-expand-sym))
           (not (memq c-norm '(overlord pylon supply-depot drone probe scv)))
           (<= enemy-threat-supply (max 2.0 army-supply))
           (>= army-supply 4)
           (or natural-exp-window?
               pvp-nat-defer-gate3-cannon2?
               midgame-1base-natural-due?)
           (case race
             [(Protoss) (memq c-norm '(immortal stalker zealot adept sentry))]
             [(Terran) (and natural-exp-window?
                            (not terran-tvt-1base-tank-core-due?)
                            (memq c-norm '(marine marauder reaper)))]
             [(Zerg) (and natural-exp-window?
                          (memq c-norm '(zergling roach)))]
             [else #f])))
    (if (or (not research-allowed?) nat-exp-defers-cand? unpressured-nat-300m-unit-defer?)
        #f
        (let ()
          (define node (lookup-sc2-tech-node id))
    (define plan-node
      (or (hash-ref plan-next-actions-ht id #f)
          (hash-ref plan-next-actions-ht (normalize-brain-sym id) #f)))
    (define protoss-1base-2nd-gas-capped?
      (and (eq? race 'Protoss)
           (eq? id 'assimilator)
           (<= active-bases 1)
           (< total-townhalls-incl-pending 2)
           (or (not (memq enemy-race '(Protoss Random)))
               (and (< (tb# 'gateway) 2)
                    (< workers 17)))
           (not under-early-rush-crisis?)
           (>= (tb# 'assimilator) 1)))
    (define geyser-cap-ok?
      (or (not (memq id '(extractor refinery assimilator)))
          (let ([cur-gas-bldgs (tb# id)])
            (and (not early-ling-rush-defense-active?)
                 (not protoss-1base-2nd-gas-capped?)
                 (not (and (eq? race 'Protoss)
                           (eq? id 'assimilator)
                           (eq? enemy-race 'Zerg)
                           (< frame 3360)
                           (or early-ling-rush-defense-active?
                               pvz-early-ling-flood-active?
                               (>= enemy-zergling-cnt 2)
                               (>= mirror-rush-prob 0.50))))
                 (not (and (eq? race 'Protoss)
                           (eq? id 'assimilator)
                           (>= cur-gas-bldgs 2)
                           (>= gas 150)
                           (< minerals 150)))
                 (or (not (eq? id 'assimilator)) (> (total-gw#) 0))
                 (not (and terran-tvz-wall-depot2-due? (eq? id 'refinery)))
                 (or (not supply-lockout-active?)
                     (>= minerals (+ (sc2-min-cost race-supply-sym 100)
                                     (priority-candidate-min-cost c))))
                 (< cur-gas-bldgs eff-gas-bldg-cap)
                 (or (and zerg-cap-air-extractor-boost? (eq? id 'extractor) (>= workers 14))
                     (and terran-factory-2nd-refinery-due? (eq? id 'refinery))
                     (and vespene-ramp-5-6? (< cur-gas-bldgs 6))
                     (and (escrow-flow-report-need-more-gas-geysers? flow-report)
                          (>= workers (pro-min-workers-for-next-gas-bldg race enemy-race 0)))
                     (>= workers (pro-min-workers-for-next-gas-bldg race enemy-race cur-gas-bldgs)))
                 (not early-zero-army-attack?)
                 (or (not (hash? open-facility-slots))
                     (> cur-gas-bldgs 0)
                     (and bo-goal-sym (same-brain-sym? id bo-goal-sym))
                     (eq? id 'extractor)
                     (and (eq? id 'refinery) (tb? 'barracks))
                     (and (eq? id 'assimilator) (> (total-gw#) 0)))
                 (or (= cur-gas-bldgs 0)
                     (< gas (cond
                              [vespene-ramp-5-6? 350] ; governor-param: 5th-6th vespene ramp ceiling
                              [(>= active-bases 4) SC2-GAS-FLOAT-PULL-THRESHOLD]
                              [(and (>= cur-gas-bldgs 2) (>= workers 42)) 450]
                              [else 250])))))))
    (define addon-slot-free-ok?
      (or (not (hash? open-facility-slots))
          (not (facility-addon-slot-occupied? id ready-bldg-counts total-bldg-counts #:min-ready-floor 0))))
    (define redundant-scaling-fac-idle?
      (and (hash? open-facility-slots)
           (< minerals 250)
           (or (and (eq? id 'barracks)
                    (>= (tb# 'barracks) (cond [(>= active-bases 3) 8] [(>= active-bases 2) 5] [else 2]))
                    (>= (hash-ref open-facility-slots 'barracks 0) 2))
               (and (eq? id 'gateway)
                    (>= (tb# 'gateway) (cond [(>= active-bases 3) 8] [(>= active-bases 2) 6] [else 2]))
                    (>= (+ (hash-ref open-facility-slots 'gateway 0)
                           (hash-ref open-facility-slots 'warp-gate 0))
                        2)))))
    (define late-tech-army-ok?
      (or (not (hash? open-facility-slots))
          (not (or (eq? id 'armory) (memq id T3-TECH-STRUCT-SYMS)))
          (is-repaired-prereq? id)
          (and protoss-midgame-robo-bay-due? (eq? id 'robotics-bay))
          (and protoss-mandatory-templar-archive-due? (eq? id 'templar-archive))
          (and (eq? id 'armory)
               (eq? race 'Terran)
               (or (>= army-supply 18)
                   enemy-swarm-host-active?
                   (and (>= active-bases 3) (>= workers 44) (>= army-supply 22))
                   (and enemy-cap-air? (or enemy-cap-air-ground-aa? (tb? 'factory-techlab)))))
          (and (memq id T3-TECH-STRUCT-SYMS)
               (t3-tech-authorized?
                id
                #:race race #:enemy-race enemy-race
                #:active-bases active-bases #:workers workers
                #:army-supply army-supply #:gas gas
                #:total-gas-bldgs total-gas-bldgs
                #:believed-opp-army believed-opp-army-sup
                #:ready-bldg-counts ready-bldg-counts
                #:total-bldg-counts total-bldg-counts
                #:enemy-unit-counts enemy-u-counts
                #:steps-so-far steps-so-far
                #:post-bo-goals post-bo-goals
                #:mirror-signals raw-mirror-signals
                #:effective-phase-supply effective-phase-supply
                #:under-attack? under-attack?
                #:enemy-threat-supply enemy-threat-supply
                #:under-early-rush-crisis? under-early-rush-crisis?
                #:crisis-defer? crisis-defer?
                #:enemy-cap-air? enemy-cap-air?
                #:opp-cap-air-override? opp-cap-air-override?
                #:repaired-prereq? (is-repaired-prereq? id)))))
    (define zerg-drone-sacrifice-ok?
      (or (not (eq? race 'Zerg))
          (not node)
          (not (memq (sc2-tech-node-kind node) '(build expand)))
          (and zero-townhall-rebuild-due? (eq? c-norm race-expand-sym))
          (and (or under-early-rush-crisis? early-ling-rush-defense-active? under-attack? (> enemy-threat-supply 0))
               (>= workers 2)
               (or (and (eq? id 'spawning-pool)
                        (= (tb# 'spawning-pool) 0)
                        (>= minerals 200))
                   (and (eq? id 'spine-crawler)
                        (rb? 'spawning-pool)
                        (>= minerals 100))))
          (and (>= workers 5)
               (or (>= workers 13)
                   overdue-1base-expand?
                   (= (tb# 'spawning-pool) 0)
                   (memq id '(spawning-pool spine-crawler spore-crawler))
                   (and (eq? id 'extractor) (= (tb# 'extractor) 0))))))
    (define nat-reserve-allows-2nd-fac?
      (or (not (memq id '(gateway barracks)))
          (= (tb# id) 0)
          early-ling-rush-defense-active?
          (and protoss-anti-reaper-macro-active? (eq? id 'gateway) (< (total-gw#) 2))
          (and (eq? race 'Protoss) (memq enemy-race '(Protoss Random)) (eq? id 'gateway) (< (tb# 'gateway) 2))
          (<= nat-exp-min-reserve 0)
          (>= (- minerals nat-exp-min-reserve) (priority-candidate-min-cost c))))
    (define supply-lockout-allows-expand?
      (or (not (eq? cat 'expansion))
          (not supply-lockout-active?)
          (>= minerals (+ (sc2-min-cost race-supply-sym 100)
                          (priority-candidate-min-cost c)))))
    (define depletion-or-mirror-expand?
      (depletion-or-mirror-expand-due?
       race active-bases workers ws-depleting-bases
       sg-mirror-min-bases under-attack? army-supply minerals))
    (define nat-blocked-expand-ok?
      (or (not (eq? cat 'expansion))
          (not ws-natural-blocked?)
          (eq? race 'Zerg)
          (>= minerals 350)))
    (define protoss-3rd-army-ok?
      (or (>= army-supply 14)
          (and has-protoss-mid-tech? (>= workers 40) (>= army-supply 10))))
    (define protoss-3rd-exp-due?
      (and (eq? race 'Protoss)
           (= active-bases 2)
           (= total-townhalls-incl-pending 2)
           (not under-attack?)
           (not under-early-rush-crisis?)
           (<= enemy-threat-supply (* 1.35 (max 10 army-supply)))
           (or has-protoss-mid-tech? (>= minerals 600))
           protoss-3rd-army-ok?
           (or (>= workers 38)
               (and (>= frame 5376) (>= workers 34) (or (>= minerals 250) (>= army-supply 14))))))
    (define protoss-4th-exp-due?
      (protoss-4th-nexus-due? race active-bases workers army-supply minerals enemy-cap-air?
                              #:has-tech? has-protoss-mid-tech?))
    (define 3rd-plus-expand-ready?
      (or (and zero-townhall-rebuild-due? (eq? c-norm race-expand-sym))
          (and (not (and (eq? cat 'expansion) zerg-4base-hatch-capped?))
           (not (and (eq? cat 'expansion) protoss-5th-plus-nexus-capped?))
           (not (and (eq? cat 'expansion)
                     (or under-early-rush-crisis?
                         early-ling-rush-defense-active?
                         early-proxy-marauder-rush-active?
                         (and early-enemy-combat-arrived?
                              (not terran-1base-nat-cc-lock?)
                              (not pvp-early-nat-nexus-due?))
                         (and under-attack? (> enemy-threat-supply army-supply)))))
           (or (not (eq? cat 'expansion))
               slice15-base-loss-expand-now?
               (not (hash? open-facility-slots))
               (and (< active-bases 2)
                    (not under-early-rush-crisis?)
                    (not early-ling-rush-defense-active?)
                    (not early-proxy-marauder-rush-active?)
                    (not (and early-enemy-combat-arrived?
                              (not terran-1base-nat-cc-lock?)
                              (not pvp-early-nat-nexus-due?)))
                    (not (and under-attack? (> enemy-threat-supply army-supply))))
               terran-contained-breakout-cc?
               depletion-or-mirror-expand?
               protoss-3rd-exp-due?
               protoss-3rd-nexus-pro-due?
               protoss-3rd-nexus-oversat-urgent?
               protoss-l86-late-nexus-due?
               terran-3rd-cc-due?
               terran-4th-cc-due?
               zerg-3rd-hatch-pro-due?
               zerg-4th-hatch-pro-due?
               zerg-5th-6th-hatch-anti-turtle-due?
               zerg-late-low-min-high-gas-3rd-hatch-due?
               step-post-t3-tech-expand-due?
               (and (not under-attack?)
                    (<= enemy-threat-supply (* 1.35 (max 10 army-supply)))
                    (or (not (eq? race 'Protoss))
                        (if (= active-bases 2)
                            (and (or has-protoss-mid-tech? (>= minerals 600))
                                 (or protoss-3rd-army-ok? (>= minerals 650)))
                            (and has-protoss-mid-tech?
                                 (or (>= army-supply 32)
                                     (and (>= army-supply 26) (>= minerals 600))))))
                    (>= workers (cond
                                  [(eq? race 'Zerg) 24]
                                  [(and (eq? race 'Protoss)
                                        (= active-bases 2)
                                        (>= frame 5376)
                                        (or (>= minerals 250)
                                            (>= army-supply 14)
                                            ;; Late recovery on 2 bases with a real army can escrow the 3rd Nexus at 34+ Probes.
                                            (and (>= frame 9000) (>= army-supply 20))))
                                   34]
                                  [(eq? race 'Protoss) 38]
                                  [else 36]))
                    (or (eq? race 'Zerg)
                        protoss-4th-exp-due?
                        (>= army-supply (if (= active-bases 2) (if (eq? race 'Protoss) 14 12) 16))
                        (>= minerals 650)))))))
    (define csym (normalize-brain-sym id))
    (define suppressed-kiter-zealot?
      (and pvt-fast-kiter-threat? (eq? csym 'zealot) (rb? 'cybernetics-core)))
    (define suppressed-tvp-extra-rax?
      (and suppress-tvp-extra-rax? (eq? csym 'barracks) (>= (tb# 'barracks) 1)))
    (define sentry-cap-ok? (or (not (eq? csym 'sentry)) (< (u# 'sentry) 2)))
    (define stalker-ling-swarm-cap-ok?
      (or (not (eq? csym 'stalker)) (not protoss-pure-ling-swarm-rush?) (< (u# 'stalker) 3)))
    (define research-unit-prereq-ok?
      (or (not (eq? csym 'extended-thermal-lance)) (>= (u# 'colossus) 1)))
    (and (not (wd-sym-on-cooldown? csym))
         (not suppressed-kiter-zealot?)
         (not suppressed-tvp-extra-rax?)
         (sg-unit-allowed? csym)
         nat-blocked-expand-ok?
         geyser-cap-ok?
         sentry-cap-ok?
         stalker-ling-swarm-cap-ok?
         research-unit-prereq-ok?
         addon-slot-free-ok?
         (not redundant-scaling-fac-idle?)
         late-tech-army-ok?
         zerg-drone-sacrifice-ok?
         nat-reserve-allows-2nd-fac?
         supply-lockout-allows-expand?
         3rd-plus-expand-ready?
         (not (and zerg-16-hatch-pending?
                   (memq csym '(spawning-pool extractor))
                   (< minerals 450)
                   (not (is-repaired-prereq? id))))
         (cond
           [(or (and zero-townhall-rebuild-due? (eq? csym race-expand-sym))
                (and pvp-nat-escrow-committed? (eq? csym 'nexus))) #t]
           [(and zerg-no-larva-supply-impossible? (eq? csym 'overlord)) #f]
           [(or (emergency-cloak-det-boost-info csym)
                (and terran-tvt-marauder-concussive-due? (eq? csym 'concussive-shells))
                (and terran-reaper-oc1-unlock? (eq? csym 'orbital-command))
                (and protoss-anti-reaper-macro-active? (eq? csym 'gateway) (< (total-gw#) 2))) #t]
           [(or (step-shared-defer-blocked? csym)
                (zerg-cap-air-defer-gas-drain-sym? csym)
                (crisis-deferred-sym? csym crisis-defer? #:defer-stargate? defer-stargate? #:keep-ship-weapons? ship-weap-due?
                                      #:keep-spire-aa? keep-spire-aa? #:keep-lair-aa? (or keep-lair-aa? zerg-zvt-early-lair-due?))
                (and (eq? csym 'spore-crawler) (>= (tb# 'spore-crawler) (max 1 active-bases)))
                (and (eq? csym 'corruptor) zerg-corruptor-capped?)
                (and terran-maxed-suppress-extra-prod? (memq csym '(factory starport)) (>= (tb# csym) 1))
                (and (eq? csym 'barracks) (or terran-rax-hard-cap-reached? (and terran-tvt-rax-cap-for-tanks? (>= (tb# 'barracks) 2))))
                (zero-worker-suppressed-bldg? csym cat act)
                (and (eq? csym 'spire) (> (+ (tb# 'spire) (tb# 'greater-spire)) 0))
                (and (eq? csym 'cybernetics-core) protoss-cyber-core-capped?)
                (and (memq csym SC2-SINGLETON-TECH-BUILDINGS) (not (eq? csym 'cybernetics-core)) (singleton-tech-exists? csym))
                (and (eq? csym 'engineering-bay) terran-ebay-capped?)
                (and (eq? csym 'medivac) terran-tvt-medivac-tank4-capped?)
                (protoss-colossus-core2-robo-block-sym? csym)
                (zerg-zvp-dt-defer-gas-sym? csym)
                (protoss-1base-nat-floor-deferred-sym? csym)
                (protoss-anti-reaper-deferred-sym? csym)
                (protoss-pvp-anti-phoenix-deferred-sym? csym)
                (protoss-dt-greedy-tech-deferred-sym? csym)
                (and terran-tvt-block-widow-mine? (eq? csym 'widow-mine))
                (and terran-tvt-no-hellion-wm? (memq csym '(widow-mine hellion)))
                (and (memq csym SC2-DUAL-CAP-TECH-BUILDINGS) (>= (tb# csym) 2))
                (and protoss-forge-gated-off? (eq? csym 'forge))
                (and terran-tvp-widow-mine-capped? (eq? csym 'widow-mine))
                (and protoss-anti-tempest-vr-capped? (eq? csym 'void-ray))
                (and (or terran-tvp-block-2nd-factory? terran-block-extra-factory-before-techlab1?) (eq? csym 'factory))
                (and zerg-zvt-skip-rw-when-bn-hydra-ready? (eq? csym 'roach-warren))
                (and zerg-defer-infestation-pit-for-hydras? (or (eq? csym 'infestation-pit) (and (eq? enemy-race 'Zerg) (eq? csym 'hive))))
                (and (terran-tvp-starport-medivac-defer-sym? csym) (< gas 150) (not under-attack?)) ; physics: Starport/Medivac 100G+ buffer
                (step-zerg-2base-t15-blocked? csym)
                (and pvz-early-ling-zealot-pump? (or (eq? csym 'assimilator) (and (eq? csym 'cybernetics-core) (not pvz-ling-allow-cyber-now?))) (< minerals 260)) ; physics: Zealot+Gateway mineral floor
                (and terran-first-factory-gas-ready? (< minerals 300) ; physics: Factory(150M) + Marine reserve
                     (or (and (eq? csym 'barracks) (>= (tb# 'barracks) 1))
                         (and (eq? csym 'bunker) (>= (tb# 'bunker) 1))
                         (and (eq? csym 'engineering-bay) (not eff-req-det?))
                         (eq? csym 'marauder)
                         (and (eq? csym 'reaper)
                              (not (and cheese-active? (memq 'reaper (cheese-build-spec-army-comp eff-cheese-spec))))
                              (or (< gas 150) (< minerals 200))))) ; physics: Factory(150M/100G) + Reaper(50M/50G)
                (and cheese-opening-lock? (eq? csym 'widow-mine) (pair? (cheese-build-spec-army-comp eff-cheese-spec))
                     (eq? (car (cheese-build-spec-army-comp eff-cheese-spec)) 'cyclone) (< (u# 'cyclone) 3))
                (and (not cheese-opening-lock?) terran-factory-gas-protect?
                     (or (and (memq csym '(barracks-techlab barracks-reactor))
                              (not (and terran-ling-flood-rax-reactor-due? (eq? csym 'barracks-reactor)))
                              (< gas 125)) ; physics: Factory(100G) + addon(25G)
                         (eq? csym 'concussive-shells) (eq? csym 'marauder)
                         (and (eq? csym 'reaper) (or (>= (u# 'reaper) 1) (>= frame (SC2-SECONDS->FRAMES 98.2))))))
                (and terran-zero-air-suppress-viking? (eq? csym 'viking-fighter))
                (and protoss-pvz-12pool-block-nexus2? (eq? csym 'nexus))
                (and late-1base-commit-pause-units? (memq csym '(marine scv zealot stalker probe)))
                (and protoss-12pool-2gate-cap-active? (eq? csym 'gateway) (>= (total-gw#) 2))
                (and protoss-gw-scale-defer-for-core-tech? (eq? csym 'gateway))) #f]
           [(or (and terran-rush-survival-bunker-due? (eq? csym 'bunker))
                (and terran-rush-survival-rax-reactor-due? (eq? csym 'barracks-reactor))
                (and terran-ling-flood-fac-reactor-due? (eq? csym 'factory-reactor))
                (and terran-ling-flood-rax-reactor-due? (eq? csym 'barracks-reactor))) #t]
           [(or (and terran-early-rush-hold? (not (early-proxy-marauder-boost-info csym)) (not (early-ling-rush-boost-info csym))
                     (or (and (eq? csym 'orbital-command) (< (u# 'marine) 4))
                         (eq? csym 'factory) (memq csym '(barracks-reactor barracks-techlab))
                         (and (eq? csym 'bunker) (or (>= (tb# 'bunker) 1) (< (u# 'marine) 2)))
                         (and (eq? csym 'command-center) (<= total-townhalls-incl-pending 1))))
                (and terran-suppress-rax2-before-depot2? (eq? csym 'barracks) (>= (tb# 'barracks) 1))
                (and (eq? csym 'observer) (>= (u# 'observer) protoss-observer-cap))
                (and (eq? csym 'warp-prism) (>= (u# 'warp-prism) protoss-warp-prism-cap))
                (and (eq? csym 'overlord-transport) (>= (unit-count-for-goal unit-counts 'overlord-transport) desired-dropper-cnt))
                (and (eq? race 'Terran) (eq? csym 'cyclone) (>= (u# 'cyclone) 2))
                (and zerg-4base-hatch-capped? (eq? csym 'hatchery))
                (and protoss-gas-rich-suppress-zealot? (eq? csym 'zealot) (< minerals 225)) ; physics: Stalker(125M) + Zealot(100M)
                (and (eq? race 'Protoss) (eq? csym 'forge) (>= (tb# 'forge) step-forge-cap))
                (and (eq? race 'Terran) (eq? csym 'bunker) (>= (tb# 'bunker) terran-bunker-cap))
                (and (eq? race 'Terran) (eq? csym 'missile-turret) (>= (tb# 'missile-turret) terran-missile-turret-cap))) #f]
           [(and protoss-fast-warpgate-due? (eq? csym 'warp-gate-research)) #t]
           [(or (and zerg-suppress-spine-vs-air? (eq? csym 'spine-crawler))
                (and (eq? race 'Protoss) (eq? csym 'phoenix) (or enemy-heavy-cap-air? protoss-phoenix-capped?))) #f]
           [(and (eq? race 'Protoss) (protoss-phoenix-closure-finisher-u csym)) #t]
           [(or (and terran-suppress-reaper-now? (eq? csym 'reaper))
                (zerg-late-3rd-hatch-suppressed? csym act)
                (zerg-2base-3rd-hatch-deferred-sym? csym)
                (wd-sym-on-cooldown? csym)
                (and early-worker-rush-active? (early-worker-rush-suppressed-sym? race csym unit-counts army-supply total-bldg-counts))
                (and early-worker-rush-pause-workers? (eq? cat 'worker))
                (and terran-tvt-defer-ghost? (memq csym '(ghost-academy ghost)))
                (and terran-block-premature-ghost-academy? (eq? csym 'ghost-academy))
                (and terran-tvt-defer-4th-cc? (eq? csym 'command-center))
             (and terran-anti-mass-reaper-active?
                  (< minerals 600) ; physics: 600M surplus bank floor before unescorted 3rd+ CommandCenter
                  (or (>= total-townhalls-incl-pending 2)
                      (and (= total-townhalls-incl-pending 1) (or under-attack? (< army-supply 8) (= (tb# 'bunker) 0)))) ; physics: unlock 2nd CC once stabilized
                  (eq? csym 'command-center))
                (early-ling-rush-suppressed-sym? csym)
                (protoss-early-breach-suppressed-sym? csym)) #f]
           [(or (early-worker-rush-core-sym? csym)
                (and early-ling-rush-defense-active? (early-ling-rush-boost-info csym))
                (and protoss-early-breach-zealot-due? (eq? csym 'zealot))) #t]
           [(and zvz-early-ling-wave2-hold? (eq? csym 'hatchery)) #f]
           [(or (and zerg-cap-air-corruptor-priority-due? (eq? csym 'corruptor))
                (and zvz-early-ling-wave2-hold? (rb? 'spawning-pool) (memq csym '(zergling spine-crawler queen)))
                (and (or midgame-1base-natural-due? terran-1base-nat-cc-lock? terran-1base-past-315-nat-cc-due?) (eq? csym race-expand-sym))
                (and (or terran-orbital-1-urgent? terran-orbital-2-urgent?) (eq? csym 'orbital-command))
                (and zerg-mass-air-aa-tech-due? (not zerg-cap-air-spire-due?) (not zerg-cap-air-corruptor-priority-due?) (not zerg-anti-lib-banshee-spire-due?) (not zerg-anti-lib-banshee-corruptor-due?) (eq? csym 'hydralisk-den))
                (and zerg-mass-air-hydra-due? (not zerg-cap-air-spire-due?) (not zerg-cap-air-corruptor-priority-due?) (eq? csym 'hydralisk))
                (and zvz-safe-pool-first-due? (eq? csym 'spawning-pool))
                (and tvz-early-wall-marine-before-cc-escrow? (< minerals 400) ; physics: CC 400M bank check
                     (or (and (rb? 'barracks) (eq? csym 'marine))
                         (and (or (rb? 'barracks) (>= workers 18)) (eq? csym 'supply-depot))))) #t] ; pro-data: 18-supply wall depot2
           [(early-proxy-marauder-suppressed-sym? csym) #f]
           [(and (or early-proxy-marauder-rush-active? terran-tvt-early-mass-marauder-hold?)
                 (early-proxy-marauder-boost-info csym))
            #t]
           [(and zerg-late-low-min-high-gas-3rd-hatch-due? (eq? csym 'hatchery))
            #t]
           [(and (or zerg-high-bank-or-larva-overflow? zerg-excess-gas-spend-due?)
                 (memq csym '(roach ravager hydralisk baneling mutalisk corruptor zergling))
                 (step-prereqs-ready? csym)
                 (or (not (eq? csym 'baneling)) (>= (u# 'zergling) 2))
                 (or (not (eq? csym 'ravager)) (>= (u# 'roach) 1))
                 (or (not (eq? csym 'corruptor))
                     (and (not zerg-corruptor-capped?)
                          (or eff-req-aa? enemy-cap-air? keep-spire-aa? (>= gas 800))))
                 (or (not (eq? csym 'zergling))
                     (>= minerals 400) ; governor-param: high-bank larva zergling flush
                     (and (hash? open-facility-slots) (>= open-larva-cnt 8))))
            #t]
           [(and (eq? csym 'adept)
                 (or protoss-unwalled-adept-punish-due?
                     (and protoss-first-ranged-unit-urgent? (eq? protoss-first-ranged-sym 'adept))))
            #t]
           [(and (eq? race 'Protoss)
                 (eq? csym 'adept)
                 (not protoss-unwalled-adept-punish-due?)
                 (not (and protoss-first-ranged-unit-urgent? (eq? protoss-first-ranged-sym 'adept)))
                 (not pvt-fast-kiter-threat?)
                 (not early-ling-rush-defense-active?)
                 (not under-early-rush-crisis?)
                 (not (and under-attack? (< gas 50)))
                 (not (and protoss-early-flood-ranged-due? (eq? protoss-early-flood-ranged-sym 'adept)))
                 (not (and bo-goal-sym (same-brain-sym? 'adept bo-goal-sym)))
                 (not (> (hash-ref sg-rec-units 'adept 0.0) 0.0))
                 (not (has-upgrade-sym? 'resonating-glaives all-upgs)))
            #f]
           [(and zerg-unwalled-speedling-punish-due? (eq? csym 'zergling)) #t]
           [(and zerg-unwalled-speedling-cap-reached? (eq? csym 'zergling)) #f]
           [(hash-has-key? regime-wanted-ht csym) #t]
           [(and (eq? race 'Zerg)
                 (eq? csym 'infestation-pit)
                 (not (or zerg-cap-air-6corruptor-tech-due?
                          zerg-t3-siege-tech-active?
                          (and (>= active-bases 3) (>= army-supply 36))))) ; pro-data: 3-base midgame siege-breaker Hive
            #f]
           [(and (eq? race 'Zerg)
                 (eq? csym 'spire)
                 (or (and zvz-no-enemy-air-combat?
                          (not (and bo-goal-sym (same-brain-sym? 'spire bo-goal-sym))))
                     (not (or eff-req-aa?
                              zerg-lifted-spire-due?
                              zerg-anti-lib-banshee-spire-due?
                              zerg-t3-siege-tech-active?
                              cheese-followup-active?
                              (> (hash-ref sg-rec-units csym 0.0) 0.0)
                              keep-spire-aa?
                              enemy-cap-air?
                              (and (not (eq? enemy-race 'Zerg)) (>= active-bases 3) (>= army-supply 28))))))
            #f]
           [(and (eq? race 'Protoss)
                 (eq? csym 'stargate)
                 (<= active-bases 2)
                 (tb? 'robotics-facility)
                 (not enemy-air-dominant?)
                 (not protoss-cloaked-air-crisis?)
                 (< enemy-armored-air-cnt 3)
                 (not (> (hash-ref sg-rec-units 'stargate 0.0) 0.0)))
            #f]
           [(is-repaired-prereq? id)
            (and (not (and (eq? csym 'spire) (> (+ (tb# 'spire) (tb# 'greater-spire)) 0)))
                 (not (and (memq csym SC2-SINGLETON-TECH-BUILDINGS) (singleton-tech-exists? csym))))]
           [(memq id emergency-rush-syms) #t]
           [(eq? cat 'supply)
            (or supply-crisis?
                (and (or (and bo-goal-sym (same-brain-sym? id bo-goal-sym)) plan-node)
                     (<= pending-supply 0)))]
           [(and bo-goal-sym (same-brain-sym? id bo-goal-sym)) #t]
           [(and plan-node
                 (or (>= (plan-goal-node-priority-weight plan-node) 440.0)
                     (and (memq (plan-goal-node-reason plan-node) '(timing-upgrade-plan timing-unit-plan benchmark-unit-plan))
                          (>= (plan-goal-node-priority-weight plan-node) 420.0)
                          (or (not (eq? cat 'combat-unit))
                              (< army-supply 8)
                              under-attack?
                              (> enemy-threat-supply 0)
                              (>= workers (min 24 (* 11 active-bases)))))))
            #t]
           [(eq? cat 'worker)
            (and (or (not cheese-active?) (< workers cheese-worker-cap))
                 (not protoss-12pool-pause-probe-for-zealot?)
                 (not early-worker-rush-pause-workers?)
                 (not zerg-unwalled-speedling-pause-drones?)
                 (or (<= workers 0)
                     tvp-worker-recovery?
                     (if (hash? open-facility-slots)
                         (and (or (< workers 8) zerg-army-step-ok?)
                              (< workers worker-cap-now))
                         (< workers (min zerg-2base-hard-drone-cap
                                   (min 80 (max target-workers (* 20 active-bases))))))))]
           [(eq? cat 'expansion)
            (and (or (not cheese-active?) (< total-townhalls-incl-pending cheese-max-bases))
                 (or terran-contained-breakout-cc?
                     depletion-or-mirror-expand?
                     protoss-3rd-exp-due?
                     (and sg-high-bank-inject? (not under-attack?) (>= workers 20) (< total-townhalls-incl-pending 6))
                     (and (not under-attack?)
                          (or overdue-1base-expand?
                              protoss-4th-exp-due?
                              (and (< active-bases
                                      (max eff-desired-bases
                                           (cond [(>= effective-phase-supply 108) 5]
                                                 [(>= effective-phase-supply 64) 4]
                                                 [(>= effective-phase-supply 30) 3]
                                                 [else 2])))
                                   (>= workers (if (= active-bases 1)
                                                   (if (eq? race 'Zerg) 15 18)
                                                   24)))))))]
           [(eq? cat 'counter-tech)
            (cond
              [(memq id '(queen observer))
               (define cur-cnt (u# id))
               (define max-cnt (if (eq? id 'queen) desired-queens protoss-observer-cap))
               (and blk0 (< cur-cnt max-cnt))]
              [(eq? id 'raven)
               (and blk0
                    (or eff-req-det?
                        (> (hash-ref sg-rec-units 'raven 0.0) 0.0)
                        (and bo-goal-sym (same-brain-sym? id bo-goal-sym))
                        (and plan-node (>= (plan-goal-node-priority-weight plan-node) 440.0)))
                    (< (u# 'raven)
                       (if (or eff-req-det? (>= active-bases 2) (> (hash-ref sg-rec-units 'raven 0.0) 0.0)) 2 1)))]
              [(eq? id 'overseer)
               (and has-lair-or-hive-ready?
                    (< (u# 'overseer) (if zerg-emergency-cloak-overseer-due? 2 (min 2 (max 1 desired-overseer-cnt)))))]
              [(memq id '(viking viking-fighter corruptor phoenix))
               (and blk0
                    (or (not (eq? id 'corruptor))
                        (not zerg-corruptor-capped?))
                    (or (not (eq? id 'phoenix))
                        (and (not enemy-cap-air?)
                             (not protoss-phoenix-capped?)
                             (or (not (eq? enemy-race 'Terran))
                                 protoss-cloaked-air-crisis?
                                 protoss-enemy-starport-banshee-threat?
                                 (>= enemy-banshee-cnt 1)
                                 (>= enemy-air-combat-cnt 2))
                             (sg-unit-allowed? 'phoenix)))
                    (or aa-effective?
                        enemy-cap-air?
                        keep-spire-aa?
                        protoss-cloaked-air-crisis?
                        protoss-enemy-starport-banshee-threat?
                        (> (hash-ref sg-rec-units (normalize-brain-sym id) 0.0) 0.0)
                        (not (hash? open-facility-slots))
                        (and bo-goal-sym (same-brain-sym? id bo-goal-sym))))]
              [(eq? id 'spore-crawler)
               (and (or aa-effective? eff-req-det? enemy-cap-air? keep-spire-aa? zerg-cloaked-air-crisis? enemy-cloaked-threat-active? zerg-zvp-proactive-spore-due? zerg-reactive-cloak-spore-due?)
                    (< (tb# 'spore-crawler) step-spore-crawler-cap))]
              [(memq id '(photon-cannon missile-turret))
               (and (or aa-effective? eff-req-det? enemy-cloaked-threat-active?)
                    (< (tb# id) (if enemy-cloaked-threat-active? (min 3 (max 1 active-bases)) 1)))]
              [(eq? id 'shield-battery)
               (and (or under-attack? (> enemy-threat-supply 0))
                    (< (tb# 'shield-battery) (min protoss-shield-battery-hard-cap (if severe-crisis-static-def? 2 1))))]
              [(eq? id 'spine-crawler)
               (and (not zerg-suppress-spine-vs-air?)
                    (or under-attack? (> enemy-threat-supply 0))
                    (< (tb# 'spine-crawler) (if severe-crisis-static-def? 2 1)))]
              [(eq? id 'bunker)
               (and (or under-attack? (> enemy-threat-supply 0))
                    (< (tb# 'bunker)
                       (if (or (< frame 4000) under-early-rush-crisis?) 1 (if severe-crisis-static-def? 2 1))))]
              [else blk0])]
           [(eq? cat 'production-scaling)
            (cond
              [(memq id '(gateway barracks))
               (define cur-facs (tb# id))
               (define fac-cap
                 (cond
                   [(eq? id 'gateway)
                    (min protoss-gateway-hard-cap
                         (cond
                           [(>= active-bases 3) 8]
                           [(>= active-bases 2) (if (or (>= workers 34) (>= minerals 400)) 6 4)]
                           [(or pvz-early-ling-flood-active? early-ling-rush-defense-active? under-early-rush-crisis?) 3]
                           [(memq enemy-race '(Protoss Random)) 2]
                           [else 1]))]
                   [else ;; barracks
                    (let ([raw-rax-cap
                           (cond
                             [(>= active-bases 3) (if (>= minerals 1000) 10 8)]
                             [(>= active-bases 2) (if (or (>= workers 34) (>= minerals 400)) 5 3)]
                             [else (if under-early-rush-crisis? 2 1)])])
                      (if terran-tvt-rax-cap-for-tanks? (min 2 raw-rax-cap) raw-rax-cap))]))
               (define worker-gate-ok?
                 (cond
                   [(eq? id 'gateway)
                    (or (< cur-facs 2)
                        (and (< cur-facs 3)
                             (or pvz-early-ling-flood-active?
                                 early-ling-rush-defense-active?
                                 under-early-rush-crisis?))
                        (and (>= active-bases 2)
                             (or (and (< cur-facs 4) (>= workers 26))
                                 (and (< cur-facs 6) (or (>= workers 34) (>= minerals 400)))))
                        (and (>= active-bases 3) (>= workers 40)))]
                   [else
                    (or (< cur-facs 2)
                        (and (>= active-bases 2)
                             (or (and (< cur-facs 3) (>= workers 20))
                                 (and (< cur-facs 5) (or (>= workers 34) (>= minerals 400)))))
                        (and (>= active-bases 3) (>= workers 44)))]))
               (and (< cur-facs fac-cap) worker-gate-ok?)]
              [(eq? id 'barracks-techlab)
               (< (tb# 'barracks-techlab) desired-rax-tl)]
              [(eq? id 'factory)
               (< (tb# 'factory) (max desired-factories (goal-target-count-for 'factory)))]
              [(eq? id 'factory-techlab)
               (< (tb# 'factory-techlab) (max terran-tvt-factl-target (goal-target-count-for 'factory-techlab)))]
              [(memq id '(extractor refinery assimilator))
               ;; `geyser-cap-ok?` already enforced above; only retain the stricter production-scaling gas ceiling.
               (define cur-gas-bldgs (tb# id))
               (or (= cur-gas-bldgs 0) (< gas (if (>= workers 42) 450 (if vespene-ramp-5-6? 350 250))))] ; governor-param: gas ceiling on additional geysers
              [else blk0])]
           [(eq? cat 'combat-unit)
            (define c-sup-cost (if node (sc2-tech-node-supply-cost node) 2))
            (define c-gas-cost (if node (sc2-tech-node-gas-cost node) 0))
            (and (or blk0
                     (and emergency-army-before-workers?
                          (step-prereqs-ready? id)
                          (slot-available? (if node (sc2-tech-node-producer-slot node) 'worker))))
                 (<= (+ supply-used c-sup-cost) SC2-ENDGAME-MAX-SUPPLY)
                 (or (< supply-used 196) ; sc2-constant: reserve final 4 supply for 0-sup morphs or high-gas units
                     (= c-sup-cost 0)
                     (>= gas SC2-ENDGAME-GAS-RICH-MIN-GAS)
                     (>= c-gas-cost 100)) ; physics: >= 100G caster/T3 unit allowed into 196-200 supply
                 (or (not (eq? csym 'overlord-transport))
                     (< (unit-count-for-goal unit-counts 'overlord-transport) desired-dropper-cnt))
                 (or (not (hash? open-facility-slots))
                     (not (eq? csym 'zergling))
                     (< (u# 'zergling)
                        (min zerg-tech-ready-ling-cap
                             (zergling-target-cap minerals enemy-u-counts
                                                  #:workers workers
                                                  #:gas gas
                                                  #:enemy-b-counts enemy-b-counts))))
                 (or under-attack?
                     (> enemy-threat-supply 0)
                     belief-army-deficit?
                     (< army-supply 8)
                     (>= workers (min 24 (* 11 active-bases)))))]
           [else blk0])))))

  ;; Yield far 1-base Nexus/CC escrow (< 240M) to open worker slot below 21w; keep Zerg 16-Hatch committed.
  (define nat-exp-yield-to-open-worker-slot?
    (and natural-exp-window?
         (hash? open-facility-slots)
         (= active-bases 1)
         (<= total-townhalls-incl-pending 1)
         (< workers 21)
         (< minerals (cond
                       [(eq? race 'Zerg) 150]
                       [(and pvp-early-nat-nexus-due? (>= frame 2128)) 180]
                       [else 240]))
         (not (and (eq? race 'Zerg) (>= workers 16) (>= minerals 150)))
         (not (and pvp-early-nat-nexus-due? (>= frame 2128) (>= minerals 180)))
         (> (hash-ref open-facility-slots
                      (if (eq? race 'Zerg) 'larva 'townhall)
                      0)
            0)))

  (define all-wanted-cands
    (filter cand-wanted-now? (append raw-cands extra-cands)))
  (define min-overflow-gas-wait?
    (and (>= minerals 480)
         (< gas 50)))
  (define protoss-ground-combat-cnt
    (if (eq? race 'Protoss)
        (u#sum 'zealot 'stalker 'adept 'sentry 'immortal 'colossus 'disruptor 'high-templar 'dark-templar 'archon)
        0))
  (define protoss-air-combat-cnt
    (if (eq? race 'Protoss)
        (u#sum 'void-ray 'carrier 'tempest 'phoenix 'oracle)
        0))
  (define all-adjusted-cands
    (for/list ([c (in-list all-wanted-cands)])
      (define sym (priority-candidate-id c))
      (define nsym (normalize-brain-sym sym))
      (define cat (priority-candidate-category c))
      (define act (priority-candidate-action c))
      (define u0 (priority-candidate-utility-score c))
      (define blk0 (priority-candidate-blocking-allowed? c))
      (define node (lookup-sc2-tech-node sym))
      (define affordable-now?
        (and (>= minerals (priority-candidate-min-cost c))
             (>= gas (priority-candidate-gas-cost c))))
      (define in-backoff?
        (and (not (and zero-townhall-rebuild-due? (eq? nsym race-expand-sym)))
             (not (and (eq? cat 'expansion)
                       (= active-bases 1)
                       (<= total-townhalls-incl-pending 1)
                       (not terran-1base-cc-lock-broken?)
                       (not protoss-pvz-12pool-block-nexus2?)
                       (or (>= minerals 250) ; physics: 62.5% of 400M CC/Nexus natural cost
                           (and pvp-early-nat-nexus-due? (>= minerals 50))
                           terran-1base-nat-cc-lock?
                           terran-1base-past-315-nat-cc-due?
                           (and midgame-1base-natural-due? (or late-1base-commit-expand-due? (>= minerals 175))) ; physics: 1-base natural escrow near-ready
                           (and (>= minerals 150) ; physics: 50% of 300M Hatchery natural cost
                                (not under-attack?)
                                (not under-early-rush-crisis?)
                                (not early-ling-rush-defense-active?)
                                (not early-proxy-marauder-rush-active?)))))
             (not (and zerg-late-low-min-high-gas-3rd-hatch-due? (eq? nsym 'hatchery)))
             (not (and zerg-cap-air-spire-due? (eq? nsym 'spire)))
             (not (and protoss-anti-tempest-fleet-beacon-due? (eq? nsym 'fleet-beacon)))
             (not (and zerg-t3-siege-tech-active?
                       (memq nsym '(hive greater-spire spire infestation-pit))))
             (not (and zerg-air-lair-remorph-due? (eq? nsym 'lair)))
             (not (and zerg-cap-air-corruptor-priority-due? (eq? nsym 'corruptor)))
             (not (and protoss-colossus-core2-due? (eq? nsym 'colossus)))
             (not (and protoss-midgame-robo-bay-due? (eq? nsym 'robotics-bay)))
             (not (and zerg-mass-air-aa-tech-due? (eq? nsym 'hydralisk-den)))
             (not (emergency-cloak-det-boost-info nsym))
             (not (and terran-tvt-factl-priority-due? (eq? nsym 'factory-techlab)))
             (not (and (or terran-3rd-cc-due? terran-4th-cc-due?)
                       (eq? nsym 'command-center)
                       (or (> ws-depleting-bases 0) (>= minerals 200)))) ; physics: 50% of 400M Command Center cost
             (not (and protoss-3rd-nexus-oversat-urgent?
                       (eq? nsym 'nexus)
                       (or (> ws-depleting-bases 0) (>= minerals 150)))) ; physics: oversaturated 3rd Nexus escrow start
             (macro-escrow-in-backoff? escrow-state-entry frame nsym)))
      (define research-blocked?
        (and (pair? act)
             (eq? (car act) 'research)
             (not (and terran-tvt-marauder-concussive-due? (eq? nsym 'concussive-shells)))
             (or (protoss-pvp-upgrade-blocked-now? nsym)
                 (not (upgrade-allowed-by-unit-and-order-gates?
                       race nsym frame workers ready-bldg-counts total-bldg-counts
                       unit-counts researched-upgrades pending-upgrades))
                 (not (protoss-air-upgrade-gate-ok? nsym total-bldg-counts unit-counts))
                 (and (eq? race 'Terran)
                      (memq nsym '(stimpack terran-infantry-weapons-1 terran-infantry-armor-1))
                      bo-goal-sym
                      (eq? (normalize-brain-sym bo-goal-sym) 'factory)
                      (= (tb# 'factory) 0)
                      (< gas 200))))) ; physics: Factory(100G) + upgrade(100G) gas budget
      (define is-repaired-raw?
        (is-repaired-prereq? sym))
      (define is-repaired?
        (and is-repaired-raw?
             (or (not (hash? open-facility-slots))
                 (and (not under-attack?) (<= enemy-threat-supply 0))
                 (not root-combat-facility-ready?)
                 (memq sym '(spawning-pool barracks gateway pylon supply-depot overlord)))))
      (define plan-node
        (or (hash-ref plan-next-actions-ht sym #f)
            (hash-ref plan-next-actions-ht nsym #f)))
      (define plan-weight (if plan-node (plan-goal-node-priority-weight plan-node) 0.0))
      (define plan-reason (and plan-node (plan-goal-node-reason plan-node)))
      (define is-timing-plan?
        (not (not (memq plan-reason '(timing-upgrade-plan timing-unit-plan benchmark-unit-plan)))))
      (define under-sat-peaceful-econ?
        (and (not under-attack?)
             (<= enemy-threat-supply 0)
             (< workers (min 36 (* 16 active-bases)))))
      (define is-plan-milestone?
        (and plan-node
             (not is-timing-plan?)
             (>= plan-weight 440.0)))
      (define is-bo-goal?
        (or (and bo-goal-sym (same-brain-sym? sym bo-goal-sym))
            is-plan-milestone?))
      (cond
        ;; Supply candidate: never let non-crisis supply escrow-block combat units when free supply > 6.
        [(eq? cat 'supply)
         (define worker-rush-prereq-supply1?
           (and early-worker-rush-active?
                (or (and (eq? race 'Terran) (eq? nsym 'supply-depot) (= (tb# 'supply-depot) 0))
                    (and (eq? race 'Protoss) (eq? nsym 'pylon) (= (tb# 'pylon) 0)))))
         (define terran-rush-wall-depot?
           (and (not early-worker-rush-active?)
                (<= supply-left 4)
                (or terran-early-rush-hold?
                    (and tvz-early-wall-marine-before-cc-escrow?
                         (< minerals 400)
                         (or (rb? 'barracks)
                             (>= workers 18))))
                (eq? nsym 'supply-depot)
                (< (tb# 'supply-depot) 2)))
         (define terran-depot2-supply-boost?
           (and (not early-worker-rush-active?)
                (or terran-tvz-wall-depot2-due?
                    (and terran-depot2-before-rax2? (<= supply-left 4)))
                (eq? nsym 'supply-depot)))
         (define u-sup
           (cond
             [zero-townhall-rebuild-due? (min 20.0 u0)]
             [zerg-heavy-air-ov-capped? 0.0]
             [(or supply-lockout-active? emergency-supply-deficit-active?) (max 2200.0 u0)]
             [(or supply-preempt-now? supply-crisis?) (max 1350.0 u0)]
             [worker-rush-prereq-supply1? (max 760.0 u0)]
             [terran-depot2-supply-boost? (max (if terran-tvz-wall-depot2-due? 650.0 605.0) u0)]
             [terran-rush-wall-depot? (max (if terran-early-rush-hold? 640.0 615.0) u0)]
             [(or zerg-overlord-overbuilt-suppress? protoss-pylon-overbuilt-suppress?) (min 180.0 u0)]
             [(or zvz-suppress-nonurgent-overlord? zerg-mass-air-suppress-overlord?
                  pvz-suppress-nonurgent-pylon? protoss-cyber-before-pylon2?)
              (min 350.0 (max 120.0 u0))]
             [else (max 280.0 u0)]))
         (define sup-blk?
           (and (not zero-townhall-rebuild-due?)
                (not zerg-heavy-air-ov-capped?)
                (or emergency-supply-deficit-active?
                    supply-lockout-active?
                    supply-preempt-now?
                    worker-rush-prereq-supply1?
                    (and (not zvz-suppress-nonurgent-overlord?)
                         (not zerg-mass-air-suppress-overlord?)
                         (not zerg-overlord-overbuilt-suppress?)
                         (not protoss-pylon-overbuilt-suppress?)
                         (not pvz-suppress-nonurgent-pylon?)
                         (not protoss-cyber-before-pylon2?)))
                (or supply-lockout-active?
                    emergency-supply-deficit-active?
                    supply-preempt-now?
                    supply-crisis?
                    worker-rush-prereq-supply1?
                    terran-depot2-supply-boost?
                    terran-rush-wall-depot?
                    (and is-bo-goal?
                         (not under-early-rush-crisis?)
                         (not under-attack?)
                         (<= supply-left 6)))
                (or supply-lockout-active?
                    emergency-supply-deficit-active?
                    supply-preempt-now?
                    worker-rush-prereq-supply1?
                    has-mineral-income?
                    (>= minerals (priority-candidate-min-cost c)))))
         (struct-copy priority-candidate c
                      [utility-score u-sup]
                      [blocking-allowed? sup-blk?])]

        [else
         (define-values (cand-u cand-blk?)
           (cond
        ;; Worker candidate: Happy-Path Macro Default up to `worker-cap-now` (`76 Z / 70 P / 66 T` on 4+ bases,
        ;; or intentional timing-cut target), yielding ONLY to `survival-defense` or `zerg-army-wave`!
        [(eq? cat 'worker)
         (define sat-target worker-cap-now)
         (define undersat-bases-thresh
           (min race-max-workers (+ (* 19 active-bases) (* 8 pending-townhalls-cnt))))
         (define fullsat-bases-thresh
           (min race-max-workers (+ (* 21 active-bases) (* 10 pending-townhalls-cnt))))
         (define emergency-worker-boost
           (cond
             [(= workers 0) 1500.0]
             [(eq? macro-regime 'survival-defense) 0.0]
             [(>= workers sat-target) 0.0]
             [(< workers 8) (+ 600.0 (* 100.0 (- 8.0 workers)))]
             [(< workers 14) (+ 120.0 (* 25.0 (- 14.0 workers)))]
             [(and need-worker-saturation? (< workers sat-target)) 145.0]
             [need-worker-saturation? 115.0]
             [else 0.0]))
         (define w-plan-boost
           (cond
             [(eq? macro-regime 'survival-defense) 0.0]
             [(>= workers sat-target) 0.0]
             [pt-continuous-worker-due?
              (cond
                [(and (= (tb# (if (eq? race 'Terran) 'refinery 'assimilator)) 0)
                      (>= minerals 75)
                      (< minerals 125)
                      (or (eq? race 'Terran) (tb? 'gateway)))
                 488.0]
                [(and (eq? race 'Terran)
                      terran-missing-111-milestone-due?
                      (>= minerals 100)
                      (< minerals 200))
                 502.0]
                ;; Yield worker to immediately affordable core buildings in the 150..199M (or 300..349M) band.
                [(and (>= minerals 150) (< minerals 200)
                      (not (and protoss-nat-probe-interleave? natural-exp-window?)))
                 488.0]
                [(and (>= minerals 300) (< minerals 350)
                      bo-goal-sym
                      (>= (sc2-min-cost bo-goal-sym 0) 300))
                 488.0]
                [else 575.0])]
             [(and tvp-worker-recovery? (< workers 20)) 525.0]
             [(and tvp-worker-recovery? (< workers (min 36 (* 22 active-bases)))) 488.0]
             [(and (< workers (if (eq? race 'Zerg) 14 16))
                   (not under-attack?)
                   (<= enemy-threat-supply 0))
              (max 488.0 plan-weight)]
             [(and need-worker-saturation? (< workers sat-target))
              (cond
                [(and (<= enemy-threat-supply 0) (< workers undersat-bases-thresh)) 488.0]
                [(and (<= enemy-threat-supply 0) (< workers fullsat-bases-thresh))  478.0]
                [(<= enemy-threat-supply 0)                                         435.0]
                [(>= army-supply (max 4 enemy-threat-supply))                       458.0]
                [worker-army-curve-ok?                                              395.0]
                [else                                                               310.0])]
             [(eq? macro-regime 'zerg-army-wave) 140.0]
             [else 0.0]))
         (define raw-worker-u0
           (if (>= workers sat-target)
               25.0
               (max w-plan-boost (+ u0 emergency-worker-boost))))
         (define raw-worker-u
           (if (and (not (eq? macro-regime 'survival-defense))
                    (< workers (min race-max-workers (* 16 active-bases))))
               (max 140.0 raw-worker-u0)
               raw-worker-u0))
         (define zvz-rush-pause-drones?
           (and zvz-early-ling-defense-due? (rb? 'spawning-pool) (< (u# 'zergling) 8)))
         (define zerg-midgame-floor-pause-drones?
           (and zerg-midgame-army-floor-due?
                (>= workers 46)))
         (define worker-midgame-1base-pause?
           (and (or midgame-1base-natural-due? terran-1base-past-315-nat-cc-due?)
                (not (emergency-cloak-det-boost-info nsym))
                late-1base-commit-pause-units?
                (memq nsym '(scv probe))))
         (define worker-u-base
           (cond
             [(= workers 0) raw-worker-u]
             [early-worker-rush-pause-workers? 0.0]
             [zerg-unwalled-speedling-pause-drones? (min 140.0 raw-worker-u)]
             [(>= workers sat-target) 25.0]
             [severe-home-crisis-throttle-workers? (min 95.0 raw-worker-u)]
             [protoss-air-cloak-raid-pause-probes? (min 520.0 raw-worker-u)]
             [wd-worker-plateau-boost? (max 590.0 raw-worker-u)]
             [(and early-cheese-flood-active? (eq? race 'Zerg)) (min 155.0 raw-worker-u)]
             [zvz-rush-pause-drones? (min 155.0 raw-worker-u)]
             [zerg-midgame-floor-pause-drones? (min 474.0 raw-worker-u)]
             [(eq? macro-regime 'survival-defense) (min 155.0 raw-worker-u)]
             [(eq? macro-regime 'zerg-army-wave) (min 140.0 raw-worker-u)]
             [(not worker-army-curve-ok?) (min 310.0 raw-worker-u)]
             [else raw-worker-u]))
         (define worker-u-final
           (cond
             [(and zerg-mass-banshee-throttle-drone? (eq? nsym 'drone))
              (min worker-u-base 420.0)]
             [worker-midgame-1base-pause?
              (min worker-u-base (if late-1base-commit-expand-due? 420.0 820.0))]
             [else worker-u-base]))
         (values worker-u-final
                 (and (not supply-preempt-now?)
                      (not in-backoff?)
                      (not early-worker-rush-pause-workers?)
                      (not (and zerg-mass-banshee-throttle-drone? (eq? nsym 'drone)))
                      (not worker-midgame-1base-pause?)
                      (not zerg-unwalled-speedling-pause-drones?)
                      (not severe-home-crisis-throttle-workers?)
                      (not protoss-air-cloak-raid-pause-probes?)
                      (not (eq? macro-regime 'survival-defense))
                      (not (and early-cheese-flood-active? (eq? race 'Zerg)))
                      (not zvz-rush-pause-drones?)
                      (not zerg-midgame-floor-pause-drones?)
                      (or (< workers 8)
                          (and tvp-worker-recovery? (< workers 20))) ; physics: 1-base saturated recovery floor (16m+4g)
                      has-mineral-income?))]

        [(eq? cat 'expansion)
         (define depletion-or-mirror-exp?
           (depletion-or-mirror-expand-due?
            race active-bases workers ws-depleting-bases
            sg-mirror-min-bases under-attack? army-supply minerals))
         (define high-bank-exp?
           (and sg-high-bank-inject?
                (not under-attack?)
                (>= workers 20)
                (< total-townhalls-incl-pending (if (eq? race 'Zerg) 5 6))))
         (define protoss-3rd-army-ok?
           (or protoss-pvz-peaceful-3rd-nexus-due?
               (>= army-supply 14)
               (and has-protoss-mid-tech? (>= workers 40) (>= army-supply 10))))
         (define protoss-3rd-nexus-pro-boost-now?
           (and protoss-3rd-nexus-pro-due?
                (not protoss-3rd-nexus-yields-to-robo?)
                (or protoss-peaceful-3rd-nexus-priority-now?
                    (and active-rebound-3rd? (>= minerals protoss-rebound-min-floor))
                    (>= minerals 275)
                    (>= army-supply 20))))
         (define premature-3rd-base-starving-army?
           (and (not terran-contained-breakout-cc?)
                (not depletion-or-mirror-exp?)
                (not step-post-t3-tech-expand-due?)
                (not protoss-3rd-nexus-pro-boost-now?)
                (not protoss-3rd-nexus-oversat-urgent?)
                (not active-rebound-3rd?)
                (not (and terran-3rd-cc-due? (>= frame 6720) (>= workers 32) (>= army-supply 8)))
                (hash? open-facility-slots)
                (>= active-bases 2)
                (not (eq? race 'Zerg))
                (if (eq? race 'Protoss)
                    (if (= active-bases 2)
                        (or (and (not has-protoss-mid-tech?) (< minerals 600))
                            (and (not protoss-3rd-army-ok?) (< minerals 650)))
                        (or (not has-protoss-mid-tech?)
                            (not (or (>= army-supply 32)
                                     (and (>= army-supply 26) (>= minerals 600))))))
                    (and (< army-supply 10) (< minerals 550)))))
         (define light-expand-threat-ok?
           (or terran-contained-breakout-cc?
               depletion-or-mirror-exp?
               slice15-base-loss-expand-now?
               step-post-t3-tech-expand-due?
               high-bank-exp?
               (<= enemy-threat-supply 0)
               (and zerg-16-hatch-pending? (<= enemy-threat-supply 1.5))
               (and (>= active-bases 2)
                    (not under-attack?)
                    (<= enemy-threat-supply (* 1.35 (max 10 army-supply)))
                    (if (eq? race 'Protoss) protoss-3rd-army-ok? (>= army-supply 14))
                    (or (not (eq? race 'Protoss))
                        (>= workers 38)
                        (and (>= frame 5376) (>= workers 34) (or (>= minerals 250) (>= army-supply 14)))))))
         (define protoss-3rd-nexus-due?
           (and (eq? race 'Protoss)
                (= active-bases 2)
                (= total-townhalls-incl-pending 2)
                (not under-attack?)
                (not under-early-rush-crisis?)
                light-expand-threat-ok?
                (not premature-3rd-base-starving-army?)
                (or has-protoss-mid-tech? (>= minerals 600))
                protoss-3rd-army-ok?
                (or (>= workers 38)
                    (and (>= frame 5376) (>= workers 34) (or (>= minerals 250) (>= army-supply 14))))))
         (define protoss-4th-nexus-ready?
           (and (protoss-4th-nexus-due? race active-bases workers army-supply minerals enemy-cap-air?
                                        #:has-tech? has-protoss-mid-tech?)
                (or (>= army-supply 32)
                    (and (>= army-supply 26) (>= minerals 600)))
                light-expand-threat-ok?))
         (define exp-in-backoff?
           (or in-backoff? (wd-sym-on-cooldown? nsym)))
         (define exp-affordable-now? affordable-now?)
         (define mid-rush-no-expand?
           (and (not pvp-nat-escrow-committed?)
                (or under-early-rush-crisis?
                    early-ling-rush-defense-active?
                    early-cheese-flood-active?
                    protoss-pvz-12pool-block-nexus2?
                    early-proxy-marauder-rush-active?
                    (and early-enemy-combat-arrived?
                         (not terran-1base-nat-cc-lock?)
                         (not pvp-early-nat-nexus-due?))
                    zvz-safe-pool-first-due?
                    zvz-early-ling-wave2-hold?
                    (and tvz-early-wall-marine-before-cc-escrow? (< minerals 400)) ; physics: CC 400M cost
                    (and under-attack? (> enemy-threat-supply army-supply)))))
         (define exp-ok?
           (or zero-townhall-rebuild-due?
               (and (not supply-preempt-now?)
                (not zvz-hatchery-nonblocking-now?)
                (not terran-1base-cc-lock-broken?)
                (or (not exp-in-backoff?)
                    zerg-late-low-min-high-gas-3rd-hatch-due?)
                (not terran-early-rush-hold?)
                (not mid-rush-no-expand?)
                (not zerg-4base-hatch-capped?)
                (not protoss-5th-plus-nexus-capped?)
                (not zerg-midgame-floor-defer-hatch4?)
                (or natural-exp-window?
                    midgame-1base-natural-due?
                    terran-1base-nat-cc-lock?
                    terran-1base-past-315-nat-cc-due?
                    slice15-base-loss-expand-now?
                    zerg-late-low-min-high-gas-3rd-hatch-due?
                    overdue-1base-expand?
                    (and step-post-t3-tech-expand-due? (>= minerals (if (eq? race 'Zerg) 150 200)))
                    (and zerg-3rd-hatch-pro-due?
                         zerg-3rd-hatch-rw-ready-or-early?
                         (>= minerals (if (>= workers 36) 100 (if (or active-rebound-3rd? zerg-zvp-peaceful-3rd-hatch-ready?) 180 185)))) ; physics: 100M escrow lock at >=36w prevents Zergling drain starving 3rd Hatch
                    (and zerg-4th-hatch-pro-due? (>= minerals 200)) ; physics: 4th Hatchery escrow floor
                    (and zerg-5th-6th-hatch-anti-turtle-due? (>= minerals 220)) ; physics: 5th-6th Hatchery escrow floor
                    (and terran-3rd-cc-due? (>= minerals terran-3rd-cc-min-floor))
                    (and terran-4th-cc-due? (>= minerals terran-4th-cc-min-floor))
                    (and protoss-3rd-nexus-pro-boost-now?
                         (or (>= minerals (if (or active-rebound-3rd? protoss-peaceful-3rd-nexus-priority-now?)
                                              (if active-rebound-3rd? protoss-rebound-min-floor 250) 275)) ; physics: 3rd Nexus escrow floor
                             (and protoss-pvz-peaceful-3rd-nexus-due? (>= frame 7392) (>= workers 40) (>= minerals 150)))) ; pro-data: 5:30 40w PvZ 3rd Nexus
                    (and protoss-3rd-nexus-oversat-urgent? (or (>= minerals 125) (> ws-depleting-bases 0)))
                    (and protoss-l86-late-nexus-due?
                         (or (>= minerals 250) (> ws-depleting-bases 0) (and (>= gas 500) (< minerals 250))))
                    (can-fund-within-frames?
                     minerals gas (priority-candidate-min-cost c) (priority-candidate-gas-cost c)
                     mineral-harvesters gas-harvesters workers ready-bldg-counts race
                     #:frames (if (>= workers (* 16 active-bases)) 224 90)))
                (or slice15-base-loss-expand-now?
                    midgame-1base-natural-due?
                    terran-1base-past-315-nat-cc-due?
                    zerg-late-low-min-high-gas-3rd-hatch-due?
                    (and (or (not ws-natural-blocked?) (eq? race 'Zerg) (>= minerals 350))
                         (or blk0 is-bo-goal? is-repaired? natural-exp-window? terran-1base-nat-cc-lock? overdue-1base-expand? step-post-t3-tech-expand-due? protoss-3rd-nexus-due? protoss-3rd-nexus-pro-boost-now? protoss-3rd-nexus-oversat-urgent? protoss-4th-nexus-ready? protoss-l86-late-nexus-due? zerg-3rd-hatch-pro-due? zerg-4th-hatch-pro-due? zerg-5th-6th-hatch-anti-turtle-due? terran-3rd-cc-due? terran-4th-cc-due? terran-contained-breakout-cc? depletion-or-mirror-exp? high-bank-exp?)
                         (or terran-contained-breakout-cc? terran-3rd-cc-due? terran-4th-cc-due? pvp-nat-escrow-committed? (not under-attack?))
                         (or natural-exp-window? terran-1base-nat-cc-lock? step-post-t3-tech-expand-due? zerg-3rd-hatch-pro-due? zerg-4th-hatch-pro-due? zerg-5th-6th-hatch-anti-turtle-due? terran-3rd-cc-due? terran-4th-cc-due? protoss-3rd-nexus-pro-boost-now? protoss-3rd-nexus-oversat-urgent? protoss-l86-late-nexus-due? light-expand-threat-ok?)
                         (not premature-3rd-base-starving-army?)
                         (or overdue-1base-expand?
                             terran-1base-nat-cc-lock?
                             step-post-t3-tech-expand-due?
                             terran-contained-breakout-cc?
                             terran-3rd-cc-due?
                             terran-4th-cc-due?
                             zerg-4th-hatch-pro-due?
                             zerg-5th-6th-hatch-anti-turtle-due?
                             protoss-3rd-nexus-pro-boost-now?
                             protoss-3rd-nexus-oversat-urgent?
                             protoss-l86-late-nexus-due?
                             (>= workers (if (eq? race 'Zerg) 14 16)))
                         has-mineral-income?)))))
         (define exp-u
           (cond
             [zero-townhall-rebuild-due? (max 2500.0 plan-weight u0)]
             [zerg-late-low-min-high-gas-3rd-hatch-due? (max 1280.0 plan-weight u0)]
             [(and (or exp-in-backoff? terran-1base-cc-lock-broken?) (not exp-affordable-now?)) (min u0 20.0)]
             [mid-rush-no-expand? (min u0 45.0)]
             [midgame-1base-natural-due? (max 910.0 plan-weight u0)]
             [terran-1base-past-315-nat-cc-due? (max 835.0 plan-weight u0)]
             [(and (not terran-contained-breakout-cc?)
                   (not terran-3rd-cc-due?)
                   (not terran-4th-cc-due?)
                   (not slice15-base-loss-expand-now?)
                   (not pvp-nat-escrow-committed?)
                   (or under-attack?
                       terran-early-rush-hold?
                       zerg-4base-hatch-capped?
                       protoss-5th-plus-nexus-capped?
                       zerg-midgame-floor-defer-hatch4?
                       (and (not natural-exp-window?) (not terran-1base-nat-cc-lock?) (not step-post-t3-tech-expand-due?) (not zerg-3rd-hatch-pro-due?) (not zerg-4th-hatch-pro-due?) (not zerg-5th-6th-hatch-anti-turtle-due?) (not protoss-3rd-nexus-pro-boost-now?) (not protoss-3rd-nexus-oversat-urgent?) (not protoss-l86-late-nexus-due?) (not light-expand-threat-ok?))
                       premature-3rd-base-starving-army?
                       (and ws-natural-blocked? (not (eq? race 'Zerg)) (< minerals 350))))
              (min u0 45.0)]
             [terran-1base-nat-cc-lock? (max 625.0 plan-weight u0)]
             [is-repaired? (max 520.0 u0)]
             [nat-exp-yield-to-open-worker-slot? 477.0]
             [early-nat-exp-window?
              (max (if (and pvp-early-nat-nexus-due? (>= frame 3360)) 740.0 620.0) ; pro-data: 2:30 PvP peaceful nat urgency
                   plan-weight u0)]
             [step-post-t3-tech-expand-due? (max 565.0 plan-weight u0)]
             [mid-nat-exp-window?
              (max (if (and pvp-early-nat-nexus-due? (>= frame 3360)) 740.0 560.0) ; pro-data: 2:30+ PvP peaceful nat urgency
                   plan-weight u0)]
             [zerg-3rd-hatch-pro-due? (max zerg-3rd-hatch-pro-u plan-weight u0)]
             [zerg-4th-hatch-pro-due? (max 595.0 plan-weight u0)]
             [zerg-5th-6th-hatch-anti-turtle-due?
              (max (if (or (> ws-depleting-bases 0) (and (>= gas 500) (< minerals 250))) 650.0 600.0)
                   plan-weight u0)]
             [terran-3rd-cc-due?
              (if terran-2base-rax3-before-3rd-cc?
                  535.0
                  (max (cond
                         [terran-3rd-cc-mined-out-air-rescue? 960.0]
                         [terran-3rd-cc-urgent-rescue-now? 920.0]
                         [terran-tvt-3rd-cc-priority-now? 675.0]
                         [terran-tvp-3rd-cc-priority-now? 615.0]
                         [(and active-rebound-3rd? (not terran-peaceful-5m-scv-first?) (or (tb? 'starport) (< gas 75) (>= minerals 400))) 615.0] ; physics: 1-1-1 Starport done or not gas-ready
                         [(< frame (SC2-SECONDS->FRAMES 390.0)) 560.0] ; pro-data: pre-6:30 3rd CC urgency
                         [else 620.0])
                       plan-weight u0))]
             [terran-4th-cc-due?
              (max (if (or (>= workers 58) (> ws-depleting-bases 0) (>= gas 500) (>= frame 12096)) 915.0 705.0)
                   plan-weight u0)]
             [protoss-3rd-nexus-oversat-urgent? (max 970.0 plan-weight u0)]
             [protoss-3rd-nexus-pro-due?
              (max (cond
                     [(and protoss-peaceful-3rd-nexus-priority-now?
                           (or (>= minerals 250)
                               (and protoss-pvz-peaceful-3rd-nexus-due?
                                    (>= frame (SC2-SECONDS->FRAMES 330.0))
                                    (>= workers 40)
                                    (>= minerals 150)))
                           (or (>= (u# 'immortal) 1) (>= (u# 'colossus) 1)))
                      630.0]
                     [(and active-rebound-3rd? (not protoss-3rd-nexus-yields-to-robo?)) 605.0]
                     [protoss-peaceful-3rd-nexus-priority-now? 595.0]
                     [(and protoss-3rd-nexus-pro-boost-now? (>= minerals 400)) 587.0] ; physics: Nexus cost 400M
                     [else 555.0])
                   plan-weight u0)]
             [protoss-6th-nexus-due?
              (max (if (or (>= ws-depleting-bases 2) (and (>= gas 500) (< minerals 250))) 675.0 615.0)
                   plan-weight u0)]
             [protoss-5th-nexus-due?
              (max (if (or (>= ws-depleting-bases 1) (and (>= gas 500) (< minerals 250))) 665.0 610.0)
                   plan-weight u0)]
             [protoss-4th-nexus-anti-turtle-due?
              (max (if (or (> ws-depleting-bases 0) (and (>= gas 500) (< minerals 250))) 660.0 605.0)
                   plan-weight u0)]
             [slice15-base-loss-expand-now? (max 492.0 plan-weight u0)]
             [natural-exp-window? (max 484.0 plan-weight u0)]
             [terran-contained-breakout-cc? (max 484.0 plan-weight u0)]
             [(and depletion-or-mirror-exp? exp-ok?) (max 484.0 plan-weight u0)]
             [(and high-bank-exp? exp-ok?) (max 484.0 plan-weight u0)]
             [overdue-1base-expand? (max 490.0 plan-weight u0)]
             [protoss-4th-nexus-ready?
              (max (if (and (>= minerals 400)
                            (>= workers 60)
                            (>= (tb# 'gateway) 8)
                            (not protoss-anti-tempest-pvp-due?))
                       600.0
                       (if (>= (tb# 'gateway) 8)
                           540.0
                           (if (or (>= workers 58) (>= minerals 380)) 525.0 495.0)))
                   plan-weight u0)]
             [protoss-3rd-nexus-due? (max (if (or (>= workers 40) (>= minerals 240)) 495.0 484.0) plan-weight u0)]
             [(and is-bo-goal? exp-ok? (>= workers (* 18 active-bases))) (max plan-weight 484.0 u0)]
             [(and is-bo-goal? exp-ok?) (max plan-weight 465.0 u0)]
             [exp-ok? (max 210.0 u0)]
             [else u0]))
         ;; Fold Pass-2 expansion crisis/proxy/rush deferrals & min-floor escrow guards into Pass 1.
         (define exp-early-defer-cap
           (and (not zero-townhall-rebuild-due?)
                (not pvp-nat-escrow-committed?)
                (or (regime-defer-cap-t1a nsym #:include-viking-ratio? #f)
                    (and (zerg-cap-air-defer-gas-drain-sym? nsym) 380.0)
                    (and zvz-hatchery-nonblocking-now? (eq? nsym 'hatchery) 450.0)
                    (regime-defer-cap-t1b nsym #:include-home-crisis? #f #:include-rh-zealot? #f))))
         (define exp-mid-defer-cap
           (cond
             [(or zero-townhall-rebuild-due?
                  pvp-nat-escrow-committed?
                  midgame-1base-natural-due?
                  terran-1base-past-315-nat-cc-due?)
              #f]
             [(zerg-2base-3rd-hatch-deferred-sym? nsym) 150.0]
             [zerg-late-low-min-high-gas-3rd-hatch-due? #f]
             [(regime-early-rush-defer-cap nsym #:include-2base-3rd? #f) => values]
             [(home-crisis-suppressed-tech-or-exp-sym? nsym) 240.0]
             [(and early-rush-override-active? (<= total-townhalls-incl-pending 1) (not pvp-nat-escrow-committed?)) 250.0]
             [else #f]))
         (define exp-defer-cap (or exp-early-defer-cap exp-mid-defer-cap))
         (define exp-u-final
           (cond
             [zero-townhall-rebuild-due? (max exp-u 2500.0)]
             [exp-defer-cap (min exp-u exp-defer-cap)]
             [(and midgame-1base-natural-due? (eq? nsym race-expand-sym)) (max exp-u 910.0)]
             [(and terran-1base-past-315-nat-cc-due? (eq? nsym 'command-center)) (max exp-u 835.0)]
             [(and zerg-late-low-min-high-gas-3rd-hatch-due? (eq? nsym 'hatchery)) (max exp-u 1280.0)]
             [(and terran-1base-nat-cc-lock? (eq? nsym 'command-center)) (max exp-u 625.0)]
             [(and protoss-3rd-nexus-oversat-urgent? (eq? nsym 'nexus)) (max exp-u 970.0)]
             [(and (eq? prev-escrow-active-id nsym) exp-affordable-now? exp-ok?
                   (not under-attack?) (not under-early-rush-crisis?) (not rebound-3rd-yields-to-core-tech?))
              (max exp-u 965.0)]
             [else exp-u]))
         (define exp-blk-final?
           (cond
             [zero-townhall-rebuild-due? #t]
             [(or supply-preempt-now? in-backoff? exp-defer-cap) #f]
             [(and zerg-late-low-min-high-gas-3rd-hatch-due? (eq? nsym 'hatchery)) #t]
             [(and midgame-1base-natural-due? (eq? nsym race-expand-sym) (cand-can-escrow? sym)) #t]
             [(and terran-1base-past-315-nat-cc-due? (eq? nsym 'command-center) (cand-can-escrow? sym)) #t]
             [(and terran-1base-nat-cc-lock? (eq? nsym 'command-center) (cand-can-escrow? sym)) #t]
             [(and zerg-3rd-hatch-pro-due?
                   (not zerg-late-low-min-high-gas-3rd-hatch-due?)
                   (eq? nsym 'hatchery)
                   (or (not zerg-3rd-hatch-rw-ready-or-early?)
                       (< minerals (if (or active-rebound-3rd? zerg-zvp-peaceful-3rd-hatch-ready?) 180 185))))
              #f]
             [(and (eq? race 'Protoss)
                   (= active-bases 2)
                   (= total-townhalls-incl-pending 2)
                   (not protoss-3rd-nexus-oversat-urgent?)
                   (eq? nsym 'nexus)
                   (or (and protoss-3rd-nexus-pro-due? protoss-3rd-nexus-yields-to-robo?)
                       (< minerals (cond
                                     [(and protoss-pvz-peaceful-3rd-nexus-due?
                                           (>= frame (SC2-SECONDS->FRAMES 330.0))
                                           (>= workers 40)) 150] ; pro-data: 2-base PvZ 3rd Nexus at 40w/5:30
                                     [active-rebound-3rd? protoss-rebound-min-floor]
                                     [protoss-peaceful-3rd-nexus-priority-now? 250]
                                     [else 275]))))
              #f]
             [(and terran-3rd-cc-due? (eq? nsym 'command-center)
                   (or (< minerals terran-3rd-cc-min-floor)
                       terran-2base-rax3-before-3rd-cc?)) #f]
             [(and terran-4th-cc-due? (eq? nsym 'command-center) (< minerals terran-4th-cc-min-floor)) #f]
             [(and step-post-t3-tech-expand-due?
                   (eq? nsym race-expand-sym)
                   (>= minerals (if (eq? race 'Zerg) 150 200))
                   (not protoss-midgame-colossus-due?)
                   (not protoss-robo-immortal-due?))
              #t]
             [(and (or early-nat-exp-window? mid-nat-exp-window?) (eq? nsym race-expand-sym)) #t]
             [else exp-ok?]))
         (values exp-u-final exp-blk-final?)]

        [else
         (define worker-sat-thresh
            (if (hash? open-facility-slots)
                (* 21 active-bases)
                (* 16 active-bases)))
         (define cur-queens step-cur-queens)
         (define max-queens desired-queens)
         (define queen-defer-for-first-lings? (and (eq? sym 'queen) step-queen-defer-for-first-lings?))
         (define queen-sat-cap
           (if (and (not (or zvp-stargate-threat? enemy-cap-air? early-aggro?))
                    (< workers (if (>= active-bases 2) 18 14)))
               active-bases
               max-queens))
         (define inject-queen-boost?
           (and (eq? sym 'queen)
                (not queen-defer-for-first-lings?)
                (< cur-queens queen-sat-cap)
                (rb? 'spawning-pool)))
         (define proactive-overseer-boost?
           (and (eq? sym 'overseer)
                (not zerg-tight-supply-block-preempt?)
                has-lair-or-hive-ready?
                (> (morph-source-unit-count unit-counts 'overlord) 0)
                (or enemy-cloaked-threat-active?
                    (and (not under-attack?) (<= enemy-threat-supply army-supply)))
                (< (u# 'overseer)
                   (if (or enemy-cloaked-threat-active? zerg-zvt-banshee-aa-rush?)
                       (min 2 (max 1 desired-overseer-cnt))
                       1))))
         (define overseer-nonblocking-now?
           (and (eq? sym 'overseer)
                (or zerg-tight-supply-block-preempt?
                    (and (not (emergency-cloak-det-boost-info 'overseer))
                         (or (not has-lair-or-hive-ready?)
                             (>= (u# 'overseer) 1)
                             (and (not enemy-cloaked-threat-active?)
                                  (not l86-zerg-turtle-overseer-due?)
                                  (or under-attack? (> enemy-threat-supply 0)))
                             (and zerg-cloaked-air-crisis?
                                  (= (tb# 'hydralisk-den) 0)
                                  (= (tb# 'spire) 0)
                                  (>= (tb# 'spore-crawler) 1)))))))
         (define observer-nonblocking-now?
           (and (eq? sym 'observer) (not (emergency-cloak-det-boost-info 'observer)) (>= (u# 'observer) 1)))
         (define protoss-forge-nonblocking-now?
           (and (eq? race 'Protoss)
                (eq? nsym 'forge)
                (not (emergency-cloak-det-boost-info 'forge))
                (or (>= (tb# 'forge) 1)
                    (and (not enemy-cloaked-threat-active?)
                         (or under-attack? (> enemy-threat-supply 0))))))
         (define protoss-stargate-nonblocking-now? (protoss-stargate-nonblk? nsym))
         (define static-det-repeat-nonblocking? (static-det-repeat-nonblk? nsym))
         (define emergency-rush-root-boost?
           (and (or (and under-early-rush-crisis?
                         (not root-combat-facility-ready?)
                         (memq sym '(spawning-pool barracks gateway supply-depot pylon))
                         (or (memq sym '(supply-depot pylon)) (= (tb# sym) 0))
                         (memq sym emergency-rush-syms))
                    (and under-early-rush-crisis?
                         (eq? race 'Protoss)
                         (not pvz-early-ling-zealot-pump?)
                         (not (and early-worker-rush-active? (< (u# 'zealot) 2)))
                         root-combat-facility-ready?
                         (eq? sym 'cybernetics-core)
                         (= (tb# 'cybernetics-core) 0))
                    (and (or under-early-rush-crisis? under-attack? (> enemy-threat-supply 0))
                         (eq? race 'Zerg)
                         (>= workers 2)
                         (eq? sym 'spawning-pool)
                         (= (tb# 'spawning-pool) 0)))))
         (define emergency-rush-def-boost?
           (and under-early-rush-crisis?
                root-combat-facility-ready?
                (memq sym emergency-rush-syms)))
         (define protoss-aa-air-unit-boost?
           (and protoss-aa-priority-active?
                (or (>= enemy-air-combat-cnt 3) enemy-heavy-cap-air?
                    protoss-anti-tempest-pvp-due?
                    protoss-cloaked-air-crisis? protoss-confirmed-banshee-or-sptl?)
                (rb? 'stargate)
                (or (not (hash? open-facility-slots)) (> open-stargate-slots 0))
                (not (and protoss-anti-tempest-vr-capped?
                          (eq? protoss-aa-air-unit-sym 'void-ray)))
                (eq? nsym protoss-aa-air-unit-sym)))
         (define protoss-suppress-phoenix-vs-cap-air?
           (and (eq? race 'Protoss)
                (or enemy-heavy-cap-air? protoss-phoenix-capped?)
                (eq? nsym 'phoenix)))
         (define protoss-aa-heavy-escrow-unblocked? (protoss-aa-heavy-escrow-unblk? nsym))
         (define protoss-aa-defer-ground-only?
           (and protoss-aa-priority-active?
                (let ([s nsym])
                  (or (and (eq? s 'warp-prism) protoss-warp-prism-heavy-air-crisis?)
                      (and (eq? s 'immortal)
                           (not protoss-phoenix-closure-needed?)
                           (not protoss-heavy-armored-ground-immortal-needed?)
                           (or enemy-air-dominant? protoss-cloaked-air-crisis?))
                      (and (eq? s 'zealot)
                           (not protoss-phoenix-closure-needed?)
                           (not protoss-pvt-midgame-chargelot-due?)
                           (or enemy-air-dominant?
                               protoss-cloaked-air-crisis?
                               (not (and (not has-gas-income?) (>= minerals 400))))))))) ; physics: surplus minerals without gas income
         (define zerg-cloak-air-aa-unit-boost?
           (and zerg-cloak-air-aa-unit-due?
                (eq? nsym zerg-cloak-air-aa-unit-sym)))
         (define zerg-anti-tank-ling-demote?
           (and zerg-anti-tank-comp-due?
                (eq? nsym 'zergling)
                zerg-has-ready-gas-combat-tech?
                (>= gas 50)
                (>= (u# 'zergling) 6)))
         (define zerg-midgame-floor-unit-u
           (and zerg-midgame-army-floor-due?
                (case nsym
                  [(hydralisk)
                   (and (rb? 'hydralisk-den) (>= gas 50) 518.0)]
                  [(baneling)
                   (and (rb? 'baneling-nest) (>= (u# 'zergling) 2) (>= gas 25) 516.0)]
                  [(roach)
                   (and (rb? 'roach-warren) (>= gas 25) 515.0)]
                  [else #f])))
         (define terran-depot2-suppress-rax2?
           (and terran-suppress-rax2-before-depot2? (eq? nsym 'barracks) (>= (tb# 'barracks) 1)))
         (define terran-air-nonblocking?
           (and (eq? race 'Terran)
                (let ([s nsym])
                  (or (and (memq s '(liberator viking-fighter))
                           (or (and (hash? open-facility-slots) (<= open-starport-slots 0))
                               (and (not enemy-cap-air?)
                                    (not (and (eq? s 'viking-fighter) enemy-air-dominated-now?))
                                    (not (and (eq? s 'viking-fighter) l85-tvp-proxy-viking-due?))
                                    (not (and (eq? s 'viking-fighter) terran-tvp-anti-colossus-viking-due? (>= gas 50)))
                                    (not (and (eq? s 'viking-fighter) terran-tvt-viking-control-due? (>= gas 75)))
                                    (not (and (eq? s 'viking-fighter)
                                              terran-det-viking-due?
                                              terran-enemy-banshee-starport-tl?
                                              (< (u# 'viking-fighter) 4)
                                              (>= gas 25)))
                                    (or (< workers 44)
                                        (< gas 75)
                                        (and (>= minerals 400)
                                             (not (and (eq? s 'viking-fighter) terran-det-viking-due?)))))))
                      (and (eq? s 'starport)
                           (>= (tb# 'starport) 1)
                           (not terran-air-dom-starport-scale-due?)
                           (or (< minerals 200) (< gas 100) (< workers 44)))))))
         (define zerg-hydra-nonblocking-for-roach?
           (and (eq? race 'Zerg)
                (or (rb? 'roach-warren) (rb? 'baneling-nest))
                (not enemy-cap-air?)
                (not enemy-air-dominated-now?)
                (not zerg-stargate-mass-air-active?)
                (not zerg-mass-air-aa-tech-due?)
                (not zerg-mass-air-hydra-due?)
                (not (and zerg-zvz-midgame-hydraden-due?
                          (eq? nsym 'hydralisk-den)))
                (let ([s nsym])
                  (or (and (eq? s 'hydralisk)
                           (or (not (hash? open-facility-slots))
                               (>= open-larva-cnt 3)
                               (not (or eff-req-aa? zerg-cloaked-air-crisis?))))
                      (and (eq? s 'ravager)
                           (< gas 75)
                           (>= open-larva-cnt 3))
                      (and (eq? s 'hydralisk-den)
                           (not zerg-cloaked-air-crisis?)
                           (or (not (hash? open-facility-slots))
                               (>= open-larva-cnt 3)
                               under-attack?
                               (> enemy-threat-supply 0)
                               (< army-supply 28)))))))
         (define terran-3rd-cc-cap-cyclone-viking?
           (or (and terran-need-3rd-cc-over-tech-air?
                    (memq nsym '(cyclone viking-fighter))
                    (not (and (eq? nsym 'viking-fighter)
                              terran-tvp-anti-colossus-viking-due?)))
               (and (or terran-3rd-cc-urgent-rescue-now?
                        (and terran-3rd-cc-due? (>= frame (SC2-SECONDS->FRAMES 360.0)))
                        terran-4th-cc-due?)
                    (< minerals 400)
                    (or (and (eq? nsym 'ghost-academy)
                             (not terran-anti-ht-archon-ghost-academy-due?))
                        (memq nsym '(armory fusion-core terran-infantry-armor-1))
                        (and (eq? nsym 'engineering-bay)
                             (not terran-cloaked-det-crisis?))))))
         (define protoss-gas-rich-zealot-suppress?
           (and protoss-gas-rich-suppress-zealot?
                (eq? nsym 'zealot)
                (< minerals 225))) ; physics: Stalker(125M) + Zealot(100M) mineral floor
         (define terran-factory-gas-protect-item?
           (and terran-factory-gas-protect?
                (let ([s nsym])
                  (or (and (memq s '(barracks-techlab barracks-reactor))
                           (not (and terran-ling-flood-rax-reactor-due? (eq? s 'barracks-reactor)))
                           (< gas 125)) ; physics: Factory(100G) + addon(25G)
                      (eq? s 'concussive-shells)
                      (eq? s 'marauder)
                      (and (eq? s 'reaper) (or (>= (u# 'reaper) 1) (>= frame (SC2-SECONDS->FRAMES 98.2))))))))
         (define terran-factory-deferred-item?
           (and terran-first-factory-gas-ready?
                (let ([s nsym])
                  (or (and (eq? s 'barracks) (>= (tb# 'barracks) 1))
                      (and (eq? s 'bunker) (>= (tb# 'bunker) 1))
                      (and (eq? s 'engineering-bay) (not eff-req-det?))
                      (eq? s 'marauder)
                      (and (memq s '(reaper barracks-techlab barracks-reactor))
                           (not (and terran-ling-flood-rax-reactor-due? (eq? s 'barracks-reactor)))
                           (or (< gas 150) (< minerals 200)))))))
         (define zerg-defer-pit-dropper-for-army?
           (and (eq? race 'Zerg)
                (< army-supply 60)
                (memq nsym '(infestation-pit overlord-transport))
                (not (and (eq? nsym 'infestation-pit)
                          (or zerg-cap-air-6corruptor-tech-due?
                              (and zerg-t3-siege-tech-active?
                                   (or enemy-turtle-mech?
                                       (>= enemy-turtle-tank-cnt 4)
                                       (>= army-supply 36)))))))) ; pro-data: ZvT anti-tank Hive unlock at >=4 Tanks or 36 army supply
         (define pvz-ling-suppress-tech?
           (and pvz-early-ling-zealot-pump?
                (or (eq? nsym 'assimilator)
                    (and (eq? nsym 'cybernetics-core) (not pvz-ling-allow-cyber-now?)))))
         (define zerg-gas-combat-over-ling?
           (and (eq? race 'Zerg)
                (>= gas 25)
                (not under-early-rush-crisis?)
                (step-prereqs-ready? sym)
                (>= gas (priority-candidate-gas-cost c))
                (case nsym
                  [(corruptor) (and (not zerg-corruptor-capped?)
                                    (or eff-req-aa? enemy-cap-air? keep-spire-aa?))]
                  [(hydralisk) #t]
                  [(ravager) (>= (u# 'roach) 1)]
                  [(roach) (not (and opp-cap-air-override? (or (rb? 'spire) (rb? 'hydralisk-den))))]
                  [(baneling) (and (not opp-cap-air-override?) (>= (u# 'zergling) 4))]
                  [else #f])))
         (define zerg-gas-combat-above-drones?
           (or (not need-worker-saturation?)
               under-attack?
               (> enemy-threat-supply 0)
               (not zerg-army-step-ok?)
               (>= minerals 300) ; governor-param: spend surplus minerals into gas army
               (>= gas 150))) ; governor-param: spend surplus gas into gas army
         (define terran-rush-defer-item?
           (and terran-early-rush-hold?
                (not (early-proxy-marauder-boost-info nsym))
                (not (early-ling-rush-boost-info nsym))
                (not (and (or terran-rush-survival-rax-reactor-due? terran-ling-flood-rax-reactor-due?)
                          (eq? nsym 'barracks-reactor)))
                (let ([s nsym])
                  (or (memq s '(factory barracks-reactor barracks-techlab))
                      (and (eq? s 'bunker) (or (>= (tb# 'bunker) 1) (< (u# 'marine) 2)))))))
         (define gas-unlock-tech-boost?
           (and (hash? open-facility-slots)
                (not under-attack?)
                (<= enemy-threat-supply 0)
                (>= gas 80) ; physics: 80G near-ready tech unlock floor
                (or (and (eq? sym 'roach-warren)
                         (= (tb# 'roach-warren) 0)
                         (rb? 'spawning-pool)
                         (or (>= workers 22) ; pro-data: matchup worker milestone for Roach Warren
                             (eq? enemy-race 'Zerg)
                             (>= gas 150))) ; physics: surplus gas bank override
                    (and (eq? sym 'lair)
                         (>= gas 100) ; physics: Lair 100G cost
                         (= (tb# 'lair) 0)
                         (= (tb# 'hive) 0)
                         (tb? 'roach-warren))
                    (and (eq? sym 'cybernetics-core) (= (tb# 'cybernetics-core) 0) (> (ready-gw#) 0))
                    (and (eq? sym 'robotics-facility)
                         (>= gas 100)
                         (= (tb# 'robotics-facility) 0)
                         (rb? 'cybernetics-core))
                    (and (eq? sym 'factory)
                         (>= gas 100)
                         (= (tb# 'factory) 0)
                         (rb? 'barracks))
                    (and (eq? sym 'starport)
                         (>= gas 100)
                         (= (tb# 'starport) 0)
                         (rb? 'factory)))))
         (define is-combat-unit-cand?
           (or (eq? cat 'combat-unit)
               (and (eq? cat 'counter-tech)
                    (pair? act)
                    (memq (car act) '(train morph)))))
         (define static-roi-bias
           (if is-combat-unit-cand?
               (let ([gc (priority-candidate-gas-cost c)]
                     [mc (priority-candidate-min-cost c)])
                 (if (> gc 0)
                     (+ (if (eq? cat 'combat-unit) 14.0 0.0)
                        (min 16.0 (+ (* 0.025 (exact->inexact mc))
                                     (* 0.075 (exact->inexact gc)))))
                     0.0))
               0.0))
         (define sit-w (if is-combat-unit-cand? (situational-unit-weight sit-weights nsym 1.0) 1.0))
         (define sit-penalty (and is-combat-unit-cand? (hash-ref sit-penalties nsym #f)))
         (define sit-suppressed? (and is-combat-unit-cand? (not (not (memq nsym sit-suppressed-units)))))
         (define sit-recommended? (and is-combat-unit-cand? (not (not (memq nsym sit-recommended-units)))))
         (define sit-cap-val (and is-combat-unit-cand? (hash-ref sit-unit-caps nsym #f)))
         (define sit-over-cap?
           (and is-combat-unit-cand? (exact-integer? sit-cap-val) (>= (u# nsym) sit-cap-val)))
         (define mineral-only-gas-locked?
           (and (hash? open-facility-slots)
                (eq? cat 'combat-unit)
                (memq sym '(zergling marine zealot hellion))
                (not (and (eq? sym 'zergling) zerg-unwalled-speedling-punish-due?))
                (not (and min-overflow-gas-wait?
                          (memq sym '(zealot marine zergling))))
                (not under-attack?)
                (<= enemy-threat-supply 0)
                (>= gas 80)
                (>= army-supply 4)))
         (define effective-bo-goal?
           (and is-bo-goal?
                (not mineral-only-gas-locked?)
                (not queen-defer-for-first-lings?)))
         (define colossus-unlock-needed?
           (and (eq? race 'Protoss)
                (eq? sym 'colossus)
                (= (u# 'colossus) 0)
                (rb? 'robotics-bay)
                (not (step-already-satisfied? 'extended-thermal-lance))))
         (define pvt-robo-bay-boost?
           (and (eq? sym 'robotics-bay)
                protoss-2base-robo-bay-timing-ok?
                (not protoss-defer-forge-robobay?)
                (not protoss-robo-bay-unsafe-defer?)
                (not protoss-aa-heavy-escrow-unblocked?)
                (not (and protoss-peaceful-3rd-nexus-priority-now?
                          (or (< gas 150)
                              (and (>= minerals 250)
                                   (>= (u# 'immortal) 1)))
                          (not protoss-enemy-heavy-bio?)
                          (not protoss-mandatory-splash-due?)))
                (pvt-immortal-robo-bay-due? race enemy-race effective-phase-supply
                                            ready-bldg-counts total-bldg-counts unit-counts)))
         (define combat-escrow-ok?
           (and (not (and mineral-only-gas-locked? (>= army-supply 4)))
                (or (not (eq? cat 'combat-unit))
                    effective-bo-goal?
                    (and (eq? nsym 'adept) protoss-unwalled-adept-punish-due?)
                    (and (eq? nsym 'zergling) zerg-unwalled-speedling-punish-due?)
                    colossus-unlock-needed?
                    under-attack?
                    (> enemy-threat-supply 0)
                    belief-army-deficit?
                    (and (>= frame 1800) (< army-supply 6))
                    (>= workers (min target-workers worker-sat-thresh)))))
         (define queen-escrow-ok?
           (and (not queen-defer-for-first-lings?)
                (not (and (eq? sym 'queen) queen-non-blocking-now?))
                (or (not (eq? sym 'queen))
                    (< cur-queens max-queens))
                (or (not (hash? open-facility-slots))
                    (not (eq? sym 'queen))
                    inject-queen-boost?
                    effective-bo-goal?
                    eff-req-aa?
                    keep-spire-aa?
                    enemy-cap-air?)))
         (define answers-aa-or-det?
           (or (is-aa-or-detection-answer?
                sym
                (or aa-effective? (and (eq? race 'Protoss) enemy-cap-air?))
                eff-req-det?)
               (and (eq? race 'Zerg)
                    zerg-cap-air-6corruptor-tech-due?
                    (memq nsym '(zerg-flyer-armor-1 zerg-flyer-armor-2 infestation-pit hive viper)))
               (and (eq? race 'Protoss)
                    (or enemy-cap-air? protoss-cap-air-tech-active?)
                    (memq nsym '(stargate fleet-beacon blink void-ray tempest)))
               (and (eq? race 'Terran)
                    (or (and tvp-cannon-contain?
                             (memq nsym '(factory factory-techlab siege-tank concussive-shells)))
                        (and (memq nsym '(ghost ghost-academy))
                             terran-need-ghost?
                             (not (and (eq? nsym 'ghost-academy)
                                       terran-block-premature-ghost-academy?)))
                        (and (eq? nsym 'liberator) terran-need-lib?)
                        (and (memq nsym '(starport starport-reactor viking-fighter))
                             (or enemy-cap-air? enemy-air-dominated-now?))
                        (and (eq? nsym 'armory) enemy-cap-air? (or enemy-cap-air-ground-aa? (tb? 'factory-techlab)))
                        (and (eq? nsym 'terran-ship-weapons-1)
                             ship-weap-due?)
                        (and (eq? nsym 'thor) enemy-cap-air?)))
               proactive-overseer-boost?
               emergency-rush-root-boost?
               emergency-rush-def-boost?))
         (define first-robo-under-attack-ok?
           (and (eq? sym 'robotics-facility)
                (= (tb# 'robotics-facility) 0)
                (rb? 'cybernetics-core)
                (>= workers 20)))
         (define tech-under-attack-escrow-ok?
           (or (not (hash? open-facility-slots))
               (and (not under-attack?) (<= enemy-threat-supply 0))
               (eq? cat 'combat-unit)
               (eq? cat 'supply)
               is-repaired?
               answers-aa-or-det?
               (and protoss-aa-priority-active? (eq? nsym 'stalker))
               (and protoss-aa-stargate-due? (eq? nsym 'stargate))
               protoss-aa-air-unit-boost?
               (and zerg-cloak-air-spore-due? (eq? nsym 'spore-crawler))
               zerg-cloak-air-aa-unit-boost?
               (and zerg-cloak-air-queen-due? (eq? nsym 'queen))
               (and terran-det-turret-due? (eq? nsym 'missile-turret))
               (and terran-det-viking-due? (eq? nsym 'viking-fighter))
               (and terran-air-dom-viking-due? (eq? nsym 'viking-fighter))
               (and terran-air-dom-starport-scale-due? (eq? nsym 'starport))
               (and terran-air-dom-marine-due? (eq? nsym 'marine))
               (and zerg-air-dom-corruptor-due? (eq? nsym 'corruptor))
               (and zerg-air-dom-hydra-due? (eq? nsym 'hydralisk))
               (and protoss-air-dom-stalker-due? (eq? nsym 'stalker))
               (and protoss-air-dom-phoenix-due? (eq? nsym 'phoenix))
               (and zerg-anti-bio-baneling-nest-due? (eq? nsym 'baneling-nest))
               (and zerg-anti-bio-baneling-due? (eq? nsym 'baneling))
               (and protoss-det-cannon-due? (eq? nsym 'photon-cannon))
               (and terran-first-starport-due? (eq? nsym 'starport))
               (and protoss-pvt-anti-bio-lance-due? (eq? nsym 'extended-thermal-lance))
               (and terran-interference-matrix-due? (eq? nsym 'interference-matrix))
               (and terran-fast-stimpack-due? (eq? nsym 'stimpack))
               (and protoss-pvt-2nd-robo-due? (eq? nsym 'robotics-facility))
               (and terran-overdue-first-factory-unlock? (eq? nsym 'factory))
               (and protoss-pvp-twilight-for-blink-due? (eq? nsym 'twilight-council))
               (and protoss-pvp-blink-priority-due? (eq? nsym 'blink))
               (and protoss-pvp-forge-for-w1-due? (eq? nsym 'forge))
               (and protoss-pvp-weapons1-priority-due? (eq? nsym 'protoss-ground-weapons-1))
               (and protoss-mandatory-templar-archive-due? (eq? nsym 'templar-archive))
               (and protoss-midgame-disruptor-due? (eq? nsym 'disruptor))
               (and terran-ling-flood-fac-reactor-due? (eq? nsym 'factory-reactor))
               (and terran-ling-flood-rax-reactor-due? (eq? nsym 'barracks-reactor))
               (and zerg-zvz-ling-flood-bn-allowed? (eq? nsym 'baneling-nest))
               (and zerg-t3-siege-tech-active?
                    (memq nsym '(infestation-pit hive spire greater-spire)))
               first-robo-under-attack-ok?))
         (define secondary-starving-primary-slots?
           (and (hash? open-facility-slots)
                (eq? cat 'combat-unit)
                (not (and protoss-pvz-mass-roach-immortal-due? (eq? nsym 'immortal)))
                (not (and terran-tvt-tank4-lock-due? (eq? nsym 'siege-tank)))
                (memq (and node (sc2-tech-node-producer-slot node))
                      '(robotics-facility stargate factory starport))
                (< army-supply 16)
                (>= (+ (hash-ref open-facility-slots 'gateway 0)
                       (hash-ref open-facility-slots 'warp-gate 0)
                       (hash-ref open-facility-slots 'barracks 0))
                    2)
                (< minerals (- (priority-candidate-min-cost c) 75))))
         ;; Never let an additional Gateway/Barracks (`150M`) escrow-block or outrank combat units
         ;; while existing Gateways/WarpGates/Barracks ALREADY have open slots and bank cannot fund both (#5129550)!
         (define scaling-fac-starving-open-slots?
           (and (hash? open-facility-slots)
                (not early-ling-rush-defense-active?)
                (or (and (eq? sym 'gateway)
                         (let ([cur-gw (tb# 'gateway)]
                               [open-gw (+ (hash-ref open-facility-slots 'gateway 0)
                                           (hash-ref open-facility-slots 'warp-gate 0))])
                           (and (< minerals
                                   (cond
                                     [(and (>= active-bases 2) (< cur-gw 4)) 150]
                                     [(and (>= active-bases 2) (< cur-gw (if (>= active-bases 3) 8 6))) 175]
                                     [else 275]))
                                (>= cur-gw 1)
                                (or (>= cur-gw 2) (rb? 'cybernetics-core))
                                (>= open-gw 1))))
                    (and (eq? sym 'barracks)
                         (let ([cur-rax (tb# 'barracks)])
                           (and (< minerals
                                   (cond
                                     [(< cur-rax 3) 150]
                                     [(and (>= active-bases 2) (< cur-rax (if (>= active-bases 3) 7 5))) 175]
                                     [else 225]))
                                (>= cur-rax 1)
                                (>= (hash-ref open-facility-slots 'barracks 0) 1)))))))
         (define worker-recovery-target
           (cond
             [(eq? cat 'tech-upgrade) (min 22 (* 11 active-bases))]
             [(memq plan-reason '(tvt-rax-techlab-scaling tvt-mech-scaling tvt-bio-tank
                                  proactive-widow-mine-harass proactive-bio-medivac proactive-raven-intel))
              40]
             [else (min 44 (* 22 active-bases))]))
         (define tvt-optional-scaling-defer?
           (and (memq plan-reason '(tvt-rax-techlab-scaling tvt-mech-scaling tvt-bio-tank
                                   proactive-widow-mine-harass proactive-bio-medivac proactive-raven-intel))
                (not eff-req-aa?)
                (not (and post-bo-deviated? (> (hash-ref sg-rec-units nsym 0.0) 0.0)))
                (not (and bo-goal-sym (same-brain-sym? sym bo-goal-sym)))
                (> (if (memq cat '(combat-unit counter-tech)) (u# sym) (tb# sym)) 0)))
         (define unique-bo-unit-ready?
           (and (memq race '(Terran Protoss))
                (eq? cat 'combat-unit)
                (>= workers 22)
                (= (u# sym) 0)
                (or (and bo-goal-sym (same-brain-sym? sym bo-goal-sym))
                    colossus-unlock-needed?)))
         (define core-100g-tech-ready?
           (and (hash? open-facility-slots)
                (not under-attack?)
                (<= enemy-threat-supply 0)
                (>= gas 100) ; physics: 100G exact cost for Metabolic Boost and Lair
                (< gas 150) ; physics: below 150G surplus-gas Roach Warren override
                (rb? 'spawning-pool)
                (not (zerg-2base-3rd-hatch-deferred-sym? nsym))
                (>= minerals (priority-candidate-min-cost c))
                (or (and (eq? sym 'metabolic-boost)
                         (not (memq 'metabolic-boost all-upgs)))
                    (and (eq? sym 'lair)
                         (= (tb# 'lair) 0)
                         (= (tb# 'hive) 0)
                         (memq 'metabolic-boost all-upgs)))))
         (define defer-for-worker-recovery?
           (and (hash? open-facility-slots)
                (not under-attack?)
                (<= enemy-threat-supply 0)
                (not belief-army-deficit?)
                (not (and (eq? nsym 'adept) protoss-unwalled-adept-punish-due?))
                (not (and (eq? nsym 'zergling) zerg-unwalled-speedling-punish-due?))
                (not (and (eq? nsym 'metabolic-boost) zerg-unwalled-speed-upgrade-due?))
                (>= army-supply 6)
                (< workers worker-recovery-target)
                (not (and gas-unlock-tech-boost? (>= gas 150)))
                (not core-100g-tech-ready?)
                (not (and (eq? cat 'tech-upgrade) (> sg-upg-mult 1.25) (>= workers 20)))
                (or (and (memq cat '(combat-unit tech-upgrade))
                         (not is-repaired?)
                         (not answers-aa-or-det?)
                         (not unique-bo-unit-ready?)
                         (not (eq? sym 'orbital-command))
                         (not (and (eq? sym 'queen) inject-queen-boost?)))
                    tvt-optional-scaling-defer?)))
         (define sit-hard-counter-exempt?
           (or opp-cap-air-override?
               emergency-rush-def-boost?
               answers-aa-or-det?
               colossus-unlock-needed?
               pvt-robo-bay-boost?
               (and (eq? nsym 'adept) protoss-unwalled-adept-punish-due?)
               (and (eq? nsym 'zergling) zerg-unwalled-speedling-punish-due?)
               (and tvp-cannon-contain? (eq? nsym 'siege-tank))
               (and terran-tvp-anti-stalker-tank-train-due? (eq? nsym 'siege-tank))
               (and under-attack? (< army-supply 4))))
         (define sit-penalized-block?
           (and is-combat-unit-cand?
                (or sit-over-cap?
                    sit-suppressed?
                    (symbol? sit-penalty))
                (cond
                  [(eq? sit-penalty 'banshee-cannot-shoot-air) #t]
                  [(eq? sit-penalty 'aa-supply-over-cap) #t]
                  [(eq? sit-penalty 'no-enemy-air-supply)
                   (let ([bo-tgt (hash-ref bo-unit-target-ht nsym 0)])
                     (not (or opp-cap-air-override?
                              answers-aa-or-det?
                              (and is-bo-goal? (> bo-tgt 0) (<= bo-tgt 2) (< (u# nsym) bo-tgt)))))]
                  [(eq? sit-penalty 'early-econ-gas-starvation)
                   (not (or sit-hard-counter-exempt?
                            (and (>= gas 250)
                                 (>= active-bases 2)
                                 (or effective-bo-goal? is-timing-plan?))))]
                  [(memq sit-penalty '(pre-range-hydra-vs-splash late-t1-vs-splash))
                   (not sit-hard-counter-exempt?)]
                  [else
                   (not (or sit-hard-counter-exempt? effective-bo-goal?))])))
         (define u-after-gas-lock
           (let* ([u-gas (if mineral-only-gas-locked?
                             (/ u0 (+ 1.0 (expt (/ (exact->inexact gas) 100.0) 2)))
                             u0)]
                  [u-clean (if is-combat-unit-cand?
                               (max 10.0 (- u-gas static-roi-bias))
                               u-gas)])
             (cond
               [(not is-combat-unit-cand?) u-clean]
               [sit-penalized-block?
                (min (if (eq? sit-penalty 'early-econ-gas-starvation) 85.0 35.0)
                     (+ (* u-clean (+ 0.25 (* 0.35 sit-w)))
                        (if (eq? sit-penalty 'early-econ-gas-starvation) 15.0 0.0)))]
               [else
                (+ (* u-clean (+ 0.45 (* 0.55 sit-w)))
                   (if sit-recommended? (* 35.0 (max 0.0 (- sit-w 1.0))) 0.0))])))
         (define w18-ling-boost (early-ling-rush-boost-info nsym))
         (define l29-cloak-det-boost (emergency-cloak-det-boost-info nsym))
         (define l29-phoenix-finisher-u (protoss-phoenix-closure-finisher-u nsym))
         (define w18-fac-tl-nonblk?
           (and (eq? race 'Terran)
                (eq? nsym 'factory-techlab)
                (not terran-tvt-factl-priority-due?)
                (or under-attack?
                    early-proxy-marauder-rush-active?
                    (and (> enemy-threat-supply 0)
                         (or (not (eq? enemy-race 'Terran))
                             (> enemy-threat-supply army-supply)))
                    (and (< army-supply 12)
                         (not (eq? enemy-race 'Terran))))))
         (define w17-marauder-boost (early-proxy-marauder-boost-info nsym))
         (define midgame-1base-nat-defer-tech?
           (and (or midgame-1base-natural-due?
                    terran-1base-past-315-nat-cc-due?)
                (not l29-cloak-det-boost)
                (not protoss-cloaked-air-crisis?)
                (not terran-cloaked-det-crisis?)
                (not enemy-cap-air?)
                (not (and terran-overdue-first-factory-unlock? (eq? nsym 'factory)))
                (not (and l85-tvp-proxy-starport-due? (eq? nsym 'starport)))
                (or (memq nsym '(twilight-council stargate robotics-bay templar-archive
                                 dark-shrine forge photon-cannon warp-gate-research
                                 starport armory ghost-academy engineering-bay))
                    (and late-1base-commit-expand-due?
                         (memq nsym '(gateway barracks factory robotics-facility bunker
                                      charge blink stimpack combat-shield concussive-shells)))
                    (and late-1base-commit-pause-units?
                         (memq nsym '(marine scv zealot stalker probe))))))
         (define can-esc?
           (not (not
            (or (and l29-cloak-det-boost
                    (cdr l29-cloak-det-boost)
                    (not supply-preempt-now?)
                    (cand-can-escrow? sym))
               (and (not (and l29-cloak-det-boost (not (cdr l29-cloak-det-boost))))
                    (not queen-defer-for-first-lings?)
                    (not (regime-defer-cap-t1a nsym #:include-viking-ratio? #f))
                    (not (regime-defer-cap-t1b nsym #:include-home-crisis? #f #:include-rh-zealot? #f))
                    (not (regime-defer-cap-t2 nsym))
                    (not (regime-early-rush-defer-cap nsym))
                    (not (and terran-proactive-ebay-due?
                              (not terran-det-ebay-due?)
                              (eq? nsym 'engineering-bay)))
                    (not (and zerg-zvp-proactive-spore-due?
                              (not zerg-cloak-air-spore-due?)
                              (not zerg-reactive-cloak-spore-due?)
                              (not zerg-zvt-late-lair-emergency-spore-due?)
                              (not l29-cloak-det-boost)
                              (eq? nsym 'spore-crawler)))
                    (not (and zerg-midgame-floor-unit-u
                              (not under-attack?)
                              (<= enemy-threat-supply 0)
                              (not (and zerg-anti-bio-baneling-due? (eq? nsym 'baneling)))
                              (not (and zerg-air-dom-hydra-due? (eq? nsym 'hydralisk)))
                              (not zerg-cloak-air-aa-unit-boost?)
                              (not zerg-mass-air-hydra-due?)))
                    (not (protoss-pvp-upgrade-demoted-now? nsym))
                    (not w18-fac-tl-nonblk?)
                    (not midgame-1base-nat-defer-tech?)
                    (not (and zvz-safe-pool-first-due? (eq? nsym 'extractor) (< minerals 225))) ; physics: Pool(200M) + Extractor(25M)
                    (not (and (eq? nsym 'lurker-den)
                              (or (< gas 110) ; physics: Lurker Den gas readiness floor
                                  (and (>= minerals 460) (< gas 150))))) ; physics: Lurker Den 150G cost
                    (not (and protoss-robo-bay-unsafe-defer? (eq? nsym 'robotics-bay)))
                    (not (and (memq nsym '(bunker photon-cannon spore-crawler spine-crawler))
                              (not l29-cloak-det-boost)
                              (>= minerals 275))) ; governor-param: never escrow static defense at high bank
                (not (zerg-late-3rd-hatch-suppressed? nsym act))
                (or (not w18-ling-boost) (cdr w18-ling-boost))
                (or (not w17-marauder-boost) (cdr w17-marauder-boost))
                (not (and (eq? nsym 'spore-crawler) zerg-spore-demoted-now?))
                (not (and (eq? nsym 'corruptor) zerg-corruptor-capped?))
                (not (and zerg-cap-air-corruptor-priority-due? (memq nsym '(hydralisk hydralisk-den))))
                (not (and (eq? sym 'queen)
                          (or zerg-pause-queen-for-lair?
                              zerg-2base-queen-yield-for-3rd-hatch?
                              (and queen-non-blocking-now?
                                   (not (and zerg-cloak-air-queen-due? (eq? nsym 'queen)))
                                   (not (and zvz-early-ling-wave2-hold? (= (u# 'queen) 0)))))))
                (not (and (memq nsym '(lair hive)) (not zerg-townhall-morph-slot-open?)))
                (not (and (memq nsym '(overseer extractor)) zerg-tight-supply-block-preempt?))
                (not (and early-cheese-flood-active?
                          (eq? race 'Protoss)
                          (eq? nsym 'cybernetics-core)
                          (not eff-req-aa?)
                          (not eff-req-det?)
                          (< (u# 'zealot) 4)
                          (or (not (hash? open-facility-slots))
                              (> open-gw-slots-live 0)
                              (< minerals 200)) ; physics: hold CyberCore while GW open or <200M
                          (< minerals 300))) ; physics: hold CyberCore under 4 Zealots unless 300M banked
                (not overseer-nonblocking-now?)
                (not observer-nonblocking-now?)
                (not protoss-forge-nonblocking-now?)
                (not protoss-stargate-nonblocking-now?)
                (not static-det-repeat-nonblocking?)
                (not zerg-defer-pit-dropper-for-army?)
                (not terran-factory-deferred-item?)
                (not terran-factory-gas-protect-item?)
                (not terran-rush-defer-item?)
                (not terran-depot2-suppress-rax2?)
                (not terran-air-nonblocking?)
                (not terran-3rd-cc-cap-cyclone-viking?)
                (not protoss-gas-rich-zealot-suppress?)
                (not (and protoss-pvt-peaceful-no-pre-cyber-zealot? (eq? nsym 'zealot)))
                (not protoss-suppress-phoenix-vs-cap-air?)
                (not zerg-anti-tank-ling-demote?)
                (not (and zerg-cloak-air-queen-due? (eq? nsym 'queen)
                          (>= cur-queens (if zerg-banshee-queen-surge-step? 7 4))))
                (not (and (eq? nsym 'sentry) #t))
                (not (and zerg-air-hydraden-before-spire? (not zerg-lifted-spire-due?) (eq? nsym 'spire)))
                (not (and terran-tvt-defer-ghost? (memq nsym '(ghost-academy ghost))))
                (not (and terran-block-premature-ghost-academy? (eq? nsym 'ghost-academy)))
                (not (and terran-tvt-defer-4th-cc? (eq? nsym 'command-center)))
                (not (and early-rush-override-active?
                          (not (and protoss-pvz-mass-roach-robo-due? (eq? nsym 'robotics-facility)))
                          (or (and (<= total-townhalls-incl-pending 1) (eq? nsym race-expand-sym))
                              (and (< army-supply (max 8 (+ enemy-threat-supply 2)))
                                   (not (and terran-early-reaper-fac1-unlock? (eq? nsym 'factory)))
                                   (not (and l85-tvp-proxy-factory-due? (eq? nsym 'factory)))
                                   (not (and l85-tvp-proxy-starport-due? (eq? nsym 'starport)))
                                   (not (and l85-protoss-proxy-robo-due? (eq? nsym 'robotics-facility)))
                                   (memq nsym '(factory robotics-facility twilight-council starport lair
                                                evolution-chamber engineering-bay forge))))))
                (not supply-preempt-now?)
                (not in-backoff?)
                (not (and pvz-ling-extra-gate-due? (eq? nsym 'gateway)))
                (not (and (eq? race 'Terran)
                          (not terran-early-ground-rush-survival-due?)
                          (not terran-pure-ling-flood-reactor-mode?)
                          (rb? 'factory-techlab)
                          (< (u# 'siege-tank) 6)
                          (or (eq? nsym 'widow-mine) (and (eq? nsym 'hellion) (< (eu# 'zergling) 16)))))
                (not (and (or zerg-cap-air-spire-due? (and (>= enemy-liberator-cnt 2) (or zerg-anti-lib-banshee-spire-due? zerg-anti-lib-banshee-corruptor-due?))) (eq? nsym 'hydralisk-den)))
                (not (and protoss-robo-immortal-due? (eq? nsym 'immortal)
                          (not protoss-pvz-robo-immortal-priority-due?)
                          protoss-midgame-gateway-scale-due?
                          (< (tb# 'gateway) 3)
                          (< minerals 275))) ; physics: Immortal mineral cost 275M
                (not zerg-hydra-nonblocking-for-roach?)
                (not (and (memq nsym '(stalker adept))
                          protoss-stalker-nonblocking-now?
                          (not (and (eq? nsym 'adept)
                                    protoss-unwalled-adept-punish-due?
                                    (>= minerals 90)
                                    (or (not (hash? open-facility-slots))
                                        (= (hash-ref open-facility-slots 'townhall 0) 0)
                                        (>= minerals 150)))))) ; physics: Adept(100M) + Probe(50M)
                (not protoss-aa-defer-ground-only?)
                (not protoss-aa-heavy-escrow-unblocked?)
                (not (and (eq? nsym 'starport) (not terran-starport-escrow-ok?) (not terran-air-dom-starport-scale-due?) (>= minerals 300) (< gas 95))) ; physics: Starport 100G cost vs surplus minerals
                (not pvz-ling-suppress-tech?)
                (cand-can-escrow? sym)
                (or
                 ;; Urgent counter/defense/milestone escrow overrides via Unified 5-Regime Crisis Rule Engine
                 (or
                    (hash-has-key? regime-escrow-ht nsym)
                    (and proactive-overseer-boost? (not overseer-nonblocking-now?))
                    emergency-rush-root-boost?
                    emergency-rush-def-boost?
                    (and protoss-midgame-gateway-scale-due? (eq? nsym 'gateway)
                         (let ([cur-gw (tb# 'gateway)])
                           (and (not (and protoss-aa-stargate-due? (< minerals 300))) ; physics: Stargate(150M) + Gateway(150M)
                                (not (and protoss-midgame-warp-prism-due? (>= cur-gw 4) (< minerals 400))) ; physics: Prism(250M) + Gateway(150M)
                                (not (and protoss-peaceful-3rd-nexus-priority-now? (>= cur-gw 4) (< minerals 400))) ; physics: 3rd Nexus 400M
                                (or (and (< cur-gw 4) (or (and (<= open-gw-slots-live 1) (>= minerals 100)) (>= minerals 150))) ; physics: Gateway 150M
                                    (and (< cur-gw 6) (>= active-bases 2) (>= workers 28) ; pro-data: 2-base 6-GW worker ramp
                                         (or (and (<= open-gw-slots-live 1) (>= minerals 125)) (>= minerals 150))) ; physics: Gateway 150M
                                    (<= open-gw-slots-live 0)
                                    (and (>= active-bases 3) (< cur-gw 8) (>= minerals 150)) ; physics: Gateway 150M
                                    (and (<= open-gw-slots-live 1) (< cur-gw 6) (>= minerals 150)) ; physics: Gateway 150M
                                    (>= minerals 250))))) ; governor-param: surplus mineral gateway scaling
                    (and l29-phoenix-finisher-u (not protoss-aa-heavy-escrow-unblocked?))
                    (and terran-midgame-rax-scale-due? (eq? nsym 'barracks)
                         (let ([cur-rax (tb# 'barracks)])
                           (or (and (< cur-rax 3) (>= minerals 100)) ; physics: Barracks 150M near-ready
                               (<= terran-midgame-rax-open-slots 0)
                               (and (<= terran-midgame-rax-open-slots 1)
                                    (or (and (< cur-rax 5) (>= minerals 175)) ; physics: Barracks(150M) + Marine reserve
                                        (and (>= active-bases 3) (< cur-rax 8) (>= minerals 200)))) ; physics: 3-base Barracks(150M) + Marine(50M) bank
                               (>= minerals 250)))) ; governor-param: surplus mineral barracks scaling
                    (and w18-ling-boost (cdr w18-ling-boost))
                    (and w17-marauder-boost (cdr w17-marauder-boost)))
                 ;; Baseline BO/plan escrow (gated by combat/queen/attack/recovery checks)
                 (and (not defer-for-worker-recovery?)
                      (not sit-penalized-block?)
                      (not (and (eq? nsym 'lair) (< gas 75) ; physics: defer macro Lair escrow until >= 75G
                                (not zerg-cloaked-air-crisis?) (not zerg-zvp-dt-lair-due?)
                                (not zerg-emergency-cloak-lair-due?) (not zerg-anti-lib-banshee-lair-due?)))
                      (or blk0
                          effective-bo-goal?
                          colossus-unlock-needed?
                          pvt-robo-bay-boost?
                          is-repaired?
                          (and inject-queen-boost? (not queen-non-blocking-now?))
                          gas-unlock-tech-boost?
                          (and emergency-army-before-workers? (eq? cat 'combat-unit)))
                      combat-escrow-ok?
                      queen-escrow-ok?
                      tech-under-attack-escrow-ok?
                      (not secondary-starving-primary-slots?)
                      (not scaling-fac-starving-open-slots?)
                      (not (and (memq sym '(spine-crawler bunker shield-battery))
                                (not (and early-worker-rush-active? (eq? race 'Zerg) (eq? sym 'spine-crawler) (>= (u# 'zergling) 6)))
                                (not (and (eq? sym 'spine-crawler) zvz-rush-spine-due?))
                                (not w18-ling-boost)
                                (not w17-marauder-boost)
                                (not terran-rush-survival-bunker-due?)
                                (< army-supply 4)
                                (< minerals 200))) ; physics: defense(100M) + combat units(100M) floor
                      (not (and is-timing-plan?
                                under-sat-peaceful-econ?
                                (not (and bo-goal-sym (same-brain-sym? sym bo-goal-sym)))))
                      (> workers 0))))))))
         (define boosted-u
           (cond
             [l29-cloak-det-boost (max (car l29-cloak-det-boost) plan-weight u0)]
             [(and observer-nonblocking-now? protoss-urgent-aa-reaper-stalker-due?)
              (min 520.0 u-after-gas-lock)]
             [(and (memq nsym '(lair hive)) (not zerg-townhall-morph-slot-open?))
              (min 300.0 u-after-gas-lock)]
             [(and (eq? nsym 'queen) (or zerg-pause-queen-for-lair? zerg-2base-queen-yield-for-3rd-hatch?))
              (min 380.0 u-after-gas-lock)]
             [(and (memq nsym '(overseer extractor)) zerg-tight-supply-block-preempt?)
              (min 300.0 u-after-gas-lock)]
             [(and early-cheese-flood-active?
                   (eq? race 'Protoss)
                   (eq? nsym 'cybernetics-core)
                   (not eff-req-aa?)
                   (not eff-req-det?)
                   (< (u# 'zealot) 4)
                   (or (not (hash? open-facility-slots))
                       (> open-gw-slots-live 0)
                       (< minerals 200)) ; physics: hold CyberCore while GW open or <200M
                   (< minerals 300)) ; physics: hold CyberCore under 4 Zealots unless 300M banked
              (min 420.0 u-after-gas-lock)]
             [(regime-defer-cap-t1a nsym) => (lambda (cap) (min cap u-after-gas-lock))]
             [(and zerg-zvz-heavy-roach-rw-due? (eq? nsym 'roach-warren))
              (max 740.0 plan-weight u0)]
             [(and zerg-zvz-heavy-roach-unit-due?
                   (not zerg-macro-lair-due?)
                   (eq? nsym 'ravager)
                   (>= (u# 'roach) 4)
                   (< (u# 'ravager) (max 2 (quotient (u# 'roach) 2)))
                   (>= gas 75))
              (max 466.0 plan-weight u0)]
             [(and zerg-zvz-heavy-roach-unit-due?
                   (not zerg-macro-lair-due?)
                   (eq? nsym 'roach)
                   (>= gas 25))
              (max 464.0 plan-weight u0)]
             [(regime-defer-cap-t1b nsym) => (lambda (cap) (min cap u-after-gas-lock))]
             [(hash-ref regime-u-b1-ht nsym #f) => (lambda (uf) (max uf plan-weight u0))]
             [(and protoss-robo-bay-unsafe-defer? (eq? nsym 'robotics-bay))
              (min 420.0 u-after-gas-lock)]
             [midgame-1base-nat-defer-tech?
              (min (if late-1base-commit-expand-due? 420.0 820.0) u-after-gas-lock)]
             [(and zvz-safe-pool-first-due? (eq? nsym 'extractor) (< minerals 225))
              (min 250.0 u-after-gas-lock)]
             [(zerg-late-3rd-hatch-suppressed? nsym act) (min 200.0 u-after-gas-lock)]
             [(zerg-2base-3rd-hatch-deferred-sym? nsym) (min 150.0 u-after-gas-lock)]
             [(and early-worker-rush-active?
                   (early-worker-rush-suppressed-sym? race nsym unit-counts army-supply total-bldg-counts))
              (min 150.0 u-after-gas-lock)]
             [(or (and terran-tvt-defer-ghost? (memq nsym '(ghost-academy ghost)))
                  (and terran-block-premature-ghost-academy? (eq? nsym 'ghost-academy)))
              (min 150.0 u-after-gas-lock)]
             [(and early-worker-rush-active? (= (tb# early-rush-root-sym) 0) (eq? nsym early-rush-root-sym))
              (max 750.0 plan-weight u0)]
             [(and early-worker-rush-active?
                   (eq? race 'Zerg)
                   root-combat-facility-ready?
                   (eq? nsym 'zergling)
                   (< (u# 'zergling) 6))
              (max 780.0 plan-weight u0)]
             [(and early-worker-rush-active?
                   (eq? race 'Zerg)
                   root-combat-facility-ready?
                   (eq? nsym 'spine-crawler)
                   (>= (u# 'zergling) 6)
                   (< (tb# 'spine-crawler) 1))
              (max 760.0 plan-weight u0)]
             [(and early-worker-rush-active?
                   root-combat-facility-ready?
                   (eq? nsym early-rush-core-unit-sym))
              (max (if (eq? nsym 'zealot) 940.0 740.0) plan-weight u0)]
             [(early-ling-rush-suppressed-sym? nsym) (min 160.0 u-after-gas-lock)]
             [(protoss-early-breach-suppressed-sym? nsym) (min 160.0 u-after-gas-lock)]
             [(and (eq? nsym 'spore-crawler) zerg-spore-demoted-now?)
              (min 340.0 u-after-gas-lock)]
             [(and (eq? nsym 'corruptor) zerg-corruptor-capped?)
              (min 35.0 u-after-gas-lock)]
             [(and zerg-cap-air-corruptor-priority-due? (eq? nsym 'corruptor))
              (max 1650.0 plan-weight u0)]
             [(and zerg-cap-air-corruptor-priority-due? (memq nsym '(hydralisk hydralisk-den)))
              (min 450.0 u-after-gas-lock)]
             [(and zerg-mass-air-aa-tech-due? (not zerg-cap-air-spire-due?) (not zerg-cap-air-corruptor-priority-due?) (not zerg-anti-lib-banshee-spire-due?) (not zerg-anti-lib-banshee-corruptor-due?) (eq? nsym 'hydralisk-den))
              (max 1400.0 plan-weight u0)]
             [(and zerg-mass-air-hydra-due? (not zerg-cap-air-spire-due?) (not zerg-cap-air-corruptor-priority-due?) (eq? nsym 'hydralisk))
              (max 1220.0 plan-weight u0)]
             [(and protoss-early-rush-zealot-first? (> (ready-gw#) 0) (eq? nsym 'zealot))
              (max 975.0 plan-weight u0)]
             [w18-ling-boost
              (let ([tu (car w18-ling-boost)])
                (if (memq nsym '(zergling marine zealot adept))
                    tu
                    (max tu plan-weight u0)))]
             [(and zvz-early-ling-wave2-hold? (rb? 'spawning-pool) (eq? nsym 'zergling))
              (max 740.0 plan-weight u0)]
             [(and zvz-early-ling-wave2-hold?
                   (rb? 'spawning-pool)
                   (eq? nsym 'spine-crawler)
                   (= (tb# 'spine-crawler) 0)
                   (>= (u# 'zergling) 4))
              (max 690.0 plan-weight u0)]
             [(and zvz-early-ling-wave2-hold?
                   (rb? 'spawning-pool)
                   (eq? nsym 'queen)
                   (= (u# 'queen) 0)
                   (>= (u# 'zergling) 6))
              (max 680.0 plan-weight u0)]
             [(and protoss-early-breach-zealot-due? (eq? nsym 'zealot))
              (max 940.0 plan-weight u0)]
             [(and protoss-early-flood-defer-robo? (eq? nsym 'robotics-facility))
              (min 160.0 u-after-gas-lock)]
             [(and protoss-early-flood-ranged-due? (eq? nsym protoss-early-flood-ranged-sym))
              (max (if (eq? nsym 'stalker) 950.0 942.0) plan-weight u0)]
             [(and protoss-early-flood-battery-due? (eq? nsym 'shield-battery))
              (max 945.0 plan-weight u0)]
             [(early-proxy-marauder-suppressed-sym? nsym) (min 180.0 u-after-gas-lock)]
             [w17-marauder-boost
              (let ([tu (car w17-marauder-boost)])
                (if (memq nsym '(stalker marine marauder zealot))
                    tu
                    (max tu plan-weight u0)))]
             [(and zvz-safe-pool-first-due? (eq? nsym 'spawning-pool))
              (max 680.0 plan-weight u0)]
             [(and tvz-early-wall-marine-before-cc-escrow?
                   (< minerals 400)
                   (rb? 'barracks)
                   (eq? nsym 'marine))
              (max 635.0 plan-weight u0)]
             [queen-defer-for-first-lings? (min 80.0 u-after-gas-lock)]
             [zerg-defer-pit-dropper-for-army? (min 140.0 u-after-gas-lock)]
             [(regime-defer-cap-t2 nsym) => (lambda (cap) (if (<= cap 0.0) 0.0 (min cap u-after-gas-lock)))]
             [protoss-aa-defer-ground-only? (min 340.0 u-after-gas-lock)]
             [(and zerg-cloaked-air-crisis?
                   (eq? nsym 'overseer)
                   (>= (u# 'overseer) 1)
                   (= (tb# 'hydralisk-den) 0)
                   (= (tb# 'spire) 0))
              (min 350.0 u-after-gas-lock)]
             [(and (eq? race 'Protoss)
                   (eq? nsym 'void-ray)
                   (not enemy-heavy-cap-air?)
                   (not protoss-phoenix-closure-needed?)
                   (not protoss-phoenix-capped?)
                   (>= enemy-banshee-cnt 1)
                   (= enemy-armored-air-cnt 0))
              (min 450.0 u-after-gas-lock)]
             [protoss-suppress-phoenix-vs-cap-air? (min 40.0 u-after-gas-lock)]
             [l29-phoenix-finisher-u (max l29-phoenix-finisher-u plan-weight u0)]
             [zerg-anti-tank-ling-demote? (min 420.0 u-after-gas-lock)]
             [(and (eq? race 'Terran)
                   (eq? nsym 'engineering-bay)
                   (>= (tb# 'engineering-bay) 1)
                   (or terran-cloaked-det-crisis? under-attack?))
              (min 400.0 u-after-gas-lock)]
             [protoss-gas-rich-zealot-suppress? (min 40.0 u-after-gas-lock)]
             [(and protoss-pvt-peaceful-no-pre-cyber-zealot? (eq? nsym 'zealot))
              (min 120.0 u-after-gas-lock)]
             [terran-3rd-cc-cap-cyclone-viking? (min 460.0 u-after-gas-lock)]
             [terran-rush-defer-item? (min 380.0 u-after-gas-lock)]
             [terran-depot2-suppress-rax2? (min 430.0 u-after-gas-lock)]
             [(and pvz-early-ling-zealot-pump?
                   (or (eq? nsym 'assimilator)
                       (and (eq? nsym 'cybernetics-core) (not pvz-ling-allow-cyber-now?))))
              (min 320.0 u-after-gas-lock)]
             [terran-factory-gas-protect-item? (min 420.0 u-after-gas-lock)]
             [terran-factory-deferred-item? (min 440.0 u-after-gas-lock)]
             [scaling-fac-starving-open-slots? (min 380.0 u-after-gas-lock)]
             [(and protoss-aa-heavy-escrow-unblocked? (eq? nsym 'robotics-bay))
              (min 480.0 u-after-gas-lock)]
             [(and terran-anti-mass-reaper-active?
                   (< minerals 600) ; physics: 600M surplus bank floor before naked 3rd Rax or unescorted CC
                   (or (and (eq? nsym 'barracks) (>= (tb# 'barracks) 2)) ; pro-data: <=2 Barracks before Reaper counters
                       (and (eq? nsym 'command-center) (>= total-townhalls-incl-pending 1)))) ; physics: demote unescorted CC
              (min 340.0 u-after-gas-lock)] ; governor-param: rank below anti-Reaper counters
             [(and (eq? race 'Terran)
                   (not terran-early-ground-rush-survival-due?)
                   (not terran-anti-mass-reaper-active?)
                   (rb? 'factory-techlab)
                   (< (u# 'siege-tank) 6)
                   (or (eq? nsym 'widow-mine) (and (eq? nsym 'hellion) (< (eu# 'zergling) 16))))
              (min u0 420.0)]
             [(hash-ref regime-u-b2a-ht nsym #f) => (lambda (uf) (max uf plan-weight u0))]
             [(and (or protoss-3rd-nexus-pro-due?
                       (and (eq? race 'Protoss)
                            (= active-bases 2)
                            (>= frame (SC2-SECONDS->FRAMES 270.0))
                            (>= workers 34) ; pro-data: 2-base Protoss 3rd-Nexus Twilight cap
                            (>= army-supply 20)
                            (not under-attack?)))
                   (eq? nsym 'twilight-council)
                   (not protoss-pvp-twilight-for-blink-due?)
                   (tb? 'robotics-facility))
              (min u0 535.0)]
             [(eq? nsym 'sentry) (min u0 480.0)]
             [(and zerg-air-hydraden-before-spire? (eq? nsym 'hydralisk-den))
              (max 1620.0 plan-weight u0)]
             [(and zerg-air-hydraden-before-spire? (eq? nsym 'spire))
              (min u0 1350.0)]
             [(and protoss-pvz-mass-roach-immortal-due? (eq? nsym 'immortal))
              (max 745.0 plan-weight u0)]
             [(and protoss-pvz-mass-roach-robo-due? (eq? nsym 'robotics-facility))
              (max 740.0 plan-weight u0)]
             [(and early-rush-override-active?
                   (<= total-townhalls-incl-pending 1)
                   (eq? nsym race-expand-sym))
              (min u0 250.0)]
             [(and early-rush-override-active?
                   (< army-supply (max 8 (+ enemy-threat-supply 2)))
                   (not (and terran-early-reaper-fac1-unlock? (eq? nsym 'factory)))
                   (not (and l85-tvp-proxy-factory-due? (eq? nsym 'factory)))
                   (not (and l85-tvp-proxy-starport-due? (eq? nsym 'starport)))
                   (not (and l85-protoss-proxy-robo-due? (eq? nsym 'robotics-facility)))
                   (memq nsym '(factory robotics-facility twilight-council starport lair
                                evolution-chamber engineering-bay forge)))
              (min u0 320.0)]
             [(and early-rush-override-active? (= (tb# early-rush-root-sym) 0) (eq? nsym early-rush-root-sym))
              (max 750.0 plan-weight u0)]
             [(and early-rush-override-active?
                   root-combat-facility-ready?
                   (eq? nsym early-rush-core-unit-sym))
              (max 720.0 plan-weight u0)]
             [(and early-rush-override-active?
                   root-combat-facility-ready?
                   (eq? nsym early-rush-def-bldg-sym)
                   (< (tb# early-rush-def-bldg-sym) 1)
                   (or (>= army-supply 2) (>= minerals 150))) ; physics: def bldg(100M) + unit(50M)
              (max 680.0 plan-weight u0)]
             [(and (or zerg-cap-air-spire-due? (and (>= enemy-liberator-cnt 2) (or zerg-anti-lib-banshee-spire-due? zerg-anti-lib-banshee-corruptor-due?))) (eq? nsym 'hydralisk-den))
              (min 450.0 u-after-gas-lock)]
             [(and zerg-cloak-air-queen-due? (eq? nsym 'queen))
              (cond
                [(or zerg-2base-queen-yield-for-3rd-hatch?
                     (and (not zerg-banshee-queen5-floor-needed?)
                          (or zerg-anti-lib-banshee-spire-due? zerg-anti-lib-banshee-corruptor-due? zerg-anti-lib-banshee-hydra-due?)
                          (>= cur-queens (max 2 active-bases)))
                     (>= cur-queens (cond [zerg-mass-banshee-step? 8]
                                          [zerg-banshee-queen-surge-step? 7]
                                          [else 4])))
                 (min u0 485.0)]
                [(and zerg-banshee-queen5-floor-needed?
                      (not (and zerg-air-lair-remorph-due? (>= gas 60) (< minerals 325))) ; physics: Queen(150M) + Lair(150M) buffer
                      (or (= (rb# 'hydralisk-den) 0)
                          (and (or zerg-mass-banshee-escalation? zerg-anti-muta-escalation?) (>= (u# 'hydralisk) 4)))
                      (or has-lair-or-hive-ready?
                          (tb? 'lair)
                          (< gas 100))) ; physics: Lair 100G cost
                 (max 1630.0 plan-weight u0)]
                [(and zerg-rebuild-t15-tech-due? (>= cur-queens (max 1 active-bases)))
                 (min u0 520.0)]
                [else (max 960.0 plan-weight u0)])]
             [(hash-ref regime-u-b2b-ht nsym #f) => (lambda (uf) (max uf plan-weight u0))]
             [(protoss-pvp-upgrade-demoted-now? nsym)
              (min (if (protoss-pvp-upgrade-blocked-now? nsym) 180.0 410.0) u-after-gas-lock)]
             [(and protoss-pvp-twilight-for-blink-due? (eq? nsym 'twilight-council))
              (cond [protoss-pvp-anti-phoenix-active? (max 844.0 plan-weight u0)]
                    [(and protoss-pvp-immortal-cadence-due? (>= minerals 250) (>= gas 100)) ; physics: Immortal 275M/100G near-ready
                     (min 580.0 (max 580.0 plan-weight u0))]
                    [else (max 595.0 plan-weight u0)])]
             [(and protoss-midgame-robo-bay-due? (eq? nsym 'robotics-bay))
              (cond
                [(and protoss-peaceful-3rd-nexus-priority-now?
                      (or (< gas 150) ; physics: RoboBay 150G cost
                          (and (>= minerals 250) (>= (unit-count-equivalent unit-counts 'immortal) 1))) ; physics: 3rd Nexus near-ready bank
                      (not protoss-enemy-heavy-bio?)
                      (not protoss-mandatory-splash-due?))
                 (min 590.0 u-after-gas-lock)]
                [else
                 (max (cond [pvt-robo-bay-boost? (max 960.0 (+ 400.0 u0))]
                            [(and (eq? enemy-race 'Terran) (not under-attack?) (>= army-supply 16)) 960.0]
                            [protoss-mandatory-splash-due? 625.0]
                            [else 590.0])
                      plan-weight u0)])]
             [(hash-ref regime-u-b2c1-ht nsym #f) => (lambda (uf) (max uf plan-weight u0))]
             [emergency-rush-root-boost? (max 680.0 (+ 500.0 u0))]
             [(and emergency-rush-def-boost?
                   (eq? cat 'combat-unit)
                   (not (and protoss-root-cyber-due?
                             (not pvz-first-zealot-wall-due?)
                             (not pvz-early-ling-zealot-pump?)
                             (eq? nsym 'zealot))))
              (max 620.0 (+ 340.0 u0))]
             [(hash-ref regime-u-b2c2a-ht nsym #f) => (lambda (uf) (max uf plan-weight u0))]
             [(and protoss-robo-immortal-due? (eq? nsym 'immortal))
              (if (and protoss-midgame-gateway-scale-due?
                       (< (tb# 'gateway) 3)
                       (< minerals 275)) ; physics: Immortal mineral cost 275M
                  (min 520.0 u-after-gas-lock)
                  (max 562.0 plan-weight u0))]
             [(and protoss-root-cyber-due?
                   (memq nsym (if (or pvz-first-zealot-wall-due? pvz-early-ling-zealot-pump?)
                                  '(gateway assimilator)
                                  '(zealot gateway assimilator))))
              (min 520.0 u-after-gas-lock)]
             [(and protoss-midgame-gateway-scale-due? (eq? nsym 'gateway))
              (let ([cur-gw (tb# 'gateway)]
                    [yield-to-aa-sg? (and protoss-aa-stargate-due? (< minerals 300))] ; physics: Stargate(150M)+Gateway(150M)
                    [yield-to-prism-or-imm?
                     (or protoss-midgame-warp-prism-due?
                         (and protoss-peaceful-3rd-nexus-priority-now? (< minerals 400)) ; physics: 3rd Nexus 400M
                         (and (rb? 'robotics-facility)
                              (> open-robo-slots 0)
                              (>= enemy-siege-tank-cnt 2)
                              (< (u# 'immortal) 3)))])
                (cond
                  [(and protoss-anti-tempest-pvp-due? (< cur-gw (if (>= active-bases 3) 8 6)))
                   (max 610.0 plan-weight u0)]
                  [yield-to-aa-sg? (min 540.0 (max 520.0 u0))]
                  [(and (>= active-bases 2) (>= workers 28) (< cur-gw 4) ; pro-data: 2-base 4-GW ramp
                        (or (<= open-gw-slots-live 1) (>= minerals 150))) ; physics: Gateway 150M
                   (max 592.0 plan-weight u0)]
                  [(and (< cur-gw 4) (or (<= open-gw-slots-live 1) (>= minerals 150))) ; physics: Gateway 150M
                   (max 565.0 plan-weight u0)]
                  [(and (>= active-bases 2) (>= workers 28) (< cur-gw 6) ; pro-data: 2-base 6-GW ramp
                        (or (<= open-gw-slots-live 1) (>= minerals 150))) ; physics: Gateway 150M
                   (if yield-to-prism-or-imm? (min 560.0 (max 540.0 u0)) (max 585.0 plan-weight u0))]
                  [(and (>= active-bases 3) (>= frame (SC2-SECONDS->FRAMES 420.0)) (< cur-gw 8)
                        (or (<= open-gw-slots-live 1) (>= minerals 150))) ; physics: Gateway 150M
                   (if yield-to-prism-or-imm? (min 560.0 (max 540.0 u0)) (max 568.0 plan-weight u0))]
                  [(and (>= active-bases 3) (< cur-gw 8)
                        (or (<= open-gw-slots-live 1) (>= minerals 150))) ; physics: Gateway 150M
                   (if (and (< cur-gw 6) (not yield-to-prism-or-imm?))
                       (max 585.0 plan-weight u0)
                       (max 545.0 plan-weight u0))]
                  [(and (<= open-gw-slots-live 1) (>= workers 52) (>= minerals 350) (< cur-gw 8)) ; pro-data: 3-base 8-GW surplus bank
                   (max 536.0 plan-weight u0)]
                  [(> open-gw-slots-live 0) (max 455.0 u0)]
                  [else (max (if (or (>= workers 44) (>= minerals 250)) 492.0 485.0) plan-weight u0)]))] ; pro-data: 2-base saturated gateway floor
             [(and terran-midgame-rax-scale-due? (eq? nsym 'barracks))
              (let ([cur-rax (tb# 'barracks)])
                (cond
                  [(= cur-rax 1) (max 556.0 plan-weight u0)]
                  [(< cur-rax 3) (max (if terran-2base-rax3-before-3rd-cc? 575.0 540.0) plan-weight u0)]
                  [(and (<= terran-midgame-rax-open-slots 1) (>= active-bases 2) (< cur-rax 5)
                        (or (>= workers 36) (>= frame (SC2-SECONDS->FRAMES 330.0)) (>= active-bases 3))) ; pro-data: 2-base 5-Rax worker ramp
                   (max 536.0 plan-weight u0)]
                  [(and (<= terran-midgame-rax-open-slots 1) (>= active-bases 3) (< cur-rax 7)
                        (or (>= workers 44) (>= frame (SC2-SECONDS->FRAMES 390.0)))) ; pro-data: 3-base 7-Rax worker ramp
                   (max 532.0 plan-weight u0)]
                  [(> terran-midgame-rax-open-slots 0) (max 455.0 u0)]
                  [else (max (if (or (>= workers 44) (>= minerals 250)) 492.0 485.0) plan-weight u0)]))] ; pro-data: 2-base saturated barracks floor
             [(hash-ref regime-u-b2c2b-ht nsym #f) => (lambda (uf) (max uf plan-weight u0))]
             [(and zerg-unwalled-speedling-punish-due? (eq? nsym 'queen) (>= (u# 'queen) 2))
              (min 440.0 u-after-gas-lock)]
             [(and protoss-anti-reaper-macro-active?
                   (not protoss-early-reaper-battery-due?)
                   (not protoss-pvp-anti-phoenix-battery-due?)
                   (eq? nsym 'shield-battery))
              (min (if (= (tb# 'shield-battery) 0) 496.0 484.0) u-after-gas-lock)]
             [else
              (define u-base
                (cond
                  [emergency-rush-def-boost?
                   (if (and (< army-supply 4) (< minerals 200)) ; physics: unit + static defense mineral threshold
                       (min 390.0 u-after-gas-lock)
                       (max 515.0 (+ 200.0 u0)))]
                  [sit-penalized-block? u-after-gas-lock]
                  [(and effective-bo-goal?
                        (memq plan-reason '(anti-capital-air opp-cap-air-override))
                        (not (and (eq? nsym 'stalker) protoss-cap-air-6stalker-tech-due?))
                        (not (and (eq? nsym 'carrier) protoss-cap-air-tech-active?))
                        (not (memq nsym
                                   '(shield-battery photon-cannon spine-crawler spore-crawler missile-turret))))
                   (max plan-weight (+ 650.0 u0) 930.0)]
                  [pvt-robo-bay-boost? (max 960.0 (+ 400.0 u0))]
                  [is-repaired? (max (+ 380.0 u0) 520.0)]
                  [(and (memq sym '(extractor refinery assimilator))
                        (not (and (eq? sym 'extractor) zerg-tight-supply-block-preempt?))
                        (or (= (tb# sym) 0)
                            vespene-ramp-5-6?
                            (and (escrow-flow-report-need-more-gas-geysers? flow-report)
                                 (not under-early-rush-crisis?)
                                 (not early-ling-rush-defense-active?)
                                 (not early-proxy-marauder-rush-active?)
                                 (not (terran-defer-for-111-sym? sym))))
                        (>= workers 15)
                        (or (not (eq? sym 'assimilator)) (> (total-gw#) 0))
                        (not (and terran-tvz-wall-depot2-due? (eq? sym 'refinery)))
                        (not natural-exp-window?)
                        (not zerg-16-hatch-pending?))
                   (if (and (eq? sym 'extractor) (>= (tb# 'extractor) 4)
                            (= active-bases 3) (= total-townhalls-incl-pending 3)
                            (>= workers 44) (>= army-supply 20) (>= minerals 275) (< minerals 475)) ; physics: Hatch(275M)+Queen(175M)+Extractor(25M)=475M
                       (max plan-weight 464.0 u0)
                       (max plan-weight
                            (cond
                              [(and (escrow-flow-report-need-more-gas-geysers? flow-report) (<= (tb# sym) 1))
                               585.0] ; governor-param: gas geyser #2 above optional upgrade bays when gas-starved
                              [(and vespene-ramp-5-6?
                                    (or (>= minerals 475) ; physics: TownHall(400M) + Geyser(75M)
                                        (not (or zerg-4th-hatch-pro-due? terran-4th-cc-due?
                                                 (protoss-4th-nexus-due? race active-bases workers army-supply minerals enemy-cap-air?
                                                                         #:has-tech? has-protoss-mid-tech?)))))
                               538.0] ; governor-param: 3rd-base 5th-6th gas ramp above T1 filler
                              [(escrow-flow-report-need-more-gas-geysers? flow-report) 520.0]
                              [else 490.0])
                            u0))]
                  [(or (and gas-unlock-tech-boost? (>= gas 150)) core-100g-tech-ready?) (max plan-weight 492.0 u0)] ; physics: T1/T2 tech gas cost (100-150G) ready
                  [defer-for-worker-recovery? (min 425.0 u-after-gas-lock)]
                  [proactive-overseer-boost? (max 475.0 (+ 140.0 u0))]
                  [colossus-unlock-needed? (max plan-weight 496.0 u0)]
                  [(and belief-army-deficit?
                        is-combat-unit-cand?
                        (not mineral-only-gas-locked?))
                   (max plan-weight u-after-gas-lock
                        (if opp-stopped-expanding? 494.0 482.0))]
                  [(and effective-bo-goal?
                        (or (and (not under-attack?) (<= enemy-threat-supply 0))
                            (eq? cat 'combat-unit)
                            answers-aa-or-det?
                            (memq nsym '(baneling lurker ultralisk brood-lord ravager archon))))
                   (max plan-weight
                        (if answers-aa-or-det? u-after-gas-lock 0.0)
                        (if (and bo-goal-sym (same-brain-sym? sym bo-goal-sym)) (+ 200.0 u0) 0.0)
                        (if is-combat-unit-cand? (+ 465.0 (* 18.0 (- sit-w 1.0))) 465.0))]
                  [(and (eq? cat 'tech-upgrade)
                        (not under-attack?)
                        (> sg-upg-mult 1.25)
                        (memq nsym sg-rec-upgs))
                   (max plan-weight (min 492.0 (+ 458.0 (* 12.0 sg-upg-mult))) u0)]
                  [(and effective-bo-goal?
                        (not under-attack?)
                        (<= enemy-threat-supply (* 0.65 (max 1 army-supply)))
                        (memq plan-reason '(tvt-rax-techlab-scaling tvt-mech-scaling anti-capital-air t3-ghost-counter t3-liberator-counter post-bo-strategic-goal)))
                   (max 420.0 u-after-gas-lock)]
                  [(and is-timing-plan?
                        (or (and (not under-attack?) (<= enemy-threat-supply 0))
                            answers-aa-or-det?))
                   (max plan-weight u-after-gas-lock)]
                  [gas-unlock-tech-boost? (max plan-weight 445.0 u0)]
                  [inject-queen-boost?
                   (if (and (hash? open-facility-slots) (not under-attack?) (<= enemy-threat-supply 0))
                       (max 440.0 u0)
                       (max 225.0 u0))]
                  [(and (eq? cat 'combat-unit)
                        (not under-attack?)
                        (<= enemy-threat-supply 0)
                        (>= army-supply 2))
                   (min 415.0 u-after-gas-lock)]
                  [(and first-robo-under-attack-ok? (>= army-supply 6))
                   (max plan-weight 475.0 u0)]
                  [(and is-repaired-raw? (not is-repaired?))
                   (max 50.0 (- u-after-gas-lock 300.0))]
                  [else u-after-gas-lock]))
              (cond
                [zerg-gas-combat-over-ling?
                 (max u-base
                      (if zerg-gas-combat-above-drones?
                          (case nsym
                            [(corruptor) 514.0]
                            [(hydralisk) 508.0]
                            [(ravager) 505.0]
                            [(roach) 502.0]
                            [else 500.0])
                          (case nsym
                            [(corruptor) 484.0]
                            [(hydralisk) 482.0]
                            [(ravager) 481.0]
                            [(roach) 480.0]
                            [else 479.0])))]
                [(and (eq? race 'Zerg)
                      (eq? nsym 'zergling)
                      (< frame (SC2-SECONDS->FRAMES 270.0))
                      (< workers 34) ; pro-data: early 2-base Zerg drone priority below 34w
                      (not under-attack?)
                      (<= enemy-threat-supply 0)
                      (not under-early-rush-crisis?)
                      (not early-ling-rush-defense-active?)
                      (not early-worker-rush-active?)
                      (not zvz-early-ling-defense-due?)
                      (not zvz-early-ling-wave2-hold?)
                      (not zerg-anti-bio-needs-morph-lings?)
                      (not zerg-unwalled-speedling-punish-due?)
                      (>= (u# 'zergling) (if (eq? enemy-race 'Zerg) 6 4)))
                 (min u-base 440.0)]
                [(and zerg-has-ready-gas-combat-tech?
                      (eq? nsym 'zergling)
                      (not zerg-anti-bio-needs-morph-lings?)
                      (not zerg-unwalled-speedling-punish-due?)
                      (>= gas 25)
                      (>= (u# 'zergling) 8)
                      (not under-early-rush-crisis?)
                      (not early-ling-rush-defense-active?)
                      (not zvz-early-ling-defense-due?)
                      (not zvz-early-ling-wave2-hold?)
                      (not (and (or under-attack? (> enemy-threat-supply army-supply))
                                (< army-supply (min 20 enemy-threat-supply)))))
                 (min u-base 340.0)]
                [(and zerg-has-ready-gas-combat-tech?
                      (eq? nsym 'zergling)
                      (not zerg-anti-bio-needs-morph-lings?)
                      (not zerg-unwalled-speedling-punish-due?)
                      (>= gas 50)
                      (>= (u# 'zergling) 6)
                      (not under-early-rush-crisis?))
                 (min u-base 440.0)]
                [(and (eq? race 'Protoss)
                      (>= protoss-ground-combat-cnt protoss-air-combat-cnt)
                      (memq nsym '(protoss-ground-weapons-1 protoss-ground-weapons-2 protoss-ground-weapons-3
                                   protoss-ground-armor-1 protoss-ground-armor-2 protoss-ground-armor-3)))
                 (max u-base 476.0)]
                [(and (eq? race 'Protoss)
                      (> protoss-ground-combat-cnt protoss-air-combat-cnt)
                      (memq nsym '(protoss-air-weapons-1 protoss-air-weapons-2 protoss-air-weapons-3
                                   protoss-air-armor-1 protoss-air-armor-2 protoss-air-armor-3)))
                 (min u-base 440.0)]
                [early-nat-exp-window? (min u-base 460.0)]
                [else u-base])]))
         (define endgame-lagrangian-delta
           (if (and (>= supply-used SC2-ENDGAME-SUPPLY-PINCH-LO)
                    is-combat-unit-cand?
                    (not cheese-active?))
               (score-unit-endgame-lagrangian
                nsym
                #:supply-used supply-used
                #:minerals minerals
                #:gas gas
                #:mineral-rate live-m-rate-sec
                #:gas-rate live-g-rate-sec)
               0.0))
         (define gas-rich-min-poor-unafford-heavy?
           (and (>= supply-used SC2-ENDGAME-SUPPLY-PINCH-LO)
                (< minerals SC2-ENDGAME-GAS-RICH-MAX-MINERALS)
                (>= gas SC2-ENDGAME-GAS-RICH-MIN-GAS)
                is-combat-unit-cand?
                (not affordable-now?)
                (>= (priority-candidate-min-cost c) 250))) ; physics: >= 250M mineral-heavy unit yields to gas-dense morphs
         (define final-boosted-u
           (cond
             [(and (eq? cat 'expansion)
                   (>= active-bases 2)
                   (not under-attack?)
                   (not under-early-rush-crisis?)
                   (not early-rush-override-active?))
              (compute-expansion-escrow-priority
               boosted-u #:race race
               #:min-base-half-deplete-sec ws-min-half-deplete-sec
               #:expiring-base-count ws-expiring-bases #:depleting-bases ws-depleting-bases
               #:two-base-oversaturated? two-base-oversat-3rd?
               #:post-pressure-rebound? (and active-rebound-3rd? (not terran-2base-rax3-before-3rd-cc?) (not terran-peaceful-5m-scv-first?)
                                             (not (and (eq? race 'Protoss) protoss-3rd-nexus-yields-to-robo?))))]
             [(not (= endgame-lagrangian-delta 0.0))
              (max 10.0 (+ boosted-u endgame-lagrangian-delta))]
             [else boosted-u]))
         (define final-can-esc?
           (and can-esc? (not gas-rich-min-poor-unafford-heavy?)))
         (values final-boosted-u final-can-esc?)]))
         (cond
           [(wd-sym-on-cooldown? nsym)
            (struct-copy priority-candidate c
                         [utility-score (min cand-u 20.0)]
                         [blocking-allowed? #f])]
           [(and in-backoff? (not affordable-now?))
            (struct-copy priority-candidate c
                         [utility-score (min cand-u 20.0)]
                         [blocking-allowed? #f])]
           [research-blocked?
            (struct-copy priority-candidate c
                         [utility-score 0.0]
                         [blocking-allowed? #f])]
           [else
            (struct-copy priority-candidate c
                         [utility-score cand-u]
                         [blocking-allowed? (not (not cand-blk?))])])])))

  (define slice15-adjusted-cands
    (if (and (not opp-cap-air-override?) (eq? loss-recovery-mode 'none))
        all-adjusted-cands
        (for/list ([c (in-list all-adjusted-cands)])
          (define cid (priority-candidate-id c))
          (define csym (normalize-brain-sym cid))
          (define cat (priority-candidate-category c))
          (define prereq-ok? (step-prereqs-ready? cid))
          (define u (priority-candidate-utility-score c))
          (define blk (priority-candidate-blocking-allowed? c))
          (define is-bo?
            (and bo-goal-sym (same-brain-sym? cid bo-goal-sym)))
          (define pnode
            (or (hash-ref plan-next-actions-ht cid #f)
                (hash-ref plan-next-actions-ht (normalize-brain-sym cid) #f)))
          (define is-timing-bo?
            (and pnode
                 (memq (plan-goal-node-reason pnode)
                       '(pro-bo-timing-step bo-goal-repair missing-tech-prereq broken-tech-repair
                         timing-upgrade-plan macro-tech-plan prereq-repair timing-unit-plan
                         expansion-plan army-milestone-plan))
                 #t))
          (define is-rep? (is-repaired-prereq? cid))
          ;; Step 1: Opportunity-cost capital-air-fleet hard override (485..515 counters, -140 ground non-counters)
          (define sit-aa-capped-here?
            (let ([cap (hash-ref sit-unit-caps csym #f)])
              (or (eq? (hash-ref sit-penalties csym #f) 'aa-supply-over-cap)
                  (and (exact-integer? cap) (u? csym) (>= (u# csym) cap)))))
          (define-values (u1 blk1)
            (if opp-cap-air-override?
                (let ([cap-u (and (or (not (eq? race 'Zerg))
                                      (not (memq csym '(infestation-pit hive viper zerg-flyer-armor-2)))
                                      zerg-cap-air-6corruptor-tech-due?)
                                  (hash-ref cap-air-boost-table csym #f))])
                  (cond
                    [(and terran-need-3rd-cc-over-tech-air? (memq csym '(cyclone viking-fighter)))
                     (values (min u 460.0) #f)]
                    [(and terran-3rd-cc-urgent-rescue-now? (eq? csym 'thor))
                     (values (min u 700.0) #f)]
                    [(and protoss-anti-tempest-defer-beacon? (eq? csym 'fleet-beacon))
                     (values (min u 495.0) #f)]
                    [(and protoss-anti-tempest-vr-capped? (eq? csym 'void-ray))
                     (values (min u 35.0) #f)]
                    [(zerg-heavy-air-frozen-sym? csym)
                     (values (min u 120.0) #f)]
                    [(zerg-turtle-mech-curb-ground? csym)
                     (values (min u 440.0) #f)]
                    [(protoss-turtle-mech-curb-stalker? csym)
                     (values (min u 435.0) #f)]
                    [(l86-gas-rich-defer-extra-gas? csym)
                     (values (min u 60.0) #f)]
                    [(and zerg-air-hydraden-before-spire? (eq? csym 'hydralisk-den))
                     (values (max u 1620.0) #t)]
                    [(and zerg-air-hydraden-before-spire? (eq? csym 'spire))
                     (values (min u 1350.0) #f)]
                    [(zerg-cap-air-defer-gas-drain-sym? csym)
                     (values (min u 380.0) #f)]
                    [(and (eq? csym 'sentry) #t)
                     (values (min u 480.0) #f)]
                    [(and cap-u (not sit-aa-capped-here?))
                     (values (max u cap-u)
                             (and (not (and (eq? csym 'queen) (or queen-non-blocking-now? zerg-pause-queen-for-lair?)))
                                  (not (and (memq csym '(lair hive)) (not zerg-townhall-morph-slot-open?)))
                                  (not (and (eq? csym 'stalker) protoss-stalker-nonblocking-now?))
                                  (not (and (eq? race 'Terran)
                                            (or (and (memq csym '(liberator viking-fighter))
                                                     (hash? open-facility-slots)
                                                     (<= open-starport-slots 0))
                                                (and (eq? csym 'starport)
                                                     (>= (tb# 'starport) 1)
                                                     (not terran-air-dom-starport-scale-due?)
                                                     (or (< minerals 200) (< gas 100) (< workers 44))))))
                                  (not (and protoss-aa-stalker-over-heavy-escrow?
                                            (memq csym '(void-ray tempest))
                                            (or (>= minerals 250) (<= open-stargate-slots 0))))
                                  (or prereq-ok? (memq csym '(spire starport stargate fleet-beacon)))))]
                    [(and cap-u sit-aa-capped-here?)
                     (values (min u 35.0) #f)]
                    [(and (memq csym *slice15-cap-air-suppressed-syms*)
                          (memq csym slice15-all-suppressed-units)
                          (not (and cap-air-gas-starved-mineral-sink?
                                    (memq csym '(zergling marine zealot))))
                          (not (and zerg-no-aa-high-bank-combat-fallback?
                                    (memq csym '(roach ravager baneling zergling)))))
                     (values (- u 140.0) #f)] ; governor-param: demote non-exempt ground units under cap-air override
                    [else (values u blk)]))
                (values u blk)))
          ;; Step 2: Loss-recovery mode adjustments (worker / base / army-wipe)
          (define ecd-lr (emergency-cloak-det-boost-info csym))
          (define (slice15-lr-tech-protected? s #:include-det? [include-det? #t])
            (or (early-ling-rush-boost-info s)
                (early-proxy-marauder-boost-info s)
                (and (or keep-lair-aa? zerg-macro-lair-due? zerg-zvt-early-lair-due? zerg-bo-lair-due?
                         zerg-banshee-lair-rush-due? zerg-anti-lib-banshee-lair-due? zerg-zvp-dt-lair-due?
                         enemy-sustain-gnd?) (eq? s 'lair))
                (and terran-anti-ht-archon-ghost-academy-due? (eq? s 'ghost-academy))
                (and (or protoss-anti-mass-caster-active? protoss-pure-tempest-air?)
                     (memq s '(twilight-council templar-archive psi-storm blink robotics-facility robotics-bay extended-thermal-lance)))
                (and enemy-sustain-gnd? (memq s '(hydralisk-den lurker-den factory-techlab barracks-techlab)))
                (and protoss-root-cyber-due? (eq? s 'cybernetics-core))
                (and zerg-post-hatch-pool-due? (eq? s 'spawning-pool))
                (and (or zerg-cap-air-extractor-boost? zerg-midgame-extractor-due?) (eq? s 'extractor))
                (and terran-first-factory-due? (eq? s 'factory))
                (and terran-reaper-oc1-unlock? (eq? s 'orbital-command))
                (and include-det?
                     (or (and (or terran-det-ebay-due? terran-proactive-ebay-due?) (eq? s 'engineering-bay))
                         (and (or zerg-zvp-proactive-spore-due? zerg-reactive-cloak-spore-due? zerg-zvt-late-lair-emergency-spore-due?) (eq? s 'spore-crawler))
                         (and zerg-cloak-air-hydraden-due? (eq? s 'hydralisk-den))))))
          (define-values (u2 blk2)
            (cond
              [(and zero-townhall-rebuild-due? (eq? csym race-expand-sym))
               (values (max u1 2500.0) #t)]
              [(and (memq csym '(lair hive)) (not zerg-townhall-morph-slot-open?))
               (values (min u1 300.0) #f)]
              [(and (memq csym '(overseer extractor)) zerg-tight-supply-block-preempt?)
               (values (min u1 300.0) #f)]
              [ecd-lr
               (values (max u1 (car ecd-lr))
                       (and (cdr ecd-lr) (not supply-preempt-now?) (cand-can-escrow? cid)))]
              [else
               (case loss-recovery-mode
              [(worker-loss-recovery)
               (cond
                 [(and (eq? race 'Protoss)
                       (>= workers 22) ; pro-data: 2-base Robo tech unlock floor
                       (rb? 'robotics-bay)
                       (or (and (eq? csym 'immortal) (= (u# 'immortal) 0) (rb? 'robotics-facility))
                           (and (eq? csym 'colossus)
                                (>= (u# 'immortal) 1)
                                (= (u# 'colossus) 0)
                                (not (step-already-satisfied? 'extended-thermal-lance)))
                           (and (eq? csym 'extended-thermal-lance) (>= (u# 'colossus) 1))))
                  (values (max u1 500.0) #t)]
                 [(and (not (and under-early-rush-crisis? (< army-supply 6)))
                       (not early-cheese-flood-active?)
                       (or (and (eq? csym slice15-worker-sym)
                                (or (not (eq? race 'Zerg))
                                    (< workers 44) ; pro-data: 2-base Zerg worker recovery ceiling
                                    zerg-army-step-ok?))
                           (and (eq? race 'Zerg)
                                (eq? csym 'queen)
                                (not zerg-pause-queen-for-lair?)
                                (not (and (or under-attack? (> enemy-threat-supply 2)) (< army-supply 4)))
                                (not (and (not (or eff-req-aa? keep-spire-aa? enemy-cap-air? zvp-stargate-threat?))
                                          (or under-attack? (> enemy-threat-supply army-supply))))
                                (< (u# 'queen) desired-queens))
                           (and (eq? race 'Terran)
                                (eq? csym 'orbital-command)
                                (rb? 'barracks)
                                (< (tb# 'orbital-command) active-bases))))
                  (values (if (eq? cat 'supply) u1 (max u1 498.0))
                          (not (and (eq? csym 'queen) (or queen-non-blocking-now? zerg-pause-queen-for-lair?))))]
                 [(and lr-boost-static-def?
                       (memq csym slice15-mineral-def-syms)
                       (or (not (memq csym '(spore-crawler missile-turret photon-cannon)))
                           eff-req-aa?
                           eff-req-det?)
                       (< (tb# csym) (max 1 active-bases)))
                  (values (max u1 496.0)
                          (and prereq-ok?
                               (not (and (memq csym '(spore-crawler missile-turret photon-cannon)) (>= (tb# csym) 1)))))]
                 [(and lr-preempt-greedy-tech?
                       (not opp-cap-air-override?)
                       (not (slice15-lr-tech-protected? csym))
                       (slice15-nonessential-tech-preemptable? c is-rep? is-bo? is-timing-bo? workers lr-boost-static-def?))
                  (values (min u1 140.0) #f)]
                 [else (values u1 blk1)])]
              [(base-loss-recovery)
               (cond
                 [(and (eq? csym race-expand-sym)
                       slice15-defense-stabilized?
                       (not early-ling-rush-defense-active?)
                       (not early-proxy-marauder-rush-active?))
                  (values (max u1 492.0) #t)]
                 [(and (not slice15-defense-stabilized?)
                       lr-boost-static-def?
                       (memq csym slice15-choke-def-syms)
                       (not (and (eq? csym 'spine-crawler) zerg-suppress-spine-vs-air?))
                       (or (not (memq csym '(spore-crawler missile-turret)))
                           eff-req-aa?
                           eff-req-det?)
                       (< (tb# csym) 2))
                  (values (max u1 494.0)
                          (and prereq-ok?
                               (not (and (memq csym '(spore-crawler missile-turret photon-cannon)) (>= (tb# csym) 1)))))]
                 [(and lr-preempt-greedy-tech?
                       slice15-defense-stabilized?
                       (not opp-cap-air-override?)
                       (not (slice15-lr-tech-protected? csym))
                       (slice15-nonessential-tech-preemptable? c is-rep? #f is-timing-bo? workers #t))
                  (values (min u1 140.0) #f)]
                 [else (values u1 blk1)])]
              [(army-wipe-counter-pivot-recovery)
               (define w-counter-u (hash-ref wipe-counter-boost-table csym #f))
               (cond
                 [(and (memq csym slice15-choke-def-syms)
                       (not (and (eq? csym 'spine-crawler) zerg-suppress-spine-vs-air?))
                       (not (and (eq? csym 'bunker) (< (u# 'marine) 2)))
                       (or (not (memq csym '(spore-crawler missile-turret)))
                           eff-req-aa?
                           eff-req-det?)
                       (< (tb# csym)
                          (case csym
                            [(photon-cannon) (if (or eff-req-aa? eff-req-det? enemy-cloaked-threat-active?) (min 2 active-bases) 1)]
                            [(shield-battery) protoss-shield-battery-hard-cap]
                            [(spine-crawler) 2]
                            [(spore-crawler) (max 1 active-bases)]
                            [(bunker) terran-bunker-cap]
                            [(missile-turret) terran-missile-turret-cap]
                            [else (min 4 (max 2 active-bases))])))
                  (values (max u1 494.0)
                          (and prereq-ok?
                               (not (and (memq csym '(spore-crawler missile-turret photon-cannon)) (>= (tb# csym) 1)))))]
                 [(and (not opp-cap-air-override?) w-counter-u)
                  (values (max u1 w-counter-u)
                          (and prereq-ok?
                               (not (and (eq? csym 'ravager) (< gas 75) (>= open-larva-cnt 3)))
                               (not (eq? csym 'sentry))))]
                 [(and (memq csym wipe-suppressed-units)
                       (memq csym slice15-all-suppressed-units)
                       (not (and opp-cap-air-override?
                                 (memq csym *slice15-cap-air-suppressed-syms*))))
                  (values (- u1 130.0) #f)] ; governor-param: demote non-exempt units during army-wipe pivot
                 [(and (not (hash-has-key? cap-air-boost-table csym))
                       (not w-counter-u)
                       (not (slice15-lr-tech-protected? csym #:include-det? #f))
                       (slice15-nonessential-tech-preemptable? c is-rep? #f #f workers #t))
                  (values (min u1 130.0) #f)]
                  [else (values u1 blk1)])]
               [else (values u1 blk1)])]))
          (define-values (u2-final blk2-final)
            (cond
              [(and zero-townhall-rebuild-due? (eq? csym race-expand-sym))
               (values (max u2 2500.0) #t)]
              [(regime-slice15-defer-cap csym) => (lambda (cap) (values (min u2 cap) #f))]
              [else (values u2 blk2)]))
          (struct-copy priority-candidate c
                       [utility-score u2-final]
                       [blocking-allowed? blk2-final]))))

  (define arbiter-bo-early-lock?
    (and bo-raw-goal
         (<= (pro-bo-goal-min-supply bo-raw-goal) 19)))
  (define arbiter-p0-safe-window?
    (and (not supply-lockout-active?)
         (not emergency-supply-deficit-active?)
         (not zero-townhall-rebuild-due?)
         (not early-worker-rush-active?)
         (not under-early-rush-crisis?)
         (not arbiter-bo-early-lock?)))
  (define arbiter-gas-boost-due?
    (and arbiter-p0-safe-window?
         (exact-integer? arbiter-gas-overrides)
         (>= arbiter-gas-overrides 3)
         (< gas 150)
         (< total-gas-bldgs (* 2 (max 1 active-bases)))))
  (define arbiter-primary-prod-sym
    (case race
      [(Zerg) 'hatchery]
      [(Protoss) 'gateway]
      [else 'barracks]))
  (define arbiter-fac-boost-due?
    (and arbiter-p0-safe-window?
         (exact-integer? arbiter-fac-overrides)
         (>= arbiter-fac-overrides 4)
         (>= minerals 400)
         (not under-attack?)))
  (define arbiter-adjusted-cands
    (if (or arbiter-gas-boost-due? arbiter-fac-boost-due?)
        (for/list ([c (in-list slice15-adjusted-cands)])
          (define csym (normalize-brain-sym (priority-candidate-id c)))
          (define u (priority-candidate-utility-score c))
          (cond
            [(and arbiter-gas-boost-due?
                  (> u 0.0)
                  (eq? csym gas-bldg-sym))
             (struct-copy priority-candidate c [utility-score (+ u 20.0)])]
            [(and arbiter-fac-boost-due?
                  (> u 0.0)
                  (eq? csym arbiter-primary-prod-sym))
             (struct-copy priority-candidate c [utility-score (+ u 20.0)])]
            [else c]))
        slice15-adjusted-cands))

  ;; 5. Filter out candidates that are ALREADY satisfied (e.g. researched/pending upgrades or unique buildings)
  ;;    and deduplicate by canonical candidate `id` (keeping highest utility).
  (define seen-ids (make-hasheq))
  (define active-cands
    (filter (lambda (c)
              (define id (priority-candidate-id c))
              (define cid (normalize-brain-sym id))
              (and (not (hash-has-key? seen-ids cid))
                   (not (step-already-satisfied? cid))
                   (begin (hash-set! seen-ids cid #t) #t)))
            (sort arbiter-adjusted-cands > #:key priority-candidate-utility-score)))

  (define sorted-cands active-cands)

  ;; Mutable simulation ledger for this frame's scheduling pass
  (define rem-min minerals)
  (define rem-gas gas)
  (define rem-sup (max 0 supply-left))
  (define rem-slots
    (if (hash? open-facility-slots)
        (let ([h (hash-copy open-facility-slots)])
          (when (> (hash-ref h 'warp-gate 0) 0)
            (hash-set! h 'gateway (+ (hash-ref h 'gateway 0) (hash-ref h 'warp-gate 0)))
            (hash-set! h 'warp-gate 0))
          h)
        #f))
  (define reserved-slots '())
  (define seen-tech-counts (make-hasheq))
  (define seen-unit-counts (make-hasheq))
  (define used-morph-slots (make-hasheq))
  (define worker-build-escrowed? #f)
  (define min-floor 0)
  (define pt-disjoint-th-worker-active?
    (and (memq race '(Terran Protoss))
         (< workers worker-cap-now)
         (or (not cheese-active?) (< workers cheese-worker-cap))
         (slot-open? 'townhall)
         (not supply-preempt-now?)
         (not supply-lockout-active?)
         (not zero-townhall-rebuild-due?)
         (not early-worker-rush-active?)
         (not early-worker-rush-pause-workers?)
         (not protoss-12pool-pause-probe-for-zealot?)
         (not severe-home-crisis-throttle-workers?)
         (not late-1base-commit-pause-units?)
         (not protoss-air-cloak-raid-pause-probes?)
         (not (and under-early-rush-crisis? (< army-supply 6)))
         (not (and early-ling-rush-defense-active? (<= army-supply 4)))
         (not (and early-proxy-marauder-rush-active? (< army-supply 8)))
         (not (and terran-early-rush-hold? (< army-supply 6)))
         (not protoss-early-breach-zealot-due?)
         (not protoss-early-breach-no-tech?)
         (not (and (or under-attack? (> enemy-threat-supply 2))
                   (<= army-supply 2)))))
  (define gas-floor 0)
  (define scheduled-cands '())
  (define reserved-cand #f)
  (define reserved-tier 'T2)
  (define reserved-slot 'worker)
  (define reserved-slack #f)
  (define reserved-gas-blocked? #f)
  (define reserved-emergency-gas-near-ready? #f)
  (define protected-core-gas-syms
    '(colossus siege-tank robotics-bay robotics-facility spire lair immortal warp-prism))
  (define decision-entries '())
  (define escrowed-entries '())

  ;; Survival-emergency predicate: only genuine survival emergencies may preempt a higher-ranked non-T0 escrow.
  (define (cand-survival-emergency? csym cat)
    (or (eq? cat 'supply)
        (and zero-townhall-rebuild-due? (eq? csym race-expand-sym))
        (and (emergency-cloak-det-boost-info csym) #t)
        (and (memq csym '(overseer observer raven))
             (= (u# csym) 0)
             (or requires-detection? (and (hash? enemy-u-counts) (eu? 'observer))))
        (and early-worker-rush-active? (memq csym '(zergling spine-crawler marine zealot)))
        (and early-ling-rush-defense-active? (<= army-supply 8) (early-ling-rush-boost-info csym))
        (and early-proxy-marauder-rush-active? (< army-supply 12) (early-proxy-marauder-boost-info csym))
        (and (or protoss-early-breach-zealot-due? protoss-early-rush-zealot-first?) (eq? csym 'zealot))
        (and terran-early-ground-rush-survival-due? (< army-supply 10) (memq csym '(hellion marine bunker)))))

  ;; Single declarative tier classifier feeding Time-Horizon Slack Escrow (`lib/econ/escrow-engine.rkt`)
  (define (cand-escrow-tier csym cat u-score)
    (cond
      [(cand-survival-emergency? csym cat) 'T0]
      [(and (eq? cat 'expansion)
            (<= total-townhalls-incl-pending 1)
            (not (and protoss-nat-probe-interleave?
                      (not late-1base-commit-expand-due?)
                      (eq? csym 'nexus)
                      (< rem-min (if pvp-early-nat-nexus-due? 220 260)))) ; governor-param: PvP vs PvT/PvZ nat probe interleave
            (not (and (eq? race 'Terran)
                      (eq? csym 'command-center)
                      (not terran-1base-nat-cc-lock?)
                      (not late-1base-commit-expand-due?)
                      (< rem-min 175)))) ; governor-param: 1-base CC midgame gate
       'T0]
      [(and (eq? race 'Terran)
            (or (and (eq? csym 'orbital-command) terran-orbital-1-urgent?)
                (and (eq? csym 'factory) terran-111-factory-due? (>= gas 75) (>= minerals 100)) ; physics: gas+min ready
                (and (eq? csym 'starport)
                     (or (and terran-111-starport-due? (>= gas 75) (>= minerals 100)) ; physics: gas+min ready
                         (and terran-det-starport-due? (>= enemy-banshee-cnt 2))))
                (and (eq? csym 'factory-techlab) terran-tvt-factl-priority-due?)
                (and (eq? csym 'siege-tank)
                     (or terran-tvt-tank1-hard-lock?
                         (and (or terran-111-tvt-tank-due? terran-tvt-tank4-lock-due?) (< (u# 'siege-tank) 2) (>= gas 90)))) ; physics: tank gas near-ready
                (and (eq? csym 'viking-fighter) terran-det-viking-due?
                     (or (>= enemy-banshee-cnt 2) terran-enemy-banshee-starport-tl?))
                (and (eq? csym 'command-center)
                     (or terran-1base-nat-cc-lock?
                         late-1base-commit-expand-due?
                         (and (not under-attack?)
                              (>= army-supply 16) ; pro-data: 16 army supply defended 2-base floor
                              (or terran-4th-cc-due?
                                  (and terran-3rd-cc-due? (>= workers 42) (>= rem-min terran-3rd-cc-min-floor)))))))) ; physics: >=42 SCVs saturates 2 bases (32M+10G)
       'T0]
      [(and (eq? race 'Protoss)
            (or (and (eq? csym 'gateway)
                     (or protoss-first-gateway-due?
                         (and protoss-banshee-gate3-due?
                              (if protoss-active-air-cloak-raid? (>= workers 4) (>= workers 20))))) ; physics: 1-base saturated economy (16m+4g)
                (and (eq? csym 'cybernetics-core) protoss-root-cyber-due?)
                (and (eq? csym 'stalker)
                     protoss-urgent-aa-reaper-stalker-due?
                     (if protoss-active-air-cloak-raid? (>= workers 4) (>= workers 20))) ; physics: 1-base saturated economy (16m+4g)
                (and (eq? csym 'colossus) protoss-colossus-core2-due? (>= gas (if (= (u# 'colossus) 0) 60 100))) ; physics: core colossus gas
                (and (eq? csym 'stargate) protoss-anti-tempest-stargate-due?)
                (and (eq? csym 'fleet-beacon) protoss-anti-tempest-fleet-beacon-due?
                     (or (not (rb? 'twilight-council)) protoss-blink-done-or-twilight-busy?)) ; physics: withhold T0 FleetBeacon before Blink on ready Twilight
                (and (eq? csym 'nexus) (or late-1base-commit-expand-due? protoss-3rd-nexus-oversat-urgent?))))
       'T0]
      [(and (eq? race 'Zerg)
            (or (and (eq? csym 'spire) zerg-cap-air-spire-due? (>= gas 120)) ; physics: spire gas near-ready
                (and (eq? csym 'lair)
                     (or zerg-banshee-lair-rush-due? zerg-zvp-dt-lair-due? zerg-air-lair-remorph-due?))
                (and (eq? csym 'hydralisk-den) (or zerg-mass-air-aa-tech-due? zerg-zvt-banshee-aa-rush?))))
       'T0]
      [(and (eq? csym 'robotics-bay) protoss-pvt-midgame-chargelot-due? (< (u# 'zealot) 6))
       'T2]
      [(memq csym protected-core-gas-syms) 'T1]
      [else (macro-game-plan-tier-for-category cat #f)]))

  (for ([c (in-list sorted-cands)]
        [rank-idx (in-naturals 1)])
    (define id (priority-candidate-id c))
    (define csym (normalize-brain-sym id))
    (define cat (priority-candidate-category c))
    (define act (priority-candidate-action c))
    (define m-cost (priority-candidate-min-cost c))
    (define g-cost (priority-candidate-gas-cost c))
    (define s-cost (priority-candidate-supply-cost c))
    (define u-score (priority-candidate-utility-score c))
    (define blk-ok? (eq? (priority-candidate-blocking-allowed? c) #t))
    (define node (lookup-sc2-tech-node id))
    (define pslot (if node (sc2-tech-node-producer-slot node) 'worker))

    ;; Strict singleton (== 0) and upgrade-bay (<= 2) deduplication across existing+pending+same-frame.
    (define existing-tech-cnt (tb# csym))
    (define sched-tech-cnt (hash-ref seen-tech-counts csym 0))
    (define cheese-bldg-not-yet-due?
      (and cheese-opening-lock?
           (> frame 0)
           (not (memq cat '(supply worker combat-unit)))
           (not (memq csym (cheese-build-spec-proxy-buildings eff-cheese-spec)))
           (let* ([el-sec (/ (exact->inexact frame) 22.4)]
                  [next-cnt (add1 (if (eq? cat 'expansion)
                                      (+ total-townhalls-incl-pending sched-tech-cnt)
                                      (+ existing-tech-cnt sched-tech-cnt)))]
                  [steps (build-order-spec-steps (cheese-build-spec-bo-spec eff-cheese-spec))]
                  [matching (filter (lambda (g)
                                      (and (memq (pro-bo-goal-kind g) '(build expand morph))
                                           (eq? (normalize-brain-sym (normalize-cheese-bo-sym (pro-bo-goal-target-sym g)))
                                                csym)
                                           (>= (pro-bo-goal-target-count g) next-cnt)))
                                    steps)])
             (and (pair? matching)
                  (let ([earliest-sec (apply min (map (lambda (g) (exact->inexact (pro-bo-goal-target-sec g))) matching))])
                    (and (> earliest-sec 0.0)
                         (< el-sec (- earliest-sec 20.0))))))))
    (define (tcap? cap) (< (+ existing-tech-cnt sched-tech-cnt) cap))
    (define (ucap? sym cap) (< (+ (u# sym) (hash-ref seen-unit-counts sym 0)) cap))
    (define tech-cap-ok?
      (cond
        [(or (and cheese-active? (eq? cat 'expansion) (>= (+ total-townhalls-incl-pending sched-tech-cnt) cheese-max-bases))
             cheese-bldg-not-yet-due?
             (and cheese-active? (not (eq? cat 'supply)) (not (eq? cat 'worker)) (not (is-repaired-prereq? id))
                  (not (and under-attack? (memq csym '(spine-crawler spore-crawler bunker missile-turret photon-cannon shield-battery))))
                  (not (and zerg-lifted-terran-closeout? (memq csym '(lair spire mutalisk corruptor))))
                  (not (hash-ref cheese-allowed-syms csym #f)) (not (hash-ref cheese-allowed-syms id #f)))
             (wd-sym-on-cooldown? csym)
             (refusal-active? ws-physical-refusals csym frame)
             (zerg-2base-3rd-hatch-deferred-sym? csym)
             (step-shared-defer-blocked? csym)
             (and (eq? race 'Protoss) (not (emergency-cloak-det-boost-info csym))
                  (or (and protoss-forge-gated-off? (eq? csym 'forge))
                      (and protoss-defer-forge-robobay? (memq csym '(forge robotics-bay templar-archive)))))
             (protoss-early-2nd-t2-tech-deferred?
              csym (+ (hash-ref seen-tech-counts 'robotics-facility 0) (hash-ref seen-tech-counts 'twilight-council 0)
                      (hash-ref seen-tech-counts 'stargate 0)
                      (if (ormap (lambda (ee) (memq (normalize-brain-sym (cadddr ee)) '(robotics-facility twilight-council stargate)))
                                 escrowed-entries) 1 0)))
             (zerg-quad-tech-deferred-sym? csym)
             (and zerg-zvz-rush-suppress-t15-tech?
                  (or (eq? csym 'roach-warren)
                      (and (eq? csym 'baneling-nest) (not zerg-zvz-ling-flood-bn-allowed?))))
             (and terran-pure-ling-flood-reactor-mode?
                  (memq csym '(factory-techlab barracks-techlab)))
             (zerg-heavy-air-frozen-sym? csym)
             (and zerg-heavy-air-ov-capped? (eq? csym 'overlord))
             (and terran-tvt-tank1-hard-lock? (eq? csym 'starport) (not terran-det-starport-due?) (not terran-air-dom-starport-scale-due?) (< minerals 300)) ; physics: Tank(150M) + Starport(150M)
             (and terran-tvt-tank4-gas-lock?
                  (or (and (eq? csym 'armory) (< gas 250) ; physics: Tank(125G) + Armory(100G) gas lock
                           (not (and (>= frame (SC2-SECONDS->FRAMES 450.0))
                                     (or (has-upgrade-sym? 'terran-infantry-weapons-1 researched-upgrades)
                                         (has-upgrade-sym? 'terran-infantry-weapons-1 pending-upgrades)))))
                      (and (eq? csym 'engineering-bay) (>= (+ existing-tech-cnt sched-tech-cnt) 1))))
             (step-terran-reaper-defer-tech? csym)
             (and protoss-early-flood-defer-robo? (eq? csym 'robotics-facility))
             (protoss-early-mass-reaper-deferred-tech-sym? csym)
             (and protoss-pvz-mass-roach-immortal-lock? (memq csym '(twilight-council forge robotics-bay)))
             (and l85-protoss-rush-immortal-first?
                  (or (memq csym '(twilight-council robotics-bay templar-archive dark-shrine))
                      (and (eq? csym 'forge) (not l85-protoss-confirmed-cloak-or-mine?))))
             (and (l85-tvp-proxy-defer-sym? csym)
                  (memq csym '(engineering-bay starport factory-techlab barracks-techlab barracks-reactor armory stimpack combat-shield concussive-shells)))
             (and (l85-tvz-roach-tank-defer-sym? csym) (memq csym '(armory barracks-reactor starport-reactor stimpack starport starport-techlab)))
             (home-crisis-suppressed-tech-or-exp-sym? csym)
             (and terran-defer-ghost-acad-any? (eq? csym 'ghost-academy))
             (and (eq? race 'Protoss) (eq? csym 'robotics-bay) (= active-bases 2) (not protoss-2base-robo-bay-timing-ok?) (< minerals 500)) ; governor-param: 2-base RoboBay mineral gate
             (and terran-tvt-defer-4th-cc? (eq? csym 'command-center))
             (and terran-anti-mass-reaper-active?
                  (< minerals 600) ; physics: 600M surplus bank floor before unescorted 3rd+ CommandCenter
                  (or (>= total-townhalls-incl-pending 2)
                      (and (= total-townhalls-incl-pending 1) (or under-attack? (< army-supply 8) (= (tb# 'bunker) 0)))) ; physics: unlock 2nd CC once stabilized
                  (eq? csym 'command-center))
             (and (memq csym '(nexus command-center)) (>= total-townhalls-incl-pending 3) (< minerals 1000) ; governor-param: 3+ base concurrent expand gate
                  (or (> pending-townhalls-cnt 0)
                      (> (- (max eff-th-total-cnt total-townhalls-incl-pending)
                            (for/sum ([s (in-list '(nexus command-center orbital-command planetary-fortress))]) (hash-ref ready-bldg-counts s 0))) 0)
                      (and (eq? csym 'nexus) (< army-supply 22) (not protoss-l86-late-nexus-due?))))
             (step-zerg-2base-t15-blocked? csym (hash-ref seen-tech-counts 'roach-warren 0) (hash-ref seen-tech-counts 'baneling-nest 0))) #f]
        [(eq? csym 'hatchery)
         (< (+ total-townhalls-incl-pending sched-tech-cnt)
            (cond [(and zerg-5th-6th-hatch-anti-turtle-due? (>= total-townhalls-incl-pending 5)) 6]
                  [zerg-5th-6th-hatch-anti-turtle-due? 5]
                  [(and l86-safe-expand-env? (>= army-supply 45)
                        (or (>= frame (SC2-SECONDS->FRAMES 750.0)) (>= ws-depleting-bases 2) l86-anti-turtle-expand-pressure?)) 7]
                  [(and l86-safe-expand-env? (>= army-supply 45)) 6]
                  [(>= army-supply 45) 5] [else 4]))]
        [(eq? csym 'spire)
         (and (not (and zvz-no-enemy-air-combat?
                        (not (and bo-goal-sym (same-brain-sym? 'spire bo-goal-sym)))))
              (= (+ (tb# 'spire) (tb# 'greater-spire) sched-tech-cnt) 0))]
        [(eq? csym 'cybernetics-core) (< (+ (max existing-tech-cnt (rb# 'cybernetics-core)) sched-tech-cnt) protoss-cyber-core-cap)]
        [(memq csym SC2-SINGLETON-TECH-BUILDINGS) (and (not (singleton-tech-exists? csym)) (= sched-tech-cnt 0))]
        [(eq? csym 'forge) (tcap? step-forge-cap)]
        [(eq? csym 'engineering-bay) (< (+ (max existing-tech-cnt (rb# 'engineering-bay)) sched-tech-cnt) terran-ebay-cap)]
        [(memq csym SC2-DUAL-CAP-TECH-BUILDINGS) (tcap? 2)]
        [(eq? csym 'gateway)
         (tcap? (cond [(and early-worker-rush-active? (< (u# 'zealot) 3)) 1]
                      [protoss-12pool-2gate-cap-active? 2] [pvp-nat-defer-gate3-cannon2? 2]
                      [protoss-gw-core-tech-hold-active? 4] [else protoss-gw-army-cap-now]))]
        [(memq csym '(extractor refinery assimilator))
         (tcap? (if (and (eq? csym 'assimilator) protoss-confirmed-banshee-or-sptl? (< (u# 'stalker) protoss-urgent-aa-stalker-target))
                    (min 2 eff-gas-bldg-cap) eff-gas-bldg-cap))]
        [(eq? csym 'barracks-techlab) (tcap? desired-rax-tl)]
        [(eq? csym 'barracks)
         (cond [(and early-worker-rush-active? (< (u# 'marine) 4)) (tcap? 1)]
               [(and terran-anti-mass-reaper-active? (< minerals 600)) (tcap? 2)] ; pro-data: suppress naked 3rd+ Rax <600M under mass Reapers
               [terran-tvt-rax-cap-for-tanks? (tcap? 2)]
               [(and (<= active-bases 2) (<= total-townhalls-incl-pending 2) (< minerals 800)) (tcap? 4)] ; governor-param: 2-base Barracks ceiling
               [(and (<= total-townhalls-incl-pending 2) (< minerals 1200)) (tcap? 5)] ; governor-param: 2-base high-bank Barracks ceiling
               [(and (<= total-townhalls-incl-pending 3) (< minerals 600)) (tcap? 6)] ; governor-param: 3-base Barracks ceiling before 4th CC
               [(< minerals 1000) (tcap? 8)] ; governor-param: 4+ base Barracks ceiling
               [else (not (zero-worker-suppressed-bldg? csym cat act))])]
        [(zero-worker-suppressed-bldg? csym cat act) #f]
        [(and terran-maxed-suppress-extra-prod? (memq csym '(factory starport)) (>= existing-tech-cnt 1)) #f]
        [(eq? csym 'factory)
         (and (not terran-tvp-block-2nd-factory?) (not terran-block-extra-factory-before-techlab1?)
              (tcap? (max desired-factories (goal-target-count-for 'factory))))]
        [(eq? csym 'factory-techlab) (tcap? (max terran-tvt-factl-target (goal-target-count-for 'factory-techlab)))]
        [(eq? csym 'starport)
         (let ([raw-sp-cap (max 1 (if (and (eq? race 'Terran) (or enemy-cap-air? enemy-air-dominated-now?))
                                      (if (>= active-bases 3) 3 2) (goal-target-count-for 'starport)))])
           (tcap? (if (and (eq? race 'Terran) (eq? enemy-race 'Terran) (not enemy-heavy-cap-air?)) (min 2 raw-sp-cap) raw-sp-cap)))]
        [(eq? csym 'starport-reactor)
         (tcap? (max 1 (if (and (eq? race 'Terran) (or enemy-cap-air? enemy-air-dominated-now?))
                           (if (>= active-bases 3) 2 1) (goal-target-count-for 'starport-reactor))))]
        [(eq? csym 'stargate)
         (tcap? (max 1 (if (and (eq? race 'Protoss) (or enemy-cap-air? protoss-anti-tempest-pvp-due? enemy-swarm-host-active?) (>= active-bases 2))
                           2 (goal-target-count-for 'stargate))))]
        [(eq? csym 'robotics-facility)
         (let ([raw-robo-cap (max 1 (if protoss-pvt-2nd-robo-due? 2 (goal-target-count-for 'robotics-facility)))])
           (tcap? (if (and (eq? race 'Protoss) (not (or (>= army-supply 22) (>= minerals 550)))) (min 1 raw-robo-cap) raw-robo-cap)))] ; governor-param: 2nd Robo army/bank gate
        [(eq? csym 'spore-crawler) (tcap? step-spore-crawler-cap)]
        [(eq? csym 'spine-crawler)
         (and (not zerg-suppress-spine-vs-air?)
              (not (and early-worker-rush-active? (eq? race 'Zerg) (< (u# 'zergling) 6)))
              (tcap? (if (and zerg-zvt-banshee-aa-rush? (< (u# 'hydralisk) zerg-banshee-hydra-target) (< enemy-ground-combat-cnt 10)) 1 2)))]
        [(eq? csym 'shield-battery)
         (and (not protoss-peaceful-pvt-no-static-def?)
              (tcap? (if (and protoss-confirmed-banshee-or-sptl? (< (u# 'stalker) protoss-urgent-aa-stalker-target)) 1 protoss-shield-battery-hard-cap)))]
        [(eq? csym 'bunker) (tcap? terran-bunker-cap)]
        [(eq? csym 'photon-cannon)
         (and (not protoss-peaceful-pvt-no-static-def?)
              (tcap? (cond [pvp-nat-defer-gate3-cannon2? 1]
                           [(or eff-req-aa? eff-req-det? enemy-cap-air? enemy-cloaked-threat-active?) (min 3 (max 1 active-bases))]
                           [else 1])))]
        [(eq? csym 'missile-turret) (tcap? terran-missile-turret-cap)]
        [(eq? csym 'sensor-tower) (tcap? (if (>= active-bases 4) 2 1))]
        [else #t]))
    (define unit-cap-ok?
      (and
       (not (protoss-banshee-hard-block-sym? csym))
       (not (protoss-colossus-core2-robo-block-sym? csym))
       (not (and l85-protoss-rush-immortal-first?
                 (or (and (eq? csym 'observer) (not l85-protoss-confirmed-cloak-or-mine?)) (eq? csym 'warp-prism))))
       (not (and protoss-pvt-peaceful-no-pre-cyber-zealot? (eq? csym 'zealot)))
       (not (and l85-protoss-proxy-def-active? (eq? enemy-race 'Terran) (rb? 'cybernetics-core) (>= gas 50) (< minerals 300) (< (u# 'immortal) 2) ; physics: Immortal(275M) proxy floor
                 (or (and (eq? csym 'zealot) (>= (u# 'zealot) 1)) (and (eq? csym 'adept) (>= (u# 'adept) 1)))))
       (not (and (l85-tvp-proxy-defer-sym? csym) (memq csym '(siege-tank medivac widow-mine hellion marauder))))
       (not (and (l85-tvz-roach-tank-defer-sym? csym) (memq csym '(widow-mine hellion viking-fighter))))
       (not (and late-1base-commit-pause-units? (memq csym '(marine scv zealot stalker probe))))
       (sg-unit-allowed? csym #f (hash-ref seen-unit-counts csym 0))
       (not (and (eq? cat 'combat-unit) (memq csym slice15-all-suppressed-units)
                 (not (and cap-air-gas-starved-mineral-sink? (memq csym '(zergling marine zealot))))
                 (not (and zerg-no-aa-high-bank-combat-fallback? (memq csym '(roach ravager baneling zergling))))
                 (or opp-cap-air-override? (< minerals 650)))) ; governor-param: high-bank suppressed unit release
       (case csym
         [(queen) (and (not (and zerg-2base-queen-yield-for-3rd-hatch? (< minerals 450))) ; physics: Hatchery(275M) + Queen(175M)
                       (ucap? 'queen desired-queens))]
         [(observer) (ucap? 'observer protoss-observer-cap)]
         [(phoenix) (< (+ protoss-phoenix-cnt (hash-ref seen-unit-counts 'phoenix 0)) protoss-phoenix-cap)]
         [(raven) (ucap? 'raven (if (or eff-req-det? enemy-cloaked-threat-active? (>= active-bases 2)) 2 1))]
         [(warp-prism) (ucap? 'warp-prism protoss-warp-prism-cap)]
         [(colossus) (ucap? 'colossus (if (>= (eu# 'viking-fighter) 5) 1 4))]
         [(disruptor) (ucap? 'disruptor (if (eq? enemy-race 'Protoss) 4 3))]
         [(mothership) (ucap? 'mothership 1)]
         [(viper) (ucap? 'viper 4)]
         [(void-ray) (not protoss-pure-tempest3-vr-zero-cap?)] ; physics: >=3 pure Tempests deal 52 anti-Massive dmg at 14t vs Void Rays
         [(zealot)
          (and (not (and protoss-gas-rich-suppress-zealot? (not enemy-swarm-host-active?) (< minerals 225))) ; physics: Stalker(125M) + Zealot(100M)
               (not protoss-anti-roach-hydra-suppress-zealot?)
               (not (and protoss-pvz-mass-roach-immortal-lock? (>= (u# 'zealot) 2) (< minerals 350))) ; physics: Immortal(275M) + reserve
               (or (not (and enemy-high-sustain-gnd? (< minerals 500))) (ucap? 'zealot 4)) ; pro-data: cap Zealots <=4 <500M vs >=8 kiting Queens/casters
               (or protoss-phoenix-closure-needed? protoss-pvt-midgame-chargelot-due?
                   (not (or enemy-air-dominant? (and protoss-cloaked-air-crisis? (>= enemy-air-combat-cnt 2))))
                   (ucap? 'zealot 4)))]
         [(cyclone) (ucap? 'cyclone 2)]
         [(viking-fighter) (and (not terran-zero-air-suppress-viking?) (ucap? 'viking-fighter terran-viking-hard-cap))]
         [(medivac)
          (ucap? 'medivac
                 (cond [terran-tvt-tank4-gas-lock? (if (>= gas 250) 1 0)] ; physics: Tank(125G) + Medivac(100G) gas lock
                       [(and (eq? enemy-race 'Terran) (< (u# 'siege-tank) 4)) 2]
                       [(eq? enemy-race 'Terran)
                        (if (and (or (>= enemy-tvt-viking-cnt 4) (>= enemy-siege-tank-cnt 3))
                                 (or (< (u# 'viking-fighter) (+ enemy-tvt-viking-cnt 2)) (< (u# 'siege-tank) 8))) 4 6)]
                       [else 8]))]
         [(marauder) (and (not terran-pure-ling-flood-reactor-mode?)
                          (or (and terran-anti-mass-reaper-active? (rb? 'barracks-techlab))
                              (not (and terran-early-ground-rush-survival-due? (>= enemy-reaper-cnt 3)))))]
         [(siege-tank) (not terran-pure-ling-flood-reactor-mode?)]
         [(reaper) (not terran-suppress-reaper-now?)]
         [(hellion)
          (and (not terran-tvt-no-hellion-wm?)
               (not (and terran-anti-mass-reaper-active? (= (tb# 'factory-techlab) 0) (>= (u# 'hellion) 2) (>= gas 50))) ; physics: yield bare Factory to TechLab
               (or (not (or (eq? enemy-race 'Terran) (and (rb? 'factory-techlab) (< (u# 'siege-tank) 4))))
                   (ucap? 'hellion
                          (if terran-anti-mass-reaper-active?
                              (min 12 (max 6 terran-anti-mass-reaper-need)) ; pro-data: 6..12 Hellion anti-mass-Reaper ceiling
                              4))))] ; pro-data: standard 4-Hellion TvT harassment ceiling
         [(roach ravager)
          (and (not (and zerg-stargate-mass-air-active?
                         (or (and zerg-mass-air-aa-tech-due? (< gas 100)) ; physics: HydraDen 100G cost
                             (and zerg-mass-air-hydra-due? (< (u# 'hydralisk) zerg-mass-air-hydra-target)
                                  (or (< minerals 175) (< gas 100)))))) ; physics: Hydra(100M/50G) + Roach(75M/25G)
               (or (not (and (eq? csym 'roach) enemy-high-sustain-gnd? (rb? 'hydralisk-den) (< minerals 600))) ; pro-data: cap Roaches <=12 <600M once HydraDen ready vs >=8 Queens/casters
                   (ucap? 'roach 12)) ; pro-data: 12-Roach front-line cap shifts Larva/gas to Hydras/Lurkers/Ravagers
               (or (and (eq? csym 'ravager) zerg-anti-tank-ravager-morph-due? (ucap? 'ravager zerg-anti-tank-ravager-tgt))
                   (not (or enemy-air-dominant? (and zerg-cloaked-air-crisis? (>= enemy-air-combat-cnt 3))))
                   (and (= (rb# 'hydralisk-den) 0) (= (rb# 'spire) 0)
                        (not (and (eq? csym 'ravager) (>= enemy-banshee-cnt 2))) (>= enemy-ground-combat-cnt 6))
                   (and zerg-no-aa-high-bank-combat-fallback?
                        (ucap? csym (if (eq? csym 'ravager) (if (>= minerals 3000) 16 12) (if (>= minerals 3000) 32 24)))) ; governor-param: high-bank fallback unit cap
                   (and (eq? csym 'ravager) zerg-excess-gas-spend-due? (ucap? 'ravager 16))
                   (ucap? csym (if (eq? csym 'ravager) 1 4))))]
         [(corruptor) (ucap? 'corruptor zerg-corruptor-hard-cap)]
         [(overseer) (and has-lair-or-hive-ready? (ucap? 'overseer (if zerg-emergency-cloak-overseer-due? 2 (min 2 (max 1 desired-overseer-cnt)))))]
         [(overlord-transport) (< (+ (unit-count-for-goal unit-counts 'overlord-transport) (hash-ref seen-unit-counts 'overlord-transport 0)) desired-dropper-cnt)]
         [(sentry) (ucap? 'sentry 2)]
         [(lurker) (ucap? 'lurker 10)]
         [(hellbat) (ucap? 'hellbat 12)]
         [(widow-mine)
          (ucap? 'widow-mine
                 (cond [(or terran-tvt-block-widow-mine? terran-tvt-no-hellion-wm? terran-tvt-tank4-gas-lock? terran-early-ground-rush-survival-due?) 0]
                       [(eq? enemy-race 'Protoss) terran-tvp-widow-mine-cap]
                       [(and (rb? 'factory-techlab) (< (u# 'siege-tank) 4)) 2] [else 4]))]
         [(adept) (or (not protoss-unwalled-adept-punish-due?) (< (+ protoss-total-adepts-so-far (hash-ref seen-unit-counts 'adept 0)) protoss-unwalled-adept-target-cnt))]
         [(zergling)
          (and (not zerg-unwalled-speedling-cap-reached?)
               (or (not zerg-unwalled-speedling-punish-due?) (< (+ zerg-total-lings-so-far (* 2 (hash-ref seen-unit-counts 'zergling 0))) 16))
               (not (and zerg-stargate-mass-air-active? zerg-mass-air-hydra-due? (< minerals 150) (>= gas 50))) ; physics: Hydra(100M) + Ling(50M)
               (or (not (hash? open-facility-slots))
                   (let* ([base-cap (min zerg-tech-ready-ling-cap
                                         (zergling-target-cap minerals enemy-u-counts #:workers workers #:gas gas #:enemy-b-counts enemy-b-counts)
                                         (if (or enemy-air-dominant? (and zerg-cloaked-air-crisis? (>= enemy-air-combat-cnt 3))) 12 999))]
                          [ling-cap (if (and zerg-no-aa-high-bank-combat-fallback?
                                             (or (>= minerals 1500) (and (>= minerals 800) (>= open-larva-cnt 8)) (= (rb# 'roach-warren) 0))) ; governor-param: high-bank ling cap lift
                                        (max base-cap (if (>= minerals 3000) 90 48)) base-cap)]) ; governor-param: extreme mineral surplus ling cap
                     (ucap? 'zergling ling-cap))))]
         [(ghost) (and (not terran-tvt-defer-ghost?) (ucap? 'ghost (max desired-ghosts terran-anti-ht-archon-ghost-target)))]
         [(liberator) (ucap? 'liberator desired-libs)]
         [(thor) (ucap? 'thor (if enemy-cap-air? desired-thors 4))]
         [else #t])))

    ;; Check tech prerequisite readiness & open producer slot
    (define prereq-ok?
      (and (step-prereqs-ready? id)
           (protoss-air-upgrade-gate-ok? csym total-bldg-counts unit-counts)
           (or (not (eq? csym 'extended-thermal-lance)) (>= (u# 'colossus) 1))))
    (define slot-ok?
      (and (not (memq pslot reserved-slots))
           (cond
             [(eq? pslot 'worker) (and (not zero-alive-workers?) (> workers 0))]
             [(memq pslot UNIT-MORPH-SOURCE-SLOTS)
              (unit-morph-slot-ready? pslot unit-counts used-morph-slots)]
             [(not rem-slots) #t]
             [else (> (hash-ref rem-slots pslot 0) 0)])))
    (define worker-cap-ok?
      (and (or (not cheese-active?)
               (not (eq? cat 'worker))
               (< workers cheese-worker-cap))
           (not (and late-1base-commit-pause-units?
                     (memq csym '(scv probe))))
           (not (and early-worker-rush-pause-workers?
                     (eq? cat 'worker)))
           (not (and severe-home-crisis-throttle-workers?
                     (eq? cat 'worker)
                     (< minerals 600)))
           (not (and zerg-unwalled-speedling-pause-drones?
                     (eq? cat 'worker)))
           (or (not (eq? cat 'worker))
               (<= workers 0)
               (if (hash? open-facility-slots)
                   (and (or (< workers 8)
                            zerg-army-step-ok?
                            (and (eq? loss-recovery-mode 'worker-loss-recovery)
                                 lr-boost-workers?
                                 (or (not (eq? race 'Zerg)) (< workers 44))))
                        (< workers worker-cap-now))
                   (< workers (min zerg-2base-hard-drone-cap
                                   (min 80 (max target-workers (* 20 active-bases)))))))))

    (define supply-ok? (or (<= s-cost 0) (>= rem-sup s-cost)))
    (define min-ok? (>= rem-min m-cost))
    (define gas-ok? (>= rem-gas g-cost))

    (define high-bank-tech-unlock?
      (or (high-bank-unlock-allowed? minerals 600 rem-sup reserved-cand)
          (and (high-bank-unlock-allowed? minerals 450 rem-sup reserved-cand)
               (or (not reserved-cand)
                   (and (not (eq? (priority-candidate-category reserved-cand) 'expansion))
                        (not (and (< minerals 480)
                                  reserved-gas-blocked?
                                  (memq (normalize-brain-sym (priority-candidate-id reserved-cand))
                                        protected-core-gas-syms))))))))

    (define c-tier (cand-escrow-tier csym cat u-score))
    (define worker-rush-anti-deadlock-probe?
      (and early-worker-rush-active?
           (not early-worker-rush-pause-workers?)
           (eq? race 'Protoss)
           (eq? csym 'probe)
           (<= workers 4)
           (< minerals (sc2-min-cost 'zealot 100)) ; physics: below Zealot mineral cost
           (>= supply-left 1)
           (not (ormap (lambda (sc) (eq? (normalize-brain-sym (priority-candidate-id sc)) 'probe))
                       scheduled-cands))))
    (define reserved-slack-live
      (and reserved-cand
           (compute-escrow-slack
            #:item-sym (normalize-brain-sym (priority-candidate-id reserved-cand))
            #:item-min-cost (priority-candidate-min-cost reserved-cand)
            #:item-gas-cost (priority-candidate-gas-cost reserved-cand)
            #:tier reserved-tier
            #:rem-min rem-min
            #:rem-gas rem-gas
            #:m-rate-sec live-m-rate-sec
            #:g-rate-sec live-g-rate-sec
            #:frame frame
            #:physical-refusals ws-physical-refusals)))
    (define gas-short-allows-gas-harvester?
      (and reserved-cand
           (> (priority-candidate-gas-cost reserved-cand) 0)
           (< rem-gas (priority-candidate-gas-cost reserved-cand))
           (or (< rem-gas (- (priority-candidate-gas-cost reserved-cand) 25)) ; governor-param: avoid geyser mineral dip when near gas target
               (>= (- rem-min m-cost) (priority-candidate-min-cost reserved-cand)))
           (= g-cost 0)
           (memq csym '(assimilator refinery extractor))
           (< (tb# csym) eff-gas-bldg-cap)
           (>= rem-min m-cost)
           (not (eq? (priority-candidate-category reserved-cand) 'supply))
           (not zero-townhall-rebuild-due?)
           (not early-worker-rush-active?)))
    (define slack-spend-allowed?
      (or (not reserved-cand)
          (eq? cat 'supply)
          worker-rush-anti-deadlock-probe?
          gas-short-allows-gas-harvester?
          (and (cand-survival-emergency? csym cat) (not (eq? reserved-tier 'T0)))
          (and (not (eq? reserved-tier 'T0))
               (or (and (eq? cat 'worker)
                        (eq? pslot 'townhall)
                        pt-disjoint-th-worker-active?
                        (not under-attack?)
                        (<= enemy-threat-supply 0)
                        (< workers 16) ; physics: below 1 saturated mineral line (16w)
                        (>= (- rem-min m-cost) (sc2-min-cost csym 50)))
                   (and wd-worker-plateau-boost? (eq? cat 'worker)
                        (not protoss-air-cloak-raid-pause-probes?)
                        (not severe-home-crisis-throttle-workers?)
                        (not (memq (priority-candidate-category reserved-cand) '(supply expansion))))
                   (and wd-idle-bank-flush-now? (memq cat '(combat-unit worker))
                        (not (and early-worker-rush-pause-workers? (eq? cat 'worker)))
                        (not (memq (priority-candidate-category reserved-cand) '(supply expansion))))))
          (and reserved-slack-live
               (or (not (eq? cat 'worker))
                   (not (eq? pslot 'townhall))
                   pt-disjoint-th-worker-active?
                   (and (<= (exact->inexact m-cost) (escrow-slack-result-mineral-slack reserved-slack-live))
                        (<= (exact->inexact g-cost) (escrow-slack-result-gas-slack reserved-slack-live))))
               (escrow-allows-disjoint-spend?
                reserved-slack-live
                #:a-slot reserved-slot
                #:a-tier reserved-tier
                #:a-cat (priority-candidate-category reserved-cand)
                #:b-slot pslot
                #:b-cat cat
                #:b-min-cost m-cost
                #:b-gas-cost g-cost
                #:m-rate-sec live-m-rate-sec
                #:rem-min rem-min
                #:rem-gas rem-gas
                #:open-larva-cnt open-larva-cnt
                #:open-slot-cnt (if (and rem-slots (not (eq? pslot 'worker)))
                                    (hash-ref rem-slots pslot 0)
                                    1)))))
    (define app-min-floor
      (cond
        [(and zero-townhall-rebuild-due?
              reserved-cand
              (eq? (normalize-brain-sym (priority-candidate-id reserved-cand)) race-expand-sym))
         min-floor]
        [(eq? cat 'supply) 0]
        [slack-spend-allowed? 0]
        [(and high-bank-tech-unlock? (memq cat '(combat-unit worker expansion))) 0]
        [reserved-cand (max min-floor (priority-candidate-min-cost reserved-cand))]
        [else min-floor]))
    (define app-gas-floor
      (cond
        [(eq? cat 'supply) 0]
        [slack-spend-allowed? 0]
        [(and high-bank-tech-unlock? (>= gas 400) (memq cat '(combat-unit worker))) 0] ; governor-param: high gas flush
        [else gas-floor]))
    (define eff-fwd-gas-floor
      (if (and (> fwd-tech-gas-reserve 0)
               (> g-cost 0)
               (not (eq? c-tier 'T0))
               (not under-attack?)
               (not (memq csym '(overseer observer raven)))
               (not (memq cat '(counter-tech tech-upgrade))))
          fwd-tech-gas-reserve
          0))
    (define floor-min-ok? (>= (- rem-min m-cost) app-min-floor))
    (define floor-gas-ok?
      (or (= g-cost 0)
          (and (>= (- rem-gas g-cost) (max app-gas-floor eff-fwd-gas-floor))
               (not (and (terran-tvt-tank4-defer-air-sym? csym) (< rem-gas 200))) ; governor-param: tank4 gas lock
               (not (and (protoss-colossus-core2-defer-sym? csym) (< rem-gas 200))) ; governor-param: colossus2 gas lock
               (not (and terran-enemy-banshee-starport-tl?
                         (terran-confirmed-cloak-defer-prod-sym? csym)
                         (< rem-gas 150))) ; governor-param: cloak counter gas lock
               (not (and (protoss-banshee-defer-non-aa-sym? csym) (< rem-gas 150)))))) ; governor-param: aa gas lock

    (cond
      [(and tech-cap-ok? unit-cap-ok? prereq-ok? slot-ok? worker-cap-ok? supply-ok? min-ok? gas-ok? floor-min-ok? floor-gas-ok?)
       (set! rem-min (- rem-min m-cost))
       (set! rem-gas (- rem-gas g-cost))
       (set! rem-sup (- rem-sup s-cost))
       (when (or (memq csym SC2-SINGLETON-TECH-BUILDINGS)
                 (memq csym SC2-DUAL-CAP-TECH-BUILDINGS)
                 (memq csym '(hatchery gateway barracks robotics-facility stargate starport starport-reactor shield-battery spine-crawler bunker
                              photon-cannon missile-turret
                              extractor refinery assimilator barracks-techlab factory factory-techlab spore-crawler)))
         (hash-update! seen-tech-counts csym add1 0))
       (when (memq csym '(queen observer warp-prism phoenix raven zealot adept roach ravager cyclone hellion corruptor overseer overlord-transport sentry lurker baneling zergling ghost liberator thor widow-mine))
         (hash-update! seen-unit-counts csym add1 0))
       (when (memq pslot UNIT-MORPH-SOURCE-SLOTS)
         (hash-update! used-morph-slots pslot
                       (lambda (n) (+ n (if (eq? pslot 'high-templar) 2 1)))
                       0))
       (when (and rem-slots (not (eq? pslot 'worker)) (not (memq pslot UNIT-MORPH-SOURCE-SLOTS)))
         (hash-update! rem-slots pslot sub1 0))
       (set! scheduled-cands (cons c scheduled-cands))
       (set! decision-entries
             (cons (priority-decision-entry rank-idx id cat act m-cost g-cost s-cost
                                            u-score blk-ok? 'scheduled
                                            app-min-floor app-gas-floor #f)
                   decision-entries))
       (when (and (eq? cat 'supply)
                  emergency-supply-deficit-active?
                  (> emergency-supply-needed-now 1))
         (let loop ([extra-rem (- emergency-supply-needed-now 1)])
           (when (> extra-rem 0)
             (define extra-slot-ok?
               (cond
                 [(eq? pslot 'worker) (and (not zero-alive-workers?) (> workers 0))]
                 [(not rem-slots) #t]
                 [else (> (hash-ref rem-slots pslot 0) 0)]))
             (cond
               [(and extra-slot-ok? (>= rem-min m-cost) (>= rem-gas g-cost))
                (set! rem-min (- rem-min m-cost))
                (set! rem-gas (- rem-gas g-cost))
                (when (and rem-slots (not (eq? pslot 'worker)) (not (memq pslot UNIT-MORPH-SOURCE-SLOTS)))
                  (hash-update! rem-slots pslot sub1 0))
                (set! scheduled-cands (cons c scheduled-cands))
                (set! decision-entries
                      (cons (priority-decision-entry rank-idx id cat act m-cost g-cost s-cost
                                                     u-score blk-ok? 'scheduled
                                                     app-min-floor app-gas-floor #f)
                            decision-entries))
                (loop (sub1 extra-rem))]
               [(and extra-slot-ok? blk-ok? (not reserved-cand) (< rem-min m-cost))
                (set! min-floor (max min-floor m-cost))
                (when (eq? pslot 'worker)
                  (set! worker-build-escrowed? #t))
                (set! reserved-cand c)
                (set! reserved-tier 'T0)
                (set! reserved-slot pslot)
                (set! escrowed-entries (cons (list u-score m-cost g-cost id cat) escrowed-entries))
                (set! decision-entries
                      (cons (priority-decision-entry rank-idx id cat act m-cost g-cost s-cost
                                                     u-score blk-ok? 'escrowed-saving
                                                     app-min-floor app-gas-floor #f)
                            decision-entries))]))))]
      [else
       ;; Reserve mineral/gas/slot escrow when ready & income-feasible; lock gas-only when > 40G short.
       (define worker-slot-escrow-ok?
         (or (not (eq? pslot 'worker))
             (not worker-build-escrowed?)))
       (define high-bank-skip-tech-escrow?
         (and (>= minerals 460)
              (>= rem-sup 2)
              ;; Do not skip escrow when a gas-costing tech/upgrade actually needs gas below high gas bank,
              ;; or when Zerg Spire is actively waiting on gas against Capital Air!
              (not (and zerg-cap-air-spire-due? (eq? csym 'spire) (< rem-gas spire-gas)))
              (or (>= gas 400) (>= rem-gas g-cost))
              (memq cat '(tech-upgrade counter-tech production-scaling))
              (not (and node (eq? (sc2-tech-node-kind node) 'train)))))
       (define static-def-skip-escrow?
         (and (memq csym '(bunker photon-cannon spore-crawler spine-crawler))
              (not (emergency-cloak-det-boost-info csym))
              (>= minerals 275)))
       (define rem-escrow-plausible?
         (or (not (and (eq? cat 'expansion)
                       (>= active-bases 2)
                       (not slice15-base-loss-expand-now?)
                       (not zerg-late-low-min-high-gas-3rd-hatch-due?)
                       (not protoss-3rd-nexus-oversat-urgent?)))
             (can-fund-within-frames?
              rem-min rem-gas m-cost g-cost
              mineral-harvesters gas-harvesters
              workers ready-bldg-counts race
              #:frames (if (or active-rebound-3rd?
                               (and zerg-3rd-hatch-pro-due? zerg-3rd-hatch-rw-ready-or-early? (>= minerals (if zerg-zvp-peaceful-3rd-hatch-ready? 180 185)))
                               terran-3rd-cc-due?
                               terran-4th-cc-due?
                               (and protoss-3rd-nexus-pro-due?
                                    (or (>= minerals (if protoss-peaceful-3rd-nexus-priority-now? 250 275))
                                        (and protoss-pvz-peaceful-3rd-nexus-due?
                                             (>= frame 7392)
                                             (>= workers 40)
                                             (>= minerals 150))))
                               protoss-3rd-nexus-oversat-urgent?
                               step-post-t3-tech-expand-due?)
                           320
                           120))))
       (define unbuildable-immortal-escrow?
         (and (eq? csym 'immortal)
              (or (< workers 16)
                  (= (rb# 'robotics-facility) 0)
                  (and (or under-attack?
                           (> enemy-threat-supply (* 1.3 army-supply)))
                       (or (not (hash? open-facility-slots))
                           (> open-gw-slots-live 0))
                       (>= minerals 275)
                       (>= gas 50)))))
       (define c-slack
         (compute-escrow-slack
          #:item-sym csym
          #:item-min-cost m-cost
          #:item-gas-cost g-cost
          #:tier c-tier
          #:rem-min rem-min
          #:rem-gas rem-gas
          #:m-rate-sec live-m-rate-sec
          #:g-rate-sec live-g-rate-sec
          #:frame frame
          #:physical-refusals ws-physical-refusals))
       (define skip-exp-behind-gas-starved?
         (and (eq? cat 'expansion)
              (not protoss-3rd-nexus-oversat-urgent?)
              reserved-gas-blocked?
              (or under-attack? (< army-supply 20) (>= active-bases 2))))
       (define escrowed-now? #f)
       (when (and tech-cap-ok? unit-cap-ok? prereq-ok? slot-ok? worker-slot-escrow-ok? blk-ok? supply-ok?
                  rem-escrow-plausible?
                  (escrow-slack-result-should-escrow? c-slack)
                  (not (and (eq? csym 'spawning-pool) (tb? 'spawning-pool)))
                  (not unbuildable-immortal-escrow?)
                  (not skip-exp-behind-gas-starved?)
                  (not high-bank-skip-tech-escrow?)
                  (not static-def-skip-escrow?)
                  (or (< rem-min m-cost) (< rem-gas g-cost)))
         (define min-escrow-amt (escrow-slack-result-effective-min-floor c-slack))
         (define gas-escrow-amt (escrow-slack-result-effective-gas-floor c-slack))
         (define gas-bound-now? (escrow-slack-result-gas-bound? c-slack))
         (when (or (not reserved-cand) (eq? c-tier 'T0))
           (set! min-floor (max min-floor min-escrow-amt))
           (when (> gas-escrow-amt 0)
             (set! gas-floor (max gas-floor gas-escrow-amt))))
         (when (and (eq? pslot 'worker) (> min-escrow-amt 0))
           (set! worker-build-escrowed? #t))
         (when (and pslot
                    (or (eq? c-tier 'T0) (not gas-bound-now?))
                    (not (memq pslot '(worker larva townhall))))
           (set! reserved-slots (cons pslot reserved-slots)))
         (set! escrowed-now? #t)
         (set! escrowed-entries (cons (list u-score min-escrow-amt gas-escrow-amt id cat) escrowed-entries))
         (unless reserved-cand
           (set! reserved-cand c)
           (set! reserved-tier c-tier)
           (set! reserved-slot pslot)
           (set! reserved-slack c-slack)
           (when (and (> g-cost 0) (< rem-gas g-cost))
             (set! reserved-gas-blocked? #t))
           (when (and (eq? c-tier 'T0) (escrow-slack-result-near-ready? c-slack))
             (set! reserved-emergency-gas-near-ready? #t))))

       (define outcome-sym
         (cond
           [escrowed-now? 'escrowed-saving]
           [(not prereq-ok?) 'prerequisite-unmet]
           [(not slot-ok?) 'facility-busy]
           [(not supply-ok?) 'insufficient-supply]
           [(and min-ok? gas-ok? (or (not floor-min-ok?) (not floor-gas-ok?))) 'blocked-by-escrow]
           [else 'insufficient-resources]))
       (define blocked-by-id
         (and (eq? outcome-sym 'blocked-by-escrow)
              reserved-cand
              (priority-candidate-id reserved-cand)))
       (set! decision-entries
             (cons (priority-decision-entry rank-idx id cat act m-cost g-cost s-cost
                                            u-score blk-ok? outcome-sym
                                            app-min-floor app-gas-floor blocked-by-id)
                   decision-entries))]))

  (define high-bank-gas-blocked-release?
    (and reserved-gas-blocked?
         reserved-cand
         (not reserved-emergency-gas-near-ready?)
         (not (eq? (priority-candidate-category reserved-cand) 'expansion))
         (not (eq? (priority-candidate-category reserved-cand) 'supply))
         (let ([rid (normalize-brain-sym (priority-candidate-id reserved-cand))]
               [rg  (priority-candidate-gas-cost reserved-cand)]
               [rm  (priority-candidate-min-cost reserved-cand)])
           (and (not (memq rid protected-core-gas-syms))
                (< gas (- rg 35))
                (>= minerals (max 480 (+ rm 250)))
                (high-bank-unlock-allowed? minerals 480 supply-left reserved-cand)))))
  (define high-bank-release?
    (or (high-bank-unlock-allowed? minerals 600 supply-left reserved-cand)
        (and (high-bank-unlock-allowed? minerals 460 supply-left reserved-cand)
             (or (not reserved-cand)
                 (not (eq? (priority-candidate-category reserved-cand) 'expansion))))
        high-bank-gas-blocked-release?))
  (when high-bank-release?
    (set! min-floor 0)
    (when (>= gas 400)
      (set! gas-floor 0)))
  (when (and zerg-cap-air-corruptor-gas-guard?
             (not supply-preempt-now?)
             (< gas (if zerg-cap-air-spire-due? spire-gas 100)))
    (set! gas-floor (max gas-floor (if zerg-cap-air-spire-due? spire-gas 100))))
  (when (and reserved-cand
             (eq? (normalize-brain-sym (priority-candidate-id reserved-cand)) 'corruptor)
             (< gas 100)
             (>= minerals 350))
    (set! min-floor 0))
  (when (and zerg-banshee-aa-gas-protect?
             (not supply-preempt-now?))
    (define banshee-gas-floor (if (rb? 'hydralisk-den) 50 100))
    (when (< gas banshee-gas-floor)
      (set! gas-floor (max gas-floor banshee-gas-floor))))
  (when (and protoss-midgame-robo-bay-due?
             protoss-pvt-robo-bay-gas-reserve-due?
             (not supply-preempt-now?)
             (< gas 150))
    (set! gas-floor (max gas-floor 150)))
  (when (and zerg-air-lair-remorph-due?
             (not supply-preempt-now?)
             (< gas 100))
    (set! gas-floor (max gas-floor 100)))
  (when (and terran-tvt-tank4-gas-lock?
             (< gas 125))
    (set! gas-floor (max gas-floor 125)))
  (when (and protoss-colossus-core2-gas-guard?
             (< gas 200))
    (set! gas-floor (max gas-floor 200)))
  (when (and terran-enemy-banshee-starport-tl?
             (rb? 'starport)
             (< (u# 'viking-fighter) 4)
             (not supply-preempt-now?)
             (< gas 75))
    (set! gas-floor (max gas-floor 75)))
  (when (and protoss-confirmed-banshee-or-sptl?
             (rb? 'cybernetics-core)
             (< (u# 'stalker) protoss-urgent-aa-stalker-target)
             (not supply-preempt-now?)
             (< gas 50))
    (set! gas-floor (max gas-floor 50)))
  ;; Capture active escrow gas floor before adding forward-tech lookahead reserve
  ;; (so `compute-flow-balance` never double-counts `fwd-tech-gas-reserve`).
  (define active-escrow-gas-floor-only gas-floor)
  (when (and (> fwd-tech-gas-reserve 0)
             (not supply-preempt-now?)
             (not under-attack?)
             (< gas fwd-tech-gas-reserve))
    (set! gas-floor (max gas-floor fwd-tech-gas-reserve)))
  (define pmb-active-geysers (rb#sum 'extractor 'assimilator 'refinery))
  (define pmb-res-norm (and reserved-cand (normalize-brain-sym (priority-candidate-id reserved-cand))))
  (define pmb-saving-gas-cost
    (if supply-preempt-now?
        0 ; governor-param: 0G save cost when supply-blocked
        (max active-escrow-gas-floor-only
             (if reserved-cand
                 (max (priority-candidate-gas-cost reserved-cand)
                      (if (eq? pmb-res-norm 'infestation-pit) 150 0)) ; physics: InfestationPit->Hive >=150G T3 chain
                 (if (and bo-goal-sym
                          (not (ormap (lambda (c) (same-brain-sym? (priority-candidate-id c) bo-goal-sym)) scheduled-cands)))
                     (max (sc2-gas-cost bo-goal-sym 0)
                          (if (eq? (normalize-brain-sym bo-goal-sym) 'infestation-pit) 150 0)) ; physics: InfestationPit->Hive >=150G chain
                     0)))))
  (define pmb-eff-escrow-gas-floor
    (max active-escrow-gas-floor-only
         (if (>= pmb-saving-gas-cost 150) pmb-saving-gas-cost 0))) ; physics: protect >=150G tech/unit gas saves
  (define raw-final-flow-report
    (if (or (> active-escrow-gas-floor-only 0)
            (and (> pmb-eff-escrow-gas-floor 0) (or (< minerals 100) (>= gas 600)))) ; physics: <100M or >=600G flow floor zones
        (compute-flow-balance
         #:plan game-plan
         #:race race
         #:minerals minerals
         #:gas gas
         #:workers workers
         #:active-bases active-bases
         #:total-bases total-townhalls-incl-pending
         #:mineral-harvesters mineral-harvesters
         #:gas-harvesters gas-harvesters
         #:ready-bldg-counts ready-bldg-counts
         #:total-bldg-counts total-bldg-counts
         #:depleting-bases ws-depleting-bases
         #:min-base-half-deplete-sec ws-min-half-deplete-sec
         #:expiring-base-count ws-expiring-bases
         #:in-progress-tech-etas ws-in-progress-tech-etas
         #:active-escrow-gas-floor pmb-eff-escrow-gas-floor)
        flow-report))
  (define prev-pmb-gas-pull? (eq? (hash-ref wd-st 'min-starved-gas-pull? #f) #t))
  (define now-pmb-gas-pull?
    (mineral-starved-gas-pull-active?
     pmb-active-geysers minerals gas
     #:saving-gas-cost pmb-saving-gas-cost
     #:currently-pulled? prev-pmb-gas-pull?))
  (unless (eq? prev-pmb-gas-pull? now-pmb-gas-pull?) (hash-set! wd-st 'min-starved-gas-pull? now-pmb-gas-pull?))
  (define pmb-max-geyser-slots (min (* 3 pmb-active-geysers) (max 0 (- workers 6)))) ; physics: 3/geyser keeping >=6 mineral workers
  (define final-flow-report
    (cond
      [now-pmb-gas-pull?
       (define pmb-normal-gas-target
         (max (escrow-flow-report-desired-gas-workers raw-final-flow-report)
              (if (> (escrow-flow-report-gas-demand-rate raw-final-flow-report) 0.0) ; physics: non-zero gas demand floor
                  pmb-max-geyser-slots
                  0))) ; physics: 0 target when zero gas demand
       (struct-copy escrow-flow-report raw-final-flow-report
                    [desired-gas-workers
                     (mineral-starved-gas-target-harvesters
                      pmb-active-geysers pmb-normal-gas-target minerals gas
                      #:saving-gas-cost pmb-saving-gas-cost
                      #:currently-pulled? prev-pmb-gas-pull?)]
                    [need-more-gas-geysers? #f])]
      [(and (>= pmb-saving-gas-cost 150) (< gas (+ pmb-saving-gas-cost 160)) (> pmb-active-geysers 0)) ; physics: >=150G save protects gas workers until +160G surplus banked
       (struct-copy escrow-flow-report raw-final-flow-report
                    [desired-gas-workers
                     (min pmb-max-geyser-slots
                          (max (escrow-flow-report-desired-gas-workers raw-final-flow-report)
                               (if (exact-integer? gas-harvesters) gas-harvesters pmb-max-geyser-slots)))])]
      [else raw-final-flow-report]))
  (define raw-flow-demand-ht (escrow-flow-report->sat-kwargs final-flow-report))
  (define final-flow-demand-ht
    (if now-pmb-gas-pull?
        (hash-set raw-flow-demand-ht 'gas-starvation-boost? #f)
        raw-flow-demand-ht))

  (define (tumor-direct-count sym)
    (max (if (hash? total-bldg-counts) (hash-ref total-bldg-counts sym 0) 0)
         (if (hash? ready-bldg-counts) (hash-ref ready-bldg-counts sym 0) 0)
         (if (hash? unit-counts) (hash-ref unit-counts sym 0) 0)))
  (define active-creep-tumors
    (if (eq? race 'Zerg)
        (+ (tumor-direct-count 'creep-tumor)
           (tumor-direct-count 'creep-tumor-burrowed)
           (tumor-direct-count 'creep-tumor-queen))
        0))
  (define creep-self-sustaining-now?
    (or (not (eq? race 'Zerg))
        (creep-self-sustaining? active-creep-tumors active-bases)))
  (define cur-queen-total (if (eq? race 'Zerg) (u# 'queen) 0))
  (define emit-creep-tumor-directive?
    (and (eq? race 'Zerg)
         (not creep-self-sustaining-now?)
         (>= cur-queen-total 1)))
  (define creep-cand
    (and emit-creep-tumor-directive?
         (priority-candidate 'spawn-creep-tumor
                             'macro-creep
                             (list 'spawn-creep-tumor nat-x nat-y)
                             0 0 0
                             540.0
                             'high-priority
                             #f)))
  (define raw-final-cands (reverse scheduled-cands))
  (define final-cands
    (if creep-cand
        (append raw-final-cands (list creep-cand))
        raw-final-cands))
  (define final-actions (map priority-candidate-action final-cands))
  (define final-ids (map priority-candidate-id final-cands))
  (define final-trace
    (let ([base-trace (reverse decision-entries)])
      (if creep-cand
          (append base-trace
                  (list (priority-decision-entry
                         1
                         'spawn-creep-tumor
                         'macro-creep
                         (priority-candidate-action creep-cand)
                         0 0 0 540.0 #f 'scheduled 0 0 #f)))
          base-trace)))
  (define final-escrowed (reverse escrowed-entries))
  (define cand-utils-mut (make-hasheq))
  (for ([c (in-list raw-cands)])
    (define cid (priority-candidate-id c))
    (define ncid (normalize-brain-sym cid))
    (define base-u (min 120.0 (priority-candidate-utility-score c)))
    (hash-set! cand-utils-mut cid base-u)
    (unless (eq? ncid cid)
      (hash-set! cand-utils-mut ncid base-u)))
  (for ([c (in-list extra-cands)])
    (define cid (priority-candidate-id c))
    (define ncid (normalize-brain-sym cid))
    (define base-u (min 120.0 (priority-candidate-utility-score c)))
    (hash-set! cand-utils-mut cid base-u)
    (unless (eq? ncid cid)
      (hash-set! cand-utils-mut ncid base-u)))
  (for ([c (in-list sorted-cands)])
    (define cid (priority-candidate-id c))
    (define ncid (normalize-brain-sym cid))
    (define u (priority-candidate-utility-score c))
    (hash-set! cand-utils-mut cid u)
    (unless (eq? ncid cid)
      (hash-set! cand-utils-mut ncid u)))
  (when creep-cand
    (hash-set! cand-utils-mut 'spawn-creep-tumor 540.0)
    (hash-set! cand-utils-mut 'creep-tumor 540.0))
  (define cand-utils (make-immutable-hasheq (hash->list cand-utils-mut)))
  (define cat-utils
    (let ([ht (make-hasheq)])
      (hash-set! ht 'decision-trace final-trace)
      (hash-set! ht 'escrowed-entries final-escrowed)
      (hash-set! ht 'candidate-utilities cand-utils)
      (hash-set! ht 'reserved-min-floor min-floor)
      (hash-set! ht 'reserved-gas-floor gas-floor)
      (hash-set! ht 'dynamic-plan dyn-plan)
      (hash-set! ht 'opp-commitment-ht opp-commitment-ht)
      (hash-set! ht 'loss-recovery-ht loss-recovery-ht)
      (hash-set! ht 'loss-recovery-mode loss-recovery-mode)
      (hash-set! ht 'unlock-locked-path? (or lr-unlock-locked-path? opp-cap-air-override?))
      (hash-set! ht 'suppressed-non-counter-units slice15-all-suppressed-units)
      (hash-set! ht 'active-creep-tumors active-creep-tumors)
      (hash-set! ht 'creep-self-sustaining? creep-self-sustaining-now?)
      (hash-set! ht 'wd-goal-stage wd-goal-stage)
      (hash-set! ht 'wd-stalled-goal wd-stalled-goal)
      (hash-set! ht 'wd-worker-plateau? wd-worker-plateau-boost?)
      (hash-set! ht 'wd-supply-urgent? wd-supply-urgent?)
      (hash-set! ht 'wd-idle-bank-flush? wd-idle-bank-flush-now?)
      (hash-set! ht 'macro-game-plan game-plan)
      (hash-set! ht 'escrow-flow-report final-flow-report)
      (hash-set! ht 'flow-demand final-flow-demand-ht)
      (hash-set! ht 'desired-addons desired-addons-ht)
      (for ([c (in-list sorted-cands)])
        (define cat (priority-candidate-category c))
        (define u (priority-candidate-utility-score c))
        (when (> u (hash-ref ht cat -inf.0))
          (hash-set! ht cat u)))
      (make-immutable-hasheq (hash->list ht))))

  (define sched-result
    (priority-schedule-result final-actions
                              final-cands
                              reserved-cand
                              rem-min
                              rem-gas
                              rem-sup
                              cat-utils))
  (define bo-goal-deadlocked?
    (and bo-goal-sym
         (not reserved-cand)
         (not (ormap (lambda (s) (same-brain-sym? s bo-goal-sym)) final-ids))
         (let ([g-mcost (sc2-min-cost bo-goal-sym 0)]
               [g-gcost (sc2-gas-cost bo-goal-sym 0)])
           (or (<= workers 0)
               (and (< minerals g-mcost) (not has-mineral-income?))
               (and (> g-gcost 0) (< gas g-gcost) (not has-gas-income?))))))
  (define final-effective-bo-goal
    (if bo-goal-deadlocked? #f effective-bo-goal))
  (define final-bo-goal-sym
    (and (pro-bo-goal? final-effective-bo-goal)
         (pro-bo-goal-target-sym final-effective-bo-goal)))
  (define final-bo-sup-cost
    (if (and (pro-bo-goal? final-effective-bo-goal)
             (eq? (pro-bo-goal-kind final-effective-bo-goal) 'train))
        (sc2-supply-cost final-bo-goal-sym 0)
        0))
  (define supply-scheduled-this-step?
    (ormap (lambda (s) (memq (normalize-brain-sym s) '(overlord pylon supply-depot))) final-ids))
  (define supply-preempt-saving?
    (and supply-preempt-now? (not supply-scheduled-this-step?)))
  (define final-bo-goal-norm
    (and final-bo-goal-sym (normalize-brain-sym final-bo-goal-sym)))
  (define final-bo-is-supply?
    (not (not (memq final-bo-goal-norm '(overlord pylon supply-depot)))))
  (define final-bo-is-nat-expand?
    (and natural-exp-window? (eq? final-bo-goal-norm race-expand-sym)))
  (define (final-bo-regime-suppressed? gsym)
    (or (and (regime-defer-cap-t1a gsym #:include-viking-ratio? #f) #t)
        (and (regime-defer-cap-t1b gsym #:include-rh-zealot? #f) #t)
        (and (regime-defer-cap-t2 gsym) #t)
        (and (regime-early-rush-defer-cap gsym) #t)
        (and queen-non-blocking-now? (eq? gsym 'queen))
        (and (eq? race 'Protoss) (eq? gsym 'assimilator) (< (tb# 'gateway) 1))
        (and terran-tvz-wall-depot2-due? (eq? gsym 'refinery))
        (and (or zerg-overlord-overbuilt-suppress? zerg-mass-air-suppress-overlord? zerg-no-larva-supply-impossible?)
             (eq? gsym 'overlord))
        (and protoss-pylon-overbuilt-suppress? (eq? gsym 'pylon))
        (and zero-townhall-rebuild-due? (not (eq? gsym race-expand-sym)))
        (and (eq? gsym 'spire) (> (+ (tb# 'spire) (tb# 'greater-spire)) 0))
        (and (or zvz-safe-pool-first-due? zvz-early-ling-wave2-hold? zvz-hatchery-nonblocking-now? zerg-4base-hatch-capped?)
             (eq? gsym 'hatchery))
        (and (eq? gsym 'spore-crawler) zerg-spore-demoted-now?)
        (and zerg-cap-air-corruptor-priority-due? (memq gsym '(hydralisk hydralisk-den)))
        (and (or terran-1base-cc-lock-broken?
                 (and tvz-early-wall-marine-before-cc-escrow? (< minerals 400))) ; physics: Command Center 400M cost
             (eq? gsym 'command-center))
        (and midgame-1base-natural-due?
             (not protoss-cloaked-air-crisis?) (not terran-cloaked-det-crisis?) (not enemy-cap-air?)
             (memq gsym '(twilight-council stargate robotics-bay templar-archive dark-shrine forge
                          photon-cannon warp-gate-research starport armory ghost-academy engineering-bay)))
        (and (memq gsym '(bunker photon-cannon spore-crawler spine-crawler)) (>= minerals 275)) ; governor-param: high-bank static def release
        (and (eq? gsym 'immortal)
             (or protoss-anti-dt-or-prism-obs1-urgent?
                 (< workers 16) ; physics: 1-base mineral saturation floor before Robo unit escrow
                 (= (rb# 'robotics-facility) 0)))
        (and protoss-early-flood-defer-robo? (eq? gsym 'robotics-facility))
        (and (eq? gsym 'lurker-den) (not enemy-sustain-gnd?) (or (< gas 110) (and (>= minerals 460) (< gas 150)))) ; physics: Lurker Den 150G cost
        (and (eq? gsym 'overlord-transport) (>= (unit-count-for-goal unit-counts 'overlord-transport) desired-dropper-cnt))
        (and (memq gsym '(extractor assimilator refinery))
             (mineral-starved-extra-geyser-suppressed? (tb# gsym) minerals gas))
        (and terran-anti-mass-reaper-active?
             (< minerals 600) ; physics: 600M surplus bank floor under mass Reapers
             (or (and (eq? gsym 'barracks) (>= (tb# 'barracks) 2)) ; pro-data: suppress naked 3rd+ Rax BO escrow
                 (and (eq? gsym 'command-center)
                      (or (>= total-townhalls-incl-pending 2) under-attack? (< army-supply 8))))) ; physics: hold 2nd CC only under attack or <8 army supply
        (and (eq? gsym 'barracks)
             (or terran-rax-hard-cap-reached? (and terran-tvt-rax-cap-for-tanks? (>= (tb# 'barracks) 2))))
        (and (memq gsym '(hatchery nexus command-center))
             (or under-early-rush-crisis? early-ling-rush-defense-active? early-proxy-marauder-rush-active?
                 (and early-enemy-combat-arrived? (not terran-1base-nat-cc-lock?))
                 (and under-attack? (> enemy-threat-supply army-supply))
                 (and (hash? open-facility-slots) (>= active-bases 2) (not (eq? race 'Zerg))
                      (< army-supply (if (eq? race 'Protoss) 14 10)) (< rem-min 550)))) ; governor-param: 2-base expansion army guard
        (and (eq? race 'Terran) (eq? gsym 'factory-techlab)
             (not (and terran-anti-mass-reaper-active? (= (tb# 'factory-techlab) 0) (>= (u# 'hellion) 2) (>= gas 50))) ; physics: allow TechLab #1 for SiegeTank vs Reapers
             (or under-attack? (> enemy-threat-supply 0) (< army-supply 12) early-proxy-marauder-rush-active?))
        (step-zerg-2base-t15-blocked? gsym)
        (and protoss-aa-priority-active?
             (or (memq gsym '(immortal zealot))
                 (and (eq? gsym 'warp-prism) protoss-warp-prism-heavy-air-crisis?)))
        (and (eq? race 'Zerg) (< army-supply 60) (memq gsym '(infestation-pit overlord-transport)) ; pro-data: Zerg T3 Pit/Dropper army floor
             (not (and (eq? gsym 'infestation-pit)
                       (or zerg-cap-air-6corruptor-tech-due?
                           (and zerg-t3-siege-tech-active?
                               (or enemy-turtle-mech?
                                   (>= enemy-turtle-tank-cnt 4)
                                   (>= army-supply 36))))))) ; pro-data: ZvT anti-tank Hive unlock at >=4 Tanks or 36 army supply
        (and (memq gsym SC2-SINGLETON-TECH-BUILDINGS) (singleton-tech-exists? gsym))
        (and pvz-early-ling-zealot-pump?
             (or (eq? gsym 'assimilator) (and (eq? gsym 'cybernetics-core) (not pvz-ling-allow-cyber-now?))))
        (and protoss-robo-bay-unsafe-defer? (eq? gsym 'robotics-bay))))
  (define final-bo-backoff-exempt?
    (or (and (eq? final-bo-goal-norm race-expand-sym)
             (= active-bases 1) (<= total-townhalls-incl-pending 1) (not terran-1base-cc-lock-broken?)
             (or (>= minerals 250) ; physics: natural TownHall near-ready bank
                 (and pvp-early-nat-nexus-due? (>= minerals 50))
                 terran-1base-nat-cc-lock?
                 (and midgame-1base-natural-due? (or late-1base-commit-expand-due? (>= minerals 175))) ; physics: 1-base natural escrow near-ready
                 (and (>= minerals 150) ; physics: 50% of 300M Hatchery natural cost
                      (not under-attack?) (not under-early-rush-crisis?)
                      (not early-ling-rush-defense-active?) (not early-proxy-marauder-rush-active?))))
        (and zerg-cap-air-spire-due? (eq? final-bo-goal-norm 'spire))
        (and zerg-mass-air-aa-tech-due? (eq? final-bo-goal-norm 'hydralisk-den))))
  (define final-bo-eligible-for-saving-fallback?
    (and final-bo-goal-sym
         (let* ([bo-node (lookup-sc2-tech-node final-bo-goal-sym)]
                [bo-mcost (sc2-min-cost final-bo-goal-sym 0)]
                [bo-gcost (sc2-gas-cost final-bo-goal-sym 0)])
           (escrow-bo-fallback-eligible?
            #:goal-sym final-bo-goal-sym
            #:goal-norm final-bo-goal-norm
            #:has-mineral-income? has-mineral-income?
            #:supply-preempt-now? supply-preempt-now?
            #:supply-preempt-saving? supply-preempt-saving?
            #:is-supply? final-bo-is-supply?
            #:is-nat-expand? final-bo-is-nat-expand?
            #:already-scheduled? (not (not (ormap (lambda (s) (same-brain-sym? s final-bo-goal-sym)) final-ids)))
            #:on-cooldown? (wd-sym-on-cooldown? final-bo-goal-norm)
            #:physical-refusals ws-physical-refusals
            #:frame frame
            #:backoff-blocked? (and (not final-bo-backoff-exempt?)
                                    (macro-escrow-in-backoff? escrow-state-entry frame final-bo-goal-sym))
            #:regime-suppressed? (final-bo-regime-suppressed? final-bo-goal-norm)
            #:prereqs-ready? (step-prereqs-ready? final-bo-goal-sym)
            #:slot-available? (or (not bo-node) (not (hash? open-facility-slots))
                                  (eq? (sc2-tech-node-producer-slot bo-node) 'worker)
                                  (slot-available? (sc2-tech-node-producer-slot bo-node)))
            #:upgrade-gates-ok? (and (upgrade-allowed-by-unit-and-order-gates?
                                      race final-bo-goal-sym frame workers
                                      ready-bldg-counts total-bldg-counts unit-counts
                                      researched-upgrades pending-upgrades)
                                     (protoss-air-upgrade-gate-ok? final-bo-goal-sym total-bldg-counts unit-counts))
            #:minerals minerals
            #:gas gas
            #:min-cost bo-mcost
            #:gas-cost bo-gcost
            #:fundable? (can-fund-within-frames?
                         rem-min rem-gas bo-mcost bo-gcost
                         mineral-harvesters gas-harvesters
                         workers ready-bldg-counts race #:frames 480)
            #:supply-cost final-bo-sup-cost
            #:supply-left supply-left))))
   (define raw-saving-id
     (let* ([res-norm (and reserved-cand (normalize-brain-sym (priority-candidate-id reserved-cand)))]
            [res-protected?
             (and res-norm
                  (or (emergency-cloak-det-boost-info res-norm)
                      (and zerg-cap-air-spire-due? (eq? res-norm 'spire))
                      (and zerg-cap-air-corruptor-priority-due? (eq? res-norm 'corruptor))))]
            [high-bank-tech-release?
             (and (not supply-preempt-saving?)
                  (not res-protected?)
                  (>= minerals 460)
                  (>= supply-left 2)
                  (or (>= gas 400)
                      (<= gas-floor 0)
                      (and reserved-cand
                           (>= gas (priority-candidate-gas-cost reserved-cand))))
                  (if reserved-cand
                      (and (not (eq? (priority-candidate-category reserved-cand) 'expansion))
                           (not (eq? (priority-candidate-category reserved-cand) 'supply))
                           (or (>= minerals 600)
                               (memq (priority-candidate-category reserved-cand)
                                     '(tech-upgrade counter-tech production-scaling combat-unit))))
                      (not (memq final-bo-goal-norm
                                 '(overlord pylon supply-depot hatchery nexus command-center)))))])
       (cond
         [supply-preempt-saving? race-supply-sym]
         [high-bank-tech-release? 'none]
         [reserved-cand (priority-candidate-id reserved-cand)]
         [final-bo-eligible-for-saving-fallback? final-bo-goal-sym]
         [else 'none])))
  (define fallback-saving?
    (and (not supply-preempt-saving?)
         (not reserved-cand)
         (not (eq? raw-saving-id 'none))))
  (define out-min-floor
    (cond
      [supply-preempt-saving? 100]
      [fallback-saving?
       (let ([fg-cost (sc2-gas-cost raw-saving-id 0)]
             [fm-cost (sc2-min-cost raw-saving-id 0)]
             [fnorm   (normalize-brain-sym raw-saving-id)])
         (if (and (> fg-cost 0)
                  (< gas fg-cost)
                  (or (not has-gas-income?)
                      (and (not (memq fnorm protected-core-gas-syms))
                           (or (<= gas (- fg-cost 30))
                               (and (< gas (- fg-cost 35))
                                    (>= minerals (max 480 (+ fm-cost 250))))))))
             min-floor
             (max min-floor
                  (if (< minerals fm-cost) fm-cost 0))))]
      [else min-floor]))
  (define out-gas-floor
    (cond
      [supply-preempt-saving? 0]
      [fallback-saving?
       (max gas-floor
            (if (< gas (sc2-gas-cost raw-saving-id 0))
                (sc2-gas-cost raw-saving-id 0)
                0))]
      [else gas-floor]))
  (define saving-id
    (if (and (<= out-min-floor 0) (<= out-gas-floor 0))
        'none
        raw-saving-id))
  (define out-reserved-slots (if supply-preempt-saving? '() (reverse reserved-slots)))
  (macro-escrow-record-decision! race enemy-race frame minerals eff-th-total-cnt saving-id final-ids)
  (define wd-next-saving-goal
    (and saving-id (not (eq? saving-id 'none))
         (not (memq (normalize-brain-sym saving-id) '(overlord pylon supply-depot)))
         (normalize-brain-sym saving-id)))
  (define wd-next-sched-bldg
    (let loop ([ids final-ids])
      (cond
        [(null? ids) #f]
        [else
         (define nid (normalize-brain-sym (car ids)))
         (define nd (lookup-sc2-tech-node nid))
         (if (and nd
                  (not (memq nid '(overlord pylon supply-depot probe scv drone)))
                  (memq (sc2-tech-node-kind nd) '(build expand addon research)))
             nid
             (loop (cdr ids)))])))
  (define wd-next-tracked-goals
    (remove-duplicates
     (filter values (list wd-next-saving-goal wd-next-sched-bldg))
     eq?))
  (hash-set! wd-st 'last-tracked-goals wd-next-tracked-goals)
  (define log-str
    (format-priority-schedule-log-line
     sched-result
     #:frame frame
     #:race race
     #:minerals minerals
     #:gas gas
     #:supply-used supply-used
     #:supply-cap supply-cap
     #:bo-goal-sym (and has-mineral-income? (not supply-preempt-saving?) final-bo-goal-sym)
     #:bo-reserved-min out-min-floor
     #:bo-reserved-gas out-gas-floor
     #:saving-for saving-id))

  (define raw-reported-effective-bo-goal
    (if (and (not bo-goal-deadlocked?)
             (pro-bo-goal? final-effective-bo-goal)
             (<= (pro-bo-goal-target-sec final-effective-bo-goal) 0.0)
             timed-bo-display-goal)
        timed-bo-display-goal
        final-effective-bo-goal))
  (define reported-effective-bo-goal
    (if (and (pro-bo-goal? raw-reported-effective-bo-goal)
             (let ([gsym (normalize-brain-sym (pro-bo-goal-target-sym raw-reported-effective-bo-goal))])
               (or (and (memq gsym SC2-SINGLETON-TECH-BUILDINGS) (singleton-tech-exists? gsym))
                   (terran-rush-survival-defer-tech-sym? gsym)
                   (terran-confirmed-cloak-defer-prod-sym? gsym)
                   (step-terran-reaper-defer-tech? gsym #:include-ground-rush? #f)
                   (pvp-nat-deferred-bldg-sym? gsym)
                   (and protoss-early-flood-defer-robo?
                        (eq? gsym 'robotics-facility))
                   (protoss-early-mass-reaper-deferred-tech-sym? gsym)
                   (zerg-zvz-heavy-roach-deferred-sym? gsym)
                   (and protoss-anti-dt-or-prism-obs1-urgent?
                        (eq? gsym 'immortal)))))
        #f
        raw-reported-effective-bo-goal))
  (macro-brain-decision
   final-actions
   final-ids
   saving-id
   out-min-floor
   out-gas-floor
   out-reserved-slots
   reported-effective-bo-goal
   repaired-prereqs
   sched-result
   log-str)))

;; Return #t when bank/supply high-bank unlock applies without breaking supply escrow.
(define (high-bank-unlock-allowed? bank-amt threshold rem-sup reserved-cand)
  (and (>= bank-amt threshold)
       (>= rem-sup 2)
       (not (and reserved-cand
                 (eq? (priority-candidate-category reserved-cand) 'supply)))))

;; Per-game escrow age & 112-frame re-escrow backoff tracker for Bug 3 Rule 2.
;; Keys: (list race enemy-race) -> (hash 'last-frame f 'active-id sym 'start-frame f 'peak-min m 'backoff-ht (hash sym -> until-frame))
(define *macro-escrow-state-ht* (make-hash))
;; Per-game latch for observed Capital Air so fog-of-war flicker never bounces Spire/Corruptor priority.
(define *enemy-cap-air-latch-ht* (make-hash))
;; L49-W1: Per-game Generalized 4-Law Stall Watchdog state table
(define *macro-stall-watchdog-ht* (make-hash))

(define (macro-stall-watchdog-sync! race enemy-race frame)
  (define key (list race enemy-race))
  (define prev (hash-ref *macro-stall-watchdog-ht* key #f))
  (define last-f (if prev (car prev) -9999))
  (define new-game?
    (or (not prev)
        (< frame last-f)
        (> (- frame last-f) 900)
        (and (<= frame 16) (> last-f 32))))
  (define st (if new-game? (make-stall-watchdog-state) (cdr prev)))
  (hash-set! *macro-stall-watchdog-ht* key (cons frame st))
  st)

(define (macro-brain-decision-watchdog-info dec)
  (define sched (and (macro-brain-decision? dec)
                     (macro-brain-decision-priority-schedule dec)))
  (define cat-ht (and (priority-schedule-result? sched)
                      (priority-schedule-result-category-utilities sched)))
  (if (hash? cat-ht)
      (hasheq 'goal-stage (hash-ref cat-ht 'wd-goal-stage 'ok)
              'stalled-goal (hash-ref cat-ht 'wd-stalled-goal #f)
              'worker-plateau? (hash-ref cat-ht 'wd-worker-plateau? #f)
              'supply-urgent? (hash-ref cat-ht 'wd-supply-urgent? #f)
              'idle-bank-flush? (hash-ref cat-ht 'wd-idle-bank-flush? #f))
      (hasheq 'goal-stage 'ok 'stalled-goal #f 'worker-plateau? #f
              'supply-urgent? #f 'idle-bank-flush? #f)))

;; Declarative Macro Game Plan, Closed-Loop Flow Demand & Desired Terran Addons Accessors
;; (Loop 88A: attached via `priority-schedule-result` meta hash, preserving 100% ABI!)
(define (macro-brain-decision-game-plan dec)
  (define sched (and (macro-brain-decision? dec)
                     (macro-brain-decision-priority-schedule dec)))
  (define cat-ht (and (priority-schedule-result? sched)
                      (priority-schedule-result-category-utilities sched)))
  (and (hash? cat-ht) (hash-ref cat-ht 'macro-game-plan #f)))

(define (macro-brain-decision-flow-report dec)
  (define sched (and (macro-brain-decision? dec)
                     (macro-brain-decision-priority-schedule dec)))
  (define cat-ht (and (priority-schedule-result? sched)
                      (priority-schedule-result-category-utilities sched)))
  (and (hash? cat-ht) (hash-ref cat-ht 'escrow-flow-report #f)))

(define (macro-brain-decision-flow-demand dec)
  (define sched (and (macro-brain-decision? dec)
                     (macro-brain-decision-priority-schedule dec)))
  (define cat-ht (and (priority-schedule-result? sched)
                      (priority-schedule-result-category-utilities sched)))
  (if (hash? cat-ht)
      (hash-ref cat-ht 'flow-demand (escrow-flow-report->sat-kwargs #f))
      (escrow-flow-report->sat-kwargs #f)))

(define (macro-brain-decision-desired-addons dec)
  (define sched (and (macro-brain-decision? dec)
                     (macro-brain-decision-priority-schedule dec)))
  (define cat-ht (and (priority-schedule-result? sched)
                      (priority-schedule-result-category-utilities sched)))
  (if (hash? cat-ht)
      (hash-ref cat-ht 'desired-addons (macro-game-plan-desired-addons #f))
      (macro-game-plan-desired-addons #f)))

(define (enemy-cap-air-latch-update! race enemy-race frame raw-cap-air?)
  (define key (list race enemy-race))
  (define prev (hash-ref *enemy-cap-air-latch-ht* key #f))
  (define last-f (if prev (car prev) -9999))
  (define new-game?
    (or (not prev)
        (< frame last-f)
        (> (- frame last-f) 450)
        (and (<= frame 16) (> last-f 32))))
  (define latched?
    (if new-game?
        (not (not raw-cap-air?))
        (or (cdr prev) (not (not raw-cap-air?)))))
  (hash-set! *enemy-cap-air-latch-ht* key (cons frame latched?))
  latched?)

(define (reset-macro-escrow-tracker!)
  (hash-clear! *macro-escrow-state-ht*)
  (hash-clear! *enemy-cap-air-latch-ht*)
  (hash-clear! *macro-stall-watchdog-ht*))

(define (macro-escrow-sync-entry! race enemy-race frame minerals total-th
                                 #:workers [workers #f] #:gas [gas 0])
  (define key (list race enemy-race))
  (define prev (hash-ref *macro-escrow-state-ht* key #f))
  (define last-f (if prev (hash-ref prev 'last-frame -9999) -9999))
  (define new-game?
    (or (not prev)
        (< frame last-f)
        (> (- frame last-f) 1200)
        (and (<= frame 16) (> last-f 32))))
  (define cur
    (if new-game?
        (hash 'last-frame frame
              'active-id #f
              'start-frame frame
              'start-min minerals
              'peak-min minerals
              'last-min minerals
              'last-gas gas
              'last-gain-frame -9999
              'last-gas-gain-frame -9999
              'th-count total-th
              'backoff-ht (hash))
        (let* ([aid (hash-ref prev 'active-id #f)]
               [sf (hash-ref prev 'start-frame frame)]
               [sm (hash-ref prev 'start-min minerals)]
               [pm (hash-ref prev 'peak-min minerals)]
               [last-min (hash-ref prev 'last-min sm)]
               [last-gas (hash-ref prev 'last-gas gas)]
               [prev-gain-f (hash-ref prev 'last-gain-frame -9999)]
               [cur-gain-f (if (> minerals last-min) frame prev-gain-f)]
               [prev-gas-gain-f (hash-ref prev 'last-gas-gain-frame -9999)]
               [cur-gas-gain-f (if (> gas last-gas) frame prev-gas-gain-f)]
               [has-mining-gain? (and (exact-integer? cur-gain-f)
                                      (>= cur-gain-f sf)
                                      (<= (- frame cur-gain-f) 160))]
               [has-gas-gain? (and (exact-integer? cur-gas-gain-f)
                                   (>= cur-gas-gain-f sf)
                                   (<= (- frame cur-gas-gain-f) 160))]
               [has-tech-gain? (or has-mining-gain?
                                   (and aid (> (sc2-gas-cost aid 0) 0) has-gas-gain?))]
               [prev-th (hash-ref prev 'th-count total-th)]
               [bht0 (hash-ref prev 'backoff-ht (hash))]
               [bht (for/hash ([(k until) (in-hash bht0)]
                               #:when (< frame until))
                      (values k until))]
               [core-or-exp-saving?
                (and aid
                     (memq aid '(hatchery nexus command-center
                                 spawning-pool barracks gateway cybernetics-core
                                 roach-warren baneling-nest lair hive orbital-command
                                 factory starport robotics-facility stargate
                                 spire hydralisk-den twilight-council
                                 fleet-beacon greater-spire fusion-core robotics-bay
                                 templar-archive dark-shrine lurker-den ultralisk-cavern))
                     (if (exact-integer? workers) (> workers 0) #t)
                     (or (< minerals (sc2-min-cost aid 0))
                         (< gas (sc2-gas-cost aid 0)))
                     has-tech-gain?)]
               [nat-1base-saving?
                (and aid
                     (memq aid '(hatchery nexus command-center))
                     (< total-th 2)
                     (= total-th prev-th)
                     (if (exact-integer? workers) (> workers 0) #t)
                     (< minerals (sc2-min-cost aid 0))
                     has-mining-gain?)]
               [nat-age
                (cond
                  [nat-1base-saving? (max MAX-ESCROW-AGE-FRAMES 960)]
                  [core-or-exp-saving? (max MAX-ESCROW-AGE-FRAMES 672)]
                  [(and aid
                        (memq aid '(hatchery nexus command-center))
                        (< total-th 2)
                        (= total-th prev-th)
                        (> minerals sm))
                   (if (>= minerals 200) 672 448)]
                  [else MAX-ESCROW-AGE-FRAMES])]
               [expired? (and aid (>= (- frame sf) nat-age))])
          (if expired?
              (hash 'last-frame frame
                    'active-id #f
                    'start-frame frame
                    'start-min minerals
                    'peak-min minerals
                    'last-min minerals
                    'last-gas gas
                    'last-gain-frame -9999
                    'last-gas-gain-frame -9999
                    'th-count total-th
                    'backoff-ht (hash-set bht aid (+ frame ESCROW-EXPIRATION-BACKOFF-FRAMES)))
              (hash 'last-frame frame
                    'active-id aid
                    'start-frame sf
                    'start-min sm
                    'peak-min (max pm minerals)
                    'last-min minerals
                    'last-gas gas
                    'last-gain-frame cur-gain-f
                    'last-gas-gain-frame cur-gas-gain-f
                    'th-count total-th
                    'backoff-ht bht)))))
  (hash-set! *macro-escrow-state-ht* key cur)
  cur)

(define (macro-escrow-record-decision! race enemy-race frame minerals total-th saving-id scheduled-ids)
  (define key (list race enemy-race))
  (define cur (hash-ref *macro-escrow-state-ht* key #f))
  (when cur
    (define prev-aid (hash-ref cur 'active-id #f))
    (define bht (hash-ref cur 'backoff-ht (hash)))
    (define norm-save
      (if (and saving-id (not (eq? saving-id 'none)))
          (normalize-brain-sym saving-id)
          #f))
    (define sched-norm?
      (and norm-save
           (ormap (lambda (s) (eq? (normalize-brain-sym s) norm-save)) scheduled-ids)))
    (define next-aid
      (if (and norm-save
               (not sched-norm?)
               (not (memq norm-save '(overlord pylon supply-depot))))
          norm-save
          #f))
    (define next-sf
      (cond
        [(not next-aid) frame]
        [(eq? next-aid prev-aid) (hash-ref cur 'start-frame frame)]
        [else frame]))
    (define next-sm
      (cond
        [(not next-aid) minerals]
        [(eq? next-aid prev-aid) (hash-ref cur 'start-min minerals)]
        [else minerals]))
    (define next-pm
      (cond
        [(not next-aid) minerals]
        [(eq? next-aid prev-aid) (max (hash-ref cur 'peak-min minerals) minerals)]
        [else minerals]))
    (hash-set! *macro-escrow-state-ht* key
               (hash 'last-frame frame
                     'active-id next-aid
                     'start-frame next-sf
                     'start-min next-sm
                     'peak-min next-pm
                     'last-min minerals
                     'last-gas (hash-ref cur 'last-gas 0)
                     'last-gain-frame (if (and next-aid (eq? next-aid prev-aid))
                                          (hash-ref cur 'last-gain-frame -9999)
                                          -9999)
                     'last-gas-gain-frame (if (and next-aid (eq? next-aid prev-aid))
                                              (hash-ref cur 'last-gas-gain-frame -9999)
                                              -9999)
                     'th-count total-th
                     'backoff-ht bht))))

(define (macro-escrow-in-backoff? escrow-entry frame id)
  (define bht (if escrow-entry (hash-ref escrow-entry 'backoff-ht (hash)) (hash)))
  (define nid (normalize-brain-sym id))
  (< frame (hash-ref bht nid 0)))

(define (macro-brain-can-spend? decision id-sym cur-min cur-gas [cat-sym 'combat-unit])
  (define norm-id (normalize-brain-sym id-sym))
  (define node (lookup-sc2-tech-node norm-id))
  (define m-cost (if node (sc2-tech-node-min-cost node) (sc2-min-cost norm-id 0)))
  (define g-cost (if node (sc2-tech-node-gas-cost node) (sc2-gas-cost norm-id 0)))
  (define pslot (and node (sc2-tech-node-producer-slot node)))
  (define slot-blocked-by-escrow?
    (and node
         (memq (sc2-tech-node-kind node) '(research addon))
         pslot
         (memq pslot (macro-brain-decision-reserved-slots decision))
         (not (ormap (lambda (s) (same-brain-sym? norm-id s))
                     (macro-brain-decision-scheduled-ids decision)))))
  (define wd-idle-bank-flush-active?
    (let* ([sched (macro-brain-decision-priority-schedule decision)]
           [cat-ht (and (priority-schedule-result? sched)
                        (priority-schedule-result-category-utilities sched))])
      (and (hash? cat-ht)
           (not (not (hash-ref cat-ht 'wd-idle-bank-flush? #f))))))
  (define high-bank-tech-unlock?
    (let ([sav (macro-brain-decision-saving-for decision)])
      (and (or (>= cur-min 600)
               (and (>= cur-min 460)
                    (not (eq? cat-sym 'expansion))
                    (not (memq sav '(hatchery nexus command-center))))
               (and wd-idle-bank-flush-active?
                    (memq cat-sym '(combat-unit worker))
                    (not (memq sav '(hatchery nexus command-center)))))
           (or (= g-cost 0)
               (>= cur-gas 400)
               (<= (macro-brain-decision-reserved-gas-floor decision) 0))
           (not (memq sav '(overlord pylon supply-depot))))))
  (and (>= cur-min m-cost)
       (>= cur-gas g-cost)
       (or (eq? cat-sym 'supply)
           high-bank-tech-unlock?
           (same-brain-sym? norm-id (macro-brain-decision-saving-for decision))
           (ormap (lambda (r) (same-brain-sym? norm-id r))
                  (macro-brain-decision-repaired-prereqs decision))
           (and (not slot-blocked-by-escrow?)
                (let* ([sched (macro-brain-decision-priority-schedule decision)]
                       [cat-ht (if (priority-schedule-result? sched)
                                   (priority-schedule-result-category-utilities sched)
                                   (hash))]
                       [escrowed (if (hash? cat-ht) (hash-ref cat-ht 'escrowed-entries '()) '())]
                       [cat-Lookup-u (and (hash? cat-ht)
                                          (let ([cu-map (hash-ref cat-ht 'candidate-utilities (hash))])
                                            (hash-ref cu-map norm-id #f)))]
                       [sched-eff
                        (if (or cat-Lookup-u (not (priority-schedule-result? sched)) (not (hash? cat-ht)))
                            sched
                            (let ([cu-map (hash-ref cat-ht 'candidate-utilities (hash))])
                              (struct-copy priority-schedule-result sched
                                           [category-utilities
                                            (hash-set cat-ht 'candidate-utilities
                                                      (hash-set cu-map norm-id
                                                                (if (eq? cat-sym 'worker) 65.0 110.0)))])))])
                  (define bo-goal (macro-brain-decision-bo-active-goal decision))
                  (define bo-sym (and (pro-bo-goal? bo-goal) (pro-bo-goal-target-sym bo-goal)))
                  (priority-schedule-can-spend?
                   sched-eff norm-id cur-min cur-gas
                   #:category cat-sym
                   #:min-cost m-cost
                   #:gas-cost g-cost
                   #:bo-goal-sym bo-sym
                   #:bo-reserved-min (if (pair? escrowed) 0 (macro-brain-decision-reserved-min-floor decision))
                   #:bo-reserved-gas (if (pair? escrowed) 0 (macro-brain-decision-reserved-gas-floor decision))))))))

;; =============================================================================
;; 3. Fast Standalone Macro Simulator & Chaos Monkey Engine
;; =============================================================================
;; Simulates build orders and priority brain decisions at >10,000 frames/sec
;; without SC2_x64 or tactical/perception layers, including randomized Chaos
;; Monkey deletions of units, add-ons, and buildings (preserving main townhall).

(struct macro-sim-task
  (id             ;; symbol (e.g. 'spawning-pool, 'drone, 'stimpack)
   kind           ;; 'train | 'build | 'expand | 'morph | 'research | 'addon
   producer-slot  ;; symbol
   complete-frame ;; exact integer
   supply-add)    ;; exact nonnegative integer
  #:transparent)

(struct chaos-monkey-event
  (frame          ;; exact integer
   deleted-kind   ;; 'worker | 'supply | 'addon | 'tech-building | 'gas-building | 'expansion | 'combat-unit
   deleted-sym    ;; symbol
   deleted-count  ;; exact positive integer
   state-summary) ;; string
  #:transparent)

(struct macro-sim-state
  (race
   enemy-race
   frame
   minerals
   gas
   min-frac
   gas-frac
   ready-buildings   ;; mutable hash: symbol -> count
   in-progress-tasks ;; list of macro-sim-task
   units             ;; mutable hash: symbol -> count
   researched-upgs   ;; list of symbols
   larvae            ;; exact nonnegative integer (Zerg)
   peak-supply       ;; exact nonnegative integer
   chaos-events      ;; list of chaos-monkey-event
   priority-logs)    ;; list of [SCBOT_PRIORITY] strings
  #:mutable
  #:transparent)

(struct chaos-monkey-trial-result
  (race
   enemy-race
   seed
   frames-simulated
   chaos-deletions-count
   chaos-events
   recovered-all-bo-goals?
   unsatisfied-bo-goals
   final-workers
   final-bases
   final-supply-used
   final-supply-cap
   final-army-supply
   final-researched-upgrades
   final-ready-buildings
   sample-priority-logs)
  #:transparent)

(define (make-initial-macro-sim-state race [enemy-race 'Unknown] #:seed [seed 0])
  (define r-sym
    (case race
      [(Zerg zerg ZvZ ZvT ZvP) 'Zerg]
      [(Terran terran TvZ TvT TvP) 'Terran]
      [(Protoss protoss PvZ PvT PvP) 'Protoss]
      [(Random random RvZ RvT RvP)
       (list-ref '(Zerg Terran Protoss) (modulo (abs seed) 3))]
      [else 'Protoss]))
  (define resolved-enemy-race
    (if (not (eq? enemy-race 'Unknown))
        enemy-race
        (case race
          [(ZvZ TvZ PvZ RvZ) 'Zerg]
          [(ZvT TvT PvT RvT) 'Terran]
          [(ZvP TvP PvP RvP) 'Protoss]
          [else 'Unknown])))
  (define rb (make-hasheq))
  (define un (make-hasheq))
  (case r-sym
    [(Zerg)
     (hash-set! rb 'hatchery 1)
     (hash-set! un 'drone 12)
     (hash-set! un 'overlord 1)]
    [(Terran)
     (hash-set! rb 'command-center 1)
     (hash-set! un 'scv 12)]
    [else
     (hash-set! rb 'nexus 1)
     (hash-set! un 'probe 12)])
  (macro-sim-state r-sym resolved-enemy-race 0 50 0 0.0 0.0 rb '() un '() 3 12 '() '()))

(define (sim-recompute-supply st)
  (define rb (macro-sim-state-ready-buildings st))
  (define un (macro-sim-state-units st))
  (define tasks (macro-sim-state-in-progress-tasks st))
  ;; Supply cap from ready townhalls + supply providers
  (define cap-raw
    (+ (* 6 (+ (hash-ref rb 'hatchery 0) (hash-ref rb 'lair 0) (hash-ref rb 'hive 0)))
       (* 15 (+ (hash-ref rb 'command-center 0) (hash-ref rb 'orbital-command 0) (hash-ref rb 'planetary-fortress 0)))
       (* 15 (hash-ref rb 'nexus 0))
       (* 8 (+ (hash-ref un 'overlord 0)
               (hash-ref un 'overseer 0)
               (hash-ref un 'overlord-transport 0)
               (for/sum ([t (in-list tasks)]
                         #:when (memq (macro-sim-task-id t) '(overseer overlord-transport)))
                 1)))
       (* 8 (+ (hash-ref rb 'supply-depot 0) (hash-ref rb 'supply-depot-lowered 0)))
       (* 8 (hash-ref rb 'pylon 0))))
  (define supply-cap (min 200 cap-raw))
  ;; Supply used from alive units + in-progress unit trainings/morphs
  (define used-alive
    (for/sum ([(sym cnt) (in-hash un)])
      (define node (lookup-sc2-tech-node sym))
      (* cnt (if node (sc2-tech-node-supply-cost node) 0))))
  (define used-pending
    (for/sum ([t (in-list tasks)])
      (define node (lookup-sc2-tech-node (macro-sim-task-id t)))
      (if (and node
               (or (eq? (sc2-tech-node-kind node) 'train)
                   (and (eq? (sc2-tech-node-kind node) 'morph)
                        (memq (sc2-tech-node-producer-slot node)
                              '(roach zergling hydralisk corruptor)))))
          (sc2-tech-node-supply-cost node)
          0)))
  (define supply-used (+ used-alive used-pending))
  (define army-sup
    (for/sum ([(sym cnt) (in-hash un)]
              #:when (not (memq sym '(drone scv probe overlord))))
      (define node (lookup-sc2-tech-node sym))
      (* cnt (if node (sc2-tech-node-supply-cost node) 0))))
  (values supply-used supply-cap (- supply-cap supply-used) army-sup))

(define (sim-state->macro-world-state st
                                      #:under-attack? [under-attack? #f]
                                      #:requires-anti-air? [requires-anti-air? #f]
                                      #:requires-detection? [requires-detection? #f])
  (define race (macro-sim-state-race st))
  (define rb (macro-sim-state-ready-buildings st))
  (define un (macro-sim-state-units st))
  (define tasks (macro-sim-state-in-progress-tasks st))
  (define-values (sup-used sup-cap sup-left army-sup) (sim-recompute-supply st))

  (define ready-ht (for/hasheq ([(k v) (in-hash rb)] #:when (> v 0)) (values k v)))
  (define total-ht
    (for/fold ([ht ready-ht]) ([t (in-list tasks)])
      (define tid (macro-sim-task-id t))
      (define tkind (macro-sim-task-kind t))
      (if (memq tkind '(build expand morph addon))
          (hash-update ht tid add1 0)
          ht)))
  (define unit-ht
    (for/fold ([ht (for/hasheq ([(k v) (in-hash un)] #:when (> v 0)) (values k v))])
              ([t (in-list tasks)])
      (define tid (macro-sim-task-id t))
      (define tkind (macro-sim-task-kind t))
      (if (or (eq? tkind 'train)
              (and (eq? tkind 'morph)
                   (not (memq tid '(lair hive greater-spire orbital-command planetary-fortress)))))
          (hash-update ht tid add1 0)
          ht)))
  (define pend-upgs
    (for/list ([t (in-list tasks)]
               #:when (eq? (macro-sim-task-kind t) 'research))
      (macro-sim-task-id t)))
  (define pend-sup
    (for/sum ([t (in-list tasks)]
              #:when (> (macro-sim-task-supply-add t) 0))
      1))

  ;; Compute open facility/research slots
  (define busy-by-slot
    (for/fold ([ht (hasheq)]) ([t (in-list tasks)])
      (hash-update ht (macro-sim-task-producer-slot t) add1 0)))
  (define open-slots (make-hasheq))
  (define th-count
    (+ (bldg-count-equivalent ready-ht 'hatchery)
       (bldg-count-equivalent ready-ht 'command-center)
       (bldg-count-equivalent ready-ht 'nexus)))
  (hash-set! open-slots 'townhall (max 0 (- th-count (hash-ref busy-by-slot 'townhall 0))))
  (hash-set! open-slots 'larva (macro-sim-state-larvae st))
  (for ([fac-sym (in-list '(barracks barracks-techlab factory factory-techlab starport starport-techlab
                            gateway robotics-facility robotics-bay stargate fleet-beacon
                            cybernetics-core twilight-council templar-archive dark-shrine forge
                            spawning-pool roach-warren baneling-nest hydralisk-den lurker-den
                            infestation-pit spire greater-spire ultralisk-cavern evolution-chamber
                            engineering-bay armory ghost-academy fusion-core))])
    (define cap
      (case fac-sym
        [(barracks)
         (+ (bldg-count-equivalent ready-ht 'barracks)
            (bldg-count-equivalent ready-ht 'barracks-reactor))]
        [(factory)
         (+ (bldg-count-equivalent ready-ht 'factory)
            (bldg-count-equivalent ready-ht 'factory-reactor))]
        [(starport)
         (+ (bldg-count-equivalent ready-ht 'starport)
            (bldg-count-equivalent ready-ht 'starport-reactor))]
        [else
         (bldg-count-equivalent ready-ht fac-sym)]))
    (hash-set! open-slots fac-sym (max 0 (- cap (hash-ref busy-by-slot fac-sym 0)))))
  (hash-set! open-slots 'roach (hash-ref un 'roach 0))
  (hash-set! open-slots 'zergling (hash-ref un 'zergling 0))
  (hash-set! open-slots 'hydralisk (hash-ref un 'hydralisk 0))
  (hash-set! open-slots 'corruptor (hash-ref un 'corruptor 0))
  (hash-set! open-slots 'overlord (hash-ref un 'overlord 0))

  (define w-sym (case race [(Zerg) 'drone] [(Terran) 'scv] [else 'probe]))
  (define g-sym (case race [(Zerg) 'extractor] [(Terran) 'refinery] [else 'assimilator]))
  (define workers (hash-ref unit-ht w-sym 0))
  (define alive-w (hash-ref un w-sym 0))
  (define ready-g (bldg-count-equivalent ready-ht g-sym))
  (define sim-gas-w
    (if (<= alive-w 6)
        0
        (min (* 3 ready-g) (max 0 (exact-floor (* 0.32 (- alive-w 4)))))))
  (define sim-min-w (max 0 (- alive-w sim-gas-w)))
  (define th-sym (case race [(Zerg) 'hatchery] [(Terran) 'command-center] [else 'nexus]))
  (define active-bases (max 1 (bldg-count-equivalent total-ht th-sym)))

  (make-macro-world-state
   #:race race
   #:enemy-race (macro-sim-state-enemy-race st)
   #:frame (macro-sim-state-frame st)
   #:minerals (macro-sim-state-minerals st)
   #:gas (macro-sim-state-gas st)
   #:supply-used sup-used
   #:supply-cap sup-cap
   #:supply-left sup-left
   #:pending-supply pend-sup
   #:workers workers
   #:active-bases active-bases
   #:gas-harvesters sim-gas-w
   #:mineral-harvesters sim-min-w
   #:ready-building-counts ready-ht
   #:total-building-counts total-ht
   #:unit-counts unit-ht
   #:researched-upgrades (macro-sim-state-researched-upgs st)
   #:pending-upgrades pend-upgs
   #:open-facility-slots (for/hasheq ([(k v) (in-hash open-slots)]) (values k v))
   #:army-supply army-sup
   #:enemy-threat-supply (if under-attack? (max 6 (+ army-sup 4)) 0)
   #:under-attack? under-attack?
   #:requires-anti-air? requires-anti-air?
   #:requires-detection? requires-detection?
   #:supply-at-risk? (< sup-left 0)
   #:peak-supply-reached (macro-sim-state-peak-supply st)))

;; Chaos Monkey Deletion Operator:
;; Randomly deletes units, add-ons, or buildings (always preserving 1 main starting townhall).
(define (chaos-monkey-delete! st rng
                              #:target-category [forced-cat #f]
                              #:severity [severity 0.5])
  (define race (macro-sim-state-race st))
  (define frame (macro-sim-state-frame st))
  (define rb (macro-sim-state-ready-buildings st))
  (define un (macro-sim-state-units st))
  (define w-sym (case race [(Zerg) 'drone] [(Terran) 'scv] [else 'probe]))
  (define main-th-sym (case race [(Zerg) 'hatchery] [(Terran) 'command-center] [else 'nexus]))

  ;; Build list of deletable targets currently present in `st`
  (define deletable-candidates '())

  ;; 1. Workers (can delete up to 85% of workers, or down to 0 if minerals >= 50)
  (define cur-workers (hash-ref un w-sym 0))
  (when (> cur-workers 1)
    (set! deletable-candidates (cons (list 'worker w-sym cur-workers) deletable-candidates)))

  ;; 2. Supply providers (`overlord`, `supply-depot`, `pylon`)
  (case race
    [(Zerg)
     (when (> (hash-ref un 'overlord 0) 0)
       (set! deletable-candidates (cons (list 'supply 'overlord (hash-ref un 'overlord 0)) deletable-candidates)))]
    [(Terran)
     (when (> (hash-ref rb 'supply-depot 0) 0)
       (set! deletable-candidates (cons (list 'supply 'supply-depot (hash-ref rb 'supply-depot 0)) deletable-candidates)))]
    [else
     (when (> (hash-ref rb 'pylon 0) 0)
       (set! deletable-candidates (cons (list 'supply 'pylon (hash-ref rb 'pylon 0)) deletable-candidates)))])

  ;; 3. Add-ons (`barracks-techlab`, `barracks-reactor`, `factory-techlab`, `starport-reactor`, `starport-techlab`)
  (for ([asym (in-list '(barracks-techlab barracks-reactor factory-techlab factory-reactor starport-reactor starport-techlab))])
    (when (> (hash-ref rb asym 0) 0)
      (set! deletable-candidates (cons (list 'addon asym (hash-ref rb asym 0)) deletable-candidates))))

  ;; 4. Gas buildings (`extractor`, `refinery`, `assimilator`)
  (for ([gsym (in-list '(extractor refinery assimilator))])
    (when (> (hash-ref rb gsym 0) 0)
      (set! deletable-candidates (cons (list 'gas-building gsym (hash-ref rb gsym 0)) deletable-candidates))))

  ;; 5. Tech & Production Buildings (excluding main starting townhall)
  (for ([bsym (in-list '(spawning-pool roach-warren baneling-nest evolution-chamber hydralisk-den lurker-den
                         infestation-pit spire ultralisk-cavern spine-crawler spore-crawler
                         barracks factory starport engineering-bay armory ghost-academy fusion-core bunker missile-turret
                         gateway cybernetics-core robotics-facility robotics-bay stargate fleet-beacon
                         twilight-council templar-archive dark-shrine forge photon-cannon shield-battery))])
    (when (> (hash-ref rb bsym 0) 0)
      (set! deletable-candidates (cons (list 'tech-building bsym (hash-ref rb bsym 0)) deletable-candidates))))

  ;; 6. Expansion Townhalls (only if total townhalls > 1 so main starting townhall is NEVER deleted!)
  (define total-ths (bldg-count-equivalent rb main-th-sym))
  (when (> total-ths 1)
    (when (> (hash-ref rb main-th-sym 0) 1)
      (set! deletable-candidates (cons (list 'expansion main-th-sym (sub1 (hash-ref rb main-th-sym 0))) deletable-candidates))))

  ;; 7. Combat units & Queens
  (for ([(usym cnt) (in-hash un)]
        #:when (and (> cnt 0) (not (memq usym (list w-sym 'overlord)))))
    (set! deletable-candidates (cons (list 'combat-unit usym cnt) deletable-candidates)))

  (define filtered
    (if forced-cat
        (let ([f (filter (lambda (x) (eq? (first x) forced-cat)) deletable-candidates)])
          (if (null? f) deletable-candidates f))
        deletable-candidates))

  (cond
    [(null? filtered) #f]
    [else
     (define idx (random (length filtered) rng))
     (match-define (list dkind dsym avail-cnt) (list-ref filtered idx))
     (define del-cnt
       (case dkind
         [(worker)
          (define max-del
            (if (>= (macro-sim-state-minerals st) 50)
                avail-cnt ;; Can even wipe to 0 workers if >= 50M in bank!
                (max 1 (sub1 avail-cnt))))
          (max 1 (min max-del (exact-ceiling (* severity avail-cnt))))]
         [(expansion) 1]
         [else (max 1 (min avail-cnt (exact-ceiling (* severity avail-cnt))))]))

     ;; Apply deletion to `un` or `rb`
     (if (memq dkind '(worker combat-unit))
         (hash-set! un dsym (max 0 (- (hash-ref un dsym 0) del-cnt)))
         (if (and (eq? dkind 'supply) (eq? dsym 'overlord))
             (hash-set! un 'overlord (max 0 (- (hash-ref un 'overlord 0) del-cnt)))
             (hash-set! rb dsym (max (if (eq? dsym main-th-sym) 1 0)
                                     (- (hash-ref rb dsym 0) del-cnt)))))

     ;; If a parent building was deleted (e.g., all Barracks deleted), also delete orphaned add-ons
     (when (and (eq? dsym 'barracks) (= (hash-ref rb 'barracks 0) 0))
       (hash-set! rb 'barracks-techlab 0)
       (hash-set! rb 'barracks-reactor 0))
     (when (and (eq? dsym 'factory) (= (hash-ref rb 'factory 0) 0))
       (hash-set! rb 'factory-techlab 0)
       (hash-set! rb 'factory-reactor 0))
     (when (and (eq? dsym 'starport) (= (hash-ref rb 'starport 0) 0))
       (hash-set! rb 'starport-techlab 0)
       (hash-set! rb 'starport-reactor 0))

     (define-values (su sc sl _as) (sim-recompute-supply st))
     (define ev
       (chaos-monkey-event
        frame dkind dsym del-cnt
        (format "f=~a deleted ~ax ~a (~a) -> sup=~a/~a(left=~a) workers=~a bank=~aM/~aG"
                frame del-cnt dsym dkind su sc sl
                (hash-ref un w-sym 0)
                (macro-sim-state-minerals st)
                (macro-sim-state-gas st))))
     (set-macro-sim-state-chaos-events! st (cons ev (macro-sim-state-chaos-events st)))
     ev]))

;; Advances `macro-sim-state` by `dt-frames`: completes tasks, harvests, regenerates larvae, steps brain, executes.
(define (step-macro-sim! st [dt-frames 8]
                         #:under-attack? [under-attack? #f]
                         #:requires-anti-air? [requires-anti-air? #f]
                         #:requires-detection? [requires-detection? #f])
  (define race (macro-sim-state-race st))
  (define frame (+ (macro-sim-state-frame st) dt-frames))
  (set-macro-sim-state-frame! st frame)
  (define rb (macro-sim-state-ready-buildings st))
  (define un (macro-sim-state-units st))

  ;; 1. Complete finished construction / training / morph / research tasks
  (define-values (done-tasks rem-tasks)
    (partition (lambda (t) (<= (macro-sim-task-complete-frame t) frame))
               (macro-sim-state-in-progress-tasks st)))
  (set-macro-sim-state-in-progress-tasks! st rem-tasks)
  (for ([t (in-list done-tasks)])
    (define tid (macro-sim-task-id t))
    (define tkind (macro-sim-task-kind t))
    (case tkind
      [(build expand addon)
       (hash-update! rb tid add1 0)]
      [(morph)
       (case tid
        [(lair)
          (when (> (hash-ref rb 'hatchery 0) 0)
            (hash-update! rb 'hatchery sub1 0))
          (hash-update! rb 'lair add1 0)]
        [(hive)
          (when (> (hash-ref rb 'lair 0) 0)
            (hash-update! rb 'lair sub1 0))
          (hash-update! rb 'hive add1 0)]
        [(greater-spire)
          (when (> (hash-ref rb 'spire 0) 0)
            (hash-update! rb 'spire sub1 0))
          (hash-update! rb 'greater-spire add1 0)]
        [(orbital-command)
          (when (> (hash-ref rb 'command-center 0) 0)
            (hash-update! rb 'command-center sub1 0))
          (hash-update! rb 'orbital-command add1 0)]
        [(planetary-fortress)
          (when (> (hash-ref rb 'command-center 0) 0)
            (hash-update! rb 'command-center sub1 0))
          (hash-update! rb 'planetary-fortress add1 0)]
         [else
          (hash-update! un tid add1 0)])]
      [(train)
       (hash-update! un tid add1 0)]
      [(research)
       (set-macro-sim-state-researched-upgs!
        st (remove-duplicates (cons tid (macro-sim-state-researched-upgs st)) eq?))]))

  ;; 2. Resource harvesting (LotV rates: ~1.05 M/worker/sec, ~0.95 G/gas-worker/sec)
  (define w-sym (case race [(Zerg) 'drone] [(Terran) 'scv] [else 'probe]))
  (define g-sym (case race [(Zerg) 'extractor] [(Terran) 'refinery] [else 'assimilator]))
  (define total-w (hash-ref un w-sym 0))
  (define ready-g (bldg-count-equivalent rb g-sym))
  ;; Gas worker allocation: never pull workers into gas if total-w <= 6, leaving >= 4 on minerals!
  (define gas-w
    (if (<= total-w 6)
        0
        (min (* 3 ready-g) (max 0 (exact-floor (* 0.32 (- total-w 4)))))))
  (define min-w (max 0 (- total-w gas-w)))
  (define dt-sec (/ (exact->inexact dt-frames) 22.4))
  (define m-0 (+ (macro-sim-state-min-frac st) (* min-w 1.08 dt-sec)
                 ;; Orbital Command MULE bonus (~3.5 worker equivalents per Orbital)
                 (* (bldg-count-equivalent rb 'orbital-command) 3.2 dt-sec)))
  (define g-0 (+ (macro-sim-state-gas-frac st) (* gas-w 0.98 dt-sec)))
  (define m-add (exact-floor m-0))
  (define g-add (exact-floor g-0))
  (set-macro-sim-state-minerals! st (+ (macro-sim-state-minerals st) m-add))
  (set-macro-sim-state-gas! st (+ (macro-sim-state-gas st) g-add))
  (set-macro-sim-state-min-frac! st (- m-0 m-add))
  (set-macro-sim-state-gas-frac! st (- g-0 g-add))

  ;; 3. Zerg larva regeneration (1 per hatchery + Queen inject bonus)
  (when (eq? race 'Zerg)
    (define ths (bldg-count-equivalent rb 'hatchery))
    (define queens (hash-ref un 'queen 0))
    (when (zero? (modulo frame 120))
      (set-macro-sim-state-larvae!
       st (min (* 19 (max 1 ths))
               (+ (macro-sim-state-larvae st) ths (* 2 (min ths queens)))))))

  ;; Update peak supply watermark
  (define-values (su _sc _sl _as) (sim-recompute-supply st))
  (when (> su (macro-sim-state-peak-supply st))
    (set-macro-sim-state-peak-supply! st su))

  ;; 4. Run the pure Core Priority & Build-Order Brain
  (define wstate
    (sim-state->macro-world-state
     st
     #:under-attack? under-attack?
     #:requires-anti-air? requires-anti-air?
     #:requires-detection? requires-detection?))
  (define decision (step-priority-macro-brain wstate))

  (when (zero? (modulo frame 160))
    (set-macro-sim-state-priority-logs!
     st (cons (macro-brain-decision-log-line decision)
              (macro-sim-state-priority-logs st))))

  ;; 5. Execute scheduled candidates up to open producer slots while respecting reserved min/gas floors.
  (define min-flr (macro-brain-decision-reserved-min-floor decision))
  (define gas-flr (macro-brain-decision-reserved-gas-floor decision))
  (define open-slots-ht (hash-copy (macro-world-state-open-facility-slots wstate)))
  (define-values (cur-su cur-sc cur-sl _cur-as) (sim-recompute-supply st))
  (define rem-sup-sim cur-sl)

  (for ([sym (in-list (macro-brain-decision-scheduled-ids decision))])
    (define node (lookup-sc2-tech-node sym))
    (when node
      (define kind (sc2-tech-node-kind node))
      (define cat (sc2-tech-node-category node))
      (define pslot (sc2-tech-node-producer-slot node))
      (define m-cost (sc2-tech-node-min-cost node))
      (define g-cost (sc2-tech-node-gas-cost node))
      (define s-cost (sc2-tech-node-supply-cost node))
      (define max-iters
        (if (memq cat '(worker combat-unit))
            (min 3 (max 1 (hash-ref open-slots-ht pslot 1)))
            1))
      (for ([iter (in-range max-iters)])
        (define slot-avail (if (eq? pslot 'worker) (hash-ref un w-sym 0) (hash-ref open-slots-ht pslot 0)))
        (define floor-ok?
          (or (= iter 0)
              (and (>= (- (macro-sim-state-minerals st) m-cost) min-flr)
                   (or (= g-cost 0) (>= (- (macro-sim-state-gas st) g-cost) gas-flr)))))
        (define supply-ok? (or (<= s-cost 0) (>= rem-sup-sim s-cost)))
        (when (and (> slot-avail 0)
                   supply-ok?
                   floor-ok?
                   (>= (macro-sim-state-minerals st) m-cost)
                   (>= (macro-sim-state-gas st) g-cost))
          (set-macro-sim-state-minerals! st (- (macro-sim-state-minerals st) m-cost))
          (set-macro-sim-state-gas! st (- (macro-sim-state-gas st) g-cost))
          (set! rem-sup-sim (- rem-sup-sim s-cost))
          (unless (eq? pslot 'worker)
            (hash-update! open-slots-ht pslot sub1 0))
          ;; Zerg building consumes a Drone; Zerg larva train consumes 1 larva; morph consumes source unit
          (when (and (eq? race 'Zerg) (memq kind '(build expand)))
            (when (> (hash-ref un 'drone 0) 1)
              (hash-update! un 'drone sub1 0)))
          (when (eq? pslot 'larva)
            (set-macro-sim-state-larvae! st (max 0 (sub1 (macro-sim-state-larvae st)))))
          (when (and (eq? kind 'morph)
                     (memq pslot '(roach zergling hydralisk corruptor overlord)))
            (when (> (hash-ref un pslot 0) 0)
              (hash-update! un pslot sub1 0)))
          (define task
            (macro-sim-task sym
                            kind
                            pslot
                            (+ frame (sc2-tech-node-build-frames node))
                            (sc2-tech-node-supply-provided node)))
          (set-macro-sim-state-in-progress-tasks!
           st (cons task (macro-sim-state-in-progress-tasks st)))))))
  decision)

;; Runs a Chaos Monkey Build-Order recovery trial with random deletion waves and verifies full BO completion.
(define (run-chaos-monkey-build-order-trial
         #:race [race 'Zerg]
         #:enemy-race [enemy-race 'Unknown]
         #:seed [seed 42]
         #:max-frames [max-frames 14000]
         #:dt-frames [dt-frames 8]
         #:deletion-frames [deletion-frames '(1600 3200 4800 6400)]
         #:forced-deletion-categories [forced-categories '()]
         #:severity [severity 0.65])
  (define (seed-elem offset)
    (add1 (modulo (abs (+ seed offset)) 4294967000)))
  (define rng
    (vector->pseudo-random-generator
     (vector (seed-elem 1) (seed-elem 7) (seed-elem 13)
             (seed-elem 29) (seed-elem 53) (seed-elem 97))))
  (define st (make-initial-macro-sim-state race enemy-race #:seed seed))
  (define resolved-race (macro-sim-state-race st))
  (define resolved-enemy-race (macro-sim-state-enemy-race st))
  (define del-table
    (for/hash ([f (in-list deletion-frames)]
               [idx (in-naturals)])
      (define cat (and (< idx (length forced-categories)) (list-ref forced-categories idx)))
      (values f cat)))

  (for ([f (in-range dt-frames (add1 max-frames) dt-frames)])
    (when (hash-has-key? del-table f)
      (chaos-monkey-delete! st rng
                            #:target-category (hash-ref del-table f #f)
                            #:severity severity))
    (step-macro-sim! st dt-frames))

  (define wstate (sim-state->macro-world-state st))
  (define rb (macro-world-state-ready-building-counts wstate))
  (define tb (macro-world-state-total-building-counts wstate))
  (define uc (macro-world-state-unit-counts wstate))
  (define upgs (append (macro-world-state-researched-upgrades wstate)
                       (macro-world-state-pending-upgrades wstate)))
  (define steps (pro-build-order-steps-for-matchup resolved-race resolved-enemy-race))

  ;; Check which build-order structural/upgrade goals are satisfied at the end of recovery
  (define unsatisfied
    (filter (lambda (g)
              (match-define (pro-bo-goal kind sym tgt-cnt _ _ _) g)
              (case kind
                [(build expand morph)
                 (< (bldg-count-equivalent tb sym) tgt-cnt)]
                [(research)
                 (not (memq sym upgs))]
                [(train)
                 ;; For unit train goals (e.g. overlord/queen/zergling/stalker/immortal/viking-fighter/raven/sentry),
                 ;; check that prerequisite structure is ready and unit count >= 1
                 (and (not (memq sym '(overlord zergling)))
                      (< (unit-count-equivalent uc sym) 1))]
                [else #f]))
            steps))

  (chaos-monkey-trial-result
   resolved-race
   resolved-enemy-race
   seed
   max-frames
   (length (macro-sim-state-chaos-events st))
   (reverse (macro-sim-state-chaos-events st))
   (null? unsatisfied)
   unsatisfied
   (macro-world-state-workers wstate)
   (macro-world-state-active-bases wstate)
   (macro-world-state-supply-used wstate)
   (macro-world-state-supply-cap wstate)
   (macro-world-state-army-supply wstate)
   (macro-world-state-researched-upgrades wstate)
   rb
   (reverse (take (macro-sim-state-priority-logs st)
                  (min 8 (length (macro-sim-state-priority-logs st)))))))

;; Runs a multi-matchup Chaos Monkey campaign across Zerg, Terran, Protoss (and optional Random) build orders
(define (run-chaos-monkey-campaign
         #:trials-per-race [trials-per-race 6]
         #:max-frames [max-frames 14000]
         #:severity [severity 0.65]
         #:include-random? [include-random? #f])
  (define base-matchups '((Zerg Zerg) (Zerg Terran) (Zerg Protoss)
                          (Terran Zerg) (Terran Terran) (Terran Protoss)
                          (Protoss Zerg) (Protoss Terran) (Protoss Protoss)))
  (define matchups
    (if include-random?
        (append base-matchups '((Random Terran) (Random Zerg) (Random Protoss)))
        base-matchups))
  (define category-rotations
    '((supply tech-building addon worker)
      (worker gas-building tech-building supply)
      (tech-building expansion addon combat-unit)
      (supply worker tech-building gas-building)))
  (for*/list ([m (in-list matchups)]
              [t-idx (in-range trials-per-race)])
    (match-define (list r er) m)
    (define rot (list-ref category-rotations (modulo t-idx (length category-rotations))))
    (run-chaos-monkey-build-order-trial
     #:race r
     #:enemy-race er
     #:seed (+ 100 (* 37 t-idx) (equal-hash-code m))
     #:max-frames max-frames
     #:forced-deletion-categories rot
     #:severity severity)))

