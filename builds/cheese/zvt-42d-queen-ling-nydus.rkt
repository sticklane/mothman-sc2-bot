#lang racket/base
(require "../dsl.rkt")
(provide zvt-42d-queen-ling-nydus)

(define-build zvt-42d-queen-ling-nydus
  #:matchup ZvT
  #:archetype two-base-timing
  #:summary "3-Hatch 42-Drone Queen-Speedling Nydus timing: 7 Queens, Ling Speed, Lair, Nydus Network, and main-base Nydus Worm"

  #:steps
  ([14  overlord]
   [14  expand]
   [18  extractor]
   [19  spawning-pool]
   [21  expand]
   [@pool queen 4]
   [@pool zergling 6]
   [@gas>=100 metabolic-boost]
   [36  extractor        #:total 2]
   [38  zergling 24]
   [42  queen 7]
   [44  lair]
   [52  zergling 48]
   [@lair nydus-network]
   [@nydus nydus-worm    #:placement proxy])

  #:energy
  (#:queen-policy inject-first-then-creep)

  #:branches
  ([(enemy-worker-rush?) -> (abort-to-handoff #:posture defend-worker-rush)]
   [(enemy-cannon-rush?) -> (abort-to-handoff #:posture defend-rush)]
   [(and (time>= 120.0) ; pro-data: >= 2:00 early rush/breach aborts naked 3-Hatch Nydus into Roach defense
         (or (enemy-rush-detected?)
             (not (natural-safe?))))
    -> (abort-to-handoff #:posture defend-rush)])

  #:handoff
  (#:at (all-steps-started?)
   #:worker-cap 42
   #:release-at 405.0
   #:max-bases 3
   #:comp ([queen 0.55] [zergling 0.45])
   #:tech-chain (roach-warren evolution-chamber lair)
   #:upgrades ())

  #:cheese
  (#:worker-cap 42
   #:max-bases 3
   #:proxy-kind nydus-main
   #:proxy-dispatch-sec 286.0
   #:proxy-workers 0
   #:proxy-buildings (nydus-worm)
   #:hit-trigger (#:min-combat-supply 22 #:min-sec 310.0 #:unit zergling #:upgrade metabolic-boost)
   #:pull-workers 0
   #:fallback-sec 405.0
   #:followup ZvT-16-HATCH-MACRO))
