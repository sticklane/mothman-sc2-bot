#lang racket/base

;; =============================================================================
;; Layer 2 Macro Tech DAG Predicates & Capability Profiles (`lib/macro/tech-dag.rkt`)
;;
;; Thin pure extension over Layer 0 `lib/sc2-tech-graph.rkt`:
;;   - Distinguishes true 1-per-player singletons from scalable facilities/bays
;;   - Encodes morph parent relationships (`archon`, `ravager`, `lurker`, `lair`, ...)
;;   - Provides equivalence-aware satisfaction & self-healing prerequisite walks
;;   - Supplies non-weapon spell/support physics profiles for `counter-comp-solver.rkt`
;; =============================================================================

(require racket/fixnum
         racket/list
         "../sc2-tech-graph.rkt"
         "../sc2-game-constants.rkt")

(provide (all-from-out "../sc2-tech-graph.rkt")
         (struct-out unit-capability-profile)
         lookup-unit-capability-profile
         tech-node-true-singleton?
         tech-node-morph-parent
         tech-node-action-kind
         tech-node-slot-duration-sec
         count-equivalent-structures
         count-equivalent-units
         tech-satisfied?
         tech-prereqs-ready?
         resolve-prereq-chain
         race-combat-unit-syms
         race-upgrade-syms
         race-worker-sym race-worker-speed
         race-supply-sym
         race-expand-sym
         race-geyser-sym
         race-detector-sym
         race-static-aa-sym
         race-static-ground-sym
         PROTOSS-NON-GW-TECH-BLDG-SYMS
         PROTOSS-EARLY-TECH-THROTTLE-FRAME
         PROTOSS-EARLY-TECH-MAX-ACTIVE
         PROTOSS-EARLY-TECH-MIN-ARMY-SUP
         ZERG-EXTRA-TECH-BLDG-SYMS
         ZERG-PRE3RD-MAX-EXTRA-TECH
         ZVZ-ACCEL-TECH-GAS-MIN
         ZVZ-ACCEL-RW-FRAME
         ZVZ-ACCEL-LAIR-FRAME
         protoss-non-gw-tech-bldg?
         count-protoss-non-gw-tech-structures
         protoss-early-tech-throttled?
         zerg-extra-tech-bldg?
         count-zerg-extra-tech-structures
         zerg-pre3rd-tech-throttled?
         zvz-accelerated-tech-target
         EARLY-REAPER-RUSH-MAX-FRAME
         TERRAN-REAPER-STAB-MARINES
         TERRAN-REAPER-STAB-HELLIONS
         TERRAN-REAPER-STAB-CYCLONES
         TERRAN-REAPER-ACCEL-RAX2-FRAME
         TERRAN-REAPER-BUNKER-MIN-REAPERS
         PROTOSS-REAPER-BATTERY-MIN-REAPERS
         PROTOSS-REAPER-STAB-RANGED
         PROTOSS-REAPER-EXPAND-MIN-RANGED
         PROTOSS-REAPER-TARGET-GATEWAYS
         confirmed-early-reaper-rush?
         terran-reaper-rush-stabilized?
         protoss-reaper-rush-ranged-count
         protoss-reaper-rush-stabilized?
         protoss-early-reaper-rush-active?
         protoss-reaper-rush-expand-blocked?
         protoss-reaper-rush-suppressed-sym?
         enemy-active-drop-or-air-harass-threat?
         staffed-mineral-line-count
         compute-per-base-anti-harass-static-target
         ZVT-MULTI-RAX-BIO-MIN-RAX
         ZVT-BIO-HEAVY-MIN-SUP
         ZVT-BIO-HEAVY-MIN-MARINES
         ZVT-BIO-HEAVY-MIN-SHARE
         zvt-multi-rax-bio-pressure?
         zvt-lurker-splash-tech-next-node
         zvt-hive-ultra-tech-next-node
         tech-dag-unit-implies-structure?
         enemy-structures-implied-by-units
         TERRAN-DUAL-EBAY-MIN-BIO-SHARE
         TERRAN-BIO-ARMORY-ACCEL-SEC
         PROTOSS-ETL-MIN-COLOSSUS-SHARE
         ZERG-GLIAL-MIN-ROACHES
         ZERG-GLIAL-MIN-SHARE
         ZERG-HOOKS-MIN-BANES
         ZERG-HOOKS-MIN-PROD-BANES
         ZERG-HOOKS-MIN-SHARE
         ZERG-ADRENAL-MIN-LINGS
         ZERG-ADRENAL-MIN-SHARE
         TERRAN-RAVEN-DEFAULT-CAP
         TERRAN-RAVEN-MASS-CLOAK-CAP
         TERRAN-RAVEN-MASS-CLOAK-MIN-UNITS
         ZERG-VIPER-DEFAULT-CAP
         ZERG-VIPER-MAXOUT-CAP
         ZERG-VIPER-MAXOUT-MIN-SUPPLY
         terran-dual-ebay-bio-due?
         terran-bio-armory-due?
         protoss-thermal-lance-immediate-due?
         zerg-glial-priority-due?
         zerg-centrifugal-hooks-priority-due?
         zerg-hive-ultra-upgs-due?
         zerg-hive-adrenal-due?
         terran-raven-target-cap
         zerg-viper-target-cap
         ZERG-RAVAGER-TECH-CAP
         ZERG-RAVAGER-SIEGE-LIFT-CAP
         ZERG-RAVAGER-MAX-GAS-SHARE
         zerg-lair-or-hive-tech-active?
         zerg-ravager-siege-break-lift?
         zerg-ravager-target-cap
         PROTOSS-SENTRY-GS-MIN-RANGED-SUP
         protoss-sentry-guardian-shield-target
         ZERG-MIDGAME-MUTA-MAX-ARMY-SUP
         zerg-midgame-muta-pack-target
         zerg-dropperlord-target-cnt
         zerg-nydus-network-due?
         PROTOSS-MOTHERSHIP-MIN-SUPPLY
         protoss-late-skytoss-mothership-due?)

(define DAG-MAX-PREREQ-DEPTH 5) ; physics: max LotV tech tree prerequisite depth (TH -> Pool -> Lair -> Pit -> Hive -> Ultra)

(struct unit-capability-profile
  (anti-energy-dps-equiv   ;; Flonum: EMP / Feedback shield+energy strip value vs Psionic/Shielded
   anti-clump-aoe-dps      ;; Flonum: Storm / Fungal / Purification Nova / Widow Mine spell splash
   anti-siege-break-score  ;; Flonum: Bile / Cloud+Abduct / Tempest / Liberator / Brood Lord siege break
   bio-heal-per-sec        ;; Flonum: Medivac heal throughput (12.6 HP/sec) coupled to bio supply
   detector?               ;; Boolean
   mobile-transport?)      ;; Boolean
  #:transparent)

(define DEFAULT-CAPABILITY-PROFILE
  (unit-capability-profile 0.0 0.0 0.0 0.0 #f #f))

(define UNIT-CAPABILITY-PROFILES
  (hasheq
   ;; Terran
   'ghost            (unit-capability-profile 30.0 14.0 14.0 0.0  #f #f) ; physics: EMP 100 AoE shield/energy strip + Steady Targeting
   'widow-mine       (unit-capability-profile 0.0  22.0 0.0  0.0  #f #f) ; physics: Sentinel Missile 125+35/40 AoE splash
   'siege-tank       (unit-capability-profile 0.0  14.0 18.0 0.0  #f #f) ; physics: 13t Crucio shock cannon zone control
   'liberator        (unit-capability-profile 0.0  0.0  24.0 0.0  #f #f) ; physics: 10t Defender Mode 65.8 DPS anti-ground zone
   'medivac          (unit-capability-profile 0.0  0.0  0.0  12.6 #f #t) ; physics: Caduceus Reactor 12.6 HP/sec heal + drop
   'raven            (unit-capability-profile 10.0 6.0  14.0 0.0  #t #f) ; physics: Interference Matrix disables Tanks/Colossi + detector
   'viking-fighter   (unit-capability-profile 0.0  0.0  12.0 0.0  #f #f) ; physics: 9t air superiority vs Colossi/Tempests/Libs
   'viking           (unit-capability-profile 0.0  0.0  12.0 0.0  #f #f) ; physics: 9t air superiority alias
   ;; Protoss
   'high-templar     (unit-capability-profile 26.0 34.0 8.0  0.0  #f #f) ; physics: Psi Storm 80 AoE dmg + Feedback caster strip
   'archon           (unit-capability-profile 6.0  18.0 0.0  0.0  #f #f) ; physics: Psionic Shockwave splash + +10 vs Biological
   'disruptor        (unit-capability-profile 0.0  32.0 24.0 0.0  #f #f) ; physics: 13.5t Purification Nova 145(+55 sh) ground siege break
   'immortal         (unit-capability-profile 0.0  0.0  20.0 0.0  #f #f) ; physics: Barrier + 50 anti-Armored damage punches Tanks/Roaches
   'colossus         (unit-capability-profile 0.0  20.0 8.0  0.0  #f #f) ; physics: 9t Thermal Lance linear splash vs Light swarms
   'tempest          (unit-capability-profile 0.0  0.0  28.0 0.0  #f #f) ; physics: 10g/13a range outranges Siege Tanks/Libs/Spore/VoidRay
   'sentry           (unit-capability-profile 0.0  4.0  0.0  0.0  #f #f) ; physics: Guardian Shield -2 ranged dmg aura + Force Field
   'mothership       (unit-capability-profile 12.0 16.0 22.0 0.0  #f #f) ; physics: Mass Recall + Cloaking Field + Time Warp Skytoss hero anchor
   'warp-prism       (unit-capability-profile 0.0  0.0  6.0  0.0  #f #t) ; physics: Phasing warp-in + Immortal/HT drop micro
   'observer         (unit-capability-profile 0.0  0.0  0.0  0.0  #t #f) ; physics: Cloaked mobile detector
   ;; Zerg
   'ravager          (unit-capability-profile 0.0  10.0 26.0 0.0  #f #f) ; physics: 9t Corrosive Bile 60 spell dmg breaks Tanks/FFs/Libs
   'baneling         (unit-capability-profile 0.0  28.0 0.0  0.0  #f #f) ; physics: 2.2t volatile splash vs Light infantry/workers
   'lurker           (unit-capability-profile 0.0  22.0 16.0 0.0  #f #f) ; physics: 8-10t spines linear AoE vs ground balls
   'viper            (unit-capability-profile 8.0  14.0 34.0 0.0  #f #f) ; physics: Abduct yanks Tanks/Colossi/Tempests + Blinding Cloud + ParaBomb
   'infestor         (unit-capability-profile 8.0  26.0 10.0 0.0  #f #f) ; physics: Fungal Growth root/AoE + Neural Parasite
   'brood-lord       (unit-capability-profile 0.0  12.0 38.0 0.0  #f #f) ; physics: 10t air-to-ground Broodling siege outranges Tanks/Turrets/Archons
   'corruptor        (unit-capability-profile 0.0  0.0  12.0 0.0  #f #f) ; physics: 2 base armor + anti-Massive vs Colossi/Tempests/BCs
   'overseer         (unit-capability-profile 0.0  0.0  0.0  0.0  #t #f) ; physics: Fast mobile detector + Contaminate
   'overlord-transport (unit-capability-profile 0.0 0.0 0.0  0.0  #f #t))) ; physics: Dropperlord mobile transport

(define (lookup-unit-capability-profile sym)
  (hash-ref UNIT-CAPABILITY-PROFILES sym DEFAULT-CAPABILITY-PROFILE))

(define TRUE-SINGLETON-BLDG-SYMS
  (hasheq
   ;; Zerg 1-per-player tech roots
   'spawning-pool #t 'roach-warren #t 'baneling-nest #t 'hydralisk-den #t
   'lurker-den #t 'infestation-pit #t 'ultralisk-cavern #t
   'lair #t 'hive #t 'greater-spire #t
   ;; Terran 1-per-player tech roots
   'ghost-academy #t 'fusion-core #t
   ;; Protoss 1-per-player tech roots
   'twilight-council #t 'templar-archive #t 'dark-shrine #t
   'robotics-bay #t 'fleet-beacon #t))

(define (tech-node-true-singleton? node-or-sym)
  (define node (if (sc2-tech-node? node-or-sym) node-or-sym (lookup-sc2-tech-node node-or-sym)))
  (and node
       (or (eq? (sc2-tech-node-kind node) 'research)
           (hash-ref TRUE-SINGLETON-BLDG-SYMS (sc2-tech-node-id node) #f))))

;; Returns `(values parent-sym parent-count)` for morph targets, or `(values #f 0)` otherwise.
(define (tech-node-morph-parent sym [units #f])
  (case sym
    [(archon)
     (if (and (hash? units)
              (> (count-equivalent-units units 'dark-templar)
                 (count-equivalent-units units 'high-templar))
              (>= (+ (count-equivalent-units units 'high-templar)
                     (count-equivalent-units units 'dark-templar))
                  2)) ; physics: 2 High or Dark Templars merge into 1 Archon
         (values 'dark-templar 2)
         (values 'high-templar 2))] ; physics: 2 Templars merge into 1 Archon
    [(ravager)            (values 'roach 1)]
    [(baneling)           (values 'zergling 1)]
    [(lurker)             (values 'hydralisk 1)]
    [(brood-lord)         (values 'corruptor 1)]
    [(overseer)           (values 'overlord 1)]
    [(overlord-transport) (values 'overlord 1)]
    [(orbital-command)    (values 'command-center 1)]
    [(planetary-fortress) (values 'command-center 1)]
    [(lair)               (values 'hatchery 1)]
    [(hive)               (values 'lair 1)]
    [(greater-spire)      (values 'spire 1)]
    [else                 (values #f 0)]))

;; Maps `sc2-tech-node-kind` to fine-grained `ledger-request-action-kind`.
(define (tech-node-action-kind node)
  (case (sc2-tech-node-kind node)
    [(morph)
     (if (memq (sc2-tech-node-id node)
               '(orbital-command planetary-fortress lair hive greater-spire))
         'morph-bldg
         'morph-unit)]
    [else (sc2-tech-node-kind node)]))

;; Duration in seconds that a producer facility queue is occupied (`0.0` for worker build/expand).
(define (tech-node-slot-duration-sec node)
  (define kind (sc2-tech-node-kind node))
  (if (memq kind '(build expand))
      0.0 ; physics: worker placement deducts resources immediately without locking a queue
      (/ (exact->inexact (sc2-tech-node-build-frames node)) SC2-FASTER-FPS)))

(define (canonical-structure-equivalents sym)
  (case sym
    [(hatchery)           '(hatchery lair hive)]
    [(lair)               '(lair hive)]
    [(spire)              '(spire greater-spire)]
    [(command-center)     '(command-center orbital-command planetary-fortress)]
    [(gateway)            '(gateway warp-gate)]
    [(warp-gate)          '(warp-gate gateway)]
    [(barracks-techlab)   '(barracks-techlab barracks-tech-lab)]
    [(factory-techlab)    '(factory-techlab factory-tech-lab)]
    [(starport-techlab)   '(starport-techlab starport-tech-lab)]
    [(lurker-den)         '(lurker-den lurker-den-mp)]
    [(robotics-bay)       '(robotics-bay robotics-support-bay)]
    [(templar-archive)    '(templar-archive templar-archives)]
    [else
     (define eqs (sc2-structure-equivalent-syms sym #f))
     (if (pair? eqs) eqs (list sym))]))

(define (canonical-unit-equivalents sym)
  (case sym
    [(viking-fighter viking) '(viking-fighter viking viking-assault)]
    [(siege-tank)            '(siege-tank siege-tank-sieged)]
    [(liberator)             '(liberator liberator-ag)]
    [(widow-mine)            '(widow-mine widow-mine-burrowed)]
    [(thor)                  '(thor thor-ap)]
    [(lurker)                '(lurker lurker-mp lurker-burrowed lurker-mp-burrowed)]
    [(observer)              '(observer observer-siege-mode)]
    [(overseer)              '(overseer overseer-siege-mode)]
    [(overlord-transport dropperlord)
     '(overlord-transport transport-overlord-cocoon overlord-transport-cocoon dropperlord)]
    [(warp-prism)            '(warp-prism warp-prism-phasing)]
    [else
     (define eqs (sc2-unit-equivalent-syms sym))
     (if (pair? eqs) eqs (list sym))]))

(define *canon-struct-eq-cache* (make-hasheq))
(define *canon-unit-eq-cache* (make-hasheq))

(define (count-equivalent-structures bldg-ht sym)
  (if (not (hash? bldg-ht))
      0
      (let ([eqs (or (hash-ref *canon-struct-eq-cache* sym #f)
                     (let ([v (remove-duplicates (canonical-structure-equivalents sym))])
                       (hash-set! *canon-struct-eq-cache* sym v)
                       v))])
        (let loop ([xs eqs] [acc 0])
          (if (null? xs)
              acc
              (let ([v (hash-ref bldg-ht (car xs) 0)])
                (loop (cdr xs)
                      (cond
                        [(fixnum? v) (if (fx> v 0) (fx+ acc v) acc)]
                        [(real? v) (+ acc (max 0 (inexact->exact (floor v))))]
                        [else acc]))))))))

(define (count-equivalent-units unit-ht sym)
  (if (not (hash? unit-ht))
      0
      (let ([eqs (or (hash-ref *canon-unit-eq-cache* sym #f)
                     (let ([v (remove-duplicates (canonical-unit-equivalents sym))])
                       (hash-set! *canon-unit-eq-cache* sym v)
                       v))])
        (let loop ([xs eqs] [acc 0])
          (if (null? xs)
              acc
              (let ([v (hash-ref unit-ht (car xs) 0)])
                (loop (cdr xs)
                      (cond
                        [(fixnum? v) (if (fx> v 0) (fx+ acc v) acc)]
                        [(real? v) (+ acc (max 0 (inexact->exact (floor v))))]
                        [else acc]))))))))

(define (upgrade-satisfied? sym upg-list)
  (and (list? upg-list)
       (or (and (memq sym upg-list) #t)
           (and (eq? sym 'warp-gate-research)
                (or (memq 'warpgate upg-list) (memq 'warp-gate upg-list))
                #t)
           (and (eq? sym 'zergling-attackspeed)
                (memq 'adrenal-glands upg-list)
                #t)
           (and (eq? sym 'centrifical-hooks)
                (memq 'centrifugal-hooks upg-list)
                #t))))

(define (tech-satisfied? sym ready-bldgs total-bldgs units researched-upgs pending-upgs [target-count 1])
  (define node (lookup-sc2-tech-node sym))
  (cond
    [(not node)
     (or (>= (count-equivalent-structures total-bldgs sym) target-count)
         (>= (count-equivalent-units units sym) target-count)
         (upgrade-satisfied? sym researched-upgs)
         (upgrade-satisfied? sym pending-upgs))]
    [(eq? (sc2-tech-node-kind node) 'research)
     (or (upgrade-satisfied? sym researched-upgs)
         (upgrade-satisfied? sym pending-upgs))]
    [(memq (sc2-tech-node-kind node) '(build expand addon))
     (>= (count-equivalent-structures total-bldgs sym) target-count)]
    [(eq? (sc2-tech-node-kind node) 'morph)
     (if (memq sym '(orbital-command planetary-fortress lair hive greater-spire))
         (>= (count-equivalent-structures total-bldgs sym) target-count)
         (>= (count-equivalent-units units sym) target-count))]
    [(eq? (sc2-tech-node-kind node) 'train)
     (>= (count-equivalent-units units sym) target-count)]
    [else #f]))

(define (single-prereq-ready? p ready-bldgs units researched-upgs)
  (or (> (count-equivalent-structures ready-bldgs p) 0)
      (> (count-equivalent-units units p) 0)
      (upgrade-satisfied? p researched-upgs)))

(define (archon-templar-count units)
  (+ (count-equivalent-units units 'high-templar)
     (count-equivalent-units units 'dark-templar)))

(define (archon-shrine-ready? ready-bldgs units researched-upgs)
  (or (single-prereq-ready? 'templar-archive ready-bldgs units researched-upgs)
      (single-prereq-ready? 'dark-shrine ready-bldgs units researched-upgs)))

(define (tech-prereqs-ready? sym ready-bldgs units researched-upgs)
  (define node (lookup-sc2-tech-node sym))
  (cond
    [(not node) #t]
    [(eq? sym 'archon)
     (and (>= (archon-templar-count units) 2) ; physics: any 2 High/Dark Templars merge into 1 Archon
          (archon-shrine-ready? ready-bldgs units researched-upgs))]
    [else
     (define-values (mp mcnt) (tech-node-morph-parent sym units))
     (define morph-ok?
       (cond
         [(not mp) #t]
         [(memq sym '(orbital-command planetary-fortress lair hive greater-spire))
          ;; Strict parent structure required for building morphs (e.g. bare CC for OC)
          (>= (if (hash? ready-bldgs) (hash-ref ready-bldgs mp 0) 0) mcnt)]
         [else
          (>= (count-equivalent-units units mp) mcnt)]))
     (and morph-ok?
          (for/and ([p (in-list (sc2-tech-node-prereqs node))])
            (single-prereq-ready? p ready-bldgs units researched-upgs)))]))

;; Walks prerequisites depth-first (`<= DAG-MAX-PREREQ-DEPTH`).
;; Returns `(values actionable-sym missing-chain)`:
;;   - `target-sym` and `'()` when all prerequisites (and morph parent) are ready;
;;   - earliest unstarted prerequisite symbol and missing chain when self-healing / unlocking;
;;   - `#f` and missing chain when a required prerequisite is already in progress (`total > 0` or `pending-upgs`).
(define (resolve-prereq-chain target-sym ready-bldgs total-bldgs units researched-upgs pending-upgs)
  (define visited (make-hasheq))
  (define (walk sym depth)
    (cond
      [(or (> depth DAG-MAX-PREREQ-DEPTH) (hash-ref visited sym #f))
       (values #f '())]
      [else
       (hash-set! visited sym #t)
       (define node (lookup-sc2-tech-node sym))
       (cond
         [(not node) (values #f '())]
         [(and (eq? sym 'archon)
               (>= (archon-templar-count units) 2)
               (archon-shrine-ready? ready-bldgs units researched-upgs))
          (values 'archon '())]
         [else
          (define use-dt-archon-path?
            (and (eq? sym 'archon)
                 (single-prereq-ready? 'dark-shrine ready-bldgs units researched-upgs)
                 (= (count-equivalent-structures total-bldgs 'templar-archive) 0)))
          (define-values (mp mcnt)
            (if use-dt-archon-path?
                (values 'dark-templar 2) ; physics: Dark Shrine path merges 2 Dark Templars
                (tech-node-morph-parent sym units)))
          (define prereq-list
            (cond
              [use-dt-archon-path? '(dark-shrine dark-templar)]
              [(and mp (not (memq mp (sc2-tech-node-prereqs node))))
               (append (sc2-tech-node-prereqs node) (list mp))]
              [else
               (sc2-tech-node-prereqs node)]))
          (let loop ([ps prereq-list] [missing '()])
            (cond
              [(null? ps)
               ;; Check strict morph parent count (e.g. 2 Templars for Archon, or bare CC for OC)
               (cond
                 [(and mp (memq sym '(orbital-command planetary-fortress lair hive greater-spire)))
                  (define bare-ready (if (hash? ready-bldgs) (hash-ref ready-bldgs mp 0) 0))
                  (define bare-total (if (hash? total-bldgs) (hash-ref total-bldgs mp 0) 0))
                  (cond
                    [(>= bare-ready mcnt) (values sym (reverse missing))]
                    [(>= bare-total mcnt) (values #f (reverse (cons mp missing)))]
                    [else (values mp (reverse (cons mp missing)))])]
                 [(and (eq? sym 'archon) (>= (archon-templar-count units) mcnt))
                  (values sym (reverse missing))]
                 [(and mp (> mcnt (count-equivalent-units units mp)))
                  (define-values (act sub-chain) (walk mp (add1 depth)))
                  (values act (append (reverse missing) (if (pair? sub-chain) sub-chain (list mp))))]
                 [else
                  (values sym (reverse missing))])]
              [else
               (define p (car ps))
               (cond
                 [(single-prereq-ready? p ready-bldgs units researched-upgs)
                  (loop (cdr ps) missing)]
                 [(tech-satisfied? p ready-bldgs total-bldgs units researched-upgs pending-upgs 1)
                  ;; Prerequisite `p` is already building/researching; for Ghost, advance independent
                  ;; `ghost-academy` in parallel while `barracks-techlab` constructs!
                  (if (and (eq? sym 'ghost)
                           (eq? p 'barracks-techlab)
                           (memq 'ghost-academy (cdr ps))
                           (not (single-prereq-ready? 'ghost-academy ready-bldgs units researched-upgs))
                           (not (tech-satisfied? 'ghost-academy ready-bldgs total-bldgs units researched-upgs pending-upgs 1)))
                      (let-values ([(act sub-chain) (walk 'ghost-academy (add1 depth))])
                        (values act (append (reverse (cons p missing))
                                            (if (pair? sub-chain) sub-chain '(ghost-academy)))))
                      (values #f (reverse (cons p missing))))]
                 [else
                  (define-values (act sub-chain) (walk p (add1 depth)))
                  (values act (append (reverse missing)
                                      (if (pair? sub-chain) sub-chain (list p))))])]))])]))
  (walk target-sym 0))

(define ZERG-COMBAT-SYMS
  '(zergling baneling roach ravager hydralisk lurker mutalisk corruptor infestor viper ultralisk brood-lord))

(define TERRAN-COMBAT-SYMS
  '(marine marauder reaper ghost hellion hellbat widow-mine cyclone siege-tank thor medivac viking-fighter liberator banshee battlecruiser))

(define PROTOSS-COMBAT-SYMS
  '(zealot stalker sentry adept high-templar dark-templar archon immortal colossus disruptor phoenix oracle void-ray carrier tempest))

(define (race-combat-unit-syms race)
  (case race
    [(Zerg)    ZERG-COMBAT-SYMS]
    [(Protoss) PROTOSS-COMBAT-SYMS]
    [else      TERRAN-COMBAT-SYMS]))

(define ZERG-UPGRADE-SYMS
  (for/list ([n (in-list SC2-TECH-NODES-LIST)]
             #:when (and (eq? (sc2-tech-node-race n) 'Zerg)
                         (eq? (sc2-tech-node-kind n) 'research)))
    (sc2-tech-node-id n)))

(define TERRAN-UPGRADE-SYMS
  (for/list ([n (in-list SC2-TECH-NODES-LIST)]
             #:when (and (eq? (sc2-tech-node-race n) 'Terran)
                         (eq? (sc2-tech-node-kind n) 'research)))
    (sc2-tech-node-id n)))

(define PROTOSS-UPGRADE-SYMS
  (for/list ([n (in-list SC2-TECH-NODES-LIST)]
             #:when (and (eq? (sc2-tech-node-race n) 'Protoss)
                         (eq? (sc2-tech-node-kind n) 'research)))
    (sc2-tech-node-id n)))

(define (race-upgrade-syms race)
  (case race
    [(Zerg)    ZERG-UPGRADE-SYMS]
    [(Protoss) PROTOSS-UPGRADE-SYMS]
    [else      TERRAN-UPGRADE-SYMS]))

(define (race-worker-sym race)
  (case race
    [(Zerg)    'drone]
    [(Protoss) 'probe]
    [else      'scv]))

;; Builder travel estimates share the same Faster clock as production.
(define (race-worker-speed race)
  (hash-ref (sc2-unit-combat-stats (race-worker-sym race)) 'speed))

(define (race-supply-sym race)
  (case race
    [(Zerg)    'overlord]
    [(Protoss) 'pylon]
    [else      'supply-depot]))

(define (race-expand-sym race)
  (case race
    [(Zerg)    'hatchery]
    [(Protoss) 'nexus]
    [else      'command-center]))

(define (race-geyser-sym race)
  (case race
    [(Zerg)    'extractor]
    [(Protoss) 'assimilator]
    [else      'refinery]))

(define (race-detector-sym race)
  (case race
    [(Zerg)    'overseer]
    [(Protoss) 'observer]
    [else      'raven]))

(define (race-static-aa-sym race)
  (case race
    [(Zerg)    'spore-crawler]
    [(Protoss) 'photon-cannon]
    [else      'missile-turret]))

(define (race-static-ground-sym race)
  (case race
    [(Zerg)    'spine-crawler]
    [(Protoss) 'shield-battery]
    [else      'bunker]))

;; =============================================================================
;; Wave 64 Tech-DAG Discipline Predicates (Protoss Early Throttle, Zerg Pre-3rd Cap,
;; and ZvZ Early Roach Warren / Lair Gas-Bank Acceleration)
;; =============================================================================

(define PROTOSS-NON-GW-TECH-BLDG-SYMS
  '(stargate robotics-facility twilight-council templar-archive dark-shrine robotics-bay fleet-beacon))

(define PROTOSS-EARLY-TECH-THROTTLE-FRAME 8736) ; pro-data: < 6:30 (8736f @ 22.4fps) early Protoss tech-structure throttle window
(define PROTOSS-EARLY-TECH-MAX-ACTIVE     2)    ; pro-data: <= 2 active non-Gateway tech structures before 6:30 while army < 24 supply
(define PROTOSS-EARLY-TECH-MIN-ARMY-SUP   24.0) ; pro-data: >= 24.0 live Protoss combat army supply unlocks 3rd+ non-Gateway tech structure

(define ZERG-EXTRA-TECH-BLDG-SYMS
  '(roach-warren baneling-nest lair hydralisk-den lurker-den spire infestation-pit ultralisk-cavern nydus-network))

(define ZERG-PRE3RD-MAX-EXTRA-TECH 3)    ; pro-data: <= 3 extra Zerg tech structures on < 3 Hatcheries before starting 3rd Hatchery
(define ZVZ-ACCEL-TECH-GAS-MIN     200)  ; physics: >= 200G banked Vespene in ZvZ accelerates Roach Warren / Lair transition
(define ZVZ-ACCEL-RW-FRAME         5040) ; pro-data: >= 3:45 (5040f @ 22.4fps) on >= 2 bases accelerates ZvZ Roach Warren (<= 4:15)
(define ZVZ-ACCEL-LAIR-FRAME       6048) ; pro-data: >= 4:30 (6048f @ 22.4fps) on >= 2 bases accelerates ZvZ Lair (<= 5:00)

(define (protoss-non-gw-tech-bldg? sym)
  (not (not (memq sym '(stargate robotics-facility twilight-council
                        templar-archive templar-archives dark-shrine
                        robotics-bay robotics-support-bay fleet-beacon)))))

(define (count-protoss-non-gw-tech-structures tot-bldgs)
  (for/sum ([sym (in-list PROTOSS-NON-GW-TECH-BLDG-SYMS)])
    (count-equivalent-structures tot-bldgs sym)))

;; Returns #t when Protoss should throttle adding `candidate-sym` before 6:30 (8736f)
;; while live combat army supply is < 24.0 and >= 2 non-Gateway tech structures already exist
;; (allowing a single emergency detector Robo or anti-air Stargate ONLY on confirmed Cloak/Air threat).
(define (protoss-early-tech-throttled? race frame ally-army-sup tot-bldgs candidate-sym
                                       #:confirmed-cloak-threat? [confirmed-cloak-threat? #f]
                                       #:confirmed-air-threat? [confirmed-air-threat? #f]
                                       #:extra-active [extra-active 0]
                                       #:avail-min [avail-min 0])
  (and (eq? race 'Protoss)
       (< frame PROTOSS-EARLY-TECH-THROTTLE-FRAME)
       (< (exact->inexact ally-army-sup) PROTOSS-EARLY-TECH-MIN-ARMY-SUP)
       (< (exact->inexact avail-min) 1000.0) ; physics: >= 1000M mineral bank surplus funds 150M tech without starving 4-Gate army
       (protoss-non-gw-tech-bldg? candidate-sym)
       (let ([active-cnt (+ (count-protoss-non-gw-tech-structures tot-bldgs)
                            (max 0 extra-active))])
         (and (>= active-cnt PROTOSS-EARLY-TECH-MAX-ACTIVE)
              (not (and (= active-cnt PROTOSS-EARLY-TECH-MAX-ACTIVE)
                        (or (and confirmed-cloak-threat?
                                 (eq? candidate-sym 'robotics-facility)
                                 (= (count-equivalent-structures tot-bldgs 'robotics-facility) 0))
                            (and confirmed-air-threat?
                                 (eq? candidate-sym 'stargate)
                                 (<= (count-equivalent-structures tot-bldgs 'stargate) 1))))))))) ; pro-data: allow single urgent anti-air Stargate (0->1 or 1->2 vs BC/air)

(define (zerg-extra-tech-bldg? sym)
  (not (not (memq sym '(roach-warren baneling-nest lair hive hydralisk-den
                        lurker-den lurker-den-mp spire greater-spire
                        infestation-pit ultralisk-cavern nydus-network)))))

(define (count-zerg-extra-tech-structures tot-bldgs)
  (for/sum ([sym (in-list ZERG-EXTRA-TECH-BLDG-SYMS)])
    (if (> (count-equivalent-structures tot-bldgs sym) 0) 1 0)))

;; Returns #t when Zerg on < 3 Hatcheries in macro/post-pressure posture already has >= 3
;; extra tech structures and should start its 3rd Hatchery before adding a 4th tech structure
;; (exempting urgent anti-air Spire / Hydralisk Den / Lair detection when required).
(define (zerg-pre3rd-tech-throttled? race t-bases posture tot-bldgs candidate-sym
                                     #:urgent-spire? [urgent-spire? #f]
                                     #:urgent-hydra? [urgent-hydra? #f]
                                     #:urgent-lair? [urgent-lair? #f]
                                     #:extra-active [extra-active 0])
  (and (eq? race 'Zerg)
       (< t-bases 3) ; pro-data: pre-3rd Hatchery Zerg extra tech cap window
       (not (memq posture '(defend-worker-rush cheese-commit)))
       (zerg-extra-tech-bldg? candidate-sym)
       (>= (+ (count-zerg-extra-tech-structures tot-bldgs) (max 0 extra-active))
           ZERG-PRE3RD-MAX-EXTRA-TECH)
       (not (or (and urgent-spire?
                     (eq? candidate-sym 'spire)
                     (= (count-equivalent-structures tot-bldgs 'spire) 0))
                (and urgent-hydra?
                     (eq? candidate-sym 'hydralisk-den)
                     (= (count-equivalent-structures tot-bldgs 'hydralisk-den) 0))
                (and urgent-lair?
                     (eq? candidate-sym 'lair)
                     (= (count-equivalent-structures tot-bldgs 'lair) 0))))))

;; Accelerates ZvZ `roach-warren` (<= 4:15) and `lair` (<= 5:00) whenever banked gas >= 200G
;; or past 3:45 / 4:30 on >= 2 bases (outside worker-rush / active cheese-commit).
(define (zvz-accelerated-tech-target race enemy-race frame t-bases avail-gas posture rdy tot units r-upgs)
  (and (eq? race 'Zerg)
       (eq? enemy-race 'Zerg)
       (not (memq posture '(defend-worker-rush cheese-commit)))
       (let ([rw-due?   (or (>= avail-gas ZVZ-ACCEL-TECH-GAS-MIN)
                            (and (>= frame ZVZ-ACCEL-RW-FRAME) (>= t-bases 2)))]
             [lair-due? (or (>= avail-gas ZVZ-ACCEL-TECH-GAS-MIN)
                            (and (>= frame ZVZ-ACCEL-LAIR-FRAME) (>= t-bases 2)))])
         (cond
           [(and rw-due?
                 (= (count-equivalent-structures tot 'roach-warren) 0)
                 (tech-prereqs-ready? 'roach-warren rdy units r-upgs))
            'roach-warren]
           [(and lair-due?
                 (> (count-equivalent-structures tot 'roach-warren) 0)
                 (= (count-equivalent-structures tot 'lair) 0)
                 (tech-prereqs-ready? 'lair rdy units r-upgs))
            'lair]
           [else #f]))))

;; =============================================================================
;; Wave 65 Pure Predicates: 3-Rax Mass Reaper Hard-Counter & Per-Base
;; Midgame Anti-Drop / Anti-Banshee Static Defense Scaling
;; =============================================================================

(define EARLY-REAPER-RUSH-MAX-FRAME        6720) ; pro-data: <= 5:00 (6720f @ 22.4fps) early 3-Rax Mass Reaper rush detection window
(define TERRAN-REAPER-STAB-MARINES         6)    ; pro-data: >= 6 standing Marines + >= 4 Hellions stabilizes 3-Rax Mass Reaper
(define TERRAN-REAPER-STAB-HELLIONS        4)    ; pro-data: >= 4 standing Hellions + >= 6 Marines stabilizes 3-Rax Mass Reaper
(define TERRAN-REAPER-STAB-CYCLONES        1)    ; physics: >= 1 standing Cyclone Lock-On stabilizes 3-Rax Mass Reaper
(define EARLY-REAPER-PRODUCTION-FRAME      4368) ; pro-data: accelerate defensive production through 3:15
(define TERRAN-REAPER-ACCEL-RAX2-FRAME EARLY-REAPER-PRODUCTION-FRAME)
(define TERRAN-REAPER-BUNKER-MIN-REAPERS   3)    ; physics: >= 3 enemy Reapers breaching Main triggers Main mineral-line / cliff-edge Bunker
(define PROTOSS-REAPER-BATTERY-MIN-REAPERS 3)    ; physics: >= 3 enemy Reapers before 5:00 triggers Main mineral-line Shield Battery
(define PROTOSS-REAPER-STAB-RANGED         6)    ; pro-data: >= 6 standing Stalkers/Adepts stabilizes 3-Rax Mass Reaper for Protoss
(define PROTOSS-REAPER-EXPAND-MIN-RANGED   4)    ; pro-data: >= 4 standing Stalkers/Adepts required before Protoss expand graduation under Reaper rush
(define PROTOSS-REAPER-TARGET-GATEWAYS     3)    ; pro-data: scale up to 3 total Gateways (1 -> 3 Stalkers/cycle) under 3-Rax Mass Reaper

;; Confirmed early Mass Reaper rush: >= 2 enemy Reapers OR >= 3 naked enemy Barracks
;; (excluding TechLab/Reactor Barracks, with 0 Marauders) at or before 5:00 (6720f).
(define (confirmed-early-reaper-rush? frame en-reaper-cnt en-rax-cnt
                                      [en-rax-tl-cnt 0] [en-rax-rx-cnt 0] [en-marauder-cnt 0])
  (define naked-rax (max 0 (- en-rax-cnt (+ en-rax-tl-cnt en-rax-rx-cnt))))
  (and (<= frame EARLY-REAPER-RUSH-MAX-FRAME)
       (or (>= en-reaper-cnt 2) ; pro-data: >= 2 enemy Reapers before 5:00 confirms multi-Reaper rush
           (and (>= naked-rax 3) ; pro-data: >= 3 naked enemy Barracks before 5:00 confirms 3-Rax Reaper
                (= en-marauder-cnt 0))))) ; physics: 0 Marauders separates 3-Rax Reaper from Marauder TechLab push

;; Terran is stabilized against 3-Rax Mass Reaper once >= 6 Marines + >= 4 Hellions
;; (or >= 1 Cyclone) are standing.
(define (terran-reaper-rush-stabilized? units)
  (or (>= (count-equivalent-units units 'cyclone) TERRAN-REAPER-STAB-CYCLONES)
      (and (>= (count-equivalent-units units 'marine) TERRAN-REAPER-STAB-MARINES)
           (>= (+ (count-equivalent-units units 'hellion)
                  (count-equivalent-units units 'hellbat))
               TERRAN-REAPER-STAB-HELLIONS))))

;; Standing Protoss anti-Reaper ranged Gateway defenders (Stalkers + Adepts).
(define (protoss-reaper-rush-ranged-count units)
  (+ (count-equivalent-units units 'stalker)
     (count-equivalent-units units 'adept)))

;; Protoss is stabilized against 3-Rax Mass Reaper once >= 6 Stalkers/Adepts are standing.
(define (protoss-reaper-rush-stabilized? units)
  (>= (protoss-reaper-rush-ranged-count units)
      PROTOSS-REAPER-STAB-RANGED))

;; A Reactor can train two Reapers at once. Adding one to an early
;; three-Barracks opening should keep our defensive production active.
;; Two early Barracks with both geysers can support the same pressure
;; before a scout sees the third. Later require Reapers or three bare Barracks.
(define (protoss-early-reaper-rush-active? race frame units en-reaper-cnt
                                           [en-rax-cnt 0] [en-rax-tl-cnt 0] [en-rax-rx-cnt 0] [en-marauder-cnt 0]
                                           #:early-gas? [early-gas? #f])
  (define naked-rax (max 0 (- en-rax-cnt (+ en-rax-tl-cnt en-rax-rx-cnt))))
  (and (eq? race 'Protoss)
       (<= frame EARLY-REAPER-RUSH-MAX-FRAME)
       (or (>= en-reaper-cnt PROTOSS-REAPER-BATTERY-MIN-REAPERS)
           (and (zero? en-marauder-cnt)
                (or (>= naked-rax 3) ; pro-data: three bare Barracks
                    (and (<= frame EARLY-REAPER-PRODUCTION-FRAME)
                         (or early-gas?
                             (and (>= en-rax-cnt 3) ; pro-data: early three-Barracks production
                                  (positive? en-rax-rx-cnt)))
                         (zero? en-rax-tl-cnt)))))
       (not (protoss-reaper-rush-stabilized? units))))

;; Returns #t when Protoss under active early Mass Reaper rush has < 4 standing Stalkers/Adepts
;; and must block expand graduation until defensive ranged mass stabilizes.
(define (protoss-reaper-rush-expand-blocked? race frame units en-reaper-cnt
                                             [en-rax-cnt 0] [en-rax-tl-cnt 0] [en-rax-rx-cnt 0] [en-marauder-cnt 0]
                                             #:early-gas? [early-gas? #f])
  (and (protoss-early-reaper-rush-active? race frame units en-reaper-cnt
                                          en-rax-cnt en-rax-tl-cnt en-rax-rx-cnt en-marauder-cnt
                                          #:early-gas? early-gas?)
       (< (protoss-reaper-rush-ranged-count units) PROTOSS-REAPER-EXPAND-MIN-RANGED)))

;; Tech/support symbols suppressed while `protoss-early-reaper-rush-active?` is #t:
;; blocks Observer, Robotics Facility, Twilight Council, upgrades, and unprompted Stargate tech
;; so all minerals/gas fund Stalkers, Main Shield Battery, and Gateways #2/#3.
(define (protoss-reaper-rush-suppressed-sym? sym
                                             #:enemy-confirmed-air? [enemy-confirmed-air? #f]
                                             #:enemy-confirmed-cloak? [enemy-confirmed-cloak? #f])
  (not (not (or (and (not enemy-confirmed-cloak?)
                     (memq sym '(observer robotics-facility)))
                (memq sym '(twilight-council blink charge resonating-glaives
                            immortal warp-prism robotics-bay colossus disruptor
                            templar-archive dark-shrine forge))
                (and (not enemy-confirmed-air?)
                     (memq sym '(stargate fleet-beacon void-ray phoenix oracle tempest carrier)))))))

;; Active midgame opponent drop / air-harass / cloak capability detector.
;; Strictly #f when opponent shows zero drop/air/cloak harass pressure (negative control),
;; and immune to a single unarmed army-micro Warp Prism (preserving w26-c2).
(define (enemy-active-drop-or-air-harass-threat?
         #:medivacs [medivacs 0]
         #:banshees [banshees 0]
         #:widow-mines [widow-mines 0]
         #:oracles [oracles 0]
         #:mutalisks [mutalisks 0]
         #:warp-prisms [warp-prisms 0]
         #:warp-prisms-phasing [warp-prisms-phasing 0]
         #:warp-prism-drop-pressure? [warp-prism-drop-pressure? #f]
         #:dark-templars [dark-templars 0]
         #:liberators [liberators 0]
         #:battlecruisers [battlecruisers 0]
         #:cloak-or-air-tech-bldgs [cloak-or-air-tech-bldgs 0]
         #:cloaked-or-burrowed-vis? [cloaked-or-burrowed-vis? #f])
  (or (>= medivacs 2) ; sc2-constant: >= 2 enemy Medivacs signals multi-base drop harass capability
      (>= banshees 2) ; sc2-constant: >= 2 enemy Banshees signals air/cloak mineral-line harass
      (>= widow-mines 4) ; sc2-constant: >= 4 enemy Widow Mines signals mineral-line mine-drop threat
      (>= oracles 1) ; physics: >= 1 enemy Oracle threatens mineral lines
      (>= mutalisks 1) ; physics: >= 1 enemy Mutalisk threatens mineral lines
      (>= warp-prisms 2) ; sc2-constant: >= 2 enemy Warp Prisms signals multi-prong drop harass
      (>= warp-prisms-phasing 1) ; physics: >= 1 phasing Warp Prism confirms active warp-in drop
      (and (>= warp-prisms 1) warp-prism-drop-pressure?) ; physics: Warp Prism + active home drop/worker-loss pressure
      (>= dark-templars 1) ; physics: >= 1 enemy Dark Templar requires per-base mineral-line detection
      (>= liberators 2) ; sc2-constant: >= 2 enemy Liberators threatens mineral lines
      (>= battlecruisers 1) ; physics: >= 1 enemy Battlecruiser threatens mineral lines via Tactical Jump
      (> cloak-or-air-tech-bldgs 0) ; physics: scouted StarportTechLab/DarkShrine/Spire/FusionCore/GhostAcademy
      (and cloaked-or-burrowed-vis? #t)))

;; Scale precautionary coverage by the number of mineral lines the current
;; workforce can staff. With no harvest report, retain coverage at ready bases.
(define (staffed-mineral-line-count ready-bases mineral-harvesters)
  (if (positive? mineral-harvesters)
      (min ready-bases
           (inexact->exact (ceiling (/ mineral-harvesters SC2-IDEAL-WORKERS-PER-MINERAL-LINE))))
      ready-bases))

;; Scales 1 mineral-line detector/AA static defense per active base based strictly on active
;; base count and mineral income headroom (zero hardcoded arbitrary base count caps).
(define (compute-per-base-anti-harass-static-target active-bases threat-active? avail-min m-rate-sec unit-min-cost
                                                    #:acute-cloak-or-banshee? [acute-cloak-or-banshee? #f])
  (cond
    [(or (not threat-active?) (<= active-bases 0)) 0]
    [else
     (define cost (max 25 unit-min-cost)) ; sc2-constant: minimum static-defense mineral cost floor
     (define headroom-ok?
       (or (and acute-cloak-or-banshee? (>= avail-min cost)) ; physics: exact mineral cost commits immediately vs active cloak/Banshee
           (>= avail-min (+ cost 75)) ; physics: >= cost + 75M preserves continuous worker/Marine liquidity
           (and (>= avail-min cost)
                (>= m-rate-sec (/ (exact->inexact cost) 10.0))))) ; physics: >= cost/10s mineral harvest rate funds 1 anchor within 10s
     (if headroom-ok? active-bases 0)]))

;; =============================================================================
;; ZvT Multi-Rax Anti-Bio Lurker Splash & Hive Ultralisk Tech-DAG Readiness
;; =============================================================================

(define ZVT-MULTI-RAX-BIO-MIN-RAX       6)    ; pro-data: >= 6 enemy Barracks confirms multi-Rax Terran Bio production
(define ZVT-BIO-HEAVY-MIN-SUP           24.0) ; sc2-constant: >= 24.0 Marine+Marauder supply confirms Bio-heavy Terran mass
(define ZVT-BIO-HEAVY-MIN-MARINES       20.0) ; pro-data: >= 20 Marines confirms Bio-heavy Terran infantry mass
(define ZVT-BIO-HEAVY-MIN-SHARE         0.45) ; physics: >= 45% enemy Bio value share confirms Bio-dominant army
(define ZVT-LURKER-UNLOCK-MIN-BASES     2)    ; pro-data: >= 2 Hatcheries sustains Lair -> HydraliskDen -> LurkerDen transition
(define ZVT-HIVE-ULTRA-UNLOCK-MIN-BASES 3)    ; pro-data: >= 3 Hatcheries sustains InfestationPit -> Hive -> UltraliskCavern

;; Returns #t when Zerg faces multi-Rax (>= 6 Barracks) or Bio-heavy Terran infantry
;; (< 50% enemy air value share) requiring a guaranteed HydraliskDen -> LurkerDen splash transition.
(define (zvt-multi-rax-bio-pressure? race enemy-race e-rax-cnt e-marine-cnt e-marauder-cnt
                                     [e-tot-val 0.0] [e-air-val 0.0])
  (and (eq? race 'Zerg)
       (or (eq? enemy-race 'Terran)
           (and (not enemy-race)
                (or (> e-rax-cnt 0) (> e-marine-cnt 0.0) (> e-marauder-cnt 0.0))))
       (let* ([mar-f (exact->inexact (max 0 e-marine-cnt))]
              [mrd-f (exact->inexact (max 0 e-marauder-cnt))]
              [bio-sup (+ mar-f (* 2.0 mrd-f))] ; sc2-constant: 1.0 sup Marine, 2.0 sup Marauder
              [bio-val (+ (* 50.0 mar-f) (* 125.0 mrd-f))] ; sc2-constant: 50M Marine, 100M+25G Marauder
              [tot-v (max (exact->inexact (max 0.0 e-tot-val)) bio-val)]
              [air-sh (if (> tot-v 0.0) (/ (exact->inexact (max 0.0 e-air-val)) tot-v) 0.0)]
              [bio-sh (if (> tot-v 0.0) (/ bio-val tot-v) 0.0)])
         (and (< air-sh 0.50) ; physics: ground/mixed Terran Bio engagement (never override air emergency)
              (or (>= e-rax-cnt ZVT-MULTI-RAX-BIO-MIN-RAX)
                  (and (>= bio-sup ZVT-BIO-HEAVY-MIN-SUP)
                       (>= mar-f ZVT-BIO-HEAVY-MIN-MARINES)
                       (>= bio-sh ZVT-BIO-HEAVY-MIN-SHARE)))))))

;; Walks the canonical Zerg tech DAG toward `lurker-den` (`lair` -> `hydralisk-den` -> `lurker-den`)
;; under confirmed multi-Rax / Bio-heavy Terran pressure, returning the next unstarted node or #f.
(define (zvt-lurker-splash-tech-next-node race enemy-race rdy tot units r-upgs p-upgs
                                          bio-pressure? r-bases workers)
  (and (eq? race 'Zerg)
       (eq? enemy-race 'Terran)
       bio-pressure?
       (>= r-bases ZVT-LURKER-UNLOCK-MIN-BASES)
       (>= workers 32) ; pro-data: >= 32 Drones sustains 2-3 base Lair -> HydraDen -> LurkerDen gas flow
       (= (count-equivalent-structures tot 'lurker-den) 0)
       (not (and (> (count-equivalent-structures rdy 'ultralisk-cavern) 0)
                 (= (count-equivalent-units units 'ultralisk) 0))) ; physics: ready UltraliskCavern trains Ultralisk #1 before starting new LurkerDen
       (let-values ([(act _chain)
                     (resolve-prereq-chain 'lurker-den rdy tot units r-upgs p-upgs)])
         (and (memq act '(spawning-pool lair hydralisk-den lurker-den))
              act))))

;; Walks the canonical Zerg tech DAG toward `ultralisk-cavern` (`lair` -> `infestation-pit` -> `hive` -> `ultralisk-cavern`)
;; under confirmed ZvT Viking+Thor+Bio Hive pressure, returning the next unstarted node or #f.
(define (zvt-hive-ultra-tech-next-node race enemy-race rdy tot units r-upgs p-upgs
                                       ultra-pivot? r-bases workers)
  (and (eq? race 'Zerg)
       (eq? enemy-race 'Terran)
       ultra-pivot?
       (>= r-bases ZVT-HIVE-ULTRA-UNLOCK-MIN-BASES)
       (>= workers 44) ; pro-data: >= 44 Drones on >= 3 bases sustains Hive -> UltraliskCavern gas flow
       (= (count-equivalent-structures tot 'ultralisk-cavern) 0)
       (let-values ([(act _chain)
                     (resolve-prereq-chain 'ultralisk-cavern rdy tot units r-upgs p-upgs)])
         (and (memq act '(spawning-pool lair infestation-pit hive ultralisk-cavern))
              act))))

;; =============================================================================
;; Declarative SC2 Tech-Graph Implication & Pro Upgrade Timing Parity Predicates
;; =============================================================================

(define (canonical-tech-dag-sym sym)
  (case sym
    [(viking viking-assault)                         'viking-fighter]
    [(siege-tank-sieged)                             'siege-tank]
    [(liberator-ag)                                  'liberator]
    [(widow-mine-burrowed)                           'widow-mine]
    [(thor-ap)                                       'thor]
    [(lurker-mp lurker-burrowed lurker-mp-burrowed)  'lurker]
    [(broodlord)                                     'brood-lord]
    [(observer-siege-mode)                           'observer]
    [(overseer-siege-mode)                           'overseer]
    [(warp-prism-phasing)                            'warp-prism]
    [(lurker-den-mp)                                 'lurker-den]
    [(robotics-support-bay)                          'robotics-bay]
    [(templar-archives)                              'templar-archive]
    [(barracks-tech-lab)                             'barracks-techlab]
    [(factory-tech-lab)                              'factory-techlab]
    [(starport-tech-lab)                             'starport-techlab]
    [else                                            sym]))

(define *tech-dag-implied-struct-cache* (make-hasheq))

;; Returns the memoized list of canonical structure symbols transitively required by `unit-or-bldg-sym`.
(define (tech-dag-implied-structures raw-sym)
  (define csym (canonical-tech-dag-sym raw-sym))
  (or (hash-ref *tech-dag-implied-struct-cache* csym #f)
      (let ()
        (define visited (make-hasheq))
        (define acc '())
        (define (walk s depth)
          (define cs (canonical-tech-dag-sym s))
          (when (and (<= depth (+ DAG-MAX-PREREQ-DEPTH 2))
                     (not (hash-ref visited cs #f)))
            (hash-set! visited cs #t)
            (define nd (lookup-sc2-tech-node cs))
            (when nd
              (when (or (memq (sc2-tech-node-kind nd) '(build expand addon))
                        (and (eq? (sc2-tech-node-kind nd) 'morph)
                             (memq cs '(orbital-command planetary-fortress lair hive greater-spire))))
                (set! acc (cons cs acc)))
              (define-values (mp _mcnt) (tech-node-morph-parent cs #f))
              (when mp (walk mp (add1 depth)))
              (define pslot (sc2-tech-node-producer-slot nd))
              (when (and (symbol? pslot) (not (memq pslot '(worker larva townhall townhall-any))))
                (walk pslot (add1 depth)))
              (for ([p (in-list (sc2-tech-node-prereqs nd))])
                (walk p (add1 depth))))))
        (walk csym 0)
        (define res (remove-duplicates (reverse acc)))
        (hash-set! *tech-dag-implied-struct-cache* csym res)
        res)))

;; Pure SC2 tech-tree check: returns #t when observing `unit-or-bldg-sym` physically implies `target-bldg-sym`.
(define (tech-dag-unit-implies-structure? unit-or-bldg-sym target-bldg-sym)
  (define ctgt (canonical-tech-dag-sym target-bldg-sym))
  (not (not (memq ctgt (tech-dag-implied-structures unit-or-bldg-sym)))))

;; Counts how many distinct buildings in `bldg-syms` are physically implied by positive unit counts in `unit-ht`.
(define (enemy-structures-implied-by-units unit-ht bldg-syms)
  (if (not (hash? unit-ht))
      0
      (for/sum ([bs (in-list bldg-syms)])
        (define cbs (canonical-tech-dag-sym bs))
        (if (for/or ([(u v) (in-hash unit-ht)]
                     #:when (and (symbol? u) (real? v) (> v 0)))
              (tech-dag-unit-implies-structure? u cbs))
            1
            0))))

(define TERRAN-DUAL-EBAY-MIN-BIO-SHARE    0.25)  ; pro-data: >= 25% Bio share pairs Weapons + Armor across dual Engineering Bays
(define TERRAN-DUAL-EBAY-MIN-WORKERS      46)    ; pro-data: >= 46 SCVs on >= 3 bases sustains parallel +1/+1 -> +2/+2 -> +3/+3
(define TERRAN-DUAL-EBAY-NEURAL-WORKERS   42)    ; governor-param: >= 42 SCVs when neural upgrade head >= 0.55 unlocks 2nd EBay early
(define TERRAN-BIO-ARMORY-ACCEL-SEC       390.0) ; pro-data: >= 6:30 (390s) + 46s Armory build -> ready by 7:16..8:00 for +2/+2
(define PROTOSS-ETL-MIN-COLOSSUS-SHARE    0.05)  ; governor-param: >= 5% Colossus comp share unlocks Extended Thermal Lance on ready Bay
(define ZERG-GLIAL-MIN-ROACHES            4)     ; pro-data: >= 4 fielded Roaches on Lair prioritizes Glial Reconstitution (< 8:00)
(define ZERG-GLIAL-MIN-SHARE              0.15)  ; pro-data: >= 15% Roach share on Lair prioritizes Glial ahead of speculative Hydra upgs
(define ZERG-HOOKS-MIN-BANES              2)     ; physics: >= 2 fielded Banelings on Lair leverages Centrifugal Hooks speed/HP
(define ZERG-HOOKS-MIN-PROD-BANES         4)     ; pro-data: >= 4 morphed Banelings confirms active Baneling usage for <= 8:30 Hooks
(define ZERG-HOOKS-MIN-SHARE              0.06)  ; governor-param: >= 6% Baneling comp share on Lair+Nest prioritizes Centrifugal Hooks
(define ZERG-ADRENAL-MIN-LINGS            6)     ; physics: >= 6 fielded Zerglings on Hive immediately gain +40% Adrenal Glands DPS
(define ZERG-ADRENAL-MIN-SHARE            0.10)  ; governor-param: >= 10% Zergling share on Hive unlocks T1-core Adrenal Glands
(define TERRAN-RAVEN-DEFAULT-CAP          1)     ; pro-data: <= 1 utility/detector Raven in non-mass-cloak games (Pro median 0.69/10m)
(define TERRAN-RAVEN-MASS-CLOAK-CAP       2)     ; physics: <= 2 detector Ravens strictly vs >= 4 confirmed cloaked Banshees/DTs/Lurkers
(define TERRAN-RAVEN-MASS-CLOAK-MIN-UNITS 4.0)   ; physics: >= 4 confirmed mobile cloaked/burrowed Banshees/DTs/Lurkers
(define ZERG-VIPER-DEFAULT-CAP            2)     ; pro-data: <= 2 simultaneous Vipers below 150 supply (Pro median 0.91/10m)
(define ZERG-VIPER-MAXOUT-CAP             3)     ; physics: <= 3 Vipers at >= 150 max-out supply vs heavy Siege Tank / Capital-Air
(define ZERG-VIPER-MAXOUT-MIN-SUPPLY      150)   ; pro-data: >= 150/200 max-out supply threshold for 3rd Viper vs heavy Tank/Capital-Air

;; Terran Bio Dual-Engineering-Bay readiness on >= 3 bases (ready or constructing) and >= 46 SCVs
;; once +1 Infantry Weapons/Armor is active or completed (or neural upgrade activation >= 0.35).
(define (terran-dual-ebay-bio-due? race bio-share r-bases t-bases workers t1-inf-active-or-done? [g-upg 0.45])
  (and (eq? race 'Terran)
       (>= (exact->inexact bio-share) TERRAN-DUAL-EBAY-MIN-BIO-SHARE)
       (or (>= r-bases 3) ; pro-data: >= 3 ready bases sustains parallel dual-EBay +1/+1 -> +2/+2
           (and (>= t-bases 3) t1-inf-active-or-done?)) ; pro-data: 3rd CC constructing + active +1 starts 25s EBay #2 on time
       (>= workers (if (and (>= (exact->inexact g-upg) 0.55) t1-inf-active-or-done?)
                       TERRAN-DUAL-EBAY-NEURAL-WORKERS
                       TERRAN-DUAL-EBAY-MIN-WORKERS))
       (or t1-inf-active-or-done?
           (>= (exact->inexact g-upg) 0.35)))) ; governor-param: >= 0.35 neural upgrade activation

;; Terran Bio Armory readiness so 46s Armory completes by 7:30..8:15 ahead of +2/+2 parallel start.
(define (terran-bio-armory-due? race bio-share rdy r-bases t-bases workers sec inf1-prog40? t1-inf-active-or-done?)
  (and (eq? race 'Terran)
       (>= (exact->inexact bio-share) TERRAN-DUAL-EBAY-MIN-BIO-SHARE)
       (> (count-equivalent-structures rdy 'factory) 0)
       (>= r-bases 2) ; pro-data: >= 2 ready bases minimum
       (or (>= r-bases 3)
           (>= t-bases 3)
           (>= (exact->inexact sec) 420.0)) ; pro-data: >= 3 bases or >= 7:00 2-base catchup unlocks Armory #1
       (>= workers TERRAN-DUAL-EBAY-MIN-WORKERS)
       (or inf1-prog40?
           (and t1-inf-active-or-done?
                (>= (exact->inexact sec) TERRAN-BIO-ARMORY-ACCEL-SEC)))))

;; Protoss immediate Extended Thermal Lance readiness across PvT / PvZ / PvP the instant Robotics Bay is ready
;; and Colossus is alive, produced, training, or in active composition.
(define (protoss-thermal-lance-immediate-due? race rdy r-upgs p-upgs
                                              live-colossi prod-colossi colossus-in-prog? colossus-share)
  (and (eq? race 'Protoss)
       (> (count-equivalent-structures rdy 'robotics-bay) 0)
       (not (upgrade-satisfied? 'extended-thermal-lance r-upgs))
       (not (upgrade-satisfied? 'extended-thermal-lance p-upgs))
       (or (>= live-colossi 1) ; physics: >= 1 live Colossus immediately gains +2 range (7 -> 9)
           (>= prod-colossi 1) ; physics: produced Colossus confirms active Robo splash branch
           (and colossus-in-prog? #t) ; physics: Colossus currently training on Robotics Facility
           (>= (exact->inexact colossus-share) PROTOSS-ETL-MIN-COLOSSUS-SHARE))))

;; Zerg Glial Reconstitution priority whenever Roach Warren + Lair are ready and Roaches are fielded/active.
(define (zerg-glial-priority-due? race rdy r-upgs p-upgs live-roaches roach-share ravager-share [proxy-rush-floor 0.0])
  (and (eq? race 'Zerg)
       (> (count-equivalent-structures rdy 'roach-warren) 0)
       (> (count-equivalent-structures rdy 'lair) 0)
       (not (upgrade-satisfied? 'glial-reconstitution r-upgs))
       (not (upgrade-satisfied? 'glial-reconstitution p-upgs))
       (or (>= live-roaches ZERG-GLIAL-MIN-ROACHES)
           (>= (exact->inexact roach-share) ZERG-GLIAL-MIN-SHARE)
           (>= (+ (exact->inexact roach-share) (exact->inexact ravager-share)) 0.22) ; governor-param: >= 22% Roach+Ravager share
           (>= (exact->inexact proxy-rush-floor) 0.78)))) ; pro-data: active Reaper/proxy rush defense

;; Zerg Centrifugal Hooks (Baneling Speed <= 8:30) priority whenever Baneling Nest + Lair are ready with Banelings in comp/field.
(define (zerg-centrifugal-hooks-priority-due? race rdy r-upgs p-upgs live-banes prod-banes bane-share)
  (and (eq? race 'Zerg)
       (> (count-equivalent-structures rdy 'baneling-nest) 0)
       (> (count-equivalent-structures rdy 'lair) 0)
       (not (upgrade-satisfied? 'centrifical-hooks r-upgs))
       (not (upgrade-satisfied? 'centrifical-hooks p-upgs))
       (or (>= live-banes ZERG-HOOKS-MIN-BANES)
           (>= prod-banes ZERG-HOOKS-MIN-PROD-BANES)
           (>= (exact->inexact bane-share) ZERG-HOOKS-MIN-SHARE))))

;; Zerg Hive Ultralisk Cavern immediate Chitinous Plating + Anabolic Synthesis promotion.
(define (zerg-hive-ultra-upgs-due? race rdy r-upgs p-upgs)
  (and (eq? race 'Zerg)
       (> (count-equivalent-structures rdy 'ultralisk-cavern) 0)
       (> (count-equivalent-structures rdy 'hive) 0)
       (or (and (not (upgrade-satisfied? 'chitinous-plating r-upgs))
                (not (upgrade-satisfied? 'chitinous-plating p-upgs)))
           (and (not (upgrade-satisfied? 'anabolic-synthesis r-upgs))
                (not (upgrade-satisfied? 'anabolic-synthesis p-upgs))))))

;; Zerg Hive Spawning Pool immediate Adrenal Glands (`zergling-attackspeed`) promotion.
(define (zerg-hive-adrenal-due? race rdy r-upgs p-upgs live-lings ling-share)
  (and (eq? race 'Zerg)
       (> (count-equivalent-structures rdy 'spawning-pool) 0)
       (> (count-equivalent-structures rdy 'hive) 0)
       (not (upgrade-satisfied? 'zergling-attackspeed r-upgs))
       (not (upgrade-satisfied? 'zergling-attackspeed p-upgs))
       (or (>= live-lings ZERG-ADRENAL-MIN-LINGS)
           (>= (exact->inexact ling-share) ZERG-ADRENAL-MIN-SHARE))))

;; Terran Raven live target cap: 1 default, 2 strictly vs >= 4 confirmed cloaked Banshees/DTs/Lurkers.
(define (terran-raven-target-cap mass-cloak-enemy-cnt)
  (if (>= (exact->inexact mass-cloak-enemy-cnt) TERRAN-RAVEN-MASS-CLOAK-MIN-UNITS)
      TERRAN-RAVEN-MASS-CLOAK-CAP
      TERRAN-RAVEN-DEFAULT-CAP))

;; Zerg Viper simultaneous live cap: <= 2 below 150 supply, <= 3 at >= 150 supply vs heavy Tank / Capital-Air.
(define (zerg-viper-target-cap supply-used heavy-tank-or-cap-air?)
  (if (and (>= (exact->inexact supply-used) (exact->inexact ZERG-VIPER-MAXOUT-MIN-SUPPLY))
           heavy-tank-or-cap-air?)
      ZERG-VIPER-MAXOUT-CAP
      ZERG-VIPER-DEFAULT-CAP))

;; -----------------------------------------------------------------------------
;; Wave 72 Pro Vespene Budget, Caster Floor & Tech Transition Predicates
;; -----------------------------------------------------------------------------

(define ZERG-RAVAGER-TECH-CAP           3)     ; pro-data: <= 3 active Ravagers once Lair/Hive tech is active or queued
(define ZERG-RAVAGER-SIEGE-LIFT-CAP     6)     ; physics: lift to 5..6 Ravagers strictly vs Sentry FF, Bunker/Cannon wall, or pre-Hive >= 3 Tanks w/ 0 Vipers/Lurkers
(define ZERG-RAVAGER-MAX-GAS-SHARE      0.18)  ; pro-data: <= 18% of Zerg unit vespene allocated to Ravager morphs on Lair/Hive tech
(define ZERG-RAVAGER-GAS-BASELINE       900.0) ; governor-param: 900G early-Lair unit gas baseline allows initial 2 Ravagers before strict 18% cumulative share
(define PROTOSS-SENTRY-GS-MIN-RANGED-SUP 12.0) ; physics: >= 12 enemy ranged Bio/Hydra supply triggers Guardian Shield (-2 ranged armor aura)
(define ZERG-MIDGAME-MUTA-MAX-ARMY-SUP  85.0)  ; pro-data: <= 85 Zerg army supply marks midgame Lair+Spire Mutalisk harass/map-control window
(define ZERG-DROPPERLORD-MIN-SEC        330.0) ; pro-data: 5:30 Lair timing opens Dropperlord multi-prong bypass vs walled P/T
(define ZERG-DROPPERLORD-MAX-SEC        570.0) ; pro-data: 5:30..9:30 pre-late-AA Dropperlord harass/drop window
(define ZERG-NYDUS-MIN-SEC              390.0) ; pro-data: >= 6:30 Lair timing unlocks Nydus Network bypass vs immobile siege/Skytoss turtle
(define ZERG-NYDUS-MAX-SEC              900.0) ; pro-data: <= 15:00 Lair Nydus bypass window before late Hive Ultralisk/BroodLord siege
(define PROTOSS-MOTHERSHIP-MIN-SUPPLY   140.0) ; pro-data: >= 140 supply late PvZ Skytoss unlocks 1 Mothership hero anchor

(define ZERG-LAIR-HIVE-TECH-SYMS
  '(lair hive hydralisk-den lurker-den spire greater-spire infestation-pit ultralisk-cavern))

;; True once Lair/Hive or any Lair/Hive gas-tech branch is active, morphing, or queued.
(define (zerg-lair-or-hive-tech-active? tot-bldgs [queued-tech-syms '()])
  (for/or ([ts (in-list ZERG-LAIR-HIVE-TECH-SYMS)])
    (or (> (count-equivalent-structures tot-bldgs ts) 0)
        (and (list? queued-tech-syms) (memq ts queued-tech-syms) #t))))

;; True ONLY when Corrosive Bile siege-break lift (5..6 Ravagers) is justified:
;; active Sentry ForceFields, Bunker/PhotonCannon/PlanetaryFortress wall, or pre-Hive >= 3 sieged Siege Tanks with 0 Vipers/Lurkers.
(define (zerg-ravager-siege-break-lift? hive-ready? live-vipers live-lurkers
                                        e-sentries e-static-wall-cnt e-sieged-tanks)
  (or (>= (exact->inexact e-sentries) 2.0)        ; physics: >= 2 Sentries cast choke Force Fields broken by Corrosive Bile
      (>= (exact->inexact e-static-wall-cnt) 2.0) ; physics: >= 2 Bunkers/Cannons/PlanetaryFortresses entrench choke wall
      (and (>= (exact->inexact e-sentries) 1.0)
           (>= (exact->inexact e-static-wall-cnt) 1.0)) ; physics: Sentry + Bunker/Cannon ramp block
      (and (not hive-ready?)
           (<= (+ live-vipers live-lurkers) 0)
           (>= (exact->inexact e-sieged-tanks) 3.0)))) ; physics: pre-Hive >= 3 sieged Tanks with 0 Vipers/Lurkers requires Corrosive Bile

;; Computes active Zerg Ravager target ceiling enforcing <= 3 & <= 18% cumulative unit gas on Lair/Hive tech,
;; preserving frontline Roach EHP in ZvZ (Pro 47.7% Roach / 2.9% Ravager at 30-54 supply), and lifting to 5..6 only under siege-break lift.
(define (zerg-ravager-target-cap enemy-race tot-bldgs queued-tech-syms
                                 hive-ready? live-roaches live-ravagers prod-ravagers
                                 total-zerg-unit-gas
                                 live-vipers live-lurkers
                                 e-sentries e-static-wall-cnt e-sieged-tanks
                                 #:immortals [e-immortals 0])
  (define tech-active? (zerg-lair-or-hive-tech-active? tot-bldgs queued-tech-syms))
  (define lift?
    (zerg-ravager-siege-break-lift? hive-ready? live-vipers live-lurkers
                                    e-sentries e-static-wall-cnt e-sieged-tanks))
  ;; pro-data: 22 ZvP games reaching 8:00 with >=3 Roaches had 63
  ;; morph starts per 413 Roaches. The upper quartile of the Ravager
  ;; fraction just after morphing was 0.37 without siege or Immortals,
  ;; 0.50 with either. Test one in three, or one in two when Bile or
  ;; removing the Armored attribute is particularly useful.
  (define group-size (max 0 (+ live-roaches live-ravagers)))
  (define (frontline-limit ceiling)
    (cond
      [(not (eq? enemy-race 'Protoss)) ceiling]
      [lift? (min ceiling (max 1 (quotient group-size 2)))] ; physics: allow a first Bile even with a single parent
      [(>= e-immortals 1) (min ceiling (quotient group-size 2))]
      [else (min ceiling (quotient group-size 3))]))
  (cond
    [lift?
     (frontline-limit
      (if (or (>= (exact->inexact e-sieged-tanks) 5.0)
              (>= (exact->inexact e-static-wall-cnt) 3.0)
              (>= (exact->inexact e-sentries) 3.0))
          ZERG-RAVAGER-SIEGE-LIFT-CAP
          5))] ; physics: 5 Ravagers for initial 3-4 Tank / 2-Sentry / 2-wall break, 6 vs heavy entrenched line
    [tech-active?
     (define eff-gas-denom (max ZERG-RAVAGER-GAS-BASELINE (exact->inexact total-zerg-unit-gas)))
     (define max-cum-by-gas
       (inexact->exact (floor (/ (* ZERG-RAVAGER-MAX-GAS-SHARE eff-gas-denom) 75.0)))) ; sc2-constant: 75G per Ravager morph
     (define prior-losses (max 0 (- prod-ravagers live-ravagers)))
     (define gas-rem-cap (max 0 (- max-cum-by-gas prior-losses)))
     (define zvz-roach-ehp-cap
       (if (eq? enemy-race 'Zerg)
           (min ZERG-RAVAGER-TECH-CAP (max 1 (quotient (max 0 (+ live-roaches live-ravagers)) 4))) ; pro-data: ZvZ keeps >= 3:1 Roach:Ravager frontline EHP ratio
           ZERG-RAVAGER-TECH-CAP))
     (frontline-limit (min ZERG-RAVAGER-TECH-CAP gas-rem-cap zvz-roach-ehp-cap))]
    [(eq? enemy-race 'Zerg)
     (min 2 (quotient (max 0 (+ live-roaches live-ravagers)) 4))] ; pro-data: pre-Lair ZvZ 30-54 sup caps Ravagers <= 2 (Pro 2.9% Ravager / 47.7% Roach)
    [else
     (frontline-limit ZERG-RAVAGER-TECH-CAP)]))

;; Guarantees >= 1..2 active Protoss Sentries vs >= 12 enemy ranged Bio/Hydra supply once core DPS squad exists.
(define (protoss-sentry-guardian-shield-target race enemy-ranged-bio-hydra-sup ally-non-caster-sup defend-rush?)
  (cond
    [(not (eq? race 'Protoss)) 0]
    [(< (exact->inexact enemy-ranged-bio-hydra-sup) PROTOSS-SENTRY-GS-MIN-RANGED-SUP) 0]
    [(< (exact->inexact ally-non-caster-sup)
        (if defend-rush? 14.0 8.0)) ; physics: require core DPS squad first (14 sup under defend-rush, 8 sup normal)
     0]
    [(and (>= (exact->inexact enemy-ranged-bio-hydra-sup) 24.0) ; pro-data: >= 24 enemy ranged Bio/Hydra supply warrants 2 Sentries
          (>= (exact->inexact ally-non-caster-sup) 24.0))       ; physics: >= 24 allied combat supply sustains 2 Sentries
     2]
    [else 1]))

;; Authorizes a 6..8 (<= 9) midgame Mutalisk harass/map-control pack in ZvT and ZvZ when Spire is ready on Lair (<= 85 army supply)
;; and enemy anti-air splash (Thor, Archon, Phoenix, >= 4 Widow Mines) is light (<= 1 Thor).
(define (zerg-midgame-muta-pack-target race enemy-race rdy tot-bldgs ally-army-sup
                                       live-mutas prod-mutas
                                       e-thors e-archons e-phoenix e-mines
                                       e-bcs e-vikings e-libs e-marines e-hydras e-mutas e-static-aa)
  (cond
    [(not (eq? race 'Zerg)) 0]
    [(not (memq enemy-race '(Terran Zerg))) 0]
    [(<= (count-equivalent-structures rdy 'spire) 0) 0]
    [(> (+ (count-equivalent-structures tot-bldgs 'hive)
           (count-equivalent-structures tot-bldgs 'greater-spire)
           (count-equivalent-structures tot-bldgs 'lurker-den))
        0) ; pro-data: retire midgame Muta pack once Lurker Den or Hive transitions start
     0]
    [(> (exact->inexact ally-army-sup) ZERG-MIDGAME-MUTA-MAX-ARMY-SUP) 0]
    [(or (> (exact->inexact e-thors) 1.0)      ; physics: >= 2 Thors Javelin splash shreds clumped Mutalisks
         (>= (exact->inexact e-archons) 1.0)   ; physics: Archon +10 Bio splash hard-counters Mutalisks
         (>= (exact->inexact e-phoenix) 2.0)   ; physics: >= 2 Phoenix kite Mutalisks out of range
         (>= (exact->inexact e-mines) 4.0)     ; physics: >= 4 Widow Mines zone Mutalisk flock with 160 AoE splash
         (>= (exact->inexact e-bcs) 1.0)       ; physics: Battlecruiser requires Corruptors rather than Mutalisks
         (>= (exact->inexact e-vikings) 6.0)   ; physics: >= 6 Vikings + ground AA saturates airspace
         (>= (exact->inexact e-libs) 4.0)      ; physics: >= 4 Liberators AA splash punishes clumped Mutalisks
         (>= (exact->inexact e-marines) 28.0)  ; physics: >= 28 Marines hitscan density saturates midgame Muta pack
         (>= (exact->inexact e-hydras) 10.0)   ; physics: >= 10 Hydralisks out-DPS midgame Mutalisk pack
         (>= (exact->inexact e-static-aa) 5.0) ; physics: >= 5 Turrets/Spores locks down mineral-line harass
         (and (eq? enemy-race 'Zerg)
              (>= (exact->inexact e-mutas) 4.0) ; physics: enemy already leads by >= 4 Mutas with < 2 own Mutas -> pivot Hydra/Corruptor
              (< live-mutas 2)))
     0]
    [(>= (max live-mutas prod-mutas) 9) 0] ; pro-data: single 6..9 Mutalisk harass/map-control pack ceiling
    [(and (<= (exact->inexact e-thors) 0.0)
          (< (exact->inexact e-mines) 2.0)
          (< (exact->inexact e-marines) 18.0)) ; pro-data: low-AA window scales up to 8-9 Mutalisk pack
     9]
    [else 6])) ; pro-data: contested light-AA (1 Thor or 2-3 Mines or 18-27 Marines) caps pack at 6 Mutalisks

;; Authorizes 1..2 Dropperlords (`overlord-transport`, LotV individual ventral-sacs morph 25M/25G) at Lair (5:30..9:30)
;; vs 2-3 base Protoss/Terran when gas flow is healthy.
(define (zerg-dropperlord-target-cnt race enemy-race rdy frame enemy-bases
                                     workers ally-army-sup avail-min avail-gas g-rate-sec
                                     prod-dropperlords bare-overlords defend-rush?)
  (define sec (/ (exact->inexact frame) SC2-FASTER-FPS))
  (cond
    [(not (eq? race 'Zerg)) 0]
    [(not (memq enemy-race '(Protoss Terran))) 0]
    [defend-rush? 0]
    [(<= (count-equivalent-structures rdy 'lair) 0) 0]
    [(> (count-equivalent-structures rdy 'hive) 0) 0] ; pro-data: Lair 5:30..8:30/9:30 timing window before Hive transition
    [(or (< sec ZERG-DROPPERLORD-MIN-SEC) (> sec ZERG-DROPPERLORD-MAX-SEC)) 0]
    [(> enemy-bases 3) 0] ; pro-data: targets 2- to 3-base walled Protoss/Terran setups
    [(< workers 38) 0] ; pro-data: >= 38 Drones ensures stable 2-3 base economy before transport morph
    [(< (exact->inexact ally-army-sup) 16.0) 0] ; physics: >= 16 army supply ensures raid payload + home defense
    [(<= bare-overlords 0) 0]
    [(not (or (>= avail-gas 125) ; governor-param: >= 125G bank comfortably funds 25G Dropperlord without pinching tech
              (and (>= avail-gas 75) (>= (exact->inexact g-rate-sec) 2.2)))) ; physics: >= 75G with >= 2.2 G/s healthy gas flow
     0]
    [(< avail-min 125) 0] ; governor-param: >= 125M mineral cushion
    [(>= prod-dropperlords 2) 0] ; pro-data: <= 2 cumulative Dropperlords per midgame window
    [(and (>= workers 48) (>= avail-gas 175) (>= (exact->inexact ally-army-sup) 28.0)) ; pro-data: 2nd Dropperlord on 3-base gas
     2]
    [else 1]))

;; Authorizes 1 Nydus Network (150M/150G) on Lair (pre-Hive) vs immobile >= 5-Tank or Skytoss/Cannon-wall turtle.
(define (zerg-nydus-network-due? race enemy-race rdy tot-bldgs frame r-bases enemy-bases workers
                                 avail-min avail-gas e-tanks e-skytoss-cap e-static-wall defend-rush?)
  (define sec (/ (exact->inexact frame) SC2-FASTER-FPS))
  (and (eq? race 'Zerg)
       (memq enemy-race '(Terran Protoss))
       (not defend-rush?)
       (> (count-equivalent-structures rdy 'lair) 0)
       (= (count-equivalent-structures rdy 'hive) 0) ; pro-data: Lair-stage siege bypass (Hive transitions gas to Viper/Ultra/BL/Seismic)
       (= (count-equivalent-structures tot-bldgs 'nydus-network) 0)
       (>= sec ZERG-NYDUS-MIN-SEC)
       (<= sec ZERG-NYDUS-MAX-SEC) ; pro-data: midgame Lair Nydus window
       (>= r-bases 3) ; pro-data: >= 3 ready bases supports 150M/150G Nydus Network investment
       (>= workers 46) ; pro-data: >= 46 Drones 3-base saturation before Nydus bypass tech
       (>= avail-min 250) ; governor-param: >= 250M covers 150M Nydus Network + 100M production cushion
       (>= avail-gas 200) ; governor-param: >= 200G covers 150G Nydus Network without locking unit gas
       (or (>= (exact->inexact e-tanks) 5.0) ; pro-data: >= 5 immobile Siege Tanks invites Nydus backdoor
           (and (eq? enemy-race 'Protoss)
                (or (>= (exact->inexact e-skytoss-cap) 3.0) ; pro-data: >= 3 Carriers/Tempests Skytoss turtle invites Nydus swarm bypass
                    (and (>= (exact->inexact e-skytoss-cap) 2.0)
                         (>= (exact->inexact e-static-wall) 2.0)) ; physics: Skytoss + >= 2 Cannons/Batteries
                    (and (<= enemy-bases 3) ; pro-data: <= 3-base entrenched Cannon turtle
                         (>= (exact->inexact e-static-wall) 4.0))))))) ; physics: >= 4 Cannons/Batteries static wall

;; Authorizes 1 Mothership (400M/400G, 8 sup on Nexus) when Fleet Beacon is ready at >= 140 supply in late PvZ Skytoss.
(define (protoss-late-skytoss-mothership-due? race enemy-race rdy supply-used
                                              live-motherships skytoss-air-cnt defend-rush?)
  (and (eq? race 'Protoss)
       (eq? enemy-race 'Zerg) ; pro-data: late PvZ Skytoss Mothership cloaking anchor (3.7% Pro PvZ vs 0.0% PvT)
       (not defend-rush?)
       (> (count-equivalent-structures rdy 'fleet-beacon) 0)
       (> (count-equivalent-structures rdy 'nexus) 0)
       (< live-motherships 1)
       (>= (exact->inexact supply-used) PROTOSS-MOTHERSHIP-MIN-SUPPLY)
       (<= (+ (inexact->exact (ceiling (exact->inexact supply-used))) 8) SC2-MAX-SUPPLY) ; sc2-constant: 8 supply cost <= 200 cap
       (>= skytoss-air-cnt 3))) ; pro-data: >= 3 Carrier/Tempest/VoidRay Skytoss air fleet before 400M/400G Mothership
