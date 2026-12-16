#lang racket/base

(require racket/math
         "../perception/frame-perception.rkt"
         "../sc2-game-constants.rkt")

(provide worker-rush-clear? worker-defense-enemies other-base-contact worker-group-contact)

(define (grounded? hall)
  (and (real? (hash-ref hall 'x #f)) (real? (hash-ref hall 'y #f))
       (not (or (hash-ref hall 'flying? #f) (hash-ref hall 'flying #f)
                (hash-ref hall 'is-flying #f) (hash-ref hall 'in-transit? #f)))
       (>= (hash-ref hall 'build-progress 1.0) 0.85))) ; physics: same nearly ready threshold as the mining split

;; An attack on a worker can follow it all the way down the ramp. Stop the
;; pull when the whole wave clears the mining pocket, even if our first
;; combat unit just arrived. Protect exposed buildings and working miners.
(define (worker-rush-clear? fp rushers patches)
  (define halls (frame-perception-ally-ths fp))
  (define (near? point bx by radius)
    (define x (hash-ref point 'x #f))
    (define y (hash-ref point 'y #f))
    (and (real? x) (real? y)
         (<= (+ (sqr (- x bx)) (sqr (- y by))) (sqr radius))))
  (define (clear-of-building? e)
    (not (fp-grid-ormap-within
          (frame-perception-ally-all-grid fp)
          (hash-ref e 'x) (hash-ref e 'y)
          3.0 ; physics: building footprint plus worker melee reach
          (lambda (u _d2) (and (fp-entry-bldg? u) (not (fp-entry-air? u)))))))
  (define (clear-patch? mp)
    (not (fp-grid-ormap-within
          (frame-perception-enemy-ground-grid fp)
          (hash-ref mp 'x) (hash-ref mp 'y)
          3.0 ; physics: mineral footprint, miner and melee contact
          (lambda (u _d2) (fp-entry-true-worker? u)))))
  (and (pair? halls) (null? (cdr halls)) (grounded? (car halls))
       (>= (length rushers) 3) ; pro-data: same minimum group as early worker defense
       (let ([bx (hash-ref (car halls) 'x)] [by (hash-ref (car halls) 'y)])
         (and (for/and ([e (in-list rushers)])
                (and (not (near? e bx by 8.5)) ; physics: pre-Pool mineral pocket radius
                     (clear-of-building? e)))
              ;; A defender moving home on a gather order is still out in
              ;; the open. Test the patches, not the moving defender.
              (let ([home (filter (lambda (p) (near? p bx by SC2-BASE-RESOURCE-RADIUS))
                                  patches)])
                (and (pair? home) (andmap clear-patch? home)))))))

(define (contacts grid x y)
  (for/list ([ee (in-list (fp-grid-query-radius
                            grid x y 4.5 ; physics: 5x5 town hall footprint plus melee reach
                            #:include-bldgs? #f))]
             #:when (and (memq (fp-entry-sym ee) '(zergling zealot))
                         (not (fp-entry-hallucination? ee))
                         (eqv? (hash-ref (fp-entry-unit ee) 'display-type 1) 1)))
    ee))

(define (multiple? xs) (and (pair? xs) (pair? (cdr xs))))

;; Drones sent down the ramp before the Pool finishes can meet the
;; incoming wave alone. In replay 9f0d0acc the main group joined the
;; natural after Pool completion. Keep defending workers already there.
(define (wait-for-pool? fp x y attackers)
  (and (positive? (fp-ally-in-prog-count fp 'spawning-pool))
       (zero? (fp-ally-count fp 'spawning-pool))
       (zero? (fp-ally-count fp 'zergling))
       (andmap (lambda (e) (eq? (fp-entry-sym e) 'zergling)) attackers)
       (not (fp-grid-ormap-within
             (frame-perception-ally-ground-grid fp) x y SC2-BASE-RESOURCE-RADIUS
             (lambda (e _d2) (fp-entry-true-worker? e))
             #:include-bldgs? #f))))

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
                (not (wait-for-pool? fp x y attackers))
                (for/and ([e (in-list attackers)])
                  (not (cannon-zone? (fp-entry-x e) (fp-entry-y e))))
                (map fp-entry-unit attackers)))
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
