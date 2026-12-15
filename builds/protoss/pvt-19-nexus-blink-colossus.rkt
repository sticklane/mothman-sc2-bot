#lang racket/base
(require "../dsl.rkt")
(provide PvT-19-NEXUS-BLINK-COLOSSUS)

(define-build PvT-19-NEXUS-BLINK-COLOSSUS
  #:matchup PvT
  #:archetype macro-3base
  #:summary "20-Nexus 1-Gate FE into Blink Stalkers, Robotics Observer/Immortal, 4:05 3rd Nexus, and Colossus/Charge"

  #:steps
  ([14  pylon]
   [16  gateway]                                      ; 0:38 Gateway #1
   [17  assimilator]                                  ; 0:47 Assimilator #1
   [19  expand]                                       ; 1:29 19-Nexus (#2 on Pro GM timing)
   [20  cybernetics-core]                             ; 1:36 Cybernetics Core
   [21  assimilator #:total 2]                        ; 1:46 Assimilator #2
   [22  pylon]
   [@cyber adept    #:chrono #t]                      ; 2:05 Scouting/Reaper-defense Adept
   [@cyber warp-gate-research]                        ; 2:08 Warp Gate
   [24  stalker     #:chrono #t]                      ; 2:24 Early Stalker #1 before Twilight (anti-Reaper safety)
   [26  twilight-council]                             ; 2:35 Fast Twilight for Blink vs Mine drop
   [27  stalker 2]                                    ; 2:50 Stalker #2 before Robo (1 Adept + 2 Stalkers <= 3:15)
   [@twilight blink #:chrono #t]                      ; 3:12 Blink
   [30  robotics-facility]                            ; 3:18 Robotics Facility for Observer
   [31  gateway]                                      ; Gateway #2 before 3rd Nexus
   [32  stalker 3]
   [34  gateway]                                      ; Gateway #3 (3-Gate Blink convergence before 3rd Nexus)
   [@robo observer]                                   ; 3:55 Observer #1
   [38  expand]                                       ; 4:02 3rd Nexus (#3)
   [44  assimilator +2]
   [50  robotics-bay]                                 ; 4:50 Colossus tech
   [52  forge])

  #:energy
  (#:chrono-targets (blink adept stalker probe warp-gate-research colossus charge protoss-ground-weapons-1)
   #:recall-reserve-under-attack? #t)

  #:branches
  ([(enemy-worker-rush?)               -> (abort-to-handoff #:posture defend-worker-rush)]
   [(enemy-proxy-or-missing-prod?)     -> PvT-ANTI-1BASE-PROXY]
   [(enemy-1base-double-gas?)          -> PvT-ANTI-1BASE-PROXY]
   [(enemy-1base-allin? #:by 2:55)     -> PvT-ANTI-1BASE-PROXY])

  #:handoff
  (#:at (all-steps-started?)
   #:comp ([stalker 0.30] [zealot 0.30] [colossus 0.20] [immortal 0.10] [archon 0.10])
   #:tech-chain (twilight-council robotics-facility forge robotics-bay templar-archive)
   #:upgrades (extended-thermal-lance charge
               protoss-ground-weapons-1 protoss-ground-armor-1
               psi-storm
               protoss-ground-weapons-2 protoss-ground-armor-2
               protoss-ground-weapons-3 protoss-ground-armor-3
               protoss-shields-1 protoss-shields-2 protoss-shields-3)))
