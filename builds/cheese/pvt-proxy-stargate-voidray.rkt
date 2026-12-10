#lang racket/base
(require "../dsl.rkt")
(provide pvt-proxy-stargate-voidray)

(define-build pvt-proxy-stargate-voidray
  #:matchup PvT
  #:archetype one-base-all-in
  #:summary "22-Probe double-gas Cyber into proxy Stargate Chrono Void Rays and dual forward Shield Batteries"

  #:steps
  ([13  pylon]
   [15  gateway]
   [16  assimilator]
   [@gateway cybernetics-core]
   [@started:cybernetics-core pylon #:placement proxy #:parallel #t]
   [@started:cybernetics-core assimilator #:total 2 #:parallel #t]
   [@cyber stargate      #:placement proxy]
   [@cyber stalker 1]
   [@started:stargate shield-battery #:placement proxy #:parallel #t]
   [@stargate void-ray 1 #:chrono #t]
   [@cyber warp-gate-research]
   [@cyber stalker 2]
   [26  shield-battery   #:placement proxy]
   [28  pylon]
   [@stargate void-ray 2 #:chrono #t]
   [30  gateway])

  #:energy
  (#:chrono-targets (void-ray stalker warp-gate-research)
   #:recall-reserve-under-attack? #f)

  #:branches
  ([(enemy-worker-rush?) -> (abort-to-handoff #:posture defend-worker-rush)]
   [(and (time>= 135.0)
         (not (started? stargate))
         (enemy-rush-detected?)) ; pro-data: pre-Stargate genuine multi-unit rush only, never lone Reaper/scout poke
    -> (abort-to-handoff #:posture defend-rush)])

  #:handoff
  (#:at (all-steps-started?)
   #:worker-cap 22
   #:release-at 340.0
   #:max-bases 1
   #:comp ([void-ray 0.50] [stalker 0.30] [adept 0.10] [zealot 0.10])
   #:tech-chain (stargate robotics-facility forge fleet-beacon)
   #:upgrades (flux-vanes))

  #:cheese
  (#:worker-cap 22
   #:max-bases 1
   #:proxy-kind off-path-mid
   #:proxy-dispatch-sec 42.0
   #:proxy-workers 1
   #:proxy-buildings (pylon stargate shield-battery shield-battery)
   #:hit-trigger (#:min-combat-supply 6 #:min-sec 190.0 #:unit void-ray #:upgrade #f)
   #:pull-workers 0
   #:fallback-sec 340.0
   #:followup PvT-19-NEXUS-BLINK-COLOSSUS))
