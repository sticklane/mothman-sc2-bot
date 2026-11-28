#lang racket/base

;; =============================================================================
;; `lib/perception/frame-perception.rkt`
;; Layer 1 Unified Single-Pass Frame Perception Snapshot & 4.0t Spatial Grids.
;;
;; Built ONCE per game step in a single O(N) linear pass over ally/enemy units
;; and buildings (< 0.35 ms at 200 supply) with ZERO Typed-to-Untyped contract
;; crossings, single-lookup bitmask symbol metadata (`fp-sym-meta`), and ZERO
;; per-query hash lookups in spatial hot paths.
;;
;; Consumed across:
;;   - Layer 2 (Macro / Escrow / Queen / Base-Defense): O(1) counts, partitions,
;;     cache-signature, has-home-economy-base?, ally-injured-transfuse.
;;   - Layer 3 (Operation Controller): canonical home-perimeter threat signals
;;     (14t / 26t / 38t / 40t), enemies-within-38-of-th, softest-enemy-base-hint.
;;   - Layer 4 (Micro / Spellcasters / Tanks / Transports): 4.0t fixnum-keyed
;;     spatial grids, O(1) cluster scoring, and per-frame memoized splash safety.
;;
;; Architecture Guard: Layer 1 leaf module (only `racket/base`, `racket/flonum`,
;; `racket/fixnum`, `racket/vector`). Zero cyclic `require` possible.
;; =============================================================================

(require racket/flonum
         racket/fixnum
         racket/vector)

(provide
 ;; Constants & Grid Math
 FP-GRID-CELL-SIZE
 FP-DEFAULT-SPLASH-CHECK-RADIUS
 fp-coord->cell
 fp-grid-cell-key

 ;; Core Structs
 (struct-out fp-entry)
 (struct-out spatial-grid)
 (struct-out frame-perception)

 ;; Single-Pass Snapshot Builder
 build-frame-perception

 ;; Shared Spatial Grid Queries
 fp-grid-count
 fp-grid-for-each-within
 fp-grid-query-radius
 fp-grid-count-within
 fp-grid-nearest
 fp-grid-cluster-score
 fp-best-enemy-cluster
 fp-best-enemy-cluster-values

 ;; Memoized Splash Safety
 fp-enemy-splash-safe?
 fp-enemy-splash-safe-at?

 ;; Convenience O(1) Accessors & Signals
 fp-ally-count
 fp-ally-in-prog-count
 fp-ally-total-count
 fp-enemy-count
 fp-ally-unit-by-tag
 fp-enemy-unit-by-tag
 fp-has-home-economy-base?
 fp-enemy-near-th-14?
 fp-enemy-near-th-26?
 fp-enemy-near-th-38?
 fp-enemy-near-th-40?
 fp-nearest-enemy-to-own-th-dist
 fp-ally-army-supply
 fp-ally-army-val
 fp-enemy-visible-army-val)

;; =============================================================================
;; 1. Constants & Single-Lookup Bitmask Classification / Physics Table
;; =============================================================================

(define FP-GRID-CELL-SIZE 4.0) ; physics: 4.0t bucket matches AoE splash/spell locality (3x3 covers <= 8t)
(define FP-GRID-INV-CELL-SIZE 0.25) ; physics: 1.0 / 4.0
(define FP-DEFAULT-SPLASH-CHECK-RADIUS 1.75) ; physics: Siege Tank 1.25t splash + 0.5t unit radius margin
(define FP-HOME-ECON-WORKER-RADIUS-SQ 256.0) ; physics: 16.0t mineral-line radius around own TownHall
(define FP-HOME-ECON-MIN-WORKERS 3) ; sc2-constant: >= 3 nearby workers distinguishes live econ from anchor TH
(define FP-PERIM-14-SQ 196.0) ; physics: 14.0t^2 immediate base-perimeter defense radius
(define FP-PERIM-26-SQ 676.0) ; physics: 26.0t^2 natural/inner-base defense radius
(define FP-PERIM-38-SQ 1444.0) ; physics: 38.0t^2 outer own-territory defense perimeter
(define FP-PERIM-40-SQ 1600.0) ; physics: 40.0t^2 early-warning home threat radius
(define FP-SOFTEST-BASE-DEF-RADIUS 14.0) ; physics: local defender scan radius around enemy TownHall

;; Pure fixnum spatial bucket indexing (collision-free across [-4096 .. +4095] tiles).
(define (fp-coord->cell v)
  (fl->fx (flfloor (fl* v FP-GRID-INV-CELL-SIZE))))

(define (fp-grid-cell-key gx gy)
  (fx+ (fx* (fx+ gx 1024) 2048) (fx+ gy 1024)))

;; Fixnum classification bitmask flags packed into `fp-sym-meta`.
(define FLAG-WORKER         #x0001)
(define FLAG-QUEEN          #x0002)
(define FLAG-SPELLCASTER    #x0004)
(define FLAG-DETECTOR-UNIT  #x0008)
(define FLAG-TRANSPORT      #x0010)
(define FLAG-NON-COMBAT     #x0020)
(define FLAG-AIR            #x0040)
(define FLAG-CLOAKED        #x0080)
(define FLAG-TH             #x0100)
(define FLAG-UPGRADED-TH    #x0200)
(define FLAG-GAS-BLDG       #x0400)
(define FLAG-PROD-BLDG      #x0800)
(define FLAG-TECH-BLDG      #x1000)
(define FLAG-STATIC-DEF     #x2000)
(define FLAG-DETECTOR-BLDG  #x4000)
(define FLAG-TRANSFUSE-BLDG #x8000)

(struct fp-sym-meta (canon flags sup val))

;; Canonical symbol alias normalization for raw/alt-mode SC2 unit names.
(define FP-SYM-ALIAS
  (hasheq
   'lurker-mp 'lurker
   'lurker-mp-burrowed 'lurker-burrowed
   'lurker-mp-egg 'lurker-egg
   'swarm-host-mp 'swarm-host
   'swarm-host-burrowed-mp 'swarm-host-burrowed
   'locust-mp 'locust
   'locust-mp-flying 'locust-flying
   'viking-fighter 'viking
   'viking-assault 'viking-assault
   'liberator-ag 'liberator-ag
   'thor-ap 'thor-ap
   'command-center-flying 'command-center
   'orbital-command-flying 'orbital-command
   'barracks-flying 'barracks
   'factory-flying 'factory
   'starport-flying 'starport
   'supply-depot-lowered 'supply-depot
   'nydus-worm 'nydus-canal))

;; Fallback SC2 raw unit-type-id -> canonical symbol map (used only when unit hash lacks 'type/'unit-type).
(define FP-ID->SYM
  (hasheqv
   18 'command-center 132 'orbital-command 130 'planetary-fortress
   19 'supply-depot 47 'supply-depot 20 'refinery 21 'barracks 27 'factory 28 'starport
   24 'bunker 23 'missile-turret 22 'engineering-bay 29 'armory 30 'fusion-core 26 'ghost-academy
   45 'scv 268 'mule 48 'marine 51 'marauder 49 'reaper 50 'ghost
   53 'hellion 484 'hellbat 498 'widow-mine 500 'widow-mine-burrowed 692 'cyclone
   33 'siege-tank 32 'siege-tank-sieged 52 'thor 691 'thor-ap
   34 'viking 35 'viking-assault 54 'medivac 689 'liberator 734 'liberator-ag
   56 'raven 55 'banshee 57 'battlecruiser
   59 'nexus 60 'pylon 61 'assimilator 62 'gateway 133 'warp-gate 63 'forge 72 'cybernetics-core
   66 'photon-cannon 1910 'shield-battery 65 'twilight-council 71 'robotics-facility 70 'robotics-bay
   67 'stargate 68 'fleet-beacon 64 'templar-archive 69 'dark-shrine
   84 'probe 73 'zealot 74 'stalker 77 'sentry 311 'adept 75 'high-templar 76 'dark-templar 141 'archon
   83 'immortal 4 'colossus 694 'disruptor 82 'observer 1911 'observer-siege-mode
   81 'warp-prism 136 'warp-prism-phasing
   78 'phoenix 80 'void-ray 495 'oracle 79 'carrier 85 'interceptor 496 'tempest 10 'mothership
   86 'hatchery 100 'lair 101 'hive 88 'extractor 89 'spawning-pool 90 'evolution-chamber
   97 'roach-warren 96 'baneling-nest 91 'hydralisk-den 504 'lurker-den-mp 94 'infestation-pit
   92 'spire 102 'greater-spire 93 'ultralisk-cavern 95 'nydus-network 142 'nydus-canal
   98 'spine-crawler 99 'spore-crawler
   104 'drone 151 'larva 103 'egg 106 'overlord 893 'overlord-transport 129 'overseer 1912 'overseer-siege-mode
   126 'queen 105 'zergling 9 'baneling 110 'roach 688 'ravager 107 'hydralisk
   502 'lurker 503 'lurker-burrowed 111 'infestor 127 'infestor-burrowed
   494 'swarm-host 493 'swarm-host-burrowed 489 'locust 693 'locust-flying
   108 'mutalisk 112 'corruptor 114 'brood-lord 289 'broodling 499 'viper 109 'ultralisk))

;; Build single-lookup `FP-SYM-META` table ONCE at module load time so hot-path
;; classification, supply, value, and alias resolution take ONE `hasheq` lookup!
(define FP-SYM-META
  (let ()
    (define worker-s (hasheq 'scv #t 'probe #t 'drone #t 'drone-burrowed #t 'mule #t))
    (define queen-s (hasheq 'queen #t 'queen-burrowed #t))
    (define transport-s (hasheq 'medivac #t 'warp-prism #t 'warp-prism-phasing #t 'overlord-transport #t))
    (define det-u-s (hasheq 'observer #t 'observer-siege-mode #t
                            'overseer #t 'overseer-siege-mode #t
                            'raven #t))
    (define det-b-s (hasheq 'missile-turret #t 'photon-cannon #t 'spore-crawler #t))
    (define caster-s
      (hasheq 'queen #t 'infestor #t 'infestor-burrowed #t 'viper #t 'ravager #t
              'swarm-host #t 'swarm-host-burrowed #t 'lurker #t 'lurker-burrowed #t
              'overseer #t 'overseer-siege-mode #t
              'ghost #t 'raven #t 'battlecruiser #t 'medivac #t
              'high-templar #t 'sentry #t 'oracle #t 'phoenix #t 'disruptor #t
              'mothership #t 'adept #t))
    (define non-combat-s
      (hasheq 'scv #t 'probe #t 'drone #t 'drone-burrowed #t 'mule #t
              'larva #t 'egg #t 'cocoon #t 'overlord #t 'overlord-cocoon #t
              'overseer #t 'overseer-siege-mode #t 'overseer-cocoon #t
              'observer #t 'observer-siege-mode #t
              'baneling-cocoon #t 'ravager-cocoon #t 'lurker-egg #t 'brood-lord-cocoon #t
              'transport-overlord-cocoon #t
              'changeling #t 'changeling-zealot #t 'changeling-marine #t
              'changeling-marine-shield #t 'changeling-zergling #t 'changeling-zergling-wings #t
              'creep-tumor #t 'creep-tumor-burrowed #t 'creep-tumor-queen #t
              'oracle-stasis-trap #t 'stasis-ward #t 'adept-phase-shift #t 'disruptor-phased #t
              'point-defense-drone #t))
    (define air-s
      (hasheq 'viking #t 'medivac #t 'liberator #t 'liberator-ag #t 'raven #t 'banshee #t 'battlecruiser #t
              'observer #t 'observer-siege-mode #t 'warp-prism #t 'warp-prism-phasing #t
              'phoenix #t 'void-ray #t 'oracle #t 'carrier #t 'interceptor #t 'tempest #t 'mothership #t
              'overlord #t 'overlord-transport #t 'overseer #t 'overseer-siege-mode #t
              'mutalisk #t 'corruptor #t 'brood-lord #t 'viper #t 'locust-flying #t
              'transport-overlord-cocoon #t 'brood-lord-cocoon #t 'overseer-cocoon #t
              'point-defense-drone #t))
    (define cloak-s
      (hasheq 'dark-templar #t 'observer #t 'observer-siege-mode #t
              'widow-mine-burrowed #t 'lurker-burrowed #t 'roach-burrowed #t
              'infestor-burrowed #t 'swarm-host-burrowed #t 'zergling-burrowed #t
              'baneling-burrowed #t 'hydralisk-burrowed #t 'ultralisk-burrowed #t
              'queen-burrowed #t 'drone-burrowed #t 'ravager-burrowed #t
              'creep-tumor-burrowed #t 'oracle-stasis-trap #t 'stasis-ward #t))
    (define th-s
      (hasheq 'command-center #t 'orbital-command #t 'planetary-fortress #t
              'nexus #t 'hatchery #t 'lair #t 'hive #t))
    (define upg-th-s
      (hasheq 'orbital-command #t 'planetary-fortress #t 'lair #t 'hive #t))
    (define gas-s
      (hasheq 'refinery #t 'refinery-rich #t 'assimilator #t 'assimilator-rich #t
              'extractor #t 'extractor-rich #t))
    (define prod-s
      (hasheq 'barracks #t 'factory #t 'starport #t
              'barracks-techlab #t 'barracks-reactor #t
              'factory-techlab #t 'factory-reactor #t
              'starport-techlab #t 'starport-reactor #t
              'gateway #t 'warp-gate #t 'robotics-facility #t 'stargate #t
              'hatchery #t 'lair #t 'hive #t))
    (define tech-s
      (hasheq 'engineering-bay #t 'armory #t 'ghost-academy #t 'fusion-core #t 'sensor-tower #t
              'forge #t 'cybernetics-core #t 'twilight-council #t 'robotics-bay #t
              'fleet-beacon #t 'templar-archive #t 'dark-shrine #t
              'spawning-pool #t 'evolution-chamber #t 'roach-warren #t 'baneling-nest #t
              'hydralisk-den #t 'lurker-den-mp #t 'lurker-den #t 'infestation-pit #t
              'spire #t 'greater-spire #t 'ultralisk-cavern #t 'nydus-network #t))
    (define sdef-s
      (hasheq 'bunker #t 'missile-turret #t 'planetary-fortress #t 'auto-turret #t
              'photon-cannon #t 'shield-battery #t 'spine-crawler #t 'spore-crawler #t))
    (define t-bldg-s
      (hasheq 'hatchery #t 'lair #t 'hive #t 'spine-crawler #t 'spore-crawler #t
              'nydus-canal #t 'nydus-network #t
              'spawning-pool #t 'roach-warren #t 'hydralisk-den #t 'baneling-nest #t
              'lurker-den-mp #t 'lurker-den #t 'infestation-pit #t
              'spire #t 'greater-spire #t 'ultralisk-cavern #t))
    ;; Exact SC2 LotV supply costs (sc2-constant)
    (define sup-tbl
      (hasheq
       'scv 1.0 'probe 1.0 'drone 1.0 'drone-burrowed 1.0 'mule 0.0
       'marine 1.0 'marauder 2.0 'reaper 1.0 'ghost 2.0
       'hellion 2.0 'hellbat 2.0 'widow-mine 2.0 'widow-mine-burrowed 2.0 'cyclone 3.0
       'siege-tank 3.0 'siege-tank-sieged 3.0 'thor 6.0 'thor-ap 6.0
       'viking 2.0 'viking-assault 2.0 'medivac 2.0 'liberator 3.0 'liberator-ag 3.0
       'raven 2.0 'banshee 3.0 'battlecruiser 6.0 'auto-turret 0.0
       'zealot 2.0 'stalker 2.0 'sentry 2.0 'adept 2.0 'high-templar 2.0 'dark-templar 2.0 'archon 4.0
       'immortal 4.0 'colossus 6.0 'disruptor 3.0 'observer 1.0 'observer-siege-mode 1.0
       'warp-prism 2.0 'warp-prism-phasing 2.0
       'phoenix 2.0 'void-ray 4.0 'oracle 3.0 'carrier 6.0 'interceptor 0.0 'tempest 5.0 'mothership 8.0
       'queen 2.0 'queen-burrowed 2.0 'zergling 0.5 'zergling-burrowed 0.5
       'baneling 0.5 'baneling-burrowed 0.5 'roach 2.0 'roach-burrowed 2.0
       'ravager 3.0 'ravager-burrowed 3.0 'hydralisk 2.0 'hydralisk-burrowed 2.0
       'lurker 3.0 'lurker-burrowed 3.0 'infestor 2.0 'infestor-burrowed 2.0
       'swarm-host 3.0 'swarm-host-burrowed 3.0 'locust 0.0 'locust-flying 0.0 'broodling 0.0
       'mutalisk 2.0 'corruptor 2.0 'brood-lord 4.0 'viper 3.0 'ultralisk 6.0 'ultralisk-burrowed 6.0
       'overlord 0.0 'overlord-transport 0.0 'overseer 0.0 'overseer-siege-mode 0.0
       'larva 0.0 'egg 0.0 'cocoon 0.0))
    ;; Exact SC2 LotV resource value (minerals + gas, sc2-constant)
    (define val-tbl
      (hasheq
       'scv 50.0 'probe 50.0 'drone 50.0 'drone-burrowed 50.0 'mule 50.0
       'marine 50.0 'marauder 125.0 'reaper 100.0 'ghost 275.0
       'hellion 100.0 'hellbat 100.0 'widow-mine 100.0 'widow-mine-burrowed 100.0 'cyclone 250.0
       'siege-tank 275.0 'siege-tank-sieged 275.0 'thor 500.0 'thor-ap 500.0
       'viking 225.0 'viking-assault 225.0 'medivac 200.0 'liberator 300.0 'liberator-ag 300.0
       'raven 300.0 'banshee 250.0 'battlecruiser 700.0 'auto-turret 100.0
       'zealot 100.0 'stalker 175.0 'sentry 150.0 'adept 125.0 'high-templar 200.0 'dark-templar 250.0 'archon 400.0
       'immortal 375.0 'colossus 500.0 'disruptor 300.0 'observer 100.0 'observer-siege-mode 100.0
       'warp-prism 250.0 'warp-prism-phasing 250.0
       'phoenix 250.0 'void-ray 400.0 'oracle 300.0 'carrier 600.0 'interceptor 15.0 'tempest 425.0 'mothership 800.0
       'queen 150.0 'queen-burrowed 150.0 'zergling 25.0 'zergling-burrowed 25.0
       'baneling 75.0 'baneling-burrowed 75.0 'roach 100.0 'roach-burrowed 100.0
       'ravager 200.0 'ravager-burrowed 200.0 'hydralisk 150.0 'hydralisk-burrowed 150.0
       'lurker 300.0 'lurker-burrowed 300.0 'infestor 250.0 'infestor-burrowed 250.0
       'swarm-host 175.0 'swarm-host-burrowed 175.0 'locust 25.0 'locust-flying 25.0 'broodling 15.0
       'mutalisk 200.0 'corruptor 250.0 'brood-lord 550.0 'viper 300.0 'ultralisk 475.0 'ultralisk-burrowed 475.0
       'overlord 100.0 'overlord-transport 150.0 'overseer 200.0 'overseer-siege-mode 200.0
       'bunker 250.0 'missile-turret 100.0 'planetary-fortress 550.0
       'photon-cannon 150.0 'shield-battery 100.0
       'spine-crawler 150.0 'spore-crawler 125.0))
    (define all-syms (make-hasheq))
    (for ([tbl (in-list (list worker-s queen-s transport-s det-u-s det-b-s caster-s non-combat-s
                              air-s cloak-s th-s upg-th-s gas-s prod-s tech-s sdef-s t-bldg-s
                              sup-tbl val-tbl))])
      (for ([k (in-hash-keys tbl)])
        (hash-set! all-syms k #t)))
    (for ([k (in-list '(supply-depot pylon creep-tumor-burrowed nydus-canal))])
      (hash-set! all-syms k #t))
    (define out (make-hasheq))
    (define (build-meta canon)
      (define fl
        (fxior (if (hash-ref worker-s canon #f) FLAG-WORKER 0)
               (if (hash-ref queen-s canon #f) FLAG-QUEEN 0)
               (if (hash-ref caster-s canon #f) FLAG-SPELLCASTER 0)
               (if (hash-ref det-u-s canon #f) FLAG-DETECTOR-UNIT 0)
               (if (hash-ref transport-s canon #f) FLAG-TRANSPORT 0)
               (if (hash-ref non-combat-s canon #f) FLAG-NON-COMBAT 0)
               (if (hash-ref air-s canon #f) FLAG-AIR 0)
               (if (hash-ref cloak-s canon #f) FLAG-CLOAKED 0)
               (if (hash-ref th-s canon #f) FLAG-TH 0)
               (if (hash-ref upg-th-s canon #f) FLAG-UPGRADED-TH 0)
               (if (hash-ref gas-s canon #f) FLAG-GAS-BLDG 0)
               (if (hash-ref prod-s canon #f) FLAG-PROD-BLDG 0)
               (if (hash-ref tech-s canon #f) FLAG-TECH-BLDG 0)
               (if (hash-ref sdef-s canon #f) FLAG-STATIC-DEF 0)
               (if (hash-ref det-b-s canon #f) FLAG-DETECTOR-BLDG 0)
               (if (hash-ref t-bldg-s canon #f) FLAG-TRANSFUSE-BLDG 0)))
      (fp-sym-meta canon fl
                   (hash-ref sup-tbl canon #f)
                   (hash-ref val-tbl canon #f)))
    (for ([sym (in-hash-keys all-syms)])
      (hash-set! out sym (build-meta sym)))
    (for ([(alias canon) (in-hash FP-SYM-ALIAS)])
      (hash-set! out alias (or (hash-ref out canon #f) (build-meta canon))))
    out))

(define DEFAULT-UNIT-META (fp-sym-meta 'unknown 0 #f #f))

;; =============================================================================
;; 2. Core Data Structs
;; =============================================================================

;; Packed spatial entry: eliminates hash lookups inside spatial queries.
(struct fp-entry
  (tag x y val sup air? bldg? sym unit)
  #:transparent)

;; 4.0t fixnum-keyed spatial grid with parallel flat vector for large-radius fallback.
(struct spatial-grid
  (cell-size inv-cell-size cells entries count)
  #:transparent)

;; Unified Layer 1 per-frame perception snapshot.
(struct frame-perception
  (;; Frame & economy metadata
   frame
   race
   minerals
   vespene
   supply-used
   supply-cap
   skip-build-order?
   ;; Pre-classified ally unit partitions
   ally-combat-units
   ally-ground-combat
   ally-air-combat
   ally-workers
   ally-queens
   ally-spellcasters
   ally-detectors
   ally-transports
   ally-injured-transfuse
   ;; Pre-classified ally building partitions
   ally-ths
   ally-completed-ths
   ally-gas-bldgs
   ally-prod-bldgs
   ally-tech-bldgs
   ally-static-def
   ;; Pre-classified enemy partitions
   enemy-combat-units
   enemy-ground-combat
   enemy-air-combat
   enemy-workers
   enemy-detectors
   enemy-cloaked-or-burrowed
   enemy-ths
   ;; Exact O(1) counts & tag maps
   ally-counts
   ally-in-prog-counts
   ally-total-counts
   enemy-counts
   ally-by-tag
   enemy-by-tag
   ;; Aggregate army & macro signals
   ally-army-supply
   ally-army-val
   enemy-visible-army-val
   has-home-economy-base?
   cache-signature
   ;; Pre-indexed 4.0t fixnum spatial grids
   ally-ground-grid
   ally-all-grid
   enemy-ground-grid
   enemy-all-grid
   ;; Canonical home-perimeter & threat signals
   enemy-near-th-14?
   enemy-near-th-26?
   enemy-near-th-38?
   enemy-near-th-40?
   enemies-within-38-of-th
   nearest-enemy-to-own-th-dist
   softest-enemy-base-hint
   ;; Per-frame lazy splash-safety memo table (`(enemy-tag, r-centi) -> Boolean`)
   splash-safe-cache)
  #:transparent)

;; =============================================================================
;; 3. Low-Allocation Unit Hash Extractors (Hot-Path Helpers)
;; =============================================================================

(define (fast-fl v default)
  (cond
    [(flonum? v) (if (and (fl> v -inf.0) (fl< v +inf.0)) v default)]
    [(real? v)
     (define f (exact->inexact v))
     (if (and (fl> f -inf.0) (fl< f +inf.0)) f default)]
    [else default]))

(define (fast-int v default)
  (cond
    [(fixnum? v) v]
    [(exact-integer? v) v]
    [(real? v) (inexact->exact (truncate v))]
    [else default]))

(define (extract-tag u)
  (define t (hash-ref u 'tag #f))
  (if (fixnum? t)
      t
      (let ([t2 (or t (hash-ref u 'id 0))])
        (fast-int t2 0))))

(define (extract-meta u)
  (define raw (hash-ref u 'type #f))
  (cond
    [(symbol? raw)
     (or (hash-ref FP-SYM-META raw #f) (fp-sym-meta raw 0 #f #f))]
    [else
     (define raw2 (or (hash-ref u 'unit-type #f)
                      (hash-ref u 'unit_type #f)
                      (hash-ref u 'unit-type-id #f)))
     (cond
       [(symbol? raw2) (or (hash-ref FP-SYM-META raw2 #f) (fp-sym-meta raw2 0 #f #f))]
       [(exact-integer? raw2)
        (define sym (hash-ref FP-ID->SYM raw2 'unknown))
        (or (hash-ref FP-SYM-META sym #f) (fp-sym-meta sym 0 #f #f))]
       [else DEFAULT-UNIT-META])]))

;; Returns hp flonum (`-1.0` if absent -> synthetic hash treated alive).
(define (extract-hp-raw u)
  (define v (hash-ref u 'hp #f))
  (cond
    [(flonum? v) v]
    [v (fast-fl v 0.0)]
    [else
     (define v2 (hash-ref u 'health #f))
     (if v2 (fast-fl v2 0.0) -1.0)]))

(define (extract-max-hp u)
  (define v (hash-ref u 'max-hp #f))
  (cond
    [(flonum? v) v]
    [v (fast-fl v 0.0)]
    [else
     (define v2 (or (hash-ref u 'hp-max #f) (hash-ref u 'health-max #f)))
     (if v2 (fast-fl v2 0.0) 0.0)]))

(define (extract-shield u)
  (define v (hash-ref u 'shield #f))
  (cond
    [(flonum? v) v]
    [v (fast-fl v 0.0)]
    [else
     (define v2 (hash-ref u 'shields #f))
     (if v2 (fast-fl v2 0.0) 0.0)]))

(define (unit-completed-fast? u)
  (define bp (hash-ref u 'build-progress #f))
  (cond
    [(flonum? bp) (fl>= bp 0.999)]
    [bp (fl>= (fast-fl bp 1.0) 0.999)]
    [(eq? (hash-ref u 'is-completed #t) #f) #f]
    [else
     (define bp2 (hash-ref u 'build_progress #f))
     (if bp2 (fl>= (fast-fl bp2 1.0) 0.999) #t)]))

(define (unit-cloaked-extra? u)
  (or (eq? (hash-ref u 'cloaked #f) #t)
      (eq? (hash-ref u 'burrowed #f) #t)
      (eq? (hash-ref u 'is-cloaked #f) #t)
      (eq? (hash-ref u 'is-burrowed #f) #t)
      (let ([cs (or (hash-ref u 'cloak #f) (hash-ref u 'cloak-state #f))])
        (and (exact-integer? cs) (or (= cs 1) (= cs 2) (= cs 4))))))

(define (hash-inc! ht k)
  (hash-set! ht k (fx+ (hash-ref ht k 0) 1)))

(define (grid-insert! cells x y entry)
  (define k (fx+ (fx* (fx+ (fl->fx (flfloor (fl* x FP-GRID-INV-CELL-SIZE))) 1024) 2048)
                 (fx+ (fl->fx (flfloor (fl* y FP-GRID-INV-CELL-SIZE))) 1024)))
  (hash-set! cells k (cons entry (hash-ref cells k '()))))

(define (finalize-grid cells rev-entries)
  (define vec (list->vector (reverse rev-entries)))
  (spatial-grid FP-GRID-CELL-SIZE FP-GRID-INV-CELL-SIZE cells vec (vector-length vec)))

;; =============================================================================
;; 4. Shared Spatial Grid Query Primitives
;; =============================================================================

(define (fp-grid-count grid)
  (spatial-grid-count grid))

;; Calls `(proc entry d2)` for every entry within `<= radius` of `(x, y)` (zero list allocation).
(define (fp-grid-for-each-within grid x y radius proc #:include-bldgs? [include-bldgs? #t])
  (define cnt (spatial-grid-count grid))
  (when (fx> cnt 0)
    (define fx0 (if (flonum? x) x (fast-fl x 0.0)))
    (define fy0 (if (flonum? y) y (fast-fl y 0.0)))
    (define fr  (flmax 0.0 (if (flonum? radius) radius (fast-fl radius 0.0))))
    (define r2  (fl* fr fr))
    (define gx0 (fl->fx (flfloor (fl* (fl- fx0 fr) FP-GRID-INV-CELL-SIZE))))
    (define gx1 (fl->fx (flfloor (fl* (fl+ fx0 fr) FP-GRID-INV-CELL-SIZE))))
    (define gy0 (fl->fx (flfloor (fl* (fl- fy0 fr) FP-GRID-INV-CELL-SIZE))))
    (define gy1 (fl->fx (flfloor (fl* (fl+ fy0 fr) FP-GRID-INV-CELL-SIZE))))
    (define ncells (fx* (fx+ (fx- gx1 gx0) 1) (fx+ (fx- gy1 gy0) 1)))
    (cond
      [(fx<= ncells (fxmax 16 (fxquotient cnt 2)))
       (define cells (spatial-grid-cells grid))
       (let loop-x ([gx gx0])
         (when (fx<= gx gx1)
           (define base-k (fx* (fx+ gx 1024) 2048))
           (let loop-y ([gy gy0])
             (when (fx<= gy gy1)
               (define bucket (hash-ref cells (fx+ base-k (fx+ gy 1024)) '()))
               (let loop-b ([bs bucket])
                 (when (pair? bs)
                   (define e (car bs))
                   (when (or include-bldgs? (not (fp-entry-bldg? e)))
                     (define dx (fl- (fp-entry-x e) fx0))
                     (define dy (fl- (fp-entry-y e) fy0))
                     (define d2 (fl+ (fl* dx dx) (fl* dy dy)))
                     (when (fl<= d2 r2)
                       (proc e d2)))
                   (loop-b (cdr bs))))
               (loop-y (fx+ gy 1))))
           (loop-x (fx+ gx 1))))]
      [else
       (define entries (spatial-grid-entries grid))
       (let loop-v ([i 0])
         (when (fx< i cnt)
           (define e (vector-ref entries i))
           (when (or include-bldgs? (not (fp-entry-bldg? e)))
             (define dx (fl- (fp-entry-x e) fx0))
             (define dy (fl- (fp-entry-y e) fy0))
             (define d2 (fl+ (fl* dx dx) (fl* dy dy)))
             (when (fl<= d2 r2)
               (proc e d2)))
           (loop-v (fx+ i 1))))])))

(define (fp-grid-query-radius grid x y radius #:include-bldgs? [include-bldgs? #t])
  (define acc '())
  (fp-grid-for-each-within
   grid x y radius
   (lambda (e _d2) (set! acc (cons e acc)))
   #:include-bldgs? include-bldgs?)
  acc)

(define (fp-grid-count-within grid x y radius #:include-bldgs? [include-bldgs? #t] #:pred [pred #f])
  (define n 0)
  (fp-grid-for-each-within
   grid x y radius
   (lambda (e _d2)
     (when (or (not pred) (pred e))
       (set! n (fx+ n 1))))
   #:include-bldgs? include-bldgs?)
  n)

(define (fp-grid-nearest grid x y max-radius #:include-bldgs? [include-bldgs? #t] #:pred [pred #f])
  (define best #f)
  (define best-d2 +inf.0)
  (fp-grid-for-each-within
   grid x y max-radius
   (lambda (e d2)
     (when (and (fl< d2 best-d2)
                (or (not pred) (pred e)))
       (set! best e)
       (set! best-d2 d2)))
   #:include-bldgs? include-bldgs?)
  best)

;; Value/supply/count density around `(x, y)` within `radius` (replaces O(Casters * E^2) cluster loops).
(define (fp-grid-cluster-score grid x y radius #:mode [mode 'value] #:include-bldgs? [include-bldgs? #f])
  (define total 0.0)
  (fp-grid-for-each-within
   grid x y radius
   (lambda (e _d2)
     (set! total
           (fl+ total
                (cond
                  [(eq? mode 'value)  (fp-entry-val e)]
                  [(eq? mode 'supply) (fp-entry-sup e)]
                  [else               1.0]))))
   #:include-bldgs? include-bldgs?)
  total)

;; Finds highest-scoring enemy cluster center within `cast-range` of `(caster-x, caster-y)`.
;; Returns `(values best-x best-y best-score best-tag)` with `best-tag = 0` if none >= `min-score`.
(define (fp-best-enemy-cluster-values fp caster-x caster-y cast-range aoe-radius
                                      #:ground-only? [ground-only? #f]
                                      #:mode [mode 'value]
                                      #:min-score [min-score 0.0])
  (define grid (if ground-only?
                   (frame-perception-enemy-ground-grid fp)
                   (frame-perception-enemy-all-grid fp)))
  (define min-sc (fast-fl min-score 0.0))
  (define best-x 0.0)
  (define best-y 0.0)
  (define best-sc -1.0)
  (define best-tag 0)
  (fp-grid-for-each-within
   grid caster-x caster-y cast-range
   (lambda (cand _d2)
     (define cx (fp-entry-x cand))
     (define cy (fp-entry-y cand))
     (define sc (fp-grid-cluster-score grid cx cy aoe-radius #:mode mode #:include-bldgs? #f))
     (when (and (fl>= sc min-sc) (fl> sc best-sc))
       (set! best-sc sc)
       (set! best-x cx)
       (set! best-y cy)
       (set! best-tag (fp-entry-tag cand))))
   #:include-bldgs? #f)
  (if (> best-tag 0)
      (values best-x best-y best-sc best-tag)
      (values 0.0 0.0 0.0 0)))

(define (fp-best-enemy-cluster fp caster-x caster-y cast-range aoe-radius
                               #:ground-only? [ground-only? #f]
                               #:mode [mode 'value]
                               #:min-score [min-score 0.0])
  (define-values (bx by bsc btag)
    (fp-best-enemy-cluster-values fp caster-x caster-y cast-range aoe-radius
                                  #:ground-only? ground-only?
                                  #:mode mode
                                  #:min-score min-score))
  (and (> btag 0) (vector bx by bsc btag)))

;; =============================================================================
;; 5. Per-Frame Memoized Splash Safety (`fp-enemy-splash-safe?`)
;; =============================================================================

(define (compute-splash-safe-at fp tx ty splash-r exclude-ally-tag)
  (define a-grid (frame-perception-ally-ground-grid fp))
  (define friendly-sup 0.0)
  (fp-grid-for-each-within
   a-grid tx ty splash-r
   (lambda (ae _d2)
     (unless (and (> exclude-ally-tag 0) (= (fp-entry-tag ae) exclude-ally-tag))
       (set! friendly-sup (fl+ friendly-sup (fp-entry-sup ae)))))
   #:include-bldgs? #f)
  (cond
    [(fl<= friendly-sup 0.0) #t]
    [else
     (define e-grid (frame-perception-enemy-ground-grid fp))
     (define enemy-sup 0.0)
     (fp-grid-for-each-within
      e-grid tx ty splash-r
      (lambda (ee _d2)
        (set! enemy-sup (fl+ enemy-sup (fp-entry-sup ee))))
      #:include-bldgs? #f)
     (not (fl> friendly-sup enemy-sup))]))

(define (fp-enemy-splash-safe-at? fp x y
                                  #:splash-radius [splash-r FP-DEFAULT-SPLASH-CHECK-RADIUS]
                                  #:exclude-ally-tag [exclude-ally-tag 0])
  (compute-splash-safe-at fp
                          (fast-fl x 0.0)
                          (fast-fl y 0.0)
                          (fast-fl splash-r FP-DEFAULT-SPLASH-CHECK-RADIUS)
                          (fast-int exclude-ally-tag 0)))

;; Evaluates Tank/AoE friendly-fire safety ONCE per enemy tag (memoized per frame in `hasheqv`).
;; Even when `exclude-ally-tag > 0` is supplied, hits the O(1) shared memo cache whenever the
;; firing unit lies outside `splash-r` of the target (always true for Siege Tanks: min range 2.0t > 1.75t).
(define (fp-enemy-splash-safe? fp enemy-tag
                               #:splash-radius [splash-r FP-DEFAULT-SPLASH-CHECK-RADIUS]
                               #:exclude-ally-tag [exclude-ally-tag 0])
  (define etag (if (exact-integer? enemy-tag) enemy-tag (fast-int enemy-tag 0)))
  (define sr (if (flonum? splash-r) splash-r (fast-fl splash-r FP-DEFAULT-SPLASH-CHECK-RADIUS)))
  (define excl (if (exact-integer? exclude-ally-tag) exclude-ally-tag (fast-int exclude-ally-tag 0)))
  (define r-centi
    (if (fl= sr FP-DEFAULT-SPLASH-CHECK-RADIUS)
        175
        (fxand (fl->fx (flround (fl* sr 100.0))) 1023)))
  (define ckey (+ (* etag 1024) r-centi))
  (define cache (frame-perception-splash-safe-cache fp))
  (define hit (hash-ref cache ckey 'miss))
  (cond
    ;; Monotonicity fast-path: if splash is already safe including ALL friendlies (#t),
    ;; excluding any single firing ally can only reduce friendly-sup -> guaranteed #t in 1 lookup!
    [(eq? hit #t) #t]
    [(and (eq? hit #f) (<= excl 0)) #f]
    [else
     (define eu (and (> etag 0) (hash-ref (frame-perception-enemy-by-tag fp) etag #f)))
     (cond
       [(not eu) #t]
       [else
        (define rx (hash-ref eu 'x 0.0))
        (define ry (hash-ref eu 'y 0.0))
        (define ex (if (flonum? rx) rx (fast-fl rx 0.0)))
        (define ey (if (flonum? ry) ry (fast-fl ry 0.0)))
        (define base-safe?
          (if (eq? hit 'miss)
              (let ([s (compute-splash-safe-at fp ex ey sr 0)])
                (hash-set! cache ckey s)
                s)
              hit))
        (cond
          [base-safe? #t]
          [(<= excl 0) #f]
          [else
           (define au (hash-ref (frame-perception-ally-by-tag fp) excl #f))
           (if (and au
                    (let* ([ax0 (hash-ref au 'x 0.0)]
                           [ay0 (hash-ref au 'y 0.0)]
                           [dx (fl- (if (flonum? ax0) ax0 (fast-fl ax0 0.0)) ex)]
                           [dy (fl- (if (flonum? ay0) ay0 (fast-fl ay0 0.0)) ey)])
                      (fl<= (fl+ (fl* dx dx) (fl* dy dy)) (fl* sr sr))))
               (compute-splash-safe-at fp ex ey sr excl)
               #f)])])]))

;; =============================================================================
;; 6. Single-Pass O(N) Frame Perception Builder
;; =============================================================================

(define (build-frame-perception frame ally-units ally-bldgs enemy-units enemy-bldgs
                                #:minerals [minerals 0]
                                #:vespene [vespene 0]
                                #:supply-used [supply-used 0.0]
                                #:supply-cap [supply-cap 0.0]
                                #:race [race 'unknown]
                                #:skip-build-order? [skip-build-order? #f])
  (define fr (fast-int frame 0))
  (define cur-min (fast-int minerals 0))
  (define cur-gas (fast-int vespene 0))
  (define sup-used (fast-fl supply-used 0.0))
  (define sup-cap (fast-fl supply-cap 0.0))

  ;; Exact O(1) count tables & tag maps
  (define ally-counts (make-hasheq))
  (define ally-in-prog-counts (make-hasheq))
  (define ally-total-counts (make-hasheq))
  (define enemy-counts (make-hasheq))
  (define ally-by-tag (make-hasheqv))
  (define enemy-by-tag (make-hasheqv))

  ;; Pre-indexed 4.0t spatial grid builders
  (define ally-ground-cells (make-hasheqv))
  (define ally-ground-rev '())
  (define ally-all-cells (make-hasheqv))
  (define ally-all-rev '())
  (define enemy-ground-cells (make-hasheqv))
  (define enemy-ground-rev '())
  (define enemy-all-cells (make-hasheqv))
  (define enemy-all-rev '())

  ;; Partition accumulators (reversed once at finalize)
  (define ally-combat-rev '())
  (define ally-ground-combat-rev '())
  (define ally-air-combat-rev '())
  (define ally-workers-rev '())
  (define ally-queens-rev '())
  (define ally-spellcasters-rev '())
  (define ally-detectors-rev '())
  (define ally-transports-rev '())
  (define ally-injured-transfuse-rev '())

  (define ally-ths-rev '())
  (define ally-completed-ths-rev '())
  (define ally-gas-bldgs-rev '())
  (define ally-prod-bldgs-rev '())
  (define ally-tech-bldgs-rev '())
  (define ally-static-def-rev '())
  (define ally-upgraded-th? #f)
  (define ally-bldg-alive-cnt 0)

  (define enemy-combat-rev '())
  (define enemy-ground-combat-rev '())
  (define enemy-air-combat-rev '())
  (define enemy-workers-rev '())
  (define enemy-detectors-rev '())
  (define enemy-cloaked-rev '())
  (define enemy-ths-rev '())
  (define enemy-bldg-alive-cnt 0)

  (define ally-army-supply 0.0)
  (define ally-army-val 0.0)
  (define enemy-visible-army-val 0.0)

  ;; ---------------------------------------------------------------------------
  ;; Pass 1a: Ally Units (single linear pass, single meta lookup per unit)
  ;; ---------------------------------------------------------------------------
  (let loop-au ([us ally-units])
    (when (pair? us)
      (define u (car us))
      (when (hash? u)
        (define hp (extract-hp-raw u))
        (when (or (fl> hp 0.0) (fl< hp 0.0) (fl> (extract-shield u) 0.0))
          (define tag (extract-tag u))
          (define meta (extract-meta u))
          (define sym (fp-sym-meta-canon meta))
          (define fl (fp-sym-meta-flags meta))
          (define done? (unit-completed-fast? u))
          (define rx (hash-ref u 'x 0.0))
          (define ry (hash-ref u 'y 0.0))
          (define x (if (flonum? rx) rx (fast-fl rx 0.0)))
          (define y (if (flonum? ry) ry (fast-fl ry 0.0)))
          (define air? (or (fx> (fxand fl FLAG-AIR) 0)
                           (eq? (hash-ref u 'flying? #f) #t)
                           (eq? (hash-ref u 'is-flying #f) #t)))
          (define sup (or (fp-sym-meta-sup meta) (fast-fl (hash-ref u 'supply 1.0) 1.0)))
          (define val (or (fp-sym-meta-val meta) (fast-fl (hash-ref u 'value 50.0) 50.0)))
          (when (> tag 0)
            (hash-set! ally-by-tag tag u))
          (hash-inc! ally-total-counts sym)
          (if done?
              (hash-inc! ally-counts sym)
              (hash-inc! ally-in-prog-counts sym))
          (define entry (fp-entry tag x y val sup air? #f sym u))
          (grid-insert! ally-all-cells x y entry)
          (set! ally-all-rev (cons entry ally-all-rev))
          (unless air?
            (grid-insert! ally-ground-cells x y entry)
            (set! ally-ground-rev (cons entry ally-ground-rev)))
          (define is-worker? (fx> (fxand fl FLAG-WORKER) 0))
          (when is-worker?
            (set! ally-workers-rev (cons u ally-workers-rev)))
          (when (fx> (fxand fl FLAG-QUEEN) 0)
            (set! ally-queens-rev (cons u ally-queens-rev)))
          (when (fx> (fxand fl FLAG-SPELLCASTER) 0)
            (set! ally-spellcasters-rev (cons u ally-spellcasters-rev)))
          (when (and done? (fx> (fxand fl FLAG-DETECTOR-UNIT) 0))
            (set! ally-detectors-rev (cons u ally-detectors-rev)))
          (when (fx> (fxand fl FLAG-TRANSPORT) 0)
            (set! ally-transports-rev (cons u ally-transports-rev)))
          (when (and done? (fx= (fxand fl FLAG-NON-COMBAT) 0))
            (set! ally-combat-rev (cons u ally-combat-rev))
            (if air?
                (set! ally-air-combat-rev (cons u ally-air-combat-rev))
                (set! ally-ground-combat-rev (cons u ally-ground-combat-rev)))
            (set! ally-army-supply (fl+ ally-army-supply sup))
            (set! ally-army-val (fl+ ally-army-val val)))
          ;; Injured high-value / non-worker Queen Transfuse candidates
          (when (and done? (not is-worker?) (fl>= hp 0.0))
            (define mhp (extract-max-hp u))
            (when (fl>= mhp 90.0) ; physics: >= 90 max-hp (Hydra+) worth 50e Transfuse
              (define def (fl- mhp hp))
              (when (or (fl>= def 75.0) ; physics: full 75 HP immediate Transfuse value
                        (fl< hp (fl* 0.60 mhp))
                        (and (fl>= mhp 120.0) (fl>= def 50.0) (fl< hp (fl* 0.65 mhp))))
                (set! ally-injured-transfuse-rev (cons u ally-injured-transfuse-rev)))))))
      (loop-au (cdr us))))

  ;; ---------------------------------------------------------------------------
  ;; Pass 1b: Ally Buildings (single linear pass)
  ;; ---------------------------------------------------------------------------
  (let loop-ab ([bs ally-bldgs])
    (when (pair? bs)
      (define b (car bs))
      (when (hash? b)
        (define hp (extract-hp-raw b))
        (when (or (fl> hp 0.0) (fl< hp 0.0) (fl> (extract-shield b) 0.0))
          (define tag (extract-tag b))
          (define meta (extract-meta b))
          (define sym (fp-sym-meta-canon meta))
          (define fl (fp-sym-meta-flags meta))
          (define done? (unit-completed-fast? b))
          (define rx (hash-ref b 'x 0.0))
          (define ry (hash-ref b 'y 0.0))
          (define x (if (flonum? rx) rx (fast-fl rx 0.0)))
          (define y (if (flonum? ry) ry (fast-fl ry 0.0)))
          (define air? (or (fx> (fxand fl FLAG-AIR) 0)
                           (eq? (hash-ref b 'flying? #f) #t)
                           (eq? (hash-ref b 'is-flying #f) #t)))
          (define val (or (fp-sym-meta-val meta) 0.0))
          (set! ally-bldg-alive-cnt (fx+ ally-bldg-alive-cnt 1))
          (when (> tag 0)
            (hash-set! ally-by-tag tag b))
          (hash-inc! ally-total-counts sym)
          (if done?
              (hash-inc! ally-counts sym)
              (hash-inc! ally-in-prog-counts sym))
          (define entry (fp-entry tag x y val 0.0 air? #t sym b))
          (grid-insert! ally-all-cells x y entry)
          (set! ally-all-rev (cons entry ally-all-rev))
          (when (fx> (fxand fl FLAG-TH) 0)
            (set! ally-ths-rev (cons b ally-ths-rev))
            (when done?
              (set! ally-completed-ths-rev (cons b ally-completed-ths-rev)))
            (when (fx> (fxand fl FLAG-UPGRADED-TH) 0)
              (set! ally-upgraded-th? #t)))
          (when (fx> (fxand fl FLAG-GAS-BLDG) 0)
            (set! ally-gas-bldgs-rev (cons b ally-gas-bldgs-rev)))
          (when (fx> (fxand fl FLAG-PROD-BLDG) 0)
            (set! ally-prod-bldgs-rev (cons b ally-prod-bldgs-rev)))
          (when (fx> (fxand fl FLAG-TECH-BLDG) 0)
            (set! ally-tech-bldgs-rev (cons b ally-tech-bldgs-rev)))
          (when (fx> (fxand fl FLAG-STATIC-DEF) 0)
            (set! ally-static-def-rev (cons b ally-static-def-rev)))
          (when (and done? (fx> (fxand fl FLAG-DETECTOR-BLDG) 0))
            (set! ally-detectors-rev (cons b ally-detectors-rev)))
          ;; Endangered healable buildings for Queen Transfuse
          (when (and (fx> (fxand fl FLAG-TRANSFUSE-BLDG) 0) (fl>= hp 0.0))
            (define mhp (extract-max-hp b))
            (when (and (fl> mhp 0.0)
                       (fl< hp (fl* 0.65 mhp))
                       (fl>= (fl- mhp hp) 50.0)) ; physics: endangered biological structure
              (set! ally-injured-transfuse-rev (cons b ally-injured-transfuse-rev))))))
      (loop-ab (cdr bs))))

  ;; Pre-extract own TH coordinates into flat flvectors for O(1) perimeter checks during enemy pass.
  (define ally-ths (reverse ally-ths-rev))
  (define th-cnt (length ally-ths))
  (define th-xs (make-flvector th-cnt 0.0))
  (define th-ys (make-flvector th-cnt 0.0))
  (let loop-th ([ts ally-ths] [i 0])
    (when (pair? ts)
      (define th (car ts))
      (define rx (hash-ref th 'x 0.0))
      (define ry (hash-ref th 'y 0.0))
      (flvector-set! th-xs i (if (flonum? rx) rx (fast-fl rx 0.0)))
      (flvector-set! th-ys i (if (flonum? ry) ry (fast-fl ry 0.0)))
      (loop-th (cdr ts) (fx+ i 1))))

  ;; Canonical home-perimeter threat accumulators (computed in the SAME enemy pass!).
  (define near-14? #f)
  (define near-26? #f)
  (define near-38? #f)
  (define near-40? #f)
  (define within-38-rev '())
  (define min-th-d2 +inf.0)
  (define worker-near-26-cnt 0)
  (define worker-near-14? #f)
  (define worker-within-38-rev '())
  (define worker-min-th-d2 +inf.0)

  ;; ---------------------------------------------------------------------------
  ;; Pass 1c: Enemy Units (single linear pass + home-perimeter evaluation)
  ;; ---------------------------------------------------------------------------
  (let loop-eu ([us enemy-units])
    (when (pair? us)
      (define u (car us))
      (when (hash? u)
        (define hp (extract-hp-raw u))
        (when (or (fl> hp 0.0) (fl< hp 0.0) (fl> (extract-shield u) 0.0))
          (define tag (extract-tag u))
          (define meta (extract-meta u))
          (define sym (fp-sym-meta-canon meta))
          (define fl (fp-sym-meta-flags meta))
          (define rx (hash-ref u 'x 0.0))
          (define ry (hash-ref u 'y 0.0))
          (define x (if (flonum? rx) rx (fast-fl rx 0.0)))
          (define y (if (flonum? ry) ry (fast-fl ry 0.0)))
          (define air? (or (fx> (fxand fl FLAG-AIR) 0)
                           (eq? (hash-ref u 'flying? #f) #t)
                           (eq? (hash-ref u 'is-flying #f) #t)))
          (define sup (or (fp-sym-meta-sup meta) (fast-fl (hash-ref u 'supply 1.0) 1.0)))
          (define val (or (fp-sym-meta-val meta) (fast-fl (hash-ref u 'value 50.0) 50.0)))
          (when (> tag 0)
            (hash-set! enemy-by-tag tag u))
          (hash-inc! enemy-counts sym)
          (define entry (fp-entry tag x y val sup air? #f sym u))
          (grid-insert! enemy-all-cells x y entry)
          (set! enemy-all-rev (cons entry enemy-all-rev))
          (unless air?
            (grid-insert! enemy-ground-cells x y entry)
            (set! enemy-ground-rev (cons entry enemy-ground-rev)))
          (when (fx> (fxand fl FLAG-WORKER) 0)
            (set! enemy-workers-rev (cons u enemy-workers-rev))
            (when (fx> th-cnt 0)
              (define w-best-d2
                (let loop-wd ([i 0] [m +inf.0])
                  (if (fx= i th-cnt)
                      m
                      (let* ([dx (fl- x (flvector-ref th-xs i))]
                             [dy (fl- y (flvector-ref th-ys i))]
                             [d2 (fl+ (fl* dx dx) (fl* dy dy))])
                        (loop-wd (fx+ i 1) (if (fl< d2 m) d2 m))))))
              (when (fl<= w-best-d2 FP-PERIM-38-SQ)
                (set! worker-within-38-rev (cons u worker-within-38-rev))
                (when (fl< w-best-d2 worker-min-th-d2)
                  (set! worker-min-th-d2 w-best-d2))
                (when (fl<= w-best-d2 FP-PERIM-26-SQ)
                  (set! worker-near-26-cnt (fx+ worker-near-26-cnt 1))
                  (when (fl<= w-best-d2 FP-PERIM-14-SQ)
                    (set! worker-near-14? #t))))))
          (when (fx> (fxand fl FLAG-DETECTOR-UNIT) 0)
            (set! enemy-detectors-rev (cons u enemy-detectors-rev)))
          (when (or (fx> (fxand fl FLAG-CLOAKED) 0) (unit-cloaked-extra? u))
            (set! enemy-cloaked-rev (cons u enemy-cloaked-rev)))
          (when (fx= (fxand fl FLAG-NON-COMBAT) 0)
            (set! enemy-combat-rev (cons u enemy-combat-rev))
            (if air?
                (set! enemy-air-combat-rev (cons u enemy-air-combat-rev))
                (set! enemy-ground-combat-rev (cons u enemy-ground-combat-rev)))
            (set! enemy-visible-army-val (fl+ enemy-visible-army-val val))
            ;; Evaluate distance to closest own TownHall in the same pass!
            (when (fx> th-cnt 0)
              (define best-d2
                (let loop-d ([i 0] [m +inf.0])
                  (if (fx= i th-cnt)
                      m
                      (let* ([dx (fl- x (flvector-ref th-xs i))]
                             [dy (fl- y (flvector-ref th-ys i))]
                             [d2 (fl+ (fl* dx dx) (fl* dy dy))])
                        (loop-d (fx+ i 1) (if (fl< d2 m) d2 m))))))
              (when (fl< best-d2 min-th-d2)
                (set! min-th-d2 best-d2))
              (when (fl<= best-d2 FP-PERIM-40-SQ)
                (set! near-40? #t)
                (when (fl<= best-d2 FP-PERIM-38-SQ)
                  (set! near-38? #t)
                  (set! within-38-rev (cons u within-38-rev))
                  (when (fl<= best-d2 FP-PERIM-26-SQ)
                    (set! near-26? #t)
                    (when (fl<= best-d2 FP-PERIM-14-SQ)
                      (set! near-14? #t)))))))))
      (loop-eu (cdr us))))

  ;; Worker-rush TH perimeter promotion: include enemy workers in TH perimeter threat flags
  ;; and `enemies-within-38-of-th` whenever >= 5 enemy workers invade within 26.0t of any own TH
  ;; (15-Probe/SCV/Drone rush), while ignoring 1-4 scouting workers.
  (when (fx>= worker-near-26-cnt 5) ; pro-data: >= 5 enemy workers within 26t = worker rush
    (set! near-40? #t)
    (set! near-38? #t)
    (set! near-26? #t)
    (when worker-near-14?
      (set! near-14? #t))
    (when (fl< worker-min-th-d2 min-th-d2)
      (set! min-th-d2 worker-min-th-d2))
    (set! within-38-rev (append worker-within-38-rev within-38-rev)))

  ;; ---------------------------------------------------------------------------
  ;; Pass 1d: Enemy Buildings (single linear pass)
  ;; ---------------------------------------------------------------------------
  (let loop-eb ([bs enemy-bldgs])
    (when (pair? bs)
      (define b (car bs))
      (when (hash? b)
        (define hp (extract-hp-raw b))
        (when (or (fl> hp 0.0) (fl< hp 0.0) (fl> (extract-shield b) 0.0))
          (define tag (extract-tag b))
          (define meta (extract-meta b))
          (define sym (fp-sym-meta-canon meta))
          (define fl (fp-sym-meta-flags meta))
          (define rx (hash-ref b 'x 0.0))
          (define ry (hash-ref b 'y 0.0))
          (define x (if (flonum? rx) rx (fast-fl rx 0.0)))
          (define y (if (flonum? ry) ry (fast-fl ry 0.0)))
          (define air? (or (fx> (fxand fl FLAG-AIR) 0)
                           (eq? (hash-ref b 'flying? #f) #t)
                           (eq? (hash-ref b 'is-flying #f) #t)))
          (define val (or (fp-sym-meta-val meta) 0.0))
          (set! enemy-bldg-alive-cnt (fx+ enemy-bldg-alive-cnt 1))
          (when (> tag 0)
            (hash-set! enemy-by-tag tag b))
          (hash-inc! enemy-counts sym)
          (define entry (fp-entry tag x y val 0.0 air? #t sym b))
          (grid-insert! enemy-all-cells x y entry)
          (set! enemy-all-rev (cons entry enemy-all-rev))
          (when (fx> (fxand fl FLAG-TH) 0)
            (set! enemy-ths-rev (cons b enemy-ths-rev)))
          (when (and (fx> (fxand fl FLAG-DETECTOR-BLDG) 0) (unit-completed-fast? b))
            (set! enemy-detectors-rev (cons b enemy-detectors-rev)))
          ;; Nydus Worm / Nydus Canal emerging near an owned TownHall is an immediate home threat!
          (when (and (fx> th-cnt 0) (or (eq? sym 'nydus-canal) (eq? sym 'nydus-worm)))
            (define b-best-d2
              (let loop-bd ([i 0] [m +inf.0])
                (if (fx= i th-cnt)
                    m
                    (let* ([dx (fl- x (flvector-ref th-xs i))]
                           [dy (fl- y (flvector-ref th-ys i))]
                           [d2 (fl+ (fl* dx dx) (fl* dy dy))])
                      (loop-bd (fx+ i 1) (if (fl< d2 m) d2 m))))))
            (when (fl< b-best-d2 min-th-d2)
              (set! min-th-d2 b-best-d2))
            (when (fl<= b-best-d2 FP-PERIM-40-SQ)
              (set! near-40? #t)
              (when (fl<= b-best-d2 FP-PERIM-38-SQ)
                (set! near-38? #t)
                (set! within-38-rev (cons b within-38-rev))
                (when (fl<= b-best-d2 FP-PERIM-26-SQ)
                  (set! near-26? #t)
                  (when (fl<= b-best-d2 FP-PERIM-14-SQ)
                    (set! near-14? #t))))))))
      (loop-eb (cdr bs))))

  ;; Finalize grids & lists
  (define ally-ground-grid (finalize-grid ally-ground-cells ally-ground-rev))
  (define ally-all-grid (finalize-grid ally-all-cells ally-all-rev))
  (define enemy-ground-grid (finalize-grid enemy-ground-cells enemy-ground-rev))
  (define enemy-all-grid (finalize-grid enemy-all-cells enemy-all-rev))

  (define ally-workers (reverse ally-workers-rev))
  (define ally-combat-units (reverse ally-combat-rev))
  (define ally-completed-ths (reverse ally-completed-ths-rev))
  (define enemy-combat-units (reverse enemy-combat-rev))
  (define enemy-ths (reverse enemy-ths-rev))

  ;; Canonical `has-home-economy-base?`: `#f` in Arena (`--no-macro` or isolated 1-anchor-TH
  ;; with 0..2 nearby workers & 0 other buildings) and 0-TH base trades; `#t` on live macro games.
  (define has-home-econ?
    (and (not skip-build-order?)
         (fx> th-cnt 0)
         (or (fx> th-cnt 1)
             (fx> ally-bldg-alive-cnt 1)
             ally-upgraded-th?
             (let ([tx0 (flvector-ref th-xs 0)]
                   [ty0 (flvector-ref th-ys 0)])
               (let loop-w ([ws ally-workers] [near-w 0])
                 (cond
                   [(fx>= near-w FP-HOME-ECON-MIN-WORKERS) #t]
                   [(null? ws) #f]
                   [else
                    (define w (car ws))
                    (define wx (hash-ref w 'x 0.0))
                    (define wy (hash-ref w 'y 0.0))
                    (define dx (fl- (if (flonum? wx) wx (fast-fl wx 0.0)) tx0))
                    (define dy (fl- (if (flonum? wy) wy (fast-fl wy 0.0)) ty0))
                    (loop-w (cdr ws)
                            (if (fl<= (fl+ (fl* dx dx) (fl* dy dy)) FP-HOME-ECON-WORKER-RADIUS-SQ)
                                (fx+ near-w 1)
                                near-w))]))))))

  ;; Softest visible enemy base hint via O(enemy-ths) local grid scan (lowest combat+static-def value).
  (define softest-hint
    (if (null? enemy-ths)
        #f
        (let loop-et ([ets enemy-ths] [best-vec #f] [best-def +inf.0])
          (if (null? ets)
              best-vec
              (let* ([et (car ets)]
                     [rx (hash-ref et 'x 0.0)]
                     [ry (hash-ref et 'y 0.0)]
                     [ex (if (flonum? rx) rx (fast-fl rx 0.0))]
                     [ey (if (flonum? ry) ry (fast-fl ry 0.0))]
                     [etag (extract-tag et)]
                     [def-val 0.0])
                (fp-grid-for-each-within
                 enemy-all-grid ex ey FP-SOFTEST-BASE-DEF-RADIUS
                 (lambda (e _d2)
                   (define m (hash-ref FP-SYM-META (fp-entry-sym e) DEFAULT-UNIT-META))
                   (define fl (fp-sym-meta-flags m))
                   (cond
                     [(fp-entry-bldg? e)
                      (when (fx> (fxand fl FLAG-STATIC-DEF) 0)
                        (set! def-val (fl+ def-val (fp-entry-val e))))]
                     [(fx= (fxand fl FLAG-NON-COMBAT) 0)
                      (set! def-val (fl+ def-val (fp-entry-val e)))]))
                 #:include-bldgs? #t)
                (if (fl< def-val best-def)
                    (loop-et (cdr ets) (vector ex ey def-val etag) def-val)
                    (loop-et (cdr ets) best-vec best-def)))))))

  ;; Fast structural cache-signature for `mc-cv` invalidation without re-scanning lists.
  (define cache-sig
    (vector race
            (quotient cur-min 25)
            (quotient cur-gas 25)
            (fl->fx (flfloor sup-used))
            (fl->fx (flfloor sup-cap))
            (length ally-workers)
            (length ally-completed-ths)
            th-cnt
            ally-bldg-alive-cnt
            (length ally-combat-units)
            (length enemy-combat-units)
            enemy-bldg-alive-cnt
            near-38?
            ally-counts
            ally-in-prog-counts
            enemy-counts))

  (frame-perception
   fr
   race
   cur-min
   cur-gas
   sup-used
   sup-cap
   (and skip-build-order? #t)
   ally-combat-units
   (reverse ally-ground-combat-rev)
   (reverse ally-air-combat-rev)
   ally-workers
   (reverse ally-queens-rev)
   (reverse ally-spellcasters-rev)
   (reverse ally-detectors-rev)
   (reverse ally-transports-rev)
   (reverse ally-injured-transfuse-rev)
   ally-ths
   ally-completed-ths
   (reverse ally-gas-bldgs-rev)
   (reverse ally-prod-bldgs-rev)
   (reverse ally-tech-bldgs-rev)
   (reverse ally-static-def-rev)
   enemy-combat-units
   (reverse enemy-ground-combat-rev)
   (reverse enemy-air-combat-rev)
   (reverse enemy-workers-rev)
   (reverse enemy-detectors-rev)
   (reverse enemy-cloaked-rev)
   enemy-ths
   ally-counts
   ally-in-prog-counts
   ally-total-counts
   enemy-counts
   ally-by-tag
   enemy-by-tag
   ally-army-supply
   ally-army-val
   enemy-visible-army-val
   has-home-econ?
   cache-sig
   ally-ground-grid
   ally-all-grid
   enemy-ground-grid
   enemy-all-grid
   near-14?
   near-26?
   near-38?
   near-40?
   (reverse within-38-rev)
   (if (fl< min-th-d2 +inf.0) (flsqrt min-th-d2) +inf.0)
   softest-hint
   (make-hasheqv)))

;; =============================================================================
;; 7. Convenience O(1) Accessors
;; =============================================================================

(define (fp-ally-count fp sym)
  (hash-ref (frame-perception-ally-counts fp) (hash-ref FP-SYM-ALIAS sym sym) 0))

(define (fp-ally-in-prog-count fp sym)
  (hash-ref (frame-perception-ally-in-prog-counts fp) (hash-ref FP-SYM-ALIAS sym sym) 0))

(define (fp-ally-total-count fp sym)
  (hash-ref (frame-perception-ally-total-counts fp) (hash-ref FP-SYM-ALIAS sym sym) 0))

(define (fp-enemy-count fp sym)
  (hash-ref (frame-perception-enemy-counts fp) (hash-ref FP-SYM-ALIAS sym sym) 0))

(define (fp-ally-unit-by-tag fp tag)
  (hash-ref (frame-perception-ally-by-tag fp) (fast-int tag 0) #f))

(define (fp-enemy-unit-by-tag fp tag)
  (hash-ref (frame-perception-enemy-by-tag fp) (fast-int tag 0) #f))

(define (fp-has-home-economy-base? fp)
  (frame-perception-has-home-economy-base? fp))

(define (fp-enemy-near-th-14? fp)
  (frame-perception-enemy-near-th-14? fp))

(define (fp-enemy-near-th-26? fp)
  (frame-perception-enemy-near-th-26? fp))

(define (fp-enemy-near-th-38? fp)
  (frame-perception-enemy-near-th-38? fp))

(define (fp-enemy-near-th-40? fp)
  (frame-perception-enemy-near-th-40? fp))

(define (fp-nearest-enemy-to-own-th-dist fp)
  (frame-perception-nearest-enemy-to-own-th-dist fp))

(define (fp-ally-army-supply fp)
  (frame-perception-ally-army-supply fp))

(define (fp-ally-army-val fp)
  (frame-perception-ally-army-val fp))

(define (fp-enemy-visible-army-val fp)
  (frame-perception-enemy-visible-army-val fp))
