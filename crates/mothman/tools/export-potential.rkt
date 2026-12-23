#lang racket/base

(require json
         racket/flonum
         racket/match
         "../../../lib/neural/goal-cortex.rkt"
         "../../../lib/neural/goal-cortex-weights.rkt")

(define (write-weights)
  (unless (equal? (list GOAL-FEATURE-DIM GOAL-PHI-HIDDEN-DIM) '(28 24))
    (error 'export-potential "Goal Cortex potential dimensions have changed"))
  (void (write-bytes #"MOTHPH01"))
  (for ([params (in-list (list GOAL-PHI-W-PRIOR (flvector GOAL-PHI-B-PRIOR)
                               GOAL-PHI-W1 GOAL-PHI-B1
                               GOAL-PHI-W2 (flvector GOAL-PHI-B2)))]
        [size (in-list '(28 1 672 24 24 1))])
    (unless (= (flvector-length params) size)
      (error 'export-potential "unexpected weight vector length"))
    (for ([v (in-flvector params)])
      (void (write-bytes (real->floating-point-bytes v 8 #f))))))

(define (fixture name normalized)
  (hasheq 'name name
          'normalized (for/list ([x (in-flvector normalized)]) x)
          'shadow_prices
          (for/list ([price (in-flvector (evaluate-pro-shadow-prices-flvec normalized))])
            price)))

(define (write-fixtures)
  (define realistic
    (for*/list ([race (in-list '(Protoss Terran Zerg))]
                [economy (in-list '((16 1 0 20 40 0)
                                    (42 2 3 74 260 160)
                                    (78 4 8 179 1240 320)))])
      (match-define (list workers bases geysers supply minerals gas) economy)
      (fixture
       (format "~a at ~a workers" race workers)
       (goal-features->flvector
        (make-belief-consistent-goal-features
         #:race race #:workers workers #:ready-bases bases #:ready-geysers geysers
         #:supply-used supply #:avail-min minerals #:avail-gas gas
         #:t2-ready (> bases 1) #:t3-ready (> bases 2)
         #:ally-army-val (* bases 450.0) #:believed-enemy-val (* bases 600.0))))))
  (define (feature-boundary high?)
    (apply flvector
           (for/list ([i (in-range GOAL-FEATURE-DIM)])
             (cond [(memv i '(7 12 13 15 16 19)) (if high? 1.0 -1.0)]
                   [(not high?) 0.0]
                   [(= i 0) 1.5]
                   [(= i 1) 1.2]
                   [else 1.0]))))
  (define (at-knees delta)
    (define x (make-flvector GOAL-FEATURE-DIM 0.0))
    (for ([i (in-list '(0 1 2 10 12 13))]
          [value (in-list '(0.96 0.92 0.55 1.0 0.0 0.0))])
      (flvector-set! x i (if (= i 10) (min 1.0 (+ value delta)) (+ value delta))))
    (flvector-set! x 3 0.75)
    x)
  (write-json
   (append realistic
           (list (fixture "Lower feature limits" (feature-boundary #f))
                 (fixture "Upper feature limits" (feature-boundary #t))
                 (fixture "Below the physical thresholds" (at-knees -0.001))
                 (fixture "At the physical thresholds" (at-knees 0.0))
                 (fixture "Above the physical thresholds" (at-knees 0.001))))))

(match (vector->list (current-command-line-arguments))
  [(list "weights") (write-weights)]
  [(list "fixtures") (write-fixtures)]
  [_ (error 'export-potential "expected weights or fixtures")])
