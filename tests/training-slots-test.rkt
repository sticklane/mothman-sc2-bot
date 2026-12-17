#lang racket/base
(require rackunit racket/list racket/set
         "../lib/macro/macro-types.rkt"
         "../lib/macro/training-slots.rkt"
         "../lib/bot-runtime.rkt"
         "../lib/fairplay/human-attention-controller.rkt"
         (prefix-in ws: "../lib/sc2-protobuf-ws.rkt"))
(define (u id type x y)
  (hash 'id id 'type type 'x x 'y y 'build-progress 1.0 'hp 100 'max-hp 100))
(define (rax tag x n)
 (hash-set* (u tag 'barracks x 33.5) 'add-on-tag (+ tag 10) 'order-count n
            'order-ability-id (if (> n 0) 560 0)
            'orders (make-list n (hash 'ability-id 560 'progress 0.2))))
(define (orders n m [other n])
 (define rt (make-live-bot-runtime #:race 'Terran))
 (define (step f)
   (define obs
     (hash 'frame f 'race 'Terran 'enemy-race 'Protoss 'enable-opponent-world-model #t
           'base-x 37.5 'base-y 34.5 'natural-x 65.5 'natural-y 30.5
           'enemy-x 37.5 'enemy-y 144.5 'minerals m 'gas 0 'supply-used 52 'supply-cap 90
           'ally-buildings
           (list (u 1 'orbital-command 37.5 34.5) (rax 2 37.5 n) (rax 3 42.5 other)
                 (u 12 'barracks-reactor 40.0 33.0) (u 13 'barracks-reactor 45.0 33.0)
                 (u 4 'supply-depot 39.0 38.0) (u 5 'factory 33.5 38.5)
                 (u 6 'refinery 34.5 37.5) (u 7 'orbital-command 65.5 30.5))
           'ally-units (for/list ([i (in-range 44)]) (u (+ 100 i) 'scv 35.5 33.5))
           'enemy-units (list (u 501 'stalker 41.0 32.0) (u 502 'stalker 42.0 32.0))))
   (define res (step-live-bot-runtime! rt obs))
   (for/list ([cmd (in-list (ws:fairplay-step-result->sc2-raw-actions (hash-ref res 'fairplay-step-result)))]
              #:when (and (ws:sc2-raw-unit-command? cmd)
                          (= (ws:sc2-raw-unit-command-ability-id cmd) 560)))
     (list (ws:sc2-raw-unit-command-unit-tags cmd) (ws:sc2-raw-unit-command-queue? cmd))))
 (for/list ([f (in-range 13440 13448 4)]) (step f)))

;; In replay 5211043 a Marine command selecting two Reactor Barracks
;; started only one Marine. Count raw actions, including their queue bits.
(test-case "The runtime dispatches each funded Reactor slot only once"
  (define idle (orders 0 600))
  (check-equal? (length (car idle)) 4)
  (check-equal? (cadr idle) '())
  (for ([tag '(2 3)])
    (check-equal? (for/list ([c (in-list (car idle))] #:when (equal? (car c) (list tag)))
                    (cadr c))
                  '(#f #t)))
  (define partial (orders 1 600))
  (check-equal? (sort (car partial) < #:key caar) '(((2) #t) ((3) #t)))
  (check-equal? (cadr partial) '())
  (check-equal? (length (car (orders 0 600 1))) 3)
  (check-equal? (orders 2 600) '(() ()))
  (check-equal? (length (car (orders 0 50))) 1))

(test-case "A paid second slot survives a separate plan order but excludes a third"
  (define b (rax 2 37.5 0))
  (define (selector addon [taken (mutable-seteqv)])
    (make-training-selector (list b) taken (seteqv) (lambda (u) (hash-ref u 'type))
                            (lambda (_) addon) (lambda (u) (hash-ref u 'order-count))))
  (define (pick! select slot cnt [lab? #f])
    (call-with-values (lambda () (select slot cnt lab? #f)) list))
  (define select (selector '(reactor)))
  (check-equal? (pick! select 'barracks 1 #t) '(() ()))
  (check-equal? (pick! select 'barracks-reactor 1) (list (list b) '()))
  (check-equal? (pick! select 'barracks 1) (list '() (list b)))
  (check-equal? (pick! select 'barracks 1) '(() ()))
  (check-equal? (pick! (selector '(reactor) (mutable-seteqv 2)) 'barracks 2) '(() ()))
  (check-equal? (pick! (selector '(building)) 'barracks 2) '(() ()))
  (check-equal? (pick! (selector #f) 'barracks 2) (list (list b) '()))
  (check-equal? (pick! (selector '(techlab)) 'barracks 2 #t) (list (list b) '())))

(define (dispatch sym slot tags cap)
  (define ctrl
    (make-human-attention-controller
     #:profile (make-pro-fairplay-profile 'Terran #:rolling-60s-epm-cap cap)))
  (define order (macro-order 'train-batch sym (length tags) slot 'auto #f #f 'T1-core 'units))
  (define intents (macro-order->intent-cmds order tags))
  (step-human-attention-controller! ctrl #f 100 intents))

(test-case "Every normal building train pays its own event cost before wire admission"
  (for ([sym '(marine scv medivac hellion probe zealot immortal queen)]
        [slot '(barracks townhall starport factory townhall gateway robotics-facility townhall)])
    (define r (dispatch sym slot '(11 12) 2))
    (check-equal? (sort (map fairplay-unit-cmd-unit-tags (fairplay-step-result-wire-unit-commands r))
                        < #:key car) '((11) (12)) (symbol->string sym))
    (check-equal? (fairplay-telemetry-total-estimated-epm-events
                   (fairplay-step-result-telemetry r)) 2))
  (define limited (dispatch 'marine 'barracks '(11 12) 1))
  (check-equal? (length (fairplay-step-result-wire-unit-commands limited)) 1)
  (check-equal? (fairplay-telemetry-budget-deferred-count (fairplay-step-result-telemetry limited)) 1)
  (check-equal? (map fairplay-unit-cmd-unit-tags (fairplay-step-result-wire-unit-commands limited))
                '((11))))

;; Replay 5207997, loop 4569. Four Larvae selected by one Drone command
;; produced a single Egg. Each admission needs its own command.
(test-case "Training at multiple Larvae still respects the event budget"
  (for* ([sym '(drone roach zergling)] [cap '(1 2 4)])
    (define result (dispatch sym 'larva '(21 22 23 24) cap))
    (define cmds (filter ws:sc2-raw-unit-command? (ws:fairplay-step-result->sc2-raw-actions result)))
    (check-equal? (length cmds) cap)
    (check-true (andmap (lambda (c) (= 1 (length (ws:sc2-raw-unit-command-unit-tags c)))) cmds))
    (check-equal? (length (remove-duplicates (append-map ws:sc2-raw-unit-command-unit-tags cmds))) cap)))


(test-case "Limited events preserve producer preference through raw train commands"
  (for* ([sym '(drone marine)] [cap '(1 2 3)])
    (define r (dispatch sym (if (eq? sym 'drone) 'larva 'barracks) '(31 31 12 11) cap))
    (define raws (filter ws:sc2-raw-unit-command? (ws:fairplay-step-result->sc2-raw-actions r)))
    (check-equal? (map ws:sc2-raw-unit-command-unit-tags raws) (take '((31) (12) (11)) cap))))
