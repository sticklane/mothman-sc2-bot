#lang racket/base

(require rackunit
         "../lib/bot-runtime.rkt"
         "../lib/fairplay/fairplay-types.rkt"
         "../lib/tactics/combat-sim.rkt"
         "../lib/tactics/squad-registry.rkt"
         "../lib/tactics/tactics-engine.rkt"
         "../lib/tactics/tactics-types.rkt")

(define (body i type x y hp)
  (hash 'id i 'type type 'x x 'y y 'hp hp 'max-hp hp 'build-progress 1.0))

(define (pack n start x dir)
  (for/list ([i (in-range n)])
    (body (+ start i) 'zergling (+ x (* dir 0.7 (modulo i 3)))
          (+ 87.0 (* 0.7 (quotient i 3))) 35)))

(define queens (list (body 200 'queen 74.5 88.0 175)
                     (body 201 'queen 74.5 89.0 175)))
(define escorts (pack 10 100 76.0 -1))
(define allies (append escorts queens))
(define attackers (pack 14 300 84.0 1))

(test-case "retreat exposes slower support even as fast escorts escape"
  (define v (simulate-squad-engagement allies attackers))
  (check-true (< (sim-verdict-retreat-net-delta v) (sim-verdict-commit-net-delta v) 0.0))
  (check-true (< (sim-verdict-trade-ratio v) 1.0))
  (check-true (> (sim-verdict-screen-parity v) 1.0))
  (check-eq? (sim-verdict-recommended-action v) 'commit)
  (check-equal? (sim-verdict-retreat-net-delta (simulate-squad-engagement escorts attackers)) 0.0))

(test-case "no credit without escorts, beyond pursuit range, or against ranged backup"
  (define distant (simulate-squad-engagement allies (pack 14 300 110.0 1)))
  (check-equal? (sim-verdict-retreat-net-delta distant) 0.0)
  (for ([v (in-list
            (list distant
                  (simulate-squad-engagement queens attackers)
                  (simulate-squad-engagement escorts attackers)
                  (simulate-squad-engagement allies (cons (body 400 'marine 85.0 89.0 45) attackers))
                  (simulate-squad-engagement allies (pack 22 300 84.0 1))))])
    (check-equal? (sim-verdict-screen-parity v) 0.0)))

(test-case "equal melee packs reach each other on the same step"
  (for ([gap (in-range 1 10)])
    (define v (simulate-squad-engagement escorts (pack 10 300 (+ 76.0 gap) 1)))
    (check-= (sim-verdict-commit-net-delta v) 0.0 1e-6)
    (check-equal? (sim-verdict-first-contact-loss-frac v) 0.0)))

;; Approximate closing positions from a 12 Pool defense drill. These are
;; observations supplied to the runtime, not an SC2 outcome simulation.
(define (approach n expected)
  (define rt (make-live-bot-runtime #:race 'Zerg))
  (define attack-issued? #f)
  (for ([f (in-range 20 49 4)])
    (define dx (max 0.0 (- 4.0 (* 0.18 (- f 20)))))
    (define obs
      (hash 'frame f 'race 'Zerg 'enemy-race 'Zerg
            'base-x 33.5 'base-y 138.5 'enemy-x 142.5 'enemy-y 33.5
            'supply-used 9 'supply-cap 20 'army-count 12 'minerals 0 'gas 0
            'ally-units (append (pack 10 100 (- 80.0 dx) -1) queens)
            'enemy-units (pack n 300 (+ 80.0 dx) 1)
            'ally-buildings '() 'enemy-buildings '()))
    (define out (step-live-bot-runtime! rt obs))
    (define reg (tactics-engine-state-registry (rt-tactics-engine-state rt)))
    (define sid (squad-registry-owner-of reg 100))
    (define sq (hash-ref (squad-registry-squads reg) sid))
    (check-eq? sid (squad-registry-owner-of reg 200))
    (check-eq? (squad-record-state sq) expected (format "frame ~a" f))
    (for ([c (in-list (fairplay-step-result-wire-unit-commands (hash-ref out 'fairplay-step-result)))])
      (when (and (= (fairplay-unit-cmd-ability-id c) 23)
                 (ormap (lambda (tag) (< tag 200)) (fairplay-unit-cmd-unit-tags c)))
        (set! attack-issued? #t))))
  (when (eq? expected 'commit) (check-true attack-issued?)))

(test-case "escorts attack through contact with support" (approach 14 'commit))
(test-case "overwhelmed escort can still retreat" (approach 22 'retreat))
