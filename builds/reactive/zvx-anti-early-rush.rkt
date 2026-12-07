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
   [26  expand           #:when (natural-safe?) #:parallel #t]
   [30  queen 3]
   [31  baneling-nest]
   [34  queen 4]
   [36  expand           #:total 3 #:when (natural-safe?) #:parallel #t]
   [38  extractor        #:total 2 #:when (or (>= workers 32) (time>= 4:00))]
   [42  lair])

  #:energy
  (#:queen-policy inject-first-then-creep)

  #:branches ()

  #:handoff
  (#:at (all-steps-started?)
   #:comp ([roach 0.40] [ravager 0.15] [hydralisk 0.20] [zergling 0.15] [baneling 0.10])
   #:tech-chain (roach-warren baneling-nest evolution-chamber lair hydralisk-den lurker-den infestation-pit hive)
   #:upgrades (glial-reconstitution zerg-missile-weapons-1 zerg-ground-armor-1
               grooved-spines muscular-augments centrifical-hooks
               zerg-missile-weapons-2 zerg-ground-armor-2
               adaptive-talons seismic-spines
               zerg-missile-weapons-3 zerg-ground-armor-3)))
