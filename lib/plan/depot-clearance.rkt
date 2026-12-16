#lang typed/racket/base

(provide depot-fast-threat? depot-clearance-radius DEPOT-CLEARANCE DEPOT-FAST-CLEARANCE)

;; Match the mode controller's 14 and 16 tile closing distances. The
;; additional 1.5 tiles keep an approaching unit from immediately reversing
;; a lower order while the door is still changing state.
(define DEPOT-FAST-CLEARANCE 17.5) ; physics: 16.0 closing radius plus hysteresis
(define DEPOT-CLEARANCE 15.5) ; physics: 14.0 closing radius plus hysteresis

(: depot-fast-threat? (-> Any Boolean))
(define (depot-fast-threat? type)
  (case type
    [(105 9 49 53 484 311 73 76 ; sc2-constant: raw unit IDs in the same order as the symbols below
          zergling baneling reaper hellion hellbat adept zealot dark-templar) #t]
    [else #f]))

(: depot-clearance-radius (-> Any Flonum))
(define (depot-clearance-radius type)
  (if (depot-fast-threat? type) DEPOT-FAST-CLEARANCE DEPOT-CLEARANCE))
