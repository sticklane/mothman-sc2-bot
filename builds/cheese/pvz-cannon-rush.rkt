#lang racket/base
(require "../dsl.rkt")
(provide pvz-cannon-rush)

(define-build pvz-cannon-rush
  #:matchup PvZ
  #:archetype one-base-all-in
  #:summary "13 Pylon, 15 Forge dual-Probe close proxy Photon Cannon + Shield Battery rush into Natural Nexus and Cyber"

  #:steps
  ([13  pylon]
   [15  forge]
   [17  pylon            #:placement proxy]
   [@forge photon-cannon #:placement proxy]
   [17  pylon            #:placement proxy]
   [17  photon-cannon +2 #:placement proxy]
   ;; Three forward Cannons use the opening budget. At the Probe cap,
   ;; only a Gateway can unlock more supply use. Start the transition
   ;; before spending on another pair of Cannons.
   [@started:photon-cannon expand]
   [@started:photon-cannon gateway]
   [@started:gateway assimilator]
   [@gateway cybernetics-core]
   [@started:cybernetics-core photon-cannon +2 #:placement proxy])

  #:energy
  (#:chrono-targets (probe stalker warp-gate-research)
   #:recall-reserve-under-attack? #t)

  #:branches
  ([(enemy-worker-rush?) -> (abort-to-handoff #:posture defend-worker-rush)]
   [(and (time>= 135.0) (not (natural-safe?))) ; pro-data: >= 2:15 home breach shifts to defend-rush
    -> (abort-to-handoff #:posture defend-rush)])

  #:handoff
  (#:at (all-steps-started?)
   #:worker-cap 17
   #:release-at 360.0
   #:max-bases 2
   #:comp ([stalker 0.50] [adept 0.25] [zealot 0.25])
   #:tech-chain (gateway assimilator cybernetics-core robotics-facility twilight-council forge)
   #:upgrades (warp-gate-research))

  #:cheese
  (#:worker-cap 17
   #:max-bases 2
   #:proxy-kind close-cannon
   #:proxy-dispatch-sec 18.0
   #:proxy-workers 2
   #:proxy-buildings (pylon photon-cannon pylon photon-cannon photon-cannon shield-battery photon-cannon photon-cannon)
   #:hit-trigger (#:min-combat-supply 2 #:min-sec 100.0 #:unit #f #:upgrade #f)
   #:pull-workers 0
   #:fallback-sec 360.0
   #:followup PvZ-19-NEXUS-STARGATE-ORACLE-ARCHON))
