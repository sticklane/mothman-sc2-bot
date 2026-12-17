#lang racket/base
(require rackunit
         racket/math
         (only-in "../lib/sc2-placement.rkt"
                  gridless-simcity-placement? solve-pro-simcity-layout-placement))

(test-case "No terrain grid keeps ordinary supply on the open side of the mineral line"
  (for* ([sx '(-1.0 1.0)] [sy '(-1.0 1.0)] [direction '(main auto)])
    (define x (+ 84.0 (* sx 51.5)))
    (define y (+ 84.0 (* sy 51.5)))
    (define patches
      (for/list ([i (in-range 8)])
        (define lateral (- i 3.5))
        (hasheq 'id (+ 100 i) 'mineral-contents 1500
                'x (+ x (* sx (+ 4.5 lateral))) 'y (+ y (* sy (- 4.5 lateral))))))
    (define px (round (- x (* sx 8.0))))
    (define py (round (- y (* sy 3.0))))
    (check-true (gridless-simcity-placement? 'pylon direction patches))
    (define-values (tx ty)
      (solve-pro-simcity-layout-placement
       'pylon 'Protoss x y (- x (* sx 24.0)) y
       #:mineral-patches patches #:enemy-race 'Terran #:placement-dir direction
       #:enemy-x (- 168.0 x) #:enemy-y (- 168.0 y)
       #:ally-bldgs (list (hasheq 'id 1 'type 'nexus 'x x 'y y 'build-progress 1.0)
                          (hasheq 'id 2 'type 'pylon 'x px 'y py 'build-progress 1.0))))
    (check-true (> (+ (* sx (- x tx)) (* sy (- y ty))) 0.5))
    (check-true (>= (+ (sqr (- tx px)) (sqr (- ty py))) 36.0))))

(test-case "Gridless supply fallback requires mineral geometry and a home order"
  (check-false (gridless-simcity-placement? 'pylon 'main '()))
  (check-false (gridless-simcity-placement? 'pylon 'proxy (list (cons 5.0 8.0)))))

(test-case "A third Nexus preserves home supply and explicit expansion anchors"
  (define (building id type x y)
    (hasheq 'id id 'type type 'x x 'y y 'build-progress 1.0))
  (define bases
    (list (building 1 'nexus 32.0 32.0) (building 2 'nexus 60.0 48.0)
          (building 3 'nexus 92.0 48.0) (building 4 'pylon 35.0 35.0)))
  (define patches
    (list (building 5 'mineral-field 26.0 32.0) (building 6 'mineral-field 66.0 48.0)
          (building 7 'mineral-field 98.0 48.0)))
  (for ([dir '(auto natural main auto)]
        [home? '(#t #t #t #f)]
        [tx '(60.0 60.0 32.0 92.0)]
        [ty '(48.0 48.0 32.0 48.0)])
    (define-values (x y)
      (solve-pro-simcity-layout-placement
       'pylon 'Protoss (if home? 32.0 92.0) (if home? 32.0 48.0)
       (if home? 60.0 98.0) (if home? 48.0 54.0)
       #:ally-bldgs bases #:mineral-patches patches #:placement-dir dir
       #:enemy-race 'Terran #:allow-choke-wall? home?))
    (check-true (<= (+ (sqr (- tx x)) (sqr (- ty y))) (sqr 16.0))
                (format "~a near ~a,~a gave ~a,~a" dir tx ty x y))))
