#lang racket/base

(require racket/math
         "../perception/frame-perception.rkt"
         "../sc2-game-constants.rkt")

(provide worker-rush-clear? worker-rush-guard-post (struct-out guard-post) worker-defense-enemies other-base-contact worker-group-contact)

(define (grounded? hall)
  (and (real? (hash-ref hall 'x #f)) (real? (hash-ref hall 'y #f))
       (not (or (hash-ref hall 'flying? #f) (hash-ref hall 'flying #f)
                (hash-ref hall 'is-flying #f) (hash-ref hall 'in-transit? #f)))
       (>= (hash-ref hall 'build-progress 1.0) 0.85))) ; physics: same nearly ready threshold as the mining split

;; An attack on a worker can follow it all the way down the ramp. Stop the
;; pull when the whole wave clears the mining pocket, even if our first
;; combat unit just arrived. Protect exposed buildings and working miners.
(define (worker-rush-clear? fp rushers patches)
  (clear-of-mines? fp rushers patches fp-entry-true-worker?))

(define (clear-of-mines? fp rushers patches threatens? #:engaged? [engaged? #f]
                         #:minimum [minimum 3])
  ;; Keep a committed group together until the retreat clears the
  ;; defense perimeter. Use the same entry and release distances as
  ;; the pre-Pool surround to avoid recalling on every short step.
  (define hall-radius (if engaged? 11.0 8.5)) ; physics: town hall and mining pocket
  (define contact-radius (if engaged? 4.5 3.0)) ; physics: building footprint and melee contact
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
          contact-radius
          (lambda (u _d2) (and (fp-entry-bldg? u) (not (fp-entry-air? u)))))))
  (define (clear-patch? mp)
    (not (fp-grid-ormap-within
          (frame-perception-enemy-ground-grid fp)
          (hash-ref mp 'x) (hash-ref mp 'y)
          contact-radius
          (lambda (u _d2) (threatens? u)))))
  (and (pair? halls) (null? (cdr halls)) (grounded? (car halls))
       (>= (length rushers) minimum)
       (let ([bx (hash-ref (car halls) 'x)] [by (hash-ref (car halls) 'y)])
         (and (for/and ([e (in-list rushers)])
                (and (not (near? e bx by hall-radius))
                     (clear-of-building? e)))
              ;; A defender moving home on a gather order is still out in
              ;; the open. Test the patches, not the moving defender.
              (let ([home (filter (lambda (p) (near? p bx by SC2-BASE-RESOURCE-RADIUS))
                                  patches)])
                (and (pair? home) (andmap clear-patch? home)))))))

(struct guard-post (x y clear?) #:transparent)

;; A small escort can follow a larger worker wave down the ramp just as
;; the miners return to work. Check the group outside separately so a
;; second group at the mineral line can still draw the escort back.
(define (worker-rush-guard-post fp enemies neutrals)
  (define halls (frame-perception-ally-ths fp))
  (and (pair? halls) (null? (cdr halls)) (grounded? (car halls))
       (>= (length enemies) 3) ; physics: worker group, not individual scouts
       (andmap (lambda (e) (and (fp-entry-true-worker? e)
                                (not (fp-entry-hallucination? e))
                                (eqv? (hash-ref (fp-entry-unit e) 'display-type 1) 1)))
               enemies)
       (let* ([bx (hash-ref (car halls) 'x)] [by (hash-ref (car halls) 'y)])
         (define (outside? e)
           (and (fp-entry-true-worker? e)
                (< (sqr 8.5) ; physics: outside the mining pocket
                   (+ (sqr (- bx (fp-entry-x e))) (sqr (- by (fp-entry-y e))))
                   (sqr 22.0)))) ; physics: worker defense perimeter
         (define outside
           (for/list ([e (in-list enemies)] #:when (outside? e)) (fp-entry-unit e)))
         (and (> (length outside) (length (frame-perception-ally-combat-units fp)))
              (clear-of-mines? fp outside
                               (for/list ([u (in-list neutrals)]
                                          #:when (positive? (hash-ref u 'mineral-contents 0))) u)
                               outside?)
              (fp-grid-ormap-within
               (frame-perception-ally-ground-grid fp) bx by SC2-BASE-RESOURCE-RADIUS
               (lambda (e _d2) (fp-entry-true-worker? e)) #:include-bldgs? #f)
              (guard-post bx by (= (length enemies) (length outside)))))))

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

;; A pack circling a lone base can draw nearly all workers away
;; from their patches. Keep supporting allies already in melee.
(define (lings-clear? fp enemies patches engaged?)
  (and (pair? patches) (pair? enemies)
       (for/and ([e (in-list enemies)])
         (and (eq? (hash-ref e 'type (hash-ref e 'unit-type #f)) 'zergling)
              (eqv? (hash-ref e 'display-type 1) 1)))
       (clear-of-mines? fp enemies patches
                        (lambda (e) (eq? (fp-entry-sym e) 'zergling))
                        #:engaged? engaged? #:minimum 1) ; physics: a thinning pack can leave a single Ling
       (for/and ([e (in-list enemies)])
         (not (fp-grid-ormap-within
               (frame-perception-ally-ground-grid fp) (hash-ref e 'x) (hash-ref e 'y)
               1.5 ; physics: worker melee reach between observations
               (lambda (u _d2) (or (fp-entry-true-worker? u) (fp-entry-combat? u)))
               #:include-bldgs? #f)))))

;; Keep the established breach and proxy checks first. While a second base
;; finishes, a melee pack already at its footprint can warrant a pull.
(define (worker-defense-enemies fp units buildings hostile? cannon-zone?
                                #:patches [patches '()] #:engaged? [engaged? #f])
  (define us (filter hostile? units))
  (define bs (filter hostile? buildings))
  (define halls (frame-perception-ally-ths fp))
  (cond
    [(pair? bs) (append us bs)]
    [(lings-clear? fp us patches engaged?) '()]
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
