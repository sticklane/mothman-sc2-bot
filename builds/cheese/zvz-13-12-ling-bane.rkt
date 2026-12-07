#lang racket/base
(require "../dsl.rkt")
(provide zvz-13-12-ling-bane)

(define-build zvz-13-12-ling-bane
  #:matchup ZvZ
  #:archetype one-base-all-in
  #:summary "13 Extractor, 13 Pool, 15-Drone cutoff into fast Ling Speed, Baneling Nest, and 2:45 Speedling-Baneling push"

  #:steps
  ([13  extractor]
   [13  spawning-pool]
   [15  overlord]
   [@pool metabolic-boost]
   [@pool zergling 6]
   [16  baneling-nest]
   [16  zergling 14]
   [18  expand]
   [@baneling-nest baneling 4])

  #:energy
  (#:queen-policy inject-first-then-creep)

  #:branches
  ([(enemy-worker-rush?) -> (abort-to-handoff #:posture defend-worker-rush)]
   [(enemy-cannon-rush?) -> (abort-to-handoff #:posture defend-rush)]
   [(and (time>= 120.0) (not (natural-safe?))) ; pro-data: >= 2:00 home breach aborts rush commit
    -> (abort-to-handoff #:posture defend-rush)]
   [(and (time>= 165.0) (enemy-rush-detected?)) ; pro-data: >= 2:45 2-Gate/1-base hold exits to Roach defense
    -> (abort-to-handoff #:posture defend-rush)])

  #:handoff
  (#:at (all-steps-started?)
   #:worker-cap 15
   #:release-at 390.0
   #:max-bases 2
   #:comp ([baneling 0.35] [zergling 0.35] [roach 0.30])
   #:tech-chain (roach-warren evolution-chamber lair)
   #:upgrades (glial-reconstitution))

  #:cheese
  (#:worker-cap 15
   #:max-bases 2
   #:proxy-kind none
   #:proxy-dispatch-sec 0.0
   #:proxy-workers 0
   #:proxy-buildings ()
   #:hit-trigger (#:min-combat-supply 10 #:min-sec 150.0 #:unit baneling #:upgrade metabolic-boost)
   #:pull-workers 0
   #:fallback-sec 390.0
   #:followup ZvZ-16-HATCH-BANE-ROACH))
