#lang racket/base
(require "../dsl.rkt")
(provide TvT-DOUBLE-GAS-111-RAVEN-TANK)

(define-build TvT-DOUBLE-GAS-111-RAVEN-TANK
  #:matchup TvT
  #:archetype macro-3base
  #:summary "15 Rax Double-Gas Reaper into Factory, Natural CC, 1-1-1 Tank/Viking/Raven control, and 3-Rax Bio-Tank"

  #:steps
  ([14  supply-depot #:placement main]
   [15  refinery]                                     ; 0:28 Gas-First Refinery #1 for fast 1:47 Factory
   [16  barracks]                                     ; 0:41 Barracks #1
   [@rax reaper]
   [@rax orbital-command]                             ; 1:28 Orbital Command #1
   [18  factory #:pull-off-gas 3]                     ; 1:47 Fast Factory before CC (TvT Reaper safety)
   [19  expand]                                       ; 1:54 Natural Command Center (#2 < 116.6s)
   [20  refinery #:total 2]                           ; 1:59 Refinery #2 (completes 2:20 before Factory @ 2:23!)
   [21  barracks-techlab #:resaturate-gas #t]         ; 2:02 TechLab on Barracks #1 for ~265s Stim
   [22  supply-depot]
   [@barracks-techlab stimpack]                       ; 2:25 Stimpack start -> ~265s completion
   [@fac hellion 2]                                   ; 2:23 Pair of Hellions before TechLab for Reaper/map safety
   [@fac starport]                                    ; 2:45 1-1-1 Starport in parallel with Hellions
   [@starport factory-techlab]                        ; TechLab after 2 Hellions are out
   [@factory-techlab siege-tank]                      ; Defensive Siege Tank #1
   [@starport viking-fighter]                         ; 3:10 Air control Viking #1
   [@command-center orbital-command #:total 2]
   [30  starport-techlab]
   [@starport-techlab raven]                          ; 4:05 Anti-cloak / Interference Matrix Raven
   [34  barracks +2]
   [46  engineering-bay])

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
