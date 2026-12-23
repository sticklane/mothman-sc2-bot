#lang racket/base

(require json
         racket/flonum
         racket/math
         "../../../lib/neural/goal-cortex.rkt"
         "../../../lib/neural/owm-state-net.rkt"
         (only-in "../../../lib/neural/owm-state-weights.rkt" OWM-STATE-IN-DIM OWM-STATE-OUT-DIM))

(define (fail fmt . args)
  (apply error 'check-strategy fmt args))

(define (field object key)
  (unless (and (hash? object) (hash-has-key? object key))
    (fail "missing field ~a" key))
  (hash-ref object key))

(define (finite-number? x)
  (and (real? x) (not (nan? x)) (not (infinite? x))))

(define (numbers row key count tick)
  (define values (field row key))
  (unless (and (list? values) (= (length values) count) (andmap finite-number? values))
    (fail "tick ~a: ~a must contain ~a finite numbers" tick key count))
  values)

(define (predict x evidence tick)
  (define (optional key)
    (define value (field evidence key))
    (cond [(eq? value 'null) #f]
          [(finite-number? value) value]
          [else (fail "tick ~a: evidence ~a must be a finite number or null" tick key)]))
  (define scouted? (field evidence 'scouted))
  (unless (boolean? scouted?)
    (fail "tick ~a: evidence scouted must be boolean" tick))
  (define pred
    (evaluate-owm-state-net-flvec
     x
     #:visible-army-val-weighted (optional 'visible)
     #:visible-army-val-unweighted (optional 'unweighted)
     #:confirmed-bases (optional 'bases)
     #:confirmed-gases (optional 'gases)
     #:seen-prod-count (optional 'production)
     #:scouted-enemy-main? scouted?
     #:seen-upgrades (optional 'upgrades)))
  (append (list (owm-state-prediction-workers pred)
                (owm-state-prediction-bases pred)
                (owm-state-prediction-gases pred)
                (owm-state-prediction-army-val-p50 pred)
                (owm-state-prediction-army-val-p80 pred)
                (owm-state-prediction-army-val-unweighted-p50 pred)
                (owm-state-prediction-upgrades pred))
          (for/list ([key (in-list OWM-CLADE-KEYS)])
            (hash-ref (owm-state-prediction-clade-shares pred) key))))

(define (compare row tick key expected scale)
  (define observed (numbers row key (length expected) tick))
  (for/fold ([maximum 0.0])
            ([actual (in-list observed)] [wanted (in-list expected)] [index (in-naturals)])
    (define delta (abs (- actual wanted)))
    (unless (<= delta (* 1e-12 (scale wanted)))
      (fail "tick ~a: ~a[~a] differs, Rust ~a, Racket ~a" tick key index actual wanted))
    (max delta maximum)))

(define (read-match filename)
  (call-with-input-file filename
    (lambda (in)
      (define result (read-json in))
      (unless (eof-object? (read-json in))
        (fail "expected one JSON object"))
      result)))

(define args (current-command-line-arguments))
(unless (= (vector-length args) 1)
  (fail "usage: racket check-strategy.rkt MATCH.json"))

(define run (read-match (vector-ref args 0)))
(unless (and (eq? (field run 'shadow_models) #t) (eq? (field run 'neural) #f))
  (fail "expected a shadow-model match with neural control disabled"))
(define rows (field run 'strategy))
(unless (and (list? rows) (pair? rows))
  (fail "expected a nonempty strategy array"))

(define-values (_ max-prediction max-activation max-flow)
  (for/fold ([previous -1] [max-prediction 0.0] [max-activation 0.0] [max-flow 0.0])
            ([row (in-list rows)])
    (define tick (field row 'tick))
    (unless (and (exact-nonnegative-integer? tick) (> tick previous))
      (fail "expected strictly increasing ticks, got ~a after ~a" tick previous))
    (define owm-x
      (apply flvector (map exact->inexact (numbers row 'owm_features OWM-STATE-IN-DIM tick))))
    (define goal-x
      (apply flvector (map exact->inexact (numbers row 'goal_features GOAL-FEATURE-DIM tick))))
    (define predictions (predict owm-x (field row 'evidence) tick))
    (unless (= (length predictions) OWM-STATE-OUT-DIM)
      (fail "unexpected Racket prediction dimension"))
    (define activations
      (for/list ([v (in-flvector (evaluate-goal-cortex-flvec goal-x))]) v))
    (define flow
      (for/list ([v (in-flvector (goal-flow-simplex (apply goal-activations activations)
                                                     #:features goal-x))])
        v))
    (values tick
            (max max-prediction (compare row tick 'prediction predictions (lambda (v) (max 1.0 (abs v)))))
            (max max-activation (compare row tick 'activations activations (lambda (_) 1.0)))
            (max max-flow (compare row tick 'flow flow (lambda (_) 1.0))))))

(write-json (hasheq 'rows (length rows)
                    'max_prediction_error max-prediction
                    'max_activation_error max-activation
                    'max_flow_error max-flow))
(newline)
