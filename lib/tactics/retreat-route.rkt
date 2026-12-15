#lang racket/base

(require racket/math
         "../perception/frame-perception.rkt"
         "../sc2-game-constants.rkt")

(provide retreat-waypoint)

;; Try the least deviation from the existing retreat direction first. A
;; head-on obstruction needs a lateral step, sometimes a little farther
;; back to clear the leading edge after the minimap click is rounded.
(define turns
  (for*/list ([i (in-range 1 7)] [sign '(1 -1)])
    (define angle (* sign i (/ pi 8))) ; geometry: 16 compass directions
    (cons (cos angle) (sin angle))))

(define (visible? e)
  (and (not (fp-entry-hallucination? e))
       (eqv? (hash-ref (fp-entry-unit e) 'display-type 1) 1)))

;; The generic attack predicate assumes unknown units can shoot.
;; Require known ground damage before changing a retreat order.
(define (ground-threat? e)
  (define sym (fp-entry-sym e))
  (and (hash-has-key? SC2-UNIT-COMBAT-STATS-TABLE sym)
       (sc2-unit-can-attack-ground? sym)))

;; Only the next movement step changes. Preserve the registry's rally point
;; so a squad resumes its planned route as soon as the lane opens.
(define (retreat-waypoint fp x y tx ty stride snap)
  (define dx (- tx x))
  (define dy (- ty y))
  (define distance (sqrt (+ (sqr dx) (sqr dy))))
  (and (>= distance stride)
       (let* ([ux (/ dx distance)] [uy (/ dy distance)]
              [nearby (fp-grid-query-radius (frame-perception-enemy-all-grid fp)
                                            x y (+ stride 10.0))] ; physics: local step plus Lurker range
              [foes
               (for/list ([e (in-list nearby)]
                          #:when (and (visible? e) (not (fp-entry-air? e))
                                      (fp-entry-combat? e)
                                      (ground-threat? e)))
                 (cons (- (fp-entry-x e) x) (- (fp-entry-y e) y)))])
         (define (ahead p vx vy) (+ (* (car p) vx) (* (cdr p) vy)))
         (and
          ;; Leave artillery and static-defense standoff to the existing
          ;; siege logic. A lone scout must not turn the entire army.
          (>= (for/sum ([p (in-list foes)])
                (if (and (< 0.0 (ahead p ux uy) (+ stride 6.0)) ; physics: step plus Ravager range
                         (<= (abs (- (* (car p) uy) (* (cdr p) ux))) 6.0)) ; physics: Ravager range across the route
                    1 0))
              3) ; governor-param: group obstruction
          (not (for/or ([e (in-list nearby)])
                 (and (visible? e)
                      (or (memq (fp-entry-sym e)
                                '(tempest siege-tank-sieged lurker-burrowed lurker-mp-burrowed liberator-ag))
                          (and (fp-entry-bldg? e) (ground-threat? e))))))
          (for/or ([turn (in-list turns)])
            (define px (snap (+ x (* stride (- (* ux (car turn)) (* uy (cdr turn)))))))
            (define py (snap (+ y (* stride (+ (* uy (car turn)) (* ux (cdr turn)))))))
            (define vx (- px x))
            (define vy (- py y))
            (define len2 (+ (sqr vx) (sqr vy)))
            ;; Check the entire segment, including the off-camera grid snap.
            ;; Do not cut closer to a second group while sidestepping the first.
            (and (> len2 0.0)
                 (for/and ([p (in-list foes)])
                   (define t (min 1.0 (max 0.0 (/ (ahead p vx vy) len2))))
                   (define before (+ (sqr (car p)) (sqr (cdr p))))
                   (define closest (+ (sqr (- (car p) (* t vx))) (sqr (- (cdr p) (* t vy)))))
                   (>= closest (min before (sqr stride))))
                 (cons px py)))))))
