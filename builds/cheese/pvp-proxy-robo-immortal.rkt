#lang racket/base
(require "../dsl.rkt")
(provide pvp-proxy-robo-immortal)

(define-build pvp-proxy-robo-immortal
  #:matchup PvP
  #:archetype one-base-all-in
  #:summary "22-Probe 2-Gate double-gas Cyber into proxy Robotics Facility, Chrono Immortals, Warp Prism, and 3rd Gate + Battery"

  #:steps
  ([13  pylon]
   [15  gateway]
   [16  assimilator]
   [17  assimilator      #:total 2]
   [18  gateway]
   [19  pylon            #:placement proxy]
   [20  cybernetics-core]
   [@cyber robotics-facility #:placement proxy]
   [@cyber warp-gate-research]
   [@cyber stalker 3]
   [@robo immortal 2     #:chrono #t]
   [30  warp-prism]
   [32  gateway          #:placement proxy]
   [32  shield-battery   #:placement proxy])

  #:energy
  (#:chrono-targets (immortal warp-prism stalker warp-gate-research)
   #:recall-reserve-under-attack? #f)

  #:branches
  ([(enemy-worker-rush?) -> (abort-to-handoff #:posture defend-worker-rush)]
   [(enemy-cannon-rush?) -> PvP-ANTI-1BASE-ALLIN]
   [(and (time>= 135.0)
         (not (started? robotics-facility))
         (enemy-rush-detected?)) ; pro-data: pre-Robo genuine multi-unit rush only, never lone scout Adept/Probe poke
    -> (abort-to-handoff #:posture defend-rush)])

  #:handoff
  (#:at (all-steps-started?)
   #:worker-cap 22
   #:release-at 285.0
   #:max-bases 1
   #:comp ([immortal 0.40] [stalker 0.35] [zealot 0.15] [warp-prism 0.10])
   #:tech-chain (robotics-facility twilight-council forge)
   #:upgrades (blink charge protoss-ground-weapons-1))

  #:cheese
  (#:worker-cap 22
   #:max-bases 1
   #:proxy-kind off-path-mid
   #:proxy-dispatch-sec 42.0
   #:proxy-workers 1
   #:proxy-buildings (pylon robotics-facility gateway shield-battery)
   #:hit-trigger (#:min-combat-supply 16 #:min-sec 225.0 #:unit immortal #:upgrade #f)
   #:pull-workers 0
   #:fallback-sec 285.0
   #:followup PvP-2GATE-EXPAND-BLINK-IMMORTAL))
