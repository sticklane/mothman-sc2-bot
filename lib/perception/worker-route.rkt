#lang racket/base

(require "frame-perception.rkt"
         "ground-detour.rkt"
         (only-in "../sc2-ground-distance.rkt" sc2-ground-bfs?)
         "../sc2-game-constants.rkt")

(provide worker-siege-zones worker-closing? raider-speed worker-route-hazard worker-group-origin worker-route-exposed? make-worker-route-check melee-blocks-repair?
         armed-cannon? cannon-worker-range air-only-weapons?)

;; A flight can threaten buildings or other aircraft without firing on
;; miners. Keep transports, casters and mines eligible for hazard checks.
(define (air-only-weapons? sym)
  (and (sc2-unit-can-attack-air? sym) (not (sc2-unit-can-attack-ground? sym))))

;; A clear destination can still put a whole mineral line under fire.
;; Check each segment against the threats visible on this frame.
(define worker-radius (hash-ref (sc2-unit-combat-stats 'drone) 'radius))

(define (raider-speed e sym stats)
  (define speed (hash-ref stats 'speed))
  (define buffs (hash-ref e 'buffs '()))
  ;; Only project Stim while the buff is visible on this unit.
  (if (and (list? buffs)
           (case sym
             [(marine) (memq 'stimpack buffs)]
             [(marauder) (memq 'stimpack-marauder buffs)]
             [else #f]))
      (* speed 1.5) ; physics: Stim increases movement speed by 50%
      speed))

(define worker-speed (hash-ref (sc2-unit-combat-stats 'drone) 'speed))
(define forecast-sec 2.0) ; physics: short crossing before the next group move retry

;; Test closest approach in relative coordinates. Carry elapsed travel
;; through terrain corners. A miner and raider visiting a point at
;; different times do not necessarily meet there.
(define (intercept? fp entry stats ex ey dx dy len traveled reach)
  (define start (/ traveled worker-speed))
  (and (< start forecast-sec)
       (not (fp-entry-bldg? entry))
       (let ([motion (hash-ref (frame-perception-enemy-motion fp) (fp-entry-tag entry) #f)])
         (and motion
              (let* ([dt (/ (fp-motion-loops motion) SC2-FASTER-FPS)]
                     [mx (fp-motion-dx motion)]
                     [my (fp-motion-dy motion)]
                     [dist (sqrt (+ (* mx mx) (* my my)))]
                     [speed (raider-speed (fp-entry-unit entry) (fp-entry-sym entry) stats)])
                ;; Discard stale samples and jumps. Allow small collision
                ;; displacements but never extrapolate above movement speed.
                (and (<= (* dt worker-speed) 1.0) ; physics: one worker tile between samples
                     (> speed 0.0)
                     (<= dist (+ (* speed dt) (hash-ref stats 'radius)))
                     (let* ([scale (min (/ 1.0 dt) (/ speed dist))]
                            [vx (* mx scale)] [vy (* my scale)]
                            [x (+ ex (* vx start))] [y (+ ey (* vy start))]
                            [rx (- vx (* worker-speed (/ dx len)))]
                            [ry (- vy (* worker-speed (/ dy len)))]
                            [v2 (+ (* rx rx) (* ry ry))]
                            [t (if (zero? v2) 0.0
                                   (min (- forecast-sec start) (/ len worker-speed)
                                        (max 0.0 (/ (- (+ (* x rx) (* y ry))) v2))))]
                            [px (+ x (* rx t))] [py (+ y (* ry t))])
                       (<= (+ (* px px) (* py py)) (* reach reach)))))))))

;; Use the same motion sample, speed cap and horizon as a moving
;; crossing. Here the scout is the fixed point the pursuer is aiming at.
(define (worker-closing? fp e x y)
  (define motion (hash-ref (frame-perception-enemy-motion fp) (fp-entry-tag e) #f))
  (define dx (- (fp-entry-x e) x))
  (define dy (- (fp-entry-y e) y))
  (and motion (fp-entry-true-worker? e)
       (let* ([stats (sc2-unit-combat-stats (fp-entry-sym e))]
              [dt (/ (fp-motion-loops motion) SC2-FASTER-FPS)]
              [advance (- (+ (* dx (fp-motion-dx motion)) (* dy (fp-motion-dy motion))))]
              [stride (* (hash-ref stats 'speed) dt)])
         ;; Mineral shuttles often turn toward the scout as they slow
         ;; down. Require the forward speed of a direct pursuit within
         ;; 30 degrees of the scout (cosine squared is 3/4).
         (and (> advance 0.0)
              (>= (* advance advance)
                  (* 0.75 stride stride (+ (* dx dx) (* dy dy)))) ; geometry: projected speed
              (intercept? fp e stats dx dy 0.0 0.0 (* forecast-sec worker-speed) 0.0
                          (+ worker-radius (hash-ref stats 'radius)
                             (hash-ref stats 'ground-range)))))))

;; Match the two-second deployment window in the combat simulator.
;; Workers can pass a mobile mine before its weapon comes online.
(define mine-deploy-distance
  (* 2.0 worker-speed)) ; physics: travel while burrowing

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

;; A group can straddle a geyser or cliff. The detour finder cannot
;; take a first step there. Anchor a shared move at the nearest reachable
;; member so a distant straggler cannot veto every exit for the group.
(define (worker-group-origin home workers)
  (define-values (cx cy)
    (for/fold ([x 0.0] [y 0.0] [n 0]
               #:result (values (/ x n) (/ y n))) ([w (in-list workers)])
      (values (+ x (hash-ref w 'x)) (+ y (hash-ref w 'y)) (add1 n))))
  (if (or (not (sc2-ground-bfs? home)) (rational? (home cx cy)))
      (values cx cy)
      (for/fold ([x cx] [y cy] [best +inf.0] [tag +inf.0]
                 #:result (values x y)) ([w (in-list workers)])
        (define wx (hash-ref w 'x))
        (define wy (hash-ref w 'y))
        (define dx (- wx cx))
        (define dy (- wy cy))
        (define d (+ (* dx dx) (* dy dy)))
        (define id (hash-ref w 'id 0))
        (if (and (or (< d best) (and (= d best) (< id tag))) (rational? (home wx wy)))
            (values wx wy d id)
            (values x y best tag)))))

(define siege (sc2-unit-combat-stats 'siege-tank-sieged))
(define siege-reach (+ worker-radius (hash-ref siege 'radius) (hash-ref siege 'ground-range)))
(define siege-memory
  (SC2-SECONDS->FRAMES (* 2 (hash-ref siege 'weapon-period)))) ; physics: two missed volleys

;; Only the world model owns remembered positions. A brief loss of
;; sight cannot reopen a crossing. Never add a target to the visible grid.
(define (worker-siege-zones hidden frame)
  (for/list ([u (in-list hidden)]
             #:when (<= 1 (- frame (hash-ref u 'last-seen-frame)) siege-memory))
    (vector (hash-ref u 'x) (hash-ref u 'y) siege-reach)))

;; Each live circle supplies its center, damage radius and worker buffer.
;; A worker already inside the buffer may leave along an outward segment.
(define (worker-route-hazard circles sx sy tx ty #:within [within #f] #:approach-only? [approach-only? #f])
  (define dx (- tx sx))
  (define dy (- ty sy))
  (define len2 (+ (* dx dx) (* dy dy)))
  (for/or ([c (in-list circles)])
    (define x (- (vector-ref c 0) sx))
    (define y (- (vector-ref c 1) sy))
    ;; Saturation receives compact patch circles with one clearance.
    (define r (vector-ref c (if (= (vector-length c) 3) 2 3)))
    (define dot (+ (* dx x) (* dy y)))
    (define t (if (positive? len2) (min 1.0 (max 0.0 (/ dot len2))) 0.0))
    (define ax (- x (* t dx)))
    (define ay (- y (* t dy)))
    (and (or (not approach-only?) (positive? dot))
         (or (not within) (<= (+ (* x x) (* y y)) (* (+ r within) (+ r within))))
         (<= (+ (* ax ax) (* ay ay)) (* r r))
         (or (<= (+ (* (- x dx) (- x dx)) (* (- y dy) (- y dy))) (* r r))
             (and (positive? dot)
                  ;; A rounded lateral click can approach one of two
                  ;; overlapping samples while leaving the whole path.
                  ;; Only allow this from inside the warning, moving
                  ;; out on the same side, clear of the entire lane.
                  (not (and (> (vector-length c) 5)
                            (vector-ref c 5)
                            (<= (+ (* x x) (* y y)) (* r r))
                            (let* ([axis (vector-ref c 5)]
                                   [vx (car axis)] [vy (cdr axis)]
                                   [side (- (* vy x) (* vx y))]
                                   [across (- (* vx dy) (* vy dx))])
                              (and (>= (* side across) 0)
                                   (> (abs across) (abs (+ (* vx dx) (* vy dy))))
                                   (> (abs (+ side across)) r)))))))
         c)))

;; Re-evaluate live threats on every segment, even when both endpoints
;; are away from the starting base. Carry deployment time across turns.
(define weapon-envelope 17.0) ; physics: long-range raid envelope including unit radii

(define (make-worker-route-check fp home #:circles [circles null] #:weapons? [weapons? #t]
                                 #:siege-zones [zones null])
  (define (hall? x y)
    (fp-grid-ormap-within
     (frame-perception-ally-all-grid fp) (+ x 0.5) (+ y 0.5) 0.75 ; physics: center of tile
     (lambda (e _)
       (and (fp-entry-bldg? e) (not (fp-entry-air? e))
            (memq (fp-entry-sym e) SC2-TOWNHALL-STRUCTURE-SYMS)))))
  ;; A worker inside the last known range can still leave, including
  ;; a short outward step. Recheck at every turn of the terrain route.
  (define (siege-risk? x y tx ty)
    (and (pair? zones) weapons?
         (worker-route-hazard zones x y tx ty #:approach-only? #t) #t))
  ;; A miner tests several nearby patches from the same position. A
  ;; segment no longer than the weapon envelope can only encounter
  ;; enemies within twice that radius of its start. Cache that empty
  ;; search for this frame only. Still check every bend and hazard.
  (define last-x #f)
  (define last-y #f)
  (define clear? #f)
  (define (weapon-risk? x y tx ty traveled corner? threat? workers? escaping?)
    (define dx (- tx x))
    (define dy (- ty y))
    (define short? (<= (+ (* dx dx) (* dy dy)) (* weapon-envelope weapon-envelope)))
    (when (and short? (not (and (eqv? x last-x) (eqv? y last-y))))
      (set! last-x x)
      (set! last-y y)
      (set! clear?
            (not (fp-grid-ormap-within (frame-perception-enemy-all-grid fp)
                                       x y (+ weapon-envelope weapon-envelope)
                                       (lambda (_e _d2) #t)))))
    (and (not (and short? clear?))
         (segment-exposed? fp x y tx ty traveled corner? threat? workers? escaping?)))
  (define corners (and fp (make-ground-detour home hall?)))
  (lambda (sx sy tx ty #:include-workers? [include-workers? #f] #:escaping? [escaping? #f]
                       #:gas-end [gas-end #f] #:threat? [threat? #f])
    (let loop ([x sx] [y sy] [pts (and corners (corners sx sy tx ty #:gas-end gas-end))]
               [traveled 0.0])
      (cond
        [(eq? pts 'unreachable) #t]
        [(pair? pts)
         (define p (car pts))
         (define dx (- (car p) x))
         (define dy (- (cdr p) y))
         (or (siege-risk? x y (car p) (cdr p))
             (and (pair? circles) (worker-route-hazard circles x y (car p) (cdr p)))
             (and weapons? (weapon-risk? x y (car p) (cdr p) traveled #t threat? include-workers? (and escaping? (= x sx) (= y sy))))
             (loop (car p) (cdr p) (cdr pts)
                   (+ traveled (sqrt (+ (* dx dx) (* dy dy))))))]
        [else (or (siege-risk? x y tx ty)
                  (and (pair? circles) (worker-route-hazard circles x y tx ty))
                  (and weapons? (weapon-risk? x y tx ty traveled #f threat? include-workers? (and escaping? (= x sx) (= y sy)))))]))))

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
  (segment-exposed? fp sx sy tx ty 0.0 #f threat? include-workers?))

(define (segment-exposed? fp sx sy tx ty traveled corner? threat? include-workers? [escaping? #f])
  (define dx (- tx sx))
  (define dy (- ty sy))
  (define len2 (+ (* dx dx) (* dy dy)))
  (define len (sqrt len2))
  (define remaining (max 0.0 (- mine-deploy-distance traveled)))
  (and (> len2 0.0)
       (fp-grid-ormap-within
        (frame-perception-enemy-all-grid fp)
        (* 0.5 (+ sx tx)) (* 0.5 (+ sy ty))
        (+ (* 0.5 len) weapon-envelope)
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
               (<= separation2 (* weapon-envelope weapon-envelope))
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
               (let* ([stats (sc2-unit-combat-stats sym)]
                      [contact (+ worker-radius (hash-ref stats 'radius))]
                      ;; A Baneling can detonate beside a mineral walk
                      ;; without ever reaching a worker in the group.
                      [reach (if (memq sym '(baneling baneling-burrowed))
                                 (+ worker-radius (hash-ref stats 'splash-radius))
                                 (+ contact (hash-ref stats 'ground-range)))])
                 ;; A flier already directly overhead cannot body-block the
                 ;; exit. Allow the workers to run out from under it.
                 (and (or (<= separation2 (* reach reach))
                          (and (not deploying?)
                               (intercept? fp entry stats ex ey dx dy len traveled reach)))
                      (not (and (fp-entry-air? entry)
                                (> len2 (* reach reach))
                                (or (<= (+ (* ex ex) (* ey ey)) (* contact contact))
                                    ;; An escaping worker beside the flier may
                                    ;; need to pass it by less than one body
                                    ;; length. Only allow this on the first
                                    ;; segment and when leaving its range.
                                    (and escaping?
                                         (<= (+ (* ex ex) (* ey ey)) (* reach reach))
                                         (<= (* dot dot) (* len2 contact contact))
                                         (> (+ (* (- ex dx) (- ex dx)) (* (- ey dy) (- ey dy)))
                                            (* reach reach))))))))
               ;; Report only enemies that can hit this segment.
               (or (not threat?) (threat? entry)))))))
