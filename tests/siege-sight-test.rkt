#lang racket/base

(require rackunit
         "../lib/perception/frame-perception.rkt"
         "../lib/tactics/emergency-scan.rkt")

(define gun (hasheq 'type 'siege-tank-sieged 'id 10 'x 25.0 'y 30.0 'z 8.0 'hp 175))
(define threat (hasheq 'type 'stalker 'id 12 'x 33.8 'y 30.2 'z 10.0 'hp 80 'display-type 1))
(define (grid visible?)
  (hasheq 'visibility-grid #t
          'visibility-ref (lambda (x y) (if (visible? x y) 2 1))))
(define fog (grid (lambda (x y) #f)))
(define (point targets #:sight [sight fog] #:unit [unit gun])
  (define points (siege-sight-points
                  (build-frame-perception 200 (list unit) '() targets '() #:map-grids sight #:race 'Terran)))
  (and (pair? points) (car points)))

(test-case "Only request sight for a fogged, elevated enemy inside the firing annulus"
  (check-equal? (point (list threat)) '(33.8 . 30.2))
  (check-false (point (list threat) #:sight #f))
  (check-false (point (list threat) #:sight (grid (lambda (x y) (= x 33)))))
  (check-false (point (list threat) #:unit (hash-set gun 'type 'siege-tank)))
  (check-false (point (list threat) #:unit (hash-remove gun 'z)))
  (for ([other (in-list (list (hash-set threat 'z 8.0)
                              (hash-remove threat 'z)
                              (hash-set threat 'x 26.0)
                              (hash-set threat 'x 40.0)
                              (hash-set threat 'display-type 2)
                              (hash-set threat 'flying? #t)))])
    (check-false (point (list other)))))

(test-case "Prefer an available ground shot regardless of enemy order"
  (define alternative (hash-set* threat 'id 14 'x 31.0 'z 8.0))
  (define sight (grid (lambda (x y) (= x 31))))
  (check-false (point (list threat alternative) #:sight sight))
  (check-false (point (list alternative threat) #:sight sight)))

(test-case "A forward screen covers only its own front"
  (define other-gun (hash-set* gun 'id 20 'x 65.0))
  (define other-threat (hash-set* threat 'id 22 'x 73.0))
  (define screen (hash-set* gun 'id 11 'x 28.0 'type 'marauder))
  (define (locations support)
    (siege-sight-points
     (build-frame-perception 200 (list gun other-gun support) '()
                             (list threat other-threat) '() #:map-grids fog #:race 'Terran)))
  (check-equal? (locations screen) '((73.0 . 30.2)))
  (check-equal? (length (locations (hash-set screen 'x 22.0))) 2)
  (check-equal? (length (locations (hash-set screen 'hallucination? #t))) 2)
  (check-equal? (length (locations (hash-set screen 'type 'siege-tank-sieged))) 2))
