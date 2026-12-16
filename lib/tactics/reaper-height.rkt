#lang racket/base

(require racket/flonum)
(provide reaper-on-base-level?)

;; A grounded Reaper can sit above the town hall's reported z. Of 333
;; replay targets on matching terrain, 280 were exactly +0.5 and 328
;; were between +0.45 and +0.55. Keep the normal lower bound. Applying
;; the offset in both directions could admit a unit below the ramp.
(define (reaper-on-base-level? reaper-z base-z)
  (define dz (fl- reaper-z base-z))
  (and (fl> dz -0.45) (fl<= dz 0.55))) ; physics: ground tolerance plus observed Reaper height
