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
         racket/math
         racket/string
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
         lookup-race-bo-node-by-id
         (struct-out sc2-transition-edge)
         SC2-TRANSITION-EDGES-LIST
         SC2-TRANSITION-GRAPH
         lookup-sc2-transition-edge
         tracker-unit-str->canonical-sym
         sc2-entity-incremental-cost
         sc2-entity-cumulative-cost
         sc2-foundation-consumes-worker?
         sc2-entity-ancestor-workers
         sc2-is-morph-cocoon?
         sc2-is-true-free-summon?
         sc2-same-identity-family?
         (struct-out sc2-obs-entity)
         (struct-out sc2-matched-transition)
         match-sc2-state-transitions)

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
      (let* ([id (raw-sc2-tech-node-id n)]
             ;; The multiplayer Den can have a different duration in the
             ;; same client version. Prefer its own data when available.
             [live (if (eq? id 'lurker-den)
                       (sc2-unit-build-frames 'lurker-den-mp (sc2-unit-build-frames id 0))
                       (sc2-unit-build-frames id 0))])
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

;; physics: 577 same-tag RavagerCocoon -> Ravager transitions across 88
;; arena replays took 271 game loops each. Live unit data still takes priority.
(define RAVAGER-MORPH-FRAMES 271)

(define SC2-TECH-NODES-LIST
  (list
   (sc2-tech-node 'gravitic-drive 'Protoss 'research 'tech-upgrade 100 100 0 0 1280 'robotics-bay '(robotics-bay) #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'hyperflight-rotors 'Terran 'research 'tech-upgrade 150 150 0 0 2240 'starport-techlab '(starport-techlab) #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'cyclone-lock-on-damage 'Terran 'research 'tech-upgrade 100 100 0 0 1760 'factory-techlab '(factory-techlab) #t) ; physics: LotV tech cost/frames
   ;; ZERG
   (sc2-tech-node 'hatchery               'Zerg 'expand   'expansion          275   0 0 6 1600 'worker            '()                                 #f) ; physics: LotV tech cost/frames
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
   (sc2-tech-node 'ravager                'Zerg 'morph    'combat-unit         25  75 1 0  RAVAGER-MORPH-FRAMES 'roach             '(roach-warren)                     #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'baneling               'Zerg 'morph    'combat-unit         25  25 0 0  320 'zergling          '(baneling-nest)                    #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'lair                   'Zerg 'morph    'tech-upgrade       150 100 0 0 1280 'townhall          '(spawning-pool)                    #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'overseer               'Zerg 'morph    'counter-tech        50  50 0 0  270 'overlord          '(lair)                             #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'overlord-transport     'Zerg 'morph    'combat-unit         25  25 0 0  270 'overlord          '(lair)                             #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'hydralisk-den          'Zerg 'build    'counter-tech       100 100 0 0  640 'worker            '(lair)                             #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'hydralisk              'Zerg 'train    'combat-unit        100  50 2 0  540 'larva             '(hydralisk-den)                    #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'lurker-den             'Zerg 'build    'counter-tech       100 150 0 0 1280 'worker            '(hydralisk-den lair)               #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'lurker                 'Zerg 'morph    'combat-unit         50 100 1 0  403 'hydralisk         '(lurker-den)                       #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'infestation-pit        'Zerg 'build    'tech-upgrade       100 100 0 0  800 'worker            '(lair)                             #t) ; physics: LotV tech cost/frames
   (sc2-tech-node 'infestor               'Zerg 'train    'combat-unit        100 150 2 0  670 'larva             '(infestation-pit)                  #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'swarm-host             'Zerg 'train    'combat-unit        100  75 3 0  640 'larva             '(infestation-pit)                  #f) ; physics: LotV tech cost/frames
   (sc2-tech-node 'nydus-network          'Zerg 'build    'tech-upgrade       150 150 0 0  800 'worker            '(lair)                             #f) ; physics: multi-instance Nydus Network
   (sc2-tech-node 'nydus-worm             'Zerg 'build    'combat-unit         75  75 0 0  320 'nydus-network     '(nydus-network)                    #f) ; physics: Nydus Worm 75M/75G, 320 loops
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
   (sc2-tech-node 'shield-battery            'Protoss 'build    'counter-tech       100   0 0  0  640 'worker            '(pylon cybernetics-core)           #f) ; physics: 640 loops from foundation to completion in both 4.10 and 5.0 replays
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

;; =============================================================================
;; Canonical SC2 Entity Transition & Valuation Graph (`SC2-TRANSITION-GRAPH`)
;;
;; Single data-driven table for every SC2 unit train, foundation build/expand,
;; Terran addon, unit cocoon, morphed unit, 2->1 Templar->Archon merge,
;; in-place structure upgrade, zero-cost reversible mode toggle, Zerg building
;; cancel, and temporary free summon.
;; =============================================================================

(struct sc2-transition-edge
  (id              ;; Symbol
   race            ;; 'Zerg | 'Terran | 'Protoss | 'Neutral
   kind            ;; 'train | 'build | 'expand | 'addon | 'morph-unit | 'morph-bldg | 'cocoon | 'merge | 'mode-toggle | 'summon
   consumed-inputs ;; (Listof (Pairof (U Symbol (Listof Symbol)) Exact-Positive-Integer))
   delta-min       ;; Exact-Nonnegative-Integer
   delta-gas       ;; Exact-Nonnegative-Integer
   build-frames    ;; Exact-Nonnegative-Integer (at 22.4 fps Faster)
   identity-group  ;; (Option Symbol)
   free-summon?)   ;; Boolean
  #:transparent)

(struct sc2-obs-entity
  (tag
   sym
   x
   y
   build-progress
   min-cost
   gas-cost)
  #:transparent)

(struct sc2-matched-transition
  (kind
   out-entity
   consumed-entities
   carried-min
   carried-gas
   worker-delta
   cancel-fee-min)
  #:transparent)

(define SC2-VESPENE-WEIGHT-FACTOR 1.5) ; physics: 1.0*M + 1.5*G LotV resource tactical weighting
(define SC2-ZERG-CANCEL-FEE-FRAC  0.25) ; physics: SC2 cancels refund 75% and forfeit 25% of cost
(define SC2-CANCEL-MAX-PROGRESS   0.99) ; physics: structures >= 99% complete cannot cancel into worker
(define SC2-DEFAULT-MORPH-RADIUS  5.0) ; physics: max tile offset across morph/merge/snapshot
(define SC2-DEFAULT-CANCEL-RADIUS 3.5) ; physics: max tile offset of Drone emerging from cancelled bldg

(define SC2-TRANSITION-EDGES-LIST
  (list
   ;; --------------------------------------------------------------------------
   ;; ZERG: Trains (per-individual entity valuation; 1 Zergling = 25M/0G)
   ;; --------------------------------------------------------------------------
   (sc2-transition-edge 'drone     'Zerg 'train '()  50   0 270 'drone-group     #f) ; physics: LotV Drone 50M/0G
   (sc2-transition-edge 'overlord  'Zerg 'train '() 100   0 400 #f               #f) ; physics: LotV Overlord 100M/0G
   (sc2-transition-edge 'queen     'Zerg 'train '() 175   0 800 'queen-group     #f) ; physics: LotV 5.0.14 Queen 175M/0G
   (sc2-transition-edge 'zergling  'Zerg 'train '()  25   0 380 'zergling-group  #f) ; physics: 50M pair -> 25M per individual Zergling
   (sc2-transition-edge 'roach     'Zerg 'train '()  75  25 430 'roach-group     #f) ; physics: LotV Roach 75M/25G
   (sc2-transition-edge 'hydralisk 'Zerg 'train '() 100  50 540 'hydralisk-group #f) ; physics: LotV Hydralisk 100M/50G
   (sc2-transition-edge 'infestor  'Zerg 'train '() 100 150 670 'infestor-group  #f) ; physics: LotV Infestor 100M/150G
   (sc2-transition-edge 'swarm-host 'Zerg 'train '() 100 75 640 'swarm-host-group #f) ; physics: LotV Swarm Host 100M/75G
   (sc2-transition-edge 'mutalisk  'Zerg 'train '() 100 100 540 #f               #f) ; physics: LotV Mutalisk 100M/100G
   (sc2-transition-edge 'corruptor 'Zerg 'train '() 150 100 640 #f               #f) ; physics: LotV Corruptor 150M/100G
   (sc2-transition-edge 'viper     'Zerg 'train '() 100 200 640 #f               #f) ; physics: LotV Viper 100M/200G
   (sc2-transition-edge 'ultralisk 'Zerg 'train '() 275 200 880 'ultralisk-group #f) ; physics: LotV Ultralisk 275M/200G

   ;; --------------------------------------------------------------------------
   ;; ZERG: Worker-Consuming Foundations ('((drone . 1))) & Nydus Worm
   ;; --------------------------------------------------------------------------
   (sc2-transition-edge 'hatchery          'Zerg 'expand '((drone . 1)) 275   0 1600 'hatchery-group #f) ; physics: LotV Hatchery 275M + 1 Drone
   (sc2-transition-edge 'extractor         'Zerg 'build  '((drone . 1))  25   0  480 #f              #f) ; physics: LotV Extractor 25M + 1 Drone
   (sc2-transition-edge 'extractor-rich    'Zerg 'build  '((drone . 1))  25   0  480 #f              #f) ; physics: Rich Extractor 25M + 1 Drone
   (sc2-transition-edge 'spawning-pool     'Zerg 'build  '((drone . 1)) 200   0 1040 #f              #f) ; physics: LotV Spawning Pool 200M + 1 Drone
   (sc2-transition-edge 'roach-warren      'Zerg 'build  '((drone . 1)) 150   0  880 #f              #f) ; physics: LotV Roach Warren 150M + 1 Drone
   (sc2-transition-edge 'baneling-nest     'Zerg 'build  '((drone . 1)) 100  50  960 #f              #f) ; physics: LotV Baneling Nest 100M/50G + 1 Drone
   (sc2-transition-edge 'evolution-chamber 'Zerg 'build  '((drone . 1))  75   0  560 #f              #f) ; physics: LotV Evolution Chamber 75M + 1 Drone
   (sc2-transition-edge 'hydralisk-den     'Zerg 'build  '((drone . 1)) 100 100  640 #f              #f) ; physics: LotV Hydralisk Den 100M/100G + 1 Drone
   (sc2-transition-edge 'lurker-den        'Zerg 'build  '((drone . 1)) 100 150 1280 #f              #f) ; physics: LotV Lurker Den 100M/150G + 1 Drone
   (sc2-transition-edge 'infestation-pit   'Zerg 'build  '((drone . 1)) 100 100  800 #f              #f) ; physics: LotV Infestation Pit 100M/100G + 1 Drone
   (sc2-transition-edge 'spire             'Zerg 'build  '((drone . 1)) 200 200 1600 'spire-group    #f) ; physics: LotV Spire 200M/200G + 1 Drone
   (sc2-transition-edge 'nydus-network     'Zerg 'build  '((drone . 1)) 150 150  800 #f              #f) ; physics: LotV Nydus Network 150M/150G + 1 Drone
   (sc2-transition-edge 'ultralisk-cavern  'Zerg 'build  '((drone . 1)) 150 200 1040 #f              #f) ; physics: LotV Ultralisk Cavern 150M/200G + 1 Drone
   (sc2-transition-edge 'spine-crawler     'Zerg 'build  '((drone . 1)) 100   0  800 'spine-group    #f) ; physics: LotV Spine Crawler 100M + 1 Drone
   (sc2-transition-edge 'spore-crawler     'Zerg 'build  '((drone . 1))  75   0  480 'spore-group    #f) ; physics: LotV Spore Crawler 75M + 1 Drone
   (sc2-transition-edge 'nydus-worm        'Zerg 'build  '()             75  75  320 #f              #f) ; physics: Nydus Worm 75M/75G (no Drone consumed, not free)

   ;; --------------------------------------------------------------------------
   ;; ZERG: In-Place Structure Upgrades (0 new Drones consumed)
   ;; --------------------------------------------------------------------------
   (sc2-transition-edge 'lair          'Zerg 'morph-bldg '((hatchery . 1)) 150 100 1280 'hatchery-group #f) ; physics: Hatchery -> Lair +150M/+100G (cum 425/100)
   (sc2-transition-edge 'hive          'Zerg 'morph-bldg '((lair . 1))     200 150 1600 'hatchery-group #f) ; physics: Lair -> Hive +200M/+150G (cum 625/250)
   (sc2-transition-edge 'greater-spire 'Zerg 'morph-bldg '((spire . 1))    100 150 1600 'spire-group    #f) ; physics: Spire -> Greater Spire +100M/+150G (cum 300/350)

   ;; --------------------------------------------------------------------------
   ;; ZERG: Unit Morph Cocoons & Hatched Morphed Units (conserve parent + delta)
   ;; --------------------------------------------------------------------------
   (sc2-transition-edge 'baneling-cocoon           'Zerg 'cocoon     '((zergling . 1))                  25  25 320 #f                        #f) ; physics: Zergling(25/0) + 25/25 = 50M/25G
   (sc2-transition-edge 'baneling                  'Zerg 'morph-unit '((baneling-cocoon . 1))            0   0   0 'baneling-group           #f) ; physics: hatches from BanelingCocoon (cum 50M/25G)
   (sc2-transition-edge 'ravager-cocoon            'Zerg 'cocoon     '((roach . 1))                     25  75 RAVAGER-MORPH-FRAMES #f                        #f) ; physics: Roach(75/25) + 25/75 = 100M/100G
   (sc2-transition-edge 'ravager                   'Zerg 'morph-unit '((ravager-cocoon . 1))             0   0   0 'ravager-group            #f) ; physics: hatches from RavagerCocoon (cum 100M/100G)
   (sc2-transition-edge 'lurker-mp-egg             'Zerg 'cocoon     '((hydralisk . 1))                 50 100 403 #f                        #f) ; physics: Hydralisk(100/50) + 50/100 = 150M/150G
   (sc2-transition-edge 'lurker                    'Zerg 'morph-unit '((lurker-mp-egg . 1))              0   0   0 'lurker-group             #f) ; physics: hatches from LurkerMPEgg (cum 150M/150G)
   (sc2-transition-edge 'brood-lord-cocoon         'Zerg 'cocoon     '((corruptor . 1))                150 150 540 #f                        #f) ; physics: Corruptor(150/100) + 150/150 = 300M/250G
   (sc2-transition-edge 'brood-lord                'Zerg 'morph-unit '((brood-lord-cocoon . 1))          0   0   0 #f                        #f) ; physics: hatches from BroodLordCocoon (cum 300M/250G)
   (sc2-transition-edge 'overlord-cocoon           'Zerg 'cocoon     '((overlord . 1))                  50  50 270 #f                        #f) ; physics: Overlord(100/0) + 50/50 = 150M/50G
   (sc2-transition-edge 'overseer                  'Zerg 'morph-unit '((overlord-cocoon . 1))            0   0   0 'overseer-group           #f) ; physics: hatches from OverlordCocoon (cum 150M/50G)
   (sc2-transition-edge 'transport-overlord-cocoon 'Zerg 'cocoon     '((overlord . 1))                  25  25 270 #f                        #f) ; physics: Overlord(100/0) + 25/25 = 125M/25G
   (sc2-transition-edge 'overlord-transport        'Zerg 'morph-unit '((transport-overlord-cocoon . 1))  0   0   0 'overlord-transport-group #f) ; physics: hatches from TransportOverlordCocoon (cum 125M/25G)

   ;; --------------------------------------------------------------------------
   ;; ZERG: Reversible Mode Toggles (Burrow, Uproot, Oversight)
   ;; --------------------------------------------------------------------------
   (sc2-transition-edge 'drone-burrowed          'Zerg 'mode-toggle '((drone . 1))         0 0 22 'drone-group      #f) ; physics: 0-cost reversible burrow
   (sc2-transition-edge 'zergling-burrowed       'Zerg 'mode-toggle '((zergling . 1))      0 0 22 'zergling-group   #f) ; physics: 0-cost reversible burrow
   (sc2-transition-edge 'baneling-burrowed       'Zerg 'mode-toggle '((baneling . 1))      0 0 22 'baneling-group   #f) ; physics: 0-cost reversible burrow
   (sc2-transition-edge 'roach-burrowed          'Zerg 'mode-toggle '((roach . 1))         0 0 22 'roach-group      #f) ; physics: 0-cost reversible burrow
   (sc2-transition-edge 'ravager-burrowed        'Zerg 'mode-toggle '((ravager . 1))       0 0 22 'ravager-group    #f) ; physics: 0-cost reversible burrow
   (sc2-transition-edge 'hydralisk-burrowed      'Zerg 'mode-toggle '((hydralisk . 1))     0 0 22 'hydralisk-group  #f) ; physics: 0-cost reversible burrow
   (sc2-transition-edge 'lurker-burrowed         'Zerg 'mode-toggle '((lurker . 1))        0 0 45 'lurker-group     #f) ; physics: 0-cost reversible burrow
   (sc2-transition-edge 'infestor-burrowed       'Zerg 'mode-toggle '((infestor . 1))      0 0 22 'infestor-group   #f) ; physics: 0-cost reversible burrow
   (sc2-transition-edge 'swarm-host-burrowed     'Zerg 'mode-toggle '((swarm-host . 1))    0 0 22 'swarm-host-group #f) ; physics: 0-cost reversible burrow
   (sc2-transition-edge 'queen-burrowed          'Zerg 'mode-toggle '((queen . 1))         0 0 22 'queen-group      #f) ; physics: 0-cost reversible burrow
   (sc2-transition-edge 'ultralisk-burrowed      'Zerg 'mode-toggle '((ultralisk . 1))     0 0 22 'ultralisk-group  #f) ; physics: 0-cost reversible burrow
   (sc2-transition-edge 'overseer-siege-mode     'Zerg 'mode-toggle '((overseer . 1))      0 0 38 'overseer-group   #f) ; physics: 0-cost Oversight mode toggle
   (sc2-transition-edge 'spine-crawler-uprooted  'Zerg 'mode-toggle '((spine-crawler . 1)) 0 0 45 'spine-group      #f) ; physics: 0-cost Spine uproot/root
   (sc2-transition-edge 'spore-crawler-uprooted  'Zerg 'mode-toggle '((spore-crawler . 1)) 0 0 45 'spore-group      #f) ; physics: 0-cost Spore uproot/root

   ;; --------------------------------------------------------------------------
   ;; TERRAN: Trains, Structures, Addons, In-Place Upgrades & Mode Toggles
   ;; --------------------------------------------------------------------------
   (sc2-transition-edge 'scv            'Terran 'train '()  50   0  270 #f                 #f) ; physics: LotV SCV 50M/0G
   (sc2-transition-edge 'marine         'Terran 'train '()  50   0  400 #f                 #f) ; physics: LotV Marine 50M/0G
   (sc2-transition-edge 'marauder       'Terran 'train '() 100  25  480 #f                 #f) ; physics: LotV Marauder 100M/25G
   (sc2-transition-edge 'reaper         'Terran 'train '()  50  50  720 #f                 #f) ; physics: LotV Reaper 50M/50G
   (sc2-transition-edge 'ghost          'Terran 'train '() 150 125  640 #f                 #f) ; physics: LotV Ghost 150M/125G
   (sc2-transition-edge 'hellion        'Terran 'train '() 100   0  480 'hellion-group     #f) ; physics: LotV Hellion 100M/0G
   (sc2-transition-edge 'widow-mine     'Terran 'train '()  75  25  450 'widow-mine-group  #f) ; physics: LotV Widow Mine 75M/25G
   (sc2-transition-edge 'cyclone        'Terran 'train '() 150 100  720 #f                 #f) ; physics: LotV Cyclone 150M/100G
   (sc2-transition-edge 'siege-tank     'Terran 'train '() 150 125  720 'siege-tank-group  #f) ; physics: LotV Siege Tank 150M/125G
   (sc2-transition-edge 'thor           'Terran 'train '() 300 200  960 'thor-group        #f) ; physics: LotV Thor 300M/200G
   (sc2-transition-edge 'medivac        'Terran 'train '() 100 100  670 #f                 #f) ; physics: LotV Medivac 100M/100G
   (sc2-transition-edge 'viking-fighter 'Terran 'train '() 150  75  670 'viking-group      #f) ; physics: LotV Viking 150M/75G
   (sc2-transition-edge 'liberator      'Terran 'train '() 150 125  960 'liberator-group   #f) ; physics: LotV Liberator 150M/125G
   (sc2-transition-edge 'banshee        'Terran 'train '() 150 100  960 #f                 #f) ; physics: LotV Banshee 150M/100G
   (sc2-transition-edge 'raven          'Terran 'train '() 100 150  760 #f                 #f) ; physics: LotV Raven 100M/150G
   (sc2-transition-edge 'battlecruiser  'Terran 'train '() 400 300 1440 #f                 #f) ; physics: LotV Battlecruiser 400M/300G

   (sc2-transition-edge 'command-center   'Terran 'expand '() 400   0 1600 'cc-group           #f) ; physics: LotV Command Center 400M/0G
   (sc2-transition-edge 'supply-depot     'Terran 'build  '() 100   0  480 'supply-depot-group #f) ; physics: LotV Supply Depot 100M/0G
   (sc2-transition-edge 'refinery         'Terran 'build  '()  75   0  480 #f                  #f) ; physics: LotV Refinery 75M/0G
   (sc2-transition-edge 'refinery-rich    'Terran 'build  '()  75   0  480 #f                  #f) ; physics: Rich Refinery 75M/0G
   (sc2-transition-edge 'barracks         'Terran 'build  '() 150   0 1040 'barracks-group     #f) ; physics: LotV Barracks 150M/0G
   (sc2-transition-edge 'engineering-bay  'Terran 'build  '() 125   0  560 #f                  #f) ; physics: LotV Engineering Bay 125M/0G
   (sc2-transition-edge 'bunker           'Terran 'build  '() 100   0  640 #f                  #f) ; physics: LotV Bunker 100M/0G
   (sc2-transition-edge 'missile-turret   'Terran 'build  '() 100   0  400 #f                  #f) ; physics: LotV Missile Turret 100M/0G
   (sc2-transition-edge 'sensor-tower     'Terran 'build  '() 100  50  400 #f                  #f) ; physics: LotV Sensor Tower 100M/50G
   (sc2-transition-edge 'ghost-academy    'Terran 'build  '() 150  50  640 #f                  #f) ; physics: LotV Ghost Academy 150M/50G
   (sc2-transition-edge 'factory          'Terran 'build  '() 150 100  960 'factory-group      #f) ; physics: LotV Factory 150M/100G
   (sc2-transition-edge 'armory           'Terran 'build  '() 150 100 1040 #f                  #f) ; physics: LotV Armory 150M/100G
   (sc2-transition-edge 'starport         'Terran 'build  '() 150 100  800 'starport-group     #f) ; physics: LotV Starport 150M/100G
   (sc2-transition-edge 'fusion-core      'Terran 'build  '() 150 150 1040 #f                  #f) ; physics: LotV Fusion Core 150M/150G

   (sc2-transition-edge 'barracks-techlab 'Terran 'addon '() 50 25 400 #f #f) ; physics: LotV TechLab 50M/25G
   (sc2-transition-edge 'barracks-reactor 'Terran 'addon '() 50 50 800 #f #f) ; physics: LotV Reactor 50M/50G
   (sc2-transition-edge 'factory-techlab  'Terran 'addon '() 50 25 400 #f #f) ; physics: LotV TechLab 50M/25G
   (sc2-transition-edge 'factory-reactor  'Terran 'addon '() 50 50 800 #f #f) ; physics: LotV Reactor 50M/50G
   (sc2-transition-edge 'starport-techlab 'Terran 'addon '() 50 25 400 #f #f) ; physics: LotV TechLab 50M/25G
   (sc2-transition-edge 'starport-reactor 'Terran 'addon '() 50 50 800 #f #f) ; physics: LotV Reactor 50M/50G
   (sc2-transition-edge 'tech-lab         'Terran 'addon '() 50 25 400 #f #f) ; physics: detached TechLab 50M/25G
   (sc2-transition-edge 'reactor          'Terran 'addon '() 50 50 800 #f #f) ; physics: detached Reactor 50M/50G

   (sc2-transition-edge 'orbital-command    'Terran 'morph-bldg '((command-center . 1)) 150   0 560 'cc-group #f) ; physics: CC -> Orbital +150M/0G (cum 550/0)
   (sc2-transition-edge 'planetary-fortress 'Terran 'morph-bldg '((command-center . 1)) 150 150 800 'cc-group #f) ; physics: CC -> PF +150M/150G (cum 550/150)

   (sc2-transition-edge 'siege-tank-sieged      'Terran 'mode-toggle '((siege-tank . 1))      0 0 64 'siege-tank-group   #f) ; physics: 0-cost Siege/Unsiege
   (sc2-transition-edge 'viking-assault         'Terran 'mode-toggle '((viking-fighter . 1))  0 0 64 'viking-group       #f) ; physics: 0-cost Fighter/Assault
   (sc2-transition-edge 'hellbat                'Terran 'mode-toggle '((hellion . 1))         0 0 64 'hellion-group      #f) ; physics: 0-cost Hellion/Hellbat (cum 100/0)
   (sc2-transition-edge 'liberator-ag           'Terran 'mode-toggle '((liberator . 1))       0 0 64 'liberator-group    #f) ; physics: 0-cost Defender/Fighter
   (sc2-transition-edge 'thor-ap                'Terran 'mode-toggle '((thor . 1))            0 0 64 'thor-group         #f) ; physics: 0-cost High-Impact/Explosive
   (sc2-transition-edge 'widow-mine-burrowed    'Terran 'mode-toggle '((widow-mine . 1))      0 0 45 'widow-mine-group   #f) ; physics: 0-cost Widow Mine burrow
   (sc2-transition-edge 'supply-depot-lowered   'Terran 'mode-toggle '((supply-depot . 1))    0 0 22 'supply-depot-group #f) ; physics: 0-cost Depot lower/raise
   (sc2-transition-edge 'command-center-flying  'Terran 'mode-toggle '((command-center . 1))  0 0 34 'cc-group           #f) ; physics: 0-cost CC lift/land
   (sc2-transition-edge 'orbital-command-flying 'Terran 'mode-toggle '((orbital-command . 1)) 0 0 34 'cc-group           #f) ; physics: 0-cost Orbital lift/land
   (sc2-transition-edge 'barracks-flying        'Terran 'mode-toggle '((barracks . 1))        0 0 34 'barracks-group     #f) ; physics: 0-cost Barracks lift/land
   (sc2-transition-edge 'factory-flying         'Terran 'mode-toggle '((factory . 1))         0 0 34 'factory-group      #f) ; physics: 0-cost Factory lift/land
   (sc2-transition-edge 'starport-flying        'Terran 'mode-toggle '((starport . 1))        0 0 34 'starport-group     #f) ; physics: 0-cost Starport lift/land

   ;; --------------------------------------------------------------------------
   ;; PROTOSS: Trains, 2->1 Archon Merge, Structures & Mode Toggles
   ;; --------------------------------------------------------------------------
   (sc2-transition-edge 'probe           'Protoss 'train '()  50   0  270 #f                #f) ; physics: LotV Probe 50M/0G
   (sc2-transition-edge 'zealot          'Protoss 'train '() 100   0  600 #f                #f) ; physics: LotV Zealot 100M/0G
   (sc2-transition-edge 'stalker         'Protoss 'train '() 125  50  670 #f                #f) ; physics: LotV Stalker 125M/50G
   (sc2-transition-edge 'sentry          'Protoss 'train '()  50 100  580 #f                #f) ; physics: LotV Sentry 50M/100G
   (sc2-transition-edge 'adept           'Protoss 'train '() 100  25  670 #f                #f) ; physics: LotV Adept 100M/25G
   (sc2-transition-edge 'high-templar    'Protoss 'train '()  50 150  880 #f                #f) ; physics: LotV High Templar 50M/150G
   (sc2-transition-edge 'dark-templar    'Protoss 'train '() 125 125  880 #f                #f) ; physics: LotV Dark Templar 125M/125G
   (sc2-transition-edge 'observer        'Protoss 'train '()  25  75  480 'observer-group   #f) ; physics: LotV Observer 25M/75G
   (sc2-transition-edge 'warp-prism      'Protoss 'train '() 250   0  800 'warp-prism-group #f) ; physics: LotV Warp Prism 250M/0G
   (sc2-transition-edge 'immortal        'Protoss 'train '() 250 100  880 #f                #f) ; physics: LotV Immortal 250M/100G
   (sc2-transition-edge 'colossus        'Protoss 'train '() 300 200 1200 #f                #f) ; physics: LotV Colossus 300M/200G
   (sc2-transition-edge 'disruptor       'Protoss 'train '() 150 150  800 #f                #f) ; physics: LotV Disruptor 150M/150G
   (sc2-transition-edge 'phoenix         'Protoss 'train '() 150 100  560 #f                #f) ; physics: LotV Phoenix 150M/100G
   (sc2-transition-edge 'oracle          'Protoss 'train '() 150 150  830 #f                #f) ; physics: LotV Oracle 150M/150G
   (sc2-transition-edge 'void-ray        'Protoss 'train '() 250 150  960 #f                #f) ; physics: LotV Void Ray 250M/150G
   (sc2-transition-edge 'carrier         'Protoss 'train '() 350 250 1440 #f                #f) ; physics: LotV Carrier 350M/250G
   (sc2-transition-edge 'tempest         'Protoss 'train '() 250 175  960 #f                #f) ; physics: LotV Tempest 250M/175G
   (sc2-transition-edge 'mothership      'Protoss 'train '() 400 400 1994 #f                #f) ; physics: LotV Mothership 400M/400G
   (sc2-transition-edge 'mothership-core 'Protoss 'train '() 100 100  672 #f                #f) ; physics: legacy Mothership Core 100M/100G

   (sc2-transition-edge 'archon 'Protoss 'merge '(((high-templar dark-templar) . 2)) 0 0 270 #f #f) ; physics: 2x Templar -> 1 Archon (default 100M/300G)

   (sc2-transition-edge 'nexus             'Protoss 'expand '() 400   0 1600 #f             #f) ; physics: LotV Nexus 400M/0G
   (sc2-transition-edge 'pylon             'Protoss 'build  '() 100   0  400 'pylon-group   #f) ; physics: LotV Pylon 100M/0G
   (sc2-transition-edge 'assimilator       'Protoss 'build  '()  75   0  480 #f             #f) ; physics: LotV Assimilator 75M/0G
   (sc2-transition-edge 'assimilator-rich  'Protoss 'build  '()  75   0  480 #f             #f) ; physics: Rich Assimilator 75M/0G
   (sc2-transition-edge 'gateway           'Protoss 'build  '() 150   0 1040 'gateway-group #f) ; physics: LotV Gateway 150M/0G
   (sc2-transition-edge 'cybernetics-core  'Protoss 'build  '() 150   0  800 #f             #f) ; physics: LotV Cybernetics Core 150M/0G
   (sc2-transition-edge 'forge             'Protoss 'build  '() 150   0  720 #f             #f) ; physics: LotV Forge 150M/0G
   (sc2-transition-edge 'photon-cannon     'Protoss 'build  '() 150   0  640 #f             #f) ; physics: LotV Photon Cannon 150M/0G
   (sc2-transition-edge 'shield-battery    'Protoss 'build  '() 100   0  640 #f             #f) ; physics: 640 loops from foundation to completion in both 4.10 and 5.0 replays
   (sc2-transition-edge 'twilight-council  'Protoss 'build  '() 150 100  800 #f             #f) ; physics: LotV Twilight Council 150M/100G
   (sc2-transition-edge 'templar-archive   'Protoss 'build  '() 150 200  800 #f             #f) ; physics: LotV Templar Archive 150M/200G
   (sc2-transition-edge 'dark-shrine       'Protoss 'build  '() 150 150 1600 #f             #f) ; physics: LotV Dark Shrine 150M/150G
   (sc2-transition-edge 'robotics-facility 'Protoss 'build  '() 150 100 1040 #f             #f) ; physics: LotV Robotics Facility 150M/100G
   (sc2-transition-edge 'robotics-bay      'Protoss 'build  '() 150 150 1040 #f             #f) ; physics: LotV Robotics Bay 150M/150G
   (sc2-transition-edge 'stargate          'Protoss 'build  '() 150 150  960 #f             #f) ; physics: LotV Stargate 150M/150G
   (sc2-transition-edge 'fleet-beacon      'Protoss 'build  '() 300 200  960 #f             #f) ; physics: LotV Fleet Beacon 300M/200G

   (sc2-transition-edge 'warp-gate           'Protoss 'mode-toggle '((gateway . 1))    0 0 160 'gateway-group    #f) ; physics: 0-cost Gateway/WarpGate transform
   (sc2-transition-edge 'warp-prism-phasing  'Protoss 'mode-toggle '((warp-prism . 1)) 0 0  38 'warp-prism-group #f) ; physics: 0-cost Phasing/Transport mode
   (sc2-transition-edge 'observer-siege-mode 'Protoss 'mode-toggle '((observer . 1))   0 0  38 'observer-group   #f) ; physics: 0-cost Surveillance mode
   (sc2-transition-edge 'pylon-overcharged   'Protoss 'mode-toggle '((pylon . 1))      0 0   0 'pylon-group      #f) ; physics: 0-cost Pylon Overcharge state

   ;; --------------------------------------------------------------------------
   ;; GENUINE FREE SUMMONS & TEMPORARY ENTITIES (free-summon? = #t, cost 0/0)
   ;; --------------------------------------------------------------------------
   (sc2-transition-edge 'larva                     'Zerg    'summon '() 0 0 0 #f #t) ; physics: free Hatchery Larva
   (sc2-transition-edge 'egg                       'Zerg    'summon '() 0 0 0 #f #t) ; physics: generic Larva Egg
   (sc2-transition-edge 'cocoon                    'Zerg    'summon '() 0 0 0 #f #t) ; physics: generic untyped Cocoon only
   (sc2-transition-edge 'locust                    'Zerg    'summon '() 0 0 0 #f #t) ; physics: temporary Swarm Host summon
   (sc2-transition-edge 'locust-mp                 'Zerg    'summon '() 0 0 0 #f #t) ; physics: temporary Swarm Host summon
   (sc2-transition-edge 'locust-flying             'Zerg    'summon '() 0 0 0 #f #t) ; physics: temporary flying Locust
   (sc2-transition-edge 'locust-mp-flying          'Zerg    'summon '() 0 0 0 #f #t) ; physics: temporary flying Locust
   (sc2-transition-edge 'locust-precursor          'Zerg    'summon '() 0 0 0 #f #t) ; physics: temporary Locust precursor
   (sc2-transition-edge 'broodling                 'Zerg    'summon '() 0 0 0 #f #t) ; physics: temporary Broodling summon
   (sc2-transition-edge 'broodling-escort          'Zerg    'summon '() 0 0 0 #f #t) ; physics: Brood Lord escort Broodling
   (sc2-transition-edge 'changeling                'Zerg    'summon '() 0 0 0 #f #t) ; physics: Overseer Changeling summon
   (sc2-transition-edge 'changeling-zealot         'Zerg    'summon '() 0 0 0 #f #t) ; physics: disguised Changeling
   (sc2-transition-edge 'changeling-marine         'Zerg    'summon '() 0 0 0 #f #t) ; physics: disguised Changeling
   (sc2-transition-edge 'changeling-marine-shield  'Zerg    'summon '() 0 0 0 #f #t) ; physics: disguised Changeling
   (sc2-transition-edge 'changeling-zergling       'Zerg    'summon '() 0 0 0 #f #t) ; physics: disguised Changeling
   (sc2-transition-edge 'changeling-zergling-wings 'Zerg    'summon '() 0 0 0 #f #t) ; physics: disguised Changeling
   (sc2-transition-edge 'parasitic-bomb-dummy      'Zerg    'summon '() 0 0 0 #f #t) ; physics: Parasitic Bomb effect dummy
   (sc2-transition-edge 'creep-tumor               'Zerg    'summon '() 0 0 0 #f #t) ; physics: energy-spawned Creep Tumor
   (sc2-transition-edge 'creep-tumor-burrowed      'Zerg    'summon '() 0 0 0 #f #t) ; physics: burrowed Creep Tumor
   (sc2-transition-edge 'creep-tumor-queen         'Zerg    'summon '() 0 0 0 #f #t) ; physics: Queen-placed Creep Tumor
   (sc2-transition-edge 'infested-terran           'Zerg    'summon '() 0 0 0 #f #t) ; physics: legacy energy summon
   (sc2-transition-edge 'infestor-terran           'Zerg    'summon '() 0 0 0 #f #t) ; physics: legacy energy summon
   (sc2-transition-edge 'infestor-terrans-egg      'Zerg    'summon '() 0 0 0 #f #t) ; physics: legacy energy summon egg
   (sc2-transition-edge 'mule                      'Terran  'summon '() 0 0 0 #f #t) ; physics: Orbital energy MULE
   (sc2-transition-edge 'auto-turret               'Terran  'summon '() 0 0 0 #f #t) ; physics: Raven energy Auto-Turret
   (sc2-transition-edge 'point-defense-drone       'Terran  'summon '() 0 0 0 #f #t) ; physics: Raven energy PDD
   (sc2-transition-edge 'raven-repair-drone        'Terran  'summon '() 0 0 0 #f #t) ; physics: Raven Repair Drone
   (sc2-transition-edge 'kd8-charge                'Terran  'summon '() 0 0 0 #f #t) ; physics: Reaper KD8 Charge projectile
   (sc2-transition-edge 'interceptor               'Protoss 'summon '() 0 0 0 #f #t) ; physics: Carrier Interceptor sub-unit
   (sc2-transition-edge 'oracle-stasis-trap        'Protoss 'summon '() 0 0 0 #f #t) ; physics: Oracle energy Stasis Ward
   (sc2-transition-edge 'force-field               'Protoss 'summon '() 0 0 0 #f #t) ; physics: Sentry energy Force Field
   (sc2-transition-edge 'adept-phase-shift         'Protoss 'summon '() 0 0 0 #f #t) ; physics: Adept Psionic Transfer shade
   (sc2-transition-edge 'disruptor-phased          'Protoss 'summon '() 0 0 0 #f #t) ; physics: Disruptor Purification Nova ball
   (sc2-transition-edge 'hallucination             'Protoss 'summon '() 0 0 0 #f #t))) ; physics: Sentry Hallucination summon

(define SC2-TRANSITION-ALIAS-TABLE
  (hasheq
   'lurker-den-mp              'lurker-den
   'lurker-egg                 'lurker-mp-egg
   'lurker-mp                  'lurker
   'lurker-mp-burrowed         'lurker-burrowed
   'lurker-burrowed-mp         'lurker-burrowed
   'swarm-host-mp              'swarm-host
   'swarmhost                  'swarm-host
   'swarm-host-mp-burrowed     'swarm-host-burrowed
   'swarm-host-burrowed-mp     'swarm-host-burrowed
   'broodlord                  'brood-lord
   'dropperlord                'overlord-transport
   'nydus-canal                'nydus-worm
   'viking                     'viking-fighter
   'hellion-tank               'hellbat
   'warpgate                   'warp-gate
   'observer-surveillance-mode 'observer-siege-mode
   'overseer-oversight-mode    'overseer-siege-mode
   'stasis-ward                'oracle-stasis-trap
   'autoturret                 'auto-turret
   'locustmp                   'locust-mp
   'locust-mp-precursor        'locust-precursor
   'locustmpprecursor          'locust-precursor
   'barracks-tech-lab          'barracks-techlab
   'factory-tech-lab           'factory-techlab
   'starport-tech-lab          'starport-techlab
   'techlab                    'tech-lab
   'voidray                    'void-ray
   'robotics-support-bay       'robotics-bay
   'templar-archives           'templar-archive
   'battle-cruiser             'battlecruiser))

(define SC2-TRANSITION-PRIMARY-GRAPH
  (for/hasheq ([e (in-list SC2-TRANSITION-EDGES-LIST)])
    (values (sc2-transition-edge-id e) e)))

(define (with-transition-aliases primary)
  (for/fold ([ht primary])
            ([(alias-sym canon-sym) (in-hash SC2-TRANSITION-ALIAS-TABLE)])
    (define base-edge (hash-ref primary canon-sym #f))
    (if base-edge
        (hash-set ht alias-sym (struct-copy sc2-transition-edge base-edge [id alias-sym]))
        ht)))

(define SC2-TRANSITION-GRAPH (with-transition-aliases SC2-TRANSITION-PRIMARY-GRAPH))

;; Splits CamelCase / acronym / snake_case tracker strings into kebab-case symbols:
;; e.g. "SpawningPool" -> 'spawning-pool, "LurkerMPEgg" -> 'lurker-mp-egg,
;;      "SCV" -> 'scv, "MULE" -> 'mule, "KD8Charge" -> 'kd8-charge, "ThorAP" -> 'thor-ap.
(define (camel-or-snake-str->kebab-sym raw-str)
  (define s (string-trim raw-str))
  (define len (string-length s))
  (cond
    [(zero? len) 'unknown]
    [else
     (define chars
       (for/fold ([acc '()]) ([i (in-range len)])
         (define ch (string-ref s i))
         (cond
           [(or (char=? ch #\_) (char=? ch #\-) (char-whitespace? ch))
            (if (or (null? acc) (char=? (car acc) #\-))
                acc
                (cons #\- acc))]
           [else
            (define prev (and (> i 0) (string-ref s (sub1 i))))
            (define prev-sep?
              (and prev (or (char=? prev #\_) (char=? prev #\-) (char-whitespace? prev))))
            (define need-hyphen?
              (and prev
                   (not prev-sep?)
                   (pair? acc)
                   (not (char=? (car acc) #\-))
                   (char-upper-case? ch)
                   (or (char-lower-case? prev)
                       (char-numeric? prev)
                       (and (< (add1 i) len)
                            (char-lower-case? (string-ref s (add1 i)))))))
            (define lo (char-downcase ch))
            (if need-hyphen?
                (cons lo (cons #\- acc))
                (cons lo acc))])))
     (define trimmed
       (if (and (pair? chars) (char=? (car chars) #\-))
           (cdr chars)
           chars))
     (if (null? trimmed)
         'unknown
         (string->symbol (list->string (reverse trimmed))))]))

(define (resolve-canonical-transition-sym sym)
  (hash-ref SC2-TRANSITION-ALIAS-TABLE sym sym))

(define TRACKER-STR-FAST-TABLE
  (for/fold ([ht (hash "" 'unknown "SCV" 'scv "MULE" 'mule)])
            ([str (in-list '("Drone" "DroneBurrowed" "Overlord" "OverlordCocoon"
                             "TransportOverlordCocoon" "OverlordTransport" "Overseer"
                             "OverseerSiegeMode" "Queen" "QueenBurrowed"
                             "Zergling" "ZerglingBurrowed" "BanelingCocoon" "Baneling" "BanelingBurrowed"
                             "Roach" "RoachBurrowed" "RavagerCocoon" "Ravager" "RavagerBurrowed"
                             "Hydralisk" "HydraliskBurrowed" "LurkerMPEgg" "LurkerEgg"
                             "LurkerMP" "Lurker" "LurkerMPBurrowed" "LurkerBurrowed"
                             "Infestor" "InfestorBurrowed" "SwarmHostMP" "SwarmHost" "SwarmHostBurrowedMP"
                             "Mutalisk" "Corruptor" "BroodLordCocoon" "BroodLord"
                             "Viper" "Ultralisk" "UltraliskBurrowed"
                             "Hatchery" "Lair" "Hive" "Extractor" "ExtractorRich"
                             "SpawningPool" "RoachWarren" "BanelingNest" "EvolutionChamber"
                             "HydraliskDen" "LurkerDenMP" "LurkerDen" "InfestationPit"
                             "Spire" "GreaterSpire" "NydusNetwork" "NydusCanal" "NydusWorm"
                             "UltraliskCavern" "SpineCrawler" "SpineCrawlerUprooted"
                             "SporeCrawler" "SporeCrawlerUprooted"
                             "CreepTumor" "CreepTumorBurrowed" "CreepTumorQueen"
                             "Larva" "Egg" "Cocoon" "LocustMP" "LocustMPFlying" "LocustMPPrecursor"
                             "Broodling" "BroodlingEscort" "ParasiticBombDummy"
                             "Changeling" "ChangelingZealot" "ChangelingMarine"
                             "ChangelingMarineShield" "ChangelingZergling" "ChangelingZerglingWings"
                             "Marine" "Marauder" "Reaper" "Ghost" "Hellion" "HellionTank" "Hellbat"
                             "WidowMine" "WidowMineBurrowed" "Cyclone" "SiegeTank" "SiegeTankSieged"
                             "Thor" "ThorAP" "Medivac" "VikingFighter" "VikingAssault"
                             "Liberator" "LiberatorAG" "Banshee" "Raven" "Battlecruiser"
                             "CommandCenter" "CommandCenterFlying" "OrbitalCommand" "OrbitalCommandFlying"
                             "PlanetaryFortress" "SupplyDepot" "SupplyDepotLowered"
                             "Refinery" "RefineryRich" "Barracks" "BarracksFlying"
                             "Factory" "FactoryFlying" "Starport" "StarportFlying"
                             "EngineeringBay" "Bunker" "MissileTurret" "SensorTower"
                             "GhostAcademy" "Armory" "FusionCore"
                             "BarracksTechLab" "BarracksReactor" "FactoryTechLab" "FactoryReactor"
                             "StarportTechLab" "StarportReactor" "TechLab" "Reactor"
                             "AutoTurret" "PointDefenseDrone" "RavenRepairDrone" "KD8Charge"
                             "Probe" "Zealot" "Stalker" "Sentry" "Adept" "AdeptPhaseShift"
                             "HighTemplar" "DarkTemplar" "Archon" "Observer" "ObserverSiegeMode"
                             "WarpPrism" "WarpPrismPhasing" "Immortal" "Colossus"
                             "Disruptor" "DisruptorPhased" "Phoenix" "Oracle" "OracleStasisTrap"
                             "VoidRay" "Carrier" "Interceptor" "Tempest" "Mothership" "MothershipCore"
                             "Nexus" "Pylon" "PylonOvercharged" "Assimilator" "AssimilatorRich"
                             "Gateway" "WarpGate" "CyberneticsCore" "Forge" "PhotonCannon"
                             "ShieldBattery" "TwilightCouncil" "TemplarArchive" "DarkShrine"
                             "RoboticsFacility" "RoboticsBay" "Stargate" "FleetBeacon"
                             "ForceField" "Hallucination"))])
    (hash-set ht str (resolve-canonical-transition-sym (camel-or-snake-str->kebab-sym str)))))

(define (symbol-has-uppercase-or-underscore? s)
  (define str (symbol->string s))
  (for/or ([ch (in-string str)])
    (or (char-upper-case? ch) (char=? ch #\_))))

(define (tracker-unit-str->canonical-sym raw)
  (cond
    [(symbol? raw)
     (cond
       [(hash-has-key? SC2-TRANSITION-PRIMARY-GRAPH raw) raw]
       [(hash-has-key? SC2-TRANSITION-ALIAS-TABLE raw)
        (hash-ref SC2-TRANSITION-ALIAS-TABLE raw)]
       [(symbol-has-uppercase-or-underscore? raw)
        (resolve-canonical-transition-sym
         (camel-or-snake-str->kebab-sym (symbol->string raw)))]
       [else raw])]
    [(string? raw)
     (or (hash-ref TRACKER-STR-FAST-TABLE raw #f)
         (resolve-canonical-transition-sym (camel-or-snake-str->kebab-sym raw)))]
    [(bytes? raw)
     (tracker-unit-str->canonical-sym (bytes->string/utf-8 raw #\?))]
    [(exact-integer? raw)
     (define id-sym (hash-ref SC2-UNIT-ID->SYM-TABLE raw #f))
     (if id-sym
         (resolve-canonical-transition-sym id-sym)
         'unknown)]
    [else 'unknown]))

(define (lookup-sc2-transition-edge sym-or-str)
  (define graph (transition-costs-graph (current-transition-costs)))
  (or (and (symbol? sym-or-str)
           (hash-ref graph sym-or-str #f))
      (let ([canon (tracker-unit-str->canonical-sym sym-or-str)])
        (hash-ref graph canon #f))))

(define (sc2-entity-incremental-cost sym)
  (define edge (lookup-sc2-transition-edge sym))
  (cond
    [edge
     (values (sc2-transition-edge-delta-min edge)
             (sc2-transition-edge-delta-gas edge))]
    [else
     (define canon (tracker-unit-str->canonical-sym sym))
     (define node (lookup-sc2-tech-node canon))
     (if node
         (values (sc2-tech-node-min-cost node)
                 (sc2-tech-node-gas-cost node))
         (values 0 0))])) ; physics: zero fallback cost for unknown non-graph symbols

(define (default-consumed-input-sym spec)
  (cond
    [(symbol? spec) spec]
    [(and (pair? spec) (symbol? (car spec))) (car spec)]
    [else #f]))

(define (edge-direct-worker-input? edge input-sym)
  (and (memq (sc2-transition-edge-kind edge) '(build expand))
       (memq (resolve-canonical-transition-sym input-sym) '(drone scv probe))
       #t))

(define (compute-cumulative-min-gas sym include-consumed-worker? depth)
  (cond
    [(> depth 8) (values 0 0)] ; physics: max transition DAG depth bound
    [else
     (define edge (lookup-sc2-transition-edge sym))
     (cond
       [(not edge)
        (define canon (tracker-unit-str->canonical-sym sym))
        (define node (lookup-sc2-tech-node canon))
        (if node
            (values (sc2-tech-node-min-cost node)
                    (sc2-tech-node-gas-cost node))
            (values 0 0))]
       [(sc2-transition-edge-free-summon? edge)
        (values 0 0)]
       [else
        (for/fold ([tot-m (sc2-transition-edge-delta-min edge)]
                   [tot-g (sc2-transition-edge-delta-gas edge)])
                  ([inp (in-list (sc2-transition-edge-consumed-inputs edge))])
          (define p-sym (default-consumed-input-sym (car inp)))
          (define cnt (cdr inp))
          (cond
            [(not p-sym) (values tot-m tot-g)]
            [(and (not include-consumed-worker?)
                  (edge-direct-worker-input? edge p-sym))
             (values tot-m tot-g)]
            [else
             (define-values (pm pg)
               (compute-cumulative-min-gas p-sym include-consumed-worker? (add1 depth)))
             (values (+ tot-m (* cnt pm))
                     (+ tot-g (* cnt pg)))]))])]))

(define (sc2-entity-cumulative-cost sym [include-consumed-worker? #f])
  (define-values (m g) (compute-cumulative-min-gas sym include-consumed-worker? 0))
  (define unweighted (+ m g))
  (define weighted (exact-round (+ m (* SC2-VESPENE-WEIGHT-FACTOR g))))
  (values m g unweighted weighted))

(define (sc2-foundation-consumes-worker? sym)
  (define edge (lookup-sc2-transition-edge sym))
  (and edge
       (memq (sc2-transition-edge-kind edge) '(build expand))
       (for/or ([inp (in-list (sc2-transition-edge-consumed-inputs edge))])
         (define p-sym (default-consumed-input-sym (car inp)))
         (and p-sym (eq? (resolve-canonical-transition-sym p-sym) 'drone)))
       #t))

(define (compute-ancestor-workers sym depth)
  (cond
    [(> depth 8) 0] ; physics: max transition DAG depth bound
    [else
     (define edge (lookup-sc2-transition-edge sym))
     (cond
       [(or (not edge) (sc2-transition-edge-free-summon? edge)) 0]
       [else
        (for/sum ([inp (in-list (sc2-transition-edge-consumed-inputs edge))])
          (define p-sym (default-consumed-input-sym (car inp)))
          (define cnt (cdr inp))
          (cond
            [(not p-sym) 0]
            [(edge-direct-worker-input? edge p-sym) cnt]
            [else (* cnt (compute-ancestor-workers p-sym (add1 depth)))]))])]))

(define (sc2-entity-ancestor-workers sym)
  (compute-ancestor-workers sym 0))

(define (sc2-is-morph-cocoon? sym)
  (define edge (lookup-sc2-transition-edge sym))
  (and edge
       (eq? (sc2-transition-edge-kind edge) 'cocoon)
       #t))

(define (sc2-is-true-free-summon? sym)
  (define edge (lookup-sc2-transition-edge sym))
  (and edge
       (sc2-transition-edge-free-summon? edge)
       #t))

(define (sc2-same-identity-family? sym1 sym2)
  (define c1 (tracker-unit-str->canonical-sym sym1))
  (define c2 (tracker-unit-str->canonical-sym sym2))
  (cond
    [(or (eq? c1 'unknown) (eq? c2 'unknown)) #f]
    [(eq? c1 c2) #t]
    [else
     (define e1 (lookup-sc2-transition-edge c1))
     (define e2 (lookup-sc2-transition-edge c2))
     (and e1 e2
          (sc2-transition-edge-identity-group e1)
          (eq? (sc2-transition-edge-identity-group e1)
               (sc2-transition-edge-identity-group e2))
          #t)]))

;; -----------------------------------------------------------------------------
;; Precomputed Mode-Toggle Components & Multi-Step Ancestor Paths
;; -----------------------------------------------------------------------------

;; Connected components of reversible 0-cost `'mode-toggle` edges among primary symbols.
(define SC2-MODE-TOGGLE-PEERS-TABLE
  (let ([adj (make-hasheq)])
    (for ([e (in-list SC2-TRANSITION-EDGES-LIST)]
          #:when (eq? (sc2-transition-edge-kind e) 'mode-toggle))
      (define u (sc2-transition-edge-id e))
      (for ([inp (in-list (sc2-transition-edge-consumed-inputs e))])
        (define v (default-consumed-input-sym (car inp)))
        (when v
          (define cv (resolve-canonical-transition-sym v))
          (hash-update! adj u (lambda (xs) (if (memq cv xs) xs (cons cv xs))) '())
          (hash-update! adj cv (lambda (xs) (if (memq u xs) xs (cons u xs))) '()))))
    (for/hasheq ([u (in-hash-keys adj)])
      (define visited (make-hasheq))
      (let dfs ([cur u])
        (unless (hash-ref visited cur #f)
          (hash-set! visited cur #t)
          (for ([nxt (in-list (hash-ref adj cur '()))])
            (dfs nxt))))
      (values u (hash-keys visited)))))

(define (mode-toggle-peers-of canon-sym)
  (hash-ref SC2-MODE-TOGGLE-PEERS-TABLE canon-sym (list canon-sym)))

;; Precomputes 1-to-1 ancestor transition specs for each canonical target symbol:
;; maps `out-canon-sym -> (hasheq ancestor-canon-sym -> (vector match-kind delta-min delta-gas worker-delta hop))`
(define (make-ancestor-specs primary)
  (for/hasheq ([out-edge (in-list SC2-TRANSITION-EDGES-LIST)])
    (define out-sym (sc2-transition-edge-id out-edge))
    (define specs (make-hasheq))
    (define (record-spec! anc-sym mkind dmin dgas wdelta hop)
      (define prev (hash-ref specs anc-sym #f))
      (when (or (not prev) (< hop (vector-ref prev 4)))
        (hash-set! specs anc-sym (vector mkind dmin dgas wdelta hop))))
    ;; Hop 0: reversible mode-toggle peers (excluding self `out-sym`)
    (for ([peer (in-list (mode-toggle-peers-of out-sym))]
          #:when (not (eq? peer out-sym)))
      (record-spec! peer 'mode-toggle 0 0 0 0))
    ;; Walk 1-to-1 directed morph/cocoon/build/expand ancestors from `out-sym`
    ;; (and from `out-sym`'s mode-toggle base when `out-sym` is e.g. `ravager-burrowed`)
    (define start-roots
      (if (eq? (sc2-transition-edge-kind out-edge) 'mode-toggle)
          (mode-toggle-peers-of out-sym)
          (list out-sym)))
    (for ([root-sym (in-list start-roots)])
      (define root-edge (hash-ref primary root-sym #f))
      (define base-hop (if (eq? root-sym out-sym) 0 1))
      (let walk ([cur-edge root-edge]
                 [first-kind #f]
                 [acc-m 0]
                 [acc-g 0]
                 [acc-w 0]
                 [step 1])
        (when (and cur-edge (<= step 4)) ; physics: max 4-step morph/cocoon/upgrade chain
          (define ekind (sc2-transition-edge-kind cur-edge))
          (define allow-step?
            (or (memq ekind '(cocoon morph-unit morph-bldg))
                (and (= step 1) (memq ekind '(build expand)))))
          (when allow-step?
            (define inps (sc2-transition-edge-consumed-inputs cur-edge))
            (when (and (= (length inps) 1)
                       (= (cdar inps) 1)
                       (symbol? (caar inps)))
              (define p-sym (resolve-canonical-transition-sym (caar inps)))
              (define eff-kind (or first-kind ekind))
              (define next-m (+ acc-m (sc2-transition-edge-delta-min cur-edge)))
              (define next-g (+ acc-g (sc2-transition-edge-delta-gas cur-edge)))
              (define next-w
                (+ acc-w (if (and (memq ekind '(build expand)) (eq? p-sym 'drone)) -1 0)))
              (define hop (+ base-hop step))
              (for ([p-peer (in-list (mode-toggle-peers-of p-sym))]
                    #:when (not (eq? p-peer out-sym)))
                (record-spec! p-peer eff-kind next-m next-g next-w hop))
              (define p-edge (hash-ref primary p-sym #f))
              (when (and p-edge
                         (memq (sc2-transition-edge-kind p-edge) '(cocoon morph-unit morph-bldg)))
                (walk p-edge eff-kind next-m next-g next-w (add1 step))))))))
    (values out-sym (for/hasheq ([(k v) (in-hash specs)]) (values k v)))))

;; The client reports costs on the finished unit. The graph charges a
;; unit morph at its cocoon and carries that value through hatching.
(define cocoon-products
  (for/hasheq ([e (in-list SC2-TRANSITION-EDGES-LIST)]
               #:when (and (eq? (sc2-transition-edge-kind e) 'morph-unit)
                           (hash-has-key? SC2-UNIT-MORPH-BASE-MAP (sc2-transition-edge-id e))))
    (values (caar (sc2-transition-edge-consumed-inputs e)) (sc2-transition-edge-id e))))

(define (priced-edge edge)
  (define id (sc2-transition-edge-id edge))
  (define product
    (case (sc2-transition-edge-kind edge)
      [(train expand build addon morph-bldg) id]
      [(cocoon) (hash-ref cocoon-products id #f)]
      [else #f]))
  (define price (and product (hash-ref SC2-LIVE-COST-OVERLAY product #f)))
  (cond
    [(or (not price) (zero? (+ (car price) (cadr price)))) edge]
    [else
     (define count (sc2-unit-spawn-count product))
     (struct-copy sc2-transition-edge edge
                  [delta-min (quotient (car price) count)]
                  [delta-gas (quotient (cadr price) count)])]))

;; Refresh the direct prices and skipped-morph paths together, once per
;; client cost table. Repeated lookups during a frame are constant time.
(struct transition-costs (revision graph ancestors))
(define cached-transition-costs #f)
(define (current-transition-costs)
  (define revision (sc2-current-unit-cost-revision))
  (unless (and cached-transition-costs
               (= revision (transition-costs-revision cached-transition-costs)))
    (define primary
      (if (hash-empty? SC2-LIVE-COST-OVERLAY)
          SC2-TRANSITION-PRIMARY-GRAPH
          (for/hasheq ([(id edge) (in-hash SC2-TRANSITION-PRIMARY-GRAPH)])
            (values id (priced-edge edge)))))
    (set! cached-transition-costs
          (transition-costs revision (with-transition-aliases primary)
                            (make-ancestor-specs primary))))
  cached-transition-costs)

;; -----------------------------------------------------------------------------
;; Generic Spatial & Graph State-Transition Matcher
;; -----------------------------------------------------------------------------

(define (obs-dist2 a b)
  (define dx (- (exact->inexact (sc2-obs-entity-x a))
                (exact->inexact (sc2-obs-entity-x b))))
  (define dy (- (exact->inexact (sc2-obs-entity-y a))
                (exact->inexact (sc2-obs-entity-y b))))
  (+ (* dx dx) (* dy dy)))

;; Resolves an observed entity's conserved `(values min-cost gas-cost)` and upgrades
;; under-populated entities (e.g. raw `0/0` or incremental cocoon costs) to full cumulative cost.
(define (hydrate-obs-entity-cost ent)
  (define canon (tracker-unit-str->canonical-sym (sc2-obs-entity-sym ent)))
  (cond
    [(sc2-is-true-free-summon? canon)
     (values ent 0 0)]
    [else
     (define raw-m (sc2-obs-entity-min-cost ent))
     (define raw-g (sc2-obs-entity-gas-cost ent))
     (define given-m (if (real? raw-m) (max 0 (exact-round raw-m)) 0))
     (define given-g (if (real? raw-g) (max 0 (exact-round raw-g)) 0))
     (define-values (cum-m cum-g _unw _w) (sc2-entity-cumulative-cost canon #f))
     ;; A production price for the entire batch can exceed the cost of
     ;; one observed unit. The graph already divided it by spawn count.
     (if (or (< (+ given-m given-g) (+ cum-m cum-g))
             (and (memq canon '(zergling zergling-burrowed))
                  (not (and (= given-m cum-m) (= given-g cum-g)))))
         (values (struct-copy sc2-obs-entity ent [min-cost cum-m] [gas-cost cum-g])
                 cum-m
                 cum-g)
         (values ent given-m given-g))]))

(define (merge-input-matches-sym? edge v-canon)
  (for/or ([inp (in-list (sc2-transition-edge-consumed-inputs edge))])
    (define spec (car inp))
    (cond
      [(symbol? spec) (eq? (resolve-canonical-transition-sym spec) v-canon)]
      [(list? spec)
       (for/or ([s (in-list spec)])
         (eq? (resolve-canonical-transition-sym s) v-canon))]
      [else #f])))

(define (merge-required-count edge)
  (for/sum ([inp (in-list (sc2-transition-edge-consumed-inputs edge))])
    (cdr inp)))

(define (match-sc2-state-transitions vanished-entities candidate-new-entities
                                     #:morph-radius [morph-r SC2-DEFAULT-MORPH-RADIUS]
                                     #:cancel-radius [cancel-r SC2-DEFAULT-CANCEL-RADIUS])
  (define morph-r2
    (let ([r (max 0.0 (exact->inexact morph-r))])
      (* r r)))
  (define cancel-r2
    (let ([r (max 0.0 (exact->inexact cancel-r))])
      (* r r)))

  ;; Step 1: Filter out true free summons from `vanished-entities` and hydrate entity costs.
  (define elig-vec
    (list->vector
     (for/list ([v (in-list vanished-entities)]
                #:when (and (sc2-obs-entity? v)
                            (not (sc2-is-true-free-summon? (sc2-obs-entity-sym v)))))
       (define-values (hv hm hg) (hydrate-obs-entity-cost v))
       (vector hv (tracker-unit-str->canonical-sym (sc2-obs-entity-sym hv)) hm hg))))
  (define n-van (vector-length elig-vec))
  (define van-matched? (make-vector n-van #f))

  (define new-vec
    (list->vector
     (for/list ([ne (in-list candidate-new-entities)]
                #:when (sc2-obs-entity? ne))
       (vector ne (tracker-unit-str->canonical-sym (sc2-obs-entity-sym ne))))))
  (define n-new (vector-length new-vec))
  (define new-matched-tr (make-vector n-new #f))

  ;; Step 2A: 2->1 Merge transitions (e.g. `archon` consuming up to 2 vanished Templars)
  (define merge-cand-pairs '())
  (for ([ni (in-range n-new)])
    (define out-rec (vector-ref new-vec ni))
    (define out-ent (vector-ref out-rec 0))
    (define out-canon (vector-ref out-rec 1))
    (define out-edge (hash-ref SC2-TRANSITION-PRIMARY-GRAPH out-canon #f))
    (when (and out-edge (eq? (sc2-transition-edge-kind out-edge) 'merge))
      (for ([vi (in-range n-van)])
        (define v-rec (vector-ref elig-vec vi))
        (define v-ent (vector-ref v-rec 0))
        (define v-canon (vector-ref v-rec 1))
        (when (merge-input-matches-sym? out-edge v-canon)
          (define d2 (obs-dist2 out-ent v-ent))
          (when (<= d2 morph-r2)
            (set! merge-cand-pairs (cons (vector d2 ni vi) merge-cand-pairs)))))))

  (define sorted-merge-pairs
    (sort merge-cand-pairs < #:key (lambda (p) (vector-ref p 0))))
  (define merge-assigned-by-ni (make-hasheqv))
  (for ([p (in-list sorted-merge-pairs)])
    (define ni (vector-ref p 1))
    (define vi (vector-ref p 2))
    (unless (vector-ref van-matched? vi)
      (define out-canon (vector-ref (vector-ref new-vec ni) 1))
      (define out-edge (hash-ref SC2-TRANSITION-PRIMARY-GRAPH out-canon))
      (define req-cnt (merge-required-count out-edge))
      (define cur-vis (hash-ref merge-assigned-by-ni ni '()))
      (when (< (length cur-vis) req-cnt)
        (vector-set! van-matched? vi #t)
        (hash-set! merge-assigned-by-ni ni (append cur-vis (list vi))))))

  (for ([(ni vis) (in-hash merge-assigned-by-ni)]
        #:when (pair? vis))
    (define out-rec (vector-ref new-vec ni))
    (define out-ent (vector-ref out-rec 0))
    (define out-canon (vector-ref out-rec 1))
    (define out-edge (hash-ref SC2-TRANSITION-PRIMARY-GRAPH out-canon))
    (define req-cnt (merge-required-count out-edge))
    (define consumed-ents
      (for/list ([vi (in-list vis)])
        (vector-ref (vector-ref elig-vec vi) 0)))
    (define sum-m
      (for/sum ([vi (in-list vis)])
        (vector-ref (vector-ref elig-vec vi) 2)))
    (define sum-g
      (for/sum ([vi (in-list vis)])
        (vector-ref (vector-ref elig-vec vi) 3)))
    ;; Conserve full Archon value when only 1 of the 2 parent Templars was seen before merging
    (define scale (if (and (= (length vis) 1) (> req-cnt 1)) req-cnt 1))
    (define carried-m (+ (* scale sum-m) (sc2-transition-edge-delta-min out-edge)))
    (define carried-g (+ (* scale sum-g) (sc2-transition-edge-delta-gas out-edge)))
    (vector-set! new-matched-tr ni
                 (sc2-matched-transition 'merge out-ent consumed-ents carried-m carried-g 0 0)))

  ;; Step 2B: 1->1 Graph transitions (`mode-toggle`, `cocoon`, `morph-unit`, `morph-bldg`, worker `build`/`expand`)
  ;; Globally sorted by `(hop, d2)` so direct parent matches always take precedence over transitive skips.
  (define one-to-one-cands '())
  (for ([ni (in-range n-new)]
        #:when (not (vector-ref new-matched-tr ni)))
    (define out-rec (vector-ref new-vec ni))
    (define out-ent (vector-ref out-rec 0))
    (define out-canon (vector-ref out-rec 1))
    (define anc-ht (hash-ref (transition-costs-ancestors (current-transition-costs)) out-canon #f))
    (when (and anc-ht (not (zero? (hash-count anc-ht))))
      (for ([vi (in-range n-van)]
            #:when (not (vector-ref van-matched? vi)))
        (define v-rec (vector-ref elig-vec vi))
        (define v-ent (vector-ref v-rec 0))
        (define v-canon (vector-ref v-rec 1))
        (define spec (hash-ref anc-ht v-canon #f))
        (when spec
          (define d2 (obs-dist2 out-ent v-ent))
          (when (<= d2 morph-r2)
            (set! one-to-one-cands
                  (cons (vector (vector-ref spec 4) d2 ni vi spec) one-to-one-cands)))))))

  (define sorted-1to1
    (sort one-to-one-cands
          (lambda (a b)
            (define ha (vector-ref a 0))
            (define hb (vector-ref b 0))
            (if (= ha hb)
                (< (vector-ref a 1) (vector-ref b 1))
                (< ha hb)))))

  (for ([cand (in-list sorted-1to1)])
    (define ni (vector-ref cand 2))
    (define vi (vector-ref cand 3))
    (define spec (vector-ref cand 4))
    (when (and (not (vector-ref new-matched-tr ni))
               (not (vector-ref van-matched? vi)))
      (vector-set! van-matched? vi #t)
      (define out-ent (vector-ref (vector-ref new-vec ni) 0))
      (define v-rec (vector-ref elig-vec vi))
      (define v-ent (vector-ref v-rec 0))
      (define pm (vector-ref v-rec 2))
      (define pg (vector-ref v-rec 3))
      (define mkind (vector-ref spec 0))
      (define dm (vector-ref spec 1))
      (define dg (vector-ref spec 2))
      (define wdelta (vector-ref spec 3))
      (vector-set! new-matched-tr ni
                   (sc2-matched-transition mkind out-ent (list v-ent) (+ pm dm) (+ pg dg) wdelta 0))))

  ;; Step 3: Zerg building cancels (`sc2-foundation-consumes-worker? = #t` and `build-progress < 0.99`
  ;; matched against an unmatched newly-appearing `'drone` within `cancel-r`)
  (define cancel-cands '())
  (for ([vi (in-range n-van)]
        #:when (not (vector-ref van-matched? vi)))
    (define v-rec (vector-ref elig-vec vi))
    (define v-ent (vector-ref v-rec 0))
    (define v-canon (vector-ref v-rec 1))
    (define bp-raw (sc2-obs-entity-build-progress v-ent))
    (define bp (if (real? bp-raw) (exact->inexact bp-raw) 1.0)) ; physics: default 1.0 completed
    (when (and (sc2-foundation-consumes-worker? v-canon)
               (< bp SC2-CANCEL-MAX-PROGRESS))
      (for ([ni (in-range n-new)]
            #:when (not (vector-ref new-matched-tr ni)))
        (define out-rec (vector-ref new-vec ni))
        (define out-ent (vector-ref out-rec 0))
        (define out-canon (vector-ref out-rec 1))
        (when (eq? out-canon 'drone)
          (define d2 (obs-dist2 v-ent out-ent))
          (when (<= d2 cancel-r2)
            (set! cancel-cands (cons (vector d2 vi ni) cancel-cands)))))))

  (define sorted-cancels
    (sort cancel-cands < #:key (lambda (c) (vector-ref c 0))))
  (define cancel-transitions '())
  (for ([c (in-list sorted-cancels)])
    (define vi (vector-ref c 1))
    (define ni (vector-ref c 2))
    (when (and (not (vector-ref van-matched? vi))
               (not (vector-ref new-matched-tr ni)))
      (vector-set! van-matched? vi #t)
      (define v-rec (vector-ref elig-vec vi))
      (define v-ent (vector-ref v-rec 0))
      (define v-canon (vector-ref v-rec 1))
      (define out-ent (vector-ref (vector-ref new-vec ni) 0))
      (define-values (_hd dm dg) (hydrate-obs-entity-cost out-ent))
      (define-values (bldg-delta-min _bldg-delta-gas) (sc2-entity-incremental-cost v-canon))
      (define cancel-fee (exact-round (* SC2-ZERG-CANCEL-FEE-FRAC bldg-delta-min)))
      (define tr
        (sc2-matched-transition 'cancel out-ent (list v-ent) dm dg 1 cancel-fee)) ; physics: +1 returned Drone
      (vector-set! new-matched-tr ni tr)
      (set! cancel-transitions (cons (cons vi tr) cancel-transitions))))

  ;; Step 4: Collect genuine deaths, matched transitions, net worker consumptions & cancel fees
  (define genuine-deaths
    (for/list ([vi (in-range n-van)]
               #:when (not (vector-ref van-matched? vi)))
      (vector-ref (vector-ref elig-vec vi) 0)))

  (define step2-transitions
    (for/list ([ni (in-range n-new)]
               #:when (let ([tr (vector-ref new-matched-tr ni)])
                        (and tr (not (eq? (sc2-matched-transition-kind tr) 'cancel)))))
      (vector-ref new-matched-tr ni)))

  (define step3-transitions
    (map cdr (sort cancel-transitions < #:key car)))

  (define all-transitions
    (append step2-transitions step3-transitions))

  (define net-worker-consumptions
    (for/sum ([tr (in-list all-transitions)])
      (- (sc2-matched-transition-worker-delta tr))))

  (define total-cancel-fee-min
    (for/sum ([tr (in-list all-transitions)])
      (sc2-matched-transition-cancel-fee-min tr)))

  (values genuine-deaths
          all-transitions
          net-worker-consumptions
          total-cancel-fee-min))
