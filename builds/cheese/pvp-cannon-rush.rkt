#lang racket/base
(require "../dsl.rkt")
(provide pvp-cannon-rush)

(define-build pvp-cannon-rush
  #:matchup PvP
  #:archetype one-base-all-in
  #:summary "13 Pylon, 15 Forge dual-Probe close proxy Photon Cannon + Shield Battery containment into Gateway and Cyber"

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
   [@started:photon-cannon gateway]
   [@started:gateway assimilator]
   [@gateway cybernetics-core]
   [@started:cybernetics-core photon-cannon +2 #:placement proxy])

  #:energy
  (#:chrono-targets (probe stalker zealot)
   #:recall-reserve-under-attack? #t)

  #:branches
  ([(enemy-worker-rush?) -> (abort-to-handoff #:posture defend-worker-rush)]
   [(and (time>= 135.0) (not (natural-safe?))) ; pro-data: >= 2:15 home breach shifts to defend-rush
    -> (abort-to-handoff #:posture defend-rush)])

  #:handoff
  (#:at (all-steps-started?)
   #:worker-cap 17
   #:release-at 360.0
   #:max-bases 1
   #:comp ([stalker 0.60] [zealot 0.40])
   #:tech-chain (gateway assimilator cybernetics-core robotics-facility twilight-council forge)
   #:upgrades (warp-gate-research))

  #:cheese
  (#:worker-cap 17
   #:max-bases 1
   #:proxy-kind close-cannon
   #:proxy-dispatch-sec 18.0
   #:proxy-workers 2
   #:proxy-buildings (pylon photon-cannon pylon photon-cannon shield-battery photon-cannon photon-cannon photon-cannon)
   #:hit-trigger (#:min-combat-supply 2 #:min-sec 100.0 #:unit #f #:upgrade #f)
   #:pull-workers 0
   #:fallback-sec 360.0
   #:followup PvP-2GATE-EXPAND-BLINK-IMMORTAL))
