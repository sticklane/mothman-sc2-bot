#lang racket/base

;; =============================================================================
;; Loop 91 Unit Tests: `lib/plan/pro-scenario-buckets.rkt`
;;
;; Verifies:
;;   1. Complete 9-matchup x 5-scenario table integrity, prior normalization,
;;      and strict `p25 <= p50 <= p75` band ordering across `0..900s`.
;;   2. Multi-modal Pro trajectory separation (`macro-3base` vs `two-base-timing`
;;      vs `tech-harass-expand` vs `one-base-pressure-or-cheese`).
;;   3. Posterior-blended queries (`pro-scenario-blended-target` and
;;      `pro-scenario-blended-band`), including unnormalized and empty alists.
;;   4. Live strategic scenario classifier (`classify-live-strategic-scenario`
;;      and `classify-live-strategic-weights`) across Protoss, Terran, and Zerg
;;      for both symbol lists and timed `(sym . sec)` alists.
;;   5. OWM opponent scenario inference (`infer-owm-scenario-weights`) and
;;      band anomaly detection (`owm-detect-scenario-anomaly`).
;; =============================================================================

(require rackunit
         racket/list
         racket/math
         "../lib/plan/pro-scenario-buckets.rkt")

;; 1. Table completeness, prior normalization, and band ordering
(test-case "All 9 matchups x 5 scenario buckets exist with ordered bands and normalized priors"
  (check-equal? (length PRO-SCENARIO-MATCHUPS) 9)
  (check-equal? (length PRO-SCENARIO-IDS) 5)
  (check-equal? (SC2-SECONDS->FRAMES 10.0) 224)

  (for ([mu (in-list PRO-SCENARIO-MATCHUPS)])
    (define priors (pro-scenario-prior-weights mu))
    (check-equal? (length priors) 5)
    (define sum-p (for/sum ([kv (in-list priors)]) (cdr kv)))
    (check-= sum-p 1.0 0.005 (format "prior sum for ~a" mu))

    (for ([sc (in-list PRO-SCENARIO-IDS)])
      (define b (lookup-pro-scenario-bucket mu sc))
      (check-equal? (pro-scenario-bucket-matchup b) mu)
      (check-equal? (pro-scenario-bucket-scenario b) sc)
      (check-true (>= (pro-scenario-bucket-pro-n b) 0))
      (check-true (> (pro-scenario-expected-nat-sec mu sc) 0.0))
      (check-true (> (pro-scenario-expected-third-sec mu sc) 0.0))
      (check-true (list? (pro-scenario-upgrade-milestones mu sc)))

      (for ([t (in-list '(0.0 60.0 150.0 240.0 360.0 480.0 600.0 720.0 840.0 900.0))])
        (for ([m (in-list '(workers bases army-supply))])
          (define bnd (pro-scenario-metric-band-at mu sc m t))
          (define lst (pro-scenario-band->list bnd))
          (check-equal? (length lst) 3)
          (check-true (<= (pro-scenario-band-p25 bnd) (pro-scenario-band-p50 bnd))
                      (format "~a ~a ~a t=~a p25<=p50" mu sc m t))
          (check-true (<= (pro-scenario-band-p50 bnd) (pro-scenario-band-p75 bnd))
                      (format "~a ~a ~a t=~a p50<=p75" mu sc m t)))))))

;; 2. Multi-modal LotV pro curve separation
(test-case "Multi-modal scenario curves separate greedy macro from 2-base timings and 1-base pressure"
  ;; ZvT: 66+ Drone macro-3base has substantially higher 8:00 worker target than 2-base timing
  (define zvt-macro-w8 (pro-scenario-workers-at 'ZvT 'macro-3base 480.0))
  (define zvt-2base-w8 (pro-scenario-workers-at 'ZvT 'two-base-timing 480.0))
  (check-true (> (- zvt-macro-w8 zvt-2base-w8) 12.0)
              (format "ZvT 8m workers macro=~a vs 2base=~a" zvt-macro-w8 zvt-2base-w8))

  ;; TvP: 1-base pressure / 1-1-1 harass fields higher 4:00 army supply than fast-3CC macro,
  ;; while fast-3CC macro scales to substantially more 10:00 SCVs than 2-base timing
  (define tvp-1b-a4 (pro-scenario-metric-at 'TvP 'one-base-pressure-or-cheese 'army-supply 240.0))
  (define tvp-m3-a4 (pro-scenario-metric-at 'TvP 'macro-3base 'army-supply 240.0))
  (check-true (> tvp-1b-a4 tvp-m3-a4))

  (define tvp-m3-w10 (pro-scenario-workers-at 'TvP 'macro-3base 600.0))
  (define tvp-2b-w10 (pro-scenario-workers-at 'TvP 'two-base-timing 600.0))
  (check-true (> (- tvp-m3-w10 tvp-2b-w10) 14.0))

  ;; TvZ: macro-3base lands 3rd CC earlier than tech-harass-expand and two-base-timing
  (check-true (> (pro-scenario-expected-bases-at 'TvZ 'macro-3base 360.0)
                 (pro-scenario-expected-bases-at 'TvZ 'two-base-timing 360.0)))

  ;; PvZ: Stargate/tech-harass-expand is the modal pro bucket and takes a much earlier 3rd than 2-base timing
  (define pvz-th (lookup-pro-scenario-bucket 'PvZ 'tech-harass-expand))
  (check-true (>= (pro-scenario-bucket-pro-n pvz-th) 30))
  (check-true (< (pro-scenario-expected-third-sec 'PvZ 'tech-harass-expand)
                 (- (pro-scenario-expected-third-sec 'PvZ 'two-base-timing) 90.0))))

;; 3. Posterior-blended target & band math
(test-case "pro-scenario-blended-target computes exact posterior expectations and handles degenerate weights"
  (define w-m3 (pro-scenario-metric-at 'PvT 'macro-3base 'workers 360.0))
  (define w-2b (pro-scenario-metric-at 'PvT 'two-base-timing 'workers 360.0))
  ;; Unnormalized 3:1 weights -> 0.75 macro-3base + 0.25 two-base-timing
  (define blended
    (pro-scenario-blended-target
     'PvT
     '((macro-3base . 3.0) (two-base-timing . 1.0))
     'workers
     360.0))
  (check-= blended (+ (* 0.75 w-m3) (* 0.25 w-2b)) 1e-6)

  ;; Pure point-mass posterior equals exact bucket value
  (check-= (pro-scenario-blended-target 'ZvP '((macro-3base . 1.0)) 'bases 420.0)
           (pro-scenario-expected-bases-at 'ZvP 'macro-3base 420.0)
           1e-6)

  ;; Empty / #f / zero weights fall back cleanly to empirical matchup prior
  (define prior-blend (pro-scenario-blended-target 'ZvP '() 'workers 360.0))
  (define false-blend (pro-scenario-blended-target 'ZvP #f 'workers 360.0))
  (check-= prior-blend false-blend 1e-6)
  (check-true (> prior-blend 35.0))

  ;; Blended band ordering
  (define bnd (pro-scenario-blended-band 'TvZ '((macro-3base . 0.5) (tech-harass-expand . 0.5)) 'army-supply 420.0))
  (check-true (<= (pro-scenario-band-p25 bnd) (pro-scenario-band-p50 bnd)))
  (check-true (<= (pro-scenario-band-p50 bnd) (pro-scenario-band-p75 bnd))))

;; 4. Live strategic scenario classification across P / T / Z
(test-case "classify-live-strategic-scenario classifies all 5 regimes across Protoss, Terran, and Zerg"
  ;; Protoss PvZ: Stargate expand -> tech-harass-expand
  (check-eq? (classify-live-strategic-scenario
              'Protoss 'Zerg 240.0 88.0 235.0 2 '(stargate) #f)
             'tech-harass-expand)
  ;; Protoss PvT: Fast 3rd Robo macro -> macro-3base
  (check-eq? (classify-live-strategic-scenario
              'Protoss 'Terran 280.0 92.0 245.0 2 '((robotics-facility . 180.0)) #f)
             'macro-3base)
  ;; Protoss PvT: 2-base 4-Gate Charge timing -> two-base-timing
  (check-eq? (classify-live-strategic-scenario
              'Protoss 'Terran 410.0 95.0 #f 3 '((twilight-council . 185.0) (four-gate . 230.0)) #f)
             'two-base-timing)
  ;; Protoss PvP: Proxy Robo -> one-base-pressure-or-cheese (even if enemy also attacks)
  (check-eq? (classify-live-strategic-scenario
              'Protoss 'Protoss 180.0 #f #f 2 '(proxy robotics-facility) #t)
             'one-base-pressure-or-cheese)
  ;; Protoss PvT: Standard natural under early Terran proxy -> defensive-anti-allin
  (check-eq? (classify-live-strategic-scenario
              'Protoss 'Terran 210.0 94.0 #f 2 '(robotics-facility) #t)
             'defensive-anti-allin)

  ;; Terran TvZ: Fast 3CC -> macro-3base; 1-1-1 Starport before delayed 3rd -> tech-harass-expand; 3-Rax no 3rd -> two-base-timing
  (check-eq? (classify-live-strategic-scenario
              'Terran 'Zerg 260.0 102.0 240.0 2 '((factory . 130.0) (starport . 195.0)) #f)
             'macro-3base)
  (check-eq? (classify-live-strategic-scenario
              'Terran 'Zerg 310.0 102.0 305.0 2 '((factory . 130.0) (starport . 185.0)) #f)
             'tech-harass-expand)
  (check-eq? (classify-live-strategic-scenario
              'Terran 'Protoss 300.0 112.0 #f 3 '((three-rax . 205.0)) #f)
             'two-base-timing)
  (check-eq? (classify-live-strategic-scenario
              'Terran 'Protoss 170.0 #f #f 2 '() #f)
             'one-base-pressure-or-cheese)

  ;; Zerg ZvT/ZvZ: Rule-of-1-Gas 3-Hatch -> macro-3base; Fast Lair/Spire -> tech-harass-expand; 12-pool -> one-base-pressure-or-cheese
  (check-eq? (classify-live-strategic-scenario
              'Zerg 'Terran 200.0 50.0 175.0 1 '() #f)
             'macro-3base)
  (check-eq? (classify-live-strategic-scenario
              'Zerg 'Terran 220.0 52.0 180.0 2 '((lair . 210.0)) #f)
             'tech-harass-expand)
  (check-eq? (classify-live-strategic-scenario
              'Zerg 'Protoss 110.0 #f #f 1 '(early-pool) #f)
             'one-base-pressure-or-cheese)
  (check-eq? (classify-live-strategic-scenario
              'Zerg 'Zerg 180.0 51.0 #f 1 '(baneling-nest) #t)
             'defensive-anti-allin)

  ;; Soft weights helper puts plurality mass on the classified scenario and sums to 1.0
  (define sw (classify-live-strategic-weights 'Zerg 'Terran 210.0 50.0 175.0 1 '() #f))
  (check-= (for/sum ([kv (in-list sw)]) (cdr kv)) 1.0 1e-6)
  (check-true (> (cdr (assq 'macro-3base sw)) 0.70)))

;; 5. OWM opponent posterior & anomaly detection
(test-case "infer-owm-scenario-weights and owm-detect-scenario-anomaly flag 1-base all-ins vs greedy macro"
  ;; Enemy Terran on 1 base + 2 gases at 3:00 vs our Protoss -> shifts posterior strongly to 1-base pressure
  (define post-1b
    (infer-owm-scenario-weights 'Protoss 'Terran 180.0 1 2 '(starport) #t))
  (define p-1b (cdr (assq 'one-base-pressure-or-cheese post-1b)))
  (check-true (> p-1b 0.50) (format "1-base posterior p=~a" p-1b))

  ;; Against a macro expectation at 6:00, observing only 1 enemy base triggers 'allin-base-deficit
  (define macro-prior '((macro-3base . 0.70) (tech-harass-expand . 0.30)))
  (check-eq? (owm-detect-scenario-anomaly 'TvP macro-prior 360.0 1 28.0)
             'allin-base-deficit)
  ;; Observing 4 bases at 5:30 in TvP triggers 'greedy-fast-expand
  (check-eq? (owm-detect-scenario-anomaly 'TvP macro-prior 330.0 4 12.0)
             'greedy-fast-expand)
  ;; Normal 3 bases + 28 army supply at 6:00 in ZvT is 'within-band
  (check-eq? (owm-detect-scenario-anomaly 'ZvT '((macro-3base . 1.0)) 360.0 3 28.0)
             'within-band))

(printf "l91-pro-scenario-buckets-test: ALL TESTS PASSED\n")
