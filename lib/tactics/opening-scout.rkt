#lang racket/base

(require "../perception/frame-perception.rkt"
         (only-in "../perception/worker-route.rkt" worker-closing?)
         "../sc2-game-constants.rkt")

(provide scout-return? start-scout-orbit! advance-scout-orbit!
         scout-coverage scout-surveyed? scout-orbit-blocked?)

;; Keep the cursor independent of what the worker actually saw. A stalled
;; approach advances the search but supplies no high-ground evidence.
(define (anchor! st x y frame)
  (hash-set! st 'v2-scout-anchor-x x)
  (hash-set! st 'v2-scout-anchor-y y)
  (hash-set! st 'v2-scout-anchor-frame frame))

(define (start-scout-orbit! st x y frame)
  (hash-set! st 'v2-scout-orbit-idx 0)
  (hash-set! st 'v2-scout-orbit-steps 0)
  (hash-set! st 'v2-scout-reached null)
  (anchor! st x y frame))

(define (scout-coverage st)
  (length (hash-ref st 'v2-scout-reached null)))

(define (scout-surveyed? count)
  (>= count 3)) ; pro-data: three distinct approaches reach back-of-main tech

(define (scout-orbit-blocked? st saw-main?)
  (define attempts (hash-ref st 'v2-scout-orbit-steps 0))
  (define reached (scout-coverage st))
  ;; Preserve the exit after two failed approaches inside a known main.
  ;; Outside a closed wall, try every quadrant before giving up.
  (if saw-main?
      (and (>= attempts 3) (>= (- attempts reached) 2)) ; physics: two failed legs of a four-point ring
      (and (>= attempts 4) (zero? reached)))) ; physics: one full ring without entry

(define (advance-scout-orbit! st frame x y waypoint)
  (define (near? a b radius)
    (define dx (- x a))
    (define dy (- y b))
    (<= (+ (* dx dx) (* dy dy)) (* radius radius)))
  (define radius 4.0) ; physics: perimeter waypoint arrival radius
  (define arrived? (near? (car waypoint) (cdr waypoint) radius))
  (define dx (- x (hash-ref st 'v2-scout-anchor-x x)))
  (define dy (- y (hash-ref st 'v2-scout-anchor-y y)))
  (define moved? (>= (+ (* dx dx) (* dy dy)) (* 1.75 1.75))) ; physics: worker displacement in tiles
  (define stalled? (and (not moved?)
                        (>= (- frame (hash-ref st 'v2-scout-anchor-frame frame)) 64))) ; physics: existing stuck watchdog
  (when (or arrived? moved? stalled?) (anchor! st x y frame))
  (when (or arrived? stalled?)
    (when arrived?
      ;; Terrain can redirect adjacent quadrants to the same waypoint.
      (define reached (hash-ref st 'v2-scout-reached null))
      (unless (for/or ([visit (in-list reached)])
                (or (equal? waypoint (car visit)) (near? (cadr visit) (caddr visit) radius)))
        (hash-set! st 'v2-scout-reached (cons (list waypoint x y) reached))))
    (hash-update! st 'v2-scout-orbit-idx (lambda (i) (modulo (add1 i) 4)) 0) ; physics: four quadrants
    (hash-update! st 'v2-scout-orbit-steps add1 0)))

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

(define (scout-return? fp w frame posture coverage saw-main?)
  (define health (condition w))
  (or (and (scout-surveyed? coverage) saw-main?)
      (< health 0.55) ; pro-data: ordinary scout health cutoff
      (> frame (SC2-SECONDS->FRAMES 95.0)) ; pro-data: opening scout deadline
      (memq posture '(defend-worker-rush defend-rush))
      (intercepted? fp w health)))
