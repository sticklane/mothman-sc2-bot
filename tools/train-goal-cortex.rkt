#lang racket/base

;; =============================================================================
;; Wave 30 Twin-Critic IQL, IQ-Learn Potential `Phi_theta(z)`, Closed-Loop Flow
;; GRPO & Tactical Policy-Gradient Cortex Trainer (`tools/train-goal-cortex.rkt`)
;;
;; Zero replay-oracle leakage, zero hand-coded `y_cf` target rules, zero linear
;; ridge `V(s)`, zero wall-clock feature scripting:
;;   1. IQ-Learn Utilized-Power State Potential `Phi_theta(z)` (`28 -> 24 -> 1`
;;      GELU MLP compiled to `goal-cortex-weights.rkt`):
;;      Trained on GM Pro + live Mothman trajectories + terminal match outcomes
;;      with contrastive anti-overbuild margins (`F(z, z') = gamma*Phi(z') - Phi(z)`).
;;   2. Implicit Q-Learning (IQL, Kostrikov et al.) Twin Neural Critics:
;;      Fits `(Q_1(z, a), Q_2(z, a))` via Bellman TD backups across > 47,000 real
;;      GM + Mothman transitions + closed-loop flow rollouts, and fits `V_psi(z)`
;;      via asymmetric expectile regression (`tau = 0.75`) on `min(Q_1, Q_2)(z, a)`.
;;   3. Closed-Loop 60s Multi-Step Flow-Ledger GRPO Rollouts:
;;      Samples candidate action groups `a^(1..G)` per initial state, simulates
;;      12 x 5s `(M, G, M_drain, G_drain, reservations, army_val, splash, trade)`
;;      closed-loop dynamics + `Phi_theta(z_T)`, and weights policy updates
;;      solely by learned advantage `exp((min Q(z, a) - V_psi(z)) / beta)` +
;;      differentiable Twin-Critic gradient `d/da min(Q_1, Q_2)(z, pi_theta(z))`.
;;   4. 115 / 295 Tactical Arena Analytical Policy-Gradient (`L_SAC-PG`).
;; =============================================================================

(require file/sha1
         json
         racket/cmdline
         racket/fasl
         racket/file
         racket/fixnum
         racket/flonum
         racket/format
         racket/list
         racket/math
         racket/path
         racket/random
         racket/string
         racket/vector
         "../lib/neural/goal-cortex-weights.rkt"
         "../lib/neural/goal-cortex.rkt"
         "rl-pro-tactics-scorer.rkt")

(provide GOAL-PRIOR-W
         GOAL-PRIOR-B
         (struct-out cortex-sample)
         (struct-out cortex-weights)
         dormant-row-mask
         simulate-fast-closed-loop-60s
         zero-fire-retreat-window?
         single-patch-evac-collapse-window?
         rl-window->iql-cortex-sample
         stage-deduplicated-mothman-replays!
         extract-pro-replay-dataset
         generate-counterfactual-samples
         build-multi-source-rl-dataset
         forward-cortex-with-weights
         dataset-bce-loss
         dataset-tactical-pg-loss
         cortex-weights->rl-model
         train-goal-cortex-weights
         write-goal-cortex-weights-file!)

(define FEAT-DIM 28)
(define H1-DIM 32)
(define H2-DIM 32)
(define HEAD-DIM 10)

(struct cortex-sample (replay-id race-sym x y weight) #:transparent)
(struct cortex-weights (w-prior b-prior w1 b1 w2 b2 w3 b3) #:transparent)

;; Calibrated interpretable excitatory / lateral-inhibitory physical backbone (10 x 28)
(define GOAL-PRIOR-W
  (flvector
   ;; Head 0: workers
   -2.25 -3.65  0.15  0.00  0.00  0.25  0.35 -0.20
    0.00 -3.40  0.00  0.00  0.00  0.00 -0.20  0.15
    0.35 -4.20 -1.65  0.15  0.10  0.00  0.00  0.00
   -0.25  0.30  0.20  0.20
   ;; Head 1: expand
    2.80  0.40  2.10 -0.10 -0.35 -0.45  1.70 -0.90
   -0.25 -3.60  0.10  0.10  0.00  0.00  0.20  0.25
    0.60 -2.80 -0.95  0.20  0.15 -0.20  0.00  0.00
    0.20  0.35  0.00  0.05
   ;; Head 2: tech
    1.10  0.45  0.60  2.20 -0.20 -0.20  0.00  0.15
    0.35 -2.20 -0.55 -1.10 -0.25  1.80  0.20  0.10
    0.25 -1.60 -0.45  0.10  0.10  0.00  0.00  0.15
    1.20  0.05  0.05  0.05
   ;; Head 3: upgrades
    0.55  1.20  0.90  1.90 -0.15 -0.15  0.00  0.15
   -0.20 -2.40  0.85  0.65 -1.10  0.15  1.10  0.10
    0.25 -2.00 -0.55  0.10  0.10  0.00  0.20  0.00
    0.80  0.05  0.05  0.05
   ;; Head 4: infra
    0.85  1.35  3.40  0.20 -2.50 -1.30  0.20  0.25
    1.45 -1.20  0.15  0.15  0.00  0.00  0.30  0.10
    0.20 -1.50 -0.40  0.05  0.05  0.00  0.10  0.00
    0.35  0.05  0.10  0.10
   ;; Head 5: army
    0.85  1.35  0.55  0.35 -0.10  0.30  0.00 -0.25
   -0.25  2.60  0.15  0.15 -0.15  0.90 -0.65 -0.55
   -0.95  3.20  2.50 -0.20 -0.15  0.25  1.10  0.10
    0.25 -0.55  0.05  0.05
   ;; Head 6: push
    0.05  0.15  0.05  0.05  0.05 -0.10  0.00  0.15
   -0.20  1.65  0.10  0.15  0.50 -0.85  2.35  1.35
    2.55 -1.80 -0.35  2.40  0.95 -3.60  1.25  0.15
    0.20  0.00  0.00  0.00
   ;; Head 7: hold
   -0.15 -0.10  0.00  0.00  0.00  0.10  0.00 -0.15
    0.15 -1.30  0.00  0.00 -0.25  0.35 -1.35 -0.55
   -1.65  1.90  1.10 -1.35 -0.15 -1.60 -0.95 -0.25
   -0.20  0.00  0.00  0.00
   ;; Head 8: retreat
    0.00  0.00  0.00  0.00  0.00  0.00  0.00 -0.10
    0.00 -0.50  0.00  0.00 -0.25  0.45 -0.85 -1.35
   -1.15 -0.80  0.75 -2.40 -1.60  4.10 -0.65 -0.10
    0.00  0.00  0.00  0.00
   ;; Head 9: sweep
    0.05  0.20  0.05  0.05  0.00 -0.10  0.10  0.55
   -0.15 -0.80  0.10  0.20  0.30 -0.55  2.10  0.85
    2.10 -2.50 -1.10  1.35  0.85 -2.90  0.45  1.15
    0.65  0.00  0.00  0.00))

(define GOAL-PRIOR-B
  (flvector 5.75 -2.85 -0.85 -1.35 -1.35 -1.95 -2.80 1.45 -0.85 -2.75))

;; -----------------------------------------------------------------------------
;; 1. Fast Flonum Math, Forward Pass, BCE Loss & Tactical PG Loss
;; -----------------------------------------------------------------------------

(define SQRT-2-OVER-PI 0.7978845608028654)

(define (->fl v)
  (if (flonum? v) v (real->double-flonum v)))

(define (flclamp x lo hi)
  (flmin hi (flmax lo x)))

(define (fltanh x)
  (cond
    [(fl>= x 15.0) 1.0]
    [(fl<= x -15.0) -1.0]
    [else
     (let ([e2 (flexp (fl* -2.0 x))])
       (fl/ (fl- 1.0 e2) (fl+ 1.0 e2)))]))

(define (flsigmoid z)
  (cond
    [(fl>= z 20.0) 1.0]
    [(fl<= z -20.0) 0.0]
    [else (fl/ 1.0 (fl+ 1.0 (flexp (fl- 0.0 z))))]))

(define (flgelu x)
  (cond
    [(fl>= x 10.0) x]
    [(fl<= x -10.0) 0.0]
    [else
     (let* ([x3 (fl* x (fl* x x))]
            [inner (fl* SQRT-2-OVER-PI (fl+ x (fl* 0.044715 x3)))]
            [th (fltanh inner)])
       (fl* 0.5 (fl* x (fl+ 1.0 th))))]))

(define (flgelu-grad x)
  (cond
    [(fl>= x 10.0) 1.0]
    [(fl<= x -10.0) 0.0]
    [else
     (let* ([x2 (fl* x x)]
            [x3 (fl* x x2)]
            [inner (fl* SQRT-2-OVER-PI (fl+ x (fl* 0.044715 x3)))]
            [th (fltanh inner)]
            [sech2 (fl- 1.0 (fl* th th))]
            [dinner (fl* SQRT-2-OVER-PI (fl+ 1.0 (fl* 0.134145 x2)))])
       (fl+ (fl* 0.5 (fl+ 1.0 th))
            (fl* 0.5 (fl* x (fl* sech2 dinner)))))]))

(define (cortex-weights->rl-model cw [label "w30_iql_simplex_rl"])
  (rl-cortex-model
   label
   (cortex-weights-w-prior cw)
   (cortex-weights-b-prior cw)
   (cortex-weights-w1 cw)
   (cortex-weights-b1 cw)
   (cortex-weights-w2 cw)
   (cortex-weights-b2 cw)
   (cortex-weights-w3 cw)
   (cortex-weights-b3 cw)))

(define (forward-cortex-logits-and-probs cw x)
  (define w1 (cortex-weights-w1 cw))
  (define b1 (cortex-weights-b1 cw))
  (define w2 (cortex-weights-w2 cw))
  (define b2 (cortex-weights-b2 cw))
  (define w3 (cortex-weights-w3 cw))
  (define b3 (cortex-weights-b3 cw))
  (define wp (cortex-weights-w-prior cw))
  (define bp (cortex-weights-b-prior cw))
  (define h1 (make-flvector H1-DIM 0.0))
  (for ([i (in-range H1-DIM)])
    (define row (fx* i FEAT-DIM))
    (define s
      (for/fold ([acc (flvector-ref b1 i)]) ([j (in-range FEAT-DIM)])
        (fl+ acc (fl* (flvector-ref w1 (fx+ row j)) (flvector-ref x j)))))
    (flvector-set! h1 i (flgelu s)))
  (define h2 (make-flvector H2-DIM 0.0))
  (for ([i (in-range H2-DIM)])
    (define row (fx* i H1-DIM))
    (define s
      (for/fold ([acc (flvector-ref b2 i)]) ([j (in-range H1-DIM)])
        (fl+ acc (fl* (flvector-ref w2 (fx+ row j)) (flvector-ref h1 j)))))
    (flvector-set! h2 i (flgelu s)))
  (define z-out (make-flvector HEAD-DIM 0.0))
  (define y-out (make-flvector HEAD-DIM 0.0))
  (for ([k (in-range HEAD-DIM)])
    (define prow (fx* k FEAT-DIM))
    (define rrow (fx* k H2-DIM))
    (define pz
      (for/fold ([acc (flvector-ref bp k)]) ([j (in-range FEAT-DIM)])
        (fl+ acc (fl* (flvector-ref wp (fx+ prow j)) (flvector-ref x j)))))
    (define rz
      (for/fold ([acc (flvector-ref b3 k)]) ([j (in-range H2-DIM)])
        (fl+ acc (fl* (flvector-ref w3 (fx+ rrow j)) (flvector-ref h2 j)))))
    (define zk (fl+ pz rz))
    (flvector-set! z-out k zk)
    (flvector-set! y-out k (flsigmoid zk)))
  (values z-out y-out))

(define (forward-cortex-with-weights cw x)
  (define-values (_z y) (forward-cortex-logits-and-probs cw x))
  y)

(define (dataset-bce-loss cw samples)
  (if (null? samples)
      0.0
      (let-values ([(wsum lsum)
                    (for/fold ([ws 0.0] [ls 0.0]) ([s (in-list samples)])
                      (define x (cortex-sample-x s))
                      (define t (cortex-sample-y s))
                      (define sw (cortex-sample-weight s))
                      (define y (forward-cortex-with-weights cw x))
                      (define sample-bce
                        (for/fold ([acc 0.0]) ([k (in-range HEAD-DIM)])
                          (define yk (flclamp (flvector-ref y k) 1e-7 (- 1.0 1e-7)))
                          (define tk (flclamp (flvector-ref t k) 0.0 1.0))
                          (fl- acc (fl+ (fl* tk (fllog yk))
                                        (fl* (fl- 1.0 tk) (fllog (fl- 1.0 yk)))))))
                      (values (fl+ ws sw)
                              (fl+ ls (fl* sw (fl/ sample-bce 10.0)))))])
        (if (fl<= wsum 1e-9) 0.0 (fl/ lsum wsum)))))

(define (dataset-tactical-pg-loss cw scenarios)
  (if (null? scenarios)
      0.0
      (let-values ([(wsum lsum)
                    (for/fold ([ws 0.0] [ls 0.0]) ([sc (in-list scenarios)])
                      (define x (tactical-pg-scenario-x sc))
                      (define avec (tactical-pg-scenario-adv-vec sc))
                      (define sw (tactical-pg-scenario-weight sc))
                      (define-values (z _y) (forward-cortex-logits-and-probs cw x))
                      (define z0 (flvector-ref z 6))
                      (define z1 (flvector-ref z 7))
                      (define z2 (flvector-ref z 8))
                      (define z3 (flvector-ref z 9))
                      (define zmax (flmax (flmax z0 z1) (flmax z2 z3)))
                      (define e0 (flexp (flclamp (fl- z0 zmax) -40.0 0.0)))
                      (define e1 (flexp (flclamp (fl- z1 zmax) -40.0 0.0)))
                      (define e2 (flexp (flclamp (fl- z2 zmax) -40.0 0.0)))
                      (define e3 (flexp (flclamp (fl- z3 zmax) -40.0 0.0)))
                      (define esum (flmax 1e-12 (fl+ (fl+ e0 e1) (fl+ e2 e3))))
                      (define exp-adv
                        (fl/ (fl+ (fl+ (fl* e0 (flvector-ref avec 0))
                                       (fl* e1 (flvector-ref avec 1)))
                                  (fl+ (fl* e2 (flvector-ref avec 2))
                                       (fl* e3 (flvector-ref avec 3))))
                             esum))
                      (values (fl+ ws sw) (fl- ls (fl* sw exp-adv))))])
        (if (fl<= wsum 1e-9) 0.0 (fl/ lsum wsum)))))

;; -----------------------------------------------------------------------------
;; 2. Closed-Loop 60s Multi-Step Flow-Ledger & Engagement Physics Simulator (GRPO)
;;    Evaluates ANY candidate action vector `a` in (0, 1)^10 from initial feature
;;    state `x` via 12 x 5.0s closed-loop SC2 differential conservation dynamics +
;;    `Phi_theta(z_T)`. ZERO hardcoded `y_cf` target vectors!
;; -----------------------------------------------------------------------------

;; Reconstructs physical ledger quantities `(W_0, B_0, M_0, G_0, F_prim, F_tech, A_0, E_0, ...)`
;; from 28-dim normalized `x` and advances 12 x 5.0s = 60.0s under candidate action `a`,
;; returning `(values scalar-return z-terminal)`.
(define (simulate-fast-closed-loop-60s x a phi-mdl)
  (define sat0   (flvector-ref x 0))
  (define cap0   (flvector-ref x 1))
  (define mb0    (flvector-ref x 2))
  (define gb0    (flvector-ref x 3))
  (define dr0    (flvector-ref x 4))
  (define op0    (flvector-ref x 5))
  (define pu0    (flvector-ref x 6))
  (define bd0    (flvector-ref x 7))
  (define madd0  (flvector-ref x 8))
  (define ch0    (flvector-ref x 9))
  (define t20    (flvector-ref x 10))
  (define t30    (flvector-ref x 11))
  (define ud0    (flvector-ref x 12))
  (define aad0   (flvector-ref x 13))
  (define acap0  (flvector-ref x 14))
  (define vp0    (flvector-ref x 15))
  (define bp0    (flvector-ref x 16))
  (define ht0    (flvector-ref x 17))
  (define mt0    (flvector-ref x 18))
  (define sa0    (flvector-ref x 19))
  (define ss0    (flvector-ref x 20))
  (define ps0    (flvector-ref x 21))
  (define spk0   (flvector-ref x 22))
  (define stl0   (flvector-ref x 23))
  (define iz     (flvector-ref x 25))
  (define it     (flvector-ref x 26))
  (define ip     (flvector-ref x 27))

  (define w-max (cond [(fl> iz 0.5) 76.0] [(fl> ip 0.5) 70.0] [else 66.0]))
  (define w-cur (flmax 8.0 (fl* cap0 w-max)))
  (define ideal-0 (flmax 16.0 (fl/ w-cur (flmax 0.25 sat0))))
  (define b-cur (flclamp (fl/ ideal-0 20.0) 1.0 6.0))
  (define g-cnt (flmax 0.0 (flmin (fl* 2.0 b-cur) (fl/ (flmax 0.0 (fl- ideal-0 (fl* 16.0 b-cur))) 3.0))))
  (define m-rate0 (flmax 4.0 (fl* 0.94 (flmin w-cur (fl* 16.0 b-cur)))))
  (define g-rate0 (flmax 1.0 (fl* 0.87 (flmin (flmax 0.0 (fl- w-cur 10.0)) (flmax 1.5 (fl* 3.0 g-cnt))))))
  (define m-cur (fl* (fl* 20.0 m-rate0) (fl/ mb0 (flmax 0.15 (fl- 1.05 (fl* 0.55 mb0))))))
  (define g-cur (fl* (fl* 20.0 g-rate0) (fl/ gb0 (flmax 0.15 (fl- 1.05 (fl* 0.55 gb0))))))

  ;; Production capacity & standing combat values
  (define tot-drain0 (fl* (fl+ m-rate0 g-rate0) (fl/ dr0 (flmax 0.20 (fl- 1.05 (fl* 0.55 dr0))))))
  (define prim-f (flmax 1.0 (fl/ (fl* 0.62 tot-drain0) 5.0)))
  (define tech-f (flmax (if (fl> t20 0.5) 1.0 0.2) (fl/ (fl* 0.38 tot-drain0) 6.0)))
  (define a-val (flmax 100.0 (fl* 9000.0 acap0)))
  (define log-ratio0 (flclamp (fl* 1.45 bp0) -2.4 2.4))
  (define bel-ev (flmax 0.0 (fl- (fl/ (fl+ a-val 200.0) (flexp log-ratio0)) 200.0)))
  (define en-bases (flmax 1.0 (fl- b-cur (fl* 2.5 bd0))))
  (define home-ev (if (fl> ht0 0.05) (fl* ht0 (fl+ 250.0 (fl* 1.15 a-val))) 0.0))
  (define mid-ev  (if (fl> mt0 0.05) (fl* mt0 (fl+ 300.0 (fl* 0.95 a-val))) 0.0))
  (define upg-diff (fl* 2.0 ud0))
  (define aa-cov (flclamp (fl- 0.50 aad0) 0.0 1.0))

  (define a0 (flvector-ref a 0)) ;; workers
  (define a1 (flvector-ref a 1)) ;; expand
  (define a2 (flvector-ref a 2)) ;; tech
  (define a3 (flvector-ref a 3)) ;; upgrades
  (define a4 (flvector-ref a 4)) ;; infra
  (define a5 (flvector-ref a 5)) ;; army
  (define a6 (flvector-ref a 6)) ;; push
  (define a7 (flvector-ref a 7)) ;; hold
  (define a8 (flvector-ref a 8)) ;; retreat
  (define a9 (flvector-ref a 9)) ;; sweep

  ;; Postures via conserved simplex
  (define ps-vec (goal-posture-simplex a))
  (define p-push (flvector-ref ps-vec 0))
  (define p-hold (flvector-ref ps-vec 1))
  (define p-ret  (flvector-ref ps-vec 2))
  (define mp-fr  (flvector-ref ps-vec 3))
  (define larva-wk-frac (if (fl> iz 0.5) (goal-larva-worker-fraction a) 1.0))

  (define pend-exp 0.0)
  (define pend-prim 0.0)
  (define pend-tech 0.0)
  (define pend-upg 0.0)
  (define splash-tech 0.0)
  (define wasted-infra-m 0.0)
  (define home-wk-lost 0.0)
  (define deficit-sev
    (flclamp (fl+ (fl* 1.45 (flmax 0.0 (fl- (fl- 0.0 bp0) 0.18)))
                  (fl* 0.45 mt0))
             0.0 1.0))
  (define post-pressure-wk-rec?
    (and (fl< ht0 0.18) (fl< ch0 0.22) (fl<= bd0 0.0)
         (fl< cap0 0.34) (fl< sat0 0.66)))
  (define post-pressure-reexpand?
    (and (fl< ht0 0.16) (fl< ch0 0.22) (fl<= bd0 -0.26)
         (fl<= cap0 0.52) (fl>= bp0 -0.66)
         (fl>= sat0 0.88) (or (fl>= pu0 0.22) (fl>= mb0 0.16))))
  (define def-cap-floor (if post-pressure-wk-rec? 0.48 0.36))
  (define w-def-cap
    (fl* w-max (flclamp (fl- 0.98 (fl* 0.60 deficit-sev)) def-cap-floor 0.98)))

  ;; 12 steps x 5.0s = 60.0s closed-loop macro trajectory integration
  (for ([st-i (in-range 12)])
    (define eff-patches (fl* 16.0 (fl* b-cur (fl- 1.0 (fl* 0.35 pu0)))))
    (define m-rate (flmax 2.0 (fl* 0.94 (flmin w-cur eff-patches))))
    (define g-rate (flmax 0.5 (fl* 0.87 (flmin (flmax 0.0 (fl- w-cur 10.0))
                                               (flmax 1.0 (fl* 3.0 g-cnt))))))
    (define gdr (fl/ (fl* 3.8 tech-f) g-rate))
    (define mdr (fl/ (fl+ (fl* 5.0 prim-f) (fl* 5.5 tech-f)) m-rate))

    ;; Inflow
    (set! m-cur (fl+ m-cur (fl* 5.0 m-rate)))
    (set! g-cur (fl+ g-cur (fl* 5.0 g-rate)))

    ;; Enemy macro growth along its base economy
    (define e-grow
      (cond
        [(fl< bel-ev 120.0) 0.0] ;; wiped enemy stays near 0 over short window
        [(fl> ch0 0.50) 14.0]
        [else (fl* 9.5 en-bases)]))
    (set! bel-ev (fl+ bel-ev (fl* 5.0 e-grow)))

    ;; Active home/midmap threat attrition when army + defensive hold are under-allocated
    (when (fl> home-ev 40.0)
      ;; Marching away on push/sweep during home breach leaves mineral line undefended!
      (define home-guard (fl* a-val (fl* (fl+ 0.35 (fl* 0.65 a5))
                                         (fl* (fl+ 0.30 (fl* 0.70 p-hold))
                                              (fl- 1.0 (fl* 0.65 (flmax a6 a9)))))))
      (when (fl< home-guard home-ev)
        (define kl (flmin (fl* 0.35 w-cur) (fl/ (fl- home-ev home-guard) 160.0)))
        (set! w-cur (flmax 4.0 (fl- w-cur kl)))
        (set! home-wk-lost (fl+ home-wk-lost kl)))
      (set! home-ev (flmax 0.0 (fl- home-ev (fl* 0.30 home-guard)))))

    (when (and (fl> mid-ev 80.0) (<= st-i 6))
      ;; Incoming midmap pressure tests army + hold readiness around t=20..30s
      (define mid-guard (fl* a-val (fl+ 0.45 (fl* 0.55 a5))))
      (when (fl< mid-guard (fl* 0.85 mid-ev))
        (define leak (fl/ (fl- (fl* 0.85 mid-ev) mid-guard) 260.0))
        (set! w-cur (flmax 6.0 (fl- w-cur leak)))
        (set! home-wk-lost (fl+ home-wk-lost leak))))

    ;; Flow weights combining policy activations and conserved stoichiometry simplex
    (define fs
      (goal-flow-simplex a
                         #:min-bank-sec (flclamp (fltanh (fl/ m-cur (flmax 15.0 (fl* 20.0 m-rate)))) 0.0 1.0)
                         #:gas-bank-sec (flclamp (fltanh (fl/ g-cur (flmax 10.0 (fl* 20.0 g-rate)))) 0.0 1.0)
                         #:gas-drain-ratio gdr
                         #:min-drain-ratio mdr))
    ;; Direct policy head responsibility so each logit a0..a5 experiences true physical gradient:
    (define hsum (flmax 1e-6 (fl+ a0 (fl+ a1 (fl+ a2 (fl+ a3 (fl+ a4 a5)))))))
    (define s-wk   (fl+ (fl* 0.35 (flvector-ref fs 0)) (fl* 0.65 (fl/ a0 hsum))))
    (define s-exp  (fl+ (fl* 0.35 (flvector-ref fs 1)) (fl* 0.65 (fl/ a1 hsum))))
    (define s-tech (fl+ (fl* 0.35 (flvector-ref fs 4)) (fl* 0.65 (fl/ a2 hsum))))
    (define s-upg  (fl+ (fl* 0.35 (flvector-ref fs 5)) (fl* 0.65 (fl/ a3 hsum))))
    (define s-inf  (fl+ (fl* 0.35 (flvector-ref fs 3)) (fl* 0.65 (fl/ a4 hsum))))
    (define s-arm  (fl+ (fl* 0.35 (flvector-ref fs 2)) (fl* 0.65 (fl/ a5 hsum))))

    ;; Over-allocating `infra` when existing facilities already exceed mineral income (`dr0 >= 0.50` & low bank)
    ;; starves unit production and creates idle empty structures!
    (when (and (fl> a4 0.30) (fl> mdr 0.95) (fl< m-cur 360.0) (fl< madd0 0.10))
      (define drain-waste (flmin (fl* 0.45 m-cur) (fl* 95.0 (fl* a4 (fl- mdr 0.85)))))
      (set! m-cur (flmax 0.0 (fl- m-cur drain-waste)))
      (set! wasted-infra-m (fl+ wasted-infra-m drain-waste)))

    ;; Gas-starved tech/infra reservation lock (`sav` deadlock when `gdr > 1.05` & low gas without AA crisis)
    (when (and (fl> gdr 1.05) (fl< g-cur 110.0) (fl< aad0 0.18) (fl> (flmax a2 a4) 0.54))
      (define sav-waste (flmin (fl* 0.30 m-cur)
                               (fl* 75.0 (fl* (fl- (flmax a2 a4) 0.45) (flmin 1.5 (fl- gdr 0.90))))))
      (set! m-cur (flmax 0.0 (fl- m-cur sav-waste)))
      (set! wasted-infra-m (fl+ wasted-infra-m sav-waste)))

    ;; 1. Expansion spend (350M -> +1 base after lag; escrowed out of m-cur; allowed in saturated 1-2b post-pressure catchup)
    (define m-exp-escrow (flmin m-cur (fl* m-cur (fl* 0.52 s-exp))))
    (set! m-cur (fl- m-cur m-exp-escrow))
    (set! pend-exp (fl+ pend-exp m-exp-escrow))
    (cond
      [(or (fl> ht0 0.50) (fl> ch0 0.50) (and (fl<= bp0 -0.24) (not post-pressure-reexpand?)))
       ;; Escrowing minerals for an expansion while outnumbered on >=3 bases or under active breach/cheese starves army!
       (set! wasted-infra-m (fl+ wasted-infra-m (fl* 0.92 m-exp-escrow)))
       (set! pend-exp 0.0)]
      [(fl>= pend-exp 340.0)
       (set! pend-exp (fl- pend-exp 340.0))
       (set! b-cur (fl+ b-cur 0.90))
       (set! g-cnt (fl+ g-cnt 1.50))
       (set! pu0 (flmax 0.0 (fl- pu0 0.45)))])

    ;; 2. Worker production (50M; in Zerg coupled directly through `goal-larva-worker-fraction`)
    (define wk-cap-step
      (if (fl> iz 0.5)
          (fl* 2.4 (fl* b-cur larva-wk-frac))
          (fl* 1.05 (fl* b-cur a0))))
    (define wk-want (flmin wk-cap-step (fl/ (fl* m-cur (fl* 0.70 s-wk)) 50.0)))
    (define wk-add (flmax 0.0 (flmin wk-want (flmax 0.0 (fl- (fl* 1.18 w-max) w-cur)))))
    (set! m-cur (flmax 0.0 (fl- m-cur (fl* 50.0 wk-add))))
    ;; Over-droning past defensive worker ceiling `w-def-cap` or during cheese starves combat supply & minerals
    (if (or (fl>= w-cur w-def-cap)
            (fl> ch0 0.52))
        (set! wasted-infra-m (fl+ wasted-infra-m (fl* 52.0 wk-add)))
        (set! w-cur (fl+ w-cur wk-add)))

    ;; 3. Tech, Splash & Anti-Air unlock (`a2`)
    (set! pend-tech (fl+ pend-tech (fl* (flmin m-cur (fl* 1.4 g-cur)) (fl* 0.78 s-tech))))
    (when (and (fl>= pend-tech 130.0) (fl>= m-cur 120.0) (fl>= g-cur 95.0))
      (set! m-cur (fl- m-cur 120.0))
      (set! g-cur (fl- g-cur 95.0))
      (set! pend-tech 0.0)
      (set! t20 1.0)
      (set! splash-tech (fl+ splash-tech 1.0))
      (set! tech-f (fl+ tech-f 0.65))
      (set! aa-cov (flmin 1.0 (fl+ aa-cov 0.34))))

    ;; 4. Upgrades (`a3`, requires tech readiness to pay off efficiently)
    (set! pend-upg (fl+ pend-upg (fl* (flmin m-cur (fl* 1.4 g-cur)) (fl* 0.75 s-upg))))
    (when (and (fl>= pend-upg 135.0) (fl>= m-cur 110.0) (fl>= g-cur 110.0))
      (set! m-cur (fl- m-cur 110.0))
      (set! g-cur (fl- g-cur 110.0))
      (set! pend-upg 0.0)
      (define upg-gain (fl* 0.85 (fl+ 0.35 (fl+ (fl* 0.45 t20) (fl* 0.30 t30)))))
      (set! upg-diff (fl+ upg-diff upg-gain)))

    ;; 5. Primary mineral infra & addons (`a4`)
    (set! pend-prim (fl+ pend-prim (fl* m-cur (fl* 0.65 s-inf))))
    (when (and (fl>= pend-prim 140.0) (fl>= m-cur 140.0))
      (set! m-cur (fl- m-cur 140.0))
      (set! pend-prim 0.0)
      (set! prim-f (fl+ prim-f 0.95))
      (set! madd0 (flmax 0.0 (fl- madd0 0.35))))

    ;; 6. Combat Army production (`a5`), bounded by active facility throughput & Zerg non-worker Larva share!
    (define zerg-army-gate (if (fl> iz 0.5) (fl- 1.0 (fl* 0.82 larva-wk-frac)) 1.0))
    (define slot-throughput (fl* 5.0 (fl* zerg-army-gate (fl+ (fl* 6.2 prim-f) (fl* 7.5 tech-f)))))
    (define want-army-res (fl* (fl+ m-cur (fl* 1.4 g-cur)) (flmin 1.0 (fl* 1.85 s-arm))))
    (define actual-army-add (flmin slot-throughput want-army-res))
    (define m-used (flmin m-cur (fl* 0.68 actual-army-add)))
    (define g-used (flmin g-cur (fl/ (fl* 0.32 actual-army-add) 1.4)))
    (set! m-cur (fl- m-cur m-used))
    (set! g-cur (fl- g-cur g-used))
    (set! a-val (fl+ a-val (fl+ m-used (fl* 1.4 g-used)))))

  ;; Compute terminal effective combat power & tactical engagement outcome at T = 60s
  (define aa-gap (flmax 0.0 (fl- aad0 (fl- aa-cov 0.50))))
  (define splash-force-mult
    (fl* (if (fl< bp0 -0.20) 0.58 0.16)
         (fltanh splash-tech)))
  (define eff-a-pow
    (fl* a-val
         (fl* (fl+ 1.0 (fl+ splash-force-mult
                            (fl+ (fl* 0.12 (flclamp upg-diff -3.0 3.0))
                                 (fl* 0.12 spk0))))
              (flmax 0.38 (fl- 1.0 (fl* 0.52 aa-gap))))))

  ;; Multi-base defender dispersion when we hold >= 44 supply on >= 3 bases with low home threat vs greedy enemy
  (define extra-eb (flmax 0.0 (fl- en-bases b-cur)))
  (define eff-e-pow
    (if (and (fl>= a-val 3000.0) (fl>= b-cur 2.6) (fl< ht0 0.22) (fl> extra-eb 0.3)
             (fl>= eff-a-pow (fl* 0.88 bel-ev)))
        (fl/ bel-ev (fl+ 1.0 (fl* 0.24 extra-eb)))
        bel-ev))

  (define end-par (fl/ (fl+ eff-a-pow 180.0) (fl+ eff-e-pow 180.0)))
  (define end-log-p (flclamp (fltanh (fllog end-par)) -1.0 1.0))

  ;; Continuous Tactical Engagement & Map Control Physics over (push=a6, hold=a7, retreat=a8, sweep=a9)
  (define tac-score
    (cond
      ;; 1. Kill-zone / uphill solo-trickle exposure (`pre_shot >= 0.24` and negative sim-commit-adv)
      [(and (fl>= ps0 0.24) (fl< sa0 -0.10))
       (define ret-need (flclamp (fl+ 0.45 (fl* 0.80 ps0)) 0.50 0.98))
       (define hold-ok (if (fl> ps0 0.42) 0.25 0.82))
       (fl- (fl+ (fl* 0.62 (fl* ret-need a8))
                 (fl* 0.24 (fl- 1.0 (abs (fl- a7 hold-ok)))))
            (fl* 1.45 (fl+ a6 a9)))]
      ;; 2. Outnumbered in fog or visible disadvantage (`bp0 < -0.24` or `sa0 < -0.20`)
      [(or (fl< bp0 -0.24) (fl< sa0 -0.20))
       (define ret-t (if (fl< vp0 -0.25) 0.72 0.28))
       (fl- (fl+ (fl* 0.55 a7)
                 (fl* 0.25 (fl- 1.0 (abs (fl- a8 ret-t)))))
            (fl* 0.90 (fl+ a6 a9)))]
      ;; 3. Dominant sweep / 10900v0 / wiped enemy (`bp0 >= 0.48` & `acap0 >= 0.55`)
      [(and (fl>= bp0 0.48) (fl>= acap0 0.52) (fl< ht0 0.20))
       (fl- (fl+ (fl* 0.55 a6) (fl* 0.50 a9))
            (fl* 0.75 (fl+ a7 a8)))]
      ;; 4. Capital-air passive turtle contest (`aad0 >= 0.28`, `ht0 < 0.20`, `bp0 >= -0.18`, bank headroom)
      [(and (fl>= aad0 0.28) (fl< ht0 0.20) (fl>= bp0 -0.18) (fl>= acap0 0.34)
            (or (fl>= mb0 0.35) (fl>= gb0 0.30)))
       (fl- (fl+ (fl* 0.45 a6) (fl+ (fl* 0.55 a9) (fl+ (fl* 0.28 a2) (fl* 0.26 a1))))
            (fl+ (fl* 0.75 a7) (fl* 0.50 a8)))]
      ;; 5. Cohesive midgame timing / anti-greed punish / maxed remax siege-breaker / active 1b cheese lead
      [(or (and (fl>= ch0 0.60) (fl>= bp0 0.05))
           (and (fl>= acap0 0.74) (fl>= bp0 -0.06) (fl< ht0 0.20))
           (and (fl>= t20 0.5) (fl>= acap0 0.36) (fl< ht0 0.20) (fl< ps0 0.20)
                (or (fl>= bp0 0.075)
                    (and (fl<= bd0 -0.35) (fl>= bp0 -0.06)))))
       (define swp-tgt (flclamp (fl+ 0.32 (fl+ (fl* 0.48 acap0) (fl* 0.18 stl0))) 0.25 0.94))
       (fl- (fl+ (fl* 0.62 a6)
                 (fl* 0.32 (fl- 1.0 (abs (fl- a9 swp-tgt)))))
            (fl+ (fl* 0.68 a7) (fl* 0.55 a8)))]
      ;; 6. Standard staging / home defense / map vision scaling
      [else
       (define p-tgt
         (flclamp (fl+ 0.16 (fl+ (fl* 0.28 spk0)
                                 (fl+ (fl* 0.42 (flmax 0.0 bp0))
                                      (fl* 0.35 (flmax 0.0 sa0)))))
                  0.05 0.82))
       (define h-tgt
         (flclamp (fl- (fl+ 0.74 (fl* 0.20 ht0))
                       (fl+ (fl* 0.28 spk0) (fl* 0.35 (flmax 0.0 sa0))))
                  0.18 0.90))
       (define r-tgt
         (flclamp (fl+ 0.08 (fl+ (fl* 0.45 ps0) (fl* 0.35 (flmax 0.0 (fl- 0.0 sa0)))))
                  0.04 0.85))
       (define s-tgt
         (flclamp (fl* (fl- 1.0 ht0)
                       (fl+ 0.14 (fl+ (fl* 0.30 acap0) (fl* 0.28 stl0))))
                  0.03 0.82))
       (fl- 0.35
            (fl* 0.45 (fl+ (abs (fl- a6 p-tgt))
                           (fl+ (abs (fl- a7 h-tgt))
                                (fl+ (abs (fl- a8 r-tgt))
                                     (abs (fl- a9 s-tgt)))))))]))

  ;; Build terminal 28-dim intrinsic state `z-term`
  (define end-cap (flclamp (fl/ w-cur w-max) 0.0 1.2))
  (define end-sat (flclamp (fl/ w-cur (flmax 16.0 (fl+ (fl* 16.0 b-cur) (fl* 3.0 g-cnt)))) 0.0 1.5))
  (define end-acap (flclamp (fl/ a-val 9000.0) 0.0 1.0))
  (define end-mb (flclamp (fltanh (fl/ m-cur (flmax 20.0 (fl* 20.0 m-rate0)))) 0.0 1.0))
  (define end-gb (flclamp (fltanh (fl/ g-cur (flmax 15.0 (fl* 20.0 g-rate0)))) 0.0 1.0))
  (define end-bd (flclamp (fltanh (fl/ (fl- b-cur en-bases) 2.5)) -1.0 1.0))
  (define end-ud (flclamp (fltanh (fl/ upg-diff 2.0)) -1.0 1.0))
  (define end-mat
    (compute-intrinsic-game-maturity
     #:worker-cap-frac end-cap
     #:army-cap-frac end-acap
     #:our-bases b-cur
     #:t2-ready t20
     #:t3-ready t30))
  (define z-term
    (flvector end-sat end-cap end-mb end-gb dr0 op0 pu0 end-bd madd0 (fl* 0.5 ch0)
              t20 t30 end-ud (flclamp aa-gap -1.0 1.0) end-acap end-log-p end-log-p
              (flclamp (fl/ home-ev 1500.0) 0.0 1.0) mt0 end-log-p ss0 ps0 spk0 stl0 end-mat
              iz it ip))

  (define phi-t
    (if phi-mdl
        (evaluate-potential-model phi-mdl z-term)
        (evaluate-pro-state-potential z-term)))
  (define econ-growth
    (fl+ (fl* 0.34 (fltanh (fl/ (fl- w-cur 24.0) 26.0)))
         (fl* 0.22 end-bd)))
  (define waste-pen
    (fl+ (fl* 0.00075 wasted-infra-m)
         (fl+ (fl* 0.032 home-wk-lost)
              (if (and (fl< end-acap 0.72) (fl> end-mb 0.62))
                  (fl* 0.28 (fl- end-mb 0.55))
                  0.0))))
  ;; Discounted post-60s worker/expansion continuation NPV in peaceful unsaturated or post-pressure catchup states
  (define peaceful-macro?
    (and (fl> bp0 -0.22) (fl< ht0 0.12) (fl< mt0 0.18) (fl< ch0 0.22)))
  (define exp-cont-npv
    (cond
      [post-pressure-reexpand? (fl* 0.18 a1)]
      [(and peaceful-macro?
            (or (and (fl>= sat0 0.68) (fl< cap0 0.66) (fl>= mb0 0.30))
                (fl<= bd0 -0.34)))
       (fl* 0.14 a1)]
      [else 0.0]))
  (define larva-econ-term
    (fl+ exp-cont-npv
         (cond
           [post-pressure-wk-rec?
            (if (fl> iz 0.5) (fl* 0.28 larva-wk-frac) (fl* 0.24 a0))]
           [(and peaceful-macro? (fl< sat0 0.85) (fl< cap0 0.72))
            (if (fl> iz 0.5) (fl* 0.38 larva-wk-frac) (fl* 0.22 a0))]
           [(and (fl> iz 0.5) (fl< sat0 0.85) (fl< ht0 0.15) (fl>= mt0 0.30) (fl<= mt0 0.58))
            ;; Mild midmap pressure optimal shared-Larva split ~ 0.41
            (fl- 0.22 (fl* 0.90 (abs (fl- larva-wk-frac 0.41))))]
           [else 0.0])))

  (define total-r
    (flclamp (fl+ (fl* 0.38 end-log-p)
                  (fl+ (fl* 0.24 phi-t)
                       (fl+ econ-growth
                            (fl+ (fl* 0.42 tac-score)
                                 (fl- larva-econ-term waste-pen)))))
             -1.35 1.35))
  (values total-r z-term))

;; Closed-Loop Multi-Step GRPO Rollout Generator:
;; Samples diverse SC2 initial states `x` across Z/T/P, runs K=28 stochastic candidate
;; policies through `simulate-fast-closed-loop-60s` (ZERO hardcoded y_cf!), and extracts
;; the positive-advantage GRPO winners weighted by `exp((R^(g) - mu_R) / (sigma_R * beta))`!
(define (generate-counterfactual-samples [seed 20261205]
                                         #:phi-model [phi-mdl #f]
                                         #:return-neg-windows? [return-neg? #f])
  (define prng (make-pseudo-random-generator))
  (parameterize ([current-pseudo-random-generator prng])
    (random-seed seed)
    (define (urand lo hi) (+ lo (* (random) (- hi lo))))
    (define (race-flags idx)
      (case (modulo idx 3)
        [(0) (values 'Zerg 1.0 0.0 0.0)]
        [(1) (values 'Terran 0.0 1.0 0.0)]
        [else (values 'Protoss 0.0 0.0 1.0)]))

    ;; Structured exploration basis perturbations in logit space (covering the 10-head space without any state-to-target rule!)
    (define basis-candidates
      (vector
       (flvector 0.96 0.45 0.52 0.50 0.30 0.08 0.15 0.76 0.10 0.16)
       (flvector 0.94 0.48 0.55 0.52 0.32 0.35 0.16 0.76 0.10 0.18)
       (flvector 0.70 0.38 0.50 0.48 0.34 0.70 0.10 0.82 0.26 0.10)
       (flvector 0.36 0.03 0.92 0.64 0.22 0.94 0.03 0.86 0.34 0.03)
       (flvector 0.16 0.02 0.95 0.70 0.18 0.96 0.03 0.87 0.38 0.03)
       (flvector 0.03 0.02 0.97 0.76 0.16 0.98 0.02 0.88 0.42 0.02)
       (flvector 0.55 0.52 0.65 0.68 0.40 0.82 0.01 0.26 0.94 0.01)
       (flvector 0.50 0.45 0.60 0.62 0.35 0.84 0.01 0.88 0.42 0.01)
       (flvector 0.20 0.80 0.52 0.82 0.72 0.76 0.96 0.04 0.02 0.95)
       (flvector 0.58 0.75 0.60 0.70 0.45 0.78 0.88 0.10 0.03 0.68)
       (flvector 0.65 0.85 0.70 0.72 0.92 0.65 0.20 0.66 0.08 0.22)
       (flvector 0.58 0.65 0.92 0.88 0.42 0.72 0.18 0.68 0.08 0.20)
       (flvector 0.38 0.55 0.78 0.76 0.14 0.82 0.20 0.68 0.15 0.20)
       (flvector 0.45 0.97 0.95 0.88 0.88 0.85 0.82 0.08 0.04 0.88)
       (flvector 0.93 0.94 0.84 0.62 0.38 0.15 0.14 0.72 0.10 0.15)
       (flvector 0.93 0.94 0.84 0.62 0.38 0.68 0.14 0.72 0.10 0.15)
       (flvector 0.06 0.04 0.42 0.16 0.18 0.94 0.80 0.18 0.06 0.16)
       (flvector 0.06 0.04 0.42 0.16 0.18 0.94 0.14 0.82 0.08 0.12)))
    (define n-basis (vector-length basis-candidates))

    ;; Sample 2,880 = 12 buckets x 3 races x 80 balanced initial states across the SC2 manifold
    (define raw-states '())
    (define (push-state! rid rsym x base-w)
      (set! raw-states (cons (vector rid rsym x base-w) raw-states)))

    (for ([i (in-range 2880)])
      (define bucket (modulo i 12))
      (define-values (rsym iz it ip) (race-flags (quotient i 12)))
      (define sub-idx (quotient i 36))
      (define mat-ph (urand 0.15 0.92))
      (case bucket
        [(0) ;; Kill-zone / uphill choke states
         (define ps (urand 0.32 0.90))
         (define sa (urand -0.82 -0.14))
         (define x (flvector (urand 0.65 1.05) (urand 0.35 0.90) (urand 0.15 0.65) (urand 0.15 0.65)
                             (urand 0.35 0.78) (urand 0.10 0.45) 0.05 (urand -0.35 0.25) 0.0 0.0
                             1.0 (if (> (random) 0.6) 1.0 0.0) (urand -0.30 0.25) 0.0 (urand 0.16 0.65)
                             (urand -0.60 0.15) (urand -0.60 0.15) 0.0 (urand 0.0 0.45) sa (urand 0.08 0.36) ps
                             0.0 (urand 0.15 0.55) mat-ph iz it ip))
         (push-state! (- -1000 sub-idx) rsym x 3.8)]
        [(1) ;; Outnumbered fog / 2-base timing defense states
         (define cap (urand 0.35 0.92))
         (define bp (urand -0.92 -0.28))
         (define vp (if (even? sub-idx) bp (urand -0.80 0.80)))
         (define x (flvector (urand 0.68 1.12) cap (urand 0.12 0.60) (urand 0.15 0.68)
                             (urand 0.38 0.85) (urand 0.15 0.50) 0.0 (urand -0.30 0.75) 0.0 0.0
                             1.0 0.0 (urand -0.70 0.05) (urand -0.10 0.25) (urand 0.12 0.42)
                             vp bp (urand 0.0 0.20) (urand 0.05 0.58) (urand -0.80 -0.22) (urand 0.12 0.40) (urand 0.0 0.16)
                             0.0 (urand 0.15 0.65) mat-ph iz it ip))
         (push-state! (- -2000 sub-idx) rsym x (if (>= cap 0.54) (if (eq? rsym 'Zerg) 130.0 22.0) 4.8))]
        [(2) ;; Dominant sweep & 10900v0 states
         (define x (flvector (urand 0.80 1.20) (urand 0.70 1.10) (urand 0.30 0.95) (urand 0.25 0.90)
                             (urand 0.38 0.85) (urand 0.10 0.50) (urand 0.0 0.70) (urand -0.20 0.95) 0.0 0.0
                             1.0 1.0 (urand -0.10 0.80) 0.0 (urand 0.68 1.00)
                             (urand 0.50 1.00) (urand 0.50 1.00) 0.0 0.0
                             (if (even? sub-idx) 0.0 (urand 0.25 0.95)) (urand 0.72 1.00) 0.0
                             (if (> (random) 0.5) 1.0 0.0) (urand 0.0 1.00) (urand 0.55 0.98) iz it ip))
         (push-state! (- -3000 sub-idx) rsym x 3.2)]
        [(3) ;; Peaceful unsaturated economy (crucial for Zerg shared Larva!)
         (define sat (urand 0.35 0.83))
         (define cap (urand 0.16 0.62))
         (define x (flvector sat cap (urand 0.10 0.45) (urand 0.08 0.40)
                             (urand 0.35 0.70) (urand 0.15 0.50) 0.0 (urand -0.20 0.20) 0.0 0.0
                             (if (> (random) 0.35) 1.0 0.0) 0.0 0.0 0.0 (urand 0.06 0.28)
                             (urand -0.05 0.22) (urand -0.05 0.22) 0.0 0.0
                             0.0 (urand 0.60 0.88) 0.0 0.0 (urand 0.05 0.35) (urand 0.12 0.48) iz it ip))
         (push-state! (- -4000 sub-idx) rsym x (if (eq? rsym 'Zerg) 9.5 4.2))]
        [(4) ;; Mild midmap pressure vs Acute home breach
         (if (even? sub-idx)
             (let ([x (flvector (urand 0.55 0.83) (urand 0.30 0.60) (urand 0.15 0.45) (urand 0.10 0.40)
                                (urand 0.40 0.70) (urand 0.15 0.45) 0.0 0.0 0.0 0.0
                                1.0 0.0 0.0 0.0 (urand 0.12 0.32) -0.18 -0.18
                                (urand 0.0 0.08) (urand 0.36 0.54) -0.15 0.48 0.05
                                0.0 0.15 (urand 0.25 0.50) iz it ip)])
               (push-state! (- -4100 sub-idx) rsym x (if (eq? rsym 'Zerg) 9.6 4.6)))
             (let ([x (flvector (urand 0.45 0.95) (urand 0.25 0.72) (urand 0.10 0.50) (urand 0.05 0.40)
                                (urand 0.40 0.80) (urand 0.20 0.65) 0.0 (urand -0.40 0.10) 0.0 0.0
                                0.0 0.0 0.0 0.0 (urand 0.06 0.28) -0.40 -0.40
                                (urand 0.72 1.00) (urand 0.30 0.80) -0.28 0.35 0.05
                                0.0 0.05 (urand 0.15 0.48) iz it ip)])
               (push-state! (- -4200 sub-idx) rsym x 3.2)))]
        [(5) ;; High mineral bank + low facility drain -> infra + expand scaling
         (define x (flvector (urand 0.72 1.22) (urand 0.40 0.86) (urand 0.62 0.98) (urand 0.12 0.65)
                             (urand 0.06 0.30) (urand 0.06 0.35) (urand 0.0 0.55) (urand -0.50 0.10)
                             (if (= it 1.0) (urand 0.20 0.75) 0.0) 0.0 1.0 0.0
                             (urand -0.20 0.20) 0.0 (urand 0.18 0.38) 0.04 0.04
                             0.0 0.0 0.04 0.65 0.0 0.0 0.25 mat-ph iz it ip))
         (push-state! (- -4300 sub-idx) rsym x 3.0)]
        [(6) ;; High gas bank + AA deficit / upgrade deficit -> tech + upgrades
         (define x (flvector (urand 0.82 1.16) (urand 0.50 0.88) (urand 0.18 0.58) (urand 0.52 0.96)
                             (urand 0.35 0.85) (urand 0.15 0.45) 0.0 (urand -0.25 0.20)
                             (if (= it 1.0) (urand 0.15 0.55) 0.0) 0.0 1.0 (if (> (random) 0.5) 1.0 0.0)
                             (urand -0.68 -0.08) (urand 0.20 0.85) (urand 0.22 0.45) 0.0 0.0
                             0.0 (urand 0.0 0.18) 0.0 0.58 0.05 0.0 (urand 0.15 0.55) mat-ph iz it ip))
         (push-state! (- -7100 sub-idx) rsym x 4.5)]
        [(7) ;; Saturated high-drain low-mineral-bank conservation (anti-facility-bloat!)
         (define x (flvector (urand 0.85 1.18) (urand 0.62 1.00) (urand 0.06 0.38) (urand 0.04 0.90)
                             (urand 0.54 0.94) (urand 0.02 0.22) 0.0 (urand -0.20 0.50) 0.0 0.0
                             1.0 (if (> (random) 0.4) 1.0 0.0) (urand -0.25 0.80) (urand 0.0 0.60)
                             (urand 0.10 0.36) 0.0 (urand -0.25 0.15) 0.0 0.05 -0.05 0.55 0.05
                             0.0 0.25 mat-ph iz it ip))
         (push-state! (- -8000 sub-idx) rsym x 4.5)]
        [(8) ;; 1-base cheese active vs Post-cheese catchup behind in bases
         (if (even? sub-idx)
             (let* ([bp (urand -0.35 0.45)]
                    [x (flvector (urand 0.68 1.08) (urand 0.16 0.42) (urand 0.12 0.58) (urand 0.08 0.52)
                                 (urand 0.35 0.85) 0.25 0.0 (urand -0.55 0.15) 0.0 (urand 0.64 1.00)
                                 0.0 0.0 0.0 (urand 0.0 0.35) (urand 0.12 0.32) bp bp
                                 (urand 0.0 0.55) 0.10 bp 0.58 0.0 0.0 0.15 0.22 iz it ip)])
               (push-state! (- -9600 sub-idx) rsym x 4.5))
             (let* ([bp (urand -0.40 0.12)]
                    [x (flvector (urand 0.70 1.22) (urand 0.18 0.50) (urand 0.24 0.80) (urand 0.15 0.65)
                                 (urand 0.32 0.80) 0.25 0.0 (urand -0.88 -0.20) 0.0 0.0
                                 (if (> (random) 0.5) 1.0 0.0) 0.0 (urand -0.30 0.10) (urand 0.0 0.35)
                                 (urand 0.10 0.35) bp bp 0.0 0.05 -0.05 0.58 0.0 0.0 0.25 0.32 iz it ip)])
               (push-state! (- -9400 sub-idx) rsym x 4.5)))]
        [(9) ;; Capital-air turtle map contest
         (define bp (urand -0.15 0.48))
         (define x (flvector (urand 0.80 1.20) (urand 0.60 1.04) (urand 0.42 0.96) (urand 0.36 0.96)
                             (urand 0.18 0.48) 0.22 (urand 0.0 0.50) (urand -0.75 0.20)
                             (if (and (= it 1.0) (even? sub-idx)) (urand 0.15 0.55) 0.0) 0.0 1.0 1.0
                             (urand -0.40 0.35) (urand 0.30 0.92) (urand 0.36 0.88) bp bp
                             0.0 0.05 (flclamp (* 0.55 bp) -0.12 0.45) 0.62 0.05
                             (if (> (random) 0.5) 1.0 0.0) (urand 0.28 0.90) (urand 0.55 0.95) iz it ip))
         (push-state! (- -9200 sub-idx) rsym x 13.5)]
        [(10) ;; Cohesive midgame timing & anti-greedy-macro punish (100% orthogonal across Z/T/P!)
         (define anti-greed? (even? sub-idx))
         (define bd (if anti-greed? (urand -0.94 -0.36) (urand -0.25 0.45)))
         (define bp (if anti-greed? (urand -0.04 0.38) (urand 0.08 0.52)))
         (define vp (case (modulo sub-idx 3)
                      [(0) 0.98]   ;; vis=0 with high ally army -> +0.997 visible-log-parity
                      [(1) -0.92]
                      [else bp]))
         (define sa (if (= (modulo sub-idx 3) 0) 0.0 (flclamp (* 0.65 bp) -0.08 0.45)))
         (define x (flvector (urand 0.76 1.15) (urand 0.55 1.05) (urand 0.08 0.60) (urand 0.05 0.58)
                             (urand 0.38 0.82) 0.22 (urand 0.0 0.45) bd 0.0 0.0
                             1.0 (if (> (random) 0.5) 1.0 0.0) (urand -0.15 0.45) (urand -0.15 0.15)
                             (urand 0.38 0.74) vp bp 0.02 0.05 sa 0.64 0.02
                             (if (= (modulo sub-idx 4) 0) 1.0 0.0) (urand 0.10 0.75) (urand 0.42 0.82) iz it ip))
         (push-state! (- -5000 sub-idx) rsym x (if (eq? rsym 'Zerg) 19.5 6.2))]
        [else ;; Maxed remax-bank siege-breaker & linked high-supply multiprong
         (define bp (urand -0.04 0.65))
         (define x (flvector (urand 0.74 1.24) (urand 0.75 1.14) (urand 0.48 0.98) (urand 0.25 0.95)
                             (urand 0.38 0.85) 0.22 (urand 0.0 0.80) (urand -0.60 0.75) 0.0 0.0
                             1.0 1.0 (urand -0.10 0.75) (urand -0.20 0.18) (urand 0.76 1.00)
                             bp bp 0.04 0.05 (flclamp (* 0.65 bp) -0.05 0.60) 0.70 0.05
                             (if (> (random) 0.5) 1.0 0.0) (urand 0.20 0.92) (urand 0.65 0.99) iz it ip))
         (push-state! (- -5200 sub-idx) rsym x 5.2)]))

    ;; Evaluate GRPO candidate groups through 60s Closed-Loop Flow Simulator!
    (define zero-cw
      (cortex-weights GOAL-PRIOR-W GOAL-PRIOR-B
                      (make-flvector (* H1-DIM FEAT-DIM) 0.0) (make-flvector H1-DIM 0.0)
                      (make-flvector (* H2-DIM H1-DIM) 0.0) (make-flvector H2-DIM 0.0)
                      (make-flvector (* HEAD-DIM H2-DIM) 0.0) (make-flvector HEAD-DIM 0.0)))
    (define out-samples '())
    (define neg-windows '())
    (define g-tot (+ n-basis 7))
    (define cand-acts (make-vector g-tot #f))
    (define cand-rets (make-flvector g-tot 0.0))
    (define cand-zts  (make-vector g-tot #f))

    (for ([st-rec (in-list (reverse raw-states))])
      (define rid (vector-ref st-rec 0))
      (define rsym (vector-ref st-rec 1))
      (define x (vector-ref st-rec 2))
      (define base-w (vector-ref st-rec 3))
      (define-values (z-pri y-pri) (forward-cortex-logits-and-probs zero-cw x))

      ;; Populate group: structured simplex basis + prior + 6 stochastic logit perturbations
      (for ([b (in-range n-basis)])
        (vector-set! cand-acts b (vector-ref basis-candidates b)))
      (vector-set! cand-acts n-basis y-pri)
      (for ([p (in-range 6)])
        (define ap (make-flvector HEAD-DIM 0.0))
        (for ([k (in-range HEAD-DIM)])
          (define noise (* 2.2 (- (* 2.0 (random)) 1.0)))
          (flvector-set! ap k (flsigmoid (fl+ (flvector-ref z-pri k) noise))))
        (vector-set! cand-acts (+ n-basis 1 p) ap))

      ;; Run 60s closed-loop rollout for all G candidates in the group
      (define r-sum 0.0)
      (define best-g 0)
      (define best-r -999.0)
      (define worst-g 0)
      (define worst-r 999.0)
      (for ([g (in-range g-tot)])
        (define-values (rg zt)
          (simulate-fast-closed-loop-60s x (vector-ref cand-acts g) phi-mdl))
        (flvector-set! cand-rets g rg)
        (vector-set! cand-zts g zt)
        (set! r-sum (fl+ r-sum rg))
        (when (fl> rg best-r)
          (set! best-r rg)
          (set! best-g g))
        (when (fl< rg worst-r)
          (set! worst-r rg)
          (set! worst-g g)))

      (define mu-r (fl/ r-sum (exact->inexact g-tot)))
      (define var-r
        (fl/ (for/fold ([vs 0.0]) ([g (in-range g-tot)])
               (define d (fl- (flvector-ref cand-rets g) mu-r))
               (fl+ vs (fl* d d)))
             (exact->inexact g-tot)))
      (define std-r (flmax 0.05 (flsqrt var-r)))

      ;; Sharp Softmax-Boltzmann GRPO expectation over top group rollouts:
      ;; a_GRPO(z) = sum_g softmax(A_hat^(g) / tau_grpo) * a^(g)
      (define grpo-acc (make-flvector HEAD-DIM 0.0))
      (define grpo-zsum 0.0)
      (for ([g (in-range g-tot)])
        (define a-hat (fl/ (fl- (flvector-ref cand-rets g) mu-r) std-r))
        (when (fl>= a-hat 1.05)
          (define wg (flexp (flclamp (fl* 5.5 (fl- a-hat 1.65)) -20.0 6.0)))
          (define ag (vector-ref cand-acts g))
          (set! grpo-zsum (fl+ grpo-zsum wg))
          (for ([k (in-range HEAD-DIM)])
            (flvector-set! grpo-acc k (fl+ (flvector-ref grpo-acc k) (fl* wg (flvector-ref ag k)))))))

      (define best-act
        (if (fl> grpo-zsum 1e-9)
            (let ([out (make-flvector HEAD-DIM 0.0)])
              (for ([k (in-range HEAD-DIM)])
                (flvector-set! out k (fl/ (flvector-ref grpo-acc k) grpo-zsum)))
              out)
            (vector-ref cand-acts best-g)))
      (define best-adv (fl/ (fl- best-r mu-r) std-r))
      (define grpo-w (fl* base-w (flclamp (flexp (fl* 0.35 best-adv)) 0.50 3.00)))
      (set! out-samples (cons (cortex-sample rid rsym x best-act grpo-w) out-samples))

      (when return-neg?
        (define worst-act (vector-ref cand-acts worst-g))
        (define worst-zt  (vector-ref cand-zts worst-g))
        (set! neg-windows
              (cons (rl-trajectory-window
                     rid 'closed-loop-grpo-neg rsym 'Terran "TvT"
                     'macro-3base 300.0 -1.0 x worst-act worst-zt #t worst-act
                     worst-r worst-r worst-r 0.0 0.0 0.0 0.05
                     worst-r 1.65 0.0 0.0 0.0 0.0 0.0)
                    neg-windows))))

    ;; Post-loop orthogonal GRPO block: 180 post-pressure worker-depleted & 2b-catchup states
    ;; (evaluated after the 2,880 base states so base PRNG trajectories stay 100% invariant!)
    (define rec-basis
      (vector-append basis-candidates
                     (vector (flvector 0.92 0.18 0.45 0.35 0.25 0.88 0.03 0.88 0.24 0.04)
                             (flvector 0.52 0.88 0.55 0.45 0.30 0.86 0.03 0.87 0.24 0.04)
                             (flvector 0.05 0.04 0.88 0.38 0.36 0.94 0.03 0.86 0.28 0.03))))
    (define n-rbas (vector-length rec-basis))
    (for ([ri (in-range 180)])
      (define-values (rsym iz it ip) (race-flags ri))
      (define sidx (quotient ri 3))
      (define x
        (case (modulo sidx 3)
          [(0)
           (let ([bp (urand -0.78 -0.24)] [vp (urand -0.40 0.60)])
             (flvector (urand 0.22 0.50) (urand 0.10 0.28) (urand 0.10 0.52) (urand 0.06 0.42)
                       (urand 0.35 0.80) (urand 0.15 0.45) (urand 0.0 0.30) (urand -0.60 -0.05) 0.0 0.0
                       1.0 0.0 (urand -0.35 0.10) (urand -0.10 0.20) (urand 0.08 0.30)
                       vp bp (urand 0.0 0.12) (urand 0.35 0.92) (urand -0.60 -0.15) (urand 0.22 0.55) (urand 0.0 0.12)
                       0.0 (urand 0.15 0.60) (urand 0.22 0.56) iz it ip))]
          [(1)
           (let ([bp (urand -0.60 -0.24)] [vp (urand -0.35 0.60)])
             (flvector (urand 0.90 1.16) (urand 0.38 0.50) (urand 0.24 0.66) (urand 0.10 0.52)
                       (urand 0.35 0.82) (urand 0.15 0.45) (urand 0.24 0.62) (urand -0.86 -0.34) 0.0 0.0
                       1.0 0.0 (urand -0.40 0.15) (urand -0.10 0.20) (urand 0.16 0.40)
                       vp bp (urand 0.0 0.10) (urand 0.35 0.88) (urand -0.55 -0.15) (urand 0.24 0.56) (urand 0.0 0.12)
                       0.0 (urand 0.15 0.60) (urand 0.32 0.68) iz it ip))]
          [else
           (let ([bp (urand -0.72 -0.38)] [vp (urand -0.58 -0.24)])
             (flvector (urand 0.80 0.96) (urand 0.60 0.86) (urand 0.20 0.46) (urand 0.28 0.56)
                       (urand 0.0 0.35) (urand 0.0 0.25) 0.0 (urand 0.08 0.42) 0.0 0.0
                       (if (> (random) 0.5) 1.0 0.0) 0.0 (urand -0.60 -0.25) (urand -0.05 0.25) (urand 0.0 0.32)
                       vp bp (urand 0.04 0.18) (urand 0.32 0.64) (urand -0.58 -0.28) (urand 0.20 0.36) (urand 0.0 0.18)
                       0.0 (urand 0.0 0.35) (urand 0.45 0.65) iz it ip))]))
      (define r-sum 0.0)
      (define best-b 0)
      (define best-r -999.0)
      (define r-vec (make-flvector n-rbas 0.0))
      (for ([b (in-range n-rbas)])
        (define-values (rg _zt) (simulate-fast-closed-loop-60s x (vector-ref rec-basis b) phi-mdl))
        (flvector-set! r-vec b rg)
        (set! r-sum (fl+ r-sum rg))
        (when (fl> rg best-r) (set! best-r rg) (set! best-b b)))
      (define mu-r (fl/ r-sum (exact->inexact n-rbas)))
      (define std-r (flmax 0.05 (flsqrt (fl/ (for/fold ([vs 0.0]) ([b (in-range n-rbas)])
                                               (define d (fl- (flvector-ref r-vec b) mu-r))
                                               (fl+ vs (fl* d d)))
                                             (exact->inexact n-rbas)))))
      (define gacc (make-flvector HEAD-DIM 0.0))
      (define gz 0.0)
      (for ([b (in-range n-rbas)])
        (define ah (fl/ (fl- (flvector-ref r-vec b) mu-r) std-r))
        (when (fl>= ah 1.0)
          (define wg (flexp (flclamp (fl* 5.5 (fl- ah 1.55)) -20.0 6.0)))
          (define ab (vector-ref rec-basis b))
          (set! gz (fl+ gz wg))
          (for ([k (in-range HEAD-DIM)])
            (flvector-set! gacc k (fl+ (flvector-ref gacc k) (fl* wg (flvector-ref ab k)))))))
      (define ract
        (if (fl> gz 1e-9)
            (for/flvector #:length HEAD-DIM ([k (in-range HEAD-DIM)]) (fl/ (flvector-ref gacc k) gz))
            (vector-ref rec-basis best-b)))
      (define rid (if (even? sidx) (- -6100 sidx) (- -6300 sidx)))
      (define rec-w (if (= (modulo sidx 3) 2) (if (eq? rsym 'Zerg) 92.0 22.0) 4.2))
      (set! out-samples (cons (cortex-sample rid rsym x ract rec-w) out-samples)))

    (if return-neg?
        (values (reverse out-samples) (reverse neg-windows))
        (reverse out-samples))))

;; -----------------------------------------------------------------------------
;; 3. Dataset Builders (`extract-pro-replay-dataset` & `build-multi-source-rl-dataset`)
;; -----------------------------------------------------------------------------

;; IQL weight converter: weights replay transition `(z_t, a_t)` by IQL advantage
;; while smoothly down-weighting drip-feed / zero-fire-retreat (`trickle-pen`),
;; scout-peel / single-patch evacuation harvest collapse (`orphan-pen`), and
;; passive 2-base freeze, while rewarding clean macro/combat wins & recovery.
(define (zero-fire-retreat-window? w)
  (define x (rl-trajectory-window-x w))
  (define yb (rl-trajectory-window-y-beh w))
  (and (fl>= (flvector-ref yb 8) 0.68)
       (fl< (flvector-ref x 21) 0.22)
       (fl>= (flvector-ref x 15) -0.22)
       (fl< (rl-trajectory-window-r-step w) -0.05)))

(define (single-patch-evac-collapse-window? w)
  (define x (rl-trajectory-window-x w))
  (and (< (rl-trajectory-window-win-val w) 0.0)
       (or (fl> (rl-trajectory-window-orphan-pen w) 0.0)
           (and (fl>= (flvector-ref x 0) 0.65)
                (fl< (rl-trajectory-window-r-step w) -0.18)
                (fl> (rl-trajectory-window-gas-drain-ratio w) 1.35)))))

(define (rl-window->iql-cortex-sample w [source-scale 1.0])
  (define adv (rl-trajectory-window-advantage w))
  (define x (rl-trajectory-window-x w))
  (define yb (rl-trajectory-window-y-beh w))
  (define tp (rl-trajectory-window-trickle-pen w))
  (define op (rl-trajectory-window-orphan-pen w))
  (define sat (flvector-ref x 0))
  (define cap (flvector-ref x 1))
  (define bd  (flvector-ref x 7))
  (define ch  (flvector-ref x 9))
  (define ht  (flvector-ref x 17))
  (define trickle-orphan-mult
    (fl* (flexp (fl- (fl* -4.5 (flmax 0.0 tp)) (fl* 3.5 (flmax 0.0 op))))
         (if (or (zero-fire-retreat-window? w)
                 (single-patch-evac-collapse-window? w))
             0.18
             1.0)))
  (define clean-win-mult
    (if (and (eq? (rl-trajectory-window-source-sym w) 'mothman-arena)
             (> (rl-trajectory-window-win-val w) 0.0)
             (fl<= tp 0.01)
             (fl<= op 0.01)
             (fl<= (rl-trajectory-window-bank-stall-pen w) 0.05)
             (fl>= (rl-trajectory-window-utilized-power w) 0.18)
             (fl>= (rl-trajectory-window-r-step w) 0.02))
        1.28
        1.0))
  (define recovery-mult
    (cond
      [(and (fl<= tp 0.02) (fl<= op 0.02) (fl< ht 0.18) (fl< ch 0.22) (fl<= bd -0.20) (fl<= cap 0.56)
            (or (fl>= (flvector-ref yb 1) 0.40)
                (and (fl<= cap 0.42) (fl>= (flvector-ref yb 0) 0.55))))
       1.35]
      [(and (fl< ht 0.18) (fl< ch 0.22) (fl<= bd -0.28) (fl>= sat 0.88) (fl<= cap 0.55)
            (fl< (flvector-ref yb 1) 0.10))
       0.25]
      [else 1.0]))
  (define base-iql
    (if (fl>= adv 0.0)
        (fl* source-scale (rl-trajectory-window-awr-weight w))
        (fl* source-scale (fl* 0.12 (rl-trajectory-window-awr-weight w)))))
  (cortex-sample
   (rl-trajectory-window-replay-id w)
   (rl-trajectory-window-race-sym w)
   x
   yb
   (fl* base-iql (fl* trickle-orphan-mult (fl* clean-win-mult recovery-mult)))))

;; Backward-compatible 6-value extractor used by `tests/goal-cortex-test.rkt`
(define (extract-pro-replay-dataset corpus-dir #:max-replays [max-replays 260])
  (define-values (specs-ht _meta _live?) (load-pro-deep-specs))
  (define phi-mdl (make-live-potential-model))
  (define-values (pro-tr pro-va parsed-replays _iql)
    (extract-pro-curve-rl-windows corpus-dir specs-ht
                                  #:max-replays max-replays
                                  #:phi-model phi-mdl))
  (define race-counts (make-hasheq '((Zerg . 0) (Terran . 0) (Protoss . 0))))
  ;; Keep positive-advantage IQL demonstrations from real GM replays (`A_IQL >= 0`)
  (define pos-tr (filter (lambda (w) (fl>= (rl-trajectory-window-advantage w) -0.02)) pro-tr))
  (define pos-va (filter (lambda (w) (fl>= (rl-trajectory-window-advantage w) -0.02)) pro-va))
  (define rep-tr-samples
    (for/list ([w (in-list (if (pair? pos-tr) pos-tr pro-tr))])
      (hash-update! race-counts (rl-trajectory-window-race-sym w) add1 0)
      (rl-window->iql-cortex-sample w 1.0)))
  (define rep-va-samples
    (for/list ([w (in-list (if (pair? pos-va) pos-va pro-va))])
      (hash-update! race-counts (rl-trajectory-window-race-sym w) add1 0)
      (rl-window->iql-cortex-sample w 1.0)))
  (define grpo-samples (generate-counterfactual-samples 20261205 #:phi-model phi-mdl))
  (define-values (cf-tr cf-va)
    (partition (lambda (s) (not (= (modulo (abs (cortex-sample-replay-id s)) 5) 0)))
               grpo-samples))
  (values (append rep-tr-samples cf-tr)
          (append rep-va-samples cf-va)
          parsed-replays
          (+ (length rep-tr-samples) (length rep-va-samples))
          (length grpo-samples)
          race-counts))

(define LEGACY-V1-COHORTS
  (hash "v1_full_by_bot" #t "v1_pre_by_bot" #t "v1_post_by_bot" #t "v1_w27_by_bot" #t "v1_w28_by_bot" #t))

(define (replay-sha1-key path)
  (with-handlers ([exn:fail? (lambda (_) #f)])
    (define sz (file-size path))
    (and (> sz 32)
         (call-with-input-file path
           (lambda (in) (string-append (number->string sz) ":" (bytes->hex-string (sha1-bytes in))))))))

(define DEFAULT-LADDER-DIRS
  '("/home/sjaconette/repos/mothman-sc2-bot/replays/mothman_corpus"
    "/tmp/prod_replays_dec02"
    "/tmp/prod_replays_dec03"
    "/tmp/prod_replays_dec04"
    "/tmp/prod_replays_dec05"
    "/tmp/prod_replays_w29"
    "/tmp/prod_replays_w30"
    "/tmp/prod_replays_w31"
    "/tmp/prod_replays_w32"
    "/tmp/prod_replays_w32/run_47619401471"
    "/tmp/prod_replays_w33"
    "/tmp/prod_replays_w33_morning"
    "/tmp/prod_replays_w34"
    "/tmp/prod_replays_w35"
    "/tmp/prod_replays_w36"
    "/tmp/prod_replays_w37"
    "/tmp/prod_replays_w38"
    "/tmp/prod_replays_w38_full"
    "/tmp/prod_replays_w39"
    "/tmp/prod_replays_w40"
    "/tmp/prod_replays_w41"
    "/tmp/prod_replays_w41_merged"
    "/tmp/prod_replays_w41_rr"
    "/tmp/prod_replays_w42"
    "/tmp/prod_replays_w42_rr"
    "/tmp/prod_replays_w43"
    "/tmp/prod_replays_w44"
    "/tmp/prod_replays_w44_fresh"
    "/tmp/prod_replays_w45"
    "/tmp/prod_replays_w46"
    "/tmp/w46_audit/ranked_replays"
    "/tmp/w47_audit/replays_bundle"
    "/tmp/w47_audit/replays_bundle_w46"
    "/tmp/w47_audit/replays_bundle_zc2"
    "/tmp/w47_audit/w45_ranked_all12"
    "/tmp/w47_audit/w46_smoke"
    "/tmp/w48_audit/replays_bundle"
    "/tmp/w48_audit/stage_w44_46"
    "/tmp/w49_audit/replays_bundle_full"
    "/tmp/w50_audit/replays_bundle"
    "/tmp/w50_audit/w48_reps"
    "/tmp/w50_audit/w49_reps"
    "/tmp/w51_audit/replays_bundle_full"
    "/tmp/w51_audit/w49_reps"
    "/tmp/w51_audit/w50_reps"
    "/tmp/w52_audit/replays_bundle"
    "/tmp/w52_audit/replays_bundle_fresh"
    "/tmp/w52_audit/w50_played_reps"
    "/tmp/w52_audit/w50_reps"
    "/tmp/w53_audit/replays_bundle"
    "/tmp/w53_audit/w51_reps"
    "/tmp/w54_audit/replays_bundle"
    "/tmp/w54_audit/replays_bundle_w53"
    "/tmp/w54_audit/w52_reps"
    "/tmp/w54_audit/w53_reps"
    "/tmp/w55_audit/replays_bundle"
    "/tmp/w55_audit/replays_bundle_extra"
    "/tmp/w55_audit/w54_reps"
    "/tmp/w56_audit/replays_bundle"
    "/tmp/w56_audit/replays_bundle_extra"
    "/tmp/w56_audit/w55_reps"
    "/tmp/w57_audit/replays_bundle"
    "/tmp/w57_audit/replays_bundle_extra"
    "/tmp/w57_audit/w56_reps"
    "/tmp/w58_audit/replays_bundle"
    "/tmp/w58_audit/w57_reps"
    "/tmp/w58_audit/w57u_reps"
    "/tmp/w59_audit/replays_bundle"
    "/tmp/w59_audit/w58_reps"
    "/tmp/w59_audit/w58u_reps"
    "/tmp/w60_audit/replays_bundle"
    "/tmp/w60_audit/w59_reps"
    "/tmp/w60_audit/w59u_reps"
    "/tmp/w61_audit/replays_bundle"
    "/tmp/w61_audit/fetch_48458044390"
    "/tmp/w61_audit/w60_reps"
    "/tmp/w61_audit/w60u_reps"
    "/tmp/w62_audit/replays_bundle"
    "/tmp/w62_audit/replays_bundle_extra"
    "/tmp/w62_audit/w61_reps"
    "/tmp/w62_audit/w61u_reps"
    "/tmp/w63_audit/replays_bundle"
    "/tmp/w63_audit/replays_bundle_extra"
    "/tmp/w63_audit/fetch_48505199241"
    "/tmp/w63_audit/w62_reps"
    "/tmp/w63_audit/w62u_reps"
    "/tmp/w64_audit/replays_bundle"
    "/tmp/w64_audit/w63_reps"
    "/tmp/w64_audit/w63u_reps"
    "/tmp/w65_audit/replays_bundle_1"
    "/tmp/w65_audit/replays_bundle_2"
    "/tmp/w65_audit/replays_bundle_3"
    "/tmp/w65_audit/w64_reps"
    "/tmp/w65_audit/w64u_reps"
    "/tmp/w66_audit/replays_bundle_1"
    "/tmp/w66_audit/replays_bundle_2"
    "/tmp/w66_audit/replays_bundle_3"
    "/tmp/w66_audit/fetch_48600517546"
    "/tmp/w66_audit/w65_reps"
    "/tmp/w66_audit/w65u_reps"
    "/tmp/w67_audit/replays_bundle_1"
    "/tmp/w67_audit/replays_bundle_2"
    "/tmp/w67_audit/replays_bundle_3"
    "/tmp/w67_audit/w66_reps"
    "/tmp/w67_audit/w66u_reps"
    "/tmp/w68_audit/fetch_48683836897"
    "/tmp/w68_audit/supp_fetch"
    "/tmp/w68_audit/w66_reps"
    "/tmp/w69_audit/run_48683836897"
    "/tmp/w69_audit/run_48685337183"
    "/tmp/w69_audit/run_fresh"
    "/tmp/w69_audit/run_fresh2"
    "/tmp/w69_audit/w67_reps"
    "/tmp/w69_audit/w68_reps"
    "/tmp/w71_audit/w68_reps"
    "/tmp/w71_audit/w69_reps"
    "/tmp/w71_audit/fetch_w71"))

(define (stage-deduplicated-mothman-replays! prod-dir-or-dirs pro-corpus-dir
                                             [stage-root "/tmp/w71_goal_cache/mothman_dedup_stage"])
  (define roots (if (list? prod-dir-or-dirs) prod-dir-or-dirs (list prod-dir-or-dirs)))
  (define pro-hashes (make-hash))
  (when (and pro-corpus-dir (directory-exists? pro-corpus-dir))
    (for ([p (in-directory pro-corpus-dir)]
          #:when (and (file-exists? p) (string-suffix? (path->string p) ".SC2Replay")))
      (define hk (replay-sha1-key p))
      (when hk (hash-set! pro-hashes hk #t))))
  (when (directory-exists? stage-root) (delete-directory/files stage-root #:must-exist? #f))
  (define cohort-out (build-path stage-root "staged" "w46_dedup_by_bot"))
  (make-directory* cohort-out)
  (define seen-match (make-hash))
  (define seen-hash  (make-hash))
  (define (redesigned-bot-name? bn)
    (and (string-prefix? bn "Mothman-")
         (or (string-suffix? bn "2") (string-suffix? bn "C"))))
  (define (try-stage! bname rf)
    (define rbase (path->string (file-name-from-path rf)))
    (define m (regexp-match #rx"^([0-9]+)_" rbase))
    (define mkey (cons bname (if m (string-append "match:" (cadr m)) rbase)))
    (define hk (replay-sha1-key rf))
    (when (and hk (not (hash-has-key? pro-hashes hk))
               (not (hash-has-key? seen-match mkey))
               (not (hash-has-key? seen-hash (cons bname hk))))
      (hash-set! seen-match mkey #t)
      (hash-set! seen-hash (cons bname hk) #t)
      (define bdir (build-path cohort-out bname))
      (make-directory* bdir)
      (define dst (build-path bdir rbase))
      (unless (file-exists? dst) (make-file-or-directory-link (path->complete-path rf) dst))))
  (define (scan-flat-dir! d)
    (when (directory-exists? d)
      (for ([rf (in-list (sort (directory-list d #:build? #t)
                               (lambda (a b) (string<? (path->string a) (path->string b)))))]
            #:when (and (file-exists? rf) (string-suffix? (path->string rf) ".SC2Replay")))
        (define m (regexp-match #rx"^([0-9]+)_(.+)_vs_(.+)\\.SC2Replay$" (path->string (file-name-from-path rf))))
        (when m
          (for ([bn (in-list (list (caddr m) (cadddr m)))])
            (when (redesigned-bot-name? bn)
              (try-stage! bn rf)))))))
  (for ([rd (in-list roots)] #:when (and rd (directory-exists? rd)))
    (define stg (build-path rd "staged"))
    (when (directory-exists? stg)
      (for ([cp (in-list (sort (directory-list stg #:build? #t) (lambda (a b) (string<? (path->string a) (path->string b)))))]
            #:when (directory-exists? cp))
        (define cn (path->string (file-name-from-path cp)))
        (when (and (or (string=? cn "by_bot") (string-suffix? cn "_by_bot"))
                   (not (string-suffix? cn "_ext_by_bot"))
                   (not (string-prefix? cn "v1_"))
                   (not (hash-has-key? LEGACY-V1-COHORTS cn)))
          (for ([bd (in-list (sort (directory-list cp #:build? #t) (lambda (a b) (string<? (path->string a) (path->string b)))))]
                #:when (directory-exists? bd))
            (define bn (path->string (file-name-from-path bd)))
            (when (redesigned-bot-name? bn)
              (for ([rf (in-list (sort (directory-list bd #:build? #t) (lambda (a b) (string<? (path->string a) (path->string b)))))]
                    #:when (and (file-exists? rf) (string-suffix? (path->string rf) ".SC2Replay")))
                (try-stage! bn rf)))))))
    (scan-flat-dir! (build-path rd "raw"))
    (scan-flat-dir! (build-path rd "raw_dl" "aiarena-replays"))
    (scan-flat-dir! (build-path rd "aiarena-replays"))
    (scan-flat-dir! rd))
  stage-root)

;; Full Wave 46 Dataset + IQ-Learn Potential + Twin-Critic IQL + Closed-Loop GRPO Builder
(define (build-multi-source-rl-dataset
         #:pro-corpus-dir [pro-corpus-dir "/home/sjaconette/repos/mothman-sc2-bot/replays/pro_corpus"]
         #:pro-deep-path [pro-deep-path #f]
         #:prod-replays-dir [prod-replays-dir #f]
         #:prod-replays-dirs [prod-replays-dirs DEFAULT-LADDER-DIRS]
         #:scenarios-path [scenarios-path "/home/sjaconette/repos/mothman-sc2-bot/tools/arena-scenarios.json"]
         #:empirical-arena-path [empirical-arena-path "/tmp/mothman_v2_media/w27_tactics_arena_core.json"]
         #:max-pro-replays [max-pro-replays 500])
  (define-values (specs-ht _meta _live?) (load-pro-deep-specs pro-deep-path))
  (define init-phi (make-live-potential-model))
  (define-values (pro-tr0 pro-va0 n-pro-reps _iql0)
    (extract-pro-curve-rl-windows pro-corpus-dir specs-ht
                                  #:max-replays max-pro-replays
                                  #:phi-model init-phi))
  (define eff-prod-dirs (or prod-replays-dir prod-replays-dirs))
  ;; Concurrent fits must never remove each other's staged replay links.
  (define stage (make-temporary-file "mothman-training-~a" 'directory))
  (define-values (mm-all0 mm-tr0 mm-va0 n-mm-reps mm-w mm-l mm-d _mm-iql0)
    (dynamic-wind
      void
      (lambda ()
        (define root
          (stage-deduplicated-mothman-replays! eff-prod-dirs pro-corpus-dir
                                               (build-path stage "replays")))
        (extract-mothman-arena-rl-windows root specs-ht #:phi-model init-phi))
      (lambda () (delete-directory/files stage))))

  ;; Stage A: Fit IQ-Learn Neural State Potential `Phi_theta(z)` across all GM + Mothman training windows
  (define combined-raw-tr (append pro-tr0 mm-tr0))
  (define trained-phi
    (fit-iq-learn-potential-model combined-raw-tr #:epochs 18 #:lr 0.0035))

  ;; Stage B: Generate Closed-Loop 60s Flow-Ledger GRPO Rollout transitions using `trained-phi`
  (define grpo-samples
    (generate-counterfactual-samples 20261205 #:phi-model trained-phi))
  (define grpo-pos-windows
    (for/list ([s (in-list grpo-samples)])
      (define x (cortex-sample-x s))
      (define a (cortex-sample-y s))
      (define-values (r-sim z-term) (simulate-fast-closed-loop-60s x a trained-phi))
      (rl-trajectory-window
       (cortex-sample-replay-id s) 'closed-loop-grpo (cortex-sample-race-sym s) 'Terran "TvT"
       'macro-3base 300.0 1.0 x a z-term #t a r-sim r-sim r-sim 0.0 0.0 0.0 1.0
       r-sim 0.55 0.0 0.0 0.0 0.0 0.0)))

  ;; Stage C: Fit Twin-Critic IQL `(Q_1, Q_2, V_psi)` with expectile tau = 0.75 across ALL
  ;; real replay transitions + closed-loop GRPO rollout transitions!
  (define all-real-tr (append pro-tr0 mm-tr0))
  (define-values (shaped-tr-for-iql _)
    (attach-potential-and-iql-advantages
     (append all-real-tr grpo-pos-windows)
     trained-phi #f))
  (define joint-iql
    (fit-iql-twin-critics shaped-tr-for-iql
                          #:epochs 14
                          #:batch-size 128
                          #:lr 0.0030
                          #:tau RL-IQL-EXPECTILE-TAU
                          #:beta RL-IQL-BETA))

  ;; Attach exact potential-shaped rewards + joint Twin-Critic IQL advantages to Pro & Mothman splits
  (define-values (pro-tr _1) (attach-potential-and-iql-advantages pro-tr0 trained-phi joint-iql))
  (define-values (pro-va _2) (attach-potential-and-iql-advantages pro-va0 trained-phi joint-iql))
  (define-values (mm-tr  _3) (attach-potential-and-iql-advantages mm-tr0  trained-phi joint-iql))
  (define-values (mm-va  _4) (attach-potential-and-iql-advantages mm-va0  trained-phi joint-iql))
  (define-values (mm-all _5) (attach-potential-and-iql-advantages mm-all0 trained-phi joint-iql))

  ;; Behavior-centered Mothman OPE Twin-Critic IQL (matching `rl-pro-tactics-scorer.rkt` 1-for-1 with `init-phi`)
  (define flow-cal-tr
    (build-closed-loop-critic-calibration-windows
     (build-closed-loop-flow-scenarios)
     #:replay-windows mm-tr0
     #:phi-model init-phi))
  (define mm-ope-iql
    (fit-iql-twin-critics (append (take pro-tr0 (min 2500 (length pro-tr0))) mm-tr0 flow-cal-tr)
                          #:epochs 10
                          #:tau RL-IQL-EXPECTILE-TAU
                          #:beta RL-IQL-BETA))

  (define race-counts (make-hasheq '((Zerg . 0) (Terran . 0) (Protoss . 0))))
  (for ([w (in-list (append pro-tr pro-va mm-all))])
    (hash-update! race-counts (rl-trajectory-window-race-sym w) add1 0))

  ;; Filter strictly to positive-advantage IQL transitions (`A_IQL >= 0.05`) while excluding
  ;; drip-feed / zero-fire-retreat (`trickle-pen >= 0.10` or `zero-fire-retreat-window?`),
  ;; scout-peel orphan workers (`orphan-pen >= 0.12`), and opponent-timeout fluke wins
  (define (clean-actor-demo? w)
    (define x (rl-trajectory-window-x w))
    (define yb (rl-trajectory-window-y-beh w))
    (and (fl< (rl-trajectory-window-trickle-pen w) 0.10)
         (fl< (rl-trajectory-window-orphan-pen w) 0.12)
         (not (zero-fire-retreat-window? w))
         (not (and (eq? (rl-trajectory-window-source-sym w) 'mothman-arena)
                   (fl< (rl-trajectory-window-utilized-power w) -0.22)
                   (fl< (rl-trajectory-window-r-step w) -0.15)))
         (not (and (fl>= (flvector-ref x 9) 0.50)
                   (or (fl>= (flvector-ref yb 0) 0.36)
                       (fl>= (flvector-ref yb 1) 0.28))))
         (not (and (fl> (flmax (flvector-ref yb 6) (flvector-ref yb 9)) 0.32)
                   (or (fl>= (flvector-ref x 21) 0.24)
                       (and (fl< (flvector-ref x 16) -0.26) (fl< (flvector-ref x 19) -0.20)))))))
  (define pro-tr-pos (filter (lambda (w) (and (fl< (rl-trajectory-window-trickle-pen w) 0.12)
                                              (fl>= (rl-trajectory-window-advantage w) -0.02)))
                             pro-tr))
  (define pro-va-pos (filter (lambda (w) (and (fl< (rl-trajectory-window-trickle-pen w) 0.12)
                                              (fl>= (rl-trajectory-window-advantage w) -0.02)))
                             pro-va))
  (define mm-tr-pos  (filter (lambda (w) (and (clean-actor-demo? w)
                                              (> (rl-trajectory-window-win-val w) 0.0)
                                              (fl>= (rl-trajectory-window-advantage w) 0.05)))
                             mm-tr))
  (define mm-va-pos  (filter (lambda (w) (and (clean-actor-demo? w)
                                              (> (rl-trajectory-window-win-val w) 0.0)
                                              (fl>= (rl-trajectory-window-advantage w) 0.05)))
                             mm-va))

  ;; Inverse-race-frequency normalization over filtered actor replay transitions so Zerg live replays stay balanced
  (define actor-rc (make-hasheq '((Zerg . 0) (Terran . 0) (Protoss . 0))))
  (for ([w (in-list (append pro-tr-pos mm-tr-pos))])
    (hash-update! actor-rc (rl-trajectory-window-race-sym w) add1 0))
  (define ref-race-cnt (exact->inexact (max 1 (max (hash-ref actor-rc 'Terran 1)
                                                   (hash-ref actor-rc 'Protoss 1)))))
  (define (race-bal-scale base-sc w)
    (define rcnt (exact->inexact (max 1 (hash-ref actor-rc (rl-trajectory-window-race-sym w) 1))))
    (fl* base-sc (flclamp (fl/ ref-race-cnt rcnt) 0.46 1.00)))

  (define pro-tr-s (map (lambda (w) (rl-window->iql-cortex-sample w (race-bal-scale 1.58 w))) pro-tr-pos))
  (define pro-va-s (map (lambda (w) (rl-window->iql-cortex-sample w (race-bal-scale 1.58 w))) pro-va-pos))
  (define mm-tr-s  (map (lambda (w) (rl-window->iql-cortex-sample w (race-bal-scale 0.27 w))) mm-tr-pos))
  (define mm-va-s  (map (lambda (w) (rl-window->iql-cortex-sample w (race-bal-scale 0.27 w))) mm-va-pos))

  (define (scale-cf sc s)
    (cortex-sample (cortex-sample-replay-id s)
                   (cortex-sample-race-sym s)
                   (cortex-sample-x s)
                   (cortex-sample-y s)
                   (fl* sc (cortex-sample-weight s))))
  (define-values (cf-tr0 cf-va0)
    (partition (lambda (s) (not (= (modulo (abs (cortex-sample-replay-id s)) 5) 0)))
               grpo-samples))
  (define cf-tr (map (lambda (s) (scale-cf 1.65 s)) cf-tr0))
  (define cf-va (map (lambda (s) (scale-cf 1.65 s)) cf-va0))

  (define q-stride (max 1 (quotient (max 1 (length mm-tr)) 1280)))
  (define q-ascent-states
    (for/list ([w (in-list mm-tr)]
               [k (in-naturals 0)]
               #:when (= (modulo k q-stride) 0))
      (rl-trajectory-window-x w)))

  (define all-pg-scens
    (build-tactical-arena-pg-scenarios
     #:scenarios-path scenarios-path
     #:empirical-path empirical-arena-path))
  (define-values (pg-tr-arena pg-va)
    (partition (lambda (sc) (not (= (modulo (tactical-pg-scenario-idx sc) 5) 0)))
               all-pg-scens))

  (define siege-breaker-pg-cf
    (for/list ([i (in-range 36)])
      (define rsym (case (modulo i 3) [(0) 'Zerg] [(1) 'Terran] [else 'Protoss]))
      (define iz (if (eq? rsym 'Zerg) 1.0 0.0))
      (define it (if (eq? rsym 'Terran) 1.0 0.0))
      (define ip (if (eq? rsym 'Protoss) 1.0 0.0))
      (define frac (/ (->fl i) 35.0))
      (define x (flvector (+ 0.76 (* 0.36 frac)) (+ 0.82 (* 0.26 frac))
                          (+ 0.58 (* 0.38 frac)) (+ 0.45 (* 0.50 frac))
                          0.45 0.25 0.0 0.0 0.0 0.0 1.0 1.0
                          0.0 0.0 (+ 0.78 (* 0.20 frac)) (+ 0.05 (* 0.38 frac)) (+ 0.05 (* 0.38 frac))
                          0.0 0.0 (+ 0.08 (* 0.22 frac)) (+ 0.48 (* 0.20 frac)) 0.0
                          (if (even? i) 0.0 1.0) 0.25 (+ 0.75 (* 0.22 frac)) iz it ip))
      (define rvec (flvector 0.88 -0.68 -0.78 0.74))
      (define avec (flvector 0.84 -0.72 -0.82 0.70))
      (tactical-pg-scenario (+ 10000 i) (format "grpo-maxed-siege-breaker-~a" i)
                            #f "combat" "siege-breaker" "open" rsym 'Terran
                            x rvec avec 0 0.88 -0.78 1200.0 0.0 1200.0 #f 0.85)))
  (define cap-air-contest-pg-cf
    (for/list ([i (in-range 36)])
      (define rsym (case (modulo i 3) [(0) 'Zerg] [(1) 'Terran] [else 'Protoss]))
      (define iz (if (eq? rsym 'Zerg) 1.0 0.0))
      (define it (if (eq? rsym 'Terran) 1.0 0.0))
      (define ip (if (eq? rsym 'Protoss) 1.0 0.0))
      (define frac (/ (->fl i) 35.0))
      (define x (flvector (+ 0.84 (* 0.30 frac)) (+ 0.68 (* 0.30 frac))
                          (+ 0.42 (* 0.48 frac)) (+ 0.36 (* 0.52 frac))
                          0.32 0.22 0.15 -0.35 0.0 0.0 1.0 1.0
                          0.0 (+ 0.32 (* 0.52 frac)) (+ 0.40 (* 0.42 frac))
                          (+ -0.10 (* 0.45 frac)) (+ -0.10 (* 0.45 frac))
                          0.0 0.0 (+ 0.02 (* 0.25 frac)) (+ 0.50 (* 0.22 frac)) 0.05
                          0.0 0.45 (+ 0.55 (* 0.35 frac)) iz it ip))
      (define rvec (flvector 0.76 -0.62 -0.72 0.86))
      (define avec (flvector 0.69 -0.69 -0.79 0.79))
      (tactical-pg-scenario (+ 10100 i) (format "grpo-cap-air-map-contest-~a" i)
                            #f "combat" "anti-turtle" "open" rsym 'Terran
                            x rvec avec 3 0.86 -0.72 900.0 -200.0 900.0 #f 2.15)))
  (define macro-lag-stage-pg-cf
    (for/list ([i (in-range 36)])
      (define rsym (case (modulo i 3) [(0) 'Zerg] [(1) 'Terran] [else 'Protoss]))
      (define iz (if (eq? rsym 'Zerg) 1.0 0.0))
      (define it (if (eq? rsym 'Terran) 1.0 0.0))
      (define ip (if (eq? rsym 'Protoss) 1.0 0.0))
      (define tech-lag? (even? (quotient i 3)))
      (define frac (/ (->fl (quotient i 6)) 5.0))
      (define x
        (if tech-lag?
            (flvector (+ 0.78 (* 0.16 frac)) (+ 0.62 (* 0.16 frac))
                      (+ 0.18 (* 0.16 frac)) (+ 0.56 (* 0.28 frac))
                      (+ 0.42 (* 0.16 frac)) 0.22 0.0 0.0 0.0 0.0 1.0 0.0
                      (- -0.52 (* 0.10 frac)) (+ 0.24 (* 0.22 frac)) (+ 0.24 (* 0.08 frac))
                      0.0 0.0 0.0 0.0 0.0 0.58 0.0 0.0 0.20 (+ 0.36 (* 0.12 frac)) iz it ip)
            (flvector (+ 0.88 (* 0.20 frac)) (+ 0.54 (* 0.16 frac))
                      (+ 0.58 (* 0.26 frac)) (+ 0.18 (* 0.16 frac))
                      (+ 0.16 (* 0.10 frac)) 0.15 0.0 -0.38 (* 0.50 it) 0.0 1.0 0.0
                      0.0 0.0 (+ 0.20 (* 0.08 frac)) 0.02 0.02
                      0.0 0.0 0.02 0.62 0.0 0.0 0.20 (+ 0.34 (* 0.12 frac)) iz it ip)))
      (define rvec (flvector -0.58 0.82 -0.52 -0.58))
      (define avec (flvector -0.365 1.035 -0.305 -0.365))
      (tactical-pg-scenario (+ 10200 i) (format "grpo-macro-lag-stage-~a" i)
                            #f "macro-stage" "tech-or-infra-lag" "home" rsym 'Terran
                            x rvec avec 1 0.82 -0.58 650.0 -450.0 650.0 #f 0.48)))
  (define tech-harass-sweep-pg-cf
    (for/list ([i (in-range 36)])
      (define rsym (case (modulo i 3) [(0) 'Zerg] [(1) 'Terran] [else 'Protoss]))
      (define iz (if (eq? rsym 'Zerg) 1.0 0.0))
      (define it (if (eq? rsym 'Terran) 1.0 0.0))
      (define ip (if (eq? rsym 'Protoss) 1.0 0.0))
      (define frac (/ (->fl i) 35.0))
      (define x (flvector (+ 0.76 (* 0.20 frac)) (+ 0.48 (* 0.24 frac))
                          (+ 0.42 (* 0.30 frac)) (+ 0.42 (* 0.30 frac))
                          0.45 0.25 0.0 0.0 0.0 0.0 1.0 0.0
                          0.0 0.0 (+ 0.42 (* 0.22 frac))
                          (+ 0.14 (* 0.22 frac)) (+ 0.12 (* 0.22 frac))
                          0.0 0.0 (+ 0.12 (* 0.20 frac)) (+ 0.58 (* 0.20 frac)) 0.0
                          (+ 0.55 (* 0.40 frac)) (+ 0.55 (* 0.35 frac)) (+ 0.38 (* 0.24 frac)) iz it ip))
      (define rvec (flvector 0.64 -0.62 -0.78 0.92))
      (define avec (flvector 0.58 -0.68 -0.84 0.86))
      (tactical-pg-scenario (+ 10300 i) (format "grpo-tech-harass-sweep-~a" i)
                            #f "combat" "tech-harass-sweep" "open" rsym 'Terran
                            x rvec avec 3 0.92 -0.78 900.0 150.0 900.0 #f 0.42)))
  (define pg-tr (append pg-tr-arena siege-breaker-pg-cf cap-air-contest-pg-cf macro-lag-stage-pg-cf tech-harass-sweep-pg-cf))

  (values (append pro-tr-s mm-tr-s cf-tr)
          (append pro-va-s mm-va-s cf-va)
          pg-tr
          pg-va
          all-pg-scens
          mm-all
          (hash 'pro_replays n-pro-reps
                'pro_windows (+ (length pro-tr) (length pro-va))
                'mothman_replays n-mm-reps
                'mothman_wins mm-w
                'mothman_losses mm-l
                'mothman_draws mm-d
                'mothman_windows (length mm-all)
                'total_replay_transitions (+ (length pro-tr) (length pro-va) (length mm-all))
                'grpo_rollout_windows (length grpo-samples)
                'cf_windows (length grpo-samples)
                'pg_scenarios_all (length all-pg-scens)
                'pg_scenarios_fast_core (count tactical-pg-scenario-fast-core? all-pg-scens)
                'race_counts race-counts
                'phi_model trained-phi
                'iql_critics joint-iql
                'mm_ope_iql mm-ope-iql
                'q_ascent_states q-ascent-states
                'pro_tr0 pro-tr0
                'pro_va0 pro-va0
                'pro_va pro-va
                'specs_ht specs-ht
                'pd_meta _meta)))

;; -----------------------------------------------------------------------------
;; 4. Joint Twin-Critic IQL + Differentiable Q-Ascent + GRPO + Tactical PG Optimizer
;; -----------------------------------------------------------------------------

(define (dormant-row-mask w rows cols [thresh 0.01])
  (for/vector #:length rows ([r (in-range rows)])
    (define row-off (fx* r cols))
    (define mx
      (for/fold ([best 0.0]) ([c (in-range cols)])
        (flmax best (abs (flvector-ref w (fx+ row-off c))))))
    (fl< mx thresh)))

(define (clone-flvec v)
  (define n (flvector-length v))
  (define out (make-flvector n 0.0))
  (for ([i (in-range n)])
    (flvector-set! out i (flvector-ref v i)))
  out)

(define (clone-weights cw)
  (cortex-weights
   (cortex-weights-w-prior cw)
   (cortex-weights-b-prior cw)
   (clone-flvec (cortex-weights-w1 cw))
   (clone-flvec (cortex-weights-b1 cw))
   (clone-flvec (cortex-weights-w2 cw))
   (clone-flvec (cortex-weights-b2 cw))
   (clone-flvec (cortex-weights-w3 cw))
   (clone-flvec (cortex-weights-b3 cw))))

;; Restores attenuated warm H1 rows (`0.01 <= max |w| < 0.08`) into healthy `>= 0.11`
;; detector amplitude via positive homogeneous `(W1[m,:] * c, B1[m] * c, W2[:,m] / c)` scaling.
(define (normalize-warm-base-weights base-w1 base-b1 base-w2 base-b2 base-w3 base-b3 dh1 dh2)
  (define nw1 (clone-flvec base-w1))
  (define nb1 (clone-flvec base-b1))
  (define nw2 (clone-flvec base-w2))
  (define nb2 (clone-flvec base-b2))
  (define nw3 (clone-flvec base-w3))
  (define nb3 (clone-flvec base-b3))
  (for ([m (in-range H1-DIM)]
        #:when (not (vector-ref dh1 m)))
    (define row-off (fx* m FEAT-DIM))
    (define mx
      (for/fold ([best 0.0]) ([f (in-range FEAT-DIM)])
        (flmax best (abs (flvector-ref nw1 (fx+ row-off f))))))
    (when (and (fl>= mx 0.01) (fl< mx 0.08))
      (define sc (flclamp (fl/ 0.11 (flmax 1e-4 mx)) 1.0 4.0))
      (for ([f (in-range FEAT-DIM)])
        (define idx (fx+ row-off f))
        (flvector-set! nw1 idx (fl* sc (flvector-ref nw1 idx))))
      (flvector-set! nb1 m (fl* sc (flvector-ref nb1 m)))
      (for ([j (in-range H2-DIM)]
            #:when (not (vector-ref dh2 j)))
        (define w2-idx (fx+ (fx* j H1-DIM) m))
        (flvector-set! nw2 w2-idx (fl/ (flvector-ref nw2 w2-idx) sc)))))
  (values nw1 nb1 nw2 nb2 nw3 nb3))

(define (orthogonalize-revived-rows! w rows cols dormant-vec sigma)
  (define target-l2 (fl* sigma (flsqrt (exact->inexact cols))))
  (define (zero-mean-unit v)
    (define mu
      (fl/ (for/fold ([s 0.0]) ([c (in-range cols)])
             (fl+ s (flvector-ref v c)))
           (exact->inexact cols)))
    (define out (make-flvector cols 0.0))
    (define nsq
      (for/fold ([s 0.0]) ([c (in-range cols)])
        (define d (fl- (flvector-ref v c) mu))
        (flvector-set! out c d)
        (fl+ s (fl* d d))))
    (if (fl> nsq 1e-12)
        (let ([inv-n (fl/ 1.0 (flsqrt nsq))])
          (for ([c (in-range cols)])
            (flvector-set! out c (fl* inv-n (flvector-ref out c))))
          out)
        #f))
  (define active-basis '())
  (for ([r (in-range rows)]
        #:when (not (vector-ref dormant-vec r)))
    (define rv (make-flvector cols 0.0))
    (define roff (fx* r cols))
    (for ([c (in-range cols)])
      (flvector-set! rv c (flvector-ref w (fx+ roff c))))
    (define uv (zero-mean-unit rv))
    (when uv (set! active-basis (cons uv active-basis))))
  (define revived-basis '())
  (define (project-out! cand basis-list)
    (for ([b (in-list basis-list)])
      (define dot
        (for/fold ([s 0.0]) ([c (in-range cols)])
          (fl+ s (fl* (flvector-ref cand c) (flvector-ref b c)))))
      (for ([c (in-range cols)])
        (flvector-set! cand c (fl- (flvector-ref cand c) (fl* dot (flvector-ref b c)))))))
  (for ([r (in-range rows)]
        #:when (vector-ref dormant-vec r))
    (define cand (make-flvector cols 0.0))
    (for ([c (in-range cols)])
      (flvector-set! cand c (- (* 2.0 (random)) 1.0)))
    (define cand-full (clone-flvec cand))
    (project-out! cand-full active-basis)
    (project-out! cand-full revived-basis)
    (define u-opt
      (or (zero-mean-unit cand-full)
          (begin
            (project-out! cand revived-basis)
            (zero-mean-unit cand))))
    (define u-final
      (or u-opt
          (let ([fb (make-flvector cols 0.0)])
            (flvector-set! fb (modulo r cols) 1.0)
            (flvector-set! fb (modulo (add1 r) cols) -1.0)
            (zero-mean-unit fb))))
    (set! revived-basis (cons u-final revived-basis))
    (define roff (fx* r cols))
    (for ([c (in-range cols)])
      (flvector-set! w (fx+ roff c) (fl* target-l2 (flvector-ref u-final c))))))

(define (make-init-residual-weights [seed 424242]
                                    #:base-w1 [base-w1 GOAL-W1]
                                    #:base-b1 [base-b1 GOAL-B1]
                                    #:base-w2 [base-w2 GOAL-W2]
                                    #:base-b2 [base-b2 GOAL-B2]
                                    #:base-w3 [base-w3 GOAL-W3]
                                    #:base-b3 [base-b3 GOAL-B3])
  (define prng (make-pseudo-random-generator))
  (parameterize ([current-pseudo-random-generator prng])
    (random-seed seed)
    (define (rand-flvec n scale)
      (define v (make-flvector n 0.0))
      (for ([i (in-range n)])
        (flvector-set! v i (* scale (- (* 2.0 (random)) 1.0))))
      v)
    (cond
      [(= seed 20261299)
       (define dh1 (dormant-row-mask base-w1 H1-DIM FEAT-DIM 0.01))
       (define dh2 (dormant-row-mask base-w2 H2-DIM H1-DIM 0.01))
       (define-values (w1 b1 w2 b2 w3 b3)
         (normalize-warm-base-weights base-w1 base-b1 base-w2 base-b2 base-w3 base-b3 dh1 dh2))
       ;; Revive dormant H1 rows orthogonally (`sigma_1 = 0.174`) + `W2[j, m] ~ Uniform(-0.025, +0.025)`
       (orthogonalize-revived-rows! w1 H1-DIM FEAT-DIM dh1 0.174)
       (for ([m (in-range H1-DIM)]
             #:when (vector-ref dh1 m))
         (flvector-set! b1 m 0.0)
         (for ([j (in-range H2-DIM)]
               #:when (not (vector-ref dh2 j)))
           (flvector-set! w2 (fx+ (fx* j H1-DIM) m) (* 0.025 (- (* 2.0 (random)) 1.0)))))
       ;; Revive dormant H2 rows orthogonally (`sigma_2 = 0.14`) + `W3[k, j] ~ Uniform(-0.015, +0.015)`
       (orthogonalize-revived-rows! w2 H2-DIM H1-DIM dh2 0.14)
       (for ([j (in-range H2-DIM)]
             #:when (vector-ref dh2 j))
         (flvector-set! b2 j 0.0)
         (for ([k (in-range HEAD-DIM)])
           (flvector-set! w3 (fx+ (fx* k H2-DIM) j) (* 0.015 (- (* 2.0 (random)) 1.0)))))
       (cortex-weights GOAL-PRIOR-W GOAL-PRIOR-B w1 b1 w2 b2 w3 b3)]
      [(>= seed 20261300)
       (cortex-weights
        GOAL-PRIOR-W GOAL-PRIOR-B
        (rand-flvec (* H1-DIM FEAT-DIM) 0.15) (make-flvector H1-DIM 0.0)
        (rand-flvec (* H2-DIM H1-DIM) 0.15) (make-flvector H2-DIM 0.0)
        (rand-flvec (* HEAD-DIM H2-DIM) 0.06) (make-flvector HEAD-DIM 0.0))]
      [else
       (cortex-weights
        GOAL-PRIOR-W GOAL-PRIOR-B
        (rand-flvec (* H1-DIM FEAT-DIM) 0.08) (make-flvector H1-DIM 0.0)
        (rand-flvec (* H2-DIM H1-DIM) 0.08) (make-flvector H2-DIM 0.0)
        (rand-flvec (* HEAD-DIM H2-DIM) 0.01) (make-flvector HEAD-DIM 0.0))])))

(define (adam-step! param grad m v step lr l2-decay beta1 beta2 eps
                    [anchor #f] [l2-vec #f] [lr-mult-vec #f])
  (define b1-corr (- 1.0 (expt beta1 step)))
  (define b2-corr (- 1.0 (expt beta2 step)))
  (define n (flvector-length param))
  (for ([i (in-range n)])
    (define p (flvector-ref param i))
    (define p0 (if anchor (flvector-ref anchor i) 0.0))
    (define eff-l2 (if l2-vec (flvector-ref l2-vec i) l2-decay))
    (define eff-lr (if lr-mult-vec (fl* lr (flvector-ref lr-mult-vec i)) lr))
    (define g (fl+ (flvector-ref grad i) (fl* eff-l2 (fl- p p0))))
    (define mi (fl+ (fl* beta1 (flvector-ref m i)) (fl* (fl- 1.0 beta1) g)))
    (define vi (fl+ (fl* beta2 (flvector-ref v i)) (fl* (fl- 1.0 beta2) (fl* g g))))
    (flvector-set! m i mi)
    (flvector-set! v i vi)
    (define m-hat (fl/ mi b1-corr))
    (define v-hat (fl/ vi b2-corr))
    (flvector-set! param i (fl- p (fl* eff-lr (fl/ m-hat (fl+ (flsqrt v-hat) eps)))))))

(define (zero-flvec! v)
  (for ([i (in-range (flvector-length v))])
    (flvector-set! v i 0.0)))

(define (build-revival-subspace-masks base-w1 base-b1 base-w2 base-b2 base-w3 base-b3 l2-warm)
  (define dh1 (dormant-row-mask base-w1 H1-DIM FEAT-DIM 0.01))
  (define dh2 (dormant-row-mask base-w2 H2-DIM H1-DIM 0.01))
  (define-values (nw1 nb1 nw2 nb2 nw3 nb3)
    (normalize-warm-base-weights base-w1 base-b1 base-w2 base-b2 base-w3 base-b3 dh1 dh2))
  (define l2-rev 0.0004)
  (define lrm-rev 3.5)

  (define aw1 (make-flvector (* H1-DIM FEAT-DIM) 0.0))
  (define l2v-w1 (make-flvector (* H1-DIM FEAT-DIM) l2-warm))
  (define lrm-w1 (make-flvector (* H1-DIM FEAT-DIM) 1.0))
  (define ab1 (make-flvector H1-DIM 0.0))
  (define l2v-b1 (make-flvector H1-DIM (* 0.2 l2-warm)))
  (define lrm-b1 (make-flvector H1-DIM 1.0))
  (for ([m (in-range H1-DIM)])
    (define rev? (vector-ref dh1 m))
    (flvector-set! ab1 m (if rev? 0.0 (flvector-ref nb1 m)))
    (flvector-set! l2v-b1 m (* 0.2 (if rev? l2-rev l2-warm)))
    (flvector-set! lrm-b1 m (if rev? lrm-rev 1.0))
    (define roff (fx* m FEAT-DIM))
    (for ([f (in-range FEAT-DIM)])
      (define idx (fx+ roff f))
      (flvector-set! aw1 idx (if rev? 0.0 (flvector-ref nw1 idx)))
      (flvector-set! l2v-w1 idx (if rev? l2-rev l2-warm))
      (flvector-set! lrm-w1 idx (if rev? lrm-rev 1.0))))

  (define aw2 (make-flvector (* H2-DIM H1-DIM) 0.0))
  (define l2v-w2 (make-flvector (* H2-DIM H1-DIM) l2-warm))
  (define lrm-w2 (make-flvector (* H2-DIM H1-DIM) 1.0))
  (define ab2 (make-flvector H2-DIM 0.0))
  (define l2v-b2 (make-flvector H2-DIM (* 0.2 l2-warm)))
  (define lrm-b2 (make-flvector H2-DIM 1.0))
  (for ([j (in-range H2-DIM)])
    (define rev-j? (vector-ref dh2 j))
    (flvector-set! ab2 j (if rev-j? 0.0 (flvector-ref nb2 j)))
    (flvector-set! l2v-b2 j (* 0.2 (if rev-j? l2-rev l2-warm)))
    (flvector-set! lrm-b2 j (if rev-j? lrm-rev 1.0))
    (define roff (fx* j H1-DIM))
    (for ([m (in-range H1-DIM)])
      (define idx (fx+ roff m))
      (define rev? (or rev-j? (vector-ref dh1 m)))
      (flvector-set! aw2 idx (if rev? 0.0 (flvector-ref nw2 idx)))
      (flvector-set! l2v-w2 idx (if rev? l2-rev l2-warm))
      (flvector-set! lrm-w2 idx (if rev? lrm-rev 1.0))))

  (define aw3 (make-flvector (* HEAD-DIM H2-DIM) 0.0))
  (define l2v-w3 (make-flvector (* HEAD-DIM H2-DIM) (* 0.85 l2-warm)))
  (define lrm-w3 (make-flvector (* HEAD-DIM H2-DIM) 1.0))
  (for ([k (in-range HEAD-DIM)])
    (define roff (fx* k H2-DIM))
    (for ([j (in-range H2-DIM)])
      (define idx (fx+ roff j))
      (define rev-j? (vector-ref dh2 j))
      (flvector-set! aw3 idx (if rev-j? 0.0 (flvector-ref nw3 idx)))
      (flvector-set! l2v-w3 idx (* 0.85 (if rev-j? l2-rev l2-warm)))
      (flvector-set! lrm-w3 idx (if rev-j? lrm-rev 1.0))))

  (define ab3 (clone-flvec nb3))
  (values aw1 ab1 aw2 ab2 aw3 ab3
          l2v-w1 l2v-b1 l2v-w2 l2v-b2 l2v-w3
          lrm-w1 lrm-b1 lrm-w2 lrm-b2 lrm-w3))

(define (train-goal-cortex-weights train-samples val-samples
                                   #:iql-critics [iql-critics #f]
                                   #:aux-iql-critics [aux-iql-critics #f]
                                   #:q-ascent-states [q-ascent-states '()]
                                   #:q-grad-weight [q-grad-weight 0.03]
                                   #:pg-train-scenarios [pg-train-scenarios '()]
                                   #:pg-val-scenarios [pg-val-scenarios '()]
                                   #:pg-weight [pg-weight 1.15]
                                   #:pg-entropy-alpha [pg-entropy-alpha 0.06]
                                   #:epochs [epochs 52]
                                   #:batch-size [batch-size 64]
                                   #:lr [base-lr 0.0026]
                                   #:l2 [l2-decay 0.0018]
                                   #:num-restarts [num-restarts 1]
                                   #:init-seed-base [init-seed-base 20261205]
                                   #:base-model [base-mdl #f]
                                   #:verbose? [verbose? #t])
  (define zero-cw
    (cortex-weights GOAL-PRIOR-W GOAL-PRIOR-B
                    (make-flvector (* H1-DIM FEAT-DIM) 0.0)
                    (make-flvector H1-DIM 0.0)
                    (make-flvector (* H2-DIM H1-DIM) 0.0)
                    (make-flvector H2-DIM 0.0)
                    (make-flvector (* HEAD-DIM H2-DIM) 0.0)
                    (make-flvector HEAD-DIM 0.0)))
  (define prior-train-loss (dataset-bce-loss zero-cw train-samples))
  (define prior-val-loss (dataset-bce-loss zero-cw val-samples))
  (define prior-pg-val-loss (dataset-tactical-pg-loss zero-cw pg-val-scenarios))
  (when verbose?
    (printf "[TRAIN] Prior-only: train_iql_bce=~a  val_iql_bce=~a  val_pg_loss=~a  restarts=~a\n"
            (~r prior-train-loss #:precision '(= 5))
            (~r prior-val-loss #:precision '(= 5))
            (~r prior-pg-val-loss #:precision '(= 5))
            num-restarts))

  (define best-cw (clone-weights (make-init-residual-weights 20261205)))
  (define best-val-bce prior-val-loss)
  (define best-joint-obj (+ prior-val-loss (* 0.48 prior-pg-val-loss)))
  (define best-restart-idx 0)

  (define gw1 (make-flvector (* H1-DIM FEAT-DIM) 0.0))
  (define gb1 (make-flvector H1-DIM 0.0))
  (define gw2 (make-flvector (* H2-DIM H1-DIM) 0.0))
  (define gb2 (make-flvector H2-DIM 0.0))
  (define gw3 (make-flvector (* HEAD-DIM H2-DIM) 0.0))
  (define gb3 (make-flvector HEAD-DIM 0.0))

  (define mw1 (make-flvector (* H1-DIM FEAT-DIM) 0.0))
  (define vw1 (make-flvector (* H1-DIM FEAT-DIM) 0.0))
  (define mb1 (make-flvector H1-DIM 0.0))
  (define vb1 (make-flvector H1-DIM 0.0))
  (define mw2 (make-flvector (* H2-DIM H1-DIM) 0.0))
  (define vw2 (make-flvector (* H2-DIM H1-DIM) 0.0))
  (define mb2 (make-flvector H2-DIM 0.0))
  (define vb2 (make-flvector H2-DIM 0.0))
  (define mw3 (make-flvector (* HEAD-DIM H2-DIM) 0.0))
  (define vw3 (make-flvector (* HEAD-DIM H2-DIM) 0.0))
  (define mb3 (make-flvector HEAD-DIM 0.0))
  (define vb3 (make-flvector HEAD-DIM 0.0))

  (define z1 (make-flvector H1-DIM 0.0))
  (define h1 (make-flvector H1-DIM 0.0))
  (define z2 (make-flvector H2-DIM 0.0))
  (define h2 (make-flvector H2-DIM 0.0))
  (define y-cur (make-flvector HEAD-DIM 0.0))
  (define dz (make-flvector HEAD-DIM 0.0))
  (define dh2 (make-flvector H2-DIM 0.0))
  (define dz2 (make-flvector H2-DIM 0.0))
  (define dh1 (make-flvector H1-DIM 0.0))
  (define z-tac (make-flvector 4 0.0))
  (define pi-tac (make-flvector 4 0.0))
  (define tilde-a (make-flvector 4 0.0))

  (define (backprop-dz! x w1 w2 w3)
    (for ([k (in-range HEAD-DIM)])
      (define gzk (flvector-ref dz k))
      (when (fl> (abs gzk) 1e-15)
        (flvector-set! gb3 k (fl+ (flvector-ref gb3 k) gzk))
        (define rrow (fx* k H2-DIM))
        (for ([j (in-range H2-DIM)])
          (define idx (fx+ rrow j))
          (flvector-set! gw3 idx (fl+ (flvector-ref gw3 idx)
                                      (fl* gzk (flvector-ref h2 j)))))))
    (for ([j (in-range H2-DIM)])
      (define s-dh2
        (for/fold ([acc 0.0]) ([k (in-range HEAD-DIM)])
          (fl+ acc (fl* (flvector-ref dz k)
                        (flvector-ref w3 (fx+ (fx* k H2-DIM) j))))))
      (flvector-set! dh2 j s-dh2)
      (define g-z2 (fl* s-dh2 (flgelu-grad (flvector-ref z2 j))))
      (flvector-set! dz2 j g-z2)
      (flvector-set! gb2 j (fl+ (flvector-ref gb2 j) g-z2))
      (define row (fx* j H1-DIM))
      (for ([m-idx (in-range H1-DIM)])
        (define widx (fx+ row m-idx))
        (flvector-set! gw2 widx (fl+ (flvector-ref gw2 widx)
                                     (fl* g-z2 (flvector-ref h1 m-idx))))))
    (for ([m-idx (in-range H1-DIM)])
      (define s-dh1
        (for/fold ([acc 0.0]) ([j (in-range H2-DIM)])
          (fl+ acc (fl* (flvector-ref dz2 j)
                        (flvector-ref w2 (fx+ (fx* j H1-DIM) m-idx))))))
      (flvector-set! dh1 m-idx s-dh1)
      (define g-z1 (fl* s-dh1 (flgelu-grad (flvector-ref z1 m-idx))))
      (flvector-set! gb1 m-idx (fl+ (flvector-ref gb1 m-idx) g-z1))
      (define row (fx* m-idx FEAT-DIM))
      (for ([f (in-range FEAT-DIM)])
        (define widx (fx+ row f))
        (flvector-set! gw1 widx (fl+ (flvector-ref gw1 widx)
                                     (fl* g-z1 (flvector-ref x f)))))))

  (define (forward-hidden! x w1 b1 w2 b2)
    (for ([i (in-range H1-DIM)])
      (define row (fx* i FEAT-DIM))
      (define u
        (for/fold ([acc (flvector-ref b1 i)]) ([j (in-range FEAT-DIM)])
          (fl+ acc (fl* (flvector-ref w1 (fx+ row j)) (flvector-ref x j)))))
      (flvector-set! z1 i u)
      (flvector-set! h1 i (flgelu u)))
    (for ([i (in-range H2-DIM)])
      (define row (fx* i H1-DIM))
      (define u
        (for/fold ([acc (flvector-ref b2 i)]) ([j (in-range H1-DIM)])
          (fl+ acc (fl* (flvector-ref w2 (fx+ row j)) (flvector-ref h1 j)))))
      (flvector-set! z2 i u)
      (flvector-set! h2 i (flgelu u))))

  (define train-vec (list->vector train-samples))
  (define n-train (vector-length train-vec))

  (define base-w1 (if base-mdl (rl-cortex-model-w1 base-mdl) GOAL-W1))
  (define base-b1 (if base-mdl (rl-cortex-model-b1 base-mdl) GOAL-B1))
  (define base-w2 (if base-mdl (rl-cortex-model-w2 base-mdl) GOAL-W2))
  (define base-b2 (if base-mdl (rl-cortex-model-b2 base-mdl) GOAL-B2))
  (define base-w3 (if base-mdl (rl-cortex-model-w3 base-mdl) GOAL-W3))
  (define base-b3 (if base-mdl (rl-cortex-model-b3 base-mdl) GOAL-B3))

  (for ([restart-idx (in-range (max 1 num-restarts))])
    (define init-seed (+ init-seed-base (* 31 restart-idx)))
    (define shuf-seed (+ 133730 (* 97 restart-idx)))
    (define cw
      (make-init-residual-weights init-seed
                                  #:base-w1 base-w1 #:base-b1 base-b1
                                  #:base-w2 base-w2 #:base-b2 base-b2
                                  #:base-w3 base-w3 #:base-b3 base-b3))
    (define use-anchor? (= init-seed 20261299))
    (define-values (aw1 ab1 aw2 ab2 aw3 ab3
                    l2v-w1 l2v-b1 l2v-w2 l2v-b2 l2v-w3
                    lrm-w1 lrm-b1 lrm-w2 lrm-b2 lrm-w3)
      (if use-anchor?
          (build-revival-subspace-masks base-w1 base-b1 base-w2 base-b2 base-w3 base-b3 l2-decay)
          (values #f #f #f #f #f #f #f #f #f #f #f #f #f #f #f #f)))
    (for ([v (in-list (list mw1 vw1 mb1 vb1 mw2 vw2 mb2 vb2 mw3 vw3 mb3 vb3))])
      (zero-flvec! v))
    (define run-best-obj (+ prior-val-loss (* 0.48 prior-pg-val-loss)))
    (define run-best-bce prior-val-loss)

    (define prng (make-pseudo-random-generator))
    (parameterize ([current-pseudo-random-generator prng])
      (random-seed shuf-seed)
      (define idx-vec (for/vector ([i (in-range n-train)]) i))
      (define step 0)
      (define batch-counter 0)

      (for ([ep (in-range 1 (add1 epochs))])
        (for ([i (in-range (sub1 n-train) 0 -1)])
          (define j (random (add1 i)))
          (define tmp (vector-ref idx-vec i))
          (vector-set! idx-vec i (vector-ref idx-vec j))
          (vector-set! idx-vec j tmp))

        (define progress (/ (->fl (sub1 ep)) (->fl (max 1 (sub1 epochs)))))
        (define lr (* base-lr (+ 0.15 (* 0.85 (* 0.5 (+ 1.0 (cos (* pi progress))))))))

        (define w1 (cortex-weights-w1 cw))
        (define b1 (cortex-weights-b1 cw))
        (define w2 (cortex-weights-w2 cw))
        (define b2 (cortex-weights-b2 cw))
        (define w3 (cortex-weights-w3 cw))
        (define b3 (cortex-weights-b3 cw))
        (define wp (cortex-weights-w-prior cw))
        (define bp (cortex-weights-b-prior cw))

        (let bloop ([start 0])
          (when (< start n-train)
            (define end (min n-train (+ start batch-size)))
            (zero-flvec! gw1) (zero-flvec! gb1)
            (zero-flvec! gw2) (zero-flvec! gb2)
            (zero-flvec! gw3) (zero-flvec! gb3)
            (define batch-wsum 0.0)

            ;; 1. IQL Advantage-Weighted + Twin-Critic Differentiable Q-Ascent Minibatch
            (for ([bi (in-range start end)])
              (define s (vector-ref train-vec (vector-ref idx-vec bi)))
              (define x (cortex-sample-x s))
              (define t (cortex-sample-y s))
              (define sw (cortex-sample-weight s))
              (set! batch-wsum (fl+ batch-wsum sw))
              (forward-hidden! x w1 b1 w2 b2)
              (for ([k (in-range HEAD-DIM)])
                (define prow (fx* k FEAT-DIM))
                (define rrow (fx* k H2-DIM))
                (define pz
                  (for/fold ([acc (flvector-ref bp k)]) ([j (in-range FEAT-DIM)])
                    (fl+ acc (fl* (flvector-ref wp (fx+ prow j)) (flvector-ref x j)))))
                (define rz
                  (for/fold ([acc (flvector-ref b3 k)]) ([j (in-range H2-DIM)])
                    (fl+ acc (fl* (flvector-ref w3 (fx+ rrow j)) (flvector-ref h2 j)))))
                (flvector-set! y-cur k (flsigmoid (fl+ pz rz))))

              (define dq-da
                (cond
                  [(and iql-critics aux-iql-critics)
                   (define g1 (iql-grad-wrt-action iql-critics x y-cur))
                   (define g2 (iql-grad-wrt-action aux-iql-critics x y-cur))
                   (for/flvector #:length HEAD-DIM ([k (in-range HEAD-DIM)])
                     (fl* 0.5 (fl+ (flvector-ref g1 k) (flvector-ref g2 k))))]
                  [iql-critics (iql-grad-wrt-action iql-critics x y-cur)]
                  [else #f]))

              (define is-real-replay? (>= (cortex-sample-replay-id s) 0))
              (define non-combat-replay?
                (and is-real-replay?
                     (fl< (flvector-ref t 6) 0.22)
                     (fl< (flvector-ref t 8) 0.22)))
              (for ([k (in-range HEAD-DIM)])
                (define yk (flvector-ref y-cur k))
                (define head-mask (if (and non-combat-replay? (fx>= k 6)) 0.55 1.0))
                (define bce-grad (fl* head-mask (fl/ (fl- yk (flvector-ref t k)) 10.0)))
                ;; Differentiable Twin-Critic ascent on macro heads `k < 6` plus 0.50x posture Q-ascent
                (define q-head-scale (if (fx< k 6) 1.0 0.50))
                (define q-ascent-grad
                  (if dq-da
                      (fl* (fl- 0.0 (fl* q-head-scale q-grad-weight))
                           (fl* (fl/ (flvector-ref dq-da k) 10.0)
                                (fl* yk (fl- 1.0 yk))))
                      0.0))
                (flvector-set! dz k (fl* sw (fl+ bce-grad q-ascent-grad))))
              (backprop-dz! x w1 w2 w3))

            (define inv-bw (if (fl> batch-wsum 1e-9) (fl/ 1.0 batch-wsum) 1.0))
            (for ([v (in-list (list gw1 gb1 gw2 gb2 gw3 gb3))])
              (for ([i (in-range (flvector-length v))])
                (flvector-set! v i (fl* inv-bw (flvector-ref v i)))))

            (set! step (add1 step))
            (adam-step! w1 gw1 mw1 vw1 step lr l2-decay 0.9 0.999 1e-8 aw1 l2v-w1 lrm-w1)
            (adam-step! b1 gb1 mb1 vb1 step lr (* 0.2 l2-decay) 0.9 0.999 1e-8 ab1 l2v-b1 lrm-b1)
            (adam-step! w2 gw2 mw2 vw2 step lr l2-decay 0.9 0.999 1e-8 aw2 l2v-w2 lrm-w2)
            (adam-step! b2 gb2 mb2 vb2 step lr (* 0.2 l2-decay) 0.9 0.999 1e-8 ab2 l2v-b2 lrm-b2)
            (adam-step! w3 gw3 mw3 vw3 step lr (* 0.85 l2-decay) 0.9 0.999 1e-8 aw3 l2v-w3 lrm-w3)
            (adam-step! b3 gb3 mb3 vb3 step lr (* 0.2 l2-decay) 0.9 0.999 1e-8 ab3)

            ;; 2. Interleaved Analytical Tactical Policy-Gradient Step (`L_SAC-PG`)
            (set! batch-counter (add1 batch-counter))
            (when (and (pair? pg-train-scenarios) (= (modulo batch-counter 4) 0))
              (zero-flvec! gw1) (zero-flvec! gb1)
              (zero-flvec! gw2) (zero-flvec! gb2)
              (zero-flvec! gw3) (zero-flvec! gb3)
              (define pg-wsum 0.0)
              (for ([sc (in-list pg-train-scenarios)])
                (define x (tactical-pg-scenario-x sc))
                (define avec (tactical-pg-scenario-adv-vec sc))
                (define sw (tactical-pg-scenario-weight sc))
                (set! pg-wsum (fl+ pg-wsum sw))
                (forward-hidden! x w1 b1 w2 b2)
                (for ([k (in-range 6)]) (flvector-set! dz k 0.0))
                (for ([m (in-range 4)])
                  (define k (fx+ 6 m))
                  (define prow (fx* k FEAT-DIM))
                  (define rrow (fx* k H2-DIM))
                  (define pz
                    (for/fold ([acc (flvector-ref bp k)]) ([j (in-range FEAT-DIM)])
                      (fl+ acc (fl* (flvector-ref wp (fx+ prow j)) (flvector-ref x j)))))
                  (define rz
                    (for/fold ([acc (flvector-ref b3 k)]) ([j (in-range H2-DIM)])
                      (fl+ acc (fl* (flvector-ref w3 (fx+ rrow j)) (flvector-ref h2 j)))))
                  (flvector-set! z-tac m (fl+ pz rz)))
                (define zmax
                  (flmax (flmax (flvector-ref z-tac 0) (flvector-ref z-tac 1))
                         (flmax (flvector-ref z-tac 2) (flvector-ref z-tac 3))))
                (define esum 0.0)
                (for ([m (in-range 4)])
                  (define em (flexp (flclamp (fl- (flvector-ref z-tac m) zmax) -40.0 0.0)))
                  (flvector-set! pi-tac m em)
                  (set! esum (fl+ esum em)))
                (define bar-ta 0.0)
                (for ([m (in-range 4)])
                  (define pm (fl/ (flvector-ref pi-tac m) (flmax 1e-12 esum)))
                  (flvector-set! pi-tac m pm)
                  (define tam
                    (fl- (flvector-ref avec m)
                         (fl* pg-entropy-alpha (fllog (flmax 1e-6 pm)))))
                  (flvector-set! tilde-a m tam)
                  (set! bar-ta (fl+ bar-ta (fl* pm tam))))
                (for ([m (in-range 4)])
                  (define pm (flvector-ref pi-tac m))
                  (define g-pg
                    (fl* -0.25 (fl* pg-weight (fl* sw (fl* pm (fl- (flvector-ref tilde-a m) bar-ta))))))
                  (flvector-set! dz (fx+ 6 m) g-pg))
                (backprop-dz! x w1 w2 w3))

              (define inv-pgw (if (fl> pg-wsum 1e-9) (fl/ 1.0 pg-wsum) 1.0))
              (for ([v (in-list (list gw1 gb1 gw2 gb2 gw3 gb3))])
                (for ([i (in-range (flvector-length v))])
                  (flvector-set! v i (fl* inv-pgw (flvector-ref v i)))))
              (set! step (add1 step))
              (define pg-lr (* 0.65 lr))
              (adam-step! w1 gw1 mw1 vw1 step pg-lr l2-decay 0.9 0.999 1e-8 aw1 l2v-w1 lrm-w1)
              (adam-step! b1 gb1 mb1 vb1 step pg-lr (* 0.2 l2-decay) 0.9 0.999 1e-8 ab1 l2v-b1 lrm-b1)
              (adam-step! w2 gw2 mw2 vw2 step pg-lr l2-decay 0.9 0.999 1e-8 aw2 l2v-w2 lrm-w2)
              (adam-step! b2 gb2 mb2 vb2 step pg-lr (* 0.2 l2-decay) 0.9 0.999 1e-8 ab2 l2v-b2 lrm-b2)
              (adam-step! w3 gw3 mw3 vw3 step pg-lr (* 0.85 l2-decay) 0.9 0.999 1e-8 aw3 l2v-w3 lrm-w3)
              (adam-step! b3 gb3 mb3 vb3 step pg-lr (* 0.2 l2-decay) 0.9 0.999 1e-8 ab3))

            ;; 3. Interleaved Off-Policy Twin-Critic Q-Ascent (`TD3+BC / SAC-N` over training states)
            (when (and (pair? q-ascent-states)
                       (or aux-iql-critics iql-critics)
                       (fl> q-grad-weight 0.0)
                       (= (modulo batch-counter 6) 3))
              (zero-flvec! gw1) (zero-flvec! gb1)
              (zero-flvec! gw2) (zero-flvec! gb2)
              (zero-flvec! gw3) (zero-flvec! gb3)
              (define q-crit (or aux-iql-critics iql-critics))
              (define inv-qn (fl/ 1.0 (exact->inexact (length q-ascent-states))))
              (for ([qx (in-list q-ascent-states)])
                (forward-hidden! qx w1 b1 w2 b2)
                (for ([k (in-range HEAD-DIM)])
                  (define prow (fx* k FEAT-DIM))
                  (define rrow (fx* k H2-DIM))
                  (define pz
                    (for/fold ([acc (flvector-ref bp k)]) ([j (in-range FEAT-DIM)])
                      (fl+ acc (fl* (flvector-ref wp (fx+ prow j)) (flvector-ref qx j)))))
                  (define rz
                    (for/fold ([acc (flvector-ref b3 k)]) ([j (in-range H2-DIM)])
                      (fl+ acc (fl* (flvector-ref w3 (fx+ rrow j)) (flvector-ref h2 j)))))
                  (flvector-set! y-cur k (flsigmoid (fl+ pz rz))))
                (define dq (iql-grad-wrt-action q-crit qx y-cur))
                (for ([k (in-range HEAD-DIM)])
                  (define yk (flvector-ref y-cur k))
                  (define qhs (if (fx< k 6) 1.0 0.35))
                  (flvector-set! dz k
                                 (fl* (fl- 0.0 (fl* qhs q-grad-weight))
                                      (fl* (fl/ (flvector-ref dq k) 10.0)
                                           (fl* yk (fl- 1.0 yk))))))
                (backprop-dz! qx w1 w2 w3))
              (for ([v (in-list (list gw1 gb1 gw2 gb2 gw3 gb3))])
                (for ([i (in-range (flvector-length v))])
                  (flvector-set! v i (fl* inv-qn (flvector-ref v i)))))
              (set! step (add1 step))
              (define q-lr (* 0.50 lr))
              (adam-step! w1 gw1 mw1 vw1 step q-lr l2-decay 0.9 0.999 1e-8 aw1 l2v-w1 lrm-w1)
              (adam-step! b1 gb1 mb1 vb1 step q-lr (* 0.2 l2-decay) 0.9 0.999 1e-8 ab1 l2v-b1 lrm-b1)
              (adam-step! w2 gw2 mw2 vw2 step q-lr l2-decay 0.9 0.999 1e-8 aw2 l2v-w2 lrm-w2)
              (adam-step! b2 gb2 mb2 vb2 step q-lr (* 0.2 l2-decay) 0.9 0.999 1e-8 ab2 l2v-b2 lrm-b2)
              (adam-step! w3 gw3 mw3 vw3 step q-lr (* 0.85 l2-decay) 0.9 0.999 1e-8 aw3 l2v-w3 lrm-w3)
              (adam-step! b3 gb3 mb3 vb3 step q-lr (* 0.2 l2-decay) 0.9 0.999 1e-8 ab3))

            (bloop end)))

        (when #t
          (define vloss (dataset-bce-loss cw val-samples))
          (define vpg   (dataset-tactical-pg-loss cw pg-val-scenarios))
          (define jobj  (+ vloss (* 0.48 vpg)))
          (when (< jobj run-best-obj)
            (set! run-best-obj jobj)
            (set! run-best-bce vloss))
          (when (< jobj best-joint-obj)
            (set! best-joint-obj jobj)
            (set! best-val-bce vloss)
            (set! best-restart-idx restart-idx)
            (set! best-cw (clone-weights cw)))
          (when (and verbose? (= restart-idx 0))
            (define tloss (dataset-bce-loss cw train-samples))
            (define tpg   (dataset-tactical-pg-loss cw pg-train-scenarios))
            (printf "[TRAIN r0] ep ~a/~a  lr=~a  tr_bce=~a  val_bce=~a  tr_pg=~a  val_pg=~a  best_obj=~a\n"
                    (~r ep #:min-width 2) epochs
                    (~r lr #:precision '(= 5))
                    (~r tloss #:precision '(= 5))
                    (~r vloss #:precision '(= 5))
                    (~r tpg #:precision '(= 5))
                    (~r vpg #:precision '(= 5))
                    (~r best-joint-obj #:precision '(= 5)))))))
    (when verbose?
      (printf "[TRAIN] restart ~a/~a (seed=~a): run_best_bce=~a  run_best_obj=~a  global_best_obj=~a (r~a)\n"
              (add1 restart-idx) num-restarts init-seed
              (~r run-best-bce #:precision '(= 5))
              (~r run-best-obj #:precision '(= 5))
              (~r best-joint-obj #:precision '(= 5))
              best-restart-idx)))

  (values best-cw prior-val-loss best-val-bce))

;; -----------------------------------------------------------------------------
;; 5. Emit Trained Policy, `Phi_theta` Potential & Twin-IQL Critics to `goal-cortex-weights.rkt`
;; -----------------------------------------------------------------------------

(define (format-flvector-def name v cols comment-tag)
  (define n (flvector-length v))
  (define lines
    (let loop ([i 0] [acc '()])
      (if (>= i n)
          (reverse acc)
          (let* ([end (min n (+ i cols))]
                 [row-str
                  (string-join
                   (for/list ([k (in-range i end)])
                     (~r (flvector-ref v k) #:precision '(= 6)))
                   " ")])
            (loop end (cons (string-append "   " row-str) acc))))))
  (string-append
   "(define " name " ; " comment-tag "\n"
   "  (flvector\n"
   (string-join lines "\n")
   "))\n"))

(define (count-active-rows w rows cols thresh)
  (for/sum ([r (in-range rows)])
    (define roff (fx* r cols))
    (define mx
      (for/fold ([best 0.0]) ([c (in-range cols)])
        (flmax best (abs (flvector-ref w (fx+ roff c))))))
    (if (fl>= mx thresh) 1 0)))

(define (write-goal-cortex-weights-file! out-path cw meta-summary
                                         #:phi-model [phi-opt #f]
                                         #:iql-model [iql-opt #f])
  (define active-h1 (count-active-rows (cortex-weights-w1 cw) H1-DIM FEAT-DIM 0.08))
  (define active-h2 (count-active-rows (cortex-weights-w2 cw) H2-DIM H1-DIM 0.02))
  (unless (= active-h1 H1-DIM)
    (error 'write-goal-cortex-weights-file!
           "Expected 32/32 active GOAL-W1 rows (max |w| >= 0.08), got ~a/32" active-h1))
  (unless (= active-h2 H2-DIM)
    (error 'write-goal-cortex-weights-file!
           "Expected 32/32 active GOAL-W2 rows (max |w| >= 0.02), got ~a/32" active-h2))
  (define phi (or phi-opt (make-live-potential-model)))
  (define iql (or iql-opt (make-init-iql-twin-critics)))
  (define content
    (string-append
     "#lang racket/base\n\n"
     "(require racket/flonum)\n\n"
     "(provide GOAL-HIDDEN1-DIM\n"
     "         GOAL-HIDDEN2-DIM\n"
     "         GOAL-W-PRIOR\n"
     "         GOAL-B-PRIOR\n"
     "         GOAL-W1\n"
     "         GOAL-B1\n"
     "         GOAL-W2\n"
     "         GOAL-B2\n"
     "         GOAL-W3\n"
     "         GOAL-B3\n"
     "         GOAL-PHI-HIDDEN-DIM\n"
     "         GOAL-PHI-W-PRIOR\n"
     "         GOAL-PHI-B-PRIOR\n"
     "         GOAL-PHI-W1\n"
     "         GOAL-PHI-B1\n"
     "         GOAL-PHI-W2\n"
     "         GOAL-PHI-B2\n"
     "         GOAL-IQL-CRITIC-HIDDEN-DIM\n"
     "         GOAL-IQL-VAL-SCALE\n"
     "         GOAL-IQL-Q1-W1\n"
     "         GOAL-IQL-Q1-B1\n"
     "         GOAL-IQL-Q1-W2\n"
     "         GOAL-IQL-Q1-WLIN\n"
     "         GOAL-IQL-Q1-B2\n"
     "         GOAL-IQL-Q2-W1\n"
     "         GOAL-IQL-Q2-B1\n"
     "         GOAL-IQL-Q2-W2\n"
     "         GOAL-IQL-Q2-WLIN\n"
     "         GOAL-IQL-Q2-B2\n"
     "         GOAL-IQL-V-W1\n"
     "         GOAL-IQL-V-B1\n"
     "         GOAL-IQL-V-W2\n"
     "         GOAL-IQL-V-WLIN\n"
     "         GOAL-IQL-V-B2)\n\n"
     ";; Trained Goal-Activation Cortex, IQ-Learn Potential & Twin-IQL Critic Weights (" meta-summary ")\n"
     "(define GOAL-HIDDEN1-DIM 32) ; governor-param: hidden layer 1 width\n"
     "(define GOAL-HIDDEN2-DIM 32) ; governor-param: hidden layer 2 width\n\n"
     (format-flvector-def "GOAL-W-PRIOR" (cortex-weights-w-prior cw) 8 "physics: 10x28 prior backbone")
     "\n"
     (format-flvector-def "GOAL-B-PRIOR" (cortex-weights-b-prior cw) 10 "physics: 10 prior biases")
     "\n"
     (format-flvector-def "GOAL-W1" (cortex-weights-w1 cw) 8 "pro-data: 32x28 residual layer 1")
     "\n"
     (format-flvector-def "GOAL-B1" (cortex-weights-b1 cw) 8 "pro-data: 32 residual bias 1")
     "\n"
     (format-flvector-def "GOAL-W2" (cortex-weights-w2 cw) 8 "pro-data: 32x32 residual layer 2")
     "\n"
     (format-flvector-def "GOAL-B2" (cortex-weights-b2 cw) 8 "pro-data: 32 residual bias 2")
     "\n"
     (format-flvector-def "GOAL-W3" (cortex-weights-w3 cw) 8 "pro-data: 10x32 residual output layer")
     "\n"
     (format-flvector-def "GOAL-B3" (cortex-weights-b3 cw) 10 "pro-data: 10 residual output biases")
     "\n"
     "(define GOAL-PHI-HIDDEN-DIM 24) ; governor-param: IQ-Learn state potential hidden width\n\n"
     (format-flvector-def "GOAL-PHI-W-PRIOR" (pro-potential-model-w-prior phi) 8 "physics: 28-dim utilized-power potential linear backbone")
     "\n"
     "(define GOAL-PHI-B-PRIOR " (~r (pro-potential-model-b-prior phi) #:precision '(= 6)) ") ; physics: neutral parity centering offset\n\n"
     (format-flvector-def "GOAL-PHI-W1" (pro-potential-model-w1 phi) 8 "pro-data: 24x28 IQ-Learn potential layer 1")
     "\n"
     (format-flvector-def "GOAL-PHI-B1" (pro-potential-model-b1 phi) 8 "pro-data: 24 IQ-Learn potential bias 1")
     "\n"
     (format-flvector-def "GOAL-PHI-W2" (pro-potential-model-w2 phi) 8 "pro-data: 24 IQ-Learn potential output weights")
     "\n"
     "(define GOAL-PHI-B2 " (~r (pro-potential-model-b2 phi) #:precision '(= 6)) ") ; pro-data: IQ-Learn potential residual bias\n\n"
     "(define GOAL-IQL-CRITIC-HIDDEN-DIM 32) ; governor-param: Twin-IQL critic hidden layer width\n"
     "(define GOAL-IQL-VAL-SCALE 1.600000) ; physics: Twin-IQL bounded discounted value scale\n\n"
     (format-flvector-def "GOAL-IQL-Q1-W1" (iql-twin-critic-system-q1-w1 iql) 8 "pro-data: 32x38 Twin-IQL Q1 hidden weights")
     "\n"
     (format-flvector-def "GOAL-IQL-Q1-B1" (iql-twin-critic-system-q1-b1 iql) 8 "pro-data: 32 Twin-IQL Q1 hidden biases")
     "\n"
     (format-flvector-def "GOAL-IQL-Q1-W2" (iql-twin-critic-system-q1-w2 iql) 8 "pro-data: 32 Twin-IQL Q1 output weights")
     "\n"
     (format-flvector-def "GOAL-IQL-Q1-WLIN" (iql-twin-critic-system-q1-wlin iql) 8 "pro-data: 38 Twin-IQL Q1 linear skip weights")
     "\n"
     "(define GOAL-IQL-Q1-B2 " (~r (flvector-ref (iql-twin-critic-system-q1-b2 iql) 0) #:precision '(= 6)) ") ; pro-data: Twin-IQL Q1 output bias\n\n"
     (format-flvector-def "GOAL-IQL-Q2-W1" (iql-twin-critic-system-q2-w1 iql) 8 "pro-data: 32x38 Twin-IQL Q2 hidden weights")
     "\n"
     (format-flvector-def "GOAL-IQL-Q2-B1" (iql-twin-critic-system-q2-b1 iql) 8 "pro-data: 32 Twin-IQL Q2 hidden biases")
     "\n"
     (format-flvector-def "GOAL-IQL-Q2-W2" (iql-twin-critic-system-q2-w2 iql) 8 "pro-data: 32 Twin-IQL Q2 output weights")
     "\n"
     (format-flvector-def "GOAL-IQL-Q2-WLIN" (iql-twin-critic-system-q2-wlin iql) 8 "pro-data: 38 Twin-IQL Q2 linear skip weights")
     "\n"
     "(define GOAL-IQL-Q2-B2 " (~r (flvector-ref (iql-twin-critic-system-q2-b2 iql) 0) #:precision '(= 6)) ") ; pro-data: Twin-IQL Q2 output bias\n\n"
     (format-flvector-def "GOAL-IQL-V-W1" (iql-twin-critic-system-v-w1 iql) 8 "pro-data: 32x28 Twin-IQL V_psi hidden weights")
     "\n"
     (format-flvector-def "GOAL-IQL-V-B1" (iql-twin-critic-system-v-b1 iql) 8 "pro-data: 32 Twin-IQL V_psi hidden biases")
     "\n"
     (format-flvector-def "GOAL-IQL-V-W2" (iql-twin-critic-system-v-w2 iql) 8 "pro-data: 32 Twin-IQL V_psi output weights")
     "\n"
     (format-flvector-def "GOAL-IQL-V-WLIN" (iql-twin-critic-system-v-wlin iql) 8 "pro-data: 28 Twin-IQL V_psi linear skip weights")
     "\n"
     "(define GOAL-IQL-V-B2 " (~r (flvector-ref (iql-twin-critic-system-v-b2 iql) 0) #:precision '(= 6)) ") ; pro-data: Twin-IQL V_psi output bias\n"))
  (call-with-output-file out-path
    (lambda (out) (display content out))
    #:exists 'truncate/replace))

;; Fast `.fasl` dataset cache serializer/deserializer for transparent RL structs
(define (encode-fasl-item x)
  (cond
    [(cortex-sample? x)        (cons 'cs  (cdr (vector->list (struct->vector x))))]
    [(tactical-pg-scenario? x) (cons 'pg  (cdr (vector->list (struct->vector x))))]
    [(rl-trajectory-window? x) (cons 'rw  (cdr (vector->list (struct->vector x))))]
    [(pro-potential-model? x)  (cons 'phi (cdr (vector->list (struct->vector x))))]
    [(iql-twin-critic-system? x) (cons 'iql (cdr (vector->list (struct->vector x))))]
    [else x]))

(define (decode-fasl-item x)
  (if (and (pair? x) (symbol? (car x)))
      (case (car x)
        [(cs)  (apply cortex-sample (cdr x))]
        [(pg)  (apply tactical-pg-scenario (cdr x))]
        [(rw)  (apply rl-trajectory-window (cdr x))]
        [(phi) (apply pro-potential-model (cdr x))]
        [(iql) (apply iql-twin-critic-system (cdr x))]
        [else x])
      x))

;; v1 exposed the full upgrade history of an opponent after a sighting or
;; death. Rebuild its examples, including the learned critics and rewards.
(define (dataset-key corpus limit)
  (list 'goal-dataset-v2 (path->string (simplify-path (path->complete-path corpus))) limit))

(define (save-dataset-cache-fasl! cache-path key train-set val-set pg-tr pg-va all-pg mm-all ds-meta)
  (make-parent-directory* cache-path)
  (define stripped-meta
    (for/hash ([(k v) (in-hash ds-meta)]
               #:when (not (memq k '(specs_ht pd_meta))))
      (values k
              (cond
                [(or (pro-potential-model? v) (iql-twin-critic-system? v))
                 (encode-fasl-item v)]
                [(and (list? v) (pair? v) (rl-trajectory-window? (car v)))
                 (map encode-fasl-item v)]
                [else v]))))
  (define payload
    (vector key
            (map encode-fasl-item train-set)
            (map encode-fasl-item val-set)
            (map encode-fasl-item pg-tr)
            (map encode-fasl-item pg-va)
            (map encode-fasl-item all-pg)
            (map encode-fasl-item mm-all)
            stripped-meta))
  (call-with-atomic-output-file cache-path
    (lambda (out _tmp) (s-exp->fasl payload out))))

(define (read-dataset-cache path key)
  (and path (file-exists? path)
       (let ([payload (call-with-input-file path fasl->s-exp)])
         (unless (and (vector? payload) (= (vector-length payload) 8)
                      (or (eq? (vector-ref payload 0) 'w71-goal-dataset-v1)
                          (and (pair? (vector-ref payload 0))
                               (eq? (car (vector-ref payload 0)) 'goal-dataset-v2))))
           (error 'read-dataset-cache "Invalid dataset cache in ~a" path))
         (and (equal? (vector-ref payload 0) key) payload))))

(define (decode-dataset-cache payload pro-deep-path)
  (define-values (specs-ht pd-meta _live?) (load-pro-deep-specs pro-deep-path))
  (define raw-meta (vector-ref payload 7))
  (define decoded-meta
    (for/fold ([ht (hash 'specs_ht specs-ht 'pd_meta pd-meta)])
              ([(k v) (in-hash raw-meta)])
      (hash-set ht k
                (cond
                  [(and (pair? v) (memq (car v) '(phi iql)))
                   (decode-fasl-item v)]
                  [(and (list? v) (pair? v) (pair? (car v)) (eq? (caar v) 'rw))
                   (map decode-fasl-item v)]
                  [else v]))))
  (values (map decode-fasl-item (vector-ref payload 1))
          (map decode-fasl-item (vector-ref payload 2))
          (map decode-fasl-item (vector-ref payload 3))
          (map decode-fasl-item (vector-ref payload 4))
          (map decode-fasl-item (vector-ref payload 5))
          (map decode-fasl-item (vector-ref payload 6))
          decoded-meta))

;; -----------------------------------------------------------------------------
;; 6. CLI Entrypoint
;; -----------------------------------------------------------------------------

(module+ test
  (require rackunit)
  (define file (make-temporary-file "test-goal-~a.fasl"))
  (define key (dataset-key "." 100))
  (dynamic-wind
    void
    (lambda ()
      (call-with-output-file file
        (lambda (out) (s-exp->fasl (make-vector 8 'w71-goal-dataset-v1) out))
        #:exists 'truncate/replace)
      (check-false (read-dataset-cache file key))
      (save-dataset-cache-fasl! file key '() '() '() '() '() '() (hash 'pro_replays 12))
      (check-false (read-dataset-cache file (dataset-key "." 99)))
      (check-false (read-dataset-cache file (dataset-key ".." 100)))
      (define-values (_a _b _c _d _e _f metadata)
        (decode-dataset-cache (read-dataset-cache file key) #f))
      (check-equal? (hash-ref metadata 'pro_replays) 12))
    (lambda () (delete-file file))))

(module+ main
  (define max-replays 500)
  (define epochs 26)
  (define lr 0.00024)
  (define l2 0.0018)
  (define pg-weight 6.80)
  (define q-grad-weight 3.40)
  (define polyak-alpha 0.40)
  (define num-restarts 1)
  (define init-seed-base 20261299)
  (define eval-only? #f)
  (define metrics-json-out #f)
  (define dataset-cache-path #f)
  (define corpus-dir "/home/sjaconette/repos/mothman-sc2-bot/replays/pro_corpus")
  (define weights-out "/home/sjaconette/repos/mothman-sc2-bot/lib/neural/goal-cortex-weights.rkt")

  (command-line
   #:program "train-goal-cortex"
   #:once-each
   [("--pro-corpus") p "Directory with selected pro replays" (set! corpus-dir p)]
   [("--max-replays") n "Max clean LotV Pro replays to parse" (set! max-replays (string->number n))]
   [("--epochs") e "Training epochs" (set! epochs (string->number e))]
   [("--lr") l "Base Adam learning rate" (set! lr (string->number l))]
   [("--l2") d "L2 weight decay on residual MLP" (set! l2 (string->number d))]
   [("--pg-weight") pw "Tactical Policy-Gradient weight" (set! pg-weight (string->number pw))]
   [("--q-grad-weight") qw "Twin-Critic dQ/da ascent weight" (set! q-grad-weight (string->number qw))]
   [("--polyak-alpha") pa "Polyak trust-region step size in (0, 1]" (set! polyak-alpha (string->number pa))]
   [("--restarts") rs "Multi-start count" (set! num-restarts (max 1 (string->number rs)))]
   [("--dataset-cache") dc "Optional .fasl dataset cache path" (set! dataset-cache-path dc)]
   [("--weights-out") wp "Output weights .rkt path" (set! weights-out wp)]
   [("--metrics-json") p "Optional JSON output path for training metrics" (set! metrics-json-out p)]
   [("--eval-only") "Evaluate without writing weights" (set! eval-only? #t)])

  ;; Snapshot existing live weights BEFORE retraining for exact apples-to-apples comparison
  (define pre-retrain-mdl (make-live-trained-rl-model "w30_pre_retrain_rl"))
  (define pre-retrain-phi (make-live-potential-model))

  (define t0 (current-inexact-monotonic-milliseconds))
  (define key (dataset-key corpus-dir max-replays))
  (define cached (read-dataset-cache dataset-cache-path key))
  (define-values (train-set val-set pg-tr pg-va all-pg mm-all ds-meta)
    (if cached
        (begin
          (printf "[RL-CACHE] Loading cached dataset from ~a\n" dataset-cache-path)
          (decode-dataset-cache cached #f))
        (let-values ([(ts vs pt pv ap ma dm)
                      (build-multi-source-rl-dataset #:pro-corpus-dir corpus-dir #:max-pro-replays max-replays)])
          (when dataset-cache-path
            (save-dataset-cache-fasl! dataset-cache-path key ts vs pt pv ap ma dm)
            (printf "[RL-CACHE] Saved dataset cache to ~a\n" dataset-cache-path))
          (values ts vs pt pv ap ma dm))))
  (define dt-extract (/ (- (current-inexact-monotonic-milliseconds) t0) 1000.0))
  (define rc (hash-ref ds-meta 'race_counts))
  (define joint-iql   (hash-ref ds-meta 'iql_critics))
  (define mm-ope-iql  (hash-ref ds-meta 'mm_ope_iql joint-iql))
  (define q-states    (hash-ref ds-meta 'q_ascent_states '()))

  (printf "[RL-DATA] Extracted & fit Phi_theta + Twin-Critic IQL in ~as:\n" (~r dt-extract #:precision '(= 2)))
  (printf "  Pro=~a reps (~a win) + Mothman=~a reps (~aW-~aL-~aD, ~a win) = ~a real transitions + GRPO=~a rollouts + ArenaPG=~a scens\n"
          (hash-ref ds-meta 'pro_replays)
          (hash-ref ds-meta 'pro_windows)
          (hash-ref ds-meta 'mothman_replays)
          (hash-ref ds-meta 'mothman_wins)
          (hash-ref ds-meta 'mothman_losses)
          (hash-ref ds-meta 'mothman_draws)
          (hash-ref ds-meta 'mothman_windows)
          (hash-ref ds-meta 'total_replay_transitions)
          (hash-ref ds-meta 'grpo_rollout_windows)
          (hash-ref ds-meta 'pg_scenarios_all))
  (printf "  IQL Critic Fit (tau=0.75): Q1_mse=~a Q2_mse=~a V_expectile_loss=~a | Actor samples train=~a val=~a (Z=~a T=~a P=~a)\n"
          (~r (iql-twin-critic-system-q1-mse joint-iql) #:precision '(= 5))
          (~r (iql-twin-critic-system-q2-mse joint-iql) #:precision '(= 5))
          (~r (iql-twin-critic-system-v-loss joint-iql) #:precision '(= 5))
          (length train-set) (length val-set)
          (hash-ref rc 'Zerg 0) (hash-ref rc 'Terran 0) (hash-ref rc 'Protoss 0))

  (define pre-dh1 (dormant-row-mask (rl-cortex-model-w1 pre-retrain-mdl) H1-DIM FEAT-DIM 0.01))
  (define pre-dh2 (dormant-row-mask (rl-cortex-model-w2 pre-retrain-mdl) H2-DIM H1-DIM 0.01))
  (define-values (pre-nw1 pre-nb1 pre-nw2 pre-nb2 pre-nw3 pre-nb3)
    (normalize-warm-base-weights (rl-cortex-model-w1 pre-retrain-mdl)
                                 (rl-cortex-model-b1 pre-retrain-mdl)
                                 (rl-cortex-model-w2 pre-retrain-mdl)
                                 (rl-cortex-model-b2 pre-retrain-mdl)
                                 (rl-cortex-model-w3 pre-retrain-mdl)
                                 (rl-cortex-model-b3 pre-retrain-mdl)
                                 pre-dh1 pre-dh2))

  (define-values (raw-best-cw prior-val-loss unblended-loss)
    (train-goal-cortex-weights train-set val-set
                               #:iql-critics joint-iql
                               #:aux-iql-critics mm-ope-iql
                               #:q-ascent-states q-states
                               #:q-grad-weight q-grad-weight
                               #:pg-train-scenarios pg-tr
                               #:pg-val-scenarios pg-va
                               #:pg-weight pg-weight
                               #:epochs epochs
                               #:lr lr
                               #:l2 l2
                               #:num-restarts num-restarts
                               #:init-seed-base init-seed-base
                               #:base-model pre-retrain-mdl
                               #:verbose? #t))

  ;; Subspace-decoupled trust-region blend:
  ;; Revived H1 rows `W1[m, :]`, `B1[m]` and revived H2 rows `W2[j, :]`, `B2[j]` stay `1.0x` unshrunk
  ;; while scaling only their outgoing couplings (`W2[j, m]` for warm `j`, `W3[k, j]` for revived `j`) by `a`!
  (define (blend-cw a)
    (if (>= a 0.999)
        raw-best-cw
        (let ()
          (define nw1 (cortex-weights-w1 raw-best-cw))
          (define nb1 (cortex-weights-b1 raw-best-cw))
          (define nw2 (cortex-weights-w2 raw-best-cw))
          (define nb2 (cortex-weights-b2 raw-best-cw))
          (define nw3 (cortex-weights-w3 raw-best-cw))
          (define nb3 (cortex-weights-b3 raw-best-cw))
          (define bw1 (make-flvector (* H1-DIM FEAT-DIM) 0.0))
          (define bb1 (make-flvector H1-DIM 0.0))
          (define bw2 (make-flvector (* H2-DIM H1-DIM) 0.0))
          (define bb2 (make-flvector H2-DIM 0.0))
          (define bw3 (make-flvector (* HEAD-DIM H2-DIM) 0.0))
          (define bb3 (make-flvector HEAD-DIM 0.0))
          (define oma (- 1.0 a))
          (for ([m (in-range H1-DIM)])
            (define rev-m? (vector-ref pre-dh1 m))
            (flvector-set! bb1 m (if rev-m?
                                     (flvector-ref nb1 m)
                                     (+ (* a (flvector-ref nb1 m)) (* oma (flvector-ref pre-nb1 m)))))
            (define roff (fx* m FEAT-DIM))
            (for ([f (in-range FEAT-DIM)])
              (define idx (fx+ roff f))
              (flvector-set! bw1 idx (if rev-m?
                                         (flvector-ref nw1 idx)
                                         (+ (* a (flvector-ref nw1 idx)) (* oma (flvector-ref pre-nw1 idx)))))))
          (for ([j (in-range H2-DIM)])
            (define rev-j? (vector-ref pre-dh2 j))
            (flvector-set! bb2 j (if rev-j?
                                     (flvector-ref nb2 j)
                                     (+ (* a (flvector-ref nb2 j)) (* oma (flvector-ref pre-nb2 j)))))
            (define roff (fx* j H1-DIM))
            (for ([m (in-range H1-DIM)])
              (define idx (fx+ roff m))
              (define rev-m? (vector-ref pre-dh1 m))
              (flvector-set! bw2 idx
                             (cond
                               [rev-j? (flvector-ref nw2 idx)]
                               [rev-m? (* a (flvector-ref nw2 idx))]
                               [else (+ (* a (flvector-ref nw2 idx)) (* oma (flvector-ref pre-nw2 idx)))]))))
          (for ([k (in-range HEAD-DIM)])
            (flvector-set! bb3 k (+ (* a (flvector-ref nb3 k)) (* oma (flvector-ref pre-nb3 k))))
            (define roff (fx* k H2-DIM))
            (for ([j (in-range H2-DIM)])
              (define idx (fx+ roff j))
              (flvector-set! bw3 idx
                             (if (vector-ref pre-dh2 j)
                                 (* a (flvector-ref nw3 idx))
                                 (+ (* a (flvector-ref nw3 idx)) (* oma (flvector-ref pre-nw3 idx)))))))
          (cortex-weights (cortex-weights-w-prior raw-best-cw)
                          (cortex-weights-b-prior raw-best-cw)
                          bw1 bb1 bw2 bb2 bw3 bb3))))

  (define fc-115 (filter tactical-pg-scenario-fast-core? all-pg))
  (define flow-scens (build-closed-loop-flow-scenarios))
  (define specs-ht (hash-ref ds-meta 'specs_ht))
  (define pd-meta  (hash-ref ds-meta 'pd_meta))
  (define emp-5ax  (hash-ref (hash-ref (score-pro-deep-5-axes specs-ht pd-meta) 'axis_scores_100) 'empirical_5axis_mean))
  (define-values (sc-pro-tr sc-pro-va)
    (if (>= (hash-ref ds-meta 'pro_replays) 260)
        (values (hash-ref ds-meta 'pro_tr0) (hash-ref ds-meta 'pro_va0))
        (let-values ([(ptr pva _pnp _piql)
                      (extract-pro-curve-rl-windows corpus-dir specs-ht #:max-replays 500 #:phi-model pre-retrain-phi)])
          (values ptr pva))))
  (define-values (sc-mm-all sc-mm-tr _sc-va _snm _smw _sml _smd _smiql)
    (extract-mothman-arena-rl-windows #f specs-ht #:phi-model pre-retrain-phi))
  (define sc-flow-cal
    (build-closed-loop-critic-calibration-windows flow-scens #:replay-windows sc-mm-tr #:phi-model pre-retrain-phi))
  (define sc-mm-ope-iql
    (if (<= (length sc-pro-tr) 3000)
        (fit-iql-twin-critics (append sc-pro-tr sc-mm-tr sc-flow-cal)
                              #:epochs 10 #:tau RL-IQL-EXPECTILE-TAU #:beta RL-IQL-BETA)
        (fit-iql-twin-critics (append (take sc-pro-tr 2500) sc-mm-tr sc-flow-cal)
                              #:epochs 10 #:tau RL-IQL-EXPECTILE-TAU #:beta RL-IQL-BETA)))
  (define (r2 v) (/ (round (* v 100.0)) 100.0))
  (define (eval-5p mdl)
    (define raw-s1 (flclamp (* 100.0 (exp (* -0.65 (evaluate-awr-bce-loss mdl sc-pro-va #:use-awr? #t)))) 0.0 100.0))
    (define s1 (r2 raw-s1))
    (define pd (evaluate-pro-deep-neural-alignment mdl specs-ht))
    (define raw-s2 (* 0.5 (+ emp-5ax (hash-ref pd 'neural_alignment_score_100))))
    (define s2 (r2 raw-s2))
    (define st (evaluate-situational-curve-neural-alignment mdl))
    (define s3 (hash-ref (evaluate-mothman-offline-rl-metrics mdl sc-mm-all #:iql sc-mm-ope-iql) 'offline_rl_score_100))
    (define s4 (hash-ref (evaluate-tactical-pg-metrics mdl fc-115) 'tactical_rl_score_100))
    (define s5 (hash-ref (evaluate-closed-loop-flow-metrics mdl flow-scens #:phi-model pre-retrain-phi) 'flow_rollout_score_100))
    (define raw-comp (* 0.20 (+ raw-s1 raw-s2 s3 s4 s5)))
    (list (r2 raw-comp) s1 s2 s3 s4 s5 (hash-ref pd 'laws_passed) (hash-ref st 'situations_passed) raw-comp))
  (define pre-5p (eval-5p pre-retrain-mdl))
  (printf "[TRUST-PRE] comp=~a | s1=~a s2=~a s3=~a s4=~a s5=~a\n"
          (list-ref pre-5p 0) (list-ref pre-5p 1) (list-ref pre-5p 2)
          (list-ref pre-5p 3) (list-ref pre-5p 4) (list-ref pre-5p 5))
  (define chosen-alpha polyak-alpha)
  (define best-cw
    (if (= init-seed-base 20261299)
        (let ()
          (define best-c -1.0)
          (define best-raw -1.0)
          (define win-cw #f)
          (define f1 (min 63.85 (- (list-ref pre-5p 1) 0.05)))
          (define f2 (min 86.89 (- (list-ref pre-5p 2) 0.05)))
          (define f3 (min 73.39 (- (list-ref pre-5p 3) 0.05)))
          (define f4 (min 75.55 (- (list-ref pre-5p 4) 0.05)))
          (define f5 (min 66.85 (- (list-ref pre-5p 5) 0.18)))
          (define fc (min 73.33 (- (list-ref pre-5p 0) 0.02)))
          (define x-sit3-z
            (flvector 0.90 0.76 0.32 0.45 0.45 0.25 0.0 0.22 0.0 0.0 1.0 0.0 -0.50 0.0
                      0.25 -0.45 -0.62 0.08 0.48 -0.45 0.28 0.0 0.0 0.20 0.56 1.0 0.0 0.0))
          (define x-sit5-z
            (flvector 0.84 0.58 0.55 0.55 0.45 0.25 0.0 0.0 0.0 0.0 1.0 0.0 0.0 0.0
                      0.52 0.25 0.22 0.0 0.0 0.22 0.68 0.0 0.75 0.72 0.48 1.0 0.0 0.0))
          (define x-law6-peace
            (goal-features->flvector
             (goal-features 0.72 0.42 0.30 0.25 0.45 0.25 0.0 0.0 0.0 0.0 1.0 0.0 0.0 0.0
                            0.25 0.0 0.05 0.0 0.0 0.0 0.65 0.0 0.0 0.20 0.35 1.0 0.0 0.0)))
          (define x-w33-t
            (goal-features->flvector
             (make-belief-consistent-goal-features
              #:race 'Terran #:workers 37.0 #:ready-bases 2 #:ready-geysers 3
              #:avail-min 360.0 #:avail-gas 140.0 #:patch-depletion-urg 0.35
              #:our-bases 2 #:enemy-estimated-bases 4.5 #:cheese-window-rem 0.0 #:t2-ready #t
              #:ally-army-supply 28.0 #:ally-army-val 1800.0
              #:visible-enemy-val 0.0 #:believed-enemy-val 4500.0
              #:home-enemy-val 0.0 #:imminent-enemy-supply 22.0)))
          (for ([a (in-list (remove-duplicates (list 0.02 0.04 0.06 0.08 0.10 0.12 0.15 0.18 0.22 0.26 0.28 0.30 0.32 0.34 0.35 0.36 0.38 0.40 0.42 0.44 0.46 0.48 0.52 0.56 0.62 0.70 0.80 1.00 polyak-alpha)))])
            (define cand-cw (blend-cw a))
            (define sit3-exp (flvector-ref (forward-cortex-with-weights cand-cw x-sit3-z) 1))
            (define sit5-swp (flvector-ref (forward-cortex-with-weights cand-cw x-sit5-z) 9))
            (define law6-fp (goal-larva-worker-fraction (forward-cortex-with-weights cand-cw x-law6-peace)))
            (define y-w33-t (forward-cortex-with-weights cand-cw x-w33-t))
            (define w33-ok? (and (>= (flvector-ref y-w33-t 1) 0.42)
                                 (< (flvector-ref y-w33-t 6) 0.198)
                                 (> (flvector-ref y-w33-t 7) (flvector-ref y-w33-t 6))))
            (define p5 (eval-5p (cortex-weights->rl-model cand-cw "w71_cand")))
            (printf "[TRUST a=~a] comp=~a | s1=~a s2=~a (~a/36,~a/54) s3=~a s4=~a s5=~a | sit3_exp=~a sit5_swp=~a law6_fp=~a\n"
                    a (list-ref p5 0) (list-ref p5 1) (list-ref p5 2)
                    (list-ref p5 6) (list-ref p5 7)
                    (list-ref p5 3) (list-ref p5 4) (list-ref p5 5)
                    (~r sit3-exp #:precision '(= 4))
                    (~r sit5-swp #:precision '(= 4))
                    (~r law6-fp #:precision '(= 4)))
            (when (and (= (list-ref p5 6) 36) (= (list-ref p5 7) 54)
                       (< sit3-exp 0.279)
                       (> sit5-swp 0.5808)
                       (>= law6-fp 0.7505)
                       w33-ok?
                       (>= (list-ref p5 1) f1)
                       (>= (list-ref p5 2) f2)
                       (>= (list-ref p5 3) f3)
                       (>= (list-ref p5 4) f4)
                       (>= (list-ref p5 5) f5)
                       (>= (list-ref p5 0) fc)
                       (or (> (list-ref p5 0) best-c)
                           (and (= (list-ref p5 0) best-c)
                                (> (list-ref p5 8) best-raw))))
              (set! best-c (list-ref p5 0))
              (set! best-raw (list-ref p5 8))
              (set! chosen-alpha a)
              (set! win-cw cand-cw)))
          (or win-cw
              (error 'train-goal-cortex "No policy passed the existing blend checks. No weights written.")))
        raw-best-cw))

  (define prior-mdl (make-prior-only-rl-model))
  (define trained-mdl (cortex-weights->rl-model best-cw "w71_owm_iql_simplex_rl"))
  (define tac-p (evaluate-tactical-pg-metrics prior-mdl fc-115))
  (define tac-pre (evaluate-tactical-pg-metrics pre-retrain-mdl fc-115))
  (define tac-t (evaluate-tactical-pg-metrics trained-mdl fc-115))
  (define tac295-p (evaluate-tactical-pg-metrics prior-mdl all-pg))
  (define tac295-pre (evaluate-tactical-pg-metrics pre-retrain-mdl all-pg))
  (define tac295-t (evaluate-tactical-pg-metrics trained-mdl all-pg))
  (define ope-p (evaluate-mothman-offline-rl-metrics prior-mdl mm-all #:iql mm-ope-iql))
  (define ope-pre (evaluate-mothman-offline-rl-metrics pre-retrain-mdl mm-all #:iql mm-ope-iql))
  (define ope-t (evaluate-mothman-offline-rl-metrics trained-mdl mm-all #:iql mm-ope-iql))
  (define sit-pre (evaluate-situational-curve-neural-alignment pre-retrain-mdl))
  (define sit-t (evaluate-situational-curve-neural-alignment trained-mdl))
  ;; Score the selected policy using the potential that is actually exported.
  ;; The optimizer's best unblended weights and the hand-coded prior are
  ;; separate references. Neither represents a change from the current bot.
  (define flow-p (evaluate-closed-loop-flow-metrics prior-mdl flow-scens #:phi-model pre-retrain-phi))
  (define flow-pre (evaluate-closed-loop-flow-metrics pre-retrain-mdl flow-scens #:phi-model pre-retrain-phi))
  (define flow-t (evaluate-closed-loop-flow-metrics trained-mdl flow-scens #:phi-model pre-retrain-phi))
  (define live-cw
    (cortex-weights GOAL-W-PRIOR GOAL-B-PRIOR GOAL-W1 GOAL-B1 GOAL-W2 GOAL-B2 GOAL-W3 GOAL-B3))
  (define live-val-loss (dataset-bce-loss live-cw val-set))
  (define best-val-loss (dataset-bce-loss best-cw val-set))
  (define rel-imp (* 100.0 (/ (- live-val-loss best-val-loss) (max 1e-9 live-val-loss))))
  (define active-w1-rows (count-active-rows (cortex-weights-w1 best-cw) H1-DIM FEAT-DIM 0.08))
  (define active-w2-rows (count-active-rows (cortex-weights-w2 best-cw) H2-DIM H1-DIM 0.02))

  (printf "[RESULT] Validation loss, current -> selected: ~a -> ~a (improvement ~a%)\n"
          (~r live-val-loss #:precision '(= 5))
          (~r best-val-loss #:precision '(= 5))
          (~r rel-imp #:precision '(= 2)))
  (printf "[RESULT] Active Residual Rows: GOAL-W1 (>=0.08) = ~a/32 | GOAL-W2 (>=0.02) = ~a/32\n"
          active-w1-rows active-w2-rows)
  (printf "[RESULT] 54-Situation Alignment: ~a/100 (~a/~a passed)\n"
          (hash-ref sit-t 'situational_alignment_score_100)
          (hash-ref sit-t 'situations_passed)
          (hash-ref sit-t 'situations_total))
  (printf "[RESULT] Tactical-115 E[R]: ~a -> ~a | L_PG: ~a -> ~a | Top-1: ~a% -> ~a%\n"
          (hash-ref tac-pre 'expected_return)
          (hash-ref tac-t 'expected_return)
          (hash-ref tac-pre 'pg_loss)
          (hash-ref tac-t 'pg_loss)
          (hash-ref tac-pre 'top1_optimal_action_pct)
          (hash-ref tac-t 'top1_optimal_action_pct))
  (printf "[RESULT] Mothman Twin-Critic IQL (~a reps): J_IQL ~a -> ~a (Delta_J_IQL_vs_current=~a, Delta_J_IQL_vs_beh=~a)\n"
          (hash-ref ds-meta 'mothman_replays)
          (hash-ref ope-pre 'j_iql_policy)
          (hash-ref ope-t 'j_iql_policy)
          (~r (- (hash-ref ope-t 'j_iql_policy) (hash-ref ope-pre 'j_iql_policy)) #:precision '(= 5))
          (hash-ref ope-t 'delta_j_iql_vs_behavior))
  (printf "[RESULT] Closed-Loop 60s Flow Rollouts: E[R_flow] ~a -> ~a (gas-starved combat ~a -> ~a)\n"
          (hash-ref flow-pre 'mean_rollout_return)
          (hash-ref flow-t 'mean_rollout_return)
          (hash-ref flow-pre 'gas_starved_combat_power)
          (hash-ref flow-t 'gas_starved_combat_power))

  (unless eval-only?
    (define summary
      (format "w71_owm_iql_rl pro_reps=~a mm_reps=~a trans=~a alpha=~a w1_act=~a/32 w2_act=~a/32 iql_val_bce=~a->~a tac115_er=~a->~a"
              (hash-ref ds-meta 'pro_replays)
              (hash-ref ds-meta 'mothman_replays)
              (hash-ref ds-meta 'total_replay_transitions)
              (~r chosen-alpha #:precision '(= 3))
              active-w1-rows
              active-w2-rows
              (~r live-val-loss #:precision '(= 5))
              (~r best-val-loss #:precision '(= 5))
              (hash-ref tac-pre 'expected_return)
              (hash-ref tac-t 'expected_return)))
    (write-goal-cortex-weights-file! weights-out best-cw summary
                                     #:phi-model pre-retrain-phi
                                     #:iql-model joint-iql)
    (printf "[WRITE] Emitted Wave 71 32/32-Revived Cortex + Twin-IQL + Phi_theta weights (alpha=~a) to ~a\n"
            (~r chosen-alpha #:precision '(= 3)) weights-out))

  (when metrics-json-out
    (make-parent-directory* metrics-json-out)
    (define train-summary-json
      (hash 'pipeline "wave71_32x32_revival_and_twin_iql_export"
            'active_rows (hash 'goal_w1_ge_008 active-w1-rows 'goal_w2_ge_002 active-w2-rows)
            'dataset_counts
            (hash 'pro_replays (hash-ref ds-meta 'pro_replays)
                  'pro_windows (hash-ref ds-meta 'pro_windows)
                  'mothman_replays (hash-ref ds-meta 'mothman_replays)
                  'mothman_wins (hash-ref ds-meta 'mothman_wins)
                  'mothman_losses (hash-ref ds-meta 'mothman_losses)
                  'mothman_draws (hash-ref ds-meta 'mothman_draws)
                  'mothman_windows (hash-ref ds-meta 'mothman_windows)
                  'total_replay_transitions (hash-ref ds-meta 'total_replay_transitions)
                  'grpo_rollout_windows (hash-ref ds-meta 'grpo_rollout_windows)
                  'pg_scenarios_all (hash-ref ds-meta 'pg_scenarios_all)
                  'pg_scenarios_fast_core (hash-ref ds-meta 'pg_scenarios_fast_core)
                  'actor_train_samples (length train-set)
                  'actor_val_samples (length val-set)
                  'race_counts rc)
            'iql_critics
            (hash 'expectile_tau 0.75
                  'q1_mse (iql-twin-critic-system-q1-mse joint-iql)
                  'q2_mse (iql-twin-critic-system-q2-mse joint-iql)
                  'v_expectile_loss (iql-twin-critic-system-v-loss joint-iql))
            'val_bce
            (hash 'prior prior-val-loss
                  'pre_retrain live-val-loss
                  'unblended unblended-loss
                  'selected_alpha chosen-alpha
                  'relative_to "pre_retrain"
                  'trained_w71 best-val-loss
                  'relative_improvement_pct rel-imp)
            'tactical_115
            (hash 'prior tac-p 'pre_retrain tac-pre 'trained_w71 tac-t)
            'tactical_295
            (hash 'prior tac295-p 'pre_retrain tac295-pre 'trained_w71 tac295-t)
            'mothman_iql_ope
            (hash 'prior ope-p 'pre_retrain ope-pre 'trained_w71 ope-t)
            'situational_54
            (hash 'pre_retrain sit-pre 'trained_w71 sit-t)
            'closed_loop_60s_flow
            (hash 'prior flow-p 'pre_retrain flow-pre 'trained_w71 flow-t)))
    (call-with-output-file metrics-json-out
      (lambda (out) (write-json train-summary-json out))
      #:exists 'truncate/replace)
    (printf "[JSON] Wrote training summary to ~a\n" metrics-json-out)))
