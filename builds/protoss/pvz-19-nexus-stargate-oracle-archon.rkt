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
   [34  expand]                                       ; 3:20 Fast 3rd Nexus (#3)
   [37  oracle 2    #:chrono #t]                      ; 3:35 Safety / Stasis Oracle #2
   [39  assimilator #:total 3]                        ; 3:45 Geyser #3 (>= 35 Probes @ 4m)
   [44  twilight-council]
   [45  gateway +2]                                   ; 3-Gate before Charge surge
   [49  assimilator #:total 4]                        ; Geyser #4 on Natural/3rd
   [52  forge])

  #:energy
  (#:chrono-targets (oracle probe warp-gate-research charge protoss-ground-weapons-1)
   #:recall-reserve-under-attack? #t)

  #:branches
  ([(enemy-worker-rush?)               -> (abort-to-handoff #:posture defend-worker-rush)]
   [(enemy-early-pool?)                -> PvZ-ANTI-EARLY-POOL]
   [(enemy-1base-allin? #:by 2:20)     -> PvZ-ANTI-EARLY-POOL])

  #:handoff
  (#:at (and (started? twilight-council) (>= total-bases 3))
   #:comp ([zealot 0.35] [immortal 0.25] [archon 0.25] [stalker 0.15])
   #:tech-chain (robotics-facility templar-archive robotics-bay)
   #:upgrades (charge protoss-ground-weapons-1 psi-storm
               protoss-ground-weapons-2 protoss-ground-armor-1)))
