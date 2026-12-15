#lang racket/base
(require "../dsl.rkt")
(provide zvz-13-12-ling-bane)

(define-build zvz-13-12-ling-bane
  #:matchup ZvZ
  #:archetype one-base-all-in
  #:summary "13 Extractor, 13 Pool, 15-Drone cutoff into fast Ling Speed, Baneling Nest, and 2:48 Speedling-Baneling push"

  #:steps
  ([13  extractor]
   [13  spawning-pool]
   [15  overlord]
   [@pool metabolic-boost]
   [@pool zergling 6]
   [16  baneling-nest]
   [16  zergling 14]
   [18  expand      #:when (natural-safe?)]
   [@baneling-nest baneling 4])

  #:energy
  (#:queen-policy inject-first-then-creep)

  #:branches
  ([(enemy-worker-rush?) -> (abort-to-handoff #:posture defend-worker-rush)]
   [(and (time>= 125.0)
         (enemy-1base-double-gas?)) ; pro-data: >= 2:05 1-base 2-gas Lair/Spire tech pivots to macro Lair/AA
    -> ZvZ-16-HATCH-BANE-ROACH]
   [(or (enemy-cannon-rush?)
        (enemy-proxy-or-missing-prod?)
        (not (natural-safe?))
        (and (or (started? baneling-nest) (time>= 115.0)) ; pro-data: post-Nest / >= 1:55 scouted 2-Gate/1-base rush aborts expand into 1-base hold
             (enemy-rush-detected?)))
    -> (abort-to-handoff #:posture defend-rush)])

  #:handoff
  (#:at (all-steps-started?)
   #:worker-cap 15
   #:release-at 240.0
   #:max-bases 2
   #:comp ([baneling 0.35] [zergling 0.35] [roach 0.30])
   #:tech-chain (spine-crawler baneling-nest roach-warren evolution-chamber lair)
   #:upgrades (glial-reconstitution))

  #:cheese
  (#:worker-cap 15
   #:max-bases 2
   #:proxy-kind none
   #:proxy-dispatch-sec 0.0
   #:proxy-workers 0
   #:proxy-buildings ()
   ;; Fourteen Zerglings use seven supply. Morphing them into Banelings adds none.
   #:hit-trigger (#:min-combat-supply 7 #:min-sec 168.0 #:unit baneling #:upgrade metabolic-boost)
   #:pull-workers 0
   #:fallback-sec 240.0
   #:followup ZvZ-16-HATCH-BANE-ROACH))
