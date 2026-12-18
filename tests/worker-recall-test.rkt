#lang racket/base
(require racket/list rackunit
         "../lib/bot-runtime.rkt"
         "../lib/fairplay/fairplay-types.rkt")

;; Put the receiving Nexus on the far side of the attack. Reverse the
;; attack direction to give the workers a direct walking route.
(define (raid #:foe-x [foe-x 43.0] #:energy [energy 55] #:load [load 0]
              #:count [n 12] #:raid-size [size 5] #:unsafe? [unsafe? #f]
              #:progress [progress 1.0] #:patch? [patch? #t] #:cooldown [last #f])
  (define rt (make-live-bot-runtime #:race 'Protoss))
  (define scratch (rt-l2-scratch rt))
  (define (unit id type x y)
    (hash 'id id 'type type 'x x 'y y 'hp 40 'max-hp 40 'build-progress 1.0))
  (define receiver
    (hash-set* (unit 200 'nexus 90.0 40.0) 'energy energy 'build-progress progress
               'assigned-harvesters load 'ideal-harvesters 16))
  (define probes
    (for/list ([i (in-range n)])
      (hash-set* (unit (+ 100 i) 'probe (+ 34.5 (modulo i 3)) (+ 38.5 (quotient i 3)))
                 'order-ability-id 298 'order-target-id 801)))
  (define attack
    (append (if unsafe? (list (unit 399 'stalker 90.0 52.0)) '())
            (for/list ([i (in-range size)]) (unit (+ 300 i) 'stalker foe-x (+ 38.0 i)))))
  (define obs
    (hash 'race 'Protoss 'enemy-race 'Protoss
          'base-x 90.0 'base-y 40.0 'natural-x 40.0 'natural-y 40.0
          'enemy-x 140.0 'enemy-y 140.0 'minerals 5 'gas 0 'supply-used n 'supply-cap 40
          'ally-buildings (list receiver (unit 201 'nexus 40.0 40.0))
          'mineral-patches
          (for/list ([x (in-list (if patch? '(34.0 96.0) '(34.0)))] [tag (in-naturals 801)])
            (hash 'id tag 'type 'mineral-field 'x x 'y 40.0 'mineral-contents 1500))))
  (define (step f ws es)
    (define res (step-live-bot-runtime! rt (hash-set* obs 'frame f 'ally-units ws 'enemy-units es)
                                        #:skip-sexp-roundtrip? #t))
    (fairplay-step-result-wire-unit-commands (hash-ref res 'fairplay-step-result)))
  (for ([f (in-range 10980 11000 4)]) (step f probes '()))
  (when last (hash-set! scratch 'v2-last-nexus-recall-loop last))
  (define calls '())
  (define mining? #f)
  (for ([f (in-range 11000 11220 4)])
    (define landing? (and (pair? calls) (>= (- f (car calls)) 76)))
    (define workers
      (if landing?
          (for/list ([p probes]) (hash-set* p 'x 93.0 'order-ability-id 0 'order-target-id 0))
          probes))
    (define cmds (step f workers attack))
    (define cast (findf (lambda (c) (= (fairplay-unit-cmd-ability-id c) 3757)) cmds))
    (when (and landing? (for/or ([c cmds])
                          (and (= (fairplay-unit-cmd-ability-id c) 3666)
                               (equal? (fairplay-unit-cmd-target-unit-tag c) 802))))
      (set! mining? #t))
    (when cast
      (set! calls (cons f calls))
      (check-equal? (fairplay-unit-cmd-unit-tags cast) '(200))
      (check-= (fairplay-unit-cmd-target-x cast) 35.5 1.1)
      (check-equal? (hash-count (hash-ref scratch 'v2-active-recall-stun-until-by-tag)) n))
    (check-equal? (hash-ref scratch 'v2-last-nexus-recall-loop #f) (if (pair? calls) (car calls) last))
    (when (and (pair? calls) (< (- f (car calls)) 108))
      (check-false (for*/or ([c cmds] [tag (fairplay-unit-cmd-unit-tags c)]) (<= 100 tag 111)))))
  (when (pair? calls)
    (check-true mining?)
    (check-equal? (hash-count (hash-ref scratch 'v2-raid-evac-worker-ht)) 0)
    (check-equal? (hash-count (hash-ref scratch 'v2-active-recall-stun-until-by-tag)) 0))
  (length calls))

(test-case "Bind a remote caster, recall once and hand off landed workers"
  (check-equal? (raid) 1))
(test-case "Keep Recall for blocked, dense evacuations"
  (check-equal? (raid #:foe-x 28.0) 0)
  (check-equal? (raid #:count 9) 0)
  (check-equal? (raid #:raid-size 1) 0)
  (check-equal? (raid #:cooldown 10900) 0))
(test-case "Only land beside a working, safe and ready Nexus"
  (check-equal? (raid #:energy 49) 0)
  (check-equal? (raid #:load 16) 0)
  (check-equal? (raid #:unsafe? #t) 0)
  (check-equal? (raid #:progress 0.98) 0)
  (check-equal? (raid #:patch? #f) 0))

(test-case "A pending cast reserves only passengers and never commits its own stun"
  (define move
    (make-intent-cmd #:source 'macro-scout #:priority 0 #:squad-or-group-id 'evac
                     #:unit-tags '(1 2 3) #:ability-id 16 #:target-kind 'point
                     #:target-x 50.0 #:target-y 55.0))
  (define pending (nexus-recall-decision 10 42.0 40.0 'worker-rescue '(1 2) 2 100))
  (define locks (make-hasheqv))
  (define batch (filter-intents-by-recall-stun (list move) locks 5000 #:passengers (nexus-recall-decision-captured-tags pending)))
  (check-equal? (map intent-cmd-unit-tags batch) '((3)))
  (check-true (hash-empty? locks))
  (check-equal? (filter-intents-by-recall-stun (list move) locks 5004) (list move)))
