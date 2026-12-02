#lang racket/base

;; =============================================================================
;; Goal-Activation Cortex Unit, Latency, Replay-Loss, & Monotonicity Suite
;; (`tests/goal-cortex-test.rkt`)
;; =============================================================================

(require racket/flonum
         racket/format
         racket/list
         racket/math
         "../lib/neural/goal-cortex-weights.rkt"
         "../lib/neural/goal-cortex.rkt"
         "../tools/train-goal-cortex.rkt")

(define pass-count 0)
(define fail-msgs '())

(define (check-true! ok? msg)
  (if ok?
      (set! pass-count (add1 pass-count))
      (begin
        (printf "  [FAIL] ~a\n" msg)
        (set! fail-msgs (cons msg fail-msgs)))))

(define (check-approx! a b eps msg)
  (check-true! (<= (abs (- a b)) eps)
               (format "~a (got ~a vs ~a, eps=~a)" msg a b eps)))

(define (make-gf #:sat [sat 0.75]
                 #:cap [cap 0.45]
                 #:min-bank [mb 0.30]
                 #:gas-bank [gb 0.25]
                 #:drain [dr 0.45]
                 #:open [op 0.25]
                 #:patch-urg [pu 0.0]
                 #:base-diff [bd 0.0]
                 #:miss-addon [ma 0.0]
                 #:cheese [ch 0.0]
                 #:t2 [t2 1.0]
                 #:t3 [t3 0.0]
                 #:upg-diff [ud 0.0]
                 #:aa-def [aa 0.0]
                 #:army-cap [ac 0.25]
                 #:vis-par [vp 0.0]
                 #:bel-par [bp 0.0]
                 #:home-thr [ht 0.0]
                 #:mid-thr [mt 0.0]
                 #:sim-adv [sa 0.0]
                 #:sim-surv [ss 0.65]
                 #:pre-shot [ps 0.0]
                 #:spike [sp 0.0]
                 #:stale [st 0.20]
                 #:phase [ph 0.35]
                 #:race [race 'Zerg])
  (goal-features sat cap mb gb dr op pu bd ma ch t2 t3 ud aa ac vp bp ht mt sa ss ps sp st ph
                 (if (eq? race 'Zerg) 1.0 0.0)
                 (if (eq? race 'Terran) 1.0 0.0)
                 (if (eq? race 'Protoss) 1.0 0.0)))

;; -----------------------------------------------------------------------------
;; 1. Public Contract, Clamping, NaN/Inf Safety, & Telemetry Line Format
;; -----------------------------------------------------------------------------

(check-true! (= GOAL-FEATURE-DIM 28) "GOAL-FEATURE-DIM = 28")
(check-true! (= GOAL-HEAD-DIM 10) "GOAL-HEAD-DIM = 10")
(check-true! (= (flvector-length GOAL-W-PRIOR) 280) "GOAL-W-PRIOR length 280")
(check-true! (= (flvector-length GOAL-B-PRIOR) 10) "GOAL-B-PRIOR length 10")
(check-true! (= (flvector-length GOAL-W1) 896) "GOAL-W1 length 896")
(check-true! (= (flvector-length GOAL-B1) 32) "GOAL-B1 length 32")
(check-true! (= (flvector-length GOAL-W2) 1024) "GOAL-W2 length 1024")
(check-true! (= (flvector-length GOAL-B2) 32) "GOAL-B2 length 32")
(check-true! (= (flvector-length GOAL-W3) 320) "GOAL-W3 length 320")
(check-true! (= (flvector-length GOAL-B3) 10) "GOAL-B3 length 10")

(let* ([gf (make-gf #:race 'Terran)]
       [fv (goal-features->flvector gf)]
       [yv (evaluate-goal-cortex-flvec fv)]
       [acts (evaluate-goal-cortex gf)])
  (check-true! (= (flvector-length fv) 28) "goal-features->flvector length 28")
  (check-true! (= (flvector-length yv) 10) "evaluate-goal-cortex-flvec length 10")
  (check-approx! (goal-activations-workers acts) (flvector-ref yv 0) 1e-12 "head 0 match")
  (check-approx! (goal-activations-expand acts) (flvector-ref yv 1) 1e-12 "head 1 match")
  (check-approx! (goal-activations-tech acts) (flvector-ref yv 2) 1e-12 "head 2 match")
  (check-approx! (goal-activations-upgrades acts) (flvector-ref yv 3) 1e-12 "head 3 match")
  (check-approx! (goal-activations-infra acts) (flvector-ref yv 4) 1e-12 "head 4 match")
  (check-approx! (goal-activations-army acts) (flvector-ref yv 5) 1e-12 "head 5 match")
  (check-approx! (goal-activations-push acts) (flvector-ref yv 6) 1e-12 "head 6 match")
  (check-approx! (goal-activations-hold acts) (flvector-ref yv 7) 1e-12 "head 7 match")
  (check-approx! (goal-activations-retreat acts) (flvector-ref yv 8) 1e-12 "head 8 match")
  (check-approx! (goal-activations-sweep acts) (flvector-ref yv 9) 1e-12 "head 9 match")
  (for ([k (in-range 10)])
    (define v (flvector-ref yv k))
    (check-true! (and (not (nan? v)) (not (infinite? v)) (> v 0.0) (< v 1.0))
                 (format "head ~a bounded in (0, 1)" k))))

;; NaN / Inf / out-of-range input resilience
(let* ([bad-gf (goal-features +nan.0 +inf.0 -inf.0 99.0 -99.0 2 0 -5 5 2 0 1 9 -9 3 9 -9 9 9 9 -3 5 1 5 5 1 0 0)]
       [yv (evaluate-goal-cortex-flvec bad-gf)])
  (for ([k (in-range 10)])
    (define v (flvector-ref yv k))
    (check-true! (and (not (nan? v)) (not (infinite? v)) (>= v 0.0) (<= v 1.0))
                 (format "NaN/Inf resilience head ~a" k))))

;; Exact format-goal-activations-line output contract
(let ([sample-line (format-goal-activations-line
                    (goal-activations 0.82 0.54 0.67 0.63 0.41 0.58 0.14 0.79 0.09 0.22))])
  (check-true!
   (string=? sample-line
             "[GOAL_NET] w=0.82 exp=0.54 tech=0.67 upg=0.63 inf=0.41 army=0.58 | push=0.14 hold=0.79 ret=0.09 swp=0.22")
   (format "format-goal-activations-line exact match, got: ~a" sample-line)))

;; -----------------------------------------------------------------------------
;; 2. Sub-0.02 ms Latency Gate
;; -----------------------------------------------------------------------------

(let ([gf (make-gf #:race 'Zerg)])
  (for ([_ (in-range 2000)])
    (evaluate-goal-cortex gf))
  (define n-iters 25000)
  (define t0 (current-inexact-monotonic-milliseconds))
  (for ([_ (in-range n-iters)])
    (evaluate-goal-cortex gf))
  (define ms-per-call (/ (- (current-inexact-monotonic-milliseconds) t0)
                         (exact->inexact n-iters)))
  (printf "  [LATENCY] evaluate-goal-cortex: ~a ms/call (limit < 0.02 ms)\n"
          (~r ms-per-call #:precision '(= 5)))
  (check-true! (< ms-per-call 0.02)
               (format "evaluate-goal-cortex latency ~a ms >= 0.02 ms" ms-per-call)))

;; -----------------------------------------------------------------------------
;; 3. Held-Out Real GM/Pro Replay + Counterfactual Loss Improvement over Prior
;; -----------------------------------------------------------------------------

(let ()
  ;;Verify non-zero trained residual weights are present
  (define w-norm
    (for/fold ([s 0.0]) ([i (in-range (flvector-length GOAL-W3))])
      (+ s (abs (flvector-ref GOAL-W3 i)))))
  (check-true! (> w-norm 0.1)
               (format "Trained residual output weights GOAL-W3 must be non-zero (L1=~a)" w-norm))

  (define-values (_tr val-samples n-reps _n-rw _n-cw _rc)
    (extract-pro-replay-dataset "/home/sjaconette/repos/mothman-sc2-bot/replays/pro_corpus"
                                #:max-replays 35))
  (check-true! (>= n-reps 30) (format "Parsed >= 30 LotV replays in test slice (got ~a)" n-reps))
  (define prior-cw
    (cortex-weights GOAL-W-PRIOR GOAL-B-PRIOR
                    (make-flvector 896 0.0) (make-flvector 32 0.0)
                    (make-flvector 1024 0.0) (make-flvector 32 0.0)
                    (make-flvector 320 0.0) (make-flvector 10 0.0)))
  (define trained-cw
    (cortex-weights GOAL-W-PRIOR GOAL-B-PRIOR
                    GOAL-W1 GOAL-B1 GOAL-W2 GOAL-B2 GOAL-W3 GOAL-B3))
  (define replay-val (filter (lambda (s) (>= (cortex-sample-replay-id s) 0)) val-samples))
  (define cf-val (filter (lambda (s) (< (cortex-sample-replay-id s) 0)) val-samples))
  (define prior-loss-all (dataset-bce-loss prior-cw val-samples))
  (define trained-loss-all (dataset-bce-loss trained-cw val-samples))
  (define prior-loss-rep (dataset-bce-loss prior-cw replay-val))
  (define trained-loss-rep (dataset-bce-loss trained-cw replay-val))
  (define prior-loss-cf (dataset-bce-loss prior-cw cf-val))
  (define trained-loss-cf (dataset-bce-loss trained-cw cf-val))
  (printf "  [LOSS] Held-out BCE (prior -> trained): total ~a -> ~a | pro-replays ~a -> ~a | counterfactual ~a -> ~a\n"
          (~r prior-loss-all #:precision '(= 4))
          (~r trained-loss-all #:precision '(= 4))
          (~r prior-loss-rep #:precision '(= 4))
          (~r trained-loss-rep #:precision '(= 4))
          (~r prior-loss-cf #:precision '(= 4))
          (~r trained-loss-cf #:precision '(= 4)))
  (check-true! (< trained-loss-all (* 0.90 prior-loss-all))
               "Trained cortex reduces total held-out BCE by >= 10% over prior-only")
  (check-true! (< trained-loss-rep (* 0.92 prior-loss-rep))
               "Trained cortex reduces real pro-replay held-out BCE by >= 8% over prior-only")
  (check-true! (< trained-loss-cf prior-loss-cf)
               "Trained cortex improves counterfactual tactical/stalemate held-out BCE"))

;; -----------------------------------------------------------------------------
;; 4. Twelve Hard Physical Monotonicity & Regime Laws (Across Z, T, P)
;; -----------------------------------------------------------------------------

(for ([r (in-list '(Zerg Terran Protoss))])
  ;; Law 1: Siege Tank / Colossus pre-shot-loss inhibits push & excites retreat
  (let* ([a0 (evaluate-goal-cortex (make-gf #:race r #:pre-shot 0.00 #:sim-adv -0.25 #:sim-surv 0.30 #:vis-par -0.15 #:bel-par -0.15))]
         [a1 (evaluate-goal-cortex (make-gf #:race r #:pre-shot 0.35 #:sim-adv -0.25 #:sim-surv 0.30 #:vis-par -0.15 #:bel-par -0.15))]
         [a2 (evaluate-goal-cortex (make-gf #:race r #:pre-shot 0.65 #:sim-adv -0.45 #:sim-surv 0.18 #:vis-par -0.25 #:bel-par -0.25))])
    (check-true! (> (goal-activations-push a0) (goal-activations-push a1))
                 (format "Law 1 (~a): pre-shot 0->0.35 inhibits push" r))
    (check-true! (> (goal-activations-push a1) (goal-activations-push a2))
                 (format "Law 1 (~a): pre-shot 0.35->0.65 inhibits push" r))
    (check-true! (< (goal-activations-retreat a0) (goal-activations-retreat a1))
                 (format "Law 1 (~a): pre-shot 0->0.35 excites retreat" r))
    (check-true! (< (goal-activations-retreat a1) (goal-activations-retreat a2))
                 (format "Law 1 (~a): pre-shot 0.35->0.65 excites retreat" r))
    (check-true! (< (goal-activations-push a2) 0.12)
                 (format "Law 1 (~a): kill-zone push < 0.12 (got ~a)" r (goal-activations-push a2)))
    (check-true! (> (goal-activations-retreat a2) 0.78)
                 (format "Law 1 (~a): kill-zone retreat > 0.78 (got ~a)" r (goal-activations-retreat a2)))
    (check-true! (> (goal-activations-retreat a2) (goal-activations-hold a2))
                 (format "Law 1 (~a): kill-zone retreat > hold so squad steps out of shell range" r)))

  ;; Law 2: 10,900 vs 0 dominant army excites push > 0.85 & sweep > 0.85 (both sim-adv=0 and sim-adv=0.65)
  (for ([s-adv (in-list '(0.0 0.65))])
    (let ([dom (evaluate-goal-cortex
                (make-gf #:race r #:sat 1.0 #:cap 0.95 #:min-bank 0.60 #:gas-bank 0.50
                         #:t2 1.0 #:t3 1.0 #:army-cap 0.95 #:vis-par 0.99 #:bel-par 0.99
                         #:sim-adv s-adv #:sim-surv 1.0 #:pre-shot 0.0 #:stale 0.35 #:phase 0.75))])
      (check-true! (> (goal-activations-push dom) 0.85)
                   (format "Law 2 (~a, adv=~a): 10900v0 push > 0.85 (got ~a)" r s-adv (goal-activations-push dom)))
      (check-true! (> (goal-activations-sweep dom) 0.85)
                   (format "Law 2 (~a, adv=~a): 10900v0 sweep > 0.85 (got ~a)" r s-adv (goal-activations-sweep dom)))
      (check-true! (< (goal-activations-hold dom) 0.25)
                   (format "Law 2 (~a, adv=~a): 10900v0 hold < 0.25 (got ~a)" r s-adv (goal-activations-hold dom)))
      (check-true! (< (goal-activations-retreat dom) 0.10)
                   (format "Law 2 (~a, adv=~a): 10900v0 retreat < 0.10 (got ~a)" r s-adv (goal-activations-retreat dom)))))

  ;; Law 3: Peaceful < 0.85 saturation excites workers > 0.75; full cap suppresses < 0.35
  (for ([sat (in-list '(0.45 0.65 0.82))])
    (let ([p (evaluate-goal-cortex
              (make-gf #:race r #:sat sat #:cap (* 0.65 sat) #:home-thr 0.0 #:mid-thr 0.0 #:cheese 0.0))])
      (check-true! (> (goal-activations-workers p) 0.75)
                   (format "Law 3 (~a, sat=~a): peaceful workers > 0.75 (got ~a)"
                           r sat (goal-activations-workers p)))))
  (let ([capped (evaluate-goal-cortex (make-gf #:race r #:sat 1.15 #:cap 1.08))])
    (check-true! (< (goal-activations-workers capped) 0.35)
                 (format "Law 3 (~a): worker-cap-frac=1.08 suppresses workers < 0.35 (got ~a)"
                         r (goal-activations-workers capped))))

  ;; Law 4: High min-bank-sec + low facility-drain-ratio excites infra > 0.70 (monotonic in both)
  (let* ([low-mb (evaluate-goal-cortex (make-gf #:race r #:sat 0.90 #:cap 0.60 #:min-bank 0.10 #:drain 0.20 #:open 0.20))]
         [mid-mb (evaluate-goal-cortex (make-gf #:race r #:sat 0.90 #:cap 0.60 #:min-bank 0.45 #:drain 0.20 #:open 0.20))]
         [hi-mb  (evaluate-goal-cortex (make-gf #:race r #:sat 0.90 #:cap 0.60 #:min-bank 0.85 #:drain 0.18 #:open 0.20))]
         [hi-dr  (evaluate-goal-cortex (make-gf #:race r #:sat 0.90 #:cap 0.60 #:min-bank 0.85 #:drain 0.88 #:open 0.20))])
    (check-true! (< (goal-activations-infra low-mb) (goal-activations-infra mid-mb))
                 (format "Law 4 (~a): infra rises with min-bank 0.10->0.45" r))
    (check-true! (< (goal-activations-infra mid-mb) (goal-activations-infra hi-mb))
                 (format "Law 4 (~a): infra rises with min-bank 0.45->0.85" r))
    (check-true! (> (goal-activations-infra hi-mb) 0.70)
                 (format "Law 4 (~a): high bank + low drain excites infra > 0.70 (got ~a)"
                         r (goal-activations-infra hi-mb)))
    (check-true! (> (goal-activations-infra hi-mb) (goal-activations-infra hi-dr))
                 (format "Law 4 (~a): higher facility-drain-ratio tempers infra" r)))

  ;; Law 5: Expired cheese-window-rem = 0 releases expand & workers
  (let* ([ch-act (evaluate-goal-cortex (make-gf #:race r #:sat 0.88 #:cap 0.35 #:min-bank 0.55 #:cheese 1.0 #:t2 0.0))]
         [ch-mid (evaluate-goal-cortex (make-gf #:race r #:sat 0.88 #:cap 0.35 #:min-bank 0.55 #:cheese 0.5 #:t2 0.0))]
         [ch-exp (evaluate-goal-cortex (make-gf #:race r #:sat 0.88 #:cap 0.35 #:min-bank 0.55 #:cheese 0.0 #:t2 0.0))])
    (check-true! (and (< (goal-activations-expand ch-act) (goal-activations-expand ch-mid))
                      (< (goal-activations-expand ch-mid) (goal-activations-expand ch-exp)))
                 (format "Law 5 (~a): expiring cheese monotonically releases expand" r))
    (check-true! (and (< (goal-activations-workers ch-act) (goal-activations-workers ch-mid))
                      (< (goal-activations-workers ch-mid) (goal-activations-workers ch-exp)))
                 (format "Law 5 (~a): expiring cheese monotonically releases workers" r))
    (check-true! (> (- (goal-activations-expand ch-exp) (goal-activations-expand ch-act)) 0.40)
                 (format "Law 5 (~a): expired cheese boosts expand by > +0.40" r))
    (check-true! (> (- (goal-activations-workers ch-exp) (goal-activations-workers ch-act)) 0.40)
                 (format "Law 5 (~a): expired cheese boosts workers by > +0.40" r)))

  ;; Law 7: Outnumbered fog natural poke (1,400 vs 5,000 believed) suppresses push & holds choke
  (let ([fog-outnum (evaluate-goal-cortex
                     (make-gf #:race r #:army-cap 0.23 #:vis-par 0.75 #:bel-par -0.78
                              #:sim-adv -0.55 #:sim-surv 0.20 #:pre-shot 0.05))])
    (check-true! (< (goal-activations-push fog-outnum) 0.12)
                 (format "Law 7 (~a): outnumbered fog poke push < 0.12 (got ~a)" r (goal-activations-push fog-outnum)))
    (check-true! (< (goal-activations-sweep fog-outnum) 0.12)
                 (format "Law 7 (~a): outnumbered fog poke sweep < 0.12 (got ~a)" r (goal-activations-sweep fog-outnum)))
    (check-true! (> (goal-activations-hold fog-outnum) 0.75)
                 (format "Law 7 (~a): outnumbered fog poke hold > 0.75 (got ~a)" r (goal-activations-hold fog-outnum))))

  ;; Law 8: Saturation & patch-depletion urgency monotonically excite expand
  (let* ([e-lo (evaluate-goal-cortex (make-gf #:race r #:sat 0.40 #:min-bank 0.35 #:patch-urg 0.0))]
         [e-md (evaluate-goal-cortex (make-gf #:race r #:sat 0.80 #:min-bank 0.35 #:patch-urg 0.0))]
         [e-hi (evaluate-goal-cortex (make-gf #:race r #:sat 1.10 #:min-bank 0.35 #:patch-urg 0.0))]
         [e-pu (evaluate-goal-cortex (make-gf #:race r #:sat 0.80 #:min-bank 0.35 #:patch-urg 0.85))])
    (check-true! (and (< (goal-activations-expand e-lo) (goal-activations-expand e-md))
                      (< (goal-activations-expand e-md) (goal-activations-expand e-hi)))
                 (format "Law 8 (~a): sat-ratio monotonically excites expand" r))
    (check-true! (> (goal-activations-expand e-pu) (goal-activations-expand e-md))
                 (format "Law 8 (~a): patch-depletion-urg excites expand" r)))

  ;; Law 9: Anti-air deficit & gas-bank-sec monotonically excite tech
  (let* ([t-lo (evaluate-goal-cortex (make-gf #:race r #:gas-bank 0.10 #:aa-def -0.25 #:t2 0.0 #:t3 0.0))]
         [t-md (evaluate-goal-cortex (make-gf #:race r #:gas-bank 0.50 #:aa-def 0.15 #:t2 0.0 #:t3 0.0))]
         [t-hi (evaluate-goal-cortex (make-gf #:race r #:gas-bank 0.85 #:aa-def 0.80 #:t2 0.0 #:t3 0.0))])
    (check-true! (and (< (goal-activations-tech t-lo) (goal-activations-tech t-md))
                      (< (goal-activations-tech t-md) (goal-activations-tech t-hi)))
                 (format "Law 9 (~a): gas-bank + aa-deficit monotonically excite tech" r))
    (check-true! (> (goal-activations-tech t-hi) 0.75)
                 (format "Law 9 (~a): urgent AA + gas tech > 0.75 (got ~a)" r (goal-activations-tech t-hi))))

  ;; Law 10: T2/T3 readiness & upgrade deficit monotonically excite upgrades
  (let* ([u-t1 (evaluate-goal-cortex (make-gf #:race r #:gas-bank 0.55 #:t2 0.0 #:t3 0.0 #:upg-diff 0.50))]
         [u-t2 (evaluate-goal-cortex (make-gf #:race r #:gas-bank 0.55 #:t2 1.0 #:t3 0.0 #:upg-diff 0.0))]
         [u-t3 (evaluate-goal-cortex (make-gf #:race r #:gas-bank 0.55 #:t2 1.0 #:t3 1.0 #:upg-diff -0.60))])
    (check-true! (and (< (goal-activations-upgrades u-t1) (goal-activations-upgrades u-t2))
                      (< (goal-activations-upgrades u-t2) (goal-activations-upgrades u-t3)))
                 (format "Law 10 (~a): tech tier + upgrade deficit excite upgrades" r)))

  ;; Law 11: Imminent home threat excites army & hold while inhibiting workers, expand, & sweep
  (let* ([h0 (evaluate-goal-cortex (make-gf #:race r #:home-thr 0.00 #:mid-thr 0.0))]
         [h1 (evaluate-goal-cortex (make-gf #:race r #:home-thr 0.45 #:mid-thr 0.25))]
         [h2 (evaluate-goal-cortex (make-gf #:race r #:home-thr 0.90 #:mid-thr 0.50 #:bel-par -0.30))])
    (check-true! (and (< (goal-activations-army h0) (goal-activations-army h1))
                      (< (goal-activations-army h1) (goal-activations-army h2))
                      (> (goal-activations-army h2) 0.85))
                 (format "Law 11 (~a): imminent-home-threat excites army > 0.85" r))
    (check-true! (> (goal-activations-hold h2) (goal-activations-hold h0))
                 (format "Law 11 (~a): imminent-home-threat increases hold" r))
    (check-true! (and (> (goal-activations-workers h0) (goal-activations-workers h1))
                      (> (goal-activations-workers h1) (goal-activations-workers h2)))
                 (format "Law 11 (~a): imminent-home-threat inhibits workers" r))
    (check-true! (> (goal-activations-expand h0) (goal-activations-expand h2))
                 (format "Law 11 (~a): imminent-home-threat inhibits expand" r))
    (check-true! (> (goal-activations-sweep h0) (goal-activations-sweep h2))
                 (format "Law 11 (~a): imminent-home-threat inhibits sweep" r)))

  ;; Law 12: Combat-sim commit advantage, power-spike, & fog-staleness monotonicity
  (let* ([s-neg (evaluate-goal-cortex (make-gf #:race r #:sim-adv -0.65 #:sim-surv 0.25 #:bel-par -0.20))]
         [s-neu (evaluate-goal-cortex (make-gf #:race r #:sim-adv 0.00 #:sim-surv 0.60 #:bel-par 0.10))]
         [s-pos (evaluate-goal-cortex (make-gf #:race r #:sim-adv 0.65 #:sim-surv 0.85 #:bel-par 0.45))]
         [sp0   (evaluate-goal-cortex (make-gf #:race r #:spike 0.0 #:army-cap 0.45 #:bel-par 0.25 #:sim-adv 0.20))]
         [sp1   (evaluate-goal-cortex (make-gf #:race r #:spike 1.0 #:army-cap 0.45 #:bel-par 0.25 #:sim-adv 0.20))]
         [st0   (evaluate-goal-cortex (make-gf #:race r #:stale 0.0 #:army-cap 0.65 #:bel-par 0.45 #:vis-par 0.50 #:sim-adv 0.25))]
         [st1   (evaluate-goal-cortex (make-gf #:race r #:stale 1.0 #:army-cap 0.65 #:bel-par 0.45 #:vis-par 0.50 #:sim-adv 0.25))])
    (check-true! (and (< (goal-activations-push s-neg) (goal-activations-push s-neu))
                      (< (goal-activations-push s-neu) (goal-activations-push s-pos)))
                 (format "Law 12 (~a): sim-commit-adv monotonically excites push" r))
    (check-true! (and (> (goal-activations-retreat s-neg) (goal-activations-retreat s-neu))
                      (> (goal-activations-retreat s-neu) (goal-activations-retreat s-pos)))
                 (format "Law 12 (~a): sim-commit-adv monotonically inhibits retreat" r))
    (check-true! (and (> (goal-activations-push sp1) (goal-activations-push sp0))
                      (> (goal-activations-army sp1) (goal-activations-army sp0))
                      (< (goal-activations-hold sp1) (goal-activations-hold sp0)))
                 (format "Law 12 (~a): power-spike-active boosts push/army & lowers hold" r))
    (check-true! (> (goal-activations-sweep st1) (goal-activations-sweep st0))
                 (format "Law 12 (~a): fog-staleness boosts map sweep" r))))

;; Law 6: Continuous Zerg shared Larva allocation across peaceful / mild mid-map / acute breach
(let* ([z-peace (evaluate-goal-cortex
                 (make-gf #:race 'Zerg #:sat 0.72 #:cap 0.42 #:home-thr 0.0 #:mid-thr 0.0 #:bel-par 0.05))]
       [z-mild  (evaluate-goal-cortex
                 (make-gf #:race 'Zerg #:sat 0.72 #:cap 0.42 #:home-thr 0.0 #:mid-thr 0.45 #:bel-par -0.20 #:sim-adv -0.15 #:sim-surv 0.48))]
       [z-crisis (evaluate-goal-cortex
                  (make-gf #:race 'Zerg #:sat 0.72 #:cap 0.42 #:home-thr 0.88 #:mid-thr 0.60 #:bel-par -0.45 #:sim-adv -0.35 #:sim-surv 0.35))]
       [f-peace (goal-larva-worker-fraction z-peace)]
       [f-mild  (goal-larva-worker-fraction z-mild)]
       [f-crisis (goal-larva-worker-fraction z-crisis)])
  (printf "  [LARVA] Zerg worker fraction: peaceful=~a | mild-midmap=~a | acute-crisis=~a\n"
          (~r f-peace #:precision '(= 3))
          (~r f-mild #:precision '(= 3))
          (~r f-crisis #:precision '(= 4)))
  (check-true! (>= f-peace 0.75)
               (format "Law 6: peaceful Zerg larva worker fraction >= 0.75 (got ~a)" f-peace))
  (check-true! (and (>= f-mild 0.35) (<= f-mild 0.55))
               (format "Law 6: mild mid-map pressure larva worker fraction in [0.35, 0.55] (got ~a)" f-mild))
  (check-true! (< f-crisis 0.05)
               (format "Law 6: acute in-base crisis larva worker fraction < 0.05 (got ~a)" f-crisis)))

(unless (null? fail-msgs)
  (error 'goal-cortex-test "~a assertions failed: ~s" (length fail-msgs) (reverse fail-msgs)))
(printf "  [PASS] goal-cortex-test.rkt: ~a/~a assertions passed.\n" pass-count pass-count)
