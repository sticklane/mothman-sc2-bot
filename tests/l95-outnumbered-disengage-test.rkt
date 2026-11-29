#lang racket/base

;; =============================================================================
;; `tests/l95-outnumbered-disengage-test.rkt`
;; Outnumbered Clash Selection & Local Mobile Disengage Verification Suite:
;;   1. Pure `compute-local-outnumbered-disengage-pt` vector & negative guards
;;      (< 0.5x peel-back >= 8t, parity >= 0.68x no-op, < 350 enemy-val no-op,
;;       worker/scout/bldg exclusion, <= 28t owned-TH guard, immobile/reserved guard)
;;   2. Sieged-Tank / Static-D anchor negative guard (<= 15t & >= 0.88x combined
;;      NEVER abandons parity Tanks/Lurkers/PF/Bunker; > 15t overextended peels back)
;;   3. Live `run-unit-combat-micro!` integration, zero-loss outrange stutter-shot
;;      exception (wcd <= 1.0 & u_range >= enemy_max_range + 1.0), cooldown peel-back,
;;      equal-range peel-back, home-breach/defense safety, and fp/#f exact parity
;;   4. `evaluate-tactical-operation` Mid-Map Vanguard Convergence Gate
;;      (`'regroup-stage` / `'vanguard-cohesion-converge`, convergence release,
;;       >= 1.45x crush override, <= 38t home override, <= 32t / < 36-sup guards,
;;       and <= 3 flips/15s Schmitt-trigger + refractory hysteresis)
;; =============================================================================

(require racket/list
         racket/math
         racket/set
         "../lib/sc2-game-constants.rkt"
         "../lib/perception/frame-perception.rkt"
         "../lib/tactics/operation-controller.rkt"
         "../lib/tactics/unit-combat-micro.rkt")

(define pass-cnt 0)
(define fail-cnt 0)

(define (check-test name ok? [detail ""])
  (if ok?
      (begin
        (set! pass-cnt (add1 pass-cnt))
        (printf "  [PASS] ~a\n" name))
      (begin
        (set! fail-cnt (add1 fail-cnt))
        (printf "  [FAIL] ~a -- ~a\n" name detail))))

(define (pt-dist x1 y1 x2 y2)
  (sqrt (+ (sqr (- x1 x2)) (sqr (- y1 y2)))))

(define (mk-u id sym x y
              #:hp [hp 100.0]
              #:max-hp [max-hp hp]
              #:shield [sh 0.0]
              #:max-shield [max-sh sh]
              #:flying [fly? #f]
              #:sieged [sieged? #f]
              #:burrowed [bur? #f]
              #:structure? [struct? #f]
              #:wcd [wcd 0.0]
              #:cargo [cspace 0]
              #:bp [bp 1.0])
  (hasheq 'id id 'tag id 'type sym
          'x (exact->inexact x) 'y (exact->inexact y) 'z 10.0
          'hp (exact->inexact hp) 'health (exact->inexact hp)
          'max-hp (exact->inexact max-hp) 'health-max (exact->inexact max-hp)
          'shield (exact->inexact sh) 'shields (exact->inexact sh)
          'max-shield (exact->inexact max-sh) 'shield-max (exact->inexact max-sh)
          'flying fly? 'flying? fly? 'is-flying fly?
          'sieged sieged? 'burrowed bur? 'is-burrowed bur?
          'structure? struct?
          'weapon-cooldown (exact->inexact wcd)
          'weapon_cooldown (exact->inexact wcd)
          'cargo-space-taken cspace
          'build-progress (exact->inexact bp)
          'display-type 1 'snapshot? #f))

(printf "=== L95 Outnumbered Clash Selection & Local Disengage Suite ===\n")

;; -----------------------------------------------------------------------------
;; Section 1: Pure `compute-local-outnumbered-disengage-pt` Vector & Guards
;; -----------------------------------------------------------------------------
(let ()
  (define home-ths '((32.5 . 32.5) (56.5 . 32.5)))
  (define anchor-x 56.5)
  (define anchor-y 32.5)

  ;; T1a: < 0.5x mid-map trickle (2 Roaches = 225 val vs 5 Stalkers = 1000 val -> 0.225x)
  ;;      peels back >= 8.0t (~9.5t) away from enemy centroid and toward friendly anchor!
  (define roaches-2
    (list (mk-u 101 'roach 100.0 100.0 #:hp 145.0)
          (mk-u 102 'roach 100.8 100.4 #:hp 145.0)))
  (define stalkers-5
    (for/list ([i (in-range 5)])
      (mk-u (+ 201 i) 'stalker (+ 108.0 (* 0.4 i)) 108.0 #:hp 80.0 #:shield 80.0)))
  (define dpt-trickle
    (compute-local-outnumbered-disengage-pt
     100.0 100.0 roaches-2 stalkers-5 anchor-x anchor-y
     #:owned-th-pts home-ths))
  (define step-trickle
    (and (pair? dpt-trickle)
         (pt-dist 100.0 100.0 (car dpt-trickle) (cdr dpt-trickle))))
  (check-test "T1a: < 0.5x mid-map trickle peels back >= 8.0t away from enemies toward anchor"
              (and (pair? dpt-trickle)
                   (flonum? (car dpt-trickle))
                   (flonum? (cdr dpt-trickle))
                   (>= step-trickle 8.0)
                   (> (pt-dist (car dpt-trickle) (cdr dpt-trickle) 108.8 108.0)
                      (pt-dist 100.0 100.0 108.8 108.0))
                   (< (pt-dist (car dpt-trickle) (cdr dpt-trickle) anchor-x anchor-y)
                      (pt-dist 100.0 100.0 anchor-x anchor-y)))
              (format "dpt=~a step=~a" dpt-trickle step-trickle))

  ;; T1b: Map-bounds clamping keeps peel-back destination strictly inside playable bounds
  (define edge-marine (list (mk-u 103 'marine 6.0 6.0 #:hp 45.0)))
  (define edge-stalkers
    (for/list ([i (in-range 4)])
      (mk-u (+ 211 i) 'stalker (+ 14.0 (* 0.3 i)) 14.0 #:hp 80.0 #:shield 80.0)))
  (define dpt-edge
    (compute-local-outnumbered-disengage-pt
     6.0 6.0 edge-marine edge-stalkers 3.0 3.0
     #:owned-th-pts '((150.0 . 150.0))
     #:map-width 180.0 #:map-height 180.0))
  (check-test "T1b: Peel-back vector clamps cleanly inside map bounds"
              (and (pair? dpt-edge)
                   (>= (car dpt-edge) 4.0) (<= (car dpt-edge) 176.0)
                   (>= (cdr dpt-edge) 4.0) (<= (cdr dpt-edge) 176.0))
              (format "dpt-edge=~a" dpt-edge))

  ;; T1c: Competitive local force (>= 0.68x: 4 Stalkers = 800 val vs 5 Stalkers = 1000 val) NEVER peels back
  (define stalkers-4
    (for/list ([i (in-range 4)])
      (mk-u (+ 110 i) 'stalker (+ 100.0 (* 0.4 i)) 100.0 #:hp 80.0 #:shield 80.0)))
  (define dpt-parity
    (compute-local-outnumbered-disengage-pt
     100.0 100.0 stalkers-4 stalkers-5 anchor-x anchor-y
     #:owned-th-pts home-ths))
  (check-test "T1c: Competitive local squad (>= 0.68x ratio) returns #f and stays engaged"
              (not dpt-parity)
              (format "dpt-parity=~a" dpt-parity))

  ;; T1d: Small enemy skirmish (< min-eval = 350.0: 1 Stalker = 200 val) returns #f
  (define dpt-small-e
    (compute-local-outnumbered-disengage-pt
     100.0 100.0 (list (car roaches-2)) (list (car stalkers-5)) anchor-x anchor-y
     #:owned-th-pts home-ths))
  (check-test "T1d: Enemy threat below min-enemy-val (< 350.0) returns #f"
              (not dpt-small-e)
              (format "dpt-small-e=~a" dpt-small-e))

  ;; T1e: Workers, scouts, transports, and buildings in local-enemies are excluded from armed threat
  (define noncombat-enemies
    (append (for/list ([i (in-range 12)])
              (mk-u (+ 230 i) 'probe (+ 104.0 (* 0.2 i)) 104.0 #:hp 20.0 #:shield 20.0))
            (list (mk-u 245 'overseer 105.0 105.0 #:hp 200.0 #:flying #t)
                  (mk-u 246 'observer 105.5 105.0 #:hp 40.0 #:shield 20.0 #:flying #t)
                  (mk-u 247 'warp-prism 106.0 105.0 #:hp 80.0 #:shield 100.0 #:flying #t)
                  (mk-u 248 'nexus 108.0 108.0 #:hp 1000.0 #:shield 1000.0 #:structure? #t))))
  (define dpt-workers-only
    (compute-local-outnumbered-disengage-pt
     100.0 100.0 (list (mk-u 120 'marine 100.0 100.0 #:hp 45.0))
     noncombat-enemies anchor-x anchor-y
     #:owned-th-pts home-ths))
  (check-test "T1e: Enemy workers, scouts, transports, and buildings never trigger peel-back"
              (not dpt-workers-only)
              (format "dpt-workers-only=~a" dpt-workers-only))

  ;; T1f: Hard Negative Guard (a): Unit within <= 28.0t of owned Town Hall NEVER retreats
  (define home-def-marines
    (list (mk-u 130 'marine 78.0 34.0 #:hp 45.0)
          (mk-u 131 'marine 78.5 34.5 #:hp 45.0))) ;; 21.6t <= 28.0t from Nat (56.5, 32.5)
  (define home-push-enemies
    (for/list ([i (in-range 6)])
      (mk-u (+ 260 i) 'stalker (+ 84.0 (* 0.4 i)) 34.0 #:hp 80.0 #:shield 80.0)))
  (define dpt-home-28
    (compute-local-outnumbered-disengage-pt
     78.0 34.0 home-def-marines home-push-enemies anchor-x anchor-y
     #:owned-th-pts home-ths))
  (define dpt-def-flag
    (compute-local-outnumbered-disengage-pt
     100.0 100.0 roaches-2 stalkers-5 anchor-x anchor-y
     #:owned-th-pts home-ths #:defending-home? #t))
  (check-test "T1f: NEGATIVE GUARD -- <= 28t of owned TH or defending-home? NEVER retreats"
              (and (not dpt-home-28) (not dpt-def-flag))
              (format "home28=~a def-flag=~a" dpt-home-28 dpt-def-flag))

  ;; T1g: Hard Negative Guard (b): Immobile/sieged/burrowed/non-combat/reserved-harass units NEVER fire
  (define exempt-syms
    '(siege-tank-sieged liberator-ag lurker-burrowed lurker-mp-burrowed
      widow-mine-burrowed medivac warp-prism warp-prism-phasing
      observer overseer queen broodling locust adept-phase-shift))
  (define any-exempt-fired?
    (for/or ([s (in-list exempt-syms)])
      (compute-local-outnumbered-disengage-pt
       100.0 100.0 (list (mk-u 140 s 100.0 100.0)) stalkers-5 anchor-x anchor-y
       #:owned-th-pts home-ths)))
  (define reserved-set (seteqv 101))
  (define dpt-reserved
    (compute-local-outnumbered-disengage-pt
     100.0 100.0 roaches-2 stalkers-5 anchor-x anchor-y
     #:owned-th-pts home-ths #:reserved-tags reserved-set))
  (check-test "T1g: NEGATIVE GUARD -- Sieged/burrowed/support/summon & reserved-harass units NEVER peel back"
              (and (not any-exempt-fired?) (not dpt-reserved))
              (format "exempt-fired?=~a reserved=~a" any-exempt-fired? dpt-reserved)))

;; -----------------------------------------------------------------------------
;; Section 2: Sieged-Tank & Static-D Support Negative Guard (Guard c)
;; -----------------------------------------------------------------------------
(let ()
  (define home-ths '((32.5 . 32.5) (56.5 . 32.5)))
  (define stalkers-5
    (for/list ([i (in-range 5)])
      (mk-u (+ 350 i) 'stalker (+ 108.0 (* 0.4 i)) 100.0 #:hp 80.0 #:shield 80.0)))

  ;; T2a: 2 Marines (100 mobile val) screening 8t ahead of 2 friendly Sieged Tanks vs 5 Stalkers (1000 val)
  ;;      Combined anchored 22t value >= 0.88x -> NEVER abandons parity Tanks!
  (define screen-marines
    (list (mk-u 301 'marine 98.0 99.5 #:hp 45.0)
          (mk-u 302 'marine 98.0 100.5 #:hp 45.0)))
  (define parity-tanks
    (list (mk-u 310 'siege-tank-sieged 90.0 99.0 #:hp 175.0 #:sieged #t)
          (mk-u 311 'siege-tank-sieged 90.0 101.0 #:hp 175.0 #:sieged #t)))
  (define dpt-tank-cover
    (compute-local-outnumbered-disengage-pt
     98.0 99.5 (append screen-marines parity-tanks) stalkers-5 56.5 32.5
     #:owned-th-pts home-ths))
  (check-test "T2a: NEGATIVE GUARD -- Marines within <= 15t of parity Sieged Tanks (>= 0.88x) NEVER abandon Tanks"
              (not dpt-tank-cover)
              (format "dpt-tank-cover=~a" dpt-tank-cover))

  ;; T2b: Burrowed Lurkers & Planetary Fortress / Bunker static-D anchors within <= 15t also protect screeners
  (define parity-lurkers
    (list (mk-u 320 'lurker-burrowed 92.0 99.5 #:hp 200.0 #:burrowed #t)
          (mk-u 321 'lurker-burrowed 92.0 100.5 #:hp 200.0 #:burrowed #t)))
  (define dpt-lurker-cover
    (compute-local-outnumbered-disengage-pt
     98.0 99.5 (cons (mk-u 325 'zergling 98.0 99.5 #:hp 35.0) parity-lurkers) stalkers-5 56.5 32.5
     #:owned-th-pts home-ths))
  (define outer-pf (list (mk-u 330 'planetary-fortress 90.0 100.0 #:hp 1500.0 #:structure? #t)))
  (define dpt-pf-cover
    (compute-local-outnumbered-disengage-pt
     98.0 99.5 screen-marines stalkers-5 56.5 32.5
     #:ally-buildings outer-pf #:owned-th-pts home-ths))
  (check-test "T2b: NEGATIVE GUARD -- Burrowed Lurkers & Planetary Fortress within <= 15t hold parity screen"
              (and (not dpt-lurker-cover) (not dpt-pf-cover))
              (format "lurker=~a pf=~a" dpt-lurker-cover dpt-pf-cover))

  ;; T2c: Overextended Marines > 15.0t ahead of Sieged Tanks (18.5t > 15t, outside Tank cover!)
  ;;      DO peel back >= 8t back under their Sieged Tanks' range!
  (define far-back-tanks
    (list (mk-u 310 'siege-tank-sieged 81.5 99.0 #:hp 175.0 #:sieged #t)
          (mk-u 311 'siege-tank-sieged 81.5 101.0 #:hp 175.0 #:sieged #t)))
  (define dpt-overext
    (compute-local-outnumbered-disengage-pt
     100.0 100.0 (append (list (mk-u 301 'marine 100.0 100.0 #:hp 45.0)) far-back-tanks)
     stalkers-5 81.5 100.0
     #:owned-th-pts home-ths))
  (check-test "T2c: Overextended Marine (> 15t ahead of friendly Tanks) peels back >= 8t into Tank cover"
              (and (pair? dpt-overext)
                   (>= (pt-dist 100.0 100.0 (car dpt-overext) (cdr dpt-overext)) 8.0)
                   (< (car dpt-overext) 92.0))
              (format "dpt-overext=~a" dpt-overext)))

;; -----------------------------------------------------------------------------
;; Section 3: Live `run-unit-combat-micro!` Wiring & Stutter-Step Outrange Exception
;; -----------------------------------------------------------------------------
(let ()
  (define ally-ths
    (list (mk-u 10 'nexus 32.5 32.5 #:hp 1000.0 #:shield 1000.0 #:structure? #t)
          (mk-u 11 'nexus 56.5 32.5 #:hp 1000.0 #:shield 1000.0 #:structure? #t)))

  (define (run-ucm allies enemies
                   #:ally-bldgs [bldgs ally-ths]
                   #:enemy-bldgs [ebldgs '()]
                   #:use-fp? [use-fp? #t]
                   #:under-base-atk? [uba? #f]
                   #:enemy-14-th? [e14? #f])
    (define acts '())
    (define w3-tags (mutable-seteqv))
    (define obs (hasheq 'race 'Protoss 'frame 8400 'map-width 180.0 'map-height 180.0
                        'ally-units allies 'ally-buildings bldgs
                        'enemy-units enemies 'enemy-buildings ebldgs
                        'base-x 32.5 'base-y 32.5 'nat-x 56.5 'nat-y 32.5))
    (define fp (and use-fp? (build-frame-perception 8400 allies bldgs enemies ebldgs #:race 'Protoss)))
    (run-unit-combat-micro!
     (make-combat-micro-ctx
      #:obs obs #:fp fp #:frame 8400 #:live-obs? #t #:live-tactics-obs? #t #:live-upgrades-tracked? #t
      #:base-x 32.5 #:base-y 32.5 #:nat-x 56.5 #:nat-y 32.5
      #:enemy-x 160.0 #:enemy-y 160.0
      #:ally-units allies #:combat-units allies #:ally-bldgs bldgs
      #:enemy-units enemies #:enemy-bldgs ebldgs
      #:engagement-enemies (append enemies ebldgs)
      #:live-owned-townhalls (length bldgs)
      #:under-tactics-base-attack? uba?
      #:enemy-within-14-of-th? e14?
      #:wave3-handled-tags w3-tags
      #:emit! (lambda (a) (set! acts (cons a acts)))
      #:emit-preserved! (lambda (a) (set! acts (cons a acts)))))
    (values (reverse acts) w3-tags))

  ;; T3a: < 0.5x mid-map Roach trickle (2 Roaches vs 6 Stalkers) marks wave3-handled-tags & emits 9.5t move (fp/#f parity)
  (define trickle-roaches
    (list (mk-u 401 'roach 100.0 100.0 #:hp 145.0)
          (mk-u 402 'roach 100.6 100.2 #:hp 145.0)))
  (define mid-stalkers-6
    (for/list ([i (in-range 6)])
      (mk-u (+ 450 i) 'stalker (+ 106.0 (* 0.4 i)) 106.0 #:hp 80.0 #:shield 80.0)))
  (define-values (acts-tr-fp w3-tr-fp) (run-ucm trickle-roaches mid-stalkers-6 #:use-fp? #t))
  (define-values (acts-tr-no _w3-tr-no) (run-ucm trickle-roaches mid-stalkers-6 #:use-fp? #f))
  (define mv-401 (findf (lambda (a) (and (pair? a) (eq? (car a) 'move) (= (cadr a) 401))) acts-tr-fp))
  (define mv-402 (findf (lambda (a) (and (pair? a) (eq? (car a) 'move) (= (cadr a) 402))) acts-tr-fp))
  (check-test "T3a: Live run-unit-combat-micro! peels < 0.5x mid-map stragglers back >= 8t via move (fp/#f parity)"
              (and mv-401 mv-402
                   (set-member? w3-tr-fp 401)
                   (set-member? w3-tr-fp 402)
                   (>= (pt-dist 100.0 100.0 (caddr mv-401) (cadddr mv-401)) 8.0)
                   (equal? acts-tr-fp acts-tr-no))
              (format "acts=~a parity=~a" acts-tr-fp (equal? acts-tr-fp acts-tr-no)))

  ;; T3b: Stutter-step outrange exception: 1 Stalker (range 6.0, wcd 0.0) at 5.5t from 5 Roaches (range 4.0)
  ;;      fires instant zero-loss `(attack-unit 410 ...)` shot (fp/#f parity)!
  (define st-ready (list (mk-u 410 'stalker 95.0 95.0 #:hp 80.0 #:shield 80.0 #:wcd 0.0)))
  (define roaches-5
    (for/list ([i (in-range 5)])
      (mk-u (+ 460 i) 'roach (+ 100.5 (* 0.5 i)) 95.0 #:hp 145.0)))
  (define-values (acts-st-ready-fp _w3-sr) (run-ucm st-ready roaches-5 #:use-fp? #t))
  (define-values (acts-st-ready-no _w3-sn) (run-ucm st-ready roaches-5 #:use-fp? #f))
  (define st-shot (findf (lambda (a) (and (pair? a) (eq? (car a) 'attack-unit) (= (cadr a) 410))) acts-st-ready-fp))
  (check-test "T3b: Ready unit strictly outranging nearest enemy (>= +1.0t) fires instant stutter shot (fp/#f parity)"
              (and st-shot
                   (= (caddr st-shot) 460)
                   (equal? acts-st-ready-fp acts-st-ready-no))
              (format "acts=~a parity=~a" acts-st-ready-fp (equal? acts-st-ready-fp acts-st-ready-no)))

  ;; T3c: Next frame on weapon cooldown (wcd = 1.3 > 1.0), the exact same Stalker peels back >= 8t!
  (define st-on-cd (list (mk-u 410 'stalker 95.0 95.0 #:hp 80.0 #:shield 80.0 #:wcd 1.3)))
  (define-values (acts-st-cd _w3-cd) (run-ucm st-on-cd roaches-5 #:use-fp? #t))
  (define st-cd-mv (findf (lambda (a) (and (pair? a) (eq? (car a) 'move) (= (cadr a) 410))) acts-st-cd))
  (check-test "T3c: On cooldown (wcd > 1.0), outranging straggler immediately peels back >= 8t"
              (and st-cd-mv
                   (>= (pt-dist 95.0 95.0 (caddr st-cd-mv) (cadddr st-cd-mv)) 8.0))
              (format "acts=~a" acts-st-cd))

  ;; T3d: Equal-range stutter-back physics: 1 Stalker (range 6.0) at 5.5t <= 6.0t from 5 Stalkers
  ;;      fires instant ready shot at wcd=0.0 (`(attack-unit 410 470)`), then peels back >= 8t at wcd=0.20!
  (define eq-rng-stalkers
    (for/list ([i (in-range 5)])
      (mk-u (+ 470 i) 'stalker (+ 100.5 (* 0.4 i)) 95.0 #:hp 80.0 #:shield 80.0)))
  (define-values (acts-eq-ready _w3-eqr) (run-ucm st-ready eq-rng-stalkers #:use-fp? #t))
  (define eq-shot (findf (lambda (a) (and (pair? a) (eq? (car a) 'attack-unit) (= (cadr a) 410))) acts-eq-ready))
  (define st-cd-020 (list (mk-u 410 'stalker 95.0 95.0 #:hp 80.0 #:shield 80.0 #:wcd 0.20)))
  (define-values (acts-eq-cd _w3-eqc) (run-ucm st-cd-020 eq-rng-stalkers #:use-fp? #t))
  (define eq-mv (findf (lambda (a) (and (pair? a) (eq? (car a) 'move) (= (cadr a) 410))) acts-eq-cd))
  (check-test "T3d: Equal-range outnumbered unit fires ready shot at wcd=0.0, then peels back >= 8t at wcd=0.20"
              (and eq-shot
                   (= (caddr eq-shot) 470)
                   eq-mv
                   (>= (pt-dist 95.0 95.0 (caddr eq-mv) (cadddr eq-mv)) 8.0))
              (format "ready=~a cd020=~a" acts-eq-ready acts-eq-cd))

  ;; T3e: Home-defense & base-breach negative guards inside live `run-unit-combat-micro!`:
  ;;      (1) Defenders at (62, 34) (<= 28t of Nat) NEVER peel back,
  ;;      (2) `under-tactics-base-attack?` / `enemy-within-14-of-th?` NEVER peel back,
  ;;      (3) Emerging home Nydus Worm focus-fire stays 100% intact!
  (define nat-def-roaches
    (list (mk-u 420 'roach 62.0 34.0 #:hp 145.0)
          (mk-u 421 'roach 62.5 34.5 #:hp 145.0)))
  (define nat-besiegers
    (for/list ([i (in-range 6)])
      (mk-u (+ 480 i) 'stalker (+ 67.0 (* 0.4 i)) 34.0 #:hp 80.0 #:shield 80.0)))
  (define-values (acts-nat-def _w3-nd) (run-ucm nat-def-roaches nat-besiegers #:use-fp? #t))
  (define-values (acts-uba _w3-ub) (run-ucm trickle-roaches mid-stalkers-6 #:under-base-atk? #t))
  (define home-nydus (mk-u 499 'nydus-canal 48.0 36.0 #:hp 200.0 #:structure? #t #:bp 0.40))
  (define-values (acts-nydus _w3-ny)
    (run-ucm nat-def-roaches nat-besiegers #:enemy-bldgs (list home-nydus) #:use-fp? #t))
  (check-test "T3e: NEGATIVE GUARD -- Live home perimeter, base-attack flags, and Nydus breach NEVER retreat"
              (and (not (findf (lambda (a) (and (pair? a) (eq? (car a) 'move))) acts-nat-def))
                   (not (findf (lambda (a) (and (pair? a) (eq? (car a) 'move))) acts-uba))
                   (= (count (lambda (a) (and (pair? a) (eq? (car a) 'attack-unit) (= (caddr a) 499))) acts-nydus) 2))
              (format "nat=~a uba=~a nydus=~a" acts-nat-def acts-uba acts-nydus))

  ;; T3f: Live parity Sieged-Tank screen in `run-unit-combat-micro!`:
  ;;      3 Marines screening 6t in front of 2 friendly Sieged Tanks vs 5 Stalkers stay & fight (fp/#f parity)!
  (define t-ths
    (list (mk-u 12 'command-center 32.5 32.5 #:hp 1500.0 #:structure? #t)
          (mk-u 13 'orbital-command 56.5 32.5 #:hp 1500.0 #:structure? #t)))
  (define mid-screen-allies
    (list (mk-u 430 'siege-tank-sieged 90.0 94.0 #:hp 175.0 #:sieged #t)
          (mk-u 431 'siege-tank-sieged 90.0 96.0 #:hp 175.0 #:sieged #t)
          (mk-u 432 'marine 96.0 94.5 #:hp 45.0)
          (mk-u 433 'marine 96.0 95.0 #:hp 45.0)
          (mk-u 434 'marine 96.0 95.5 #:hp 45.0)))
  (define mid-stalkers-5
    (for/list ([i (in-range 5)])
      (mk-u (+ 490 i) 'stalker (+ 101.5 (* 0.3 i)) 95.0 #:hp 80.0 #:shield 80.0)))
  (define-values (acts-tk-fp _w3-tkf) (run-ucm mid-screen-allies mid-stalkers-5 #:ally-bldgs t-ths #:use-fp? #t))
  (define-values (acts-tk-no _w3-tkn) (run-ucm mid-screen-allies mid-stalkers-5 #:ally-bldgs t-ths #:use-fp? #f))
  (define any-tank-or-marine-fled?
    (findf (lambda (a) (and (pair? a) (eq? (car a) 'move))) acts-tk-fp))
  (check-test "T3f: NEGATIVE GUARD -- Live Marines screening parity Sieged Tanks hold & fire (fp/#f parity)"
              (and (not any-tank-or-marine-fled?)
                   (equal? acts-tk-fp acts-tk-no))
              (format "acts=~a parity=~a" acts-tk-fp (equal? acts-tk-fp acts-tk-no))))

;; -----------------------------------------------------------------------------
;; Section 4: Mid-Map Vanguard Convergence Gate (`operation-controller.rkt`)
;; -----------------------------------------------------------------------------
(let ()
  (define p-ths
    (list (mk-u 20 'nexus 32.5 32.5 #:hp 1000.0 #:shield 1000.0 #:structure? #t)
          (mk-u 21 'nexus 56.5 32.5 #:hp 1000.0 #:shield 1000.0 #:structure? #t)))
  (define f0 (SC2-SECONDS->FRAMES 420.0))

  ;; Strung-out 12-Stalker army (2400 val, supply-used = 64 >= 36):
  ;;   4 vanguard at (100, 100), 4 mid-trail at (68, 68), 4 rear-rally at (40, 40) -> 33.3% < 58% cohesion!
  ;;   10 enemy Stalkers (2000 val >= 400, total ratio 1.20x < 1.45x) at (120, 100) (20t <= 26t of vanguard!)
  (define straggler-stalkers-12
    (append (for/list ([i (in-range 4)])
              (mk-u (+ 500 i) 'stalker (+ 99.5 (* 0.3 i)) 100.0 #:hp 80.0 #:shield 80.0))
            (for/list ([i (in-range 4)])
              (mk-u (+ 510 i) 'stalker (+ 68.0 (* 0.3 i)) 68.0 #:hp 80.0 #:shield 80.0))
            (for/list ([i (in-range 4)])
              (mk-u (+ 520 i) 'stalker (+ 40.0 (* 0.3 i)) 40.0 #:hp 80.0 #:shield 80.0))))
  (define enemy-stalkers-10
    (for/list ([i (in-range 10)])
      (mk-u (+ 600 i) 'stalker (+ 120.0 (* 0.3 i)) 100.0 #:hp 80.0 #:shield 80.0)))

  ;; T4a: Strung-out mid-map push holds `'regroup-stage` (`'vanguard-cohesion-converge`)!
  (define st-conv (make-tactical-op-state))
  (define p-hold
    (evaluate-tactical-operation
     #:frame f0 #:race 'Protoss #:live-obs? #t
     #:combat-units straggler-stalkers-12
     #:enemy-units enemy-stalkers-10
     #:ally-buildings p-ths
     #:supply-used 64
     #:base-x 32.5 #:base-y 32.5 #:nat-x 56.5 #:nat-y 32.5
     #:enemy-x 167.5 #:enemy-y 167.5
     #:state st-conv))
  (check-test "T4a: Strung-out mid-map push (< 58% 22t cohesion, vanguard < 0.85x) holds regroup-stage / vanguard-cohesion-converge"
              (and (eq? (tactical-op-plan-op-mode p-hold) 'regroup-stage)
                   (eq? (tactical-op-plan-rationale p-hold) 'vanguard-cohesion-converge)
                   (tactical-op-plan-suppress-main-attack? p-hold))
              (format "mode=~a rat=~a"
                      (tactical-op-plan-op-mode p-hold)
                      (tactical-op-plan-rationale p-hold)))

  ;; T4b: Delay harass remains decoupled (`delay-harass-allowed? = #t`) during vanguard convergence!
  (check-test "T4b: Bounded delay harass remains enabled during vanguard-cohesion-converge"
              (tactical-op-plan-delay-harass-allowed? p-hold)
              (format "delay-harass=~a" (tactical-op-plan-delay-harass-allowed? p-hold)))

  ;; T4c: High-supply (>= 60 combat supply critical-mass) strung-out army ALSO holds instead of feeding!
  (define big-straggler-32
    (append (for/list ([i (in-range 12)])
              (mk-u (+ 700 i) 'stalker (+ 99.0 (* 0.25 i)) 100.0 #:hp 80.0 #:shield 80.0))
            (for/list ([i (in-range 10)])
              (mk-u (+ 720 i) 'stalker (+ 68.0 (* 0.25 i)) 68.0 #:hp 80.0 #:shield 80.0))
            (for/list ([i (in-range 10)])
              (mk-u (+ 740 i) 'stalker (+ 40.0 (* 0.25 i)) 40.0 #:hp 80.0 #:shield 80.0))))
  (define big-enemy-26
    (for/list ([i (in-range 26)])
      (mk-u (+ 800 i) 'stalker (+ 123.0 (* 0.2 i)) 100.0 #:hp 80.0 #:shield 80.0)))
  (define p-big-hold
    (evaluate-tactical-operation
     #:frame f0 #:race 'Protoss #:live-obs? #t
     #:combat-units big-straggler-32 #:enemy-units big-enemy-26
     #:ally-buildings p-ths #:supply-used 112
     #:base-x 32.5 #:base-y 32.5 #:nat-x 56.5 #:nat-y 32.5
     #:enemy-x 167.5 #:enemy-y 167.5))
  (check-test "T4c: >= 60 combat-supply strung-out midgame army holds vanguard-cohesion-converge instead of drip-feeding"
              (and (eq? (tactical-op-plan-op-mode p-big-hold) 'regroup-stage)
                   (eq? (tactical-op-plan-rationale p-big-hold) 'vanguard-cohesion-converge))
              (format "mode=~a rat=~a"
                      (tactical-op-plan-op-mode p-big-hold)
                      (tactical-op-plan-rationale p-big-hold)))

  ;; T4d: Once trailing reinforcements converge within 22t (>= 66% cohesion), push releases to `'commit-push`!
  (define converged-stalkers-12
    (for/list ([i (in-range 12)])
      (mk-u (+ 500 i) 'stalker (+ 97.0 (* 0.35 i)) (+ 99.0 (* 0.2 (modulo i 3))) #:hp 80.0 #:shield 80.0)))
  (define p-converged
    (evaluate-tactical-operation
     #:frame (+ f0 80) #:race 'Protoss #:live-obs? #t
     #:combat-units converged-stalkers-12
     #:enemy-units enemy-stalkers-10
     #:ally-buildings p-ths
     #:supply-used 64
     #:base-x 32.5 #:base-y 32.5 #:nat-x 56.5 #:nat-y 32.5
     #:enemy-x 167.5 #:enemy-y 167.5
     #:state st-conv))
  (check-test "T4d: Once trailing reinforcements converge, vanguard gate releases to commit-push"
              (and (eq? (tactical-op-plan-op-mode p-converged) 'commit-push)
                   (not (tactical-op-plan-suppress-main-attack? p-converged)))
              (format "mode=~a rat=~a"
                      (tactical-op-plan-op-mode p-converged)
                      (tactical-op-plan-rationale p-converged)))

  ;; T4e: Crush override (>= 1.45x total ratio): same strung-out `big-straggler-32` formation
  ;; (< 58% 22t cohesion, 12-Stalker vanguard vs 20 enemy Stalkers = 0.60x < 0.85x locally),
  ;; when total army holds 32 / 20 = 1.60x (>= 1.45x crush), bypasses vanguard hold and commits!
  (define p-crush
    (evaluate-tactical-operation
     #:frame f0 #:race 'Protoss #:live-obs? #t
     #:combat-units big-straggler-32
     #:enemy-units (take big-enemy-26 20) ;; 32 / 20 = 1.60x >= 1.45x
     #:ally-buildings p-ths #:supply-used 112
     #:base-x 32.5 #:base-y 32.5 #:nat-x 56.5 #:nat-y 32.5
     #:enemy-x 167.5 #:enemy-y 167.5))
  (check-test "T4e: NEGATIVE GUARD -- >= 1.45x total crush ratio bypasses vanguard hold and commits"
              (and (eq? (tactical-op-plan-op-mode p-crush) 'commit-push)
                   (not (eq? (tactical-op-plan-rationale p-crush) 'vanguard-cohesion-converge)))
              (format "mode=~a rat=~a"
                      (tactical-op-plan-op-mode p-crush)
                      (tactical-op-plan-rationale p-crush)))

  ;; T4f: Home 38t defense override: enemy inside <= 38t of owned TH NEVER triggers vanguard-cohesion-converge!
  (define home-enemy-20t
    (for/list ([i (in-range 8)])
      (mk-u (+ 650 i) 'stalker (+ 72.0 (* 0.3 i)) 34.0 #:hp 80.0 #:shield 80.0)))
  (define p-home-def
    (evaluate-tactical-operation
     #:frame f0 #:race 'Protoss #:live-obs? #t
     #:combat-units straggler-stalkers-12 #:enemy-units home-enemy-20t
     #:ally-buildings p-ths #:supply-used 64
     #:base-x 32.5 #:base-y 32.5 #:nat-x 56.5 #:nat-y 32.5
     #:enemy-x 167.5 #:enemy-y 167.5))
  (check-test "T4f: NEGATIVE GUARD -- Enemy inside <= 38t home perimeter defends home immediately"
              (and (eq? (tactical-op-plan-op-mode p-home-def) 'defend-home)
                   (not (eq? (tactical-op-plan-rationale p-home-def) 'vanguard-cohesion-converge)))
              (format "mode=~a rat=~a"
                      (tactical-op-plan-op-mode p-home-def)
                      (tactical-op-plan-rationale p-home-def)))

  ;; T4g: Close-to-target (dist_to_target <= 32.0t) & low-supply (< 36.0 supply) negative guards!
  (define p-near-target
    (evaluate-tactical-operation
     #:frame f0 #:race 'Protoss #:live-obs? #t
     #:combat-units big-straggler-32 #:enemy-units big-enemy-26
     #:ally-buildings p-ths #:supply-used 112
     #:base-x 32.5 #:base-y 32.5 #:nat-x 56.5 #:nat-y 32.5
     #:enemy-x 92.0 #:enemy-y 92.0)) ;; centroid ~(69, 69) -> dist = 32.5? Let's place target at (86, 86) -> dist < 25t <= 32t!
  (define p-near-target-25t
    (evaluate-tactical-operation
     #:frame f0 #:race 'Protoss #:live-obs? #t
     #:combat-units big-straggler-32 #:enemy-units big-enemy-26
     #:ally-buildings p-ths #:supply-used 112
     #:base-x 32.5 #:base-y 32.5 #:nat-x 56.5 #:nat-y 32.5
     #:enemy-x 86.0 #:enemy-y 86.0))
  (define small-stragglers-6
    (list (mk-u 901 'stalker 100.0 100.0 #:hp 80.0 #:shield 80.0)
          (mk-u 902 'stalker 100.5 100.0 #:hp 80.0 #:shield 80.0)
          (mk-u 903 'stalker 70.0 70.0 #:hp 80.0 #:shield 80.0)
          (mk-u 904 'stalker 70.5 70.0 #:hp 80.0 #:shield 80.0)
          (mk-u 905 'stalker 42.0 42.0 #:hp 80.0 #:shield 80.0)
          (mk-u 906 'stalker 42.5 42.0 #:hp 80.0 #:shield 80.0)))
  (define small-enemy-5
    (for/list ([i (in-range 5)])
      (mk-u (+ 920 i) 'stalker (+ 120.0 (* 0.3 i)) 100.0 #:hp 80.0 #:shield 80.0)))
  (define p-low-sup
    (evaluate-tactical-operation
     #:frame f0 #:race 'Protoss #:live-obs? #t
     #:combat-units small-stragglers-6 #:enemy-units small-enemy-5
     #:ally-buildings p-ths #:supply-used 28 ;; < 36.0 supply!
     #:base-x 32.5 #:base-y 32.5 #:nat-x 56.5 #:nat-y 32.5
     #:enemy-x 167.5 #:enemy-y 167.5))
  (void p-near-target)
  (check-test "T4g: NEGATIVE GUARD -- dist_to_target <= 32t and ally-supply < 36 never trigger vanguard-cohesion-converge"
              (and (eq? (tactical-op-plan-op-mode p-near-target-25t) 'commit-push)
                   (not (eq? (tactical-op-plan-rationale p-low-sup) 'vanguard-cohesion-converge)))
              (format "near-tgt=~a/~a low-sup=~a/~a"
                      (tactical-op-plan-op-mode p-near-target-25t)
                      (tactical-op-plan-rationale p-near-target-25t)
                      (tactical-op-plan-op-mode p-low-sup)
                      (tactical-op-plan-rationale p-low-sup)))

  ;; T4h: Hysteresis stability under noisy 55% <-> 63% cohesion jitter across 80 ticks (320f = 14.3s):
  ;;      Strictly <= 3 posture flips per 15s!
  (define st-jit (make-tactical-op-state))
  (define jit-flips 0)
  (define prev-m #f)
  (for ([tick (in-range 80)])
    (define fr (+ f0 (* tick 4)))
    ;; Oscillate trailing group across 22t boundary every 2 ticks!
    (define mid-x (if (even? (quotient tick 2)) 74.0 82.0))
    (define jit-allies
      (append (for/list ([i (in-range 12)])
                (mk-u (+ 700 i) 'stalker (+ 99.0 (* 0.2 i)) 100.0 #:hp 80.0 #:shield 80.0))
              (for/list ([i (in-range 10)])
                (mk-u (+ 720 i) 'stalker (+ mid-x (* 0.2 i)) mid-x #:hp 80.0 #:shield 80.0))
              (for/list ([i (in-range 10)])
                (mk-u (+ 740 i) 'stalker (+ 45.0 (* 0.2 i)) 45.0 #:hp 80.0 #:shield 80.0))))
    (define pl
      (evaluate-tactical-operation
       #:frame fr #:race 'Protoss #:live-obs? #t
       #:combat-units jit-allies #:enemy-units big-enemy-26
       #:ally-buildings p-ths #:supply-used 112
       #:base-x 32.5 #:base-y 32.5 #:nat-x 56.5 #:nat-y 32.5
       #:enemy-x 167.5 #:enemy-y 167.5
       #:state st-jit))
    (define m (tactical-op-plan-op-mode pl))
    (when (and prev-m (not (eq? m prev-m)))
      (set! jit-flips (add1 jit-flips)))
    (set! prev-m m))
  (check-test "T4h: Schmitt-trigger + dwell hysteresis holds <= 3 flips across 80-tick (14.3s) boundary jitter"
              (<= jit-flips 3)
              (format "jit-flips=~a" jit-flips)))

(printf "\nl95-outnumbered-disengage-test: ~a passed, ~a failed\n" pass-cnt fail-cnt)
(when (> fail-cnt 0)
  (exit 1))
