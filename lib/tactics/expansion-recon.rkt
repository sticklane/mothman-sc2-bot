#lang racket/base

(require racket/list
         "../opponent-world-model.rkt"
         "../sc2-game-constants.rkt"
         (only-in "combat-sim.rkt" point-segment-dist-sq))

(provide recon-candidates recon-route)

;; A confirmed base can be out of sight for a long time. Stale vision
;; alone does not make its location an unexplored expansion.
(define pad-radius-sq 100.0) ; physics: OWM matches grounded town halls within 10 tiles

(define (distance-sq a b)
  (define dx (- (car a) (car b)))
  (define dy (- (cdr a) (cdr b)))
  (+ (* dx dx) (* dy dy)))

(define (near? p points limit)
  (for/or ([other (in-list points)]) (<= (distance-sq p other) limit)))

(define (recon-candidates owm frame main own occupied map-pads)
  (define stale-after (SC2-SECONDS->FRAMES 65.0)) ; pro-data: existing ring recon cycle
  (define (stale? t) (or (< t 0) (>= (- frame t) stale-after)))
  (define ring (if owm (owm-expansion-ring-pad-entries owm) '()))
  (define fresh
    (for/list ([p (in-list ring)] #:unless (stale? (vector-ref p 2)))
      (cons (vector-ref p 0) (vector-ref p 1))))
  (define choices '())
  (define (consider! x y)
    (define pt (cons (exact->inexact x) (exact->inexact y)))
    (unless (or (<= (distance-sq pt main) 196.0) ; physics: main defense perimeter, 14 tiles
                (near? pt own 256.0) ; physics: home perimeter, 16 tiles
                (near? pt occupied pad-radius-sq)
                (near? pt fresh 64.0) ; physics: observed within 8 tiles
                (near? pt choices 36.0)) ; physics: merge pad estimates within 6 tiles
      (set! choices (cons pt choices))))
  (for ([p (in-list ring)] #:when (stale? (vector-ref p 2)))
    (consider! (vector-ref p 0) (vector-ref p 1)))
  ;; Without a map ring the belief model estimates possible expansions.
  ;; Once real pads are available these estimates can lie in empty terrain.
  (when (and owm (null? ring))
    (for ([p (in-list (opponent-world-model-pads owm))]
          #:unless (eq? (pad-belief-entry-label p) 'enemy-main)
          #:when (or (eq? (pad-belief-entry-state p) 'unscouted)
                     (stale? (pad-belief-entry-last-cleared-frame p))))
      (consider! (pad-belief-entry-x p) (pad-belief-entry-y p))))
  (when (< (length choices) 2) ; pro-data: fall back to map pads for a sparse ring
    (for ([p (in-list map-pads)]
          #:when (and (pair? p) (real? (car p)) (real? (cdr p))))
      (consider! (car p) (cdr p))))
  (sort choices < #:key (lambda (p) (distance-sq p main))))

;; Screen each proposed leg, including queued moves, after defense offsets.
;; A straight line is an estimate. Terrain can change the path taken in game.
(define (recon-route start candidates occupied limit)
  (define (clear? a b)
    (for/and ([base (in-list occupied)])
      (define d (distance-sq base a))
      (and (> (distance-sq base b) pad-radius-sq)
           (>= (point-segment-dist-sq (car base) (cdr base) (car a) (cdr a) (car b) (cdr b))
               (min d pad-radius-sq)))))
  (let next ([from start] [pads candidates] [remaining limit])
    (define target
      (and (positive? remaining)
           (findf (lambda (p) (clear? from p)) pads)))
    (if target
        (cons target (next target (remq target pads) (sub1 remaining)))
        '())))
