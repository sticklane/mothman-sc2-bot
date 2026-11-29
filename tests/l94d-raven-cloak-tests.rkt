#lang racket/base

;; =============================================================================
;; `tests/l94d-raven-cloak-tests.rkt`
;; Loop 94D Lane 4 Verification Suite:
;;   - Living Raven mineral-line cloak/shimmer/unseen-worker-damage closure (<= 5.0t)
;;   - Scanner Sweep cover-distance gate (Raven at 10t never blocks scan; <= 8t covers)
;;   - Preservation of L66 Raven safety invariants (8t rear anchor when Marines screen
;;     ahead of unbreached mineral line, >= 9.5t AA standoff, active-spell guard)
;;   - Pre-wire `plan-mode-and-stealth-safety!` & Phase-7 `plan-mobile-detector-cloak-and-home-escort`
;;     consistency + exact `fp` vs `#f` parity
;; =============================================================================

(require racket/list
         racket/math
         racket/set
         "../lib/tactics/stealth-shimmer-response.rkt"
         "../lib/tactics/mode-and-stealth-safety.rkt"
         "../lib/perception/frame-perception.rkt"
         "../lib/sc2-game-constants.rkt")

(define tests-run 0)
(define tests-passed 0)
(define tests-failed 0)

(define (check-test name ok? [detail ""])
  (set! tests-run (add1 tests-run))
  (if ok?
      (begin
        (set! tests-passed (add1 tests-passed))
        (printf "  [PASS] ~a\n" name))
      (begin
        (set! tests-failed (add1 tests-failed))
        (printf "  [FAIL] ~a ~a\n" name detail))))

(define (d2 ax ay bx by)
  (sqrt (+ (sqr (- ax bx)) (sqr (- ay by)))))

(define (mk-u id type x y
              #:hp [hp 45.0]
              #:max-hp [mhp hp]
              #:energy [en 50.0]
              #:flying? [fly? #f]
              #:cloak [clk 0]
              #:under-attack? [ua? #f]
              #:order-ability-id [oab 0]
              #:build-progress [bp 1.0])
  (hasheq 'id id 'type type 'x (exact->inexact x) 'y (exact->inexact y)
          'hp (exact->inexact hp) 'max-hp (exact->inexact mhp)
          'energy (exact->inexact en) 'flying? fly?
          'cloak clk 'cloak-state clk
          'cloaked (or (= clk 1) (= clk 2))
          'is-shimmer? (= clk 1)
          'under-attack? ua?
          'order-ability-id oab
          'build-progress (exact->inexact bp)))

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

(printf "=== Loop 94D Living Raven Cloak & Shimmer Closure Suite ===\n")

;; -----------------------------------------------------------------------------
;; T1: `stealth-shimmer-response` - Living Raven parked 10t south closes <= 5.0t
;;     over cloaked DTs in mineral line + 10t Raven never suppresses Scanner Sweep
;; -----------------------------------------------------------------------------
(let ()
  (define oc   (mk-u 1001 'orbital-command 38.0 144.0 #:hp 1500.0 #:energy 75.0))
  (define scv1 (mk-u 1101 'scv 37.5 144.5 #:hp 45.0))
  (define scv2 (mk-u 1102 'scv 38.5 144.5 #:hp 20.0 #:max-hp 45.0))
  (define mar1 (mk-u 1201 'marine 38.0 134.0 #:hp 45.0))
  (define rv10 (mk-u 1301 'raven 38.0 134.0 #:hp 140.0 #:energy 50.0 #:flying? #t))
  (define dt1  (mk-u 2001 'dark-templar 38.0 144.0 #:hp 120.0 #:cloak 1))
  (define dt2  (mk-u 2002 'dark-templar 39.0 144.5 #:hp 120.0 #:cloak 1))

  (define acts-far
    (execute-shimmer-and-burrow-ripple-response
     (hasheq 'ally-units (list scv1 scv2 mar1 rv10)
             'ally-buildings (list oc)
             'enemy-units (list dt1 dt2)
             'enemy-buildings '())))
  (define rv-moves-far
    (filter (lambda (a) (and (pair? a) (eq? (car a) 'move) (eqv? (cadr a) 1301))) acts-far))
  (define scan-far
    (filter (lambda (a) (and (pair? a) (eq? (car a) 'blind-skillshot-shimmer)
                             (eq? (caddr a) 'scanner-sweep)))
            acts-far))
  (define m1 (and (= (length rv-moves-far) 1) (car rv-moves-far)))
  (define d-m1-dt (and m1 (d2 (caddr m1) (cadddr m1) 38.0 144.0)))
  (check-test "T1a-shimmer-raven-10t-south-closes-le-5t-and-does-not-block-scan"
              (and m1 (<= d-m1-dt 5.0) (= (length scan-far) 1))
              (format "moves=~a d=~a scans=~a" rv-moves-far d-m1-dt scan-far))

  ;; Once Raven has closed to (38.0, 142.5) (1.5t from DT), holds steady and suppresses scan!
  (define rv-near (mk-u 1301 'raven 38.0 142.5 #:hp 140.0 #:energy 50.0 #:flying? #t))
  (define acts-near
    (execute-shimmer-and-burrow-ripple-response
     (hasheq 'ally-units (list scv1 scv2 mar1 rv-near)
             'ally-buildings (list oc)
             'enemy-units (list dt1 dt2)
             'enemy-buildings '())))
  (define rv-moves-near
    (filter (lambda (a) (and (pair? a) (eq? (car a) 'move) (eqv? (cadr a) 1301))) acts-near))
  (define scan-near
    (filter (lambda (a) (and (pair? a) (eq? (car a) 'blind-skillshot-shimmer)
                             (eq? (caddr a) 'scanner-sweep)))
            acts-near))
  (check-test "T1b-shimmer-raven-already-close-holds-steady-and-covers-scan"
              (and (null? rv-moves-near) (null? scan-near))
              (format "moves=~a scans=~a" rv-moves-near scan-near)))

;; -----------------------------------------------------------------------------
;; T2: `stealth-shimmer-response` - Explicit shimmer ripple closure (0 enemy-units)
;; -----------------------------------------------------------------------------
(let ()
  (define cc   (mk-u 1001 'command-center 38.0 144.0 #:hp 1500.0))
  (define scv1 (mk-u 1101 'scv 37.5 144.5 #:hp 45.0))
  (define rv10 (mk-u 1301 'raven 38.0 132.0 #:hp 140.0 #:energy 50.0 #:flying? #t))
  (define acts
    (execute-shimmer-and-burrow-ripple-response
     (hasheq 'ally-units (list scv1 rv10)
             'ally-buildings (list cc)
             'enemy-units '()
             'shimmer-and-burrow-ripples (list (hasheq 'x 38.0 'y 144.0 'indicator-kind 'cloaked-shimmer)))))
  (define mv (findf (lambda (a) (and (pair? a) (eq? (car a) 'move) (eqv? (cadr a) 1301))) acts))
  (define d-mv (and mv (d2 (caddr mv) (cadddr mv) 38.0 144.0)))
  (check-test "T2-shimmer-ripple-only-flies-raven-le-5t"
              (and mv (<= d-mv 5.0))
              (format "acts=~a d=~a" acts d-mv)))

;; -----------------------------------------------------------------------------
;; T3: `stealth-shimmer-response` - Unseen mineral-line damage closure + guards
;; -----------------------------------------------------------------------------
(let ()
  (define oc   (mk-u 1001 'orbital-command 38.0 144.0 #:hp 1500.0 #:energy 75.0))
  (define scv1 (mk-u 1101 'scv 37.5 144.5 #:hp 15.0 #:max-hp 45.0 #:under-attack? #t))
  (define scv2 (mk-u 1102 'scv 38.5 144.5 #:hp 20.0 #:max-hp 45.0))
  (define rv10 (mk-u 1301 'raven 38.0 133.0 #:hp 140.0 #:energy 50.0 #:flying? #t))
  (define ht1  (mk-u 1401 'high-templar 40.0 144.0 #:hp 80.0 #:energy 100.0))
  (define acts-unseen
    (execute-shimmer-and-burrow-ripple-response
     (hasheq 'ally-units (list scv1 scv2 rv10 ht1)
             'ally-buildings (list oc)
             'enemy-units '()
             'enemy-buildings '())))
  (define mv (findf (lambda (a) (and (pair? a) (eq? (car a) 'move) (eqv? (cadr a) 1301))) acts-unseen))
  (define ff-aoe
    (filter (lambda (a) (and (pair? a) (eq? (car a) 'blind-skillshot-shimmer)
                             (memq (caddr a) '(psi-storm corrosive-bile purification-nova))))
            acts-unseen))
  (define scan-unseen
    (filter (lambda (a) (and (pair? a) (eq? (car a) 'blind-skillshot-shimmer)
                             (eq? (caddr a) 'scanner-sweep)))
            acts-unseen))
  (define d-mv (and mv (d2 (caddr mv) (cadddr mv) 38.0 144.5)))
  (check-test "T3a-unseen-mineral-damage-flies-raven-le-5t-scans-and-blocks-friendly-fire-aoe"
              (and mv (<= d-mv 5.0) (null? ff-aoe) (= (length scan-unseen) 1))
              (format "mv=~a d=~a ff-aoe=~a scans=~a" mv d-mv ff-aoe scan-unseen))

  ;; Negative guard: damaged SCVs next to a VISIBLE non-cloaked Reaper do NOT trigger false cloak alert!
  (define e-reaper (mk-u 2101 'reaper 39.5 144.5 #:hp 60.0 #:cloak 0))
  (define acts-vis
    (execute-shimmer-and-burrow-ripple-response
     (hasheq 'ally-units (list scv1 scv2 rv10)
             'ally-buildings (list oc)
             'enemy-units (list e-reaper)
             'enemy-buildings '())))
  (check-test "T3b-negative-guard-visible-noncloak-raider-triggers-zero-shimmer-response"
              (null? acts-vis)
              (format "got=~a" acts-vis)))

;; -----------------------------------------------------------------------------
;; T4: `stealth-shimmer-response` - L66 safety invariants & multi-base split
;; -----------------------------------------------------------------------------
(let ()
  ;; T4a: Screened frontline approach (Marines at 52.8 screening SCVs at 46.8 vs DTs at 59.5)
  (define cc   (mk-u 1001 'command-center 50.0 50.0 #:hp 1500.0))
  (define scv1 (mk-u 1101 'scv 46.8 49.0))
  (define scv2 (mk-u 1102 'scv 46.8 51.0))
  (define mar1 (mk-u 1201 'marine 52.8 49.0))
  (define mar2 (mk-u 1202 'marine 52.8 50.5))
  (define rv-fwd (mk-u 1301 'raven 55.5 50.0 #:hp 140.0 #:flying? #t))
  (define rv-ok  (mk-u 1301 'raven 51.6 51.8 #:hp 140.0 #:flying? #t))
  (define dt1  (mk-u 2001 'dark-templar 59.5 49.9 #:hp 120.0 #:cloak 1))
  (define acts-fwd
    (execute-shimmer-and-burrow-ripple-response
     (hasheq 'ally-units (list scv1 scv2 mar1 mar2 rv-fwd)
             'ally-buildings (list cc)
             'enemy-units (list dt1))))
  (define mv-fwd (findf (lambda (a) (and (pair? a) (eq? (car a) 'move) (eqv? (cadr a) 1301))) acts-fwd))
  (define acts-ok
    (execute-shimmer-and-burrow-ripple-response
     (hasheq 'ally-units (list scv1 scv2 mar1 mar2 rv-ok)
             'ally-buildings (list cc)
             'enemy-units (list dt1))))
  (define mv-ok (findf (lambda (a) (and (pair? a) (eq? (car a) 'move) (eqv? (cadr a) 1301))) acts-ok))
  (check-test "T4a-screened-frontline-preserves-rear-anchor-and-holds-steady"
              (and mv-fwd (<= (caddr mv-fwd) 52.5)
                   (>= (d2 (caddr mv-fwd) (cadddr mv-fwd) 59.5 49.9) 7.0)
                   (<= (d2 (caddr mv-fwd) (cadddr mv-fwd) 59.5 49.9) 9.2)
                   (not mv-ok))
              (format "mv-fwd=~a mv-ok=~a" mv-fwd mv-ok))

  ;; T4b: Active Raven spell order (1764 Auto-Turret) is NEVER interrupted
  (define rv-spell (mk-u 1301 'raven 38.0 134.0 #:hp 140.0 #:flying? #t #:order-ability-id 1764))
  (define dt-breach (mk-u 2002 'dark-templar 38.0 144.0 #:hp 120.0 #:cloak 1))
  (define scv-m (mk-u 1103 'scv 38.0 144.0))
  (define acts-sp
    (execute-shimmer-and-burrow-ripple-response
     (hasheq 'ally-units (list scv-m rv-spell)
             'ally-buildings (list (mk-u 1002 'command-center 38.0 144.0 #:hp 1500.0))
             'enemy-units (list dt-breach))))
  (check-test "T4b-active-raven-spell-order-not-interrupted"
              (not (findf (lambda (a) (and (pair? a) (eq? (car a) 'move) (eqv? (cadr a) 1301))) acts-sp))
              (format "acts-sp=~a" acts-sp))

  ;; T4c: Enemy AA (Stalker at (38, 144)) enforces >= 9.5t AA standoff even on mineral breach
  (define rv-close (mk-u 1301 'raven 38.0 139.0 #:hp 140.0 #:flying? #t))
  (define e-stalker (mk-u 2003 'stalker 38.0 144.0 #:hp 160.0))
  (define acts-aa
    (execute-shimmer-and-burrow-ripple-response
     (hasheq 'ally-units (list scv-m rv-close)
             'ally-buildings (list (mk-u 1002 'command-center 38.0 144.0 #:hp 1500.0))
             'enemy-units (list dt-breach e-stalker))))
  (define mv-aa (findf (lambda (a) (and (pair? a) (eq? (car a) 'move) (eqv? (cadr a) 1301))) acts-aa))
  (define d-aa (and mv-aa (d2 (caddr mv-aa) (cadddr mv-aa) 38.0 144.0)))
  (check-test "T4c-mineral-breach-with-enemy-aa-maintains-9.5t-standoff"
              (and mv-aa (>= d-aa 9.45))
              (format "mv-aa=~a d-aa=~a" mv-aa d-aa))

  ;; T4d: Two living Ravens split across two simultaneous mineral-line raids (> 14t apart)
  (define cc1 (mk-u 1011 'command-center 38.0 144.0 #:hp 1500.0))
  (define cc2 (mk-u 1012 'command-center 64.0 144.0 #:hp 1500.0))
  (define s1  (mk-u 1111 'scv 38.0 144.0))
  (define s2  (mk-u 1112 'scv 64.0 144.0))
  (define r1  (mk-u 1311 'raven 38.0 134.0 #:hp 140.0 #:flying? #t))
  (define r2  (mk-u 1312 'raven 64.0 134.0 #:hp 140.0 #:flying? #t))
  (define d-m (mk-u 2011 'dark-templar 38.0 144.0 #:hp 120.0 #:cloak 1))
  (define d-n (mk-u 2012 'dark-templar 64.0 144.0 #:hp 120.0 #:cloak 1))
  (define acts-2b
    (execute-shimmer-and-burrow-ripple-response
     (hasheq 'ally-units (list s1 s2 r1 r2)
             'ally-buildings (list cc1 cc2)
             'enemy-units (list d-m d-n))))
  (define mv-r1 (findf (lambda (a) (and (pair? a) (eq? (car a) 'move) (eqv? (cadr a) 1311))) acts-2b))
  (define mv-r2 (findf (lambda (a) (and (pair? a) (eq? (car a) 'move) (eqv? (cadr a) 1312))) acts-2b))
  (check-test "T4d-two-ravens-cover-two-simultaneous-mineral-line-raids"
              (and mv-r1 mv-r2
                   (<= (d2 (caddr mv-r1) (cadddr mv-r1) 38.0 144.0) 5.0)
                   (<= (d2 (caddr mv-r2) (cadddr mv-r2) 64.0 144.0) 5.0))
              (format "mv-r1=~a mv-r2=~a" mv-r1 mv-r2)))

;; -----------------------------------------------------------------------------
;; T5: `mode-and-stealth-safety` (`plan-mode-and-stealth-safety!` pre-wire 12a-v)
;;     closes living Raven <= 5.0t over breached mineral line (not 8-10t south!)
;; -----------------------------------------------------------------------------
(let ()
  (define st (make-mode-stealth-state))
  (define oc   (mk-info 3001 132 38.0 144.0 #:structure? #t #:townhall? #t #:energy 25.0))
  (define scv1 (mk-info 3101 45 37.5 144.5 #:worker? #t))
  (define scv2 (mk-info 3102 45 38.5 144.5 #:worker? #t))
  (define mar1 (mk-info 3201 48 38.0 134.0 #:combat? #t))
  (define rv10 (mk-info 3301 56 38.0 134.0 #:flying? #t #:energy 50.0))
  (define dt1  (mk-info 3401 76 38.0 144.0 #:cloaked? #t #:detected? #t #:combat? #t))
  (define dt2  (mk-info 3402 76 39.0 145.0 #:cloaked? #t #:detected? #f #:combat? #t))

  (define p1
    (plan-mode-and-stealth-safety!
     st #:loop 6000
     #:self-units (list oc scv1 scv2 mar1 rv10)
     #:enemy-units (list dt1 dt2)))
  (define rv-dir
    (findf (lambda (d) (and (= (ms-directive-ability-id d) 16)
                            (memv 3301 (ms-directive-unit-tags d))))
           (mode-stealth-plan-directives p1)))
  (define d-dir-dt
    (and rv-dir (d2 (ms-directive-target-x rv-dir) (ms-directive-target-y rv-dir) 38.0 144.0)))
  (check-test "T5a-prewire-plan-closes-raven-10t-south-to-le-5t-over-breached-mineral-line"
              (and rv-dir
                   (<= d-dir-dt 5.0)
                   (set-member? (mode-stealth-plan-claimed-detector-tags p1) 3301))
              (format "dir=~a d=~a claimed=~a" rv-dir d-dir-dt
                      (mode-stealth-plan-claimed-detector-tags p1)))

  ;; Once Raven arrives at (38.0, 143.0) (1.0t from DT), holds steady and stays claimed!
  (define rv-arrived (mk-info 3301 56 38.0 143.0 #:flying? #t #:energy 50.0))
  (define dt1-det (mk-info 3401 76 38.0 144.0 #:cloaked? #t #:detected? #t #:combat? #t))
  (define dt2-det (mk-info 3402 76 39.0 145.0 #:cloaked? #t #:detected? #t #:combat? #t))
  (define p2
    (plan-mode-and-stealth-safety!
     st #:loop 6005
     #:self-units (list oc scv1 scv2 mar1 rv-arrived)
     #:enemy-units (list dt1-det dt2-det)))
  (define rv-dir2
    (findf (lambda (d) (and (= (ms-directive-ability-id d) 16)
                            (memv 3301 (ms-directive-unit-tags d))))
           (mode-stealth-plan-directives p2)))
  (check-test "T5b-prewire-plan-holds-steady-once-raven-within-5t-and-keeps-claim"
              (and (not rv-dir2)
                   (set-member? (mode-stealth-plan-claimed-detector-tags p2) 3301))
              (format "dir2=~a claimed=~a" rv-dir2 (mode-stealth-plan-claimed-detector-tags p2)))

  ;; Enemy Stalker AA at (38, 144) enforces >= 9.5t AA standoff even on breach
  (define e-stalk (mk-info 3499 74 38.0 144.0 #:combat? #t))
  (define rv-in-aa (mk-info 3301 56 38.0 139.0 #:flying? #t #:energy 50.0))
  (define p3
    (plan-mode-and-stealth-safety!
     st #:loop 6010
     #:self-units (list oc scv1 scv2 mar1 rv-in-aa)
     #:enemy-units (list dt1-det e-stalk)))
  (define rv-dir3
    (findf (lambda (d) (and (= (ms-directive-ability-id d) 16)
                            (memv 3301 (ms-directive-unit-tags d))))
           (mode-stealth-plan-directives p3)))
  (define d-aa3 (and rv-dir3 (d2 (ms-directive-target-x rv-dir3) (ms-directive-target-y rv-dir3) 38.0 144.0)))
  (check-test "T5c-prewire-breach-enforces-9.5t-aa-standoff"
              (and rv-dir3 (>= d-aa3 9.45))
              (format "dir3=~a d-aa=~a" rv-dir3 d-aa3)))

;; -----------------------------------------------------------------------------
;; T6: `plan-mobile-detector-cloak-and-home-escort` (Phase 7):
;;     Zero-Marine breach closure, shimmer-ripple closure, unseen mineral-damage
;;     closure, active-spell guard, AND exact `fp` vs `#f` parity!
;; -----------------------------------------------------------------------------
(let ()
  (define oc   (mk-u 4001 'orbital-command 38.0 144.0 #:hp 1500.0))
  (define scv1 (mk-u 4101 'scv 37.5 144.5 #:hp 45.0))
  (define scv2 (mk-u 4102 'scv 38.5 144.5 #:hp 45.0))
  (define rv10 (mk-u 4301 'raven 38.0 134.0 #:hp 140.0 #:flying? #t))
  (define dt1  (mk-u 4401 'dark-templar 38.0 144.0 #:hp 120.0 #:cloak 1))

  ;; T6a: Zero Marines (combat-units = '()) + Raven 10t south -> Raven closes <= 5.0t, exact fp vs #f parity
  (define allies-a (list scv1 scv2 rv10))
  (define bldgs-a  (list oc))
  (define enemies-a (list dt1))
  (define fp-a (build-frame-perception 6100 allies-a bldgs-a enemies-a '()))
  (define-values (cmds-a-fp cids-a-fp eids-a-fp)
    (plan-mobile-detector-cloak-and-home-escort
     #:perception fp-a #:ally-units allies-a #:ally-buildings bldgs-a
     #:combat-units '() #:enemy-units enemies-a #:enemy-buildings '()
     #:base-x 38.0 #:base-y 144.0 #:enemy-x 140.0 #:enemy-y 38.0
     #:frame 6100 #:enemy-race 'Protoss #:requires-detection? #t))
  (define-values (cmds-a-no cids-a-no eids-a-no)
    (plan-mobile-detector-cloak-and-home-escort
     #:perception #f #:ally-units allies-a #:ally-buildings bldgs-a
     #:combat-units '() #:enemy-units enemies-a #:enemy-buildings '()
     #:base-x 38.0 #:base-y 144.0 #:enemy-x 140.0 #:enemy-y 38.0
     #:frame 6100 #:enemy-race 'Protoss #:requires-detection? #t))
  (define mv-a (findf (lambda (c) (and (pair? c) (eq? (car c) 'move) (eqv? (cadr c) 4301))) cmds-a-fp))
  (check-test "T6a-phase7-zero-marine-dt-breach-closes-raven-le-5t-with-fp-parity"
              (and mv-a
                   (<= (d2 (caddr mv-a) (cadddr mv-a) 38.0 144.0) 5.0)
                   (memv 4301 cids-a-fp)
                   (equal? cmds-a-fp cmds-a-no)
                   (equal? cids-a-fp cids-a-no)
                   (equal? eids-a-fp eids-a-no))
              (format "mv=~a fp=~a no=~a" mv-a cmds-a-fp cmds-a-no))

  ;; T6b: Shimmer-ripple-only home threat (0 visible enemy-units) with forward Marines
  ;;      -> Raven closes <= 5.0t over shimmer and is NOT yanked to forward army!
  (define fwd-mars
    (for/list ([i (in-range 6)])
      (mk-u (+ 4500 i) 'marine (+ 100.0 (* 0.5 i)) 80.0 #:hp 45.0)))
  (define allies-b (append (list scv1 scv2 rv10) fwd-mars))
  (define fp-b (build-frame-perception 6200 allies-b bldgs-a '() '()))
  (define rip-b (list (hasheq 'x 38.0 'y 144.0 'indicator-kind 'cloaked-shimmer)))
  (define-values (cmds-b-fp cids-b-fp eids-b-fp)
    (plan-mobile-detector-cloak-and-home-escort
     #:perception fp-b #:ally-units allies-b #:ally-buildings bldgs-a
     #:combat-units fwd-mars #:enemy-units '() #:enemy-buildings '()
     #:base-x 38.0 #:base-y 144.0 #:enemy-x 140.0 #:enemy-y 38.0
     #:frame 6200 #:enemy-race 'Protoss #:shimmer-ripples rip-b #:requires-detection? #t))
  (define-values (cmds-b-no cids-b-no eids-b-no)
    (plan-mobile-detector-cloak-and-home-escort
     #:perception #f #:ally-units allies-b #:ally-buildings bldgs-a
     #:combat-units fwd-mars #:enemy-units '() #:enemy-buildings '()
     #:base-x 38.0 #:base-y 144.0 #:enemy-x 140.0 #:enemy-y 38.0
     #:frame 6200 #:enemy-race 'Protoss #:shimmer-ripples rip-b #:requires-detection? #t))
  (define mv-b (findf (lambda (c) (and (pair? c) (eq? (car c) 'move) (eqv? (cadr c) 4301))) cmds-b-fp))
  (check-test "T6b-phase7-shimmer-ripple-closes-raven-le-5t-not-army-escort-with-fp-parity"
              (and mv-b
                   (<= (d2 (caddr mv-b) (cadddr mv-b) 38.0 144.0) 5.0)
                   (not (set-member? eids-b-fp 4301))
                   (equal? cmds-b-fp cmds-b-no)
                   (equal? cids-b-fp cids-b-no)
                   (equal? eids-b-fp eids-b-no))
              (format "mv=~a eids=~a fp=~a no=~a" mv-b eids-b-fp cmds-b-fp cmds-b-no))

  ;; T6c: Unseen mineral-line damage (under-attack SCVs, 0 visible enemies)
  ;;      -> Raven closes <= 5.0t over damaged mineral line, not yanked to army, exact fp parity!
  (define scv-dmg (mk-u 4103 'scv 38.0 144.5 #:hp 12.0 #:max-hp 45.0 #:under-attack? #t))
  (define allies-c (append (list scv-dmg scv2 rv10) fwd-mars))
  (define fp-c (build-frame-perception 6300 allies-c bldgs-a '() '()))
  (define-values (cmds-c-fp cids-c-fp eids-c-fp)
    (plan-mobile-detector-cloak-and-home-escort
     #:perception fp-c #:ally-units allies-c #:ally-buildings bldgs-a
     #:combat-units fwd-mars #:enemy-units '() #:enemy-buildings '()
     #:base-x 38.0 #:base-y 144.0 #:enemy-x 140.0 #:enemy-y 38.0
     #:frame 6300 #:enemy-race 'Protoss #:requires-detection? #t))
  (define-values (cmds-c-no cids-c-no eids-c-no)
    (plan-mobile-detector-cloak-and-home-escort
     #:perception #f #:ally-units allies-c #:ally-buildings bldgs-a
     #:combat-units fwd-mars #:enemy-units '() #:enemy-buildings '()
     #:base-x 38.0 #:base-y 144.0 #:enemy-x 140.0 #:enemy-y 38.0
     #:frame 6300 #:enemy-race 'Protoss #:requires-detection? #t))
  (define mv-c (findf (lambda (c) (and (pair? c) (eq? (car c) 'move) (eqv? (cadr c) 4301))) cmds-c-fp))
  (check-test "T6c-phase7-unseen-mineral-damage-closes-raven-le-5t-with-fp-parity"
              (and mv-c
                   (<= (d2 (caddr mv-c) (cadddr mv-c) 38.0 144.5) 5.0)
                   (not (set-member? eids-c-fp 4301))
                   (equal? cmds-c-fp cmds-c-no)
                   (equal? cids-c-fp cids-c-no)
                   (equal? eids-c-fp eids-c-no))
              (format "mv=~a eids=~a fp=~a no=~a" mv-c eids-c-fp cmds-c-fp cmds-c-no))

  ;; T6d: Active spell order on Raven in Phase 7 is never interrupted
  (define rv-cast (mk-u 4301 'raven 38.0 134.0 #:hp 140.0 #:flying? #t #:order-ability-id 3747))
  (define-values (cmds-d cids-d _eids-d)
    (plan-mobile-detector-cloak-and-home-escort
     #:perception #f #:ally-units (list scv1 scv2 rv-cast) #:ally-buildings bldgs-a
     #:combat-units '() #:enemy-units enemies-a #:enemy-buildings '()
     #:base-x 38.0 #:base-y 144.0 #:enemy-x 140.0 #:enemy-y 38.0
     #:frame 6400 #:enemy-race 'Protoss #:requires-detection? #t))
  (check-test "T6d-phase7-raven-active-spell-not-interrupted"
              (and (not (findf (lambda (c) (and (pair? c) (eq? (car c) 'move) (eqv? (cadr c) 4301))) cmds-d))
                   (not (memv 4301 cids-d)))
              (format "cmds=~a cids=~a" cmds-d cids-d)))

(printf "\n=== Loop 94D Living Raven Cloak & Shimmer Summary: ~a/~a passed, ~a failed ===\n"
        tests-passed tests-run tests-failed)
(when (> tests-failed 0)
  (exit 1))
