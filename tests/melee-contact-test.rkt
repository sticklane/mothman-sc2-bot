#lang racket/base

(require rackunit
         "../lib/bot-runtime.rkt"
         "../lib/fairplay/fairplay-types.rkt"
         "../lib/tactics/combat-sim.rkt"
         "../lib/tactics/tactics-types.rkt")

;; A short melee line with two ranks of ranged support. These are
;; synthetic observations, with spacing based on a PvZ defense replay.
(define (unit tag type x y hull [shield 0])
  (hash 'id tag 'type type 'x x 'y y 'hp (+ hull shield) 'max-hp (+ hull shield)
        'hull-hp hull 'shield shield 'max-shield shield 'build-progress 1.0 'display-type 1))

(define allies
  (list (unit 100 'zealot 76.5 88.0 100 50)
        (unit 101 'zealot 76.5 87.0 100 50)
        (unit 200 'adept 75.5 88.0 70 70)
        (unit 201 'adept 75.5 87.0 70 70)
        (unit 300 'stalker 74.5 88.0 80 80)))

(define (wave n gap)
  (for/list ([i (in-range n)])
    (unit (+ 400 i) 'zergling (+ 76.5 gap (* 0.75 (quotient i 4)))
          (+ 87.0 (* 0.75 (modulo i 4))) 35)))

(test-case "closing distance does not let the entire wave hit the rear rank"
  (for ([gap '(6.0 7.5 9.0)])
    (define v (simulate-squad-engagement allies (wave 14 gap) #:enemy-race 'Zerg))
    (define larger (simulate-squad-engagement allies (wave 24 gap) #:enemy-race 'Zerg))
    (check-true (> (sim-verdict-commit-net-delta v) 0.0
                   (sim-verdict-commit-net-delta larger)) (format "gap ~a" gap))))

(define (opening-orders n base?)
  (define rt (make-live-bot-runtime #:race 'Protoss))
  (define buildings
    (if base? (list (hash-set (unit 50 'nexus 143.5 33.5 1000 1000) 'energy 0.0)) '()))
  (define obs
    (hash 'frame 24 'race 'Protoss 'enemy-race 'Zerg
          'base-x 143.5 'base-y 33.5 'enemy-x 32.5 'enemy-y 136.5
          'minerals 0 'gas 0 'supply-used 10 'supply-cap 24
          'ally-buildings buildings 'ally-units allies
          'enemy-units (wave n 7.5) 'enemy-buildings '()))
  (define step (hash-ref (step-live-bot-runtime! rt obs) 'fairplay-step-result))
  (for/list ([cmd (in-list (fairplay-step-result-wire-unit-commands step))]
             #:when (memv 100 (fairplay-unit-cmd-unit-tags cmd)))
    (fairplay-unit-cmd-ability-id cmd)))

(test-case "the screen attacks on approach but can withdraw before a larger wave"
  (for ([base? '(#f #t)])
    (check-equal? (opening-orders 14 base?) '(23))
    (check-equal? (opening-orders 24 base?) '(16))))
