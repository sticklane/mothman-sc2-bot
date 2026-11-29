#lang typed/racket/base

;; =============================================================================
;; `lib/build-orders/zvt-16-hatch-macro-roach-ravager.rkt`
;; ZvT: 16 Hatch / 3-Base Queen-Ling-Bane into Hydra-Lurker-Viper Macro
;;      (Zero blind 249.7s Roach Warren so post-speed G* pulls gas naturally;
;;       +1/+1 Melee/Carapace priority vs Bio; Hive Seismic Spines + Talons)
;; =============================================================================

(require "../sc2-types.rkt")

(provide ZvT-BUILD-ORDER
         ZvT-UNIT-BENCHMARKS)

(: ZvT-BUILD-ORDER build-order-spec)
(define ZvT-BUILD-ORDER
  (build-order-spec
   'ZvT
   'Zerg
   "16 Hatch / 3-Base Ling-Bane-Hydra-Lurker"
   'ling-bane-hydra
   "Standard 16-Hatch 3-base Queen-Speedling macro without blind Roach Warren, +1/+1 Melee/Carapace, and Hive Lurker Seismic Spines."
   (list
    ;; 13-22 Standard 16 Hatch / 18 Gas / 17 Pool -> Ling Speed
    (pro-bo-goal 'train    'overlord               2 13 #f                  12.8) ;; 0:13
    (pro-bo-goal 'expand   'hatchery               2 16 #f                  52.9) ;; 0:53
    (pro-bo-goal 'build    'extractor              1 17 #f                  68.0) ;; 1:08
    (pro-bo-goal 'build    'spawning-pool          1 17 #f                  71.1) ;; 1:11
    (pro-bo-goal 'train    'overlord               3 19 #f                 100.1) ;; 1:40
    (pro-bo-goal 'train    'queen                  2 20 'spawning-pool     124.8) ;; 2:05
    (pro-bo-goal 'train    'zergling               4 20 'spawning-pool     125.2) ;; 2:05
    (pro-bo-goal 'research 'metabolic-boost        1 22 'spawning-pool     140.8) ;; 2:21
    ;; 30-50 3rd Hatchery (~2:44), Queens #3-#5 (0G mineral sink -> G* naturally pulls gas!), then BaneNest + Lair
    (pro-bo-goal 'expand   'hatchery               3 30 'spawning-pool     164.4) ;; 2:44
    (pro-bo-goal 'train    'queen                  3 32 'spawning-pool     172.8) ;; 2:53
    (pro-bo-goal 'train    'queen                  4 36 'spawning-pool     215.7) ;; 3:36
    (pro-bo-goal 'train    'queen                  5 40 'spawning-pool     236.0) ;; 3:56
    (pro-bo-goal 'build    'extractor              2 42 'spawning-pool     242.0) ;; 4:02
    (pro-bo-goal 'build    'baneling-nest          1 44 'spawning-pool     255.0) ;; 4:15
    (pro-bo-goal 'morph    'lair                   1 46 'spawning-pool     268.0) ;; 4:28
    (pro-bo-goal 'build    'extractor              3 48 'spawning-pool     278.0) ;; 4:38
    ;; 52-116 Dual Evo +1/+1 Melee/Carapace, 4th Hatchery, Hydra/Lurker Den & Hive Seismic Spines
    (pro-bo-goal 'build    'evolution-chamber      1 52 'spawning-pool     290.0) ;; 4:50
    (pro-bo-goal 'build    'evolution-chamber      2 54 'spawning-pool     296.0) ;; 4:56
    (pro-bo-goal 'build    'extractor              4 58 'lair              317.4) ;; 5:17
    (pro-bo-goal 'expand   'hatchery               4 62 'lair              330.0) ;; 5:30 (4th Base Macro!)
    (pro-bo-goal 'research 'zerg-melee-weapons-1   1 64 'evolution-chamber 334.0) ;; 5:34 (+1 Melee vs Bio!)
    (pro-bo-goal 'research 'zerg-ground-armor-1    1 66 'evolution-chamber 338.0) ;; 5:38 (+1 Carapace vs Bio!)
    (pro-bo-goal 'research 'centrifical-hooks      1 68 'lair              350.0) ;; 5:50
    (pro-bo-goal 'build    'hydralisk-den          1 70 'lair              362.0) ;; 6:02
    (pro-bo-goal 'research 'grooved-spines         1 74 'hydralisk-den     396.0) ;; 6:36
    (pro-bo-goal 'build    'lurker-den             1 82 'hydralisk-den     420.0) ;; 7:00
    (pro-bo-goal 'build    'infestation-pit        1 90 'lair              445.0) ;; 7:25
    (pro-bo-goal 'morph    'hive                   1 98 'infestation-pit   475.0) ;; 7:55
    (pro-bo-goal 'expand   'hatchery               5 106 'lair             490.0) ;; 8:10 (5th Base Macro!)
    (pro-bo-goal 'research 'adaptive-talons        1 112 'hive             520.0) ;; 8:40
    (pro-bo-goal 'research 'seismic-spines         1 116 'hive             532.0)) ;; 8:52 (10t Lurker range!)
   ;; Empirical pro 4+ base macro supply checkpoints: (minute . (workers . army-supply))
   '((1 . (15.0 .  1.0))
     (2 . (19.0 .  4.0))
     (3 . (28.0 .  8.0))
     (4 . (38.0 . 14.0))
     (5 . (46.0 . 22.0))
     (6 . (58.0 . 29.0))
     (7 . (66.0 . 38.0))
     (8 . (72.0 . 54.0))
     (9 . (76.0 . 70.0))
     (10 . (76.0 . 88.0)))
   ;; Empirical pro unit production timings (Faster LotV sec)
   (list
    (pro-unit-timing 'overlord  2 13  12.8 #f)             ;; 0:13
    (pro-unit-timing 'queen     2 24 124.8 'spawning-pool) ;; 2:05
    (pro-unit-timing 'zergling  4 24 125.2 'spawning-pool) ;; 2:05
    (pro-unit-timing 'queen     3 34 172.8 'spawning-pool) ;; 2:53
    (pro-unit-timing 'queen     4 45 215.7 'spawning-pool) ;; 3:36
    (pro-unit-timing 'queen     5 50 242.0 'spawning-pool) ;; 4:02
    (pro-unit-timing 'zergling 16 68 282.0 'spawning-pool) ;; 4:42
    (pro-unit-timing 'overseer  1 62 315.0 'lair)          ;; 5:15
    (pro-unit-timing 'baneling  6 74 328.0 'baneling-nest)) ;; 5:28
   ;; Empirical pro upgrade start -> complete timings (Faster LotV sec)
   (list
    (pro-upgrade-timing 'metabolic-boost      140.8 219.8  28 'spawning-pool)     ;; 2:21 -> 3:40
    (pro-upgrade-timing 'zerg-melee-weapons-1 334.0 448.0  64 'evolution-chamber) ;; 5:34 -> 7:28
    (pro-upgrade-timing 'zerg-ground-armor-1  338.0 452.0  66 'evolution-chamber) ;; 5:38 -> 7:32
    (pro-upgrade-timing 'centrifical-hooks    350.0 429.0  68 'baneling-nest)     ;; 5:50 -> 7:09
    (pro-upgrade-timing 'grooved-spines       396.0 446.0  74 'hydralisk-den)     ;; 6:36 -> 7:26
    (pro-upgrade-timing 'adaptive-talons      520.0 570.0 112 'lurker-den)        ;; 8:40 -> 9:30
    (pro-upgrade-timing 'seismic-spines       532.0 589.0 116 'lurker-den))))     ;; 8:52 -> 9:49

;; Full 1..8+ min pro unit composition benchmarks (ZvT) covering Ling-Bane-Queen -> Hydra-Lurker-Viper-Ultra.
(: ZvT-UNIT-BENCHMARKS (Listof pro-unit-timing))
(define ZvT-UNIT-BENCHMARKS
  (list
   (pro-unit-timing 'overlord           2 13  12.8 #f)
   (pro-unit-timing 'queen              2 24 124.8 'spawning-pool)
   (pro-unit-timing 'zergling           4 24 125.2 'spawning-pool)
   (pro-unit-timing 'queen              3 34 172.8 'spawning-pool)
   (pro-unit-timing 'queen              4 45 215.7 'spawning-pool)
   (pro-unit-timing 'queen              5 50 242.0 'spawning-pool)
   (pro-unit-timing 'overlord-transport 1 56 260.0 'lair)
   (pro-unit-timing 'zergling          16 68 282.0 'spawning-pool)
   (pro-unit-timing 'overseer           1 62 315.0 'lair)
   (pro-unit-timing 'baneling           6 74 328.0 'baneling-nest)
   (pro-unit-timing 'overlord-transport 2 84 375.0 'lair)
   (pro-unit-timing 'hydralisk          6 92 395.0 'hydralisk-den)
   (pro-unit-timing 'zergling          24 98 405.0 'spawning-pool)
   (pro-unit-timing 'baneling          10 104 420.0 'baneling-nest)
   (pro-unit-timing 'overseer           2 108 430.0 'lair)
   (pro-unit-timing 'lurker-mp          3 116 450.0 'lurker-den)
   (pro-unit-timing 'hydralisk         12 130 475.0 'hydralisk-den)
   (pro-unit-timing 'lurker-mp          6 142 495.0 'lurker-den)
   (pro-unit-timing 'zergling          32 146 500.0 'spawning-pool)
   (pro-unit-timing 'baneling          14 148 502.0 'baneling-nest)
   (pro-unit-timing 'overseer           3 150 505.0 'lair)
   (pro-unit-timing 'viper              3 155 510.0 'hive)))
