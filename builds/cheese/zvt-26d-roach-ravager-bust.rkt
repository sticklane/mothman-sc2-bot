#lang racket/base
(require "../dsl.rkt")
(provide zvt-26d-roach-ravager-bust)

(define-build zvt-26d-roach-ravager-bust
  #:matchup ZvT
  #:archetype roach-ravager-timing
  #:summary "16 Hatch, 17 Pool, 17 Gas, 22 2nd Gas, 26-Drone cutoff into a Roach and Speedling bust with two early Ravagers and four total"

  #:steps
  ([13  overlord]
   [16  expand]
   [17  spawning-pool]
   [17  extractor]
   [19  overlord]
   [@pool queen 2]
   [@pool zergling 4]
   [@gas>=100 metabolic-boost]
   [22  extractor        #:total 2]
   [24  roach-warren]
   [26  overlord]
   [30  overlord]
   ;; pro-data: early ZvT attacks morph from the opening Roaches.
   ;; Keep producing Roaches while the first morph waits for its parent.
   [@roach-warren roach 3]
   [@roach-warren ravager 1]
   [@roach-warren roach 6]
   [@roach-warren ravager #:total 2]
   ;; Seven Roaches, two Ravagers and four Lings give the required 22 supply.
   [@roach-warren roach 9]
   [36  overlord]
   [40  overlord]
   [@time>=3:50 expand]
   [@roach-warren roach 12]
   [44  ravager #:total 4]
   [48  overlord]
   [48  zergling 24])

  #:energy
  (#:queen-policy inject-first-then-creep)

  #:branches
  ([(enemy-worker-rush?) -> (abort-to-handoff #:posture defend-worker-rush)]
   [(enemy-cannon-rush?) -> (abort-to-handoff #:posture defend-rush)]
   [(and (enemy-1base-double-gas?)
         (not (started? roach-warren))) ; pro-data: pre-Warren 1-base 2-gas tech pivots to macro Lair/AA
    -> ZvT-16-HATCH-MACRO]
   ;; A scout can contest the natural by itself. Leave local harassment to
   ;; the Queens and Zerglings unless there is also evidence of a rush.
   [(and (time>= 135.0) (not (natural-safe?))
         (or (< total-bases 2) (enemy-rush-detected?)))
    -> (abort-to-handoff #:posture defend-rush)])

  #:handoff
  (#:at (all-steps-started?)
   #:worker-cap 26
   #:release-at 235.0
   #:max-bases 3
   #:comp ([ravager 0.40] [roach 0.35] [zergling 0.25])
   #:tech-chain (roach-warren evolution-chamber lair)
   #:upgrades ())

  #:cheese
  (#:worker-cap 26
   #:max-bases 3
   #:proxy-kind none
   #:proxy-dispatch-sec 0.0
   #:proxy-workers 0
   #:proxy-buildings ()
   #:hit-trigger (#:min-combat-supply 22 #:min-sec 245.0 #:unit ravager #:upgrade #f)
   #:pull-workers 0
   #:fallback-sec 390.0
   #:followup ZvT-16-HATCH-MACRO))
