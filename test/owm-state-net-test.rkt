#lang racket/base

;; =============================================================================
;; Causal Opponent-State Predictor Unit, Latency, Invariant & Fog Suite
;; (`test/owm-state-net-test.rkt`)
;; =============================================================================

(require racket/flonum
         racket/format
         racket/list
         racket/math
         "../lib/neural/owm-state-weights.rkt"
         "../lib/neural/owm-state-net.rkt")

(define pass-count 0)
(define fail-msgs '())

(define (check-true! ok? msg)
  (if ok?
      (set! pass-count (add1 pass-count))
      (begin
        (printf "  [FAIL] ~a\n" msg)
        (set! fail-msgs (cons msg fail-msgs)))))

(define (check-approx! a b eps msg)
  (check-true! (<= (abs (- a b)) eps)
               (format "~a (got ~a vs ~a, eps=~a)" msg a b eps)))

(define (max-abs-flvec v)
  (for/fold ([m 0.0]) ([i (in-range (flvector-length v))])
    (max m (abs (flvector-ref v i)))))

;; -----------------------------------------------------------------------------
;; 1. Architecture Dimensions, Trained Weight Shapes & Feature Round-Trip
;; -----------------------------------------------------------------------------

(check-true! (= OWM-OBS-FEATURE-DIM 32) "OWM-OBS-FEATURE-DIM = 32")
(check-true! (= OWM-STATE-HEAD-DIM 12) "OWM-STATE-HEAD-DIM = 12")
(check-true! (= OWM-STATE-IN-DIM 32) "OWM-STATE-IN-DIM = 32")
(check-true! (= OWM-STATE-H1-DIM 48) "OWM-STATE-H1-DIM = 48")
(check-true! (= OWM-STATE-H2-DIM 32) "OWM-STATE-H2-DIM = 32")
(check-true! (= OWM-STATE-OUT-DIM 12) "OWM-STATE-OUT-DIM = 12")

(check-true! (= (flvector-length OWM-STATE-W-SKIP) 384) "OWM-STATE-W-SKIP length = 384")
(check-true! (= (flvector-length OWM-STATE-B-OUT) 12) "OWM-STATE-B-OUT length = 12")
(check-true! (= (flvector-length OWM-STATE-W1) 1536) "OWM-STATE-W1 length = 1536")
(check-true! (= (flvector-length OWM-STATE-B1) 48) "OWM-STATE-B1 length = 48")
(check-true! (= (flvector-length OWM-STATE-W2) 1536) "OWM-STATE-W2 length = 1536")
(check-true! (= (flvector-length OWM-STATE-B2) 32) "OWM-STATE-B2 length = 32")
(check-true! (= (flvector-length OWM-STATE-W3) 384) "OWM-STATE-W3 length = 384")

(check-true! (> (max-abs-flvec OWM-STATE-W-SKIP) 0.05) "W-SKIP trained non-zero")
(check-true! (> (max-abs-flvec OWM-STATE-W1) 0.01) "W1 trained non-zero")
(check-true! (> (max-abs-flvec OWM-STATE-W2) 0.01) "W2 trained non-zero")
(check-true! (> (max-abs-flvec OWM-STATE-W3) 0.01) "W3 trained non-zero")

(let* ([f0 (make-owm-obs-features
            #:our-race 'Zerg
            #:enemy-race 'Terran
            #:elapsed-sec 450.0
            #:our-workers 64
            #:our-bases 4
            #:our-army-val-weighted 3200.0
            #:own-total-resources-lost 900.0
            #:confirmed-enemy-resources-killed 600.0
            #:confirmed-enemy-workers-killed 3
            #:seen-zerg-foundation-bldgs 0
            #:confirmed-enemy-bases 2
            #:recent-confirmed-empty-pads 1
            #:stale-unscouted-pads 3
            #:confirmed-enemy-gases 3
            #:confirmed-or-depleted-gas 850.0
            #:decayed-seen-enemy-workers 18.0
            #:seen-primary-prod 3
            #:seen-tech-prod 2
            #:seen-tech-tier 0.5
            #:seen-enemy-upgrades 2
            #:visible-enemy-army-val-weighted 250.0
            #:fog-retained-army-val-weighted 600.0
            #:dt-since-enemy-main-or-nat-seen 75.0
            #:dt-since-enemy-combat-seen 35.0
            #:nat-delay-sec 5.0
            #:third-delay-sec 15.0
            #:early-aggro-signal 0.0)]
       [fv (owm-obs-features->flvector f0)]
       [f1 (flvector->owm-obs-features fv)])
  (check-true! (= (flvector-length fv) 32) "owm-obs-features->flvector length = 32")
  (check-approx! (owm-obs-features-elapsed-min-norm f0) 0.5 1e-9 "450s / 900s = 0.5")
  (check-approx! (owm-obs-features-our-workers-norm f0) 0.8 1e-9 "64 / 80 = 0.8")
  (check-approx! (owm-obs-features-enemy-zerg-drones-consumed-norm f0) 0.0 1e-9 "Terran enemy has 0 zerg drones consumed")
  (check-true! (equal? fv (owm-obs-features->flvector f1)) "struct <-> flvector lossless round-trip"))

;; Zerg foundation Drone-consumed feature check
(let ([fz (make-owm-obs-features #:our-race 'Protoss #:enemy-race 'Zerg #:seen-zerg-foundation-bldgs 10)]
      [fp (make-owm-obs-features #:our-race 'Zerg #:enemy-race 'Protoss #:seen-zerg-foundation-bldgs 10)])
  (check-approx! (owm-obs-features-enemy-zerg-drones-consumed-norm fz) 0.5 1e-9 "Zerg 10 foundation bldgs -> 0.5")
  (check-approx! (owm-obs-features-enemy-zerg-drones-consumed-norm fp) 0.0 1e-9 "Protoss zeroes zerg-foundation slot"))

;; -----------------------------------------------------------------------------
;; 2. Inference Latency Benchmark (< 0.1 ms per evaluation)
;; -----------------------------------------------------------------------------

(let* ([f-bench (make-owm-obs-features
                 #:our-race 'Protoss #:enemy-race 'Terran
                 #:elapsed-sec 480.0 #:our-workers 58 #:our-bases 3
                 #:our-army-val-weighted 3600.0 #:confirmed-enemy-bases 2
                 #:stale-unscouted-pads 3 #:seen-primary-prod 3 #:seen-tech-prod 2)]
       ;; Warmup JIT
       [_ (for ([_ (in-range 200)])
            (evaluate-owm-state-net f-bench
                                    #:visible-army-val-weighted 200.0
                                    #:visible-army-val-unweighted 160.0
                                    #:confirmed-bases 2
                                    #:seen-prod-count 5
                                    #:scouted-enemy-main? #t
                                    #:seen-upgrades 1))]
       [iters 5000]
       [t0 (current-inexact-milliseconds)]
       [acc-sum
        (for/fold ([s 0.0]) ([_ (in-range iters)])
          (define pr
            (evaluate-owm-state-net f-bench
                                    #:visible-army-val-weighted 200.0
                                    #:visible-army-val-unweighted 160.0
                                    #:confirmed-bases 2
                                    #:seen-prod-count 5
                                    #:scouted-enemy-main? #t
                                    #:seen-upgrades 1))
          (fl+ s (owm-state-prediction-army-val-p50 pr)))]
       [dt-ms (- (current-inexact-milliseconds) t0)]
       [avg-ms (/ dt-ms (exact->inexact iters))])
  (printf "[owm-state-net-test] ~a evals in ~ams -> avg latency = ~ams/eval (checksum=~a)\n"
          iters (~r dt-ms #:precision 2) (~r avg-ms #:precision 5) (round acc-sum))
  (check-true! (< avg-ms 0.10)
               (format "inference latency ~ams < 0.10ms" avg-ms)))

;; -----------------------------------------------------------------------------
;; 3. Hard Physical Bounds, Non-Negativity, NaN/Inf Safety & Clade Simplex = 1.0
;; -----------------------------------------------------------------------------

(define (assert-prediction-invariants! pr vis-w vis-unw conf-b conf-g seen-u label)
  (define w (owm-state-prediction-workers pr))
  (define b (owm-state-prediction-bases pr))
  (define g (owm-state-prediction-gases pr))
  (define p50 (owm-state-prediction-army-val-p50 pr))
  (define p80 (owm-state-prediction-army-val-p80 pr))
  (define unw50 (owm-state-prediction-army-val-unweighted-p50 pr))
  (define upg (owm-state-prediction-upgrades pr))
  (define cs (owm-state-prediction-clade-shares pr))

  (define all-finite?
    (and (real? w) (not (nan? w)) (not (infinite? w))
         (real? b) (not (nan? b)) (not (infinite? b))
         (real? g) (not (nan? g)) (not (infinite? g))
         (real? p50) (not (nan? p50)) (not (infinite? p50))
         (real? p80) (not (nan? p80)) (not (infinite? p80))
         (real? unw50) (not (nan? unw50)) (not (infinite? unw50))
         (real? upg) (not (nan? upg)) (not (infinite? upg))))
  (check-true! all-finite? (string-append label ": all scalar outputs finite"))
  (check-true! (and (>= w 0.0) (<= w 90.0)) (string-append label ": workers in [0, 90]"))
  (check-true! (and (>= b (min 8.0 (max 0.0 conf-b))) (<= b 8.0))
               (string-append label ": bases in [confirmed_bases, 8]"))
  (check-true! (and (>= g (min 12.0 (max 0.0 conf-g))) (<= g 12.0))
               (string-append label ": gases in [confirmed_gases, 12]"))
  (check-true! (and (>= upg (min 9.0 (max 0.0 seen-u))) (<= upg 9.0))
               (string-append label ": upgrades in [seen_upgrades, 9]"))
  (check-true! (and (>= p50 (max 0.0 vis-w)) (>= p80 p50))
               (string-append label ": p80 >= p50 >= visible_val >= 0"))
  (check-true! (>= unw50 (max 0.0 vis-unw))
               (string-append label ": unweighted_p50 >= visible_unweighted"))
  (check-true! (and (hash? cs) (immutable? cs) (hash-eq? cs))
               (string-append label ": clade-shares is immutable hasheq"))
  (define csum
    (for/sum ([k (in-list OWM-CLADE-KEYS)])
      (hash-ref cs k 0.0)))
  (define all-clades-nonneg?
    (for/and ([k (in-list OWM-CLADE-KEYS)])
      (define v (hash-ref cs k -1.0))
      (and (real? v) (not (nan? v)) (>= v 0.0) (<= v 1.0))))
  (check-true! (and all-clades-nonneg? (<= (abs (- csum 1.0)) 1e-9))
               (string-append label ": 5-clade simplex non-negative and sums to 1.0")))

;; Adversarial NaN / Inf / negative input stress check
(let* ([bad-vec (make-flvector 32 +nan.0)]
       [_ (begin
            (flvector-set! bad-vec 0 +inf.0)
            (flvector-set! bad-vec 6 -inf.0)
            (flvector-set! bad-vec 30 99999.0))]
       [pr-bad (evaluate-owm-state-net-flvec
                bad-vec
                #:visible-army-val-weighted +nan.0
                #:visible-army-val-unweighted -500.0
                #:confirmed-bases -3
                #:confirmed-gases +inf.0
                #:seen-prod-count +nan.0
                #:scouted-enemy-main? #t
                #:seen-upgrades -2)])
  (assert-prediction-invariants! pr-bad 0.0 0.0 0.0 0.0 0.0 "NaN/Inf stress"))

;; Sweep across all 9 matchups and boundary configurations
(for* ([our-r (in-list '(Zerg Terran Protoss))]
       [en-r  (in-list '(Zerg Terran Protoss))])
  (define vis-w (case en-r [(Zerg) 650.0] [(Terran) 1400.0] [else 2200.0]))
  (define vis-unw (round (* 0.80 vis-w)))
  (define conf-b (case our-r [(Zerg) 3.0] [(Terran) 2.0] [else 1.0]))
  (define conf-g (case en-r [(Zerg) 4.0] [(Terran) 3.0] [else 5.0]))
  (define seen-u (case our-r [(Zerg) 2.0] [(Terran) 4.0] [else 0.0]))
  (define f (make-owm-obs-features
             #:our-race our-r #:enemy-race en-r
             #:elapsed-sec 380.0 #:our-workers 54 #:our-bases conf-b
             #:our-army-val-weighted 2600.0
             #:confirmed-enemy-bases conf-b #:confirmed-enemy-gases conf-g
             #:seen-enemy-upgrades seen-u
             #:visible-enemy-army-val-weighted vis-w
             #:fog-retained-army-val-weighted vis-w))
  (define pr
    (evaluate-owm-state-net f
                            #:visible-army-val-weighted vis-w
                            #:visible-army-val-unweighted vis-unw
                            #:confirmed-bases conf-b
                            #:confirmed-gases conf-g
                            #:seen-prod-count 4
                            #:scouted-enemy-main? #t
                            #:seen-upgrades seen-u))
  (assert-prediction-invariants! pr vis-w vis-unw conf-b conf-g seen-u
                                 (format "grid ~av~a" our-r en-r)))

;; Telemetry formatter smoke test
(let* ([f (make-owm-obs-features #:our-race 'Zerg #:enemy-race 'Terran #:elapsed-sec 300.0)]
       [pr (evaluate-owm-state-net f #:visible-army-val-weighted 100.0 #:confirmed-bases 2)]
       [line (format-owm-state-prediction-line pr)])
  (check-true! (and (string? line) (> (string-length line) 20)) "format-owm-state-prediction-line non-empty"))

;; -----------------------------------------------------------------------------
;; 4. Wiped-Base Remnant Decay (`alive_gate = 0.08`)
;; -----------------------------------------------------------------------------

(check-approx! (compute-owm-alive-gate #:scouted-enemy-main? #t #:confirmed-bases 0 #:seen-prod-count 0)
               0.08 1e-9 "wiped enemy main + 0 bases + 0 prod -> alive_gate = 0.08")
(check-approx! (compute-owm-alive-gate #:scouted-enemy-main? #f #:confirmed-bases 0 #:seen-prod-count 0)
               1.0 1e-9 "unscouted enemy main -> alive_gate = 1.0")
(check-approx! (compute-owm-alive-gate #:scouted-enemy-main? #t #:confirmed-bases 1 #:seen-prod-count 0)
               1.0 1e-9 "1 confirmed base -> alive_gate = 1.0")
(let ([g-rem (compute-owm-alive-gate #:scouted-enemy-main? #t #:confirmed-bases 0 #:seen-prod-count 1)])
  (check-true! (and (> g-rem 0.08) (< g-rem 0.31)) "0 bases + 1 remnant prod -> smooth partial gate"))

(for ([en-r (in-list '(Zerg Terran Protoss))])
  (define f-active
    (make-owm-obs-features #:our-race 'Terran #:enemy-race en-r
                           #:elapsed-sec 510.0 #:our-workers 66 #:our-bases 4
                           #:our-army-val-weighted 5200.0
                           #:confirmed-enemy-bases 2 #:stale-unscouted-pads 2
                           #:seen-primary-prod 3 #:seen-tech-prod 2))
  (define f-wiped
    (make-owm-obs-features #:our-race 'Terran #:enemy-race en-r
                           #:elapsed-sec 510.0 #:our-workers 66 #:our-bases 4
                           #:our-army-val-weighted 5200.0
                           #:confirmed-enemy-resources-killed 5500.0
                           #:confirmed-enemy-workers-killed 35.0
                           #:confirmed-enemy-bases 0 #:recent-confirmed-empty-pads 4
                           #:stale-unscouted-pads 0 #:seen-primary-prod 0 #:seen-tech-prod 0))
  (define pr-active
    (evaluate-owm-state-net f-active #:visible-army-val-weighted 0.0 #:confirmed-bases 2
                            #:seen-prod-count 5 #:scouted-enemy-main? #t #:seen-upgrades 1))
  (define pr-wiped
    (evaluate-owm-state-net f-wiped #:visible-army-val-weighted 0.0 #:confirmed-bases 0
                            #:seen-prod-count 0 #:scouted-enemy-main? #t #:seen-upgrades 1))
  (check-true! (< (owm-state-prediction-army-val-p50 pr-wiped) 650.0)
               (format "wiped ~a remnant gets no phantom 4000-army ghost (got ~a)"
                       en-r (owm-state-prediction-army-val-p50 pr-wiped)))
  (check-true! (< (owm-state-prediction-army-val-p50 pr-wiped)
                  (* 0.15 (owm-state-prediction-army-val-p50 pr-active)))
               (format "wiped ~a p50 < 15% of active midgame p50" en-r)))

;; -----------------------------------------------------------------------------
;; 5. Monotonicity Laws (Visible Floor, Undisturbed Time Growth, Attrition Drop)
;; -----------------------------------------------------------------------------

;; 5a. Visible army monotonicity
(let ([prev-50 -1.0]
      [prev-80 -1.0])
  (for ([vis (in-list '(0.0 600.0 1500.0 3000.0 5000.0))])
    (define f (make-owm-obs-features #:our-race 'Zerg #:enemy-race 'Protoss
                                     #:elapsed-sec 420.0 #:our-workers 62 #:our-bases 4
                                     #:our-army-val-weighted 3500.0
                                     #:confirmed-enemy-bases 2 #:stale-unscouted-pads 2
                                     #:visible-enemy-army-val-weighted vis
                                     #:fog-retained-army-val-weighted vis))
    (define pr (evaluate-owm-state-net f
                                       #:visible-army-val-weighted vis
                                       #:visible-army-val-unweighted (* 0.80 vis)
                                       #:confirmed-bases 2
                                       #:seen-prod-count 4
                                       #:scouted-enemy-main? #t
                                       #:seen-upgrades 1))
    (check-true! (> (owm-state-prediction-army-val-p50 pr) prev-50)
                 (format "p50 strictly increases with visible army=~a" vis))
    (check-true! (> (owm-state-prediction-army-val-p80 pr) prev-80)
                 (format "p80 strictly increases with visible army=~a" vis))
    (set! prev-50 (owm-state-prediction-army-val-p50 pr))
    (set! prev-80 (owm-state-prediction-army-val-p80 pr))))

;; 5b. Undisturbed fog progression (90s -> 240s -> 480s) across all 3 enemy races
(for ([en-r (in-list '(Zerg Terran Protoss))])
  (define f90
    (make-owm-obs-features #:our-race 'Zerg #:enemy-race en-r
                           #:elapsed-sec 90.0 #:our-workers 19 #:our-bases 2
                           #:our-army-val-weighted 150.0 #:confirmed-enemy-bases 1
                           #:stale-unscouted-pads 4 #:dt-since-enemy-main-or-nat-seen 60.0
                           #:dt-since-enemy-combat-seen 60.0))
  (define f240
    (make-owm-obs-features #:our-race 'Zerg #:enemy-race en-r
                           #:elapsed-sec 240.0 #:our-workers 42 #:our-bases 3
                           #:our-army-val-weighted 1200.0 #:confirmed-enemy-bases 1
                           #:stale-unscouted-pads 4 #:dt-since-enemy-main-or-nat-seen 120.0
                           #:dt-since-enemy-combat-seen 100.0))
  (define f480
    (make-owm-obs-features #:our-race 'Zerg #:enemy-race en-r
                           #:elapsed-sec 480.0 #:our-workers 68 #:our-bases 4
                           #:our-army-val-weighted 3800.0 #:confirmed-enemy-bases 1
                           #:stale-unscouted-pads 4 #:dt-since-enemy-main-or-nat-seen 180.0
                           #:dt-since-enemy-combat-seen 140.0))
  (define p90  (evaluate-owm-state-net f90  #:visible-army-val-weighted 0.0 #:confirmed-bases 1 #:scouted-enemy-main? #f))
  (define p240 (evaluate-owm-state-net f240 #:visible-army-val-weighted 0.0 #:confirmed-bases 1 #:scouted-enemy-main? #f))
  (define p480 (evaluate-owm-state-net f480 #:visible-army-val-weighted 0.0 #:confirmed-bases 1 #:scouted-enemy-main? #f))
  (check-true! (< (owm-state-prediction-army-val-p50 p90)
                  (owm-state-prediction-army-val-p50 p240)
                  (owm-state-prediction-army-val-p50 p480))
               (format "undisturbed fog army_p50 grows 90s < 240s < 480s vs ~a" en-r))
  (check-true! (< (owm-state-prediction-workers p90)
                  (owm-state-prediction-workers p240)
                  (owm-state-prediction-workers p480))
               (format "undisturbed fog workers grow 90s < 240s < 480s vs ~a" en-r))
  (check-true! (< (owm-state-prediction-bases p90)
                  (owm-state-prediction-bases p480))
               (format "undisturbed fog bases grow 90s < 480s vs ~a" en-r)))

;; 5c. Confirmed enemy attrition decreases enemy workers & standing army
(for ([en-r (in-list '(Zerg Terran Protoss))])
  (define f-intact
    (make-owm-obs-features #:our-race 'Terran #:enemy-race en-r
                           #:elapsed-sec 390.0 #:our-workers 56 #:our-bases 3
                           #:our-army-val-weighted 2800.0
                           #:confirmed-enemy-resources-killed 0.0
                           #:confirmed-enemy-workers-killed 0.0
                           #:confirmed-enemy-bases 2 #:stale-unscouted-pads 3))
  (define f-crippled
    (make-owm-obs-features #:our-race 'Terran #:enemy-race en-r
                           #:elapsed-sec 390.0 #:our-workers 56 #:our-bases 3
                           #:our-army-val-weighted 2800.0
                           #:confirmed-enemy-resources-killed 3200.0
                           #:confirmed-enemy-workers-killed 22.0
                           #:confirmed-enemy-bases 2 #:stale-unscouted-pads 3))
  (define p-intact   (evaluate-owm-state-net f-intact   #:visible-army-val-weighted 0.0 #:confirmed-bases 2))
  (define p-crippled (evaluate-owm-state-net f-crippled #:visible-army-val-weighted 0.0 #:confirmed-bases 2))
  (check-true! (> (owm-state-prediction-workers p-intact)
                  (owm-state-prediction-workers p-crippled))
               (format "heavy worker kills reduce predicted ~a workers" en-r))
  (check-true! (> (owm-state-prediction-army-val-p50 p-intact)
                  (owm-state-prediction-army-val-p50 p-crippled))
               (format "heavy combat kills reduce predicted ~a army_p50" en-r)))

;; -----------------------------------------------------------------------------
;; 6. Realistic Opening vs Pre-Contact Midgame Fog Calibration (8:00 Regime)
;; -----------------------------------------------------------------------------

;; Early 1:30 opening (no phantom midgame army)
(let* ([f-open (make-owm-obs-features #:our-race 'Protoss #:enemy-race 'Terran
                                      #:elapsed-sec 90.0 #:our-workers 19 #:our-bases 1
                                      #:our-army-val-weighted 100.0 #:confirmed-enemy-bases 1
                                      #:stale-unscouted-pads 3)]
       [pr-open (evaluate-owm-state-net f-open #:visible-army-val-weighted 0.0 #:confirmed-bases 1)])
  (check-true! (< (owm-state-prediction-army-val-p50 pr-open) 850.0)
               (format "90s opening army_p50 < 850 (got ~a)" (owm-state-prediction-army-val-p50 pr-open)))
  (check-true! (and (>= (owm-state-prediction-workers pr-open) 13.0)
                    (<= (owm-state-prediction-workers pr-open) 30.0))
               (format "90s opening workers in [13, 30] (got ~a)" (owm-state-prediction-workers pr-open))))

;; Undisturbed 8:00 (480s) ZvT & PvT pre-contact fog (0 visible units, 0 enemy kills)
(for ([our-r (in-list '(Zerg Protoss))])
  (define f-8m
    (make-owm-obs-features #:our-race our-r #:enemy-race 'Terran
                           #:elapsed-sec 480.0 #:our-workers 62 #:our-bases 4
                           #:our-army-val-weighted 3600.0
                           #:own-total-resources-lost 350.0
                           #:confirmed-enemy-resources-killed 150.0
                           #:confirmed-enemy-workers-killed 0.0
                           #:confirmed-enemy-bases 1
                           #:stale-unscouted-pads 4
                           #:confirmed-enemy-gases 1
                           #:seen-primary-prod 3 #:seen-tech-prod 2
                           #:seen-tech-tier 0.5
                           #:visible-enemy-army-val-weighted 0.0
                           #:fog-retained-army-val-weighted 120.0
                           #:dt-since-enemy-main-or-nat-seen 140.0
                           #:dt-since-enemy-combat-seen 140.0))
  (define pr-8m
    (evaluate-owm-state-net f-8m
                            #:visible-army-val-weighted 0.0
                            #:visible-army-val-unweighted 0.0
                            #:confirmed-bases 1
                            #:seen-prod-count 5
                            #:scouted-enemy-main? #t
                            #:seen-upgrades 0))
  (printf "[owm-state-net-test] ~avTerran 8:00 fog -> ~a\n"
          our-r (format-owm-state-prediction-line pr-8m))
  (check-true! (and (>= (owm-state-prediction-army-val-p50 pr-8m) 3000.0)
                    (<= (owm-state-prediction-army-val-p50 pr-8m) 7800.0))
               (format "~avT 8:00 fog army_p50 in [3000, 7800] (got ~a)"
                       our-r (owm-state-prediction-army-val-p50 pr-8m)))
  (check-true! (>= (owm-state-prediction-army-val-p80 pr-8m) 4000.0)
               (format "~avT 8:00 fog army_p80 >= 4000 (got ~a)"
                       our-r (owm-state-prediction-army-val-p80 pr-8m)))
  (check-true! (and (>= (owm-state-prediction-workers pr-8m) 38.0)
                    (<= (owm-state-prediction-workers pr-8m) 78.0))
               (format "~avT 8:00 fog workers in [38, 78] (got ~a)"
                       our-r (owm-state-prediction-workers pr-8m)))
  (check-true! (>= (owm-state-prediction-bases pr-8m) 2.0)
               (format "~avT 8:00 fog bases >= 2.0 (got ~a)"
                       our-r (owm-state-prediction-bases pr-8m))))

;; -----------------------------------------------------------------------------
;; Summary
;; -----------------------------------------------------------------------------

(printf "\n[owm-state-net-test] ~a passed, ~a failed\n" pass-count (length fail-msgs))
(unless (null? fail-msgs)
  (exit 1))
