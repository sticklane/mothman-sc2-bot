#lang racket/base
(require "../dsl.rkt")
(provide zvp-12pool-ling-flood)

(define-build zvp-12pool-ling-flood
  #:matchup ZvP
  #:archetype one-base-all-in
  #:summary "12 Spawning Pool, 14-Drone opening cap into immediate 10-Zergling wall-break flood, Natural Hatch, and Ling Speed"

  #:steps
  ([12  spawning-pool]
   [14  overlord]
   [@pool zergling 10]
   ;; Fund the natural while the first wave waits for more larvae. The
   ;; matched pro 12-pool started it at 1:20, before the first Queen.
   [@pool expand]
   [20  extractor]
   [21  queen]
   [22  metabolic-boost]
   [22  zergling 26])

  #:energy
  (#:queen-policy inject-first-then-creep)

  #:branches
  ([(enemy-worker-rush?) -> (abort-to-handoff #:posture defend-worker-rush)]
   [(enemy-cannon-rush?) -> (abort-to-handoff #:posture defend-rush)]
   [(and (time>= 120.0) (not (natural-safe?))) ; pro-data: >= 2:00 home breach aborts 12-Pool flood
    -> (abort-to-handoff #:posture defend-rush)]
   [(and (time>= 165.0) (enemy-rush-detected?)) ; pro-data: >= 2:45 2-Gate Zealot hold exits to Roach defense
    -> (abort-to-handoff #:posture defend-rush)])

  #:handoff
  (#:at (all-steps-started?)
   #:worker-cap 14
   #:release-at 360.0
   #:max-bases 2
   #:comp ([zergling 0.55] [roach 0.30] [queen 0.15])
   #:tech-chain (extractor roach-warren evolution-chamber)
   #:upgrades ())

  #:cheese
  (#:worker-cap 14
   #:max-bases 2
   #:proxy-kind none
   #:proxy-dispatch-sec 0.0
   #:proxy-workers 0
   #:proxy-buildings ()
   #:hit-trigger (#:min-combat-supply 5 #:min-sec 95.0 #:unit zergling #:upgrade #f)
   #:pull-workers 0
   #:fallback-sec 360.0
   #:followup ZvP-16-HATCH-ROACH-HYDRA))
