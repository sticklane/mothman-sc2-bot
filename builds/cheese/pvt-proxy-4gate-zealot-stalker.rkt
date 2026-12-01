#lang racket/base
(require "../dsl.rkt")
(provide pvt-proxy-4gate-zealot-stalker)

(define-build pvt-proxy-4gate-zealot-stalker
  #:matchup PvT
  #:archetype one-base-all-in
  #:summary "16-Probe gasless proxy 4-Gateway Chrono Zealot flood hitting at 2:15 with Cyber/WarpGate transition"

  #:steps
  ([13  pylon]
   [15  pylon            #:placement proxy]
   [16  gateway          #:placement proxy]
   [16  gateway          #:placement proxy]
   [16  gateway          #:placement proxy]
   [16  pylon            #:placement proxy]
   [16  gateway          #:placement proxy]
   [@gateway zealot 8    #:chrono #t]
   [24  pylon])

  #:energy
  (#:chrono-targets (zealot)
   #:recall-reserve-under-attack? #f)

  #:branches ()

  #:handoff
  (#:at (all-steps-started?)
   #:worker-cap 16
   #:release-at 360.0
   #:max-bases 1
   #:comp ([zealot 1.00])
   #:tech-chain (assimilator cybernetics-core)
   #:upgrades (warp-gate-research))

  #:cheese
  (#:worker-cap 16
   #:max-bases 1
   #:proxy-kind off-path-mid
   #:proxy-dispatch-sec 18.0
   #:proxy-workers 1
   #:proxy-buildings (pylon gateway gateway gateway pylon gateway)
   #:hit-trigger (#:min-combat-supply 8 #:min-sec 145.0 #:unit zealot #:upgrade #f)
   #:pull-workers 0
   #:fallback-sec 360.0
   #:followup PvT-19-NEXUS-BLINK-COLOSSUS))
