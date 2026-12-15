#lang racket/base

(require racket/math
         "../sc2-game-constants.rkt"
         "../perception/frame-perception.rkt")

(provide unanswered-aircraft?)

;; Measure return fire at the attacker. A Bunker needs a passenger
;; with an air weapon before it can cover anyone.
(define (unanswered-aircraft? fp e x y er #:detected-at? [detected-at? (lambda (x y) #f)])
  (define cloak (hash-ref e 'cloak (hash-ref e 'cloak-state #f)))
  (or (memq cloak '(1 cloaked)) ; sc2-constant: Cloaked, unlike CloakedDetected
      (hash-ref e 'is-shimmer? #f)
      (and (not (memq cloak '(2 cloaked-detected)))
           (or (hash-ref e 'cloaked #f) (hash-ref e 'is-cloaked #f))
           (not (detected-at? x y)))
      (not
       (fp-grid-ormap-within
        (frame-perception-ally-all-grid fp) x y
        16.0 ; physics: covers long-range AA plus both collision radii
        (lambda (d d2)
          (define ds (fp-entry-sym d))
          (define u (fp-entry-unit d))
          (and (sc2-unit-can-attack-air? ds)
               (not (fp-entry-hallucination? d))
               (or (not (eq? ds 'bunker))
                   (for/or ([p (in-list (hash-ref u 'passengers '()))])
                     (and (hash? p) (sc2-unit-can-attack-air? (hash-ref p 'type #f)))))
               (>= (hash-ref u 'build-progress 1.0) SC2-BUILD-COMPLETE-PROGRESS)
               (or (not (eq? ds 'photon-cannon))
                   (hash-ref u 'powered? (hash-ref u 'is-powered #t)))
               (<= d2 (sqr (+ er (unit-collision-radius ds)
                              (hash-ref (sc2-unit-combat-stats ds) 'air-range))))))))))
