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
   [@started:gateway assimilator]                     ; 0:48 Assimilator #1
   [17  gateway]                                      ; 1:00 Gateway #2
   [18  assimilator #:total 2]                        ; 1:02 Assimilator #2
   [19  cybernetics-core]                             ; 1:30 Cybernetics Core
   [20  pylon]
   [@cyber stalker 2 #:chrono #t]                     ; 2:05 2x Stalkers for PvP safety
   [@cyber warp-gate-research]                        ; 2:13 Warp Gate
   [22  expand]                                       ; 2:15 Safe Natural Nexus (#2) ahead of Sentry
   [26  sentry]                                       ; Hallucination scout / ramp Force Field
   [31  robotics-facility]                            ; 3:20 Robotics Facility
   [34  twilight-council]                             ; 3:38 Twilight Council
   [@robo observer]
   [@robo immortal  #:chrono #t]                      ; 4:15 Immortal #1
   [40  gateway]                                      ; Gateway #3
   [@twilight blink]                                  ; 4:40 Blink
   [44  assimilator #:total 3])

  #:energy
  (#:chrono-targets (stalker immortal blink warp-gate-research protoss-ground-weapons-1)
   #:recall-reserve-under-attack? #t)

  #:branches
  ([(enemy-worker-rush?)               -> (abort-to-handoff #:posture defend-worker-rush)]
   [(enemy-cannon-rush?)               -> PvP-ANTI-1BASE-ALLIN]
   [(enemy-proxy-or-missing-prod?)     -> PvP-ANTI-1BASE-ALLIN]
   [(enemy-1base-allin? #:by 2:55)     -> PvP-ANTI-1BASE-ALLIN])

  #:handoff
  (#:at (all-steps-started?)
   #:comp ([stalker 0.30] [immortal 0.25] [archon 0.20] [zealot 0.15] [disruptor 0.10])
   #:tech-chain (forge robotics-bay templar-archive)
   #:upgrades (protoss-ground-weapons-1 charge protoss-ground-weapons-2 extended-thermal-lance)))
