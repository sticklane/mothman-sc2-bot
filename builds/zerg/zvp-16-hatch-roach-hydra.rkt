#lang racket/base
(require "../dsl.rkt")
(provide ZvP-16-HATCH-ROACH-HYDRA)

(define-build ZvP-16-HATCH-ROACH-HYDRA
  #:matchup ZvP
  #:archetype macro-3base
  #:summary "16 Hatch, 18 Gas, 17 Pool into fast 2:43 3rd Hatch, 4 Queens, Roach/Ravager, and Hydra/Lurker"

  #:steps
  ([13  overlord]
   [16  expand]                                       ; 0:49 Natural Hatchery (#2)
   [18  extractor]                                    ; 1:05 Extractor #1
   [17  spawning-pool]                                ; 1:13 Spawning Pool
   [20  overlord]
   [@pool     queen 2]                                ; 2:02 Queens at Main + Natural
   [@pool     zergling 4]                             ; 2:02 4 Lings vs Adept
   [@gas>=100 metabolic-boost #:pull-off-gas 2]       ; 2:15 Ling Speed; pull 2 off gas for 3rd Hatch
   [28  expand]                                       ; 2:42 3rd Hatchery (#3)
   [31  queen 3]
   [34  queen 4]
   [35  roach-warren]                                 ; 3:20 Roach Warren vs Glaive/Oracle
   [36  extractor #:total 2 #:resaturate-gas #t]      ; 3:25 Resaturate gas + Gas #2
   [@roach-warren roach 3]                            ; 3:48 Safety Roaches after 33+ Drones
   [44  lair]
   [47  extractor #:total 3]
   [52  baneling-nest])

  #:energy
  (#:queen-policy inject-first-then-creep)

  #:branches
  ([(enemy-worker-rush?)               -> (abort-to-handoff #:posture defend-worker-rush)]
   [(enemy-cannon-rush?)               -> ZvX-ANTI-EARLY-RUSH]
   [(enemy-early-pool-or-proxy?)       -> ZvX-ANTI-EARLY-RUSH]
   [(enemy-1base-allin? #:by 2:55)     -> ZvX-ANTI-EARLY-RUSH])

  #:handoff
  (#:at (all-steps-started?)
   #:comp ([roach 0.30] [ravager 0.15] [hydralisk 0.25] [lurker 0.15] [zergling 0.10] [baneling 0.05])
   #:tech-chain (evolution-chamber lair hydralisk-den roach-warren baneling-nest lurker-den infestation-pit hive)
   #:upgrades (glial-reconstitution zerg-missile-weapons-1 zerg-ground-armor-1
               grooved-spines muscular-augments centrifical-hooks
               zerg-missile-weapons-2 zerg-ground-armor-2
               adaptive-talons seismic-spines
               zerg-missile-weapons-3 zerg-ground-armor-3)))
