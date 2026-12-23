#lang racket/base

(require racket/math
         (only-in "../sc2-pathing.rkt" grid-cell-positive?)
         (only-in "../sc2-ground-distance.rkt" make-distance-sweep)
         racket/flonum
         "../perception/frame-perception.rkt"
         "../sc2-game-constants.rkt")

(provide clear-kite-step? covered-kite-waypoint withdrawal-step retreat-waypoint swarm-kite-waypoint
         artillery-exit ground-march-step walkable-segment?
         OFFSCREEN-MINIMAP-GRID-TILES VIEWPORT-EDGE-STEP-TILES quantize-minimap)

(define OFFSCREEN-MINIMAP-GRID-TILES 3.0)  ; pro-data: 3.0t minimap click coordinate quantization
(define VIEWPORT-EDGE-STEP-TILES 7.5)      ; physics: 7.5t in-viewport step vector when minimap cd is active
(define (quantize-minimap v)
  (flmax SC2-MAP-SAFE-MIN-COORD
         (flmin SC2-MAP-SAFE-MAX-COORD
                (fl* OFFSCREEN-MINIMAP-GRID-TILES
                     (flround (fl/ v OFFSCREEN-MINIMAP-GRID-TILES))))))

;; Try the least deviation from the existing retreat direction first. A
;; head-on obstruction needs a lateral step, sometimes a little farther
;; back to clear the leading edge after the minimap click is rounded.
(define (side-turns limit)
  (for*/list ([i (in-range 1 limit)] [sign '(1 -1)])
    (define angle (* sign i (/ pi 8))) ; geometry: 16 compass directions
    (cons (cos angle) (sin angle))))

(define turns (side-turns 7))
(define kite-turns (append (list (cons 1.0 0.0)) (side-turns 8) (list (cons -1.0 0.0))))

(define (visible? e)
  (and (not (fp-entry-hallucination? e))
       (eqv? (hash-ref (fp-entry-unit e) 'display-type 1) 1)))

;; The generic attack predicate assumes unknown units can shoot.
;; Require known ground damage before changing a retreat order.
(define (ground-threat? e)
  (define sym (fp-entry-sym e))
  (and (hash-has-key? SC2-UNIT-COMBAT-STATS-TABLE sym)
       (sc2-unit-can-attack-ground? sym)))

(define lane-radius 6.0) ; physics: Ravager range on either side of the route
(define group-size 3) ; governor-param: ignore a scout or a pair

(define (ahead p vx vy) (+ (* (car p) vx) (* (cdr p) vy)))

;; Discard any snapped segment that cuts too close to a second group.
;; Against melee, score the smallest fraction of our speed directed
;; away from a nearby pursuer. A tangent scores zero.
(define (opening-speed foes vx vy stride2 pursuit?)
  (define len2 (+ (sqr vx) (sqr vy)))
  (and (> len2 0.0)
       (for/fold ([worst 1.0]) ([p (in-list foes)] #:break (not worst))
         (define dot (ahead p vx vy))
         (define t (min 1.0 (max 0.0 (/ dot len2))))
         (define before (+ (sqr (car p)) (sqr (cdr p))))
         (define closest (+ (sqr (- (car p) (* t vx))) (sqr (- (cdr p) (* t vy)))))
         (and (>= closest (min before stride2))
              (if (and pursuit? (< 0.0 before stride2))
                  (min worst (/ (- dot) (sqrt (* len2 before))))
                  worst)))))

(define rear-pocket-radius 5.0) ; physics: same rear muster as the operation controller

;; A short detour toward a distant hall can lead into a pocket against
;; the map edge. Prefer the sheltered side of a reachable local hall.
;; Score the actual minimap click so both camera paths share the decision.
(define (nearby-shelter fp x y horizon foes clear?)
  (define (separation vx vy)
    (for/fold ([d2 +inf.0]) ([p (in-list foes)])
      (min d2 (+ (sqr (- (car p) vx)) (sqr (- (cdr p) vy))))))
  (define before (separation 0.0 0.0))
  (for*/fold ([best #f] [score before] #:result best)
             ([th (in-list (fp-grid-query-radius (frame-perception-ally-all-grid fp) x y horizon))]
              #:when (fp-entry-ready-dropoff? th)
              #:do [(define hx (fp-entry-x th)) (define hy (fp-entry-y th))
                    (define cover (separation (- hx x) (- hy y)))]
              #:when (> cover (sqr lane-radius))
              [dir (in-list kite-turns)])
    (define px (quantize-minimap (+ hx (* rear-pocket-radius (car dir)))))
    (define py (quantize-minimap (+ hy (* rear-pocket-radius (cdr dir)))))
    (define vx (- px x))
    (define vy (- py y))
    (define d2 (separation vx vy))
    (if (and (> d2 score) (> d2 cover)
             (<= (+ (sqr vx) (sqr vy)) (sqr horizon))
             (>= (max (abs (- px hx)) (abs (- py hy))) 3.0) ; physics: clear the 5x5 footprint
             (clear? vx vy before))
        (values (cons px py) d2)
        (values best score))))

;; During a breach, an apparently clear base can be on the far side of
;; the attackers. Check the approach before the squad uses that anchor.
;; A distant click across a cliff can send SC2 pathing back into the fight.
(define (withdrawal-step fp x y tx ty)
  (define walk (frame-perception-pathing-ref fp))
  (define stride VIEWPORT-EDGE-STEP-TILES)
  (define horizon (* 2.0 stride)) ; geometry: check the next two steps
  (define dx (- tx x))
  (define dy (- ty y))
  (define distance (sqrt (+ (sqr dx) (sqr dy))))
  (define snap quantize-minimap)
  (and walk (>= distance stride)
       (let ()
         (define foes
           (for/list ([e (in-list (fp-grid-query-radius (frame-perception-enemy-all-grid fp)
                                                       x y (+ horizon lane-radius)))]
                      #:when (and (visible? e) (ground-threat? e)
                                  (or (fp-entry-combat? e) (fp-entry-bldg? e))))
             (cons (- (fp-entry-x e) x) (- (fp-entry-y e) y))))
         (define (clear? vx vy clearance2)
           (and (opening-speed foes vx vy clearance2 #f)
                (walkable-segment? walk x y vx vy)))
         (define scale (min 1.0 (/ horizon distance)))
         ;; Reserve room to turn at the end of the two-step approach.
         ;; A clear point just short of a cliff is still a dead end.
         (define runway (min 1.0 (/ (+ horizon lane-radius) distance)))
         (and (>= (length foes) group-size)
              (not (and (opening-speed foes (* scale dx) (* scale dy) (sqr lane-radius) #f)
                        (walkable-segment? walk x y (* runway dx) (* runway dy))))
              (or (and (> distance horizon)
                       (nearby-shelter fp x y horizon foes clear?))
                  ;; Keep the nearest safe heading, including a shorter step
                  ;; when the defenders are backed against a cliff.
                  (let ([ux (/ dx distance)] [uy (/ dy distance)]
                        ;; A detour must preserve the nearest enemy's separation.
                        [clearance2 (for/fold ([best (sqr horizon)]) ([p (in-list foes)])
                                      (min best (+ (sqr (car p)) (sqr (cdr p)))))])
                    (for*/or ([radius (in-list (list stride (* 0.5 stride)))]
                              [turn (in-list kite-turns)])
                      (define px (snap (+ x (* radius (- (* ux (car turn)) (* uy (cdr turn)))))))
                      (define py (snap (+ y (* radius (+ (* uy (car turn)) (* ux (cdr turn)))))))
                      (and (clear? (- px x) (- py y) clearance2) (cons px py)))))))))

;; Sample the actual click after rounding, including the destination.
(define (walkable-segment? walk x y dx dy)
  (define n (max 1 (exact-ceiling (* 2.0 (max (abs dx) (abs dy)))))) ; geometry: half-tile steps
  (for/and ([i (in-range 1 (add1 n))])
    (define t (/ (exact->inexact i) n))
    (define ix (exact-floor (+ x (* dx t))))
    (define iy (exact-floor (+ y (* dy t))))
    (and (>= ix 0) (>= iy 0) (grid-cell-positive? (walk ix iy)))))

(define march-fields (make-weak-hasheq))

;; The wire adapter shares a static pathing accessor for the match.
;; Keep only its most recent objective. A moving local goal can alternate
;; between two ramps as units bunch up against a cliff.
(define (march-field walk tx ty)
  (define x (exact-floor tx))
  (define y (exact-floor ty))
  (define last (hash-ref march-fields walk #f))
  (cond
    [(and last (= x (vector-ref last 0)) (= y (vector-ref last 1))) (vector-ref last 2)]
    [else
     (define size (add1 (exact-ceiling SC2-MAP-SAFE-MAX-COORD)))
     (define (index i j) (+ i (* size j)))
     (define terrain (make-bytes (* size size)))
     (for* ([j (in-range size)] [i (in-range size)]
            #:when (grid-cell-positive? (walk i j)))
       (bytes-set! terrain (index i j) 1))
     ;; A building can cover the objective. Start at the first open
     ;; perimeter, never beyond it, even if that edge is disconnected.
     (define seeds
       (for/or ([r (in-range 4)]) ; physics: center through edge of a 5x5 town hall
         (define cells
           (for*/list ([i (in-range (- x r) (+ x r 1))]
                       [j (in-range (- y r) (+ y r 1))]
                       #:when (and (<= 0 i) (< i size) (<= 0 j) (< j size)
                                   (= r (max (abs (- i x)) (abs (- j y))))
                                   (= (bytes-ref terrain (index i j)) 1)))
             (index i j)))
         (and (pair? cells) cells)))
     (define-values (field fill!) (make-distance-sweep size size terrain (or seeds '())))
     (fill! #f)
     (hash-set! march-fields walk (vector x y field))
     field]))

;; Keep an unobstructed march unchanged. For a blocked step, choose a
;; walkable line inside the leash that shortens the ground trip.
(define (ground-march-step walk x y tx ty px py)
  (define leash 9.0) ; physics: convoy leash after minimap rounding
  (define (cells a)
    (in-range (quantize-minimap (- a leash))
              (add1 (min (+ a leash) SC2-MAP-SAFE-MAX-COORD))
              OFFSCREEN-MINIMAP-GRID-TILES))
  (and walk
       (not (and (walkable-segment? walk x y (- px x) (- py y))
                 (walkable-segment? walk x y (- (quantize-minimap px) x)
                                            (- (quantize-minimap py) y))))
       (let ([field (march-field walk tx ty)])
         (for*/fold ([best #f] [score (field x y)] #:result best)
                    ([a (cells x)] [b (cells y)]
                     #:when (<= (+ (sqr (- a x)) (sqr (- b y))) (sqr leash)))
           (define left (field a b))
           (if (and (< left score) (walkable-segment? walk x y (- a x) (- b y)))
               (values (cons a b) left)
               (values best score))))))

;; A clearance point beyond a cliff can leave the infantry running in
;; place under fire. Try a local step that opens space from the gun and
;; doesn't cut through its escort. Leave open routes to the normal planner.
(define (artillery-exit fp entries gun x y tx ty in-view?)
  (define walk (frame-perception-pathing-ref fp))
  (define dx (- tx x))
  (define dy (- ty y))
  (define d (sqrt (+ (sqr dx) (sqr dy))))
  (define stride VIEWPORT-EDGE-STEP-TILES)
  (and walk (positive? d)
       (grid-cell-positive? (walk (exact-floor x) (exact-floor y)))
       (not (grid-cell-positive? (walk (exact-floor tx) (exact-floor ty))))
       (let* ([ux (/ dx d)] [uy (/ dy d)]
              [gx (- (fp-entry-x gun) x)] [gy (- (fp-entry-y gun) y)]
              [foes (for/list ([e (in-list entries)] #:when (and (visible? e) (ground-threat? e)))
                      (cons (- (fp-entry-x e) x) (- (fp-entry-y e) y)))])
         ;; Require room for a full step. A short click at the lip of
         ;; the same drop interrupts fire without getting the line out.
         (or (for/or ([turn (in-list kite-turns)])
               (define vx (* stride (- (* ux (car turn)) (* uy (cdr turn)))))
               (define vy (* stride (+ (* uy (car turn)) (* ux (cdr turn)))))
               (define px (+ x vx))
               (define py (+ y vy))
               (and (<= (+ (* gx vx) (* gy vy)) 0.0)
                    (walkable-segment? walk x y vx vy)
                    (opening-speed foes vx vy (sqr stride) #f)
                    (if (in-view? px py)
                        (cons px py)
                        (let ([hx (+ x (* 0.5 vx))] [hy (+ y (* 0.5 vy))])
                          (and (in-view? hx hy) (cons hx hy))))))
             'trapped))))

;; Only the next movement step changes. Preserve the registry's rally point
;; so a squad resumes its planned route as soon as the lane opens.
(define (retreat-waypoint fp x y tx ty stride snap [melee? #f] #:footprint [footprint 0.0])
  (define dx (- tx x))
  (define dy (- ty y))
  (define distance (sqrt (+ (sqr dx) (sqr dy))))
  (and
   (>= distance stride)
   (let ()
     (define ux (/ dx distance))
     (define uy (/ dy distance))
     (define stride2 (sqr stride))
     (define nearby (fp-grid-query-radius (frame-perception-enemy-all-grid fp)
                                         x y (+ stride 10.0))) ; physics: step plus Lurker range
     (define horizon (+ stride lane-radius))
     (define-values (foes blocked close all-melee? offset ranged pressed? screens)
       (for/fold ([foes '()] [blocked 0] [close 0] [all-melee? melee?] [offset lane-radius]
                  [ranged 0] [pressed? #f] [screens '()])
                 ([e (in-list nearby)]
                  #:when (and (visible? e) (not (fp-entry-air? e))
                              (fp-entry-combat? e) (ground-threat? e)))
         (define p (cons (- (fp-entry-x e) x) (- (fp-entry-y e) y)))
         (define d2 (+ (sqr (car p)) (sqr (cdr p))))
         (define melee-unit? (and melee? (melee? e)))
         (define forward (ahead p ux uy))
         (define across (abs (- (* (car p) uy) (* (cdr p) ux))))
         ;; A clear center line can still carry the leading edge of
         ;; the group into range of a visible shooter.
         ;; Keep clearing the flank when that edge has just come under
         ;; fire. Within a single step leave close combat to the escape logic.
         (define crosses?
           (and (positive? footprint) (not melee-unit?) (positive? forward)
                (< stride2 d2 (sqr horizon))
                (let* ([sym (fp-entry-sym e)]
                       [reach (+ footprint (unit-collision-radius sym)
                                 (hash-ref (sc2-unit-combat-stats sym) 'ground-range))])
                  (< (+ (sqr across) (sqr (max 0.0 (- forward stride)))) (sqr reach)))))
         (values (cons p foes)
                 (if (and (< 0.0 forward (+ stride lane-radius)) (<= across lane-radius))
                     (add1 blocked) blocked)
                 (if (<= d2 stride2) (add1 close) close)
                 (and all-melee? melee-unit?)
                 (if (positive? forward) (min offset across) offset)
                 (if (and (not melee-unit?) (<= d2 (sqr horizon))) (add1 ranged) ranged)
                 (or pressed? (and melee-unit? (<= d2 stride2)))
                 (if crosses? (cons p screens) screens))))
     ;; Preserve the existing route around a massed force. For isolated
     ;; shooters, avoid closing at all on this step. A moving shooter can
     ;; keep up with a shallow turn and still fire into the rear rank.
     (define crossing? (and (not pressed?) (< ranged group-size) (pair? screens)))
     (define (opens? vx vy)
       (for/and ([p (in-list screens)]) (<= (ahead p vx vy) 0.0)))
     ;; A rally across a cliff can send ground units back through their
     ;; pursuers even when the straight line points away from the fight.
     (define walk (frame-perception-pathing-ref fp))
     ;; Against melee inside one step, preserve the existing full-speed
     ;; escape. A short turn lets the front rank catch the withdrawing line.
     (define approach (min distance horizon))
     (define cliff?
       (and walk (not pressed?) (>= ranged group-size)
            (grid-cell-positive? (walk (exact-floor x) (exact-floor y)))
            (not (walkable-segment? walk x y (* approach ux) (* approach uy)))))
     (and
      (or crossing? cliff? (>= blocked group-size))
      ;; Leave artillery and static-defense standoff to the siege logic.
      (not (for/or ([e (in-list nearby)])
             (and (visible? e)
                  (or (memq (fp-entry-sym e)
                            '(tempest siege-tank-sieged lurker-burrowed lurker-mp-burrowed liberator-ag))
                      (and (fp-entry-bldg? e) (ground-threat? e))))))
      (let ()
        (define pursuit? (and all-melee? (>= close group-size)))
        ;; Prefer a diagonal escape when blocked head on. Ease back toward
        ;; the tangent at the lane edge to avoid a sharp turn on the next step.
        (define goal (min (sqrt 0.5) (- 1.0 (sqr (/ offset lane-radius))))) ; geometry: 45 degrees
        ;; Rounding can skip the only opening next to a cliff. Try a
        ;; shorter step before falling back to the distant rally.
        (for*/fold ([best #f] [score -inf.0] #:result best)
                   ([radius (in-list (if cliff? (list stride (* 0.5 stride)) (list stride)))]
                    [turn (in-list (if cliff? kite-turns turns))]
                    #:break (and best (or (not pursuit?) (>= score goal))))
          (define px (snap (+ x (* radius (- (* ux (car turn)) (* uy (cdr turn)))))))
          (define py (snap (+ y (* radius (+ (* uy (car turn)) (* ux (cdr turn)))))))
          (define vx (- px x))
          (define vy (- py y))
          (define opening (opening-speed foes vx vy stride2 pursuit?))
          ;; A turn outside the viewport can become a minimap click.
          (define qx (quantize-minimap px))
          (define qy (quantize-minimap py))
          (if (and opening (> opening (+ score 1e-9)) ; geometry: keep turn order on ties
                   (or (not crossing?)
                       (and (opens? vx vy)
                            (opens? (- qx x) (- qy y))))
                   (or (not (or cliff? (and crossing? walk)))
                       (and (walkable-segment? walk x y vx vy)
                            (or (and (= px qx) (= py qy))
                                (and (walkable-segment? walk x y (- qx x) (- qy y))
                                     (opening-speed foes (- qx x) (- qy y) stride2 pursuit?))))))
              (values (cons px py) opening)
              (values best score))))))))

(struct pursuer (x y contact2))

;; A single pursuer behind a moving group can be closer to its center than
;; the entire front rank. Score the first half of the step as well as the
;; destination, since the next volley can interrupt the move.
(define (swarm-kite-waypoint entries x y tx ty stride radius)
  (define threats
    (for/list ([e (in-list entries)]
               #:when (and (visible? e) (ground-threat? e)
                           (<= (+ (sqr (- (fp-entry-x e) x)) (sqr (- (fp-entry-y e) y)))
                               (sqr (+ stride 4.0))))) ; physics: step plus melee closing radius
      (pursuer (- (fp-entry-x e) x) (- (fp-entry-y e) y)
               (sqr (+ radius (unit-collision-radius (fp-entry-sym e)))))))
  (define dx (- tx x))
  (define dy (- ty y))
  (define d (sqrt (+ (sqr dx) (sqr dy))))
  (and
   (>= (length threats) 3) ; governor-param: retain ordinary dueling against one or two units
   ;; Preserve a full step that already opens distance from every pursuer.
   (or (< d (- stride 1e-9))
       (for/or ([p (in-list threats)])
         (positive? (+ (* dx (pursuer-x p)) (* dy (pursuer-y p))))))
   (let ([ux (if (zero? d) 1.0 (/ dx d))]
         [uy (if (zero? d) 0.0 (/ dy d))])
     ;; Do not gain room on one side by giving up the existing separation
     ;; from the nearest pursuer on the other side.
     (define (clearance f)
       (for/fold ([d2 +inf.0]) ([p (in-list threats)])
         (min d2 (+ (sqr (- (pursuer-x p) (* dx f)))
                    (sqr (- (pursuer-y p) (* dy f)))))))
     (define halfway (clearance 0.5))
     (define endpoint (clearance 1.0))
     (for/fold ([best #f] [cost +inf.0] #:result best) ([turn (in-list kite-turns)])
       (define vx (* stride (- (* ux (car turn)) (* uy (cdr turn)))))
       (define vy (* stride (+ (* uy (car turn)) (* ux (cdr turn)))))
       (define risk
         ;; Sum squared contact radius over squared distance. A closer or
         ;; larger pursuer carries more weight. Stop on a blocked direction.
         (for/fold ([total 0.0]) ([p (in-list threats)] #:break (>= total cost))
           (define dx (pursuer-x p))
           (define dy (pursuer-y p))
           (define r2 (pursuer-contact2 p))
           (define (dist2 f) (+ (sqr (- dx (* f vx))) (sqr (- dy (* f vy)))))
           (define near (max 0.0 (min 1.0 (/ (+ (* dx vx) (* dy vy)) (sqr stride)))))
           ;; Do not cross a pursuer to get to an apparently open endpoint.
           (define mid (dist2 0.5))
           (define end (dist2 1.0))
           (if (or (< (dist2 near) (min r2 (dist2 0.0)))
                   (< mid halfway) (< end endpoint))
               +inf.0
               (+ total (/ r2 (max r2 mid)) (/ r2 (max r2 end))))))
       (if (< risk (- cost 1e-9)) ; physics: break symmetric ties in turn order
           (values (cons (+ x vx) (+ y vy)) risk)
           (values best cost))))))

;; While weapons cool, bend the ordinary step toward support only if
;; the whole segment still opens distance from the nearby pursuers.
(define kite-arcs (side-turns 4)) ; geometry: stay in the rear half-plane
(define reload-arcs (cons (cons 1.0 0.0) kite-arcs))
(define (clear-kite-step? fp x y dx dy stride)
  (define walk (frame-perception-pathing-ref fp))
  (and (or (not walk) (walkable-segment? walk x y dx dy))
       (not (fp-grid-ormap-within (frame-perception-enemy-all-grid fp) x y (+ lane-radius stride)
              (lambda (e _)
                (and (visible? e) (ground-threat? e)
                     (positive? (+ (* (- (fp-entry-x e) x) dx)
                                   (* (- (fp-entry-y e) y) dy)))))))))

(define (covered-kite-waypoint fp entries x y tx ty stride bx by #:from-hold? [from-hold? #f])
  (define dx (- tx x))
  (define dy (- ty y))
  (define len (sqrt (+ (sqr dx) (sqr dy))))
  (define foes
    (for/list ([e (in-list entries)]
               #:when (and (visible? e) (ground-threat? e)
                           (<= (+ (sqr (- (fp-entry-x e) x)) (sqr (- (fp-entry-y e) y)))
                               (sqr (+ lane-radius stride)))))
      (cons (- (fp-entry-x e) x) (- (fp-entry-y e) y))))
  (define (dist2 px py) (+ (sqr (- px bx)) (sqr (- py by))))
  (define walk (frame-perception-pathing-ref fp))
  (and (>= (length foes) group-size) (positive? len)
       (for/fold ([best #f] [score (if from-hold? (dist2 x y) (min (dist2 x y) (dist2 tx ty)))] #:result best)
                 ([turn (in-list (if from-hold? reload-arcs kite-arcs))])
         (define vx (* (/ stride len) (- (* dx (car turn)) (* dy (cdr turn)))))
         (define vy (* (/ stride len) (+ (* dx (cdr turn)) (* dy (car turn)))))
         (define px (+ x vx))
         (define py (+ y vy))
         (define d (dist2 px py))
         (if (and (< d score)
                  (<= SC2-MAP-SAFE-MIN-COORD px SC2-MAP-SAFE-MAX-COORD)
                  (<= SC2-MAP-SAFE-MIN-COORD py SC2-MAP-SAFE-MAX-COORD)
                  (for/and ([p (in-list foes)]) (<= (ahead p vx vy) 0.0))
                  (or (not walk) (walkable-segment? walk x y vx vy))
                  (not (fp-grid-ormap-within (frame-perception-ally-all-grid fp) px py 3.5 ; physics: Nexus and defender
                         (lambda (e d2)
                           (and (fp-entry-bldg? e) (not (fp-entry-air? e))
                                (< d2 (sqr (if (eq? (fp-entry-sym e) 'nexus) 3.5 2.0))))))))
             (values (cons px py) d)
             (values best score)))))
