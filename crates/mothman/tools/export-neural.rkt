#lang racket/base

(require json
         racket/flonum
         racket/match
         racket/runtime-path
         "../../../lib/neural/goal-cortex.rkt"
         "../../../lib/neural/goal-cortex-weights.rkt")

(define-runtime-path pro-checkpoints "../../../data/pro_starvation_checkpoints.sexp")

(define (write-weights)
  (unless (equal? (list GOAL-FEATURE-DIM GOAL-HIDDEN1-DIM GOAL-HIDDEN2-DIM GOAL-HEAD-DIM)
                  '(28 32 32 10))
    (error 'export-neural "Goal Cortex dimensions have changed"))
  (void (write-bytes #"MOTHGC01"))
  (for ([params (in-list (list GOAL-W-PRIOR GOAL-B-PRIOR GOAL-W1 GOAL-B1
                               GOAL-W2 GOAL-B2 GOAL-W3 GOAL-B3))]
        [size (in-list '(280 10 896 32 1024 32 320 10))])
    (unless (= (flvector-length params) size)
      (error 'export-neural "unexpected weight vector length"))
    (for ([v (in-flvector params)])
      (void (write-bytes (real->floating-point-bytes v 8 #f))))))

(define (fixture name features)
  (define normalized (goal-features->flvector features))
  (hasheq 'name name
          'features (cdr (vector->list (struct->vector features)))
          'normalized (for/list ([x (in-flvector normalized)]) x)
          'activations (for/list ([y (in-flvector (evaluate-goal-cortex-flvec normalized))]) y)))

;; Project fields recorded by professional replay checkpoints into the feature
;; constructor. Unrecorded tactical observations use the constructor defaults.
(define (pro-fixtures)
  (define seen (make-hash))
  (call-with-input-file pro-checkpoints
    (lambda (in)
      (for/fold ([cases '()] #:result (reverse cases))
                ([row (in-port read in)])
        (match-define (list 'pro-cp replay player race _ frame minerals gas supply _
                            _ workers bases geysers _ _ _ _ _) row)
        (define phase (min 3 (quotient frame 2688)))
        (define key (cons race phase))
        (cond
          [(hash-has-key? seen key) cases]
          [else
           (hash-set! seen key #t)
           (cons (fixture (format "~a/p~a/~a/~a" replay player race frame)
                          (make-belief-consistent-goal-features
                           #:race race #:frame frame #:workers workers
                           #:ready-bases bases #:ready-geysers geysers
                           #:avail-min minerals #:avail-gas gas #:supply-used supply))
                 cases)])))))

(define (write-fixtures)
  (write-json
   (append
    (pro-fixtures)
    (list
     (fixture "Terran with two simultaneous threats"
              (make-belief-consistent-goal-features
               #:race 'Terran #:workers 45 #:ready-bases 3 #:t2-ready #t
               #:enemy-estimated-bases 2 #:home-enemy-val 650.0 #:imminent-enemy-supply 18.0
               #:ally-army-val 900.0 #:visible-enemy-val 1300.0 #:believed-enemy-val 2100.0
               #:sim-survive-frac 0.4 #:sim-pre-shot-loss-frac 0.3))
     (fixture "Protoss air pressure and fog"
              (make-belief-consistent-goal-features
               #:race 'Protoss #:workers 62 #:ready-bases 4 #:supply-used 155 #:t3-ready #t
               #:enemy-capital-air-count 5 #:enemy-air-share 0.7 #:ally-aa-share 0.2
               #:fog-staleness 1.0 #:power-spike-active #t
               #:ally-army-val 5700.0 #:believed-enemy-val 7000.0))
     (fixture "outside domain"
              (goal-features 99.0 99.0 -99.0 99.0 -99.0 2.0 0.0 -5.0 5.0 2.0 0.0
                             1.0 9.0 -9.0 3.0 9.0 -9.0 9.0 9.0 9.0 -3.0 5.0 1.0
                             5.0 5.0 1.0 0.0 0.0))))))

(match (vector->list (current-command-line-arguments))
  [(list "weights") (write-weights)]
  [(list "fixtures") (write-fixtures)]
  [_ (error 'export-neural "expected weights or fixtures")])
