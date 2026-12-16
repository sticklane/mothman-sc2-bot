#lang racket/base
(require rackunit "../lib/bot-runtime.rkt"
         "../lib/plan/wall-and-block.rkt"
         "../lib/fairplay/fairplay-types.rkt")

(define mps-main
  (for/list ([i (in-range 8)])
    (hash 'id (+ 45901 i) 'type 'mineral-field 'x (+ 26.5 (* 1.0 i)) 'y 29.5 'mineral-contents 1500)))
(define main-cc (hash 'id 45001 'type 'command-center 'x 32.5 'y 32.5 'hp 1500 'max-hp 1500 'build-progress 1.0))
(define raised-dep (hash 'id 45002 'type 'supply-depot 'x 38.0 'y 35.0 'hp 400 'max-hp 400 'build-progress 1.0))
(define scvs-12
  (for/list ([i (in-range 12)])
    (hash 'id (+ 45101 i) 'type 'scv 'x (+ 30.0 (* 0.25 i)) 'y 31.0
          'hp 45 'max-hp 45 'order-ability-id 295 'order-target-id 45901)))


(define (attempt sym dist)
  (define rt (make-live-bot-runtime #:race 'Terran))
  (define orders '())
  (for ([f (in-range 400 532 4)])
    (define obs
      (hash 'frame f 'race 'Terran 'enemy-race 'Zerg
            'minerals 100 'gas 0 'supply-used 14 'supply-cap 23
            'base-x 32.5 'base-y 32.5 'natural-x 60.5 'natural-y 48.5
            'enemy-x 140.5 'enemy-y 140.5 'ally-buildings (list main-cc raised-dep)
            'ally-units scvs-12 'mineral-patches mps-main
            'enemy-units (if (< f 480)
                             (list (hash 'id 49101 'type sym 'x (+ 38.0 dist) 'y 35.0 'hp 35 'max-hp 35))
                             '())))
    (define res (step-live-bot-runtime! rt obs #:skip-sexp-roundtrip? #t))
    (for ([c (in-list (fairplay-step-result-wire-unit-commands (hash-ref res 'fairplay-step-result)))]
          #:when (and (= 556 (fairplay-unit-cmd-ability-id c)) (member 45002 (fairplay-unit-cmd-unit-tags c))))
      (set! orders (cons f orders))))
  (reverse orders))

;; Check the actual order stream, including the camera pass. A raised
;; Depot stays shut until frame 480, when the threat leaves vision.
(for ([case (in-list '((zergling 9.75) (zergling 17.5) (hellion 16.25) (marine 15.5)))])
  (test-case (format "Hold the ramp against ~a at ~a" (car case) (cadr case))
    (define orders (apply attempt case))
    (check-not-equal? orders '())
    (check-true (andmap (lambda (f) (>= f 480)) orders))))

(test-case "The gap between fast and ordinary attackers still allows safe passage"
  (check-equal? (car (attempt 'marine 16.5)) 400)
  (check-equal? (car (attempt 'zergling 18.0)) 400))

(test-case "The wall planner keeps the same margin when someone wants to cross"
  (define (opens? dx)
    (define actions
      (plan-own-wall-integrity-defense
       (hash 'frame 400 'race 'Terran 'base-x 32.5 'base-y 32.5
             'ally-buildings (list main-cc raised-dep)
             'ally-units (list (hash 'id 300 'type 'marine 'x 36.0 'y 35.0))
             'enemy-units (list (hash 'id 301 'type 'zergling 'x (+ 38.0 dx) 'y 35.0)))))
    (member '(cast-spell 45002 morph-supply-depot-lower) actions))
  (check-false (opens? 17.25))
  (check-not-false (opens? 18.0)))
