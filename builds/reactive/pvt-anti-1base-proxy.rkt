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
   [20  gateway          #:placement main]
   [@cyber shield-battery #:placement main #:parallel #t]
   [@cyber stalker 2     #:chrono #t]
   [@cyber warp-gate-research]
   [23  shield-battery   #:total 2 #:placement main #:parallel #t]
   [24  expand           #:when (or (natural-safe?) (time>= 200.0)) #:parallel #t] ; pro-data: unlock Natural when safe or >= 200s without active home breach
   [26  robotics-facility]
   [@robo observer]
   [@robo immortal 2     #:chrono #t]
   [36  twilight-council]
   [38  gateway])

  #:energy
  (#:chrono-targets (stalker immortal observer blink)
   #:recall-reserve-under-attack? #t)

  #:branches
  ([(enemy-worker-rush?) -> (abort-to-handoff #:posture defend-worker-rush)]
   [(and (not (enemy-proxy-or-missing-prod?))
         (not (enemy-1base-double-gas?))
         (not (enemy-1base-allin?))
         (not (enemy-cannon-rush?))
         (natural-safe?)
         (>= total-bases 2)
         (started? robotics-facility))
    -> (abort-to-handoff #:posture macro-expand)])

  #:handoff
  (#:at (all-steps-started?)
   #:comp ([stalker 0.35] [immortal 0.25] [zealot 0.20] [colossus 0.20])
   #:tech-chain (robotics-facility twilight-council forge robotics-bay templar-archive)
   #:upgrades (blink charge extended-thermal-lance
               protoss-ground-weapons-1 protoss-ground-armor-1
               psi-storm
               protoss-ground-weapons-2 protoss-ground-armor-2
               protoss-ground-weapons-3 protoss-ground-armor-3)))
