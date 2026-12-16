#lang racket/base

(require racket/math
         "../sc2-game-constants.rkt"
         "../perception/frame-perception.rkt")

(provide unanswered-aircraft? air-raid-shelter)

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

;; In an air chase an undefended expansion can leave the entire line in
;; the open. Look for a short exit behind a detector with enough reach
;; to shoot back. The caller owns terrain, hazards and route checks.
(define (air-raid-shelter fp sx sy rx ry raiders safe?)
  (and (pair? raiders)
       (for/and ([s (in-list raiders)])
         (and (sc2-unit-is-flying-sym? s) (sc2-unit-can-attack-ground? s)))
       (let ([longest (for/fold ([r 0.0]) ([s (in-list raiders)])
                        (max r (hash-ref (sc2-unit-combat-stats s) 'ground-range)))]
             [best #f]
             [best-d2 +inf.0])
         (fp-grid-for-each-within
          (frame-perception-ally-all-grid fp) sx sy SC2-BASE-RESOURCE-RADIUS
          (lambda (e _d2)
            (define s (fp-entry-sym e))
            (define b (fp-entry-unit e))
            (when (and (memq s '(missile-turret photon-cannon spore-crawler))
                       (not (fp-entry-hallucination? e))
                       (>= (hash-ref b 'build-progress 1.0) SC2-BUILD-COMPLETE-PROGRESS)
                       (or (not (eq? s 'photon-cannon))
                           (hash-ref b 'powered? (hash-ref b 'is-powered #t)))
                       (> (hash-ref (sc2-unit-combat-stats s) 'air-range) longest))
              (define tx (fp-entry-x e))
              (define ty (fp-entry-y e))
              (define dx (- tx rx))
              (define dy (- ty ry))
              (define d (sqrt (+ (sqr dx) (sqr dy))))
              (when (positive? d)
                ;; Two tiles clear the footprint and leave room for workers.
                (define x (+ tx (* 2.0 (/ dx d)))) ; physics: far side of a 2x2 building
                (define y (+ ty (* 2.0 (/ dy d))))
                (define d2 (+ (sqr (- x sx)) (sqr (- y sy))))
                (when (and (< d2 best-d2)
                           (safe? x y))
                  (set! best (cons x y))
                  (set! best-d2 d2))))))
         best)))
