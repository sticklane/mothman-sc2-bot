#lang racket/base

(require "../perception/frame-perception.rkt")

(provide opening-force-assembled? CONVOY-ACTIVE-COMMIT-MERGE-DIST)

(define CONVOY-ACTIVE-COMMIT-MERGE-DIST 16.0) ; physics: same radius for launch and arrival at an attacking squad

;; A unit still crossing the map cannot contribute to this attack yet.
(define (opening-force-assembled? fp key-unit min-supply)
  (for/or ([e (in-vector (spatial-grid-entries (frame-perception-ally-all-grid fp)))])
    (and (eq? (fp-entry-sym e) key-unit)
         (fp-entry-ready-ally? e)
         (>= (fp-combat-supply-within fp (fp-entry-x e) (fp-entry-y e)
                                       CONVOY-ACTIVE-COMMIT-MERGE-DIST #f)
             min-supply))))
