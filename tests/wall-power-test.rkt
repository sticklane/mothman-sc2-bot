#lang racket/base
(require rackunit racket/math "../lib/sc2-placement.rkt")

(define (building type x y [progress 1.0])
  (hash 'type type 'x x 'y y 'build-progress progress))
(define original (building 'pylon 67.0 36.0))
(define gate (building 'gateway 66.5 40.5))
(define started (building 'gateway 72.5 35.5 0.1))
(define wall (list original gate started))
(define (choose buildings protect? #:where [where 'main] #:block? [block? #f])
  (define-values (x y)
    (solve-pro-simcity-layout-placement
     'pylon 'Protoss 32.5 32.5 59.5 32.5
     #:ally-bldgs (cons (building 'nexus 32.5 32.5) buildings)
     #:enemy-x 132.5 #:enemy-y 32.5 #:enemy-race 'Zerg
     #:placement-dir where #:protect-gateways? protect?
     #:map-grids (hash 'width 160 'height 90
                       'pathing-ref (lambda (x y) 1)
                       'placement-ref (lambda (x y) (if (and block? (> x 50)) 0 1))
                       'height-ref (lambda (x y) 128.0))))
  (cons x y))
(define (covers? pt b)
  (<= (+ (sqr (- (car pt) (hash-ref b 'x)))
         (sqr (- (cdr pt) (hash-ref b 'y))))
      (sqr 6.45)))

(test-case "A rush can interrupt both Gateways before the Core starts"
  (define pt (choose wall #t))
  (check-true (covers? pt gate))
  (check-true (covers? pt started))
  (check-false (covers? (choose wall #f) gate)))

(test-case "Respect existing backup power, explicit recovery and buildable terrain"
  (for ([bs (list (list original gate)
                  (cons (building 'pylon 71.0 40.0 0.2) wall)
                  (cons (building 'pylon 71.0 40.0) wall))])
    (check-equal? (choose bs #t) (choose bs #f)))
  (check-equal? (choose wall #t #:where 'in-main-safe)
                (choose wall #f #:where 'in-main-safe))
  (define fallback (choose wall #t #:block? #t))
  (check-true (< (car fallback) 50))
  (check-equal? fallback (choose wall #f #:block? #t)))

(test-case "Leave room between Pylons on both sides of the map"
  (for ([sign '(1 -1)])
    (define (site dx dy)
      (building 'gateway (+ 67.0 dx) (+ 36.0 (* sign dy))))
    (define a (site 0.5 4.5))
    (define b (site -5.5 -0.5))
    (define pt (choose (list original a b) #t))
    (check-true (covers? pt a))
    (check-true (covers? pt b))
    (check-true (>= (max (abs (- (car pt) 67.0)) (abs (- (cdr pt) 36.0))) 4.0))))
