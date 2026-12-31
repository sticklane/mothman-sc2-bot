#lang racket/base
(require "../dsl.rkt")
(provide TvZ-REAPER-FE-111-BIO-TANK)

(define-build TvZ-REAPER-FE-111-BIO-TANK
  #:matchup TvZ
  #:archetype macro-3base
  #:summary "14 Depot, 16 Rax Reaper FE into 1-1-1 Reactor Hellions, Starport, 4:15 3rd CC, and +1/+1 Bio-Tank"

  ;; Keep the first wall together even if a scout triggers the early-pool branch.
  #:steps
  ([14  supply-depot #:placement main]
   [16  barracks     #:placement main]                ; 0:41 Barracks #1
   [16  refinery]                                     ; 0:44 Refinery #1
   [@rax reaper]                                      ; 1:27 Scouting Reaper
   [@rax orbital-command]                             ; 1:28 Orbital Command #1
   [@started:orbital-command expand]                  ; 1:41 Natural Command Center (#2)
   [20  factory              #:when (>= total-bases 2)] ; 1:54 Factory (strictly after Natural CC started)
   [21  barracks-techlab     #:when (>= total-bases 2)] ; 1:58 TechLab on Barracks #1 for ~265s Stim
   [22  supply-depot #:placement main]
   [23  refinery #:total 2   #:when (>= total-bases 2)] ; 2:15 Refinery #2 (@20 workers, after CC #2)
   [@barracks-techlab stimpack #:when (>= total-bases 2)] ; 2:22 Stimpack start -> ~265s completion
   [@command-center orbital-command #:total 2]
   [@fac factory-reactor     #:when (>= total-bases 2)] ; 2:38 Reactor on Factory #1
   [@fac starport            #:when (>= total-bases 2)] ; 2:42 1-1-1 Starport
   [@factory-reactor hellion 4]                       ; 3:00 4 Reactor Hellions for map control
   [32  expand #:placement in-main-safe]              ; 3:45 3rd Command Center (#3 before 3-Rax)
   [34  barracks +2]                                  ; Converge to 3-Rax Bio
   [36  barracks-reactor]
   [38  factory #:total 2]                            ; Factory #2 for TechLab + Siege Tanks
   [39  factory-techlab]
   [@factory-techlab siege-tank 1]
   [46  engineering-bay +2])                          ; 4:50 Double E-Bay for +1/+1

  #:energy
  (#:mule-policy hold-one-scan-on-cloak-risk #:scan-reserve-sec 225.0)

  #:branches
  ([(enemy-worker-rush?)               -> (abort-to-handoff #:posture defend-worker-rush)]
   [(enemy-early-pool?)                -> TvZ-ANTI-EARLY-POOL]
   [(enemy-proxy-or-missing-prod?)     -> TvX-ANTI-PROXY-BUNKER-TANK]
   [(enemy-1base-allin? #:by 2:55)     -> TvX-ANTI-PROXY-BUNKER-TANK])

  #:handoff
  (#:at (all-steps-started?)
   #:comp ([marine 0.55] [siege-tank 0.20] [medivac 0.15] [marauder 0.10])
   #:tech-chain (barracks-techlab barracks-reactor factory factory-techlab starport starport-reactor engineering-bay armory ghost-academy)
   #:upgrades (terran-infantry-weapons-1 terran-infantry-armor-1 combat-shield concussive-shells
               terran-infantry-weapons-2 terran-infantry-armor-2
               terran-vehicle-weapons-1 terran-vehicle-and-ship-plating-1 drilling-claws
               terran-infantry-weapons-3 terran-infantry-armor-3
               terran-vehicle-weapons-2 terran-vehicle-and-ship-plating-2
               terran-vehicle-weapons-3 terran-vehicle-and-ship-plating-3)))
