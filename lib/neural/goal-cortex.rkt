#lang racket/base

(require racket/fixnum
         racket/flonum
         racket/math
         racket/format
         racket/unsafe/ops
         "goal-cortex-weights.rkt")

(provide GOAL-FEATURE-DIM
         GOAL-HEAD-DIM
         (struct-out goal-features)
         (struct-out goal-activations)
         (struct-out goal-directive)
         compute-intrinsic-game-maturity
         make-belief-consistent-goal-features
         goal-features->flvector
         evaluate-goal-cortex
         evaluate-goal-cortex-flvec
         evaluate-pro-state-potential
         evaluate-pro-shadow-prices
         evaluate-pro-shadow-prices-flvec
         evaluate-iql-value
         evaluate-iql-q-vec
         evaluate-iql-tactical-advantages
         (struct-out tactical-arbiter-context)
         make-tactical-arbiter-context
         evaluate-tactical-arbiter-utilities
         goal-flow-simplex
         goal-posture-simplex
         goal-larva-worker-fraction
         goal-tactical-drive
         goal-tactical-risk-weight
         goal-tactical-policy-probs
         goal-tactical-expected-return
         evaluate-canonical-goal-directive
         format-goal-activations-line
         format-goal-flow-simplex-line)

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
   elapsed-game-phase     ;; 24: [0..1] intrinsic supply/tech/economic maturity & spike/threat horizon
   is-zerg                ;; 25: 0.0 or 1.0
   is-terran              ;; 26: 0.0 or 1.0
   is-protoss)            ;; 27: 0.0 or 1.0
  #:transparent)

(struct goal-activations
  (workers expand tech upgrades infra army push hold retreat sweep)
  #:transparent)

(struct goal-directive
  (features                 ;; #f or goal-features
   activations              ;; goal-activations
   flow-simplex             ;; flvector(6): #(w-workers w-expand w-army w-primary-infra w-tech-infra w-tech-upgrades)
   posture-simplex          ;; flvector(4): #(p-push p-hold p-retreat multiprong-frac)
   tactical-probs           ;; flvector(4): #(pi-push pi-hold pi-retreat pi-sweep)
   state-potential          ;; flonum Phi_theta in (-1.0, 1.0)
   shadow-prices            ;; immutable hasheq: 'workers 'min-bank 'gas-bank 'tech 'army-parity
   iql-value                ;; flonum V_psi(s) in (-1.60, 1.60)
   iql-q-min                ;; flonum min(Q_1(s, a_pi), Q_2(s, a_pi))
   iql-tactical-advantages) ;; flvector(7): #(v-psi q-min-pi adv-pi adv-push adv-hold adv-retreat adv-harass)
  #:transparent)

(define (->fl v)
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
            [inner (fl* SQRT-2-OVER-PI (fl+ x (fl* 0.044715 x3)))] ; physics: Hendrycks-Gimpel cubic coefficient
            [e2 (flexp (fl* -2.0 (flclamp inner -15.0 15.0)))]     ; physics: tanh exponential bound
            [th (fl/ (fl- 1.0 e2) (fl+ 1.0 e2))])
       (fl* 0.5 (fl* x (fl+ 1.0 th))))]))

(define (flgelu-grad x)
  (cond
    [(fl>= x 10.0) 1.0]  ; physics: asymptotic unit derivative
    [(fl<= x -10.0) 0.0] ; physics: asymptotic zero derivative
    [else
     (let* ([x2 (fl* x x)]
            [x3 (fl* x x2)]
            [inner (fl* SQRT-2-OVER-PI (fl+ x (fl* 0.044715 x3)))] ; physics: Hendrycks-Gimpel cubic coefficient
            [e2 (flexp (fl* -2.0 (flclamp inner -15.0 15.0)))]     ; physics: tanh exponential bound
            [th (fl/ (fl- 1.0 e2) (fl+ 1.0 e2))]
            [sech2 (fl- 1.0 (fl* th th))]
            [dinner (fl* SQRT-2-OVER-PI (fl+ 1.0 (fl* 0.134145 x2)))]) ; physics: 3 * 0.044715 = 0.134145
       (fl+ (fl* 0.5 (fl+ 1.0 th))
            (fl* 0.5 (fl* x (fl* sech2 dinner)))))]))

(define (fltanh-safe x)
  (cond
    [(fl>= x 15.0) 1.0]   ; physics: asymptotic tanh saturation
    [(fl<= x -15.0) -1.0] ; physics: asymptotic tanh saturation
    [else
     (let ([e2 (flexp (fl* -2.0 x))])
       (fl/ (fl- 1.0 e2) (fl+ 1.0 e2)))]))

(define (->bool-or-fl v)
  (cond
    [(eq? v #t) 1.0]
    [(eq? v #f) 0.0]
    [else (->fl v)]))

;; Clock-free intrinsic supply/tech/economic maturity & relative spike/threat horizon in [0.0, 1.0].
;; Two games reaching the same (workers, bases, tech tier, supply, horizon) at 6:00 vs 9:30
;; map to the exact same intrinsic representation without raw wall-clock scripting.
(define (compute-intrinsic-game-maturity
         #:worker-cap-frac [w-cap-fl 0.25]
         #:army-cap-frac [ac-fl 0.0]
         #:our-bases [our-b-fl 1.0]
         #:t2-ready [t2-fl 0.0]
         #:t3-ready [t3-fl 0.0]
         #:gas-drain-ratio [gas-drain-ratio #f]
         #:our-spike-eta-sec [our-spike-eta-sec #f]
         #:enemy-threat-eta-sec [enemy-threat-eta-sec #f]
         #:fund-wait-sec [fund-wait-sec #f])
  (define wc (flclamp (->fl w-cap-fl) 0.0 1.2))
  (define ac (flclamp (->fl ac-fl) 0.0 1.0))
  (define bm (flclamp (fl/ (fl- (flmax 1.0 (->fl our-b-fl)) 1.0) 3.0) 0.0 1.0)) ; physics: 1->4 base expansion maturity
  (define t2 (flclamp (->bool-or-fl t2-fl) 0.0 1.0))
  (define t3 (flclamp (->bool-or-fl t3-fl) 0.0 1.0))
  (define core-mat
    (fl+ 0.06 ; governor-param: game-start intrinsic maturity baseline
         (fl+ (fl* 0.30 (flmin 1.0 wc)) ; governor-param: worker economy maturity weight
              (fl+ (fl* 0.30 ac)        ; governor-param: standing army supply maturity weight
                   (fl+ (fl* 0.16 t2)   ; governor-param: T2 unlock maturity weight
                        (fl+ (fl* 0.12 t3) ; governor-param: T3 unlock maturity weight
                             (fl* 0.08 bm))))))) ; governor-param: multi-base maturity weight
  (define spike-term
    (if (real? our-spike-eta-sec)
        (let ([eta (flmax 0.0 (->fl our-spike-eta-sec))])
          (fl* 0.05 (flexp (fl/ (fl- 0.0 eta) 24.0)))) ; physics: 24s power-spike proximity horizon
        0.0))
  (define threat-term
    (if (real? enemy-threat-eta-sec)
        (let ([teta (flmax 0.0 (->fl enemy-threat-eta-sec))])
          (fl* -0.04 (flexp (fl/ (fl- 0.0 teta) 24.0)))) ; physics: 24s imminent enemy arrival compression
        0.0))
  (define wait-term
    (if (real? fund-wait-sec)
        (fl* -0.05 (fltanh-safe (fl/ (flmax 0.0 (->fl fund-wait-sec)) 30.0))) ; physics: 30s funding wait drag
        0.0))
  (define gdr-term
    (if (real? gas-drain-ratio)
        (fl* -0.03 (fltanh-safe (flmax 0.0 (fl- (->fl gas-drain-ratio) 1.06)))) ; pro-data: GM p90=1.06 active gas drain ridge
        0.0))
  (flclamp (fl+ core-mat (fl+ spike-term (fl+ threat-term (fl+ wait-term gdr-term)))) 0.0 1.0))

;; Pure O(1) bilateral permanent-attrition summary `(values active? net-wk-diff net-res-diff r60-ratio)`.
(define (bilateral-attrition-metrics own-workers-lost enemy-workers-killed
                                     own-army-lost enemy-army-killed
                                     own-resources-lost enemy-resources-lost
                                     rolling-60s-trade-ratio)
  (define active?
    (or (real? own-workers-lost)
        (real? enemy-workers-killed)
        (real? own-army-lost)
        (real? enemy-army-killed)
        (real? own-resources-lost)
        (real? enemy-resources-lost)
        (real? rolling-60s-trade-ratio)))
  (if (not active?)
      (values #f 0.0 0.0 1.0)
      (let* ([owk (if (real? own-workers-lost) (flmax 0.0 (->fl own-workers-lost)) 0.0)]
             [ewk (if (real? enemy-workers-killed) (flmax 0.0 (->fl enemy-workers-killed)) 0.0)]
             [net-wk (fl- ewk owk)]
             [oal (if (real? own-army-lost) (flmax 0.0 (->fl own-army-lost)) 0.0)]
             [eal (if (real? enemy-army-killed) (flmax 0.0 (->fl enemy-army-killed)) 0.0)]
             [ores (if (real? own-resources-lost)
                       (flmax 0.0 (->fl own-resources-lost))
                       (fl+ oal (fl* 50.0 owk)))] ; physics: 50M per lost worker
             [eres (if (real? enemy-resources-lost)
                       (flmax 0.0 (->fl enemy-resources-lost))
                       (fl+ eal (fl* 50.0 ewk)))] ; physics: 50M per killed enemy worker
             [net-res (fl- eres ores)]
             [r60 (if (real? rolling-60s-trade-ratio)
                      (flclamp (->fl rolling-60s-trade-ratio) 0.05 10.0) ; physics: bounded rolling 60s trade ratio
                      (fl/ (fl+ eres 400.0) (fl+ ores 400.0)))]) ; physics: Laplace-smoothed cumulative trade ratio fallback
        (values #t net-wk net-res r60))))

;; Unified pure belief-consistent 28-dim `goal-features` constructor shared by macro
;; (`lib/macro/engine.rkt`) and tactics (`lib/tactics/squad-registry.rkt`):
;;   - Uses `enemy-estimated-bases` (never raw `confirmed-bases`),
;;   - Computes continuous `aa-deficit = clamp(enemy_air_share - ally_aa_share, -1.0, 1.0)`,
;;   - Computes continuous `upg-diff-norm` from upgrade advantage or counts,
;;   - Enforces zero passive fog-army discounting (`eff_believed_enemy_val >= visible_enemy_val`),
;;   - Replaces raw wall-clock scripting in slot 24 with intrinsic supply/tech/economic maturity,
;;   - Incorporates bilateral permanent worker/army/resource attrition when supplied.
(define (make-belief-consistent-goal-features
         #:race [race 'Terran]
         #:workers [workers-arg 'unset]
         #:ready-bases [ready-bases-arg 'unset]
         #:ready-geysers [ready-geysers 0]
         #:ideal-workers [ideal-workers #f]
         #:sat-ratio [sat-ratio #f]
         #:worker-cap-frac [worker-cap-frac #f]
         #:avail-min [avail-min 50.0]
         #:avail-gas [avail-gas 0.0]
         #:min-rate-sec [min-rate-sec #f]
         #:gas-rate-sec [gas-rate-sec #f]
         #:min-bank-sec [min-bank-sec #f]
         #:gas-bank-sec [gas-bank-sec #f]
         #:facility-drain-sec [facility-drain-sec #f]
         #:facility-drain-ratio [facility-drain-ratio #f]
         #:gas-drain-ratio [gas-drain-ratio #f]
         #:open-slots [open-slots #f]
         #:total-slots [total-slots #f]
         #:open-slot-frac [open-slot-frac #f]
         #:patch-depletion-urg [patch-depletion-urg 0.0]
         #:our-bases [our-bases 'unset]
         #:enemy-estimated-bases [enemy-estimated-bases #f]
         #:enemy-bases [enemy-bases #f]
         #:base-diff-norm [base-diff-norm #f]
         #:missing-addon-frac [missing-addon-frac 0.0]
         #:cheese-window-rem [cheese-window-rem 0.0]
         #:t2-ready [t2-ready-arg 'unset]
         #:t3-ready [t3-ready-arg 'unset]
         #:our-upgrade-count [our-upgrade-count #f]
         #:enemy-upgrade-count [enemy-upgrade-count #f]
         #:enemy-upgrade-advantage [enemy-upgrade-advantage #f]
         #:upg-diff-norm [upg-diff-norm #f]
         #:enemy-air-share [enemy-air-share 0.0]
         #:enemy-capital-air-count [enemy-capital-air-count #f]
         #:enemy-splash-share [enemy-splash-share #f]
         #:ally-aa-share [ally-aa-share 0.0]
         #:requires-anti-air? [requires-anti-air? #f]
         #:aa-deficit [aa-deficit #f]
         #:ally-army-supply [ally-army-supply 'unset]
         #:supply-used [supply-used 'unset]
         #:army-cap-frac [army-cap-frac #f]
         #:ally-army-val [ally-army-val 'unset]
         #:visible-enemy-val [visible-enemy-val 0.0]
         #:believed-enemy-val [believed-enemy-val #f]
         #:enemy-army-wiped? [enemy-army-wiped? #f]
         #:visible-log-parity [visible-log-parity #f]
         #:believed-log-parity [believed-log-parity #f]
         #:home-enemy-val [home-enemy-val 0.0]
         #:imminent-home-threat [imminent-home-threat #f]
         #:imminent-enemy-supply [imminent-enemy-supply 0.0]
         #:imminent-midmap-threat [imminent-midmap-threat #f]
         #:our-spike-eta-sec [our-spike-eta-sec #f]
         #:enemy-threat-eta-sec [enemy-threat-eta-sec #f]
         #:fund-wait-sec [fund-wait-sec #f]
         #:own-workers-lost [own-workers-lost #f]
         #:enemy-workers-killed [enemy-workers-killed #f]
         #:own-army-lost [own-army-lost #f]
         #:enemy-army-killed [enemy-army-killed #f]
         #:own-resources-lost [own-resources-lost #f]
         #:enemy-resources-lost [enemy-resources-lost #f]
         #:rolling-60s-trade-ratio [rolling-60s-trade-ratio #f]
         #:sim-commit-net-delta [sim-commit-net-delta #f]
         #:sim-retreat-net-delta [sim-retreat-net-delta #f]
         #:sim-cvar-net-delta [sim-cvar-net-delta #f]
         #:sim-commit-adv [sim-commit-adv #f]
         #:sim-survive-frac [sim-survive-frac #f]
         #:sim-cvar-survive-frac [sim-cvar-survive-frac #f]
         #:sim-pre-shot-loss-frac [sim-pre-shot-loss-frac 0.0]
         #:power-spike-active [power-spike-active 0.0]
         #:fog-staleness [fog-staleness 0.20]
         #:fog-sigma [fog-sigma #f]
         #:elapsed-sec [elapsed-sec #f]
         #:frame [frame #f]
         #:elapsed-game-phase [elapsed-game-phase #f])
  (define-values (has-attrition? net-wk-diff net-res-diff r60-ratio)
    (bilateral-attrition-metrics own-workers-lost enemy-workers-killed
                                 own-army-lost enemy-army-killed
                                 own-resources-lost enemy-resources-lost
                                 rolling-60s-trade-ratio))
  (define has-intrinsic-state?
    (or has-attrition?
        (not (eq? workers-arg 'unset))
        (not (eq? ready-bases-arg 'unset))
        (not (eq? our-bases 'unset))
        (not (eq? t2-ready-arg 'unset))
        (not (eq? t3-ready-arg 'unset))
        (not (eq? ally-army-supply 'unset))
        (not (eq? supply-used 'unset))
        (not (eq? ally-army-val 'unset))
        (real? sat-ratio)
        (real? worker-cap-frac)
        (real? army-cap-frac)
        (real? gas-drain-ratio)
        (real? our-spike-eta-sec)
        (real? enemy-threat-eta-sec)
        (real? fund-wait-sec)
        (real? enemy-splash-share)))
  (define workers (if (eq? workers-arg 'unset) 16.0 workers-arg)) ; physics: 16-worker 1-base mineral line default
  (define ready-bases (if (eq? ready-bases-arg 'unset) 1 ready-bases-arg))
  (define t2-ready (if (eq? t2-ready-arg 'unset) 0.0 t2-ready-arg))
  (define t3-ready (if (eq? t3-ready-arg 'unset) 0.0 t3-ready-arg))
  (define eff-ally-army-sup (if (eq? ally-army-supply 'unset) #f ally-army-supply))
  (define eff-supply-used (if (eq? supply-used 'unset) #f supply-used))
  (define eff-ally-army-val (if (eq? ally-army-val 'unset) #f ally-army-val))

  (define is-z (if (memq race '(Zerg zerg)) 1.0 0.0))
  (define is-t (if (memq race '(Terran terran)) 1.0 0.0))
  (define is-p (if (memq race '(Protoss protoss)) 1.0 0.0))
  (define w-fl (flmax 0.0 (->fl workers)))
  (define rb-fl (flmax 1.0 (->fl ready-bases)))
  (define rg-fl (flmax 0.0 (->fl ready-geysers)))
  (define idl-w
    (if (real? ideal-workers)
        (flmax 1.0 (->fl ideal-workers))
        (flmax 1.0 (fl+ (fl* 16.0 rb-fl) (fl* 3.0 rg-fl))))) ; physics: 16 mineral + 3 gas workers per base/geyser
  (define sat-fl
    (if (real? sat-ratio)
        (flclamp (->fl sat-ratio) 0.0 1.5)
        (flclamp (fl/ w-fl idl-w) 0.0 1.5)))
  (define w-cap
    (cond
      [(fl> is-z 0.5) 72.0] ; pro-data: 290-Pro LotV Zerg macro worker ceiling (median 67, hard cap 72)
      [(fl> is-p 0.5) 70.0] ; pro-data: 290-Pro LotV Protoss macro worker ceiling (median 66, hard cap 70..72)
      [else           66.0])) ; pro-data: 290-Pro LotV Terran macro worker ceiling (median 64, MULE-adjusted 66)
  (define w-cap-fl
    (if (real? worker-cap-frac)
        (flclamp (->fl worker-cap-frac) 0.0 1.2)
        (flclamp (fl/ w-fl w-cap) 0.0 1.2)))
  (define m-rate
    (if (real? min-rate-sec)
        (flmax 1.0 (->fl min-rate-sec))
        (flmax 3.5 (fl* 0.94 (flmin w-fl (fl* 16.0 rb-fl)))))) ; physics: ~0.94 M/s per saturated worker
  (define g-rate
    (if (real? gas-rate-sec)
        (flmax 0.5 (->fl gas-rate-sec))
        (flmax 1.0 (fl* 0.87 (flmin (flmax 0.0 (fl- w-fl 12.0)) (fl* 3.0 rg-fl)))))) ; physics: ~0.87 G/s per gas worker
  (define mb-fl
    (if (real? min-bank-sec)
        (flclamp (->fl min-bank-sec) 0.0 1.0)
        (flclamp (fltanh-safe (fl/ (flmax 0.0 (->fl avail-min)) (flmax 15.0 (fl* 20.0 m-rate)))) 0.0 1.0))) ; physics: 20s mineral horizon
  (define gb-fl
    (if (real? gas-bank-sec)
        (flclamp (->fl gas-bank-sec) 0.0 1.0)
        (flclamp (fltanh-safe (fl/ (flmax 0.0 (->fl avail-gas)) (flmax 10.0 (fl* 20.0 g-rate)))) 0.0 1.0))) ; physics: 20s gas horizon
  (define raw-drain-fl
    (cond
      [(real? facility-drain-ratio) (flclamp (->fl facility-drain-ratio) 0.0 1.0)]
      [(real? facility-drain-sec)
       (flclamp (fltanh-safe (fl/ (flmax 0.0 (->fl facility-drain-sec))
                                  (flmax 5.0 (fl+ m-rate g-rate))))
                0.0 1.0)]
      [else 0.45])) ; governor-param: neutral facility drain ratio fallback
  (define drain-fl
    (if (real? facility-drain-ratio)
        raw-drain-fl
        (let* ([gdr-lift
                (if (real? gas-drain-ratio)
                    (fl* 0.36 (fltanh-safe (flmax 0.0 (fl- (->fl gas-drain-ratio)
                                                           (fl+ 1.06 (fl* 0.50 gb-fl)))))) ; pro-data: GM p90=1.06 gas drain ridge
                    0.0)]
               [wait-lift
                (if (real? fund-wait-sec)
                    (fl* 0.20 (fltanh-safe (fl/ (flmax 0.0 (fl- (->fl fund-wait-sec) 12.0)) 25.0))) ; physics: >12s funding bottleneck
                    0.0)])
          (flclamp (fl+ raw-drain-fl (fl+ gdr-lift wait-lift)) 0.0 1.0))))
  (define open-fl
    (cond
      [(real? open-slot-frac) (flclamp (->fl open-slot-frac) 0.0 1.0)]
      [(and (real? open-slots) (real? total-slots))
       (flclamp (fl/ (flmax 0.0 (->fl open-slots)) (flmax 1.0 (->fl total-slots))) 0.0 1.0)]
      [else 0.25])) ; governor-param: neutral open-slot prior
  (define our-b-fl
    (if (real? our-bases) (flmax 1.0 (->fl our-bases)) rb-fl))
  (define en-est-b-fl
    (cond
      [(real? enemy-estimated-bases) (flmax 0.0 (->fl enemy-estimated-bases))]
      [(real? enemy-bases) (flmax 0.0 (->fl enemy-bases))]
      [else 1.0]))
  (define bd-fl
    (if (real? base-diff-norm)
        (flclamp (->fl base-diff-norm) -1.0 1.0)
        (let ([raw-bd (fl/ (fl- our-b-fl en-est-b-fl) 2.5)] ; governor-param: 2.5-base normalization scale
              [wk-bd  (if has-attrition?
                          (fl* 0.28 (fltanh-safe (fl/ net-wk-diff 10.0))) ; pro-data: 10-worker attrition lead ~0.28 base-diff shift
                          0.0)])
          (flclamp (fltanh-safe (fl+ raw-bd wk-bd)) -1.0 1.0))))
  (define t2-fl (flclamp (->bool-or-fl t2-ready) 0.0 1.0))
  (define t3-fl (flclamp (->bool-or-fl t3-ready) 0.0 1.0))
  (define ud-fl
    (cond
      [(real? upg-diff-norm) (flclamp (->fl upg-diff-norm) -1.0 1.0)]
      [(real? enemy-upgrade-advantage)
       (flclamp (fltanh-safe (fl/ (fl- 0.0 (->fl enemy-upgrade-advantage)) 2.0)) -1.0 1.0)] ; governor-param: 2-tier upgrade diff scale
      [(and (real? our-upgrade-count) (real? enemy-upgrade-count))
       (flclamp (fltanh-safe (fl/ (fl- (->fl our-upgrade-count) (->fl enemy-upgrade-count)) 2.0)) -1.0 1.0)]
      [else 0.0]))
  (define cap-air-floor
    (if (and (real? enemy-capital-air-count) (fl>= (->fl enemy-capital-air-count) 1.0)) ; pro-data: >= 1 capital air unit observed
        (flclamp (fl+ 0.38 (fl* 0.08 (->fl enemy-capital-air-count))) 0.38 0.92) ; pro-data: capital-air share floor
        0.0))
  (define eff-en-air
    (let ([raw-sh (flmax cap-air-floor (flclamp (->fl enemy-air-share) 0.0 1.0))])
      (if (and requires-anti-air? (fl< raw-sh 0.35))
          0.35 ; pro-data: scouted enemy air tech minimum air-share prior
          raw-sh)))
  (define eff-ally-aa (flclamp (->fl ally-aa-share) 0.0 1.0))
  (define aa-fl
    (if (real? aa-deficit)
        (flclamp (->fl aa-deficit) -1.0 1.0)
        (flclamp (fl- eff-en-air eff-ally-aa) -1.0 1.0)))
  (define army-sup-fl
    (cond
      [(real? eff-ally-army-sup) (flmax 0.0 (->fl eff-ally-army-sup))]
      [(real? eff-supply-used) (flmax 0.0 (fl- (->fl eff-supply-used) w-fl))]
      [else 0.0]))
  (define ac-fl
    (if (real? army-cap-frac)
        (flclamp (->fl army-cap-frac) 0.0 1.0)
        (let ([raw-ac (flclamp (fl/ army-sup-fl 120.0) 0.0 1.0)]) ; physics: 120 army supply maxout scale
          (if (and (real? eff-supply-used) (fl>= (->fl eff-supply-used) 165.0)) ; pro-data: >= 165 total supply near-maxout regime
              (flmax raw-ac (flclamp (fl/ (fl- (->fl eff-supply-used) 65.0) 125.0) 0.0 1.0)) ; physics: total supply cap saturation fraction
              raw-ac))))
  (define aval-fl
    (if (real? eff-ally-army-val)
        (flmax 0.0 (->fl eff-ally-army-val))
        (fl* 75.0 army-sup-fl))) ; physics: ~75 resource value per army supply
  (define remax-aval-fl
    (if (and (real? eff-supply-used)
             (fl>= (->fl eff-supply-used) 165.0) ; pro-data: >=165 near-maxout supply remax regime
             (or (fl> (->fl avail-min) 600.0) (fl> (->fl avail-gas) 250.0))) ; pro-data: >600M / >250G unspent remax reserve
        (let ([surplus-bank (fl+ (flmax 0.0 (fl- (->fl avail-min) 600.0))
                                 (fl* 1.5 (flmax 0.0 (fl- (->fl avail-gas) 250.0))))]) ; physics: mineral + 1.5*gas remax combat value
          (fl+ aval-fl (fl* 0.65 (flmin 3200.0 surplus-bank)))) ; physics: immediate remax wave combat value
        aval-fl))
  (define vval-fl (flmax 0.0 (->fl visible-enemy-val)))
  ;; Zero passive fog discount: believed enemy value is strictly >= visible enemy value
  (define bval-fl
    (if (real? believed-enemy-val)
        (flmax vval-fl (->fl believed-enemy-val))
        vval-fl))
  (define ht-est-pre
    (if (real? imminent-home-threat)
        (flclamp (->fl imminent-home-threat) 0.0 1.0)
        (let ([hv (flmax 0.0 (->fl home-enemy-val))])
          (if (fl<= hv 0.0)
              0.0
              (flclamp (fltanh-safe (fl/ hv (flmax 200.0 (fl+ (fl* 0.70 aval-fl) 150.0)))) 0.0 1.0)))))
  ;; Multi-base defender dispersion aligned with `squad-registry.rkt`
  (define extra-enemy-bases (flmax 0.0 (fl- en-est-b-fl our-b-fl)))
  (define contested-bval-fl
    (if (and (fl>= army-sup-fl 44.0) ; pro-data: >=44 supply cohesive timing army
             (fl>= our-b-fl 3.0) ; pro-data: >=3 established macro bases
             (fl< ht-est-pre 0.25) ; governor-param: <0.25 low home threat
             (fl> extra-enemy-bases 0.0)
             (fl>= remax-aval-fl (fl* 0.90 bval-fl))) ; pro-data: >=0.90x raw parity prevents outnumbered suicide
        (fl/ bval-fl (fl+ 1.0 (fl* 0.22 extra-enemy-bases))) ; physics: 0.22 per-base defender dispersion
        bval-fl))
  (define eff-aval-fl
    (if (fl>= remax-aval-fl (fl* 0.85 bval-fl)) remax-aval-fl aval-fl))
  (define sig-fl
    (if (real? fog-sigma)
        (flclamp (->fl fog-sigma) 0.0 1.0)
        0.0))
  (define cvar-w
    (flclamp (fl+ 0.20 (fl* 0.45 sig-fl)) 0.20 0.65)) ; governor-param: epistemic CVaR tail blend weight
  (define vp-fl
    (if (real? visible-log-parity)
        (flclamp (->fl visible-log-parity) -1.0 1.0)
        (let ([eff-vv (if (fl< contested-bval-fl bval-fl) (flmin vval-fl contested-bval-fl) vval-fl)])
          (flclamp (fltanh-safe (fllog (fl/ (fl+ eff-aval-fl 150.0) (fl+ eff-vv 150.0)))) -1.0 1.0)))) ; physics: smoothed visible log-parity
  (define raw-bp-fl
    (if (real? believed-log-parity)
        (flclamp (->fl believed-log-parity) -1.0 1.0)
        (flclamp (fltanh-safe (fllog (fl/ (fl+ eff-aval-fl 200.0) (fl+ contested-bval-fl 200.0)))) -1.0 1.0))) ; physics: smoothed believed log-parity
  (define bp-fl
    (if (and enemy-army-wiped? (fl>= aval-fl 600.0)) ; physics: >= 600 surviving army value after enemy wipe
        (flmax 0.55 raw-bp-fl) ; governor-param: post-wipe counter-push parity floor
        raw-bp-fl))
  (define ht-fl ht-est-pre)
  (define raw-mt-fl
    (if (real? imminent-midmap-threat)
        (flclamp (->fl imminent-midmap-threat) 0.0 1.0)
        (flclamp (fltanh-safe (fl/ (flmax 0.0 (->fl imminent-enemy-supply))
                                   (flmax 8.0 (fl+ army-sup-fl 4.0))))
                 0.0 1.0))) ; physics: reachable enemy supply vs standing army
  (define mt-fl
    (if (and (not (real? imminent-midmap-threat)) (real? enemy-threat-eta-sec))
        (flclamp (flmax raw-mt-fl
                        (fl* 0.50 (flexp (fl/ (fl- 0.0 (flmax 0.0 (fl- (->fl enemy-threat-eta-sec) 6.0))) 22.0)))) ; physics: forward reachability arrival urgency
                 0.0 1.0)
        raw-mt-fl))
  (define r60-bleed-floor
    (if (and has-attrition? (fl< r60-ratio 0.75)) ; pro-data: <0.75x rolling 60s trade bleed threshold
        (fl* 0.24 (flclamp (fl/ (fl- 0.75 r60-ratio) 0.55) 0.0 1.0)) ; physics: rolling attrition exposure floor
        0.0))
  (define pre-shot-fl
    (if (real? enemy-splash-share)
        (flclamp (flmax (flmax (->fl sim-pre-shot-loss-frac) r60-bleed-floor)
                        (fl* 0.42 (flclamp (->fl enemy-splash-share) 0.0 1.0))) ; physics: enemy AoE transit exposure floor
                 0.0 1.0)
        (flclamp (flmax (->fl sim-pre-shot-loss-frac) r60-bleed-floor) 0.0 1.0)))
  (define spike-fl
    (let ([raw-sp (flclamp (->bool-or-fl power-spike-active) 0.0 1.0)])
      (cond
        [(and (real? our-spike-eta-sec) (fl<= (->fl our-spike-eta-sec) 1.0)) ; physics: <=1s completed power spike
         (flmax raw-sp 1.0)]
        [else raw-sp])))
  (define staging-hold-drag
    (if (and (real? our-spike-eta-sec)
             (fl> (->fl our-spike-eta-sec) 1.0)
             (fl<= (->fl our-spike-eta-sec) 18.0) ; pro-data: <=18s imminent power-spike staging window
             (fl< ht-fl 0.20)) ; governor-param: low home threat allows pre-spike staging
        (fl* 0.18 (flexp (fl/ (fl- 0.0 (->fl our-spike-eta-sec)) 15.0))) ; physics: smooth pre-spike staging restraint
        0.0))
  (define attrition-commit-shift
    (if has-attrition?
        (fl+ (if (fl< r60-ratio 0.85) ; pro-data: <0.85x unfavorable rolling 60s trade circuit-breaker
                 (fl* -0.34 (flclamp (fl/ (fl- 0.85 r60-ratio) 0.65) 0.0 1.0)) ; governor-param: rolling bleed commit restraint
                 (fl* 0.14 (fltanh-safe (fl/ (fl- r60-ratio 1.15) 0.85)))) ; pro-data: >1.15x favorable rolling trade lift
             (fl* 0.12 (fltanh-safe (fl/ net-res-diff 1400.0)))) ; pro-data: net resources destroyed momentum
        0.0))
  (define sa-fl
    (cond
      [(real? sim-commit-adv) (flclamp (->fl sim-commit-adv) -1.0 1.0)]
      [(and (real? sim-commit-net-delta) (real? sim-retreat-net-delta))
       (define exp-net (->fl sim-commit-net-delta))
       (define eff-net
         (if (real? sim-cvar-net-delta)
             (fl+ (fl* (fl- 1.0 cvar-w) exp-net)
                  (fl* cvar-w (->fl sim-cvar-net-delta)))
             exp-net))
       (flclamp (fl+ (fl- (fltanh-safe (fl/ (fl- eff-net (->fl sim-retreat-net-delta))
                                            (flmax 250.0 aval-fl)))
                          staging-hold-drag)
                     attrition-commit-shift)
                -1.0 1.0)]
      [else
       (define risk-bval (fl* contested-bval-fl (fl+ 1.0 (fl* 0.18 sig-fl)))) ; governor-param: epistemic fog overhang prior
       (flclamp (fl+ (fl- (fltanh-safe (fl/ (fl- eff-aval-fl risk-bval)
                                            (flmax 250.0 (fl+ eff-aval-fl (fl* 0.50 risk-bval)))))
                          staging-hold-drag)
                     attrition-commit-shift)
                -1.0 1.0)])) ; physics: belief-consistent net combat value proxy
  (define ss-fl
    (cond
      [(and (real? sim-survive-frac) (real? sim-cvar-survive-frac))
       (flclamp (fl+ (fl* (fl- 1.0 cvar-w) (->fl sim-survive-frac))
                     (fl* cvar-w (->fl sim-cvar-survive-frac)))
                0.0 1.0)]
      [(real? sim-survive-frac)
       (flclamp (->fl sim-survive-frac) 0.0 1.0)]
      [else
       (flclamp (fl/ (fl+ aval-fl 150.0) (fl+ aval-fl bval-fl 150.0)) 0.0 1.0)])) ; physics: belief-consistent survival fraction
  (define eff-stale-fl
    (flclamp (flmax (->fl fog-staleness) (fl* 0.65 sig-fl)) 0.0 1.0)) ; governor-param: epistemic fog-sigma coupling
  (define phase-fl
    (cond
      [(real? elapsed-game-phase) (flclamp (->fl elapsed-game-phase) 0.0 1.0)]
      [has-intrinsic-state?
       (compute-intrinsic-game-maturity
        #:worker-cap-frac w-cap-fl
        #:army-cap-frac ac-fl
        #:our-bases our-b-fl
        #:t2-ready t2-fl
        #:t3-ready t3-fl
        #:gas-drain-ratio gas-drain-ratio
        #:our-spike-eta-sec our-spike-eta-sec
        #:enemy-threat-eta-sec enemy-threat-eta-sec
        #:fund-wait-sec fund-wait-sec)]
      [(real? elapsed-sec) (flclamp (fl/ (flmax 0.0 (->fl elapsed-sec)) 720.0) 0.0 1.0)] ; pro-data: 720s fallback when zero intrinsic args supplied
      [(real? frame) (flclamp (fl/ (fl/ (flmax 0.0 (->fl frame)) 22.4) 720.0) 0.0 1.0)] ; physics: 22.4 Faster fps
      [else 0.35])) ; governor-param: neutral maturity fallback
  (goal-features
   sat-fl
   w-cap-fl
   mb-fl
   gb-fl
   drain-fl
   open-fl
   (flclamp (->fl patch-depletion-urg) 0.0 1.0)
   bd-fl
   (flclamp (->fl missing-addon-frac) 0.0 1.0)
   (flclamp (->fl cheese-window-rem) 0.0 1.0)
   t2-fl
   t3-fl
   ud-fl
   aa-fl
   ac-fl
   vp-fl
   bp-fl
   ht-fl
   mt-fl
   sa-fl
   ss-fl
   pre-shot-fl
   spike-fl
   eff-stale-fl
   phase-fl
   is-z
   is-t
   is-p))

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

(define cortex-h1-cell (make-thread-cell #f))
(define cortex-h2-cell (make-thread-cell #f))

;; Forward pass: y = sigmoid(W_prior * x + b_prior + W3 * gelu(W2 * gelu(W1 * x + b1) + b2) + b3)
;; Architecture: 28 -> 32 -> 32 -> 10 pure fixnum + flvector operations (< 0.008 ms/call).
(define (evaluate-goal-cortex-flvec x-in)
  (define x
    (if (and (flvector? x-in) (fx>= (flvector-length x-in) GOAL-FEATURE-DIM))
        x-in
        (goal-features->flvector x-in)))
  (define h1
    (or (thread-cell-ref cortex-h1-cell)
        (let ([v (make-flvector GOAL-HIDDEN1-DIM 0.0)])
          (thread-cell-set! cortex-h1-cell v)
          v)))
  (let loop-i ([i 0] [row 0])
    (when (unsafe-fx< i GOAL-HIDDEN1-DIM)
      (let loop-j ([j 0] [acc (unsafe-flvector-ref GOAL-B1 i)])
        (if (unsafe-fx< j GOAL-FEATURE-DIM)
            (loop-j (unsafe-fx+ j 1)
                    (unsafe-fl+ acc (unsafe-fl* (unsafe-flvector-ref GOAL-W1 (unsafe-fx+ row j))
                                                (unsafe-flvector-ref x j))))
            (unsafe-flvector-set! h1 i (flgelu acc))))
      (loop-i (unsafe-fx+ i 1) (unsafe-fx+ row GOAL-FEATURE-DIM))))
  (define h2
    (or (thread-cell-ref cortex-h2-cell)
        (let ([v (make-flvector GOAL-HIDDEN2-DIM 0.0)])
          (thread-cell-set! cortex-h2-cell v)
          v)))
  (let loop-i ([i 0] [row 0])
    (when (unsafe-fx< i GOAL-HIDDEN2-DIM)
      (let loop-j ([j 0] [acc (unsafe-flvector-ref GOAL-B2 i)])
        (if (unsafe-fx< j GOAL-HIDDEN1-DIM)
            (loop-j (unsafe-fx+ j 1)
                    (unsafe-fl+ acc (unsafe-fl* (unsafe-flvector-ref GOAL-W2 (unsafe-fx+ row j))
                                                (unsafe-flvector-ref h1 j))))
            (unsafe-flvector-set! h2 i (flgelu acc))))
      (loop-i (unsafe-fx+ i 1) (unsafe-fx+ row GOAL-HIDDEN1-DIM))))
  (define out (make-flvector GOAL-HEAD-DIM 0.0))
  (let loop-k ([k 0] [p-row 0] [r-row 0])
    (when (unsafe-fx< k GOAL-HEAD-DIM)
      (define prior-z
        (let loop-j ([j 0] [acc (unsafe-flvector-ref GOAL-B-PRIOR k)])
          (if (unsafe-fx< j GOAL-FEATURE-DIM)
              (loop-j (unsafe-fx+ j 1)
                      (unsafe-fl+ acc (unsafe-fl* (unsafe-flvector-ref GOAL-W-PRIOR (unsafe-fx+ p-row j))
                                                  (unsafe-flvector-ref x j))))
              acc)))
      (define res-z
        (let loop-j ([j 0] [acc (unsafe-flvector-ref GOAL-B3 k)])
          (if (unsafe-fx< j GOAL-HIDDEN2-DIM)
              (loop-j (unsafe-fx+ j 1)
                      (unsafe-fl+ acc (unsafe-fl* (unsafe-flvector-ref GOAL-W3 (unsafe-fx+ r-row j))
                                                  (unsafe-flvector-ref h2 j))))
              acc)))
      (unsafe-flvector-set! out k (flsigmoid (unsafe-fl+ prior-z res-z)))
      (loop-k (unsafe-fx+ k 1)
              (unsafe-fx+ p-row GOAL-FEATURE-DIM)
              (unsafe-fx+ r-row GOAL-HIDDEN2-DIM))))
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

;; Learned IQ-Learn Pro State Potential `Phi_theta(x) -> flonum` in `[-1.0, 1.0]`.
;; Architecture: 28 -> 24 -> 1 GELU MLP + utilized-power physical prior (< 0.002 ms/call).
;; Grounded in utilized economic, army, and upgrade power (penalizing un-fed empty facility bloat
;; and capturing smooth LotV patch saturation concavity & Vespene bottleneck liquidity).
(define (evaluate-pro-state-potential feats
                                      #:gas-drain-ratio [gas-drain-ratio #f]
                                      #:own-workers-lost [own-workers-lost #f]
                                      #:enemy-workers-killed [enemy-workers-killed #f]
                                      #:own-army-lost [own-army-lost #f]
                                      #:enemy-army-killed [enemy-army-killed #f]
                                      #:own-resources-lost [own-resources-lost #f]
                                      #:enemy-resources-lost [enemy-resources-lost #f]
                                      #:rolling-60s-trade-ratio [rolling-60s-trade-ratio #f])
  (define x
    (if (and (flvector? feats) (fx= (flvector-length feats) GOAL-FEATURE-DIM))
        feats
        (goal-features->flvector feats)))
  (define prior-z
    (let loop-j ([j 0] [acc GOAL-PHI-B-PRIOR])
      (if (fx< j GOAL-FEATURE-DIM)
          (loop-j (fx+ j 1)
                  (fl+ acc (fl* (flvector-ref GOAL-PHI-W-PRIOR j)
                                (flvector-ref x j))))
          acc)))
  (define res-z
    (let loop-i ([i 0] [row 0] [acc GOAL-PHI-B2])
      (if (fx< i GOAL-PHI-HIDDEN-DIM)
          (let ([h-i
                 (let loop-j ([j 0] [s (flvector-ref GOAL-PHI-B1 i)])
                   (if (fx< j GOAL-FEATURE-DIM)
                       (loop-j (fx+ j 1)
                               (fl+ s (fl* (flvector-ref GOAL-PHI-W1 (fx+ row j))
                                           (flvector-ref x j))))
                       (flgelu s)))])
            (loop-i (fx+ i 1)
                    (fx+ row GOAL-FEATURE-DIM)
                    (fl+ acc (fl* (flvector-ref GOAL-PHI-W2 i) h-i))))
          acc)))
  (define sat-ex (flmax 0.0 (fl- (flvector-ref x 0) 0.96))) ; physics: LotV 16-worker optimal patch saturation knee
  (define cap-ex (flmax 0.0 (fl- (flvector-ref x 1) 0.92))) ; pro-data: macro worker-cap saturation knee
  (define oversat-drag
    (fl+ (fl* 0.85 (fl* sat-ex sat-ex))   ; physics: 3rd-worker patch diminishing-returns curvature
         (fl* 0.75 (fl* cap-ex cap-ex)))) ; physics: 200-supply combat crowd-out curvature
  (define mb (flvector-ref x 2))
  (define gb (flvector-ref x 3))
  (define gas-need
    (fl+ (fl* 0.28 (flmax 0.0 (fl- 1.0 (flvector-ref x 10)))) ; physics: missing T2 Vespene unlock urgency
         (fl+ (fl* 0.34 (flmax 0.0 (flvector-ref x 13)))      ; physics: AA-deficit Vespene unlock urgency
              (fl* 0.24 (flmax 0.0 (fl- 0.0 (flvector-ref x 12))))))) ; physics: upgrade-deficit Vespene urgency
  (define gas-liq-bonus (fl* gas-need (fl* gb (fl- 1.0 (fl* 0.35 gb))))) ; physics: concave Vespene liquidity utility
  (define mb-ex (flmax 0.0 (fl- mb 0.55))) ; pro-data: unspent mineral bank stall threshold
  (define hoard-drag (fl* 0.16 (fl* (fl* mb-ex mb-ex) (fl- 1.0 gb)))) ; physics: gas-starved mineral hoard drag
  (define unfed-fac-drag
    (if (real? gas-drain-ratio)
        (let ([g-excess (flmax 0.0 (fl- (->fl gas-drain-ratio) (fl+ 1.06 (fl* 0.60 gb))))]) ; pro-data: GM p90=1.06 gas drain ridge
          (fl* 0.20 (fl* (fltanh-safe g-excess) (fl- 1.0 (fl* 0.70 gb))))) ; physics: gas-starved idle facility drag
        0.0))
  (define-values (has-attr? net-wk net-res r60)
    (bilateral-attrition-metrics own-workers-lost enemy-workers-killed
                                 own-army-lost enemy-army-killed
                                 own-resources-lost enemy-resources-lost
                                 rolling-60s-trade-ratio))
  (define attrition-z
    (if has-attr?
        (fl+ (fl* 0.22 (fltanh-safe (fl/ net-wk 8.0)))       ; pro-data: 8-worker net attrition potential gain
             (fl+ (fl* 0.28 (fltanh-safe (fl/ net-res 1400.0))) ; pro-data: 1400-resource net trade potential gain
                  (fl* 0.14 (fltanh-safe (fllog (flclamp r60 0.15 6.0)))))) ; physics: log-trade-ratio momentum
        0.0))
  (fltanh-safe (fl- (fl+ (fl+ (fl+ prior-z res-z) gas-liq-bonus) attrition-z)
                    (fl+ oversat-drag (fl+ hoard-drag unfed-fac-drag)))))

;; Exact single-pass analytical shadow-price vector `dPhi/d(workers, min_bank, gas_bank, tech, army_parity)`
;; returned as a 5-element flvector (< 0.003 ms/call).
(define (evaluate-pro-shadow-prices-flvec feats #:eps [_eps-arg 0.05])
  (define x
    (if (and (flvector? feats) (fx= (flvector-length feats) GOAL-FEATURE-DIM))
        feats
        (goal-features->flvector feats)))
  (define prior-z
    (let loop-j ([j 0] [acc GOAL-PHI-B-PRIOR])
      (if (fx< j GOAL-FEATURE-DIM)
          (loop-j (fx+ j 1)
                  (fl+ acc (fl* (flvector-ref GOAL-PHI-W-PRIOR j)
                                (flvector-ref x j))))
          acc)))
  (define h-grad (make-flvector GOAL-PHI-HIDDEN-DIM 0.0))
  (define res-z
    (let loop-i ([i 0] [row 0] [acc GOAL-PHI-B2])
      (if (fx< i GOAL-PHI-HIDDEN-DIM)
          (let ([s (let loop-j ([j 0] [u (flvector-ref GOAL-PHI-B1 i)])
                     (if (fx< j GOAL-FEATURE-DIM)
                         (loop-j (fx+ j 1)
                                 (fl+ u (fl* (flvector-ref GOAL-PHI-W1 (fx+ row j))
                                             (flvector-ref x j))))
                         u))])
            (define w2i (flvector-ref GOAL-PHI-W2 i))
            (flvector-set! h-grad i (fl* w2i (flgelu-grad s)))
            (loop-i (fx+ i 1)
                    (fx+ row GOAL-FEATURE-DIM)
                    (fl+ acc (fl* w2i (flgelu s)))))
          acc)))
  (define s0 (flvector-ref x 0))
  (define c0 (flvector-ref x 1))
  (define mb (flvector-ref x 2))
  (define gb (flvector-ref x 3))
  (define t2 (flvector-ref x 10))
  (define ud (flvector-ref x 12))
  (define aad (flvector-ref x 13))
  (define sat-ex (flmax 0.0 (fl- s0 0.96))) ; physics: LotV 16-worker optimal patch saturation knee
  (define cap-ex (flmax 0.0 (fl- c0 0.92))) ; pro-data: macro worker-cap saturation knee
  (define oversat-drag
    (fl+ (fl* 0.85 (fl* sat-ex sat-ex))   ; physics: 3rd-worker patch diminishing-returns curvature
         (fl* 0.75 (fl* cap-ex cap-ex)))) ; physics: 200-supply combat crowd-out curvature
  (define gas-need
    (fl+ (fl* 0.28 (flmax 0.0 (fl- 1.0 t2)))  ; physics: missing T2 Vespene unlock urgency
         (fl+ (fl* 0.34 (flmax 0.0 aad))      ; physics: AA-deficit Vespene unlock urgency
              (fl* 0.24 (flmax 0.0 (fl- 0.0 ud)))))) ; physics: upgrade-deficit Vespene urgency
  (define gas-liq-bonus (fl* gas-need (fl* gb (fl- 1.0 (fl* 0.35 gb))))) ; physics: concave Vespene liquidity utility
  (define mb-ex (flmax 0.0 (fl- mb 0.55))) ; pro-data: unspent mineral bank stall threshold
  (define hoard-drag (fl* 0.16 (fl* (fl* mb-ex mb-ex) (fl- 1.0 gb)))) ; physics: gas-starved mineral hoard drag
  (define z-tot (fl- (fl+ (fl+ prior-z res-z) gas-liq-bonus) (fl+ oversat-drag hoard-drag)))
  (define phi (fltanh-safe z-tot))
  (define sech2 (fl- 1.0 (fl* phi phi)))

  ;; Exact partial derivative d(prior-z + res-z)/dx_j for coordinate j
  (define (dz-mlp j)
    (let loop-i ([i 0] [col j] [acc (flvector-ref GOAL-PHI-W-PRIOR j)])
      (if (fx< i GOAL-PHI-HIDDEN-DIM)
          (loop-i (fx+ i 1)
                  (fx+ col GOAL-FEATURE-DIM)
                  (fl+ acc (fl* (flvector-ref h-grad i)
                                (flvector-ref GOAL-PHI-W1 col))))
          acc)))

  (define dz-s0 (fl- (dz-mlp 0) (fl* 1.70 sat-ex))) ; physics: d/ds[-0.85 * max(0, s - 0.96)^2]
  (define dz-c0 (fl- (dz-mlp 1) (fl* 1.50 cap-ex))) ; physics: d/dc[-0.75 * max(0, c - 0.92)^2]
  (define dw (fl* sech2 (fl+ dz-s0 (fl* 0.65 dz-c0)))) ; physics: worker-cap coupling per saturation unit

  (define dz-mb (fl- (dz-mlp 2) (fl* 0.32 (fl* mb-ex (fl- 1.0 gb))))) ; physics: d/dmb[-0.16 * mb_ex^2 * (1 - gb)]
  (define dmb (fl* sech2 dz-mb))

  (define dz-gb
    (fl+ (dz-mlp 3)
         (fl+ (fl* gas-need (fl- 1.0 (fl* 0.70 gb))) ; physics: d/dgb[gas_need * gb * (1 - 0.35 * gb)]
              (fl* 0.16 (fl* mb-ex mb-ex)))))        ; physics: Vespene relief of mineral hoard drag
  (define dgb (fl* sech2 dz-gb))

  (define g-b-fac (fl* gb (fl- 1.0 (fl* 0.35 gb)))) ; physics: Vespene liquidity factor
  (define dz-t2 (fl- (dz-mlp 10) (if (fl< t2 1.0) (fl* 0.28 g-b-fac) 0.0))) ; physics: T2 completion reduces Vespene urgency
  (define dz-t3 (dz-mlp 11))
  (define dz-ud (fl- (dz-mlp 12) (if (fl< ud 0.0) (fl* 0.24 g-b-fac) 0.0))) ; physics: upgrade parity reduces Vespene urgency
  (define dtc (fl* sech2 (fl/ (fl+ dz-t2 (fl+ dz-t3 dz-ud)) 3.0))) ; physics: 3-coordinate tech/upgrade mean

  (define dz-ac (dz-mlp 14))
  (define dz-vp (dz-mlp 15))
  (define dz-bp (dz-mlp 16))
  (define dz-sa (dz-mlp 19))
  (define dap (fl* sech2 (fl+ (fl* 0.60 dz-ac) (fl+ dz-vp (fl+ dz-bp dz-sa))))) ; physics: army supply + log-parity directional derivative

  (flvector dw dmb dgb dtc dap))

;; Returns `(hasheq 'workers ... 'min-bank ... 'gas-bank ... 'tech ... 'army-parity ...)` (< 0.008 ms/call).
(define (evaluate-pro-shadow-prices feats #:eps [eps-arg 0.05])
  (define sv (evaluate-pro-shadow-prices-flvec feats #:eps eps-arg))
  (hasheq 'workers (flvector-ref sv 0)
          'min-bank (flvector-ref sv 1)
          'gas-bank (flvector-ref sv 2)
          'tech (flvector-ref sv 3)
          'army-parity (flvector-ref sv 4)))

;;Smooth continuous fraction in [0.0, 1.0] for Zerg shared Larva worker allocation:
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

;; Continuous neural tactical drive `d = g_push - g_hold` in `[-1.0, +1.0]`.
(define (goal-tactical-drive acts-or-drive)
  (cond
    [(real? acts-or-drive)
     (flclamp (->fl acts-or-drive) -1.0 1.0)]
    [(flvector? acts-or-drive)
     (flclamp (fl- (flvector-ref acts-or-drive 6) (flvector-ref acts-or-drive 7)) -1.0 1.0)]
    [(goal-activations? acts-or-drive)
     (flclamp (fl- (->fl (goal-activations-push acts-or-drive))
                   (->fl (goal-activations-hold acts-or-drive)))
              -1.0 1.0)]
    [else 0.0]))

;; Continuous neural->stochastic CVaR / tail risk-aversion weight:
;; `lambda_risk(d) = clamp(0.85 - 0.70 * d, 0.10, 1.0)`.
(define (goal-tactical-risk-weight acts-or-drive)
  (define d (goal-tactical-drive acts-or-drive))
  (flclamp (fl- 0.85 (fl* 0.70 d)) 0.10 1.0)) ; governor-param: smooth linear neural risk-aversion schedule

;; Exact Boltzmann log-odds helper `z_k = ln(y_k / (1 - y_k))`.
(define (fl-safe-logit y)
  (define yc (flclamp (->fl y) 1e-6 0.999999)) ; physics: probability clamping guard
  (fllog (fl/ yc (fl- 1.0 yc))))

;; Conserved 6-way Macro Resource-Flow Simplex:
;;   `#(w-workers w-expand w-army w-primary-infra w-tech-infra w-tech-upgrades)`
;; summing strictly to `1.0`, incorporating continuous Vespene-stoichiometry feasibility
;; damping on `w-tech-infra` and `w-tech-upgrades` when `gas_drain_ratio` approaches saturation.
(define (goal-flow-simplex feats-or-acts
                           #:features [features #f]
                           #:gas-drain-ratio [gas-drain-ratio #f]
                           #:min-drain-ratio [min-drain-ratio #f]
                           #:gas-bank-sec [gas-bank-sec #f]
                           #:min-bank-sec [min-bank-sec #f]
                           #:own-workers-lost [own-workers-lost #f]
                           #:enemy-workers-killed [enemy-workers-killed #f]
                           #:own-army-lost [own-army-lost #f]
                           #:enemy-army-killed [enemy-army-killed #f]
                           #:own-resources-lost [own-resources-lost #f]
                           #:enemy-resources-lost [enemy-resources-lost #f]
                           #:rolling-60s-trade-ratio [rolling-60s-trade-ratio #f]
                           #:temperature [temperature 1.0])
  (define inv-tau (fl/ 1.0 (flmax 0.05 (->fl temperature)))) ; governor-param: minimum Boltzmann temperature
  (define x-opt
    (cond
      [(goal-features? features) (goal-features->flvector features)]
      [(and (flvector? features) (fx= (flvector-length features) GOAL-FEATURE-DIM)) features]
      [(goal-features? feats-or-acts) (goal-features->flvector feats-or-acts)]
      [(and (flvector? feats-or-acts) (fx= (flvector-length feats-or-acts) GOAL-FEATURE-DIM)) feats-or-acts]
      [else #f]))
  (define-values (y0 y1 y2 y3 y4 y5)
    (cond
      [(goal-activations? feats-or-acts)
       (values (goal-activations-workers feats-or-acts)
               (goal-activations-expand feats-or-acts)
               (goal-activations-tech feats-or-acts)
               (goal-activations-upgrades feats-or-acts)
               (goal-activations-infra feats-or-acts)
               (goal-activations-army feats-or-acts))]
      [(and (flvector? feats-or-acts) (fx= (flvector-length feats-or-acts) GOAL-HEAD-DIM))
       (values (flvector-ref feats-or-acts 0)
               (flvector-ref feats-or-acts 1)
               (flvector-ref feats-or-acts 2)
               (flvector-ref feats-or-acts 3)
               (flvector-ref feats-or-acts 4)
               (flvector-ref feats-or-acts 5))]
      [x-opt
       (define yv (evaluate-goal-cortex-flvec x-opt))
       (values (flvector-ref yv 0) (flvector-ref yv 1) (flvector-ref yv 2)
               (flvector-ref yv 3) (flvector-ref yv 4) (flvector-ref yv 5))]
      [else (values 0.5 0.5 0.5 0.5 0.5 0.5)]))

  (define b-min
    (cond [(real? min-bank-sec) (flclamp (->fl min-bank-sec) 0.0 1.0)]
          [x-opt (flvector-ref x-opt 2)]
          [else 0.30])) ; governor-param: neutral mineral bank prior
  (define b-gas
    (cond [(real? gas-bank-sec) (flclamp (->fl gas-bank-sec) 0.0 1.0)]
          [x-opt (flvector-ref x-opt 3)]
          [else 0.30])) ; governor-param: neutral gas bank prior
  (define dr-tot
    (if x-opt (flvector-ref x-opt 4) 0.45)) ; governor-param: neutral facility drain prior
  (define rho-g
    (if (real? gas-drain-ratio)
        (flmax 0.0 (->fl gas-drain-ratio))
        (fl* 1.65 (fl* dr-tot (fl- 1.0 (fl* 0.55 b-gas)))))) ; physics: implied Vespene load from facility drain
  (define rho-m
    (if (real? min-drain-ratio)
        (flmax 0.0 (->fl min-drain-ratio))
        (fl* 1.45 dr-tot))) ; physics: implied mineral load from facility drain

  ;; Continuous Vespene-stoichiometry feasibility factor grounded in GM Pro ridge (p90 = 1.06..1.51)
  (define g-cap (fl+ 0.95 (fl* 0.65 b-gas))) ; pro-data: GM sustainable tech-gas drain ceiling + gas bank headroom
  (define xi-g (flmax 0.0 (fl- rho-g g-cap)))
  (define liq-g
    (fl+ 0.22 (fl* 0.78 (fltanh-safe (fl+ (fl* 3.20 b-gas) ; physics: liquid Vespene reserve factor
                                          (fl* 0.85 (flmax 0.0 (fl- 1.15 rho-g)))))))) ; pro-data: GM p90 Vespene headroom
  (define phi-tech-inf (flclamp (fl* (flexp (fl* -2.35 xi-g)) liq-g) 0.002 1.0)) ; physics: stoichiometric tech-infra damping
  (define phi-tech-upg (flclamp (fl* (flexp (fl* -1.75 xi-g)) (fl+ 0.25 (fl* 0.75 liq-g))) 0.005 1.0)) ; physics: stoichiometric upgrade damping
  (define gas-tight (fl- 1.0 phi-tech-inf))
  (define xi-m (flmax 0.0 (fl- rho-m (fl+ 1.25 (fl* 0.55 b-min))))) ; pro-data: GM p90=1.44 mineral drain ridge
  (define phi-prim-m (flexp (fl* -1.10 xi-m))) ; physics: mineral-drain saturation temper on primary infra

  (define-values (has-attr? net-wk net-res r60)
    (bilateral-attrition-metrics own-workers-lost enemy-workers-killed
                                 own-army-lost enemy-army-killed
                                 own-resources-lost enemy-resources-lost
                                 rolling-60s-trade-ratio))
  ;; Bilateral Attrition Flow Multipliers (1.0 when kwargs omitted):
  ;; - Economic lead consolidation (`net_wk >= 4` or `net_res >= 400`) lifts expand + upgrades + feasible tech
  ;; - Worker deficit (`net_wk <= -4`) lifts worker replenishment + defensive army
  ;; - Rolling bleed (`r60 < 0.70` or `net_res <= -500`) shifts primary-infra into equalizer tech/upgrades + army
  (define econ-lead
    (if has-attr?
        (flclamp (fl+ (fl* 0.55 (fltanh-safe (fl/ (flmax 0.0 net-wk) 6.0)))      ; pro-data: +6 worker kill consolidation
                      (fl* 0.45 (fltanh-safe (fl/ (flmax 0.0 net-res) 800.0))))  ; pro-data: +800 resource trade lead
                 0.0 1.0)
        0.0))
  (define wk-deficit
    (if has-attr?
        (flclamp (fltanh-safe (fl/ (flmax 0.0 (fl- 0.0 net-wk)) 6.0)) 0.0 1.0) ; pro-data: 6-worker deficit replenishment
        0.0))
  (define rolling-bleed
    (if has-attr?
        (flclamp (flmax (fl/ (flmax 0.0 (fl- 0.75 r60)) 0.55)                   ; pro-data: <0.75x rolling 60s trade bleed
                        (fl* 0.65 (fltanh-safe (fl/ (flmax 0.0 (fl- 0.0 (fl+ net-res 350.0))) 900.0)))) ; pro-data: <-350 resource comeback deficit
                 0.0 1.0)
        0.0))

  (define z0 (fl* inv-tau (fl-safe-logit y0)))
  (define z1 (fl* inv-tau (fl-safe-logit y1)))
  (define z2 (fl* inv-tau (fl-safe-logit y2)))
  (define z3 (fl* inv-tau (fl-safe-logit y3)))
  (define z4 (fl* inv-tau (fl-safe-logit y4)))
  (define z5 (fl* inv-tau (fl-safe-logit y5)))
  (define z-tinf (fl+ (fl* 0.55 z2) (fl* 0.45 z4))) ; governor-param: tech + infra log-odds blend for tech facilities
  (define z-tupg (fl+ (fl* 0.30 z2) (fl* 0.70 z3))) ; governor-param: tech + upgrades log-odds blend for research
  (define zmax
    (flmax (flmax (flmax z0 z1) (flmax z4 z5))
           (flmax z-tinf z-tupg)))

  (define m0 (fl* (flexp (flclamp (fl- z0 zmax) -40.0 0.0)) ; physics: log-sum-exp underflow guard
                  (fl+ 1.0 (fl* 0.55 wk-deficit))))         ; pro-data: worker replenishment boost on worker loss
  (define m1 (fl* (flexp (flclamp (fl- z1 zmax) -40.0 0.0))
                  (fl* (fl+ 1.0 (fl* 0.35 (fl* b-min gas-tight))) ; physics: mineral surplus expansion routing
                       (fl+ 1.0 (fl* 0.40 econ-lead)))))          ; pro-data: economic lead safe expansion consolidation
  (define m2 (fl* (flexp (flclamp (fl- z5 zmax) -40.0 0.0))
                  (fl* (fl+ 1.0 (fl* 0.50 gas-tight))             ; physics: gas-tight immediate army routing
                       (fl+ 1.0 (fl* 0.25 (flmax wk-deficit rolling-bleed)))))) ; pro-data: defensive army floor during recovery
  (define m3 (fl* (flexp (flclamp (fl- z4 zmax) -40.0 0.0))
                  (fl* (fl- 1.0 (fl* 0.45 rolling-bleed))         ; pro-data: curb un-upgraded primary-infra spam during bleed
                       (fl* phi-prim-m (fl+ 0.50 (fl* 0.75 (fl* b-min (fl+ 0.40 (fl* 0.60 gas-tight))))))))) ; physics: mineral-fed primary share
  (define m4 (fl* phi-tech-inf
                  (fl* (flexp (flclamp (fl- z-tinf zmax) -40.0 0.0))
                       (fl+ 1.0 (fl+ (fl* 0.28 econ-lead) (fl* 0.35 rolling-bleed)))))) ; pro-data: equalizer splash/tech unlock
  (define m5 (fl* phi-tech-upg
                  (fl* (flexp (flclamp (fl- z-tupg zmax) -40.0 0.0))
                       (fl+ 1.0 (fl+ (fl* 0.42 econ-lead) (fl* 0.38 rolling-bleed)))))) ; pro-data: GM upgrade surge on lead or comeback

  (define msum (flmax 1e-12 (fl+ (fl+ m0 m1) (fl+ (fl+ m2 m3) (fl+ m4 m5))))) ; physics: simplex normalization guard
  (define out
    (flvector (fl/ m0 msum) (fl/ m1 msum) (fl/ m2 msum)
              (fl/ m3 msum) (fl/ m4 msum) (fl/ m5 msum)))
  ;; Exact 0-ULP IEEE-754 left-to-right sum conservation
  (define best-idx
    (let loop ([i 1] [bi 0] [bv (flvector-ref out 0)])
      (if (fx< i 6)
          (let ([vi (flvector-ref out i)])
            (if (fl> vi bv) (loop (fx+ i 1) i vi) (loop (fx+ i 1) bi bv)))
          bi)))
  (define raw-sum6
    (fl+ (fl+ (fl+ (fl+ (fl+ (flvector-ref out 0) (flvector-ref out 1))
                        (flvector-ref out 2))
                   (flvector-ref out 3))
              (flvector-ref out 4))
         (flvector-ref out 5)))
  (flvector-set! out best-idx (flmax 0.0 (fl- (flvector-ref out best-idx) (fl- raw-sum6 1.0))))
  out)

;; Conserved 3-way Main-Army Posture Simplex + Multi-Prong Cohort Share:
;;   `#(p-push p-hold p-retreat multiprong-frac)`
;; where `p-push + p-hold + p-retreat == 1.0` and `multiprong-frac` in `[0.0, 1.0]`.
(define (goal-posture-simplex feats-or-acts
                              #:own-workers-lost [own-workers-lost #f]
                              #:enemy-workers-killed [enemy-workers-killed #f]
                              #:own-army-lost [own-army-lost #f]
                              #:enemy-army-killed [enemy-army-killed #f]
                              #:own-resources-lost [own-resources-lost #f]
                              #:enemy-resources-lost [enemy-resources-lost #f]
                              #:rolling-60s-trade-ratio [rolling-60s-trade-ratio #f]
                              #:temperature [temperature 1.0])
  (define inv-tau (fl/ 1.0 (flmax 0.05 (->fl temperature)))) ; governor-param: minimum Boltzmann temperature
  (define-values (y-push y-hold y-ret y-swp)
    (cond
      [(goal-activations? feats-or-acts)
       (values (goal-activations-push feats-or-acts)
               (goal-activations-hold feats-or-acts)
               (goal-activations-retreat feats-or-acts)
               (goal-activations-sweep feats-or-acts))]
      [(and (flvector? feats-or-acts) (fx= (flvector-length feats-or-acts) GOAL-HEAD-DIM))
       (values (flvector-ref feats-or-acts 6)
               (flvector-ref feats-or-acts 7)
               (flvector-ref feats-or-acts 8)
               (flvector-ref feats-or-acts 9))]
      [(and (flvector? feats-or-acts) (fx= (flvector-length feats-or-acts) 4))
       (values (flvector-ref feats-or-acts 0)
               (flvector-ref feats-or-acts 1)
               (flvector-ref feats-or-acts 2)
               (flvector-ref feats-or-acts 3))]
      [(or (goal-features? feats-or-acts)
           (and (flvector? feats-or-acts) (fx= (flvector-length feats-or-acts) GOAL-FEATURE-DIM)))
       (define yv (evaluate-goal-cortex-flvec feats-or-acts))
       (values (flvector-ref yv 6) (flvector-ref yv 7)
               (flvector-ref yv 8) (flvector-ref yv 9))]
      [else (values 0.5 0.5 0.5 0.5)]))
  (define-values (has-attr? net-wk net-res r60)
    (bilateral-attrition-metrics own-workers-lost enemy-workers-killed
                                 own-army-lost enemy-army-killed
                                 own-resources-lost enemy-resources-lost
                                 rolling-60s-trade-ratio))
  ;; Rolling Attrition Circuit-Breaker & Economic Lead Consolidation in log-odds space:
  (define bleed-sev
    (if has-attr?
        (flclamp (fl/ (flmax 0.0 (fl- 0.78 r60)) 0.55) 0.0 1.0) ; pro-data: <0.78x rolling 60s trade bleed severity
        0.0))
  (define trade-surge
    (if (and has-attr? (fl>= r60 1.35) (fl> net-res 350.0))     ; pro-data: >=1.35x rolling trade + >350 net kill lead
        (flclamp (fltanh-safe (fl/ (fl- r60 1.25) 1.00)) 0.0 1.0) ; pro-data: decisive trade momentum
        0.0))
  (define lead-caution
    (if (and has-attr? (fl>= net-wk 6.0) (fl>= net-res 500.0) (fl< r60 0.95)) ; pro-data: +6wk/+500res lead into unfavorable trade
        0.65 ; governor-param: stage/contain consolidation shift against throwing economic lead
        0.0))
  (define z0 (fl+ (fl* inv-tau (fl-safe-logit y-push))
                  (fl- (fl* 0.55 trade-surge)
                       (fl+ (fl* 1.65 bleed-sev) lead-caution)))) ; governor-param: push log-odds attrition adjustment
  (define z1 (fl+ (fl* inv-tau (fl-safe-logit y-hold))
                  (fl+ (fl* 0.95 bleed-sev) lead-caution)))       ; governor-param: hold/stage log-odds consolidation
  (define z2 (fl+ (fl* inv-tau (fl-safe-logit y-ret))
                  (fl* 1.15 bleed-sev)))                          ; governor-param: retreat regroup under rolling bleed
  (define zmax (flmax z0 (flmax z1 z2)))
  (define e0 (flexp (flclamp (fl- z0 zmax) -40.0 0.0))) ; physics: log-sum-exp underflow guard
  (define e1 (flexp (flclamp (fl- z1 zmax) -40.0 0.0))) ; physics: log-sum-exp underflow guard
  (define e2 (flexp (flclamp (fl- z2 zmax) -40.0 0.0))) ; physics: log-sum-exp underflow guard
  (define esum (flmax 1e-12 (fl+ e0 (fl+ e1 e2)))) ; physics: simplex normalization guard
  (define p0 (fl/ e0 esum))
  (define p1 (fl/ e1 esum))
  (define p2 (fl/ e2 esum))
  (define-values (q0 q1 q2)
    (cond
      [(and (fl>= p0 p1) (fl>= p0 p2)) (values (flmax 0.0 (fl- 1.0 (fl+ p1 p2))) p1 p2)]
      [(fl>= p1 p2)                    (values p0 (flmax 0.0 (fl- 1.0 (fl+ p0 p2))) p2)]
      [else                            (values p0 p1 (flmax 0.0 (fl- 1.0 (fl+ p0 p1))))]))
  (define mp-frac
    (flclamp (fl* (->fl y-swp)
                  (fl* (fl- 1.0 (fl* 0.75 q2)) ; physics: retreat crisis gates multiprong split
                       (fl- 1.0 (fl* 0.70 bleed-sev)))) ; pro-data: rolling bleed halts drip-feed splits
             0.0 1.0))
  (flvector q0 q1 q2 mp-frac))

(define (goal-tactical-policy-probs acts #:temperature [temperature 1.0])
  (define inv-tau (fl/ 1.0 (flmax 0.05 (->fl temperature)))) ; governor-param: minimum Boltzmann temperature
  (define-values (y0 y1 y2 y3)
    (cond
      [(goal-activations? acts)
       (values (goal-activations-push acts)
               (goal-activations-hold acts)
               (goal-activations-retreat acts)
               (goal-activations-sweep acts))]
      [(and (flvector? acts) (fx>= (flvector-length acts) 10)) ; governor-param: 10-head cortex flvector
       (values (flvector-ref acts 6)
               (flvector-ref acts 7)
               (flvector-ref acts 8)
               (flvector-ref acts 9))]
      [(and (flvector? acts) (fx>= (flvector-length acts) 4)) ; governor-param: 4-head tactical slice
       (values (flvector-ref acts 0)
               (flvector-ref acts 1)
               (flvector-ref acts 2)
               (flvector-ref acts 3))]
      [else (values 0.5 0.5 0.5 0.5)]))
  (define z0 (fl* inv-tau (fl-safe-logit y0)))
  (define z1 (fl* inv-tau (fl-safe-logit y1)))
  (define z2 (fl* inv-tau (fl-safe-logit y2)))
  (define z3 (fl* inv-tau (fl-safe-logit y3)))
  (define zmax (flmax (flmax z0 z1) (flmax z2 z3)))
  (define e0 (flexp (flclamp (fl- z0 zmax) -40.0 0.0))) ; physics: log-sum-exp underflow guard
  (define e1 (flexp (flclamp (fl- z1 zmax) -40.0 0.0))) ; physics: log-sum-exp underflow guard
  (define e2 (flexp (flclamp (fl- z2 zmax) -40.0 0.0))) ; physics: log-sum-exp underflow guard
  (define e3 (flexp (flclamp (fl- z3 zmax) -40.0 0.0))) ; physics: log-sum-exp underflow guard
  (define esum (flmax 1e-12 (fl+ (fl+ e0 e1) (fl+ e2 e3)))) ; physics: normalization guard
  (flvector (fl/ e0 esum) (fl/ e1 esum) (fl/ e2 esum) (fl/ e3 esum)))

;; Expected counterfactual tactical return `E_{k ~ pi_theta(.|s)}[R(s, k)]`.
(define (goal-tactical-expected-return acts returns-vec #:temperature [temperature 1.0])
  (define probs (goal-tactical-policy-probs acts #:temperature temperature))
  (fl+ (fl+ (fl* (flvector-ref probs 0) (flvector-ref returns-vec 0))
            (fl* (flvector-ref probs 1) (flvector-ref returns-vec 1)))
       (fl+ (fl* (flvector-ref probs 2) (flvector-ref returns-vec 2))
            (fl* (flvector-ref probs 3) (flvector-ref returns-vec 3)))))

;; -----------------------------------------------------------------------------
;; Twin-IQL Critic (`Q_1, Q_2, V_psi`) Pure Runtime Inference (< 0.005 ms/call)
;; -----------------------------------------------------------------------------

(define GOAL-IQL-ZA-DIM 38) ; governor-param: 28 state features + 10 goal action heads

(define-syntax-rule (finite-fl? v)
  (let ([fv v])
    (and (unsafe-fl> fv -1e300) (unsafe-fl< fv 1e300))))

;; Pade [3/2] (in x^2) rational tanh approximation on [-4.70, 4.70] (zero flexp calls,
;; max abs error < 7.5e-5, strictly bounded inside (-1.0, 1.0)).
(define-syntax-rule (iql-pade-tanh x)
  (let ([xv x])
    (cond
      [(unsafe-fl>= xv 4.70) 0.999908]   ; physics: asymptotic upper tanh saturation
      [(unsafe-fl<= xv -4.70) -0.999908] ; physics: asymptotic lower tanh saturation
      [else
       (let* ([x2 (unsafe-fl* xv xv)]
              [num (unsafe-fl* xv (unsafe-fl+ 135135.0 (unsafe-fl* x2 (unsafe-fl+ 17325.0 (unsafe-fl* x2 (unsafe-fl+ 378.0 x2))))))] ; physics: Pade rational tanh numerator
              [den (unsafe-fl+ 135135.0 (unsafe-fl* x2 (unsafe-fl+ 62370.0 (unsafe-fl* x2 (unsafe-fl+ 3150.0 (unsafe-fl* 28.0 x2))))))]) ; physics: Pade rational tanh denominator
         (unsafe-fl/ num den))])))

(define-syntax-rule (iql-pade-gelu x)
  (let ([xv x])
    (cond
      [(unsafe-fl>= xv 5.0) xv]   ; physics: asymptotic GELU identity
      [(unsafe-fl<= xv -5.0) 0.0] ; physics: asymptotic GELU zero
      [else
       (let* ([x3 (unsafe-fl* xv (unsafe-fl* xv xv))]
              [u (unsafe-fl* 0.7978845608028654 (unsafe-fl+ xv (unsafe-fl* 0.044715 x3)))]) ; physics: Hendrycks-Gimpel cubic GELU
         (unsafe-fl* 0.5 (unsafe-fl* xv (unsafe-fl+ 1.0 (iql-pade-tanh u)))))])))

(define iql-p1-cell (make-thread-cell #f))
(define iql-p2-cell (make-thread-cell #f))
(define iql-act-cell (make-thread-cell #f))

(define (sanitize-iql-state-flvec z-in)
  (define out (make-flvector GOAL-FEATURE-DIM 0.0))
  (for ([j (in-range (fxmin GOAL-FEATURE-DIM (flvector-length z-in)))])
    (flvector-set! out j (flclamp (->fl (flvector-ref z-in j)) -1.5 1.5)))
  out)

(define (sanitize-iql-act-flvec a-in)
  (define out (make-flvector GOAL-HEAD-DIM 0.5))
  (for ([k (in-range (fxmin GOAL-HEAD-DIM (flvector-length a-in)))])
    (define v (flvector-ref a-in k))
    (define fv (if (and (flonum? v) (not (nan? v)) (not (infinite? v))) v 0.5))
    (flvector-set! out k (flclamp fv 0.0 1.0)))
  out)

(define (ensure-iql-state-flvec feats-or-flvec)
  (cond
    [(and (flvector? feats-or-flvec) (fx>= (flvector-length feats-or-flvec) GOAL-FEATURE-DIM))
     feats-or-flvec]
    [(goal-features? feats-or-flvec)
     (goal-features->flvector feats-or-flvec)]
    [else #f]))

(define (goal-activations->scratch-flvec acts)
  (define v
    (or (thread-cell-ref iql-act-cell)
        (let ([nv (make-flvector GOAL-HEAD-DIM 0.5)])
          (thread-cell-set! iql-act-cell nv)
          nv)))
  (unsafe-flvector-set! v 0 (flclamp (->fl (goal-activations-workers acts)) 0.0 1.0))
  (unsafe-flvector-set! v 1 (flclamp (->fl (goal-activations-expand acts)) 0.0 1.0))
  (unsafe-flvector-set! v 2 (flclamp (->fl (goal-activations-tech acts)) 0.0 1.0))
  (unsafe-flvector-set! v 3 (flclamp (->fl (goal-activations-upgrades acts)) 0.0 1.0))
  (unsafe-flvector-set! v 4 (flclamp (->fl (goal-activations-infra acts)) 0.0 1.0))
  (unsafe-flvector-set! v 5 (flclamp (->fl (goal-activations-army acts)) 0.0 1.0))
  (unsafe-flvector-set! v 6 (flclamp (->fl (goal-activations-push acts)) 0.0 1.0))
  (unsafe-flvector-set! v 7 (flclamp (->fl (goal-activations-hold acts)) 0.0 1.0))
  (unsafe-flvector-set! v 8 (flclamp (->fl (goal-activations-retreat acts)) 0.0 1.0))
  (unsafe-flvector-set! v 9 (flclamp (->fl (goal-activations-sweep acts)) 0.0 1.0))
  v)

(define (ensure-iql-act-flvec z acts-or-flvec)
  (cond
    [(and (flvector? acts-or-flvec) (fx>= (flvector-length acts-or-flvec) GOAL-HEAD-DIM))
     acts-or-flvec]
    [(goal-activations? acts-or-flvec)
     (goal-activations->scratch-flvec acts-or-flvec)]
    [else
     (evaluate-goal-cortex-flvec z)]))

(define (eval-iql-value-unchecked z)
  (define lin
    (let lp ([j 0] [acc GOAL-IQL-V-B2])
      (if (unsafe-fx= j GOAL-FEATURE-DIM)
          acc
          (lp (unsafe-fx+ j 1)
              (unsafe-fl+ acc (unsafe-fl* (unsafe-flvector-ref GOAL-IQL-V-WLIN j)
                                          (unsafe-flvector-ref z j)))))))
  (define hid
    (let il ([i 0] [row 0] [hacc 0.0])
      (if (unsafe-fx= i GOAL-IQL-CRITIC-HIDDEN-DIM)
          hacc
          (let ([u (let jl ([j 0] [s (unsafe-flvector-ref GOAL-IQL-V-B1 i)])
                     (if (unsafe-fx= j GOAL-FEATURE-DIM)
                         s
                         (jl (unsafe-fx+ j 1)
                             (unsafe-fl+ s (unsafe-fl* (unsafe-flvector-ref GOAL-IQL-V-W1 (unsafe-fx+ row j))
                                                       (unsafe-flvector-ref z j))))))])
            (il (unsafe-fx+ i 1)
                (unsafe-fx+ row GOAL-FEATURE-DIM)
                (unsafe-fl+ hacc (unsafe-fl* (unsafe-flvector-ref GOAL-IQL-V-W2 i)
                                             (iql-pade-gelu u))))))))
  (unsafe-fl+ lin hid))

;; Pure Twin-IQL state value `V_psi(s)` in `(-1.60, 1.60)`.
(define (evaluate-iql-value feats-or-flvec)
  (define z (ensure-iql-state-flvec feats-or-flvec))
  (if (not z)
      0.0
      (let ([raw (eval-iql-value-unchecked z)])
        (if (finite-fl? raw)
            (unsafe-fl* GOAL-IQL-VAL-SCALE (iql-pade-tanh raw))
            (let ([raw2 (eval-iql-value-unchecked (sanitize-iql-state-flvec z))])
              (unsafe-fl* GOAL-IQL-VAL-SCALE (iql-pade-tanh raw2)))))))

(define (eval-single-iql-q-unchecked qw1 qb1 qw2 qwlin qb2 z act)
  (define lin0
    (let lp ([j 0] [acc qb2])
      (if (unsafe-fx= j GOAL-FEATURE-DIM)
          acc
          (lp (unsafe-fx+ j 1)
              (unsafe-fl+ acc (unsafe-fl* (unsafe-flvector-ref qwlin j)
                                          (unsafe-flvector-ref z j)))))))
  (define lin
    (let ap ([k 0] [acc lin0])
      (if (unsafe-fx= k GOAL-HEAD-DIM)
          acc
          (ap (unsafe-fx+ k 1)
              (unsafe-fl+ acc (unsafe-fl* (unsafe-flvector-ref qwlin (unsafe-fx+ GOAL-FEATURE-DIM k))
                                          (unsafe-flvector-ref act k)))))))
  (define hid
    (let il ([i 0] [row 0] [hacc 0.0])
      (if (unsafe-fx= i GOAL-IQL-CRITIC-HIDDEN-DIM)
          hacc
          (let* ([u0 (let jl ([j 0] [s (unsafe-flvector-ref qb1 i)])
                       (if (unsafe-fx= j GOAL-FEATURE-DIM)
                           s
                           (jl (unsafe-fx+ j 1)
                               (unsafe-fl+ s (unsafe-fl* (unsafe-flvector-ref qw1 (unsafe-fx+ row j))
                                                         (unsafe-flvector-ref z j))))))]
                 [a-off (unsafe-fx+ row GOAL-FEATURE-DIM)]
                 [u (let kl ([k 0] [s u0])
                      (if (unsafe-fx= k GOAL-HEAD-DIM)
                          s
                          (kl (unsafe-fx+ k 1)
                              (unsafe-fl+ s (unsafe-fl* (unsafe-flvector-ref qw1 (unsafe-fx+ a-off k))
                                                        (unsafe-flvector-ref act k))))))])
            (il (unsafe-fx+ i 1)
                (unsafe-fx+ row GOAL-IQL-ZA-DIM)
                (unsafe-fl+ hacc (unsafe-fl* (unsafe-flvector-ref qw2 i)
                                             (iql-pade-gelu u))))))))
  (unsafe-fl+ lin hid))

;; Pure Twin-IQL action-value vector `#fl(q1 q2 q-min)` in `(-1.60, 1.60)^3`.
(define (evaluate-iql-q-vec feats-or-flvec acts-or-flvec)
  (define z (ensure-iql-state-flvec feats-or-flvec))
  (if (not z)
      (flvector 0.0 0.0 0.0)
      (let* ([act (ensure-iql-act-flvec z acts-or-flvec)]
             [r1 (eval-single-iql-q-unchecked GOAL-IQL-Q1-W1 GOAL-IQL-Q1-B1 GOAL-IQL-Q1-W2
                                              GOAL-IQL-Q1-WLIN GOAL-IQL-Q1-B2 z act)]
             [r2 (eval-single-iql-q-unchecked GOAL-IQL-Q2-W1 GOAL-IQL-Q2-B1 GOAL-IQL-Q2-W2
                                              GOAL-IQL-Q2-WLIN GOAL-IQL-Q2-B2 z act)])
        (if (and (finite-fl? r1) (finite-fl? r2))
            (let ([q1 (unsafe-fl* GOAL-IQL-VAL-SCALE (iql-pade-tanh r1))]
                  [q2 (unsafe-fl* GOAL-IQL-VAL-SCALE (iql-pade-tanh r2))])
              (flvector q1 q2 (unsafe-flmin q1 q2)))
            (let* ([zs (sanitize-iql-state-flvec z)]
                   [as (sanitize-iql-act-flvec act)]
                   [s1 (eval-single-iql-q-unchecked GOAL-IQL-Q1-W1 GOAL-IQL-Q1-B1 GOAL-IQL-Q1-W2
                                                    GOAL-IQL-Q1-WLIN GOAL-IQL-Q1-B2 zs as)]
                   [s2 (eval-single-iql-q-unchecked GOAL-IQL-Q2-W1 GOAL-IQL-Q2-B1 GOAL-IQL-Q2-W2
                                                    GOAL-IQL-Q2-WLIN GOAL-IQL-Q2-B2 zs as)]
                   [q1 (unsafe-fl* GOAL-IQL-VAL-SCALE (iql-pade-tanh s1))]
                   [q2 (unsafe-fl* GOAL-IQL-VAL-SCALE (iql-pade-tanh s2))])
              (flvector q1 q2 (unsafe-flmin q1 q2)))))))

(define (eval-iql-tactical-advantages-unchecked z act)
  (define v-raw (eval-iql-value-unchecked z))
  (define p1
    (or (thread-cell-ref iql-p1-cell)
        (let ([v (make-flvector GOAL-IQL-CRITIC-HIDDEN-DIM 0.0)])
          (thread-cell-set! iql-p1-cell v)
          v)))
  (define p2
    (or (thread-cell-ref iql-p2-cell)
        (let ([v (make-flvector GOAL-IQL-CRITIC-HIDDEN-DIM 0.0)])
          (thread-cell-set! iql-p2-cell v)
          v)))
  ;; Precompute 34-D linear prefix over `z[0..27]` + macro heads `a[0..5]`
  (define l1b
    (let lp ([j 0] [s GOAL-IQL-Q1-B2])
      (if (unsafe-fx= j GOAL-FEATURE-DIM)
          (let mp ([k 0] [ms s])
            (if (unsafe-fx= k 6)
                ms
                (mp (unsafe-fx+ k 1)
                    (unsafe-fl+ ms (unsafe-fl* (unsafe-flvector-ref GOAL-IQL-Q1-WLIN (unsafe-fx+ GOAL-FEATURE-DIM k))
                                               (unsafe-flvector-ref act k))))))
          (lp (unsafe-fx+ j 1)
              (unsafe-fl+ s (unsafe-fl* (unsafe-flvector-ref GOAL-IQL-Q1-WLIN j)
                                        (unsafe-flvector-ref z j)))))))
  (define l2b
    (let lp ([j 0] [s GOAL-IQL-Q2-B2])
      (if (unsafe-fx= j GOAL-FEATURE-DIM)
          (let mp ([k 0] [ms s])
            (if (unsafe-fx= k 6)
                ms
                (mp (unsafe-fx+ k 1)
                    (unsafe-fl+ ms (unsafe-fl* (unsafe-flvector-ref GOAL-IQL-Q2-WLIN (unsafe-fx+ GOAL-FEATURE-DIM k))
                                               (unsafe-flvector-ref act k))))))
          (lp (unsafe-fx+ j 1)
              (unsafe-fl+ s (unsafe-fl* (unsafe-flvector-ref GOAL-IQL-Q2-WLIN j)
                                        (unsafe-flvector-ref z j)))))))
  ;; Precompute 32-D hidden prefix (`z[0..27]` + `a[0..5]`) once for Q1 and Q2 (`2 x 32 x 34 = 2,176` FMAs)
  (let il ([i 0] [row 0])
    (when (unsafe-fx< i GOAL-IQL-CRITIC-HIDDEN-DIM)
      (let jl ([j 0]
               [s1 (unsafe-flvector-ref GOAL-IQL-Q1-B1 i)]
               [s2 (unsafe-flvector-ref GOAL-IQL-Q2-B1 i)])
        (if (unsafe-fx= j GOAL-FEATURE-DIM)
            (let kl ([k 0] [m1 s1] [m2 s2])
              (if (unsafe-fx= k 6)
                  (begin
                    (unsafe-flvector-set! p1 i m1)
                    (unsafe-flvector-set! p2 i m2))
                  (let ([ak (unsafe-flvector-ref act k)]
                        [wi (unsafe-fx+ row (unsafe-fx+ GOAL-FEATURE-DIM k))])
                    (kl (unsafe-fx+ k 1)
                        (unsafe-fl+ m1 (unsafe-fl* (unsafe-flvector-ref GOAL-IQL-Q1-W1 wi) ak))
                        (unsafe-fl+ m2 (unsafe-fl* (unsafe-flvector-ref GOAL-IQL-Q2-W1 wi) ak))))))
            (let ([zj (unsafe-flvector-ref z j)]
                  [wi (unsafe-fx+ row j)])
              (jl (unsafe-fx+ j 1)
                  (unsafe-fl+ s1 (unsafe-fl* (unsafe-flvector-ref GOAL-IQL-Q1-W1 wi) zj))
                  (unsafe-fl+ s2 (unsafe-fl* (unsafe-flvector-ref GOAL-IQL-Q2-W1 wi) zj))))))
      (il (unsafe-fx+ i 1) (unsafe-fx+ row GOAL-IQL-ZA-DIM))))

  (define (emode a6 a7 a8 a9)
    (define l1
      (unsafe-fl+ l1b
                  (unsafe-fl+ (unsafe-fl* (unsafe-flvector-ref GOAL-IQL-Q1-WLIN 34) a6)
                              (unsafe-fl+ (unsafe-fl* (unsafe-flvector-ref GOAL-IQL-Q1-WLIN 35) a7)
                                          (unsafe-fl+ (unsafe-fl* (unsafe-flvector-ref GOAL-IQL-Q1-WLIN 36) a8)
                                                      (unsafe-fl* (unsafe-flvector-ref GOAL-IQL-Q1-WLIN 37) a9))))))
    (define l2
      (unsafe-fl+ l2b
                  (unsafe-fl+ (unsafe-fl* (unsafe-flvector-ref GOAL-IQL-Q2-WLIN 34) a6)
                              (unsafe-fl+ (unsafe-fl* (unsafe-flvector-ref GOAL-IQL-Q2-WLIN 35) a7)
                                          (unsafe-fl+ (unsafe-fl* (unsafe-flvector-ref GOAL-IQL-Q2-WLIN 36) a8)
                                                      (unsafe-fl* (unsafe-flvector-ref GOAL-IQL-Q2-WLIN 37) a9))))))
    (let hl ([i 0] [row 0] [h1 0.0] [h2 0.0])
      (if (unsafe-fx= i GOAL-IQL-CRITIC-HIDDEN-DIM)
          (let ([r1 (unsafe-fl+ l1 h1)]
                [r2 (unsafe-fl+ l2 h2)])
            (if (and (finite-fl? r1) (finite-fl? r2))
                (unsafe-flmin (unsafe-fl* GOAL-IQL-VAL-SCALE (iql-pade-tanh r1))
                              (unsafe-fl* GOAL-IQL-VAL-SCALE (iql-pade-tanh r2)))
                +nan.0))
          (let* ([i34 (unsafe-fx+ row 34)]
                 [i35 (unsafe-fx+ row 35)]
                 [i36 (unsafe-fx+ row 36)]
                 [i37 (unsafe-fx+ row 37)]
                 [u1 (unsafe-fl+ (unsafe-flvector-ref p1 i)
                                 (unsafe-fl+ (unsafe-fl* (unsafe-flvector-ref GOAL-IQL-Q1-W1 i34) a6)
                                             (unsafe-fl+ (unsafe-fl* (unsafe-flvector-ref GOAL-IQL-Q1-W1 i35) a7)
                                                         (unsafe-fl+ (unsafe-fl* (unsafe-flvector-ref GOAL-IQL-Q1-W1 i36) a8)
                                                                     (unsafe-fl* (unsafe-flvector-ref GOAL-IQL-Q1-W1 i37) a9)))))]
                 [u2 (unsafe-fl+ (unsafe-flvector-ref p2 i)
                                 (unsafe-fl+ (unsafe-fl* (unsafe-flvector-ref GOAL-IQL-Q2-W1 i34) a6)
                                             (unsafe-fl+ (unsafe-fl* (unsafe-flvector-ref GOAL-IQL-Q2-W1 i35) a7)
                                                         (unsafe-fl+ (unsafe-fl* (unsafe-flvector-ref GOAL-IQL-Q2-W1 i36) a8)
                                                                     (unsafe-fl* (unsafe-flvector-ref GOAL-IQL-Q2-W1 i37) a9)))))])
            (hl (unsafe-fx+ i 1)
                (unsafe-fx+ row GOAL-IQL-ZA-DIM)
                (unsafe-fl+ h1 (unsafe-fl* (unsafe-flvector-ref GOAL-IQL-Q1-W2 i) (iql-pade-gelu u1)))
                (unsafe-fl+ h2 (unsafe-fl* (unsafe-flvector-ref GOAL-IQL-Q2-W2 i) (iql-pade-gelu u2))))))))

  (define a6-pi (unsafe-flvector-ref act 6))
  (define a7-pi (unsafe-flvector-ref act 7))
  (define a8-pi (unsafe-flvector-ref act 8))
  (define a9-pi (unsafe-flvector-ref act 9))
  (define q-pi (emode a6-pi a7-pi a8-pi a9-pi))
  (if (and (finite-fl? v-raw) (finite-fl? q-pi))
      (let ([v-psi  (unsafe-fl* GOAL-IQL-VAL-SCALE (iql-pade-tanh v-raw))]
            [q-push (emode 0.92 0.08 0.02 a9-pi)]     ; governor-param: in-distribution push tactical slice (push=0.92, hold=0.08, retreat=0.02)
            [q-hold (emode 0.08 0.90 0.08 a9-pi)]     ; governor-param: in-distribution hold/standoff tactical slice (push=0.08, hold=0.90, retreat=0.08)
            [q-ret  (emode 0.02 0.26 0.92 a9-pi)]     ; governor-param: in-distribution retreat tactical slice (push=0.02, hold=0.26, retreat=0.92)
            [q-har  (emode 0.35 0.55 0.04 0.92)])     ; governor-param: in-distribution harass/multiprong slice (sweep=0.92)
        (flvector v-psi
                  q-pi
                  (unsafe-fl- q-pi v-psi)
                  (unsafe-fl- q-push v-psi)
                  (unsafe-fl- q-hold v-psi)
                  (unsafe-fl- q-ret v-psi)
                  (unsafe-fl- q-har v-psi)))
      #f))

;; Factorized Twin-IQL tactical mode advantages (< 0.005 ms/call):
;; Returns `flvector(7)`: `#fl(v-psi q-min-pi adv-pi adv-push adv-hold adv-retreat adv-harass)`.
(define (evaluate-iql-tactical-advantages feats-or-flvec [policy-acts-or-flvec #f])
  (define z (ensure-iql-state-flvec feats-or-flvec))
  (if (not z)
      (flvector 0.0 0.0 0.0 0.0 0.0 0.0 0.0)
      (let* ([act (ensure-iql-act-flvec z policy-acts-or-flvec)]
             [res (eval-iql-tactical-advantages-unchecked z act)])
        (or res
            (eval-iql-tactical-advantages-unchecked
             (sanitize-iql-state-flvec z)
             (sanitize-iql-act-flvec act))))))

;; -----------------------------------------------------------------------------
;; Unified Continuous Twin-IQL + CVaR + Spatial/Timing Tactical Arbiter J(s, m)
;; -----------------------------------------------------------------------------
;; Consolidates spatial/timing observables that are unrepresented in the 28-D
;; macro-tactical state vector `z` into smooth continuous mode utilities across
;; `{'commit, 'standoff, 'retreat}`, eliminating brittle step-function overrides
;; while keeping the exact `0.55 * u_cvar + 0.45 * adv_iql + b_schmitt` linear
;; Twin-IQL coupling contract.
(struct tactical-arbiter-context
  (enemy-threat-eta-sec      ;; #f or flonum [0..120]: seconds until enemy army arrives
   our-spike-eta-sec         ;; #f or flonum [0..60]: seconds until imminent power-spike upgrade completes
   choke-surface-ratio       ;; flonum [0.25..2.00]: engagement surface / choke ratio (1.0 = open field)
   wall-integrity-frac       ;; flonum [0.00..1.00]: defending home wall HP+shield integrity (1.0 = intact)
   undetected-hazard-risk    ;; flonum [0.00..1.00]: P80 fog overhang + undetected stealth/mine risk
   reinf-linkup-eta-sec      ;; flonum [0.00..45.0]: seconds for trailing wave / fragmented army to coalesce
   recent-bleed-severity     ;; flonum [0.00..1.00]: rolling 60s attrition / inner-regroup / <=10t ambush bleed
   disabled-siege-bonus      ;; flonum [0.00..1.00]: Matrixed/Clouded/Abducted/EMP'd enemy siege anchor share
   snowball-dom-drive)       ;; flonum [0.00..1.00]: global + local snowball closeout momentum
  #:transparent)

(define (make-tactical-arbiter-context
         #:enemy-threat-eta-sec [enemy-threat-eta-sec #f]
         #:our-spike-eta-sec [our-spike-eta-sec #f]
         #:choke-surface-ratio [choke-surface-ratio 1.0]
         #:wall-integrity-frac [wall-integrity-frac 1.0]
         #:undetected-hazard-risk [undetected-hazard-risk 0.0]
         #:reinf-linkup-eta-sec [reinf-linkup-eta-sec 0.0]
         #:recent-bleed-severity [recent-bleed-severity 0.0]
         #:disabled-siege-bonus [disabled-siege-bonus 0.0]
         #:snowball-dom-drive [snowball-dom-drive 0.0])
  (tactical-arbiter-context
   (and (real? enemy-threat-eta-sec) (flclamp (->fl enemy-threat-eta-sec) 0.0 120.0))
   (and (real? our-spike-eta-sec) (flclamp (->fl our-spike-eta-sec) 0.0 60.0))
   (flclamp (->fl choke-surface-ratio) 0.25 2.00)
   (flclamp (->fl wall-integrity-frac) 0.0 1.0)
   (flclamp (->fl undetected-hazard-risk) 0.0 1.0)
   (flclamp (->fl reinf-linkup-eta-sec) 0.0 45.0)
   (flclamp (->fl recent-bleed-severity) 0.0 1.0)
   (flclamp (->fl disabled-siege-bonus) 0.0 1.0)
   (flclamp (->fl snowball-dom-drive) 0.0 1.0)))

;; Evaluates `(values best-mode scores-flvec4)` where `scores-flvec4` is
;; `#fl(j-commit j-standoff j-retreat r-eff-cvar)` and `best-mode` is in
;; `'(commit standoff retreat)`.
(define (evaluate-tactical-arbiter-utilities
         #:iql-adv-vec iql-adv-vec
         #:r-eff-cvar r-eff-cvar
         #:r-vis r-vis
         #:r-req-commit-base r-req-commit-base
         #:s-surv s-surv
         #:first-loss-f first-loss-f
         #:upg-req-shift [upg-req-shift 0.0]
         #:econ-req-shift [econ-req-shift 0.0]
         #:spike-max-eta-sec [spike-max-eta-sec 18.0]
         #:raw-rec [raw-rec 'standoff]
         #:local-vis-enemy-val [local-vis-enemy-val 0.0]
         #:own-terr? [own-terr? #f]
         #:can-retreat-here? [can-retreat-here? #t]
         #:safe-outside-danger-standoff? [safe-outside-danger-standoff? #f]
         #:vanguard-enemy-dist [vanguard-enemy-dist 30.0]
         #:dist-to-stage-anchor [dist-to-stage-anchor 0.0]
         #:bleed-prefers-retreat? [bleed-prefers-retreat? #f]
         #:b-schmitt-commit [b-schmitt-commit 0.0]
         #:b-schmitt-standoff [b-schmitt-standoff 0.0]
         #:b-schmitt-retreat [b-schmitt-retreat 0.0]
         #:context [ctx #f])
  (define tc (if (tactical-arbiter-context? ctx) ctx (make-tactical-arbiter-context)))
  (define adv-iql-push    (if (and (flvector? iql-adv-vec) (fx>= (flvector-length iql-adv-vec) 6)) (flvector-ref iql-adv-vec 3) 0.0))
  (define adv-iql-hold    (if (and (flvector? iql-adv-vec) (fx>= (flvector-length iql-adv-vec) 6)) (flvector-ref iql-adv-vec 4) 0.0))
  (define adv-iql-retreat (if (and (flvector? iql-adv-vec) (fx>= (flvector-length iql-adv-vec) 6)) (flvector-ref iql-adv-vec 5) 0.0))

  (define choke-ratio (tactical-arbiter-context-choke-surface-ratio tc))
  (define wall-frac   (tactical-arbiter-context-wall-integrity-frac tc))
  (define hazard-risk (tactical-arbiter-context-undetected-hazard-risk tc))
  (define linkup-eta  (tactical-arbiter-context-reinf-linkup-eta-sec tc))
  (define bleed-sev   (tactical-arbiter-context-recent-bleed-severity tc))
  (define dis-bonus   (tactical-arbiter-context-disabled-siege-bonus tc))
  (define snow-drive  (tactical-arbiter-context-snowball-dom-drive tc))
  (define t-eta       (tactical-arbiter-context-enemy-threat-eta-sec tc))
  (define s-eta       (tactical-arbiter-context-our-spike-eta-sec tc))

  ;; 1. Bellman research/power-spike option value vs enemy threat arrival ETA
  (define spike-option-val
    (if (and s-eta (fl> (->fl spike-max-eta-sec) 0.0) (fl<= s-eta (->fl spike-max-eta-sec)))
        (let ([eta-beat-scale
               (if (and t-eta (fl< t-eta s-eta))
                   0.35 ; physics: enemy arrives before our spike completes -> discount waiting option
                   1.0)])
          (fl* eta-beat-scale
               (fl* 1.95 (fl- 1.0 (fl* 0.25 (fl/ s-eta (->fl spike-max-eta-sec))))))) ; physics: <=18s Stim/Charge/Blink/Lance Bellman option
        0.0))

  ;; 2. Choke surface disadvantage (attacker into narrow turtle choke) vs home wall integrity bonus
  (define choke-pen (if own-terr? 0.0 (flmax 0.0 (fl- 1.0 choke-ratio))))
  (define wall-def-bonus
    (if (and own-terr? (fl> wall-frac 0.55) (fl>= (->fl r-eff-cvar) 0.88))
        (fl* 0.25 (fl- wall-frac 0.55)) ; physics: intact home wall amplifies defender standoff/hold utility
        0.0))
  (define push-surge (flmax dis-bonus snow-drive))
  (define linkup-w
    (if (and (fl> linkup-eta 0.0) (fl< push-surge 0.75))
        (fl* (fl- 1.0 push-surge) (fltanh-safe (fl/ linkup-eta 6.0))) ; physics: 6.0s wave-muster linkup horizon
        0.0))

  (define r-req-commit
    (fl+ (->fl r-req-commit-base) (fl* 0.40 choke-pen))) ; physics: narrow choke demands higher parity to breach

  (define u-cvar-commit-core
    (if (and (eq? raw-rec 'standoff)
             (fl<= (->fl r-vis) 0.05) ; physics: 0.0 uphill-blind or zero-DPS contact cannot commit
             (fl> (->fl local-vis-enemy-val) 0.0))
        -1.0
        (fltanh-safe
         (fl- (fl+ (fl* 1.35 (fl- (->fl r-eff-cvar) r-req-commit)) ; governor-param: 1.35 CVaR trade-ratio slope
                   (fl* 0.55 (fl- (->fl s-surv) 0.35)))            ; governor-param: 0.55 survival-fraction slope
              (fl* 0.90 (flmax 0.0 (fl- (->fl first-loss-f) 0.25))))))) ; physics: closing transit pre-shot bleed

  (define u-cvar-commit
    (flclamp
     (fl- (fl+ u-cvar-commit-core
               (fl+ (fl* 2.40 push-surge) ; governor-param: disabled enemy siege / snowball finisher commit surge
                    wall-def-bonus))
          (fl+ (fl* 1.75 linkup-w)        ; physics: fragmented pre-contact wave holds for linkup
               (fl+ (fl* 2.65 choke-pen)  ; physics: narrow turtle choke penalty
                    (fl+ (fl* 2.05 hazard-risk) ; physics: P80 fog overhang / undetected hazard caution
                         (fl* 2.15 bleed-sev))))) ; physics: rolling attrition / ambush bleed breakoff
     -3.40 3.40))

  (define base-standoff-prior
    (flclamp (fl- 0.04 ; governor-param: +0.04 staging optionality prior
                  (fl* 0.40 (flmax 0.0 (fl- (->fl r-eff-cvar)
                                            (fl+ 1.05 (fl+ (->fl upg-req-shift) (->fl econ-req-shift)))))))
             -0.35 0.04))

  (define u-cvar-standoff
    (flclamp
     (fl- (fl+ base-standoff-prior
               (fl+ spike-option-val
                    (fl+ (fl* 2.35 linkup-w)       ; physics: wave-muster cohesion hold utility
                         (fl+ (fl* 2.95 choke-pen) ; physics: siege patience outside fortified turtle choke
                              (fl+ (fl* 2.15 hazard-risk) ; physics: P80 fog uncertainty standoff preference
                                   (fl+ wall-def-bonus
                                        (if (not bleed-prefers-retreat?)
                                            (fl* 2.35 bleed-sev) ; physics: inner-regroup hold at safe home spine
                                            0.0)))))))
          (fl* 1.15 push-surge))
     -1.80 3.40))

  (define u-cvar-retreat-core
    (cond
      [(not can-retreat-here?)
       -2.0] ; physics: retreat physically disallowed (defending last TH or winning own-base defense)
      [(and safe-outside-danger-standoff?
            (or own-terr?
                (and (fl> (->fl vanguard-enemy-dist) 24.0)
                     (fl<= (->fl dist-to-stage-anchor) 16.0))))
       -1.20] ; physics: already safely home outside weapon range holds staging choke
      [safe-outside-danger-standoff?
       -0.15] ; physics: zero-damage standoff outside weapon range unless Twin-IQL or bleed commands retreat
      [else
       (let ([raw-ret-drive
              (flmax (fl- 0.78 (->fl r-eff-cvar))
                     (if (and (eq? raw-rec 'retreat) (fl< (->fl r-eff-cvar) 0.98))
                         0.18
                         -1.0))])
         (fltanh-safe (fl* 1.50 raw-ret-drive)))]))

  (define u-cvar-retreat
    (if (not can-retreat-here?)
        -2.0
        (flclamp
         (fl- (fl+ u-cvar-retreat-core
                   (if bleed-prefers-retreat?
                       (fl* 2.85 bleed-sev) ; physics: active bleed / <=10t ambush wipeout pulls squad back
                       0.0))
              (fl* 1.35 push-surge))
         -2.40 3.40)))

  (define j-commit
    (fl+ (fl* 0.55 u-cvar-commit)   ; governor-param: 0.55 CVaR + spatial/timing physics weight
         (fl+ (fl* 0.45 adv-iql-push) ; governor-param: 0.45 Twin-IQL tactical advantage weight
              (->fl b-schmitt-commit))))
  (define j-standoff
    (fl+ (fl* 0.55 u-cvar-standoff)
         (fl+ (fl* 0.45 adv-iql-hold)
              (->fl b-schmitt-standoff))))
  (define j-retreat
    (fl+ (fl* 0.55 u-cvar-retreat)
         (fl+ (fl* 0.45 adv-iql-retreat)
              (->fl b-schmitt-retreat))))
  (define best-mode
    (cond
      [(and (fl>= j-commit j-standoff) (fl>= j-commit j-retreat)) 'commit]
      [(fl>= j-retreat j-standoff) 'retreat]
      [else 'standoff]))
  (values best-mode (flvector j-commit j-standoff j-retreat (->fl r-eff-cvar))))

;; Canonical single-pass evaluator computing 10-head `goal-activations`, conserved 6-way
;; `goal-flow-simplex`, conserved 3-way `goal-posture-simplex`, 4-way tactical Boltzmann probs,
;; scalar `Phi_theta`, exact analytical shadow prices `nabla Phi_theta`, and Twin-IQL tactical advantages.
(define (evaluate-canonical-goal-directive
         feats-or-acts
         #:features [features #f]
         #:gas-drain-ratio [gas-drain-ratio #f]
         #:min-drain-ratio [min-drain-ratio #f]
         #:gas-bank-sec [gas-bank-sec #f]
         #:min-bank-sec [min-bank-sec #f]
         #:own-workers-lost [own-workers-lost #f]
         #:enemy-workers-killed [enemy-workers-killed #f]
         #:own-army-lost [own-army-lost #f]
         #:enemy-army-killed [enemy-army-killed #f]
         #:own-resources-lost [own-resources-lost #f]
         #:enemy-resources-lost [enemy-resources-lost #f]
         #:rolling-60s-trade-ratio [rolling-60s-trade-ratio #f]
         #:temperature [temperature 1.0])
  (cond
    [(goal-directive? feats-or-acts) feats-or-acts]
    [else
     (define eff-gf
       (cond
         [(goal-features? feats-or-acts) feats-or-acts]
         [(goal-features? features) features]
         [else #f]))
     (define eff-fv
       (cond
         [eff-gf (goal-features->flvector eff-gf)]
         [(and (flvector? feats-or-acts) (fx= (flvector-length feats-or-acts) GOAL-FEATURE-DIM))
          feats-or-acts]
         [(and (flvector? features) (fx= (flvector-length features) GOAL-FEATURE-DIM))
          features]
         [else #f]))
     (define-values (acts act-fv)
       (cond
         [(goal-activations? feats-or-acts)
          (values feats-or-acts #f)]
         [(and (flvector? feats-or-acts) (fx= (flvector-length feats-or-acts) GOAL-HEAD-DIM))
          (values (goal-activations (flvector-ref feats-or-acts 0)
                                    (flvector-ref feats-or-acts 1)
                                    (flvector-ref feats-or-acts 2)
                                    (flvector-ref feats-or-acts 3)
                                    (flvector-ref feats-or-acts 4)
                                    (flvector-ref feats-or-acts 5)
                                    (flvector-ref feats-or-acts 6)
                                    (flvector-ref feats-or-acts 7)
                                    (flvector-ref feats-or-acts 8)
                                    (flvector-ref feats-or-acts 9))
                  feats-or-acts)]
         [eff-fv
          (define yv (evaluate-goal-cortex-flvec eff-fv))
          (values (goal-activations (flvector-ref yv 0) (flvector-ref yv 1) (flvector-ref yv 2)
                                    (flvector-ref yv 3) (flvector-ref yv 4) (flvector-ref yv 5)
                                    (flvector-ref yv 6) (flvector-ref yv 7) (flvector-ref yv 8)
                                    (flvector-ref yv 9))
                  yv)]
         [else
          (values (goal-activations 0.5 0.5 0.5 0.5 0.5 0.5 0.5 0.5 0.5 0.5) #f)]))
     (define flow-sim
       (goal-flow-simplex acts
                          #:features eff-fv
                          #:gas-drain-ratio gas-drain-ratio
                          #:min-drain-ratio min-drain-ratio
                          #:gas-bank-sec gas-bank-sec
                          #:min-bank-sec min-bank-sec
                          #:own-workers-lost own-workers-lost
                          #:enemy-workers-killed enemy-workers-killed
                          #:own-army-lost own-army-lost
                          #:enemy-army-killed enemy-army-killed
                          #:own-resources-lost own-resources-lost
                          #:enemy-resources-lost enemy-resources-lost
                          #:rolling-60s-trade-ratio rolling-60s-trade-ratio
                          #:temperature temperature))
     (define post-sim
       (goal-posture-simplex acts
                             #:own-workers-lost own-workers-lost
                             #:enemy-workers-killed enemy-workers-killed
                             #:own-army-lost own-army-lost
                             #:enemy-army-killed enemy-army-killed
                             #:own-resources-lost own-resources-lost
                             #:enemy-resources-lost enemy-resources-lost
                             #:rolling-60s-trade-ratio rolling-60s-trade-ratio
                             #:temperature temperature))
     (define tact-probs
       (goal-tactical-policy-probs acts #:temperature temperature))
     (define phi
       (if eff-fv
           (evaluate-pro-state-potential eff-fv)
           (flclamp (fl* 0.50 (fl- (fl+ (->fl (goal-activations-push acts))
                                        (->fl (goal-activations-expand acts)))
                                   (fl+ (->fl (goal-activations-retreat acts))
                                        (->fl (goal-activations-hold acts)))))
                    -1.0 1.0)))
     (define shadow
       (if eff-fv
           (evaluate-pro-shadow-prices eff-fv)
           ;; Fallback shadow-price projection when standalone caller passes custom `goal-activations` only
           (let ([gw (->fl (goal-activations-workers acts))]
                 [ge (->fl (goal-activations-expand acts))]
                 [gt (->fl (goal-activations-tech acts))]
                 [gu (->fl (goal-activations-upgrades acts))]
                 [ga (->fl (goal-activations-army acts))])
             (hasheq 'workers     (fl* 0.30 (fl- gw 0.50))
                     'min-bank    (fl* -0.20 (fl- (flmax ga ge) 0.50))
                     'gas-bank    (fl* 0.25 (fl- (fl* 0.50 (fl+ gt gu)) 0.45))
                     'tech        (fl* 0.30 (fl- (fl* 0.50 (fl+ gt gu)) 0.45))
                     'army-parity (fl* 0.35 (fl- ga 0.50))))))
     (define iql-advs
       (if eff-fv
           (evaluate-iql-tactical-advantages eff-fv (or act-fv acts))
           (flvector 0.0 0.0 0.0 0.0 0.0 0.0 0.0)))
     (define iql-val (unsafe-flvector-ref iql-advs 0))
     (define iql-qmin (unsafe-flvector-ref iql-advs 1))
     (goal-directive eff-gf acts flow-sim post-sim tact-probs phi shadow
                     iql-val iql-qmin iql-advs)]))

(define (fmt2 v)
  (real->decimal-string (->fl v) 2))

(define (format-goal-flow-simplex-line flow-vec)
  (if (and (flvector? flow-vec) (fx>= (flvector-length flow-vec) 6))
      (string-append
       "[FLOW_SIM] w=" (fmt2 (flvector-ref flow-vec 0))
       " exp=" (fmt2 (flvector-ref flow-vec 1))
       " army=" (fmt2 (flvector-ref flow-vec 2))
       " pinf=" (fmt2 (flvector-ref flow-vec 3))
       " tinf=" (fmt2 (flvector-ref flow-vec 4))
       " upg=" (fmt2 (flvector-ref flow-vec 5)))
      "[FLOW_SIM] none"))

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
