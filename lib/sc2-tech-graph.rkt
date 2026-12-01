#lang racket/base

;; =============================================================================
;; Layer 0 Canonical SC2 LotV Tech, Cost, Build-Time, Slot & Prerequisite DAG
;; (`lib/sc2-tech-graph.rkt`)
;;
;; Single source of truth for Layer 1 (`builds/*`) and Layer 2 (`lib/macro/*`).
;; Preserves live SC2 5.0.14+ `ResponseData` hydration via `SC2-LIVE-DATA-ACTIVE?`
;; from `lib/sc2-game-constants.rkt` while keeping zero upward dependencies.
;; =============================================================================

(require (for-syntax racket/base racket/struct-info)
         racket/list
         "sc2-types.rkt"
         "sc2-game-constants.rkt")

(provide (struct-out sc2-tech-node)
         (struct-out build-order-tree-node)
         SC2-TECH-NODES-LIST
         SC2-TECH-GRAPH
         lookup-sc2-tech-node
         sc2-unit-spawn-count
         sc2-combat-unit-resource-value
         sc2-upgrade-researcher-slot
         sc2-addon-parent-facility
         ZERG-BUILD-ORDER-TREE
         TERRAN-BUILD-ORDER-TREE
         PROTOSS-BUILD-ORDER-TREE
         ZERG-BO-NODE-BY-ID
         TERRAN-BO-NODE-BY-ID
         PROTOSS-BO-NODE-BY-ID
         lookup-race-build-order-tree
         lookup-race-bo-node-by-id)

(struct raw-sc2-tech-node
  (id                   ;; Symbol (e.g. 'zergling, 'barracks-techlab, 'stimpack)
   race                 ;; 'Zerg | 'Terran | 'Protoss
   kind                 ;; 'train | 'build | 'expand | 'morph | 'research | 'addon
   category             ;; 'supply | 'worker | 'expansion | 'counter-tech | 'tech-upgrade | 'production-scaling | 'combat-unit
   static-min-cost      ;; Exact-Nonnegative-Integer
   static-gas-cost      ;; Exact-Nonnegative-Integer
   static-supply-cost   ;; Exact-Nonnegative-Integer (per command; 'zergling = 1 for 2 lings)
   supply-provided      ;; Exact-Nonnegative-Integer
   static-build-frames  ;; Exact-Positive-Integer (at 22.4 fps Faster)
   producer-slot        ;; Symbol: 'larva | 'townhall | 'worker | 'barracks | 'barracks-techlab | ...
   static-prereqs       ;; (Listof Symbol)
   unique?)             ;; Boolean: #t for singleton tech buildings & research upgrades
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
   (sc2-tech-node 'gravitic-drive 'Protoss 'research 'tech-upgrade 100 100 0 0 1280 'robotics-bay '(robotics-bay) #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'hyperflight-rotors 'Terran 'research 'tech-upgrade 150 150 0 0 2240 'starport-techlab '(starport-techlab) #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'cyclone-lock-on-damage 'Terran 'research 'tech-upgrade 100 100 0 0 1760 'factory-techlab '(factory-techlab) #t) ; physics: LotV tech cost/frames
   ;; ZERG
   (sc2-tech-node 'hatchery               'Zerg 'expand   'expansion          275   0 0 6 1590 'worker            '()                                 #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'drone                  'Zerg 'train    'worker              50   0 1 0  270 'larva             '()                                 #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'overlord               'Zerg 'train    'supply             100   0 0 8  400 'larva             '()                                 #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'extractor              'Zerg 'build    'production-scaling  25   0 0 0  480 'worker            '()                                 #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'spawning-pool          'Zerg 'build    'production-scaling 200   0 0 0 1040 'worker            '(hatchery)                         #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'queen                  'Zerg 'train    'counter-tech       175   0 2 0  800 'townhall          '(spawning-pool)                    #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'zergling               'Zerg 'train    'combat-unit         50   0 1 0  380 'larva             '(spawning-pool)                    #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'spine-crawler          'Zerg 'build    'counter-tech       100   0 0 0  800 'worker            '(spawning-pool)                    #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'spore-crawler          'Zerg 'build    'counter-tech        75   0 0 0  480 'worker            '(spawning-pool)                    #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'roach-warren           'Zerg 'build    'production-scaling 150   0 0 0  880 'worker            '(spawning-pool)                    #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'baneling-nest          'Zerg 'build    'production-scaling 100  50 0 0  960 'worker            '(spawning-pool)                    #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'evolution-chamber      'Zerg 'build    'production-scaling  75   0 0 0  560 'worker            '(hatchery)                         #f) ; physics: multi-instance upgrade bay
   (sc2-tech-node 'roach                  'Zerg 'train    'combat-unit         75  25 2 0  430 'larva             '(roach-warren)                     #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'ravager                'Zerg 'morph    'combat-unit         25  75 1 0  190 'roach             '(roach-warren)                     #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'baneling               'Zerg 'morph    'combat-unit         25  25 0 0  320 'zergling          '(baneling-nest)                    #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'lair                   'Zerg 'morph    'tech-upgrade       150 100 0 0 1280 'townhall          '(spawning-pool)                    #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'overseer               'Zerg 'morph    'counter-tech        50  50 0 0  270 'overlord          '(lair)                             #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'overlord-transport     'Zerg 'morph    'combat-unit         25  25 0 0  270 'overlord          '(lair)                             #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'hydralisk-den          'Zerg 'build    'counter-tech       100 100 0 0  640 'worker            '(lair)                             #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'hydralisk              'Zerg 'train    'combat-unit        100  50 2 0  540 'larva             '(hydralisk-den)                    #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'lurker-den             'Zerg 'build    'counter-tech       100 150 0 0 1288 'worker            '(hydralisk-den lair)               #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'lurker                 'Zerg 'morph    'combat-unit         50 100 1 0  403 'hydralisk         '(lurker-den)                       #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'infestation-pit        'Zerg 'build    'tech-upgrade       100 100 0 0  800 'worker            '(lair)                             #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'infestor               'Zerg 'train    'combat-unit        100 150 2 0  670 'larva             '(infestation-pit)                  #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'swarm-host             'Zerg 'train    'combat-unit        100  75 3 0  640 'larva             '(infestation-pit)                  #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'nydus-network          'Zerg 'build    'tech-upgrade       150 150 0 0  800 'worker            '(lair)                             #f) ; physics: multi-instance Nydus Network
   (sc2-tech-node 'nydus-worm             'Zerg 'build    'combat-unit         75  75 0 0  288 'nydus-network     '(nydus-network)                    #f) ; physics: Nydus Worm 75M/75G/12.9s
   (sc2-tech-node 'hive                   'Zerg 'morph    'tech-upgrade       200 150 0 0 1600 'townhall          '(infestation-pit lair)             #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'viper                  'Zerg 'train    'combat-unit        100 200 3 0  640 'larva             '(hive)                             #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'ultralisk-cavern       'Zerg 'build    'tech-upgrade       150 200 0 0 1040 'worker            '(hive)                             #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'ultralisk              'Zerg 'train    'combat-unit        275 200 6 0  880 'larva             '(ultralisk-cavern)                 #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'spire                  'Zerg 'build    'tech-upgrade       200 200 0 0 1600 'worker            '(lair)                             #f) ; physics: multi-instance spire allowed
   (sc2-tech-node 'greater-spire          'Zerg 'morph    'tech-upgrade       100 150 0 0 1600 'spire             '(spire hive)                       #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'mutalisk               'Zerg 'train    'combat-unit        100 100 2 0  540 'larva             '(spire)                            #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'corruptor              'Zerg 'train    'combat-unit        150 100 2 0  640 'larva             '(spire)                            #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'brood-lord             'Zerg 'morph    'combat-unit        150 150 2 0  540 'corruptor         '(greater-spire)                    #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'metabolic-boost        'Zerg 'research 'tech-upgrade       100 100 0 0 1760 'spawning-pool     '(spawning-pool)                    #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'zergling-attackspeed   'Zerg 'research 'tech-upgrade       200 200 0 0 2080 'spawning-pool     '(spawning-pool hive)               #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'burrow                 'Zerg 'research 'tech-upgrade       100 100 0 0 1600 'townhall          '(hatchery)                         #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'pneumatized-carapace   'Zerg 'research 'tech-upgrade       100 100 0 0  960 'townhall          '(hatchery)                         #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'glial-reconstitution   'Zerg 'research 'tech-upgrade       100 100 0 0 1760 'roach-warren      '(roach-warren lair)                #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'tunneling-claws        'Zerg 'research 'tech-upgrade       100 100 0 0 1760 'roach-warren      '(roach-warren lair)                #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'centrifical-hooks      'Zerg 'research 'tech-upgrade       150 150 0 0 1760 'baneling-nest     '(baneling-nest lair)               #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'zerg-melee-weapons-1   'Zerg 'research 'tech-upgrade       100 100 0 0 2560 'evolution-chamber '(evolution-chamber)                #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'zerg-melee-weapons-2   'Zerg 'research 'tech-upgrade       150 150 0 0 3040 'evolution-chamber '(evolution-chamber lair)           #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'zerg-melee-weapons-3   'Zerg 'research 'tech-upgrade       200 200 0 0 3520 'evolution-chamber '(evolution-chamber hive)           #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'zerg-missile-weapons-1 'Zerg 'research 'tech-upgrade       100 100 0 0 2560 'evolution-chamber '(evolution-chamber)                #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'zerg-missile-weapons-2 'Zerg 'research 'tech-upgrade       150 150 0 0 3040 'evolution-chamber '(evolution-chamber lair)           #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'zerg-missile-weapons-3 'Zerg 'research 'tech-upgrade       200 200 0 0 3520 'evolution-chamber '(evolution-chamber hive)           #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'zerg-ground-armor-1    'Zerg 'research 'tech-upgrade       150 150 0 0 2560 'evolution-chamber '(evolution-chamber)                #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'zerg-ground-armor-2    'Zerg 'research 'tech-upgrade       225 225 0 0 3040 'evolution-chamber '(evolution-chamber lair)           #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'zerg-ground-armor-3    'Zerg 'research 'tech-upgrade       300 300 0 0 3520 'evolution-chamber '(evolution-chamber hive)           #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'zerg-flyer-weapons-1   'Zerg 'research 'tech-upgrade       100 100 0 0 2560 'spire             '(spire)                            #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'zerg-flyer-weapons-2   'Zerg 'research 'tech-upgrade       175 175 0 0 3040 'spire             '(spire lair)                       #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'zerg-flyer-weapons-3   'Zerg 'research 'tech-upgrade       250 250 0 0 3520 'spire             '(spire hive)                       #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'zerg-flyer-armor-1     'Zerg 'research 'tech-upgrade       150 150 0 0 2560 'spire             '(spire)                            #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'zerg-flyer-armor-2     'Zerg 'research 'tech-upgrade       225 225 0 0 3040 'spire             '(spire lair)                       #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'zerg-flyer-armor-3     'Zerg 'research 'tech-upgrade       300 300 0 0 3520 'spire             '(spire hive)                       #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'grooved-spines         'Zerg 'research 'tech-upgrade       100 100 0 0 1120 'hydralisk-den     '(hydralisk-den)                    #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'muscular-augments      'Zerg 'research 'tech-upgrade       100 100 0 0 1120 'hydralisk-den     '(hydralisk-den lair)               #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'hydralisk-frenzy       'Zerg 'research 'tech-upgrade       100 100 0 0 1440 'hydralisk-den     '(hydralisk-den hive)               #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'adaptive-talons        'Zerg 'research 'tech-upgrade       150 150 0 0 1120 'lurker-den        '(lurker-den hive)                  #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'seismic-spines         'Zerg 'research 'tech-upgrade       150 150 0 0 1280 'lurker-den        '(lurker-den hive)                  #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'neural-parasite        'Zerg 'research 'tech-upgrade       150 150 0 0 1760 'infestation-pit   '(infestation-pit)                  #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'chitinous-plating      'Zerg 'research 'tech-upgrade       150 150 0 0 1760 'ultralisk-cavern  '(ultralisk-cavern)                 #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'anabolic-synthesis     'Zerg 'research 'tech-upgrade       150 150 0 0  960 'ultralisk-cavern  '(ultralisk-cavern hive)            #t) ; physics: LotV tech cost/frames

   ;; TERRAN
   (sc2-tech-node 'command-center                    'Terran 'expand   'expansion          400   0 0 15 1600 'worker            '()                                 #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'scv                               'Terran 'train    'worker              50   0 1  0  270 'townhall          '()                                 #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'supply-depot                      'Terran 'build    'supply             100   0 0  8  480 'worker            '()                                 #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'refinery                          'Terran 'build    'production-scaling  75   0 0  0  480 'worker            '()                                 #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'barracks                          'Terran 'build    'production-scaling 150   0 0  0 1040 'worker            '(supply-depot)                     #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'orbital-command                   'Terran 'morph    'tech-upgrade       150   0 0  0  560 'townhall          '(barracks)                         #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'planetary-fortress                'Terran 'morph    'counter-tech       150 150 0  0  800 'townhall          '(engineering-bay)                  #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'barracks-techlab                  'Terran 'addon    'production-scaling  50  25 0  0  400 'barracks          '(barracks)                         #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'barracks-reactor                  'Terran 'addon    'production-scaling  50  50 0  0  800 'barracks          '(barracks)                         #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'marine                            'Terran 'train    'combat-unit         50   0 1  0  400 'barracks          '(barracks)                         #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'marauder                          'Terran 'train    'combat-unit        100  25 2  0  480 'barracks          '(barracks barracks-techlab)        #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'reaper                            'Terran 'train    'combat-unit         50  50 1  0  720 'barracks          '(barracks)                         #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'ghost-academy                     'Terran 'build    'tech-upgrade       150  50 0  0  640 'worker            '(barracks)                         #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'ghost                             'Terran 'train    'combat-unit        150 125 2  0  640 'barracks          '(barracks barracks-techlab ghost-academy) #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'factory                           'Terran 'build    'production-scaling 150 100 0  0  960 'worker            '(barracks)                         #f) ; physics: multi-instance production
   (sc2-tech-node 'factory-techlab                   'Terran 'addon    'counter-tech        50  25 0  0  400 'factory           '(factory)                          #f) ; physics: multi-instance addon
   (sc2-tech-node 'factory-reactor                   'Terran 'addon    'production-scaling  50  50 0  0  800 'factory           '(factory)                          #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'hellion                           'Terran 'train    'combat-unit        100   0 2  0  480 'factory           '(factory)                          #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'hellbat                           'Terran 'train    'combat-unit        100   0 2  0  480 'factory           '(factory armory)                   #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'widow-mine                        'Terran 'train    'combat-unit         75  25 2  0  450 'factory           '(factory)                          #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'cyclone                           'Terran 'train    'combat-unit        150 100 3  0  720 'factory           '(factory factory-techlab)          #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'siege-tank                        'Terran 'train    'combat-unit        150 125 3  0  720 'factory           '(factory factory-techlab)          #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'thor                              'Terran 'train    'combat-unit        300 200 6  0  960 'factory           '(factory factory-techlab armory)   #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'starport                          'Terran 'build    'production-scaling 150 100 0  0  800 'worker            '(factory)                          #f) ; physics: multi-instance production
   (sc2-tech-node 'starport-reactor                  'Terran 'addon    'production-scaling  50  50 0  0  800 'starport          '(starport)                         #f) ; physics: multi-instance addon
   (sc2-tech-node 'starport-techlab                  'Terran 'addon    'production-scaling  50  25 0  0  400 'starport          '(starport)                         #f) ; physics: multi-instance addon
   (sc2-tech-node 'medivac                           'Terran 'train    'combat-unit        100 100 2  0  670 'starport          '(starport)                         #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'viking-fighter                    'Terran 'train    'counter-tech       150  75 2  0  670 'starport          '(starport)                         #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'liberator                         'Terran 'train    'combat-unit        150 125 3  0  960 'starport          '(starport)                         #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'banshee                           'Terran 'train    'combat-unit        150 100 3  0  960 'starport          '(starport starport-techlab)        #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'raven                             'Terran 'train    'counter-tech       100 150 2  0  760 'starport          '(starport starport-techlab)        #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'fusion-core                       'Terran 'build    'tech-upgrade       150 150 0  0 1040 'worker            '(starport)                         #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'battlecruiser                     'Terran 'train    'combat-unit        400 300 6  0 1440 'starport          '(starport starport-techlab fusion-core) #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'engineering-bay                   'Terran 'build    'counter-tech       125   0 0  0  560 'worker            '(command-center)                   #f) ; physics: multi-instance upgrade bay
   (sc2-tech-node 'bunker                            'Terran 'build    'counter-tech       100   0 0  0  640 'worker            '(barracks)                         #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'missile-turret                    'Terran 'build    'counter-tech       100   0 0  0  400 'worker            '(engineering-bay)                  #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'sensor-tower                      'Terran 'build    'counter-tech       100  50 0  0  400 'worker            '(engineering-bay)                  #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'armory                            'Terran 'build    'tech-upgrade       150 100 0  0 1040 'worker            '(factory)                          #f) ; physics: multi-instance upgrade bay
   (sc2-tech-node 'stimpack                          'Terran 'research 'tech-upgrade       100 100 0  0 2240 'barracks-techlab  '(barracks-techlab)                 #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'combat-shield                     'Terran 'research 'tech-upgrade       100 100 0  0 1760 'barracks-techlab  '(barracks-techlab)                 #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'concussive-shells                 'Terran 'research 'tech-upgrade        50  50 0  0  960 'barracks-techlab  '(barracks-techlab)                 #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'terran-infantry-weapons-1         'Terran 'research 'tech-upgrade       100 100 0  0 2560 'engineering-bay   '(engineering-bay)                  #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'terran-infantry-weapons-2         'Terran 'research 'tech-upgrade       175 175 0  0 3040 'engineering-bay   '(engineering-bay armory)           #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'terran-infantry-weapons-3         'Terran 'research 'tech-upgrade       250 250 0  0 3520 'engineering-bay   '(engineering-bay armory)           #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'terran-infantry-armor-1           'Terran 'research 'tech-upgrade       100 100 0  0 2560 'engineering-bay   '(engineering-bay)                  #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'terran-infantry-armor-2           'Terran 'research 'tech-upgrade       175 175 0  0 3040 'engineering-bay   '(engineering-bay armory)           #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'terran-infantry-armor-3           'Terran 'research 'tech-upgrade       250 250 0  0 3520 'engineering-bay   '(engineering-bay armory)           #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'terran-vehicle-weapons-1          'Terran 'research 'tech-upgrade       100 100 0  0 2560 'armory            '(armory)                           #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'terran-vehicle-weapons-2          'Terran 'research 'tech-upgrade       175 175 0  0 3040 'armory            '(armory)                           #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'terran-vehicle-weapons-3          'Terran 'research 'tech-upgrade       250 250 0  0 3520 'armory            '(armory)                           #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'terran-ship-weapons-1             'Terran 'research 'tech-upgrade       100 100 0  0 2560 'armory            '(armory)                           #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'terran-ship-weapons-2             'Terran 'research 'tech-upgrade       175 175 0  0 3040 'armory            '(armory)                           #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'terran-ship-weapons-3             'Terran 'research 'tech-upgrade       250 250 0  0 3520 'armory            '(armory)                           #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'terran-vehicle-and-ship-plating-1 'Terran 'research 'tech-upgrade       100 100 0  0 2560 'armory            '(armory)                           #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'terran-vehicle-and-ship-plating-2 'Terran 'research 'tech-upgrade       175 175 0  0 3040 'armory            '(armory)                           #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'terran-vehicle-and-ship-plating-3 'Terran 'research 'tech-upgrade       250 250 0  0 3520 'armory            '(armory)                           #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'infernal-pre-igniter              'Terran 'research 'tech-upgrade       100 100 0  0 1760 'factory-techlab   '(factory-techlab)                  #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'drilling-claws                    'Terran 'research 'tech-upgrade        75  75 0  0 1760 'factory-techlab   '(factory-techlab)                  #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'smart-servos                      'Terran 'research 'tech-upgrade       100 100 0  0 1760 'factory-techlab   '(factory-techlab armory)           #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'hi-sec-auto-tracking              'Terran 'research 'tech-upgrade       100 100 0  0 1280 'engineering-bay   '(engineering-bay)                  #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'banshee-cloak                     'Terran 'research 'tech-upgrade       100 100 0  0 1760 'starport-techlab  '(starport-techlab)                 #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'interference-matrix               'Terran 'research 'tech-upgrade        50  50 0  0 1280 'starport-techlab  '(starport-techlab)                 #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'advanced-ballistics               'Terran 'research 'tech-upgrade       150 150 0  0 1280 'fusion-core       '(fusion-core)                      #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'weapon-refit                      'Terran 'research 'tech-upgrade       150 150 0  0  960 'fusion-core       '(fusion-core)                      #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'personal-cloaking                 'Terran 'research 'tech-upgrade       150 150 0  0 1920 'ghost-academy     '(ghost-academy)                    #t) ; physics: LotV tech cost/frames

   ;; PROTOSS
   (sc2-tech-node 'nexus                     'Protoss 'expand   'expansion          400   0 0 15 1600 'worker            '()                                 #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'probe                     'Protoss 'train    'worker              50   0 1  0  270 'townhall          '()                                 #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'pylon                     'Protoss 'build    'supply             100   0 0  8  400 'worker            '()                                 #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'assimilator               'Protoss 'build    'production-scaling  75   0 0  0  480 'worker            '()                                 #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'gateway                   'Protoss 'build    'production-scaling 150   0 0  0 1040 'worker            '(pylon)                            #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'cybernetics-core          'Protoss 'build    'production-scaling 150   0 0  0  800 'worker            '(pylon gateway)                    #f) ; physics: multi-instance air upgrade bay
   (sc2-tech-node 'shield-battery            'Protoss 'build    'counter-tech       100   0 0  0  400 'worker            '(pylon cybernetics-core)           #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'zealot                    'Protoss 'train    'combat-unit        100   0 2  0  600 'gateway           '(gateway)                          #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'stalker                   'Protoss 'train    'combat-unit        125  50 2  0  670 'gateway           '(gateway cybernetics-core)         #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'sentry                    'Protoss 'train    'combat-unit         50 100 2  0  580 'gateway           '(gateway cybernetics-core)         #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'adept                     'Protoss 'train    'combat-unit        100  25 2  0  670 'gateway           '(gateway cybernetics-core)         #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'robotics-facility         'Protoss 'build    'counter-tech       150 100 0  0 1040 'worker            '(pylon cybernetics-core)           #f) ; physics: multi-instance production
   (sc2-tech-node 'observer                  'Protoss 'train    'counter-tech        25  75 1  0  480 'robotics-facility '(robotics-facility)                #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'warp-prism                'Protoss 'train    'combat-unit        250   0 2  0  800 'robotics-facility '(robotics-facility)                #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'immortal                  'Protoss 'train    'combat-unit        250 100 4  0  880 'robotics-facility '(robotics-facility)                #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'robotics-bay              'Protoss 'build    'tech-upgrade       150 150 0  0 1040 'worker            '(pylon robotics-facility)          #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'colossus                  'Protoss 'train    'combat-unit        300 200 6  0 1200 'robotics-facility '(robotics-facility robotics-bay)   #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'disruptor                 'Protoss 'train    'combat-unit        150 150 3  0  800 'robotics-facility '(robotics-facility robotics-bay)   #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'stargate                  'Protoss 'build    'production-scaling 150 150 0  0  960 'worker            '(pylon cybernetics-core)           #f) ; physics: multi-instance production
   (sc2-tech-node 'phoenix                   'Protoss 'train    'counter-tech       150 100 2  0  560 'stargate          '(stargate)                         #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'oracle                    'Protoss 'train    'combat-unit        150 150 3  0  830 'stargate          '(stargate)                         #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'void-ray                  'Protoss 'train    'combat-unit        250 150 4  0  960 'stargate          '(stargate)                         #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'fleet-beacon              'Protoss 'build    'tech-upgrade       300 200 0  0  960 'worker            '(pylon stargate)                   #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'carrier                   'Protoss 'train    'combat-unit        350 250 6  0 1440 'stargate          '(stargate fleet-beacon)            #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'tempest                   'Protoss 'train    'combat-unit        250 175 4  0  960 'stargate          '(stargate fleet-beacon)            #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'mothership                'Protoss 'train    'combat-unit        400 400 8  0 1994 'townhall          '(nexus fleet-beacon)               #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'twilight-council          'Protoss 'build    'tech-upgrade       150 100 0  0  800 'worker            '(pylon cybernetics-core)           #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'templar-archive           'Protoss 'build    'tech-upgrade       150 200 0  0  800 'worker            '(pylon twilight-council)           #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'dark-shrine               'Protoss 'build    'tech-upgrade       150 150 0  0 1600 'worker            '(pylon twilight-council)           #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'high-templar              'Protoss 'train    'combat-unit         50 150 2  0  880 'gateway           '(gateway templar-archive)          #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'dark-templar              'Protoss 'train    'combat-unit        125 125 2  0  880 'gateway           '(gateway dark-shrine)              #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'archon                    'Protoss 'morph    'combat-unit          0   0 0  0  270 'high-templar      '(templar-archive)                  #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'forge                     'Protoss 'build    'tech-upgrade       150   0 0  0  720 'worker            '(pylon)                            #f) ; physics: multi-instance upgrade bay (requires Pylon only)
   (sc2-tech-node 'photon-cannon             'Protoss 'build    'counter-tech       150   0 0  0  640 'worker            '(pylon forge)                      #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'warp-gate-research        'Protoss 'research 'tech-upgrade        50  50 0  0 2240 'cybernetics-core  '(cybernetics-core)                 #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'charge                    'Protoss 'research 'tech-upgrade       100 100 0  0 2240 'twilight-council  '(twilight-council)                 #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'blink                     'Protoss 'research 'tech-upgrade       150 150 0  0 2240 'twilight-council  '(twilight-council)                 #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'resonating-glaives        'Protoss 'research 'tech-upgrade       100 100 0  0 2240 'twilight-council  '(twilight-council)                 #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'protoss-ground-weapons-1  'Protoss 'research 'tech-upgrade       100 100 0  0 2880 'forge             '(forge)                            #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'protoss-ground-weapons-2  'Protoss 'research 'tech-upgrade       150 150 0  0 3440 'forge             '(forge twilight-council)           #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'protoss-ground-weapons-3  'Protoss 'research 'tech-upgrade       200 200 0  0 4000 'forge             '(forge twilight-council)           #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'protoss-ground-armor-1    'Protoss 'research 'tech-upgrade       100 100 0  0 2880 'forge             '(forge)                            #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'protoss-ground-armor-2    'Protoss 'research 'tech-upgrade       150 150 0  0 3440 'forge             '(forge twilight-council)           #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'protoss-ground-armor-3    'Protoss 'research 'tech-upgrade       200 200 0  0 4000 'forge             '(forge twilight-council)           #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'protoss-shields-1         'Protoss 'research 'tech-upgrade       150 150 0  0 2880 'forge             '(forge)                            #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'protoss-shields-2         'Protoss 'research 'tech-upgrade       225 225 0  0 3440 'forge             '(forge twilight-council)           #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'protoss-shields-3         'Protoss 'research 'tech-upgrade       300 300 0  0 4000 'forge             '(forge twilight-council)           #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'protoss-air-weapons-1     'Protoss 'research 'tech-upgrade       100 100 0  0 2880 'cybernetics-core  '(cybernetics-core)                 #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'protoss-air-weapons-2     'Protoss 'research 'tech-upgrade       175 175 0  0 3440 'cybernetics-core  '(cybernetics-core fleet-beacon)    #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'protoss-air-weapons-3     'Protoss 'research 'tech-upgrade       250 250 0  0 4000 'cybernetics-core  '(cybernetics-core fleet-beacon)    #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'protoss-air-armor-1       'Protoss 'research 'tech-upgrade       150 150 0  0 2880 'cybernetics-core  '(cybernetics-core)                 #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'protoss-air-armor-2       'Protoss 'research 'tech-upgrade       225 225 0  0 3440 'cybernetics-core  '(cybernetics-core fleet-beacon)    #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'protoss-air-armor-3       'Protoss 'research 'tech-upgrade       300 300 0  0 4000 'cybernetics-core  '(cybernetics-core fleet-beacon)    #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'extended-thermal-lance    'Protoss 'research 'tech-upgrade       150 150 0  0 2240 'robotics-bay      '(robotics-bay)                     #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'gravitic-booster          'Protoss 'research 'tech-upgrade       100 100 0  0 1280 'robotics-bay      '(robotics-bay)                     #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'psi-storm                 'Protoss 'research 'tech-upgrade       200 200 0  0 1760 'templar-archive   '(templar-archive)                  #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'shadow-strike             'Protoss 'research 'tech-upgrade       100 100 0  0 2240 'dark-shrine       '(dark-shrine)                      #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'flux-vanes                'Protoss 'research 'tech-upgrade       100 100 0  0 1280 'fleet-beacon      '(fleet-beacon)                     #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'anion-pulse-crystals      'Protoss 'research 'tech-upgrade       150 150 0  0 1440 'fleet-beacon      '(fleet-beacon)                     #t))) ; physics: LotV tech cost/frames

(define SC2-TECH-GRAPH
  (for/hasheq ([n (in-list SC2-TECH-NODES-LIST)])
    (values (sc2-tech-node-id n) n)))

;; Strict canonical O(1) lookup (zero silent alias tables so typos fail fast).
(define (lookup-sc2-tech-node sym)
  (and (symbol? sym)
       (hash-ref SC2-TECH-GRAPH sym #f)))

;; Returns 2 for 'zergling (1 larva spawns 2 lings), 1 for all other units.
(define (sc2-unit-spawn-count sym)
  (if (eq? sym 'zergling) 2 1))

;; Cumulative mineral+gas cost of 1 standing combat unit including consumed morph parent(s),
;; excluding workers, Queens, Overlords, and Overseers to match pro_baselines.json army-value.
(define (sc2-combat-unit-resource-value sym)
  (case sym
    [(drone scv probe mule overlord overseer overseer-siege-mode queen larva egg) 0]
    [(zergling) 25]          ; physics: 50M per pair -> 25M per individual zergling
    [(baneling) 75]          ; physics: 25M zergling + 25M/25G morph = 75
    [(ravager) 200]          ; physics: 75M/25G roach + 25M/75G morph = 200
    [(lurker lurker-mp lurker-mp-burrowed) 300] ; physics: 100M/50G hydra + 50M/100G morph = 300
    [(archon) 400]           ; physics: 2x HT (400) or 2x DT (500) -> standard 400
    [(brood-lord) 550]       ; physics: 150M/100G corruptor + 150M/150G morph = 550
    [(overlord-transport) 150] ; physics: 100M overlord + 25M/25G morph = 150
    [(siege-tank-sieged) 275]  ; physics: 150M + 125G
    [(viking-assault viking) 225] ; physics: 150M + 75G
    [(liberator-ag) 275]       ; physics: 150M + 125G
    [(widow-mine-burrowed) 100] ; physics: 75M + 25G
    [(thor-ap) 500]            ; physics: 300M + 200G
    [(warp-prism-phasing) 250] ; physics: 250M + 0G
    [(observer-siege-mode) 100] ; physics: 25M + 75G
    [else
     (define node (lookup-sc2-tech-node sym))
     (if (and node (memq (sc2-tech-node-kind node) '(train morph)))
         (+ (sc2-tech-node-min-cost node) (sc2-tech-node-gas-cost node))
         0)]))

(define (sc2-upgrade-researcher-slot upg-sym)
  (define node (lookup-sc2-tech-node upg-sym))
  (and node
       (eq? (sc2-tech-node-kind node) 'research)
       (sc2-tech-node-producer-slot node)))

(define (sc2-addon-parent-facility addon-sym)
  (case addon-sym
    [(barracks-techlab barracks-reactor) 'barracks]
    [(factory-techlab factory-reactor)   'factory]
    [(starport-techlab starport-reactor) 'starport]
    [else #f]))

;; -----------------------------------------------------------------------------
;; Opponent Race Tech-Progression Trees for Bayesian Scouting
;; -----------------------------------------------------------------------------

(define ZERG-BUILD-ORDER-TREE
  (list
   (build-order-tree-node
    'zerg-root-hatchery 'Zerg #f
    '(zerg-spawning-pool zerg-hatch-first-pool)
    '(hatchery) '(hatchery)
    '(drone overlord zergling) '()
    'early-rush 0 0 300 0 0 0.08)
   (build-order-tree-node
    'zerg-spawning-pool 'Zerg 'zerg-root-hatchery
    '(zerg-hatch-first-pool zerg-baneling-nest zerg-roach-warren)
    '(hatchery spawning-pool) '(spawning-pool)
    '(zergling queen) '(zergling-movementspeed)
    'early-rush 400 0 200 0 720 0.16)
   (build-order-tree-node
    'zerg-hatch-first-pool 'Zerg 'zerg-spawning-pool
    '(zerg-baneling-nest zerg-roach-warren zerg-lair-tech)
    '(hatchery spawning-pool extractor) '(hatchery extractor)
    '(zergling queen) '(zergling-movementspeed burrow)
    'ling-bane-hydra 750 1 325 0 960 0.18)
   (build-order-tree-node
    'zerg-baneling-nest 'Zerg 'zerg-spawning-pool
    '(zerg-lair-tech)
    '(hatchery spawning-pool extractor baneling-nest) '(baneling-nest)
    '(baneling zergling queen) '(zergling-movementspeed centrifical-hooks)
    'ling-bane-hydra 1350 1 100 50 672 0.14)
   (build-order-tree-node
    'zerg-roach-warren 'Zerg 'zerg-spawning-pool
    '(zerg-lair-tech)
    '(hatchery spawning-pool extractor roach-warren) '(roach-warren)
    '(roach ravager zergling queen) '(glial-reconstitution burrow)
    'roach-ravager 1400 1 150 0 605 0.20)
   (build-order-tree-node
    'zerg-lair-tech 'Zerg 'zerg-roach-warren
    '(zerg-hydralisk-den zerg-spire-muta zerg-infestation-pit)
    '(hatchery spawning-pool extractor roach-warren lair) '(lair)
    '(overseer roach ravager zergling queen) '(glial-reconstitution pneumatized-carapace)
    'roach-ravager 2400 2 150 100 896 0.16)
   (build-order-tree-node
    'zerg-hydralisk-den 'Zerg 'zerg-lair-tech
    '(zerg-lurker-den zerg-hive-tech)
    '(hatchery spawning-pool extractor lair hydralisk-den) '(hydralisk-den)
    '(hydralisk roach ravager zergling) '(grooved-spines muscular-augments)
    'ling-bane-hydra 3200 2 100 100 650 0.16)
   (build-order-tree-node
    'zerg-spire-muta 'Zerg 'zerg-lair-tech
    '(zerg-hive-tech zerg-greater-spire-broodlord)
    '(hatchery spawning-pool extractor lair spire) '(spire)
    '(mutalisk corruptor zergling baneling) '(zerg-flyer-weapons-1 zerg-flyer-armor-1)
    'muta-flock 3300 2 200 200 960 0.12)
   (build-order-tree-node
    'zerg-lurker-den 'Zerg 'zerg-hydralisk-den
    '(zerg-hive-tech)
    '(hatchery spawning-pool extractor lair hydralisk-den lurker-den) '(lurker-den)
    '(lurker hydralisk roach ravager) '(adaptive-talons seismic-spines)
    'ling-bane-hydra 4200 3 100 150 896 0.10)
   (build-order-tree-node
    'zerg-infestation-pit 'Zerg 'zerg-lair-tech
    '(zerg-hive-tech)
    '(hatchery spawning-pool extractor lair infestation-pit) '(infestation-pit)
    '(infestor swarm-host roach hydralisk) '(neural-parasite)
    'ling-bane-hydra 4100 3 100 100 806 0.07)
   (build-order-tree-node
    'zerg-hive-tech 'Zerg 'zerg-infestation-pit
    '(zerg-ultralisk-cavern zerg-greater-spire-broodlord)
    '(hatchery spawning-pool extractor lair infestation-pit hive) '(hive)
    '(viper hydralisk lurker infestor) '(adrenal-glands zerg-melee-weapons-3)
    'ling-bane-hydra 5400 4 200 150 960 0.06)
   (build-order-tree-node
    'zerg-ultralisk-cavern 'Zerg 'zerg-hive-tech
    '()
    '(hatchery spawning-pool extractor lair infestation-pit hive ultralisk-cavern) '(ultralisk-cavern)
    '(ultralisk zergling baneling corruptor viper) '(chitinous-plating anabolic-synthesis)
    'ling-bane-hydra 6200 4 150 200 896 0.05)
   (build-order-tree-node
    'zerg-greater-spire-broodlord 'Zerg 'zerg-hive-tech
    '()
    '(hatchery spawning-pool extractor lair infestation-pit hive spire greater-spire) '(greater-spire)
    '(brood-lord corruptor mutalisk viper) '(zerg-flyer-weapons-3)
    'muta-flock 6400 4 100 150 960 0.05)))

(define TERRAN-BUILD-ORDER-TREE
  (list
   (build-order-tree-node
    'terran-root-cc 'Terran #f
    '(terran-barracks-open)
    '(command-center supply-depot) '(command-center supply-depot)
    '(scv marine) '()
    'early-rush 0 0 500 0 0 0.08)
   (build-order-tree-node
    'terran-barracks-open 'Terran 'terran-root-cc
    '(terran-reaper-expand terran-bio-techlab-stim terran-factory-tech)
    '(command-center supply-depot barracks refinery) '(barracks refinery)
    '(marine reaper) '()
    'bio-ball 480 1 225 0 720 0.18)
   (build-order-tree-node
    'terran-reaper-expand 'Terran 'terran-barracks-open
    '(terran-bio-techlab-stim terran-factory-tech)
    '(command-center orbital-command supply-depot barracks barracks-reactor refinery) '(orbital-command barracks-reactor)
    '(marine reaper) '()
    'bio-ball 1050 1 200 50 672 0.18)
   (build-order-tree-node
    'terran-bio-techlab-stim 'Terran 'terran-barracks-open
    '(terran-factory-tech terran-starport-medivac-bio)
    '(command-center orbital-command supply-depot barracks barracks-techlab refinery engineering-bay) '(barracks-techlab engineering-bay)
    '(marauder marine) '(stimpack combat-shield concussive-shells)
    'bio-ball 1500 1 175 25 650 0.22)
   (build-order-tree-node
    'terran-factory-tech 'Terran 'terran-barracks-open
    '(terran-factory-siege-tank terran-starport-medivac-bio terran-starport-cloak-banshee)
    '(command-center orbital-command supply-depot barracks factory refinery) '(factory)
    '(hellion widow-mine marine) '(drilling-claws infernal-pre-igniter)
    'mech-siege 1800 1 150 100 720 0.16)
   (build-order-tree-node
    'terran-factory-siege-tank 'Terran 'terran-factory-tech
    '(terran-armory-heavy-mech terran-starport-medivac-bio terran-starport-viking-liberator)
    '(command-center orbital-command supply-depot barracks factory factory-techlab refinery) '(factory-techlab)
    '(siege-tank cyclone hellion marine marauder) '(siege-mode)
    'mech-siege 2350 2 50 25 403 0.18)
   (build-order-tree-node
    'terran-starport-medivac-bio 'Terran 'terran-factory-tech
    '(terran-starport-viking-liberator terran-ghost-academy-late)
    '(command-center orbital-command supply-depot barracks barracks-techlab factory starport refinery) '(starport)
    '(medivac marauder marine siege-tank widow-mine) '(stimpack combat-shield)
    'bio-ball 2650 2 150 100 672 0.18)
   (build-order-tree-node
    'terran-starport-cloak-banshee 'Terran 'terran-factory-tech
    '(terran-fusion-battlecruiser terran-starport-viking-liberator)
    '(command-center orbital-command supply-depot barracks factory starport starport-techlab refinery) '(starport starport-techlab)
    '(banshee raven viking hellion) '(cloaking-field)
    'sky-toss 2750 2 200 125 784 0.10)
   (build-order-tree-node
    'terran-starport-viking-liberator 'Terran 'terran-starport-medivac-bio
    '(terran-fusion-battlecruiser terran-armory-heavy-mech)
    '(command-center orbital-command supply-depot barracks factory starport refinery) '(starport)
    '(viking liberator medivac siege-tank marauder) '(advanced-ballistics)
    'sky-toss 3400 2 150 100 672 0.10)
   (build-order-tree-node
    'terran-armory-heavy-mech 'Terran 'terran-factory-siege-tank
    '(terran-fusion-battlecruiser)
    '(command-center orbital-command supply-depot barracks factory factory-techlab armory refinery) '(armory)
    '(thor siege-tank hellbat cyclone) '(terran-vehicle-weapons-1 terran-vehicle-and-ship-plating-1)
    'mech-siege 3600 3 150 100 806 0.10)
   (build-order-tree-node
    'terran-ghost-academy-late 'Terran 'terran-starport-medivac-bio
    '()
    '(command-center orbital-command supply-depot barracks barracks-techlab factory starport ghost-academy refinery) '(ghost-academy)
    '(ghost marauder marine medivac liberator) '(personal-cloaking)
    'bio-ball 4400 3 150 50 650 0.06)
   (build-order-tree-node
    'terran-fusion-battlecruiser 'Terran 'terran-starport-cloak-banshee
    '()
    '(command-center orbital-command supply-depot barracks factory starport starport-techlab fusion-core refinery) '(fusion-core)
    '(battlecruiser viking liberator siege-tank) '(weapon-refit)
    'sky-toss 4600 3 150 150 896 0.06)))

(define PROTOSS-BUILD-ORDER-TREE
  (list
   (build-order-tree-node
    'protoss-root-nexus 'Protoss #f
    '(protoss-gateway-open)
    '(nexus pylon) '(nexus pylon)
    '(probe zealot) '()
    'early-rush 0 0 500 0 0 0.08)
   (build-order-tree-node
    'protoss-gateway-open 'Protoss 'protoss-root-nexus
    '(protoss-cybernetics-core)
    '(nexus pylon gateway assimilator) '(gateway assimilator)
    '(zealot) '()
    'early-rush 480 1 225 0 720 0.15)
   (build-order-tree-node
    'protoss-cybernetics-core 'Protoss 'protoss-gateway-open
    '(protoss-twilight-council protoss-robotics-facility protoss-stargate-air)
    '(nexus pylon gateway cybernetics-core assimilator) '(cybernetics-core)
    '(stalker adept sentry zealot) '(warp-gate-research)
    'stalker-colossus 1050 1 150 0 672 0.22)
   (build-order-tree-node
    'protoss-twilight-council 'Protoss 'protoss-cybernetics-core
    '(protoss-templar-archive-archon protoss-dark-shrine-dt protoss-robotics-facility)
    '(nexus pylon gateway cybernetics-core twilight-council assimilator) '(twilight-council)
    '(stalker adept zealot sentry) '(blink charge resonating-glaives)
    'stalker-colossus 2000 2 150 100 672 0.16)
   (build-order-tree-node
    'protoss-robotics-facility 'Protoss 'protoss-cybernetics-core
    '(protoss-robotics-bay-colossus protoss-twilight-council)
    '(nexus pylon gateway cybernetics-core robotics-facility assimilator) '(robotics-facility)
    '(immortal observer warp-prism stalker zealot) '(gravitic-boosters)
    'stalker-colossus 2000 2 150 100 720 0.18)
   (build-order-tree-node
    'protoss-stargate-air 'Protoss 'protoss-cybernetics-core
    '(protoss-fleet-beacon-carrier protoss-robotics-facility)
    '(nexus pylon gateway cybernetics-core stargate assimilator) '(stargate)
    '(void-ray oracle phoenix stalker adept) '(protoss-air-weapons-1)
    'sky-toss 2000 2 150 150 750 0.14)
   (build-order-tree-node
    'protoss-templar-archive-archon 'Protoss 'protoss-twilight-council
    '(protoss-robotics-bay-colossus)
    '(nexus pylon gateway cybernetics-core twilight-council templar-archive assimilator) '(templar-archive)
    '(archon high-templar zealot stalker immortal) '(psi-storm-tech charge)
    'stalker-colossus 3200 3 150 200 672 0.12)
   (build-order-tree-node
    'protoss-dark-shrine-dt 'Protoss 'protoss-twilight-council
    '(protoss-templar-archive-archon)
    '(nexus pylon gateway cybernetics-core twilight-council dark-shrine assimilator) '(dark-shrine)
    '(dark-templar archon stalker zealot) '(shadow-stride)
    'stalker-colossus 3100 2 150 150 896 0.07)
   (build-order-tree-node
    'protoss-robotics-bay-colossus 'Protoss 'protoss-robotics-facility
    '(protoss-templar-archive-archon)
    '(nexus pylon gateway cybernetics-core robotics-facility robotics-bay assimilator) '(robotics-bay)
    '(colossus disruptor immortal stalker sentry) '(extended-thermal-lance)
    'stalker-colossus 3300 3 150 150 784 0.14)
   (build-order-tree-node
    'protoss-fleet-beacon-carrier 'Protoss 'protoss-stargate-air
    '()
    '(nexus pylon gateway cybernetics-core stargate fleet-beacon assimilator) '(fleet-beacon)
    '(carrier tempest void-ray oracle mothership) '(anion-pulse-crystals)
    'sky-toss 4300 3 300 200 840 0.08)))

(define (index-bo-tree-by-id tree)
  (for/hasheq ([n (in-list tree)])
    (values (build-order-tree-node-id n) n)))

(define ZERG-BO-NODE-BY-ID (index-bo-tree-by-id ZERG-BUILD-ORDER-TREE))
(define TERRAN-BO-NODE-BY-ID (index-bo-tree-by-id TERRAN-BUILD-ORDER-TREE))
(define PROTOSS-BO-NODE-BY-ID (index-bo-tree-by-id PROTOSS-BUILD-ORDER-TREE))

(define (lookup-race-build-order-tree race-sym)
  (case (normalize-known-race race-sym)
    [(Zerg)    ZERG-BUILD-ORDER-TREE]
    [(Terran)  TERRAN-BUILD-ORDER-TREE]
    [(Protoss) PROTOSS-BUILD-ORDER-TREE]))

(define (lookup-race-bo-node-by-id race-sym)
  (case (normalize-known-race race-sym)
    [(Zerg)    ZERG-BO-NODE-BY-ID]
    [(Terran)  TERRAN-BO-NODE-BY-ID]
    [(Protoss) PROTOSS-BO-NODE-BY-ID]))
