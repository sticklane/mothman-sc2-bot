#lang racket/base

;; =============================================================================
;; `tests/l92p2-perception-and-regime-test.rkt`
;; Phase-2 Lane 1 (`p2-regime`) Verification Suite:
;;   1. Upgrade #1: L1 Exact `900M/1800M` Patch-Halving Depletion Horizon
;;      (`fp-base-half-depletion-horizon-sec` in untyped + typed bridge).
;;   2. Upgrade #3: L1 Remaining-Mineral-Weighted Defense Spine
;;      (`fp-ally-remaining-mining-value`, `fp-active-mining-defense-centroid`,
;;       `fp-active-mining-frontier-anchor` on 5-base mined-out Main/Nat -> 5th).
;;   3. Upgrade #5: MAP / Credible-Pressure Regime Commitment
;;      (`select-committed-scenario-regime`, `pro-scenario-committed-bases-at`,
;;       `pro-scenario-committed-third-sec`, and `pro-curves.rkt` `#:threat-covered?`
;;       routing for discrete milestones while preserving continuous worker/army slopes).
;;   4. Upgrades #4 & #6: OWM Signals (`owm-committed-scenario-regime`,
;;      `owm-enemy-remaining-mining-value`, `owm-economic-horizon-ratio`,
;;      `owm-anti-counter-t3-recommendation`, plus 35-field summary ABI lock).
;; =============================================================================

(require rackunit
         rackunit/text-ui
         racket/list
         racket/math
         "../lib/perception/frame-perception.rkt"
         "../lib/plan/pro-scenario-buckets.rkt"
         "../lib/plan/pro-curves.rkt"
         "../lib/opponent-world-model.rkt")

;; Submodule verifying zero-chaperone Typed Racket bridge signatures & runtime calls
(module typed-bridge-check typed/racket/base
  (require "../lib/perception/frame-perception-typed.rkt")
  (provide run-typed-perception-bridge-checks)

  (: run-typed-perception-bridge-checks (-> Boolean))
  (define (run-typed-perception-bridge-checks)
    (define th1 (hasheq 'id 1 'tag 1 'type 'nexus 'x 32.5 'y 32.5 'hp 1000.0 'shield 1000.0 'build-progress 1.0))
    (define th2 (hasheq 'id 2 'tag 2 'type 'nexus 'x 95.0 'y 110.0 'hp 1000.0 'shield 1000.0 'build-progress 1.0))
    (define workers
      (for/list : (Listof Any) ([i (in-range 16)])
        (hasheq 'id (+ 100 i) 'tag (+ 100 i) 'type 'probe 'x 94.0 'y 109.0 'hp 20.0 'shield 20.0)))
    (define patches
      (list (hasheq 'id 501 'x 92.0 'y 110.0 'mineral-contents 200)
            (hasheq 'id 502 'x 93.0 'y 110.0 'mineral-contents 200)
            (hasheq 'id 503 'x 94.0 'y 111.0 'mineral-contents 200)
            (hasheq 'id 504 'x 95.0 'y 112.0 'mineral-contents 200)
            (hasheq 'id 505 'x 96.0 'y 112.0 'mineral-contents 1100)
            (hasheq 'id 506 'x 97.0 'y 112.0 'mineral-contents 1100)
            (hasheq 'id 507 'x 98.0 'y 111.0 'mineral-contents 1100)
            (hasheq 'id 508 'x 99.0 'y 110.0 'mineral-contents 1100)))
    (define geysers
      (list (hasheq 'id 601 'x 91.0 'y 108.0 'vespene-contents 1500)))
    (define fp (build-frame-perception 4480 workers (list th1 th2) '() '() #:race 'Protoss))
    (define-values (tau exp-cnt tot-min) (fp-base-half-depletion-horizon-sec fp patches))
    (define rem-val (fp-ally-remaining-mining-value fp patches geysers))
    (define-values (cx cy act-cnt)
      (fp-active-mining-defense-centroid fp patches #:fallback-x 32.5 #:fallback-y 32.5))
    (define anchor (fp-active-mining-frontier-anchor fp 167.5 167.5 patches))
    (and (< tau 85.0)
         (= exp-cnt 1)
         (> tot-min 5000.0)
         (> rem-val 8000.0)
         (= act-cnt 1)
         (> cx 90.0)
         (> cy 100.0)
         (> (car anchor) 95.0)
         (> (cdr anchor) 110.0))))

(require 'typed-bridge-check)

(define (mk-unit id sym x y
                 #:hp [hp 100.0]
                 #:shield [sh 0.0]
                 #:bp [bp 1.0]
                 #:vespene [vc #f])
  (define h0
    (hasheq 'id id 'tag id 'type sym 'x x 'y y
            'hp hp 'max-hp hp
            'shield sh 'shields sh 'max-shield sh
            'build-progress bp))
  (if vc (hash-set h0 'vespene-contents vc) h0))

(define (mk-lotv-base-patches base-id cx cy small-val large-val)
  (append
   (for/list ([i (in-range 4)])
     (hasheq 'id (+ base-id i)
             'x (+ cx -4.0 (* 1.0 i))
             'y (- cy 3.0)
             'mineral-contents small-val))
   (for/list ([i (in-range 4)])
     (hasheq 'id (+ base-id 4 i)
             'x (+ cx -4.0 (* 1.0 i))
             'y (+ cy 3.0)
             'mineral-contents large-val))))

(define (mk-workers start-id sym cx cy n)
  (for/list ([i (in-range n)])
    (mk-unit (+ start-id i) sym (+ cx (* 0.2 (modulo i 4))) (+ cy (* 0.2 (quotient i 4))) #:hp 45.0)))

(define (dist2d x1 y1 x2 y2)
  (sqrt (+ (sqr (- x1 x2)) (sqr (- y1 y2)))))

;; -----------------------------------------------------------------------------
;; 1. Upgrade #1: Exact `900M/1800M` Patch-Halving Depletion Horizon
;; -----------------------------------------------------------------------------
(define l92p2-regime-suite
  (test-suite
   "l92p2-perception-and-regime-suite"

(test-case "Upgrade #1: fp-base-half-depletion-horizon-sec computes exact 900M/1800M tau_half and edge guards"
  (define th-main (mk-unit 1 'command-center 32.5 32.5 #:hp 1500.0))
  (define th-nat  (mk-unit 2 'orbital-command 62.5 32.5 #:hp 1500.0))
  (define th-3rd  (mk-unit 3 'orbital-command 32.5 68.5 #:hp 1500.0))

  ;; 16 SCVs at Main, 16 SCVs at Nat, only 2 transferring SCVs at 3rd (< 4 active threshold)
  (define workers
    (append (mk-workers 100 'scv 31.0 32.5 16)
            (mk-workers 200 'scv 61.0 32.5 16)
            (mk-workers 300 'scv 31.0 68.5 2)))
  (define fp (build-frame-perception (SC2-SECONDS->FRAMES 420) workers (list th-main th-nat th-3rd) '() '() #:race 'Terran))

  ;; Check 1: Empty mineral-patches gracefully returns (+inf.0 0 0.0)
  (define-values (tau-empty exp-empty min-empty)
    (fp-base-half-depletion-horizon-sec fp '()))
  (check-equal? tau-empty +inf.0)
  (check-equal? exp-empty 0)
  (check-= min-empty 0.0 1e-6)

  ;; Check 2: Fresh 900M/1800M patches at Main & Nat -> tau_half = 3600 / (16 * 0.94) = 239.36s (> 85s)
  (define fresh-patches
    (append (mk-lotv-base-patches 1000 32.5 32.5 900 1800)
            (mk-lotv-base-patches 1100 62.5 32.5 900 1800)))
  (define-values (tau-fresh exp-fresh min-fresh)
    (fp-base-half-depletion-horizon-sec fp fresh-patches))
  (check-= tau-fresh (/ 3600.0 (* 16.0 0.94)) 0.05)
  (check-equal? exp-fresh 0)
  (check-= min-fresh 21600.0 1e-6)

  ;; Check 3: Main small patches worn to 225M each (sum=900M -> 900 / 15.04 = 59.84s <= 85s!),
  ;; Nat fresh (900M/1800M), and 3rd has tiny 50M patches with only 2 workers (< 4 workers -> ignored for tau_half!)
  (define worn-patches
    (append (mk-lotv-base-patches 2000 32.5 32.5 225 1125)
            (mk-lotv-base-patches 2100 62.5 32.5 900 1800)
            (mk-lotv-base-patches 2200 32.5 68.5 50 50)))
  (define-values (tau-worn exp-worn min-worn)
    (fp-base-half-depletion-horizon-sec fp worn-patches))
  (check-= tau-worn (/ 900.0 (* 16.0 0.94)) 0.05)
  (check-true (<= tau-worn 85.0))
  (check-equal? exp-worn 1)
  (check-= min-worn (+ 5400.0 10800.0 400.0) 1e-6)

  ;; Check 4: Typed Racket bridge compiles and executes cleanly with zero chaperone mismatch
  (check-true (run-typed-perception-bridge-checks)))

;; -----------------------------------------------------------------------------
;; 2. Upgrade #3: Remaining-Mineral-Weighted Defense Spine & 5th-Base Frontier Shift
;; -----------------------------------------------------------------------------
(test-case "Upgrade #3: Mined-out Main/Nat/3rd shifts defense centroid and 7.0t frontier anchor to live 4th/5th bases"
  ;; 5-base split map:
  ;;   Main (32.5, 32.5): 0M, 0G (completely mined out)
  ;;   Nat  (62.5, 32.5): 40M, 0G (< 150 depleted dirt)
  ;;   3rd  (118.0, 95.0): 80M, 0G (closest to enemy (167.5, 167.5), but < 150 mined out!)
  ;;   4th  (35.0, 105.0): 5400M + 2 * 1000G = 7400 value
  ;;   5th  (82.0, 118.0): 7200M + 2 * 1500G = 10200 value (closest LIVE >= 600 base to enemy!)
  (define th1 (mk-unit 11 'nexus 32.5 32.5 #:hp 1000.0 #:shield 1000.0))
  (define th2 (mk-unit 12 'nexus 62.5 32.5 #:hp 1000.0 #:shield 1000.0))
  (define th3 (mk-unit 13 'nexus 118.0 95.0 #:hp 1000.0 #:shield 1000.0))
  (define th4 (mk-unit 14 'nexus 35.0 105.0 #:hp 1000.0 #:shield 1000.0))
  (define th5 (mk-unit 15 'nexus 82.0 118.0 #:hp 1000.0 #:shield 1000.0))
  (define gas4 (mk-unit 24 'assimilator 31.0 105.0 #:hp 450.0 #:shield 450.0 #:vespene 1000))
  (define gas5 (mk-unit 25 'assimilator 78.0 118.0 #:hp 450.0 #:shield 450.0 #:vespene 1500))
  (define gas1-empty (mk-unit 21 'assimilator 29.0 32.5 #:hp 450.0 #:shield 450.0 #:vespene 0))

  (define patches-5b
    (append (list (hasheq 'id 301 'x 60.0 'y 32.5 'mineral-contents 40)
                  (hasheq 'id 302 'x 116.0 'y 95.0 'mineral-contents 80))
            (mk-lotv-base-patches 400 35.0 105.0 450 900)   ;; 4*450 + 4*900 = 5400M
            (mk-lotv-base-patches 500 82.0 118.0 600 1200))) ;; 4*600 + 4*1200 = 7200M

  (define workers-5b
    (append (mk-workers 700 'probe 34.0 105.0 16)
            (mk-workers 750 'probe 81.0 118.0 16)))

  (define fp-5b
    (build-frame-perception (SC2-SECONDS->FRAMES 900)
                            workers-5b
                            (list th1 th2 th3 th4 th5 gas1-empty gas4 gas5)
                            '() '()
                            #:race 'Protoss))

  ;; Total remaining mining value = (40 + 80 + 5400 + 7200) + 2*(1000 + 1500) = 12720 + 5000 = 17720
  (define tot-val (fp-ally-remaining-mining-value fp-5b patches-5b))
  (check-= tot-val 17720.0 1e-6)

  ;; Fallback when mineral-patches is empty: 1800 * 16 * 2 + 2*(1000 + 1500) = 57600 + 5000 = 62600
  (define fallback-val (fp-ally-remaining-mining-value fp-5b '()))
  (check-= fallback-val 62600.0 1e-6)

  ;; Defense centroid ignores mined-out Main/Nat/3rd (< 150) and weights ONLY 4th (7400) & 5th (10200)!
  (define-values (dcx dcy active-b-cnt)
    (fp-active-mining-defense-centroid fp-5b patches-5b #:fallback-x 32.5 #:fallback-y 32.5))
  (check-equal? active-b-cnt 2)
  (define exp-cx (/ (+ (* 7400.0 35.0) (* 10200.0 82.0)) 17600.0))
  (define exp-cy (/ (+ (* 7400.0 105.0) (* 10200.0 118.0)) 17600.0))
  (check-= dcx exp-cx 0.05)
  (check-= dcy exp-cy 0.05)

  ;; Frontier anchor ignores mined-out 3rd (118, 95) despite it being closer to enemy (167.5, 167.5),
  ;; selecting live 5th base (82.0, 118.0) stepped 7.0t toward (167.5, 167.5)!
  (define anchor (fp-active-mining-frontier-anchor fp-5b 167.5 167.5 patches-5b))
  (check-= (dist2d 82.0 118.0 (car anchor) (cdr anchor)) 7.0 0.05)
  (check-true (< (dist2d (car anchor) (cdr anchor) 167.5 167.5)
                 (dist2d 82.0 118.0 167.5 167.5))))

;; -----------------------------------------------------------------------------
;; 3. Upgrade #5: MAP / Credible-Pressure Regime Commitment vs Continuous Blending
;; -----------------------------------------------------------------------------
(test-case "Upgrade #5: select-committed-scenario-regime eliminates 2.5-base mini-median trap and snaps on threat-covered?"
  ;; Bimodal posterior: 55% macro-3base (3 bases @ 5:00) vs 45% two-base-timing (2 bases @ 5:00)
  (define bimodal-w '((macro-3base . 0.55) (two-base-timing . 0.45)))

  ;; Uncovered threat (threat-covered? = #f, pressure-prob = 0.45 >= 0.35):
  ;; locks onto two-base-timing -> discrete 2 bases, delayed 3rd, 1 upgrade bay!
  (define-values (reg-uncov pprob-uncov)
    (select-committed-scenario-regime bimodal-w #:threat-covered? #f))
  (check-eq? reg-uncov 'two-base-timing)
  (check-= pprob-uncov 0.45 1e-6)
  (check-equal? (pro-scenario-committed-bases-at 'PvT 300.0 bimodal-w #:threat-covered? #f) 2)
  (check-equal? (pro-target-bases-at 'Protoss 'Terran (SC2-SECONDS->FRAMES 300.0)
                                     #:scenario-weights bimodal-w
                                     #:threat-covered? #f)
                2)
  (check-equal? (pro-desired-upgrade-bays 'Protoss 3 44
                                          #:scenario-weights bimodal-w
                                          #:threat-covered? #f)
                1)

  ;; Covered threat (threat-covered? = #t after surviving timing window):
  ;; snaps cleanly to MAP macro-3base -> discrete 3 bases at 5:00, fast 233s 3rd, 2 upgrade bays!
  (define-values (reg-cov pprob-cov)
    (select-committed-scenario-regime bimodal-w #:threat-covered? #t))
  (check-eq? reg-cov 'macro-3base)
  (check-= pprob-cov 0.45 1e-6)
  (check-equal? (pro-scenario-committed-bases-at 'PvT 300.0 bimodal-w #:threat-covered? #t) 3)
  (check-equal? (pro-target-bases-at 'Protoss 'Terran (SC2-SECONDS->FRAMES 300.0)
                                     #:scenario-weights bimodal-w
                                     #:threat-covered? #t)
                3)
  (check-equal? (pro-desired-upgrade-bays 'Protoss 3 44
                                          #:scenario-weights bimodal-w
                                          #:threat-covered? #t)
                2)

  ;; Discrete third-base timing snaps between exact bucket milestones (no 320s linear average!)
  (define third-uncov
    (pro-third-frame 'Protoss 'Terran #:scenario-weights bimodal-w #:threat-covered? #f))
  (define third-cov
    (pro-third-frame 'Protoss 'Terran #:scenario-weights bimodal-w #:threat-covered? #t))
  (check-equal? third-uncov (SC2-SECONDS->FRAMES (pro-scenario-expected-third-sec 'PvT 'two-base-timing)))
  (check-equal? third-cov (SC2-SECONDS->FRAMES (pro-scenario-expected-third-sec 'PvT 'macro-3base)))
  (check-true (> (- third-uncov third-cov) (SC2-SECONDS->FRAMES 120.0)))

  ;; Tech-harass MAP selection when tech-harass-expand > macro-3base and pressure < 0.35
  (define harass-w '((tech-harass-expand . 0.52) (macro-3base . 0.28) (one-base-pressure-or-cheese . 0.20)))
  (define-values (reg-har pprob-har)
    (select-committed-scenario-regime harass-w #:threat-covered? #f))
  (check-eq? reg-har 'tech-harass-expand)
  (check-= pprob-har 0.20 1e-6)

  ;; Continuous worker & army-supply targets remain smoothly blended (not step-jumped)
  (define f-6m (SC2-SECONDS->FRAMES 360.0))
  (define w-m3 (pro-target-workers-at 'Protoss 'Terran f-6m #:scenario 'macro-3base))
  (define w-2b (pro-target-workers-at 'Protoss 'Terran f-6m #:scenario 'two-base-timing))
  (define w-bl (pro-target-workers-at 'Protoss 'Terran f-6m #:scenario-weights bimodal-w))
  (check-= w-bl (+ (* 0.55 w-m3) (* 0.45 w-2b)) 1e-4))

;; -----------------------------------------------------------------------------
;; 4. Upgrades #4 & #6: OWM Regime, Economic Horizon Ratio & Anti-Counter T3
;; -----------------------------------------------------------------------------
(test-case "Upgrades #4 & #6: OWM economic-horizon ratio, regime commitment, anti-counter T3 & 35-field ABI"
  (define owm-2b (make-opponent-world-model 'Terran))
  ;; Enemy Terran stuck on 1-2 bases with confirmed empty 3rd & 4th pads at 13:00 (780s)
  (define obs-turtle
    (hasheq 'frame (SC2-SECONDS->FRAMES 780)
            'race 'Zerg 'enemy-race 'Terran
            'ally-units (list (mk-unit 10 'zergling 120.6 120.6 #:hp 35.0)
                              (mk-unit 11 'zergling 103.8 103.8 #:hp 35.0))
            'ally-buildings (list (mk-unit 1 'hive 32.5 32.5 #:hp 2500.0))
            'enemy-units (append
                          (for/list ([i (in-range 7)])
                            (mk-unit (+ 500 i) 'viking (+ 150.0 i) 155.0 #:hp 135.0)))
            'enemy-buildings (list (mk-unit 601 'orbital-command 167.5 167.5 #:hp 1500.0)
                                   (mk-unit 602 'planetary-fortress 142.4 142.4 #:hp 1500.0)
                                   (mk-unit 603 'refinery 164.0 167.5 #:hp 500.0)
                                   (mk-unit 604 'refinery 167.5 164.0 #:hp 500.0)
                                   (mk-unit 605 'starport 160.0 160.0 #:hp 1300.0))
            'base-x 32.5 'base-y 32.5 'natural-x 62.5 'natural-y 32.5
            'enemy-x 167.5 'enemy-y 167.5))
  (define sum-2b (step-opponent-world-model! owm-2b obs-turtle))
  (define sig-2b (owm-build-control-signals sum-2b))

  ;; ABI check: opponent-world-summary MUST remain strictly 35 fields!
  (check-equal? (sub1 (vector-length (struct->vector sum-2b))) 35)

  ;; OWM committed regime locks onto pressure when stopped-expanding & uncovered, snaps to macro/tech when covered
  (define owm-1b (make-opponent-world-model 'Protoss))
  (define sum-1b
    (step-opponent-world-model!
     owm-1b
     (hasheq 'frame (SC2-SECONDS->FRAMES 190)
             'race 'Terran 'enemy-race 'Protoss
             'ally-units (list (mk-unit 1 'reaper 140.0 167.5 #:hp 60.0))
             'ally-buildings (list (mk-unit 2 'orbital-command 32.5 32.5 #:hp 1500.0))
             'enemy-units (list (mk-unit 801 'stalker 155.0 160.0 #:hp 80.0 #:shield 80.0))
             'enemy-buildings (list (mk-unit 810 'nexus 167.5 167.5 #:hp 1000.0 #:shield 1000.0)
                                    (mk-unit 811 'assimilator 164.0 167.5 #:hp 450.0 #:shield 450.0)
                                    (mk-unit 812 'assimilator 167.5 164.0 #:hp 450.0 #:shield 450.0)
                                    (mk-unit 813 'stargate 160.0 160.0 #:hp 600.0 #:shield 600.0))
             'base-x 32.5 'base-y 32.5 'natural-x 62.5 'natural-y 32.5
             'enemy-x 167.5 'enemy-y 167.5)))
  (check-not-false (memq (owm-committed-scenario-regime sum-1b #:threat-covered? #f #:our-race 'Terran)
                         '(one-base-pressure-or-cheese two-base-timing defensive-anti-allin))
                   "uncovered 1-base 2-gas Protoss locks pressure regime")
  (check-not-false (memq (owm-committed-scenario-regime sum-1b #:threat-covered? #t #:our-race 'Terran)
                         '(macro-3base tech-harass-expand))
                   "covered threat snaps cleanly to macro/tech regime")

  ;; Economic-horizon ratio:
  ;; Neutral #f belief defaults cleanly to 1.0
  (check-= (owm-economic-horizon-ratio #f) 1.0 1e-6)

  ;; Ahead on map resources (5-base Zerg with 32,000 remaining value vs 2-base depleted enemy @ 13:00) -> >= 1.25
  (define enemy-rem-turtle (owm-enemy-remaining-mining-value sig-2b #:frame (SC2-SECONDS->FRAMES 780)))
  (define ratio-ahead
    (owm-economic-horizon-ratio sig-2b
                                #:ally-remaining-mining-val 32000.0
                                #:ally-minerals 1200.0
                                #:ally-gas 600.0
                                #:frame (SC2-SECONDS->FRAMES 780)))
  (check-true (< enemy-rem-turtle 15000.0))
  (check-true (>= ratio-ahead 1.25) (format "expected ratio-ahead >= 1.25, got ~a" ratio-ahead))

  ;; Behind on map resources (mined-out 2-base ally vs 5-base rich enemy) -> <= 0.82
  (define belief-rich-enemy
    (hasheq 'frame (SC2-SECONDS->FRAMES 720)
            'estimated-bases 5
            'estimated-gases 8
            'cum-min 18000
            'cum-gas 5500
            'unseen-min 1500
            'unseen-gas 800))
  (define ratio-behind
    (owm-economic-horizon-ratio belief-rich-enemy
                                #:ally-remaining-mining-val 1500.0
                                #:ally-minerals 300.0
                                #:ally-gas 150.0
                                #:frame (SC2-SECONDS->FRAMES 720)))
  (check-true (<= ratio-behind 0.82) (format "expected ratio-behind <= 0.82, got ~a" ratio-behind))

  ;; Anti-counter T3 recommendation:
  ;; 1) 7 Vikings in `sig-2b` -> 'orthogonal-ground-t3
  (check-eq? (owm-anti-counter-t3-recommendation sig-2b 'Zerg) 'orthogonal-ground-t3)
  ;; 2) 6 Corruptors / 8 Phoenixes / 4 Thors -> 'orthogonal-ground-t3
  (check-eq? (owm-anti-counter-t3-recommendation (hasheq 'corruptor 6) 'Protoss) 'orthogonal-ground-t3)
  ;; Tempests can hit ground units. Even a large anti-air escort must
  ;; not trigger a ground-only transition while Tempests are present.
  (check-false (owm-anti-counter-t3-recommendation (hasheq 'tempest 5) 'Zerg))
  (check-false (owm-anti-counter-t3-recommendation (hasheq 'tempest 1 'phoenix 8) 'Zerg))
  (check-eq? (owm-anti-counter-t3-recommendation (hasheq 'phoenix 8) 'Zerg) 'orthogonal-ground-t3)
  (check-eq? (owm-anti-counter-t3-recommendation (hasheq 'thor-ap 4) 'Zerg) 'orthogonal-ground-t3)
  ;; 3) 5 Immortals / 5 Siege Tanks (mixed sieged+unsieged) / 5 Lurkers (burrowed) / 4 Colossi / 4 Disruptors -> 'orthogonal-air-t3
  (check-eq? (owm-anti-counter-t3-recommendation (hasheq 'immortal 5) 'Zerg) 'orthogonal-air-t3)
  (check-eq? (owm-anti-counter-t3-recommendation (hasheq 'siege-tank 2 'siege-tank-sieged 3) 'Protoss) 'orthogonal-air-t3)
  (check-eq? (owm-anti-counter-t3-recommendation (hasheq 'lurker-burrowed 5) 'Protoss) 'orthogonal-air-t3)
  (check-eq? (owm-anti-counter-t3-recommendation (hasheq 'colossus 4) 'Terran) 'orthogonal-air-t3)
  (check-eq? (owm-anti-counter-t3-recommendation (hasheq 'disruptor 4) 'Protoss) 'orthogonal-air-t3)
  ;; 4) Balanced combined arms (6 Vikings + 6 Siege Tanks) or small counts -> #f
  (check-false (owm-anti-counter-t3-recommendation (hasheq 'viking 6 'siege-tank-sieged 6) 'Protoss))
  (check-false (owm-anti-counter-t3-recommendation (hasheq 'viking 3 'immortal 2) 'Zerg))
  (check-false (owm-anti-counter-t3-recommendation #f 'Terran)))))

(define fail-count (run-tests l92p2-regime-suite))
(unless (zero? fail-count)
  (exit 1))
(printf "l92p2-perception-and-regime-test: ALL TESTS PASSED\n")
