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
 (struct-out threat-summary)
 (struct-out frame-perception)
 (struct-out fp-nova)
 (struct-out fp-motion)
 disruptor-phased-fp-entry?

 ;; Single-Pass Snapshot Builder
 build-frame-perception
 fp-unit-total-hp
 fp-unit-ground-z
 fp-unit-max-total-hp
 fp-prismatic-aligned? fp-microbial-shroud? fp-graviton-beam? fp-psi-storm?
 fp-cyclone-lock-active? fp-medivac-boosted? fp-stim-active?
 FP-CYCLONE-LOCK-ON-BUFF-ID FP-CYCLONE-TETHER-BREAK-RANGE
 fp-scan-side fp-scan-radius fp-explicitly-detected?

 ;; Shared Spatial Grid Queries
 fp-grid-count
 fp-grid-for-each-within
 fp-grid-ormap-within
 fp-grid-query-radius
 fp-grid-count-within
 fp-grid-nearest
 fp-grid-cluster-score
 fp-best-enemy-cluster
 fp-best-enemy-cluster-values

 ;; High-Level SpatialGrid-Backed Tactical & Base Queries
 fp-enemy-hostile-near?
 fp-enemy-weapon-attacker-within?
 fp-combat-supply-within
 fp-active-enemy-combat-within?
 fp-pad-contested?
 fp-pad-contest-metrics
 fp-enemy-aa-within?
 fp-ally-within?
 fp-enemy-within?

 ;; Entry Flag Predicates
 fp-entry-combat?
 fp-entry-ready-ally?
 fp-entry-ready-dropoff?
 fp-rich-geyser?
 fp-entry-true-worker?
 fp-entry-anti-air?
 fp-entry-non-combat-scout?
 fp-entry-hallucination?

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
 fp-threat-summary
 fp-dying-in-progress-bldgs
 fp-ally-in-prog-bldgs
 fp-has-home-economy-base?
 fp-enemy-near-th-14?
 fp-enemy-near-th-26?
 fp-enemy-near-th-38?
 fp-enemy-near-th-40?
 fp-nearest-enemy-to-own-th-dist
 fp-ally-army-supply
 fp-ally-army-val
 fp-enemy-visible-army-val
 fp-ally-combat-centroid
 fp-ally-rich-geyser-count
 fp-base-half-depletion-horizon-sec
 fp-ally-remaining-mining-value
 fp-active-mining-defense-centroid
 fp-active-mining-frontier-anchor)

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
(define FP-PERIM-30-SQ 900.0) ; physics: 30.0t^2 forward fortification and local combat exclusion radius
(define FP-PERIM-36-SQ 1296.0) ; physics: 36.0t^2 confirmed early proxy production / cannon-rush radius
(define FP-PERIM-38-SQ 1444.0) ; physics: 38.0t^2 outer own-territory defense perimeter
(define FP-PERIM-40-SQ 1600.0) ; physics: 40.0t^2 early-warning home threat radius
(define FP-WORKER-RUSH-MAX-FRAME 4704) ; pro-data: <3:30 (4704f) early-game worker-rush horizon
(define FP-WORKER-RUSH-MAX-ENEMY-COMBAT-SUP 4.0) ; pro-data: <=4.0 local enemy combat supply pure worker-rush gate
(define FP-SOFTEST-BASE-DEF-RADIUS 14.0) ; physics: local defender scan radius around enemy TownHall
(define FP-MINERAL-LINE-RADIUS-SQ 144.0) ; physics: 12.0t^2 LotV mineral/geyser radius around TownHall
(define FP-WORKER-MINING-RADIUS-SQ 169.0) ; physics: 13.0t^2 active mineral-worker radius around TownHall
(define FP-MACRO-TH-DEDUP-RADIUS-SQ 100.0) ; physics: 10.0t^2 co-located Macro Hatchery dedup radius
(define FP-SMALL-PATCH-CAP 900.0) ; physics: LotV small mineral patch initial capacity (900M vs 1800M large)
(define FP-WORKER-MINERAL-RATE-SEC 0.94) ; physics: ~0.94 M/sec per LotV mineral worker
(define FP-MIN-HARVEST-RATE-SEC 3.5) ; physics: minimum live harvest rate floor (~4 workers)
(define FP-HALF-DEPLETE-LEAD-SEC 85.0) ; physics: 71s CC/Nexus build + 14s worker transfer
(define FP-FALLBACK-VAL-PER-WORKER 1800.0) ; physics: fallback remaining mineral value per worker (capped 16)
(define FP-DEPLETED-BASE-MIN-VAL 150.0) ; physics: < 150 remaining resource value marks mined-out base
(define FP-FRONTIER-ACTIVE-MIN-VAL 600.0) ; physics: >= 600 remaining resource value marks live frontier base
(define FP-FRONTIER-ANCHOR-STEP 7.0) ; physics: 7.0t forward defense buffer toward enemy

;; Pure fixnum spatial bucket indexing (collision-free across [-4096 .. +4095] tiles).
(define (fp-coord->cell v)
  (fl->fx (flfloor (fl* v FP-GRID-INV-CELL-SIZE))))

(define (fp-grid-cell-key gx gy)
  (fx+ (fx* (fx+ gx 1024) 2048) (fx+ gy 1024)))

;; Fixnum classification bitmask flags packed into `fp-sym-meta` (bits 0..29).
(define FLAG-WORKER             #x00000001)
(define FLAG-QUEEN              #x00000002)
(define FLAG-SPELLCASTER        #x00000004)
(define FLAG-DETECTOR-UNIT      #x00000008)
(define FLAG-TRANSPORT          #x00000010)
(define FLAG-NON-COMBAT         #x00000020)
(define FLAG-AIR                #x00000040)
(define FLAG-CLOAKED            #x00000080)
(define FLAG-TH                 #x00000100)
(define FLAG-UPGRADED-TH        #x00000200)
(define FLAG-GAS-BLDG           #x00000400)
(define FLAG-PROD-BLDG          #x00000800)
(define FLAG-TECH-BLDG          #x00001000)
(define FLAG-STATIC-DEF         #x00002000)
(define FLAG-DETECTOR-BLDG      #x00004000)
(define FLAG-TRANSFUSE-BLDG     #x00008000)
;; Loop 90 Wave 1: Layer 1 threat-summary & spatial-query bitmask flags (zero extra passes).
(define FLAG-TRUE-WORKER        #x00010000) ;; strictly probe/scv/drone
(define FLAG-NON-COMBAT-SCOUT   #x00020000) ;; NON-COMBAT-AND-SCOUT-ENEMY-SYMS
(define FLAG-UNTARGETABLE       #x00040000) ;; SC2-UNTARGETABLE-OR-DECOY-UNIT-SYMS
(define FLAG-NO-WEAPON          #x00080000) ;; neither ground nor air weapon
(define FLAG-ANTI-AIR           #x00100000) ;; can attack air (unit or static def)
(define FLAG-COMBAT-AIR         #x00200000) ;; combat air units
(define FLAG-GROUND-ATK-AIR     #x00400000) ;; banshee/liberator/battlecruiser
(define FLAG-CAPITAL-AIR        #x00800000) ;; tempest/carrier/bc/brood-lord/mothership
(define FLAG-SIEGE              #x01000000) ;; tank/lurker/liberator/colossus/disruptor/tempest/bl
(define FLAG-CLOAK-THREAT-SYM   #x02000000) ;; offensive stealth unit or dark-shrine/lurker-den
(define FLAG-CAMP-BLDG          #x04000000) ;; pad-camping TH or static defense bldg
(define FLAG-DROP-THREAT        #x08000000) ;; medivac/warp-prism/dropperlord/nydus
(define FLAG-ENEMY-PROD-BLDG    #x10000000) ;; enemy production/unit-tech buildings
(define FLAG-COMBAT-EXCLUDED    #x20000000) ;; workers/scouts/transports/dummies
(define FLAG-CREEP-TUMOR        #x40000000) ;; creep-tumor* (excluded from offensive cloak threat)
(define FLAG-CASTER-NONQUEEN    #x80000000) ;; infestor/viper/ht/archon/lurker/brood-lord
(define FLAG-HALLUCINATION    #x0100000000) ;; per-instance dynamic flag set on fp-entry
(define FLAG-IN-PROGRESS      #x0200000000) ;; incomplete allied units and buildings
(define FLAG-ALLY-BASE-SUPPORT #x0400000000) ; sc2-constant: ally base-support unit excluded from offensive army count

;; Combined masks for single-instruction spatial query checks
(define MASK-ENEMY-COMBAT-EXCL     (fxior FLAG-COMBAT-EXCLUDED FLAG-HALLUCINATION))
(define MASK-ALLY-DONE-COMBAT-EXCL (fxior FLAG-COMBAT-EXCLUDED FLAG-ALLY-BASE-SUPPORT FLAG-HALLUCINATION FLAG-IN-PROGRESS))
(define MASK-HOSTILE-COMBAT-EXCL   (fxior FLAG-COMBAT-EXCLUDED FLAG-HALLUCINATION FLAG-UNTARGETABLE))
(define MASK-WEAPON-ATK-EXCL       (fxior FLAG-UNTARGETABLE FLAG-NON-COMBAT-SCOUT FLAG-NO-WEAPON))
(define MASK-ENEMY-SUP-EXCL        (fxior FLAG-UNTARGETABLE FLAG-NON-COMBAT-SCOUT FLAG-COMBAT-EXCLUDED FLAG-HALLUCINATION))
(define MASK-PROXY-THREAT-BLDG     (fxior FLAG-PROD-BLDG FLAG-ENEMY-PROD-BLDG FLAG-STATIC-DEF FLAG-DROP-THREAT))

(struct fp-sym-meta (canon flags sup val))

;; Canonical symbol alias normalization for raw/alt-mode SC2 unit names.
(define FP-SYM-ALIAS
  (hasheq
   'lurker-mp 'lurker
   'lurker-mp-burrowed 'lurker-burrowed
   'lurker-mp-egg 'lurker-egg
   'lurker-den-mp 'lurker-den
   'swarm-host-mp 'swarm-host
   'swarm-host-burrowed-mp 'swarm-host-burrowed
   'locust-mp 'locust
   'locust-mp-flying 'locust-flying
   'viking-fighter 'viking
   'viking-assault 'viking-assault
   'liberator-ag 'liberator-ag
   'thor-ap 'thor-ap
   'voidray 'void-ray
   'broodlord 'brood-lord
   'warpgate 'warp-gate
   'robotics-support-bay 'robotics-bay
   'templar-archives 'templar-archive
   'barracks-tech-lab 'barracks-techlab
   'factory-tech-lab 'factory-techlab
   'starport-tech-lab 'starport-techlab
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
   19 'supply-depot 47 'supply-depot 20 'refinery 1943 'refinery-rich 21 'barracks 27 'factory 28 'starport
   24 'bunker 23 'missile-turret 22 'engineering-bay 29 'armory 30 'fusion-core 26 'ghost-academy
   45 'scv 268 'mule 48 'marine 51 'marauder 49 'reaper 830 'kd8-charge 50 'ghost
   53 'hellion 484 'hellbat 498 'widow-mine 500 'widow-mine-burrowed 692 'cyclone
   33 'siege-tank 32 'siege-tank-sieged 52 'thor 691 'thor-ap
   34 'viking 35 'viking-assault 54 'medivac 689 'liberator 734 'liberator-ag
   56 'raven 55 'banshee 57 'battlecruiser
   59 'nexus 60 'pylon 61 'assimilator 1994 'assimilator-rich 62 'gateway 133 'warp-gate 63 'forge 72 'cybernetics-core
   66 'photon-cannon 1910 'shield-battery 65 'twilight-council 71 'robotics-facility 70 'robotics-bay
   67 'stargate 68 'fleet-beacon 64 'templar-archive 69 'dark-shrine
   84 'probe 73 'zealot 74 'stalker 77 'sentry 311 'adept 75 'high-templar 76 'dark-templar 141 'archon
   83 'immortal 4 'colossus 694 'disruptor 82 'observer 1911 'observer-siege-mode
   81 'warp-prism 136 'warp-prism-phasing
   78 'phoenix 80 'void-ray 495 'oracle 79 'carrier 85 'interceptor 496 'tempest 10 'mothership
   86 'hatchery 100 'lair 101 'hive 88 'extractor 1995 'extractor-rich 89 'spawning-pool 90 'evolution-chamber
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
    (define true-worker-s (hasheq 'scv #t 'probe #t 'drone #t))
    (define non-combat-scout-s
      (hasheq 'overlord #t 'overseer #t 'observer #t 'overlord-transport #t
              'overseer-siege-mode #t 'observer-siege-mode #t 'warp-prism-phasing #t
              'changeling #t 'changeling-zealot #t 'changeling-marine #t
              'changeling-marine-shield #t 'changeling-zergling #t 'changeling-zergling-wings #t
              'larva #t 'egg #t 'cocoon #t 'overlord-cocoon #t 'transport-overlord-cocoon #t
              'baneling-cocoon #t 'ravager-cocoon #t 'brood-lord-cocoon #t 'lurker-egg #t
              'mule #t 'interceptor #t 'auto-turret #t 'point-defense-drone #t
              'raven-repair-drone #t 'adept-phase-shift #t 'disruptor-phased #t
              'kd8-charge #t 'parasitic-bomb-dummy #t 'oracle-stasis-trap #t
              'stasis-ward #t 'force-field #t 'broodling-escort #t))
    (define untargetable-s
      (hasheq 'adept-phase-shift #t 'disruptor-phased #t 'kd8-charge #t 'parasitic-bomb-dummy #t
              'larva #t 'egg #t 'cocoon #t 'broodling-escort #t
              'changeling #t 'changeling-zealot #t 'changeling-marine #t
              'changeling-marine-shield #t 'changeling-zergling #t 'changeling-zergling-wings #t))
    (define no-weapon-s
      (hasheq 'disruptor #t 'drone-burrowed #t 'hydralisk-burrowed #t
              'infestor #t 'infestor-burrowed #t 'locust-flying #t 'medivac #t 'mule #t
              'observer #t 'observer-siege-mode #t 'oracle-stasis-trap #t
              'overlord #t 'overlord-transport #t 'overseer #t 'overseer-siege-mode #t
              'point-defense-drone #t 'queen-burrowed #t 'ravager-burrowed #t 'raven #t
              'roach-burrowed #t 'spine-crawler-uprooted #t 'spore-crawler-uprooted #t
              'stasis-ward #t 'transport-overlord-cocoon #t 'ultralisk-burrowed #t
              'viper #t 'warp-prism #t 'warp-prism-phasing #t 'widow-mine #t 'zergling-burrowed #t
              'creep-tumor #t 'creep-tumor-burrowed #t 'creep-tumor-queen #t))
    (define anti-air-s
      (hasheq 'archon #t 'auto-turret #t 'battlecruiser #t 'bunker #t 'carrier #t
              'corruptor #t 'cyclone #t 'ghost #t 'hydralisk #t 'interceptor #t
              'liberator #t 'marine #t 'missile-turret #t 'mothership #t 'mutalisk #t
              'phoenix #t 'photon-cannon #t 'queen #t 'sentry #t 'spore-crawler #t
              'stalker #t 'tempest #t 'thor #t 'thor-ap #t 'viking #t 'void-ray #t
              'widow-mine-burrowed #t))
    (define combat-air-s
      (hasheq 'banshee #t 'phoenix #t 'mutalisk #t 'oracle #t 'void-ray #t
              'liberator #t 'liberator-ag #t 'viking #t 'corruptor #t
              'battlecruiser #t 'carrier #t 'tempest #t 'brood-lord #t 'mothership #t))
    (define ground-atk-air-s
      (hasheq 'banshee #t 'liberator #t 'liberator-ag #t 'battlecruiser #t))
    (define capital-air-s
      (hasheq 'tempest #t 'carrier #t 'battlecruiser #t 'brood-lord #t 'mothership #t))
    (define siege-s
      (hasheq 'siege-tank #t 'siege-tank-sieged #t 'lurker #t 'lurker-burrowed #t
              'liberator #t 'liberator-ag #t 'colossus #t 'disruptor #t
              'tempest #t 'brood-lord #t))
    (define cloak-threat-s
      (hasheq 'dark-templar #t 'banshee #t 'ghost #t 'lurker-burrowed #t
              'widow-mine-burrowed #t 'roach-burrowed #t 'infestor-burrowed #t
              'swarm-host-burrowed #t 'dark-shrine #t 'lurker-den #t))
    (define camp-bldg-s
      (hasheq 'photon-cannon #t 'bunker #t 'planetary-fortress #t 'spine-crawler #t
              'hatchery #t 'lair #t 'hive #t 'nexus #t 'command-center #t 'orbital-command #t))
    (define drop-threat-s
      (hasheq 'medivac #t 'warp-prism #t 'warp-prism-phasing #t 'overlord-transport #t
              'nydus-canal #t))
    (define enemy-prod-bldg-s
      (hasheq 'barracks #t 'factory #t 'starport #t
              'gateway #t 'warp-gate #t 'robotics-facility #t 'stargate #t
              'roach-warren #t 'hydralisk-den #t 'baneling-nest #t 'spire #t 'greater-spire #t))
    (define ally-base-support-s
      (hasheq 'queen #t 'queen-burrowed #t))
    (define combat-excluded-s
      (hasheq 'drone #t 'probe #t 'scv #t 'drone-burrowed #t 'mule #t
              'overlord #t 'overseer #t 'overseer-siege-mode #t 'overlord-transport #t
              'observer #t 'observer-siege-mode #t
              'warp-prism #t 'warp-prism-phasing #t 'medivac #t
              'larva #t 'egg #t 'cocoon #t 'overlord-cocoon #t 'transport-overlord-cocoon #t
              'baneling-cocoon #t 'ravager-cocoon #t 'brood-lord-cocoon #t 'lurker-egg #t
              'creep-tumor #t 'creep-tumor-burrowed #t 'creep-tumor-queen #t
              'interceptor #t 'auto-turret #t 'point-defense-drone #t 'raven-repair-drone #t
              'adept-phase-shift #t 'disruptor-phased #t 'kd8-charge #t 'parasitic-bomb-dummy #t
              'oracle-stasis-trap #t 'stasis-ward #t 'force-field #t 'broodling-escort #t
              'changeling #t 'changeling-zealot #t 'changeling-marine #t
              'changeling-marine-shield #t 'changeling-zergling #t 'changeling-zergling-wings #t))
    (define creep-tumor-s
      (hasheq 'creep-tumor #t 'creep-tumor-burrowed #t 'creep-tumor-queen #t))
    (define caster-nonqueen-s
      (hasheq 'infestor #t 'infestor-burrowed #t 'viper #t 'high-templar #t
              'archon #t 'lurker #t 'lurker-burrowed #t 'brood-lord #t))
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
                              true-worker-s non-combat-scout-s untargetable-s no-weapon-s
                              anti-air-s combat-air-s ground-atk-air-s capital-air-s siege-s
                              cloak-threat-s camp-bldg-s drop-threat-s enemy-prod-bldg-s
                              combat-excluded-s creep-tumor-s caster-nonqueen-s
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
               (if (hash-ref t-bldg-s canon #f) FLAG-TRANSFUSE-BLDG 0)
               (if (hash-ref true-worker-s canon #f) FLAG-TRUE-WORKER 0)
               (if (hash-ref non-combat-scout-s canon #f) FLAG-NON-COMBAT-SCOUT 0)
               (if (hash-ref untargetable-s canon #f) FLAG-UNTARGETABLE 0)
               (if (hash-ref no-weapon-s canon #f) FLAG-NO-WEAPON 0)
               (if (hash-ref anti-air-s canon #f) FLAG-ANTI-AIR 0)
               (if (hash-ref combat-air-s canon #f) FLAG-COMBAT-AIR 0)
               (if (hash-ref ground-atk-air-s canon #f) FLAG-GROUND-ATK-AIR 0)
               (if (hash-ref capital-air-s canon #f) FLAG-CAPITAL-AIR 0)
               (if (hash-ref siege-s canon #f) FLAG-SIEGE 0)
               (if (hash-ref cloak-threat-s canon #f) FLAG-CLOAK-THREAT-SYM 0)
               (if (hash-ref camp-bldg-s canon #f) FLAG-CAMP-BLDG 0)
               (if (hash-ref drop-threat-s canon #f) FLAG-DROP-THREAT 0)
               (if (hash-ref enemy-prod-bldg-s canon #f) FLAG-ENEMY-PROD-BLDG 0)
                (if (hash-ref combat-excluded-s canon #f) FLAG-COMBAT-EXCLUDED 0)
               (if (hash-ref ally-base-support-s canon #f) FLAG-ALLY-BASE-SUPPORT 0)
               (if (hash-ref creep-tumor-s canon #f) FLAG-CREEP-TUMOR 0)
               (if (hash-ref caster-nonqueen-s canon #f) FLAG-CASTER-NONQUEEN 0)))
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
  (tag x y val sup air? bldg? sym unit flags)
  #:transparent)

;; 4.0t fixnum-keyed spatial grid with parallel flat vector for large-radius fallback.
(struct spatial-grid
  (cell-size inv-cell-size cells entries count)
  #:transparent)

;; Canonical single-pass per-frame threat summary (proxy/cloak/air/siege/worker-rush/drop).
(struct threat-summary
  (cloak?
   cloak-unit-cnt
   cloak-bldg-cnt
   air-combat-cnt
   ground-atk-air-cnt
   capital-air-cnt
   capital-air?
   siege-cnt
   siege?
   worker-rush-cnt
   worker-rush?
   drop-cnt
   drop?
   proxy-bldg-cnt
   proxy?
   enemy-prod-bldg-cnt
   enemy-gas-bldg-cnt
   enemy-aa-cnt
   enemy-caster-nonqueen?
   ally-bldg-under-attack?)
  #:transparent)

;; Unified Layer 1 per-frame perception snapshot.
(struct fp-motion (dx dy loops) #:transparent)
(struct fp-nova (x y first vx vy) #:transparent)

(define (disruptor-phased-fp-entry? e)
  (define sym (fp-entry-sym e))
  (or (eq? sym 'disruptor-phased)
      (and (memq sym '(unknown unit other)) (not (fp-entry-bldg? e))
           (let ([u (fp-entry-unit e)])
             (or (eqv? (hash-ref u 'unit_type #f) 733) ; physics: DisruptorPhased
                 (eqv? (hash-ref u 'type-id #f) 733)
                 (eqv? (hash-ref u 'unit-type-id #f) 733))))))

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
   ally-in-prog-bldgs
   dying-in-progress-bldgs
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
   enemy-motion
   prismatic-alignment-tags
   shrouded-tags
   revealed-tags
   nova-tracks
   enemy-grenades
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
   threat-summary
   ;; Per-frame lazy splash-safety memo table (`(enemy-tag, r-centi) -> Boolean`)
   splash-safe-cache
   visibility-ref
   pathing-ref)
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

(define (airborne? u flags)
  (or (fx> (fxand flags FLAG-AIR) 0)
      (eq? (hash-ref u 'flying? #f) #t)
      (eq? (hash-ref u 'is-flying #f) #t)
      (eq? (hash-ref u 'flying #f) #t)))

;; An aircraft's altitude cannot establish the height of the surface below it.
(define (fp-unit-ground-z u)
  (and (hash? u)
       (let ([z (hash-ref u 'z (hash-ref u 'pos-z #f))])
         (and (real? z)
              (not (airborne? u (fp-sym-meta-flags (extract-meta u))))
              (fast-fl z #f)))))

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

(define (extract-max-shield u)
  (define v (hash-ref u 'max-shield #f))
  (cond
    [(flonum? v) v]
    [v (fast-fl v 0.0)]
    [else
     (define v2 (or (hash-ref u 'shield-max #f) (hash-ref u 'max-shields #f)))
     (if v2 (fast-fl v2 0.0) 0.0)]))

;; Wire records carry hull-hp separately and already include shields in
;; both hp and max-hp. Simulation records use separate pools. Defaults
;; are the two components of the unit profile, never combined values.
(define (fp-unit-total-hp u [hull 0.0] [shield 0.0])
  (cond
    [(not (hash? u)) (fl+ hull shield)]
    [(hash-has-key? u 'hull-hp)
     (define total (hash-ref u 'hp #f))
     (if (real? total)
         (fast-fl total (fl+ hull shield))
         (fl+ (fast-fl (hash-ref u 'hull-hp) hull) (extract-shield u)))]
    [else
     (fl+ (fast-fl (or (hash-ref u 'hp #f) (hash-ref u 'health #f)) hull)
          (fast-fl (or (hash-ref u 'shield #f) (hash-ref u 'shields #f)) shield))]))

(define (fp-unit-max-total-hp u [hull 0.0] [shield 0.0])
  (cond
    [(not (hash? u)) (fl+ hull shield)]
    [else
     (define maximum (or (hash-ref u 'max-hp #f) (hash-ref u 'hp-max #f)
                         (hash-ref u 'health-max #f) (hash-ref u 'max-health #f)))
     (if (hash-has-key? u 'hull-hp)
         (fast-fl maximum (fl+ hull shield))
         (fl+ (fast-fl maximum hull)
              (fast-fl (or (hash-ref u 'max-shield #f) (hash-ref u 'shield-max #f)
                           (hash-ref u 'max-shields #f)) shield)))]))

(define (extract-build-progress u)
  (define bp (hash-ref u 'build-progress #f))
  (cond
    [(flonum? bp) bp]
    [bp (fast-fl bp 1.0)]
    [(eq? (hash-ref u 'under-construction #f) #t) 0.5]
    [(eq? (hash-ref u 'is-completed #t) #f) 0.5]
    [else
     (define bp2 (hash-ref u 'build_progress #f))
     (if bp2 (fast-fl bp2 1.0) 1.0)]))

(define (unit-completed-fast? u)
  (define bp (hash-ref u 'build-progress #f))
  (cond
    [(flonum? bp) (fl>= bp 0.999)]
    [bp (fl>= (fast-fl bp 1.0) 0.999)]
    [(eq? (hash-ref u 'under-construction #f) #t) #f]
    [(eq? (hash-ref u 'is-completed #t) #f) #f]
    [else
     (define bp2 (hash-ref u 'build_progress #f))
     (if bp2 (fl>= (fast-fl bp2 1.0) 0.999) #t)]))

(define (unit-hallucination? u)
  (or (eq? (hash-ref u 'hallucination #f) #t)
      (eq? (hash-ref u 'is-hallucination #f) #t)
      (eq? (hash-ref u 'hallucination? #f) #t)))

;; Returns 0 (none), 1 (CloakState=4), or 2 (active cloak/burrow/shimmer).
(define (unit-cloaked-level u)
  (cond
    [(or (eq? (hash-ref u 'cloaked #f) #t)
         (eq? (hash-ref u 'burrowed #f) #t)
         (eq? (hash-ref u 'is-cloaked #f) #t)
         (eq? (hash-ref u 'is-burrowed #f) #t)
         (eqv? (hash-ref u 'display-type 1) 3))
     2]
    [else
     (define cs (or (hash-ref u 'cloak #f) (hash-ref u 'cloak-state #f)))
     (cond
       [(not cs) 0]
       [(or (eqv? cs 1) (eqv? cs 2) (eq? cs 'cloaked) (eq? cs 'cloaked-detected)) 2]
       [(eqv? cs 4) 1]
       [else 0])]))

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

;; Short-circuiting existential spatial query: returns `#t` on first matching entry within `<= radius`.
(define (fp-grid-ormap-within grid x y radius pred #:include-bldgs? [include-bldgs? #t])
  (define cnt (spatial-grid-count grid))
  (cond
    [(fx<= cnt 0) #f]
    [else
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
          (cond
            [(fx> gx gx1) #f]
            [else
             (define base-k (fx* (fx+ gx 1024) 2048))
             (or (let loop-y ([gy gy0])
                   (cond
                     [(fx> gy gy1) #f]
                     [else
                      (define bucket (hash-ref cells (fx+ base-k (fx+ gy 1024)) '()))
                      (or (let loop-b ([bs bucket])
                            (cond
                              [(null? bs) #f]
                              [else
                               (define e (car bs))
                               (if (and (or include-bldgs? (not (fp-entry-bldg? e)))
                                        (let* ([dx (fl- (fp-entry-x e) fx0)]
                                               [dy (fl- (fp-entry-y e) fy0)]
                                               [d2 (fl+ (fl* dx dx) (fl* dy dy))])
                                          (and (fl<= d2 r2) (pred e d2))))
                                   #t
                                   (loop-b (cdr bs)))]))
                          (loop-y (fx+ gy 1)))]))
                 (loop-x (fx+ gx 1)))]))]
       [else
        (define entries (spatial-grid-entries grid))
        (let loop-v ([i 0])
          (cond
            [(fx>= i cnt) #f]
            [else
             (define e (vector-ref entries i))
             (if (and (or include-bldgs? (not (fp-entry-bldg? e)))
                      (let* ([dx (fl- (fp-entry-x e) fx0)]
                             [dy (fl- (fp-entry-y e) fy0)]
                             [d2 (fl+ (fl* dx dx) (fl* dy dy))])
                        (and (fl<= d2 r2) (pred e d2))))
                 #t
                 (loop-v (fx+ i 1)))]))])]))

;; =============================================================================
;; 4b. High-Level SpatialGrid-Backed Tactical & Base Queries (Zero Hash Lookups)
;; =============================================================================

(define (fp-entry-combat? e)
  (and (not (fp-entry-bldg? e))
       (fx= (fxand (fp-entry-flags e) MASK-ENEMY-COMBAT-EXCL) 0)))

(define (fp-entry-ready-ally? e)
  (fx= (fxand (fp-entry-flags e) (fxior FLAG-HALLUCINATION FLAG-IN-PROGRESS)) 0))

(define (fp-entry-ready-dropoff? e)
  (and (fx> (fxand (fp-entry-flags e) FLAG-TH) 0)
       (not (fp-entry-air? e))
       (fp-entry-ready-ally? e)))

(define (fp-entry-true-worker? e)
  (and (not (fp-entry-bldg? e))
       (fx> (fxand (fp-entry-flags e) FLAG-TRUE-WORKER) 0)))

(define (fp-entry-anti-air? e)
  (fx> (fxand (fp-entry-flags e) FLAG-ANTI-AIR) 0))

(define (fp-entry-non-combat-scout? e)
  (fx> (fxand (fp-entry-flags e) FLAG-NON-COMBAT-SCOUT) 0))

(define (fp-entry-hallucination? e)
  (fx> (fxand (fp-entry-flags e) FLAG-HALLUCINATION) 0))

;; True iff any targetable enemy combat unit OR >= min-rush-workers non-hallucination enemy workers
;; lie within `radius` of `(px, py)` (O(1) local spatial-grid lookup).
(define (fp-enemy-hostile-near? fp px py [radius 16.0] #:min-rush-workers [min-workers 5])
  (define grid (frame-perception-enemy-all-grid fp))
  (define min-w (fast-int min-workers 5))
  (define w-cnt 0)
  (fp-grid-ormap-within
   grid px py radius
   (lambda (e _d2)
     (define fl (fp-entry-flags e))
     (cond
       [(fx= (fxand fl MASK-HOSTILE-COMBAT-EXCL) 0) #t]
       [(and (fx> (fxand fl FLAG-TRUE-WORKER) 0)
             (fx= (fxand fl FLAG-HALLUCINATION) 0))
        (set! w-cnt (fx+ w-cnt 1))
        (fx>= w-cnt min-w)]
       [else #f]))
   #:include-bldgs? #f))

;; True iff any targetable enemy unit with a weapon (excl. scouts/dummies) lies within `radius`.
(define (fp-enemy-weapon-attacker-within? fp bx by radius)
  (fp-grid-ormap-within
   (frame-perception-enemy-all-grid fp) bx by radius
   (lambda (e _d2)
     (fx= (fxand (fp-entry-flags e) MASK-WEAPON-ATK-EXCL) 0))
   #:include-bldgs? #f))

;; Sum of combat unit supply (`max(0.5, sup)`) within `radius` of `(bx, by)` for enemy or ally units.
(define (fp-combat-supply-within fp bx by radius enemy?)
  (define grid (if enemy?
                   (frame-perception-enemy-all-grid fp)
                   (frame-perception-ally-all-grid fp)))
  (define sup 0.0)
  (fp-grid-for-each-within
   grid bx by radius
   (lambda (e _d2)
     (define fl (fp-entry-flags e))
     (when (if enemy?
               (fx= (fxand fl MASK-ENEMY-SUP-EXCL) 0)
               (fx= (fxand fl MASK-ENEMY-COMBAT-EXCL) 0))
       (set! sup (fl+ sup (flmax 0.5 (fp-entry-sup e))))))
   #:include-bldgs? #f)
  sup)

;; True iff any active non-hallucination enemy combat unit lies within `radius` of `(x, y)`.
(define (fp-active-enemy-combat-within? fp x y radius)
  (fp-grid-ormap-within
   (frame-perception-enemy-all-grid fp) x y radius
   (lambda (e _d2)
     (fx= (fxand (fp-entry-flags e) MASK-ENEMY-COMBAT-EXCL) 0))
   #:include-bldgs? #f))

;; True iff any enemy camp building (TH/static def) or active enemy combat unit lies within `radius`.
(define (fp-pad-contested? fp px py [radius 11.5])
  (fp-grid-ormap-within
   (frame-perception-enemy-all-grid fp) px py radius
   (lambda (e _d2)
     (define fl (fp-entry-flags e))
     (if (fp-entry-bldg? e)
         (fx> (fxand fl FLAG-CAMP-BLDG) 0)
         (fx= (fxand fl MASK-ENEMY-COMBAT-EXCL) 0)))
   #:include-bldgs? #t))

;; Returns `(values camp-bldg? enemy-combat-cnt ally-combat-cnt)` for Bayesian pad-camped posterior
;; in two O(1)-cell spatial grid queries (replaces 3 full-list O(N) scans).
(define (fp-pad-contest-metrics fp px py [radius 11.5] [ally-radius 14.0])
  (define camp-bldg? #f)
  (define enemy-cnt 0)
  (define ally-cnt 0)
  (fp-grid-for-each-within
   (frame-perception-enemy-all-grid fp) px py radius
   (lambda (e _d2)
     (define fl (fp-entry-flags e))
     (cond
       [(fp-entry-bldg? e)
        (when (fx> (fxand fl FLAG-CAMP-BLDG) 0)
          (set! camp-bldg? #t))]
       [(fx= (fxand fl MASK-ENEMY-COMBAT-EXCL) 0)
        (set! enemy-cnt (fx+ enemy-cnt 1))]))
   #:include-bldgs? #t)
  (fp-grid-for-each-within
   (frame-perception-ally-all-grid fp) px py ally-radius
   (lambda (e _d2)
     (when (fx= (fxand (fp-entry-flags e) MASK-ALLY-DONE-COMBAT-EXCL) 0)
       (set! ally-cnt (fx+ ally-cnt 1))))
   #:include-bldgs? #f)
  (values camp-bldg? enemy-cnt ally-cnt))

;; True iff any enemy anti-air unit or static AA building lies within `radius` of `(x, y)`.
(define (fp-enemy-aa-within? fp x y radius #:include-bldgs? [include-bldgs? #t])
  (fp-grid-ormap-within
   (frame-perception-enemy-all-grid fp) x y radius
   (lambda (e _d2) (fx> (fxand (fp-entry-flags e) FLAG-ANTI-AIR) 0))
   #:include-bldgs? include-bldgs?))

;; True iff any ally unit (or building when `include-bldgs?`) lies within `radius` of `(x, y)`.
(define (fp-ally-within? fp x y radius #:include-bldgs? [include-bldgs? #f])
  (fp-grid-ormap-within
   (frame-perception-ally-all-grid fp) x y radius
   (lambda (_e _d2) #t)
   #:include-bldgs? include-bldgs?))

;; True iff any enemy unit (or building when `include-bldgs?`) lies within `radius` of `(x, y)`.
(define (fp-enemy-within? fp x y radius #:include-bldgs? [include-bldgs? #t])
  (fp-grid-ormap-within
   (frame-perception-enemy-all-grid fp) x y radius
   (lambda (_e _d2) #t)
   #:include-bldgs? include-bldgs?))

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

(define (fp-active-buff? u matches?)
  (define (active? buffs)
    (cond [(list? buffs) (ormap matches? buffs)]
          [(vector? buffs) (for/or ([b (in-vector buffs)]) (matches? b))]
          [else #f]))
  (and (hash? u)
       (or (active? (hash-ref u 'buffs #f))
           (active? (hash-ref u 'buff-ids #f))
           (active? (hash-ref u 'buff_ids #f)))))

(define FP-CYCLONE-LOCK-ON-BUFF-ID 116) ; physics: Lock On
(define FP-CYCLONE-TETHER-BREAK-RANGE 15.0) ; physics: Cyclone tether in tiles

;; The buff belongs to the target. Leaving ordinary weapon range
;; or losing sight of a Cyclone does not establish that the lock ended.
(define (fp-cyclone-lock-active? u)
  (or (and (hash? u) (eq? (hash-ref u 'locked-on? #f) #t))
      (fp-active-buff? u (lambda (b)
                           (or (eqv? b FP-CYCLONE-LOCK-ON-BUFF-ID)
                               (and (memq b '(lock-on lock-on-ground lockon)) #t))))))

;; Match both wire IDs and normalized observations. An ability order
;; alone does not establish that the unit paid the health cost.
(define (fp-stim-active? u)
  (fp-active-buff? u (lambda (b)
                       (case b
                         [(27 24 stimpack stimpack-marauder stim) #t] ; sc2-constant: Marine and Marauder Stim
                         [else #f]))))

(define (fp-medivac-boosted? u)
  (fp-active-buff? u (lambda (b)
                       (or (eqv? b 89) (eq? b 'medivac-speed-boost))))) ; physics: Ignite Afterburners

;; The observation owns activation and expiry, including for enemy Void Rays.
(define (fp-prismatic-aligned? u)
  (fp-active-buff? u (lambda (b)
                       (case b
                         [(122 void-ray-prismatic-alignment prismatic-alignment) #t] ; sc2-constant: VoidRaySwarmDamageBoost
                         [else #f]))))

(define (fp-microbial-shroud? u)
  (fp-active-buff? u (lambda (b)
                       (case b
                         [(microbial-shroud amorphous-armorcloud 297) #t] ; sc2-constant: AmorphousArmorcloud
                         [else #f]))))

(define (fp-graviton-beam? u)
  (fp-active-buff? u (lambda (b)
                       (case b
                         [(5 graviton-beam gravitonbeam) #t] ; sc2-constant: GravitonBeam
                         [else (and (string? b) (or (string-ci=? b "GravitonBeam")
                                                    (string-ci=? b "graviton-beam")))]))))

(define (fp-psi-storm? u)
  (fp-active-buff? u (lambda (b)
                       (case b
                         [(28 psi-storm psistorm) #t] ; sc2-constant: PsiStorm
                         [else (and (string? b) (or (string-ci=? b "PsiStorm")
                                                    (string-ci=? b "psi-storm")))]))))

;; A reveal belongs to the player who can see the target. An effect with
;; no ownership evidence must not give either player free detection.
(define (fp-scan-side e)
  (and (hash? e)
       (or (eqv? (hash-ref e 'effect-id (hash-ref e 'id #f)) 6) ; sc2-constant: Scanner Sweep
           (eq? (hash-ref e 'type #f) 'scanner-sweep))
       (rational? (hash-ref e 'x #f)) (rational? (hash-ref e 'y #f))
       (case (hash-ref e 'alliance #f)
         [(1 2 self ally) 'ally] ; sc2-constant: Self and Ally
         [(4 enemy) 'enemy] ; sc2-constant: Enemy
         [else (and (eq? (hash-ref e 'friendly? #f) #t) 'ally)])))

(define (fp-scan-radius e)
  (define r (hash-ref e 'radius #f))
  (if (and (rational? r) (positive? r)) (exact->inexact r)
      13.0)) ; physics: Scanner Sweep radius when replay data omits the field

(define (fp-explicitly-detected? u)
  (or (eq? (hash-ref u 'detected? #f) #t)
      (case (or (hash-ref u 'cloak #f) (hash-ref u 'cloak-state #f))
        [(2 cloaked-detected) #t] ; sc2-constant: CloakedDetected
        [else #f])))

(define (build-frame-perception frame ally-units ally-bldgs enemy-units enemy-bldgs
                                #:previous [previous #f]
                                #:effects [effects '()]
                                #:map-grids [map-grids #f]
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
  ;; Retain only the displacement between consecutive sightings, never
  ;; the previous snapshot or a hidden unit's order or facing.
  (define enemy-motion (make-hasheqv))
  (define elapsed (and previous (- fr (frame-perception-frame previous))))
  (define (record-motion! e)
    (define tag (fp-entry-tag e))
    (when (and elapsed (>= elapsed 0) (> tag 0)
               (or (fp-entry-combat? e) (fp-entry-true-worker? e))
               (not (fp-entry-hallucination? e))
               (eqv? (hash-ref (fp-entry-unit e) 'display-type 1) 1))
      (define old (hash-ref (frame-perception-enemy-by-tag previous) tag #f))
      (when (and old (eqv? (hash-ref old 'display-type 1) 1)
                 (not (unit-hallucination? old))
                 (eq? (fp-entry-sym e) (fp-sym-meta-canon (extract-meta old)))
                 (real? (hash-ref old 'x #f)) (real? (hash-ref old 'y #f)))
        (define dx (- (fp-entry-x e) (hash-ref old 'x)))
        (define dy (- (fp-entry-y e) (hash-ref old 'y)))
        (define still? (and (zero? dx) (zero? dy)))
        (cond
          [(and (positive? elapsed) (not still?))
           (hash-set! enemy-motion tag (fp-motion dx dy elapsed))]
          [(and (zero? elapsed) still?)
           (define prior (hash-ref (frame-perception-enemy-motion previous) tag #f))
           (when prior (hash-set! enemy-motion tag prior))]))))
  ;; Tags distinguish changes to individual squads even if the total is unchanged.
  (define prismatic-alignment-tags '())
  (define shrouded-tags '())
  ;; The engine reports constant facing even as a Nova turns. Measure
  ;; displacement per loop only across consecutive visible observations.
  (define nova-tracks #hasheqv())
  (define enemy-grenades '())
  (define (record-nova! e)
    (when (and (disruptor-phased-fp-entry? e)
               (not (fp-entry-hallucination? e))
               (eqv? (hash-ref (fp-entry-unit e) 'display-type 1) 1))
      (define id (fp-entry-tag e))
      (define x (fp-entry-x e))
      (define y (fp-entry-y e))
      (define old (and previous (positive? id)
                       (hash-ref (frame-perception-nova-tracks previous) id #f)))
      (define dt (and old (- fr (frame-perception-frame previous))))
      (define track
        (cond
          [(and dt (> dt 0))
           (fp-nova x y (fp-nova-first old)
                    (/ (- x (fp-nova-x old)) dt) (/ (- y (fp-nova-y old)) dt))]
          [(and dt (zero? dt) (= x (fp-nova-x old)) (= y (fp-nova-y old))) old]
          [else (fp-nova x y fr 0.0 0.0)]))
      (set! nova-tracks (hash-set nova-tracks id track))))
  (define revealed-tags #hasheqv())
  (define (record-reveal! tag)
    (when (> tag 0) (set! revealed-tags (hash-set revealed-tags tag #t))))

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
  (define ally-in-prog-bldgs-rev '())
  (define dying-in-prog-rev '())
  (define ally-upgraded-th? #f)
  (define ally-bldg-alive-cnt 0)
  (define ally-bldg-under-attack? #f)

  (define enemy-combat-rev '())
  (define enemy-ground-combat-rev '())
  (define enemy-air-combat-rev '())
  (define enemy-workers-rev '())
  (define enemy-detectors-rev '())
  (define enemy-cloaked-rev '())
  (define enemy-ths-rev '())
  (define enemy-bldg-alive-cnt 0)

  ;; Single-pass canonical threat-summary accumulators (zero extra loops).
  (define ts-cloak-unit-cnt 0)
  (define ts-cloak-bldg-cnt 0)
  (define ts-air-combat-cnt 0)
  (define ts-ground-atk-air-cnt 0)
  (define ts-capital-air-cnt 0)
  (define ts-siege-cnt 0)
  (define ts-drop-cnt 0)
  (define ts-proxy-bldg-cnt 0)
  (define ts-enemy-prod-bldg-cnt 0)
  (define ts-enemy-gas-bldg-cnt 0)
  (define ts-enemy-aa-cnt 0)
  (define ts-enemy-caster-nonqueen? #f)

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
          (define hall? (unit-hallucination? u))
          (define efl0 (if hall? (fxior fl FLAG-HALLUCINATION) fl))
          (define efl (if done? efl0 (fxior efl0 FLAG-IN-PROGRESS)))
          (define rx (hash-ref u 'x #f))
          (define ry (hash-ref u 'y #f))
          (define has-xy? (and (real? rx) (real? ry)))
          (define x (if has-xy? (if (flonum? rx) rx (fast-fl rx 0.0)) 0.0))
          (define y (if has-xy? (if (flonum? ry) ry (fast-fl ry 0.0)) 0.0))
          (define air? (airborne? u fl))
          (define sup (or (fp-sym-meta-sup meta) (fast-fl (hash-ref u 'supply 1.0) 1.0)))
          (define val (or (fp-sym-meta-val meta) (fast-fl (hash-ref u 'value 50.0) 50.0)))
          (when (> tag 0)
            (hash-set! ally-by-tag tag u))
          (when (fp-explicitly-detected? u) (record-reveal! tag))
          (when (and (not air?) (fp-microbial-shroud? u))
            (set! shrouded-tags (cons tag shrouded-tags)))
          (when (and (eq? sym 'void-ray) (fp-prismatic-aligned? u))
            (set! prismatic-alignment-tags (cons tag prismatic-alignment-tags)))
          (unless hall?
            (hash-inc! ally-total-counts sym)
            (if done?
                (hash-inc! ally-counts sym)
                (hash-inc! ally-in-prog-counts sym)))
          (when has-xy?
            (define entry (fp-entry tag x y val sup air? #f sym u efl))
            (record-nova! entry)
            (grid-insert! ally-all-cells x y entry)
            (set! ally-all-rev (cons entry ally-all-rev))
            (unless air?
              (grid-insert! ally-ground-cells x y entry)
              (set! ally-ground-rev (cons entry ally-ground-rev))))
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
            (unless hall?
              (set! ally-army-supply (fl+ ally-army-supply sup))
              (set! ally-army-val (fl+ ally-army-val val))))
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
  ;; Pass 1b: Ally Buildings (single linear pass + dying in-progress pre-collect)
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
          (define rx (hash-ref b 'x #f))
          (define ry (hash-ref b 'y #f))
          (define has-xy? (and (real? rx) (real? ry)))
          (define x (if has-xy? (if (flonum? rx) rx (fast-fl rx 0.0)) 0.0))
          (define y (if has-xy? (if (flonum? ry) ry (fast-fl ry 0.0)) 0.0))
          (define air? (airborne? b fl))
          (define val (or (fp-sym-meta-val meta) 0.0))
          (set! ally-bldg-alive-cnt (fx+ ally-bldg-alive-cnt 1))
          (when (and (not ally-bldg-under-attack?) (eq? (hash-ref b 'under-attack #f) #t))
            (set! ally-bldg-under-attack? #t))
          (when (> tag 0)
            (hash-set! ally-by-tag tag b))
          (hash-inc! ally-total-counts sym)
          (cond
            [done?
             (hash-inc! ally-counts sym)]
            [else
             (hash-inc! ally-in-prog-counts sym)
             (set! ally-in-prog-bldgs-rev (cons b ally-in-prog-bldgs-rev))
             ;; Pre-collect critically damaged in-progress buildings for O(1) save-cancel scans.
             (define bp (extract-build-progress b))
             (when (and (fl> bp 0.01) (fl< bp 0.999))
               (define hull-present? (hash-has-key? b 'hull-hp))
               (define bhp (if (fl>= hp 0.0) hp 100.0))
               (define bmhp (let ([m (extract-max-hp b)]) (if (fl> m 0.0) m 500.0)))
               (define bsh (if hull-present? 0.0 (flmax 0.0 (extract-shield b))))
               (define bmsh (if hull-present? 0.0 (flmax 0.0 (extract-max-shield b))))
               (define vit (fl/ (fl+ bhp bsh) (flmax 1.0 (fl+ bmhp bmsh))))
               (define exp-vit (fl+ 0.10 (fl* 0.90 bp))) ; physics: SC2 building ramps 10%->100% vitality
               (when (fl< vit (fl* 0.35 exp-vit)) ; physics: critically damaged (<35% expected vitality)
                 (set! dying-in-prog-rev (cons b dying-in-prog-rev))))])
          (when has-xy?
            (define entry (fp-entry tag x y val 0.0 air? #t sym b
                                    (if done? fl (fxior fl FLAG-IN-PROGRESS))))
            (grid-insert! ally-all-cells x y entry)
            (set! ally-all-rev (cons entry ally-all-rev)))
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
  (define th-xy-cnt
    (let loop-th ([ts ally-ths] [i 0])
      (cond
        [(null? ts) i]
        [else
         (define th (car ts))
         (define rx (hash-ref th 'x #f))
         (define ry (hash-ref th 'y #f))
         (if (and (real? rx) (real? ry))
             (begin
               (flvector-set! th-xs i (if (flonum? rx) rx (fast-fl rx 0.0)))
               (flvector-set! th-ys i (if (flonum? ry) ry (fast-fl ry 0.0)))
               (loop-th (cdr ts) (fx+ i 1)))
             (loop-th (cdr ts) i))])))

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
  (define enemy-combat-sup-near-30 0.0)
  (define enemy-fort-near-30? #f)

  ;; ---------------------------------------------------------------------------
  ;; Pass 1c: Enemy Units (single linear pass + home-perimeter + threat summary)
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
          (define hall? (unit-hallucination? u))
          (define efl (if hall? (fxior fl FLAG-HALLUCINATION) fl))
          (define rx (hash-ref u 'x #f))
          (define ry (hash-ref u 'y #f))
          (define has-xy? (and (real? rx) (real? ry)))
          (define x (if has-xy? (if (flonum? rx) rx (fast-fl rx 0.0)) 0.0))
          (define y (if has-xy? (if (flonum? ry) ry (fast-fl ry 0.0)) 0.0))
          (define air? (airborne? u fl))
          (define sup (or (fp-sym-meta-sup meta) (fast-fl (hash-ref u 'supply 1.0) 1.0)))
          (define val (or (fp-sym-meta-val meta) (fast-fl (hash-ref u 'value 50.0) 50.0)))
          (when (> tag 0)
            (hash-set! enemy-by-tag tag u))
          (when (fp-explicitly-detected? u) (record-reveal! tag))
          (when (and (not air?) (fp-microbial-shroud? u))
            (set! shrouded-tags (cons tag shrouded-tags)))
          (when (and (eq? sym 'void-ray) (fp-prismatic-aligned? u))
            (set! prismatic-alignment-tags (cons tag prismatic-alignment-tags)))
          (hash-inc! enemy-counts sym)
          (when has-xy?
            (define entry (fp-entry tag x y val sup air? #f sym u efl))
            (record-motion! entry)
            (record-nova! entry)
            ;; KD8 arrives as a stationary unit. Never carry a position
            ;; through fog or past the frame in which the charge disappears.
            (when (and (or (eq? sym 'kd8-charge)
                           (and (memq sym '(unknown unit other))
                                (or (eqv? (hash-ref u 'unit_type #f) 830) ; physics: KD8Charge
                                    (eqv? (hash-ref u 'unit-type-id #f) 830)
                                    (eqv? (hash-ref u 'type-id #f) 830))))
                       (not hall?) (eqv? (hash-ref u 'display-type 1) 1))
              (set! enemy-grenades (cons entry enemy-grenades)))
            (grid-insert! enemy-all-cells x y entry)
            (set! enemy-all-rev (cons entry enemy-all-rev))
            (unless air?
              (grid-insert! enemy-ground-cells x y entry)
              (set! enemy-ground-rev (cons entry enemy-ground-rev))))
          ;; Single-pass threat-summary bitmask counters (zero extra loops)
          (when (fx> (fxand fl FLAG-COMBAT-AIR) 0)
            (unless hall?
              (set! ts-air-combat-cnt (fx+ ts-air-combat-cnt 1))
              (when (fx> (fxand fl FLAG-GROUND-ATK-AIR) 0)
                (set! ts-ground-atk-air-cnt (fx+ ts-ground-atk-air-cnt 1)))
              (when (fx> (fxand fl FLAG-CAPITAL-AIR) 0)
                (set! ts-capital-air-cnt (fx+ ts-capital-air-cnt 1)))))
          (when (and (not hall?) (fx> (fxand fl FLAG-SIEGE) 0))
            (set! ts-siege-cnt (fx+ ts-siege-cnt 1)))
          (when (and (not hall?) (fx> (fxand fl FLAG-DROP-THREAT) 0))
            (set! ts-drop-cnt (fx+ ts-drop-cnt 1)))
          (when (and (not hall?) (fx> (fxand fl FLAG-ANTI-AIR) 0))
            (set! ts-enemy-aa-cnt (fx+ ts-enemy-aa-cnt 1)))
          (when (and (not ts-enemy-caster-nonqueen?) (not hall?) (fx> (fxand fl FLAG-CASTER-NONQUEEN) 0))
            (set! ts-enemy-caster-nonqueen? #t))
          (when (fx> (fxand fl FLAG-WORKER) 0)
            (set! enemy-workers-rev (cons u enemy-workers-rev))
            (when (and has-xy? (fx> th-xy-cnt 0) (not hall?))
              (define w-best-d2
                (let loop-wd ([i 0] [m +inf.0])
                  (if (fx= i th-xy-cnt)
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
          (define clk-lvl (unit-cloaked-level u))
          (when (or (fx> (fxand fl FLAG-CLOAKED) 0) (fx> clk-lvl 0))
            (set! enemy-cloaked-rev (cons u enemy-cloaked-rev)))
          (when (and (fx= (fxand fl FLAG-CREEP-TUMOR) 0)
                     (or (fx> (fxand fl FLAG-CLOAK-THREAT-SYM) 0)
                         (fx>= clk-lvl 2)))
            (set! ts-cloak-unit-cnt (fx+ ts-cloak-unit-cnt 1)))
          ;; Keep known illusions in the raw grid for vision and targeting,
          ;; but do not count their value or mark the base as under attack.
          (when (and (not hall?) (fx= (fxand fl FLAG-NON-COMBAT) 0))
            (set! enemy-combat-rev (cons u enemy-combat-rev))
            (if air?
                (set! enemy-air-combat-rev (cons u enemy-air-combat-rev))
                (set! enemy-ground-combat-rev (cons u enemy-ground-combat-rev)))
            (set! enemy-visible-army-val (fl+ enemy-visible-army-val val))
            ;; Evaluate distance to closest own TownHall in the same pass!
            (when (and has-xy? (fx> th-xy-cnt 0))
              (define best-d2
                (let loop-d ([i 0] [m +inf.0])
                  (if (fx= i th-xy-cnt)
                      m
                      (let* ([dx (fl- x (flvector-ref th-xs i))]
                             [dy (fl- y (flvector-ref th-ys i))]
                             [d2 (fl+ (fl* dx dx) (fl* dy dy))])
                        (loop-d (fx+ i 1) (if (fl< d2 m) d2 m))))))
              (when (fl< best-d2 min-th-d2)
                (set! min-th-d2 best-d2))
              (when (and (not hall?) (fl<= best-d2 FP-PERIM-30-SQ))
                (set! enemy-combat-sup-near-30 (fl+ enemy-combat-sup-near-30 sup))
                (when (memq sym '(siege-tank siege-tank-sieged))
                  (set! enemy-fort-near-30? #t)))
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

  ;; ---------------------------------------------------------------------------
  ;; Pass 1d: Enemy Buildings (single linear pass + proxy/tech threat summary)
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
          (define rx (hash-ref b 'x #f))
          (define ry (hash-ref b 'y #f))
          (define has-xy? (and (real? rx) (real? ry)))
          (define x (if has-xy? (if (flonum? rx) rx (fast-fl rx 0.0)) 0.0))
          (define y (if has-xy? (if (flonum? ry) ry (fast-fl ry 0.0)) 0.0))
          (define air? (airborne? b fl))
          (define val (or (fp-sym-meta-val meta) 0.0))
          (set! enemy-bldg-alive-cnt (fx+ enemy-bldg-alive-cnt 1))
          (when (> tag 0)
            (hash-set! enemy-by-tag tag b))
          (hash-inc! enemy-counts sym)
          (when has-xy?
            (define entry (fp-entry tag x y val 0.0 air? #t sym b fl))
            (grid-insert! enemy-all-cells x y entry)
            (set! enemy-all-rev (cons entry enemy-all-rev)))
          (when (fx> (fxand fl FLAG-TH) 0)
            (set! enemy-ths-rev (cons b enemy-ths-rev)))
          (when (and (fx> (fxand fl FLAG-DETECTOR-BLDG) 0) (unit-completed-fast? b))
            (set! enemy-detectors-rev (cons b enemy-detectors-rev)))
          (when (fx> (fxand fl FLAG-CLOAK-THREAT-SYM) 0)
            (set! ts-cloak-bldg-cnt (fx+ ts-cloak-bldg-cnt 1)))
          (when (fx> (fxand fl FLAG-ENEMY-PROD-BLDG) 0)
            (set! ts-enemy-prod-bldg-cnt (fx+ ts-enemy-prod-bldg-cnt 1)))
          (when (fx> (fxand fl FLAG-GAS-BLDG) 0)
            (set! ts-enemy-gas-bldg-cnt (fx+ ts-enemy-gas-bldg-cnt 1)))
          (when (fx> (fxand fl FLAG-ANTI-AIR) 0)
            (set! ts-enemy-aa-cnt (fx+ ts-enemy-aa-cnt 1)))
          (when (fx> (fxand fl FLAG-DROP-THREAT) 0)
            (set! ts-drop-cnt (fx+ ts-drop-cnt 1)))
          ;; Forward enemy Planetary Fortress or Bunker within 30.0t of own TownHalls
          ;; (checked outside FLAG-TH exclusion so Planetary Fortress is always caught).
          (when (and has-xy? (fx> th-xy-cnt 0) (not enemy-fort-near-30?)
                     (memq sym '(planetary-fortress bunker)))
            (define f-best-d2
              (let loop-fd ([i 0] [m +inf.0])
                (if (fx= i th-xy-cnt)
                    m
                    (let* ([dx (fl- x (flvector-ref th-xs i))]
                           [dy (fl- y (flvector-ref th-ys i))]
                           [d2 (fl+ (fl* dx dx) (fl* dy dy))])
                      (loop-fd (fx+ i 1) (if (fl< d2 m) d2 m))))))
            (when (fl<= f-best-d2 FP-PERIM-30-SQ)
              (set! enemy-fort-near-30? #t)))
          ;; Confirmed proxy production / cannon-rush building near own TH (<= 36.0t) & Nydus perimeter check
          (when (and has-xy? (fx> th-xy-cnt 0)
                     (fx= (fxand fl (fxior FLAG-TH FLAG-GAS-BLDG FLAG-CREEP-TUMOR)) 0))
            (define proxy-threat-bldg?
              (or (fx> (fxand fl MASK-PROXY-THREAT-BLDG) 0)
                  (memq sym '(pylon forge cybernetics-core))))
            (when (or proxy-threat-bldg? (eq? sym 'nydus-canal))
              (define b-best-d2
                (let loop-bd ([i 0] [m +inf.0])
                  (if (fx= i th-xy-cnt)
                      m
                      (let* ([dx (fl- x (flvector-ref th-xs i))]
                             [dy (fl- y (flvector-ref th-ys i))]
                             [d2 (fl+ (fl* dx dx) (fl* dy dy))])
                        (loop-bd (fx+ i 1) (if (fl< d2 m) d2 m))))))
              (when (and proxy-threat-bldg? (fl<= b-best-d2 FP-PERIM-36-SQ))
                (set! ts-proxy-bldg-cnt (fx+ ts-proxy-bldg-cnt 1)))
              ;; Nydus Worm / Nydus Canal emerging near an owned TownHall is an immediate home threat!
              (when (eq? sym 'nydus-canal)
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
                        (set! near-14? #t))))))))))
      (loop-eb (cdr bs))))

  ;; Early-game worker-rush TH perimeter promotion (W49-OPEN-1):
  ;; Hard-gated to < 3:30 (4704f), <= 4.0 local enemy combat supply, and zero forward
  ;; Planetary Fortress / Bunker / Siege Tank within 30.0t of own TownHalls so midgame
  ;; repairing SCVs at a proxy PF (#5186380) or late-game expansion Probes (#5187140)
  ;; never trigger early-game worker-rush defense.
  (define worker-rush-active?
    (and (fx< fr FP-WORKER-RUSH-MAX-FRAME)
         (fx>= worker-near-26-cnt 5) ; pro-data: >= 5 enemy workers within 26t = early worker rush
         (fl<= enemy-combat-sup-near-30 FP-WORKER-RUSH-MAX-ENEMY-COMBAT-SUP)
         (not enemy-fort-near-30?)))
  (when worker-rush-active?
    (set! near-40? #t)
    (set! near-38? #t)
    (set! near-26? #t)
    (when worker-near-14?
      (set! near-14? #t))
    (when (fl< worker-min-th-d2 min-th-d2)
      (set! min-th-d2 worker-min-th-d2))
    (set! within-38-rev (append worker-within-38-rev within-38-rev)))

  ;; Finalize grids & lists
  (define ally-ground-grid (finalize-grid ally-ground-cells ally-ground-rev))
  (define ally-all-grid (finalize-grid ally-all-cells ally-all-rev))
  (define enemy-ground-grid (finalize-grid enemy-ground-cells enemy-ground-rev))
  (define enemy-all-grid (finalize-grid enemy-all-cells enemy-all-rev))
  ;; Query only the opposing grid. The tag set also changes when a unit
  ;; moves across a scan boundary while the effect itself stays still.
  (when (pair? effects)
    (for ([e (in-list effects)])
      (define side (fp-scan-side e))
      (when side
        (fp-grid-for-each-within
         (if (eq? side 'ally) enemy-all-grid ally-all-grid)
         (hash-ref e 'x) (hash-ref e 'y) (fp-scan-radius e)
         (lambda (a _)
           (when (or (fx> (fxand (fp-entry-flags a) FLAG-CLOAKED) 0)
                     (fx> (unit-cloaked-level (fp-entry-unit a)) 0))
             (record-reveal! (fp-entry-tag a))))))))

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
             (and (fx> th-xy-cnt 0)
                  (let ([tx0 (flvector-ref th-xs 0)]
                        [ty0 (flvector-ref th-ys 0)])
                    (let loop-w ([ws ally-workers] [near-w 0])
                      (cond
                        [(fx>= near-w FP-HOME-ECON-MIN-WORKERS) #t]
                        [(null? ws) #f]
                        [else
                         (define w (car ws))
                         (define wx (hash-ref w 'x #f))
                         (define wy (hash-ref w 'y #f))
                         (if (and (real? wx) (real? wy))
                             (let* ([dx (fl- (if (flonum? wx) wx (fast-fl wx 0.0)) tx0)]
                                    [dy (fl- (if (flonum? wy) wy (fast-fl wy 0.0)) ty0)])
                               (loop-w (cdr ws)
                                       (if (fl<= (fl+ (fl* dx dx) (fl* dy dy)) FP-HOME-ECON-WORKER-RADIUS-SQ)
                                           (fx+ near-w 1)
                                           near-w)))
                             (loop-w (cdr ws) near-w))])))))))

  ;; Softest visible enemy base hint via O(enemy-ths) local grid scan (lowest combat+static-def value).
  (define softest-hint
    (if (null? enemy-ths)
        #f
        (let loop-et ([ets enemy-ths] [best-vec #f] [best-def +inf.0])
          (if (null? ets)
              best-vec
              (let* ([et (car ets)]
                     [rx (hash-ref et 'x #f)]
                     [ry (hash-ref et 'y #f)])
                (if (and (real? rx) (real? ry))
                    (let* ([ex (if (flonum? rx) rx (fast-fl rx 0.0))]
                           [ey (if (flonum? ry) ry (fast-fl ry 0.0))]
                           [etag (extract-tag et)]
                           [def-val 0.0])
                      (fp-grid-for-each-within
                       enemy-all-grid ex ey FP-SOFTEST-BASE-DEF-RADIUS
                       (lambda (e _d2)
                         (define fl (fp-entry-flags e))
                         (cond
                           [(fp-entry-bldg? e)
                            (when (fx> (fxand fl FLAG-STATIC-DEF) 0)
                              (set! def-val (fl+ def-val (fp-entry-val e))))]
                           [(fx= (fxand fl FLAG-NON-COMBAT) 0)
                            (set! def-val (fl+ def-val (fp-entry-val e)))]))
                       #:include-bldgs? #t)
                      (if (fl< def-val best-def)
                          (loop-et (cdr ets) (vector ex ey def-val etag) def-val)
                          (loop-et (cdr ets) best-vec best-def)))
                    (loop-et (cdr ets) best-vec best-def)))))))

  (define t-summary
    (threat-summary
     (or (fx> ts-cloak-unit-cnt 0) (fx> ts-cloak-bldg-cnt 0))
     ts-cloak-unit-cnt
     ts-cloak-bldg-cnt
     ts-air-combat-cnt
     ts-ground-atk-air-cnt
     ts-capital-air-cnt
     (fx> ts-capital-air-cnt 0)
     ts-siege-cnt
     (fx> ts-siege-cnt 0)
     worker-near-26-cnt
     worker-rush-active?
     ts-drop-cnt
     (fx> ts-drop-cnt 0)
     ts-proxy-bldg-cnt
     (fx> ts-proxy-bldg-cnt 0)
     ts-enemy-prod-bldg-cnt
     ts-enemy-gas-bldg-cnt
     ts-enemy-aa-cnt
     ts-enemy-caster-nonqueen?
     ally-bldg-under-attack?))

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
   (reverse ally-in-prog-bldgs-rev)
   (reverse dying-in-prog-rev)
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
   enemy-motion
   prismatic-alignment-tags
   shrouded-tags
   revealed-tags
   nova-tracks
   enemy-grenades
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
   t-summary
   (make-hasheqv)
   ;; The wire adapter supplies an all-visible stub when MapState is absent.
   (and (hash? map-grids)
        (hash-ref map-grids 'visibility-grid #f)
        (let ([ref (hash-ref map-grids 'visibility-ref #f)])
          (and (procedure? ref) (procedure-arity-includes? ref 2) ref)))
   (and (hash? map-grids)
        (let ([ref (hash-ref map-grids 'pathing-ref #f)])
          (and (procedure? ref) (procedure-arity-includes? ref 2) ref)))))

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

(define (fp-threat-summary fp)
  (frame-perception-threat-summary fp))

(define (fp-dying-in-progress-bldgs fp)
  (frame-perception-dying-in-progress-bldgs fp))

(define (fp-ally-in-prog-bldgs fp)
  (frame-perception-ally-in-prog-bldgs fp))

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

;; Pure Layer 1 supply-weighted mobile ally combat centroid `(values cx cy count)`.
;; Excludes base-bound Queens within 26t of owned TownHalls when non-Queen mobile
;; combat units exist so home inject Queens never drag forward army centroid back.
(define (fp-ally-combat-centroid fp [fallback-x 32.5] [fallback-y 32.5])
  (define fbx (fast-fl fallback-x 32.5))
  (define fby (fast-fl fallback-y 32.5))
  (if (not (frame-perception? fp))
      (values fbx fby 0)
      (let* ([ths (frame-perception-ally-ths fp)]
             [near-th-26?
              (lambda (ux uy)
                (let loop-th ([ts ths])
                  (cond
                    [(null? ts) #f]
                    [else
                     (define t (car ts))
                     (define tx (and (hash? t) (hash-ref t 'x #f)))
                     (define ty (and (hash? t) (hash-ref t 'y #f)))
                     (if (and (real? tx) (real? ty))
                         (let* ([dx (fl- ux (fast-fl tx 0.0))]
                                [dy (fl- uy (fast-fl ty 0.0))])
                           (if (fl<= (fl+ (fl* dx dx) (fl* dy dy)) FP-PERIM-26-SQ)
                               #t
                               (loop-th (cdr ts))))
                         (loop-th (cdr ts)))])))]
             [accumulate
              (lambda (skip-home-queens?)
                (let loop ([us (frame-perception-ally-combat-units fp)]
                           [wx 0.0] [wy 0.0] [ws 0.0] [cnt 0])
                  (cond
                    [(null? us) (values wx wy ws cnt)]
                    [else
                     (define u (car us))
                     (define rx (and (hash? u) (hash-ref u 'x #f)))
                     (define ry (and (hash? u) (hash-ref u 'y #f)))
                     (if (and (real? rx) (real? ry))
                         (let* ([ux (fast-fl rx fbx)]
                                [uy (fast-fl ry fby)]
                                [meta (extract-meta u)]
                                [sym (fp-sym-meta-canon meta)]
                                [w (flmax 0.5 (fast-fl (or (fp-sym-meta-sup meta) 1.0) 1.0))])
                           (if (and skip-home-queens?
                                    (eq? sym 'queen)
                                    (near-th-26? ux uy))
                               (loop (cdr us) wx wy ws cnt)
                               (loop (cdr us)
                                     (fl+ wx (fl* w ux))
                                     (fl+ wy (fl* w uy))
                                     (fl+ ws w)
                                     (fx+ cnt 1))))
                         (loop (cdr us) wx wy ws cnt))])))]
             [res-mob
              (let-values ([(wx wy ws cnt) (accumulate #t)])
                (if (and (fx> cnt 0) (fl> ws 0.0))
                    (vector (fl/ wx ws) (fl/ wy ws) cnt)
                    #f))])
        (if res-mob
            (values (vector-ref res-mob 0) (vector-ref res-mob 1) (vector-ref res-mob 2))
            (let-values ([(wx wy ws cnt) (accumulate #f)])
              (if (and (fx> cnt 0) (fl> ws 0.0))
                  (values (fl/ wx ws) (fl/ wy ws) cnt)
                  (values fbx fby 0)))))))

;; Count completed ally Rich Vespene geyser structures (`extractor-rich`,
;; `assimilator-rich`, `refinery-rich`, plus `is-rich?` / `tid=344` metadata).
(define (fp-rich-geyser? g)
  (and (hash? g)
       (or (memq (hash-ref g 'type #f) '(extractor-rich assimilator-rich refinery-rich))
           (memv (hash-ref g 'unit-type-id #f) '(1943 1994 1995 344))
           (eq? (hash-ref g 'rich-vespene? #f) #t))))

(define (fp-ally-rich-geyser-count fp)
  (if (not (frame-perception? fp))
      0
      (let ([by-sym (+ (fp-ally-count fp 'extractor-rich)
                       (fp-ally-count fp 'assimilator-rich)
                       (fp-ally-count fp 'refinery-rich))])
        (if (> by-sym 0)
            by-sym
            (let loop ([gs (frame-perception-ally-gas-bldgs fp)] [c 0])
              (cond
                [(null? gs) c]
                [else
                 (define g (car gs))
                 (loop (cdr gs) (if (fp-rich-geyser? g) (fx+ c 1) c))]))))))

;; =============================================================================
;; 8. Base Patch-Halving Depletion Horizon & Remaining-Resource Defense Spine
;; =============================================================================

(define (fl-insert-asc v sorted)
  (cond
    [(null? sorted) (list v)]
    [(fl<= v (car sorted)) (cons v sorted)]
    [else (cons (car sorted) (fl-insert-asc v (cdr sorted)))]))

(define (extract-patch-minerals mp)
  (if (not (hash? mp))
      0.0
      (let ([mc (hash-ref mp 'mineral-contents #f)])
        (cond
          [(real? mc) (flmax 0.0 (fast-fl mc 0.0))]
          [else
           (define m2 (hash-ref mp 'minerals #f))
           (cond
             [(real? m2) (flmax 0.0 (fast-fl m2 0.0))]
             [else
              (define c (hash-ref mp 'contents #f))
              (if (and (real? c)
                       (not (real? (hash-ref mp 'vespene-contents #f)))
                       (not (memq (hash-ref mp 'type #f)
                                  '(vespene-geyser rich-vespene-geyser space-platform-geyser
                                    protoss-vespene-geyser purifier-vespene-geyser shakuras-vespene-geyser
                                    extractor assimilator refinery
                                    extractor-rich assimilator-rich refinery-rich))))
                  (flmax 0.0 (fast-fl c 0.0))
                  0.0)])]))))

(define (has-explicit-vespene-key? g)
  (and (hash? g)
       (or (real? (hash-ref g 'vespene-contents #f))
           (real? (hash-ref g 'gas-contents #f))
           (real? (hash-ref g 'vespene #f))
           (and (real? (hash-ref g 'contents #f))
                (not (real? (hash-ref g 'mineral-contents #f)))
                (not (real? (hash-ref g 'minerals #f)))))))

(define (extract-geyser-vespene g)
  (if (not (hash? g))
      0.0
      (let ([vc (hash-ref g 'vespene-contents #f)])
        (cond
          [(real? vc) (flmax 0.0 (fast-fl vc 0.0))]
          [else
           (define gc (or (hash-ref g 'gas-contents #f)
                          (hash-ref g 'vespene #f)))
           (cond
             [(real? gc) (flmax 0.0 (fast-fl gc 0.0))]
             [else
              (define c (hash-ref g 'contents #f))
              (if (and (real? c)
                       (not (real? (hash-ref g 'mineral-contents #f)))
                       (not (real? (hash-ref g 'minerals #f))))
                  (flmax 0.0 (fast-fl c 0.0))
                  0.0)])]))))

(define (th-nearby-workers-13 fp th tx ty)
  (define ws (frame-perception-ally-workers fp))
  (if (pair? ws)
      (let loop ([rem ws] [cnt 0])
        (if (null? rem)
            cnt
            (let* ([w (car rem)]
                   [rx (and (hash? w) (hash-ref w 'x #f))]
                   [ry (and (hash? w) (hash-ref w 'y #f))])
              (if (and (real? rx) (real? ry))
                  (let* ([dx (fl- (fast-fl rx 0.0) tx)]
                         [dy (fl- (fast-fl ry 0.0) ty)])
                    (loop (cdr rem)
                          (if (fl<= (fl+ (fl* dx dx) (fl* dy dy)) FP-WORKER-MINING-RADIUS-SQ)
                              (fx+ cnt 1)
                              cnt)))
                  (loop (cdr rem) cnt)))))
      (fxmax 0 (fast-int (and (hash? th) (hash-ref th 'assigned-harvesters 0)) 0))))

(define (co-located-th? tx ty seen-pts)
  (let loop ([pts seen-pts])
    (cond
      [(null? pts) #f]
      [else
       (define p (car pts))
       (define dx (fl- tx (car p)))
       (define dy (fl- ty (cdr p)))
       (if (fl<= (fl+ (fl* dx dx) (fl* dy dy)) FP-MACRO-TH-DEDUP-RADIUS-SQ)
           #t
           (loop (cdr pts)))])))

;; Sum the lower-half / small (`<= 900M`) patches from an ascending patch list.
(define (sum-small-or-lower-half-patches sorted-asc)
  (let loop ([ps sorted-asc] [idx 0] [le900-sum 0.0] [le900-cnt 0] [low4-sum 0.0])
    (if (or (null? ps) (fx>= idx 4))
        (if (fx> le900-cnt 0) le900-sum low4-sum)
        (let ([c (car ps)])
          (loop (cdr ps)
                (fx+ idx 1)
                (if (fl<= c FP-SMALL-PATCH-CAP) (fl+ le900-sum c) le900-sum)
                (if (fl<= c FP-SMALL-PATCH-CAP) (fx+ le900-cnt 1) le900-cnt)
                (fl+ low4-sum c))))))

(define *fp-half-depletion-memo-table* (make-weak-hasheq))

;; Exact `900M/1800M` patch-halving depletion horizon across owned bases:
;; Returns `(values min-half-deplete-sec expiring-base-count total-remaining-minerals)`.
(define (fp-ally-ths-xy-sig ths)
  (let loop ([ls ths] [acc 0] [cnt 0]) ; physics: 0 initial hash accumulator
    (if (null? ls)
        (bitwise-xor acc (* 1009 cnt)) ; governor-param: 1009 TownHall count hash multiplier
        (let* ([th (car ls)]
               [rx (and (hash? th) (hash-ref th 'x #f))]
               [ry (and (hash? th) (hash-ref th 'y #f))])
          (if (and (real? rx) (real? ry))
              (loop (cdr ls)
                    (bitwise-xor acc
                                 (+ (* 131 (fl->exact-integer (flround (fl* 2.0 (fast-fl rx 0.0))))) ; physics: 0.5t lattice X
                                    (fl->exact-integer (flround (fl* 2.0 (fast-fl ry 0.0)))))) ; physics: 0.5t lattice Y
                    (add1 cnt))
              (loop (cdr ls) acc cnt))))))

(define (fp-base-half-depletion-horizon-sec fp [mineral-patches '()])
  (if (or (not (frame-perception? fp))
          (not (list? mineral-patches))
          (null? mineral-patches))
      (values +inf.0 0 0.0)
      (let* ([th-sig (fp-ally-ths-xy-sig (frame-perception-ally-ths fp))]
             [cached (hash-ref *fp-half-depletion-memo-table* mineral-patches #f)])
        (if (and (vector? cached) (= (vector-ref cached 0) th-sig))
            (values (vector-ref cached 1) (vector-ref cached 2) (vector-ref cached 3))
            (let-values ([(t0 e0 m0) (fp-base-half-depletion-horizon-sec/compute fp mineral-patches)])
              (hash-set! *fp-half-depletion-memo-table* mineral-patches (vector th-sig t0 e0 m0))
              (values t0 e0 m0))))))

(define (fp-base-half-depletion-horizon-sec/compute fp mineral-patches)
  (let ([counted-mp (make-hasheq)])
        (let loop-th ([ths (frame-perception-ally-ths fp)]
                      [seen-pts '()]
                      [min-tau +inf.0]
                      [expiring-cnt 0]
                      [tot-min 0.0])
          (if (null? ths)
              (values min-tau expiring-cnt tot-min)
              (let* ([th (car ths)]
                     [rx (and (hash? th) (hash-ref th 'x #f))]
                     [ry (and (hash? th) (hash-ref th 'y #f))])
                (if (not (and (real? rx) (real? ry)))
                    (loop-th (cdr ths) seen-pts min-tau expiring-cnt tot-min)
                    (let ([tx (fast-fl rx 0.0)]
                          [ty (fast-fl ry 0.0)])
                      (if (co-located-th? tx ty seen-pts)
                          (loop-th (cdr ths) seen-pts min-tau expiring-cnt tot-min)
                          (let-values ([(sorted-cs added-min)
                                        (let loop-mp ([mps mineral-patches]
                                                      [acc-sorted '()]
                                                      [acc-add 0.0])
                                          (if (null? mps)
                                              (values acc-sorted acc-add)
                                              (let* ([mp (car mps)]
                                                     [mx (and (hash? mp) (hash-ref mp 'x #f))]
                                                     [my (and (hash? mp) (hash-ref mp 'y #f))]
                                                     [mc (extract-patch-minerals mp)])
                                                (if (and (fl> mc 0.0) (real? mx) (real? my))
                                                    (let* ([dx (fl- (fast-fl mx 0.0) tx)]
                                                           [dy (fl- (fast-fl my 0.0) ty)])
                                                      (if (fl<= (fl+ (fl* dx dx) (fl* dy dy))
                                                                FP-MINERAL-LINE-RADIUS-SQ)
                                                          (let ([fresh? (not (hash-ref counted-mp mp #f))])
                                                            (when fresh?
                                                              (hash-set! counted-mp mp #t))
                                                            (loop-mp (cdr mps)
                                                                     (fl-insert-asc mc acc-sorted)
                                                                     (if fresh? (fl+ acc-add mc) acc-add)))
                                                          (loop-mp (cdr mps) acc-sorted acc-add)))
                                                    (loop-mp (cdr mps) acc-sorted acc-add)))))])
                            (define near-w (th-nearby-workers-13 fp th tx ty))
                            (define active-mining?
                              (and (pair? sorted-cs)
                                   (fx>= near-w 4))) ; physics: >= 4 nearby workers marks active mining base
                            (define tau-b
                              (if active-mining?
                                  (let* ([small-sum (sum-small-or-lower-half-patches sorted-cs)]
                                         [capped-w (exact->inexact (fxmin 16 near-w))] ; physics: 16 optimal mineral workers/base
                                         [rate (flmax FP-MIN-HARVEST-RATE-SEC
                                                      (fl* FP-WORKER-MINERAL-RATE-SEC capped-w))]) ; physics: ~0.94 M/sec per LotV mineral worker
                                    (fl/ small-sum rate))
                                  +inf.0))
                            (loop-th (cdr ths)
                                     (cons (cons tx ty) seen-pts)
                                     (if (fl< tau-b min-tau) tau-b min-tau)
                                     (if (fl<= tau-b FP-HALF-DEPLETE-LEAD-SEC) ; physics: 71s CC/Nexus build + 14s worker transfer
                                         (fx+ expiring-cnt 1)
                                         expiring-cnt)
                                     (fl+ tot-min added-min)))))))))))

;; Per-TownHall remaining mining value (`remaining_minerals + 2.0 * remaining_gas`),
;; optionally deduplicating patches/geysers across owned bases when `counted-obj` is given.
(define FP-TH-MINING-VAL-MEMO-HT (make-weak-hasheq))

(define (compute-th-remaining-mining-val/raw fp th tx ty mineral-patches geysers counted-obj)
  (define has-patches? (and (list? mineral-patches) (pair? mineral-patches)))
  (define rem-min
    (if has-patches?
        (let loop-mp ([mps mineral-patches] [acc 0.0])
          (if (null? mps)
              acc
              (let* ([mp (car mps)]
                     [mx (and (hash? mp) (hash-ref mp 'x #f))]
                     [my (and (hash? mp) (hash-ref mp 'y #f))]
                     [mc (extract-patch-minerals mp)])
                (if (and (fl> mc 0.0) (real? mx) (real? my))
                    (let* ([dx (fl- (fast-fl mx 0.0) tx)]
                           [dy (fl- (fast-fl my 0.0) ty)])
                      (if (fl<= (fl+ (fl* dx dx) (fl* dy dy)) FP-MINERAL-LINE-RADIUS-SQ)
                          (if counted-obj
                              (if (hash-ref counted-obj mp #f)
                                  (loop-mp (cdr mps) acc)
                                  (begin
                                    (hash-set! counted-obj mp #t)
                                    (loop-mp (cdr mps) (fl+ acc mc))))
                              (loop-mp (cdr mps) (fl+ acc mc)))
                          (loop-mp (cdr mps) acc)))
                    (loop-mp (cdr mps) acc)))))
        (let ([capped-w (exact->inexact (fxmin 16 (th-nearby-workers-13 fp th tx ty)))]) ; physics: 16 worker saturation cap
          (fl* FP-FALLBACK-VAL-PER-WORKER capped-w))))
  (define-values (ally-gas-sum covered-gas-pts)
    (let loop-gb ([gbs (frame-perception-ally-gas-bldgs fp)] [acc 0.0] [pts '()])
      (if (null? gbs)
          (values acc pts)
          (let* ([gb (car gbs)]
                 [gx (and (hash? gb) (hash-ref gb 'x #f))]
                 [gy (and (hash? gb) (hash-ref gb 'y #f))])
            (if (and (real? gx) (real? gy))
                (let* ([fgx (fast-fl gx 0.0)]
                       [fgy (fast-fl gy 0.0)]
                       [dx (fl- fgx tx)]
                       [dy (fl- fgy ty)])
                  (if (fl<= (fl+ (fl* dx dx) (fl* dy dy)) FP-MINERAL-LINE-RADIUS-SQ)
                      (let ([has-v? (has-explicit-vespene-key? gb)]
                            [vc (extract-geyser-vespene gb)])
                        (if counted-obj
                            (if (hash-ref counted-obj gb #f)
                                (loop-gb (cdr gbs) acc (if has-v? (cons (cons fgx fgy) pts) pts))
                                (begin
                                  (hash-set! counted-obj gb #t)
                                  (loop-gb (cdr gbs)
                                           (fl+ acc vc)
                                           (if has-v? (cons (cons fgx fgy) pts) pts))))
                            (loop-gb (cdr gbs)
                                     (fl+ acc vc)
                                     (if has-v? (cons (cons fgx fgy) pts) pts))))
                      (loop-gb (cdr gbs) acc pts)))
                (loop-gb (cdr gbs) acc pts))))))
  (define extra-geyser-sum
    (if (not (and (list? geysers) (pair? geysers)))
        0.0
        (let loop-g ([gs geysers] [acc 0.0])
          (if (null? gs)
              acc
              (let* ([g (car gs)]
                     [gx (and (hash? g) (hash-ref g 'x #f))]
                     [gy (and (hash? g) (hash-ref g 'y #f))]
                     [vc (extract-geyser-vespene g)])
                (if (and (fl> vc 0.0) (real? gx) (real? gy))
                    (let* ([fgx (fast-fl gx 0.0)]
                           [fgy (fast-fl gy 0.0)]
                           [dx (fl- fgx tx)]
                           [dy (fl- fgy ty)]
                           [already-bldg?
                            (let loop-p ([ps covered-gas-pts])
                              (cond
                                [(null? ps) #f]
                                [else
                                 (define p (car ps))
                                 (define pdx (fl- fgx (car p)))
                                 (define pdy (fl- fgy (cdr p)))
                                 (if (fl<= (fl+ (fl* pdx pdx) (fl* pdy pdy)) 4.0) ; physics: 2.0t^2 same-geyser overlap
                                     #t
                                     (loop-p (cdr ps)))]))])
                      (if (and (not already-bldg?)
                               (fl<= (fl+ (fl* dx dx) (fl* dy dy)) FP-MINERAL-LINE-RADIUS-SQ))
                          (if counted-obj
                              (if (hash-ref counted-obj g #f)
                                  (loop-g (cdr gs) acc)
                                  (begin
                                    (hash-set! counted-obj g #t)
                                    (loop-g (cdr gs) (fl+ acc vc))))
                              (loop-g (cdr gs) (fl+ acc vc)))
                          (loop-g (cdr gs) acc)))
                    (loop-g (cdr gs) acc)))))))
  (fl+ rem-min (fl* 2.0 (fl+ ally-gas-sum extra-geyser-sum))))

(define (compute-th-remaining-mining-val fp th tx ty mineral-patches geysers counted-obj)
  (if (or counted-obj (not (frame-perception? fp)))
      (compute-th-remaining-mining-val/raw fp th tx ty mineral-patches geysers counted-obj)
      (let* ([sub-ht (hash-ref! FP-TH-MINING-VAL-MEMO-HT fp (lambda () (make-hash)))]
             [mkey (list (fl->exact-integer (flround (fl* 2.0 tx))) ; physics: 0.5t lattice TownHall X key
                         (fl->exact-integer (flround (fl* 2.0 ty))) ; physics: 0.5t lattice TownHall Y key
                         (if (list? mineral-patches) (length mineral-patches) 0) ; physics: patch count discriminator
                         (if (list? geysers) (length geysers) 0))]) ; physics: geyser count discriminator
        (hash-ref! sub-ht mkey
                   (lambda ()
                     (compute-th-remaining-mining-val/raw fp th tx ty mineral-patches geysers #f))))))

;; Total `remaining_minerals + 2.0 * remaining_gas` across owned bases.
(define (fp-ally-remaining-mining-value fp [mineral-patches '()] [geysers '()])
  (if (not (frame-perception? fp))
      0.0
      (let ([counted-obj (make-hasheq)])
        (let loop ([ths (frame-perception-ally-ths fp)]
                   [seen-pts '()]
                   [tot 0.0])
          (if (null? ths)
              tot
              (let* ([th (car ths)]
                     [rx (and (hash? th) (hash-ref th 'x #f))]
                     [ry (and (hash? th) (hash-ref th 'y #f))])
                (if (not (and (real? rx) (real? ry)))
                    (loop (cdr ths) seen-pts tot)
                    (let ([tx (fast-fl rx 0.0)]
                          [ty (fast-fl ry 0.0)])
                      (if (co-located-th? tx ty seen-pts)
                          (loop (cdr ths) seen-pts tot)
                          (let ([v (compute-th-remaining-mining-val
                                    fp th tx ty mineral-patches geysers counted-obj)])
                            (loop (cdr ths)
                                  (cons (cons tx ty) seen-pts)
                                  (fl+ tot v))))))))))))

;; Remaining-resource-weighted defense centroid `(values cx cy active-mining-base-count)`,
;; ignoring mined-out `< 150` value bases whenever `>= 1` non-depleted base exists.
(define (fp-active-mining-defense-centroid fp [mineral-patches '()]
                                           #:fallback-x [fbx 32.5]
                                           #:fallback-y [fby 32.5])
  (define fx0 (fast-fl fbx 32.5))
  (define fy0 (fast-fl fby 32.5))
  (if (not (frame-perception? fp))
      (values fx0 fy0 0)
      (let loop-th ([ths (frame-perception-ally-ths fp)]
                    [seen-pts '()]
                    [act-wx 0.0] [act-wy 0.0] [act-w 0.0] [act-cnt 0]
                    [all-sx 0.0] [all-sy 0.0] [all-cnt 0])
        (if (null? ths)
            (cond
              [(and (fx> act-cnt 0) (fl> act-w 0.0))
               (values (fl/ act-wx act-w) (fl/ act-wy act-w) act-cnt)]
              [(fx> all-cnt 0)
               (define fc (exact->inexact all-cnt))
               (values (fl/ all-sx fc) (fl/ all-sy fc) 0)]
              [else
               (values fx0 fy0 0)])
            (let* ([th (car ths)]
                   [rx (and (hash? th) (hash-ref th 'x #f))]
                   [ry (and (hash? th) (hash-ref th 'y #f))])
              (if (not (and (real? rx) (real? ry)))
                  (loop-th (cdr ths) seen-pts act-wx act-wy act-w act-cnt all-sx all-sy all-cnt)
                  (let ([tx (fast-fl rx fx0)]
                        [ty (fast-fl ry fy0)])
                    (if (co-located-th? tx ty seen-pts)
                        (loop-th (cdr ths) seen-pts act-wx act-wy act-w act-cnt all-sx all-sy all-cnt)
                        (let ([val (compute-th-remaining-mining-val
                                    fp th tx ty mineral-patches '() #f)])
                          (if (fl>= val FP-DEPLETED-BASE-MIN-VAL) ; physics: >= 150 remaining value = non-depleted
                              (loop-th (cdr ths)
                                       (cons (cons tx ty) seen-pts)
                                       (fl+ act-wx (fl* val tx))
                                       (fl+ act-wy (fl* val ty))
                                       (fl+ act-w val)
                                       (fx+ act-cnt 1)
                                       (fl+ all-sx tx)
                                       (fl+ all-sy ty)
                                       (fx+ all-cnt 1))
                              (loop-th (cdr ths)
                                       (cons (cons tx ty) seen-pts)
                                       act-wx act-wy act-w act-cnt
                                       (fl+ all-sx tx)
                                       (fl+ all-sy ty)
                                       (fx+ all-cnt 1))))))))))))

;; Active-mining frontier anchor `(cons fx fy)`: picks the owned TownHall with `>= 600`
;; remaining value (or highest remaining value when all `< 600`) closest to `(enemy-x, enemy-y)`
;; and steps `7.0t` toward `(enemy-x, enemy-y)`.
(define (fp-active-mining-frontier-anchor fp enemy-x enemy-y [mineral-patches '()])
  (define ex (fast-fl enemy-x 167.5))
  (define ey (fast-fl enemy-y 167.5))
  (if (not (frame-perception? fp))
      (cons 32.5 32.5)
      (let loop-th ([ths (frame-perception-ally-ths fp)]
                    [seen-pts '()]
                    [best-act-x 0.0] [best-act-y 0.0] [best-act-d2 +inf.0] [has-act? #f]
                    [best-val-x 0.0] [best-val-y 0.0] [best-val -1.0] [best-val-d2 +inf.0])
        (if (null? ths)
            (cond
              [(and (not has-act?) (fl< best-val 0.0))
               (let-values ([(cx cy _cnt) (fp-ally-combat-centroid fp 32.5 32.5)])
                 (cons cx cy))]
              [else
               (define bx (if has-act? best-act-x best-val-x))
               (define by (if has-act? best-act-y best-val-y))
               (define dx (fl- ex bx))
               (define dy (fl- ey by))
               (define d (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))
               (if (fl<= d 1e-6)
                   (cons bx by)
                   (let ([step (flmin FP-FRONTIER-ANCHOR-STEP d)]) ; physics: 7.0t forward defense buffer
                     (cons (fl+ bx (fl* step (fl/ dx d)))
                           (fl+ by (fl* step (fl/ dy d))))))])
            (let* ([th (car ths)]
                   [rx (and (hash? th) (hash-ref th 'x #f))]
                   [ry (and (hash? th) (hash-ref th 'y #f))])
              (if (not (and (real? rx) (real? ry)))
                  (loop-th (cdr ths) seen-pts
                           best-act-x best-act-y best-act-d2 has-act?
                           best-val-x best-val-y best-val best-val-d2)
                  (let ([tx (fast-fl rx 32.5)]
                        [ty (fast-fl ry 32.5)])
                    (if (co-located-th? tx ty seen-pts)
                        (loop-th (cdr ths) seen-pts
                                 best-act-x best-act-y best-act-d2 has-act?
                                 best-val-x best-val-y best-val best-val-d2)
                        (let* ([val (compute-th-remaining-mining-val
                                     fp th tx ty mineral-patches '() #f)]
                               [dx (fl- ex tx)]
                               [dy (fl- ey ty)]
                               [d2 (fl+ (fl* dx dx) (fl* dy dy))]
                               [upd-act?
                                (and (fl>= val FP-FRONTIER-ACTIVE-MIN-VAL) ; physics: >= 600 remaining value = active frontier base
                                     (fl< d2 best-act-d2))]
                               [upd-val?
                                (or (fl> val (fl+ best-val 1e-6))
                                    (and (fl<= (flabs (fl- val best-val)) 1e-6)
                                         (fl< d2 best-val-d2)))])
                          (loop-th (cdr ths)
                                   (cons (cons tx ty) seen-pts)
                                   (if upd-act? tx best-act-x)
                                   (if upd-act? ty best-act-y)
                                   (if upd-act? d2 best-act-d2)
                                   (or has-act? upd-act?)
                                   (if upd-val? tx best-val-x)
                                   (if upd-val? ty best-val-y)
                                   (if upd-val? val best-val)
                                   (if upd-val? d2 best-val-d2)))))))))))
