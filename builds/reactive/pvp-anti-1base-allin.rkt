#lang racket/base
(require "../dsl.rkt")
(provide PvP-ANTI-1BASE-ALLIN)

(define-build PvP-ANTI-1BASE-ALLIN
  #:matchup PvP
  #:archetype defensive-anti-allin
  #:summary "Hold PvP cannon rush, proxy Robo, or 4-Gate: 2-Gate Cyber, Stalkers + Sentry, dual Batteries, and Chrono Immortals"

  #:steps
  ([14  pylon            #:placement main]
   [16  gateway          #:placement main]
   [@started:gateway assimilator]
   [17  gateway          #:placement main]
   [18  assimilator      #:total 2]
   [19  cybernetics-core]
   [20  pylon            #:placement main]
   [@cyber stalker 2     #:chrono #t]
   [@cyber warp-gate-research]
   [@cyber shield-battery 2 #:placement main]
   [25  sentry]
   [26  robotics-facility]
   [@robo immortal       #:chrono #t]
   [28  expand           #:when (natural-safe?)]
   [@robo immortal       #:total 2 #:chrono #t]
   [@robo observer]
   [40  twilight-council])

  #:energy
  (#:chrono-targets (stalker immortal warp-gate-research blink)
   #:recall-reserve-under-attack? #t)

  #:branches ()

  #:handoff
  (#:at (all-steps-started?)
   #:comp ([stalker 0.40] [immortal 0.30] [zealot 0.15] [archon 0.15])
   #:tech-chain (robotics-facility twilight-council forge templar-archive)
   #:upgrades (blink charge
               protoss-ground-weapons-1 protoss-ground-armor-1
               protoss-ground-weapons-2 protoss-ground-armor-2
               protoss-ground-weapons-3 protoss-ground-armor-3)))
