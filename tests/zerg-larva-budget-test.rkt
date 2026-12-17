#lang racket/base

(require rackunit
         (only-in "../lib/perception/frame-perception.rkt" build-frame-perception)
         (only-in "../lib/sc2-game-constants.rkt" SC2-SECONDS->FRAMES)
         "../lib/opponent-world-model.rkt"
         "../lib/macro/engine.rkt"
         "../lib/macro/resource-ledger.rkt"
         "../lib/macro/worker-and-expand-governor.rkt")

;; Replay 5207694 at 5:50. The observed army and bank are from the tracker.
;; Enemy beliefs are synthetic so we can vary the incoming threat independently.
(define (position minerals larvae #:pressure? [pressure? #t])
  (define supply (if pressure? 22 4))
  (define value (if pressure? 1450 250))
  (define belief
    (opponent-world-summary
     7840 'Protoss 2 2 2 40 0 #f #f #f #f
     2000 600 800 400 200 0 0 supply value
     0 0 supply value supply 3 #f #f #f #f #f 0 0
     (if pressure? (hasheq 'zealot 4 'stalker 3 'adept 2 'immortal 1) (hasheq 'stalker 2))
     (hasheq 'nexus 2 'warp-gate 4 'robotics-facility 1)))
  (define ready (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'extractor 2
                        'roach-warren 1 'evolution-chamber 1 'baneling-nest 1))
  (macro-step-input
   7840 'Zerg 'Protoss minerals 145 52 66 0 larvae 30 6
   ready (hash-set ready 'hydralisk-den 1)
   (hasheq 'drone 36 'queen 2 'roach 2 'zergling 4 'baneling 6)
   #f '(metabolic-boost) '(zerg-melee-weapons-1 glial-reconstitution centrifical-hooks)
   (hasheq 'worker 30 'larva larvae 'townhall-any 3)
   (hasheq) (hasheq 'hydralisk-den 8.0) #f #f belief #f
   (hasheq 'main (cons 32.0 32.0) 'natural (cons 52.0 32.0) 'third (cons 72.0 32.0))))

(define (orders input)
  (map macro-order-sym (macro-step-output-orders (step-macro-engine! (make-macro-engine-state) input))))

(test-case "An inject cannot turn an affordable defender into a Drone during a survival deficit"
  (for* ([bank '(65 100)] [larvae '(1 10)])
    (define input (position bank larvae))
    (define plan (plan-worker-and-expand! (make-macro-engine-state) (make-resource-ledger input) input #f))
    (check-true (worker-expand-plan-early-survival-deficit? plan))
    (check-true (< 0 (worker-expand-plan-zerg-worker-frac plan) 1))
    (check-not-false (ormap (lambda (u) (memq u '(ravager roach zergling baneling))) (orders input))
                     (format "~a minerals with ~a larvae" bank larvae))))

(test-case "Peaceful saturation can still use the only affordable egg"
  (check-not-false (memq 'drone (orders (position 65 10 #:pressure? #f)))))

(test-case "Unspent defense funds return to Drones when no combat order is legal"
  (define input
    (struct-copy macro-step-input (position 65 10)
                 [physical-refusals '(zergling roach ravager baneling queen)]))
  (check-not-false (memq 'drone (orders input))))

(test-case "The Drone share applies to funds remaining after an earlier Queen reservation"
  (define input (position 250 10))
  (define (first-pass reserve?)
    (define ledger (make-resource-ledger input))
    (define plan (plan-worker-and-expand! (make-macro-engine-state) ledger input #f))
    (when reserve?
      (check-not-false
       (ledger-reserve! ledger (ledger-request 'queen 'counter-comp 'T0-survival 'train
                                               150 0 2 'townhall-any 36.0 1 #f 'defense))))
    (run-worker-training! ledger input plan #:max-larva-quota 3 #:tier 'T1-core))
  (check-equal? (first-pass #f) 1)
  (check-equal? (first-pass #t) 0))

;; In 5208056 the opponent started a second Hatchery at 53s and a Warren
;; at 155s. We had 24 workers and 370 minerals at 250s. The scout history
;; is synthetic so we can test the same estimate with and without a wave.
(define (zvz-forecast-position n)
  (define (u tag sym x y [progress 1.0])
    (hasheq 'id tag 'type sym 'x x 'y y 'hp 80.0 'max-hp 80.0 'build-progress progress))
  (define model (make-opponent-world-model 'Zerg))
  (define home (list (u 1 'hatchery 38.5 146.5) (u 2 'hatchery 66.5 150.5)))
  (define (observe t us them buildings)
    (step-opponent-world-model!
     model (hasheq 'frame (SC2-SECONDS->FRAMES t) 'enemy-race 'Zerg
                   'base-x 38.5 'base-y 146.5 'natural-x 66.5 'natural-y 150.5
                   'enemy-x 37.5 'enemy-y 31.5 'enemy-natural-x 65.5 'enemy-natural-y 30.5
                   'ally-units us 'ally-buildings home 'enemy-units them 'enemy-buildings buildings)))
  (observe 160 '() (list (u 300 'queen 65.5 30.5) (u 301 'queen 37.5 31.5))
           (list (u 200 'hatchery 37.5 31.5) (u 201 'hatchery 65.5 30.5)
                 (u 202 'spawning-pool 41.5 37.5) (u 203 'roach-warren 69.5 33.5 0.13)))
  (define ours
    (for/list ([i (in-range 38)])
      (u (+ 100 i) (cond [(< i 24) 'drone] [(< i 28) 'queen] [(< i 32) 'roach] [else 'zergling]) 40.5 145.5)))
  (define wave (for/list ([i (in-range n)]) (u (+ 500 i) 'roach (+ i 70.0) 142.5)))
  (define frame (SC2-SECONDS->FRAMES 250))
  (define fp (build-frame-perception frame ours home wave '() #:race 'Zerg))
  (define ready (hasheq 'hatchery 2 'extractor 1 'spawning-pool 1 'roach-warren 1 'baneling-nest 1))
  (observe 250 ours wave '())
  (macro-step-input frame 'Zerg 'Zerg 370 177 45 60 0 10 21 3 ready (hash-set ready 'extractor 2)
                    (hasheq 'drone 24 'queen 4 'zergling 6 'overlord 6 'roach 4 'larva 10)
                    #f '(metabolic-boost) '() (hasheq 'worker 21 'larva 10 'townhall-any 2 'hatchery 2)
                    (hasheq) (hasheq) #f fp model #f
                    (hasheq 'main '(38.5 . 146.5) 'natural '(66.5 . 150.5) 'third '(30.5 . 117.5)
                            'enemy-main '(37.5 . 31.5))))

(test-case "A scouted Warren on two bases needs pressure to cancel our third"
  (define quiet (zvz-forecast-position 0))
  (define belief (opponent-world-model-last-summary (macro-step-input-owm quiet)))
  (check-true (>= (opponent-world-summary-believed-total-army-value belief) 700))
  (define saving (step-macro-engine! (make-macro-engine-state) quiet))
  (check-eq? (macro-step-output-posture saving) 'macro-expand)
  (check-not-false
   (for/or ([rv (in-list (macro-step-output-reservations saving))])
     (eq? 'hatchery (ledger-request-id (ledger-reservation-req rv)))))
  ;; Fund supply, the third Hatchery and a Drone together.
  (define (funded n)
    (step-macro-engine! (make-macro-engine-state)
                        (struct-copy macro-step-input (zvz-forecast-position n) [minerals 450])))
  (define peaceful (map macro-order-sym (macro-step-output-orders (funded 0))))
  (check-not-false (memq 'hatchery peaceful))
  (check-not-false (memq 'drone peaceful))
  (define threatened (funded 5))
  (check-eq? (macro-step-output-posture threatened) 'defend-rush)
  (define defense (map macro-order-sym (macro-step-output-orders threatened)))
  (check-false (memq 'hatchery defense))
  (check-not-false (memq 'roach defense)))
