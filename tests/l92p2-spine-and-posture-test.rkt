#lang racket/base

;; =============================================================================
;; `tests/l92p2-spine-and-posture-test.rkt`
;; Phase-2 Lane 3 (`p2-posture`) Unit & Negative-Guard Suite:
;;   1. Upgrade #3: Active-Mining-Weighted Defense Spine (`staging-groups.rkt`,
;;      `concave-positioning.rkt`, `operation-controller.rkt`)
;;   2. Upgrade #6A: Pre-200 Tier-3 Convergence Hold (`135-190` supply, `<= 30s`
;;      T3 tech-root/morph ETA + `>= 1.45x` crush override + `38t` home override)
;;   3. Upgrade #6B: Split-Map Economic-Horizon Asymmetry Law (`>= 1.25` choke
;;      discipline vs `<= 0.82` at `>= 180` supply anti-starvation outer push)
;; =============================================================================

(require racket/list
         racket/math
         racket/set
         "../lib/sc2-game-constants.rkt"
         "../lib/opponent-world-model.rkt"
         "../lib/tactics/staging-groups.rkt"
         "../lib/tactics/concave-positioning.rkt"
         "../lib/tactics/operation-controller.rkt")

(define pass-cnt 0)
(define fail-cnt 0)

(define (check-true name expr [detail ""])
  (if expr
      (set! pass-cnt (add1 pass-cnt))
      (begin
        (set! fail-cnt (add1 fail-cnt))
        (eprintf "FAIL [~a]: ~a\n" name detail))))

(define (dist2d x1 y1 x2 y2)
  (sqrt (+ (sqr (- x1 x2)) (sqr (- y1 y2)))))

(define (mk-u id sym x y
              #:hp [hp 100.0]
              #:max-hp [max-hp hp]
              #:shield [sh 0.0]
              #:max-shield [max-sh sh]
              #:bp [bp 1.0])
  (hasheq 'id id 'tag id 'type sym 'x x 'y y
          'hp hp 'health hp 'max-hp max-hp 'health-max max-hp
          'shield sh 'shields sh 'max-shield max-sh 'max-shields max-sh
          'build-progress bp 'display-type 1 'snapshot? #f))

(define (mk-th id sym x y #:harv [harv #f] #:ideal [ideal #f] #:bp [bp 1.0])
  (define h0 (mk-u id sym x y #:hp 1500.0 #:bp bp))
  (define h1 (if harv (hash-set h0 'assigned-harvesters harv) h0))
  (if ideal (hash-set h1 'ideal-harvesters ideal) h1))

(define (mk-patches base-id cx cy contents-per-patch [n 8])
  (for/list ([i (in-range n)])
    (hasheq 'id (+ base-id i)
            'type 'mineral-field
            'x (- cx 5.0)
            'y (+ (- cy 3.5) (* 1.0 i))
            'mineral-contents contents-per-patch
            'display-type 1)))

;; =============================================================================
;; 1. Upgrade #3: Active-Mining-Weighted Defense Spine (Checks 1..10)
;; =============================================================================
(printf "[1/3] Testing Active-Mining-Weighted Defense Spine across L3/L4...\n")
(let ()
  ;; 5-base layout: Main (32.5, 32.5), Nat (56.5, 32.5), 3rd (32.5, 72.5),
  ;; 4th (82.5, 36.5), 5th (98.0, 62.0), Enemy at (167.5, 167.5).
  (define th-main (mk-th 10 'nexus 32.5 32.5))
  (define th-nat  (mk-th 11 'nexus 56.5 32.5))
  (define th-3rd  (mk-th 12 'nexus 32.5 72.5))
  (define th-4th  (mk-th 13 'nexus 82.5 36.5))
  (define th-5th  (mk-th 14 'nexus 98.0 62.0))
  (define five-ths (list th-main th-nat th-3rd th-4th th-5th))

  ;; Expected 6.5t forward step from 5th (98.0, 62.0) toward (167.5, 167.5)
  (define d5 (dist2d 98.0 62.0 167.5 167.5))
  (define exp-5th-ax (+ 98.0 (* 6.5 (/ (- 167.5 98.0) d5))))
  (define exp-5th-ay (+ 62.0 (* 6.5 (/ (- 167.5 62.0) d5))))

  ;; Check 1: Explicit anchor overrides immediately
  (define exp-ov
    (compute-active-mining-spine-anchor five-ths 167.5 167.5
                                        #:explicit-anchor (cons 104.0 78.0)
                                        #:fallback-pt (cons 56.5 32.5)))
  (check-true "p2-01-spine-explicit-anchor-immediate-return"
              (equal? exp-ov (cons 104.0 78.0))
              (format "got=~a" exp-ov))

  ;; Check 2: < 3 Town Halls returns fallback-pt even when Main is 0M
  (define two-th-res
    (compute-active-mining-spine-anchor
     (list th-main th-nat) 167.5 167.5
     #:mineral-patches (append (mk-patches 100 32.5 32.5 0)
                               (mk-patches 200 56.5 32.5 1200))
     #:fallback-pt (cons 56.5 32.5)))
  (check-true "p2-02-spine-fewer-than-3-ths-returns-fallback"
              (equal? two-th-res (cons 56.5 32.5))
              (format "got=~a" two-th-res))

  ;; Check 3: Healthy Main & Nat (> 600M) on 3 bases does NOT shift away from standard fallback
  (define healthy-3th-res
    (compute-active-mining-spine-anchor
     (list th-main th-nat th-3rd) 167.5 167.5
     #:mineral-patches (append (mk-patches 100 32.5 32.5 900)
                               (mk-patches 200 56.5 32.5 1200)
                               (mk-patches 300 32.5 72.5 1500))
     #:fallback-pt #f))
  (check-true "p2-03-spine-healthy-home-bases-keep-default"
              (not healthy-3th-res)
              (format "got=~a" healthy-3th-res))

  ;; Check 4: Mined-out Main (0M), Nat (10M -> 80M < 150M), 3rd (0M) + live 4th & 5th -> 6.5t in front of 5th!
  (define patches-5base-mined-out
    (append (mk-patches 100 32.5 32.5 0)
            (mk-patches 200 56.5 32.5 10)
            (mk-patches 300 32.5 72.5 0)
            (mk-patches 400 82.5 36.5 400)
            (mk-patches 500 98.0 62.0 900)))
  (define spine-5th
    (compute-active-mining-spine-anchor
     five-ths 167.5 167.5
     #:mineral-patches patches-5base-mined-out))
  (check-true "p2-04-spine-mined-out-main-nat-shifts-to-5th-base-plus-6.5t"
              (and (pair? spine-5th)
                   (< (dist2d (car spine-5th) (cdr spine-5th) exp-5th-ax exp-5th-ay) 0.05))
              (format "spine-5th=~a exp=(~a,~a)" spine-5th exp-5th-ax exp-5th-ay))

  ;; Check 5: Empty mineral-patches falls back to assigned-harvesters / ideal-harvesters on TH hashes
  (define harv-5ths
    (list (mk-th 10 'command-center 32.5 32.5 #:harv 0)
          (mk-th 11 'orbital-command 56.5 32.5 #:harv 2)
          (mk-th 12 'orbital-command 32.5 72.5 #:harv 1)
          (mk-th 13 'planetary-fortress 82.5 36.5 #:harv 14)
          (mk-th 14 'planetary-fortress 98.0 62.0 #:harv 16)))
  (define spine-harv
    (compute-active-mining-spine-anchor harv-5ths 167.5 167.5 #:mineral-patches '()))
  (check-true "p2-05-spine-harvester-fallback-when-mineral-patches-empty"
              (and (pair? spine-harv)
                   (< (dist2d (car spine-harv) (cdr spine-harv) exp-5th-ax exp-5th-ay) 0.05))
              (format "spine-harv=~a" spine-harv))

  ;; Check 6: Backward compatibility when mineral-patches is '() AND TH hashes have no harvester keys
  (define spine-legacy
    (compute-active-mining-spine-anchor five-ths 167.5 167.5 #:mineral-patches '()))
  (check-true "p2-06-spine-backward-compat-unannotated-mock-ths-return-false"
              (not spine-legacy)
              (format "spine-legacy=~a" spine-legacy))

  ;; Check 7: `pick-safe-staging-point` & `step-staging-groups!` rally to 5th-base spine (skipping dead closer TH!)
  ;; Place a DEAD 6th shell closer to enemy at (115.0, 95.0) with 0M so naive closest-TH would pick (115, 95),
  ;; while active-mining spine picks live 5th at (98.0, 62.0) + 6.5t!
  (define th-dead-6th (mk-th 15 'nexus 115.0 95.0))
  (define six-ths-dead-front (append five-ths (list th-dead-6th)))
  (define stg-pt
    (pick-safe-staging-point
     #:domain 'ground-front
     #:ally-ths six-ths-dead-front
     #:ally-buildings six-ths-dead-front
     #:mineral-patches patches-5base-mined-out
     #:enemy-units '()
     #:enemy-anchor-x 167.5 #:enemy-anchor-y 167.5
     #:base-x 32.5 #:base-y 32.5 #:nat-x 56.5 #:nat-y 32.5))
  (check-true "p2-07-pick-safe-staging-point-anchors-on-live-5th-not-dead-6th-or-nat"
              (and (< (dist2d (car stg-pt) (cdr stg-pt) exp-5th-ax exp-5th-ay) 4.0)
                   (> (dist2d (car stg-pt) (cdr stg-pt) 56.5 32.5) 40.0)
                   (> (dist2d (car stg-pt) (cdr stg-pt) 115.0 95.0) 20.0))
              (format "stg-pt=~a exp-5th=(~a,~a)" stg-pt exp-5th-ax exp-5th-ay))

  ;; Check 8: `pick-safe-fallback-point` pulls back toward live 5th spine rather than dead Main/Nat
  (define fb-pt
    (pick-safe-fallback-point
     #:domain 'ground
     #:group-x 108.0 #:group-y 74.0
     #:threat-x 145.0 #:threat-y 135.0
     #:severity 'muster
     #:ally-ths five-ths
     #:ally-buildings five-ths
     #:mineral-patches patches-5base-mined-out
     #:enemy-units (list (mk-u 901 'stalker 145.0 135.0))
     #:base-x 32.5 #:base-y 32.5 #:nat-x 56.5 #:nat-y 32.5))
  (check-true "p2-08-pick-safe-fallback-point-guards-live-5th-spine"
              (and (< (dist2d (car fb-pt) (cdr fb-pt) 98.0 62.0) 14.0)
                   (> (dist2d (car fb-pt) (cdr fb-pt) 32.5 32.5) 55.0))
              (format "fb-pt=~a" fb-pt))

  ;; Check 9: `compute-defensive-pre-arc-pt` in `concave-positioning.rkt` uses active-mining spine fallback
  ;; both when anchor-x/y are omitted (#f) AND when anchor-x/y point to depleted Natural (56.5, 32.5)!
  (define stalker-u (mk-u 201 'stalker 70.0 50.0 #:hp 80.0 #:shield 80.0))
  (define-values (arc-x1 arc-y1)
    (compute-defensive-pre-arc-pt
     #f stalker-u
     #:facing-x 167.5 #:facing-y 167.5
     #:slot-index 2 #:slot-total 5
     #:ally-ths five-ths
     #:mineral-patches patches-5base-mined-out))
  (define-values (arc-x2 arc-y2)
    (compute-defensive-pre-arc-pt
     #f stalker-u
     #:anchor-x 56.5 #:anchor-y 32.5
     #:facing-x 167.5 #:facing-y 167.5
     #:slot-index 2 #:slot-total 5
     #:ally-ths five-ths
     #:mineral-patches patches-5base-mined-out))
  (define-values (arc-leg-x arc-leg-y)
    (compute-defensive-pre-arc-pt
     #f stalker-u
     #:anchor-x 56.5 #:anchor-y 32.5
     #:facing-x 167.5 #:facing-y 167.5
     #:slot-index 2 #:slot-total 5))
  (check-true "p2-09-concave-defensive-pre-arc-shifts-to-5th-spine-and-keeps-legacy-default"
              (and arc-x1 arc-y1
                   (< (dist2d arc-x1 arc-y1 exp-5th-ax exp-5th-ay) 12.0)
                   (< (dist2d arc-x2 arc-y2 exp-5th-ax exp-5th-ay) 12.0)
                   (< (dist2d arc-leg-x arc-leg-y 56.5 32.5) 12.0))
              (format "arc1=(~a,~a) arc2=(~a,~a) leg=(~a,~a)"
                      arc-x1 arc-y1 arc-x2 arc-y2 arc-leg-x arc-leg-y))

  ;; Check 10: `evaluate-tactical-operation` & `compute-mass-stage-rally-plan` ('stage-contain & 'defend-perimeter)
  (define army-12
    (for/list ([i (in-range 12)])
      (mk-u (+ 300 i) 'stalker (+ 96.0 (* 0.4 i)) 60.0 #:hp 80.0 #:shield 80.0)))
  (define big-fog-owm
    (owm-control-signals
     4 4 4 #f #f #f #f 6 6 1600 600 24000 9000
     70 0 10 10 8 0 0 #f #f #f 0.0 #f #f
     60 6000 60 6000 4 #f #f 0 0 0 0 'MacroStandard))
  (define op-spine-hold
    (evaluate-tactical-operation
     #:frame (SC2-SECONDS->FRAMES 900)
     #:race 'Protoss #:live-obs? #t
     #:combat-units army-12 #:enemy-units '()
     #:ally-buildings five-ths
     #:ally-ths five-ths
     #:mineral-patches patches-5base-mined-out
     #:owm-signals big-fog-owm
     #:base-x 32.5 #:base-y 32.5 #:nat-x 56.5 #:nat-y 32.5
     #:enemy-x 167.5 #:enemy-y 167.5))
  (define-values (ms-x ms-y _ms-cmd _ms-cands)
    (compute-mass-stage-rally-plan
     #:combat-units army-12 #:enemy-units '()
     #:enemy-within-14-of-th? #f #:live-owned-townhalls 5
     #:base-x 32.5 #:base-y 32.5 #:nat-x 56.5 #:nat-y 32.5 #:third-x 32.5 #:third-y 72.5
     #:enemy-x 167.5 #:enemy-y 167.5
     #:ally-ths five-ths #:mineral-patches patches-5base-mined-out))
  (define-values (dp-x dp-y _dp-cmd _dp-cands)
    (compute-mass-stage-rally-plan
     #:combat-units army-12
     #:enemy-units (list (mk-u 990 'zealot 102.0 65.0 #:hp 100.0 #:shield 50.0))
     #:enemy-within-14-of-th? #t #:live-owned-townhalls 5
     #:base-x 32.5 #:base-y 32.5 #:nat-x 56.5 #:nat-y 32.5 #:third-x 32.5 #:third-y 72.5
     #:enemy-x 167.5 #:enemy-y 167.5
     #:ally-ths five-ths #:mineral-patches patches-5base-mined-out))
  (define reg-pt (tactical-op-plan-regroup-pt op-spine-hold))
  (check-true "p2-10-op-controller-and-mass-stage-rally-use-5th-base-spine"
              (and (pair? reg-pt)
                   (< (dist2d (car reg-pt) (cdr reg-pt) exp-5th-ax exp-5th-ay) 0.5)
                   (< (dist2d ms-x ms-y exp-5th-ax exp-5th-ay) 0.5)
                   (< (dist2d dp-x dp-y 98.0 62.0) 8.0))
              (format "reg=~a ms=(~a,~a) dp=(~a,~a)" reg-pt ms-x ms-y dp-x dp-y)))

;; =============================================================================
;; 2. Upgrade #6A: Pre-200 Tier-3 Convergence Hold (Checks 11..16)
;; =============================================================================
(printf "[2/3] Testing Pre-200 Tier-3 Convergence Hold (135-190 supply, <=30s ETA)...\n")
(let ()
  (define home-3ths
    (list (mk-th 10 'hatchery 32.5 32.5)
          (mk-th 11 'lair 56.5 32.5)
          (mk-th 12 'hatchery 32.5 72.5)))

  ;; Check 11: `compute-t3-convergence-eta-sec` across all 9 T3 tech roots + Lair/Spire morph orders
  (define eta-empty (compute-t3-convergence-eta-sec home-3ths))
  (define eta-ucav
    (compute-t3-convergence-eta-sec
     (cons (mk-u 20 'ultralisk-cavern 36.0 36.0 #:bp 0.60) home-3ths))) ;; 0.40 * 46 = 18.4s
  (define eta-fbeacon
    (compute-t3-convergence-eta-sec
     (list (mk-u 21 'fleet-beacon 36.0 36.0 #:bp 0.50)))) ;; 0.50 * 43 = 21.5s
  (define eta-lair-morph
    (compute-t3-convergence-eta-sec
     (list (hasheq 'id 22 'type 'lair 'build-progress 1.0
                   'orders (list (hasheq 'ability-id 1218 'progress 0.70)))))) ;; 0.30 * 71 = 21.3s
  (define eta-all-9-ok?
    (for/and ([sym (in-list '(hive ultralisk-cavern lurker-den greater-spire
                              fleet-beacon robotics-bay templar-archive
                              ghost-academy fusion-core))])
      (define e (compute-t3-convergence-eta-sec (list (mk-u 99 sym 40.0 40.0 #:bp 0.75))))
      (and (real? e) (> e 0.0) (< e 20.0))))
  (check-true "p2-11-compute-t3-convergence-eta-sec-all-9-roots-and-morphs"
              (and (infinite? eta-empty)
                   (> eta-ucav 18.0) (< eta-ucav 19.0)
                   (> eta-fbeacon 21.0) (< eta-fbeacon 22.0)
                   (> eta-lair-morph 21.0) (< eta-lair-morph 22.0)
                   eta-all-9-ok?)
              (format "empty=~a ucav=~a fb=~a morph=~a all9=~a"
                      eta-empty eta-ucav eta-fbeacon eta-lair-morph eta-all-9-ok?))

  ;; Mid-map 1.12x army (`45` Stalkers vs `40` Stalkers at mid-map `(105, 105)` vs `(138, 138)`, > 38t from THs)
  (define ally-45
    (for/list ([i (in-range 45)])
      (mk-u (+ 400 i) 'stalker (+ 102.0 (* 0.2 i)) 102.0 #:hp 80.0 #:shield 80.0)))
  (define enemy-40
    (for/list ([i (in-range 40)])
      (mk-u (+ 700 i) 'stalker (+ 140.0 (* 0.2 i)) 140.0 #:hp 80.0 #:shield 80.0)))

  ;; Check 12: 158 supply (inside 145-175 bleed valley), t3-eta-sec = 18.0s <= 30.0s -> holds main army, allows harass!
  (define p-t3-hold
    (evaluate-tactical-operation
     #:frame (SC2-SECONDS->FRAMES 480)
     #:race 'Protoss #:live-obs? #t
     #:combat-units ally-45 #:enemy-units enemy-40
     #:ally-buildings home-3ths
     #:supply-used 158
     #:t3-convergence-eta-sec 18.0
     #:base-x 32.5 #:base-y 32.5 #:nat-x 56.5 #:nat-y 32.5
     #:enemy-x 167.5 #:enemy-y 167.5))
  (check-true "p2-12-t3-convergence-hold-suppresses-50-50-bleed-and-allows-harass"
              (and (eq? (tactical-op-plan-op-mode p-t3-hold) 'pre-arc-hold)
                   (eq? (tactical-op-plan-rationale p-t3-hold) 't3-convergence-hold)
                   (tactical-op-plan-suppress-main-attack? p-t3-hold)
                   (tactical-op-plan-delay-harass-allowed? p-t3-hold))
              (format "mode=~a rat=~a sup=~a har=~a"
                      (tactical-op-plan-op-mode p-t3-hold)
                      (tactical-op-plan-rationale p-t3-hold)
                      (tactical-op-plan-suppress-main-attack? p-t3-hold)
                      (tactical-op-plan-delay-harass-allowed? p-t3-hold)))

  ;; Check 13: Auto-derived T3 ETA from in-progress `ultralisk-cavern` in `ally-buildings` at 165 supply
  (define p-t3-auto
    (evaluate-tactical-operation
     #:frame (SC2-SECONDS->FRAMES 480)
     #:race 'Zerg #:live-obs? #t
     #:combat-units ally-45 #:enemy-units enemy-40
     #:ally-buildings (cons (mk-u 25 'ultralisk-cavern 36.0 36.0 #:bp 0.60) home-3ths)
     #:supply-used 165
     #:base-x 32.5 #:base-y 32.5 #:nat-x 56.5 #:nat-y 32.5
     #:enemy-x 167.5 #:enemy-y 167.5))
  (check-true "p2-13-t3-convergence-auto-detects-in-progress-t3-structure"
              (and (eq? (tactical-op-plan-op-mode p-t3-auto) 'pre-arc-hold)
                   (eq? (tactical-op-plan-rationale p-t3-auto) 't3-convergence-hold))
              (format "mode=~a rat=~a"
                      (tactical-op-plan-op-mode p-t3-auto)
                      (tactical-op-plan-rationale p-t3-auto)))

  ;; Check 14: Negative Guards -- ETA > 30s (42s), completed T3 (+inf.0), < 135 supply (120), or > 190 supply (196) commit!
  (define p-t3-far-eta
    (evaluate-tactical-operation
     #:frame (SC2-SECONDS->FRAMES 480) #:race 'Protoss #:live-obs? #t
     #:combat-units ally-45 #:enemy-units enemy-40 #:ally-buildings home-3ths
     #:supply-used 158 #:t3-convergence-eta-sec 42.0
     #:base-x 32.5 #:base-y 32.5 #:nat-x 56.5 #:nat-y 32.5))
  (define p-t3-low-sup
    (evaluate-tactical-operation
     #:frame (SC2-SECONDS->FRAMES 480) #:race 'Protoss #:live-obs? #t
     #:combat-units ally-45 #:enemy-units enemy-40 #:ally-buildings home-3ths
     #:supply-used 120 #:t3-convergence-eta-sec 15.0
     #:base-x 32.5 #:base-y 32.5 #:nat-x 56.5 #:nat-y 32.5))
  (define p-t3-max-sup
    (evaluate-tactical-operation
     #:frame (SC2-SECONDS->FRAMES 480) #:race 'Protoss #:live-obs? #t
     #:combat-units ally-45 #:enemy-units enemy-40 #:ally-buildings home-3ths
     #:supply-used 196 #:t3-convergence-eta-sec 15.0
     #:base-x 32.5 #:base-y 32.5 #:nat-x 56.5 #:nat-y 32.5))
  (check-true "p2-14-NEG-t3-hold-inactive-outside-30s-or-135-190-supply-window"
              (and (eq? (tactical-op-plan-op-mode p-t3-far-eta) 'commit-push)
                   (eq? (tactical-op-plan-op-mode p-t3-low-sup) 'commit-push)
                   (eq? (tactical-op-plan-op-mode p-t3-max-sup) 'commit-push))
              (format "far=~a low=~a max=~a"
                      (tactical-op-plan-op-mode p-t3-far-eta)
                      (tactical-op-plan-op-mode p-t3-low-sup)
                      (tactical-op-plan-op-mode p-t3-max-sup)))

  ;; Check 15: Override 1 (>= 1.45x EHP Crush Advantage) commits immediately even at 160 supply & 12s T3 ETA!
  (define enemy-28 ;; 45 / 28 = 1.607x >= 1.45x EHP!
    (take enemy-40 28))
  (define p-t3-crush
    (evaluate-tactical-operation
     #:frame (SC2-SECONDS->FRAMES 480) #:race 'Protoss #:live-obs? #t
     #:combat-units ally-45 #:enemy-units enemy-28 #:ally-buildings home-3ths
     #:supply-used 160 #:t3-convergence-eta-sec 12.0
     #:base-x 32.5 #:base-y 32.5 #:nat-x 56.5 #:nat-y 32.5))
  (check-true "p2-15-t3-hold-overridden-by-1.45x-ehp-crush-advantage"
              (and (eq? (tactical-op-plan-op-mode p-t3-crush) 'commit-push)
                   (not (tactical-op-plan-suppress-main-attack? p-t3-crush)))
              (format "mode=~a rat=~a"
                      (tactical-op-plan-op-mode p-t3-crush)
                      (tactical-op-plan-rationale p-t3-crush)))

  ;; Check 16: Override 2 (<= 38t Home-Defense Override) cancels T3 hold both at 20t (defend-home) & 34t (<=38t)!
  (define enemy-home-20t
    (for/list ([i (in-range 40)])
      (mk-u (+ 800 i) 'stalker (+ 72.0 (* 0.1 i)) 32.5 #:hp 80.0 #:shield 80.0))) ;; ~16t from Nat (56.5, 32.5)
  (define enemy-home-34t
    (for/list ([i (in-range 40)])
      (mk-u (+ 850 i) 'stalker (+ 88.0 (* 0.1 i)) 32.5 #:hp 80.0 #:shield 80.0))) ;; ~32t from Nat (<= 38t!)
  (define p-t3-home-20t
    (evaluate-tactical-operation
     #:frame (SC2-SECONDS->FRAMES 480) #:race 'Protoss #:live-obs? #t
     #:combat-units ally-45 #:enemy-units enemy-home-20t #:ally-buildings home-3ths
     #:supply-used 160 #:t3-convergence-eta-sec 14.0
     #:base-x 32.5 #:base-y 32.5 #:nat-x 56.5 #:nat-y 32.5))
  (define p-t3-home-34t
    (evaluate-tactical-operation
     #:frame (SC2-SECONDS->FRAMES 480) #:race 'Protoss #:live-obs? #t
     #:combat-units ally-45 #:enemy-units enemy-home-34t #:ally-buildings home-3ths
     #:supply-used 160 #:t3-convergence-eta-sec 14.0
     #:base-x 32.5 #:base-y 32.5 #:nat-x 56.5 #:nat-y 32.5))
  (check-true "p2-16-t3-hold-overridden-when-home-38t-under-attack"
              (and (eq? (tactical-op-plan-op-mode p-t3-home-20t) 'defend-home)
                   (not (eq? (tactical-op-plan-rationale p-t3-home-34t) 't3-convergence-hold))
                   (not (tactical-op-plan-suppress-main-attack? p-t3-home-34t)))
              (format "20t=~a 34t-mode=~a 34t-rat=~a"
                      (tactical-op-plan-op-mode p-t3-home-20t)
                      (tactical-op-plan-op-mode p-t3-home-34t)
                      (tactical-op-plan-rationale p-t3-home-34t))))

;; =============================================================================
;; 3. Upgrade #6B: Split-Map Economic-Horizon Asymmetry Law (Checks 17..24)
;; =============================================================================
(printf "[3/3] Testing Split-Map Economic-Horizon Asymmetry Law...\n")
(let ()
  (define five-ths
    (list (mk-th 10 'nexus 32.5 32.5 #:harv 0)
          (mk-th 11 'nexus 56.5 32.5 #:harv 0)
          (mk-th 12 'nexus 32.5 72.5 #:harv 2)
          (mk-th 13 'nexus 82.5 36.5 #:harv 14)
          (mk-th 14 'nexus 98.0 62.0 #:harv 16)))
  (define frontier-5th
    (compute-active-mining-spine-anchor five-ths 167.5 167.5))

  (define ally-46 ;; 46 / 40 = 1.15x EHP (< 1.35x, >= 0.92x)
    (for/list ([i (in-range 46)])
      (mk-u (+ 500 i) 'stalker (+ 102.0 (* 0.2 i)) 80.0 #:hp 80.0 #:shield 80.0)))
  (define ally-58 ;; 58 / 40 = 1.45x EHP (>= 1.35x)
    (for/list ([i (in-range 58)])
      (mk-u (+ 500 i) 'stalker (+ 102.0 (* 0.2 i)) 80.0 #:hp 80.0 #:shield 80.0)))
  (define ally-38 ;; 38 / 40 = 0.95x EHP (>= 0.92x)
    (take ally-46 38))
  (define ally-30 ;; 30 / 40 = 0.75x EHP (< 0.92x)
    (take ally-46 30))
  (define enemy-40
    (for/list ([i (in-range 40)])
      (mk-u (+ 900 i) 'stalker (+ 142.0 (* 0.2 i)) 142.0 #:hp 80.0 #:shield 80.0)))

  ;; Check 17: Ahead on Map Resources (eco-horizon-ratio = 1.40 >= 1.25, active-bases = 5) at 1.15x EHP & 188 supply
  ;; holds in pre-arc-hold anchored on our 5th-base mining frontier instead of throwing into enemy chokes!
  (define p-eco-lead-hold
    (evaluate-tactical-operation
     #:frame (SC2-SECONDS->FRAMES 960)
     #:race 'Protoss #:live-obs? #t
     #:combat-units ally-46 #:enemy-units enemy-40
     #:ally-buildings five-ths #:ally-ths five-ths
     #:supply-used 188
     #:eco-horizon-ratio 1.40
     #:active-bases 5
     #:base-x 32.5 #:base-y 32.5 #:nat-x 56.5 #:nat-y 32.5
     #:enemy-x 167.5 #:enemy-y 167.5))
  (define lead-anchor (tactical-op-plan-pre-arc-anchor-pt p-eco-lead-hold))
  (check-true "p2-17-split-map-eco-leader-1.40-holds-below-1.35x-at-mining-frontier"
              (and (eq? (tactical-op-plan-op-mode p-eco-lead-hold) 'pre-arc-hold)
                   (eq? (tactical-op-plan-rationale p-eco-lead-hold) 'split-map-eco-lead-contain)
                   (tactical-op-plan-suppress-main-attack? p-eco-lead-hold)
                   (pair? lead-anchor)
                   (< (dist2d (car lead-anchor) (cdr lead-anchor) (car frontier-5th) (cdr frontier-5th)) 0.5))
              (format "mode=~a rat=~a anchor=~a"
                      (tactical-op-plan-op-mode p-eco-lead-hold)
                      (tactical-op-plan-rationale p-eco-lead-hold)
                      lead-anchor))

  ;; Check 18: Ahead on Map Resources WITH >= 1.35x superiority (1.45x EHP) commits cleanly!
  (define p-eco-lead-crush
    (evaluate-tactical-operation
     #:frame (SC2-SECONDS->FRAMES 960)
     #:race 'Protoss #:live-obs? #t
     #:combat-units ally-58 #:enemy-units enemy-40
     #:ally-buildings five-ths #:ally-ths five-ths
     #:supply-used 194
     #:eco-horizon-ratio 1.40
     #:active-bases 5
     #:base-x 32.5 #:base-y 32.5 #:nat-x 56.5 #:nat-y 32.5
     #:enemy-x 167.5 #:enemy-y 167.5))
  (check-true "p2-18-split-map-eco-leader-commits-when-army-ge-1.35x"
              (and (eq? (tactical-op-plan-op-mode p-eco-lead-crush) 'commit-push)
                   (not (tactical-op-plan-suppress-main-attack? p-eco-lead-crush)))
              (format "mode=~a rat=~a"
                      (tactical-op-plan-op-mode p-eco-lead-crush)
                      (tactical-op-plan-rationale p-eco-lead-crush)))

  ;; Check 19: Ahead on Map Resources under <= 38t home attack defends immediately!
  (define p-eco-lead-defend
    (evaluate-tactical-operation
     #:frame (SC2-SECONDS->FRAMES 960)
     #:race 'Protoss #:live-obs? #t
     #:combat-units ally-46
     #:enemy-units (list (mk-u 991 'stalker 96.0 60.0 #:hp 80.0 #:shield 80.0))
     #:ally-buildings five-ths #:ally-ths five-ths
     #:supply-used 188 #:eco-horizon-ratio 1.40 #:active-bases 5
     #:base-x 32.5 #:base-y 32.5 #:nat-x 56.5 #:nat-y 32.5))
  (check-true "p2-19-split-map-eco-leader-defends-when-outer-base-attacked"
              (eq? (tactical-op-plan-op-mode p-eco-lead-defend) 'defend-home)
              (format "mode=~a" (tactical-op-plan-op-mode p-eco-lead-defend)))

  ;; Enemy split-map bases: Main (167.5, 167.5), fortified PF 3rd (135.0, 167.5), soft exposed 5th (165.0, 88.0)
  (define enemy-split-bldgs
    (list (mk-u 1100 'command-center 167.5 167.5 #:hp 1500.0)
          (mk-u 1101 'planetary-fortress 135.0 167.5 #:hp 1500.0)
          (mk-u 1102 'bunker 133.0 165.0 #:hp 400.0)
          (mk-u 1103 'orbital-command 165.0 88.0 #:hp 1500.0)))

  ;; Check 20: Behind on Map Resources (eco-horizon-ratio = 0.74 <= 0.82, supply = 186 >= 180) at 0.95x EHP
  ;; breaks out of fortified choke-hold stall and launches decisive outer-base attack!
  (define p-eco-behind-push
    (evaluate-tactical-operation
     #:frame (SC2-SECONDS->FRAMES 960)
     #:race 'Protoss #:live-obs? #t
     #:combat-units ally-38 #:enemy-units enemy-40
     #:ally-buildings five-ths #:enemy-buildings enemy-split-bldgs
     #:supply-used 186
     #:choke-hold-active? #t
     #:enemy-turtle-posterior 0.65
     #:eco-horizon-ratio 0.74
     #:active-bases 4
     #:base-x 32.5 #:base-y 32.5 #:nat-x 56.5 #:nat-y 32.5
     #:enemy-x 167.5 #:enemy-y 167.5))
  (check-true "p2-20-split-map-eco-behind-breaks-stall-at-0.95x-ehp-and-186-supply"
              (and (eq? (tactical-op-plan-op-mode p-eco-behind-push) 'commit-push)
                   (eq? (tactical-op-plan-rationale p-eco-behind-push) 'split-map-anti-starvation-push)
                   (not (tactical-op-plan-suppress-main-attack? p-eco-behind-push)))
              (format "mode=~a rat=~a"
                      (tactical-op-plan-op-mode p-eco-behind-push)
                      (tactical-op-plan-rationale p-eco-behind-push)))

  ;; Check 21: Anti-starvation push targets softest/unfortified outer enemy expansion (165.0, 88.0), skipping PF!
  (define redir-pt (tactical-op-plan-redirect-target-pt p-eco-behind-push))
  (check-true "p2-21-split-map-eco-behind-targets-softest-outer-enemy-expansion"
              (and (pair? redir-pt)
                   (< (dist2d (car redir-pt) (cdr redir-pt) 165.0 88.0) 1.0))
              (format "redir-pt=~a" redir-pt))

  ;; Check 22: Negative Guard -- Behind on resources at 184 supply with < 0.92x EHP (0.75x) does NOT suicide!
  (define p-eco-behind-weak
    (evaluate-tactical-operation
     #:frame (SC2-SECONDS->FRAMES 960)
     #:race 'Protoss #:live-obs? #t
     #:combat-units ally-30 #:enemy-units enemy-40
     #:ally-buildings five-ths #:enemy-buildings enemy-split-bldgs
     #:supply-used 184
     #:choke-hold-active? #t
     #:eco-horizon-ratio 0.74
     #:active-bases 4
     #:base-x 32.5 #:base-y 32.5 #:nat-x 56.5 #:nat-y 32.5
     #:enemy-x 167.5 #:enemy-y 167.5))
  (check-true "p2-22-NEG-split-map-eco-behind-holds-when-ehp-below-0.92x"
              (and (not (eq? (tactical-op-plan-op-mode p-eco-behind-weak) 'commit-push))
                   (tactical-op-plan-suppress-main-attack? p-eco-behind-weak))
              (format "mode=~a rat=~a"
                      (tactical-op-plan-op-mode p-eco-behind-weak)
                      (tactical-op-plan-rationale p-eco-behind-weak)))

  ;; Check 23: Negative Guard -- Behind on resources at 188 supply with home 38t threatened defends home first!
  (define p-eco-behind-home-atk
    (evaluate-tactical-operation
     #:frame (SC2-SECONDS->FRAMES 960)
     #:race 'Protoss #:live-obs? #t
     #:combat-units ally-38
     #:enemy-units (list (mk-u 995 'stalker 95.0 60.0 #:hp 80.0 #:shield 80.0))
     #:ally-buildings five-ths #:enemy-buildings enemy-split-bldgs
     #:supply-used 188 #:eco-horizon-ratio 0.72 #:active-bases 4
     #:base-x 32.5 #:base-y 32.5 #:nat-x 56.5 #:nat-y 32.5
     #:enemy-x 167.5 #:enemy-y 167.5))
  (check-true "p2-23-NEG-split-map-eco-behind-defends-home-38t-before-counter-pushing"
              (eq? (tactical-op-plan-op-mode p-eco-behind-home-atk) 'defend-home)
              (format "mode=~a" (tactical-op-plan-op-mode p-eco-behind-home-atk)))

  ;; Check 24: Early-game Negative Guard -- < 4 bases AND < 600s frame ignores split-map asymmetry!
  (define p-early-no-split
    (evaluate-tactical-operation
     #:frame (SC2-SECONDS->FRAMES 360)
     #:race 'Protoss #:live-obs? #t
     #:combat-units ally-46 #:enemy-units enemy-40
     #:ally-buildings (take five-ths 2)
     #:supply-used 110
     #:eco-horizon-ratio 1.50
     #:active-bases 2
     #:base-x 32.5 #:base-y 32.5 #:nat-x 56.5 #:nat-y 32.5
     #:enemy-x 167.5 #:enemy-y 167.5))
  (check-true "p2-24-NEG-split-map-asymmetry-inactive-before-4bases-and-600s"
              (eq? (tactical-op-plan-op-mode p-early-no-split) 'commit-push)
              (format "mode=~a rat=~a"
                      (tactical-op-plan-op-mode p-early-no-split)
                      (tactical-op-plan-rationale p-early-no-split))))

(printf "=== L92P2 Spine & Posture Suite: ~a PASS, ~a FAIL ===\n" pass-cnt fail-cnt)
(when (> fail-cnt 0)
  (exit 1))
