#lang racket/base

;; =============================================================================
;; Compiled Pro-Corpus Matchup Curves (Loop 88A)
;;
;; Single source of truth for Pro-backed macro timing and curve targets across
;; all 9 matchups (PvP/PvT/PvZ/TvP/TvT/TvZ/ZvP/ZvT/ZvZ), compiled directly
;; from `tools/iteration-loop/pro_baselines.json` (298 LotV replays, 596
;; perspectives, 6,478 checkpoints).
;; =============================================================================

(require racket/list
         racket/match
         (except-in "../pro-corpus-data.rkt" SC2-SECONDS->FRAMES))

(provide SC2-FRAMES-PER-SEC
         (struct-out pro-matchup-curve)
         pro-matchup-key
         lookup-pro-matchup-curve
         pro-curve-interpolate
         pro-target-workers-at
         pro-macro-target-workers-at
         pro-target-army-supply-at
         pro-target-army-value-at
         pro-target-bases-at
         pro-target-prod-count-at
         pro-target-primary-prod-at
         pro-target-queens-at
         pro-natural-frame
         pro-natural-supply
         pro-third-frame
         pro-gas1-frame
         pro-gas2-frame
         pro-gas-worker-thresholds
         PRO-MULTI-BASE-INFRA-WORKER-KNOTS
         PRO-INFRA-WORKERS-KNOT-1
         PRO-INFRA-WORKERS-KNOT-2
         PRO-INFRA-WORKERS-KNOT-3
         PRO-INFRA-WORKERS-KNOT-4
         PRO-TVZ-GHOST-ACADEMY-SEC
         pro-terran-target-barracks
         pro-protoss-target-gateways
         pro-desired-upgrade-bays
         (struct-out pro-curve-checkpoint)
         pro-benchmark-at
         pro-target-geysers-at
         ;; 6-Situation Empirical Unit, Building, Safety-Ratio & Clade Curves
         PRO-SITUATION-IDS
         PRO-SITUATION-GRID-STEP-SEC
         PRO-SITUATION-GRID-MAX-SEC
         PRO-SITUATION-KNOTS
         PRO-SITUATIONAL-CURVES
         (struct-out pro-situational-curve)
         resolve-pro-situation-sym
         lookup-pro-situational-curve
         pro-situational-prior-weights
         pro-situational-metric-at
         pro-situational-metric-band-at
         pro-situational-blended-target
         pro-situational-blended-band
         infer-pro-situation-posterior
         pro-situational-target-workers-at
         pro-situational-target-bases-at
         pro-situational-army-per-worker-at
         pro-situational-target-army-val-at
         pro-situational-upgrade-bays-at
         pro-situational-facility-shares-at
         pro-situational-clade-priors-at)

(define (frame->sec frame)
  (/ (max 0.0 (exact->inexact frame)) SC2-FRAMES-PER-SEC))

;; 4-5 base pro infrastructure scaling worker knots (46 / 54 / 62 / 70 workers)
;; and pro mid-to-late tech timing baselines.
(define PRO-INFRA-WORKERS-KNOT-1 46)
(define PRO-INFRA-WORKERS-KNOT-2 54)
(define PRO-INFRA-WORKERS-KNOT-3 62)
(define PRO-INFRA-WORKERS-KNOT-4 70)
(define PRO-MULTI-BASE-INFRA-WORKER-KNOTS
  (list PRO-INFRA-WORKERS-KNOT-1
        PRO-INFRA-WORKERS-KNOT-2
        PRO-INFRA-WORKERS-KNOT-3
        PRO-INFRA-WORKERS-KNOT-4))
(define PRO-TVZ-GHOST-ACADEMY-SEC 420.0)

(define (pro-terran-target-barracks active-bases workers frame-sec)
  (cond
    [(and (>= active-bases 5)
          (or (>= workers PRO-INFRA-WORKERS-KNOT-3)
              (>= frame-sec 540.0)))
     10]
    [(and (>= active-bases 4)
          (or (>= workers PRO-INFRA-WORKERS-KNOT-2)
              (>= frame-sec 480.0)))
     8]
    [(and (>= active-bases 3)
          (or (>= workers PRO-INFRA-WORKERS-KNOT-3)
              (and (>= workers PRO-INFRA-WORKERS-KNOT-2) (>= frame-sec 450.0))))
     8]
    [(and (>= active-bases 3)
          (>= workers PRO-INFRA-WORKERS-KNOT-2))
     6]
    [(or (>= active-bases 3)
         (>= frame-sec 480.0)
         (>= workers PRO-INFRA-WORKERS-KNOT-1)
         (>= workers 44))
     5]
    [(or (>= frame-sec 420.0) (>= workers 38)) 4]
    [(or (>= frame-sec 330.0) (>= workers 30)) 3]
    [else 2]))

(define (pro-protoss-target-gateways active-bases workers frame-sec)
  (cond
    [(and (>= active-bases 5)
          (or (>= workers PRO-INFRA-WORKERS-KNOT-4)
              (>= workers PRO-INFRA-WORKERS-KNOT-3)))
     14]
    [(and (>= active-bases 4)
          (or (>= workers PRO-INFRA-WORKERS-KNOT-2)
              (>= frame-sec 480.0)))
     11]
    [(>= active-bases 4) 10]
    [(>= active-bases 3) 8]
    [(or (>= workers 32) (>= frame-sec 270.0)) 6]
    [(or (>= workers 24) (>= frame-sec 180.0)) 4]
    [else 3]))

(define (pro-desired-upgrade-bays race active-bases workers
                                  #:scenario [scenario #f]
                                  #:scenario-weights [scenario-weights #f]
                                  #:threat-covered? [threat-covered? #t]
                                  #:army-parity-ratio [army-parity-ratio 1.0]
                                  #:primary-prod-cnt [primary-prod-cnt #f])
  (define committed-reg
    (cond
      [(symbol? scenario) scenario]
      [(pair? scenario-weights)
       (define-values (reg _pprob)
         (select-committed-scenario-regime scenario-weights
                                           #:threat-covered? threat-covered?))
       reg]
      [else #f]))
  (define parity-ok?
    (and threat-covered?
         (>= (exact->inexact army-parity-ratio) 0.85))) ; pro-data: >=0.85x army parity required before 2nd upgrade bay (#5197581)
  (define backbone-ok?
    (or (not (memq race '(Terran Protoss)))
        (not (exact-integer? primary-prod-cnt))
        (>= primary-prod-cnt 5))) ; pro-data: >=5 Barracks/Gateways backbone required before dual upgrade bays (#5197581)
  (cond
    ;; Under uncovered threat, <0.85x army parity, or <5 primary Rax/Gate backbone on <4 bases, stay on 1 upgrade bay
    ;; so 150M-300M/100G-200G routes into combat survival units & production facilities rather than dual upgrades.
    [(and (or (not parity-ok?) (not backbone-ok?))
          (< active-bases 4))
     1]
    [(and committed-reg
          (not threat-covered?)
          (memq committed-reg '(one-base-pressure-or-cheese defensive-anti-allin two-base-timing))
          (< active-bases 4))
     1]
    [(and (eq? committed-reg 'one-base-pressure-or-cheese)
          (< active-bases 3))
     1]
    [(and (memq race '(Terran Protoss Zerg))
          (>= active-bases 3)
          (>= workers 38))
     2]
    [(and (memq race '(Terran Protoss))
          (>= active-bases 3))
     2]
    [(and (memq race '(Terran Protoss))
          parity-ok?
          backbone-ok?
          (memq committed-reg '(macro-3base tech-harass-expand))
          (>= active-bases 2)
          (>= workers PRO-INFRA-WORKERS-KNOT-1))
     2]
    [else 1]))

(define (pro-target-workers-at race enemy-race frame
                               #:scenario [scenario #f]
                               #:scenario-weights [scenario-weights #f])
  (define sec (frame->sec frame))
  (cond
    [(symbol? scenario)
     (pro-scenario-workers-at (pro-matchup-key race enemy-race) scenario sec)]
    [(pair? scenario-weights)
     (pro-scenario-blended-target (pro-matchup-key race enemy-race) scenario-weights 'workers sec)]
    [else
     (define c (lookup-pro-matchup-curve race enemy-race))
     (pro-curve-interpolate (pro-matchup-curve-worker-curve c) sec)]))

;; Unclamped macro-economy physical saturation worker target for safe unbreached
;; TownHalls (free from 1-base cheese & harass-loss skew in `pro-target-workers-at`).
;; Preserves the exact `pro-target-workers-at` contract for scorer/curve tests.
(define (pro-macro-target-workers-at race enemy-race frame
                                     #:active-bases [active-bases #f]
                                     #:active-geysers [active-geysers 0]
                                     #:rich-geysers [rich-geysers 0]
                                     #:pretrain-pend [pretrain-pend 0]
                                     #:macro-cap [macro-cap #f])
  (define sec (frame->sec frame))
  (define curve-default (pro-target-workers-at race enemy-race frame))
  (define curve-3b (pro-target-workers-at race enemy-race frame #:scenario 'macro-3base))
  (define race-cap
    (if (real? macro-cap)
        (exact->inexact macro-cap)
        (case race
          [(Zerg)    76.0] ; pro-data: Zerg macro economy ceiling
          [(Protoss) 70.0] ; pro-data: Protoss macro economy ceiling
          [else      66.0]))) ; pro-data: Terran macro economy ceiling (MULE-adjusted)
  (if (and (exact-integer? active-bases) (> active-bases 0))
      (let* ([std-g (max 0 (- active-geysers rich-geysers))]
             [pt-builder-buf
              (if (and (memq race '(Terran Protoss)) (>= sec 240.0) (= active-bases 2))
                  (* 2 active-bases) ; physics: +2 builders/pre-transfer buffer per active P/T base on 2 bases (42 on 2b+2g)
                  0)]
             [phys-sat
              (+ (* 16 active-bases) ; sc2-constant: 16 optimal mineral harvesters per base
                 (* 3 std-g) ; sc2-constant: 3 optimal harvesters per standard Vespene geyser
                 (* 2 (max 0 rich-geysers)) ; physics: 2 optimal harvesters per rich Vespene geyser
                 (max 0 pretrain-pend)
                 pt-builder-buf)])
        (min race-cap
             (max curve-default
                  curve-3b
                  (exact->inexact phys-sat))))
      (let ([cont-ramp
             (cond
               [(<= sec 120.0) (+ 12.0 (/ sec 12.0))] ; physics: 1 TownHall continuous 12s worker train (12->22)
               [(<= sec 300.0) (+ 22.0 (* (/ 1.0 8.5) (- sec 120.0)))] ; physics: 1->2 TownHall ramp (22@2m -> ~43@5m)
               [else           (+ 43.0 (* (/ 1.0 6.0) (- sec 300.0)))])]) ; physics: 2->3 TownHall ramp (43@5m -> 63@7m -> cap)
        (min race-cap (max curve-default curve-3b cont-ramp)))))

(define (pro-target-army-supply-at race enemy-race frame
                                   #:scenario [scenario #f]
                                   #:scenario-weights [scenario-weights #f])
  (define sec (frame->sec frame))
  (cond
    [(symbol? scenario)
     (pro-scenario-metric-at (pro-matchup-key race enemy-race) scenario 'army-supply sec)]
    [(pair? scenario-weights)
     (pro-scenario-blended-target (pro-matchup-key race enemy-race) scenario-weights 'army-supply sec)]
    [else
     (define c (lookup-pro-matchup-curve race enemy-race))
     (pro-curve-interpolate (pro-matchup-curve-army-sup-curve c) sec)]))

(define (pro-target-army-value-at race enemy-race frame
                                  #:scenario [scenario #f]
                                  #:scenario-weights [scenario-weights #f])
  (define sec (frame->sec frame))
  (cond
    [(symbol? scenario)
     (pro-scenario-metric-at (pro-matchup-key race enemy-race) scenario 'army-value sec)]
    [(pair? scenario-weights)
     (pro-scenario-blended-target (pro-matchup-key race enemy-race) scenario-weights 'army-value sec)]
    [else
     (define c (lookup-pro-matchup-curve race enemy-race))
     (pro-curve-interpolate (pro-matchup-curve-army-val-curve c) sec)]))

(define (pro-target-prod-count-at race enemy-race frame
                                  #:scenario [scenario #f]
                                  #:scenario-weights [scenario-weights #f])
  (define c (lookup-pro-matchup-curve race enemy-race))
  (define base-prod (pro-curve-interpolate (pro-matchup-curve-prod-cnt-curve c) (frame->sec frame)))
  (cond
    [(or (eq? scenario 'one-base-pressure-or-cheese)
         (eq? scenario 'two-base-timing))
     (max base-prod (+ base-prod 1.0))]
    [else base-prod]))

(define (pro-target-primary-prod-at race enemy-race frame
                                    #:scenario [scenario #f]
                                    #:scenario-weights [scenario-weights #f])
  (define c (lookup-pro-matchup-curve race enemy-race))
  (pro-curve-interpolate (pro-matchup-curve-primary-prod-curve c) (frame->sec frame)))

(define (pro-target-queens-at race enemy-race frame
                              #:scenario [scenario #f]
                              #:scenario-weights [scenario-weights #f])
  (define c (lookup-pro-matchup-curve race enemy-race))
  (pro-curve-interpolate (pro-matchup-curve-queen-curve c) (frame->sec frame)))

(define (pro-target-bases-at race enemy-race frame
                             #:scenario [scenario #f]
                             #:scenario-weights [scenario-weights #f]
                             #:threat-covered? [threat-covered? #t])
  (define sec (frame->sec frame))
  (cond
    [(symbol? scenario)
     (define mu (pro-matchup-key race enemy-race))
     (define bkt (lookup-pro-scenario-bucket mu scenario))
     (define curve-b
       (max 1 (inexact->exact (round (pro-scenario-expected-bases-at mu scenario sec)))))
     (define timing-b
       (cond
         [(>= sec (pro-scenario-bucket-expected-third-sec bkt)) 3]
         [(>= sec (pro-scenario-bucket-expected-nat-sec bkt)) 2]
         [else 1]))
     (max curve-b timing-b)]
    [(pair? scenario-weights)
     (pro-scenario-committed-bases-at (pro-matchup-key race enemy-race)
                                      sec
                                      scenario-weights
                                      #:threat-covered? threat-covered?)]
    [else
     (define c (lookup-pro-matchup-curve race enemy-race))
     (define nat-s (pro-matchup-curve-nat-sec c))
     (define third-s (pro-matchup-curve-third-sec c))
     (define fourth-s (+ third-s 150.0))
     (define fifth-s (+ fourth-s 140.0))
     (cond
       [(>= sec fifth-s) 5]
       [(>= sec fourth-s) 4]
       [(>= sec third-s) 3]
       [(>= sec nat-s) 2]
       [else 1])]))

(define (pro-natural-frame race enemy-race
                           #:scenario [scenario #f]
                           #:scenario-weights [scenario-weights #f])
  (define nat-s
    (cond
      [(symbol? scenario)
       (pro-scenario-expected-nat-sec (pro-matchup-key race enemy-race) scenario)]
      [(pair? scenario-weights)
       (pro-scenario-blended-target (pro-matchup-key race enemy-race) scenario-weights 'expected-nat-sec 0.0)]
      [else
       (pro-matchup-curve-nat-sec (lookup-pro-matchup-curve race enemy-race))]))
  (inexact->exact (round (* nat-s SC2-FRAMES-PER-SEC))))

(define (pro-natural-supply race enemy-race)
  (pro-matchup-curve-nat-supply (lookup-pro-matchup-curve race enemy-race)))

(define (pro-third-frame race enemy-race
                         #:scenario [scenario #f]
                         #:scenario-weights [scenario-weights #f]
                         #:threat-covered? [threat-covered? #t])
  (define third-s
    (cond
      [(symbol? scenario)
       (pro-scenario-expected-third-sec (pro-matchup-key race enemy-race) scenario)]
      [(pair? scenario-weights)
       (pro-scenario-committed-third-sec (pro-matchup-key race enemy-race)
                                         scenario-weights
                                         #:threat-covered? threat-covered?)]
      [else
       (pro-matchup-curve-third-sec (lookup-pro-matchup-curve race enemy-race))]))
  (inexact->exact (round (* third-s SC2-FRAMES-PER-SEC))))

(define (pro-gas1-frame race enemy-race)
  (inexact->exact (round (* (pro-matchup-curve-gas1-sec (lookup-pro-matchup-curve race enemy-race))
                            SC2-FRAMES-PER-SEC))))

(define (pro-gas2-frame race enemy-race)
  (inexact->exact (round (* (pro-matchup-curve-gas2-sec (lookup-pro-matchup-curve race enemy-race))
                            SC2-FRAMES-PER-SEC))))

(define (pro-gas-worker-thresholds race enemy-race)
  (pro-matchup-curve-gas-worker-thresholds (lookup-pro-matchup-curve race enemy-race)))

(struct pro-curve-checkpoint
  (sec
   target-workers
   target-started-bases
   target-completed-bases
   target-geysers
   target-army-supply
   target-army-value
   target-upgrades-p50
   max-supply-block-ratio)
  #:transparent)

(define (pro-target-geysers-at race enemy-race frame workers total-bases)
  (define c (lookup-pro-matchup-curve race enemy-race))
  (define sec (frame->sec frame))
  (define thresh (pro-matchup-curve-gas-worker-thresholds c))
  (define w (exact->inexact (max 0 workers)))
  (define knot-g
    (for/sum ([kw (in-list thresh)])
      (if (>= w (exact->inexact kw)) 1 0)))
  (define time-g
    (+ (if (>= sec (pro-matchup-curve-gas1-sec c)) 1 0)
       (if (>= sec (pro-matchup-curve-gas2-sec c)) 1 0)))
  (define late-g
    (cond
      [(and (>= total-bases 3) (or (>= w 55.0) (>= sec 540.0))) 6] ; pro-data: 8m-10m 6-geyser saturation
      [(and (>= total-bases 3) (>= w 50.0) (>= sec 420.0)) 5]      ; pro-data: >7m 5th geyser ramp
      [else 0]))
  (min (* 2 (max 1 total-bases))
       (max knot-g time-g late-g)))

(define (pro-benchmark-at race enemy-race sec #:scenario [scenario #f])
  (define s (max 0.0 (exact->inexact sec)))
  (define fr (inexact->exact (round (* s SC2-FRAMES-PER-SEC))))
  (define eff-sc (or scenario 'macro-3base))
  (define mu (pro-matchup-key race enemy-race))
  (define tw (pro-target-workers-at race enemy-race fr #:scenario scenario))
  (define tb-start (pro-target-bases-at race enemy-race fr #:scenario scenario))
  (define tb-rdy
    (max 1 (inexact->exact (floor (pro-scenario-expected-bases-at mu eff-sc s)))))
  (define tg (pro-target-geysers-at race enemy-race fr tw tb-start))
  (define tas (pro-target-army-supply-at race enemy-race fr #:scenario scenario))
  (define tav (pro-target-army-value-at race enemy-race fr #:scenario scenario))
  (define tupg (pro-scenario-metric-at mu eff-sc 'tech-upgrades s))
  (pro-curve-checkpoint s tw tb-start tb-rdy tg tas tav tupg 0.020)) ; governor-param: < 2.0% supply block target

;; -----------------------------------------------------------------------------
;; 6-Situation O(1) Posterior & Per-Situation Curve Helpers
;; -----------------------------------------------------------------------------

(define (resolve-frame-or-sec frame sec-override)
  (if (real? sec-override)
      (max 0.0 (exact->inexact sec-override))
      (frame->sec frame)))

(define (infer-pro-situation-posterior
         race
         enemy-race
         frame
         #:sec [sec #f]
         #:our-bases [our-bases 1]
         #:enemy-bases [enemy-bases 1]
         #:workers [workers 16.0]
         #:ally-army-val [ally-army-val 0.0]
         #:believed-enemy-val [believed-enemy-val 0.0]
         #:enemy-air-share [enemy-air-share 0.0]
         #:enemy-capital-air-count [enemy-capital-air-count 0]
         #:enemy-upgrade-advantage [enemy-upgrade-advantage 0.0]
         #:cheese-window-rem [cheese-window-rem 0.0]
         #:post-cheese-handoff? [post-cheese-handoff? #f]
         #:imminent-home-threat [imminent-home-threat 0.0]
         #:early-combat-loss-val [early-combat-loss-val 0.0]
         #:has-harass-tech? [has-harass-tech? #f]
         #:owm-scenario-weights [owm-scenario-weights #f])
  (define eff-sec (resolve-frame-or-sec frame sec))
  (infer-pro-situation-posterior-sec
   race enemy-race eff-sec
   #:our-bases our-bases
   #:enemy-bases enemy-bases
   #:workers workers
   #:ally-army-val ally-army-val
   #:believed-enemy-val believed-enemy-val
   #:enemy-air-share enemy-air-share
   #:enemy-capital-air-count enemy-capital-air-count
   #:enemy-upgrade-advantage enemy-upgrade-advantage
   #:cheese-window-rem cheese-window-rem
   #:post-cheese-handoff? post-cheese-handoff?
   #:imminent-home-threat imminent-home-threat
   #:early-combat-loss-val early-combat-loss-val
   #:has-harass-tech? has-harass-tech?
   #:owm-scenario-weights owm-scenario-weights))

(define (situational-query-metric race enemy-race eff-sec metric situation situation-weights quantile)
  (define mu (pro-matchup-key race enemy-race))
  (cond
    [(or (symbol? situation) (string? situation))
     (pro-situational-metric-at mu situation metric eff-sec #:quantile quantile)]
    [(and (list? situation-weights) (pair? situation-weights))
     (pro-situational-blended-target mu situation-weights metric eff-sec #:quantile quantile)]
    [else
     (pro-situational-metric-at mu 'macro-3base metric eff-sec #:quantile quantile)]))

(define (pro-situational-target-workers-at
         race
         enemy-race
         frame
         #:sec [sec #f]
         #:situation [situation #f]
         #:situation-weights [situation-weights #f]
         #:quantile [quantile 'p50])
  (define eff-sec (resolve-frame-or-sec frame sec))
  (situational-query-metric race enemy-race eff-sec 'workers situation situation-weights quantile))

(define (pro-situational-target-bases-at
         race
         enemy-race
         frame
         #:sec [sec #f]
         #:situation [situation #f]
         #:situation-weights [situation-weights #f]
         #:quantile [quantile 'p50])
  (define eff-sec (resolve-frame-or-sec frame sec))
  (situational-query-metric race enemy-race eff-sec 'bases situation situation-weights quantile))

(define (pro-situational-army-per-worker-at
         race
         enemy-race
         frame
         #:sec [sec #f]
         #:situation [situation #f]
         #:situation-weights [situation-weights #f]
         #:quantile [quantile 'p50])
  (define eff-sec (resolve-frame-or-sec frame sec))
  (situational-query-metric race enemy-race eff-sec 'army-per-worker situation situation-weights quantile))

(define (pro-situational-target-army-val-at
         race
         enemy-race
         frame
         #:sec [sec #f]
         #:situation [situation #f]
         #:situation-weights [situation-weights #f]
         #:workers [workers #f]
         #:quantile [quantile 'p50])
  (define eff-sec (resolve-frame-or-sec frame sec))
  (define curve-av
    (situational-query-metric race enemy-race eff-sec 'army-value situation situation-weights quantile))
  (if (real? workers)
      (let ([apw (situational-query-metric race enemy-race eff-sec 'army-per-worker situation situation-weights quantile)])
        (max curve-av (* (max 0.0 (exact->inexact workers)) apw)))
      curve-av))

(define (pro-situational-upgrade-bays-at
         race
         enemy-race
         frame
         #:sec [sec #f]
         #:situation [situation #f]
         #:situation-weights [situation-weights #f]
         #:quantile [quantile 'p50])
  (define eff-sec (resolve-frame-or-sec frame sec))
  (situational-query-metric race enemy-race eff-sec 'upgrade-bays situation situation-weights quantile))

;; O(1) per-family building counts & normalized facility shares:
;;   - Protoss: gateway / robo / stargate (+ upgrade-bays)
;;   - Terran:  barracks / factory / starport (+ upgrade-bays)
;;   - Zerg:    hatchery / tech-den / spire (+ upgrade-bays)
(define (pro-situational-facility-shares-at
         race
         enemy-race
         frame
         #:sec [sec #f]
         #:situation [situation #f]
         #:situation-weights [situation-weights #f]
         #:quantile [quantile 'p50])
  (define eff-sec (resolve-frame-or-sec frame sec))
  (define c1 (max 0.05 (situational-query-metric race enemy-race eff-sec 'fac-primary situation situation-weights quantile))) ; governor-param: 0.05 smoothing floor
  (define c2 (max 0.0  (situational-query-metric race enemy-race eff-sec 'fac-secondary situation situation-weights quantile)))
  (define c3 (max 0.0  (situational-query-metric race enemy-race eff-sec 'fac-air situation situation-weights quantile)))
  (define ub (max 0.0  (situational-query-metric race enemy-race eff-sec 'upgrade-bays situation situation-weights quantile)))
  (define tot (max 1e-6 (+ c1 c2 c3))) ; physics: positive facility denominator
  (define s1 (/ c1 tot))
  (define s2 (/ c2 tot))
  (define s3 (/ c3 tot))
  (case race
    [(Protoss protoss P)
     (hasheq 'gateway s1 'robo s2 'stargate s3
             'primary-share s1 'secondary-share s2 'air-share s3
             'gateway-count c1 'robo-count c2 'stargate-count c3
             'upgrade-bays ub)]
    [(Zerg zerg Z)
     (hasheq 'hatchery s1 'tech-den s2 'spire s3
             'primary-share s1 'secondary-share s2 'air-share s3
             'hatchery-count c1 'tech-den-count c2 'spire-count c3
             'upgrade-bays ub)]
    [else
     (hasheq 'barracks s1 'factory s2 'starport s3
             'primary-share s1 'secondary-share s2 'air-share s3
             'barracks-count c1 'factory-count c2 'starport-count c3
             'upgrade-bays ub)]))

;; O(1) normalized unit-clade share priors summing to 1.0 across:
;;   core-frontline, splash-siege, anti-capital-air, caster-support, mobile-harass
(define (pro-situational-clade-priors-at
         race
         enemy-race
         frame
         #:sec [sec #f]
         #:situation [situation #f]
         #:situation-weights [situation-weights #f]
         #:quantile [quantile 'p50])
  (define eff-sec (resolve-frame-or-sec frame sec))
  (define v-core (max 0.005 (situational-query-metric race enemy-race eff-sec 'core-frontline situation situation-weights quantile))) ; governor-param: 0.5% simplex floor
  (define v-sieg (max 0.005 (situational-query-metric race enemy-race eff-sec 'splash-siege situation situation-weights quantile)))
  (define v-aa   (max 0.005 (situational-query-metric race enemy-race eff-sec 'anti-capital-air situation situation-weights quantile)))
  (define v-cast (max 0.005 (situational-query-metric race enemy-race eff-sec 'caster-support situation situation-weights quantile)))
  (define v-har  (max 0.005 (situational-query-metric race enemy-race eff-sec 'mobile-harass situation situation-weights quantile)))
  (define tot (max 1e-6 (+ v-core v-sieg v-aa v-cast v-har))) ; physics: simplex normalization
  (hasheq 'core-frontline   (/ v-core tot)
          'splash-siege     (/ v-sieg tot)
          'anti-capital-air (/ v-aa tot)
          'caster-support   (/ v-cast tot)
          'mobile-harass    (/ v-har tot)))
