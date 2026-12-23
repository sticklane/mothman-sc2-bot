#lang racket/base

(require json
         "../../../lib/opponent-world-model.rkt"
         "../../../lib/neural/owm-training-frame.rkt")

;; Read the actual input to the live predictor, before belief blending.
(define model (make-opponent-world-model 'Terran))
(define (sample tick units [dead '()])
  (define (enemy pair)
    (hasheq 'id (car pair) 'type (hash-ref (hasheq 48 'marine 51 'marauder) (cadr pair))
            'x (+ 80.0 (car pair)) 'y 60.0 'hp 40 'display-type 1))
  (step-opponent-world-model!
   model
   (hasheq 'frame tick 'our-race 'Protoss 'enemy-race 'Terran
           'base-x 20.0 'base-y 20.0 'enemy-x 155.0 'enemy-y 150.0
           'enemy-units (map enemy units) 'enemy-buildings '() 'dead-unit-tags dead))
  (define snapshot (owm-belief-telemetry-snapshot model #f tick))
  (define row (line->training-frame (hash-ref snapshot 'net-input-line)))
  (hasheq 'tick tick 'units units 'dead dead 'retained (owm-training-frame-retained row)))

(write-json
 (list (sample 2240 '((1 48) (2 51)))
       (sample 2244 '())
       (sample 2252 '((2 51) (3 51)))
       (sample 2256 '() '(1))
       (sample 3709 '())
       (sample 4716 '())
       (sample 4717 '())))
