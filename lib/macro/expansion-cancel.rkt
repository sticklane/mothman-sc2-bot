#lang racket/base

(require "../perception/frame-perception.rkt"
         (only-in "../sc2-common.rkt" dist2d)
         (only-in "../sc2-game-constants.rkt"
                  SC2-DYING-BLDG-CANCEL-HP-PCT))

(provide (struct-out expansion-alert) expansion-alerts
         stalled-expansion-order? prune-expired-expansions!)

(struct expansion-alert (tag x y cancel?) #:transparent)

;; Keep the expired order's identity until the engine accepts the recall.
;; A different order or arrival at the pad restores normal build protection.
(define (stalled-expansion-order? worker rec build-by-ability base-x base-y)
  (define tx (hash-ref worker 'order-target-x #f))
  (define ty (hash-ref worker 'order-target-y #f))
  (and (eq? (vector-ref rec 1)
            (hash-ref build-by-ability (hash-ref worker 'order-ability-id #f) #f))
       (real? tx) (real? ty)
       (< (dist2d tx ty (vector-ref rec 5) (vector-ref rec 6)) 1.0) ; physics: same placement tile
       (> (dist2d tx ty (hash-ref worker 'x base-x) (hash-ref worker 'y base-y))
          5.0))) ; physics: outside the foundation match radius

(define (prune-expired-expansions! expired cooldowns workers build-by-ability base-x base-y frame)
  (for ([wid (in-list (hash-keys cooldowns))])
    (define expires (hash-ref cooldowns wid))
    (when (or (<= expires frame) (> (- expires frame) 2000)) ; physics: expired or rewound stalled-builder cooldown
      (hash-remove! cooldowns wid)))
  (for ([wid (in-list (hash-keys expired))])
    (define worker (hash-ref workers wid #f))
    (unless (and worker (hash-has-key? cooldowns wid)
                 (stalled-expansion-order? worker (hash-ref expired wid) build-by-ability base-x base-y))
      (hash-remove! expired wid))))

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
