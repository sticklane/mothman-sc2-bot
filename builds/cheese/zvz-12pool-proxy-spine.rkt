#lang racket/base
(require "../dsl.rkt")
(provide zvz-12pool-proxy-spine)

(define-build zvz-12pool-proxy-spine
  #:matchup ZvZ
  #:archetype one-base-all-in
  #:summary "12 Spawning Pool into immediate Zergling flood and 3 proxy Spine Crawlers on enemy natural creep"

  #:steps
  ([12  spawning-pool]
   [14  overlord]
   [@pool zergling 10]
   [@pool spine-crawler 3 #:placement proxy]
   [18  zergling 20])

  #:energy
  (#:queen-policy inject-first-then-creep)

  #:branches ()

  #:handoff
  (#:at (all-steps-started?)
   #:worker-cap 15
   #:release-at 360.0
   #:max-bases 1
   #:comp ([zergling 1.00])
   #:tech-chain ()
   #:upgrades ())

  #:cheese
  (#:worker-cap 15
   #:max-bases 1
   #:proxy-kind proxy-spine
   #:proxy-dispatch-sec 52.0
   #:proxy-workers 2
   #:proxy-buildings (spine-crawler spine-crawler spine-crawler)
   #:hit-trigger (#:min-combat-supply 6 #:min-sec 105.0 #:unit zergling #:upgrade #f)
   #:pull-workers 4
   #:fallback-sec 360.0
   #:followup ZvZ-16-HATCH-BANE-ROACH))
