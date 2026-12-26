#lang racket/base
(require "../dsl.rkt")
(provide ZvZ-16-HATCH-BANE-ROACH)

(define-build ZvZ-16-HATCH-BANE-ROACH
  #:matchup ZvZ
  #:archetype macro-3base
  #:summary "16 Hatch, 17 Gas, 17 Pool into Ling Speed, Baneling Nest safety, 2:50 3rd Hatch, and Roach/Hydra/Lurker"

  #:steps
  ([13  overlord]
   [16  expand]                                       ; 0:51 Natural Hatchery (#2)
   [17  extractor]                                    ; 1:08 Extractor #1
   [17  spawning-pool]                                ; 1:12 Spawning Pool
   [19  overlord]                                     ; Leave a Larva cycle before the Queens start.
   [@pool     queen 2]                                ; 2:00 Queens at Main + Natural
   [@pool     zergling 6]                             ; 2:05 6 Zerglings for scout/safety
   [@gas>=100 metabolic-boost]                        ; 2:10 Ling Speed
   [28  expand]                                       ; 2:40 3rd Hatchery (#3)
   [30  queen 3]
   [31  baneling-nest]                                ; 3:05 Baneling Nest safety vs Ling/Bane
   [35  roach-warren]                                 ; 3:25 Safety Roach Warren after 3rd Hatch & Bane Nest
   [35  zergling 10]                                  ; Protect the third while the Warren builds.
   [37  extractor #:total 2]                          ; 3:32 Gas #2 after Drone saturation
   [@roach-warren roach 3]                            ; 3:50 Safety Roaches without starving Drones
   [41  evolution-chamber]                            ; 4:00 +1 Missile timing
   [44  lair]
   [50  extractor #:total 3])

  #:energy
  (#:queen-policy inject-first-then-creep)

  #:branches
  ([(enemy-worker-rush?)               -> (abort-to-handoff #:posture defend-worker-rush)]
   [(enemy-early-pool-or-proxy?)       -> ZvX-ANTI-EARLY-RUSH]
   [(enemy-1base-allin? #:by 2:55)     -> ZvX-ANTI-EARLY-RUSH])

  #:handoff
  (#:at (all-steps-started?)
   #:comp ([roach 0.40] [ravager 0.15] [hydralisk 0.20] [lurker 0.10] [zergling 0.10] [baneling 0.05])
   #:tech-chain (baneling-nest roach-warren evolution-chamber lair hydralisk-den lurker-den infestation-pit hive)
   #:upgrades (zerg-missile-weapons-1 glial-reconstitution zerg-ground-armor-1
               zerg-missile-weapons-2 zerg-ground-armor-2
               adaptive-talons seismic-spines
               zerg-missile-weapons-3 zerg-ground-armor-3)))
