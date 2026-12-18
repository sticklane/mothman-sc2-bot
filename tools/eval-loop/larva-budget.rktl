;; Run with racket -f from the checkout or frozen snapshot under review.
;; Each row is one independent Layer 2 call. This synthetic position extends
;; the guarded Warren case in tests/macro-engine-test.rkt.
(for ([path '("builds/registry.rkt"
              "lib/perception/frame-perception.rkt"
              "lib/opponent-world-model.rkt"
              "lib/macro/engine.rkt")])
  (namespace-require (path->complete-path path)))

(define opening?
  (match (vector->list (current-command-line-arguments))
    ['() #f]
    ['("--opening") #t]
    [_ (error 'larva-budget "usage: racket -f larva-budget.rktl -- [--opening]")]))

(define f 5112)
(define playbook (lookup-playbook-by-id 'ZvT-16-HATCH-MACRO))
(define ready (hasheq 'hatchery 2 'spawning-pool 1 'extractor 1 'spine-crawler 1))
(define anchors (hasheq 'main '(32.0 . 32.0) 'natural '(52.0 . 32.0)
                        'wall '(44.0 . 34.0) 'third '(72.0 . 32.0)))

(define (unit tag sym x y)
  (hasheq 'id tag 'tag tag 'type sym 'unit-type sym
          'x (exact->inexact x) 'y (exact->inexact y) 'z 8.0
          'hp 100.0 'max-hp 100.0 'energy 0.0 'cloak 0
          'burrowed? #f 'flying? #f 'build-progress 1.0))

(define (position n larvae minerals wave)
  (define fp
    (build-frame-perception
     f (append (for/list ([i 3]) (unit (+ 1 i) 'queen 35 32))
               (for/list ([i n]) (unit (+ 10 i) 'zergling 39 32))
               (for/list ([i 19]) (unit (+ 100 i) 'drone 31 35)))
     (list (unit 211 'hatchery 32 32) (unit 212 'hatchery 52 32)
           (unit 213 'spawning-pool 28 29) (unit 214 'spine-crawler 31 33))
     (for/list ([i wave]) (unit (+ 300 i) 'reaper 38 (+ 32 i)))
     '() #:race 'Zerg))
  (define summary
    (opponent-world-summary
     f 'Terran 1 2 2 34 0 #f #f #f #f 2000 600 800 400 200 0 0
     12 900 0 0 12 900 8 3 #f #f #f #f #f 0 0
     (hasheq 'reaper 8) (hasheq 'barracks 2)))
  (macro-step-input
   f 'Zerg 'Terran minerals 232 (+ 25 (quotient n 2)) 66 0 larvae 16 3
   ready (hash-set ready 'roach-warren 1)
   (hasheq 'drone 19 'queen 3 'overlord 4 'zergling n)
   (hasheq 'queen 3 'zergling 30 'overlord 4)
   '(metabolic-boost) '() (hasheq 'worker 19 'townhall-any (if opening? 2 0) 'larva larvae)
   (hasheq) (hasheq) #f fp (and (not opening?) summary) playbook anchors))

(define (inspect n larvae minerals [wave 5])
  (define input (position n larvae minerals wave))
  (define o (step-macro-engine! (make-macro-engine-state) input))
  (define orders
    (for/list ([order (in-list (macro-step-output-orders o))])
      (list (macro-order-sym order) (macro-order-tier order) (macro-order-count order))))
  (define reserved
    (for/list ([r (in-list (macro-step-output-reservations o))])
      (define req (ledger-reservation-req r))
      (if opening?
          (list (ledger-request-id req) (ledger-request-reason req) (ledger-request-min-cost req))
          (ledger-request-id req))))
  (when opening? (printf "~a\t" wave))
  (displayln
   (string-join
    (map ~a (list n larvae minerals (macro-step-output-posture o)
                  (macro-step-output-worker-target o)
                  (macro-step-output-army-safety-floor o) orders reserved))
    "\t")))

(when opening? (display "visible_reapers\t"))
(displayln "lings\tlarvae\tminerals\tposture\tworker_target\tsafety_floor\torders\treservations")
(if opening?
    ;; Hold the local defenders constant and vary only the bank and raid.
    ;; Both town halls are idle. No estimated enemy force supplements vision.
    (for* ([wave '(0 1 5)] [minerals '(50 150 300)])
      (inspect 24 3 minerals wave))
    (for* ([n '(10 20 22 24)] [larvae '(1 3)] [minerals '(50 150)])
      (inspect n larvae minerals)))
