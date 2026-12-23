#lang racket/base

(require json racket/flonum racket/list racket/match racket/runtime-path
         "../../../lib/neural/goal-cortex.rkt")

(define-runtime-path existing-tests "../../../tests/goal-cortex-test.rkt")

(define (read-case args)
  (let loop ([rest args] [inputs (hasheq)])
    (match rest
      ['() inputs]
      [(list* (? keyword? kw) value more)
       (define key (string->symbol (keyword->string kw)))
       (match value
         [(or (? real?) (? boolean?)) (loop more (hash-set inputs key value))]
         [(list 'quote (? symbol? race)) #:when (eq? key 'race)
          (loop more (hash-set inputs key (symbol->string race)))]
         ['r #:when (eq? key 'race) (loop more (hash-set inputs key "all"))]
         [_ #f])]
      [_ #f])))

;; Read only literal feature constructor calls from the existing Racket tests.
;; Expanding or running those suites is unnecessary for fixture generation.
(define (original-cases)
  (define source
    (call-with-input-file existing-tests
      (lambda (in) (parameterize ([read-accept-reader #t]) (read in)))))
  (let walk ([form source])
    (match form
      [(list 'make-belief-consistent-goal-features args ...)
       (define row (read-case args))
       (if (and row (hash-has-key? row 'workers)) (list row) '())]
      [(? list?) (append-map walk form)]
      [_ '()])))

(define extra-cases
  (list
   (hasheq 'race "Protoss" 'workers 54 'ready-bases 3 'ready-geysers 5
           'our-bases 3 'enemy-estimated-bases 5 'enemy-bases 1
           'avail-min 1230 'avail-gas 590 'supply-used 178
           'ally-army-supply 77 'ally-army-val 5750.0 'visible-enemy-val 2300.0
           'believed-enemy-val 6500.0 'open-slots 12 'total-slots 20
           'facility-drain-sec 32.4 'min-rate-sec 24.9 'gas-rate-sec 10.1
           'patch-depletion-urg 0.6 'missing-addon-frac 0.3 'cheese-window-rem 0.43
           't2-ready #t 't3-ready #t 'enemy-capital-air-count 3
           'enemy-air-share 0.3 'ally-aa-share 0.25 'requires-anti-air? #t
           'our-upgrade-count 5 'enemy-upgrade-count 4 'enemy-upgrade-advantage 0.4
           'our-spike-eta-sec 7.0 'enemy-threat-eta-sec 9.0 'fund-wait-sec 23.0
           'home-enemy-val 315.0 'imminent-enemy-supply 11.5
           'sim-commit-net-delta 1433.0 'sim-retreat-net-delta 350.0 'sim-cvar-net-delta -320.0
           'sim-survive-frac 0.58 'sim-cvar-survive-frac 0.24 'sim-pre-shot-loss-frac 0.15
           'fog-staleness 0.32 'fog-sigma 0.54 'own-workers-lost 2
           'enemy-workers-killed 7 'own-army-lost 300.0 'enemy-army-killed 850.0)
   (hasheq 'race "Zerg" 'workers 40 'ready-bases 2 'ready-geysers 3
           'supply-used 94 'avail-min 180 'avail-gas 65
           'enemy-estimated-bases 5 'enemy-bases 1 'visible-enemy-val 2800
           'believed-enemy-val 1600 'ally-army-val 2600 'enemy-splash-share 0.6
           'imminent-home-threat 0.41 'imminent-midmap-threat 0.1
           'enemy-threat-eta-sec 2.0 'our-spike-eta-sec 0.0
           'enemy-air-share 0.05 'ally-aa-share 0.1 'requires-anti-air? #t
           'ideal-workers 55 't2-ready #t 'facility-drain-ratio 0.2
           'gas-drain-ratio 2.4 'fund-wait-sec 40.0)))

(define (fixture label row)
  (define keys (sort (hash-keys row) symbol<?))
  (define input
    (for/list ([key (in-list keys)])
      (if (eq? key 'race) (string->symbol (hash-ref row key)) (hash-ref row key))))
  (define features
    (keyword-apply make-belief-consistent-goal-features
                   (map (lambda (key) (string->keyword (symbol->string key))) keys)
                   input '()))
  (hasheq 'name label
          'inputs row
          'features (for/list ([value (in-flvector (goal-features->flvector features))]) value)
          'activations (for/list ([value (in-flvector (evaluate-goal-cortex-flvec features))]) value)))

(write-json
 (append
  (append-map
   (lambda (row index)
     (define race (hash-ref row 'race "Terran"))
     (for/list ([r (in-list (if (equal? race "all") '("Zerg" "Terran" "Protoss") (list race)))])
       (fixture (format "goal-cortex-test.rkt case ~a/~a" index r) (hash-set row 'race r))))
   (original-cases) (range (length (original-cases))))
  (for/list ([row (in-list extra-cases)] [index (in-naturals)])
    (fixture (format "combined evidence ~a" index) row))))
