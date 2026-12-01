#lang racket/base
(require "../dsl.rkt")
(provide TvZ-REAPER-FE-111-BIO-TANK)

(define-build TvZ-REAPER-FE-111-BIO-TANK
  #:matchup TvZ
  #:archetype macro-3base
  #:summary "14 Depot, 16 Rax Reaper FE into 1-1-1 Reactor Hellions, Starport, 4:15 3rd CC, and +1/+1 Bio-Tank"

  #:steps
  ([14  supply-depot #:placement natural-wall]
   [16  barracks     #:placement natural-wall]        ; 0:41 Barracks #1
   [16  refinery]                                     ; 0:44 Refinery #1
   [@rax reaper]                                      ; 1:27 Scouting Reaper
   [@rax orbital-command]                             ; 1:28 Orbital Command #1
   [19  expand]                                       ; 1:41 Natural Command Center (#2)
   [21  factory]                                      ; 1:54 Factory
   [21  barracks-reactor]                             ; 1:58 Reactor on Rax for Factory swap
   [22  supply-depot #:placement natural-wall]
   [23  refinery #:total 2]                           ; 2:15 Refinery #2 (@20 workers, after CC #2)
   [@command-center orbital-command #:total 2]
   [@fac starport]                                    ; 2:42 1-1-1 Starport
   [@fac hellion 4 #:swap-addon reactor]              ; 2:45 Swap Factory onto Reactor -> 4 Hellions
   [34  barracks +2]                                  ; Converge to 3-Rax Bio
   [36  barracks-techlab]
   [@barracks-techlab stimpack]                       ; 4:20 Stimpack
   [40  expand #:placement in-main-safe]              ; 4:17 3rd Command Center (#3)
   [46  engineering-bay +2])                          ; 4:50 Double E-Bay for +1/+1

  #:energy
  (#:mule-policy hold-one-scan-on-cloak-risk #:scan-reserve-sec 225.0)

  #:branches
  ([(enemy-worker-rush?)               -> (abort-to-handoff #:posture defend-worker-rush)]
   [(enemy-early-pool?)                -> TvZ-ANTI-EARLY-POOL]
   [(enemy-proxy-or-missing-prod?)     -> TvX-ANTI-PROXY-BUNKER-TANK])

  #:handoff
  (#:at (and (started? stimpack) (>= total-bases 3))
   #:comp ([marine 0.55] [siege-tank 0.20] [medivac 0.15] [marauder 0.10])
   #:tech-chain (starport-reactor factory-techlab armory ghost-academy)
   #:upgrades (terran-infantry-weapons-1 terran-infantry-armor-1 combat-shield
               concussive-shells terran-infantry-weapons-2 terran-infantry-armor-2 drilling-claws)))
