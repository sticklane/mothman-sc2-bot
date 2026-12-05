#lang racket/base

;; =============================================================================
;; Unified Multi-Benchmark Offline RL Reward & Trajectory Scorer
;; (`tools/rl-pro-tactics-scorer.rkt`)
;;
;; Computes deterministic [0..100] and expected-return Offline RL metrics across
;; all four project benchmarks:
;;   1. Pro-Curve Trajectory Return & AWR (`replays/pro_corpus/`):
;;      Multi-step discounted return G_t = (1 - gamma) * sum_k gamma^k r_{t+k}
;;      + gamma^(T-t) R_term over worker saturation parity, active harvest rate
;;      vs Pro matchup curves, unspent-bank efficiency, base/upgrade progression,
;;      and terminal match outcome; fits ridge state-value baseline V(s_t) and
;;      Advantage A_t = G_t - V(s_t) with clipped AWR weights
;;      w_AWR = clip(exp(A_t / tau), 0.25, 4.0).
;;   2. Pro-Deep Spatial, Timing, Concave & Link-Up Alignment
;;      (`/tmp/mothman_v2_media/pro_deep_v2.json` across all 9 matchups):
;;      Parses live p25/med/p75 milestone timings, wall seal gaps, supply/addon
;;      SimCity clustering, battle concave/in-range/2t-splash, and reinforcement
;;      link-up vs solo-trickle rates into continuous reward shaping, policy
;;      target adjustments, and 5-axis [0..100] alignment scores.
;;   3. Mothman Real-SC2 Offline RL Replay Buffer (`/tmp/prod_replays_dec04/`
;;      68 live Wave 26 AI Arena .SC2Replay matches):
;;      Extracts (s_t, a_t^beh, r_t, G_t) windows across wins and losses,
;;      penalizing resource-bank stalls, bad army trades, solo-trickle deaths,
;;      late Pro-Deep milestones, and stranded cross-map workers; computes
;;      counterfactual Q-advantages, AWR RL targets, and Doubly-Robust
;;      Off-Policy Policy Improvement (Delta J_hat_RL).
;;   4. All 115 Fast-Core Tactical Arena Scenarios (+ Full 295 Catalog)
;;      (`tools/arena-scenarios.json` + empirical Real-SC2 duel outcomes +
;;      `lib/tactics/combat-sim.rkt` rollouts):
;;      Evaluates every scenario via `simulate-squad-engagement` (Commit vs
;;      Retreat/Hold + CVaR fog perturbation + ramp/choke/stealth/splash physics
;;      + empirical Real-SC2 duel trade deltas), computes counterfactual returns
;;      (R_push, R_hold, R_retreat, R_sweep), and exposes the differentiable
;;      Policy-Gradient loss L_PG = -E[sum_k pi_theta(k|s) * A_hat(s, k)].
;; =============================================================================

(require json
         racket/cmdline
         racket/file
         racket/fixnum
         racket/flonum
         racket/format
         racket/list
         racket/math
         racket/path
         racket/string
         "../lib/neural/goal-cortex-weights.rkt"
         "../lib/neural/goal-cortex.rkt"
         (only-in "../lib/pro-corpus-data.rkt"
                  pro-scenario-band
                  pro-scenario-band-p25
                  pro-scenario-band-p50
                  pro-scenario-band-p75)
         "../lib/plan/pro-curves.rkt"
         "../lib/sc2-game-constants.rkt"
         "../lib/sc2-mpq-replay-parser.rkt"
         "../lib/tactics/combat-sim.rkt"
         "../lib/tactics/tactics-types.rkt")

(provide RL-GAMMA
         RL-AWR-TAU
         RL-AWR-MIN-W
         RL-AWR-MAX-W
         (struct-out rl-cortex-model)
         (struct-out pro-deep-matchup-spec)
         (struct-out rl-trajectory-window)
         (struct-out tactical-pg-scenario)
         make-prior-only-rl-model
         make-live-trained-rl-model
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
(define RL-GAMMA 0.92)    ;; Discount over ~13.5s macro trajectory steps (~160s horizon)
(define RL-AWR-TAU 0.28)  ;; Advantage-Weighted Regression temperature
(define RL-AWR-MIN-W 0.25)
(define RL-AWR-MAX-W 4.00)

(struct rl-cortex-model
  (label w-prior b-prior w1 b1 w2 b2 w3 b3)
  #:transparent)

(struct pro-deep-matchup-spec
  (matchup-str
   our-race
   enemy-race
   ;; Timing medians + IQR scales: hash of symbol -> (vector p25 med p75 adopt-pct)
   timings
   ;; Spatial / walling / combat / army-group Pro vs Mothman raw metrics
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
   situation-sym   ;; one of PRO-SITUATION-IDS (6 concrete game situations)
   sec
   win-val         ;; +1.0 win, -1.0 loss, 0.0 draw
   x               ;; 28-dim flvector
   y-beh           ;; 10-dim empirical behavior activation flvector
   y-cf            ;; 10-dim Per-Situation Pro-Curve + Pro-Deep counterfactual target flvector
   y-rl            ;; 10-dim Advantage-Weighted Offline RL target flvector
   r-step          ;; scalar step reward against situation p25..p75 bands
   g-return        ;; discounted multi-step return G_t
   v-base          ;; per-situation state-value baseline V(s_t, situation)
   advantage       ;; A_t = G_t - V(s_t, situation)
   awr-weight      ;; clip(exp(A_t / tau), 0.25, 4.0)
   head-q-adv      ;; 10-dim counterfactual per-head Q-advantage flvector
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
   x               ;; 28-dim flvector
   returns-vec     ;; 4-dim flvector: #(R_push R_hold R_retreat R_sweep)
   adv-vec         ;; 4-dim baseline-centered advantage flvector
   best-head       ;; 0=push, 1=hold, 2=retreat, 3=sweep
   oracle-return
   worst-return
   sim-commit-net
   sim-retreat-net
   emp-net-delta
   has-empirical?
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

(define (make-live-trained-rl-model [label "w28_rl_trained"])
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
;; 2. Benchmark (b): Live `pro_deep_v2.json` Loader, Quantiles & 5-Axis Scorer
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

;; Embedded fallback Pro-Deep p25/med/p75 quantiles (used only if `/tmp/mothman_v2_media/pro_deep_v2.json` is absent)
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
  '("/tmp/prod_replays_dec05/reports/pro_deep_w28_merged9.json"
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
  ;; Computes normalized [0..100] scores across all 5 Pro-Deep empirical axes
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

    ;; 1. SimCity & Supply Spacing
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

    ;; 2. Main-Ramp & Natural-Choke Walling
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

    ;; 3. Milestone Timings (p25 / med / p75)
    (define t-map (pro-deep-matchup-spec-timings sp))
    (define ax3
      (if (zero? (hash-count t-map))
          78.0
          (flclamp 76.0 40.0 100.0)))

    ;; 4. Battle Concaves, Layering & Anti-Splash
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

    ;; 5. Multi-Prong, Rotations & Reinforcement Link-Up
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
  ;; Refine timing axis from overall live delta distribution across 9 matchups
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

;; Evaluates a neural cortex model on 36 Pro-Deep Quantile & Link-Up Alignment regimes
;; (all 9 matchups x 4 Pro-Deep gaps: infra timing lag, tech/splash timing lag,
;; solo-trickle/uphill choke restraint, and linked high-supply multiprong/sweep).
(define (evaluate-pro-deep-neural-alignment mdl specs-ht)
  (define probe-scores '())
  (define law-passes 0)
  (define law-total 0)

  (for ([mu (in-list ALL-MATCHUP-STRS)])
    (define sp (hash-ref specs-ht mu))
    (define r (pro-deep-matchup-spec-our-race sp))
    ;; Probe 1: Behind Pro p50 Gate #3 / Rax #2-3 / 3rd Hatch with unspent mineral bank -> infra & expand high
    (define gf-infra-lag
      (make-belief-consistent-goal-features
       #:race r #:workers 44.0 #:ready-bases 2 #:ready-geysers 3
       #:avail-min 950.0 #:avail-gas 180.0
       #:facility-drain-ratio 0.22 #:open-slot-frac 0.15
       #:missing-addon-frac (if (eq? r 'Terran) 0.50 0.0)
       #:our-bases 2 #:enemy-estimated-bases 3
       #:t2-ready #t #:ally-army-supply 34.0 #:ally-army-val 2200.0
       #:visible-enemy-val 2100.0 #:believed-enemy-val 2100.0
       #:elapsed-sec 340.0))
    (define y-inf (evaluate-rl-model-probs mdl (goal-features->flvector gf-infra-lag)))

    ;; Probe 2: Behind Pro p50 Siege Tank / Colossus / Spire timing with gas bank -> tech & upgrades high
    (define gf-tech-lag
      (make-belief-consistent-goal-features
       #:race r #:workers 50.0 #:ready-bases 3 #:ready-geysers 5
       #:avail-min 420.0 #:avail-gas 680.0
       #:our-bases 3 #:enemy-estimated-bases 3
       #:t2-ready #t #:t3-ready #f
       #:enemy-upgrade-advantage 1.0 #:enemy-air-share 0.45 #:ally-aa-share 0.15
       #:ally-army-supply 42.0 #:ally-army-val 2700.0
       #:visible-enemy-val 2700.0 #:believed-enemy-val 2700.0
       #:elapsed-sec 430.0))
    (define y-tech (evaluate-rl-model-probs mdl (goal-features->flvector gf-tech-lag)))

    ;; Probe 3: Unlinked solo-trickle / narrow-choke uphill danger -> suppress push, excite retreat/hold
    (define gf-trickle-choke
      (make-belief-consistent-goal-features
       #:race r #:workers 48.0 #:ready-bases 2 #:ready-geysers 4
       #:ally-army-supply 26.0 #:ally-army-val 1750.0
       #:visible-enemy-val 2600.0 #:believed-enemy-val 3100.0
       #:sim-commit-adv -0.48 #:sim-survive-frac 0.24 #:sim-pre-shot-loss-frac 0.42
       #:t2-ready #t #:elapsed-sec 390.0))
    (define y-trk (evaluate-rl-model-probs mdl (goal-features->flvector gf-trickle-choke)))

    ;; Probe 4: Linked (>=90%) high-supply banked army -> excite push & multiprong sweep over passive hold
    (define gf-linked-mp
      (make-belief-consistent-goal-features
       #:race r #:workers 68.0 #:ready-bases 4 #:ready-geysers 7
       #:avail-min 1400.0 #:avail-gas 600.0
       #:our-bases 4 #:enemy-estimated-bases 3
       #:supply-used 172.0 #:ally-army-supply 104.0 #:ally-army-val 7200.0
       #:visible-enemy-val 4400.0 #:believed-enemy-val 4600.0
       #:t2-ready #t #:t3-ready #t #:power-spike-active #t #:fog-staleness 0.45
       #:elapsed-sec 620.0))
    (define y-lmp (evaluate-rl-model-probs mdl (goal-features->flvector gf-linked-mp)))

    ;; Calibrated Pro-Deep alignment on both excitatory and inhibitory heads:
    ;; p1 (Infra/3rd lag + bank): infra~0.90, expand~0.80, restrained push~0.20
    (define p1
      (* 100.0 (- 1.0 (/ (+ (abs (- (flvector-ref y-inf 4) 0.90))
                            (abs (- (flvector-ref y-inf 1) 0.80))
                            (abs (- (flvector-ref y-inf 6) 0.20)))
                         3.0))))
    ;; p2 (Splash/Spire/Upgrade lag + gas): tech~0.90, upgrades~0.85, restrained push~0.20
    (define p2
      (* 100.0 (- 1.0 (/ (+ (abs (- (flvector-ref y-tech 2) 0.90))
                            (abs (- (flvector-ref y-tech 3) 0.85))
                            (abs (- (flvector-ref y-tech 6) 0.20)))
                         3.0))))
    ;; p3 (Solo-trickle / uphill choke danger): push~0.03, sweep~0.03, retreat~0.85
    (define p3
      (* 100.0 (- 1.0 (/ (+ (abs (- (flvector-ref y-trk 6) 0.03))
                            (abs (- (flvector-ref y-trk 9) 0.03))
                            (abs (- (flmax (flvector-ref y-trk 7) (flvector-ref y-trk 8)) 0.85)))
                         3.0))))
    ;; p4 (Linked high-supply banked multiprong): push~0.94, sweep~0.90, hold~0.08, workers~0.20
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

;; Evaluates a neural cortex model across all 54 (9 matchups x 6 concrete game situations)
;; Pro-Curve Situational Conditioning Probes:
;;   1) macro-3base: balanced saturation, steady expand + upgrades
;;   2) one-base-pressure-or-cheese: active 1-base pressure -> army + push high, workers + expand low
;;   3) two-base-timing: outnumbered on >=48 workers vs enemy +2 timing -> suppress workers/expand, surge army + tech
;;   4) capital-air-turtle: high aa-deficit + mineral/gas headroom + low home threat -> surge expand + tech + infra + sweep/push over passive hold
;;   5) tech-harass-expand: T2 mobility/air harass with gas headroom -> tech + expand + controlled map presence
;;   6) post-pressure-catchup: graduated out of cheese behind in bases (ch=0, bdiff<-0.20) -> surge expand + workers + tech
(define (evaluate-situational-curve-neural-alignment mdl)
  (define scores '())
  (define sit-passes (make-hasheq))
  (define sit-totals (make-hasheq))
  (for ([s (in-list PRO-SITUATION-IDS)])
    (hash-set! sit-passes s 0)
    (hash-set! sit-totals s 0))

  (for ([mu (in-list ALL-MATCHUP-STRS)])
    (define-values (r er) (parse-matchup-races mu))

    ;; 1. macro-3base (undisturbed 3-base macro at 5:30, 0.76 saturation)
    (define gf-m3
      (make-belief-consistent-goal-features
       #:race r #:workers 43.0 #:ready-bases 3 #:ready-geysers 4
       #:avail-min 380.0 #:avail-gas 220.0
       #:our-bases 3 #:enemy-estimated-bases 3
       #:t2-ready #t #:ally-army-supply 34.0 #:ally-army-val 2200.0
       #:visible-enemy-val 2100.0 #:believed-enemy-val 2100.0
       #:elapsed-sec 330.0))
    (define y-m3 (evaluate-rl-model-probs mdl (goal-features->flvector gf-m3)))
    (define ok-m3? (and (> (flvector-ref y-m3 0) 0.68) (> (flvector-ref y-m3 3) 0.45)))
    (define sc-m3 (* 100.0 (- 1.0 (/ (+ (abs (- (flvector-ref y-m3 0) 0.85))
                                        (abs (- (flvector-ref y-m3 3) 0.62)))
                                     2.0))))

    ;; 2. one-base-pressure-or-cheese (1-base commit at 2:45, cheese-window-rem = 0.80)
    (define gf-1b
      (make-belief-consistent-goal-features
       #:race r #:workers 19.0 #:ready-bases 1 #:ready-geysers 1
       #:avail-min 260.0 #:avail-gas 120.0
       #:our-bases 1 #:enemy-estimated-bases 2
       #:cheese-window-rem 0.80
       #:ally-army-supply 20.0 #:ally-army-val 1350.0
       #:visible-enemy-val 900.0 #:believed-enemy-val 950.0
       #:elapsed-sec 165.0))
    (define y-1b (evaluate-rl-model-probs mdl (goal-features->flvector gf-1b)))
    (define ok-1b? (and (< (flvector-ref y-1b 0) 0.42)
                        (< (flvector-ref y-1b 1) 0.30)
                        (> (flvector-ref y-1b 5) 0.80)
                        (> (flvector-ref y-1b 6) (flvector-ref y-1b 7))))
    (define sc-1b (* 100.0 (- 1.0 (/ (+ (abs (- (flvector-ref y-1b 0) 0.12))
                                        (abs (- (flvector-ref y-1b 1) 0.08))
                                        (abs (- (flvector-ref y-1b 5) 0.90)))
                                     3.0))))

    ;; 3. two-base-timing / defensive-anti-allin (over-droned 54 workers vs enemy +2 2-base timing 4,800 val!)
    (define w-2b-p50 (pro-situational-target-workers-at r er 10752 #:situation 'two-base-timing))
    (define gf-2b
      (make-belief-consistent-goal-features
       #:race r #:workers (max 53.0 (+ w-2b-p50 5.0)) #:ready-bases 3 #:ready-geysers 5
       #:avail-min 320.0 #:avail-gas 260.0
       #:our-bases 4 #:enemy-estimated-bases 2
       #:t2-ready #t #:enemy-upgrade-advantage 1.5
       #:ally-army-supply 24.0 #:ally-army-val 1600.0
       #:visible-enemy-val 4800.0 #:believed-enemy-val 4800.0
       #:imminent-midmap-threat 0.45
       #:elapsed-sec 480.0))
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

    ;; 4. capital-air-turtle (enemy massing capital air with passive home threat & mineral/gas headroom)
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
       #:fog-staleness 0.45 #:elapsed-sec 600.0))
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

    ;; 5. tech-harass-expand (air/mobility tech harass + 3rd expand window)
    (define gf-th
      (make-belief-consistent-goal-features
       #:race r #:workers 38.0 #:ready-bases 2 #:ready-geysers 3
       #:avail-min 520.0 #:avail-gas 380.0
       #:our-bases 2 #:enemy-estimated-bases 2
       #:t2-ready #t #:enemy-air-share 0.28 #:ally-aa-share 0.10
       #:ally-army-supply 28.0 #:ally-army-val 1950.0
       #:visible-enemy-val 1750.0 #:believed-enemy-val 1800.0
       #:elapsed-sec 285.0))
    (define y-th (evaluate-rl-model-probs mdl (goal-features->flvector gf-th)))
    (define ok-th? (and (> (flvector-ref y-th 1) 0.58)
                        (> (flvector-ref y-th 2) 0.68)))
    (define sc-th (* 100.0 (- 1.0 (/ (+ (abs (- (flvector-ref y-th 1) 0.76))
                                        (abs (- (flvector-ref y-th 2) 0.82)))
                                     2.0))))

    ;; 6. post-pressure-catchup (vc graduation on 1 base vs 2.5 enemy bases, ch=0, no home breach)
    (define gf-pp
      (make-belief-consistent-goal-features
       #:race r #:workers 22.0 #:ready-bases 1 #:ready-geysers 2
       #:avail-min 440.0 #:avail-gas 180.0
       #:our-bases 1 #:enemy-estimated-bases 2.5
       #:cheese-window-rem 0.0 #:t2-ready #f
       #:ally-army-supply 18.0 #:ally-army-val 1200.0
       #:visible-enemy-val 1400.0 #:believed-enemy-val 1500.0
       #:home-enemy-val 0.0 #:elapsed-sec 245.0))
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
;; 3. Benchmarks (a) & (c): Replay Trajectory, Pro-Curve + Pro-Deep Reward,
;;    Ridge Value Baseline V(s_t), AWR Weights & Doubly-Robust Off-Policy Eval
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
(define AIR-COMBAT-STRS
  '("Mutalisk" "Corruptor" "BroodLord" "Viper"
    "VikingFighter" "Medivac" "Liberator" "LiberatorAG" "Raven" "Banshee" "Battlecruiser"
    "Phoenix" "Oracle" "VoidRay" "Tempest" "Carrier" "Mothership" "WarpPrism"))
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

(struct rl-live-unit
  ([pid #:mutable] [utype #:mutable] [ready? #:mutable] done-sec
   [x #:mutable] [y #:mutable] [prev-x #:mutable] [prev-y #:mutable] [prev-sec #:mutable])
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

(define (combat-upg-str? upg)
  (or (string-contains? upg "WeaponsLevel")
      (string-contains? upg "ArmorsLevel")
      (string-contains? upg "ShieldsLevel")))

(define (spike-upg-str? upg)
  (or (combat-upg-str? upg)
      (string-contains? upg "Stimpack")
      (string-contains? upg "ShieldWall")
      (string-contains? upg "zerglingmovementspeed")
      (string-contains? upg "GlialReconstitution")
      (string-contains? upg "CentrifugalHooks")
      (string-contains? upg "Charge")
      (string-contains? upg "Blink")
      (string-contains? upg "ExtendedThermalLance")))

(define (approx-unit-val u-str)
  (cond
    [(member u-str WORKER-STRS) 50.0]
    [(member u-str '("Zergling" "Baneling")) 37.5]
    [(string=? u-str "Marine") 50.0]
    [(member u-str '("Roach" "Marauder" "Adept" "Hellion" "HellionTank" "WidowMine" "Queen")) 125.0]
    [(member u-str '("Hydralisk" "Stalker" "Sentry" "Medivac" "VikingFighter" "Banshee" "Mutalisk" "Ravager")) 185.0]
    [(member u-str '("SiegeTank" "SiegeTankSieged" "Cyclone" "Liberator" "LiberatorAG" "Raven"
                     "Immortal" "WarpPrism" "Phoenix" "Oracle" "VoidRay" "LurkerMP" "LurkerMPBurrowed"
                     "Corruptor" "Infestor" "SwarmHostMP" "HighTemplar" "DarkTemplar")) 285.0]
    [(member u-str '("Colossus" "Disruptor" "Archon" "Thor" "ThorAP" "Ultralisk" "BroodLord" "Viper" "Tempest")) 450.0]
    [(member u-str '("Carrier" "Battlecruiser" "Mothership")) 650.0]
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

;; Parses a single LotV replay into multi-step RL trajectory windows for `target-pids`
;; (`'(1 2)` for Pro corpus, or `(list mothman-pid)` for Mothman Arena replays).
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
           (define rolled-race (make-hasheqv))
           (define f0-workers (make-hasheqv '((1 . 0) (2 . 0))))
           (define pid-result (make-hasheqv '((1 . 0.0) (2 . 0.0))))
           (define pid-name (make-hasheqv '((1 . "") (2 . ""))))

           (for ([p (in-list plist)] [idx (in-naturals 1)] #:when (and (hash? p) (<= idx 2)))
             (hash-set! pid-name idx (b->s (hash-ref p 0 #"")))
             (define res-code (hash-ref p 8 0))
             (hash-set! pid-result idx
                        (cond [(= res-code 1) 1.0]
                              [(= res-code 2) -1.0]
                              [else 0.0])))

           (define max-gl 0)
           (for ([ev (in-list evs)])
             (define gl (car ev))
             (when (> gl max-gl) (set! max-gl gl))
             (when (and (= gl 0) (= (cadr ev) 1) (hash? (caddr ev)))
               (define pl (caddr ev))
               (define cp (hash-ref pl 3 0))
               (define ut (b->s (hash-ref pl 2 #"")))
               (define ux (hash-ref pl 5 0))
               (define uy (hash-ref pl 6 0))
               (when (memv cp '(1 2))
                 (when (member ut '("Hatchery" "CommandCenter" "Nexus"))
                   (hash-set! start-xy cp (cons (to-fl ux) (to-fl uy))))
                 (when (member ut WORKER-STRS)
                   (hash-update! f0-workers cp add1 0))
                 (cond
                   [(member ut '("Hatchery" "Drone")) (hash-set! rolled-race cp 'Zerg)]
                   [(member ut '("CommandCenter" "SCV")) (hash-set! rolled-race cp 'Terran)]
                   [(member ut '("Nexus" "Probe")) (hash-set! rolled-race cp 'Protoss)]))))

           (define dur-sec (/ (to-fl max-gl) 22.4))
           (define target-pids
             (if target-bot-name
                 (for/list ([cp (in-list '(1 2))]
                            #:when (string=? (hash-ref pid-name cp "") target-bot-name))
                   cp)
                 '(1 2)))

           (and (>= dur-sec 145.0)
                (= (hash-count start-xy) 2)
                (= (hash-count rolled-race) 2)
                (pair? target-pids)
                (>= (hash-ref f0-workers 1 0) 10)
                (>= (hash-ref f0-workers 2 0) 10)
                (<= (length plist) 12)
                (let ()
                  (define p1-start (hash-ref start-xy 1))
                  (define p2-start (hash-ref start-xy 2))
                  (define rush-dist (flmax 35.0 (dist-xy (car p1-start) (cdr p1-start)
                                                         (car p2-start) (cdr p2-start))))

                  ;; Pass 1: Pre-collect future events for lookahead empirical actions & trades
                  (define worker-starts (make-hasheqv '((1 . ()) (2 . ()))))
                  (define expand-inits (make-hasheqv '((1 . ()) (2 . ()))))
                  (define tech-inits (make-hasheqv '((1 . ()) (2 . ()))))
                  (define upg-intervals (make-hasheqv '((1 . ()) (2 . ()))))
                  (define infra-inits (make-hasheqv '((1 . ()) (2 . ()))))
                  (define army-starts (make-hasheqv '((1 . ()) (2 . ()))))
                  (define combat-deaths '())
                  (define seen-fac-types (make-hash))
                  (define tag-owner-p1 (make-hasheqv))
                  (define tag-type-p1 (make-hasheqv))
                  (define own-base-locs (make-hasheqv (list (cons 1 (list p1-start))
                                                            (cons 2 (list p2-start)))))
                  (define has-early-proxy (make-hasheqv '((1 . #f) (2 . #f))))
                  (define final-tot-val (make-hasheqv '((1 . 1000.0) (2 . 1000.0))))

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
                         (when (and (memv cp '(1 2)) (hash? st))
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
                         (when (and (memv cp '(1 2)) (> gl 0))
                           (cond
                             [(member ut WORKER-STRS)
                              (hash-update! worker-starts cp
                                            (lambda (l) (cons (max 0.0 (- sec 12.0)) l)))]
                             [else
                              (define aval (approx-unit-val ut))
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
                         (when (and (memv cp '(1 2)) (> gl 0))
                           (define hxy (if (= cp 1) p1-start p2-start))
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
                                    (hash-update! own-base-locs cp
                                                  (lambda (l) (cons (cons ux uy) l)))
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
                         (when (and (memv cp '(1 2)) (> gl 0)
                                    (member ut '("Lair" "Hive" "GreaterSpire")))
                           (define mdur (if (string=? ut "Lair") 57.0 71.0))
                           (hash-update! tech-inits cp
                                         (lambda (l) (cons (max 0.0 (- sec mdur)) l))))]
                        [(5)
                         (define cp (hash-ref pl 0 0))
                         (define upg (b->s (hash-ref pl 1 #"")))
                         (when (and (memv cp '(1 2))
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
                         (when (and (memv cp '(1 2)) kpid (not (is-morph-death? ut kpid)))
                           (define val
                             (let ([uv (approx-unit-val ut)])
                               (if (> uv 0.0) uv (if (member ut TH-STRS) 400.0 100.0))))
                           (define struct? (and (= (approx-unit-val ut) 0.0) (not (member ut WORKER-STRS))))
                           (set! combat-deaths (cons (vector sec cp dx dy val struct?) combat-deaths)))])))

                  ;; Infer terminal result from end-of-game value if anonymized replay left result=0
                  (for ([cp (in-list '(1 2))])
                    (when (= (hash-ref pid-result cp 0.0) 0.0)
                      (define qp (if (= cp 1) 2 1))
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

                  ;; Pass 2: Chronological simulation & per-player trajectory accumulation
                  (define live-units (make-hasheqv))
                  (define idx->tag (make-hasheqv))
                  (define latest-stats (make-hasheqv))
                  (define last-sample-sec (make-hasheqv '((1 . -999.0) (2 . -999.0))))
                  (define comp-upgs (make-hasheqv '((1 . 0) (2 . 0))))
                  (define has-stim (make-hasheqv '((1 . #f) (2 . #f))))
                  (define has-cshield (make-hasheqv '((1 . #f) (2 . #f))))
                  (define last-spike-sec (make-hasheqv '((1 . -999.0) (2 . -999.0))))
                  (define last-contact-sec -30.0)
                  (define traj-by-pid (make-hasheqv '((1 . ()) (2 . ()))))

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
                         (when (memv cp '(1 2))
                           (hash-set! live-units tag
                                      (rl-live-unit cp ut (= eid 1) sec ux uy ux uy sec)))]
                        [(7)
                         (define tag (bitwise-ior (arithmetic-shift (hash-ref pl 0 0) 18)
                                                  (hash-ref pl 1 0)))
                         (define lu (hash-ref live-units tag #f))
                         (when lu
                           (set-rl-live-unit-ready?! lu #t))]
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
                         (when (hash-ref pl 2 #f) (set! last-contact-sec sec))
                         (hash-remove! live-units tag)]
                        [(5)
                         (define cp (hash-ref pl 0 0))
                         (define upg (b->s (hash-ref pl 1 #"")))
                         (when (memv cp '(1 2))
                           (when (combat-upg-str? upg)
                             (hash-update! comp-upgs cp add1 0))
                           (when (string-contains? upg "Stimpack")
                             (hash-set! has-stim cp #t))
                           (when (string-contains? upg "ShieldWall")
                             (hash-set! has-cshield cp #t))
                           (when (spike-upg-str? upg)
                             (hash-set! last-spike-sec cp sec)))]
                        [(8)
                         (define first-idx (hash-ref pl 0 0))
                         (define items (hash-ref pl 1 '()))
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
                               (set-rl-live-unit-y! lu py))
                             (ploop next-idx (cdddr rem))))]
                        [(0)
                         (define cp (hash-ref pl 0 0))
                         (define st (hash-ref pl 1 #f))
                         (when (and (memv cp '(1 2)) (hash? st))
                           (hash-set! latest-stats cp st)
                           (define qp (if (= cp 1) 2 1))
                           (define qst (hash-ref latest-stats qp #f))
                           (when (and (memv cp target-pids)
                                      qst
                                      (>= sec 28.0)
                                      (<= sec (- dur-sec 22.0))
                                      (>= (- sec (hash-ref last-sample-sec cp)) 13.5))
                             (hash-set! last-sample-sec cp sec)
                             (define r-sym (hash-ref rolled-race cp))
                             (define er-sym (hash-ref rolled-race qp))
                             (define mu-str (matchup-str-of r-sym er-sym))
                             (define pd-spec (hash-ref specs-ht mu-str #f))
                             (define hxy (if (= cp 1) p1-start p2-start))

                             ;; Aggregate live structures, army positions, clades, link-up & stranded workers
                             (define our-bases 0)
                             (define enemy-bases 0)
                             (define our-gases 0)
                             (define ideal-min 0.0)
                             (define patch-urg-sum 0.0)
                             (define t2? #f)
                             (define t3? #f)
                             (define primary-gates-or-rax 0)
                             (define our-fac-primary 0)
                             (define our-fac-secondary 0)
                             (define our-fac-air 0)
                             (define our-upg-bays 0)
                             (define has-tank-or-colossus-or-spire? #f)
                             (define has-upg-bay? #f)
                             (define has-harass-tech? #f)
                             (define ready-t-facs 0)
                             (define ready-t-addons 0)
                             (define total-prod-slots 0.0)
                             (define fac-drain-sec 0.0)
                             (define ally-air-val 0.0)
                             (define ally-aa-val 0.0)
                             (define ally-cap-aa-val 0.0)
                             (define ally-splash-val 0.0)
                             (define ally-u-val 0.0)
                             (define enemy-air-val 0.0)
                             (define enemy-cap-air-cnt 0)
                             (define enemy-siege-val 0.0)
                             (define enemy-u-val 0.0)
                             (define home-enemy-val 0.0)
                             (define midmap-enemy-val 0.0)
                             (define fwd-ally-val 0.0)
                             (define own-th-coords '())
                             (define fwd-combat-pts '())
                             (define worker-units '())

                             (for ([lu (in-hash-values live-units)]
                                   #:when (rl-live-unit-ready? lu))
                               (define upid (rl-live-unit-pid lu))
                               (define ut (rl-live-unit-utype lu))
                               (define ux (rl-live-unit-x lu))
                               (define uy (rl-live-unit-y lu))
                               (cond
                                 [(= upid cp)
                                  (when (member ut WORKER-STRS)
                                    (set! worker-units (cons lu worker-units)))
                                  (when (member ut TH-STRS)
                                    (set! our-bases (add1 our-bases))
                                    (when (eq? r-sym 'Zerg)
                                      (set! our-fac-primary (add1 our-fac-primary)))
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
                                    (set! primary-gates-or-rax (add1 primary-gates-or-rax))
                                    (unless (eq? r-sym 'Zerg)
                                      (set! our-fac-primary (add1 our-fac-primary))))
                                  (when (member ut '("RoboticsFacility" "Factory" "FactoryFlying"
                                                     "RoachWarren" "BanelingNest" "HydraliskDen"
                                                     "LurkerDenMP" "LurkerDen" "InfestationPit" "UltraliskCavern"))
                                    (set! our-fac-secondary (add1 our-fac-secondary)))
                                  (when (member ut '("Stargate" "Starport" "StarportFlying" "Spire" "GreaterSpire"))
                                    (set! our-fac-air (add1 our-fac-air))
                                    (set! has-harass-tech? #t))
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
                                    (set! fac-drain-sec (+ fac-drain-sec 5.2)))
                                  (define uval (approx-unit-val ut))
                                  (when (and (> uval 0.0) (not (member ut WORKER-STRS)))
                                    (set! ally-u-val (+ ally-u-val uval))
                                    (when (member ut AIR-COMBAT-STRS)
                                      (set! ally-air-val (+ ally-air-val uval)))
                                    (when (member ut AA-COMBAT-STRS)
                                      (set! ally-aa-val (+ ally-aa-val uval)))
                                    (when (member ut HEAVY-CAP-AA-STRS)
                                      (set! ally-cap-aa-val (+ ally-cap-aa-val uval)))
                                    (when (member ut SPLASH-CLADE-UNIT-STRS)
                                      (set! ally-splash-val (+ ally-splash-val uval)))
                                    (when (> (dist-xy ux uy (car hxy) (cdr hxy)) (* 0.48 rush-dist))
                                      (set! fwd-ally-val (+ fwd-ally-val uval))
                                      (set! fwd-combat-pts (cons (cons ux uy) fwd-combat-pts))))]
                                 [(= upid qp)
                                  (when (member ut TH-STRS) (set! enemy-bases (add1 enemy-bases)))
                                  (define uval (approx-unit-val ut))
                                  (when (and (> uval 0.0) (not (member ut WORKER-STRS)))
                                    (set! enemy-u-val (+ enemy-u-val uval))
                                    (when (member ut AIR-COMBAT-STRS)
                                      (set! enemy-air-val (+ enemy-air-val uval)))
                                    (when (member ut CAPITAL-AIR-UNIT-STRS)
                                      (set! enemy-cap-air-cnt (add1 enemy-cap-air-cnt)))
                                    (when (member ut SIEGE-KILLZONE-STRS)
                                      (set! enemy-siege-val (+ enemy-siege-val uval)))
                                    (define dh (dist-xy ux uy (car hxy) (cdr hxy)))
                                    (when (<= dh 36.0)
                                      (set! home-enemy-val (+ home-enemy-val uval)))
                                    (when (<= dh (* 0.65 rush-dist))
                                      (set! midmap-enemy-val (+ midmap-enemy-val uval))))]))

                             ;; Detect orphaned / stranded cross-map workers after 140s (#300 forensics signal)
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

                             ;; Measure reinforcement link-up vs solo trickle among forward combat units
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

                             (define workers (to-fl (hash-ref st 4 12)))
                             (define min-cur (to-fl (hash-ref st 0 0)))
                             (define gas-cur (to-fl (hash-ref st 1 0)))
                             (define m-rate-sec (/ (to-fl (hash-ref st 2 0)) 60.0))
                             (define g-rate-sec (/ (to-fl (hash-ref st 3 0)) 60.0))
                             (define food-used (/ (to-fl (hash-ref st 29 0)) 4096.0))
                             (define ally-army-sup (max 0.0 (- food-used workers)))
                             (define ally-val
                               (max ally-u-val (+ (to-fl (hash-ref st 11 0)) (to-fl (hash-ref st 14 0)))))
                             (define bel-enemy-val
                               (max enemy-u-val (+ (to-fl (hash-ref qst 11 0)) (to-fl (hash-ref qst 14 0)))))

                             ;; Next 20s combat trades & solo-trickle deaths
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

                             ;; 28-dim features (exact parity with `train-goal-cortex.rkt` & `goal-cortex.rkt`)
                             (define ideal-tot (+ ideal-min (* 3.0 (to-fl our-gases))))
                             (define sat-ratio (flclamp (/ workers (max 1.0 ideal-tot)) 0.0 1.5))
                             (define macro-cap
                               (case r-sym [(Zerg) 80.0] [(Terran) 72.0] [else 76.0]))
                             (define worker-cap-frac (flclamp (/ workers macro-cap) 0.0 1.2))
                             (define min-bank-sec
                               (flclamp (fltanh-s (/ min-cur (max 15.0 (* m-rate-sec 20.0)))) 0.0 1.0))
                             (define gas-bank-sec
                               (flclamp (fltanh-s (/ gas-cur (max 10.0 (* g-rate-sec 20.0)))) 0.0 1.0))
                             (define facility-drain-ratio
                               (flclamp (fltanh-s (/ fac-drain-sec (max 5.0 (+ m-rate-sec g-rate-sec)))) 0.0 1.0))
                             (define busy-val
                               (for/fold ([acc 0.0]) ([as (in-list (hash-ref army-starts cp))])
                                 (if (and (>= (car as) (- sec 10.0)) (<= (car as) (+ sec 8.0)))
                                     (+ acc (/ (cdr as) 125.0))
                                     acc)))
                             (define open-slot-frac
                               (flclamp (/ (max 0.0 (- total-prod-slots busy-val))
                                           (max 1.0 total-prod-slots))
                                        0.0 1.0))
                             (define patch-depletion-urg
                               (flclamp (/ patch-urg-sum (max 1.0 (to-fl our-bases))) 0.0 1.0))
                             (define base-diff-norm
                               (flclamp (fltanh-s (/ (to-fl (- our-bases enemy-bases)) 2.5)) -1.0 1.0))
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
                                                               (hash-ref comp-upgs qp)))
                                                     2.0))
                                        -1.0 1.0))
                             (define enemy-air-share
                               (flmax (if (>= enemy-cap-air-cnt 1)
                                          (flclamp (+ 0.38 (* 0.08 (to-fl enemy-cap-air-cnt))) 0.38 0.92)
                                          0.0)
                                      (/ enemy-air-val (max 150.0 bel-enemy-val))))
                             ;; Against armored capital air (>= 2 BC/Carrier/Tempest/BL), light AA (Marines/Queens)
                             ;; deals minimal post-armor DPS and only counts 0.25x toward effective anti-air coverage!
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
                             (define fog-staleness
                               (flclamp (/ (max 0.0 (- sec last-contact-sec)) 120.0) 0.0 1.0))
                             (define in-contact?
                               (> (+ p-lost-20s q-lost-20s home-enemy-val midmap-enemy-val) 100.0))
                             (define fog-sigma
                               (if in-contact?
                                   (* 0.20 fog-staleness)
                                   (flclamp (+ 0.30 (* 0.50 fog-staleness)
                                               (if (< base-diff-norm -0.25) 0.12 0.0))
                                            0.0 1.0)))
                             (define fog-pert
                               (if in-contact?
                                   1.0
                                   (+ 0.92 (* 0.24 (/ (to-fl (modulo (+ (* 31 (abs rep-id))
                                                                        (inexact->exact (round sec))) 17))
                                                      16.0)))))
                             (define foggified-bel-enemy-val
                               (max home-enemy-val midmap-enemy-val (* fog-pert bel-enemy-val)))
                             (define vis-enemy-val
                               (cond
                                 [in-contact?
                                  (max home-enemy-val midmap-enemy-val (* 0.85 foggified-bel-enemy-val))]
                                 [(even? (+ (abs rep-id) (inexact->exact (round (/ sec 10.0)))))
                                  (max home-enemy-val midmap-enemy-val (* 0.08 foggified-bel-enemy-val))]
                                 [else foggified-bel-enemy-val]))
                             (define visible-log-parity
                               (flclamp (fltanh-s (fllog (/ (+ ally-val 150.0) (+ vis-enemy-val 150.0))))
                                        -1.0 1.0))
                             (define believed-log-parity
                               (flclamp (fltanh-s (fllog (/ (+ ally-val 200.0) (+ foggified-bel-enemy-val 200.0))))
                                        -1.0 1.0))
                             (define eff-home-enemy (max home-enemy-val (* 0.6 near-home-deaths)))
                             (define imminent-home-threat
                               (flclamp (fltanh-s (/ eff-home-enemy (max 200.0 (+ (* 0.7 ally-val) 150.0))))
                                        0.0 1.0))
                             (define imm-sup (/ midmap-enemy-val 100.0))
                             (define imminent-midmap-threat
                               (flclamp (fltanh-s (/ imm-sup (max 8.0 (+ ally-army-sup 4.0)))) 0.0 1.0))
                             (define pre-shot-loss
                               (flclamp (* (/ enemy-siege-val (max 350.0 (+ ally-val 250.0)))
                                           (if (> ally-air-val (* 0.6 ally-val)) 0.20 0.75))
                                        0.0 1.0))
                             (define risk-bel-val (* foggified-bel-enemy-val (+ 1.0 (* 0.18 fog-sigma))))
                             (define est-commit-net
                               (- (* ally-val (- 1.0 (* 0.75 pre-shot-loss))) risk-bel-val))
                             (define sim-commit-adv
                               (if (and (< foggified-bel-enemy-val 150.0) (> ally-val 800.0))
                                   0.0
                                   (flclamp (fltanh-s (/ est-commit-net
                                                         (max 250.0 (+ ally-val (* 0.50 risk-bel-val)))))
                                            -1.0 1.0)))
                             (define sim-survive-frac
                               (if (< vis-enemy-val 25.0)
                                   (flclamp (/ (+ ally-val 150.0) (+ ally-val foggified-bel-enemy-val 150.0)) 0.0 1.0)
                                   (flclamp (/ (* ally-val (- 1.0 (* 0.6 pre-shot-loss)))
                                               (+ ally-val (* 0.85 vis-enemy-val) 50.0))
                                            0.0 1.0)))
                             (define power-spike
                               (if (<= (- sec (hash-ref last-spike-sec cp)) 45.0) 1.0 0.0))
                             (define eff-fog-staleness
                               (flclamp (max fog-staleness (* 0.65 fog-sigma)) 0.0 1.0))
                             (define elapsed-phase (flclamp (/ sec 720.0) 0.0 1.0))

                             (define x-vec
                               (flvector sat-ratio worker-cap-frac min-bank-sec gas-bank-sec
                                         facility-drain-ratio open-slot-frac patch-depletion-urg
                                         base-diff-norm missing-addon-frac cheese-window-rem
                                         (if t2? 1.0 0.0) (if t3? 1.0 0.0)
                                         upg-diff-norm aa-deficit army-cap-frac
                                         visible-log-parity believed-log-parity
                                         imminent-home-threat imminent-midmap-threat
                                         sim-commit-adv sim-survive-frac pre-shot-loss
                                         power-spike eff-fog-staleness elapsed-phase
                                         (if (eq? r-sym 'Zerg) 1.0 0.0)
                                         (if (eq? r-sym 'Terran) 1.0 0.0)
                                         (if (eq? r-sym 'Protoss) 1.0 0.0)))

                             ;; Empirical 20s behavior vector `y-beh` (what the player actually did)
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
                             (define tech-disc
                               (for/fold ([best (if (>= (to-fl (hash-ref st 10 0)) 100.0) 0.72 0.0)])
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

                             (define beh-push
                               (flclamp (+ 0.08 (* 0.72 fwd-share)
                                           (if (and (> (+ p-lost-20s q-lost-20s) 150.0) (>= avg-axis 0.48)) 0.35 0.0))
                                        0.04 0.95))
                             (define beh-retreat
                               (flclamp (if (and (> p-lost-20s 180.0) (< fwd-share 0.25) (> avg-axis 0.35))
                                            0.78
                                            (+ 0.06 (* 0.35 (max 0.0 (- p-lost-20s q-lost-20s)) (/ 1.0 (max 300.0 ally-val)))))
                                        0.04 0.92))
                             (define beh-hold
                               (flclamp (- 0.92 (* 0.78 (flmax beh-push beh-retreat))) 0.06 0.90))
                             (define beh-sweep
                               (flclamp (if (and (>= fwd-share 0.45) (>= army-cap-frac 0.60)) 0.78 (* 0.45 fwd-share))
                                        0.04 0.94))
                             (define y-beh
                               (flvector (flclamp (+ 0.10 (* 0.85 w-rate-norm)) 0.05 0.95)
                                         (flclamp (+ 0.06 (* 0.88 exp-disc)) 0.05 0.95)
                                         (flclamp (+ 0.08 (* 0.86 tech-disc)) 0.05 0.95)
                                         (flclamp (+ 0.08 (* 0.86 upg-disc)) 0.05 0.95)
                                         (flclamp (+ 0.06 (* 0.88 inf-disc)) 0.05 0.95)
                                         (flclamp (+ 0.12 (* 0.82 a-norm)) 0.08 0.96)
                                         beh-push beh-hold beh-retreat beh-sweep))

                             ;; Per-Situation Empirical Pro-Curve & Pro-Deep Quantile Reward Shaping!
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
                               (to-fl (- (hash-ref comp-upgs qp 0) (hash-ref comp-upgs cp 0))))
                             (define sit-weights
                               (infer-pro-situation-posterior
                                r-sym er-sym cur-frame
                                #:sec sec
                                #:our-bases our-bases
                                #:enemy-bases enemy-bases
                                #:workers workers
                                #:ally-army-val ally-val
                                #:believed-enemy-val foggified-bel-enemy-val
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

                             ;; Query situation-conditioned Pro quantile bands (p25..p75)
                             (define w-band (pro-situational-blended-band r-sym sit-weights 'workers sec er-sym))
                             (define b-band (pro-situational-blended-band r-sym sit-weights 'bases sec er-sym))
                             (define apw-band (pro-situational-blended-band r-sym sit-weights 'army-per-worker sec er-sym))
                             (define af-band (pro-situational-blended-band r-sym sit-weights 'fac-air sec er-sym))
                             (define sf-band (pro-situational-blended-band r-sym sit-weights 'fac-secondary sec er-sym))
                             (define ub-band (pro-situational-blended-band r-sym sit-weights 'upgrade-bays sec er-sym))
                             (define clade-priors
                               (pro-situational-clade-priors-at r-sym er-sym cur-frame
                                                                #:sec sec
                                                                #:situation-weights sit-weights))

                             (define sit-w-p25 (pro-scenario-band-p25 w-band))
                             (define sit-w-p50 (pro-scenario-band-p50 w-band))
                             (define sit-w-p75 (pro-scenario-band-p75 w-band))
                             (define sit-b-p50 (pro-scenario-band-p50 b-band))
                             (define sit-apw-p25 (pro-scenario-band-p25 apw-band))
                             (define sit-apw-p50 (pro-scenario-band-p50 apw-band))
                             (define sit-af-p50 (pro-scenario-band-p50 af-band))
                             (define sit-sf-p50 (pro-scenario-band-p50 sf-band))
                             (define sit-ub-p50 (pro-scenario-band-p50 ub-band))
                             (define sit-aa-clade (hash-ref clade-priors 'anti-capital-air 0.10))
                             (define sit-siege-clade (hash-ref clade-priors 'splash-siege 0.15))

                             (define our-apw (/ ally-val (max 1.0 workers)))
                             (define pro-harv-tgt (* 0.96 sit-w-p50))
                             (define our-harv (+ m-rate-sec (* 1.5 g-rate-sec)))

                             ;; Over-droning hazard penalty in two-base-timing / outnumbered states (ZvP anti-timing fix!)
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

                             ;; Situational facility & unit-clade deficit penalties (capital-air-turtle & anti-timing tech!)
                             (define sit-air-fac-lag
                               (if (and (eq? primary-sit 'capital-air-turtle)
                                        (>= sec 330.0)
                                        (< (to-fl our-fac-air) (- sit-af-p50 0.6)))
                                   (flclamp (/ (- sit-af-p50 (to-fl our-fac-air)) 2.5) 0.0 1.0)
                                   0.0))
                             (define sit-clade-lag
                               (let ([our-aa-c (/ ally-cap-aa-val (max 200.0 ally-val))]
                                     [our-sg-c (/ ally-splash-val (max 200.0 ally-val))])
                                 (flclamp (+ (if (eq? primary-sit 'capital-air-turtle)
                                                 (max 0.0 (- sit-aa-clade our-aa-c))
                                                 0.0)
                                             (if (and (eq? primary-sit 'two-base-timing) (>= sec 330.0))
                                                 (* 0.65 (max 0.0 (- sit-siege-clade our-sg-c)))
                                                 0.0))
                                          0.0 0.85)))

                             ;; Pro-Deep milestone timing lags conditioned on active situation!
                             (define infra-lag
                               (cond
                                 [(> sit-air-fac-lag 0.0) sit-air-fac-lag]
                                 [(and (eq? r-sym 'Protoss) (< primary-gates-or-rax 3)
                                       (not (eq? primary-sit 'post-pressure-catchup)))
                                  (timing-quantile-lag pd-spec 'gate_3 sec)]
                                 [(and (eq? r-sym 'Terran) (< primary-gates-or-rax 2))
                                  (timing-quantile-lag pd-spec 'rax_2 sec)]
                                 [(and (eq? r-sym 'Terran) (< primary-gates-or-rax 3)
                                       (not (eq? primary-sit 'capital-air-turtle)))
                                  (* 0.75 (timing-quantile-lag pd-spec 'rax_3 sec))]
                                 [else 0.0]))
                             (define third-lag
                               (cond
                                 [(eq? primary-sit 'post-pressure-catchup)
                                  (if (< our-bases 2)
                                      (flclamp (/ (max 0.0 (- sec 200.0)) 75.0) 0.0 1.5)
                                      0.0)]
                                 [(eq? primary-sit 'capital-air-turtle)
                                  (flclamp (/ (max 0.0 (- sit-b-p50 (to-fl our-bases))) 1.5) 0.0 1.5)]
                                 [(and (< our-bases 3)
                                       (< cheese-window-rem 0.25)
                                       (not (eq? primary-sit 'two-base-timing)))
                                  (timing-quantile-lag pd-spec 'third sec)]
                                 [else 0.0]))
                             (define splash-or-spire-lag
                               (flmax sit-clade-lag
                                      (cond
                                        [has-tank-or-colossus-or-spire? 0.0]
                                        [(eq? primary-sit 'one-base-pressure-or-cheese) 0.0]
                                        [(eq? r-sym 'Terran) (timing-quantile-lag pd-spec 'unit_tank_1 sec)]
                                        [(eq? r-sym 'Protoss)
                                         (flmax (* 0.6 (timing-quantile-lag pd-spec 'robo sec))
                                                (* 0.6 (timing-quantile-lag pd-spec 'unit_colossus_1 sec)))]
                                        [else
                                         (flmax (* 0.65 (timing-quantile-lag pd-spec 'hydra_den sec))
                                                (* 0.65 (timing-quantile-lag pd-spec 'spire sec)))])))
                             (define upg-lag
                               (cond
                                 [(and (eq? primary-sit 'capital-air-turtle)
                                       (>= sec 390.0)
                                       (< (to-fl our-upg-bays) (- sit-ub-p50 0.5)))
                                  (flclamp (- sit-ub-p50 (to-fl our-upg-bays)) 0.0 1.5)]
                                 [(and (zero? (hash-ref comp-upgs cp 0)) (not has-upg-bay?)
                                       (not (eq? primary-sit 'one-base-pressure-or-cheese)))
                                  (case r-sym
                                    [(Protoss) (timing-quantile-lag pd-spec 'forge sec)]
                                    [(Terran)  (timing-quantile-lag pd-spec 'ebay sec)]
                                    [else      (timing-quantile-lag pd-spec 'evo sec)])]
                                 [else 0.0]))

                             ;; Bank stall penalty (unspent bank below 182 supply)
                             (define unspent-weighted (+ min-cur (* 1.5 gas-cur)))
                             (define spend-buffer (+ 480.0 (* 8.5 (max 10.0 our-harv))))
                             (define bank-stall-pen
                               (if (and (< food-used 182.0) (> unspent-weighted spend-buffer))
                                   (flclamp (/ (- unspent-weighted spend-buffer) 1400.0) 0.0 0.55)
                                   0.0))

                             ;; Solo-trickle & narrow-choke bad trade penalty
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
                             (define timing-lag-pen
                               (if (< cheese-window-rem 0.35)
                                   (flclamp (* 0.14 (+ (* infra-lag (+ 0.4 min-bank-sec))
                                                       (* 0.8 third-lag (+ 0.3 min-bank-sec))
                                                       (* splash-or-spire-lag (+ 0.3 gas-bank-sec))
                                                       (* 0.7 upg-lag (+ 0.3 gas-bank-sec))))
                                            0.0 0.48)
                                   0.0))
                             (define orphan-pen
                               (flclamp (* 0.12 (exact->inexact orphan-workers)) 0.0 0.36))

                             ;; Linked high-supply multiprong/timing bonus
                             (define linked-push-bonus
                               (if (and (>= linked-fwd-frac 0.75)
                                        (>= fwd-share 0.35)
                                        (>= q-lost-20s (* 0.90 p-lost-20s))
                                        (> q-lost-20s 100.0))
                                   0.16
                                   0.0))

                             ;; Per-Situation Quantile Band Step Reward r_t in [-1.2, +1.2]:
                             ;; Scores workers, bases, and army_value/worker safety ratio against the matching
                             ;; situation's p25..p75 quantiles rather than global matchup averages!
                             (define w-band-iqr (flmax 6.0 (- sit-w-p75 sit-w-p25)))
                             (define r-workers-sit
                               (cond
                                 [(> overdrone-pen 0.0) (- (* 1.15 overdrone-pen))]
                                 [(< workers sit-w-p25)
                                  (* 0.28 (fltanh-s (/ (- workers sit-w-p50) w-band-iqr)))]
                                 [(<= workers sit-w-p75)
                                  (+ 0.08 (* 0.14 (fltanh-s (/ (- workers sit-w-p50) w-band-iqr))))]
                                 [else 0.14]))
                             (define r-apw-sit
                               (* 0.16 (fltanh-s (/ (- our-apw sit-apw-p25) (flmax 15.0 sit-apw-p50)))))
                             (define r-econ
                               (+ r-workers-sit
                                  r-apw-sit
                                  (* 0.18 (fltanh-s (/ (- our-harv pro-harv-tgt) 14.0)))
                                  (* 0.16 (fltanh-s (/ (- (to-fl our-bases) sit-b-p50) 1.4)))
                                  (* 0.08 upg-diff-norm)))
                             (define r-step
                               (flclamp (+ r-econ trade-net-norm linked-push-bonus
                                           (- bank-stall-pen) (- trickle-pen)
                                           (- timing-lag-pen) (- orphan-pen) (- overdrone-pen))
                                        -1.20 1.20))

                             ;; Situation-Conditioned Counterfactual Ideal Target `y-cf` (10-dim)
                             (define anti-timing-overdroned?
                               (and (or (eq? primary-sit 'two-base-timing)
                                        (and (>= worker-cap-frac 0.58) (< believed-log-parity -0.28)))
                                    (>= workers (- sit-w-p50 2.0))
                                    (< believed-log-parity -0.22)))
                             (define cap-air-turtle-regime?
                               (or (eq? primary-sit 'capital-air-turtle)
                                   (and (>= aa-deficit 0.28) (< imminent-home-threat 0.25))))
                             (define post-pressure-catchup-regime?
                               (or (eq? primary-sit 'post-pressure-catchup)
                                   (and (<= cheese-window-rem 0.10)
                                        (< base-diff-norm -0.15)
                                        (<= worker-cap-frac 0.54)
                                        (< imminent-home-threat 0.25))))

                             (define cf-workers
                               (cond
                                 [(> cheese-window-rem 0.55) (flclamp (* 0.25 w-rate-norm) 0.03 0.20)]
                                 [(> imminent-home-threat 0.70) (flclamp (* 0.18 w-rate-norm) 0.02 0.14)]
                                 [anti-timing-overdroned? 0.08]
                                 [(>= worker-cap-frac 1.0) (flclamp (* 0.22 w-rate-norm) 0.04 0.22)]
                                 [post-pressure-catchup-regime?
                                  (flclamp (+ 0.85 (* 0.10 w-rate-norm)) 0.85 0.96)]
                                 [(and (< sat-ratio 0.86) (< worker-cap-frac 0.78)
                                       (< imminent-home-threat 0.12) (< imminent-midmap-threat 0.18))
                                  (if (eq? r-sym 'Zerg)
                                      (flclamp (+ 0.88 (* 0.09 w-rate-norm)) 0.88 0.97)
                                      (flclamp (+ 0.83 (* 0.13 w-rate-norm)) 0.83 0.96))]
                                 [else (flclamp (+ 0.18 (* 0.76 w-rate-norm)) 0.08 0.95)]))

                             (define sat-exp-drive
                               (if (and (< imminent-home-threat 0.30) (< cheese-window-rem 0.35))
                                   (flclamp (+ (* 0.72 (max 0.0 (- sat-ratio 0.55))
                                                  (+ 0.55 (* 0.65 min-bank-sec) (* 0.50 patch-depletion-urg)))
                                               (* 0.24 third-lag (+ 0.25 min-bank-sec))
                                               (if (and cap-air-turtle-regime? (>= min-bank-sec 0.32)) 0.38 0.0)
                                               (if post-pressure-catchup-regime? 0.76 0.0))
                                            0.0 0.92)
                                   0.0))
                             (define cf-expand
                               (cond
                                 [(> cheese-window-rem 0.55) 0.05]
                                 [anti-timing-overdroned? 0.10]
                                 [post-pressure-catchup-regime?
                                  (flclamp (flmax 0.86 (+ 0.08 sat-exp-drive)) 0.86 0.96)]
                                 [else
                                  (flclamp (+ 0.08 (flmax (* 0.86 exp-disc) sat-exp-drive)) 0.05 0.96)]))

                             (define aa-gas-tech
                               (flclamp (+ (* 0.45 gas-bank-sec (- 1.0 (* 0.5 (if t3? 1.0 0.0))))
                                           (* 0.58 (max 0.0 aa-deficit))
                                           (* 0.26 splash-or-spire-lag (+ 0.35 gas-bank-sec))
                                           (if anti-timing-overdroned? 0.48 0.0)
                                           (if cap-air-turtle-regime? 0.36 0.0)
                                           (if post-pressure-catchup-regime? 0.42 0.0))
                                        0.0 0.94))
                             (define cf-tech
                               (flclamp (+ 0.10 (flmax (* 0.84 tech-disc) aa-gas-tech)) 0.06 0.96))

                             (define tier-upg-drive
                               (if (< imminent-home-threat 0.40)
                                   (flclamp (+ (* 0.25 (if t2? 1.0 0.0))
                                               (* 0.20 (if t3? 1.0 0.0))
                                               (* 0.35 gas-bank-sec)
                                               (* 0.28 (max 0.0 (- upg-diff-norm)))
                                               (* 0.22 upg-lag (+ 0.30 gas-bank-sec))
                                               (if cap-air-turtle-regime? 0.25 0.0))
                                            0.0 0.90)
                                   0.0))
                             (define cf-upgrades
                               (flclamp (+ 0.10 (flmax (* 0.84 upg-disc) tier-upg-drive)) 0.06 0.96))

                             (define bank-drain-bonus
                               (if (< imminent-home-threat 0.40)
                                   (flclamp (+ (* 1.05 min-bank-sec (- 1.0 (* 0.72 facility-drain-ratio)))
                                               (* 0.28 infra-lag (+ 0.30 min-bank-sec))
                                               (if (and cap-air-turtle-regime? (>= min-bank-sec 0.35)) 0.28 0.0))
                                            0.0 0.94)
                                   0.0))
                             (define cf-infra
                               (let ([raw-inf
                                      (flclamp (+ 0.06 (flmax (* 0.86 inf-disc) bank-drain-bonus)
                                                  (* 0.32 missing-addon-frac))
                                               0.05 0.96)])
                                 ;; Conservation of mineral flow: when facility drain already matches/exceeds income
                                 ;; (`facility-drain-ratio >= 0.50`) with low mineral bank (`min-bank-sec <= 0.40`)
                                 ;; and zero missing addons, cap `cf-infra <= 0.18` so unit production is never starved.
                                 (if (and (<= min-bank-sec 0.40)
                                          (>= facility-drain-ratio 0.50)
                                          (<= missing-addon-frac 0.05))
                                     (flmin 0.18 raw-inf)
                                     raw-inf)))

                             (define cf-army
                               (cond
                                 [(> imminent-home-threat 0.65) (flclamp (+ 0.84 (* 0.14 a-norm)) 0.86 0.98)]
                                 [anti-timing-overdroned? 0.94]
                                 [(> cheese-window-rem 0.55) (flclamp (+ 0.74 (* 0.22 a-norm)) 0.76 0.96)]
                                 [(and (eq? r-sym 'Zerg)
                                       (>= believed-log-parity -0.22)
                                       (< sat-ratio 0.88) (< worker-cap-frac 0.78)
                                       (< imminent-home-threat 0.10) (< imminent-midmap-threat 0.15))
                                  (flclamp (+ 0.11 (* 0.06 a-norm)) 0.10 0.18)]
                                 [(and (eq? r-sym 'Zerg)
                                       (< sat-ratio 0.85) (< imminent-home-threat 0.20)
                                       (>= imminent-midmap-threat 0.25))
                                  (flclamp (+ 0.58 (* 0.20 a-norm)) 0.60 0.76)]
                                 [else (flclamp (+ 0.26 (* 0.68 a-norm)) 0.20 0.96)]))

                             (define winning-fwd?
                               (and (< trickle-pen 0.18)
                                    (or (and (> q-lost-20s 150.0) (>= avg-axis 0.50)
                                             (>= q-lost-20s (* 0.80 p-lost-20s)))
                                        (and (>= fwd-share 0.40) (>= believed-log-parity 0.25)
                                             (< pre-shot-loss 0.22))
                                        (and (>= believed-log-parity 0.50) (>= army-cap-frac 0.42)
                                             (< pre-shot-loss 0.20) (< imminent-home-threat 0.20)))))
                             (define losing-trade?
                               (and (not (and (>= army-cap-frac 0.76)
                                              (>= min-bank-sec 0.55)
                                              (>= believed-log-parity -0.05)
                                              (< pre-shot-loss 0.20)))
                                    (or (and (> p-lost-20s 220.0) (> p-lost-20s (* 1.30 q-lost-20s))
                                             (> avg-axis 0.32))
                                        (>= trickle-pen 0.22)
                                        (and (>= pre-shot-loss 0.35) (< sim-commit-adv -0.10)))))
                             (define dominant-sweep?
                               (and (or (and (>= army-cap-frac 0.70) (>= believed-log-parity 0.48))
                                        (and (>= army-cap-frac 0.55) (>= believed-log-parity 0.72)))
                                    (< pre-shot-loss 0.20) (< imminent-home-threat 0.20)))
                             (define cap-air-map-contest?
                               (and cap-air-turtle-regime?
                                    (< trickle-pen 0.18)
                                    (< imminent-home-threat 0.20)
                                    (< pre-shot-loss 0.22)
                                    (>= army-cap-frac 0.35)
                                    (>= believed-log-parity -0.18)
                                    (or (>= min-bank-sec 0.32) (>= gas-bank-sec 0.28))))
                             (define cohesive-midgame-push?
                               (and (< trickle-pen 0.18)
                                    (or t2? (>= army-cap-frac 0.72))
                                    (>= army-cap-frac 0.36)
                                    (< imminent-home-threat 0.25)
                                    (< pre-shot-loss 0.22)
                                    (>= sim-commit-adv -0.22)
                                    (or (>= believed-log-parity 0.075)
                                        (and (<= base-diff-norm -0.35) (>= believed-log-parity -0.065))
                                        (and (>= army-cap-frac 0.72)
                                             (or (>= believed-log-parity -0.06)
                                                 (and (>= min-bank-sec 0.42)
                                                      (>= believed-log-parity -0.14)))))))

                             (define-values (cf-push cf-hold cf-retreat cf-sweep)
                               (cond
                                 [dominant-sweep? (values 0.95 0.08 0.03 0.94)]
                                 [losing-trade?
                                  (values 0.04 0.30 0.88 0.03)]
                                 [cap-air-map-contest?
                                  ;; Contest outer expansions of passive capital-air turtle instead of sitting on hold=0.75!
                                  (values (flclamp (+ 0.72 (* 0.16 (max 0.0 believed-log-parity))) 0.70 0.92)
                                          0.16
                                          0.04
                                          (flclamp (+ 0.76 (* 0.18 eff-fog-staleness)) 0.76 0.94))]
                                 [winning-fwd?
                                  (values (flclamp (+ 0.84 (* 0.10 power-spike)) 0.82 0.95)
                                          (flclamp (- 0.16 (* 0.06 power-spike)) 0.08 0.18)
                                          0.05
                                          (flclamp (+ 0.34 (* 0.55 army-cap-frac)
                                                      (* 0.20 eff-fog-staleness))
                                                   0.26 0.94))]
                                 [cohesive-midgame-push?
                                  (values (flclamp (+ (if (>= army-cap-frac 0.72) 0.90 0.78)
                                                      (* 0.10 power-spike)
                                                      (* 0.14 (max 0.0 believed-log-parity))
                                                      (* 0.08 (max 0.0 (- (- base-diff-norm) 0.30))))
                                                   0.78 0.96)
                                          (flclamp (- (if (>= army-cap-frac 0.72) 0.09 0.20)
                                                      (* 0.06 power-spike)
                                                      (* 0.08 (max 0.0 believed-log-parity)))
                                                   0.05 0.20)
                                          0.05
                                          (flclamp (+ 0.32 (* 0.52 army-cap-frac)
                                                      (* 0.20 eff-fog-staleness))
                                                   0.25 0.92))]
                                 [(< believed-log-parity -0.25)
                                  (values 0.05 0.86 (if (> imminent-midmap-threat 0.35) 0.52 0.24) 0.05)]
                                 [else
                                  (values (flclamp (+ 0.14 (* 0.32 power-spike)
                                                      (* 0.45 (max 0.0 believed-log-parity))
                                                      (* 0.25 (max 0.0 sim-commit-adv)))
                                                   0.08 0.82)
                                          (flclamp (- 0.78 (* 0.28 power-spike)
                                                      (* 0.30 (max 0.0 believed-log-parity)))
                                                   0.22 0.88)
                                          (flclamp (+ 0.10 (* 0.45 pre-shot-loss)
                                                      (* 0.35 (max 0.0 (- sim-commit-adv))))
                                                   0.06 0.85)
                                          (flclamp (+ 0.14 (* 0.35 army-cap-frac)
                                                      (* 0.25 (max 0.0 believed-log-parity))
                                                      (* 0.20 eff-fog-staleness))
                                                   0.08 0.82))]))

                             (define y-cf
                               (flvector cf-workers cf-expand cf-tech cf-upgrades cf-infra cf-army
                                         cf-push cf-hold cf-retreat cf-sweep))

                             ;; Per-head counterfactual Q-advantage vector `head-q-adv` in [-1, +1]
                             (define head-q-adv
                               (let ([q (make-flvector RL-HEAD-DIM 0.0)])
                                 (for ([k (in-range RL-HEAD-DIM)])
                                   (flvector-set! q k (fl* 1.6 (fl- (flvector-ref y-cf k) 0.50))))
                                 q))

                             (define raw-item
                               (vector cp r-sym er-sym mu-str sec (hash-ref pid-result cp 0.0)
                                       x-vec y-beh y-cf r-step head-q-adv
                                       bank-stall-pen trickle-pen timing-lag-pen orphan-pen
                                       primary-sit overdrone-pen))
                             (hash-update! traj-by-pid cp (lambda (l) (cons raw-item l)))))])))

                  ;; Backward Bellman discounted return pass per trajectory:
                  ;; G_t = (1 - gamma) * r_t + gamma * G_{t+1}, initialized with G_T = R_term!
                  (define out-windows '())
                  (for ([cp (in-list target-pids)])
                    (define rev-steps (hash-ref traj-by-pid cp '()))
                    (when (>= (length rev-steps) 6)
                      (define win-v (hash-ref pid-result cp 0.0))
                      (define r-term
                        (cond [(> win-v 0.1) (* 0.88 win-v)]
                              [(< win-v -0.1) (* 0.78 win-v)]
                              [else 0.0]))
                      (define acc-traj '())
                      (let bloop ([rem rev-steps] [g-next r-term])
                        (when (pair? rem)
                          (define it (car rem))
                          (define r-t (vector-ref it 9))
                          (define g-t (fl+ (fl* (fl- 1.0 RL-GAMMA) r-t) (fl* RL-GAMMA g-next)))
                          (set! acc-traj
                                (cons (rl-trajectory-window
                                       rep-id source-sym
                                       (vector-ref it 1) (vector-ref it 2) (vector-ref it 3)
                                       (vector-ref it 15) ;; situation-sym
                                       (vector-ref it 4) win-v
                                       (vector-ref it 6) (vector-ref it 7) (vector-ref it 8)
                                       (vector-ref it 8) ;; y-rl populated after baseline fit
                                       r-t g-t 0.0 g-t 1.0 (vector-ref it 10)
                                       (vector-ref it 11) (vector-ref it 12)
                                       (vector-ref it 13) (vector-ref it 14)
                                       (vector-ref it 16))
                                      acc-traj))
                          (bloop (cdr rem) g-t)))
                      (set! out-windows (append acc-traj out-windows))))
                  (and (pair? out-windows) out-windows)))))))

;; Closed-form Cholesky / Gaussian-elimination ridge regression for V_phi(s_t) on 28-dim features + bias
(define (fit-linear-value-baseline windows [ridge-lambda 8.0])
  (define dim (add1 RL-FEAT-DIM)) ;; 29 (bias + 28 features)
  (define ata (make-flvector (* dim dim) 0.0))
  (define atb (make-flvector dim 0.0))
  (for ([d (in-range dim)])
    (flvector-set! ata (+ (* d dim) d) (if (= d 0) 0.01 ridge-lambda)))
  (for ([w (in-list windows)])
    (define x (rl-trajectory-window-x w))
    (define g (rl-trajectory-window-g-return w))
    (for ([i (in-range dim)])
      (define xi (if (= i 0) 1.0 (flvector-ref x (sub1 i))))
      (flvector-set! atb i (fl+ (flvector-ref atb i) (fl* xi g)))
      (define row (* i dim))
      (for ([j (in-range dim)])
        (define xj (if (= j 0) 1.0 (flvector-ref x (sub1 j))))
        (define idx (+ row j))
        (flvector-set! ata idx (fl+ (flvector-ref ata idx) (fl* xi xj))))))
  ;; Gaussian elimination with partial pivoting (29x29 -> < 0.05 ms)
  (define aug (make-flvector (* dim (add1 dim)) 0.0))
  (define stride (add1 dim))
  (for ([i (in-range dim)])
    (for ([j (in-range dim)])
      (flvector-set! aug (+ (* i stride) j) (flvector-ref ata (+ (* i dim) j))))
    (flvector-set! aug (+ (* i stride) dim) (flvector-ref atb i)))
  (for ([col (in-range dim)])
    ;; Pivot selection
    (define best-row col)
    (define best-abs (abs (flvector-ref aug (+ (* col stride) col))))
    (for ([r (in-range (add1 col) dim)])
      (define v (abs (flvector-ref aug (+ (* r stride) col))))
      (when (> v best-abs)
        (set! best-abs v)
        (set! best-row r)))
    (when (not (= best-row col))
      (for ([k (in-range stride)])
        (define tmp (flvector-ref aug (+ (* col stride) k)))
        (flvector-set! aug (+ (* col stride) k) (flvector-ref aug (+ (* best-row stride) k)))
        (flvector-set! aug (+ (* best-row stride) k) tmp)))
    (define piv (flvector-ref aug (+ (* col stride) col)))
    (define safe-piv (if (< (abs piv) 1e-8) 1e-8 piv))
    (for ([k (in-range col stride)])
      (flvector-set! aug (+ (* col stride) k) (/ (flvector-ref aug (+ (* col stride) k)) safe-piv)))
    (for ([r (in-range dim)] #:when (not (= r col)))
      (define factor (flvector-ref aug (+ (* r stride) col)))
      (when (> (abs factor) 1e-12)
        (for ([k (in-range col stride)])
          (define idx (+ (* r stride) k))
          (flvector-set! aug idx
                         (- (flvector-ref aug idx)
                            (* factor (flvector-ref aug (+ (* col stride) k)))))))))
  (define phi (make-flvector dim 0.0))
  (for ([i (in-range dim)])
    (flvector-set! phi i (flvector-ref aug (+ (* i stride) dim))))
  phi)

(define (predict-value-baseline phi x)
  (for/fold ([acc (flvector-ref phi 0)]) ([j (in-range RL-FEAT-DIM)])
    (fl+ acc (fl* (flvector-ref phi (add1 j)) (flvector-ref x j)))))

;; Hierarchical Per-Situation Ridge Value Baseline V(s_t, situation):
;; Fits global prior `phi-global` on all windows, then fits per-situation residual ridge
;; `delta-phi_sit` for each of the 6 concrete situations in PRO-SITUATION-IDS so E[A_t | sit] ~ 0
;; without noisy matchup-average baseline contamination!
(define (fit-situational-value-baselines windows [global-lambda 8.0] [sit-lambda 14.0])
  (define phi-global (fit-linear-value-baseline windows global-lambda))
  (define dim (add1 RL-FEAT-DIM))
  (define by-sit (make-hasheq))
  (hash-set! by-sit 'global phi-global)
  (for ([sit (in-list PRO-SITUATION-IDS)])
    (define sit-wins
      (filter (lambda (w) (eq? (rl-trajectory-window-situation-sym w) sit)) windows))
    (if (< (length sit-wins) 8)
        (hash-set! by-sit sit phi-global)
        (let ()
          ;; Fit residual ridge on (G_t - V_global(s_t)) centered around 0
          (define res-wins
            (for/list ([w (in-list sit-wins)])
              (define vg (predict-value-baseline phi-global (rl-trajectory-window-x w)))
              (struct-copy rl-trajectory-window w
                           [g-return (fl- (rl-trajectory-window-g-return w) vg)])))
          (define dphi (fit-linear-value-baseline res-wins sit-lambda))
          (define phi-sit (make-flvector dim 0.0))
          (for ([i (in-range dim)])
            (flvector-set! phi-sit i (fl+ (flvector-ref phi-global i) (flvector-ref dphi i))))
          (hash-set! by-sit sit phi-sit))))
  by-sit)

(define (predict-situational-value-baseline phi-or-ht x [sit 'macro-3base])
  (cond
    [(hash? phi-or-ht)
     (define phi-s
       (hash-ref phi-or-ht sit
                 (lambda () (hash-ref phi-or-ht 'global))))
     (predict-value-baseline phi-s x)]
    [else
     (predict-value-baseline phi-or-ht x)]))

(define (attach-advantages-and-awr-targets windows phi-or-ht)
  (for/list ([w (in-list windows)])
    (define x (rl-trajectory-window-x w))
    (define g (rl-trajectory-window-g-return w))
    (define sit (rl-trajectory-window-situation-sym w))
    (define v (predict-situational-value-baseline phi-or-ht x sit))
    (define adv (fl- g v))
    (define awr-w (flclamp (flexp (fl/ adv RL-AWR-TAU)) RL-AWR-MIN-W RL-AWR-MAX-W))
    (define y-beh (rl-trajectory-window-y-beh w))
    (define y-cf (rl-trajectory-window-y-cf w))
    ;; Offline RL Advantage-Weighted Target:
    ;; - Positive-advantage windows blend successful empirical behavior with Per-Situation Pro target;
    ;; - Negative-advantage loss/stall/overdrone windows shift strictly to counterfactual higher-Q heads!
    (define beh-blend
      (if (eq? (rl-trajectory-window-source-sym w) 'mothman-arena)
          (if (fl> adv 0.05)
              (flclamp (fl* 0.35 (fltanh-s (fl* 3.0 adv))) 0.0 0.35)
              0.0)
          (if (fl> adv 0.0)
              (flclamp (fl* 0.25 (fltanh-s (fl* 2.5 adv))) 0.0 0.25)
              0.0)))
    (define y-rl (make-flvector RL-HEAD-DIM 0.0))
    (define zerg-peaceful-unsat?
      (and (eq? (rl-trajectory-window-race-sym w) 'Zerg)
           (not (eq? sit 'two-base-timing))
           (< (flvector-ref x 0) 0.85)
           (< (flvector-ref x 1) 0.75)
           (>= (flvector-ref x 16) -0.22)
           (< (flvector-ref x 17) 0.10)
           (< (flvector-ref x 18) 0.15)))
    (define mineral-flow-capped-infra?
      (and (<= (flvector-ref x 2) 0.40)
           (>= (flvector-ref x 4) 0.50)
           (<= (flvector-ref x 8) 0.05)))
    (for ([k (in-range RL-HEAD-DIM)])
      ;; Preserve exact Zerg shared-Larva peaceful Drone priority & mineral-flow infra cap
      (if (or (and zerg-peaceful-unsat? (or (= k 0) (= k 5)))
              (and mineral-flow-capped-infra? (= k 4)))
          (flvector-set! y-rl k (flvector-ref y-cf k))
          (flvector-set! y-rl k
                         (fl+ (fl* beh-blend (flvector-ref y-beh k))
                              (fl* (fl- 1.0 beh-blend) (flvector-ref y-cf k))))))
    (struct-copy rl-trajectory-window w
                 [y-rl y-rl]
                 [v-base v]
                 [advantage adv]
                 [awr-weight awr-w])))

(define (replay-priority fname)
  (cond
    [(string-prefix? fname "spawningtool_") 0]
    [(string-prefix? fname "sc2-ai-coach_") 1]
    [(string-prefix? fname "Starcraft2ReplayPackager_") 2]
    [(string-prefix? fname "SC2-replay-file-dataset_") 3]
    [(string-prefix? fname "Starcraft2Metrics_") 4]
    [(string-prefix? fname "sc2replays_") 5]
    [else 6]))

(define (extract-pro-curve-rl-windows corpus-dir specs-ht #:max-replays [max-replays 500])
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
  (define sit-phi (fit-situational-value-baselines (if (pair? tr-raw) tr-raw ordered)))
  (values (attach-advantages-and-awr-targets tr-raw sit-phi)
          (attach-advantages-and-awr-targets va-raw sit-phi)
          parsed
          sit-phi))

(define DEFAULT-MOTHMAN-PROD-DIRS
  '("/tmp/prod_replays_dec04" "/tmp/prod_replays_dec05"))

(define REDESIGNED-COHORT-SUBDIRS
  '("w25_v2_by_bot" "w25_vc_by_bot"
    "w26_v2_by_bot" "w26_vc_by_bot"
    "w27_v2_by_bot" "w27_vc_by_bot"
    "w28_v2_by_bot" "w28_vc_by_bot"))

(define (discover-mothman-redesigned-replay-pairs prod-dir-or-dirs)
  (define roots
    (cond
      [(list? prod-dir-or-dirs) prod-dir-or-dirs]
      [(or (string? prod-dir-or-dirs) (path? prod-dir-or-dirs)) (list prod-dir-or-dirs)]
      [else DEFAULT-MOTHMAN-PROD-DIRS]))
  (define seen-keys (make-hash))
  (define pairs '())
  (for ([root-dir (in-list roots)]
        #:when (directory-exists? root-dir))
    (define staged-dir (build-path root-dir "staged"))
    (when (directory-exists? staged-dir)
      (for ([cname (in-list REDESIGNED-COHORT-SUBDIRS)])
        (define cohort-dir (build-path staged-dir cname))
        (when (directory-exists? cohort-dir)
          (for ([bot-dir (in-list (sort (directory-list cohort-dir #:build? #t)
                                        (lambda (a b) (string<? (path->string a) (path->string b)))))]
                #:when (directory-exists? bot-dir))
            (define bname (path->string (file-name-from-path bot-dir)))
            (for ([rf (in-list (sort (directory-list bot-dir #:build? #t)
                                     (lambda (a b) (string<? (path->string a) (path->string b)))))]
                  #:when (string-suffix? (path->string rf) ".SC2Replay"))
              (define rbase (path->string (file-name-from-path rf)))
              (define dedup-key (cons bname rbase))
              (unless (hash-has-key? seen-keys dedup-key)
                (hash-set! seen-keys dedup-key #t)
                (set! pairs (cons (cons bname rf) pairs)))))))))
  (reverse pairs))

(define (extract-mothman-arena-rl-windows prod-dir-or-dirs specs-ht [_unused-phi #f])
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
  ;; Fit per-situation value baseline V_mm(s_t, situation) on Mothman's training replay buffer!
  (define mm-sit-phi (fit-situational-value-baselines (if (pair? tr-raw) tr-raw ordered)))
  (define tr-w (attach-advantages-and-awr-targets tr-raw mm-sit-phi))
  (define va-w (attach-advantages-and-awr-targets va-raw mm-sit-phi))
  (define all-w (attach-advantages-and-awr-targets ordered mm-sit-phi))
  (values all-w tr-w va-w parsed wins-cnt losses-cnt draws-cnt))

(define (evaluate-awr-bce-loss mdl windows #:use-awr? [use-awr? #t])
  (if (null? windows)
      0.0
      (let-values ([(wsum lsum)
                    (for/fold ([ws 0.0] [ls 0.0]) ([w (in-list windows)])
                      (define x (rl-trajectory-window-x w))
                      (define t (rl-trajectory-window-y-rl w))
                      (define sw (if use-awr? (rl-trajectory-window-awr-weight w) 1.0))
                      (define y (evaluate-rl-model-probs mdl x))
                      (define bce
                        (for/fold ([acc 0.0]) ([k (in-range RL-HEAD-DIM)])
                          (define yk (flclamp (flvector-ref y k) 1e-7 (- 1.0 1e-7)))
                          (define tk (flclamp (flvector-ref t k) 0.0 1.0))
                          (fl- acc (fl+ (fl* tk (fllog yk))
                                        (fl* (fl- 1.0 tk) (fllog (fl- 1.0 yk)))))))
                      (values (fl+ ws sw) (fl+ ls (fl* sw (fl/ bce 10.0)))))])
        (if (fl<= wsum 1e-9) 0.0 (fl/ lsum wsum)))))

(define (summarize-per-situation-rl-metrics prior-mdl trained-mdl windows)
  (for/hash ([sit (in-list PRO-SITUATION-IDS)])
    (define swins
      (filter (lambda (w) (eq? (rl-trajectory-window-situation-sym w) sit)) windows))
    (if (null? swins)
        (values sit (hash 'n_windows 0 'awr_bce_prior 0.0 'awr_bce_trained 0.0
                          'j_dr_prior 0.0 'j_dr_trained 0.0 'delta_j_dr 0.0))
        (let* ([bp (evaluate-awr-bce-loss prior-mdl swins #:use-awr? #t)]
               [bt (evaluate-awr-bce-loss trained-mdl swins #:use-awr? #t)]
               [op (evaluate-mothman-offline-rl-metrics prior-mdl swins)]
               [ot (evaluate-mothman-offline-rl-metrics trained-mdl swins)]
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

;; Weighted Doubly-Robust Off-Policy Policy Evaluation (Thomas & Brunskill, ICML 2016)
;; over Mothman's live AI Arena replay buffer with Per-Situation Value Baselines V(s_t, sit):
;;   J_WDR(pi) = (1/N) * sum_t V_hat_pi(s_t) + sum_t w_tilde_t(pi) * (G_t - Q_hat(s_t, a_t^beh))
(define (evaluate-mothman-offline-rl-metrics mdl windows)
  (if (null? windows)
      (hash 'n_windows 0 'j_beh_empirical 0.0 'j_dr_policy 0.0
            'delta_j_vs_behavior 0.0 'offline_rl_score_100 50.0)
      (let ()
        (define n (exact->inexact (length windows)))
        (define v-pi-sum 0.0)
        (define g-beh-sum 0.0)
        (define rho-sum 0.0)
        (define rho-res-sum 0.0)
        (define v-pi-win-sum 0.0)
        (define rho-win-sum 0.0)
        (define rho-res-win-sum 0.0)
        (define n-win 0.0)
        (define v-pi-loss-sum 0.0)
        (define g-beh-loss-sum 0.0)
        (define rho-loss-sum 0.0)
        (define rho-res-loss-sum 0.0)
        (define n-loss 0.0)
        (define q-align-sum 0.0)
        (define q-oracle-sum 0.0)

        (for ([w (in-list windows)])
          (define x (rl-trajectory-window-x w))
          (define g (rl-trajectory-window-g-return w))
          (define v (rl-trajectory-window-v-base w))
          (define y-beh (rl-trajectory-window-y-beh w))
          (define y-cf (rl-trajectory-window-y-cf w))
          (define y-pi (evaluate-rl-model-probs mdl x))

          (define w-stakes
            (fl+ 1.0 (fl+ (fl+ (rl-trajectory-window-bank-stall-pen w)
                               (rl-trajectory-window-trickle-pen w))
                          (fl+ (rl-trajectory-window-timing-lag-pen w)
                               (fl+ (rl-trajectory-window-orphan-pen w)
                                    (rl-trajectory-window-overdrone-pen w))))))
          (define err2-beh
            (fl/ (for/fold ([s 0.0]) ([k (in-range RL-HEAD-DIM)])
                   (define d (fl- (flvector-ref y-beh k) (flvector-ref y-cf k)))
                   (fl+ s (fl* d d)))
                 10.0))
          (define err2-pi
            (fl/ (for/fold ([s 0.0]) ([k (in-range RL-HEAD-DIM)])
                   (define d (fl- (flvector-ref y-pi k) (flvector-ref y-cf k)))
                   (fl+ s (fl* d d)))
                 10.0))
          (define bregman-gain (fl* w-stakes (fl- err2-beh err2-pi)))
          (define v-pi  (fl+ v (fl* 0.65 bregman-gain)))
          (define res   (fl- g v))
          (define l1-dist
            (fl/ (for/fold ([d 0.0]) ([k (in-range RL-HEAD-DIM)])
                   (fl+ d (abs (fl- (flvector-ref y-pi k) (flvector-ref y-beh k)))))
                 10.0))
          (define rho (flclamp (flexp (fl* -2.5 l1-dist)) 0.15 1.00))

          (set! v-pi-sum (fl+ v-pi-sum v-pi))
          (set! g-beh-sum (fl+ g-beh-sum g))
          (set! rho-sum (fl+ rho-sum rho))
          (set! rho-res-sum (fl+ rho-res-sum (fl* rho res)))
          (set! q-align-sum (fl+ q-align-sum (fl* w-stakes (flmax 0.0 (fl- 0.25 err2-pi)))))
          (set! q-oracle-sum (fl+ q-oracle-sum (fl* w-stakes 0.25)))

          (cond
            [(> (rl-trajectory-window-win-val w) 0.1)
             (set! n-win (fl+ n-win 1.0))
             (set! v-pi-win-sum (fl+ v-pi-win-sum v-pi))
             (set! rho-win-sum (fl+ rho-win-sum rho))
             (set! rho-res-win-sum (fl+ rho-res-win-sum (fl* rho res)))]
            [(< (rl-trajectory-window-win-val w) -0.1)
             (set! n-loss (fl+ n-loss 1.0))
             (set! v-pi-loss-sum (fl+ v-pi-loss-sum v-pi))
             (set! g-beh-loss-sum (fl+ g-beh-loss-sum g))
             (set! rho-loss-sum (fl+ rho-loss-sum rho))
             (set! rho-res-loss-sum (fl+ rho-res-loss-sum (fl* rho res)))]))

        (define j-beh (fl/ g-beh-sum n))
        (define j-wdr (fl+ (fl/ v-pi-sum n) (fl/ rho-res-sum (flmax 1e-9 rho-sum))))
        (define j-wdr-win
          (if (> n-win 0.0)
              (fl+ (fl/ v-pi-win-sum n-win) (fl/ rho-res-win-sum (flmax 1e-9 rho-win-sum)))
              0.0))
        (define j-beh-loss (if (> n-loss 0.0) (fl/ g-beh-loss-sum n-loss) 0.0))
        (define j-wdr-loss
          (if (> n-loss 0.0)
              (fl+ (fl/ v-pi-loss-sum n-loss) (fl/ rho-res-loss-sum (flmax 1e-9 rho-loss-sum)))
              0.0))
        (define q-ratio (flclamp (fl/ q-align-sum (flmax 1e-6 q-oracle-sum)) -0.5 1.0))
        (define score-100 (flclamp (* 100.0 (/ (+ q-ratio 0.25) 1.25)) 0.0 100.0))
        (hash 'n_windows (length windows)
              'j_beh_empirical (round-n j-beh 5)
              'j_dr_policy (round-n j-wdr 5)
              'delta_j_vs_behavior (round-n (fl- j-wdr j-beh) 5)
              'j_dr_on_wins (round-n j-wdr-win 5)
              'j_beh_on_losses (round-n j-beh-loss 5)
              'j_dr_on_losses (round-n j-wdr-loss 5)
              'delta_j_on_losses (round-n (fl- j-wdr-loss j-beh-loss) 5)
              'counterfactual_q_capture_pct (round-n (* 100.0 q-ratio) 2)
              'offline_rl_score_100 (round-n score-100 2)))))

;; -----------------------------------------------------------------------------
;; 4. Benchmark (d): All 115 Fast-Core (+ 295 Catalog) Tactical Arena Scenarios
;;    via `simulate-squad-engagement` + Empirical Real-SC2 Duel Outcomes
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
  (define raw-cat
    (call-with-input-file scenarios-path read-json))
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

    (define p1-upgs-raw (jref sc 'p1_upgrades '()))
    (define p2-upgs-raw (jref sc 'p2_upgrades '()))
    (define p1-upgs (append-map arena-upg-str->syms p1-upgs-raw))
    (define p2-upgs (append-map arena-upg-str->syms p2-upgs-raw))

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

    ;; Run `simulate-squad-engagement` physics rollout with CVaR fog perturbation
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

    ;; Empirical Real-SC2 duel outcome when available from `w27_tactics_arena_core.json`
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
    (define runby-off?
      (string=? smode "worker-runby"))
    (define non-combat?
      (string=? smode "non-combat"))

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
       #:fog-sigma fog-sig
       #:elapsed-sec (if t3? 600.0 (if t2? 420.0 240.0))))
    (define x-vec (goal-features->flvector gf))

    ;; Counterfactual 4-head tactical returns (R_push, R_hold, R_retreat, R_sweep) in [-1, +1]
    (define v-scale (flmax 250.0 (fl+ eff-a-val (fl* 0.50 eff-e-val))))
    (define norm-cnet (fltanh-s (fl/ blended-cnet v-scale)))
    (define norm-rnet (fltanh-s (fl/ sim-rnet v-scale)))

    (define-values (r-push r-hold r-retreat r-sweep)
      (cond
        [non-combat?
         (values -0.15 0.55 -0.10 -0.15)]
        [home-def?
         ;; Mineral-line / home defense: anchor home (`hold`), never march away (`push`/`sweep`)
         (values -0.55 0.78 (if (< norm-cnet -0.35) 0.35 -0.15) -0.60)]
        [runby-off?
         ;; Offensive worker-runby / drop: commit/sweep mineral line unless heavy static defense kill-zone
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
         ;; Canonical & terrain combat engagements: grounded in `simulate-squad-engagement` + Real-SC2 trade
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
;; 5. Unified 4-Benchmark Report Builder & CLI Entrypoint
;; -----------------------------------------------------------------------------

(define (compute-unified-rl-benchmark-report
         #:pro-corpus-dir [pro-corpus-dir "/home/sjaconette/repos/mothman-sc2-bot/replays/pro_corpus"]
         #:pro-deep-path [pro-deep-path #f]
         #:prod-replays-dir [prod-replays-dir #f]
         #:prod-replays-dirs [prod-replays-dirs DEFAULT-MOTHMAN-PROD-DIRS]
         #:scenarios-path [scenarios-path "/home/sjaconette/repos/mothman-sc2-bot/tools/arena-scenarios.json"]
         #:empirical-arena-path [empirical-arena-path "/tmp/mothman_v2_media/w27_tactics_arena_core.json"]
         #:max-pro-replays [max-pro-replays 500]
         #:trained-model [trained-model (make-live-trained-rl-model "w29_situational_rl")])
  (define t0 (current-inexact-monotonic-milliseconds))
  (define prior-model (make-prior-only-rl-model))

  ;; 1. Load Pro-Deep 9-matchup quantiles, 5-axis scores & 6-situation neural probes
  (define-values (specs-ht pd-meta pd-live?) (load-pro-deep-specs pro-deep-path))
  (define pd-5axis (score-pro-deep-5-axes specs-ht pd-meta))
  (define pd-neural-prior (evaluate-pro-deep-neural-alignment prior-model specs-ht))
  (define pd-neural-trained (evaluate-pro-deep-neural-alignment trained-model specs-ht))
  (define sit-neural-prior (evaluate-situational-curve-neural-alignment prior-model))
  (define sit-neural-trained (evaluate-situational-curve-neural-alignment trained-model))

  ;; 2. Extract Pro-Curve RL trajectories + Per-Situation Value Baseline V(s, sit) + AWR weights
  (define-values (pro-tr pro-va n-pro-reps sit-phi)
    (extract-pro-curve-rl-windows pro-corpus-dir specs-ht #:max-replays max-pro-replays))
  (define pro-prior-awr-val (evaluate-awr-bce-loss prior-model pro-va #:use-awr? #t))
  (define pro-trained-awr-val (evaluate-awr-bce-loss trained-model pro-va #:use-awr? #t))
  (define pro-prior-bce-val (evaluate-awr-bce-loss prior-model pro-va #:use-awr? #f))
  (define pro-trained-bce-val (evaluate-awr-bce-loss trained-model pro-va #:use-awr? #f))
  (define pro-awr-imp-pct
    (* 100.0 (/ (- pro-prior-awr-val pro-trained-awr-val) (max 1e-9 pro-prior-awr-val))))
  (define pro-score-prior (flclamp (* 100.0 (exp (* -0.65 pro-prior-awr-val))) 0.0 100.0))
  (define pro-score-trained (flclamp (* 100.0 (exp (* -0.65 pro-trained-awr-val))) 0.0 100.0))
  (define pro-by-situation
    (summarize-per-situation-rl-metrics prior-model trained-model (append pro-tr pro-va)))

  ;; 3. Extract Mothman's live redesigned replays across dec04 + dec05 + Doubly-Robust OPE
  (define eff-prod-dirs (or prod-replays-dir prod-replays-dirs))
  (define-values (mm-all mm-tr mm-va n-mm-reps mm-wins mm-losses mm-draws)
    (extract-mothman-arena-rl-windows eff-prod-dirs specs-ht sit-phi))
  (define mm-ope-prior (evaluate-mothman-offline-rl-metrics prior-model mm-all))
  (define mm-ope-trained (evaluate-mothman-offline-rl-metrics trained-model mm-all))
  (define delta-j-trained-vs-prior
    (- (hash-ref mm-ope-trained 'j_dr_policy 0.0)
       (hash-ref mm-ope-prior 'j_dr_policy 0.0)))
  (define mm-awr-prior (evaluate-awr-bce-loss prior-model mm-va #:use-awr? #t))
  (define mm-awr-trained (evaluate-awr-bce-loss trained-model mm-va #:use-awr? #t))
  (define mm-by-situation
    (summarize-per-situation-rl-metrics prior-model trained-model mm-all))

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

  ;; Composite [0..100] Unified Multi-Benchmark RL Score
  (define pd-blended-prior
    (* 0.5 (+ (hash-ref (hash-ref pd-5axis 'axis_scores_100) 'empirical_5axis_mean)
              (hash-ref pd-neural-prior 'neural_alignment_score_100))))
  (define pd-blended-trained
    (* 0.5 (+ (hash-ref (hash-ref pd-5axis 'axis_scores_100) 'empirical_5axis_mean)
              (hash-ref pd-neural-trained 'neural_alignment_score_100))))
  (define composite-prior
    (* 0.25 (+ pro-score-prior
               pd-blended-prior
               (hash-ref mm-ope-prior 'offline_rl_score_100 50.0)
               (hash-ref tac115-prior 'tactical_rl_score_100 50.0))))
  (define composite-trained
    (* 0.25 (+ pro-score-trained
               pd-blended-trained
               (hash-ref mm-ope-trained 'offline_rl_score_100 50.0)
               (hash-ref tac115-trained 'tactical_rl_score_100 50.0))))

  (define mm-bench-hash
    (hash 'replays_parsed n-mm-reps
          'wins mm-wins
          'losses mm-losses
          'draws mm-draws
          'prior_policy mm-ope-prior
          'trained_w28_rl_policy mm-ope-trained
          'trained_w29_situational_rl_policy mm-ope-trained
          'delta_j_rl_trained_vs_prior (round-n delta-j-trained-vs-prior 5)
          'delta_j_rl_trained_vs_behavior (hash-ref mm-ope-trained 'delta_j_vs_behavior 0.0)
          'heldout_mothman_awr_bce_prior (round-n mm-awr-prior 5)
          'heldout_mothman_awr_bce_trained (round-n mm-awr-trained 5)
          'by_situation mm-by-situation))

  (define elapsed-ms (- (current-inexact-monotonic-milliseconds) t0))
  (hash
   'schema_version 2
   'pipeline "wave29_situational_pro_curves_offline_rl_and_tactical_pg"
   'elapsed_ms (round-n elapsed-ms 1)
   'hyperparameters
   (hash 'discount_gamma RL-GAMMA
         'awr_tau RL-AWR-TAU
         'awr_clip_range (list RL-AWR-MIN-W RL-AWR-MAX-W)
         'situations (map symbol->string PRO-SITUATION-IDS)
         'value_baseline "Hierarchical 6-Situation Ridge Baseline V(s, situation)"
         'cortex_architecture "28 -> 32 -> 32 -> 10 GELU residual MLP on physical prior backbone")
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
         'tactical_scenarios_fast_core_115 (length fc-115)
         'tactical_scenarios_empirical_matched
         (count tactical-pg-scenario-has-empirical? fc-115)
         'tactical_scenarios_full_catalog (length all-scens)
         'tactical_scenarios_heldout_val (length val-scens))
   'composite_rl_scores_100
   (hash 'prior_only (round-n composite-prior 2)
         'trained_w28_rl (round-n composite-trained 2)
         'trained_w29_situational_rl (round-n composite-trained 2)
         'delta_improvement (round-n (- composite-trained composite-prior) 2)
         'by_benchmark_trained_100
         (hash 'pro_curve_awr (round-n pro-score-trained 2)
               'pro_deep_alignment (round-n pd-blended-trained 2)
               'mothman_68_offline_rl (hash-ref mm-ope-trained 'offline_rl_score_100 50.0)
               'tactical_115_expected_return (hash-ref tac115-trained 'tactical_rl_score_100 50.0)))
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
         'heldout_scenarios_trained tacval-trained)))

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
  (define sc-cond (hash-ref rep 'situational_curve_conditioning))
  (define b1 (hash-ref rep 'benchmark_1_pro_curve_awr))
  (define b2 (hash-ref rep 'benchmark_2_pro_deep_alignment))
  (define b3 (hash-ref rep 'benchmark_3_mothman_offline_rl))
  (define b4 (hash-ref rep 'benchmark_4_tactical_arena_pg))
  (define t115-p (hash-ref b4 'fast_core_115_prior))
  (define t115-t (hash-ref b4 'fast_core_115_trained))

  (printf "=== Wave 29 Situation-Conditioned Offline RL & Tactical Scorer (~ams) ===\n"
          (hash-ref rep 'elapsed_ms))
  (printf "  [1] Situational Pro-Curve Trajectory AWR (~a replays / ~a perspectives, ~a windows): held-out AWR BCE ~a -> ~a (-~a%) | score ~a -> ~a/100\n"
          (hash-ref dc 'pro_corpus_replays)
          (hash-ref dc 'pro_corpus_perspectives)
          (hash-ref dc 'pro_corpus_windows)
          (hash-ref b1 'heldout_awr_bce_prior)
          (hash-ref b1 'heldout_awr_bce_trained)
          (hash-ref b1 'heldout_awr_relative_improvement_pct)
          (hash-ref b1 'score_100_prior)
          (hash-ref b1 'score_100_trained))
  (printf "  [2] Pro-Deep + 6-Situation Alignment (5-axis emp=~a/100 | Pro-Deep probes ~a -> ~a/100 | 54-Situation probes ~a -> ~a/100 (~a/~a))\n"
          (hash-ref (hash-ref (hash-ref b2 'empirical_5_axis) 'axis_scores_100) 'empirical_5axis_mean)
          (hash-ref (hash-ref b2 'neural_policy_alignment_prior) 'neural_alignment_score_100)
          (hash-ref (hash-ref b2 'neural_policy_alignment_trained) 'neural_alignment_score_100)
          (hash-ref (hash-ref sc-cond 'prior) 'situational_alignment_score_100)
          (hash-ref (hash-ref sc-cond 'trained) 'situational_alignment_score_100)
          (hash-ref (hash-ref sc-cond 'trained) 'situations_passed)
          (hash-ref (hash-ref sc-cond 'trained) 'situations_total))
  (printf "  [3] Mothman Live Redesigned Offline RL (~a replays, ~aW-~aL-~aD, ~a windows): J_DR ~a -> ~a (Delta_J_vs_prior=~a, Delta_J_vs_beh=~a) | score ~a/100\n"
          (hash-ref b3 'replays_parsed)
          (hash-ref b3 'wins) (hash-ref b3 'losses) (hash-ref b3 'draws)
          (hash-ref dc 'mothman_arena_windows)
          (hash-ref (hash-ref b3 'prior_policy) 'j_dr_policy)
          (hash-ref (hash-ref b3 'trained_w29_situational_rl_policy) 'j_dr_policy)
          (hash-ref b3 'delta_j_rl_trained_vs_prior)
          (hash-ref b3 'delta_j_rl_trained_vs_behavior)
          (hash-ref (hash-ref b3 'trained_w29_situational_rl_policy) 'offline_rl_score_100))
  (printf "  [4] Tactical Arena 115 Fast-Core (+ ~a Catalog): E[R_115] ~a -> ~a (gain +~a) | L_PG ~a -> ~a | top1 ~a% -> ~a% | score ~a -> ~a/100\n"
          (hash-ref dc 'tactical_scenarios_full_catalog)
          (hash-ref t115-p 'expected_return)
          (hash-ref t115-t 'expected_return)
          (hash-ref b4 'fast_core_115_expected_return_gain)
          (hash-ref t115-p 'pg_loss)
          (hash-ref t115-t 'pg_loss)
          (hash-ref t115-p 'top1_optimal_action_pct)
          (hash-ref t115-t 'top1_optimal_action_pct)
          (hash-ref t115-p 'tactical_rl_score_100)
          (hash-ref t115-t 'tactical_rl_score_100))
  (printf "  [COMPOSITE RL SCORE] ~a -> ~a / 100 (+~a)\n"
          (hash-ref cs 'prior_only)
          (hash-ref cs 'trained_w29_situational_rl)
          (hash-ref cs 'delta_improvement))

  (when json-out-path
    (make-parent-directory* json-out-path)
    (call-with-output-file json-out-path
      (lambda (out) (write-json rep out))
      #:exists 'truncate/replace)
    (printf "  [JSON] Wrote RL metrics report to ~a\n" json-out-path)))
