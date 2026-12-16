#lang racket/base
(require "../dsl.rkt")
(provide TvT-DOUBLE-GAS-111-RAVEN-TANK)

(define-build TvT-DOUBLE-GAS-111-RAVEN-TANK
  #:matchup TvT
  #:archetype macro-3base
  #:summary "Reaper expand into one scouting Hellion, Tank and Viking coverage, then Stim and Raven"

  #:steps
  ([14  supply-depot #:placement main]
   [16  barracks]                                     ; 0:41 Rax-First Barracks #1 (before Refinery #1)
   [16  refinery]                                     ; 0:43 Refinery #1 after Barracks #1
   [@rax reaper]                                      ; 1:27 Scouting Reaper
   [@rax orbital-command]                             ; 1:28 Orbital Command #1
   [@started:orbital-command expand]                  ; 1:44 Natural Command Center (#2 on Pro GM timing)
   [20  factory]                                      ; 1:55 Fast Factory right after Natural CC
   [21  refinery #:total 2]                           ; 2:00 Refinery #2 (completes ahead of Starport)
   [22  supply-depot]
   [@command-center orbital-command #:total 2]
   ;; The Factory can attach its lab as soon as the scout leaves.
   ;; The anti-Reaper response can still request more Hellions under pressure.
   [@fac hellion]
   [@fac starport]
   [@fac factory-techlab]
   [@factory-techlab siege-tank]
   [@starport viking-fighter]
   [22  barracks-techlab]
   [@barracks-techlab stimpack]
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
