#lang racket/base

(require rackunit "../lib/tactics/expansion-recon.rkt")

(module+ test
  (define start '(20.0 . 60.0))
  (define far '(100.0 . 60.0))
  (define side '(60.0 . 100.0))
  (define base '(60.0 . 60.0))
  (define main '(120.0 . 100.0))
  (test-case "Map fallback cannot reintroduce occupied or friendly pads"
    (define pads (list main start base '(61.0 . 62.0) side far))
    (define (candidates known)
      (recon-candidates #f 6500 main (list start) known pads))
    (check-equal? (candidates (list base)) (list far side))
    (check-equal? (length (candidates '())) 3)
    (check-equal? (candidates (list base side far)) '()))
  (test-case "Try another waypoint before crossing an occupied base"
    (check-equal? (recon-route start (list far side) (list base) 3) (list side far))
    (check-equal? (recon-route start (list far side) (list base) 1) (list side))
    (check-equal? (recon-route start (list far) (list base) 3) '()))
  (test-case "Check queued legs and reject an offset that lands on a base"
    (check-equal? (recon-route side (list start far) (list base) 3) (list start))
    (check-equal? (recon-route start (list base) (list base) 3) '())
    (check-equal? (recon-route start (list far side) '() 3) (list far side)))
  (test-case "Scouts within the perimeter can leave without crossing the center"
    (check-equal? (recon-route '(56.0 . 60.0) (list far start) (list base) 3)
                  (list start))))
