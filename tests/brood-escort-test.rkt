#lang racket/base

(require rackunit
         racket/list
         "../lib/bot-runtime.rkt"
         "../lib/fairplay/fairplay-types.rkt")

(define (actor id sym [x 32.0] [order #f])
  (hash 'id id 'type sym 'x x 'y 32.0 'hp 200 'max-hp 200 'build-progress 1.0
        'orders (if order (list (hasheq 'ability-id order)) '())))

(define (observe rt frame parents ships [nearby '()] [ship-x 110.0])
  (define result
    (step-live-bot-runtime!
     rt (hash 'frame frame 'race 'Zerg 'enemy-race 'Protoss
              'minerals 1600 'gas 1100 'supply-used 148 'supply-cap 200
              'base-x 32.0 'base-y 32.0 'natural-x 54.0 'natural-y 32.0 'enemy-x 160.0 'enemy-y 160.0
              'ally-buildings
              (for/list ([sym '(hive hatchery hatchery hatchery spawning-pool
                                hydralisk-den greater-spire infestation-pit)] [i (in-naturals)])
                (actor (+ i 1000) sym (+ 32.0 (* 6 i))))
              'ally-units
              (append parents (list (actor 201 'egg 32.0 1353))
                      (for/list ([i (in-range 55)]) (actor (+ i 300) 'drone)))
              'enemy-units (append nearby (for/list ([i (in-range ships)]) (actor (+ 500 i) 'tempest ship-x)))
              'enemy-buildings (for/list ([i (in-range 8)]) (actor (+ 600 i) 'photon-cannon 120.0)))))
  (define commands (fairplay-step-result-wire-unit-commands (hash-ref result 'fairplay-step-result)))
  (define plan (hash-ref (hash-ref (hash-ref result 'telemetry) 'priority-summary) 'scheduled-ids))
  (define sent
    (append* (for/list ([cmd (in-list commands)]
                        #:when (= (fairplay-unit-cmd-ability-id cmd) 1372))
               (fairplay-unit-cmd-unit-tags cmd))))
  (values plan sent))

(define (flock n)
  (for/list ([i (in-range n)]) (actor (+ 10 i) 'corruptor)))

(define (protected rt frame parents ships)
  (define-values (plan sent) (observe rt frame parents ships))
  (check-false (memq 'brood-lord plan))
  (check-equal? sent '()))

(test-case "A queued Corruptor is neither a parent nor an escort"
  (protected (make-live-bot-runtime #:race 'Zerg) 22000 '() 0)
  (protected (make-live-bot-runtime #:race 'Zerg) 22000 (flock 12) 4))

(test-case "One surplus Corruptor can morph once across stale frames and the cocoon"
  (define rt (make-live-bot-runtime #:race 'Zerg))
  (define-values (plan sent) (observe rt 22000 (flock 13) 4))
  (check-not-false (memq 'brood-lord plan))
  (check-equal? (length sent) 1)
  (define tag (car sent))
  (define others (filter (lambda (u) (not (= tag (hash-ref u 'id)))) (flock 13)))
  (define (pending)
    (hash-ref (hash-ref (rt-l2-scratch rt) 'v2-inflight-morph-ttl-ht) 'brood-lord '()))
  (check-equal? (map car (pending)) sent)
  (protected rt 22004 (flock 13) 4)
  (protected rt 22008 (cons (actor tag 'corruptor 32.0 1372) others) 4)
  (protected rt 22012 (cons (actor tag 'brood-lord-cocoon) others) 4)
  (check-equal? (pending) '()))

(test-case "An already ordered parent cannot be selected again"
  (define rt (make-live-bot-runtime #:race 'Zerg))
  (define active (actor 90 'corruptor 32.0 1372))
  (define-values (plan sent) (observe rt 22000 (cons active (flock 1)) 0))
  (check-equal? sent '(10))
  (protected rt 22004 (list active) 0))

(test-case "A lost confirmation eventually releases the parent"
  (define rt (make-live-bot-runtime #:race 'Zerg))
  (define-values (_plan sent) (observe rt 22000 (flock 1) 0))
  (check-equal? sent '(10))
  (protected rt 22004 (flock 1) 0)
  (define-values (retry _wire) (observe rt 22036 (flock 1) 0))
  (check-not-false (memq 'brood-lord retry)))

(test-case "Fund a Brood Lord only when an available parent can survive the morph"
  (define rt (make-live-bot-runtime #:race 'Zerg))
  (define parents (flock 2))
  (define-values (blocked first-sent)
    (observe rt 22000 parents 0 (list (actor 800 'marine 38.0))))
  (check-false (memq 'brood-lord blocked))
  (check-equal? first-sent '())
  (define-values (plan sent)
    (observe rt 22004 parents 0 (list (actor 801 'siege-tank-sieged 38.0)
                                     (actor 802 'medivac 38.0))))
  (check-not-false (memq 'brood-lord plan))
  (check-true (pair? sent)))

(test-case "Exposed Corruptors still count toward the escort floor"
  (define rt (make-live-bot-runtime #:race 'Zerg))
  (define forward (for/list ([id (in-range 10 22)]) (actor id 'corruptor 39.0)))
  (define-values (plan sent)
    (observe rt 22000 (cons (actor 99 'corruptor) forward) 4 '() 50.0))
  (check-not-false (memq 'brood-lord plan))
  (check-equal? sent '(99)))
