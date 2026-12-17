#lang racket/base

(require rackunit racket/math (only-in racket/list take)
         "../lib/bot-runtime.rkt"
         "../lib/macro/engine.rkt"
         "../lib/macro/resource-ledger.rkt"
         "../lib/macro/supply-governor.rkt"
         "../lib/perception/frame-perception.rkt"
         (prefix-in fp2: "../lib/fairplay/human-attention-controller.rkt"))

;; Replay 5207905 sent supply home while a third Nexus was under construction.
;; Here the third is inside the automatic 44 tile spillover radius.
(define main '(32.5 . 32.5))
(define nat '(56.5 . 32.5))
(define third '(52.5 . 60.5))
(define (unit id type x y [progress 1.0])
  (hasheq 'id id 'type type 'x x 'y y 'hp 100.0 'max-hp 100.0
          'build-progress progress 'order-count 0 'powered? #t))
(define buildings
  (list (unit 1 'nexus 32.5 32.5) (unit 2 'nexus 56.5 32.5)
        (unit 3 'nexus 52.5 60.5 0.4)
        (unit 4 'pylon 36.0 36.0) (unit 5 'pylon 58.0 38.0)
        (unit 6 'pylon 32.0 40.0) (unit 7 'pylon 39.0 32.0)
        (unit 8 'pylon 44.0 36.0) (unit 9 'pylon 48.0 40.0)
        (unit 10 'gateway 40.5 36.5) (unit 11 'gateway 41.5 40.5)
        (unit 12 'gateway 36.5 40.5) (unit 13 'gateway 45.5 32.5)))
(define probes
  (for/list ([i (in-range 36)])
    (unit (+ 20 i) 'probe (if (< i 18) 30.5 58.5) (+ 28.0 (* 0.25 (modulo i 18))))))

(define (supply #:used [used 62] #:extra [extra '()] #:walking [walk '()] #:warps [warps 0]
                #:workers [workers probes] #:safe? [safe? #t])
  (define fp (build-frame-perception 7000 workers (append buildings extra) '() '() #:race 'Protoss))
  (define ready (hasheq 'nexus 2 'pylon 6 'gateway 4))
  (define input
    (macro-step-input
     7000 'Protoss 'Terran 500 100 used 78 0 0 36 0
     ready (hash-set ready 'nexus 3) (hasheq 'probe 36) #f '() '()
     (hasheq 'worker 36 'warp-gate warps) (hasheq) (hasheq 'nexus 43.0) #f fp #f #f
     (hasheq 'main main 'natural nat 'outer-supply-safe? (lambda (_) safe?)
             'walking-sites (hasheq 'pylon walk))))
  (define ledger (make-resource-ledger input))
  (run-supply-governor! ledger input)
  (ledger-committed-requests ledger))

(test-case "One optional supply order can power a new mineral line"
  (define (hints reqs) (map ledger-request-hint-xy reqs))
  (check-equal? (supply) '())
  (check-equal? (hints (supply #:used 70)) (list third))
  (check-equal? (hints (supply #:used 70 #:warps 4)) (list third #f))
  (for ([requests (list (supply #:used 70 #:safe? #f)
                        (supply #:used 70 #:walking (list '(50.0 . 66.0)))
                        (supply #:used 70 #:extra (list (unit 99 'pylon 51.0 65.0 0.2)))
                        (supply #:used 71))])
    (check-equal? (hints requests) '(#f)))
  (define local (cons (unit 88 'probe 54.0 60.0) probes))
  (check-equal? (hints (supply #:used 71 #:workers local)) (list third))
  (for ([used '(76 78)])
    (define urgent (supply #:used used #:workers local))
    (check-true (pair? urgent))
    (check-false (ormap ledger-request-hint-xy urgent)))
  (define offline (hash-set (unit 99 'gateway 23.5 32.5) 'powered? #f))
  (check-equal? (hints (supply #:used 70 #:extra (list offline))) '((23.5 . 32.5))))

(define (pylon-target at #:raid? [raid? #f] #:used [used 70])
  (define rt (make-live-bot-runtime #:race 'Protoss))
  (define obs
    (hasheq 'engine-mode 'v2 'race 'Protoss 'enemy-race 'Terran
            'map-width 168 'map-height 168 'minerals 100 'gas 0 'supply-used used 'supply-cap 78
            'mineral-harvesters 36 'gas-harvesters 0
            'base-x 32.5 'base-y 32.5 'natural-x 56.5 'natural-y 32.5
            'third-x 52.5 'third-y 60.5 'enemy-x 140.5 'enemy-y 140.5
            'expansion-pads (list nat third) 'ally-buildings buildings
            'mineral-patches
            (for/list ([xy (in-list (list main nat third))] [id (in-naturals 200)])
              (hasheq 'id id 'x (- (car xy) 6.0) 'y (cdr xy) 'mineral-contents 1400))
            'ally-units probes 'enemy-buildings '() 'enemy-units '()))
  (when raid?
    (step-live-bot-runtime!
     rt (hash-set* obs 'frame 7000 'minerals 0 'enemy-units (list (unit 99 'marine 54.0 65.0)))))
  ;; A Probe has reached the foundation and can place the Pylon immediately.
  (define arrived
    (hash-set obs 'ally-units (cons (unit 20 'probe 48.5 60.5) (cdr probes))))
  (for/or ([frame (in-range at (+ at 64) 4)])
    (define result (step-live-bot-runtime! rt (hash-set arrived 'frame frame)))
    (define fp-r (hash-ref result 'fairplay-step-result))
    (for/or ([c (in-list (fp2:fairplay-step-result-wire-unit-commands fp-r))]
             #:when (= (fp2:fairplay-unit-cmd-ability-id c) 881))
      (cons (fp2:fairplay-unit-cmd-target-x c) (fp2:fairplay-unit-cmd-target-y c)))))

(test-case "Supply avoids a recent raid until the expansion is safe again"
  (define (near-third? pt)
    (check-not-false pt)
    (and pt (<= (+ (sqr (- (car pt) (car third))) (sqr (- (cdr pt) (cdr third)))) (sqr 10.0))))
  (check-true (near-third? (pylon-target 7100)))
  (check-false (near-third? (pylon-target 7100 #:used 78)))
  (check-false (near-third? (pylon-target 7100 #:raid? #t)))
  (check-true (near-third? (pylon-target 9800 #:raid? #t))))


;; Replay 5207997 reached 28/28 with an Overlord egg and a third Hatchery
;; under construction. Vary the cash, egg count and expansion independently.
(define (hatch-supply pending #:used [used 28] #:cap [cap 28] #:cash [cash 115]
                      #:extra [hatches 1] #:larvae [larvae 1] #:eta [eta 44.0])
  (define ready (hasheq 'hatchery 2 'spawning-pool 1 'extractor 1))
  (macro-step-input
   3828 'Zerg 'Terran cash 132 used cap pending larvae 18 3
   ready (hash-set ready 'hatchery (+ 2 hatches))
   (hasheq 'drone 21 'queen 1 'zergling 4 'larva larvae 'overlord 2)
   #f '() '(metabolic-boost)
   (hasheq 'worker 18 'larva larvae 'townhall-any 1 'hatchery 1)
   (hasheq) (hasheq 'hatchery eta) #f #f #f #f
   (hasheq 'main '(32.5 . 32.5) 'natural '(56.5 . 32.5) 'third '(52.5 . 60.5))))

(define (supply-orders input)
  (define st (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st #t)
  (define out (step-macro-engine! st input))
  (append (map macro-order-sym (macro-step-output-orders out))
          (for/list ([r (in-list (macro-step-output-reservations out))])
            (ledger-request-id (ledger-reservation-req r)))))

(test-case "A pending Hatchery cannot consume supply from an Overlord egg"
  (define (requests pending #:cash [cash 115] #:extra [extra 1] #:cap [cap 28])
    (length (filter (lambda (s) (eq? s 'overlord))
                    (supply-orders (hatch-supply pending #:cash cash #:extra extra #:cap cap)))))
  (for ([cash '(15 115)])
    (check-equal? (requests 8 #:cash cash #:extra 0) 0)
    (check-equal? (requests 8 #:cash cash) 0)
    (check-equal? (requests 16 #:cash cash #:extra 2) 0)
    (check-equal? (requests 0 #:cash cash) 1))
  ;; Losing six more points still calls for a second Overlord.
  (check-equal? (requests 8 #:cap 22) 1))

(test-case "The first wall guard may defer forecast supply, never a real block or repower"
  (define (supply-order bank used #:pressure? [pressure? #t] #:powered? [powered? #t]
                        #:guard? [guard? #f] #:busy? [busy? #f])
    (define wall
      (list (unit 1 'nexus 32.5 32.5) (unit 2 'pylon (if powered? 61.0 38.0) 30.0)
            (hash-set (unit 3 'gateway 64.5 32.5) 'powered? powered?)
            (unit 4 'gateway 64.5 36.5 0.05)))
    (define fp (build-frame-perception 1864 (take probes 18) wall '() '() #:race 'Protoss))
    (define ready (hasheq 'nexus 1 'pylon 1 'gateway 1))
    (define input
      (macro-step-input
       1864 'Protoss 'Zerg bank 0 used 23 0 0 15 3
       ready (hash-set ready 'gateway 2) (hasheq 'probe 18 'zealot (if guard? 1 0)) #f '() '()
       (hasheq 'worker 18 'gateway (if busy? 0 1)) (hasheq) (hasheq 'gateway 44.0) #f fp #f #f
       (hasheq 'main main 'natural nat)))
    (define ledger (make-resource-ledger input))
    (run-supply-governor! ledger input #:wall-pressure? pressure?)
    (map ledger-request-id (ledger-committed-requests ledger)))
  (check-equal? (supply-order 100 21) '())
  (check-equal? (supply-order 199 21) '())
  (check-equal? (supply-order 200 21) '(pylon))
  (check-equal? (supply-order 100 22) '(pylon))
  (check-equal? (supply-order 100 21 #:powered? #f) '(pylon))
  (check-equal? (supply-order 100 21 #:guard? #t) '(pylon))
  (check-equal? (supply-order 100 21 #:busy? #t) '(pylon))
  (check-equal? (supply-order 100 21 #:pressure? #f) '(pylon)))
