#lang racket/base

;; =============================================================================
;; `tests/l95-qrf-and-backstab-test.rkt`
;; Verification Suite for Open-Opportunity #3:
;;   1. Part A -- Outer-Base Quick-Reaction Force (`plan-outer-base-qrf-rotation`
;;      & `qrf-rotation-plan` in `lib/tactics/multiprong-coordinator.rkt`)
;;   2. Part B -- Out-of-Position Enemy Backstab (`plan-out-of-position-backstab`
;;      across `lib/tactics/multiprong-coordinator.rkt` &
;;      `lib/plan/multitask-harass-and-proxy.rkt`)
;; =============================================================================

(require racket/list
         racket/math
         racket/set
         "../lib/sc2-game-constants.rkt"
         "../lib/tactics/multiprong-coordinator.rkt"
         (only-in "../lib/plan/multitask-harass-and-proxy.rkt"
                  OUT-OF-POSITION-BACKSTAB-ONSET-FRAMES
                  OUT-OF-POSITION-BACKSTAB-REFRACTORY-FRAMES
                  reset-out-of-position-backstab-state!
                  plan-multitask-out-of-position-backstab
                  plan-coordinated-runby-tactics
                  harass-directive->sexp
                  step-multitask-harass-and-proxy))

(define pass-cnt 0)
(define fail-cnt 0)

(define (check-true label ok? [detail ""])
  (if ok?
      (set! pass-cnt (add1 pass-cnt))
      (begin
        (set! fail-cnt (add1 fail-cnt))
        (eprintf "FAIL [~a]: ~a\n" label detail))))

(define (pt-dist x1 y1 x2 y2)
  (sqrt (+ (sqr (- x1 x2)) (sqr (- y1 y2)))))

(define (mk-u id type x y
              #:hp [hp 100.0]
              #:shield [sh 0.0]
              #:flying [fly? #f]
              #:sieged [sieged? #f]
              #:burrowed [burrowed? #f])
  (hash 'id id 'tag id 'type type 'unit-type type
        'x (exact->inexact x) 'y (exact->inexact y) 'z 10.0
        'hp hp 'health hp 'max-hp hp 'health-max hp
        'shield sh 'shields sh 'max-shield sh 'max-shields sh
        'flying? fly? 'flying fly? 'is-flying fly?
        'sieged sieged? 'burrowed burrowed? 'is-burrowed burrowed?
        'build-progress 1.0))

(define (mk-th id type x y)
  (hash 'id id 'tag id 'type type 'unit-type type
        'x (exact->inexact x) 'y (exact->inexact y)
        'hp 1500.0 'max-hp 1500.0 'build-progress 1.0
        'is-building #t 'is-structure #t))

;; =============================================================================
;; Part A: Outer-Base Quick-Reaction Force (`plan-outer-base-qrf-rotation`)
;; =============================================================================
(let ()
  (define ally-ths
    (list (mk-th 1 'command-center 32.0 32.0)
          (mk-th 2 'orbital-command 56.0 34.0)
          (mk-th 3 'orbital-command 34.0 88.0)))

  ;; 1. Harass within <= 20.0t (19.2t) of outer 3rd TH (34, 88) while main army is >= 25t away at (105, 105)
  (define main-army-mixed
    (append
     (for/list ([i (in-range 10)])
       (mk-u (+ 100 i) 'marine (+ 104.0 (* 0.3 i)) 105.0 #:hp 45.0))
     (list (mk-u 201 'siege-tank 103.0 104.0 #:hp 175.0)
           (mk-u 202 'siege-tank-sieged 102.0 104.0 #:hp 175.0 #:sieged #t)
           (mk-u 203 'medivac 104.0 106.0 #:hp 150.0 #:flying #t))))
  ;; 3 Adepts = 6.0 supply at (53.2, 88.0) -> 19.2t from TH_3 (34, 88) (inside 18..20t ring!)
  (define harass-19t
    (list (mk-u 501 'adept 53.2 88.0 #:hp 70.0 #:shield 70.0)
          (mk-u 502 'adept 53.0 88.5 #:hp 70.0 #:shield 70.0)
          (mk-u 503 'adept 52.8 87.5 #:hp 70.0 #:shield 70.0)))

  (define p1 (plan-outer-base-qrf-rotation main-army-mixed harass-19t ally-ths #:frame 8000))
  (check-true "A1-qrf-detects-19t-outer-th-harass-when-army-far"
              (and (qrf-rotation-plan? p1)
                   (qrf-rotation-plan-active? p1)
                   (equal? (qrf-rotation-plan-threatened-th-xy p1) '(34.0 . 88.0))
                   (>= (qrf-rotation-plan-assigned-supply p1) 8.0)
                   (<= (qrf-rotation-plan-assigned-supply p1) 18.0)
                   (andmap (lambda (a) (eq? (car a) 'attack-pos))
                           (qrf-rotation-plan-actions p1)))
              (format "p1=~s" p1))

  ;; 2. Never peels Siege Tanks, Sieged Tanks, Colossi, Brood Lords, Burrowed Lurkers,
  ;;    Liberator-AG, Carriers, Tempests, Medivacs, or Warp Prisms!
  (define forbidden-heavy
    (list (mk-u 301 'siege-tank 65.0 88.0)
          (mk-u 302 'siege-tank-sieged 66.0 88.0 #:sieged #t)
          (mk-u 303 'colossus 65.0 89.0)
          (mk-u 304 'brood-lord 65.0 90.0 #:flying #t)
          (mk-u 305 'lurker-burrowed 66.0 90.0 #:burrowed #t)
          (mk-u 306 'liberator-ag 67.0 90.0 #:flying #t)
          (mk-u 307 'carrier 67.0 89.0 #:flying #t)
          (mk-u 308 'tempest 67.0 88.0 #:flying #t)
          (mk-u 309 'medivac 68.0 88.0 #:flying #t)
          (mk-u 310 'warp-prism 68.0 89.0 #:flying #t)))
  (define stalkers-far
    (for/list ([i (in-range 6)])
      (mk-u (+ 350 i) 'stalker (+ 105.0 i) 105.0 #:hp 80.0 #:shield 80.0)))
  (define p2
    (plan-outer-base-qrf-rotation (append forbidden-heavy stalkers-far) harass-19t ally-ths #:frame 8000))
  (define p2-tags (qrf-rotation-plan-unit-tags p2))
  (check-true "A2-qrf-never-peels-tanks-colossi-sieged-capitals-or-transports"
              (and (qrf-rotation-plan-active? p2)
                   (pair? p2-tags)
                   (andmap (lambda (tid) (>= tid 350)) p2-tags))
              (format "p2-tags=~a" p2-tags))

  ;; 3. ETA (`dist / unit_speed`) sorting: fast Hellions (5.95 t/s) further away beat slower Roaches (3.15 t/s)
  ;;    Harass at (53, 88): Roach at d=40t (x=93, ETA=12.7s) vs Hellion at d=52t (x=105, ETA=8.7s)!
  (define eta-mix
    (append
     (for/list ([i (in-range 5)])
       (mk-u (+ 400 i) 'roach 93.0 (+ 86.0 i) #:hp 145.0))
     (for/list ([i (in-range 5)])
       (mk-u (+ 420 i) 'hellion 105.0 (+ 86.0 i) #:hp 90.0))))
  (define p3 (plan-outer-base-qrf-rotation eta-mix harass-19t ally-ths #:frame 8000))
  (define p3-tags (qrf-rotation-plan-unit-tags p3))
  (check-true "A3-qrf-sorts-by-travel-eta-dist-over-speed"
              (and (qrf-rotation-plan-active? p3)
                   (pair? p3-tags)
                   (>= (car p3-tags) 420)
                   (andmap (lambda (tid) (>= tid 420)) (take p3-tags (min 4 (length p3-tags)))))
              (format "p3-tags=~a" p3-tags))

  ;; 4. Never peels units actively fighting an enemy within <= 14.0t!
  (define front-engaged-stalkers
    (for/list ([i (in-range 4)])
      (mk-u (+ 450 i) 'stalker 110.0 (+ 108.0 i) #:hp 80.0 #:shield 80.0)))
  (define rear-free-stalkers
    (for/list ([i (in-range 5)])
      (mk-u (+ 470 i) 'stalker 92.0 (+ 95.0 i) #:hp 80.0 #:shield 80.0)))
  (define midmap-skirmish-enemy
    (list (mk-u 590 'marauder 118.0 109.0 #:hp 125.0))) ;; 8.0t <= 14.0t from 450..453, > 26t from 470..474!
  (define p4
    (plan-outer-base-qrf-rotation
     (append front-engaged-stalkers rear-free-stalkers)
     (append harass-19t midmap-skirmish-enemy)
     ally-ths
     #:frame 8000))
  (check-true "A4-qrf-never-peels-units-engaged-within-14t"
              (and (qrf-rotation-plan-active? p4)
                   (andmap (lambda (tid) (>= tid 470)) (qrf-rotation-plan-unit-tags p4)))
              (format "p4-tags=~a" (qrf-rotation-plan-unit-tags p4)))

  ;; 5. > 18-supply full-invasion deferral to L3 `operation-controller` (10 Roaches = 20.0 supply > 18.0)
  (define full-invasion-20sup
    (for/list ([i (in-range 10)])
      (mk-u (+ 600 i) 'roach (+ 42.0 (* 0.4 i)) 88.0 #:hp 145.0)))
  (define p5 (plan-outer-base-qrf-rotation stalkers-far full-invasion-20sup ally-ths #:frame 8000))
  (check-true "A5-qrf-defers-over-18-supply-full-invasion-to-l3"
              (and (qrf-rotation-plan? p5)
                   (not (qrf-rotation-plan-active? p5))
                   (eq? (qrf-rotation-plan-reason p5) 'full-invasion-defer-l3)
                   (null? (qrf-rotation-plan-actions p5)))
              (format "p5=~s" p5))

  ;; 6. Negative guard when main army centroid is already < 25.0t from harassed TH
  (define p6
    (plan-outer-base-qrf-rotation stalkers-far harass-19t ally-ths
                                  #:army-centroid-x 45.0 #:army-centroid-y 82.0 #:frame 8000))
  (check-true "A6-qrf-inactive-when-main-army-within-25t"
              (and (not (qrf-rotation-plan-active? p6))
                   (eq? (qrf-rotation-plan-reason p6) 'army-already-close))
              (format "p6=~s" p6))

  ;; 7. Proportional supply clamp [6.0, 18.0]: 2.0-supply harass -> 6.0 floor; 14.0-supply harass -> <= 18.0 cap
  (define zerglings-40
    (for/list ([i (in-range 40)])
      (mk-u (+ 700 i) 'zergling (+ 95.0 (* 0.2 i)) 95.0 #:hp 35.0)))
  (define harass-2sup (list (mk-u 750 'hellion 48.0 88.0 #:hp 90.0)))
  (define harass-14sup
    (for/list ([i (in-range 7)])
      (mk-u (+ 760 i) 'roach (+ 46.0 (* 0.4 i)) 88.0 #:hp 145.0)))
  (define p7-lo (plan-outer-base-qrf-rotation zerglings-40 harass-2sup ally-ths #:frame 8000))
  (define p7-hi (plan-outer-base-qrf-rotation zerglings-40 harass-14sup ally-ths #:frame 8000))
  (check-true "A7-qrf-supply-clamp-6-floor-and-18-ceiling"
              (and (qrf-rotation-plan-active? p7-lo)
                   (= (qrf-rotation-plan-assigned-supply p7-lo) 6.0)
                   (qrf-rotation-plan-active? p7-hi)
                   (= (qrf-rotation-plan-assigned-supply p7-hi) 18.0))
              (format "lo=~a hi=~a"
                      (qrf-rotation-plan-assigned-supply p7-lo)
                      (qrf-rotation-plan-assigned-supply p7-hi)))

  ;; 8. Air harass (2 Banshees = 6.0 sup) peels ONLY AA-capable responders (Hydralisks over Zerglings/Roaches)
  (define z-mixed
    (append (for/list ([i (in-range 10)]) (mk-u (+ 800 i) 'zergling 85.0 95.0 #:hp 35.0))
            (for/list ([i (in-range 5)]) (mk-u (+ 820 i) 'hydralisk 95.0 95.0 #:hp 90.0))))
  (define air-harass
    (list (mk-u 850 'banshee 46.0 88.0 #:hp 140.0 #:flying #t)
          (mk-u 851 'banshee 47.0 88.5 #:hp 140.0 #:flying #t)))
  (define p8 (plan-outer-base-qrf-rotation z-mixed air-harass ally-ths #:frame 8000))
  (check-true "A8-qrf-air-harass-peels-only-aa-capable-units"
              (and (qrf-rotation-plan-active? p8)
                   (andmap (lambda (tid) (>= tid 820)) (qrf-rotation-plan-unit-tags p8)))
              (format "p8-tags=~a" (qrf-rotation-plan-unit-tags p8)))

  ;; 9. Wired into `step-multiprong-coordinator!`: 19.2t outer-base harass triggers 'defensive-split
  ;;    without pulling Siege Tanks!
  (define mp-st (make-multiprong-state))
  (define mp-res
    (step-multiprong-coordinator!
     mp-st
     #:frame 8000 #:live-obs? #t #:race 'Terran
     #:ally-units main-army-mixed #:combat-units main-army-mixed
     #:ally-townhalls ally-ths
     #:enemy-units harass-19t
     #:enemy-townhalls (list (mk-th 90 'nexus 160.0 160.0))
     #:base-x 32.0 #:base-y 32.0 #:enemy-x 160.0 #:enemy-y 160.0))
  (define mp-claimed (multiprong-result-handled-tags mp-res))
  (check-true "A9-step-multiprong-coordinator-wires-qrf-defensive-split"
              (and (eq? (multiprong-result-mode mp-res) 'defensive-split)
                   (>= (set-count mp-claimed) 8)
                   (<= (set-count mp-claimed) 10)
                   (not (set-member? mp-claimed 201))
                   (not (set-member? mp-claimed 202))
                   (not (set-member? mp-claimed 203)))
              (format "mode=~a claimed=~a" (multiprong-result-mode mp-res) mp-claimed)))

;; =============================================================================
;; Part B: Out-of-Position Enemy Backstab (`plan-out-of-position-backstab`)
;; =============================================================================
(let ()
  (define f-ok (SC2-SECONDS->FRAMES 340.0))   ;; 5:40 >= 5:15 onset!
  (define f-early (SC2-SECONDS->FRAMES 300.0));; 5:00 < 5:15 onset!

  (define ally-ths-3
    (list (mk-th 1 'hatchery 32.0 32.0)
          (mk-th 2 'hatchery 56.0 36.0)
          (mk-th 3 'hatchery 36.0 64.0)))
  (define enemy-ths-3
    (list (mk-th 11 'command-center 164.0 164.0)   ;; Enemy Main
          (mk-th 12 'orbital-command 140.0 160.0)  ;; Enemy Natural (d_main ~24t)
          (mk-th 13 'orbital-command 160.0 96.0))) ;; Outermost Enemy 3rd (d_main ~68t)!

  (define zerg-midgame-army
    (append
     (for/list ([i (in-range 24)])
       (mk-u (+ 1000 i) 'zergling (+ 58.0 (* 0.2 i)) 52.0 #:hp 35.0)) ;; 12.0 sup fast raiders
     (for/list ([i (in-range 14)])
       (mk-u (+ 1100 i) 'roach (+ 54.0 (* 0.3 i)) 48.0 #:hp 145.0)))) ;; 28.0 sup core

  ;; Visible enemy main army: 16 Marines (16.0 sup >= 14.0) out on northern lane at (96, 152)
  ;; -> distance to Enemy 3rd (160, 96) is sqrt(64^2 + 56^2) = 85.0t >= 30.0t!
  (define enemy-oop-army
    (for/list ([i (in-range 16)])
      (mk-u (+ 2000 i) 'marine (+ 94.0 (* 0.3 i)) 152.0 #:hp 45.0)))

  ;; 10. Positive Trigger (i): >= 14 sup enemy army >= 30t from outer enemy base
  ;;     -> peels 6..12 supply of Zerglings routed via >= 20t lateral map-edge waypoint to outermost 3rd!
  (define bs-oop
    (plan-out-of-position-backstab
     zerg-midgame-army enemy-oop-army
     #:ally-ths (take ally-ths-3 2)
     #:enemy-ths enemy-ths-3
     #:enemy-main-x 164.0 #:enemy-main-y 164.0
     #:frame f-ok
     #:ally-supply 88.0))
  (define wp-oop (and (hash? bs-oop) (hash-ref bs-oop 'waypoint #f)))
  (define ecx-oop (and (hash? bs-oop) (hash-ref bs-oop 'enemy-centroid #f)))
  (define tgt-oop (and (hash? bs-oop) (hash-ref bs-oop 'target-base #f)))
  (define tags-oop (and (hash? bs-oop) (hash-ref bs-oop 'unit-tags '())))
  (define sup-oop (and (hash? bs-oop) (hash-ref bs-oop 'supply 0.0)))
  (check-true "B1-oop-backstab-trigger-i-peels-6to12-lings-via-20t-lateral-flank"
              (and (hash? bs-oop)
                   (eq? (hash-ref bs-oop 'trigger) 'enemy-out-of-position)
                   (equal? tgt-oop '(160.0 . 96.0)) ;; outermost expansion!
                   (>= sup-oop 6.0)
                   (<= sup-oop 12.0)
                   (andmap (lambda (tid) (and (>= tid 1000) (< tid 1100))) tags-oop) ;; 0 Roaches peeled!
                   (pair? wp-oop) (pair? ecx-oop)
                   (>= (pt-dist (car wp-oop) (cdr wp-oop) (car ecx-oop) (cdr ecx-oop)) 20.0))
              (format "bs-oop=~s" bs-oop))

  ;; 11. Positive Trigger (ii): ally-sup >= 118.0 and >= 3 ally THs fires even with 0 visible enemy units!
  (define bs-3base-fow
    (plan-out-of-position-backstab
     zerg-midgame-army '()
     #:ally-ths ally-ths-3
     #:enemy-ths enemy-ths-3
     #:enemy-main-x 164.0 #:enemy-main-y 164.0
     #:frame f-ok
     #:ally-supply 124.0))
  (check-true "B2-oop-backstab-trigger-ii-fires-at-118sup-3bases-in-fow"
              (and (hash? bs-3base-fow)
                   (eq? (hash-ref bs-3base-fow 'trigger) 'established-3base-posture)
                   (equal? (hash-ref bs-3base-fow 'target-base) '(160.0 . 96.0))
                   (>= (hash-ref bs-3base-fow 'supply) 6.0)
                   (<= (hash-ref bs-3base-fow 'supply) 12.0))
              (format "bs-3base-fow=~s" bs-3base-fow))

  ;; 12. Negative when in FoW (< 14 vis enemy sup) AND below 118 sup / 3 bases
  (define bs-fow-2base
    (plan-out-of-position-backstab
     zerg-midgame-army '()
     #:ally-ths (take ally-ths-3 2)
     #:enemy-ths enemy-ths-3
     #:enemy-main-x 164.0 #:enemy-main-y 164.0
     #:frame f-ok
     #:ally-supply 92.0))
  (check-true "B3-oop-backstab-blocks-fow-when-under-118sup-or-under-3bases"
              (not bs-fow-2base)
              (format "bs-fow-2base=~s" bs-fow-2base))

  ;; 13. Marine >= 18 pool rule: < 18 Marines (14 Marines) -> #f; >= 18 Marines (20 Marines) -> peels 6..12 sup!
  (define bio-14m
    (append (for/list ([i (in-range 14)]) (mk-u (+ 1200 i) 'marine 52.0 (+ 48.0 (* 0.3 i)) #:hp 45.0))
            (for/list ([i (in-range 8)]) (mk-u (+ 1250 i) 'marauder 50.0 (+ 48.0 (* 0.3 i)) #:hp 125.0))))
  (define bio-20m
    (append (for/list ([i (in-range 20)]) (mk-u (+ 1300 i) 'marine 52.0 (+ 48.0 (* 0.3 i)) #:hp 45.0))
            (for/list ([i (in-range 8)]) (mk-u (+ 1350 i) 'marauder 50.0 (+ 48.0 (* 0.3 i)) #:hp 125.0))))
  (define bs-14m
    (plan-out-of-position-backstab bio-14m enemy-oop-army
                                   #:ally-ths ally-ths-3 #:enemy-ths enemy-ths-3
                                   #:enemy-main-x 164.0 #:enemy-main-y 164.0
                                   #:frame f-ok #:ally-supply 96.0))
  (define bs-20m
    (plan-out-of-position-backstab bio-20m enemy-oop-army
                                   #:ally-ths ally-ths-3 #:enemy-ths enemy-ths-3
                                   #:enemy-main-x 164.0 #:enemy-main-y 164.0
                                   #:frame f-ok #:ally-supply 96.0))
  (check-true "B4-marine-peel-gated-on-at-least-18-marines"
              (and (not bs-14m)
                   (hash? bs-20m)
                   (>= (hash-ref bs-20m 'supply) 6.0)
                   (<= (hash-ref bs-20m 'supply) 12.0)
                   (andmap (lambda (tid) (and (>= tid 1300) (< tid 1350)))
                           (hash-ref bs-20m 'unit-tags)))
              (format "14m=~s 20m=~s" bs-14m bs-20m))

  ;; 14. Negative Guard: `under-home-attack? = #t`
  (define bs-home-atk
    (plan-out-of-position-backstab zerg-midgame-army enemy-oop-army
                                   #:ally-ths ally-ths-3 #:enemy-ths enemy-ths-3
                                   #:enemy-main-x 164.0 #:enemy-main-y 164.0
                                   #:frame f-ok #:ally-supply 130.0
                                   #:under-home-attack? #t))
  (check-true "B5-neg-guard-under-home-attack"
              (not bs-home-atk)
              (format "bs-home-atk=~s" bs-home-atk))

  ;; 15. Negative Guard: Pre-5:15 onset (`frame < (SC2-SECONDS->FRAMES 315.0)`)
  (define bs-early
    (plan-out-of-position-backstab zerg-midgame-army enemy-oop-army
                                   #:ally-ths ally-ths-3 #:enemy-ths enemy-ths-3
                                   #:enemy-main-x 164.0 #:enemy-main-y 164.0
                                   #:frame f-early #:ally-supply 130.0))
  (check-true "B6-neg-guard-before-315s-onset"
              (not bs-early)
              (format "bs-early=~s" bs-early))

  ;; 16. Negative Guard: `48.0s` refractory (`(- frame last-f) < (SC2-SECONDS->FRAMES 48.0)`)
  (define bs-refrac-block
    (plan-out-of-position-backstab zerg-midgame-army enemy-oop-army
                                   #:ally-ths ally-ths-3 #:enemy-ths enemy-ths-3
                                   #:enemy-main-x 164.0 #:enemy-main-y 164.0
                                   #:frame (+ f-ok (SC2-SECONDS->FRAMES 30.0))
                                   #:ally-supply 130.0
                                   #:last-backstab-frame f-ok))
  (define bs-refrac-ready
    (plan-out-of-position-backstab zerg-midgame-army enemy-oop-army
                                   #:ally-ths ally-ths-3 #:enemy-ths enemy-ths-3
                                   #:enemy-main-x 164.0 #:enemy-main-y 164.0
                                   #:frame (+ f-ok (SC2-SECONDS->FRAMES 49.0))
                                   #:ally-supply 130.0
                                   #:last-backstab-frame f-ok))
  (check-true "B7-neg-guard-48s-refractory-blocks-at-30s-unlocks-at-49s"
              (and (not bs-refrac-block)
                   (hash? bs-refrac-ready))
              (format "30s=~s 49s=~s" bs-refrac-block bs-refrac-ready))

  ;; 17. Negative Guard: `ally-supply < 76.0`
  (define bs-low-sup
    (plan-out-of-position-backstab zerg-midgame-army enemy-oop-army
                                   #:ally-ths ally-ths-3 #:enemy-ths enemy-ths-3
                                   #:enemy-main-x 164.0 #:enemy-main-y 164.0
                                   #:frame f-ok #:ally-supply 72.0))
  (check-true "B8-neg-guard-ally-supply-below-76"
              (not bs-low-sup)
              (format "bs-low-sup=~s" bs-low-sup))

  ;; 18. Negative Guard: Active close clash (`<= 24.0t` of `>= 12` supply of enemies)
  ;;     `zerg-midgame-army` centroid is near (58, 50); place 8 Stalkers (16.0 sup >= 12.0) at (75, 52) (d ~17t <= 24t)!
  (define close-clash-enemies
    (for/list ([i (in-range 8)])
      (mk-u (+ 2200 i) 'stalker (+ 74.0 (* 0.3 i)) 52.0 #:hp 80.0 #:shield 80.0)))
  (define bs-active-clash
    (plan-out-of-position-backstab zerg-midgame-army close-clash-enemies
                                   #:ally-ths ally-ths-3 #:enemy-ths enemy-ths-3
                                   #:enemy-main-x 164.0 #:enemy-main-y 164.0
                                   #:frame f-ok #:ally-supply 130.0))
  (check-true "B9-neg-guard-active-close-clash-within-24t-of-12sup"
              (not bs-active-clash)
              (format "bs-active-clash=~s" bs-active-clash))

  ;; 19. End-to-end `step-multiprong-coordinator!` stateful Trigger (ii) FoW backstab + 48s refractory!
  (define mp-bs-st (make-multiprong-state))
  (define full-ally-126sup
    (append zerg-midgame-army
            (for/list ([i (in-range 66)])
              (mk-u (+ 3000 i) 'drone (+ 32.0 (modulo i 8)) (+ 32.0 (quotient i 8)) #:hp 40.0))
            (for/list ([i (in-range 10)])
              (mk-u (+ 3100 i) 'hydralisk (+ 52.0 (* 0.3 i)) 46.0 #:hp 90.0)))) ;; 40 + 66 + 20 = 126 sup!
  (define combat-60sup
    (filter (lambda (u) (not (eq? (hash-ref u 'type) 'drone))) full-ally-126sup))
  (define r-launch
    (step-multiprong-coordinator!
     mp-bs-st
     #:frame 8000 #:live-obs? #t #:race 'Zerg
     #:ally-units full-ally-126sup #:combat-units combat-60sup
     #:ally-townhalls ally-ths-3
     #:enemy-units '()
     #:enemy-townhalls enemy-ths-3
     #:base-x 32.0 #:base-y 32.0 #:enemy-x 164.0 #:enemy-y 164.0))
  (define launched-set (multiprong-result-handled-tags r-launch))
  ;; Simulate raid squad wiped at f = 8400 (+400f < 1075f refractory): must NOT immediately launch a new pack!
  (define surviving-combat
    (filter (lambda (u) (not (set-member? launched-set (hash-ref u 'id)))) combat-60sup))
  (define surviving-allies
    (filter (lambda (u) (not (set-member? launched-set (hash-ref u 'id)))) full-ally-126sup))
  ;; Add 16 fresh Zerglings at home so raid pool is full, testing pure 48s refractory!
  (define fresh-lings
    (for/list ([i (in-range 16)])
      (mk-u (+ 3500 i) 'zergling (+ 58.0 (* 0.2 i)) 52.0 #:hp 35.0)))
  (define r-during-refrac
    (step-multiprong-coordinator!
     mp-bs-st
     #:frame 8400 #:live-obs? #t #:race 'Zerg
     #:ally-units (append surviving-allies fresh-lings)
     #:combat-units (append surviving-combat fresh-lings)
     #:ally-townhalls ally-ths-3
     #:enemy-units '()
     #:enemy-townhalls enemy-ths-3
     #:base-x 32.0 #:base-y 32.0 #:enemy-x 164.0 #:enemy-y 164.0))
  (define r-after-refrac
    (step-multiprong-coordinator!
     mp-bs-st
     #:frame (+ 8000 (SC2-SECONDS->FRAMES 49.0)) #:live-obs? #t #:race 'Zerg
     #:ally-units (append surviving-allies fresh-lings)
     #:combat-units (append surviving-combat fresh-lings)
     #:ally-townhalls ally-ths-3
     #:enemy-units '()
     #:enemy-townhalls enemy-ths-3
     #:base-x 32.0 #:base-y 32.0 #:enemy-x 164.0 #:enemy-y 164.0))
  (check-true "B10-step-multiprong-coordinator-fow-3base-backstab-and-48s-refractory"
              (and (eq? (multiprong-result-mode r-launch) 'counter-backstab)
                   (>= (set-count launched-set) 12)
                   (eq? (multiprong-result-mode r-during-refrac) 'inactive)
                   (eq? (multiprong-result-mode r-after-refrac) 'counter-backstab))
              (format "launch=~a during=~a after=~a"
                      (multiprong-result-mode r-launch)
                      (multiprong-result-mode r-during-refrac)
                      (multiprong-result-mode r-after-refrac)))

  ;; 20. Typed `multitask-harass-and-proxy.rkt` parity: lateral >= 20t flank, active-clash guard, & 48s refractory
  (reset-out-of-position-backstab-state!)
  (define p-zealots
    (append (for/list ([i (in-range 5)]) (mk-u (+ 4000 i) 'zealot (+ 54.0 i) 50.0 #:hp 100.0 #:shield 50.0))
            (for/list ([i (in-range 12)]) (mk-u (+ 4100 i) 'stalker (+ 50.0 (* 0.3 i)) 48.0 #:hp 80.0 #:shield 80.0))))
  (define mt-dirs
    (plan-multitask-out-of-position-backstab
     p-zealots enemy-oop-army
     #:ally-ths ally-ths-3 #:enemy-ths enemy-ths-3
     #:enemy-main-x 164.0 #:enemy-main-y 164.0
     #:frame OUT-OF-POSITION-BACKSTAB-ONSET-FRAMES
     #:ally-supply 90.0))
  (define mt-sexps (map harass-directive->sexp mt-dirs))
  (define mt-clash-blocked
    (plan-multitask-out-of-position-backstab
     p-zealots close-clash-enemies
     #:ally-ths ally-ths-3 #:enemy-ths enemy-ths-3
     #:enemy-main-x 164.0 #:enemy-main-y 164.0
     #:frame OUT-OF-POSITION-BACKSTAB-ONSET-FRAMES
     #:ally-supply 130.0))
  (define rb-clash-blocked
    (plan-coordinated-runby-tactics
     zerg-midgame-army close-clash-enemies
     #:home-x 32.0 #:home-y 32.0 #:enemy-main-x 164.0 #:enemy-main-y 164.0
     #:enemy-targets '((160.0 . 96.0))))
  (check-true "B11-multitask-harass-backstab-flank-and-active-clash-guards"
              (and (>= (length mt-sexps) 3)
                   (<= (length mt-sexps) 5)
                   (let ([s0 (car mt-sexps)])
                     (>= (pt-dist (caddr s0) (cadddr s0) 96.25 152.0) 20.0))
                   (null? mt-clash-blocked)
                   (null? rb-clash-blocked))
              (format "mt-sexps=~a mt-clash=~a rb-clash=~a"
                      mt-sexps mt-clash-blocked rb-clash-blocked))

  ;; 21. `step-multitask-harass-and-proxy` stateful 48s refractory on FoW 3-base posture
  (reset-out-of-position-backstab-state!)
  (define step-allies
    (append ally-ths-3 enemy-ths-3 full-ally-126sup))
  (define sm1
    (step-multitask-harass-and-proxy
     'Zerg 'Terran
     (append ally-ths-3 full-ally-126sup)
     enemy-ths-3
     #:current-frame 8000 #:home-x 32.0 #:home-y 32.0
     #:enemy-main-x 164.0 #:enemy-main-y 164.0))
  (define sm2-refrac
    (step-multitask-harass-and-proxy
     'Zerg 'Terran
     (append ally-ths-3 full-ally-126sup)
     enemy-ths-3
     #:current-frame (+ 8000 500) #:home-x 32.0 #:home-y 32.0
     #:enemy-main-x 164.0 #:enemy-main-y 164.0))
  (define sm3-ready
    (step-multitask-harass-and-proxy
     'Zerg 'Terran
     (append ally-ths-3 full-ally-126sup)
     enemy-ths-3
     #:current-frame (+ 8000 OUT-OF-POSITION-BACKSTAB-REFRACTORY-FRAMES 10)
     #:home-x 32.0 #:home-y 32.0
     #:enemy-main-x 164.0 #:enemy-main-y 164.0))
  (check-true "B12-step-multitask-harass-and-proxy-stateful-48s-refractory"
              (and (pair? sm1)
                   (null? sm2-refrac)
                   (pair? sm3-ready))
              (format "sm1=~a sm2=~a sm3=~a" (length sm1) (length sm2-refrac) (length sm3-ready))))

(printf "l95-qrf-and-backstab-test: ~a/~a passed (~a failed)\n"
        pass-cnt (+ pass-cnt fail-cnt) fail-cnt)
(when (> fail-cnt 0)
  (exit 1))
