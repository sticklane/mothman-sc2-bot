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
         pro-target-geysers-at)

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
    [(and (>= active-bases 4)
          (or (>= workers PRO-INFRA-WORKERS-KNOT-3)
              (>= frame-sec 540.0)))
     8]
    [(and (>= active-bases 4)
          (>= workers PRO-INFRA-WORKERS-KNOT-2))
     7]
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
                                  #:threat-covered? [threat-covered? #t])
  (define committed-reg
    (cond
      [(symbol? scenario) scenario]
      [(pair? scenario-weights)
       (define-values (reg _pprob)
         (select-committed-scenario-regime scenario-weights
                                           #:threat-covered? threat-covered?))
       reg]
      [else #f]))
  (cond
    ;; Under uncovered pressure / anti-all-in commitment on <= 3 bases, stay on 1 upgrade bay
    ;; so 150M-250M/100G-250G is routed into defensive survival units rather than dual upgrades.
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
          threat-covered?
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
