#lang racket/base

(require rackunit
         "../lib/macro/engine.rkt"
         "../lib/macro/macro-types.rkt"
         "../lib/opponent-world-model.rkt"
         "../lib/perception/frame-perception.rkt")

;; At the third base the defenders are outnumbered, even with their Queens.
;; Both the Evolution Chambers and the Larvae have work available.
(define (plan distance minerals larva [bays 2])
  (define frame 9408)
  (define (unit tag sym x y)
    (hasheq 'tag tag 'id tag 'type sym 'unit-type sym 'x x 'y y
            'hp 100.0 'max-hp 100.0 'build-progress 1.0))
  (define fp
    (build-frame-perception
     frame
     (append (for/list ([i (in-range 53)]) (unit (+ 100 i) 'drone 32.0 32.0))
             (for/list ([i (in-range 4)]) (unit (+ 200 i) 'queen 45.0 32.0))
             (for/list ([i (in-range 8)]) (unit (+ 300 i) 'roach 45.0 32.0)))
     (list (unit 401 'lair 32.0 32.0) (unit 402 'hatchery 52.0 32.0)
           (unit 403 'hatchery 72.0 32.0) (unit 404 'spawning-pool 36.0 36.0)
           (unit 405 'roach-warren 36.0 41.0))
     (for/list ([i (in-range 40)]) (unit (+ 500 i) 'marine 72.0 (+ 32.0 distance)))
     '() #:race 'Zerg #:minerals minerals #:vespene 350 #:supply-used 77 #:supply-cap 110))
  (define ready
    (hasheq 'lair 1 'hatchery 2 'spawning-pool 1 'roach-warren 1 'hydralisk-den 1
            'extractor 6 'evolution-chamber bays 'lurker-den 1))
  (define enemy
    (opponent-world-summary frame 'Terran 2 2 2 41 0 #f #f #f #f
                            2000 600 800 400 200 0 0 40 2000 0 0 40 2000
                            40 3 #f #f #f #f #f 0 0 (hasheq 'marine 40) (hasheq)))
  (define st (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st #t)
  (define input
    (macro-step-input
     frame 'Zerg 'Terran minerals 350 77 110 0 larva 41 12 ready ready
     (hasheq 'drone 53 'queen 4 'roach 8 'overlord 11 'overseer 2)
     #f '(glial-reconstitution metabolic-boost grooved-spines muscular-augments) '()
     (hasheq 'worker 41 'larva larva 'evolution-chamber bays)
     (hasheq) (hasheq) #f fp enemy #f
     (hasheq 'main '(32.0 . 32.0) 'natural '(52.0 . 32.0) 'third '(72.0 . 32.0))))
  (map macro-order-sym (macro-step-output-orders (step-macro-engine! st input))))

(define breached (plan 12 150 1))
(check-false (memq 'zerg-missile-weapons-1 breached))
(check-not-false (ormap (lambda (u) (memq u '(roach hydralisk))) breached))
(check-not-false (memq 'zerg-missile-weapons-1 (plan 23 150 1)))
(check-not-false (memq 'zerg-missile-weapons-1 (plan 12 150 0)))
(check-not-false (memq 'zerg-missile-weapons-1 (plan 12 600 1)))

;; Buying a first or second upgrade building can consume the same funds.
(for ([bays '(0 1)])
  (define orders (plan 12 100 1 bays))
  (check-false (memq 'evolution-chamber orders))
  (check-not-false (ormap (lambda (u) (memq u '(roach hydralisk))) orders)))

;; At 6:57 in #5209222, Grooved Spines started before the first Hydra.
;; Isolate the research decision with supply and detection already covered.
(define (first-unit-plan minerals #:gas [gas 267] #:larva [larva 1]
                         #:first [first 'hydralisk] #:queued? [queued? #f]
                         #:produced [produced 0] #:range? [range? #f])
  (define frame 9340)
  (define hydra? (eq? first 'hydralisk))
  (define units
    (hasheq 'drone 52 'overlord 9 'overseer 2 'queen 4 'zergling 5
            'roach (if hydra? 4 0) 'baneling 4 'ravager 1))
  (define ready
    (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'extractor 2 'evolution-chamber 2
            'roach-warren 1 'hydralisk-den 1 'baneling-nest 1))
  (define enemy
    (opponent-world-summary frame 'Zerg 3 3 3 44 0 #f #f #f #f
                            2000 600 800 400 200 0 0 26 1300 0 0 26 1300
                            26 3 #f #f #f #f #f 0 0
                            (hasheq 'roach 8 'zergling 16 'queen 3) (hasheq)))
  (define etas (hasheq 'hatchery 29 'extractor 7))
  (define input
    (macro-step-input
     frame 'Zerg 'Zerg minerals gas 82 98 8 larva 46 6 ready
     (hash-set (hash-set ready 'hatchery 3) 'extractor 4)
     units (hash-set units first produced)
     (cond [(not hydra?) '(metabolic-boost grooved-spines muscular-augments)]
           [range? '(metabolic-boost grooved-spines)]
           [else '(metabolic-boost)])
     (if hydra? '(zerg-missile-weapons-1 zerg-ground-armor-1 glial-reconstitution)
         '(zerg-missile-weapons-1 zerg-ground-armor-1))
     (hasheq 'townhall-any 0 'worker 46 'larva larva 'spawning-pool 1
             (if hydra? 'hydralisk-den 'roach-warren) 1 'baneling-nest 1)
     (hasheq) (if queued? (hash-set etas first 7) etas) #f #f enemy #f
     (hasheq 'main '(32.0 . 32.0) 'natural '(52.0 . 32.0) 'third '(72.0 . 32.0))))
  (define st (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st #t)
  (step-macro-engine! st input))

(define (orders out) (map macro-order-sym (macro-step-output-orders out)))
(define (check-unit-first result unit)
  (define research (if (eq? unit 'roach) '(glial-reconstitution tunneling-claws)
                       '(grooved-spines muscular-augments)))
  (check-not-false (memq unit (orders result)))
  (check-false (ormap (lambda (u) (memq u research)) (orders result)))
  (check-false (for/or ([res (in-list (macro-step-output-reservations result))])
                 (memq (ledger-request-id (ledger-reservation-req res)) research))))

(check-unit-first (first-unit-plan 100) 'hydralisk)
(check-unit-first (first-unit-plan 150 #:larva 4) 'hydralisk)
(check-unit-first (first-unit-plan 150 #:range? #t) 'hydralisk)
(check-unit-first (first-unit-plan 200 #:gas 100) 'hydralisk)
(check-unit-first (first-unit-plan 150 #:first 'roach) 'roach)

(define both (orders (first-unit-plan 200)))
(check-not-false (memq 'grooved-spines both))
(check-not-false (memq 'hydralisk both))
(for ([result (list (first-unit-plan 150 #:larva 0) (first-unit-plan 150 #:queued? #t)
                    (first-unit-plan 150 #:produced 4))])
  (check-not-false (memq 'grooved-spines (orders result))))
