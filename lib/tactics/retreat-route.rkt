#lang racket/base

(require racket/math
         "../perception/frame-perception.rkt"
         "../sc2-game-constants.rkt")

(provide retreat-waypoint swarm-kite-waypoint)

;; Try the least deviation from the existing retreat direction first. A
;; head-on obstruction needs a lateral step, sometimes a little farther
;; back to clear the leading edge after the minimap click is rounded.
(define (side-turns limit)
  (for*/list ([i (in-range 1 limit)] [sign '(1 -1)])
    (define angle (* sign i (/ pi 8))) ; geometry: 16 compass directions
    (cons (cos angle) (sin angle))))

(define turns (side-turns 7))
(define kite-turns (append (list (cons 1.0 0.0)) (side-turns 8) (list (cons -1.0 0.0))))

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

(struct pursuer (x y contact2))

;; A single pursuer behind a moving group can be closer to its center than
;; the entire front rank. Score the first half of the step as well as the
;; destination, since the next volley can interrupt the move.
(define (swarm-kite-waypoint entries x y tx ty stride radius)
  (define threats
    (for/list ([e (in-list entries)]
               #:when (and (visible? e) (ground-threat? e)
                           (<= (+ (sqr (- (fp-entry-x e) x)) (sqr (- (fp-entry-y e) y)))
                               (sqr (+ stride 4.0))))) ; physics: step plus melee closing radius
      (pursuer (- (fp-entry-x e) x) (- (fp-entry-y e) y)
               (sqr (+ radius (unit-collision-radius (fp-entry-sym e)))))))
  (define dx (- tx x))
  (define dy (- ty y))
  (define d (sqrt (+ (sqr dx) (sqr dy))))
  (and
   (>= (length threats) 3) ; governor-param: retain ordinary dueling against one or two units
   ;; Preserve a full step that already opens distance from every pursuer.
   (or (< d (- stride 1e-9))
       (for/or ([p (in-list threats)])
         (positive? (+ (* dx (pursuer-x p)) (* dy (pursuer-y p))))))
   (let ([ux (if (zero? d) 1.0 (/ dx d))]
         [uy (if (zero? d) 0.0 (/ dy d))])
     ;; Do not gain room on one side by giving up the existing separation
     ;; from the nearest pursuer on the other side.
     (define (clearance f)
       (for/fold ([d2 +inf.0]) ([p (in-list threats)])
         (min d2 (+ (sqr (- (pursuer-x p) (* dx f)))
                    (sqr (- (pursuer-y p) (* dy f)))))))
     (define halfway (clearance 0.5))
     (define endpoint (clearance 1.0))
     (for/fold ([best #f] [cost +inf.0] #:result best) ([turn (in-list kite-turns)])
       (define vx (* stride (- (* ux (car turn)) (* uy (cdr turn)))))
       (define vy (* stride (+ (* uy (car turn)) (* ux (cdr turn)))))
       (define risk
         ;; Sum squared contact radius over squared distance. A closer or
         ;; larger pursuer carries more weight. Stop on a blocked direction.
         (for/fold ([total 0.0]) ([p (in-list threats)] #:break (>= total cost))
           (define dx (pursuer-x p))
           (define dy (pursuer-y p))
           (define r2 (pursuer-contact2 p))
           (define (dist2 f) (+ (sqr (- dx (* f vx))) (sqr (- dy (* f vy)))))
           (define near (max 0.0 (min 1.0 (/ (+ (* dx vx) (* dy vy)) (sqr stride)))))
           ;; Do not cross a pursuer to get to an apparently open endpoint.
           (define mid (dist2 0.5))
           (define end (dist2 1.0))
           (if (or (< (dist2 near) (min r2 (dist2 0.0)))
                   (< mid halfway) (< end endpoint))
               +inf.0
               (+ total (/ r2 (max r2 mid)) (/ r2 (max r2 end))))))
       (if (< risk (- cost 1e-9)) ; physics: break symmetric ties in turn order
           (values (cons (+ x vx) (+ y vy)) risk)
           (values best cost))))))
