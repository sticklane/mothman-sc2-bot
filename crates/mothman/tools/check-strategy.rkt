#lang racket/base

(require json
         racket/flonum
         racket/math
         (only-in "../../../lib/macro/resource-ledger.rkt" compute-live-income-rates)
         (only-in "../../../lib/sc2-game-constants.rkt" SC2-FASTER-FPS)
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

(define (natural object key tick)
  (define value (field object key))
  (unless (exact-nonnegative-integer? value)
    (fail "tick ~a: ~a must be a nonnegative integer" tick key))
  value)

(define (check-number actual expected tick label)
  (unless (and (finite-number? actual)
               (<= (abs (- actual expected)) (* 1e-12 (max 1.0 (abs expected)))))
    (fail "tick ~a: ~a differs, Rust ~a, Racket ~a" tick label actual expected)))

(define (bounded-number object key upper tick)
  (define value (field object key))
  (unless (and (finite-number? value) (<= 0.0 value upper))
    (fail "tick ~a: ~a must be between 0 and ~a" tick key upper))
  value)

(define (cheese-remaining row workers tick)
  (define opening (field row 'opening))
  (define commitment (hash-ref row 'commitment_workers workers))
  (unless (or (equal? commitment workers)
              (and reinforcement? (hash? opening)
                   (= commitment (add1 workers) (field opening 'worker_cap))
                   (zero? (field row 'home_value))
                   (zero? (field row 'home_supply))))
    (fail "tick ~a: invalid commitment worker count" tick))
  (cond
    [(eq? opening 'null) 0.0]
    [else
     (define fallback-tick (natural opening 'fallback_tick tick))
     (define worker-cap (natural opening 'worker_cap tick))
     (define fallback-sec (/ (exact->inexact fallback-tick) SC2-FASTER-FPS))
     (define elapsed-sec (/ (exact->inexact tick) SC2-FASTER-FPS))
     (if (< elapsed-sec fallback-sec)
         (* (if (< commitment worker-cap) 0.20 1.0)
            (/ (- fallback-sec elapsed-sec) fallback-sec))
         0.0)]))

(define (check-income row income goal-x tick)
  (define ready-bases (natural row 'bases tick))
  (define workers (natural row 'workers tick))
  (define mineral-workers (natural income 'mineral_workers tick))
  (define gas-workers (natural income 'gas_workers tick))
  (define ready-geysers (natural income 'ready_geysers tick))
  (define rich-geysers (natural income 'rich_geysers tick))
  (define total-bases (natural income 'total_bases tick))
  (check-number (natural income 'ready_bases tick) ready-bases tick 'income.ready_bases)
  (unless (>= total-bases ready-bases)
    (fail "tick ~a: income total_bases ~a is lower than ready bases ~a" tick total-bases ready-bases))
  (unless (>= workers (+ mineral-workers gas-workers))
    (fail "tick ~a: census ~a is lower than the assigned worker count" tick workers))
  (unless (<= rich-geysers ready-geysers)
    (fail "tick ~a: income rich_geysers ~a exceeds ready geysers ~a" tick rich-geysers ready-geysers))
  (define-values (minerals gas)
    (compute-live-income-rates mineral-workers gas-workers
                               #:ready-bases ready-bases
                               #:ready-geysers ready-geysers
                               #:active-mules (natural income 'active_mules tick)
                               #:rich-geysers rich-geysers))
  (check-number (field income 'minerals) minerals tick 'income.minerals)
  (check-number (field income 'gas) gas tick 'income.gas)
  (define facility-drain (bounded-number income 'facility_drain +inf.0 tick))
  (define gas-drain (bounded-number income 'facility_gas_drain facility-drain tick))
  (define race (string->symbol (field run 'race)))
  (define zerg? (eq? race 'Zerg))
  (define hatcheries (max 1 total-bases))
  (when zerg?
    (check-number facility-drain (* 9.5 hatcheries) tick 'income.facility_drain)
    (check-number gas-drain (* 2.2 hatcheries) tick 'income.facility_gas_drain)
    (check-number (natural income 'total_slots tick) (* 3 hatcheries) tick 'income.total_slots))
  (define gas-ratio (min 3.0 (/ gas-drain (max 1.0 gas))))
  (define mineral-ratio
    (min 3.0 (/ (- facility-drain gas-drain) (max 2.0 minerals))))
  (check-number (field income 'gas_ratio) gas-ratio tick 'income.gas_ratio)
  (check-number (field income 'mineral_ratio) mineral-ratio tick 'income.mineral_ratio)
  (define missing-addon-frac (bounded-number income 'missing_addon_fraction 1.0 tick))
  (define expected-features
    (goal-features->flvector
     (make-belief-consistent-goal-features
      #:race race
      #:workers workers
      #:ready-bases ready-bases
      #:ready-geysers ready-geysers
      #:our-bases total-bases
      #:open-slots (bounded-number row 'open_slots +inf.0 tick)
      #:total-slots (natural income 'total_slots tick)
      #:avail-min (natural row 'minerals tick)
      #:avail-gas (natural row 'gas tick)
      #:min-rate-sec minerals
      #:gas-rate-sec gas
      #:facility-drain-sec facility-drain
      #:gas-drain-ratio gas-ratio
      #:missing-addon-frac missing-addon-frac
      #:cheese-window-rem (cheese-remaining row workers tick))))
  (for ([index (in-list '(0 1 2 3 4 5 8 9 25 26 27))])
    (check-number (flvector-ref goal-x index)
                  (flvector-ref expected-features index)
                  tick (format "goal_features[~a]" index)))
  (values gas-ratio mineral-ratio))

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
(define reinforcement? (hash-ref run 'reinforce_models #f))
(define shadow? (hash-ref run 'shadow_models #f))
(define neural? (field run 'neural))
(define study (hash-ref run 'study #f))
(define start (and (hash? study) (hash-ref study 'start #f)))
(define limit (hash-ref run 'loop_limit #f))
(unless (and (andmap boolean? (list shadow? reinforcement? neural?))
             (cond
               [neural? (and (not shadow?) (not reinforcement?)
                             (eq? (field run 'expand) #t)
                             (exact-positive-integer? start)
                             (exact-positive-integer? limit)
                             (< start limit)
                             (zero? (modulo start 4)))]
               [shadow? (not reinforcement?)]
               [else (and reinforcement? (eq? (field run 'twelve_pool) #t))]))
  (fail "expected a shadow run, a 12 Pool reinforcement study or a neural expansion study"))
(define rows (field run 'strategy))
(unless (and (list? rows) (pair? rows))
  (fail "expected a nonempty strategy array"))

(define end (field run 'end_tick))
(define result (field run 'result))
(define at-limit? (equal? result "Limit"))
(define next (* 4 (length rows)))
(unless (and (exact-nonnegative-integer? end)
             (or (not neural?)
                 (and (member result '("Victory" "Defeat" "Tie" "Undecided" "Limit"))
                      (<= end limit)
                      (or (not at-limit?) (= end limit))))
             (<= end next (+ end (if at-limit? 0 4))))
  (fail "incomplete decision trace at tick ~a" end))
(define with-income? (hash-has-key? (car rows) 'income))
(when (and neural? (not with-income?))
  (fail "neural expansion study requires economic evidence"))

(define potential? (hash-ref run 'potential_model #f))
(define digests (hash-ref run 'model_sha256 (hasheq)))
(unless (and (boolean? potential?) (hash? digests)
             (eq? potential? (hash-has-key? digests 'potential)))
  (fail "potential availability disagrees with frozen model set"))

(define-values (_ max-prediction max-activation max-flow max-price)
  (for/fold ([previous -4] [max-prediction 0.0] [max-activation 0.0] [max-flow 0.0] [max-price 0.0])
            ([row (in-list rows)])
    (define tick (field row 'tick))
    (unless (and (exact-nonnegative-integer? tick) (= tick (+ previous 4)))
      (fail "expected a decision every four loops, got ~a after ~a" tick previous))
    (define owm-x
      (apply flvector (map exact->inexact (numbers row 'owm_features OWM-STATE-IN-DIM tick))))
    (define goal-x
      (apply flvector (map exact->inexact (numbers row 'goal_features GOAL-FEATURE-DIM tick))))
    (unless (eq? with-income? (hash-has-key? row 'income))
      (fail "tick ~a: inconsistent economic evidence" tick))
    (define-values (gas-ratio mineral-ratio)
      (if (hash-has-key? row 'income)
          (check-income row (field row 'income) goal-x tick)
          (values #f #f)))
    (define predictions (predict owm-x (field row 'evidence) tick))
    (unless (= (length predictions) OWM-STATE-OUT-DIM)
      (fail "unexpected Racket prediction dimension"))
    (when (hash-has-key? row 'believed_army)
      (define remembered (bounded-number row 'retained_unweighted +inf.0 tick))
      (check-number (field row 'believed_army)
                    (max remembered (list-ref predictions 5)) tick 'believed_army))
    (define activations
      (for/list ([v (in-flvector (evaluate-goal-cortex-flvec goal-x))]) v))
    (unless (eq? potential? (hash-has-key? row 'shadow_prices))
      (fail "tick ~a: unexpected or missing shadow prices" tick))
    (define price-error
      (if potential?
          (compare row tick 'shadow_prices
                   (for/list ([v (in-flvector (evaluate-pro-shadow-prices-flvec goal-x))]) v)
                   (lambda (_) 1.0))
          0.0))
    (define flow
      (for/list ([v (in-flvector (goal-flow-simplex (apply goal-activations activations)
                                                     #:features goal-x
                                                     #:gas-drain-ratio gas-ratio
                                                     #:min-drain-ratio mineral-ratio))])
        v))
    (when (hash-has-key? row 'prefer_army)
      (define expected
        (and reinforcement?
             (> (field row 'commitment_workers) (field row 'workers))
             (> (list-ref flow 2) (car flow))))
      (unless (eq? expected (field row 'prefer_army))
        (fail "tick ~a: incorrect reinforcement preference" tick)))
    (values tick
            (max max-prediction (compare row tick 'prediction predictions (lambda (v) (max 1.0 (abs v)))))
            (max max-activation (compare row tick 'activations activations (lambda (_) 1.0)))
            (max max-flow (compare row tick 'flow flow (lambda (_) 1.0)))
            (max max-price price-error))))

(write-json (hasheq 'rows (length rows)
                    'max_prediction_error max-prediction
                    'max_activation_error max-activation
                    'max_flow_error max-flow
                    'max_shadow_price_error (if potential? max-price 'null)))
(newline)
