#lang racket/base
(require "../dsl.rkt")
(provide PvZ-19-NEXUS-STARGATE-ORACLE-ARCHON)

(define-build PvZ-19-NEXUS-STARGATE-ORACLE-ARCHON
  #:matchup PvZ
  #:archetype tech-harass-expand
  #:summary "19-Nexus Gate FE into Adept scout, 2:21 Stargate Chrono Oracles, 3:50 3rd Nexus, and Charge/Archon/Storm"

  #:steps
  ([14  pylon       #:placement natural-wall]
   [16  gateway     #:placement natural-wall]         ; 0:41 Gateway #1
   [17  assimilator]                                  ; 0:50 Assimilator #1 (after wall Gateway starts)
   [19  expand]                                       ; 1:26 19-Nexus (#2)
   [19  cybernetics-core #:placement natural-wall]    ; 1:35 Cybernetics Core
   [21  assimilator #:total 2]                        ; 1:44 Assimilator #2
   [21  pylon       #:placement natural-wall]
   [@cyber adept    #:chrono #t]                      ; 2:08 Chrono scouting Adept
   [@cyber warp-gate-research]                        ; 2:14 Warp Gate
   [@cyber stargate]                                  ; 2:21 Pro 141s Stargate
   [@stargate oracle #:chrono #t]                     ; 2:52 Chrono Oracle #1
   [31  gateway     #:placement natural-wall]         ; 2:58 Safety Gateway #2 before 3rd Nexus
   [33  shield-battery #:placement natural]           ; 3:08 Front Natural Shield Battery vs Roach/Ling pressure
   [35  expand      #:when (natural-safe?)]           ; 3:25 Safe 3rd Nexus (#3)
   [37  oracle 2    #:chrono #t]                      ; 3:35 Safety / Stasis Oracle #2
   [40  assimilator #:total 3]                        ; 3:48 Geyser #3 (>= 34 Probes @ 4m)
   [41  gateway])                                     ; 3-Gate convergence into Robo/Charge handoff

  #:energy
  (#:chrono-targets (oracle probe warp-gate-research charge protoss-ground-weapons-1)
   #:recall-reserve-under-attack? #t)

  #:branches
  ([(enemy-worker-rush?)               -> (abort-to-handoff #:posture defend-worker-rush)]
   [(enemy-early-pool?)                -> PvZ-ANTI-EARLY-POOL]
   [(enemy-1base-allin? #:by 3:45)     -> PvZ-ANTI-EARLY-POOL]
   [(or (enemy-rush-detected?)
        (and (time>= 135.0) (not (natural-safe?)))) ; pro-data: >= 2:15 Roach/Ling pressure aborts greedy 3rd into defense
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
