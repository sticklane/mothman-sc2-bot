#lang racket/base

(require racket/fixnum
         racket/flonum
         racket/math
         racket/format
         "goal-cortex-weights.rkt")

(provide GOAL-FEATURE-DIM
         GOAL-HEAD-DIM
         (struct-out goal-features)
         (struct-out goal-activations)
         make-belief-consistent-goal-features
         goal-features->flvector
         evaluate-goal-cortex
         evaluate-goal-cortex-flvec
         goal-larva-worker-fraction
         goal-tactical-drive
         goal-tactical-risk-weight
         goal-tactical-policy-probs
         goal-tactical-expected-return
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

;; Unified pure belief-consistent 28-dim `goal-features` constructor shared by macro
;; (`lib/macro/engine.rkt`) and tactics (`lib/tactics/squad-registry.rkt`):
;;   - Uses `enemy-estimated-bases` (never raw `confirmed-bases`),
;;   - Computes continuous `aa-deficit = clamp(enemy_air_share - ally_aa_share, -1.0, 1.0)`,
;;   - Computes continuous `upg-diff-norm` from upgrade advantage or counts,
;;   - Enforces zero passive fog-army discounting (`eff_believed_enemy_val >= visible_enemy_val`).
(define (make-belief-consistent-goal-features
         #:race [race 'Terran]
         #:workers [workers 16.0]
         #:ready-bases [ready-bases 1]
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
         #:open-slots [open-slots #f]
         #:total-slots [total-slots #f]
         #:open-slot-frac [open-slot-frac #f]
         #:patch-depletion-urg [patch-depletion-urg 0.0]
         #:our-bases [our-bases #f]
         #:enemy-estimated-bases [enemy-estimated-bases #f]
         #:enemy-bases [enemy-bases #f]
         #:base-diff-norm [base-diff-norm #f]
         #:missing-addon-frac [missing-addon-frac 0.0]
         #:cheese-window-rem [cheese-window-rem 0.0]
         #:t2-ready [t2-ready 0.0]
         #:t3-ready [t3-ready 0.0]
         #:our-upgrade-count [our-upgrade-count #f]
         #:enemy-upgrade-count [enemy-upgrade-count #f]
         #:enemy-upgrade-advantage [enemy-upgrade-advantage #f]
         #:upg-diff-norm [upg-diff-norm #f]
         #:enemy-air-share [enemy-air-share 0.0]
         #:enemy-capital-air-count [enemy-capital-air-count #f]
         #:ally-aa-share [ally-aa-share 0.0]
         #:requires-anti-air? [requires-anti-air? #f]
         #:aa-deficit [aa-deficit #f]
         #:ally-army-supply [ally-army-supply #f]
         #:supply-used [supply-used #f]
         #:army-cap-frac [army-cap-frac #f]
         #:ally-army-val [ally-army-val #f]
         #:visible-enemy-val [visible-enemy-val 0.0]
         #:believed-enemy-val [believed-enemy-val #f]
         #:enemy-army-wiped? [enemy-army-wiped? #f]
         #:visible-log-parity [visible-log-parity #f]
         #:believed-log-parity [believed-log-parity #f]
         #:home-enemy-val [home-enemy-val 0.0]
         #:imminent-home-threat [imminent-home-threat #f]
         #:imminent-enemy-supply [imminent-enemy-supply 0.0]
         #:imminent-midmap-threat [imminent-midmap-threat #f]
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
      [(fl> is-z 0.5) 76.0] ; pro-data: Zerg macro worker cap
      [(fl> is-p 0.5) 70.0] ; pro-data: Protoss macro worker cap
      [else           66.0])) ; pro-data: Terran macro worker cap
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
  (define drain-fl
    (cond
      [(real? facility-drain-ratio) (flclamp (->fl facility-drain-ratio) 0.0 1.0)]
      [(real? facility-drain-sec)
       (flclamp (fltanh-safe (fl/ (flmax 0.0 (->fl facility-drain-sec))
                                  (flmax 5.0 (fl+ m-rate g-rate))))
                0.0 1.0)]
      [else 0.45])) ; governor-param: neutral facility drain ratio fallback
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
        (flclamp (fltanh-safe (fl/ (fl- our-b-fl en-est-b-fl) 2.5)) -1.0 1.0))) ; governor-param: 2.5-base normalization scale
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
      [(real? ally-army-supply) (flmax 0.0 (->fl ally-army-supply))]
      [(real? supply-used) (flmax 0.0 (fl- (->fl supply-used) w-fl))]
      [else 0.0]))
  (define ac-fl
    (if (real? army-cap-frac)
        (flclamp (->fl army-cap-frac) 0.0 1.0)
        (let ([raw-ac (flclamp (fl/ army-sup-fl 120.0) 0.0 1.0)]) ; physics: 120 army supply maxout scale
          (if (and (real? supply-used) (fl>= (->fl supply-used) 165.0)) ; pro-data: >= 165 total supply near-maxout regime
              (flmax raw-ac (flclamp (fl/ (fl- (->fl supply-used) 65.0) 125.0) 0.0 1.0)) ; physics: total supply cap saturation fraction
              raw-ac))))
  (define aval-fl
    (if (real? ally-army-val)
        (flmax 0.0 (->fl ally-army-val))
        (fl* 75.0 army-sup-fl))) ; physics: ~75 resource value per army supply
  (define remax-aval-fl
    (if (and (real? supply-used)
             (fl>= (->fl supply-used) 165.0) ; pro-data: >=165 near-maxout supply remax regime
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
  ;; Multi-base defender dispersion aligned with `squad-registry.rkt`:
  ;; When holding a cohesive >=44-supply army on >=3 bases with low home threat (<0.25) and >=0.90x raw parity,
  ;; a greedy opponent's standing army is stretched across extra bases by `1 / (1 + 0.22 * extra_bases)`.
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
  (define mt-fl
    (if (real? imminent-midmap-threat)
        (flclamp (->fl imminent-midmap-threat) 0.0 1.0)
        (flclamp (fltanh-safe (fl/ (flmax 0.0 (->fl imminent-enemy-supply))
                                   (flmax 8.0 (fl+ army-sup-fl 4.0))))
                 0.0 1.0))) ; physics: reachable enemy supply vs standing army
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
       (flclamp (fltanh-safe (fl/ (fl- eff-net (->fl sim-retreat-net-delta))
                                  (flmax 250.0 aval-fl)))
                -1.0 1.0)]
      [else
       (define risk-bval (fl* contested-bval-fl (fl+ 1.0 (fl* 0.18 sig-fl)))) ; governor-param: epistemic fog overhang prior
       (flclamp (fltanh-safe (fl/ (fl- eff-aval-fl risk-bval)
                                  (flmax 250.0 (fl+ eff-aval-fl (fl* 0.50 risk-bval)))))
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
      [(real? elapsed-sec) (flclamp (fl/ (flmax 0.0 (->fl elapsed-sec)) 720.0) 0.0 1.0)] ; pro-data: 720s full macro horizon
      [(real? frame) (flclamp (fl/ (fl/ (flmax 0.0 (->fl frame)) 22.4) 720.0) 0.0 1.0)] ; physics: 22.4 Faster fps
      [else 0.35]))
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
   (flclamp (->bool-or-fl t2-ready) 0.0 1.0)
   (flclamp (->bool-or-fl t3-ready) 0.0 1.0)
   ud-fl
   aa-fl
   ac-fl
   vp-fl
   bp-fl
   ht-fl
   mt-fl
   sa-fl
   ss-fl
   (flclamp (->fl sim-pre-shot-loss-frac) 0.0 1.0)
   (flclamp (->bool-or-fl power-spike-active) 0.0 1.0)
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

;; Forward pass: y = sigmoid(W_prior * x + b_prior + W3 * gelu(W2 * gelu(W1 * x + b1) + b2) + b3)
;; Architecture: 28 -> 32 -> 32 -> 10 pure fixnum + flvector operations (< 0.01 ms/call).
(define (evaluate-goal-cortex-flvec x-in)
  (define x (if (flvector? x-in) x-in (goal-features->flvector x-in)))
  (define h1 (make-flvector GOAL-HIDDEN1-DIM 0.0))
  (let loop-i ([i 0] [row 0])
    (when (fx< i GOAL-HIDDEN1-DIM)
      (let loop-j ([j 0] [acc (flvector-ref GOAL-B1 i)])
        (if (fx< j GOAL-FEATURE-DIM)
            (loop-j (fx+ j 1)
                    (fl+ acc (fl* (flvector-ref GOAL-W1 (fx+ row j))
                                  (flvector-ref x j))))
            (flvector-set! h1 i (flgelu acc))))
      (loop-i (fx+ i 1) (fx+ row GOAL-FEATURE-DIM))))
  (define h2 (make-flvector GOAL-HIDDEN2-DIM 0.0))
  (let loop-i ([i 0] [row 0])
    (when (fx< i GOAL-HIDDEN2-DIM)
      (let loop-j ([j 0] [acc (flvector-ref GOAL-B2 i)])
        (if (fx< j GOAL-HIDDEN1-DIM)
            (loop-j (fx+ j 1)
                    (fl+ acc (fl* (flvector-ref GOAL-W2 (fx+ row j))
                                  (flvector-ref h1 j))))
            (flvector-set! h2 i (flgelu acc))))
      (loop-i (fx+ i 1) (fx+ row GOAL-HIDDEN1-DIM))))
  (define out (make-flvector GOAL-HEAD-DIM 0.0))
  (let loop-k ([k 0] [p-row 0] [r-row 0])
    (when (fx< k GOAL-HEAD-DIM)
      (define prior-z
        (let loop-j ([j 0] [acc (flvector-ref GOAL-B-PRIOR k)])
          (if (fx< j GOAL-FEATURE-DIM)
              (loop-j (fx+ j 1)
                      (fl+ acc (fl* (flvector-ref GOAL-W-PRIOR (fx+ p-row j))
                                    (flvector-ref x j))))
              acc)))
      (define res-z
        (let loop-j ([j 0] [acc (flvector-ref GOAL-B3 k)])
          (if (fx< j GOAL-HIDDEN2-DIM)
              (loop-j (fx+ j 1)
                      (fl+ acc (fl* (flvector-ref GOAL-W3 (fx+ r-row j))
                                    (flvector-ref h2 j))))
              acc)))
      (flvector-set! out k (flsigmoid (fl+ prior-z res-z)))
      (loop-k (fx+ k 1) (fx+ p-row GOAL-FEATURE-DIM) (fx+ r-row GOAL-HIDDEN2-DIM))))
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

;; Exact Boltzmann tactical policy distribution `pi_theta(k | s)` over the 4 tactical heads
;; `(push, hold, retreat, sweep)` recovered via log-odds logits `z_k = ln(y_k / (1 - y_k))`.
(define (fl-safe-logit y)
  (define yc (flclamp (->fl y) 1e-6 0.999999)) ; physics: probability clamping guard
  (fllog (fl/ yc (fl- 1.0 yc))))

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
