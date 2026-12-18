#lang racket/base
(require "../perception/frame-perception.rkt"
         "../sc2-game-constants.rkt"
         (only-in "combat-sim.rkt" SIM-DETECTOR-RADIUS))

(provide MOBILE-DETECTOR-COVER-SYMS live-weapon-contact? exposing-detector?)

(define MOBILE-DETECTOR-COVER-SYMS
  '(observer observer-siege-mode overseer overseer-siege-mode raven))

(define (live-weapon-contact? e)
  (define u (fp-entry-unit e))
  (and (not (fp-entry-hallucination? e))
       (eqv? (hash-ref u 'display-type 1) 1)
       (not (hash-ref u 'snapshot? #f))))

;; The general engagement filter ignores unarmed scouts. A detector can
;; still expose a local fighter even when that fighter is busy channeling.
(define (exposes-fighter? fp detector)
  (fp-grid-ormap-within
   (frame-perception-ally-all-grid fp)
   (fp-entry-x detector) (fp-entry-y detector) SIM-DETECTOR-RADIUS
   (lambda (ally _d2)
     (define u (fp-entry-unit ally))
     (and (not (fp-entry-hallucination? ally))
          (or (memv (hash-ref u 'cloak 0) '(1 2 4))
              (hash-ref u 'cloaked #f)
              (hash-ref u 'burrowed #f))
          (or (sc2-unit-can-attack-air? (fp-entry-sym ally))
              (sc2-unit-can-attack-ground? (fp-entry-sym ally)))))
   #:include-bldgs? #f))

(define (exposing-detector? fp e)
  (and (memq (fp-entry-sym e) MOBILE-DETECTOR-COVER-SYMS)
       (positive? (fp-entry-tag e)) (fp-entry-air? e)
       (live-weapon-contact? e)
       (not (eqv? (hash-ref (fp-entry-unit e) 'cloak 0) 1))
       (exposes-fighter? fp e)))
