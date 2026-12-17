#lang racket/base
(require "../dsl.rkt")
(provide pvt-proxy-4gate-zealot-stalker)

(define-build pvt-proxy-4gate-zealot-stalker
  #:matchup PvT
  #:archetype one-base-all-in
  #:summary "Send the first Probe forward to power four Gateways for a gasless Zealot attack"

  ;; Fullheart vs ByuN (32550b9b) used the first Pylon for two forward
  ;; Gateways. Start both before waiting for the sixteenth Probe.
  #:steps
  ([13  pylon            #:placement proxy]
   [15  gateway          #:placement proxy]
   [15  gateway          #:placement proxy]
   [16  gateway          #:placement proxy]
   [16  pylon            #:placement proxy]
   [16  gateway          #:placement proxy]
   [@gateway zealot 8    #:chrono #t]
   [24  pylon])

  #:energy
  (#:chrono-targets (zealot warp-gate-research)
   #:recall-reserve-under-attack? #f)

  #:branches
  ([(enemy-worker-rush?) -> (abort-to-handoff #:posture defend-worker-rush)]
   [(and (time>= 135.0) ; pro-data: >= 2:15 genuine enemy rush only, never lone Reaper scout poke
         (enemy-rush-detected?))
    -> (abort-to-handoff #:posture defend-rush)])

  #:handoff
  (#:at (all-steps-started?)
   #:worker-cap 16
   #:release-at 260.0
   #:max-bases 1
   #:comp ([zealot 1.00])
   #:tech-chain (assimilator cybernetics-core robotics-facility twilight-council forge)
   #:upgrades (warp-gate-research))

  #:cheese
  (#:worker-cap 16
   #:max-bases 1
   #:proxy-kind off-path-mid
   #:proxy-dispatch-sec 0.0
   #:proxy-workers 1
   #:proxy-buildings (pylon gateway gateway gateway pylon gateway)
   #:hit-trigger (#:min-combat-supply 8 #:min-sec 145.0 #:unit zealot #:upgrade #f)
   #:pull-workers 0
   #:fallback-sec 260.0
   #:followup PvT-19-NEXUS-BLINK-COLOSSUS))
