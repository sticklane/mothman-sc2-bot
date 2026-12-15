#lang racket/base

(require racket/math
         "../perception/frame-perception.rkt"
         "../sc2-game-constants.rkt")

(provide worker-defense-enemies other-base-contact worker-group-contact)

(define (grounded? hall)
  (and (real? (hash-ref hall 'x #f)) (real? (hash-ref hall 'y #f))
       (not (or (hash-ref hall 'flying? #f) (hash-ref hall 'flying #f)
                (hash-ref hall 'is-flying #f) (hash-ref hall 'in-transit? #f)))
       (>= (hash-ref hall 'build-progress 1.0) 0.85))) ; physics: same nearly ready threshold as the mining split

(define (contacts grid x y)
  (for/list ([ee (in-list (fp-grid-query-radius
                            grid x y 4.5 ; physics: 5x5 town hall footprint plus melee reach
                            #:include-bldgs? #f))]
             #:when (and (memq (fp-entry-sym ee) '(zergling zealot))
                         (not (fp-entry-hallucination? ee))
                         (eqv? (hash-ref (fp-entry-unit ee) 'display-type 1) 1)))
    (fp-entry-unit ee)))

(define (multiple? xs) (and (pair? xs) (pair? (cdr xs))))

;; Keep the established breach and proxy checks first. While a second base
;; finishes, a melee pack already at its footprint can warrant a pull.
(define (worker-defense-enemies fp units buildings hostile? cannon-zone?)
  (define us (filter hostile? units))
  (define bs (filter hostile? buildings))
  (define halls (frame-perception-ally-ths fp))
  (cond
    [(pair? bs) (append us bs)]
    [(or (pair? us) (not (multiple? halls))
         (null? (frame-perception-ally-completed-ths fp))) us]
    [else
     (or (for/or ([hall (in-list halls)]
                  #:when (and (grounded? hall)
                              (< (hash-ref hall 'build-progress 1.0) SC2-BUILD-COMPLETE-PROGRESS)))
           (define x (hash-ref hall 'x))
           (define y (hash-ref hall 'y))
           (define attackers (contacts (frame-perception-enemy-ground-grid fp) x y))
           (and (multiple? attackers) (not (cannon-zone? x y))
                (for/and ([e (in-list attackers)])
                  (not (cannon-zone? (hash-ref e 'x) (hash-ref e 'y))))
                attackers))
         '())]))

(define (nearest-hall halls cx cy eligible?)
  (for/fold ([best #f] [distance +inf.0] #:result best)
            ([hall (in-list halls)] #:when (grounded? hall))
    (define x (exact->inexact (hash-ref hall 'x)))
    (define y (exact->inexact (hash-ref hall 'y)))
    (define d (+ (sqr (- x cx)) (sqr (- y cy))))
    (if (and (< d distance) (eligible? x y))
        (values (cons x y) d)
        (values best distance))))

;; A pull can start outside the squad's local scan. Aim at the nearest
;; threatened hall on the minimap, keeping defenders home in a split attack.
(define (other-base-contact fp thx thy)
  (define halls (frame-perception-ally-ths fp))
  (define grid (frame-perception-enemy-ground-grid fp))
  (and (multiple? halls)
       (not (fp-grid-ormap-within
             grid thx thy 16.0 ; physics: local combat breach perimeter used by worker leases
             (lambda (ee _d2) (or (fp-entry-combat? ee) (fp-entry-true-worker? ee)))
             #:include-bldgs? #f))
       (nearest-hall halls thx thy
                     (lambda (x y) (multiple? (contacts grid x y))))))

;; The squad's home point can already be the expansion. Anchor the local
;; threat check to the workers just as we do when the camera is on them.
(define (worker-group-contact fp cx cy)
  (define halls (frame-perception-ally-ths fp))
  (define nearest
    (and (multiple? halls) (nearest-hall halls cx cy (lambda (x y) #t))))
  (and nearest (other-base-contact fp (car nearest) (cdr nearest))))
