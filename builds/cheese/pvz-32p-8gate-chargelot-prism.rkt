#lang racket/base
(require "../dsl.rkt")
(provide pvz-32p-8gate-chargelot-prism)

(define-build pvz-32p-8gate-chargelot-prism
  #:matchup PvZ
  #:archetype two-base-timing
  #:summary "19-Nexus with defensive Zealot-Adept-Stalker into Twilight Charge, early Robo Warp Prism, 32-Probe cutoff, and 8-Gateway Chargelot flood"

  #:steps
  ([13  pylon]
   [15  gateway]
   [16  assimilator]
   [19  expand]
   [20  cybernetics-core]
   [@gateway zealot 1    #:parallel #t]
   [20  assimilator      #:total 2]
   [21  pylon]
   [@cyber warp-gate-research]
   [@cyber adept 1]
   [@cyber stalker 1]
   [26  twilight-council]
   [28  robotics-facility]
   ;; After Charge is paid for, the Prism, Gateways and Zealots cost only
   ;; minerals. Keep one of the six gas slots for the follow-up.
   [@twilight charge     #:chrono #t #:parallel #t #:pull-off-gas 5]
   [@robo warp-prism     #:chrono #t #:parallel #t]
   [32  gateway]
   [35  gateway +2]
   [36  gateway +2]
   [38  gateway +2]
   ;; This is the attack wave. The default opening rule retires train
   ;; steps at five minutes, even with all eight Gateways ready and only
   ;; a few Zealots. The existing fallback still ends a stalled attack.
   [40  zealot 16        #:basis live-or-in-progress])

  #:energy
  (#:chrono-targets (charge warp-gate-research warp-prism)
   #:recall-reserve-under-attack? #f)

  #:branches
  ([(enemy-worker-rush?) -> (abort-to-handoff #:posture defend-worker-rush)]
   [(enemy-early-pool?)  -> PvZ-ANTI-EARLY-POOL]
   [(and (time>= 135.0) (enemy-rush-detected?)) ; pro-data: >= 2:15 genuine rush only, never lone scouting Ling poke
    -> (abort-to-handoff #:posture defend-rush)])

  #:handoff
  (#:at (all-steps-started?)
   #:worker-cap 32
   #:release-at 340.0
   #:max-bases 2
   #:comp ([zealot 0.70] [stalker 0.15] [adept 0.10] [warp-prism 0.05])
   #:tech-chain (twilight-council robotics-facility forge templar-archive)
   #:upgrades ())

  #:cheese
  (#:worker-cap 32
   #:max-bases 2
   #:proxy-kind none
   #:proxy-dispatch-sec 0.0
   #:proxy-workers 0
   #:proxy-buildings ()
   #:hit-trigger (#:min-combat-supply 16 #:min-sec 285.0 #:unit warp-prism #:upgrade charge)
   #:pull-workers 0
   #:fallback-sec 360.0
   #:followup PvZ-19-NEXUS-STARGATE-ORACLE-ARCHON))
