#lang racket/base

;; =============================================================================
;; Causal Neural Opponent-State Predictor (`lib/neural/owm-state-net.rkt`)
;;
;; Evaluates `f_phi(what_we_have(t), what_we_have_seen(t)) -> owm-state-prediction`
;; using a 32 -> 48 -> 32 -> 12 GELU MLP + Linear Skip architecture trained on
;; strictly causal fog-of-war replay trajectories.
;;
;; Enforces hard physical boundary invariants by construction:
;;   - `0.0 <= visible_val <= army_val_p50 <= army_val_p80`
;;   - `army_val_unweighted_p50 >= visible_army_val_unweighted`
;;   - `confirmed_bases <= bases <= 8.0`
;;   - `confirmed_gases <= gases <= 12.0`
;;   - `seen_upgrades <= upgrades <= 9.0`
;;   - `0.0 <= workers <= 90.0`
;;   - `alive_gate = 0.08` decay when enemy main is scouted with 0 bases & 0 prod
;;   - 5-clade simplex `('bio-light 'armored-mech-robo 'splash-siege
;;                       'flyer-harass 'capital-air)` summing to `1.0`
;; =============================================================================

(require racket/fixnum
         racket/flonum
         racket/format
         racket/math
         "owm-state-weights.rkt")

(provide OWM-OBS-FEATURE-DIM
         OWM-STATE-HEAD-DIM
         OWM-MAX-PRED-UPGRADES
         OWM-CLADE-KEYS
         (struct-out owm-obs-features)
         (struct-out owm-state-prediction)
         compute-causal-physics-unaccounted
         make-owm-obs-features
         owm-obs-features->flvector
         flvector->owm-obs-features
         compute-owm-alive-gate
         evaluate-owm-state-raw-logits-with-weights
         evaluate-owm-state-raw-logits
         decode-owm-state-logits
         evaluate-owm-state-net-flvec
         evaluate-owm-state-net
         format-owm-state-prediction-line)

(define OWM-OBS-FEATURE-DIM 32) ; governor-param: 32 causal opponent-state input features
(define OWM-STATE-HEAD-DIM 12)  ; governor-param: 12 output heads (7 scalar + 5 clade logits)

(define OWM-CLADE-KEYS
  '(bio-light armored-mech-robo splash-siege flyer-harass capital-air))

;; Normalization & physical cap constants
(define OWM-NORM-ELAPSED-SEC        900.0)  ; physics: 15.0m Faster game seconds reference
(define OWM-MAX-ELAPSED-NORM        1.5)    ; governor-param: max normalized elapsed clock (22.5m)
(define OWM-NORM-OUR-WORKERS        80.0)   ; physics: worker count normalization scale
(define OWM-MAX-OUR-WORKERS-NORM    1.25)   ; governor-param: max normalized friendly workers (100)
(define OWM-NORM-BASES              6.0)    ; physics: standard multi-base normalization scale
(define OWM-MAX-BASES-NORM          1.5)    ; governor-param: max normalized base count (9)
(define OWM-NORM-ARMY-WEIGHTED      4000.0) ; physics: 1.0*M + 1.5*G midgame army scale
(define OWM-NORM-LOST-RESOURCES     3500.0) ; physics: cumulative lost/killed resource scale
(define OWM-NORM-ENEMY-WK-KILLED    30.0)   ; physics: killed worker normalization scale
(define OWM-MAX-WK-KILLED-NORM      1.5)    ; governor-param: max normalized killed workers (45)
(define OWM-NORM-ZERG-DRONE-BLDGS   20.0)   ; physics: Zerg foundation Drone-consumed building scale
(define OWM-MAX-ZERG-BLDGS-NORM     1.5)    ; governor-param: max normalized Zerg foundation count
(define OWM-NORM-EMPTY-PADS         4.0)    ; physics: recently cleared empty expansion pad scale
(define OWM-NORM-UNSCOUTED-PADS     6.0)    ; physics: stale unscouted expansion pad scale
(define OWM-NORM-CONFIRMED-GASES    8.0)    ; physics: confirmed enemy geyser scale
(define OWM-NORM-SEEN-GAS-MINED     2500.0) ; physics: 1+ depleted LotV geyser (2250G) scale
(define OWM-NORM-SEEN-WORKERS       70.0)   ; pro-data: GM saturated worker scale
(define OWM-MAX-SEEN-WORKERS-NORM   1.25)   ; governor-param: max normalized seen workers
(define OWM-NORM-PRIMARY-PROD       8.0)    ; physics: primary production structure scale
(define OWM-NORM-TECH-PROD          6.0)    ; physics: tech production structure scale
(define OWM-NORM-UPGRADES           6.0)    ; physics: completed combat upgrade scale
(define OWM-NORM-HOME-STALE-SEC     120.0)  ; pro-data: 2.0m enemy main/natural fog staleness scale
(define OWM-NORM-CONTACT-STALE-SEC  90.0)   ; pro-data: 1.5m combat contact fog staleness scale
(define OWM-NORM-NAT-DELAY-SEC      25.0)   ; pro-data: natural expansion timing residual scale
(define OWM-NORM-THIRD-DELAY-SEC    40.0)   ; pro-data: third expansion timing residual scale

;; Output head physical bounds
(define OWM-MAX-PRED-WORKERS        90.0)   ; physics: upper bound on predicted alive workers
(define OWM-MAX-PRED-BASES          8.0)    ; physics: upper bound on predicted active bases
(define OWM-MAX-PRED-GASES          12.0)   ; physics: upper bound on predicted active geysers
(define OWM-MAX-PRED-UPGRADES       9.0)    ; governor-param: prediction and training label cap
(define OWM-MAX-LOG1P-UNSEEN-P50    9.8)    ; governor-param: expm1(9.8) = 18033 max unseen p50 army
(define OWM-MAX-LOG1P-SPREAD-P80    9.5)    ; governor-param: expm1(9.5) = 13359 max p80-p50 spread
(define OWM-WIPED-ALIVE-GATE        0.08)   ; governor-param: wiped-base remnant decay factor
(define OWM-REMNANT-PROD-SPAN       0.22)   ; governor-param: partial gate span when remnant prod exists
(define OWM-UNWEIGHTED-RATIO-MIN    0.6666666666666666) ; physics: pure gas (M+G)/(M+1.5G) = 2/3
(define OWM-UNWEIGHTED-RATIO-SPAN   0.3333333333333333) ; physics: 1.0 - 2/3 mineral-to-gas span
(define SQRT-2-OVER-PI              0.7978845608028654) ; physics: sqrt(2 / pi)

(struct owm-obs-features
  (is-our-zerg                      ;; 0: 0.0 or 1.0
   is-our-terran                    ;; 1: 0.0 or 1.0
   is-our-protoss                   ;; 2: 0.0 or 1.0
   is-enemy-zerg                    ;; 3: 0.0 or 1.0
   is-enemy-terran                  ;; 4: 0.0 or 1.0
   is-enemy-protoss                 ;; 5: 0.0 or 1.0
   elapsed-min-norm                 ;; 6: clamp(t_sec / 900.0, 0.0, 1.5)
   our-workers-norm                 ;; 7: clamp(our_workers / 80.0, 0.0, 1.25)
   our-bases-norm                   ;; 8: clamp(our_bases / 6.0, 0.0, 1.5)
   our-army-val-norm                ;; 9: tanh(our_army_val_weighted / 4000.0)
   own-lost-norm                    ;; 10: tanh(own_total_resources_lost / 3500.0)
   enemy-killed-norm                ;; 11: tanh(confirmed_enemy_resources_killed / 3500.0)
   enemy-wk-killed-norm             ;; 12: clamp(confirmed_enemy_workers_killed / 30.0, 0.0, 1.5)
   enemy-zerg-drones-consumed-norm  ;; 13: clamp(seen_zerg_foundation_bldgs / 20.0, 0.0, 1.5)
   confirmed-bases-norm             ;; 14: clamp(confirmed_enemy_bases / 6.0, 0.0, 1.5)
   confirmed-empty-pads-norm        ;; 15: clamp(recent_confirmed_empty_pads / 4.0, 0.0, 1.0)
   unscouted-pads-norm              ;; 16: clamp(stale_unscouted_pads / 6.0, 0.0, 1.5)
   confirmed-gases-norm             ;; 17: clamp(confirmed_enemy_gases / 8.0, 0.0, 1.5)
   seen-gas-mined-norm              ;; 18: tanh(confirmed_or_depleted_gas / 2500.0)
   seen-workers-norm                ;; 19: clamp(decayed_seen_enemy_workers / 70.0, 0.0, 1.25)
   seen-primary-prod-norm           ;; 20: clamp(seen_primary_prod / 8.0, 0.0, 1.5)
   seen-tech-prod-norm              ;; 21: clamp(seen_tech_prod / 6.0, 0.0, 1.5)
   seen-tech-tier                   ;; 22: 0.0 (T1), 0.5 (T2), 1.0 (T3)
   seen-upgrades-norm               ;; 23: clamp(seen_enemy_upgrades / 6.0, 0.0, 1.5)
   visible-army-val-norm            ;; 24: tanh(visible_enemy_army_val_weighted / 4000.0)
   retained-army-val-norm           ;; 25: tanh(fog_retained_army_val_weighted / 4000.0)
   home-staleness                   ;; 26: clamp(dt_since_enemy_main_or_nat_seen / 120.0, 0.0, 1.5)
   contact-staleness                ;; 27: clamp(dt_since_enemy_combat_seen / 90.0, 0.0, 1.5)
   nat-delay-norm                   ;; 28: tanh(nat_delay_sec / 25.0)
   third-delay-norm                 ;; 29: tanh(third_delay_sec / 40.0)
   physics-unaccounted-norm         ;; 30: tanh(max(0, est_cum_inc - est_sunk - retained) / 4000.0)
   early-aggro-signal)              ;; 31: clamp(proxy_or_1b2g_or_early_pool_score, 0.0, 1.0)
  #:transparent)

(struct owm-state-prediction
  (workers
   bases
   gases
   army-val-p50
   army-val-p80
   army-val-unweighted-p50
   upgrades
   clade-shares)
  #:transparent)

;; -----------------------------------------------------------------------------
;; 1. Fast Numerically-Safe Flonum Primitives
;; -----------------------------------------------------------------------------

(define (->fl v [fallback 0.0])
  (cond
    [(flonum? v)
     (if (or (nan? v) (infinite? v)) fallback v)]
    [(real? v)
     (let ([f (real->double-flonum v)])
       (if (or (nan? f) (infinite? f)) fallback f))]
    [else fallback]))

(define (flclamp x lo hi)
  (flmin hi (flmax lo x)))

(define (flsigmoid z)
  (cond
    [(fl>= z 20.0) 1.0]   ; physics: float saturation guard
    [(fl<= z -20.0) 0.0]  ; physics: float saturation guard
    [else (fl/ 1.0 (fl+ 1.0 (flexp (fl- 0.0 z))))]))

(define (flsoftplus z)
  (cond
    [(fl>= z 20.0) z]           ; physics: asymptotic linear regime
    [(fl<= z -20.0) (flexp z)]  ; physics: asymptotic exponential tail
    [else
     (fl+ (flmax 0.0 z)
          (fllog (fl+ 1.0 (flexp (fl- 0.0 (flabs z))))))]))

(define (flexpm1-safe u)
  (let ([uc (flclamp u 0.0 12.0)]) ; physics: bounded non-negative log1p argument
    (fl- (flexp uc) 1.0)))

(define (fltanh-safe x)
  (cond
    [(fl>= x 15.0) 1.0]   ; physics: asymptotic tanh saturation
    [(fl<= x -15.0) -1.0] ; physics: asymptotic tanh saturation
    [else
     (let ([e2 (flexp (fl* -2.0 x))])
       (fl/ (fl- 1.0 e2) (fl+ 1.0 e2)))]))

(define (flgelu x)
  (cond
    [(fl>= x 10.0) x]    ; physics: asymptotic identity
    [(fl<= x -10.0) 0.0] ; physics: asymptotic zero
    [else
     (let* ([x3 (fl* x (fl* x x))]
            [inner (fl* SQRT-2-OVER-PI (fl+ x (fl* 0.044715 x3)))] ; physics: Hendrycks-Gimpel cubic coefficient
            [th (fltanh-safe inner)])
       (fl* 0.5 (fl* x (fl+ 1.0 th))))]))

(define (race->one-hot r-sym)
  (cond
    [(memq r-sym '(Zerg zerg))       (values 1.0 0.0 0.0)]
    [(memq r-sym '(Terran terran))   (values 0.0 1.0 0.0)]
    [(memq r-sym '(Protoss protoss)) (values 0.0 0.0 1.0)]
    [else (values 0.3333333333333333 0.3333333333333333 0.3333333333333333)])) ; physics: uniform unknown-race prior

;; -----------------------------------------------------------------------------
;; 2. Causal Resource-Conservation Envelope & Feature Constructor
;; -----------------------------------------------------------------------------

;; Computes `max(0.0, est_cum_income_weighted - est_sunk_non_army_weighted - retained_army_val_weighted)`
;; strictly from causal observations (zero omniscient enemy leakage).
(define (compute-causal-physics-unaccounted
         #:elapsed-sec [elapsed-sec 0.0]
         #:enemy-race [enemy-race 'Terran]
         #:confirmed-enemy-bases [confirmed-enemy-bases 1.0]
         #:confirmed-enemy-gases [confirmed-enemy-gases 0.0]
         #:recent-confirmed-empty-pads [recent-confirmed-empty-pads 0.0]
         #:stale-unscouted-pads [stale-unscouted-pads 3.0]
         #:confirmed-enemy-workers-killed [confirmed-enemy-workers-killed 0.0]
         #:seen-zerg-foundation-bldgs [seen-zerg-foundation-bldgs 0.0]
         #:confirmed-enemy-resources-killed [confirmed-enemy-resources-killed 0.0]
         #:confirmed-or-depleted-gas [confirmed-or-depleted-gas 0.0]
         #:seen-primary-prod [seen-primary-prod 0.0]
         #:seen-tech-prod [seen-tech-prod 0.0]
         #:seen-enemy-upgrades [seen-enemy-upgrades 0.0]
         #:fog-retained-army-val-weighted [fog-retained-army-val-weighted 0.0]
         #:nat-delay-sec [nat-delay-sec 0.0]
         #:third-delay-sec [third-delay-sec 0.0]
         #:early-aggro-signal [early-aggro-signal 0.0])
  (define t-sec (flmax 0.0 (->fl elapsed-sec)))
  (define conf-b (flmax 0.0 (->fl confirmed-enemy-bases)))
  (define conf-g (flmax 0.0 (->fl confirmed-enemy-gases)))
  (define empty-p (flmax 0.0 (->fl recent-confirmed-empty-pads)))
  (define unsc-p (flmax 0.0 (->fl stale-unscouted-pads)))
  (define wk-k (flmax 0.0 (->fl confirmed-enemy-workers-killed)))
  (define zb-cnt (if (memq enemy-race '(Zerg zerg))
                     (flmax 0.0 (->fl seen-zerg-foundation-bldgs))
                     0.0))
  (define res-k (flmax 0.0 (->fl confirmed-enemy-resources-killed)))
  (define dep-g (flmax 0.0 (->fl confirmed-or-depleted-gas)))
  (define prim-p (flmax 0.0 (->fl seen-primary-prod)))
  (define tech-p (flmax 0.0 (->fl seen-tech-prod)))
  (define seen-u (flmax 0.0 (->fl seen-enemy-upgrades)))
  (define ret-val (flmax 0.0 (->fl fog-retained-army-val-weighted)))
  (define nat-d (flmax 0.0 (->fl nat-delay-sec)))
  (define third-d (flmax 0.0 (->fl third-delay-sec)))
  (define aggro (flclamp (->fl early-aggro-signal) 0.0 1.0))

  (define-values (nat-s0 third-s0 w-cap th-cost)
    (cond
      [(memq enemy-race '(Zerg zerg))
       (values 52.0 165.0 72.0 325.0)]   ; pro-data: Zerg natural/3rd timings, worker cap & Hatchery+Drone cost
      [(memq enemy-race '(Protoss protoss))
       (values 92.0 255.0 68.0 400.0)]   ; pro-data: Protoss natural/3rd timings, worker cap & Nexus cost
      [else
       (values 102.0 275.0 64.0 400.0)])) ; pro-data: Terran natural/3rd timings, worker cap & CC cost

  (define exp-suppress
    (fl* (fl- 1.0 (fl* 0.55 aggro))      ; governor-param: aggro expansion suppression
         (fl- 1.0 (fl* 0.18 (flmin 3.0 empty-p))))) ; governor-param: cleared empty pad suppression
  (define p-nat
    (fl* exp-suppress (flsigmoid (fl/ (fl- t-sec (fl+ nat-s0 (fl+ nat-d 55.0))) 28.0)))) ; physics: 55s TownHall build + ramp
  (define p-third
    (if (fl>= (fl+ unsc-p conf-b) 1.5)   ; physics: requires available expansion pad
        (fl* exp-suppress (flsigmoid (fl/ (fl- t-sec (fl+ third-s0 (fl+ third-d 60.0))) 36.0))) ; physics: 3rd base completion ramp
        0.0))
  (define p-fourth
    (if (fl>= (fl+ unsc-p conf-b) 2.5)   ; physics: requires >= 3rd/4th pad availability
        (fl* exp-suppress (flsigmoid (fl/ (fl- t-sec (fl+ third-s0 (fl+ third-d 185.0))) 45.0))) ; pro-data: 4th base timing ramp
        0.0))
  (define est-bases
    (flmax conf-b (fl+ 1.0 (fl+ p-nat (fl+ p-third p-fourth)))))

  (define raw-w-grown
    (fl* 0.135 (fl* (flmax 0.0 (fl- t-sec 8.0)) (flmin 3.0 est-bases)))) ; physics: LotV worker production rate
  (define est-cur-workers
    (flclamp (fl- (fl+ 12.0 raw-w-grown) ; physics: 12 starting workers
                  (fl+ (fl* 0.60 wk-k) (fl* 0.45 zb-cnt))) ; physics: partial rebuild after worker losses/morphs
             6.0 w-cap))                 ; governor-param: [6, race-cap] active worker bounds
  (define est-active-gases
    (flmax conf-g (flclamp (fl* 1.45 (flmax 0.0 (fl- est-bases 0.45))) 0.0 6.0))) ; pro-data: geysers per active base
  (define cur-gas-workers
    (flmin (flmax 0.0 (fl- est-cur-workers 13.0)) (fl* 3.0 est-active-gases))) ; physics: 3 workers per geyser
  (define cur-min-workers
    (flmin (flmax 4.0 (fl- est-cur-workers cur-gas-workers)) (fl* 16.0 est-bases))) ; physics: 16 mineral workers per base
  (define avg-min-workers
    (fl* 0.50 (fl+ 12.0 cur-min-workers))) ; physics: trapezoidal time-average mineral harvesters
  (define mule-min-bonus
    (if (memq enemy-race '(Terran terran))
        (fl* 1.45 (fl* (flmax 0.0 (fl- t-sec 115.0)) (flmin 2.5 est-bases))) ; physics: Orbital MULE net of scans
        0.0))
  ;; 0.64 M/worker-sec net of mining transfers, patch depletion & harassment micro
  (define est-cum-min
    (fl+ mule-min-bonus
         (fl* 0.64 (fl* (flmax 0.0 (fl- t-sec 6.0)) avg-min-workers)))) ; pro-data: effective net mineral harvest rate

  ;; Staggered geyser harvest integral (geysers 1-2 from ~78s, geysers 3+ from ~205s)
  (define g12 (flmin 2.0 est-active-gases)) ; physics: main base geysers
  (define g3p (flmax 0.0 (fl- est-active-gases 2.0))) ; physics: expansion geysers
  (define est-cum-gas
    (flmax dep-g
           (fl+ (fl* 2.15 (fl* (flmax 0.0 (fl- t-sec 78.0)) g12))     ; pro-data: effective geyser 1-2 harvest
                (fl* 2.05 (fl* (flmax 0.0 (fl- t-sec 205.0)) g3p))))) ; pro-data: effective geyser 3+ harvest
  (define est-cum-income-weighted
    (fl+ est-cum-min (fl* 1.5 est-cum-gas))) ; physics: 1.0*M + 1.5*G cumulative income

  (define sunk-bases
    (fl* th-cost (flmax 0.0 (fl- est-bases 1.0)))) ; physics: non-starting TownHall investment
  (define sunk-workers
    (fl* 50.0 (flmax 0.0 (fl- (fl+ est-cur-workers zb-cnt) 12.0)))) ; physics: 50M per built/consumed worker
  (define sunk-supply
    (flmin 1850.0 (fl* 2.35 (flmax 0.0 (fl- t-sec 62.0))))) ; physics: supply depot/pylon/overlord mineral overhead
  (define est-tech-cnt
    (flmax tech-p (flclamp (fl* 0.010 (flmax 0.0 (fl- t-sec 135.0))) 0.0 3.5))) ; pro-data: expected tech/bay progression
  (define est-upg-cnt
    (flmax seen-u (flclamp (fl* 0.0085 (flmax 0.0 (fl- t-sec 215.0))) 0.0 5.0))) ; pro-data: expected upgrade progression
  (define sunk-infra-tech
    (fl+ (fl* 160.0 (flmax prim-p (fl* 1.25 est-bases))) ; physics: primary production + addon/static cost
         (fl+ (fl* 280.0 est-tech-cnt)   ; physics: weighted tech/bay building cost
              (fl* 312.5 est-upg-cnt)))) ; physics: 125M + 1.5*125G = 312.5 weighted upgrade cost
  (define float-ramp (flclamp (fl/ t-sec 240.0) 0.15 1.0)) ; governor-param: opening-to-midgame working float ramp
  (define transient-float
    (flmin 1150.0 (fl* float-ramp (fl+ 160.0 (fl* 160.0 est-bases))))) ; pro-data: working bank + in-progress queue float

  (define est-sunk-non-army-weighted
    (fl+ sunk-bases
         (fl+ sunk-workers
              (fl+ sunk-supply
                   (fl+ sunk-infra-tech
                        (fl+ res-k transient-float))))))
  (flmax 0.0 (fl- est-cum-income-weighted (fl+ est-sunk-non-army-weighted ret-val))))

(define (make-owm-obs-features
         #:our-race [our-race 'Terran]
         #:enemy-race [enemy-race 'Terran]
         #:elapsed-sec [elapsed-sec #f]
         #:frame [frame 0]
         #:our-workers [our-workers 12.0]
         #:our-bases [our-bases 1.0]
         #:our-army-val-weighted [our-army-val-weighted 0.0]
         #:own-total-resources-lost [own-total-resources-lost 0.0]
         #:confirmed-enemy-resources-killed [confirmed-enemy-resources-killed 0.0]
         #:confirmed-enemy-workers-killed [confirmed-enemy-workers-killed 0.0]
         #:seen-zerg-foundation-bldgs [seen-zerg-foundation-bldgs 0.0]
         #:confirmed-enemy-bases [confirmed-enemy-bases 1.0]
         #:recent-confirmed-empty-pads [recent-confirmed-empty-pads 0.0]
         #:stale-unscouted-pads [stale-unscouted-pads 3.0]
         #:confirmed-enemy-gases [confirmed-enemy-gases 0.0]
         #:confirmed-or-depleted-gas [confirmed-or-depleted-gas 0.0]
         #:decayed-seen-enemy-workers [decayed-seen-enemy-workers 0.0]
         #:seen-primary-prod [seen-primary-prod 0.0]
         #:seen-tech-prod [seen-tech-prod 0.0]
         #:seen-tech-tier [seen-tech-tier 0.0]
         #:seen-enemy-upgrades [seen-enemy-upgrades 0.0]
         #:visible-enemy-army-val-weighted [visible-enemy-army-val-weighted 0.0]
         #:fog-retained-army-val-weighted [fog-retained-army-val-weighted 0.0]
         #:dt-since-enemy-main-or-nat-seen [dt-since-enemy-main-or-nat-seen 60.0]
         #:dt-since-enemy-combat-seen [dt-since-enemy-combat-seen 45.0]
         #:nat-delay-sec [nat-delay-sec 0.0]
         #:third-delay-sec [third-delay-sec 0.0]
         #:est-cum-income-weighted [est-cum-income-weighted #f]
         #:est-sunk-non-army-weighted [est-sunk-non-army-weighted #f]
         #:physics-unaccounted-weighted [physics-unaccounted-weighted #f]
         #:early-aggro-signal [early-aggro-signal 0.0])
  (define-values (oz ot op) (race->one-hot our-race))
  (define-values (ez et ep) (race->one-hot enemy-race))
  (define t-sec
    (if (real? elapsed-sec)
        (flmax 0.0 (->fl elapsed-sec))
        (fl/ (flmax 0.0 (->fl frame)) 22.4))) ; physics: 22.4 Faster loops/sec
  (define ret-w (flmax 0.0 (->fl fog-retained-army-val-weighted)))
  (define zb-fl
    (if (memq enemy-race '(Zerg zerg))
        (flmax 0.0 (->fl seen-zerg-foundation-bldgs))
        0.0))
  (define raw-unacc
    (cond
      [(real? physics-unaccounted-weighted)
       (flmax 0.0 (->fl physics-unaccounted-weighted))]
      [(and (real? est-cum-income-weighted) (real? est-sunk-non-army-weighted))
       (flmax 0.0 (fl- (->fl est-cum-income-weighted)
                       (fl+ (->fl est-sunk-non-army-weighted) ret-w)))]
      [else
       (compute-causal-physics-unaccounted
        #:elapsed-sec t-sec
        #:enemy-race enemy-race
        #:confirmed-enemy-bases confirmed-enemy-bases
        #:confirmed-enemy-gases confirmed-enemy-gases
        #:recent-confirmed-empty-pads recent-confirmed-empty-pads
        #:stale-unscouted-pads stale-unscouted-pads
        #:confirmed-enemy-workers-killed confirmed-enemy-workers-killed
        #:seen-zerg-foundation-bldgs zb-fl
        #:confirmed-enemy-resources-killed confirmed-enemy-resources-killed
        #:confirmed-or-depleted-gas confirmed-or-depleted-gas
        #:seen-primary-prod seen-primary-prod
        #:seen-tech-prod seen-tech-prod
        #:seen-enemy-upgrades seen-enemy-upgrades
        #:fog-retained-army-val-weighted ret-w
        #:nat-delay-sec nat-delay-sec
        #:third-delay-sec third-delay-sec
        #:early-aggro-signal early-aggro-signal)]))

  (owm-obs-features
   oz ot op
   ez et ep
   (flclamp (fl/ t-sec OWM-NORM-ELAPSED-SEC) 0.0 OWM-MAX-ELAPSED-NORM)
   (flclamp (fl/ (flmax 0.0 (->fl our-workers)) OWM-NORM-OUR-WORKERS) 0.0 OWM-MAX-OUR-WORKERS-NORM)
   (flclamp (fl/ (flmax 0.0 (->fl our-bases)) OWM-NORM-BASES) 0.0 OWM-MAX-BASES-NORM)
   (flclamp (fltanh-safe (fl/ (flmax 0.0 (->fl our-army-val-weighted)) OWM-NORM-ARMY-WEIGHTED)) 0.0 1.0)
   (flclamp (fltanh-safe (fl/ (flmax 0.0 (->fl own-total-resources-lost)) OWM-NORM-LOST-RESOURCES)) 0.0 1.0)
   (flclamp (fltanh-safe (fl/ (flmax 0.0 (->fl confirmed-enemy-resources-killed)) OWM-NORM-LOST-RESOURCES)) 0.0 1.0)
   (flclamp (fl/ (flmax 0.0 (->fl confirmed-enemy-workers-killed)) OWM-NORM-ENEMY-WK-KILLED) 0.0 OWM-MAX-WK-KILLED-NORM)
   (flclamp (fl/ zb-fl OWM-NORM-ZERG-DRONE-BLDGS) 0.0 OWM-MAX-ZERG-BLDGS-NORM)
   (flclamp (fl/ (flmax 0.0 (->fl confirmed-enemy-bases)) OWM-NORM-BASES) 0.0 OWM-MAX-BASES-NORM)
   (flclamp (fl/ (flmax 0.0 (->fl recent-confirmed-empty-pads)) OWM-NORM-EMPTY-PADS) 0.0 1.0)
   (flclamp (fl/ (flmax 0.0 (->fl stale-unscouted-pads)) OWM-NORM-UNSCOUTED-PADS) 0.0 OWM-MAX-BASES-NORM)
   (flclamp (fl/ (flmax 0.0 (->fl confirmed-enemy-gases)) OWM-NORM-CONFIRMED-GASES) 0.0 OWM-MAX-BASES-NORM)
   (flclamp (fltanh-safe (fl/ (flmax 0.0 (->fl confirmed-or-depleted-gas)) OWM-NORM-SEEN-GAS-MINED)) 0.0 1.0)
   (flclamp (fl/ (flmax 0.0 (->fl decayed-seen-enemy-workers)) OWM-NORM-SEEN-WORKERS) 0.0 OWM-MAX-SEEN-WORKERS-NORM)
   (flclamp (fl/ (flmax 0.0 (->fl seen-primary-prod)) OWM-NORM-PRIMARY-PROD) 0.0 OWM-MAX-BASES-NORM)
   (flclamp (fl/ (flmax 0.0 (->fl seen-tech-prod)) OWM-NORM-TECH-PROD) 0.0 OWM-MAX-BASES-NORM)
   (flclamp (->fl seen-tech-tier) 0.0 1.0)
   (flclamp (fl/ (flmax 0.0 (->fl seen-enemy-upgrades)) OWM-NORM-UPGRADES) 0.0 OWM-MAX-BASES-NORM)
   (flclamp (fltanh-safe (fl/ (flmax 0.0 (->fl visible-enemy-army-val-weighted)) OWM-NORM-ARMY-WEIGHTED)) 0.0 1.0)
   (flclamp (fltanh-safe (fl/ ret-w OWM-NORM-ARMY-WEIGHTED)) 0.0 1.0)
   (flclamp (fl/ (flmax 0.0 (->fl dt-since-enemy-main-or-nat-seen)) OWM-NORM-HOME-STALE-SEC) 0.0 OWM-MAX-BASES-NORM)
   (flclamp (fl/ (flmax 0.0 (->fl dt-since-enemy-combat-seen)) OWM-NORM-CONTACT-STALE-SEC) 0.0 OWM-MAX-BASES-NORM)
   (flclamp (fltanh-safe (fl/ (flmax 0.0 (->fl nat-delay-sec)) OWM-NORM-NAT-DELAY-SEC)) 0.0 1.0)
   (flclamp (fltanh-safe (fl/ (flmax 0.0 (->fl third-delay-sec)) OWM-NORM-THIRD-DELAY-SEC)) 0.0 1.0)
   (flclamp (fltanh-safe (fl/ raw-unacc OWM-NORM-ARMY-WEIGHTED)) 0.0 1.0)
   (flclamp (->fl early-aggro-signal) 0.0 1.0)))

(define (owm-obs-features->flvector f)
  (cond
    [(flvector? f)
     (define v (make-flvector OWM-OBS-FEATURE-DIM 0.0))
     (define n (fxmin OWM-OBS-FEATURE-DIM (flvector-length f)))
     (for ([i (in-range n)])
       (flvector-set! v i (flclamp (->fl (flvector-ref f i)) -1.5 1.5))) ; governor-param: safe feature clamp
     v]
    [(owm-obs-features? f)
     (flvector
      (flclamp (->fl (owm-obs-features-is-our-zerg f)) 0.0 1.0)
      (flclamp (->fl (owm-obs-features-is-our-terran f)) 0.0 1.0)
      (flclamp (->fl (owm-obs-features-is-our-protoss f)) 0.0 1.0)
      (flclamp (->fl (owm-obs-features-is-enemy-zerg f)) 0.0 1.0)
      (flclamp (->fl (owm-obs-features-is-enemy-terran f)) 0.0 1.0)
      (flclamp (->fl (owm-obs-features-is-enemy-protoss f)) 0.0 1.0)
      (flclamp (->fl (owm-obs-features-elapsed-min-norm f)) 0.0 OWM-MAX-ELAPSED-NORM)
      (flclamp (->fl (owm-obs-features-our-workers-norm f)) 0.0 OWM-MAX-OUR-WORKERS-NORM)
      (flclamp (->fl (owm-obs-features-our-bases-norm f)) 0.0 OWM-MAX-BASES-NORM)
      (flclamp (->fl (owm-obs-features-our-army-val-norm f)) 0.0 1.0)
      (flclamp (->fl (owm-obs-features-own-lost-norm f)) 0.0 1.0)
      (flclamp (->fl (owm-obs-features-enemy-killed-norm f)) 0.0 1.0)
      (flclamp (->fl (owm-obs-features-enemy-wk-killed-norm f)) 0.0 OWM-MAX-WK-KILLED-NORM)
      (flclamp (->fl (owm-obs-features-enemy-zerg-drones-consumed-norm f)) 0.0 OWM-MAX-ZERG-BLDGS-NORM)
      (flclamp (->fl (owm-obs-features-confirmed-bases-norm f)) 0.0 OWM-MAX-BASES-NORM)
      (flclamp (->fl (owm-obs-features-confirmed-empty-pads-norm f)) 0.0 1.0)
      (flclamp (->fl (owm-obs-features-unscouted-pads-norm f)) 0.0 OWM-MAX-BASES-NORM)
      (flclamp (->fl (owm-obs-features-confirmed-gases-norm f)) 0.0 OWM-MAX-BASES-NORM)
      (flclamp (->fl (owm-obs-features-seen-gas-mined-norm f)) 0.0 1.0)
      (flclamp (->fl (owm-obs-features-seen-workers-norm f)) 0.0 OWM-MAX-SEEN-WORKERS-NORM)
      (flclamp (->fl (owm-obs-features-seen-primary-prod-norm f)) 0.0 OWM-MAX-BASES-NORM)
      (flclamp (->fl (owm-obs-features-seen-tech-prod-norm f)) 0.0 OWM-MAX-BASES-NORM)
      (flclamp (->fl (owm-obs-features-seen-tech-tier f)) 0.0 1.0)
      (flclamp (->fl (owm-obs-features-seen-upgrades-norm f)) 0.0 OWM-MAX-BASES-NORM)
      (flclamp (->fl (owm-obs-features-visible-army-val-norm f)) 0.0 1.0)
      (flclamp (->fl (owm-obs-features-retained-army-val-norm f)) 0.0 1.0)
      (flclamp (->fl (owm-obs-features-home-staleness f)) 0.0 OWM-MAX-BASES-NORM)
      (flclamp (->fl (owm-obs-features-contact-staleness f)) 0.0 OWM-MAX-BASES-NORM)
      (flclamp (->fl (owm-obs-features-nat-delay-norm f)) 0.0 1.0)
      (flclamp (->fl (owm-obs-features-third-delay-norm f)) 0.0 1.0)
      (flclamp (->fl (owm-obs-features-physics-unaccounted-norm f)) 0.0 1.0)
      (flclamp (->fl (owm-obs-features-early-aggro-signal f)) 0.0 1.0))]
    [else
     (make-flvector OWM-OBS-FEATURE-DIM 0.0)]))

(define (flvector->owm-obs-features v)
  (define x (owm-obs-features->flvector v))
  (owm-obs-features
   (flvector-ref x 0)  (flvector-ref x 1)  (flvector-ref x 2)
   (flvector-ref x 3)  (flvector-ref x 4)  (flvector-ref x 5)
   (flvector-ref x 6)  (flvector-ref x 7)  (flvector-ref x 8)
   (flvector-ref x 9)  (flvector-ref x 10) (flvector-ref x 11)
   (flvector-ref x 12) (flvector-ref x 13) (flvector-ref x 14)
   (flvector-ref x 15) (flvector-ref x 16) (flvector-ref x 17)
   (flvector-ref x 18) (flvector-ref x 19) (flvector-ref x 20)
   (flvector-ref x 21) (flvector-ref x 22) (flvector-ref x 23)
   (flvector-ref x 24) (flvector-ref x 25) (flvector-ref x 26)
   (flvector-ref x 27) (flvector-ref x 28) (flvector-ref x 29)
   (flvector-ref x 30) (flvector-ref x 31)))

;; -----------------------------------------------------------------------------
;; 3. Forward MLP + Linear Skip & Physical Boundary Decoder
;; -----------------------------------------------------------------------------

;; `1.0` normally; when `scouted-enemy-main? = #t` AND `confirmed-bases <= 0` AND
;; `seen-prod-count <= 0`, decays to `0.08` so wiped-out remnant opponents never
;; receive phantom 4,000-army ghosts.
(define (compute-owm-alive-gate
         #:scouted-enemy-main? [scouted-enemy-main? #f]
         #:confirmed-bases [confirmed-bases 1.0]
         #:seen-prod-count [seen-prod-count 1.0])
  (define cb (flmax 0.0 (->fl confirmed-bases)))
  (define sp (flmax 0.0 (->fl seen-prod-count)))
  (cond
    [(not scouted-enemy-main?) 1.0] ; physics: unscouted enemy main has active economy
    [(fl> cb 0.0) 1.0]              ; physics: >= 1 confirmed TownHall keeps economy alive
    [(fl<= sp 0.0) OWM-WIPED-ALIVE-GATE] ; governor-param: 0.08 wiped-remnant alive gate
    [else
     (fl+ OWM-WIPED-ALIVE-GATE
          (fl* OWM-REMNANT-PROD-SPAN (fltanh-safe (fl* 0.5 sp))))])) ; governor-param: surviving proxy/remnant prod gate

(define (evaluate-owm-state-raw-logits-with-weights x w-skip b-out w1 b1 w2 b2 w3)
  (define xv (owm-obs-features->flvector x))
  (define h1 (make-flvector OWM-STATE-H1-DIM 0.0))
  (for ([i (in-range OWM-STATE-H1-DIM)])
    (define row (fx* i OWM-STATE-IN-DIM))
    (define s
      (for/fold ([acc (flvector-ref b1 i)]) ([j (in-range OWM-STATE-IN-DIM)])
        (fl+ acc (fl* (flvector-ref w1 (fx+ row j)) (flvector-ref xv j)))))
    (flvector-set! h1 i (flgelu s)))
  (define h2 (make-flvector OWM-STATE-H2-DIM 0.0))
  (for ([i (in-range OWM-STATE-H2-DIM)])
    (define row (fx* i OWM-STATE-H1-DIM))
    (define s
      (for/fold ([acc (flvector-ref b2 i)]) ([j (in-range OWM-STATE-H1-DIM)])
        (fl+ acc (fl* (flvector-ref w2 (fx+ row j)) (flvector-ref h1 j)))))
    (flvector-set! h2 i (flgelu s)))
  (define z-out (make-flvector OWM-STATE-OUT-DIM 0.0))
  (for ([k (in-range OWM-STATE-OUT-DIM)])
    (define srow (fx* k OWM-STATE-IN-DIM))
    (define rrow (fx* k OWM-STATE-H2-DIM))
    (define sz
      (for/fold ([acc (flvector-ref b-out k)]) ([j (in-range OWM-STATE-IN-DIM)])
        (fl+ acc (fl* (flvector-ref w-skip (fx+ srow j)) (flvector-ref xv j)))))
    (define rz
      (for/fold ([acc sz]) ([j (in-range OWM-STATE-H2-DIM)])
        (fl+ acc (fl* (flvector-ref w3 (fx+ rrow j)) (flvector-ref h2 j)))))
    (flvector-set! z-out k rz))
  z-out)

(define (evaluate-owm-state-raw-logits x)
  (evaluate-owm-state-raw-logits-with-weights
   x
   OWM-STATE-W-SKIP OWM-STATE-B-OUT
   OWM-STATE-W1 OWM-STATE-B1
   OWM-STATE-W2 OWM-STATE-B2
   OWM-STATE-W3))

(define (decode-owm-state-logits
         z
         #:visible-army-val-weighted [visible-army-val-weighted 0.0]
         #:visible-army-val-unweighted [visible-army-val-unweighted 0.0]
         #:confirmed-bases [confirmed-bases 0.0]
         #:confirmed-gases [confirmed-gases 0.0]
         #:seen-prod-count [seen-prod-count 0.0]
         #:scouted-enemy-main? [scouted-enemy-main? #f]
         #:seen-upgrades [seen-upgrades 0.0])
  (define vis-w (flmax 0.0 (->fl visible-army-val-weighted)))
  (define vis-unw (flmax 0.0 (->fl visible-army-val-unweighted)))
  (define conf-b (flclamp (->fl confirmed-bases) 0.0 OWM-MAX-PRED-BASES))
  (define conf-g (flclamp (->fl confirmed-gases) 0.0 OWM-MAX-PRED-GASES))
  (define seen-u (flclamp (->fl seen-upgrades) 0.0 OWM-MAX-PRED-UPGRADES))
  (define alive-gate
    (compute-owm-alive-gate
     #:scouted-enemy-main? scouted-enemy-main?
     #:confirmed-bases conf-b
     #:seen-prod-count seen-prod-count))

  ;; Scalar heads 0..6
  (define w-raw (fl* OWM-MAX-PRED-WORKERS (flsigmoid (->fl (flvector-ref z 0)))))
  (define workers (flclamp (fl* alive-gate w-raw) 0.0 OWM-MAX-PRED-WORKERS))

  (define b-raw (fl* OWM-MAX-PRED-BASES (flsigmoid (->fl (flvector-ref z 1)))))
  (define bases (flclamp (flmax conf-b (fl* alive-gate b-raw)) conf-b OWM-MAX-PRED-BASES))

  (define g-raw (fl* OWM-MAX-PRED-GASES (flsigmoid (->fl (flvector-ref z 2)))))
  (define gases (flclamp (flmax conf-g (fl* alive-gate g-raw)) conf-g OWM-MAX-PRED-GASES))

  (define u-50 (flclamp (flsoftplus (->fl (flvector-ref z 3))) 0.0 OWM-MAX-LOG1P-UNSEEN-P50))
  (define unseen-50 (fl* alive-gate (flexpm1-safe u-50)))
  (define army-val-p50 (fl+ vis-w unseen-50))

  (define u-80 (flclamp (flsoftplus (->fl (flvector-ref z 4))) 0.0 OWM-MAX-LOG1P-SPREAD-P80))
  (define spread-80 (fl* alive-gate (flexpm1-safe u-80)))
  (define army-val-p80 (fl+ army-val-p50 spread-80))

  (define unw-ratio
    (fl+ OWM-UNWEIGHTED-RATIO-MIN
         (fl* OWM-UNWEIGHTED-RATIO-SPAN (flsigmoid (->fl (flvector-ref z 5))))))
  (define army-val-unweighted-p50
    (flmax vis-unw (flround (fl+ vis-unw (fl* unseen-50 unw-ratio)))))

  (define upg-raw (fl* OWM-MAX-PRED-UPGRADES (flsigmoid (->fl (flvector-ref z 6)))))
  (define upgrades (flclamp (flmax seen-u upg-raw) seen-u OWM-MAX-PRED-UPGRADES))

  ;; 5-clade softmax simplex (heads 7..11)
  (define c0 (->fl (flvector-ref z 7)))
  (define c1 (->fl (flvector-ref z 8)))
  (define c2 (->fl (flvector-ref z 9)))
  (define c3 (->fl (flvector-ref z 10)))
  (define c4 (->fl (flvector-ref z 11)))
  (define cmax (flmax (flmax (flmax c0 c1) (flmax c2 c3)) c4))
  (define e0 (flexp (flclamp (fl- c0 cmax) -40.0 0.0))) ; physics: softmax underflow guard
  (define e1 (flexp (flclamp (fl- c1 cmax) -40.0 0.0))) ; physics: softmax underflow guard
  (define e2 (flexp (flclamp (fl- c2 cmax) -40.0 0.0))) ; physics: softmax underflow guard
  (define e3 (flexp (flclamp (fl- c3 cmax) -40.0 0.0))) ; physics: softmax underflow guard
  (define e4 (flexp (flclamp (fl- c4 cmax) -40.0 0.0))) ; physics: softmax underflow guard
  (define esum (flmax 1e-15 (fl+ (fl+ (fl+ e0 e1) (fl+ e2 e3)) e4))) ; physics: positive simplex normalizer
  (define clade-shares
    (hasheq 'bio-light         (fl/ e0 esum)
            'armored-mech-robo (fl/ e1 esum)
            'splash-siege      (fl/ e2 esum)
            'flyer-harass      (fl/ e3 esum)
            'capital-air       (fl/ e4 esum)))

  (owm-state-prediction
   workers
   bases
   gases
   army-val-p50
   army-val-p80
   army-val-unweighted-p50
   upgrades
   clade-shares))

(define (infer-visible-from-tanh-norm tn)
  (define c (flclamp tn 0.0 0.9999)) ; physics: finite atanh domain guard
  (if (fl<= c 0.0)
      0.0
      (fl* OWM-NORM-ARMY-WEIGHTED (fl* 0.5 (fllog (fl/ (fl+ 1.0 c) (fl- 1.0 c)))))))

(define (evaluate-owm-state-net-flvec
         xv-raw
         #:visible-army-val-weighted [visible-army-val-weighted #f]
         #:visible-army-val-unweighted [visible-army-val-unweighted #f]
         #:confirmed-bases [confirmed-bases #f]
         #:confirmed-gases [confirmed-gases #f]
         #:seen-prod-count [seen-prod-count #f]
         #:scouted-enemy-main? [scouted-enemy-main? #f]
         #:seen-upgrades [seen-upgrades #f])
  (define xv (owm-obs-features->flvector xv-raw))
  (define eff-vis-w
    (if (real? visible-army-val-weighted)
        (flmax 0.0 (->fl visible-army-val-weighted))
        (infer-visible-from-tanh-norm (flvector-ref xv 24))))
  (define eff-vis-unw
    (if (real? visible-army-val-unweighted)
        (flmax 0.0 (->fl visible-army-val-unweighted))
        (flround (fl* 0.82 eff-vis-w)))) ; pro-data: typical unweighted/weighted visible fallback
  (define eff-conf-b
    (if (real? confirmed-bases)
        (flmax 0.0 (->fl confirmed-bases))
        (fl* OWM-NORM-BASES (flvector-ref xv 14))))
  (define eff-conf-g
    (if (real? confirmed-gases)
        (flmax 0.0 (->fl confirmed-gases))
        (fl* OWM-NORM-CONFIRMED-GASES (flvector-ref xv 17))))
  (define eff-seen-prod
    (if (real? seen-prod-count)
        (flmax 0.0 (->fl seen-prod-count))
        (fl+ (fl* OWM-NORM-PRIMARY-PROD (flvector-ref xv 20))
             (fl* OWM-NORM-TECH-PROD (flvector-ref xv 21)))))
  (define eff-seen-u
    (if (real? seen-upgrades)
        (flmax 0.0 (->fl seen-upgrades))
        (fl* OWM-NORM-UPGRADES (flvector-ref xv 23))))
  (define z (evaluate-owm-state-raw-logits xv))
  (decode-owm-state-logits
   z
   #:visible-army-val-weighted eff-vis-w
   #:visible-army-val-unweighted eff-vis-unw
   #:confirmed-bases eff-conf-b
   #:confirmed-gases eff-conf-g
   #:seen-prod-count eff-seen-prod
   #:scouted-enemy-main? scouted-enemy-main?
   #:seen-upgrades eff-seen-u))

(define (evaluate-owm-state-net
         obs-feats
         #:visible-army-val-weighted [visible-army-val-weighted #f]
         #:visible-army-val-unweighted [visible-army-val-unweighted #f]
         #:confirmed-bases [confirmed-bases #f]
         #:confirmed-gases [confirmed-gases #f]
         #:seen-prod-count [seen-prod-count #f]
         #:scouted-enemy-main? [scouted-enemy-main? #f]
         #:seen-upgrades [seen-upgrades #f])
  (evaluate-owm-state-net-flvec
   (owm-obs-features->flvector obs-feats)
   #:visible-army-val-weighted visible-army-val-weighted
   #:visible-army-val-unweighted visible-army-val-unweighted
   #:confirmed-bases confirmed-bases
   #:confirmed-gases confirmed-gases
   #:seen-prod-count seen-prod-count
   #:scouted-enemy-main? scouted-enemy-main?
   #:seen-upgrades seen-upgrades))

(define (format-owm-state-prediction-line pred)
  (define cs (owm-state-prediction-clade-shares pred))
  (format "[OWM_NET] w=~a b=~a g=~a arm50=~a arm80=~a unw50=~a upg=~a clades=(bio=~a,mech=~a,spl=~a,fly=~a,cap=~a)"
          (~r (owm-state-prediction-workers pred) #:precision '(= 1))
          (~r (owm-state-prediction-bases pred) #:precision '(= 2))
          (~r (owm-state-prediction-gases pred) #:precision '(= 2))
          (exact-round (owm-state-prediction-army-val-p50 pred))
          (exact-round (owm-state-prediction-army-val-p80 pred))
          (exact-round (owm-state-prediction-army-val-unweighted-p50 pred))
          (~r (owm-state-prediction-upgrades pred) #:precision '(= 2))
          (~r (hash-ref cs 'bio-light 0.0) #:precision '(= 2))
          (~r (hash-ref cs 'armored-mech-robo 0.0) #:precision '(= 2))
          (~r (hash-ref cs 'splash-siege 0.0) #:precision '(= 2))
          (~r (hash-ref cs 'flyer-harass 0.0) #:precision '(= 2))
          (~r (hash-ref cs 'capital-air 0.0) #:precision '(= 2))))
