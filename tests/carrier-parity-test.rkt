#lang racket/base

(require rackunit racket/list
         "../lib/tactics/squad-micro.rkt"
         "../lib/perception/frame-perception.rkt")

(define (wing type start n x)
  (for/list ([i (in-range n)])
    (hash 'id (+ start i) 'type type 'hp 100 'max-hp 100 'flying #t
          'x x 'y (+ 94.0 (* (modulo i 4) 0.8)))))

(define (withdraw? n fighters #:hulls [hulls 3] #:escorts [escorts 0]
                   #:cannon? [cannon? #f] #:reverse? [reverse? #f])
  (define air
    (append (wing 'carrier 32 hulls 84.0) (wing 'void-ray 48 escorts 82.0)
            (wing 'interceptor 64 fighters 76.0)))
  (define structures
    (if cannon?
        (list (hash 'id 200 'type 'photon-cannon 'x 81.0 'y 95.0
                    'hp 150 'max-hp 150 'build-progress 1.0))
        '()))
  (define fp
    (build-frame-perception 369 (wing 'viking-fighter 1 n 75.0) '()
                            (if reverse? (reverse air) air) structures #:race 'Terran))
  (define entries (fp-grid-query-radius (frame-perception-enemy-all-grid fp) 75.0 95.0 14.0))
  (define ship (findf (lambda (e) (= 32 (fp-entry-tag e))) entries))
  (and (if cannon?
           (viking-cannon-phoenix-standoff-pt fp 75.0 95.0 entries)
           (viking-tempest-cannon-standoff-pt fp 75.0 95.0 ship 'commit))
       #t))

(module+ test
  (test-case "Launching a Carrier's own weapons does not add another fleet"
    (for* ([i '(0 4 8 16 24)] [rev '(#t #f)])
      (check-false (withdraw? 10 i #:reverse? rev))))
  (test-case "Excess fighters, escorts and superior numbers still matter"
    (check-true (withdraw? 10 32))
    (check-true (withdraw? 10 24 #:escorts 1))
    (check-true (withdraw? 10 24 #:hulls 4))
    (check-true (withdraw? 8 24)))
  (test-case "The same valuation applies when flying into Cannon range"
    (check-false (withdraw? 10 0 #:cannon? #t))
    (check-false (withdraw? 10 24 #:cannon? #t))
    (check-true (withdraw? 8 24 #:cannon? #t))))
