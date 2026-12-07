#lang racket/base
(require "../dsl.rkt")
(provide PvZ-ANTI-EARLY-POOL)

(define-build PvZ-ANTI-EARLY-POOL
  #:matchup PvZ
  #:archetype defensive-anti-allin
  #:summary "Hold 12-Pool or early Ling/Bane flood: Cyber before Nexus, Chrono Zealot + Adept + Shield Battery, then safe Natural"

  #:steps
  ([14  pylon            #:placement natural-wall]
   [16  gateway          #:placement natural-wall]
   [@started:gateway assimilator]
   [17  cybernetics-core #:placement natural-wall]
   [18  zealot           #:chrono #t]
   [19  pylon            #:placement natural-wall]
   [@cyber adept         #:chrono #t]
   [@cyber warp-gate-research]
   [@cyber shield-battery #:placement natural-wall]
   [23  stalker]
   [25  expand           #:when (natural-safe?)]
   [26  assimilator      #:total 2]
   [28  stargate]
   [@stargate oracle     #:chrono #t]
   [34  gateway +2])

  #:energy
  (#:chrono-targets (zealot adept oracle warp-gate-research)
   #:recall-reserve-under-attack? #t)

  #:branches ()

  #:handoff
  (#:at (all-steps-started?)
   #:comp ([zealot 0.35] [immortal 0.25] [archon 0.25] [stalker 0.15])
   #:tech-chain (twilight-council robotics-facility forge templar-archive)
   #:upgrades (charge blink
               protoss-ground-weapons-1 protoss-ground-armor-1
               psi-storm
               protoss-ground-weapons-2 protoss-ground-armor-2
               protoss-ground-weapons-3 protoss-ground-armor-3)))
