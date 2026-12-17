#lang racket/base
(require rackunit racket/math
         "../lib/bot-runtime.rkt"
         "../lib/fairplay/fairplay-types.rkt")
(define (unit id type x y)
  (hasheq 'id id 'type type 'x x 'y y 'build-progress 1.0 'hp 100 'max-hp 100))
(define (recover sx sy #:static? [static? #f] #:grids? [grids? #t])
  (define rt (make-live-bot-runtime #:race 'Protoss))
  (define patches
    (for/list ([i (in-range 8)])
      (hash-set* (unit (+ i 500) 'mineral-field 26.0 (+ 29.0 i))
                 'minerals 1500 'mineral-contents 1500)))
  (define probes (for/list ([i (in-range 17)])
                   (hash-set* (unit (+ i 200) 'probe 36.0 (+ 29.0 (* i 0.4)))
                              'order-ability-id 3666 'order-target-tag (+ 500 (modulo i 8)))))
  (define structures
    (list (hash-set (unit 100 'nexus 32.5 32.5) 'busy? #t)
          (hash-set (unit 101 'gateway 42.5 32.5) 'powered? #f)
          (hash-set (unit 102 'cybernetics-core 41.5 37.5) 'powered? #f)))
  (define obs
    (hasheq 'race 'Protoss 'enemy-race 'Terran 'base-x 32.5 'base-y 32.5
            'natural-x 59.5 'natural-y 32.5 'nat-x 59.5 'nat-y 32.5
            'enemy-x 132.5 'enemy-y 32.5 'map-width 160 'map-height 90
            'expansion-pads '((32.5 . 32.5) (59.5 . 32.5))
            'map-grids (and grids? (hasheq 'width 160 'height 90
                                            'pathing-ref (lambda (x y) 1) 'placement-ref (lambda (x y) 1)
                                            'height-ref (lambda (x y) 128.0)))
            'mineral-patches patches 'ally-buildings structures 'ally-units probes
            'supply-used 17 'supply-cap 15 'minerals 150 'gas 0 'mineral-harvesters 17
            'enemy-units (if (or static? (not sx)) '() (list (unit 900 'marine sx sy)))
            'enemy-buildings (if static? (list (unit 901 'bunker sx sy)) '())))
  (for*/first ([f (in-range 4800 4880 4)]
               [c (in-list (fairplay-step-result-wire-unit-commands
                            (hash-ref (step-live-bot-runtime! rt (hash-set obs 'frame f))
                                      'fairplay-step-result)))]
               #:when (= (fairplay-unit-cmd-ability-id c) 881))
    (cons (fairplay-unit-cmd-target-x c) (fairplay-unit-cmd-target-y c))))

;; The original placement restores power from the front while the back
;; of the same cluster is clear. Check the actual build order.
(for* ([grids? '(#t #f)] [static? '(#t #f)])
  (test-case (format "Restore power away from a ~a with terrain ~a"
                     (if static? 'bunker 'marine) grids?)
    (define ex (if grids? 48.5 36.0))
    (define ey (if grids? 39.5 36.0))
    (define dst (recover ex ey #:static? static? #:grids? grids?))
    (check-not-false dst)
    (define (distance x y) (sqrt (+ (sqr (- (car dst) x)) (sqr (- (cdr dst) y)))))
    (check-true (> (distance ex ey) (if static? 8.5 6.375)) (format "exposed Pylon ~a" dst))
    (check-true (<= (min (distance 42.5 32.5) (distance 41.5 37.5)) 6.45))))

(module+ test
  (require "../lib/perception/frame-perception.rkt"
           (only-in "../lib/plan/worker-saturation-policy.rkt" make-builder-selector)
           (only-in "../lib/sc2-placement.rkt" pylon-site-under-fire? home-pylon-order? recover-home-pylon))
  (define (scene units buildings)
    (build-frame-perception 4800 '() '() units buildings #:race 'Protoss))
  (test-case "Range includes the Pylon footprint and excludes inactive weapons"
    (define (danger u b) (pylon-site-under-fire? (scene u b) 40.0 40.0))
    (define gun (unit 903 'photon-cannon 48.0 40.0))
    (check-true (danger '() (list gun)))
    (check-false (danger '() (list (hash-set gun 'powered? #f))))
    (check-false (danger '() (list (hash-set gun 'build-progress 0.5))))
    (check-false (danger (list (unit 904 'viking-fighter 41.0 40.0)) '()))
    (check-false (danger (list (hash-set (unit 905 'marine 42.0 40.0) 'hallucination? #t)) '()))
    (check-true (danger (list (unit 906 'marine 46.0 40.0)) '()))
    (check-false (danger (list (unit 906 'marine 47.0 40.0)) '())))
  (test-case "Home recovery respects remote and explicit wall orders"
    (define (local? direction x) (home-pylon-order? 'pylon direction 32.5 32.5 x 35.0))
    (check-true (local? 'auto 46.0))
    (check-true (local? 'main 37.0))
    (check-false (local? 'auto 60.0))
    (check-false (local? 'natural-wall 43.0))
    (check-false (local? 'proxy 41.0)))
  (test-case "A safe foundation across a firing lane needs a reachable builder"
    (define preferred '(44.0 . 33.0))
    (define probe (unit 7 'probe 29.0 35.0))
    (define gateway (hash-set (unit 8 'gateway 38.5 30.5) 'powered? #f))
    (define (pick enemy)
      (define fp (build-frame-perception 4800 (list probe) (list gateway) enemy '() #:race 'Protoss))
      (define select (make-builder-selector fp #f 32.5 32.5 (lambda (_) #f)))
      (define (reachable? x y) (select (list probe) x y 'construction))
      (define (clear? x y)
        (and (> (+ (sqr (- x 38.5)) (sqr (- y 30.5))) (sqr 3.5))
             (> (+ (sqr (- x 32.5)) (sqr (- y 32.5))) (sqr 4.5))))
      (check-false (pylon-site-under-fire? fp (car preferred) (cdr preferred)))
      (define site
        (recover-home-pylon fp 32.5 32.5 (car preferred) (cdr preferred) #f '() '() '() clear?
                            #:reachable? reachable?))
      (check-true (clear? (car site) (cdr site)))
      (check-equal? (reachable? (car site) (cdr site)) probe)
      (check-true (<= (+ (sqr (- (car site) 38.5)) (sqr (- (cdr site) 30.5))) (sqr 6.45)))
      site)
    (check-not-equal? (pick (list (unit 9 'marine 36.0 35.0))) preferred)
    (check-equal? (pick '()) preferred))
  (test-case "A recent loss changes the site even after the raider leaves"
    (define (pick lost clear?)
      (recover-home-pylon (scene '() '()) 32.5 32.5 40.0 38.0 #f '() '() lost clear?))
    (define loss (list (vector 40.0 38.0 5000 'pylon 0)))
    (define (clear? x y) (> x 34.0))
    (check-equal? (pick '() clear?) '(40.0 . 38.0))
    (define p (pick loss clear?))
    (check-true (clear? (car p) (cdr p)))
    (check-true (> (+ (sqr (- 40.0 (car p))) (sqr (- 38.0 (cdr p)))) (sqr 2.5)))
    (check-equal? (pick loss (lambda (x y) #f)) '(40.0 . 38.0))))
