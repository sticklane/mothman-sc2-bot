#lang racket/base
(require "../dsl.rkt")
(provide PvT-ANTI-1BASE-PROXY)

(define-build PvT-ANTI-1BASE-PROXY
  #:matchup PvT
  #:archetype defensive-anti-allin
  #:summary "Hold 1-base Terran proxy Rax/Factory/Starport: 2-Gate Cyber before Nexus, Shield Battery, Robotics Observer + Immortals"

  #:steps
  ([14  pylon            #:placement main]
   [16  gateway          #:placement main]
   [@started:gateway assimilator]
   [18  cybernetics-core #:placement main]
   [19  assimilator      #:total 2]
   [19  pylon            #:placement main]
   [@cyber stalker 2     #:chrono #t]
   [@cyber warp-gate-research]
   [@cyber shield-battery #:placement main]
   [23  gateway]
   [24  robotics-facility]
   [@robo observer]
   [@robo immortal 2     #:chrono #t]
   [32  expand           #:when (natural-safe?)]
   [36  twilight-council]
   [38  gateway])

  #:energy
  (#:chrono-targets (stalker immortal observer blink)
   #:recall-reserve-under-attack? #t)

  #:branches ()

  #:handoff
  (#:at (and (done? warp-gate-research) (>= total-bases 2))
   #:comp ([stalker 0.35] [immortal 0.25] [zealot 0.20] [colossus 0.20])
   #:tech-chain (robotics-bay forge)
   #:upgrades (blink extended-thermal-lance charge protoss-ground-weapons-1 protoss-ground-armor-1)))
