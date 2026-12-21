#lang racket/base

(require rackunit
         "../lib/perception/frame-perception.rkt"
         "../lib/tactics/recall-control.rkt"
         "../lib/fairplay/recall-stun.rkt"
         "../lib/fairplay/fairplay-types.rkt")

(define (unit tag type x radius)
  (hasheq 'id tag 'type type 'x x 'y 40.0 'hp 40.0 'radius radius))

(define fp
  (build-frame-perception
   5000
   (list (unit 1 'zealot 40.0 0.5)
         (unit 2 'high-templar 42.62 0.375)
         (unit 3 'high-templar 43.37 0.375)
         (unit 4 'probe 38.0 0.375)
         (unit 5 'archon 36.5 1.0)
         (unit 6 'mothership 45.0 1.0)
         (unit 7 'disruptor-phased 40.5 0.5)
         (unit 8 'zealot 47.1 0.5))
   (list (unit 20 'nexus 41.0 2.75))
   (list (unit 21 'zergling 39.0 0.375)) '() #:race 'Protoss))

(define (passengers ability caster)
  (define decision
    (make-nexus-recall-decision caster 40.0 40.0 'wipe-save '(1) 2 100 ability))
  (sort (recall-passengers fp decision (lambda (u) (hash-ref u 'radius))) <))

(test-case "A Nexus catches support units outside the squad and respects hull overlap"
  (check-equal? (passengers 3757 20) '(1 2 4 5)))

(test-case "Mothership Recall uses its own range and excludes the caster"
  (check-equal? (passengers 142 6) '(1 2 3 4 5)))

(test-case "Only the unclaimed Templar may cast during Recall"
  (define orders
    (for/list ([tag '(2 3)])
      (make-intent-cmd #:source 'tactics #:priority 1 #:squad-or-group-id 'support
                       #:unit-tags (list tag) #:ability-id 1036 #:target-kind 'point
                       #:target-x 48.0 #:target-y 40.0)))
  (define locks (make-hasheqv))
  (define tags (passengers 3757 20))
  (check-equal? (filter-intents-by-recall-stun orders locks 5000 #:passengers tags)
                (cdr orders))
  (check-true (hash-empty? locks))
  (for ([tag tags]) (hash-set! locks tag 5108))
  (check-equal? (filter-intents-by-recall-stun orders locks 5004) (cdr orders))
  (check-equal? (filter-intents-by-recall-stun orders locks 5108) orders))

(test-case "Release units that crossed the edge before the spell took hold"
  (define scratch (make-hasheq))
  (define locks (make-hasheqv))
  (define d (make-nexus-recall-decision 20 40.0 40.0 'wipe-save '(1 3) 4 200))
  (define (check frame)
    (confirm-recall! scratch locks frame fp (lambda (u) (hash-ref u 'radius))))
  (start-recall! scratch locks 5000 d '(1 2 3 8))
  (hash-set! locks 8 5200)
  (check 5000)
  (check-true (hash-has-key? locks 3))
  (check 5004)
  (check-equal? (sort (hash-keys locks) <) '(1 2 8))
  (check-equal? (hash-ref locks 8) 5200)
  (check-true (hash-empty? scratch))
  (start-recall! scratch locks 5300 d '(1 3))
  (check 5392)
  (check-equal? (hash-ref locks 3) 5408)
  (check-true (hash-empty? scratch)))
