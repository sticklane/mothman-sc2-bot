#lang racket/base
(require "../perception/frame-perception.rkt"
         "../plan/depot-clearance.rkt"
         "../sc2-game-constants.rkt")

(provide depot-threat-near? depot-safe-to-lower?)

;; Both the camera planner and the local ability pass can request a
;; lowering. Neither should open the door within the closing range of
;; the other controllers. Keep the short-range test for worker pulls.
(define (depot-threat-near? fp x y #:opening? [opening? #f])
  (define workers 0)
  (define close2 (* SC2-DEPOT-RAISE-THREAT-RADIUS SC2-DEPOT-RAISE-THREAT-RADIUS))
  (fp-grid-ormap-within
   (frame-perception-enemy-ground-grid fp) x y
   (if opening? DEPOT-FAST-CLEARANCE SC2-DEPOT-RAISE-THREAT-RADIUS)
   (lambda (e d2)
     (define type (fp-entry-sym e))
     (cond
       [(memq type '(larva egg cocoon mule changeling changeling-zealot changeling-marine
                     changeling-marine-shield changeling-zergling changeling-zergling-wings
                     creep-tumor creep-tumor-burrowed creep-tumor-queen)) #f]
       [(or (fp-entry-true-worker? e) (eq? type 'drone-burrowed))
        (when (<= d2 close2) (set! workers (add1 workers)))
        (>= workers 3)] ; pro-data: a worker rush, not one or two scouts
       [else
        (define radius (depot-clearance-radius type))
        (or (not opening?) (<= d2 (* radius radius)))]))
   #:include-bldgs? #f))

(define (depot-safe-to-lower? fp x y)
  (not (depot-threat-near? fp x y #:opening? #t)))
