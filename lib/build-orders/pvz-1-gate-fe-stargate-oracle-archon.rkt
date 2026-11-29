#lang typed/racket/base

;; =============================================================================
;; `lib/build-orders/pvz-1-gate-fe-stargate-oracle-archon.rkt`
;; PvZ: 19-Nexus 1-Gate FE into 141s Stargate Chrono Oracle -> 3:50 3rd Nexus
;;      -> Twilight/Forge -> Charge/Archon/Psi-Storm (81% Pro Modal PvZ Opener)
;; =============================================================================

(require "../sc2-types.rkt")

(provide PvZ-BUILD-ORDER
         PvZ-UNIT-BENCHMARKS)

(: PvZ-BUILD-ORDER build-order-spec)
(define PvZ-BUILD-ORDER
  (build-order-spec
   'PvZ
   'Protoss
   "19-Nexus Stargate Oracle into 3-Base Charge/Archon/Storm"
   'stargate-oracle-archon
   "Authentic 81% pro PvZ 19-Nexus Gateway expand into Adept scout, 141s Stargate Chrono Oracle, 3:50 3rd Nexus, Twilight/Forge Charge +1, and Archon/Storm."
   (list
    ;; 14-25 1-Gate 19-Nexus -> Cyber Core -> Adept -> 141s Stargate
    (pro-bo-goal 'build    'pylon                    1 14 #f                17.5)  ;; 0:18
    (pro-bo-goal 'build    'gateway                  1 16 'pylon            41.1)  ;; 0:41
    (pro-bo-goal 'build    'assimilator              1 16 'pylon            46.8)  ;; 0:47
    (pro-bo-goal 'expand   'nexus                    2 19 #f                86.2)  ;; 1:26 (19-Nexus!)
    (pro-bo-goal 'build    'cybernetics-core         1 19 'gateway          95.0)  ;; 1:35
    (pro-bo-goal 'build    'assimilator              2 21 'cybernetics-core 103.7) ;; 1:44
    (pro-bo-goal 'build    'pylon                    2 21 'cybernetics-core 111.5) ;; 1:52
    (pro-bo-goal 'train    'adept                    1 23 'cybernetics-core 128.0) ;; 2:08
    (pro-bo-goal 'research 'warp-gate-research       1 24 'cybernetics-core 134.0) ;; 2:14
    (pro-bo-goal 'build    'stargate                 1 25 'cybernetics-core 141.0) ;; 2:21 (Pro 141s Stargate!)
    ;; 29-54 Chrono Oracle -> 3:50 (230s) 3rd Nexus -> Twilight + Forge
    (pro-bo-goal 'train    'oracle                   1 29 'stargate         172.0) ;; 2:52 (Chrono Oracle #1!)
    (pro-bo-goal 'train    'adept                    2 33 'cybernetics-core 186.0) ;; 3:06
    (pro-bo-goal 'train    'oracle                   2 37 'stargate         212.0) ;; 3:32 (Safety/Stasis Oracle #2)
    (pro-bo-goal 'expand   'nexus                    3 40 'stargate         230.0) ;; 3:50 (Pro 3rd Nexus!)
    (pro-bo-goal 'build    'twilight-council         1 44 'cybernetics-core 242.0) ;; 4:02
    (pro-bo-goal 'build    'forge                    1 46 'cybernetics-core 250.0) ;; 4:10
    (pro-bo-goal 'build    'gateway                  2 48 'cybernetics-core 258.0) ;; 4:18
    (pro-bo-goal 'build    'gateway                  3 50 'cybernetics-core 262.0) ;; 4:22
    (pro-bo-goal 'build    'assimilator              3 52 'stargate         268.0) ;; 4:28
    (pro-bo-goal 'build    'assimilator              4 54 'stargate         274.0) ;; 4:34
    ;; 56-96 Post-275s Robo + Charge +1 + Templar Archive -> Archon/Storm & 4th Nexus
    (pro-bo-goal 'build    'robotics-facility        1 56 'cybernetics-core 280.0) ;; 4:40 (after 275s Stargate window)
    (pro-bo-goal 'research 'charge                   1 58 'twilight-council 286.0) ;; 4:46
    (pro-bo-goal 'research 'protoss-ground-weapons-1 1 60 'forge            294.0) ;; 4:54
    (pro-bo-goal 'build    'templar-archive          1 64 'twilight-council 308.0) ;; 5:08
    (pro-bo-goal 'build    'gateway                  4 68 'cybernetics-core 322.0) ;; 5:22
    (pro-bo-goal 'build    'gateway                  5 72 'cybernetics-core 332.0) ;; 5:32
    (pro-bo-goal 'build    'gateway                  6 76 'cybernetics-core 342.0) ;; 5:42
    (pro-bo-goal 'train    'high-templar             2 78 'templar-archive  348.0) ;; 5:48
    (pro-bo-goal 'morph    'archon                   2 80 'templar-archive  358.0) ;; 5:58
    (pro-bo-goal 'research 'psi-storm                1 84 'templar-archive  372.0) ;; 6:12
    (pro-bo-goal 'build    'gateway                  7 88 'cybernetics-core 390.0) ;; 6:30
    (pro-bo-goal 'build    'gateway                  8 90 'cybernetics-core 400.0) ;; 6:40
    (pro-bo-goal 'expand   'nexus                    4 94 'templar-archive  420.0)) ;; 7:00 (4th Base Macro!)
   ;; Empirical pro 4+ base macro supply checkpoints: (minute . (workers . army-supply))
   '((1 . (17.0 .  1.0))
     (2 . (21.0 .  1.0))
     (3 . (29.0 .  6.0))
     (4 . (39.0 . 14.0))
     (5 . (50.0 . 20.0))
     (6 . (61.0 . 28.0))
     (7 . (67.0 . 40.0))
     (8 . (70.0 . 58.0))
     (9 . (70.0 . 78.0))
     (10 . (70.0 . 96.0)))
   ;; Empirical pro unit production timings (Faster LotV sec)
   (list
    (pro-unit-timing 'adept        1 23 136.0 'cybernetics-core)  ;; 2:16
    (pro-unit-timing 'oracle       1 29 195.0 'stargate)          ;; 3:15
    (pro-unit-timing 'adept        2 34 202.0 'cybernetics-core)  ;; 3:22
    (pro-unit-timing 'oracle       2 40 232.0 'stargate)          ;; 3:52
    (pro-unit-timing 'warp-prism   1 60 302.0 'robotics-facility) ;; 5:02
    (pro-unit-timing 'observer     1 64 314.0 'robotics-facility) ;; 5:14
    (pro-unit-timing 'immortal     2 72 345.0 'robotics-facility) ;; 5:45
    (pro-unit-timing 'archon       2 80 358.0 'templar-archive)   ;; 5:58
    (pro-unit-timing 'high-templar 4 92 405.0 'templar-archive))  ;; 6:45
   ;; Empirical pro upgrade start -> complete timings (Faster LotV sec)
   (list
    (pro-upgrade-timing 'warp-gate-research       134.0 234.0 24 'cybernetics-core) ;; 2:14 -> 3:54
    (pro-upgrade-timing 'charge                   286.0 386.0 58 'twilight-council) ;; 4:46 -> 6:26
    (pro-upgrade-timing 'protoss-ground-weapons-1 294.0 422.0 60 'forge)            ;; 4:54 -> 7:02
    (pro-upgrade-timing 'psi-storm                372.0 451.0 84 'templar-archive)  ;; 6:12 -> 7:31
    (pro-upgrade-timing 'protoss-ground-weapons-2 425.0 578.0 98 'forge))))          ;; 7:05 -> 9:38

;; Full 1..8+ min pro unit composition benchmarks (PvZ) covering Stargate Oracle -> Archon/Charge/Immortal/Storm.
(: PvZ-UNIT-BENCHMARKS (Listof pro-unit-timing))
(define PvZ-UNIT-BENCHMARKS
  (list
   (pro-unit-timing 'adept        2 28 140.6 'cybernetics-core)
   (pro-unit-timing 'oracle       1 32 195.0 'stargate)
   (pro-unit-timing 'oracle       2 40 232.0 'stargate)
   (pro-unit-timing 'stalker      2 46 250.0 'cybernetics-core)
   (pro-unit-timing 'sentry       2 52 270.0 'cybernetics-core)
   (pro-unit-timing 'warp-prism   1 60 302.0 'robotics-facility)
   (pro-unit-timing 'observer     1 64 314.0 'robotics-facility)
   (pro-unit-timing 'zealot       6 70 335.0 'gateway)
   (pro-unit-timing 'immortal     2 74 348.0 'robotics-facility)
   (pro-unit-timing 'archon       2 80 358.0 'templar-archive)
   (pro-unit-timing 'high-templar 4 92 405.0 'templar-archive)
   (pro-unit-timing 'immortal     4 98 420.0 'robotics-facility)
   (pro-unit-timing 'zealot      14 114 455.0 'gateway)
   (pro-unit-timing 'archon       4 126 475.0 'templar-archive)
   (pro-unit-timing 'immortal     6 134 488.0 'robotics-facility)
   (pro-unit-timing 'high-templar 6 144 498.0 'templar-archive)
   (pro-unit-timing 'observer     2 150 505.0 'robotics-facility)
   (pro-unit-timing 'warp-prism   2 154 510.0 'robotics-facility)))
