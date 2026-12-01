#lang racket/base
(require "../dsl.rkt")
(provide ZvT-16-HATCH-MACRO)

(define-build ZvT-16-HATCH-MACRO
  #:matchup ZvT
  #:archetype macro-3base
  #:summary "16 Hatch, 18 Gas, 17 Pool into 2:44 3rd Hatch, 4 Queens, Roach/Bane safety, and Lair Hydra/Lurker"

  #:steps
  ([13  overlord]
   [16  expand]                                       ; 0:52 Natural Hatchery (#2)
   [18  extractor]                                    ; 1:08 Extractor #1
   [17  spawning-pool]                                ; 1:11 Spawning Pool (17 supply after Gas Drone)
   [20  overlord]
   [@pool     queen 2]                                ; 2:00 Queens at Main + Natural
   [@pool     zergling 4]                             ; 2:00 4 Lings vs Reaper
   [@gas>=100 metabolic-boost #:pull-off-gas 2]       ; 2:18 Ling Speed; leave 1 on gas for fast 3rd Hatch
   [28  expand]                                       ; 2:42 3rd Hatchery (#3)
   [31  queen 3]
   [34  queen 4]
   [35  roach-warren]                                 ; 3:20 Roach Warren vs Hellions
   [36  extractor #:total 2 #:resaturate-gas #t]      ; 3:25 Resaturate gas + Gas #2
   [@roach-warren roach 3]                            ; 3:48 Safety Roaches after 33+ Drones
   [44  lair]
   [47  extractor #:total 3]
   [50  baneling-nest])

  #:energy
  (#:queen-policy inject-first-then-creep)

  #:branches
  ([(enemy-worker-rush?)               -> (abort-to-handoff #:posture defend-worker-rush)]
   [(enemy-early-pool-or-proxy?)       -> ZvX-ANTI-EARLY-RUSH]
   [(enemy-1base-allin? #:by 2:30)     -> ZvX-ANTI-EARLY-RUSH])

  #:handoff
  (#:at (and (started? lair) (>= total-bases 3))
   #:comp ([roach 0.30] [zergling 0.20] [baneling 0.15] [hydralisk 0.25] [lurker 0.10])
   #:tech-chain (evolution-chamber hydralisk-den lurker-den infestation-pit hive)
   #:upgrades (zerg-ground-armor-1 zerg-melee-weapons-1 glial-reconstitution
               centrifical-hooks grooved-spines adaptive-talons seismic-spines)))
