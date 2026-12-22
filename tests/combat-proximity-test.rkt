#lang racket/base

(require rackunit
         (only-in "../lib/bot-runtime.rkt" enemy-combat-near? combat-unit-record?)
         "../lib/perception/frame-perception.rkt")

(define (unit id type x [y 50.0])
  (hasheq 'id id 'type type 'x x 'y y 'hp 45 'max-hp 45))

;; Cover both the compact vector and the spatial buckets, including
;; distinct units sharing a single cell.
(for ([extra '(0 300)])
  (define distant
    (for/list ([i (in-range extra)]) (unit (+ 100 i) 'marine 140.0)))
  (define (frame . enemies)
    (build-frame-perception 100 '() '() (append enemies distant)
                            (list (unit 20 'photon-cannon 50.0))))
  (define (unsafe? . enemies)
    (enemy-combat-near? (apply frame enemies) 50.0 50.0 18.0 #:minimum-value 100.0))
  (test-case (format "Only real fighters inside the perimeter count with ~a distant units" extra)
    (define fake (hash-set (unit 1 'stalker 50.0) 'is-hallucination #t))
    (check-false (enemy-combat-near? (frame fake (unit 2 'probe 50.0)) 50.0 50.0 18.0))
    (define marines (frame (unit 3 'marine 68.0)))
    (check-true (enemy-combat-near? marines 50.0 50.0 18.0))
    (check-false (enemy-combat-near? marines 50.0 50.0 14.0))
    (check-true (enemy-combat-near? (frame (unit 4 'banshee 70.0)) 50.0 50.0 20.0)))
  (test-case (format "Building threat uses combined value with ~a distant units" extra)
    (define first (unit 1 'marine 67.5))
    (check-false (unsafe? first))
    (check-false (unsafe? first (unit 2 'marine 68.001)))
    (check-true (unsafe? first (unit 2 'marine 68.0)))
    (check-true (unsafe? (unit 3 'stalker 51.0)))
    (check-false (unsafe? first)))
  (test-case (format "Transport staging keeps its Queen exception with ~a distant units" extra)
    (define queen (unit 9 'queen 52.0))
    (check-equal? (enemy-combat-near? (frame queen) 50.0 50.0 14.0 #:include-queens? #f)
                  (combat-unit-record? queen))
    (check-true (unsafe? queen))))
