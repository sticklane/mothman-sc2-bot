#lang racket/base
(require "../dsl.rkt")
(provide PvZ-19-NEXUS-STARGATE-ORACLE-ARCHON)

(define-build PvZ-19-NEXUS-STARGATE-ORACLE-ARCHON
  #:matchup PvZ
  #:archetype tech-harass-expand
  #:summary "19-Nexus natural wall with two Adepts, an Oracle and Robotics before the third Nexus"

  #:steps
  ;; pro-data: 124 of 129 PvZ fast expands put the first Pylon, Gateway and Core
  ;; within 14 tiles of the natural Nexus by 2:35 (2024 and 2025 replays).
  ([14  pylon             #:placement natural-wall]
   [16  gateway           #:placement natural-wall]
   [17  assimilator]                                  ; 0:50 Assimilator #1
   [19  expand]                                       ; 1:26 19-Nexus (#2)
   [19  cybernetics-core  #:placement natural-wall]
   [21  assimilator       #:total 2]                  ; 1:44 Assimilator #2
   [21  pylon             #:placement main]           ; Power the Stargate and Robo
   [@cyber adept          #:chrono #t]                ; 2:08 Chrono scouting Adept
   [@cyber warp-gate-research]                        ; 2:14 Warp Gate
   [@cyber stargate       #:placement in-main-safe]   ; 2:21 Pro 141s Stargate
   [@cyber adept 2]                                   ; Second Adept for the wall
   [@stargate oracle      #:chrono #t]                ; 2:52 Chrono Oracle #1
   [31  gateway           #:placement natural-wall]   ; 2:58 Safety Gateway #2 at Natural wall
   [32  robotics-facility #:placement in-main-safe]   ; 3:15 Early Robotics Facility before 3rd Nexus / Oracle #2
   [34  shield-battery    #:placement natural]        ; 3:22 Front Natural Shield Battery vs Roach/Ling pressure
   [36  expand            #:when (natural-safe?)]     ; 3:50 Safe 3rd Nexus (#3) while Robo finishes
   [@robo immortal        #:chrono #t]                ; 3:58 Chrono Immortal #1 before 5:45 Roach-Ling floods
   [38  assimilator       #:total 3]                  ; 4:00 Geyser #3 ahead of Oracle #2
   [40  oracle 2          #:chrono #t]                ; 4:08 Safety / Stasis Oracle #2
   [41  gateway])                                     ; 3-Gate convergence into Charge/Archon handoff

  #:energy
  (#:chrono-targets (immortal oracle probe warp-gate-research charge protoss-ground-weapons-1)
   #:recall-reserve-under-attack? #t)

  #:branches
  ([(enemy-worker-rush?)               -> (abort-to-handoff #:posture defend-worker-rush)]
   [(enemy-early-pool?)                -> PvZ-ANTI-EARLY-POOL]
   [(and (enemy-1base-allin? #:by 3:45)
         (not (started? robotics-facility))
         (< ready-bases 2))            -> PvZ-ANTI-EARLY-POOL]
   [(or (enemy-rush-detected?)
        (enemy-1base-allin?)
        (and (time>= 135.0) (not (natural-safe?)))) ; pro-data: >= 2:15 Roach/Ling flood aborts greedy 3rd/Oracle #2 into defend-rush handoff
    -> (abort-to-handoff #:posture defend-rush)])

  #:handoff
  (#:at (all-steps-started?)
   #:comp ([zealot 0.35] [immortal 0.25] [archon 0.25] [stalker 0.15])
   #:tech-chain (robotics-facility twilight-council forge templar-archive robotics-bay)
   #:upgrades (charge blink
               protoss-ground-weapons-1 protoss-ground-armor-1
               psi-storm
               protoss-ground-weapons-2 protoss-ground-armor-2
               protoss-ground-weapons-3 protoss-ground-armor-3
               protoss-shields-1 protoss-shields-2 protoss-shields-3)))
