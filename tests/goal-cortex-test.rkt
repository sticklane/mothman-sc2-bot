#lang racket/base

;; =============================================================================
;; Goal-Activation Cortex Unit, Latency, Replay-Loss, & Monotonicity Suite
;; (`tests/goal-cortex-test.rkt`)
;; =============================================================================

(require racket/flonum
         racket/format
         racket/list
         racket/math
         (only-in "../lib/pro-corpus-data.rkt"
                  PRO-SCENARIO-IDS
                  pro-scenario-band-p25
                  pro-scenario-band-p50
                  pro-scenario-band-p75)
         "../lib/plan/pro-curves.rkt"
         "../lib/neural/goal-cortex-weights.rkt"
         "../lib/neural/goal-cortex.rkt"
         "../lib/opponent-world-model.rkt"
         "../lib/mirror-mind-predictor.rkt"
         "../tools/rl-pro-tactics-scorer.rkt"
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
;; 2. Sub-0.01 ms Latency Gate & Tactical Boltzmann Policy Contract
;; -----------------------------------------------------------------------------

(let ([gf (make-gf #:race 'Zerg)])
  (for ([_ (in-range 5000)])
    (evaluate-goal-cortex gf))
  (define n-iters 25000)
  (define ms-per-call
    (apply min
           (for/list ([_ (in-range 3)])
             (define t0 (current-inexact-monotonic-milliseconds))
             (for ([_i (in-range n-iters)])
               (evaluate-goal-cortex gf))
             (/ (- (current-inexact-monotonic-milliseconds) t0)
                (exact->inexact n-iters)))))
  (printf "  [LATENCY] evaluate-goal-cortex: ~a ms/call (limit < 0.01 ms)\n"
          (~r ms-per-call #:precision '(= 5)))
  (check-true! (< ms-per-call 0.01)
               (format "evaluate-goal-cortex latency ~a ms >= 0.01 ms" ms-per-call))

  ;; Verify Boltzmann tactical policy distribution & expected return helpers
  (define acts (evaluate-goal-cortex gf))
  (define fv10 (evaluate-goal-cortex-flvec gf))
  (define pi-a (goal-tactical-policy-probs acts))
  (define pi-f (goal-tactical-policy-probs fv10))
  (define psum
    (+ (flvector-ref pi-a 0) (flvector-ref pi-a 1)
       (flvector-ref pi-a 2) (flvector-ref pi-a 3)))
  (check-approx! psum 1.0 1e-12 "goal-tactical-policy-probs sums to 1.0")
  (for ([m (in-range 4)])
    (check-approx! (flvector-ref pi-a m) (flvector-ref pi-f m) 1e-12
                   (format "goal-tactical-policy-probs head ~a struct vs flvec parity" m))
    (check-true! (and (> (flvector-ref pi-a m) 0.0) (< (flvector-ref pi-a m) 1.0))
                 (format "goal-tactical-policy-probs head ~a in (0, 1)" m)))
  (define rvec (flvector 0.80 -0.20 -0.50 0.40))
  (define er (goal-tactical-expected-return acts rvec))
  (define manual-er
    (+ (* (flvector-ref pi-a 0) 0.80)
       (* (flvector-ref pi-a 1) -0.20)
       (* (flvector-ref pi-a 2) -0.50)
       (* (flvector-ref pi-a 3) 0.40)))
  (check-approx! er manual-er 1e-12 "goal-tactical-expected-return exact inner product"))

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

;; -----------------------------------------------------------------------------
;; 5. Wave 26 Law 4: Belief-Consistent Goal Features, Decisive Lead Push > Hold,
;;    OWM Destroyed-Army Conservation, Birth-Rate Facility Bounds & Win-Prob
;; -----------------------------------------------------------------------------

;; 5a. Decisive 1.5x..1.6x army lead at >= 110..130 supply AND post-wipe counter-push activate push > hold
(for ([r (in-list '(Zerg Terran Protoss))])
  (let* ([gf-160x-130sup
          (make-belief-consistent-goal-features
           #:race r
           #:workers 62.0
           #:ready-bases 3
           #:ready-geysers 5
           #:our-bases 3
           #:enemy-estimated-bases 3
           #:supply-used 130.0
           #:ally-army-supply 68.0
           #:ally-army-val 4800.0
           #:visible-enemy-val 1200.0
           #:believed-enemy-val 3000.0 ;; 1.60x believed ratio (zero 0.35x fog discount!)
           #:t2-ready #t
           #:elapsed-sec 480.0)]
         [acts-160x (evaluate-goal-cortex gf-160x-130sup)]
         [gf-150x-110sup
          (make-belief-consistent-goal-features
           #:race r
           #:workers 60.0
           #:ready-bases 3
           #:ready-geysers 4
           #:our-bases 3
           #:enemy-estimated-bases 3
           #:supply-used 110.0
           #:ally-army-supply 50.0
           #:ally-army-val 3750.0
           #:visible-enemy-val 0.0
           #:believed-enemy-val 2450.0 ;; >= 1.50x believed ratio even with 0.0 sim-adv override
           #:sim-commit-adv 0.0
           #:sim-survive-frac 0.65
           #:t2-ready #t
           #:elapsed-sec 450.0)]
         [acts-150x (evaluate-goal-cortex gf-150x-110sup)]
         [gf-post-wipe
          (make-belief-consistent-goal-features
           #:race r
           #:workers 52.0
           #:ready-bases 3
           #:ready-geysers 4
           #:ally-army-supply 30.0
           #:ally-army-val 2250.0
           #:visible-enemy-val 0.0
           #:believed-enemy-val 350.0
           #:enemy-army-wiped? #t
           #:t2-ready #t
           #:elapsed-sec 420.0)]
         [acts-wipe (evaluate-goal-cortex gf-post-wipe)])
    (check-true! (> (goal-activations-push acts-160x) (+ (goal-activations-hold acts-160x) 0.12))
                 (format "Law 13 (~a): 1.6x/130-supply lead push (~a) > hold (~a) + 0.12"
                         r (goal-activations-push acts-160x) (goal-activations-hold acts-160x)))
    (check-true! (> (goal-activations-push acts-150x) (goal-activations-hold acts-150x))
                 (format "Law 13 (~a): 1.5x/110-supply lead push (~a) > hold (~a)"
                         r (goal-activations-push acts-150x) (goal-activations-hold acts-150x)))
    (check-true! (> (goal-activations-push acts-wipe) (+ (goal-activations-hold acts-wipe) 0.12))
                 (format "Law 13 (~a): post-wipe counter-push push (~a) > hold (~a) + 0.12"
                         r (goal-activations-push acts-wipe) (goal-activations-hold acts-wipe)))))

;; 5b. Unified `make-belief-consistent-goal-features` invariants:
;;     - zero-arg safe defaults,
;;     - uses `enemy-estimated-bases` (no +3 base illusion vs 5-base fog Zerg),
;;     - continuous `aa-deficit = clamp(enemy_air_share - ally_aa_share, -1, 1)`,
;;     - continuous `upg-diff-norm` from `enemy-upgrade-advantage`,
;;     - zero `0.35x` passive fog discount (outnumbered 2,000 vs 8,000 fog army suppresses push < hold).
(let* ([gf-default (make-belief-consistent-goal-features)]
       [fv-default (goal-features->flvector gf-default)]
       [gf-fog-8k
        (make-belief-consistent-goal-features
         #:race 'Protoss
         #:workers 60.0
         #:ready-bases 3
         #:ready-geysers 6
         #:our-bases 3
         #:enemy-estimated-bases 5
         #:enemy-upgrade-advantage 2.0
         #:enemy-air-share 0.65
         #:ally-aa-share 0.15
         #:ally-army-supply 32.0
         #:ally-army-val 2000.0
         #:visible-enemy-val 0.0
         #:believed-enemy-val 8000.0
         #:elapsed-sec 600.0)]
       [acts-fog-8k (evaluate-goal-cortex gf-fog-8k)])
  (check-true! (= (flvector-length fv-default) 28) "make-belief-consistent-goal-features zero-arg length 28")
  (check-approx! (goal-features-base-diff-norm gf-fog-8k) (tanh (/ -2.0 2.5)) 1e-6
                 "base-diff-norm uses enemy-estimated-bases (3 vs 5 -> -2/2.5)")
  (check-approx! (goal-features-aa-deficit gf-fog-8k) 0.50 1e-6
                 "aa-deficit equals clamp(0.65 - 0.15, -1, 1) = 0.50")
  (check-approx! (goal-features-upg-diff-norm gf-fog-8k) (tanh -1.0) 1e-6
                 "upg-diff-norm reflects +2 enemy-upgrade-advantage")
  (check-true! (< (goal-features-believed-log-parity gf-fog-8k) -0.80)
               (format "zero 0.35x fog discount preserves negative believed-log-parity (got ~a)"
                       (goal-features-believed-log-parity gf-fog-8k)))
  (check-true! (< (goal-activations-push acts-fog-8k) 0.15)
               (format "outnumbered vs 8k fog army suppresses push < 0.15 (got ~a)"
                       (goal-activations-push acts-fog-8k)))
  (check-true! (> (goal-activations-hold acts-fog-8k) 0.70)
               (format "outnumbered vs 8k fog army holds > 0.70 (got ~a)"
                       (goal-activations-hold acts-fog-8k))))

;; 5c. Multi-base OWM destroyed-army conservation (`tau = 75s`) drops believed army on wipe instead of phantom refill
(let* ([owm-pvp (make-opponent-world-model 'Protoss)]
       [ebldgs-3b
        (list (hasheq 'id 101 'type 'nexus 'x 160.0 'y 160.0 'hp 1000 'build-progress 1.0)
              (hasheq 'id 102 'type 'nexus 'x 142.0 'y 150.0 'hp 1000 'build-progress 1.0)
              (hasheq 'id 103 'type 'nexus 'x 125.0 'y 155.0 'hp 1000 'build-progress 1.0)
              (hasheq 'id 104 'type 'assimilator 'x 164.0 'y 156.0 'hp 450 'build-progress 1.0)
              (hasheq 'id 105 'type 'assimilator 'x 156.0 'y 164.0 'hp 450 'build-progress 1.0)
              (hasheq 'id 106 'type 'gateway 'x 152.0 'y 154.0 'hp 500 'build-progress 1.0)
              (hasheq 'id 107 'type 'gateway 'x 149.0 'y 154.0 'hp 500 'build-progress 1.0)
              (hasheq 'id 108 'type 'robotics-facility 'x 152.0 'y 150.0 'hp 600 'build-progress 1.0))]
       [earmy-10m
        (append (for/list ([i (in-range 14)])
                  (hasheq 'id (+ 500 i) 'type 'stalker 'x 110.0 'y (+ 110.0 (* 0.4 i)) 'hp 80))
                (for/list ([i (in-range 4)])
                  (hasheq 'id (+ 550 i) 'type 'immortal 'x 112.0 'y (+ 110.0 (* 0.5 i)) 'hp 200)))]
       [dead-ids (append (for/list ([i (in-range 14)]) (+ 500 i))
                         (for/list ([i (in-range 4)]) (+ 550 i)))]
       [_ (step-opponent-world-model!
           owm-pvp
           (hasheq 'frame 4480 'enemy-race 'Protoss 'enemy-buildings (take ebldgs-3b 2) 'enemy-units '()))]
       [sum-pre (step-opponent-world-model!
                 owm-pvp
                 (hasheq 'frame 13440 'enemy-race 'Protoss 'enemy-buildings ebldgs-3b 'enemy-units earmy-10m))]
       [sum-wipe (step-opponent-world-model!
                  owm-pvp
                  (hasheq 'frame 13484 'enemy-race 'Protoss 'enemy-buildings ebldgs-3b 'enemy-units '()
                          'dead-unit-tags dead-ids))])
  (check-true! (> (opponent-world-summary-believed-total-army-value sum-pre) 3500)
               (format "pre-wipe 3-base army value > 3500 (got ~a)"
                       (opponent-world-summary-believed-total-army-value sum-pre)))
  (check-true! (< (opponent-world-summary-believed-total-army-value sum-wipe) 600)
               (format "post-wipe 3-base believed army drops < 600 without phantom refill (got ~a)"
                       (opponent-world-summary-believed-total-army-value sum-wipe))))

;; 5d. Unit-birth-rate facility lower bounds, Nydus DAG, mass-Queen lift, capital-air shares & T3 guard
(let* ([owm-reaper (make-opponent-world-model 'Terran)]
       [_ (step-opponent-world-model!
           owm-reaper
           (hasheq 'frame 4256 'enemy-race 'Terran
                   'enemy-buildings (list (hasheq 'id 1 'type 'orbital-command 'x 160.0 'y 160.0 'build-progress 1.0)
                                          (hasheq 'id 2 'type 'command-center 'x 142.0 'y 150.0 'build-progress 1.0))
                   'enemy-units (for/list ([i (in-range 12)])
                                  (hasheq 'id (+ 100 i) 'type 'reaper 'x 90.0 'y (+ 90.0 (* 0.3 i)) 'hp 60))))]
       [snap-reaper (owm-belief-telemetry-snapshot owm-reaper #f 4256)]
       [owm-bc (make-opponent-world-model 'Terran)]
       [sum-bc (step-opponent-world-model!
                owm-bc
                (hasheq 'frame 6720 'enemy-race 'Terran
                        'enemy-buildings (list (hasheq 'id 11 'type 'orbital-command 'x 160.0 'y 160.0 'build-progress 1.0)
                                               (hasheq 'id 12 'type 'command-center 'x 142.0 'y 150.0 'build-progress 1.0))
                        'enemy-units (for/list ([i (in-range 3)])
                                       (hasheq 'id (+ 200 i) 'type 'battlecruiser 'x 120.0 'y (+ 120.0 i) 'hp 550))))]
       [sig-bc (owm-build-control-signals sum-bc #:enemy-upgrade-advantage 1.5)]
       [owm-tempest (make-opponent-world-model 'Protoss)]
       [sum-tempest (step-opponent-world-model!
                     owm-tempest
                     (hasheq 'frame 6944 'enemy-race 'Protoss
                             'enemy-buildings (list (hasheq 'id 21 'type 'nexus 'x 160.0 'y 160.0 'build-progress 1.0)
                                                    (hasheq 'id 22 'type 'nexus 'x 142.0 'y 150.0 'build-progress 1.0))
                             'enemy-units (for/list ([i (in-range 5)])
                                            (hasheq 'id (+ 300 i) 'type 'tempest 'x 120.0 'y (+ 120.0 i) 'hp 200))))]
       [sig-tempest (owm-build-control-signals sum-tempest)]
       [owm-zq (make-opponent-world-model 'Zerg)]
       [sum-zq (step-opponent-world-model!
                owm-zq
                (hasheq 'frame 8064
                        'expansion-pads (list (cons 32.0 32.0) (cons 160.0 160.0) (cons 142.0 150.0))
                        'enemy-buildings (list (hasheq 'id 31 'type 'hatchery 'x 160.0 'y 160.0 'build-progress 1.0)
                                               (hasheq 'id 32 'type 'hatchery 'x 142.0 'y 150.0 'build-progress 1.0)
                                               (hasheq 'id 33 'type 'hatchery 'x 153.0 'y 158.0 'build-progress 1.0)
                                               (hasheq 'id 34 'type 'hatchery 'x 158.0 'y 152.0 'build-progress 1.0)
                                               (hasheq 'id 35 'type 'hatchery 'x 149.0 'y 150.0 'build-progress 1.0)
                                               (hasheq 'id 36 'type 'nydus-worm 'x 60.0 'y 60.0 'build-progress 1.0))
                        'enemy-units (for/list ([i (in-range 7)])
                                       (hasheq 'id (+ 400 i) 'type 'queen 'x 145.0 'y (+ 145.0 (* 0.5 i)) 'hp 175))))]
       [zq-units (owm-calibrated-unit-counts sum-zq)]
       [zq-bldgs (opponent-world-summary-known-bldg-counts sum-zq)])
  (check-true! (>= (hash-ref (hash-ref snap-reaper 'prod) 'barracks 0) 4)
               (format "birth-rate bound catches 2-base multi-Rax Reapers >= 4 (got ~a)"
                       (hash-ref snap-reaper 'prod)))
  (check-true! (>= (hash-ref (owm-belief-telemetry-snapshot owm-bc #f 6720) 'prod-starport-check
                             (hash-ref (hash-ref (owm-belief-telemetry-snapshot owm-bc #f 6720) 'prod) 'starport 0))
                   2)
               "birth-rate bound catches 2-base multi-Starport FastBC >= 2")
  (check-true! (>= (hash-ref (hash-ref (owm-belief-telemetry-snapshot owm-tempest #f 6944) 'prod) 'stargate 0) 2)
               "birth-rate bound catches 2-base multi-Stargate Tempests >= 2")
  (check-approx! (owm-control-signals-enemy-upgrade-advantage sig-bc) 1.5 1e-6
                 "owm-build-control-signals preserves fractional enemy-upgrade-advantage")
  (check-true! (> (owm-signals-enemy-air-share sig-bc) 0.90) "FastBC enemy-air-share > 0.90")
  (check-true! (> (owm-signals-capital-air-share sig-bc) 0.90) "FastBC capital-air-share > 0.90")
  (check-true! (> (owm-signals-capital-air-share sig-tempest) 0.90) "Tempest capital-air-share > 0.90")
  (check-true! (not (eq? (owm-anti-counter-t3-recommendation sig-tempest 'Zerg) 'orthogonal-ground-t3))
               "5 Tempests NEVER trigger orthogonal-ground-t3 inversion bug")
  (check-true! (not (eq? (owm-anti-counter-t3-recommendation sig-bc 'Zerg) 'orthogonal-ground-t3))
               "3 Battlecruisers NEVER trigger orthogonal-ground-t3 inversion bug")
  (check-true! (eq? (opponent-world-summary-enemy-race sum-zq) 'Zerg) "nydus-worm/hatchery detects Zerg")
  (check-true! (and (> (hash-ref zq-bldgs 'nydus-network 0) 0)
                    (> (hash-ref zq-bldgs 'lair 0) 0))
               "nydus-worm implies nydus-network + lair in DAG closure")
  (check-true! (> (hash-ref zq-units 'queen 0) 7)
               (format "mass-Queen + off-pad Hatcheries lifts min(5, est-bases) Queen cap (got ~a)"
                       (hash-ref zq-units 'queen 0))))

;; 5e. Belief-consistent `compute-calibrated-win-prob` + `'gas-harvesters` support
(let* ([obs-fog-trap
        (hasheq 'frame 13440
                'mineral-harvesters 48
                'gas-harvesters 18 ;; canonical wire key without 'vespene-harvesters
                'own-bases 3
                'ally-units (for/list ([i (in-range 15)])
                              (hasheq 'id (+ 10 i) 'type 'stalker 'hp 80))
                ;; Only 1 enemy scout Probe visible while 5-base 80-supply army sits in fog!
                'enemy-units (list (hasheq 'id 999 'type 'probe 'hp 20))
                'owm-estimated-enemy-workers 70
                'owm-believed-enemy-army-sup 80.0
                'owm-believed-enemy-army-val 6200.0
                'owm-estimated-enemy-bases 5)]
       [wp-obs-keys (compute-calibrated-win-prob obs-fog-trap)]
       [sb-obs-keys (compute-calibrated-snowball-adv obs-fog-trap)]
       [wp-kw (compute-calibrated-win-prob
               (hasheq 'frame 13440
                       'mineral-harvesters 48
                       'gas-harvesters 18
                       'own-bases 3
                       'ally-units (for/list ([i (in-range 15)])
                                     (hasheq 'id (+ 10 i) 'type 'stalker 'hp 80))
                       'enemy-units (list (hasheq 'id 999 'type 'probe 'hp 20)))
               #:owm-enemy-workers 70
               #:owm-enemy-army-sup 80.0
               #:owm-enemy-army-val 6200.0
               #:owm-enemy-bases 5)])
  (check-approx! wp-obs-keys wp-kw 1e-9 "obs OWM keys and keyword OWM args match identically")
  (check-true! (< wp-obs-keys 0.35)
               (format "1 visible scout worker vs 5-base 80-sup fog army must keep win-prob < 0.35 (got ~a)" wp-obs-keys))
  (check-true! (< sb-obs-keys 0.0)
               (format "1 visible scout worker vs 5-base 80-sup fog army must keep snowball-adv < 0.0 (got ~a)" sb-obs-keys)))

;; -----------------------------------------------------------------------------
;; 6. Wave 27 Bidirectional Neuro-Stochastic Alignment:
;;    Midgame Timing / Anti-Greedy-Macro Push, Maxed Siege-Breaker,
;;    OWM Epistemic `sigma_fog`, Upper-Quantile Tail, & `lambda_risk(d)`
;; -----------------------------------------------------------------------------

;; 6a. 55-supply Terran bio-tank timing vs greedy 5-base Zerg (parity 1.15x & 0.98x)
;;     and 175-supply mineral-bank siege-breaker activate push > hold across Z/T/P
(for ([r (in-list '(Terran Protoss Zerg))])
  (let* ([gf-timing-115x-fog
          (make-belief-consistent-goal-features
           #:race r
           #:workers 56.0
           #:ready-bases 3
           #:ready-geysers 5
           #:our-bases 3
           #:enemy-estimated-bases 5
           #:supply-used 111.0
           #:ally-army-supply 55.0
           #:ally-army-val 2530.0
           #:visible-enemy-val 0.0
           #:believed-enemy-val 2200.0 ;; 1.15x parity vs greedy 5-base opponent
           #:t2-ready #t
           #:fog-sigma 0.45
           #:elapsed-sec 450.0)]
         [acts-115x-fog (evaluate-goal-cortex gf-timing-115x-fog)]
         [gf-timing-115x-anchored
          (make-belief-consistent-goal-features
           #:race r
           #:workers 56.0
           #:ready-bases 3
           #:ready-geysers 5
           #:our-bases 3
           #:enemy-estimated-bases 5
           #:supply-used 111.0
           #:ally-army-supply 55.0
           #:ally-army-val 2530.0
           #:visible-enemy-val 2200.0
           #:believed-enemy-val 2200.0
           #:t2-ready #t
           #:fog-sigma 0.45
           #:elapsed-sec 450.0)]
         [acts-115x-anch (evaluate-goal-cortex gf-timing-115x-anchored)]
         [gf-anti-greed-098x
          (make-belief-consistent-goal-features
           #:race r
           #:workers 58.0
           #:ready-bases 3
           #:ready-geysers 5
           #:our-bases 3
           #:enemy-estimated-bases 5
           #:supply-used 114.0
           #:ally-army-supply 56.0
           #:ally-army-val 2450.0
           #:visible-enemy-val 2500.0
           #:believed-enemy-val 2500.0 ;; 0.98x parity punishing 5-base greedy macro
           #:t2-ready #t
           #:elapsed-sec 465.0)]
         [acts-098x (evaluate-goal-cortex gf-anti-greed-098x)]
         [gf-maxed-175
          (make-belief-consistent-goal-features
           #:race r
           #:workers 68.0
           #:ready-bases 4
           #:ready-geysers 7
           #:avail-min 1800.0
           #:avail-gas 650.0
           #:our-bases 4
           #:enemy-estimated-bases 4
           #:supply-used 175.0
           #:ally-army-supply 107.0
           #:ally-army-val 6800.0
           #:visible-enemy-val 6200.0
           #:believed-enemy-val 6200.0
           #:t2-ready #t
           #:t3-ready #t
           #:elapsed-sec 720.0)]
         [acts-maxed (evaluate-goal-cortex gf-maxed-175)])
    (check-true! (> (goal-activations-push acts-115x-fog) (+ (goal-activations-hold acts-115x-fog) 0.25))
                 (format "W27 6a (~a): 55-sup 1.15x timing vs 5b Zerg (vis=0) push (~a) > hold (~a) + 0.25"
                         r (goal-activations-push acts-115x-fog) (goal-activations-hold acts-115x-fog)))
    (check-true! (> (goal-activations-push acts-115x-anch) (+ (goal-activations-hold acts-115x-anch) 0.20))
                 (format "W27 6a (~a): 55-sup 1.15x timing vs 5b Zerg (anchored) push (~a) > hold (~a) + 0.20"
                         r (goal-activations-push acts-115x-anch) (goal-activations-hold acts-115x-anch)))
    (check-true! (> (goal-activations-push acts-098x) (goal-activations-hold acts-098x))
                 (format "W27 6a (~a): 56-sup 0.98x anti-greed vs 5b opponent push (~a) > hold (~a)"
                         r (goal-activations-push acts-098x) (goal-activations-hold acts-098x)))
    (check-true! (and (> (goal-activations-push acts-maxed) 0.68)
                      (< (goal-activations-hold acts-maxed) 0.25))
                 (format "W27 6a (~a): 175-sup + 1800M bank siege-breaker push (~a) > 0.68 & hold (~a) < 0.25"
                         r (goal-activations-push acts-maxed) (goal-activations-hold acts-maxed)))))

;; 6b. Bidirectional Neuro-Stochastic Alignment: `sigma_fog`, upper-quantile tail,
;;     CVaR feature blending, and continuous `goal-tactical-risk-weight` (`lambda_risk(d)`)
(let* ([owm-clear (make-opponent-world-model 'Zerg)]
       [sum-clear
        (step-opponent-world-model!
         owm-clear
         (hasheq 'frame 4480 'enemy-race 'Zerg
                 'enemy-buildings (list (hasheq 'id 1 'type 'hatchery 'x 160.0 'y 160.0 'build-progress 1.0)
                                        (hasheq 'id 2 'type 'hatchery 'x 142.0 'y 150.0 'build-progress 1.0))
                 'enemy-units (for/list ([i (in-range 12)])
                                (hasheq 'id (+ 100 i) 'type 'roach 'x 135.0 'y (+ 140.0 (* 0.5 i)) 'hp 145))))]
       [owm-foggy (make-opponent-world-model 'Zerg)]
       [sum-foggy
        (step-opponent-world-model!
         owm-foggy
         (hasheq 'frame 11200 'enemy-race 'Zerg
                 'enemy-buildings (list (hasheq 'id 11 'type 'hatchery 'x 160.0 'y 160.0 'build-progress 1.0))
                 'enemy-units '()))]
       [sig-clear (owm-epistemic-fog-uncertainty sum-clear #:fog-staleness 0.05)]
       [sig-foggy (owm-epistemic-fog-uncertainty sum-foggy #:fog-staleness 0.85)]
       [uq-lo (owm-upper-quantile-fog-army-value sum-foggy #:sigma-fog sig-foggy #:risk-weight 0.20)]
       [uq-hi (owm-upper-quantile-fog-army-value sum-foggy #:sigma-fog sig-foggy #:risk-weight 0.95)]
       [owm-temp (make-opponent-world-model 'Protoss)]
       [sum-temp
        (step-opponent-world-model!
         owm-temp
         (hasheq 'frame 12000 'enemy-race 'Protoss
                 'enemy-buildings (list (hasheq 'id 21 'type 'nexus 'x 160.0 'y 160.0 'build-progress 1.0))
                 'enemy-units (for/list ([i (in-range 6)])
                                (hasheq 'id (+ 300 i) 'type 'tempest 'x 120.0 'y (+ 120.0 i) 'hp 200))))]
       [cs-bd (owm-capital-and-siege-breakdown sum-temp)]
       [lam-push (goal-tactical-risk-weight (goal-activations 0.5 0.5 0.5 0.5 0.5 0.7 0.85 0.15 0.05 0.6))]
       [lam-neu  (goal-tactical-risk-weight (goal-activations 0.5 0.5 0.5 0.5 0.5 0.5 0.50 0.50 0.10 0.3))]
       [lam-hold (goal-tactical-risk-weight (goal-activations 0.5 0.5 0.5 0.5 0.5 0.8 0.10 0.85 0.30 0.1))]
       [gf-cvar-pos
        (make-belief-consistent-goal-features
         #:race 'Terran #:ally-army-supply 48.0 #:ally-army-val 2400.0
         #:visible-enemy-val 2000.0 #:believed-enemy-val 2000.0
         #:sim-commit-net-delta 400.0 #:sim-retreat-net-delta 0.0
         #:sim-cvar-net-delta 250.0 #:fog-sigma 0.75)]
       [gf-cvar-neg
        (make-belief-consistent-goal-features
         #:race 'Terran #:ally-army-supply 48.0 #:ally-army-val 2400.0
         #:visible-enemy-val 2000.0 #:believed-enemy-val 2000.0
         #:sim-commit-net-delta 400.0 #:sim-retreat-net-delta 0.0
         #:sim-cvar-net-delta -1400.0 #:fog-sigma 0.75)])
  (check-true! (> sig-foggy (+ sig-clear 0.25))
               (format "W27 6b: stale unscouted OWM sigma_fog (~a) > scouted contact sigma_fog (~a) + 0.25"
                       sig-foggy sig-clear))
  (check-true! (> uq-hi uq-lo)
               (format "W27 6b: upper-quantile fog army value rises with risk-weight (~a > ~a)" uq-hi uq-lo))
  (check-true! (and (>= (hash-ref cs-bd 'capital-air-count 0.0) 6.0)
                    (= (hash-ref cs-bd 'max-threat-range 0.0) 14.0))
               (format "W27 6b: owm-capital-and-siege-breakdown detects >=6 Tempests at 14.0t range (~s)" cs-bd))
  (check-true! (and (< lam-push lam-neu) (< lam-neu lam-hold))
               (format "W27 6b: lambda_risk(d) decreases monotonically with neural push drive (~a < ~a < ~a)"
                       lam-push lam-neu lam-hold))
  (check-approx! lam-push 0.36 1e-6 "W27 6b: lambda_risk(0.85 - 0.15 = +0.70) = 0.85 - 0.49 = 0.36")
  (check-true! (< (goal-features-sim-commit-adv gf-cvar-neg)
                  (goal-features-sim-commit-adv gf-cvar-pos))
               "W27 6b: negative tail sim-cvar-net-delta lowers belief-consistent sim-commit-adv"))

;; -----------------------------------------------------------------------------
;; 7. Wave 28 Multi-Source Offline RL Scorer, 115-Scenario Tactical Expected
;;    Return, 68-Replay Off-Policy Improvement, & Pro-Deep Timing/Link-Up Laws
;; -----------------------------------------------------------------------------

;; 7a. Pro-Deep Timing, Solo-Trickle Restraint & Linked Multi-Prong Monotonicity Laws
(for ([r (in-list '(Protoss Terran Zerg))])
  ;; Law 14a: Behind Pro p50 infra/3rd timing (Gate #3 / Rax #2-3 / 3rd Hatch) + bank excites infra & expand
  (let* ([inf-lo (evaluate-goal-cortex
                  (make-gf #:race r #:sat 0.92 #:cap 0.62 #:min-bank 0.15 #:drain 0.25 #:base-diff -0.35))]
         [inf-md (evaluate-goal-cortex
                  (make-gf #:race r #:sat 0.92 #:cap 0.62 #:min-bank 0.50 #:drain 0.22 #:base-diff -0.35))]
         [inf-hi (evaluate-goal-cortex
                  (make-gf #:race r #:sat 0.92 #:cap 0.62 #:min-bank 0.88 #:drain 0.18 #:base-diff -0.35
                           #:miss-addon (if (eq? r 'Terran) 0.50 0.0)))])
    (check-true! (and (< (goal-activations-infra inf-lo) (goal-activations-infra inf-md))
                      (< (goal-activations-infra inf-md) (goal-activations-infra inf-hi))
                      (> (goal-activations-infra inf-hi) 0.78))
                 (format "W28 Law 14a (~a): Pro-Deep infra lag + mineral bank excites infra > 0.78" r))
    (check-true! (and (< (goal-activations-expand inf-lo) (goal-activations-expand inf-hi))
                      (> (goal-activations-expand inf-hi) 0.62))
                 (format "W28 Law 14a (~a): Pro-Deep 3rd-base lag + mineral bank excites expand > 0.62" r)))

  ;; Law 14b: Behind Pro p50 Tank / Colossus / Spire + Upgrade timing with gas bank excites tech & upgrades
  (let* ([tc-lo (evaluate-goal-cortex
                 (make-gf #:race r #:sat 0.90 #:cap 0.68 #:gas-bank 0.12 #:t2 1.0 #:t3 0.0
                          #:upg-diff 0.25 #:aa-def 0.00 #:phase 0.55))]
         [tc-md (evaluate-goal-cortex
                 (make-gf #:race r #:sat 0.90 #:cap 0.68 #:gas-bank 0.52 #:t2 1.0 #:t3 0.0
                          #:upg-diff -0.20 #:aa-def 0.25 #:phase 0.55))]
         [tc-hi (evaluate-goal-cortex
                 (make-gf #:race r #:sat 0.90 #:cap 0.68 #:gas-bank 0.88 #:t2 1.0 #:t3 0.0
                          #:upg-diff -0.55 #:aa-def 0.60 #:phase 0.55))])
    (check-true! (and (< (goal-activations-tech tc-lo) (goal-activations-tech tc-md))
                      (< (goal-activations-tech tc-md) (goal-activations-tech tc-hi))
                      (> (goal-activations-tech tc-hi) 0.76))
                 (format "W28 Law 14b (~a): Pro-Deep splash/Spire lag + gas excites tech > 0.76" r))
    (check-true! (and (< (goal-activations-upgrades tc-lo) (goal-activations-upgrades tc-md))
                      (< (goal-activations-upgrades tc-md) (goal-activations-upgrades tc-hi))
                      (> (goal-activations-upgrades tc-hi) 0.72))
                 (format "W28 Law 14b (~a): Pro-Deep upgrade lag + gas excites upgrades > 0.72" r)))

  ;; Law 14c & 14d: Solo-trickle uphill choke restraint vs linked high-supply multiprong sweep
  (let* ([trickle (evaluate-goal-cortex
                   (make-gf #:race r #:sat 0.85 #:cap 0.65 #:army-cap 0.22
                            #:vis-par -0.35 #:bel-par -0.38 #:sim-adv -0.48
                            #:sim-surv 0.24 #:pre-shot 0.44 #:phase 0.52))]
         [linked-mp (evaluate-goal-cortex
                     (make-gf #:race r #:sat 1.05 #:cap 0.95 #:min-bank 0.68 #:gas-bank 0.55
                              #:t2 1.0 #:t3 1.0 #:army-cap 0.86 #:vis-par 0.45 #:bel-par 0.48
                              #:sim-adv 0.38 #:sim-surv 0.78 #:pre-shot 0.0 #:spike 1.0
                              #:stale 0.60 #:phase 0.80))])
    (check-true! (and (< (goal-activations-push trickle) 0.10)
                      (< (goal-activations-sweep trickle) 0.10)
                      (> (max (goal-activations-hold trickle) (goal-activations-retreat trickle)) 0.75))
                 (format "W28 Law 14c (~a): solo-trickle uphill choke suppresses push/sweep & holds/retreats" r))
    (check-true! (and (> (goal-activations-push linked-mp) (+ (goal-activations-hold linked-mp) 0.45))
                      (> (goal-activations-sweep linked-mp) 0.75))
                 (format "W28 Law 14d (~a): linked high-supply multiprong excites push & sweep > 0.75" r))))

;; 7b. All 115 Fast-Core Tactical Arena Scenarios (+ Full Catalog) Expected-Return Improvement
(let* ([prior-mdl (make-prior-only-rl-model)]
       [trained-mdl (make-live-trained-rl-model)]
       [all-scens (build-tactical-arena-pg-scenarios)]
       [fc-115 (filter tactical-pg-scenario-fast-core? all-scens)]
       [val-scens (filter (lambda (s) (= (modulo (tactical-pg-scenario-idx s) 5) 0)) all-scens)]
       [m115-p (evaluate-tactical-pg-metrics prior-mdl fc-115)]
       [m115-t (evaluate-tactical-pg-metrics trained-mdl fc-115)]
       [mall-p (evaluate-tactical-pg-metrics prior-mdl all-scens)]
       [mall-t (evaluate-tactical-pg-metrics trained-mdl all-scens)]
       [mval-p (evaluate-tactical-pg-metrics prior-mdl val-scens)]
       [mval-t (evaluate-tactical-pg-metrics trained-mdl val-scens)])
  (printf "  [TACTICAL-115] E[R]: prior=~a -> trained=~a (unif=~a) | L_PG: ~a -> ~a | top1: ~a% -> ~a%\n"
          (hash-ref m115-p 'expected_return)
          (hash-ref m115-t 'expected_return)
          (hash-ref m115-t 'uniform_baseline_return)
          (hash-ref m115-p 'pg_loss)
          (hash-ref m115-t 'pg_loss)
          (hash-ref m115-p 'top1_optimal_action_pct)
          (hash-ref m115-t 'top1_optimal_action_pct))
  (check-true! (= (length fc-115) 115)
               (format "Exact 115 fast_core scenarios in arena-scenarios.json (got ~a)" (length fc-115)))
  (check-true! (>= (length all-scens) 278)
               (format "Full tactical catalog >= 278 scenarios (got ~a)" (length all-scens)))
  (check-true! (> (hash-ref m115-t 'expected_return) (hash-ref m115-p 'expected_return))
               (format "W28 RL improves E[R_tactical-115] over prior (~a > ~a)"
                       (hash-ref m115-t 'expected_return) (hash-ref m115-p 'expected_return)))
  (check-true! (> (hash-ref m115-t 'expected_return)
                  (+ (hash-ref m115-t 'uniform_baseline_return) 0.15))
               "W28 RL beats uniform tactical policy by > +0.15 expected return on 115 scenarios")
  (check-true! (< (hash-ref m115-t 'pg_loss) (hash-ref m115-p 'pg_loss))
               "W28 RL reduces differentiable Policy-Gradient loss L_PG on 115 scenarios")
  (check-true! (> (hash-ref mall-t 'expected_return) (hash-ref mall-p 'expected_return))
               "W28 RL improves expected tactical return across full 295-scenario catalog")
  (check-true! (< (hash-ref mval-t 'pg_loss) (hash-ref mval-p 'pg_loss))
               "W28 RL reduces held-out unseen scenario Policy-Gradient loss L_PG"))

;; 7c. Unified 4-Benchmark RL Scorer (`rl-pro-tactics-scorer.rkt`) Contract & Offline RL Gain
;; 8. Wave 29: Situation-Conditioned Pro Curves, 6-Situation Monotonicity, & Per-Situation Offline RL
(begin
  ;; 8a. 6-Situation Pro Curve Schema, Backwards-Compatibility, & Empirical Quantiles
  (check-true! (= (length PRO-SCENARIO-IDS) 5)
               (format "PRO-SCENARIO-IDS retains 5-scenario backwards compatibility (got ~a)"
                       (length PRO-SCENARIO-IDS)))
  (check-true! (= (length PRO-SITUATION-IDS) 6)
               (format "PRO-SITUATION-IDS exposes all 6 concrete game situations (got ~a)"
                       (length PRO-SITUATION-IDS)))
  (check-true! (eq? (resolve-pro-situation-sym 'defensive-anti-allin) 'two-base-timing)
               "resolve-pro-situation-sym maps defensive-anti-allin -> two-base-timing")
  (check-true! (eq? (resolve-pro-situation-sym "capital-air-turtle") 'capital-air-turtle)
               "resolve-pro-situation-sym resolves string situation keys")

  ;; All 9 x 6 = 54 (matchup, situation) cells present with p25 <= p50 <= p75
  (for* ([mu '(PvP PvT PvZ TvP TvT TvZ ZvP ZvT ZvZ)]
         [sit PRO-SITUATION-IDS])
    (define sc (lookup-pro-situational-curve mu sit))
    (check-true! (and sc (pro-situational-curve? sc))
                 (format "Situational curve present for (~a, ~a)" mu sit))
    (for ([metric '(workers bases army-per-worker fac-air upgrade-bays anti-capital-air)])
      (define bnd (pro-situational-metric-band-at mu sit metric 480.0))
      (check-true! (and (<= (pro-scenario-band-p25 bnd) (+ (pro-scenario-band-p50 bnd) 1e-6))
                        (<= (pro-scenario-band-p50 bnd) (+ (pro-scenario-band-p75 bnd) 1e-6)))
                   (format "Quantile monotonicity p25<=p50<=p75 for (~a, ~a, ~a)" mu sit metric))))

  ;; O(1) Situation Posterior (`infer-pro-situation-posterior`) across all 6 regimes
  (define (argmax-situation post)
    (car (argmax cdr post)))
  (define (sum-posterior post)
    (for/fold ([s 0.0]) ([kv (in-list post)]) (+ s (cdr kv))))

  (let ([p-macro (infer-pro-situation-posterior
                  'Zerg 'Protoss (* 480 22.4)
                  #:our-bases 3 #:enemy-bases 3 #:workers 62.0
                  #:ally-army-val 3200.0 #:believed-enemy-val 3100.0)]
        [p-cheese (infer-pro-situation-posterior
                   'Protoss 'Zerg (* 180 22.4)
                   #:our-bases 1 #:enemy-bases 1 #:workers 19.0
                   #:cheese-window-rem 0.80 #:imminent-home-threat 0.65)]
        [p-2base (infer-pro-situation-posterior
                  'Zerg 'Protoss (* 480 22.4)
                  #:our-bases 3 #:enemy-bases 2 #:workers 58.0
                  #:ally-army-val 1450.0 #:believed-enemy-val 3800.0
                  #:enemy-upgrade-advantage 1.0)]
        [p-capair (infer-pro-situation-posterior
                   'Terran 'Terran (* 600 22.4)
                   #:our-bases 4 #:enemy-bases 3 #:workers 64.0
                   #:ally-army-val 4200.0 #:believed-enemy-val 4600.0
                   #:enemy-air-share 0.58 #:enemy-capital-air-count 4)]
        [p-harass (infer-pro-situation-posterior
                   'Terran 'Zerg (* 390 22.4)
                   #:our-bases 3 #:enemy-bases 3 #:workers 50.0
                   #:ally-army-val 2600.0 #:believed-enemy-val 2400.0
                   #:has-harass-tech? #t)]
        [p-catchup (infer-pro-situation-posterior
                    'Zerg 'Terran (* 300 22.4)
                    #:our-bases 1 #:enemy-bases 2 #:workers 23.0
                    #:ally-army-val 900.0 #:believed-enemy-val 1100.0
                    #:cheese-window-rem 0.0 #:post-cheese-handoff? #t
                    #:early-combat-loss-val 650.0)])
    (for ([p (list p-macro p-cheese p-2base p-capair p-harass p-catchup)])
      (check-approx! (sum-posterior p) 1.0 1e-5 "infer-pro-situation-posterior sums to 1.0"))
    (check-true! (eq? (argmax-situation p-macro) 'macro-3base)
                 "Posterior peaks on macro-3base in balanced 3-base macro")
    (check-true! (eq? (argmax-situation p-cheese) 'one-base-pressure-or-cheese)
                 "Posterior peaks on one-base-pressure-or-cheese under early cheese window")
    (check-true! (eq? (argmax-situation p-2base) 'two-base-timing)
                 "Posterior peaks on two-base-timing vs 2-base +2 timing deficit")
    (check-true! (eq? (argmax-situation p-capair) 'capital-air-turtle)
                 "Posterior peaks on capital-air-turtle vs sky-turtle enemy_air_share >= 0.40")
    (check-true! (eq? (argmax-situation p-harass) 'tech-harass-expand)
                 "Posterior peaks on tech-harass-expand with active harass tech on 3 bases")
    (check-true! (eq? (argmax-situation p-catchup) 'post-pressure-catchup)
                 "Posterior peaks on post-pressure-catchup on post-cheese 1-base deficit"))

  ;; Empirical Per-Situation Splits vs Diluted Matchup Averages
  ;; (1) ZvP 8:00 (480s): two-base-timing caps workers much lower than macro-3base & raises army/worker
  (let ([w-macro (pro-situational-target-workers-at 'Zerg 'Protoss 0 #:sec 480.0 #:situation 'macro-3base)]
        [w-2base (pro-situational-target-workers-at 'Zerg 'Protoss 0 #:sec 480.0 #:situation 'two-base-timing)]
        [w-anti  (pro-situational-target-workers-at 'Zerg 'Protoss 0 #:sec 480.0 #:situation 'defensive-anti-allin)]
        [apw-mac (pro-situational-army-per-worker-at 'Zerg 'Protoss 0 #:sec 480.0 #:situation 'macro-3base)]
        [apw-2b  (pro-situational-army-per-worker-at 'Zerg 'Protoss 0 #:sec 480.0 #:situation 'two-base-timing)]
        [av-40   (pro-situational-target-army-val-at 'Zerg 'Protoss 0 #:sec 480.0 #:situation 'two-base-timing #:workers 40)]
        [av-58   (pro-situational-target-army-val-at 'Zerg 'Protoss 0 #:sec 480.0 #:situation 'two-base-timing #:workers 58)])
    (check-approx! w-2base w-anti 1e-6 "defensive-anti-allin aliases two-base-timing worker curve")
    (check-true! (and (<= w-2base 54.0) (>= w-macro 62.0) (< (+ w-2base 10.0) w-macro))
                 (format "ZvP 8:00 two-base-timing workers (~a) << macro-3base (~a)" w-2base w-macro))
    (check-true! (> apw-2b apw-mac)
                 (format "ZvP 8:00 two-base-timing army-per-worker (~a) > macro-3base (~a)" apw-2b apw-mac))
    (check-true! (>= av-58 av-40)
                 "pro-situational-target-army-val-at scales non-decreasingly with worker count"))

  ;; (2) TvT 11:00..12:00: capital-air-turtle scales Starports, Armories/upgrade-bays, bases, & anti-capital-air
  (let ([fac-mac (pro-situational-facility-shares-at 'Terran 'Terran 0 #:sec 660.0 #:situation 'macro-3base)]
        [fac-air (pro-situational-facility-shares-at 'Terran 'Terran 0 #:sec 660.0 #:situation 'capital-air-turtle)]
        [b-air   (pro-situational-target-bases-at 'Terran 'Terran 0 #:sec 720.0 #:situation 'capital-air-turtle)]
        [cl-mac  (pro-situational-clade-priors-at 'Terran 'Terran 0 #:sec 660.0 #:situation 'macro-3base)]
        [cl-air  (pro-situational-clade-priors-at 'Terran 'Terran 0 #:sec 660.0 #:situation 'capital-air-turtle)])
    (check-true! (and (> (hash-ref fac-air 'starport) (hash-ref fac-mac 'starport))
                      (>= (hash-ref fac-air 'starport-count) 3.0)
                      (>= (hash-ref fac-air 'upgrade-bays) 2.0))
                 (format "TvT 11:00 capital-air-turtle scales Starports (~a) & upgrade-bays (~a)"
                         (hash-ref fac-air 'starport-count) (hash-ref fac-air 'upgrade-bays)))
    (check-true! (>= b-air 4.5)
                 (format "TvT 12:00 capital-air-turtle expands >= 4.5 bases (got ~a)" b-air))
    (check-true! (> (hash-ref cl-air 'anti-capital-air) (hash-ref cl-mac 'anti-capital-air))
                 "TvT capital-air-turtle boosts anti-capital-air clade prior over macro-3base"))

  ;; Facility shares & 5-clade priors form valid simplexes across all 3 races & all 6 situations
  (for* ([r '(Protoss Terran Zerg)]
         [sit PRO-SITUATION-IDS])
    (define fs (pro-situational-facility-shares-at r 'Terran 0 #:sec 540.0 #:situation sit))
    (define cp (pro-situational-clade-priors-at r 'Terran 0 #:sec 540.0 #:situation sit))
    (check-approx! (+ (hash-ref fs 'primary-share)
                      (hash-ref fs 'secondary-share)
                      (hash-ref fs 'air-share))
                   1.0 1e-5
                   (format "Facility shares sum to 1.0 for (~a, ~a)" r sit))
    (check-approx! (+ (hash-ref cp 'core-frontline)
                      (hash-ref cp 'splash-siege)
                      (hash-ref cp 'anti-capital-air)
                      (hash-ref cp 'caster-support)
                      (hash-ref cp 'mobile-harass))
                   1.0 1e-5
                   (format "Unit clade priors sum to 1.0 for (~a, ~a)" r sit)))

  ;; Optional #:enemy-capital-air-count keyword in make-belief-consistent-goal-features
  (let ([gf-base (make-belief-consistent-goal-features #:race 'Terran #:enemy-air-share 0.25 #:ally-aa-share 0.20)]
        [gf-cap4 (make-belief-consistent-goal-features #:race 'Terran #:enemy-air-share 0.25 #:ally-aa-share 0.20
                                                       #:enemy-capital-air-count 4)])
    (check-true! (> (goal-features-aa-deficit gf-cap4) (+ (goal-features-aa-deficit gf-base) 0.20))
                 "make-belief-consistent-goal-features boosts aa-deficit when enemy-capital-air-count >= 4"))

  ;; 8b. Neural Situation Conditioning & Monotonicity Across All 6 Situations (Zerg, Terran, Protoss)
  (for ([r '(Zerg Terran Protoss)])
    ;; Situation 1 & 3: macro-3base vs two-base-timing / defensive-anti-allin (anti-overdroning fix)
    (let ([s-macro (evaluate-goal-cortex
                    (make-gf #:race r #:sat 0.72 #:cap 0.38 #:min-bank 0.45 #:gas-bank 0.30
                             #:base-diff 0.0 #:vis-par 0.05 #:bel-par 0.05 #:phase 0.48))]
          [s-2b-lo (evaluate-goal-cortex
                    (make-gf #:race r #:sat 0.78 #:cap 0.44 #:min-bank 0.32 #:gas-bank 0.32
                             #:base-diff 0.15 #:upg-diff -0.35 #:vis-par -0.30 #:bel-par -0.45
                             #:home-thr 0.05 #:mid-thr 0.25 #:sim-adv -0.32 #:sim-surv 0.36 #:phase 0.52))]
          [s-2b-md (evaluate-goal-cortex
                    (make-gf #:race r #:sat 0.85 #:cap 0.62 #:min-bank 0.32 #:gas-bank 0.38
                             #:base-diff 0.18 #:upg-diff -0.42 #:vis-par -0.35 #:bel-par -0.52
                             #:home-thr 0.06 #:mid-thr 0.38 #:sim-adv -0.38 #:sim-surv 0.32 #:phase 0.54))]
          [s-2b-hi (evaluate-goal-cortex
                    (make-gf #:race r #:sat 0.90 #:cap 0.76 #:min-bank 0.32 #:gas-bank 0.45
                             #:base-diff 0.22 #:upg-diff -0.50 #:vis-par -0.45 #:bel-par -0.62
                             #:home-thr 0.08 #:mid-thr 0.48 #:sim-adv -0.45 #:sim-surv 0.28 #:phase 0.56))])
      (check-true! (and (> (goal-activations-workers s-macro) 0.60)
                        (> (goal-activations-expand s-macro) 0.50))
                   (format "W29 Sit-1 macro-3base (~a): sustains healthy workers & expand" r))
      (check-true! (and (> (goal-activations-workers s-2b-lo) (goal-activations-workers s-2b-md))
                        (> (goal-activations-workers s-2b-md) (goal-activations-workers s-2b-hi))
                        (< (goal-activations-workers s-2b-hi) 0.25)
                        (< (goal-activations-expand s-2b-hi) 0.28)
                        (> (goal-activations-army s-2b-hi) 0.84)
                        (> (goal-activations-tech s-2b-hi) 0.70))
                   (format "W29 Sit-3 two-base-timing (~a): over-droned deficit suppresses workers/expand & shifts mass to army+tech" r))
      (when (eq? r 'Zerg)
        (check-true! (< (goal-larva-worker-fraction s-2b-hi) 0.10)
                     "W29 Sit-3 Zerg larva fraction < 0.10 when over-droned into 2-base timing")))

    ;; Situation 2 & 6: one-base-pressure-or-cheese -> post-pressure-catchup graduation
    (let ([s-ch-hi (evaluate-goal-cortex
                    (make-gf #:race r #:sat 0.92 #:cap 0.28 #:min-bank 0.52 #:gas-bank 0.30
                             #:open 0.50 #:base-diff -0.54 #:cheese 0.85 #:t2 0.0
                             #:home-thr 0.55 #:bel-par -0.25 #:phase 0.26))]
          [s-ch-md (evaluate-goal-cortex
                    (make-gf #:race r #:sat 0.92 #:cap 0.28 #:min-bank 0.52 #:gas-bank 0.30
                             #:open 0.35 #:base-diff -0.54 #:cheese 0.35 #:t2 0.0
                             #:home-thr 0.12 #:bel-par -0.10 #:phase 0.30))]
          [s-catch (evaluate-goal-cortex
                    (make-gf #:race r #:sat 0.92 #:cap 0.28 #:min-bank 0.52 #:gas-bank 0.30
                             #:open 0.22 #:base-diff -0.54 #:cheese 0.0 #:t2 0.0
                             #:home-thr 0.0 #:bel-par -0.08 #:phase 0.34))])
      (check-true! (and (> (goal-activations-army s-ch-hi) 0.85)
                        (< (goal-activations-expand s-ch-hi) 0.25))
                   (format "W29 Sit-2 one-base-cheese (~a): prioritizes army & suppresses greedy expand" r))
      (check-true! (and (< (goal-activations-expand s-ch-hi) (goal-activations-expand s-ch-md))
                        (< (goal-activations-expand s-ch-md) (goal-activations-expand s-catch))
                        (> (goal-activations-expand s-catch) 0.72)
                        (> (goal-activations-workers s-catch) 0.75)
                        (> (goal-activations-tech s-catch) 0.60))
                   (format "W29 Sit-6 post-pressure-catchup (~a): cheese graduation behind in bases excites expand+workers+tech" r)))

    ;; Situation 4: capital-air-turtle (penalize passive hold, reinforce expand + tech + infra + contest)
    (let ([s-aa0 (evaluate-goal-cortex
                  (make-gf #:race r #:sat 0.92 #:cap 0.78 #:min-bank 0.68 #:gas-bank 0.65
                           #:drain 0.30 #:base-diff -0.35 #:t2 1.0 #:t3 1.0 #:aa-def 0.0 #:army-cap 0.62
                           #:vis-par 0.05 #:bel-par -0.05 #:home-thr 0.0 #:sim-adv 0.05
                           #:sim-surv 0.58 #:stale 0.48 #:phase 0.68))]
          [s-aa1 (evaluate-goal-cortex
                  (make-gf #:race r #:sat 0.92 #:cap 0.78 #:min-bank 0.68 #:gas-bank 0.65
                           #:drain 0.30 #:base-diff -0.35 #:t2 1.0 #:t3 1.0 #:aa-def 0.45 #:army-cap 0.62
                           #:vis-par 0.05 #:bel-par -0.05 #:home-thr 0.0 #:sim-adv 0.05
                           #:sim-surv 0.58 #:stale 0.48 #:phase 0.68))]
          [s-aa2 (evaluate-goal-cortex
                  (make-gf #:race r #:sat 0.92 #:cap 0.78 #:min-bank 0.68 #:gas-bank 0.65
                           #:drain 0.30 #:base-diff -0.35 #:t2 1.0 #:t3 1.0 #:aa-def 0.85 #:army-cap 0.62
                           #:vis-par 0.05 #:bel-par -0.05 #:home-thr 0.0 #:sim-adv 0.05
                           #:sim-surv 0.58 #:stale 0.48 #:phase 0.68))])
      (check-true! (and (< (goal-activations-tech s-aa0) (goal-activations-tech s-aa2))
                        (> (goal-activations-tech s-aa2) 0.80)
                        (> (goal-activations-infra s-aa2) (if (eq? r 'Zerg) 0.60 0.68))
                        (> (goal-activations-expand s-aa2) 0.68)
                        (< (goal-activations-hold s-aa2) 0.40)
                        (> (max (goal-activations-push s-aa2) (goal-activations-sweep s-aa2))
                           (+ (goal-activations-hold s-aa2) 0.25)))
                   (format "W29 Sit-4 capital-air-turtle (~a): aa-deficit + bank penalizes hold & reinforces expand+tech+infra+contest" r))
      (check-true! (>= (goal-activations-tech s-aa1) (goal-activations-tech s-aa0))
                   (format "W29 Sit-4 capital-air-turtle (~a): monotonic tech excitation on aa-deficit" r)))

    ;; Situation 5: tech-harass-expand (active map vision/sweep + tech + expand)
    (let ([s-har (evaluate-goal-cortex
                  (make-gf #:race r #:sat 0.84 #:cap 0.58 #:min-bank 0.55 #:gas-bank 0.55
                           #:t2 1.0 #:army-cap 0.52 #:vis-par 0.25 #:bel-par 0.22
                           #:sim-adv 0.22 #:sim-surv 0.68 #:spike 0.75 #:stale 0.72 #:phase 0.48))])
      (check-true! (and (> (goal-activations-sweep s-har) 0.58)
                        (> (goal-activations-expand s-har) 0.58)
                        (> (goal-activations-tech s-har) 0.65))
                   (format "W29 Sit-5 tech-harass-expand (~a): excites sweep + expand + tech" r))))

  ;; 7c + 8c. Unified Multi-Benchmark & Per-Situation Offline RL Report (`>= 194` live replays)
  (let* ([rep (compute-unified-rl-benchmark-report #:max-pro-replays 30)]
         [dc (hash-ref rep 'dataset_counts)]
         [cs (hash-ref rep 'composite_rl_scores_100)]
         [sc-cond (hash-ref rep 'situational_curve_conditioning)]
         [sit-p (hash-ref sc-cond 'prior)]
         [sit-t (hash-ref sc-cond 'trained)]
         [pro-sit (hash-ref sc-cond 'pro_corpus_by_situation)]
         [b1 (hash-ref rep 'benchmark_1_pro_curve_awr)]
         [b2 (hash-ref rep 'benchmark_2_pro_deep_alignment)]
         [b3 (hash-ref rep 'benchmark_3_mothman_offline_rl)])
    (printf "  [RL-SCORER] Composite: prior=~a -> trained=~a/100 | 54-Sit=~a->~a/100 | Mothman(~a reps) Delta_J_vs_prior=~a\n"
            (hash-ref cs 'prior_only)
            (hash-ref cs 'trained_w29_situational_rl)
            (hash-ref sit-p 'situational_alignment_score_100)
            (hash-ref sit-t 'situational_alignment_score_100)
            (hash-ref b3 'replays_parsed)
            (hash-ref b3 'delta_j_rl_trained_vs_prior))
    (check-true! (= (hash-ref dc 'pro_deep_matchups) 9) "Pro-Deep loads all 9 matchups")
    (check-true! (< (hash-ref b1 'heldout_awr_bce_trained)
                    (* 0.90 (hash-ref b1 'heldout_awr_bce_prior)))
                 "W29 Situational RL reduces held-out Pro-Curve AWR BCE by >= 10% over prior")
    (check-true! (> (hash-ref (hash-ref b2 'neural_policy_alignment_trained) 'neural_alignment_score_100)
                    (hash-ref (hash-ref b2 'neural_policy_alignment_prior) 'neural_alignment_score_100))
                 "W29 Situational RL improves Pro-Deep 9-matchup neural alignment score over prior")
    (check-true! (and (> (hash-ref sit-t 'situational_alignment_score_100)
                         (hash-ref sit-p 'situational_alignment_score_100))
                      (>= (hash-ref sit-t 'situations_passed) 48))
                 (format "W29 54-probe situational alignment improves over prior (~a -> ~a, ~a/54 passed)"
                         (hash-ref sit-p 'situational_alignment_score_100)
                         (hash-ref sit-t 'situational_alignment_score_100)
                         (hash-ref sit-t 'situations_passed)))
    (check-true! (= (length (hash-keys pro-sit)) 6)
                 "Per-situation RL breakdown covers all 6 situations")
    (check-true! (> (hash-ref cs 'trained_w29_situational_rl) (hash-ref cs 'prior_only))
                 "W29 Situational RL improves unified 4-benchmark composite [0..100] score over prior")
    (for ([(k v) (in-hash (hash-ref cs 'by_benchmark_trained_100))])
      (check-true! (and (>= v 0.0) (<= v 100.0))
                   (format "Benchmark score ~a bounded in [0, 100] (got ~a)" k v)))
    (when (> (hash-ref b3 'replays_parsed) 0)
      (check-true! (>= (hash-ref b3 'replays_parsed) 194)
                   (format "Parsed >= 194 live redesigned Mothman AI Arena replays across dec04+dec05 (got ~a)"
                           (hash-ref b3 'replays_parsed)))
      (check-true! (> (hash-ref b3 'delta_j_rl_trained_vs_prior) 0.0)
                   (format "Positive Offline RL policy advantage Delta_J_RL vs prior > 0 (got ~a)"
                           (hash-ref b3 'delta_j_rl_trained_vs_prior)))
      (check-true! (> (hash-ref b3 'delta_j_rl_trained_vs_behavior) 0.0)
                   (format "Positive Offline RL policy advantage Delta_J_RL vs live behavior > 0 (got ~a)"
                           (hash-ref b3 'delta_j_rl_trained_vs_behavior))))))

(unless (null? fail-msgs)
  (error 'goal-cortex-test "~a assertions failed: ~s" (length fail-msgs) (reverse fail-msgs)))
(printf "  [PASS] goal-cortex-test.rkt: ~a/~a assertions passed.\n" pass-count pass-count)
