#lang racket/base
;; Evaluate the production Larva-split expressions at explicit frame boundaries.
(require json racket/list racket/match racket/math racket/runtime-path)

(define-runtime-path source "../../../lib/macro/worker-and-expand-governor.rkt")
(define module-form
  (call-with-input-file source
    (lambda (input)
      (parameterize ([read-accept-reader #t])
        (syntax->datum (read-syntax source input))))))

(define (binding forms name)
  (or (findf (lambda (form)
               (match form
                 [(list 'define (== name) _) #t]
                 [(list 'define (list (== name) _ ...) _ ...) #t]
                 [_ #f]))
             forms)
      (error 'export-larva "missing production binding ~a" name)))

(define (function-body name)
  (cddr (binding (cdr (fourth module-form)) name)))

(define plan (function-body 'plan-worker-and-expand!))
(define goal-forms
  (map (lambda (name) (binding plan name))
       '(raw-goal-larva-frac surv-larva-cap allin-brake-larva-cap zerg-worker-frac)))
(define train (function-body 'run-worker-training!))
(define train-tail
  (match (last train)
    [(list 'cond _ ... (list 'else body ...)) body]
    [_ (error 'export-larva "unrecognized production training branch")]))
(define train-forms
  (map (lambda (name) (binding train-tail name)) '(capped-open worker-request batch)))

(define module-path (list 'file (path->string source)))
(void (dynamic-require module-path #f))
(define ns (module->namespace module-path))

;; Expand the production expressions only once. Runtime JSON is passed as
;; values to this procedure and never becomes part of an eval expression.
(define evaluate-row
  (parameterize ([current-namespace ns])
    (eval
     (quasiquote
      (lambda (workers early-survival-deficit? ally-val-est early-survival-val-floor
               ally-sup s-safe open-cnt max-larva-quota deficit minerals free-supply
               worker-goal army-goal flow-workers flow-army features)
        (let* ([race 'Zerg] [enemy-race 'Terran] [frame 4500]
               [feature-vector (and features (apply flvector features))]
               [eff-goals-we
                (if feature-vector
                    (apply goal-activations
                           (for/list ([a (in-flvector (evaluate-goal-cortex-flvec feature-vector))]) a))
                    (goal-activations worker-goal 0.0 0.0 0.0 0.0 army-goal 0.0 0.0 0.0 0.0))]
               [native-flow (and feature-vector (goal-flow-simplex eff-goals-we #:features feature-vector))]
               [fsim-we (or native-flow (not (eq? flow-workers 'null)))]
               [w-workers-sim (if native-flow (flvector-ref native-flow 0)
                                  (if (eq? flow-workers 'null) 0.0 flow-workers))]
               [w-army-sim (if native-flow (flvector-ref native-flow 2)
                               (if (eq? flow-army 'null) 0.0 flow-army))]
               [zerg-acute-breach? #f] [zerg-66plus-severely-outgunned? #f]
               [zvz-low-drone-roach-counter-brake? #f] [zerg-2base-allin-drone-brake? #f]
               [zerg-safe-early-owm-macro? #f] [handoff-active? #f] [under-attack? #t]
               [zerg-peaceful-droning? #f] [worker-loss-recovery-active? #f]
               [confirmed-timing-hold? #f] [post-pressure-catchup? #f]
               [post10m-def-econ-recovery? #f] [unbreached-tempo-window? #f]
               [posture 'defend-rush] [active-mining-bases 1]
               [zerg-gas-bank-flush-due? #f] [greedy-macro-parity-active? #f]
               [zerg-unpressured-early-macro? #f] [peaceful-drone-surge-cap 200]
               [slot 'larva] [zerg-gas-larva-blend-cap open-cnt]
               [terran-pre6m-combat-slot-yield? #f] [heavy-tech-slot-yield-above-66w? #f]
               [pt-catchup? #f] [saturated-3b-idle-tech-throttle? #f]
               [ledger (resource-ledger frame race minerals 0 free-supply 0.0 0.0
                                        (make-hasheq (list (cons 'larva open-cnt)))
                                        (hasheq) (hasheq) '() '())]
               [w-node (lookup-sc2-tech-node 'drone)] [w-sym 'drone] [tier 'T2-macro]
               [plan 'survival-plan-boundary])
          ,@goal-forms
          (define (worker-expand-plan-early-survival-deficit? _) early-survival-deficit?)
          (define (worker-expand-plan-zerg-worker-frac _) zerg-worker-frac)
          ,@train-forms
          (define affordable
            (if (zero? open-cnt) 0 (ledger-max-committable-count ledger (worker-request open-cnt))))
          (define drones ,(last train-tail))
          (list raw-goal-larva-frac zerg-worker-frac batch drones affordable
                (goal-activations-workers eff-goals-we) (goal-activations-army eff-goals-we)
                (if fsim-we w-workers-sim 'null) (if fsim-we w-army-sim 'null))))))))

(define (reference name inputs [features #f])
  (define result
    (apply evaluate-row
           (append
            (for/list ([key '(workers early_survival_deficit ally_value survival_value_floor
                                      ally_supply safe_supply open_larvae larva_quota worker_deficit
                                      minerals free_supply worker_goal army_goal flow_workers flow_army)])
              (define value (hash-ref inputs key))
              (if (and (eq? key 'larva_quota) (eq? value 'null)) #f value))
            (list features))))
  (match-define (list raw effective batch drones affordable w a fw fa) result)
  (define actual-inputs
    (hash-set* inputs 'worker_goal w 'army_goal a 'flow_workers fw 'flow_army fa
               'affordable affordable))
  (hasheq 'name name
          'inputs (if features (hash-set actual-inputs 'normalized_features features) actual-inputs)
          'expected (hasheq 'raw_fraction raw 'effective_fraction effective 'batch batch 'drones drones)))

(define defaults
  (hasheq 'worker_goal 0.90 'army_goal 0.30 'flow_workers 0.60 'flow_army 0.40
          'workers 22 'early_survival_deficit #t 'ally_value 300.0 'survival_value_floor 500.0
          'ally_supply 3.0 'safe_supply 6.0 'open_larvae 8 'larva_quota 8
          'worker_deficit 9 'minerals 400 'free_supply 8))
(define (fixture name . overrides)
  (reference name
             (for/fold ([inputs defaults]) ([entry (in-list overrides)])
               (hash-set inputs (car entry) (cdr entry)))))

(define default-rows
 (lambda ()
  (list (fixture "severe-deficit" '(ally_value . 100.0))
       (fixture "under-20-worker-boundary" '(workers . 19) '(ally_value . 100.0))
       (fixture "at-20-worker-boundary" '(workers . 20) '(ally_value . 100.0))
       (fixture "moderate-deficit")
       (fixture "at-severe-ratio-boundary" '(ally_value . 175.0))
       (fixture "at-moderate-ratio-boundary" '(ally_value . 350.0))
       (fixture "weak-worker-activation" '(worker_goal . 0.12) '(army_goal . 0.90))
       (fixture "no-flow-input" '(flow_workers . null) '(flow_army . null))
       (fixture "zero-flow-denominator" '(flow_workers . 0.0) '(flow_army . 0.0))
       (fixture "affordability-rounds-down" '(minerals . 150))
       (fixture "positive-rounded-cap" '(minerals . 200))
       (fixture "quota-limits-drones" '(larva_quota . 1))
       (fixture "deficit-limits-drones" '(worker_deficit . 1))
       (fixture "no-larvae" '(open_larvae . 0))
       (fixture "no-minerals" '(minerals . 0))
       (fixture "no-supply" '(free_supply . 0))
       (fixture "no-worker-deficit" '(worker_deficit . 0))
       (fixture "at-safe-supply" '(ally_supply . 6.0) '(minerals . 100))
       (fixture "no-quota" '(larva_quota . null) '(minerals . 100))
       (fixture "below-worker-floor" '(workers . 15) '(minerals . 100))
       (fixture "at-worker-floor" '(workers . 16))
       (fixture "no-survival-deficit" '(early_survival_deficit . #f) '(minerals . 100))
       (reference "trained-goal-and-flow" defaults
                  '(0.68 0.54 0.45 0.10 0.30 0.45 0.25 0.0 0.33 0.47 0.0 0.0
                    0.0 0.0 0.0 0.0 0.0 0.35 0.50 0.0 0.0 0.70 0.0 0.0
                    0.10 0.0 0.30 0.25)))))

;; Validate external rows before calling the compiled production procedure.
(define (finite-number? x)
  (and (real? x) (not (nan? x)) (not (infinite? x))))

(define (in-range? x low high)
  (and (finite-number? x) (<= low x high)))

(define (count? x)
  (and (exact-nonnegative-integer? x) (<= x #xffffffff)))

(define required-fields
  '(workers early_survival_deficit ally_value survival_value_floor ally_supply
    safe_supply open_larvae larva_quota worker_deficit minerals free_supply))
(define model-fields '(worker_goal army_goal flow_workers flow_army))
(define permitted-fields (append required-fields model-fields '(normalized_features affordable)))

(define (external-row row)
  (unless (and (hash? row) (= (hash-count row) 2)
               (string? (hash-ref row 'name #f))
               (positive? (string-length (hash-ref row 'name)))
               (hash? (hash-ref row 'inputs #f)))
    (error 'export-larva "expected row with a nonempty name and inputs object"))
  (define name (hash-ref row 'name))
  (define inputs (hash-ref row 'inputs))
  (define (require-field field good?)
    (unless (and (hash-has-key? inputs field) (good? (hash-ref inputs field)))
      (error 'export-larva "~a: missing or invalid ~a" name field)))
  (for ([(field _) (in-hash inputs)])
    (unless (memq field permitted-fields)
      (error 'export-larva "~a: unknown input ~a" name field)))
  (for ([field '(workers open_larvae worker_deficit minerals)])
    (require-field field count?))
  (require-field 'early_survival_deficit boolean?)
  (require-field 'larva_quota (lambda (x) (or (eq? x 'null) (count? x))))
  (for ([field '(ally_value survival_value_floor ally_supply safe_supply free_supply)])
    (require-field field (lambda (x) (in-range? x 0 #xffffffff))))
  (when (hash-has-key? inputs 'affordable)
    (require-field 'affordable count?))

  (define features (hash-ref inputs 'normalized_features #f))
  (when (hash-has-key? inputs 'normalized_features)
    (require-field
     'normalized_features
     (lambda (xs)
       (and (list? xs) (= (length xs) 28)
            (for/and ([x (in-list xs)] [i (in-naturals)])
              (in-range? x
                         (if (memv i '(7 12 13 15 16 19)) -1.0 0.0)
                         (case i [(0) 1.5] [(1) 1.2] [else 1.0])))))))
  (define (valid-model-field? key value)
    (if (memq key '(worker_goal army_goal))
        (in-range? value 0.0 1.0)
        (or (eq? value 'null) (in-range? value 0.0 1.0))))
  (for ([field (in-list model-fields)] #:when (or (not features) (hash-has-key? inputs field)))
    (require-field field (lambda (x) (valid-model-field? field x))))
  (define supplied-flow-workers (hash-ref inputs 'flow_workers 'null))
  (define supplied-flow-army (hash-ref inputs 'flow_army 'null))
  (unless (or features (equal? (eq? supplied-flow-workers 'null) (eq? supplied-flow-army 'null)))
    (error 'export-larva "~a: flow inputs must both be numeric or both null" name))
  ;; When features are present these defaults merely supply the inactive arm
  ;; of the closure. The trained production model provides all four outputs.
  (reference name
             (for/fold ([row-inputs inputs]) ([key (in-list model-fields)])
               (if (hash-has-key? row-inputs key)
                   row-inputs
                   (hash-set row-inputs key (if (memq key '(worker_goal army_goal)) 0.0 'null))))
             features))

(define (read-rows)
  (define rows (read-json))
  (unless (and (list? rows) (eof-object? (read-json)))
    (error 'export-larva "expected one JSON array on stdin"))
  (map external-row rows))

(write-json
 (match (vector->list (current-command-line-arguments))
   ['() (default-rows)]
   [(list "--rows") (read-rows)]
   [_ (error 'export-larva "usage: racket export-larva.rkt [--rows]")]))
(newline)
