#lang racket/base

(require rackunit
         "../lib/macro/engine.rkt"
         "../lib/macro/macro-types.rkt"
         "../lib/macro/resource-ledger.rkt"
         "../lib/macro/tech-dag.rkt"
         "../lib/opponent-world-model.rkt")

(define (position slots #:spires [spires 0] #:pending [pending '()])
  (define frame 26000)
  (define ready
    (hasheq 'hive 1 'hatchery 4 'extractor 8 'spawning-pool 1
            'hydralisk-den 1 'infestation-pit 1 'evolution-chamber 2
            'spire spires 'greater-spire 1))
  (define enemy
    (opponent-world-summary frame 'Protoss 4 4 4 72 0 #f #f #f #f
                            2000 600 800 400 200 0 0 64 7200 0 0 64 7200
                            64 3 #f #f #f #f #f 0 0
                            (hasheq 'tempest 12 'stalker 8) (hasheq 'fleet-beacon 1)))
  (macro-step-input
   frame 'Zerg 'Protoss 2400 1500 190 200 0 10 56 18 ready ready
   (hasheq 'drone 74 'queen 5 'corruptor 24 'hydralisk 16 'roach 13 'overlord 24 'overseer 2)
   #f '(metabolic-boost grooved-spines muscular-augments zerg-flyer-weapons-1)
   pending slots (hasheq) (hasheq) #f #f enemy #f
   (hasheq 'main '(32.0 . 32.0) 'natural '(52.0 . 32.0))))

(define (request ledger id)
  (define node (lookup-sc2-tech-node id))
  (ledger-request id 'counter-comp 'T1-core (tech-node-action-kind node)
                  (sc2-tech-node-min-cost node) (sc2-tech-node-gas-cost node) 0
                  (resolve-producer-slot-for-node ledger id)
                  (tech-node-slot-duration-sec node) 1 #f 'test))

(test-case "An idle Greater Spire continues flyer research after the Spire morph"
  ;; Live observations report the regular and upgraded queues separately.
  (define (flyer-orders slots)
    (define state (make-macro-engine-state))
    (set-macro-engine-state-bo-handoff-active?! state #t)
    (define out (step-macro-engine! state (position slots)))
    (for/list ([order (in-list (macro-step-output-orders out))]
               #:when (memq (macro-order-sym order) '(zerg-flyer-weapons-2 zerg-flyer-armor-1)))
      (macro-order-producer-slot order)))
  (check-equal? (flyer-orders (hasheq 'spire 0 'greater-spire 1)) '(greater-spire))
  (check-equal? (flyer-orders (hasheq 'spire 0)) '())
  (check-equal? (flyer-orders (hasheq 'spire 0 'greater-spire 0)) '()))

(test-case "Each idle bay funds one unique upgrade and releases its own slot"
  (define ledger
    (make-resource-ledger (position (hasheq 'spire 1 'greater-spire 1) #:spires 1)))
  (define weapons (request ledger 'zerg-flyer-weapons-2))
  (check-equal? (ledger-request-producer-slot weapons) 'greater-spire)
  (check-equal? (ledger-try-commit! ledger weapons) weapons)
  (check-false (ledger-try-commit! ledger (request ledger 'zerg-flyer-weapons-2)))
  (define armor (request ledger 'zerg-flyer-armor-1))
  (check-equal? (ledger-request-producer-slot armor) 'spire)
  (check-equal? (ledger-try-commit! ledger armor) armor)
  (check-false (ledger-try-commit! ledger (request ledger 'greater-spire)))
  (ledger-prune! ledger (lambda (req) (eq? (ledger-request-id req) 'zerg-flyer-weapons-2)))
  (check-equal? (ledger-open-slot-count ledger 'greater-spire) 1)
  (check-equal? (ledger-open-slot-count ledger 'spire) 0))

(test-case "Reserving one bay leaves the other free for a different upgrade"
  (define ledger
    (make-resource-ledger (position (hasheq 'spire 1 'greater-spire 1) #:spires 1)))
  (define weapons (request ledger 'zerg-flyer-weapons-2))
  (check-not-false (ledger-reserve! ledger weapons))
  (check-false (ledger-try-commit! ledger (request ledger 'zerg-flyer-weapons-2)))
  (define armor (request ledger 'zerg-flyer-armor-1))
  (check-equal? (ledger-request-producer-slot armor) 'spire)
  (check-equal? (ledger-try-commit! ledger armor) armor)
  (check-equal? (map ledger-reservation-req (resource-ledger-reservations ledger)) (list weapons)))

(test-case "A Greater Spire cannot fund another Greater Spire morph or two upgrades"
  (for ([slots (list (hasheq) (hasheq 'greater-spire 1) (hasheq 'spire 0 'greater-spire 1))])
    (define ledger (make-resource-ledger (position slots)))
    (check-false (ledger-try-commit! ledger (request ledger 'greater-spire)))
    (check-not-false (ledger-try-commit! ledger (request ledger 'zerg-flyer-weapons-2)))
    (check-false (ledger-try-commit! ledger (request ledger 'zerg-flyer-armor-1))))
  (define busy
    (make-resource-ledger (position (hasheq) #:pending '(zerg-flyer-weapons-2))))
  (check-false (ledger-try-commit! busy (request busy 'zerg-flyer-armor-1))))
