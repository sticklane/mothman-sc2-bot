#lang racket/base

(require rackunit "../lib/opponent-world-model.rkt")

;; The initial observation projects a natural straight toward home.
;; Terrain analysis arrives on the next observation.
(define (natural-after state candidates)
  (define model (make-opponent-world-model 'Zerg))
  (define start
    (hash 'frame 0 'enemy-race 'Zerg 'enemy-x 19.5 'enemy-y 127.5
          'enemy-exp-x 19.5 'enemy-exp-y 103.5))
  (step-opponent-world-model! model start)
  (define (natural)
    (findf (lambda (pad) (eq? (pad-belief-entry-label pad) 'enemy-natural))
           (opponent-world-model-pads model)))
  (set-pad-belief-entry-state! (natural) state)
  (step-opponent-world-model!
   model (hash-set* start 'frame 4 'enemy-exp-x 47.5 'enemy-exp-y 131.5
                    'expansion-candidates candidates))
  (cons (pad-belief-entry-x (natural)) (pad-belief-entry-y (natural))))

(define sites '((47.5 . 131.5) (78.5 . 98.5)))
(check-equal? (natural-after 'unscouted sites) (car sites))
(check-equal? (natural-after 'unscouted (cdr sites)) '(19.5 . 103.5))
(check-equal? (natural-after 'confirmed-empty sites) '(19.5 . 103.5))
(check-equal? (natural-after 'confirmed-base sites) '(19.5 . 103.5))
