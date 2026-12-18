#lang racket/base

(require racket/math
         "../sc2-game-constants.rkt"
         "../perception/frame-perception.rkt")

(provide unanswered-aircraft? air-raid-shelter tower-protects-workers?
         (rename-out [unrevealed? aircraft-unrevealed?]))

(define (active-air-tower? e)
  (define s (fp-entry-sym e))
  (define u (fp-entry-unit e))
  (and (memq s '(missile-turret photon-cannon spore-crawler))
       (not (fp-entry-hallucination? e))
       (>= (hash-ref u 'build-progress 1.0) SC2-BUILD-COMPLETE-PROGRESS)
       (not (eq? (hash-ref u 'type (hash-ref u 'unit-type #f)) 'spore-crawler-uprooted))
       (or (not (eq? s 'photon-cannon))
           (hash-ref u 'powered? (hash-ref u 'is-powered #t)))))

(define (unrevealed? e x y detected-at?)
  (define cloak (hash-ref e 'cloak (hash-ref e 'cloak-state #f)))
  (or (memq cloak '(1 cloaked)) ; sc2-constant: Cloaked, unlike CloakedDetected
      (hash-ref e 'is-shimmer? #f)
      (and (not (memq cloak '(2 cloaked-detected)))
           (or (hash-ref e 'cloaked #f) (hash-ref e 'is-cloaked #f))
           (not (detected-at? x y)))))

;; Measure return fire at the attacker. A Bunker needs a passenger
;; with an air weapon before it can cover anyone. If a worker needs
;; sustained cover, require a static defense covering both positions.
(define (unanswered-aircraft? fp e x y er
                              #:cover-worker [worker #f]
                              #:detected-at? [detected-at? (lambda (x y) #f)])
  (or (unrevealed? e x y detected-at?)
      (not
       (fp-grid-ormap-within
        (frame-perception-ally-all-grid fp) x y
        16.0 ; physics: covers long-range AA plus both collision radii
        (lambda (d d2)
          (define ds (fp-entry-sym d))
          (define u (fp-entry-unit d))
          (and (sc2-unit-can-attack-air? ds)
               (cond
                 [(memq ds '(missile-turret photon-cannon spore-crawler))
                  (active-air-tower? d)]
                 [else
                  (and (not worker)
                       (not (fp-entry-hallucination? d))
                       (>= (hash-ref u 'build-progress 1.0) SC2-BUILD-COMPLETE-PROGRESS)
                       (or (not (eq? ds 'bunker))
                           (for/or ([p (in-list (hash-ref u 'passengers '()))])
                             (and (hash? p) (sc2-unit-can-attack-air? (hash-ref p 'type #f))))))])
               (let ([reach (+ (unit-collision-radius ds)
                               (hash-ref (sc2-unit-combat-stats ds) 'air-range))])
                 (and (<= d2 (sqr (+ er reach)))
                      (or (not worker)
                          (<= (+ (sqr (- (fp-entry-x d) (hash-ref worker 'x)))
                                 (sqr (- (fp-entry-y d) (hash-ref worker 'y))))
                              (sqr reach)))))))))))

(define (tower-protects-workers? fp tower enemy d2 px py)
  ;; Only ignore an aircraft the tower can shoot while the workers
  ;; remain outside the aircraft's ground range.
  (define es (fp-entry-sym enemy))
  (define ts (fp-entry-sym tower))
  (define u (fp-entry-unit enemy))
  (and (fp-entry-air? enemy)
       (not (unrevealed? u (fp-entry-x enemy) (fp-entry-y enemy) (lambda (_x _y) #f)))
       (hash-has-key? SC2-UNIT-COMBAT-STATS-TABLE es)
       (sc2-unit-can-attack-ground? es)
       (let* ([stats (sc2-unit-combat-stats es)]
              [er (unit-collision-radius es)]
              ;; All three workers share the same collision radius.
              [fire (+ er (hash-ref stats 'ground-range) (unit-collision-radius 'drone))]
              [cover (+ er (unit-collision-radius ts)
                        (hash-ref (sc2-unit-combat-stats ts) 'air-range))])
         (and (zero? (hash-ref stats 'splash-radius))
              (> d2 (sqr fire))
              (<= (+ (sqr (- (fp-entry-x tower) (fp-entry-x enemy)))
                     (sqr (- (fp-entry-y tower) (fp-entry-y enemy))))
                  (sqr cover))
              ;; A worker close enough to stop can still be on the exposed
              ;; edge of a spread-out group. Do not hold that group here.
              (not (fp-grid-ormap-within
                    (frame-perception-ally-ground-grid fp) px py
                    4.0 ; physics: group MOVE arrival radius
                    (lambda (w _)
                      (and (fp-entry-true-worker? w)
                           (<= (+ (sqr (- (fp-entry-x w) (fp-entry-x enemy)))
                                  (sqr (- (fp-entry-y w) (fp-entry-y enemy))))
                               (sqr fire))))
                    #:include-bldgs? #f))))))

(define (clear-of-buildings? fp x y)
  ;; Terrain pathing alone does not include newly placed structures.
  (define clearance (unit-collision-radius 'drone))
  (define half-width (unit-collision-radius 'command-center))
  (not (fp-grid-ormap-within
        (frame-perception-ally-all-grid fp) x y
        (* (sqrt 2.0) (+ half-width clearance)) ; physics: largest building corner
        (lambda (b _)
          (and (fp-entry-bldg? b) (not (fp-entry-air? b))
               (< (max (abs (- x (fp-entry-x b))) (abs (- y (fp-entry-y b))))
                  (+ clearance (unit-collision-radius (fp-entry-sym b)))))))))

;; In an air chase an undefended expansion can leave the entire line in
;; the open. Look for a short exit behind a detector with enough reach
;; to shoot back. The caller owns terrain, hazards and route checks.
(define (air-raid-shelter fp sx sy rx ry contacts unit-sym safe?
                          #:held-exit [held-exit (lambda (_) #f)])
  (define raiders (map unit-sym contacts))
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
            (when (and (active-air-tower? e)
                       (> (hash-ref (sc2-unit-combat-stats s) 'air-range) longest))
              (define tx (fp-entry-x e))
              (define ty (fp-entry-y e))
              (define dx (- tx rx))
              (define dy (- ty ry))
              (define d (sqrt (+ (sqr dx) (sqr dy))))
              (when (positive? d)
                (define ux (/ dx d))
                (define uy (/ dy d))
                (define (usable? x y)
                  (and (< (+ (sqr (- x sx)) (sqr (- y sy))) best-d2)
                       (safe? x y e)
                       (clear-of-buildings? fp x y)))
                (define (accept! x y)
                  (set! best (cons x y))
                  (set! best-d2 (+ (sqr (- x sx)) (sqr (- y sy))))
                  #t)
                (define (try-stop forward [side 0.0])
                  (define x (+ tx (* forward ux) (* side uy)))
                  (define y (+ ty (* forward uy) (* side (- ux))))
                  (and (usable? x y) (accept! x y)))
                (define near 2.0) ; physics: clearance behind a 2x2 building
                (define deep (+ near 4.0)) ; physics: group MOVE arrival radius
                ;; A group beside a tower may already be a little behind it.
                ;; Once the tower is between the group and the pursuer, let
                ;; the group keep fleeing if the near stop is under fire.
                (define forward (+ (* ux (- sx tx)) (* uy (- sy ty))))
                (define lateral (- (* uy (- sx tx)) (* ux (- sy ty))))
                ;; A deeper stop can put a cloaked attacker outside the
                ;; destination hazard query. Verify return fire at the source.
                (define range (hash-ref (sc2-unit-combat-stats s) 'air-range))
                (define (all-in-range?)
                  (for/and ([a (in-list contacts)] [sym (in-list raiders)])
                    (define ax (hash-ref a 'x #f))
                    (define ay (hash-ref a 'y #f))
                    (and (real? ax) (real? ay)
                         (not (unrevealed? a ax ay (lambda (_x _y) #f)))
                         (<= (+ (sqr (- ax tx)) (sqr (- ay ty)))
                             (sqr (+ range (unit-collision-radius s) (unit-collision-radius sym)))))))
                (define (try-pair ahead across)
                  ;; Test both sides so the nearer safe one wins.
                  (define left? (try-stop ahead across))
                  (define right? (try-stop ahead (- across)))
                  (or left? right?))
                ;; Recheck a confirmed stop before rotating the search with
                ;; the aircraft. Keep the worker behind the tower and wholly
                ;; inside its reach, even if the nearest spoke has changed.
                (define outer (- (+ range (unit-collision-radius s))
                                 (unit-collision-radius 'drone)))
                (define held
                  (and (all-in-range?)
                       (held-exit
                        (lambda (x y)
                          (and (positive? (+ (* ux (- x tx)) (* uy (- y ty))))
                               (<= (+ (sqr (- x tx)) (sqr (- y ty))) (sqr outer))
                               (usable? x y))))))
                (define (try-outer-arc)
                  (or (try-stop outer)
                      (for/or ([angle (in-list (list (/ pi 16.0) (/ pi 8.0)))])
                        (try-pair (* outer (cos angle)) (* outer (sin angle))))))
                (unless (or (and held (accept! (car held) (cdr held))) (try-stop near))
                  (when (and (or (<= forward 0.0) (> (abs lateral) forward))
                             (<= deep range)
                             (all-in-range?))
                    (define leg (/ deep (sqrt 2.0))) ; physics: diagonal projection
                    (define half-angle (/ pi 8.0)) ; physics: bisect the diagonal
                    (or (try-stop deep)
                        (try-pair leg leg)
                        (try-pair (* range (cos half-angle)) (* range (sin half-angle)))
                        (try-outer-arc))))))))
         best)))
