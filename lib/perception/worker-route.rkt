#lang racket/base

(require "frame-perception.rkt"
         "../sc2-game-constants.rkt")

(provide worker-route-exposed? make-worker-route-check melee-blocks-repair?
         armed-cannon? cannon-worker-range air-only-weapons?)

;; A flight can threaten buildings or other aircraft without firing on
;; miners. Keep transports, casters and mines eligible for hazard checks.
(define (air-only-weapons? sym)
  (and (sc2-unit-can-attack-air? sym) (not (sc2-unit-can-attack-ground? sym))))

;; A clear destination can still put a whole mineral line under fire.
;; Check each segment against the threats visible on this frame.
(define worker-radius (hash-ref (sc2-unit-combat-stats 'drone) 'radius))

;; Match the two-second deployment window in the combat simulator.
;; Workers can pass a mobile mine before its weapon comes online.
(define mine-deploy-distance
  (* 2.0 (hash-ref (sc2-unit-combat-stats 'drone) 'speed))) ; physics: travel while burrowing

(define cannon-worker-range
  (+ worker-radius (unit-collision-radius 'photon-cannon)
     (hash-ref (sc2-unit-combat-stats 'photon-cannon) 'ground-range)))

;; Caller has identified a Photon Cannon. Use the same power and
;; completion checks when fleeing, repairing and resuming mining.
(define (armed-cannon? b)
  (and (hash-ref b 'powered? (hash-ref b 'is-powered #t))
       (>= (or (hash-ref b 'build-progress #f) 1.0) SC2-BUILD-COMPLETE-PROGRESS)
       (not (or (hash-ref b 'is-hallucination #f) (hash-ref b 'hallucination? #f)
                (hash-ref b 'hallucination #f)))))

;; Follow the match-start distance field toward home. Keep only corners,
;; stopping when the worker reaches the main resource area. The grid uses
;; cardinal costs of 1 and diagonal costs of 1.4 with no corner cutting.
(define (home-corners dist x y)
  (define (walkable? i j) (rational? (dist i j)))
  (define (step x y d)
    (for/or ([delta (in-list '((1 . 1) (1 . -1) (-1 . 1) (-1 . -1)
                               (1 . 0) (-1 . 0) (0 . 1) (0 . -1)))])
      (define dx (car delta))
      (define dy (cdr delta))
      (define diag? (and (not (zero? dx)) (not (zero? dy))))
      (define next (dist (+ x dx) (+ y dy)))
      (and (rational? next)
           (= (round (* 10 (- d next))) (if diag? 14 10)) ; physics: grid edge costs in tenths
           (or (not diag?) (and (walkable? (+ x dx) y) (walkable? x (+ y dy))))
           delta)))
  ;; The resource itself can be unwalkable. Start on the approach tile
  ;; whose distance was returned by the one-tile ring query.
  (define start
    (if (walkable? x y)
        (cons x y)
        (let ([d (dist x y 1)])
          (for*/first ([i (in-range (sub1 x) (+ x 2))]
                       [j (in-range (sub1 y) (+ y 2))]
                       #:when (equal? (dist i j) d))
            (cons i j)))))
  (let loop ([i (if start (car start) x)] [j (if start (cdr start) y)] [last #f] [turns '()])
    (define d (dist i j))
    (cond
      [(not (rational? d)) '()]
      [(<= d SC2-BASE-RESOURCE-RADIUS) (cons (cons (+ i 0.5) (+ j 0.5)) turns)]
      [else
       (define dir (step i j d))
       (if dir
           (loop (+ i (car dir)) (+ j (cdr dir)) dir
                 (if (and last (not (equal? dir last)))
                     (cons (cons (+ i 0.5) (+ j 0.5)) turns)
                     turns))
           '())])))

;; A distance difference larger than the unobstructed octile distance
;; proves a detour. Only infer a route when one end is at the main.
;; Cache terrain per outer tile for this batch, never threat decisions.
(define (make-worker-route-check fp home)
  (define paths (make-hash))
  (define (corners sx sy tx ty)
    (define ix (inexact->exact (floor sx)))
    (define iy (inexact->exact (floor sy)))
    (define jx (inexact->exact (floor tx)))
    (define jy (inexact->exact (floor ty)))
    (define dx (abs (- jx ix)))
    (define dy (abs (- jy iy)))
    (define a (home ix iy 1)) ; physics: mineral patches occupy two adjacent tiles
    (define b (home jx jy 1))
    (and (rational? a) (rational? b)
         (<= (min a b) SC2-BASE-RESOURCE-RADIUS)
         (> (max a b) SC2-BASE-RESOURCE-RADIUS)
         (> (abs (- a b)) (+ (max dx dy) (* 0.4 (min dx dy)) 1.4)) ; physics: allow one diagonal for patch access
         (let* ([outer (if (> a b) (cons ix iy) (cons jx jy))]
                [points (hash-ref! paths outer
                                   (lambda () (home-corners home (car outer) (cdr outer))))])
           (if (> a b) (reverse points) points))))
  (define routed? (and (procedure? home) (procedure-arity-includes? home 2)
                       (procedure-arity-includes? home 3)))
  (lambda (sx sy tx ty)
    (let loop ([x sx] [y sy] [pts (and routed? (corners sx sy tx ty))]
               [remaining mine-deploy-distance])
      (cond
        [(pair? pts)
         (define p (car pts))
         (define dx (- (car p) x))
         (define dy (- (cdr p) y))
         (or (segment-exposed? fp x y (car p) (cdr p) remaining #t #f #f)
             (loop (car p) (cdr p) (cdr pts)
                   (if (positive? remaining)
                       (max 0.0 (- remaining (sqrt (+ (* dx dx) (* dy dy)))))
                       0.0)))]
        [else (segment-exposed? fp x y tx ty remaining #f #f #f)]))))

;; A tank can still be repaired from the clear side of a melee fight.
;; Stop the approach at contact instead of projecting through the target.
(define (melee-blocks-repair? fp sx sy target tx ty)
  (and (memq target '(siege-tank siege-tank-sieged thor thor-ap))
       (let* ([dx (- sx tx)] [dy (- sy ty)]
              [d (sqrt (+ (* dx dx) (* dy dy)))]
              [contact (+ (unit-collision-radius 'scv) (unit-collision-radius target))])
         (and (> d contact)
              (worker-route-exposed?
               fp sx sy
               (+ tx (* (/ contact d) dx))
               (+ ty (* (/ contact d) dy))
               #:threat?
               (lambda (e)
                 (and (not (fp-entry-air? e))
                      (not (fp-entry-bldg? e))
                      (<= (hash-ref (sc2-unit-combat-stats (fp-entry-sym e)) 'ground-range)
                          1.0)))))))) ; physics: one tile of melee reach past collision

(define (worker-route-exposed? fp sx sy tx ty #:threat? [threat? #f]
                               #:include-workers? [include-workers? #f])
  (segment-exposed? fp sx sy tx ty mine-deploy-distance #f threat? include-workers?))

(define (segment-exposed? fp sx sy tx ty remaining corner? threat? include-workers?)
  (define dx (- tx sx))
  (define dy (- ty sy))
  (define len2 (+ (* dx dx) (* dy dy)))
  (define len (sqrt len2))
  (and (> len2 0.0)
       (fp-grid-ormap-within
        (frame-perception-enemy-all-grid fp)
        (* 0.5 (+ sx tx)) (* 0.5 (+ sy ty))
        (+ (* 0.5 len) 17.0) ; physics: long-range raid envelope including unit radii
        (lambda (entry _d2)
          (define ex (- (fp-entry-x entry) sx))
          (define ey (- (fp-entry-y entry) sy))
          (define dot (+ (* dx ex) (* dy ey)))
          (define sym (fp-entry-sym entry))
          (define deploying? (eq? sym 'widow-mine))
          ;; Project onto the portion still ahead when the mine deploys.
          ;; The worker stops at a destination but passes through a corner.
          (define u (min 1.0 (max (/ dot len2) (if deploying? (/ remaining len) 0.0))))
          (define rx (- ex (* u dx)))
          (define ry (- ey (* u dy)))
          (define separation2 (+ (* rx rx) (* ry ry)))
          ;; A worker already under fire must be allowed to move away.
          (and (> dot 0.0)
               (<= separation2 (* 17.0 17.0)) ; physics: same long-range envelope as grid query
               (not (fp-entry-hallucination? entry))
               (cond
                 [deploying?
                  (and (or (not corner?) (<= remaining len))
                       (eqv? (hash-ref (fp-entry-unit entry) 'display-type 1) 1))]
                 [(fp-entry-true-worker? entry)
                  (and include-workers? (eqv? (hash-ref (fp-entry-unit entry) 'display-type 1) 1))]
                 [(fp-entry-bldg? entry)
                  (define b (fp-entry-unit entry))
                  (if (eq? sym 'photon-cannon)
                      (armed-cannon? b)
                      (>= (or (hash-ref b 'build-progress #f) 1.0) SC2-BUILD-COMPLETE-PROGRESS))]
                 [else (fp-entry-combat? entry)])
               ;; Unknown structures must not inherit default Marine stats.
               (hash-has-key? SC2-UNIT-COMBAT-STATS-TABLE sym)
               (or deploying? (sc2-unit-can-attack-ground? sym))
               (or (not threat?) (threat? entry))
               (let* ([stats (sc2-unit-combat-stats sym)]
                      [contact (+ worker-radius (hash-ref stats 'radius))]
                      ;; A Baneling can detonate beside a mineral walk
                      ;; without ever reaching a worker in the group.
                      [reach (if (memq sym '(baneling baneling-burrowed))
                                 (+ worker-radius (hash-ref stats 'splash-radius))
                                 (+ contact (hash-ref stats 'ground-range)))])
                 ;; A flier already directly overhead cannot body-block the
                 ;; exit. Allow the workers to run out from under it.
                 (and (<= separation2 (* reach reach))
                      (not (and (fp-entry-air? entry)
                                (<= (+ (* ex ex) (* ey ey)) (* contact contact))
                                (> len2 (* reach reach)))))))))))
