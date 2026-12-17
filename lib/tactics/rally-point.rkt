#lang racket/base

(require racket/math
         "../perception/frame-perception.rkt"
         (only-in "../sc2-pathing.rkt" grid-cell-positive?)
         "retreat-route.rkt")

(provide rally-point)

;; Pick the same ground for viewport and minimap orders. Keep the
;; landing clear of structures even when the pathing grid is static.
(define (rally-point fp bx by nx ny)
  (define walk (frame-perception-pathing-ref fp))
  (define grid (frame-perception-ally-all-grid fp))
  (define (blocked? e d2)
    (and (fp-entry-bldg? e) (not (fp-entry-air? e))
         (< d2 (sqr (if (memq (fp-entry-sym e) '(shield-battery photon-cannon pylon))
                        2.0 3.5))))) ; physics: building footprint plus room for a defender
  (define snap-x (quantize-minimap bx))
  (define snap-y (quantize-minimap by))
  (for*/fold ([best #f] [score +inf.0] #:result best)
             ([i (in-range -1 2)] [j (in-range -1 2)]) ; geometry: adjacent minimap cells
    (define x (+ snap-x (* i OFFSCREEN-MINIMAP-GRID-TILES)))
    (define y (+ snap-y (* j OFFSCREEN-MINIMAP-GRID-TILES)))
    (define d (+ (sqr (- x nx)) (sqr (- y ny))))
    (if (and (< d score)
             (<= (+ (sqr (- x bx)) (sqr (- y by))) (sqr 5.0)) ; physics: within support range with room to spread
             (or (not walk) (grid-cell-positive? (walk (exact-floor x) (exact-floor y))))
             (not (fp-grid-ormap-within grid x y 3.5 blocked?)) ; physics: largest clearance above
             (not (fp-active-enemy-combat-within? fp x y 14.0))) ; physics: rear muster clearance
        (values (cons x y) d)
        (values best score))))
