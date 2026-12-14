#lang racket/base

(require "frame-perception.rkt"
         "../sc2-game-constants.rkt")

(provide worker-route-exposed?)

;; A clear destination can still put a whole mineral line under fire.
;; Test the straight MOVE / mineral-walk segment against observed ground
;; weapons. This does not predict terrain detours or enemy movement.
(define worker-radius (hash-ref (sc2-unit-combat-stats 'drone) 'radius))

(define (worker-route-exposed? fp sx sy tx ty)
  (define dx (- tx sx))
  (define dy (- ty sy))
  (define len2 (+ (* dx dx) (* dy dy)))
  (and (> len2 0.0)
       (fp-grid-ormap-within
        (frame-perception-enemy-all-grid fp)
        (* 0.5 (+ sx tx)) (* 0.5 (+ sy ty))
        (+ (* 0.5 (sqrt len2)) 17.0) ; physics: long-range raid envelope including unit radii
        (lambda (entry _d2)
          (define ex (- (fp-entry-x entry) sx))
          (define ey (- (fp-entry-y entry) sy))
          (define dot (+ (* dx ex) (* dy ey)))
          (define sym (fp-entry-sym entry))
          (define u (min 1.0 (/ dot len2)))
          (define rx (- ex (* u dx)))
          (define ry (- ey (* u dy)))
          (define separation2 (+ (* rx rx) (* ry ry)))
          ;; A worker already under fire must be allowed to move away.
          (and (> dot 0.0)
               (<= separation2 (* 17.0 17.0)) ; physics: same long-range envelope as grid query
               (not (fp-entry-hallucination? entry))
               (not (fp-entry-true-worker? entry))
               (if (fp-entry-bldg? entry)
                   (let ([b (fp-entry-unit entry)])
                     (and (>= (or (hash-ref b 'build-progress #f) 1.0) SC2-BUILD-COMPLETE-PROGRESS)
                          (or (not (eq? sym 'photon-cannon)) (hash-ref b 'is-powered #t))))
                   (fp-entry-combat? entry))
               ;; Unknown structures must not inherit default Marine stats.
               (hash-has-key? SC2-UNIT-COMBAT-STATS-TABLE sym)
               (sc2-unit-can-attack-ground? sym)
               (let* ([stats (sc2-unit-combat-stats sym)]
                      [contact (+ worker-radius (hash-ref stats 'radius))]
                      [reach (+ contact (hash-ref stats 'ground-range))])
                 ;; A flier already directly overhead cannot body-block the
                 ;; exit. Allow the workers to run out from under it.
                 (and (<= separation2 (* reach reach))
                      (not (and (fp-entry-air? entry)
                                (<= (+ (* ex ex) (* ey ey)) (* contact contact))
                                (> len2 (* reach reach)))))))))))
