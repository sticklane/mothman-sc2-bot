#lang racket/base
(require "../dsl.rkt")
(provide tvp-proxy-2rax-marauder)

(define-build tvp-proxy-2rax-marauder
  #:matchup TvP
  #:archetype one-base-all-in
  #:summary "Dual-SCV proxy 2-Barracks TechLab Concussive Marauder all-in with 19-SCV cutoff and SCV pull at 3:15"

  #:steps
  ([13  supply-depot]
   [15  barracks         #:placement proxy]
   [15  refinery]
   [15  barracks         #:placement proxy]
   [@rax barracks-techlab]
   [17  barracks-techlab]
   [17  supply-depot]
   [17  orbital-command]
   [@barracks-techlab marauder 2]
   [@barracks-techlab concussive-shells]
   [23  supply-depot]
   [25  marauder 8])

  #:energy
  (#:mule-policy immediate #:scan-reserve-sec 300.0)

  #:branches
  ([(enemy-worker-rush?)      -> (abort-to-handoff #:posture defend-worker-rush)]
   [(enemy-cannon-rush?)      -> TvP-REAPER-FE-3RAX-STIM]
   [(and (enemy-1base-double-gas?)
         (not (started? barracks-techlab))
         (not (time>= 110.0))) ; pro-data: never abort proxy Marauder once TechLab starts or >= 1:50
    -> TvP-REAPER-FE-3RAX-STIM]
   [(and (time>= 135.0) (not (natural-safe?))) ; pro-data: >= 2:15 home breach pulls back to defend-rush
    -> (abort-to-handoff #:posture defend-rush)])

  #:handoff
  (#:at (all-steps-started?)
   #:worker-cap 19
   #:release-at 390.0
   #:max-bases 1
   #:comp ([marauder 0.85] [marine 0.15])
   #:tech-chain (barracks-techlab factory engineering-bay)
   #:upgrades (stimpack combat-shield))

  #:cheese
  (#:worker-cap 19
   #:max-bases 1
   #:proxy-kind off-path-mid
   #:proxy-dispatch-sec 4.0
   #:proxy-workers 2
   #:proxy-buildings (barracks barracks barracks-techlab barracks-techlab)
   #:hit-trigger (#:min-combat-supply 12 #:min-sec 195.0 #:unit marauder #:upgrade concussive-shells)
   #:pull-workers 8
   #:fallback-sec 390.0
   #:followup TvP-REAPER-FE-3RAX-STIM))
