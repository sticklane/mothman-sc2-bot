#lang racket/base
(require "../dsl.rkt")
(provide tvt-proxy-2rax-reaper)

(define-build tvt-proxy-2rax-reaper
  #:matchup TvT
  #:archetype one-base-all-in
  #:summary "19-SCV off-path proxy 2-Barracks double-gas Reaper flood into Factory Hellions"

  #:steps
  ([13  supply-depot]
   [14  refinery]
   [15  barracks         #:placement proxy]
   [15  barracks         #:placement proxy]
   [@started:barracks refinery #:total 2]
   [@rax reaper 2]
   [18  supply-depot]
   [19  orbital-command]
   [20  reaper 3]
   [21  factory]
   [22  bunker]
   [23  supply-depot]
   [@fac hellion 2])

  #:energy
  (#:mule-policy immediate #:scan-reserve-sec 260.0)

  #:branches
  ([(enemy-worker-rush?)      -> (abort-to-handoff #:posture defend-worker-rush)]
   [(enemy-cannon-rush?)      -> TvX-ANTI-PROXY-BUNKER-TANK]
   [(enemy-1base-double-gas?) -> TvT-DOUBLE-GAS-111-RAVEN-TANK]
   [(or (enemy-rush-detected?)
        (and (time>= 120.0) (not (natural-safe?)))) ; pro-data: >= 2:00 proxy Marauder/home breach defense
    -> (abort-to-handoff #:posture defend-rush)]
   [(and (started? factory) (started? bunker) (time>= 185.0)) ; pro-data: ~185s Home Bunker + Factory transition into 1-1-1 Tank/CC
    -> TvT-DOUBLE-GAS-111-RAVEN-TANK])

  #:handoff
  (#:at (all-steps-started?)
   #:worker-cap 19
   #:release-at 210.0
   #:max-bases 1
   #:comp ([siege-tank 0.30] [hellion 0.30] [marine 0.25] [reaper 0.15])
   #:tech-chain (factory factory-techlab starport barracks-techlab engineering-bay)
   #:upgrades (terran-infantry-weapons-1 terran-infantry-armor-1))

  #:cheese
  (#:worker-cap 19
   #:max-bases 1
   #:proxy-kind off-path-mid
   #:proxy-dispatch-sec 4.0
   #:proxy-workers 2
   #:proxy-buildings (barracks barracks)
   #:hit-trigger (#:min-combat-supply 2 #:min-sec 115.0 #:unit reaper #:upgrade #f)
   #:pull-workers 0
   #:fallback-sec 390.0
   #:followup TvT-DOUBLE-GAS-111-RAVEN-TANK))
