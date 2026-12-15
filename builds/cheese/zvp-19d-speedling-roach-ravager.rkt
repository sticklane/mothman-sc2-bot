#lang racket/base
(require "../dsl.rkt")
(provide zvp-19d-speedling-roach-ravager)

(define-build zvp-19d-speedling-roach-ravager
  #:matchup ZvP
  #:archetype roach-ravager-timing
  #:summary "16 Gas, 17 Pool, 18 Natural Hatch, 19-Drone cutoff into Roach Warren, Ling Speed, two early Ravagers, a third with reinforcements, and a Speedling flood"

  #:steps
  ([14  overlord]
   [16  extractor]
   [17  spawning-pool]
   [18  expand]
   [@pool metabolic-boost]
   [@pool zergling 4]
   [21  overlord]
   [@pool queen]
   [21  roach-warren]
   [23  overlord]
   ;; pro-data: Both early ZvP pushes in the training sample started
   ;; morphing from the first group of Roaches. Keep producing the rest
   ;; while the morph waits for a parent or gas.
   [@roach-warren roach 4]
   [@roach-warren ravager 2]
   [@roach-warren roach 7]
   [36  zergling 24]
   [38  overlord]
   [@roach-warren ravager #:total 3])

  #:energy
  (#:queen-policy inject-first-then-creep)

  #:branches
  ([(enemy-worker-rush?) -> (abort-to-handoff #:posture defend-worker-rush)]
   [(enemy-cannon-rush?) -> (abort-to-handoff #:posture defend-rush)]
   [(and (time>= 135.0) (not (natural-safe?))) ; pro-data: >= 2:15 home breach shifts to rush defense
    -> (abort-to-handoff #:posture defend-rush)]
   [(and (time>= 165.0) ; pro-data: >= 2:45 early 2-Gate/all-in pressure before Roach Warren
         (enemy-rush-detected?)
         (not (started? roach-warren)))
    -> (abort-to-handoff #:posture defend-rush)]
   [(and (>= ready-bases 2)
         (time>= 320.0) ; pro-data: >= 5:20 post-spike window allows 225s commit full cross-map travel + fight
         (not (enemy-proxy-or-missing-prod?)))
    -> (abort-to-handoff #:posture macro-expand)])

  #:handoff
  (#:at (all-steps-started?)
   #:worker-cap 19
   #:release-at 245.0
   #:max-bases 3
   #:comp ([ravager 0.40] [roach 0.35] [zergling 0.25])
   #:tech-chain (roach-warren evolution-chamber lair)
   #:upgrades ())

  #:cheese
  (#:worker-cap 19
   #:max-bases 3
   #:proxy-kind none
   #:proxy-dispatch-sec 0.0
   #:proxy-workers 0
   #:proxy-buildings ()
   #:hit-trigger (#:min-combat-supply 18 #:min-sec 205.0 #:unit roach #:upgrade metabolic-boost)
   #:pull-workers 0
   #:fallback-sec 330.0
   #:followup ZvP-16-HATCH-ROACH-HYDRA))
