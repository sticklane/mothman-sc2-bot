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
   [20  expand]
   [20  extractor]
   [21  queen]
   [22  metabolic-boost]
   [22  zergling 26])

  #:energy
  (#:queen-policy inject-first-then-creep)

  #:branches ()

  #:handoff
  (#:at (all-steps-started?)
   #:worker-cap 14
   #:release-at 360.0
   #:max-bases 2
   #:comp ([zergling 0.85] [queen 0.15])
   #:tech-chain (roach-warren)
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
