#lang racket/base

(require "../perception/frame-perception.rkt"
         (only-in "../perception/worker-route.rkt" worker-closing?)
         "../sc2-game-constants.rkt")

(provide scout-return?)

;; The wire stores total health. Synthetic frames may supply separate
;; shields or just the percentage.
(define (condition w)
  (define pct (hash-ref w 'hp-pct #f))
  (define total (fp-unit-total-hp w 45.0)) ; physics: SCV hull fallback
  (define maximum (fp-unit-max-total-hp w))
  (cond
    [(and (real? pct) (not (hash-has-key? w 'shield)) (not (hash-has-key? w 'max-shield))) pct]
    [(positive? maximum) (/ total maximum)]
    [else 1.0]))

;; Workers moving toward the scout can close its exit. A crowded
;; mineral line alone is no reason to abandon the remaining orbit.
(define (intercepted? fp w health)
  (define x (hash-ref w 'x))
  (define y (hash-ref w 'y))
  (define stalled?
    (and (< health 1.0)
         (memv (hash-ref w 'order-ability-id 0) '(0 23 3674)))) ; physics: idle or fighting instead of moving
  (define cruising?
    (and (>= health 1.0) (eqv? (hash-ref w 'order-ability-id 0) 16))) ; physics: Move
  (define-values (contact? closing)
    (for/fold ([contact? #f] [closing 0])
              ([e (in-list (fp-grid-query-radius (frame-perception-enemy-all-grid fp) x y 6.0))] ; physics: inside worker sight
               #:when (and (fp-entry-true-worker? e) (not (fp-entry-hallucination? e))
                           (eqv? (hash-ref (fp-entry-unit e) 'display-type 1) 1)))
      (define dx (- x (fp-entry-x e)))
      (define dy (- y (fp-entry-y e)))
      (define close? (<= (+ (* dx dx) (* dy dy)) 4.0)) ; physics: contact and one worker behind
      ;; A worker hauling resources across the route can look like a
      ;; pursuer. Keep counting it at contact or if the scout is in trouble.
      (define miner?
        (and cruising? (not close?)
             (or (hash-ref (fp-entry-unit e) 'carrying-minerals? #f)
                 (hash-ref (fp-entry-unit e) 'carrying-vespene? #f))))
      (values (or contact? (and stalled? close?))
              (if (and (not miner?) (worker-closing? fp e x y)) (add1 closing) closing))))
  (or contact? (>= closing 2))) ; physics: two converging workers can pinch the scout

(define (scout-return? fp w frame posture steps saw-main?)
  (define health (condition w))
  (or (and (>= steps 3) saw-main?) ; pro-data: three orbit legs reach back-of-main tech
      (< health 0.55) ; pro-data: ordinary scout health cutoff
      (> frame (SC2-SECONDS->FRAMES 95.0)) ; pro-data: opening scout deadline
      (memq posture '(defend-worker-rush defend-rush))
      (intercepted? fp w health)))
