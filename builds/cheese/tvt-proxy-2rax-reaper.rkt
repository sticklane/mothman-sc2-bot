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
   [16  refinery         #:total 2]
   [@rax reaper 2]
   [18  supply-depot]
   [19  orbital-command]
   [21  reaper 6]
   [24  factory]
   [26  supply-depot]
   [@fac hellion 3])

  #:energy
  (#:mule-policy immediate #:scan-reserve-sec 260.0)

  #:branches
  ([(enemy-worker-rush?)      -> (abort-to-handoff #:posture defend-worker-rush)]
   [(enemy-cannon-rush?)      -> TvT-DOUBLE-GAS-111-RAVEN-TANK]
   [(enemy-1base-double-gas?) -> TvT-DOUBLE-GAS-111-RAVEN-TANK])

  #:handoff
  (#:at (all-steps-started?)
   #:worker-cap 19
   #:release-at 390.0
   #:max-bases 1
   #:comp ([reaper 0.45] [hellion 0.25] [cyclone 0.15] [marine 0.15])
   #:tech-chain (factory-techlab starport)
   #:upgrades ())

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
