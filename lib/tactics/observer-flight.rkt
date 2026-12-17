#lang racket/base
(require racket/list racket/math
         "../perception/frame-perception.rkt"
         (only-in "../sc2-game-constants.rkt" SC2-STATIC-DETECTOR-SYMS SC2-MOBILE-DETECTOR-SYMS
                  SC2-MAP-SAFE-MAX-COORD SC2-MAP-SAFE-MIN-COORD)
         (only-in "unit-mode-micro.rkt" enemy-aa-air-range FRAGILE-FLYER-AA-ARC-BUFFER-TILES)
         "retreat-route.rkt")

(provide observer-flight observer-crossing observer-intercept observer-clear-step observer-route-unsafe?)
(struct circle (x y radius))
(struct flight (x y guns reveals))
(define sight 11.0) ; physics: one Observer sight radius

;; Check ahead of the sight edge so a second known gun can still
;; block a route as the first one dies.
(define horizon (* 2.0 sight))

(define (observer-route-unsafe? fp u effects [point #f])
  (define f (observer-flight fp u effects))
  (if point
      (or (observer-crossing f (car point) (cdr point))
          (observer-crossing f (quantize-minimap (car point)) (quantize-minimap (cdr point))))
      (observer-intercept f u)))

;; Only a weapon that can see the Observer threatens the flight. Retain
;; stationary gun sites under fog but never project a hidden mobile unit.
(define (observer-flight fp u effects)
  (define x (hash-ref u 'x))
  (define y (hash-ref u 'y))
  (define scans
    (for/list ([e (in-list effects)] #:when (eq? (fp-scan-side e) 'enemy))
      (circle (hash-ref e 'x) (hash-ref e 'y) (fp-scan-radius e))))
  (define contacts
    (fp-grid-query-radius (frame-perception-enemy-all-grid fp) x y
                          (+ horizon 15.5))) ; physics: Tempest air range with margin
  (define-values (guns reveals)
    (for/fold ([guns null] [zones scans]) ([e (in-list contacts)])
      (define rec (fp-entry-unit e))
      (define type (fp-entry-sym e))
      (define fixed? (memq type SC2-STATIC-DETECTOR-SYMS))
      (define seen? (and (eqv? (hash-ref rec 'display-type 1) 1) (not (hash-ref rec 'snapshot? #f))))
      (cond
        [(or (fp-entry-hallucination? e)
             (not (or fixed? seen?))
             (< (hash-ref rec 'build-progress 1.0) 1.0)
             (and (eq? type 'photon-cannon) seen?
                  (not (hash-ref rec 'powered? (hash-ref rec 'is-powered #t))))
             (and (eq? type 'bunker) (hash-ref rec 'empty? #f)))
         (values guns zones)]
        [else
         (define (disk r) (circle (fp-entry-x e) (fp-entry-y e) r))
         (define range
           (if (and fixed? (not seen?)) 7.0 ; physics: basic Cannon, Turret and Spore range
               (enemy-aa-air-range rec)))
         (define detect (hash-ref rec 'detect-range 0.0))
         (values (if (positive? range)
                     (cons (disk (+ range FRAGILE-FLYER-AA-ARC-BUFFER-TILES)) guns)
                     guns)
                 (if (or fixed? (memq type SC2-MOBILE-DETECTOR-SYMS))
                     (cons (disk (if (and (real? detect) (positive? detect)) detect sight)) zones)
                     zones))])))
  (and (pair? guns) (pair? reveals) (flight x y guns reveals)))

;; Clip the intended segment to each reveal. An enemy gun and scan can
;; each touch a route without covering the same section of it.
(define (observer-crossing f tx ty)
  (and f
       (let* ([x (flight-x f)] [y (flight-y f)] [dx (- tx x)] [dy (- ty y)]
              [len (sqrt (+ (sqr dx) (sqr dy)))]
              [end (min horizon len)]
              [vx (if (zero? len) 1.0 (/ dx len))] [vy (if (zero? len) 0.0 (/ dy len))])
         (define (along c) (+ (* vx (- (circle-x c) x)) (* vy (- (circle-y c) y))))
         (define (span c)
           (define d (- (sqr (circle-radius c))
                        (sqr (- (* vx (- (circle-y c) y)) (* vy (- (circle-x c) x))))))
           (and (>= d 0.0) (sqrt d)))
         (for/or ([r (in-list (flight-reveals f))])
           (define half (span r))
           (and half
                (let ([lo (max 0.0 (- (along r) half))] [hi (min end (+ (along r) half))])
                  (and (<= lo hi)
                       (for/or ([g (in-list (flight-guns f))])
                         (define width (span g))
                         (define p (along g))
                         ;; Preserve a retreat already moving away from
                         ;; fire. Being stationary inside still needs help.
                         (and width (<= (- p width) hi) (>= (+ p width) lo)
                              (or (zero? len) (> lo 0.0) (> p 0.0)) g)))))))))

(define (observer-intercept f u)
  (and f
       (let ([tx (hash-ref u 'order-target-x #f)] [ty (hash-ref u 'order-target-y #f)])
         (if (and (memv (hash-ref u 'order-ability-id 0) '(16 19 23 3674)) ; physics: Move, ScanMove, Attack
                  (rational? tx) (rational? ty))
             (observer-crossing f tx ty)
             (observer-crossing f (flight-x f) (flight-y f))))))

(define (observer-clear-step f threat)
  (define x (flight-x f))
  (define y (flight-y f))
  (define dx (- x (circle-x threat)))
  (define dy (- y (circle-y threat)))
  (define away (if (and (zero? dx) (zero? dy)) 0.0 (atan dy dx)))
  (define (clamp t) (max SC2-MAP-SAFE-MIN-COORD (min SC2-MAP-SAFE-MAX-COORD t)))
  (for/or ([turn '(0 1 -1 2 -2 3 -3 4 -4)]) ; geometry: search both sides to a right angle
    (define a (+ away (* turn (/ pi 8))))
    (define tx (clamp (+ x (* sight (cos a)))))
    (define ty (clamp (+ y (* sight (sin a)))))
    (and (> (+ (sqr (- tx x)) (sqr (- ty y))) (sqr OFFSCREEN-MINIMAP-GRID-TILES))
         (not (observer-crossing f tx ty))
         (not (observer-crossing f (quantize-minimap tx) (quantize-minimap ty)))
         (cons tx ty))))
