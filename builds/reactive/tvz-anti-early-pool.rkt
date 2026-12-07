#lang racket/base
(require "../dsl.rkt")
(provide TvZ-ANTI-EARLY-POOL)

(define-build TvZ-ANTI-EARLY-POOL
  #:matchup TvZ
  #:archetype defensive-anti-allin
  #:summary "Hold 12-Pool, 13/12 Ling-Bane, or Ravager rush: seal main wall, Marines + Bunker + high-ground CC + Siege Tanks"

  #:steps
  ([14  supply-depot     #:placement main]
   [16  barracks         #:placement main]
   [16  refinery]
   [17  supply-depot     #:placement main]
   [@rax marine 4]
   [@rax orbital-command]
   [@rax bunker          #:placement main]
   [20  factory]
   [22  expand           #:placement in-main-safe]
   [23  refinery         #:total 2]
   [24  barracks-reactor]
   [@fac factory-techlab]
   [@fac starport]
   [@factory-techlab siege-tank 2]
   [@command-center orbital-command #:total 2])

  #:energy
  (#:mule-policy hold-one-scan-on-cloak-risk #:scan-reserve-sec 190.0)

  #:branches ()

  #:handoff
  (#:at (all-steps-started?)
   #:comp ([marine 0.50] [siege-tank 0.25] [medivac 0.15] [marauder 0.10])
   #:tech-chain (factory factory-techlab starport barracks-techlab starport-reactor engineering-bay armory)
   #:upgrades (stimpack combat-shield
               terran-infantry-weapons-1 terran-infantry-armor-1
               terran-infantry-weapons-2 terran-infantry-armor-2
               terran-vehicle-weapons-1 terran-vehicle-and-ship-plating-1
               terran-infantry-weapons-3 terran-infantry-armor-3
               terran-vehicle-weapons-2 terran-vehicle-and-ship-plating-2
               terran-vehicle-weapons-3 terran-vehicle-and-ship-plating-3)))
