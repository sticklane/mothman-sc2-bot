#lang racket/base

(require "../perception/frame-perception.rkt"
         (only-in "../sc2-game-constants.rkt"
                  SC2-DYING-BLDG-CANCEL-HP-PCT))

(provide (struct-out expansion-alert) expansion-alerts)

(struct expansion-alert (tag x y cancel?) #:transparent)

;; Watch critically damaged foundations before they need a refund. Only
;; cancel on a fresh net HP loss. A rescued foundation can keep building.
;; Halted Terran sites already have a separate resume/cancel decision.
(define (expansion-alerts fp last-hit)
  (define frame (frame-perception-frame fp))
  (for/list ([b (in-list (fp-dying-in-progress-bldgs fp))]
             #:when (and (pair? (frame-perception-ally-completed-ths fp))
                         (memq (hash-ref b 'type #f) '(nexus hatchery command-center))
                         (not (hash-ref b 'in-transit? #f))
                         (not (hash-ref b 'flying? #f))
                         (real? (hash-ref b 'build-progress #f))
                         (not (hash-ref b 'halted #f)))
             #:do [(define tag (hash-ref b 'id (hash-ref b 'tag 0)))
                   (define x (hash-ref b 'x #f))
                   (define y (hash-ref b 'y #f))]
             #:when (and (exact-positive-integer? tag) (real? x) (real? y)
                         (equal? frame (hash-ref last-hit tag #f))))
    ;; SC2 construction starts at 10% vitality and gains the remaining
    ;; 90% with progress. Compare total HP including Protoss shields.
    (define expected (* (fp-unit-max-total-hp b)
                        (+ 0.10 (* 0.90 (hash-ref b 'build-progress)))))
    (define cancel? (<= (fp-unit-total-hp b) (* expected SC2-DYING-BLDG-CANCEL-HP-PCT)))
    (expansion-alert tag x y cancel?)))
