#lang racket/base

(require racket/flonum
         racket/math
         racket/format
         "goal-cortex-weights.rkt")

(provide GOAL-FEATURE-DIM
         GOAL-HEAD-DIM
         (struct-out goal-features)
         (struct-out goal-activations)
         goal-features->flvector
         evaluate-goal-cortex
         evaluate-goal-cortex-flvec
         goal-larva-worker-fraction
         format-goal-activations-line)

(define GOAL-FEATURE-DIM 28) ; governor-param: 28 normalized macro + tactical input features
(define GOAL-HEAD-DIM 10)    ; governor-param: 10 continuous goal activation heads

(struct goal-features
  (sat-ratio              ;; 0: workers / max(1, ideal_min + ideal_gas) [0..1.5]
   worker-cap-frac        ;; 1: workers / race_macro_cap [0..1.2]
   min-bank-sec           ;; 2: tanh(avail_min / max(15.0, m_rate_sec * 20.0)) [0..1]
   gas-bank-sec           ;; 3: tanh(avail_gas / max(10.0, g_rate_sec * 20.0)) [0..1]
   facility-drain-ratio   ;; 4: tanh(facility_drain_sec / max(5.0, income_sec)) [0..1]
   open-slot-frac         ;; 5: open primary slots / max(1, total slots) [0..1]
   patch-depletion-urg    ;; 6: [0..1] mineral patch halving urgency
   base-diff-norm         ;; 7: tanh((our_bases - enemy_bases) / 2.5) [-1..1]
   missing-addon-frac     ;; 8: missing desired TechLabs/Reactors / max(1, ready T facs) [0..1]
   cheese-window-rem      ;; 9: remaining cheese window fraction [0..1] (0 once expired)
   t2-ready               ;; 10: 0.0 or 1.0
   t3-ready               ;; 11: 0.0 or 1.0
   upg-diff-norm          ;; 12: tanh((our_upg_lvl - enemy_upg_lvl) / 2.0) [-1..1]
   aa-deficit             ;; 13: clamp(enemy_air_share - ally_aa_share, -1.0, 1.0)
   army-cap-frac          ;; 14: clamp(ally_army_sup / 120.0, 0.0, 1.0)
   visible-log-parity     ;; 15: tanh(ln((ally_val + 150) / (vis_enemy_val + 150))) [-1..1]
   believed-log-parity    ;; 16: tanh(ln((ally_val + 200) / (believed_enemy_val + 200))) [-1..1]
   imminent-home-threat   ;; 17: tanh(home_enemy_val / max(200.0, ally_val * 0.7 + 150.0)) [0..1]
   imminent-midmap-threat ;; 18: tanh(imminent_reachable_sup / max(8.0, ally_army_sup + 4.0)) [0..1]
   sim-commit-adv         ;; 19: tanh((commit_net - retreat_net) / max(250.0, ally_val)) [-1..1]
   sim-survive-frac       ;; 20: [0..1] combat-sim survival fraction
   sim-pre-shot-loss-frac ;; 21: [0..1] pre-first-shot transit loss (Siege Tank / Colossus / Lurker kill zone)
   power-spike-active     ;; 22: 0.0 or 1.0
   fog-staleness          ;; 23: clamp(max_unscouted_pad_age_sec / 120.0, 0.0, 1.0)
   elapsed-game-phase     ;; 24: clamp(elapsed_sec / 720.0, 0.0, 1.0)
   is-zerg                ;; 25: 0.0 or 1.0
   is-terran              ;; 26: 0.0 or 1.0
   is-protoss)            ;; 27: 0.0 or 1.0
  #:transparent)

(struct goal-activations
  (workers expand tech upgrades infra army push hold retreat sweep)
  #:transparent)

(define ( ->fl v)
  (if (flonum? v)
      (if (or (nan? v) (infinite? v)) 0.0 v)
      (if (real? v)
          (let ([f (real->double-flonum v)])
            (if (or (nan? f) (infinite? f)) 0.0 f))
          0.0)))

(define (flclamp x lo hi)
  (flmin hi (flmax lo x)))

(define (flsigmoid z)
  (cond
    [(fl>= z 20.0) 1.0]   ; physics: float saturation guard
    [(fl<= z -20.0) 0.0]  ; physics: float saturation guard
    [else (fl/ 1.0 (fl+ 1.0 (flexp (fl- 0.0 z))))]))

;; Tanh-approximated Hendrycks & Gimpel GELU: 0.5 * x * (1 + tanh(sqrt(2/pi) * (x + 0.044715 * x^3)))
(define SQRT-2-OVER-PI 0.7978845608028654) ; physics: sqrt(2 / pi)

(define (flgelu x)
  (cond
    [(fl>= x 10.0) x]    ; physics: asymptotic identity
    [(fl<= x -10.0) 0.0] ; physics: asymptotic zero
    [else
     (let* ([x3 (fl* x (fl* x x))]
            [inner (fl* SQRT-2-OVER-PI (fl+ x (fl* 0.044715 x3)))]
            [e2 (flexp (fl* -2.0 (flclamp inner -15.0 15.0)))]
            [th (fl/ (fl- 1.0 e2) (fl+ 1.0 e2))])
       (fl* 0.5 (fl* x (fl+ 1.0 th))))]))

(define (goal-features->flvector gf)
  (flvector
   (flclamp (->fl (goal-features-sat-ratio gf)) 0.0 1.5)
   (flclamp (->fl (goal-features-worker-cap-frac gf)) 0.0 1.2)
   (flclamp (->fl (goal-features-min-bank-sec gf)) 0.0 1.0)
   (flclamp (->fl (goal-features-gas-bank-sec gf)) 0.0 1.0)
   (flclamp (->fl (goal-features-facility-drain-ratio gf)) 0.0 1.0)
   (flclamp (->fl (goal-features-open-slot-frac gf)) 0.0 1.0)
   (flclamp (->fl (goal-features-patch-depletion-urg gf)) 0.0 1.0)
   (flclamp (->fl (goal-features-base-diff-norm gf)) -1.0 1.0)
   (flclamp (->fl (goal-features-missing-addon-frac gf)) 0.0 1.0)
   (flclamp (->fl (goal-features-cheese-window-rem gf)) 0.0 1.0)
   (flclamp (->fl (goal-features-t2-ready gf)) 0.0 1.0)
   (flclamp (->fl (goal-features-t3-ready gf)) 0.0 1.0)
   (flclamp (->fl (goal-features-upg-diff-norm gf)) -1.0 1.0)
   (flclamp (->fl (goal-features-aa-deficit gf)) -1.0 1.0)
   (flclamp (->fl (goal-features-army-cap-frac gf)) 0.0 1.0)
   (flclamp (->fl (goal-features-visible-log-parity gf)) -1.0 1.0)
   (flclamp (->fl (goal-features-believed-log-parity gf)) -1.0 1.0)
   (flclamp (->fl (goal-features-imminent-home-threat gf)) 0.0 1.0)
   (flclamp (->fl (goal-features-imminent-midmap-threat gf)) 0.0 1.0)
   (flclamp (->fl (goal-features-sim-commit-adv gf)) -1.0 1.0)
   (flclamp (->fl (goal-features-sim-survive-frac gf)) 0.0 1.0)
   (flclamp (->fl (goal-features-sim-pre-shot-loss-frac gf)) 0.0 1.0)
   (flclamp (->fl (goal-features-power-spike-active gf)) 0.0 1.0)
   (flclamp (->fl (goal-features-fog-staleness gf)) 0.0 1.0)
   (flclamp (->fl (goal-features-elapsed-game-phase gf)) 0.0 1.0)
   (flclamp (->fl (goal-features-is-zerg gf)) 0.0 1.0)
   (flclamp (->fl (goal-features-is-terran gf)) 0.0 1.0)
   (flclamp (->fl (goal-features-is-protoss gf)) 0.0 1.0)))

;; Forward pass: y = sigmoid(W_prior * x + b_prior + W3 * gelu(W2 * gelu(W1 * x + b1) + b2) + b3)
;; Architecture: 28 -> 32 -> 32 -> 10 pure flvector operations.
(define (evaluate-goal-cortex-flvec x-in)
  (define x (if (flvector? x-in) x-in (goal-features->flvector x-in)))
  (define h1 (make-flvector GOAL-HIDDEN1-DIM 0.0))
  (let loop-i ([i 0] [row 0])
    (when (< i GOAL-HIDDEN1-DIM)
      (let loop-j ([j 0] [acc (flvector-ref GOAL-B1 i)])
        (if (< j GOAL-FEATURE-DIM)
            (loop-j (add1 j)
                    (fl+ acc (fl* (flvector-ref GOAL-W1 (+ row j))
                                  (flvector-ref x j))))
            (flvector-set! h1 i (flgelu acc))))
      (loop-i (add1 i) (+ row GOAL-FEATURE-DIM))))
  (define h2 (make-flvector GOAL-HIDDEN2-DIM 0.0))
  (let loop-i ([i 0] [row 0])
    (when (< i GOAL-HIDDEN2-DIM)
      (let loop-j ([j 0] [acc (flvector-ref GOAL-B2 i)])
        (if (< j GOAL-HIDDEN1-DIM)
            (loop-j (add1 j)
                    (fl+ acc (fl* (flvector-ref GOAL-W2 (+ row j))
                                  (flvector-ref h1 j))))
            (flvector-set! h2 i (flgelu acc))))
      (loop-i (add1 i) (+ row GOAL-HIDDEN1-DIM))))
  (define out (make-flvector GOAL-HEAD-DIM 0.0))
  (let loop-k ([k 0] [p-row 0] [r-row 0])
    (when (< k GOAL-HEAD-DIM)
      (define prior-z
        (let loop-j ([j 0] [acc (flvector-ref GOAL-B-PRIOR k)])
          (if (< j GOAL-FEATURE-DIM)
              (loop-j (add1 j)
                      (fl+ acc (fl* (flvector-ref GOAL-W-PRIOR (+ p-row j))
                                    (flvector-ref x j))))
              acc)))
      (define res-z
        (let loop-j ([j 0] [acc (flvector-ref GOAL-B3 k)])
          (if (< j GOAL-HIDDEN2-DIM)
              (loop-j (add1 j)
                      (fl+ acc (fl* (flvector-ref GOAL-W3 (+ r-row j))
                                    (flvector-ref h2 j))))
              acc)))
      (flvector-set! out k (flsigmoid (fl+ prior-z res-z)))
      (loop-k (add1 k) (+ p-row GOAL-FEATURE-DIM) (+ r-row GOAL-HIDDEN2-DIM))))
  out)

(define (evaluate-goal-cortex feats)
  (define y (evaluate-goal-cortex-flvec
             (if (flvector? feats) feats (goal-features->flvector feats))))
  (goal-activations
   (flvector-ref y 0)
   (flvector-ref y 1)
   (flvector-ref y 2)
   (flvector-ref y 3)
   (flvector-ref y 4)
   (flvector-ref y 5)
   (flvector-ref y 6)
   (flvector-ref y 7)
   (flvector-ref y 8)
   (flvector-ref y 9)))

;; Smooth continuous fraction in [0.0, 1.0] for Zerg shared Larva worker allocation:
;; - Peaceful <0.85 saturation yields >= 0.75 to Drones
;; - Mild mid-map pressure yields ~0.35..0.55 to Drones
;; - Acute in-base crisis or worker-cap completion drops smoothly toward 0.0
(define (goal-larva-worker-fraction acts)
  (define w (if (flvector? acts)
                (flvector-ref acts 0)
                (->fl (goal-activations-workers acts))))
  (define a (if (flvector? acts)
                (flvector-ref acts 5)
                (->fl (goal-activations-army acts))))
  (define w-eff (flmax 0.0 (fl- w 0.12))) ; governor-param: worker floor cutoff
  (define a-eff (fl* (fl* a a) (fl+ 0.04 (fl* 1.80 a)))) ; governor-param: cubic army urgency
  (define denom (fl+ w-eff a-eff))
  (if (fl<= denom 1e-6)
      0.0
      (let* ([raw-share (fl/ w-eff denom)]
             [crisis-gate (flmin 1.0 (fl/ w-eff 0.25))]) ; governor-param: smooth crisis ramp
        (flclamp (fl* raw-share crisis-gate) 0.0 1.0))))

(define (fmt2 v)
  (~r (->fl v) #:precision '(= 2)))

(define (format-goal-activations-line acts)
  (string-append
   "[GOAL_NET] w=" (fmt2 (goal-activations-workers acts))
   " exp=" (fmt2 (goal-activations-expand acts))
   " tech=" (fmt2 (goal-activations-tech acts))
   " upg=" (fmt2 (goal-activations-upgrades acts))
   " inf=" (fmt2 (goal-activations-infra acts))
   " army=" (fmt2 (goal-activations-army acts))
   " | push=" (fmt2 (goal-activations-push acts))
   " hold=" (fmt2 (goal-activations-hold acts))
   " ret=" (fmt2 (goal-activations-retreat acts))
   " swp=" (fmt2 (goal-activations-sweep acts))))
