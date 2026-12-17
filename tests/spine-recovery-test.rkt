#lang racket/base

(require rackunit racket/math
         "../lib/bot-runtime.rkt"
         "../lib/perception/frame-perception.rkt"
         (only-in "../lib/sc2-placement.rkt" recover-home-spine footprint-on-creep?)
         "../lib/fairplay/fairplay-types.rkt")

(define (unit id type x y)
  (hasheq 'id id 'type type 'x x 'y y 'build-progress 1.0 'hp 100 'max-hp 100))

(define main (unit 100 'hatchery 142.5 33.5))
(define natural (unit 101 'hatchery 144.5 58.5))
(define hatcheries (list main natural))
(define (distance h x y)
  (sqrt (+ (sqr (- x (hash-ref h 'x))) (sqr (- y (hash-ref h 'y))))))
(define (creep x y)
  (if (for/or ([h (in-list hatcheries)]) (<= (distance h x y) 10.0)) 1 0))
(define grids
  (hasheq 'width 176 'height 172 'pathing-ref (lambda (x y) 1)
          'placement-ref (lambda (x y) 1) 'height-ref (lambda (x y) 128.0)
          'creep-ref creep))
(define swarm
  (for/list ([i (in-range 10)])
    (unit (+ i 900) 'zergling (+ 137.0 (modulo i 5)) (+ 52.0 (quotient i 5)))))

(define planned '(141.0 . 65.0))
(define (choose enemies #:guards [guards '()] #:halls [halls hatcheries]
                #:site [site planned] #:grids [map grids] #:clear? [clear? (lambda (x y) #t)])
  (recover-home-spine
   (build-frame-perception 3112 guards halls enemies '() #:race 'Zerg)
   142.5 33.5 144.5 58.5 33.5 138.5 (car site) (cdr site) map '() '() clear?))

(test-case "A clear pad behind an overrun Hatchery still exposes the builder"
  (define (available? x y) (< x 142.0))
  (define chosen (choose swarm #:clear? available?))
  (check-true (available? (car chosen) (cdr chosen)))
  (check-true (<= (distance main (car chosen) (cdr chosen)) 8.0))
  (check-true (footprint-on-creep? 'spine-crawler (car chosen) (cdr chosen) creep))
  (check-equal? (choose '()) planned)
  (check-equal? (choose (list (car swarm))) planned)
  (check-equal? (choose swarm #:guards
                        (for/list ([u (in-list swarm)])
                          (hash-set u 'id (+ 100 (hash-ref u 'id)))))
                planned))

(test-case "Only replace the natural site when a safer main foundation is available"
  (check-equal? (choose swarm #:halls (list natural)) planned)
  (check-equal? (choose swarm #:clear? (lambda (x y) #f)) planned)
  (check-equal? (choose swarm #:grids
                        (hash-set grids 'creep-ref (lambda (x y) (if (< y 45) 0 (creep x y)))))
                planned)
  (check-equal? (choose (cons (unit 950 'marine 142.0 34.0) swarm)) planned)
  (for ([site '((138.0 . 37.0) (99.0 . 80.0))])
    (check-equal? (choose swarm #:site site) site)))

(test-case "The emergency Spine order stays on main creep when Lings overrun the natural"
  (define rt (make-live-bot-runtime #:race 'Zerg))
  (define drones
    (for/list ([i (in-range 17)])
      (hash-set* (unit (+ i 200) 'drone 145.0 (+ 29.0 (* i 0.4)))
                 'order-ability-id 3666 'order-target-tag (+ 500 (modulo i 8)))))
  (define patches
    (for/list ([i (in-range 8)])
      (hash-set* (unit (+ i 500) 'mineral-field 149.0 (+ 29.0 i))
                 'minerals 1500 'mineral-contents 1500)))
  (define obs
    (hasheq 'race 'Zerg 'enemy-race 'Zerg 'base-x 142.5 'base-y 33.5
            'natural-x 144.5 'natural-y 58.5 'nat-x 144.5 'nat-y 58.5
            'enemy-x 33.5 'enemy-y 138.5 'map-width 176 'map-height 172
            'expansion-pads '((142.5 . 33.5) (144.5 . 58.5))
            'map-grids grids 'mineral-patches patches
            'ally-buildings (cons (unit 102 'spawning-pool 137.5 30.5) hatcheries)
            'ally-units drones 'supply-used 17 'supply-cap 30
            'minerals 550 'gas 0 'mineral-harvesters 17
            'enemy-units swarm 'enemy-buildings '()))
  (define order
    (for*/first ([f (in-range 3112 3212 4)]
                 [c (in-list (fairplay-step-result-wire-unit-commands
                              (hash-ref (step-live-bot-runtime! rt (hash-set obs 'frame f))
                                        'fairplay-step-result)))]
                 #:when (= (fairplay-unit-cmd-ability-id c) 1166))
      (cons (fairplay-unit-cmd-target-x c) (fairplay-unit-cmd-target-y c))))
  (check-not-false order)
  (check-true (<= (distance main (car order) (cdr order)) 8.0) (format "Spine at ~a" order)))
