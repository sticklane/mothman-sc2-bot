#lang racket/base
(require "../dsl.rkt")
(provide tvp-1base-2gas-cyclone)

(define-build tvp-1base-2gas-cyclone
  #:matchup TvP
  #:archetype one-base-all-in
  #:summary "1-Base double-gas 1-1-1 fast Factory TechLab 4-Cyclone + Reactor Marine + Widow Mine push at 3:40"

  #:steps
  ([13  supply-depot]
   [15  barracks]
   [15  refinery]
   [16  refinery         #:total 2]
   [18  supply-depot]
   [@rax marine 2]
   [19  factory]
   [20  barracks-reactor]
   [@fac factory-techlab]
   [20  orbital-command]
   [22  supply-depot]
   [@factory-techlab cyclone 4]
   [29  supply-depot]
   [34  widow-mine 2]
   [38  starport])

  #:energy
  (#:mule-policy immediate #:scan-reserve-sec 260.0)

  #:branches
  ([(enemy-worker-rush?) -> (abort-to-handoff #:posture defend-worker-rush)]
   [(enemy-cannon-rush?) -> (abort-to-handoff #:posture defend-rush)]
   [(and (time>= 135.0) (not (natural-safe?))) ; pro-data: >= 2:15 home breach shifts to defend-rush
    -> (abort-to-handoff #:posture defend-rush)])

  #:handoff
  (#:at (all-steps-started?)
   #:worker-cap 24
   #:release-at 300.0
   #:max-bases 1
   #:comp ([cyclone 0.45] [marine 0.30] [widow-mine 0.15] [medivac 0.10])
   #:tech-chain (barracks-reactor factory factory-techlab starport engineering-bay)
   #:upgrades ())

  #:cheese
  (#:worker-cap 24
   #:max-bases 1
   #:proxy-kind none
   #:proxy-dispatch-sec 0.0
   #:proxy-workers 0
   #:proxy-buildings ()
   #:hit-trigger (#:min-combat-supply 14 #:min-sec 215.0 #:unit cyclone #:upgrade #f)
   #:pull-workers 0
   #:fallback-sec 300.0
   #:followup TvP-REAPER-FE-3RAX-STIM))
