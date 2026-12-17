#lang racket/base

(require rackunit
         racket/list
         "../lib/plan/drone-larvae.rkt"
         (only-in "../lib/perception/frame-perception.rkt" build-frame-perception)
         (only-in "../lib/fairplay/human-attention-controller.rkt"
                  attention-controller-bind-control-group!)
         (only-in "../lib/bot-runtime.rkt"
                  make-live-bot-runtime step-live-bot-runtime! rt-attention-controller rt-l2-scratch)
         (only-in "../lib/sc2-protobuf-ws.rkt"
                  fairplay-step-result->sc2-raw-actions sc2-raw-unit-command?
                  sc2-raw-unit-command-ability-id sc2-raw-unit-command-unit-tags))

(define (unit tag type x hp)
  (hash 'id tag 'type type 'x x 'y 32.0 'hp hp 'max-hp hp 'build-progress 1.0))
(define (base tag x jobs)
  (hash-set* (unit tag 'hatchery x 1500) 'ideal-harvesters 16 'assigned-harvesters (- 16 jobs)))
(define larvae
  (list (unit 11 'larva 33.0 25) (unit 12 'larva 33.5 25)
        (unit 31 'larva 97.0 25) (unit 32 'larva 97.5 25)))
(define tags '(11 12 31 32))
(define full (base 1 32.0 0))
(define third (base 3 96.0 16))

(define (picker #:main [a full] #:third [b third] #:frame [frame 8000]
                #:enemy [enemy '()] #:extra [extra '()] #:blocked [blocked '()]
                #:until [until #hasheqv()] #:evac [evac #hasheqv()] #:nukes [nukes '()])
  (make-drone-larva-picker
   (build-frame-perception frame (append larvae extra) (list a b) enemy '())
   (lambda (lu) (if (memv (hash-ref lu 'id) blocked) 1 0))
   (lambda (lu) (hash-ref lu 'orders '()))
   (lambda (u enemy?) #t)
   #:threat-until until #:evacuations evac #:nukes nukes))

(module+ test
  (test-case "Local jobs break access ties without changing funding or reclaiming tags"
    (check-equal? ((picker) tags 2) '(31 32))
    (check-equal? ((picker #:blocked '(31 32)) tags 2) '(11 12))
    (check-equal? ((picker) '(12 32) 4) '(32 12))
    (check-equal? ((picker #:main (base 1 32.0 16)) tags 2) '(11 31))
    (check-equal? ((picker #:third (hash-set third 'build-progress 0.95)) tags 1) '(11))
    (check-equal? ((picker #:third (hash-set third 'ideal-harvesters 0)) tags 1) '(11)))

  (test-case "An observed Drone Egg and earlier funded batches each occupy one opening"
    (define (with-egg aid)
      (picker #:third (base 3 96.0 2)
              #:extra (list (hash-set (unit 51 'egg 98.0 200) 'orders (list aid)))))
    (define pick (with-egg 1342))
    (check-equal? (pick tags 1) '(31))
    (check-equal? (pick '(11 12 32) 1) '(11))
    (check-equal? ((with-egg 1342) tags 2) '(31 11))
    (check-equal? ((with-egg 1343) tags 2) '(31 32)))

  (test-case "Shared mineral pressure, evacuation and danger expiry govern local preference"
    (check-equal? ((picker #:enemy (list (unit 81 'marine 97.0 45))) tags 1) '(11))
    (check-equal? ((picker #:enemy (list (unit 81 'siege-tank-sieged 111.0 175))) tags 1) '(11))
    (check-equal? ((picker #:enemy (list (unit 81 'corruptor 97.0 200))) tags 1) '(31))
    (check-equal? ((picker #:evac (hasheqv 3 #t)) tags 1) '(11))
    (check-equal? ((picker #:nukes '((96.0 . 32.0))) tags 1) '(11))
    (check-equal? ((picker #:until (hasheqv 3 8001)) tags 1) '(11))
    (check-equal? ((picker #:until (hasheqv 3 8001) #:frame 8001) tags 1) '(31)))

  (define (wire-drones minerals bound threat-until)
    (define rt (make-live-bot-runtime #:race 'Zerg))
    (void (step-live-bot-runtime! rt (hash 'frame 4 'race 'Zerg 'base-x 32.0 'base-y 32.0)))
    (attention-controller-bind-control-group! (rt-attention-controller rt) 4 bound #:append? #f)
    (hash-set! (rt-l2-scratch rt) 'v2-th-threat-schmitt-ht (make-hasheqv (list (cons 3 threat-until))))
    (define res
      (step-live-bot-runtime!
       rt
       (hash 'frame 8000 'race 'Zerg 'enemy-race 'Protoss
             'minerals minerals 'gas 0 'supply-used 30 'supply-cap 52 'larva-count 4
             'mineral-harvesters 20 'vespene-harvesters 0
             'base-x 32.0 'base-y 32.0 'natural-x 58.0 'natural-y 32.0
             'enemy-x 160.0 'enemy-y 160.0
             'ally-buildings (list full (base 2 58.0 12) third (unit 4 'spawning-pool 35.0 1000))
             'ally-units (append (for/list ([i (in-range 20)]) (unit (+ 100 i) 'drone 30.0 40))
                                 (for/list ([i (in-range 4)]) (unit (+ 200 i) 'queen 33.0 175))
                                 larvae))))
    (define actions (fairplay-step-result->sc2-raw-actions (hash-ref res 'fairplay-step-result)))
    (define drone-tags
      (append-map sc2-raw-unit-command-unit-tags
                  (filter (lambda (cmd) (and (sc2-raw-unit-command? cmd)
                                             (= (sc2-raw-unit-command-ability-id cmd) 1342)))
                          actions)))
    drone-tags)

  (test-case "With four Larvae, fund only the requested subset at an accessible safe third"
    (check-equal? (wire-drones 95 '(1 3) 8000) '(31))
    (check-equal? (wire-drones 145 '(1 3) 8000) '(31 32))
    (check-equal? (wire-drones 400 '(1 3) 8000) '(31 32 11 12))
    (check-equal? (wire-drones 95 '(1 3) 8001) '(11))
    (check-equal? (wire-drones 95 '(1) 8000) '(11))))
