#lang racket/base
(require "../dsl.rkt")
(provide tvt-1base-111-tank-bunker)

(define-build tvt-1base-111-tank-bunker
  #:matchup TvT
  #:archetype one-base-all-in
  #:summary "23-SCV 1-Base double-gas 1-1-1 Reactor Marines, Siege Tanks, Vikings, and forward containment Bunker"

  #:steps
  ([13  supply-depot]
   [15  barracks]
   [15  refinery]
   [16  refinery         #:total 2]
   [18  supply-depot]
   [19  factory]
   [19  orbital-command]
   [20  barracks-reactor]
   [@fac factory-techlab]
   [@fac starport]
   [23  supply-depot]
   [24  bunker           #:placement proxy]
   [@factory-techlab siege-tank 2]
   [@starport viking-fighter 2]
   [34  marine 12])

  #:energy
  (#:mule-policy save-for-push #:scan-reserve-sec 220.0)

  #:branches
  ([(enemy-worker-rush?) -> (abort-to-handoff #:posture defend-worker-rush)]
   [(enemy-cannon-rush?) -> (abort-to-handoff #:posture defend-rush)]
   [(and (time>= 135.0) (not (natural-safe?))) ; pro-data: >= 2:15 home breach shifts to defend-rush
    -> (abort-to-handoff #:posture defend-rush)])

  #:handoff
  (#:at (all-steps-started?)
   #:worker-cap 23
   #:release-at 390.0
   #:max-bases 1
   #:comp ([siege-tank 0.35] [marine 0.35] [viking-fighter 0.20] [medivac 0.10])
   #:tech-chain (factory factory-techlab starport engineering-bay)
   #:upgrades ())

  #:cheese
  (#:worker-cap 23
   #:max-bases 1
   #:proxy-kind none
   #:proxy-dispatch-sec 0.0
   #:proxy-workers 0
   #:proxy-buildings ()
   #:hit-trigger (#:min-combat-supply 20 #:min-sec 240.0 #:unit siege-tank #:upgrade #f)
   #:pull-workers 0
   #:fallback-sec 390.0
   #:followup TvT-DOUBLE-GAS-111-RAVEN-TANK))
