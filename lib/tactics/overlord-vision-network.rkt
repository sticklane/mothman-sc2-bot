#lang racket/base

;; =============================================================================
;; `lib/tactics/overlord-vision-network.rkt`
;; Layer 4 Pure Leaf Overlord Vision, Pillar Perching, Dead-Space Drop Perimeter,
;; and OWM Tech-Entropy Main-Base Scouting Network.
;;
;; Architecture:
;;   - OV #1-#2: perched on impassable high-ground pillars (`!pathable?` / max z
;;     or explicit pillar points) overlooking enemy natural and enemy 3rd.
;;   - OV #3-#10+: fanned across `18.0-26.0t` dead-space / drop-corridor perimeters
;;     around friendly bases with `>= 16.0t` pairwise spacing, fleeing local AA
;;     (`fp-grid-nearest` when Layer 1 `frame-perception` is provided).
;;   - `3:35-4:15` (`(SC2-SECONDS->FRAMES 215.0)` .. `(SC2-SECONDS->FRAMES 255.0)`):
;;     triggers a dedicated main-base tech flyover scout whenever
;;     `owm-tech-entropy >= entropy-threshold`.
;; =============================================================================

(require racket/flonum
         racket/list
         racket/math
         "../sc2-game-constants.rkt"
         "../perception/frame-perception.rkt")

(provide
 overlord-flee-waypoint
 overlord-aa-entry?
 OVERLORD-PILLAR-SEARCH-RADIUS
 OVERLORD-DROP-PERIMETER-MIN-DIST
 OVERLORD-DROP-PERIMETER-MAX-DIST
 OVERLORD-OUTER-PERIMETER-MAX-DIST
 OVERLORD-OUTER-RING-START-FRAME
 OVERLORD-MIN-PAIR-SPACING
 OVERLORD-AA-FLEE-RADIUS
 OVERLORD-ARRIVAL-DEADBAND-TILES
 OVERLORD-STICKY-POST-RADIUS-TILES
 OVERLORD-STICKY-REASSIGN-SAVE-TILES
 OVERLORD-STICKY-REASSIGN-CD-FRAMES
 OVERLORD-TECH-SCOUT-START-FRAME
 OVERLORD-TECH-SCOUT-END-FRAME
 OVERLORD-TECH-ENTROPY-THRESHOLD
 OVERLORD-GAS-PEEK-START-FRAME
 OVERLORD-GAS-PEEK-END-FRAME
 (struct-out overlord-vision-assignment)
 (struct-out overlord-vision-plan)
 select-impassable-pillar-near
 compute-dead-space-drop-perimeter-posts
 plan-overlord-vision-network
 overlord-vision-plan->sexps
 step-overlord-vision-network!)

(define OVERLORD-PILLAR-SEARCH-RADIUS 14.0) ; physics: Overlord 11.0t sight radius + 3.0t cliff margin
(define OVERLORD-DROP-PERIMETER-MIN-DIST 18.0) ; pro-data: inner drop-warning ring outside mineral line
(define OVERLORD-DROP-PERIMETER-MAX-DIST 26.0) ; pro-data: outer dead-space Medivac/Prism intercept ring
(define OVERLORD-OUTER-PERIMETER-MAX-DIST 44.0) ; pro-data: post-4:15 outer-ring / expansion-pad watch perimeter (Pro 2.7..3.5 cells)
(define OVERLORD-OUTER-RING-START-FRAME (SC2-SECONDS->FRAMES 255.0)) ; pro-data: 4:15 outer-ring perimeter expansion start
(define OVERLORD-MIN-PAIR-SPACING 16.0) ; physics: non-overlapping 11.0t Overlord sight cones (>= 16t)
(define OVERLORD-AA-FLEE-RADIUS 14.0) ; physics: Stalker/Marine/Viking/Queen approach buffer
(define OVERLORD-ARRIVAL-DEADBAND-TILES 3.0) ; physics: 3.0t arrival deadband matches minimap grid quantization
(define OVERLORD-STICKY-POST-RADIUS-TILES 20.0) ; governor-param: <=20.0t stationed vision-post sticky lock radius
(define OVERLORD-STICKY-REASSIGN-SAVE-TILES 10.0) ; governor-param: >=10.0t travel savings required to switch sticky post
(define OVERLORD-STICKY-REASSIGN-CD-FRAMES 180) ; governor-param: 180f (8.0s) minimum cooldown before sticky post switch
(define OVERLORD-POST-MATCH-TOL-TILES 4.5) ; physics: <=4.5t geometric identity tolerance for same vision post across ticks
(define OVERLORD-EN-ROUTE-WINDOW-FRAMES 672) ; physics: 672f (30.0s) Overlord flight window to reach assigned perimeter post
(define OVERLORD-TECH-SCOUT-START-FRAME (SC2-SECONDS->FRAMES 215.0)) ; pro-data: 3:35 Zerg T2 tech scout window start
(define OVERLORD-TECH-SCOUT-END-FRAME   (SC2-SECONDS->FRAMES 255.0)) ; pro-data: 4:15 Zerg T2 tech scout window end
(define OVERLORD-TECH-ENTROPY-THRESHOLD 0.85) ; governor-param: OWM posterior entropy threshold (bits)
(define OVERLORD-GAS-PEEK-START-FRAME   (SC2-SECONDS->FRAMES 70.0))  ; pro-data: 1:10 earliest natural arrival
(define OVERLORD-GAS-PEEK-END-FRAME     (SC2-SECONDS->FRAMES 170.0)) ; pro-data: 2:50 pre-AA gas verification cutoff

(define OVERLORD-FALLBACK-AA-SYMS
  '(marine stalker hydralisk queen cyclone viking-fighter viking phoenix void-ray
    corruptor mutalisk thor thor-ap archon ghost battlecruiser carrier tempest
    missile-turret spore-crawler photon-cannon bunker auto-turret))

(struct overlord-vision-assignment
  (unit-id role target-x target-y action-sexp)
  #:transparent)

(struct overlord-vision-plan
  (assignments actions active-scout-ids retreated-ids)
  #:transparent)

(define (to-fl v fallback)
  (cond
    [(flonum? v) (if (or (nan? v) (infinite? v)) fallback v)]
    [(real? v)
     (define f (exact->inexact v))
     (if (or (nan? f) (infinite? f)) fallback f)]
    [else fallback]))

(define (clamp-coord v lo hi)
  (flmax lo (flmin hi v)))

(define (clamp-playable v [max-bound SC2-MAP-PLAYABLE-MAX-COORD])
  (clamp-coord v SC2-MAP-PLAYABLE-MIN-COORD (flmax SC2-MAP-PLAYABLE-MIN-COORD max-bound)))

(define (pt-dist x1 y1 x2 y2)
  (define dx (fl- x2 x1))
  (define dy (fl- y2 y1))
  (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))

(define (coerce-xy pt fx fy)
  (cond
    [(and (pair? pt) (real? (car pt)) (real? (cdr pt)))
     (cons (to-fl (car pt) fx) (to-fl (cdr pt) fy))]
    [(and (pair? pt) (real? (car pt)) (pair? (cdr pt)) (real? (cadr pt)))
     (cons (to-fl (car pt) fx) (to-fl (cadr pt) fy))]
    [(hash? pt)
     (cons (to-fl (hash-ref pt 'x fx) fx)
           (to-fl (hash-ref pt 'y fy) fy))]
    [else #f]))

(define (far-enough-from-all? cx cy pts min-spacing)
  (for/and ([p (in-list pts)])
    (fl>= (pt-dist cx cy (car p) (cdr p)) min-spacing)))

(define (unit-sym u)
  (cond
    [(not (hash? u)) 'unknown]
    [else
     (define t (hash-ref u 'type 'unknown))
     (if (symbol? t) t 'unknown)]))

(define (plain-overlord-unit? u)
  (and (hash? u)
       (let ([s (unit-sym u)]
             [tid (hash-ref u 'unit-type 106)])
         (or (eq? s 'overlord)
             (and (eq? s 'unknown) (equal? tid 106))))))

;; Select an impassable high-ground pillar overlooking `(anchor-x, anchor-y)`.
(define (select-impassable-pillar-near anchor-x anchor-y
                                       #:pillars [pillars '()]
                                       #:pathable? [pathable? #f]
                                       #:terrain-z [terrain-z #f]
                                       #:toward-x [toward-x #f]
                                       #:toward-y [toward-y #f]
                                       #:avoid-pts [avoid-pts '()]
                                       #:min-spacing [min-spacing OVERLORD-MIN-PAIR-SPACING]
                                       #:max-x [max-x SC2-MAP-PLAYABLE-MAX-COORD]
                                       #:max-y [max-y SC2-MAP-PLAYABLE-MAX-COORD])
  (define ax (to-fl anchor-x SC2-DEFAULT-ENEMY-EXPAND-X))
  (define ay (to-fl anchor-y SC2-DEFAULT-ENEMY-EXPAND-Y))
  (define tx (if (real? toward-x) (to-fl toward-x SC2-DEFAULT-HOME-BASE-X) SC2-DEFAULT-HOME-BASE-X))
  (define ty (if (real? toward-y) (to-fl toward-y SC2-DEFAULT-HOME-BASE-Y) SC2-DEFAULT-HOME-BASE-Y))
  (define parsed-avoid
    (filter-map (lambda (p) (coerce-xy p ax ay)) avoid-pts))
  ;; 1. Explicit impassable pillar list if provided
  (define explicit-cands
    (for/fold ([acc '()]) ([raw-p (in-list pillars)])
      (define p (coerce-xy raw-p ax ay))
      (if (and p
               (fl<= (pt-dist ax ay (car p) (cdr p)) OVERLORD-PILLAR-SEARCH-RADIUS)
               (far-enough-from-all? (car p) (cdr p) parsed-avoid min-spacing))
          (cons p acc)
          acc)))
  (cond
    [(pair? explicit-cands)
     (argmin (lambda (p) (pt-dist ax ay (car p) (cdr p)))
             (reverse explicit-cands))]
    ;; 2. Terrain / pathability grid scan for impassable high-ground pillar tiles
    [(procedure? pathable?)
     (define base-ang (atan (fl- ty ay) (fl- tx ax)))
     (define best-pt #f)
     (define best-score -1e9)
     (for* ([r (in-list '(8.0 10.0 12.0 6.5))]
            [k (in-range 16)])
       (define ang (fl+ base-ang (fl* (exact->inexact k) (fl/ (fl* 2.0 pi) 16.0))))
       (define cx (clamp-coord (fl+ ax (fl* r (cos ang))) SC2-MAP-PLAYABLE-MIN-COORD max-x))
       (define cy (clamp-coord (fl+ ay (fl* r (sin ang))) SC2-MAP-PLAYABLE-MIN-COORD max-y))
       (when (and (not (pathable? cx cy))
                  (far-enough-from-all? cx cy parsed-avoid min-spacing))
         (define z (if (procedure? terrain-z) (to-fl (terrain-z cx cy) 0.0) 1.0))
         (define d-toward (pt-dist cx cy tx ty))
         (define score (fl- (fl* 10.0 z) (fl* 0.05 d-toward)))
         (when (fl> score best-score)
           (set! best-score score)
           (set! best-pt (cons cx cy)))))
     (or best-pt
         (select-impassable-pillar-near ax ay
                                        #:pillars '()
                                        #:pathable? #f
                                        #:toward-x tx
                                        #:toward-y ty
                                        #:avoid-pts parsed-avoid
                                        #:min-spacing min-spacing
                                        #:max-x max-x
                                        #:max-y max-y))]
    ;; 3. Geometric cliff-flank perch (`9.5t` off expansion pad toward safe flank, `>= min-spacing` apart)
    [else
     (define vx (fl- tx ax))
     (define vy (fl- ty ay))
     (define vd (flmax 1.0 (pt-dist 0.0 0.0 vx vy)))
     (define base-ang (atan (fl/ vy vd) (fl/ vx vd)))
     (define candidate-angles
       '(0.65 -0.65 1.10 -1.10 0.0 1.55 -1.55 2.05 -2.05 2.55 -2.55 3.14159))
     (or (for*/first ([r (in-list '(9.5 11.5 13.5))]
                      [da (in-list candidate-angles)]
                      #:when #t
                      [cx (in-value (clamp-coord (fl+ ax (fl* r (cos (fl+ base-ang da))))
                                                 SC2-MAP-PLAYABLE-MIN-COORD max-x))]
                      [cy (in-value (clamp-coord (fl+ ay (fl* r (sin (fl+ base-ang da))))
                                                 SC2-MAP-PLAYABLE-MIN-COORD max-y))]
                      #:when (far-enough-from-all? cx cy parsed-avoid min-spacing))
           (cons cx cy))
         (cons (clamp-coord (fl+ ax (fl* 10.0 (fl/ vx vd))) SC2-MAP-PLAYABLE-MIN-COORD max-x)
               (clamp-coord (fl+ ay (fl* 10.0 (fl/ vy vd))) SC2-MAP-PLAYABLE-MIN-COORD max-y)))]))

;; Compute dead-space / air-drop perimeter posts in `[18.0t, 26.0t]` around friendly bases
;; with `>= 16.0t` pairwise separation across all posts.
(define (compute-dead-space-drop-perimeter-posts base-x base-y nat-x nat-y enemy-x enemy-y
                                                 #:count [count 8]
                                                 #:ally-bases [ally-bases '()]
                                                 #:pathable? [pathable? #f]
                                                 #:map-width [mw SC2-DEFAULT-MAP-WIDTH]
                                                 #:map-height [mh SC2-DEFAULT-MAP-HEIGHT]
                                                 #:avoid-pts [avoid-pts '()]
                                                 #:outer-ring-enabled? [outer-ring-enabled? #f]
                                                 #:expansion-pads [expansion-pads '()])
  (define bx (to-fl base-x SC2-DEFAULT-HOME-BASE-X))
  (define by (to-fl base-y SC2-DEFAULT-HOME-BASE-Y))
  (define nx (to-fl nat-x SC2-DEFAULT-NATURAL-X))
  (define ny (to-fl nat-y SC2-DEFAULT-NATURAL-Y))
  (define ex (to-fl enemy-x SC2-DEFAULT-ENEMY-BASE-X))
  (define ey (to-fl enemy-y SC2-DEFAULT-ENEMY-BASE-Y))
  (define max-x (flmax 48.0 (fl- (to-fl mw SC2-DEFAULT-MAP-WIDTH) 4.0)))
  (define max-y (flmax 48.0 (fl- (to-fl mh SC2-DEFAULT-MAP-HEIGHT) 4.0)))
  (define min-c 4.0)
  (define parsed-bases
    (let ([bs (filter-map (lambda (p) (coerce-xy p bx by)) ally-bases)])
      (if (pair? bs)
          bs
          (list (cons bx by) (cons nx ny)))))
  (define parsed-avoid
    (filter-map (lambda (p) (coerce-xy p bx by)) avoid-pts))
  (define (dist-to-nearest-ally-base cx cy)
    (for/fold ([best 9999.0]) ([bp (in-list parsed-bases)])
      (flmin best (pt-dist cx cy (car bp) (cdr bp)))))
  (define enemy-ang (atan (fl- ey by) (fl- ex bx)))
  ;; Fan angles covering dead-space behind/flanking main, natural, and outer bases
  (define fan-offsets-deg
    '(95.0 -95.0 140.0 -140.0 52.0 -52.0 180.0 20.0 -20.0 118.0 -118.0 72.0 -72.0 162.0 -162.0))
  ;; Generate candidate pool strictly inside `[18.0t, 26.0t]` of nearest friendly base
  (define raw-candidates
    (for*/fold ([acc '()])
               ([bp (in-list parsed-bases)]
                [r (in-list '(22.0 25.0 19.0 25.8 18.4))]
                [deg (in-list fan-offsets-deg)])
      (define ang (fl+ enemy-ang (degrees->radians deg)))
      (define cx (clamp-coord (fl+ (car bp) (fl* r (cos ang))) min-c max-x))
      (define cy (clamp-coord (fl+ (cdr bp) (fl* r (sin ang))) min-c max-y))
      (define d-near (dist-to-nearest-ally-base cx cy))
      (if (and (fl>= d-near OVERLORD-DROP-PERIMETER-MIN-DIST)
               (fl<= d-near OVERLORD-DROP-PERIMETER-MAX-DIST))
          (let* ([dead-space-bonus
                  (if (and (procedure? pathable?) (not (pathable? cx cy))) 100.0 0.0)]
                 [edge-dist (flmin (flmin cx (fl- max-x cx))
                                   (flmin cy (fl- max-y cy)))]
                 [edge-bonus (flmax 0.0 (fl- 28.0 edge-dist))]
                 [score (fl+ dead-space-bonus edge-bonus)])
            (cons (cons score (cons cx cy)) acc))
          acc)))
  (define sorted-cands
    (map cdr (sort raw-candidates > #:key car)))
  ;; Greedily pick inner drop-perimeter posts first, then post-4:15 outer-ring / expansion-pad posts
  (define inner-quota
    (if outer-ring-enabled?
        (min count (max 3 (+ (length parsed-bases) 1))) ; pro-data: 3+ inner drop posts before outer-ring expansion watch
        count))
  (define-values (inner-chosen after-inner-pts)
    (let loop ([rem sorted-cands]
               [chosen '()]
               [all-pts parsed-avoid])
      (cond
        [(or (>= (length chosen) inner-quota) (null? rem))
         (values (reverse chosen) all-pts)]
        [else
         (define pt (car rem))
         (if (far-enough-from-all? (car pt) (cdr pt) all-pts OVERLORD-MIN-PAIR-SPACING)
             (loop (cdr rem) (cons pt chosen) (cons pt all-pts))
             (loop (cdr rem) chosen all-pts))])))
  (cond
    [(or (not outer-ring-enabled?) (>= (length inner-chosen) count))
     inner-chosen]
    [else
     ;; Post-4:15 outer-ring / expansion-pad watch posts (`28..44t` from own bases, >= 26t clear of enemy main)
     (define outer-angles-deg '(35.0 -35.0 68.0 -68.0 105.0 -105.0 0.0 142.0 -142.0))
     (define pad-outer-cands
       (for/fold ([acc '()]) ([raw-ep (in-list expansion-pads)])
         (define ep (coerce-xy raw-ep bx by))
         (if (and ep
                  (fl>= (dist-to-nearest-ally-base (car ep) (cdr ep)) 22.0) ; physics: >=22t outer expansion pad
                  (fl<= (dist-to-nearest-ally-base (car ep) (cdr ep)) 54.0) ; physics: <=54t reachable outer ring
                  (fl>= (pt-dist (car ep) (cdr ep) ex ey) 26.0)) ; physics: >=26t clear of enemy main AA
             (cons (cons 180.0 ep) acc) ; governor-param: prioritize neutral outer expansion pads
             acc)))
     (define ring-outer-cands
       (for*/fold ([acc pad-outer-cands])
                  ([bp (in-list parsed-bases)]
                   [r (in-list '(34.0 42.0 30.0))] ; pro-data: 30..42t outer-ring watch radii
                   [deg (in-list outer-angles-deg)])
         (define ang (fl+ enemy-ang (degrees->radians deg)))
         (define cx (clamp-coord (fl+ (car bp) (fl* r (cos ang))) min-c max-x))
         (define cy (clamp-coord (fl+ (cdr bp) (fl* r (sin ang))) min-c max-y))
         (define d-near (dist-to-nearest-ally-base cx cy))
         (define d-enemy (pt-dist cx cy ex ey))
         (if (and (fl> d-near OVERLORD-DROP-PERIMETER-MAX-DIST)
                  (fl<= d-near OVERLORD-OUTER-PERIMETER-MAX-DIST)
                  (fl>= d-enemy 26.0)) ; physics: >=26t safe clearance from enemy main
             (let* ([dead-space-bonus
                     (if (and (procedure? pathable?) (not (pathable? cx cy))) 80.0 0.0)]
                    [score (fl+ dead-space-bonus d-near)])
               (cons (cons score (cons cx cy)) acc))
             acc)))
     (define sorted-outer
       (map cdr (sort ring-outer-cands > #:key car)))
     (let loop2 ([rem sorted-outer]
                 [chosen (reverse inner-chosen)]
                 [all-pts after-inner-pts])
       (cond
         [(or (>= (length chosen) count) (null? rem))
          (reverse chosen)]
         [else
          (define pt (car rem))
          (if (far-enough-from-all? (car pt) (cdr pt) all-pts OVERLORD-MIN-PAIR-SPACING)
              (loop2 (cdr rem) (cons pt chosen) (cons pt all-pts))
              (loop2 (cdr rem) chosen all-pts))]))]))

;; Keep the fighter-mode alias used by tactical observations.
(define (overlord-aa-entry? e)
  (or (fp-entry-anti-air? e) (eq? (fp-entry-sym e) 'viking-fighter)))

(define (local-aa-threat-point ox oy fp enemy-units enemy-bldgs radius)
  (define r (to-fl radius OVERLORD-AA-FLEE-RADIUS))
  (cond
    [(frame-perception? fp)
     (define near-e (fp-grid-nearest (frame-perception-enemy-all-grid fp) ox oy r
                                     #:pred overlord-aa-entry?))
     (and near-e (cons (fp-entry-x near-e) (fp-entry-y near-e)))]
    [else
     (let ([found
            (for/first ([e (in-list (append enemy-units enemy-bldgs))]
                        #:when (and (hash? e)
                                    (memq (unit-sym e) OVERLORD-FALLBACK-AA-SYMS)
                                    (fl<= (pt-dist ox oy
                                                   (to-fl (hash-ref e 'x 9999.0) 9999.0)
                                                   (to-fl (hash-ref e 'y 9999.0) 9999.0))
                                          r)))
              (cons (to-fl (hash-ref e 'x ox) ox)
                    (to-fl (hash-ref e 'y oy) oy)))])
       found)]))

(define (overlord-damaged-or-under-attack? ov)
  (and (hash? ov)
       (or (eq? (hash-ref ov 'under-attack #f) #t)
           (let ([hp (to-fl (hash-ref ov 'hp SC2-OVERLORD-MAX-HP) SC2-OVERLORD-MAX-HP)]
                 [mhp (flmax 1.0 (to-fl (hash-ref ov 'max-hp SC2-OVERLORD-MAX-HP) SC2-OVERLORD-MAX-HP))])
             (fl< hp (fl* 0.95 mhp))))))

(define (overlord-flee-waypoint ox oy threat-pt safe-x safe-y max-x max-y)
  (define tx (car threat-pt))
  (define ty (cdr threat-pt))
  (define away-dx (fl- ox tx))
  (define away-dy (fl- oy ty))
  (define away-d (pt-dist 0.0 0.0 away-dx away-dy))
  (define home-dx (fl- safe-x ox))
  (define home-dy (fl- safe-y oy))
  (define home-d (flmax 1.0 (pt-dist 0.0 0.0 home-dx home-dy)))
  (define-values (ux uy)
    (if (fl> away-d 0.5)
        (let ([bx (fl+ (fl* 0.65 (fl/ away-dx away-d)) (fl* 0.35 (fl/ home-dx home-d)))]
              [by (fl+ (fl* 0.65 (fl/ away-dy away-d)) (fl* 0.35 (fl/ home-dy home-d)))])
          (define bd (flmax 0.001 (pt-dist 0.0 0.0 bx by)))
          (values (fl/ bx bd) (fl/ by bd)))
        (values (fl/ home-dx home-d) (fl/ home-dy home-d))))
  (cons (clamp-coord (fl+ ox (fl* OVERLORD-AA-FLEE-RADIUS ux)) 4.0 max-x)
        (clamp-coord (fl+ oy (fl* OVERLORD-AA-FLEE-RADIUS uy)) 4.0 max-y)))

;; Main Overlord vision network planner.
(define (plan-overlord-vision-network
         overlords
         #:frame [frame 0]
         #:base-x [base-x SC2-DEFAULT-HOME-BASE-X]
         #:base-y [base-y SC2-DEFAULT-HOME-BASE-Y]
         #:nat-x [nat-x SC2-DEFAULT-NATURAL-X]
         #:nat-y [nat-y SC2-DEFAULT-NATURAL-Y]
         #:enemy-x [enemy-x SC2-DEFAULT-ENEMY-BASE-X]
         #:enemy-y [enemy-y SC2-DEFAULT-ENEMY-BASE-Y]
         #:enemy-nat-x [enemy-nat-x #f]
         #:enemy-nat-y [enemy-nat-y #f]
         #:enemy-third-x [enemy-third-x #f]
         #:enemy-third-y [enemy-third-y #f]
         #:enemy-units [enemy-units '()]
         #:enemy-buildings [enemy-buildings '()]
         #:ally-bases [ally-bases '()]
         #:pillars [pillars '()]
         #:enemy-main-geysers [enemy-main-geysers '()]
         #:confirmed-enemy-geysers [confirmed-enemy-geysers -1]
         #:enemy-has-aa? [enemy-has-aa? #f]
         #:pathable? [pathable? #f]
         #:terrain-z [terrain-z #f]
         #:map-width [map-width SC2-DEFAULT-MAP-WIDTH]
         #:map-height [map-height SC2-DEFAULT-MAP-HEIGHT]
         #:perception [fp #f]
         #:owm-tech-entropy [owm-tech-entropy 0.0]
         #:entropy-threshold [entropy-threshold OVERLORD-TECH-ENTROPY-THRESHOLD]
         #:scout-state [scout-state #f]
         #:expansion-pads [expansion-pads '()])
  (define bx (to-fl base-x SC2-DEFAULT-HOME-BASE-X))
  (define by (to-fl base-y SC2-DEFAULT-HOME-BASE-Y))
  (define nx (to-fl nat-x SC2-DEFAULT-NATURAL-X))
  (define ny (to-fl nat-y SC2-DEFAULT-NATURAL-Y))
  (define ex (to-fl enemy-x SC2-DEFAULT-ENEMY-BASE-X))
  (define ey (to-fl enemy-y SC2-DEFAULT-ENEMY-BASE-Y))
  (define max-x (flmax 48.0 (fl- (to-fl map-width SC2-DEFAULT-MAP-WIDTH) 4.0)))
  (define max-y (flmax 48.0 (fl- (to-fl map-height SC2-DEFAULT-MAP-HEIGHT) 4.0)))

  (define b2e-dx (fl- bx ex))
  (define b2e-dy (fl- by ey))
  (define b2e-d (flmax 1.0 (pt-dist 0.0 0.0 b2e-dx b2e-dy)))
  (define enx (if (real? enemy-nat-x)
                  (to-fl enemy-nat-x SC2-DEFAULT-ENEMY-EXPAND-X)
                  (clamp-coord (fl+ ex (fl* 20.0 (fl/ b2e-dx b2e-d))) 4.0 max-x)))
  (define eny (if (real? enemy-nat-y)
                  (to-fl enemy-nat-y SC2-DEFAULT-ENEMY-EXPAND-Y)
                  (clamp-coord (fl+ ey (fl* 20.0 (fl/ b2e-dy b2e-d))) 4.0 max-y)))
  (define px (fl- 0.0 (fl/ b2e-dy b2e-d)))
  (define py (fl/ b2e-dx b2e-d))
  (define e3x (if (real? enemy-third-x)
                  (to-fl enemy-third-x enx)
                  (clamp-coord (fl+ enx (fl* 18.0 px)) 4.0 max-x)))
  (define e3y (if (real? enemy-third-y)
                  (to-fl enemy-third-y eny)
                  (clamp-coord (fl+ eny (fl* 18.0 py)) 4.0 max-y)))
  (define safe-home-x (clamp-coord (fl+ bx (fl* 5.5 (fl/ b2e-dx b2e-d))) 4.0 max-x))
  (define safe-home-y (clamp-coord (fl+ by (fl* 5.5 (fl/ b2e-dy b2e-d))) 4.0 max-y))

  (define plain-ovs
    (filter plain-overlord-unit? (if (list? overlords) overlords '())))
  (define mut-scout-st? (and (hash? scout-state) (not (immutable? scout-state))))
  (define opening-cutoff-f (SC2-SECONDS->FRAMES 125.0)) ; pro-data: 2:05 opening scout enrollment cap

  (define fp-ts (and (frame-perception? fp) (fp-threat-summary fp)))
  (define fp-aa-seen?
    (and (threat-summary? fp-ts)
         (> (threat-summary-enemy-aa-cnt fp-ts) 0))) ; physics: >0 observed enemy anti-air units/structures
  (define enemy-air-aa-seen?
    (or (for/or ([e (in-list enemy-units)])
          (and (hash? e)
               (memq (unit-sym e)
                     '(viking-fighter viking phoenix void-ray corruptor mutalisk
                       battlecruiser carrier tempest))))
        (and (frame-perception? fp)
             (for/or ([ac (in-list (frame-perception-enemy-air-combat fp))])
               (define s (if (fp-entry? ac) (fp-entry-sym ac) (unit-sym ac)))
               (memq s '(viking-fighter viking phoenix void-ray corruptor mutalisk
                         battlecruiser carrier tempest))))))
  (define mobile-aa-seen?
    (or enemy-has-aa?
        fp-aa-seen?
        enemy-air-aa-seen?
        (for/or ([e (in-list (append enemy-units enemy-buildings))])
          (and (hash? e)
               (memq (unit-sym e) OVERLORD-FALLBACK-AA-SYMS)))))

  (when mut-scout-st?
    (define ov-total
      (+ (length plain-ovs)
         (if (frame-perception? fp) (fp-ally-total-count fp 'overseer) 0)))
    (define prev-max (hash-ref scout-state 'opening-overlord-max-seen 0))
    (when (> ov-total prev-max)
      (hash-set! scout-state 'opening-overlord-max-seen ov-total))
    (define ov-hurt-or-lost?
      (or (and (> prev-max 0) (< ov-total prev-max))
          (for/or ([ov (in-list plain-ovs)])
            (overlord-damaged-or-under-attack? ov))))
    (define any-local-aa-near-ov?
      (for/or ([ov (in-list plain-ovs)])
        (not (not (local-aa-threat-point (to-fl (hash-ref ov 'x bx) bx)
                                         (to-fl (hash-ref ov 'y by) by)
                                         fp enemy-units enemy-buildings
                                         OVERLORD-AA-FLEE-RADIUS)))))
    (when (or mobile-aa-seen? ov-hurt-or-lost? any-local-aa-near-ov?)
      (hash-set! scout-state 'ov1-peek-aborted? #t)
      (hash-set! scout-state 'enemy-aa-spotted? #t))
    (when (or enemy-air-aa-seen? ov-hurt-or-lost?)
      (hash-set! scout-state 'opening-overlord-aborted? #t)))

  (define aa-spotted?
    (or mobile-aa-seen?
        (and (hash? scout-state) (eq? (hash-ref scout-state 'enemy-aa-spotted? #f) #t))))
  (define ov-aborted?
    (or enemy-air-aa-seen?
        (and (hash? scout-state) (eq? (hash-ref scout-state 'opening-overlord-aborted? #f) #t))))

  (cond
    [(null? plain-ovs)
     (when mut-scout-st?
       (define st-ht (hash-ref scout-state 'ov-post-assignments #f))
       (when (and (hash? st-ht) (not (immutable? st-ht)))
         (hash-clear! st-ht)))
     (overlord-vision-plan '() '() '() '())]
    [else
     (when mut-scout-st?
       (define prev-ov-f (hash-ref scout-state 'ov-last-plan-frame -1)) ; physics: -1 uninitialized frame sentinel
       (when (and (exact-integer? prev-ov-f) (>= prev-ov-f 0) (< frame prev-ov-f))
         (hash-remove! scout-state 'ov-post-assignments)
         (hash-remove! scout-state 'ov-pillar-ids))
       (hash-set! scout-state 'ov-last-plan-frame frame))
     (define tracked-ids
       (if mut-scout-st? (hash-ref scout-state 'opening-overlord-ids '()) '()))
     (define pillar-ids
       (if mut-scout-st? (hash-ref scout-state 'ov-pillar-ids '()) '()))
     ;; Deterministically select OV #1 & OV #2 using sticky persisted IDs first so
     ;; slight movement perturbations never flip OV #1, OV #2, and perimeter Overlords.
     (define ov1
       (or (and (pair? tracked-ids)
                (findf (lambda (u) (equal? (hash-ref u 'id 0) (car tracked-ids))) plain-ovs))
           (and (pair? pillar-ids)
                (findf (lambda (u) (equal? (hash-ref u 'id 0) (car pillar-ids))) plain-ovs))
           (argmin (lambda (u)
                     (pt-dist (to-fl (hash-ref u 'x bx) bx)
                              (to-fl (hash-ref u 'y by) by)
                              enx eny))
                   plain-ovs)))
     (define ov1-id (hash-ref ov1 'id 0))
     (define rem-after-1
       (filter (lambda (u) (not (equal? (hash-ref u 'id 0) ov1-id))) plain-ovs))
     (define ov2
       (and (pair? rem-after-1)
            (or (and (>= (length tracked-ids) 2)
                     (findf (lambda (u) (equal? (hash-ref u 'id 0) (cadr tracked-ids))) rem-after-1))
                (and (>= (length pillar-ids) 2)
                     (findf (lambda (u) (equal? (hash-ref u 'id 0) (cadr pillar-ids))) rem-after-1))
                (argmin (lambda (u)
                          (pt-dist (to-fl (hash-ref u 'x bx) bx)
                                   (to-fl (hash-ref u 'y by) by)
                                   e3x e3y))
                        rem-after-1))))
     (define ov2-id (and ov2 (hash-ref ov2 'id 0)))
     (when mut-scout-st?
       (hash-set! scout-state 'ov-pillar-ids
                  (if ov2-id (list ov1-id ov2-id) (list ov1-id))))
     (when (and mut-scout-st? (< frame opening-cutoff-f) (not ov-aborted?))
       (define new-tids
         (let* ([t1 (if (memv ov1-id tracked-ids) tracked-ids (append tracked-ids (list ov1-id)))]
                [t2 (if (and ov2-id (not (memv ov2-id t1))) (append t1 (list ov2-id)) t1)])
           (if (> (length t2) 2) (take t2 2) t2)))
       (hash-set! scout-state 'opening-overlord-ids new-tids)
       (set! tracked-ids new-tids))
     (define perim-ovs
       (sort (filter (lambda (u)
                       (and (not (equal? (hash-ref u 'id 0) ov1-id))
                            (not (and ov2-id (equal? (hash-ref u 'id 0) ov2-id)))))
                     plain-ovs)
             <
             #:key (lambda (u)
                     (let ([id (hash-ref u 'id 0)])
                       (if (real? id) id 0)))))

     ;; High-ground pillars for OV #1 & OV #2
     (define pillar1
       (select-impassable-pillar-near enx eny
                                      #:pillars pillars
                                      #:pathable? pathable?
                                      #:terrain-z terrain-z
                                      #:toward-x bx
                                      #:toward-y by
                                      #:max-x max-x
                                      #:max-y max-y))
     (define pillar2
       (and ov2
            (select-impassable-pillar-near e3x e3y
                                           #:pillars pillars
                                           #:pathable? pathable?
                                           #:terrain-z terrain-z
                                           #:toward-x bx
                                           #:toward-y by
                                           #:avoid-pts (list pillar1)
                                           #:max-x max-x
                                           #:max-y max-y)))

     ;; Check 3:35-4:15 OWM tech-entropy main-base tech scout trigger
     (define tech-scout-done?
       (and (hash? scout-state)
            (eq? (hash-ref scout-state 'ov-entropy-tech-scout-done? #f) #t)))
     (define tech-scout-window?
       (and (>= frame OVERLORD-TECH-SCOUT-START-FRAME)
            (<= frame OVERLORD-TECH-SCOUT-END-FRAME)
            (fl>= (to-fl owm-tech-entropy 0.0) (to-fl entropy-threshold OVERLORD-TECH-ENTROPY-THRESHOLD))
            (not tech-scout-done?)))

     ;; Check early gas-edge peek on OV #1 when 0 geysers confirmed (including alternating 2-geyser / side-flank sweep)
     (define o1x-init (to-fl (hash-ref ov1 'x bx) bx))
     (define o1y-init (to-fl (hash-ref ov1 'y by) by))
     (when (and mut-scout-st?
                (or (fl<= (pt-dist o1x-init o1y-init enx eny) 22.0)
                    (fl<= (pt-dist o1x-init o1y-init ex ey) 36.0)))
       (hash-set! scout-state 'ov1-reached-nat? #t))
     (define ov1-reached-nat?
       (or (and (hash? scout-state) (eq? (hash-ref scout-state 'ov1-reached-nat? #f) #t))
           (fl<= (pt-dist o1x-init o1y-init enx eny) 22.0)
           (fl<= (pt-dist o1x-init o1y-init ex ey) 36.0)))
     (define ov1-peek-aborted?
       (and (hash? scout-state) (eq? (hash-ref scout-state 'ov1-peek-aborted? #f) #t)))
     (define gas-peek-window?
       (and (>= frame OVERLORD-GAS-PEEK-START-FRAME)
            (<= frame OVERLORD-GAS-PEEK-END-FRAME)
            (= confirmed-enemy-geysers 0)
            ov1-reached-nat?
            (not ov1-peek-aborted?)))

     (define eff-ally-bases
       (if (pair? ally-bases)
           ally-bases
           (if (frame-perception? fp)
               (for/list ([th (in-list (frame-perception-ally-ths fp))]
                          #:when (hash? th))
                 (cons (to-fl (hash-ref th 'x bx) bx)
                       (to-fl (hash-ref th 'y by) by)))
               '())))

     (define outer-ring-enabled?
       (and (>= frame OVERLORD-OUTER-RING-START-FRAME)
            (not enemy-air-aa-seen?)
            (not ov-aborted?)))
     (define max-valid-perim-dist
       (if outer-ring-enabled?
           (fl+ OVERLORD-OUTER-PERIMETER-MAX-DIST 10.0) ; physics: <=54.0t post-4:15 outer-ring / expansion-pad watch bound
           (fl+ OVERLORD-DROP-PERIMETER-MAX-DIST 4.0))) ; physics: <=30.0t inner drop-perimeter ring bound

     (define perim-posts
       (compute-dead-space-drop-perimeter-posts
        bx by nx ny ex ey
        #:count (max 8 (+ 2 (length perim-ovs)))
        #:ally-bases eff-ally-bases
        #:pathable? pathable?
        #:map-width map-width
        #:map-height map-height
        #:avoid-pts (filter values (list pillar1 pillar2))
        #:outer-ring-enabled? outer-ring-enabled?
        #:expansion-pads expansion-pads))

     (define assignments '())
     (define actions '())
     (define active-scout-ids '())
     (define retreated-ids '())

     (define (pillar-impassable-and-aa-safe? pillar-pt)
       (and (pair? pillar-pt)
            (let ([px0 (car pillar-pt)]
                  [py0 (cdr pillar-pt)])
              (and (not enemy-air-aa-seen?)
                   (not (local-aa-threat-point px0 py0 fp enemy-units enemy-buildings OVERLORD-AA-FLEE-RADIUS))
                   (or (for/or ([raw-p (in-list pillars)])
                         (define cp (coerce-xy raw-p px0 py0))
                         (and cp (fl<= (pt-dist px0 py0 (car cp) (cdr cp)) 2.5))) ; physics: 2.5t explicit high-ground pillar match
                       (and (procedure? pathable?)
                            (not (pathable? px0 py0))))))))

     ;; Safe natural vision pod overlooking our natural approach when retreating off enemy side
     (define nat-to-e-dx (fl- ex nx))
     (define nat-to-e-dy (fl- ey ny))
     (define nat-to-e-d (flmax 1.0 (pt-dist 0.0 0.0 nat-to-e-dx nat-to-e-dy)))
     (define safe-nat-pod1
       (cons (clamp-coord (fl+ nx (fl+ (fl* 12.0 (fl/ nat-to-e-dx nat-to-e-d))
                                       (fl* 14.0 px))) 4.0 max-x) ; physics: 18.4t flank vision pod off natural
             (clamp-coord (fl+ ny (fl+ (fl* 12.0 (fl/ nat-to-e-dy nat-to-e-d))
                                       (fl* 14.0 py))) 4.0 max-y)))
     (define safe-nat-pod2
       (cons (clamp-coord (fl+ nx (fl- (fl* 12.0 (fl/ nat-to-e-dx nat-to-e-d))
                                       (fl* 14.0 px))) 4.0 max-x) ; physics: 18.4t opposite flank vision pod off natural
             (clamp-coord (fl+ ny (fl- (fl* 12.0 (fl/ nat-to-e-dy nat-to-e-d))
                                       (fl* 14.0 py))) 4.0 max-y)))

     (define ov1-retreat-to-nat-pod?
       (or ov-aborted?
           (and aa-spotted? (not (pillar-impassable-and-aa-safe? pillar1)))))
     (define ov2-retreat-to-nat-pod?
       (or ov-aborted?
           (and aa-spotted? (not (pillar-impassable-and-aa-safe? pillar2)))))

     (define (record-assignment! uid role tx ty sexp [emit? #t])
       (define eff-sexp (and emit? sexp))
       (set! assignments
             (cons (overlord-vision-assignment uid role tx ty eff-sexp) assignments))
       (when eff-sexp
         (set! actions (cons eff-sexp actions))))

     (define (retreat-step-toward ox oy dest-x dest-y)
       (define d-dest (pt-dist ox oy dest-x dest-y))
       (if (fl> d-dest 22.0) ; physics: 22.0t intermediate step distance
           (cons (clamp-coord (fl+ ox (fl* 14.0 (fl/ (fl- dest-x ox) d-dest))) 4.0 max-x) ; physics: 14.0t step vector
                 (clamp-coord (fl+ oy (fl* 14.0 (fl/ (fl- dest-y oy) d-dest))) 4.0 max-y))
           (cons dest-x dest-y)))

     (define all-friendly-base-pts
       (append (list (cons bx by) (cons nx ny))
               (filter-map (lambda (bp) (coerce-xy bp bx by)) eff-ally-bases)))
     (define (min-dist-to-friendly-base ox oy)
       (for/fold ([bd +inf.0]) ([bp (in-list all-friendly-base-pts)]) ; physics: +inf.0 initial min distance
         (flmin bd (pt-dist ox oy (car bp) (cdr bp)))))
     (define (canonical-post-id px0 py0)
       (cons (exact-round (fl/ px0 2.0)) ; physics: 2.0t grid-quantized vision post ID
             (exact-round (fl/ py0 2.0)))) ; physics: 2.0t grid-quantized vision post ID
     (define (overlord-within-flight-window? u ptx pty prev-frame)
       (define otx (hash-ref u 'order-target-x #f))
       (define oty (hash-ref u 'order-target-y #f))
       (define ords (hash-ref u 'orders '()))
       (define ord0 (and (list? ords) (pair? ords) (hash? (car ords)) (car ords)))
       (or (and (real? otx) (real? oty)
                (fl<= (pt-dist (to-fl otx ptx) (to-fl oty pty) ptx pty) 6.0)) ; physics: <=6.0t active move order match
           (and ord0
                (real? (hash-ref ord0 'target-x #f))
                (real? (hash-ref ord0 'target-y #f))
                (fl<= (pt-dist (to-fl (hash-ref ord0 'target-x ptx) ptx)
                               (to-fl (hash-ref ord0 'target-y pty) pty)
                               ptx pty)
                      6.0)) ; physics: <=6.0t queued order target match
           (and (exact-integer? prev-frame)
                (<= (- frame prev-frame) OVERLORD-EN-ROUTE-WINDOW-FRAMES))))

     ;; Collect Drop-Perimeter Overlords (including OV #1 / OV #2 when retreated off enemy side)
     ;; so ALL perimeter Overlords share one sticky `(overlord-id -> post-id)` assignment table.
     (define drop-perim-pool-rev '())

     ;; Assign OV #1
     (let* ([ox o1x-init]
            [oy o1y-init]
            [hp (to-fl (hash-ref ov1 'hp SC2-OVERLORD-MAX-HP) SC2-OVERLORD-MAX-HP)]
            [mhp (flmax 1.0 (to-fl (hash-ref ov1 'max-hp SC2-OVERLORD-MAX-HP) SC2-OVERLORD-MAX-HP))]
            [aa-pt (local-aa-threat-point ox oy fp enemy-units enemy-buildings OVERLORD-AA-FLEE-RADIUS)]
            [safe-pod1 (if (pair? perim-posts) (car perim-posts) safe-nat-pod1)])
       (cond
         [tech-scout-window?
          ;; Deep main-base tech core flyover when OWM tech entropy is high
          (when (and mut-scout-st? (fl<= (pt-dist ox oy ex ey) 7.5)) ; physics: 7.5t inside 11t Overlord sight cone
            (hash-set! scout-state 'ov-entropy-tech-scout-done? #t))
          (cond
            [(fl< hp (fl* 0.25 mhp)) ; physics: <25% HP critical abort
             (define flee (overlord-flee-waypoint ox oy (or aa-pt (cons ex ey)) (car safe-pod1) (cdr safe-pod1) max-x max-y))
             (set! retreated-ids (cons ov1-id retreated-ids))
             (record-assignment! ov1-id 'aa-retreat (car flee) (cdr flee)
                                 (list 'kite ov1-id (car flee) (cdr flee)))]
            [else
             (define back-x (clamp-coord (fl- ex (fl* 6.0 (fl/ b2e-dx b2e-d))) 4.0 max-x))
             (define back-y (clamp-coord (fl- ey (fl* 6.0 (fl/ b2e-dy b2e-d))) 4.0 max-y))
             (define tgt-x (if (fl<= (pt-dist ox oy ex ey) 8.5) back-x ex))
             (define tgt-y (if (fl<= (pt-dist ox oy ex ey) 8.5) back-y ey))
             (set! active-scout-ids (cons ov1-id active-scout-ids))
             (record-assignment! ov1-id 'main-tech-scout tgt-x tgt-y
                                 (list 'overlord-scout ov1-id tgt-x tgt-y)
                                 (fl>= (pt-dist ox oy tgt-x tgt-y) OVERLORD-ARRIVAL-DEADBAND-TILES))])]
         [(or aa-pt (overlord-damaged-or-under-attack? ov1))
          (when mut-scout-st?
            (hash-set! scout-state 'ov1-peek-aborted? #t)
            (hash-set! scout-state 'enemy-aa-spotted? #t)
            (when (or enemy-air-aa-seen? (overlord-damaged-or-under-attack? ov1))
              (hash-set! scout-state 'opening-overlord-aborted? #t)
              (set! ov-aborted? #t)))
          (define retreat-anchor
            (if (and (pillar-impassable-and-aa-safe? pillar1)
                     (not (overlord-damaged-or-under-attack? ov1)))
                pillar1
                safe-pod1))
          (define flee (overlord-flee-waypoint ox oy (or aa-pt (cons enx eny))
                                              (car retreat-anchor) (cdr retreat-anchor) max-x max-y))
          (set! retreated-ids (cons ov1-id retreated-ids))
          (record-assignment! ov1-id 'aa-retreat (car flee) (cdr flee)
                              (list 'kite ov1-id (car flee) (cdr flee)))]
         [(and gas-peek-window? (not aa-spotted?))
          (when (and mut-scout-st? (not (memv ov1-id tracked-ids)))
            (hash-set! scout-state 'opening-overlord-ids (cons ov1-id tracked-ids)))
          (define parsed-geysers
            (filter-map (lambda (g) (coerce-xy g ex ey)) enemy-main-geysers))
          (define-values (peek-x peek-y)
            (cond
              [(pair? parsed-geysers)
               (define app-x (fl+ (fl* 0.65 enx) (fl* 0.35 bx)))
               (define app-y (fl+ (fl* 0.65 eny) (fl* 0.35 by)))
               (define (geyser->edge gp)
                 (define gx (car gp)) (define gy (cdr gp))
                 (define adx (fl- app-x gx)) (define ady (fl- app-y gy))
                 (define ad (flmax 1.0 (pt-dist 0.0 0.0 adx ady)))
                 (values (clamp-coord (fl+ gx (fl* 7.5 (fl/ adx ad))) 4.0 max-x)
                         (clamp-coord (fl+ gy (fl* 7.5 (fl/ ady ad))) 4.0 max-y)))
               (define ng (length parsed-geysers))
               (define gidx0 (if (hash? scout-state) (modulo (max 0 (hash-ref scout-state 'ov1-geyser-idx 0)) ng) 0))
               (define-values (ex0 ey0) (geyser->edge (list-ref parsed-geysers gidx0)))
               (if (and (> ng 1) (fl<= (pt-dist ox oy ex0 ey0) 3.5))
                   (let ([nxt (modulo (add1 gidx0) ng)])
                     (when mut-scout-st? (hash-set! scout-state 'ov1-geyser-idx nxt))
                     (geyser->edge (list-ref parsed-geysers nxt)))
                   (values ex0 ey0))]
              [else
               (define d-enx (fl- enx ex)) (define d-eny (fl- eny ey))
               (define d-en (pt-dist 0.0 0.0 d-enx d-eny))
               (define ux (if (fl> d-en 1.0) (fl/ d-enx d-en) (fl/ b2e-dx b2e-d)))
               (define uy (if (fl> d-en 1.0) (fl/ d-eny d-en) (fl/ b2e-dy b2e-d)))
               (define ppx (fl- 0.0 uy)) (define ppy ux)
               (define s0 (if (hash? scout-state) (to-fl (hash-ref scout-state 'ov1-peek-side 1.0) 1.0) 1.0))
               (define sx0 (clamp-coord (fl+ ex (fl+ (fl* 5.5 ux) (fl* s0 (fl* 7.5 ppx)))) 4.0 max-x))
               (define sy0 (clamp-coord (fl+ ey (fl+ (fl* 5.5 uy) (fl* s0 (fl* 7.5 ppy)))) 4.0 max-y))
               (define eff-s
                 (if (fl<= (pt-dist ox oy sx0 sy0) 4.0)
                     (let ([ns (fl- 0.0 s0)])
                       (when mut-scout-st? (hash-set! scout-state 'ov1-peek-side ns))
                       ns)
                     s0))
               (values (clamp-coord (fl+ ex (fl+ (fl* 5.5 ux) (fl* eff-s (fl* 7.5 ppx)))) 4.0 max-x)
                       (clamp-coord (fl+ ey (fl+ (fl* 5.5 uy) (fl* eff-s (fl* 7.5 ppy)))) 4.0 max-y))]))
          (set! active-scout-ids (cons ov1-id active-scout-ids))
          (record-assignment! ov1-id 'main-gas-peek peek-x peek-y
                              (list 'overlord-scout ov1-id peek-x peek-y)
                              (fl>= (pt-dist ox oy peek-x peek-y) OVERLORD-ARRIVAL-DEADBAND-TILES))]
         [(and ov1-retreat-to-nat-pod?
               (fl> (min-dist-to-friendly-base ox oy) (fl+ OVERLORD-DROP-PERIMETER-MAX-DIST 4.0))) ; physics: >30.0t deep cross-map retreat
          (define step-pt (retreat-step-toward ox oy (car safe-pod1) (cdr safe-pod1)))
          (set! retreated-ids (cons ov1-id retreated-ids))
          (record-assignment! ov1-id 'aa-retreat (car step-pt) (cdr step-pt)
                              (list 'kite ov1-id (car step-pt) (cdr step-pt))
                              (fl>= (pt-dist ox oy (car step-pt) (cdr step-pt)) OVERLORD-ARRIVAL-DEADBAND-TILES))]
         [ov1-retreat-to-nat-pod?
          (set! drop-perim-pool-rev (cons ov1 drop-perim-pool-rev))]
         [else
          (define p1x (car pillar1))
          (define p1y (cdr pillar1))
          (when (and aa-spotted? (fl>= (pt-dist ox oy p1x p1y) OVERLORD-ARRIVAL-DEADBAND-TILES))
            (set! retreated-ids (cons ov1-id retreated-ids)))
          (set! active-scout-ids (cons ov1-id active-scout-ids))
          (record-assignment! ov1-id 'pillar-enemy-nat p1x p1y
                              (list 'overlord-scout ov1-id p1x p1y)
                              (fl>= (pt-dist ox oy p1x p1y) OVERLORD-ARRIVAL-DEADBAND-TILES))]))

     ;; Assign OV #2
     (when (and ov2 pillar2)
       (define ox (to-fl (hash-ref ov2 'x bx) bx))
       (define oy (to-fl (hash-ref ov2 'y by) by))
       (define aa-pt (local-aa-threat-point ox oy fp enemy-units enemy-buildings OVERLORD-AA-FLEE-RADIUS))
       (define safe-pod2 (if (>= (length perim-posts) 2) (cadr perim-posts) safe-nat-pod2))
       (cond
         [(or aa-pt (overlord-damaged-or-under-attack? ov2))
          (when mut-scout-st?
            (hash-set! scout-state 'enemy-aa-spotted? #t)
            (when (or enemy-air-aa-seen? (overlord-damaged-or-under-attack? ov2))
              (hash-set! scout-state 'opening-overlord-aborted? #t)
              (set! ov-aborted? #t)))
          (define retreat-anchor
            (if (and (pillar-impassable-and-aa-safe? pillar2)
                     (not (overlord-damaged-or-under-attack? ov2)))
                pillar2
                safe-pod2))
          (define flee (overlord-flee-waypoint ox oy (or aa-pt (cons e3x e3y))
                                              (car retreat-anchor) (cdr retreat-anchor) max-x max-y))
          (set! retreated-ids (cons ov2-id retreated-ids))
          (record-assignment! ov2-id 'aa-retreat (car flee) (cdr flee)
                              (list 'kite ov2-id (car flee) (cdr flee)))]
         [(and ov2-retreat-to-nat-pod?
               (fl> (min-dist-to-friendly-base ox oy) (fl+ OVERLORD-DROP-PERIMETER-MAX-DIST 4.0))) ; physics: >30.0t deep cross-map retreat
          (define step-pt (retreat-step-toward ox oy (car safe-pod2) (cdr safe-pod2)))
          (set! retreated-ids (cons ov2-id retreated-ids))
          (record-assignment! ov2-id 'aa-retreat (car step-pt) (cdr step-pt)
                              (list 'kite ov2-id (car step-pt) (cdr step-pt))
                              (fl>= (pt-dist ox oy (car step-pt) (cdr step-pt)) OVERLORD-ARRIVAL-DEADBAND-TILES))]
         [ov2-retreat-to-nat-pod?
          (set! drop-perim-pool-rev (cons ov2 drop-perim-pool-rev))]
         [else
          (define p2x (car pillar2))
          (define p2y (cdr pillar2))
          (set! active-scout-ids (cons ov2-id active-scout-ids))
          (record-assignment! ov2-id 'pillar-enemy-third p2x p2y
                              (list 'overlord-scout ov2-id p2x p2y)
                              (fl>= (pt-dist ox oy p2x p2y) OVERLORD-ARRIVAL-DEADBAND-TILES))]))
     (when (and ov2 (not pillar2))
       (set! drop-perim-pool-rev (cons ov2 drop-perim-pool-rev)))

     ;; Screen OV #3 .. #N for local AA threat or deep stranded retreat, else enroll into sticky perimeter pool
     (for ([ov (in-list perim-ovs)])
       (define oid (hash-ref ov 'id 0))
       (define ox (to-fl (hash-ref ov 'x bx) bx))
       (define oy (to-fl (hash-ref ov 'y by) by))
       (define aa-pt (local-aa-threat-point ox oy fp enemy-units enemy-buildings OVERLORD-AA-FLEE-RADIUS))
       (cond
         [(or aa-pt (overlord-damaged-or-under-attack? ov))
          (define flee (overlord-flee-waypoint ox oy (or aa-pt (cons ex ey)) safe-home-x safe-home-y max-x max-y))
          (set! retreated-ids (cons oid retreated-ids))
          (record-assignment! oid 'aa-retreat (car flee) (cdr flee)
                              (list 'kite oid (car flee) (cdr flee)))]
         [(and (or ov-aborted?
                   (and aa-spotted? (not outer-ring-enabled?)))
               (fl> (min-dist-to-friendly-base ox oy) max-valid-perim-dist)) ; physics: outside valid safe perimeter ring
          (define step-pt (retreat-step-toward ox oy safe-home-x safe-home-y))
          (set! retreated-ids (cons oid retreated-ids))
          (record-assignment! oid 'aa-retreat (car step-pt) (cdr step-pt)
                              (list 'kite oid (car step-pt) (cdr step-pt))
                              (fl>= (pt-dist ox oy (car step-pt) (cdr step-pt)) OVERLORD-ARRIVAL-DEADBAND-TILES))]
         [else
          (set! drop-perim-pool-rev (cons ov drop-perim-pool-rev))]))

     ;; Unified Sticky Vision-Post Allocator (`overlord-id -> post-id` persisted in `scout-state`):
     ;; Once assigned to a valid safe vision post (within <=20.0t or already en route),
     ;; keep assignment sticky unless Overlord dies/morphs/flees AA or an unassigned post
     ;; saves >=10.0t travel distance after >=180f (8.0s) reassignment cooldown.
     (define drop-pool
       (sort (reverse drop-perim-pool-rev)
             <
             #:key (lambda (u) (let ([id (hash-ref u 'id 0)]) (if (real? id) id 0)))))
     (define sticky-ht
       (if mut-scout-st?
           (let ([existing (hash-ref scout-state 'ov-post-assignments #f)])
             (if (and (hash? existing) (not (immutable? existing)))
                 existing
                 (let ([ht (make-hasheqv)])
                   (hash-set! scout-state 'ov-post-assignments ht)
                   ht)))
           (make-hasheqv)))
     ;; Prune dead, morphed, or AA-fleeing Overlords from `sticky-ht`
     (define live-drop-id-ht
       (for/hasheqv ([ov (in-list drop-pool)])
         (values (hash-ref ov 'id 0) #t)))
     (for ([k (in-list (hash-keys sticky-ht))])
       (unless (hash-has-key? live-drop-id-ht k)
         (hash-remove! sticky-ht k)))

     (define raw-perim-cands
       (if (pair? perim-posts)
           perim-posts
           (list safe-nat-pod1 safe-nat-pod2)))
     (define safe-perim-posts
       (filter (lambda (pt)
                 (not (local-aa-threat-point (car pt) (cdr pt) fp enemy-units enemy-buildings OVERLORD-AA-FLEE-RADIUS)))
               raw-perim-cands))

     (define claimed-posts '())
     (define (post-already-claimed? px0 py0)
       (for/or ([cp (in-list claimed-posts)])
         (fl< (pt-dist px0 py0 (car cp) (cdr cp)) OVERLORD-POST-MATCH-TOL-TILES)))
     (define (unclaimed-safe-posts)
       (filter (lambda (pt) (not (post-already-claimed? (car pt) (cdr pt))))
               safe-perim-posts))

     (define assigned-post-by-oid (make-hasheqv))
     (define unassigned-drop-ovs '())

     ;; Pass 1: Retain sticky posts for Overlords with valid safe persisted posts
     (for ([ov (in-list drop-pool)])
       (define oid (hash-ref ov 'id 0))
       (define ox (to-fl (hash-ref ov 'x bx) bx))
       (define oy (to-fl (hash-ref ov 'y by) by))
       (define prev (hash-ref sticky-ht oid #f))
       (cond
         [(and (vector? prev) (>= (vector-length prev) 4))
          (define prev-px (to-fl (vector-ref prev 1) ox))
          (define prev-py (to-fl (vector-ref prev 2) oy))
          (define prev-f (let ([vf (vector-ref prev 3)]) (if (exact-integer? vf) vf 0)))
          (define avail (unclaimed-safe-posts))
          (define matched-cand
            (and (pair? avail)
                 (let ([best (argmin (lambda (pt) (pt-dist prev-px prev-py (car pt) (cdr pt))) avail)])
                   (and (fl<= (pt-dist prev-px prev-py (car best) (cdr best)) OVERLORD-POST-MATCH-TOL-TILES)
                        best))))
          (define prev-still-safe-standalone?
            (and (not matched-cand)
                 (not (post-already-claimed? prev-px prev-py))
                 (not (local-aa-threat-point prev-px prev-py fp enemy-units enemy-buildings OVERLORD-AA-FLEE-RADIUS))
                 (fl<= (min-dist-to-friendly-base prev-px prev-py) max-valid-perim-dist))) ; physics: valid perimeter ring
          (define cur-post (or matched-cand (and prev-still-safe-standalone? (cons prev-px prev-py))))
          (define sticky-eligible?
            (and cur-post
                 (or (fl<= (pt-dist ox oy (car cur-post) (cdr cur-post)) OVERLORD-STICKY-POST-RADIUS-TILES)
                     (overlord-within-flight-window? ov (car cur-post) (cdr cur-post) prev-f))))
          (cond
            [sticky-eligible?
             (define cur-d (pt-dist ox oy (car cur-post) (cdr cur-post)))
             (define cd-ready? (>= (- frame prev-f) OVERLORD-STICKY-REASSIGN-CD-FRAMES))
             (define closer-unassigned
               (and cd-ready?
                    (pair? avail)
                    (let ([best-u (argmin (lambda (pt) (pt-dist ox oy (car pt) (cdr pt))) avail)])
                      (and (fl<= (fl+ (pt-dist ox oy (car best-u) (cdr best-u))
                                      OVERLORD-STICKY-REASSIGN-SAVE-TILES)
                                 cur-d)
                           best-u))))
             (define chosen (or closer-unassigned cur-post))
             (define chosen-f (if closer-unassigned frame prev-f))
             (set! claimed-posts (cons chosen claimed-posts))
             (hash-set! sticky-ht oid (vector (canonical-post-id (car chosen) (cdr chosen))
                                              (car chosen) (cdr chosen) chosen-f))
             (hash-set! assigned-post-by-oid oid chosen)]
            [else
             (hash-remove! sticky-ht oid)
             (set! unassigned-drop-ovs (cons ov unassigned-drop-ovs))])]
         [else
          (set! unassigned-drop-ovs (cons ov unassigned-drop-ovs))]))

     ;; Pass 2: Greedily match remaining unassigned Overlords by shortest travel distance
     (let loop-unassigned ([rem-ovs (reverse unassigned-drop-ovs)])
       (when (pair? rem-ovs)
         (define avail (unclaimed-safe-posts))
         (cond
           [(pair? avail)
            (define best-pair #f)
            (define best-d +inf.0) ; physics: +inf.0 initial min travel distance
            (for* ([ov (in-list rem-ovs)]
                   [pt (in-list avail)])
              (define ox (to-fl (hash-ref ov 'x bx) bx))
              (define oy (to-fl (hash-ref ov 'y by) by))
              (define d (pt-dist ox oy (car pt) (cdr pt)))
              (when (fl< d best-d)
                (set! best-d d)
                (set! best-pair (cons ov pt))))
            (define chosen-ov (car best-pair))
            (define chosen-pt (cdr best-pair))
            (define oid (hash-ref chosen-ov 'id 0))
            (set! claimed-posts (cons chosen-pt claimed-posts))
            (hash-set! sticky-ht oid (vector (canonical-post-id (car chosen-pt) (cdr chosen-pt))
                                             (car chosen-pt) (cdr chosen-pt) frame))
            (hash-set! assigned-post-by-oid oid chosen-pt)
            (loop-unassigned (filter (lambda (u) (not (equal? (hash-ref u 'id 0) oid))) rem-ovs))]
           [else
            ;; Surplus Overlords beyond perimeter ring hold deterministic tag-hash home reserve
            (for ([ov (in-list rem-ovs)])
              (define oid (hash-ref ov 'id 0))
              (define ang (fl* (exact->inexact (modulo (max 0 oid) 8)) 0.7853981633974483)) ; physics: 2*pi/8 octant spacing
              (define rpt
                (cons (clamp-coord (fl+ safe-home-x (fl* 4.0 (cos ang))) 4.0 max-x)
                      (clamp-coord (fl+ safe-home-y (fl* 4.0 (sin ang))) 4.0 max-y)))
              (hash-set! sticky-ht oid (vector (canonical-post-id (car rpt) (cdr rpt))
                                               (car rpt) (cdr rpt) frame))
              (hash-set! assigned-post-by-oid oid rpt))])))

     ;; Emit Drop-Perimeter assignments in deterministic order
     (for ([ov (in-list drop-pool)])
       (define oid (hash-ref ov 'id 0))
       (define ox (to-fl (hash-ref ov 'x bx) bx))
       (define oy (to-fl (hash-ref ov 'y by) by))
       (define post (hash-ref assigned-post-by-oid oid #f))
       (when post
         (define px0 (car post))
         (define py0 (cdr post))
         (record-assignment! oid 'drop-perimeter px0 py0
                             (list 'overlord-scout oid px0 py0)
                             (fl>= (pt-dist ox oy px0 py0) OVERLORD-ARRIVAL-DEADBAND-TILES))))

     (overlord-vision-plan
      (reverse assignments)
      (reverse actions)
      (reverse active-scout-ids)
      (reverse retreated-ids))]))

(define (overlord-vision-plan->sexps plan)
  (if (overlord-vision-plan? plan)
      (overlord-vision-plan-actions plan)
      '()))

(define (step-overlord-vision-network! obs
                                       #:perception [fp #f]
                                       #:owm-tech-entropy [owm-tech-entropy 0.0]
                                       #:entropy-threshold [entropy-threshold OVERLORD-TECH-ENTROPY-THRESHOLD]
                                       #:scout-state [scout-state #f])
  (define h (if (hash? obs) obs (hasheq)))
  (define ally-units (hash-ref h 'ally-units '()))
  (define plan
    (plan-overlord-vision-network
     (if (list? ally-units) ally-units '())
     #:frame (let ([f (hash-ref h 'frame 0)]) (if (exact-integer? f) f 0))
     #:base-x (hash-ref h 'base-x SC2-DEFAULT-HOME-BASE-X)
     #:base-y (hash-ref h 'base-y SC2-DEFAULT-HOME-BASE-Y)
     #:nat-x (hash-ref h 'natural-x SC2-DEFAULT-NATURAL-X)
     #:nat-y (hash-ref h 'natural-y SC2-DEFAULT-NATURAL-Y)
     #:enemy-x (hash-ref h 'enemy-x SC2-DEFAULT-ENEMY-BASE-X)
     #:enemy-y (hash-ref h 'enemy-y SC2-DEFAULT-ENEMY-BASE-Y)
     #:enemy-nat-x (hash-ref h 'enemy-natural-x #f)
     #:enemy-nat-y (hash-ref h 'enemy-natural-y #f)
     #:enemy-third-x (hash-ref h 'enemy-third-x #f)
     #:enemy-third-y (hash-ref h 'enemy-third-y #f)
     #:enemy-units (let ([eu (hash-ref h 'enemy-units '())]) (if (list? eu) eu '()))
     #:enemy-buildings (let ([eb (hash-ref h 'enemy-buildings '())]) (if (list? eb) eb '()))
     #:ally-bases (let ([ab (hash-ref h 'ally-bases '())]) (if (list? ab) ab '()))
     #:pillars (let ([pl (hash-ref h 'pillars '())]) (if (list? pl) pl '()))
     #:enemy-main-geysers (let ([gs (hash-ref h 'enemy-main-geysers '())]) (if (list? gs) gs '()))
     #:confirmed-enemy-geysers (let ([cg (hash-ref h 'confirmed-enemy-geysers -1)]) (if (exact-integer? cg) cg -1))
     #:pathable? (hash-ref h 'pathable? #f)
     #:terrain-z (hash-ref h 'terrain-z #f)
     #:map-width (hash-ref h 'map-width SC2-DEFAULT-MAP-WIDTH)
     #:map-height (hash-ref h 'map-height SC2-DEFAULT-MAP-HEIGHT)
     #:perception fp
     #:owm-tech-entropy owm-tech-entropy
     #:entropy-threshold entropy-threshold
     #:scout-state scout-state
     #:expansion-pads (let ([ep (hash-ref h 'expansion-pads '())]) (if (list? ep) ep '()))))
  (overlord-vision-plan-actions plan))
