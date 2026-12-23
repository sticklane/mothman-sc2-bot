#lang racket/base

(require json racket/flonum
         "../../../lib/opponent-world-model.rkt"
         "../../../lib/neural/owm-training-frame.rkt")

(define model (make-opponent-world-model 'Terran))
(define type-symbols
  (hasheq 45 'scv 84 'probe 104 'drone 116 'drone-burrowed 89 'spawning-pool 268 'mule))

(define (sample frame contacts dead [race 'Terran])
  (define (observation row)
    (apply (lambda (id kind x y progress)
             (hasheq 'id id 'type (hash-ref type-symbols kind) 'x x 'y y
                     'hp 40 'build-progress progress 'display-type 1))
           row))
  (step-opponent-world-model!
   model
   (hasheq 'frame frame 'our-race 'Protoss 'enemy-race race
           'base-x 20.0 'base-y 20.0 'enemy-x 155.0 'enemy-y 150.0
           'enemy-units (map observation (filter (lambda (r) (not (= (cadr r) 89))) contacts))
           'enemy-buildings (map observation (filter (lambda (r) (= (cadr r) 89)) contacts))
           'dead-unit-tags dead))
  (define snapshot (owm-belief-telemetry-snapshot model #f frame))
  (define x (owm-training-frame-x (line->training-frame (hash-ref snapshot 'net-input-line))))
  (hasheq 'frame frame 'visible contacts 'dead dead
          'decayed (* 70.0 (flvector-ref x 19))
          'kills (hash-ref (hash-ref snapshot 'bilateral-attrition) 'enemy-workers-killed)))

(write-json
 (list
  (sample 0 '((1 45 75.0 70.0 1.0) (2 45 80.0 70.0 1.0) (3 268 82.0 70.0 1.0)) '())
  (sample 4 '() '())
  (sample 8 '((1 45 75.5 70.0 1.0)) '())
  ;; Repeat the still-visible SCV before a nearby returning SCV with a new tag.
  (sample 100 '((2 45 80.0 70.0 1.0) (4 45 75.6 70.0 1.0)) '())
  (sample 2116 '() '())
  (sample 2564 '() '())
  (sample 2565 '() '())
  (sample 2570 '() '(2 999))
  ;; Rewind (new game), then observe one real kill and one consumed Drone.
  (sample 0 '((9 104 75.0 70.0 1.0) (13 104 94.0 70.0 1.0)) '() 'Zerg)
  (sample 4 '((11 89 75.0 72.0 0.2)) '(9 13 13 999) 'Zerg)
  (sample 8 '((11 89 75.0 72.0 0.3)) '(9 13) 'Zerg)))
