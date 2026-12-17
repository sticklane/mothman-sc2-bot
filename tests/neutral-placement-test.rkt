#lang racket/base
(require rackunit
         "../lib/sc2-protobuf-ws.rkt"
         (only-in "../lib/sc2-placement.rkt" solve-bunker-choke-spot))

(define (neutral type x y)
  (sc2-unit 1 3 501 type 0 (sc2-point3d x y 8.0) 0.0 1.0 1.0 0 #f #t #f
            2000 2000 0 0 0 0 0 0 #f #f #f #t #f '() 0 '() 0 0 0.0 0 0 0 0 '() 0 0))

(define (observe grid units)
  (define info (sc2-game-info "Synthetic" "" '() '(64 64) '(0 0 64 64) '() grid #f grid))
  (sc2-observation->runtime-obs-hash
   (sc2-observation 120 (sc2-player-common 1 200 0 23 17 0 17 0 1 0 0)
                    units '() '() #f '() '() '() '() '() '())
   #:game-info info #:configured-race 'Terran #:defer-expansions? #t))

(define (site grids)
  (solve-bunker-choke-spot grids grids grids grids
                           '(58.5 . 15.5) '(41.5 . 24.5) '(10.5 . 44.5)))

(for* ([bpp '(1 8)] [flip? '(#t #f)] [lsb? '(#t #f)] [type '(472 473 474)])
  (test-case (format "walkable plate ~a, depth ~a, flip ~a, lsb ~a" type bpp flip? lsb?)
    (define grid (sc2-image-grid bpp 64 64 (make-bytes (* 512 bpp) (if (= bpp 1) 255 1)) flip? lsb?))
    (define original (site (hash-ref (observe grid '()) 'map-grids)))
    (check-pred pair? original)
    (define x (floor (car original)))
    (define y (ceiling (cdr original)))
    (define units (list (neutral type x y)))
    (define obs (observe grid units))
    (define grids (hash-ref obs 'map-grids))
    (check-equal? (hash-ref obs 'neutral-units) '())
    (define effective (hash-ref grids 'placement-grid))
    (for* ([i (in-range (- x 2) (+ x 2))] [j (in-range (- y 2) (+ y 2))])
      (define want (if (and (< i (add1 x)) (< j (add1 y)) (>= i (sub1 x)) (>= j (sub1 y))) 0 1))
      (check-equal? ((hash-ref grids 'placement-ref) i j) want)
      (check-equal? (sc2-grid-ref effective i j) want)
      (check-equal? ((hash-ref grids 'pathing-ref) i j) 1)
      (check-equal? (sc2-grid-ref grid i j) 1))
    (define alternate (site grids))
    (check-pred pair? alternate)
    (check-true (or (>= (abs (- (car alternate) x)) 2.5)
                    (>= (abs (- (cdr alternate) y)) 2.5)))
    (check-eq? effective (hash-ref (hash-ref (observe grid units) 'map-grids) 'placement-grid))
    (check-equal? original (site (hash-ref (observe grid '()) 'map-grids)))))
