#lang racket/base
(require "../dsl.rkt")
(provide tvz-reaper-fe-hellion-banshee)

(define-build tvz-reaper-fe-hellion-banshee
  #:matchup TvZ
  #:archetype two-base-timing
  #:summary "Reaper FE into 1-1-1 Reactor Marines, 6 Hellions, and Cloaked Banshee timing at 4:25"

  #:steps
  ([13  supply-depot     #:placement natural-wall]
   [15  barracks         #:placement natural-wall]
   [16  refinery]
   [@rax reaper]
   [19  expand]
   [19  supply-depot     #:placement natural-wall]
   [19  orbital-command]
   [19  factory]
   [21  barracks-reactor]
   [21  refinery         #:total 2]
   [@fac starport]
   [28  marine 6]
   [28  hellion 6]
   [30  starport-techlab]
   [30  orbital-command  #:total 2]
   [@starport-techlab banshee 2]
   [@starport-techlab banshee-cloak]
   [44  barracks])

  #:energy
  (#:mule-policy hold-one-scan-on-cloak-risk #:scan-reserve-sec 225.0)

  #:branches
  ([(enemy-worker-rush?) -> (abort-to-handoff #:posture defend-worker-rush)]
   [(enemy-early-pool?)  -> TvZ-ANTI-EARLY-POOL]
   [(and (time>= 135.0) (not (natural-safe?))) ; pro-data: >= 2:15 home breach shifts to defend-rush
    -> (abort-to-handoff #:posture defend-rush)])

  #:handoff
  (#:at (all-steps-started?)
   #:worker-cap 44
   #:release-at 390.0
   #:max-bases 2
   #:comp ([banshee 0.40] [hellion 0.30] [marine 0.30])
   #:tech-chain (barracks-techlab factory factory-techlab starport engineering-bay)
   #:upgrades (stimpack))

  #:cheese
  (#:worker-cap 44
   #:max-bases 2
   #:proxy-kind none
   #:proxy-dispatch-sec 0.0
   #:proxy-workers 0
   #:proxy-buildings ()
   #:hit-trigger (#:min-combat-supply 12 #:min-sec 245.0 #:unit banshee #:upgrade #f)
   #:pull-workers 0
   #:fallback-sec 390.0
   #:followup TvZ-REAPER-FE-111-BIO-TANK))
