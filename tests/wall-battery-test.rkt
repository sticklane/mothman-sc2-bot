#lang racket/base

(require rackunit racket/math
         "../lib/sc2-tech-graph.rkt"
         "../lib/perception/frame-perception.rkt"
         (only-in "../lib/sc2-placement.rkt" solve-pro-simcity-layout-placement))

(define (u id type x y)
  (hash 'id id 'type type 'x x 'y y 'hp 100 'build-progress 1.0))
(define (tile x y)
  (if (and (<= 0 x 159) (<= 0 y 89)
           (or (not (<= 67 x 70)) (<= 28 y 36))) 1 0))
(define grids
  (hash 'width 160 'height 90 'pathing-ref tile 'placement-ref tile
        'height-ref (lambda (x y) 128.0)))
(define wall
  (list (u 100 'nexus 32.5 32.5) (u 102 'pylon 64.0 34.0)
        (u 103 'gateway 69.5 35.5) (u 104 'cybernetics-core 65.5 36.5)))
(define buildings (cons (u 101 'pylon 31.0 41.0) wall))
(define (plan enemies #:losses [losses '()] #:units [units '()]
              #:buildings [bs buildings] #:dir [dir 'natural-wall])
  (define fp (build-frame-perception 3500 units bs enemies '() #:race 'Protoss))
  (define-values (x y)
    (solve-pro-simcity-layout-placement 'shield-battery 'Protoss 32.5 32.5 59.5 32.5
      #:enemy-x 132.5 #:enemy-y 32.5 #:ally-bldgs bs #:map-grids grids
      #:perception fp #:worker-deaths losses
      #:placement-dir dir #:enemy-race 'Zerg))
  (cons x y))
(define (dist a b)
  (sqrt (+ (sqr (- (car a) (car b))) (sqr (- (cdr a) (cdr b))))))

(module+ test
  (test-case "Shield Battery timing agrees with completed replay foundations"
    (check-equal? (sc2-tech-node-build-frames (lookup-sc2-tech-node 'shield-battery)) 640)
    (check-equal? (sc2-transition-edge-build-frames (lookup-sc2-transition-edge 'shield-battery)) 640))
  (define raid (list (u 501 'zergling 66.0 33.5) (u 502 'zergling 66.5 34.5)))
  (define dead (list (vector 66.0 34.0 3496)))
  (define door '(67.5 . 36.5))
  (define defender (list (u 301 'zealot (car door) (cdr door))))
  (test-case "Preserve the wall plan unless a real ground weapon can hit the site"
    (define clear (plan '()))
    (check-equal? clear '(66.0 . 34.0))
    (check-equal? (plan '() #:losses dead) clear)
    (check-equal? (plan (list (u 503 'viking-fighter 66.0 34.0))) clear)
    (check-equal? (plan (list (hash-set (car raid) 'hallucination? #t))) clear))
  (test-case "Keep a powered Battery in reach of the defended door"
    (for ([losses (list '() dead)])
      (define pt (plan raid #:losses losses #:units defender))
      (check-true (< (car pt) 65.0))
      (check-true (<= (dist pt door) 6.0))
      (check-true (<= (dist pt '(64.0 . 34.0)) 6.45))
      (check-true (> (dist pt '(66.0 . 33.5)) 2.0))))
  (test-case "A failed one-base defense falls back only if the main has power"
    (define home (plan raid #:losses dead))
    (check-true (<= (dist home '(31.0 . 41.0)) 6.45))
    (check-true (> (car (plan (cons (u 503 'zergling 30.0 35.0) raid) #:losses dead)) 50.0))
    (check-true (> (car (plan raid #:losses dead #:buildings wall)) 50.0))
    (check-true (> (car (plan raid #:losses dead #:buildings
                              (cons (u 110 'nexus 59.5 32.5) buildings))) 50.0))
    (check-true (> (car (plan raid #:losses (list (vector 30.0 32.0 3496)))) 50.0))))
