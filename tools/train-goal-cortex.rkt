#lang racket/base

;; =============================================================================
;; Multi-Source Offline RL & Tactical Policy-Gradient Cortex Trainer
;; (`tools/train-goal-cortex.rkt`)
;;
;; Jointly trains the 28 -> 32 -> 32 -> 10 GELU residual MLP (`goal-cortex.rkt`)
;; on top of the interpretable physical prior backbone using four RL sources:
;;   1. AWR-Weighted Pro-Curve Trajectories (`replays/pro_corpus/`):
;;      Multi-step Bellman returns G_t, linear ridge baseline V(s_t), and
;;      clipped Advantage-Weighted Regression weights w_AWR = clip(exp(A_t/tau)).
;;   2. Pro-Deep 9-Matchup Quantile Reward & Target Shaping (`pro_deep_v2.json`):
;;      Continuous milestone lag shaping (Gate #3, Rax #2/#3, 3rd Base, Tank,
;;      Colossus, Spire, Upgrades), solo-trickle/uphill choke restraint, and
;;      linked high-supply multiprong/sweep incentives.
;;   3. Mothman Live AI Arena Offline RL Buffer (`/tmp/prod_replays_dec04/`
;;      68 real Wave 26 matches across wins and losses):
;;      Reinforces positive-advantage Mothman plays and shifts negative-advantage
;;      bank-stall / bad-trade / solo-trickle loss states to higher-Q heads.
;;   4. Direct Analytical Policy-Gradient Optimization (`L_PG`) over Tactical
;;      Arena Scenarios (`tools/arena-scenarios.json` + Real-SC2 empirical duels
;;      + `lib/tactics/combat-sim.rkt` rollouts) with Boltzmann entropy
;;      regularization so logits remain smooth, calibrated, and monotonic.
;; =============================================================================

(require racket/cmdline
         racket/file
         racket/fixnum
         racket/flonum
         racket/format
         racket/list
         racket/math
         racket/path
         racket/random
         racket/string
         "../lib/sc2-game-constants.rkt"
         "../lib/sc2-mpq-replay-parser.rkt"
         "rl-pro-tactics-scorer.rkt")

(provide GOAL-PRIOR-W
         GOAL-PRIOR-B
         (struct-out cortex-sample)
         (struct-out cortex-weights)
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

(define (cortex-weights->rl-model cw [label "w28_rl_trained"])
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

;; Differentiable Policy-Gradient Loss: L_PG = -E[sum_{k=0..3} pi_theta(k|s) * A_hat(s, k)]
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
;; 2. Physics + Pro-Deep Counterfactual Regime Generator (CF-1 .. CF-7)
;; -----------------------------------------------------------------------------

(define (generate-counterfactual-samples [seed 20261202])
  (define prng (make-pseudo-random-generator))
  (parameterize ([current-pseudo-random-generator prng])
    (random-seed seed)
    (define (urand lo hi)
      (+ lo (* (random) (- hi lo))))
    (define (race-flags idx)
      (case (modulo idx 3)
        [(0) (values 'Zerg 1.0 0.0 0.0)]
        [(1) (values 'Terran 0.0 1.0 0.0)]
        [else (values 'Protoss 0.0 0.0 1.0)]))
    (define out '())
    (define (emit! rid rsym x y [w 1.15])
      (set! out (cons (cortex-sample rid rsym x y w) out)))

    ;; CF-1 (800 windows): Out-ranged Siege Tank / Colossus / Lurker kill zones
    (for ([i (in-range 800)])
      (define-values (rsym iz it ip) (race-flags i))
      (define sat (urand 0.65 1.05))
      (define cap (urand 0.35 0.90))
      (define mb (urand 0.15 0.65))
      (define gb (urand 0.15 0.65))
      (define pre-shot (urand 0.35 0.92))
      (define sim-adv (urand -0.85 -0.12))
      (define surv (urand 0.05 0.38))
      (define vis-p (urand -0.65 0.25))
      (define bel-p (urand -0.65 0.25))
      (define acap (urand 0.18 0.70))
      (define dr1c (urand 0.35 0.75))
      (define x (flvector sat cap mb gb dr1c (urand 0.1 0.5) 0.1
                          (urand -0.3 0.3) 0.0 0.0 1.0 (if (> (random) 0.6) 1.0 0.0)
                          (urand -0.3 0.3) 0.0 acap vis-p bel-p
                          0.0 (urand 0.15 0.55) sim-adv surv pre-shot
                          0.0 (urand 0.1 0.6) (urand 0.25 0.85) iz it ip))
      (define inf1c (flclamp (* 1.15 mb (- 1.0 (* 0.78 dr1c))) 0.12 0.82))
      (define y (flvector (flclamp (- 0.82 (* 0.55 cap)) 0.20 0.85)
                          (flclamp (* 0.75 sat) 0.30 0.80)
                          0.62 0.68 inf1c 0.76
                          0.02 0.30 (flclamp (+ 0.78 (* 0.20 pre-shot)) 0.82 0.98) 0.02))
      (emit! (- -1000 (quotient i 16)) rsym x y))

    ;; CF-2 (700 windows): Outnumbered fog natural pokes (believed-log-parity < -0.25)
    (for ([i (in-range 700)])
      (define-values (rsym iz it ip) (race-flags i))
      (define sat (urand 0.60 1.00))
      (define cap (urand 0.30 0.80))
      (define bel-p (urand -0.92 -0.26))
      (define vis-p (if (even? i) (urand 0.40 0.90) (urand -0.75 -0.15)))
      (define sim-adv (urand -0.80 -0.22))
      (define surv (urand 0.10 0.42))
      (define pre-shot (urand 0.0 0.18))
      (define mid-th (urand 0.05 0.55))
      (define mb2c (urand 0.15 0.55))
      (define dr2c (urand 0.4 0.75))
      (define x (flvector sat cap mb2c (urand 0.15 0.55)
                          dr2c (urand 0.15 0.5) 0.0
                          (urand -0.5 0.1) 0.0 0.0 1.0 0.0
                          (urand -0.4 0.1) 0.0 (urand 0.12 0.45) vis-p bel-p
                          0.0 mid-th sim-adv surv pre-shot
                          0.0 (urand 0.2 0.8) (urand 0.2 0.7) iz it ip))
      (define inf2c (flclamp (* 1.10 mb2c (- 1.0 (* 0.80 dr2c))) 0.12 0.82))
      (define overdroned2? (and (>= cap 0.58) (<= bel-p -0.28)))
      (define y (flvector (if overdroned2? 0.08 (flclamp (- 0.80 (* 0.50 cap)) 0.25 0.80))
                          (if overdroned2? 0.10 0.38)
                          (if overdroned2? 0.84 0.58)
                          (if overdroned2? 0.76 0.60)
                          inf2c
                          (if overdroned2? 0.94 0.82)
                          0.03 0.88 (if (< vis-p -0.25) 0.80 0.42) 0.04))
      (emit! (- -2000 (quotient i 14)) rsym x y))

    ;; CF-3 (1000 windows): Dominant late-game & 10,900 vs 0 sweep states
    (for ([i (in-range 1000)])
      (define-values (rsym iz it ip) (race-flags i))
      (define acap (urand 0.75 1.00))
      (define bel-p (urand 0.50 1.00))
      (define vis-p (urand 0.55 1.00))
      (define sim-adv (if (even? i) 0.0 (urand 0.25 0.95)))
      (define surv (urand 0.75 1.00))
      (define stale (urand 0.0 1.00))
      (define phase (urand 0.0 1.00))
      (define cap (urand 0.75 1.10))
      (define sat (urand 0.85 1.20))
      (define x (flvector sat cap (urand 0.3 0.95) (urand 0.2 0.9)
                          (urand 0.4 0.85) (urand 0.1 0.6) (urand 0.0 0.8)
                          (urand -0.2 1.0) 0.0 0.0 1.0 1.0
                          (urand -0.1 0.8) 0.0 acap vis-p bel-p
                          0.0 0.0 sim-adv surv 0.0
                          (if (> (random) 0.5) 1.0 0.0) stale phase iz it ip))
      (define y (flvector (if (>= cap 0.98) 0.18 0.48)
                          0.78 0.48 0.82 0.68 0.72
                          0.97 0.05 0.02 0.97))
      (emit! (- -3000 (quotient i 20)) rsym x y 2.4))

    ;; CF-4 (900 windows): Peaceful unsaturation, mild midmap split, home breach, bank/infra, cheese release
    (for ([i (in-range 900)])
      (define-values (rsym iz it ip) (race-flags i))
      (case (modulo i 5)
        [(0)
         (define sat (urand 0.35 0.84))
         (define cap (urand 0.16 0.65))
         (define x (flvector sat cap (urand 0.10 0.45) (urand 0.05 0.40)
                             (urand 0.35 0.70) (urand 0.15 0.55) 0.0
                             (urand -0.2 0.2) 0.0 0.0 (if (> (random) 0.35) 1.0 0.0) 0.0
                             0.0 0.0 (urand 0.05 0.30) (urand -0.05 0.25) (urand -0.05 0.25)
                             0.0 0.0 0.0 (urand 0.6 0.9) 0.0
                             0.0 (urand 0.0 0.4) (urand 0.05 0.45) iz it ip))
         (define y (flvector (if (eq? rsym 'Zerg) 0.96 0.94)
                             (flclamp (* 0.65 sat) 0.22 0.58) 0.55 0.52 0.32
                             (if (eq? rsym 'Zerg) 0.08 0.35)
                             0.16 0.76 0.10 0.18))
         (emit! (- -4000 (quotient i 18)) rsym x y (if (eq? rsym 'Zerg) 16.5 7.5))]
        [(1)
         (define sat (urand 0.55 0.84))
         (define cap (urand 0.30 0.62))
         (define mid (urand 0.35 0.55))
         (define bel-p (urand -0.28 -0.08))
         (define x (flvector sat cap (urand 0.15 0.45) (urand 0.10 0.40)
                             (urand 0.40 0.70) (urand 0.15 0.45) 0.0
                             0.0 0.0 0.0 1.0 0.0
                             0.0 0.0 (urand 0.12 0.32) bel-p bel-p
                             (urand 0.0 0.10) mid -0.15 0.48 0.05
                             0.0 0.15 (urand 0.20 0.50) iz it ip))
         (define y (flvector 0.70 0.38 0.50 0.48 0.34 0.70
                             0.10 0.82 0.28 0.10))
         (emit! (- -4100 (quotient i 18)) rsym x y 2.2)]
        [(2)
         (define home (urand 0.72 1.00))
         (define bel-p (urand -0.75 -0.15))
         (define x (flvector (urand 0.45 0.95) (urand 0.25 0.70) (urand 0.1 0.5) (urand 0.05 0.4)
                             (urand 0.4 0.8) (urand 0.2 0.7) 0.0
                             (urand -0.4 0.1) 0.0 0.0 0.0 0.0
                             0.0 0.0 (urand 0.05 0.28) bel-p bel-p
                             home (urand 0.3 0.8) -0.25 0.38 0.05
                             0.0 0.05 (urand 0.10 0.45) iz it ip))
         (define y (flvector 0.06 0.05 0.20 0.15 0.18 0.95
                             0.05 0.88 0.22 0.03))
         (emit! (- -4200 (quotient i 18)) rsym x y 2.2)]
        [(3)
         (define mb (urand 0.70 1.00))
         (define dr (urand 0.05 0.30))
         (define sat (urand 0.65 1.15))
         (define cap (urand 0.35 0.85))
         (define x (flvector sat cap mb (urand 0.15 0.75)
                             dr (urand 0.05 0.45) (urand 0.0 0.5)
                             0.0 (if (= it 1.0) (urand 0.2 0.8) 0.0) 0.0 1.0 0.0
                             0.0 0.0 (urand 0.15 0.33) 0.05 0.05
                             0.0 0.0 0.04 0.70 0.0
                             0.0 0.25 (urand 0.25 0.75) iz it ip))
         (define y (flvector (flclamp (- 0.88 (* 0.55 cap)) 0.25 0.85)
                             (flclamp (+ 0.35 (* 0.55 sat)) 0.55 0.92)
                             0.68 0.72 0.90 0.62
                             0.24 0.66 0.08 0.25))
         (emit! (- -4300 (quotient i 18)) rsym x y 2.2)]
        [else
         (define cheese (if (< (modulo i 2) 1) (urand 0.68 1.00) 0.0))
         (define sat (urand 0.72 1.12))
         (define cap (urand 0.20 0.55))
         (define aad (urand 0.0 0.90))
         (define mb4 (urand 0.22 0.65))
         (define dr4 (urand 0.40 0.85))
         (define gb (urand 0.20 0.90))
         (define bdiff4 (urand -0.55 0.15))
         (define x (flvector sat cap mb4 gb
                             dr4 0.22 0.0 bdiff4 0.0 cheese 0.0 0.0
                             0.0 aad (urand 0.15 0.36) (urand -0.25 0.35) (urand -0.25 0.35)
                             (if (> cheese 0.5) (urand 0.0 0.65) 0.0) 0.0
                             (urand -0.10 0.30) (urand 0.45 0.75) 0.0
                             0.0 0.15 0.25 iz it ip))
         (define inf4 (flclamp (* 1.15 mb4 (- 1.0 (* 0.80 dr4))) 0.12 0.82))
         (define y (if (> cheese 0.5)
                       (flvector 0.08 0.04 0.40 0.15 0.18 0.93 0.76 0.26 0.06 0.16)
                       (flvector 0.88 0.86 0.84 0.65 inf4 0.68 0.34 0.58 0.08 0.25)))
         (emit! (- -4400 (quotient i 18)) rsym x y 3.6)]))

    ;; CF-5 (1100 windows): Cohesive midgame timing, anti-greedy-macro punish, & maxed siege-breaker
    (for ([i (in-range 1100)])
      (define-values (rsym iz it ip) (race-flags i))
      (define submode (modulo i 3))
      (define sat (urand 0.76 1.15))
      (define cap (urand 0.55 1.08))
      (define spike (if (= (modulo i 5) 0) 1.0 0.0))
      (define stale (urand 0.10 0.85))
      (cond
        [(= submode 0)
         (define bdiff (urand -0.94 -0.36))
         (define acap (urand 0.38 0.72))
         (define bel-p (urand -0.05 0.38))
         (define vis-p (if (even? i) bel-p (urand 0.55 0.99)))
         (define sim-adv (flclamp (+ (* 0.65 bel-p) (urand -0.06 0.12)) -0.18 0.45))
         (define surv (urand 0.46 0.80))
         (define mb5a (urand 0.12 0.65))
         (define dr5a (urand 0.38 0.85))
         (define x (flvector sat cap mb5a (urand 0.12 0.60)
                             dr5a (urand 0.10 0.45) (urand 0.0 0.45)
                             bdiff 0.0 0.0 1.0 (if (> acap 0.58) 1.0 0.0)
                             (urand -0.15 0.45) (urand -0.20 0.20) acap vis-p bel-p
                             (urand 0.0 0.16) (urand 0.0 0.20) sim-adv surv (urand 0.0 0.12)
                             spike stale (urand 0.28 0.78) iz it ip))
         (define inf5a (flclamp (* 1.15 mb5a (- 1.0 (* 0.80 dr5a))) 0.12 0.82))
         (define y (flvector (flclamp (- 0.85 (* 0.55 cap)) 0.20 0.82)
                             (flclamp (+ 0.30 (* 0.50 sat)) 0.45 0.88)
                             0.55 0.68 inf5a 0.78
                             (flclamp (+ 0.82 (* 0.09 spike) (* 0.12 (max 0.0 bel-p))) 0.80 0.95)
                             (flclamp (- 0.17 (* 0.06 spike)) 0.08 0.19)
                             0.04
                             (flclamp (+ 0.38 (* 0.38 acap) (* 0.16 stale)) 0.35 0.86)))
         (emit! (- -5000 (quotient i 22)) rsym x y 4.8)]
        [(= submode 1)
         (define bdiff (urand -0.25 0.45))
         (define acap (urand 0.38 0.74))
         (define bel-p (urand 0.080 0.48))
         (define vis-p (if (= (modulo i 3) 0) -0.95 (if (even? i) bel-p (urand 0.55 0.99))))
         (define sim-adv (if (= (modulo i 3) 0) 0.0 (flclamp (+ (* 0.65 bel-p) (urand -0.04 0.15)) 0.0 0.55)))
         (define surv (urand 0.50 0.86))
         (define mb5b (urand 0.12 0.65))
         (define dr5b (urand 0.38 0.85))
         (define x (flvector sat cap mb5b (urand 0.12 0.60)
                             dr5b (urand 0.10 0.45) (urand 0.0 0.45)
                             bdiff 0.0 0.0 1.0 (if (> acap 0.58) 1.0 0.0)
                             (urand -0.10 0.50) (urand -0.20 0.20) acap vis-p bel-p
                             (urand 0.0 0.16) (urand 0.0 0.20) sim-adv surv (urand 0.0 0.12)
                             spike stale (urand 0.28 0.78) iz it ip))
         (define inf5b (flclamp (* 1.15 mb5b (- 1.0 (* 0.80 dr5b))) 0.12 0.82))
         (define y (flvector (flclamp (- 0.85 (* 0.55 cap)) 0.20 0.82)
                             (flclamp (+ 0.30 (* 0.50 sat)) 0.45 0.88)
                             0.55 0.68 inf5b 0.76
                             (flclamp (+ 0.82 (* 0.10 spike) (* 0.14 bel-p)) 0.80 0.95)
                             (flclamp (- 0.16 (* 0.07 spike)) 0.07 0.18)
                             0.04
                             (flclamp (+ 0.36 (* 0.40 acap) (* 0.16 stale)) 0.34 0.88)))
         (emit! (- -5100 (quotient i 22)) rsym x y (if (eq? rsym 'Zerg) 5.8 4.8))]
        [else
         (define acap (urand 0.76 1.00))
         (define mb (urand 0.48 1.00))
         (define bel-p (urand -0.04 0.60))
         (define vis-p (if (even? i) bel-p (urand 0.45 0.99)))
         (define sim-adv (flclamp (+ (* 0.65 bel-p) (urand -0.04 0.20)) -0.05 0.65))
         (define surv (urand 0.50 0.92))
         (define x (flvector (urand 0.72 1.25) (urand 0.75 1.15) mb (urand 0.20 0.95)
                             (urand 0.38 0.85) (urand 0.05 0.45) (urand 0.0 0.85)
                             (urand -0.75 0.75) 0.0 0.0 1.0 1.0
                             (urand -0.15 0.75) (urand -0.25 0.20) acap vis-p bel-p
                             (urand 0.0 0.16) (urand 0.0 0.20) sim-adv surv (urand 0.0 0.16)
                             spike stale (urand 0.60 1.00) iz it ip))
         (define y (flvector 0.18 0.78 0.55 0.80 0.76 0.82
                             0.96 0.02 0.02 0.90))
         (emit! (- -5200 (quotient i 22)) rsym x y (if (eq? rsym 'Zerg) 9.5 6.2))]))

    ;; CF-6 (450 windows): Out-ranged capital-air / multi-siege critical-mass standoff
    (for ([i (in-range 450)])
      (define-values (rsym iz it ip) (race-flags i))
      (define sat (urand 0.70 1.08))
      (define cap (urand 0.45 0.95))
      (define acap (urand 0.16 0.52))
      (define bel-p (urand -0.78 -0.18))
      (define vis-p (if (even? i) bel-p (urand -0.60 0.55)))
      (define aad (urand 0.15 0.75))
      (define pre-shot (urand 0.24 0.72))
      (define sim-adv (urand -0.78 -0.22))
      (define surv (urand 0.10 0.38))
      (define mb6 (urand 0.20 0.80))
      (define dr6 (urand 0.35 0.88))
      (define x (flvector sat cap mb6 (urand 0.25 0.85)
                          dr6 (urand 0.15 0.50) (urand 0.0 0.40)
                          (urand -0.60 0.30) 0.0 0.0 1.0 (if (> (random) 0.4) 1.0 0.0)
                          (urand -0.45 0.15) aad acap vis-p bel-p
                          0.0 (urand 0.10 0.45) sim-adv surv pre-shot
                          0.0 (urand 0.15 0.75) (urand 0.35 0.90) iz it ip))
      (define ret-v (flclamp (+ 0.42 (* 0.65 pre-shot)) 0.45 0.92))
      (define hold-v (if (> pre-shot 0.45) 0.38 0.84))
      (define inf6 (flclamp (* 1.10 mb6 (- 1.0 (* 0.80 dr6))) 0.12 0.85))
      (define y (flvector (flclamp (- 0.82 (* 0.55 cap)) 0.20 0.80)
                          0.62 0.80 0.75 inf6 0.86
                          0.04 hold-v ret-v 0.04))
      (emit! (- -6000 (quotient i 15)) rsym x y 1.35))

    ;; CF-7 (800 windows): Pro-Deep 9-Matchup Timing, Solo-Trickle Restraint & Linked Multi-Prong
    (for ([i (in-range 800)])
      (define-values (rsym iz it ip) (race-flags i))
      (case (modulo i 4)
        [(0) ;; Behind Pro p50 Gate #3 / Rax #2-3 / 3rd Hatch with saturated bases & unspent mineral bank
         (define sat (urand 0.90 1.28))
         (define cap (urand 0.52 0.86))
         (define mb (urand 0.52 0.96))
         (define dr (urand 0.10 0.32))
         (define bdiff (urand -0.55 0.05))
         (define madd (if (= it 1.0) (urand 0.25 0.75) 0.0))
         (define x (flvector sat cap mb (urand 0.12 0.45)
                             dr (urand 0.08 0.30) (urand 0.0 0.35)
                             bdiff madd 0.0 1.0 0.0
                             (urand -0.25 0.15) 0.0 (urand 0.22 0.40)
                             (urand -0.10 0.15) (urand -0.10 0.15)
                             0.0 (urand 0.0 0.15) (urand -0.05 0.12) (urand 0.52 0.75) 0.0
                             0.0 (urand 0.15 0.45) (urand 0.35 0.65) iz it ip))
         (define y (flvector (flclamp (- 0.84 (* 0.52 cap)) 0.22 0.80)
                             (flclamp (+ 0.55 (* 0.35 sat)) 0.68 0.94)
                             0.65 0.68 0.92 0.68
                             0.20 0.66 0.06 0.20))
         (emit! (- -7000 (quotient i 16)) rsym x y 1.85)]
        [(1) ;; Behind Pro p50 Tank / Colossus / Spire / Upgrade timing with saturated bases & gas bank
         (define sat (urand 0.88 1.18))
         (define cap (urand 0.56 0.90))
         (define mb1 (urand 0.18 0.60))
         (define dr1 (urand 0.35 0.88))
         (define gb (urand 0.52 0.96))
         (define aad (urand 0.20 0.75))
         (define udiff (urand -0.65 -0.10))
         (define x (flvector sat cap mb1 gb
                             dr1 (urand 0.15 0.45) (urand 0.0 0.30)
                             (urand -0.25 0.20) (if (= it 1.0) (urand 0.20 0.60) 0.0) 0.0
                             1.0 0.0 udiff aad (urand 0.22 0.45)
                             (urand -0.15 0.15) (urand -0.15 0.15)
                             0.0 (urand 0.0 0.20) (urand -0.08 0.12) (urand 0.48 0.72) (urand 0.0 0.10)
                             0.0 (urand 0.15 0.55) (urand 0.45 0.75) iz it ip))
         (define inf1 (flclamp (* 1.10 mb1 (- 1.0 (* 0.80 dr1))) 0.12 0.82))
         (define y (flvector (flclamp (- 0.82 (* 0.52 cap)) 0.22 0.76)
                             0.62 0.92 0.88 inf1 0.72
                             0.18 0.68 0.08 0.18))
         (emit! (- -7100 (quotient i 16)) rsym x y 1.85)]
        [(2) ;; Solo-trickle / unlinked narrow-choke uphill danger -> suppress push, hold/retreat
         (define acap (urand 0.15 0.36))
         (define bel-p (urand -0.58 -0.15))
         (define pre-shot (urand 0.28 0.58))
         (define sim-adv (urand -0.65 -0.22))
         (define surv (urand 0.15 0.36))
         (define mb2 (urand 0.20 0.65))
         (define dr2 (urand 0.40 0.88))
         (define x (flvector (urand 0.70 1.05) (urand 0.45 0.82) mb2 (urand 0.20 0.65)
                             dr2 (urand 0.15 0.45) 0.0
                             (urand -0.35 0.15) 0.0 0.0 1.0 0.0
                             (urand -0.30 0.10) 0.0 acap bel-p bel-p
                             0.0 (urand 0.0 0.40) sim-adv surv pre-shot
                             0.0 (urand 0.15 0.55) (urand 0.35 0.75) iz it ip))
         (define inf2 (flclamp (* 1.10 mb2 (- 1.0 (* 0.80 dr2))) 0.12 0.82))
         (define y (flvector 0.52 0.54 0.66 0.68 inf2 0.84
                             0.02 (if (> pre-shot 0.42) 0.45 0.82)
                             (flclamp (+ 0.66 (* 0.55 pre-shot)) 0.80 0.96) 0.02))
         (emit! (- -7200 (quotient i 16)) rsym x y 4.2)]
        [else ;; Linked mid/high-supply banked multiprong, tech-harass-expand, & sweep window
         (define acap (urand 0.44 1.00))
         (define bel-p (urand 0.14 0.78))
         (define vis-p (urand 0.14 0.85))
         (define stale (urand 0.25 0.95))
         (define spike (if (> (random) 0.40) 1.0 0.0))
         (define x (flvector (urand 0.74 1.25) (urand 0.52 1.12) (urand 0.45 0.96) (urand 0.35 0.96)
                             (urand 0.38 0.85) (urand 0.10 0.45) (urand 0.0 0.70)
                             (urand -0.15 0.80) 0.0 0.0 1.0 (if (> acap 0.68) 1.0 0.0)
                             (urand 0.0 0.75) 0.0 acap vis-p bel-p
                             0.0 0.0 (urand 0.10 0.75) (urand 0.48 0.95) 0.0
                             spike stale (urand 0.42 1.00) iz it ip))
         (define y (flvector (if (>= acap 0.72) 0.20 0.58)
                             0.82 0.74 0.82 0.72 0.78
                             0.95 0.04 0.02 0.92))
         (emit! (- -7300 (quotient i 16)) rsym x y (if (eq? rsym 'Zerg) 6.5 4.5))]))

    ;; CF-8 (450 windows): Mineral-flow conservation on saturated high-drain low-mineral-bank states
    ;; When active facilities already match/exceed mineral income (`dr >= 0.52`) and mineral bank
    ;; is low (`mb <= 0.40`, zero missing addons), suppress `infra` (`<= 0.16`) so capital/tech unit
    ;; production (e.g. Tempest/VoidRay/Corruptor/Viking) is never starved by redundant facility spam.
    (for ([i (in-range 450)])
      (define-values (rsym iz it ip) (race-flags i))
      (define sat (urand 0.85 1.18))
      (define cap (urand 0.65 1.00))
      (define mb (urand 0.08 0.40))
      (define gb (urand 0.25 0.95))
      (define dr (urand 0.52 0.92))
      (define op (urand 0.00 0.20))
      (define t3v (if (> (random) 0.40) 1.0 0.0))
      (define udiff (urand -0.25 1.00))
      (define aad (urand 0.00 0.65))
      (define acap (urand 0.08 0.36))
      (define bel-p (urand -0.30 0.16))
      (define vis-p (if (even? i) (urand 0.35 1.00) bel-p))
      (define sim-adv (flclamp (+ (* 0.70 bel-p) (urand -0.08 0.08)) -0.35 0.15))
      (define x (flvector sat cap mb gb
                          dr op 0.0
                          (urand -0.20 0.55) 0.0 0.0 1.0 t3v
                          udiff aad acap vis-p bel-p
                          0.0 (urand 0.0 0.15) sim-adv (urand 0.40 0.68) (urand 0.0 0.12)
                          0.0 (urand 0.10 0.50) (urand 0.28 0.70) iz it ip))
      (define y (flvector (flclamp (- 0.80 (* 0.52 cap)) 0.20 0.58)
                          (flclamp (+ 0.28 (* 0.35 sat) (* 0.25 mb)) 0.35 0.72)
                          (flclamp (+ 0.35 (* 0.45 gb) (* 0.35 aad)) 0.38 0.90)
                          (flclamp (+ 0.45 (* 0.35 gb) (* 0.25 (max 0.0 (- udiff)))) 0.42 0.88)
                          0.14
                          0.80
                          (flclamp (+ 0.14 (* 0.45 (max 0.0 bel-p))) 0.08 0.38)
                          0.68
                          (if (< bel-p -0.20) 0.32 0.14)
                          (flclamp (+ 0.12 (* 0.25 acap)) 0.10 0.32)))
      (emit! (- -8000 (quotient i 15)) rsym x y 5.2))

    ;; CF-9 (1400 windows): Wave 29 Per-Situation Curve Conditioning
    ;;   0: two-base-timing / defensive-anti-allin over-droning guard (stop workers/expand, surge army+tech)
    ;;   1: capital-air-turtle map control & Starport/Spire/Stargate scaling (expand+tech+infra+sweep/push > passive hold)
    ;;   2: post-pressure-catchup vc graduation behind in bases (ch=0, bdiff<-0.15 -> expand+workers+tech)
    ;;   3: one-base-pressure-or-cheese active commitment (ch>=0.62 -> suppress workers/expand, commit army)
    (for ([i (in-range 1400)])
      (define-values (rsym iz it ip) (race-flags i))
      (case (modulo i 4)
        [(0)
         (define sat (urand 0.72 1.15))
         (define cap (urand 0.58 0.92))
         (define mb (urand 0.12 0.65))
         (define gb (urand 0.15 0.70))
         (define dr (urand 0.35 0.85))
         (define bdiff (urand -0.15 0.72))
         (define udiff (urand -0.78 -0.05))
         (define acap (urand 0.12 0.42))
         (define bel-p (urand -0.92 -0.28))
         (define vis-p (if (even? i) bel-p (urand -0.85 0.35)))
         (define mid (urand 0.0 0.65))
         (define sim-adv (urand -0.78 -0.20))
         (define surv (urand 0.12 0.44))
         (define x (flvector sat cap mb gb
                             dr (urand 0.15 0.55) 0.0
                             bdiff 0.0 0.0 1.0 0.0
                             udiff (urand -0.10 0.25) acap vis-p bel-p
                             (urand 0.0 0.25) mid sim-adv surv (urand 0.0 0.18)
                             0.0 (urand 0.15 0.55) (urand 0.32 0.72) iz it ip))
         (define inf9a
           (if (and (<= mb 0.40) (>= dr 0.50))
               0.14
               (flclamp (* 1.10 mb (- 1.0 (* 0.80 dr))) 0.12 0.78)))
         (define y (flvector 0.03 0.03 0.90 0.82 inf9a 0.97
                             0.03 0.84 (if (< vis-p -0.30) 0.58 0.28) 0.03))
         (emit! (- -9000 (quotient i 18)) rsym x y (if (eq? rsym 'Zerg) 10.2 8.8))]
        [(1)
         (define sat (urand 0.80 1.22))
         (define cap (urand 0.60 1.05))
         (define mb (urand 0.42 0.96))
         (define gb (urand 0.36 0.96))
         (define dr (urand 0.18 0.50))
         (define bdiff (urand -0.75 0.25))
         (define madd (if (= it 1.0) (urand 0.15 0.65) 0.0))
         (define aad (urand 0.28 0.92))
         (define acap (urand 0.36 0.88))
         (define bel-p (urand -0.16 0.50))
         (define vis-p (if (even? i) bel-p (urand -0.10 0.65)))
         (define sim-adv (flclamp (+ (* 0.55 bel-p) (urand -0.05 0.18)) -0.16 0.55))
         (define surv (urand 0.46 0.86))
         (define stale (urand 0.25 0.90))
         (define x (flvector sat cap mb gb
                             dr (urand 0.10 0.40) (urand 0.0 0.55)
                             bdiff madd 0.0 1.0 (if (> (random) 0.25) 1.0 0.0)
                             (urand -0.45 0.35) aad acap vis-p bel-p
                             0.0 (urand 0.0 0.16) sim-adv surv (urand 0.0 0.15)
                             (if (> (random) 0.55) 1.0 0.0) stale (urand 0.45 0.98) iz it ip))
         (define inf9b (flclamp (+ 0.78 (* 0.18 mb)) 0.82 0.96))
         (define y (flvector (if (>= cap 0.96) 0.20 0.50)
                             0.93 0.95 0.88 inf9b 0.86
                             0.80 0.10 0.04 0.88))
         (emit! (- -9200 (quotient i 18)) rsym x y 7.5)]
        [(2)
         (define sat (urand 0.68 1.25))
         (define cap (urand 0.18 0.52))
         (define mb (urand 0.22 0.82))
         (define gb (urand 0.12 0.65))
         (define dr (urand 0.30 0.82))
         (define bdiff (urand -0.88 -0.18))
         (define t2v (if (> (random) 0.55) 1.0 0.0))
         (define acap (urand 0.10 0.36))
         (define bel-p (urand -0.45 0.12))
         (define x (flvector sat cap mb gb
                             dr (urand 0.12 0.50) (urand 0.0 0.30)
                             bdiff 0.0 0.0 t2v 0.0
                             (urand -0.35 0.10) (urand -0.10 0.25) acap bel-p bel-p
                             (urand 0.0 0.10) (urand 0.0 0.14) (urand -0.25 0.08) (urand 0.42 0.72) (urand 0.0 0.10)
                             0.0 (urand 0.10 0.45) (urand 0.22 0.55) iz it ip))
         (define inf9c
           (if (and (<= mb 0.40) (>= dr 0.50))
               0.15
               (flclamp (* 1.05 mb (- 1.0 (* 0.75 dr))) 0.14 0.76)))
         (define army9c
           (if (and (eq? rsym 'Zerg) (>= bel-p -0.22)) 0.14 0.68))
         (define y (flvector 0.94 0.95 0.85 0.62 inf9c army9c
                             0.12 0.72 0.10 0.14))
         (emit! (- -9400 (quotient i 18)) rsym x y 7.2)]
        [else
         (define sat (urand 0.65 1.08))
         (define cap (urand 0.16 0.44))
         (define mb (urand 0.10 0.60))
         (define gb (urand 0.08 0.55))
         (define dr (urand 0.35 0.88))
         (define bdiff (urand -0.60 0.15))
         (define cheese (urand 0.62 1.00))
         (define acap (urand 0.10 0.32))
         (define bel-p (urand -0.35 0.45))
         (define x (flvector sat cap mb gb
                             dr (urand 0.12 0.45) 0.0
                             bdiff 0.0 cheese 0.0 0.0
                             0.0 (urand -0.10 0.35) acap bel-p bel-p
                             (urand 0.0 0.65) (urand 0.0 0.35) (urand -0.20 0.35) (urand 0.38 0.75) (urand 0.0 0.12)
                             0.0 (urand 0.05 0.30) (urand 0.12 0.32) iz it ip))
         (define y (flvector 0.06 0.04 0.45 0.16 0.20 0.94
                             (if (>= bel-p 0.05) 0.78 0.14)
                             (if (>= bel-p 0.05) 0.24 0.82)
                             0.08 0.12))
         (emit! (- -9600 (quotient i 18)) rsym x y 8.2)]))

    (reverse out)))

;; -----------------------------------------------------------------------------
;; 3. Dataset Builders (`extract-pro-replay-dataset` & `build-multi-source-rl-dataset`)
;; -----------------------------------------------------------------------------

(define (rl-window->cortex-sample w [source-scale 1.0])
  (cortex-sample
   (rl-trajectory-window-replay-id w)
   (rl-trajectory-window-race-sym w)
   (rl-trajectory-window-x w)
   (rl-trajectory-window-y-rl w)
   (fl* source-scale (rl-trajectory-window-awr-weight w))))

;; Backward-compatible extractor used by `tests/goal-cortex-test.rkt` (returns 6 values)
(define (extract-pro-replay-dataset corpus-dir #:max-replays [max-replays 260])
  (define-values (specs-ht _meta _live?) (load-pro-deep-specs))
  (define-values (pro-tr pro-va parsed-replays _phi)
    (extract-pro-curve-rl-windows corpus-dir specs-ht #:max-replays max-replays))
  (define race-counts (make-hasheq '((Zerg . 0) (Terran . 0) (Protoss . 0))))
  (define rep-tr-samples
    (for/list ([w (in-list pro-tr)])
      (hash-update! race-counts (rl-trajectory-window-race-sym w) add1 0)
      (rl-window->cortex-sample w 1.0)))
  (define rep-va-samples
    (for/list ([w (in-list pro-va)])
      (hash-update! race-counts (rl-trajectory-window-race-sym w) add1 0)
      (rl-window->cortex-sample w 1.0)))
  (define cf-samples (generate-counterfactual-samples 20261202))
  (define-values (cf-tr cf-va)
    (partition (lambda (s) (not (= (modulo (abs (cortex-sample-replay-id s)) 5) 0)))
               cf-samples))
  (values (append rep-tr-samples cf-tr)
          (append rep-va-samples cf-va)
          parsed-replays
          (+ (length rep-tr-samples) (length rep-va-samples))
          (length cf-samples)
          race-counts))

;; Full Wave 29 Situation-Conditioned Multi-Source Offline RL Dataset Builder:
;; Combines Situational Pro-Corpus AWR trajectories (all GM replays) + Pro-Deep quantiles +
;; Mothman live redesigned AI Arena replays (dec04 + dec05) + CF-1..CF-9 counterfactuals +
;; 295 Tactical Arena PG scenarios!
(define (build-multi-source-rl-dataset
         #:pro-corpus-dir [pro-corpus-dir "/home/sjaconette/repos/mothman-sc2-bot/replays/pro_corpus"]
         #:pro-deep-path [pro-deep-path #f]
         #:prod-replays-dir [prod-replays-dir #f]
         #:prod-replays-dirs [prod-replays-dirs '("/tmp/prod_replays_dec04" "/tmp/prod_replays_dec05")]
         #:scenarios-path [scenarios-path "/home/sjaconette/repos/mothman-sc2-bot/tools/arena-scenarios.json"]
         #:empirical-arena-path [empirical-arena-path "/tmp/mothman_v2_media/w27_tactics_arena_core.json"]
         #:max-pro-replays [max-pro-replays 500])
  (define-values (specs-ht _meta _live?) (load-pro-deep-specs pro-deep-path))
  (define-values (pro-tr pro-va n-pro-reps phi)
    (extract-pro-curve-rl-windows pro-corpus-dir specs-ht #:max-replays max-pro-replays))
  (define eff-prod-dirs (or prod-replays-dir prod-replays-dirs))
  (define-values (mm-all mm-tr mm-va n-mm-reps mm-w mm-l mm-d)
    (extract-mothman-arena-rl-windows eff-prod-dirs specs-ht phi))

  (define race-counts (make-hasheq '((Zerg . 0) (Terran . 0) (Protoss . 0))))
  (for ([w (in-list (append pro-tr pro-va mm-all))])
    (hash-update! race-counts (rl-trajectory-window-race-sym w) add1 0))

  (define pro-tr-s (map (lambda (w) (rl-window->cortex-sample w 1.0)) pro-tr))
  (define pro-va-s (map (lambda (w) (rl-window->cortex-sample w 1.0)) pro-va))
  (define mm-tr-s  (map (lambda (w) (rl-window->cortex-sample w 1.25)) mm-tr))
  (define mm-va-s  (map (lambda (w) (rl-window->cortex-sample w 1.25)) mm-va))

  (define cf-samples (generate-counterfactual-samples 20261202))
  (define-values (cf-tr cf-va)
    (partition (lambda (s) (not (= (modulo (abs (cortex-sample-replay-id s)) 5) 0)))
               cf-samples))

  (define all-pg-scens
    (build-tactical-arena-pg-scenarios
     #:scenarios-path scenarios-path
     #:empirical-path empirical-arena-path))
  (define-values (pg-tr-arena pg-va)
    (partition (lambda (sc) (not (= (modulo (tactical-pg-scenario-idx sc) 5) 0)))
               all-pg-scens))

  ;; Augment PG training scenarios with 36 Maxed-Supply Remax-Bank Siege-Breaker physics rollouts
  ;; (since micro-only Arena duels start at 0 bank `mb=0.02`, teaching the PG head that at >=165
  ;; supply with a large remax bank `mb>=0.55`, passive turtling `hold` incurs negative return).
  (define siege-breaker-pg-cf
    (for/list ([i (in-range 36)])
      (define rsym (case (modulo i 3) [(0) 'Zerg] [(1) 'Terran] [else 'Protoss]))
      (define iz (if (eq? rsym 'Zerg) 1.0 0.0))
      (define it (if (eq? rsym 'Terran) 1.0 0.0))
      (define ip (if (eq? rsym 'Protoss) 1.0 0.0))
      (define frac (/ (->fl i) 35.0))
      (define sat (+ 0.76 (* 0.36 frac)))
      (define cap (+ 0.82 (* 0.26 frac)))
      (define mb  (+ 0.58 (* 0.38 frac)))
      (define gb  (+ 0.45 (* 0.50 frac)))
      (define acap (+ 0.78 (* 0.20 frac)))
      (define bel-p (+ 0.05 (* 0.38 frac)))
      (define x (flvector sat cap mb gb 0.45 0.25 0.0 0.0 0.0 0.0 1.0 1.0
                          0.0 0.0 acap bel-p bel-p 0.0 0.0
                          (+ 0.08 (* 0.22 frac)) (+ 0.48 (* 0.20 frac)) 0.0
                          (if (even? i) 0.0 1.0) 0.25 (+ 0.75 (* 0.25 frac))
                          iz it ip))
      (define rvec (flvector 0.88 -0.68 -0.78 0.74))
      (define rmean 0.04)
      (define avec (flvector (- 0.88 rmean) (- -0.68 rmean) (- -0.78 rmean) (- 0.74 rmean)))
      (tactical-pg-scenario (+ 10000 i) (format "cf-maxed-siege-breaker-~a" i)
                            #f "combat" "siege-breaker" "open" rsym 'Terran
                            x rvec avec 0 0.88 -0.78 1200.0 0.0 1200.0 #f
                            0.85)))
  ;; Also augment PG training with 36 Capital-Air Anti-Turtle Map-Contest rollouts
  ;; so passive `hold` is penalized and `sweep` + `push` are reinforced when contesting
  ;; uncontested outer bases of a passive capital-air turtle!
  (define cap-air-contest-pg-cf
    (for/list ([i (in-range 36)])
      (define rsym (case (modulo i 3) [(0) 'Zerg] [(1) 'Terran] [else 'Protoss]))
      (define iz (if (eq? rsym 'Zerg) 1.0 0.0))
      (define it (if (eq? rsym 'Terran) 1.0 0.0))
      (define ip (if (eq? rsym 'Protoss) 1.0 0.0))
      (define frac (/ (->fl i) 35.0))
      (define sat (+ 0.84 (* 0.30 frac)))
      (define cap (+ 0.68 (* 0.30 frac)))
      (define mb  (+ 0.42 (* 0.48 frac)))
      (define gb  (+ 0.36 (* 0.52 frac)))
      (define aad (+ 0.32 (* 0.52 frac)))
      (define acap (+ 0.40 (* 0.42 frac)))
      (define bel-p (+ -0.10 (* 0.45 frac)))
      (define x (flvector sat cap mb gb 0.32 0.22 0.15 -0.35 0.0 0.0 1.0 1.0
                          0.0 aad acap bel-p bel-p 0.0 0.0
                          (+ 0.02 (* 0.25 frac)) (+ 0.50 (* 0.22 frac)) 0.05
                          0.0 0.45 (+ 0.55 (* 0.35 frac))
                          iz it ip))
      (define rvec (flvector 0.76 -0.62 -0.72 0.86))
      (define rmean 0.07)
      (define avec (flvector (- 0.76 rmean) (- -0.62 rmean) (- -0.72 rmean) (- 0.86 rmean)))
      (tactical-pg-scenario (+ 10100 i) (format "cf-cap-air-map-contest-~a" i)
                            #f "combat" "anti-turtle" "open" rsym 'Terran
                            x rvec avec 3 0.86 -0.72 900.0 -200.0 900.0 #f
                            0.85)))
  (define pg-tr (append pg-tr-arena siege-breaker-pg-cf cap-air-contest-pg-cf))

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
                'cf_windows (length cf-samples)
                'pg_scenarios_all (length all-pg-scens)
                'pg_scenarios_fast_core (count tactical-pg-scenario-fast-core? all-pg-scens)
                'race_counts race-counts)))

;; -----------------------------------------------------------------------------
;; 4. Joint AWR-BCE + Entropy-Regularized Policy-Gradient (`L_SAC-PG`) Optimizer
;; -----------------------------------------------------------------------------

(define (make-init-residual-weights [seed 424242])
  (define prng (make-pseudo-random-generator))
  (parameterize ([current-pseudo-random-generator prng])
    (random-seed seed)
    (define (rand-flvec n scale)
      (define v (make-flvector n 0.0))
      (for ([i (in-range n)])
        (flvector-set! v i (* scale (- (* 2.0 (random)) 1.0))))
      v)
    (cortex-weights
     GOAL-PRIOR-W
     GOAL-PRIOR-B
     (rand-flvec (* H1-DIM FEAT-DIM) 0.08)
     (make-flvector H1-DIM 0.0)
     (rand-flvec (* H2-DIM H1-DIM) 0.08)
     (make-flvector H2-DIM 0.0)
     (rand-flvec (* HEAD-DIM H2-DIM) 0.01)
     (make-flvector HEAD-DIM 0.0))))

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

(define (adam-step! param grad m v step lr l2-decay beta1 beta2 eps)
  (define b1-corr (- 1.0 (expt beta1 step)))
  (define b2-corr (- 1.0 (expt beta2 step)))
  (define n (flvector-length param))
  (for ([i (in-range n)])
    (define p (flvector-ref param i))
    (define g (fl+ (flvector-ref grad i) (fl* l2-decay p)))
    (define mi (fl+ (fl* beta1 (flvector-ref m i)) (fl* (fl- 1.0 beta1) g)))
    (define vi (fl+ (fl* beta2 (flvector-ref v i)) (fl* (fl- 1.0 beta2) (fl* g g))))
    (flvector-set! m i mi)
    (flvector-set! v i vi)
    (define m-hat (fl/ mi b1-corr))
    (define v-hat (fl/ vi b2-corr))
    (flvector-set! param i (fl- p (fl* lr (fl/ m-hat (fl+ (flsqrt v-hat) eps)))))))

(define (zero-flvec! v)
  (for ([i (in-range (flvector-length v))])
    (flvector-set! v i 0.0)))

(define (train-goal-cortex-weights train-samples val-samples
                                   #:pg-train-scenarios [pg-train-scenarios '()]
                                   #:pg-val-scenarios [pg-val-scenarios '()]
                                   #:pg-weight [pg-weight 0.75]
                                   #:pg-entropy-alpha [pg-entropy-alpha 0.06]
                                   #:epochs [epochs 48]
                                   #:batch-size [batch-size 64]
                                   #:lr [base-lr 0.0025]
                                   #:l2 [l2-decay 0.0020]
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
    (printf "[TRAIN] Prior-only: train_awr_bce=~a  val_awr_bce=~a  val_pg_loss=~a\n"
            (~r prior-train-loss #:precision '(= 5))
            (~r prior-val-loss #:precision '(= 5))
            (~r prior-pg-val-loss #:precision '(= 5))))

  (define cw (make-init-residual-weights 20261204))
  (define best-cw (clone-weights cw))
  (define best-val-bce prior-val-loss)
  (define best-joint-obj (+ prior-val-loss (* 0.25 prior-pg-val-loss)))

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
  (define dz (make-flvector HEAD-DIM 0.0))
  (define dh2 (make-flvector H2-DIM 0.0))
  (define dz2 (make-flvector H2-DIM 0.0))
  (define dh1 (make-flvector H1-DIM 0.0))
  (define z-tac (make-flvector 4 0.0))
  (define pi-tac (make-flvector 4 0.0))
  (define tilde-a (make-flvector 4 0.0))

  ;; Shared helper: backpropagate output logit gradient `dz` into `gw3..gb1`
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

  (define prng (make-pseudo-random-generator))
  (parameterize ([current-pseudo-random-generator prng])
    (random-seed 133701)
    (define train-vec (list->vector train-samples))
    (define n-train (vector-length train-vec))
    (define idx-vec (for/vector ([i (in-range n-train)]) i))
    (define step 0)
    (define batch-counter 0)

    (for ([ep (in-range 1 (add1 epochs))])
      ;; Fisher-Yates shuffle
      (for ([i (in-range (sub1 n-train) 0 -1)])
        (define j (random (add1 i)))
        (define tmp (vector-ref idx-vec i))
        (vector-set! idx-vec i (vector-ref idx-vec j))
        (vector-set! idx-vec j tmp))

      ;; Cosine learning rate schedule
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

          ;; 1. AWR-Weighted Multi-Source BCE Minibatch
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
              (define yk (flsigmoid (fl+ pz rz)))
              (flvector-set! dz k (fl* sw (fl/ (fl- yk (flvector-ref t k)) 10.0))))
            (backprop-dz! x w1 w2 w3))

          (define inv-bw (if (fl> batch-wsum 1e-9) (fl/ 1.0 batch-wsum) 1.0))
          (for ([v (in-list (list gw1 gb1 gw2 gb2 gw3 gb3))])
            (for ([i (in-range (flvector-length v))])
              (flvector-set! v i (fl* inv-bw (flvector-ref v i)))))

          (set! step (add1 step))
          (adam-step! w1 gw1 mw1 vw1 step lr l2-decay 0.9 0.999 1e-8)
          (adam-step! b1 gb1 mb1 vb1 step lr (* 0.2 l2-decay) 0.9 0.999 1e-8)
          (adam-step! w2 gw2 mw2 vw2 step lr l2-decay 0.9 0.999 1e-8)
          (adam-step! b2 gb2 mb2 vb2 step lr (* 0.2 l2-decay) 0.9 0.999 1e-8)
          (adam-step! w3 gw3 mw3 vw3 step lr (* 0.85 l2-decay) 0.9 0.999 1e-8)
          (adam-step! b3 gb3 mb3 vb3 step lr (* 0.2 l2-decay) 0.9 0.999 1e-8)

          ;; 2. Interleaved Analytical Tactical Policy-Gradient Step (`L_SAC-PG`)
          (set! batch-counter (add1 batch-counter))
          (when (and (pair? pg-train-scenarios) (= (modulo batch-counter 8) 0))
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
              ;; Exact gradient of L_SAC-PG w.r.t. logit z_{6+m}:
              ;; dL/dz_{6+m} = -pg_weight * sw * pi_m * (tilde_A_m - bar_tilde_A) / 4.0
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
            (adam-step! w1 gw1 mw1 vw1 step pg-lr l2-decay 0.9 0.999 1e-8)
            (adam-step! b1 gb1 mb1 vb1 step pg-lr (* 0.2 l2-decay) 0.9 0.999 1e-8)
            (adam-step! w2 gw2 mw2 vw2 step pg-lr l2-decay 0.9 0.999 1e-8)
            (adam-step! b2 gb2 mb2 vb2 step pg-lr (* 0.2 l2-decay) 0.9 0.999 1e-8)
            (adam-step! w3 gw3 mw3 vw3 step pg-lr (* 0.85 l2-decay) 0.9 0.999 1e-8)
            (adam-step! b3 gb3 mb3 vb3 step pg-lr (* 0.2 l2-decay) 0.9 0.999 1e-8))

          (bloop end)))

      (when (or (= ep 1) (= (modulo ep 5) 0) (= ep epochs))
        (define vloss (dataset-bce-loss cw val-samples))
        (define vpg   (dataset-tactical-pg-loss cw pg-val-scenarios))
        (define jobj  (+ vloss (* 0.25 vpg)))
        (when (< jobj best-joint-obj)
          (set! best-joint-obj jobj)
          (set! best-val-bce vloss)
          (set! best-cw (clone-weights cw)))
        (when verbose?
          (define tloss (dataset-bce-loss cw train-samples))
          (define tpg   (dataset-tactical-pg-loss cw pg-train-scenarios))
          (printf "[TRAIN] ep ~a/~a  lr=~a  tr_bce=~a  val_bce=~a  tr_pg=~a  val_pg=~a  best_obj=~a\n"
                  (~r ep #:min-width 2) epochs
                  (~r lr #:precision '(= 5))
                  (~r tloss #:precision '(= 5))
                  (~r vloss #:precision '(= 5))
                  (~r tpg #:precision '(= 5))
                  (~r vpg #:precision '(= 5))
                  (~r best-joint-obj #:precision '(= 5)))))))

  (values best-cw prior-val-loss best-val-bce))

;; -----------------------------------------------------------------------------
;; 5. Emit Trained Flvector Literals to `lib/neural/goal-cortex-weights.rkt`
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

(define (write-goal-cortex-weights-file! out-path cw meta-summary)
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
     "         GOAL-B3)\n\n"
     ";; Trained Goal-Activation Cortex Weights (" meta-summary ")\n"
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
     "\n"))
  (call-with-output-file out-path
    (lambda (out) (display content out))
    #:exists 'truncate/replace))

;; -----------------------------------------------------------------------------
;; 6. CLI Entrypoint
;; -----------------------------------------------------------------------------

(module+ main
  (define max-replays 500)
  (define epochs 52)
  (define lr 0.0025)
  (define l2 0.0018)
  (define pg-weight 0.75)
  (define eval-only? #f)
  (define corpus-dir "/home/sjaconette/repos/mothman-sc2-bot/replays/pro_corpus")
  (define weights-out "/home/sjaconette/repos/mothman-sc2-bot/lib/neural/goal-cortex-weights.rkt")

  (command-line
   #:program "train-goal-cortex"
   #:once-each
   [("--max-replays") n "Max clean LotV Pro replays to parse" (set! max-replays (string->number n))]
   [("--epochs") e "Training epochs" (set! epochs (string->number e))]
   [("--lr") l "Base Adam learning rate" (set! lr (string->number l))]
   [("--l2") d "L2 weight decay on residual MLP" (set! l2 (string->number d))]
   [("--pg-weight") pw "Tactical Policy-Gradient weight" (set! pg-weight (string->number pw))]
   [("--eval-only") "Evaluate without writing weights" (set! eval-only? #t)])

  (define t0 (current-inexact-monotonic-milliseconds))
  (define-values (train-set val-set pg-tr pg-va all-pg mm-all ds-meta)
    (build-multi-source-rl-dataset #:pro-corpus-dir corpus-dir #:max-pro-replays max-replays))
  (define dt-extract (/ (- (current-inexact-monotonic-milliseconds) t0) 1000.0))
  (define rc (hash-ref ds-meta 'race_counts))
  (printf "[RL-DATA] Extracted in ~as: Pro=~a reps (~a win) + Mothman=~a reps (~aW-~aL-~aD, ~a win) + CF=~a win + ArenaPG=~a scens (~a fast_core)\n"
          (~r dt-extract #:precision '(= 2))
          (hash-ref ds-meta 'pro_replays)
          (hash-ref ds-meta 'pro_windows)
          (hash-ref ds-meta 'mothman_replays)
          (hash-ref ds-meta 'mothman_wins)
          (hash-ref ds-meta 'mothman_losses)
          (hash-ref ds-meta 'mothman_draws)
          (hash-ref ds-meta 'mothman_windows)
          (hash-ref ds-meta 'cf_windows)
          (hash-ref ds-meta 'pg_scenarios_all)
          (hash-ref ds-meta 'pg_scenarios_fast_core))
  (printf "[RL-DATA] Total AWR windows=~a (train=~a, val=~a | Z=~a T=~a P=~a) | PG scenarios train=~a val=~a\n"
          (+ (length train-set) (length val-set))
          (length train-set) (length val-set)
          (hash-ref rc 'Zerg 0) (hash-ref rc 'Terran 0) (hash-ref rc 'Protoss 0)
          (length pg-tr) (length pg-va))

  (define-values (best-cw prior-val-loss best-val-loss)
    (train-goal-cortex-weights train-set val-set
                               #:pg-train-scenarios pg-tr
                               #:pg-val-scenarios pg-va
                               #:pg-weight pg-weight
                               #:epochs epochs
                               #:lr lr
                               #:l2 l2
                               #:verbose? #t))

  (define prior-mdl (make-prior-only-rl-model))
  (define trained-mdl (cortex-weights->rl-model best-cw "w29_situational_rl"))
  (define fc-115 (filter tactical-pg-scenario-fast-core? all-pg))
  (define tac-p (evaluate-tactical-pg-metrics prior-mdl fc-115))
  (define tac-t (evaluate-tactical-pg-metrics trained-mdl fc-115))
  (define ope-p (evaluate-mothman-offline-rl-metrics prior-mdl mm-all))
  (define ope-t (evaluate-mothman-offline-rl-metrics trained-mdl mm-all))
  (define sit-t (evaluate-situational-curve-neural-alignment trained-mdl))
  (define rel-imp (* 100.0 (/ (- prior-val-loss best-val-loss) (max 1e-9 prior-val-loss))))

  (printf "[RESULT] Held-out Situational AWR BCE: ~a -> ~a (-~a%)\n"
          (~r prior-val-loss #:precision '(= 5))
          (~r best-val-loss #:precision '(= 5))
          (~r rel-imp #:precision '(= 2)))
  (printf "[RESULT] 54-Situation Curve Alignment: ~a/100 (~a/~a passed)\n"
          (hash-ref sit-t 'situational_alignment_score_100)
          (hash-ref sit-t 'situations_passed)
          (hash-ref sit-t 'situations_total))
  (printf "[RESULT] Tactical-115 E[R]: ~a -> ~a | L_PG: ~a -> ~a | Top-1: ~a% -> ~a%\n"
          (hash-ref tac-p 'expected_return)
          (hash-ref tac-t 'expected_return)
          (hash-ref tac-p 'pg_loss)
          (hash-ref tac-t 'pg_loss)
          (hash-ref tac-p 'top1_optimal_action_pct)
          (hash-ref tac-t 'top1_optimal_action_pct))
  (printf "[RESULT] Mothman Live Buffer Doubly-Robust J_DR (~a reps): ~a -> ~a (Delta_J_vs_prior=~a, Delta_J_vs_beh=~a)\n"
          (hash-ref ds-meta 'mothman_replays)
          (hash-ref ope-p 'j_dr_policy)
          (hash-ref ope-t 'j_dr_policy)
          (~r (- (hash-ref ope-t 'j_dr_policy) (hash-ref ope-p 'j_dr_policy)) #:precision '(= 5))
          (hash-ref ope-t 'delta_j_vs_behavior))

  (unless eval-only?
    (define summary
      (format "w29_sit_rl pro_reps=~a mm_reps=~a pg_scens=~a awr_val_bce=~a->~a tac115_er=~a->~a"
              (hash-ref ds-meta 'pro_replays)
              (hash-ref ds-meta 'mothman_replays)
              (hash-ref ds-meta 'pg_scenarios_fast_core)
              (~r prior-val-loss #:precision '(= 5))
              (~r best-val-loss #:precision '(= 5))
              (hash-ref tac-p 'expected_return)
              (hash-ref tac-t 'expected_return)))
    (write-goal-cortex-weights-file! weights-out best-cw summary)
    (printf "[WRITE] Emitted Wave 29 Situational Offline-RL trained weights to ~a\n" weights-out)))
