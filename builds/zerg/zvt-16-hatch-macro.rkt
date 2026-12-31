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
   [19  overlord]                                     ; Leave a Larva cycle before the Queens start.
   [@pool     queen 2]                                ; 2:00 Queens at Main + Natural
   [@pool     zergling 4]                             ; 2:00 4 Lings vs Reaper
   [@gas>=100 metabolic-boost #:pull-off-gas 2]       ; 2:18 Ling Speed; leave 1 on gas for fast 3rd Hatch
   [28  expand]                                       ; 2:42 3rd Hatchery (#3 on Pro GM 2:43 timing)
   [31  queen 3]
   [34  queen 4]
   [36  extractor #:total 2 #:resaturate-gas #t]      ; 3:18 Resaturate gas + Gas #2
   [38  baneling-nest]                                ; 3:45 Ling/Bane tech vs Terran bio
   [38  zergling 12]                                  ; Safety Ling wave before Lair/Evo
   [44  lair]
   [45  evolution-chamber]                            ; Staggered Evo after Ling/Bane + Lair
   [@evolution-chamber zerg-ground-armor-1]
   [48  extractor #:total 3])

  #:energy
  (#:queen-policy inject-first-then-creep)

  #:branches
  ([(enemy-worker-rush?)               -> (abort-to-handoff #:posture defend-worker-rush)]
   [(enemy-early-pool-or-proxy?)       -> ZvX-ANTI-EARLY-RUSH]
   [(enemy-1base-allin? #:by 2:55)     -> ZvX-ANTI-EARLY-RUSH])

  #:handoff
  (#:at (all-steps-started?)
   #:comp ([roach 0.30] [zergling 0.20] [baneling 0.15] [hydralisk 0.25] [lurker 0.10])
   #:tech-chain (evolution-chamber roach-warren baneling-nest lair hydralisk-den lurker-den infestation-pit hive)
   #:upgrades (zerg-ground-armor-1 zerg-melee-weapons-1 zerg-missile-weapons-1
               glial-reconstitution centrifical-hooks grooved-spines muscular-augments
               zerg-ground-armor-2 zerg-melee-weapons-2 zerg-missile-weapons-2
               zergling-attackspeed adaptive-talons seismic-spines
               zerg-ground-armor-3 zerg-melee-weapons-3 zerg-missile-weapons-3)))
