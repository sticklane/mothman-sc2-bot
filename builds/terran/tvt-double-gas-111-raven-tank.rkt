#lang racket/base
(require "../dsl.rkt")
(provide TvT-DOUBLE-GAS-111-RAVEN-TANK)

(define-build TvT-DOUBLE-GAS-111-RAVEN-TANK
  #:matchup TvT
  #:archetype macro-3base
  #:summary "16 Rax Reaper FE into fast 1:45 Natural CC, Factory Hellion safety, 1-1-1 Tank/Viking/Raven control, and 4:35 3rd CC"

  #:steps
  ([14  supply-depot #:placement main]
   [16  barracks]                                     ; 0:41 Rax-First Barracks #1 (before Refinery #1)
   [16  refinery]                                     ; 0:43 Refinery #1 after Barracks #1
   [@rax reaper]                                      ; 1:27 Scouting Reaper
   [@rax orbital-command]                             ; 1:28 Orbital Command #1
   [@started:orbital-command expand]                  ; 1:44 Natural Command Center (#2 on Pro GM timing)
   [20  factory]                                      ; 1:55 Fast Factory right after Natural CC
   [21  refinery #:total 2]                           ; 2:00 Refinery #2 (completes ahead of Starport)
   [22  barracks-techlab]                             ; 2:05 TechLab on Barracks #1 for ~265s Stim
   [22  supply-depot]
   [@barracks-techlab stimpack]                       ; 2:25 Stimpack start -> ~265s completion
   [@command-center orbital-command #:total 2]
   [@fac hellion 2]                                   ; 2:28 Pair of Hellions before TechLab for Reaper/map safety
   [@fac starport]                                    ; 2:45 1-1-1 Starport in parallel with Hellions
   [@starport factory-techlab]                        ; TechLab after 2 Hellions are out
   [@factory-techlab siege-tank]                      ; Defensive Siege Tank #1
   [@starport viking-fighter]                         ; 3:10 Air control Viking #1
   [30  starport-techlab]
   [@starport-techlab raven]                          ; 4:05 Anti-cloak / Interference Matrix Raven
   [34  barracks +2]
   [44  engineering-bay]
   [46  expand #:placement in-main-safe])             ; 4:45 3rd Command Center (#3 on Pro GM timing)

  #:energy
  (#:mule-policy hold-one-scan-on-cloak-risk #:scan-reserve-sec 215.0)

  #:branches
  ([(enemy-worker-rush?)               -> (abort-to-handoff #:posture defend-worker-rush)]
   [(enemy-proxy-or-missing-prod?)     -> TvX-ANTI-PROXY-BUNKER-TANK]
   [(enemy-1base-allin? #:by 2:55)     -> TvX-ANTI-PROXY-BUNKER-TANK])

  #:handoff
  (#:at (all-steps-started?)
   #:comp ([marine 0.32] [marauder 0.15] [siege-tank 0.25] [viking-fighter 0.14] [medivac 0.14])
   #:tech-chain (barracks-techlab barracks-reactor factory factory-techlab starport starport-techlab engineering-bay armory)
   #:upgrades (combat-shield concussive-shells
               terran-infantry-weapons-1 terran-infantry-armor-1
               terran-vehicle-weapons-1 terran-vehicle-and-ship-plating-1 terran-ship-weapons-1
               terran-infantry-weapons-2 terran-infantry-armor-2
               terran-vehicle-weapons-2 terran-vehicle-and-ship-plating-2 terran-ship-weapons-2
               terran-infantry-weapons-3 terran-infantry-armor-3
               terran-vehicle-weapons-3 terran-vehicle-and-ship-plating-3 terran-ship-weapons-3)))
