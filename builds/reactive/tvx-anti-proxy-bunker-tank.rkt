#lang racket/base
(require "../dsl.rkt")
(provide TvX-ANTI-PROXY-BUNKER-TANK)

(define-build TvX-ANTI-PROXY-BUNKER-TANK
  #:matchup TvT
  #:archetype defensive-anti-allin
  #:summary "Hold proxy 2-Rax Reaper/Marauder, cannon rush, or 1-base all-in: double gas, main Bunker, Siege Tanks, Viking, and Raven"

  #:steps
  ([14  supply-depot     #:placement main]
   [15  barracks         #:placement main]
   [15  refinery]
   [16  refinery         #:total 2]
   [18  supply-depot     #:placement main]
   [@rax marine 4]
   [@rax orbital-command]
   [@rax bunker          #:placement main]
   [20  factory]
   [@fac factory-techlab]
   [@fac starport]
   [@factory-techlab siege-tank 2]
   [@starport viking-fighter]
   [23  supply-depot]
   [28  expand           #:placement in-main-safe]
   [30  starport-techlab]
   [@starport-techlab raven]
   [@command-center orbital-command #:total 2])

  #:energy
  (#:mule-policy hold-one-scan-on-cloak-risk #:scan-reserve-sec 180.0)

  #:branches
  ([(enemy-worker-rush?) -> (abort-to-handoff #:posture defend-worker-rush)]
   [(and (not (enemy-proxy-or-missing-prod?))
         (not (enemy-1base-double-gas?))
         (not (enemy-1base-allin?))
         (not (enemy-cannon-rush?))
         (natural-safe?)
         (>= total-bases 2)
         (started? factory))
    -> (abort-to-handoff #:posture macro-expand)])

  #:handoff
  (#:at (all-steps-started?)
   #:comp ([marine 0.45] [siege-tank 0.25] [viking-fighter 0.15] [medivac 0.15])
   #:tech-chain (factory factory-techlab starport barracks-techlab barracks-reactor engineering-bay armory)
   #:upgrades (stimpack combat-shield
               terran-infantry-weapons-1 terran-infantry-armor-1
               terran-infantry-weapons-2 terran-infantry-armor-2
               terran-vehicle-weapons-1 terran-vehicle-and-ship-plating-1
               terran-infantry-weapons-3 terran-infantry-armor-3
               terran-vehicle-weapons-2 terran-vehicle-and-ship-plating-2
               terran-vehicle-weapons-3 terran-vehicle-and-ship-plating-3)))
