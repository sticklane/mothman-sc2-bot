#lang racket/base
(require "../dsl.rkt")
(provide tvz-proxy-2rax-bunker)

(define-build tvz-proxy-2rax-bunker
  #:matchup TvZ
  #:archetype one-base-all-in
  #:summary "17-SCV gasless forward proxy 2-Barracks Marine + enemy-natural Bunker rush denying Zerg natural"

  #:steps
  ([13  supply-depot]
   [15  barracks         #:placement proxy]
   [15  barracks         #:placement proxy]
   [@rax marine 4]
   [17  supply-depot]
   ;; The first builder can leave as soon as the Barracks finishes.
   ;; Keep its Marine in production while the SCV crosses to the natural.
   [@rax bunker          #:placement proxy]
   [17  orbital-command]
   [20  marine 12]
   [24  supply-depot]
   [25  refinery])

  #:energy
  (#:mule-policy immediate #:scan-reserve-sec 300.0)

  #:branches
  ([(enemy-worker-rush?) -> (abort-to-handoff #:posture defend-worker-rush)]
   [(or (not (natural-safe?)) ; physics: immediate home-perimeter breach aborts proxy 2-Rax into home defense
        (and (time>= 105.0) ; pro-data: >= 1:45 enemy early pool / rush aborts proxy 2-Rax into home defense
             (or (enemy-early-pool?)
                 (enemy-rush-detected?))))
    -> (abort-to-handoff #:posture defend-rush)])

  #:handoff
  (#:at (all-steps-started?)
   #:worker-cap 17
   #:release-at 240.0
   #:max-bases 1
   #:comp ([marine 0.80] [marauder 0.20])
   #:tech-chain (refinery barracks-techlab factory engineering-bay)
   #:upgrades ())

  #:cheese
  (#:worker-cap 17
   #:max-bases 1
   #:proxy-kind proxy-forward
   #:proxy-dispatch-sec 4.0
   #:proxy-workers 2
   #:proxy-buildings (barracks barracks bunker)
   #:hit-trigger (#:min-combat-supply 4 #:min-sec 115.0 #:unit marine #:upgrade #f)
   #:pull-workers 4
   #:fallback-sec 240.0
   #:followup TvZ-REAPER-FE-111-BIO-TANK))
