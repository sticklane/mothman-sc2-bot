#lang racket/base
(require "../dsl.rkt")
(provide PvP-2GATE-EXPAND-BLINK-IMMORTAL)

(define-build PvP-2GATE-EXPAND-BLINK-IMMORTAL
  #:matchup PvP
  #:archetype macro-3base
  #:summary "2-Gate Double-Gas Cyber opening into Stalker/Sentry Natural Nexus, Robotics Immortal/Observer, and Blink"

  #:steps
  ([14  pylon       #:placement main]
   [16  gateway]                                      ; 0:41 Gateway #1
   [17  assimilator]                                  ; 0:48 Assimilator #1
   [17  gateway]                                      ; 1:00 Gateway #2
   [18  cybernetics-core]                             ; 1:12 Cybernetics Core before 2nd gas
   [19  expand]                                       ; 1:35 Fast Natural Nexus (#2 ahead of Pylon #2 & Gas #2)
   [20  assimilator #:total 2]                        ; 1:44 Assimilator #2 right after Nexus (< 2:00)
   [21  pylon]                                        ; 1:48 Pylon #2 ahead of Stalker pair
   [@cyber stalker 2 #:chrono #t]                     ; 1:52 2x Stalkers for PvP safety
   [@cyber warp-gate-research]                        ; 1:58 Warp Gate
   [25  sentry]                                       ; Hallucination scout / ramp Force Field
   [28  robotics-facility]                            ; 2:55 Robotics Facility
   [@robo observer]
   [@robo immortal  #:chrono #t]                      ; 3:45 Immortal #1 backbone before Blink
   [35  gateway]                                      ; Gateway #3
   [38  twilight-council]                             ; 4:00 Twilight Council after Robo + Immortal
   [40  assimilator #:total 3])

  #:energy
  (#:chrono-targets (stalker immortal blink probe warp-gate-research protoss-ground-weapons-1)
   #:recall-reserve-under-attack? #t)

  #:branches
  ([(enemy-worker-rush?)               -> (abort-to-handoff #:posture defend-worker-rush)]
   [(enemy-cannon-rush?)               -> PvP-ANTI-1BASE-ALLIN]
   [(enemy-proxy-or-missing-prod?)     -> PvP-ANTI-1BASE-ALLIN]
   [(enemy-1base-allin? #:by 2:55)     -> PvP-ANTI-1BASE-ALLIN])

  #:handoff
  (#:at (all-steps-started?)
   #:comp ([stalker 0.45] [immortal 0.25] [zealot 0.20] [archon 0.10])
   #:tech-chain (robotics-facility twilight-council forge templar-archive)
   #:upgrades (blink charge
               protoss-ground-weapons-1 protoss-ground-armor-1
               protoss-ground-weapons-2 protoss-ground-armor-2
               protoss-ground-weapons-3 protoss-ground-armor-3
               protoss-shields-1 protoss-shields-2 protoss-shields-3)))
