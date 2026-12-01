#lang racket/base
(require "../dsl.rkt")
(provide ZvX-ANTI-EARLY-RUSH)

(define-build ZvX-ANTI-EARLY-RUSH
  #:matchup ZvZ
  #:archetype defensive-anti-allin
  #:summary "Hold 12-Pool, proxy 2-Rax, or cannon rush: Pool/Spine/Queens/Lings first, Roach/Bane stabilization, then safe expansion"

  #:steps
  ([13  overlord]
   [14  spawning-pool]
   [15  extractor]
   [16  overlord         #:total 3]
   [@pool zergling 6]
   [@pool queen 2]
   [@pool spine-crawler  #:placement main]
   [@gas>=100 metabolic-boost]
   [22  roach-warren]
   [@roach-warren roach 5]
   [28  expand           #:when (natural-safe?)]
   [30  baneling-nest]
   [32  extractor        #:total 2]
   [36  lair])

  #:energy
  (#:queen-policy inject-first-then-creep)

  #:branches ()

  #:handoff
  (#:at (and (ready? roach-warren) (>= total-bases 2))
   #:comp ([roach 0.40] [ravager 0.15] [hydralisk 0.20] [zergling 0.15] [baneling 0.10])
   #:tech-chain (evolution-chamber hydralisk-den lurker-den infestation-pit hive)
   #:upgrades (glial-reconstitution zerg-missile-weapons-1 grooved-spines zerg-ground-armor-1 zerg-missile-weapons-2)))
