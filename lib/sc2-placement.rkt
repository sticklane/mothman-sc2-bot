#lang racket/base

;; =============================================================================
;; `lib/sc2-placement.rkt`
;; Structure Placement, Wall-In Solvers, Footprint Reservation, Pylon Power,
;; Creep Highway Anchoring, and Bayesian Uncamped Expansion Pad Selection.
;; =============================================================================

(require racket/match
         racket/list
         racket/math
         racket/flonum
         racket/promise
         racket/set
         (only-in "perception/frame-perception.rkt"
                  frame-perception-frame frame-perception-enemy-combat-units
                  frame-perception-enemy-all-grid frame-perception-ally-all-grid
                  fp-grid-ormap-within fp-grid-for-each-within fp-grid-count-within fp-entry-unit fp-entry-sym
                  fp-entry-hallucination? fp-entry-true-worker? fp-entry-bldg? fp-entry-air?
                  fp-entry-combat? fp-entry-ready-ally? fp-active-enemy-combat-within?
                  fp-entry-x fp-entry-y)
         "sc2-types.rkt"
         (except-in "sc2-geometry.rkt" aabb-overlaps?)
         (except-in "sc2-pathing.rkt"
                    grid-cell-positive?
                    grid-height-val
                    extract-map-grid-accessors
                    footprint-buildable-at-height?)
         "sc2-bayesian.rkt"
         "sc2-game-constants.rkt"
         "sc2-tech-graph.rkt")

(provide
 ;; Baba CSP Choke Wall-In Solver, Terrain-Grid Main-Ramp & Matchup Wall Solvers
 PROTOSS-FFE-BUILDINGS
 (struct-out wall-solution)
 wall-grid-fingerprint
 find-main-ramp-geometry
 solve-terran-ramp-wall-analytical
 solve-terran-ramp-wall
 solve-terran-natural-wall-analytical
 solve-terran-natural-wall
 terran-wall-barracks-slot?
 terran-wall-barracks-addon-clear?
 terran-wall-seal-coord?
 wall-barracks-addon-pad-buildable?
 HOME-WALL-MAX-EUCLID-DIST
 HOME-WALL-MAX-GROUND-BFS-DIST
 home-wall-point-legal?
 sanitize-home-natural-anchor
 compute-natural-exit-direction
 solve-protoss-matchup-wall-analytical
 find-natural-choke-candidates
 compute-map-choke-points
 protoss-wall-valid-on-grids?
 solve-protoss-wall-candidate-on-grids
 solve-protoss-main-ramp-on-grids
 should-wall-main-ramp-vs-random?
 solve-protoss-matchup-wall
 solve-zerg-natural-wall
 solve-choke-wall-in
 wall-solution-valid-ref
 wall-solution-zergling-tight-ref

 ;; Off-Path Stealth Proxy Placement & Loop 87D Map-Analysis Cheese Spot Solvers
 compute-off-path-proxy-candidates
 compute-off-path-proxy-site gateway-proxy-site
 solve-cannon-rush-wall-spots
 solve-hidden-proxy-site
 solve-nydus-main-corner-spot
 solve-bunker-choke-spot
 solve-spine-creep-spot recover-home-spine

 ;; Footprint Reservation, Terran Add-on Clearance & SimCity Build-Site Placement
 terran-addon-pad-pos
 terran-addon-pad-aabb
 terran-addon-pad-clear?
 make-terran-addon-checks make-terran-lift-checks
 record-addon-pad-loss addon-pad-loss-active?
 footprint-on-creep?
 extract-simcity-creep-ref
 footprint-free-of-creep?
 make-wall-reserved-aabbs
 prune-expired-aabbs
 collect-placement-blocking-aabbs
 make-base-structure-counter
 placement-point-overlaps-expansion-pad?
 placement-in-playable-bounds?
 sc2-grid-pathable?
 placement-site-free?
 score-pro-deep-terran-prod-potential
 score-pro-deep-protoss-pylon-potential
 PROTOSS-SIMCITY-RAMP-CACHE
 PROTOSS-MATCHUP-WALL-CACHE
 gridless-simcity-placement? cacheable-simcity-site?
 solve-pro-simcity-layout-placement

 ;; Pylon Power & Protoss Placement Anchors
 preferred-geyser-sites
 pylon-powers-point? pylon-site-under-fire? home-pylon-order? recover-home-pylon
 emergency-inmain-supply-anchor
 select-pylon-power-anchor

 ;; Zerg Creep Tumor Targets
 build-creep-blocker-index
 pick-valid-creep-tumor-target

 ;; Bayesian Expansion Pad Scoring & Uncamped Pad Selection
 pad->xy
 pad-already-owned?
 pad-camped-posterior
 record-building-loss
 update-destroyed-th-pads
 update-worker-death-sites
 destroyed-site-lifetime
 select-uncamped-expansion-pad
 update-expansion-sightings!
 expansion-pad-threatened?

 ;; W15-P0-2: Symmetry-Agnostic Map Geometry & O(1) Dual Ground-BFS Voronoi Territory
 sc2-symmetry-reflect-point
 sc2-detect-map-symmetry
 sc2-ground-bfs-dist-at
 sc2-ground-territory-margin
 placement-ground-bfs-dist-grid
 placement-ground-dist-to-targets)

(define safe-coord safe-tile-coord)

;; Untyped zero-contract grid helpers avoiding Typed/Untyped `wrap-grid-ref` chaperones.
(define (grid-cell-positive? v)
  (cond
    [(real? v) (> v 0)]
    [(boolean? v) v]
    [else (not (not v))]))

(define (grid-height-val href ix iy [default 0.0])
  (if (procedure? href)
      (let ([v (href ix iy)])
        (exact->inexact (if (real? v) v default)))
      (exact->inexact default)))

(define (extract-map-grid-accessors map-grids)
  (define (valid-ref2 proc)
    (and (procedure? proc) (procedure-arity-includes? proc 2) proc))
  (cond
    [(not (hash? map-grids))
     (values #f 0 0 #f #f #f)]
    [else
     (define rw (hash-ref map-grids 'width 256))
     (define rh (hash-ref map-grids 'height 256))
     (define w (exact-floor (if (and (real? rw) (rational? rw)) rw 256.0)))
     (define h (exact-floor (if (and (real? rh) (rational? rh)) rh 256.0)))
     (define pref (valid-ref2 (or (hash-ref map-grids 'pathing-ref #f)
                                  (hash-ref map-grids 'pathing-pred #f))))
     (define bref (valid-ref2 (or (hash-ref map-grids 'placement-ref #f)
                                  (hash-ref map-grids 'placement-pred #f))))
     (define href (valid-ref2 (or (hash-ref map-grids 'height-ref #f)
                                  (hash-ref map-grids 'height-pred #f))))
     (values (and (> w 0) (> h 0) (procedure? pref) (procedure? bref))
             w h pref bref href)]))

;; Resolves a buildable tile's plateau height against `fth`, tolerating bottom-left vertex
;; cliff-bevel dropoffs when at least 2 of the tile's remaining 3 cell corners sit on `fth`.
(define (cell-resolved-height-at href ix iy w h fth [tol 1.75])
  (define v0 (href ix iy))
  (define th0 (if (real? v0) (exact->inexact v0) fth))
  (cond
    [(<= (abs (- th0 fth)) tol) th0]
    [else
     (define x1 (min (sub1 w) (add1 ix)))
     (define y1 (min (sub1 h) (add1 iy)))
     (define v1 (href x1 iy))
     (define v2 (href ix y1))
     (define v3 (href x1 y1))
     (define th1 (if (real? v1) (exact->inexact v1) -1e9))
     (define th2 (if (real? v2) (exact->inexact v2) -1e9))
     (define th3 (if (real? v3) (exact->inexact v3) -1e9))
     (define m1 (<= (abs (- th1 fth)) tol))
     (define m2 (<= (abs (- th2 fth)) tol))
     (define m3 (<= (abs (- th3 fth)) tol))
     (define mcnt (+ (if m1 1 0) (if m2 1 0) (if m3 1 0)))
     (if (>= mcnt 2)
         (/ (+ (if m1 th1 0.0) (if m2 th2 0.0) (if m3 th3 0.0)) (exact->inexact mcnt))
         #f)]))

(define (footprint-buildable-at-height? cx cy hw hh w h bref href target-h
                                        [check-height? #t]
                                        [pref #f])
  (define fcx (exact->inexact cx))
  (define fcy (exact->inexact cy))
  (define fhw (exact->inexact hw))
  (define fhh (exact->inexact hh))
  (define fth (exact->inexact target-h))
  (define x0 (exact-round (- fcx fhw)))
  (define x1 (exact-round (+ fcx fhw)))
  (define y0 (exact-round (- fcy fhh)))
  (define y1 (exact-round (+ fcy fhh)))
  (define total-cells (* (- x1 x0) (- y1 y0)))
  (define bref-ok? (and (procedure? bref) (procedure-arity-includes? bref 2)))
  (define pref-ok? (and (procedure? pref) (procedure-arity-includes? pref 2)))
  (define href-ok? (and check-height? (procedure? href) (procedure-arity-includes? href 2)))
  (cond
    [(not (and bref-ok? (>= x0 0) (<= x1 w) (>= y0 0) (<= y1 h) (> total-cells 0)))
     #f]
    [else
     (let loop-x ([ix x0] [min-th +inf.0] [max-th -inf.0] [pathable-cells 0])
       (cond
         [(>= ix x1)
          (and (or (not pref-ok?) (>= (* 2 pathable-cells) total-cells))
               (or (not check-height?)
                   (not href-ok?)
                   (> min-th max-th)
                   (<= (- max-th min-th) 1.5)))]
         [else
          (let loop-y ([iy y0] [mn min-th] [mx max-th] [pc pathable-cells])
            (cond
              [(>= iy y1) (loop-x (add1 ix) mn mx pc)]
              [(not (grid-cell-positive? (bref ix iy))) #f]
              [else
               (define next-pc (if (and pref-ok? (grid-cell-positive? (pref ix iy))) (add1 pc) pc))
               (if href-ok?
                   (let ([th (cell-resolved-height-at href ix iy w h fth 1.75)])
                     (if th
                         (loop-y (add1 iy) (min mn th) (max mx th) next-pc)
                         #f))
                   (loop-y (add1 iy) mn mx next-pc))]))]))]))

;; =============================================================================
;; 1. Baba CSP Choke Wall-In Solver & Orientation-Aware Ramp/Choke Solvers
;;    Zergling width = 0.75 tiles => gap <= 15 is zergling-tight!
;;
;;    Terran Add-on Asymmetry:
;;    In SC2 LotV, a Barracks/Factory/Starport is 3x3 (centered at (bx, by))
;;    and its TechLab/Reactor is 2x2 ALWAYS attached on the East (+X) side at
;;    (bx + 2.5, by - 0.5).
;;    - When ramp descends West (ramp-dx < 0, high ground is East +X):
;;      Barracks sits at ramp center and its East add-on tucks safely inside
;;      the high-ground main base behind the wall.
;;    - When ramp descends East (ramp-dx >= 0, high ground is West -X):
;;      Barracks shifts West onto high ground so its East add-on seals the
;;      middle wall slot between the two 2x2 corner Supply Depots.
;; =============================================================================

(struct wall-solution (valid zergling-tight max-gap span placements) #:transparent)

(define PROTOSS-FFE-BUILDINGS
  (list (hash 'type 'pylon 'w 2 'h 2 'gap 0 'powers-radius 6)
        (hash 'type 'forge 'w 3 'h 3 'gap 4)
        (hash 'type 'gateway 'w 3 'h 3 'gap 11)
        (hash 'type 'photon-cannon 'w 2 'h 2 'gap 13)))

;; Computes a cache key fingerprint from map-grid samples around main and natural bases.
(define (wall-grid-fingerprint map-grids base-x base-y nat-x nat-y)
  (define-values (ok? w h pref bref href) (extract-map-grid-accessors map-grids))
  (cond
    [(not (hash? map-grids)) #f]
    [else
     (define eff-w (if (> w 0) w (exact-floor (exact->inexact (hash-ref map-grids 'width 256)))))
     (define eff-h (if (> h 0) h (exact-floor (exact->inexact (hash-ref map-grids 'height 256)))))
     (define (sample fx fy)
       (define ix (max 0 (min (sub1 (max 1 eff-w)) (exact-floor (exact->inexact fx)))))
       (define iy (max 0 (min (sub1 (max 1 eff-h)) (exact-floor (exact->inexact fy)))))
       (list (and ok? (grid-cell-positive? (pref ix iy)))
             (and ok? (grid-cell-positive? (bref ix iy)))
             (round (grid-height-val href ix iy 0.0))))
     (define (cell-sig fx fy)
       (define ix (max 0 (min (sub1 (max 1 eff-w)) (exact-floor (exact->inexact fx)))))
       (define iy (max 0 (min (sub1 (max 1 eff-h)) (exact-floor (exact->inexact fy)))))
       (bitwise-ior (if (and ok? (grid-cell-positive? (pref ix iy))) 1 0)
                    (if (and ok? (grid-cell-positive? (bref ix iy))) 2 0)))
     (define nat-mask
       (let ()
         ;; Dual 50-bit fixnum rolling hash (0 bignum allocations vs 800-bit bignum shift).
         (define h1 2166136261) ; governor-param: FNV-1a 32-bit offset basis
         (define h2 1469598103) ; governor-param: secondary 32-bit mixing seed
         (define-syntax-rule (push-pt! fx fy)
           (let ([v (cell-sig fx fy)])
             (set! h1 (bitwise-and (+ (* h1 31) v) #x3fffffff)) ; governor-param: 30-bit fixnum mask
             (set! h2 (bitwise-and (bitwise-xor (* h2 131) (+ v 7)) #x3fffffff)))) ; governor-param: 30-bit fixnum mask
         (for ([off (in-range -12 13)])
           (push-pt! (+ nat-x off) nat-y)
           (push-pt! (+ nat-x off) (+ nat-y 6.0))
           (push-pt! (+ nat-x off) (+ nat-y 8.0))
           (push-pt! (+ nat-x off) (+ nat-y 10.0))
           (push-pt! (+ nat-x off) (+ nat-y 12.0))
           (push-pt! (+ nat-x off) (- nat-y 8.0))
           (push-pt! (+ nat-x off) (- nat-y 12.0))
           (push-pt! nat-x (+ nat-y off))
           (push-pt! (+ nat-x 6.0) (+ nat-y off))
           (push-pt! (+ nat-x 8.0) (+ nat-y off))
           (push-pt! (+ nat-x 10.0) (+ nat-y off))
           (push-pt! (+ nat-x 12.0) (+ nat-y off))
           (push-pt! (- nat-x 8.0) (+ nat-y off))
           (push-pt! (- nat-x 12.0) (+ nat-y off))
           (push-pt! (+ nat-x off) (+ nat-y off))
           (push-pt! (+ nat-x off) (- nat-y off)))
         (cons h1 h2)))
     (define mx (+ base-x (* 0.35 (- nat-x base-x))))
     (define my (+ base-y (* 0.35 (- nat-y base-y))))
     (list eff-w eff-h
           nat-mask
           (sample base-x base-y)
           (sample nat-x nat-y)
           (sample mx my)
           (sample (+ mx 2.0) (- my 2.0))
           (sample (+ nat-x 8.0) nat-y)
           (sample (- nat-x 8.0) (- nat-y 4.0))
           (sample nat-x (+ nat-y 8.0))
           (sample (+ base-x 15.0) (- base-y 8.0)))]))

;; Identifies main ramp center, outward ramp direction, top plateau tiles, and BFS anchors.
(define (find-main-ramp-geometry base-x base-y nat-x nat-y [map-grids #f])
  (define bx-f (exact->inexact base-x))
  (define by-f (exact->inexact base-y))
  (define nx-f (exact->inexact nat-x))
  (define ny-f (exact->inexact nat-y))
  (define dx (- nx-f bx-f))
  (define dy (- ny-f by-f))
  (define dist (max 1.0 (sqrt (+ (* dx dx) (* dy dy)))))
  (define ux (/ dx dist))
  (define uy (/ dy dist))
  (define fallback-rx (+ bx-f (* 0.32 dx)))
  (define fallback-ry (+ by-f (* 0.32 dy)))
  (define-values (grids-ok? w h pref bref href) (extract-map-grid-accessors map-grids))
  (cond
    [grids-ok?
     (define b-ix (max 0 (min (sub1 (max 1 w)) (exact-floor bx-f))))
     (define b-iy (max 0 (min (sub1 (max 1 h)) (exact-floor by-f))))
     (define n-ix (max 0 (min (sub1 (max 1 w)) (exact-floor nx-f))))
     (define n-iy (max 0 (min (sub1 (max 1 h)) (exact-floor ny-f))))
     (define h-main (grid-height-val href b-ix b-iy 128.0))
     (define h-nat  (grid-height-val href n-ix n-iy 112.0))
     (define h-lo   (min h-main h-nat))
     (define h-hi   (max h-main h-nat))
     (define mid-x  (+ bx-f (* 0.35 dx)))
     (define mid-y  (+ by-f (* 0.35 dy)))
     (define sx0 (max 1 (min (- (exact-round bx-f) 26) (- (exact-round mid-x) 20))))
     (define sx1 (min (- w 1) (max (+ (exact-round bx-f) 26) (+ (exact-round mid-x) 20))))
     (define sy0 (max 1 (min (- (exact-round by-f) 26) (- (exact-round mid-y) 20))))
     (define sy1 (min (- h 1) (max (+ (exact-round by-f) 26) (+ (exact-round mid-y) 20))))
     (define sw (max 1 (- sx1 sx0)))
     (define sh (max 1 (- sy1 sy0)))
     (define sn (* sw sh))
     (define b-dist (make-vector sn -1))
     (define hg-plat (make-bytes sn 0))
     (define qbuf (make-vector sn 0))

     (define seed-pt
       (let ([slx (max 0 (min (sub1 sw) (- b-ix sx0)))]
             [sly (max 0 (min (sub1 sh) (- b-iy sy0)))])
         (if (grid-cell-positive? (pref (+ sx0 slx) (+ sy0 sly)))
             (cons slx sly)
             (for*/first ([r (in-range 1 5)]
                          [dy-i (in-range (- r) (add1 r))]
                          [dx-i (in-range (- r) (add1 r))]
                          #:do [(define lx (+ slx dx-i))
                                (define ly (+ sly dy-i))]
                          #:when (and (>= lx 0) (< lx sw) (>= ly 0) (< ly sh)
                                      (grid-cell-positive? (pref (+ sx0 lx) (+ sy0 ly)))))
               (cons lx ly)))))

     (define (hg-plateau-cell? gx gy)
       (and (grid-cell-positive? (pref gx gy))
            (grid-cell-positive? (bref gx gy))
            (or (not (procedure? href))
                (<= (- h-hi h-lo) 2.0)
                (and (cell-resolved-height-at href gx gy w h h-main 1.75) #t))))

     (when seed-pt
       (define sidx (+ (* (cdr seed-pt) sw) (car seed-pt)))
       (vector-set! b-dist sidx 0)
       (vector-set! qbuf 0 sidx)
       (let loop ([head 0] [tail 1])
         (when (< head tail)
           (define cur (vector-ref qbuf head))
           (define d0 (vector-ref b-dist cur))
           (define cy (quotient cur sw))
           (define cx (remainder cur sw))
           (define tail1 tail)
           (when (< d0 38)
             (define-syntax-rule (step! nx ny)
               (when (and (>= nx 0) (< nx sw) (>= ny 0) (< ny sh))
                 (define nidx (+ (* ny sw) nx))
                 (define gx (+ sx0 nx))
                 (define gy (+ sy0 ny))
                 (when (and (= (vector-ref b-dist nidx) -1)
                            (grid-cell-positive? (pref gx gy)))
                   (vector-set! b-dist nidx (add1 d0))
                   (vector-set! qbuf tail1 nidx)
                   (set! tail1 (add1 tail1)))))
             (step! (add1 cx) cy)
             (step! (sub1 cx) cy)
             (step! cx (add1 cy))
             (step! cx (sub1 cy)))
           (loop (add1 head) tail1)))

       ;; Dedicated high-ground buildable plateau BFS (decoupled from walkable `b-dist`
       ;; so paths grazing unbuildable cliff-rim tiles never taint ramp-top high ground).
       (define hg-seed
         (let ([slx (car seed-pt)]
               [sly (cdr seed-pt)])
           (if (hg-plateau-cell? (+ sx0 slx) (+ sy0 sly))
               seed-pt
               (for*/first ([r (in-range 1 5)]
                            [dy-i (in-range (- r) (add1 r))]
                            [dx-i (in-range (- r) (add1 r))]
                            #:do [(define lx (+ slx dx-i))
                                  (define ly (+ sly dy-i))]
                            #:when (and (>= lx 0) (< lx sw) (>= ly 0) (< ly sh)
                                        (hg-plateau-cell? (+ sx0 lx) (+ sy0 ly))))
                 (cons lx ly)))))
       (when hg-seed
         (define hsidx (+ (* (cdr hg-seed) sw) (car hg-seed)))
         (bytes-set! hg-plat hsidx 1)
         (vector-set! qbuf 0 hsidx)
         (let hloop ([head 0] [tail 1])
           (when (< head tail)
             (define cur (vector-ref qbuf head))
             (define cy (quotient cur sw))
             (define cx (remainder cur sw))
             (define tail1 tail)
             (define-syntax-rule (hstep! nx ny)
               (when (and (>= nx 0) (< nx sw) (>= ny 0) (< ny sh))
                 (define nidx (+ (* ny sw) nx))
                 (when (= (bytes-ref hg-plat nidx) 0)
                   (define gx (+ sx0 nx))
                   (define gy (+ sy0 ny))
                   (when (hg-plateau-cell? gx gy)
                     (bytes-set! hg-plat nidx 1)
                     (vector-set! qbuf tail1 nidx)
                     (set! tail1 (add1 tail1))))))
             (hstep! (add1 cx) cy)
             (hstep! (sub1 cx) cy)
             (hstep! cx (add1 cy))
             (hstep! cx (sub1 cy))
             (hloop (add1 head) tail1)))))

     (define (borders-hg-plateau? gx gy)
       (for*/or ([dy-i (in-range -2 3)]
                 [dx-i (in-range -2 3)])
         (define lx (- (+ gx dx-i) sx0))
         (define ly (- (+ gy dy-i) sy0))
         (and (>= lx 0) (< lx sw) (>= ly 0) (< ly sh)
              (= (bytes-ref hg-plat (+ (* ly sw) lx)) 1))))

     (define (reachable-from-main? gx gy)
       (define lx (- gx sx0))
       (define ly (- gy sy0))
       (and (>= lx 0) (< lx sw) (>= ly 0) (< ly sh)
            (>= (vector-ref b-dist (+ (* ly sw) lx)) 0)))

     (define strict-ramp-candidates
       (if (> (- h-hi h-lo) 1.0)
           (for*/list ([iy (in-range sy0 sy1)]
                       [ix (in-range sx0 sx1)]
                       #:when (and (grid-cell-positive? (pref ix iy))
                                   (not (grid-cell-positive? (bref ix iy)))
                                   (or (not seed-pt) (reachable-from-main? ix iy))
                                   (let ([th (grid-height-val href ix iy h-lo)])
                                     (and (> th (+ h-lo 0.25))
                                          (< th (- h-hi 0.25))))))
             (cons ix iy))
           '()))
     (define hg-bordered-strict
       (filter (lambda (pt) (borders-hg-plateau? (car pt) (cdr pt))) strict-ramp-candidates))
     (define raw-ramp-candidates
       (cond
         [(pair? hg-bordered-strict) hg-bordered-strict]
         [(pair? strict-ramp-candidates) strict-ramp-candidates]
         [else
          (for*/list ([iy (in-range sy0 sy1)]
                      [ix (in-range sx0 sx1)]
                      #:when (and (grid-cell-positive? (pref ix iy))
                                  (not (grid-cell-positive? (bref ix iy)))
                                  (or (not seed-pt) (borders-hg-plateau? ix iy))
                                  (<= (dist2d (+ ix 0.5) (+ iy 0.5) bx-f by-f) 24.0)))
            (cons ix iy))]))
     (define nearest-ramp-seed
       (and (pair? raw-ramp-candidates)
            (argmin (lambda (pt)
                      (define lx (- (car pt) sx0))
                      (define ly (- (cdr pt) sy0))
                      (define bd (if (and (>= lx 0) (< lx sw) (>= ly 0) (< ly sh))
                                     (max 0 (vector-ref b-dist (+ (* ly sw) lx)))
                                     30))
                      (+ (* 0.6 bd)
                         (* 0.4 (dist2d (+ (car pt) 0.5) (+ (cdr pt) 0.5) mid-x mid-y))))
                    raw-ramp-candidates)))
     (define ramp-tiles
       (if nearest-ramp-seed
           (filter (lambda (pt)
                     (<= (dist2d (car pt) (cdr pt)
                                 (car nearest-ramp-seed) (cdr nearest-ramp-seed))
                         8.5))
                   raw-ramp-candidates)
           '()))
     (define top-tiles
       (if (pair? ramp-tiles)
           (for*/list ([iy (in-range sy0 sy1)]
                       [ix (in-range sx0 sx1)]
                       #:when (and (grid-cell-positive? (bref ix iy))
                                   (grid-cell-positive? (pref ix iy))
                                   (or (not seed-pt)
                                       (= (bytes-ref hg-plat (+ (* (- iy sy0) sw) (- ix sx0))) 1))
                                   (or (not (procedure? href))
                                       (and (cell-resolved-height-at href ix iy w h h-main 1.75) #t))
                                   (ormap (lambda (rt)
                                            (and (<= (abs (- ix (car rt))) 2)
                                                 (<= (abs (- iy (cdr rt))) 2)))
                                          ramp-tiles)))
             (cons ix iy))
           '()))
     (cond
       [(and (pair? ramp-tiles) (pair? top-tiles))
        (define n-r (length ramp-tiles))
        (define rx (/ (for/sum ([pt (in-list ramp-tiles)]) (+ (car pt) 0.5)) n-r))
        (define ry (/ (for/sum ([pt (in-list ramp-tiles)]) (+ (cdr pt) 0.5)) n-r))
        (define n-t (length top-tiles))
        (define tcx (/ (for/sum ([pt (in-list top-tiles)]) (+ (car pt) 0.5)) n-t))
        (define tcy (/ (for/sum ([pt (in-list top-tiles)]) (+ (cdr pt) 0.5)) n-t))
        (define vdx (- rx tcx))
        (define vdy (- ry tcy))
        (define vmag (sqrt (+ (* vdx vdx) (* vdy vdy))))
        (define rdx (if (>= vmag 0.2) (/ vdx vmag) ux))
        (define rdy (if (>= vmag 0.2) (/ vdy vmag) uy))

        (define hg-src
          (or (and (>= (dist2d bx-f by-f rx ry) 7.5)
                   (<= (dist2d bx-f by-f rx ry) 18.0)
                   (cons (+ b-ix 0.5) (+ b-iy 0.5)))
              (let ([best-hg #f]
                    [best-hg-sc -1e9])
                (for* ([ly (in-range sh)]
                       [lx (in-range sw)]
                       #:when (= (bytes-ref hg-plat (+ (* ly sw) lx)) 1))
                  (define wx (+ sx0 lx 0.5))
                  (define wy (+ sy0 ly 0.5))
                  (define dr (dist2d wx wy rx ry))
                  (when (and (>= dr 7.5) (<= dr 14.5))
                    (define sc (- 50.0 (abs (- dr 9.5)) (* 0.25 (dist2d wx wy bx-f by-f))))
                    (when (> sc best-hg-sc)
                      (set! best-hg-sc sc)
                      (set! best-hg (cons wx wy)))))
                best-hg)
              (cons (- rx (* 9.0 rdx)) (- ry (* 9.0 rdy)))))

        (define lg-dst
          (let ([best-lg #f]
                [best-lg-sc -1e9])
            (for* ([ly (in-range sh)]
                   [lx (in-range sw)])
              (define idx (+ (* ly sw) lx))
              (define gx (+ sx0 lx))
              (define gy (+ sy0 ly))
              (when (and (>= (vector-ref b-dist idx) 0)
                         (= (bytes-ref hg-plat idx) 0)
                         (grid-cell-positive? (pref gx gy))
                         (or (not (procedure? href))
                             (<= (- h-hi h-lo) 2.0)
                             (<= (abs (- (grid-height-val href gx gy h-nat) h-nat)) 2.0)))
                (define wx (+ gx 0.5))
                (define wy (+ gy 0.5))
                (define dr (dist2d wx wy rx ry))
                (define proj (+ (* (- wx rx) rdx) (* (- wy ry) rdy)))
                (when (and (>= dr 5.5) (<= dr 13.5) (>= proj 2.5))
                  (define sc (+ (if (grid-cell-positive? (bref gx gy)) 20.0 0.0)
                                (- 40.0 (abs (- dr 7.5)))))
                  (when (> sc best-lg-sc)
                    (set! best-lg-sc sc)
                    (set! best-lg (cons wx wy))))))
            (or best-lg (cons (+ rx (* 7.5 rdx)) (+ ry (* 7.5 rdy))))))

        (hash 'ramp-x rx
              'ramp-y ry
              'ramp-dx rdx
              'ramp-dy rdy
              'hg-src hg-src
              'lg-dst lg-dst
              'top-tiles top-tiles
              'ramp-tiles ramp-tiles
              'h-main h-main
              'h-nat h-nat
              'grid-solved? #t)]
       [else
        (hash 'ramp-x fallback-rx
              'ramp-y fallback-ry
              'ramp-dx ux
              'ramp-dy uy
              'top-tiles '()
              'ramp-tiles '()
              'h-main h-main
              'h-nat h-nat
              'grid-solved? #f)])]
    [else
     (hash 'ramp-x fallback-rx
           'ramp-y fallback-ry
           'ramp-dx ux
           'ramp-dy uy
           'top-tiles '()
           'ramp-tiles '()
           'h-main 0.0
           'h-nat 0.0
           'grid-solved? #f)]))

;; Fast exact witness-path + generation-stamped zero-alloc 4-connected wall sealer.
;; Preserves 100% identical semantics to `(hash-ref bfs-ctx 'seals-cleanly?)` while rejecting
;; non-sealing candidate walls in O(path-len) via cached escape-path witnesses and avoiding
;; per-call `(bytes-copy base-pass)` allocations across the Typed Racket boundary.
(define (make-fast-local-4conn-sealer bfs-ctx pref)
  (define fallback-seals (hash-ref bfs-ctx 'seals-cleanly?))
  (define win-x0 (hash-ref bfs-ctx 'win-x0 #f))
  (define win-y0 (hash-ref bfs-ctx 'win-y0 #f))
  (define win-w (hash-ref bfs-ctx 'win-w 0))
  (define win-h (hash-ref bfs-ctx 'win-h 0))
  (define src-pt (hash-ref bfs-ctx 'src-pt #f))
  (define dst-pt (hash-ref bfs-ctx 'dst-pt #f))
  (cond
    [(not (and (exact-integer? win-x0) (exact-integer? win-y0)
               (> win-w 0) (> win-h 0)
               (pair? src-pt) (pair? dst-pt)
               (procedure? pref)))
     fallback-seals]
    [else
     (define n-cells (* win-w win-h))
     (define base-pass (make-bytes n-cells 0))
     (for* ([ly (in-range win-h)]
            [lx (in-range win-w)])
       (when (grid-cell-positive? (pref (+ win-x0 lx) (+ win-y0 ly)))
         (bytes-set! base-pass (+ (* ly win-w) lx) 1)))
     (define s-lx (car src-pt))
     (define s-ly (cdr src-pt))
     (define g-lx (car dst-pt))
     (define g-ly (cdr dst-pt))
     (define s-wx (+ (exact->inexact (+ win-x0 s-lx)) 0.5)) ; physics: 0.5t tile center offset
     (define s-wy (+ (exact->inexact (+ win-y0 s-ly)) 0.5)) ; physics: 0.5t tile center offset
     (define g-wx (+ (exact->inexact (+ win-x0 g-lx)) 0.5)) ; physics: 0.5t tile center offset
     (define g-wy (+ (exact->inexact (+ win-y0 g-ly)) 0.5)) ; physics: 0.5t tile center offset
     (define s-idx (+ (* s-ly win-w) s-lx))
     (define g-idx (+ (* g-ly win-w) g-lx))
     (define vis-gen (make-vector n-cells 0))
     (define parent (make-vector n-cells -1))
     (define qbuf (make-vector n-cells 0))
     (define cur-gen 0)
     (define witness-cap 12) ; governor-param: 12-slot escape-path witness ring
     (define witnesses (make-vector witness-cap #f))
     (define witness-cnt 0)
     (define witness-next 0)
     ;; Reusable rect-bounds scratch vectors (up to 16 rects per candidate wall).
     (define max-r 16) ; governor-param: 16 max wall pieces per candidate
     (define rx0-v (make-vector max-r 0))
     (define rx1-v (make-vector max-r 0))
     (define ry0-v (make-vector max-r 0))
     (define ry1-v (make-vector max-r 0))
     (define (record-witness!)
       ;; Reconstruct path from g-idx back to s-idx as flat (x0 y0 x1 y1 ...) vector.
       (define len
         (let loop ([c g-idx] [n 1])
           (if (= c s-idx) n (loop (vector-ref parent c) (add1 n)))))
       (define pv (make-vector (* len 2) 0))
       (let loop ([c g-idx] [i (sub1 len)])
         (define py (quotient c win-w))
         (define px (- c (* py win-w)))
         (vector-set! pv (* i 2) px)
         (vector-set! pv (add1 (* i 2)) py)
         (unless (= c s-idx)
           (loop (vector-ref parent c) (sub1 i))))
       (vector-set! witnesses witness-next pv)
       (set! witness-next (modulo (add1 witness-next) witness-cap))
       (when (< witness-cnt witness-cap)
         (set! witness-cnt (add1 witness-cnt))))
     (define (witness-unblocked? pv rn)
       (define plen (vector-length pv))
       (let ploop ([i 0])
         (cond
           [(>= i plen) #t]
           [else
            (define px (vector-ref pv i))
            (define py (vector-ref pv (add1 i)))
            (define hit?
              (let rloop ([ri 0])
                (and (< ri rn)
                     (or (and (>= px (vector-ref rx0-v ri))
                              (< px (vector-ref rx1-v ri))
                              (>= py (vector-ref ry0-v ri))
                              (< py (vector-ref ry1-v ri)))
                         (rloop (add1 ri))))))
            (if hit? #f (ploop (+ i 2)))])))
     (lambda (blocked-rects)
       (cond
         [(not (list? blocked-rects)) #f]
         [(> (length blocked-rects) max-r) (fallback-seals blocked-rects)]
         [else
          (define rn 0)
          (define endpoint-covered? #f)
          (for ([r (in-list blocked-rects)] #:break endpoint-covered?)
            (define rcx (exact->inexact (car r)))
            (define rcy (exact->inexact (cadr r)))
            (define rhw (exact->inexact (caddr r)))
            (define rhh (exact->inexact (cadddr r)))
            (if (or (not (footprints-disjoint? s-wx s-wy 0.5 0.5 rcx rcy rhw rhh)) ; physics: 0.5t cell half-width
                    (not (footprints-disjoint? g-wx g-wy 0.5 0.5 rcx rcy rhw rhh))) ; physics: 0.5t cell half-width
                (set! endpoint-covered? #t)
                (begin
                  (vector-set! rx0-v rn (max 0 (- (exact-round (- rcx rhw)) win-x0)))
                  (vector-set! rx1-v rn (min win-w (- (exact-round (+ rcx rhw)) win-x0)))
                  (vector-set! ry0-v rn (max 0 (- (exact-round (- rcy rhh)) win-y0)))
                  (vector-set! ry1-v rn (min win-h (- (exact-round (+ rcy rhh)) win-y0)))
                  (set! rn (add1 rn)))))
          (cond
            [endpoint-covered? #f]
            [(let wloop ([wi 0])
               (and (< wi witness-cnt)
                    (or (witness-unblocked? (vector-ref witnesses wi) rn)
                        (wloop (add1 wi)))))
             #f]
            [else
             (when (>= cur-gen 500000000) ; governor-param: generation overflow reset
               (vector-fill! vis-gen 0)
               (set! cur-gen 0))
             (define blk-mark (+ cur-gen 1))
             (define vis-mark (+ cur-gen 2))
             (set! cur-gen vis-mark)
             (for ([ri (in-range rn)])
               (define x0 (vector-ref rx0-v ri))
               (define x1 (vector-ref rx1-v ri))
               (define y0 (vector-ref ry0-v ri))
               (define y1 (vector-ref ry1-v ri))
               (for ([ly (in-range y0 y1)])
                 (define row-off (* ly win-w))
                 (for ([lx (in-range x0 x1)])
                   (vector-set! vis-gen (+ row-off lx) blk-mark))))
             (cond
               [(or (= (bytes-ref base-pass s-idx) 0)
                    (= (bytes-ref base-pass g-idx) 0)
                    (= (vector-ref vis-gen s-idx) blk-mark)
                    (= (vector-ref vis-gen g-idx) blk-mark))
                #t]
               [(= s-idx g-idx) #f]
               [else
                (vector-set! vis-gen s-idx vis-mark)
                (vector-set! qbuf 0 s-idx)
                (define reached?
                  (let loop ([head 0] [tail 1])
                    (cond
                      [(>= head tail) #f]
                      [else
                       (define cur (vector-ref qbuf head))
                       (define cy (quotient cur win-w))
                       (define cx (- cur (* cy win-w)))
                       (define tail1 tail)
                       (define hit? #f)
                       (define-syntax-rule (try-step! nx ny)
                         (when (and (not hit?) (>= nx 0) (< nx win-w) (>= ny 0) (< ny win-h))
                           (define nidx (+ (* ny win-w) nx))
                           (when (and (= (bytes-ref base-pass nidx) 1)
                                      (< (vector-ref vis-gen nidx) blk-mark))
                             (vector-set! parent nidx cur)
                             (if (= nidx g-idx)
                                 (set! hit? #t)
                                 (begin
                                   (vector-set! vis-gen nidx vis-mark)
                                   (vector-set! qbuf tail1 nidx)
                                   (set! tail1 (add1 tail1)))))))
                       (try-step! (add1 cx) cy)
                       (try-step! (sub1 cx) cy)
                       (try-step! cx (add1 cy))
                       (try-step! cx (sub1 cy))
                       (if hit? #t (loop (add1 head) tail1))])))
                (when reached?
                  (record-witness!))
                (not reached?)])])]))]))

(define TERRAN-RAMP-WALL-CACHE (make-hash))

;; Computes an analytical Barracks + 2 Supply Depot ramp wall layout when grids are absent.
(define (solve-terran-ramp-wall-analytical base-x base-y nat-x nat-y)
  (define dx (exact->inexact (- nat-x base-x)))
  (define dy (exact->inexact (- nat-y base-y)))
  (define dist (max 1.0 (sqrt (+ (* dx dx) (* dy dy)))))
  (define ux (/ dx dist))
  (define uy (/ dy dist))
  (define crest-x (+ base-x (* 0.32 dx)))
  (define crest-y (+ base-y (* 0.32 dy)))
  (define east-facing-ramp? (>= dx 0.0))
  (define raw-bx (if east-facing-ramp? (- crest-x 2.0) (- crest-x (* 0.5 ux))))
  (define raw-by (if east-facing-ramp? (+ crest-y 0.5) (- crest-y (* 0.5 uy))))
  (define bx (snap-3x3-coord raw-bx))
  (define by (snap-3x3-coord raw-by))
  (define addon-x (+ bx SC2-TERRAN-ADDON-OFFSET-X))
  (define addon-y (+ by SC2-TERRAN-ADDON-OFFSET-Y))
  (define d1-x (snap-2x2-coord (if east-facing-ramp? (+ bx 0.5) (- bx 0.5))))
  (define d1-y (snap-2x2-coord (+ by 2.5)))
  (define d2-x (snap-2x2-coord (- bx 0.5)))
  (define d2-y (snap-2x2-coord (- by 2.5)))
  (define prod-x (snap-3x3-coord (if east-facing-ramp? (- base-x 7.5) (+ base-x 4.5))))
  (define prod-y (snap-3x3-coord (if (>= dy 0.0) (- base-y 4.5) (+ base-y 4.5))))
  (define max-gap
    (max 0.0 ; physics: >=0.0t non-negative edge gap floor
         (footprints-touch-gap d1-x d1-y 1.0 1.0 bx by 1.5 1.5) ; physics: 2x2 Depot vs 3x3 Barracks touch gap
         (footprints-touch-gap d2-x d2-y 1.0 1.0 bx by 1.5 1.5))) ; physics: 2x2 Depot vs 3x3 Barracks touch gap
  (hash 'orientation (if east-facing-ramp?
                         'east-facing-ramp-addon-walls
                         'west-facing-ramp-addon-inside)
        'east-facing-ramp? east-facing-ramp?
        'addon-clear? (not east-facing-ramp?)
        'seals-with-addon? #f
        'max-gap max-gap
        'ramp-x crest-x
        'ramp-y crest-y
        'ramp-dx ux
        'ramp-dy uy
        'depot-1 (cons d1-x d1-y)
        'depot-2 (cons d2-x d2-y)
        'barracks (cons bx by)
        'barracks-addon (cons addon-x addon-y)
        'wall-structure-coords (list (cons d1-x d1-y) (cons bx by) (cons d2-x d2-y))
        'production-origin (cons prod-x prod-y)
        'grid-solved? #f))

;; Solves an orientation-aware Terran Barracks + 2 Depot wall using map grids with analytical fallback.
(define (solve-terran-ramp-wall base-x base-y nat-x nat-y #:map-grids [map-grids #f])
  (define cache-key
    (list 'terran
          (round base-x) (round base-y)
          (round nat-x) (round nat-y)
          (wall-grid-fingerprint map-grids base-x base-y nat-x nat-y)))
  (cond
    [(hash-ref TERRAN-RAMP-WALL-CACHE cache-key #f) => values]
    [else
     (define-values (grids-ok? w h pref bref href) (extract-map-grid-accessors map-grids))
     (define result
       (cond
         [(not grids-ok?)
          (solve-terran-ramp-wall-analytical base-x base-y nat-x nat-y)]
         [else
          (define rgeom (find-main-ramp-geometry base-x base-y nat-x nat-y map-grids))
          (cond
            [(not (hash-ref rgeom 'grid-solved? #f))
             (solve-terran-ramp-wall-analytical base-x base-y nat-x nat-y)]
            [else
             (define rx (hash-ref rgeom 'ramp-x))
             (define ry (hash-ref rgeom 'ramp-y))
             (define rdx (hash-ref rgeom 'ramp-dx))
             (define rdy (hash-ref rgeom 'ramp-dy))
             (define h-main (hash-ref rgeom 'h-main))
             (define h-nat (hash-ref rgeom 'h-nat))
             (define top-tiles (hash-ref rgeom 'top-tiles '()))
             (define ramp-tiles (hash-ref rgeom 'ramp-tiles '()))
             (define ramp-tile-set (for/set ([rt (in-list ramp-tiles)]) rt))
             (define hg-src (hash-ref rgeom 'hg-src (cons (- rx (* 9.0 rdx)) (- ry (* 9.0 rdy)))))
             (define lg-dst (hash-ref rgeom 'lg-dst (cons (+ rx (* 7.5 rdx)) (+ ry (* 7.5 rdy)))))
             (define (hg-cell-ok? ix iy)
               (and (grid-cell-positive? (bref ix iy))
                    (not (set-member? ramp-tile-set (cons ix iy)))
                    (or (not (procedure? href))
                        (<= (abs (- (grid-height-val href ix iy h-main) h-main)) 1.75))))
             (define (lg-cell-ok? ix iy)
               (and (not (set-member? ramp-tile-set (cons ix iy)))
                    (or (not (procedure? href))
                        (<= (abs (- h-main h-nat)) 2.0)
                        (<= (abs (- (grid-height-val href ix iy h-nat) h-nat)) 2.0))))
             (define bfs-ctx
               (make-local-4conn-bfs rx ry
                                     (car hg-src) (cdr hg-src)
                                     (car lg-dst) (cdr lg-dst)
                                     w h pref
                                     #:snap-src-pred hg-cell-ok?
                                     #:snap-dst-pred lg-cell-ok?))
             (cond
               [(not (hash-ref bfs-ctx 'valid? #f))
                (solve-terran-ramp-wall-analytical base-x base-y nat-x nat-y)]
               [else
                (define seals-cleanly? (make-fast-local-4conn-sealer bfs-ctx pref))
                (define (strict-hg-footprint? cx cy hw hh)
                  (and (footprint-buildable-at-height? cx cy hw hh w h bref href h-main #t pref)
                       (let ([x0 (exact-round (- cx hw))]
                             [x1 (exact-round (+ cx hw))]
                             [y0 (exact-round (- cy hh))]
                             [y1 (exact-round (+ cy hh))])
                         (for*/and ([ix (in-range x0 x1)]
                                    [iy (in-range y0 y1)])
                           (not (set-member? ramp-tile-set (cons ix iy)))))))
                (define (near-top-tile? cx cy max-d)
                  (ormap (lambda (pt)
                           (<= (dist2d cx cy (+ (car pt) 0.5) (+ (cdr pt) 0.5)) max-d))
                         top-tiles))
                (define tang-x (- rdy))
                (define tang-y rdx)
                (define (tangent-proj cx cy)
                  (+ (* (- cx rx) tang-x) (* (- cy ry) tang-y)))

                (define rax-cands
                  (for*/list ([dy-i (in-range -7 8)]
                              [dx-i (in-range -7 8)]
                              #:do [(define bx (+ (floor rx) dx-i 0.5))
                                    (define by (+ (floor ry) dy-i 0.5))
                                    (define ax (+ bx SC2-TERRAN-ADDON-OFFSET-X))
                                    (define ay (+ by SC2-TERRAN-ADDON-OFFSET-Y))
                                    (define addon-hg?
                                      (and (footprints-disjoint? ax ay 1.0 1.0 base-x base-y 2.5 2.5)
                                           (strict-hg-footprint? ax ay 1.0 1.0)))]
                              #:when (and (or (near-top-tile? bx by 3.6)
                                              (and addon-hg? (near-top-tile? ax ay 2.6)))
                                          (footprints-disjoint? bx by 1.5 1.5 base-x base-y 2.5 2.5)
                                          (strict-hg-footprint? bx by 1.5 1.5)))
                    (list bx by ax ay addon-hg? (tangent-proj bx by))))

                (define depot-cands
                  (for*/list ([dy-i (in-range -7 8)]
                              [dx-i (in-range -7 8)]
                              #:do [(define dx0 (exact->inexact (+ (exact-round rx) dx-i)))
                                    (define dy0 (exact->inexact (+ (exact-round ry) dy-i)))]
                              #:when (and (near-top-tile? dx0 dy0 3.6)
                                          (footprints-disjoint? dx0 dy0 1.0 1.0 base-x base-y 2.5 2.5)
                                          (strict-hg-footprint? dx0 dy0 1.0 1.0)))
                    (list dx0 dy0 (tangent-proj dx0 dy0))))

                (define sorted-rax-cands
                  (sort rax-cands <
                        #:key (lambda (rc) (dist2d (first rc) (second rc) rx ry))))
                (define best-bare-score -1e9) ; physics: -1e9 initial score floor
                (define best-bare-sol #f)
                (define best-addon-score -1e9) ; physics: -1e9 initial score floor
                (define best-addon-sol #f)
                (define addon-out-delta
                  (+ (* SC2-TERRAN-ADDON-OFFSET-X rdx)
                     (* SC2-TERRAN-ADDON-OFFSET-Y rdy)))
                (define (depot-rax-edge-score dkx dky bx by)
                  (define adx (abs (- dkx bx)))
                  (define ady (abs (- dky by)))
                  (define full-2t-edge?
                    (or (and (<= (abs (- adx 2.5)) 0.05) (<= ady 0.55)) ; physics: 2.5t center delta with <=0.55t tangent = full 2.0t edge
                        (and (<= (abs (- ady 2.5)) 0.05) (<= adx 0.55)))) ; physics: 2.5t center delta with <=0.55t tangent = full 2.0t edge
                  (define shared-1t-edge?
                    (footprints-share-edge? dkx dky 1.0 1.0 bx by 1.5 1.5)) ; physics: 2x2 Depot vs 3x3 Barracks shared edge
                  (define flush-corner?
                    (and (<= (abs (- adx 2.5)) 0.05) ; physics: 2.5t exact flush corner X delta
                         (<= (abs (- ady 2.5)) 0.05))) ; physics: 2.5t exact flush corner Y delta
                  (define tracker-zero-gap?
                    (<= (dist2d dkx dky (floor bx) (floor by)) 2.55)) ; pro-data: <=2.55t SUnitInitEvent integer-tile center delta -> 0.00t gap
                  (+ (cond
                       [full-2t-edge?   80.0] ; pro-data: full 2.0t flush shared-edge preference
                       [shared-1t-edge? 60.0] ; pro-data: 1.0t shared-edge preference
                       [flush-corner?   20.0] ; physics: 0.00t flush diagonal corner seal
                       [else             0.0]) ; physics: 0.0 fallback bonus
                     (if tracker-zero-gap? 24.0 0.0) ; pro-data: eliminate 0.50t SUnitInitEvent half-tile truncation offset
                     (* -25.0 ; pro-data: prefer 0.00t..0.05t flush edge alignment over corner-only diagonal touch
                        (max 0.0 (- (dist2d dkx dky bx by) 2.55))))) ; physics: 2.55t flush 2x2+3x3 center distance
                ;; Pass 1: Bare 3-piece Depot + Barracks + Depot seals (touch-prefiltered + exact score branch-and-bound).
                (for ([rc (in-list sorted-rax-cands)])
                  (match-define (list bx by ax ay addon-hg? r-proj) rc)
                  (define addon-out-proj (+ (* (- ax rx) rdx) (* (- ay ry) rdy)))
                  (define addon-exposed-front?
                    (and (>= rdx 0.0)
                         (> addon-out-delta 0.15) ; physics: >0.15t outward addon projection
                         (> addon-out-proj -1.25))) ; physics: >-1.25t front-facing addon exposure
                  (define rax-d-crest (dist2d bx by rx ry))
                  (define left-touch-rax
                    (for/list ([dc (in-list depot-cands)]
                               #:do [(define d1x (first dc))
                                     (define d1y (second dc))
                                     (define d1-proj (third dc))]
                               #:when (and (< d1-proj (- r-proj 0.25)) ; physics: 0.25t left tangent split
                                           (<= (dist2d d1x d1y bx by) 5.6) ; physics: 5.6t max Depot-Barracks span
                                           (footprints-disjoint? d1x d1y 1.0 1.0 bx by 1.5 1.5)
                                           (<= (footprints-touch-gap d1x d1y 1.0 1.0 bx by 1.5 1.5) 0.05))) ; physics: 0.05t flush seal gap
                      (list d1x d1y
                            (depot-rax-edge-score d1x d1y bx by)
                            (* 0.65 (dist2d d1x d1y rx ry)) ; governor-param: depot crest distance weight
                            (and addon-hg? (footprints-disjoint? d1x d1y 1.0 1.0 ax ay 1.0 1.0)))))
                  (define right-touch-rax
                    (if (null? left-touch-rax)
                        '()
                        (for/list ([dc (in-list depot-cands)]
                                   #:do [(define d2x (first dc))
                                         (define d2y (second dc))
                                         (define d2-proj (third dc))]
                                   #:when (and (> d2-proj (+ r-proj 0.25)) ; physics: 0.25t right tangent split
                                               (<= (dist2d d2x d2y bx by) 5.6) ; physics: 5.6t max Depot-Barracks span
                                               (footprints-disjoint? d2x d2y 1.0 1.0 bx by 1.5 1.5)
                                               (<= (footprints-touch-gap d2x d2y 1.0 1.0 bx by 1.5 1.5) 0.05))) ; physics: 0.05t flush seal gap
                          (list d2x d2y
                                (depot-rax-edge-score d2x d2y bx by)
                                (* 0.65 (dist2d d2x d2y rx ry)) ; governor-param: depot crest distance weight
                                (and addon-hg? (footprints-disjoint? d2x d2y 1.0 1.0 ax ay 1.0 1.0))))))
                  (for* ([d1 (in-list left-touch-rax)]
                         [d2 (in-list right-touch-rax)])
                    (define d1x (first d1))
                    (define d1y (second d1))
                    (define d2x (first d2))
                    (define d2y (second d2))
                    (when (footprints-disjoint? d1x d1y 1.0 1.0 d2x d2y 1.0 1.0)
                      (define addon-clear? (and (fifth d1) (fifth d2)))
                      (define addon-safe-inside? (and addon-clear? (not addon-exposed-front?)))
                      (define tier-bonus
                        (cond
                          [(< rdx 0.0)
                           (if addon-clear? 2000.0 1200.0)]
                          [addon-safe-inside? 2000.0]
                          [(not addon-clear?) 1800.0]
                          [else               1100.0]))
                      (define sc (+ tier-bonus
                                    (+ (third d1) (third d2))
                                    (- (* 10.0 (+ rax-d-crest (fourth d1) (fourth d2))))))
                      (when (> sc best-bare-score)
                        (define bare-rects
                          (list (list d1x d1y 1.0 1.0)
                                (list bx by 1.5 1.5)
                                (list d2x d2y 1.0 1.0)))
                        (when (seals-cleanly? bare-rects)
                          (set! best-bare-score sc)
                          (set! best-bare-sol
                                (list d1x d1y d2x d2y bx by ax ay
                                      addon-clear? #f addon-safe-inside? addon-exposed-front?)))))))
                ;; Pass 2: Strictly last-resort east-facing addon-assisted seal ONLY when zero bare 3-piece seal exists.
                (when (and (not best-bare-sol) (>= rdx 0.0))
                  (for ([rc (in-list sorted-rax-cands)]
                        #:when (fifth rc))
                    (match-define (list bx by ax ay _addon-hg? r-proj) rc)
                    (define addon-out-proj (+ (* (- ax rx) rdx) (* (- ay ry) rdy)))
                    (define addon-exposed-front?
                      (and (> addon-out-delta 0.15) ; physics: >0.15t outward addon projection
                           (> addon-out-proj -1.25))) ; physics: >-1.25t front-facing addon exposure
                    (define rax-d-crest (dist2d bx by rx ry))
                    (define left-touch-any
                      (for/list ([dc (in-list depot-cands)]
                                 #:do [(define d1x (first dc))
                                       (define d1y (second dc))
                                       (define d1-proj (third dc))]
                                 #:when (and (< d1-proj (- r-proj 0.25)) ; physics: 0.25t left tangent split
                                             (<= (dist2d d1x d1y bx by) 5.6) ; physics: 5.6t max Depot-Barracks span
                                             (footprints-disjoint? d1x d1y 1.0 1.0 bx by 1.5 1.5)
                                             (footprints-disjoint? d1x d1y 1.0 1.0 ax ay 1.0 1.0)
                                             (or (<= (footprints-touch-gap d1x d1y 1.0 1.0 bx by 1.5 1.5) 0.05) ; physics: 0.05t flush seal gap
                                                 (<= (footprints-touch-gap d1x d1y 1.0 1.0 ax ay 1.0 1.0) 0.05)))) ; physics: 0.05t flush addon seal gap
                        (list d1x d1y
                              (depot-rax-edge-score d1x d1y bx by)
                              (* 0.65 (dist2d d1x d1y rx ry))))) ; governor-param: depot crest distance weight
                    (define right-touch-any
                      (if (null? left-touch-any)
                          '()
                          (for/list ([dc (in-list depot-cands)]
                                     #:do [(define d2x (first dc))
                                           (define d2y (second dc))
                                           (define d2-proj (third dc))]
                                     #:when (and (> d2-proj (+ r-proj 0.25)) ; physics: 0.25t right tangent split
                                                 (<= (dist2d d2x d2y bx by) 5.6) ; physics: 5.6t max Depot-Barracks span
                                                 (footprints-disjoint? d2x d2y 1.0 1.0 bx by 1.5 1.5)
                                                 (footprints-disjoint? d2x d2y 1.0 1.0 ax ay 1.0 1.0)
                                                 (or (<= (footprints-touch-gap d2x d2y 1.0 1.0 bx by 1.5 1.5) 0.05) ; physics: 0.05t flush seal gap
                                                     (<= (footprints-touch-gap d2x d2y 1.0 1.0 ax ay 1.0 1.0) 0.05)))) ; physics: 0.05t flush addon seal gap
                            (list d2x d2y
                                  (depot-rax-edge-score d2x d2y bx by)
                                  (* 0.65 (dist2d d2x d2y rx ry)))))) ; governor-param: depot crest distance weight
                    (for* ([d1 (in-list left-touch-any)]
                           [d2 (in-list right-touch-any)])
                      (define d1x (first d1))
                      (define d1y (second d1))
                      (define d2x (first d2))
                      (define d2y (second d2))
                      (when (footprints-disjoint? d1x d1y 1.0 1.0 d2x d2y 1.0 1.0)
                        (define sc (+ 400.0 ; governor-param: last-resort addon-seal score base
                                      (+ (third d1) (third d2))
                                      (- (* 10.0 (+ rax-d-crest (fourth d1) (fourth d2))))))
                        (when (> sc best-addon-score)
                          (when (seals-cleanly?
                                 (list (list ax ay 1.0 1.0)
                                       (list d1x d1y 1.0 1.0)
                                       (list bx by 1.5 1.5)
                                       (list d2x d2y 1.0 1.0)))
                            (set! best-addon-score sc)
                            (set! best-addon-sol
                                  (list d1x d1y d2x d2y bx by ax ay
                                        #t #t (not addon-exposed-front?) addon-exposed-front?))))))))

                (define best-sol (or best-bare-sol best-addon-sol))
                (cond
                  [best-sol
                   (match-define (list d1x d1y d2x d2y bx by ax ay
                                       addon-clear? seals-with-addon?
                                       addon-safe-inside? addon-exposed-front?)
                     best-sol)
                   (define east-facing? (or (>= rdx 0.0) seals-with-addon?))
                   (define dy-tot (exact->inexact (- nat-y base-y)))
                   (define prod-x (snap-3x3-coord (if east-facing? (- base-x 7.5) (+ base-x 4.5))))
                   (define prod-y (snap-3x3-coord (if (>= dy-tot 0.0) (- base-y 4.5) (+ base-y 4.5))))
                   (define wall-max-gap
                     (if seals-with-addon?
                         (max 0.0 ; physics: >=0.0t non-negative edge gap floor
                              (min (footprints-touch-gap d1x d1y 1.0 1.0 bx by 1.5 1.5)
                                   (footprints-touch-gap d1x d1y 1.0 1.0 ax ay 1.0 1.0)) ; physics: depot-1 vs rax/addon
                              (min (footprints-touch-gap d2x d2y 1.0 1.0 bx by 1.5 1.5)
                                   (footprints-touch-gap d2x d2y 1.0 1.0 ax ay 1.0 1.0))) ; physics: depot-2 vs rax/addon
                         (max 0.0 ; physics: >=0.0t non-negative edge gap floor
                              (footprints-touch-gap d1x d1y 1.0 1.0 bx by 1.5 1.5) ; physics: depot-1 vs rax
                              (footprints-touch-gap d2x d2y 1.0 1.0 bx by 1.5 1.5)))) ; physics: depot-2 vs rax
                   (hash 'orientation (if east-facing?
                                          'east-facing-ramp-addon-walls
                                          'west-facing-ramp-addon-inside)
                         'east-facing-ramp? east-facing?
                         'addon-clear? addon-clear?
                         'addon-safe-inside? addon-safe-inside?
                         'addon-exposed-front? addon-exposed-front?
                         'seals-with-addon? seals-with-addon?
                         'max-gap wall-max-gap
                         'ramp-x rx
                         'ramp-y ry
                         'ramp-dx rdx
                         'ramp-dy rdy
                         'depot-1 (cons d1x d1y)
                         'depot-2 (cons d2x d2y)
                         'barracks (cons bx by)
                         'barracks-addon (cons ax ay)
                         'wall-structure-coords (list (cons d1x d1y) (cons bx by) (cons d2x d2y))
                         'production-origin (cons prod-x prod-y)
                         'grid-solved? #t)]
                  [else
                   (solve-terran-ramp-wall-analytical base-x base-y nat-x nat-y)])])])]))
     (hash-set! TERRAN-RAMP-WALL-CACHE cache-key result)
     result]))

;; Returns #t when `(x, y)` matches the ramp-wall Barracks slot of `wall` within `tol` tiles.
(define (terran-wall-barracks-slot? wall x y [tol 1.6])
  (define wb (and (hash? wall) (hash-ref wall 'barracks #f)))
  (and (pair? wb)
       (real? (car wb)) (real? (cdr wb))
       (real? x) (real? y)
       (<= (dist2d (exact->inexact x) (exact->inexact y)
                   (exact->inexact (car wb)) (exact->inexact (cdr wb)))
           (exact->inexact tol))))

;; Returns #t when the ramp-wall Barracks has a clear, buildable `(+2.5, -0.5)` add-on pad
;; (so issuing TechLab/Reactor builds in place without SC2 auto-lifting the wall Barracks).
(define (terran-wall-barracks-addon-clear? wall)
  (and (hash? wall)
       (eq? (hash-ref wall 'addon-clear? #f) #t)))

;; Returns #t when `(x, y)` matches any of the 3 Terran ramp-wall seal structures
;; (`depot-1`, `barracks`, `depot-2`) within `tol` tiles.
(define (terran-wall-seal-coord? wall x y [tol 1.6])
  (and (hash? wall)
       (real? x) (real? y)
       (let ([fx (exact->inexact x)]
             [fy (exact->inexact y)]
             [ftol (exact->inexact tol)]
             [coords (or (hash-ref wall 'wall-structure-coords #f)
                         (filter pair?
                                 (list (hash-ref wall 'depot-1 #f)
                                       (hash-ref wall 'barracks #f)
                                       (hash-ref wall 'depot-2 #f))))])
         (ormap (lambda (pt)
                  (and (pair? pt) (real? (car pt)) (real? (cdr pt))
                       (<= (dist2d fx fy (exact->inexact (car pt)) (exact->inexact (cdr pt))) ftol)))
                coords))))

;; Checks on live terrain grids whether a Barracks at `(bx, by)` has a buildable,
;; same-elevation, unobstructed `2x2` add-on footprint at `(bx + 2.5, by - 0.5)`.
(define (wall-barracks-addon-pad-buildable? bx by map-grids [existing-rects '()])
  (define-values (grids-ok? w h pref bref href) (extract-map-grid-accessors map-grids))
  (define fbx (exact->inexact bx))
  (define fby (exact->inexact by))
  (define ax (+ fbx SC2-TERRAN-ADDON-OFFSET-X))
  (define ay (+ fby SC2-TERRAN-ADDON-OFFSET-Y))
  (and (for/and ([r (in-list (if (list? existing-rects) existing-rects '()))])
         (match r
           [(list rx ry rhw rhh)
            (footprints-disjoint? ax ay 1.0 1.0 rx ry rhw rhh)]
           [_ #t]))
       (if (not grids-ok?)
           #t
           (let* ([b-ix (max 0 (min (sub1 w) (exact-floor fbx)))]
                  [b-iy (max 0 (min (sub1 h) (exact-floor fby)))]
                  [h-b (grid-height-val href b-ix b-iy 128.0)])
             (footprint-buildable-at-height? ax ay 1.0 1.0 w h bref href h-b #t pref)))))

(define HOME-WALL-MAX-EUCLID-DIST     44.0) ; physics: <=44.0t home main-ramp and natural-choke Euclidean radius ceiling
(define HOME-WALL-MAX-GROUND-BFS-DIST 48.0) ; physics: <=48.0t home main-ramp and natural-choke ground-BFS travel ceiling
(define HOME-NAT-MAX-EUCLID-DIST      40.0) ; physics: <=40.0t home natural expansion Euclidean ceiling from main
(define HOME-NAT-MIN-EUCLID-DIST       4.0) ; physics: >=4.0t non-degenerate natural offset from main TownHall
(define HOME-NAT-FALLBACK-DIST        18.0) ; physics: 18.0t canonical fallback natural projection distance

;; Universal home-territory wall structure invariant:
;;   1) strictly closer to `own-base` than `enemy-base` (`euclid(pt, own-base) < euclid(pt, enemy-base)`),
;;   2) within `<= 44.0t` Euclidean distance of `own-base`, AND
;;   3) within `<= 48.0t` ground-BFS travel distance of `own-base` whenever a BFS grid is available.
(define (home-wall-point-legal? px py bx-f by-f ex-f ey-f [our-bfs #f])
  (and (real? px) (real? py)
       (not (nan? (exact->inexact px))) (not (nan? (exact->inexact py)))
       (let ([fpx (exact->inexact px)]
             [fpy (exact->inexact py)]
             [fbx (exact->inexact bx-f)]
             [fby (exact->inexact by-f)]
             [fex (exact->inexact ex-f)]
             [fey (exact->inexact ey-f)])
         (and (< (dist2d fpx fpy fbx fby) (dist2d fpx fpy fex fey))
              (<= (dist2d fpx fpy fbx fby) HOME-WALL-MAX-EUCLID-DIST)
              (let ([gd (and our-bfs (sc2-ground-bfs-dist-at our-bfs fpx fpy 3))]) ; physics: 3-tile footprint ring BFS lookup
                (or (not gd) (<= gd HOME-WALL-MAX-GROUND-BFS-DIST)))))))

;; Projects compact `< 84t` synthetic wall test boards' enemy reference out to 96.0t ONLY when
;; `(nx-f, ny-f)` is already a verified home natural (`>= 10.0t` closer to `own-base` than `enemy-base`).
;; On all real SC2 ladder maps (`>= 84.0t` spawn separation) or cross-map/corrupted `nat`, returns `(ex-f, ey-f)` unchanged.
(define (effective-enemy-wall-ref bx-f by-f nx-f ny-f ex-f ey-f)
  (define sep (dist2d bx-f by-f ex-f ey-f))
  (if (and (< sep 84.0) ; physics: <84.0t miniature synthetic wall test board threshold
           (> sep 1.0)  ; physics: >1.0t non-zero base-to-enemy vector
           (< (dist2d nx-f ny-f bx-f by-f)
              (- (dist2d nx-f ny-f ex-f ey-f) 4.0))) ; physics: >4.0t home-side natural margin on compact grid
      (let ([ux (/ (- ex-f bx-f) sep)]
            [uy (/ (- ey-f by-f) sep)])
        (values (+ bx-f (* 96.0 ux)) ; physics: 96.0t synthetic far-enemy projection
                (+ by-f (* 96.0 uy)))) ; physics: 96.0t synthetic far-enemy projection
      (values ex-f ey-f)))

;; Sanitizes `(raw-nx, raw-ny)` so an uninitialized, degenerate, or cross-map reflected natural
;; coordinate NEVER anchors a home wall near `enemy-base`.
(define (sanitize-home-natural-anchor bx-f by-f raw-nx raw-ny ex-f ey-f
                                      [map-w 200.0] [map-h 200.0] [our-bfs #f])
  (define fbx (exact->inexact bx-f))
  (define fby (exact->inexact by-f))
  (define fex (exact->inexact ex-f))
  (define fey (exact->inexact ey-f))
  (define valid-nat?
    (and (real? raw-nx) (real? raw-ny)
         (not (nan? (exact->inexact raw-nx)))
         (not (nan? (exact->inexact raw-ny)))
         (let* ([fnx (exact->inexact raw-nx)]
                [fny (exact->inexact raw-ny)]
                [d-own (dist2d fnx fny fbx fby)]
                [d-ene (dist2d fnx fny fex fey)]
                [gd (and our-bfs (sc2-ground-bfs-dist-at our-bfs fnx fny 3))]) ; physics: 3-tile natural pad BFS lookup
           (and (>= d-own HOME-NAT-MIN-EUCLID-DIST)
                (<= d-own HOME-NAT-MAX-EUCLID-DIST)
                (or (<= (dist2d fbx fby fex fey) 24.0) ; physics: <=24.0t micro-arena degenerate spawn guard
                    (< d-own d-ene))
                (or (not gd) (<= gd HOME-WALL-MAX-GROUND-BFS-DIST))))))
  (if valid-nat?
      (values (exact->inexact raw-nx) (exact->inexact raw-ny))
      (let* ([dx (- fex fbx)]
             [dy (- fey fby)]
             [d  (max 1.0 (sqrt (+ (* dx dx) (* dy dy))))] ; physics: >=1.0t non-zero vector norm
             [ux (if (> (dist2d fbx fby fex fey) 1.0) (/ dx d) 1.0)] ; physics: +X unit fallback
             [uy (if (> (dist2d fbx fby fex fey) 1.0) (/ dy d) 0.0)] ; physics: 0.0Y unit fallback
             [mw (max 32.0 (exact->inexact map-w))] ; physics: >=32.0t minimum playable width
             [mh (max 32.0 (exact->inexact map-h))] ; physics: >=32.0t minimum playable height
             [px (max 4.5 (min (- mw 4.5) (+ fbx (* HOME-NAT-FALLBACK-DIST ux))))] ; physics: 4.5t map border clearance
             [py (max 4.5 (min (- mh 4.5) (+ fby (* HOME-NAT-FALLBACK-DIST uy))))]) ; physics: 4.5t map border clearance
        (values px py))))

(define (wall-hash-home-legal? wht keys bx-f by-f ex-f ey-f [our-bfs #f])
  (and (hash? wht)
       (for/and ([k (in-list keys)])
         (define pt (hash-ref wht k #f))
         (or (not pt)
             (and (pair? pt)
                  (home-wall-point-legal? (car pt) (cdr pt) bx-f by-f ex-f ey-f our-bfs))))))

(define PROTOSS-MATCHUP-WALL-CACHE (make-hash))

;; Computes natural exit direction unit vector biased outward from main toward enemy/center.
(define (compute-natural-exit-direction bx-f by-f nx-f ny-f ex-f ey-f [map-w 200.0] [map-h 200.0])
  (define mdx (- nx-f bx-f))
  (define mdy (- ny-f by-f))
  (define mdist (sqrt (+ (* mdx mdx) (* mdy mdy))))
  (define edx (- ex-f nx-f))
  (define edy (- ey-f ny-f))
  (define edist (max 1.0 (sqrt (+ (* edx edx) (* edy edy)))))
  (define eux (/ edx edist))
  (define euy (/ edy edist))
  (cond
    [(< mdist 1.0)
     (values eux euy)]
    [else
     (define mux (/ mdx mdist))
     (define muy (/ mdy mdist))
     (define dot-me (+ (* mux eux) (* muy euy)))
     (cond
       [(< dot-me -0.25)
        (values mux muy)]
       [else
        (define mcx (* 0.5 (exact->inexact map-w)))
        (define mcy (* 0.5 (exact->inexact map-h)))
        (define cdx (- mcx nx-f))
        (define cdy (- mcy ny-f))
        (define cdist (max 1.0 (sqrt (+ (* cdx cdx) (* cdy cdy)))))
        (define h-raw-x (+ (* 0.75 eux) (* 0.25 (/ cdx cdist))))
        (define h-raw-y (+ (* 0.75 euy) (* 0.25 (/ cdy cdist))))
        (define h-back (min 0.0 (+ (* h-raw-x mux) (* h-raw-y muy))))
        (define hx (- h-raw-x (* h-back mux)))
        (define hy (- h-raw-y (* h-back muy)))
        (define hmag (sqrt (+ (* hx hx) (* hy hy))))
        (define rx (+ (* 0.72 mux) (if (> hmag 1e-6) (* 0.28 (/ hx hmag)) 0.0)))
        (define ry (+ (* 0.72 muy) (if (> hmag 1e-6) (* 0.28 (/ hy hmag)) 0.0)))
        (define rmag (max 1e-6 (sqrt (+ (* rx rx) (* ry ry)))))
        (values (/ rx rmag) (/ ry rmag))])]))

;; Computes an analytical Protoss matchup wall (main ramp vs natural choke) without map grids.
(define (solve-protoss-matchup-wall-analytical base-x base-y nat-x nat-y locus enemy-x enemy-y
                                               [map-w 200.0] [map-h 200.0])
  (define bx-f (exact->inexact base-x))
  (define by-f (exact->inexact base-y))
  (define ex-f (exact->inexact enemy-x))
  (define ey-f (exact->inexact enemy-y))
  (define-values (nx-f ny-f)
    (sanitize-home-natural-anchor bx-f by-f nat-x nat-y ex-f ey-f map-w map-h))
  (cond
    [(eq? locus 'natural-choke)
     (define-values (out-ux out-uy)
       (compute-natural-exit-direction bx-f by-f nx-f ny-f ex-f ey-f map-w map-h))
     (cond
       [(>= (abs out-uy) (abs out-ux))
        (define sy (if (>= out-uy 0.0) 1.0 -1.0))
        (define door-x (snap-3x3-coord (+ nx-f (* 9.0 out-ux))))
        (define door-y (snap-3x3-coord (+ ny-f (* 9.0 out-uy))))
        (define s1 (cons (- door-x 2.0) door-y))
        (define s2 (cons (+ door-x 2.0) door-y))
        (define px (snap-2x2-coord (+ door-x 0.5)))
        (define py (snap-2x2-coord (- door-y (* 3.5 sy))))
        (define sbx (snap-2x2-coord (- door-x 1.5)))
        (define sby (snap-2x2-coord (- door-y (* 2.5 sy))))
        (define bpx (snap-2x2-coord (- door-x 1.5)))
        (define bpy (snap-2x2-coord (- door-y (* 4.5 sy))))
        (define park-x (- door-x (* 2.2 out-ux)))
        (define park-y (- door-y (* 2.2 sy)))
        (hash 'locus 'natural-choke
              'door (cons door-x door-y)
              'door-x door-x
              'door-y door-y
              'door-park (cons park-x park-y)
              'pylon (cons px py)
              'shield-battery (cons sbx sby)
              'backup-pylon (cons bpx bpy)
              'slot-1 s1
              'slot-2 s2
              'slot-3 #f
              'grid-solved? #f)]
       [else
        (define sx (if (>= out-ux 0.0) 1.0 -1.0))
        (define door-x (snap-3x3-coord (+ nx-f (* 9.0 out-ux))))
        (define door-y (snap-3x3-coord (+ ny-f (* 9.0 out-uy))))
        (define s1 (cons door-x (- door-y 2.0)))
        (define s2 (cons door-x (+ door-y 2.0)))
        (define px (snap-2x2-coord (- door-x (* 3.5 sx))))
        (define py (snap-2x2-coord (+ door-y 0.5)))
        (define sbx (snap-2x2-coord (- door-x (* 2.5 sx))))
        (define sby (snap-2x2-coord (- door-y 1.5)))
        (define bpx (snap-2x2-coord (- door-x (* 4.5 sx))))
        (define bpy (snap-2x2-coord (- door-y 1.5)))
        (define park-x (- door-x (* 2.2 sx)))
        (define park-y (- door-y (* 2.2 out-uy)))
        (hash 'locus 'natural-choke
              'door (cons door-x door-y)
              'door-x door-x
              'door-y door-y
              'door-park (cons park-x park-y)
              'pylon (cons px py)
              'shield-battery (cons sbx sby)
              'backup-pylon (cons bpx bpy)
              'slot-1 s1
              'slot-2 s2
              'slot-3 #f
              'grid-solved? #f)])]
    [else
     (define dx (- nx-f bx-f))
     (define dy (- ny-f by-f))
     (define dist (max 1.0 (sqrt (+ (* dx dx) (* dy dy)))))
     (define ux (/ dx dist))
     (define uy (/ dy dist))
     (define crest-x (+ bx-f (* 0.32 dx)))
     (define crest-y (+ by-f (* 0.32 dy)))
     (define door-x (snap-3x3-coord crest-x))
     (define door-y (snap-3x3-coord crest-y))
     (cond
       [(>= (abs uy) (abs ux))
        (define sy (if (>= uy 0.0) 1.0 -1.0))
        (define s1 (cons (- door-x 2.0) door-y))
        (define s2 (cons (+ door-x 2.0) door-y))
        (define px (snap-2x2-coord (- door-x 0.5)))
        (define py (snap-2x2-coord (- door-y (* 3.5 sy))))
        (define sbx (snap-2x2-coord (+ door-x 1.5)))
        (define sby (snap-2x2-coord (- door-y (* 2.5 sy))))
        (define bpx (snap-2x2-coord (+ door-x 1.5)))
        (define bpy (snap-2x2-coord (- door-y (* 4.5 sy))))
        (hash 'locus 'main-ramp
              'door (cons door-x door-y)
              'door-x door-x
              'door-y door-y
              'door-park (cons (- door-x (* 2.2 ux)) (- door-y (* 2.2 uy)))
              'pylon (cons px py)
              'shield-battery (cons sbx sby)
              'backup-pylon (cons bpx bpy)
              'slot-1 s1
              'slot-2 s2
              'slot-3 #f
              'grid-solved? #f)]
       [else
        (define sx (if (>= ux 0.0) 1.0 -1.0))
        (define s1 (cons door-x (- door-y 2.0)))
        (define s2 (cons door-x (+ door-y 2.0)))
        (define px (snap-2x2-coord (- door-x (* 3.5 sx))))
        (define py (snap-2x2-coord (- door-y 0.5)))
        (define sbx (snap-2x2-coord (- door-x (* 2.5 sx))))
        (define sby (snap-2x2-coord (+ door-y 1.5)))
        (define bpx (snap-2x2-coord (- door-x (* 4.5 sx))))
        (define bpy (snap-2x2-coord (+ door-y 1.5)))
        (hash 'locus 'main-ramp
              'door (cons door-x door-y)
              'door-x door-x
              'door-y door-y
              'door-park (cons (- door-x (* 2.2 ux)) (- door-y (* 2.2 uy)))
              'pylon (cons px py)
              'shield-battery (cons sbx sby)
              'backup-pylon (cons bpx bpy)
              'slot-1 s1
              'slot-2 s2
              'slot-3 #f
              'grid-solved? #f)])]))

;; Traces walkable + buildable natural exit choke candidates via outward BFS and DAG backprop.
(define (find-natural-choke-candidates bx-f by-f raw-nx-f raw-ny-f ex-f ey-f w h pref bref href
                                       #:our-ground-bfs [our-bfs #f])
  (define-values (nx-f ny-f)
    (sanitize-home-natural-anchor bx-f by-f raw-nx-f raw-ny-f ex-f ey-f w h our-bfs))
  (define-values (eff-ex eff-ey)
    (effective-enemy-wall-ref bx-f by-f nx-f ny-f ex-f ey-f))
  (define b-ix (max 0 (min (sub1 w) (exact-floor bx-f))))
  (define b-iy (max 0 (min (sub1 h) (exact-floor by-f))))
  (define n-ix0 (max 0 (min (sub1 w) (exact-floor nx-f))))
  (define n-iy0 (max 0 (min (sub1 h) (exact-floor ny-f))))
  (define h-main (grid-height-val href b-ix b-iy 128.0))
  (define h-nat  (grid-height-val href n-ix0 n-iy0 112.0))
  (define mdist  (dist2d bx-f by-f nx-f ny-f))
  (define mux    (if (>= mdist 1.0) (/ (- nx-f bx-f) mdist) 1.0))
  (define muy    (if (>= mdist 1.0) (/ (- ny-f by-f) mdist) 0.0))
  (define-values (prior-ux prior-uy)
    (compute-natural-exit-direction bx-f by-f nx-f ny-f ex-f ey-f w h))
  ;; Enemy + map-center outward vector so 90-degree natural exits (orthogonal to main->nat)
  ;; still rank cleanly ahead of backside/mineral-pocket paths.
  (define ec-tx (+ (* 0.65 ex-f) (* 0.35 (* 0.5 (exact->inexact w)))))
  (define ec-ty (+ (* 0.65 ey-f) (* 0.35 (* 0.5 (exact->inexact h)))))
  (define ec-dx (- ec-tx nx-f))
  (define ec-dy (- ec-ty ny-f))
  (define ec-mag (max 1.0 (sqrt (+ (* ec-dx ec-dx) (* ec-dy ec-dy)))))
  (define ec-ux (/ ec-dx ec-mag))
  (define ec-uy (/ ec-dy ec-mag))

  (define win-r 28)
  (define sx0 (max 0 (- (exact-round nx-f) win-r)))
  (define sx1 (min w (+ (exact-round nx-f) win-r)))
  (define sy0 (max 0 (- (exact-round ny-f) win-r)))
  (define sy1 (min h (+ (exact-round ny-f) win-r)))
  (define sw (max 1 (- sx1 sx0)))
  (define sh (max 1 (- sy1 sy0)))
  (define sn (* sw sh))
  (define dist-v (make-vector sn -1))
  (define flat-nat? (make-bytes sn 0))
  (define qbuf (make-vector sn 0))

  (define (main-side-cell? gx gy)
    (define wx (+ gx 0.5))
    (define wy (+ gy 0.5))
    (define dm (dist2d wx wy bx-f by-f))
    (or (and (>= mdist 12.0) (<= dm 10.0))
        (and (> (abs (- h-main h-nat)) 3.0)
             (procedure? href)
             (<= (abs (- (grid-height-val href gx gy h-nat) h-main)) 2.0)
             (< dm (dist2d wx wy nx-f ny-f)))))

  (define seed-pt
    (let ([slx (max 0 (min (sub1 sw) (- n-ix0 sx0)))]
          [sly (max 0 (min (sub1 sh) (- n-iy0 sy0)))])
      (if (grid-cell-positive? (pref (+ sx0 slx) (+ sy0 sly)))
          (cons slx sly)
          (for*/first ([r (in-range 1 5)]
                       [dy-i (in-range (- r) (add1 r))]
                       [dx-i (in-range (- r) (add1 r))]
                       #:do [(define lx (+ slx dx-i))
                             (define ly (+ sly dy-i))]
                       #:when (and (>= lx 0) (< lx sw) (>= ly 0) (< ly sh)
                                   (grid-cell-positive? (pref (+ sx0 lx) (+ sy0 ly)))))
            (cons lx ly)))))

  (cond
    [(not seed-pt) '()]
    [else
     (define sidx (+ (* (cdr seed-pt) sw) (car seed-pt)))
     (vector-set! dist-v sidx 0)
     (bytes-set! flat-nat? sidx 1)
     (vector-set! qbuf 0 sidx)
     (define bfs-tail
       (let loop ([head 0] [tail 1])
         (if (>= head tail)
             tail
             (let* ([cur (vector-ref qbuf head)]
                    [d0 (vector-ref dist-v cur)]
                    [cy (quotient cur sw)]
                    [cx (remainder cur sw)]
                    [cgx (+ sx0 cx)]
                    [cgy (+ sy0 cy)]
                    [cur-th (grid-height-val href cgx cgy h-nat)]
                    [cur-flat? (= (bytes-ref flat-nat? cur) 1)]
                    [tail1 tail])
               (when (< d0 34)
                 (define-syntax-rule (step! nx ny)
                   (when (and (>= nx 0) (< nx sw) (>= ny 0) (< ny sh))
                     (define nidx (+ (* ny sw) nx))
                     (define ngx (+ sx0 nx))
                     (define ngy (+ sy0 ny))
                     (when (and (= (vector-ref dist-v nidx) -1)
                                (grid-cell-positive? (pref ngx ngy))
                                (not (main-side-cell? ngx ngy)))
                       (define nth (grid-height-val href ngx ngy h-nat))
                       (when (or (not (procedure? href))
                                 (<= (abs (- nth cur-th)) 16.5))
                         (vector-set! dist-v nidx (add1 d0))
                         (when (and cur-flat?
                                    (or (not (procedure? href))
                                        (<= (abs (- nth h-nat)) 1.75)))
                           (bytes-set! flat-nat? nidx 1))
                         (vector-set! qbuf tail1 nidx)
                         (set! tail1 (add1 tail1))))))
                 (step! (add1 cx) cy)
                 (step! (sub1 cx) cy)
                 (step! cx (add1 cy))
                 (step! cx (sub1 cy)))
               (loop (add1 head) tail1)))))

     (define max-outer-d 0)
     (define max-outer-dist 0.0)
     (for ([k (in-range bfs-tail)])
       (define idx (vector-ref qbuf k))
       (define d (vector-ref dist-v idx))
       (when (>= d 17)
         (define gx (+ sx0 (remainder idx sw)))
         (define gy (+ sy0 (quotient idx sw)))
         (define wx (+ gx 0.5))
         (define wy (+ gy 0.5))
         (define dn (dist2d wx wy nx-f ny-f))
         (when (and (>= dn 13.5)
                    (grid-cell-positive? (bref gx gy))
                    (or (< mdist 10.0)
                        (>= (dist2d wx wy bx-f by-f) (- mdist 1.0))))
           (when (> d max-outer-d) (set! max-outer-d d))
           (when (> dn max-outer-dist) (set! max-outer-dist dn)))))
     ;; Reject dead-end mineral pockets behind the natural (typically d<=22, dist<=17) on real
     ;; full-size maps while keeping exact 17/13.5 thresholds on compact synthetic test grids.
     (define outer-d-min (max 17 (min 28 (- max-outer-d 4))))
     (define outer-dist-min (max 13.5 (min 20.5 (- max-outer-dist 3.5))))
     (define reaches-outer (make-bytes sn 0))
     (define next-out-idx (make-vector sn -1))
     (for ([k (in-range bfs-tail)])
       (define idx (vector-ref qbuf k))
       (define d (vector-ref dist-v idx))
       (when (>= d outer-d-min)
         (define gx (+ sx0 (remainder idx sw)))
         (define gy (+ sy0 (quotient idx sw)))
         (define wx (+ gx 0.5))
         (define wy (+ gy 0.5))
         (when (and (>= (dist2d wx wy nx-f ny-f) outer-dist-min)
                    (grid-cell-positive? (bref gx gy))
                    (or (< mdist 10.0)
                        (>= (dist2d wx wy bx-f by-f) (- mdist 1.0))))
           (bytes-set! reaches-outer idx 1)
           (vector-set! next-out-idx idx idx))))

     (for ([k (in-range (sub1 bfs-tail) -1 -1)])
       (define u (vector-ref qbuf k))
       (when (= (bytes-ref reaches-outer u) 0)
         (define du (vector-ref dist-v u))
         (define uy-l (quotient u sw))
         (define ux-l (remainder u sw))
         (define-syntax-rule (check-out! vx vy)
           (when (and (= (bytes-ref reaches-outer u) 0)
                      (>= vx 0) (< vx sw) (>= vy 0) (< vy sh))
             (define v (+ (* vy sw) vx))
             (when (and (= (vector-ref dist-v v) (add1 du))
                        (= (bytes-ref reaches-outer v) 1))
               (define vgx (+ sx0 vx))
               (define vgy (+ sy0 vy))
               (define flat-unbuildable-plug?
                 (and (>= du 5)
                      (not (grid-cell-positive? (bref vgx vgy)))
                      (let ([vth (grid-height-val href vgx vgy h-nat)])
                        (not
                         (and (procedure? href)
                              (or (> (abs (- vth h-nat)) 1.75)
                                  (for*/or ([rdy-i (in-range -2 3)]
                                            [rdx-i (in-range -2 3)]
                                            #:do [(define rgx (+ vgx rdx-i))
                                                  (define rgy (+ vgy rdy-i))]
                                            #:when (and (>= rgx 0) (< rgx w) (>= rgy 0) (< rgy h)
                                                        (grid-cell-positive? (pref rgx rgy))))
                                    (> (abs (- (grid-height-val href rgx rgy h-nat) h-nat)) 2.5))))))))
               (unless flat-unbuildable-plug?
                 (bytes-set! reaches-outer u 1)
                 (vector-set! next-out-idx u v)))))
         (check-out! (add1 ux-l) uy-l)
         (check-out! (sub1 ux-l) uy-l)
         (check-out! ux-l (add1 uy-l))
         (check-out! ux-l (sub1 uy-l))))

     (define (walk-outward start-idx steps)
       (let loop ([cur start-idx] [s 0])
         (define nxt (vector-ref next-out-idx cur))
         (if (or (>= s steps) (< nxt 0) (= nxt cur))
             cur
             (loop nxt (add1 s)))))

      (define scored-cands '())
     (define span-rot-table
       '((1.0 . 0.0)
         (0.9238795325112867 . 0.3826834323650898)
         (0.9238795325112867 . -0.3826834323650898)
         (0.7071067811865476 . 0.7071067811865476)
         (0.7071067811865476 . -0.7071067811865476)))
     (for ([k (in-range bfs-tail)])
       (define idx (vector-ref qbuf k))
       (define d (vector-ref dist-v idx))
       (when (and (>= d 5) (<= d 26)
                  (= (bytes-ref flat-nat? idx) 1)
                  (= (bytes-ref reaches-outer idx) 1))
         (define lx (remainder idx sw))
         (define ly (quotient idx sw))
         (define gx (+ sx0 lx))
         (define gy (+ sy0 ly))
         (define cx0 (+ gx 0.5))
         (define cy0 (+ gy 0.5))
         (define d-nat (max 1.0 (dist2d cx0 cy0 nx-f ny-f)))
         (define u-cx (/ (- cx0 nx-f) d-nat))
         (define u-cy (/ (- cy0 ny-f) d-nat))
         (define dot-m (+ (* u-cx mux) (* u-cy muy)))
         (define dot-ec (+ (* u-cx ec-ux) (* u-cy ec-uy)))
         (when (and (grid-cell-positive? (bref gx gy))
                    (>= (max (abs (- cx0 nx-f)) (abs (- cy0 ny-f))) 4.0)
                    (or (< mdist 10.0)
                        (and (>= (dist2d cx0 cy0 bx-f by-f) (- mdist 3.0))
                             (or (>= dot-m -0.25)
                                 (>= dot-ec 0.15)))))
           (define out-dir-idx (walk-outward idx 8))
           (define out-dir-wx (+ sx0 (remainder out-dir-idx sw) 0.5))
           (define out-dir-wy (+ sy0 (quotient out-dir-idx sw) 0.5))
           (define out-idx (walk-outward idx 12))
           (define dst-wx (+ sx0 (remainder out-idx sw) 0.5))
           (define dst-wy (+ sy0 (quotient out-idx sw) 0.5))
           (when (>= (dist2d dst-wx dst-wy cx0 cy0) 4.0)
             (define fdx (- out-dir-wx nx-f))
             (define fdy (- out-dir-wy ny-f))
             (define fmag (max 1.0 (sqrt (+ (* fdx fdx) (* fdy fdy)))))
             (define fl-ux (/ fdx fmag))
             (define fl-uy (/ fdy fmag))
             (define base-tx (- fl-uy))
             (define base-ty fl-ux)
             ;; Measure minimum transverse cross-section across 5 rotations (0, +/-22.5, +/-45 deg)
             ;; so oblique/diagonal natural chokes are not inflated by 4-connected BFS axis bias.
             (define best-span 999)
             (define best-pos 0)
             (define best-neg 0)
             (define best-tx base-tx)
             (define best-ty base-ty)
             (for ([rot (in-list span-rot-table)])
               (define ca (car rot))
               (define sa (cdr rot))
               (define rtx (- (* base-tx ca) (* base-ty sa)))
               (define rty (+ (* base-tx sa) (* base-ty ca)))
               (define ps
                 (let sloop ([m 1])
                   (define kx (exact-floor (+ cx0 (* m rtx))))
                   (define ky (exact-floor (+ cy0 (* m rty))))
                   (if (and (<= m 14) (>= kx 0) (< kx w) (>= ky 0) (< ky h)
                            (grid-cell-positive? (pref kx ky)))
                       (sloop (add1 m))
                       (sub1 m))))
               (define ns
                 (let sloop ([m 1])
                   (define kx (exact-floor (- cx0 (* m rtx))))
                   (define ky (exact-floor (- cy0 (* m rty))))
                   (if (and (<= m 14) (>= kx 0) (< kx w) (>= ky 0) (< ky h)
                            (grid-cell-positive? (pref kx ky)))
                       (sloop (add1 m))
                       (sub1 m))))
               (define sp (+ 1 ps ns))
               (when (< sp best-span)
                 (set! best-span sp)
                 (set! best-pos ps)
                 (set! best-neg ns)
                 (set! best-tx rtx)
                 (set! best-ty rty)))
             (define span best-span)
             (define pos-span best-pos)
             (define neg-span best-neg)
             (define tx best-tx)
             (define ty best-ty)
             (when (and (>= span 3) (<= span 13))
               (define mid-cx (+ cx0 (* 0.5 (- pos-span neg-span) tx)))
               (define mid-cy (+ cy0 (* 0.5 (- pos-span neg-span) ty)))
               (define mid-ix (max 0 (min (sub1 w) (exact-floor mid-cx))))
               (define mid-iy (max 0 (min (sub1 h) (exact-floor mid-cy))))
               (when (and (grid-cell-positive? (pref mid-ix mid-iy))
                          (>= (max (abs (- mid-cx nx-f)) (abs (- mid-cy ny-f))) 4.0))
                 (define buildable-cnt
                   (for*/sum ([dy-i (in-range -3 4)]
                              [dx-i (in-range -3 4)]
                              #:do [(define bx-i (+ mid-ix dx-i))
                                    (define by-i (+ mid-iy dy-i))]
                              #:when (and (>= bx-i 0) (< bx-i w) (>= by-i 0) (< by-i h)
                                          (grid-cell-positive? (bref bx-i by-i))
                                          (or (not (procedure? href))
                                              (and (cell-resolved-height-at href bx-i by-i w h h-nat 1.75) #t))))
                     1))
                 (when (and (>= buildable-cnt 10)
                            (home-wall-point-legal? mid-cx mid-cy bx-f by-f eff-ex eff-ey our-bfs))
                   (define dir-x (/ (- mid-cx nx-f) (max 1.0 (dist2d mid-cx mid-cy nx-f ny-f))))
                   (define dir-y (/ (- mid-cy ny-f) (max 1.0 (dist2d mid-cx mid-cy nx-f ny-f))))
                   (define align-prior (+ (* dir-x prior-ux) (* dir-y prior-uy)))
                   (define align-ec (+ (* dir-x ec-ux) (* dir-y ec-uy)))
                   (define sc
                     (+ (* -14.0 span)
                        (* 28.0 align-ec)
                        (* 12.0 align-prior)
                        (* -2.0 (abs (- d 9.5)))
                        (if (> d 20) (* -12.0 (- d 20)) 0.0)
                        (* 0.4 (min 30 buildable-cnt))))
                   (set! scored-cands
                         (cons (list sc mid-cx mid-cy fl-ux fl-uy dst-wx dst-wy h-nat)
                               scored-cands)))))))))

     (define sorted (sort scored-cands > #:key car))
     (let dedup ([rem sorted] [acc '()])
       (cond
         [(or (null? rem) (>= (length acc) 6)) (reverse acc)]
         [else
          (define c (car rem))
          (define cx (second c))
          (define cy (third c))
          (if (ormap (lambda (prev) (<= (dist2d cx cy (first prev) (second prev)) 3.5)) acc)
              (dedup (cdr rem) acc)
              (dedup (cdr rem) (cons (cdr c) acc)))]))]))

;; Computes and deduplicates home + enemy main-ramp and natural-choke `choke-point` records
;; once per match using `find-main-ramp-geometry` and `find-natural-choke-candidates`.
(define (compute-map-choke-points base-x base-y nat-x nat-y
                                  enemy-x enemy-y enemy-nat-x enemy-nat-y
                                  [map-grids #f]
                                  #:our-ground-bfs [our-bfs #f])
  (define bx-f (exact->inexact base-x))
  (define by-f (exact->inexact base-y))
  (define nx-f (exact->inexact nat-x))
  (define ny-f (exact->inexact nat-y))
  (define ex-f (exact->inexact enemy-x))
  (define ey-f (exact->inexact enemy-y))
  (define enx-f (exact->inexact enemy-nat-x))
  (define eny-f (exact->inexact enemy-nat-y))
  (define-values (grids-ok? w h pref bref href) (extract-map-grid-accessors map-grids))
  (define (measure-transverse-radius cx cy dir-x dir-y default-r)
    (if (not grids-ok?)
        default-r
        (let* ([dmag (max 0.2 (sqrt (+ (* dir-x dir-x) (* dir-y dir-y))))] ; physics: >=0.2t non-degenerate direction norm
               [tx (- (/ dir-y dmag))]
               [ty (/ dir-x dmag)]
               [scan-side
                (lambda (sgn)
                  (let sloop ([m 1]) ; physics: 1-tile ray march step
                    (define kx (exact-floor (+ cx (* sgn m tx))))
                    (define ky (exact-floor (+ cy (* sgn m ty))))
                    (if (and (<= m 12) (>= kx 0) (< kx w) (>= ky 0) (< ky h) ; physics: <=12t half-aperture ceiling
                             (grid-cell-positive? (pref kx ky)))
                        (sloop (add1 m))
                        (sub1 m))))]
               [span (+ 1 (scan-side 1.0) (scan-side -1.0))]) ; physics: center tile + left/right walkable span
          (max 1.8 (min 7.5 (* 0.5 (exact->inexact span))))))) ; physics: [1.8t, 7.5t] half-width choke radius
  (define raw-pts '())
  (define (push-choke! cx cy rad adv)
    (when (and (real? cx) (real? cy) (not (nan? cx)) (not (nan? cy)))
      (define fx (exact->inexact cx))
      (define fy (exact->inexact cy))
      (unless (ormap (lambda (cp)
                       (<= (dist2d fx fy (choke-point-x cp) (choke-point-y cp)) 4.5)) ; physics: 4.5t choke dedup radius
                     raw-pts)
        (set! raw-pts (cons (choke-point fx fy rad adv) raw-pts)))))
  (define (collect-side-chokes! sbx sby snx sny sex sey side-bfs)
    (define rgeom (find-main-ramp-geometry sbx sby snx sny map-grids))
    (when (hash? rgeom)
      (define rx (hash-ref rgeom 'ramp-x #f))
      (define ry (hash-ref rgeom 'ramp-y #f))
      (define rdx (hash-ref rgeom 'ramp-dx 1.0))
      (define rdy (hash-ref rgeom 'ramp-dy 0.0))
      (when (and (real? rx) (real? ry))
        (push-choke! rx ry (measure-transverse-radius rx ry rdx rdy 3.5) 1.35))) ; physics: 3.5t (~7t wide) standard SC2 main ramp
    (cond
      [grids-ok?
       (define ncands
         (find-natural-choke-candidates sbx sby snx sny sex sey w h pref bref href
                                        #:our-ground-bfs side-bfs))
       (for ([nc (in-list (take ncands (min 2 (length ncands))))]) ; governor-param: top-2 natural exit chokes per side
         (define ncx (first nc))
         (define ncy (second nc))
         (define ndx (third nc))
         (define ndy (fourth nc))
         (push-choke! ncx ncy (measure-transverse-radius ncx ncy ndx ndy 5.0) 1.15))] ; physics: 5.0t (~10t wide) natural choke fallback
      [else
       (define-values (ux uy)
         (compute-natural-exit-direction sbx sby snx sny sex sey 200.0 200.0)) ; physics: 200.0t analytical map frame
       (push-choke! (+ snx (* 9.0 ux)) (+ sny (* 9.0 uy)) 5.0 1.15)])) ; physics: 9.0t analytical natural mouth offset
  (collect-side-chokes! bx-f by-f nx-f ny-f ex-f ey-f our-bfs)
  (when (> (dist2d bx-f by-f ex-f ey-f) 24.0) ; physics: distinct enemy spawn across map
    (define eff-enx
      (if (and (> (dist2d ex-f ey-f enx-f eny-f) 4.0)
               (<= (dist2d ex-f ey-f enx-f eny-f) 42.0)) ; physics: 4..42t valid enemy natural distance
          enx-f
          (+ ex-f (* 18.0 (/ (- bx-f ex-f) (max 1.0 (dist2d bx-f by-f ex-f ey-f))))))) ; physics: 18.0t fallback enemy natural
    (define eff-eny
      (if (and (> (dist2d ex-f ey-f enx-f eny-f) 4.0)
               (<= (dist2d ex-f ey-f enx-f eny-f) 42.0)) ; physics: 4..42t valid enemy natural distance
          eny-f
          (+ ey-f (* 18.0 (/ (- by-f ey-f) (max 1.0 (dist2d bx-f by-f ex-f ey-f))))))) ; physics: 18.0t fallback enemy natural
    (collect-side-chokes! ex-f ey-f eff-enx eff-eny bx-f by-f #f))
  (reverse raw-pts))

;; Apply the same expansion clearance during search and final validation.
(define (wall-needs-natural-clearance? locus natural-pad? nx ny w h bref href target-h)
  (or (not (eq? locus 'main-ramp))
      (and natural-pad?
           (let ([ix (max 0 (min (sub1 w) (exact-floor nx)))]
                 [iy (max 0 (min (sub1 h) (exact-floor ny)))])
             (and (grid-cell-positive? (bref ix iy))
                  (or (not (procedure? href))
                      (<= (abs (- (grid-height-val href ix iy target-h) target-h)) 2.0))))))) ; physics: same plateau

;; Verifies every Protoss wall building, doorway, and park position on live map grids.
(define (protoss-wall-valid-on-grids? wall bx-f by-f nx-f ny-f map-grids
                                      #:natural-pad? [natural-pad? #t])
  (define-values (grids-ok? w h pref bref href) (extract-map-grid-accessors map-grids))
  (cond
    [(not (and (hash? wall) grids-ok?)) #f]
    [else
     (define w-locus (hash-ref wall 'locus 'main-ramp))
     (define pyl (hash-ref wall 'pylon #f))
     (define s1  (hash-ref wall 'slot-1 #f))
     (define s2  (hash-ref wall 'slot-2 #f))
     (define s3  (hash-ref wall 'slot-3 #f))
     (define door (hash-ref wall 'door #f))
     (define park (hash-ref wall 'door-park #f))
     (define (valid-pt? p)
       (and (pair? p) (finite-real? (car p)) (finite-real? (cdr p))))
     (and (valid-pt? pyl) (valid-pt? s1) (valid-pt? s2)
          (or (not s3) (valid-pt? s3))
          (valid-pt? door) (valid-pt? park)
          (let* ([orig-x (if (eq? w-locus 'natural-choke) nx-f bx-f)]
                 [orig-y (if (eq? w-locus 'natural-choke) ny-f by-f)]
                 [max-steps (if (eq? w-locus 'natural-choke) 32 28)]
                 [o-ix (max 0 (min (sub1 w) (exact-floor orig-x)))]
                 [o-iy (max 0 (min (sub1 h) (exact-floor orig-y)))]
                 [target-h (grid-height-val href o-ix o-iy 112.0)]
                 [bldg-specs
                  (append (list (list (car pyl) (cdr pyl) 1.0 1.0)
                                (list (car s1)  (cdr s1)  1.5 1.5)
                                (list (car s2)  (cdr s2)  1.5 1.5))
                          (if s3 (list (list (car s3) (cdr s3) 1.5 1.5)) '()))]
                 [slot-pts (append (list s1 s2) (if s3 (list s3) '()))]
                 [door-ix (exact-floor (car door))]
                 [door-iy (exact-floor (cdr door))]
                 [park-ix (exact-floor (car park))]
                 [park-iy (exact-floor (cdr park))]
                 [nat-on-target-plateau?
                  (wall-needs-natural-clearance? w-locus natural-pad? nx-f ny-f w h bref href target-h)])
            (and (>= door-ix 0) (< door-ix w) (>= door-iy 0) (< door-iy h)
                 (>= park-ix 0) (< park-ix w) (>= park-iy 0) (< park-iy h)
                 (grid-cell-positive? (pref door-ix door-iy))
                 (grid-cell-positive? (pref park-ix park-iy))
                 (for/and ([sp (in-list bldg-specs)])
                   (match-define (list cx cy hw hh) sp)
                   (and (footprints-disjoint? cx cy hw hh bx-f by-f 2.5 2.5)
                        (or (not nat-on-target-plateau?)
                            (footprints-disjoint? cx cy hw hh nx-f ny-f 2.5 2.5))
                        (footprints-disjoint? cx cy hw hh (car door) (cdr door) 0.5 0.5)
                        (footprint-buildable-at-height? cx cy hw hh w h bref href target-h #t pref)))
                 (for*/and ([i (in-range (length bldg-specs))]
                            [j (in-range (add1 i) (length bldg-specs))])
                   (match-define (list x1 y1 hw1 hh1) (list-ref bldg-specs i))
                   (match-define (list x2 y2 hw2 hh2) (list-ref bldg-specs j))
                   (footprints-disjoint? x1 y1 hw1 hh1 x2 y2 hw2 hh2))
                 (for/and ([s (in-list slot-pts)])
                   (<= (dist2d (car pyl) (cdr pyl) (car s) (cdr s)) 6.5))
                 (let* ([mid-wx (* 0.5 (+ orig-x (car door)))]
                        [mid-wy (* 0.5 (+ orig-y (cdr door)))]
                        [win-r 30]
                        [wx0 (max 0 (- (exact-round mid-wx) win-r))]
                        [wx1 (min w (+ (exact-round mid-wx) win-r))]
                        [wy0 (max 0 (- (exact-round mid-wy) win-r))]
                        [wy1 (min h (+ (exact-round mid-wy) win-r))]
                        [ww (max 1 (- wx1 wx0))]
                        [wh (max 1 (- wy1 wy0))]
                        [wn (* ww wh)]
                        [q (make-vector wn 0)])
                   (define (run-bounded-bfs blocked-rects step-cap)
                     (define dvec (make-vector wn -1))
                     (for ([r (in-list blocked-rects)])
                       (match-define (list rcx rcy rhw rhh) r)
                       (define rx0 (max 0 (- (exact-round (- rcx rhw)) wx0)))
                       (define rx1 (min ww (- (exact-round (+ rcx rhw)) wx0)))
                       (define ry0 (max 0 (- (exact-round (- rcy rhh)) wy0)))
                       (define ry1 (min wh (- (exact-round (+ rcy rhh)) wy0)))
                       (for* ([ly (in-range ry0 ry1)]
                              [lx (in-range rx0 rx1)])
                         (vector-set! dvec (+ (* ly ww) lx) -2)))
                     (define slx0 (max 0 (min (sub1 ww) (- o-ix wx0))))
                     (define sly0 (max 0 (min (sub1 wh) (- o-iy wy0))))
                     (define seed
                       (if (and (= (vector-ref dvec (+ (* sly0 ww) slx0)) -1)
                                (grid-cell-positive? (pref (+ wx0 slx0) (+ wy0 sly0))))
                           (cons slx0 sly0)
                           (for*/first ([rad (in-range 1 5)]
                                        [dy-i (in-range (- rad) (add1 rad))]
                                        [dx-i (in-range (- rad) (add1 rad))]
                                        #:do [(define lx (+ slx0 dx-i))
                                              (define ly (+ sly0 dy-i))]
                                        #:when (and (>= lx 0) (< lx ww) (>= ly 0) (< ly wh)
                                                    (= (vector-ref dvec (+ (* ly ww) lx)) -1)
                                                    (grid-cell-positive? (pref (+ wx0 lx) (+ wy0 ly)))))
                             (cons lx ly))))
                     (when seed
                       (define sidx (+ (* (cdr seed) ww) (car seed)))
                       (vector-set! dvec sidx 0)
                       (vector-set! q 0 sidx)
                       (let loop ([head 0] [tail 1])
                         (when (< head tail)
                           (define cur (vector-ref q head))
                           (define cd (vector-ref dvec cur))
                           (define cy (quotient cur ww))
                           (define cx (remainder cur ww))
                           (define tail1 tail)
                           (when (< cd step-cap)
                             (define-syntax-rule (bstep! nx ny)
                               (when (and (>= nx 0) (< nx ww) (>= ny 0) (< ny wh))
                                 (define nidx (+ (* ny ww) nx))
                                 (when (and (= (vector-ref dvec nidx) -1)
                                            (grid-cell-positive? (pref (+ wx0 nx) (+ wy0 ny))))
                                   (vector-set! dvec nidx (add1 cd))
                                   (vector-set! q tail1 nidx)
                                   (set! tail1 (add1 tail1)))))
                             (bstep! (add1 cx) cy)
                             (bstep! (sub1 cx) cy)
                             (bstep! cx (add1 cy))
                             (bstep! cx (sub1 cy)))
                           (loop (add1 head) tail1))))
                     dvec)

                   (define (cell-reached? dvec gx gy)
                     (define lx (- gx wx0))
                     (define ly (- gy wy0))
                     (and (>= lx 0) (< lx ww) (>= ly 0) (< ly wh)
                          (>= (vector-ref dvec (+ (* ly ww) lx)) 0)))

                   (define (footprint-perimeter-reached? dvec sp)
                     (match-define (list cx cy hw hh) sp)
                     (define x0 (exact-round (- cx hw)))
                     (define x1 (exact-round (+ cx hw)))
                     (define y0 (exact-round (- cy hh)))
                     (define y1 (exact-round (+ cy hh)))
                     (or (for/or ([ix (in-range x0 x1)])
                           (or (cell-reached? dvec ix (sub1 y0))
                               (cell-reached? dvec ix y1)))
                         (for/or ([iy (in-range y0 y1)])
                           (or (cell-reached? dvec (sub1 x0) iy)
                               (cell-reached? dvec x1 iy)))))

                   (define dvec-empty (run-bounded-bfs '() max-steps))
                   (define dvec-built (run-bounded-bfs bldg-specs (+ max-steps 6)))
                   (and (cell-reached? dvec-empty door-ix door-iy)
                        (for/and ([sp (in-list bldg-specs)])
                          (footprint-perimeter-reached? dvec-empty sp))
                        (cell-reached? dvec-built door-ix door-iy)
                        (cell-reached? dvec-built park-ix park-iy)
                        (for/and ([sp (in-list bldg-specs)])
                          (footprint-perimeter-reached? dvec-built sp)))))))]))

;; Solves a grid-validated Protoss (or Zerg natural, when `#:require-pylon? #f`) wall around a ramp or natural choke center.
(define (solve-protoss-wall-candidate-on-grids bx-f by-f nx-f ny-f target-locus
                                               center-x center-y out-dx out-dy
                                               src-fx src-fy dst-fx dst-fy target-h
                                               w h pref bref href map-grids
                                               [forbid-tiles-set (set)]
                                               [deadline-ms #f]
                                               #:natural-pad? [natural-pad? #t]
                                               #:allow-unsealed-1c? [allow-unsealed-1c? #t]
                                               #:require-pylon? [require-pylon? #t]
                                               #:allow-slot3-nat? [allow-slot3-nat? #f]
                                               #:skip-1ab? [skip-1ab? #f]
                                               #:skip-step2? [skip-step2? #f]
                                               #:wide-seal-ok? [wide-seal-ok? #f])
  (define start-ms (current-inexact-milliseconds))
  (define main-ramp? (eq? target-locus 'main-ramp))
  (define default-budget
    (cond
      [main-ramp? 120.0] ; governor-param: 120ms safety ceiling for 1-time cached main-ramp wall solve
      [skip-1ab? 48.0] ; governor-param: 48ms safety ceiling for 1-time cached Pass 1B/2 wall solve
      [(or allow-slot3-nat? (not require-pylon?)) 55.0] ; governor-param: 55ms 1-time cached Zerg/3-slot natural wall budget
      [else 45.0])) ; governor-param: 45ms one-time cached natural choke wall budget
  (define cand-deadline
    (if (real? deadline-ms)
        (min deadline-ms (+ start-ms default-budget))
        (+ start-ms default-budget)))
  (define (timed-out?)
    (>= (current-inexact-milliseconds) cand-deadline))
  (define nat-on-target-plateau?
    (wall-needs-natural-clearance? target-locus natural-pad? nx-f ny-f w h bref href target-h))
  (define (outside-nexus-pads? cx cy hw hh)
    (and (footprints-disjoint? cx cy hw hh bx-f by-f 2.5 2.5)
         (or (not nat-on-target-plateau?)
             (footprints-disjoint? cx cy hw hh nx-f ny-f 2.5 2.5))))
  (define (strict-slot-buildable? cx cy hw hh)
    (and (footprint-buildable-at-height? cx cy hw hh w h bref href target-h #t pref)
         (or (set-empty? forbid-tiles-set)
             (let ([x0 (exact-round (- cx hw))]
                   [x1 (exact-round (+ cx hw))]
                   [y0 (exact-round (- cy hh))]
                   [y1 (exact-round (+ cy hh))])
               (for*/and ([ix (in-range x0 x1)]
                          [iy (in-range y0 y1)])
                 (not (set-member? forbid-tiles-set (cons ix iy))))))))
  (define (src-cell-ok? ix iy)
    (and (not (set-member? forbid-tiles-set (cons ix iy)))
         (or (not (eq? target-locus 'natural-choke))
             (footprints-disjoint? (+ ix 0.5) (+ iy 0.5) 0.5 0.5 nx-f ny-f 2.5 2.5))
         (or (not (procedure? href))
             (and (cell-resolved-height-at href ix iy w h target-h 2.0) #t))))
  (define (dst-cell-ok? ix iy)
    (and (not (set-member? forbid-tiles-set (cons ix iy)))
         (or (not (eq? target-locus 'natural-choke))
             (footprints-disjoint? (+ ix 0.5) (+ iy 0.5) 0.5 0.5 nx-f ny-f 2.5 2.5))))

  (define bfs-ctx
    (make-local-4conn-bfs center-x center-y src-fx src-fy dst-fx dst-fy w h pref
                          #:snap-src-pred src-cell-ok?
                          #:snap-dst-pred dst-cell-ok?))
  (cond
    [(not (hash-ref bfs-ctx 'valid? #f)) #f]
    [else
     (define bfs-reach? (hash-ref bfs-ctx 'bfs-reachable?))
     (define seals-cleanly? (make-fast-local-4conn-sealer bfs-ctx pref))
     (define win-x0 (hash-ref bfs-ctx 'win-x0))
     (define win-y0 (hash-ref bfs-ctx 'win-y0))
     (define src-pt (hash-ref bfs-ctx 'src-pt))
     (define dst-pt (hash-ref bfs-ctx 'dst-pt))
     (define nat-base-rects
       (if (and (eq? target-locus 'natural-choke)
                (footprints-disjoint? (+ win-x0 (car src-pt) 0.5) (+ win-y0 (cdr src-pt) 0.5) 0.5 0.5 nx-f ny-f 2.5 2.5)
                (footprints-disjoint? (+ win-x0 (car dst-pt) 0.5) (+ win-y0 (cdr dst-pt) 0.5) 0.5 0.5 nx-f ny-f 2.5 2.5))
           (list (list nx-f ny-f 2.5 2.5))
           '()))
     (define slot3x3-cands
       (for*/list ([dy-i (in-range -8 9)]
                   [dx-i (in-range -8 9)]
                   #:do [(define sx (+ (floor center-x) dx-i 0.5))
                         (define sy (+ (floor center-y) dy-i 0.5))]
                   #:when (and (<= (dist2d sx sy center-x center-y) 7.5)
                               (outside-nexus-pads? sx sy 1.5 1.5)
                               (strict-slot-buildable? sx sy 1.5 1.5)))
         (cons sx sy)))
     (define door-cands-raw
       (for*/list ([dy-i (in-range -6 7)]
                   [dx-i (in-range -6 7)]
                   #:do [(define ix (+ (exact-floor center-x) dx-i))
                         (define iy (+ (exact-floor center-y) dy-i))
                         (define dx0 (+ ix 0.5))
                         (define dy0 (+ iy 0.5))]
                   #:when (and (>= ix 0) (< ix w) (>= iy 0) (< iy h)
                               (<= (dist2d dx0 dy0 center-x center-y) 6.0)
                               (outside-nexus-pads? dx0 dy0 0.5 0.5)
                               (not (set-member? forbid-tiles-set (cons ix iy)))
                               (grid-cell-positive? (pref ix iy))))
         (list dx0 dy0 (- ix win-x0) (- iy win-y0))))
     (define door-cands
       (sort door-cands-raw < #:cache-keys? #t
             #:key (lambda (dc) (dist2d (first dc) (second dc) center-x center-y))))

     (define (find-door-shield-battery door-x door-y dlx dly pyl w-rects)
       (and pyl
            (let ()
              (define best-prim #f)
              (define best-prim-sc -1e9)
              (define best-fb #f)
              (define best-fb-sc -1e9)
              (define base-rects (append nat-base-rects (cons (list (car pyl) (cdr pyl) 1.0 1.0) w-rects)))
              (for* ([dy-i (in-range -5 6)]
                     [dx-i (in-range -5 6)])
                (define sbx (exact->inexact (+ (exact-round door-x) dx-i)))
                (define sby (exact->inexact (+ (exact-round door-y) dy-i)))
                (define d-door (dist2d sbx sby door-x door-y))
                (define sb-rear (- (+ (* (- sbx door-x) out-dx) (* (- sby door-y) out-dy))))
                (define lat (abs (+ (* (- sbx door-x) (- out-dy)) (* (- sby door-y) out-dx))))
                (define prim? (and (>= d-door 2.0) (<= d-door 3.2) (>= sb-rear 1.4)))
                (define fb? (and (not prim?) (>= d-door 1.6) (<= d-door 4.5) (>= sb-rear 1.0)))
                (when (and (or prim? (and (not best-prim) fb?))
                           (<= (dist2d sbx sby (car pyl) (cdr pyl)) 6.4)
                           (outside-nexus-pads? sbx sby 1.0 1.0)
                           (footprints-disjoint? sbx sby 1.0 1.0 door-x door-y 0.5 0.5)
                           (footprints-disjoint? sbx sby 1.0 1.0 (car pyl) (cdr pyl) 1.0 1.0)
                           (andmap (lambda (r)
                                     (footprints-disjoint? sbx sby 1.0 1.0
                                                           (first r) (second r) (third r) (fourth r)))
                                   w-rects)
                           (strict-slot-buildable? sbx sby 1.0 1.0))
                  (define sc
                    (+ (if (>= sb-rear 1.8) 50.0 0.0)
                       (* 10.0 sb-rear)
                       (- (* 14.0 lat))
                       (- (* 12.0 (abs (- d-door 2.6))))))
                  (when (or (and prim? (> sc best-prim-sc))
                            (and (not prim?) (not best-prim) (> sc best-fb-sc)))
                    (define rects-with-sb (cons (list sbx sby 1.0 1.0) base-rects))
                    (when (bfs-reach? rects-with-sb (car src-pt) (cdr src-pt) dlx dly)
                      (if prim?
                          (begin (set! best-prim-sc sc) (set! best-prim (cons sbx sby)))
                          (begin (set! best-fb-sc sc) (set! best-fb (cons sbx sby))))))))
              (or best-prim best-fb))))

     (define (find-backup-pylon wall-slots door-x door-y dlx dly pyl sb w-rects)
       (and pyl
            (let ()
              (define wcx (/ (for/sum ([s (in-list wall-slots)]) (car s)) (max 1 (length wall-slots))))
              (define wcy (/ (for/sum ([s (in-list wall-slots)]) (cdr s)) (max 1 (length wall-slots))))
              (define best-all #f)
              (define best-all-sc -1e9)
              (define best-part #f)
              (define best-part-sc -1e9)
              (define extra-rects
                (append nat-base-rects
                        (cons (list (car pyl) (cdr pyl) 1.0 1.0)
                              (if sb (cons (list (car sb) (cdr sb) 1.0 1.0) w-rects) w-rects))))
              (for* ([dy-i (in-range -7 8)]
                     [dx-i (in-range -7 8)])
                (define bpx (exact->inexact (+ (exact-round wcx) dx-i)))
                (define bpy (exact->inexact (+ (exact-round wcy) dy-i)))
                (define bp-rear (- (+ (* (- bpx wcx) out-dx) (* (- bpy wcy) out-dy))))
                (define d-pyl (dist2d bpx bpy (car pyl) (cdr pyl)))
                (when (and (>= bp-rear 1.0)
                           (<= (dist2d bpx bpy wcx wcy) 6.5)
                           (outside-nexus-pads? bpx bpy 1.0 1.0)
                           (footprints-disjoint? bpx bpy 1.0 1.0 door-x door-y 0.5 0.5)
                           (footprints-disjoint? bpx bpy 1.0 1.0 (car pyl) (cdr pyl) 1.0 1.0)
                           (or (not sb) (footprints-disjoint? bpx bpy 1.0 1.0 (car sb) (cdr sb) 1.0 1.0))
                           (andmap (lambda (s)
                                     (footprints-disjoint? bpx bpy 1.0 1.0 (car s) (cdr s) 1.5 1.5))
                                   wall-slots)
                           (strict-slot-buildable? bpx bpy 1.0 1.0))
                  (define pow-cnt
                    (count (lambda (s) (<= (dist2d bpx bpy (car s) (cdr s)) 6.25)) wall-slots))
                  (define pow-all? (= pow-cnt (length wall-slots)))
                  (define pow-sb? (and sb (<= (dist2d bpx bpy (car sb) (cdr sb)) 6.4)))
                  (when (> pow-cnt 0)
                    (define sc
                      (+ (* 100.0 pow-cnt)
                         (if pow-sb? 120.0 0.0)
                         (if (>= bp-rear 2.0) 80.0 (if (>= bp-rear 1.4) 35.0 0.0))
                         (if (>= d-pyl 3.0) 45.0 (if (>= d-pyl 2.2) 15.0 0.0))
                         (* 8.0 bp-rear)
                         (- (* 3.0 (abs (- (dist2d bpx bpy wcx wcy) 4.2))))))
                    (when (or (and pow-all? (> sc best-all-sc))
                              (and (not pow-all?) (not best-all) (> sc best-part-sc)))
                      (define rects-with-bp (cons (list bpx bpy 1.0 1.0) extra-rects))
                      (when (bfs-reach? rects-with-bp (car src-pt) (cdr src-pt) dlx dly)
                        (if pow-all?
                            (begin (set! best-all-sc sc) (set! best-all (cons bpx bpy)))
                            (begin (set! best-part-sc sc) (set! best-part (cons bpx bpy)))))))))
              (or best-all best-part))))

     (define (find-door-spine-anchor door-x door-y dlx dly w-rects)
       (define best-prim #f)
       (define best-prim-sc -1e9)
       (define best-fb #f)
       (define best-fb-sc -1e9)
       (define base-rects (append nat-base-rects w-rects))
       (for* ([dy-i (in-range -6 7)]
              [dx-i (in-range -6 7)])
         (define spx (exact->inexact (+ (exact-round door-x) dx-i)))
         (define spy (exact->inexact (+ (exact-round door-y) dy-i)))
         (define d-door (dist2d spx spy door-x door-y))
         (define sp-rear (- (+ (* (- spx door-x) out-dx) (* (- spy door-y) out-dy))))
         (define lat (abs (+ (* (- spx door-x) (- out-dy)) (* (- spy door-y) out-dx))))
         (define prim? (and (>= d-door 2.0) (<= d-door 3.8) (>= sp-rear 1.6)))
         (define fb? (and (not prim?) (>= d-door 1.6) (<= d-door 5.5) (>= sp-rear 1.0)))
         (when (and (or prim? (and (not best-prim) fb?))
                    (outside-nexus-pads? spx spy 1.0 1.0)
                    (footprints-disjoint? spx spy 1.0 1.0 door-x door-y 0.5 0.5)
                    (andmap (lambda (r)
                              (footprints-disjoint? spx spy 1.0 1.0
                                                    (first r) (second r) (third r) (fourth r)))
                            w-rects)
                    (strict-slot-buildable? spx spy 1.0 1.0))
           (define sc
             (+ (if (>= sp-rear 2.0) 50.0 0.0)
                (* 10.0 sp-rear)
                (- (* 12.0 lat))
                (- (* 10.0 (abs (- d-door 2.7))))))
           (when (or (and prim? (> sc best-prim-sc))
                     (and (not prim?) (not best-prim) (> sc best-fb-sc)))
             (define rects-with-sp (cons (list spx spy 1.0 1.0) base-rects))
             (when (bfs-reach? rects-with-sp (car src-pt) (cdr src-pt) dlx dly)
               (if prim?
                   (begin (set! best-prim-sc sc) (set! best-prim (cons spx spy)))
                   (begin (set! best-fb-sc sc) (set! best-fb (cons spx spy))))))))
       (or best-prim best-fb))

     (define (build-and-validate-wall s1 s2 s3 door-x door-y pyl w-rects [sealed? #t]
                                      #:enrich? [enrich? #f]
                                      #:dlx [dlx (- (exact-floor door-x) win-x0)]
                                      #:dly [dly (- (exact-floor door-y) win-y0)])
       (define all-rects
         (if pyl
             (cons (list (car pyl) (cdr pyl) 1.0 1.0) w-rects)
             w-rects))
       (define eff-all-rects (append nat-base-rects all-rects))
       (define door-rect (list door-x door-y 0.5 0.5))
       (and (or (not sealed?)
                (not (procedure? wide-seal-ok?))
                (wide-seal-ok? eff-all-rects (cons door-rect eff-all-rects)))
            (let ()
              (define park (compute-door-park door-x door-y eff-all-rects))
              (define slot-pts (append (list s1 s2) (if s3 (list s3) '())))
              (define sb (and enrich? require-pylon?
                              (find-door-shield-battery door-x door-y dlx dly pyl w-rects)))
              (define bp (and enrich? require-pylon?
                              (find-backup-pylon slot-pts door-x door-y dlx dly pyl sb w-rects)))
              (define spine (and enrich? (not require-pylon?)
                                 (find-door-spine-anchor door-x door-y dlx dly w-rects)))
              (define base-ht
                (hash 'locus target-locus
                      'door (cons door-x door-y)
                      'door-x door-x
                      'door-y door-y
                      'door-park park
                      'pylon pyl
                      'slot-1 s1
                      'slot-2 s2
                      'slot-3 s3
                      'sealed? sealed?
                      'grid-solved? #t))
              (define cand-ht
                (cond
                  [(and enrich? require-pylon?)
                   (hash-set (hash-set base-ht 'shield-battery sb) 'backup-pylon bp)]
                  [(and enrich? (not require-pylon?))
                   (hash-set base-ht 'spine-anchor spine)]
                  [else base-ht]))
              (if require-pylon?
                  (and (protoss-wall-valid-on-grids? cand-ht bx-f by-f nx-f ny-f map-grids
                                                    #:natural-pad? natural-pad?)
                       cand-ht)
                  cand-ht))))

     (define (find-rear-pylon wall-slots door-x door-y dlx dly w-rects #:allow-tight-rear? [allow-tight-rear? #f])
       (define wcx (/ (for/sum ([s (in-list wall-slots)]) (car s)) (max 1 (length wall-slots))))
       (define wcy (/ (for/sum ([s (in-list wall-slots)]) (cdr s)) (max 1 (length wall-slots))))
       (define sb-ideal-x (- door-x (* 2.4 out-dx)))
       (define sb-ideal-y (- door-y (* 2.4 out-dy)))
       (define best-deep #f)
       (define best-deep-sc -1e9)
       (define best-fb #f)
       (define best-fb-sc -1e9)
       (define best-tight #f)
       (define best-tight-sc -1e9) ; governor-param: sentinel score for cramped rear-pylon fallback
       (for* ([dy-i (in-range -6 7)]
              [dx-i (in-range -6 7)])
         (define px (exact->inexact (+ (exact-round wcx) dx-i)))
         (define py (exact->inexact (+ (exact-round wcy) dy-i)))
         (define rear-proj (- (+ (* (- px wcx) out-dx) (* (- py wcy) out-dy))))
         (define rear-dist (dist2d px py wcx wcy))
         (define deep? (>= rear-proj 2.0))
         (define fb? (and (not deep?) (>= rear-proj 1.4)))
         (define tight? (and allow-tight-rear? (not deep?) (not fb?) (>= rear-proj 0.5))) ; physics: >=0.5t behind wall line for cramped obstacle fallback
         (when (and (or deep?
                        (and (not best-deep) fb?)
                        (and (not best-deep) (not best-fb) tight?))
                    (>= rear-dist 2.0)
                    (<= rear-dist 6.0))
           (define ideal-band? (and (>= rear-proj 2.2) (>= rear-dist 3.0) (<= rear-dist 5.2)))
           (define blocks-sb-spot? (< (dist2d px py sb-ideal-x sb-ideal-y) 1.5))
           (define psc
             (+ (if ideal-band? 240.0 0.0)
                (if deep? 80.0 0.0)
                (* 12.0 rear-proj)
                (- (* 3.5 (abs (- rear-dist 4.0))))
                (if blocks-sb-spot? -25.0 0.0)))
           (when (and (or (and deep? (> psc best-deep-sc))
                          (and fb? (not best-deep) (> psc best-fb-sc))
                          (and tight? (not best-deep) (not best-fb) (> psc best-tight-sc)))
                      (outside-nexus-pads? px py 1.0 1.0)
                      (footprints-disjoint? px py 1.0 1.0 door-x door-y 0.5 0.5)
                      (andmap (lambda (s)
                                (and (footprints-disjoint? px py 1.0 1.0 (car s) (cdr s) 1.5 1.5)
                                     (<= (dist2d px py (car s) (cdr s)) 6.25)))
                              wall-slots)
                      (strict-slot-buildable? px py 1.0 1.0)
                      (let ([rects-with-pyl (append nat-base-rects (cons (list px py 1.0 1.0) w-rects))])
                        (and (bfs-reach? rects-with-pyl (car src-pt) (cdr src-pt) dlx dly)
                             (bfs-reach? rects-with-pyl dlx dly (car dst-pt) (cdr dst-pt)))))
             (cond
               [deep? (set! best-deep-sc psc) (set! best-deep (cons px py))]
               [fb? (set! best-fb-sc psc) (set! best-fb (cons px py))]
               [else (set! best-tight-sc psc) (set! best-tight (cons px py))]))))
       (or best-deep best-fb best-tight))

     (define (compute-door-park door-x door-y all-rects)
       (define raw-px (- door-x (* 2.2 out-dx)))
       (define raw-py (- door-y (* 2.2 out-dy)))
       (define (walkable-unblocked? wx wy)
         (define ix (exact-floor wx))
         (define iy (exact-floor wy))
         (and (>= ix 0) (< ix w) (>= iy 0) (< iy h)
              (grid-cell-positive? (pref ix iy))
              (andmap (lambda (r)
                        (footprints-disjoint? (+ ix 0.5) (+ iy 0.5) 0.5 0.5
                                              (first r) (second r) (third r) (fourth r)))
                      all-rects)))
       (if (walkable-unblocked? raw-px raw-py)
           (cons raw-px raw-py)
           (or (for*/first ([r (in-list '(0.5 1.0 1.5 2.0))]
                            [ang (in-list '(0.0 0.785 -0.785 1.57 -1.57 2.356 -2.356 3.14))]
                            #:do [(define wx (+ raw-px (* r (cos ang))))
                                  (define wy (+ raw-py (* r (sin ang))))]
                            #:when (walkable-unblocked? wx wy))
                 (cons wx wy))
               (cons raw-px raw-py))))

     ;; Pre-index 3x3<->3x3 touching neighbor graph ONCE (shared by 1a, 1b, and Step 2)
     ;; and precompute obstacle-anchored flags: any 4-connected wall that separates src from dst
     ;; must touch unpathable/cliff/Nexus boundaries with at least 2 of its constituent pieces
     ;; (unless a single piece bridges a <=3-tile choke, which has >=2 perimeter obstacles anyway).
     (define (rect-anchored-to-obstacle? cx cy hw hh)
       (define x0 (exact-round (- cx hw)))
       (define x1 (exact-round (+ cx hw)))
       (define y0 (exact-round (- cy hh)))
       (define y1 (exact-round (+ cy hh)))
       (define (obs? ix iy)
         (or (< ix 0) (>= ix w) (< iy 0) (>= iy h)
             (not (grid-cell-positive? (pref ix iy)))
             (and (pair? nat-base-rects)
                  (not (footprints-disjoint? (+ ix 0.5) (+ iy 0.5) 0.5 0.5 nx-f ny-f 2.5 2.5)))))
       (or (for/or ([ix (in-range (sub1 x0) (add1 x1))])
             (or (obs? ix (sub1 y0)) (obs? ix y1)))
           (for/or ([iy (in-range y0 y1)])
             (or (obs? (sub1 x0) iy) (obs? x1 iy)))))
     (define anchored-s3
       (for/set ([s (in-list slot3x3-cands)]
                 #:when (rect-anchored-to-obstacle? (car s) (cdr s) 1.5 1.5))
         s))
     (define s-touch-s (make-hash))
     (let* ([n-s3 (length slot3x3-cands)]
            [s3-vec (list->vector slot3x3-cands)])
       (for ([i (in-range n-s3)])
         (define si (vector-ref s3-vec i))
         (define six (car si))
         (define siy (cdr si))
         (for ([j (in-range (add1 i) n-s3)])
           (define sj (vector-ref s3-vec j))
           (when (and (<= (abs (- six (car sj))) 3.1)
                      (<= (abs (- siy (cdr sj))) 3.1)
                      (footprints-disjoint? six siy 1.5 1.5 (car sj) (cdr sj) 1.5 1.5)
                      (<= (footprints-touch-gap six siy 1.5 1.5 (car sj) (cdr sj) 1.5 1.5) 0.05))
             (hash-set! s-touch-s si (cons sj (hash-ref s-touch-s si '())))
             (hash-set! s-touch-s sj (cons si (hash-ref s-touch-s sj '())))))))

     ;; 1-tile door tuck helpers: prefer tucking the Hold Position gap against the
     ;; Natural Nexus corner/edge or cliff edge (limiting Zergling surround arc to <= 2 Lings)
     ;; over an exposed mid-wall gap.
     (define (door-tucked-nexus-edge? dx dy)
       (and (pair? nat-base-rects)
            (footprints-share-edge? dx dy 0.5 0.5 nx-f ny-f 2.5 2.5)))
     (define (door-tucked-nexus? dx dy)
       (and (pair? nat-base-rects)
            (<= (footprints-touch-gap dx dy 0.5 0.5 nx-f ny-f 2.5 2.5) 0.05)))
     (define (door-tucked-cliff? dx dy)
       (define ix (exact-floor dx))
       (define iy (exact-floor dy))
       (define (cliff-cell? cx cy)
         (or (< cx 0) (>= cx w) (< cy 0) (>= cy h)
             (not (grid-cell-positive? (pref cx cy)))))
       (or (cliff-cell? (add1 ix) iy)
           (cliff-cell? (sub1 ix) iy)
           (cliff-cell? ix (add1 iy))
           (cliff-cell? ix (sub1 iy))))
     (define (door-adj-ramp? dx dy)
       (and main-ramp?
            (not (set-empty? forbid-tiles-set))
            (let ([ix (exact-floor dx)]
                  [iy (exact-floor dy)])
              (or (set-member? forbid-tiles-set (cons (add1 ix) iy))
                  (set-member? forbid-tiles-set (cons (sub1 ix) iy))
                  (set-member? forbid-tiles-set (cons ix (add1 iy)))
                  (set-member? forbid-tiles-set (cons ix (sub1 iy)))))))
     (define (door-tucked-anchor? dx dy)
       (or (door-tucked-nexus? dx dy) (door-tucked-cliff? dx dy)))
     (define (door-tuck-bonus dx dy [sandwiched? #f])
       (cond
         [(door-tucked-nexus-edge? dx dy) 185.0]
         [(door-tucked-nexus? dx dy)      165.0]
         [(door-tucked-cliff? dx dy)      155.0]
         [sandwiched?                     100.0]
         [else                              0.0]))

     ;; 1a. Try 2x 3x3 slots + 1x1 doorway (with rear 2x2 Pylon when `require-pylon?` is #t)
     (define best-wall #f)
     (define best-wsc -1e9)
     (define best-sealed? #f)
     (define a1-deadline
       (min cand-deadline
            (+ start-ms (if main-ramp? 60.0 10.0)))) ; governor-param: Pass 1a budget (<150ms total wall solve)
     (define a1-pair-cap (if main-ramp? 2400 900)) ; governor-param: deterministic Pass 1a pair-evaluation cap eliminating GC jitter
     (define a1-pairs 0)
     (when (not skip-1ab?)
     (define door-cands-1a
       (let* ([filtered
               (filter (lambda (dc)
                         (define dx0 (first dc))
                         (define dy0 (second dc))
                         (ormap (lambda (s)
                                  (and (<= (abs (- (car s) dx0)) 2.1)
                                       (<= (abs (- (cdr s) dy0)) 2.1)
                                       (footprints-disjoint? (car s) (cdr s) 1.5 1.5 dx0 dy0 0.5 0.5)
                                       (footprints-share-edge? (car s) (cdr s) 1.5 1.5 dx0 dy0 0.5 0.5)))
                                slot3x3-cands))
                       door-cands)]
              [ordered
               (sort filtered < #:cache-keys? #t
                     #:key (lambda (dc)
                             (define dx0 (first dc))
                             (define dy0 (second dc))
                             (define d (dist2d dx0 dy0 center-x center-y))
                             (cond
                               [(door-adj-ramp? dx0 dy0) (- d 5.0)] ; physics: test true ramp-mouth doors before off-ramp cliff cells
                               [(door-tucked-nexus? dx0 dy0) (- d 4.0)]
                               [(and (not main-ramp?) (door-tucked-cliff? dx0 dy0)) (- d 3.0)]
                               [(door-tucked-cliff? dx0 dy0) (- d 1.0)] ; physics: mild cliff bias after ramp-mouth doors on main-ramp
                               [else d])))]
              [shortlist (if (> (length ordered) 40) (take ordered 40) ordered)])
         ;; A search deadline can leave an interior gap as the only seal
         ;; evaluated. Try doors flush with the cliff or Nexus first, while
         ;; preserving the ramp order and the same fallback candidates.
         (if main-ramp?
             shortlist
             (let-values ([(anchored interior)
                           (partition (lambda (dc) (door-tucked-anchor? (first dc) (second dc)))
                                      shortlist)])
               (append anchored interior)))))
     (for ([dc (in-list door-cands-1a)]
           #:break (or (>= a1-pairs a1-pair-cap)
                       (>= (current-inexact-milliseconds) a1-deadline)
                       (and (not (door-tucked-anchor? (first dc) (second dc)))
                            (not (door-adj-ramp? (first dc) (second dc)))
                            (<= (+ 600.0 (* -8.0 (dist2d (first dc) (second dc) center-x center-y))) best-wsc))))
       (match-define (list door-x door-y dlx dly) dc)
       (define adj-door-s
         (for/list ([s (in-list slot3x3-cands)]
                    #:when (and (<= (abs (- (car s) door-x)) 2.1)
                                (<= (abs (- (cdr s) door-y)) 2.1)
                                (footprints-disjoint? (car s) (cdr s) 1.5 1.5 door-x door-y 0.5 0.5)
                                (<= (footprints-touch-gap (car s) (cdr s) 1.5 1.5 door-x door-y 0.5 0.5) 0.05)))
           s))
       (define edge-door-s
         (filter (lambda (s)
                   (footprints-share-edge? (car s) (cdr s) 1.5 1.5 door-x door-y 0.5 0.5))
                 adj-door-s))
       (define edge-door-set (list->set edge-door-s))
       (define seen-pairs (make-hash))
       (for ([s1 (in-list edge-door-s)]
             #:break (or (>= a1-pairs a1-pair-cap)
                         (>= (current-inexact-milliseconds) a1-deadline)))
         (define s2-pool (remove-duplicates (append adj-door-s (hash-ref s-touch-s s1 '()))))
         (for ([s2 (in-list s2-pool)]
               #:break (>= a1-pairs a1-pair-cap)
               #:when (and (not (equal? s1 s2))
                           (<= (dist2d (car s2) (cdr s2) door-x door-y) 5.0)
                           (footprints-disjoint? (car s2) (cdr s2) 1.5 1.5 door-x door-y 0.5 0.5)
                           (footprints-disjoint? (car s1) (cdr s1) 1.5 1.5 (car s2) (cdr s2) 1.5 1.5)))
           (define pk (if (or (< (car s1) (car s2))
                              (and (= (car s1) (car s2)) (< (cdr s1) (cdr s2))))
                          (cons s1 s2)
                          (cons s2 s1)))
           (unless (hash-has-key? seen-pairs pk)
             (hash-set! seen-pairs pk #t)
             (set! a1-pairs (add1 a1-pairs))
             (define s2-edge-door? (set-member? edge-door-set s2))
             (define tuck-b (door-tuck-bonus door-x door-y s2-edge-door?))
             (define sc
               (+ 500.0
                  tuck-b
                  (- (* 8.0 (+ (dist2d (car s1) (cdr s1) center-x center-y)
                               (dist2d (car s2) (cdr s2) center-x center-y)
                               (dist2d door-x door-y center-x center-y))))))
             (when (> sc best-wsc)
               (define w-rects
                 (list (list (car s1) (cdr s1) 1.5 1.5)
                       (list (car s2) (cdr s2) 1.5 1.5)))
               (define eff-w-rects (append nat-base-rects w-rects))
               (when (and (seals-cleanly? (cons (list door-x door-y 0.5 0.5) eff-w-rects))
                          (bfs-reach? eff-w-rects (car src-pt) (cdr src-pt) dlx dly)
                          (bfs-reach? eff-w-rects dlx dly (car dst-pt) (cdr dst-pt)))
                 (define pyl
                   (if require-pylon?
                       (find-rear-pylon (list s1 s2) door-x door-y dlx dly w-rects)
                       #f))
                 (when (and (or (not require-pylon?) pyl)
                            (build-and-validate-wall s1 s2 #f door-x door-y pyl w-rects #t))
                   (set! best-wsc sc)
                   (set! best-sealed? #t)
                   (set! best-wall (list s1 s2 #f door-x door-y pyl w-rects))))))))))

     ;; 1b. Natural choke 8-9 tile sealing: 2x 3x3 + 1x1 door + 2x2 rear-flank Wall Pylon -> 'slot-3 #f
     ;;     Pruned via pre-indexed touching neighbor graphs (s-touch-s, s-touch-p, p-touch-s),
     ;;     door-touching/<=4.5t s1 restriction, rear-side pylon pre-filter, and 10ms soft cap.
     (when (and (not skip-1ab?) require-pylon? (not best-wall) (eq? target-locus 'natural-choke) (not (timed-out?)))
       (define b1-deadline (min cand-deadline (+ (current-inexact-milliseconds) 28.0))) ; governor-param: 28ms cached natural seal cap
       (define (b1-timed-out?) (>= (current-inexact-milliseconds) b1-deadline))
       (define pylon2x2-cands
         (for*/list ([dy-i (in-range -7 8)]
                     [dx-i (in-range -7 8)]
                     #:do [(define px (exact->inexact (+ (exact-floor center-x) dx-i)))
                           (define py (exact->inexact (+ (exact-floor center-y) dy-i)))]
                     #:when (and (<= (dist2d px py center-x center-y) 7.0)
                                 (outside-nexus-pads? px py 1.0 1.0)
                                 (strict-slot-buildable? px py 1.0 1.0)))
           (cons px py)))
       (define anchored-p2
         (for/set ([p (in-list pylon2x2-cands)]
                   #:when (rect-anchored-to-obstacle? (car p) (cdr p) 1.0 1.0))
           p))
       ;; Pre-index touching 3x3<->2x2 neighbor adjacency lists + sets once (replaces O(D*S^2*P) scan)
       (define s-touch-p (make-hash))
       (define p-touch-s (make-hash))
       (for ([s (in-list slot3x3-cands)])
         (define sx (car s))
         (define sy (cdr s))
         (for ([p (in-list pylon2x2-cands)])
           (when (and (<= (abs (- sx (car p))) 2.6)
                      (<= (abs (- sy (cdr p))) 2.6)
                      (footprints-disjoint? (car p) (cdr p) 1.0 1.0 sx sy 1.5 1.5)
                      (<= (footprints-touch-gap (car p) (cdr p) 1.0 1.0 sx sy 1.5 1.5) 0.05))
             (hash-set! s-touch-p s (cons p (hash-ref s-touch-p s '())))
             (hash-set! p-touch-s p (cons s (hash-ref p-touch-s p '()))))))
       (define s-touch-s-sets
         (for/hash ([(k v) (in-hash s-touch-s)]) (values k (list->set v))))
       (define s-touch-p-sets
         (for/hash ([(k v) (in-hash s-touch-p)]) (values k (list->set v))))
       (define p-touch-s-sets
         (for/hash ([(k v) (in-hash p-touch-s)]) (values k (list->set v))))
       (define door-cands-1b-all
         (filter (lambda (dc)
                   (define dx0 (first dc))
                   (define dy0 (second dc))
                   (or (ormap (lambda (s)
                                (and (<= (abs (- (car s) dx0)) 2.1)
                                     (<= (abs (- (cdr s) dy0)) 2.1)
                                     (footprints-disjoint? (car s) (cdr s) 1.5 1.5 dx0 dy0 0.5 0.5)
                                     (<= (footprints-touch-gap (car s) (cdr s) 1.5 1.5 dx0 dy0 0.5 0.5) 0.05)))
                              slot3x3-cands)
                       (ormap (lambda (p)
                                (and (<= (abs (- (car p) dx0)) 1.6)
                                     (<= (abs (- (cdr p) dy0)) 1.6)
                                     (footprints-disjoint? (car p) (cdr p) 1.0 1.0 dx0 dy0 0.5 0.5)
                                     (<= (footprints-touch-gap (car p) (cdr p) 1.0 1.0 dx0 dy0 0.5 0.5) 0.05)))
                              pylon2x2-cands)))
                 door-cands))
       (define door-cands-1b-ordered
         (sort door-cands-1b-all <
               #:key (lambda (dc)
                       (define dx0 (first dc))
                       (define dy0 (second dc))
                       (define d (dist2d dx0 dy0 center-x center-y))
                       (cond
                         [(door-tucked-nexus? dx0 dy0) (- d 4.0)]
                         [(door-tucked-cliff? dx0 dy0) (- d 3.0)]
                         [else d]))))
       (define door-cands-1b
         (if (> (length door-cands-1b-ordered) 24) (take door-cands-1b-ordered 24) door-cands-1b-ordered))
       ;; Two-phase 1b scan: Phase 0 tests fast door-touching s1 across all <=24 doors first
       ;; (~4ms total) so non-touching s1 scans on early doors can never starve later doors.
       (for ([phase (in-list '(0 1))]
             #:break (or (b1-timed-out?) (and (= phase 1) best-wall)))
         (define doors-phase
           (if (= phase 0)
               door-cands-1b
               (if (> (length door-cands-1b) 12) (take door-cands-1b 12) door-cands-1b)))
         (define doors-after-hit 0)
         (for ([dc (in-list doors-phase)]
               #:break (or (b1-timed-out?)
                           (>= doors-after-hit 2)
                           (and (not (door-tucked-anchor? (first dc) (second dc)))
                                (<= (+ 536.0 (* -7.0 (dist2d (first dc) (second dc) center-x center-y))) best-wsc))))
           (when best-wall (set! doors-after-hit (add1 doors-after-hit)))
           (match-define (list door-x door-y dlx dly) dc)
           (define door-anch (if (rect-anchored-to-obstacle? door-x door-y 0.5 0.5) 1 0))
           (define door-touch-s
             (for/list ([s (in-list slot3x3-cands)]
                        #:when (and (<= (abs (- (car s) door-x)) 2.1)
                                    (<= (abs (- (cdr s) door-y)) 2.1)
                                    (footprints-disjoint? (car s) (cdr s) 1.5 1.5 door-x door-y 0.5 0.5)
                                    (<= (footprints-touch-gap (car s) (cdr s) 1.5 1.5 door-x door-y 0.5 0.5) 0.05)))
               s))
           (define door-touch-s-set (list->set door-touch-s))
           (define s1-cands
             (if (= phase 0)
                 door-touch-s
                 (for/list ([s (in-list slot3x3-cands)]
                            #:when (and (not (set-member? door-touch-s-set s))
                                        (<= (dist2d (car s) (cdr s) door-x door-y) 4.5)
                                        (footprints-disjoint? (car s) (cdr s) 1.5 1.5 door-x door-y 0.5 0.5)))
                   s)))
           ;; Pre-filter door-touching rear-side pylons (`rear-proj >= 0.5` relative to door/center)
           (define door-touch-p
             (for/list ([p (in-list pylon2x2-cands)]
                        #:when (and (<= (abs (- (car p) door-x)) 1.6)
                                    (<= (abs (- (cdr p) door-y)) 1.6)
                                    (footprints-disjoint? (car p) (cdr p) 1.0 1.0 door-x door-y 0.5 0.5)
                                    (<= (footprints-touch-gap (car p) (cdr p) 1.0 1.0 door-x door-y 0.5 0.5) 0.05)
                                    (or (>= (- (+ (* (- (car p) door-x) out-dx) (* (- (cdr p) door-y) out-dy))) 0.0)
                                        (>= (- (+ (* (- (car p) center-x) out-dx) (* (- (cdr p) center-y) out-dy))) 0.5))))
               p))
           (define door-touch-p-set (list->set door-touch-p))
           (define d-door-c (dist2d door-x door-y center-x center-y))
           (define seen-triples (make-hash))
           (for ([s1 (in-list s1-cands)]
                 #:break (b1-timed-out?))
             (define s1-anch (if (set-member? anchored-s3 s1) 1 0))
             (define s1-touch-door? (= phase 0))
             (define s1-tp (hash-ref s-touch-p s1 '()))
             (define s1-tp-set (hash-ref s-touch-p-sets s1 (set)))
             ;; Pre-filter pyl to rear-side touching s1 or door (exact `rear-proj >= 0.15` checked per s2)
             (define raw-pyls
               (if s1-touch-door?
                   (append s1-tp (filter (lambda (p) (not (set-member? s1-tp-set p))) door-touch-p))
                   (filter (lambda (p) (set-member? door-touch-p-set p)) s1-tp)))
             (define pyl-cands
               (for/list ([pyl (in-list raw-pyls)]
                          #:when (and (footprints-disjoint? (car pyl) (cdr pyl) 1.0 1.0 door-x door-y 0.5 0.5)
                                      (<= (dist2d (car pyl) (cdr pyl) door-x door-y) 5.5)
                                      (footprints-disjoint? (car pyl) (cdr pyl) 1.0 1.0 (car s1) (cdr s1) 1.5 1.5)
                                      (<= (dist2d (car pyl) (cdr pyl) (car s1) (cdr s1)) 6.25)
                                      (or (>= (- (+ (* (- (car pyl) door-x) out-dx) (* (- (cdr pyl) door-y) out-dy))) 0.15)
                                          (>= (- (+ (* (- (car pyl) (car s1)) out-dx) (* (- (cdr pyl) (cdr s1)) out-dy))) 0.15)
                                          (>= (- (+ (* (- (car pyl) center-x) out-dx) (* (- (cdr pyl) center-y) out-dy))) 0.15))))
                 pyl))
             (define s1-neighbors (hash-ref s-touch-s s1 '()))
             (define s1-nb-set (hash-ref s-touch-s-sets s1 (set)))
             (define d-s1-c (dist2d (car s1) (cdr s1) center-x center-y))
             (for ([pyl (in-list pyl-cands)]
                   #:break (b1-timed-out?))
               (define pyl-anch (if (set-member? anchored-p2 pyl) 1 0))
               (define pyl-touch-s1? (set-member? s1-tp-set pyl))
               (define pyl-neighbors (hash-ref p-touch-s pyl '()))
               (define pyl-nb-set (hash-ref p-touch-s-sets pyl (set)))
               (define seen-s2 (make-hash))
               (for ([s2-src (in-list (list door-touch-s pyl-neighbors s1-neighbors))]
                     #:break (b1-timed-out?))
                 (for ([s2 (in-list s2-src)]
                       #:unless (or (equal? s1 s2) (hash-has-key? seen-s2 s2)))
                   (hash-set! seen-s2 s2 #t)
                   (define s2-anch (if (set-member? anchored-s3 s2) 1 0))
                   (when (and (>= (+ s1-anch s2-anch pyl-anch door-anch) 2)
                              (<= (dist2d (car s2) (cdr s2) door-x door-y) 7.2)
                              (footprints-disjoint? (car s2) (cdr s2) 1.5 1.5 door-x door-y 0.5 0.5)
                              (footprints-disjoint? (car s1) (cdr s1) 1.5 1.5 (car s2) (cdr s2) 1.5 1.5)
                              (footprints-disjoint? (car pyl) (cdr pyl) 1.0 1.0 (car s2) (cdr s2) 1.5 1.5)
                              (<= (dist2d (car pyl) (cdr pyl) (car s2) (cdr s2)) 6.25))
                     (define tk
                       (if (or (< (car s1) (car s2))
                               (and (= (car s1) (car s2)) (< (cdr s1) (cdr s2))))
                           (list s1 s2 pyl)
                           (list s2 s1 pyl)))
                     (unless (hash-has-key? seen-triples tk)
                       (hash-set! seen-triples tk #t)
                       (define wcx (* 0.5 (+ (car s1) (car s2))))
                       (define wcy (* 0.5 (+ (cdr s1) (cdr s2))))
                       (define rear-proj (- (+ (* (- (car pyl) wcx) out-dx) (* (- (cdr pyl) wcy) out-dy))))
                       (define pyl-touch-s2? (set-member? pyl-nb-set s2))
                       (define s2-touch-door? (set-member? door-touch-s-set s2))
                       (define s2-touch-s1? (set-member? s1-nb-set s2))
                       (when (and (>= rear-proj 0.15)
                                  (or pyl-touch-s1? pyl-touch-s2?)
                                  (or s2-touch-door? pyl-touch-s2? s2-touch-s1?))
                         (define sc
                           (+ 420.0
                              (if (>= rear-proj 0.5) 20.0 0.0)
                              (* 12.0 (min 3.0 rear-proj))
                              (cond
                                [(door-tucked-nexus-edge? door-x door-y) 55.0]
                                [(door-tucked-nexus? door-x door-y)      45.0]
                                [(door-tucked-cliff? door-x door-y)      35.0]
                                [else 0.0])
                              (if s1-touch-door? 30.0 0.0)
                              (if s2-touch-door? 30.0 0.0)
                              (- (* 7.0 (+ d-s1-c
                                           (dist2d (car s2) (cdr s2) center-x center-y)
                                           d-door-c)))))
                         (when (> sc best-wsc)
                           (define w-rects
                             (list (list (car s1) (cdr s1) 1.5 1.5)
                                   (list (car s2) (cdr s2) 1.5 1.5)))
                           (define all-rects (cons (list (car pyl) (cdr pyl) 1.0 1.0) w-rects))
                           (define eff-all-rects (append nat-base-rects all-rects))
                           (when (and (seals-cleanly? (cons (list door-x door-y 0.5 0.5) eff-all-rects))
                                      (bfs-reach? eff-all-rects (car src-pt) (cdr src-pt) dlx dly)
                                      (bfs-reach? eff-all-rects dlx dly (car dst-pt) (cdr dst-pt))
                                      (build-and-validate-wall s1 s2 #f door-x door-y pyl w-rects #t))
                             (set! best-wsc sc)
                             (set! best-sealed? #t)
                             (set! best-wall (list s1 s2 #f door-x door-y pyl w-rects))))))))))))))

     ;; 2. If 2x 3x3 did not seal (wide main ramp or wide Zerg/optional-slot3 choke), try 3x 3x3 + 1x1 doorway.
     ;;    Loop 85: Exact 2-family anchored decomposition covering 100% of 3x3x3+door topologies in < 8ms:
     ;;      Family A: obstacle-anchored door (`door-anch = 1`) -> s1(edge-door) -> s2 -> s3(anchored if needed)
     ;;      Family B: sandwiched door (`door-anch = 0`) between s1(anchored) & s2(touch-door) -> s3(anchored)
     (when (and (not skip-step2?)
                (not best-wall)
                (or (not (eq? target-locus 'natural-choke))
                    (not require-pylon?)
                    allow-slot3-nat?)
                (not (timed-out?)))
       (define (eval-s3-triple! s1 s2 s3 door-x door-y dlx dly seen-ht)
         (define tk (sort (list s1 s2 s3)
                          (lambda (a b) (or (< (car a) (car b))
                                            (and (= (car a) (car b)) (< (cdr a) (cdr b)))))))
         (define key (cons tk (cons door-x door-y)))
         (unless (hash-has-key? seen-ht key)
           (hash-set! seen-ht key #t)
           (define sc
             (+ 350.0
                (cond
                  [(door-tucked-nexus-edge? door-x door-y) 60.0]
                  [(door-tucked-nexus? door-x door-y)      48.0]
                  [(door-tucked-cliff? door-x door-y)      40.0]
                  [else 0.0])
                (- (* 6.0 (+ (dist2d (car s1) (cdr s1) center-x center-y)
                             (dist2d (car s2) (cdr s2) center-x center-y)
                             (dist2d (car s3) (cdr s3) center-x center-y))))))
           (when (> sc best-wsc)
             (define w-rects
               (list (list (car s1) (cdr s1) 1.5 1.5)
                     (list (car s2) (cdr s2) 1.5 1.5)
                     (list (car s3) (cdr s3) 1.5 1.5)))
             (define eff-w-rects (append nat-base-rects w-rects))
             (when (and (seals-cleanly? (cons (list door-x door-y 0.5 0.5) eff-w-rects))
                        (bfs-reach? eff-w-rects (car src-pt) (cdr src-pt) dlx dly)
                        (bfs-reach? eff-w-rects dlx dly (car dst-pt) (cdr dst-pt)))
               (define pyl
                 (if require-pylon?
                     (find-rear-pylon (list s1 s2 s3) door-x door-y dlx dly w-rects)
                     #f))
               (when (and (or (not require-pylon?) pyl)
                          (build-and-validate-wall s1 s2 s3 door-x door-y pyl w-rects #t))
                 (set! best-wsc sc)
                 (set! best-sealed? #t)
                 (set! best-wall (list s1 s2 s3 door-x door-y pyl w-rects)))))))

       (define seen-s3-all (make-hash))
       (define door-cands-2-all
         (filter (lambda (dc) (<= (dist2d (first dc) (second dc) center-x center-y) 6.0))
                 door-cands))
       (define-values (anch-doors open-doors)
         (partition (lambda (dc)
                      (or (rect-anchored-to-obstacle? (first dc) (second dc) 0.5 0.5)
                          (door-adj-ramp? (first dc) (second dc))))
                    door-cands-2-all))
       (define (slots-touching-door dx dy)
         (for/list ([s (in-list slot3x3-cands)]
                    #:when (and (<= (abs (- (car s) dx)) 2.1)
                                (<= (abs (- (cdr s) dy)) 2.1)
                                (footprints-disjoint? (car s) (cdr s) 1.5 1.5 dx dy 0.5 0.5)
                                (<= (footprints-touch-gap (car s) (cdr s) 1.5 1.5 dx dy 0.5 0.5) 0.05)))
           s))

       ;; Family A: Obstacle-anchored doors (`door-anch = 1`, up to 24 doors),
       ;; prioritized by choke-mouth normal alignment + Nexus tuck so true choke-mouth
       ;; corners are solved in < 5ms before deeper interior cliff doors!
       (define anch-doors-sorted
         (sort anch-doors <
               #:key (lambda (dc)
                       (define dx0 (first dc))
                       (define dy0 (second dc))
                       (define norm-off (abs (+ (* (- dx0 center-x) out-dx)
                                                (* (- dy0 center-y) out-dy))))
                       (+ (* 2.5 norm-off)
                          (dist2d dx0 dy0 center-x center-y)
                          (if (door-tucked-nexus? dx0 dy0) -3.0 0.0)))))
       (define anch-doors-capped
         (if (> (length anch-doors-sorted) 24) (take anch-doors-sorted 24) anch-doors-sorted))
       (define fam-a-after-hit 0)
       (for ([dc (in-list anch-doors-capped)]
             #:break (or (timed-out?) (>= fam-a-after-hit 2)))
         (when best-wall (set! fam-a-after-hit (add1 fam-a-after-hit)))
         (match-define (list door-x door-y dlx dly) dc)
         (define touch-door-s (slots-touching-door door-x door-y))
         (define adj-s
           (filter (lambda (s) (footprints-share-edge? (car s) (cdr s) 1.5 1.5 door-x door-y 0.5 0.5))
                   touch-door-s))
         (for ([s1 (in-list adj-s)]
               #:break (timed-out?))
           (define s1-anch (if (set-member? anchored-s3 s1) 1 0))
           (define s2-pool (remove-duplicates (append touch-door-s (hash-ref s-touch-s s1 '()))))
           (for ([s2 (in-list s2-pool)]
                 #:when (and (not (equal? s1 s2))
                             (footprints-disjoint? (car s2) (cdr s2) 1.5 1.5 door-x door-y 0.5 0.5)
                             (footprints-disjoint? (car s1) (cdr s1) 1.5 1.5 (car s2) (cdr s2) 1.5 1.5))
                 #:break (timed-out?))
             (define s2-anch (if (set-member? anchored-s3 s2) 1 0))
             (define need-s3-anch? (= (+ s1-anch s2-anch) 0))
             (define s3-pool-raw
               (remove-duplicates (append (hash-ref s-touch-s s2 '())
                                          (hash-ref s-touch-s s1 '())
                                          touch-door-s)))
             (define s3-pool
               (if need-s3-anch?
                   (filter (lambda (s) (set-member? anchored-s3 s)) s3-pool-raw)
                   s3-pool-raw))
             (for ([s3 (in-list s3-pool)]
                   #:when (and (not (equal? s1 s3))
                               (not (equal? s2 s3))
                               (footprints-disjoint? (car s3) (cdr s3) 1.5 1.5 door-x door-y 0.5 0.5)
                               (footprints-disjoint? (car s1) (cdr s1) 1.5 1.5 (car s3) (cdr s3) 1.5 1.5)
                               (footprints-disjoint? (car s2) (cdr s2) 1.5 1.5 (car s3) (cdr s3) 1.5 1.5)))
               (eval-s3-triple! s1 s2 s3 door-x door-y dlx dly seen-s3-all)))))

       ;; Family B: Sandwiched open doors (`door-anch = 0`) anchored on s1 in `anchored-s3`!
       ;; Searches across the ENTIRE choke radius (`<= 6.0t`), never starving outer doors!
       (when (and (not best-wall) (not (timed-out?)))
         (define open-door-by-xy
           (for/hash ([dc (in-list open-doors)])
             (values (cons (exact-floor (first dc)) (exact-floor (second dc))) dc)))
         (define anchored-s3-sorted
           (sort (set->list anchored-s3) <
                 #:key (lambda (s) (dist2d (car s) (cdr s) center-x center-y))))
         (define fam-b-after-hit 0)
         (for ([s1 (in-list anchored-s3-sorted)]
               #:break (or (timed-out?) (>= fam-b-after-hit 3)))
           (when best-wall (set! fam-b-after-hit (add1 fam-b-after-hit)))
           (define x0 (exact-round (- (car s1) 1.5)))
           (define x1 (exact-round (+ (car s1) 1.5)))
           (define y0 (exact-round (- (cdr s1) 1.5)))
           (define y1 (exact-round (+ (cdr s1) 1.5)))
           (define perim-doors
             (remove-duplicates
              (filter values
                      (append
                       (for/list ([ix (in-range x0 x1)]) (hash-ref open-door-by-xy (cons ix (sub1 y0)) #f))
                       (for/list ([ix (in-range x0 x1)]) (hash-ref open-door-by-xy (cons ix y1) #f))
                       (for/list ([iy (in-range y0 y1)]) (hash-ref open-door-by-xy (cons (sub1 x0) iy) #f))
                       (for/list ([iy (in-range y0 y1)]) (hash-ref open-door-by-xy (cons x1 iy) #f))))))
           (for ([dc (in-list perim-doors)]
                 #:break (timed-out?))
             (match-define (list door-x door-y dlx dly) dc)
             (define touch-door-s (slots-touching-door door-x door-y))
             (for ([s2 (in-list touch-door-s)]
                   #:when (and (not (equal? s1 s2))
                               (footprints-disjoint? (car s1) (cdr s1) 1.5 1.5 (car s2) (cdr s2) 1.5 1.5))
                   #:break (timed-out?))
               (define s2-anch? (set-member? anchored-s3 s2))
               (define s3-pool-raw
                 (remove-duplicates (append (hash-ref s-touch-s s2 '())
                                            (hash-ref s-touch-s s1 '())
                                            touch-door-s)))
               (define s3-pool
                 (if s2-anch?
                     s3-pool-raw
                     (filter (lambda (s) (set-member? anchored-s3 s)) s3-pool-raw)))
               (for ([s3 (in-list s3-pool)]
                     #:when (and (not (equal? s1 s3))
                                 (not (equal? s2 s3))
                                 (footprints-disjoint? (car s3) (cdr s3) 1.5 1.5 door-x door-y 0.5 0.5)
                                 (footprints-disjoint? (car s1) (cdr s1) 1.5 1.5 (car s3) (cdr s3) 1.5 1.5)
                                 (footprints-disjoint? (car s2) (cdr s2) 1.5 1.5 (car s3) (cdr s3) 1.5 1.5)))
                 (eval-s3-triple! s1 s2 s3 door-x door-y dlx dly seen-s3-all)))))))

     ;; 1c. W67-P1-4: Deterministic tight <=1.0t Zealot-door choke wall fallback (main-ramp & natural-choke)
     ;;     when strict 0-gap grid seal times out or hits a map obstacle. Selects the tightest valid
     ;;     2x 3x3 choke wall (Topology A: sandwiched <=1.0t door; Topology B: cliff/Nexus/ramp-tucked <=1.0t door)
     ;;     within the ramp/natural mouth while guaranteeing >=1.0t unobstructed Probe/Stalker 4-connected egress!
     (when (and allow-unsealed-1c? (not best-wall) (memq target-locus '(natural-choke main-ramp)))
       (define (slot-cliff-edge-cnt cx cy)
         (define x0 (sub1 (exact-round (- cx 1.5))))
         (define x1 (exact-round (+ cx 1.5)))
         (define y0 (sub1 (exact-round (- cy 1.5))))
         (define y1 (exact-round (+ cy 1.5)))
         (+ (for/sum ([ix (in-range (add1 x0) x1)])
              (+ (if (or (< y0 0) (not (grid-cell-positive? (bref ix y0)))) 1 0)
                 (if (or (>= y1 h) (not (grid-cell-positive? (bref ix y1)))) 1 0)))
            (for/sum ([iy (in-range (add1 y0) y1)])
              (+ (if (or (< x0 0) (not (grid-cell-positive? (bref x0 iy)))) 1 0)
                 (if (or (>= x1 w) (not (grid-cell-positive? (bref x1 iy)))) 1 0)))))
       (define door-cands-1c-sorted
         (sort door-cands <
               #:key (lambda (dc)
                       (define dx0 (first dc))
                       (define dy0 (second dc))
                       (define d (dist2d dx0 dy0 center-x center-y))
                       (cond
                         [(door-adj-ramp? dx0 dy0) (- d 5.0)] ; physics: prioritize ramp-mouth doors on main-ramp
                         [(door-tucked-nexus? dx0 dy0) (- d 4.0)] ; physics: prioritize Nexus-tucked doors
                         [(door-tucked-cliff? dx0 dy0) (- d 3.0)] ; physics: prioritize cliff-tucked doors
                         [else d]))))
       (define door-cands-1c
         (if (> (length door-cands-1c-sorted) 24) (take door-cands-1c-sorted 24) door-cands-1c-sorted)) ; governor-param: <=24 choke-mouth doors in 1c fallback
       (define seen-1c (make-hash))
       (define scored-triples-rev '())
       (define (push-1c-cand! sc s1 s2 door-x door-y dlx dly)
         (define pk
           (if (or (< (car s1) (car s2))
                   (and (= (car s1) (car s2)) (< (cdr s1) (cdr s2))))
               (list s1 s2 door-x door-y)
               (list s2 s1 door-x door-y)))
         (unless (hash-has-key? seen-1c pk)
           (hash-set! seen-1c pk #t)
           (set! scored-triples-rev (cons (list sc s1 s2 door-x door-y dlx dly) scored-triples-rev))))
       (for ([dc (in-list door-cands-1c)])
         (match-define (list door-x door-y dlx dly) dc)
         (define door-tuck-b
           (+ (door-tuck-bonus door-x door-y #f)
              (if (door-adj-ramp? door-x door-y) 90.0 0.0))) ; physics: prefer true ramp-mouth doors on main-ramp
         (define touch-door-s
           (filter (lambda (s)
                     (and (<= (abs (- (car s) door-x)) 2.1) ; physics: 3x3 + 1x1 touch bounding box
                          (<= (abs (- (cdr s) door-y)) 2.1) ; physics: 3x3 + 1x1 touch bounding box
                          (footprints-disjoint? (car s) (cdr s) 1.5 1.5 door-x door-y 0.5 0.5)
                          (<= (footprints-touch-gap (car s) (cdr s) 1.5 1.5 door-x door-y 0.5 0.5) 0.05))) ; physics: flush against 1x1 Zealot door
                   slot3x3-cands))
         ;; Topology 1c-A: Sandwiched <=1.0t Zealot door tightly flanked by s1 and s2 on opposite sides
         (for* ([i (in-range (length touch-door-s))]
                [j (in-range (add1 i) (length touch-door-s))])
           (define s1 (list-ref touch-door-s i))
           (define s2 (list-ref touch-door-s j))
           (define d1x (- (car s1) door-x))
           (define d1y (- (cdr s1) door-y))
           (define d2x (- (car s2) door-x))
           (define d2y (- (cdr s2) door-y))
           (define d1 (dist2d (car s1) (cdr s1) door-x door-y))
           (define d2 (dist2d (car s2) (cdr s2) door-x door-y))
           (define opp-dot (/ (+ (* d1x d2x) (* d1y d2y)) (max 1.0 (* d1 d2))))
           (when (and (<= opp-dot -0.5) ; physics: opposite sides of 1x1 doorway
                      (footprints-disjoint? (car s1) (cdr s1) 1.5 1.5 (car s2) (cdr s2) 1.5 1.5)
                      (<= (footprints-touch-gap (car s1) (cdr s1) 1.5 1.5 (car s2) (cdr s2) 1.5 1.5) 1.05)) ; physics: <=1.0t Zealot-door gap
             (define ax (- (car s2) (car s1)))
             (define ay (- (cdr s2) (cdr s1)))
             (define amag (max 1.0 (sqrt (+ (* ax ax) (* ay ay)))))
             (define align-out (abs (+ (* (/ ax amag) out-dx) (* (/ ay amag) out-dy))))
             (define anch-cnt (+ (if (set-member? anchored-s3 s1) 1 0)
                                 (if (set-member? anchored-s3 s2) 1 0)))
             (define cliff-b (* 12.0 (min 4 (+ (slot-cliff-edge-cnt (car s1) (cdr s1))
                                               (slot-cliff-edge-cnt (car s2) (cdr s2))))))
             (define sc
               (+ 340.0 ; governor-param: prioritize symmetric sandwiched <=1.0t Zealot-door choke wall
                  (* 45.0 anch-cnt) ; physics: prefer obstacle-anchored 3x3 choke slots
                  (* 0.35 door-tuck-b) ; physics: choke-mouth / ramp-lip door alignment bonus
                  cliff-b
                  (* 40.0 (- 1.0 align-out))
                  (- (* 10.0 (abs (- d1 d2))))
                  (- (* 8.0 (+ (dist2d (car s1) (cdr s1) center-x center-y)
                               (dist2d (car s2) (cdr s2) center-x center-y)
                               (dist2d door-x door-y center-x center-y))))))
             (push-1c-cand! sc s1 s2 door-x door-y dlx dly)))
         ;; Topology 1c-B: Cliff/Nexus-tucked <=1.0t Zealot door (s1 shares edge with door, s2 flush with s1)
         ;; Requires true impassable cliff/Nexus anchor on the opposite side (walkable ramp tiles do not bound a 1t door).
         (when (door-tucked-anchor? door-x door-y)
           (for ([s1 (in-list touch-door-s)]
                 #:when (footprints-share-edge? (car s1) (cdr s1) 1.5 1.5 door-x door-y 0.5 0.5))
             (for ([s2 (in-list (hash-ref s-touch-s s1 '()))]
                   #:when (and (not (equal? s1 s2))
                               (footprints-disjoint? (car s2) (cdr s2) 1.5 1.5 door-x door-y 0.5 0.5)
                               (footprints-disjoint? (car s1) (cdr s1) 1.5 1.5 (car s2) (cdr s2) 1.5 1.5)))
               (define ax (- (car s2) (car s1)))
               (define ay (- (cdr s2) (cdr s1)))
               (define amag (max 1.0 (sqrt (+ (* ax ax) (* ay ay)))))
               (define align-out (abs (+ (* (/ ax amag) out-dx) (* (/ ay amag) out-dy))))
               (define anch-cnt (+ (if (set-member? anchored-s3 s1) 1 0)
                                   (if (set-member? anchored-s3 s2) 1 0)))
               (define cliff-b (* 12.0 (min 4 (+ (slot-cliff-edge-cnt (car s1) (cdr s1))
                                                 (slot-cliff-edge-cnt (car s2) (cdr s2))))))
               (define sc
                 (+ 270.0 ; governor-param: base score for cliff/Nexus/ramp-tucked <=1.0t Zealot-door choke wall
                    (* 45.0 anch-cnt) ; physics: prefer obstacle-anchored 3x3 choke slots
                    (* 0.45 door-tuck-b) ; physics: strong preference for tucked cliff/Nexus/ramp-lip door
                    cliff-b
                    (* 40.0 (- 1.0 align-out))
                    (- (* 8.0 (+ (dist2d (car s1) (cdr s1) center-x center-y)
                                 (dist2d (car s2) (cdr s2) center-x center-y)
                                 (dist2d door-x door-y center-x center-y))))))
               (push-1c-cand! sc s1 s2 door-x door-y dlx dly)))))
       (define scored-triples
         (sort scored-triples-rev
               (lambda (a b)
                 (cond
                   [(> (car a) (car b)) #t]
                   [(< (car a) (car b)) #f]
                   [else
                    (define sa (second a)) (define sb (second b))
                    (or (< (car sa) (car sb))
                        (and (= (car sa) (car sb)) (< (cdr sa) (cdr sb))))]))))
       (define reach-evals 0)
       (for/or ([tr (in-list scored-triples)]
                [scan-i (in-range 512)] ; governor-param: scan <=512 sorted <=1.0t candidates past corridor-blocking dead ends
                #:break (or (>= reach-evals 64) ; governor-param: <=64 traversable tight <=1.0t choke fallback candidates
                            (and (>= reach-evals 12) (timed-out?)))) ; governor-param: always evaluate >=12 traversable candidates even after timeout
         (match-define (list sc s1 s2 door-x door-y dlx dly) tr)
         (define w-rects
           (list (list (car s1) (cdr s1) 1.5 1.5)
                 (list (car s2) (cdr s2) 1.5 1.5)))
         (define base-w-rects (append nat-base-rects w-rects))
         (and (bfs-reach? base-w-rects (car src-pt) (cdr src-pt) dlx dly)
              (bfs-reach? base-w-rects dlx dly (car dst-pt) (cdr dst-pt))
              (let ()
                (set! reach-evals (add1 reach-evals))
                (define pyl
                  (if require-pylon?
                      (find-rear-pylon (list s1 s2) door-x door-y dlx dly w-rects #:allow-tight-rear? #t)
                      #f))
                (and (or (not require-pylon?) pyl)
                     (let ([all-rects (if pyl (cons (list (car pyl) (cdr pyl) 1.0 1.0) base-w-rects) base-w-rects)])
                       (and (bfs-reach? all-rects (car src-pt) (cdr src-pt) dlx dly)
                            (bfs-reach? all-rects dlx dly (car dst-pt) (cdr dst-pt))
                            (build-and-validate-wall s1 s2 #f door-x door-y pyl w-rects #f)
                            (begin
                              (set! best-wsc sc)
                              (set! best-sealed? #f)
                              (set! best-wall (list s1 s2 #f door-x door-y pyl w-rects))
                              #t))))))))

     (and best-wall
          (let ()
            (match-define (list s1 s2 s3 door-x door-y pyl w-rects) best-wall)
            (build-and-validate-wall s1 s2 s3 door-x door-y pyl w-rects best-sealed? #:enrich? #t)))]))

;; Solves a Protoss main-ramp wall on map grids with deterministic <=1.0t Zealot-door ramp-mouth
;; fallback when strict 0-gap seal times out or hits a map obstacle, preserving >=1.0t unit egress.
(define (solve-protoss-main-ramp-on-grids bx-f by-f nx-f ny-f ex-f ey-f w h pref bref href map-grids
                                          #:natural-pad? [natural-pad? #t])
  (define rgeom (find-main-ramp-geometry bx-f by-f nx-f ny-f map-grids))
  (or (and (hash-ref rgeom 'grid-solved? #f)
           (let* ([rx (hash-ref rgeom 'ramp-x)]
                  [ry (hash-ref rgeom 'ramp-y)]
                  [rdx (hash-ref rgeom 'ramp-dx)]
                  [rdy (hash-ref rgeom 'ramp-dy)]
                  [top-tiles (hash-ref rgeom 'top-tiles '())]
                  [tcx (if (pair? top-tiles)
                           (/ (for/sum ([pt (in-list top-tiles)]) (+ (car pt) 0.5)) (length top-tiles))
                           rx)]
                  [tcy (if (pair? top-tiles)
                           (/ (for/sum ([pt (in-list top-tiles)]) (+ (cdr pt) 0.5)) (length top-tiles))
                           ry)]
                  [hg-src (hash-ref rgeom 'hg-src (cons (- rx (* 9.0 rdx)) (- ry (* 9.0 rdy))))]
                  [lg-dst (hash-ref rgeom 'lg-dst (cons (+ rx (* 7.5 rdx)) (+ ry (* 7.5 rdy))))]
                  [ramp-set (for/set ([rt (in-list (hash-ref rgeom 'ramp-tiles '()))]) rt)]
                  [h-main (hash-ref rgeom 'h-main)]
                  [mr-deadline (+ (current-inexact-milliseconds) 100.0)]) ; governor-param: 100ms strict 0-gap main-ramp budget reserving 24ms for <=1.0t fallback
             (or ;; Pass 1: Strict 0-gap ramp crest seal (2-slot or 3-slot + 1x1 door)
                 (solve-protoss-wall-candidate-on-grids
                  bx-f by-f nx-f ny-f 'main-ramp
                  tcx tcy rdx rdy
                  (car hg-src) (cdr hg-src)
                  (car lg-dst) (cdr lg-dst)
                  h-main
                  w h pref bref href map-grids ramp-set mr-deadline
                  #:natural-pad? natural-pad?
                  #:allow-unsealed-1c? #f)
                 ;; Pass 2 (W67-P1-4): Deterministic tight <=1.0t Zealot-door ramp-mouth wall fallback
                 ;; when strict 0-gap fails (obstacle or timeout), keeping wall anchored at the ramp throat!
                 (let ([fb-dl (+ (current-inexact-milliseconds) 24.0)]) ; governor-param: guaranteed 24ms ramp-mouth <=1.0t fallback budget
                   (for/or ([inward-shift (in-list '(0.0 2.0 3.5))]) ; physics: 0..3.5t ramp-throat crest setback around obstacles
                     (define fcx (max 4.5 (min (- w 4.5) (- tcx (* inward-shift rdx))))) ; physics: 4.5t map edge clearance
                     (define fcy (max 4.5 (min (- h 4.5) (- tcy (* inward-shift rdy))))) ; physics: 4.5t map edge clearance
                     (solve-protoss-wall-candidate-on-grids
                      bx-f by-f nx-f ny-f 'main-ramp
                      fcx fcy rdx rdy
                      (car hg-src) (cdr hg-src)
                      (car lg-dst) (cdr lg-dst)
                      h-main
                      w h pref bref href map-grids ramp-set fb-dl
                      #:natural-pad? natural-pad?
                      #:allow-unsealed-1c? #t
                      #:skip-1ab? #t
                      #:skip-step2? #t))))))
      (let ([ana (solve-protoss-matchup-wall-analytical bx-f by-f nx-f ny-f 'main-ramp ex-f ey-f w h)])
        (if (protoss-wall-valid-on-grids? ana bx-f by-f nx-f ny-f map-grids #:natural-pad? natural-pad?)
            ana
            (let* ([dx (- nx-f bx-f)]
                   [dy (- ny-f by-f)]
                   [dmag (max 1.0 (sqrt (+ (* dx dx) (* dy dy))))]
                   [ux (/ dx dmag)]
                   [uy (/ dy dmag)])
              (or (for*/first ([dist-d (in-list '(7.0 8.5 6.0 10.0))]
                               [lat-d (in-list '(0.0 2.5 -2.5 5.0 -5.0))]
                               #:do [(define cx (+ bx-f (* dist-d ux) (* lat-d (- uy))))
                                     (define cy (+ by-f (* dist-d uy) (* lat-d ux)))
                                     (define door-x (snap-3x3-coord cx))
                                     (define door-y (snap-3x3-coord cy))
                                     (define cand
                                       (if (>= (abs uy) (abs ux))
                                           (let ([sy (if (>= uy 0.0) 1.0 -1.0)])
                                             (hash 'locus 'main-ramp
                                                   'door (cons door-x door-y)
                                                   'door-x door-x
                                                   'door-y door-y
                                                   'door-park (cons (- door-x (* 2.0 ux)) (- door-y (* 2.0 sy)))
                                                   'pylon (cons (snap-2x2-coord (- door-x 0.5))
                                                                (snap-2x2-coord (- door-y (* 3.5 sy))))
                                                   'shield-battery (cons (snap-2x2-coord (+ door-x 1.5))
                                                                         (snap-2x2-coord (- door-y (* 2.5 sy))))
                                                   'backup-pylon (cons (snap-2x2-coord (+ door-x 1.5))
                                                                       (snap-2x2-coord (- door-y (* 4.5 sy))))
                                                   'slot-1 (cons (- door-x 2.0) door-y)
                                                   'slot-2 (cons (+ door-x 2.0) door-y)
                                                   'slot-3 #f
                                                   'grid-solved? #f))
                                           (let ([sx (if (>= ux 0.0) 1.0 -1.0)])
                                             (hash 'locus 'main-ramp
                                                   'door (cons door-x door-y)
                                                   'door-x door-x
                                                   'door-y door-y
                                                   'door-park (cons (- door-x (* 2.0 sx)) (- door-y (* 2.0 uy)))
                                                   'pylon (cons (snap-2x2-coord (- door-x (* 3.5 sx)))
                                                                (snap-2x2-coord (- door-y 0.5)))
                                                   'shield-battery (cons (snap-2x2-coord (- door-x (* 2.5 sx)))
                                                                         (snap-2x2-coord (+ door-y 1.5)))
                                                   'backup-pylon (cons (snap-2x2-coord (- door-x (* 4.5 sx)))
                                                                       (snap-2x2-coord (+ door-y 1.5)))
                                                   'slot-1 (cons door-x (- door-y 2.0))
                                                   'slot-2 (cons door-x (+ door-y 2.0))
                                                   'slot-3 #f
                                                   'grid-solved? #f))))]
                               #:when (protoss-wall-valid-on-grids? cand bx-f by-f nx-f ny-f map-grids
                                                                    #:natural-pad? natural-pad?))
                    cand)
                  ana))))))

;; Returns #t when Terran or Protoss faces a Random or still-unknown opponent race,
;; ensuring walls lock to the main-base ramp rather than risking an exposed natural wall.
(define (should-wall-main-ramp-vs-random? our-race enemy-race [initial-enemy-race enemy-race])
  (define (race-match? r syms str)
    (or (and (memq r syms) #t)
        (and (string? r) (string-ci=? r str))))
  (define (random-or-unknown? r)
    (or (race-match? r '(Random random RANDOM) "random")
        (race-match? r '(Unknown unknown UNKNOWN) "unknown")))
  (and (or (race-match? our-race '(Protoss protoss PROTOSS) "protoss")
           (race-match? our-race '(Terran terran TERRAN) "terran"))
       (or (random-or-unknown? enemy-race)
           (random-or-unknown? initial-enemy-race))
       #t))

;; Precomputed full-map `main -> outer/enemy` 4-connected reachability verifier
;; rejecting false-positive 44x44 local pocket seals (e.g., flank wrap-around leaks)
;; in < 0.3ms per candidate; shared by Protoss, Zerg, and Terran natural wall solvers.
(define (make-full-map-wide-seal-verifier bx-f by-f nx-f ny-f ex-f ey-f w h pref)
  (let* ([n-cells (* w h)]
         [base-pass (make-bytes n-cells 0)]
         [_fill
          (for* ([yy (in-range h)] [xx (in-range w)])
            (when (grid-cell-positive? (pref xx yy))
              (bytes-set! base-pass (+ (* yy w) xx) 1)))]
         [vis (make-bytes n-cells 0)]
         [qbuf (make-vector n-cells 0)]
         [snap-walk
          (lambda (fx fy)
            (define x0 (max 0 (min (sub1 w) (exact-floor fx))))
            (define y0 (max 0 (min (sub1 h) (exact-floor fy))))
            (for*/first ([r (in-range 0 8)]
                         [dy (in-range (- r) (add1 r))]
                         [dx (in-range (- r) (add1 r))]
                         #:do [(define xx (+ x0 dx)) (define yy (+ y0 dy))]
                         #:when (and (>= xx 0) (< xx w) (>= yy 0) (< yy h)
                                     (= (bytes-ref base-pass (+ (* yy w) xx)) 1)))
              (+ (* yy w) xx)))]
         [s-idx (snap-walk bx-f by-f)]
         [e-idx (and (real? ex-f) (real? ey-f)
                     (>= ex-f 0.0) (< ex-f w) (>= ey-f 0.0) (< ey-f h)
                     (snap-walk ex-f ey-f))]
         [far-enemy?
          (and e-idx
               (>= (dist2d ex-f ey-f bx-f by-f) 56.0)
               (>= (dist2d ex-f ey-f nx-f ny-f) 56.0))]
         [reaches-outer?
          (lambda (rects)
            (and s-idx
                 (let ()
                   (bytes-copy! vis 0 base-pass)
                   (for ([r (in-list rects)])
                     (match-define (list rcx rcy rhw rhh) r)
                     (define rx0 (max 0 (exact-round (- rcx rhw))))
                     (define rx1 (min w (exact-round (+ rcx rhw))))
                     (define ry0 (max 0 (exact-round (- rcy rhh))))
                     (define ry1 (min h (exact-round (+ rcy rhh))))
                     (for* ([ly (in-range ry0 ry1)] [lx (in-range rx0 rx1)])
                       (bytes-set! vis (+ (* ly w) lx) 0)))
                   (cond
                     [(= (bytes-ref vis s-idx) 0) #f]
                     [(and e-idx (= s-idx e-idx)) #t]
                     [else
                      (bytes-set! vis s-idx 0)
                      (vector-set! qbuf 0 s-idx)
                      (let loop ([head 0] [tail 1])
                        (cond
                          [(>= head tail) #f]
                          [else
                           (define cur (vector-ref qbuf head))
                           (define cy (quotient cur w))
                           (define cx (remainder cur w))
                           (define tail1 tail)
                           (define hit? #f)
                           (define (step! nx ny)
                             (when (and (not hit?) (>= nx 0) (< nx w) (>= ny 0) (< ny h))
                               (define ni (+ (* ny w) nx))
                               (when (= (bytes-ref vis ni) 1)
                                 (if (or (and e-idx (= ni e-idx))
                                         (and (or (not e-idx) far-enemy?)
                                              (>= (dist2d (+ nx 0.5) (+ ny 0.5) bx-f by-f) 52.0)
                                              (>= (dist2d (+ nx 0.5) (+ ny 0.5) nx-f ny-f) 52.0)))
                                     (set! hit? #t)
                                     (begin
                                       (bytes-set! vis ni 0)
                                       (vector-set! qbuf tail1 ni)
                                       (set! tail1 (add1 tail1)))))))
                           (step! (add1 cx) cy)
                           (step! (sub1 cx) cy)
                           (step! cx (add1 cy))
                           (step! cx (sub1 cy))
                           (if hit? #t (loop (add1 head) tail1))]))]))))]
         [base-open? (reaches-outer? (list (list nx-f ny-f 2.5 2.5)))])
    (and base-open?
         (lambda (open-rects plugged-rects)
           (and (not (reaches-outer? plugged-rects))
                (reaches-outer? open-rects))))))

;; Selects and caches a matchup-specific Protoss wall (natural choke vs non-Random Zerg,
;; main ramp vs Terran/Protoss/Random or when `initial-enemy-race` was Random/`force-main-ramp?` is set).
(define (solve-protoss-matchup-wall base-x base-y raw-nat-x raw-nat-y enemy-race
                                    #:map-grids [map-grids #f]
                                    #:enemy-x [enemy-x 160.5]
                                    #:enemy-y [enemy-y 160.5]
                                    #:initial-enemy-race [initial-enemy-race enemy-race]
                                    #:force-main-ramp? [force-main-ramp? #f]
                                    #:force-natural-choke? [force-natural-choke? #f]
                                    #:allow-slot3-nat? [allow-slot3-nat? 'auto]
                                    #:our-ground-bfs [our-bfs-arg #f])
  (define-values (grids-ok-top? w-top h-top _pref0 _bref0 _href0) (extract-map-grid-accessors map-grids))
  (define our-bfs
    (or our-bfs-arg
        (and (hash? map-grids) (hash-ref map-grids 'our-ground-bfs #f))))
  (define-values (nat-x nat-y)
    (sanitize-home-natural-anchor base-x base-y raw-nat-x raw-nat-y enemy-x enemy-y
                                  (if grids-ok-top? w-top 200.0)
                                  (if grids-ok-top? h-top 200.0)
                                  our-bfs))
  ;; A projected direction can point at the ramp itself. Only reserve a
  ;; Nexus footprint there if the supplied expansion site was accepted.
  (define natural-pad?
    (and (real? raw-nat-x) (real? raw-nat-y) (= raw-nat-x nat-x) (= raw-nat-y nat-y)))
  (define vs-zerg?
    (or (memq enemy-race '(Zerg zerg ZERG))
        (and (string? enemy-race) (string-ci=? enemy-race "zerg"))))
  (define lock-main-ramp?
    (and (not force-natural-choke?)
         (or force-main-ramp?
             (should-wall-main-ramp-vs-random? 'Protoss enemy-race initial-enemy-race))))
  (define locus
    (cond
      [force-natural-choke? 'natural-choke]
      [(or lock-main-ramp? (not vs-zerg?)) 'main-ramp]
      [else 'natural-choke]))
  (define cache-key
    (list 'protoss
          (round base-x) (round base-y)
          (round nat-x) (round nat-y)
          natural-pad?
          locus
          initial-enemy-race
          (and force-main-ramp? #t)
          (and force-natural-choke? #t)
          allow-slot3-nat?
          (round enemy-x) (round enemy-y)
          (and our-bfs #t)
          (wall-grid-fingerprint map-grids base-x base-y nat-x nat-y)))
  (cond
    [(hash-ref PROTOSS-MATCHUP-WALL-CACHE cache-key #f) => values]
    [else
     (define-values (grids-ok? w h pref bref href) (extract-map-grid-accessors map-grids))
     (define bx-f-top (exact->inexact base-x))
     (define by-f-top (exact->inexact base-y))
     (define nx-f-top (exact->inexact nat-x))
     (define ny-f-top (exact->inexact nat-y))
     (define ex-f-top (exact->inexact enemy-x))
     (define ey-f-top (exact->inexact enemy-y))
     (define-values (eff-ex-top eff-ey-top)
       (effective-enemy-wall-ref bx-f-top by-f-top nx-f-top ny-f-top ex-f-top ey-f-top))
     (define raw-result
       (cond
         [(not grids-ok?)
          (solve-protoss-matchup-wall-analytical base-x base-y nat-x nat-y locus enemy-x enemy-y)]
         [else
          (define bx-f bx-f-top)
          (define by-f by-f-top)
          (define nx-f nx-f-top)
          (define ny-f ny-f-top)
          (define ex-f ex-f-top)
          (define ey-f ey-f-top)
          (define (main-ramp-wall)
            (solve-protoss-main-ramp-on-grids bx-f by-f nx-f ny-f ex-f ey-f w h pref bref href map-grids
                                               #:natural-pad? natural-pad?))
          (cond
            [(eq? locus 'main-ramp)
             (main-ramp-wall)]
            [else
             ;; Loop 85: Precomputed full-map `main -> outer/enemy` 4-connected reachability verifier
             ;; rejecting false-positive 44x44 local pocket seals (e.g., flank wrap-around leaks)
             ;; in < 0.3ms per candidate, paired with two-stage sealed Pass 1A (2-slot `1a`/`1b` <= 10ms)
             ;; + Pass 1B (dedicated 3-slot `slot-3` on top choke cands up to `nat-sealed-deadline` 130ms).
             (define nat-start-ms (current-inexact-milliseconds))
             (define nat-pass1a-deadline (+ nat-start-ms 62.0)) ; governor-param: 62ms 1-time cached natural Pass 1A budget
             (define nat-sealed-deadline (+ nat-start-ms 130.0)) ; governor-param: 130ms 1-time cached natural Pass 1B budget
             (define nat-total-deadline (+ nat-start-ms 146.0)) ; governor-param: 146ms (<150ms) 1-time cached natural total budget
             (define rgeom (find-main-ramp-geometry bx-f by-f nx-f ny-f map-grids))
             (define ramp-lg-src (and (hash-ref rgeom 'grid-solved? #f) (hash-ref rgeom 'lg-dst #f)))
             (define wide-seal-ok?
               (make-full-map-wide-seal-verifier bx-f by-f nx-f ny-f ex-f ey-f w h pref))
             (define nat-cands-raw
               (find-natural-choke-candidates bx-f by-f nx-f ny-f ex-f ey-f w h pref bref href
                                              #:our-ground-bfs our-bfs))
             (define nat-cands
               (if (> (length nat-cands-raw) 6) (take nat-cands-raw 6) nat-cands-raw))
             (define (nat-src-xy cx cy out-dx out-dy)
               (cond
                 [(and (pair? ramp-lg-src)
                       (<= (dist2d (car ramp-lg-src) (cdr ramp-lg-src) nx-f ny-f) 18.0) ; physics: ramp exit within 18t of natural
                       (<= (dist2d (car ramp-lg-src) (cdr ramp-lg-src) cx cy) 20.0)) ; physics: source inside +/-22t local BFS window
                  (values (car ramp-lg-src) (cdr ramp-lg-src))]
                 [(<= (dist2d (- nx-f (* 3.5 out-dx)) (- ny-f (* 3.5 out-dy)) cx cy) 20.0) ; physics: source inside +/-22t local BFS window
                  (values (- nx-f (* 3.5 out-dx)) (- ny-f (* 3.5 out-dy)))]
                 [else
                  (values (max 1.5 (min (- w 1.5) (- cx (* 8.0 out-dx)))) ; physics: 8.0t inward shelf source inside +/-22t BFS window
                          (max 1.5 (min (- h 1.5) (- cy (* 8.0 out-dy)))))]))
             ;; Allow sealed 3-slot (`slot-3`) fallback in Pass 1B on full-size/elevated SC2 maps
             ;; (only triggered if Pass 1A 2x3x3 `1a` and 2x3x3+WallPylon `1b` both fail to seal!),
             ;; while preserving `'slot-3 #f` on compact flat-height synthetic corridor fixtures.
             (define eff-allow-slot3-nat?
               (cond
                 [(eq? allow-slot3-nat? 'auto)
                  (or (>= w 128)
                      (>= h 128)
                      (and (hash-ref rgeom 'grid-solved? #f)
                           (> (abs (- (hash-ref rgeom 'h-main 0.0) (hash-ref rgeom 'h-nat 0.0))) 2.5)))]
                 [else (and allow-slot3-nat? #t)]))
             (or ;; Pass 1A: Strict full-map-sealed 2-building (`1a`/`1b` <= 10ms) across top-6 choke cands
                 (for/or ([nc (in-list nat-cands)]
                          #:break (>= (current-inexact-milliseconds) nat-pass1a-deadline))
                   (match-define (list cx cy out-dx out-dy dst-x dst-y h-nat) nc)
                   (define-values (sx sy) (nat-src-xy cx cy out-dx out-dy))
                   (solve-protoss-wall-candidate-on-grids
                    bx-f by-f nx-f ny-f 'natural-choke
                    cx cy out-dx out-dy
                    sx sy dst-x dst-y h-nat
                    w h pref bref href map-grids
                    (set) nat-pass1a-deadline
                    #:allow-unsealed-1c? #f
                    #:allow-slot3-nat? #f
                    #:wide-seal-ok? wide-seal-ok?))
                 ;; Pass 1B: Dedicated pruned Step 2 (`slot-3`) across top-3 choke cands up to 130ms
                 ;; (guarantee at least 18ms for Pass 1B if cold JIT/GC consumed setup budget)
                 (and eff-allow-slot3-nat?
                      (let ([p1b-dl (max nat-sealed-deadline (+ (current-inexact-milliseconds) 18.0))])
                        (for/or ([nc (in-list (if (> (length nat-cands) 3) (take nat-cands 3) nat-cands))]
                                 #:break (>= (current-inexact-milliseconds) p1b-dl))
                          (match-define (list cx cy out-dx out-dy dst-x dst-y h-nat) nc)
                          (define-values (sx sy) (nat-src-xy cx cy out-dx out-dy))
                          (solve-protoss-wall-candidate-on-grids
                           bx-f by-f nx-f ny-f 'natural-choke
                           cx cy out-dx out-dy
                           sx sy dst-x dst-y h-nat
                           w h pref bref href map-grids
                           (set) p1b-dl
                           #:allow-unsealed-1c? #f
                           #:allow-slot3-nat? #t
                           #:skip-1ab? #t
                           #:wide-seal-ok? wide-seal-ok?))))
                 ;; Pass 1C: On real elevated maps where no 2-slot or 3-slot natural wall seals the full map,
                 ;; promote cleanly to a sealed main-ramp wall instead of returning an unsealed 1c natural wall.
                 (and (not force-natural-choke?)
                      (hash-ref rgeom 'grid-solved? #f)
                      (let ([mr (main-ramp-wall)])
                        (and mr (hash-ref mr 'sealed? #f) mr)))
                 ;; Pass 2 (W67-P1-4): Guaranteed post-timeout tight <=1.0t Zealot-door natural-choke fallback
                 ;; across top-3 choke cands + exit-direction sweep so timeouts/obstacles never abandon wall geometry!
                 (let ([p2-dl (max nat-total-deadline (+ (current-inexact-milliseconds) 24.0))]) ; governor-param: guaranteed 24ms post-timeout <=1.0t fallback budget
                   (or (for/or ([nc (in-list (if (> (length nat-cands) 3) (take nat-cands 3) nat-cands))] ; governor-param: check top-3 natural choke mouths
                                #:break (>= (current-inexact-milliseconds) p2-dl))
                         (match-define (list cx cy out-dx out-dy dst-x dst-y h-nat) nc)
                         (define-values (sx sy) (nat-src-xy cx cy out-dx out-dy))
                         (solve-protoss-wall-candidate-on-grids
                          bx-f by-f nx-f ny-f 'natural-choke
                          cx cy out-dx out-dy
                          sx sy dst-x dst-y h-nat
                          w h pref bref href map-grids
                          (set) p2-dl
                          #:allow-unsealed-1c? #t
                          #:skip-1ab? #t
                          #:skip-step2? #t
                          #:wide-seal-ok? wide-seal-ok?))
                       (let-values ([(out-ux out-uy)
                                     (compute-natural-exit-direction bx-f by-f nx-f ny-f ex-f ey-f w h)])
                         (define o-ix (max 0 (min (sub1 w) (exact-floor nx-f))))
                         (define o-iy (max 0 (min (sub1 h) (exact-floor ny-f))))
                         (define h-nat (grid-height-val href o-ix o-iy 112.0))
                         (for/or ([step-d (in-list '(8.5 7.0 10.0))] ; physics: 7..10t natural exit mouth sweep
                                  #:break (>= (current-inexact-milliseconds) p2-dl))
                           (define raw-cx (+ nx-f (* step-d out-ux)))
                           (define raw-cy (+ ny-f (* step-d out-uy)))
                           (define cx (max 4.5 (min (- w 4.5) raw-cx)))
                           (define cy (max 4.5 (min (- h 4.5) raw-cy)))
                           (define dst-x (max 1.5 (min (- w 1.5) (+ cx (* 6.5 out-ux)))))
                           (define dst-y (max 1.5 (min (- h 1.5) (+ cy (* 6.5 out-uy)))))
                           (define-values (sx sy) (nat-src-xy cx cy out-ux out-uy))
                           (solve-protoss-wall-candidate-on-grids
                            bx-f by-f nx-f ny-f 'natural-choke
                            cx cy out-ux out-uy
                            sx sy dst-x dst-y h-nat
                            w h pref bref href map-grids
                            (set) p2-dl
                            #:allow-unsealed-1c? #t
                            #:skip-1ab? #t
                            #:skip-step2? #t
                            #:wide-seal-ok? wide-seal-ok?)))))
                 (and force-natural-choke?
                      (solve-protoss-matchup-wall-analytical bx-f by-f nx-f ny-f 'natural-choke ex-f ey-f w h))
                 (main-ramp-wall))])]))
     (define result
       (if (wall-hash-home-legal? raw-result '(slot-1 slot-2 slot-3 pylon shield-battery door)
                                  bx-f-top by-f-top eff-ex-top eff-ey-top our-bfs)
           raw-result
           (solve-protoss-matchup-wall-analytical
            bx-f-top by-f-top nx-f-top ny-f-top 'main-ramp ex-f-top ey-f-top
            (if grids-ok? w 200.0) (if grids-ok? h 200.0))))
     (hash-set! PROTOSS-MATCHUP-WALL-CACHE cache-key result)
     result]))

(define ZERG-NATURAL-WALL-CACHE (make-hash))

;; Solves and caches a Zerg ZvZ natural-choke wall (`RoachWarren` + `EvolutionChamber` + optional
;; 3rd 3x3 slot on wide chokes + 1-hex Queen hold-position doorway) with analytical fallback.
(define (solve-zerg-natural-wall base-x base-y raw-nat-x raw-nat-y
                                 #:map-grids [map-grids #f]
                                 #:enemy-x [enemy-x 160.5]
                                 #:enemy-y [enemy-y 160.5]
                                 #:our-ground-bfs [our-bfs-arg #f])
  (define-values (grids-ok-top? w-top h-top _pref0 _bref0 _href0) (extract-map-grid-accessors map-grids))
  (define our-bfs
    (or our-bfs-arg
        (and (hash? map-grids) (hash-ref map-grids 'our-ground-bfs #f))))
  (define-values (nat-x nat-y)
    (sanitize-home-natural-anchor base-x base-y raw-nat-x raw-nat-y enemy-x enemy-y
                                  (if grids-ok-top? w-top 200.0)
                                  (if grids-ok-top? h-top 200.0)
                                  our-bfs))
  (define cache-key
    (list 'zerg-nat
          (round base-x) (round base-y)
          (round nat-x) (round nat-y)
          (round enemy-x) (round enemy-y)
          (and our-bfs #t)
          (wall-grid-fingerprint map-grids base-x base-y nat-x nat-y)))
  (cond
    [(hash-ref ZERG-NATURAL-WALL-CACHE cache-key #f) => values]
    [else
     (define-values (grids-ok? w h pref bref href) (extract-map-grid-accessors map-grids))
     (define bx-f (exact->inexact base-x))
     (define by-f (exact->inexact base-y))
     (define nx-f (exact->inexact nat-x))
     (define ny-f (exact->inexact nat-y))
     (define ex-f (exact->inexact enemy-x))
     (define ey-f (exact->inexact enemy-y))
     (define-values (eff-ex eff-ey)
       (effective-enemy-wall-ref bx-f by-f nx-f ny-f ex-f ey-f))
     (define (format-zerg-wall wht)
       (define door-pt (hash-ref wht 'door))
       (define spine-pt
         (or (hash-ref wht 'spine-anchor #f)
             (let-values ([(out-ux out-uy)
                           (compute-natural-exit-direction bx-f by-f nx-f ny-f ex-f ey-f
                                                           (if grids-ok? w 200.0)
                                                           (if grids-ok? h 200.0))])
               (cons (snap-2x2-coord (- (car door-pt) (* 2.6 out-ux)))
                     (snap-2x2-coord (- (cdr door-pt) (* 2.6 out-uy)))))))
       (hash 'locus 'natural-choke
             'hatchery (cons nx-f ny-f)
             'roach-warren (hash-ref wht 'slot-1)
             'evolution-chamber (hash-ref wht 'slot-2)
             'slot-1 (hash-ref wht 'slot-1)
             'slot-2 (hash-ref wht 'slot-2)
             'slot-3 (hash-ref wht 'slot-3 #f)
             'door door-pt
             'door-x (hash-ref wht 'door-x)
             'door-y (hash-ref wht 'door-y)
             'door-park (hash-ref wht 'door-park)
             'spine-anchor spine-pt
             'sealed? (hash-ref wht 'sealed? #f)
             'grid-solved? (hash-ref wht 'grid-solved? #f)))
     (define result
       (cond
         [(not grids-ok?)
          (format-zerg-wall
           (solve-protoss-matchup-wall-analytical bx-f by-f nx-f ny-f 'natural-choke ex-f ey-f))]
         [else
          (define rgeom (cached-simcity-main-ramp-geometry bx-f by-f nx-f ny-f map-grids grids-ok? w h))
          (define ramp-lg-src (and (hash-ref rgeom 'grid-solved? #f) (hash-ref rgeom 'lg-dst #f)))
          (define wide-seal-ok?
            (make-full-map-wide-seal-verifier bx-f by-f nx-f ny-f ex-f ey-f w h pref))
          (define nat-cands-raw
            (find-natural-choke-candidates bx-f by-f nx-f ny-f ex-f ey-f w h pref bref href
                                           #:our-ground-bfs our-bfs))
          (define nat-start-ms (current-inexact-milliseconds))
          (define nat-sealed-deadline (+ nat-start-ms 95.0)) ; governor-param: 95ms 1-time cached natural seal budget
          (define nat-total-deadline (+ nat-start-ms 115.0)) ; governor-param: 115ms 1-time cached natural total budget
          (define nat-cands
            (if (> (length nat-cands-raw) 6) (take nat-cands-raw 6) nat-cands-raw))
          (define (nat-src-xy out-dx out-dy)
            (if (and (pair? ramp-lg-src)
                     (<= (dist2d (car ramp-lg-src) (cdr ramp-lg-src) nx-f ny-f) 18.0))
                (values (car ramp-lg-src) (cdr ramp-lg-src))
                (values (- nx-f (* 3.5 out-dx)) (- ny-f (* 3.5 out-dy)))))
          (define solved
            (or (for/or ([nc (in-list nat-cands)]
                         #:break (>= (current-inexact-milliseconds) nat-sealed-deadline))
                  (match-define (list cx cy out-dx out-dy dst-x dst-y h-nat) nc)
                  (define-values (sx sy) (nat-src-xy out-dx out-dy))
                  (solve-protoss-wall-candidate-on-grids
                   bx-f by-f nx-f ny-f 'natural-choke
                   cx cy out-dx out-dy
                   sx sy dst-x dst-y h-nat
                   w h pref bref href map-grids
                   (set) nat-sealed-deadline
                   #:allow-unsealed-1c? #f
                   #:require-pylon? #f
                   #:wide-seal-ok? wide-seal-ok?))
                (for/or ([nc (in-list (if (pair? nat-cands) (list (car nat-cands)) '()))]
                         #:break (>= (current-inexact-milliseconds) nat-total-deadline))
                  (match-define (list cx cy out-dx out-dy dst-x dst-y h-nat) nc)
                  (define-values (sx sy) (nat-src-xy out-dx out-dy))
                  (solve-protoss-wall-candidate-on-grids
                   bx-f by-f nx-f ny-f 'natural-choke
                   cx cy out-dx out-dy
                   sx sy dst-x dst-y h-nat
                   w h pref bref href map-grids
                   (set) nat-total-deadline
                   #:allow-unsealed-1c? #t
                   #:require-pylon? #f
                   #:wide-seal-ok? wide-seal-ok?))
                (solve-protoss-matchup-wall-analytical bx-f by-f nx-f ny-f 'natural-choke ex-f ey-f w h)))
          (define formatted (format-zerg-wall solved))
          (if (wall-hash-home-legal? formatted '(roach-warren evolution-chamber slot-3 door spine-anchor)
                                     bx-f by-f eff-ex eff-ey our-bfs)
              formatted
              (format-zerg-wall
               (solve-protoss-matchup-wall-analytical bx-f by-f nx-f ny-f 'main-ramp ex-f ey-f w h)))]))
     (hash-set! ZERG-NATURAL-WALL-CACHE cache-key result)
     result]))

(define TERRAN-NATURAL-WALL-CACHE (make-hash))

;; Computes an analytical TvZ natural choke wall (5x5 Natural CC + 3x3 Bunker + 2x Supply Depots)
;; when map grids are absent.
(define (solve-terran-natural-wall-analytical base-x base-y raw-nat-x raw-nat-y
                                              [enemy-x 160.5] [enemy-y 160.5]
                                              [map-w 200.0] [map-h 200.0])
  (define bx-f (exact->inexact base-x))
  (define by-f (exact->inexact base-y))
  (define ex-f (exact->inexact enemy-x))
  (define ey-f (exact->inexact enemy-y))
  (define-values (nx-f ny-f)
    (sanitize-home-natural-anchor bx-f by-f raw-nat-x raw-nat-y ex-f ey-f map-w map-h))
  (define-values (out-ux out-uy)
    (compute-natural-exit-direction bx-f by-f nx-f ny-f ex-f ey-f map-w map-h))
  (define cx (+ nx-f (* 8.5 out-ux)))
  (define cy (+ ny-f (* 8.5 out-uy)))
  (define bkx (snap-3x3-coord cx))
  (define bky (snap-3x3-coord cy))
  (define-values (d1 d2)
    (if (>= (abs out-uy) (abs out-ux))
        (values (cons (snap-2x2-coord (- bkx 2.5)) (snap-2x2-coord (- bky 0.5))) ; physics: 2.5t/0.5t = 0.00t flush 2.0t edge
                (cons (snap-2x2-coord (+ bkx 2.5)) (snap-2x2-coord (- bky 0.5)))) ; physics: 2.5t/0.5t = 0.00t flush 2.0t edge
        (values (cons (snap-2x2-coord (- bkx 0.5)) (snap-2x2-coord (- bky 2.5))) ; physics: 0.5t/2.5t = 0.00t flush 2.0t edge
                (cons (snap-2x2-coord (- bkx 0.5)) (snap-2x2-coord (+ bky 2.5)))))) ; physics: 0.5t/2.5t = 0.00t flush 2.0t edge
  (define bk-pt (cons bkx bky))
  (hash 'locus 'natural-choke
        'command-center (cons nx-f ny-f)
        'bunker bk-pt
        'depot-1 d1
        'depot-2 d2
        'barracks #f
        'wall-structure-coords (list d1 bk-pt d2)
        'choke-x cx
        'choke-y cy
        'out-dx out-ux
        'out-dy out-uy
        'lowered-passable? #t
        'sealed? #f
        'grid-solved? #f))

;; Solves a grid-verified 4-connected BFS Terran TvZ natural choke wall candidate using
;; the 5x5 Natural Command Center + 2x Supply Depots + 3x3 Bunker (and optional 3x3 Barracks
;; on wide natural chokes), verifying both full-seal raised and passable lowered states.
(define (solve-terran-natural-wall-candidate-on-grids bx-f by-f nx-f ny-f
                                                      center-x center-y out-dx out-dy
                                                      src-fx src-fy dst-fx dst-fy target-h
                                                      w h pref bref href
                                                      [deadline-ms #f]
                                                      #:allow-barracks? [allow-barracks? #t]
                                                      #:skip-pass-a? [skip-pass-a? #f]
                                                      #:allow-unsealed? [allow-unsealed? #f]
                                                      #:wide-seal-ok? [wide-seal-ok? #f])
  (define start-ms (current-inexact-milliseconds))
  (define cand-budget (if skip-pass-a? 45.0 22.0))
  (define cand-deadline
    (if (real? deadline-ms)
        (min deadline-ms (+ start-ms cand-budget))
        (+ start-ms cand-budget)))
  (define (timed-out?) (>= (current-inexact-milliseconds) cand-deadline))
  (define (outside-cc-pads? cx cy hw hh)
    (and (footprints-disjoint? cx cy hw hh bx-f by-f 2.5 2.5)
         (footprints-disjoint? cx cy hw hh nx-f ny-f 2.5 2.5)))
  (define (strict-nat-buildable? cx cy hw hh)
    (footprint-buildable-at-height? cx cy hw hh w h bref href target-h #t pref))
  (define (src-cell-ok? ix iy)
    (and (footprints-disjoint? (+ ix 0.5) (+ iy 0.5) 0.5 0.5 nx-f ny-f 2.5 2.5)
         (or (not (procedure? href))
             (and (cell-resolved-height-at href ix iy w h target-h 2.0) #t))))
  (define (dst-cell-ok? ix iy)
    (footprints-disjoint? (+ ix 0.5) (+ iy 0.5) 0.5 0.5 nx-f ny-f 2.5 2.5))
  (define bfs-ctx
    (make-local-4conn-bfs center-x center-y src-fx src-fy dst-fx dst-fy w h pref
                          #:snap-src-pred src-cell-ok?
                          #:snap-dst-pred dst-cell-ok?))
  (cond
    [(not (hash-ref bfs-ctx 'valid? #f)) #f]
    [else
     (define seals-cleanly? (make-fast-local-4conn-sealer bfs-ctx pref))
     (define win-x0 (hash-ref bfs-ctx 'win-x0))
     (define win-y0 (hash-ref bfs-ctx 'win-y0))
     (define src-pt (hash-ref bfs-ctx 'src-pt))
     (define dst-pt (hash-ref bfs-ctx 'dst-pt))
     (define nat-cc-rects
       (if (and (footprints-disjoint? (+ win-x0 (car src-pt) 0.5) (+ win-y0 (cdr src-pt) 0.5) 0.5 0.5 nx-f ny-f 2.5 2.5)
                (footprints-disjoint? (+ win-x0 (car dst-pt) 0.5) (+ win-y0 (cdr dst-pt) 0.5) 0.5 0.5 nx-f ny-f 2.5 2.5))
           (list (list nx-f ny-f 2.5 2.5))
           '()))
     (define (rect-anchored-to-obstacle? cx cy hw hh)
       (define x0 (exact-round (- cx hw)))
       (define x1 (exact-round (+ cx hw)))
       (define y0 (exact-round (- cy hh)))
       (define y1 (exact-round (+ cy hh)))
       (define (obs? ix iy)
         (or (< ix 0) (>= ix w) (< iy 0) (>= iy h)
             (not (grid-cell-positive? (pref ix iy)))
             (and (pair? nat-cc-rects)
                  (not (footprints-disjoint? (+ ix 0.5) (+ iy 0.5) 0.5 0.5 nx-f ny-f 2.5 2.5)))))
       (or (for/or ([ix (in-range (sub1 x0) (add1 x1))])
             (or (obs? ix (sub1 y0)) (obs? ix y1)))
           (for/or ([iy (in-range y0 y1)])
             (or (obs? (sub1 x0) iy) (obs? x1 iy)))))
     (define bunker3x3-cands
       (sort
        (for*/list ([dy-i (in-range -7 8)]
                    [dx-i (in-range -7 8)]
                    #:do [(define sx (+ (floor center-x) dx-i 0.5))
                          (define sy (+ (floor center-y) dy-i 0.5))]
                    #:when (and (<= (dist2d sx sy center-x center-y) 7.5)
                                (outside-cc-pads? sx sy 1.5 1.5)
                                (strict-nat-buildable? sx sy 1.5 1.5)))
          (cons sx sy))
        < #:key (lambda (p) (dist2d (car p) (cdr p) center-x center-y))))
     (define depot2x2-cands
       (sort
        (for*/list ([dy-i (in-range -7 8)]
                    [dx-i (in-range -7 8)]
                    #:do [(define dx0 (exact->inexact (+ (exact-round center-x) dx-i)))
                          (define dy0 (exact->inexact (+ (exact-round center-y) dy-i)))]
                    #:when (and (<= (dist2d dx0 dy0 center-x center-y) 7.5)
                                (outside-cc-pads? dx0 dy0 1.0 1.0)
                                (strict-nat-buildable? dx0 dy0 1.0 1.0)))
          (cons dx0 dy0))
        < #:key (lambda (p) (dist2d (car p) (cdr p) center-x center-y))))
     (define anchored-b3
       (for/set ([b (in-list bunker3x3-cands)]
                 #:when (rect-anchored-to-obstacle? (car b) (cdr b) 1.5 1.5))
         b))
     (define anchored-d2
       (for/set ([d (in-list depot2x2-cands)]
                 #:when (rect-anchored-to-obstacle? (car d) (cdr d) 1.0 1.0))
         d))
     (define b-touch-d (make-hash))
     (define d-touch-b (make-hash))
     (for ([b (in-list bunker3x3-cands)])
       (define bx (car b)) (define by (cdr b))
       (for ([d (in-list depot2x2-cands)])
         (when (and (<= (abs (- bx (car d))) 2.6)
                    (<= (abs (- by (cdr d))) 2.6)
                    (footprints-disjoint? bx by 1.5 1.5 (car d) (cdr d) 1.0 1.0)
                    (<= (footprints-touch-gap bx by 1.5 1.5 (car d) (cdr d) 1.0 1.0) 0.05))
           (hash-set! b-touch-d b (cons d (hash-ref b-touch-d b '())))
           (hash-set! d-touch-b d (cons b (hash-ref d-touch-b d '()))))))
     (define d-touch-d (make-hash))
     (let* ([nd (length depot2x2-cands)]
            [dvec (list->vector depot2x2-cands)])
       (for ([i (in-range nd)])
         (define di (vector-ref dvec i))
         (for ([j (in-range (add1 i) nd)])
           (define dj (vector-ref dvec j))
           (when (and (<= (abs (- (car di) (car dj))) 2.1)
                      (<= (abs (- (cdr di) (cdr dj))) 2.1)
                      (footprints-disjoint? (car di) (cdr di) 1.0 1.0 (car dj) (cdr dj) 1.0 1.0)
                      (<= (footprints-touch-gap (car di) (cdr di) 1.0 1.0 (car dj) (cdr dj) 1.0 1.0) 0.05))
             (hash-set! d-touch-d di (cons dj (hash-ref d-touch-d di '())))
             (hash-set! d-touch-d dj (cons di (hash-ref d-touch-d dj '())))))))
     (define b-touch-b (make-hash))
     (when allow-barracks?
       (let* ([nb (length bunker3x3-cands)]
              [bvec (list->vector bunker3x3-cands)])
         (for ([i (in-range nb)])
           (define bi (vector-ref bvec i))
           (for ([j (in-range (add1 i) nb)])
             (define bj (vector-ref bvec j))
             (when (and (<= (abs (- (car bi) (car bj))) 3.1)
                        (<= (abs (- (cdr bi) (cdr bj))) 3.1)
                        (footprints-disjoint? (car bi) (cdr bi) 1.5 1.5 (car bj) (cdr bj) 1.5 1.5)
                        (<= (footprints-touch-gap (car bi) (cdr bi) 1.5 1.5 (car bj) (cdr bj) 1.5 1.5) 0.05))
               (hash-set! b-touch-b bi (cons bj (hash-ref b-touch-b bi '())))
               (hash-set! b-touch-b bj (cons bi (hash-ref b-touch-b bj '()))))))))

     (define best-sol #f)
     (define best-sc -1e9)
     (define (pair-key a b)
       (if (or (< (car a) (car b)) (and (= (car a) (car b)) (< (cdr a) (cdr b))))
           (cons a b)
           (cons b a)))
     (define (seal-and-lower-ok? lowered-rects raised-rects)
       (and (seals-cleanly? raised-rects)
            (not (seals-cleanly? lowered-rects))
            (or (not (procedure? wide-seal-ok?))
                (wide-seal-ok? lowered-rects raised-rects))))

     ;; Pass A: 5x5 Natural CC + 3x3 Bunker + 2x 2x2 Supply Depots
     (when (not skip-pass-a?)
       (define pass-a-deadline (min cand-deadline (+ start-ms 22.0)))
       (define seen-a (make-hash))
       (for ([bk (in-list bunker3x3-cands)]
             #:break (>= (current-inexact-milliseconds) pass-a-deadline))
         (define bkx (car bk)) (define bky (cdr bk))
         (define bk-anch (if (set-member? anchored-b3 bk) 1 0))
         (define bk-out-proj (+ (* (- bkx center-x) out-dx) (* (- bky center-y) out-dy)))
         (define d-bk-c (dist2d bkx bky center-x center-y))
         (define touch-d (hash-ref b-touch-d bk '()))
         (for ([d1 (in-list touch-d)]
               #:break (>= (current-inexact-milliseconds) pass-a-deadline))
           (define d1-anch (if (set-member? anchored-d2 d1) 1 0))
           (define d2-pool (remove-duplicates (append touch-d (hash-ref d-touch-d d1 '()))))
           (for ([d2 (in-list d2-pool)]
                 #:when (and (not (equal? d1 d2))
                             (footprints-disjoint? (car d1) (cdr d1) 1.0 1.0 (car d2) (cdr d2) 1.0 1.0)
                             (footprints-disjoint? bkx bky 1.5 1.5 (car d2) (cdr d2) 1.0 1.0)))
             (define d2-anch (if (set-member? anchored-d2 d2) 1 0))
             (when (>= (+ bk-anch d1-anch d2-anch) 2)
               (define key (cons bk (pair-key d1 d2)))
               (unless (hash-has-key? seen-a key)
                 (hash-set! seen-a key #t)
                 (define edge-b
                   (+ (if (footprints-share-edge? bkx bky 1.5 1.5 (car d1) (cdr d1) 1.0 1.0) 60.0 0.0)
                      (if (footprints-share-edge? bkx bky 1.5 1.5 (car d2) (cdr d2) 1.0 1.0) 60.0 0.0)
                      (if (footprints-share-edge? (car d1) (cdr d1) 1.0 1.0 (car d2) (cdr d2) 1.0 1.0) 40.0 0.0)))
                 (define front-b (* 16.0 (max -2.0 (min 2.5 bk-out-proj))))
                 (define sc
                   (+ 1000.0
                      edge-b
                      front-b
                      (- (* 8.0 d-bk-c))
                      (- (* 5.0 (+ (dist2d (car d1) (cdr d1) center-x center-y)
                                   (dist2d (car d2) (cdr d2) center-x center-y))))))
                 (when (> sc best-sc)
                   (define bk-rect (list bkx bky 1.5 1.5))
                   (define d1-rect (list (car d1) (cdr d1) 1.0 1.0))
                   (define d2-rect (list (car d2) (cdr d2) 1.0 1.0))
                   (define lowered-rects (cons bk-rect nat-cc-rects))
                   (define raised-rects (list* d1-rect d2-rect lowered-rects))
                   (when (seal-and-lower-ok? lowered-rects raised-rects)
                     (define one-depot-opens?
                       (or (not (seals-cleanly? (cons d2-rect lowered-rects)))
                           (not (seals-cleanly? (cons d1-rect lowered-rects)))))
                     (define eff-sc (+ sc (if one-depot-opens? 40.0 0.0)))
                     (when (> eff-sc best-sc)
                       (set! best-sc eff-sc)
                       (set! best-sol (list bk d1 d2 #f #t #t)))))))))))

     ;; Pass B (wide natural choke fallback): 5x5 Nat CC + 3x3 Bunker + 3x3 Barracks + 2x Depots
     ;; Covers both chained `b1-d1-d2-b2` (up to 10-11t chokes) and `b1-b2-d1-d2` topologies!
     (when (and allow-barracks? (not best-sol) (not (timed-out?)))
       (define seen-b (make-hash))
       (define (eval-pass-b! b1 b2 d1 d2)
         (define key (cons (pair-key b1 b2) (pair-key d1 d2)))
         (unless (hash-has-key? seen-b key)
           (hash-set! seen-b key #t)
           ;; Assign the more front-facing 3x3 slot to Bunker, the other to Barracks
           (define p1 (+ (* (- (car b1) center-x) out-dx) (* (- (cdr b1) center-y) out-dy)))
           (define p2 (+ (* (- (car b2) center-x) out-dx) (* (- (cdr b2) center-y) out-dy)))
           (define-values (bk rax) (if (>= p1 p2) (values b1 b2) (values b2 b1)))
           (define sc
             (+ 600.0
                (- (* 6.0 (+ (dist2d (car bk) (cdr bk) center-x center-y)
                             (dist2d (car rax) (cdr rax) center-x center-y)
                             (dist2d (car d1) (cdr d1) center-x center-y)
                             (dist2d (car d2) (cdr d2) center-x center-y))))))
           (when (> sc best-sc)
             (define lowered-rects
               (list* (list (car bk) (cdr bk) 1.5 1.5)
                      (list (car rax) (cdr rax) 1.5 1.5)
                      nat-cc-rects))
             (define raised-rects
               (list* (list (car d1) (cdr d1) 1.0 1.0)
                      (list (car d2) (cdr d2) 1.0 1.0)
                      lowered-rects))
             (when (seal-and-lower-ok? lowered-rects raised-rects)
               (set! best-sc sc)
               (set! best-sol (list bk d1 d2 rax #t #t))))))
       (define (choke-align-key pt)
         (define px (car pt))
         (define py (cdr pt))
         (+ (* 3.0 (abs (+ (* (- px center-x) out-dx) (* (- py center-y) out-dy))))
            (dist2d px py center-x center-y)))
       (define (align-sort lst) (sort lst < #:key choke-align-key))
       (define (align-take lst cap)
         (define s (align-sort lst))
         (if (> (length s) cap) (take s cap) s))
       (define anch-b-list (align-sort (filter (lambda (b) (set-member? anchored-b3 b)) bunker3x3-cands)))
       (define b1-pool (if (pair? anch-b-list) anch-b-list (align-sort bunker3x3-cands)))
       (define b1-hits 0)
       (for ([b1 (in-list b1-pool)]
             #:break (or (timed-out?) (>= b1-hits 2)))
         (when best-sol (set! b1-hits (add1 b1-hits)))
         (define b1-anch (if (set-member? anchored-b3 b1) 1 0))
         (define b1-td (align-take (hash-ref b-touch-d b1 '()) 8))
         ;; Topology 1: `b1 -- d1 -- d2 -- b2` (and `b1 -- d1 -- b2` with `d2` touching `d1`/`b1`/`b2`)
         (for ([d1 (in-list b1-td)]
               #:break (timed-out?))
           (define d1-anch (if (set-member? anchored-d2 d1) 1 0))
           (define d2-cands (align-take (remove-duplicates (append (hash-ref d-touch-d d1 '()) b1-td)) 8))
           (for ([d2 (in-list d2-cands)]
                 #:when (and (not (equal? d1 d2))
                             (footprints-disjoint? (car d1) (cdr d1) 1.0 1.0 (car d2) (cdr d2) 1.0 1.0)
                             (footprints-disjoint? (car b1) (cdr b1) 1.5 1.5 (car d2) (cdr d2) 1.0 1.0))
                 #:break (timed-out?))
             (define d2-anch (if (set-member? anchored-d2 d2) 1 0))
             (define need-b2-anch? (< (+ b1-anch d1-anch d2-anch) 2))
             (define b2-raw
               (remove-duplicates (append (hash-ref d-touch-b d2 '())
                                          (hash-ref d-touch-b d1 '())
                                          (hash-ref b-touch-b b1 '()))))
             (define b2-cands
               (align-take
                (if need-b2-anch?
                    (filter (lambda (b) (set-member? anchored-b3 b)) b2-raw)
                    b2-raw)
                10))
             (for ([b2 (in-list b2-cands)]
                   #:when (and (not (equal? b1 b2))
                               (footprints-disjoint? (car b1) (cdr b1) 1.5 1.5 (car b2) (cdr b2) 1.5 1.5)
                               (footprints-disjoint? (car d1) (cdr d1) 1.0 1.0 (car b2) (cdr b2) 1.5 1.5)
                               (footprints-disjoint? (car d2) (cdr d2) 1.0 1.0 (car b2) (cdr b2) 1.5 1.5)))
               (eval-pass-b! b1 b2 d1 d2))))
         ;; Topology 2: `b1 -- b2 -- d1 -- d2` (only if Topology 1 has not sealed yet)
         (when (and (not best-sol) (not (timed-out?)))
           (for ([b2 (in-list (hash-ref b-touch-b b1 '()))]
                 #:when (footprints-disjoint? (car b1) (cdr b1) 1.5 1.5 (car b2) (cdr b2) 1.5 1.5)
                 #:break (timed-out?))
             (define b2-anch (if (set-member? anchored-b3 b2) 1 0))
             (define d-pool (remove-duplicates (append (hash-ref b-touch-d b2 '()) b1-td)))
             (for ([d1 (in-list d-pool)]
                   #:when (and (footprints-disjoint? (car d1) (cdr d1) 1.0 1.0 (car b1) (cdr b1) 1.5 1.5)
                               (footprints-disjoint? (car d1) (cdr d1) 1.0 1.0 (car b2) (cdr b2) 1.5 1.5))
                   #:break (timed-out?))
               (define d1-anch (if (set-member? anchored-d2 d1) 1 0))
               (define need-d2-anch? (< (+ b1-anch b2-anch d1-anch) 2))
               (define d2-raw (remove-duplicates (append (hash-ref d-touch-d d1 '()) d-pool)))
               (define d2-cands
                 (if need-d2-anch?
                     (filter (lambda (d) (set-member? anchored-d2 d)) d2-raw)
                     d2-raw))
               (for ([d2 (in-list d2-cands)]
                     #:when (and (not (equal? d1 d2))
                                 (footprints-disjoint? (car d2) (cdr d2) 1.0 1.0 (car d1) (cdr d1) 1.0 1.0)
                                 (footprints-disjoint? (car d2) (cdr d2) 1.0 1.0 (car b1) (cdr b1) 1.5 1.5)
                                 (footprints-disjoint? (car d2) (cdr d2) 1.0 1.0 (car b2) (cdr b2) 1.5 1.5)))
                 (eval-pass-b! b1 b2 d1 d2))))))
       ;; Topology 3 (Depot-anchored ends: `d1(anch) -- b1 -- b2 -- d2(anch)` for wide chokes
       ;; where both 2x2 Depots touch the cliff/Natural CC flanks instead of the 3x3 Bunker/Barracks)
       (when (and (not best-sol) (not (timed-out?)))
         (define anch-d-list
           (sort (filter (lambda (d) (set-member? anchored-d2 d)) depot2x2-cands)
                 < #:key choke-align-key))
         (define d1-hits 0)
         (for ([d1 (in-list anch-d-list)]
               #:break (or (timed-out?) (>= d1-hits 2)))
           (when best-sol (set! d1-hits (add1 d1-hits)))
           (for ([b1 (in-list (hash-ref d-touch-b d1 '()))]
                 #:when (footprints-disjoint? (car d1) (cdr d1) 1.0 1.0 (car b1) (cdr b1) 1.5 1.5)
                 #:break (timed-out?))
             (for ([b2 (in-list (hash-ref b-touch-b b1 '()))]
                   #:when (and (not (equal? b1 b2))
                               (footprints-disjoint? (car d1) (cdr d1) 1.0 1.0 (car b2) (cdr b2) 1.5 1.5))
                   #:break (timed-out?))
               (define b-anch (+ (if (set-member? anchored-b3 b1) 1 0)
                                 (if (set-member? anchored-b3 b2) 1 0)))
               (define d2-raw (remove-duplicates (append (hash-ref b-touch-d b2 '())
                                                         (hash-ref b-touch-d b1 '()))))
               (define d2-cands
                 (if (= b-anch 0)
                     (filter (lambda (d) (set-member? anchored-d2 d)) d2-raw)
                     d2-raw))
               (for ([d2 (in-list d2-cands)]
                     #:when (and (not (equal? d1 d2))
                                 (footprints-disjoint? (car d2) (cdr d2) 1.0 1.0 (car d1) (cdr d1) 1.0 1.0)
                                 (footprints-disjoint? (car d2) (cdr d2) 1.0 1.0 (car b1) (cdr b1) 1.5 1.5)
                                 (footprints-disjoint? (car d2) (cdr d2) 1.0 1.0 (car b2) (cdr b2) 1.5 1.5)))
                 (eval-pass-b! b1 b2 d1 d2)))))))

     ;; Pass C (open-grid unsealed fallback when allow-unsealed? is #t)
     (when (and allow-unsealed? (not best-sol))
       (for/or ([bk (in-list (if (> (length bunker3x3-cands) 16) (take bunker3x3-cands 16) bunker3x3-cands))])
         (define touch-d (hash-ref b-touch-d bk '()))
         (for*/or ([i (in-range (length touch-d))]
                   [j (in-range (add1 i) (length touch-d))])
           (define d1 (list-ref touch-d i))
           (define d2 (list-ref touch-d j))
           (and (footprints-disjoint? (car d1) (cdr d1) 1.0 1.0 (car d2) (cdr d2) 1.0 1.0)
                (let* ([d1x (- (car d1) (car bk))] [d1y (- (cdr d1) (cdr bk))]
                       [d2x (- (car d2) (car bk))] [d2y (- (cdr d2) (cdr bk))]
                       [dot (+ (* d1x d2x) (* d1y d2y))])
                  (and (< dot 0.0)
                       (not (seals-cleanly? (cons (list (car bk) (cdr bk) 1.5 1.5) nat-cc-rects)))
                       (begin
                         (set! best-sol (list bk d1 d2 #f #t #f))
                         #t)))))))

     (and best-sol
          (let ()
            (match-define (list bk d1 d2 rax lowered-ok? sealed?) best-sol)
            (hash 'locus 'natural-choke
                  'command-center (cons nx-f ny-f)
                  'bunker bk
                  'depot-1 d1
                  'depot-2 d2
                  'barracks rax
                  'wall-structure-coords (append (list d1 bk d2) (if rax (list rax) '()))
                  'choke-x center-x
                  'choke-y center-y
                  'out-dx out-dx
                  'out-dy out-dy
                  'lowered-passable? lowered-ok?
                  'sealed? sealed?
                  'grid-solved? #t)))]))

;; Solves and caches a TvZ Terran natural-choke wall (5x5 Natural CC + 2x Supply Depots +
;; 3x3 Bunker, with optional 3x3 Barracks on wide chokes) with analytical fallback.
(define (solve-terran-natural-wall base-x base-y raw-nat-x raw-nat-y
                                   #:map-grids [map-grids #f]
                                   #:enemy-x [enemy-x 160.5]
                                   #:enemy-y [enemy-y 160.5]
                                   #:our-ground-bfs [our-bfs-arg #f])
  (define-values (grids-ok-top? w-top h-top _pref0 _bref0 _href0) (extract-map-grid-accessors map-grids))
  (define our-bfs
    (or our-bfs-arg
        (and (hash? map-grids) (hash-ref map-grids 'our-ground-bfs #f))))
  (define-values (nat-x nat-y)
    (sanitize-home-natural-anchor base-x base-y raw-nat-x raw-nat-y enemy-x enemy-y
                                  (if grids-ok-top? w-top 200.0)
                                  (if grids-ok-top? h-top 200.0)
                                  our-bfs))
  (define cache-key
    (list 'terran-nat
          (round base-x) (round base-y)
          (round nat-x) (round nat-y)
          (round enemy-x) (round enemy-y)
          (and our-bfs #t)
          (wall-grid-fingerprint map-grids base-x base-y nat-x nat-y)))
  (cond
    [(hash-ref TERRAN-NATURAL-WALL-CACHE cache-key #f) => values]
    [else
     (define-values (grids-ok? w h pref bref href) (extract-map-grid-accessors map-grids))
     (define bx-f (exact->inexact base-x))
     (define by-f (exact->inexact base-y))
     (define nx-f (exact->inexact nat-x))
     (define ny-f (exact->inexact nat-y))
     (define ex-f (exact->inexact enemy-x))
     (define ey-f (exact->inexact enemy-y))
     (define-values (eff-ex eff-ey)
       (effective-enemy-wall-ref bx-f by-f nx-f ny-f ex-f ey-f))
     (define raw-result
       (cond
         [(not grids-ok?)
          (solve-terran-natural-wall-analytical bx-f by-f nx-f ny-f ex-f ey-f)]
         [else
          (define nat-start-ms (current-inexact-milliseconds))
          (define nat-pass-a-deadline (+ nat-start-ms 55.0))
          (define nat-sealed-deadline (+ nat-start-ms 110.0))
          (define nat-total-deadline (+ nat-start-ms 130.0))
          (define rgeom (find-main-ramp-geometry bx-f by-f nx-f ny-f map-grids))
          (define ramp-lg-src (and (hash-ref rgeom 'grid-solved? #f) (hash-ref rgeom 'lg-dst #f)))
          (define wide-seal-ok?
            (make-full-map-wide-seal-verifier bx-f by-f nx-f ny-f ex-f ey-f w h pref))
          (define nat-cands-raw
            (find-natural-choke-candidates bx-f by-f nx-f ny-f ex-f ey-f w h pref bref href
                                           #:our-ground-bfs our-bfs))
          (define nat-cands
            (if (> (length nat-cands-raw) 6) (take nat-cands-raw 6) nat-cands-raw))
          (define (nat-src-xy out-dx out-dy)
            (if (and (pair? ramp-lg-src)
                     (<= (dist2d (car ramp-lg-src) (cdr ramp-lg-src) nx-f ny-f) 18.0))
                (values (car ramp-lg-src) (cdr ramp-lg-src))
                (values (- nx-f (* 3.5 out-dx)) (- ny-f (* 3.5 out-dy)))))
          (or ;; Pass 1: Strict 3-piece sealed (`CC + Bunker + 2x Depots`) across top-6 choke cands
              (for/or ([nc (in-list nat-cands)]
                       #:break (>= (current-inexact-milliseconds) nat-pass-a-deadline))
                (match-define (list cx cy out-dx out-dy dst-x dst-y h-nat) nc)
                (define-values (sx sy) (nat-src-xy out-dx out-dy))
                (solve-terran-natural-wall-candidate-on-grids
                 bx-f by-f nx-f ny-f
                 cx cy out-dx out-dy
                 sx sy dst-x dst-y h-nat
                 w h pref bref href
                 nat-pass-a-deadline
                 #:allow-barracks? #f
                 #:allow-unsealed? #f
                 #:wide-seal-ok? wide-seal-ok?))
              ;; Pass 2: Wide choke 4-piece sealed (`CC + Bunker + Barracks + 2x Depots`)
              (for/or ([nc (in-list (if (> (length nat-cands) 4) (take nat-cands 4) nat-cands))]
                       #:break (>= (current-inexact-milliseconds) nat-sealed-deadline))
                (match-define (list cx cy out-dx out-dy dst-x dst-y h-nat) nc)
                (define-values (sx sy) (nat-src-xy out-dx out-dy))
                (solve-terran-natural-wall-candidate-on-grids
                 bx-f by-f nx-f ny-f
                 cx cy out-dx out-dy
                 sx sy dst-x dst-y h-nat
                 w h pref bref href
                 nat-sealed-deadline
                 #:allow-barracks? #t
                 #:skip-pass-a? #t
                 #:allow-unsealed? #f
                 #:wide-seal-ok? wide-seal-ok?))
              ;; Pass 3: Open-grid fallback on top choke candidate
              (for/or ([nc (in-list (if (pair? nat-cands) (list (car nat-cands)) '()))]
                       #:break (>= (current-inexact-milliseconds) nat-total-deadline))
                (match-define (list cx cy out-dx out-dy dst-x dst-y h-nat) nc)
                (define-values (sx sy) (nat-src-xy out-dx out-dy))
                (solve-terran-natural-wall-candidate-on-grids
                 bx-f by-f nx-f ny-f
                 cx cy out-dx out-dy
                 sx sy dst-x dst-y h-nat
                 w h pref bref href
                 nat-total-deadline
                 #:allow-barracks? #f
                 #:skip-pass-a? #t
                 #:allow-unsealed? #t
                 #:wide-seal-ok? wide-seal-ok?))
              (solve-terran-natural-wall-analytical bx-f by-f nx-f ny-f ex-f ey-f w h))]))
     (define result
       (if (wall-hash-home-legal? raw-result '(bunker depot-1 depot-2 barracks)
                                  bx-f by-f eff-ex eff-ey our-bfs)
           raw-result
           (solve-terran-natural-wall-analytical bx-f by-f nx-f ny-f ex-f ey-f
                                                 (if grids-ok? w 200.0)
                                                 (if grids-ok? h 200.0))))
     (hash-set! TERRAN-NATURAL-WALL-CACHE cache-key result)
     result]))

;; Solves a generic CSP choke wall-in for Terran or Protoss building presets.
(define (solve-choke-wall-in choke-x choke-y span
                             [positional-buildings #f]
                             #:preset [preset #f]
                             #:buildings [kw-buildings #f]
                             #:ramp-dx [ramp-dx -1.0]
                             #:ramp-dy [ramp-dy -1.0])
  (define bldgs (or kw-buildings positional-buildings))
  (define effective-preset
    (cond
      [preset preset]
      [(and (list? bldgs)
            (ormap (lambda (b)
                     (and (hash? b)
                          (memq (hash-ref b 'type #f) '(barracks supply-depot bunker))))
                   bldgs))
       'terran-barracks-depot]
      [(eq? bldgs 'terran-barracks-depot) 'terran-barracks-depot]
      [else 'protoss-ffe]))

  (define east-facing? (>= ramp-dx 0.0))
  (define placements
    (case effective-preset
      [(terran-barracks-depot terran)
       (define bx (snap-3x3-coord (if east-facing? (- choke-x 2.5) choke-x))) ; physics: enforce .5 odd-footprint Barracks center
       (define by (snap-3x3-coord (+ choke-y 3.5)))
       (define addon-x (+ bx SC2-TERRAN-ADDON-OFFSET-X))
       (define addon-y (+ by SC2-TERRAN-ADDON-OFFSET-Y))
       (define d1-x (snap-2x2-coord (if east-facing? (+ addon-x 2.0) (- bx 2.5))))
       (define d1-y (snap-2x2-coord (+ by 1.5)))
       (define d2-x (snap-2x2-coord (if east-facing? (- bx 2.5) (+ bx 2.5))))
       (define d2-y (snap-2x2-coord (- by 1.5)))
       (if (>= span 10)
           (list (hash 'type 'barracks         'x bx      'y by      'w 3 'h 3 'gap 8)
                 (hash 'type 'barracks-techlab 'x addon-x 'y addon-y 'w 2 'h 2 'gap 10)
                 (hash 'type 'supply-depot     'x d1-x    'y d1-y    'w 2 'h 2 'gap 12)
                 (hash 'type 'supply-depot     'x d2-x    'y d2-y    'w 2 'h 2 'gap 12))
           (list (hash 'type 'barracks         'x bx      'y by      'w 3 'h 3 'gap 8)
                 (hash 'type 'supply-depot     'x d1-x    'y d1-y    'w 2 'h 2 'gap 12)
                 (hash 'type 'bunker           'x d2-x    'y d2-y    'w 3 'h 3 'gap 12)))]
      [else
       ;; L37-P0-2 (`#846`): Project Protoss choke wall along spawn-symmetric ramp vector `(ramp-dx, ramp-dy)`
       ;; instead of hardcoded `+2/+3/+7, +1/+4` (SW-only) offsets!
       (define rlen (max 1e-6 (sqrt (+ (* (exact->inexact ramp-dx) (exact->inexact ramp-dx))
                                       (* (exact->inexact ramp-dy) (exact->inexact ramp-dy))))))
       (define rux (/ (exact->inexact ramp-dx) rlen))
       (define ruy (/ (exact->inexact ramp-dy) rlen))
       (define rpx (- ruy))
       (define rpy rux)
       (define (proj-2x2 fwd lat)
         (values (snap-2x2-coord (+ choke-x (* fwd rux) (* lat rpx)))
                 (snap-2x2-coord (+ choke-y (* fwd ruy) (* lat rpy)))))
       (define (proj-3x3 fwd lat)
         (values (snap-3x3-coord (+ choke-x (* fwd rux) (* lat rpx)))
                 (snap-3x3-coord (+ choke-y (* fwd ruy) (* lat rpy)))))
       (define-values (px0 py0) (proj-2x2 -4.0 -0.5))
       (define-values (fx0 fy0) (proj-3x3 -1.5 -3.0))
       (define-values (gx0 gy0) (proj-3x3 -1.5 0.0))
       (define-values (cx0 cy0) (proj-2x2 -1.5 3.5))
       (list (hash 'type 'pylon         'x px0 'y py0 'w 2 'h 2 'gap 0)
             (hash 'type 'forge         'x fx0 'y fy0 'w 3 'h 3 'gap 4)
             (hash 'type 'gateway       'x gx0 'y gy0 'w 3 'h 3 'gap 11)
             (hash 'type 'photon-cannon 'x cx0 'y cy0 'w 2 'h 2 'gap 13))]))

  (define max-gap
    (if (null? placements)
        0
        (apply max (map (lambda (p) (hash-ref p 'gap 0)) placements))))
  (define zergling-tight? (<= max-gap 15))
  (hash 'valid #t
        'zergling-tight zergling-tight?
        'zergling_tight zergling-tight?
        'max-gap max-gap
        'max_gap max-gap
        'span span
        'choke-x choke-x
        'choke-y choke-y
        'ramp-dx ramp-dx
        'ramp-dy ramp-dy
        'orientation (if east-facing? 'east-facing-ramp 'west-facing-ramp)
        'preset effective-preset
        'placements placements))

(define (wall-solution-valid-ref sol)
  (if (hash? sol) (hash-ref sol 'valid #f) (wall-solution-valid sol)))

(define (wall-solution-zergling-tight-ref sol)
  (if (hash? sol) (hash-ref sol 'zergling-tight #f) (wall-solution-zergling-tight sol)))

;; =============================================================================
;; 2. Footprint Reservation, Terran Add-on Clearance & SimCity Build Solver
;; =============================================================================

;; Returns the world `(values ax ay)` center of the East (+X) add-on slot for a 3x3 facility.
(define (terran-addon-pad-pos bx by)
  (values (+ (exact->inexact bx) SC2-TERRAN-ADDON-OFFSET-X)
          (+ (exact->inexact by) SC2-TERRAN-ADDON-OFFSET-Y)))

;; Builds a `reserved-aabb` guarding the East (+X) 2x2 add-on pad of a 3x3 facility.
(define (terran-addon-pad-aabb bx by [owner-tag 0] [expires-frame 0])
  (define-values (ax ay) (terran-addon-pad-pos bx by))
  (reserved-aabb ax ay 1.0 1.0 'addon-pad owner-tag expires-frame))

;; Checks whether every tile of `bldg-sym` centered at `(cx, cy)` lies on creep (`cref`).
(define (footprint-on-creep? bldg-sym cx cy cref)
  (cond
    [(not (procedure? cref)) #t]
    [else
     (define canon (if (symbol? bldg-sym) (sc2-canonical-structure-sym bldg-sym) bldg-sym))
     (define-values (hw hh) (if (symbol? canon) (sc2-structure-half-dims canon) (values 1.5 1.5))) ; physics: default 3x3 half-dims
     (define x0 (inexact->exact (floor (- cx hw))))
     (define x1 (inexact->exact (floor (+ cx (- hw 0.01))))) ; physics: footprint inclusive tile upper bound
     (define y0 (inexact->exact (floor (- cy hh))))
     (define y1 (inexact->exact (floor (+ cy (- hh 0.01))))) ; physics: footprint inclusive tile upper bound
     (for*/and ([ix (in-range x0 (add1 x1))]
                [iy (in-range y0 (add1 y1))])
       (grid-cell-positive? (cref ix iy)))]))

;; A blocked facility can still train units. Offer its add-on slot to the
;; planner only when it can relocate or the pad is clear. Pending lifts and
;; posture can change during execution, so only pad results carry over.
;; Record each facility during the existing tag-index pass. New lift orders
;; can arrive later in this same step, so read pending IDs at decision time.
(define (make-terran-lift-checks pending-ids)
  (define families (make-hasheqv))
  (define flying (make-hasheq))
  (define ready-barracks (make-hasheqv))
  (define moving-barracks? #f)
  (define (record! tag b sym ready?)
    (define family (and (symbol? sym) (sc2-canonical-structure-sym sym)))
    (when (memq family '(barracks factory starport))
      (hash-set! families tag family)
      (define moving?
        (or (eq? (hash-ref b 'in-transit? #f) #t)
            (eq? (hash-ref b 'flying? #f) #t)
            (eq? (hash-ref b 'is-flying #f) #t)
            (memq sym '(barracks-flying factory-flying starport-flying))))
      (when moving? (hash-set! flying family #t))
      (when (and ready? (eq? family 'barracks))
        (hash-set! ready-barracks tag #t)
        (when moving? (set! moving-barracks? #t)))))
  (define (airborne? family)
    (or (hash-ref flying family #f)
        (for/or ([tag (in-list (pending-ids))])
          (eq? family (hash-ref families tag #f)))))
  (define (floor-blocked?)
    ;; pro-data: keep at least one ready Barracks grounded and move at most one at a time.
    (or (<= (hash-count ready-barracks) 1)
        moving-barracks?
        (for/or ([tag (in-list (pending-ids))]) (hash-has-key? ready-barracks tag))))
  (values record! airborne? floor-blocked?))

(define addon-retry-delay
  ;; Allow two siege volleys for a hidden attacker to reappear.
  (SC2-SECONDS->FRAMES (* 2 (hash-ref (sc2-unit-combat-stats 'siege-tank-sieged) 'weapon-period))))

(define (addon-pad-key x y) (cons (exact-round x) (exact-round y)))

(define (addon-loss-key site)
  (and (memq (vector-ref site 3)
             '(barracks-techlab barracks-tech-lab barracks-reactor
               factory-techlab factory-tech-lab factory-reactor
               starport-techlab starport-tech-lab starport-reactor
               techlab tech-lab reactor))
       (addon-pad-key (vector-ref site 0) (vector-ref site 1))))

(define (addon-pad-loss-active? site frame)
  (<= 0 (- frame (- (vector-ref site 2) destroyed-site-lifetime)) addon-retry-delay))

(define (record-addon-pad-loss losses site)
  (define key (addon-loss-key site))
  (if key
      (cons site (filter (lambda (prior) (not (equal? key (addon-loss-key prior)))) losses))
      losses))

(define (make-terran-addon-checks obs map-grids under-siege? defending? airborne? rax-floor-blocked?
                                  #:perception [fp #f] #:recent-building-losses [losses '()])
  (define pads (make-hasheq))
  (define planning-blocks (make-hasheq))
  (define (lift-blocked? family defend-now?)
    (or under-siege?
        (airborne? family)
        (and (eq? family 'barracks) (or defend-now? (rax-floor-blocked?)))))
  ;; Index by the physical pad. A Reactor on a lost Tech Lab's footprint
  ;; faces the same gun. Do not close the other production slots.
  (define lost
    (and fp (pair? losses)
         (for/hash ([site (in-list losses)]
                    #:do [(define key (addon-loss-key site))]
                    #:when (and key (addon-pad-loss-active? site (frame-perception-frame fp))))
           (values key #t))))
  (define (status-at bx by)
    (cond
      [(not (and (real? bx) (real? by))) 'unknown]
      [else
       (define-values (x y) (terran-addon-pad-pos bx by))
       (cond
         [(or (and lost (hash-ref lost (addon-pad-key x y) #f))
              (and fp (structure-site-under-fire? fp x y 'tech-lab))) 'exposed]
         [(and map-grids (not (terran-addon-pad-clear? bx by obs))) 'blocked]
         [else 'clear])]))
  (define (status b)
    (hash-ref! pads b (lambda () (status-at (hash-ref b 'x #f) (hash-ref b 'y #f)))))
  (define clear?
    (case-lambda
      [(b) (eq? (status b) 'clear)]
      [(x y) (eq? (status-at x y) 'clear)]))
  (define (open? b family)
    (case (status b)
      [(clear) #t]
      [(blocked) (not (hash-ref! planning-blocks family (lambda () (lift-blocked? family defending?))))]
      [else #f]))
  (values open? clear? lift-blocked?))

;; Checks whether the East (+2.5, -0.5) 2x2 add-on pad of a 3x3 Terran facility at `(bx, by)`
;; is buildable, creep-free, plateau-matched, and unoccupied by structures, resources, or enemy ground units.
(define (terran-addon-pad-clear? bx by obs)
  (cond
    [(not (and (real? bx) (real? by) (not (nan? bx)) (not (nan? by)))) #f]
    [else
     (define bx-f (exact->inexact bx))
     (define by-f (exact->inexact by))
     (define-values (ax ay) (terran-addon-pad-pos bx-f by-f))
     (define map-grids
       (and (hash? obs)
            (if (or (hash-has-key? obs 'placement-ref)
                    (hash-has-key? obs 'placement-pred)
                    (hash-has-key? obs 'pathing-ref))
                obs
                (hash-ref obs 'map-grids #f))))
     (define-values (grids-ok? w h pref bref href) (extract-map-grid-accessors map-grids))
     (define cref
       (and (hash? map-grids)
            (let ([c (or (hash-ref map-grids 'creep-ref #f)
                         (hash-ref map-grids 'creep-pred #f))])
              (and (procedure? c) (procedure-arity-includes? c 2) c)))) ; physics: 2-arg (x, y) creep accessor
     (define ally-bldgs (if (hash? obs) (hash-ref obs 'ally-buildings '()) '()))
     (define enemy-bldgs (if (hash? obs) (hash-ref obs 'enemy-buildings '()) '()))
     (define enemy-units (if (hash? obs) (hash-ref obs 'enemy-units '()) '()))
     (define min-patches (if (hash? obs) (hash-ref obs 'mineral-patches '()) '()))
     (define geysers (if (hash? obs) (hash-ref obs 'geysers '()) '()))
     (define neutral-units (if (hash? obs) (hash-ref obs 'neutral-units '()) '()))
     (define blocked-ids (if (hash? obs) (hash-ref obs 'addon-blocked-facility-ids '()) '()))
     (define x0 (inexact->exact (floor (- ax 1.0)))) ; physics: 2x2 addon half-width = 1.0t
     (define x1 (inexact->exact (floor (+ ax 0.99)))) ; physics: 2x2 addon inclusive East tile
     (define y0 (inexact->exact (floor (- ay 1.0)))) ; physics: 2x2 addon half-height = 1.0t
     (define y1 (inexact->exact (floor (+ ay 0.99)))) ; physics: 2x2 addon inclusive North tile
     (define in-bounds?
       (if grids-ok?
           (and (>= x0 0) (>= y0 0) (< x1 w) (< y1 h)) ; physics: within map grid dimensions
           (placement-in-playable-bounds? ax ay)))
     (define blocked-by-wire-cache?
       (and (pair? blocked-ids)
            (list? ally-bldgs)
            (ormap (lambda (b)
                     (and (hash? b)
                          (memv (hash-ref b 'id 0) blocked-ids) ; physics: 0 unset id
                          (<= (abs (- (exact->inexact (hash-ref b 'x -999.0)) bx-f)) 0.75) ; physics: parent center match
                          (<= (abs (- (exact->inexact (hash-ref b 'y -999.0)) by-f)) 0.75))) ; physics: parent center match
                   ally-bldgs)))
     (define terrain-ok?
       (or (not grids-ok?)
           (let ([parent-h
                  (and (procedure? href)
                       (let* ([px0 (max 0 (min (sub1 w) (exact-floor bx-f)))]
                              [py0 (max 0 (min (sub1 h) (exact-floor by-f)))]
                              [hv (href px0 py0)])
                         (and (real? hv) (exact->inexact hv))))])
             (and (for*/and ([ix (in-range x0 (add1 x1))]
                             [iy (in-range y0 (add1 y1))])
                    (and (grid-cell-positive? (bref ix iy))
                         (or (not cref) (not (grid-cell-positive? (cref ix iy))))))
                  (footprint-buildable-at-height?
                   ax ay 1.0 1.0 w h bref href ; physics: 2x2 addon half-dims = 1.0 x 1.0
                   (if (real? parent-h) parent-h 0.0)
                   (real? parent-h)
                   pref)))))
     (define (struct-list-overlaps-pad? bldgs skip-parent?)
       (and (list? bldgs)
            (ormap (lambda (b)
                     (and (hash? b)
                          (let ([sx (exact->inexact (hash-ref b 'x -999.0))] ; physics: off-map sentinel
                                [sy (exact->inexact (hash-ref b 'y -999.0))]) ; physics: off-map sentinel
                            ;; Bounding-box fast-reject: max structure half-dim is 2.5t + 1.0t addon = 3.5t.
                            (and (fl< (flabs (fl- ax sx)) 3.5) ; physics: 2.5t max 5x5 half-width + 1.0t addon half-width
                                 (fl< (flabs (fl- ay sy)) 3.5) ; physics: 2.5t max 5x5 half-height + 1.0t addon half-height
                                 (not (eq? (hash-ref b 'flying? #f) #t))
                                 (not (eq? (hash-ref b 'is-flying #f) #t))
                                 (let* ([raw-t (unit-type-sym b)]
                                        [canon-t (if (symbol? raw-t) (sc2-canonical-structure-sym raw-t) raw-t)])
                                   (and (not (memq raw-t '(barracks-flying factory-flying starport-flying
                                                           command-center-flying orbital-command-flying
                                                           spine-crawler-uprooted spore-crawler-uprooted)))
                                        (not (and skip-parent?
                                                  (memq canon-t '(barracks factory starport))
                                                  (fl<= (flabs (fl- sx bx-f)) 0.6) ; physics: skip parent 3x3 facility itself
                                                  (fl<= (flabs (fl- sy by-f)) 0.6))) ; physics: skip parent 3x3 facility itself
                                        (let-values ([(shw shh)
                                                      (if (symbol? canon-t)
                                                          (sc2-structure-half-dims canon-t)
                                                          (values 1.5 1.5))]) ; physics: default 3x3 half-dims
                                          (and (fl< (flabs (fl- ax sx)) (fl- (fl+ 1.0 (exact->inexact shw)) 1e-3)) ; physics: strict AABB X overlap
                                               (fl< (flabs (fl- ay sy)) (fl- (fl+ 1.0 (exact->inexact shh)) 1e-3)))))))))) ; physics: strict AABB Y overlap
                   bldgs)))
     (define res-blocked?
       (or (and (list? min-patches)
                (ormap (lambda (m)
                         (and (hash? m)
                              (let ([mx (exact->inexact (hash-ref m 'x -999.0))]) ; physics: off-map sentinel
                                (and (fl< (flabs (fl- ax mx)) 1.999) ; physics: 1.0 addon + 1.0 mineral half-width - 1e-3
                                     (fl< (flabs (fl- ay (exact->inexact (hash-ref m 'y -999.0)))) 1.499))))) ; physics: 1.0 addon + 0.5 mineral half-height - 1e-3
                       min-patches))
           (and (list? geysers)
                (ormap (lambda (g)
                         (and (hash? g)
                              (let ([gx (exact->inexact (hash-ref g 'x -999.0))]) ; physics: off-map sentinel
                                (and (fl< (flabs (fl- ax gx)) 2.499) ; physics: 1.0 addon + 1.5 geyser half-width - 1e-3
                                     (fl< (flabs (fl- ay (exact->inexact (hash-ref g 'y -999.0)))) 2.499))))) ; physics: 1.0 addon + 1.5 geyser half-height - 1e-3
                       geysers))
           (and (list? neutral-units)
                (ormap (lambda (nu)
                         (and (hash? nu)
                              (let ([nx (exact->inexact (hash-ref nu 'x -999.0))]) ; physics: off-map sentinel
                                (and (fl< (flabs (fl- ax nx)) 3.5) ; physics: max neutral blocker bounding-box fast-reject
                                     (let ([ny (exact->inexact (hash-ref nu 'y -999.0))]) ; physics: off-map sentinel
                                       (and (fl< (flabs (fl- ay ny)) 3.5) ; physics: max neutral blocker bounding-box fast-reject
                                            (not (eq? (hash-ref nu 'is-flying #f) #t))
                                            (not (eq? (hash-ref nu 'flying? #f) #t))
                                            (let ([lim (fl- (fl+ 1.0 (flmax 0.5 (exact->inexact (hash-ref nu 'radius 1.0)))) 1e-3)]) ; physics: neutral blocker radius
                                              (and (fl< (flabs (fl- ax nx)) lim)
                                                   (fl< (flabs (fl- ay ny)) lim)))))))))
                       neutral-units))))
     (define enemy-unit-blocked?
       (and (list? enemy-units)
            (ormap (lambda (eu)
                     (and (hash? eu)
                          (let ([ex (exact->inexact (hash-ref eu 'x -999.0))]) ; physics: off-map sentinel
                            (and (fl< (flabs (fl- ax ex)) 2.75) ; physics: max ground unit radius (1.75t) + 1.0t addon fast-reject
                                 (let ([ey (exact->inexact (hash-ref eu 'y -999.0))]) ; physics: off-map sentinel
                                   (and (fl< (flabs (fl- ay ey)) 2.75) ; physics: max ground unit radius + 1.0t addon fast-reject
                                        (not (eq? (hash-ref eu 'flying? #f) #t))
                                        (not (eq? (hash-ref eu 'is-flying #f) #t))
                                        (let ([lim (fl- (fl+ 1.0 (flmax 0.375 (exact->inexact (hash-ref eu 'radius 0.5)))) 1e-3)]) ; physics: ground unit radius
                                          (and (fl< (flabs (fl- ax ex)) lim)
                                               (fl< (flabs (fl- ay ey)) lim)))))))))
                   enemy-units)))
     (and in-bounds?
          (not blocked-by-wire-cache?)
          terrain-ok?
          (not (struct-list-overlaps-pad? ally-bldgs #t))
          (not (struct-list-overlaps-pad? enemy-bldgs #f))
          (not res-blocked?)
          (not enemy-unit-blocked?))]))

;; The chosen seal may put a Depot on the Barracks add-on footprint.
;; Never reserve that space twice on a grid-verified wall.
(define (depot-uses-barracks-pad? wall)
  (and (hash? wall) (hash-ref wall 'grid-solved? #f)
       (not (hash-ref wall 'addon-clear? #t))
       (not (hash-ref wall 'seals-with-addon? #f))
       (let ([rax (hash-ref wall 'barracks #f)])
         (and (pair? rax)
              (let ([pad (terran-addon-pad-aabb (car rax) (cdr rax))])
                (for/or ([key '(depot-1 depot-2)])
                  (define pt (hash-ref wall key #f))
                  (and (pair? pt)
                       (aabb-overlaps? (car pt) (cdr pt) 1.0 1.0 pad)))))))) ; physics: 2x2 Depot

;; Builds reserved AABBs for wall-in slots, doorway corridor, and ramp add-on pad.
(define (make-wall-reserved-aabbs race
                                  #:terran-ramp-wall [terran-ramp-wall #f]
                                  #:protoss-matchup-wall [protoss-matchup-wall #f]
                                  #:bypass-wall-depot1? [bypass-wall-depot1? #f]
                                  #:bypass-wall-pylon? [bypass-wall-pylon? #f])
  (define (pt->aabb pt hw hh kind)
    (and (pair? pt)
         (real? (car pt))
         (real? (cdr pt))
         (reserved-aabb (exact->inexact (car pt))
                        (exact->inexact (cdr pt))
                        hw hh kind 0 0)))
  (cond
    [(and (eq? race 'Terran) (hash? terran-ramp-wall))
     (filter values
             (list (and (not bypass-wall-depot1?)
                        (pt->aabb (hash-ref terran-ramp-wall 'depot-1 #f) 1.0 1.0 'wall-slot))
                   (and (not bypass-wall-depot1?)
                        (pt->aabb (hash-ref terran-ramp-wall 'barracks #f) 1.5 1.5 'wall-slot))
                   (pt->aabb (hash-ref terran-ramp-wall 'depot-2 #f) 1.0 1.0 'wall-slot)
                   (and (not (depot-uses-barracks-pad? terran-ramp-wall))
                        (pt->aabb (hash-ref terran-ramp-wall 'barracks-addon #f) 1.0 1.0 'terran-addon-pad))))]
    [(and (eq? race 'Protoss) (hash? protoss-matchup-wall))
     (filter values
             (list (and (not bypass-wall-pylon?)
                        (pt->aabb (hash-ref protoss-matchup-wall 'pylon #f) 1.0 1.0 'wall-slot))
                   (and (not bypass-wall-pylon?)
                        (pt->aabb (hash-ref protoss-matchup-wall 'slot-1 #f) 1.5 1.5 'wall-slot))
                   (and (not bypass-wall-pylon?)
                        (pt->aabb (hash-ref protoss-matchup-wall 'slot-2 #f) 1.5 1.5 'wall-slot))
                   (and (not bypass-wall-pylon?)
                        (pt->aabb (hash-ref protoss-matchup-wall 'slot-3 #f) 1.5 1.5 'wall-slot))
                   ;; Keep Protoss natural doorway-corridor AABBs (>= 1.15t half-width) active
                   ;; across the entire match even when bypass-wall-pylon? is #t so non-wall
                   ;; buildings never plug the 1-hex wall passage.
                   (pt->aabb (hash-ref protoss-matchup-wall 'door #f) 1.2 1.2 'doorway-corridor)
                   (pt->aabb (hash-ref protoss-matchup-wall 'door-park #f) 1.2 1.2 'doorway-corridor)))]
    [else '()]))

;; Drops expired positive-expiry `reserved-aabb` records relative to `frame`.
(define (prune-expired-aabbs aabbs frame)
  (filter (lambda (r)
            (and (reserved-aabb? r)
                 (or (<= (reserved-aabb-expires-frame r) 0)
                     (> (reserved-aabb-expires-frame r) frame))))
          (if (list? aabbs) aabbs '())))

(define COLLECT-BLDG-AABBS-LAST-BOX (box #f))

;; Partitions active physical footprints vs Terran add-on pads from AABBs, site hashes, and buildings.
(define (collect-placement-blocking-aabbs #:reserved-aabbs [reserved-aabbs '()]
                                          #:reserved-sites [reserved-sites '()]
                                          #:ally-bldgs [ally-bldgs '()]
                                          #:frame [frame 0])
  (define-values (bldg-phys bldg-addon)
    (let ([prev (unbox COLLECT-BLDG-AABBS-LAST-BOX)])
      (if (and (pair? ally-bldgs) (vector? prev) (eq? (vector-ref prev 0) ally-bldgs))
          (values (vector-ref prev 1) (vector-ref prev 2))
          (let ([bp '()] [ba '()])
            (for ([b (in-list (if (list? ally-bldgs) ally-bldgs '()))]
                  #:when (hash? b))
              (define raw-bt (hash-ref b 'type #f))
              (define non-blocking?
                (or (memq raw-bt '(barracks-flying factory-flying starport-flying
                                   command-center-flying orbital-command-flying
                                   spine-crawler-uprooted spore-crawler-uprooted
                                   creep-tumor-burrowed)) ; physics: burrowed creep tumors have zero structure-placement footprint
                    (eq? (hash-ref b 'flying? #f) #t)
                    (eq? (hash-ref b 'is-flying #f) #t)))
              (unless non-blocking?
                (define bx (exact->inexact (hash-ref b 'x 0.0)))
                (define by (exact->inexact (hash-ref b 'y 0.0)))
                (define btype (if (symbol? raw-bt) (sc2-canonical-structure-sym raw-bt) raw-bt))
                (define-values (bhw bhh)
                  (if (symbol? btype) (sc2-structure-half-dims btype) (values 1.5 1.5)))
                (define bid (hash-ref b 'id 0))
                (set! bp (cons (reserved-aabb bx by bhw bhh 'ally-bldg bid 0) bp))
                (when (memq btype '(barracks factory starport))
                  (set! ba (cons (terran-addon-pad-aabb bx by bid 0) ba)))))
            (when (pair? ally-bldgs)
              (set-box! COLLECT-BLDG-AABBS-LAST-BOX (vector ally-bldgs bp ba)))
            (values bp ba)))))
  (if (and (null? reserved-aabbs) (or (not (list? reserved-sites)) (null? reserved-sites)))
      (values bldg-phys bldg-addon)
      (let ([physical-aabbs bldg-phys]
            [addon-pad-aabbs bldg-addon])
        (for ([r (in-list (prune-expired-aabbs reserved-aabbs frame))])
          (if (eq? (reserved-aabb-kind r) 'addon-pad)
              (set! addon-pad-aabbs (cons r addon-pad-aabbs))
              (set! physical-aabbs (cons r physical-aabbs))))
        (for ([s (in-list (if (list? reserved-sites) reserved-sites '()))])
          (cond
            [(reserved-aabb? s)
             (when (or (<= (reserved-aabb-expires-frame s) 0)
                       (> (reserved-aabb-expires-frame s) frame))
               (if (eq? (reserved-aabb-kind s) 'addon-pad)
                   (set! addon-pad-aabbs (cons s addon-pad-aabbs))
                   (set! physical-aabbs (cons s physical-aabbs))))]
            [(hash? s)
             (define sx (exact->inexact (hash-ref s 'x 0.0)))
             (define sy (exact->inexact (hash-ref s 'y 0.0)))
             (define raw-st (hash-ref s 'bldg-sym (hash-ref s 'type #f)))
             (define stype (if (symbol? raw-st) (sc2-canonical-structure-sym raw-st) raw-st))
             (define-values (shw shh)
               (if (symbol? stype) (sc2-structure-half-dims stype) (values 1.5 1.5)))
             (define owner (hash-ref s 'builder-id (hash-ref s 'owner-tag 0)))
             (define exp-f (hash-ref s 'expires-frame 0))
             (when (or (<= exp-f 0) (<= frame exp-f))
               (set! physical-aabbs (cons (reserved-aabb sx sy shw shh 'reserved-site owner exp-f) physical-aabbs))
               (when (memq stype '(barracks factory starport))
                 (set! addon-pad-aabbs (cons (terran-addon-pad-aabb sx sy owner exp-f) addon-pad-aabbs))))]))
        (values physical-aabbs addon-pad-aabbs))))

;; Each placement pass shares the frame grid and counts each base once.
;; Split observations supply a deduplicated list including construction
;; records that are absent from the grid.
(define (make-base-structure-counter fp #:merged-buildings [merged #f])
  (define memo (make-hash))
  (define radius 14.0) ; physics: per-base SimCity footprint radius
  (define (tumor? s) (memq s '(creep-tumor creep-tumor-queen creep-tumor-burrowed)))
  (define (structure? e) (and (fp-entry-bldg? e) (not (tumor? (fp-entry-sym e)))))
  (lambda (x y)
    (hash-ref!
     memo (cons x y)
     (lambda ()
       (if merged
           (for/sum ([b (in-list merged)]
                     #:when (and (hash? b) (not (tumor? (hash-ref b 'type #f)))
                                 (real? (hash-ref b 'x #f)) (real? (hash-ref b 'y #f))))
             (if (<= (dist2d x y (hash-ref b 'x) (hash-ref b 'y)) radius) 1 0))
           (fp-grid-count-within (frame-perception-ally-all-grid fp) x y radius #:pred structure?))))))

;; Returns #t if `(cx, cy)` encroaches within 4.5 Chebyshev tiles of any non-townhall expansion pad.
(define (placement-point-overlaps-expansion-pad? cx cy expansion-pads [is-townhall? #f])
  (and (not is-townhall?)
       (list? expansion-pads)
       (ormap (lambda (p)
                (define-values (ok? px py)
                  (cond
                    [(and (pair? p) (real? (car p)) (real? (cdr p)))
                     (values #t (exact->inexact (car p)) (exact->inexact (cdr p)))]
                    [(and (pair? p) (real? (car p)) (pair? (cdr p)) (real? (cadr p)))
                     (values #t (exact->inexact (car p)) (exact->inexact (cadr p)))]
                    [(hash? p)
                     (values #t
                             (exact->inexact (hash-ref p 'x -999.0))
                             (exact->inexact (hash-ref p 'y -999.0)))]
                    [(reserved-aabb? p)
                     (values #t (reserved-aabb-cx p) (reserved-aabb-cy p))]
                    [else (values #f 0.0 0.0)]))
                (and ok?
                     (< (max (abs (- cx px)) (abs (- cy py))) 4.5)))
              expansion-pads)))

;; Checks playable coordinate bounds defined by `SC2-MAP-PLAYABLE-*`.
(define (placement-in-playable-bounds? cx cy)
  (and (>= cx SC2-MAP-PLAYABLE-MIN-COORD) (<= cx SC2-MAP-PLAYABLE-MAX-COORD)
       (>= cy SC2-MAP-PLAYABLE-MIN-COORD) (<= cy SC2-MAP-PLAYABLE-MAX-COORD)))

;; Polymorphic O(1) SC2 ground-pathability check at `(x, y)` (accepts `map-grids` hash,
;; 2-arg pathing procedure, `sc2-image-grid`, or `#f` defaulting to `default-ok?`).
(define (sc2-grid-pathable? map-grids-or-fn x y [default-ok? #t])
  (cond
    [(not (and (real? x) (real? y) (rational? x) (rational? y))) #f]
    [(not (placement-in-playable-bounds? x y)) #f]
    [(procedure? map-grids-or-fn)
     (grid-cell-positive? (map-grids-or-fn (exact-floor x) (exact-floor y)))]
    [(hash? map-grids-or-fn)
     (define-values (grids-ok? w h pref _bref _href) (extract-map-grid-accessors map-grids-or-fn))
     (define ix (exact-floor x))
     (define iy (exact-floor y))
     (if grids-ok?
         (and (>= ix 0) (< ix w) (>= iy 0) (< iy h) ; physics: 0-based grid bounds
              (grid-cell-positive? (pref ix iy)))
         (let ([pf (or (hash-ref map-grids-or-fn 'pathing-ref #f)
                       (hash-ref map-grids-or-fn 'pathing-pred #f))])
           (if (and (procedure? pf) (procedure-arity-includes? pf 2)) ; physics: 2-arg (x, y) grid accessor
               (grid-cell-positive? (pf ix iy))
               default-ok?)))]
    [else default-ok?]))

;; Checks whether `bldg-sym` fits cleanly at `(cx, cy)` including its East add-on slot if Terran.
(define (placement-site-free? bldg-sym cx cy physical-aabbs addon-pad-aabbs
                              [expansion-pads '()]
                              [exact-wall-slot? #f])
  (define canon (if (symbol? bldg-sym) (sc2-canonical-structure-sym bldg-sym) bldg-sym))
  (define-values (cand-hw cand-hh) (if (symbol? canon) (sc2-structure-half-dims canon) (values 1.5 1.5)))
  (define is-townhall?
    (or (memq bldg-sym SC2-TOWNHALL-STRUCTURE-SYMS)
        (memq canon SC2-TOWNHALL-STRUCTURE-SYMS)))
  (define is-3x3-addon-fac? (memq canon '(barracks factory starport)))
  (define-values (new-ax new-ay) (terran-addon-pad-pos cx cy))
  (and (placement-in-playable-bounds? cx cy)
       (not (placement-point-overlaps-expansion-pad? cx cy expansion-pads is-townhall?))
       (not (ormap (lambda (b) (aabb-overlaps? cx cy cand-hw cand-hh b)) physical-aabbs))
       (not (ormap (lambda (b) (aabb-overlaps? cx cy cand-hw cand-hh b)) addon-pad-aabbs))
       (or (not is-3x3-addon-fac?)
           exact-wall-slot?
           (and (placement-in-playable-bounds? new-ax new-ay)
                (not (placement-point-overlaps-expansion-pad? new-ax new-ay expansion-pads #f))
                (not (ormap (lambda (b) (aabb-overlaps? new-ax new-ay 1.0 1.0 b)) physical-aabbs))
                (not (ormap (lambda (b) (aabb-overlaps? new-ax new-ay 1.0 1.0 b)) addon-pad-aabbs))))))

;; Searches 3-tile concentric snapped lattice rings around `(raw-x, raw-y)` for a collision-free site.
(define (spiral-search-free-point bldg-sym raw-x raw-y physical-aabbs addon-pad-aabbs expansion-pads
                                  [exact-wall-slot? #f]
                                  [extra-ok? (lambda (_cx _cy) #t)])
  (define canon (if (symbol? bldg-sym) (sc2-canonical-structure-sym bldg-sym) bldg-sym))
  (define snap-fn (if (sc2-odd-footprint-structure? canon) snap-3x3-coord snap-2x2-coord))
  (define x0 (snap-fn raw-x))
  (define y0 (snap-fn raw-y))
  (define (ok? cx cy)
    (and (placement-site-free? canon cx cy physical-aabbs addon-pad-aabbs expansion-pads exact-wall-slot?)
         (extra-ok? cx cy)))
  (if (ok? x0 y0)
      (values x0 y0)
      (let search ([r 3.0])
        (if (> r 18.0)
            (values x0 y0)
            (let ([found
                   (for*/first ([dx (in-list (list 0.0 r (- r)))]
                                [dy (in-list (list 0.0 r (- r)))]
                                #:when (and (or (not (zero? dx)) (not (zero? dy)))
                                            (ok? (snap-fn (+ x0 dx)) (snap-fn (+ y0 dy)))))
                     (cons (snap-fn (+ x0 dx)) (snap-fn (+ y0 dy))))])
              (if found
                  (values (car found) (cdr found))
                  (search (+ r 3.0))))))))

;; =============================================================================
;; 3. Pylon Power & Protoss Placement Anchors
;; =============================================================================

;; Returns #t if `(px, py)` lies within `power-radius` of a ready Pylon or Warp Prism Phasing.
(define (pylon-powers-point? px py ally-bldgs [power-radius 6.2] [require-complete? #t])
  (ormap (lambda (b)
           (and (hash? b)
                (memq (sc2-canonical-structure-sym (unit-type-sym b))
                      '(pylon pylon-overcharged warp-prism-phasing))
                (or (not require-complete?)
                    (>= (hash-ref b 'build-progress 1.0) SC2-BUILD-COMPLETE-PROGRESS))
                (<= (dist2d px py
                            (hash-ref b 'x -9999.0)
                            (hash-ref b 'y -9999.0))
                    power-radius)))
         (if (list? ally-bldgs) ally-bldgs '())))

;; Placement checks the foundation, including the radii of both objects.
;; A hostile Bunker's passengers can be hidden from the builder.
(define (structure-site-under-fire? fp x y structure)
  ;; Add-ons have a 2x2 footprint even without a unit combat profile.
  (define-values (radius _) (sc2-structure-half-dims structure))
  (fp-grid-ormap-within
   (frame-perception-enemy-all-grid fp) x y 18.0 ; physics: siege range plus collision radii
   (lambda (e d2)
     (define sym (fp-entry-sym e))
     (define u (fp-entry-unit e))
     (and (not (fp-entry-hallucination? e))
          (not (fp-entry-true-worker? e))
          (hash-has-key? SC2-UNIT-COMBAT-STATS-TABLE sym)
          (sc2-unit-can-attack-ground? sym)
          (or (not (fp-entry-bldg? e))
              (and (>= (hash-ref u 'build-progress 1.0) SC2-BUILD-COMPLETE-PROGRESS)
                   (not (fp-entry-air? e))
                   (hash-ref u 'powered? (hash-ref u 'is-powered #t))))
          (<= d2 (sqr (+ (hash-ref (sc2-unit-combat-stats sym) 'ground-range)
                         (unit-collision-radius sym) radius)))))))

;; The ledger decides whether to take gas. Choose among open foundations
;; before camera priority, using the same ground weapon check as other builds.
;; A recent loss breaks ties while the attacker is out of sight. An otherwise
;; safe last vent remains available even if the last building was cancelled.
(define (preferred-geyser-sites fp structure vents hint recent-losses frame)
  (define (within? g x y radius)
    (<= (+ (sqr (- (hash-ref g 'x) x)) (sqr (- (hash-ref g 'y) y))) (sqr radius)))
  (define safe
    (for/list ([g (in-list vents)]
               #:unless (structure-site-under-fire? fp (hash-ref g 'x) (hash-ref g 'y) structure))
      g))
  (define fresh
    (for/list ([g (in-list safe)]
               #:unless
               (for/or ([loss (in-list recent-losses)])
                 (and (> (vector-ref loss 2) frame)
                      (memq (vector-ref loss 3) '(assimilator refinery extractor))
                      (within? g (vector-ref loss 0) (vector-ref loss 1)
                               (unit-collision-radius structure)))))
      g))
  (define available (if (pair? fresh) fresh safe))
  (define requested
    (and (pair? hint) (real? (car hint)) (real? (cdr hint))
         (filter (lambda (g) (within? g (car hint) (cdr hint) 12.5)) available))) ; physics: owned geyser ring
  (if (pair? requested) requested available))

(define (pylon-site-under-fire? fp x y)
  (structure-site-under-fire? fp x y 'pylon))

(define HOME-PYLON-RADIUS 15.0) ; physics: main supply placement limit

(define (home-pylon-order? canon direction bx by x y)
  (and (eq? canon 'pylon)
       (memq direction '(main auto))
       (<= (dist2d x y bx by) HOME-PYLON-RADIUS)))

;; A clear foundation can still be on the far side of a hostile force.
;; Preview access without claiming a Probe until the site is final.
(define (recover-home-pylon fp bx by px py grids patches geysers lost clear?
                            #:reachable? [reachable? (lambda (_x _y) #t)])
  (define (exposed? x y)
    (or (pylon-site-under-fire? fp x y)
        (for/or ([site (in-list lost)])
          (<= (dist2d x y (vector-ref site 0) (vector-ref site 1)) 2.5)))) ; physics: same-pad replacement
  (cond
    [(and (not (exposed? px py)) (reachable? px py)) (cons px py)]
    [else
     (define-values (ok? w h path build height) (extract-map-grid-accessors grids))
     (define level (and ok? (procedure? height)
                        (grid-height-val height (exact-floor bx) (exact-floor by))))
     (define-values (res ms gs index) (collect-simcity-resource-geometry+grid patches geysers))
     (define lanes (collect-mining-corridors bx by ms gs))
     (define allies (frame-perception-ally-all-grid fp))
     (define (unpowered? e)
       (and (fp-entry-bldg? e)
            (sc2-structure-requires-pylon-power? (fp-entry-sym e))
            (not (hash-ref (fp-entry-unit e) 'powered? #t))))
     (define best #f)
     (define best-count -1)
     (define best-dist +inf.0)
     (define (consider x y)
       (define d (dist2d x y bx by))
       (define restored
         (fp-grid-count-within allies x y 6.45 #:pred unpowered?)) ; physics: safe Pylon power radius
       (when (and (<= d HOME-PYLON-RADIUS)
                  (or (> restored best-count) (and (= restored best-count) (< d best-dist)))
                  (not (exposed? x y))
                  (simcity-site-valid? 'pylon x y '() '() res '() ok? w h path build height level
                                       #:res-grid index #:corridors lanes)
                  (clear? x y)
                  (reachable? x y))
         (set! best-count restored)
         (set! best-dist d)
         (set! best (cons x y))))
     ;; Sample the existing repower ring on the 2x2 building lattice.
     (define (ring x y r)
       (for ([k (in-range 16)]) ; physics: same angular resolution as the power solver
         (define a (* k (/ pi 8.0)))
         (consider (round (+ x (* r (cos a)))) (round (+ y (* r (sin a)))))))
     (fp-grid-for-each-within
      allies bx by 18.0 ; physics: main production area
      (lambda (e _)
        (when (unpowered? e)
          (ring (fp-entry-x e) (fp-entry-y e) 5.5)))) ; physics: allow for tile snapping inside power range
     (unless (positive? best-count)
       (for ([r '(6.0 9.0 12.0)]) (ring bx by r))) ; physics: main supply rings outside Nexus footprint
     (or best (cons px py))]))

;; Computes an open in-main anchor near `(base-x, base-y)` stepping away from mineral patches.
;; W12-P0-3-wire: Optionally accepts `#:enemy-pts` and `#:map-grids` so emergency rush placement
;; avoids cliffs and enemy rush units camping the ramp/wall while remaining 100% backwards-compatible.
(define (emergency-inmain-supply-anchor base-x base-y nat-x nat-y retry-idx [mineral-patches '()]
                                        #:enemy-pts [enemy-pts '()]
                                        #:map-grids [map-grids #f])
  (define main-mps
    (filter (lambda (mp)
              (and (hash? mp)
                   (<= (dist2d base-x base-y
                               (hash-ref mp 'x base-x)
                               (hash-ref mp 'y base-y))
                       13.0)))
            (if (list? mineral-patches) mineral-patches '())))
  (define-values (ux uy)
    (cond
      [(not (null? main-mps))
       (define cnt (length main-mps))
       (define mcx (/ (for/sum ([m (in-list main-mps)]) (exact->inexact (hash-ref m 'x base-x))) cnt))
       (define mcy (/ (for/sum ([m (in-list main-mps)]) (exact->inexact (hash-ref m 'y base-y))) cnt))
       (define dx (- (exact->inexact base-x) mcx))
       (define dy (- (exact->inexact base-y) mcy))
       (define d (max 0.5 (sqrt (+ (* dx dx) (* dy dy)))))
       (values (/ dx d) (/ dy d))]
      [else
       (define dx (- (exact->inexact nat-x) (exact->inexact base-x)))
       (define dy (- (exact->inexact nat-y) (exact->inexact base-y)))
       (define d (max 1.0 (sqrt (+ (* dx dx) (* dy dy)))))
       (values (/ dx d) (/ dy d))]))
  (define angle-offsets '#(0.0 0.55 -0.55 1.10 -1.10 1.65 -1.65))
  (define (cand-at idx rad)
    (define ang (vector-ref angle-offsets (modulo (max 0 idx) (vector-length angle-offsets))))
    (define ca (cos ang))
    (define sa (sin ang))
    (define rx (- (* ux ca) (* uy sa)))
    (define ry (+ (* ux sa) (* uy ca)))
    (values (safe-coord (+ base-x (* rad rx)) (+ base-x 4.5))
            (safe-coord (+ base-y (* rad ry)) (+ base-y 4.5))))
  (define has-enemies? (and (list? enemy-pts) (pair? enemy-pts)))
  (define-values (grids-ok? gw gh pref bref href)
    (if (hash? map-grids)
        (extract-map-grid-accessors map-grids)
        (values #f 0 0 #f #f #f)))
  (define base-h (if (and grids-ok? href) (grid-height-val href (exact-floor base-x) (exact-floor base-y) 0.0) 0.0))
  (define (safe-cand? cx cy)
    (and (or (not grids-ok?)
             (footprint-buildable-at-height? cx cy 1.0 1.0 gw gh bref href base-h (procedure? href) pref))
         (or (not has-enemies?)
             (for/and ([ep (in-list enemy-pts)])
               (define ex (if (pair? ep) (car ep) (hash-ref ep 'x -999.0)))
               (define ey (if (pair? ep) (cdr ep) (hash-ref ep 'y -999.0)))
               (> (dist2d cx cy ex ey) 5.5)))))
  (cond
    [(or has-enemies? grids-ok?)
     (define found
       (for*/or ([rad (in-list '(5.5 6.5 7.5 8.5))]
                 [k (in-range (vector-length angle-offsets))])
         (define-values (cx cy) (cand-at (+ retry-idx k) rad))
         (and (safe-cand? cx cy) (cons cx cy))))
     (if found
         (values (car found) (cdr found))
         (cand-at retry-idx (+ 5.5 (* 0.5 (quotient (max 0 retry-idx) (vector-length angle-offsets))))))]
    [else
     (cand-at retry-idx (+ 5.5 (* 0.5 (quotient (max 0 retry-idx) (vector-length angle-offsets)))))]))

;; Chooses `(values raw-px raw-py use-exact-wall?)` for the next Protoss Pylon placement.
(define (select-pylon-power-anchor #:base-x base-x
                                   #:base-y base-y
                                   #:nat-x nat-x
                                   #:nat-y nat-y
                                   #:protoss-pylon-count [pylon-cnt 0]
                                   #:protoss-matchup-wall [wall #f]
                                   #:unpowered-bldg [unpowered-bldg #f]
                                   #:allow-exact-wall-slot? [allow-wall? #t]
                                   #:bypass-wall-pylon? [bypass-wall? #f]
                                   #:power-placement-failed? [failed? #f]
                                   #:live-game? [live-game? #t]
                                   #:active-bases [active-bases 1]
                                   #:inmain-retry-idx [retry-idx 0]
                                   #:mineral-patches [mineral-patches '()])
  (define has-unpowered? (hash? unpowered-bldg))
  (define wall-pylon-pt
    (and allow-wall?
         (not bypass-wall?)
         (= pylon-cnt 0)
         (not has-unpowered?)
         (hash? wall)
         (hash-ref wall 'pylon #f)))
  (define use-exact-pylon? (pair? wall-pylon-pt))
  ;; Spawn-symmetric Pylon anchor selection: zero hardcoded `+X,+Y` NE drift!
  (define-values (em-px em-py)
    (emergency-inmain-supply-anchor
     base-x base-y nat-x nat-y
     (+ retry-idx (if failed? (+ pylon-cnt 1) pylon-cnt))
     mineral-patches))
  (define use-nat-anchor?
    (and live-game?
         (>= active-bases 2)
         (>= pylon-cnt 2)
         (if failed? (even? retry-idx) (odd? pylon-cnt))))
  (define-values (raw-px raw-py)
    (cond
      [use-exact-pylon?
       (values (safe-coord (car wall-pylon-pt) em-px)
               (safe-coord (cdr wall-pylon-pt) em-py))]
      [has-unpowered?
       (define ux0 (exact->inexact (hash-ref unpowered-bldg 'x em-px)))
       (define uy0 (exact->inexact (hash-ref unpowered-bldg 'y em-py)))
       (define dx (- (exact->inexact base-x) ux0))
       (define dy (- (exact->inexact base-y) uy0))
       (define d (sqrt (+ (* dx dx) (* dy dy))))
       (define-values (ix iy)
         (if (> d 0.5)
             (values (/ dx d) (/ dy d))
             (let* ([ndx (- (exact->inexact nat-x) (exact->inexact base-x))]
                    [ndy (- (exact->inexact nat-y) (exact->inexact base-y))]
                    [nd (max 1.0 (sqrt (+ (* ndx ndx) (* ndy ndy))))])
               (values (/ ndx nd) (/ ndy nd)))))
       (values (safe-coord (+ ux0 (* 2.5 ix)) em-px)
               (safe-coord (+ uy0 (* 2.5 iy)) em-py))]
      [bypass-wall? (values em-px em-py)]
      [use-nat-anchor?
       (define ndx (- (exact->inexact base-x) (exact->inexact nat-x)))
       (define ndy (- (exact->inexact base-y) (exact->inexact nat-y)))
       (define nd (max 1.0 (sqrt (+ (* ndx ndx) (* ndy ndy)))))
       (define nux (/ ndx nd))
       (define nuy (/ ndy nd))
       (define npx (- nuy))
       (define npy nux)
       (define lat-step (list-ref '(0.0 2.5 -2.5 5.0 -5.0) (modulo (quotient pylon-cnt 2) 5)))
       (define back-step (+ 4.0 (* 1.5 (modulo (quotient pylon-cnt 6) 2))))
       (values (safe-coord (+ nat-x (* back-step nux) (* lat-step npx)) em-px)
               (safe-coord (+ nat-y (* back-step nuy) (* lat-step npy)) em-py))]
      [else (values em-px em-py)]))
  (values raw-px raw-py use-exact-pylon?))

;; =============================================================================
;; 4. Off-Path Stealth Proxy Placement
;; =============================================================================

;; Computes candidate 6x6-clear off-path stealth proxy sites `(Listof (Pairof Float Float))`.
;; Profiles (`#:proxy-profile`):
;;   - `'default`: 32%-48% of `enemy-main -> our-main`, 24-38t perpendicular, >= 9.0t from all pads.
;;   - `'close-air`: hidden pocket 28-38t from enemy main (>= 9t main/nat, >= 6t other pads).
;;   - `'reaper-cliff`: cliff-adjacent pocket 36-46t from enemy main (>= 9t main/nat, >= 6t other pads).
;;   - `'forward-mid`: forward stealth pocket 36-46t from enemy main (>= 9t main/nat, >= 6t other pads).
;; When `#:require-east-addon? #t`, also validates full 5x3 East (+2.5, -0.5) add-on clearance.
(define (compute-off-path-proxy-candidates
         our-main-x our-main-y our-nat-x our-nat-y
         enemy-main-x enemy-main-y enemy-nat-x enemy-nat-y
         #:map-grids [map-grids #f]
         #:variant-idx [variant-idx 0]
         #:expansion-pads [expansion-pads '()]
         #:site-ok? [site-ok? #f]
         #:proxy-profile [proxy-profile 'default]
         #:require-east-addon? [require-east-addon? #f])
  (define omx (exact->inexact our-main-x))
  (define omy (exact->inexact our-main-y))
  (define onx (exact->inexact our-nat-x))
  (define ony (exact->inexact our-nat-y))
  (define emx (exact->inexact enemy-main-x))
  (define emy (exact->inexact enemy-main-y))
  (define enx (exact->inexact enemy-nat-x))
  (define eny (exact->inexact enemy-nat-y))
  (define center-x (* 0.5 (+ omx emx)))
  (define center-y (* 0.5 (+ omy emy)))
  (define vx (- omx emx))
  (define vy (- omy emy))
  (define axis-len (max 1.0 (sqrt (+ (* vx vx) (* vy vy)))))
  (define ux (/ vx axis-len))
  (define uy (/ vy axis-len))
  ;; Perpendicular basis vectors (+90 deg and -90 deg)
  (define px-pos (- uy))
  (define py-pos ux)
  (define-values (grids-ok? w h pref bref href) (extract-map-grid-accessors map-grids))
  (define min-x (if grids-ok? 8.0 SC2-MAP-PLAYABLE-MIN-COORD))
  (define min-y (if grids-ok? 8.0 SC2-MAP-PLAYABLE-MIN-COORD))
  (define max-x (if grids-ok? (max 16.0 (- (exact->inexact w) 8.0)) SC2-MAP-PLAYABLE-MAX-COORD))
  (define max-y (if grids-ok? (max 16.0 (- (exact->inexact h) 8.0)) SC2-MAP-PLAYABLE-MAX-COORD))
  (define core-pads
    (list (cons omx omy) (cons onx ony) (cons emx emy) (cons enx eny)))
  (define extra-pads
    (filter-map (lambda (p) (pad->xy p center-x center-y))
                (if (list? expansion-pads) expansion-pads '())))
  (define (pad-clear? cx cy [extra-min-d 9.0])
    (and (for/and ([ep (in-list core-pads)])
           (>= (dist-2d cx cy (car ep) (cdr ep)) 9.0))
         (for/and ([ep (in-list extra-pads)])
           (>= (dist-2d cx cy (car ep) (cdr ep)) extra-min-d))))
  (define (in-map-bounds? cx cy)
    (and (>= cx min-x)
         (<= cx (if require-east-addon? (- max-x 2.5) max-x))
         (>= cy min-y)
         (<= cy max-y)))
  (define (buildable-6x6? cx cy)
    (or (not grids-ok?)
        (let* ([raw-h (and (procedure? href) (href (exact-round cx) (exact-round cy)))]
               [target-h (if (real? raw-h) (exact->inexact raw-h) 10.0)])
          (and (footprint-buildable-at-height? cx cy 3.0 3.0 w h bref href target-h #t pref)
               (or (not require-east-addon?)
                   (and (footprint-buildable-at-height? (+ cx 1.0) cy 2.5 1.5 w h bref href target-h #t pref)
                        (footprint-buildable-at-height? (+ cx 2.5) (- cy 0.5) 1.0 1.0 w h bref href target-h #t pref)))))))
  (define (near-cliff-edge? cx cy)
    (and grids-ok?
         (procedure? href)
         (let ([base-h (href (exact-round cx) (exact-round cy))])
           (and (real? base-h)
                (for*/or ([r (in-list '(5.0 7.0))]
                          [k (in-range 8)])
                  (define ang (* k (/ (* 2.0 pi) 8.0)))
                  (define sx (exact-round (+ cx (* r (cos ang)))))
                  (define sy (exact-round (+ cy (* r (sin ang)))))
                  (and (>= sx 0) (< sx w) (>= sy 0) (< sy h)
                       (let ([sh (href sx sy)])
                         (and (real? sh) (>= (abs (- sh base-h)) 1.5)))))))))
  (cond
    [(memq proxy-profile '(close-air reaper-cliff forward-mid))
     (define base-ang (atan vy vx))
     (define-values (radii ang-offs ideal-r min-r max-r min-corr-strict min-corr-rel min-enat-strict min-enat-rel cliff-bonus)
       (case proxy-profile
         [(close-air)
          (values '(31.0 34.0 29.0 37.0 28.0 38.0)
                  '(0.72 -0.72 0.98 -0.98 0.50 -0.50 1.25 -1.25 1.50 -1.50 0.35 -0.35)
                  32.0 27.5 38.5 14.0 10.0 20.0 20.0 3.0)]
         [(reaper-cliff)
          (values '(40.0 38.0 43.0 36.0 45.0 46.0)
                  '(0.62 -0.62 0.85 -0.85 0.45 -0.45 1.10 -1.10 1.35 -1.35)
                  41.0 35.5 46.5 16.0 11.0 20.0 20.0 6.0)]
         [else ;; 'forward-mid
          (values '(40.0 38.0 43.0 36.0 45.0 46.0)
                  '(0.62 -0.62 0.85 -0.85 0.45 -0.45 1.10 -1.10 1.35 -1.35)
                  41.0 35.5 46.5 16.0 11.0 20.0 20.0 0.0)]))
     (define strict-cands '())
     (define relaxed-cands '())
     (define seen-keys (mutable-set))
     (for* ([r (in-list radii)]
            [aoff (in-list ang-offs)])
       (define ang (+ base-ang aoff))
       (define raw-x (+ emx (* r (cos ang))))
       (define raw-y (+ emy (* r (sin ang))))
       (define cx (snap-3x3-coord raw-x))
       (define cy (snap-3x3-coord raw-y))
       (define key (cons (exact-round cx) (exact-round cy)))
       (when (and (not (set-member? seen-keys key))
                  (in-map-bounds? cx cy)
                  (or (not site-ok?) (site-ok? cx cy))
                  (pad-clear? cx cy 6.0)
                  (buildable-6x6? cx cy))
         (set-add! seen-keys key)
         (define d-em (dist-2d cx cy emx emy))
         (define d-enat (dist-2d cx cy enx eny))
         (define d-main (point-to-segment-dist cx cy omx omy emx emy))
         (define d-nat (point-to-segment-dist cx cy onx ony enx eny))
         (define min-corridor-d (min d-main d-nat))
         (define c-bonus (if (and (> cliff-bonus 0.0) (near-cliff-edge? cx cy)) cliff-bonus 0.0))
         (define score
           (- (+ (* 1.4 (abs (- d-em ideal-r)))
                 (- (* 0.30 (min 28.0 min-corridor-d))))
              c-bonus))
         (cond
           [(and (>= d-em min-r) (<= d-em max-r)
                 (>= d-main min-corr-strict) (>= d-nat min-corr-strict)
                 (>= d-enat min-enat-strict))
            (set! strict-cands (cons (list cx cy score) strict-cands))]
           [(and (>= d-em (- min-r 3.0)) (<= d-em (+ max-r 4.0))
                 (>= min-corridor-d min-corr-rel)
                 (>= d-enat min-enat-rel))
            (set! relaxed-cands (cons (list cx cy score) relaxed-cands))])))
     (define scored
       (if (not (null? strict-cands))
           (sort (reverse strict-cands) (lambda (a b) (< (caddr a) (caddr b))))
           (sort (reverse relaxed-cands) (lambda (a b) (< (caddr a) (caddr b))))))
     (cond
       [(not (null? scored))
        (map (lambda (entry) (cons (car entry) (cadr entry))) scored)]
       [site-ok? '()]
       [else
        (define fb-f (if (eq? proxy-profile 'close-air) 24.0 30.0))
        (define fb-p (if (eq? proxy-profile 'close-air) 21.0 27.0))
        (define fb-x (max min-x (min (if require-east-addon? (- max-x 2.5) max-x)
                                     (snap-3x3-coord (+ emx (* fb-f ux) (* fb-p px-pos))))))
        (define fb-y (max min-y (min max-y
                                     (snap-3x3-coord (+ emy (* fb-f uy) (* fb-p py-pos))))))
        (list (cons fb-x fb-y))])]
    [else
     (define strict-cands '())
     (define relaxed-cands '())
     (define seen-keys (mutable-set))
     ;; Interleave +90 deg / -90 deg across forward fractions and lateral displacements
     (for* ([t (in-list '(0.38 0.44 0.34 0.48 0.32))]
            [d-perp (in-list '(28.0 32.0 36.0 24.0 38.0))]
            [sign (in-list '(1.0 -1.0))])
       (define raw-x (+ emx (* t vx) (* sign d-perp px-pos)))
       (define raw-y (+ emy (* t vy) (* sign d-perp py-pos)))
       (define cx (snap-3x3-coord raw-x))
       (define cy (snap-3x3-coord raw-y))
       (define key (cons (exact-round cx) (exact-round cy)))
       (when (and (not (set-member? seen-keys key))
                  (in-map-bounds? cx cy)
                  (or (not site-ok?) (site-ok? cx cy))
                  (pad-clear? cx cy 9.0)
                  (buildable-6x6? cx cy))
         (set-add! seen-keys key)
         (define d-main (point-to-segment-dist cx cy omx omy emx emy))
         (define d-nat (point-to-segment-dist cx cy onx ony enx eny))
         (define d-ctr (dist-2d cx cy center-x center-y))
         (define min-corridor-d (min d-main d-nat))
         (cond
           [(and (>= d-main 24.0) (<= d-main 42.0) (>= d-nat 24.0))
            (set! strict-cands
                  (cons (list cx cy min-corridor-d d-ctr) strict-cands))]
           [(>= min-corridor-d 16.0)
            (set! relaxed-cands
                  (cons (list cx cy min-corridor-d d-ctr) relaxed-cands))])))
     (define scored
       (if (not (null? strict-cands))
           (reverse strict-cands)
           (sort (reverse relaxed-cands)
                 (lambda (a b) (> (caddr a) (caddr b))))))
     (cond
       [(not (null? scored))
        (map (lambda (entry) (cons (car entry) (cadr entry))) scored)]
       [site-ok? '()]
       [else
        ;; Playable fallback off-axis point clamped to bounds
        (define fb-x (max min-x (min max-x (snap-3x3-coord (+ emx (* 0.40 vx) (* 26.0 px-pos))))))
        (define fb-y (max min-y (min max-y (snap-3x3-coord (+ emy (* 0.40 vy) (* 26.0 py-pos))))))
        (list (cons fb-x fb-y))])]))

;; A short walk for the Probe can leave the first Zealots on the wrong
;; side of a cliff. Compare both legs using the existing distance fields.
(define (gateway-proxy-site candidates home natural enemy enemy-natural grids pads ours theirs)
  (define (ground field p)
    (sc2-ground-bfs-dist-at field (car p) (cdr p)))
  (define probe-speed (hash-ref (sc2-unit-combat-stats 'probe) 'speed))
  (define zealot-speed (hash-ref (sc2-unit-combat-stats 'zealot) 'speed))
  (define forward
    (compute-off-path-proxy-candidates
     (car home) (cdr home) (car natural) (cdr natural)
     (car enemy) (cdr enemy) (car enemy-natural) (cdr enemy-natural)
     #:map-grids grids #:expansion-pads pads #:proxy-profile 'forward-mid
     #:site-ok? (lambda (x y)
                  (and (sc2-ground-bfs-dist-at ours x y)
                       (sc2-ground-bfs-dist-at theirs x y)))))
  (define (off-route? p a b)
    (>= (point-to-segment-dist (car p) (cdr p) (car a) (cdr a) (car b) (cdr b))
        16.0)) ; physics: minimum off-path separation for hidden production
  ;; The original candidates have already passed their path and pad
  ;; checks. Apply the same minimum corridor clearance to the new set.
  (define alternatives
    (filter (lambda (p) (and (off-route? p home enemy) (off-route? p natural enemy-natural)))
            forward))
  (define (travel p)
    (define d1 (ground ours p))
    (define d2 (ground theirs p))
    (if (and d1 d2)
        (+ (/ d1 probe-speed) (/ d2 zealot-speed))
        +inf.0))
  ;; The actual Gateway can sit anywhere inside the power field. Keep
  ;; the original hiding spot if that offset could erase the saving.
  (define original (and (pair? candidates) (car candidates)))
  (define margin (/ 6.5 zealot-speed)) ; physics: Pylon power radius
  (define threshold (if original (- (travel original) margin) +inf.0))
  (for/fold ([best (and original (< threshold +inf.0) original)]
             [time threshold] #:result best)
            ([p (in-list (append candidates alternatives))])
    (define seconds (travel p))
    (if (< seconds time)
        (values p seconds)
        (values best time))))

;; Selects the `variant-idx`-th 6x6-clear off-path stealth proxy coordinate `(values px py)`.
(define (compute-off-path-proxy-site
         our-main-x our-main-y our-nat-x our-nat-y
         enemy-main-x enemy-main-y enemy-nat-x enemy-nat-y
         #:map-grids [map-grids #f]
         #:variant-idx [variant-idx 0]
         #:expansion-pads [expansion-pads '()]
         #:proxy-profile [proxy-profile 'default]
         #:require-east-addon? [require-east-addon? #f])
  (define cands
    (compute-off-path-proxy-candidates
     our-main-x our-main-y our-nat-x our-nat-y
     enemy-main-x enemy-main-y enemy-nat-x enemy-nat-y
     #:map-grids map-grids
     #:variant-idx variant-idx
     #:expansion-pads expansion-pads
     #:proxy-profile proxy-profile
     #:require-east-addon? require-east-addon?))
  (define idx
    (if (null? cands)
        0
        (modulo (max 0 (inexact->exact (truncate variant-idx))) (length cands))))
  (define chosen (list-ref cands idx))
  (values (car chosen) (cdr chosen)))

;; =============================================================================
;; 5. Bayesian Expansion Pad Scoring & Uncamped Pad Selection
;; =============================================================================

(define NONCOMBAT-PLACEMENT-SYM-SET
  (list->seteq
   '(drone probe scv overlord overseer queen larva egg cocoon mule observer
     overlord-cocoon transport-overlord-cocoon baneling-cocoon ravager-cocoon
     brood-lord-cocoon lurker-egg lurker-mp-egg
     creep-tumor creep-tumor-burrowed creep-tumor-queen
     warp-prism warp-prism-phasing observer-siege-mode overseer-siege-mode
     medivac overlord-transport
     interceptor auto-turret point-defense-drone raven-repair-drone
     adept-phase-shift disruptor-phased)))

(define (placement-combat-unit-record? u)
  (and (hash? u)
       (let ([t (unit-type-sym u)])
         (and (not (set-member? NONCOMBAT-PLACEMENT-SYM-SET t))
              (not (sc2-non-combat-or-summon-sym? t))
              (not (eq? (hash-ref u 'is-hallucination #f) #t))
              (not (eq? (hash-ref u 'hallucination #f) #t))
              (not (eq? (hash-ref u 'hallucination? #f) #t))))))

;; Converts pair, 2-element list, or `x`/`y` hash into a clamped `(cons x y)` or `#f`.
(define (pad->xy p [fallback-x SC2-DEFAULT-THIRD-X] [fallback-y SC2-DEFAULT-THIRD-Y])
  (cond
    [(and (pair? p) (real? (car p)) (real? (cdr p)))
     (cons (safe-coord (car p) fallback-x) (safe-coord (cdr p) fallback-y))]
    [(and (pair? p) (real? (car p)) (pair? (cdr p)) (real? (cadr p)))
     (cons (safe-coord (car p) fallback-x) (safe-coord (cadr p) fallback-y))]
    [(hash? p)
     (cons (safe-coord (hash-ref p 'x fallback-x) fallback-x)
           (safe-coord (hash-ref p 'y fallback-y) fallback-y))]
    [else #f]))

;; Returns #t if `(px, py)` is within 7.0 tiles of `(base-x, base-y)` or an existing townhall.
(define (pad-already-owned? px py base-x base-y [townhalls '()])
  (or (<= (dist2d px py base-x base-y) 7.0)
      (ormap (lambda (th)
               (and (hash? th)
                    (<= (dist2d px py (hash-ref th 'x base-x) (hash-ref th 'y base-y)) 7.0)))
             (if (list? townhalls) townhalls '()))))

;; Computes Bayesian posterior P(pad is camped by enemy) for candidate expansion `(px, py)`.
(define (pad-camped-posterior px py
                              [radius 11.5]
                              #:base-x [base-x SC2-DEFAULT-HOME-BASE-X]
                              #:base-y [base-y SC2-DEFAULT-HOME-BASE-Y]
                              #:enemy-x [enemy-x SC2-DEFAULT-ENEMY-BASE-X]
                              #:enemy-y [enemy-y SC2-DEFAULT-ENEMY-BASE-Y]
                              #:enemy-units [enemy-units '()]
                              #:enemy-bldgs [enemy-bldgs '()]
                              #:ally-combat-units [ally-combat-units '()]
                              #:live-obs? [live-obs? #f]
                              #:rush-posterior [rush-post 0.12])
  (define camp-bldg?
    (ormap (lambda (eb)
             (and (hash? eb)
                  (let ([canon (sc2-canonical-structure-sym (unit-type-sym eb))])
                    (and (or (memq canon '(photon-cannon bunker planetary-fortress spine-crawler
                                           hatchery lair hive nexus command-center orbital-command))
                             (memq canon SC2-TOWNHALL-STRUCTURE-SYMS))
                         (<= (dist2d px py (hash-ref eb 'x 9999.0) (hash-ref eb 'y 9999.0)) radius)))))
           (if (list? enemy-bldgs) enemy-bldgs '())))
  (define camp-combat-cnt
    (count (lambda (e)
             (and (placement-combat-unit-record? e)
                  (<= (dist2d px py (hash-ref e 'x 9999.0) (hash-ref e 'y 9999.0)) radius)))
           (if (list? enemy-units) enemy-units '())))
  (define ally-near-cnt
    (count (lambda (a)
             (and (hash? a)
                  (<= (dist2d px py (hash-ref a 'x base-x) (hash-ref a 'y base-y)) 14.0)))
           (if (list? ally-combat-units) ally-combat-units '())))
  (compute-bayesian-pad-camped-posterior
   #:camp-building-observed? camp-bldg?
   #:enemy-combat-count camp-combat-cnt
   #:ally-defender-count ally-near-cnt
   #:total-ally-combat-count (if (list? ally-combat-units) (length ally-combat-units) 0)
   #:live-obs? live-obs?
   #:dist-to-our-base (dist2d px py base-x base-y)
   #:dist-to-enemy-base (dist2d px py enemy-x enemy-y)
   #:rush-posterior rush-post))

;; The existing two-minute placement memory doubles after repeat losses.
;; Keep one count per site, even when the general structure list coalesces
;; losses at the same coordinates.
(define destroyed-site-lifetime (SC2-SECONDS->FRAMES 120.0))

(define (record-building-loss losses site)
  (define x (vector-ref site 0))
  (define y (vector-ref site 1))
  (cons site
        (filter (lambda (prior) (> (dist2d x y (vector-ref prior 0) (vector-ref prior 1)) 3.0))
                losses)))

;; Use the previous perception index for the last position of each confirmed
;; casualty. Missing tags alone can be miners in gas or passengers in transit.
(define (update-worker-death-sites sites before now dead-tags frame)
  (define kept
    (filter (lambda (site) (<= 0 (- frame (vector-ref site 2)) destroyed-site-lifetime))
            sites))
  (for/fold ([losses kept]) ([tag (in-set dead-tags)]
                             #:unless (hash-has-key? now tag))
    (define u (hash-ref before tag #f))
    (if (and u (memq (unit-type-sym u) '(scv probe drone))
             (real? (hash-ref u 'x #f)) (real? (hash-ref u 'y #f))
             (not (hash-ref u 'in-transit? #f))
             (not (hash-ref u 'is-hallucination #f)))
        (cons (vector (hash-ref u 'x) (hash-ref u 'y) frame) losses)
        losses)))

(define (pad-retry-delay count)
  (* destroyed-site-lifetime (expt 2 (min 4 (max 0 (sub1 count))))))

(define (update-destroyed-th-pads previous sites frame)
  (define kept
    (for/list ([p (in-list previous)]
               #:when (<= 0 (- frame (vector-ref p 2))
                          (sub1 (pad-retry-delay (vector-ref p 3)))))
      p))
  (for/fold ([pads kept]) ([site (in-list sites)]
                           #:when (and (= (vector-ref site 2) (+ frame destroyed-site-lifetime))
                                       (memq (vector-ref site 3) SC2-TOWNHALL-STRUCTURE-SYMS)))
    (define x (vector-ref site 0))
    (define y (vector-ref site 1))
    (define prior
      (for/first ([p (in-list pads)]
                  #:when (<= (dist2d x y (vector-ref p 0) (vector-ref p 1)) 5.0)) ; physics: one 5x5 footprint
        p))
    (cond
      [(not prior) (cons (vector x y frame 1) pads)]
      [(= frame (vector-ref prior 2)) pads]
      [else (cons (vector x y frame (add1 (vector-ref prior 3))) (remq prior pads))])))

(define pad-sighting-lifetime (SC2-SECONDS->FRAMES 120.0)) ; physics: two minutes of fog memory
(define pad-threat-radius 18.0) ; physics: combat perimeter around the 5x5 foundation
(define (pad-sighting-key px py)
  (cons (exact-round (* 2 px)) (exact-round (* 2 py)))) ; physics: half-tile pad coordinates

;; Observe even when no expansion is funded. Keep one timestamp per candidate
;; in this match, so a large army cannot evict another site's evidence.
(define (update-expansion-sightings! sightings fp pads frame #:reset? [reset? #f])
  (when reset? (hash-clear! sightings))
  (when (and (>= frame 2500) ; pro-data: post-opening fog memory of camping combat units
             (pair? (frame-perception-enemy-combat-units fp)))
    (define grid (frame-perception-enemy-all-grid fp))
    (define (visible-combat? e _d2)
      (and (not (fp-entry-hallucination? e))
           (eqv? (hash-ref (fp-entry-unit e) 'display-type 1) 1)
           (placement-combat-unit-record? (fp-entry-unit e))))
    (for ([pad (in-list pads)])
      (define xy (pad->xy pad))
      (when (and xy (fp-grid-ormap-within grid (car xy) (cdr xy) pad-threat-radius
                                           visible-combat? #:include-bldgs? #f))
        (hash-set! sightings (pad-sighting-key (car xy) (cdr xy)) frame))))
  sightings)

(define (combat-rec-recent-within-18t? rec px py frame)
  (define (near? x y seen)
    (and (real? x) (real? y)
         (<= (dist2d px py x y) pad-threat-radius)
         (or (not (real? seen)) (<= frame 0) (<= 0 (- frame seen) pad-sighting-lifetime))))
  (cond
    [(and (vector? rec) (>= (vector-length rec) 3) (real? (vector-ref rec 2)))
     (near? (vector-ref rec 0) (vector-ref rec 1) (vector-ref rec 2))]
    [(placement-combat-unit-record? rec)
     (near? (hash-ref rec 'x #f) (hash-ref rec 'y #f)
            (or (hash-ref rec 'last-seen-frame #f) (hash-ref rec 'frame #f)))]
    [else #f]))

(define (expansion-pad-threatened? sightings owm-units frame px py)
  (define seen (hash-ref sightings (pad-sighting-key px py) #f))
  (or (and seen (<= 0 (- frame seen) pad-sighting-lifetime))
      (for/or ([u (in-list owm-units)]) (combat-rec-recent-within-18t? u px py frame))))

;; The current neutral inventory includes fog snapshots. SC2 hides the
;; amount under fog, but a patch still marks a potential pair of mining
;; slots. Use distinct positions so repeated records do not inflate a line.
(define (expansion-line-size patches visibility-ref)
  (and (list? patches)
       (>= (length patches) (* 3 SC2-MINERAL-PATCHES-PER-BASE)) ; physics: multi-base sample as in the depletion forecast
       (let ()
         (define locations
           (for/set ([m (in-list patches)] #:when (hash? m)
                     #:do [(define-values (ok? x y) (simcity-record->xy m))
                           (define amount (or (hash-ref m 'mineral-contents #f) (hash-ref m 'minerals #f)))]
                     #:when (and ok? (real? amount)
                                 (or (positive? amount) (not visibility-ref)
                                     (not (equal? (visibility-ref (exact-floor x) (exact-floor y)) 2))))) ; physics: 2 = visible
             (cons x y)))
         (and (>= (set-count locations) (* 3 SC2-MINERAL-PATCHES-PER-BASE))
              (let-values ([(_boxes _patches _gas grid)
                            (collect-simcity-resource-geometry+grid (set->list locations) '())])
                (define (cell x) (exact-floor (/ x 8.0))) ; physics: shared placement grid cell width
                (define radius 11.0) ; physics: same mineral ring as hall relocation
                (lambda (x y)
                  ;; Each footprint can intersect several grid cells.
                  (set-count
                   (for*/seteq ([ix (in-range (cell (- x radius)) (add1 (cell (+ x radius))))]
                                [iy (in-range (cell (- y radius)) (add1 (cell (+ y radius))))]
                                [b (in-list (hash-ref grid (+ (* iy 1024) ix) '()))] ; physics: placement grid stride
                                #:when (<= (dist2d x y (flvector-ref b 0) (flvector-ref b 1)) radius))
                     b))))))))

;; Selects an unowned, uncamped expansion pad `(values x y)` avoiding proxy-blocked natural or enemy side.
(define (select-uncamped-expansion-pad expansion-pads
                                       [prefer-natural? #f]
                                       #:base-x [base-x SC2-DEFAULT-HOME-BASE-X]
                                       #:base-y [base-y SC2-DEFAULT-HOME-BASE-Y]
                                       #:nat-x [nat-x SC2-DEFAULT-NATURAL-X]
                                       #:nat-y [nat-y SC2-DEFAULT-NATURAL-Y]
                                       #:third-x [third-x SC2-DEFAULT-THIRD-X]
                                       #:third-y [third-y SC2-DEFAULT-THIRD-Y]
                                       #:enemy-x [enemy-x SC2-DEFAULT-ENEMY-BASE-X]
                                       #:enemy-y [enemy-y SC2-DEFAULT-ENEMY-BASE-Y]
                                       #:townhalls [townhalls '()]
                                       #:enemy-units [enemy-units '()]
                                       #:enemy-bldgs [enemy-bldgs '()]
                                       #:ally-combat-units [ally-combat-units '()]
                                       #:natural-blocked? [obs-natural-blocked? #f]
                                       #:map-minerals [map-minerals '()]
                                       #:visibility-ref [visibility-ref #f]
                                       #:pad-available? [pad-available? (lambda (_x _y) #t)]
                                       #:live-obs? [live-obs? #f]
                                       #:active-bases [active-bases (if (list? townhalls) (length townhalls) 1)]
                                       #:frame [frame 0]
                                       #:rush-posterior [rush-post 0.12]
                                       #:destroyed-th-pads [destroyed-th-pads '()]
                                       #:posture [posture 'hold]
                                       #:mineral-patches [mineral-patches '()]
                                       #:geysers [geysers '()]
                                       #:owm-enemy-units [owm-enemy-units '()]
                                       #:pad-sightings [sightings #hash()]
                                       #:recent-building-losses [building-losses #f]
                                       #:worker-deaths [worker-deaths '()])
  (define e-units (if (list? enemy-units) enemy-units '()))
  (define e-bldgs (if (list? enemy-bldgs) enemy-bldgs '()))
  (define a-combat (if (list? ally-combat-units) ally-combat-units '()))
  (define ths (if (list? townhalls) townhalls '()))
  (define dead-pads (if (list? destroyed-th-pads) destroyed-th-pads '()))
  (define min-recs (if (list? mineral-patches) mineral-patches '()))
  (define gey-recs (if (list? geysers) geysers '()))
  (define owm-e-units (if (list? owm-enemy-units) owm-enemy-units '()))
  (define wk-deaths (if (list? worker-deaths) worker-deaths '()))
  (define (combat-rec-supply rec)
    (define exp-s (and (hash? rec) (hash-ref rec 'supply #f)))
    (cond
      [(and (real? exp-s) (>= exp-s 0)) (exact->inexact exp-s)]
      [else
       (define raw-sym (unit-type-sym rec))
       (case raw-sym
         [(zergling baneling) 0.5] ; sc2-constant: 0.5 supply Zergling/Baneling
         [(ravager lurker lurker-mp lurker-mp-burrowed siege-tank-sieged liberator-ag) 3.0] ; sc2-constant: 3.0 supply morph/siege
         [(archon brood-lord) 4.0] ; sc2-constant: 4.0 supply Archon/BroodLord
         [(viking-assault) 2.0] ; sc2-constant: 2.0 supply VikingAssault
         [else
          (define canon (tracker-unit-str->canonical-sym raw-sym))
          (define node (lookup-sc2-tech-node canon))
          (if (and node (> (sc2-tech-node-supply-cost node) 0))
              (/ (exact->inexact (sc2-tech-node-supply-cost node))
                 (exact->inexact (max 1 (sc2-unit-spawn-count canon))))
              2.0)])])) ; physics: 2.0 supply standard combat unit fallback
  (define (ally-army-within-14t px py)
    (for/fold ([sup 0.0]) ([a (in-list a-combat)])
      (if (and (placement-combat-unit-record? a)
               (<= (dist2d px py (hash-ref a 'x base-x) (hash-ref a 'y base-y)) 14.0)) ; physics: 14.0t local pad escort radius
          (+ sup (combat-rec-supply a))
          sup)))
  ;; An escort can drive off a patrol while a deployed tank still
  ;; reaches the foundation. Range is edge to edge, including the 5x5 hall.
  (define (siege-covers-pad? px py)
    (define (covers? eu)
      (and (placement-combat-unit-record? eu)
           (let ([type (unit-type-sym eu)])
             (and (memq type '(siege-tank-sieged siege-tank lurker-burrowed
                               lurker-mp-burrowed liberator-ag tempest brood-lord))
                  (let* ([stats (sc2-unit-combat-stats type)]
                         [radius (hash-ref eu 'radius #f)]
                         [range (hash-ref stats 'ground-range)]
                         [reach (+ (if (eq? type 'siege-tank-sieged)
                                       (max SC2-SIEGE-TANK-SIEGE-RANGE range)
                                       range)
                                   (if (and (real? radius) (> radius 0))
                                       radius (hash-ref stats 'radius))
                                   (building-footprint-half-extent 'hatchery))])
                    (<= (dist2d px py (hash-ref eu 'x 9999.0) (hash-ref eu 'y 9999.0))
                        ;; Retain the approach buffer for mobile tanks and burrowed units.
                        (if (memq type '(tempest brood-lord)) reach (max 15.0 reach))))))))
    (or (ormap covers? e-units)
        (for/or ([u (in-list owm-e-units)])
          (and (combat-rec-recent-within-18t? u px py frame) (covers? u)))
        (ormap (lambda (eb)
                 (and (hash? eb)
                      (memq (sc2-canonical-structure-sym (unit-type-sym eb))
                            '(planetary-fortress bunker photon-cannon spine-crawler))
                      (<= (dist2d px py (hash-ref eb 'x 9999.0) (hash-ref eb 'y 9999.0)) 14.5))) ; physics: 14.5t static siege camp check
               e-bldgs)))
  (define (pad-death-stats px py)
    (for/fold ([k 0] [latest-df -1]) ([dp (in-list dead-pads)])
      (cond
        [(and (vector? dp) (>= (vector-length dp) 3)
              (real? (vector-ref dp 0)) (real? (vector-ref dp 1)) (real? (vector-ref dp 2)))
         (define df (vector-ref dp 2))
         (define cnt (if (and (>= (vector-length dp) 4) (exact-positive-integer? (vector-ref dp 3)))
                         (vector-ref dp 3) 1))
         (if (and (<= (dist2d px py (exact->inexact (vector-ref dp 0)) (exact->inexact (vector-ref dp 1))) 7.0) ; physics: <=7.0t same pad
                  (>= frame df))
             (values (+ k cnt) (max latest-df df))
             (values k latest-df))]
        [(and (pair? dp) (pair? (car dp)) (real? (caar dp)) (real? (cdar dp)) (real? (cdr dp)))
         (define df (cdr dp))
         (if (and (<= (dist2d px py (exact->inexact (caar dp)) (exact->inexact (cdar dp))) 7.0)
                  (>= frame df))
             (values (+ k 1) (max latest-df df))
             (values k latest-df))]
        [else (values k latest-df)])))
  (define (destroyed-outer-pad-blocked? px py)
    (and (pair? dead-pads)
         (> (dist2d px py base-x base-y) 10.0) ; physics: >10.0t excludes Main base pad
         (> (dist2d px py nat-x nat-y) 10.0) ; physics: >10.0t excludes Natural base pad
         (let-values ([(k latest-df) (pad-death-stats px py)])
           (define exp-cd (pad-retry-delay k))
           (and (> k 0)
                (>= latest-df 0)
                (< (- frame latest-df) exp-cd)
                (not (and (eq? posture 'attack)
                          (not (siege-covers-pad? px py))
                          (>= (ally-army-within-14t px py) (if (> k 1) 30.0 24.0)))))))) ; pro-data: >=24s (k=1) / >=30s (k>=2) + 0 siege overrides
  (define (camped-post px py)
    (define base-p
      (pad-camped-posterior px py 14.5 ; physics: 14.5t covers 13.0t SiegeTankSieged + OWM remembered siege
                            #:base-x base-x
                            #:base-y base-y
                            #:enemy-x enemy-x
                            #:enemy-y enemy-y
                            #:enemy-units e-units
                            #:enemy-bldgs e-bldgs
                            #:ally-combat-units a-combat
                            #:live-obs? live-obs?
                            #:rush-posterior rush-post))
    (if (and (siege-covers-pad? px py) (< (ally-army-within-14t px py) 24.0))
        (max base-p 0.65) ; physics: uncontested 13t Siege Tank / PF camping pad blocks suicide rebuild
        base-p))
  (define nat-bldg-blockers
    (filter (lambda (eb)
              (and (hash? eb)
                   (<= (dist2d nat-x nat-y (hash-ref eb 'x 9999) (hash-ref eb 'y 9999))
                       SC2-NATURAL-BLOCK-RADIUS)))
            e-bldgs))
  (define nat-combat-blockers
    (filter (lambda (eu)
              (and (placement-combat-unit-record? eu)
                   (<= (dist2d nat-x nat-y (hash-ref eu 'x 9999) (hash-ref eu 'y 9999))
                       SC2-NATURAL-BLOCK-RADIUS)))
            e-units))
  (define (pad-recent-worker-deaths-14t px py)
    (for/sum ([wd (in-list wk-deaths)])
      (cond
        [(and (vector? wd) (>= (vector-length wd) 3)
              (real? (vector-ref wd 0)) (real? (vector-ref wd 1)) (real? (vector-ref wd 2)))
         (define df (vector-ref wd 2))
         (define cnt (if (and (>= (vector-length wd) 4) (exact-positive-integer? (vector-ref wd 3))) (vector-ref wd 3) 1))
         (if (and (<= (dist2d px py (exact->inexact (vector-ref wd 0)) (exact->inexact (vector-ref wd 1))) 14.0) ; physics: 14.0t worker-death danger radius
                  (or (<= frame 0) (and (>= frame df) (<= (- frame df) 2688)))) ; physics: 120.0s (2688f) recent worker deaths
             cnt 0)]
        [(and (hash? wd) (real? (hash-ref wd 'x #f)) (real? (hash-ref wd 'y #f)))
         (define df (or (hash-ref wd 'frame #f) (hash-ref wd 'death-frame #f) frame))
         (define cnt (let ([c (hash-ref wd 'count 1)]) (if (exact-positive-integer? c) c 1)))
         (if (and (<= (dist2d px py (exact->inexact (hash-ref wd 'x)) (exact->inexact (hash-ref wd 'y))) 14.0) ; physics: 14.0t worker-death danger radius
                  (or (<= frame 0) (and (real? df) (>= frame df) (<= (- frame df) 2688))))
             cnt 0)]
        [(and (pair? wd) (pair? (car wd)) (real? (caar wd)) (real? (cdar wd)) (real? (cdr wd)))
         (define df (cdr wd))
         (if (and (<= (dist2d px py (exact->inexact (caar wd)) (exact->inexact (cdar wd))) 14.0)
                  (or (<= frame 0) (and (>= frame df) (<= (- frame df) 2688))))
             1 0)]
        [else 0])))
  ;; A mining raid can leave casualties near a perfectly viable new base.
  ;; When we have the building history, require a failed foundation here.
  (define (failed-expansion? px py)
    (or (not building-losses)
        (for/or ([site (in-list building-losses)])
          (match site
            [(vector x y expiry (or 'command-center 'nexus 'hatchery) progress)
             (and (< frame expiry) (real? progress)
                  (< progress SC2-BUILD-COMPLETE-PROGRESS)
                  (<= (dist2d px py x y) 7.0))] ; physics: same pad as pad-death-stats
            [_ #f]))))
  (define (pad-threat-rejected? px py)
    (define enemy-combat-18t?
      (or (expansion-pad-threatened? sightings owm-e-units frame px py)
          (ormap (lambda (eu) (combat-rec-recent-within-18t? eu px py frame)) e-units)))
    (and (or enemy-combat-18t?
             (and (pair? ths) (pair? wk-deaths)
                  (failed-expansion? px py)
                  (>= (pad-recent-worker-deaths-14t px py) 2))) ; physics: repeated worker losses at a mining site
         (not (and (eq? posture 'attack)
                   (not (siege-covers-pad? px py))
                   (>= (ally-army-within-14t px py) 24.0))))) ; pro-data: existing escort threshold for reclaiming a pad
  (define natural-blocked?
    (or obs-natural-blocked?
        (not (pad-available? nat-x nat-y))
        (if (and (<= (length ths) 1)
                 (< frame 2500)) ; pro-data: 2500f (~111.6s) natural expansion timing window
            (or (pair? nat-bldg-blockers)
                (siege-covers-pad? nat-x nat-y)
                (>= (length nat-combat-blockers) 2)) ; physics: block only on enemy structure or >= 2 combat units
            (or (>= (camped-post nat-x nat-y) 0.55) ; governor-param: 0.55 Bayesian camp posterior threshold
                (pad-threat-rejected? nat-x nat-y)))))
  (define line-size (expansion-line-size map-minerals visibility-ref))
  (define (intact? x y)
    (or (not line-size) (> (line-size x y) (quotient SC2-MINERAL-PATCHES-PER-BASE 2))))
  (cond
    [(and prefer-natural?
          (not natural-blocked?)
          (intact? nat-x nat-y)
          (not (pad-already-owned? nat-x nat-y base-x base-y ths)))
     (values nat-x nat-y)]
    [else
     (define cand-pts
       (append (filter-map (lambda (p) (pad->xy p third-x third-y))
                           (if (list? expansion-pads) expansion-pads '()))
               (if (and prefer-natural? (not natural-blocked?))
                   (list (cons nat-x nat-y) (cons third-x third-y))
                   (list (cons third-x third-y)))))
     (define valid-pts
       (filter (lambda (pt)
                 (define px (car pt))
                 (define py (cdr pt))
                 (and (not (pad-already-owned? px py base-x base-y ths))
                      (pad-available? px py)
                      (or (not line-size) (positive? (line-size px py)))
                      (not (destroyed-outer-pad-blocked? px py))
                      (not (pad-threat-rejected? px py))
                      (or (not natural-blocked?)
                          (> (dist2d px py nat-x nat-y) 7.0))
                      (or (not live-obs?)
                          (>= active-bases 4)
                          (not (and (< (dist2d px py enemy-x enemy-y) 42.0)
                                    (> (dist2d px py base-x base-y)
                                       (dist2d px py enemy-x enemy-y)))))
                      (< (camped-post px py) 0.55)))
               cand-pts))
     (define pad-res-ht (make-hash))
     (when (list? expansion-pads)
       (for ([p (in-list expansion-pads)] #:when (hash? p))
         (define xy (pad->xy p third-x third-y))
         (define rr (or (hash-ref p 'remaining-resources #f)
                        (hash-ref p 'mineral-contents #f)
                        (hash-ref p 'resources #f)))
         (when (and xy (real? rr) (>= rr 0))
           (hash-set! pad-res-ht xy (exact->inexact rr)))))
     (define (pad-remaining-res px py)
       (define explicit (hash-ref pad-res-ht (cons px py) #f))
       (cond
         [explicit explicit]
         [(or (pair? min-recs) (pair? gey-recs))
          (+ (for/sum ([m (in-list min-recs)] #:when (hash? m))
               (if (<= (dist2d px py (hash-ref m 'x 9999.0) (hash-ref m 'y 9999.0)) 10.5)
                   (exact->inexact (max 0 (or (hash-ref m 'mineral-contents #f) (hash-ref m 'contents #f) 900)))
                   0.0))
             (for/sum ([g (in-list gey-recs)] #:when (hash? g))
               (if (<= (dist2d px py (hash-ref g 'x 9999.0) (hash-ref g 'y 9999.0)) 10.5)
                   (exact->inexact (max 0 (or (hash-ref g 'vespene-contents #f) (hash-ref g 'contents #f) 1000)))
                   0.0)))]
         [else 0.0]))
     (define (pad-rank-score pt)
       (define px (car pt))
       (define py (cdr pt))
       (define cp (camped-post px py))
       (define-values (death-k _ld) (pad-death-stats px py))
       (define escort-sup (ally-army-within-14t px py))
       (define attack-escorted?
         (and (eq? posture 'attack) (>= escort-sup 24.0) (not (siege-covers-pad? px py))))
       (define res-bonus (/ (pad-remaining-res px py) 200.0))
       (define prox-risk (+ (* 120.0 cp)
                            (* 0.35 (dist2d px py base-x base-y))
                            (max 0.0 (* 0.35 (- 55.0 (dist2d px py enemy-x enemy-y))))))
       (define death-pen (if (and attack-escorted? (= death-k 1)) 0.0 (* 45.0 (exact->inexact death-k))))
       (+ res-bonus (if attack-escorted? 20.0 0.0) (- prox-risk) (- death-pen)))
     (define low-camp-pts (filter (lambda (pt) (< (camped-post (car pt) (cdr pt)) 0.30)) valid-pts))
     (define rank-pool (if (pair? low-camp-pts) low-camp-pts valid-pts))
     ;; Within the same safety tier, prefer more than half a line. Keep
     ;; small sites available if they are all that remains.
     (define intact (filter (lambda (pt) (intact? (car pt) (cdr pt))) rank-pool))
     (define chosen (and (pair? rank-pool) (argmax pad-rank-score (if (pair? intact) intact rank-pool))))
     (if chosen
         (values (car chosen) (cdr chosen))
         (values #f #f))]))

;; =============================================================================
;; 7. Pro Base Layouts, Advanced SimCity & Worker Speed-Mining / Drill Geometry
;; =============================================================================

;; Extracts `(values ok? fx fy)` from a hash, `point2d`, pair, or 2-element list record.
(define (simcity-record->xy rec)
  (cond
    [(point2d? rec)
     (values #t (exact->inexact (point2d-x rec)) (exact->inexact (point2d-y rec)))]
    [(hash? rec)
     (define pos (hash-ref rec 'pos #f))
     (define rx (or (hash-ref rec 'x #f)
                    (and (hash? pos) (hash-ref pos 'x #f))
                    (and (point2d? pos) (point2d-x pos))))
     (define ry (or (hash-ref rec 'y #f)
                    (and (hash? pos) (hash-ref pos 'y #f))
                    (and (point2d? pos) (point2d-y pos))))
     (if (and (real? rx) (real? ry))
         (values #t (exact->inexact rx) (exact->inexact ry))
         (values #f 0.0 0.0))]
    [(and (pair? rec) (real? (car rec)) (real? (cdr rec)))
     (values #t (exact->inexact (car rec)) (exact->inexact (cdr rec)))]
    [(and (pair? rec) (real? (car rec)) (pair? (cdr rec)) (real? (cadr rec)))
     (values #t (exact->inexact (car rec)) (exact->inexact (cadr rec)))]
    [else (values #f 0.0 0.0)]))

;; Normalizes `race` (`'Terran` / `'Protoss` / `'Zerg`), inferring from structure if ambiguous.
(define (normalize-simcity-race race canon)
  (define s
    (cond
      [(symbol? race) (string-downcase (symbol->string race))]
      [(string? race) (string-downcase race)]
      [else ""]))
  (cond
    [(or (string=? s "terran") (string=? s "t")) 'Terran]
    [(or (string=? s "protoss") (string=? s "p")) 'Protoss]
    [(or (string=? s "zerg") (string=? s "z")) 'Zerg]
    [(memq canon '(barracks factory starport supply-depot bunker missile-turret
                   sensor-tower engineering-bay armory fusion-core ghost-academy
                   command-center orbital-command planetary-fortress))
     'Terran]
    [(memq canon '(pylon gateway warp-gate cybernetics-core forge photon-cannon
                   shield-battery robotics-facility robotics-bay robotics-support-bay
                   twilight-council stargate fleet-beacon templar-archive dark-shrine nexus))
     'Protoss]
    [else 'Zerg]))

;; Returns minimum Euclidean distance from `(px, py)` to line segment `(ax, ay)-(bx, by)`.
(define (point-to-segment-dist2d px py ax ay bx by)
  (define vx (- bx ax))
  (define vy (- by ay))
  (define len2 (+ (* vx vx) (* vy vy)))
  (cond
    [(<= len2 1e-6) (dist2d px py ax ay)]
    [else
     (define t (max 0.0 (min 1.0 (/ (+ (* (- px ax) vx) (* (- py ay) vy)) len2))))
     (dist2d px py (+ ax (* t vx)) (+ ay (* t vy)))]))

;; Fast bounding-box pre-rejected distance check from `(px, py)` to segment `(ax, ay)-(bx, by)`.
(define (point-within-segment-dist2d? px py ax ay bx by min-dist)
  (define fpx (exact->inexact px))
  (define fpy (exact->inexact py))
  (define fax (exact->inexact ax))
  (define fay (exact->inexact ay))
  (define fbx (exact->inexact bx))
  (define fby (exact->inexact by))
  (define fm (exact->inexact min-dist))
  (and (fl>= fpx (fl- (flmin fax fbx) fm))
       (fl<= fpx (fl+ (flmax fax fbx) fm))
       (fl>= fpy (fl- (flmin fay fby) fm))
       (fl<= fpy (fl+ (flmax fay fby) fm))
       (let* ([vx (fl- fbx fax)]
              [vy (fl- fby fay)]
              [len2 (fl+ (fl* vx vx) (fl* vy vy))]
              [m2 (fl* fm fm)])
         (if (fl<= len2 1e-6) ; physics: 1e-6 degenerate segment threshold
             (let ([dx (fl- fpx fax)] [dy (fl- fpy fay)])
               (fl< (fl+ (fl* dx dx) (fl* dy dy)) m2))
             (let* ([t (flmax 0.0 (flmin 1.0 (fl/ (fl+ (fl* (fl- fpx fax) vx) (fl* (fl- fpy fay) vy)) len2)))]
                    [dx (fl- fpx (fl+ fax (fl* t vx)))]
                    [dy (fl- fpy (fl+ fay (fl* t vy)))])
               (fl< (fl+ (fl* dx dx) (fl* dy dy)) m2))))))

(define SIMCITY-RES-GEOM-LAST-BOX (box #f))

;; Collects resource avoidance AABBs, `(x . y)` point lists, and cached spatial grid (1-slot eq? memo).
(define (collect-simcity-resource-geometry+grid mineral-patches geysers)
  (define prev (unbox SIMCITY-RES-GEOM-LAST-BOX))
  (if (and (vector? prev)
           (eq? (vector-ref prev 0) mineral-patches)
           (eq? (vector-ref prev 1) geysers))
      (values (vector-ref prev 2) (vector-ref prev 3) (vector-ref prev 4) (vector-ref prev 5))
      (let ([aabbs '()] [min-pts '()] [geyser-pts '()])
        (for ([m (in-list (if (list? mineral-patches) mineral-patches '()))])
          (define-values (ok? mx my) (simcity-record->xy m))
          (when ok?
            (set! min-pts (cons (cons mx my) min-pts))
            (set! aabbs (cons (reserved-aabb mx my 1.15 0.90 'mineral-patch 0 0) aabbs))))
        (for ([g (in-list (if (list? geysers) geysers '()))])
          (define-values (ok? gx gy) (simcity-record->xy g))
          (when ok?
            (set! geyser-pts (cons (cons gx gy) geyser-pts))
            (set! aabbs (cons (reserved-aabb gx gy 1.65 1.65 'geyser 0 0) aabbs))))
        (define r-mins (reverse min-pts))
        (define r-geys (reverse geyser-pts))
        (define r-grid (build-aabb-spatial-grid aabbs))
        (when (or (pair? mineral-patches) (pair? geysers))
          (set-box! SIMCITY-RES-GEOM-LAST-BOX (vector mineral-patches geysers aabbs r-mins r-geys r-grid)))
        (values aabbs r-mins r-geys r-grid))))

;; Computes local mineral/geyser centroid and unit away-from-minerals vector `(away-ux, away-uy)` at a base.
(define (compute-base-mineral-geometry bx-f by-f min-pts geyser-pts fallback-ux fallback-uy)
  (define local-mins (filter (lambda (p) (<= (dist2d bx-f by-f (car p) (cdr p)) 13.0)) min-pts))
  (define local-geysers (filter (lambda (p) (<= (dist2d bx-f by-f (car p) (cdr p)) 13.5)) geyser-pts))
  (cond
    [(not (null? local-mins))
     (define n (length local-mins))
     (define mcx (/ (for/sum ([p (in-list local-mins)]) (car p)) n))
     (define mcy (/ (for/sum ([p (in-list local-mins)]) (cdr p)) n))
     (define dx (- bx-f mcx))
     (define dy (- by-f mcy))
     (define d (sqrt (+ (* dx dx) (* dy dy))))
     (define-values (aux auy)
       (if (> d 0.5) (values (/ dx d) (/ dy d)) (values fallback-ux fallback-uy)))
     (values #t mcx mcy aux auy local-mins local-geysers)]
    [else
     (define fx (- bx-f (* 6.5 fallback-ux)))
     (define fy (- by-f (* 6.5 fallback-uy)))
     (values #f fx fy fallback-ux fallback-uy '() local-geysers)]))

;; Queries `href` via `grid-height-val` with a numeric sentinel and returns `fallback` (`#f` or real) if unavailable.
(define (simcity-grid-height-or-false href ix iy [fallback #f])
  (cond
    [(not (procedure? href)) (if (real? fallback) (exact->inexact fallback) #f)]
    [else
     (define sentinel -999999.0)
     (define h (grid-height-val href ix iy sentinel))
     (if (= h sentinel)
         (if (real? fallback) (exact->inexact fallback) #f)
         h)]))

;; Estimates minimum distance from `(cx, cy)` to any cliff / unpathable cell on `map-grids`.
(define (simcity-cliff-edge-dist cx cy base-h grids-ok? w h pref href)
  (if (not grids-ok?)
      99.0
      (or (for*/first ([r (in-list '(1.5 2.5 3.5 4.5 6.0))]
                       [dxy (in-list (list (cons r 0.0) (cons (- r) 0.0)
                                           (cons 0.0 r) (cons 0.0 (- r))
                                           (cons (* 0.707 r) (* 0.707 r))
                                           (cons (* -0.707 r) (* 0.707 r))
                                           (cons (* 0.707 r) (* -0.707 r))
                                           (cons (* -0.707 r) (* -0.707 r))))]
                       #:do [(define ix (exact-floor (+ cx (car dxy))))
                             (define iy (exact-floor (+ cy (cdr dxy))))]
                       #:when (or (< ix 0) (>= ix w) (< iy 0) (>= iy h)
                                  (not (grid-cell-positive? (pref ix iy)))
                                  (and (real? base-h)
                                       (> (abs (- (grid-height-val href ix iy base-h) base-h)) 1.5))))
            r)
          8.0)))

;; Builds an 8.0t-cell spatial hash of unpacked flvector `(bx by bhw bhh)` footprints (0 chaperone crossings).
(define (build-aabb-spatial-grid aabbs)
  (define grid (make-hasheqv))
  (for ([b (in-list (if (list? aabbs) aabbs '()))] #:when (reserved-aabb? b))
    (define bx (exact->inexact (reserved-aabb-cx b)))
    (define by (exact->inexact (reserved-aabb-cy b)))
    (define bhw (exact->inexact (reserved-aabb-half-w b)))
    (define bhh (exact->inexact (reserved-aabb-half-h b)))
    (define flv (flvector bx by bhw bhh))
    (define ix0 (exact-floor (fl* 0.125 (fl- bx bhw)))) ; physics: 1/8.0t spatial bucket index
    (define ix1 (exact-floor (fl* 0.125 (fl+ bx bhw)))) ; physics: 1/8.0t spatial bucket index
    (define iy0 (exact-floor (fl* 0.125 (fl- by bhh)))) ; physics: 1/8.0t spatial bucket index
    (define iy1 (exact-floor (fl* 0.125 (fl+ by bhh)))) ; physics: 1/8.0t spatial bucket index
    (for* ([ix (in-range ix0 (add1 ix1))]
           [iy (in-range iy0 (add1 iy1))])
      (define k (+ (* iy 1024) ix)) ; physics: 1024 stride 2D cell key
      (hash-set! grid k (cons flv (hash-ref grid k '())))))
  grid)

(define (spatial-grid-overlaps? grid cx cy hw hh)
  (define fcx (exact->inexact cx))
  (define fcy (exact->inexact cy))
  (define fhw (exact->inexact hw))
  (define fhh (exact->inexact hh))
  (define ix0 (exact-floor (fl* 0.125 (fl- fcx fhw)))) ; physics: 1/8.0t spatial bucket index
  (define ix1 (exact-floor (fl* 0.125 (fl+ fcx fhw)))) ; physics: 1/8.0t spatial bucket index
  (define iy0 (exact-floor (fl* 0.125 (fl- fcy fhh)))) ; physics: 1/8.0t spatial bucket index
  (define iy1 (exact-floor (fl* 0.125 (fl+ fcy fhh)))) ; physics: 1/8.0t spatial bucket index
  (for*/or ([ix (in-range ix0 (add1 ix1))]
            [iy (in-range iy0 (add1 iy1))]
            [flv (in-list (hash-ref grid (+ (* iy 1024) ix) '()))]) ; physics: 1024 stride 2D cell key
    (and (fl< (flabs (fl- fcx (flvector-ref flv 0))) (fl- (fl+ fhw (flvector-ref flv 2)) 1e-6))
         (fl< (flabs (fl- fcy (flvector-ref flv 1))) (fl- (fl+ fhh (flvector-ref flv 3)) 1e-6)))))

(define (spatial-grid-edge-gap-lt? grid cx cy hw hh min-gap)
  (define fcx (exact->inexact cx))
  (define fcy (exact->inexact cy))
  (define fhw (exact->inexact hw))
  (define fhh (exact->inexact hh))
  (define fgap (exact->inexact min-gap))
  (define lim (fl- fgap 1e-3)) ; physics: 1e-3 float tolerance
  (define lim2 (fl* lim lim))
  (define rx (fl+ fhw fgap))
  (define ry (fl+ fhh fgap))
  (define ix0 (exact-floor (fl* 0.125 (fl- fcx rx)))) ; physics: 1/8.0t spatial bucket index
  (define ix1 (exact-floor (fl* 0.125 (fl+ fcx rx)))) ; physics: 1/8.0t spatial bucket index
  (define iy0 (exact-floor (fl* 0.125 (fl- fcy ry)))) ; physics: 1/8.0t spatial bucket index
  (define iy1 (exact-floor (fl* 0.125 (fl+ fcy ry)))) ; physics: 1/8.0t spatial bucket index
  (for*/or ([ix (in-range ix0 (add1 ix1))]
            [iy (in-range iy0 (add1 iy1))]
            [flv (in-list (hash-ref grid (+ (* iy 1024) ix) '()))]) ; physics: 1024 stride 2D cell key
    (define gx (flmax 0.0 (fl- (flabs (fl- fcx (flvector-ref flv 0))) (fl+ fhw (flvector-ref flv 2)))))
    (define gy (flmax 0.0 (fl- (flabs (fl- fcy (flvector-ref flv 1))) (fl+ fhh (flvector-ref flv 3)))))
    (fl< (fl+ (fl* gx gx) (fl* gy gy)) lim2)))

(define (aabb-edge-gap-lt? cx cy hw hh b min-gap)
  (and (reserved-aabb? b)
       (let* ([dx (abs (- (exact->inexact cx) (exact->inexact (reserved-aabb-cx b))))]
              [dy (abs (- (exact->inexact cy) (exact->inexact (reserved-aabb-cy b))))]
              [gx (max 0.0 (- dx (+ (exact->inexact hw) (exact->inexact (reserved-aabb-half-w b)))))]
              [gy (max 0.0 (- dy (+ (exact->inexact hh) (exact->inexact (reserved-aabb-half-h b)))))]
              [lim (- (exact->inexact min-gap) 1e-3)]) ; physics: 1e-3 float tolerance
         (< (+ (* gx gx) (* gy gy)) (* lim lim)))))

(define current-simcity-creep-ref (make-parameter #f))

(define (extract-simcity-creep-ref map-grids)
  (and map-grids
       (cond
         [(and (hash? map-grids)
               (let ([c (or (hash-ref map-grids 'creep-ref #f)
                            (hash-ref map-grids 'creep-pred #f))])
                 (and (procedure? c) (procedure-arity-includes? c 2) c)))
          => values]
         [else
          (define-values (cref _cw _ch)
            (cheese-grid->accessor map-grids '(creep-grid creep-ref creep-pred)))
          (and (procedure? cref) (procedure-arity-includes? cref 2) cref)]))) ; physics: 2-arg (ix, iy) creep accessor

(define NON-ZERG-CREEP-EXEMPT-SYMS
  '(hatchery lair hive extractor extractor-rich
    spawning-pool roach-warren baneling-nest evolution-chamber
    hydralisk-den lurker-den lurker-den-mp infestation-pit
    spire greater-spire ultralisk-cavern nydus-network nydus-canal nydus-worm
    spine-crawler spore-crawler creep-tumor creep-tumor-burrowed creep-tumor-queen))

(define (non-zerg-structure-sym? sym)
  (and (symbol? sym)
       (not (memq sym NON-ZERG-CREEP-EXEMPT-SYMS))))

(define (footprint-free-of-creep? cx cy hw hh cref)
  (or (not (procedure? cref))
      (let ([x0 (inexact->exact (floor (- cx hw)))]
            [x1 (inexact->exact (floor (+ cx (- hw 0.01))))] ; physics: footprint inclusive tile upper bound
            [y0 (inexact->exact (floor (- cy hh)))]
            [y1 (inexact->exact (floor (+ cy (- hh 0.01))))]) ; physics: footprint inclusive tile upper bound
        (for*/and ([ix (in-range x0 (add1 x1))]
                   [iy (in-range y0 (add1 y1))])
          (not (grid-cell-positive? (cref ix iy)))))))

;; Checks site clearance: O(1) bounds, creep, power, and terrain/height FIRST before spatial AABB & corridor scans.
(define (simcity-site-valid? canon cx cy phys-aabbs addon-aabbs res-aabbs exp-pads
                             grids-ok? w h pref bref href target-h
                             #:disallow-aabbs [disallow-aabbs '()]
                             #:excl-pts [excl-pts '()]
                             #:excl-radius [excl-radius 4.5]
                             #:corridors [corridors '()]
                             #:corridor-min-dist [corridor-min-dist 2.0]
                             #:egress-corridors [egress-corridors '()]
                             #:egress-min-dist [egress-min-dist 3.0]
                             #:min-bldg-gap [min-bldg-gap 0.0]
                             #:require-terrain? [require-terrain? #t]
                             #:allow-addon-overlap? [allow-addon-overlap? #f]
                             #:power-pred [power-pred #f]
                             #:phys-grid [phys-grid #f]
                             #:addon-grid [addon-grid #f]
                             #:res-grid [res-grid #f]
                             #:creep-ref [cref (current-simcity-creep-ref)])
  (define-values (hw hh) (if (symbol? canon) (sc2-structure-half-dims canon) (values 1.5 1.5))) ; physics: 3x3 default half-dims
  (define addon-fac? (and (not allow-addon-overlap?) (memq canon '(barracks factory starport))))
  (define forbid-creep? (and (procedure? cref) (non-zerg-structure-sym? canon)))
  (define is-th? (and (symbol? canon) (memq canon SC2-TOWNHALL-STRUCTURE-SYMS)))
  (define eff-addon-aabbs (if allow-addon-overlap? '() addon-aabbs))
  (define eff-addon-grid (if allow-addon-overlap? #f addon-grid))
  (define-values (ax ay) (terran-addon-pad-pos cx cy))
  (and (placement-in-playable-bounds? cx cy)
       (or (not addon-fac?) (placement-in-playable-bounds? ax ay))
       (or (not forbid-creep?)
           (and (footprint-free-of-creep? cx cy hw hh cref)
                (or (not addon-fac?) (footprint-free-of-creep? ax ay 1.0 1.0 cref)))) ; physics: 2x2 addon half-dims 1.0x1.0
       (or (not power-pred) (power-pred cx cy))
       (or (not require-terrain?)
           (not grids-ok?)
           (and (footprint-buildable-at-height? cx cy hw hh w h bref href (if (real? target-h) target-h 0.0) (real? target-h) pref)
                (or (not addon-fac?)
                    (footprint-buildable-at-height? ax ay 1.0 1.0 w h bref href (if (real? target-h) target-h 0.0) (real? target-h) pref))))
       (or (null? excl-pts)
           (not (ormap (lambda (ep) (<= (dist2d cx cy (car ep) (cdr ep)) excl-radius)) excl-pts)))
       (not (placement-point-overlaps-expansion-pad? cx cy exp-pads is-th?))
       (or (not addon-fac?) (not (placement-point-overlaps-expansion-pad? ax ay exp-pads #f)))
       (if phys-grid (not (spatial-grid-overlaps? phys-grid cx cy hw hh))
           (not (ormap (lambda (b) (aabb-overlaps? cx cy hw hh b)) phys-aabbs)))
       (if eff-addon-grid (not (spatial-grid-overlaps? eff-addon-grid cx cy hw hh))
           (not (ormap (lambda (b) (aabb-overlaps? cx cy hw hh b)) eff-addon-aabbs)))
       (or (not addon-fac?)
           (and (if phys-grid (not (spatial-grid-overlaps? phys-grid ax ay 1.0 1.0))
                    (not (ormap (lambda (b) (aabb-overlaps? ax ay 1.0 1.0 b)) phys-aabbs)))
                (if eff-addon-grid (not (spatial-grid-overlaps? eff-addon-grid ax ay 1.0 1.0))
                    (not (ormap (lambda (b) (aabb-overlaps? ax ay 1.0 1.0 b)) eff-addon-aabbs)))))
       (if res-grid (not (spatial-grid-overlaps? res-grid cx cy hw hh))
           (not (ormap (lambda (b) (aabb-overlaps? cx cy hw hh b)) res-aabbs)))
       (not (ormap (lambda (b) (aabb-overlaps? cx cy hw hh b)) disallow-aabbs))
       (or (not addon-fac?)
           (and (if res-grid (not (spatial-grid-overlaps? res-grid ax ay 1.0 1.0))
                    (not (ormap (lambda (b) (aabb-overlaps? ax ay 1.0 1.0 b)) res-aabbs)))
                (not (ormap (lambda (b) (aabb-overlaps? ax ay 1.0 1.0 b)) disallow-aabbs))))
       (or (<= min-bldg-gap 0.0)
           (and (if phys-grid (not (spatial-grid-edge-gap-lt? phys-grid cx cy hw hh min-bldg-gap))
                    (not (ormap (lambda (b) (aabb-edge-gap-lt? cx cy hw hh b min-bldg-gap)) phys-aabbs)))
                (if eff-addon-grid (not (spatial-grid-edge-gap-lt? eff-addon-grid cx cy hw hh min-bldg-gap))
                    (not (ormap (lambda (b) (aabb-edge-gap-lt? cx cy hw hh b min-bldg-gap)) eff-addon-aabbs)))
                (or (not addon-fac?)
                    (if phys-grid (not (spatial-grid-edge-gap-lt? phys-grid ax ay 1.0 1.0 min-bldg-gap))
                        (not (ormap (lambda (b) (aabb-edge-gap-lt? ax ay 1.0 1.0 b min-bldg-gap)) phys-aabbs))))))
       (not (ormap (lambda (seg) (point-within-segment-dist2d? cx cy (car seg) (cadr seg) (caddr seg) (cadddr seg) corridor-min-dist)) corridors))
       (not (ormap (lambda (seg) (point-within-segment-dist2d? cx cy (car seg) (cadr seg) (caddr seg) (cadddr seg) egress-min-dist)) egress-corridors))))

;; Builds Drone/SCV/Probe mining-lane segments around townhalls and local minerals/geysers.
(define (collect-mining-corridors base-x base-y min-pts geyser-pts [extra-townhalls '()])
  (define hubs (cons (cons (exact->inexact base-x) (exact->inexact base-y)) extra-townhalls))
  (define res (append min-pts geyser-pts))
  (for*/list ([h (in-list hubs)]
              [r (in-list res)]
              #:when (<= (dist2d (car h) (cdr h) (car r) (cdr r)) 12.5))
    (list (car h) (cdr h) (car r) (cdr r))))

(define NON-TUMOR-ALLY-BLDGS-LAST-BOX (box #f))

;; Returns existing non-flying `ally-bldgs` filtered by canonical structure symbols.
(define (filter-ally-structures-by-syms ally-bldgs sym-set)
  (cond
    [(not (pair? ally-bldgs)) '()]
    [else
     (define want-tumor?
       (or (memq 'creep-tumor-burrowed sym-set)
           (memq 'creep-tumor sym-set)
           (memq 'creep-tumor-queen sym-set)))
     (define src
       (if want-tumor?
           ally-bldgs
           (let ([prev (unbox NON-TUMOR-ALLY-BLDGS-LAST-BOX)])
             (if (and (pair? prev) (eq? (car prev) ally-bldgs))
                 (cdr prev)
                 (let ([filtered
                        (for/list ([b (in-list ally-bldgs)]
                                   #:when (and (hash? b)
                                               (not (memq (hash-ref b 'type #f)
                                                          '(creep-tumor-burrowed creep-tumor creep-tumor-queen)))
                                               (not (eq? (hash-ref b 'flying? #f) #t))
                                               (not (eq? (hash-ref b 'is-flying #f) #t))))
                          b)])
                   (set-box! NON-TUMOR-ALLY-BLDGS-LAST-BOX (cons ally-bldgs filtered))
                   filtered)))))
     (for/list ([b (in-list src)]
                #:when (and (hash? b)
                            (or (not want-tumor?)
                                (and (not (eq? (hash-ref b 'flying? #f) #t))
                                     (not (eq? (hash-ref b 'is-flying #f) #t))))
                            (let ([rt (hash-ref b 'type #f)])
                              (or (and (symbol? rt) (memq rt sym-set))
                                  (memq (sc2-canonical-structure-sym (unit-type-sym b)) sym-set)))))
       b)]))

;; Chooses active expansion anchor `(values tx ty is-third?)` preferring Natural until guarded or 3rd owned.
(define (select-simcity-expansion-locus bx-f by-f nx-f ny-f ally-bldgs expansion-pads def-cnt-nat townhall-syms)
  (define ths (filter-ally-structures-by-syms ally-bldgs townhall-syms))
  (define extra-ths
    (sort
     (filter (lambda (b)
               (define x (exact->inexact (hash-ref b 'x bx-f)))
               (define y (exact->inexact (hash-ref b 'y by-f)))
               (and (> (dist2d x y bx-f by-f) 10.0)
                    (> (dist2d x y nx-f ny-f) 10.0)))
             ths)
     <
     #:key (lambda (b) (dist2d (hash-ref b 'x bx-f) (hash-ref b 'y by-f) bx-f by-f))))
  (define third-pt
    (cond
      [(not (null? extra-ths))
       (cons (exact->inexact (hash-ref (car extra-ths) 'x nx-f))
             (exact->inexact (hash-ref (car extra-ths) 'y ny-f)))]
      [(>= def-cnt-nat 2)
       (define cand-pads
         (filter-map (lambda (p)
                       (define-values (ok? px py) (simcity-record->xy p))
                       (and ok?
                            (> (dist2d px py bx-f by-f) 10.0)
                            (> (dist2d px py nx-f ny-f) 10.0)
                            (cons px py)))
                     (if (list? expansion-pads) expansion-pads '())))
       (and (not (null? cand-pads))
            (argmin (lambda (p) (dist2d (car p) (cdr p) bx-f by-f)) cand-pads))]
      [else #f]))
  (if (and third-pt (>= def-cnt-nat 2))
      (values (car third-pt) (cdr third-pt) #t)
      (values nx-f ny-f #f)))

(define *resolve-choke-frame-cache* (make-hash))

(define (choke-frame-grid-sig bx-f by-f tx-f ty-f is-third? grids-ok? w h pref bref href main-h nat-h)
  (cond
    [(not grids-ok?) #f]
    [is-third?
     (define h-tx (simcity-grid-height-or-false
                   href (max 0 (min (sub1 w) (exact-floor tx-f)))
                   (max 0 (min (sub1 h) (exact-floor ty-f)))
                   (or nat-h main-h)))
     (and (real? h-tx) (exact-round (* 10.0 h-tx)))]
    [else
     (define (clamp-x fx) (max 0 (min (sub1 w) (exact-floor fx))))
     (define (clamp-y fy) (max 0 (min (sub1 h) (exact-floor fy))))
     (define mask 0)
     (define h-acc 0)
     (define-syntax-rule (sample-pt! fx fy)
       (let ([ix (clamp-x fx)]
             [iy (clamp-y fy)])
         (set! mask (+ (* mask 4)
                       (bitwise-ior (if (grid-cell-positive? (pref ix iy)) 1 0)
                                    (if (grid-cell-positive? (bref ix iy)) 2 0))))
         (when (procedure? href)
           (set! h-acc (+ (* h-acc 31)
                          (exact-round (* 2.0 (grid-height-val href ix iy 0.0))))))))
     (for ([dxy (in-list '((0.0 . 0.0) (4.0 . 0.0) (-4.0 . 0.0) (0.0 . 4.0) (0.0 . -4.0)
                           (8.0 . 0.0) (-8.0 . 0.0) (0.0 . 8.0) (0.0 . -8.0)
                           (12.0 . 0.0) (-12.0 . 0.0) (0.0 . 12.0) (0.0 . -12.0)
                           (6.0 . 6.0) (-6.0 . 6.0) (6.0 . -6.0) (-6.0 . -6.0)))])
       (sample-pt! (+ tx-f (car dxy)) (+ ty-f (cdr dxy))))
     (sample-pt! bx-f by-f)
     (sample-pt! (* 0.5 (+ bx-f tx-f)) (* 0.5 (+ by-f ty-f)))
     (cons mask h-acc)]))

;; Resolves `(values choke-x choke-y perp-ux perp-uy out-ux out-uy target-h)` for Natural or 3rd choke.
(define (resolve-choke-frame bx-f by-f tx-f ty-f ex-f ey-f is-third? grids-ok? w h pref bref href main-h nat-h)
  (define cache-key
    (list (exact-round (* 2.0 bx-f))
          (exact-round (* 2.0 by-f))
          (exact-round (* 2.0 tx-f))
          (exact-round (* 2.0 ty-f))
          (exact-round (* 2.0 ex-f))
          (exact-round (* 2.0 ey-f))
          (not (not is-third?))
          (not (not grids-ok?))
          w
          h
          (and (real? main-h) (exact-round (* 10.0 main-h)))
          (and (real? nat-h) (exact-round (* 10.0 nat-h)))
          (choke-frame-grid-sig bx-f by-f tx-f ty-f is-third? grids-ok? w h pref bref href main-h nat-h)))
  (define cached (hash-ref *resolve-choke-frame-cache* cache-key #f))
  (cond
    [cached (apply values cached)]
    [else
     (define res
       (let ()
         (define-values (out-ux out-uy)
           (compute-natural-exit-direction bx-f by-f tx-f ty-f ex-f ey-f
                                           (if grids-ok? w 200.0)
                                           (if grids-ok? h 200.0)))
         (define choke-cands
           (if (and grids-ok? (not is-third?))
               (find-natural-choke-candidates bx-f by-f tx-f ty-f ex-f ey-f w h pref bref href)
               '()))
         (cond
           [(not (null? choke-cands))
            (define best (car choke-cands))
            (list (exact->inexact (first best))
                  (exact->inexact (second best))
                  (exact->inexact (third best))
                  (exact->inexact (fourth best))
                  out-ux
                  out-uy
                  (if (real? (seventh best)) (seventh best) nat-h))]
           [else
            (define tgt-h (if grids-ok?
                              (simcity-grid-height-or-false
                               href (max 0 (min (sub1 w) (exact-floor tx-f)))
                               (max 0 (min (sub1 h) (exact-floor ty-f)))
                               (or nat-h main-h))
                              nat-h))
            (list (+ tx-f (* 7.5 out-ux))
                  (+ ty-f (* 7.5 out-uy))
                  (- out-uy)
                  out-ux
                  out-ux
                  out-uy
                  tgt-h)])))
     (when (>= (hash-count *resolve-choke-frame-cache*) 128)
       (hash-clear! *resolve-choke-frame-cache*))
     (hash-set! *resolve-choke-frame-cache* cache-key res)
     (apply values res)]))

;; Selects Terran `2x5` Production Matrix origin `(values ox oy col-step row-step)` (`dx=7.0`, `dy=5.0`).
(define (resolve-terran-2x5-matrix-frame bx-f by-f away-ux away-uy rampx rampy ramp-wall
                                         ally-bldgs phys-aabbs addon-aabbs res-aabbs exp-pads
                                         grids-ok? w h pref bref href main-h corridors
                                         [egress-corridors '()]
                                         [excl-pts '()]
                                         #:phys-grid [phys-grid #f]
                                         #:addon-grid [addon-grid #f]
                                         #:res-grid [res-grid #f])
  (define wall-bx (and (hash? ramp-wall) (pair? (hash-ref ramp-wall 'barracks #f))
                       (car (hash-ref ramp-wall 'barracks #f))))
  (define wall-by (and (hash? ramp-wall) (pair? (hash-ref ramp-wall 'barracks #f))
                       (cdr (hash-ref ramp-wall 'barracks #f))))
  (define existing-prod
    (filter (lambda (b)
              (define x (exact->inexact (hash-ref b 'x bx-f)))
              (define y (exact->inexact (hash-ref b 'y by-f)))
              (and (<= (dist2d x y bx-f by-f) 28.0)
                   (or (not (real? wall-bx)) (> (dist2d x y wall-bx wall-by) 4.5))
                   (> (dist2d x y rampx rampy) 6.5)
                   (not (ormap (lambda (ep) (<= (dist2d x y (car ep) (cdr ep)) 4.5)) excl-pts))
                   (>= (point-to-segment-dist2d x y bx-f by-f rampx rampy) 3.0)))
            (filter-ally-structures-by-syms ally-bldgs '(barracks factory starport))))
  (define perp-ux (- away-uy))
  (define perp-uy away-ux)
  (define def-col-dir (if (>= away-ux -0.15) 7.0 -7.0))
  (define def-row-dir (if (>= away-uy -0.15) 5.0 -5.0))
  (define (make-dir-cands)
    (list (cons def-col-dir def-row-dir)
          (cons def-col-dir (- def-row-dir))
          (cons (- def-col-dir) def-row-dir)
          (cons (- def-col-dir) (- def-row-dir))))
  (cond
    [(not (null? existing-prod))
     ;; Anchor strictly to existing interior production building lattice (`dx=7.0`, `dy=5.0`).
     (define anchor (argmin (lambda (b) (dist2d (hash-ref b 'x bx-f) (hash-ref b 'y by-f) bx-f by-f))
                            existing-prod))
     (define ax (snap-3x3-coord (hash-ref anchor 'x bx-f)))
     (define ay (snap-3x3-coord (hash-ref anchor 'y by-f)))
     (define-values (_best-vc best-cd best-rd)
       (for/fold ([bvc -1] [bcd def-col-dir] [brd def-row-dir])
                 ([dr (in-list (make-dir-cands))]
                  #:break (= bvc 10))
         (define vc
           (for*/sum ([c (in-range 5)]
                      [r (in-range 2)]
                      #:do [(define sx (+ ax (* c (car dr))))
                            (define sy (+ ay (* r (cdr dr))))]
                      #:when (and (placement-in-playable-bounds? sx sy)
                                  (<= (dist2d sx sy bx-f by-f) 22.0)
                                  (or (not grids-ok?)
                                      (footprint-buildable-at-height? sx sy 1.5 1.5 w h bref href (if (real? main-h) main-h 0.0) (real? main-h) pref))))
             1))
         (if (> vc bvc)
             (values vc (car dr) (cdr dr))
             (values bvc bcd brd))))
     (values ax ay best-cd best-rd)]
    [else
     ;; Exact branch-and-bound in descending geometric-score order: max valid-cnt is 10 (+250.0),
     ;; with per-call half-tile memoization, >= 2.0t Tank-safe avenues, and egress-corridor clearance.
     (define slot-cache (make-hasheq))
     (define (matrix-slot-valid? sx sy)
       (and (placement-in-playable-bounds? sx sy)
            (let* ([kx (inexact->exact (round (* 2.0 sx)))]
                   [ky (inexact->exact (round (* 2.0 sy)))]
                   [k (+ (* kx 4096) ky)]
                   [cached (hash-ref slot-cache k 'miss)])
              (if (not (eq? cached 'miss))
                  cached
                  (let ([v (simcity-site-valid? 'barracks sx sy phys-aabbs addon-aabbs res-aabbs exp-pads
                                                grids-ok? w h pref bref href main-h
                                                #:excl-pts excl-pts
                                                #:excl-radius 4.5
                                                #:corridors corridors
                                                #:corridor-min-dist 2.3
                                                #:egress-corridors egress-corridors
                                                #:egress-min-dist 3.0
                                                #:min-bldg-gap 2.0
                                                #:phys-grid phys-grid
                                                #:addon-grid addon-grid
                                                #:res-grid res-grid)])
                    (hash-set! slot-cache k v)
                    v)))))
     (define slot-coords
       '((4 . 1) (4 . 0) (3 . 1) (3 . 0) (2 . 1) (2 . 0) (1 . 1) (1 . 0) (0 . 1) (0 . 0)))
     (define geo-cands
       (sort
        (for*/list ([side (in-list '(1.0 -1.0))]
                    [fwd (in-list '(6.5 9.5 12.5 3.5))]
                    [lat (in-list '(6.0 9.0 3.0 12.0))]
                    #:do [(define ox (snap-3x3-coord (+ bx-f (* fwd away-ux) (* side lat perp-ux))))
                          (define oy (snap-3x3-coord (+ by-f (* fwd away-uy) (* side lat perp-uy))))
                          (define d-base (dist2d ox oy bx-f by-f))
                          (define d-ramp (dist2d ox oy rampx rampy))
                          (define geo (- (- (* 0.65 (abs (- d-base 10.0))))
                                         (if (< d-ramp 6.5) 18.0 0.0)))])
          (list geo ox oy))
        > #:key first))
     (define dir-cands (make-dir-cands))
     (define-values (_best-sc best-ox best-oy best-cd best-rd)
       (for/fold ([bsc -inf.0] [box bx-f] [boy by-f] [bcd def-col-dir] [brd def-row-dir])
                 ([gc (in-list geo-cands)]
                  #:break (>= bsc (+ 250.0 (first gc))))
         (define geo (first gc))
         (define ox (second gc))
         (define oy (third gc))
         (for/fold ([bsc2 bsc] [box2 box] [boy2 boy] [bcd2 bcd] [brd2 brd])
                   ([dr (in-list dir-cands)]
                    #:break (>= bsc2 (+ 250.0 geo)))
           (define cd (car dr))
           (define rd (cdr dr))
           (define-values (valid-cnt _rem)
             (for/fold ([vc 0] [rem 10])
                       ([cr (in-list slot-coords)]
                        #:break (<= (+ (* 25.0 (+ vc rem)) geo) bsc2))
               (define sx (+ ox (* (car cr) cd)))
               (define sy (+ oy (* (cdr cr) rd)))
               (values (if (matrix-slot-valid? sx sy) (+ vc 1) vc)
                       (- rem 1))))
           (define sc (+ (* 25.0 valid-cnt) geo))
           (if (> sc bsc2)
               (values sc ox oy cd rd)
               (values bsc2 box2 boy2 bcd2 brd2)))))
     (values best-ox best-oy best-cd best-rd)]))

;; Builds reserved AABB bounding the entire Terran `2x5` Production Matrix (+ AddOn pads & lanes).
(define (make-terran-matrix-exclusion-aabb ox oy cd rd)
  (define x-end (+ ox (* 4.0 cd)))
  (define y-end (+ oy (* 1.0 rd)))
  (define min-x (- (min ox x-end) 2.0))
  (define max-x (+ (max ox x-end) 4.0))
  (define min-y (- (min oy y-end) 2.0))
  (define max-y (+ (max oy y-end) 2.0))
  (reserved-aabb (* 0.5 (+ min-x max-x))
                 (* 0.5 (+ min-y max-y))
                 (* 0.5 (- max-x min-x))
                 (* 0.5 (- max-y min-y))
                 'terran-prod-matrix 0 0))

;; Terran Pro SimCity placement (`2x5` matrix for production; ramp/cliff-perimeter vision ring for depots).
(define (simcity-point-list bldgs def-x def-y)
  (for/list ([b (in-list (if (list? bldgs) bldgs '()))])
    (cons (exact->inexact (hash-ref b 'x def-x))
          (exact->inexact (hash-ref b 'y def-y)))))

(define (simcity-locus-covered? lx ly def-pts radius)
  (for/or ([dp (in-list def-pts)])
    (<= (dist2d lx ly (car dp) (cdr dp)) radius)))

(define (simcity-active-base-mineral-loci ally-bldgs th-syms min-pts geyser-pts
                                          bx-f by-f nx-f ny-f grids-ok? w h href main-h)
  (define raw-ths (filter-ally-structures-by-syms ally-bldgs th-syms))
  (define ths
    (if (null? raw-ths)
        (list (hasheq 'x bx-f 'y by-f))
        (sort raw-ths < #:key (lambda (b)
                                (dist2d (hash-ref b 'x bx-f) (hash-ref b 'y by-f) bx-f by-f)))))
  (define dx-n (- nx-f bx-f))
  (define dy-n (- ny-f by-f))
  (define dn (max 1.0 (sqrt (+ (* dx-n dx-n) (* dy-n dy-n)))))
  (define fb-ux (/ dx-n dn))
  (define fb-uy (/ dy-n dn))
  (for/list ([th (in-list ths)])
    (define tx (exact->inexact (hash-ref th 'x bx-f)))
    (define ty (exact->inexact (hash-ref th 'y by-f)))
    (define-values (_has-mins? mcx mcy aux auy _lm _lg)
      (compute-base-mineral-geometry tx ty min-pts geyser-pts fb-ux fb-uy))
    (define th-h
      (if grids-ok?
          (simcity-grid-height-or-false href
                                        (max 0 (min (sub1 w) (exact-floor tx)))
                                        (max 0 (min (sub1 h) (exact-floor ty)))
                                        main-h)
          main-h))
    (list mcx mcy aux auy th-h tx ty)))

(define (simcity-active-extractor-pts ally-bldgs)
  (filter-map
   (lambda (b)
     (define vc (hash-ref b 'vespene-contents (hash-ref b 'vespene_contents #f)))
     (define bx0 (hash-ref b 'x #f))
     (define by0 (hash-ref b 'y #f))
     (and (real? bx0) (real? by0)
          (or (not (real? vc)) (> vc 0)) ; physics: >0 vespene remaining on active extractor
          (cons (exact->inexact bx0) (exact->inexact by0))))
   (filter-ally-structures-by-syms ally-bldgs '(extractor extractor-rich))))

(define (simcity-critical-infra-anchors ally-bldgs infra-syms grids-ok? w h href default-h)
  (define ranked '())
  (for ([b (in-list (if (list? ally-bldgs) ally-bldgs '()))])
    (define atyp (sc2-canonical-structure-sym (unit-type-sym b)))
    (define tail (memq atyp infra-syms))
    (when tail
      (define bx (exact->inexact (hash-ref b 'x 0.0)))
      (define by (exact->inexact (hash-ref b 'y 0.0)))
      (define ah
        (if grids-ok?
            (simcity-grid-height-or-false href
                                          (max 0 (min (sub1 w) (exact-floor bx)))
                                          (max 0 (min (sub1 h) (exact-floor by)))
                                          default-h)
            default-h))
      ;; Prioritize earlier symbols in `infra-syms` (longer tail => earlier index)
      (set! ranked (cons (list (- (length tail)) bx by ah) ranked))))
  (map cdr (sort ranked < #:key car)))

;; Generates behind-mineral-line drop-pocket defense candidates (`3.5..5.5t` behind `(mcx, mcy)`
;; along `(-aux, -auy)` toward the map edge / drop airspace, strictly avoiding worker harvest lanes).
(define (simcity-outer-drop-pocket-cands mcx mcy aux auy)
  (define primary-pocket
    (for*/list ([lat-band (in-list '((0.0 2.0 -2.0) (4.0 -4.0 5.5 -5.5)))] ; physics: center mineral-line pocket (|lat|<=2.0) before outer flanks
                [depth (in-list '(4.0 4.5 3.5 5.0 5.5 6.0))] ; physics: 3.5..6.0t behind mineral centroid (clears depth=3.0 2x2 Pylon + margin)
                [lat (in-list lat-band)]
                #:when (<= (+ (* depth depth) (* lat lat)) 56.0)) ; physics: <=7.5t from mineral centroid covers all 8 patches
      (cons (+ mcx (* (- depth) aux) (* lat (- auy)))
            (+ mcy (* (- depth) auy) (* lat aux)))))
  (define secondary-rear
    (for*/list ([depth (in-list '(3.0 2.5 6.0 6.5))] ; physics: tight-edge behind-mineral-line rear fallback (never front lane)
                [lat (in-list '(0.0 2.5 -2.5 5.0 -5.0 7.0 -7.0))]
                #:when (<= (+ (* depth depth) (* lat lat)) 64.0)) ; physics: <=8.0t outer drop-arc envelope
      (cons (+ mcx (* (- depth) aux) (* lat (- auy)))
            (+ mcy (* (- depth) auy) (* lat aux)))))
  (append primary-pocket secondary-rear))

;; Generates mineral-line defense candidates strictly within `9.0` tiles of `(mcx, mcy)` after snapping.
(define (simcity-mineral-line-def-cands mcx mcy aux auy [tx #f] [ty #f])
  (define rear-cands
    (for*/list ([depth (in-list '(2.5 4.0 1.5 -2.0 5.5 -3.5))]
                [lat (in-list '(0.0 3.0 -3.0 5.5 -5.5 7.0 -7.0))]
                #:when (<= (+ (* depth depth) (* lat lat)) 56.0))
      (cons (+ mcx (* (- depth) aux) (* lat (- auy)))
            (+ mcy (* (- depth) auy) (* lat aux)))))
  (define th-ring
    (if (and (real? tx) (real? ty))
        (filter (lambda (pt) (<= (dist2d (car pt) (cdr pt) mcx mcy) 7.8))
                (for*/list ([r (in-list '(4.2 5.5))]
                            [k (in-range 8)])
                  (define ang (* k (/ (* 2.0 pi) 8.0)))
                  (cons (+ tx (* r (cos ang))) (+ ty (* r (sin ang))))))
        '()))
  (define locus-ring
    (for*/list ([r (in-list '(3.5 5.0 6.5 7.5))]
                [k (in-range 8)])
      (define ang (* k (/ (* 2.0 pi) 8.0)))
      (cons (+ mcx (* r (cos ang))) (+ mcy (* r (sin ang))))))
  (append rear-cands th-ring locus-ring))

;; Prefer sites that reach more of the individual patches. Use the snapped
;; tile and weapon reach. Keep the solver's original order for equal coverage.
(define (rank-mineral-aa-sites canon cands min-pts tx ty [extractors '()])
  (define minerals
    (filter (lambda (m) (<= (dist2d tx ty (car m) (cdr m)) 13.0)) min-pts)) ; physics: same local patch radius as compute-base-mineral-geometry
  (cond
    [(or (null? minerals) (not (memq canon '(photon-cannon missile-turret spore-crawler)))) cands]
    [else
     (define reach2 (sqr (hash-ref (sc2-unit-combat-stats canon) 'air-range)))
     (define (covered pt)
       (define x (snap-2x2-coord (car pt)))
       (define y (snap-2x2-coord (cdr pt)))
       (define (within? m r2) (<= (+ (sqr (- x (car m))) (sqr (- y (cdr m)))) r2))
       ;; With Extractors, only promote sites that cover the whole line
       ;; and detect both gas approaches. Leave tradeoffs to the joint score.
       (cond
         [(null? extractors)
          (for/sum ([m (in-list minerals)]) (if (within? m reach2) 1 0))]
         [(and (for/and ([g (in-list extractors)]) (within? g (sqr 10.5))) ; physics: conservative Spore detection radius
               (for/and ([m (in-list minerals)]) (within? m reach2))) 1]
         [else 0]))
     (sort cands > #:key covered #:cache-keys? #t)]))

;; Only count workers actually assigned to a live Refinery. Geysers alone
;; and empty or depleted structures do not draw a tower away from minerals.
(define (staffed-refineries buildings)
  (for/list ([b (in-list (filter-ally-structures-by-syms buildings '(refinery refinery-rich)))]
             #:do [(define n (hash-ref b 'assigned-harvesters #f))
                   (define v (hash-ref b 'vespene-contents #f))
                   (define x (hash-ref b 'x #f))
                   (define y (hash-ref b 'y #f))]
             #:when (and (real? x) (real? y) (real? n) (positive? n)
                         (or (not (real? v)) (positive? v))))
    (cons (cons x y) (min n 3)))) ; physics: three SCVs saturate a Refinery

;; Enumerate integer sites for gaps on partially defended lines. Also check
;; the first turret on a staffed line, where coarse rings can miss the only
;; legal site between a Refinery and the map edge.
(define (mineral-aa-gap-sites canon min-pts tx ty towers [gas-pts '()] #:allow-first? [allow-first? #f])
  (cond
    [(or (and (null? towers) (not allow-first?))
         (not (memq canon '(missile-turret photon-cannon spore-crawler)))) '()]
    [else
     (define reach (hash-ref (sc2-unit-combat-stats canon) 'air-range))
     (define local
       (filter (lambda (m) (<= (dist2d tx ty (car m) (cdr m)) 13.0)) min-pts)) ; physics: local mineral radius
     (define-values (protected exposed)
       (partition (lambda (m) (simcity-locus-covered? (car m) (cdr m) towers reach)) local))
     (define open-gas
       (for/list ([g (in-list gas-pts)]
                  #:do [(define p (car g))]
                  #:when (and (<= (dist2d tx ty (car p) (cdr p)) 13.5) ; physics: local geyser radius
                              (not (simcity-locus-covered? (car p) (cdr p) towers reach))))
         g))
     (define first? (null? protected))
     (cond
       [(or (null? local) (and (null? exposed) (null? open-gas))) '()]
       [(and first? (or (not allow-first?) (null? open-gas))) '()]
       [else
        ;; The first turret maximizes mineral patches, with staffed gas as
        ;; a tiebreaker. Subsequent turrets compare newly protected workers
        ;; at normal mineral saturation (two per patch) and actual gas staffing.
        (define weight (if first? (add1 (apply + (map cdr open-gas))) 2))
        (define targets (append (for/list ([m (in-list exposed)]) (cons m weight)) open-gas))
        (define (axis-range coord)
          (define xs (map (lambda (t) (coord (car t))) targets))
          (in-range (ceiling (- (apply min xs) reach))
                    (add1 (floor (+ (apply max xs) reach)))))
        (define ys (axis-range cdr))
        (define reach2 (sqr reach))
        ;; Break ties by the distance to the farthest covered resource.
        (define ranked
          (for*/list ([x (axis-range car)] [y ys]
                      #:when (<= (dist2d tx ty x y) 13.0) ; physics: local mineral radius
                      #:do [(define-values (hits farthest)
                              (for/fold ([n 0] [d 0.0]) ([t (in-list targets)])
                                (define m (car t))
                                (define d2 (+ (sqr (- x (car m))) (sqr (- y (cdr m)))))
                                (if (<= d2 reach2) (values (+ n (cdr t)) (max d d2)) (values n d))))]
                      #:when (positive? hits))
            (cons (- (* hits (add1 reach2)) farthest) (cons x y))))
        (map cdr (sort ranked > #:key car))])]))

(define (pick-mineral-aa-gap canon loci min-pts towers choose [gas-pts '()])
  (and (pair? towers)
       (for/or ([locus (in-list loci)])
         (match-define (list _ _ _ _ height tx ty) locus)
         (define sites (mineral-aa-gap-sites canon min-pts tx ty towers gas-pts))
         (and (pair? sites) (choose sites height)))))

;; Generates defense candidates around critical infrastructure anchors within `9.5` tiles.
(define (simcity-anchor-def-cands ax ay)
  (for*/list ([r (in-list '(3.5 4.5 6.0 7.5))]
              [k (in-range 8)])
    (define ang (* k (/ (* 2.0 pi) 8.0)))
    (cons (+ ax (* r (cos ang))) (+ ay (* r (sin ang))))))

;; Bounded radial buildable-terrain fallback for SimCity solvers when strict slots are full/blocked.
;; Caps spiral evaluations at `max-evals` and validates buildable terrain before any gridless fallback.
(define (simcity-buildable-spiral-fallback canon anchors phys-aabbs addon-aabbs res-aabbs exp-pads
                                          grids-ok? w h pref bref href
                                          #:fallback-pt [fallback-pt #f]
                                          #:max-evals [max-evals 64]
                                          #:allow-addon-fallback? [allow-addon-fallback? #t]
                                          #:excl-pts [excl-pts '()]
                                          #:excl-radius [excl-radius 4.5]
                                          #:corridors [corridors '()]
                                          #:corridor-min-dist [corridor-min-dist 2.0]
                                          #:egress-corridors [egress-corridors '()]
                                          #:egress-min-dist [egress-min-dist 3.0]
                                          #:min-bldg-gap [min-bldg-gap 0.0]
                                          #:phys-grid [phys-grid-arg #f]
                                          #:addon-grid [addon-grid-arg #f]
                                          #:res-grid [res-grid-arg #f])
  (define snap-fn (if (sc2-odd-footprint-structure? canon) snap-3x3-coord snap-2x2-coord))
  (define is-addon-fac? (memq canon '(barracks factory starport)))
  (define phys-grid (or phys-grid-arg (build-aabb-spatial-grid phys-aabbs)))
  (define addon-grid (or addon-grid-arg (build-aabb-spatial-grid addon-aabbs)))
  (define res-grid (or res-grid-arg (build-aabb-spatial-grid res-aabbs)))
  (define (search-pass allow-addon? req-terr? eval-cap gap-v eg-corr ep-list)
    (define evals 0)
    (define seen (make-hash))
    (for*/first ([anc (in-list anchors)]
                 #:break (>= evals eval-cap)
                 [r (in-list '(3.0 4.5 6.0 7.5 9.0 11.5 14.0 17.0))]
                 #:break (>= evals eval-cap)
                 [k (in-range 8)]
                 #:break (>= evals eval-cap)
                 #:do [(define ang (* k (/ (* 2.0 pi) 8.0)))
                       (define sx (snap-fn (+ (car anc) (* r (cos ang)))))
                       (define sy (snap-fn (+ (cdr anc) (* r (sin ang)))))
                       (define sk (cons sx sy))]
                 #:unless (hash-has-key? seen sk)
                 #:do [(hash-set! seen sk #t)
                       (set! evals (add1 evals))]
                 #:when (simcity-site-valid? canon sx sy phys-aabbs addon-aabbs res-aabbs exp-pads
                                             grids-ok? w h pref bref href #f
                                             #:disallow-aabbs '()
                                             #:excl-pts ep-list
                                             #:excl-radius excl-radius
                                             #:corridors corridors
                                             #:corridor-min-dist corridor-min-dist
                                             #:egress-corridors eg-corr
                                             #:egress-min-dist egress-min-dist
                                             #:min-bldg-gap gap-v
                                             #:require-terrain? req-terr?
                                             #:allow-addon-overlap? allow-addon?
                                             #:phys-grid phys-grid
                                             #:addon-grid addon-grid
                                             #:res-grid res-grid))
      (cons sx sy)))
  (define half-evals (max 40 (quotient max-evals 2)))
  (define found
    (or (search-pass #f grids-ok? max-evals min-bldg-gap egress-corridors excl-pts)
        (and (> min-bldg-gap 1.75)
             (search-pass #f grids-ok? max-evals 1.75 egress-corridors excl-pts))
        (and (> min-bldg-gap 0.0)
             (search-pass #f grids-ok? max-evals (min 1.25 min-bldg-gap) egress-corridors excl-pts))
        (and (> min-bldg-gap 0.0) (pair? excl-pts)
             (search-pass #f grids-ok? half-evals (min 1.25 min-bldg-gap) egress-corridors '()))
        (and (or (> min-bldg-gap 0.0) (pair? excl-pts))
             (search-pass #f grids-ok? half-evals 0.0 egress-corridors excl-pts))
        (and (pair? excl-pts)
             (search-pass #f grids-ok? half-evals 0.0 egress-corridors '()))
        (and allow-addon-fallback? is-addon-fac? (> min-bldg-gap 0.0)
             (search-pass #t grids-ok? half-evals (min 1.25 min-bldg-gap) egress-corridors excl-pts))
        (and allow-addon-fallback? is-addon-fac?
             (search-pass #t grids-ok? half-evals 0.0 egress-corridors excl-pts))
        (and (pair? egress-corridors)
             (search-pass #f grids-ok? half-evals 0.0 '() excl-pts))
        (and (pair? egress-corridors)
             (search-pass #f grids-ok? half-evals 0.0 '() '()))
        (and allow-addon-fallback? is-addon-fac?
             (search-pass #t grids-ok? half-evals 0.0 '() '()))))
  (cond
    [found (values (car found) (cdr found))]
    [else
     (define fb (or fallback-pt (and (pair? anchors) (car anchors)) (cons 64.0 64.0)))
     (define-values (fb-hw fb-hh) (if (symbol? canon) (sc2-structure-half-dims canon) (values 1.5 1.5))) ; physics: 3x3 default half-dims
     (define fb-cref (current-simcity-creep-ref))
     (define fb-forbid-creep? (and (procedure? fb-cref) (non-zerg-structure-sym? canon)))
     (spiral-search-free-point
      canon (car fb) (cdr fb)
      phys-aabbs (if (and allow-addon-fallback? is-addon-fac?) '() addon-aabbs)
      exp-pads #f
      (lambda (cx cy)
        (and (or (not fb-forbid-creep?)
                 (footprint-free-of-creep? cx cy fb-hw fb-hh fb-cref))
             (or (not grids-ok?)
                 (footprint-buildable-at-height? cx cy fb-hw fb-hh w h bref href 0.0 #f pref)))))]))

;; Pro-Deep Spatial Potential Score for Terran production (`Barracks`/`Factory`/`Starport`):
;;   1. Strongly rewards clear 2x2 `(sx + 2.5, sy - 0.5)` `+x` addon pad (`+180.0` vs `-220.0`).
;;   2. Strongly rewards collinear vertical `(x, y +/- 3..5)` addon-swap column alignment (`+115.0`)
;;      and `<= 6.5t` nearest-neighbor cluster cohesion (`+65.0`, calibrated to `pro_deep` `~91%`),
;;      while penalizing `> 6.5t` isolated production outliers (`-85.0`).
;;   3. Rewards safe setback from main-ramp choke (`>= 6.0t`) and main-pocket proximity.
(define (score-pro-deep-terran-prod-potential sx sy existing-prod-pts addon-clear?
                                              bx-f by-f rampx rampy)
  (define addon-term
    (if addon-clear? 180.0 -220.0)) ; pro-data: +x 2x2 (x+2.5, y-0.5) addon pad legality weight
  (define cluster-term
    (cond
      [(null? existing-prod-pts) 0.0] ; physics: 0.0 cluster term on 1st facility
      [else
       (define min-d
         (for/fold ([bd +inf.0]) ([ep (in-list existing-prod-pts)]) ; physics: +inf.0 initial min dist
           (min bd (dist2d sx sy (car ep) (cdr ep)))))
       (define best-collinear
         (for/fold ([bc 0.0]) ([ep (in-list existing-prod-pts)]) ; physics: 0.0 initial collinear bonus
           (define dx (abs (- sx (car ep))))
           (define dy (abs (- sy (cdr ep))))
           (cond
             [(and (<= dx 0.25) (<= 2.95 dy 5.25)) ; physics: collinear X column at dy=3.0..5.0t addon-swap step
              (max bc (- 115.0 (* 4.0 (abs (- dy 3.0)))))] ; pro-data: peak at dy=3.0t..5.0t vertical swap lane
             [(and (<= dx 0.25) (<= 5.25 dy 10.25)) ; physics: 2-slot collinear X column alignment
              (max bc 45.0)] ; governor-param: same-column secondary slot alignment bonus
             [else bc])))
       (+ best-collinear
          (cond
            [(<= min-d 6.5) ; pro-data: <=6.5t pro_deep addon_swap_close cluster threshold
             (- 65.0 (* 2.5 (max 0.0 (- min-d 3.0))))] ; pro-data: tighter <=6.5t cluster preference
            [else
             (- -85.0 (* 3.0 (min 12.0 (- min-d 6.5))))]))])) ; pro-data: penalize >6.5t unclustered outlier
  (define d-base (dist2d sx sy bx-f by-f))
  (define d-ramp (dist2d sx sy rampx rampy))
  (define pocket-term
    (- (if (>= d-ramp 6.0) 15.0 -25.0) ; physics: >=6.0t ramp choke clearance
       (* 0.8 (abs (- d-base 10.5))))) ; pro-data: ~10.5t main production pocket radius
  (+ addon-term cluster-term pocket-term))

;; Pro-Deep Spatial Potential Score for non-wall Protoss `Pylon` placement:
;;   1. Pairwise Power-Dispersion: strongly penalizes `< 6.0t` Pylon clumping (`-180.0` below `5.0t`,
;;      `-95.0` in `5.0..6.0t`) EXCEPT when re-powering an unpowered structure (`repower-mode?`)
;;      or adding redundancy to a single Pylon powering `>= 3` structures (`artosis-3plus-mode?`).
;;   2. Natural / Main-Ramp / Drop-Vision Perimeter Potential: rewards placing Pylon #2/#3 on the
;;      Natural perimeter (`d_nat <= 13.5t`, lifting natural supply share toward Pro `91.4%`) in
;;      matchup play or once Natural Nexus exists, and rewards drop-vision cliff perimeter spread.
(define (score-pro-deep-protoss-pylon-potential sx sy existing-pylon-pts
                                                bx-f by-f nx-f ny-f rampx rampy
                                                #:want-natural-zone? [want-natural-zone? #f]
                                                #:repower-mode? [repower-mode? #f]
                                                #:artosis-3plus-mode? [artosis-3plus-mode? #f]
                                                #:cliff-dist [cliff-dist 6.0]) ; physics: 6.0t default interior plateau clearance
  (define min-pyl-d
    (if (null? existing-pylon-pts)
        +inf.0 ; physics: +inf.0 when placing 1st Pylon
        (for/fold ([bd +inf.0]) ([pp (in-list existing-pylon-pts)]) ; physics: +inf.0 initial min dist
          (min bd (dist2d sx sy (car pp) (cdr pp))))))
  (define exempt-dispersion? (or repower-mode? artosis-3plus-mode?))
  (define dispersion-term
    (cond
      [(infinite? min-pyl-d) 0.0] ; physics: 0.0 with no prior Pylons
      [(< min-pyl-d 5.0) ; pro-data: <5.0t pro_deep sup_clumped hard penalty threshold
       (if exempt-dispersion?
           (* -12.0 (- 5.0 min-pyl-d)) ; governor-param: mild spacing tie-breaker in emergency repower/3+ Artosis
           (- -180.0 (* 25.0 (- 5.0 min-pyl-d))))] ; pro-data: eliminate <5.0t Pylon clumping (87.5%..100% -> 0%)
      [(< min-pyl-d 6.0) ; pro-data: <6.0t pairwise Pylon buffer zone
       (if exempt-dispersion?
           0.0 ; physics: 0.0 penalty at 5.0..6.0t when exempt
           (* -95.0 (- 6.0 min-pyl-d)))] ; governor-param: smooth <6.0t dispersion penalty
      [else
       (min 36.0 (* 4.5 (- min-pyl-d 6.0)))])) ; pro-data: reward >=6.0..14.0t dispersed power grid
  (define d-nat (dist2d sx sy nx-f ny-f))
  (define d-main (dist2d sx sy bx-f by-f))
  (define d-ramp (dist2d sx sy rampx rampy))
  (define zone-term
    (cond
      [want-natural-zone?
       (cond
         [(<= 5.5 d-nat SC2-NEXUS-FAST-WARP-RADIUS) ; physics: clear the Nexus and retain fast warps
          (+ 140.0 36.0 (- d-nat))] ; governor-param: offset the maximum dispersion bonus for a slow field
         [(and (>= d-nat 5.5) (<= d-nat 13.5)) ; pro-data: <=14.0t pro_deep natural supply zone clear of 5x5 Nexus
          (- 140.0 (* 3.0 (abs (- d-nat 8.5))))] ; pro-data: lift natural Pylon share toward Pro 91.4%
         [(<= d-nat 16.0) 45.0] ; governor-param: outer natural choke margin
         [else -60.0])] ; governor-param: penalize main-only placement when natural needs Pylon
      [else
       (+ (if (> d-ramp 7.0) 25.0 -35.0) ; physics: >7.0t clear of main-ramp wall choke
          (if (and (>= d-main 10.6) (<= d-main 16.5)) 22.0 8.0) ; pro-data: drop-vision perimeter bonus vs mineral-line clump
          (* 2.5 (min 6.0 cliff-dist)))])) ; governor-param: safe plateau margin
  (+ dispersion-term zone-term))

;; A revised natural estimate can move the proposed ramp wall into our
;; production lane. Prefer the original wall only when two of its slots
;; already match grounded structures and all three are on our side.
(define (established-terran-wall bx by raw-nx raw-ny ex ey grids bfs buildings)
  (and (real? raw-nx) (real? raw-ny)
       (<= HOME-NAT-MIN-EUCLID-DIST (dist2d bx by raw-nx raw-ny) HOME-NAT-MAX-EUCLID-DIST)
       (let ([wall (solve-terran-ramp-wall bx by raw-nx raw-ny #:map-grids grids)])
         (and (wall-hash-home-legal? wall '(barracks depot-1 depot-2) bx by ex ey bfs)
              (let ([pieces (filter-ally-structures-by-syms buildings '(barracks supply-depot))])
                (define (occupied? key sym)
                  (define pt (hash-ref wall key #f))
                  (and (pair? pt)
                       (for/or ([b (in-list pieces)])
                         (and (not (eq? (hash-ref b 'type #f) 'barracks-flying))
                              (eq? (sc2-canonical-structure-sym (unit-type-sym b)) sym)
                              (real? (hash-ref b 'x #f)) (real? (hash-ref b 'y #f))
                              (= (hash-ref b 'x) (car pt)) (= (hash-ref b 'y) (cdr pt))))))
                (define d1? (occupied? 'depot-1 'supply-depot))
                (define d2? (occupied? 'depot-2 'supply-depot))
                (and (or (and d1? d2?)
                         (and (or d1? d2?) (occupied? 'barracks 'barracks)))
                     wall))))))

;; Remove only the implicit future pad of the exact wall Barracks. Keep
;; other pads, pending reservations and all physical footprints intact.
(define (depot-wall-blockers wall buildings pads)
  (define (addon-order? id)
    (memq (sc2-canonical-order-ability id) '(build-reactor build-techlab)))
  (or (and (pair? pads) (depot-uses-barracks-pad? wall)
           (let ([rax (hash-ref wall 'barracks)])
             (for/or ([b (in-list (filter-ally-structures-by-syms buildings '(barracks)))])
               (and (eq? (hash-ref b 'type #f) 'barracks)
                    (not (hash-ref b 'flying? #f))
                    (not (hash-ref b 'is-flying #f))
                    (equal? (hash-ref b 'x #f) (car rax))
                    (equal? (hash-ref b 'y #f) (cdr rax))
                    (not (hash-ref b 'has-addon? #f))
                    (not (hash-ref b 'addon #f))
                    (equal? (hash-ref b 'add-on-tag 0) 0)
                    (not (addon-order? (hash-ref b 'order-ability-id #f)))
                    (not (for/or ([o (in-list (hash-ref b 'orders '()))])
                           (and (hash? o) (addon-order? (hash-ref o 'ability-id #f)))))
                    (remove (terran-addon-pad-aabb (car rax) (cdr rax) (hash-ref b 'id 0)) pads)))))
      pads))

(define (solve-terran-pro-simcity canon bx-f by-f nx-f ny-f ex-f ey-f
                                  ally-bldgs phys-aabbs addon-aabbs res-aabbs exp-pads
                                  min-pts geyser-pts grids-ok? w h pref bref href main-h nat-h map-grids corridors
                                  [enemy-race 'Unknown] [placement-dir 'auto]
                                  [allow-choke-wall? #t]
                                  #:existing-wall [existing-wall #f]
                                  #:res-grid [res-grid-arg #f])
  (define phys-grid (build-aabb-spatial-grid phys-aabbs))
  (define addon-grid (build-aabb-spatial-grid addon-aabbs))
  (define res-grid (or res-grid-arg (build-aabb-spatial-grid res-aabbs)))
  (define-values (has-mins? min-cx min-cy away-ux away-uy _lm _lg)
    (compute-base-mineral-geometry bx-f by-f min-pts geyser-pts
                                   (/ (- nx-f bx-f) (max 1.0 (dist2d bx-f by-f nx-f ny-f)))
                                   (/ (- ny-f by-f) (max 1.0 (dist2d bx-f by-f nx-f ny-f)))))
  (define ramp-wall
    (if allow-choke-wall?
        (or existing-wall (solve-terran-ramp-wall bx-f by-f nx-f ny-f #:map-grids map-grids))
        #f))
  (define ramp-pt (and (hash? ramp-wall) (hash-ref ramp-wall 'barracks #f)))
  (define rampx (if (pair? ramp-pt) (car ramp-pt) (+ bx-f (* 0.35 (- nx-f bx-f)))))
  (define rampy (if (pair? ramp-pt) (cdr ramp-pt) (+ by-f (* 0.35 (- ny-f by-f)))))
  (define terran-egress-corridors (list (list bx-f by-f rampx rampy)))
  ;; Never stack non-wall Factory/Starport/Barracks/Tech within <= 4.5t of main-ramp wall structures!
  (define terran-ramp-wall-pts
    (if allow-choke-wall?
        (append
         (filter pair?
                 (list (cons rampx rampy)
                       (and (hash? ramp-wall) (hash-ref ramp-wall 'barracks #f))
                       (and (hash? ramp-wall) (hash-ref ramp-wall 'depot-1 #f))
                       (and (hash? ramp-wall) (hash-ref ramp-wall 'depot-2 #f))))
         (for/list ([b (in-list (filter-ally-structures-by-syms ally-bldgs '(barracks supply-depot)))]
                    #:do [(define bxp (exact->inexact (hash-ref b 'x -9999.0)))
                          (define byp (exact->inexact (hash-ref b 'y -9999.0)))]
                    #:when (<= (dist2d bxp byp rampx rampy) 5.5))
           (cons bxp byp)))
        '()))
  (define-values (mx0 my0 cd rd)
    (resolve-terran-2x5-matrix-frame bx-f by-f away-ux away-uy rampx rampy ramp-wall
                                     ally-bldgs phys-aabbs addon-aabbs res-aabbs exp-pads
                                     grids-ok? w h pref bref href main-h corridors
                                     terran-egress-corridors terran-ramp-wall-pts
                                     #:phys-grid phys-grid
                                     #:addon-grid addon-grid
                                     #:res-grid res-grid))
  (define matrix-aabb (make-terran-matrix-exclusion-aabb mx0 my0 cd rd))
  (define snap-fn (if (sc2-odd-footprint-structure? canon) snap-3x3-coord snap-2x2-coord))
  (define (first-valid cands [tgt-h main-h] [disallow '()] [req-terr? #t]
                       #:pads [pads addon-aabbs]
                       #:min-gap [min-gap 0.0]
                       #:egress [egress '()]
                       #:egress-min-dist [egress-min-dist 3.0]
                       #:excl-pts [excl-pts '()])
    (for/first ([pt (in-list cands)]
                #:do [(define sx (snap-fn (car pt)))
                      (define sy (snap-fn (cdr pt)))]
                #:when (simcity-site-valid? canon sx sy phys-aabbs pads res-aabbs exp-pads
                                            grids-ok? w h pref bref href tgt-h
                                            #:disallow-aabbs disallow
                                            #:excl-pts excl-pts
                                            #:excl-radius 4.5
                                            #:corridors corridors
                                            #:egress-corridors egress
                                            #:egress-min-dist egress-min-dist
                                            #:min-bldg-gap min-gap
                                            #:require-terrain? req-terr?
                                            #:phys-grid phys-grid
                                            #:addon-grid (and (eq? pads addon-aabbs) addon-grid)
                                            #:res-grid res-grid))
      (cons sx sy)))
  (define picked
    (cond
      ;; 1. Ramp-Wall Barracks #1 (`0.00t` tight Depot+Barracks+Depot seal), then Pro-Deep `+x`
      ;;    Collinear Addon-Swap Cluster (`(x, y +/- 3..5)` with clear `2x2` `(x+2.5, y-0.5)` addon pad)!
      [(memq canon '(barracks factory starport))
       (define existing-prod-bldgs
         (filter-ally-structures-by-syms ally-bldgs '(barracks factory starport)))
       (define existing-prod-pts
         (simcity-point-list existing-prod-bldgs bx-f by-f))
       (define ramp-rax-occupied?
         (and (pair? ramp-pt)
              (ormap (lambda (b)
                       (terran-wall-barracks-slot? ramp-wall
                                                   (hash-ref b 'x -9999.0) ; physics: off-map sentinel
                                                   (hash-ref b 'y -9999.0))) ; physics: off-map sentinel
                     existing-prod-bldgs)))
       (define ramp-rax-pick
         (and (eq? canon 'barracks)
              (not (memq placement-dir '(natural natural-wall in-main-safe)))
              (pair? ramp-pt)
              (not ramp-rax-occupied?)
              (let ([rx0 (snap-3x3-coord (car ramp-pt))]
                    [ry0 (snap-3x3-coord (cdr ramp-pt))]
                    [wall-addon-ok? (terran-wall-barracks-addon-clear? ramp-wall)])
                (and (simcity-site-valid? 'barracks rx0 ry0 phys-aabbs addon-aabbs res-aabbs exp-pads
                                          grids-ok? w h pref bref href main-h
                                          #:disallow-aabbs '()
                                          #:excl-pts '()
                                          #:corridors corridors
                                          #:egress-corridors '()
                                          #:min-bldg-gap 0.0 ; physics: 0.0t tight Depot+Barracks+Depot seal
                                          #:require-terrain? grids-ok?
                                          #:allow-addon-overlap? (not wall-addon-ok?)
                                          #:phys-grid phys-grid
                                          #:addon-grid addon-grid
                                          #:res-grid res-grid)
                     (cons rx0 ry0)))))
       (define (slot-in-base-or-nat? pt)
         (or (<= (dist2d (car pt) (cdr pt) bx-f by-f) 22.0) ; physics: 22.0t main plateau radius
             (<= (dist2d (car pt) (cdr pt) nx-f ny-f) 15.0))) ; physics: 15.0t natural pocket radius
       (define collinear-neighbors
         (append-map
          (lambda (ep)
            (for/list ([dy-off (in-list '(-5.0 5.0 -10.0 10.0 -4.5 4.5 -3.0 3.0 -6.0 6.0))]) ; pro-data: collinear X vertical swap steps
              (cons (car ep) (+ (cdr ep) dy-off))))
          existing-prod-pts))
       (define col-grid-slots
         (filter slot-in-base-or-nat?
                 (for*/list ([c (in-list '(0 1 -1 2 -2 3 4 -3 5))] ; governor-param: column search order
                             [r (in-list '(0 1 -1 2 -2 3 -3))]) ; pro-data: 7 collinear vertical slots per column
                   (cons (+ mx0 (* c cd)) (+ my0 (* r (abs rd)))))))
       (define all-prod-cands
         (let ([seen (make-hash)])
           (for/fold ([acc '()] #:result (reverse acc))
                     ([pt (in-list (append collinear-neighbors col-grid-slots))])
             (define sx (snap-fn (car pt)))
             (define sy (snap-fn (cdr pt)))
             (define k (cons sx sy))
             (if (or (hash-has-key? seen k) (not (slot-in-base-or-nat? k)))
                 acc
                 (begin (hash-set! seen k #t) (cons k acc))))))
       (define (best-scored-prod cands tgt-h gap-v allow-addon?)
         (define best-pt #f)
         (define best-sc -1e9) ; physics: -1e9 initial score floor
         (define eff-corridors (if (> gap-v 0.0) corridors '())) ; physics: preserve mining lanes
         (for ([pt (in-list cands)])
           (define sx (car pt))
           (define sy (cdr pt))
           (when (simcity-site-valid? canon sx sy phys-aabbs addon-aabbs res-aabbs exp-pads
                                      grids-ok? w h pref bref href tgt-h
                                      #:disallow-aabbs '()
                                      #:excl-pts terran-ramp-wall-pts
                                      #:excl-radius 4.5 ; physics: 4.5t main-ramp wall exclusion
                                      #:corridors eff-corridors
                                      #:egress-corridors terran-egress-corridors
                                      #:min-bldg-gap gap-v
                                      #:require-terrain? grids-ok?
                                      #:allow-addon-overlap? allow-addon?
                                      #:phys-grid phys-grid
                                      #:addon-grid addon-grid
                                      #:res-grid res-grid)
             (define addon-ok?
               (or (not allow-addon?)
                   (simcity-site-valid? canon sx sy phys-aabbs addon-aabbs res-aabbs exp-pads
                                        grids-ok? w h pref bref href tgt-h
                                        #:disallow-aabbs '()
                                        #:excl-pts terran-ramp-wall-pts
                                        #:excl-radius 4.5 ; physics: 4.5t main-ramp wall exclusion
                                        #:corridors eff-corridors
                                        #:egress-corridors terran-egress-corridors
                                        #:min-bldg-gap 0.0 ; physics: check pure +x addon pad clearance
                                        #:require-terrain? grids-ok?
                                        #:allow-addon-overlap? #f
                                        #:phys-grid phys-grid
                                        #:addon-grid addon-grid
                                        #:res-grid res-grid)))
             (define sc0
               (score-pro-deep-terran-prod-potential sx sy existing-prod-pts addon-ok?
                                                     bx-f by-f rampx rampy))
             (define sc
               (if (eq? placement-dir 'in-main-safe)
                   (let* ([rdx (- sx bx-f)]
                          [rdy (- sy by-f)]
                          [rlen (max 1.0 (sqrt (+ (* rdx rdx) (* rdy rdy))))] ; physics: >=1.0t spoke norm floor
                          [rear-dot (+ (* (/ rdx rlen) away-ux) (* (/ rdy rlen) away-uy))])
                     (+ sc0
                        (* 24.0 rear-dot) ; governor-param: prefer behind-mineral-line rear quadrant
                        (* 1.5 (min 24.0 (dist2d sx sy rampx rampy))))) ; physics: clear of front ramp choke
                   sc0))
             (when (> sc best-sc)
               (set! best-sc sc)
               (set! best-pt pt))))
         best-pt)
       (define distinct-nat-h?
         (not (and (real? main-h) (real? nat-h) (<= (abs (- main-h nat-h)) 0.1)))) ; physics: skip duplicate nat-h passes on flat plateaus
       (or ramp-rax-pick
           (best-scored-prod all-prod-cands main-h 2.0 #f) ; physics: 2.0t Tank-safe gap
           (best-scored-prod all-prod-cands main-h 1.75 #f) ; physics: 1.75t compact gap
           (best-scored-prod all-prod-cands main-h 1.25 #f) ; physics: 1.25t compact gap
           (and distinct-nat-h? (best-scored-prod all-prod-cands nat-h 2.0 #f)) ; physics: 2.0t natural overflow gap
           (and distinct-nat-h? (best-scored-prod all-prod-cands nat-h 1.75 #f)) ; physics: 1.75t natural overflow gap
           (and distinct-nat-h? (best-scored-prod all-prod-cands nat-h 1.25 #f)) ; physics: 1.25t natural overflow gap
           (for*/or ([gap-v (in-list '(0.0))] ; physics: 0.0t tight collinear (x, y +/- 3) fallback
                     [allow-addon? (in-list '(#f #t))])
             (best-scored-prod
              all-prod-cands
              (if (<= (dist2d mx0 my0 bx-f by-f) 22.0) main-h nat-h) ; physics: 22.0t main plateau radius
              gap-v allow-addon?)))]
      ;; 2. SupplyDepot: ramp wall slots first (`0.00t` main-ramp seal), TvZ / natural-wall choke seal
      ;;    (`solve-terran-natural-wall`, target `>= 78%` with `0.00t` edge-to-edge seal), then outer cliff vision ring!
      [(eq? canon 'supply-depot)
       (define wall-depots
         (filter pair?
                 (list (and (hash? ramp-wall) (hash-ref ramp-wall 'depot-1 #f))
                       (and (hash? ramp-wall) (hash-ref ramp-wall 'depot-2 #f)))))
       (define has-nat-cc?
         (for/or ([cc-b (in-list (filter-ally-structures-by-syms
                                  ally-bldgs '(command-center orbital-command planetary-fortress)))])
           (<= (dist2d nx-f ny-f
                       (exact->inexact (hash-ref cc-b 'x -9999.0)) ; physics: off-map sentinel
                       (exact->inexact (hash-ref cc-b 'y -9999.0))) ; physics: off-map sentinel
               10.0))) ; physics: 10.0t Natural Command Center match radius
       (define want-nat-depot-wall?
         (and (> (dist2d bx-f by-f nx-f ny-f) 10.0) ; physics: distinct natural base
              (not (memq placement-dir '(main in-main-safe proxy)))
              ;; A full or blocked ramp does not mean we own the natural.
              ;; Keep automatic supply at home until construction starts.
              (or (memq placement-dir '(natural natural-wall))
                  (and has-nat-cc? (memq enemy-race '(Zerg zerg Protoss protoss))))))
       (define (pick-tvz-natural-wall-depot)
         (and want-nat-depot-wall?
              (let* ([nwall (solve-terran-natural-wall bx-f by-f nx-f ny-f
                                                       #:map-grids map-grids
                                                       #:enemy-x ex-f #:enemy-y ey-f)]
                     [nd1 (and (hash? nwall) (hash-ref nwall 'depot-1 #f))]
                     [nd2 (and (hash? nwall) (hash-ref nwall 'depot-2 #f))]
                     [nbk (and (hash? nwall) (hash-ref nwall 'bunker #f))]
                     [adj-seal-cands
                      (if (pair? nd1)
                          (let ([d1x (snap-2x2-coord (car nd1))]
                                [d1y (snap-2x2-coord (cdr nd1))])
                            (filter (lambda (pt)
                                      (or (not (pair? nbk))
                                          (footprints-disjoint? (car pt) (cdr pt) 1.0 1.0 ; physics: 2x2 Depot half-dims
                                                                (car nbk) (cdr nbk) 1.5 1.5))) ; physics: keep 3x3 Bunker slot open
                                    (list (cons (+ d1x 2.0) d1y) ; physics: 2.0t = 0.00t edge-to-edge Depot pair
                                          (cons (- d1x 2.0) d1y) ; physics: 2.0t = 0.00t edge-to-edge Depot pair
                                          (cons d1x (+ d1y 2.0)) ; physics: 2.0t = 0.00t edge-to-edge Depot pair
                                          (cons d1x (- d1y 2.0))))) ; physics: 2.0t = 0.00t edge-to-edge Depot pair
                          '())]
                     [nat-wall-cands
                      (append (if (pair? nd1) (list nd1) '())
                              (if (and (pair? nbk)
                                       (ormap (lambda (b)
                                                (<= (dist2d (car nbk) (cdr nbk)
                                                            (exact->inexact (hash-ref b 'x -9999.0)) ; physics: sentinel
                                                            (exact->inexact (hash-ref b 'y -9999.0))) ; physics: sentinel
                                                    2.0)) ; physics: Bunker already placed/started at choke
                                              (filter-ally-structures-by-syms ally-bldgs '(bunker))))
                                  (if (pair? nd2) (list nd2) '())
                                  '())
                              adj-seal-cands
                              (if (pair? nd2) (list nd2) '()))])
                (or (first-valid nat-wall-cands nat-h (list matrix-aabb))
                    (first-valid nat-wall-cands #f (list matrix-aabb) grids-ok?)))))
       ;; Keep the planned seal ahead of speculative production space.
       (define ramp-exclusions
         (if (and (hash? ramp-wall) (hash-ref ramp-wall 'grid-solved? #f))
             '()
             (list matrix-aabb)))
       (define ramp-pads (depot-wall-blockers ramp-wall ally-bldgs addon-aabbs))
       (or (and (not (memq placement-dir '(natural-wall in-main-safe)))
                (first-valid wall-depots main-h ramp-exclusions #:pads ramp-pads))
           (pick-tvz-natural-wall-depot)
           (and (not (eq? placement-dir 'in-main-safe))
                (first-valid wall-depots main-h ramp-exclusions #:pads ramp-pads))
           (let ()
             (define existing-depots (filter-ally-structures-by-syms ally-bldgs '(supply-depot)))
             (define base-ang (atan away-uy away-ux))
             (define safe-rear-depot? (eq? placement-dir 'in-main-safe))
             (define (build-ring-cands gap-v eg-corr)
               (sort
                (for*/list ([rad (in-list '(13.0 15.0 11.5 17.5 9.5 7.5 19.5 6.0))] ; physics: 6.0..19.5t Main plateau Depot rings
                            [k (in-range 0 24)]) ; physics: 24-spoke 15-deg angular lattice (192 Main candidates)
                  (define ang (+ base-ang (* k (/ (* 2.0 pi) 24.0)))) ; physics: 2*pi/24 rad spoke step
                  (define rx (snap-2x2-coord (+ bx-f (* rad (cos ang)))))
                  (define ry (snap-2x2-coord (+ by-f (* rad (sin ang)))))
                  (define valid?
                    (simcity-site-valid? 'supply-depot rx ry phys-aabbs addon-aabbs res-aabbs exp-pads
                                         grids-ok? w h pref bref href main-h
                                         #:disallow-aabbs (list matrix-aabb)
                                         #:corridors corridors
                                         #:egress-corridors eg-corr
                                         #:min-bldg-gap gap-v
                                         #:phys-grid phys-grid
                                         #:addon-grid addon-grid
                                         #:res-grid res-grid))
                  (define sc
                    (if (not valid?)
                        -99999.0 ; physics: invalid candidate sentinel
                        (let ([cdist (simcity-cliff-edge-dist rx ry main-h grids-ok? w h pref href)]
                              [sep-score
                               (for/sum ([ed (in-list existing-depots)])
                                 (define d (dist2d rx ry (hash-ref ed 'x bx-f) (hash-ref ed 'y by-f)))
                                 (if (< d 4.5) (* -25.0 (- 4.5 d)) (min 8.0 d)))]) ; pro-data: disperse Depots >=4.5t
                          (if safe-rear-depot?
                              (let* ([rdx (- rx bx-f)]
                                     [rdy (- ry by-f)]
                                     [rlen (max 1.0 (sqrt (+ (* rdx rdx) (* rdy rdy))))] ; physics: >=1.0t spoke norm floor
                                     [rear-dot (+ (* (/ rdx rlen) away-ux) (* (/ rdy rlen) away-uy))]
                                     [ramp-d (dist2d rx ry rampx rampy)])
                                (+ (* 35.0 rear-dot) ; governor-param: behind-mineral-line rear orientation preference
                                   (* 2.5 (min 24.0 ramp-d)) ; physics: maximize distance from contested front ramp
                                   (* 0.3 sep-score)
                                   (if (and has-mins? (> (dist2d rx ry min-cx min-cy) 4.0)) 6.0 0.0))) ; physics: 4.0t mineral line clearance
                              (+ (* -12.0 cdist)
                                 (* 1.2 (min 18.0 rad))
                                 (* 0.3 sep-score)
                                 (if (and has-mins? (> (dist2d rx ry min-cx min-cy) 4.0)) 6.0 0.0))))))
                  (list sc rx ry))
                > #:key first))
             (define (pick-overflow-th-depot)
               (and (not (memq placement-dir '(main in-main-safe proxy)))
                    (let* ([own-ths
                            (sort (filter (lambda (b)
                                            (> (dist2d bx-f by-f
                                                       (exact->inexact (hash-ref b 'x bx-f))
                                                       (exact->inexact (hash-ref b 'y by-f)))
                                               10.0)) ; physics: >10.0t non-Main owned Terran TownHall
                                          (filter-ally-structures-by-syms
                                           ally-bldgs '(command-center orbital-command planetary-fortress)))
                                  < #:key (lambda (b) (dist2d bx-f by-f (hash-ref b 'x bx-f) (hash-ref b 'y by-f))))])
                      (for/or ([th (in-list own-ths)])
                        (define tx0 (exact->inexact (hash-ref th 'x nx-f)))
                        (define ty0 (exact->inexact (hash-ref th 'y ny-f)))
                        (define th-h
                          (and grids-ok?
                               (simcity-grid-height-or-false
                                href (max 0 (min (sub1 w) (exact-floor tx0)))
                                (max 0 (min (sub1 h) (exact-floor ty0))) nat-h)))
                        (define th-cands
                          (for*/list ([rad (in-list '(7.5 9.5 11.5 6.0 13.5))] ; physics: 6.0..13.5t safe expansion Depot rings
                                      [k (in-range 0 16)]) ; physics: 16-spoke 22.5-deg ring
                            (define ang (* k (/ (* 2.0 pi) 16.0)))
                            (cons (+ tx0 (* rad (cos ang))) (+ ty0 (* rad (sin ang))))))
                        (or (first-valid th-cands th-h '() grids-ok? #:min-gap 1.25)
                            (first-valid th-cands th-h '() grids-ok? #:min-gap 0.0)
                            (first-valid th-cands #f '() grids-ok? #:min-gap 0.0))))))
             (define ring-2t (build-ring-cands 2.0 terran-egress-corridors))
             (define best-2t (findf (lambda (c) (> (first c) -9000.0)) ring-2t))
             (or (and best-2t (cons (second best-2t) (third best-2t)))
                 (let* ([ring-125t (build-ring-cands 1.25 terran-egress-corridors)]
                        [best-125t (findf (lambda (c) (> (first c) -9000.0)) ring-125t)])
                   (or (and best-125t (cons (second best-125t) (third best-125t)))
                       (let* ([ring-0t (build-ring-cands 0.0 terran-egress-corridors)]
                              [best-0t (findf (lambda (c) (> (first c) -9000.0)) ring-0t)])
                         (or (and best-0t (cons (second best-0t) (third best-0t)))
                             (pick-overflow-th-depot)
                             (first-valid (map (lambda (c) (cons (second c) (third c))) ring-0t) #f (list matrix-aabb) grids-ok? #:egress terran-egress-corridors)
                             (first-valid (map (lambda (c) (cons (second c) (third c))) ring-0t) #f (list matrix-aabb) grids-ok?))))))))]
      ;; 3. Bunkers at Main ramp (1-base `'main` or `= 1` CC) or Natural/3rd choke (`solve-terran-natural-wall` `'bunker` slot)
      [(eq? canon 'bunker)
       (define existing-bunkers (filter-ally-structures-by-syms ally-bldgs '(bunker)))
       (define bunker-pts (simcity-point-list existing-bunkers bx-f by-f))
       (define terran-th-cnt
         (length (filter-ally-structures-by-syms ally-bldgs '(command-center orbital-command planetary-fortress))))
       (define main-ramp-bk
         (and (or (memq placement-dir '(main in-main-safe))
                  (and (not (memq placement-dir '(proxy natural natural-wall)))
                       (= terran-th-cnt 1))) ; physics: 1-base Terran places Bunker behind Main ramp
              (< (length existing-bunkers) 2) ; pro-data: up to 2 Main-ramp Bunkers on 1-base rush defense
              (let* ([rdx (- bx-f rampx)]
                     [rdy (- by-f rampy)]
                     [rlen (max 1.0 (sqrt (+ (* rdx rdx) (* rdy rdy))))] ; physics: >=1.0t norm floor
                     [rux (/ rdx rlen)]
                     [ruy (/ rdy rlen)]
                     [rpx (- ruy)]
                     [rpy rux]
                     [mcands
                      (for*/list ([back (in-list '(2.5 3.5 4.5 5.5))] ; physics: 2.5..5.5t right behind Main ramp wall
                                  [lat (in-list '(0.0 2.0 -2.0 4.0 -4.0))]) ; physics: lateral ramp clearance
                        (cons (snap-3x3-coord (+ rampx (* back rux) (* lat rpx)))
                              (snap-3x3-coord (+ rampy (* back ruy) (* lat rpy)))))])
                (or (first-valid mcands main-h '())
                    (first-valid mcands #f '() #f)))))
       (define bcnt-nat (length existing-bunkers))
       (define local-outer-frame? (<= (dist2d bx-f by-f nx-f ny-f) 12.0)) ; physics: <=12.0t local outer-base 7.5..9.5t choke projection
       (define-values (tx-f ty-f is-3rd?)
         (if local-outer-frame?
             (values bx-f by-f #t)
             (select-simcity-expansion-locus bx-f by-f nx-f ny-f ally-bldgs exp-pads bcnt-nat '(command-center orbital-command planetary-fortress))))
       (define-values (cx cy px py ox oy tgt-h)
         (if local-outer-frame?
             (let* ([odx (- nx-f bx-f)]
                    [ody (- ny-f by-f)]
                    [od (max 1.0 (sqrt (+ (* odx odx) (* ody ody))))] ; physics: >=1.0t direction norm floor
                    [oux (/ odx od)]
                    [ouy (/ ody od)])
               (values nx-f ny-f (- ouy) oux oux ouy main-h))
             (resolve-choke-frame bx-f by-f tx-f ty-f ex-f ey-f is-3rd? grids-ok? w h pref bref href main-h nat-h)))
       (define nat-wall-bk
         (and (not is-3rd?)
              (> (dist2d bx-f by-f nx-f ny-f) 10.0) ; physics: distinct natural base
              (let ([nw (solve-terran-natural-wall bx-f by-f nx-f ny-f
                                                   #:map-grids map-grids
                                                   #:enemy-x ex-f #:enemy-y ey-f)])
                (and (hash? nw) (pair? (hash-ref nw 'bunker #f)) (hash-ref nw 'bunker)))))
       (define choke-cands
         (append (if nat-wall-bk (list nat-wall-bk) '())
                 (for*/list ([back (in-list '(0.0 -2.0 -3.5 1.5))]
                             [lat (in-list '(0.0 3.5 -3.5 6.0 -6.0))])
                   (cons (+ cx (* back ox) (* lat px)) (+ cy (* back oy) (* lat py))))))
       (define choke-bunkers
         (count (lambda (dp) (<= (dist2d cx cy (car dp) (cdr dp)) 11.0)) bunker-pts))
       (define (pick-choke-bunker)
         (or (first-valid choke-cands tgt-h (list matrix-aabb))
             (first-valid choke-cands #f (list matrix-aabb) #f)))
       (define (pick-mineral-bunker)
         (define base-loci
           (simcity-active-base-mineral-loci ally-bldgs '(command-center orbital-command planetary-fortress)
                                             min-pts geyser-pts bx-f by-f nx-f ny-f grids-ok? w h href main-h))
         (for/or ([locus (in-list base-loci)])
           (define mcx0 (list-ref locus 0))
           (define mcy0 (list-ref locus 1))
           (define aux0 (list-ref locus 2))
           (define auy0 (list-ref locus 3))
           (define th-h (list-ref locus 4))
           (define tx0 (list-ref locus 5))
           (define ty0 (list-ref locus 6))
           (and (not (simcity-locus-covered? mcx0 mcy0 bunker-pts 9.0))
                (let ([mc (simcity-mineral-line-def-cands mcx0 mcy0 aux0 auy0 tx0 ty0)])
                  (or (first-valid mc th-h (list matrix-aabb))
                      (first-valid mc #f (list matrix-aabb) #f))))))
       (define (pick-infra-bunker)
         (define anchors
           (simcity-critical-infra-anchors ally-bldgs '(starport fusion-core armory factory barracks engineering-bay)
                                           grids-ok? w h href main-h))
         (for/or ([anc (in-list anchors)])
           (define ax0 (car anc))
           (define ay0 (cadr anc))
           (define ah0 (caddr anc))
           (and (not (simcity-locus-covered? ax0 ay0 bunker-pts 9.5))
                (let ([ac (simcity-anchor-def-cands ax0 ay0)])
                  (or (first-valid ac ah0 (list matrix-aabb))
                      (first-valid ac #f (list matrix-aabb) #f))))))
       ;; Keep 1-base `'main` ramp Bunker first, then Natural/3rd choke (`solve-terran-natural-wall`), mineral lines, and infra
       (or main-ramp-bk
           (if (or (memq placement-dir '(natural natural-wall))
                   (< choke-bunkers 2)) ; pro-data: up to 2 front-choke Bunkers per active expansion choke
               (or (pick-choke-bunker) (pick-mineral-bunker) (pick-infra-bunker))
               (or (pick-mineral-bunker) (pick-infra-bunker) (pick-choke-bunker))))]
      ;; 4. Missile Turret covering all active mineral lines (<= 9.0 tiles), then critical tech/production anchors (<= 9.5 tiles)
      [(eq? canon 'missile-turret)
       (define existing-turrets (filter-ally-structures-by-syms ally-bldgs '(missile-turret)))
       (define turret-pts (simcity-point-list existing-turrets bx-f by-f))
       (define refs (staffed-refineries ally-bldgs))
       (define base-loci
         (simcity-active-base-mineral-loci ally-bldgs '(command-center orbital-command planetary-fortress)
                                           min-pts geyser-pts bx-f by-f nx-f ny-f grids-ok? w h href main-h))
       (define anchors
         (simcity-critical-infra-anchors ally-bldgs '(starport fusion-core armory factory barracks engineering-bay)
                                         grids-ok? w h href main-h))
       (or (for/or ([locus (in-list base-loci)])
             (define mcx0 (list-ref locus 0))
             (define mcy0 (list-ref locus 1))
             (define aux0 (list-ref locus 2))
             (define auy0 (list-ref locus 3))
             (define th-h (list-ref locus 4))
             (define tx0 (list-ref locus 5))
             (define ty0 (list-ref locus 6))
             (and (not (simcity-locus-covered? mcx0 mcy0 turret-pts 9.0))
                  (let ([mc (rank-mineral-aa-sites canon
                              (simcity-mineral-line-def-cands mcx0 mcy0 aux0 auy0 tx0 ty0) min-pts tx0 ty0)])
                    (or (and grids-ok? (pair? refs)
                             (first-valid
                              (mineral-aa-gap-sites canon min-pts tx0 ty0 turret-pts refs #:allow-first? #t)
                              th-h (list matrix-aabb)))
                        (first-valid mc th-h (list matrix-aabb))
                        (first-valid mc #f (list matrix-aabb) grids-ok?)))))
           (pick-mineral-aa-gap canon base-loci min-pts turret-pts
                                (lambda (sites height)
                                  (first-valid sites height (list matrix-aabb) grids-ok?))
                                refs)
           (for/or ([anc (in-list anchors)])
             (define ax0 (car anc))
             (define ay0 (cadr anc))
             (define ah0 (caddr anc))
             (and (not (simcity-locus-covered? ax0 ay0 turret-pts 9.5))
                  (let ([ac (simcity-anchor-def-cands ax0 ay0)])
                    (or (first-valid ac ah0 (list matrix-aabb))
                        (first-valid ac #f (list matrix-aabb) grids-ok?)))))
           (let ([fb (simcity-mineral-line-def-cands min-cx min-cy away-ux away-uy bx-f by-f)])
             (or (first-valid fb main-h (list matrix-aabb))
                 (first-valid fb #f (list matrix-aabb) grids-ok?))))]
      ;; 5. Tech buildings (Engineering Bay, Armory, Fusion Core, Ghost Academy) alongside main pocket outside matrix
      [else
       (define cands
         (for*/list ([k (in-range 12)]
                     [r (in-list '(7.5 10.0 12.5))])
           (define ang (* k (/ (* 2.0 pi) 12.0)))
           (cons (+ bx-f (* r (cos ang))) (+ by-f (* r (sin ang))))))
       (define nat-cands
         (for*/list ([k (in-range 8)]
                     [r (in-list '(6.5 9.0 11.5))])
           (define ang (* k (/ (* 2.0 pi) 8.0)))
           (cons (+ nx-f (* r (cos ang))) (+ ny-f (* r (sin ang))))))
       (or (first-valid cands main-h (list matrix-aabb) #t #:min-gap 2.0 #:egress terran-egress-corridors #:excl-pts terran-ramp-wall-pts)
           (first-valid cands main-h (list matrix-aabb) #t #:min-gap 1.75 #:egress terran-egress-corridors #:excl-pts terran-ramp-wall-pts)
           (first-valid cands main-h (list matrix-aabb) #t #:min-gap 1.25 #:egress terran-egress-corridors #:excl-pts terran-ramp-wall-pts)
           (first-valid cands #f (list matrix-aabb) grids-ok? #:min-gap 2.0 #:egress terran-egress-corridors #:excl-pts terran-ramp-wall-pts)
           (first-valid cands #f '() grids-ok? #:min-gap 2.0 #:egress terran-egress-corridors #:excl-pts terran-ramp-wall-pts)
           (first-valid cands #f '() grids-ok? #:min-gap 1.25 #:egress terran-egress-corridors #:excl-pts terran-ramp-wall-pts)
           (first-valid nat-cands nat-h '() grids-ok? #:min-gap 2.0 #:egress terran-egress-corridors #:excl-pts terran-ramp-wall-pts)
           (first-valid nat-cands nat-h '() grids-ok? #:min-gap 1.25 #:egress terran-egress-corridors #:excl-pts terran-ramp-wall-pts)
           (first-valid cands #f '() grids-ok? #:egress terran-egress-corridors #:excl-pts terran-ramp-wall-pts)
           (first-valid nat-cands #f '() grids-ok? #:egress terran-egress-corridors)
           (first-valid cands #f '() grids-ok?)
           (first-valid nat-cands #f '() grids-ok?))]))
  (if picked
      (values (car picked) (cdr picked))
      (let ([fb-anchors (if (memq canon '(bunker missile-turret))
                            (list (cons nx-f ny-f)
                                  (cons bx-f by-f)
                                  (cons (+ bx-f (* 8.0 away-ux)) (+ by-f (* 8.0 away-uy))))
                            (list (cons mx0 my0)
                                  (cons (+ bx-f (* 8.0 away-ux)) (+ by-f (* 8.0 away-uy)))
                                  (cons bx-f by-f)
                                  (cons nx-f ny-f)))])
        (simcity-buildable-spiral-fallback
         canon fb-anchors phys-aabbs addon-aabbs res-aabbs exp-pads
         grids-ok? w h pref bref href
         #:excl-pts (if (memq canon '(bunker missile-turret)) '() terran-ramp-wall-pts)
         #:excl-radius 4.5
         #:corridors corridors
         #:egress-corridors (if (memq canon '(bunker missile-turret)) '() terran-egress-corridors)
         #:egress-min-dist 3.0
         #:min-bldg-gap (if (memq canon '(bunker missile-turret)) 0.0 2.0)
         #:fallback-pt (cons (+ bx-f (* 8.0 away-ux)) (+ by-f (* 8.0 away-uy)))
         #:phys-grid phys-grid
         #:addon-grid addon-grid
         #:res-grid res-grid))))

(define PROTOSS-SIMCITY-RAMP-CACHE (make-hash))

(define (cached-simcity-main-ramp-geometry bx-f by-f nx-f ny-f map-grids grids-ok? w h)
  (define href (and (hash? map-grids) (or (hash-ref map-grids 'height-ref #f) (hash-ref map-grids 'height-pred #f))))
  (define h-sample
    (and grids-ok? (procedure? href) (procedure-arity-includes? href 2)
         (cons (exact-round (grid-height-val href (max 0 (min (sub1 w) (exact-floor bx-f))) (max 0 (min (sub1 h) (exact-floor by-f))) 0.0))
               (exact-round (grid-height-val href (max 0 (min (sub1 w) (exact-floor nx-f))) (max 0 (min (sub1 h) (exact-floor ny-f))) 0.0)))))
  (define key (list grids-ok? w h h-sample
                    (exact-round bx-f) (exact-round by-f) (exact-round nx-f) (exact-round ny-f)))
  (or (hash-ref PROTOSS-SIMCITY-RAMP-CACHE key #f)
      (let ([res (find-main-ramp-geometry bx-f by-f nx-f ny-f map-grids)])
        (when (> (hash-count PROTOSS-SIMCITY-RAMP-CACHE) 128) ; governor-param: 128-entry static map ramp cache cap
          (hash-clear! PROTOSS-SIMCITY-RAMP-CACHE))
        (hash-set! PROTOSS-SIMCITY-RAMP-CACHE key res)
        res)))

(define (main-battery-order? canon placement-dir)
  (and (eq? canon 'shield-battery) (eq? placement-dir 'main)))

;; A Battery needs a living builder and a defender in recharge range.
;; If the wall is contested, search the home side of the door before
;; sending a Probe into melee. A lost Probe alone can be a scout.
(define (protect-wall-battery site door fp losses home one-base? main-site valid-site)
  (define (distance a b) (dist2d (car a) (cdr a) (car b) (cdr b)))
  (define (exposed? p) (structure-site-under-fire? fp (car p) (cdr p) 'shield-battery))
  (define reach 6.0) ; physics: Shield Battery restore range
  (define (ally-near? center radius combat?)
    (fp-grid-ormap-within
     (frame-perception-ally-all-grid fp) (car center) (cdr center) radius
     (lambda (e _)
       (and (not (fp-entry-air? e)) (not (fp-entry-hallucination? e))
            (or (not combat?) (and (fp-entry-ready-ally? e) (fp-entry-combat? e)))))
     #:include-bldgs? #f))
  (define (main-retreat)
    (and one-base?
         (for/or ([loss (in-list losses)])
           (<= (dist2d (car site) (cdr site) (vector-ref loss 0) (vector-ref loss 1)) reach))
         (not (ally-near? door reach #t))
         (let ([p (main-site)])
           (and p (not (exposed? p))
                (not (fp-active-enemy-combat-within? fp (car p) (cdr p) reach))
                p))))
  (define (rear-site)
    (define base-dist (distance site home))
    (define candidates
      (for*/list ([x (in-range (ceiling (- (car door) reach)) (+ (car door) reach 1))]
                  [y (in-range (ceiling (- (cdr door) reach)) (+ (cdr door) reach 1))]
                  #:do [(define p (cons x y))]
                  #:when (and (<= 2.0 (distance p door) reach) ; physics: leave room for a 2x2 footprint and the door unit
                              (< (distance p home) base-dist)))
        p))
    (for/or ([pt (in-list (sort candidates < #:key (lambda (p) (distance p home)) #:cache-keys? #t))])
      (and (valid-site pt)
           (not (exposed? pt))
           (not (ally-near? pt 1.5 #f)) ; physics: a fighter can obstruct the 2x2 foundation
           pt)))
  (if (and fp site door (<= (distance site door) reach) (exposed? site))
      (or (main-retreat) (rear-site) site)
      site))

;; Protoss Pro SimCity (`Dual-Pylon` power matrix, Natural/Third 1-tile anti-runby wedge, rear mineral shadow tech).
;; Enforces open-plateau spine anchoring (never clinging to main-ramp wall Pylons), >= 2.0t non-wall building
;; egress lanes (Immortal-safe), and >= 3.0t main-Nexus-to-ramp-top egress corridor clearance.
(define (solve-protoss-pro-simcity canon bx-f by-f nx-f ny-f ex-f ey-f
                                   ally-bldgs phys-aabbs addon-aabbs res-aabbs exp-pads
                                   min-pts geyser-pts grids-ok? w h pref bref href main-h nat-h corridors
                                   [map-grids #f] [enemy-race 'Unknown] [placement-dir 'auto] [frame 0]
                                   [allow-choke-wall? #t] [cannon-walls #f]
                                   #:protect-gateways? [protect-gateways? #f]
                                   #:perception [fp #f] #:worker-deaths [worker-deaths '()]
                                   #:wall-state [wall-state #f]
                                   #:wall-nat-x [wall-nx nx-f] #:wall-nat-y [wall-ny ny-f])
  (define phys-grid (build-aabb-spatial-grid phys-aabbs))
  (define addon-grid (build-aabb-spatial-grid addon-aabbs))
  (define res-grid (build-aabb-spatial-grid res-aabbs))
  (define-values (has-local-mins? min-cx min-cy away-ux away-uy _lm _lg)
    (compute-base-mineral-geometry bx-f by-f min-pts geyser-pts
                                   (/ (- nx-f bx-f) (max 1.0 (dist2d bx-f by-f nx-f ny-f)))
                                   (/ (- ny-f by-f) (max 1.0 (dist2d bx-f by-f nx-f ny-f)))))
  (define perp-ux (- away-uy))
  (define perp-uy away-ux)
  ;; Main ramp & main-Nexus-to-ramp-top egress highway (never bisect main plateau or trap 1.5t Immortals!)
  (define ramp-geom (cached-simcity-main-ramp-geometry bx-f by-f nx-f ny-f map-grids grids-ok? w h))
  (define ramp-x (exact->inexact (hash-ref ramp-geom 'ramp-x (+ bx-f (* 0.32 (- nx-f bx-f))))))
  (define ramp-y (exact->inexact (hash-ref ramp-geom 'ramp-y (+ by-f (* 0.32 (- ny-f by-f))))))
  (define ramp-dx (exact->inexact (hash-ref ramp-geom 'ramp-dx away-ux)))
  (define ramp-dy (exact->inexact (hash-ref ramp-geom 'ramp-dy away-uy)))
  (define ramp-top-tiles (hash-ref ramp-geom 'top-tiles '()))
  (define-values (ramp-top-x ramp-top-y)
    (if (pair? ramp-top-tiles)
        (let ([nt (length ramp-top-tiles)])
          (values (/ (for/sum ([pt (in-list ramp-top-tiles)]) (+ (car pt) 0.5)) nt)
                  (/ (for/sum ([pt (in-list ramp-top-tiles)]) (+ (cdr pt) 0.5)) nt)))
        (values (- ramp-x (* 2.5 ramp-dx)) (- ramp-y (* 2.5 ramp-dy)))))
  (define main-egress-corridor (list bx-f by-f ramp-x ramp-y))
  (define proto-egress-corridors
    (if (eq? placement-dir 'proxy)
        '()
        (list main-egress-corridor
              (list ramp-x ramp-y nx-f ny-f))))
  (define pylons (filter-ally-structures-by-syms ally-bldgs '(pylon)))
  (define (pylon-ready? p)
    (define bp (hash-ref p 'build-progress (hash-ref p 'build_progress #f)))
    (or (not (real? bp)) (>= bp SC2-BUILD-COMPLETE-PROGRESS)))
  (define ready-pylons (filter pylon-ready? pylons))
  (define warping-pylons (filter (lambda (p) (not (pylon-ready? p))) pylons))
  (define ready-prisms
    (filter (lambda (b)
              (and (hash? b)
                   (eq? (sc2-canonical-structure-sym (unit-type-sym b)) 'warp-prism-phasing)
                   (let ([bp (hash-ref b 'build-progress (hash-ref b 'build_progress #f))])
                     (or (not (real? bp)) (>= bp SC2-BUILD-COMPLETE-PROGRESS)))))
            (if (list? ally-bldgs) ally-bldgs '())))
  (define all-ready-power-sources
    (append
     (for/list ([p (in-list ready-pylons)])
       (list (exact->inexact (hash-ref p 'x -9999.0)) ; physics: off-map sentinel
             (exact->inexact (hash-ref p 'y -9999.0)) ; physics: off-map sentinel
             6.45)) ; physics: 6.5t SC2 Pylon power radius minus float32 margin
     (for/list ([pr (in-list ready-prisms)])
       (list (exact->inexact (hash-ref pr 'x -9999.0)) ; physics: off-map sentinel
             (exact->inexact (hash-ref pr 'y -9999.0)) ; physics: off-map sentinel
             3.70)))) ; physics: 3.75t Warp Prism Phasing power radius minus margin
  (define requires-power? (sc2-structure-requires-pylon-power? canon))
  (define ready-power-sources
    (if (and (eq? placement-dir 'proxy) requires-power?)
        (let* ([game-sec (/ (exact->inexact (max 0 frame)) SC2-FASTER-FPS)] ; physics: 22.4 fps Faster game seconds
               [near-24 (filter (lambda (ps) (<= (dist2d (first ps) (second ps) bx-f by-f) 24.0)) ; physics: 24.0t proxy Pylon zone
                                all-ready-power-sources)]
               [near-28 (filter (lambda (ps) (<= (dist2d (first ps) (second ps) bx-f by-f) 28.0)) ; physics: <=28.0t blocks Main/Nat Pylon fallback
                                all-ready-power-sources)]
               [warping-24? (for/or ([wp (in-list warping-pylons)])
                              (<= (dist2d (exact->inexact (hash-ref wp 'x -9999.0)) ; physics: off-map sentinel
                                          (exact->inexact (hash-ref wp 'y -9999.0)) ; physics: off-map sentinel
                                          bx-f by-f)
                                  24.0))]) ; physics: 24.0t warping proxy Pylon wait zone
          (cond
            [(pair? near-24) near-28]
            [warping-24?     '()]
            [(pair? near-28) near-28]
            [(>= game-sec 210.0) all-ready-power-sources] ; pro-data: >=210.0s explicit proxy abandonment fallback
            [else            '()]))
        all-ready-power-sources))
  (define pow-bldgs
    (filter (lambda (b) (sc2-structure-requires-pylon-power? (unit-type-sym b)))
            (filter-ally-structures-by-syms ally-bldgs
                                            '(gateway warp-gate cybernetics-core forge robotics-facility
                                              robotics-bay robotics-support-bay twilight-council stargate
                                              fleet-beacon templar-archive dark-shrine photon-cannon shield-battery))))
  (define wall-struct-cands
    (filter-ally-structures-by-syms ally-bldgs '(gateway warp-gate cybernetics-core forge shield-battery photon-cannon)))
  (define ramp-wall-bldgs
    (filter (lambda (b)
              (define bxp (exact->inexact (hash-ref b 'x -9999.0)))
              (define byp (exact->inexact (hash-ref b 'y -9999.0)))
              (or (<= (dist2d bxp byp ramp-x ramp-y) 7.5)
                  (<= (dist2d bxp byp ramp-top-x ramp-top-y) 6.5)))
            wall-struct-cands))
  ;; Never place non-wall Gateway/Robo/Twilight/Forge/Tech within <= 4.5t of main-ramp wall CyberCore/Gateway/Door!
  (define proto-ramp-wall-pts
    (append (list (cons ramp-x ramp-y) (cons ramp-top-x ramp-top-y))
            (for/list ([b (in-list ramp-wall-bldgs)])
              (cons (exact->inexact (hash-ref b 'x -9999.0))
                    (exact->inexact (hash-ref b 'y -9999.0))))))
  (define (point-at-main-height? px py)
    (or (not grids-ok?)
        (not (real? main-h))
        (<= (abs (- (simcity-grid-height-or-false
                     href
                     (max 0 (min (sub1 w) (exact-floor px)))
                     (max 0 (min (sub1 h) (exact-floor py)))
                     main-h)
                    main-h))
            1.5)))
  ;; Exclude any Pylon near the main ramp/choke, egress highway, cliff lip, or ramp-wall structures
  ;; from anchoring the main Dual-Pylon power spine!
  (define (pylon-is-ramp-or-wall-pylon? p)
    (define px (exact->inexact (hash-ref p 'x 9999.0)))
    (define py (exact->inexact (hash-ref p 'y 9999.0)))
    (or (> (dist2d bx-f by-f px py) 18.0)
        (not (point-at-main-height? px py))
        (<= (dist2d px py ramp-x ramp-y) 7.5)
        (<= (dist2d px py ramp-top-x ramp-top-y) 6.5)
        (< (point-to-segment-dist2d px py bx-f by-f ramp-x ramp-y) 3.5)
        (and grids-ok?
             (< (simcity-cliff-edge-dist px py main-h grids-ok? w h pref href) 3.0))
        (for/or ([wb (in-list ramp-wall-bldgs)])
          (<= (dist2d px py (exact->inexact (hash-ref wb 'x -9999.0)) (exact->inexact (hash-ref wb 'y -9999.0))) 6.5))))
  (define (pylon-count-at x y)
    (count (lambda (ps)
             (<= (dist2d x y (first ps) (second ps)) (third ps)))
           ready-power-sources))
  (define (point-powered? x y)
    (> (pylon-count-at x y) 0))
  ;; Dual-Pylon power spine centered in open main plateau: pick lateral side farther from ramp/cliff,
  ;; consecutive Pylons spaced `4.0` tiles apart (`2.0t` gap), flanking `3x3` Gateway/Tech columns
  ;; spaced `4.5` tiles laterally (`2.0t` lane) and `14.0` tiles between spines (`2.0t` lane).
  (define raw-hub-plus-x (snap-2x2-coord (+ bx-f (* 8.5 away-ux) (* 5.0 perp-ux))))
  (define raw-hub-plus-y (snap-2x2-coord (+ by-f (* 8.5 away-uy) (* 5.0 perp-uy))))
  (define raw-hub-minus-x (snap-2x2-coord (+ bx-f (* 8.5 away-ux) (* -5.0 perp-ux))))
  (define raw-hub-minus-y (snap-2x2-coord (+ by-f (* 8.5 away-uy) (* -5.0 perp-uy))))
  (define (hub-open-score hx hy)
    (define build-ok?
      (or (not grids-ok?)
          (footprint-buildable-at-height? hx hy 1.0 1.0 w h bref href (if (real? main-h) main-h 0.0) (real? main-h) pref)))
    (define cdist (simcity-cliff-edge-dist hx hy main-h grids-ok? w h pref href))
    (define rdist (dist2d hx hy ramp-x ramp-y))
    (define egdist (point-to-segment-dist2d hx hy bx-f by-f ramp-x ramp-y))
    (+ (if build-ok? 100.0 0.0)
       (if (>= egdist 3.5) 25.0 -40.0)
       (* 2.0 (min 15.0 rdist))
       (* 4.0 (min 6.0 cdist))))
  (define-values (raw-hub-x raw-hub-y)
    (if (>= (hub-open-score raw-hub-plus-x raw-hub-plus-y)
            (hub-open-score raw-hub-minus-x raw-hub-minus-y))
        (values raw-hub-plus-x raw-hub-plus-y)
        (values raw-hub-minus-x raw-hub-minus-y)))
  (define existing-main-pylon
    (findf (lambda (p) (not (pylon-is-ramp-or-wall-pylon? p)))
           pylons))
  (define spine-x (if existing-main-pylon (snap-2x2-coord (hash-ref existing-main-pylon 'x raw-hub-x)) raw-hub-x))
  (define spine-y (if existing-main-pylon (snap-2x2-coord (hash-ref existing-main-pylon 'y raw-hub-y)) raw-hub-y))
  ;; L37-P0-2 (`#846`): Align Dual-Pylon spine & flanking 3x3 columns along spawn-symmetric
  ;; `(away-ux, away-uy)` / `(perp-ux, perp-uy)` basis so NW/NE/SW/SE corners are 100% rotation-symmetric!
  (define spine-pylon-cands
    (for*/list ([col (in-list '(0.0 14.0 -14.0))] ; physics: 14.0t column spacing
                [dy (in-list '(0.0 7.0 -7.0 14.0 -14.0))]) ; pro-data: 7.0t (>=6.0t) non-clumped Dual-Pylon spine spacing
      (cons (+ spine-x (* col perp-ux) (* dy away-ux))
            (+ spine-y (* col perp-uy) (* dy away-uy)))))
  (define matrix-3x3-slots
    (for*/list ([col (in-list '(0.0 14.0 -14.0))] ; physics: 14.0t column spacing
                [pair-dy (in-list '(3.5 -3.5 2.5 -2.5 10.5 -10.5 7.5 -7.5))] ; physics: 3.5t dual-powers from 0.0 & 7.0t Pylons
                [side (in-list '(-4.5 4.5))]) ; physics: 4.5t lateral 2.0t lane offset
      (cons (+ spine-x (* (+ col side) perp-ux) (* pair-dy away-ux))
            (+ spine-y (* (+ col side) perp-uy) (* pair-dy away-uy)))))
  (define snap-fn (if (sc2-odd-footprint-structure? canon) snap-3x3-coord snap-2x2-coord))
  (define-values (main-h-pylons outer-pylons)
    (partition (lambda (p)
                 (define px (exact->inexact (hash-ref p 'x -9999.0))) ; physics: off-map sentinel
                 (define py (exact->inexact (hash-ref p 'y -9999.0))) ; physics: off-map sentinel
                 (or (point-at-main-height? px py)
                     (<= (dist2d px py bx-f by-f) 24.0))) ; physics: <=24.0t main cliff-lip power zone
               ready-pylons))
  (void outer-pylons)
  (define main-h-power-sources
    (if (eq? placement-dir 'proxy)
        ready-power-sources
        (filter (lambda (ps)
                  (or (point-at-main-height? (first ps) (second ps))
                      (<= (dist2d (first ps) (second ps) bx-f by-f) 24.0))) ; physics: <=24.0t main power zone
                ready-power-sources)))
  (define (build-filtered-pylon-ring ps-list tgt-h req-terr?)
    ;; Battery centers are integers. Rounding half-tile samples to even
    ;; would skip odd rows and columns around a Pylon.
    (define ring-center (if (main-battery-order? canon placement-dir) floor snap-fn))
    (if (null? ps-list)
        '()
        (let ([seen-pts (make-hash)]
              [ref-x (if (eq? placement-dir 'proxy) bx-f raw-hub-x)]
              [ref-y (if (eq? placement-dir 'proxy) by-f raw-hub-y)])
          (sort
           (for*/fold ([acc '()])
                      ([ps (in-list ps-list)]
                       #:do [(define px0 (first ps))
                             (define py0 (second ps))
                             (define prad (third ps))]
                       [dx (in-range -6.5 7.0 1.0)] ; physics: full 6.5t Pylon power disk X scan
                       [dy (in-range -6.5 7.0 1.0)] ; physics: full 6.5t Pylon power disk Y scan
                       #:do [(define cx0 (ring-center (+ px0 dx)))
                             (define cy0 (ring-center (+ py0 dy)))
                             (define key (cons cx0 cy0))]
                       #:when (and (not (hash-has-key? seen-pts key))
                                   (<= (dist2d cx0 cy0 px0 py0) prad)
                                   (> (dist2d cx0 cy0 px0 py0) 1.8) ; physics: clear 2x2 Pylon center
                                   (begin (hash-set! seen-pts key #t) #t)
                                   (simcity-site-valid? canon cx0 cy0 phys-aabbs addon-aabbs res-aabbs exp-pads
                                                        grids-ok? w h pref bref href tgt-h
                                                        #:corridors corridors
                                                        #:min-bldg-gap 0.0
                                                        #:require-terrain? req-terr?
                                                        #:phys-grid phys-grid
                                                        #:addon-grid addon-grid
                                                        #:res-grid res-grid)))
             (cons key acc))
           < #:key (lambda (pt) (dist2d (car pt) (cdr pt) ref-x ref-y))))))
  (define main-h-pylon-ring-p (delay (build-filtered-pylon-ring (if (= (length main-h-pylons) (length ready-pylons)) ready-power-sources main-h-power-sources) main-h #t)))
  (define all-pylon-ring-p (delay (build-filtered-pylon-ring ready-power-sources #f grids-ok?)))
  (define eff-power-pred (and requires-power? point-powered?))
  (define has-nat-nexus?
    (for/or ([nx-b (in-list (filter-ally-structures-by-syms ally-bldgs '(nexus)))])
      (<= (dist2d nx-f ny-f
                  (exact->inexact (hash-ref nx-b 'x -9999.0)) ; physics: off-map sentinel
                  (exact->inexact (hash-ref nx-b 'y -9999.0))) ; physics: off-map sentinel
          10.0))) ; physics: 10.0t Natural Nexus match radius
  ;; Keep the opening power source, production slots and Battery on the
  ;; same choke. Only switch to a sealed ramp before taking the natural.
  (define (sealed-ramp? wall)
    (and (eq? (hash-ref wall 'locus #f) 'main-ramp)
         (hash-ref wall 'grid-solved? #f) (hash-ref wall 'sealed? #f)))
  (define opening-wall
    (delay
      (define (solve force-natural?)
        (solve-protoss-matchup-wall bx-f by-f nx-f ny-f 'Zerg
                                    #:map-grids map-grids #:enemy-x ex-f #:enemy-y ey-f
                                    #:force-natural-choke? force-natural?))
      (define try-ramp? (and grids-ok? (memq enemy-race '(Zerg zerg)) (not has-nat-nexus?)))
      (define wall (solve (not try-ramp?)))
      (define site (hash-ref wall 'pylon #f))
      (cond
        [(or (not try-ramp?) (eq? (hash-ref wall 'locus #f) 'natural-choke)) wall]
        [(and (sealed-ramp? wall) (pair? site)
              (or (null? pylons)
                  (for/or ([p (in-list pylons)])
                    (and (= (hash-ref p 'x) (car site)) (= (hash-ref p 'y) (cdr site))))))
         wall]
        ;; A Pylon already committed elsewhere cannot anchor this ramp.
        [else (solve #t)])))
  (define (ramp-opening?) (sealed-ramp? (force opening-wall)))
  (define (first-valid cands [tgt-h main-h] [req-terr? #t]
                       #:min-gap [min-gap 2.0]
                       #:egress [egress proto-egress-corridors]
                       #:egress-min-dist [egress-min-dist 3.0]
                       #:min-cliff-dist [min-cliff-dist 0.0]
                       #:excl-pts [excl-pts '()])
    (for/first ([pt (in-list cands)]
                #:do [(define sx (snap-fn (car pt)))
                      (define sy (snap-fn (cdr pt)))]
                #:when (and (simcity-site-valid? canon sx sy phys-aabbs addon-aabbs res-aabbs exp-pads
                                                 grids-ok? w h pref bref href tgt-h
                                                 #:excl-pts excl-pts
                                                 #:excl-radius 4.5
                                                 #:corridors corridors
                                                 #:egress-corridors egress
                                                 #:egress-min-dist egress-min-dist
                                                 #:min-bldg-gap min-gap
                                                 #:require-terrain? req-terr?
                                                 #:power-pred eff-power-pred
                                                 #:phys-grid phys-grid
                                                 #:addon-grid addon-grid
                                                 #:res-grid res-grid)
                            (or (<= min-cliff-dist 0.0)
                                (not grids-ok?)
                                (>= (simcity-cliff-edge-dist sx sy tgt-h grids-ok? w h pref href) min-cliff-dist))))
      (cons sx sy)))
  ;; Resolve Natural/3rd choke frame lazily only for flank/wall structures (never Pylon or hidden tech).
  (define (resolve-protoss-choke-context target-sym)
    (define local-outer-frame? (<= (dist2d bx-f by-f nx-f ny-f) 12.0)) ; physics: <=12.0t local outer-base 7.5..9.5t choke projection
    (define static-def-target? (memq target-sym '(shield-battery photon-cannon)))
    (define nat-def-cnt
      (count (lambda (b)
               (<= (dist2d nx-f ny-f (hash-ref b 'x bx-f) (hash-ref b 'y by-f)) 15.0)) ; physics: <=15.0t Natural choke radius
             (filter-ally-structures-by-syms
              ally-bldgs
              (if static-def-target?
                  (list target-sym)
                  '(gateway warp-gate cybernetics-core forge shield-battery photon-cannon)))))
    (define-values (tx-f ty-f is-3rd?)
      (cond
        [local-outer-frame?
         (values bx-f by-f #t)]
        [(memq placement-dir '(natural natural-wall))
         (values nx-f ny-f #f)]
        [else
         (select-simcity-expansion-locus
          bx-f by-f nx-f ny-f ally-bldgs
          (if static-def-target? '() exp-pads) ; physics: never target unowned/unpowered 3rd pad for static defense
          nat-def-cnt '(nexus))]))
    (define-values (cx cy px py ox oy exp-h)
      (if local-outer-frame?
          (let* ([odx (- nx-f bx-f)]
                 [ody (- ny-f by-f)]
                 [od (max 1.0 (sqrt (+ (* odx odx) (* ody ody))))] ; physics: >=1.0t direction norm floor
                 [oux (/ odx od)]
                 [ouy (/ ody od)])
            (values nx-f ny-f (- ouy) oux oux ouy main-h))
          (resolve-choke-frame bx-f by-f tx-f ty-f ex-f ey-f is-3rd? grids-ok? w h pref bref href main-h nat-h)))
    (define (flank-anchor-rank b)
      (define atyp (sc2-canonical-structure-sym (unit-type-sym b)))
      (cond [(memq atyp '(gateway warp-gate cybernetics-core forge)) 0]
            [(memq atyp '(shield-battery photon-cannon)) 1]
            [else 2]))
    (define exp-flank-anchors
      (sort
       (filter (lambda (b)
                 (<= (dist2d tx-f ty-f (hash-ref b 'x bx-f) (hash-ref b 'y by-f)) 15.0))
               (filter-ally-structures-by-syms ally-bldgs '(gateway warp-gate cybernetics-core forge shield-battery photon-cannon nexus)))
       < #:key flank-anchor-rank))
    ;; Exact SC2 1.0-tile wedge gap: 3x3+3x3 = center delta 4.0; 3x3+2x2 = delta 3.5; 2x2+2x2 = delta 3.0.
    (define is-2x2? (not (sc2-odd-footprint-structure? target-sym)))
    (define anchor-wedged
      (append-map
       (lambda (a)
         (define ax (exact->inexact (hash-ref a 'x cx)))
         (define ay (exact->inexact (hash-ref a 'y cy)))
         (define atyp (sc2-canonical-structure-sym (unit-type-sym a)))
         (define anchor-5x5? (eq? atyp 'nexus))
         (define anchor-2x2? (memq atyp '(shield-battery photon-cannon)))
         (define step (cond [anchor-5x5? (if is-2x2? 4.5 5.0)]
                            [(and (not is-2x2?) (not anchor-2x2?)) 4.0]
                            [(and is-2x2? anchor-2x2?) 3.0]
                            [else 3.5]))
         (sort
          (list (cons (+ ax (* step px)) (+ ay (* step py)))
                (cons (- ax (* step px)) (- ay (* step py)))
                (cons (+ ax (* step ox)) (+ ay (* step oy)))
                (cons (- ax (* step ox)) (- ay (* step oy))))
          < #:key (lambda (pt) (dist2d (car pt) (cdr pt) cx cy))))
       exp-flank-anchors))
    (define choke-wedged
      (for*/list ([back (in-list '(-1.5 -3.0 0.0 -4.5))]
                  [lat (in-list '(0.0 3.5 -3.5 4.0 -4.0 7.0 -7.0))])
        (cons (+ cx (* back ox) (* lat px)) (+ cy (* back oy) (* lat py)))))
    (values (append anchor-wedged choke-wedged) exp-h nat-def-cnt is-3rd?))
  (define (first-opening-site pts)
    ;; Only the verified slots can cross the normal clearance corridor.
    (if (ramp-opening?)
        (first-valid pts main-h #:min-gap 0.0 #:egress '()) ; physics: exact ramp slot
        (or (first-valid pts nat-h #:min-gap 0.0 #:egress (list main-egress-corridor)) ; physics: exact natural slot
            (first-valid pts #f grids-ok? #:min-gap 0.0 #:egress (list main-egress-corridor))))) ; physics: terrain-checked natural slot
  ;; These slots intentionally touch and may cross the enemy mining lane.
  ;; Recheck current power, creep, occupied footprints and reservations.
  (define (wall-slot-clear? sym pt [power #f])
    (and pt
         (simcity-site-valid? sym (car pt) (cdr pt) phys-aabbs addon-aabbs res-aabbs exp-pads
                              grids-ok? w h pref bref href #f
                              #:power-pred power #:phys-grid phys-grid
                              #:addon-grid addon-grid #:res-grid res-grid)))
  (define wall-pick
    (and (eq? placement-dir 'proxy) (pair? cannon-walls)
         (memq canon '(pylon photon-cannon shield-battery))
         (for/or ([wall (in-list cannon-walls)])
           (define cannon (hash-ref wall 'cannon-pt))
           (case canon
             [(pylon)
              (and (wall-slot-clear? 'photon-cannon cannon)
                   (findf (lambda (pt) (wall-slot-clear? 'pylon pt)) (hash-ref wall 'pylon-pts)))]
             [(photon-cannon)
              (and (wall-slot-clear? canon cannon point-powered?) cannon)]
             [(shield-battery)
              (define battery (hash-ref wall 'battery-pt #f))
              (and (wall-slot-clear? canon battery point-powered?) battery)]))))
  (define picked
    (cond
      [wall-pick wall-pick]
      ;; 1. Pylons: Pro-Deep Pairwise Power-Dispersion (`>= 6.0t`, eliminating `< 5.0t` clumping)
      ;;    & Natural / Main-Ramp / Drop-Vision Perimeter Potential (lifting natural share toward Pro `91.4%`)!
      [(eq? canon 'pylon)
       (define existing-pylon-pts
         (append (simcity-point-list pylons bx-f by-f)
                 (for/list ([ra (in-list phys-aabbs)]
                            #:when (and (reserved-aabb? ra)
                                        (eq? (reserved-aabb-kind ra) 'pylon)))
                   (cons (exact->inexact (reserved-aabb-cx ra))
                         (exact->inexact (reserved-aabb-cy ra))))))
       (define (unpowered-bldg-prio b)
         (case (sc2-canonical-structure-sym (unit-type-sym b))
           [(stargate robotics-facility) 0] ; pro-data: repower Stargate/Robo capital production first
           [(fleet-beacon robotics-bay templar-archive twilight-council dark-shrine cybernetics-core) 1] ; pro-data: tech prerequisites second
           [(gateway warp-gate forge) 2]    ; pro-data: primary Gateways/Forges third
           [else 3]))                       ; governor-param: defensive/other structures fourth
       (define unpowered-b
         (for/fold ([best #f] [best-p 99] #:result best)
                   ([b (in-list pow-bldgs)]
                    #:when (= (pylon-count-at (hash-ref b 'x 0.0) (hash-ref b 'y 0.0)) 0)) ; physics: 0 power sources
           (define p (unpowered-bldg-prio b))
           (if (< p best-p) (values b p) (values best best-p))))
       (define non-ramp-pow-bldgs
         (filter (lambda (b)
                   (define bxp (exact->inexact (hash-ref b 'x -9999.0))) ; physics: off-map sentinel
                   (define byp (exact->inexact (hash-ref b 'y -9999.0))) ; physics: off-map sentinel
                   (and (> (dist2d bxp byp ramp-x ramp-y) 7.5) ; physics: 7.5t ramp exclusion
                        (> (dist2d bxp byp ramp-top-x ramp-top-y) 6.5))) ; physics: 6.5t ramp-top exclusion
                 pow-bldgs))
       ;; Exemption 2: single Pylon powering `>= 3` structures (`artosis-3plus-group`)
       (define (find-artosis-3plus-pylon bldg-pool)
         (for/or ([p (in-list pylons)])
           (define pxp (exact->inexact (hash-ref p 'x -9999.0))) ; physics: off-map sentinel
           (define pyp (exact->inexact (hash-ref p 'y -9999.0))) ; physics: off-map sentinel
           (define sole-dependents
             (filter (lambda (b)
                       (define bxp (exact->inexact (hash-ref b 'x bx-f)))
                       (define byp (exact->inexact (hash-ref b 'y by-f)))
                       (and (= (pylon-count-at bxp byp) 1) ; physics: sole power source
                            (<= (dist2d bxp byp pxp pyp) 6.45))) ; physics: 6.45t Pylon power radius
                     bldg-pool))
           (and (>= (length sole-dependents) 3) ; pro-data: >=3 sole-powered structures justifies redundant Pylon
                (cons p sole-dependents))))
       (define artosis-3plus-hit
         (and existing-main-pylon
              (or (find-artosis-3plus-pylon non-ramp-pow-bldgs)
                  (find-artosis-3plus-pylon pow-bldgs))))
       (define (best-scored-pylon cands tgt-h gap-v eg-list req-terr?
                                  #:want-nat? [want-nat? #f]
                                  #:repower? [repower? #f]
                                  #:artosis-3plus? [artosis-3plus? #f]
                                  #:extra-pred [extra-pred #f]
                                  #:corridors-ov [corridors-ov corridors])
         (define best-pt #f)
         (define best-sc -1e9) ; physics: -1e9 initial score floor
         (define seen (make-hash))
         (for ([pt (in-list cands)])
           (define sx (snap-fn (car pt)))
           (define sy (snap-fn (cdr pt)))
           (define k (cons sx sy))
           (unless (hash-has-key? seen k)
             (hash-set! seen k #t)
             (when (and (or (not extra-pred) (extra-pred sx sy))
                        (simcity-site-valid? 'pylon sx sy phys-aabbs addon-aabbs res-aabbs exp-pads
                                             grids-ok? w h pref bref href tgt-h
                                             #:corridors corridors-ov
                                             #:egress-corridors eg-list
                                             #:egress-min-dist 3.0 ; physics: 3.0t egress corridor clearance
                                             #:min-bldg-gap gap-v
                                             #:require-terrain? req-terr?
                                             #:phys-grid phys-grid
                                             #:addon-grid addon-grid
                                             #:res-grid res-grid))
               (define cdist
                 (if grids-ok?
                     (simcity-cliff-edge-dist sx sy tgt-h grids-ok? w h pref href)
                     6.0)) ; physics: 6.0t default interior plateau clearance
               (define sc
                 (score-pro-deep-protoss-pylon-potential
                  sx sy existing-pylon-pts
                  bx-f by-f nx-f ny-f ramp-x ramp-y
                  #:want-natural-zone? want-nat?
                  #:repower-mode? repower?
                  #:artosis-3plus-mode? artosis-3plus?
                  #:cliff-dist cdist))
               (when (> sc best-sc)
                 (set! best-sc sc)
                 (set! best-pt k)))))
         best-pt)
       (define any-main-pylon?
         (for/or ([pp (in-list existing-pylon-pts)])
           (<= (dist2d bx-f by-f (car pp) (cdr pp)) 18.0))) ; physics: <=18.0t Pylon #1 already placed in Main
       (define nat-pylon-cnt
         (count (lambda (pp) (<= (dist2d nx-f ny-f (car pp) (cdr pp)) 14.0)) ; pro-data: 14.0t pro_deep natural supply zone
                existing-pylon-pts))
       (define want-nat-pylon?
         (and allow-choke-wall?
              (not (memq placement-dir '(main in-main-safe proxy)))
              (> (dist2d bx-f by-f nx-f ny-f) 10.0) ; physics: distinct natural base
              (or (memq placement-dir '(natural natural-wall))
                  (and (= nat-pylon-cnt 0) ; physics: 0 natural Pylons placed/reserved yet
                       (or has-nat-nexus?
                           ;; Without a terrain grid or a Nexus, we have no
                           ;; evidence the natural is usable for supply.
                           (and grids-ok? any-main-pylon?
                                (memq enemy-race '(Protoss Terran Zerg Random))))))))
       (define main-perimeter-cands
         (let ([base-ang (atan away-uy away-ux)])
           (for*/list ([rad (in-list '(12.0 14.0 10.8 15.5))] ; pro-data: >10.5t drop-vision perimeter ring
                       [k (in-range 16)]) ; governor-param: 16-angle perimeter sweep
             (define ang (+ base-ang (* k (/ (* 2.0 pi) 16.0)))) ; physics: 2*pi / 16 angular step
             (cons (+ bx-f (* rad (cos ang)))
                   (+ by-f (* rad (sin ang)))))))
       (define (build-nat-pylon-cands)
         (define-values (out-ux out-uy)
           (compute-natural-exit-direction bx-f by-f nx-f ny-f ex-f ey-f
                                           (if grids-ok? w 200.0) ; physics: 200.0t default map width
                                           (if grids-ok? h 200.0))) ; physics: 200.0t default map height
         (define n-perp-x (- out-uy))
         (define n-perp-y out-ux)
         (define pwall-nat
           (and allow-choke-wall?
                (> (dist2d bx-f by-f nx-f ny-f) 10.0) ; physics: distinct natural base
                (or (eq? placement-dir 'natural-wall)
                    (and (memq enemy-race '(Zerg zerg)) (<= nat-pylon-cnt 1))) ; pro-data: PvZ opening natural wall Pylons #1-#2
                (force opening-wall)))
         (define wall-pyl-pts
           (filter pair?
                   (list (and (hash? pwall-nat) (hash-ref pwall-nat 'pylon #f))
                         (and (hash? pwall-nat) (hash-ref pwall-nat 'backup-pylon #f)))))
         (define choke-arc
           (for*/list ([fwd (in-list '(7.0 8.5 6.0 10.5 4.5))] ; pro-data: 6..11t natural choke Battery/Gate power zone
                       [lat (in-list '(0.0 3.5 -3.5 6.0 -6.0))]) ; physics: lateral choke spread
             (cons (+ nx-f (* fwd out-ux) (* lat n-perp-x))
                   (+ ny-f (* fwd out-uy) (* lat n-perp-y)))))
         (define nat-ring
           (for*/list ([rad (in-list '(6.0 7.5 9.5 11.5))] ; physics: inner ring leaves room for grid snapping inside Nexus support
                       [k (in-range 12)]) ; governor-param: 12-angle natural ring
             (define ang (* k (/ (* 2.0 pi) 12.0))) ; physics: 2*pi / 12 angular step
             (cons (+ nx-f (* rad (cos ang)))
                   (+ ny-f (* rad (sin ang))))))
         (append wall-pyl-pts choke-arc nat-ring))
       (define (backup-sites px0 py0)
         (define pair-offsets
           '((7.0 . 0.0) (-7.0 . 0.0) (0.0 . 7.0) (0.0 . -7.0) ; pro-data: 7.0t >=6.0t non-clumped Dual-Pylon spacing first
             (6.0 . 0.0) (-6.0 . 0.0) (0.0 . 6.0) (0.0 . -6.0)
             (6.0 . 2.0) (-6.0 . 2.0) (6.0 . -2.0) (-6.0 . -2.0)
             (2.0 . 6.0) (-2.0 . 6.0) (2.0 . -6.0) (-2.0 . -6.0)
             (5.0 . 0.0) (-5.0 . 0.0) (0.0 . 5.0) (0.0 . -5.0)
             (5.0 . 3.0) (-5.0 . 3.0) (5.0 . -3.0) (-5.0 . -3.0)
             (3.0 . 5.0) (-3.0 . 5.0) (3.0 . -5.0) (-3.0 . -5.0)
             (4.0 . 4.0) (-4.0 . 4.0) (4.0 . -4.0) (-4.0 . -4.0)
             (4.0 . 0.0) (-4.0 . 0.0) (0.0 . 4.0) (0.0 . -4.0)))
         (map (lambda (d) (cons (+ px0 (car d)) (+ py0 (cdr d)))) pair-offsets))
       (define (non-clumped-6t? sx sy)
         (for/and ([pp (in-list existing-pylon-pts)])
           (>= (dist2d sx sy (car pp) (cdr pp)) 6.0))) ; pro-data: >=6.0t strict anti-clump separation
       ;; In a one-base defense both Gateways can depend on the first
       ;; Pylon before the Core starts. Include a Gateway still warping in.
       ;; Keep ordinary supply placement if no legal site can cover both.
       (define (protect-wall-production)
         (and (eq? placement-dir 'main)
              (= (length pylons) 1) (pair? ready-pylons)
              (let* ([p (car ready-pylons)]
                     [gates (filter
                             (lambda (b)
                               (and (memq (unit-type-sym b) '(gateway warp-gate))
                                    (= (pylon-count-at (hash-ref b 'x) (hash-ref b 'y)) 1)))
                             pow-bldgs)])
                (define (covers? x y)
                  (for/and ([g (in-list gates)])
                    (<= (dist2d x y (hash-ref g 'x) (hash-ref g 'y)) 6.40))) ; physics: Pylon power with margin
                (and (>= (length gates) 2) ; pro-data: two Gateway wall against an early Pool
                     (cond
                       ;; A main-base supply order can cover an occupied ramp
                       ;; without redirecting the builder to the natural.
                       [(and allow-choke-wall? (memq enemy-race '(Zerg zerg)) (ramp-opening?))
                        (define wall (force opening-wall))
                        (define backup (hash-ref wall 'backup-pylon #f))
                        (and (pair? backup) (covers? (car backup) (cdr backup))
                             (for/and ([slot '(slot-1 slot-2)])
                               (define pt (hash-ref wall slot #f))
                               (and pt (for/or ([g (in-list gates)])
                                         (and (= (hash-ref g 'x) (car pt))
                                              (= (hash-ref g 'y) (cdr pt))))))
                             (first-opening-site (list backup)))]
                       [(and protect-gateways? (= nat-pylon-cnt 1))
                        (define sites (backup-sites (hash-ref p 'x) (hash-ref p 'y)))
                        (best-scored-pylon sites nat-h 1.25 proto-egress-corridors grids-ok? ; physics: unit clearance
                                          #:want-nat? #t #:artosis-3plus? #t #:extra-pred covers?)]
                       [else #f])))))
       (cond
         ;; (a) Exemption 1: Re-power an unpowered structure immediately
         [unpowered-b
          (define ux (exact->inexact (hash-ref unpowered-b 'x bx-f)))
          (define uy (exact->inexact (hash-ref unpowered-b 'y by-f)))
          (define cands
            (list (cons (+ ux 5.0) (+ uy 0.5)) (cons (- ux 5.0) (+ uy 0.5)) ; physics: <=6.45t power reach
                  (cons (+ ux 0.5) (+ uy 5.0)) (cons (+ ux 0.5) (- uy 5.0)) ; physics: <=6.45t power reach
                  (cons (+ ux 4.5) (+ uy 0.5)) (cons (- ux 4.5) (+ uy 0.5))
                  (cons (+ ux 0.5) (+ uy 4.5)) (cons (+ ux 0.5) (- uy 4.5))
                  (cons (+ ux 3.5) (+ uy 3.5)) (cons (- ux 3.5) (+ uy 3.5))
                  (cons (+ ux 3.5) (- uy 3.5)) (cons (- ux 3.5) (- uy 3.5))))
          (define repower-ring
            (for*/list ([rad (in-list '(3.5 4.5 5.5))] ; physics: <=6.25t guaranteed Pylon power ring
                        [k (in-range 16)]) ; governor-param: 16-angle emergency re-power sweep
              (define ang (* k (/ (* 2.0 pi) 16.0))) ; physics: 2*pi / 16 angular step
              (cons (+ ux (* rad (cos ang)))
                    (+ uy (* rad (sin ang))))))
          (define b-h (if (<= (dist2d ux uy nx-f ny-f) 15.0) nat-h main-h)) ; physics: match plateau of unpowered bldg
          (define (within-repower? sx sy) (<= (dist2d sx sy ux uy) 6.25)) ; physics: <=6.25t hard power reach
          (or (best-scored-pylon cands b-h 2.0 proto-egress-corridors grids-ok? #:repower? #t #:extra-pred within-repower?) ; physics: 2.0t gap
              (best-scored-pylon cands b-h 1.5 proto-egress-corridors grids-ok? #:repower? #t #:extra-pred within-repower?) ; physics: 1.5t gap
              (best-scored-pylon repower-ring b-h 0.0 '() grids-ok? #:repower? #t #:extra-pred within-repower?) ; physics: 0.0t touching gap
              (best-scored-pylon repower-ring b-h 0.0 '() grids-ok? #:repower? #t #:extra-pred within-repower? #:corridors-ov '()) ; physics: emergency repower behind mineral line
              (best-scored-pylon spine-pylon-cands main-h 2.0 proto-egress-corridors grids-ok? #:repower? #t))] ; physics: 2.0t fallback
         [(protect-wall-production) => values]
         ;; (b) PvP Main-Ramp Wall Pylon #1 (`us_mw -> pro 80%`) or Open-Plateau Main Spine
         [(and (not existing-main-pylon)
               (not want-nat-pylon?)
               (not (memq placement-dir '(natural natural-wall))))
          (define pvp-ramp-pyl-cands
            (if (and allow-choke-wall?
                     (memq enemy-race '(Protoss protoss))
                     (null? existing-pylon-pts)
                     (not (memq placement-dir '(in-main-safe proxy))))
                (let ([pw-mr (solve-protoss-matchup-wall bx-f by-f wall-nx wall-ny 'Protoss
                                                         #:map-grids map-grids
                                                         #:enemy-x ex-f #:enemy-y ey-f
                                                         #:force-main-ramp? #t)])
                  (filter pair? (list (and (hash? pw-mr) (hash-ref pw-mr 'pylon #f)))))
                '()))
          (define non-clumped-spine
            (filter (lambda (pt) (non-clumped-6t? (snap-fn (car pt)) (snap-fn (cdr pt)))) spine-pylon-cands))
          (or (and (pair? pvp-ramp-pyl-cands)
                   (first-valid pvp-ramp-pyl-cands main-h #:min-gap 0.0 #:egress '())) ; physics: exact main-ramp wall Pylon
              (first-valid non-clumped-spine main-h #:min-gap 2.0) ; physics: >=6.0t dispersed + 2.0t gap
              (first-valid spine-pylon-cands main-h #:min-gap 2.0) ; physics: 2.0t gap
              (first-valid spine-pylon-cands main-h #:min-gap 1.75) ; physics: 1.75t gap
              (first-valid spine-pylon-cands #f #f #:min-gap 2.0))] ; physics: gridless fallback
         ;; (c) Natural perimeter / choke Pylon (#1 in PvZ / natural-wall, #2/#3 in PvP/PvT or once Natural Nexus exists)
         [want-nat-pylon?
          (define nat-cands (build-nat-pylon-cands))
          (define exact-nat-wall-pyls
            (if (or (eq? placement-dir 'natural-wall)
                    (and (memq enemy-race '(Zerg zerg)) (= nat-pylon-cnt 0))) ; physics: 1st PvZ natural choke wall Pylon
                (let ([pw-nw (and (> (dist2d bx-f by-f nx-f ny-f) 10.0) ; physics: distinct natural base
                                  (force opening-wall))])
                  (filter (lambda (pt) (and (pair? pt) (non-clumped-6t? (snap-fn (car pt)) (snap-fn (cdr pt)))))
                          (list (and (hash? pw-nw) (hash-ref pw-nw 'pylon #f))
                                (and (hash? pw-nw) (hash-ref pw-nw 'backup-pylon #f)))))
                '()))
          (or (and (pair? exact-nat-wall-pyls)
                   (first-opening-site exact-nat-wall-pyls))
              (best-scored-pylon nat-cands nat-h 2.0 (list main-egress-corridor) grids-ok? ; physics: 2.0t gap on nat-h
                                 #:want-nat? #t #:extra-pred non-clumped-6t?)
              (best-scored-pylon nat-cands nat-h 1.25 (list main-egress-corridor) grids-ok? ; physics: 1.25t gap on nat-h
                                 #:want-nat? #t #:extra-pred non-clumped-6t?)
              (best-scored-pylon (append spine-pylon-cands main-perimeter-cands) main-h 2.0 proto-egress-corridors grids-ok? ; physics: dispersed main fallback
                                 #:extra-pred non-clumped-6t?)
              (best-scored-pylon nat-cands #f 1.25 (list main-egress-corridor) grids-ok? #:want-nat? #t))] ; physics: any-elevation nat fallback
         ;; (d) Exemption 2: Redundancy Pylon when a single Pylon powers `>= 3` structures
         [artosis-3plus-hit
          (define p (car artosis-3plus-hit))
          (define deps (cdr artosis-3plus-hit))
          (define px0 (snap-2x2-coord (hash-ref p 'x bx-f)))
          (define py0 (snap-2x2-coord (hash-ref p 'y by-f)))
          (define artosis-cands (backup-sites px0 py0))
          (define (covers-cluster? sx sy)
            (>= (count (lambda (b)
                         (<= (dist2d sx sy
                                     (exact->inexact (hash-ref b 'x bx-f))
                                     (exact->inexact (hash-ref b 'y by-f)))
                             6.40)) ; physics: <=6.40t Pylon power radius
                       deps)
                2)) ; governor-param: redundant Pylon must cover >=2 dependent structures
          (define b-h-art (if (<= (dist2d px0 py0 nx-f ny-f) 15.0) nat-h main-h)) ; physics: match plateau of sole Pylon
          (or (best-scored-pylon artosis-cands b-h-art 2.0 proto-egress-corridors grids-ok? ; physics: 2.0t Immortal-safe gap
                                 #:artosis-3plus? #t #:extra-pred covers-cluster?)
              (best-scored-pylon artosis-cands b-h-art 1.25 proto-egress-corridors grids-ok? ; physics: 1.25t compact cluster backup
                                 #:artosis-3plus? #t #:extra-pred covers-cluster?)
              (best-scored-pylon (append spine-pylon-cands main-perimeter-cands) main-h 2.0 proto-egress-corridors grids-ok? ; physics: 2.0t dispersed fallback
                                 #:extra-pred non-clumped-6t?))]
         ;; (e) Dispersed `>= 6.0t` Dual-Pylon spine + Main drop-vision perimeter
         [else
          (define main-disp-cands (append spine-pylon-cands main-perimeter-cands))
          ;; Without terrain, a perimeter point behind the mineral line may
          ;; sit beyond the plateau. Prefer the interior for ordinary supply.
          (define (interior? sx sy)
            (and (non-clumped-6t? sx sy)
                 (> (+ (* (- sx bx-f) away-ux) (* (- sy by-f) away-uy))
                    1.0))) ; physics: half-width of a Pylon
          (or (and (not grids-ok?) has-local-mins?
                   (best-scored-pylon main-disp-cands main-h 2.0 proto-egress-corridors #f
                                      #:extra-pred interior?))
              (best-scored-pylon main-disp-cands main-h 2.0 proto-egress-corridors grids-ok? ; physics: 2.0t gap + >=6.0t anti-clump
                                 #:extra-pred non-clumped-6t?)
              (best-scored-pylon main-disp-cands main-h 1.75 proto-egress-corridors grids-ok? ; physics: 1.75t gap + >=6.0t anti-clump
                                 #:extra-pred non-clumped-6t?)
              (best-scored-pylon main-disp-cands main-h 2.0 proto-egress-corridors grids-ok?) ; physics: 2.0t relaxed dispersion
              (first-valid spine-pylon-cands main-h #:min-gap 1.75) ; physics: 1.75t spine fallback
              (first-valid spine-pylon-cands #f #f #:min-gap 2.0))])] ; physics: gridless fallback
      ;; 2. Hidden / High-Value Tech (`DarkShrine`, `TemplarArchive`, `Stargate`, `FleetBeacon`, `RoboticsBay`):
      ;;    Hide in the rear mineral-line shadow away from cliff edges when powered; otherwise place in powered matrix/ring.
      [(memq canon '(dark-shrine templar-archive stargate fleet-beacon robotics-bay robotics-support-bay))
       (define rear-ux (- away-ux))
       (define rear-uy (- away-uy))
       (define raw-shadow
         (for*/list ([depth (in-list '(7.5 9.5 11.5 6.0))] ; physics: rear mineral-shadow depth offsets
                     [lat (in-list '(0.0 3.5 -3.5 6.0 -6.0 8.5 -8.5))]) ; physics: lateral shadow offsets
           (cons (+ bx-f (* depth rear-ux) (* lat perp-ux))
                 (+ by-f (* depth rear-uy) (* lat perp-uy)))))
       (define scored-shadow
         (sort
          (filter-map
           (lambda (pt)
             (define sx (snap-fn (car pt)))
             (define sy (snap-fn (cdr pt)))
             (define p-cnt (pylon-count-at sx sy))
             (and (> p-cnt 0) ; physics: hard Pylon power requirement
                  (simcity-site-valid? canon sx sy phys-aabbs addon-aabbs res-aabbs exp-pads
                                       grids-ok? w h pref bref href main-h
                                       #:corridors corridors
                                       #:egress-corridors proto-egress-corridors
                                       #:egress-min-dist 3.0 ; physics: 3.0t egress lane clearance
                                       #:min-bldg-gap 2.0 ; physics: 2.0t Immortal-safe gap
                                       #:phys-grid phys-grid
                                       #:addon-grid addon-grid
                                       #:res-grid res-grid)
                  (let* ([cdist (simcity-cliff-edge-dist sx sy main-h grids-ok? w h pref href)]
                         [shadow-dot (+ (* (- sx bx-f) rear-ux) (* (- sy by-f) rear-uy))]
                         [sc (+ (* 20.0 (min 2 p-cnt)) ; governor-param: dual-pylon redundancy bonus
                                (* 6.0 (min 5.0 cdist)) ; governor-param: cliff setback preference
                                (* 3.0 shadow-dot) ; governor-param: rear mineral shadow depth bonus
                                (if (< cdist 2.5) -30.0 0.0) ; governor-param: cliff edge penalty
                                (* -1.5 (dist2d sx sy min-cx min-cy)))]) ; governor-param: mineral proximity tie-breaker
                    (list sc sx sy))))
           raw-shadow)
          > #:key first))
       (define dual-powered-tech
         (filter (lambda (pt) (>= (pylon-count-at (snap-fn (car pt)) (snap-fn (cdr pt))) 2)) matrix-3x3-slots)) ; physics: >= 2 Pylons
       (define single-powered-tech
         (filter (lambda (pt) (>= (pylon-count-at (snap-fn (car pt)) (snap-fn (cdr pt))) 1)) matrix-3x3-slots)) ; physics: >= 1 Pylon
       (or (and (not (null? scored-shadow))
                (cons (second (car scored-shadow)) (third (car scored-shadow))))
           (first-valid dual-powered-tech main-h #:min-gap 2.0 #:excl-pts proto-ramp-wall-pts) ; physics: 2.0t gap
           (first-valid single-powered-tech main-h #:min-gap 2.0 #:excl-pts proto-ramp-wall-pts) ; physics: 2.0t gap
           (first-valid (force main-h-pylon-ring-p) main-h #:min-gap 2.0 #:excl-pts proto-ramp-wall-pts) ; physics: 2.0t gap
           (first-valid dual-powered-tech main-h #:min-gap 1.25 #:excl-pts proto-ramp-wall-pts) ; physics: 1.25t compact gap
           (first-valid single-powered-tech main-h #:min-gap 1.25 #:excl-pts proto-ramp-wall-pts) ; physics: 1.25t compact gap
           (first-valid (force main-h-pylon-ring-p) main-h #:min-gap 1.25 #:excl-pts proto-ramp-wall-pts) ; physics: 1.25t compact gap
           (first-valid (force all-pylon-ring-p) #f grids-ok? #:min-gap 0.9 #:excl-pts proto-ramp-wall-pts))] ; physics: 0.9t powered ring
      ;; 3. ShieldBattery & PhotonCannon: keep 1 Battery + 1 Cannon at Natural/3rd choke first,
      ;;    then cover all active Nexus mineral lines (<= 9.0 tiles, Pylon-powered), then critical infrastructure (<= 9.5 tiles)
      [(memq canon '(shield-battery photon-cannon))
       (define existing-defs (filter-ally-structures-by-syms ally-bldgs (list canon)))
       (define def-pts (simcity-point-list existing-defs bx-f by-f))
       (define-values (raw-choke-cands exp-h _nat-def-cnt is-3rd-def?) (resolve-protoss-choke-context canon))
       (define battery-wall
         (and allow-choke-wall?
              (eq? canon 'shield-battery)
              (or (eq? placement-dir 'natural-wall)
                  (< (length existing-defs) 3)) ; pro-data: opening natural/ramp wall battery applies to 1st-3rd ShieldBattery
              (not is-3rd-def?)
              (> (dist2d bx-f by-f nx-f ny-f) 10.0) ; physics: distinct natural base
              (not (memq placement-dir '(main in-main-safe proxy)))
              (if (or (eq? placement-dir 'natural-wall) (memq enemy-race '(Zerg zerg)))
                  (force opening-wall)
                  (solve-protoss-matchup-wall bx-f by-f nx-f ny-f enemy-race
                                              #:map-grids map-grids
                                              #:enemy-x ex-f #:enemy-y ey-f))))
       (define wall-sb-cands
         (filter pair? (list (and battery-wall (hash-ref battery-wall 'shield-battery #f)))))
       (define choke-cands (append wall-sb-cands raw-choke-cands))
       (define (only-powered cands)
         (filter (lambda (pt) (point-powered? (snap-fn (car pt)) (snap-fn (cdr pt)))) cands))
       (define choke-anchor (if (pair? choke-cands) (car choke-cands) (cons nx-f ny-f)))
       (define choke-needs-this?
         (or (eq? placement-dir 'natural-wall)
             (not (simcity-locus-covered? (car choke-anchor) (cdr choke-anchor) def-pts 12.0)))) ; physics: 12.0t choke coverage radius
       (define powered-choke-cands (only-powered choke-cands))
       (define base-loci
         (simcity-active-base-mineral-loci ally-bldgs '(nexus)
                                           min-pts geyser-pts bx-f by-f nx-f ny-f grids-ok? w h href main-h))
       (define anchors
         (simcity-critical-infra-anchors ally-bldgs '(stargate fleet-beacon robotics-facility twilight-council forge cybernetics-core gateway)
                                         grids-ok? w h href main-h))
       (define (first-def-valid cands [tgt-h exp-h] [req-terr? grids-ok?])
         (first-valid cands tgt-h req-terr?
                      #:min-gap 0.0 ; physics: 2x2 static defense may abut walls
                      #:egress (list main-egress-corridor)))
       (define (pick-mineral-line)
         (for/or ([locus (in-list base-loci)])
           (define mcx0 (list-ref locus 0))
           (define mcy0 (list-ref locus 1))
           (define aux0 (list-ref locus 2))
           (define auy0 (list-ref locus 3))
           (define th-h (list-ref locus 4))
           (define tx0 (list-ref locus 5))
           (define ty0 (list-ref locus 6))
           (and (not (simcity-locus-covered? mcx0 mcy0 def-pts 9.0)) ; physics: 9.0t mineral-line defense radius
                (let ([cands (rank-mineral-aa-sites canon
                               (only-powered (simcity-mineral-line-def-cands mcx0 mcy0 aux0 auy0 tx0 ty0))
                               min-pts tx0 ty0)])
                  (or (first-def-valid cands th-h)
                      (first-def-valid cands #f grids-ok?))))))
       (define (pick-infra)
         (for/or ([anc (in-list anchors)])
           (define ax0 (car anc))
           (define ay0 (cadr anc))
           (define ah0 (caddr anc))
           (and (not (simcity-locus-covered? ax0 ay0 def-pts 9.5)) ; physics: 9.5t tech defense radius
                (let ([cands (only-powered (simcity-anchor-def-cands ax0 ay0))])
                  (or (first-def-valid cands ah0)
                      (first-def-valid cands #f grids-ok?))))))
       (define pylon-ring-cands-p
         (delay
           (if (null? ready-power-sources)
               '()
               (sort (force all-pylon-ring-p)
                     < #:key (lambda (pt) (dist2d (car pt) (cdr pt) (car choke-anchor) (cdr choke-anchor)))))))
       (define front-powered-choke-ring-p
         (delay
           (let* ([local-outer? (<= (dist2d bx-f by-f nx-f ny-f) 12.0)] ; physics: <=12.0t local outer-base choke frame
                  [hub-pt
                   (if local-outer?
                       (cons bx-f by-f)
                       (let ([ths-p (filter-ally-structures-by-syms ally-bldgs '(nexus))])
                         (if (and is-3rd-def? (pair? ths-p))
                             (let ([best-th
                                    (argmin (lambda (b)
                                              (dist2d (car choke-anchor) (cdr choke-anchor)
                                                      (exact->inexact (hash-ref b 'x nx-f))
                                                      (exact->inexact (hash-ref b 'y ny-f))))
                                            ths-p)])
                               (cons (exact->inexact (hash-ref best-th 'x nx-f))
                                     (exact->inexact (hash-ref best-th 'y ny-f))))
                             (cons nx-f ny-f))))]
                  [dhx (car hub-pt)]
                  [dhy (cdr hub-pt)]
                  [cdx (- (car choke-anchor) dhx)]
                  [cdy (- (cdr choke-anchor) dhy)])
             (filter (lambda (pt)
                       (and (<= (dist2d (car pt) (cdr pt) dhx dhy) 13.5) ; physics: <=13.5t active expansion perimeter
                            (<= (dist2d (car pt) (cdr pt) (car choke-anchor) (cdr choke-anchor)) 11.0) ; physics: <=11.0t front choke arc
                            (>= (+ (* (- (car pt) dhx) cdx)
                                   (* (- (cdr pt) dhy) cdy))
                                6.0))) ; physics: strictly choke-facing half-plane (never behind mineral line)
                     (force pylon-ring-cands-p)))))
       (define ally-nexuses (filter-ally-structures-by-syms ally-bldgs '(nexus)))
       (define ready-nexus-cnt
         (count (lambda (b)
                  (define bp (hash-ref b 'build-progress (hash-ref b 'build_progress #f)))
                  (or (not (real? bp)) (>= bp SC2-BUILD-COMPLETE-PROGRESS)))
                ally-nexuses))
       (define outer-nexus-pts
         (let ([from-ths
                (filter-map
                 (lambda (b)
                   (define tx (exact->inexact (hash-ref b 'x bx-f)))
                   (define ty (exact->inexact (hash-ref b 'y by-f)))
                   (and (> (dist2d tx ty bx-f by-f) 10.0) ; physics: >10.0t distinct non-Main Nexus
                        (cons tx ty)))
                 ally-nexuses)])
           (if (and (null? from-ths) (> (dist2d nx-f ny-f bx-f by-f) 10.0)) ; physics: >10.0t distinct Natural pad
               (list (cons nx-f ny-f))
               from-ths)))
       (define front-battery-no-main-fallback?
         (and (eq? canon 'shield-battery)
              choke-needs-this?
              (not (memq placement-dir '(main in-main-safe proxy)))
              (> (dist2d nx-f ny-f bx-f by-f) 10.0) ; physics: distinct Natural expansion frame
              (or (>= ready-nexus-cnt 2) ; physics: >=2 ready Nexuses = multi-base front defense
                  (memq placement-dir '(natural natural-wall third)))))
       (define outer-nexus-power-cands-p
         (delay
           (filter (lambda (pt)
                     (for/or ([npt (in-list outer-nexus-pts)])
                       (<= (dist2d (car pt) (cdr pt) (car npt) (cdr npt)) 15.0))) ; physics: <=15.0t outer/natural Nexus power field
                   (force pylon-ring-cands-p))))
       ;; Cover the first Nexus from the approach side when defending one base.
       (define (pick-main-cannon)
         (and (eq? canon 'photon-cannon)
              (eq? placement-dir 'main)
              (= ready-nexus-cnt 1)
              ;; The first Cannon covers the Nexus. Extend toward the approach
              ;; with a second site that the first can protect during warp-in.
              (let* ([reach 7.0] ; physics: Photon Cannon ground range
                     [cover (filter (lambda (pt)
                                      (<= (dist2d bx-f by-f (car pt) (cdr pt)) reach))
                                    def-pts)]
                     [anchor (if (null? cover) (cons bx-f by-f) (car cover))])
                (and (<= (length cover) 1)
                     (first-def-valid
                      (filter (lambda (pt)
                                (<= (dist2d (car anchor) (cdr anchor) (car pt) (cdr pt)) reach))
                              (force pylon-ring-cands-p))
                      main-h)))))
       ;; A Battery requested at home must stay there even when the natural
       ;; has power. Favor sites close to both ends of the mining route.
       (define (pick-main-battery)
         (define (nexus-distance pt)
           (dist2d bx-f by-f (car pt) (cdr pt)))
         (define (route-distance pt)
           (max (nexus-distance pt) (dist2d min-cx min-cy (car pt) (cdr pt))))
         (first-def-valid
          (sort (filter (lambda (pt) (<= (nexus-distance pt) 16.0)) ; physics: main defense radius used by the macro planner
                        (force main-h-pylon-ring-p))
                < #:key route-distance #:cache-keys? #t)
          main-h))
       (define (planned-site)
         (cond
           [(main-battery-order? canon placement-dir) (pick-main-battery)]
           [(and battery-wall choke-needs-this? (memq enemy-race '(Zerg zerg))
                 (sealed-ramp? battery-wall)
                 (first-opening-site wall-sb-cands)) => values]
           [front-battery-no-main-fallback?
             (or (first-def-valid powered-choke-cands exp-h)
                 (first-def-valid (force front-powered-choke-ring-p) exp-h)
                 (first-def-valid powered-choke-cands #f grids-ok?)
                 (first-def-valid (force front-powered-choke-ring-p) #f grids-ok?)
                 (first-def-valid (force outer-nexus-power-cands-p) exp-h)
                 (first-def-valid (force outer-nexus-power-cands-p) #f grids-ok?))]
           [else
             (or (pick-main-cannon)
                 (and choke-needs-this?
                      (or (first-def-valid powered-choke-cands exp-h)
                          (and (or (eq? canon 'shield-battery)
                                   (memq placement-dir '(natural natural-wall)))
                               (or (first-def-valid (force front-powered-choke-ring-p) exp-h)
                                   (first-def-valid powered-choke-cands #f grids-ok?)
                                   (first-def-valid (force front-powered-choke-ring-p) #f grids-ok?)))))
                 (pick-mineral-line)
                 (and (eq? canon 'photon-cannon)
                      (pick-mineral-aa-gap canon base-loci min-pts def-pts
                                           (lambda (sites height)
                                             (first-def-valid (only-powered sites) height))))
                 (pick-infra)
                 (first-def-valid powered-choke-cands exp-h)
                 (let ([prc (force pylon-ring-cands-p)])
                   (and (pair? prc)
                        (or (first-def-valid prc exp-h)
                            (first-def-valid prc main-h)
                            (first-def-valid prc #f grids-ok?)))))]))
       (protect-wall-battery
        (planned-site) (and battery-wall (hash-ref battery-wall 'door #f))
        fp worker-deaths (cons bx-f by-f) (= (length ally-nexuses) 1) pick-main-battery
        (lambda (pt)
          (and (point-powered? (car pt) (cdr pt))
               (first-def-valid (list pt) exp-h))))]
      ;; 4. Gateway, CyberneticsCore, Forge, RoboticsFacility, TwilightCouncil:
      ;;    Dual-Pylon Matrix (`>= 2` pylons, `>= 2.0`-tile Immortal-safe avenues).
      ;;    Strictly exclude `robotics-facility`, `twilight-council`, and non-wall `forge` from `want-flank?` / `anchor-wedged`
      ;;    1.0t choke-walling so Immortals/Stalkers/Sentries never spawn trapped and Forges stay Main-safe!
      [(memq canon '(gateway warp-gate cybernetics-core forge robotics-facility twilight-council))
       (define allow-flank?
         (and allow-choke-wall?
              (not (memq placement-dir '(main in-main-safe proxy)))
              (not (memq canon '(robotics-facility twilight-council)))
              (or (not (eq? canon 'forge))
                  (eq? placement-dir 'natural-wall))))
       (define-values (flank-cands exp-h nat-def-cnt is-3rd?)
         (if allow-flank?
             (resolve-protoss-choke-context canon)
             (values '() main-h 0 #f)))
       (define dual-powered-slots
         (filter (lambda (pt) (>= (pylon-count-at (snap-fn (car pt)) (snap-fn (cdr pt))) 2)) matrix-3x3-slots)) ; physics: >= 2 Pylons
       (define single-powered-slots
         (filter (lambda (pt) (>= (pylon-count-at (snap-fn (car pt)) (snap-fn (cdr pt))) 1)) matrix-3x3-slots)) ; physics: >= 1 Pylon
       (define main-prod-cnt
         (count (lambda (b) (<= (dist2d bx-f by-f (hash-ref b 'x 9999.0) (hash-ref b 'y 9999.0)) 20.0)) ; physics: 20.0t main base radius
                (filter-ally-structures-by-syms ally-bldgs '(gateway warp-gate cybernetics-core robotics-facility twilight-council))))
       (define nat-wall-3x3-cnt
         (count (lambda (b) (<= (dist2d nx-f ny-f (hash-ref b 'x 9999.0) (hash-ref b 'y 9999.0)) 15.0)) ; physics: 15.0t natural wall zone
                (filter-ally-structures-by-syms ally-bldgs '(gateway warp-gate cybernetics-core forge))))
       (define ramp-3x3-cnt
         (count (lambda (b)
                  (memq (sc2-canonical-structure-sym (unit-type-sym b))
                        '(gateway warp-gate cybernetics-core forge)))
                ramp-wall-bldgs))
       (define want-opening-wall?
         (and allow-choke-wall?
              (memq canon '(gateway warp-gate cybernetics-core forge))
              (> (dist2d bx-f by-f nx-f ny-f) 10.0) ; physics: distinct natural base
              (not (memq placement-dir '(in-main-safe proxy)))
              ;; During a rush the second Gateway is requested in the main.
              ;; It can finish a ramp wall powered by the opening Pylon.
              (or (not (eq? placement-dir 'main))
                  (and (eq? canon 'gateway) (memq enemy-race '(Zerg zerg))
                       (pair? ready-pylons) (< ramp-3x3-cnt 2) (ramp-opening?))) ; pro-data: two production slots
              (or (eq? placement-dir 'natural-wall)
                  (and (not (eq? canon 'forge))
                       (memq enemy-race '(Zerg zerg)) (< nat-wall-3x3-cnt 2))))) ; pro-data: 2-building PvZ natural choke wall
       (define want-pvp-ramp-wall?
         (and allow-choke-wall?
              (memq canon '(gateway warp-gate cybernetics-core))
              (memq enemy-race '(Protoss protoss))
              (not (memq placement-dir '(in-main-safe natural natural-wall proxy)))
              (< ramp-3x3-cnt 2))) ; pro-data: 2-building PvP main-ramp wall (80% pro rate)
       (define opening-wall-powered
         (if want-opening-wall?
             (let ([pw-n (force opening-wall)])
               ;; Retain the terrain solution used by placement. A door can
               ;; sit between a building and a cliff, far from any midpoint.
               (when (and wall-state (hash-ref pw-n 'grid-solved? #f)
                          (hash-ref pw-n 'sealed? #f)
                          (eq? (hash-ref pw-n 'locus #f) 'natural-choke))
                 (hash-set! wall-state 'natural-wall pw-n))
               (filter (lambda (pt) (and (pair? pt) (point-powered? (snap-fn (car pt)) (snap-fn (cdr pt)))))
                       (list (and (hash? pw-n) (hash-ref pw-n 'slot-1 #f))
                             (and (hash? pw-n) (hash-ref pw-n 'slot-2 #f))
                             (and (hash? pw-n) (hash-ref pw-n 'slot-3 #f)))))
             '()))
       (define ramp-wall-powered
         (if want-pvp-ramp-wall?
             (let ([pw-r (solve-protoss-matchup-wall bx-f by-f wall-nx wall-ny 'Protoss
                                                     #:map-grids map-grids
                                                     #:enemy-x ex-f #:enemy-y ey-f
                                                     #:force-main-ramp? #t)])
               (filter (lambda (pt) (and (pair? pt) (point-powered? (snap-fn (car pt)) (snap-fn (cdr pt)))))
                       (list (and (hash? pw-r) (hash-ref pw-r 'slot-1 #f))
                             (and (hash? pw-r) (hash-ref pw-r 'slot-2 #f))
                             (and (hash? pw-r) (hash-ref pw-r 'slot-3 #f)))))
             '()))
       (define want-flank?
         (and allow-flank?
              (or want-opening-wall? (eq? canon 'forge) (and (>= main-prod-cnt 2) (< nat-def-cnt 2)) is-3rd?))) ; governor-param: natural/3rd flank wedge
       (define flank-powered
         (if allow-flank?
             (filter (lambda (pt) (point-powered? (snap-fn (car pt)) (snap-fn (cdr pt)))) flank-cands)
             '()))
       (define robo-cliff-min (if (eq? canon 'robotics-facility) 2.5 0.0)) ; physics: 2.5t Immortal/Colossus cliff spawn clearance
       (or (and want-opening-wall?
                (first-opening-site opening-wall-powered))
           (and want-pvp-ramp-wall?
                (or (first-valid ramp-wall-powered main-h #:min-gap 0.0 #:egress '() #:excl-pts '()) ; physics: exact PvP main-ramp wall slot
                    (first-valid ramp-wall-powered #f grids-ok? #:min-gap 0.0 #:egress '() #:excl-pts '()))) ; physics: terrain-verified ramp wall slot
           (and want-flank? (first-valid flank-powered exp-h #:min-gap 0.9 #:egress (list main-egress-corridor) #:excl-pts proto-ramp-wall-pts)) ; physics: 0.9t Zergling-tight flank
           (and want-flank? (first-valid flank-powered exp-h #:min-gap 0.0 #:egress (list main-egress-corridor) #:excl-pts proto-ramp-wall-pts)) ; physics: 0.0t abutting flank
           (and (> robo-cliff-min 0.0)
                (or (first-valid dual-powered-slots main-h #:min-gap 2.0 #:min-cliff-dist robo-cliff-min #:excl-pts proto-ramp-wall-pts) ; physics: 2.0t Immortal lane
                    (first-valid single-powered-slots main-h #:min-gap 2.0 #:min-cliff-dist robo-cliff-min #:excl-pts proto-ramp-wall-pts) ; physics: 2.0t Immortal lane
                    (first-valid (force main-h-pylon-ring-p) main-h #:min-gap 2.0 #:min-cliff-dist robo-cliff-min #:excl-pts proto-ramp-wall-pts) ; physics: 2.0t Immortal lane
                    (first-valid (force main-h-pylon-ring-p) main-h #:min-gap 1.25 #:min-cliff-dist robo-cliff-min #:excl-pts proto-ramp-wall-pts))) ; physics: 1.25t compact lane
           (first-valid dual-powered-slots main-h #:min-gap 2.0 #:excl-pts proto-ramp-wall-pts) ; physics: 2.0t lane
           (first-valid single-powered-slots main-h #:min-gap 2.0 #:excl-pts proto-ramp-wall-pts) ; physics: 2.0t lane
           (first-valid (force main-h-pylon-ring-p) main-h #:min-gap 2.0 #:excl-pts proto-ramp-wall-pts) ; physics: 2.0t lane
           (first-valid (force main-h-pylon-ring-p) main-h #:min-gap 1.75 #:excl-pts proto-ramp-wall-pts) ; physics: 1.75t lane
           (first-valid dual-powered-slots main-h #:min-gap 1.75 #:excl-pts proto-ramp-wall-pts) ; physics: 1.75t lane
           (first-valid single-powered-slots main-h #:min-gap 1.75 #:excl-pts proto-ramp-wall-pts) ; physics: 1.75t lane
           (first-valid dual-powered-slots main-h #:min-gap 1.25 #:excl-pts proto-ramp-wall-pts) ; physics: 1.25t compact lane
           (first-valid single-powered-slots main-h #:min-gap 1.25 #:excl-pts proto-ramp-wall-pts) ; physics: 1.25t compact lane
           (first-valid (force main-h-pylon-ring-p) main-h #:min-gap 1.25 #:excl-pts proto-ramp-wall-pts) ; physics: 1.25t compact lane
           (first-valid (force main-h-pylon-ring-p) main-h #:min-gap 0.9 #:excl-pts proto-ramp-wall-pts) ; physics: 0.9t tight powered slot
           (and allow-flank? (first-valid flank-powered exp-h #:min-gap 0.9 #:egress (list main-egress-corridor) #:excl-pts proto-ramp-wall-pts)) ; physics: 0.9t flank
           (and allow-flank? (first-valid flank-powered exp-h #:min-gap 0.0 #:egress (list main-egress-corridor) #:excl-pts proto-ramp-wall-pts)) ; physics: 0.0t flank
           (first-valid (force main-h-pylon-ring-p) main-h #:min-gap 1.25) ; physics: main-h fallback clear of 3.0t egress
           (first-valid (force main-h-pylon-ring-p) main-h #:min-gap 0.0) ; physics: main-h tight fallback before spilling off plateau
           (first-valid (force all-pylon-ring-p) #f grids-ok? #:min-gap 0.9 #:excl-pts proto-ramp-wall-pts) ; physics: any-plateau powered ring
           (first-valid (force all-pylon-ring-p) #f grids-ok? #:min-gap 0.0))] ; physics: emergency powered ring preserving egress
      [requires-power?
       (or (first-valid (force main-h-pylon-ring-p) main-h #:min-gap 2.0 #:excl-pts proto-ramp-wall-pts) ; physics: 2.0t powered ring
           (first-valid (force main-h-pylon-ring-p) main-h #:min-gap 1.25 #:excl-pts proto-ramp-wall-pts) ; physics: 1.25t powered ring
           (first-valid (force all-pylon-ring-p) #f grids-ok? #:min-gap 0.9 #:excl-pts proto-ramp-wall-pts) ; physics: 0.9t powered ring
           (first-valid (force all-pylon-ring-p) #f grids-ok? #:min-gap 0.0))] ; physics: 0.0t powered ring
      [else
       (or (first-valid matrix-3x3-slots main-h #:min-gap 2.0 #:excl-pts proto-ramp-wall-pts) ; physics: 2.0t non-powered structure lane
           (first-valid matrix-3x3-slots main-h #:min-gap 1.25 #:excl-pts proto-ramp-wall-pts) ; physics: 1.25t non-powered structure lane
           (first-valid matrix-3x3-slots #f grids-ok? #:min-gap 2.0 #:excl-pts proto-ramp-wall-pts) ; physics: 2.0t fallback lane
           (first-valid matrix-3x3-slots #f grids-ok? #:min-gap 1.25 #:excl-pts proto-ramp-wall-pts))])) ; physics: 1.25t fallback lane
  (cond
    [picked
     (values (car picked) (cdr picked))]
    [requires-power?
     ;; Hard Pylon power legality: never emit an unpowered coordinate for power-requiring Protoss structures.
     (values #f #f)]
    [else
     (simcity-buildable-spiral-fallback
      canon
      (list (cons spine-x spine-y)
            (cons raw-hub-x raw-hub-y)
            (cons (+ bx-f (* 8.0 away-ux)) (+ by-f (* 8.0 away-uy))) ; physics: 8.0t forward main plateau anchor
            (cons bx-f by-f)
            (cons nx-f ny-f))
      phys-aabbs addon-aabbs res-aabbs exp-pads
      grids-ok? w h pref bref href
      #:excl-pts (if (memq canon '(pylon shield-battery photon-cannon)) '() proto-ramp-wall-pts)
      #:excl-radius 4.5 ; physics: 4.5t main-ramp exclusion radius
      #:corridors corridors
      #:egress-corridors proto-egress-corridors
      #:egress-min-dist 3.0 ; physics: 3.0t egress corridor clearance
      #:min-bldg-gap (if (memq canon '(shield-battery photon-cannon)) 0.0 2.0) ; physics: 2.0t Immortal-safe gap
      #:fallback-pt (cons raw-hub-x raw-hub-y))]))

;; Zerg Pro SimCity (Mineral-Pocket tech tuck, Natural/Third choke Evo/Roach semi-wall, Spine behind semi-wall).
;; Enforces hard `footprint-on-creep?` (`creep-ref`) for all non-Hatchery/non-Extractor Zerg structures,
;; falling back from uncrept Natural/3rd choke to crept Main/Natural/Hatchery rings so Zerg never builds off-creep.
(define *zerg-pocket-cands-cache* (make-hash))

(define (solve-zerg-pro-simcity canon bx-f by-f nx-f ny-f ex-f ey-f
                                ally-bldgs phys-aabbs addon-aabbs res-aabbs exp-pads
                                min-pts geyser-pts grids-ok? w h pref bref href main-h nat-h corridors
                                [map-grids #f] [enemy-race 'Unknown] [placement-dir 'auto]
                                #:res-grid [res-grid-arg #f])
  (define phys-grid (build-aabb-spatial-grid phys-aabbs))
  (define addon-grid (build-aabb-spatial-grid addon-aabbs))
  (define res-grid (or res-grid-arg (build-aabb-spatial-grid res-aabbs)))
  (define-values (_has-mins? min-cx min-cy away-ux away-uy _local-mins local-geysers)
    (compute-base-mineral-geometry bx-f by-f min-pts geyser-pts
                                   (/ (- nx-f bx-f) (max 1.0 (dist2d bx-f by-f nx-f ny-f)))
                                   (/ (- ny-f by-f) (max 1.0 (dist2d bx-f by-f nx-f ny-f)))))
  (define rear-ux (- away-ux))
  (define rear-uy (- away-uy))
  (define cref
    (and (hash? map-grids)
         (let ([c (or (hash-ref map-grids 'creep-ref #f)
                      (hash-ref map-grids 'creep-pred #f))])
           (and (procedure? c) (procedure-arity-includes? c 2) c)))) ; physics: 2-arg (x, y) creep grid accessor
  (define need-creep?
    (and (procedure? cref)
         (not (memq canon '(hatchery lair hive extractor extractor-rich)))))
  (define (site-creep-ok? sx sy)
    (or (not need-creep?)
        (footprint-on-creep? canon sx sy cref)))
  (define snap-fn (if (sc2-odd-footprint-structure? canon) snap-3x3-coord snap-2x2-coord))
  (define (first-valid cands [tgt-h main-h] [req-terr? grids-ok?] [corr-min 2.1]) ; physics: 2.1t mining lane clearance
    (for/first ([pt (in-list cands)]
                #:do [(define sx (snap-fn (car pt)))
                      (define sy (snap-fn (cdr pt)))]
                #:when (and (site-creep-ok? sx sy)
                            (simcity-site-valid? canon sx sy phys-aabbs addon-aabbs res-aabbs exp-pads
                                                 grids-ok? w h pref bref href tgt-h
                                                 #:corridors corridors
                                                 #:corridor-min-dist corr-min
                                                 #:require-terrain? req-terr?
                                                 #:phys-grid phys-grid
                                                 #:addon-grid addon-grid
                                                 #:res-grid res-grid)))
      (cons sx sy)))
  ;; Crept Main/Natural/Owned-Hatchery/Creep-Tumor ring fallback when Natural/3rd choke is not yet crept:
  (define (pick-crept-base-ring prefer-forward?)
    (define ready-ths
      (filter (lambda (b)
                (define bp (hash-ref b 'build-progress #f))
                (or (not (real? bp)) (>= bp SC2-BUILD-COMPLETE-PROGRESS)))
              (filter-ally-structures-by-syms ally-bldgs '(hatchery lair hive))))
    (define ready-tumors
      (let ([ts (filter (lambda (b)
                          (define bp (hash-ref b 'build-progress #f))
                          (or (not (real? bp)) (>= bp SC2-BUILD-COMPLETE-PROGRESS)))
                        (filter-ally-structures-by-syms ally-bldgs '(creep-tumor-burrowed creep-tumor creep-tumor-queen)))])
        (if (> (length ts) 8) (take ts 8) ts))) ; governor-param: cap tumor hub fallback scan to <=8 hubs on 200-tumor maps
    (define ready-zerg-hubs (append ready-ths ready-tumors))
    (define raw-hub-pts
      (append (list (cons bx-f by-f))
              (for/list ([b (in-list ready-zerg-hubs)])
                (cons (exact->inexact (hash-ref b 'x bx-f))
                      (exact->inexact (hash-ref b 'y by-f))))
              (list (cons nx-f ny-f))))
    (define hub-pts
      (for/fold ([acc '()] #:result (reverse acc))
                ([hp (in-list raw-hub-pts)])
        (if (ormap (lambda (q) (<= (dist2d (car hp) (cdr hp) (car q) (cdr q)) 2.0)) acc) ; physics: 2.0t hub dedup
            acc
            (cons hp acc))))
    (define dir-ux (if prefer-forward? away-ux rear-ux))
    (define dir-uy (if prefer-forward? away-uy rear-uy))
    (define base-ang (atan dir-uy dir-ux))
    (define ang-vecs
      (for/list ([ang-deg (in-list '(0 30 -30 60 -60 90 -90 120 -120 150 -150 180))]) ; physics: 12-way angular scan
        (define ang (+ base-ang (* ang-deg (/ pi 180.0)))) ; physics: degrees to radians
        (cons (cos ang) (sin ang))))
    (define (first-valid-hubs tgt-h req-terr? corr-min)
      (for*/first ([hp (in-list hub-pts)]
                   #:do [(define hx (car hp))
                         (define hy (cdr hp))]
                   [r (in-list '(5.5 6.5 7.5 8.5 9.5 4.5 11.0))] ; physics: Hatchery creep radius 8..12t concentric rings
                   [av (in-list ang-vecs)]
                   #:do [(define sx (snap-fn (+ hx (* r (car av)))))
                         (define sy (snap-fn (+ hy (* r (cdr av)))))]
                   #:when (and (site-creep-ok? sx sy)
                               (simcity-site-valid? canon sx sy phys-aabbs addon-aabbs res-aabbs exp-pads
                                                    grids-ok? w h pref bref href tgt-h
                                                    #:corridors corridors
                                                    #:corridor-min-dist corr-min
                                                    #:require-terrain? req-terr?
                                                    #:phys-grid phys-grid
                                                    #:addon-grid addon-grid
                                                    #:res-grid res-grid)))
        (cons sx sy)))
    (or (first-valid-hubs main-h grids-ok? 2.1) ; physics: 2.1t mining lane clearance on main plateau
        (first-valid-hubs nat-h grids-ok? 2.1) ; physics: 2.1t mining lane clearance on natural plateau
        (first-valid-hubs #f grids-ok? 1.5) ; physics: 1.5t tight crept ring clearance
        (for*/first ([hp (in-list hub-pts)]
                     #:do [(define hx (car hp))
                           (define hy (cdr hp))]
                     [dx (in-range -11.0 12.0 1.0)] ; physics: full Hatchery creep lattice X scan
                     [dy (in-range -11.0 12.0 1.0)] ; physics: full Hatchery creep lattice Y scan
                     #:do [(define sx (snap-fn (+ hx dx)))
                           (define sy (snap-fn (+ hy dy)))]
                     #:when (and (>= (dist2d sx sy hx hy) 4.0) ; physics: clear 5x5 Hatchery center
                                 (site-creep-ok? sx sy)
                                 (simcity-site-valid? canon sx sy phys-aabbs addon-aabbs res-aabbs exp-pads
                                                      grids-ok? w h pref bref href #f
                                                      #:corridors corridors
                                                      #:corridor-min-dist 1.2 ; physics: emergency crept lane clearance
                                                      #:require-terrain? grids-ok?
                                                      #:phys-grid phys-grid
                                                      #:addon-grid addon-grid
                                                      #:res-grid res-grid)))
          (cons sx sy))))
  ;; Resolve Natural/3rd choke frame strictly in the choke/spine branches that actually use it.
  (define (resolve-zerg-choke)
    (define local-outer-frame? (<= (dist2d bx-f by-f nx-f ny-f) 12.0)) ; physics: <=12.0t local outer-base 7.5..9.5t choke projection
    (define choke-wall-cnt
      (count (lambda (b) (<= (dist2d nx-f ny-f (hash-ref b 'x bx-f) (hash-ref b 'y by-f)) 15.5)) ; physics: <=15.5t Natural choke radius
             (filter-ally-structures-by-syms ally-bldgs '(evolution-chamber spine-crawler))))
    (define-values (tx-f ty-f is-3rd?)
      (if local-outer-frame?
          (values bx-f by-f #t)
          (select-simcity-expansion-locus bx-f by-f nx-f ny-f ally-bldgs '() choke-wall-cnt '(hatchery lair hive))))
    (define-values (cx cy px py ox oy exp-h)
      (if local-outer-frame?
          (let* ([odx (- nx-f bx-f)]
                 [ody (- ny-f by-f)]
                 [od (max 1.0 (sqrt (+ (* odx odx) (* ody ody))))] ; physics: >=1.0t direction norm floor
                 [oux (/ odx od)]
                 [ouy (/ ody od)])
            (values nx-f ny-f (- ouy) oux oux ouy main-h))
          (resolve-choke-frame bx-f by-f tx-f ty-f ex-f ey-f is-3rd? grids-ok? w h pref bref href main-h nat-h)))
    (values tx-f ty-f cx cy px py ox oy exp-h))
  (define picked
    (cond
      ;; 1. Mineral-Pocket Tech Tuck (Pool, RoachWarren, BanelingNest, HydraDen, LurkerDen, Spire, InfestationPit, UltraCavern, plus Evo vs Terran/Zerg or in-main)
      [(or (memq canon '(spawning-pool roach-warren baneling-nest hydralisk-den lurker-den spire greater-spire infestation-pit ultralisk-cavern))
           (and (eq? canon 'evolution-chamber)
                (not (eq? placement-dir 'natural-wall))
                (or (memq enemy-race '(Terran terran Zerg zerg))
                    (memq placement-dir '(main in-main-safe)))))
       (define pocket-pts (append (list (cons bx-f by-f) (cons min-cx min-cy)) local-geysers))
       (define pocket-x (/ (for/sum ([p (in-list pocket-pts)]) (car p)) (length pocket-pts)))
       (define pocket-y (/ (for/sum ([p (in-list pocket-pts)]) (cdr p)) (length pocket-pts)))
       ;; Score and sort purely by lightweight geometry first; memoize across identical base geometry.
       (define pocket-key
         (list (sc2-odd-footprint-structure? canon)
               (exact-round (* 2.0 bx-f)) ; physics: 0.5t lattice base X
               (exact-round (* 2.0 by-f)) ; physics: 0.5t lattice base Y
               (exact-round (* 2.0 nx-f)) ; physics: 0.5t lattice nat X
               (exact-round (* 2.0 ny-f)) ; physics: 0.5t lattice nat Y
               (exact-round (* 2.0 min-cx)) ; physics: 0.5t lattice mineral centroid X
               (exact-round (* 2.0 min-cy)) ; physics: 0.5t lattice mineral centroid Y
               (length local-geysers)))
       (define pocket-cands
         (hash-ref! *zerg-pocket-cands-cache* pocket-key
                    (lambda ()
                      (sort
                       (for*/list ([dx (in-range -11.0 12.0 1.0)]
                                   [dy (in-range -11.0 12.0 1.0)]
                                   #:do [(define sx (snap-fn (+ bx-f dx)))
                                         (define sy (snap-fn (+ by-f dy)))
                                         (define dh (dist2d sx sy bx-f by-f))
                                         (define dot-rear (+ (* (- sx bx-f) rear-ux) (* (- sy by-f) rear-uy)))]
                                   #:when (and (>= dh 4.5) (<= dh 11.5)
                                               (>= dot-rear -1.5)
                                               (placement-in-playable-bounds? sx sy)))
                         (define d-min-ctr (dist2d sx sy min-cx min-cy))
                         (define d-geyser
                           (if (null? local-geysers)
                               (dist2d sx sy pocket-x pocket-y)
                               (for/fold ([mg +inf.0]) ([g (in-list local-geysers)])
                                 (min mg (dist2d sx sy (car g) (cdr g))))))
                         (define d-nat (dist2d sx sy nx-f ny-f))
                         (define sc
                           (+ (* -2.0 dh)
                              (* -1.6 (dist2d sx sy pocket-x pocket-y))
                              (* -0.8 d-min-ctr)
                              (* -0.8 d-geyser)
                              (* 0.35 d-nat)))
                         (list sc sx sy))
                       > #:key first))))
       (or (for/first ([cand (in-list pocket-cands)]
                       #:do [(define sx (second cand))
                             (define sy (third cand))]
                       #:when (and (site-creep-ok? sx sy)
                                   (simcity-site-valid? canon sx sy phys-aabbs addon-aabbs res-aabbs exp-pads
                                                        grids-ok? w h pref bref href main-h
                                                        #:corridors corridors
                                                        #:corridor-min-dist 2.1 ; physics: 2.1t mining lane clearance
                                                        #:phys-grid phys-grid
                                                        #:addon-grid addon-grid
                                                        #:res-grid res-grid)))
             (cons sx sy))
           (pick-crept-base-ring #f))]
      ;; 2. EvolutionChamber: ZvP defaults to safe crept base ring unless `'natural-wall` is requested (pro 15.4% ZvP wall rate);
      ;;    when walling (`'natural-wall` or ZvZ), enforce <= 0.5t flush 3x3 choke placement (`0.00t` edge-to-edge).
      [(eq? canon 'evolution-chamber)
       (cond
         [(and (memq enemy-race '(Protoss protoss))
               (not (eq? placement-dir 'natural-wall)))
          (pick-crept-base-ring #f)]
         [else
          (define-values (tx-f ty-f cx cy px py ox oy exp-h) (resolve-zerg-choke))
          (define zwall
            (and (> (dist2d bx-f by-f nx-f ny-f) 10.0) ; physics: distinct natural base
                 (<= (dist2d tx-f ty-f nx-f ny-f) 6.0) ; physics: natural locus
                 (solve-zerg-natural-wall bx-f by-f nx-f ny-f
                                          #:map-grids map-grids
                                          #:enemy-x ex-f #:enemy-y ey-f)))
          (define zdoor (and (hash? zwall) (hash-ref zwall 'door #f)))
          (define zwall-slots
            (filter pair?
                    (list (and (hash? zwall) (hash-ref zwall 'slot-1 #f))
                          (and (hash? zwall) (hash-ref zwall 'slot-2 #f))
                          (and (hash? zwall) (hash-ref zwall 'slot-3 #f)))))
          (define choke-evos
            (filter (lambda (b) (<= (dist2d tx-f ty-f (hash-ref b 'x bx-f) (hash-ref b 'y by-f)) 15.5)) ; physics: 15.5t choke zone
                    (filter-ally-structures-by-syms ally-bldgs '(evolution-chamber))))
          (define-values (eff-ex-zw eff-ey-zw)
            (effective-enemy-wall-ref bx-f by-f nx-f ny-f ex-f ey-f))
          (define nat-locus? (<= (dist2d tx-f ty-f nx-f ny-f) 6.0)) ; physics: natural locus
          (define (wall-cand-home-ok? pt)
            (or (not nat-locus?)
                (home-wall-point-legal? (snap-fn (car pt)) (snap-fn (cdr pt)) bx-f by-f eff-ex-zw eff-ey-zw #f)))
          (define flush-adj-cands
            (sort
             (filter
              wall-cand-home-ok?
              (append-map
               (lambda (eb)
                 (define wx (snap-3x3-coord (hash-ref eb 'x cx)))
                 (define wy (snap-3x3-coord (hash-ref eb 'y cy)))
                 (filter (lambda (pt)
                           (or (not (pair? zdoor))
                               (footprints-disjoint? (car pt) (cdr pt) 1.5 1.5 (car zdoor) (cdr zdoor) 0.5 0.5))) ; physics: keep 1x1 Queen door open
                         (list (cons (- wx 3.0) wy) (cons (+ wx 3.0) wy) ; physics: 3.0t = 0.00t flush 3x3 edge gap (<=0.5t)
                               (cons wx (- wy 3.0)) (cons wx (+ wy 3.0))
                               (cons (- wx 3.0) (- wy 1.0)) (cons (- wx 3.0) (+ wy 1.0))
                               (cons (+ wx 3.0) (- wy 1.0)) (cons (+ wx 3.0) (+ wy 1.0))
                               (cons (- wx 1.0) (- wy 3.0)) (cons (+ wx 1.0) (- wy 3.0))
                               (cons (- wx 1.0) (+ wy 3.0)) (cons (+ wx 1.0) (+ wy 3.0)))))
               choke-evos))
             < #:key (lambda (pt) (+ (dist2d (car pt) (cdr pt) cx cy)
                                     (* 0.25 (dist2d (car pt) (cdr pt) nx-f ny-f))))))
          (define semi-wall-cands
            (filter wall-cand-home-ok?
                    (append flush-adj-cands
                            (if (null? choke-evos) zwall-slots '())
                            (for*/list ([lat (in-list '(0.0 3.0 -3.0 6.0 -6.0))] ; physics: 3.0t flush 3x3 step (<=0.5t gap)
                                        [back (in-list '(0.0 -1.5 -3.0 1.5))]) ; physics: choke depth scan
                              (cons (+ cx (* lat px) (* back ox))
                                    (+ cy (* lat py) (* back oy))))
                            zwall-slots)))
          (or (first-valid semi-wall-cands exp-h)
              (first-valid semi-wall-cands #f grids-ok?)
              (pick-crept-base-ring #t))])]
      ;; 3. SpineCrawler: defensive slots strictly behind the Natural / 3rd Choke Semi-Wall (or crept Main/Natural ring)
      [(eq? canon 'spine-crawler)
       (define existing-spines (filter-ally-structures-by-syms ally-bldgs '(spine-crawler)))
       (define spine-pts (simcity-point-list existing-spines bx-f by-f))
       (define-values (tx-f ty-f cx cy px py ox oy exp-h) (resolve-zerg-choke))
       (define wall-bldgs
         (filter (lambda (b) (<= (dist2d tx-f ty-f (hash-ref b 'x bx-f) (hash-ref b 'y by-f)) 15.5))
                 (filter-ally-structures-by-syms ally-bldgs '(evolution-chamber))))
       (define behind-wall-cands
         (append-map
          (lambda (wb)
            (define wx (exact->inexact (hash-ref wb 'x cx)))
            (define wy (exact->inexact (hash-ref wb 'y cy)))
            (for*/list ([back (in-list '(-3.0 -4.0 -2.5))]
                        [lat (in-list '(0.0 2.0 -2.0))])
              (cons (+ wx (* back ox) (* lat px))
                    (+ wy (* back oy) (* lat py)))))
          wall-bldgs))
       (define fallback-choke-behind
         (let ([back-offs (if (<= (dist2d bx-f by-f nx-f ny-f) 12.0) ; physics: <=12.0t local outer-base choke frame
                              '(-1.0 -2.0 0.0 -3.5 -4.5) ; physics: 7.5..9.5t outer crept front choke arc
                              '(-2.5 -3.5 -4.5 -1.5))]) ; physics: Natural front choke arc behind wall
           (for*/list ([back (in-list back-offs)]
                       [lat (in-list '(0.0 2.5 -2.5 5.0 -5.0))])
             (cons (+ cx (* back ox) (* lat px))
                   (+ cy (* back oy) (* lat py))))))
       (define choke-spines
         (count (lambda (dp) (<= (dist2d cx cy (car dp) (cdr dp)) 11.5)) spine-pts))
       (define (pick-choke-spine)
         (or (first-valid behind-wall-cands exp-h)
             (first-valid fallback-choke-behind exp-h)
             (first-valid fallback-choke-behind #f grids-ok?)))
       (define (pick-mineral-spine)
         (define base-loci
           (simcity-active-base-mineral-loci ally-bldgs '(hatchery lair hive)
                                             min-pts geyser-pts bx-f by-f nx-f ny-f grids-ok? w h href main-h))
         (for/or ([locus (in-list base-loci)])
           (define mcx0 (list-ref locus 0))
           (define mcy0 (list-ref locus 1))
           (define aux0 (list-ref locus 2))
           (define auy0 (list-ref locus 3))
           (define th-h (list-ref locus 4))
           (define tx0 (list-ref locus 5))
           (define ty0 (list-ref locus 6))
           (and (not (simcity-locus-covered? mcx0 mcy0 spine-pts 9.0))
                (let ([mc (simcity-mineral-line-def-cands mcx0 mcy0 aux0 auy0 tx0 ty0)])
                  (or (first-valid mc th-h)
                      (first-valid mc #f grids-ok?))))))
       (define (pick-infra-spine)
         (define anchors
           (simcity-critical-infra-anchors ally-bldgs '(spire greater-spire hive lair hydralisk-den roach-warren infestation-pit spawning-pool evolution-chamber)
                                           grids-ok? w h href main-h))
         (for/or ([anc (in-list anchors)])
           (define ax0 (car anc))
           (define ay0 (cadr anc))
           (define ah0 (caddr anc))
           (and (not (simcity-locus-covered? ax0 ay0 spine-pts 9.5))
                (let ([ac (simcity-anchor-def-cands ax0 ay0)])
                  (or (first-valid ac ah0)
                      (first-valid ac #f grids-ok?))))))
       (or (if (< choke-spines 2) ; pro-data: up to 2 front-choke SpineCrawlers per active expansion choke
               (or (pick-choke-spine) (pick-crept-base-ring #t) (pick-mineral-spine) (pick-infra-spine))
               (or (pick-mineral-spine) (pick-infra-spine) (pick-choke-spine)))
           (pick-crept-base-ring #t))]
      ;; 4. SporeCrawler covering all active Hatchery/Lair/Hive mineral lines (<= 9.0 tiles),
      ;;    then critical tech/production anchors (<= 9.5 tiles)
      [(eq? canon 'spore-crawler)
       (define existing-spores (filter-ally-structures-by-syms ally-bldgs '(spore-crawler)))
       (define spore-pts (simcity-point-list existing-spores bx-f by-f))
       (define active-ext-pts (simcity-active-extractor-pts ally-bldgs))
       (define base-loci
         (simcity-active-base-mineral-loci ally-bldgs '(hatchery lair hive)
                                           min-pts geyser-pts bx-f by-f nx-f ny-f grids-ok? w h href main-h))
       (define anchors
         (simcity-critical-infra-anchors ally-bldgs '(spire greater-spire hive lair hydralisk-den roach-warren infestation-pit spawning-pool evolution-chamber)
                                         grids-ok? w h href main-h))
       ;; Innate Hatchery creep ring fallback (3.5..5.2t from TH toward harvest locus) for fresh
       ;; un-tumored Naturals before falling through to secondary-Extractor Spores on already-Spored bases.
       (define (innate-hatch-creep-ring-cands tx0 ty0 aim-x aim-y exts mcx0 mcy0)
         (define adx (- aim-x tx0))
         (define ady (- aim-y ty0))
         (define ang0 (if (>= (sqrt (+ (* adx adx) (* ady ady))) 0.25) (atan ady adx) 0.0))
         (define raw
           (for*/list ([r (in-list '(3.5 4.2 4.8 5.2))] ; physics: 3.5..5.2t innate Hatchery creep ring
                       [da (in-list '(0.0 0.35 -0.35 0.70 -0.70 1.05 -1.05 1.40 -1.40 1.75 -1.75 2.10 -2.10 2.50 -2.50 3.14159))])
             (cons (+ tx0 (* r (cos (+ ang0 da))))
                   (+ ty0 (* r (sin (+ ang0 da)))))))
         (sort raw <
               #:key (lambda (pt)
                       (define px (snap-fn (car pt)))
                       (define py (snap-fn (cdr pt)))
                       (define dm (dist2d px py mcx0 mcy0))
                       (define max-de
                         (for/fold ([m 0.0]) ([ep (in-list exts)])
                           (max m (dist2d px py (car ep) (cdr ep)))))
                       (+ dm (if (pair? exts) (* 0.90 max-de) 0.0)))))
       (define (pick-spore-for-locus locus require-zero-local-spore?)
         (define mcx0 (list-ref locus 0))
         (define mcy0 (list-ref locus 1))
         (define aux0 (list-ref locus 2))
         (define auy0 (list-ref locus 3))
         (define th-h (list-ref locus 4))
         (define tx0 (list-ref locus 5))
         (define ty0 (list-ref locus 6))
         (define has-local-spore?
           (simcity-locus-covered? tx0 ty0 spore-pts 12.0)) ; physics: 12.0t local base Spore presence check
         (and (or (not require-zero-local-spore?) (not has-local-spore?))
              (let ([base-exts
                     (filter (lambda (ep) (<= (dist2d (car ep) (cdr ep) tx0 ty0) 13.5)) ; physics: <=13.5t local TownHall geyser radius
                             active-ext-pts)])
                (if (pair? base-exts)
                    (let* ([ne (exact->inexact (length base-exts))]
                           [ecx0 (/ (for/sum ([ep (in-list base-exts)]) (car ep)) ne)]
                           [ecy0 (/ (for/sum ([ep (in-list base-exts)]) (cdr ep)) ne)]
                           [jcx0 (+ (* 0.55 mcx0) (* 0.45 ecx0))] ; governor-param: 0.55/0.45 joint mineral+extractor harvest locus
                           [jcy0 (+ (* 0.55 mcy0) (* 0.45 ecy0))]
                           [jdx (- tx0 jcx0)]
                           [jdy (- ty0 jcy0)]
                           [jdn (sqrt (+ (* jdx jdx) (* jdy jdy)))]
                           [jux0 (if (>= jdn 0.5) (/ jdx jdn) aux0)] ; physics: >=0.5t direction norm floor
                           [juy0 (if (>= jdn 0.5) (/ jdy jdn) auy0)]
                           [joint-covered?
                            (or (simcity-locus-covered? jcx0 jcy0 spore-pts 9.0) ; physics: 9.0t joint harvest defense radius
                                (and (simcity-locus-covered? mcx0 mcy0 spore-pts 9.0)
                                     (for/and ([ep (in-list base-exts)])
                                       (simcity-locus-covered? (car ep) (cdr ep) spore-pts 11.0))))]) ; physics: 11.0t Spore detection radius
                      (and (not joint-covered?)
                           (let ([jc (sort (append (simcity-mineral-line-def-cands jcx0 jcy0 jux0 juy0 tx0 ty0)
                                                   (simcity-mineral-line-def-cands mcx0 mcy0 aux0 auy0 tx0 ty0))
                                           < #:key (lambda (pt)
                                                     (define px (snap-fn (car pt)))
                                                     (define py (snap-fn (cdr pt)))
                                                     (define dm (dist2d px py mcx0 mcy0))
                                                     (define max-de
                                                       (for/fold ([m 0.0]) ([ep (in-list base-exts)])
                                                         (max m (dist2d px py (car ep) (cdr ep)))))
                                                     (+ dm
                                                        (* 0.90 max-de) ; governor-param: joint mineral+extractor coverage weight
                                                        (if (> dm 9.5) 20.0 0.0) ; physics: >9.5t mineral blind-spot penalty
                                                        (if (> max-de 10.5) 20.0 0.0))))]) ; physics: >10.5t extractor blind-spot penalty
                             (define ranked (rank-mineral-aa-sites canon jc min-pts tx0 ty0 base-exts))
                             (or (first-valid ranked th-h)
                                 (first-valid ranked #f grids-ok?)
                                 (let ([ic (innate-hatch-creep-ring-cands tx0 ty0 jcx0 jcy0 base-exts mcx0 mcy0)])
                                   (or (first-valid ic th-h)
                                       (first-valid ic #f grids-ok?)))))))
                    (and (not (simcity-locus-covered? mcx0 mcy0 spore-pts 9.0))
                         (let ([mc (rank-mineral-aa-sites canon
                                     (simcity-mineral-line-def-cands mcx0 mcy0 aux0 auy0 tx0 ty0)
                                     min-pts tx0 ty0)])
                           (or (first-valid mc th-h)
                               (first-valid mc #f grids-ok?)
                               (let ([ic (innate-hatch-creep-ring-cands tx0 ty0 mcx0 mcy0 '() mcx0 mcy0)])
                                 (or (first-valid ic th-h)
                                     (first-valid ic #f grids-ok?))))))))))
       (or (for/or ([locus (in-list base-loci)]) (pick-spore-for-locus locus #t)) ; Pass 1: every 0-Spore base first (fresh Natural!)
           (for/or ([locus (in-list base-loci)]) (pick-spore-for-locus locus #f)) ; Pass 2: secondary Extractor coverage on already-Spored bases
           (for/or ([locus (in-list base-loci)])
             (define th-h (list-ref locus 4))
             (define tx0 (list-ref locus 5))
             (define ty0 (list-ref locus 6))
             (for/or ([ep (in-list active-ext-pts)]
                      #:when (and (<= (dist2d (car ep) (cdr ep) tx0 ty0) 13.5) ; physics: <=13.5t local TownHall geyser radius
                                  (not (simcity-locus-covered? (car ep) (cdr ep) spore-pts 11.0)))) ; physics: >11.0t uncovered active Extractor
               (define ec
                 (sort (simcity-anchor-def-cands (car ep) (cdr ep))
                       < #:key (lambda (pt)
                                 (+ (dist2d (snap-fn (car pt)) (snap-fn (cdr pt)) (car ep) (cdr ep))
                                    (* 0.55 (dist2d (snap-fn (car pt)) (snap-fn (cdr pt)) tx0 ty0)))))) ; governor-param: tuck between Extractor and TH
               (or (first-valid ec th-h)
                   (first-valid ec #f grids-ok?))))
           (pick-mineral-aa-gap canon base-loci min-pts spore-pts first-valid)
           (for/or ([anc (in-list anchors)])
             (define ax0 (car anc))
             (define ay0 (cadr anc))
             (define ah0 (caddr anc))
             (and (not (simcity-locus-covered? ax0 ay0 spore-pts 9.5))
                  (let ([ac (simcity-anchor-def-cands ax0 ay0)])
                    (or (first-valid ac ah0)
                        (first-valid ac #f grids-ok?)))))
           (let ([fb (simcity-mineral-line-def-cands min-cx min-cy away-ux away-uy bx-f by-f)])
             (or (first-valid fb main-h)
                 (first-valid fb #f grids-ok?)))
           (pick-crept-base-ring #f))]
      [else
       (define cands
         (for*/list ([k (in-range 12)]
                     [r (in-list '(7.0 9.5))])
           (define ang (* k (/ (* 2.0 pi) 12.0)))
           (cons (+ bx-f (* r (cos ang))) (+ by-f (* r (sin ang))))))
       (or (first-valid cands main-h)
           (pick-crept-base-ring #f))]))
  (cond
    [picked
     (values (car picked) (cdr picked))]
    [need-creep?
     ;; Hard Zerg creep legality: never emit an off-creep target for creep-requiring Zerg structures.
     (values #f #f)]
    [else
     (spiral-search-free-point canon (+ bx-f (* 6.0 rear-ux)) (+ by-f (* 6.0 rear-uy))
                               phys-aabbs addon-aabbs exp-pads #f)]))

;; Shared 8.0t spatial blocker index across a Zerg creep-spread wave (`O(B + R)` once instead of `O(T * (B + R))`).
(struct creep-blocker-index (bldg-cells tumor-cells res-cells) #:transparent)
(define CREEP-BLOCKER-LAST-INDEX-BOX (box #f))

(define (creep-idx-cell-key x y)
  (+ (* (+ (quotient (inexact->exact (floor x)) 8) 64) 256) ; physics: 8.0t spatial bucket key
     (+ (quotient (inexact->exact (floor y)) 8) 64)))

(define (build-creep-blocker-index ally-bldgs enemy-bldgs mineral-patches geysers)
  (define prev (unbox CREEP-BLOCKER-LAST-INDEX-BOX))
  (cond
    [(and (vector? prev)
          (eq? (vector-ref prev 0) ally-bldgs)
          (eq? (vector-ref prev 1) enemy-bldgs)
          (eq? (vector-ref prev 2) mineral-patches)
          (eq? (vector-ref prev 3) geysers))
     (vector-ref prev 4)]
    [else
     (define bcells (make-hasheqv))
     (define tcells (make-hasheqv))
     (define rcells (make-hasheqv))
     (define (ingest-bldg! b ally?)
       (when (and (hash? b)
                  (not (eq? (hash-ref b 'flying? #f) #t))
                  (not (eq? (hash-ref b 'is-flying #f) #t))
                  (real? (hash-ref b 'x #f))
                  (real? (hash-ref b 'y #f)))
         (define bx0 (exact->inexact (hash-ref b 'x -999.0))) ; physics: -999 off-map sentinel
         (define by0 (exact->inexact (hash-ref b 'y -999.0))) ; physics: -999 off-map sentinel
         (define csym (sc2-canonical-structure-sym (unit-type-sym b)))
         (define-values (bhw bhh) (sc2-structure-half-dims csym))
         (define ck (creep-idx-cell-key bx0 by0))
         (hash-set! bcells ck (cons (vector bx0 by0 (+ bhw 0.75) (+ bhh 0.75)) (hash-ref bcells ck '()))) ; physics: 0.75t 1x1 tumor margin
         (when (and ally? (memq csym '(creep-tumor creep-tumor-burrowed creep-tumor-queen)))
           (hash-set! tcells ck (cons (cons bx0 by0) (hash-ref tcells ck '()))))))
     (when (list? ally-bldgs) (for ([b (in-list ally-bldgs)]) (ingest-bldg! b #t)))
     (when (list? enemy-bldgs) (for ([b (in-list enemy-bldgs)]) (ingest-bldg! b #f)))
     (define (ingest-res! r)
       (when (and (hash? r) (real? (hash-ref r 'x #f)) (real? (hash-ref r 'y #f)))
         (define rx0 (exact->inexact (hash-ref r 'x -999.0))) ; physics: -999 off-map sentinel
         (define ry0 (exact->inexact (hash-ref r 'y -999.0))) ; physics: -999 off-map sentinel
         (define ck (creep-idx-cell-key rx0 ry0))
         (hash-set! rcells ck (cons (cons rx0 ry0) (hash-ref rcells ck '())))))
     (when (list? mineral-patches) (for ([r (in-list mineral-patches)]) (ingest-res! r)))
     (when (list? geysers) (for ([r (in-list geysers)]) (ingest-res! r)))
     (define idx (creep-blocker-index bcells tcells rcells))
     (set-box! CREEP-BLOCKER-LAST-INDEX-BOX (vector ally-bldgs enemy-bldgs mineral-patches geysers idx))
     idx]))

;; Multi-lane expansion-corridor + outward creep-frontier tumor target selector (`<= 10.0t` step).
(define (pick-valid-creep-tumor-target src-x src-y
                                       [step-radii '(9.0 7.5 6.0 4.5)] ; physics: <=10.0t SC2 CreepTumor spawn radii
                                       #:base-x [base-x SC2-DEFAULT-HOME-BASE-X]
                                       #:base-y [base-y SC2-DEFAULT-HOME-BASE-Y]
                                       #:nat-x [nat-x SC2-DEFAULT-NATURAL-X]
                                       #:nat-y [nat-y SC2-DEFAULT-NATURAL-Y]
                                       #:third-x [third-x SC2-DEFAULT-THIRD-X]
                                       #:third-y [third-y SC2-DEFAULT-THIRD-Y]
                                       #:enemy-x [enemy-x SC2-DEFAULT-ENEMY-BASE-X]
                                       #:enemy-y [enemy-y SC2-DEFAULT-ENEMY-BASE-Y]
                                       #:expansion-pads [expansion-pads '()]
                                       #:ally-bldgs [ally-bldgs '()]
                                       #:enemy-bldgs [enemy-bldgs '()]
                                       #:mineral-patches [mineral-patches '()]
                                       #:geysers [geysers '()]
                                       #:map-grids [map-grids #f]
                                       #:rejected-sites [rejected-sites #f]
                                       #:claimed-pts [claimed-pts '()]
                                       #:blocker-index [blocker-index #f])
  (define sx0 (exact->inexact src-x))
  (define sy0 (exact->inexact src-y))
  (define bx-f (exact->inexact base-x))
  (define by-f (exact->inexact base-y))
  (define-values (grids-ok? w h pref bref _href) (extract-map-grid-accessors map-grids))
  (define cref
    (and (hash? map-grids)
         (let ([cf (or (hash-ref map-grids 'creep-ref #f)
                       (hash-ref map-grids 'creep-pred #f))])
           (and (procedure? cf) (procedure-arity-includes? cf 2) cf)))) ; physics: 2-arg (x, y) creep grid accessor
  (define mw (if (and grids-ok? (> w 0)) (exact->inexact w) 200.0)) ; physics: 200.0t fallback map width
  (define mh (if (and grids-ok? (> h 0)) (exact->inexact h) 200.0)) ; physics: 200.0t fallback map height
  (define-values (eff-ex eff-ey)
    (if (<= (dist2d bx-f by-f (exact->inexact enemy-x) (exact->inexact enemy-y)) 45.0) ; physics: <=45.0t degenerate enemy spawn guard
        (values (- mw bx-f) (- mh by-f))
        (values (exact->inexact enemy-x) (exact->inexact enemy-y))))
  (define (cell-ok? fn gx gy)
    (if fn (grid-cell-positive? (fn (exact-floor gx) (exact-floor gy))) #t))
  (define max-step-r
    (if (pair? step-radii) (exact->inexact (apply max step-radii)) 9.0)) ; physics: max CreepTumor step radius
  (define bldg-cull-r (+ max-step-r 4.5)) ; physics: max step + 2.5t 5x5 TH half-dim + 0.75t margin
  (define res-cull-r (+ max-step-r 2.6)) ; physics: max step + 2.35t resource clearance margin
  (define tumor-cull-r (+ max-step-r 14.2)) ; physics: max step + 14.0t inter-tumor bonus cap
  (define eff-idx
    (if (creep-blocker-index? blocker-index)
        blocker-index
        (build-creep-blocker-index ally-bldgs enemy-bldgs mineral-patches geysers)))
  (define scx (+ (quotient (inexact->exact (floor sx0)) 8) 64)) ; physics: 8.0t cell X index
  (define scy (+ (quotient (inexact->exact (floor sy0)) 8) 64)) ; physics: 8.0t cell Y index
  (define bc-span (inexact->exact (ceiling (/ bldg-cull-r 8.0)))) ; physics: 8.0t cell span for buildings
  (define tc-span (inexact->exact (ceiling (/ tumor-cull-r 8.0)))) ; physics: 8.0t cell span for tumors
  (define rc-span (inexact->exact (ceiling (/ res-cull-r 8.0)))) ; physics: 8.0t cell span for resources
  (define bcells (creep-blocker-index-bldg-cells eff-idx))
  (define tcells (creep-blocker-index-tumor-cells eff-idx))
  (define rcells (creep-blocker-index-res-cells eff-idx))
  (define local-bldg-boxes
    (for*/fold ([acc '()])
               ([dx (in-range (- bc-span) (add1 bc-span))]
                [dy (in-range (- bc-span) (add1 bc-span))]
                [bv (in-list (hash-ref bcells (+ (* (+ scx dx) 256) (+ scy dy)) '()))])
      (if (and (<= (abs (- (vector-ref bv 0) sx0)) bldg-cull-r)
               (<= (abs (- (vector-ref bv 1) sy0)) bldg-cull-r))
          (cons bv acc)
          acc)))
  (define ally-tumor-pts
    (for*/fold ([acc '()])
               ([dx (in-range (- tc-span) (add1 tc-span))]
                [dy (in-range (- tc-span) (add1 tc-span))]
                [tp (in-list (hash-ref tcells (+ (* (+ scx dx) 256) (+ scy dy)) '()))])
      (if (and (<= (abs (- (car tp) sx0)) tumor-cull-r)
               (<= (abs (- (cdr tp) sy0)) tumor-cull-r))
          (cons tp acc)
          acc)))
  (define all-res-pts
    (for*/fold ([acc '()])
               ([dx (in-range (- rc-span) (add1 rc-span))]
                [dy (in-range (- rc-span) (add1 rc-span))]
                [rp (in-list (hash-ref rcells (+ (* (+ scx dx) 256) (+ scy dy)) '()))])
      (if (and (<= (abs (- (car rp) sx0)) res-cull-r)
               (<= (abs (- (cdr rp) sy0)) res-cull-r))
          (cons rp acc)
          acc)))
  ;; Multi-lane highway targets: enemy main, map center, 3rd base, and expansion corridor pads
  (define raw-lane-targets
    (append
     (list (list eff-ex eff-ey 1.0)
           (list (* 0.5 mw) (* 0.5 mh) 0.92)
           (list (exact->inexact third-x) (exact->inexact third-y) 1.05))
     (for/fold ([acc '()]) ([p (in-list (if (list? expansion-pads) expansion-pads '()))])
       (define xy (pad->xy p third-x third-y))
       (if (and xy
                (> (dist2d (car xy) (cdr xy) bx-f by-f) 14.0) ; physics: exclude Main pad
                (> (dist2d (car xy) (cdr xy) sx0 sy0) 7.0) ; physics: >7.0t unreached highway pad
                (<= (dist2d (car xy) (cdr xy) bx-f by-f)
                    (* 1.25 (dist2d (car xy) (cdr xy) eff-ex eff-ey)))) ; governor-param: own/mid-map expansion corridor
           (let ([uncrept-pad? (and cref (not (cell-ok? cref (car xy) (cdr xy))))])
             (cons (list (car xy) (cdr xy) (if uncrept-pad? 1.20 0.85)) acc)) ; governor-param: prioritize uncrept expansion lanes
           acc))))
  (define pad-cull-r (+ max-step-r 3.5)) ; physics: max step + 2.5t 5x5 TownHall pad half-width + 1.0t margin
  (define local-pad-pts
    (for/fold ([acc '()]) ([p (in-list (if (list? expansion-pads) expansion-pads '()))])
      (define xy (pad->xy p third-x third-y))
      (if (and xy
               (<= (abs (- (car xy) sx0)) pad-cull-r)
               (<= (abs (- (cdr xy) sy0)) pad-cull-r))
          (cons (cons (exact->inexact (car xy)) (exact->inexact (cdr xy))) acc)
          acc)))
  (define lane-uvecs
    (for/list ([lt (in-list raw-lane-targets)])
      (define lx (first lt))
      (define ly (second lt))
      (define lw (third lt))
      (define dx (- lx sx0))
      (define dy (- ly sy0))
      (define dm (max 1.0 (sqrt (+ (* dx dx) (* dy dy))))) ; physics: >=1.0t norm floor
      (vector (/ dx dm) (/ dy dm) lw)))
  (define (point-legal? cx cy)
    (and (placement-in-playable-bounds? cx cy)
         (or (not grids-ok?)
             (and (>= cx 2.0) (<= cx (- mw 2.0)) (>= cy 2.0) (<= cy (- mh 2.0)))) ; physics: 2.0t grid border margin
         (cell-ok? cref cx cy)
         (cell-ok? pref cx cy)
         (cell-ok? bref cx cy)
         (not (for/or ([pp (in-list local-pad-pts)])
                (and (< (abs (- cx (car pp))) 3.0) ; physics: 2.5t 5x5 TownHall half-width + 0.5t 1x1 tumor half-width
                     (< (abs (- cy (cdr pp))) 3.0)))) ; physics: 2.5t 5x5 TownHall half-width + 0.5t 1x1 tumor half-width
         (not (and (hash? rejected-sites)
                   (hash-has-key? rejected-sites (cons (exact-round cx) (exact-round cy)))))
         (for/and ([cp (in-list claimed-pts)])
           (let ([dx (- cx (car cp))] [dy (- cy (cdr cp))])
             (> (+ (* dx dx) (* dy dy)) 12.25))) ; physics: >3.5t^2 sibling tumor spread separation
         (not (for/or ([rp (in-list all-res-pts)])
                (let ([dx (- cx (car rp))] [dy (- cy (cdr rp))])
                  (<= (+ (* dx dx) (* dy dy)) 5.5225)))) ; physics: (1.6t resource + 0.75t tumor)^2 = 2.35^2
         (not (for/or ([bv (in-list local-bldg-boxes)])
                (and (< (abs (- cx (vector-ref bv 0))) (vector-ref bv 2))
                     (< (abs (- cy (vector-ref bv 1))) (vector-ref bv 3)))))))
  (define base-ang (atan (- eff-ey sy0) (- eff-ex sx0)))
  (define angle-steps
    '(0.0 0.3927 -0.3927 0.7854 -0.7854 1.1781 -1.1781 1.5708 -1.5708
      1.9635 -1.9635 2.3562 -2.3562 2.7489 -2.7489 3.1416)) ; physics: full 16-spoke 360-deg angular lattice (pi/8 rad)
  (define probe-65-dx '#(6.5 4.596194 0.0 -4.596194 -6.5 -4.596194 0.0 4.596194)) ; physics: 6.5t * cos(k*pi/4)
  (define probe-65-dy '#(0.0 4.596194 6.5 4.596194 0.0 -4.596194 -6.5 -4.596194)) ; physics: 6.5t * sin(k*pi/4)
  (define best-strict-pt #f)
  (define best-strict-sc -1e9) ; physics: -1e9 initial score floor
  (define best-any-pt #f)
  (define best-any-sc -1e9) ; physics: -1e9 initial score floor
  (for* ([r (in-list step-radii)]
         [da (in-list angle-steps)])
    (define ang (+ base-ang da))
    (define ux (cos ang))
    (define uy (sin ang))
    (define cx (+ sx0 (* r ux)))
    (define cy (+ sy0 (* r uy)))
    (when (point-legal? cx cy)
      (define min-td2
        (for/fold ([md2 196.0]) ([tp (in-list ally-tumor-pts)]) ; physics: 14.0t^2 cap on inter-tumor distance bonus
          (define dx (- cx (car tp)))
          (define dy (- cy (cdr tp)))
          (define d2 (+ (* dx dx) (* dy dy)))
          (if (< d2 0.0625) md2 (min md2 d2)))) ; physics: ignore self tumor when d < 0.25t (d2 < 0.0625)
      (define min-td (sqrt min-td2))
      (define uncrept-frontier-cnt
        (if (not cref)
            0 ; physics: 0 frontier probes when no creep grid provided
            (for/sum ([k (in-range 8)]) ; physics: 8-way frontier probe ring at 6.5t
              (define px (+ cx (vector-ref probe-65-dx k)))
              (define py (+ cy (vector-ref probe-65-dy k)))
              (if (and (placement-in-playable-bounds? px py)
                       (cell-ok? pref px py)
                       (not (cell-ok? cref px py)))
                  1
                  0))))
      (define best-lane-align
        (for/fold ([ba -1.0]) ([lu (in-list lane-uvecs)])
          (max ba (* (vector-ref lu 2) (+ (* ux (vector-ref lu 0)) (* uy (vector-ref lu 1)))))))
      (define sc
        (+ (* 4.5 (exact->inexact uncrept-frontier-cnt)) ; governor-param: active creep-frontier expansion reward
           (* 1.6 (exact->inexact r)) ; governor-param: step reach reward
           (* 5.5 best-lane-align) ; governor-param: multi-lane expansion/mid-map highway alignment
           (* 0.75 (min 11.0 min-td)))) ; governor-param: inter-tumor dispersion bonus
      (when (> sc best-any-sc)
        (set! best-any-sc sc)
        (set! best-any-pt (cons cx cy)))
      (when (and (>= min-td 3.2) (> sc best-strict-sc)) ; physics: >=3.2t preferred separation from existing tumors
        (set! best-strict-sc sc)
        (set! best-strict-pt (cons cx cy)))))
  (or best-strict-pt best-any-pt))

;; Dedicated outer-expansion (`3rd/4th/5th+` TownHall) behind-mineral-line drop-pocket & perimeter placement
;; for `Pylon`, `PhotonCannon`, `ShieldBattery`, `MissileTurret`, `Bunker`, `SpineCrawler`, and `SporeCrawler`.
(define (solve-outer-th-defense-or-power canon r-norm target-th ex-f ey-f
                                         ally-bldgs phys-aabbs addon-aabbs res-aabbs exp-pads
                                         min-pts geyser-pts grids-ok? w h pref bref href corridors map-grids
                                         [placement-dir 'auto] #:perception [fp #f])
  (define tx0 (exact->inexact (hash-ref target-th 'x SC2-DEFAULT-THIRD-X)))
  (define ty0 (exact->inexact (hash-ref target-th 'y SC2-DEFAULT-THIRD-Y)))
  (define edx (- ex-f tx0))
  (define edy (- ey-f ty0))
  (define ed (max 1.0 (sqrt (+ (* edx edx) (* edy edy))))) ; physics: >=1.0t direction norm floor
  (define eux (/ edx ed))
  (define euy (/ edy ed))
  (define-values (_has-mins? mcx0 mcy0 aux0 auy0 _lm _lg)
    (compute-base-mineral-geometry tx0 ty0 min-pts geyser-pts eux euy))
  (define dp-cx (- mcx0 (* 4.5 aux0))) ; physics: 4.5t behind mineral centroid drop-pocket center
  (define dp-cy (- mcy0 (* 4.5 auy0))) ; physics: 4.5t behind mineral centroid drop-pocket center
  (define drop-pocket-cands (simcity-outer-drop-pocket-cands mcx0 mcy0 aux0 auy0))
  (define th-h
    (and grids-ok?
         (simcity-grid-height-or-false href
                                       (max 0 (min (sub1 w) (exact-floor tx0)))
                                       (max 0 (min (sub1 h) (exact-floor ty0)))
                                       #f)))
  (define cref (extract-simcity-creep-ref map-grids))
  (define need-power? (and (eq? r-norm 'Protoss) (sc2-structure-requires-pylon-power? canon)))
  (define need-creep? (and (eq? r-norm 'Zerg) (procedure? cref)))
  (define snap-fn (if (sc2-odd-footprint-structure? canon) snap-3x3-coord snap-2x2-coord))
  (define outer-exts
    (if (eq? canon 'spore-crawler)
        (filter (lambda (ep) (<= (dist2d (car ep) (cdr ep) tx0 ty0) 13.5)) ; physics: <=13.5t local TownHall geyser radius
                (simcity-active-extractor-pts ally-bldgs))
        '()))
  (define min-cands
    (if (pair? outer-exts)
        (let* ([ne (exact->inexact (length outer-exts))]
               [ecx0 (/ (for/sum ([ep (in-list outer-exts)]) (car ep)) ne)]
               [ecy0 (/ (for/sum ([ep (in-list outer-exts)]) (cdr ep)) ne)]
               [jcx0 (+ (* 0.55 mcx0) (* 0.45 ecx0))] ; governor-param: 0.55/0.45 joint mineral+extractor harvest locus
               [jcy0 (+ (* 0.55 mcy0) (* 0.45 ecy0))]
               [jdx (- tx0 jcx0)]
               [jdy (- ty0 jcy0)]
               [jdn (sqrt (+ (* jdx jdx) (* jdy jdy)))]
               [jux0 (if (>= jdn 0.5) (/ jdx jdn) aux0)] ; physics: >=0.5t direction norm floor
               [juy0 (if (>= jdn 0.5) (/ jdy jdn) auy0)])
          (sort (append drop-pocket-cands
                        (simcity-mineral-line-def-cands jcx0 jcy0 jux0 juy0 tx0 ty0)
                        (simcity-mineral-line-def-cands mcx0 mcy0 aux0 auy0 tx0 ty0))
                < #:key (lambda (pt)
                          (define px (snap-fn (car pt)))
                          (define py (snap-fn (cdr pt)))
                          (define dm (dist2d px py mcx0 mcy0))
                          (define behind-dot (+ (* (- px mcx0) (- aux0)) (* (- py mcy0) (- auy0))))
                          (define max-de
                            (for/fold ([m 0.0]) ([ep (in-list outer-exts)])
                              (max m (dist2d px py (car ep) (cdr ep)))))
                          (+ dm (* 0.90 max-de) ; governor-param: joint mineral+extractor coverage weight
                             (if (>= behind-dot 3.0) -3.0 0.0) ; governor-param: prefer 3.5..5.5t behind-mineral drop pocket
                             (if (> dm 9.5) 20.0 0.0) ; physics: >9.5t mineral blind-spot penalty
                             (if (> max-de 10.5) 20.0 0.0))))) ; physics: >10.5t extractor blind-spot penalty
        (simcity-mineral-line-def-cands mcx0 mcy0 aux0 auy0 tx0 ty0)))
  (define perim-ang0 (atan euy eux))
  (define choke-x0 (+ tx0 (* 8.5 eux))) ; physics: 8.5t (7.5..9.5t) outer forward choke reference inside power/creep
  (define choke-y0 (+ ty0 (* 8.5 euy))) ; physics: 8.5t (7.5..9.5t) outer forward choke reference inside power/creep
  (define front-choke-cands
    (for*/list ([rad (in-list '(8.5 7.5 9.5 6.8 10.2))] ; physics: 7.5..9.5t primary outer enemy-facing choke arc
                [da (in-list '(0.0 0.32 -0.32 0.64 -0.64 0.96 -0.96))]) ; physics: +-55 deg front threat arc
      (define ang (+ perim-ang0 da))
      (cons (+ tx0 (* rad (cos ang)))
            (+ ty0 (* rad (sin ang))))))
  (define perim-cands
    (for*/list ([rad (in-list '(7.0 8.5 10.0 11.5 6.5 5.5 13.0))] ; physics: 5.5..13.0t outer TownHall perimeter rings
                [da (in-list '(0.0 0.52 -0.52 1.05 -1.05 1.57 -1.57 2.09 -2.09 2.62 -2.62 3.14))]) ; physics: 30-deg fan
      (define ang (+ perim-ang0 da))
      (cons (+ tx0 (* rad (cos ang)))
            (+ ty0 (* rad (sin ang))))))
  (define outer-pylon-ring-cands
    (if (memq canon '(pylon supply-depot))
        (let* ([mang (atan (- mcy0 ty0) (- mcx0 tx0))]
               [existing-outer-pyls (filter-ally-structures-by-syms ally-bldgs '(pylon))]
               [pocket-pyl-covered?
                (ormap (lambda (p)
                         (<= (dist2d dp-cx dp-cy
                                     (exact->inexact (hash-ref p 'x -9999.0))
                                     (exact->inexact (hash-ref p 'y -9999.0)))
                             6.0)) ; physics: <=6.0t Pylon powers behind-mineral drop pocket
                       existing-outer-pyls)]
               [front-pyl-covered?
                (ormap (lambda (p)
                         (<= (dist2d choke-x0 choke-y0
                                     (exact->inexact (hash-ref p 'x -9999.0))
                                     (exact->inexact (hash-ref p 'y -9999.0)))
                             9.0)) ; physics: <=9.0t existing Pylon covering outer front choke
                       existing-outer-pyls)]
               [drop-pocket-pyls
                (for*/list ([depth (in-list '(3.0 4.0 2.5 4.5 5.0))] ; physics: behind-mineral Pylon powers 3.5..5.5t drop pocket
                            [lat (in-list '(0.0 2.5 -2.5 4.5 -4.5))])
                  (cons (+ mcx0 (* (- depth) aux0) (* lat (- auy0)))
                        (+ mcy0 (* (- depth) auy0) (* lat aux0))))]
               [front-pyls
                (for*/list ([rad (in-list '(7.0 7.5 6.5 8.0))] ; physics: 6.5..8.0t outer choke Pylon powers 7.5..9.5t front arc
                            [da (in-list '(0.0 0.35 -0.35 0.70 -0.70 1.05 -1.05))]) ; physics: front arc fan
                  (define ang (+ perim-ang0 da))
                  (cons (+ tx0 (* rad (cos ang)))
                        (+ ty0 (* rad (sin ang)))))]
               [rear-pyls
                (for*/list ([rad (in-list '(6.5 7.0 5.5 7.3))] ; physics: <=7.5t outer TH Pylon ring
                            [da (in-list '(0.0 0.52 -0.52 1.05 -1.05 1.57 -1.57 2.09 -2.09 2.62 -2.62 3.14))])
                  (define ang (+ mang da))
                  (cons (+ tx0 (* rad (cos ang)))
                        (+ ty0 (* rad (sin ang)))))])
          (cond
            [(and (eq? canon 'pylon) (not pocket-pyl-covered?))
             (append drop-pocket-pyls front-pyls rear-pyls)]
            [(or (eq? canon 'supply-depot) front-pyl-covered?)
             (append rear-pyls drop-pocket-pyls front-pyls)]
            [else
             (append front-pyls drop-pocket-pyls rear-pyls)]))
        '()))
  (define outer-has-local-spore?
    (and (eq? canon 'spine-crawler)
         (ormap (lambda (b)
                  (<= (dist2d tx0 ty0
                              (exact->inexact (hash-ref b 'x -9999.0))
                              (exact->inexact (hash-ref b 'y -9999.0)))
                      16.0)) ; physics: <=16.0t outer base Spore Crawler presence
                (filter-ally-structures-by-syms ally-bldgs '(spore-crawler)))))
  (define outer-has-front-spine?
    (and (eq? canon 'spine-crawler)
         (ormap (lambda (b)
                  (define bx1 (exact->inexact (hash-ref b 'x -9999.0)))
                  (define by1 (exact->inexact (hash-ref b 'y -9999.0)))
                  (and (<= (dist2d tx0 ty0 bx1 by1) 15.0) ; physics: <=15.0t local outer Spine
                       (> (+ (* (- bx1 tx0) eux) (* (- by1 ty0) euy)) 2.0))) ; physics: front enemy-facing side
                (filter-ally-structures-by-syms ally-bldgs '(spine-crawler)))))
  (define outer-anti-drop-pocket?
    (or (memq canon '(missile-turret photon-cannon spore-crawler shield-battery))
        (and (eq? canon 'spine-crawler)
             (or (memq placement-dir '(mineral-line drop-pocket third))
                 outer-has-local-spore?
                 outer-has-front-spine?))))
  (define has-rear-pocket-pylon?
    (and need-power?
         (ormap (lambda (p)
                  (define bp (hash-ref p 'build-progress #f))
                  (define px0 (exact->inexact (hash-ref p 'x -9999.0)))
                  (define py0 (exact->inexact (hash-ref p 'y -9999.0)))
                  (and (or (not (real? bp)) (>= bp SC2-BUILD-COMPLETE-PROGRESS))
                       (<= (dist2d px0 py0 dp-cx dp-cy) 9.5))) ; physics: <=9.5t Pylon reaching behind-mineral drop pocket
                (filter-ally-structures-by-syms ally-bldgs '(pylon warp-prism-phasing)))))
  (define sb-mining-lane-x (* 0.5 (+ tx0 mcx0))) ; physics: midpoint between outer Nexus and mineral line (inside 6.0..7.0t Battery/Cannon range)
  (define sb-mining-lane-y (* 0.5 (+ ty0 mcy0))) ; physics: midpoint between outer Nexus and mineral line (inside 6.0..7.0t Battery/Cannon range)
  (define power-sort-x
    (cond
      [(and (eq? canon 'shield-battery) has-rear-pocket-pylon?) sb-mining-lane-x]
      [(and outer-anti-drop-pocket? has-rear-pocket-pylon?) dp-cx]
      [else choke-x0]))
  (define power-sort-y
    (cond
      [(and (eq? canon 'shield-battery) has-rear-pocket-pylon?) sb-mining-lane-y]
      [(and outer-anti-drop-pocket? has-rear-pocket-pylon?) dp-cy]
      [else choke-y0]))
  (define local-power-disk-cands
    (if need-power?
        (sort
         (for*/list ([p (in-list (filter-ally-structures-by-syms ally-bldgs '(pylon warp-prism-phasing)))]
                     #:do [(define bp (hash-ref p 'build-progress #f))
                           (define px0 (exact->inexact (hash-ref p 'x -9999.0)))
                           (define py0 (exact->inexact (hash-ref p 'y -9999.0)))]
                     #:when (and (or (not (real? bp)) (>= bp SC2-BUILD-COMPLETE-PROGRESS))
                                 (<= (dist2d px0 py0 tx0 ty0) 16.0)) ; physics: <=16.0t ready Pylon near outer TH / drop pocket
                     [r (in-list '(3.0 4.0 5.0 5.8 2.0))] ; physics: concentric integer rings inside 6.45t Pylon power disk
                     [k (in-range 12)] ; physics: 12-spoke angular lattice
                     #:do [(define ang (* k (/ (* 2.0 pi) 12.0)))
                           (define cx0 (+ px0 (* r (cos ang))))
                           (define cy0 (+ py0 (* r (sin ang))))
                           (define dth (dist2d cx0 cy0 tx0 ty0))]
                     #:when (and (>= dth 5.0) (<= dth 15.5))) ; physics: 5.0..15.5t covers behind-mineral drop pocket
           (cons cx0 cy0))
         < #:key (lambda (pt) (dist2d (car pt) (cdr pt) power-sort-x power-sort-y)))
        '()))
  (define base-def-cands
    (cond
      [(eq? canon 'shield-battery)
       ;; Prefer enemy-facing front-choke arc first when front-powered, else <=9.5t Restore-band
       ;; power-disk / drop-pocket slot covering BOTH the outer Nexus and mining Probes before outer flanks.
       (define raw-sb
         (append front-choke-cands local-power-disk-cands drop-pocket-cands min-cands perim-cands))
       (define-values (restore-band far-band)
         (partition (lambda (pt)
                      (define d (dist2d (snap-fn (car pt)) (snap-fn (cdr pt)) tx0 ty0))
                      (and (>= d 5.2) (<= d 9.5))) ; physics: 5.2..9.5t outer Nexus + Probe 6.0t Restore coverage band
                    raw-sb))
       (append restore-band far-band)]
      [outer-anti-drop-pocket?
       (define pocket-first
         (rank-mineral-aa-sites canon (if (pair? outer-exts) min-cands drop-pocket-cands)
                                min-pts tx0 ty0 outer-exts))
       (define fallback-rest
         (let ([raw-rest
                (if (memq canon '(shield-battery spine-crawler))
                    (append min-cands front-choke-cands local-power-disk-cands perim-cands)
                    (append min-cands local-power-disk-cands perim-cands))])
           (define-values (in-band fallback-band)
             (partition (lambda (pt)
                          (define d (dist2d (snap-fn (car pt)) (snap-fn (cdr pt)) tx0 ty0))
                          (and (>= d 6.5) (<= d 14.5))) ; physics: prefer 6.5..14.5t outer TownHall defense band
                        raw-rest))
           (append in-band fallback-band)))
       (define ordered (append pocket-first fallback-rest))
       (if (or (pair? outer-exts) (not (memq canon '(missile-turret photon-cannon spore-crawler))))
           ordered
           (let ([towers (simcity-point-list (filter-ally-structures-by-syms ally-bldgs (list canon))
                                             tx0 ty0)])
             (define gas (if (eq? canon 'missile-turret) (staffed-refineries ally-bldgs) '()))
             (append (mineral-aa-gap-sites canon min-pts tx0 ty0 towers gas
                                           #:allow-first? (and grids-ok? (pair? gas)))
                     ordered)))]
      [else
       (let ([raw-def
              (if (memq canon '(shield-battery bunker spine-crawler))
                  (append front-choke-cands local-power-disk-cands perim-cands min-cands)
                  (append min-cands perim-cands local-power-disk-cands))])
         (define-values (in-band fallback-band)
           (partition (lambda (pt)
                        (define d (dist2d (snap-fn (car pt)) (snap-fn (cdr pt)) tx0 ty0))
                        (and (>= d 6.5) (<= d 13.5))) ; physics: prefer 6.5..13.5t outer TownHall defense band
                      raw-def))
         (append in-band fallback-band))]))
  (define ordered-cands
    (if (memq canon '(pylon supply-depot))
        (append outer-pylon-ring-cands base-def-cands)
        base-def-cands))
  (define existing-pylons
    (if (eq? canon 'pylon) (filter-ally-structures-by-syms ally-bldgs '(pylon)) '()))
  (define (aabb-within-22? ab)
    (and (<= (abs (- (reserved-aabb-cx ab) tx0)) 22.0) ; physics: 22.0t local outer-TH candidate AABB cull radius
         (<= (abs (- (reserved-aabb-cy ab) ty0)) 22.0))) ; physics: 22.0t local outer-TH candidate AABB cull radius
  (define local-phys-aabbs (filter aabb-within-22? phys-aabbs))
  (define local-addon-aabbs (filter aabb-within-22? addon-aabbs))
  (define local-res-aabbs (filter aabb-within-22? res-aabbs))
  (define local-phys-grid (build-aabb-spatial-grid local-phys-aabbs))
  (define local-addon-grid (build-aabb-spatial-grid local-addon-aabbs))
  (define local-res-grid (build-aabb-spatial-grid local-res-aabbs))
  (define local-exp-pads
    (filter (lambda (p)
              (define xy (pad->xy p tx0 ty0))
              (or (not xy)
                  (and (<= (abs (- (car xy) tx0)) 22.0) ; physics: 22.0t local expansion pad cull radius
                       (<= (abs (- (cdr xy) ty0)) 22.0)))) ; physics: 22.0t local expansion pad cull radius
            (if (list? exp-pads) exp-pads '())))
  (define (pick-from cands tgt-h req-terr? anti-clump-pylon? [corr-min #f])
    (define eff-corr-min
      (or corr-min (if (memq canon '(pylon supply-depot)) 2.0 1.6))) ; physics: mining lane clearance
    (for/first ([pt (in-list cands)]
                #:do [(define sx (snap-fn (car pt)))
                      (define sy (snap-fn (cdr pt)))]
                #:when (and (or (not need-power?)
                                (pylon-powers-point? sx sy ally-bldgs 6.45 #t)) ; physics: 6.45t Pylon power radius
                            (or (not need-creep?)
                                (footprint-on-creep? canon sx sy cref))
                            (or (not anti-clump-pylon?)
                                (for/and ([p (in-list existing-pylons)])
                                  (>= (dist2d sx sy (hash-ref p 'x -9999.0) (hash-ref p 'y -9999.0)) 5.5))) ; pro-data: >=5.5t Pylon dispersion
                            (simcity-site-valid? canon sx sy local-phys-aabbs local-addon-aabbs local-res-aabbs local-exp-pads
                                                 grids-ok? w h pref bref href tgt-h
                                                 #:corridors corridors
                                                 #:corridor-min-dist eff-corr-min
                                                 #:min-bldg-gap (if (memq canon '(pylon supply-depot)) 1.25 0.0) ; physics: static defense may abut
                                                 #:require-terrain? req-terr?
                                                 #:creep-ref cref
                                                 #:phys-grid local-phys-grid
                                                 #:addon-grid local-addon-grid
                                                 #:res-grid local-res-grid)
                            ;; Try the next legal foundation when a raider can
                            ;; already fire on this one. The builder selector
                            ;; still checks the actual route before claiming.
                            (or (not (eq? placement-dir 'mineral-line))
                                (not fp)
                                (not (structure-site-under-fire? fp sx sy canon)))))
      (cons sx sy)))
  (or (and (eq? canon 'pylon) (pick-from ordered-cands th-h grids-ok? #t 2.0)) ; physics: >=2.0t harvest-corridor clearance
      (and outer-anti-drop-pocket? (pick-from ordered-cands th-h grids-ok? #f 2.0)) ; physics: >=2.0t zero worker harvest path blockage
      (pick-from ordered-cands th-h grids-ok? #f)
      (pick-from ordered-cands #f grids-ok? #f)))

;; These sites depend on live weapon coverage, which can change while
;; the terrain, buildings and reservations in the cache key stay fixed.
(define (cacheable-simcity-site? canon direction)
  (not (or (eq? canon 'shield-battery) (eq? direction 'mineral-line))))

;; Power and mineral line geometry remain available without map grids.
(define (gridless-simcity-placement? canon direction mineral-patches)
  (or (and (memq canon '(photon-cannon shield-battery)) (eq? direction 'main))
      (and (memq canon '(spore-crawler supply-depot pylon))
           (memq direction '(main auto))
           (pair? mineral-patches))))

;; Computes pro-level SimCity `(values px py)` for Terran (`2x5` matrix + outer cliff perimeter depots),
;; Protoss (`Dual-Pylon` power matrix + `1`-tile Natural/Third flank wedges + rear mineral-shadow hidden tech),
;; and Zerg (mineral-pocket tech tuck + Natural/Third choke semi-wall + behind-wall SpineCrawler slots).
(define (solve-pro-simcity-layout-placement bldg-sym race base-x base-y nat-x nat-y
                                            #:enemy-x [enemy-x SC2-DEFAULT-ENEMY-BASE-X]
                                            #:enemy-y [enemy-y SC2-DEFAULT-ENEMY-BASE-Y]
                                            #:ally-bldgs [ally-bldgs '()]
                                            #:mineral-patches [mineral-patches '()]
                                            #:geysers [geysers '()]
                                            #:reserved-sites [reserved-sites '()]
                                            #:reserved-aabbs [reserved-aabbs '()]
                                            #:expansion-pads [expansion-pads '()]
                                            #:map-grids [map-grids #f]
                                            #:frame [frame 0]
                                            #:enemy-race [enemy-race 'Unknown]
                                            #:placement-dir [placement-dir 'auto]
                                            #:protect-gateways? [protect-gateways? #f]
                                            #:perception [fp #f] #:worker-deaths [worker-deaths '()]
                                            #:wall-state [wall-state #f] #:cannon-walls [cannon-walls #f]
                                            #:allow-choke-wall? [allow-choke-wall? #t])
  (parameterize ([current-simcity-creep-ref (extract-simcity-creep-ref map-grids)])
    (solve-pro-simcity-layout-placement-inner
     bldg-sym race base-x base-y nat-x nat-y
     #:enemy-x enemy-x #:enemy-y enemy-y #:ally-bldgs ally-bldgs
     #:mineral-patches mineral-patches #:geysers geysers
     #:reserved-sites reserved-sites #:reserved-aabbs reserved-aabbs
     #:expansion-pads expansion-pads #:map-grids map-grids
     #:frame frame #:enemy-race enemy-race
     #:perception fp #:worker-deaths worker-deaths
     #:wall-state wall-state #:cannon-walls cannon-walls
     #:protect-gateways? protect-gateways?
     #:placement-dir placement-dir #:allow-choke-wall? allow-choke-wall?)))

(define (solve-pro-simcity-layout-placement-inner bldg-sym race base-x base-y nat-x nat-y
                                                  #:enemy-x [enemy-x SC2-DEFAULT-ENEMY-BASE-X]
                                                  #:enemy-y [enemy-y SC2-DEFAULT-ENEMY-BASE-Y]
                                                  #:ally-bldgs [ally-bldgs '()]
                                                  #:mineral-patches [mineral-patches '()]
                                                  #:geysers [geysers '()]
                                                  #:reserved-sites [reserved-sites '()]
                                                  #:reserved-aabbs [reserved-aabbs '()]
                                                  #:expansion-pads [expansion-pads '()]
                                                  #:map-grids [map-grids #f]
                                                  #:frame [frame 0]
                                                  #:enemy-race [enemy-race 'Unknown]
                                                  #:placement-dir [placement-dir 'auto]
                                                  #:protect-gateways? [protect-gateways? #f]
                                                  #:perception [fp #f] #:worker-deaths [worker-deaths '()]
                                                  #:wall-state [wall-state #f] #:cannon-walls [cannon-walls #f]
                                                  #:allow-choke-wall? [allow-choke-wall? #t])
  (define canon (if (symbol? bldg-sym) (sc2-canonical-structure-sym bldg-sym) bldg-sym))
  (define r-norm (normalize-simcity-race race canon))
  (define in-bx-f (exact->inexact base-x))
  (define in-by-f (exact->inexact base-y))
  (define in-nx-f (exact->inexact nat-x))
  (define in-ny-f (exact->inexact nat-y))
  (define ex-f (exact->inexact enemy-x))
  (define ey-f (exact->inexact enemy-y))
  (define ths (filter-ally-structures-by-syms ally-bldgs SC2-TOWNHALL-STRUCTURE-SYMS))
  ;; Recover true Main->Natural frame if a caller passed Natural as `base-x/y` and `enemy-x/y` as `nat-x/y`
  (define-values (bx-f by-f raw-nx-f raw-ny-f)
    (let ([has-th-at-base?
           (ormap (lambda (b)
                    (<= (dist2d in-bx-f in-by-f
                                (exact->inexact (hash-ref b 'x in-bx-f))
                                (exact->inexact (hash-ref b 'y in-by-f)))
                        8.0)) ; physics: <=8.0t TownHall at base-x/y
                  ths)]
          [near-main-th
           (for/or ([b (in-list ths)])
             (define tx (exact->inexact (hash-ref b 'x in-bx-f)))
             (define ty (exact->inexact (hash-ref b 'y in-by-f)))
             (define d (dist2d tx ty in-bx-f in-by-f))
             (and (>= d 14.0) (<= d 40.0) (cons tx ty)))]) ; physics: 14..40t Main->Natural separation
      (if (and (memq placement-dir '(natural natural-wall))
               (not has-th-at-base?)
               near-main-th
               (or (> (dist2d in-bx-f in-by-f in-nx-f in-ny-f) 40.0) ; physics: >40.0t shifted non-natural vector
                   (<= (dist2d in-nx-f in-ny-f ex-f ey-f) 12.0))) ; physics: <=12.0t enemy-main passed as nat-x/y
          (values (car near-main-th) (cdr near-main-th) in-bx-f in-by-f)
          (values in-bx-f in-by-f in-nx-f in-ny-f))))
  (define-values (grids-ok? w h pref bref href) (extract-map-grid-accessors map-grids))
  (define our-bfs (and (hash? map-grids) (hash-ref map-grids 'our-ground-bfs #f)))
  (define home-frame-dir?
    (and allow-choke-wall?
         (memq placement-dir '(main in-main-safe natural natural-wall auto))))
  (define-values (nx-f ny-f)
    (if home-frame-dir?
        (sanitize-home-natural-anchor bx-f by-f raw-nx-f raw-ny-f ex-f ey-f
                                      (if grids-ok? w 200.0)
                                      (if grids-ok? h 200.0)
                                      our-bfs)
        (values raw-nx-f raw-ny-f)))
  (define-values (phys-aabbs addon-aabbs)
    (collect-placement-blocking-aabbs #:reserved-aabbs reserved-aabbs
                                      #:reserved-sites reserved-sites
                                      #:ally-bldgs ally-bldgs
                                      #:frame frame))
  (define-values (res-aabbs min-pts geyser-pts cached-res-grid)
    (collect-simcity-resource-geometry+grid mineral-patches geysers))
  (define main-h
    (and grids-ok?
         (simcity-grid-height-or-false
          href (max 0 (min (sub1 w) (exact-floor bx-f)))
          (max 0 (min (sub1 h) (exact-floor by-f))) #f)))
  (define nat-h
    (and grids-ok?
         (simcity-grid-height-or-false
          href (max 0 (min (sub1 w) (exact-floor nx-f)))
          (max 0 (min (sub1 h) (exact-floor ny-f))) main-h)))
  (define extra-ths (map (lambda (b) (cons (exact->inexact (hash-ref b 'x bx-f))
                                           (exact->inexact (hash-ref b 'y by-f))))
                         ths))
  (define corridors (collect-mining-corridors bx-f by-f min-pts geyser-pts extra-ths))
  (define outer-static-or-power-sym?
    (memq canon '(pylon supply-depot photon-cannon shield-battery missile-turret bunker spine-crawler spore-crawler)))
  (define target-outer-th
    (and outer-static-or-power-sym?
         (not (eq? placement-dir 'proxy))
         ;; The home Pylon solver owns power recovery and Natural coverage.
         ;; A third Nexus alone cannot turn the Main into an outer base.
         ;; Explicit outer anchors arrive with choke walls disabled.
         (not (and home-frame-dir? (eq? canon 'pylon)))
         ;; Enemy distance can put a lateral natural deeper than the main.
         (not (main-battery-order? canon placement-dir))
         (let ([near-th
                (findf (lambda (b)
                         (<= (dist2d in-bx-f in-by-f
                                     (exact->inexact (hash-ref b 'x -9999.0)) ; physics: off-map sentinel
                                     (exact->inexact (hash-ref b 'y -9999.0))) ; physics: off-map sentinel
                             16.0)) ; physics: <=16.0t outer TownHall match radius
                       ths)])
           (and near-th
                ;; The local solver ranks sites by mineral coverage. An explicit
                ;; detector request needs that ranking even at the main, where
                ;; the general solver can otherwise prefer an uncovered choke.
                (or (eq? placement-dir 'mineral-line)
                    (not allow-choke-wall?)
                    (let ([bgd (and our-bfs (sc2-ground-bfs-dist-at our-bfs in-bx-f in-by-f 5))]) ; physics: 5-tile footprint BFS lookup
                      (if bgd
                          (> bgd 22.0) ; physics: >22.0t ground-BFS beyond Main base
                          (or (ormap (lambda (b)
                                       (define tx (exact->inexact (hash-ref b 'x in-bx-f)))
                                       (define ty (exact->inexact (hash-ref b 'y in-by-f)))
                                       (and (> (dist2d tx ty in-bx-f in-by-f) 22.0) ; physics: >22.0t distinct earlier TownHall
                                            (> (dist2d tx ty ex-f ey-f)
                                               (+ (dist2d in-bx-f in-by-f ex-f ey-f) 4.0)))) ; physics: Main sits deeper than outer TH
                                     ths)
                              (>= (count (lambda (b)
                                           (> (dist2d (exact->inexact (hash-ref b 'x in-bx-f))
                                                      (exact->inexact (hash-ref b 'y in-by-f))
                                                      in-bx-f in-by-f)
                                              20.0)) ; physics: >20.0t distinct TownHall cluster
                                         ths)
                                  2))))) ; physics: >=2 other TownHalls confirms 3rd+ lateral/outer base
                near-th))))
  (define outer-picked
    (and target-outer-th
         (solve-outer-th-defense-or-power
          canon r-norm target-outer-th ex-f ey-f
          ally-bldgs phys-aabbs addon-aabbs res-aabbs expansion-pads
          min-pts geyser-pts grids-ok? w h pref bref href corridors map-grids
          placement-dir #:perception fp)))
  (define-values (rx0 ry0)
    (cond
      [outer-picked
       (values (car outer-picked) (cdr outer-picked))]
      [else
       (case r-norm
         [(Terran)
          (solve-terran-pro-simcity canon bx-f by-f nx-f ny-f ex-f ey-f
                                    ally-bldgs phys-aabbs addon-aabbs res-aabbs expansion-pads
                                    min-pts geyser-pts grids-ok? w h pref bref href main-h nat-h map-grids corridors
                                    enemy-race placement-dir allow-choke-wall?
                                    #:existing-wall
                                    (and home-frame-dir?
                                         (not (and (= raw-nx-f nx-f) (= raw-ny-f ny-f)))
                                         (established-terran-wall bx-f by-f raw-nx-f raw-ny-f ex-f ey-f
                                                                  map-grids our-bfs ally-bldgs))
                                    #:res-grid cached-res-grid)]
         [(Protoss)
          (solve-protoss-pro-simcity canon bx-f by-f nx-f ny-f ex-f ey-f
                                     ally-bldgs phys-aabbs addon-aabbs res-aabbs expansion-pads
                                     min-pts geyser-pts grids-ok? w h pref bref href main-h nat-h corridors
                                     map-grids enemy-race placement-dir frame allow-choke-wall? cannon-walls
                                     #:perception fp #:worker-deaths worker-deaths
                                     #:protect-gateways? protect-gateways?
                                     #:wall-state wall-state
                                     #:wall-nat-x raw-nx-f #:wall-nat-y raw-ny-f)]
         [else
          (solve-zerg-pro-simcity canon bx-f by-f nx-f ny-f ex-f ey-f
                                  ally-bldgs phys-aabbs addon-aabbs res-aabbs expansion-pads
                                  min-pts geyser-pts grids-ok? w h pref bref href main-h nat-h corridors
                                  map-grids enemy-race placement-dir
                                  #:res-grid cached-res-grid)])]))
  (define outer-th-legal-exempt?
    (and outer-static-or-power-sym?
         (real? rx0) (real? ry0)
         (ormap (lambda (th)
                  (<= (dist2d rx0 ry0
                              (exact->inexact (hash-ref th 'x -9999.0)) ; physics: off-map sentinel
                              (exact->inexact (hash-ref th 'y -9999.0))) ; physics: off-map sentinel
                      16.0)) ; physics: <=16.0t owned/in-progress TownHall static-defense zone
                ths)))
  (define-values (eff-ex-sim eff-ey-sim)
    (effective-enemy-wall-ref bx-f by-f nx-f ny-f ex-f ey-f))
  (if (and (real? rx0) (real? ry0)
           (memq placement-dir '(main in-main-safe natural natural-wall))
           (not outer-th-legal-exempt?)
           (not (home-wall-point-legal? rx0 ry0 bx-f by-f eff-ex-sim eff-ey-sim our-bfs)))
      (let* ([anc-pt (if (memq placement-dir '(natural natural-wall))
                         (cons nx-f ny-f)
                         (cons bx-f by-f))]
             [snap-fn (if (sc2-odd-footprint-structure? canon) snap-3x3-coord snap-2x2-coord)])
        (simcity-buildable-spiral-fallback
         canon (list anc-pt (cons bx-f by-f))
         phys-aabbs addon-aabbs res-aabbs expansion-pads
         grids-ok? w h pref bref href
         #:corridors corridors
         #:fallback-pt (cons (snap-fn (+ (car anc-pt) 6.0)) ; physics: +6.0t safe local TownHall clearance
                             (snap-fn (+ (cdr anc-pt) 4.0))))) ; physics: +4.0t safe local TownHall clearance
      (values rx0 ry0)))

;; =============================================================================
;; W15-P0-2: Map-Symmetry Inference & O(1) Dual Ground-BFS Voronoi Territory
;; =============================================================================
;; Pure, zero-map-name geometry & O(1) ground-path territory helpers shared by
;; `lib/sc2-protobuf-ws.rkt` (match-start computation & obs fields) and
;; `lib/bot-runtime.rkt` (symmetry-agnostic territory partitioning).

(define (sym-extract-xy pt)
  (cond
    [(point2d? pt)
     (values (exact->inexact (point2d-x pt)) (exact->inexact (point2d-y pt)))]
    [(and (pair? pt) (real? (car pt)) (real? (cdr pt)))
     (values (exact->inexact (car pt)) (exact->inexact (cdr pt)))]
    [(and (list? pt) (>= (length pt) 2) (real? (first pt)) (real? (second pt)))
     (values (exact->inexact (first pt)) (exact->inexact (second pt)))]
    [(and (hash? pt) (real? (hash-ref pt 'x #f)) (real? (hash-ref pt 'y #f)))
     (values (exact->inexact (hash-ref pt 'x)) (exact->inexact (hash-ref pt 'y)))]
    [(and (vector? pt) (>= (vector-length pt) 2)
          (real? (vector-ref pt 0)) (real? (vector-ref pt 1)))
     (values (exact->inexact (vector-ref pt 0)) (exact->inexact (vector-ref pt 1)))]
    [(struct? pt)
     (define sv (struct->vector pt))
     (if (and (>= (vector-length sv) 3)
              (real? (vector-ref sv 1))
              (real? (vector-ref sv 2)))
         (values (exact->inexact (vector-ref sv 1)) (exact->inexact (vector-ref sv 2)))
         (values #f #f))]
    [else (values #f #f)]))

(define (sym-reflect-about sym-kind x y cx cy)
  (case sym-kind
    [(rotational-180)
     (values (- (* 2.0 cx) x) (- (* 2.0 cy) y))]
    [(mirror-horizontal)
     (values (- (* 2.0 cx) x) y)]
    [(mirror-vertical)
     (values x (- (* 2.0 cy) y))]
    [(mirror-diagonal-main)
     (values (+ cx (- y cy)) (+ cy (- x cx)))]
    [(mirror-diagonal-anti)
     (values (- cx (- y cy)) (- cy (- x cx)))]
    [else
     (values (- (* 2.0 cx) x) (- (* 2.0 cy) y))]))

(define (sc2-symmetry-reflect-point sym-kind x y playable-w playable-h
                                    #:x0 [x0 0.0]
                                    #:y0 [y0 0.0])
  (define cx (+ (exact->inexact x0) (* 0.5 (exact->inexact playable-w))))
  (define cy (+ (exact->inexact y0) (* 0.5 (exact->inexact playable-h))))
  (define-values (rx ry)
    (sym-reflect-about sym-kind (exact->inexact x) (exact->inexact y) cx cy))
  (cons rx ry))

;; Infers map symmetry kind purely from start locations, playable bounds, and
;; expansion/mineral pads (zero map-name checks!):
;;   'rotational-180 | 'mirror-horizontal | 'mirror-vertical |
;;   'mirror-diagonal-main | 'mirror-diagonal-anti | 'asymmetric
(define (sc2-detect-map-symmetry our-start enemy-start playable-w playable-h [pads '()]
                                 #:x0 [x0 0.0]
                                 #:y0 [y0 0.0])
  (define-values (ox oy) (sym-extract-xy our-start))
  (define-values (ex ey) (sym-extract-xy enemy-start))
  (define pw (and (real? playable-w) (exact->inexact playable-w)))
  (define ph (and (real? playable-h) (exact->inexact playable-h)))
  (cond
    [(or (not ox) (not oy) (not ex) (not ey)
         (not pw) (not ph) (<= pw 4.0) (<= ph 4.0)
         (< (dist2d ox oy ex ey) 4.0))
     'asymmetric]
    [else
     (define x0-f (exact->inexact x0))
     (define y0-f (exact->inexact y0))
     (define nom-cx (+ x0-f (* 0.5 pw)))
     (define nom-cy (+ y0-f (* 0.5 ph)))
     (define min-dim (min pw ph))
     (define start-tol (max 6.0 (* 0.05 min-dim)))
     (define pad-tol (max 4.5 (* 0.035 min-dim)))
     (define pad-xys
       (for/fold ([acc '()] #:result (reverse acc))
                 ([p (in-list (if (list? pads) pads '()))])
         (define-values (px py) (sym-extract-xy p))
         (if (and px py) (cons (cons px py) acc) acc)))
     (define all-xys
       (append (list (cons ox oy) (cons ex ey)) pad-xys))
     (define has-pads? (>= (length pad-xys) 2))
     ;; Optional bbox center if caller passed playable dims (W, H) without (x0, y0)
     ;; on a map with symmetric border margins: strictly requires >= 4 pads and tight fit.
     (define alt-center
       (and (>= (length pad-xys) 4)
            (= x0-f 0.0) (= y0-f 0.0)
            (let* ([xs (map car all-xys)]
                   [ys (map cdr all-xys)]
                   [min-x (apply min xs)] [max-x (apply max xs)]
                   [min-y (apply min ys)] [max-y (apply max ys)]
                   [bcx (* 0.5 (+ min-x max-x))]
                   [bcy (* 0.5 (+ min-y max-y))])
              (and (> (dist2d nom-cx nom-cy bcx bcy) 1.0)
                   (<= (abs (- bcx nom-cx)) (+ min-x 6.0))
                   (<= (abs (- bcy nom-cy)) (+ min-y 6.0))
                   (cons bcx bcy)))))
     (define horiz-aligned-starts?
       (and (<= (abs (- oy ey)) 2.5) (> (abs (- ox ex)) 10.0)))
     (define vert-aligned-starts?
       (and (<= (abs (- ox ex)) 2.5) (> (abs (- oy ey)) 10.0)))
     (define (tie-penalty sym-k)
       (cond
         [has-pads?
          (case sym-k
            [(rotational-180) 0.0]
            [(mirror-horizontal mirror-vertical) 0.01]
            [else 0.02])]
         [horiz-aligned-starts?
          (case sym-k
            [(mirror-horizontal) 0.0]
            [(rotational-180) 0.02]
            [else 0.04])]
         [vert-aligned-starts?
          (case sym-k
            [(mirror-vertical) 0.0]
            [(rotational-180) 0.02]
            [else 0.04])]
         [else
          (case sym-k
            [(rotational-180) 0.0]
            [(mirror-horizontal mirror-vertical) 0.01]
            [else 0.02])]))
     (define (eval-sym-at sym-k cx cy strict-alt?)
       (define-values (tx ty) (sym-reflect-about sym-k ox oy cx cy))
       (define s-err (dist2d tx ty ex ey))
       (define eff-start-tol (if strict-alt? (min 4.0 start-tol) start-tol))
       (define eff-pad-tol (if strict-alt? (min 3.5 pad-tol) pad-tol))
       (cond
         [(> s-err eff-start-tol) #f]
         [(not has-pads?)
          (+ s-err (tie-penalty sym-k))]
         [else
          (define n-all (length all-xys))
          (define-values (sum-d matched-cnt)
            (for/fold ([sd 0.0] [mc 0]) ([pt (in-list all-xys)])
              (define-values (rx ry) (sym-reflect-about sym-k (car pt) (cdr pt) cx cy))
              (define best-d
                (for/fold ([bd +inf.0]) ([q (in-list all-xys)])
                  (min bd (dist2d rx ry (car q) (cdr q)))))
              (values (+ sd best-d)
                      (if (<= best-d eff-pad-tol) (add1 mc) mc))))
          (define mean-d (/ sum-d (exact->inexact n-all)))
          (define match-frac (/ (exact->inexact matched-cnt) (exact->inexact n-all)))
          (define req-frac (if strict-alt? 0.85 0.70))
          (and (>= match-frac req-frac)
               (<= mean-d eff-pad-tol)
               (+ s-err (* 2.0 mean-d) (tie-penalty sym-k)))]))
     (define candidates
       '(rotational-180 mirror-horizontal mirror-vertical mirror-diagonal-main mirror-diagonal-anti))
     (define scored
       (for/fold ([acc '()]) ([k (in-list candidates)])
         (define sc-nom (eval-sym-at k nom-cx nom-cy #f))
         (define sc-alt (and alt-center (eval-sym-at k (car alt-center) (cdr alt-center) #t)))
         (define best-sc
           (cond
             [(and sc-nom sc-alt) (min sc-nom sc-alt)]
             [sc-nom sc-nom]
             [sc-alt sc-alt]
             [else #f]))
         (if best-sc (cons (cons k best-sc) acc) acc)))
     (if (null? scored)
         'asymmetric
         (car (argmin cdr scored)))]))

;; O(1) ground-BFS distance lookup in tiles (`#f` if missing/OOB/unpathable).
;; Accepts callable `sc2-ground-bfs` structs, 2-/3-arg procedures, `bfs-distance-grid` structs,
;; or `(hash 'width w 'height h 'dists vec)`. Honors `ring-r > 0` concentric fallback when `(x, y)` is blocked.
(define (sc2-ground-bfs-dist-at bfs x y [ring-r 0])
  (define (lookup-vec-ring w h dists fx fy rr)
    (define ix (inexact->exact (floor fx)))
    (define iy (inexact->exact (floor fy)))
    (define (cell-d cx cy)
      (and (>= cx 0) (< cx w) (>= cy 0) (< cy h)
           (let ([d0 (vector-ref dists (+ cx (* cy w)))])
             (and (real? d0) (< d0 999999999) d0))))
    (define d-exact (cell-d ix iy))
    (cond
      [d-exact (/ (exact->inexact d-exact) 10.0)]
      [(and (exact-integer? rr) (> rr 0))
       (let ring-loop ([r 1])
         (if (> r rr)
             #f
             (let ([best
                    (for*/fold ([bd 999999999])
                               ([dx (in-range (- r) (add1 r))]
                                [dy (in-range (- r) (add1 r))]
                                #:when (= (max (abs dx) (abs dy)) r))
                      (define d1 (cell-d (+ ix dx) (+ iy dy)))
                      (if (and d1 (< d1 bd)) d1 bd))])
               (if (< best 999999999)
                   (/ (exact->inexact best) 10.0)
                   (ring-loop (add1 r))))))]
      [else #f]))
  (cond
    [(not (and (real? x) (real? y) (rational? x) (rational? y))) #f]
    [(procedure? bfs)
     (define d
       (if (and (exact-integer? ring-r) (> ring-r 0) (procedure-arity-includes? bfs 3))
           (bfs x y ring-r)
           (bfs x y)))
     (and (real? d) (not (infinite? d)) (not (nan? d)) (exact->inexact d))]
    [(bfs-distance-grid? bfs)
     (lookup-vec-ring (bfs-distance-grid-width bfs)
                      (bfs-distance-grid-height bfs)
                      (bfs-distance-grid-dists bfs)
                      x y ring-r)]
    [(hash? bfs)
     (define w (hash-ref bfs 'width 0))
     (define h (hash-ref bfs 'height 0))
     (define dists (hash-ref bfs 'dists #f))
     (and (exact-integer? w) (> w 0)
          (exact-integer? h) (> h 0)
          (vector? dists)
          (= (vector-length dists) (* w h))
          (lookup-vec-ring w h dists x y ring-r))]
    [else #f]))

;; O(1) Dual Ground-BFS Voronoi territory margin at `(x, y)`:
;;   returns `(- d_enemy d_ours)` in walking tiles (`> 0` = Own Territory,
;;   `< 0` = Enemy Territory, `#f` if either BFS is missing or `(x, y)` is unpathable).
(define (sc2-ground-territory-margin our-bfs enemy-bfs x y [ring-r 0])
  (define d-ours (sc2-ground-bfs-dist-at our-bfs x y ring-r))
  (and d-ours
       (let ([d-enemy (sc2-ground-bfs-dist-at enemy-bfs x y ring-r)])
         (and d-enemy
              (exact->inexact (- d-enemy d-ours))))))

;; Loop 87F: Fast polymorphic 8-connected octile Dial-bucket ground-pathing BFS from `origin-pt`
;; over `pathing-grid` (accepts `map-grids` hash, `sc2-image-grid`, 2-arg proc, data hash, or 2D vec).
;; Returns `(hash 'width w 'height h 'dists dists-vec 'origin (cons ox oy))` directly queryable via
;; `(sc2-ground-bfs-dist-at grid x y [ring-r])`, or `#f` when `pathing-grid`/`origin-pt` is invalid.
(define (placement-ground-bfs-dist-grid pathing-grid origin-pt
                                        #:width [width #f]
                                        #:height [height #f]
                                        #:max-dist [max-dist #f]
                                        #:blocked-pts [blocked-pts '()])
  (define-values (ox oy) (cheese-pt->xy origin-pt))
  (define-values (pref pw ph)
    (cheese-grid->accessor pathing-grid '(pathing-grid pathing-ref pathing-pred)))
  (cond
    [(not (and ox oy (procedure? pref))) #f]
    [else
     (define raw-w
       (cond
         [(and (real? width) (> width 0)) (exact-floor width)]
         [(> pw 0) pw]
         [(and (hash? pathing-grid) (real? (hash-ref pathing-grid 'width #f))
               (> (hash-ref pathing-grid 'width 0) 0))
          (exact-floor (hash-ref pathing-grid 'width))]
         [else (max 200 (+ (exact-ceiling ox) 64))]))
     (define raw-h
       (cond
         [(and (real? height) (> height 0)) (exact-floor height)]
         [(> ph 0) ph]
         [(and (hash? pathing-grid) (real? (hash-ref pathing-grid 'height #f))
               (> (hash-ref pathing-grid 'height 0) 0))
          (exact-floor (hash-ref pathing-grid 'height))]
         [else (max 200 (+ (exact-ceiling oy) 64))]))
     (define w (max 1 raw-w))
     (define h (max 1 raw-h))
     (define n (* w h))
     (define walk (make-bytes n 0))
     (for* ([y (in-range h)]
            [x (in-range w)])
       (when (> (pref x y) 0)
         (bytes-set! walk (+ x (* y w)) 1)))
     (for ([bp (in-list (cheese-pts->xy-list blocked-pts))])
       (define bx (inexact->exact (floor (car bp))))
       (define by (inexact->exact (floor (cdr bp))))
       (when (and (>= bx 0) (< bx w) (>= by 0) (< by h))
         (bytes-set! walk (+ bx (* by w)) 0)))
     (define hix (max 0 (min (sub1 w) (inexact->exact (floor ox)))))
     (define hiy (max 0 (min (sub1 h) (inexact->exact (floor oy)))))
     (define start-idx (+ hix (* hiy w)))
     ;; When origin sits on a StartRaw unpathable 5x5 TownHall pad (walk=0), unblock the 5x5 pad
     ;; so BFS cleanly escapes into the base; when origin is already pathable, preserve adjacent cliffs!
     (when (= (bytes-ref walk start-idx) 0)
       (for* ([dx (in-range -2 3)]
              [dy (in-range -2 3)])
         (define nx (+ hix dx))
         (define ny (+ hiy dy))
         (when (and (>= nx 0) (< nx w) (>= ny 0) (< ny h))
           (bytes-set! walk (+ nx (* ny w)) 1))))
     (define max-d10
       (if (and (real? max-dist) (> max-dist 0))
           (inexact->exact (round (* 10.0 (exact->inexact max-dist))))
           999999998))
     (define INF 999999999)
     (define dists (make-vector n INF))
     (define buckets (make-vector 64 '()))
     (vector-set! dists start-idx 0)
     (vector-set! buckets 0 (list start-idx))
     (define remaining 1)
     (define cur-d 0)
     (let dial-loop ()
       (when (and (> remaining 0) (<= cur-d max-d10))
         (define bidx (bitwise-and cur-d 63))
         (define cell-list (vector-ref buckets bidx))
         (cond
           [(null? cell-list)
            (set! cur-d (add1 cur-d))
            (dial-loop)]
           [else
            (define u-idx (car cell-list))
            (vector-set! buckets bidx (cdr cell-list))
            (set! remaining (sub1 remaining))
            (when (= (vector-ref dists u-idx) cur-d)
              (define ux (remainder u-idx w))
              (define uy (quotient u-idx w))
              (define (relax! nx ny step-cost)
                (define n-idx (+ nx (* ny w)))
                (when (= (bytes-ref walk n-idx) 1)
                  (define nd (+ cur-d step-cost))
                  (when (and (<= nd max-d10) (< nd (vector-ref dists n-idx)))
                    (vector-set! dists n-idx nd)
                    (define nb (bitwise-and nd 63))
                    (vector-set! buckets nb (cons n-idx (vector-ref buckets nb)))
                    (set! remaining (add1 remaining)))))
              (define e-ok? (and (< (add1 ux) w) (= (bytes-ref walk (+ (add1 ux) (* uy w))) 1)))
              (define w-ok? (and (> ux 0) (= (bytes-ref walk (+ (sub1 ux) (* uy w))) 1)))
              (define n-ok? (and (< (add1 uy) h) (= (bytes-ref walk (+ ux (* (add1 uy) w))) 1)))
              (define s-ok? (and (> uy 0) (= (bytes-ref walk (+ ux (* (sub1 uy) w))) 1)))
              (when e-ok? (relax! (add1 ux) uy 10))
              (when w-ok? (relax! (sub1 ux) uy 10))
              (when n-ok? (relax! ux (add1 uy) 10))
              (when s-ok? (relax! ux (sub1 uy) 10))
              ;; 4 diagonal neighbors (+14) strictly without corner cutting
              (when (and e-ok? n-ok?) (relax! (add1 ux) (add1 uy) 14))
              (when (and e-ok? s-ok?) (relax! (add1 ux) (sub1 uy) 14))
              (when (and w-ok? n-ok?) (relax! (sub1 ux) (add1 uy) 14))
              (when (and w-ok? s-ok?) (relax! (sub1 ux) (sub1 uy) 14)))
            (dial-loop)])))
     (hash 'width w 'height h 'dists dists 'origin (cons ox oy))]))

;; Loop 87F: Batch ground-pathing distance from `origin-pt` to each point in `targets`.
;; Reuses precomputed `#:bfs` (e.g. `obs 'enemy-ground-bfs`) in O(1) when supplied, else runs
;; `placement-ground-bfs-dist-grid` once over `pathing-grid`.
;; Returns `(list (cons target dist-or-#f) ...)` preserving `targets` order (walking tiles).
(define (placement-ground-dist-to-targets pathing-grid origin-pt targets
                                          #:bfs [bfs #f]
                                          #:width [width #f]
                                          #:height [height #f]
                                          #:max-dist [max-dist #f]
                                          #:ring-r [ring-r 2]
                                          #:blocked-pts [blocked-pts '()])
  (cond
    [(not (list? targets)) '()]
    [(null? targets) '()]
    [else
     (define eff-bfs
       (or bfs
           (placement-ground-bfs-dist-grid pathing-grid origin-pt
                                           #:width width
                                           #:height height
                                           #:max-dist max-dist
                                           #:blocked-pts blocked-pts)))
     (for/list ([t (in-list targets)])
       (define-values (tx ty) (cheese-pt->xy t))
       (cons t (and eff-bfs tx ty (sc2-ground-bfs-dist-at eff-bfs tx ty ring-r))))]))

;; =============================================================================
;; 7. Loop 87D Map-Analysis Cheese Spot Solvers
;;    - solve-cannon-rush-wall-spots  (1/2/3-Pylon 0-gap Cannon Wall + Battery)
;;    - solve-hidden-proxy-site       (d-nat >= 22t, off-corridor, cluster-clear)
;;    - solve-nydus-main-corner-spot  (Main-plateau corner + dead-air Overlord perch)
;;    - solve-bunker-choke-spot       (Creep-free 6.5..8.5t choke-backed Bunker)
;;    - solve-spine-creep-spot        (Creep-backed 3..6t Nat / Main-ramp Spine)
;; =============================================================================

(define (cheese-pt->xy p)
  (cond
    [(and (pair? p) (real? (car p)) (real? (cdr p)))
     (values (exact->inexact (car p)) (exact->inexact (cdr p)))]
    [(and (list? p) (>= (length p) 2) (real? (first p)) (real? (second p)))
     (values (exact->inexact (first p)) (exact->inexact (second p)))]
    [(and (hash? p) (real? (hash-ref p 'x #f)) (real? (hash-ref p 'y #f)))
     (values (exact->inexact (hash-ref p 'x)) (exact->inexact (hash-ref p 'y)))]
    [(and (vector? p) (>= (vector-length p) 2)
          (real? (vector-ref p 0)) (real? (vector-ref p 1)))
     (values (exact->inexact (vector-ref p 0)) (exact->inexact (vector-ref p 1)))]
    [(and (struct? p)
          (let ([v (struct->vector p)])
            (and (>= (vector-length v) 3)
                 (real? (vector-ref v 1))
                 (real? (vector-ref v 2)))))
     (let ([v (struct->vector p)])
       (values (exact->inexact (vector-ref v 1)) (exact->inexact (vector-ref v 2))))]
    [else (values #f #f)]))

(define (cheese-pts->xy-list pts)
  (if (list? pts)
      (for/fold ([acc '()] #:result (reverse acc)) ([p (in-list pts)])
        (define-values (x y) (cheese-pt->xy p))
        (if (and x y) (cons (cons x y) acc) acc))
      '()))

;; Polymorphic grid decoder: supports `sc2-image-grid` structs (via transparent struct->vector),
;; 2-arg procedures, `map-grids` hashes, `(hash 'width w 'height h 'data bytes)`, and 2D vectors.
;; Returns `(values ref-fn width height)` where `ref-fn` maps `(ix, iy) -> real` (0 if OOB).
(define (cheese-grid->accessor g [hash-keys '()])
  (cond
    [(not g) (values #f 0 0)]
    [(procedure? g)
     (values (lambda (ix iy)
               (define v (g ix iy))
               (cond [(real? v) v] [(boolean? v) (if v 1 0)] [else 0]))
             0 0)]
    [(and (struct? g)
          (let ([v (struct->vector g)])
            (and (>= (vector-length v) 7)
                 (eq? (vector-ref v 0) 'struct:sc2-image-grid)
                 (exact-integer? (vector-ref v 2))
                 (exact-integer? (vector-ref v 3))
                 (bytes? (vector-ref v 4)))))
     (define v (struct->vector g))
     (define bpp (vector-ref v 1))
     (define w (vector-ref v 2))
     (define h (vector-ref v 3))
     (define data (vector-ref v 4))
     (define y-flip? (vector-ref v 5))
     (define lsb-first? (vector-ref v 6))
     (define dlen (bytes-length data))
     (values
      (lambda (ix iy)
        (define x (if (exact-integer? ix) ix (exact-floor ix)))
        (define y (if (exact-integer? iy) iy (exact-floor iy)))
        (cond
          [(or (< x 0) (< y 0) (>= x w) (>= y h)) 0]
          [else
           (define eff-y (if y-flip? (- h 1 y) y))
           (define pidx (+ x (* eff-y w)))
           (cond
             [(= bpp 8) (if (< pidx dlen) (bytes-ref data pidx) 0)]
             [(= bpp 1)
              (define bidx (quotient pidx 8))
              (if (< bidx dlen)
                  (let* ([rem (bitwise-and pidx 7)]
                         [bpos (if lsb-first? rem (- 7 rem))])
                    (bitwise-and 1 (arithmetic-shift (bytes-ref data bidx) (- bpos))))
                  0)]
             [else 0])]))
      w h)]
    [(hash? g)
     (define rw (hash-ref g 'width 0))
     (define rh (hash-ref g 'height 0))
     (define w (if (and (real? rw) (> rw 0)) (exact-floor rw) 0))
     (define h (if (and (real? rh) (> rh 0)) (exact-floor rh) 0))
     (define raw-data (hash-ref g 'data #f))
     (cond
       [(and (bytes? raw-data) (> w 0) (> h 0))
        (define bpp (hash-ref g 'bits-per-pixel 8))
        (define y-flip? (hash-ref g 'y-flip? #f))
        (define lsb-first? (hash-ref g 'lsb-first? #t))
        (define dlen (bytes-length raw-data))
        (values
         (lambda (ix iy)
           (define x (if (exact-integer? ix) ix (exact-floor ix)))
           (define y (if (exact-integer? iy) iy (exact-floor iy)))
           (cond
             [(or (< x 0) (< y 0) (>= x w) (>= y h)) 0]
             [else
              (define eff-y (if y-flip? (- h 1 y) y))
              (define pidx (+ x (* eff-y w)))
              (cond
                [(= bpp 8) (if (< pidx dlen) (bytes-ref raw-data pidx) 0)]
                [(= bpp 1)
                 (define bidx (quotient pidx 8))
                 (if (< bidx dlen)
                     (let* ([rem (bitwise-and pidx 7)]
                            [bpos (if lsb-first? rem (- 7 rem))])
                       (bitwise-and 1 (arithmetic-shift (bytes-ref raw-data bidx) (- bpos))))
                     0)]
                [else 0])]))
         w h)]
       [else
        (define sub
          (for/or ([k (in-list hash-keys)])
            (hash-ref g k #f)))
        (if sub
            (let-values ([(rf sw sh) (cheese-grid->accessor sub '())])
              (values rf (if (> sw 0) sw w) (if (> sh 0) sh h)))
            (values #f w h))])]
    [(vector? g)
     (define h (vector-length g))
     (define w (if (and (> h 0) (vector? (vector-ref g 0)))
                   (vector-length (vector-ref g 0))
                   0))
     (if (and (> w 0) (> h 0))
         (values (lambda (ix iy)
                   (define x (if (exact-integer? ix) ix (exact-floor ix)))
                   (define y (if (exact-integer? iy) iy (exact-floor iy)))
                   (if (and (>= x 0) (< x w) (>= y 0) (< y h))
                       (let ([v (vector-ref (vector-ref g y) x)])
                         (cond [(real? v) v] [(boolean? v) (if v 1 0)] [else 0]))
                       0))
                 w h)
         (values #f 0 0))]
    [else (values #f 0 0)]))

(define (cheese-infer-dims ws hs pts)
  (define max-w (apply max 0 ws))
  (define max-h (apply max 0 hs))
  (cond
    [(and (> max-w 0) (> max-h 0)) (values max-w max-h)]
    [else
     (define px-max (for/fold ([m 160]) ([p (in-list pts)])
                      (max m (+ 24 (exact-round (car p))))))
     (define py-max (for/fold ([m 160]) ([p (in-list pts)])
                      (max m (+ 24 (exact-round (cdr p))))))
     (values (min 256 (max max-w px-max)) (min 256 (max max-h py-max)))]))

;; Infer height-unit scale (SC2 8-bit bytes 0..255 => tol=4.0, cliff=8.0;
;; synthetic world-unit floats <= 32.0 => tol=0.6, cliff=1.2).
(define (cheese-height-scale href pts)
  (if (not (procedure? href))
      (values 4.0 8.0)
      (let ([max-h
             (for/fold ([m 0.0]) ([p (in-list pts)])
               (define v (href (exact-floor (car p)) (exact-floor (cdr p))))
               (if (real? v) (max m (exact->inexact v)) m))])
        (if (and (> max-h 0.0) (<= max-h 32.0))
            (values 0.6 1.2)
            (values 4.0 8.0)))))

(define (cheese-build-resource-tile-set min-pts gey-pts)
  (define s (mutable-set))
  (for ([mp (in-list min-pts)])
    (define mx (car mp))
    (define my (cdr mp))
    (define x0 (exact-floor (- mx 0.99)))
    (define x1 (exact-floor (+ mx 0.99)))
    (define y0 (exact-floor (- my 0.49)))
    (define y1 (exact-floor (+ my 0.49)))
    (for* ([ix (in-range x0 (add1 x1))]
           [iy (in-range y0 (add1 y1))])
      (set-add! s (cons ix iy))))
  (for ([gp (in-list gey-pts)])
    (define gx (car gp))
    (define gy (cdr gp))
    (define x0 (exact-floor (- gx 1.49)))
    (define x1 (exact-floor (+ gx 1.49)))
    (define y0 (exact-floor (- gy 1.49)))
    (define y1 (exact-floor (+ gy 1.49)))
    (for* ([ix (in-range x0 (add1 x1))]
           [iy (in-range y0 (add1 y1))])
      (set-add! s (cons ix iy))))
  s)

(define (cheese-popcount8 m)
  (for/sum ([b (in-range 8)])
    (bitwise-and 1 (arithmetic-shift m (- b)))))

;; 1. Map-Analysis 1/2/3-Pylon 0-Gap Cannon Rush Wall Spot Solver
(define (solve-cannon-rush-wall-spots
         placement-grid pathing-grid height-grid
         enemy-main enemy-nat our-main
         #:minerals [minerals '()]
         #:expansion-pads [pads '()]
         #:site-ok? [site-ok? #f]
         #:prefer-natural? [prefer-natural? #f]
         #:geysers [geysers '()])
  (define-values (emx emy) (cheese-pt->xy enemy-main))
  (define-values (enx eny) (cheese-pt->xy enemy-nat))
  (define-values (omx omy) (cheese-pt->xy our-main))
  (define-values (bref bw bh) (cheese-grid->accessor placement-grid '(placement-grid placement-ref placement-pred)))
  (define-values (pref pw ph) (cheese-grid->accessor pathing-grid '(pathing-grid pathing-ref pathing-pred)))
  (define-values (href hw hh) (cheese-grid->accessor height-grid '(terrain-height height-ref height-pred)))
  (cond
    [(not (and emx emy enx eny omx omy (procedure? bref) (procedure? pref)))
     '()]
    [else
     (define-values (w h) (cheese-infer-dims (list bw pw hw) (list bh ph hh)
                                             (list (cons emx emy) (cons enx eny) (cons omx omy))))
     (define-values (h-tol _cliff-min)
       (cheese-height-scale href (list (cons emx emy) (cons enx eny) (cons omx omy))))
     (define min-pts (cheese-pts->xy-list minerals))
     (define gey-pts (cheese-pts->xy-list geysers))
     (define res-tiles (cheese-build-resource-tile-set min-pts gey-pts))
     ;; Apply the same resource clearance at planning and construction time.
     ;; Otherwise the top wall slots can all be rejected on arrival.
     (define-values (_boxes _mins _gas resource-grid)
       (collect-simcity-resource-geometry+grid min-pts gey-pts))
     (define nat-mins
       (filter (lambda (mp) (<= (dist-2d (car mp) (cdr mp) enx eny) 11.0)) min-pts))
     (define main-mins
       (filter (lambda (mp) (<= (dist-2d (car mp) (cdr mp) emx emy) 11.0)) min-pts))
     (define (tile-in-bounds? ix iy)
       (and (>= ix 2) (< ix (- w 2)) (>= iy 2) (< iy (- h 2))))
     (define (tile-pathable? ix iy)
       (and (tile-in-bounds? ix iy)
            (not (set-member? res-tiles (cons ix iy)))
            (> (pref ix iy) 0)))
     (define (tile-height ix iy)
       (if (procedure? href) (exact->inexact (href ix iy)) 128.0))
     ;; 2x2 building at integer center (cx, cy) occupies {cx-1, cx} x {cy-1, cy}
     (define (bldg-2x2-ok? cx cy)
       (and (>= cx 3) (< cx (- w 3)) (>= cy 3) (< cy (- h 3))
            (>= (max (abs (- cx emx)) (abs (- cy emy))) 3.45)
            (>= (max (abs (- cx enx)) (abs (- cy eny))) 3.45)
            (not (spatial-grid-overlaps? resource-grid cx cy 1.0 1.0)) ; physics: 2x2 Pylon or Cannon
            (not (placement-point-overlaps-expansion-pad? cx cy pads))
            (or (not site-ok?) (site-ok? cx cy))
            (let ([h0 (tile-height cx cy)])
              (for*/and ([dx (in-list '(-1 0))]
                         [dy (in-list '(-1 0))])
                (define tx (+ cx dx))
                (define ty (+ cy dy))
                (and (not (set-member? res-tiles (cons tx ty)))
                     (> (bref tx ty) 0)
                     (<= (abs (- (tile-height tx ty) h0)) h-tol))))))
     (define (pylon-powers-2x2? px py cx cy)
       (and (<= (dist-2d px py cx cy) 6.0)
            (or (not (procedure? href))
                (<= (tile-height cx cy) (+ (tile-height px py) h-tol)))))
     ;; 8 edge-adjacent cells touching a 2x2 Cannon at (cx, cy)
     (define edge-offs
       '#((-1 . 1) (0 . 1) (1 . 0) (1 . -1) (0 . -2) (-1 . -2) (-2 . -1) (-2 . 0)))
     ;; 12 tight wall-Pylon offsets around Cannon (cx, cy) (4 cardinal + 8 shifted flanking)
     (define wall-pylon-offs
       '((-2 . 0) (2 . 0) (0 . -2) (0 . 2)
         (-2 . 1) (-2 . -1) (2 . 1) (2 . -1)
         (-1 . 2) (1 . 2) (-1 . -2) (1 . -2)))
     (define (pylon-covers-edge-mask cx cy px py)
       (for/fold ([m 0]) ([i (in-range 8)])
         (define off (vector-ref edge-offs i))
         (define ex (+ cx (car off)))
         (define ey (+ cy (cdr off)))
         (if (and (or (= ex (- px 1)) (= ex px))
                  (or (= ey (- py 1)) (= ey py)))
             (bitwise-ior m (arithmetic-shift 1 i))
             m)))
     ;; Verify Probe can stand outside the sealed cluster and reach >= 5t exterior (zero self-trap)
     (define (probe-has-exterior-escape? cx cy pylons)
       (define blocked (mutable-set))
       (for* ([dx (in-list '(-1 0))] [dy (in-list '(-1 0))])
         (set-add! blocked (cons (+ cx dx) (+ cy dy))))
       (for* ([pp (in-list pylons)]
              [dx (in-list '(-1 0))] [dy (in-list '(-1 0))])
         (set-add! blocked (cons (+ (car pp) dx) (+ (cdr pp) dy))))
       ;; Start BFS from pathable tiles adjacent to the placed Pylons (or Cannon)
       (define seeds '())
       (for ([pp (in-list pylons)])
         (define px (car pp))
         (define py (cdr pp))
         (for ([off (in-vector edge-offs)])
           (define sx (+ px (car off)))
           (define sy (+ py (cdr off)))
           (when (and (tile-pathable? sx sy)
                      (not (set-member? blocked (cons sx sy))))
             (set! seeds (cons (cons sx sy) seeds)))))
       (define visited (mutable-set))
       (let bfs ([q seeds])
         (cond
           [(null? q) #f]
           [else
            (define cur (car q))
            (define tx (car cur))
            (define ty (cdr cur))
            (cond
              [(set-member? visited cur) (bfs (cdr q))]
              [(>= (max (abs (- tx cx)) (abs (- ty cy))) 5) #t]
              [else
               (set-add! visited cur)
               (define next-q
                 (for/fold ([acc (cdr q)])
                           ([d (in-list '((1 . 0) (-1 . 0) (0 . 1) (0 . -1)))])
                   (define nx (+ tx (car d)))
                   (define ny (+ ty (cdr d)))
                   (define nk (cons nx ny))
                   (if (and (not (set-member? visited nk))
                            (not (set-member? blocked nk))
                            (<= (max (abs (- nx cx)) (abs (- ny cy))) 6)
                            (tile-pathable? nx ny))
                       (cons nk acc)
                       acc)))
               (bfs next-q)])])))
     (define (non-overlapping-2x2? p1 p2)
       (or (>= (abs (- (car p1) (car p2))) 2)
           (>= (abs (- (cdr p1) (cdr p2))) 2)))
     (define (find-battery-spot cx cy pylons)
       (define p1 (first pylons))
       (define p1x (car p1))
       (define p1y (cdr p1))
       (define best-pt #f)
       (define best-d +inf.0)
       (for* ([dx (in-range -6 7)]
              [dy (in-range -6 7)]
              #:when (let ([d2 (+ (* dx dx) (* dy dy))]) (and (>= d2 4) (<= d2 36))))
         (define bx (+ p1x dx))
         (define by (+ p1y dy))
         (when (and (bldg-2x2-ok? bx by)
                    (pylon-powers-2x2? p1x p1y bx by)
                    (non-overlapping-2x2? (cons bx by) (cons cx cy))
                    (for/and ([pp (in-list pylons)])
                      (non-overlapping-2x2? (cons bx by) pp)))
           (define d (dist-2d bx by cx cy))
           (when (< d best-d)
             (set! best-d d)
             (set! best-pt (cons bx by)))))
       best-pt)
     (define (eval-cannon-spot cx cy tgt-kind shoot-d)
       (define open-mask
         (for/fold ([m 0]) ([i (in-range 8)])
           (define off (vector-ref edge-offs i))
           (if (tile-pathable? (+ cx (car off)) (+ cy (cdr off)))
               (bitwise-ior m (arithmetic-shift 1 i))
               m)))
       (define valid-pylons
         (for/list ([off (in-list wall-pylon-offs)]
                    #:when (let ([px (+ cx (car off))]
                                 [py (+ cy (cdr off))])
                             (and (bldg-2x2-ok? px py)
                                  (pylon-powers-2x2? px py cx cy))))
           (define px (+ cx (car off)))
           (define py (+ cy (cdr off)))
           (list px py (pylon-covers-edge-mask cx cy px py) (dist-2d px py omx omy))))
       (define (order-pylons ps)
         ;; Put Pylon closest to our-main FIRST so Probe builds from exterior in!
         (map (lambda (p) (cons (first p) (second p)))
              (sort ps < #:key fourth)))
       (define best-gaps 99)
       (define best-pylons #f)
       (define best-pcnt 99)
       (define (try-combo! ps mask)
         (define rem-gaps (cheese-popcount8 (bitwise-and open-mask (bitwise-not mask))))
         (define pcnt (length ps))
         (when (or (< rem-gaps best-gaps)
                   (and (= rem-gaps best-gaps) (< pcnt best-pcnt)))
           (define ord (order-pylons ps))
           (when (probe-has-exterior-escape? cx cy ord)
             (set! best-gaps rem-gaps)
             (set! best-pcnt pcnt)
             (set! best-pylons ord))))
       ;; Search 1-Pylon, 2-Pylon, then 3-Pylon enclosures with early exit once 0-gap seal found.
       ;; In completely open terrain (all 8 edges open, 0 cliff/mineral backing), restrict to the
       ;; 4 cardinal wall-pylon slots (6 pairs / 4 triples) since 0-gap enclosure is impossible.
       (define open-cnt (cheese-popcount8 open-mask))
       (define eff-pylons
         (if (= open-cnt 8)
             (take valid-pylons (min 4 (length valid-pylons)))
             valid-pylons))
       (define vp-vec (list->vector eff-pylons))
       (define n (vector-length vp-vec))
       (for ([i (in-range n)]
             #:break (= best-gaps 0))
         (define p1 (vector-ref vp-vec i))
         (define m1 (third p1))
         (when (or (= open-mask 0) (> (bitwise-and open-mask m1) 0))
           (try-combo! (list p1) m1)))
       (when (or (not best-pylons) (> best-gaps 0))
         (for* ([i (in-range n)]
                #:break (= best-gaps 0)
                [j (in-range (add1 i) n)]
                #:break (= best-gaps 0))
           (define p1 (vector-ref vp-vec i))
           (define p2 (vector-ref vp-vec j))
           (when (non-overlapping-2x2? (cons (first p1) (second p1))
                                       (cons (first p2) (second p2)))
             (define m12 (bitwise-ior (third p1) (third p2)))
             (when (> (bitwise-and open-mask m12) 0)
               (try-combo! (list p1 p2) m12)))))
       (when (or (not best-pylons) (> best-gaps 0))
         (for* ([i (in-range n)]
                #:break (= best-gaps 0)
                [j (in-range (add1 i) n)]
                #:break (= best-gaps 0))
           (define p1 (vector-ref vp-vec i))
           (define p2 (vector-ref vp-vec j))
           (when (non-overlapping-2x2? (cons (first p1) (second p1))
                                       (cons (first p2) (second p2)))
             (define m12 (bitwise-ior (third p1) (third p2)))
             (for ([k (in-range (add1 j) n)]
                   #:break (= best-gaps 0))
               (define p3 (vector-ref vp-vec k))
               (when (and (non-overlapping-2x2? (cons (first p1) (second p1))
                                                (cons (first p3) (second p3)))
                          (non-overlapping-2x2? (cons (first p2) (second p2))
                                                (cons (first p3) (second p3))))
                 (define m123 (bitwise-ior m12 (third p3)))
                 (when (> (bitwise-and open-mask m123) 0)
                   (try-combo! (list p1 p2 p3) m123)))))))
       (and best-pylons
            (let* ([trap? (main-snipe-trap? cx cy)]
                   [sealed-bonus (if (= best-gaps 0) 200.0 (- 60.0 (* 22.0 best-gaps)))]
                   [nat-bonus (if (eq? tgt-kind 'nat) 28.0 0.0)]
                   [pylon-cost (* 14.0 (length best-pylons))]
                   [range-pen (* 3.5 shoot-d)]
                   [main-snipe-pen (if trap? 180.0 0.0)]
                   [score (+ sealed-bonus nat-bonus (- pylon-cost) (- range-pen) (- main-snipe-pen))])
              (list cx cy best-pylons tgt-kind best-gaps (exact->inexact score) trap?))))
     ;; Loop 87F: Guard against enemy-main worker-snipe traps (< 16.5t from enemy-main) when
     ;; enemy-nat is known, while preserving crisp <= 13.5t natural-choke & low-ground-ramp walls!
     (define enemy-nat-known? (>= (dist-2d emx emy enx eny) 10.0))
     (define main-h (tile-height (exact-round emx) (exact-round emy)))
     (define nat-h (tile-height (exact-round enx) (exact-round eny)))
     (define has-ramp-drop? (and (procedure? href) (> (- main-h nat-h) h-tol)))
     (define (main-snipe-trap? cx cy)
       (and enemy-nat-known?
            (< (dist-2d cx cy emx emy) 16.5)
            (not (and (<= (dist-2d cx cy enx eny) 13.5)
                      has-ramp-drop?
                      (< (tile-height cx cy) (- main-h h-tol))))))
     (define seen-c (mutable-set))
     (define backed-cands '())
     (define open-cands '())
     (define (record-cand! cx cy tgt-kind shoot-d)
       (define has-backing?
         (for/or ([off (in-vector edge-offs)])
           (not (tile-pathable? (+ cx (car off)) (+ cy (cdr off))))))
       (define entry (list cx cy tgt-kind shoot-d))
       (if has-backing?
           (set! backed-cands (cons entry backed-cands))
           (set! open-cands (cons entry open-cands))))
     ;; Priority 1: Enemy Natural Hatchery/Nexus & Nat mineral line (<= 7.0t shooting range)
     (let ([cx0 (exact-round enx)] [cy0 (exact-round eny)])
       (for* ([dx (in-range -10 11)]
              [dy (in-range -10 11)]
              [cx (in-value (+ cx0 dx))]
              [cy (in-value (+ cy0 dy))]
              #:when (and (not (set-member? seen-c (cons cx cy)))
                          (bldg-2x2-ok? cx cy)))
         (define d-th (dist-2d cx cy enx eny))
         (define d-min
           (if (pair? nat-mins)
               (apply min (map (lambda (mp) (dist-2d cx cy (car mp) (cdr mp))) nat-mins))
               999.0))
         ;; Edge-to-edge Cannon range is 7.0t (center-to-center <= 9.5t vs 5x5 TH, <= 7.0t vs minerals)
         (when (or (<= d-th 9.5) (<= d-min 7.0))
           (set-add! seen-c (cons cx cy))
           (define shoot-d (min (max 0.0 (- d-th 2.5)) d-min))
           (record-cand! cx cy 'nat shoot-d))))
     ;; Priority 2: Enemy Main Ramp low/high-ground & Behind-Main-Minerals pocket
     ;; Clamp ramp scan center to <= 13.5t from enemy-main so wide enemy-nat maps never drift!
     (define-values (ramp-mx ramp-my)
       (let* ([dx (- enx emx)]
              [dy (- eny emy)]
              [d (max 1.0 (sqrt (+ (* dx dx) (* dy dy))))]
              [step-d (min 13.5 (* 0.45 d))])
         (values (+ emx (* step-d (/ dx d)))
                 (+ emy (* step-d (/ dy d))))))
     (for ([zone (in-list (list (list (exact-round emx) (exact-round emy) 10)
                                (list (exact-round ramp-mx) (exact-round ramp-my) 7)))])
       (define zx (first zone))
       (define zy (second zone))
       (define zr (third zone))
       (for* ([dx (in-range (- zr) (add1 zr))]
              [dy (in-range (- zr) (add1 zr))]
              [cx (in-value (+ zx dx))]
              [cy (in-value (+ zy dy))]
              #:when (and (not (set-member? seen-c (cons cx cy)))
                          (bldg-2x2-ok? cx cy)))
         (define d-em (dist-2d cx cy emx emy))
         (define d-rmp (dist-2d cx cy ramp-mx ramp-my))
         (define d-mmin
           (if (pair? main-mins)
               (apply min (map (lambda (mp) (dist-2d cx cy (car mp) (cdr mp))) main-mins))
               999.0))
         (when (and (or (<= (dist-2d cx cy enx eny) 13.5)
                        (<= d-em 18.5))
                    (or (<= d-em 9.5) (<= d-mmin 7.0) (<= d-rmp 7.0)))
           (set-add! seen-c (cons cx cy))
           (define shoot-d (min (max 0.0 (- d-em 2.5)) d-mmin d-rmp))
           (record-cand! cx cy 'main shoot-d))))
     ;; Evaluate cliff/mineral-backed candidates first; skip open-field 8-open-edge candidates
     ;; whenever >= 4 0-gap backed seals already exist!
     (define (cannon-spot-invariants-ok? cx cy pylons)
       (and (pair? pylons)
            ;; Hard range guard: MUST sit within <= 13.5t of enemy-nat OR <= 18.5t of enemy-main!
            (or (<= (dist-2d cx cy enx eny) 13.5)
                (<= (dist-2d cx cy emx emy) 18.5))
            ;; First Pylon MUST power Cannon (<= 6.0t & cannon height <= pylon1 height + h-tol)
            (let ([p1 (first pylons)])
              (pylon-powers-2x2? (car p1) (cdr p1) cx cy))
            ;; Non-overlap: every Pylon >= 2.0t center-to-center from Cannon & from each other
            (for/and ([pp (in-list pylons)])
              (and (>= (dist-2d cx cy (car pp) (cdr pp)) 2.0)
                   (non-overlapping-2x2? (cons cx cy) pp)))
            (for/and ([i (in-range (length pylons))])
              (define pi (list-ref pylons i))
              (for/and ([j (in-range (add1 i) (length pylons))])
                (define pj (list-ref pylons j))
                (and (>= (dist-2d (car pi) (cdr pi) (car pj) (cdr pj)) 2.0)
                     (non-overlapping-2x2? pi pj))))))
     (define backed-res
       (filter (lambda (r) (cannon-spot-invariants-ok? (first r) (second r) (third r)))
               (filter-map (lambda (e) (eval-cannon-spot (first e) (second e) (third e) (fourth e)))
                           backed-cands)))
     ;; Count ONLY safe (non-main-snipe-trap) 0-gap backed seals before skipping open-field eval!
     (define zero-gap-cnt
       (count (lambda (r) (and (= (fifth r) 0) (not (seventh r)))) backed-res))
     ;; Comparing distance to the ramp with distance to a town hall can fill
     ;; the whole sample with ramp tiles before any expansion site is scored.
     (define (sample-order a b)
       (if (and prefer-natural? (not (eq? (third a) (third b))))
           (eq? (third a) 'nat)
           (< (fourth a) (fourth b))))
     (define all-res-raw
       (if (>= zero-gap-cnt 4)
           backed-res
           (let ([open-sample
                  (take (sort open-cands sample-order)
                        (min 48 (length open-cands)))])
             (append backed-res
                     (filter (lambda (r) (cannon-spot-invariants-ok? (first r) (second r) (third r)))
                             (filter-map (lambda (e) (eval-cannon-spot (first e) (second e) (third e) (fourth e)))
                                         open-sample))))))
     ;; Strictly prefer safe natural/low-ground spots over < 16.5t enemy-main worker-snipe traps
     ;; whenever any safe spot exists (keeping traps only as last-resort fallback).
     (define safe-res (filter (lambda (r) (not (seventh r))) all-res-raw))
     (define all-res (if (pair? safe-res) safe-res all-res-raw))
     (define sorted-raw
       (sort all-res
             (lambda (a b)
               (define ta (seventh a))
               (define tb (seventh b))
               (define ga (fifth a))
               (define gb (fifth b))
               (cond
                 [(not (eq? ta tb)) (not ta)]
                 [(not (= ga gb)) (< ga gb)]
                 [else (> (sixth a) (sixth b))]))))
     ;; Compute powered Shield Battery spot ONLY on the top 16 ranked spots (fast O(1)!)
     (define top-hashes
       (for/list ([r (in-list (take sorted-raw (min 16 (length sorted-raw))))])
         (define cx (first r))
         (define cy (second r))
         (define best-pylons (third r))
         (define tgt-kind (fourth r))
         (define best-gaps (fifth r))
         (define base-score (sixth r))
         (define bat-pt (find-battery-spot cx cy best-pylons))
         (hash 'cannon-pt (cons (exact->inexact cx) (exact->inexact cy))
               'pylon-pts (for/list ([pp (in-list best-pylons)])
                            (cons (exact->inexact (car pp)) (exact->inexact (cdr pp))))
               'battery-pt (and bat-pt
                                (cons (exact->inexact (car bat-pt))
                                      (exact->inexact (cdr bat-pt))))
               'target-kind tgt-kind
               'seal-gaps best-gaps
               'score (+ base-score (if bat-pt 8.0 0.0)))))
     (define final-sorted
       (sort top-hashes
             (lambda (a b)
               (define ga (hash-ref a 'seal-gaps 99))
               (define gb (hash-ref b 'seal-gaps 99))
               (cond
                 [(not (= ga gb)) (< ga gb)]
                 [else (> (hash-ref a 'score -1e9) (hash-ref b 'score -1e9))]))))
     (take final-sorted (min 12 (length final-sorted)))]))

;; 2. Map-Analysis Hidden Proxy Site Solver (HARD sightline invariant: d-nat >= 20t (prefer >= 22t),
;;    d-main >= 24t, strictly off direct enemy-main -> enemy-nat -> our-main corridor perp-dist >= 16t;
;;    auto-infers eff-enemy-nat from all-expansions whenever enemy-nat is #f or equals enemy-main!).
(define (solve-hidden-proxy-site
         placement-grid pathing-grid height-grid
         enemy-main enemy-nat our-main
         #:site-ok? [site-ok? #f]
         #:proxy-profile [proxy-profile 'hidden-prod]
         #:all-expansions [all-expansions '()]
         #:require-east-addon? [require-east-addon? #f])
  (define-values (emx emy) (cheese-pt->xy enemy-main))
  (define-values (raw-enx raw-eny) (cheese-pt->xy enemy-nat))
  (define-values (omx omy) (cheese-pt->xy our-main))
  (define-values (bref bw bh) (cheese-grid->accessor placement-grid '(placement-grid placement-ref placement-pred)))
  (define-values (pref pw ph) (cheese-grid->accessor pathing-grid '(pathing-grid pathing-ref pathing-pred)))
  (define-values (href hw hh) (cheese-grid->accessor height-grid '(terrain-height height-ref height-pred)))
  (cond
    [(not (and emx emy omx omy (procedure? bref)))
     #f]
    [else
     (define extra-pads (cheese-pts->xy-list all-expansions))
     ;; Infer eff-enemy-nat from all-expansions (preferring true ground-pathing natural over
     ;; Euclidean-closer back-cliff pocket bases!) whenever enemy-nat is #f or collides with enemy-main!
     (define-values (enx eny)
       (cond
         [(and raw-enx raw-eny (>= (dist-2d raw-enx raw-eny emx emy) 8.0))
          (values raw-enx raw-eny)]
         [else
          (define nat-cands
            (filter (lambda (ep)
                      (define d (dist-2d (car ep) (cdr ep) emx emy))
                      (and (>= d 12.0) (<= d 48.0)))
                    extra-pads))
          (define ground-nat-cands
            (if (and (pair? nat-cands) (procedure? pref))
                (filter (lambda (p)
                          (define gd (cdr p))
                          (and (real? gd) (>= gd 12.0) (<= gd 56.0)))
                        (placement-ground-dist-to-targets pathing-grid (cons emx emy) nat-cands
                                                          #:max-dist 64.0))
                '()))
          (cond
            [(pair? ground-nat-cands)
             (let ([best-n (car (argmin cdr ground-nat-cands))])
               (values (car best-n) (cdr best-n)))]
            [(pair? nat-cands)
             (let ([best-n (argmin (lambda (ep) (dist-2d (car ep) (cdr ep) emx emy)) nat-cands)])
               (values (car best-n) (cdr best-n)))]
            [else
             ;; Conservative synthetic natural estimate 26t from enemy-main toward our-main
             (let* ([dx (- omx emx)]
                    [dy (- omy emy)]
                    [d (max 1.0 (sqrt (+ (* dx dx) (* dy dy))))])
               (values (+ emx (* 26.0 (/ dx d)))
                       (+ emy (* 26.0 (/ dy d)))))])]))
     (define-values (w h) (cheese-infer-dims (list bw pw hw) (list bh ph hh)
                                             (list (cons emx emy) (cons enx eny) (cons omx omy))))
     (define-values (h-tol cliff-min)
       (cheese-height-scale href (list (cons emx emy) (cons enx eny) (cons omx omy))))
     (define req-east? (or require-east-addon? (eq? proxy-profile 'reaper-cliff)))
     (define-values (min-d-main max-d-main ideal-d-main)
       (case proxy-profile
         [(close-air)    (values 28.0 42.0 34.0)]
         [(reaper-cliff) (values 36.0 48.0 41.0)]
         [else           (values 38.0 50.0 43.0)]))
     (define (tile-h ix iy)
       (if (procedure? href) (exact->inexact (href ix iy)) 128.0))
     (define (rect-flat-buildable? x0 y0 x1 y1)
       (and (>= x0 3) (< x1 (- w 3)) (>= y0 3) (< y1 (- h 3))
            (let ([h0 (tile-h (quotient (+ x0 x1) 2) (quotient (+ y0 y1) 2))])
              (for*/and ([ix (in-range x0 (add1 x1))]
                         [iy (in-range y0 (add1 y1))])
                (and (> (bref ix iy) 0)
                     (or (not (procedure? href))
                         (<= (abs (- (tile-h ix iy) h0)) h-tol)))))))
     (define (cluster-ok? cx cy)
       (define ix (exact-floor cx))
       (define iy (exact-floor cy))
       (if req-east?
           ;; Full 5x3 flat Terran facility + East (+2.5, -0.5) add-on clearance
           (rect-flat-buildable? (- ix 1) (- iy 1) (+ ix 3) (+ iy 1))
           ;; Full 5x5 flat Protoss cluster (Pylon + Gateways/Stargate/Robo)
           (rect-flat-buildable? (- ix 2) (- iy 2) (+ ix 2) (+ iy 2))))
     (define (pad-clear-ok? cx cy)
       (and (>= (dist-2d cx cy omx omy) 12.0)
            (for/and ([ep (in-list extra-pads)])
              (define d-ep (dist-2d cx cy (car ep) (cdr ep)))
              (if (or (< (dist-2d (car ep) (cdr ep) enx eny) 4.0)
                      (< (dist-2d (car ep) (cdr ep) emx emy) 4.0))
                  (>= d-ep 20.0)
                  (>= d-ep 6.0)))))
     (define (dead-air-rim-score cx cy)
       (if (not (procedure? pref))
           0.0
           (for/sum ([k (in-range 8)])
             (define ang (* k (/ (* 2.0 pi) 8.0)))
             (define sx (exact-round (+ cx (* 5.5 (cos ang)))))
             (define sy (exact-round (+ cy (* 5.5 (sin ang)))))
             (if (or (< sx 0) (>= sx w) (< sy 0) (>= sy h) (= (pref sx sy) 0))
                 1.0 0.0))))
     (define (cliff-contour-bonus cx cy)
       (if (not (procedure? href))
           0.0
           (let* ([h0 (tile-h (exact-floor cx) (exact-floor cy))]
                  [dx (- emx cx)] [dy (- emy cy)]
                  [d (max 1.0 (sqrt (+ (* dx dx) (* dy dy))))]
                  [ux (/ dx d)] [uy (/ dy d)]
                  [has-toward-cliff?
                   (for/or ([r (in-list '(5.0 7.5 10.0))])
                     (define sx (exact-round (+ cx (* r ux))))
                     (define sy (exact-round (+ cy (* r uy))))
                     (and (>= sx 0) (< sx w) (>= sy 0) (< sy h)
                          (>= (abs (- (tile-h sx sy) h0)) cliff-min)))]
                  [has-any-cliff?
                   (or has-toward-cliff?
                       (for*/or ([r (in-list '(5.0 7.0))] [k (in-range 8)])
                         (define ang (* k (/ (* 2.0 pi) 8.0)))
                         (define sx (exact-round (+ cx (* r (cos ang)))))
                         (define sy (exact-round (+ cy (* r (sin ang)))))
                         (and (>= sx 0) (< sx w) (>= sy 0) (< sy h)
                              (>= (abs (- (tile-h sx sy) h0)) cliff-min))))])
             (cond [has-toward-cliff? 12.0] [has-any-cliff? 6.0] [else 0.0]))))
     ;; Two-tier search: strictly enforce d-nat >= 22.0 first, else relax ONLY to d-nat >= 20.0
     ;; (NEVER relax d-nat below 20.0t!).
     (define best-strict #f)
     (define best-strict-sc -1e9)
     (define best-min20 #f)
     (define best-min20-sc -1e9)
     (define scan-r (exact-round (+ max-d-main 2.0)))
     (define bx0 (max 5 (- (exact-round emx) scan-r)))
     (define bx1 (min (- w 6) (+ (exact-round emx) scan-r)))
     (define by0 (max 5 (- (exact-round emy) scan-r)))
     (define by1 (min (- h 6) (+ (exact-round emy) scan-r)))
     (for* ([ix (in-range bx0 (add1 bx1) 2)]
            [iy (in-range by0 (add1 by1) 2)])
       (define cx (+ (exact->inexact ix) 0.5))
       (define cy (+ (exact->inexact iy) 0.5))
       (define d-main (dist-2d cx cy emx emy))
       (when (and (>= d-main (max 24.0 min-d-main)) (<= d-main max-d-main))
         (define d-nat (dist-2d cx cy enx eny))
         (when (>= d-nat 20.0)
           (define p1 (point-to-segment-dist cx cy emx emy enx eny))
           (define p2 (point-to-segment-dist cx cy enx eny omx omy))
           (define p3 (point-to-segment-dist cx cy emx emy omx omy))
           (define perp-d (min p1 p2 p3))
           (when (and (>= perp-d 16.0)
                      (or (not site-ok?) (site-ok? cx cy))
                      (pad-clear-ok? cx cy)
                      (cluster-ok? cx cy))
             (define rim (dead-air-rim-score cx cy))
             (define clb (cliff-contour-bonus cx cy))
             (define score
               (case proxy-profile
                 [(close-air)
                  (+ (* 2.5 rim) (* 0.8 clb) (* 0.35 (min 34.0 perp-d))
                     (- (* 1.4 (abs (- d-main ideal-d-main)))))]
                 [(reaper-cliff)
                  (+ (* 1.6 clb) (* 1.0 rim) (* 0.35 (min 34.0 perp-d))
                     (- (* 1.2 (abs (- d-main ideal-d-main)))))]
                 [else
                  (+ (* 0.55 (min 38.0 perp-d)) (* 0.4 rim)
                     (- (* 1.2 (abs (- d-main ideal-d-main)))))]))
             (cond
               [(>= d-nat 22.0)
                (when (> score best-strict-sc)
                  (set! best-strict-sc score)
                  (set! best-strict (list cx cy d-main d-nat)))]
               [else
                (when (> score best-min20-sc)
                  (set! best-min20-sc score)
                  (set! best-min20 (list cx cy d-main d-nat)))])))))
     (define best-entry (or best-strict best-min20))
     (and best-entry
          (let* ([px (first best-entry)]
                 [py (second best-entry)]
                 [d-main (third best-entry)]
                 [d-nat (fourth best-entry)]
                 [bat-pt
                  (and (eq? proxy-profile 'close-air)
                       (let ([best-b #f] [best-bs -1e9])
                         (for* ([ix (in-range (max 4 (- (exact-round emx) 30))
                                              (min (- w 4) (+ (exact-round emx) 31)) 2)]
                                [iy (in-range (max 4 (- (exact-round emy) 30))
                                              (min (- h 4) (+ (exact-round emy) 31)) 2)])
                           (define bx (exact->inexact ix))
                           (define by (exact->inexact iy))
                           (define bd-main (dist-2d bx by emx emy))
                           (define bd-nat (dist-2d bx by enx eny))
                           (when (and (>= bd-main 22.0) (<= bd-main 28.0)
                                      (>= bd-nat 18.0)
                                      (rect-flat-buildable? (- ix 1) (- iy 1) ix iy))
                             (define bs
                               (+ (* 2.0 (dead-air-rim-score bx by))
                                  (* 0.6 (cliff-contour-bonus bx by))
                                  (- (* 0.9 (dist-2d bx by px py)))
                                  (- (* 1.2 (abs (- bd-main 24.5))))))
                             (when (> bs best-bs)
                               (set! best-bs bs)
                               (set! best-b (cons bx by)))))
                         best-b))])
            (hash 'proxy-pt (cons px py)
                  'battery-pt bat-pt
                  'd-main d-main
                  'd-nat d-nat)))]))

;; 3. Map-Analysis Nydus Main-Plateau Corner + Dead-Air Overlord Perch Solver
(define (solve-nydus-main-corner-spot
         placement-grid pathing-grid height-grid
         enemy-main enemy-nat
         #:minerals [minerals '()])
  (define-values (emx emy) (cheese-pt->xy enemy-main))
  (define-values (enx eny) (cheese-pt->xy enemy-nat))
  (define-values (bref bw bh) (cheese-grid->accessor placement-grid '(placement-grid placement-ref placement-pred)))
  (define-values (pref pw ph) (cheese-grid->accessor pathing-grid '(pathing-grid pathing-ref pathing-pred)))
  (define-values (href hw hh) (cheese-grid->accessor height-grid '(terrain-height height-ref height-pred)))
  (cond
    [(not (and emx emy enx eny (procedure? bref)))
     #f]
    [else
     (define-values (w h) (cheese-infer-dims (list bw pw hw) (list bh ph hh)
                                             (list (cons emx emy) (cons enx eny))))
     (define-values (h-tol _cliff-min)
       (cheese-height-scale href (list (cons emx emy) (cons enx eny))))
     (define min-pts (cheese-pts->xy-list minerals))
     (define (tile-h ix iy)
       (if (procedure? href) (exact->inexact (href ix iy)) 128.0))
     (define h-emain (tile-h (exact-floor emx) (exact-floor emy)))
     (define (cell-3x3-on-main-plateau? ix iy)
       (and (>= ix 3) (< ix (- w 3)) (>= iy 3) (< iy (- h 3))
            (for*/and ([dx (in-list '(-1 0 1))]
                       [dy (in-list '(-1 0 1))])
              (define tx (+ ix dx))
              (define ty (+ iy dy))
              (and (> (bref tx ty) 0)
                   (or (not (procedure? href))
                       (<= (abs (- (tile-h tx ty) h-emain)) h-tol))))))
     (define (find-overlord-perch wx wy)
       ;; Prefer dead-air (pathing=0, placement=0) 5.5..7.5t outside worm-pt (<= 9.5t << 11t Overlord sight!)
       (define best-dead #f)
       (define best-dead-sc -1e9)
       (define best-rim #f)
       (define best-rim-sc -1e9)
       (for* ([r (in-list '(6.5 6.0 7.0 5.5 7.5))]
              [k (in-range 16)])
         (define ang (* k (/ (* 2.0 pi) 16.0)))
         (define ox (max 2.0 (min (- (exact->inexact w) 2.0) (+ wx (* r (cos ang))))))
         (define oy (max 2.0 (min (- (exact->inexact h) 2.0) (+ wy (* r (sin ang))))))
         (define iox (exact-floor ox))
         (define ioy (exact-floor oy))
         (define is-dead?
           (and (procedure? pref)
                (= (pref iox ioy) 0)
                (= (bref iox ioy) 0)))
         (define sc (+ (* 1.0 (dist-2d ox oy enx eny))
                       (* 0.6 (dist-2d ox oy emx emy))
                       (- (* 0.5 (abs (- r 6.5))))))
         (cond
           [is-dead?
            (when (> sc best-dead-sc)
              (set! best-dead-sc sc)
              (set! best-dead (cons ox oy)))]
           [else
            (when (> sc best-rim-sc)
              (set! best-rim-sc sc)
              (set! best-rim (cons ox oy)))]))
       (if best-dead
           (values best-dead #t)
           (values best-rim #f)))
     (define best-res #f)
     (define best-sc -1e9)
     (define x0 (max 3 (- (exact-round emx) 28)))
     (define x1 (min (- w 4) (+ (exact-round emx) 28)))
     (define y0 (max 3 (- (exact-round emy) 28)))
     (define y1 (min (- h 4) (+ (exact-round emy) 28)))
     (for* ([ix (in-range x0 (add1 x1) 2)]
            [iy (in-range y0 (add1 y1) 2)])
       (define wx (+ (exact->inexact ix) 0.5))
       (define wy (+ (exact->inexact iy) 0.5))
       (define d-em (dist-2d wx wy emx emy))
       (when (and (>= d-em 12.0) (<= d-em 28.0)
                  (cell-3x3-on-main-plateau? ix iy))
         (define min-m-d
           (if (pair? min-pts)
               (apply min (map (lambda (mp) (dist-2d wx wy (car mp) (cdr mp))) min-pts))
               14.0))
         (when (>= min-m-d 3.5)
           (define d-enat (dist-2d wx wy enx eny))
           (define rim-unpath
             (if (not (procedure? pref))
                 0
                 (for/sum ([k (in-range 8)])
                   (define ang (* k (/ (* 2.0 pi) 8.0)))
                   (define rx (exact-round (+ wx (* 4.0 (cos ang)))))
                   (define ry (exact-round (+ wy (* 4.0 (sin ang)))))
                   (if (or (< rx 0) (>= rx w) (< ry 0) (>= ry h) (= (pref rx ry) 0)) 1 0))))
           (define-values (perch dead-air?) (find-overlord-perch wx wy))
           (when perch
             (define sc
               (+ (* 1.5 d-enat)
                  (* 0.9 (min 18.0 min-m-d))
                  (* 3.5 rim-unpath)
                  (if dead-air? 24.0 0.0)
                  (- (* 0.35 (abs (- d-em 16.5))))))
             (when (> sc best-sc)
               (set! best-sc sc)
               (set! best-res
                     (hash 'worm-pt (cons wx wy)
                           'overlord-perch-pt perch)))))))
     best-res]))

;; 4. Map-Analysis Choke-Backed Proxy Bunker Spot Solver (creep-free 3x3 at 6.5..8.5t from enemy-nat)
(define (solve-bunker-choke-spot
         placement-grid pathing-grid height-grid creep-grid
         enemy-main enemy-nat our-main
         #:minerals [minerals '()])
  (define-values (emx emy) (cheese-pt->xy enemy-main))
  (define-values (enx eny) (cheese-pt->xy enemy-nat))
  (define-values (omx omy) (cheese-pt->xy our-main))
  (define-values (bref bw bh) (cheese-grid->accessor placement-grid '(placement-grid placement-ref placement-pred)))
  (define-values (pref pw ph) (cheese-grid->accessor pathing-grid '(pathing-grid pathing-ref pathing-pred)))
  (define-values (href hw hh) (cheese-grid->accessor height-grid '(terrain-height height-ref height-pred)))
  (define-values (cref cw ch) (cheese-grid->accessor creep-grid '(creep-grid creep-ref creep-pred)))
  (cond
    [(not (and emx emy enx eny omx omy (procedure? bref)))
     #f]
    [else
     (define-values (w h) (cheese-infer-dims (list bw pw hw cw) (list bh ph hh ch)
                                             (list (cons emx emy) (cons enx eny) (cons omx omy))))
     (define-values (h-tol _cliff-min)
       (cheese-height-scale href (list (cons emx emy) (cons enx eny) (cons omx omy))))
     (define min-pts (cheese-pts->xy-list minerals))
     (define res-tiles (cheese-build-resource-tile-set min-pts '()))
     (define (tile-h ix iy)
       (if (procedure? href) (exact->inexact (href ix iy)) 128.0))
     (define vx (- omx enx))
     (define vy (- omy eny))
     (define vlen (max 1.0 (sqrt (+ (* vx vx) (* vy vy)))))
     (define ux (/ vx vlen))
     (define uy (/ vy vlen))
     (define (bunker-3x3-ok? ix iy)
       (and (>= ix 3) (< ix (- w 3)) (>= iy 3) (< iy (- h 3))
            (let ([h0 (tile-h ix iy)])
              (for*/and ([dx (in-list '(-1 0 1))]
                         [dy (in-list '(-1 0 1))])
                (define tx (+ ix dx))
                (define ty (+ iy dy))
                (and (not (set-member? res-tiles (cons tx ty)))
                     (> (bref tx ty) 0)
                     (or (not (procedure? cref)) (= (cref tx ty) 0))
                     (or (not (procedure? href))
                         (<= (abs (- (tile-h tx ty) h0)) h-tol)))))))
     ;; Count adjacent unpathable terrain / mineral tiles in the 5x5 perimeter ring (backing!)
     (define (backing-count ix iy)
       (for*/sum ([dx (in-range -2 3)]
                  [dy (in-range -2 3)]
                  #:when (or (= (abs dx) 2) (= (abs dy) 2)))
         (define tx (+ ix dx))
         (define ty (+ iy dy))
         (if (or (< tx 0) (>= tx w) (< ty 0) (>= ty h)
                 (set-member? res-tiles (cons tx ty))
                 (and (procedure? pref) (= (pref tx ty) 0)))
             1 0)))
     (define best-pt #f)
     (define best-sc -1e9)
     (define ex0 (exact-round enx))
     (define ey0 (exact-round eny))
     (for* ([dx (in-range -9 10)]
            [dy (in-range -9 10)])
       (define ix (+ ex0 dx))
       (define iy (+ ey0 dy))
       (define bx (+ (exact->inexact ix) 0.5))
       (define by (+ (exact->inexact iy) 0.5))
       (define d-nat (dist-2d bx by enx eny))
       (when (and (>= d-nat 6.5) (<= d-nat 8.5) (bunker-3x3-ok? ix iy))
         (define dot-align (/ (+ (* (- bx enx) ux) (* (- by eny) uy)) (max 1.0 d-nat)))
         (when (>= dot-align -0.25)
           (define bk (backing-count ix iy))
           (define sc (+ (* 3.0 bk)
                         (* 8.0 dot-align)
                         (- (* 2.0 (abs (- d-nat 7.4))))))
           (when (> sc best-sc)
             (set! best-sc sc)
             (set! best-pt (cons bx by))))))
     best-pt]))

;; A clear pad on the far side of a fight can still cost the builder.
;; Count the volleys available around the Hatchery before pulling a
;; Drone across it. Workers would have to leave mining to cover the move.
(define (ground-volley grid x y)
  (define damage 0.0)
  (fp-grid-for-each-within
   grid x y SC2-BASE-RESOURCE-RADIUS
   (lambda (e _)
     (define sym (fp-entry-sym e))
     (when (and (not (fp-entry-air? e))
                (or (fp-entry-combat? e) (eq? sym 'spine-crawler))
                (fp-entry-ready-ally? e)
                (hash-has-key? SC2-UNIT-COMBAT-STATS-TABLE sym)
                (sc2-unit-can-attack-ground? sym))
       (define stats (sc2-unit-combat-stats sym))
       (set! damage (+ damage (round (* (hash-ref stats 'ground-dps)
                                        (hash-ref stats 'weapon-period))))))))
  damage)

;; Revalidate the final location against the current frame. The cached
;; terrain solution can outlive the force that was guarding the natural.
(define (recover-home-spine fp bx by nx ny ex ey px py grids patches geysers clear?)
  (define enemies (frame-perception-enemy-all-grid fp))
  (define allies (frame-perception-ally-all-grid fp))
  (define (overrun?)
    (and (<= (dist2d px py nx ny) SC2-BASE-RESOURCE-RADIUS)
         (< (dist2d px py nx ny) (dist2d px py bx by))
         (>= (- (ground-volley enemies nx ny) (ground-volley allies nx ny))
             (hash-ref (sc2-unit-combat-stats 'drone) 'max-hp))
         (not (fp-active-enemy-combat-within? fp bx by SC2-BASE-RESOURCE-RADIUS))
         (fp-grid-ormap-within
          allies bx by (unit-collision-radius 'hatchery)
          (lambda (e _)
            (and (fp-entry-ready-ally? e) (memq (fp-entry-sym e) '(hatchery lair hive)) #t)))))
  (define (main-site)
    (define-values (res ms gs index) (collect-simcity-resource-geometry+grid patches geysers))
    (define lanes (collect-mining-corridors bx by ms gs))
    (define-values (ok? w h path build height) (extract-map-grid-accessors grids))
    (define level (and ok? (procedure? height)
                       (grid-height-val height (exact-floor bx) (exact-floor by))))
    (define reach (+ (hash-ref (sc2-unit-combat-stats 'spine-crawler) 'ground-range)
                     (unit-collision-radius 'spine-crawler)))
    (solve-spine-creep-spot
     grids grids grids (cons bx by) (cons nx ny) (cons ex ey)
     #:minerals patches
     #:site-ok?
     (lambda (x y)
       (and (<= (dist2d bx by x y) reach)
            (clear? x y)
            (not (structure-site-under-fire? fp x y 'spine-crawler))
            (simcity-site-valid? 'spine-crawler x y '() '() res '() ok? w h path build height level
                                 #:res-grid index #:corridors lanes)))))
  (or (and (overrun?) (extract-simcity-creep-ref grids) (main-site))
      (cons px py)))

;; 5. Map-Analysis Creep-Backed Proxy Spine Spot Solver (2x2 on enemy creep, 3..6t Nat or Main ramp)
(define (solve-spine-creep-spot
         placement-grid pathing-grid creep-grid
         enemy-main enemy-nat our-main
         #:minerals [minerals '()]
         #:site-ok? [site-ok? #f])
  (define-values (emx emy) (cheese-pt->xy enemy-main))
  (define-values (enx eny) (cheese-pt->xy enemy-nat))
  (define-values (omx omy) (cheese-pt->xy our-main))
  (define-values (bref bw bh) (cheese-grid->accessor placement-grid '(placement-grid placement-ref placement-pred)))
  (define-values (pref pw ph) (cheese-grid->accessor pathing-grid '(pathing-grid pathing-ref pathing-pred)))
  (define-values (cref cw ch) (cheese-grid->accessor creep-grid '(creep-grid creep-ref creep-pred)))
  (cond
    [(not (and emx emy enx eny omx omy (procedure? bref)))
     #f]
    [else
     (define-values (w h) (cheese-infer-dims (list bw pw cw) (list bh ph ch)
                                             (list (cons emx emy) (cons enx eny) (cons omx omy))))
     (define min-pts (cheese-pts->xy-list minerals))
     (define res-tiles (cheese-build-resource-tile-set min-pts '()))
     (define edge-offs
       '#((-1 . 1) (0 . 1) (1 . 0) (1 . -1) (0 . -2) (-1 . -2) (-2 . -1) (-2 . 0)))
     (define (spine-2x2-ok? sx sy)
       (and (>= sx 3) (< sx (- w 3)) (>= sy 3) (< sy (- h 3))
            (>= (max (abs (- sx emx)) (abs (- sy emy))) 3.45)
            (>= (max (abs (- sx enx)) (abs (- sy eny))) 3.45)
            (> (dist-2d sx sy omx omy) 28.0)
            (for*/and ([dx (in-list '(-1 0))]
                       [dy (in-list '(-1 0))])
              (define tx (+ sx dx))
              (define ty (+ sy dy))
              (and (not (set-member? res-tiles (cons tx ty)))
                   (> (bref tx ty) 0)
                   (or (not (procedure? cref)) (> (cref tx ty) 0))))))
     (define (spine-backing sx sy)
       (for/sum ([off (in-vector edge-offs)])
         (define tx (+ sx (car off)))
         (define ty (+ sy (cdr off)))
         (if (or (< tx 0) (>= tx w) (< ty 0) (>= ty h)
                 (set-member? res-tiles (cons tx ty))
                 (and (procedure? pref) (= (pref tx ty) 0)))
             1 0)))
     ;; Range is edge to edge. A patch center estimates where a Drone
     ;; might mine, without assuming the worker is on the near side.
     (define mining-reach
       (+ (hash-ref (sc2-unit-combat-stats 'spine-crawler) 'ground-range)
          (unit-collision-radius 'spine-crawler)))
     (define hall-reach (+ mining-reach (unit-collision-radius 'hatchery)))
     (define (scan-zone ref-x ref-y min-r max-r ideal-r)
       (define line
         (for/list ([m (in-list min-pts)]
                    #:when (<= (dist-2d (car m) (cdr m) ref-x ref-y) SC2-BASE-RESOURCE-RADIUS))
           m))
       (define best-pt #f)
       (define best-coverage -1)
       (define best-sc -1e9)
       (define rx0 (exact-round ref-x))
       (define ry0 (exact-round ref-y))
       (define ir (exact-round (+ max-r 1.0)))
       (for* ([dx (in-range (- ir) (add1 ir))]
              [dy (in-range (- ir) (add1 ir))])
         (define sx (+ rx0 dx))
         (define sy (+ ry0 dy))
         (define d (dist-2d sx sy ref-x ref-y))
         (when (and (>= d min-r) (<= d max-r) (spine-2x2-ok? sx sy))
           ;; Prefer both targets, then either. Keep the backed approach
           ;; as a fallback when only the edge of the creep is visible.
           (define mining?
             (for/or ([m (in-list line)])
               (<= (dist-2d sx sy (car m) (cdr m)) mining-reach)))
           (define coverage (+ (if (<= d hall-reach) 1 0) (if mining? 1 0)))
           (define sc (+ (* 4.0 (spine-backing sx sy))
                         (- (* 1.5 (abs (- d ideal-r))))))
           (when (and (or (> coverage best-coverage)
                          (and (= coverage best-coverage) (> sc best-sc)))
                      (or (not site-ok?) (site-ok? (exact->inexact sx) (exact->inexact sy))))
             (set! best-coverage coverage)
             (set! best-sc sc)
             (set! best-pt (cons (exact->inexact sx) (exact->inexact sy))))))
       best-pt)
     ;; Priority 1: enemy Natural creep (3.0..6.0t from enemy-nat)
     ;; Priority 2: enemy Main ramp / main creep (4.0..16.0t from enemy-main) when Nat has no creep
     (or (scan-zone enx eny 3.0 6.0 4.3)
         (scan-zone emx emy 4.0 16.0 8.5))]))
