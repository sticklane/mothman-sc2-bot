#lang racket/base
(require racket/list racket/math racket/promise
         "../perception/frame-perception.rkt"
         "../perception/worker-route.rkt"
         "../sc2-game-constants.rkt"
         (only-in "disruptor-micro.rkt" DISRUPTOR-NOVA-SPEED-PER-FRAME DISRUPTOR-NOVA-LIFETIME-FRAMES)
         (only-in "../sc2-placement.rkt" sc2-grid-pathable?))
(provide worker-escapes worker-nova-threat)

;; A stopped group can outlive its base. Judge current orders from the
;; workers' positions, even if the next mining route is still blocked.
(define (distance x y px py) (sqrt (+ (sqr (- x px)) (sqr (- y py)))))
(define (visible? e)
  (and (not (fp-entry-hallucination? e))
       (eqv? (hash-ref (fp-entry-unit e) 'display-type 1) 1)))

(define nova-blast (sc2-spell-effect-radius 'purification-nova))
(define nova-reach
  (+ nova-blast (unit-collision-radius 'drone)
     (* DISRUPTOR-NOVA-SPEED-PER-FRAME DISRUPTOR-NOVA-LIFETIME-FRAMES)))

;; Waiting for the ball to arrive can leave a packed group less than a
;; camera visit to get clear. A normal pair mining a patch can stay put.
;; A mineral walk counts only workers on the same resource in one blast.
(define (worker-nova-threat fp w)
  (and (positive? (fp-enemy-count fp 'disruptor))
       (let* ([ab (hash-ref w 'order-ability-id 0)]
              [order (sc2-canonical-order-ability ab)]
              [patch (and (eq? order 'harvest-gather) (hash-ref w 'order-target-id #f))]
              [x (hash-ref w 'x)] [y (hash-ref w 'y)]
              [caster
               (and (or (eqv? ab 0) (memq order '(move attack)) (exact-positive-integer? patch))
                    (fp-grid-nearest (frame-perception-enemy-ground-grid fp) x y nova-reach
                                     #:include-bldgs? #f
                                     #:pred (lambda (e)
                                              (and (eq? (fp-entry-sym e) 'disruptor)
                                                   (visible? e)
                                                   (not (hash-ref (fp-entry-unit e) 'snapshot? #f))))))])
         (and caster
              (> (fp-grid-count-within
                  (frame-perception-ally-ground-grid fp) x y nova-blast
                  #:include-bldgs? #f
                  #:pred (lambda (e)
                           (and (fp-entry-true-worker? e)
                                (or (not patch)
                                    (eqv? (hash-ref (fp-entry-unit e) 'order-target-id #f) patch)))))
                 SC2-WORKERS-PER-MINERAL-PATCH)
              caster))))

(define (worker-escapes fp grids workers effects returning available? proposed
                        #:coordinate [coordinate round]
                        #:patches [patches null] #:halls [halls null]
                        #:raid-pending? [raid-pending? (lambda (_) #f)])
  (define home (and (hash? grids) (hash-ref grids 'our-ground-bfs #f)))
  (define exposed? (make-worker-route-check fp home #:circles effects))
  (define blocked? (make-worker-route-check fp home #:circles effects #:weapons? #f))
  (define grid (frame-perception-enemy-all-grid fp))
  (define ht? (positive? (fp-enemy-count fp 'high-templar)))
  (define blast (sc2-spell-effect-radius 'psi-storm))
  (define reach
    (+ (sc2-spell-cast-range 'psi-storm) blast
       (* 2.14 (hash-ref (sc2-unit-combat-stats 'high-templar) 'speed)))) ; physics: caster approach during group retry
  (define stride (* 2.14 (hash-ref (sc2-unit-combat-stats 'drone) 'speed))) ; physics: travel before group retry
  (define (caster? e)
    (and (eq? (fp-entry-sym e) 'high-templar) (visible? e)
         (>= (or (hash-ref (fp-entry-unit e) 'energy #f) 0) (sc2-spell-energy 'psi-storm))))
  (define (armed? e)
    (and (visible? e) (fp-entry-combat? e) (not (fp-entry-true-worker? e))
         (sc2-unit-can-attack-ground? (fp-entry-sym e))))
  ;; A legal transfer can become unsafe long after the Gather was issued.
  ;; Leave local mining, scouts and unrelated point moves to their owners.
  (define by-tag
    (delay (for/hasheqv ([p (in-list patches)] #:when (hash? p))
             (values (hash-ref p 'id #f) p))))
  (define (gas-target tag)
    (define b (fp-ally-unit-by-tag fp tag))
    (and b (memq b (frame-perception-ally-gas-bldgs fp))
         (>= (or (hash-ref b 'build-progress #f) 1.0) SC2-BUILD-COMPLETE-PROGRESS)
         b))
  (define (near? h x y)
    (<= (distance x y (hash-ref h 'x) (hash-ref h 'y)) SC2-BASE-RESOURCE-RADIUS))
  (define breach-radius 16.0) ; physics: mineral defense breach perimeter
  ;; A local shelter can come under fire after the original evacuation
  ;; has finished. Recheck idle workers even without a pending return.
  (define (weapon-at x y)
    (define (in-range? e)
      (define sym (fp-entry-sym e))
      (and (armed? e)
           (not (hash-ref (fp-entry-unit e) 'snapshot? #f))
           (hash-has-key? SC2-UNIT-COMBAT-STATS-TABLE sym)
           (let* ([weapon (sc2-unit-combat-stats sym)]
                  [edge (- (distance x y (fp-entry-x e) (fp-entry-y e))
                           (hash-ref weapon 'radius) (unit-collision-radius 'drone))])
             (and (<= edge (hash-ref weapon 'ground-range))
                  ;; physics: a deployed tank cannot shoot inside two tiles.
                  (or (not (eq? sym 'siege-tank-sieged)) (>= edge 2.0))))))
    (fp-grid-nearest grid x y breach-radius #:include-bldgs? #f #:pred in-range?))
  (define (transfer-threat w ab x y tx ty)
    (define (nearby? e leaving?)
      ;; Long-range weapons can fire before the normal perimeter gives
      ;; the camera a full group retry to turn the transfer around.
      (and (armed? e)
           (let* ([stats (sc2-unit-combat-stats (fp-entry-sym e))]
                  [contact (+ (unit-collision-radius 'drone) (hash-ref stats 'radius))]
                  [warning (+ stride contact (hash-ref stats 'ground-range))])
             ;; The local raid planner already protects departures
             ;; against short-range fire. Do not compete for its camera.
             (and (or (not leaving?) (> warning breach-radius))
                  (<= (distance x y (fp-entry-x e) (fp-entry-y e))
                      (max breach-radius warning))))))
    (and (pair? halls)
         (or (and (real? tx) (real? ty))
             (eq? (sc2-canonical-order-ability ab) 'harvest-gather))
         (let* ([tag (and (not tx) (hash-ref w 'order-target-id #f))]
                [gas (and tag (gas-target tag))]
                [resource (or gas (and tag (hash-ref (force by-tag) tag #f)))]
                [px (or tx (and resource (hash-ref resource 'x #f)))]
                [py (or ty (and resource (hash-ref resource 'y #f)))])
           (and (real? px) (real? py)
                (for/or ([h (in-list halls)]) (near? h px py))
                ;; A Gather can still appear while an admitted raid
                ;; order takes effect. Leave urgent spell dodges independent.
                (not (raid-pending? (hash-ref w 'id)))
                ;; Identify the guard on the actual path. A nearer
                ;; enemy behind the worker can be off that path.
                (let/ec found
                  ;; A resource order identifies a remote transfer even
                  ;; before departure. Keep local miners and unrelated
                  ;; point moves under the line's existing command.
                  (define leaving?
                    (for/fold ([leaving? #f]) ([h (in-list halls)] #:when (near? h x y))
                      (when (or (not resource) (near? h px py)) (found #f))
                      #t))
                  ;; Match the approach to the blocked geyser footprint
                  ;; used when saturation issued the original order.
                  (exposed? x y px py #:gas-end (and gas 'destination)
                            #:threat? (lambda (e) (and (nearby? e leaving?) (found e))))
                  #f)))))
  ;; A Nova only deals damage on detonation. If a wall rules out every
  ;; outward exit for a worker already in the blast, let it cross that
  ;; projectile's path. Keep all other spells and terrain in the route test.
  ;; The candidate endpoints already clear every projected circle.
  (define (nova-exit x y candidates)
    (define (projectile c) (and (> (vector-length c) 6) (vector-ref c 6)))
    (define tag
      (for/or ([c (in-list effects)])
        (and (projectile c)
             (<= (distance x y (vector-ref c 0) (vector-ref c 1)) (vector-ref c 2))
             (projectile c))))
    (and tag
         (let* ([others (filter (lambda (c) (not (eqv? tag (projectile c)))) effects)]
                [guarded? (make-worker-route-check fp home #:circles others)])
           (for/fold ([best #f] [cost +inf.0] #:result best) ([p (in-list candidates)])
             (define d (distance x y (car p) (cdr p)))
             (if (and (< d cost)
                      (not (guarded? x y (car p) (cdr p) #:escaping? #t)))
                 (values p d) (values best cost))))))
  (define groups (make-hash))
  (define escapes (make-hasheqv))
  (for ([w (in-list workers)] #:when (available? w))
    (define tag (hash-ref w 'id))
    (define x (hash-ref w 'x))
    (define y (hash-ref w 'y))
    (define ab (hash-ref w 'order-ability-id 0))
    (define tx (and (eqv? ab 16) (hash-ref w 'order-target-x #f)))
    (define ty (and (eqv? ab 16) (hash-ref w 'order-target-y #f)))
    (define moving? (and (real? tx) (real? ty)))
    (define next (hash-ref proposed tag #f))
    ;; Distant closures are handled by the normal raid route planner,
    ;; which can redirect the entire group to another working base.
    (define (close-hit px py)
      (worker-route-hazard effects x y px py #:within stride))
    (define hit
      (or (and moving? (close-hit tx ty))
          (and next (or (close-hit (car next) (cdr next))
                        (close-hit (coordinate (car next)) (coordinate (cdr next)))))
          (worker-route-hazard effects x y x y)))
    (define nearby (and ht? (or moving? (eqv? ab 0) next)
                        (fp-grid-nearest grid x y reach #:pred caster?)))
    (define caster
      (and nearby
           ;; Two workers within a spell diameter can be hit together.
           (> (fp-grid-count-within (frame-perception-ally-ground-grid fp)
                                    x y (* 2.0 blast) #:pred fp-entry-true-worker?) 1)
           nearby))
    ;; Keep a coordinated evacuation together until a live hazard
    ;; crosses its route. A launcher alone only warns stragglers.
    (define urgent
      (or caster (and (not hit) (not next) (worker-nova-threat fp w))
          (and (not hit) (not next) (transfer-threat w ab x y tx ty))
          (and (hash-has-key? returning tag) (or moving? (eqv? ab 0))
               (fp-grid-nearest grid x y breach-radius #:pred armed?))))
    (define threat
      (or urgent
          (and (eqv? ab 0) (not hit) (not next) (not (raid-pending? tag))
               (not (for/or ([h (in-list halls)]) (near? h x y)))
               (weapon-at x y))))
    (when (or threat hit)
      (define hx (if hit (vector-ref hit 0) (fp-entry-x threat)))
      (define hy (if hit (vector-ref hit 1) (fp-entry-y threat)))
      (define (outward? px py)
        (and (>= (+ (* (- px x) (- x hx)) (* (- py y) (- y hy))) 0)
             (> (distance px py hx hy) (+ (distance x y hx hy) (unit-collision-radius 'drone)))
             (not (exposed? x y px py #:escaping? #t))))
      (cond
        ;; A clear flight keeps ownership until the danger passes.
        [(and moving? (outward? tx ty)) (hash-set! escapes tag #f)]
        [(and next (outward? (car next) (cdr next))
              (outward? (coordinate (car next)) (coordinate (cdr next)))) (void)]
        [else
         (define flight (and hit (> (vector-length hit) 5) (vector-ref hit 5)))
         (hash-update! groups (list hx hy flight (not (or urgent hit)))
                       (lambda (ws) (cons w ws)) null)])))
  (for ([(key ws) (in-hash groups)])
    (define center (cons (first key) (second key)))
    (define flight (third key))
    (define shelter? (fourth key))
    (define-values (cx cy) (worker-group-origin home ws))
    ;; Between overlapping projections, a radial step toward either end
    ;; crosses another circle. Try leaving perpendicular to the path first.
    (define ax (if flight (car flight) (- cx (car center))))
    (define ay (if flight (cdr flight) (- cy (cdr center))))
    (define angle (if (and (zero? ax) (zero? ay)) 0.0 (atan ay ax)))
    ;; Both flanks can share destinations. At a cliff, try shorter
    ;; steps and the other flank before abandoning a blocked direction.
    ;; Use the same legal point before and after camera fixation.
    (define (options sign)
      ;; A short dodge can leave a stopped worker under the same gun.
      ;; Prefer a shared outward move, checking the rounded endpoint too.
      (for*/list ([turn (in-list (cond [flight '(2 1 0 -2 -1 3 -3 4)]
                                       [shelter? '(0 1 -1 2 -2)]
                                       [else '(1 0 2 -1 -2 3 -3 4)]))]
                  [r (in-list (if shelter? (list SC2-BASE-RESOURCE-RADIUS stride)
                                  (list (* 4.0 blast) (* 3.0 blast) (* 2.0 blast))))]
                  #:do [(define a (+ angle (* sign turn (/ pi 4))))
                        (define px (coordinate (+ cx (* r (cos a)))))
                        (define py (coordinate (+ cy (* r (sin a)))))]
                  #:when (and (sc2-grid-pathable? grids px py)
                              (or (not home) (rational? (home px py)))
                              (not (worker-route-hazard effects px py px py))
                              (not (and shelter? (weapon-at px py)))))
        (cons px py)))
    (define left (options 1))
    (define right (options -1))
    (for ([w (in-list ws)])
      (define x (hash-ref w 'x))
      (define y (hash-ref w 'y))
      (define candidates (if (< (* ax (- y cy)) (* ay (- x cx))) right left))
      (define (away? p)
        (>= (+ (* (- (car p) x) (- x (car center)))
               (* (- (cdr p) y) (- y (cdr center)))) 0))
      (define dst
        (for/or ([p (in-list candidates)])
          (and (> (distance (car p) (cdr p) (car center) (cdr center))
                  (distance x y (car center) (cdr center)))
               (not (worker-route-hazard effects x y (car p) (cdr p)))
               (not (exposed? x y (car p) (cdr p) #:escaping? #t)) p)))
      ;; In a crossfire there may be no exit clear of all weapons.
      ;; Prefer leaving live area damage over walking through its center.
      (define exit
        (or dst
            (and (worker-route-hazard effects x y x y)
                 (for/or ([p (in-list candidates)])
                   (and (away? p)
                        (not (worker-route-hazard effects x y (car p) (cdr p)))
                        (not (blocked? x y (car p) (cdr p)))
                        p)))
            (nova-exit x y candidates)))
      ;; Never reinstate an unsafe group order for a trapped member.
      (define tag (hash-ref w 'id))
      (define next (hash-ref proposed tag #f))
      (when (or exit (and next (or (worker-route-hazard effects x y (car next) (cdr next))
                                   (worker-route-hazard effects x y (coordinate (car next))
                                                        (coordinate (cdr next))))))
        (hash-set! escapes tag exit))))
  escapes)
