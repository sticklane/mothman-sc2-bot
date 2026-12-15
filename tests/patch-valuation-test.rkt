#lang racket/base

(require rackunit
         (only-in "../lib/sc2-protobuf-ws.rkt"
                  sc2-data sc2-unit-data-entry
                  register-sc2-response-data! reset-sc2-live-response-data!)
         "../lib/sc2-game-constants.rkt"
         "../lib/sc2-tech-graph.rkt"
         (only-in "../lib/tactics/combat-sim.rkt" lookup-sim-unit-profile sim-unit-profile-value)
         "../lib/opponent-world-model.rkt")

;; Prices are fixture inputs. The transition graph should follow the client
;; even if a previous match used different prices in this process.
(define (price! type minerals gas supply)
  (register-sc2-live-unit-data! type minerals gas supply 0 0 #f 0.0 0.0 0.0 0.0 #f #f))

(define (cost sym [worker? #f])
  (define-values (m g _total _weighted) (sc2-entity-cumulative-cost sym worker?))
  (list m g))

(define (observed-queen)
  (opponent-world-summary-known-army-value
   (step-opponent-world-model!
    (make-opponent-world-model 'Zerg)
    (hash 'frame 4000 'enemy-race 'Zerg 'our-race 'Terran
          'enemy-units (list (hash 'id 101 'type 'queen 'x 60.0 'y 60.0 'hp 175))))))

(define (combat-value sym)
  (sim-unit-profile-value (lookup-sim-unit-profile sym)))

(module+ test
  (test-case "Local combat counts individual units and includes consumed morph inputs"
    (check-equal? (sc2-min-cost 'zergling) 50)
    (check-equal? (combat-value 'zergling) 25.0)
    (check-equal? (combat-value 'zergling-burrowed) 25.0)
    (check-equal? (combat-value 'baneling) 75.0)
    (check-equal? (combat-value 'ravager) 200.0)
    (check-equal? (combat-value 'brood-lord) 550.0)
    (check-equal? (combat-value 'marine) 50.0))

  (test-case "New client responses replace both unit and batch prices"
    (dynamic-wind
     reset-sc2-live-response-data!
     (lambda ()
       (define (entry id name minerals supply)
         (sc2-unit-data-entry id name #t 2 '() 2.8 0.0 '() minerals 0 supply
                              0.0 0 0.0 '() 0 0 #f 11.0))
       (for ([m '(160 150)] [pair '(60 50)])
         (register-sc2-response-data!
          (sc2-data '() (list (entry 126 "Queen" m 2.0)
                              (entry 105 "Zergling" pair 1.0)
                              (entry 9 "Baneling" 55 0.5)) '() '() '()))
         (check-equal? (observed-queen) m)
         (for ([sym '(zergling zergling-burrowed)])
           (check-equal? (combat-value sym) (/ pair 2.0)))
         (check-equal? (combat-value 'baneling) 55.0)
         (check-equal? (cost 'zergling-burrowed) (list (quotient pair 2) 0))
         (check-equal? (cost 'baneling) '(55 0))
         (define-values (deaths _changes _workers _fees)
           (match-sc2-state-transitions
            (list (sc2-obs-entity 10 'zergling 30.0 30.0 1.0 pair 0)) '()))
         (check-equal? (sc2-obs-entity-min-cost (car deaths)) (quotient pair 2))))
     reset-sc2-live-response-data!))

  (test-case "Belief, production and reversible modes agree after each client update"
    (dynamic-wind
     reset-sc2-live-game-data!
     (lambda ()
       (define base (observed-queen))
       (for ([m '(150 175 160)])
         (price! 'queen m 0 2)
         (finalize-sc2-live-unit-costs!)
         (check-equal? (observed-queen) m)
         (check-equal? (cost 'queen-burrowed) (list m 0))
         (check-equal? (sc2-tech-node-min-cost (lookup-sc2-tech-node 'queen)) m))
       (reset-sc2-live-game-data!)
       (check-equal? (observed-queen) base))
     reset-sc2-live-game-data!))

  (test-case "Count consumed units once, and charge a morph at its cocoon"
    (dynamic-wind
     reset-sc2-live-game-data!
     (lambda ()
       (price! 'drone 50 0 1)
       (price! 'hatchery 350 0 0)
       (price! 'lair 500 100 0)
       (price! 'zergling 25 0 0.5)
       (price! 'roach 75 25 2)
       (price! 'ravager 100 90 3)
       (price! 'stalker 110 45 2)
       (price! 'marine 45 0 1)
       (finalize-sc2-live-unit-costs!)
       (check-equal? (cost 'hatchery) '(300 0))
       (check-equal? (cost 'lair #t) '(500 100))
       (check-equal? (cost 'zergling-burrowed) '(25 0))
       (check-equal? (cost 'stalker) '(110 45))
       (check-equal? (cost 'marine) '(45 0))
       (check-equal? (cost 'ravager-cocoon) '(100 90))
       (check-equal? (cost 'ravager) '(100 90))
       (check-equal? (combat-value 'ravager) 190.0)
       (check-equal? (cost 'locust) '(0 0))
       (define-values (deaths changes _workers _fees)
         (match-sc2-state-transitions
          (list (sc2-obs-entity 10 'roach 30.0 30.0 1.0 75 25))
          (list (sc2-obs-entity 11 'ravager 30.0 30.0 1.0 0 0))))
       (check-equal? deaths '())
       (check-equal? (sc2-matched-transition-carried-min (car changes)) 100)
       (check-equal? (sc2-matched-transition-carried-gas (car changes)) 90))
     reset-sc2-live-game-data!)))
