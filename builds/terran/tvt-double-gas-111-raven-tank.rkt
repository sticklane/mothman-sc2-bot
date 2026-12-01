#lang racket/base
(require "../dsl.rkt")
(provide TvT-DOUBLE-GAS-111-RAVEN-TANK)

(define-build TvT-DOUBLE-GAS-111-RAVEN-TANK
  #:matchup TvT
  #:archetype macro-3base
  #:summary "15 Rax Double-Gas Reaper into Factory, Natural CC, 1-1-1 Tank/Viking/Raven control, and 3-Rax Bio-Tank"

  #:steps
  ([14  supply-depot #:placement main]
   [16  barracks]                                     ; 0:41 Barracks #1
   [16  refinery]                                     ; 0:44 Refinery #1
   [@rax reaper]
   [@rax orbital-command]                             ; 1:28 Orbital Command #1
   [19  expand]                                       ; 1:42 Natural Command Center (#2)
   [20  factory]                                      ; 1:52 Fast Factory
   [20  refinery #:total 2]                           ; 1:55 Refinery #2 for Factory + Starport
   [22  supply-depot]
   [@fac factory-techlab]
   [@fac starport]                                    ; 2:45 1-1-1 Starport
   [@factory-techlab siege-tank]                      ; 3:05 Defensive Siege Tank #1
   [@starport viking-fighter]                         ; 3:10 Air control Viking #1
   [@command-center orbital-command #:total 2]
   [30  starport-techlab]
   [@starport-techlab raven]                          ; 4:05 Anti-cloak / Interference Matrix Raven
   [34  barracks +2]
   [38  barracks-techlab]
   [@barracks-techlab stimpack]
   [46  engineering-bay])

  #:energy
  (#:mule-policy hold-one-scan-on-cloak-risk #:scan-reserve-sec 215.0)

  #:branches
  ([(enemy-worker-rush?)               -> (abort-to-handoff #:posture defend-worker-rush)]
   [(enemy-proxy-or-missing-prod?)     -> TvX-ANTI-PROXY-BUNKER-TANK]
   [(enemy-1base-allin? #:by 2:30)     -> TvX-ANTI-PROXY-BUNKER-TANK])

  #:handoff
  (#:at (started? stimpack)
   #:comp ([marine 0.45] [siege-tank 0.25] [viking-fighter 0.15] [medivac 0.15])
   #:tech-chain (barracks-reactor starport-reactor armory)
   #:upgrades (terran-infantry-weapons-1 combat-shield terran-infantry-armor-1
               terran-infantry-weapons-2 terran-ship-weapons-1)))
