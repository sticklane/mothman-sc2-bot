#lang racket/base

(require rackunit
         "../lib/macro/engine.rkt"
         "../lib/macro/macro-types.rkt"
         "../lib/macro/supply-governor.rkt"
         "../lib/perception/frame-perception.rkt"
         "../lib/opponent-world-model.rkt"
         (only-in "../lib/sc2-game-constants.rkt" SC2-SECONDS->FRAMES))

;; Reconstruct the two supply decisions in a hatch-first defense. No enemy
;; structure is visible. The scout has seen only the incoming Zerglings.
(define (unit tag kind x y [progress 1.0])
  (hasheq 'id tag 'type kind 'x x 'y y 'hp 40.0 'max-hp 40.0
          'build-progress progress))

(define (position seconds cash larva #:lings [n 8] #:used [used 19]
                  #:hatch [hatch 125.4] #:model [model (make-opponent-world-model 'Zerg)])
  (define frame (SC2-SECONDS->FRAMES seconds))
  (define pool 122.6)
  (define two? (and hatch (>= seconds hatch)))
  (define cap (if two? 28 22))
  (define ready (hasheq 'hatchery (if two? 2 1) 'extractor 1
                        'spawning-pool (if (>= seconds pool) 1 0)))
  (define total (hasheq 'hatchery (if hatch 2 1) 'extractor 1 'spawning-pool 1))
  (define etas
    (for/hasheq ([s '(hatchery spawning-pool)] [t (list hatch pool)]
                 #:when (and t (> t seconds)))
      (values s (- t seconds))))
  (define buildings
    (append (list (unit 1 'hatchery 42.5 46.5)
                  (unit 2 'spawning-pool 39.5 50.5
                        (- 1.0 (/ (hash-ref etas 'spawning-pool 0) 46.4)))
                  (unit 3 'extractor 35.5 49.5))
            (if hatch
                (list (unit 4 'hatchery 68.5 42.5
                            (- 1.0 (/ (hash-ref etas 'hatchery 0) 71.4))))
                '())))
  (define enemy
    (for/list ([i (in-range n)])
      (unit (+ 100 i) 'zergling (if (< seconds 116) 93.0 66.0) (+ 44.0 i))))
  (define ally (for/list ([i (in-range 19)]) (unit (+ 10 i) 'drone 40.0 44.0)))
  (define fp
    (build-frame-perception frame ally buildings enemy '() #:race 'Zerg
                            #:minerals cash #:vespene 48 #:supply-used used #:supply-cap cap))
  (define owm
    (step-opponent-world-model!
     model (hasheq 'frame frame 'enemy-race 'Zerg 'base-x 42.5 'base-y 46.5
                   'natural-x 68.5 'natural-y 42.5 'enemy-x 140.5 'enemy-y 144.5
                   'enemy-units enemy 'ally-units ally 'enemy-buildings '())))
  (macro-step-input
   frame 'Zerg 'Zerg cash 48 used cap 0 larva 16 3 ready total
   (hasheq 'drone 19 'overlord 2 'larva larva) #f '() '()
   (hasheq 'worker 16 'larva larva 'townhall-any 1 'hatchery 1)
   (hasheq) etas (hasheq) fp owm #f
   (hasheq 'main (cons 42.5 46.5) 'natural (cons 68.5 42.5) 'enemy (cons 140.5 144.5))))

(define (orders out sym)
  (for/sum ([order (in-list (macro-step-output-orders out))]
            #:when (eq? sym (macro-order-sym order)))
    (macro-order-count order)))

(module+ test
  (define st (make-macro-engine-state))
  (define model (make-opponent-world-model 'Zerg))
  (for ([sec '(89.5 99 110 120)] [bank '(35 155 270 410)] [larva '(0 1 2 3)])
    (define out (step-macro-engine! st (position sec bank larva #:model model)))
    (check-eq? (macro-step-output-posture out) 'defend-rush)
    (check-equal? (orders out 'overlord) 0)
    (check-equal? (macro-step-output-reservations out) '()))
  (define wave (step-macro-engine! st (position 122.7 440 3 #:model model)))
  (check-equal? (orders wave 'zergling) 3)
  (define natural (step-macro-engine! st (position 125.6 290 1 #:used 22 #:model model)))
  (check-equal? (orders natural 'zergling) 1)
  (check-equal? (orders natural 'queen) 1)
  (for ([input (list (position 99 155 1 #:lings 0)
                     (position 99 155 1 #:used 20)
                     (position 99 155 1 #:used 22)
                     (position 99 155 1 #:hatch #f)
                     (position 99 155 1 #:hatch 145))])
    (check-equal? (orders (step-macro-engine! (make-macro-engine-state) input) 'overlord) 1))
  (define start (position 99 155 1))
  (check-false (natural-covers-pool-defense? start #f))
  (check-false (natural-covers-pool-defense?
                (struct-copy macro-step-input start [in-progress-etas-sec (hasheq)]) #t))
  (check-false (natural-covers-pool-defense?
                (struct-copy macro-step-input start [enemy-race 'Terran]) #t))
  (for ([defender '(zergling queen)])
    (check-false (natural-covers-pool-defense?
                  (struct-copy macro-step-input (position 128 155 1)
                               [unit-counts (hasheq defender 1)]) #t))))
