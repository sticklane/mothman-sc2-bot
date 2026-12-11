#lang racket/base

;; =============================================================================
;; `tests/macro-ability-policy-test.rkt`
;; Loop 62 Phase 2 Unit Verification Suite for:
;;   1. `lib/plan/macro-ability-policy.rkt` (Terran MULE vs Scan, safe mineral
;;      patch selector, Protoss Nexus Energy Recharge vs Chrono Boost arbitration,
;;      early 0:00-5:00 Probe Chrono Boost)
;;   2. `sc2-upgrade-researcher-slot` single-source authority across ALL 70+
;;      upgrade symbols & legacy aliases in `lib/priority-macro-brain.rkt`
;;   3. Live-observation (`live-obs? = #t`) `4126` duplicate-cast guards in
;;      `lib/plan/static-defense.rkt` and `lib/plan/situational-counter.rkt`
;; =============================================================================

(require racket/list
         racket/set
         (only-in "../lib/sc2-game-constants.rkt"
                  sc2-spell-cast-range)
         (only-in "../lib/perception/frame-perception.rkt"
                  build-frame-perception)
         "../lib/plan/macro-ability-policy.rkt"
         "../lib/sc2-tech-graph.rkt"
         (only-in "../lib/plan/static-defense.rkt"
                  plan-shield-battery-and-nexus-overcharge-tactics)
         (only-in "../lib/plan/situational-counter.rkt"
                  evaluate-situational-counter-plan
                  situational-counter-plan-ability-actions
                  situational-counter-plan-primary-situation))

(define passed 0)
(define failed 0)

(define (check-true name cond-val)
  (if cond-val
      (set! passed (add1 passed))
      (begin
        (set! failed (add1 failed))
        (eprintf "FAIL [~a]\n" name))))

(define (check-eq name got want)
  (if (equal? got want)
      (set! passed (add1 passed))
      (begin
        (set! failed (add1 failed))
        (eprintf "FAIL [~a]: got ~s, want ~s\n" name got want))))

;; Helper constructors
(define (mk-oc tag energy [x 30.0] [y 30.0])
  (macro-oc-info tag x y (exact->inexact energy)))

(define (mk-th tag sym x y #:completed? [completed? #t] #:flying? [flying? #f])
  (macro-th-info tag sym x y completed? flying?))

(define (mk-min tag x y [contents 1500] #:visible? [visible? #t])
  (macro-mineral-info tag x y contents visible?))

(define (mk-self sym tid x y [z 8.0]
                 #:structure? [structure? #f]
                 #:worker? [worker? #f]
                 #:completed? [completed? #t])
  (macro-self-unit-info sym tid x y z structure? worker? completed?))

(define (mk-enemy sym tid x y [z 8.0]
                  #:cloak [cloak 0]
                  #:burrowed? [burrowed? #f]
                  #:flying? [flying? #f])
  (macro-enemy-info sym tid x y z cloak burrowed? flying?))

(define (mk-nx tag energy [x 30.0] [y 30.0]
               #:training-probe? [tp? #t]
               #:chrono-buffed? [cb? #f])
  (macro-nexus-info tag x y (exact->inexact energy) tp? cb?))

(define (mk-caster tag sym x y energy #:hallucination? [hal? #f])
  (macro-caster-info tag sym x y (exact->inexact energy) hal?))

(define std-scvs
  (for/list ([i (in-range 16)])
    (mk-self 'scv 45 (+ 26.0 (* 0.2 i)) 30.0 #:worker? #t)))

(define std-rax (mk-self 'barracks 21 38.0 34.0 #:structure? #t))
(define std-oc-self (mk-self 'orbital-command 132 30.0 30.0 #:structure? #t))
(define std-marines6
  (for/list ([i (in-range 6)])
    (mk-self 'marine 48 (+ 36.0 (* 0.3 i)) 32.0)))

(define std-ths (list (mk-th 101 'orbital-command 30.0 30.0)))

;; =============================================================================
;; 1. Terran MULE vs Scan Policy (`evaluate-terran-mule-policy`)
;; =============================================================================

;; 1a. Unprovoked TvT and TvZ: 50.0e floor on all OCs (never starved!)
(let ()
  (define latch (make-macro-policy-latch))
  (define p-tvt
    (evaluate-terran-mule-policy
     #:latch latch #:loop 5800
     #:ready-ocs (list (mk-oc 101 55.0) (mk-oc 102 52.0 56.0 30.0))
     #:self-units (append (list std-oc-self std-rax) std-scvs std-marines6)
     #:enemy-units '()
     #:townhalls (list (mk-th 101 'orbital-command 30.0 30.0) (mk-th 102 'orbital-command 56.0 30.0))
     #:worker-count 16
     #:known-enemy-race 'Terran))
  (check-true "tvt-unprovoked-not-hard-blocked" (not (terran-mule-policy-result-hard-blocked? p-tvt)))
  (check-true "tvt-unprovoked-not-uphill" (not (terran-mule-policy-result-uphill-scan-reserve? p-tvt)))
  (check-eq "tvt-unprovoked-no-proactive-ocs" (terran-mule-policy-result-proactive-scan-oc-tags p-tvt) '())
  (check-true "tvt-unprovoked-oc1-mules-at-55e" (terran-oc-mule-allowed? p-tvt 101 55.0))
  (check-true "tvt-unprovoked-oc2-mules-at-52e" (terran-oc-mule-allowed? p-tvt 102 52.0))

  ;; Unprovoked TvZ even with enemy burrowed CreepTumor (137) visible -> still 50.0e!
  (reset-macro-policy-latch-for-new-match! latch)
  (define p-tvz
    (evaluate-terran-mule-policy
     #:latch latch #:loop 5800
     #:ready-ocs (list (mk-oc 101 55.0) (mk-oc 102 52.0 56.0 30.0))
     #:self-units (append (list std-oc-self std-rax) std-scvs std-marines6)
     #:enemy-units (list (mk-enemy 'creep-tumor-burrowed 137 45.0 30.0 #:cloak 1 #:burrowed? #t))
     #:townhalls (list (mk-th 101 'orbital-command 30.0 30.0) (mk-th 102 'orbital-command 56.0 30.0))
     #:worker-count 16
     #:known-enemy-race 'Zerg))
  (check-true "tvz-creep-tumor-no-hard-block" (not (terran-mule-policy-result-hard-blocked? p-tvz)))
  (check-true "tvz-creep-tumor-no-latch" (not (macro-policy-latch-seen-enemy-cloak? latch)))
  (check-true "tvz-creep-tumor-oc1-mules" (terran-oc-mule-allowed? p-tvz 101 55.0))
  (check-true "tvz-creep-tumor-oc2-mules" (terran-oc-mule-allowed? p-tvz 102 52.0)))

;; 1b. Unprovoked TvP >= 4:00 (5376f): 2-OC holds ONLY OC#1 @ 100e (OC#2 @ 50e); 3-OC holds top-2 @ 100e (OC#3 @ 50e)
(let ()
  (define latch (make-macro-policy-latch))
  (define p-tvp-2oc
    (evaluate-terran-mule-policy
     #:latch latch #:loop 5800
     #:ready-ocs (list (mk-oc 101 80.0) (mk-oc 102 60.0 56.0 30.0))
     #:self-units (append (list std-oc-self std-rax) std-scvs std-marines6)
     #:enemy-units '()
     #:townhalls (list (mk-th 101 'orbital-command 30.0 30.0) (mk-th 102 'orbital-command 56.0 30.0))
     #:worker-count 16
     #:known-enemy-race 'Protoss))
  (check-eq "tvp-4m-2oc-top1-reserved" (terran-mule-policy-result-proactive-scan-oc-tags p-tvp-2oc) '(101))
  (check-eq "tvp-4m-2oc-floor-100" (terran-mule-policy-result-proactive-scan-floor p-tvp-2oc) 100.0)
  (check-true "tvp-4m-2oc-oc1-holds-at-80e" (not (terran-oc-mule-allowed? p-tvp-2oc 101 80.0)))
  (check-true "tvp-4m-2oc-oc1-mules-at-100e" (terran-oc-mule-allowed? p-tvp-2oc 101 100.0))
  (check-true "tvp-4m-2oc-oc2-mules-at-60e" (terran-oc-mule-allowed? p-tvp-2oc 102 60.0))

  (define p-tvp-3oc
    (evaluate-terran-mule-policy
     #:latch latch #:loop 5820
     #:ready-ocs (list (mk-oc 101 90.0) (mk-oc 102 75.0 56.0 30.0) (mk-oc 103 60.0 80.0 30.0))
     #:self-units (append (list std-oc-self std-rax) std-scvs std-marines6)
     #:enemy-units '()
     #:townhalls (list (mk-th 101 'orbital-command 30.0 30.0)
                       (mk-th 102 'orbital-command 56.0 30.0)
                       (mk-th 103 'orbital-command 80.0 30.0))
     #:worker-count 16
     #:known-enemy-race 'Protoss))
  (check-eq "tvp-4m-3oc-top2-reserved" (terran-mule-policy-result-proactive-scan-oc-tags p-tvp-3oc) '(101 102))
  (check-true "tvp-4m-3oc-oc1-holds" (not (terran-oc-mule-allowed? p-tvp-3oc 101 90.0)))
  (check-true "tvp-4m-3oc-oc2-holds" (not (terran-oc-mule-allowed? p-tvp-3oc 102 75.0)))
  (check-true "tvp-4m-3oc-oc3-mules" (terran-oc-mule-allowed? p-tvp-3oc 103 60.0)))

;; 1c. TvP DT/WarpPrism scouted -> BOTH OCs hold 101.0e (even before 4:00 & persists via latch!)
(let ()
  (define latch (make-macro-policy-latch))
  (define p-dt-seen
    (evaluate-terran-mule-policy
     #:latch latch #:loop 4800
     #:ready-ocs (list (mk-oc 101 100.0) (mk-oc 102 100.0 56.0 30.0))
     #:self-units (append (list std-oc-self std-rax) std-scvs std-marines6)
     #:enemy-units (list (mk-enemy 'warp-prism 81 95.0 95.0 #:flying? #t))
     #:townhalls (list (mk-th 101 'orbital-command 30.0 30.0) (mk-th 102 'orbital-command 56.0 30.0))
     #:worker-count 16
     #:known-enemy-race 'Protoss))
  (check-eq "tvp-dt-prism-2oc-reserved" (terran-mule-policy-result-proactive-scan-oc-tags p-dt-seen) '(101 102))
  (check-eq "tvp-dt-prism-floor-101" (terran-mule-policy-result-proactive-scan-floor p-dt-seen) 101.0)
  (check-true "tvp-dt-prism-oc1-holds-100e" (not (terran-oc-mule-allowed? p-dt-seen 101 100.0)))
  (check-true "tvp-dt-prism-oc2-holds-100e" (not (terran-oc-mule-allowed? p-dt-seen 102 100.0)))
  (check-true "tvp-dt-prism-oc1-mules-101e" (terran-oc-mule-allowed? p-dt-seen 101 101.0))

  ;; After Warp Prism leaves vision, latch persists 2-OC 101e reserve; Raven or ready Turret clears it!
  (define p-dt-latched
    (evaluate-terran-mule-policy
     #:latch latch #:loop 4900
     #:ready-ocs (list (mk-oc 101 100.0) (mk-oc 102 100.0 56.0 30.0))
     #:self-units (append (list std-oc-self std-rax) std-scvs std-marines6)
     #:enemy-units '()
     #:townhalls (list (mk-th 101 'orbital-command 30.0 30.0) (mk-th 102 'orbital-command 56.0 30.0))
     #:worker-count 16
     #:known-enemy-race 'Protoss))
  (check-true "tvp-dt-prism-persists-after-fow" (not (terran-oc-mule-allowed? p-dt-latched 102 100.0)))

  (define p-with-raven
    (evaluate-terran-mule-policy
     #:latch latch #:loop 4920
     #:ready-ocs (list (mk-oc 101 60.0) (mk-oc 102 60.0 56.0 30.0))
     #:self-units (append (list std-oc-self std-rax (mk-self 'raven 56 35.0 30.0)) std-scvs std-marines6)
     #:enemy-units '()
     #:townhalls (list (mk-th 101 'orbital-command 30.0 30.0) (mk-th 102 'orbital-command 56.0 30.0))
     #:worker-count 16
     #:known-enemy-race 'Protoss))
  (check-eq "raven-clears-proactive-scan" (terran-mule-policy-result-proactive-scan-oc-tags p-with-raven) '())
  (check-true "raven-allows-50e-mule" (terran-oc-mule-allowed? p-with-raven 101 60.0))

  (define p-with-1-turret
    (evaluate-terran-mule-policy
     #:latch latch #:loop 4940
     #:ready-ocs (list (mk-oc 101 60.0) (mk-oc 102 60.0 56.0 30.0))
     #:self-units (append (list std-oc-self std-rax (mk-self 'missile-turret 23 32.0 32.0 #:structure? #t #:completed? #t))
                          std-scvs std-marines6)
     #:enemy-units '()
     #:townhalls (list (mk-th 101 'orbital-command 30.0 30.0) (mk-th 102 'orbital-command 56.0 30.0))
     #:worker-count 16
     #:known-enemy-race 'Protoss))
  (check-eq "single-turret-keeps-proactive-scan" (terran-mule-policy-result-proactive-scan-oc-tags p-with-1-turret) '(101 102))

  (define p-with-2-turrets
    (evaluate-terran-mule-policy
     #:latch latch #:loop 4960
     #:ready-ocs (list (mk-oc 101 60.0) (mk-oc 102 60.0 56.0 30.0))
     #:self-units (append (list std-oc-self std-rax
                                (mk-self 'missile-turret 23 32.0 32.0 #:structure? #t #:completed? #t)
                                (mk-self 'missile-turret 23 56.0 32.0 #:structure? #t #:completed? #t))
                          std-scvs std-marines6)
     #:enemy-units '()
     #:townhalls (list (mk-th 101 'orbital-command 30.0 30.0) (mk-th 102 'orbital-command 56.0 30.0))
     #:worker-count 16
     #:known-enemy-race 'Protoss))
  (check-eq "two-ready-turrets-clear-noncloak-proactive-scan" (terran-mule-policy-result-proactive-scan-oc-tags p-with-2-turrets) '())
  (check-true "two-ready-turrets-allow-50e-mule" (terran-oc-mule-allowed? p-with-2-turrets 101 60.0)))

;; 1d. TvT Banshee/StarportTL scouted -> top-1 OC holds 100.0e (OC#2 MULEs at 50e)
(let ()
  (define latch (make-macro-policy-latch))
  (define p-tvt-stl
    (evaluate-terran-mule-policy
     #:latch latch #:loop 5900
     #:ready-ocs (list (mk-oc 101 80.0) (mk-oc 102 60.0 56.0 30.0))
     #:self-units (append (list std-oc-self std-rax) std-scvs std-marines6)
     #:enemy-units (list (mk-enemy 'starport-techlab 41 120.0 120.0))
     #:townhalls (list (mk-th 101 'orbital-command 30.0 30.0) (mk-th 102 'orbital-command 56.0 30.0))
     #:worker-count 16
     #:known-enemy-race 'Terran))
  (check-eq "tvt-stl-top1-reserved" (terran-mule-policy-result-proactive-scan-oc-tags p-tvt-stl) '(101))
  (check-true "tvt-stl-oc1-holds-80e" (not (terran-oc-mule-allowed? p-tvt-stl 101 80.0)))
  (check-true "tvt-stl-oc2-mules-60e" (terran-oc-mule-allowed? p-tvt-stl 102 60.0)))

;; 1e. Active uncovered cloak=1 or burrowed combat enemy within 32t -> hard-blocked? = #t even at 200e!
(let ()
  (define latch (make-macro-policy-latch))
  (define p-hard-cloak
    (evaluate-terran-mule-policy
     #:latch latch #:loop 6100
     #:ready-ocs (list (mk-oc 101 200.0))
     #:self-units (append (list std-oc-self std-rax) std-scvs std-marines6)
     #:enemy-units (list (mk-enemy 'dark-templar 76 42.0 32.0 #:cloak 1))
     #:townhalls std-ths
     #:worker-count 16
     #:known-enemy-race 'Protoss))
  (check-true "uncovered-dt-within-32t-hard-blocks" (terran-mule-policy-result-hard-blocked? p-hard-cloak))
  (check-true "uncovered-dt-blocks-even-at-200e" (not (terran-oc-mule-allowed? p-hard-cloak 101 200.0))))

;; 1f. Isolated Arena `sc2-ab-t10` (<= 8 SCVs, 0 macro infra, >= 6 Marines, OC @ 100e) -> holds 101e Scan!
(let ()
  (define latch (make-macro-policy-latch))
  (define p-t10
    (evaluate-terran-mule-policy
     #:latch latch #:loop 16
     #:ready-ocs (list (mk-oc 101 100.0))
     #:self-units (append (list std-oc-self) (take std-scvs 6) std-marines6)
     #:enemy-units '()
     #:townhalls std-ths
     #:worker-count 6
     #:known-enemy-race 'Protoss))
  (check-eq "arena-t10-top1-reserved" (terran-mule-policy-result-proactive-scan-oc-tags p-t10) '(101))
  (check-eq "arena-t10-floor-101" (terran-mule-policy-result-proactive-scan-floor p-t10) 101.0)
  (check-true "arena-t10-blocks-100e-mule" (not (terran-oc-mule-allowed? p-t10 101 100.0))))

;; 1g. Uphill Sieged Tank without air spotter -> 150.0e floor; WITH Viking spotter <= 16t -> clears to 50.0e!
(let ()
  (define latch (make-macro-policy-latch))
  (define tk-sieged (mk-self 'siege-tank-sieged 32 70.0 70.0 8.0))
  (define e-uphill  (mk-enemy 'stalker 74 70.0 82.0 10.0))
  (define p-uphill-blind
    (evaluate-terran-mule-policy
     #:latch latch #:loop 5000
     #:ready-ocs (list (mk-oc 101 120.0))
     #:self-units (append (list std-oc-self std-rax tk-sieged) std-scvs)
     #:enemy-units (list e-uphill)
     #:townhalls std-ths
     #:worker-count 16
     #:known-enemy-race 'Protoss))
  (check-true "uphill-tank-blind-reserves-150e" (terran-mule-policy-result-uphill-scan-reserve? p-uphill-blind))
  (check-true "uphill-tank-blind-blocks-120e" (not (terran-oc-mule-allowed? p-uphill-blind 101 120.0)))
  (check-true "uphill-tank-blind-allows-150e" (terran-oc-mule-allowed? p-uphill-blind 101 150.0))

  (define p-uphill-spotted
    (evaluate-terran-mule-policy
     #:latch latch #:loop 5020
     #:ready-ocs (list (mk-oc 101 120.0))
     #:self-units (append (list std-oc-self std-rax tk-sieged (mk-self 'viking-fighter 35 72.0 74.0 12.0)) std-scvs)
     #:enemy-units (list e-uphill)
     #:townhalls std-ths
     #:worker-count 16
     #:known-enemy-race 'Protoss))
  (check-true "uphill-tank-with-viking-clears-reserve" (not (terran-mule-policy-result-uphill-scan-reserve? p-uphill-spotted)))
  (check-true "uphill-tank-with-viking-allows-120e" (terran-oc-mule-allowed? p-uphill-spotted 101 120.0))

  ;; Blind uphill error 83 persists 44f then clears at +48f
  (define p-err83
    (evaluate-terran-mule-policy
     #:latch latch #:loop 5100
     #:ready-ocs (list (mk-oc 101 120.0))
     #:self-units (append (list std-oc-self std-rax) std-scvs)
     #:enemy-units '()
     #:townhalls std-ths
     #:worker-count 16
     #:known-enemy-race 'Terran
     #:blind-uphill-err-now? #t))
  (define p-err83-still
    (evaluate-terran-mule-policy
     #:latch latch #:loop 5130
     #:ready-ocs (list (mk-oc 101 120.0))
     #:self-units (append (list std-oc-self std-rax) std-scvs)
     #:enemy-units '()
     #:townhalls std-ths
     #:worker-count 16
     #:known-enemy-race 'Terran))
  (define p-err83-clear
    (evaluate-terran-mule-policy
     #:latch latch #:loop 5148
     #:ready-ocs (list (mk-oc 101 120.0))
     #:self-units (append (list std-oc-self std-rax) std-scvs)
     #:enemy-units '()
     #:townhalls std-ths
     #:worker-count 16
     #:known-enemy-race 'Terran))
  (check-true "err83-reserves-150e" (terran-mule-policy-result-uphill-scan-reserve? p-err83))
  (check-true "err83-persists-30f" (terran-mule-policy-result-uphill-scan-reserve? p-err83-still))
  (check-true "err83-clears-at-48f" (not (terran-mule-policy-result-uphill-scan-reserve? p-err83-clear))))

;; =============================================================================
;; 2. Safe MULE Mineral Patch Selector (`select-safe-mule-mineral-patch-tag`)
;; =============================================================================

(let ()
  (define th1 (mk-th 201 'orbital-command 30.0 30.0))
  (define th2 (mk-th 202 'command-center 64.0 30.0))
  (define m-main (mk-min 301 25.0 30.0 1500))
  (define m-nat  (mk-min 302 69.0 30.0 1500))
  (define m-low  (mk-min 303 26.0 31.0 90))   ;; < 150 contents -> rejected
  (define m-fog  (mk-min 304 26.0 29.0 1500 #:visible? #f)) ;; not visible -> rejected

  ;; Combat enemy near Main (<= 11t) -> rejects Main patch 301, selects safe Nat patch 302
  (check-eq "safe-mule-rejects-threatened-main-picks-nat"
            (select-safe-mule-mineral-patch-tag
             30.0 30.0 (list th1 th2) (list m-main m-nat m-low m-fog)
             (list (mk-enemy 'zergling 105 28.0 30.0)))
            302)

  ;; Harmless enemy Probe/Overlord near Main -> ignored, selects closer rich Main patch 301!
  (check-eq "safe-mule-ignores-harmless-probe-and-overlord"
            (select-safe-mule-mineral-patch-tag
             30.0 30.0 (list th1 th2) (list m-main m-nat m-low m-fog)
             (list (mk-enemy 'probe 84 26.0 30.0)
                   (mk-enemy 'overlord 106 27.0 30.0 #:flying? #t)))
            301)

  ;; Both bases threatened -> returns 0 (never drop MULE into combat!)
  (check-eq "safe-mule-returns-0-when-all-bases-unsafe"
            (select-safe-mule-mineral-patch-tag
             30.0 30.0 (list th1 th2) (list m-main m-nat)
             (list (mk-enemy 'marine 48 28.0 30.0)
                   (mk-enemy 'marine 48 66.0 30.0)))
            0))

;; =============================================================================
;; 3. Protoss Nexus Energy Recharge (4126) vs Chrono Boost (3755)
;; =============================================================================

(let ()
  ;; 3a. Priority: HT (3) > Oracle (2) > Sentry (1) within cast-range <= 10t
  (define dec-prio
    (evaluate-protoss-nexus-recharge-policy
     #:ready-nexuses (list (mk-nx 401 70.0 30.0 30.0))
     #:ally-casters (list (mk-caster 501 'sentry 34.0 30.0 30.0)
                          (mk-caster 502 'oracle 35.0 30.0 30.0)
                          (mk-caster 503 'high-templar 38.0 30.0 40.0)
                          (mk-caster 504 'high-templar 31.0 30.0 20.0 #:hallucination? #t))
     #:enemy-units-present? #t
     #:recharge-available? #t
     #:recharge-off-cooldown? #t))
  (check-eq "recharge-picks-real-ht-over-oracle-sentry-and-halluc"
            (list (protoss-nexus-recharge-decision-cast-nexus-tag dec-prio)
                  (protoss-nexus-recharge-decision-cast-target-tag dec-prio))
            '(401 503))

  ;; 3b. Approaching caster in (cast-range, cast-range + 4.0] -> holds 50..99e Nexus in hold-nexus-tags, does NOT cast yet!
  (define live-recharge-range (exact->inexact (sc2-spell-cast-range 'nexus-energy-recharge 14.5)))
  (define approach-x (+ 30.0 live-recharge-range 2.0))
  (define dec-hold
    (evaluate-protoss-nexus-recharge-policy
     #:ready-nexuses (list (mk-nx 401 75.0 30.0 30.0) (mk-nx 402 120.0 30.0 30.0))
     #:ally-casters (list (mk-caster 503 'high-templar approach-x 30.0 40.0))
     #:enemy-units-present? #t
     #:recharge-available? #t
     #:recharge-off-cooldown? #t))
  (check-eq "recharge-approach-no-cast-yet" (protoss-nexus-recharge-decision-cast-nexus-tag dec-hold) #f)
  (check-true "recharge-approach-holds-75e-nx"
              (set-member? (protoss-nexus-recharge-decision-hold-nexus-tags dec-hold) 401))
  (check-true "recharge-approach-does-not-hold-120e-nx"
              (not (set-member? (protoss-nexus-recharge-decision-hold-nexus-tags dec-hold) 402)))

  ;; 3b2. Explicit 14.5t parity check (`#1704`/`#1705`): 13.0t fires cleanly, 16.5t holds in combat!
  (define dec-145-cast
    (evaluate-protoss-nexus-recharge-policy
     #:ready-nexuses (list (mk-nx 401 75.0 30.0 30.0))
     #:ally-casters (list (mk-caster 503 'sentry 43.0 30.0 85.0))
     #:enemy-units-present? #f
     #:recharge-available? #t
     #:recharge-off-cooldown? #t
     #:cast-range 14.5))
  (check-eq "recharge-14.5t-casts-at-13t"
            (list (protoss-nexus-recharge-decision-cast-nexus-tag dec-145-cast)
                  (protoss-nexus-recharge-decision-cast-target-tag dec-145-cast))
            '(401 503))

  (define dec-145-approach
    (evaluate-protoss-nexus-recharge-policy
     #:ready-nexuses (list (mk-nx 401 75.0 30.0 30.0))
     #:ally-casters (list (mk-caster 503 'high-templar 46.5 30.0 40.0))
     #:enemy-units-present? #t
     #:recharge-available? #t
     #:recharge-off-cooldown? #t
     #:cast-range 14.5))
  (check-eq "recharge-14.5t-approach-16.5t-no-cast"
            (protoss-nexus-recharge-decision-cast-nexus-tag dec-145-approach) #f)
  (check-true "recharge-14.5t-approach-16.5t-holds-75e-nx"
              (set-member? (protoss-nexus-recharge-decision-hold-nexus-tags dec-145-approach) 401))

  ;; 3c. Unavailable or on cooldown -> no cast, empty holds
  (define dec-cd
    (evaluate-protoss-nexus-recharge-policy
     #:ready-nexuses (list (mk-nx 401 75.0 30.0 30.0))
     #:ally-casters (list (mk-caster 503 'high-templar 35.0 30.0 40.0))
     #:enemy-units-present? #t
     #:recharge-available? #t
     #:recharge-off-cooldown? #f))
  (check-eq "recharge-on-cd-no-cast" (protoss-nexus-recharge-decision-cast-nexus-tag dec-cd) #f)
  (check-true "recharge-on-cd-no-holds" (set-empty? (protoss-nexus-recharge-decision-hold-nexus-tags dec-cd)))

  ;; 3c2. L63B (`#1752` Bug #2A): Out-of-combat (`enemy-units-present? = #f`) Recharge `<= cast-range`
  ;;      casts immediately (preferring in-range Sentry over out-of-range HT), AND approaching casters
  ;;      in `(cast-range, eff-hold-range]` STILL hold `50..99e` Nexus energy out of combat!
  (define dec-peace-cast
    (evaluate-protoss-nexus-recharge-policy
     #:ready-nexuses (list (mk-nx 401 70.0 30.0 30.0) (mk-nx 402 70.0 60.0 30.0))
     #:ally-casters (list (mk-caster 501 'sentry 36.0 30.0 35.0)
                          (mk-caster 503 'high-templar approach-x 30.0 40.0)
                          (mk-caster 505 'oracle 65.0 30.0 30.0))
     #:enemy-units-present? #f
     #:recharge-available? #t
     #:recharge-off-cooldown? #t))
  (check-eq "recharge-peace-in-range-casts-sentry-ignores-out-of-range-ht"
            (list (protoss-nexus-recharge-decision-cast-nexus-tag dec-peace-cast)
                  (protoss-nexus-recharge-decision-cast-target-tag dec-peace-cast))
            '(401 501))
  (check-true "recharge-peace-does-not-hold-chrono-on-second-nx-once-casting"
              (set-empty? (protoss-nexus-recharge-decision-hold-nexus-tags dec-peace-cast)))

  (define dec-peace-approach
    (evaluate-protoss-nexus-recharge-policy
     #:ready-nexuses (list (mk-nx 401 75.0 30.0 30.0) (mk-nx 402 120.0 30.0 30.0))
     #:ally-casters (list (mk-caster 503 'high-templar 51.0 30.0 90.0))
     #:enemy-units-present? #f
     #:recharge-available? #t
     #:recharge-off-cooldown? #t
     #:cast-range 17.5
     #:approach-hold-range 22.0))
  (check-eq "recharge-peace-approach-no-cast" (protoss-nexus-recharge-decision-cast-nexus-tag dec-peace-approach) #f)
  (check-true "recharge-peace-approach-holds-75e-nx-within-22t"
              (set-member? (protoss-nexus-recharge-decision-hold-nexus-tags dec-peace-approach) 401))
  (check-true "recharge-peace-approach-does-not-hold-120e-nx"
              (not (set-member? (protoss-nexus-recharge-decision-hold-nexus-tags dec-peace-approach) 402)))

  ;; 3c3. L63B (`#1752` Bug #2A): `< 100.0e` dry threshold across HT/Oracle/Sentry/Mothership:
  ;;      95.0e Sentry & 90.0e Mothership fire out of combat; 100.0e Sentry does NOT.
  (define dec-sentry-95
    (evaluate-protoss-nexus-recharge-policy
     #:ready-nexuses (list (mk-nx 401 70.0 30.0 30.0))
     #:ally-casters (list (mk-caster 506 'sentry 36.0 30.0 95.0))
     #:enemy-units-present? #f
     #:recharge-available? #t
     #:recharge-off-cooldown? #t))
  (check-eq "recharge-sentry-95e-out-of-combat-fires"
            (list (protoss-nexus-recharge-decision-cast-nexus-tag dec-sentry-95)
                  (protoss-nexus-recharge-decision-cast-target-tag dec-sentry-95))
            '(401 506))

  (define dec-mothership-90
    (evaluate-protoss-nexus-recharge-policy
     #:ready-nexuses (list (mk-nx 401 70.0 30.0 30.0))
     #:ally-casters (list (mk-caster 508 'mothership 36.0 30.0 90.0))
     #:enemy-units-present? #f
     #:recharge-available? #t
     #:recharge-off-cooldown? #t))
  (check-eq "recharge-mothership-90e-out-of-combat-fires"
            (list (protoss-nexus-recharge-decision-cast-nexus-tag dec-mothership-90)
                  (protoss-nexus-recharge-decision-cast-target-tag dec-mothership-90))
            '(401 508))

  (define dec-sentry-100
    (evaluate-protoss-nexus-recharge-policy
     #:ready-nexuses (list (mk-nx 401 70.0 30.0 30.0))
     #:ally-casters (list (mk-caster 507 'sentry 36.0 30.0 100.0))
     #:enemy-units-present? #f
     #:recharge-available? #t
     #:recharge-off-cooldown? #t))
  (check-eq "recharge-sentry-100e-does-not-fire"
            (protoss-nexus-recharge-decision-cast-nexus-tag dec-sentry-100)
            #f)

  ;; 3d. Early Probe Chrono Boost (< 6720f, < 50 workers) boosts self when no dry caster <= 20.0t,
  ;;     when Recharge is ON cooldown (`#:recharge-off-cooldown? #f`), or when Nexus >= 100e;
  ;;     yields BOTH in combat & out of combat when Recharge is off cooldown and dry caster <= 20.0t!
  (define pairs-peace-clear
    (select-early-probe-chrono-pairs
     #:loop 2400
     #:worker-count 24
     #:ready-nexuses (list (mk-nx 401 55.0 30.0 30.0 #:training-probe? #t #:chrono-buffed? #f)
                           (mk-nx 402 55.0 60.0 30.0 #:training-probe? #t #:chrono-buffed? #t))
     #:ally-casters (list (mk-caster 503 'sentry 36.0 30.0 100.0))
     #:enemy-units-present? #f
     #:recharge-available? #t
     #:caster-ready? (lambda (_) #t)
     #:target-ready? (lambda (_) #t)))
  (check-eq "early-chrono-boosts-unbuffed-probe-nx-when-caster-full" pairs-peace-clear '((401 . 401)))

  (define pairs-peace-yield-sentry-19t
    (select-early-probe-chrono-pairs
     #:loop 2400
     #:worker-count 24
     #:ready-nexuses (list (mk-nx 401 55.0 30.0 30.0 #:training-probe? #t #:chrono-buffed? #f))
     #:ally-casters (list (mk-caster 506 'sentry 49.0 30.0 95.0))
     #:enemy-units-present? #f
     #:recharge-available? #t
     #:recharge-off-cooldown? #t
     #:caster-ready? (lambda (_) #t)
     #:target-ready? (lambda (_) #t)))
  (check-eq "early-chrono-yields-out-of-combat-near-dry-sentry-19t" pairs-peace-yield-sentry-19t '())

  (define pairs-peace-cd-allows-chrono
    (select-early-probe-chrono-pairs
     #:loop 2400
     #:worker-count 24
     #:ready-nexuses (list (mk-nx 401 55.0 30.0 30.0 #:training-probe? #t #:chrono-buffed? #f))
     #:ally-casters (list (mk-caster 506 'sentry 49.0 30.0 95.0))
     #:enemy-units-present? #f
     #:recharge-available? #t
     #:recharge-off-cooldown? #f
     #:caster-ready? (lambda (_) #t)
     #:target-ready? (lambda (_) #t)))
  (check-eq "early-chrono-boosts-when-recharge-on-cooldown" pairs-peace-cd-allows-chrono '((401 . 401)))

  (define pairs-peace-21t-allows-chrono
    (select-early-probe-chrono-pairs
     #:loop 2400
     #:worker-count 24
     #:ready-nexuses (list (mk-nx 401 55.0 30.0 30.0 #:training-probe? #t #:chrono-buffed? #f))
     #:ally-casters (list (mk-caster 506 'sentry 51.0 30.0 95.0))
     #:enemy-units-present? #f
     #:recharge-available? #t
     #:recharge-off-cooldown? #t
     #:caster-ready? (lambda (_) #t)
     #:target-ready? (lambda (_) #t)))
  (check-eq "early-chrono-boosts-when-dry-caster-beyond-20t" pairs-peace-21t-allows-chrono '((401 . 401)))

  (define pairs-peace-105e-ok
    (select-early-probe-chrono-pairs
     #:loop 2400
     #:worker-count 24
     #:ready-nexuses (list (mk-nx 401 105.0 30.0 30.0 #:training-probe? #t #:chrono-buffed? #f))
     #:ally-casters (list (mk-caster 506 'sentry 43.0 30.0 85.0))
     #:enemy-units-present? #f
     #:recharge-available? #t
     #:caster-ready? (lambda (_) #t)
     #:target-ready? (lambda (_) #t)))
  (check-eq "early-chrono-boosts-105e-nx-preserving-50e-for-recharge" pairs-peace-105e-ok '((401 . 401)))

  (define pairs-yield
    (select-early-probe-chrono-pairs
     #:loop 2400
     #:worker-count 24
     #:ready-nexuses (list (mk-nx 401 55.0 30.0 30.0 #:training-probe? #t #:chrono-buffed? #f))
     #:ally-casters (list (mk-caster 503 'high-templar 36.0 30.0 40.0))
     #:enemy-units-present? #t
     #:recharge-available? #t
     #:caster-ready? (lambda (_) #t)
     #:target-ready? (lambda (_) #t)))
  (check-eq "early-chrono-yields-to-recharge-near-dry-ht" pairs-yield '())

  (define pairs-late
    (select-early-probe-chrono-pairs
     #:loop 7000
     #:worker-count 24
     #:ready-nexuses (list (mk-nx 401 55.0 30.0 30.0 #:training-probe? #t #:chrono-buffed? #f))
     #:ally-casters '()
     #:enemy-units-present? #f
     #:recharge-available? #t
     #:caster-ready? (lambda (_) #t)
     #:target-ready? (lambda (_) #t)))
  (check-eq "early-chrono-stops-after-5m" pairs-late '()))

;; =============================================================================
;; 4. `sc2-upgrade-researcher-slot`: ALL 70+ Upgrade Symbols & Legacy Aliases
;; =============================================================================

(define expected-upgrade-slots
  (list
   ;; Terran Engineering Bay
   (cons 'terran-infantry-weapons-1 'engineering-bay)
   (cons 'terran-infantry-weapons-2 'engineering-bay)
   (cons 'terran-infantry-weapons-3 'engineering-bay)
   (cons 'terran-infantry-armor-1 'engineering-bay)
   (cons 'terran-infantry-armor-2 'engineering-bay)
   (cons 'terran-infantry-armor-3 'engineering-bay)
   (cons 'hi-sec-auto-tracking 'engineering-bay)
   ;; Terran Armory
   (cons 'terran-vehicle-weapons-1 'armory)
   (cons 'terran-vehicle-weapons-2 'armory)
   (cons 'terran-vehicle-weapons-3 'armory)
   (cons 'terran-vehicle-and-ship-plating-1 'armory)
   (cons 'terran-vehicle-and-ship-plating-2 'armory)
   (cons 'terran-vehicle-and-ship-plating-3 'armory)
   (cons 'terran-ship-weapons-1 'armory)
   (cons 'terran-ship-weapons-2 'armory)
   (cons 'terran-ship-weapons-3 'armory)
   ;; Terran Tech Labs, Ghost Academy, Fusion Core
   (cons 'stimpack 'barracks-techlab)
   (cons 'combat-shield 'barracks-techlab)
   (cons 'concussive-shells 'barracks-techlab)
   (cons 'drilling-claws 'factory-techlab)
   (cons 'infernal-pre-igniter 'factory-techlab)
   (cons 'smart-servos 'factory-techlab)
   (cons 'cyclone-lock-on-damage 'factory-techlab)
   (cons 'banshee-cloak 'starport-techlab)
   (cons 'hyperflight-rotors 'starport-techlab)
   (cons 'interference-matrix 'starport-techlab)
   (cons 'personal-cloaking 'ghost-academy)
   (cons 'weapon-refit 'fusion-core)
   (cons 'advanced-ballistics 'fusion-core)
   ;; Protoss Forge, CyberCore, Twilight, RoboBay, Templar, DarkShrine, FleetBeacon
   (cons 'protoss-ground-weapons-1 'forge)
   (cons 'protoss-ground-weapons-2 'forge)
   (cons 'protoss-ground-weapons-3 'forge)
   (cons 'protoss-ground-armor-1 'forge)
   (cons 'protoss-ground-armor-2 'forge)
   (cons 'protoss-ground-armor-3 'forge)
   (cons 'protoss-shields-1 'forge)
   (cons 'protoss-shields-2 'forge)
   (cons 'protoss-shields-3 'forge)
   (cons 'warp-gate-research 'cybernetics-core)
   (cons 'protoss-air-weapons-1 'cybernetics-core)
   (cons 'protoss-air-weapons-2 'cybernetics-core)
   (cons 'protoss-air-weapons-3 'cybernetics-core)
   (cons 'protoss-air-armor-1 'cybernetics-core)
   (cons 'protoss-air-armor-2 'cybernetics-core)
   (cons 'protoss-air-armor-3 'cybernetics-core)
   (cons 'charge 'twilight-council)
   (cons 'blink 'twilight-council)
   (cons 'resonating-glaives 'twilight-council)
   (cons 'extended-thermal-lance 'robotics-bay)
   (cons 'gravitic-booster 'robotics-bay)
   (cons 'gravitic-drive 'robotics-bay)
   (cons 'psi-storm 'templar-archive)
   (cons 'shadow-strike 'dark-shrine)
   (cons 'flux-vanes 'fleet-beacon)
   (cons 'anion-pulse-crystals 'fleet-beacon)
   ;; Zerg Evo, Pool, Townhall, RW, BN, HydraDen, LurkerDen, InfPit, UltraCavern, Spire
   (cons 'zerg-missile-weapons-1 'evolution-chamber)
   (cons 'zerg-missile-weapons-2 'evolution-chamber)
   (cons 'zerg-missile-weapons-3 'evolution-chamber)
   (cons 'zerg-ground-armor-1 'evolution-chamber)
   (cons 'zerg-ground-armor-2 'evolution-chamber)
   (cons 'zerg-ground-armor-3 'evolution-chamber)
   (cons 'zerg-melee-weapons-1 'evolution-chamber)
   (cons 'zerg-melee-weapons-2 'evolution-chamber)
   (cons 'zerg-melee-weapons-3 'evolution-chamber)
   (cons 'metabolic-boost 'spawning-pool)
   (cons 'zergling-attackspeed 'spawning-pool)
   (cons 'pneumatized-carapace 'townhall)
   (cons 'burrow 'townhall)
   (cons 'glial-reconstitution 'roach-warren)
   (cons 'tunneling-claws 'roach-warren)
   (cons 'centrifical-hooks 'baneling-nest)
   (cons 'grooved-spines 'hydralisk-den)
   (cons 'muscular-augments 'hydralisk-den)
   (cons 'seismic-spines 'lurker-den)
   (cons 'adaptive-talons 'lurker-den)
   (cons 'neural-parasite 'infestation-pit)
   (cons 'chitinous-plating 'ultralisk-cavern)
   (cons 'anabolic-synthesis 'ultralisk-cavern)
   (cons 'zerg-flyer-weapons-1 'spire)
   (cons 'zerg-flyer-weapons-2 'spire)
   (cons 'zerg-flyer-weapons-3 'spire)
   (cons 'zerg-flyer-armor-1 'spire)
   (cons 'zerg-flyer-armor-2 'spire)
   (cons 'zerg-flyer-armor-3 'spire)))

(for ([p (in-list expected-upgrade-slots)])
  (check-eq (format "upgrade-slot-~a" (car p))
            (sc2-upgrade-researcher-slot (car p))
            (cdr p)))

;; Non-upgrade symbols MUST return #f
(check-eq "upgrade-slot-non-upgrade-marine" (sc2-upgrade-researcher-slot 'marine) #f)
(check-eq "upgrade-slot-non-upgrade-nexus" (sc2-upgrade-researcher-slot 'nexus) #f)

;; =============================================================================
;; 5. Phase 2 Duplicate `4126` Live-Obs Guards (`static-defense.rkt` & `situational-counter.rkt`)
;; =============================================================================

(let ()
  (define sd-base-obs
    (hash 'frame 5000
          'ally-units (list (hash 'id 601 'type 'high-templar 'x 34.0 'y 30.0 'energy 20.0 'hp 40.0 'max-hp 40.0))
          'ally-buildings (list (hash 'id 602 'type 'nexus 'x 30.0 'y 30.0 'energy 80.0 'hp 1000.0 'max-hp 1000.0 'build-progress 1.0))
          'enemy-units (list (hash 'id 603 'type 'marine 'x 60.0 'y 60.0 'hp 45.0))))
  (define sd-offline-acts (plan-shield-battery-and-nexus-overcharge-tactics sd-base-obs))
  (define sd-live-acts (plan-shield-battery-and-nexus-overcharge-tactics (hash-set sd-base-obs 'live-obs? #t)))
  (define (has-recharge? acts)
    (and (ormap (lambda (a) (and (list? a) (>= (length a) 3) (eq? (third a) 'nexus-energy-recharge))) acts) #t))
  (check-true "static-defense-emits-4126-offline" (has-recharge? sd-offline-acts))
  (check-true "static-defense-suppresses-duplicate-4126-live" (not (has-recharge? sd-live-acts)))

  (define sc-obs-off
    (hash 'frame 8000 'race 'Protoss 'enemy-race 'Terran
          'ally-units (list (hash 'id 701 'type 'high-templar 'x 34.0 'y 30.0 'energy 20.0))
          'ally-buildings (list (hash 'id 702 'type 'nexus 'x 30.0 'y 30.0 'energy 80.0 'build-progress 1.0))
          'enemy-units (list (hash 'id 703 'type 'ghost 'x 80.0 'y 80.0)
                             (hash 'id 704 'type 'ghost 'x 81.0 'y 80.0))))
  (define sc-plan-off (evaluate-situational-counter-plan sc-obs-off 'Protoss 'Terran 8000))
  (define sc-plan-live (evaluate-situational-counter-plan (hash-set sc-obs-off 'live-obs? #t) 'Protoss 'Terran 8000))
  (check-true "situational-counter-suppresses-duplicate-4126-live"
              (not (has-recharge? (situational-counter-plan-ability-actions sc-plan-live))))
  (check-true "situational-counter-keeps-offline-4126-compat"
              (or (not (eq? (situational-counter-plan-primary-situation sc-plan-off) 'late-game-spellcaster-standoff))
                  (has-recharge? (situational-counter-plan-ability-actions sc-plan-off)))))

;; =============================================================================
;; 6. Loop 64 A4 & A5: Dynamic Phase/Situation Chrono Boost, OC Scan Reserve,
;;    Multi-Widow-Mine Reserve, & Terran Supply Drop (`255`) Policy
;; =============================================================================

(let ()
  ;; 6a. Protoss Chrono Boost 4:00 Pivot & Gateway Sink Elimination
  (define c-nx (macro-chrono-candidate-info 101 'nexus))
  (define c-cy (macro-chrono-candidate-info 102 'cybernetics-core))
  (define c-fg (macro-chrono-candidate-info 103 'forge))
  (define c-rb (macro-chrono-candidate-info 104 'robotics-facility))
  (define c-sg (macro-chrono-candidate-info 105 'stargate))
  (define c-gw (macro-chrono-candidate-info 106 'gateway))
  (define c-wg (macro-chrono-candidate-info 107 'warp-gate))

  ;; Phase 0-4m (< 5376f & < 34w): Nexus > CyberCore > Robo > Gateway
  (check-eq "l64-chrono-0-4m-picks-nexus-first"
            (macro-chrono-candidate-info-tag
             (select-protoss-chrono-target-policy
              #:candidates (list c-gw c-rb c-cy c-nx)
              #:loop 2400 #:worker-count 22 #:nexus-energy 60.0))
            101)
  (check-true "l64-chrono-0-4m-early-rush-prioritizes-gate-over-nexus"
              (and (> (score-protoss-chrono-target-policy 'gateway #:loop 2200 #:worker-count 18
                                                          #:early-ling-or-worker-rush? #t #:early-gate-defenders 1)
                      900.0)
                   (< (score-protoss-chrono-target-policy 'nexus #:loop 2200 #:worker-count 18
                                                          #:early-ling-or-worker-rush? #t #:early-gate-defenders 1)
                      0.0)))

  ;; Sharp 4:00 Pivot (>= 5376f OR >= 34w): TechUpgrades (955) > Robo (900) > Stargate (860) > Nexus (600 only if idle tech/robo & <56w)
  (check-eq "l64-chrono-4m-picks-forge-over-robo-nexus-gate"
            (macro-chrono-candidate-info-tag
             (select-protoss-chrono-target-policy
              #:candidates (list c-nx c-gw c-rb c-fg c-sg)
              #:loop 5600 #:worker-count 36 #:nexus-energy 75.0 #:under-pressure? #t))
            103)
  (check-eq "l64-chrono-4m-picks-robo-over-stargate-nexus-gate"
            (macro-chrono-candidate-info-tag
             (select-protoss-chrono-target-policy
              #:candidates (list c-nx c-gw c-sg c-rb)
              #:loop 6200 #:worker-count 40 #:nexus-energy 75.0))
            104)
  (check-eq "l64-chrono-4m-suppresses-gateway-even-under-pressure"
            (select-protoss-chrono-target-policy
             #:candidates (list c-gw c-wg)
             #:loop 9000 #:worker-count 58 #:nexus-energy 85.0 #:under-pressure? #t #:army-supply 24.0)
            #f)
  (check-eq "l64-chrono-4m-allows-nexus-when-no-tech-robo-busy-and-under-56w"
            (macro-chrono-candidate-info-tag
             (select-protoss-chrono-target-policy
              #:candidates (list c-nx c-gw)
              #:loop 6200 #:worker-count 44 #:nexus-energy 75.0))
            101)
  (check-eq "l64-chrono-4m-bleeds-gateway-only-at-150e-plus"
            (macro-chrono-candidate-info-tag
             (select-protoss-chrono-target-policy
              #:candidates (list c-gw)
              #:loop 11000 #:worker-count 68 #:nexus-energy 155.0))
            106)
  (check-eq "l64-chrono-4m-allows-gateway-on-main-breach-under-6-army"
            (macro-chrono-candidate-info-tag
             (select-protoss-chrono-target-policy
              #:candidates (list c-gw)
              #:loop 6400 #:worker-count 40 #:nexus-energy 65.0
              #:main-base-breach? #t #:army-supply 4.0))
            106)
  ;; L64B (`#1814` Bug #4): Post-4m Nexus `< 66w` (+ `>= 125e` `< 72w` bleed) & Gateway `>= 100e` (`>= 125e` near dry caster)
  (check-eq "l64b-chrono-4m-allows-nexus-at-62w-when-no-unbuffed-tech-robo"
            (macro-chrono-candidate-info-tag
             (select-protoss-chrono-target-policy
              #:candidates (list c-nx c-gw)
              #:loop 9200 #:worker-count 62 #:nexus-energy 75.0))
            101)
  (check-true "l64b-chrono-4m-nexus-cap-bleed-125e-under-72w-stops-at-72w"
              (and (= (score-protoss-chrono-target-policy 'nexus #:loop 11000 #:worker-count 70
                                                          #:nexus-energy 130.0 #:has-busy-tech-or-robo? #t)
                      580.0)
                   (< (score-protoss-chrono-target-policy 'nexus #:loop 11000 #:worker-count 72
                                                          #:nexus-energy 130.0 #:has-busy-tech-or-robo? #t)
                      0.0)))
  (check-eq "l64b-chrono-4m-gateway-cap-bleed-at-105e-no-dry-caster"
            (macro-chrono-candidate-info-tag
             (select-protoss-chrono-target-policy
              #:candidates (list c-gw)
              #:loop 11000 #:worker-count 68 #:nexus-energy 105.0 #:dry-caster-near? #f))
            106)
  (check-eq "l64b-chrono-4m-gateway-holds-110e-near-dry-caster"
            (select-protoss-chrono-target-policy
             #:candidates (list c-gw)
             #:loop 11000 #:worker-count 68 #:nexus-energy 110.0 #:dry-caster-near? #t)
            #f)
  (check-eq "l64b-chrono-4m-gateway-bleeds-130e-near-dry-caster-preserving-50e-recharge"
            (macro-chrono-candidate-info-tag
             (select-protoss-chrono-target-policy
              #:candidates (list c-gw)
              #:loop 11000 #:worker-count 68 #:nexus-energy 130.0 #:dry-caster-near? #t))
            106)
  ;; Wire early probe chrono stops handing Nexus chrono at >= 4:00 w/ >= 28 probes!
  (check-eq "l64-early-probe-chrono-yields-after-4m-28w"
            (select-early-probe-chrono-pairs
             #:loop 5600 #:worker-count 30
             #:ready-nexuses (list (mk-nx 401 60.0 30.0 30.0 #:training-probe? #t #:chrono-buffed? #f))
             #:ally-casters '() #:enemy-units-present? #f #:recharge-available? #t
             #:caster-ready? (lambda (_) #t) #:target-ready? (lambda (_) #t))
            '())

  ;; 6b. Terran OC Policy: Multi-WM (>=2 even w/ Turret), cloak_seen top-2 OCs, >=8:00 & under-pressure top-1 OC
  (define latch64 (make-macro-policy-latch))
  (define p-wm2-with-turret
    (evaluate-terran-mule-policy
     #:latch latch64 #:loop 6000
     #:ready-ocs (list (mk-oc 101 80.0) (mk-oc 102 65.0 56.0 30.0))
     #:self-units (append (list std-oc-self std-rax (mk-self 'missile-turret 23 32.0 32.0 #:structure? #t #:completed? #t))
                          std-scvs std-marines6)
     #:enemy-units (list (mk-enemy 'widow-mine 498 90.0 90.0)
                         (mk-enemy 'widow-mine-burrowed 500 92.0 90.0 #:burrowed? #t))
     #:townhalls (list (mk-th 101 'orbital-command 30.0 30.0) (mk-th 102 'orbital-command 56.0 30.0))
     #:worker-count 32
     #:known-enemy-race 'Terran))
  (check-eq "l64-multi-wm-reserves-1-oc-even-with-home-turret"
            (terran-mule-policy-result-proactive-scan-oc-tags p-wm2-with-turret)
            '(101))
  (check-true "l64-multi-wm-oc1-holds-80e" (not (terran-oc-mule-allowed? p-wm2-with-turret 101 80.0)))
  (check-true "l64-multi-wm-oc2-mules-65e" (terran-oc-mule-allowed? p-wm2-with-turret 102 65.0))

  (reset-macro-policy-latch-for-new-match! latch64)
  (define p-cloak-top2
    (evaluate-terran-mule-policy
     #:latch latch64 #:loop 7000
     #:ready-ocs (list (mk-oc 101 90.0) (mk-oc 102 75.0 56.0 30.0) (mk-oc 103 60.0 80.0 30.0))
     #:self-units (append (list std-oc-self std-rax) std-scvs std-marines6)
     #:enemy-units (list (mk-enemy 'banshee 55 110.0 110.0 #:flying? #t))
     #:townhalls (list (mk-th 101 'orbital-command 30.0 30.0)
                       (mk-th 102 'orbital-command 56.0 30.0)
                       (mk-th 103 'orbital-command 80.0 30.0))
     #:worker-count 44
     #:known-enemy-race 'Terran))
  (check-eq "l64-cloak-seen-reserves-top2-ocs"
            (terran-mule-policy-result-proactive-scan-oc-tags p-cloak-top2)
            '(101 102))
  (check-true "l64-cloak-seen-oc3-mules-60e" (terran-oc-mule-allowed? p-cloak-top2 103 60.0))

  (reset-macro-policy-latch-for-new-match! latch64)
  (define p-8m-phase
    (evaluate-terran-mule-policy
     #:latch latch64 #:loop 11000
     #:ready-ocs (list (mk-oc 101 85.0) (mk-oc 102 65.0 56.0 30.0))
     #:self-units (append (list std-oc-self std-rax) std-scvs std-marines6)
     #:enemy-units '()
     #:townhalls (list (mk-th 101 'orbital-command 30.0 30.0) (mk-th 102 'orbital-command 56.0 30.0))
     #:worker-count 50
     #:known-enemy-race 'Zerg))
  (check-eq "l64-8m-phase-reserves-top1-oc"
            (terran-mule-policy-result-proactive-scan-oc-tags p-8m-phase)
            '(101))
  (check-true "l64-8m-phase-oc1-holds-85e" (not (terran-oc-mule-allowed? p-8m-phase 101 85.0)))
  (check-true "l64-8m-phase-oc2-mules-65e" (terran-oc-mule-allowed? p-8m-phase 102 65.0))

  (reset-macro-policy-latch-for-new-match! latch64)
  (define p-pressure-2b
    (evaluate-terran-mule-policy
     #:latch latch64 #:loop 6200
     #:ready-ocs (list (mk-oc 101 85.0) (mk-oc 102 65.0 56.0 30.0))
     #:self-units (append (list std-oc-self std-rax) std-scvs std-marines6)
     #:enemy-units '()
     #:townhalls (list (mk-th 101 'orbital-command 30.0 30.0) (mk-th 102 'orbital-command 56.0 30.0))
     #:worker-count 36
     #:known-enemy-race 'Zerg
     #:under-pressure? #t))
  (check-eq "l64-under-pressure-2b-reserves-top1-oc"
            (terran-mule-policy-result-proactive-scan-oc-tags p-pressure-2b)
            '(101))

  ;; 6c. Terran Supply Drop (`evaluate-terran-supply-drop-policy`)
  (define d-upg  (macro-depot-info 301 'supply-depot 32.0 32.0 #t #t))
  (define d-free (macro-depot-info 302 'supply-depot-lowered 35.0 32.0 #t #f))
  (define sd-go
    (evaluate-terran-supply-drop-policy
     #:loop 8000 #:supply-used 78 #:supply-cap 78
     #:ready-ocs (list (mk-oc 101 85.0) (mk-oc 102 65.0 56.0 30.0))
     #:depots (list d-upg d-free)
     #:under-pressure? #t #:cloak-seen? #f #:mule-policy p-pressure-2b))
  (check-eq "l64-supply-drop-prefers-unreserved-oc-and-fresh-depot"
            (list (terran-supply-drop-decision-oc-tag sd-go)
                  (terran-supply-drop-decision-depot-tag sd-go))
            '(102 302))
  (define sd-cloak-low
    (evaluate-terran-supply-drop-policy
     #:loop 8000 #:supply-used 78 #:supply-cap 78
     #:ready-ocs (list (mk-oc 101 85.0))
     #:depots (list d-free)
     #:under-pressure? #t #:cloak-seen? #t))
  (check-eq "l64-supply-drop-holds-under-cloak-below-100e"
            (terran-supply-drop-decision-oc-tag sd-cloak-low)
            #f)
  (define sd-cloak-105
    (evaluate-terran-supply-drop-policy
     #:loop 8000 #:supply-used 78 #:supply-cap 78
     #:ready-ocs (list (mk-oc 101 105.0))
     #:depots (list d-free)
     #:under-pressure? #t #:cloak-seen? #t))
  (check-eq "l64-supply-drop-fires-under-cloak-at-105e"
            (list (terran-supply-drop-decision-oc-tag sd-cloak-105)
                  (terran-supply-drop-decision-depot-tag sd-cloak-105))
            '(101 302))
  ;; Loop 65 (`#1831`/`#1833`): Fire SupplyDrop on real 4-12m supply blocks even when peaceful
  ;; (skip only when a Depot is already nearly done peacefully or not supply-blocked)!
  (define sd-peace
    (evaluate-terran-supply-drop-policy
     #:loop 8000 #:supply-used 78 #:supply-cap 78
     #:ready-ocs (list (mk-oc 101 85.0))
     #:depots (list d-free)
     #:under-pressure? #f))
  (check-eq "l65-supply-drop-fires-on-midgame-block-without-pressure"
            (list (terran-supply-drop-decision-oc-tag sd-peace)
                  (terran-supply-drop-decision-depot-tag sd-peace))
            '(101 302))
  (define sd-peace-nearly-done
    (evaluate-terran-supply-drop-policy
     #:loop 8000 #:supply-used 78 #:supply-cap 78
     #:ready-ocs (list (mk-oc 101 85.0))
     #:depots (list d-free)
     #:under-pressure? #f
     #:depot-nearly-done? #t))
  (check-eq "l65-supply-drop-skips-peaceful-when-depot-nearly-done"
            (terran-supply-drop-decision-oc-tag sd-peace-nearly-done)
            #f)
  (define sd-not-blocked
    (evaluate-terran-supply-drop-policy
     #:loop 8000 #:supply-used 76 #:supply-cap 78
     #:ready-ocs (list (mk-oc 101 85.0))
     #:depots (list d-free)
     #:under-pressure? #f))
  (check-eq "l65-supply-drop-skips-when-not-blocked"
            (terran-supply-drop-decision-oc-tag sd-not-blocked)
            #f)
  (check-eq "l65-chrono-4m-under-breach-promotes-robo-over-forge"
            (macro-chrono-candidate-info-tag
             (select-protoss-chrono-target-policy
              #:candidates (list c-nx c-fg c-rb c-gw)
              #:loop 8000 #:worker-count 44 #:nexus-energy 60.0 #:under-pressure? #t #:main-base-breach? #t))
            104)
  (define sd-cap192
    (evaluate-terran-supply-drop-policy
     #:loop 8000 #:supply-used 192 #:supply-cap 192
     #:ready-ocs (list (mk-oc 101 85.0))
     #:depots (list d-free)
     #:under-pressure? #t))
  (check-eq "l64-supply-drop-skips-at-192-plus-cap"
            (terran-supply-drop-decision-oc-tag sd-cap192)
            #f)

  ;; ---------------------------------------------------------------------------
  ;; Loop 67 Phase D (Contract 2): Bounded Arbiter Override-Signal Awareness
  ;; ---------------------------------------------------------------------------
  ;; 1. Terran MULE: `#:mineral-override-pressure? #t` relaxes non-cloak `phase-proactive-oc-limit`
  ;;    (1 -> 0) ONLY when peaceful, non-cloak (`cloak-proactive-oc-limit == 0`), >= 2 ready OCs,
  ;;    AND >= 1 OC already holds >= 100.0e.
  (define l67-oc-100 (mk-oc 201 100.0))
  (define l67-oc-65  (mk-oc 202 65.0))
  (define l67-oc-85  (mk-oc 203 85.0))
  (define l67-th1 (mk-th 201 'orbital-command 32.0 32.0))
  (define l67-th2 (mk-th 202 'orbital-command 52.0 36.0))
  (define l67-mule-baseline
    (evaluate-terran-mule-policy
     #:latch (make-macro-policy-latch)
     #:loop 11200 #:known-enemy-race 'Zerg #:active-bases 2 #:worker-count 44
     #:ready-ocs (list l67-oc-100 l67-oc-65)
     #:self-units '() #:enemy-units '()
     #:townhalls (list l67-th1 l67-th2)
     #:under-pressure? #f #:cloak-threat-known? #f #:mineral-override-pressure? #f))
  (check-eq "l67-mule-baseline-8m-holds-proactive-oc"
            (terran-mule-policy-result-proactive-scan-oc-tags l67-mule-baseline)
            '(201))
  (check-eq "l67-mule-baseline-8m-top-oc-floor-100"
            (hash-ref (terran-mule-policy-result-oc-energy-floor-ht l67-mule-baseline) 201)
            100.0)

  (define l67-mule-min-ovr
    (evaluate-terran-mule-policy
     #:latch (make-macro-policy-latch)
     #:loop 11200 #:known-enemy-race 'Zerg #:active-bases 2 #:worker-count 44
     #:ready-ocs (list l67-oc-100 l67-oc-65)
     #:self-units '() #:enemy-units '()
     #:townhalls (list l67-th1 l67-th2)
     #:under-pressure? #f #:cloak-threat-known? #f #:mineral-override-pressure? #t))
  (check-eq "l67-mule-min-override-relaxes-phase-oc-when-peaceful-noncloak-100e"
            (terran-mule-policy-result-proactive-scan-oc-tags l67-mule-min-ovr)
            '())
  (check-eq "l67-mule-min-override-lowers-top-oc-floor-to-50"
            (hash-ref (terran-mule-policy-result-oc-energy-floor-ht l67-mule-min-ovr) 201)
            50.0)

  ;; Guard: NEVER weaken cloak reserve when cloak-threat-known? is #t or vs Protoss DT window without detection!
  (define l67-mule-cloak-guard
    (evaluate-terran-mule-policy
     #:latch (make-macro-policy-latch)
     #:loop 11200 #:known-enemy-race 'Zerg #:active-bases 2 #:worker-count 44
     #:ready-ocs (list l67-oc-100 l67-oc-65)
     #:self-units '() #:enemy-units '()
     #:townhalls (list l67-th1 l67-th2)
     #:under-pressure? #f #:cloak-threat-known? #t #:mineral-override-pressure? #t))
  (check-eq "l67-mule-min-override-never-weakens-cloak-reserve"
            (terran-mule-policy-result-proactive-scan-oc-tags l67-mule-cloak-guard)
            '(201 202))
  (define l67-mule-tvp-dt-guard
    (evaluate-terran-mule-policy
     #:latch (make-macro-policy-latch)
     #:loop 11200 #:known-enemy-race 'Protoss #:active-bases 2 #:worker-count 44
     #:ready-ocs (list l67-oc-100 l67-oc-65)
     #:self-units '() #:enemy-units '()
     #:townhalls (list l67-th1 l67-th2)
     #:under-pressure? #f #:cloak-threat-known? #f #:mineral-override-pressure? #t))
  (check-eq "l67-mule-min-override-preserves-tvp-anti-dt-reserve-without-turret"
            (terran-mule-policy-result-proactive-scan-oc-tags l67-mule-tvp-dt-guard)
            '(201))

  ;; Guard: NEVER weaken < 100e reserve when no OC holds >= 100.0e!
  (define l67-mule-lt100-guard
    (evaluate-terran-mule-policy
     #:latch (make-macro-policy-latch)
     #:loop 11200 #:known-enemy-race 'Zerg #:active-bases 2 #:worker-count 44
     #:ready-ocs (list l67-oc-85 l67-oc-65)
     #:self-units '() #:enemy-units '()
     #:townhalls (list (mk-th 203 'orbital-command 32.0 32.0) l67-th2)
     #:under-pressure? #f #:cloak-threat-known? #f #:mineral-override-pressure? #t))
  (check-eq "l67-mule-min-override-never-weakens-below-100e"
            (terran-mule-policy-result-proactive-scan-oc-tags l67-mule-lt100-guard)
            '(203))
  (check-eq "l67-mule-lt100-blocks-85e-oc"
            (terran-oc-mule-allowed? l67-mule-lt100-guard 203 85.0)
            #f)

  ;; Guard: NEVER weaken under pressure or on 1 OC!
  (define l67-mule-pressure-guard
    (evaluate-terran-mule-policy
     #:latch (make-macro-policy-latch)
     #:loop 11200 #:known-enemy-race 'Zerg #:active-bases 2 #:worker-count 44
     #:ready-ocs (list l67-oc-100 l67-oc-65)
     #:self-units '() #:enemy-units '()
     #:townhalls (list l67-th1 l67-th2)
     #:under-pressure? #t #:cloak-threat-known? #f #:mineral-override-pressure? #t))
  (check-eq "l67-mule-min-override-never-weakens-under-pressure"
            (terran-mule-policy-result-proactive-scan-oc-tags l67-mule-pressure-guard)
            '(201))
  (define l67-mule-1oc-guard
    (evaluate-terran-mule-policy
     #:latch (make-macro-policy-latch)
     #:loop 11200 #:known-enemy-race 'Zerg #:active-bases 1 #:worker-count 22
     #:ready-ocs (list l67-oc-100)
     #:self-units '() #:enemy-units '()
     #:townhalls (list l67-th1)
     #:under-pressure? #f #:cloak-threat-known? #f #:mineral-override-pressure? #t))
  (check-eq "l67-mule-min-override-requires-at-least-2-ocs"
            (terran-mule-policy-result-proactive-scan-oc-tags l67-mule-1oc-guard)
            '(201))

  ;; 2. Protoss Chrono: bounded +25.0 for busy Robo (900 -> 925) & Stargate (860 -> 885) under
  ;;    `#:facility-override-pressure? #t` (still below Forge/Twilight 955 & never unlocking
  ;;    post-4m Gateway below energy floor!), plus +25.0 for Nexus (600 -> 625) under
  ;;    `#:mineral-override-pressure? #t` when < 60 workers and no busy tech/Robo.
  (define sc-rb-base
    (score-protoss-chrono-target-policy
     'robotics-facility #:loop 8000 #:worker-count 44 #:nexus-energy 60.0 #:has-busy-tech-or-robo? #t))
  (define sc-rb-fac
    (score-protoss-chrono-target-policy
     'robotics-facility #:loop 8000 #:worker-count 44 #:nexus-energy 60.0 #:has-busy-tech-or-robo? #t
     #:facility-override-pressure? #t))
  (define sc-sg-base
    (score-protoss-chrono-target-policy
     'stargate #:loop 8000 #:worker-count 44 #:nexus-energy 60.0 #:has-busy-tech-or-robo? #t))
  (define sc-sg-fac
    (score-protoss-chrono-target-policy
     'stargate #:loop 8000 #:worker-count 44 #:nexus-energy 60.0 #:has-busy-tech-or-robo? #t
     #:facility-override-pressure? #t))
  (define sc-fg-fac
    (score-protoss-chrono-target-policy
     'forge #:loop 8000 #:worker-count 44 #:nexus-energy 60.0 #:has-busy-tech-or-robo? #t
     #:facility-override-pressure? #t))
  (define sc-gw-fac-low-en
    (score-protoss-chrono-target-policy
     'gateway #:loop 8000 #:worker-count 44 #:nexus-energy 60.0 #:has-busy-tech-or-robo? #f
     #:facility-override-pressure? #t))
  (check-eq "l67-chrono-robo-bounded-plus-25" (- sc-rb-fac sc-rb-base) 25.0)
  (check-eq "l67-chrono-robo-925-below-forge-955" (< sc-rb-fac sc-fg-fac) #t)
  (check-eq "l67-chrono-stargate-bounded-plus-25" (- sc-sg-fac sc-sg-base) 25.0)
  (check-eq "l67-chrono-stargate-885-below-forge-955" (< sc-sg-fac sc-fg-fac) #t)
  (check-eq "l67-chrono-gateway-still-blocked-below-energy-floor" (<= sc-gw-fac-low-en 0.0) #t)
  (check-eq "l67-chrono-select-keeps-forge-ahead-of-boosted-robo"
            (macro-chrono-candidate-info-tag
             (select-protoss-chrono-target-policy
              #:candidates (list c-nx c-fg c-rb c-sg c-gw)
              #:loop 8000 #:worker-count 44 #:nexus-energy 60.0
              #:facility-override-pressure? #t))
            103)

  (define sc-nx-base
    (score-protoss-chrono-target-policy
     'nexus #:loop 8000 #:worker-count 44 #:nexus-energy 60.0 #:has-busy-tech-or-robo? #f))
  (define sc-nx-min
    (score-protoss-chrono-target-policy
     'nexus #:loop 8000 #:worker-count 44 #:nexus-energy 60.0 #:has-busy-tech-or-robo? #f
     #:mineral-override-pressure? #t))
  (define sc-nx-min-60w
    (score-protoss-chrono-target-policy
     'nexus #:loop 8000 #:worker-count 60 #:nexus-energy 60.0 #:has-busy-tech-or-robo? #f
     #:mineral-override-pressure? #t))
  (define sc-nx-min-busy-robo
    (score-protoss-chrono-target-policy
     'nexus #:loop 8000 #:worker-count 44 #:nexus-energy 60.0 #:has-busy-tech-or-robo? #t
     #:mineral-override-pressure? #t))
  (check-eq "l67-chrono-nexus-bounded-plus-25-under-60w" (- sc-nx-min sc-nx-base) 25.0)
  (check-eq "l67-chrono-nexus-no-boost-at-60w" sc-nx-min-60w 600.0)
  (check-eq "l67-chrono-nexus-no-boost-when-tech-busy" (<= sc-nx-min-busy-robo 0.0) #t))

;; =============================================================================
;; 7. Wave 38: Pre-Push `Scanner Sweep (399)` (100e OC, >= 16 Mech/Bio, Raven-On)
;;    & Defensive `< 75e` Sentry `4126` Recharge Priority over Rear HT/Oracle
;; =============================================================================
(let ()
  ;; 18-supply Mech army (`4` Tanks = 12, `2` Hellions = 4, `1` Raven = 2) at `(80, 80)` WITH `has-raven? = #t`:
  ;; 11t Raven sight < 13t fogged Siege Tank range -> fires pre-push scan 13.5t ahead `(93.5, 80.0)` on 105e OC!
  (define mech-raven-18
    (list (mk-self 'siege-tank 33 80.0 80.0)
          (mk-self 'siege-tank 33 80.0 80.0)
          (mk-self 'siege-tank 33 80.0 80.0)
          (mk-self 'siege-tank 33 80.0 80.0)
          (mk-self 'hellion 53 80.0 80.0)
          (mk-self 'hellion 53 80.0 80.0)
          (mk-self 'raven 56 80.0 80.0)))
  (define scan-mech-push
    (evaluate-terran-proactive-scan-policy
     #:loop 9000
     #:ready-ocs (list (mk-oc 801 95.0) (mk-oc 802 105.0))
     #:self-units mech-raven-18
     #:fog-splash-threat-xy '(98.0 . 80.0)))
  (check-eq "w38-pre-push-scan-fires-with-raven-on-105e-oc"
            (list (terran-scanner-sweep-decision-oc-tag scan-mech-push)
                  (terran-scanner-sweep-decision-reason scan-mech-push))
            '(802 proactive-army-advance-scan))
  (check-true "w38-pre-push-scan-projects-13-to-14t-ahead-of-army"
              (and (<= 93.0 (terran-scanner-sweep-decision-target-x scan-mech-push) 94.0)
                   (= (terran-scanner-sweep-decision-target-y scan-mech-push) 80.0)))

  ;; Negative guards: < 100e OC and < 16 combat supply do NOT fire
  (define scan-low-oc
    (evaluate-terran-proactive-scan-policy
     #:loop 9000 #:ready-ocs (list (mk-oc 801 95.0))
     #:self-units mech-raven-18 #:fog-splash-threat-xy '(98.0 . 80.0)))
  (check-eq "w38-pre-push-scan-holds-below-100e-oc"
            (terran-scanner-sweep-decision-oc-tag scan-low-oc) #f)
  (define scan-sub16
    (evaluate-terran-proactive-scan-policy
     #:loop 9000 #:ready-ocs (list (mk-oc 802 115.0))
     #:self-units (take mech-raven-18 4) #:fog-splash-threat-xy '(98.0 . 80.0)))
  (check-eq "w38-pre-push-scan-skips-under-16-supply"
            (terran-scanner-sweep-decision-oc-tag scan-sub16) #f)

  ;; Defensive < 75e Sentry at ramp `(39, 30)` beats rear HighTemplar `(32, 30)` & rear Oracle `(33, 30)`
  (define dec-def-sentry
    (evaluate-protoss-nexus-recharge-policy
     #:ready-nexuses (list (mk-nx 401 75.0 30.0 30.0))
     #:ally-casters (list (mk-caster 901 'high-templar 32.0 30.0 45.0)
                          (mk-caster 902 'oracle 33.0 30.0 30.0)
                          (mk-caster 903 'sentry 39.0 30.0 40.0))
     #:enemy-units-present? #t
     #:recharge-available? #t
     #:recharge-off-cooldown? #t))
  (check-eq "w38-recharge-prioritizes-front-defensive-sentry-over-rear-ht-and-oracle"
            (list (protoss-nexus-recharge-decision-cast-nexus-tag dec-def-sentry)
                  (protoss-nexus-recharge-decision-cast-target-tag dec-def-sentry))
            '(401 903))
  (define dec-pressure-sentry
    (evaluate-protoss-nexus-recharge-policy
     #:ready-nexuses (list (mk-nx 401 75.0 30.0 30.0))
     #:ally-casters (list (mk-caster 901 'high-templar 38.0 30.0 45.0)
                          (mk-caster 903 'sentry 36.0 30.0 40.0))
     #:enemy-units-present? #t
     #:enemy-x 48.0
     #:enemy-y 30.0
     #:recharge-available? #t
     #:recharge-off-cooldown? #t))
  (check-eq "w38-recharge-under-pressure-prioritizes-lt75e-sentry"
            (protoss-nexus-recharge-decision-cast-target-tag dec-pressure-sentry)
            903))

;; =============================================================================
;; 8. Wave 42 (`W42-BUG-3B`): Maxout `>= 194/200` & `>= 6000M` MULE Suppression
;;    + Uphill / Fog-Snapshot (`display-type = 2`) Sieged Tank `13.5t` Scan
;; =============================================================================
(let ()
  (define ths3
    (list (mk-th 101 'orbital-command 30.0 30.0)
          (mk-th 102 'orbital-command 56.0 30.0)
          (mk-th 103 'orbital-command 82.0 30.0)))
  (define base-self (append (list std-oc-self std-rax) std-scvs std-marines6))

  ;; 8a. 200/200 & 48,201M with < 2 OCs at >= 100e (110e & 85e): 0 MULEs allowed!
  (define p-max-1oc100
    (evaluate-terran-mule-policy
     #:latch (make-macro-policy-latch) #:loop 20000
     #:ready-ocs (list (mk-oc 101 110.0) (mk-oc 102 85.0 56.0 30.0))
     #:self-units base-self #:enemy-units '() #:townhalls (take ths3 2)
     #:worker-count 66 #:known-enemy-race 'Zerg
     #:supply-used 200 #:minerals 48201))
  (check-eq "w42-maxout-lt2-ocs-100e-blocks-oc1" (terran-oc-mule-allowed? p-max-1oc100 101 110.0) #f)
  (check-eq "w42-maxout-lt2-ocs-100e-blocks-oc2" (terran-oc-mule-allowed? p-max-1oc100 102 85.0) #f)

  ;; 8b. 196/200 & 6,500M with 2 OCs at 120e & 115e: neither can MULE (would drop below 100e)!
  (define p-max-2oc120
    (evaluate-terran-mule-policy
     #:latch (make-macro-policy-latch) #:loop 20000
     #:ready-ocs (list (mk-oc 101 120.0) (mk-oc 102 115.0 56.0 30.0))
     #:self-units base-self #:enemy-units '() #:townhalls (take ths3 2)
     #:worker-count 66 #:known-enemy-race 'Zerg
     #:supply-used 196 #:minerals 6500))
  (check-eq "w42-maxout-2ocs-120e-blocks-oc1" (terran-oc-mule-allowed? p-max-2oc120 101 120.0) #f)
  (check-eq "w42-maxout-2ocs-115e-blocks-oc2" (terran-oc-mule-allowed? p-max-2oc120 102 115.0) #f)

  ;; 8c. 2 OCs at 155e & 115e (or 3 OCs at 120e, 115e, 65e via frame-perception): >= 2 OCs retain >= 100e!
  (define p-max-155
    (evaluate-terran-mule-policy
     #:latch (make-macro-policy-latch) #:loop 20000
     #:ready-ocs (list (mk-oc 101 155.0) (mk-oc 102 115.0 56.0 30.0))
     #:self-units base-self #:enemy-units '() #:townhalls (take ths3 2)
     #:worker-count 66 #:known-enemy-race 'Zerg
     #:supply-used 200 #:minerals 9000))
  (check-eq "w42-maxout-155e-oc1-allowed-retains-105e" (terran-oc-mule-allowed? p-max-155 101 155.0) #t)
  (check-eq "w42-maxout-115e-oc2-held-at-115e" (terran-oc-mule-allowed? p-max-155 102 115.0) #f)

  ;; 8d. 3 OCs (120e, 115e, 65e) via frame-perception + Fog-Snapshot Extractor (`display-type = 2`) within 13.5t of Sieged Tank
  (define fp-max3
    (build-frame-perception 20000 '() '() '() '()
                            #:race 'Terran #:minerals 12000 #:vespene 4000
                            #:supply-used 198 #:supply-cap 200))
  (define p-max-3oc
    (evaluate-terran-mule-policy
     #:latch (make-macro-policy-latch) #:loop 20000
     #:ready-ocs (list (mk-oc 101 120.0) (mk-oc 102 115.0 56.0 30.0) (mk-oc 103 65.0 82.0 30.0))
     #:self-units base-self #:enemy-units '() #:townhalls ths3
     #:worker-count 66 #:known-enemy-race 'Zerg #:perception fp-max3))
  (check-eq "w42-maxout-3ocs-top1-held" (terran-oc-mule-allowed? p-max-3oc 101 120.0) #f)
  (check-eq "w42-maxout-3ocs-top2-held" (terran-oc-mule-allowed? p-max-3oc 102 115.0) #f)
  (check-eq "w42-maxout-3ocs-3rd-65e-allowed" (terran-oc-mule-allowed? p-max-3oc 103 65.0) #t)

  (define siege-self
    (append base-self (list (mk-self 'siege-tank-sieged 32 162.6 68.0 10.0))))
  (define fp-fog-cliff-ext
    (build-frame-perception
     25000 '() '() '()
     (list (hash 'tag 991 'type 'extractor 'unit-type 'extractor
                 'x 171.0 'y 69.0 'z 12.0 'hp 500.0 'max-hp 500.0
                 'display-type 2 'build-progress 1.0))
     #:race 'Terran #:minerals 4000 #:vespene 1200 #:supply-used 180 #:supply-cap 200))
  (define p-fog-tank
    (evaluate-terran-mule-policy
     #:latch (make-macro-policy-latch) #:loop 25000
     #:ready-ocs (list (mk-oc 901 105.0))
     #:self-units siege-self #:enemy-units '() #:townhalls (take ths3 1)
     #:worker-count 60 #:known-enemy-race 'Zerg #:perception fp-fog-cliff-ext))
  (check-eq "w42-fog-snapshot-bldg-triggers-uphill-scan-reserve"
            (terran-mule-policy-result-uphill-scan-reserve? p-fog-tank) #t)
  (define scan-fog-tank
    (evaluate-terran-proactive-scan-policy
     #:loop 25000 #:ready-ocs (list (mk-oc 901 105.0))
     #:self-units siege-self #:enemy-units '()
     #:mule-policy p-fog-tank #:perception fp-fog-cliff-ext))
  (check-eq "w42-fog-snapshot-bldg-emits-uphill-tank-scan"
            (list (terran-scanner-sweep-decision-oc-tag scan-fog-tank)
                  (terran-scanner-sweep-decision-target-x scan-fog-tank)
                  (terran-scanner-sweep-decision-target-y scan-fog-tank)
                  (terran-scanner-sweep-decision-reason scan-fog-tank))
            '(901 171.0 69.0 uphill-sieged-tank-fog-scan))

  ;; Negative guard: live visible (`display-type = 1`) ground target at 6.0t does NOT demand fog scan
  (define fp-vis-tgt
    (build-frame-perception
     25000 '() '()
     (list (hash 'tag 992 'type 'roach 'unit-type 'roach
                 'x 168.0 'y 68.0 'z 10.0 'hp 145.0 'max-hp 145.0 'display-type 1))
     (list (hash 'tag 991 'type 'extractor 'unit-type 'extractor
                 'x 171.0 'y 69.0 'z 10.0 'hp 500.0 'max-hp 500.0 'display-type 2 'build-progress 1.0))
     #:race 'Terran #:minerals 4000 #:vespene 1200 #:supply-used 180 #:supply-cap 200))
  (define p-vis-tank
    (evaluate-terran-mule-policy
     #:latch (make-macro-policy-latch) #:loop 25000
     #:ready-ocs (list (mk-oc 901 105.0))
     #:self-units siege-self #:enemy-units '() #:townhalls (take ths3 1)
     #:worker-count 60 #:known-enemy-race 'Zerg #:perception fp-vis-tgt))
  (check-eq "w42-visible-target-in-sight-skips-fog-uphill-reserve"
            (terran-mule-policy-result-uphill-scan-reserve? p-vis-tank) #f))

;; =============================================================================
;; W71-P0-B: Blind Enemy-Base Scout Scan, Extended Proactive Scan Ladder,
;;           & Consolidated `evaluate-terran-orbital-step-plan` 50e Scan Buffer
;; =============================================================================
(let ()
  ;; 1. `select-terran-blind-scout-scan-oc` (`>= 125.0e` & `0` visible enemies)
  (define blind-low
    (select-terran-blind-scout-scan-oc (list (mk-oc 801 124.0)) #f 158.0 158.0))
  (check-eq "w71-blind-scan-124e-blocked"
            (terran-scanner-sweep-decision-oc-tag blind-low) #f)

  (define blind-ok
    (select-terran-blind-scout-scan-oc (list (mk-oc 802 125.0)) #f 158.0 158.0))
  (check-eq "w71-blind-scan-125e-zero-enemies-selected"
            (list (terran-scanner-sweep-decision-oc-tag blind-ok)
                  (terran-scanner-sweep-decision-target-x blind-ok)
                  (terran-scanner-sweep-decision-target-y blind-ok)
                  (terran-scanner-sweep-decision-reason blind-ok))
            '(802 158.0 158.0 blind-scout-base-scan))

  (define blind-vis-blocked
    (select-terran-blind-scout-scan-oc (list (mk-oc 802 140.0)) #t 158.0 158.0))
  (check-eq "w71-blind-scan-visible-enemies-blocked"
            (terran-scanner-sweep-decision-oc-tag blind-vis-blocked) #f)

  (define blind-excl
    (select-terran-blind-scout-scan-oc
     (list (mk-oc 802 140.0) (mk-oc 803 128.0))
     #f 158.0 158.0
     #:excluded-oc-tags (seteqv 802)))
  (check-eq "w71-blind-scan-skips-excluded-oc"
            (terran-scanner-sweep-decision-oc-tag blind-excl) 803)

  ;; 2. Extended `evaluate-terran-proactive-scan-policy` priority ladder
  (define scan-nuke
    (evaluate-terran-proactive-scan-policy
     #:loop 9000
     #:ready-ocs (list (mk-oc 810 65.0))
     #:self-units std-marines6
     #:enemy-units '()
     #:nuke-alert-xy '(120.0 . 118.0)
     #:creep-edge-xy '(95.0 . 90.0)))
  (check-eq "w71-proactive-scan-nuke-alert-top-priority"
            (list (terran-scanner-sweep-decision-oc-tag scan-nuke)
                  (terran-scanner-sweep-decision-target-x scan-nuke)
                  (terran-scanner-sweep-decision-target-y scan-nuke)
                  (terran-scanner-sweep-decision-reason scan-nuke))
            '(810 120.0 118.0 nuke-alert-front-scan))

  (define scan-ring
    (evaluate-terran-proactive-scan-policy
     #:loop 9000
     #:ready-ocs (list (mk-oc 811 115.0) (mk-oc 812 80.0 56.0 30.0) (mk-oc 813 60.0 82.0 30.0))
     #:self-units std-marines6
     #:enemy-units '()
     #:stale-ring-pad-xy '(136.0 . 158.0)
     #:confirmed-enemy-bases 1
     #:minerals 1800
     #:creep-edge-xy '(95.0 . 90.0)))
  (check-eq "w71-proactive-scan-3oc-stale-ring-pad"
            (list (terran-scanner-sweep-decision-oc-tag scan-ring)
                  (terran-scanner-sweep-decision-target-x scan-ring)
                  (terran-scanner-sweep-decision-target-y scan-ring)
                  (terran-scanner-sweep-decision-reason scan-ring))
            '(811 136.0 158.0 owm-stale-ring-scan))

  (define scan-creep
    (evaluate-terran-proactive-scan-policy
     #:loop 9000
     #:ready-ocs (list (mk-oc 814 108.0))
     #:self-units std-marines6
     #:enemy-units '()
     #:creep-edge-xy '(95.0 . 90.0)))
  (check-eq "w71-proactive-scan-tvz-creep-edge"
            (list (terran-scanner-sweep-decision-oc-tag scan-creep)
                  (terran-scanner-sweep-decision-target-x scan-creep)
                  (terran-scanner-sweep-decision-target-y scan-creep)
                  (terran-scanner-sweep-decision-reason scan-creep))
            '(814 95.0 90.0 tvz-creep-edge-scan))

  ;; 3. Consolidated `evaluate-terran-orbital-step-plan` preserving fog-safe 50e Scan buffer
  (define ocs-3-recs
    (list (hash 'id 501 'type 'orbital-command 'x 30.0 'y 30.0 'hp 1500.0 'max-hp 1500.0
                'energy 95.0 'build-progress 1.0)
          (hash 'id 502 'type 'orbital-command 'x 56.0 'y 30.0 'hp 1500.0 'max-hp 1500.0
                'energy 80.0 'build-progress 1.0)
          (hash 'id 503 'type 'orbital-command 'x 82.0 'y 30.0 'hp 1500.0 'max-hp 1500.0
                'energy 65.0 'build-progress 1.0)))
  (define mps-3-recs
    (list (hash 'id 701 'type 'mineral-field 'x 26.0 'y 30.0 'mineral-contents 1500)
          (hash 'id 702 'type 'mineral-field 'x 52.0 'y 30.0 'mineral-contents 1500)
          (hash 'id 703 'type 'mineral-field 'x 78.0 'y 30.0 'mineral-contents 1500)))
  (define fp-orb-3
    (build-frame-perception 11000 '() ocs-3-recs '() '()
                            #:race 'Terran #:minerals 400 #:vespene 200
                            #:supply-used 110 #:supply-cap 130))
  (define mp-res-2
    (terran-mule-policy-result
     #f #f
     '(501 502)
     101.0
     (hasheqv 501 101.0 502 101.0 503 50.0)))
  (define orb-plan-sub100
    (evaluate-terran-orbital-step-plan
     #:loop 11000
     #:avail-minerals 400
     #:supply-used 110
     #:supply-cap 130
     #:enemy-race 'Zerg
     #:base-x 30.0 #:base-y 30.0
     #:enemy-x 160.0 #:enemy-y 160.0
     #:ally-bldgs ocs-3-recs
     #:non-tumor-ally-bldgs ocs-3-recs
     #:enemy-units '()
     #:enemy-bldgs '()
     #:mineral-patches mps-3-recs
     #:own-ready-th-pts '((30.0 . 30.0) (56.0 . 30.0) (82.0 . 30.0))
     #:known-enemy-th-pts '((160.0 . 160.0) (134.0 . 160.0))
     #:expansion-pads '((30.0 . 30.0) (56.0 . 30.0) (82.0 . 30.0) (160.0 . 160.0) (134.0 . 160.0))
     #:owm #f
     #:perception fp-orb-3
     #:ab-decs (hash 'mule-policy mp-res-2 'allowed-mule-oc-tags '(503))))
  (check-eq "w71-orbital-plan-preserves-50e-scan-buffer-on-reserved-sub100-ocs"
            (map car (terran-orbital-step-plan-mule-oc-patch-pairs orb-plan-sub100))
            '(503))

  ;; Once reserved OC 501 reaches 115.0e (>= 100.0e), dropping a 50e MULE still keeps >= 65e (>= 50e) scan buffer!
  (define ocs-3-recs-115
    (cons (hash-set (car ocs-3-recs) 'energy 115.0) (cdr ocs-3-recs)))
  (define fp-orb-115
    (build-frame-perception 11000 '() ocs-3-recs-115 '() '()
                            #:race 'Terran #:minerals 400 #:vespene 200
                            #:supply-used 110 #:supply-cap 130))
  (define orb-plan-115
    (evaluate-terran-orbital-step-plan
     #:loop 11000
     #:avail-minerals 400
     #:supply-used 110
     #:supply-cap 130
     #:enemy-race 'Zerg
     #:base-x 30.0 #:base-y 30.0
     #:enemy-x 160.0 #:enemy-y 160.0
     #:ally-bldgs ocs-3-recs-115
     #:non-tumor-ally-bldgs ocs-3-recs-115
     #:enemy-units '()
     #:enemy-bldgs '()
     #:mineral-patches mps-3-recs
     #:own-ready-th-pts '((30.0 . 30.0) (56.0 . 30.0) (82.0 . 30.0))
     #:known-enemy-th-pts '((160.0 . 160.0) (134.0 . 160.0))
     #:expansion-pads '((30.0 . 30.0) (56.0 . 30.0) (82.0 . 30.0) (160.0 . 160.0) (134.0 . 160.0))
     #:owm #f
     #:perception fp-orb-115
     #:ab-decs (hash 'mule-policy mp-res-2 'allowed-mule-oc-tags '(503))))
  (check-eq "w71-orbital-plan-allows-115e-top-oc-while-holding-80e-reserved-oc"
            (sort (map car (terran-orbital-step-plan-mule-oc-patch-pairs orb-plan-115)) <)
            '(501 503)))

(printf "macro-ability-policy-test: ~a/~a passed (~a failed)\n"
        passed (+ passed failed) failed)
(when (> failed 0)
  (exit 1))
