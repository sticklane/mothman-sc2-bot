#lang racket/base
(require racket/list rackunit
         "../lib/bot-runtime.rkt"
         "../lib/fairplay/fairplay-types.rkt")

;; Colossi give Marines and fighter-mode Liberators a legal shared
;; target. Stalkers require a separate ground deployment.
(define (sample mode [x 74.0] [enemy 'colossus])
  (define ab 2558)
  (define rt (make-live-bot-runtime #:race 'Terran #:skip-build-order? #t))
  (set-rt-skip-build-order?! rt #t)
  (define out '())
  (for ([f (in-range 204 288 4)])
    (define (at id type x y hp [order 0])
      (hash 'id id 'type type 'x x 'y y 'hp hp 'max-hp hp 'order-ability-id order
            'flying (not (not (memq type '(liberator liberator-ag))))
            'orders (if (> order 0) (list (hash 'ability-id order 'target-x 79.0 'target-y 88.0)) '())))
    (define (order) (case mode [(off) 0] [(active) ab] [(release) (if (< f 246) ab 0)]))
    (define obs
      (hash 'base-x 33.5 'base-y 138.5 'natural-x 31.5 'natural-y 113.5
            'enemy-x 142.5 'enemy-y 33.5 'frame f 'race 'Terran 'enemy-race 'Protoss
            'minerals 0 'gas 0 'supply-cap 200 'supply-used 28
            'ally-units
            (list* (at 101 'liberator x 90.0 180 (order))
                   (at 102 'liberator 74.0 88.0 180)
                   (for/list ([i (in-range 4)]) (at (+ 110 i) 'marine 75.0 (+ 85.0 (* i 0.5)) 45)))
            'enemy-units
            (for/list ([i (in-range 5)]) (at (+ 220 i) enemy 84.0 (+ 86.0 i) 80))))
    (define step (step-live-bot-runtime! rt obs #:skip-sexp-roundtrip? #t))
    (for ([c (in-list (fairplay-step-result-wire-unit-commands (hash-ref step 'fairplay-step-result)))])
      (set! out (cons (list f (fairplay-unit-cmd-ability-id c) (fairplay-unit-cmd-unit-tags c)) out))))
  (reverse out))

(define (movement? c) (memv (second c) '(16 23)))
(define (includes? c tag) (member tag (third c)))
(test-case "Only the Liberator setting up the zone leaves the group attack"
  (define orders (sample 'active))
  (check-true (for/or ([c orders]) (and (movement? c) (includes? c 102) (includes? c 110) #t)))
  (check-false (for/or ([c orders]) (and (movement? c) (includes? c 101)))))

(test-case "After the active order clears the same Liberator rejoins the group"
  (define orders (sample 'release))
  (define frames (for/list ([c orders] #:when (and (movement? c) (includes? c 101))) (first c)))
  (check-true (pair? frames))
  (check-true (>= (first frames) 246)))

(test-case "An aircraft away from the squad keeps its own deployment order"
  (define orders (sample 'active 56.0))
  (check-true (for/or ([c orders]) (and (movement? c) (includes? c 110) #t)))
  (check-false (for/or ([c orders]) (and (movement? c) (includes? c 101)))))

(test-case "Against Stalkers the Marines shoot while the Liberator deploys"
  (define orders (sample 'release 74.0 'stalker))
  (check-true (for/or ([c orders]) (and (= (second c) 23) (includes? c 110) #t)))
  (check-false (for/or ([c orders]) (and (movement? c) (includes? c 101))))
  (define deployments
    (for/list ([c orders] #:when (and (= (second c) 2558) (includes? c 101))) (first c)))
  (check-true (pair? deployments))
  (check-true (>= (first deployments) 246)))
