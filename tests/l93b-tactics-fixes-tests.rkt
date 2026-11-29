#lang racket/base

;; =============================================================================
;; `tests/l93b-tactics-fixes-tests.rkt`
;; Loop 93B Lane 3 Tactics Fixes Verification Suite:
;;   T1: Open-field Warp Prism unload (gate mobile-AA detour on workers/buildings)
;;   T2: Nydus Worm / Phasing Prism / Proxy Static-D home-breach immediate recall
;;       (`operation-controller.rkt`) + emerging Nydus focus-fire (`unit-combat-micro.rkt`)
;;   T3: Raising lowered wall Depot forward-attack guard (`unit-combat-micro.rkt`)
;;   T4: Living Raven <= 5.0t mineral-line cloak/shimmer/unseen-worker-damage closure
;;       (`stealth-shimmer-response.rkt` + `mode-and-stealth-safety.rkt`, L66 intact)
;; =============================================================================

(require racket/list
         racket/math
         racket/set
         "../lib/sc2-game-constants.rkt"
         "../lib/perception/frame-perception.rkt"
         "../lib/tactics/transport-drop-micro.rkt"
         "../lib/tactics/operation-controller.rkt"
         "../lib/tactics/unit-combat-micro.rkt"
         "../lib/tactics/stealth-shimmer-response.rkt"
         "../lib/tactics/mode-and-stealth-safety.rkt")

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

(define (dist2d x1 y1 x2 y2)
  (sqrt (+ (sqr (- x1 x2)) (sqr (- y1 y2)))))

(define (mk-u id sym x y
              #:hp [hp 100.0]
              #:max-hp [max-hp hp]
              #:shield [sh 0.0]
              #:max-shield [max-sh sh]
              #:energy [en 50.0]
              #:flying [fly? #f]
              #:cloak [clk 0]
              #:under-attack? [ua? #f]
              #:order-ability-id [oab 0]
              #:structure? [struct? #f]
              #:build-progress [bp 1.0])
  (hasheq 'id id 'tag id 'type sym
          'x (exact->inexact x) 'y (exact->inexact y) 'z 10.0
          'hp (exact->inexact hp) 'health (exact->inexact hp)
          'max-hp (exact->inexact max-hp) 'health-max (exact->inexact max-hp)
          'shield (exact->inexact sh) 'shields (exact->inexact sh)
          'max-shield (exact->inexact max-sh) 'shield-max (exact->inexact max-sh)
          'energy (exact->inexact en)
          'flying fly? 'flying? fly? 'is-flying fly?
          'cloak clk 'cloak-state clk
          'cloaked (or (= clk 1) (= clk 2))
          'is-shimmer? (= clk 1)
          'under-attack? ua?
          'order-ability-id oab
          'structure? struct?
          'build-progress (exact->inexact bp)
          'display-type 1))

(define (mk-info tag utype x y
                 #:flying? [fly? #f]
                 #:burrowed? [bur? #f]
                 #:cloaked? [clk? #f]
                 #:detected? [det? #f]
                 #:energy [en 0.0]
                 #:build-progress [bp 1.0]
                 #:order-ability-id [ab 0]
                 #:order-target-x [otx #f]
                 #:order-target-y [oty #f]
                 #:structure? [struct? #f]
                 #:worker? [wrk? #f]
                 #:townhall? [th? #f]
                 #:combat? [cmb? #f])
  (ms-unit-info tag utype (exact->inexact x) (exact->inexact y)
                0.0 0.0 0.5 fly? bur? clk? det?
                (exact->inexact en) (exact->inexact bp)
                ab otx oty struct? wrk? th? cmb?))

(printf "=== Loop 93B Lane 3 Tactics Fixes Test Suite ===\n")

;; -----------------------------------------------------------------------------
;; T1: Open-Field Warp Prism Unload Fix (`transport-drop-micro.rkt`)
;; -----------------------------------------------------------------------------
(let ()
  (define e-hydras
    (list (mk-u 501 'hydralisk 80.0 80.0 #:hp 90.0)
          (mk-u 502 'hydralisk 81.0 80.5 #:hp 90.0)))
  (define-values (nx-open ny-open safe-open?)
    (compute-safe-raid-drop-waypoint 76.0 80.0 80.0 80.0 '() e-hydras '()))
  (check-test "T1a: Open-field drop (0 workers, 0 buildings, 0 static AA) skips mobile-AA flank detour"
              (and safe-open?
                   (< (dist2d nx-open ny-open 80.0 80.0) 0.05))
              (format "nav=(~a,~a) safe=~a" nx-open ny-open safe-open?))

  ;; With mineral-line workers/buildings behind Hydras, mobile-AA flank detour still engages
  (define e-drones (list (mk-u 510 'drone 88.0 80.0 #:hp 40.0)))
  (define e-hatch  (list (mk-u 511 'hatchery 88.0 80.0 #:hp 1500.0 #:structure? #t)))
  (define-values (nx-raid ny-raid _safe-raid?)
    (compute-safe-raid-drop-waypoint 74.0 80.0 88.0 80.0 e-drones e-hydras e-hatch))
  (check-test "T1b: Mineral-line raid with workers/buildings retains mobile-AA flank detour"
              (> (abs (- ny-raid 80.0)) 0.5)
              (format "nav=(~a,~a)" nx-raid ny-raid)))

;; -----------------------------------------------------------------------------
;; T2: Nydus Main-Breach Immediate Recall + Emerging Nydus Focus-Fire
;; -----------------------------------------------------------------------------
(let ()
  (define z-ths
    (list (mk-u 10 'hatchery 155.0 133.0 #:hp 1500.0 #:structure? #t)
          (mk-u 11 'hatchery 130.0 133.0 #:hp 1500.0 #:structure? #t)))
  (define roaches-5
    (for/list ([i (in-range 5)])
      (mk-u (+ 100 i) 'roach (+ 121.0 (* 0.5 i)) 111.0 #:hp 145.0)))
  (define nydus-in-main
    (mk-u 901 'nydus-canal 142.0 144.0 #:hp 200.0 #:structure? #t #:build-progress 0.35))
  (define f0 (SC2-SECONDS->FRAMES 375))

  (define op-nydus
    (evaluate-tactical-operation
     #:frame f0 #:race 'Zerg
     #:combat-units roaches-5 #:enemy-units '()
     #:ally-buildings z-ths #:enemy-buildings (list nydus-in-main)
     #:base-x 155.0 #:base-y 133.0 #:nat-x 130.0 #:nat-y 133.0
     #:enemy-x 42.0 #:enemy-y 40.0
     #:state (make-tactical-op-state)))
  (define rpt (tactical-op-plan-regroup-pt op-nydus))
  (check-test "T2a: Emerging Nydus Worm <= 32t of owned TH triggers immediate defend-home recall"
              (and (eq? (tactical-op-plan-op-mode op-nydus) 'defend-home)
                   (eq? (tactical-op-plan-rationale op-nydus) 'home-defense-commit)
                   (not (tactical-op-plan-delay-harass-allowed? op-nydus))
                   (pair? rpt)
                   (< (dist2d (car rpt) (cdr rpt) 142.0 144.0) 1.0))
              (format "mode=~a reason=~a rpt=~a"
                      (tactical-op-plan-op-mode op-nydus)
                      (tactical-op-plan-rationale op-nydus) rpt))

  (define prism-main (mk-u 902 'warp-prism-phasing 146.0 138.0 #:hp 80.0 #:shield 100.0 #:flying #t))
  (define op-prism
    (evaluate-tactical-operation
     #:frame f0 #:race 'Zerg
     #:combat-units roaches-5 #:enemy-units (list prism-main)
     #:ally-buildings z-ths #:enemy-buildings '()
     #:base-x 155.0 #:base-y 133.0 #:nat-x 130.0 #:nat-y 133.0
     #:enemy-x 42.0 #:enemy-y 40.0
     #:state (make-tactical-op-state)))
  (define far-nydus (mk-u 904 'nydus-canal 50.0 45.0 #:hp 200.0 #:structure? #t))
  (define op-far-nydus
    (evaluate-tactical-operation
     #:frame f0 #:race 'Zerg
     #:combat-units roaches-5 #:enemy-units '()
     #:ally-buildings z-ths #:enemy-buildings (list far-nydus)
     #:base-x 155.0 #:base-y 133.0 #:nat-x 130.0 #:nat-y 133.0
     #:enemy-x 42.0 #:enemy-y 40.0
     #:state (make-tactical-op-state)))
  (check-test "T2b: Phasing Prism triggers defend-home; far enemy-base Nydus does not"
              (and (eq? (tactical-op-plan-op-mode op-prism) 'defend-home)
                   (not (eq? (tactical-op-plan-op-mode op-far-nydus) 'defend-home)))
              (format "prism=~a far=~a"
                      (tactical-op-plan-op-mode op-prism)
                      (tactical-op-plan-op-mode op-far-nydus)))

  (define (run-nydus-ucm use-fp?)
    (define acts '())
    (define roaches-near
      (for/list ([i (in-range 4)])
        (mk-u (+ 120 i) 'roach (+ 145.0 (* 0.5 i)) 136.0 #:hp 145.0)))
    (define e-queen (mk-u 910 'queen 143.0 139.0 #:hp 175.0))
    (define obs (hasheq 'race 'Zerg 'frame 8400 'map-width 180.0 'map-height 180.0
                        'ally-units roaches-near 'ally-buildings z-ths
                        'enemy-units (list e-queen) 'enemy-buildings (list nydus-in-main)
                        'base-x 155.0 'base-y 133.0 'nat-x 130.0 'nat-y 133.0))
    (define fp (and use-fp? (build-frame-perception 8400 roaches-near z-ths (list e-queen) (list nydus-in-main) #:race 'Zerg)))
    (run-unit-combat-micro!
     (make-combat-micro-ctx
      #:obs obs #:fp fp #:frame 8400 #:live-obs? #t #:live-upgrades-tracked? #t
      #:base-x 155.0 #:base-y 133.0 #:nat-x 130.0 #:nat-y 133.0
      #:ally-units roaches-near #:combat-units roaches-near #:ally-bldgs z-ths
      #:enemy-units (list e-queen) #:enemy-bldgs (list nydus-in-main)
      #:engagement-enemies (list e-queen nydus-in-main)
      #:emit! (lambda (a) (set! acts (cons a acts)))
      #:emit-preserved! (lambda (a) (set! acts (cons a acts)))))
    (reverse acts))
  (define nw-fp (run-nydus-ucm #t))
  (define nw-no (run-nydus-ucm #f))
  (define nw-atks
    (count (lambda (a) (and (pair? a) (eq? (car a) 'attack-unit) (= (caddr a) 901))) nw-fp))
  (check-test "T2c: Nearby defenders target-fire emerging home Nydus Worm (fp/#f parity)"
              (and (= nw-atks 4) (equal? nw-fp nw-no))
              (format "nw-atks=~a parity=~a" nw-atks (equal? nw-fp nw-no))))

;; -----------------------------------------------------------------------------
;; T3: Raising Wall Depot Forward-Attack Guard (`unit-combat-micro.rkt`)
;; -----------------------------------------------------------------------------
(let ()
  (define (run-depot-ucm marines bldgs enemies #:use-fp? [use-fp? #t])
    (define acts '())
    (define obs (hasheq 'race 'Terran 'frame 1200 'map-width 180.0 'map-height 180.0
                        'ally-units marines 'ally-buildings bldgs 'enemy-units enemies
                        'base-x 32.0 'base-y 32.0 'nat-x 56.0 'nat-y 32.0))
    (define fp (and use-fp? (build-frame-perception 1200 marines bldgs enemies '() #:race 'Terran)))
    (run-unit-combat-micro!
     (make-combat-micro-ctx
      #:obs obs #:fp fp #:frame 1200 #:live-obs? #t #:live-upgrades-tracked? #t
      #:base-x 32.0 #:base-y 32.0 #:nat-x 56.0 #:nat-y 32.0
      #:ally-units marines #:combat-units marines #:ally-bldgs bldgs
      #:enemy-units enemies #:enemy-bldgs '()
      #:engagement-enemies enemies
      #:emit! (lambda (a) (set! acts (cons a acts)))
      #:emit-preserved! (lambda (a) (set! acts (cons a acts)))))
    (reverse acts))
  (define cc (mk-u 300 'command-center 32.0 32.0 #:hp 1500.0 #:structure? #t))
  (define dep-low (mk-u 301 'supply-depot-lowered 46.0 46.0 #:hp 400.0 #:structure? #t))
  (define m-on-foot (mk-u 310 'marine 45.2 45.6 #:hp 45.0))
  (define m-behind  (mk-u 311 'marine 42.0 42.0 #:hp 45.0))
  (define m-in-rng  (mk-u 312 'marine 44.5 47.0 #:hp 45.0))
  (define lings-near
    (list (mk-u 390 'zergling 48.2 47.5 #:hp 35.0)
          (mk-u 391 'zergling 48.8 48.0 #:hp 35.0)))
  (define a-fp (run-depot-ucm (list m-on-foot m-behind m-in-rng) (list cc dep-low) lings-near #:use-fp? #t))
  (define a-no (run-depot-ucm (list m-on-foot m-behind m-in-rng) (list cc dep-low) lings-near #:use-fp? #f))
  (define foot-mv (findf (lambda (a) (and (pair? a) (eq? (car a) 'move) (eqv? (cadr a) 310))) a-fp))
  (define beh-hp  (findf (lambda (a) (and (pair? a) (eq? (car a) 'hold-position) (eqv? (cadr a) 311))) a-fp))
  (define inrng-hp (findf (lambda (a) (and (pair? a) (eq? (car a) 'hold-position) (eqv? (cadr a) 312))) a-fp))
  (check-test "T3a: Lowered wall Depot steps overlapping Marine back, holds out-of-range crossing defender, frees in-range shooter (fp/#f parity)"
              (and foot-mv (< (caddr foot-mv) 45.0) (< (cadddr foot-mv) 45.0)
                   beh-hp
                   (not inrng-hp)
                   (equal? a-fp a-no))
              (format "acts=~a parity=~a" a-fp (equal? a-fp a-no)))

  ;; Negative guard: raised Depot or lone scout Drone emits 0 wall-raise holds
  (define dep-raised (mk-u 301 'supply-depot 46.0 46.0 #:hp 400.0 #:structure? #t))
  (define lone-drone (list (mk-u 395 'drone 49.0 49.0 #:hp 40.0)))
  (define a-raised (run-depot-ucm (list m-on-foot m-behind) (list cc dep-raised) lings-near))
  (define a-drone  (run-depot-ucm (list m-on-foot m-behind) (list cc dep-low) lone-drone))
  (check-test "T3b: Raised Depot and lone scout Drone emit 0 wall-raise holds"
              (and (not (findf (lambda (a) (and (pair? a) (eq? (car a) 'hold-position))) a-raised))
                   (not (findf (lambda (a) (and (pair? a) (eq? (car a) 'hold-position))) a-drone)))
              (format "raised=~a drone=~a" a-raised a-drone)))

;; -----------------------------------------------------------------------------
;; T4: Living Raven <= 5.0t Mineral-Line Cloak/Shimmer Closure + L66 Invariants
;; -----------------------------------------------------------------------------
(let ()
  (define oc   (mk-u 1001 'orbital-command 38.0 144.0 #:hp 1500.0 #:energy 75.0 #:structure? #t))
  (define scv1 (mk-u 1101 'scv 37.5 144.5 #:hp 45.0))
  (define scv2 (mk-u 1102 'scv 38.5 144.5 #:hp 20.0 #:max-hp 45.0 #:under-attack? #t))
  (define mar1 (mk-u 1201 'marine 38.0 134.0 #:hp 45.0))
  (define rv10 (mk-u 1301 'raven 38.0 134.0 #:hp 140.0 #:energy 50.0 #:flying #t))
  (define dt1  (mk-u 2001 'dark-templar 38.0 144.0 #:hp 120.0 #:cloak 1))

  ;; T4a: `stealth-shimmer-response`: Raven 10t south closes <= 5.0t + doesn't block scan
  (define s-acts
    (execute-shimmer-and-burrow-ripple-response
     (hasheq 'ally-units (list scv1 scv2 mar1 rv10)
             'ally-buildings (list oc)
             'enemy-units (list dt1))))
  (define s-mv (findf (lambda (a) (and (pair? a) (eq? (car a) 'move) (eqv? (cadr a) 1301))) s-acts))
  (define s-sc (findf (lambda (a) (and (pair? a) (eq? (car a) 'blind-skillshot-shimmer)
                                       (eq? (caddr a) 'scanner-sweep))) s-acts))
  (check-test "T4a: Shimmer response closes 10t-south Raven <= 5.0t and allows OC Scan"
              (and s-mv (<= (dist2d (caddr s-mv) (cadddr s-mv) 38.0 144.0) 5.0) s-sc)
              (format "mv=~a sc=~a" s-mv s-sc))

  ;; T4b: Unseen mineral-line damage closes Raven <= 5.0t, blocks FF AoE, visible Reaper guard = '()
  (define ht1 (mk-u 1401 'high-templar 40.0 144.0 #:hp 80.0 #:energy 100.0))
  (define u-acts
    (execute-shimmer-and-burrow-ripple-response
     (hasheq 'ally-units (list scv1 scv2 rv10 ht1)
             'ally-buildings (list oc)
             'enemy-units '())))
  (define u-mv (findf (lambda (a) (and (pair? a) (eq? (car a) 'move) (eqv? (cadr a) 1301))) u-acts))
  (define u-ff (findf (lambda (a) (and (pair? a) (eq? (car a) 'blind-skillshot-shimmer)
                                       (eq? (caddr a) 'psi-storm))) u-acts))
  (define vis-reaper-acts
    (execute-shimmer-and-burrow-ripple-response
     (hasheq 'ally-units (list scv1 scv2 rv10)
             'ally-buildings (list oc)
             'enemy-units (list (mk-u 2101 'reaper 39.5 144.5 #:hp 60.0 #:cloak 0)))))
  (check-test "T4b: Unseen mineral-line damage closes Raven <= 5.0t, blocks Psi Storm FF, ignores visible Reaper"
              (and u-mv (<= (dist2d (caddr u-mv) (cadddr u-mv) 38.5 144.5) 5.0)
                   (not u-ff)
                   (null? vis-reaper-acts))
              (format "u-mv=~a u-ff=~a vis=~a" u-mv u-ff vis-reaper-acts))

  ;; T4c: Pre-wire `plan-mode-and-stealth-safety!` closes Raven <= 5.0t on breach & enforces >= 9.5t AA standoff
  (define st (make-mode-stealth-state))
  (define i-oc  (mk-info 3001 132 38.0 144.0 #:structure? #t #:townhall? #t #:energy 25.0))
  (define i-s1  (mk-info 3101 45 37.5 144.5 #:worker? #t))
  (define i-s2  (mk-info 3102 45 38.5 144.5 #:worker? #t))
  (define i-rv  (mk-info 3301 56 38.0 134.0 #:flying? #t #:energy 50.0))
  (define i-dt  (mk-info 3401 76 38.0 144.0 #:cloaked? #t #:detected? #t #:combat? #t))
  (define p-breach
    (plan-mode-and-stealth-safety! st #:loop 6000
                                   #:self-units (list i-oc i-s1 i-s2 i-rv)
                                   #:enemy-units (list i-dt)))
  (define d-breach
    (findf (lambda (d) (and (= (ms-directive-ability-id d) 16) (memv 3301 (ms-directive-unit-tags d))))
           (mode-stealth-plan-directives p-breach)))
  (define i-stalk (mk-info 3499 74 38.0 144.0 #:combat? #t))
  (define p-aa
    (plan-mode-and-stealth-safety! st #:loop 6005
                                   #:self-units (list i-oc i-s1 i-s2 (mk-info 3301 56 38.0 139.0 #:flying? #t))
                                   #:enemy-units (list i-dt i-stalk)))
  (define d-aa
    (findf (lambda (d) (and (= (ms-directive-ability-id d) 16) (memv 3301 (ms-directive-unit-tags d))))
           (mode-stealth-plan-directives p-aa)))
  (check-test "T4c: Pre-wire plan-mode-and-stealth-safety! closes <= 5.0t on breach and maintains >= 9.5t AA standoff"
              (and d-breach (<= (dist2d (ms-directive-target-x d-breach) (ms-directive-target-y d-breach) 38.0 144.0) 5.0)
                   d-aa (>= (dist2d (ms-directive-target-x d-aa) (ms-directive-target-y d-aa) 38.0 144.0) 9.45))
              (format "breach=~a aa=~a" d-breach d-aa))

  ;; T4d: Phase-7 `plan-mobile-detector-cloak-and-home-escort`: zero-Marine breach, shimmer, unseen damage + fp/#f parity
  (define allies-p7 (list scv1 scv2 rv10))
  (define fp-p7 (build-frame-perception 6100 allies-p7 (list oc) (list dt1) '()))
  (define-values (c-fp cid-fp eid-fp)
    (plan-mobile-detector-cloak-and-home-escort
     #:perception fp-p7 #:ally-units allies-p7 #:ally-buildings (list oc)
     #:combat-units '() #:enemy-units (list dt1) #:enemy-buildings '()
     #:base-x 38.0 #:base-y 144.0 #:enemy-x 140.0 #:enemy-y 38.0
     #:frame 6100 #:enemy-race 'Protoss #:requires-detection? #t))
  (define-values (c-no cid-no eid-no)
    (plan-mobile-detector-cloak-and-home-escort
     #:perception #f #:ally-units allies-p7 #:ally-buildings (list oc)
     #:combat-units '() #:enemy-units (list dt1) #:enemy-buildings '()
     #:base-x 38.0 #:base-y 144.0 #:enemy-x 140.0 #:enemy-y 38.0
     #:frame 6100 #:enemy-race 'Protoss #:requires-detection? #t))
  (define mv-p7 (findf (lambda (c) (and (pair? c) (eq? (car c) 'move) (eqv? (cadr c) 1301))) c-fp))
  (define rv-spell (mk-u 1301 'raven 38.0 134.0 #:hp 140.0 #:flying #t #:order-ability-id 3747))
  (define-values (c-sp cid-sp _eid-sp)
    (plan-mobile-detector-cloak-and-home-escort
     #:perception #f #:ally-units (list scv1 scv2 rv-spell) #:ally-buildings (list oc)
     #:combat-units '() #:enemy-units (list dt1) #:enemy-buildings '()
     #:base-x 38.0 #:base-y 144.0 #:enemy-x 140.0 #:enemy-y 38.0
     #:frame 6105 #:enemy-race 'Protoss #:requires-detection? #t))
  (check-test "T4d: Phase-7 Raven closes <= 5.0t with 0 Marines (fp/#f parity) and never interrupts active spells"
              (and mv-p7 (<= (dist2d (caddr mv-p7) (cadddr mv-p7) 38.0 144.0) 5.0)
                   (equal? c-fp c-no) (equal? cid-fp cid-no) (equal? eid-fp eid-no)
                   (not (findf (lambda (c) (and (pair? c) (eq? (car c) 'move) (eqv? (cadr c) 1301))) c-sp))
                   (not (memv 1301 cid-sp)))
              (format "mv=~a parity=~a sp=~a" mv-p7 (equal? c-fp c-no) c-sp)))

(printf "\nl93b-tactics-fixes-tests: ~a passed, ~a failed\n" pass-cnt fail-cnt)
(when (> fail-cnt 0) (exit 1))
