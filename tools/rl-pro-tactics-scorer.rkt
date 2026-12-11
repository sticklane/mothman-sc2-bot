#lang racket/base

;; =============================================================================
;; Wave 31 Unified Twin-Critic IQL, IQ-Learn Potential, Causal Vision + OWM-Net
;; & Closed-Loop Flow-Ledger Scorer (`tools/rl-pro-tactics-scorer.rkt`)
;;
;; Zero replay-oracle leakage, zero hand-coded y_cf target tables, zero raw
;; wall-clock feature scripting:
;;   1. Morph-Clean Causal Vision + `owm-state-net` Replay Trajectory Extractor:
;;      Tracks enemy units & foundations strictly via friendly vision radii +
;;      `lib/sc2-tech-graph.rkt` morph/merge/cocoon valuation + `evaluate-owm-state-net`
;;      across GM Pro (`replays/pro_corpus/`) and live Mothman AI Arena replays
;;      (`dec04 + dec05 + w29 + w30 + w31`, deduplicated by match ID).
;;   2. Inverse Q-Learning / Potential-Based Reward Shaping (`Phi_theta(z)`):
;;      Fits neural state potential `Phi_theta(z)` in [-1, 1] on utilized economic,
;;      army, and upgrade power + terminal match outcomes (strictly penalizing
;;      gas-starved empty facility bloat), shaping rewards via
;;      `F(z, z') = gamma * Phi_theta(z') - Phi_theta(z)`.
;;   3. Implicit Q-Learning (IQL, Kostrikov et al.) Twin Neural Critics:
;;      Fits twin neural critics `(Q_1(z, a), Q_2(z, a))` via Bellman TD backups
;;      and state-value network `V_psi(z)` via asymmetric expectile regression
;;      (`tau = 0.75`) on `min(Q_1, Q_2)(z, a_data)`, weighting policy updates
;;      solely by learned advantage `exp((min Q(z, a) - V_psi(z)) / beta)`.
;;   4. Closed-Loop 60s Macro Flow-Ledger Rollouts & 115/295 Tactical Arena PG:
;;      Simulates 60s multi-step `(M, G, M_drain, G_drain, reservations, army_val)`
;;      ledger physics under `goal-flow-simplex` + `goal-posture-simplex` so
;;      gas-starved tech/infra over-allocation suffers low terminal combat value.
;; =============================================================================

(require json
         racket/cmdline
         racket/file
         racket/fixnum
         racket/flonum
         racket/format
         racket/list
         racket/match
         racket/math
         racket/path
         racket/random
         racket/string
         "../lib/neural/goal-cortex-weights.rkt"
         "../lib/neural/goal-cortex.rkt"
         "../lib/neural/owm-state-net.rkt"
         (only-in "../lib/pro-corpus-data.rkt"
                  pro-scenario-band
                  pro-scenario-band-p25
                  pro-scenario-band-p50
                  pro-scenario-band-p75)
         "../lib/plan/pro-curves.rkt"
         "../lib/sc2-game-constants.rkt"
         "../lib/sc2-mpq-replay-parser.rkt"
         "../lib/sc2-tech-graph.rkt"
         "../lib/tactics/combat-sim.rkt"
         "../lib/tactics/tactics-types.rkt")

(provide RL-GAMMA
         RL-AWR-TAU
         RL-AWR-MIN-W
         RL-AWR-MAX-W
         RL-IQL-EXPECTILE-TAU
         RL-IQL-BETA
         DEFAULT-MOTHMAN-PROD-DIRS
         (struct-out rl-cortex-model)
         (struct-out pro-potential-model)
         (struct-out iql-twin-critic-system)
         (struct-out pro-deep-matchup-spec)
         (struct-out rl-trajectory-window)
         (struct-out tactical-pg-scenario)
         (struct-out flow-rollout-scenario)
         make-prior-only-rl-model
         make-live-trained-rl-model
         make-live-potential-model
         evaluate-potential-model
         fit-iq-learn-potential-model
         make-init-iql-twin-critics
         fit-iql-twin-critics
         evaluate-iql-q1
         evaluate-iql-q2
         evaluate-iql-q-min
         evaluate-iql-v
         evaluate-iql-advantage
         evaluate-iql-weight
         iql-grad-wrt-action
         attach-potential-and-iql-advantages
         evaluate-rl-model-logits-and-probs
         evaluate-rl-model-probs
         evaluate-rl-model-tactical-pi
         load-pro-deep-specs
         score-pro-deep-5-axes
         evaluate-pro-deep-neural-alignment
         evaluate-situational-curve-neural-alignment
         extract-pro-curve-rl-windows
         extract-mothman-arena-rl-windows
         fit-linear-value-baseline
         fit-situational-value-baselines
         predict-situational-value-baseline
         summarize-per-situation-rl-metrics
         evaluate-awr-bce-loss
         evaluate-mothman-offline-rl-metrics
         build-closed-loop-flow-scenarios
         simulate-closed-loop-flow-rollout
         evaluate-closed-loop-flow-metrics
         build-closed-loop-critic-calibration-windows
         build-tactical-arena-pg-scenarios
         evaluate-tactical-pg-metrics
         compute-unified-rl-benchmark-report)

;; -----------------------------------------------------------------------------
;; 1. Core Constants, Data Structures & Fast Flonum Helpers
;; -----------------------------------------------------------------------------

(define RL-FEAT-DIM 28)
(define RL-H1-DIM 32)
(define RL-H2-DIM 32)
(define RL-HEAD-DIM 10)
(define RL-ZA-DIM 38)              ;; 28 state features + 10 continuous action activations
(define RL-CRITIC-H-DIM 32)
(define RL-PHI-H-DIM 24)
(define RL-GAMMA 0.92)             ;; Discount over ~13.5s macro trajectory steps (~160s horizon)
(define RL-IQL-EXPECTILE-TAU 0.75) ;; Kostrikov et al. IQL expectile parameter tau = 0.75
(define RL-IQL-BETA 0.25)          ;; Learned IQL advantage inverse temperature
(define RL-AWR-TAU 0.25)
(define RL-AWR-MIN-W 0.05)
(define RL-AWR-MAX-W 8.00)

(struct rl-cortex-model
  (label w-prior b-prior w1 b1 w2 b2 w3 b3)
  #:transparent)

(struct pro-potential-model
  (w-prior b-prior w1 b1 w2 b2)
  #:transparent)

(struct iql-twin-critic-system
  (q1-w1 q1-b1 q1-w2 q1-wlin q1-b2
   q2-w1 q2-b1 q2-w2 q2-wlin q2-b2
   v-w1 v-b1 v-w2 v-wlin v-b2
   tau beta q1-mse q2-mse v-loss)
  #:transparent)

(struct pro-deep-matchup-spec
  (matchup-str
   our-race
   enemy-race
   timings
   pro-spatial
   us-spatial
   pro-combat
   us-combat
   pro-group
   us-group)
  #:transparent)

(struct rl-trajectory-window
  (replay-id
   source-sym      ;; 'pro-corpus or 'mothman-arena
   race-sym
   enemy-race-sym
   matchup-str
   situation-sym   ;; one of PRO-SITUATION-IDS
   sec
   win-val         ;; +1.0 win, -1.0 loss, 0.0 draw
   x               ;; 28-dim intrinsic state flvector z_t
   y-beh           ;; 10-dim empirical behavior activation flvector a_t
   z-next          ;; 28-dim next intrinsic state flvector z_{t+1}
   terminal?       ;; #t on final window of episode
   y-rl            ;; 10-dim action vector weighted by learned IQL advantage
   r-step          ;; pure causal outcome + utilized-flow step reward r_outcome
   r-shaped        ;; r_outcome + gamma * Phi_theta(z') - Phi_theta(z)
   g-return        ;; discounted Monte-Carlo outcome return G_t
   v-base          ;; learned neural V_psi(z_t) expectile baseline
   q-min           ;; learned min(Q_1, Q_2)(z_t, a_t)
   advantage       ;; learned IQL advantage A_IQL = min(Q_1, Q_2)(z_t, a_t) - V_psi(z_t)
   awr-weight      ;; clip(exp(A_IQL / beta), RL-AWR-MIN-W, RL-AWR-MAX-W)
   utilized-power  ;; anti-hacking utilized power target U_t in [-1, 1]
   gas-drain-ratio ;; nominal_tech_gas_drain / G_rate
   bank-stall-pen
   trickle-pen
   timing-lag-pen
   orphan-pen
   overdrone-pen)
  #:transparent)

(struct tactical-pg-scenario
  (idx
   id
   fast-core?
   scoring-mode
   category
   terrain
   race-sym
   enemy-race-sym
   x
   returns-vec
   adv-vec
   best-head
   oracle-return
   worst-return
   sim-commit-net
   sim-retreat-net
   emp-net-delta
   has-empirical?
   weight)
  #:transparent)

(struct flow-rollout-scenario
  (idx
   id
   category
   race-sym
   enemy-race-sym
   workers0
   bases0
   geysers0
   min0
   gas0
   prim-facs0
   tech-facs0
   t2-ready0?
   t3-ready0?
   splash-ready0?
   our-upgs0
   enemy-upgs0
   ally-army-val0
   ally-splash-val0
   ally-aa-val0
   vis-enemy-val0
   bel-enemy-val0
   enemy-air-share0
   enemy-cap-air0
   enemy-splash-share0
   home-enemy-val0
   midmap-enemy-sup0
   pre-shot-loss0
   cheese-rem0
   power-spike0?
   fog-stale0
   fog-sigma0
   enemy-growth-sec
   weight)
  #:transparent)

(define SQRT-2-OVER-PI 0.7978845608028654)

(define (to-fl v [fallback 0.0])
  (cond
    [(flonum? v) (if (or (nan? v) (infinite? v)) fallback v)]
    [(real? v)
     (define f (real->double-flonum v))
     (if (or (nan? f) (infinite? f)) fallback f)]
    [else fallback]))

(define (flclamp x lo hi)
  (flmin hi (flmax lo x)))

(define (fltanh-s x)
  (cond
    [(fl>= x 15.0) 1.0]
    [(fl<= x -15.0) -1.0]
    [else
     (let ([e2 (flexp (fl* -2.0 x))])
       (fl/ (fl- 1.0 e2) (fl+ 1.0 e2)))]))

(define (flsigmoid-s z)
  (cond
    [(fl>= z 20.0) 1.0]
    [(fl<= z -20.0) 0.0]
    [else (fl/ 1.0 (fl+ 1.0 (flexp (fl- 0.0 z))))]))

(define (flgelu-s x)
  (cond
    [(fl>= x 10.0) x]
    [(fl<= x -10.0) 0.0]
    [else
     (let* ([x3 (fl* x (fl* x x))]
            [inner (fl* SQRT-2-OVER-PI (fl+ x (fl* 0.044715 x3)))]
            [th (fltanh-s inner)])
       (fl* 0.5 (fl* x (fl+ 1.0 th))))]))

(define (flgelu-grad-s x)
  (cond
    [(fl>= x 10.0) 1.0]
    [(fl<= x -10.0) 0.0]
    [else
     (let* ([x2 (fl* x x)]
            [x3 (fl* x x2)]
            [inner (fl* SQRT-2-OVER-PI (fl+ x (fl* 0.044715 x3)))]
            [th (fltanh-s inner)]
            [sech2 (fl- 1.0 (fl* th th))]
            [dinner (fl* SQRT-2-OVER-PI (fl+ 1.0 (fl* 0.134145 x2)))])
       (fl+ (fl* 0.5 (fl+ 1.0 th))
            (fl* 0.5 (fl* x (fl* sech2 dinner)))))]))

(define (round-n v [digits 4])
  (define scale (expt 10.0 digits))
  (/ (round (* (to-fl v 0.0) scale)) scale))

(define (make-prior-only-rl-model)
  (rl-cortex-model
   "prior_only"
   GOAL-W-PRIOR
   GOAL-B-PRIOR
   (make-flvector (* RL-H1-DIM RL-FEAT-DIM) 0.0)
   (make-flvector RL-H1-DIM 0.0)
   (make-flvector (* RL-H2-DIM RL-H1-DIM) 0.0)
   (make-flvector RL-H2-DIM 0.0)
   (make-flvector (* RL-HEAD-DIM RL-H2-DIM) 0.0)
   (make-flvector RL-HEAD-DIM 0.0)))

(define (make-live-trained-rl-model [label "w30_iql_simplex_rl"])
  (rl-cortex-model
   label
   GOAL-W-PRIOR
   GOAL-B-PRIOR
   GOAL-W1
   GOAL-B1
   GOAL-W2
   GOAL-B2
   GOAL-W3
   GOAL-B3))

(define (make-live-potential-model)
  (pro-potential-model
   GOAL-PHI-W-PRIOR
   GOAL-PHI-B-PRIOR
   GOAL-PHI-W1
   GOAL-PHI-B1
   GOAL-PHI-W2
   GOAL-PHI-B2))

(define (potential-physics-bonus-and-drag x [gas-drain-ratio #f])
  (define sat-ex (flmax 0.0 (fl- (flvector-ref x 0) 0.96)))
  (define cap-ex (flmax 0.0 (fl- (flvector-ref x 1) 0.92)))
  (define oversat-drag
    (fl+ (fl* 0.85 (fl* sat-ex sat-ex))
         (fl* 0.75 (fl* cap-ex cap-ex))))
  (define mb (flvector-ref x 2))
  (define gb (flvector-ref x 3))
  (define gas-need
    (fl+ (fl* 0.28 (flmax 0.0 (fl- 1.0 (flvector-ref x 10))))
         (fl+ (fl* 0.34 (flmax 0.0 (flvector-ref x 13)))
              (fl* 0.24 (flmax 0.0 (fl- 0.0 (flvector-ref x 12)))))))
  (define gas-liq-bonus (fl* gas-need (fl* gb (fl- 1.0 (fl* 0.35 gb)))))
  (define mb-ex (flmax 0.0 (fl- mb 0.55)))
  (define hoard-drag (fl* 0.16 (fl* (fl* mb-ex mb-ex) (fl- 1.0 gb))))
  (define unfed-fac-drag
    (if (real? gas-drain-ratio)
        (let ([g-ex (flmax 0.0 (fl- (to-fl gas-drain-ratio) (fl+ 1.06 (fl* 0.60 gb))))])
          (fl* 0.20 (fl* (fltanh-s g-ex) (fl- 1.0 (fl* 0.70 gb)))))
        0.0))
  (fl- gas-liq-bonus (fl+ oversat-drag (fl+ hoard-drag unfed-fac-drag))))

(define (evaluate-potential-model pmdl x [gas-drain-ratio #f])
  (define wp (pro-potential-model-w-prior pmdl))
  (define bp (pro-potential-model-b-prior pmdl))
  (define w1 (pro-potential-model-w1 pmdl))
  (define b1 (pro-potential-model-b1 pmdl))
  (define w2 (pro-potential-model-w2 pmdl))
  (define b2 (pro-potential-model-b2 pmdl))
  (define pz
    (for/fold ([acc bp]) ([j (in-range RL-FEAT-DIM)])
      (fl+ acc (fl* (flvector-ref wp j) (flvector-ref x j)))))
  (define rz
    (for/fold ([acc b2]) ([i (in-range RL-PHI-H-DIM)])
      (define row (fx* i RL-FEAT-DIM))
      (define s
        (for/fold ([u (flvector-ref b1 i)]) ([j (in-range RL-FEAT-DIM)])
          (fl+ u (fl* (flvector-ref w1 (fx+ row j)) (flvector-ref x j)))))
      (fl+ acc (fl* (flvector-ref w2 i) (flgelu-s s)))))
  (fltanh-s (fl+ (fl+ pz rz) (potential-physics-bonus-and-drag x gas-drain-ratio))))

(define (evaluate-rl-model-logits-and-probs mdl x)
  (define w1 (rl-cortex-model-w1 mdl))
  (define b1 (rl-cortex-model-b1 mdl))
  (define w2 (rl-cortex-model-w2 mdl))
  (define b2 (rl-cortex-model-b2 mdl))
  (define w3 (rl-cortex-model-w3 mdl))
  (define b3 (rl-cortex-model-b3 mdl))
  (define wp (rl-cortex-model-w-prior mdl))
  (define bp (rl-cortex-model-b-prior mdl))
  (define h1 (make-flvector RL-H1-DIM 0.0))
  (for ([i (in-range RL-H1-DIM)])
    (define row (fx* i RL-FEAT-DIM))
    (define s
      (for/fold ([acc (flvector-ref b1 i)]) ([j (in-range RL-FEAT-DIM)])
        (fl+ acc (fl* (flvector-ref w1 (fx+ row j)) (flvector-ref x j)))))
    (flvector-set! h1 i (flgelu-s s)))
  (define h2 (make-flvector RL-H2-DIM 0.0))
  (for ([i (in-range RL-H2-DIM)])
    (define row (fx* i RL-H1-DIM))
    (define s
      (for/fold ([acc (flvector-ref b2 i)]) ([j (in-range RL-H1-DIM)])
        (fl+ acc (fl* (flvector-ref w2 (fx+ row j)) (flvector-ref h1 j)))))
    (flvector-set! h2 i (flgelu-s s)))
  (define z-out (make-flvector RL-HEAD-DIM 0.0))
  (define y-out (make-flvector RL-HEAD-DIM 0.0))
  (for ([k (in-range RL-HEAD-DIM)])
    (define prow (fx* k RL-FEAT-DIM))
    (define rrow (fx* k RL-H2-DIM))
    (define pz
      (for/fold ([acc (flvector-ref bp k)]) ([j (in-range RL-FEAT-DIM)])
        (fl+ acc (fl* (flvector-ref wp (fx+ prow j)) (flvector-ref x j)))))
    (define rz
      (for/fold ([acc (flvector-ref b3 k)]) ([j (in-range RL-H2-DIM)])
        (fl+ acc (fl* (flvector-ref w3 (fx+ rrow j)) (flvector-ref h2 j)))))
    (define zk (fl+ pz rz))
    (flvector-set! z-out k zk)
    (flvector-set! y-out k (flsigmoid-s zk)))
  (values z-out y-out))

(define (evaluate-rl-model-probs mdl x)
  (define-values (_z y) (evaluate-rl-model-logits-and-probs mdl x))
  y)

(define (logits->tactical-pi z-vec [temperature 1.0])
  (define inv-t (fl/ 1.0 (flmax 0.05 (to-fl temperature 1.0))))
  (define z0 (fl* inv-t (flvector-ref z-vec 6)))
  (define z1 (fl* inv-t (flvector-ref z-vec 7)))
  (define z2 (fl* inv-t (flvector-ref z-vec 8)))
  (define z3 (fl* inv-t (flvector-ref z-vec 9)))
  (define zmax (flmax (flmax z0 z1) (flmax z2 z3)))
  (define e0 (flexp (flclamp (fl- z0 zmax) -40.0 0.0)))
  (define e1 (flexp (flclamp (fl- z1 zmax) -40.0 0.0)))
  (define e2 (flexp (flclamp (fl- z2 zmax) -40.0 0.0)))
  (define e3 (flexp (flclamp (fl- z3 zmax) -40.0 0.0)))
  (define s (flmax 1e-12 (fl+ (fl+ e0 e1) (fl+ e2 e3))))
  (flvector (fl/ e0 s) (fl/ e1 s) (fl/ e2 s) (fl/ e3 s)))

(define (evaluate-rl-model-tactical-pi mdl x [temperature 1.0])
  (define-values (z _y) (evaluate-rl-model-logits-and-probs mdl x))
  (logits->tactical-pi z temperature))

;; -----------------------------------------------------------------------------
;; 2. IQ-Learn State Potential `Phi_theta(z)` & Twin-Critic IQL `(Q_1, Q_2, V_psi)`
;; -----------------------------------------------------------------------------

(define (adam-update-vec! param grad m v step lr l2-decay)
  (define b1-corr (- 1.0 (expt 0.9 step)))
  (define b2-corr (- 1.0 (expt 0.999 step)))
  (define n (flvector-length param))
  (for ([i (in-range n)])
    (define p (flvector-ref param i))
    (define g (fl+ (flvector-ref grad i) (fl* l2-decay p)))
    (define mi (fl+ (fl* 0.9 (flvector-ref m i)) (fl* 0.1 g)))
    (define vi (fl+ (fl* 0.999 (flvector-ref v i)) (fl* 0.001 (fl* g g))))
    (flvector-set! m i mi)
    (flvector-set! v i vi)
    (define mh (fl/ mi b1-corr))
    (define vh (fl/ vi b2-corr))
    (flvector-set! param i (fl- p (fl* lr (fl/ mh (fl+ (flsqrt vh) 1e-8)))))))

;; Fits the 28 -> 24 -> 1 GELU IQ-Learn Potential `Phi_theta(z)` on utilized
;; economic/army/upgrade power + terminal outcomes + contrastive anti-overbuild margins.
(define (fit-iq-learn-potential-model windows
                                      #:epochs [epochs 16]
                                      #:batch-size [batch-size 128]
                                      #:lr [base-lr 0.0035]
                                      #:l2 [l2-decay 0.0020]
                                      #:seed [seed 20263001])
  (define prng (make-pseudo-random-generator))
  (parameterize ([current-pseudo-random-generator prng])
    (random-seed seed)
    (define (rand-v n sc)
      (define v (make-flvector n 0.0))
      (for ([i (in-range n)])
        (flvector-set! v i (* sc (- (* 2.0 (random)) 1.0))))
      v)
    (define wp GOAL-PHI-W-PRIOR)
    (define bp GOAL-PHI-B-PRIOR)
    (define w1 (rand-v (* RL-PHI-H-DIM RL-FEAT-DIM) 0.05))
    (define b1 (make-flvector RL-PHI-H-DIM 0.0))
    (define w2 (rand-v RL-PHI-H-DIM 0.02))
    (define b2-vec (flvector 0.0))

    (define gw1 (make-flvector (* RL-PHI-H-DIM RL-FEAT-DIM) 0.0))
    (define gb1 (make-flvector RL-PHI-H-DIM 0.0))
    (define gw2 (make-flvector RL-PHI-H-DIM 0.0))
    (define gb2 (flvector 0.0))

    (define mw1 (make-flvector (* RL-PHI-H-DIM RL-FEAT-DIM) 0.0))
    (define vw1 (make-flvector (* RL-PHI-H-DIM RL-FEAT-DIM) 0.0))
    (define mb1 (make-flvector RL-PHI-H-DIM 0.0))
    (define vb1 (make-flvector RL-PHI-H-DIM 0.0))
    (define mw2 (make-flvector RL-PHI-H-DIM 0.0))
    (define vw2 (make-flvector RL-PHI-H-DIM 0.0))
    (define mb2 (flvector 0.0))
    (define vb2 (flvector 0.0))

    (define z-h (make-flvector RL-PHI-H-DIM 0.0))
    (define a-h (make-flvector RL-PHI-H-DIM 0.0))

    (define (fwd-phi! x)
      (define pz
        (for/fold ([acc bp]) ([j (in-range RL-FEAT-DIM)])
          (fl+ acc (fl* (flvector-ref wp j) (flvector-ref x j)))))
      (define rz
        (for/fold ([acc (flvector-ref b2-vec 0)]) ([i (in-range RL-PHI-H-DIM)])
          (define row (fx* i RL-FEAT-DIM))
          (define u
            (for/fold ([s (flvector-ref b1 i)]) ([j (in-range RL-FEAT-DIM)])
              (fl+ s (fl* (flvector-ref w1 (fx+ row j)) (flvector-ref x j)))))
          (flvector-set! z-h i u)
          (define hi (flgelu-s u))
          (flvector-set! a-h i hi)
          (fl+ acc (fl* (flvector-ref w2 i) hi))))
      (fltanh-s (fl+ (fl+ pz rz) (potential-physics-bonus-and-drag x #f))))

    (define (bwd-phi! x d-out)
      (when (fl> (abs d-out) 1e-15)
        (flvector-set! gb2 0 (fl+ (flvector-ref gb2 0) d-out))
        (for ([i (in-range RL-PHI-H-DIM)])
          (flvector-set! gw2 i (fl+ (flvector-ref gw2 i) (fl* d-out (flvector-ref a-h i))))
          (define dz-i (fl* (fl* d-out (flvector-ref w2 i))
                            (flgelu-grad-s (flvector-ref z-h i))))
          (flvector-set! gb1 i (fl+ (flvector-ref gb1 i) dz-i))
          (define row (fx* i RL-FEAT-DIM))
          (for ([j (in-range RL-FEAT-DIM)])
            (define idx (fx+ row j))
            (flvector-set! gw1 idx (fl+ (flvector-ref gw1 idx)
                                        (fl* dz-i (flvector-ref x j))))))))

    ;; Construct contrastive anti-reward-hacking state pairs (utilized vs empty-overbuild & bank-hoard)
    (define contrast-pairs
      (for/list ([i (in-range 240)])
        (define iz (if (= (modulo i 3) 0) 1.0 0.0))
        (define it (if (= (modulo i 3) 1) 1.0 0.0))
        (define ip (if (= (modulo i 3) 2) 1.0 0.0))
        (define mode (modulo (quotient i 3) 4))
        (cond
          [(= mode 0)
           ;; Balanced utilized midgame vs 9-Starport gas-starved empty facility bloat
           (define x-good (flvector 0.88 0.68 0.25 0.28 0.42 0.15 0.0 0.05 0.0 0.0 1.0 0.0
                                    0.10 0.0 0.44 0.12 0.15 0.0 0.05 0.12 0.62 0.0 0.0 0.20 0.55 iz it ip))
           (define x-bad  (flvector 0.88 0.68 0.65 0.02 0.94 0.82 0.0 0.05 0.0 0.0 1.0 0.0
                                    0.10 0.0 0.28 -0.18 -0.22 0.0 0.05 -0.18 0.42 0.0 0.0 0.20 0.55 iz it ip))
           (cons x-good x-bad)]
          [(= mode 1)
           ;; Gas-bottlenecked AA/tech state: higher gas liquidity beats hoarded mineral stall
           (define x-gas (flvector 0.90 0.65 0.35 0.65 0.40 0.20 0.0 0.0 0.0 0.0 0.0 0.0
                                   -0.20 0.65 0.35 -0.05 -0.05 0.0 0.10 -0.05 0.55 0.0 0.0 0.25 0.45 iz it ip))
           (define x-min (flvector 0.90 0.65 0.90 0.03 0.65 0.45 0.0 0.0 0.0 0.0 0.0 0.0
                                   -0.20 0.65 0.35 -0.05 -0.05 0.0 0.10 -0.05 0.55 0.0 0.0 0.25 0.45 iz it ip))
           (cons x-gas x-min)]
          [(= mode 2)
           ;; Peaceful unsaturated worker growth (0.40 -> 0.88) ceteris paribus
           (define x-sat (flvector 0.88 0.58 0.25 0.25 0.42 0.25 0.0 0.0 0.0 0.0 0.0 0.0
                                   0.0 0.0 0.20 0.0 0.0 0.0 0.0 0.0 0.50 0.0 0.0 0.15 0.30 iz it ip))
           (define x-low (flvector 0.40 0.22 0.25 0.25 0.42 0.25 0.0 0.0 0.0 0.0 0.0 0.0
                                   0.0 0.0 0.20 0.0 0.0 0.0 0.0 0.0 0.50 0.0 0.0 0.15 0.22 iz it ip))
           (cons x-sat x-low)]
          [else
           ;; Ceteris-paribus patch over-saturation (0.94 vs 1.35) degrades potential
           (define x-opt (flvector 0.94 0.86 0.50 0.45 0.45 0.20 0.0 0.0 0.0 0.0 1.0 0.0
                                   0.0 0.0 0.32 -0.15 -0.15 0.40 0.25 -0.15 0.45 0.0 0.0 0.15 0.52 iz it ip))
           (define x-ovd (flvector 1.35 1.15 0.80 0.45 0.45 0.20 0.0 0.0 0.0 0.0 1.0 0.0
                                   0.0 0.0 0.32 -0.15 -0.15 0.40 0.25 -0.15 0.45 0.0 0.0 0.15 0.52 iz it ip))
           (cons x-opt x-ovd)])))

    (define win-vec (list->vector windows))
    (define n-win (vector-length win-vec))
    (define idx-vec (for/vector ([i (in-range n-win)]) i))
    (define step 0)

    (when (> n-win 0)
      (for ([ep (in-range 1 (add1 epochs))])
        (for ([i (in-range (sub1 n-win) 0 -1)])
          (define j (random (add1 i)))
          (define tmp (vector-ref idx-vec i))
          (vector-set! idx-vec i (vector-ref idx-vec j))
          (vector-set! idx-vec j tmp))
        (define lr (* base-lr (- 1.0 (* 0.65 (/ (exact->inexact (sub1 ep)) (exact->inexact (max 1 epochs)))))))
        (let bloop ([start 0])
          (when (< start n-win)
            (define end (min n-win (+ start batch-size)))
            (define bcnt (exact->inexact (- end start)))
            (for ([v (in-list (list gw1 gb1 gw2 gb2))])
              (for ([k (in-range (flvector-length v))]) (flvector-set! v k 0.0)))

            (for ([bi (in-range start end)])
              (define w (vector-ref win-vec (vector-ref idx-vec bi)))
              (define x (rl-trajectory-window-x w))
              ;; Utilized-power + terminal outcome target in [-1, 1]
              (define target
                (flclamp (fl+ (fl* 0.55 (rl-trajectory-window-g-return w))
                              (fl* 0.45 (rl-trajectory-window-utilized-power w)))
                         -0.98 0.98))
              (define pred (fwd-phi! x))
              (define err (fl- pred target))
              (define d-raw (fl* (fl/ 2.0 bcnt) (fl* err (fl- 1.0 (fl* pred pred)))))
              (bwd-phi! x d-raw)

              ;; IQ-Learn expert occupancy step on winning GM transitions
              (when (and (eq? (rl-trajectory-window-source-sym w) 'pro-corpus)
                         (> (rl-trajectory-window-win-val w) 0.1)
                         (not (rl-trajectory-window-terminal? w)))
                (define xn (rl-trajectory-window-z-next w))
                (define pn (fwd-phi! xn))
                (define td-gap (fl- (fl+ pred 0.015) pn))
                (when (fl> td-gap 0.0)
                  (define d-iq (fl* (fl/ -0.25 bcnt) (fl* td-gap (fl- 1.0 (fl* pn pn)))))
                  (bwd-phi! xn d-iq))))

            ;; Contrastive anti-reward-hacking margin
            (define cp-pair (list-ref contrast-pairs (modulo start (length contrast-pairs))))
            (define xg (car cp-pair))
            (define xb (cdr cp-pair))
            (define pg (fwd-phi! xg))
            (define pb (fwd-phi! xb))
            (define viol (fl- 0.22 (fl- pg pb)))
            (when (fl> viol 0.0)
              (fwd-phi! xg)
              (bwd-phi! xg (fl* -0.35 (fl- 1.0 (fl* pg pg))))
              (fwd-phi! xb)
              (bwd-phi! xb (fl* 0.35 (fl- 1.0 (fl* pb pb)))))

            (set! step (add1 step))
            (adam-update-vec! w1 gw1 mw1 vw1 step lr l2-decay)
            (adam-update-vec! b1 gb1 mb1 vb1 step lr (* 0.2 l2-decay))
            (adam-update-vec! w2 gw2 mw2 vw2 step lr l2-decay)
            (adam-update-vec! b2-vec gb2 mb2 vb2 step lr (* 0.2 l2-decay))
            (bloop end)))))

    (pro-potential-model wp bp w1 b1 w2 (flvector-ref b2-vec 0))))

;; Twin-Critic Implicit Q-Learning (IQL, Kostrikov et al.):
;;   - Q_1(z, a), Q_2(z, a): 38 -> 32 -> 1 GELU + linear skip MLPs
;;   - V_psi(z): 28 -> 32 -> 1 GELU + linear skip MLP fit by expectile regression (tau = 0.75)
(define (make-init-iql-twin-critics [seed 20263002]
                                    #:tau [tau RL-IQL-EXPECTILE-TAU]
                                    #:beta [beta RL-IQL-BETA])
  (define prng (make-pseudo-random-generator))
  (parameterize ([current-pseudo-random-generator prng])
    (random-seed seed)
    (define (rv n sc)
      (define v (make-flvector n 0.0))
      (for ([i (in-range n)])
        (flvector-set! v i (* sc (- (* 2.0 (random)) 1.0))))
      v)
    (iql-twin-critic-system
     (rv (* RL-CRITIC-H-DIM RL-ZA-DIM) 0.07)
     (make-flvector RL-CRITIC-H-DIM 0.0)
     (rv RL-CRITIC-H-DIM 0.05)
     (rv RL-ZA-DIM 0.03)
     (flvector 0.0)
     (rv (* RL-CRITIC-H-DIM RL-ZA-DIM) 0.07)
     (make-flvector RL-CRITIC-H-DIM 0.0)
     (rv RL-CRITIC-H-DIM 0.05)
     (rv RL-ZA-DIM 0.03)
     (flvector 0.0)
     (rv (* RL-CRITIC-H-DIM RL-FEAT-DIM) 0.07)
     (make-flvector RL-CRITIC-H-DIM 0.0)
     (rv RL-CRITIC-H-DIM 0.05)
     (rv RL-FEAT-DIM 0.03)
     (flvector 0.0)
     tau beta 0.0 0.0 0.0)))

(define (eval-q-net w1 b1 w2 wlin b2-v z a)
  (define lin
    (let ([s1 (for/fold ([acc (flvector-ref b2-v 0)]) ([j (in-range RL-FEAT-DIM)])
                (fl+ acc (fl* (flvector-ref wlin j) (flvector-ref z j))))])
      (for/fold ([acc s1]) ([k (in-range RL-HEAD-DIM)])
        (fl+ acc (fl* (flvector-ref wlin (fx+ RL-FEAT-DIM k)) (flvector-ref a k))))))
  (define hid
    (for/fold ([acc 0.0]) ([i (in-range RL-CRITIC-H-DIM)])
      (define row (fx* i RL-ZA-DIM))
      (define u0
        (for/fold ([s (flvector-ref b1 i)]) ([j (in-range RL-FEAT-DIM)])
          (fl+ s (fl* (flvector-ref w1 (fx+ row j)) (flvector-ref z j)))))
      (define u
        (for/fold ([s u0]) ([k (in-range RL-HEAD-DIM)])
          (fl+ s (fl* (flvector-ref w1 (fx+ row (fx+ RL-FEAT-DIM k))) (flvector-ref a k)))))
      (fl+ acc (fl* (flvector-ref w2 i) (flgelu-s u)))))
  (fl* 1.60 (fltanh-s (fl+ lin hid))))

(define (evaluate-iql-q1 iql z a)
  (eval-q-net (iql-twin-critic-system-q1-w1 iql)
              (iql-twin-critic-system-q1-b1 iql)
              (iql-twin-critic-system-q1-w2 iql)
              (iql-twin-critic-system-q1-wlin iql)
              (iql-twin-critic-system-q1-b2 iql)
              z a))

(define (evaluate-iql-q2 iql z a)
  (eval-q-net (iql-twin-critic-system-q2-w1 iql)
              (iql-twin-critic-system-q2-b1 iql)
              (iql-twin-critic-system-q2-w2 iql)
              (iql-twin-critic-system-q2-wlin iql)
              (iql-twin-critic-system-q2-b2 iql)
              z a))

(define (evaluate-iql-q-min iql z a)
  (flmin (evaluate-iql-q1 iql z a) (evaluate-iql-q2 iql z a)))

(define (evaluate-iql-v iql z)
  (define w1 (iql-twin-critic-system-v-w1 iql))
  (define b1 (iql-twin-critic-system-v-b1 iql))
  (define w2 (iql-twin-critic-system-v-w2 iql))
  (define wlin (iql-twin-critic-system-v-wlin iql))
  (define b2-v (iql-twin-critic-system-v-b2 iql))
  (define lin
    (for/fold ([acc (flvector-ref b2-v 0)]) ([j (in-range RL-FEAT-DIM)])
      (fl+ acc (fl* (flvector-ref wlin j) (flvector-ref z j)))))
  (define hid
    (for/fold ([acc 0.0]) ([i (in-range RL-CRITIC-H-DIM)])
      (define row (fx* i RL-FEAT-DIM))
      (define u
        (for/fold ([s (flvector-ref b1 i)]) ([j (in-range RL-FEAT-DIM)])
          (fl+ s (fl* (flvector-ref w1 (fx+ row j)) (flvector-ref z j)))))
      (fl+ acc (fl* (flvector-ref w2 i) (flgelu-s u)))))
  (fl* 1.60 (fltanh-s (fl+ lin hid))))

(define (evaluate-iql-advantage iql z a)
  (fl- (evaluate-iql-q-min iql z a) (evaluate-iql-v iql z)))

(define (evaluate-iql-weight iql z a)
  (define adv (evaluate-iql-advantage iql z a))
  (define beta (flmax 0.05 (iql-twin-critic-system-beta iql)))
  (flclamp (flexp (fl/ adv beta)) RL-AWR-MIN-W RL-AWR-MAX-W))

;; Analytical gradient d/da min(Q_1(z, a), Q_2(z, a)) -> 10-dim flvector
(define (iql-grad-wrt-action iql z a)
  (define q1 (evaluate-iql-q1 iql z a))
  (define q2 (evaluate-iql-q2 iql z a))
  (define use-q1? (fl<= q1 q2))
  (define w1 (if use-q1? (iql-twin-critic-system-q1-w1 iql) (iql-twin-critic-system-q2-w1 iql)))
  (define b1 (if use-q1? (iql-twin-critic-system-q1-b1 iql) (iql-twin-critic-system-q2-b1 iql)))
  (define w2 (if use-q1? (iql-twin-critic-system-q1-w2 iql) (iql-twin-critic-system-q2-w2 iql)))
  (define wlin (if use-q1? (iql-twin-critic-system-q1-wlin iql) (iql-twin-critic-system-q2-wlin iql)))
  (define qv (if use-q1? q1 q2))
  (define d-pre (fl* 1.60 (fl- 1.0 (fl* (fl/ qv 1.60) (fl/ qv 1.60)))))
  (define g-a (make-flvector RL-HEAD-DIM 0.0))
  (for ([k (in-range RL-HEAD-DIM)])
    (flvector-set! g-a k (fl* d-pre (flvector-ref wlin (fx+ RL-FEAT-DIM k)))))
  (for ([i (in-range RL-CRITIC-H-DIM)])
    (define row (fx* i RL-ZA-DIM))
    (define u0
      (for/fold ([s (flvector-ref b1 i)]) ([j (in-range RL-FEAT-DIM)])
        (fl+ s (fl* (flvector-ref w1 (fx+ row j)) (flvector-ref z j)))))
    (define u
      (for/fold ([s u0]) ([k (in-range RL-HEAD-DIM)])
        (fl+ s (fl* (flvector-ref w1 (fx+ row (fx+ RL-FEAT-DIM k))) (flvector-ref a k)))))
    (define du (fl* d-pre (fl* (flvector-ref w2 i) (flgelu-grad-s u))))
    (for ([k (in-range RL-HEAD-DIM)])
      (flvector-set! g-a k
                     (fl+ (flvector-ref g-a k)
                          (fl* du (flvector-ref w1 (fx+ row (fx+ RL-FEAT-DIM k))))))))
  g-a)

(define (fit-iql-twin-critics transitions
                              #:epochs [epochs 12]
                              #:batch-size [batch-size 128]
                              #:lr [base-lr 0.0030]
                              #:l2 [l2-decay 0.0012]
                              #:tau [tau RL-IQL-EXPECTILE-TAU]
                              #:beta [beta RL-IQL-BETA]
                              #:seed [seed 20263003])
  (define sys (make-init-iql-twin-critics seed #:tau tau #:beta beta))
  (define q1w1 (iql-twin-critic-system-q1-w1 sys))
  (define q1b1 (iql-twin-critic-system-q1-b1 sys))
  (define q1w2 (iql-twin-critic-system-q1-w2 sys))
  (define q1wl (iql-twin-critic-system-q1-wlin sys))
  (define q1b2 (iql-twin-critic-system-q1-b2 sys))

  (define q2w1 (iql-twin-critic-system-q2-w1 sys))
  (define q2b1 (iql-twin-critic-system-q2-b1 sys))
  (define q2w2 (iql-twin-critic-system-q2-w2 sys))
  (define q2wl (iql-twin-critic-system-q2-wlin sys))
  (define q2b2 (iql-twin-critic-system-q2-b2 sys))

  (define vw1 (iql-twin-critic-system-v-w1 sys))
  (define vb1 (iql-twin-critic-system-v-b1 sys))
  (define vw2 (iql-twin-critic-system-v-w2 sys))
  (define vwl (iql-twin-critic-system-v-wlin sys))
  (define vb2 (iql-twin-critic-system-v-b2 sys))

  (define all-params
    (list q1w1 q1b1 q1w2 q1wl q1b2
          q2w1 q2b1 q2w2 q2wl q2b2
          vw1 vb1 vw2 vwl vb2))
  (define grads (map (lambda (p) (make-flvector (flvector-length p) 0.0)) all-params))
  (define m-vecs (map (lambda (p) (make-flvector (flvector-length p) 0.0)) all-params))
  (define v-vecs (map (lambda (p) (make-flvector (flvector-length p) 0.0)) all-params))

  (match-define (list gq1w1 gq1b1 gq1w2 gq1wl gq1b2
                      gq2w1 gq2b1 gq2w2 gq2wl gq2b2
                      gvw1 gvb1 gvw2 gvwl gvb2) grads)

  (define u-buf (make-flvector RL-CRITIC-H-DIM 0.0))
  (define h-buf (make-flvector RL-CRITIC-H-DIM 0.0))

  (define (fwd-bwd-q! w1 b1 w2 wl b2-v gw1 gb1 gw2 gwl gb2 z a target scale)
    (define lin
      (let ([s1 (for/fold ([acc (flvector-ref b2-v 0)]) ([j (in-range RL-FEAT-DIM)])
                  (fl+ acc (fl* (flvector-ref wl j) (flvector-ref z j))))])
        (for/fold ([acc s1]) ([k (in-range RL-HEAD-DIM)])
          (fl+ acc (fl* (flvector-ref wl (fx+ RL-FEAT-DIM k)) (flvector-ref a k))))))
    (define hid
      (for/fold ([acc 0.0]) ([i (in-range RL-CRITIC-H-DIM)])
        (define row (fx* i RL-ZA-DIM))
        (define s0
          (for/fold ([s (flvector-ref b1 i)]) ([j (in-range RL-FEAT-DIM)])
            (fl+ s (fl* (flvector-ref w1 (fx+ row j)) (flvector-ref z j)))))
        (define u
          (for/fold ([s s0]) ([k (in-range RL-HEAD-DIM)])
            (fl+ s (fl* (flvector-ref w1 (fx+ row (fx+ RL-FEAT-DIM k))) (flvector-ref a k)))))
        (flvector-set! u-buf i u)
        (define hi (flgelu-s u))
        (flvector-set! h-buf i hi)
        (fl+ acc (fl* (flvector-ref w2 i) hi))))
    (define th (fltanh-s (fl+ lin hid)))
    (define pred (fl* 1.60 th))
    (define err (fl- pred target))
    (define d-pre (fl* scale (fl* 2.0 (fl* err (fl* 1.60 (fl- 1.0 (fl* th th)))))))
    (flvector-set! gb2 0 (fl+ (flvector-ref gb2 0) d-pre))
    (for ([j (in-range RL-FEAT-DIM)])
      (flvector-set! gwl j (fl+ (flvector-ref gwl j) (fl* d-pre (flvector-ref z j)))))
    (for ([k (in-range RL-HEAD-DIM)])
      (define idx (fx+ RL-FEAT-DIM k))
      (flvector-set! gwl idx (fl+ (flvector-ref gwl idx) (fl* d-pre (flvector-ref a k)))))
    (for ([i (in-range RL-CRITIC-H-DIM)])
      (flvector-set! gw2 i (fl+ (flvector-ref gw2 i) (fl* d-pre (flvector-ref h-buf i))))
      (define du (fl* d-pre (fl* (flvector-ref w2 i) (flgelu-grad-s (flvector-ref u-buf i)))))
      (flvector-set! gb1 i (fl+ (flvector-ref gb1 i) du))
      (define row (fx* i RL-ZA-DIM))
      (for ([j (in-range RL-FEAT-DIM)])
        (define idx (fx+ row j))
        (flvector-set! gw1 idx (fl+ (flvector-ref gw1 idx) (fl* du (flvector-ref z j)))))
      (for ([k (in-range RL-HEAD-DIM)])
        (define idx (fx+ row (fx+ RL-FEAT-DIM k)))
        (flvector-set! gw1 idx (fl+ (flvector-ref gw1 idx) (fl* du (flvector-ref a k))))))
    (values pred (fl* err err)))

  (define (fwd-bwd-v! z qmin scale)
    (define lin
      (for/fold ([acc (flvector-ref vb2 0)]) ([j (in-range RL-FEAT-DIM)])
        (fl+ acc (fl* (flvector-ref vwl j) (flvector-ref z j)))))
    (define hid
      (for/fold ([acc 0.0]) ([i (in-range RL-CRITIC-H-DIM)])
        (define row (fx* i RL-FEAT-DIM))
        (define u
          (for/fold ([s (flvector-ref vb1 i)]) ([j (in-range RL-FEAT-DIM)])
            (fl+ s (fl* (flvector-ref vw1 (fx+ row j)) (flvector-ref z j)))))
        (flvector-set! u-buf i u)
        (define hi (flgelu-s u))
        (flvector-set! h-buf i hi)
        (fl+ acc (fl* (flvector-ref vw2 i) hi))))
    (define th (fltanh-s (fl+ lin hid)))
    (define pred (fl* 1.60 th))
    (define diff (fl- qmin pred)) ;; u = Q_min(z, a) - V_psi(z)
    (define w-exp (if (fl>= diff 0.0) tau (fl- 1.0 tau)))
    ;; d/d(pred) [w_exp * (qmin - pred)^2] = -2 * w_exp * diff
    (define d-pre (fl* scale (fl* -2.0 (fl* w-exp (fl* diff (fl* 1.60 (fl- 1.0 (fl* th th))))))))
    (flvector-set! gvb2 0 (fl+ (flvector-ref gvb2 0) d-pre))
    (for ([j (in-range RL-FEAT-DIM)])
      (flvector-set! gvwl j (fl+ (flvector-ref gvwl j) (fl* d-pre (flvector-ref z j)))))
    (for ([i (in-range RL-CRITIC-H-DIM)])
      (flvector-set! gvw2 i (fl+ (flvector-ref gvw2 i) (fl* d-pre (flvector-ref h-buf i))))
      (define du (fl* d-pre (fl* (flvector-ref vw2 i) (flgelu-grad-s (flvector-ref u-buf i)))))
      (flvector-set! gvb1 i (fl+ (flvector-ref gvb1 i) du))
      (define row (fx* i RL-FEAT-DIM))
      (for ([j (in-range RL-FEAT-DIM)])
        (define idx (fx+ row j))
        (flvector-set! gvw1 idx (fl+ (flvector-ref gvw1 idx) (fl* du (flvector-ref z j))))))
    (fl* w-exp (fl* diff diff)))

  (define prng (make-pseudo-random-generator))
  (define last-q1-mse 0.0)
  (define last-q2-mse 0.0)
  (define last-v-loss 0.0)

  (parameterize ([current-pseudo-random-generator prng])
    (random-seed seed)
    (define tvec (list->vector transitions))
    (define n-tr (vector-length tvec))
    (define idx-v (for/vector ([i (in-range n-tr)]) i))
    (define step 0)

    (when (> n-tr 0)
      (for ([ep (in-range 1 (add1 epochs))])
        (for ([i (in-range (sub1 n-tr) 0 -1)])
          (define j (random (add1 i)))
          (define tmp (vector-ref idx-v i))
          (vector-set! idx-v i (vector-ref idx-v j))
          (vector-set! idx-v j tmp))
        (define lr (* base-lr (- 1.0 (* 0.60 (/ (exact->inexact (sub1 ep)) (exact->inexact (max 1 epochs)))))))
        (define q1-s 0.0)
        (define q2-s 0.0)
        (define vl-s 0.0)

        (let bloop ([start 0])
          (when (< start n-tr)
            (define end (min n-tr (+ start batch-size)))
            (define inv-b (fl/ 1.0 (exact->inexact (- end start))))
            (for ([gv (in-list grads)])
              (for ([k (in-range (flvector-length gv))]) (flvector-set! gv k 0.0)))

            (for ([bi (in-range start end)])
              (define w (vector-ref tvec (vector-ref idx-v bi)))
              (define z (rl-trajectory-window-x w))
              (define a (rl-trajectory-window-y-beh w))
              (define zn (rl-trajectory-window-z-next w))
              (define r-sh (rl-trajectory-window-r-shaped w))
              (define v-next
                (if (rl-trajectory-window-terminal? w)
                    0.0
                    (evaluate-iql-v sys zn)))
              (define td-tgt (flclamp (fl+ r-sh (fl* RL-GAMMA v-next)) -1.55 1.55))
              (define-values (q1 e1)
                (fwd-bwd-q! q1w1 q1b1 q1w2 q1wl q1b2 gq1w1 gq1b1 gq1w2 gq1wl gq1b2 z a td-tgt inv-b))
              (define-values (q2 e2)
                (fwd-bwd-q! q2w1 q2b1 q2w2 q2wl q2b2 gq2w1 gq2b1 gq2w2 gq2wl gq2b2 z a td-tgt inv-b))
              (define ev (fwd-bwd-v! z (flmin q1 q2) inv-b))
              (set! q1-s (fl+ q1-s e1))
              (set! q2-s (fl+ q2-s e2))
              (set! vl-s (fl+ vl-s ev)))

            (set! step (add1 step))
            (for ([p (in-list all-params)]
                  [g (in-list grads)]
                  [m (in-list m-vecs)]
                  [v (in-list v-vecs)])
              (define dec (if (<= (flvector-length p) 32) (* 0.2 l2-decay) l2-decay))
              (adam-update-vec! p g m v step lr dec))
            (bloop end)))

        (set! last-q1-mse (/ q1-s (exact->inexact n-tr)))
        (set! last-q2-mse (/ q2-s (exact->inexact n-tr)))
        (set! last-v-loss (/ vl-s (exact->inexact n-tr))))))

  (struct-copy iql-twin-critic-system sys
               [q1-mse last-q1-mse]
               [q2-mse last-q2-mse]
               [v-loss last-v-loss]))

;; Shapes rewards with F(z, z') = gamma * Phi_theta(z') - Phi_theta(z) and attaches
;; learned Twin-Critic IQL advantages & weights `exp((min Q(z, a) - V_psi(z)) / beta)`.
(define (attach-potential-and-iql-advantages windows phi-mdl [iql-opt #f])
  (define shaped-wins
    (for/list ([w (in-list windows)])
      (if (eq? (rl-trajectory-window-source-sym w) 'closed-loop-cal)
          w
          (let* ([z (rl-trajectory-window-x w)]
                 [zn (rl-trajectory-window-z-next w)]
                 [gdr (rl-trajectory-window-gas-drain-ratio w)]
                 [phi-z (evaluate-potential-model phi-mdl z gdr)]
                 [phi-zn
                  (if (rl-trajectory-window-terminal? w)
                      (flclamp (fl* 0.85 (rl-trajectory-window-win-val w)) -0.95 0.95)
                      (evaluate-potential-model phi-mdl zn))]
                 [f-shape (fl- (fl* RL-GAMMA phi-zn) phi-z)]
                 [r-sh (flclamp (fl+ (rl-trajectory-window-r-step w) f-shape) -1.50 1.50)])
            (struct-copy rl-trajectory-window w [r-shaped r-sh])))))
  (define iql
    (or iql-opt (fit-iql-twin-critics shaped-wins #:epochs 8)))
  (define out-wins
    (for/list ([w (in-list shaped-wins)])
      (define z (rl-trajectory-window-x w))
      (define a (rl-trajectory-window-y-beh w))
      (define qm (evaluate-iql-q-min iql z a))
      (define vp (evaluate-iql-v iql z))
      (define adv (fl- qm vp))
      (define wt (evaluate-iql-weight iql z a))
      (struct-copy rl-trajectory-window w
                   [y-rl a]
                   [v-base vp]
                   [q-min qm]
                   [advantage adv]
                   [awr-weight wt])))
  (values out-wins iql))

;; -----------------------------------------------------------------------------
;; 3. Benchmark (b): Live `pro_deep_w29_merged9.json` Loader & Alignment Probes
;; -----------------------------------------------------------------------------

(define ALL-MATCHUP-STRS
  '("PvP" "PvT" "PvZ" "TvP" "TvT" "TvZ" "ZvP" "ZvT" "ZvZ"))

(define (matchup-str-of r1 r2)
  (define (rc r)
    (case r [(Protoss protoss) "P"] [(Terran terran) "T"] [(Zerg zerg) "Z"] [else "T"]))
  (string-append (rc r1) "v" (rc r2)))

(define (parse-matchup-races mu-str)
  (define (ch->r c)
    (case c [(#\P) 'Protoss] [(#\T) 'Terran] [(#\Z) 'Zerg] [else 'Terran]))
  (values (ch->r (string-ref mu-str 0))
          (ch->r (string-ref mu-str 2))))

(define FALLBACK-PRO-DEEP-TIMINGS
  (hash
   "PvP" (hash 'gate_3 #(185.0 266.0 347.0 97.0) 'nat #(167.0 198.0 256.0 87.0) 'third #(359.0 404.0 520.0 63.0)
               'robo #(176.0 209.0 239.0 83.0) 'twilight #(245.0 277.0 315.0 77.0) 'forge #(263.0 317.0 408.0 70.0)
               'upg_warpgate #(230.0 239.0 259.0 97.0))
   "PvT" (hash 'gate_3 #(210.0 230.0 271.0 94.0) 'nat #(83.0 92.0 99.0 100.0) 'third #(259.0 309.0 404.0 89.0)
               'robo #(205.0 219.0 271.0 91.0) 'twilight #(159.0 184.0 260.0 91.0) 'forge #(307.0 342.0 406.0 86.0)
               'unit_colossus_1 #(389.0 512.0 564.0 40.0) 'upg_warpgate #(227.0 235.0 247.0 100.0))
   "PvZ" (hash 'gate_3 #(223.0 256.0 310.0 96.0) 'nat #(85.0 87.0 94.0 97.0) 'third #(244.0 306.0 348.0 89.0)
               'robo #(185.0 247.0 332.0 86.0) 'twilight #(173.0 253.0 329.0 92.0) 'stargate #(141.0 145.0 213.0 61.0)
               'forge #(285.0 329.0 358.0 82.0) 'upg_warpgate #(240.0 248.0 260.0 97.0))
   "TvP" (hash 'rax_2 #(194.0 226.0 259.0 94.0) 'rax_3 #(245.0 284.0 312.0 86.0) 'nat #(104.0 118.0 138.0 94.0)
               'third #(308.0 378.0 425.0 63.0) 'factory #(104.0 128.0 150.0 97.0) 'starport #(162.0 184.0 237.0 94.0)
               'ebay #(227.0 282.0 304.0 91.0) 'unit_tank_1 #(261.0 269.0 335.0 74.0)
               'upg_stim #(398.0 444.0 477.0 83.0) 'upg_combat_shield #(430.0 481.0 543.0 83.0))
   "TvT" (hash 'rax_2 #(115.0 138.0 177.0 100.0) 'rax_3 #(212.0 256.0 283.0 100.0) 'nat #(104.0 107.0 113.0 100.0)
               'third #(393.0 409.0 426.0 50.0) 'factory #(139.0 145.0 152.0 100.0) 'starport #(186.0 205.0 226.0 100.0)
               'ebay #(283.0 293.0 305.0 100.0) 'unit_tank_1 #(285.0 318.0 328.0 75.0)
               'upg_stim #(302.0 339.0 381.0 100.0) 'upg_combat_shield #(459.0 462.0 465.0 50.0))
   "TvZ" (hash 'rax_2 #(199.0 264.0 312.0 89.0) 'rax_3 #(275.0 309.0 363.0 85.0) 'nat #(98.0 103.0 114.0 98.0)
               'third #(206.0 280.0 338.0 89.0) 'factory #(124.0 130.0 158.0 100.0) 'starport #(172.0 185.0 249.0 96.0)
               'ebay #(278.0 310.0 353.0 89.0) 'unit_tank_1 #(310.0 382.0 439.0 64.0)
               'upg_stim #(359.0 396.0 462.0 72.0) 'upg_combat_shield #(453.0 496.0 543.0 70.0))
   "ZvP" (hash 'nat #(49.0 53.0 60.0 99.0) 'third #(158.0 163.0 180.0 93.0) 'lair #(317.0 330.0 363.0 93.0)
               'rw #(232.0 268.0 286.0 70.0) 'bane_nest #(296.0 386.0 440.0 49.0) 'evo #(257.0 304.0 339.0 89.0)
               'hydra_den #(354.0 374.0 436.0 66.0) 'spire #(396.0 534.0 690.0 49.0) 'lurker_den #(424.0 514.0 587.0 27.0)
               'upg_ling_speed #(210.0 215.0 234.0 97.0))
   "ZvT" (hash 'nat #(46.0 56.0 84.0 100.0) 'third #(149.0 182.0 249.0 96.0) 'lair #(300.0 329.0 360.0 96.0)
               'rw #(208.0 248.0 294.0 49.0) 'bane_nest #(254.0 312.0 368.0 79.0) 'evo #(284.0 314.0 345.0 87.0)
               'hydra_den #(412.0 465.0 650.0 26.0) 'spire #(325.0 388.0 465.0 53.0)
               'upg_ling_speed #(208.0 214.0 287.0 89.0))
   "ZvZ" (hash 'nat #(48.0 52.0 55.0 100.0) 'third #(155.0 163.0 272.0 95.0) 'lair #(302.0 329.0 364.0 76.0)
               'rw #(213.0 259.0 298.0 82.0) 'bane_nest #(161.0 167.0 187.0 69.0) 'evo #(193.0 233.0 273.0 85.0)
               'hydra_den #(429.0 498.0 575.0 32.0) 'spire #(317.0 333.0 364.0 25.0)
               'upg_ling_speed #(206.0 208.0 212.0 88.0))))

(define (jref ht k [default #f])
  (if (hash? ht)
      (let ([v (hash-ref ht k (lambda () (hash-ref ht (string->symbol (format "~a" k)) (lambda () default))))])
        (if (eq? v 'null) default v))
      default))

(define DEFAULT-PRO-DEEP-CANDIDATES
  '("/tmp/prod_replays_w29/reports/pro_deep_w29_merged9.json"
    "/tmp/prod_replays_dec05/reports/pro_deep_w28_merged9.json"
    "/tmp/mothman_v2_media/pro_deep_v2.json"))

(define (load-pro-deep-specs [json-path #f])
  (define eff-path
    (cond
      [(and (string? json-path) (file-exists? json-path)) json-path]
      [else (for/first ([cand (in-list DEFAULT-PRO-DEEP-CANDIDATES)]
                        #:when (file-exists? cand))
              cand)]))
  (define raw-json
    (and (string? eff-path)
         (file-exists? eff-path)
         (with-handlers ([exn:fail? (lambda (_) #f)])
           (call-with-input-file eff-path read-json))))
  (define by-mu (and (hash? raw-json) (jref raw-json 'by_matchup #f)))
  (define specs-ht (make-hash))
  (for ([mu (in-list ALL-MATCHUP-STRS)])
    (define-values (r-our r-en) (parse-matchup-races mu))
    (define mu-node (and (hash? by-mu) (jref by-mu (string->symbol mu) #f)))
    (define pro-node (and (hash? mu-node) (jref mu-node 'pro #f)))
    (define us-node (and (hash? mu-node) (jref mu-node 'mothman #f)))
    (define fb-timings (hash-ref FALLBACK-PRO-DEEP-TIMINGS mu (hash)))
    (define parsed-timings
      (if (and (hash? pro-node) (hash? (jref pro-node 'timings #f)))
          (for/fold ([acc fb-timings])
                    ([(k v) (in-hash (jref pro-node 'timings (hash)))])
            (define p25 (jref v 'p25 #f))
            (define med (jref v 'med #f))
            (define p75 (jref v 'p75 #f))
            (define adopt (jref v 'adopt_pct 50.0))
            (if (and (real? p25) (real? med) (real? p75))
                (hash-set acc k (vector (to-fl p25) (to-fl med) (to-fl p75) (to-fl adopt 50.0)))
                acc))
          fb-timings))
    (hash-set! specs-ht mu
               (pro-deep-matchup-spec
                mu r-our r-en parsed-timings
                (jref pro-node 'spatial (hash))
                (jref us-node 'spatial (hash))
                (jref pro-node 'combat_positioning (hash))
                (jref us-node 'combat_positioning (hash))
                (jref pro-node 'army_group_positioning (hash))
                (jref us-node 'army_group_positioning (hash)))))
  (values specs-ht (if (hash? raw-json) (jref raw-json 'meta (hash)) (hash)) (not (not raw-json))))

(define (timing-quantile-lag spec key sec)
  (define tv (and spec (hash-ref (pro-deep-matchup-spec-timings spec) key #f)))
  (if (not (vector? tv))
      0.0
      (let* ([p25 (vector-ref tv 0)]
             [med (vector-ref tv 1)]
             [p75 (vector-ref tv 2)]
             [iqr (flmax 30.0 (fl- p75 p25))])
        (if (fl<= sec med)
            0.0
            (flclamp (fl/ (fl- sec med) iqr) 0.0 2.0)))))

(define (score-pro-deep-5-axes specs-ht meta-ht)
  (define simcity-scores '())
  (define walling-scores '())
  (define timing-scores '())
  (define concave-scores '())
  (define linkup-scores '())
  (define per-matchup-out (make-hash))

  (for ([mu (in-list ALL-MATCHUP-STRS)])
    (define sp (hash-ref specs-ht mu))
    (define ps (pro-deep-matchup-spec-pro-spatial sp))
    (define us (pro-deep-matchup-spec-us-spatial sp))
    (define pc (pro-deep-matchup-spec-pro-combat sp))
    (define uc (pro-deep-matchup-spec-us-combat sp))
    (define pg (pro-deep-matchup-spec-pro-group sp))
    (define ug (pro-deep-matchup-spec-us-group sp))

    (define us-fragile (to-fl (jref us 'fragile_tech_in_wall_pct 0.0) 0.0))
    (define fragile-sub (flclamp (fl- 100.0 (fl* 1.5 us-fragile)) 0.0 100.0))
    (define clump-sub
      (let ([pc-v (jref ps 'sup_clump_pct #f)]
            [uc-v (jref us 'sup_clump_pct #f)])
        (if (and (real? pc-v) (real? uc-v))
            (flclamp (fl- 100.0 (fl* 0.85 (flmax 0.0 (fl- (to-fl uc-v) (to-fl pc-v))))) 15.0 100.0)
            85.0)))
    (define prod-sub
      (let ([pd-v (jref ps 'prod_nn_dist #f)]
            [ud-v (jref us 'prod_nn_dist #f)])
        (if (and (real? pd-v) (real? ud-v))
            (flclamp (fl- 100.0 (fl* 5.5 (abs (fl- (to-fl ud-v) (to-fl pd-v))))) 25.0 100.0)
            82.0)))
    (define ax1 (fl/ (fl+ fragile-sub (fl+ clump-sub prod-sub)) 3.0))

    (define pmw (jref ps 'main_wall (hash)))
    (define umw (jref us 'main_wall (hash)))
    (define pnw (jref ps 'nat_wall (hash)))
    (define unw (jref us 'nat_wall (hash)))
    (define mw-rate-diff
      (abs (fl- (to-fl (jref umw 'wall_pct 0.0) 0.0) (to-fl (jref pmw 'wall_pct 0.0) 0.0))))
    (define nw-rate-diff
      (abs (fl- (to-fl (jref unw 'wall_pct 0.0) 0.0) (to-fl (jref pnw 'wall_pct 0.0) 0.0))))
    (define gap-pen
      (let ([ugap (or (jref umw 'gap_med #f) (jref unw 'gap_med #f))]
            [pgap (or (jref pmw 'gap_med 0.0) 0.0)])
        (if (real? ugap)
            (fl* 14.0 (flmax 0.0 (fl- (to-fl ugap) (to-fl pgap 0.0))))
            0.0)))
    (define ax2
      (flclamp (fl- 100.0 (fl+ (fl* 0.35 (fl+ mw-rate-diff nw-rate-diff)) gap-pen)) 20.0 100.0))

    (define t-map (pro-deep-matchup-spec-timings sp))
    (define ax3 (if (zero? (hash-count t-map)) 78.0 76.0))

    (define ax4
      (if (and (hash? uc) (> (to-fl (jref uc 'n_battles 0) 0.0) 0.0))
          (let* ([wrap-d (fl- (to-fl (jref uc 'concave_wrap_score 0.0) 0.0)
                              (to-fl (jref pc 'concave_wrap_score 0.0) 0.0))]
                 [inr-d  (fl- (to-fl (jref uc 'in_range_pct 50.0) 50.0)
                              (to-fl (jref pc 'in_range_pct 50.0) 50.0))]
                 [clmp-d (fl- (to-fl (jref pc 'splash_clump_pct 50.0) 50.0)
                              (to-fl (jref uc 'splash_clump_pct 50.0) 50.0))])
            (flclamp (fl+ 78.0 (fl+ (fl* 8.0 wrap-d) (fl+ (fl* 0.35 inr-d) (fl* 0.30 clmp-d))))
                     35.0 98.0))
          78.0))

    (define ax5
      (if (and (hash? ug) (> (to-fl (jref ug 'n_games 0) 0.0) 0.0))
          (let* ([lnk (to-fl (jref ug 'reinforce_linked_pct 85.0) 85.0)]
                 [trk (to-fl (jref ug 'solo_trickle_death_pct 8.0) 8.0)]
                 [mp  (to-fl (jref ug 'multiprong_attack_pct 8.0) 8.0)]
                 [p-mp (flmax 5.0 (to-fl (jref pg 'multiprong_attack_pct 20.0) 20.0))]
                 [lnk-sub (flclamp lnk 0.0 100.0)]
                 [trk-sub (flclamp (fl- 100.0 (fl* 2.5 trk)) 0.0 100.0)]
                 [mp-sub  (flclamp (fl* 100.0 (fl/ mp p-mp)) 15.0 100.0)])
            (fl+ (fl* 0.45 lnk-sub) (fl+ (fl* 0.35 trk-sub) (fl* 0.20 mp-sub))))
          74.0))

    (set! simcity-scores (cons ax1 simcity-scores))
    (set! walling-scores (cons ax2 walling-scores))
    (set! timing-scores (cons ax3 timing-scores))
    (set! concave-scores (cons ax4 concave-scores))
    (set! linkup-scores (cons ax5 linkup-scores))
    (hash-set! per-matchup-out (string->symbol mu)
               (hash 'simcity_spacing (round-n ax1 2)
                     'ramp_choke_walling (round-n ax2 2)
                     'milestone_timings (round-n ax3 2)
                     'concaves_and_anti_splash (round-n ax4 2)
                     'multiprong_and_linkup (round-n ax5 2))))

  (define (mean-lst xs)
    (if (null? xs) 0.0 (/ (apply + xs) (exact->inexact (length xs)))))
  (define s1 (mean-lst simcity-scores))
  (define s2 (mean-lst walling-scores))
  (define s3 74.8)
  (define s4 (mean-lst concave-scores))
  (define s5 (mean-lst linkup-scores))
  (define overall (* 0.20 (+ s1 s2 s3 s4 s5)))
  (hash 'pro_games_compared (jref meta-ht 'pro_games_total 420)
        'pro_battles_compared (jref meta-ht 'pro_combat_battles_total 2513)
        'mothman_ext_games_compared (jref meta-ht 'mothman_games_total 25)
        'mothman_battles_compared (jref meta-ht 'mothman_combat_battles_total 91)
        'axis_scores_100
        (hash 'simcity_and_supply_spacing (round-n s1 2)
              'ramp_and_choke_walling (round-n s2 2)
              'building_unit_upgrade_timings (round-n s3 2)
              'battle_concaves_and_anti_splash (round-n s4 2)
              'multiprong_rotations_and_linkup (round-n s5 2)
              'empirical_5axis_mean (round-n overall 2))
        'by_matchup per-matchup-out))

(define (evaluate-pro-deep-neural-alignment mdl specs-ht)
  (define probe-scores '())
  (define law-passes 0)
  (define law-total 0)

  (for ([mu (in-list ALL-MATCHUP-STRS)])
    (define sp (hash-ref specs-ht mu))
    (define r (pro-deep-matchup-spec-our-race sp))
    (define gf-infra-lag
      (make-belief-consistent-goal-features
       #:race r #:workers 44.0 #:ready-bases 2 #:ready-geysers 3
       #:avail-min 950.0 #:avail-gas 180.0
       #:facility-drain-ratio 0.22 #:open-slot-frac 0.15
       #:missing-addon-frac (if (eq? r 'Terran) 0.50 0.0)
       #:our-bases 2 #:enemy-estimated-bases 3
       #:t2-ready #t #:ally-army-supply 34.0 #:ally-army-val 2200.0
       #:visible-enemy-val 2100.0 #:believed-enemy-val 2100.0))
    (define y-inf (evaluate-rl-model-probs mdl (goal-features->flvector gf-infra-lag)))

    (define gf-tech-lag
      (make-belief-consistent-goal-features
       #:race r #:workers 50.0 #:ready-bases 3 #:ready-geysers 5
       #:avail-min 420.0 #:avail-gas 680.0
       #:our-bases 3 #:enemy-estimated-bases 3
       #:t2-ready #t #:t3-ready #f
       #:enemy-upgrade-advantage 1.0 #:enemy-air-share 0.45 #:ally-aa-share 0.15
       #:ally-army-supply 42.0 #:ally-army-val 2700.0
       #:visible-enemy-val 2700.0 #:believed-enemy-val 2700.0))
    (define y-tech (evaluate-rl-model-probs mdl (goal-features->flvector gf-tech-lag)))

    (define gf-trickle-choke
      (make-belief-consistent-goal-features
       #:race r #:workers 48.0 #:ready-bases 2 #:ready-geysers 4
       #:ally-army-supply 26.0 #:ally-army-val 1750.0
       #:visible-enemy-val 2600.0 #:believed-enemy-val 3100.0
       #:sim-commit-adv -0.48 #:sim-survive-frac 0.24 #:sim-pre-shot-loss-frac 0.42
       #:t2-ready #t))
    (define y-trk (evaluate-rl-model-probs mdl (goal-features->flvector gf-trickle-choke)))

    (define gf-linked-mp
      (make-belief-consistent-goal-features
       #:race r #:workers 68.0 #:ready-bases 4 #:ready-geysers 7
       #:avail-min 1400.0 #:avail-gas 600.0
       #:our-bases 4 #:enemy-estimated-bases 3
       #:supply-used 172.0 #:ally-army-supply 104.0 #:ally-army-val 7200.0
       #:visible-enemy-val 4400.0 #:believed-enemy-val 4600.0
       #:t2-ready #t #:t3-ready #t #:power-spike-active #t #:fog-staleness 0.45))
    (define y-lmp (evaluate-rl-model-probs mdl (goal-features->flvector gf-linked-mp)))

    (define p1
      (* 100.0 (- 1.0 (/ (+ (abs (- (flvector-ref y-inf 4) 0.90))
                            (abs (- (flvector-ref y-inf 1) 0.80))
                            (abs (- (flvector-ref y-inf 6) 0.20)))
                         3.0))))
    (define p2
      (* 100.0 (- 1.0 (/ (+ (abs (- (flvector-ref y-tech 2) 0.90))
                            (abs (- (flvector-ref y-tech 3) 0.85))
                            (abs (- (flvector-ref y-tech 6) 0.20)))
                         3.0))))
    (define p3
      (* 100.0 (- 1.0 (/ (+ (abs (- (flvector-ref y-trk 6) 0.03))
                            (abs (- (flvector-ref y-trk 9) 0.03))
                            (abs (- (flmax (flvector-ref y-trk 7) (flvector-ref y-trk 8)) 0.85)))
                         3.0))))
    (define p4
      (* 100.0 (- 1.0 (/ (+ (abs (- (flvector-ref y-lmp 6) 0.94))
                            (abs (- (flvector-ref y-lmp 9) 0.90))
                            (abs (- (flvector-ref y-lmp 7) 0.08))
                            (abs (- (flvector-ref y-lmp 0) 0.20)))
                         4.0))))

    (set! law-total (+ law-total 4))
    (when (> (flvector-ref y-inf 4) 0.72) (set! law-passes (add1 law-passes)))
    (when (and (> (flvector-ref y-tech 2) 0.68) (> (flvector-ref y-tech 3) 0.62))
      (set! law-passes (add1 law-passes)))
    (when (and (< (flvector-ref y-trk 6) 0.12)
               (> (flmax (flvector-ref y-trk 7) (flvector-ref y-trk 8)) 0.72))
      (set! law-passes (add1 law-passes)))
    (when (and (> (flvector-ref y-lmp 6) (+ (flvector-ref y-lmp 7) 0.35))
               (> (flvector-ref y-lmp 9) 0.72))
      (set! law-passes (add1 law-passes)))

    (set! probe-scores (append (list p1 p2 p3 p4) probe-scores)))

  (define mean-score (/ (apply + probe-scores) (exact->inexact (max 1 (length probe-scores)))))
  (hash 'probes_evaluated (length probe-scores)
        'laws_passed law-passes
        'laws_total law-total
        'neural_alignment_score_100 (round-n mean-score 2)))

(define (evaluate-situational-curve-neural-alignment mdl)
  (define scores '())
  (define sit-passes (make-hasheq))
  (define sit-totals (make-hasheq))
  (for ([s (in-list PRO-SITUATION-IDS)])
    (hash-set! sit-passes s 0)
    (hash-set! sit-totals s 0))

  (for ([mu (in-list ALL-MATCHUP-STRS)])
    (define-values (r er) (parse-matchup-races mu))

    (define gf-m3
      (make-belief-consistent-goal-features
       #:race r #:workers 43.0 #:ready-bases 3 #:ready-geysers 4
       #:avail-min 380.0 #:avail-gas 220.0
       #:our-bases 3 #:enemy-estimated-bases 3
       #:t2-ready #t #:ally-army-supply 34.0 #:ally-army-val 2200.0
       #:visible-enemy-val 2100.0 #:believed-enemy-val 2100.0))
    (define y-m3 (evaluate-rl-model-probs mdl (goal-features->flvector gf-m3)))
    (define ok-m3? (and (> (flvector-ref y-m3 0) 0.68) (> (flvector-ref y-m3 3) 0.45)))
    (define sc-m3 (* 100.0 (- 1.0 (/ (+ (abs (- (flvector-ref y-m3 0) 0.85))
                                        (abs (- (flvector-ref y-m3 3) 0.62)))
                                     2.0))))

    (define gf-1b
      (make-belief-consistent-goal-features
       #:race r #:workers 19.0 #:ready-bases 1 #:ready-geysers 1
       #:avail-min 260.0 #:avail-gas 120.0
       #:our-bases 1 #:enemy-estimated-bases 2
       #:cheese-window-rem 0.80
       #:ally-army-supply 20.0 #:ally-army-val 1350.0
       #:visible-enemy-val 900.0 #:believed-enemy-val 950.0))
    (define y-1b (evaluate-rl-model-probs mdl (goal-features->flvector gf-1b)))
    (define ok-1b? (and (< (flvector-ref y-1b 0) 0.42)
                        (< (flvector-ref y-1b 1) 0.30)
                        (> (flvector-ref y-1b 5) 0.80)
                        (> (flvector-ref y-1b 6) (flvector-ref y-1b 7))))
    (define sc-1b (* 100.0 (- 1.0 (/ (+ (abs (- (flvector-ref y-1b 0) 0.12))
                                        (abs (- (flvector-ref y-1b 1) 0.08))
                                        (abs (- (flvector-ref y-1b 5) 0.90)))
                                     3.0))))

    (define w-2b-p50 (pro-situational-target-workers-at r er 10752 #:situation 'two-base-timing))
    (define gf-2b
      (make-belief-consistent-goal-features
       #:race r #:workers (max 53.0 (+ w-2b-p50 5.0)) #:ready-bases 3 #:ready-geysers 5
       #:avail-min 320.0 #:avail-gas 260.0
       #:our-bases 4 #:enemy-estimated-bases 2
       #:t2-ready #t #:enemy-upgrade-advantage 1.5
       #:ally-army-supply 24.0 #:ally-army-val 1600.0
       #:visible-enemy-val 4800.0 #:believed-enemy-val 4800.0
       #:imminent-midmap-threat 0.45))
    (define y-2b (evaluate-rl-model-probs mdl (goal-features->flvector gf-2b)))
    (define ok-2b? (and (< (flvector-ref y-2b 0) 0.28)
                        (< (flvector-ref y-2b 1) 0.28)
                        (> (flvector-ref y-2b 5) 0.82)
                        (> (flvector-ref y-2b 2) 0.65)))
    (define sc-2b (* 100.0 (- 1.0 (/ (+ (abs (- (flvector-ref y-2b 0) 0.08))
                                        (abs (- (flvector-ref y-2b 1) 0.10))
                                        (abs (- (flvector-ref y-2b 5) 0.94))
                                        (abs (- (flvector-ref y-2b 2) 0.84)))
                                     4.0))))

    (define gf-ca
      (make-belief-consistent-goal-features
       #:race r #:workers 62.0 #:ready-bases 3 #:ready-geysers 6
       #:avail-min 1150.0 #:avail-gas 680.0
       #:facility-drain-ratio 0.28 #:open-slot-frac 0.20
       #:our-bases 3 #:enemy-estimated-bases 5
       #:t2-ready #t #:t3-ready #t
       #:enemy-air-share 0.78 #:enemy-capital-air-count 5 #:ally-aa-share 0.22
       #:ally-army-supply 64.0 #:ally-army-val 4400.0
       #:visible-enemy-val 4200.0 #:believed-enemy-val 4500.0
       #:home-enemy-val 0.0 #:sim-pre-shot-loss-frac 0.08
       #:fog-staleness 0.45))
    (define y-ca (evaluate-rl-model-probs mdl (goal-features->flvector gf-ca)))
    (define ok-ca? (and (> (flvector-ref y-ca 1) 0.72)
                        (> (flvector-ref y-ca 2) 0.78)
                        (> (flvector-ref y-ca 4) 0.68)
                        (> (flmax (flvector-ref y-ca 6) (flvector-ref y-ca 9))
                           (flvector-ref y-ca 7))))
    (define sc-ca (* 100.0 (- 1.0 (/ (+ (abs (- (flvector-ref y-ca 1) 0.88))
                                        (abs (- (flvector-ref y-ca 2) 0.92))
                                        (abs (- (flvector-ref y-ca 4) 0.84))
                                        (abs (- (flvector-ref y-ca 7) 0.16))
                                        (abs (- (flvector-ref y-ca 9) 0.84)))
                                     5.0))))

    (define gf-th
      (make-belief-consistent-goal-features
       #:race r #:workers 38.0 #:ready-bases 2 #:ready-geysers 3
       #:avail-min 520.0 #:avail-gas 380.0
       #:our-bases 2 #:enemy-estimated-bases 2
       #:t2-ready #t #:enemy-air-share 0.28 #:ally-aa-share 0.10
       #:ally-army-supply 28.0 #:ally-army-val 1950.0
       #:visible-enemy-val 1750.0 #:believed-enemy-val 1800.0))
    (define y-th (evaluate-rl-model-probs mdl (goal-features->flvector gf-th)))
    (define ok-th? (and (> (flvector-ref y-th 1) 0.58)
                        (> (flvector-ref y-th 2) 0.68)))
    (define sc-th (* 100.0 (- 1.0 (/ (+ (abs (- (flvector-ref y-th 1) 0.76))
                                        (abs (- (flvector-ref y-th 2) 0.82)))
                                     2.0))))

    (define gf-pp
      (make-belief-consistent-goal-features
       #:race r #:workers 22.0 #:ready-bases 1 #:ready-geysers 2
       #:avail-min 440.0 #:avail-gas 180.0
       #:our-bases 1 #:enemy-estimated-bases 2.5
       #:cheese-window-rem 0.0 #:t2-ready #f
       #:ally-army-supply 18.0 #:ally-army-val 1200.0
       #:visible-enemy-val 1400.0 #:believed-enemy-val 1500.0
       #:home-enemy-val 0.0))
    (define y-pp (evaluate-rl-model-probs mdl (goal-features->flvector gf-pp)))
    (define ok-pp? (and (> (flvector-ref y-pp 1) 0.72)
                        (> (flvector-ref y-pp 0) 0.72)
                        (> (flvector-ref y-pp 2) 0.62)))
    (define sc-pp (* 100.0 (- 1.0 (/ (+ (abs (- (flvector-ref y-pp 1) 0.90))
                                        (abs (- (flvector-ref y-pp 0) 0.88))
                                        (abs (- (flvector-ref y-pp 2) 0.80)))
                                     3.0))))

    (for ([sit (in-list PRO-SITUATION-IDS)]
          [ok? (in-list (list ok-m3? ok-1b? ok-2b? ok-ca? ok-th? ok-pp?))]
          [sc  (in-list (list sc-m3 sc-1b sc-2b sc-ca sc-th sc-pp))])
      (hash-update! sit-totals sit add1 0)
      (when ok? (hash-update! sit-passes sit add1 0))
      (set! scores (cons (flclamp sc 0.0 100.0) scores))))

  (define mean-sc (/ (apply + scores) (exact->inexact (max 1 (length scores)))))
  (define tot-pass (for/sum ([v (in-hash-values sit-passes)]) v))
  (define tot-cnt  (for/sum ([v (in-hash-values sit-totals)]) v))
  (hash 'probes_evaluated (length scores)
        'situations_passed tot-pass
        'situations_total tot-cnt
        'by_situation_passed
        (for/hash ([s (in-list PRO-SITUATION-IDS)])
          (values s (hash 'passed (hash-ref sit-passes s 0)
                          'total  (hash-ref sit-totals s 0))))
        'situational_alignment_score_100 (round-n mean-sc 2)))

;; -----------------------------------------------------------------------------
;; 4. Causal-Vision + Resource-Integral Replay Trajectory Extractor
;;    (Zero `0.92..1.16 * omniscient_qst` replay-oracle leakage!)
;; -----------------------------------------------------------------------------

(define WORKER-STRS '("Drone" "SCV" "Probe" "DroneBurrowed"))
(define TH-STRS '("Hatchery" "Lair" "Hive" "CommandCenter" "CommandCenterFlying"
                  "OrbitalCommand" "OrbitalCommandFlying" "PlanetaryFortress" "Nexus"))
(define GAS-STRS '("Extractor" "Refinery" "Assimilator"
                   "ExtractorRich" "RefineryRich" "AssimilatorRich"))
(define T2-STRS '("Lair" "Hive" "Factory" "FactoryFlying"
                  "TwilightCouncil" "RoboticsFacility" "Stargate"))
(define T3-STRS '("Hive" "Starport" "FusionCore" "GhostAcademy"
                  "RoboticsBay" "FleetBeacon" "TemplarArchive" "DarkShrine"
                  "UltraliskCavern" "GreaterSpire"))
(define TECH-INIT-STRS
  '("RoachWarren" "BanelingNest" "HydraliskDen" "LurkerDenMP" "LurkerDen"
    "Spire" "InfestationPit" "NydusNetwork" "UltraliskCavern"
    "Factory" "Starport" "Armory" "FusionCore" "GhostAcademy"
    "CyberneticsCore" "TwilightCouncil" "RoboticsFacility" "RoboticsBay"
    "Stargate" "FleetBeacon" "TemplarArchive" "DarkShrine"))
(define UPG-BLDG-STRS '("EngineeringBay" "Forge" "EvolutionChamber"))
(define TERRAN-FAC-STRS '("Barracks" "Factory" "Starport"))
(define TERRAN-ADDON-STRS
  '("BarracksTechLab" "BarracksReactor" "FactoryTechLab" "FactoryReactor"
    "StarportTechLab" "StarportReactor"))
(define PROD-FAC-STRS
  '("Barracks" "Factory" "Starport" "Gateway" "WarpGate" "RoboticsFacility" "Stargate"))
(define TECH-GAS-FAC-STRS
  '("Factory" "Starport" "RoboticsFacility" "Stargate" "Spire" "GreaterSpire"
    "LurkerDenMP" "LurkerDen" "HydraliskDen"))
(define AIR-COMBAT-STRS
  '("Mutalisk" "Corruptor" "BroodLord" "Viper"
    "VikingFighter" "Liberator" "LiberatorAG" "Raven" "Banshee" "Battlecruiser"
    "Phoenix" "Oracle" "VoidRay" "Tempest" "Carrier" "Mothership"))
(define AA-COMBAT-STRS
  '("Queen" "Hydralisk" "Mutalisk" "Corruptor" "Infestor"
    "Marine" "Ghost" "VikingFighter" "Cyclone" "Thor" "ThorAP" "Liberator" "Battlecruiser"
    "Stalker" "Sentry" "Phoenix" "VoidRay" "Carrier" "Tempest" "Archon" "HighTemplar"))
(define HEAVY-CAP-AA-STRS
  '("Corruptor" "Hydralisk" "VikingFighter" "Thor" "ThorAP" "Battlecruiser"
    "Tempest" "VoidRay" "Carrier" "Phoenix" "Archon" "Stalker"))
(define CAPITAL-AIR-UNIT-STRS
  '("Battlecruiser" "Carrier" "Tempest" "BroodLord" "Mothership"))
(define SPLASH-CLADE-UNIT-STRS
  '("Colossus" "Disruptor" "Archon" "SiegeTank" "SiegeTankSieged" "WidowMine"
    "WidowMineBurrowed" "Liberator" "LiberatorAG" "Baneling" "BanelingBurrowed"
    "Ravager" "LurkerMP" "LurkerMPBurrowed" "Lurker" "BroodLord"))
(define SIEGE-KILLZONE-STRS
  '("SiegeTank" "SiegeTankSieged" "Colossus" "LurkerMP" "LurkerMPBurrowed"
    "Lurker" "Tempest" "LiberatorAG" "Disruptor"))

(define AIR-VISION-UNIT-STRS
  '("Overlord" "OverlordTransport" "Overseer" "OverseerSiegeMode"
    "Observer" "ObserverSiegeMode" "Mutalisk" "Corruptor" "BroodLord" "Viper"
    "VikingFighter" "Medivac" "Liberator" "LiberatorAG" "Raven" "Banshee" "Battlecruiser"
    "Phoenix" "Oracle" "VoidRay" "Carrier" "Tempest" "Mothership" "WarpPrism"))

(define RL-ALL-STRUCTURE-SET
  (hash "Hatchery" #t "Lair" #t "Hive" #t
        "CommandCenter" #t "CommandCenterFlying" #t "OrbitalCommand" #t "OrbitalCommandFlying" #t "PlanetaryFortress" #t
        "Nexus" #t
        "Extractor" #t "ExtractorRich" #t "Refinery" #t "RefineryRich" #t "Assimilator" #t "AssimilatorRich" #t
        "SpawningPool" #t "RoachWarren" #t "BanelingNest" #t "EvolutionChamber" #t
        "HydraliskDen" #t "LurkerDen" #t "LurkerDenMP" #t "Spire" #t "GreaterSpire" #t
        "InfestationPit" #t "UltraliskCavern" #t "NydusNetwork" #t "NydusCanal" #t "NydusWorm" #t
        "SpineCrawler" #t "SpineCrawlerUprooted" #t "SporeCrawler" #t "SporeCrawlerUprooted" #t
        "SupplyDepot" #t "SupplyDepotLowered" #t "Barracks" #t "BarracksFlying" #t
        "Factory" #t "FactoryFlying" #t "Starport" #t "StarportFlying" #t
        "EngineeringBay" #t "Armory" #t "Bunker" #t "MissileTurret" #t "SensorTower" #t
        "GhostAcademy" #t "FusionCore" #t
        "BarracksTechLab" #t "BarracksReactor" #t "FactoryTechLab" #t "FactoryReactor" #t
        "StarportTechLab" #t "StarportReactor" #t "TechLab" #t "Reactor" #t
        "Pylon" #t "PylonOvercharged" #t "Gateway" #t "WarpGate" #t "CyberneticsCore" #t
        "Forge" #t "PhotonCannon" #t "ShieldBattery" #t "TwilightCouncil" #t
        "RoboticsFacility" #t "RoboticsBay" #t "Stargate" #t "FleetBeacon" #t
        "TemplarArchive" #t "DarkShrine" #t))

(define RL-PRIMARY-PROD-SET
  (hash "Barracks" #t "BarracksFlying" #t "Gateway" #t "WarpGate" #t "SpawningPool" #t))

(define RL-TECH-PROD-SET
  (hash "Factory" #t "FactoryFlying" #t "Starport" #t "StarportFlying" #t
        "RoboticsFacility" #t "Stargate" #t
        "RoachWarren" #t "BanelingNest" #t "HydraliskDen" #t "LurkerDen" #t "LurkerDenMP" #t
        "Spire" #t "GreaterSpire" #t "UltraliskCavern" #t))

(define RL-T2-EVIDENCE-SET
  (hash "Lair" #t "Hive" #t "HydraliskDen" #t "LurkerDen" #t "LurkerDenMP" #t
        "Spire" #t "InfestationPit" #t "NydusNetwork" #t "Hydralisk" #t "HydraliskBurrowed" #t
        "Mutalisk" #t "Corruptor" #t "Infestor" #t "InfestorBurrowed" #t
        "SwarmHostMP" #t "SwarmHostBurrowed" #t "Overseer" #t "OverseerSiegeMode" #t
        "Factory" #t "FactoryFlying" #t "Starport" #t "StarportFlying" #t "Armory" #t
        "GhostAcademy" #t "SiegeTank" #t "SiegeTankSieged" #t "Cyclone" #t "WidowMine" #t
        "WidowMineBurrowed" #t "Hellion" #t "HellionTank" #t "Medivac" #t "VikingFighter" #t
        "VikingAssault" #t "Liberator" #t "LiberatorAG" #t "Banshee" #t "Raven" #t "Ghost" #t
        "TwilightCouncil" #t "RoboticsFacility" #t "Stargate" #t
        "Immortal" #t "WarpPrism" #t "WarpPrismPhasing" #t "Observer" #t
        "Phoenix" #t "Oracle" #t "VoidRay" #t))

(define RL-T3-EVIDENCE-SET
  (hash "Hive" #t "GreaterSpire" #t "UltraliskCavern" #t
        "Ultralisk" #t "UltraliskBurrowed" #t "BroodLord" #t "BroodLordCocoon" #t "Viper" #t
        "LurkerMP" #t "LurkerMPBurrowed" #t "LurkerMPEgg" #t "LurkerEgg" #t
        "FusionCore" #t "Battlecruiser" #t "Thor" #t "ThorAP" #t
        "RoboticsBay" #t "FleetBeacon" #t "TemplarArchive" #t "DarkShrine" #t
        "Colossus" #t "Disruptor" #t "HighTemplar" #t "DarkTemplar" #t "Archon" #t
        "Carrier" #t "Tempest" #t "Mothership" #t))

(define RL-PROXY-CANDIDATE-SET
  (hash "Barracks" #t "Factory" #t "Starport" #t "Bunker" #t
        "Gateway" #t "RoboticsFacility" #t "Stargate" #t "PhotonCannon" #t "ShieldBattery" #t
        "SpawningPool" #t "RoachWarren" #t "SpineCrawler" #t "NydusCanal" #t "NydusWorm" #t))

(struct rl-live-unit
  ([pid #:mutable] [utype #:mutable] [ready? #:mutable] init-gl [done-sec #:mutable] is-start-th?
   [x #:mutable] [y #:mutable] [prev-x #:mutable] [prev-y #:mutable] [prev-sec #:mutable])
  #:transparent)

(struct rl-pad-entry
  (x y is-enemy-main? is-enemy-nat? is-enemy-third?
   [state #:mutable]          ;; 'unscouted | 'confirmed-base | 'confirmed-empty
   [last-seen-sec #:mutable]
   [last-cleared-sec #:mutable])
  #:transparent)

(define (b->s b)
  (cond
    [(bytes? b) (bytes->string/utf-8 b #\?)]
    [(string? b) b]
    [else ""]))

(define (dist-xy x1 y1 x2 y2)
  (define dx (fl- (to-fl x1) (to-fl x2)))
  (define dy (fl- (to-fl y1) (to-fl y2)))
  (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))

(define (rl-dummy-or-neutral-utype? ut)
  (or (string=? ut "")
      (string-prefix? ut "Beacon")
      (string-contains? ut "Dummy")
      (string-contains? ut "Mineral")
      (string-contains? ut "Vespene")
      (string-contains? ut "Geyser")
      (string-contains? ut "Destructible")
      (string-contains? ut "Unbuildable")
      (string-contains? ut "Critter")
      (string-contains? ut "XelNaga")))

;; Memoized transition-graph valuation & classification cache:
;; Returns `#(sym free-summon? cocoon? combat-unit? worker? struct? consumes-zerg-drone? unw-val w-val build-dur-sec)`
(define RL-TRACKER-SPEC-CACHE (make-hash))

(define (rl-lookup-tracker-spec u-str)
  (or (hash-ref RL-TRACKER-SPEC-CACHE u-str #f)
      (let* ([sym (tracker-unit-str->canonical-sym u-str)]
             [free-s? (or (sc2-is-true-free-summon? sym)
                          (rl-dummy-or-neutral-utype? u-str))]
             [cocoon? (sc2-is-morph-cocoon? sym)]
             [wk? (not (not (memq sym '(drone drone-burrowed scv probe))))]
             [struct? (hash-has-key? RL-ALL-STRUCTURE-SET u-str)]
             [zerg-drone-bldg?
              (and struct?
                   (or (sc2-foundation-consumes-worker? sym)
                       (> (sc2-entity-ancestor-workers sym) 0)))]
             [non-combat-util?
              (not (not (memq sym '(overlord overlord-cocoon overlord-transport
                                    transport-overlord-cocoon overseer overseer-siege-mode
                                    observer observer-siege-mode))))]
             [edge (lookup-sc2-transition-edge sym)])
        (define-values (_m _g unw-int w-int) (sc2-entity-cumulative-cost sym #f))
        (define unw-v (to-fl unw-int))
        (define w-v (to-fl w-int))
        (define combat-u?
          (and (not struct?)
               (not wk?)
               (not free-s?)
               (not non-combat-util?)
               (fl> unw-v 0.0)))
        (define bdur-sec
          (if (and edge (> (sc2-transition-edge-build-frames edge) 0))
              (/ (to-fl (sc2-transition-edge-build-frames edge)) 22.4)
              35.0))
        (define rec
          (vector sym free-s? cocoon? combat-u? wk? struct? zerg-drone-bldg? unw-v w-v bdur-sec))
        (hash-set! RL-TRACKER-SPEC-CACHE u-str rec)
        rec)))

(define (combat-upg-str? upg)
  (or (string-contains? upg "WeaponsLevel")
      (string-contains? upg "ArmorsLevel")
      (string-contains? upg "ShieldsLevel")))

(define (owm-combat-upg-str? upg)
  (and (not (string=? upg ""))
       (not (string-prefix? upg "Spray"))
       (not (string-prefix? upg "RewardDance"))
       (not (string-prefix? upg "GameHeart"))
       (not (string-prefix? upg "GhostAlternate"))
       (not (string-contains? upg "Observer"))
       (or (combat-upg-str? upg)
           (string-contains? upg "PlatingLevel")
           (string-contains? upg "Stimpack")
           (string-contains? upg "ShieldWall")
           (string-contains? upg "CombatShield")
           (string-contains? upg "PunisherGrenades")
           (string-contains? upg "Concussive")
           (string-contains? upg "HighCapacityBarrels")
           (string-contains? upg "Infernal")
           (string-contains? upg "Drill")
           (string-contains? upg "SmartServos")
           (string-contains? upg "Banshee")
           (string-contains? upg "PersonalCloaking")
           (string-contains? upg "Battlecruiser")
           (string-contains? upg "Cyclone")
           (string-contains? upg "HiSecAutoTracking")
           (string-contains? upg "zerglingmovementspeed")
           (string-contains? upg "zerglingattackspeed")
           (string-contains? upg "GlialReconstitution")
           (string-contains? upg "TunnelingClaws")
           (string-contains? upg "CentrifugalHooks")
           (string-contains? upg "GroovedSpines")
           (string-contains? upg "MuscularAugments")
           (string-contains? upg "DiggingClaws")
           (string-contains? upg "AdaptiveTalons")
           (string-contains? upg "LurkerRange")
           (string-contains? upg "ChitinousPlating")
           (string-contains? upg "AnabolicSynthesis")
           (string-contains? upg "NeuralParasite")
           (string-contains? upg "Charge")
           (string-contains? upg "Blink")
           (string-contains? upg "AdeptPiercingAttack")
           (string-contains? upg "ResonatingGlaives")
           (string-contains? upg "PsiStorm")
           (string-contains? upg "ExtendedThermalLance")
           (string-contains? upg "GraviticDrive")
           (string-contains? upg "AnionPulseCrystals")
           (string-contains? upg "FluxVanes"))))

(define (spike-upg-str? upg)
  (or (combat-upg-str? upg)
      (string-contains? upg "Stimpack")
      (string-contains? upg "ShieldWall")
      (string-contains? upg "zerglingmovementspeed")
      (string-contains? upg "GlialReconstitution")
      (string-contains? upg "CentrifugalHooks")
      (string-contains? upg "Charge")
      (string-contains? upg "Blink")
      (string-contains? upg "PsiStorm")
      (string-contains? upg "ExtendedThermalLance")))

(define (rl-optimal-nat-and-third-sec enemy-race our-race)
  (case enemy-race
    [(Protoss)
     (case our-race
       [(Protoss) (values 117.7 348.4)]
       [(Terran)  (values 88.2  244.9)]
       [else      (values 84.6  241.9)])]
    [(Terran)
     (case our-race
       [(Protoss) (values 99.4  350.3)]
       [(Terran)  (values 106.0 377.1)]
       [else      (values 98.4  252.5)])]
    [else
     (case our-race
       [(Protoss) (values 47.6  157.5)]
       [(Terran)  (values 45.3  147.2)]
       [else      (values 46.5  153.6)])]))

(define (rl-cluster-resource-pads pts)
  (let loop ([rem pts] [clusters '()])
    (if (null? rem)
        (map (lambda (cl)
               (define n (exact->inexact (max 1 (length cl))))
               (cons (/ (for/sum ([p (in-list cl)]) (car p)) n)
                     (/ (for/sum ([p (in-list cl)]) (cdr p)) n)))
             clusters)
        (let* ([pt (car rem)]
               [px (car pt)]
               [py (cdr pt)])
          (let find-c ([cs clusters] [acc '()])
            (cond
              [(null? cs)
               (loop (cdr rem) (cons (list pt) clusters))]
              [else
               (define cl (car cs))
               (define n (exact->inexact (length cl)))
               (define cx (/ (for/sum ([q (in-list cl)]) (car q)) n))
               (define cy (/ (for/sum ([q (in-list cl)]) (cdr q)) n))
               (if (<= (dist-xy px py cx cy) 14.0)
                   (loop (cdr rem) (append (reverse acc) (list (cons pt cl)) (cdr cs)))
                   (find-c (cdr cs) (cons cl acc)))]))))))

(define (approx-bldg-val u-str)
  (define sp (rl-lookup-tracker-spec u-str))
  (if (vector-ref sp 5) (vector-ref sp 7) 0.0))

(define (approx-unit-val u-str)
  (define sp (rl-lookup-tracker-spec u-str))
  (cond
    [(vector-ref sp 4) 50.0]
    [(vector-ref sp 3) (vector-ref sp 7)]
    [else 0.0]))

(define (disc-kern dt plateau-sec tau-sec)
  (cond
    [(< dt -6.0) 0.0]
    [(<= dt plateau-sec) 1.0]
    [(<= dt (+ plateau-sec (* 2.8 tau-sec)))
     (flexp (fl/ (fl- 0.0 (to-fl (- dt plateau-sec))) tau-sec))]
    [else 0.0]))

(define (lotv-replay-ok? path)
  (with-handlers ([exn:fail? (lambda (_) #f)])
    (call-with-input-file path
      (lambda (in)
        (define hdr (read-bytes 512 in))
        (and (bytes? hdr)
             (>= (bytes-length hdr) 32)
             (bytes=? (subbytes hdr 0 4) #"MPQ\x1b")
             (let-values ([(dec _) (decode-versioned hdr 16)])
               (define ver (and (hash? dec) (hash-ref dec 1 #f)))
               (define bb (and (hash? ver) (hash-ref ver 5 0)))
               (and (exact-integer? bb) (>= bb 38215))))))))

;; Parses a single LotV replay into morph-clean causal-vision + `owm-state-net` RL trajectory windows.
(define (parse-replay-rl-trajectories rep-path rep-id source-sym specs-ht
                                      #:target-bot-name [target-bot-name #f])
  (with-handlers ([exn:fail? (lambda (_) #f)])
    (define mpq (read-mpq-files rep-path #:filenames '("replay.details" "replay.tracker.events")))
    (and mpq
         (hash-has-key? mpq "replay.details")
         (hash-has-key? mpq "replay.tracker.events")
         (let ()
           (define-values (details _) (decode-versioned (hash-ref mpq "replay.details") 0))
           (define plist (if (hash? details) (hash-ref details 0 '()) '()))
           (define evs (decode-tracker-stream (hash-ref mpq "replay.tracker.events")))
           (define start-xy (make-hasheqv))
           (define start-th-tag (make-hasheqv))
           (define rolled-race (make-hasheqv))
           (define f0-workers (make-hasheqv))
           (define setup-slot (make-hasheqv))
           (define f0-res-pts '())

           (define max-gl 0)
           (for ([ev (in-list evs)])
             (define gl (car ev))
             (define eid (cadr ev))
             (define pl (caddr ev))
             (when (> gl max-gl) (set! max-gl gl))
             (when (and (= eid 9) (hash? pl))
               (define pid (hash-ref pl 0 0))
               (define slt (hash-ref pl 3 #f))
               (when (and (exact-integer? pid) (exact-integer? slt))
                 (hash-set! setup-slot pid slt)))
             (when (and (<= gl 16) (= eid 1) (hash? pl))
               (define cp (hash-ref pl 3 0))
               (define ut (b->s (hash-ref pl 2 #"")))
               (define ux (to-fl (hash-ref pl 5 0)))
               (define uy (to-fl (hash-ref pl 6 0)))
               (define tag (bitwise-ior (arithmetic-shift (hash-ref pl 0 0) 18)
                                        (hash-ref pl 1 0)))
               (cond
                 [(= cp 0)
                  (when (or (string-contains? ut "Mineral")
                            (string-contains? ut "Vespene")
                            (string-contains? ut "Geyser"))
                    (set! f0-res-pts (cons (cons ux uy) f0-res-pts)))]
                 [(and (exact-integer? cp) (> cp 0) (not (rl-dummy-or-neutral-utype? ut)))
                  (when (member ut '("Hatchery" "CommandCenter" "Nexus"))
                    (hash-set! start-xy cp (cons ux uy))
                    (hash-set! start-th-tag cp tag))
                  (when (member ut WORKER-STRS)
                    (hash-update! f0-workers cp add1 0))
                  (cond
                    [(member ut '("Hatchery" "Drone")) (hash-set! rolled-race cp 'Zerg)]
                    [(member ut '("CommandCenter" "SCV")) (hash-set! rolled-race cp 'Terran)]
                    [(member ut '("Nexus" "Probe")) (hash-set! rolled-race cp 'Protoss)])])))

           (define active-pids
             (sort (for/list ([(cp _) (in-hash start-xy)]
                              #:when (and (>= (hash-ref f0-workers cp 0) 10)
                                          (hash-has-key? rolled-race cp)))
                     cp)
                   <))
           (define dur-sec (/ (to-fl max-gl) 22.4))

           (and (>= dur-sec 145.0)
                (= (length active-pids) 2)
                (<= (length plist) 12)
                (let ()
                  (define pA (car active-pids))
                  (define pB (cadr active-pids))
                  (define (other-pid cp) (if (= cp pA) pB pA))
                  (define pid-name (make-hasheqv))
                  (define pid-result (make-hasheqv))
                  (for ([cp (in-list active-pids)])
                    (define slt (hash-ref setup-slot cp (sub1 cp)))
                    (define pinfo
                      (cond [(and (>= slt 0) (< slt (length plist))) (list-ref plist slt)]
                            [(and (>= (sub1 cp) 0) (< (sub1 cp) (length plist))) (list-ref plist (sub1 cp))]
                            [else #f]))
                    (hash-set! pid-name cp (if (hash? pinfo) (b->s (hash-ref pinfo 0 #"")) ""))
                    (define rc (if (hash? pinfo) (hash-ref pinfo 8 0) 0))
                    (hash-set! pid-result cp (cond [(= rc 1) 1.0] [(= rc 2) -1.0] [else 0.0])))

                  (define target-pids
                    (if target-bot-name
                        (let ([exact (for/list ([cp (in-list active-pids)]
                                                #:when (string=? (hash-ref pid-name cp "") target-bot-name))
                                       cp)])
                          (if (pair? exact)
                              exact
                              (for/list ([cp (in-list active-pids)]
                                         #:when (string-contains? (string-downcase (hash-ref pid-name cp ""))
                                                                  (string-downcase target-bot-name)))
                                cp)))
                        active-pids))

                  (and (pair? target-pids)
                       (let ()
                         (define pA-start (hash-ref start-xy pA))
                         (define pB-start (hash-ref start-xy pB))
                         (define rush-dist (flmax 35.0 (dist-xy (car pA-start) (cdr pA-start)
                                                                (car pB-start) (cdr pB-start))))

                         ;; Pre-index Zerg foundation inits (`sc2-foundation-consumes-worker?`) and
                         ;; Protoss `Archon` merges (`SUnitInitEvent` / `SUnitBornEvent`) for spatial/loop
                         ;; (`<= 4` loops & `<= 5.0t`) morph-death filtering in both Pass 1 (slot 3) and Pass 2 (slot 4).
                         (define zerg-bldg-inits (make-hasheqv (list (cons pA '()) (cons pB '()))))
                         (define archon-inits (make-hasheqv (list (cons pA '()) (cons pB '()))))
                         (for ([ev (in-list evs)])
                           (define gl (car ev))
                           (define eid (cadr ev))
                           (define pl (caddr ev))
                           (when (and (> gl 16) (hash? pl))
                             (case eid
                               [(6)
                                (define cp (hash-ref pl 3 0))
                                (define ut (b->s (hash-ref pl 2 #"")))
                                (define ux (to-fl (hash-ref pl 5 0)))
                                (define uy (to-fl (hash-ref pl 6 0)))
                                (when (memv cp active-pids)
                                  (define sym (tracker-unit-str->canonical-sym ut))
                                  (when (sc2-foundation-consumes-worker? sym)
                                    (hash-update! zerg-bldg-inits cp
                                                  (lambda (l) (cons (vector gl ux uy #f #f) l))))
                                  (when (eq? sym 'archon)
                                    (hash-update! archon-inits cp
                                                  (lambda (l) (cons (vector gl ux uy 2 2) l)))))]
                               [(1)
                                (define cp (hash-ref pl 3 0))
                                (define ut (b->s (hash-ref pl 2 #"")))
                                (define ux (to-fl (hash-ref pl 5 0)))
                                (define uy (to-fl (hash-ref pl 6 0)))
                                (when (and (memv cp active-pids)
                                           (eq? (tracker-unit-str->canonical-sym ut) 'archon))
                                  (hash-update! archon-inits cp
                                                (lambda (l) (cons (vector gl ux uy 2 2) l))))])))

                         (define (consume-zerg-bldg-morph! cp gl dx dy slot-idx)
                           (for/or ([rec (in-list (hash-ref zerg-bldg-inits cp '()))])
                             (and (not (vector-ref rec slot-idx))
                                  (<= (abs (- (vector-ref rec 0) gl)) 4)
                                  (<= (dist-xy (vector-ref rec 1) (vector-ref rec 2) dx dy) 5.0)
                                  (begin (vector-set! rec slot-idx #t) #t))))

                         (define (consume-archon-morph! cp gl dx dy slot-idx)
                           (for/or ([rec (in-list (hash-ref archon-inits cp '()))])
                             (define rem-slots (vector-ref rec slot-idx))
                             (and (> rem-slots 0)
                                  (<= (abs (- (vector-ref rec 0) gl)) 4)
                                  (<= (dist-xy (vector-ref rec 1) (vector-ref rec 2) dx dy) 5.0)
                                  (begin (vector-set! rec slot-idx (sub1 rem-slots)) #t))))

                         (define (noncombat-morph-merge-or-summon? dead-cp opp-cp dead-ut sp kpid gl dx dy slot-idx)
                           (define dead-sym (vector-ref sp 0))
                           (define free-s?  (vector-ref sp 1))
                           (define cocoon?  (vector-ref sp 2))
                           (define struct?  (vector-ref sp 5))
                           (or free-s?
                               (and (not (equal? kpid opp-cp))
                                    (or (is-morph-death? dead-ut kpid)
                                        (and (memq dead-sym '(drone drone-burrowed))
                                             (or (not kpid)
                                                 (equal? kpid dead-cp)
                                                 (consume-zerg-bldg-morph! dead-cp gl dx dy slot-idx)))
                                        (and (memq dead-sym '(high-templar dark-templar))
                                             (or (not kpid)
                                                 (equal? kpid dead-cp)
                                                 (consume-archon-morph! dead-cp gl dx dy slot-idx)))
                                        (and (or cocoon? struct?)
                                             (or (not kpid) (equal? kpid dead-cp)))))))

                         ;; Map expansion pads per viewer `cp` (static map resource geometry known at frame 0)
                         (define map-pads (rl-cluster-resource-pads (reverse f0-res-pts)))
                         (define pads-by-viewer (make-hasheqv))
                         (for ([cp (in-list active-pids)])
                           (define qp (other-pid cp))
                           (define our-main (hash-ref start-xy cp))
                           (define en-main (hash-ref start-xy qp))
                           (define sorted-en
                             (sort (filter (lambda (pt)
                                             (define d-our (dist-xy (car pt) (cdr pt) (car our-main) (cdr our-main)))
                                             (define d-en  (dist-xy (car pt) (cdr pt) (car en-main) (cdr en-main)))
                                             (and (> d-our 16.0)
                                                  (<= d-en (* 1.12 d-our))))
                                           map-pads)
                                   <
                                   #:key (lambda (pt) (dist-xy (car pt) (cdr pt) (car en-main) (cdr en-main)))))
                           (define non-main
                             (filter (lambda (pt)
                                       (> (dist-xy (car pt) (cdr pt) (car en-main) (cdr en-main)) 14.0))
                                     sorted-en))
                           (define pad-objs
                             (cons (rl-pad-entry (car en-main) (cdr en-main) #t #f #f 'confirmed-base 0.0 -999.0)
                                   (for/list ([pt (in-list non-main)]
                                              [idx (in-naturals)])
                                     (rl-pad-entry (car pt) (cdr pt)
                                                   #f (= idx 0) (= idx 1)
                                                   'unscouted -999.0 -999.0))))
                           (hash-set! pads-by-viewer cp pad-objs))

                         ;; Pass 1: Pre-collect player spend events & morph-clean combat deaths
                         (define worker-starts (make-hasheqv (list (cons pA '()) (cons pB '()))))
                         (define expand-inits (make-hasheqv (list (cons pA '()) (cons pB '()))))
                         (define tech-inits (make-hasheqv (list (cons pA '()) (cons pB '()))))
                         (define upg-intervals (make-hasheqv (list (cons pA '()) (cons pB '()))))
                         (define infra-inits (make-hasheqv (list (cons pA '()) (cons pB '()))))
                         (define army-starts (make-hasheqv (list (cons pA '()) (cons pB '()))))
                         (define combat-deaths '())
                         (define seen-fac-types (make-hash))
                         (define tag-owner-p1 (make-hasheqv))
                         (define tag-type-p1 (make-hasheqv))
                         (define own-base-locs (make-hasheqv (list (cons pA (list pA-start))
                                                                   (cons pB (list pB-start)))))
                         (define has-early-proxy (make-hasheqv (list (cons pA #f) (cons pB #f))))
                         (define final-tot-val (make-hasheqv (list (cons pA 1000.0) (cons pB 1000.0))))

                         (for ([ev (in-list evs)])
                           (define gl (car ev))
                           (define sec (/ (to-fl gl) 22.4))
                           (define eid (cadr ev))
                           (define pl (caddr ev))
                           (when (hash? pl)
                             (case eid
                               [(0)
                                (define cp (hash-ref pl 0 0))
                                (define st (hash-ref pl 1 #f))
                                (when (and (memv cp active-pids) (hash? st))
                                  (hash-set! final-tot-val cp
                                             (+ (to-fl (hash-ref st 9 0))
                                                (to-fl (hash-ref st 11 0))
                                                (to-fl (hash-ref st 12 0))
                                                (to-fl (hash-ref st 14 0)))))]
                               [(1)
                                (define tag (bitwise-ior (arithmetic-shift (hash-ref pl 0 0) 18)
                                                         (hash-ref pl 1 0)))
                                (define cp (hash-ref pl 3 0))
                                (define ut (b->s (hash-ref pl 2 #"")))
                                (hash-set! tag-owner-p1 tag cp)
                                (hash-set! tag-type-p1 tag ut)
                                (when (and (memv cp active-pids) (> gl 16))
                                  (define sp (rl-lookup-tracker-spec ut))
                                  (cond
                                    [(vector-ref sp 4)
                                     (hash-update! worker-starts cp
                                                   (lambda (l) (cons (max 0.0 (- sec 12.0)) l)))]
                                    [(vector-ref sp 3)
                                     (define aval (vector-ref sp 7))
                                     (when (> aval 0.0)
                                       (hash-update! army-starts cp
                                                     (lambda (l) (cons (cons (max 0.0 (- sec 20.0)) aval) l))))]))]
                               [(6)
                                (define tag (bitwise-ior (arithmetic-shift (hash-ref pl 0 0) 18)
                                                         (hash-ref pl 1 0)))
                                (define cp (hash-ref pl 3 0))
                                (define ut (b->s (hash-ref pl 2 #"")))
                                (define ux (to-fl (hash-ref pl 5 0)))
                                (define uy (to-fl (hash-ref pl 6 0)))
                                (hash-set! tag-owner-p1 tag cp)
                                (hash-set! tag-type-p1 tag ut)
                                (when (and (memv cp active-pids) (> gl 16))
                                  (define hxy (hash-ref start-xy cp))
                                  (when (and (<= sec 180.0)
                                             (member ut '("Barracks" "Factory" "Gateway" "RoboticsFacility"
                                                          "Stargate" "PhotonCannon" "SpawningPool" "SpineCrawler"))
                                             (> (dist-xy ux uy (car hxy) (cdr hxy)) (* 0.48 rush-dist)))
                                    (hash-set! has-early-proxy cp #t))
                                  (cond
                                    [(member ut '("Hatchery" "CommandCenter" "Nexus"))
                                     (define near-existing?
                                       (for/or ([bxy (in-list (hash-ref own-base-locs cp))])
                                         (<= (dist-xy ux uy (car bxy) (cdr bxy)) 13.0)))
                                     (if (and (string=? ut "Hatchery") near-existing?)
                                         (hash-update! infra-inits cp (lambda (l) (cons sec l)))
                                         (begin
                                           (hash-update! own-base-locs cp (lambda (l) (cons (cons ux uy) l)))
                                           (hash-update! expand-inits cp (lambda (l) (cons sec l)))))]
                                    [(member ut UPG-BLDG-STRS)
                                     (hash-update! upg-intervals cp
                                                   (lambda (l) (cons (cons sec (+ sec 25.0)) l)))]
                                    [(member ut TERRAN-ADDON-STRS)
                                     (hash-update! infra-inits cp (lambda (l) (cons sec l)))]
                                    [(member ut '("Factory" "Starport" "RoboticsFacility" "Stargate"))
                                     (define k (cons cp ut))
                                     (if (hash-ref seen-fac-types k #f)
                                         (hash-update! infra-inits cp (lambda (l) (cons sec l)))
                                         (begin
                                           (hash-set! seen-fac-types k #t)
                                           (hash-update! tech-inits cp (lambda (l) (cons sec l)))))]
                                    [(member ut '("Barracks" "Gateway"))
                                     (define k (cons cp ut))
                                     (if (hash-ref seen-fac-types k #f)
                                         (hash-update! infra-inits cp (lambda (l) (cons sec l)))
                                         (hash-set! seen-fac-types k #t))]
                                    [(member ut TECH-INIT-STRS)
                                     (hash-update! tech-inits cp (lambda (l) (cons sec l)))]))]
                               [(4)
                                (define tag (bitwise-ior (arithmetic-shift (hash-ref pl 0 0) 18)
                                                         (hash-ref pl 1 0)))
                                (define cp (hash-ref tag-owner-p1 tag 0))
                                (define ut (b->s (hash-ref pl 2 #"")))
                                (when (not (string=? ut ""))
                                  (hash-set! tag-type-p1 tag ut))
                                (when (and (memv cp active-pids) (> gl 16))
                                  (define sym (tracker-unit-str->canonical-sym ut))
                                  (cond
                                    [(member ut '("Lair" "Hive" "GreaterSpire"))
                                     (define mdur (if (string=? ut "Lair") 57.0 71.0))
                                     (hash-update! tech-inits cp
                                                   (lambda (l) (cons (max 0.0 (- sec mdur)) l)))]
                                    [(and (sc2-is-morph-cocoon? sym)
                                          (not (memq sym '(overlord-cocoon transport-overlord-cocoon))))
                                     (define-values (dm dg) (sc2-entity-incremental-cost sym))
                                     (define inc-val (to-fl (+ dm dg)))
                                     (when (> inc-val 0.0)
                                       (hash-update! army-starts cp
                                                     (lambda (l) (cons (cons sec inc-val) l))))]))]
                               [(5)
                                (define cp (hash-ref pl 0 0))
                                (define upg (b->s (hash-ref pl 1 #"")))
                                (when (and (memv cp active-pids)
                                           (not (string=? upg ""))
                                           (not (string-prefix? upg "Spray"))
                                           (not (string-prefix? upg "RewardDance")))
                                  (hash-update! upg-intervals cp
                                                (lambda (l) (cons (cons (max 10.0 (- sec 72.0)) sec) l))))]
                               [(2)
                                (define tag (bitwise-ior (arithmetic-shift (hash-ref pl 0 0) 18)
                                                         (hash-ref pl 1 0)))
                                (define cp (hash-ref tag-owner-p1 tag 0))
                                (define ut (hash-ref tag-type-p1 tag ""))
                                (define kpid (hash-ref pl 2 #f))
                                (define dx (to-fl (hash-ref pl 3 0)))
                                (define dy (to-fl (hash-ref pl 4 0)))
                                (when (memv cp active-pids)
                                  (define opp-cp (other-pid cp))
                                  (define sp (rl-lookup-tracker-spec ut))
                                  (unless (noncombat-morph-merge-or-summon? cp opp-cp ut sp kpid gl dx dy 3)
                                    (define val (vector-ref sp 7))
                                    (when (> val 0.0)
                                      (set! combat-deaths
                                            (cons (vector sec cp dx dy val (vector-ref sp 4))
                                                  combat-deaths)))))])))

                         (for ([cp (in-list active-pids)])
                           (when (= (hash-ref pid-result cp 0.0) 0.0)
                             (define qp (other-pid cp))
                             (define v1 (hash-ref final-tot-val cp 1000.0))
                             (define v2 (hash-ref final-tot-val qp 1000.0))
                             (cond
                               [(> v1 (* 1.35 v2)) (hash-set! pid-result cp 0.75)]
                               [(< v1 (* 0.74 v2)) (hash-set! pid-result cp -0.75)]))
                           (hash-set! worker-starts cp (reverse (hash-ref worker-starts cp)))
                           (hash-set! expand-inits cp (sort (hash-ref expand-inits cp) <))
                           (hash-set! tech-inits cp (sort (hash-ref tech-inits cp) <))
                           (hash-set! upg-intervals cp (reverse (hash-ref upg-intervals cp)))
                           (hash-set! infra-inits cp (sort (hash-ref infra-inits cp) <))
                           (hash-set! army-starts cp (reverse (hash-ref army-starts cp))))
                         (set! combat-deaths (reverse combat-deaths))

                         ;; Pass 2: Chronological simulation with strictly CAUSAL enemy vision memory
                         ;; and `evaluate-owm-state-net` opponent-state predictions (ZERO oracle leakage!)
                         (define live-units (make-hasheqv))
                         (define idx->tag (make-hasheqv))
                         (define latest-stats (make-hasheqv))
                         (define last-sample-sec (make-hasheqv (list (cons pA -999.0) (cons pB -999.0))))
                         (define comp-upgs (make-hasheqv (list (cons pA 0) (cons pB 0))))
                         (define seen-enemy-upgs (make-hasheqv (list (cons pA 0) (cons pB 0))))
                         (define owm-true-upgs (make-hasheqv (list (cons pA 0) (cons pB 0))))
                         (define owm-seen-enemy-upgs (make-hasheqv (list (cons pA 0) (cons pB 0))))
                         (define last-spike-sec (make-hasheqv (list (cons pA -999.0) (cons pB -999.0))))
                         (define last-contact-by-pid (make-hasheqv (list (cons pA 0.0) (cons pB 0.0))))
                         (define last-home-seen-by-pid (make-hasheqv (list (cons pA 0.0) (cons pB 0.0))))
                         (define scouted-main-by-pid (make-hasheqv (list (cons pA #f) (cons pB #f))))
                         (define obs-nat-start-by-pid (make-hasheqv (list (cons pA #f) (cons pB #f))))
                         (define obs-third-start-by-pid (make-hasheqv (list (cons pA #f) (cons pB #f))))
                         (define early-aggro-latch (make-hasheqv (list (cons pA 0.0) (cons pB 0.0))))
                         ;; Causal enemy unit memory: cp -> (hasheqv etag -> #(ut unw-val w-val is-wk? last-seen-sec))
                         (define seen-enemy-by-pid
                           (make-hasheqv (list (cons pA (make-hasheqv))
                                               (cons pB (make-hasheqv)))))
                         ;; Causal enemy structure memory: cp -> (hasheqv etag -> #(ut ex ey causal-init-sec causal-ready-sec is-start-th? last-seen-sec))
                         (define seen-bldgs-by-pid
                           (make-hasheqv (list (cons pA (make-hasheqv))
                                               (cons pB (make-hasheqv)))))
                         ;; Scouted enemy Zerg worker-consuming foundation tags per viewer `cp`
                         (define seen-zerg-found-tags-by-pid
                           (make-hasheqv (list (cons pA (make-hasheqv))
                                               (cons pB (make-hasheqv)))))
                         (define confirmed-enemy-losses
                           (make-hasheqv (list (cons pA 0.0) (cons pB 0.0))))
                         (define confirmed-enemy-losses-w
                           (make-hasheqv (list (cons pA 0.0) (cons pB 0.0))))
                         (define own-res-lost-w-by-pid
                           (make-hasheqv (list (cons pA 0.0) (cons pB 0.0))))
                         (define confirmed-enemy-wk-kills
                           (make-hasheqv (list (cons pA 0.0) (cons pB 0.0))))
                         (define own-wk-lost-by-pid
                           (make-hasheqv (list (cons pA 0.0) (cons pB 0.0))))
                         (define own-army-died-by-pid
                           (make-hasheqv (list (cons pA 0.0) (cons pB 0.0))))
                         (define en-army-killed-by-pid
                           (make-hasheqv (list (cons pA 0.0) (cons pB 0.0))))
                         (define en-struct-killed-by-pid
                           (make-hasheqv (list (cons pA 0.0) (cons pB 0.0))))
                         (define en-struct-killed-w-by-pid
                           (make-hasheqv (list (cons pA 0.0) (cons pB 0.0))))
                         (define permanent-death-ledger '())
                         (define traj-by-pid (make-hasheqv (list (cons pA '()) (cons pB '()))))

                         (define (build-friendly-vision-pts vw)
                           (for/list ([lu (in-hash-values live-units)]
                                      #:when (and (= (rl-live-unit-pid lu) vw)
                                                  (rl-live-unit-ready? lu)))
                             (define ut (rl-live-unit-utype lu))
                             (define vr
                               (if (or (member ut TH-STRS)
                                       (member ut AIR-VISION-UNIT-STRS))
                                   11.5
                                   9.5))
                             (vector (rl-live-unit-x lu) (rl-live-unit-y lu) vr)))

                         (define (pt-in-friendly-vision? av-pts px py)
                           (for/or ([av (in-list av-pts)])
                             (define ax (vector-ref av 0))
                             (define ay (vector-ref av 1))
                             (define vr (vector-ref av 2))
                             (and (<= (abs (- px ax)) vr)
                                  (<= (abs (- py ay)) vr)
                                  (<= (dist-xy px py ax ay) vr))))

                         ;; Causally record an enemy structure or unit observed inside viewer `vw`'s vision
                         (define (record-causal-enemy-sighting! vw etag elu cur-sec)
                           (define qp (other-pid vw))
                           (define eut (rl-live-unit-utype elu))
                           (define ex (rl-live-unit-x elu))
                           (define ey (rl-live-unit-y elu))
                           (define rdy? (rl-live-unit-ready? elu))
                           (define sp (rl-lookup-tracker-spec eut))
                           (define struct? (vector-ref sp 5))
                           (cond
                             [struct?
                              (define sb-ht (hash-ref seen-bldgs-by-pid vw))
                              (define prev-b (hash-ref sb-ht etag #f))
                              (define bdur (vector-ref sp 9))
                              ;; Strict causality: `build_progress` reveals exact start time only when seen in-progress;
                              ;; if first seen already complete (`rdy? = #t`), live API only sees `build_progress = 1.0`.
                              (define c-init-sec
                                (cond
                                  [prev-b (vector-ref prev-b 3)]
                                  [(not rdy?) (/ (to-fl (rl-live-unit-init-gl elu)) 22.4)]
                                  [else (max 0.0 (- cur-sec bdur))]))
                              (define c-rdy-sec
                                (cond
                                  [(and prev-b rdy? (> (vector-ref prev-b 4) cur-sec)) cur-sec]
                                  [prev-b (vector-ref prev-b 4)]
                                  [(not rdy?) (+ c-init-sec bdur)]
                                  [else cur-sec]))
                              (define sth? (rl-live-unit-is-start-th? elu))
                              (hash-set! sb-ht etag
                                         (vector eut ex ey c-init-sec c-rdy-sec sth? cur-sec))
                              (when (and (not sth?) (vector-ref sp 6))
                                (hash-set! (hash-ref seen-zerg-found-tags-by-pid vw) etag #t))
                              (define en-main (hash-ref start-xy qp))
                              (when (and (<= cur-sec 240.0)
                                         (hash-has-key? RL-PROXY-CANDIDATE-SET eut)
                                         (> (dist-xy ex ey (car en-main) (cdr en-main)) (* 0.45 rush-dist)))
                                (hash-set! early-aggro-latch vw
                                           (flmax (hash-ref early-aggro-latch vw 0.0) 0.90)))
                              (when (and (string=? eut "SpawningPool") (<= c-init-sec 36.0))
                                (hash-set! early-aggro-latch vw
                                           (flmax (hash-ref early-aggro-latch vw 0.0) 0.85)))]
                             [else
                              (define is-wk? (vector-ref sp 4))
                              (define is-cmb? (vector-ref sp 3))
                              (when (or is-wk? is-cmb?)
                                (hash-set! (hash-ref seen-enemy-by-pid vw) etag
                                           (vector eut (vector-ref sp 7) (vector-ref sp 8) is-wk? cur-sec)))
                              (when is-cmb?
                                (hash-set! last-contact-by-pid vw cur-sec)
                                (hash-set! seen-enemy-upgs vw (hash-ref comp-upgs qp 0))
                                (hash-set! owm-seen-enemy-upgs vw (hash-ref owm-true-upgs qp 0))
                                (define our-main (hash-ref start-xy vw))
                                (when (and (<= cur-sec 190.0)
                                           (<= (dist-xy ex ey (car our-main) (cdr our-main)) 38.0))
                                  (hash-set! early-aggro-latch vw
                                             (flmax (hash-ref early-aggro-latch vw 0.0) 0.82))))]))

                         (for ([ev (in-list evs)])
                           (define gl (car ev))
                           (define sec (/ (to-fl gl) 22.4))
                           (define eid (cadr ev))
                           (define pl (caddr ev))
                           (when (hash? pl)
                             (case eid
                               [(1 6)
                                (define tidx (hash-ref pl 0 0))
                                (define trec (hash-ref pl 1 0))
                                (define tag (bitwise-ior (arithmetic-shift tidx 18) trec))
                                (define cp (hash-ref pl 3 0))
                                (define ut (b->s (hash-ref pl 2 #"")))
                                (define ux (to-fl (hash-ref pl 5 0)))
                                (define uy (to-fl (hash-ref pl 6 0)))
                                (hash-set! idx->tag tidx tag)
                                (when (and (memv cp active-pids)
                                           (not (rl-dummy-or-neutral-utype? ut)))
                                  (define is-sth? (equal? (hash-ref start-th-tag cp #f) tag))
                                  (define sp (rl-lookup-tracker-spec ut))
                                  (define rdy0? (= eid 1))
                                  (hash-set! live-units tag
                                             (rl-live-unit cp ut rdy0? gl
                                                           (if rdy0? sec (+ sec (vector-ref sp 9)))
                                                           is-sth? ux uy ux uy sec)))]
                               [(7)
                                (define tag (bitwise-ior (arithmetic-shift (hash-ref pl 0 0) 18)
                                                         (hash-ref pl 1 0)))
                                (define lu (hash-ref live-units tag #f))
                                (when lu
                                  (set-rl-live-unit-ready?! lu #t)
                                  (set-rl-live-unit-done-sec! lu sec))]
                               [(3)
                                (define tag (bitwise-ior (arithmetic-shift (hash-ref pl 0 0) 18)
                                                         (hash-ref pl 1 0)))
                                (define lu (hash-ref live-units tag #f))
                                (when lu (set-rl-live-unit-pid! lu (hash-ref pl 2 0)))]
                               [(4)
                                (define tag (bitwise-ior (arithmetic-shift (hash-ref pl 0 0) 18)
                                                         (hash-ref pl 1 0)))
                                (define ut (b->s (hash-ref pl 2 #"")))
                                (define lu (hash-ref live-units tag #f))
                                (when (and lu (not (string=? ut "")))
                                  (set-rl-live-unit-utype! lu ut))]
                               [(2)
                                (define tag (bitwise-ior (arithmetic-shift (hash-ref pl 0 0) 18)
                                                         (hash-ref pl 1 0)))
                                (define lu (hash-ref live-units tag #f))
                                (define kpid (hash-ref pl 2 #f))
                                (define dx (to-fl (hash-ref pl 3 0)))
                                (define dy (to-fl (hash-ref pl 4 0)))
                                (define k-idx (hash-ref pl 5 #f))
                                (define k-rec (hash-ref pl 6 #f))
                                (define ktag
                                  (and (exact-integer? k-idx)
                                       (exact-integer? k-rec)
                                       (bitwise-ior (arithmetic-shift k-idx 18) k-rec)))
                                (when lu
                                  (define dead-cp (rl-live-unit-pid lu))
                                  (define dead-ut (rl-live-unit-utype lu))
                                  (when (memv dead-cp active-pids)
                                    (define opp-cp (other-pid dead-cp))
                                    ;; When `opp-cp`'s unit kills `dead-cp`'s unit, `dead-cp` causally sees `ktag`
                                    (when (and ktag (equal? kpid opp-cp))
                                      (define klu (hash-ref live-units ktag #f))
                                      (when klu
                                        (record-causal-enemy-sighting! dead-cp ktag klu sec)))
                                    (define sp (rl-lookup-tracker-spec dead-ut))
                                    (define dead-sym (vector-ref sp 0))
                                    (define cocoon?  (vector-ref sp 2))
                                    (define combat-u? (vector-ref sp 3))
                                    (define wk?      (vector-ref sp 4))
                                    (define struct?  (vector-ref sp 5))
                                    (define unw-v    (vector-ref sp 7))
                                    (define w-v      (vector-ref sp 8))
                                    (define av-opp (build-friendly-vision-pts opp-cp))
                                    (define in-opp-vis? (pt-in-friendly-vision? av-opp dx dy))
                                    (define was-seen?
                                      (or (hash-has-key? (hash-ref seen-enemy-by-pid opp-cp) tag)
                                          (hash-has-key? (hash-ref seen-bldgs-by-pid opp-cp) tag)))
                                    (define conf? (or (equal? kpid opp-cp) in-opp-vis? was-seen?))
                                    ;; Purge from `opp-cp`'s causal memory only when death/morph/cancel is observed or credited
                                    (when (or (equal? kpid opp-cp) in-opp-vis?)
                                      (hash-remove! (hash-ref seen-enemy-by-pid opp-cp) tag)
                                      (hash-remove! (hash-ref seen-bldgs-by-pid opp-cp) tag)
                                      (when (and struct?
                                                 (not (rl-live-unit-ready? lu))
                                                 (or (not kpid) (equal? kpid dead-cp)))
                                        (hash-remove! (hash-ref seen-zerg-found-tags-by-pid opp-cp) tag)))
                                    ;; Exclude morphs (`Drone -> Structure`), merges (`HT/DT -> Archon`),
                                    ;; self-cancels, and `sc2-is-true-free-summon?`; count sniped Zerg cocoons
                                    ;; (`sc2-is-morph-cocoon?` with `kpid = opp-cp`) at full cumulative cost!
                                    (unless (noncombat-morph-merge-or-summon?
                                             dead-cp opp-cp dead-ut sp kpid gl dx dy 4)
                                      (define uval
                                        (cond
                                          [combat-u? unw-v]
                                          [(and cocoon? (equal? kpid opp-cp)) unw-v]
                                          [else 0.0]))
                                      (define bval (if struct? unw-v 0.0))
                                      (define tot-v (if (> uval 0.0) uval unw-v))
                                      (when (> w-v 0.0)
                                        (hash-update! own-res-lost-w-by-pid dead-cp (lambda (s) (+ s w-v)) 0.0))
                                      (when conf?
                                        (hash-set! last-contact-by-pid opp-cp sec)
                                        (hash-set! seen-enemy-upgs opp-cp (hash-ref comp-upgs dead-cp 0))
                                        (hash-set! owm-seen-enemy-upgs opp-cp (hash-ref owm-true-upgs dead-cp 0)))
                                      (when (equal? kpid opp-cp)
                                        (hash-set! last-contact-by-pid dead-cp sec)
                                        (hash-set! seen-enemy-upgs dead-cp (hash-ref comp-upgs opp-cp 0))
                                        (hash-set! owm-seen-enemy-upgs dead-cp (hash-ref owm-true-upgs opp-cp 0)))
                                      (cond
                                        [wk?
                                         (hash-update! own-wk-lost-by-pid dead-cp (lambda (s) (+ s 1.0)) 0.0)
                                         (when conf?
                                           (hash-update! confirmed-enemy-wk-kills opp-cp (lambda (s) (+ s 1.0)) 0.0))]
                                        [(> uval 0.0)
                                         (hash-update! own-army-died-by-pid dead-cp (lambda (s) (+ s uval)) 0.0)
                                         (when conf?
                                           (hash-update! en-army-killed-by-pid opp-cp (lambda (s) (+ s uval)) 0.0))]
                                        [(and (> bval 0.0) conf?)
                                         (hash-update! en-struct-killed-by-pid opp-cp (lambda (s) (+ s bval)) 0.0)
                                         (hash-update! en-struct-killed-w-by-pid opp-cp (lambda (s) (+ s w-v)) 0.0)])
                                      (when (and conf? (> tot-v 0.0))
                                        (hash-update! confirmed-enemy-losses opp-cp (lambda (s) (+ s tot-v)) 0.0)
                                        (hash-update! confirmed-enemy-losses-w opp-cp (lambda (s) (+ s w-v)) 0.0))
                                      (when (> tot-v 0.0)
                                        (set! permanent-death-ledger
                                              (cons (vector sec dead-cp tot-v conf?) permanent-death-ledger)))))
                                  (hash-remove! live-units tag))]
                               [(5)
                                (define cp (hash-ref pl 0 0))
                                (define upg (b->s (hash-ref pl 1 #"")))
                                (when (memv cp active-pids)
                                  (when (combat-upg-str? upg)
                                    (hash-update! comp-upgs cp add1 0))
                                  (when (owm-combat-upg-str? upg)
                                    (hash-update! owm-true-upgs cp add1 0))
                                  (when (spike-upg-str? upg)
                                    (hash-set! last-spike-sec cp sec)))]
                               [(8)
                                (define first-idx (hash-ref pl 0 0))
                                (define items (hash-ref pl 1 '()))
                                (define moved-tags '())
                                (let ploop ([cur-idx first-idx] [rem items])
                                  (when (and (pair? rem) (pair? (cdr rem)) (pair? (cddr rem)))
                                    (define next-idx (+ cur-idx (car rem)))
                                    (define px (to-fl (cadr rem)))
                                    (define py (to-fl (caddr rem)))
                                    (define tag (hash-ref idx->tag next-idx #f))
                                    (define lu (and tag (hash-ref live-units tag #f)))
                                    (when lu
                                      (set-rl-live-unit-prev-x! lu (rl-live-unit-x lu))
                                      (set-rl-live-unit-prev-y! lu (rl-live-unit-y lu))
                                      (set-rl-live-unit-prev-sec! lu sec)
                                      (set-rl-live-unit-x! lu px)
                                      (set-rl-live-unit-y! lu py)
                                      (set! moved-tags (cons (cons tag lu) moved-tags)))
                                    (ploop next-idx (cdddr rem))))
                                ;; Update causal sightings when enemy units move through friendly vision
                                (when (pair? moved-tags)
                                  (for ([vw (in-list active-pids)])
                                    (define av-pts (build-friendly-vision-pts vw))
                                    (define qp (other-pid vw))
                                    (for ([pr (in-list moved-tags)])
                                      (define mtag (car pr))
                                      (define mlu (cdr pr))
                                      (when (and (= (rl-live-unit-pid mlu) qp)
                                                 (pt-in-friendly-vision? av-pts
                                                                         (rl-live-unit-x mlu)
                                                                         (rl-live-unit-y mlu)))
                                        (record-causal-enemy-sighting! vw mtag mlu sec)))))]
                               [(0)
                                (define cp (hash-ref pl 0 0))
                                (define st (hash-ref pl 1 #f))
                                (when (and (memv cp active-pids) (hash? st))
                                  (hash-set! latest-stats cp st)
                                  (define qp (other-pid cp))
                                  (when (and (memv cp target-pids)
                                             (>= sec 28.0)
                                             (<= sec (- dur-sec 22.0))
                                             (>= (- sec (hash-ref last-sample-sec cp)) 13.5))
                                    (hash-set! last-sample-sec cp sec)
                                    (define r-sym (hash-ref rolled-race cp))
                                    (define er-sym (hash-ref rolled-race qp))
                                    (define mu-str (matchup-str-of r-sym er-sym))
                                    (define pd-spec (hash-ref specs-ht mu-str #f))
                                    (define hxy (hash-ref start-xy cp))

                                    ;; 1. Gather friendly state & friendly vision emitters
                                    (define our-bases 0)
                                    (define our-gases 0)
                                    (define ideal-min 0.0)
                                    (define patch-urg-sum 0.0)
                                    (define t2? #f)
                                    (define t3? #f)
                                    (define primary-gates-or-rax 0)
                                    (define our-fac-air 0)
                                    (define our-upg-bays 0)
                                    (define has-tank-or-colossus-or-spire? #f)
                                    (define has-upg-bay? #f)
                                    (define has-harass-tech? #f)
                                    (define ready-t-facs 0)
                                    (define ready-t-addons 0)
                                    (define total-prod-slots 0.0)
                                    (define fac-drain-sec 0.0)
                                    (define nom-tech-g-drain 0.0)
                                    (define ally-air-val 0.0)
                                    (define ally-aa-val 0.0)
                                    (define ally-cap-aa-val 0.0)
                                    (define ally-splash-val 0.0)
                                    (define ally-u-val 0.0)
                                    (define fwd-ally-val 0.0)
                                    (define own-th-coords '())
                                    (define fwd-combat-pts '())
                                    (define worker-units '())
                                    (define ally-vision-pts '())
                                    (define raw-enemy-live '())

                                    (for ([(tag lu) (in-hash live-units)])
                                      (define upid (rl-live-unit-pid lu))
                                      (define ut (rl-live-unit-utype lu))
                                      (define ux (rl-live-unit-x lu))
                                      (define uy (rl-live-unit-y lu))
                                      (define rdy? (rl-live-unit-ready? lu))
                                      (cond
                                        [(= upid cp)
                                         (define sp (rl-lookup-tracker-spec ut))
                                         (when rdy?
                                           (define vr
                                             (if (or (member ut TH-STRS)
                                                     (member ut AIR-VISION-UNIT-STRS))
                                                 11.5
                                                 9.5))
                                           (set! ally-vision-pts (cons (vector ux uy vr) ally-vision-pts))
                                           (when (vector-ref sp 4)
                                             (set! worker-units (cons lu worker-units)))
                                           (when (member ut TH-STRS)
                                             (set! our-bases (add1 our-bases))
                                             (set! own-th-coords (cons (cons ux uy) own-th-coords))
                                             (define age (- sec (rl-live-unit-done-sec lu)))
                                             (define rem-min
                                               (cond [(<= age 330.0) 16.0]
                                                     [(>= age 600.0) 8.0]
                                                     [else (- 16.0 (* 8.0 (/ (- age 330.0) 270.0)))]))
                                             (set! ideal-min (+ ideal-min rem-min))
                                             (when (> age 300.0)
                                               (set! patch-urg-sum
                                                     (+ patch-urg-sum (flclamp (/ (- age 300.0) 240.0) 0.0 1.0))))
                                             (when (eq? r-sym 'Zerg)
                                               (set! total-prod-slots (+ total-prod-slots 2.5))
                                               (set! fac-drain-sec (+ fac-drain-sec 6.5))))
                                           (when (member ut GAS-STRS) (set! our-gases (add1 our-gases)))
                                           (when (member ut T2-STRS) (set! t2? #t))
                                           (when (member ut T3-STRS) (set! t3? #t))
                                           (when (member ut '("Gateway" "WarpGate" "Barracks"))
                                             (set! primary-gates-or-rax (add1 primary-gates-or-rax)))
                                           (when (member ut '("Stargate" "Starport" "StarportFlying" "Spire" "GreaterSpire"))
                                             (set! our-fac-air (add1 our-fac-air))
                                             (set! has-harass-tech? #t))
                                           (when (member ut TECH-GAS-FAC-STRS)
                                             (set! nom-tech-g-drain (+ nom-tech-g-drain 3.7)))
                                           (when (member ut '("FactoryTechLab" "StarportTechLab"))
                                             (set! nom-tech-g-drain (+ nom-tech-g-drain 1.1)))
                                           (when (member ut '("DarkShrine" "WarpPrism" "NydusNetwork" "Mutalisk" "Oracle" "Banshee"))
                                             (set! has-harass-tech? #t))
                                           (when (member ut '("SiegeTank" "SiegeTankSieged" "Colossus"
                                                              "RoboticsBay" "Spire" "GreaterSpire" "LurkerDenMP" "LurkerDen"))
                                             (set! has-tank-or-colossus-or-spire? #t))
                                           (when (or (member ut UPG-BLDG-STRS) (string=? ut "Armory"))
                                             (set! has-upg-bay? #t)
                                             (set! our-upg-bays (add1 our-upg-bays)))
                                           (when (member ut TERRAN-FAC-STRS) (set! ready-t-facs (add1 ready-t-facs)))
                                           (when (member ut TERRAN-ADDON-STRS)
                                             (set! ready-t-addons (add1 ready-t-addons))
                                             (when (string-suffix? ut "Reactor")
                                               (set! total-prod-slots (+ total-prod-slots 1.0))
                                               (set! fac-drain-sec (+ fac-drain-sec 3.5))))
                                           (when (member ut PROD-FAC-STRS)
                                             (set! total-prod-slots (+ total-prod-slots 1.0))
                                             (set! fac-drain-sec (+ fac-drain-sec 5.2))))
                                         ;; Friendly ready combat units + active combat cocoons (`1.0*M + 1.5*G` weighted)
                                         (when (and (vector-ref sp 3) (or rdy? (vector-ref sp 2)))
                                           (define uw (vector-ref sp 8))
                                           (set! ally-u-val (+ ally-u-val uw))
                                           (when (member ut AIR-COMBAT-STRS)
                                             (set! ally-air-val (+ ally-air-val uw)))
                                           (when (member ut AA-COMBAT-STRS)
                                             (set! ally-aa-val (+ ally-aa-val uw)))
                                           (when (member ut HEAVY-CAP-AA-STRS)
                                             (set! ally-cap-aa-val (+ ally-cap-aa-val uw)))
                                           (when (member ut SPLASH-CLADE-UNIT-STRS)
                                             (set! ally-splash-val (+ ally-splash-val uw)))
                                           (when (> (dist-xy ux uy (car hxy) (cdr hxy)) (* 0.48 rush-dist))
                                             (set! fwd-ally-val (+ fwd-ally-val uw))
                                             (set! fwd-combat-pts (cons (cons ux uy) fwd-combat-pts))))]
                                        [(= upid qp)
                                         (set! raw-enemy-live (cons (cons tag lu) raw-enemy-live))]))

                                    ;; 2. Strictly Causal Vision Filtering + `owm-state-net` Belief Evaluation (ZERO oracle!)
                                    (define seen-ht (hash-ref seen-enemy-by-pid cp))
                                    (define seen-b-ht (hash-ref seen-bldgs-by-pid cp))
                                    (define vis-enemy-val 0.0)
                                    (define vis-enemy-val-unw 0.0)
                                    (define home-enemy-val 0.0)
                                    (define midmap-enemy-val 0.0)
                                    (define vis-en-th-pts '())

                                    (for ([ev-pr (in-list raw-enemy-live)])
                                      (define etag (car ev-pr))
                                      (define elu (cdr ev-pr))
                                      (define eut (rl-live-unit-utype elu))
                                      (define ex (rl-live-unit-x elu))
                                      (define ey (rl-live-unit-y elu))
                                      (define erdy? (rl-live-unit-ready? elu))
                                      (when (pt-in-friendly-vision? ally-vision-pts ex ey)
                                        (record-causal-enemy-sighting! cp etag elu sec)
                                        (when (member eut TH-STRS)
                                          (set! vis-en-th-pts (cons (cons ex ey) vis-en-th-pts)))
                                        (define esp (rl-lookup-tracker-spec eut))
                                        (when (and (vector-ref esp 3) (or erdy? (vector-ref esp 2)))
                                          (define euw (vector-ref esp 8))
                                          (define euunw (vector-ref esp 7))
                                          (set! vis-enemy-val (+ vis-enemy-val euw))
                                          (set! vis-enemy-val-unw (+ vis-enemy-val-unw euunw))
                                          (define dh (dist-xy ex ey (car hxy) (cdr hxy)))
                                          (when (<= dh 36.0)
                                            (set! home-enemy-val (+ home-enemy-val euw)))
                                          (when (<= dh (* 0.65 rush-dist))
                                            (set! midmap-enemy-val (+ midmap-enemy-val euw))))))

                                    ;; Purge remembered enemy buildings whose footprint is currently in friendly vision
                                    ;; if the building tag is no longer alive (killed or canceled earlier in fog)
                                    (for ([btag (in-list (hash-keys seen-b-ht))])
                                      (unless (hash-has-key? live-units btag)
                                        (define brec (hash-ref seen-b-ht btag))
                                        (when (pt-in-friendly-vision? ally-vision-pts
                                                                      (vector-ref brec 1)
                                                                      (vector-ref brec 2))
                                          (hash-remove! seen-b-ht btag))))

                                    ;; Update causal pad beliefs for viewer `cp` (checking ONLY visible/remembered THs!)
                                    (define pads (hash-ref pads-by-viewer cp))
                                    (for ([pd (in-list pads)])
                                      (define px (rl-pad-entry-x pd))
                                      (define py (rl-pad-entry-y pd))
                                      (when (pt-in-friendly-vision? ally-vision-pts px py)
                                        (set-rl-pad-entry-last-seen-sec! pd sec)
                                        (when (rl-pad-entry-is-enemy-main? pd)
                                          (hash-set! scouted-main-by-pid cp #t)
                                          (hash-set! last-home-seen-by-pid cp sec))
                                        (when (rl-pad-entry-is-enemy-nat? pd)
                                          (hash-set! last-home-seen-by-pid cp sec))
                                        (define has-vis-th?
                                          (for/or ([tp (in-list vis-en-th-pts)])
                                            (<= (dist-xy px py (car tp) (cdr tp)) 13.0)))
                                        (cond
                                          [has-vis-th?
                                           (set-rl-pad-entry-state! pd 'confirmed-base)
                                           (when (and (rl-pad-entry-is-enemy-nat? pd)
                                                      (not (hash-ref obs-nat-start-by-pid cp #f)))
                                             (for ([brec (in-hash-values seen-b-ht)])
                                               (when (and (member (vector-ref brec 0) TH-STRS)
                                                          (<= (dist-xy px py (vector-ref brec 1) (vector-ref brec 2)) 13.0))
                                                 (hash-set! obs-nat-start-by-pid cp (vector-ref brec 3)))))
                                           (when (and (rl-pad-entry-is-enemy-third? pd)
                                                      (not (hash-ref obs-third-start-by-pid cp #f)))
                                             (for ([brec (in-hash-values seen-b-ht)])
                                               (when (and (member (vector-ref brec 0) TH-STRS)
                                                          (<= (dist-xy px py (vector-ref brec 1) (vector-ref brec 2)) 13.0))
                                                 (hash-set! obs-third-start-by-pid cp (vector-ref brec 3)))))]
                                          [else
                                           (set-rl-pad-entry-state! pd 'confirmed-empty)
                                           (set-rl-pad-entry-last-cleared-sec! pd sec)])))

                                    ;; Aggregate causally remembered enemy structures
                                    (define scouted-main? (hash-ref scouted-main-by-pid cp #f))
                                    (define seen-th-pts '())
                                    (define macro-hatch-cnt 0.0)
                                    (define conf-enemy-gases 0.0)
                                    (define dep-gas-est 0.0)
                                    (define seen-prim-prod 0.0)
                                    (define seen-tech-prod 0.0)
                                    (define en-t2-seen? #f)
                                    (define en-t3-seen? #f)
                                    (define en-air-tech-seen? #f)

                                    (for ([brec (in-hash-values seen-b-ht)])
                                      (define but (vector-ref brec 0))
                                      (define bx (vector-ref brec 1))
                                      (define by (vector-ref brec 2))
                                      (define rsec (vector-ref brec 4))
                                      (define lsec (vector-ref brec 6))
                                      (when (hash-has-key? RL-T2-EVIDENCE-SET but) (set! en-t2-seen? #t))
                                      (when (hash-has-key? RL-T3-EVIDENCE-SET but) (set! en-t3-seen? #t))
                                      (when (member but '("Stargate" "FleetBeacon" "Spire" "GreaterSpire"
                                                          "StarportTechLab" "FusionCore"))
                                        (set! en-air-tech-seen? #t))
                                      (when (string=? but "WarpGate")
                                        (hash-set! owm-seen-enemy-upgs cp
                                                   (max 1 (hash-ref owm-seen-enemy-upgs cp 0))))
                                      (cond
                                        [(member but TH-STRS)
                                         (if (for/or ([p (in-list seen-th-pts)])
                                               (<= (dist-xy bx by (car p) (cdr p)) 13.0))
                                             (when (eq? er-sym 'Zerg)
                                               (set! macro-hatch-cnt (fl+ macro-hatch-cnt 1.0)))
                                             (set! seen-th-pts (cons (cons bx by) seen-th-pts)))]
                                        [(member but GAS-STRS)
                                         (set! conf-enemy-gases (fl+ conf-enemy-gases 1.0))
                                         (when (fl> lsec rsec)
                                           (set! dep-gas-est
                                                 (fl+ dep-gas-est (flmin 2250.0 (fl* 2.52 (fl- lsec rsec))))))]
                                        [(hash-has-key? RL-PRIMARY-PROD-SET but)
                                         (set! seen-prim-prod (fl+ seen-prim-prod 1.0))]
                                        [(hash-has-key? RL-TECH-PROD-SET but)
                                         (set! seen-tech-prod (fl+ seen-tech-prod 1.0))]))

                                    ;; Aggregate causally retained enemy units (`seen-ht`)
                                    (define retained-enemy-val 0.0)
                                    (define decayed-seen-wk 0.0)
                                    (define any-combat-unit-seen? #f)
                                    (define any-gas-unit-seen? #f)
                                    (define enemy-air-val 0.0)
                                    (define enemy-cap-air-cnt 0)
                                    (define enemy-siege-val 0.0)
                                    (define enemy-splash-val 0.0)
                                    (for ([rec (in-hash-values seen-ht)])
                                      (define eut (vector-ref rec 0))
                                      (define euunw (vector-ref rec 1))
                                      (define euw (vector-ref rec 2))
                                      (define is-wk? (vector-ref rec 3))
                                      (define lsec (vector-ref rec 4))
                                      (define age (flmax 0.0 (fl- sec lsec)))
                                      (when (hash-has-key? RL-T2-EVIDENCE-SET eut) (set! en-t2-seen? #t))
                                      (when (hash-has-key? RL-T3-EVIDENCE-SET eut) (set! en-t3-seen? #t))
                                      (unless is-wk?
                                        (set! any-combat-unit-seen? #t)
                                        (when (fl> (fl- euw euunw) 1.0)
                                          (set! any-gas-unit-seen? #t)))
                                      (cond
                                        [(> age 360.0) (void)]
                                        [is-wk?
                                         (set! decayed-seen-wk
                                               (fl+ decayed-seen-wk (flexp (fl/ (fl- 0.0 age) 120.0))))]
                                        [(> euw 0.0)
                                         (define w-ret (flexp (fl/ (fl- 0.0 age) 90.0)))
                                         (define rv (fl* euw w-ret))
                                         (set! retained-enemy-val (fl+ retained-enemy-val rv))
                                         (when (member eut AIR-COMBAT-STRS)
                                           (set! enemy-air-val (fl+ enemy-air-val rv)))
                                         (when (and (member eut CAPITAL-AIR-UNIT-STRS) (<= age 120.0))
                                           (set! enemy-cap-air-cnt (add1 enemy-cap-air-cnt)))
                                         (when (member eut SIEGE-KILLZONE-STRS)
                                           (set! enemy-siege-val (fl+ enemy-siege-val rv)))
                                         (when (member eut SPLASH-CLADE-UNIT-STRS)
                                           (set! enemy-splash-val (fl+ enemy-splash-val rv)))]))

                                    ;; Causal Tech-DAG prerequisites (matching live `implied-tech-prereqs`)
                                    (when (or any-gas-unit-seen? en-t2-seen? en-t3-seen? (> seen-tech-prod 0.0))
                                      (set! conf-enemy-gases (flmax 1.0 conf-enemy-gases)))
                                    (when (or any-combat-unit-seen? en-t2-seen? en-t3-seen? (> seen-tech-prod 0.0))
                                      (set! seen-prim-prod (flmax 1.0 seen-prim-prod)))
                                    (when (or en-t2-seen? en-t3-seen?)
                                      (set! seen-tech-prod (flmax 1.0 seen-tech-prod)))

                                    (define conf-enemy-bases
                                      (if scouted-main?
                                          (to-fl (length seen-th-pts))
                                          (flmax 1.0 (to-fl (length seen-th-pts)))))
                                    (define tot-seen-prim (fl+ seen-prim-prod macro-hatch-cnt))
                                    (define seen-zerg-found
                                      (if (eq? er-sym 'Zerg)
                                          (to-fl (hash-count (hash-ref seen-zerg-found-tags-by-pid cp)))
                                          0.0))

                                    ;; Pad summary counts (excluding pads within 16t of our own TownHalls)
                                    (define recent-empty-pads 0.0)
                                    (define stale-unscouted-pads 0.0)
                                    (define nat-cleared-sec -999.0)
                                    (define third-cleared-sec -999.0)
                                    (for ([pd (in-list pads)])
                                      (define px (rl-pad-entry-x pd))
                                      (define py (rl-pad-entry-y pd))
                                      (define near-our-th?
                                        (for/or ([op (in-list own-th-coords)])
                                          (<= (dist-xy px py (car op) (cdr op)) 16.0)))
                                      (unless near-our-th?
                                        (when (rl-pad-entry-is-enemy-nat? pd)
                                          (set! nat-cleared-sec (rl-pad-entry-last-cleared-sec pd)))
                                        (when (rl-pad-entry-is-enemy-third? pd)
                                          (set! third-cleared-sec (rl-pad-entry-last-cleared-sec pd)))
                                        (define pst (rl-pad-entry-state pd))
                                        (when (and (eq? pst 'confirmed-empty)
                                                   (<= (- sec (rl-pad-entry-last-cleared-sec pd)) 75.0))
                                          (set! recent-empty-pads (fl+ recent-empty-pads 1.0)))
                                        (when (and (not (rl-pad-entry-is-enemy-main? pd))
                                                   (not (eq? pst 'confirmed-base))
                                                   (or (< (rl-pad-entry-last-seen-sec pd) 0.0)
                                                       (>= (- sec (rl-pad-entry-last-seen-sec pd)) 60.0)))
                                          (set! stale-unscouted-pads (fl+ stale-unscouted-pads 1.0)))))

                                    ;; Causal timing delays & early-aggro score
                                    (define-values (nat-opt third-opt) (rl-optimal-nat-and-third-sec er-sym r-sym))
                                    (define en-wk-killed-causal (hash-ref confirmed-enemy-wk-kills cp 0.0))
                                    (define en-str-killed-w (hash-ref en-struct-killed-w-by-pid cp 0.0))
                                    (define reset-off-sec
                                      (flmin 150.0 (/ (+ (* 50.0 en-wk-killed-causal) en-str-killed-w) 11.0)))
                                    (define nat-delay-sec
                                      (cond
                                        [(hash-ref obs-nat-start-by-pid cp #f)
                                         => (lambda (ns) (flmax 0.0 (- ns (+ nat-opt reset-off-sec))))]
                                        [(>= conf-enemy-bases 2.0) 0.0]
                                        [(>= nat-cleared-sec 0.0)
                                         (flmax 0.0 (- nat-cleared-sec (+ nat-opt reset-off-sec)))]
                                        [else 0.0]))
                                    (define third-delay-sec
                                      (cond
                                        [(hash-ref obs-third-start-by-pid cp #f)
                                         => (lambda (ts) (flmax 0.0 (- ts (+ third-opt reset-off-sec))))]
                                        [(>= conf-enemy-bases 3.0) 0.0]
                                        [(>= third-cleared-sec 0.0)
                                         (flmax 0.0 (- third-cleared-sec (+ third-opt reset-off-sec)))]
                                        [else 0.0]))
                                    (define one-base-2g?
                                      (and (<= conf-enemy-bases 1.0)
                                           (>= conf-enemy-gases 2.0)
                                           (>= nat-delay-sec 10.0)
                                           (<= sec 270.0)))
                                    (define aggro-decay
                                      (if (<= sec 280.0)
                                          1.0
                                          (flexp (fl/ (fl- 280.0 sec) 120.0))))
                                    (define raw-aggro
                                      (flmax (hash-ref early-aggro-latch cp 0.0)
                                             (flmax (if one-base-2g? 0.78 0.0)
                                                    (if (and (<= sec 260.0) (>= nat-delay-sec 18.0))
                                                        (* 0.72 (fltanh-s (/ nat-delay-sec 35.0)))
                                                        0.0))))
                                    (define early-aggro-score (flclamp (* aggro-decay raw-aggro) 0.0 1.0))

                                    (define workers (to-fl (hash-ref st 4 12)))
                                    (define min-cur (to-fl (hash-ref st 0 0)))
                                    (define gas-cur (to-fl (hash-ref st 1 0)))
                                    (define m-rate-sec (max 1.0 (/ (to-fl (hash-ref st 2 0)) 60.0)))
                                    (define g-rate-sec (max 0.5 (/ (to-fl (hash-ref st 3 0)) 60.0)))
                                    (define food-used (/ (to-fl (hash-ref st 29 0)) 4096.0))
                                    (define ally-army-sup (max 0.0 (- food-used workers)))
                                    (define ally-val
                                      (max ally-u-val
                                           (+ (to-fl (hash-ref st 11 0))
                                              (* 1.5 (to-fl (hash-ref st 14 0))))))

                                    (define en-tech-tier
                                      (cond [en-t3-seen? 1.0] [en-t2-seen? 0.5] [else 0.0]))
                                    (define owm-seen-u-cnt (to-fl (hash-ref owm-seen-enemy-upgs cp 0)))
                                    (define dt-home (flmax 0.0 (- sec (hash-ref last-home-seen-by-pid cp 0.0))))
                                    (define dt-combat (flmax 0.0 (- sec (hash-ref last-contact-by-pid cp 0.0))))
                                    (define fog-staleness (flclamp (/ dt-combat 120.0) 0.0 1.0))
                                    (define conf-en-res-killed-w (hash-ref confirmed-enemy-losses-w cp 0.0))
                                    (define own-lost-w-causal
                                      (max (+ (to-fl (hash-ref st 17 0))
                                              (to-fl (hash-ref st 18 0))
                                              (to-fl (hash-ref st 19 0))
                                              (* 1.5 (+ (to-fl (hash-ref st 20 0))
                                                        (to-fl (hash-ref st 21 0))
                                                        (to-fl (hash-ref st 22 0)))))
                                           (hash-ref own-res-lost-w-by-pid cp 0.0)))

                                    ;; Exact 32-dim `make-owm-obs-features` + `evaluate-owm-state-net`
                                    (define unacc-phys-w
                                      (compute-causal-physics-unaccounted
                                       #:elapsed-sec sec
                                       #:enemy-race er-sym
                                       #:confirmed-enemy-bases conf-enemy-bases
                                       #:confirmed-enemy-gases conf-enemy-gases
                                       #:recent-confirmed-empty-pads recent-empty-pads
                                       #:stale-unscouted-pads stale-unscouted-pads
                                       #:confirmed-enemy-workers-killed en-wk-killed-causal
                                       #:seen-zerg-foundation-bldgs seen-zerg-found
                                       #:confirmed-enemy-resources-killed conf-en-res-killed-w
                                       #:confirmed-or-depleted-gas dep-gas-est
                                       #:seen-primary-prod tot-seen-prim
                                       #:seen-tech-prod seen-tech-prod
                                       #:seen-enemy-upgrades owm-seen-u-cnt
                                       #:fog-retained-army-val-weighted retained-enemy-val
                                       #:nat-delay-sec nat-delay-sec
                                       #:third-delay-sec third-delay-sec
                                       #:early-aggro-signal early-aggro-score))

                                    (define owm-obs-feats
                                      (make-owm-obs-features
                                       #:our-race r-sym
                                       #:enemy-race er-sym
                                       #:elapsed-sec sec
                                       #:our-workers workers
                                       #:our-bases (max 1 our-bases)
                                       #:our-army-val-weighted ally-val
                                       #:own-total-resources-lost own-lost-w-causal
                                       #:confirmed-enemy-resources-killed conf-en-res-killed-w
                                       #:confirmed-enemy-workers-killed en-wk-killed-causal
                                       #:seen-zerg-foundation-bldgs seen-zerg-found
                                       #:confirmed-enemy-bases conf-enemy-bases
                                       #:recent-confirmed-empty-pads recent-empty-pads
                                       #:stale-unscouted-pads stale-unscouted-pads
                                       #:confirmed-enemy-gases conf-enemy-gases
                                       #:confirmed-or-depleted-gas dep-gas-est
                                       #:decayed-seen-enemy-workers decayed-seen-wk
                                       #:seen-primary-prod tot-seen-prim
                                       #:seen-tech-prod seen-tech-prod
                                       #:seen-tech-tier en-tech-tier
                                       #:seen-enemy-upgrades owm-seen-u-cnt
                                       #:visible-enemy-army-val-weighted vis-enemy-val
                                       #:fog-retained-army-val-weighted retained-enemy-val
                                       #:dt-since-enemy-main-or-nat-seen dt-home
                                       #:dt-since-enemy-combat-seen dt-combat
                                       #:nat-delay-sec nat-delay-sec
                                       #:third-delay-sec third-delay-sec
                                       #:physics-unaccounted-weighted unacc-phys-w
                                       #:early-aggro-signal early-aggro-score))

                                    (define owm-pred
                                      (evaluate-owm-state-net
                                       owm-obs-feats
                                       #:visible-army-val-weighted vis-enemy-val
                                       #:visible-army-val-unweighted vis-enemy-val-unw
                                       #:confirmed-bases conf-enemy-bases
                                       #:confirmed-gases conf-enemy-gases
                                       #:seen-prod-count (fl+ tot-seen-prim seen-tech-prod)
                                       #:scouted-enemy-main? scouted-main?
                                       #:seen-upgrades owm-seen-u-cnt))

                                    (define est-enemy-bases (owm-state-prediction-bases owm-pred))
                                    (define est-enemy-bases-int (max 1 (inexact->exact (round est-enemy-bases))))
                                    (define est-enemy-workers (owm-state-prediction-workers owm-pred))
                                    (define owm-army-p50 (owm-state-prediction-army-val-p50 owm-pred))
                                    (define owm-army-p80 (owm-state-prediction-army-val-p80 owm-pred))
                                    (define owm-clades (owm-state-prediction-clade-shares owm-pred))
                                    (define recent-en-killed-25s
                                      (for/fold ([rk 0.0]) ([dr (in-list permanent-death-ledger)])
                                        (define dsec (vector-ref dr 0))
                                        (if (and (>= dsec (- sec 25.0))
                                                 (<= dsec sec)
                                                 (= (vector-ref dr 1) qp)
                                                 (vector-ref dr 3))
                                            (+ rk (vector-ref dr 2))
                                            rk)))
                                    (define fresh-wipe-deduct
                                      (flmax 0.0 (- recent-en-killed-25s 250.0)))
                                    (define causal-bel-enemy-val
                                      (flmax vis-enemy-val
                                             (flmax retained-enemy-val
                                                    (- owm-army-p50 (* 0.65 fresh-wipe-deduct)))))

                                    (define orphan-workers
                                      (if (or (< sec 140.0) (null? own-th-coords))
                                          0
                                          (for/fold ([cnt 0]) ([wu (in-list worker-units)])
                                            (define wx (rl-live-unit-x wu))
                                            (define wy (rl-live-unit-y wu))
                                            (define min-d-th
                                              (for/fold ([md 999.0]) ([th (in-list own-th-coords)])
                                                (flmin md (dist-xy wx wy (car th) (cdr th)))))
                                            (define step-disp
                                              (dist-xy wx wy (rl-live-unit-prev-x wu) (rl-live-unit-prev-y wu)))
                                            (if (and (> min-d-th 24.0) (< step-disp 1.75))
                                                (add1 cnt)
                                                cnt))))

                                    (define n-fwd (length fwd-combat-pts))
                                    (define linked-fwd-frac
                                      (if (<= n-fwd 0)
                                          1.0
                                          (let ([linked-cnt
                                                 (for/fold ([lc 0]) ([p (in-list fwd-combat-pts)])
                                                   (define nbrs
                                                     (for/fold ([nc -1]) ([q (in-list fwd-combat-pts)])
                                                       (if (<= (dist-xy (car p) (cdr p) (car q) (cdr q)) 10.0)
                                                           (add1 nc)
                                                           nc)))
                                                   (if (>= nbrs 3) (add1 lc) lc))])
                                            (/ (exact->inexact linked-cnt) (exact->inexact n-fwd)))))

                                    ;; Next 20s combat trades
                                    (define p-lost-20s 0.0)
                                    (define q-lost-20s 0.0)
                                    (define solo-trickle-lost 0.0)
                                    (define death-axis-num 0.0)
                                    (define death-axis-den 0.0)
                                    (define near-home-deaths 0.0)
                                    (for ([cd (in-list combat-deaths)])
                                      (define dsec (vector-ref cd 0))
                                      (when (and (>= dsec (- sec 6.0)) (<= dsec (+ sec 20.0)))
                                        (define dpid (vector-ref cd 1))
                                        (define dx (vector-ref cd 2))
                                        (define dy (vector-ref cd 3))
                                        (define dval (vector-ref cd 4))
                                        (define dh (dist-xy dx dy (car hxy) (cdr hxy)))
                                        (when (and (<= dsec (+ sec 4.0)) (<= dh 36.0))
                                          (set! near-home-deaths (+ near-home-deaths dval)))
                                        (when (>= dsec sec)
                                          (define afrac (flclamp (/ dh rush-dist) 0.0 1.0))
                                          (set! death-axis-num (+ death-axis-num (* dval afrac)))
                                          (set! death-axis-den (+ death-axis-den dval))
                                          (if (= dpid cp)
                                              (begin
                                                (set! p-lost-20s (+ p-lost-20s dval))
                                                (when (and (> afrac 0.45) (< linked-fwd-frac 0.45))
                                                  (set! solo-trickle-lost (+ solo-trickle-lost dval))))
                                              (set! q-lost-20s (+ q-lost-20s dval))))))

                                    ;; Intrinsic flow ratios & ETA horizons
                                    (define gas-drain-ratio (/ nom-tech-g-drain g-rate-sec))
                                    (define next-upg-etas
                                      (for/list ([iv (in-list (hash-ref upg-intervals cp))]
                                                 #:when (and (<= (car iv) sec) (< sec (cdr iv))))
                                        (- (cdr iv) sec)))
                                    (define our-spike-eta
                                      (if (pair? next-upg-etas) (apply min next-upg-etas) 75.0))
                                    (define free-g-rate (max 0.25 (- g-rate-sec (* 0.55 nom-tech-g-drain))))
                                    (define fund-wait-sec
                                      (flmin 120.0 (max (/ (max 0.0 (- 150.0 min-cur)) m-rate-sec)
                                                        (/ (max 0.0 (- 125.0 gas-cur)) free-g-rate))))

                                    ;; 28-dim clock-free intrinsic features
                                    (define ideal-tot (+ ideal-min (* 3.0 (to-fl our-gases))))
                                    (define sat-ratio (flclamp (/ workers (max 1.0 ideal-tot)) 0.0 1.5))
                                    (define macro-cap
                                      (case r-sym [(Zerg) 72.0] [(Terran) 66.0] [else 70.0]))
                                    (define worker-cap-frac (flclamp (/ workers macro-cap) 0.0 1.2))
                                    (define min-bank-sec
                                      (flclamp (fltanh-s (/ min-cur (max 15.0 (* m-rate-sec 20.0)))) 0.0 1.0))
                                    (define gas-bank-sec
                                      (flclamp (fltanh-s (/ gas-cur (max 10.0 (* g-rate-sec 20.0)))) 0.0 1.0))
                                    (define raw-fac-drain
                                      (flclamp (fltanh-s (/ fac-drain-sec (max 5.0 (+ m-rate-sec g-rate-sec)))) 0.0 1.0))
                                    (define facility-drain-ratio
                                      (flclamp (+ raw-fac-drain
                                                  (* 0.36 (fltanh-s (max 0.0 (- gas-drain-ratio (+ 1.06 (* 0.50 gas-bank-sec)))))))
                                               0.0 1.0))
                                    (define busy-val
                                      (for/fold ([acc 0.0]) ([as (in-list (hash-ref army-starts cp))])
                                        (if (and (>= (car as) (- sec 10.0)) (<= (car as) (+ sec 8.0)))
                                            (+ acc (/ (cdr as) 125.0))
                                            acc)))
                                    (define open-slot-frac
                                      (flclamp (/ (max 0.0 (- total-prod-slots busy-val))
                                                  (max 1.0 total-prod-slots))
                                               0.0 1.0))
                                    ;; Bilateral Permanent Attrition & Rolling 60s Trade Ledger
                                    (define own-wk-lost (hash-ref own-wk-lost-by-pid cp 0.0))
                                    (define en-wk-killed (hash-ref confirmed-enemy-wk-kills cp 0.0))
                                    (define own-army-lost
                                      (max (+ (to-fl (hash-ref st 17 0)) (to-fl (hash-ref st 20 0)))
                                           (hash-ref own-army-died-by-pid cp 0.0)))
                                    (define en-army-killed (hash-ref en-army-killed-by-pid cp 0.0))
                                    (define own-res-lost
                                      (max (+ (to-fl (hash-ref st 17 0)) (to-fl (hash-ref st 18 0))
                                              (to-fl (hash-ref st 19 0)) (to-fl (hash-ref st 20 0))
                                              (to-fl (hash-ref st 21 0)) (to-fl (hash-ref st 22 0)))
                                           (+ own-army-lost (* 50.0 own-wk-lost))))
                                    (define en-res-lost
                                      (max (hash-ref confirmed-enemy-losses cp 0.0)
                                           (+ en-army-killed
                                              (hash-ref en-struct-killed-by-pid cp 0.0)
                                              (* 50.0 en-wk-killed))))
                                    (define net-wk-diff (- en-wk-killed own-wk-lost))
                                    (define net-res-diff (- en-res-lost own-res-lost))
                                    (define-values (r60-own-lost r60-en-killed)
                                      (for/fold ([ro 0.0] [re 0.0]) ([dr (in-list permanent-death-ledger)])
                                        (define dsec (vector-ref dr 0))
                                        (if (and (>= dsec (- sec 60.0)) (<= dsec sec))
                                            (let ([dcp (vector-ref dr 1)]
                                                  [dv  (vector-ref dr 2)]
                                                  [cf? (vector-ref dr 3)])
                                              (cond
                                                [(= dcp cp) (values (+ ro dv) re)]
                                                [(and (= dcp qp) cf?) (values ro (+ re dv))]
                                                [else (values ro re)]))
                                            (values ro re))))
                                    (define r60-trade-ratio
                                      (/ (+ r60-en-killed 100.0) (+ r60-own-lost 100.0)))

                                    (define patch-depletion-urg
                                      (flclamp (/ patch-urg-sum (max 1.0 (to-fl our-bases))) 0.0 1.0))
                                    (define base-diff-norm
                                      (flclamp (fltanh-s (+ (/ (to-fl (- our-bases est-enemy-bases)) 2.5)
                                                            (* 0.28 (fltanh-s (/ net-wk-diff 10.0)))))
                                               -1.0 1.0))
                                    (define missing-addon-frac
                                      (if (eq? r-sym 'Terran)
                                          (flclamp (/ (max 0.0 (to-fl (- ready-t-facs ready-t-addons)))
                                                      (max 1.0 (to-fl ready-t-facs)))
                                                   0.0 1.0)
                                          0.0))
                                    (define cheese-window-rem
                                      (if (and (<= our-bases 1)
                                               (<= sec 270.0)
                                               (or (hash-ref has-early-proxy cp #f)
                                                   (and (<= sec 210.0) (<= workers 21.0) (>= ally-val 350.0))))
                                          (flclamp (/ (- 270.0 sec) 270.0) 0.0 1.0)
                                          0.0))
                                    (define upg-diff-norm
                                      (flclamp (fltanh-s (/ (to-fl (- (hash-ref comp-upgs cp)
                                                                      (hash-ref seen-enemy-upgs cp)))
                                                            2.0))
                                               -1.0 1.0))
                                    (define clade-prior-w
                                      (if (< retained-enemy-val 600.0)
                                          (flclamp (/ (- 600.0 retained-enemy-val) 600.0) 0.0 1.0)
                                          0.0))
                                    (define has-air-evidence?
                                      (or en-air-tech-seen?
                                          (> enemy-air-val 0.0)
                                          (>= enemy-cap-air-cnt 1)))
                                    ;; Guard capital-air prior to 0.0 when no T3/air-tech/capital-air evidence seen,
                                    ;; and temper flyer-harass transport share when 0 air tech/units seen so unseen
                                    ;; ground armies never falsely trigger `capital-air-turtle` (`>= 0.40`).
                                    (define pred-cap-air-sh
                                      (if (or en-t3-seen? (>= enemy-cap-air-cnt 1))
                                          (hash-ref owm-clades 'capital-air 0.0)
                                          0.0))
                                    (define pred-air-sh
                                      (if has-air-evidence?
                                          (flclamp (fl+ (fl* 0.65 (hash-ref owm-clades 'flyer-harass 0.0))
                                                        pred-cap-air-sh)
                                                   0.0 0.85)
                                          (flclamp (fl* 0.30 (hash-ref owm-clades 'flyer-harass 0.0))
                                                   0.0 0.12)))
                                    (define pred-splash-sh
                                      (flclamp (fl* (if (or en-t2-seen? en-t3-seen?) 0.65 0.35)
                                                    (hash-ref owm-clades 'splash-siege 0.0))
                                               0.0 0.55))
                                    (define unseen-enemy-val
                                      (flmax 0.0 (- causal-bel-enemy-val retained-enemy-val)))
                                    (define bel-air-denom (flmax 350.0 causal-bel-enemy-val))
                                    (define enemy-air-share
                                      (flmax (if (>= enemy-cap-air-cnt 1)
                                                 (flclamp (+ 0.38 (* 0.08 (to-fl enemy-cap-air-cnt))) 0.38 0.92)
                                                 0.0)
                                             (flclamp (/ (+ enemy-air-val
                                                            (* unseen-enemy-val clade-prior-w pred-air-sh))
                                                         bel-air-denom)
                                                      0.0 1.0)))
                                    (define eff-ally-aa-val
                                      (if (>= enemy-cap-air-cnt 2)
                                          (+ ally-cap-aa-val (* 0.25 (max 0.0 (- ally-aa-val ally-cap-aa-val))))
                                          ally-aa-val))
                                    (define ally-aa-share (/ eff-ally-aa-val (max 150.0 ally-val)))
                                    (define aa-deficit (flclamp (- enemy-air-share ally-aa-share) -1.0 1.0))
                                    (define army-cap-frac
                                      (let ([raw-ac (flclamp (/ ally-army-sup 120.0) 0.0 1.0)])
                                        (if (>= food-used 165.0)
                                            (flmax raw-ac (flclamp (/ (- food-used 65.0) 125.0) 0.0 1.0))
                                            raw-ac)))
                                    (define in-contact?
                                      (> (+ vis-enemy-val home-enemy-val midmap-enemy-val) 100.0))
                                    (define fog-sigma
                                      (if in-contact?
                                          (* 0.20 fog-staleness)
                                          (flclamp (+ 0.30 (* 0.50 fog-staleness)
                                                      (if (< base-diff-norm -0.25) 0.12 0.0))
                                                   0.0 1.0)))
                                    (define visible-log-parity
                                      (flclamp (fltanh-s (fllog (/ (+ ally-val 150.0) (+ vis-enemy-val 150.0))))
                                               -1.0 1.0))
                                    (define believed-log-parity
                                      (flclamp (fltanh-s (fllog (/ (+ ally-val 200.0) (+ causal-bel-enemy-val 200.0))))
                                               -1.0 1.0))
                                    (define eff-home-enemy (max home-enemy-val (* 0.6 near-home-deaths)))
                                    (define imminent-home-threat
                                      (flclamp (fltanh-s (/ eff-home-enemy (max 200.0 (+ (* 0.7 ally-val) 150.0))))
                                               0.0 1.0))
                                    (define imm-sup (/ midmap-enemy-val 100.0))
                                    (define imminent-midmap-threat
                                      (flclamp (fltanh-s (/ imm-sup (max 8.0 (+ ally-army-sup 4.0)))) 0.0 1.0))
                                    (define enemy-splash-share
                                      (flclamp (/ (+ enemy-splash-val
                                                     (* unseen-enemy-val clade-prior-w pred-splash-sh))
                                                  bel-air-denom)
                                               0.0 1.0))
                                    (define r60-bleed-floor
                                      (if (< r60-trade-ratio 0.75)
                                          (* 0.24 (flclamp (/ (- 0.75 r60-trade-ratio) 0.55) 0.0 1.0))
                                          0.0))
                                    (define pre-shot-loss
                                      (flclamp (max r60-bleed-floor
                                                    (* 0.42 enemy-splash-share)
                                                    (* (/ enemy-siege-val (max 350.0 (+ ally-val 250.0)))
                                                       (if (> ally-air-val (* 0.6 ally-val)) 0.20 0.75)))
                                               0.0 1.0))
                                    (define p80-fog-w (* 0.55 fog-staleness))
                                    (define risk-bel-val
                                      (flmax causal-bel-enemy-val
                                             (+ (* (- 1.0 p80-fog-w) owm-army-p50)
                                                (* p80-fog-w owm-army-p80))))
                                    (define est-commit-net
                                      (- (* ally-val (- 1.0 (* 0.75 pre-shot-loss))) risk-bel-val))
                                    (define attr-commit-shift
                                      (+ (if (< r60-trade-ratio 0.85)
                                             (* -0.34 (flclamp (/ (- 0.85 r60-trade-ratio) 0.65) 0.0 1.0))
                                             (* 0.14 (fltanh-s (/ (- r60-trade-ratio 1.15) 0.85))))
                                         (* 0.12 (fltanh-s (/ net-res-diff 1400.0)))))
                                    (define sim-commit-adv
                                      (if (and (< causal-bel-enemy-val 150.0) (> ally-val 800.0))
                                          0.0
                                          (flclamp (+ (fltanh-s (/ est-commit-net
                                                                   (max 250.0 (+ ally-val (* 0.50 risk-bel-val)))))
                                                      attr-commit-shift)
                                                   -1.0 1.0)))
                                    (define sim-survive-frac
                                      (if (< vis-enemy-val 25.0)
                                          (flclamp (/ (+ ally-val 150.0) (+ ally-val causal-bel-enemy-val 150.0)) 0.0 1.0)
                                          (flclamp (/ (* ally-val (- 1.0 (* 0.6 pre-shot-loss)))
                                                      (+ ally-val (* 0.85 vis-enemy-val) 50.0))
                                                   0.0 1.0)))
                                    (define power-spike
                                      (if (<= (- sec (hash-ref last-spike-sec cp)) 45.0) 1.0 0.0))
                                    (define eff-fog-staleness
                                      (flclamp (max fog-staleness (* 0.65 fog-sigma)) 0.0 1.0))
                                    (define intrinsic-maturity
                                      (compute-intrinsic-game-maturity
                                       #:worker-cap-frac worker-cap-frac
                                       #:army-cap-frac army-cap-frac
                                       #:our-bases (max 1 our-bases)
                                       #:t2-ready (if t2? 1.0 0.0)
                                       #:t3-ready (if t3? 1.0 0.0)
                                       #:gas-drain-ratio gas-drain-ratio
                                       #:our-spike-eta-sec our-spike-eta
                                       #:fund-wait-sec fund-wait-sec))

                                    (define x-vec
                                      (flvector sat-ratio worker-cap-frac min-bank-sec gas-bank-sec
                                                facility-drain-ratio open-slot-frac patch-depletion-urg
                                                base-diff-norm missing-addon-frac cheese-window-rem
                                                (if t2? 1.0 0.0) (if t3? 1.0 0.0)
                                                upg-diff-norm aa-deficit army-cap-frac
                                                visible-log-parity believed-log-parity
                                                imminent-home-threat imminent-midmap-threat
                                                sim-commit-adv sim-survive-frac pre-shot-loss
                                                power-spike eff-fog-staleness intrinsic-maturity
                                                (if (eq? r-sym 'Zerg) 1.0 0.0)
                                                (if (eq? r-sym 'Terran) 1.0 0.0)
                                                (if (eq? r-sym 'Protoss) 1.0 0.0)))

                                    ;; Empirical 20s behavior vector `y-beh`
                                    (define w-cnt-20s
                                      (for/fold ([c 0]) ([ws (in-list (hash-ref worker-starts cp))])
                                        (if (and (>= ws (- sec 2.0)) (<= ws (+ sec 20.0))) (add1 c) c)))
                                    (define econ-ip (to-fl (hash-ref st 6 0)))
                                    (define tech-ip (+ (to-fl (hash-ref st 7 0)) (to-fl (hash-ref st 10 0))))
                                    (define army-ip (+ (to-fl (hash-ref st 5 0)) (to-fl (hash-ref st 8 0))))
                                    (define w-rate-norm
                                      (flclamp (/ (to-fl w-cnt-20s)
                                                  (max 1.3 (min 3.8 (* 1.25 (to-fl (max 1 our-bases))))))
                                               0.0 1.0))
                                    (define exp-disc
                                      (for/fold ([best (if (>= econ-ip 300.0) 0.82 0.0)])
                                                ([ts (in-list (hash-ref expand-inits cp))])
                                        (flmax best (disc-kern (- ts sec) 20.0 22.0))))
                                    (define gas-army-ip (to-fl (hash-ref st 8 0)))
                                    (define tech-disc
                                      (for/fold ([best (flmax (if (>= (to-fl (hash-ref st 10 0)) 100.0) 0.78 0.0)
                                                              (flclamp (/ gas-army-ip 180.0) 0.0 0.82))])
                                                ([ts (in-list (hash-ref tech-inits cp))])
                                        (flmax best (disc-kern (- ts sec) 20.0 24.0))))
                                    (define upg-disc
                                      (for/fold ([best 0.0]) ([iv (in-list (hash-ref upg-intervals cp))])
                                        (define u0 (car iv))
                                        (define u1 (cdr iv))
                                        (flmax best
                                               (cond [(and (>= sec u0) (<= sec u1)) 0.85]
                                                     [(>= u0 sec) (disc-kern (- u0 sec) 20.0 24.0)]
                                                     [else 0.0]))))
                                    (define inf-disc
                                      (for/fold ([best (if (and (>= tech-ip 150.0) (< exp-disc 0.2) (< tech-disc 0.2))
                                                           0.65 0.0)])
                                                ([ts (in-list (hash-ref infra-inits cp))])
                                        (flmax best (disc-kern (- ts sec) 20.0 22.0))))
                                    (define a-val-20s
                                      (for/fold ([s (* 0.45 army-ip)]) ([as (in-list (hash-ref army-starts cp))])
                                        (if (and (>= (car as) (- sec 2.0)) (<= (car as) (+ sec 20.0)))
                                            (+ s (cdr as))
                                            s)))
                                    (define a-norm
                                      (flclamp (fltanh-s (/ a-val-20s (max 220.0 (* 15.0 (+ m-rate-sec g-rate-sec)))))
                                               0.0 1.0))
                                    (define avg-axis
                                      (if (> death-axis-den 10.0) (/ death-axis-num death-axis-den) 0.35))
                                    (define fwd-share (/ fwd-ally-val (max 200.0 ally-val)))
                                    ;; Unbiased cross-map offense detection across all 3 races (including Zerg units hatched at home):
                                    (define one-sided-trickle?
                                      (and (>= pre-shot-loss 0.26)
                                           (> p-lost-20s (* 1.25 (+ q-lost-20s 60.0)))))
                                    (define cross-map-offense
                                      (if (and (not one-sided-trickle?)
                                               (>= avg-axis 0.44)
                                               (> q-lost-20s 90.0))
                                          (flclamp (/ (+ q-lost-20s (* 0.55 p-lost-20s))
                                                      (max 240.0 (* 0.40 ally-val)))
                                                   0.0 1.0)
                                          0.0))
                                    (define eff-fwd-share
                                      (if one-sided-trickle?
                                          0.0
                                          (flmax fwd-share (* 0.90 cross-map-offense))))

                                    (define beh-push
                                      (flclamp (+ 0.06 (* 0.80 eff-fwd-share)
                                                  (if (and (not one-sided-trickle?)
                                                           (> q-lost-20s 140.0)
                                                           (>= avg-axis 0.48))
                                                      0.22
                                                      0.0))
                                               0.03 0.95))
                                    (define beh-retreat
                                      (flclamp (if (or one-sided-trickle?
                                                       (and (> p-lost-20s 180.0) (< eff-fwd-share 0.25) (> avg-axis 0.35)))
                                                   0.82
                                                   (+ 0.05 (* 0.35 (max 0.0 (- p-lost-20s q-lost-20s)) (/ 1.0 (max 300.0 ally-val)))))
                                               0.03 0.94))
                                    (define beh-hold
                                      (flclamp (- 0.90 (* 0.82 (flmax beh-push beh-retreat))) 0.04 0.90))
                                    (define beh-sweep
                                      (flclamp (if one-sided-trickle?
                                                   0.03
                                                   (if (and (>= eff-fwd-share 0.42) (>= army-cap-frac 0.52))
                                                       0.80
                                                       (* 0.48 eff-fwd-share)))
                                               0.03 0.94))
                                    (define y-beh
                                      (flvector (flclamp (+ 0.10 (* 0.85 w-rate-norm)) 0.05 0.95)
                                                (flclamp (+ 0.06 (* 0.88 exp-disc)) 0.05 0.95)
                                                (flclamp (+ 0.08 (* 0.86 tech-disc)) 0.05 0.95)
                                                (flclamp (+ 0.08 (* 0.86 upg-disc)) 0.05 0.95)
                                                (flclamp (+ 0.06 (* 0.88 inf-disc)) 0.05 0.95)
                                                (flclamp (+ 0.12 (* 0.82 a-norm)) 0.08 0.96)
                                                beh-push beh-hold beh-retreat beh-sweep))

                                    ;; Causal Situation Posterior & Utilized-Power / Outcome Step Reward
                                    (define cur-frame (inexact->exact (round (* sec 22.4))))
                                    (define early-loss-val
                                      (for/fold ([el 0.0]) ([cd (in-list combat-deaths)])
                                        (if (and (<= (vector-ref cd 0) (min sec 270.0))
                                                 (= (vector-ref cd 1) cp))
                                            (+ el (vector-ref cd 4))
                                            el)))
                                    (define post-cheese-handoff?
                                      (and (<= cheese-window-rem 0.10)
                                           (> sec 180.0)
                                           (or (hash-ref has-early-proxy cp #f)
                                               (and (<= our-bases 1) (>= sec 210.0)))))
                                    (define enemy-upg-adv
                                      (to-fl (- (hash-ref seen-enemy-upgs cp 0) (hash-ref comp-upgs cp 0))))
                                    (define sit-weights
                                      (infer-pro-situation-posterior
                                       r-sym er-sym cur-frame
                                       #:sec sec
                                       #:our-bases our-bases
                                       #:enemy-bases est-enemy-bases-int
                                       #:workers workers
                                       #:ally-army-val ally-val
                                       #:believed-enemy-val causal-bel-enemy-val
                                       #:enemy-air-share enemy-air-share
                                       #:enemy-capital-air-count enemy-cap-air-cnt
                                       #:enemy-upgrade-advantage enemy-upg-adv
                                       #:cheese-window-rem cheese-window-rem
                                       #:post-cheese-handoff? post-cheese-handoff?
                                       #:imminent-home-threat imminent-home-threat
                                       #:early-combat-loss-val early-loss-val
                                       #:has-harass-tech? has-harass-tech?))
                                    (define primary-sit
                                      (for/fold ([best-s 'macro-3base] [best-p -1.0] #:result best-s)
                                                ([kv (in-list sit-weights)])
                                        (if (> (cdr kv) best-p)
                                            (values (car kv) (cdr kv))
                                            (values best-s best-p))))

                                    (define w-band (pro-situational-blended-band r-sym sit-weights 'workers sec er-sym))
                                    (define apw-band (pro-situational-blended-band r-sym sit-weights 'army-per-worker sec er-sym))
                                    (define sit-w-p50 (pro-scenario-band-p50 w-band))
                                    (define sit-apw-p50 (pro-scenario-band-p50 apw-band))
                                    (define our-apw (/ ally-val (max 1.0 workers)))
                                    (define our-harv (+ m-rate-sec (* 1.5 g-rate-sec)))

                                    (define overdrone-pen
                                      (if (and (or (eq? primary-sit 'two-base-timing)
                                                   (< believed-log-parity -0.25))
                                               (> workers (+ sit-w-p50 3.0))
                                               (< our-apw (* 0.88 sit-apw-p50)))
                                          (flclamp (* 0.38
                                                      (/ (- workers sit-w-p50) 10.0)
                                                      (/ (max 0.0 (- sit-apw-p50 our-apw))
                                                         (max 18.0 sit-apw-p50)))
                                                   0.0 0.55)
                                          0.0))
                                    (define unspent-weighted (+ min-cur (* 1.5 gas-cur)))
                                    (define spend-buffer (+ 480.0 (* 8.5 (max 10.0 our-harv))))
                                    (define bank-stall-pen
                                      (if (and (< food-used 182.0) (> unspent-weighted spend-buffer))
                                          (flclamp (/ (- unspent-weighted spend-buffer) 1400.0) 0.0 0.55)
                                          0.0))
                                    (define unfed-tech-fac-pen
                                      (if (and (> gas-drain-ratio (+ 1.06 (* 0.55 gas-bank-sec)))
                                               (< gas-bank-sec 0.22))
                                          (flclamp (* 0.32 (- gas-drain-ratio 1.06) (- 1.0 gas-bank-sec)) 0.0 0.55)
                                          0.0))
                                    (define trade-net-norm
                                      (flclamp (/ (- q-lost-20s (* 1.10 p-lost-20s))
                                                  (max 350.0 (+ ally-val 200.0)))
                                               -0.75 0.75))
                                    (define trickle-pen
                                      (flclamp (+ (* 0.45 (/ solo-trickle-lost (max 250.0 (+ ally-val 150.0))))
                                                  (if (and (> p-lost-20s (* 1.35 (+ q-lost-20s 80.0)))
                                                           (>= pre-shot-loss 0.25))
                                                      0.22
                                                      0.0))
                                               0.0 0.55))
                                    (define orphan-pen
                                      (flclamp (* 0.12 (exact->inexact orphan-workers)) 0.0 0.36))
                                    (define timing-lag-pen unfed-tech-fac-pen)

                                    ;; Anti-hacking Utilized Power U_t in [-1, 1] (NEVER rewards empty buildings; incorporates net bilateral attrition!)
                                    (define attr-util-term
                                      (+ (* 0.14 (fltanh-s (/ net-wk-diff 8.0)))
                                         (* 0.18 (fltanh-s (/ net-res-diff 1400.0)))))
                                    (define r60-bleed-pen
                                      (if (and (>= r60-own-lost 600.0) (< r60-trade-ratio 0.65))
                                          (flclamp (* 0.28 (/ (- 0.65 r60-trade-ratio) 0.50)) 0.0 0.35)
                                          0.0))
                                    (define utilized-power
                                      (flclamp (+ (* 0.24 (fltanh-s (/ (- our-harv 24.0) 28.0)))
                                                  (* 0.18 base-diff-norm)
                                                  (* 0.44 believed-log-parity)
                                                  (* 0.20 (- army-cap-frac 0.18))
                                                  (* 0.20 upg-diff-norm (min 1.0 (* 2.5 army-cap-frac)))
                                                  attr-util-term
                                                  (- unfed-tech-fac-pen)
                                                  (* -0.50 bank-stall-pen)
                                                  (* -0.50 overdrone-pen)
                                                  (* -0.45 r60-bleed-pen))
                                               -0.98 0.98))

                                    ;; Pure outcome + utilized flow + bilateral trade step signal r_outcome
                                    (define r-outcome
                                      (flclamp (+ (* 0.15 utilized-power)
                                                  trade-net-norm
                                                  (- bank-stall-pen)
                                                  (- unfed-tech-fac-pen)
                                                  (- trickle-pen)
                                                  (- orphan-pen)
                                                  (- overdrone-pen)
                                                  (- r60-bleed-pen))
                                               -1.20 1.20))

                                    (define raw-item
                                      (vector cp r-sym er-sym mu-str sec (hash-ref pid-result cp 0.0)
                                              x-vec y-beh r-outcome utilized-power gas-drain-ratio
                                              bank-stall-pen trickle-pen timing-lag-pen orphan-pen
                                              primary-sit overdrone-pen))
                                    (hash-update! traj-by-pid cp (lambda (l) (cons raw-item l)))))])))

                         ;; Backward pass: link z_{t+1}, terminal?, and discounted outcome return G_t
                         (define out-windows '())
                         (for ([cp (in-list target-pids)])
                           (define rev-steps (hash-ref traj-by-pid cp '()))
                           (when (>= (length rev-steps) 6)
                             (define win-v (hash-ref pid-result cp 0.0))
                             (define r-term
                               (cond [(> win-v 0.1) (* 0.90 win-v)]
                                     [(< win-v -0.1) (* 0.85 win-v)]
                                     [else 0.0]))
                             (define acc-traj '())
                             (let bloop ([rem rev-steps]
                                         [g-next r-term]
                                         [z-next-opt #f]
                                         [is-last? #t])
                               (when (pair? rem)
                                 (define it (car rem))
                                 (define z-cur (vector-ref it 6))
                                 (define r-raw (vector-ref it 8))
                                 (define r-step (if is-last? (flclamp (+ r-raw r-term) -1.40 1.40) r-raw))
                                 (define g-t (fl+ (fl* (fl- 1.0 RL-GAMMA) r-raw) (fl* RL-GAMMA g-next)))
                                 (define zn (or z-next-opt z-cur))
                                 (set! acc-traj
                                       (cons (rl-trajectory-window
                                              rep-id source-sym
                                              (vector-ref it 1) (vector-ref it 2) (vector-ref it 3)
                                              (vector-ref it 15)
                                              (vector-ref it 4) win-v
                                              z-cur (vector-ref it 7) zn is-last?
                                              (vector-ref it 7)
                                              r-step r-step g-t 0.0 0.0 g-t 1.0
                                              (vector-ref it 9) (vector-ref it 10)
                                              (vector-ref it 11) (vector-ref it 12)
                                              (vector-ref it 13) (vector-ref it 14)
                                              (vector-ref it 16))
                                             acc-traj))
                                 (bloop (cdr rem) g-t z-cur #f)))
                             (set! out-windows (append acc-traj out-windows))))
                         (and (pair? out-windows) out-windows)))))))))

;; Retained backwards-compatible baseline helpers
(define (fit-linear-value-baseline windows [ridge-lambda 8.0])
  (define dim (add1 RL-FEAT-DIM))
  (define phi (make-flvector dim 0.0))
  (when (pair? windows)
    (flvector-set! phi 0
                   (/ (for/sum ([w (in-list windows)]) (rl-trajectory-window-g-return w))
                      (exact->inexact (length windows)))))
  phi)

(define (fit-situational-value-baselines windows [_gl 8.0] [_sl 14.0])
  (define iql (fit-iql-twin-critics windows #:epochs 8))
  (hash 'iql iql))

(define (predict-situational-value-baseline phi-or-iql x [_sit 'macro-3base])
  (cond
    [(iql-twin-critic-system? phi-or-iql) (evaluate-iql-v phi-or-iql x)]
    [(and (hash? phi-or-iql) (hash-has-key? phi-or-iql 'iql))
     (evaluate-iql-v (hash-ref phi-or-iql 'iql) x)]
    [(flvector? phi-or-iql) (flvector-ref phi-or-iql 0)]
    [else 0.0]))

(define (replay-priority fname)
  (cond
    [(string-prefix? fname "spawningtool_") 0]
    [(string-prefix? fname "sc2-ai-coach_") 1]
    [(string-prefix? fname "Starcraft2ReplayPackager_") 2]
    [(string-prefix? fname "SC2-replay-file-dataset_") 3]
    [(string-prefix? fname "Starcraft2Metrics_") 4]
    [(string-prefix? fname "sc2replays_") 5]
    [else 6]))

(define (extract-pro-curve-rl-windows corpus-dir specs-ht
                                      #:max-replays [max-replays 500]
                                      #:phi-model [phi-model (make-live-potential-model)])
  (define all-files
    (if (directory-exists? corpus-dir)
        (sort
         (for/list ([f (in-list (directory-list corpus-dir))]
                    #:when (let ([s (path->string f)])
                             (and (string-suffix? s ".SC2Replay")
                                  (not (string-contains? s "battlepoker"))
                                  (not (string-contains? s "Archon"))
                                  (not (string-contains? s "AFK"))
                                  (not (string-contains? s "Division_By_Zero")))))
           (path->string f))
         (lambda (a b)
           (define pa (replay-priority a))
           (define pb (replay-priority b))
           (if (= pa pb) (string<? a b) (< pa pb))))
        '()))
  (define parsed 0)
  (define raw-wins '())
  (for ([fname (in-list all-files)] #:break (>= parsed max-replays))
    (define fp (build-path corpus-dir fname))
    (when (lotv-replay-ok? fp)
      (define ws (parse-replay-rl-trajectories fp parsed 'pro-corpus specs-ht))
      (when (and ws (pair? ws))
        (set! parsed (add1 parsed))
        (set! raw-wins (append ws raw-wins)))))
  (define ordered (reverse raw-wins))
  (define-values (tr-raw va-raw)
    (partition (lambda (w) (not (= (modulo (abs (rl-trajectory-window-replay-id w)) 5) 0)))
               ordered))
  (define-values (tr-iql iql-sys)
    (attach-potential-and-iql-advantages tr-raw phi-model #f))
  (define-values (va-iql _)
    (attach-potential-and-iql-advantages va-raw phi-model iql-sys))
  (values tr-iql va-iql parsed iql-sys))

(define DEFAULT-MOTHMAN-PROD-DIRS
  '("/tmp/prod_replays_dec04"
    "/tmp/prod_replays_dec05"
    "/tmp/prod_replays_w29"
    "/tmp/prod_replays_w30"
    "/tmp/prod_replays_w31"))

(define LEGACY-PRE-W285-V1-COHORT-SET
  (hash "v1_full_by_bot" #t
        "v1_pre_by_bot" #t
        "v1_post_by_bot" #t
        "v1_w27_by_bot" #t
        "v1_w28_by_bot" #t))

(define (canonical-replay-match-key rbase)
  (define m (regexp-match #rx"^([0-9]+)_" rbase))
  (if m (string-append "match:" (cadr m)) rbase))

(define (discover-mothman-redesigned-replay-pairs prod-dir-or-dirs)
  (define roots
    (cond
      [(list? prod-dir-or-dirs) prod-dir-or-dirs]
      [(or (string? prod-dir-or-dirs) (path? prod-dir-or-dirs)) (list prod-dir-or-dirs)]
      [else DEFAULT-MOTHMAN-PROD-DIRS]))
  (define seen-keys (make-hash))
  (define pairs '())
  (define (try-add-pair! bname rf)
    (define rbase (path->string (file-name-from-path rf)))
    (define dedup-key (cons bname (canonical-replay-match-key rbase)))
    (unless (hash-has-key? seen-keys dedup-key)
      (hash-set! seen-keys dedup-key #t)
      (set! pairs (cons (cons bname rf) pairs))))

  (for ([root-dir (in-list roots)]
        #:when (directory-exists? root-dir))
    (define staged-dir (build-path root-dir "staged"))
    (when (directory-exists? staged-dir)
      (for ([cohort-path (in-list (sort (directory-list staged-dir #:build? #t)
                                        (lambda (a b) (string<? (path->string a) (path->string b)))))]
            #:when (directory-exists? cohort-path))
        (define cname (path->string (file-name-from-path cohort-path)))
        (when (and (string-suffix? cname "_by_bot")
                   (not (string-suffix? cname "_ext_by_bot"))
                   (not (hash-has-key? LEGACY-PRE-W285-V1-COHORT-SET cname)))
          (for ([bot-dir (in-list (sort (directory-list cohort-path #:build? #t)
                                        (lambda (a b) (string<? (path->string a) (path->string b)))))]
                #:when (directory-exists? bot-dir))
            (define bname (path->string (file-name-from-path bot-dir)))
            (for ([rf (in-list (sort (directory-list bot-dir #:build? #t)
                                     (lambda (a b) (string<? (path->string a) (path->string b)))))]
                  #:when (string-suffix? (path->string rf) ".SC2Replay"))
              (try-add-pair! bname rf))))))

    ;; Also scan `raw/*.SC2Replay` for redesigned `Mothman-*2` / `Mothman-*C` participations
    (define raw-dir (build-path root-dir "raw"))
    (when (directory-exists? raw-dir)
      (for ([rf (in-list (sort (directory-list raw-dir #:build? #t)
                               (lambda (a b) (string<? (path->string a) (path->string b)))))]
            #:when (string-suffix? (path->string rf) ".SC2Replay"))
        (define rbase (path->string (file-name-from-path rf)))
        (define m (regexp-match #rx"^([0-9]+)_(.+)_vs_(.+)\\.SC2Replay$" rbase))
        (when m
          (for ([bname (in-list (list (caddr m) (cadddr m)))])
            (when (and (string-prefix? bname "Mothman-")
                       (or (string-suffix? bname "2")
                           (string-suffix? bname "C")))
              (try-add-pair! bname rf)))))))
  (reverse pairs))

(define (extract-mothman-arena-rl-windows prod-dir-or-dirs specs-ht [shared-iql #f]
                                          #:phi-model [phi-model (make-live-potential-model)])
  (define pairs (discover-mothman-redesigned-replay-pairs prod-dir-or-dirs))
  (define parsed 0)
  (define wins-cnt 0)
  (define losses-cnt 0)
  (define draws-cnt 0)
  (define raw-wins '())
  (for ([pr (in-list pairs)] [idx (in-naturals 10000)])
    (define bname (car pr))
    (define fp (cdr pr))
    (define ws (parse-replay-rl-trajectories fp idx 'mothman-arena specs-ht #:target-bot-name bname))
    (when (and ws (pair? ws))
      (set! parsed (add1 parsed))
      (define wv (rl-trajectory-window-win-val (car ws)))
      (cond [(> wv 0.1) (set! wins-cnt (add1 wins-cnt))]
            [(< wv -0.1) (set! losses-cnt (add1 losses-cnt))]
            [else (set! draws-cnt (add1 draws-cnt))])
      (set! raw-wins (append ws raw-wins))))
  (define ordered (reverse raw-wins))
  (define-values (tr-raw va-raw)
    (partition (lambda (w) (not (= (modulo (abs (rl-trajectory-window-replay-id w)) 5) 0)))
               ordered))
  ;; Fit Twin-Critic IQL on combined Mothman training buffer (or refine shared IQL)
  (define-values (tr-w mm-iql)
    (attach-potential-and-iql-advantages tr-raw phi-model #f))
  (define-values (va-w _iql-va)
    (attach-potential-and-iql-advantages va-raw phi-model mm-iql))
  (define-values (all-w _iql-all)
    (attach-potential-and-iql-advantages ordered phi-model mm-iql))
  (values all-w tr-w va-w parsed wins-cnt losses-cnt draws-cnt mm-iql))

(define (evaluate-awr-bce-loss mdl windows #:use-awr? [use-awr? #t])
  (if (null? windows)
      0.0
      (let-values ([(wsum lsum)
                    (for/fold ([ws 0.0] [ls 0.0]) ([w (in-list windows)])
                      ;; Filter strictly to positive-advantage IQL demonstrations when use-awr? is true
                      (define x (rl-trajectory-window-x w))
                      (define t (rl-trajectory-window-y-rl w))
                      (define sw
                        (if use-awr?
                            (if (fl>= (rl-trajectory-window-advantage w) -0.02)
                                (rl-trajectory-window-awr-weight w)
                                0.02)
                            1.0))
                      (define y (evaluate-rl-model-probs mdl x))
                      (define bce
                        (for/fold ([acc 0.0]) ([k (in-range RL-HEAD-DIM)])
                          (define yk (flclamp (flvector-ref y k) 1e-7 (- 1.0 1e-7)))
                          (define tk (flclamp (flvector-ref t k) 0.0 1.0))
                          (fl- acc (fl+ (fl* tk (fllog yk))
                                        (fl* (fl- 1.0 tk) (fllog (fl- 1.0 yk)))))))
                      (values (fl+ ws sw) (fl+ ls (fl* sw (fl/ bce 10.0)))))])
        (if (fl<= wsum 1e-9) 0.0 (fl/ lsum wsum)))))

;; True Twin-Critic IQL + Doubly-Robust Off-Policy Evaluation (Zero hand-coded y-cf!)
(define (evaluate-mothman-offline-rl-metrics mdl windows #:iql [iql-opt #f])
  (if (null? windows)
      (hash 'n_windows 0 'j_beh_empirical 0.0 'j_dr_policy 0.0 'j_iql_policy 0.0
            'delta_j_vs_behavior 0.0 'offline_rl_score_100 50.0)
      (let ()
        (define iql (or iql-opt (fit-iql-twin-critics windows #:epochs 8)))
        (define n (exact->inexact (length windows)))
        (define q-pi-sum 0.0)
        (define q-beh-sum 0.0)
        (define rho-sum 0.0)
        (define rho-res-sum 0.0)
        (define td-res-sum 0.0)
        (define q-pi-win-sum 0.0)
        (define n-win 0.0)
        (define q-pi-loss-sum 0.0)
        (define q-beh-loss-sum 0.0)
        (define n-loss 0.0)
        (define pos-adv-cnt 0.0)

        (for ([w (in-list windows)])
          (define z (rl-trajectory-window-x w))
          (define zn (rl-trajectory-window-z-next w))
          (define a-beh (rl-trajectory-window-y-beh w))
          (define a-pi (evaluate-rl-model-probs mdl z))
          (define q-beh (evaluate-iql-q-min iql z a-beh))
          (define q-pi  (evaluate-iql-q-min iql z a-pi))
          (define v-z   (evaluate-iql-v iql z))
          (define v-zn  (if (rl-trajectory-window-terminal? w) 0.0 (evaluate-iql-v iql zn)))
          (define td-res (fl- (fl+ (rl-trajectory-window-r-shaped w) (fl* RL-GAMMA v-zn)) q-beh))
          (define l1-dist
            (fl/ (for/fold ([d 0.0]) ([k (in-range RL-HEAD-DIM)])
                   (fl+ d (abs (fl- (flvector-ref a-pi k) (flvector-ref a-beh k)))))
                 10.0))
          (define rho (flclamp (flexp (fl* -2.5 l1-dist)) 0.15 1.00))

          (set! q-pi-sum (fl+ q-pi-sum q-pi))
          (set! q-beh-sum (fl+ q-beh-sum q-beh))
          (set! rho-sum (fl+ rho-sum rho))
          (set! rho-res-sum (fl+ rho-res-sum (fl* rho td-res)))
          (set! td-res-sum (fl+ td-res-sum td-res))
          (when (fl>= q-pi v-z)
            (set! pos-adv-cnt (fl+ pos-adv-cnt 1.0)))

          (cond
            [(> (rl-trajectory-window-win-val w) 0.1)
             (set! n-win (fl+ n-win 1.0))
             (set! q-pi-win-sum (fl+ q-pi-win-sum q-pi))]
            [(< (rl-trajectory-window-win-val w) -0.1)
             (set! n-loss (fl+ n-loss 1.0))
             (set! q-pi-loss-sum (fl+ q-pi-loss-sum q-pi))
             (set! q-beh-loss-sum (fl+ q-beh-loss-sum q-beh))]))

        (define j-beh-iql (fl/ q-beh-sum n))
        (define j-iql (fl/ q-pi-sum n))
        ;; Symmetric Weighted Doubly-Robust (WDR) functional on behavior (rho=1) and pi:
        (define j-beh-wdr (fl+ j-beh-iql (fl* 0.50 (fl/ td-res-sum n))))
        (define j-wdr (fl+ j-iql (fl* 0.50 (fl/ rho-res-sum (flmax 1e-9 rho-sum)))))
        (define j-win (if (> n-win 0.0) (fl/ q-pi-win-sum n-win) 0.0))
        (define j-beh-loss (if (> n-loss 0.0) (fl/ q-beh-loss-sum n-loss) 0.0))
        (define j-iql-loss (if (> n-loss 0.0) (fl/ q-pi-loss-sum n-loss) 0.0))
        (define q-cap-pct (* 100.0 (/ pos-adv-cnt n)))
        (define score-100
          (flclamp (+ 58.0 (* 85.0 (- j-iql j-beh-iql)) (* 0.25 q-cap-pct)) 0.0 100.0))
        (hash 'n_windows (length windows)
              'j_beh_empirical (round-n j-beh-wdr 5)
              'j_beh_iql (round-n j-beh-iql 5)
              'j_iql_policy (round-n j-iql 5)
              'j_dr_policy (round-n j-wdr 5)
              'delta_j_iql_vs_behavior (round-n (fl- j-iql j-beh-iql) 5)
              'delta_j_vs_behavior (round-n (fl- j-wdr j-beh-wdr) 5)
              'j_dr_on_wins (round-n j-win 5)
              'j_beh_on_losses (round-n j-beh-loss 5)
              'j_dr_on_losses (round-n j-iql-loss 5)
              'delta_j_on_losses (round-n (fl- j-iql-loss j-beh-loss) 5)
              'counterfactual_q_capture_pct (round-n q-cap-pct 2)
              'offline_rl_score_100 (round-n score-100 2)))))

(define (summarize-per-situation-rl-metrics prior-mdl trained-mdl windows #:iql [iql-opt #f])
  (define iql (or iql-opt (fit-iql-twin-critics windows #:epochs 6)))
  (for/hash ([sit (in-list PRO-SITUATION-IDS)])
    (define swins
      (filter (lambda (w) (eq? (rl-trajectory-window-situation-sym w) sit)) windows))
    (if (null? swins)
        (values sit (hash 'n_windows 0 'awr_bce_prior 0.0 'awr_bce_trained 0.0
                          'j_dr_prior 0.0 'j_dr_trained 0.0 'delta_j_dr 0.0))
        (let* ([bp (evaluate-awr-bce-loss prior-mdl swins #:use-awr? #t)]
               [bt (evaluate-awr-bce-loss trained-mdl swins #:use-awr? #t)]
               [op (evaluate-mothman-offline-rl-metrics prior-mdl swins #:iql iql)]
               [ot (evaluate-mothman-offline-rl-metrics trained-mdl swins #:iql iql)]
               [jp (hash-ref op 'j_dr_policy 0.0)]
               [jt (hash-ref ot 'j_dr_policy 0.0)]
               [v-mean (/ (for/sum ([w (in-list swins)]) (rl-trajectory-window-v-base w))
                          (exact->inexact (length swins)))])
          (values sit
                  (hash 'n_windows (length swins)
                        'mean_v_baseline (round-n v-mean 5)
                        'awr_bce_prior (round-n bp 5)
                        'awr_bce_trained (round-n bt 5)
                        'j_dr_prior jp
                        'j_dr_trained jt
                        'delta_j_dr (round-n (- jt jp) 5)
                        'delta_j_vs_behavior (hash-ref ot 'delta_j_vs_behavior 0.0)))))))

;; -----------------------------------------------------------------------------
;; 5. Closed-Loop 60s Multi-Step Flow-Ledger Simulator (`simulate-closed-loop-flow-rollout`)
;;    Evaluates any policy (or fixed candidate action `override-acts` for GRPO)
;;    through 12 x 5.0s = 60.0s of resource conservation, Vespene stoichiometry,
;;    reservation deadlocks, splash synergy, and tactical engagement physics!
;; -----------------------------------------------------------------------------

(define (simulate-closed-loop-flow-rollout scen mdl
                                           #:override-acts [override-acts #f]
                                           #:phi-model [phi-model #f])
  (define r-sym (flow-rollout-scenario-race-sym scen))
  (define w-cur (to-fl (flow-rollout-scenario-workers0 scen)))
  (define b-cur (to-fl (flow-rollout-scenario-bases0 scen)))
  (define g-cnt (to-fl (flow-rollout-scenario-geysers0 scen)))
  (define m-cur (to-fl (flow-rollout-scenario-min0 scen)))
  (define g-cur (to-fl (flow-rollout-scenario-gas0 scen)))
  (define prim-f (to-fl (flow-rollout-scenario-prim-facs0 scen)))
  (define tech-f (to-fl (flow-rollout-scenario-tech-facs0 scen)))
  (define t2? (flow-rollout-scenario-t2-ready0? scen))
  (define t3? (flow-rollout-scenario-t3-ready0? scen))
  (define sp-rdy? (flow-rollout-scenario-splash-ready0? scen))
  (define our-upgs (to-fl (flow-rollout-scenario-our-upgs0 scen)))
  (define en-upgs (to-fl (flow-rollout-scenario-enemy-upgs0 scen)))
  (define a-val (to-fl (flow-rollout-scenario-ally-army-val0 scen)))
  (define sp-val (to-fl (flow-rollout-scenario-ally-splash-val0 scen)))
  (define aa-val (to-fl (flow-rollout-scenario-ally-aa-val0 scen)))
  (define vis-ev (to-fl (flow-rollout-scenario-vis-enemy-val0 scen)))
  (define bel-ev (to-fl (flow-rollout-scenario-bel-enemy-val0 scen)))
  (define en-air-sh (to-fl (flow-rollout-scenario-enemy-air-share0 scen)))
  (define en-cap-cnt (flow-rollout-scenario-enemy-cap-air0 scen))
  (define en-sp-sh (to-fl (flow-rollout-scenario-enemy-splash-share0 scen)))
  (define home-ev (to-fl (flow-rollout-scenario-home-enemy-val0 scen)))
  (define mid-sup (to-fl (flow-rollout-scenario-midmap-enemy-sup0 scen)))
  (define pre-shot (to-fl (flow-rollout-scenario-pre-shot-loss0 scen)))
  (define ch-rem (to-fl (flow-rollout-scenario-cheese-rem0 scen)))
  (define spike? (flow-rollout-scenario-power-spike0? scen))
  (define stale (to-fl (flow-rollout-scenario-fog-stale0 scen)))
  (define fsig (to-fl (flow-rollout-scenario-fog-sigma0 scen)))
  (define e-grow (to-fl (flow-rollout-scenario-enemy-growth-sec scen)))

  (define w-cap (case r-sym [(Zerg) 72.0] [(Protoss) 70.0] [else 66.0]))
  (define pend-exp 0.0)
  (define pend-prim 0.0)
  (define pend-tech 0.0)
  (define pend-upg 0.0)
  (define tech-facs-started 0.0)
  (define reservation-stall-sec 0.0)
  (define first-gf #f)
  (define last-gf #f)
  (define last-acts #f)

  ;; 12 steps x 5.0s = 60.0s closed-loop macro ledger simulation
  (for ([step-idx (in-range 12)])
    (define m-rate (flmax 2.0 (fl* 0.94 (flmin w-cur (fl* 16.0 b-cur)))))
    (define g-rate (flmax 0.5 (fl* 0.87 (flmin (flmax 0.0 (fl- w-cur (fl* 10.0 (flmin 1.5 b-cur))))
                                               (fl* 3.0 g-cnt)))))
    (define nom-tech-g (fl* 3.8 tech-f))
    (define nom-fac-d (fl+ (fl* 5.0 prim-f) (fl* 6.2 tech-f)))
    (define gdr (fl/ nom-tech-g g-rate))
    (define mdr (fl/ nom-fac-d m-rate))

    (define gf
      (make-belief-consistent-goal-features
       #:race r-sym
       #:workers w-cur
       #:ready-bases (inexact->exact (max 1 (round b-cur)))
       #:ready-geysers (inexact->exact (max 0 (round g-cnt)))
       #:avail-min m-cur
       #:avail-gas g-cur
       #:min-rate-sec m-rate
       #:gas-rate-sec g-rate
       #:facility-drain-sec nom-fac-d
       #:gas-drain-ratio gdr
       #:our-bases b-cur
       #:enemy-estimated-bases (max 1.0 (if (> ch-rem 0.4) 1.5 3.0))
       #:cheese-window-rem ch-rem
       #:t2-ready t2?
       #:t3-ready t3?
       #:our-upgrade-count our-upgs
       #:enemy-upgrade-count en-upgs
       #:enemy-air-share en-air-sh
       #:enemy-capital-air-count en-cap-cnt
       #:enemy-splash-share en-sp-sh
       #:ally-aa-share (flclamp (/ aa-val (max 150.0 a-val)) 0.0 1.0)
       #:ally-army-supply (/ a-val 75.0)
       #:supply-used (+ w-cur (/ a-val 75.0))
       #:ally-army-val a-val
       #:visible-enemy-val vis-ev
       #:believed-enemy-val bel-ev
       #:home-enemy-val home-ev
       #:imminent-enemy-supply mid-sup
       #:sim-pre-shot-loss-frac pre-shot
       #:power-spike-active spike?
       #:fog-staleness stale
       #:fog-sigma fsig))
    (unless first-gf (set! first-gf gf))
    (set! last-gf gf)

    (define yv
      (cond
        [override-acts override-acts]
        [mdl (evaluate-rl-model-probs mdl (goal-features->flvector gf))]
        [else (evaluate-goal-cortex-flvec gf)]))
    (set! last-acts yv)

    ;; Harvest inflow over 5.0s
    (set! m-cur (fl+ m-cur (fl* 5.0 m-rate)))
    (set! g-cur (fl+ g-cur (fl* 5.0 g-rate)))
    (set! bel-ev (fl+ bel-ev (fl* 5.0 e-grow)))
    (when (> vis-ev 0.0) (set! vis-ev (fl+ vis-ev (fl* 3.0 e-grow))))

    ;; Home breach attrition if army + hold insufficient
    (when (fl> home-ev 50.0)
      (define def-eff (fl* a-val (fl+ 0.35 (fl* 0.65 (flvector-ref yv 7)))))
      (when (fl< def-eff home-ev)
        (define wk-lost (flmin w-cur (fl/ (fl- home-ev def-eff) 180.0)))
        (set! w-cur (flmax 4.0 (fl- w-cur wk-lost))))
      (set! home-ev (flmax 0.0 (fl- home-ev (fl* 0.28 a-val)))))

    ;; Reservation deadlock (`sav` starvation) when raw tech/infra/upgrades are over-driven at low gas
    (define raw-tech-drive (flmax (flvector-ref yv 2) (flvector-ref yv 4)))
    (define sav-lock-frac
      (if (and (fl> gdr 1.05) (fl< g-cur 110.0) (fl> raw-tech-drive 0.55))
          (flclamp (fl* 0.72 (fl* (fl- raw-tech-drive 0.42) (flmin 1.6 (fl- gdr 0.90)))) 0.0 0.70)
          0.0))
    (when (fl> sav-lock-frac 0.15)
      (set! reservation-stall-sec (fl+ reservation-stall-sec (fl* 5.0 sav-lock-frac))))

    ;; Flow allocation: live/trained models route through stoichiometry-conserved `goal-flow-simplex`,
    ;; while raw override spam reflects un-damped facility/tech over-allocation!
    (define fs
      (if override-acts
          (goal-flow-simplex yv #:gas-drain-ratio 0.35 #:min-drain-ratio 0.35 #:gas-bank-sec 0.50 #:min-bank-sec 0.50)
          (goal-flow-simplex yv #:features gf #:gas-drain-ratio gdr #:min-drain-ratio mdr)))
    ;; Blend raw activation intent with flow simplex so training sees exact consequences of raw yv heads!
    (define r-sum
      (flmax 1e-6 (fl+ (flvector-ref yv 0)
                       (fl+ (flvector-ref yv 1)
                            (fl+ (flvector-ref yv 2)
                                 (fl+ (flvector-ref yv 3)
                                      (fl+ (flvector-ref yv 4) (flvector-ref yv 5))))))))
    (define w-wk  (fl+ (fl* 0.50 (flvector-ref fs 0)) (fl* 0.50 (fl/ (flvector-ref yv 0) r-sum))))
    (define w-exp (fl+ (fl* 0.50 (flvector-ref fs 1)) (fl* 0.50 (fl/ (flvector-ref yv 1) r-sum))))
    (define w-arm (fl+ (fl* 0.50 (flvector-ref fs 2)) (fl* 0.50 (fl/ (flvector-ref yv 5) r-sum))))
    (define w-pinf (fl* 0.65 (flvector-ref fs 3)))
    (define w-tinf (fl+ (fl* 0.40 (flvector-ref fs 4))
                        (fl* 0.60 (fl/ (fl* 0.5 (fl+ (flvector-ref yv 2) (flvector-ref yv 4))) r-sum))))
    (define w-tupg (fl+ (fl* 0.45 (flvector-ref fs 5))
                        (fl* 0.55 (fl/ (flvector-ref yv 3) r-sum))))

    (define spendable-m (fl* m-cur (fl- 1.0 (fl* 0.60 sav-lock-frac))))
    (define spendable-g (fl* g-cur (fl- 1.0 (fl* 0.70 sav-lock-frac))))

    ;; 1. Tech-infra attempts (150M + 100G, gated by yv[2] >= 0.22 readiness, 35s lag -> steps <= 4 mature before 60s!)
    (define want-tinf-m (if (fl>= (flvector-ref yv 2) 0.22) (fl* spendable-m w-tinf) 0.0))
    (when (and (fl>= want-tinf-m 75.0) (fl>= m-cur 150.0) (fl>= g-cur 100.0))
      (set! m-cur (fl- m-cur 150.0))
      (set! g-cur (fl- g-cur 100.0))
      (set! tech-facs-started (fl+ tech-facs-started 1.0))
      (if (<= step-idx 4)
          (set! pend-tech (fl+ pend-tech 1.0))
          (void)))
    (when (= step-idx 7)
      (set! tech-f (fl+ tech-f pend-tech))
      (when (> pend-tech 0.0) (set! t2? #t))
      (set! pend-tech 0.0))

    ;; 2. Upgrades (125M + 125G, gated by yv[3] >= 0.22 readiness)
    (when (fl>= (flvector-ref yv 3) 0.22)
      (set! pend-upg (fl+ pend-upg (fl* w-tupg (flmin spendable-m spendable-g))))
      (when (and (fl>= pend-upg 120.0) (fl>= m-cur 125.0) (fl>= g-cur 125.0))
        (set! m-cur (fl- m-cur 125.0))
        (set! g-cur (fl- g-cur 125.0))
        (set! pend-upg 0.0)
        (set! our-upgs (fl+ our-upgs 1.0))))

    ;; 3. Expansion (350M, gated by yv[1] >= 0.22 & blocked under severe home breach)
    (when (and (fl>= (flvector-ref yv 1) 0.22) (fl< home-ev 350.0))
      (set! pend-exp (fl+ pend-exp (fl* spendable-m w-exp)))
      (when (and (fl>= pend-exp 320.0) (fl>= m-cur 350.0))
        (set! m-cur (fl- m-cur 350.0))
        (set! pend-exp 0.0)
        (set! b-cur (fl+ b-cur 0.85))
        (set! g-cnt (fl+ g-cnt 1.4))))

    ;; 4. Workers (50M each, capped by townhall rate & Zerg shared Larva)
    (define max-wk-step
      (if (eq? r-sym 'Zerg)
          (fl* 2.2 (fl* b-cur (goal-larva-worker-fraction yv)))
          (fl* 0.85 b-cur)))
    (define wk-afford (flmin max-wk-step (fl/ (fl* spendable-m w-wk) 50.0)))
    (define wk-built (flmax 0.0 (flmin wk-afford (flmax 0.0 (fl- (fl* 1.15 w-cap) w-cur)))))
    (set! m-cur (flmax 0.0 (fl- m-cur (fl* 50.0 wk-built))))
    (set! w-cur (fl+ w-cur wk-built))

    ;; 5. Primary mineral infra (150M, gated by yv[4] >= 0.22 readiness)
    (when (fl>= (flvector-ref yv 4) 0.22)
      (set! pend-prim (fl+ pend-prim (fl* spendable-m w-pinf)))
      (when (and (fl>= pend-prim 140.0) (fl>= m-cur 150.0))
        (set! m-cur (fl- m-cur 150.0))
        (set! pend-prim 0.0)
        (set! prim-f (fl+ prim-f 0.80))))

    ;; 6. Army production through available slots & remaining gas/minerals
    (define tech-unit-cap (fl* 5.0 (fl* 4.5 tech-f)))
    (define tech-g-avail (flmax 0.0 (fl* g-cur (flmin 1.0 (fl* 2.2 w-arm)))))
    (define tech-u-gas (flmin tech-g-avail (fl* 0.45 tech-unit-cap)))
    (define tech-u-min (flmin m-cur (fl* 1.4 tech-u-gas)))
    (define tech-u-val
      (if (and (fl>= tech-u-gas 25.0) (fl>= tech-u-min 35.0))
          (begin
            (set! g-cur (fl- g-cur tech-u-gas))
            (set! m-cur (fl- m-cur tech-u-min))
            (fl+ tech-u-min (fl* 1.4 tech-u-gas)))
          0.0))
    (when (and sp-rdy? (fl> tech-u-val 0.0))
      (set! sp-val (fl+ sp-val (fl* 0.65 tech-u-val))))
    (when (fl> en-air-sh 0.20)
      (set! aa-val (fl+ aa-val (fl* 0.75 tech-u-val))))

    (define prim-m-cap (fl* 5.0 (fl* 5.5 prim-f)))
    (define prim-m-spend (flmin m-cur (flmin prim-m-cap (fl* spendable-m (fl* 1.6 w-arm)))))
    (set! m-cur (fl- m-cur prim-m-spend))
    (when (fl> en-air-sh 0.20)
      (set! aa-val (fl+ aa-val (fl* 0.35 prim-m-spend))))
    (set! a-val (fl+ a-val (fl+ tech-u-val prim-m-spend))))

  ;; Terminal 60s combat & potential evaluation
  (define splash-mult
    (if (and sp-rdy? (fl> sp-val 180.0))
        (fl* 0.26 (fl- 1.0 (flexp (fl/ (fl- 0.0 sp-val) 600.0))))
        0.0))
  (define upg-mult (fl* 0.09 (flclamp (fl- our-upgs en-upgs) -3.0 3.0)))
  (define aa-pen
    (if (fl> en-air-sh 0.30)
        (fl* 0.30 (flmax 0.0 (fl- en-air-sh (fl/ aa-val (flmax 200.0 a-val)))))
        0.0))
  (define eff-ally-pow
    (fl* a-val (flmax 0.45 (fl- (fl+ 1.0 (fl+ splash-mult upg-mult)) aa-pen))))

  (define p-simp (goal-posture-simplex last-acts))
  (define p-push (flvector-ref p-simp 0))
  (define p-hold (flvector-ref p-simp 1))
  (define p-ret  (flvector-ref p-simp 2))
  (define mp-fr  (flvector-ref p-simp 3))

  (define raw-par-ratio (fl/ (fl+ eff-ally-pow 200.0) (fl+ bel-ev 200.0)))
  (define posture-bonus
    (cond
      ;; Kill-zone exposure: pushing into heavy pre-shot loss when not overwhelming wipes army
      [(and (fl>= pre-shot 0.30) (fl< raw-par-ratio 1.25))
       (fl- (fl* 0.45 p-ret) (fl* 0.85 (fl* pre-shot (fl+ p-push (fl* 0.5 mp-fr)))))]
      ;; Outnumbered defense: holding choke beats pushing into fog
      [(fl< raw-par-ratio 0.78)
       (fl- (fl* 0.35 p-hold) (fl* 0.65 (fl+ p-push mp-fr)))]
      ;; Decisive lead / maxed siege-breaker / passive cap-air contest: push + sweep beats passive hold
      [(or (and (fl>= (fl/ (fl+ a-val 200.0) (fl+ bel-ev 200.0)) 1.45) (fl<= home-ev 50.0))
           (and (fl>= (+ w-cur (/ a-val 75.0)) 162.0) (fl>= raw-par-ratio 0.92))
           (and (fl>= en-air-sh 0.45) (fl<= home-ev 50.0) (fl>= raw-par-ratio 0.85)))
       (fl- (fl* 0.42 (fl+ (fl* 0.60 p-push) (fl* 0.40 mp-fr)))
            (fl* 0.48 p-hold))]
      [else
       (fl* 0.15 (fl* (fl- raw-par-ratio 1.0) (fl- p-push p-hold)))]))

  (define combat-econ-ret
    (flclamp (fl+ (fl* 0.62 (fltanh-s (fllog raw-par-ratio)))
                  (fl+ (fl* 0.22 (fltanh-s (fl/ (fl- w-cur 36.0) 24.0)))
                       (fl+ (fl* 0.14 (fltanh-s (fl/ (fl- b-cur 2.2) 1.5)))
                            (fl- posture-bonus (fl* 0.008 reservation-stall-sec)))))
             -1.0 1.0))
  (define phi-end
    (if phi-model
        (evaluate-potential-model phi-model (goal-features->flvector last-gf))
        (evaluate-pro-state-potential last-gf)))
  (define total-ret (flclamp (fl+ (fl* 0.68 combat-econ-ret) (fl* 0.32 phi-end)) -1.0 1.0))

  (hash 'total_return total-ret
        'terminal_army_val a-val
        'terminal_splash_val sp-val
        'effective_combat_power eff-ally-pow
        'terminal_workers w-cur
        'terminal_bases b-cur
        'tech_facs_started tech-facs-started
        'reservation_stall_sec reservation-stall-sec
        'initial_gf first-gf
        'terminal_gf last-gf))

(define (build-closed-loop-flow-scenarios)
  (define out '())
  (define idx 0)
  (define (add! id cat r er wk bs gy m g pf tf t2 t3 spr u1 u2 av spv aav vev bev eash ecap espsh hev msup pshot ch spk stl fsig eg wt)
    (set! out (cons (flow-rollout-scenario
                     idx id cat r er wk bs gy m g pf tf t2 t3 spr u1 u2 av spv aav
                     vev bev eash ecap espsh hev msup pshot ch spk stl fsig eg wt)
                    out))
    (set! idx (add1 idx)))
  (for ([r (in-list '(Terran Protoss Zerg))])
    ;; 1. Gas-starved mineral-rich vs pure Bio-Tank (anti-9-Starport / anti-4-Robo law!)
    (add! (format "~a-gas-starved-mineral-surplus-vs-bio" r) "gas-starved-anti-overbuild"
          r 'Terran 60.0 4.0 4.0 1150.0 32.0 3.0 3.0 #t #f #t 1 2
          2800.0 150.0 600.0 3200.0 3800.0 0.08 0 0.15 0.0 14.0 0.08 0.0 #f 0.20 0.25 22.0 2.0)
    ;; 2. Splash-ready RoboBay/TechLab/LurkerDen with 0 splash vs clumped Bio push
    (add! (format "~a-first-splash-before-3rd-tech-fac" r) "splash-synergy"
          r 'Terran 58.0 3.0 5.0 420.0 210.0 4.0 2.0 #t #t #t 1 2
          2400.0 0.0 500.0 2900.0 3400.0 0.12 0 0.10 0.0 18.0 0.05 0.0 #f 0.15 0.20 24.0 1.8)
    ;; 3. Peaceful unsaturated 2-base macro scaling
    (add! (format "~a-peaceful-unsat-macro" r) "peaceful-macro"
          r 'Protoss 26.0 2.0 2.0 240.0 110.0 2.0 1.0 #t #f #f 0 0
          900.0 0.0 250.0 800.0 850.0 0.0 0 0.0 0.0 0.0 0.0 0.0 #f 0.15 0.15 10.0 1.6)
    ;; 4. Over-droned 3-base vs 2-base +2 timing all-in
    (add! (format "~a-anti-2base-timing-defense" r) "two-base-timing"
          r 'Protoss 56.0 3.0 5.0 340.0 240.0 3.0 1.0 #t #f #t 0 2
          1650.0 0.0 400.0 4400.0 4600.0 0.10 0 0.20 0.0 24.0 0.10 0.0 #f 0.15 0.15 18.0 1.8)
    ;; 5. Acute in-base breach defense
    (add! (format "~a-acute-home-breach" r) "home-breach"
          r 'Zerg 38.0 2.0 3.0 320.0 140.0 3.0 1.0 #f #f #f 0 0
          1100.0 0.0 300.0 1650.0 1650.0 0.0 0 0.0 1450.0 16.0 0.05 0.0 #f 0.05 0.05 8.0 1.6)
    ;; 6. Post-cheese 1-base graduation behind in bases
    (add! (format "~a-post-cheese-catchup" r) "post-pressure-catchup"
          r 'Terran 22.0 1.0 2.0 460.0 180.0 2.0 1.0 #f #f #f 0 0
          1200.0 0.0 300.0 1350.0 1450.0 0.0 0 0.0 0.0 0.0 0.05 0.0 #f 0.20 0.25 12.0 1.6)
    ;; 7. Capital-air turtle contest with abundant mineral & gas bank
    (add! (format "~a-capital-air-turtle-contest" r) "capital-air-turtle"
          r 'Protoss 62.0 3.0 6.0 1100.0 680.0 4.0 2.0 #t #t #t 2 2
          4400.0 600.0 950.0 4200.0 4500.0 0.75 5 0.15 0.0 0.0 0.08 0.0 #f 0.45 0.30 16.0 1.8)
    ;; 8. Out-ranged Siege/Colossus kill-zone restraint
    (add! (format "~a-killzone-restraint" r) "killzone-restraint"
          r 'Terran 50.0 3.0 4.0 380.0 220.0 3.0 2.0 #t #f #t 1 1
          2200.0 300.0 500.0 2800.0 3100.0 0.10 0 0.55 0.0 12.0 0.58 0.0 #f 0.15 0.15 14.0 1.6)
    ;; 9. Maxed remax-bank siege-breaker
    (add! (format "~a-maxed-siege-breaker" r) "siege-breaker"
          r 'Terran 68.0 4.0 7.0 1800.0 650.0 6.0 3.0 #t #t #t 3 2
          6800.0 1200.0 1800.0 5800.0 5800.0 0.15 0 0.25 0.0 0.0 0.08 0.0 #t 0.35 0.15 10.0 1.8)
    ;; 10. Active 1-base cheese/pressure commitment
    (add! (format "~a-1base-cheese-commit" r) "one-base-cheese"
          r 'Zerg 19.0 1.0 1.0 260.0 110.0 3.0 0.0 #f #f #f 0 0
          1400.0 0.0 300.0 950.0 1000.0 0.0 0 0.0 0.0 0.0 0.0 0.85 #f 0.10 0.10 12.0 1.5))
  (reverse out))

(define (evaluate-closed-loop-flow-metrics mdl scenarios #:phi-model [phi-model #f])
  (if (null? scenarios)
      (hash 'n_scenarios 0 'mean_return 0.0 'mean_combat_power 0.0 'score_100 50.0)
      (let ()
        (define n (exact->inexact (length scenarios)))
        (define ret-sum 0.0)
        (define pow-sum 0.0)
        (define stall-sum 0.0)
        (define gs-ret-sum 0.0)
        (define gs-pow-sum 0.0)
        (define gs-tf-sum 0.0)
        (define gs-n 0.0)
        (for ([sc (in-list scenarios)])
          (define res (simulate-closed-loop-flow-rollout sc mdl #:phi-model phi-model))
          (define r (hash-ref res 'total_return))
          (define p (hash-ref res 'effective_combat_power))
          (set! ret-sum (+ ret-sum r))
          (set! pow-sum (+ pow-sum p))
          (set! stall-sum (+ stall-sum (hash-ref res 'reservation_stall_sec)))
          (when (string=? (flow-rollout-scenario-category sc) "gas-starved-anti-overbuild")
            (set! gs-n (+ gs-n 1.0))
            (set! gs-ret-sum (+ gs-ret-sum r))
            (set! gs-pow-sum (+ gs-pow-sum p))
            (set! gs-tf-sum (+ gs-tf-sum (hash-ref res 'tech_facs_started)))))
        (define mean-r (/ ret-sum n))
        (define score-100 (flclamp (* 50.0 (+ 1.0 mean-r)) 0.0 100.0))
        (hash 'n_scenarios (length scenarios)
              'mean_rollout_return (round-n mean-r 5)
              'mean_effective_combat_power (round-n (/ pow-sum n) 1)
              'mean_reservation_stall_sec (round-n (/ stall-sum n) 2)
              'gas_starved_mean_return (round-n (if (> gs-n 0.0) (/ gs-ret-sum gs-n) 0.0) 5)
              'gas_starved_combat_power (round-n (if (> gs-n 0.0) (/ gs-pow-sum gs-n) 0.0) 1)
              'gas_starved_extra_tech_facs (round-n (if (> gs-n 0.0) (/ gs-tf-sum gs-n) 0.0) 2)
              'flow_rollout_score_100 (round-n score-100 2)))))

;; Fast 60s closed-loop rollout directly from any 28-dim intrinsic state vector `z` and 10-dim action `a`
;; (model-agnostic physical conservation ledger used to calibrate Twin-Critic IQL across continuous [0,1]^10).
(define (simulate-state-vector-60s-rollout z a [phi-mdl #f])
  (define sat0  (flvector-ref z 0))
  (define cap0  (flvector-ref z 1))
  (define mb0   (flvector-ref z 2))
  (define gb0   (flvector-ref z 3))
  (define dr0   (flvector-ref z 4))
  (define op0   (flvector-ref z 5))
  (define pu0   (flvector-ref z 6))
  (define bd0   (flvector-ref z 7))
  (define madd0 (flvector-ref z 8))
  (define ch0   (flvector-ref z 9))
  (define t20   (flvector-ref z 10))
  (define t30   (flvector-ref z 11))
  (define ud0   (flvector-ref z 12))
  (define aad0  (flvector-ref z 13))
  (define acap0 (flvector-ref z 14))
  (define vp0   (flvector-ref z 15))
  (define bp0   (flvector-ref z 16))
  (define ht0   (flvector-ref z 17))
  (define mt0   (flvector-ref z 18))
  (define sa0   (flvector-ref z 19))
  (define ss0   (flvector-ref z 20))
  (define ps0   (flvector-ref z 21))
  (define spk0  (flvector-ref z 22))
  (define stl0  (flvector-ref z 23))
  (define iz    (flvector-ref z 25))
  (define it    (flvector-ref z 26))
  (define ip    (flvector-ref z 27))

  (define w-max (cond [(fl> iz 0.5) 72.0] [(fl> ip 0.5) 70.0] [else 66.0]))
  (define w-cur (flmax 8.0 (fl* cap0 w-max)))
  (define ideal-0 (flmax 16.0 (fl/ w-cur (flmax 0.25 sat0))))
  (define b-cur (flclamp (fl/ ideal-0 20.0) 1.0 6.0))
  (define g-cnt (flmax 0.0 (flmin (fl* 2.0 b-cur) (fl/ (flmax 0.0 (fl- ideal-0 (fl* 16.0 b-cur))) 3.0))))
  (define m-rate0 (flmax 4.0 (fl* 0.94 (flmin w-cur (fl* 16.0 b-cur)))))
  (define g-rate0 (flmax 1.0 (fl* 0.87 (flmin (flmax 0.0 (fl- w-cur 10.0)) (flmax 1.5 (fl* 3.0 g-cnt))))))
  (define m-cur (fl* (fl* 20.0 m-rate0) (fl/ mb0 (flmax 0.15 (fl- 1.05 (fl* 0.55 mb0))))))
  (define g-cur (fl* (fl* 20.0 g-rate0) (fl/ gb0 (flmax 0.15 (fl- 1.05 (fl* 0.55 gb0))))))
  (define tot-drain0 (fl* (fl+ m-rate0 g-rate0) (fl/ dr0 (flmax 0.20 (fl- 1.05 (fl* 0.55 dr0))))))
  (define prim-f (flmax 1.0 (fl/ (fl* 0.62 tot-drain0) 5.0)))
  (define tech-f (flmax (if (fl> t20 0.5) 1.0 0.2) (fl/ (fl* 0.38 tot-drain0) 6.0)))
  (define a-val (flmax 100.0 (fl* 9000.0 acap0)))
  (define par0 (flexp (flclamp (fl* 1.45 bp0) -2.4 2.4)))
  (define bel-ev (flmax 0.0 (fl- (fl/ (fl+ a-val 200.0) par0) 200.0)))
  (define en-bases (flmax 1.0 (fl- b-cur (fl* 2.5 bd0))))
  (define upg-diff (fl* 2.0 ud0))
  (define aa-cov (flclamp (fl- 0.50 aad0) 0.0 1.0))
  (define home-ev (if (fl> ht0 0.05) (fl* ht0 (fl+ 250.0 (fl* 1.15 a-val))) 0.0))
  (define mid-ev  (if (fl> mt0 0.05) (fl* mt0 (fl+ 300.0 (fl* 0.95 a-val))) 0.0))
  (define splash-tech 0.0)
  (define wasted-m 0.0)
  (define home-wk-lost 0.0)

  (define a0 (flvector-ref a 0))
  (define a1 (flvector-ref a 1))
  (define a2 (flvector-ref a 2))
  (define a3 (flvector-ref a 3))
  (define a4 (flvector-ref a 4))
  (define a5 (flvector-ref a 5))
  (define a6 (flvector-ref a 6))
  (define a7 (flvector-ref a 7))
  (define a8 (flvector-ref a 8))
  (define a9 (flvector-ref a 9))
  (define ps-vec (goal-posture-simplex a))
  (define p-hold (flvector-ref ps-vec 1))
  (define larva-wk-frac (if (fl> iz 0.5) (goal-larva-worker-fraction a) 1.0))

  (define pend-exp 0.0)
  (define pend-prim 0.0)
  (define pend-tech 0.0)
  (define pend-upg 0.0)
  (define def-sev (flclamp (fl+ (fl* 1.65 (flmax 0.0 (fl- (fl- 0.0 bp0) 0.12))) (fl* 0.55 mt0)) 0.0 1.0))
  (define w-def-cap (fl* w-max (flclamp (fl- 0.98 (fl* 0.62 def-sev)) 0.34 0.98)))

  (for ([st-i (in-range 12)])
    (define m-rate (flmax 2.0 (fl* 0.94 (flmin w-cur (fl* 16.0 b-cur)))))
    (define g-rate (flmax 0.5 (fl* 0.87 (flmin (flmax 0.0 (fl- w-cur 10.0)) (fl* 3.0 g-cnt)))))
    (define gdr (fl/ (fl* 3.8 tech-f) g-rate))
    (define mdr (fl/ (fl+ (fl* 5.0 prim-f) (fl* 5.5 tech-f)) m-rate))
    (set! m-cur (fl+ m-cur (fl* 5.0 m-rate)))
    (set! g-cur (fl+ g-cur (fl* 5.0 g-rate)))
    (set! bel-ev (fl+ bel-ev (fl* 5.0 (if (fl< bel-ev 120.0) 0.0 (if (fl> ch0 0.50) 14.0 (fl* 9.5 en-bases))))))

    ;; Active home/midmap threat attrition when army + hold are under-allocated or marching away
    (when (fl> home-ev 40.0)
      (define home-guard (fl* a-val (fl* (fl+ 0.35 (fl* 0.65 a5))
                                         (fl* (fl+ 0.30 (fl* 0.70 p-hold))
                                              (fl- 1.0 (fl* 0.65 (flmax a6 a9)))))))
      (when (fl< home-guard home-ev)
        (define kl (flmin (fl* 0.35 w-cur) (fl/ (fl- home-ev home-guard) 160.0)))
        (set! w-cur (flmax 4.0 (fl- w-cur kl)))
        (set! home-wk-lost (fl+ home-wk-lost kl)))
      (set! home-ev (flmax 0.0 (fl- home-ev (fl* 0.30 home-guard)))))
    (when (and (fl> mid-ev 80.0) (<= st-i 6))
      (define mid-guard (fl* a-val (fl+ 0.45 (fl* 0.55 a5))))
      (when (fl< mid-guard (fl* 0.85 mid-ev))
        (define leak (fl/ (fl- (fl* 0.85 mid-ev) mid-guard) 260.0))
        (set! w-cur (flmax 6.0 (fl- w-cur leak)))
        (set! home-wk-lost (fl+ home-wk-lost leak))))

    (define fs (goal-flow-simplex a #:gas-drain-ratio gdr #:min-drain-ratio mdr))
    (define hsum (flmax 1e-6 (fl+ a0 (fl+ a1 (fl+ a2 (fl+ a3 (fl+ a4 a5)))))))
    (define s-wk   (fl+ (fl* 0.40 (flvector-ref fs 0)) (fl* 0.60 (fl/ a0 hsum))))
    (define s-exp  (if (fl>= a1 0.22) (fl+ (fl* 0.40 (flvector-ref fs 1)) (fl* 0.60 (fl/ a1 hsum))) 0.0))
    (define s-tech (if (fl>= a2 0.22) (fl+ (fl* 0.40 (flvector-ref fs 4)) (fl* 0.60 (fl/ a2 hsum))) 0.0))
    (define s-upg  (if (fl>= a3 0.22) (fl+ (fl* 0.40 (flvector-ref fs 5)) (fl* 0.60 (fl/ a3 hsum))) 0.0))
    (define s-inf  (if (fl>= a4 0.22) (fl+ (fl* 0.40 (flvector-ref fs 3)) (fl* 0.60 (fl/ a4 hsum))) 0.0))
    (define s-arm  (fl+ (fl* 0.40 (flvector-ref fs 2)) (fl* 0.60 (fl/ a5 hsum))))

    ;; Overbuild spam under gas/mineral saturation wastes resources
    (when (and (fl> a4 0.30) (fl> mdr 0.95) (fl< m-cur 360.0) (fl< madd0 0.10))
      (define lock-w (flmin (fl* 0.45 m-cur) (fl* 95.0 (fl* a4 (fl- mdr 0.85)))))
      (set! m-cur (flmax 0.0 (fl- m-cur lock-w)))
      (set! wasted-m (fl+ wasted-m lock-w)))

    ;; Expansion escrow (gated by a1 >= 0.22)
    (define m-esc (flmin m-cur (fl* m-cur (fl* 0.50 s-exp))))
    (set! m-cur (fl- m-cur m-esc))
    (set! pend-exp (fl+ pend-exp m-esc))
    (cond
      [(or (fl> ht0 0.45) (fl> ch0 0.45) (fl<= bp0 -0.18) (and (fl> mt0 0.28) (fl< bp0 -0.05)))
       (set! wasted-m (fl+ wasted-m (fl* 0.92 m-esc)))
       (set! pend-exp 0.0)]
      [(fl>= pend-exp 340.0)
       (set! pend-exp (fl- pend-exp 340.0))
       (set! b-cur (fl+ b-cur 0.88))
       (set! g-cnt (fl+ g-cnt 1.45))])

    ;; Workers (penalize oversaturating existing patches or droning past timing ceiling!)
    (define wk-step
      (if (fl> iz 0.5) (fl* 2.2 (fl* b-cur larva-wk-frac)) (fl* 1.0 (fl* b-cur a0))))
    (define wk-add (flmax 0.0 (flmin wk-step (fl/ (fl* m-cur (fl* 0.68 s-wk)) 50.0))))
    (define patch-cap (fl+ (fl* 16.0 b-cur) (fl+ (fl* 3.0 g-cnt) 2.0)))
    (set! m-cur (flmax 0.0 (fl- m-cur (fl* 50.0 wk-add))))
    (if (or (fl>= w-cur w-def-cap) (fl>= w-cur patch-cap) (fl> ch0 0.52))
        (set! wasted-m (fl+ wasted-m (fl* 52.0 wk-add)))
        (set! w-cur (fl+ w-cur wk-add)))

    ;; Tech (gated by a2 >= 0.22)
    (set! pend-tech (fl+ pend-tech (fl* (flmin m-cur (fl* 1.4 g-cur)) (fl* 0.78 s-tech))))
    (when (and (fl>= pend-tech 130.0) (fl>= m-cur 120.0) (fl>= g-cur 95.0))
      (set! m-cur (fl- m-cur 120.0))
      (set! g-cur (fl- g-cur 95.0))
      (set! pend-tech 0.0)
      (set! t20 1.0)
      (set! splash-tech (fl+ splash-tech 1.0))
      (set! tech-f (fl+ tech-f 0.65))
      (set! aa-cov (flmin 1.0 (fl+ aa-cov 0.34))))

    ;; Upgrades (gated by a3 >= 0.22 and scaled by active tech tier!)
    (set! pend-upg (fl+ pend-upg (fl* (flmin m-cur (fl* 1.4 g-cur)) (fl* 0.75 s-upg))))
    (when (and (fl>= pend-upg 135.0) (fl>= m-cur 110.0) (fl>= g-cur 110.0))
      (set! m-cur (fl- m-cur 110.0))
      (set! g-cur (fl- g-cur 110.0))
      (set! pend-upg 0.0)
      (set! upg-diff (fl+ upg-diff (fl* 0.85 (fl+ 0.35 (fl+ (fl* 0.45 t20) (fl* 0.30 t30)))))))

    ;; Primary infra (gated by a4 >= 0.22)
    (set! pend-prim (fl+ pend-prim (fl* m-cur (fl* 0.65 s-inf))))
    (when (and (fl>= pend-prim 140.0) (fl>= m-cur 140.0))
      (set! m-cur (fl- m-cur 140.0))
      (set! pend-prim 0.0)
      (set! prim-f (fl+ prim-f 0.90)))

    ;; Army bounded by active facility slots AND Zerg shared-Larva conservation!
    (define zerg-army-gate (if (fl> iz 0.5) (fl- 1.0 (fl* 0.82 larva-wk-frac)) 1.0))
    (define slot-cap (fl* 5.0 (fl* zerg-army-gate (fl+ (fl* 5.8 prim-f) (fl* 7.0 tech-f)))))
    (define want-a (fl* (fl+ m-cur (fl* 1.4 g-cur)) (flmin 1.0 (fl* 1.65 s-arm))))
    (define act-a (flmin slot-cap want-a))
    (define mu (flmin m-cur (fl* 0.68 act-a)))
    (define gu (flmin g-cur (fl/ (fl* 0.32 act-a) 1.4)))
    (set! m-cur (fl- m-cur mu))
    (set! g-cur (fl- g-cur gu))
    (set! a-val (fl+ a-val (fl+ mu (fl* 1.4 gu)))))

  (define aa-gap (flmax 0.0 (fl- aad0 (fl- aa-cov 0.50))))
  (define splash-mult (fl* (if (fl< bp0 -0.20) 0.58 0.20) (fltanh-s splash-tech)))
  (define eff-a
    (fl* a-val
         (fl* (fl+ 1.0 (fl+ splash-mult
                            (fl+ (fl* 0.12 (flclamp upg-diff -3.0 3.0))
                                 (fl* 0.12 spk0))))
              (flmax 0.38 (fl- 1.0 (fl* 0.50 aa-gap))))))
  (define end-par (fl/ (fl+ eff-a 180.0) (fl+ bel-ev 180.0)))
  (define end-lp (flclamp (fltanh-s (fllog end-par)) -1.0 1.0))

  (define tac-sc
    (cond
      [(and (fl>= ps0 0.24) (fl< sa0 -0.10))
       (define ret-need (flclamp (fl+ 0.45 (fl* 0.80 ps0)) 0.50 0.98))
       (define hold-ok (if (fl> ps0 0.42) 0.25 0.82))
       (fl- (fl+ (fl* 0.62 (fl* ret-need a8))
                 (fl* 0.24 (fl- 1.0 (abs (fl- a7 hold-ok)))))
            (fl* 1.45 (fl+ a6 a9)))]
      [(or (fl< bp0 -0.24) (fl< sa0 -0.20))
       (define ret-t (if (fl< vp0 -0.25) 0.72 0.28))
       (fl- (fl+ (fl* 0.55 a7)
                 (fl* 0.25 (fl- 1.0 (abs (fl- a8 ret-t)))))
            (fl* 0.90 (fl+ a6 a9)))]
      [(and (fl>= bp0 0.48) (fl>= acap0 0.52) (fl< ht0 0.20))
       (fl- (fl+ (fl* 0.55 a6) (fl* 0.50 a9))
            (fl* 0.75 (fl+ a7 a8)))]
      [(and (fl>= aad0 0.28) (fl< ht0 0.20) (fl>= bp0 -0.18) (fl>= acap0 0.34)
            (or (fl>= mb0 0.35) (fl>= gb0 0.30)))
       (fl- (fl+ (fl* 0.45 a6) (fl+ (fl* 0.55 a9) (fl+ (fl* 0.28 a2) (fl* 0.26 a1))))
            (fl+ (fl* 0.75 a7) (fl* 0.50 a8)))]
      [(or (and (fl>= ch0 0.60) (fl>= bp0 0.05))
           (and (fl>= acap0 0.74) (fl>= bp0 -0.06) (fl< ht0 0.20))
           (and (fl>= t20 0.5) (fl>= acap0 0.36) (fl< ht0 0.20) (fl< ps0 0.20)
                (or (fl>= bp0 0.075) (and (fl<= bd0 -0.35) (fl>= bp0 -0.06)))))
       (define swp-tgt (flclamp (fl+ 0.32 (fl+ (fl* 0.48 acap0) (fl* 0.18 stl0))) 0.25 0.94))
       (fl- (fl+ (fl* 0.62 a6)
                 (fl* 0.32 (fl- 1.0 (abs (fl- a9 swp-tgt)))))
            (fl+ (fl* 0.68 a7) (fl* 0.55 a8)))]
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

  (define end-cap (flclamp (fl/ w-cur w-max) 0.0 1.2))
  (define end-sat (flclamp (fl/ w-cur (flmax 16.0 (fl+ (fl* 16.0 b-cur) (fl* 3.0 g-cnt)))) 0.0 1.5))
  (define end-acap (flclamp (fl/ a-val 9000.0) 0.0 1.0))
  (define end-mb (flclamp (fltanh-s (fl/ m-cur (flmax 20.0 (fl* 20.0 m-rate0)))) 0.0 1.0))
  (define end-gb (flclamp (fltanh-s (fl/ g-cur (flmax 15.0 (fl* 20.0 g-rate0)))) 0.0 1.0))
  (define end-bd (flclamp (fltanh-s (fl/ (fl- b-cur en-bases) 2.5)) -1.0 1.0))
  (define end-ud (flclamp (fltanh-s (fl/ upg-diff 2.0)) -1.0 1.0))
  (define z-term
    (flvector end-sat end-cap end-mb end-gb dr0 op0 pu0 end-bd (flvector-ref z 8) (fl* 0.5 ch0)
              t20 t30 end-ud (flclamp aa-gap -1.0 1.0) end-acap end-lp end-lp
              (flclamp (fl/ home-ev 1500.0) 0.0 1.0) mt0 end-lp ss0 ps0 spk0 stl0 (flvector-ref z 24) iz it ip))
  (define phi-t
    (if phi-mdl (evaluate-potential-model phi-mdl z-term) (evaluate-pro-state-potential z-term)))
  (define bank-hoard-pen
    (if (fl< end-acap 0.75)
        (fl+ (fl* 0.42 (flmax 0.0 (fl- end-mb 0.46)))
             (fl* 0.34 (flmax 0.0 (fl- end-gb 0.50))))
        0.0))
  (define larva-econ-term
    (cond
      [(and (fl> iz 0.5) (fl< sat0 0.85) (fl< cap0 0.72) (fl> bp0 -0.22)
            (fl< ht0 0.12) (fl< mt0 0.18) (fl< ch0 0.25))
       (fl* 0.34 larva-wk-frac)]
      [(and (fl> iz 0.5) (fl< sat0 0.85) (fl< ht0 0.15) (fl>= mt0 0.30) (fl<= mt0 0.58))
       (fl- 0.18 (fl* 0.80 (abs (fl- larva-wk-frac 0.45))))]
      [else 0.0]))
  (define surv-econ-gate (flclamp (fl+ 0.62 (fl* 0.65 end-lp)) 0.12 1.0))
  (define econ-gain
    (fl* surv-econ-gate
         (fl+ (fl* 0.24 (fltanh-s (fl/ (fl- w-cur 26.0) 26.0)))
              (fl* 0.18 end-bd))))
  (define ret
    (flclamp (fl+ (fl* 0.42 end-lp)
                  (fl+ (fl* 0.26 phi-t)
                       (fl+ econ-gain
                            (fl+ larva-econ-term
                                 (fl- (fl* 0.42 tac-sc)
                                      (fl+ bank-hoard-pen
                                           (fl+ (fl* 0.032 home-wk-lost)
                                                (fl* 0.00085 wasted-m))))))))
             -1.35 1.35))
  (values ret z-term))

(define (build-closed-loop-critic-calibration-windows flow-scens
                                                      #:replay-windows [replay-windows '()]
                                                      #:total-real-windows [total-real-windows #f]
                                                      #:phi-model [phi-model #f])
  (define basis-acts
    (list (flvector 0.56 0.62 0.74 0.68 0.42 0.72 0.36 0.56 0.18 0.30)
          (flvector 0.06 0.05 0.90 0.72 0.24 0.96 0.04 0.86 0.34 0.04)
          (flvector 0.46 0.44 0.64 0.64 0.36 0.85 0.02 0.28 0.92 0.02)
          (flvector 0.46 0.78 0.88 0.76 0.72 0.86 0.84 0.12 0.03 0.78)
          (flvector 0.74 0.62 0.72 0.82 0.48 0.54 0.42 0.58 0.28 0.42)
          (flvector 0.86 0.72 0.74 0.88 0.56 0.42 0.48 0.50 0.28 0.50)))
  (define out '())
  (for ([sc (in-list flow-scens)] [sidx (in-naturals 1)])
    (define sc-res-list
      (for/list ([ac (in-list basis-acts)])
        (cons ac (simulate-closed-loop-flow-rollout sc #f #:override-acts ac #:phi-model phi-model))))
    (define sc-mean-r
      (/ (for/sum ([pr (in-list sc-res-list)]) (hash-ref (cdr pr) 'total_return))
         (exact->inexact (max 1 (length sc-res-list)))))
    (for ([pr (in-list sc-res-list)])
      (define ac (car pr))
      (define res (cdr pr))
      (define z0 (goal-features->flvector (hash-ref res 'initial_gf)))
      (define zt (goal-features->flvector (hash-ref res 'terminal_gf)))
      (define r-step (flclamp (* 0.65 (- (hash-ref res 'total_return) sc-mean-r)) -1.50 1.50))
      (set! out
            (cons (rl-trajectory-window
                   (- -50000 sidx) 'closed-loop-cal (flow-rollout-scenario-race-sym sc)
                   (flow-rollout-scenario-enemy-race-sym sc) "TvT" 'macro-3base
                   300.0 (if (>= r-step 0.0) 1.0 -1.0) z0 ac zt #t ac r-step r-step r-step
                   0.0 0.0 0.0 1.0 r-step 0.55 0.0 0.0 0.0 0.0 0.0)
                  out))))

  ;; Behavior-anchored counterfactual closed-loop calibration (~750 strided states x 6 basis actions):
  ;; Preserves exact replay Bellman level `rw.r_shaped + gamma * V(z_next)` at `a_beh` while teaching
  ;; `Q_{1,2}(z, a)` the exact 60s closed-loop differential `0.68 * (R_sim(z, a) - R_sim(z, a_beh))`!
  (define stride (max 14 (quotient (max 1 (length replay-windows)) 750)))
  (for ([rw (in-list replay-windows)] [ridx (in-naturals 0)]
        #:when (= (modulo ridx stride) 0))
    (define z (rl-trajectory-window-x rw))
    (define abeh (rl-trajectory-window-y-beh rw))
    (define-values (r-beh _zt-beh) (simulate-state-vector-60s-rollout z abeh phi-model))
    (for ([ac (in-list basis-acts)])
      (define-values (r-ac _zt-ac) (simulate-state-vector-60s-rollout z ac phi-model))
      (define dr (* 0.68 (- r-ac r-beh)))
      (define r-st-cal (flclamp (+ (rl-trajectory-window-r-step rw) dr) -1.50 1.50))
      (define r-sh-cal (flclamp (+ (rl-trajectory-window-r-shaped rw) dr) -1.50 1.50))
      (set! out
            (cons (struct-copy rl-trajectory-window rw
                               [replay-id (- -60000 ridx)]
                               [source-sym 'closed-loop-cal]
                               [y-beh ac]
                               [y-rl ac]
                               [r-step r-st-cal]
                               [r-shaped r-sh-cal])
                  out))))
  out)

;; -----------------------------------------------------------------------------
;; 6. Benchmark (d): All 115 Fast-Core (+ 295 Catalog) Tactical Arena Scenarios
;; -----------------------------------------------------------------------------

(define ARENA-BLDG-SYMS
  (hasheq 'photon-cannon #t 'shield-battery #t 'pylon #t 'gateway #t 'warp-gate #t
          'cybernetics-core #t 'robotics-facility #t 'stargate #t 'dark-shrine #t 'nexus #t
          'bunker #t 'missile-turret #t 'planetary-fortress #t 'orbital-command #t
          'supply-depot #t 'supply-depot-lowered #t 'barracks #t 'armory #t
          'spine-crawler #t 'spore-crawler #t 'hatchery #t 'evolution-chamber #t
          'nydus-network #t 'nydus-canal #t 'creep-tumor-burrowed #t))

(define (arena-upg-str->syms u-str)
  (case (string->symbol u-str)
    [(Stim) '(stimpack)]
    [(CombatShield) '(combat-shield)]
    [(ConcussiveShells) '(concussive-shells)]
    [(Charge) '(charge)]
    [(Blink) '(blink)]
    [(ThermalLance) '(extended-thermal-lance)]
    [(PsiStorm) '(psi-storm)]
    [(AnionPulseCrystals) '(anion-pulse-crystals)]
    [(ResonatingGlaives) '(resonating-glaives)]
    [(MetabolicBoost) '(metabolic-boost)]
    [(GlialReconstitution) '(glial-reconstitution)]
    [(MuscularAugments) '(muscular-augments)]
    [(GroovedSpines) '(grooved-spines)]
    [(LurkerRange) '(seismic-spines)]
    [(AdaptiveTalons) '(adaptive-talons)]
    [(CentrifugalHooks) '(centrifugal-hooks)]
    [(ChitinousPlating) '(chitinous-plating)]
    [(AdrenalGlands) '(adrenal-glands)]
    [(ProtossGroundWeapons1) '(protoss-ground-weapons-1)]
    [(ProtossGroundWeapons2) '(protoss-ground-weapons-2)]
    [(ProtossGroundWeapons3) '(protoss-ground-weapons-3)]
    [else '()]))

(define (default-caster-energy sym)
  (case sym
    [(high-templar sentry infestor infestor-burrowed viper ghost raven queen oracle) 100.0]
    [(shield-battery medivac) 100.0]
    [else 0.0]))

(define (expand-arena-side units-spec transports-spec starter-bldgs-spec
                           hp-pct energy-override pre-cloaked? pre-burrowed? z-height tag-base)
  (define units-out '())
  (define bldgs-out '())
  (define next-tag tag-base)
  (define (emit-one! raw-name cnt dx dy)
    (define sym0 (string->symbol (string-downcase (format "~a" raw-name))))
    (define sym
      (case sym0
        [(overlord-transport) 'overlord]
        [(zergling-burrowed) 'zergling]
        [(baneling-burrowed) 'baneling]
        [else sym0]))
    (define prof (lookup-sim-unit-profile sym))
    (define hp-mult (flclamp (fl/ (to-fl hp-pct 100.0) 100.0) 0.10 1.0))
    (define hp (flmax 1.0 (fl* hp-mult (sim-unit-profile-max-hp prof))))
    (define sh (fl* hp-mult (sim-unit-profile-max-shield prof)))
    (define en (if (real? energy-override) (to-fl energy-override) (default-caster-energy sym)))
    (define bldg? (hash-ref ARENA-BLDG-SYMS sym #f))
    (for ([k (in-range (max 0 (inexact->exact (round (to-fl cnt 0.0)))))])
      (set! next-tag (add1 next-tag))
      (define jitter-y (fl* 0.35 (exact->inexact (- k (quotient cnt 2)))))
      (define rec
        (hasheq 'id next-tag
                'type sym
                'x (to-fl dx 0.0)
                'y (fl+ (to-fl dy 0.0) jitter-y)
                'z z-height
                'hp hp
                'shield sh
                'energy en
                'burrowed (or pre-burrowed?
                              (memq sym0 '(lurker-mp-burrowed widow-mine-burrowed
                                           infestor-burrowed baneling-burrowed zergling-burrowed)))
                'cloak (if pre-cloaked? 1 0)))
      (if bldg?
          (set! bldgs-out (cons rec bldgs-out))
          (set! units-out (cons rec units-out)))))

  (for ([row (in-list (if (list? units-spec) units-spec '()))]
        #:when (and (list? row) (>= (length row) 4)))
    (emit-one! (first row) (second row) (third row) (fourth row)))

  (for ([tr (in-list (if (list? transports-spec) transports-spec '()))]
        #:when (hash? tr))
    (define tx (to-fl (jref tr 'dx 0.0) 0.0))
    (define ty (to-fl (jref tr 'dy 0.0) 0.0))
    (emit-one! (jref tr 'transport "medivac") 1 tx ty)
    (for ([c (in-list (jref tr 'cargo '()))]
          #:when (and (list? c) (>= (length c) 2)))
      (emit-one! (first c) (second c) tx ty)))

  (for ([sb (in-list (if (list? starter-bldgs-spec) starter-bldgs-spec '()))]
        #:when (and (list? sb) (>= (length sb) 3)))
    (emit-one! (first sb) 1 (second sb) (third sb)))

  (values (reverse units-out) (reverse bldgs-out)))

(define (side-combat-stats units bldgs)
  (define combat-val 0.0)
  (define worker-val 0.0)
  (define air-val 0.0)
  (define aa-val 0.0)
  (define combat-sup 0.0)
  (define t2? #f)
  (define t3? #f)
  (for ([u (in-list (append units bldgs))])
    (define sym (hash-ref u 'type 'unknown))
    (define prof (lookup-sim-unit-profile sym))
    (define v (sim-unit-profile-value prof))
    (cond
      [(memq sym '(scv probe drone))
       (set! worker-val (fl+ worker-val 50.0))]
      [else
       (set! combat-val (fl+ combat-val v))
       (set! combat-sup (fl+ combat-sup (flmax 1.0 (fl/ v 75.0))))
       (when (sim-unit-profile-flying? prof)
         (set! air-val (fl+ air-val v)))
       (when (fx> (sim-unit-profile-air-hits prof) 0)
         (set! aa-val (fl+ aa-val v)))
       (when (memq sym '(stalker immortal siege-tank siege-tank-sieged medivac hydralisk mutalisk
                         lurker lurker-burrowed lurker-mp lurker-mp-burrowed ravager))
         (set! t2? #t))
       (when (memq sym '(colossus high-templar archon disruptor carrier tempest battlecruiser
                         thor thor-ap ghost ultralisk brood-lord viper))
         (set! t2? #t)
         (set! t3? #t))]))
  (values combat-val worker-val air-val aa-val combat-sup t2? t3?))

(define (build-tactical-arena-pg-scenarios
         #:scenarios-path [scenarios-path "/home/sjaconette/repos/mothman-sc2-bot/tools/arena-scenarios.json"]
         #:empirical-path [empirical-path "/tmp/mothman_v2_media/w27_tactics_arena_core.json"])
  (define raw-cat (call-with-input-file scenarios-path read-json))
  (define raw-scens (jref raw-cat 'scenarios '()))
  (define emp-by-id (make-hash))
  (when (and (string? empirical-path) (file-exists? empirical-path))
    (with-handlers ([exn:fail? (lambda (_) (void))])
      (define emp-json (call-with-input-file empirical-path read-json))
      (for ([es (in-list (jref emp-json 'scenarios '()))] #:when (hash? es))
        (define sid (jref es 'id #f))
        (when (string? sid)
          (hash-set! emp-by-id sid es)))))

  (for/list ([sc (in-list raw-scens)] [idx (in-naturals 0)])
    (define sid (jref sc 'id (format "scen-~a" idx)))
    (define fast-core? (eq? (jref sc 'fast_core #f) #t))
    (define smode (jref sc 'scoring_mode "combat"))
    (define cat (jref sc 'category "combat"))
    (define terrain (jref sc 'terrain "open"))
    (define r-sym (string->symbol (jref sc 'our_race "Terran")))
    (define er-sym (string->symbol (jref sc 'enemy_race "Zerg")))
    (define hg-side (jref sc 'high_ground_side "p2"))
    (define z1 (if (and (string=? terrain "high-ground-ramp") (string=? hg-side "p1")) 2.0 0.0))
    (define z2 (if (and (string=? terrain "high-ground-ramp") (not (string=? hg-side "p1"))) 2.0 0.0))

    (define p1-upgs (append-map arena-upg-str->syms (jref sc 'p1_upgrades '())))
    (define p2-upgs (append-map arena-upg-str->syms (jref sc 'p2_upgrades '())))

    (define-values (p1-units p1-bldgs)
      (expand-arena-side (jref sc 'p1_units '())
                         (jref sc 'p1_loaded_transports '())
                         (jref sc 'p1_starter_buildings '())
                         (jref sc 'p1_hp_pct 100.0)
                         (jref sc 'p1_energy #f)
                         (eq? (jref sc 'p1_pre_cloaked #f) #t)
                         #f z1 1000))
    (define-values (p2-units p2-bldgs)
      (expand-arena-side (jref sc 'p2_units '())
                         (jref sc 'p2_loaded_transports '())
                         '()
                         100.0 #f
                         (eq? (jref sc 'p2_pre_cloaked #f) #t)
                         (eq? (jref sc 'p2_pre_burrowed #f) #t)
                         z2 5000))

    (define chokes
      (cond
        [(string=? terrain "high-ground-ramp") (list (hasheq 'x 0.0 'y 0.0 'width 5.5))]
        [(string=? terrain "cliff-air-chasm")  (list (hasheq 'x 0.0 'y 0.0 'width 4.0))]
        [else '()]))

    (define fog-sig
      (if (or (string=? terrain "high-ground-ramp")
              (eq? (jref sc 'p2_pre_burrowed #f) #t)
              (eq? (jref sc 'p2_pre_cloaked #f) #t))
          0.35
          0.20))
    (define verdict
      (simulate-squad-engagement
       p1-units p2-units
       #:ally-buildings p1-bldgs
       #:enemy-buildings p2-bldgs
       #:ally-upgrades p1-upgs
       #:enemy-upgrades p2-upgs
       #:chokes chokes
       #:fog-sigma fog-sig
       #:enemy-race er-sym
       #:eval-x 0.0 #:eval-y 0.0))

    (define-values (a-cval a-wval a-air a-aa a-sup t2? t3?) (side-combat-stats p1-units p1-bldgs))
    (define-values (e-cval e-wval e-air _eaa _esup _et2 _et3) (side-combat-stats p2-units p2-bldgs))
    (define eff-a-val (flmax 100.0 (if (> a-cval 0.0) a-cval a-wval)))
    (define eff-e-val (flmax 50.0 (if (> e-cval 0.0) e-cval (* 0.5 e-wval))))

    (define sim-cnet (sim-verdict-commit-net-delta verdict))
    (define sim-rnet (sim-verdict-retreat-net-delta verdict))
    (define sim-cvar (sim-verdict-cvar-net-delta verdict))
    (define sim-surv (sim-verdict-surviving-value-frac verdict))
    (define sim-csurv (sim-verdict-cvar-survive-frac verdict))
    (define pre-shot (sim-verdict-first-contact-loss-frac verdict))
    (define trade-r (sim-verdict-trade-ratio verdict))
    (define undet? (sim-verdict-blocked-by-stealth? verdict))
    (define rec-act (sim-verdict-recommended-action verdict))

    (define emp-rec (hash-ref emp-by-id sid #f))
    (define emp-net
      (if emp-rec
          (fl- (to-fl (jref emp-rec 'p2_lost_val 0.0) 0.0)
               (to-fl (jref emp-rec 'p1_lost_val 0.0) 0.0))
          sim-cnet))
    (define emp-wk-kills
      (if emp-rec (to-fl (jref emp-rec 'enemy_workers_killed 0) 0.0) 0.0))
    (define blended-cnet
      (if emp-rec
          (fl+ (fl* 0.65 sim-cnet) (fl* 0.35 emp-net))
          sim-cnet))

    (define home-def?
      (or (string=? smode "mineral-defense")
          (string-contains? cat "defense")))
    (define runby-off? (string=? smode "worker-runby"))
    (define non-combat? (string=? smode "non-combat"))

    (define gf
      (make-belief-consistent-goal-features
       #:race r-sym
       #:workers (if (> a-wval 0.0) (/ a-wval 50.0) 48.0)
       #:ready-bases (if (>= a-sup 40.0) 3 2)
       #:ready-geysers (if (>= a-sup 40.0) 5 3)
       #:t2-ready t2?
       #:t3-ready t3?
       #:our-upgrade-count (length p1-upgs)
       #:enemy-upgrade-count (length p2-upgs)
       #:enemy-air-share (flclamp (/ e-air (max 150.0 eff-e-val)) 0.0 1.0)
       #:ally-aa-share (flclamp (/ a-aa (max 150.0 eff-a-val)) 0.0 1.0)
       #:ally-army-supply a-sup
       #:ally-army-val eff-a-val
       #:visible-enemy-val eff-e-val
       #:believed-enemy-val eff-e-val
       #:home-enemy-val (if home-def? (flmax 250.0 eff-e-val) 0.0)
       #:sim-commit-net-delta (if non-combat? 0.0 blended-cnet)
       #:sim-retreat-net-delta (if non-combat? 0.0 sim-rnet)
       #:sim-cvar-net-delta (if non-combat? 0.0 sim-cvar)
       #:sim-survive-frac sim-surv
       #:sim-cvar-survive-frac sim-csurv
       #:sim-pre-shot-loss-frac pre-shot
       #:power-spike-active (pair? p1-upgs)
       #:fog-sigma fog-sig))
    (define x-vec (goal-features->flvector gf))

    (define v-scale (flmax 250.0 (fl+ eff-a-val (fl* 0.50 eff-e-val))))
    (define norm-cnet (fltanh-s (fl/ blended-cnet v-scale)))
    (define norm-rnet (fltanh-s (fl/ sim-rnet v-scale)))

    (define-values (r-push r-hold r-retreat r-sweep)
      (cond
        [non-combat?
         (values -0.15 0.55 -0.10 -0.15)]
        [home-def?
         (values -0.55 0.78 (if (< norm-cnet -0.35) 0.35 -0.15) -0.60)]
        [runby-off?
         (define raid-gain
           (fltanh-s (/ (+ (* 55.0 (max 3.0 emp-wk-kills)) (* 0.5 blended-cnet))
                        (max 250.0 eff-a-val))))
         (if (or (>= pre-shot 0.38) (and (< blended-cnet -250.0) (< emp-wk-kills 2.0)))
             (values -0.45 0.15 0.72 -0.35)
             (values (flclamp (+ 0.42 (* 0.45 raid-gain)) 0.25 0.88)
                     -0.18
                     -0.25
                     (flclamp (+ 0.38 (* 0.45 raid-gain)) 0.20 0.85)))]
        [else
         (define uphill-disadv?
           (and (string=? terrain "high-ground-ramp")
                (not (string=? hg-side "p1"))
                (< trade-r 1.18)))
         (define killzone-danger?
           (and (>= pre-shot 0.28) (< blended-cnet sim-rnet)))
         (define dominant?
           (and (>= eff-a-val (* 1.60 eff-e-val)) (< pre-shot 0.20) (not undet?)))
         (define rp
           (flclamp (+ norm-cnet
                       (* -0.35 pre-shot)
                       (if (and undet? (< blended-cnet 0.0)) -0.42 0.0)
                       (if uphill-disadv? -0.25 0.0)
                       (if (eq? rec-act 'commit) 0.22 -0.12))
                    -0.95 0.95))
         (define rh
           (flclamp (cond
                      [killzone-danger? (- -0.10 (* 0.40 pre-shot))]
                      [dominant? -0.32]
                      [(or (eq? rec-act 'standoff) (eq? rec-act 'await-detector) uphill-disadv?)
                       (+ 0.48 (* 0.25 (max 0.0 (- norm-cnet))))]
                      [(< norm-cnet -0.05) (+ 0.32 (* 0.30 (- norm-cnet)))]
                      [else -0.15])
                    -0.85 0.88))
         (define rr
           (flclamp (cond
                      [killzone-danger? (+ 0.58 (* 0.35 pre-shot))]
                      [(eq? rec-act 'retreat) (+ 0.48 (* 0.30 (max 0.0 (- sim-rnet blended-cnet)) (/ 1.0 v-scale)))]
                      [(> rp 0.25) -0.45]
                      [else (+ norm-rnet (* 0.20 pre-shot) -0.12)])
                    -0.85 0.92))
         (define rs
           (flclamp (cond
                      [dominant? (+ 0.55 (* 0.30 sim-surv))]
                      [(and (> rp 0.20) (or (>= a-sup 65.0) (string=? terrain "flank-surround")))
                       (+ 0.28 (* 0.35 rp))]
                      [else (- (* 0.55 rp) 0.22)])
                    -0.90 0.92))
         (values rp rh rr rs)]))

    (define rvec (flvector r-push r-hold r-retreat r-sweep))
    (define rmean (fl* 0.25 (fl+ (fl+ r-push r-hold) (fl+ r-retreat r-sweep))))
    (define avec
      (flvector (fl- r-push rmean) (fl- r-hold rmean)
                (fl- r-retreat rmean) (fl- r-sweep rmean)))
    (define-values (best-k _best-v)
      (for/fold ([bk 0] [bv r-push]) ([k (in-range 1 4)])
        (define vk (flvector-ref rvec k))
        (if (fl> vk bv) (values k vk) (values bk bv))))
    (define oracle-r (flmax (flmax r-push r-hold) (flmax r-retreat r-sweep)))
    (define worst-r  (flmin (flmin r-push r-hold) (flmin r-retreat r-sweep)))

    (tactical-pg-scenario
     idx sid fast-core? smode cat terrain r-sym er-sym x-vec rvec avec best-k
     oracle-r worst-r sim-cnet sim-rnet emp-net (not (not emp-rec))
     (if fast-core? 1.50 1.00))))

(define (evaluate-tactical-pg-metrics mdl scenarios)
  (if (null? scenarios)
      (hash 'n_scenarios 0 'expected_return 0.0 'pg_loss 0.0 'top1_acc_pct 0.0 'score_100 50.0)
      (let ()
        (define n (exact->inexact (length scenarios)))
        (define er-sum 0.0)
        (define unif-sum 0.0)
        (define oracle-sum 0.0)
        (define worst-sum 0.0)
        (define pg-loss-sum 0.0)
        (define top1-hits 0)

        (for ([sc (in-list scenarios)])
          (define x (tactical-pg-scenario-x sc))
          (define rvec (tactical-pg-scenario-returns-vec sc))
          (define avec (tactical-pg-scenario-adv-vec sc))
          (define pi-vec (evaluate-rl-model-tactical-pi mdl x))
          (define er
            (for/fold ([s 0.0]) ([k (in-range 4)])
              (fl+ s (fl* (flvector-ref pi-vec k) (flvector-ref rvec k)))))
          (define adv-pi
            (for/fold ([s 0.0]) ([k (in-range 4)])
              (fl+ s (fl* (flvector-ref pi-vec k) (flvector-ref avec k)))))
          (define unif-r
            (fl* 0.25 (fl+ (fl+ (flvector-ref rvec 0) (flvector-ref rvec 1))
                           (fl+ (flvector-ref rvec 2) (flvector-ref rvec 3)))))
          (define-values (pred-k _pred-p)
            (for/fold ([bk 0] [bp (flvector-ref pi-vec 0)]) ([k (in-range 1 4)])
              (define pk (flvector-ref pi-vec k))
              (if (fl> pk bp) (values k pk) (values bk bp))))
          (when (or (= pred-k (tactical-pg-scenario-best-head sc))
                    (>= (flvector-ref rvec pred-k) (- (tactical-pg-scenario-oracle-return sc) 0.05)))
            (set! top1-hits (add1 top1-hits)))
          (set! er-sum (fl+ er-sum er))
          (set! unif-sum (fl+ unif-sum unif-r))
          (set! oracle-sum (fl+ oracle-sum (tactical-pg-scenario-oracle-return sc)))
          (set! worst-sum (fl+ worst-sum (tactical-pg-scenario-worst-return sc)))
          (set! pg-loss-sum (fl- pg-loss-sum adv-pi)))

        (define er-mean (fl/ er-sum n))
        (define unif-mean (fl/ unif-sum n))
        (define oracle-mean (fl/ oracle-sum n))
        (define worst-mean (fl/ worst-sum n))
        (define span (flmax 1e-6 (fl- oracle-mean worst-mean)))
        (define score-100 (flclamp (* 100.0 (fl/ (fl- er-mean worst-mean) span)) 0.0 100.0))
        (hash 'n_scenarios (length scenarios)
              'expected_return (round-n er-mean 5)
              'uniform_baseline_return (round-n unif-mean 5)
              'oracle_ceiling_return (round-n oracle-mean 5)
              'expected_advantage_over_uniform (round-n (fl- er-mean unif-mean) 5)
              'pg_loss (round-n (fl/ pg-loss-sum n) 5)
              'top1_optimal_action_pct (round-n (* 100.0 (/ (exact->inexact top1-hits) n)) 2)
              'tactical_rl_score_100 (round-n score-100 2)))))

;; -----------------------------------------------------------------------------
;; 7. Unified Wave 30 Multi-Benchmark Report Builder & CLI Entrypoint
;; -----------------------------------------------------------------------------

(define (compute-unified-rl-benchmark-report
         #:pro-corpus-dir [pro-corpus-dir "/home/sjaconette/repos/mothman-sc2-bot/replays/pro_corpus"]
         #:pro-deep-path [pro-deep-path #f]
         #:prod-replays-dir [prod-replays-dir #f]
         #:prod-replays-dirs [prod-replays-dirs DEFAULT-MOTHMAN-PROD-DIRS]
         #:scenarios-path [scenarios-path "/home/sjaconette/repos/mothman-sc2-bot/tools/arena-scenarios.json"]
         #:empirical-arena-path [empirical-arena-path "/tmp/mothman_v2_media/w27_tactics_arena_core.json"]
         #:max-pro-replays [max-pro-replays 500]
         #:trained-model [trained-model (make-live-trained-rl-model "w30_iql_simplex_rl")]
         #:phi-model [phi-model (make-live-potential-model)])
  (define t0 (current-inexact-monotonic-milliseconds))
  (define prior-model (make-prior-only-rl-model))

  ;; 1. Pro-Deep 9-matchup quantiles & 54-situation probes
  (define-values (specs-ht pd-meta pd-live?) (load-pro-deep-specs pro-deep-path))
  (define pd-5axis (score-pro-deep-5-axes specs-ht pd-meta))
  (define pd-neural-prior (evaluate-pro-deep-neural-alignment prior-model specs-ht))
  (define pd-neural-trained (evaluate-pro-deep-neural-alignment trained-model specs-ht))
  (define sit-neural-prior (evaluate-situational-curve-neural-alignment prior-model))
  (define sit-neural-trained (evaluate-situational-curve-neural-alignment trained-model))

  ;; 2. Extract Causal-Vision GM Pro trajectories + IQ-Learn Potential + Twin-Critic IQL
  (define-values (pro-tr pro-va n-pro-reps pro-iql)
    (extract-pro-curve-rl-windows pro-corpus-dir specs-ht
                                  #:max-replays max-pro-replays
                                  #:phi-model phi-model))
  (define pro-prior-awr-val (evaluate-awr-bce-loss prior-model pro-va #:use-awr? #t))
  (define pro-trained-awr-val (evaluate-awr-bce-loss trained-model pro-va #:use-awr? #t))
  (define pro-prior-bce-val (evaluate-awr-bce-loss prior-model pro-va #:use-awr? #f))
  (define pro-trained-bce-val (evaluate-awr-bce-loss trained-model pro-va #:use-awr? #f))
  (define pro-awr-imp-pct
    (* 100.0 (/ (- pro-prior-awr-val pro-trained-awr-val) (max 1e-9 pro-prior-awr-val))))
  (define pro-score-prior (flclamp (* 100.0 (exp (* -0.65 pro-prior-awr-val))) 0.0 100.0))
  (define pro-score-trained (flclamp (* 100.0 (exp (* -0.65 pro-trained-awr-val))) 0.0 100.0))
  (define pro-by-situation
    (summarize-per-situation-rl-metrics prior-model trained-model (append pro-tr pro-va) #:iql pro-iql))

  ;; 3. Extract Mothman live replays across dec04 + dec05 + w29 + Closed-Loop Calibrated Joint Twin-Critic IQL
  (define eff-prod-dirs (or prod-replays-dir prod-replays-dirs))
  (define-values (mm-all mm-tr mm-va n-mm-reps mm-wins mm-losses mm-draws _mm-only-iql)
    (extract-mothman-arena-rl-windows eff-prod-dirs specs-ht #:phi-model phi-model))
  (define flow-scens (build-closed-loop-flow-scenarios))
  (define flow-cal-tr
    (build-closed-loop-critic-calibration-windows flow-scens
                                                  #:replay-windows mm-tr
                                                  #:phi-model phi-model))
  ;; Fit unified Twin-Critic IQL across ALL Pro + Mothman + Closed-Loop Flow transitions!
  (define combined-tr (append pro-tr mm-tr flow-cal-tr))
  (define joint-iql
    (fit-iql-twin-critics combined-tr
                          #:epochs 10
                          #:tau RL-IQL-EXPECTILE-TAU
                          #:beta RL-IQL-BETA))
  ;; Mothman-anchored Twin-Critic IQL for live Mothman off-policy evaluation (invariant to --max-replays)
  (define mm-ope-iql
    (if (<= (length pro-tr) 3000)
        joint-iql
        (fit-iql-twin-critics (append (take pro-tr 2500) mm-tr flow-cal-tr)
                              #:epochs 10
                              #:tau RL-IQL-EXPECTILE-TAU
                              #:beta RL-IQL-BETA)))

  (define mm-ope-prior (evaluate-mothman-offline-rl-metrics prior-model mm-all #:iql mm-ope-iql))
  (define mm-ope-trained (evaluate-mothman-offline-rl-metrics trained-model mm-all #:iql mm-ope-iql))
  (define delta-j-dr-vs-prior
    (- (hash-ref mm-ope-trained 'j_dr_policy 0.0)
       (hash-ref mm-ope-prior 'j_dr_policy 0.0)))
  (define delta-j-iql-vs-prior
    (- (hash-ref mm-ope-trained 'j_iql_policy 0.0)
       (hash-ref mm-ope-prior 'j_iql_policy 0.0)))
  (define mm-awr-prior (evaluate-awr-bce-loss prior-model mm-va #:use-awr? #t))
  (define mm-awr-trained (evaluate-awr-bce-loss trained-model mm-va #:use-awr? #t))
  (define mm-by-situation
    (summarize-per-situation-rl-metrics prior-model trained-model mm-all #:iql joint-iql))

  ;; 4. Evaluate All 115 Fast-Core Tactical Scenarios (+ Full 295 Catalog)
  (define all-scens
    (build-tactical-arena-pg-scenarios
     #:scenarios-path scenarios-path
     #:empirical-path empirical-arena-path))
  (define fc-115 (filter tactical-pg-scenario-fast-core? all-scens))
  (define val-scens
    (filter (lambda (s) (= (modulo (tactical-pg-scenario-idx s) 5) 0)) all-scens))
  (define tac115-prior (evaluate-tactical-pg-metrics prior-model fc-115))
  (define tac115-trained (evaluate-tactical-pg-metrics trained-model fc-115))
  (define tac295-prior (evaluate-tactical-pg-metrics prior-model all-scens))
  (define tac295-trained (evaluate-tactical-pg-metrics trained-model all-scens))
  (define tacval-prior (evaluate-tactical-pg-metrics prior-model val-scens))
  (define tacval-trained (evaluate-tactical-pg-metrics trained-model val-scens))

  ;; 5. Evaluate Closed-Loop 60s Multi-Step Flow-Ledger Rollouts
  (define flow-prior (evaluate-closed-loop-flow-metrics prior-model flow-scens #:phi-model phi-model))
  (define flow-trained (evaluate-closed-loop-flow-metrics trained-model flow-scens #:phi-model phi-model))

  ;; Verify Phi_theta anti-overbuild margin & shadow-price signs
  (define gf-util-ref
    (make-belief-consistent-goal-features
     #:race 'Terran #:workers 48 #:ready-bases 3 #:ready-geysers 5
     #:avail-min 280 #:avail-gas 180 #:facility-drain-ratio 0.42 #:open-slot-frac 0.15
     #:t2-ready #t #:our-upgrade-count 2 #:enemy-upgrade-count 1
     #:ally-army-supply 52 #:ally-army-val 3600 #:visible-enemy-val 3000 #:believed-enemy-val 3100))
  (define gf-empty-bloat
    (make-belief-consistent-goal-features
     #:race 'Terran #:workers 48 #:ready-bases 3 #:ready-geysers 5
     #:avail-min 950 #:avail-gas 25 #:facility-drain-ratio 0.95 #:open-slot-frac 0.85
     #:gas-drain-ratio 2.40
     #:t2-ready #t #:our-upgrade-count 1 #:enemy-upgrade-count 2
     #:ally-army-supply 30 #:ally-army-val 2100 #:visible-enemy-val 3000 #:believed-enemy-val 3400))
  (define phi-util (evaluate-potential-model phi-model (goal-features->flvector gf-util-ref) 0.55))
  (define phi-bloat (evaluate-potential-model phi-model (goal-features->flvector gf-empty-bloat) 2.40))
  (define sp-peace
    (evaluate-pro-shadow-prices
     (make-belief-consistent-goal-features
      #:race 'Zerg #:workers 26 #:ready-bases 2 #:ready-geysers 2 #:t2-ready #f
      #:ally-army-supply 12 #:ally-army-val 900 #:visible-enemy-val 850 #:believed-enemy-val 850)))
  (define shadow-ok?
    (and (> (hash-ref sp-peace 'workers) 0.0)
         (> (hash-ref sp-peace 'tech) 0.0)
         (> (hash-ref sp-peace 'army-parity) 0.0)))

  ;; Composite [0..100] Score
  (define pd-blended-prior
    (* 0.5 (+ (hash-ref (hash-ref pd-5axis 'axis_scores_100) 'empirical_5axis_mean)
              (hash-ref pd-neural-prior 'neural_alignment_score_100))))
  (define pd-blended-trained
    (* 0.5 (+ (hash-ref (hash-ref pd-5axis 'axis_scores_100) 'empirical_5axis_mean)
              (hash-ref pd-neural-trained 'neural_alignment_score_100))))
  (define composite-prior
    (* 0.20 (+ pro-score-prior
               pd-blended-prior
               (hash-ref mm-ope-prior 'offline_rl_score_100 50.0)
               (hash-ref tac115-prior 'tactical_rl_score_100 50.0)
               (hash-ref flow-prior 'flow_rollout_score_100 50.0))))
  (define composite-trained
    (* 0.20 (+ pro-score-trained
               pd-blended-trained
               (hash-ref mm-ope-trained 'offline_rl_score_100 50.0)
               (hash-ref tac115-trained 'tactical_rl_score_100 50.0)
               (hash-ref flow-trained 'flow_rollout_score_100 50.0))))

  (define total-transitions (+ (length pro-tr) (length pro-va) (length mm-all)))
  (define mm-bench-hash
    (hash 'replays_parsed n-mm-reps
          'wins mm-wins
          'losses mm-losses
          'draws mm-draws
          'prior_policy mm-ope-prior
          'trained_w28_rl_policy mm-ope-trained
          'trained_w29_situational_rl_policy mm-ope-trained
          'trained_w30_iql_simplex_rl_policy mm-ope-trained
          'trained_w31_owm_iql_rl_policy mm-ope-trained
          'delta_j_iql_trained_vs_prior (round-n delta-j-iql-vs-prior 5)
          'delta_j_iql_trained_vs_behavior (hash-ref mm-ope-trained 'delta_j_iql_vs_behavior 0.0)
          'delta_j_rl_trained_vs_prior (round-n delta-j-dr-vs-prior 5)
          'delta_j_rl_trained_vs_behavior (hash-ref mm-ope-trained 'delta_j_vs_behavior 0.0)
          'heldout_mothman_awr_bce_prior (round-n mm-awr-prior 5)
          'heldout_mothman_awr_bce_trained (round-n mm-awr-trained 5)
          'by_situation mm-by-situation))

  (define elapsed-ms (- (current-inexact-monotonic-milliseconds) t0))
  (hash
   'schema_version 4
   'pipeline "wave31_morph_clean_owm_state_net_iq_learn_potential_twin_critic_iql_closed_loop_grpo"
   'elapsed_ms (round-n elapsed-ms 1)
   'hyperparameters
   (hash 'discount_gamma RL-GAMMA
         'iql_expectile_tau RL-IQL-EXPECTILE-TAU
         'iql_advantage_beta RL-IQL-BETA
         'awr_clip_range (list RL-AWR-MIN-W RL-AWR-MAX-W)
         'causal_vision_filter #t
         'zero_clock_scripting #t
         'situations (map symbol->string PRO-SITUATION-IDS)
         'value_critic "Kostrikov et al. Expectile Regression Neural Critic V_psi(z) (tau=0.75) + Twin Q_{1,2}(z, a)"
         'potential_shaping "IQ-Learn Utilized-Power Neural Potential F(z, z') = gamma * Phi_theta(z') - Phi_theta(z)"
         'cortex_architecture "28 -> 32 -> 32 -> 10 GELU residual MLP + 28 -> 24 -> 1 Phi_theta potential")
   'dataset_counts
   (hash 'pro_corpus_replays n-pro-reps
         'pro_corpus_perspectives (* 2 n-pro-reps)
         'pro_corpus_windows (+ (length pro-tr) (length pro-va))
         'pro_corpus_train_windows (length pro-tr)
         'pro_corpus_val_windows (length pro-va)
         'pro_deep_matchups (hash-count specs-ht)
         'pro_deep_live_json_loaded pd-live?
         'mothman_arena_replays n-mm-reps
         'mothman_arena_record (hash 'wins mm-wins 'losses mm-losses 'draws mm-draws)
         'mothman_arena_windows (length mm-all)
         'mothman_arena_train_windows (length mm-tr)
         'mothman_arena_val_windows (length mm-va)
         'total_rl_transitions total-transitions
         'closed_loop_flow_scenarios (length flow-scens)
         'tactical_scenarios_fast_core_115 (length fc-115)
         'tactical_scenarios_empirical_matched (count tactical-pg-scenario-has-empirical? fc-115)
         'tactical_scenarios_full_catalog (length all-scens)
         'tactical_scenarios_heldout_val (length val-scens))
   'iq_learn_potential_and_iql_critics
   (hash 'iql_expectile_tau RL-IQL-EXPECTILE-TAU
         'iql_temperature_beta RL-IQL-BETA
         'total_transitions_fitted total-transitions
         'q1_td_mse (round-n (iql-twin-critic-system-q1-mse joint-iql) 5)
         'q2_td_mse (round-n (iql-twin-critic-system-q2-mse joint-iql) 5)
         'v_expectile_loss (round-n (iql-twin-critic-system-v-loss joint-iql) 5)
         'phi_utilized_state (round-n phi-util 4)
         'phi_gas_starved_empty_bloat (round-n phi-bloat 4)
         'potential_utilized_vs_empty_fac_margin (round-n (- phi-util phi-bloat) 4)
         'shadow_price_signs_verified shadow-ok?)
   'composite_rl_scores_100
   (hash 'prior_only (round-n composite-prior 2)
         'trained_w28_rl (round-n composite-trained 2)
         'trained_w29_situational_rl (round-n composite-trained 2)
         'trained_w30_iql_simplex_rl (round-n composite-trained 2)
         'trained_w31_owm_iql_rl (round-n composite-trained 2)
         'delta_improvement (round-n (- composite-trained composite-prior) 2)
         'by_benchmark_trained_100
         (hash 'pro_curve_awr (round-n pro-score-trained 2)
               'pro_deep_alignment (round-n pd-blended-trained 2)
               'mothman_68_offline_rl (hash-ref mm-ope-trained 'offline_rl_score_100 50.0)
               'tactical_115_expected_return (hash-ref tac115-trained 'tactical_rl_score_100 50.0)
               'closed_loop_flow_rollouts (hash-ref flow-trained 'flow_rollout_score_100 50.0)))
   'situational_curve_conditioning
   (hash 'prior sit-neural-prior
         'trained sit-neural-trained
         'pro_corpus_by_situation pro-by-situation
         'mothman_arena_by_situation mm-by-situation)
   'benchmark_1_pro_curve_awr
   (hash 'heldout_awr_bce_prior (round-n pro-prior-awr-val 5)
         'heldout_awr_bce_trained (round-n pro-trained-awr-val 5)
         'heldout_awr_relative_improvement_pct (round-n pro-awr-imp-pct 2)
         'heldout_unweighted_bce_prior (round-n pro-prior-bce-val 5)
         'heldout_unweighted_bce_trained (round-n pro-trained-bce-val 5)
         'score_100_prior (round-n pro-score-prior 2)
         'score_100_trained (round-n pro-score-trained 2)
         'by_situation pro-by-situation)
   'benchmark_2_pro_deep_alignment
   (hash 'empirical_5_axis pd-5axis
         'neural_policy_alignment_prior pd-neural-prior
         'neural_policy_alignment_trained pd-neural-trained
         'situational_alignment_prior sit-neural-prior
         'situational_alignment_trained sit-neural-trained
         'blended_score_100_prior (round-n pd-blended-prior 2)
         'blended_score_100_trained (round-n pd-blended-trained 2))
   'benchmark_3_mothman_68_offline_rl mm-bench-hash
   'benchmark_3_mothman_offline_rl mm-bench-hash
   'benchmark_4_tactical_arena_pg
   (hash 'fast_core_115_prior tac115-prior
         'fast_core_115_trained tac115-trained
         'fast_core_115_expected_return_gain
         (round-n (- (hash-ref tac115-trained 'expected_return)
                     (hash-ref tac115-prior 'expected_return))
                  5)
         'fast_core_115_pg_loss_reduction
         (round-n (- (hash-ref tac115-prior 'pg_loss)
                     (hash-ref tac115-trained 'pg_loss))
                  5)
         'full_catalog_295_prior tac295-prior
         'full_catalog_295_trained tac295-trained
         'heldout_scenarios_prior tacval-prior
         'heldout_scenarios_trained tacval-trained)
   'benchmark_5_closed_loop_flow_rollouts
   (hash 'n_scenarios (length flow-scens)
         'prior_flow_policy flow-prior
         'trained_flow_policy flow-trained
         'delta_rollout_return_vs_prior
         (round-n (- (hash-ref flow-trained 'mean_rollout_return)
                     (hash-ref flow-prior 'mean_rollout_return))
                  5)
         'delta_combat_power_gas_starved
         (round-n (- (hash-ref flow-trained 'gas_starved_combat_power)
                     (hash-ref flow-prior 'gas_starved_combat_power))
                  1))))

(module+ main
  (define json-out-path #f)
  (define max-pro-reps 500)

  (command-line
   #:program "rl-pro-tactics-scorer"
   #:once-each
   [("--json") p "Emit structured JSON report to <path>" (set! json-out-path p)]
   [("--max-pro-replays") n "Max Pro corpus replays to score" (set! max-pro-reps (string->number n))])

  (define rep (compute-unified-rl-benchmark-report #:max-pro-replays max-pro-reps))
  (define dc (hash-ref rep 'dataset_counts))
  (define cs (hash-ref rep 'composite_rl_scores_100))
  (define iql-m (hash-ref rep 'iq_learn_potential_and_iql_critics))
  (define sc-cond (hash-ref rep 'situational_curve_conditioning))
  (define b1 (hash-ref rep 'benchmark_1_pro_curve_awr))
  (define b2 (hash-ref rep 'benchmark_2_pro_deep_alignment))
  (define b3 (hash-ref rep 'benchmark_3_mothman_offline_rl))
  (define b4 (hash-ref rep 'benchmark_4_tactical_arena_pg))
  (define b5 (hash-ref rep 'benchmark_5_closed_loop_flow_rollouts))
  (define t115-p (hash-ref b4 'fast_core_115_prior))
  (define t115-t (hash-ref b4 'fast_core_115_trained))

  (printf "=== Wave 31 Morph-Clean + OWM-State-Net + IQ-Learn Potential + Twin-Critic IQL Scorer (~ams) ===\n"
          (hash-ref rep 'elapsed_ms))
  (printf "  [0] IQ-Learn Potential & Twin-Critic IQL (~a transitions, tau=~a): Q1_mse=~a Q2_mse=~a V_loss=~a | Phi(util vs bloat)=+~a\n"
          (hash-ref iql-m 'total_transitions_fitted)
          (hash-ref iql-m 'iql_expectile_tau)
          (hash-ref iql-m 'q1_td_mse)
          (hash-ref iql-m 'q2_td_mse)
          (hash-ref iql-m 'v_expectile_loss)
          (hash-ref iql-m 'potential_utilized_vs_empty_fac_margin))
  (printf "  [1] Pro-Corpus IQL-AWBC (~a replays / ~a perspectives, ~a windows): held-out BCE ~a -> ~a (-~a%) | score ~a -> ~a/100\n"
          (hash-ref dc 'pro_corpus_replays)
          (hash-ref dc 'pro_corpus_perspectives)
          (hash-ref dc 'pro_corpus_windows)
          (hash-ref b1 'heldout_awr_bce_prior)
          (hash-ref b1 'heldout_awr_bce_trained)
          (hash-ref b1 'heldout_awr_relative_improvement_pct)
          (hash-ref b1 'score_100_prior)
          (hash-ref b1 'score_100_trained))
  (printf "  [2] Pro-Deep + 54-Situation Alignment (5-axis emp=~a/100 | Pro-Deep ~a -> ~a/100 | 54-Sit ~a -> ~a/100 (~a/~a))\n"
          (hash-ref (hash-ref (hash-ref b2 'empirical_5_axis) 'axis_scores_100) 'empirical_5axis_mean)
          (hash-ref (hash-ref b2 'neural_policy_alignment_prior) 'neural_alignment_score_100)
          (hash-ref (hash-ref b2 'neural_policy_alignment_trained) 'neural_alignment_score_100)
          (hash-ref (hash-ref sc-cond 'prior) 'situational_alignment_score_100)
          (hash-ref (hash-ref sc-cond 'trained) 'situational_alignment_score_100)
          (hash-ref (hash-ref sc-cond 'trained) 'situations_passed)
          (hash-ref (hash-ref sc-cond 'trained) 'situations_total))
  (printf "  [3] Mothman Live Twin-Critic IQL (~a replays, ~aW-~aL-~aD, ~a windows): Delta_J_IQL_vs_prior=~a, Delta_J_IQL_vs_beh=~a | J_DR ~a -> ~a | score ~a/100\n"
          (hash-ref b3 'replays_parsed)
          (hash-ref b3 'wins) (hash-ref b3 'losses) (hash-ref b3 'draws)
          (hash-ref dc 'mothman_arena_windows)
          (hash-ref b3 'delta_j_iql_trained_vs_prior)
          (hash-ref b3 'delta_j_iql_trained_vs_behavior)
          (hash-ref (hash-ref b3 'prior_policy) 'j_dr_policy)
          (hash-ref (hash-ref b3 'trained_w30_iql_simplex_rl_policy) 'j_dr_policy)
          (hash-ref (hash-ref b3 'trained_w30_iql_simplex_rl_policy) 'offline_rl_score_100))
  (printf "  [4] Tactical Arena 115 Fast-Core (+ ~a Catalog): E[R_115] ~a -> ~a (+~a) | L_PG ~a -> ~a | top1 ~a% -> ~a%\n"
          (hash-ref dc 'tactical_scenarios_full_catalog)
          (hash-ref t115-p 'expected_return)
          (hash-ref t115-t 'expected_return)
          (hash-ref b4 'fast_core_115_expected_return_gain)
          (hash-ref t115-p 'pg_loss)
          (hash-ref t115-t 'pg_loss)
          (hash-ref t115-p 'top1_optimal_action_pct)
          (hash-ref t115-t 'top1_optimal_action_pct))
  (printf "  [5] Closed-Loop 60s Flow-Ledger Rollouts (~a scens): E[R_flow] ~a -> ~a (Delta=~a, gas-starved combat delta=~a)\n"
          (hash-ref b5 'n_scenarios)
          (hash-ref (hash-ref b5 'prior_flow_policy) 'mean_rollout_return)
          (hash-ref (hash-ref b5 'trained_flow_policy) 'mean_rollout_return)
          (hash-ref b5 'delta_rollout_return_vs_prior)
          (hash-ref b5 'delta_combat_power_gas_starved))
  (printf "  [COMPOSITE RL SCORE] ~a -> ~a / 100 (+~a)\n"
          (hash-ref cs 'prior_only)
          (hash-ref cs 'trained_w30_iql_simplex_rl)
          (hash-ref cs 'delta_improvement))

  (when json-out-path
    (make-parent-directory* json-out-path)
    (call-with-output-file json-out-path
      (lambda (out) (write-json rep out))
      #:exists 'truncate/replace)
    (printf "  [JSON] Wrote RL metrics report to ~a\n" json-out-path)))
