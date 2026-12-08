#lang racket/base
(require "../dsl.rkt")
(provide TvP-REAPER-FE-3RAX-STIM)

(define-build TvP-REAPER-FE-3RAX-STIM
  #:matchup TvP
  #:archetype macro-3base
  #:summary "Reaper FE into 1-1-1 Mine/Tank safety, Starport Medivacs, 3-Rax Stim/Combat/Concussive, and 3rd CC"

  #:steps
  ([14  supply-depot #:placement main]
   [16  barracks]                                     ; 0:40 Barracks #1
   [16  refinery]                                     ; 0:43 Refinery #1
   [@rax reaper]                                      ; 1:27 Scouting Reaper
   [@rax orbital-command]                             ; 1:28 Orbital Command #1
   [@started:orbital-command expand]                  ; 1:41 Natural Command Center (#2)
   [19  refinery #:total 2]                           ; 1:47 Refinery #2 before 2:00
   [20  factory]                                      ; 1:56 Factory
   [21  supply-depot]
   [22  barracks-techlab]                             ; 2:06 TechLab on Barracks #1 for ~265s Stim
   [@barracks-techlab stimpack]                       ; 2:26 Stimpack start -> ~265s completion
   [@command-center orbital-command #:total 2]
   [@fac starport]                                    ; 2:39 Starport
   [@fac factory-techlab]                             ; 2:45 Cyclone / Tank safety vs Blink/Prism
   [32  barracks +2]                                  ; 3-Rax Bio convergence
   [34  barracks-reactor]
   [42  engineering-bay]                              ; 4:44 +1 Infantry Weapons & Turret unlock
   [44  refinery #:total 3]
   [52  expand #:placement in-main-safe]              ; 5:35 3rd Command Center (#3) after Bio-Medivac spike
   [58  barracks +2])                                 ; 5-Rax macro infrastructure before GhostAcademy handoff

  #:energy
  (#:mule-policy hold-one-scan-on-cloak-risk #:scan-reserve-sec 220.0)

  #:branches
  ([(enemy-worker-rush?)               -> (abort-to-handoff #:posture defend-worker-rush)]
   [(enemy-cannon-rush?)               -> TvX-ANTI-PROXY-BUNKER-TANK]
   [(enemy-proxy-or-missing-prod?)     -> TvX-ANTI-PROXY-BUNKER-TANK]
   [(enemy-1base-allin? #:by 2:55)     -> TvX-ANTI-PROXY-BUNKER-TANK])

  #:handoff
  (#:at (all-steps-started?)
   #:comp ([marine 0.40] [marauder 0.25] [medivac 0.15] [siege-tank 0.10] [viking-fighter 0.05] [ghost 0.05])
   #:tech-chain (barracks-techlab barracks-reactor factory factory-techlab starport starport-reactor engineering-bay ghost-academy armory)
   #:upgrades (terran-infantry-weapons-1 combat-shield concussive-shells
               terran-infantry-armor-1 terran-infantry-weapons-2 terran-infantry-armor-2
               personal-cloaking
               terran-infantry-weapons-3 terran-infantry-armor-3
               terran-vehicle-weapons-1 terran-vehicle-and-ship-plating-1
               terran-vehicle-weapons-2 terran-vehicle-and-ship-plating-2
               terran-vehicle-weapons-3 terran-vehicle-and-ship-plating-3)))
