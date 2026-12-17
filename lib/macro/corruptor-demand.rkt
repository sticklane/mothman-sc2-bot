#lang racket/base

(require "../opponent-world-model.rkt"
         "../perception/frame-perception.rkt"
         "macro-types.rkt")

(provide protoss-corruptor-floor-supply
         corruptor-escort-count)

(define heavy-ratio 1.50) ; physics: established Corruptor supply target against heavy Protoss formations

;; Share the existing ZvP supply target between scoring, production and
;; morph capacity. A lone Colossus with two Void Rays remains harassment.
(define (protoss-corruptor-floor-supply colossi tempests rays carriers)
  (define ships (+ tempests carriers))
  (if (or (>= (+ colossi ships) 3) (>= (+ rays ships) 3)) ; physics: overlapping volleys from three heavy targets
      (* heavy-ratio (+ (* 6.0 (+ colossi carriers)) (* 4.0 (+ tempests rays)))) ; physics: 1.5 times the targets' supply
      0.0))

;; Predicted ships can attract production, but only sightings can keep a
;; live parent out of the morph pool. Current sightings overlap OWM memory.
(define (corruptor-escort-count input live-hydras)
  (define fp (macro-step-input-perception input))
  (define owm (macro-step-input-owm input))
  (define summary
    (cond [(opponent-world-summary? owm) owm]
          [(opponent-world-model? owm) (opponent-world-model-last-summary owm)]
          [else #f]))
  (define known (and summary (opponent-world-summary-known-unit-counts summary)))
  (define (seen sym)
    (max (if (hash? known) (hash-ref known sym 0) 0)
         (if (frame-perception? fp) (fp-enemy-count fp sym) 0)))
  (define tempests (seen 'tempest))
  (define carriers (seen 'carrier))
  (define cruisers (seen 'battlecruiser))
  (define close (+ carriers cruisers))
  (cond
    [(zero? (+ tempests close)) 0]
    [else
     ;; Tempests can fire from outside ground AA range. Against shorter
     ;; range ships, Hydras can share the fight but cannot chase a retreat.
     ;; Keep at least one mobile attacker per ship. Only completed Hydras
     ;; can contribute, using the simulator's live slots without perception.
     (define hydras
       (if (frame-perception? fp) (min live-hydras (fp-ally-count fp 'hydralisk)) live-hydras))
     (define floor-supply
       (protoss-corruptor-floor-supply 0 tempests 0 carriers))
     (define ratio (if (positive? floor-supply) heavy-ratio 1.25)) ; physics: existing heavy and ordinary anti-air supply ratios
     (define siege (* ratio 4.0 tempests)) ; sc2-constant: four supply per Tempest
     (define mobile (* 2.0 close)) ; sc2-constant: two supply per Corruptor
     (define supported (- (* ratio 6.0 close) (* 2.0 hydras))) ; sc2-constant: six per Carrier or BC, two per Hydra
     (inexact->exact (ceiling (/ (+ siege (max mobile supported)) 2.0)))]))
