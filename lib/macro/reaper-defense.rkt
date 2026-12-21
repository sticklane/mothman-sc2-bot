#lang racket/base

(require "macro-types.rkt"
         "tech-dag.rkt"
         "../opponent-world-model.rkt"
         "../perception/frame-perception.rkt"
         (only-in "../sc2-game-constants.rkt" SC2-SECONDS->FRAMES))

(provide standing-defender-counts
         reaper-nexus-held?
         terran-reaper-response
         reaper-emergency?
         reaper-blocked-request?)

;; Macro counts include paid training orders. Only units already on the
;; map can cover a scout or defend the expansion. Simulations without a
;; frame supply their own counts.
(define (standing-defender-counts input)
  (define fp (macro-step-input-perception input))
  (if (frame-perception? fp)
      (frame-perception-ally-counts fp)
      (macro-step-input-unit-counts input)))

;; Four fielded defenders let us save for the natural while the next
;; pair trains. Keep later bases on hold until the rush is stabilized.
(define (reaper-nexus-held? input rush? bases)
  (and rush?
       (positive? bases)
       (or (> bases 1)
           (< (protoss-reaper-rush-ranged-count (standing-defender-counts input))
              PROTOSS-REAPER-EXPAND-MIN-RANGED))))

;; All Factory planning and ledger pruning consume the same decision.
;; A production tell can justify a first Hellion. Locking the Factory
;; into a Reactor requires evidence of multiple Reapers.
(define (terran-reaper-response input)
  (define units (macro-step-input-unit-counts input))
  (define frame (macro-step-input-frame input))
  (and (eq? (macro-step-input-race input) 'Terran)
       (not (terran-reaper-rush-stabilized? units))
       (let* ([owm (macro-step-input-owm input)]
              [fp (macro-step-input-perception input)]
              [summary (if (opponent-world-model? owm)
                           (opponent-world-model-last-summary owm) owm)]
              [known (if (opponent-world-summary? summary)
                         (opponent-world-summary-known-unit-counts summary) (hasheq))])
         (define (observed sym)
           (max (hash-ref known sym 0)
                (if (frame-perception? fp) (fp-enemy-count fp sym) 0)
                (owm-recent-unit-peak-count owm sym)))
         (define reapers (observed 'reaper))
         (define hellions (+ (count-equivalent-units units 'hellion)
                             (count-equivalent-units units 'hellbat)))
         (cond
           [(>= reapers 2) ; pro-data: observed multi-Reaper pressure
            (cond
              [(<= frame EARLY-REAPER-RUSH-MAX-FRAME) 'confirmed]
              [(and (or (< hellions 2) ; physics: two Hellions plus a third Factory defender
                        (< (+ hellions (count-equivalent-units units 'siege-tank)) 3))
                    (or (<= frame (SC2-SECONDS->FRAMES 420)) ; pro-data: seven minute stabilization window
                        (>= reapers (* 0.40 ; pro-data: sustained Reaper share
                                       (+ reapers
                                          (for/sum ([(sym n) (in-hash known)]
                                                    #:unless (memq sym '(reaper scv probe drone mule overlord)))
                                            n))))))
               'reinforce]
              [else #f])]
           [(and (<= frame EARLY-REAPER-RUSH-MAX-FRAME)
                 (zero? hellions)
                 (zero? (hash-ref (or (macro-step-input-produced-unit-counts input) (hasheq)) 'hellion 0))
                 (< (observed 'marine) 3) ; physics: one Marine wave from three Barracks
                 (confirmed-early-reaper-rush?
                  frame reapers (owm-or-fp-enemy-count owm fp 'barracks)
                  (owm-or-fp-enemy-count owm fp 'barracks-techlab)
                  (owm-or-fp-enemy-count owm fp 'barracks-reactor)
                  (observed 'marauder)))
            'precaution]
           [else #f]))))

(define (reaper-emergency? response)
  (or (eq? response 'confirmed) (eq? response 'precaution)))

(define (reaper-blocked-request? request)
  (define id (ledger-request-id request))
  (or (memq id '(starport starport-techlab starport-reactor
                 viking-fighter viking medivac banshee liberator raven reaper))
      (and (eq? id 'factory-techlab)
           (not (eq? (ledger-request-reason request) 'reaper-cyclone-techlab)))))
