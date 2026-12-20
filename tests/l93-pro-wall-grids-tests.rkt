#lang racket/base

;; =============================================================================
;; Loop 93 Track 2: Pro Wall Grids Across Matchups & Spawn Orientations
;;   1. Terran East-Facing vs. West-Facing Main-Ramp Add-on Safety
;;   2. Terran TvZ Natural Choke Wall (`solve-terran-natural-wall`)
;;   3. Protoss Deep Rear Pylon (>= 2.0 / fallback >= 1.4), Tucked 1-Tile Door,
;;      `'shield-battery`, & `'backup-pylon`
;;   4. Zerg Natural Wall (`solve-zerg-natural-wall`) + Tucked Rear `'spine-anchor`
;;   5. Real 14-Spawn Competition Map Pool Audit (when maps exist locally)
;; =============================================================================

(require racket/file
         racket/list
         racket/match
         racket/math
         racket/port
         racket/set
         racket/system
         json
         "../lib/sc2-game-constants.rkt"
         (except-in "../lib/sc2-geometry.rkt" aabb-overlaps?)
         "../lib/sc2-placement.rkt")

(define pass-count 0)
(define fail-count 0)

(define (dist2d x1 y1 x2 y2)
  (sqrt (+ (sqr (- x1 x2)) (sqr (- y1 y2)))))

(define (check-true name expr [detail ""])
  (if expr
      (set! pass-count (add1 pass-count))
      (begin
        (set! fail-count (add1 fail-count))
        (printf "FAIL [~a]: expected truthy, got ~s ~a\n" name expr detail))))

(define (check-equal name actual expected)
  (if (equal? actual expected)
      (set! pass-count (add1 pass-count))
      (begin
        (set! fail-count (add1 fail-count))
        (printf "FAIL [~a]:\n  actual:   ~s\n  expected: ~s\n" name actual expected))))

(define (make-bytes-grids w h pbs bbs hbs)
  (hash 'width w
        'height h
        'pathing-ref (lambda (x y)
                       (if (and (>= x 0) (< x w) (>= y 0) (< y h))
                           (bytes-ref pbs (+ (* y w) x))
                           0))
        'placement-ref (lambda (x y)
                         (if (and (>= x 0) (< x w) (>= y 0) (< y h))
                             (bytes-ref bbs (+ (* y w) x))
                             0))
        'height-ref (lambda (x y)
                      (if (and (>= x 0) (< x w) (>= y 0) (< y h))
                          (exact->inexact (bytes-ref hbs (+ (* y w) x)))
                          0.0))))

(define (grid-4conn-reachable? mg sx sy dx dy blocked-rects)
  (define w (hash-ref mg 'width))
  (define h (hash-ref mg 'height))
  (define pref (hash-ref mg 'pathing-ref))
  (define (blk? ix iy)
    (ormap (lambda (r)
             (match-define (list cx cy hw hh) r)
             (and (>= ix (exact-round (- cx hw))) (< ix (exact-round (+ cx hw)))
                  (>= iy (exact-round (- cy hh))) (< iy (exact-round (+ cy hh)))))
           blocked-rects))
  (define (ok? ix iy)
    (and (>= ix 0) (< ix w) (>= iy 0) (< iy h)
         (> (pref ix iy) 0)
         (not (blk? ix iy))))
  (define s0 (cons (exact-floor sx) (exact-floor sy)))
  (define t0 (cons (exact-floor dx) (exact-floor dy)))
  (define (snap p)
    (if (ok? (car p) (cdr p))
        p
        (for*/first ([r (in-range 1 6)]
                     [dy-i (in-range (- r) (add1 r))]
                     [dx-i (in-range (- r) (add1 r))]
                     #:do [(define np (cons (+ (car p) dx-i) (+ (cdr p) dy-i)))]
                     #:when (ok? (car np) (cdr np)))
          np)))
  (define s (snap s0))
  (define t (snap t0))
  (and s t
       (let ([vis (make-bytes (* w h) 0)]
             [q (make-vector (* w h) 0)])
         (define s-idx (+ (* (cdr s) w) (car s)))
         (define t-idx (+ (* (cdr t) w) (car t)))
         (bytes-set! vis s-idx 1)
         (vector-set! q 0 s-idx)
         (let loop ([hd 0] [tl 1])
           (cond
             [(>= hd tl) #f]
             [(= (vector-ref q hd) t-idx) #t]
             [else
              (define cur (vector-ref q hd))
              (define cx (remainder cur w))
              (define cy (quotient cur w))
              (define tl1 tl)
              (for ([d (in-list '((1 . 0) (-1 . 0) (0 . 1) (0 . -1)))])
                (define nx (+ cx (car d)))
                (define ny (+ cy (cdr d)))
                (when (ok? nx ny)
                  (define ni (+ (* ny w) nx))
                  (when (= (bytes-ref vis ni) 0)
                    (bytes-set! vis ni 1)
                    (vector-set! q tl1 ni)
                    (set! tl1 (add1 tl1)))))
              (loop (add1 hd) tl1)])))))

(define (footprint-buildable-on-grid? mg cx cy hw hh target-h)
  (define w (hash-ref mg 'width))
  (define h (hash-ref mg 'height))
  (define bref (hash-ref mg 'placement-ref))
  (define href (hash-ref mg 'height-ref))
  (define x0 (exact-round (- cx hw)))
  (define x1 (exact-round (+ cx hw)))
  (define y0 (exact-round (- cy hh)))
  (define y1 (exact-round (+ cy hh)))
  (for*/and ([ix (in-range x0 x1)]
             [iy (in-range y0 y1)])
    (and (>= ix 0) (< ix w) (>= iy 0) (< iy h)
         (> (bref ix iy) 0)
         (<= (abs (- (href ix iy) target-h)) 2.0))))

;; =============================================================================
;; 1. Terran 45-Degree Diagonal & Cardinal Ramp Add-on Safety (All 4 Quadrants)
;; =============================================================================
(printf "[1/5] Testing Terran east-facing vs west-facing 45-deg ramp add-on safety...\n")

;; Build a 120x120 map with a 45-degree diagonal 2-tile main ramp facing `(sx, sy)`
;; where `sx in {-1, +1}`, `sy in {-1, +1}` (e.g. `sx=+1, sy=-1` = SE-facing ramp from NW main).
(define (make-diag-ramp-map sx sy)
  (define w 120)
  (define h 120)
  (define pbs (make-bytes (* w h) 0))
  (define bbs (make-bytes (* w h) 0))
  (define hbs (make-bytes (* w h) 96))
  (define (setc! x y p b hv)
    (when (and (>= x 0) (< x w) (>= y 0) (< y h))
      (define i (+ (* y w) x))
      (bytes-set! pbs i p)
      (bytes-set! bbs i b)
      (bytes-set! hbs i hv)))
  ;; Ramp center at (60, 60); outward normal u = (sx*(x-60) + sy*(y-60)), tangent v = (-sy*(x-60) + sx*(y-60)).
  (for* ([y (in-range 12 108)] [x (in-range 12 108)])
    (define u (+ (* sx (- x 60)) (* sy (- y 60))))
    (define v (+ (* (- sy) (- x 60)) (* sx (- y 60))))
    (cond
      ;; High-ground main plateau (u <= -4, |v| <= 24)
      [(and (<= u -4) (>= u -36) (<= (abs v) 24))
       (setc! x y 1 1 112)]
      ;; 45-degree 2-tile diagonal ramp (u in [-3..2], |v| <= 2)
      [(and (> u -4) (<= u 2) (<= (abs v) 2))
       (define hval (inexact->exact (round (- 112 (* 2.5 (+ u 4))))))
       (setc! x y 1 0 hval)]
      ;; Low-ground natural & outer map (u >= 3)
      [(and (>= u 3) (<= u 44) (<= (abs v) 34))
       (setc! x y 1 1 96)]))
  (define bx (+ 60.5 (* (- sx) 14.0)))
  (define by (+ 60.5 (* (- sy) 14.0)))
  (define nx (+ 60.5 (* sx 18.0)))
  (define ny (+ 60.5 (* sy 18.0)))
  (values (make-bytes-grids w h pbs bbs hbs) bx by nx ny))

;; A wide natural leaves the main exposed. Place the wall in build order,
;; including the switch to main-base production under rush pressure.
(for ([sx '(1 -1)] [sy '(-1 1)])
  (define-values (mg bx by nx ny) (make-diag-ramp-map sx sy))
  (define ex (+ 60.5 (* sx 21)))
  (define ey (+ 60.5 (* sy 21)))
  (define wall (solve-protoss-matchup-wall bx by nx ny 'Zerg
                                           #:map-grids mg #:enemy-x ex #:enemy-y ey))
  (define (structure type pt [progress 1.0])
    (hash 'type type 'x (car pt) 'y (cdr pt) 'build-progress progress))
  (define home (list (structure 'nexus (cons bx by))))
  (define (place type dir buildings)
    (define-values (x y)
      (solve-pro-simcity-layout-placement
       type 'Protoss bx by nx ny #:ally-bldgs buildings #:map-grids mg
       #:enemy-x ex #:enemy-y ey #:enemy-race 'Zerg #:placement-dir dir))
    (cons x y))
  (check-equal "pvz-ramp-selected" (hash-ref wall 'locus) 'main-ramp)
  (check-true "pvz-ramp-sealed" (hash-ref wall 'sealed? #f))
  (define pylon (place 'pylon 'natural-wall home))
  (check-equal "pvz-ramp-power" pylon (hash-ref wall 'pylon))
  (define powered (cons (structure 'pylon pylon) home))
  (define first (place 'gateway 'natural-wall powered))
  (check-equal "pvz-ramp-gate" first (hash-ref wall 'slot-1))
  (define start (cons (structure 'gateway first) powered))
  (define second (place 'gateway 'main start))
  (check-equal "pvz-ramp-rush-gate" second (hash-ref wall 'slot-2))
  (define gates (cons (structure 'gateway second 0.1) start))
  (define backup (place 'pylon 'main gates))
  (check-equal "pvz-ramp-backup" backup (hash-ref wall 'backup-pylon))
  (define battery (place 'shield-battery 'natural-wall (cons (structure 'pylon backup) gates)))
  (check-equal "pvz-ramp-battery" battery (hash-ref wall 'shield-battery))
  (define rects
    (for/list ([pt (list first second pylon backup battery)] [r '(1.5 1.5 1 1 1)])
      (list (car pt) (cdr pt) r r)))
  (check-true "pvz-ramp-friendly-exit" (grid-4conn-reachable? mg bx by nx ny rects))
  (define door (hash-ref wall 'door))
  (check-true "pvz-ramp-guard-closes-exit"
              (not (grid-4conn-reachable? mg bx by nx ny
                                          (cons (list (car door) (cdr door) 0.5 0.5) rects))))
  (check-true "pvz-ramp-safe-recovery"
              (not (equal? second (place 'gateway 'in-main-safe start)))))

(for ([cfg (in-list (list (list "SE-facing-NW-spawn"  1 -1 #t)
                          (list "NE-facing-SW-spawn"  1  1 #t)
                          (list "NW-facing-SE-spawn" -1  1 #f)
                          (list "SW-facing-NE-spawn" -1 -1 #f)))])
  (match-define (list label sx sy expect-east?) cfg)
  (define-values (mg bx by nx ny) (make-diag-ramp-map sx sy))
  (define tw (solve-terran-ramp-wall bx by nx ny #:map-grids mg))
  (define bare-rects
    (list (list (car (hash-ref tw 'depot-1)) (cdr (hash-ref tw 'depot-1)) 1.0 1.0)
          (list (car (hash-ref tw 'depot-2)) (cdr (hash-ref tw 'depot-2)) 1.0 1.0)
          (list (car (hash-ref tw 'barracks)) (cdr (hash-ref tw 'barracks)) 1.5 1.5)))
  (check-true (format "terran-diag-~a-grid-solved" label) (hash-ref tw 'grid-solved? #f))
  (check-equal (format "terran-diag-~a-east-flag" label) (hash-ref tw 'east-facing-ramp? #f) expect-east?)
  (check-true (format "terran-diag-~a-no-seals-with-addon" label)
              (not (hash-ref tw 'seals-with-addon? #f))
              (format "tw=~s" tw))
  (check-true (format "terran-diag-~a-bare-3piece-seals-bfs" label)
              (not (grid-4conn-reachable? mg bx by nx ny bare-rects)))
  (check-true (format "terran-diag-~a-no-exposed-front-addon" label)
              (or (not (hash-ref tw 'addon-clear? #f))
                  (not (hash-ref tw 'addon-exposed-front? #f)))
              (format "ac=~a exp=~a rax=~a addon=~a"
                      (hash-ref tw 'addon-clear? #f)
                      (hash-ref tw 'addon-exposed-front? #f)
                      (hash-ref tw 'barracks #f)
                      (hash-ref tw 'barracks-addon #f)))
  (when (not expect-east?)
    (check-true (format "terran-diag-~a-west-addon-clear-and-safe-inside" label)
                (and (hash-ref tw 'addon-clear? #f)
                     (hash-ref tw 'addon-safe-inside? #f)))))

;; Replay the opening through placement, including the lowered first Depot.
;; This ramp needs the second Depot to overlap the optional future pad.
(let ()
  (define-values (mg bx by _nx _ny) (make-diag-ramp-map 1 -1))
  (define nx 70.5)
  (define ny 50.5)
  (define wall (solve-terran-ramp-wall bx by nx ny #:map-grids mg))
  (define (node id type pt)
    (hash 'id id 'type type 'x (car pt) 'y (cdr pt) 'build-progress 1.0))
  (define (place sym buildings [reserved '()] [dir 'auto])
    (define-values (x y)
      (solve-pro-simcity-layout-placement
       sym 'Terran bx by nx ny #:enemy-x 115.5 #:enemy-y 5.5 #:enemy-race 'Zerg
       #:map-grids mg #:ally-bldgs buildings #:reserved-sites reserved #:placement-dir dir))
    (cons x y))
  (define home (list (node 1 'command-center (cons bx by))))
  (define first (place 'supply-depot home))
  (define start (cons (node 2 'supply-depot-lowered first) home))
  (define rax (place 'barracks start))
  (define bare (node 3 'barracks rax))
  (define pad (hash-ref wall 'barracks-addon))
  (define seal (hash-ref wall 'depot-2))
  (define (finish b [extras '()] [reservations '()])
    (place 'supply-depot (cons b (append extras start)) reservations))
  (check-equal "ramp-first-depot" first (hash-ref wall 'depot-1))
  (check-equal "ramp-first-barracks" rax (hash-ref wall 'barracks))
  (check-true "ramp-no-add-on-space" (not (hash-ref wall 'addon-clear?)))
  (check-equal "ramp-reserve-three-buildings-only"
               (length (make-wall-reserved-aabbs 'Terran #:terran-ramp-wall wall)) 3)
  (check-equal "ramp-depot-finishes-seal" (finish bare) seal)
  (check-equal "ramp-marine-training-permits-seal" (finish (hash-set bare 'order-ability-id 560)) seal)
  ;; If the wall is full, a supply request alone cannot commit an SCV
  ;; to a future base. An explicit natural wall still takes precedence.
  (define full (list* (node 4 'supply-depot seal) bare start))
  (define (in-main? p) (<= (dist2d bx by (car p) (cdr p)) 22.0))
  (check-true "full ramp keeps next Depot at home" (in-main? (place 'supply-depot full)))
  (check-true "blocked ramp keeps next Depot at home"
              (in-main? (finish (hash-set bare 'order-ability-id 422))))
  (define nat (node 5 'command-center (cons nx ny)))
  (check-true "flying Command Center cannot anchor the natural"
              (in-main? (place 'supply-depot (cons (hash-set nat 'flying? #t) full))))
  (check-true "explicit natural wall still available"
              (not (in-main? (place 'supply-depot full '() 'natural-wall))))
  (check-true "building the natural allows a wall there"
              (not (in-main? (place 'supply-depot (cons (hash-set nat 'build-progress 0.25) full)))))
  (check-true "ramp-reactor-order-protected"
              (not (equal? (finish (hash-set bare 'order-ability-id 422)) seal)))
  (check-true "ramp-queued-techlab-protected"
              (not (equal? (finish (hash-set bare 'orders (list (hash 'ability-id 3682)))) seal)))
  (check-true "ramp-attached-add-on-protected"
              (not (equal? (finish (hash-set bare 'add-on-tag 9)) seal)))
  (check-true "ramp-orphan-reactor-protected"
              (not (equal? (finish bare (list (node 9 'reactor pad))) seal)))
  (check-true "ramp-pending-build-protected"
              (not (equal? (finish bare '() (list (node 10 'supply-depot seal))) seal)))
  (check-true "ramp-explicit-pad-protected"
              (not (equal? (finish bare '() (list (terran-addon-pad-aabb (car rax) (cdr rax) 3 900))) seal))))

;; =============================================================================
;; 2. Terran TvZ Natural Choke Wall (`solve-terran-natural-wall`)
;; =============================================================================
(printf "[2/5] Testing solve-terran-natural-wall across orientations, widths & analytical fallback...\n")

;; Build a 140x140 elevated map with natural choke oriented in direction `(ox, oy)` in
;; `{(1,0), (-1,0), (0,1), (0,-1)}` and configurable `choke-width` and `nat-to-choke` offset.
(define (make-oriented-nat-map ox oy #:choke-width [cw 7] #:shelf-dist [shelf-d 10]
                               #:rear-shelf-limit [rear-limit #f]
                               #:nexus-near-mouth? [nex-near? #f])
  (define w 140)
  (define h 140)
  (define pbs (make-bytes (* w h) 0))
  (define bbs (make-bytes (* w h) 0))
  (define hbs (make-bytes (* w h) 96))
  (define (setc! x y p b hv)
    (when (and (>= x 0) (< x w) (>= y 0) (< y h))
      (define i (+ (* y w) x))
      (bytes-set! pbs i p)
      (bytes-set! bbs i b)
      (bytes-set! hbs i hv)))
  ;; Map local coordinates (u along exit (ox, oy), v perpendicular (-oy, ox)) centered at natural (70, 70):
  ;; - Main plateau: u in [-34..-15], v in [-14..14], h=112
  ;; - Main ramp:    u in [-14..-11], v in [-1..0], sloped
  ;; - Natural:      u in [-10..shelf-d-1], v in [-14..14], h=96
  ;; - Choke wall:   u in [shelf-d..shelf-d+2], open for v in [v0..v1)
  ;; - Outer map:    u in [shelf-d+3..52], v in [-44..44], h=96
  (define nx (if nex-near? (+ 70.5 (* ox (- shelf-d 3.0)) (* (- oy) -3.0)) 70.5))
  (define ny (if nex-near? (+ 70.5 (* oy (- shelf-d 3.0)) (* ox -3.0)) 70.5))
  (define v0 (- (quotient cw 2)))
  (define v1 (+ v0 cw))
  (for* ([y (in-range 5 135)] [x (in-range 5 135)])
    (define dx (- x 70))
    (define dy (- y 70))
    (define u (+ (* ox dx) (* oy dy)))
    (define v (+ (* (- oy) dx) (* ox dy)))
    (cond
      [(and (>= u -34) (<= u -15) (<= (abs v) 14))
       (setc! x y 1 1 112)]
      [(and (>= u -14) (<= u -11) (>= v -1) (<= v 0))
       (setc! x y 1 0 (inexact->exact (round (- 112 (* 3.2 (+ u 15))))))]
      [(and (>= u -10) (< u shelf-d) (<= (abs v) 14))
       ;; Optional rear-shelf unbuildable cutout (still walkable, unbuildable beyond `rear-limit` behind choke)
       (define buildable?
         (or (not rear-limit)
             (>= u (- shelf-d rear-limit))
             (<= (abs (+ (* ox (- x (exact-floor nx))) (* oy (- y (exact-floor ny))))) 4)))
       (setc! x y 1 (if buildable? 1 0) 96)]
      [(and (>= u shelf-d) (< u (+ shelf-d 3)) (>= v v0) (< v v1))
       (setc! x y 1 1 96)]
      [(and (>= u (+ shelf-d 3)) (<= u 52) (<= (abs v) 44))
       (setc! x y 1 1 96)]))
  (define bx (+ 70.5 (* ox -24.0)))
  (define by (+ 70.5 (* oy -24.0)))
  (define ex (+ 70.5 (* ox 42.0)))
  (define ey (+ 70.5 (* oy 42.0)))
  (values (make-bytes-grids w h pbs bbs hbs) bx by nx ny ex ey))

(for ([cfg (in-list (list (list "East-cw6"   1  0  6 #f)
                          (list "East-cw7"   1  0  7 #f)
                          (list "East-cw8"   1  0  8 #t)
                          (list "West-cw7"  -1  0  7 #f)
                          (list "North-cw7"  0  1  7 #f)
                          (list "South-cw10" 0 -1 10 #t)))])
  (match-define (list label ox oy cw wide-ok?) cfg)
  (define-values (mg bx by nx ny ex ey) (make-oriented-nat-map ox oy #:choke-width cw))
  (define t0 (current-inexact-milliseconds))
  (define tnw (solve-terran-natural-wall bx by nx ny #:map-grids mg #:enemy-x ex #:enemy-y ey))
  (define dt (- (current-inexact-milliseconds) t0))
  (define bk (hash-ref tnw 'bunker #f))
  (define d1 (hash-ref tnw 'depot-1 #f))
  (define d2 (hash-ref tnw 'depot-2 #f))
  (define rax (hash-ref tnw 'barracks #f))
  (define lowered-rects
    (append (list (list nx ny 2.5 2.5)
                  (list (car bk) (cdr bk) 1.5 1.5))
            (if rax (list (list (car rax) (cdr rax) 1.5 1.5)) '())))
  (define raised-rects
    (list* (list (car d1) (cdr d1) 1.0 1.0)
           (list (car d2) (cdr d2) 1.0 1.0)
           lowered-rects))
  (check-equal (format "terran-nat-~a-locus" label) (hash-ref tnw 'locus #f) 'natural-choke)
  (check-true  (format "terran-nat-~a-grid-solved" label) (hash-ref tnw 'grid-solved? #f))
  (check-true  (format "terran-nat-~a-sealed-flag" label) (hash-ref tnw 'sealed? #f))
  (check-true  (format "terran-nat-~a-lowered-passable-flag" label) (hash-ref tnw 'lowered-passable? #f))
  (check-true  (format "terran-nat-~a-raised-seals-4conn-bfs" label)
               (not (grid-4conn-reachable? mg bx by ex ey raised-rects)))
  (check-true  (format "terran-nat-~a-lowered-opens-4conn-bfs" label)
               (grid-4conn-reachable? mg bx by ex ey lowered-rects))
  (check-true  (format "terran-nat-~a-all-buildable-and-disjoint" label)
               (and (footprint-buildable-on-grid? mg (car bk) (cdr bk) 1.5 1.5 96.0)
                    (footprint-buildable-on-grid? mg (car d1) (cdr d1) 1.0 1.0 96.0)
                    (footprint-buildable-on-grid? mg (car d2) (cdr d2) 1.0 1.0 96.0)
                    (or (not rax) (footprint-buildable-on-grid? mg (car rax) (cdr rax) 1.5 1.5 96.0))
                    (footprints-disjoint? (car bk) (cdr bk) 1.5 1.5 (car d1) (cdr d1) 1.0 1.0)
                    (footprints-disjoint? (car bk) (cdr bk) 1.5 1.5 (car d2) (cdr d2) 1.0 1.0)
                    (footprints-disjoint? (car d1) (cdr d1) 1.0 1.0 (car d2) (cdr d2) 1.0 1.0)))
  (when (not wide-ok?)
    (check-equal (format "terran-nat-~a-3piece-no-extra-rax" label) rax #f))
  (check-true  (format "terran-nat-~a-under-150ms" label) (< dt 150.0) (format "dt=~a" dt)))

;; Terran natural wall analytical fallback (no map-grids)
(define tnw-ana (solve-terran-natural-wall 22.5 60.5 48.5 60.5 #:enemy-x 130.5 #:enemy-y 60.5))
(check-true "terran-nat-analytical-fields-and-disjoint"
            (let ([bk (hash-ref tnw-ana 'bunker #f)]
                  [d1 (hash-ref tnw-ana 'depot-1 #f)]
                  [d2 (hash-ref tnw-ana 'depot-2 #f)])
              (and (eq? (hash-ref tnw-ana 'locus #f) 'natural-choke)
                   (not (hash-ref tnw-ana 'grid-solved? #t))
                   (pair? bk) (pair? d1) (pair? d2)
                   (footprints-disjoint? (car bk) (cdr bk) 1.5 1.5 (car d1) (cdr d1) 1.0 1.0)
                   (footprints-disjoint? (car bk) (cdr bk) 1.5 1.5 (car d2) (cdr d2) 1.0 1.0)
                   (footprints-disjoint? (car d1) (cdr d1) 1.0 1.0 (car d2) (cdr d2) 1.0 1.0))))

;; =============================================================================
;; 3. Protoss Deep Rear Pylon, Tucked 1-Tile Door, Shield Battery & Backup Pylon
;; =============================================================================
(printf "[3/5] Testing Protoss deep Pylon (>=2.0 / >=1.4), tucked door, shield-battery & backup-pylon...\n")

(for ([cfg (in-list (list (list "East-cw7"  1  0 7)
                          (list "West-cw7" -1  0 7)
                          (list "North-cw7" 0  1 7)))])
  (match-define (list label ox oy cw) cfg)
  (define-values (mg bx by nx ny ex ey) (make-oriented-nat-map ox oy #:choke-width cw))
  (define pw (solve-protoss-matchup-wall bx by nx ny 'Zerg #:map-grids mg #:enemy-x ex #:enemy-y ey))
  (define pyl (hash-ref pw 'pylon #f))
  (define sb  (hash-ref pw 'shield-battery #f))
  (define bp  (hash-ref pw 'backup-pylon #f))
  (define s1  (hash-ref pw 'slot-1 #f))
  (define s2  (hash-ref pw 'slot-2 #f))
  (define s3  (hash-ref pw 'slot-3 #f))
  (define slots (filter values (list s1 s2 s3)))
  (define wcx (/ (for/sum ([s (in-list slots)]) (car s)) (length slots)))
  (define wcy (/ (for/sum ([s (in-list slots)]) (cdr s)) (length slots)))
  (define pyl-rear (- (+ (* (- (car pyl) wcx) ox) (* (- (cdr pyl) wcy) oy))))
  (define door-x (hash-ref pw 'door-x))
  (define door-y (hash-ref pw 'door-y))
  (define d-ix (exact-floor door-x))
  (define d-iy (exact-floor door-y))
  (define pref (hash-ref mg 'pathing-ref))
  (define door-cliff-tucked?
    (or (= (pref (add1 d-ix) d-iy) 0) (= (pref (sub1 d-ix) d-iy) 0)
        (= (pref d-ix (add1 d-iy)) 0) (= (pref d-ix (sub1 d-iy)) 0)))
  (define sb-d-door (and sb (dist2d (car sb) (cdr sb) door-x door-y)))
  (define sb-d-pyl  (and sb (dist2d (car sb) (cdr sb) (car pyl) (cdr pyl))))
  (define rects-base
    (append (list (list nx ny 2.5 2.5)
                  (list (car pyl) (cdr pyl) 1.0 1.0))
            (map (lambda (s) (list (car s) (cdr s) 1.5 1.5)) slots)))
  (check-true (format "protoss-~a-valid-and-sealed" label)
              (and (hash-ref pw 'sealed? #f)
                   (protoss-wall-valid-on-grids? pw bx by nx ny mg)))
  (check-true (format "protoss-~a-deep-rear-pylon-ge-2.0" label)
              (>= pyl-rear 2.0)
              (format "pyl-rear=~a pyl=~a wcenter=(~a,~a)" pyl-rear pyl wcx wcy))
  (check-true (format "protoss-~a-door-tucked-at-cliff" label)
              door-cliff-tucked?
              (format "door=(~a,~a)" door-x door-y))
  (check-true (format "protoss-~a-shield-battery-behind-door-and-powered" label)
              (and (pair? sb)
                   (>= sb-d-door 2.0) (<= sb-d-door 3.2)
                   (<= sb-d-pyl 6.5)
                   (footprint-buildable-on-grid? mg (car sb) (cdr sb) 1.0 1.0 96.0)
                   (grid-4conn-reachable? mg bx by door-x door-y
                                          (cons (list (car sb) (cdr sb) 1.0 1.0) rects-base)))
              (format "sb=~a d_door=~a d_pyl=~a" sb sb-d-door sb-d-pyl))
  (check-true (format "protoss-~a-backup-pylon-powers-all-slots" label)
              (and (pair? bp)
                   (footprint-buildable-on-grid? mg (car bp) (cdr bp) 1.0 1.0 96.0)
                   (footprints-disjoint? (car bp) (cdr bp) 1.0 1.0 (car pyl) (cdr pyl) 1.0 1.0)
                   (andmap (lambda (s) (<= (dist2d (car bp) (cdr bp) (car s) (cdr s)) 6.5)) slots)
                   (grid-4conn-reachable? mg bx by door-x door-y
                                          (cons (list (car bp) (cdr bp) 1.0 1.0) rects-base)))
              (format "bp=~a pyl=~a" bp pyl)))

;; Nexus-tucked door test: Natural Nexus 5x5 sits adjacent to the choke so a 1-tile door
;; tucked directly against the Natural Nexus edge is chosen over an exposed mid-wall gap!
(let ()
  (define-values (mg bx by nx ny ex ey)
    (make-oriented-nat-map 1 0 #:choke-width 10 #:shelf-dist 8 #:nexus-near-mouth? #t))
  (define pw-nex (solve-protoss-matchup-wall bx by nx ny 'Zerg
                                             #:map-grids mg #:enemy-x ex #:enemy-y ey
                                             #:force-natural-choke? #t))
  (define door-x (hash-ref pw-nex 'door-x))
  (define door-y (hash-ref pw-nex 'door-y))
  (define d-ix (exact-floor door-x))
  (define d-iy (exact-floor door-y))
  (define pref (hash-ref mg 'pathing-ref))
  (define tucked-nex? (<= (footprints-touch-gap door-x door-y 0.5 0.5 nx ny 2.5 2.5) 0.05))
  (define tucked-cliff?
    (or (= (pref (add1 d-ix) d-iy) 0) (= (pref (sub1 d-ix) d-iy) 0)
        (= (pref d-ix (add1 d-iy)) 0) (= (pref d-ix (sub1 d-iy)) 0)))
  (check-true "protoss-nexus-mouth-sealed-and-tucked"
              (and (hash-ref pw-nex 'sealed? #f)
                   (or tucked-nex? tucked-cliff?)
                   (pair? (hash-ref pw-nex 'shield-battery #f))
                   (pair? (hash-ref pw-nex 'backup-pylon #f)))
              (format "door=(~a,~a) nex=(~a,~a) tuck=(~a,~a) pw=~s"
                      door-x door-y nx ny tucked-nex? tucked-cliff? pw-nex)))

;; Cramped rear shelf (`rear-proj` fallback band `[1.4, 2.0)` works when `>= 2.0` is unbuildable)
(let ()
  ;; Choke wall at x=80..82, 2x 3x3 slots at x=80.5 -> Pylon at x=79.0 gives rear-proj = 1.5 in [1.4, 2.0)
  ;; while x <= 77 is unbuildable behind the choke (except around Nexus).
  (define-values (mg bx by nx ny ex ey)
    (make-oriented-nat-map 1 0 #:choke-width 7 #:shelf-dist 10 #:rear-shelf-limit 2))
  (define pw-fb (solve-protoss-matchup-wall bx by nx ny 'Zerg
                                            #:map-grids mg #:enemy-x ex #:enemy-y ey
                                            #:force-natural-choke? #t))
  (define pyl (hash-ref pw-fb 'pylon #f))
  (define s1 (hash-ref pw-fb 'slot-1 #f))
  (define s2 (hash-ref pw-fb 'slot-2 #f))
  (define wcx (* 0.5 (+ (car s1) (car s2))))
  (define rear-p (- wcx (car pyl)))
  (check-true "protoss-cramped-shelf-uses-1.4-fallback"
              (and (hash-ref pw-fb 'grid-solved? #f)
                   (hash-ref pw-fb 'sealed? #f)
                   (>= rear-p 1.4))
              (format "rear-p=~a pyl=~a s1=~a s2=~a" rear-p pyl s1 s2)))

;; Analytical Protoss walls also expose `'shield-battery` and `'backup-pylon`
(for ([loc (in-list '(natural-choke main-ramp))])
  (define ana (solve-protoss-matchup-wall-analytical 22.5 60.5 48.5 60.5 loc 130.5 60.5))
  (define pyl (hash-ref ana 'pylon #f))
  (define sb  (hash-ref ana 'shield-battery #f))
  (define bp  (hash-ref ana 'backup-pylon #f))
  (define s1  (hash-ref ana 'slot-1 #f))
  (define s2  (hash-ref ana 'slot-2 #f))
  (check-true (format "protoss-analytical-~a-has-sb-and-bp" loc)
              (and (pair? sb) (pair? bp)
                   (footprints-disjoint? (car sb) (cdr sb) 1.0 1.0 (car pyl) (cdr pyl) 1.0 1.0)
                   (footprints-disjoint? (car bp) (cdr bp) 1.0 1.0 (car pyl) (cdr pyl) 1.0 1.0)
                   (footprints-disjoint? (car bp) (cdr bp) 1.0 1.0 (car sb) (cdr sb) 1.0 1.0)
                   (<= (dist2d (car sb) (cdr sb) (car pyl) (cdr pyl)) 6.5)
                   (<= (dist2d (car bp) (cdr bp) (car s1) (cdr s1)) 6.5)
                   (<= (dist2d (car bp) (cdr bp) (car s2) (cdr s2)) 6.5))))

;; =============================================================================
;; 4. Zerg Natural Wall (`solve-zerg-natural-wall`) + Tucked Rear `'spine-anchor`
;; =============================================================================
(printf "[4/5] Testing solve-zerg-natural-wall + tucked rear spine-anchor across orientations...\n")

(for ([cfg (in-list (list (list "East-cw7"  1  0 7)
                          (list "West-cw7" -1  0 7)
                          (list "North-cw8" 0  1 8)))])
  (match-define (list label ox oy cw) cfg)
  (define-values (mg bx by nx ny ex ey) (make-oriented-nat-map ox oy #:choke-width cw))
  (define znw (solve-zerg-natural-wall bx by nx ny #:map-grids mg #:enemy-x ex #:enemy-y ey))
  (define sp (hash-ref znw 'spine-anchor #f))
  (define s1 (hash-ref znw 'roach-warren #f))
  (define s2 (hash-ref znw 'evolution-chamber #f))
  (define s3 (hash-ref znw 'slot-3 #f))
  (define door-x (hash-ref znw 'door-x))
  (define door-y (hash-ref znw 'door-y))
  (define z-rects
    (append (list (list nx ny 2.5 2.5)
                  (list (car s1) (cdr s1) 1.5 1.5)
                  (list (car s2) (cdr s2) 1.5 1.5))
            (if s3 (list (list (car s3) (cdr s3) 1.5 1.5)) '())))
  (define sp-rear (and sp (- (+ (* (- (car sp) door-x) ox) (* (- (cdr sp) door-y) oy)))))
  (define sp-d-door (and sp (dist2d (car sp) (cdr sp) door-x door-y)))
  (check-true (format "zerg-nat-~a-sealed-open-and-plugged" label)
              (and (hash-ref znw 'grid-solved? #f)
                   (hash-ref znw 'sealed? #f)
                   (not (hash-ref znw 'pylon #f))
                   (grid-4conn-reachable? mg bx by ex ey z-rects)
                   (not (grid-4conn-reachable? mg bx by ex ey
                                               (cons (list door-x door-y 0.5 0.5) z-rects)))))
  (check-true (format "zerg-nat-~a-spine-anchor-tucked-behind-door" label)
              (and (pair? sp)
                   (>= sp-rear 1.4)
                   (<= sp-d-door 5.5)
                   (footprint-buildable-on-grid? mg (car sp) (cdr sp) 1.0 1.0 96.0)
                   (footprints-disjoint? (car sp) (cdr sp) 1.0 1.0 door-x door-y 0.5 0.5)
                   (grid-4conn-reachable? mg bx by door-x door-y
                                          (cons (list (car sp) (cdr sp) 1.0 1.0) z-rects)))
              (format "sp=~a rear=~a d_door=~a" sp sp-rear sp-d-door)))

(define znw-ana (solve-zerg-natural-wall 22.5 60.5 48.5 60.5 #:enemy-x 130.5 #:enemy-y 60.5))
(check-true "zerg-nat-analytical-includes-spine-anchor"
            (and (pair? (hash-ref znw-ana 'spine-anchor #f))
                 (< (car (hash-ref znw-ana 'spine-anchor)) (hash-ref znw-ana 'door-x))))

;; =============================================================================
;; 5. W67-P1-4: Protoss Ramp-Choke Walling Fallback Resilience (PvP & PvZ)
;;    Strict 0-gap blocked by obstacle/wide mouth -> deterministic <=1.0t Zealot-door
;;    wall anchored at ramp/natural mouth with guaranteed >=1.0t unobstructed egress!
;; =============================================================================
(printf "[5/6] Testing W67-P1-4 Protoss PvP/PvZ <=1.0t Zealot-door fallback resilience & egress...\n")

(define (protoss-tight-1t-door-geometry? mg pw nx ny)
  (define s1 (hash-ref pw 'slot-1 #f))
  (define s2 (hash-ref pw 'slot-2 #f))
  (define dx (hash-ref pw 'door-x #f))
  (define dy (hash-ref pw 'door-y #f))
  (define pref (hash-ref mg 'pathing-ref))
  (define w (hash-ref mg 'width))
  (define h (hash-ref mg 'height))
  (and (pair? s1) (pair? s2) (real? dx) (real? dy)
       (let* ([s1-touch-door? (<= (footprints-touch-gap (car s1) (cdr s1) 1.5 1.5 dx dy 0.5 0.5) 0.05)]
              [s2-touch-door? (<= (footprints-touch-gap (car s2) (cdr s2) 1.5 1.5 dx dy 0.5 0.5) 0.05)]
              [s1-s2-gap (footprints-touch-gap (car s1) (cdr s1) 1.5 1.5 (car s2) (cdr s2) 1.5 1.5)]
              [d-ix (exact-floor dx)]
              [d-iy (exact-floor dy)]
              [cliff-adj?
               (or (< (sub1 d-ix) 0) (= (pref (sub1 d-ix) d-iy) 0)
                   (>= (add1 d-ix) w) (= (pref (add1 d-ix) d-iy) 0)
                   (< (sub1 d-iy) 0) (= (pref d-ix (sub1 d-iy)) 0)
                   (>= (add1 d-iy) h) (= (pref d-ix (add1 d-iy)) 0))]
              [nex-adj? (<= (footprints-touch-gap dx dy 0.5 0.5 nx ny 2.5 2.5) 0.05)]
              [sandwiched-1t? (and s1-touch-door? s2-touch-door? (<= s1-s2-gap 1.05))]
              [tucked-1t? (and (<= s1-s2-gap 0.05)
                               (or (and s1-touch-door? (or cliff-adj? nex-adj?))
                                   (and s2-touch-door? (or cliff-adj? nex-adj?))
                                   s1-touch-door? s2-touch-door?))])
         (or sandwiched-1t? tucked-1t?))))

;; 5a. PvP Main-Ramp obstacle fallback: 10-tile wide main-ramp lip with an unbuildable walkable
;;     side bypass strip so strict 2-slot/3-slot 0-gap seal fails, yet a deterministic <=1.0t
;;     Zealot-door choke wall right at the ramp crest with >=1.0t Probe/Stalker egress succeeds!
(let ()
  (define w 140)
  (define h 140)
  (define pbs (make-bytes (* w h) 0))
  (define bbs (make-bytes (* w h) 0))
  (define hbs (make-bytes (* w h) 96))
  (define (setc! x y p b hv)
    (when (and (>= x 0) (< x w) (>= y 0) (< y h))
      (define i (+ (* y w) x))
      (bytes-set! pbs i p) (bytes-set! bbs i b) (bytes-set! hbs i hv)))
  ;; Main plateau on WEST x in [12..46], y in [48..92], h=112
  (for* ([y (in-range 48 93)] [x (in-range 12 47)]) (setc! x y 1 1 112))
  ;; Wide 10-tile ramp mouth y in [65..74], x in [47..50], plus unbuildable walkable lip bypass at x=46, y in [60..64]
  (for* ([y (in-range 65 75)] [x (in-range 47 51)])
    (setc! x y 1 0 (inexact->exact (round (- 112 (* 3.2 (- x 46)))))))
  (for ([y (in-range 60 65)]) (setc! 46 y 1 0 112))
  ;; Low-ground natural & outer map EAST x in [51..132], y in [20..120], h=96
  (for* ([y (in-range 20 121)] [x (in-range 51 133)]) (setc! x y 1 1 96))
  (define mg (make-bytes-grids w h pbs bbs hbs))
  (define bx 26.5) (define by 70.5)
  (define nx 62.5) (define ny 70.5)
  (define ex 120.5) (define ey 70.5)
  (define pw (solve-protoss-matchup-wall bx by nx ny 'Protoss
                                         #:map-grids mg #:enemy-x ex #:enemy-y ey
                                         #:force-main-ramp? #t))
  (define pyl (hash-ref pw 'pylon #f))
  (define s1 (hash-ref pw 'slot-1 #f))
  (define s2 (hash-ref pw 'slot-2 #f))
  (define dx (hash-ref pw 'door-x #f))
  (define dy (hash-ref pw 'door-y #f))
  (define rects (list (list (car pyl) (cdr pyl) 1.0 1.0)
                      (list (car s1) (cdr s1) 1.5 1.5)
                      (list (car s2) (cdr s2) 1.5 1.5)))
  (check-equal "w67-pvp-fallback-locus-main-ramp" (hash-ref pw 'locus #f) 'main-ramp)
  (check-true  "w67-pvp-fallback-grid-solved-not-abandoned" (hash-ref pw 'grid-solved? #f)
               (format "pw=~s" pw))
  (check-true  "w67-pvp-fallback-valid-on-grids" (protoss-wall-valid-on-grids? pw bx by nx ny mg))
  (check-true  "w67-pvp-fallback-tight-1t-door-geometry"
               (protoss-tight-1t-door-geometry? mg pw nx ny)
               (format "pw=~s" pw))
  (check-true  "w67-pvp-fallback-anchored-at-ramp-mouth"
               (<= (dist2d dx dy 46.5 70.0) 8.5)
               (format "door=(~a,~a)" dx dy))
  (check-true  "w67-pvp-fallback-unobstructed-egress-base-to-door"
               (grid-4conn-reachable? mg bx by dx dy rects))
  (check-true  "w67-pvp-fallback-unobstructed-egress-door-to-nat"
               (grid-4conn-reachable? mg dx dy nx ny rects)))

;; 5b. PvZ Natural-Choke obstacle/wide-mouth fallback: 14-tile wide natural choke (strict 0-gap
;;     impossible with 2 or 3 slots!) with #:force-natural-choke? #t MUST still return a valid,
;;     deterministic <=1.0t Zealot-door choke wall at the natural mouth with >=1.0t unit egress!
(let ()
  (define-values (mg bx by nx ny ex ey)
    (make-oriented-nat-map 1 0 #:choke-width 14 #:shelf-dist 10))
  (define pw (solve-protoss-matchup-wall bx by nx ny 'Zerg
                                         #:map-grids mg #:enemy-x ex #:enemy-y ey
                                         #:force-natural-choke? #t))
  (define pyl (hash-ref pw 'pylon #f))
  (define s1 (hash-ref pw 'slot-1 #f))
  (define s2 (hash-ref pw 'slot-2 #f))
  (define dx (hash-ref pw 'door-x #f))
  (define dy (hash-ref pw 'door-y #f))
  (define rects (list (list nx ny 2.5 2.5)
                      (list (car pyl) (cdr pyl) 1.0 1.0)
                      (list (car s1) (cdr s1) 1.5 1.5)
                      (list (car s2) (cdr s2) 1.5 1.5)))
  (check-equal "w67-pvz-fallback-locus-natural-choke" (hash-ref pw 'locus #f) 'natural-choke)
  (check-true  "w67-pvz-fallback-grid-solved-not-abandoned" (hash-ref pw 'grid-solved? #f)
               (format "pw=~s" pw))
  (check-true  "w67-pvz-fallback-valid-on-grids" (protoss-wall-valid-on-grids? pw bx by nx ny mg))
  (check-true  "w67-pvz-fallback-tight-1t-door-geometry"
               (protoss-tight-1t-door-geometry? mg pw nx ny)
               (format "pw=~s" pw))
  (check-true  "w67-pvz-fallback-anchored-at-natural-mouth"
               (<= (dist2d dx dy (+ nx 10.0) ny) 9.0)
               (format "door=(~a,~a) mouth=(~a,~a)" dx dy (+ nx 10.0) ny))
  (check-true  "w67-pvz-fallback-unobstructed-egress-base-to-door"
               (grid-4conn-reachable? mg bx by dx dy rects))
  (check-true  "w67-pvz-fallback-unobstructed-egress-door-to-outer"
               (grid-4conn-reachable? mg dx dy ex ey rects)))

;; =============================================================================
;; 6. Real 14-Spawn Competition Map Pool Audit (when maps exist locally)
;; =============================================================================
(define map-manifest "/home/sjaconette/sc2-local-arena/maps/maps_manifest.json")
(cond
  [(and (file-exists? map-manifest)
        (file-exists? "tests/l85-wide-wall-placement-test.rkt"))
   (printf "[5/5] Auditing all 4 pro wall upgrades across 14 real SC2 Competition spawns...\n")
   (define py-exe (or (find-executable-path "python3") "/usr/bin/python3"))
   (define extract-py
     (cadr (regexp-match #rx"#<<PY\n(.*)\nPY"
                         (file->string "tests/l85-wide-wall-placement-test.rkt"))))
   (define maps (hash-ref (string->jsexpr (with-output-to-string
                                            (lambda () (system* py-exe "-c" extract-py))))
                          'pnp0))
   (define (hex->bytes s)
     (define n (quotient (string-length s) 2))
     (define bs (make-bytes n 0))
     (for ([i (in-range n)])
       (bytes-set! bs i (string->number (substring s (* 2 i) (+ (* 2 i) 2)) 16)))
     bs)
   (define tot 0)
   (define t-ramp-bare 0)
   (define t-nat-sealed 0)
   (define pvz-enriched 0)
   (define pvp-enriched 0)
   (define zn-enriched 0)
   (for ([m (in-list maps)])
     (define w (hash-ref m 'w))
     (define h (hash-ref m 'h))
     (define mg (make-bytes-grids w h
                                  (hex->bytes (hash-ref m 'walk))
                                  (hex->bytes (hash-ref m 'place))
                                  (hex->bytes (hash-ref m 'height))))
     (for ([sp (in-list (hash-ref m 'spawns))])
       (set! tot (add1 tot))
       (define bx (hash-ref sp 'bx)) (define by (hash-ref sp 'by))
       (define nx (hash-ref sp 'nx)) (define ny (hash-ref sp 'ny))
       (define ex (hash-ref sp 'ex)) (define ey (hash-ref sp 'ey))
       (define tr (solve-terran-ramp-wall bx by nx ny #:map-grids mg))
       ;; Exercise actual placement in build order with the map's resource
       ;; geometry. Solving the ramp alone misses production space conflicts.
       (define (points key)
         (for/list ([p (in-list (hash-ref m key))]) (cons (car p) (cadr p))))
       (define buildings (list (hash 'type 'command-center 'x bx 'y by)))
       (define (place sym [reserved '()])
         (define-values (x y)
           (solve-pro-simcity-layout-placement
            sym 'Terran bx by nx ny #:enemy-x ex #:enemy-y ey #:enemy-race 'Zerg
            #:map-grids mg #:ally-bldgs buildings #:reserved-sites reserved
            #:mineral-patches (points 'minerals) #:geysers (points 'geysers)
            #:expansion-pads (points 'pads)))
         (cons x y))
       (define label (format "~a spawn ~a,~a" (hash-ref m 'name) bx by))
       (define depot-slots (list (hash-ref tr 'depot-1) (hash-ref tr 'depot-2)))
       (define (add! sym pt)
         (set! buildings (cons (hash 'type sym 'x (car pt) 'y (cdr pt)) buildings)))
       (define first-depot (place 'supply-depot))
       (check-true (format "~a first Depot" label) (member first-depot depot-slots))
       (add! 'supply-depot-lowered first-depot)
       (define rax (place 'barracks))
       (check-equal (format "~a Barracks" label) rax (hash-ref tr 'barracks))
       (add! 'barracks rax)
       (define second-depot (place 'supply-depot))
       (check-equal (format "~a finish wall" label) (list second-depot)
                    (remove first-depot depot-slots))
       (define pending (hash 'type 'supply-depot 'x (car second-depot) 'y (cdr second-depot)))
       (check-true (format "~a respect pending Depot" label)
                   (not (member (place 'supply-depot (list pending)) depot-slots)))
       ;; On real placement grids, make two approved turrets complement
       ;; each other without disturbing the existing ramp wall.
       (add! 'supply-depot-lowered second-depot)
       (define spare (place 'supply-depot))
       (check-true (format "~a keep extra Depot on the main plateau" label)
                   (and (not (member spare depot-slots))
                        (<= (dist2d bx by (car spare) (cdr spare)) 22.0)
                        (footprint-buildable-on-grid? mg (car spare) (cdr spare) 1.0 1.0
                                                      ((hash-ref mg 'height-ref) (exact-floor bx) (exact-floor by)))))
       (define first-tower (place 'missile-turret))
       (add! 'missile-turret first-tower)
       (define second-tower (place 'missile-turret))
       (define reach (hash-ref (sc2-unit-combat-stats 'missile-turret) 'air-range))
       (define line
         (filter (lambda (pt) (<= (dist2d bx by (car pt) (cdr pt)) 13.0)) (points 'minerals)))
       (check-equal (format "~a mineral line" label) (length line) 8)
       (check-true (format "~a paired turret reach" label)
                   (for/and ([pt line])
                     (for/or ([t (list first-tower second-tower)])
                       (<= (dist2d (car pt) (cdr pt) (car t) (cdr t)) reach))))
       (check-true (format "~a legal second turret" label)
                   (footprint-buildable-on-grid? mg (car second-tower) (cdr second-tower)
                                                 1.0 1.0 ((hash-ref mg 'height-ref) (exact-floor bx) (exact-floor by))))
       (when (and (hash-ref tr 'grid-solved? #f)
                  (not (hash-ref tr 'seals-with-addon? #f))
                  (or (not (hash-ref tr 'addon-clear? #f))
                      (not (hash-ref tr 'addon-exposed-front? #f))))
         (set! t-ramp-bare (add1 t-ramp-bare)))
       (define tn (solve-terran-natural-wall bx by nx ny #:map-grids mg #:enemy-x ex #:enemy-y ey))
       (when (and (hash-ref tn 'grid-solved? #f)
                  (hash-ref tn 'sealed? #f)
                  (hash-ref tn 'lowered-passable? #f))
         (set! t-nat-sealed (add1 t-nat-sealed)))
       (define pz (solve-protoss-matchup-wall bx by nx ny 'Zerg #:map-grids mg #:enemy-x ex #:enemy-y ey))
       (when (and (hash-ref pz 'sealed? #f)
                  (pair? (hash-ref pz 'shield-battery #f))
                  (pair? (hash-ref pz 'backup-pylon #f)))
         (set! pvz-enriched (add1 pvz-enriched)))
       (define pp (solve-protoss-matchup-wall bx by nx ny 'Protoss #:map-grids mg #:enemy-x ex #:enemy-y ey))
       (when (and (hash-ref pp 'sealed? #f)
                  (pair? (hash-ref pp 'shield-battery #f))
                  (pair? (hash-ref pp 'backup-pylon #f)))
         (set! pvp-enriched (add1 pvp-enriched)))
       (define zn (solve-zerg-natural-wall bx by nx ny #:map-grids mg #:enemy-x ex #:enemy-y ey))
       (when (and (hash-ref zn 'sealed? #f)
                  (pair? (hash-ref zn 'spine-anchor #f)))
         (set! zn-enriched (add1 zn-enriched)))))
   (check-equal "real14-terran-ramp-bare-and-safe-14/14" t-ramp-bare tot)
   (check-equal "real14-terran-natural-sealed-and-lowerable-14/14" t-nat-sealed tot)
   (check-equal "real14-protoss-pvz-sealed-with-sb-and-bp-14/14" pvz-enriched tot)
   (check-equal "real14-protoss-pvp-sealed-with-sb-and-bp-14/14" pvp-enriched tot)
   (check-equal "real14-zerg-natural-sealed-with-spine-14/14" zn-enriched tot)]
  [else
   (printf "[5/5] Local SC2 map pool not present; skipping 14-spawn real-map audit.\n")])

;; =============================================================================
;; 6. Wave 69 Lane 4 (`W69-P1-4`): Outer-Base Behind-Mineral-Line Drop-Pocket
;;    Static Defense Placement (`missile-turret`, `photon-cannon`,
;;    `shield-battery`, `spore-crawler`, `spine-crawler`) + Zero Harvest Block
;; =============================================================================
(printf "[6/6] Testing W69-P1-4 outer-base behind-mineral-line drop-pocket static defense...\n")
(let ()
  (define W 160)
  (define H 160)
  (define (mk-outer-grids [with-creep? #f])
    (define base-g
      (hasheq 'width W 'height H
              'pathing-ref (lambda (x y) (if (and (>= x 8) (< x (- W 8)) (>= y 8) (< y (- H 8))) 1 0))
              'placement-ref (lambda (x y) (if (and (>= x 8) (< x (- W 8)) (>= y 8) (< y (- H 8))) 1 0))
              'height-ref (lambda (_x _y) 104.0)))
    (if with-creep? (hash-set base-g 'creep-ref (lambda (_x _y) 1)) base-g))
  ;; A replay mineral arc with two distant end patches. Several legal sites
  ;; cover the centroid but leave half the patches outside weapon range.
  (let ()
    (define (node sym offset)
      (hasheq 'type sym 'x (+ 64.0 (car offset)) 'y (+ 64.0 (cadr offset)) 'build-progress 1.0))
    (define patches
      (for/list ([xy '((6 -5) (6 5) (7 -4) (7 -1) (7 1) (7 4) (8 -2) (8 2))])
        (node 'mineral-field xy)))
    (define gases (for/list ([xy '((2 -7) (2 7))]) (node 'vespene-geyser xy)))
    (for* ([outer? '(#t #f)]
           [spec '((Zerg hatchery spore-crawler) (Terran command-center missile-turret)
                   (Protoss nexus photon-cannon))])
      (match-define (list race hall tower) spec)
      (define buildings (cons (node hall '(0.5 0.5))
                              (if (eq? race 'Protoss) (list (node 'pylon '(11 0))) '())))
      (define-values (x y)
        (solve-pro-simcity-layout-placement
         tower race 64.5 64.5 82.5 82.5 #:enemy-x 131.5 #:enemy-y 128.5
         #:ally-bldgs buildings #:mineral-patches patches #:geysers gases
         #:map-grids (mk-outer-grids (eq? race 'Zerg)) #:enemy-race 'Terran
         #:placement-dir 'auto #:allow-choke-wall? (not outer?)))
      (define covered
        (count (lambda (m) (<= (dist2d x y (hash-ref m 'x) (hash-ref m 'y))
                               (hash-ref (sc2-unit-combat-stats tower) 'air-range)))
               patches))
      (check-true (format "~a covers the mineral arc (outer ~a)" tower outer?)
                  (>= covered (if (eq? race 'Protoss) 6 8))
                  (format "site (~a, ~a) covers ~a patches" x y covered))))
  ;; Existing towers cover the middle of these replay mineral lines.
  ;; Repeating the best first site would leave the far end exposed.
  (let ()
    (define (nodes sym offsets)
      (for/list ([p offsets])
        (hasheq 'type sym 'x (+ 64.0 (car p)) 'y (+ 64.0 (cadr p)) 'build-progress 1.0)))
    (define south '((-1 -7) (-2 -6) (-5 -5) (2 -7) (6 -5) (-6 -4) (7 -4) (3 -6)))
    (define north '((7 0) (1 6) (8 1) (7 4) (6 5) (2 7) (7 2) (5 6)))
    (for* ([outer? '(#t #f)]
           [spec '((Terran command-center missile-turret (-1 -3))
                   (Zerg hatchery spore-crawler (-1 -4))
                   (Protoss nexus photon-cannon (10 -3)))])
      (match-define (list race base tower old) spec)
      (define protoss? (eq? race 'Protoss))
      (define patches (nodes 'mineral-field (if protoss? north south)))
      (define gas (nodes 'vespene-geyser (if protoss? '((-3 7) (7 -3)) '((-7 -1) (7 -1)))))
      (define pylons (if protoss? (nodes 'pylon '((-2 5) (5 -2))) '()))
      (define defenses (nodes tower (list old)))
      (define buildings (append (nodes base '((0.5 0.5))) defenses pylons))
      (define grid (mk-outer-grids (eq? race 'Zerg)))
      (define-values (x y)
        (solve-pro-simcity-layout-placement
         tower race 64.5 64.5 82.5 82.5 #:enemy-x 131.5 #:enemy-y 128.5
         #:ally-bldgs buildings #:mineral-patches patches #:geysers gas
         #:map-grids grid #:enemy-race 'Terran #:allow-choke-wall? (not outer?)))
      (define reach (hash-ref (sc2-unit-combat-stats tower) 'air-range))
      (define (near? x y m r) (<= (dist2d x y (hash-ref m 'x) (hash-ref m 'y)) r))
      (define gaps (filter (lambda (m) (not (near? (+ 64 (car old)) (+ 64 (cadr old)) m reach))) patches))
      (check-true (format "~a supplements first defense (outer ~a)" tower outer?)
                  (and (pair? gaps) (for/and ([m gaps]) (near? x y m reach))))
      (when protoss?
        (check-true "supplemental cannon powered" (for/or ([p pylons]) (near? x y p 6.45))))
      (when (eq? race 'Zerg)
        (check-true "supplemental spore on creep"
                    (footprint-on-creep? tower x y (hash-ref grid 'creep-ref))))))
  ;; A corner mineral line with two active Refineries on the far side.
  ;; Limit legal sites to two mineral flanks and the gas approach.
  (for ([outer? '(#t #f)])
    (define (node sym x y) (hasheq 'type sym 'x x 'y y 'build-progress 1.0))
    (define patches
      (for/list ([p '((58 66.5) (58 64.5) (59 69.5) (57 65.5)
                      (58 68.5) (65 70.5) (64 71.5) (62 70.5))])
        (node 'mineral-field (car p) (cadr p))))
    (define gas (list (node 'vespene-geyser 71.5 67.5) (node 'vespene-geyser 68.5 71.5)))
    (define first-site '(59.0 . 72.0))
    (define west '(55.0 . 63.0))
    (define east '(72.0 . 71.0))
    (define (place n v towers sites)
      (define refs
        (for/list ([g gas] [sym '(refinery refinery-rich)])
          (hash-set* g 'type sym 'assigned-harvesters n 'vespene-contents v)))
      (define (buildable x y)
        (if (for/or ([p sites])
              (and (<= (sub1 (car p)) x (car p)) (<= (sub1 (cdr p)) y (cdr p)))) 1 0))
      (define-values (x y)
        (solve-pro-simcity-layout-placement
         'missile-turret 'Terran 64.5 64.5 38.5 62.5 #:enemy-x 141.5 #:enemy-y 105.5
         #:ally-bldgs (append (list (node 'command-center 64.5 64.5)) refs towers)
         #:mineral-patches patches #:geysers gas #:allow-choke-wall? (not outer?)
         #:map-grids (hash-set (mk-outer-grids) 'placement-ref buildable)))
      (cons x y))
    (define towers (list (node 'missile-turret (car first-site) (cdr first-site))))
    (define sites (list first-site west east))
    (check-equal "first turret covers the longer mineral arc" (place 3 900 '() sites) first-site)
    (check-equal "second turret covers staffed gas" (place 3 900 towers sites) east)
    (check-equal "idle Refineries do not divert the turret" (place 0 900 towers sites) west)
    (check-equal "depleted Refineries do not divert the turret" (place 3 0 towers sites) west)
    (check-equal "blocked gas site leaves the west flank" (place 3 900 towers (list west)) west))
  (let ()
    ;; An expansion without a turret takes priority over filling a gap at home.
    (define (node sym x y) (hasheq 'type sym 'x x 'y y 'build-progress 1.0))
    (define-values (x y)
      (solve-pro-simcity-layout-placement
       'missile-turret 'Terran 64.5 64.5 94.5 64.5 #:enemy-x 131.5 #:enemy-y 128.5
       #:ally-bldgs (list (node 'command-center 64.5 64.5) (node 'command-center 94.5 64.5)
                          (node 'missile-turret 63.0 61.0))
       #:mineral-patches (for*/list ([cx '(64.0 94.0)] [dx '(-6 -4 -2 -1 1 2 4 6)])
                           (node 'mineral-field (+ cx dx) 58.0))
       #:map-grids (mk-outer-grids #f)))
    (check-true "first turret at expansion before second at main" (< (dist2d x y 94.5 58.0) 9.0)))
  (let ()
    (define (nodes sym offsets)
      (for/list ([p offsets])
        (hasheq 'type sym 'x (+ 64.0 (car p)) 'y (+ 64.0 (cadr p)) 'build-progress 1.0)))
    (define patches (nodes 'mineral-field '((-7 1) (-6 0) (-6 2) (-6 4) (-5 5) (-4 6) (-2 7) (-1 6))))
    (define gas '((-7 -3) (2 7)))
    (define extractors (nodes 'extractor gas))
    (for ([outer? '(#t #f)])
      (define-values (x y)
        (solve-pro-simcity-layout-placement
         'spore-crawler 'Zerg 64.5 64.5 82.5 82.5 #:enemy-x 131.5 #:enemy-y 128.5
         #:ally-bldgs (append (nodes 'hatchery '((0.5 0.5))) extractors)
         #:mineral-patches patches #:geysers (nodes 'vespene-geyser gas)
         #:map-grids (mk-outer-grids #t) #:enemy-race 'Terran #:allow-choke-wall? (not outer?)))
      (define (covers? points r)
        (for/and ([m points]) (<= (dist2d x y (hash-ref m 'x) (hash-ref m 'y)) r)))
      (check-true "Spore keeps gas detection while covering all eight patches"
                  (and (covers? extractors 10.5) (covers? patches 7.0)))))
  ;; Main=(32.5,32.5), Natural=(56.5,32.5), Outer 3rd=(84.5,64.5), Enemy=(148.5,132.5)
  ;; Outer 3rd mineral arc lies on the West/map-edge side around (77.5, 64.5), so behind-mineral
  ;; outward direction is (-1, 0) (West, toward drop airspace at x ~ 72..74), while the front
  ;; enemy-facing ramp side is East/NE (x > 88, y > 68)!
  (define otx 84.5)
  (define oty 64.5)
  (define outer-mins
    (for/list ([k (in-range 8)])
      (define ang (+ 2.55 (* k 0.17))) ; 2.55..3.74 rad centered at pi (West)
      (hasheq 'id (+ 900 k) 'type 'mineral-field
              'x (+ otx (* 7.0 (cos ang)))
              'y (+ oty (* 7.0 (sin ang))))))
  (define mcx (/ (for/sum ([m (in-list outer-mins)]) (hash-ref m 'x)) (length outer-mins)))
  (define mcy (/ (for/sum ([m (in-list outer-mins)]) (hash-ref m 'y)) (length outer-mins)))
  (define dx-th (- otx mcx))
  (define dy-th (- oty mcy))
  (define dn-th (sqrt (+ (* dx-th dx-th) (* dy-th dy-th))))
  (define aux (/ dx-th dn-th)) ; points from mineral centroid toward TH
  (define auy (/ dy-th dn-th))
  (define (behind-depth px py)
    (+ (* (- px mcx) (- aux)) (* (- py mcy) (- auy))))
  (define (seg-dist px py ax ay bx by)
    (define vx (- bx ax))
    (define vy (- by ay))
    (define l2 (+ (* vx vx) (* vy vy)))
    (define t (if (<= l2 1e-9) 0.0 (max 0.0 (min 1.0 (/ (+ (* (- px ax) vx) (* (- py ay) vy)) l2)))))
    (sqrt (+ (sqr (- px (+ ax (* t vx)))) (sqr (- py (+ ay (* t vy)))))))
  (define (min-harvest-corridor-dist px py)
    (for/fold ([md +inf.0]) ([m (in-list outer-mins)])
      (min md (seg-dist px py otx oty (hash-ref m 'x) (hash-ref m 'y)))))
  (define (in-drop-pocket-and-clear? px py)
    (and (real? px) (real? py)
         (let ([bd (behind-depth px py)]
               [dm (sqrt (+ (sqr (- px mcx)) (sqr (- py mcy))))]
               [cd (min-harvest-corridor-dist px py)])
           (and (>= bd 3.0) (<= bd 6.0) ; 3.5..5.5t snapped behind-mineral drop pocket
                (<= dm 8.0)             ; covers entire mineral line & drop airspace
                (>= cd 2.0)))))         ; zero worker mineral-to-TH harvest path blockage

  ;; 6a. Terran outer 3rd Missile Turret lands directly in behind-mineral-line drop pocket
  (define t-bldgs
    (list (hasheq 'id 1 'type 'orbital-command 'x 32.5 'y 32.5 'build-progress 1.0)
          (hasheq 'id 2 'type 'orbital-command 'x 56.5 'y 32.5 'build-progress 1.0)
          (hasheq 'id 3 'type 'command-center 'x otx 'y oty 'build-progress 1.0)))
  (define-values (mtx mty)
    (solve-pro-simcity-layout-placement
     'missile-turret 'Terran otx oty (+ otx 6.0) (+ oty 6.0)
     #:enemy-x 148.5 #:enemy-y 132.5 #:ally-bldgs t-bldgs
     #:mineral-patches outer-mins #:map-grids (mk-outer-grids #f)
     #:enemy-race 'Protoss #:placement-dir 'auto #:allow-choke-wall? #f))
  (check-true "w69-p1-4-outer-missile-turret-in-drop-pocket-clear-of-harvest"
              (in-drop-pocket-and-clear? mtx mty))

  ;; 6b. Protoss outer 3rd Pylon powers behind-mineral drop pocket, then Photon Cannon & Shield Battery
  ;;     both anchor inside the behind-mineral-line drop pocket with zero harvest blockage!
  (define p-bldgs0
    (list (hasheq 'id 11 'type 'nexus 'x 32.5 'y 32.5 'build-progress 1.0)
          (hasheq 'id 12 'type 'nexus 'x 56.5 'y 32.5 'build-progress 1.0)
          (hasheq 'id 13 'type 'nexus 'x otx 'y oty 'build-progress 1.0)))
  (define-values (opx opy)
    (solve-pro-simcity-layout-placement
     'pylon 'Protoss otx oty (+ otx 6.0) (+ oty 6.0)
     #:enemy-x 148.5 #:enemy-y 132.5 #:ally-bldgs p-bldgs0
     #:mineral-patches outer-mins #:map-grids (mk-outer-grids #f)
     #:enemy-race 'Terran #:placement-dir 'auto #:allow-choke-wall? #f))
  (check-true "w69-p1-4-outer-pylon-powers-drop-pocket"
              (and (real? opx) (real? opy)
                   (>= (behind-depth opx opy) 2.0)
                   (>= (min-harvest-corridor-dist opx opy) 2.0)))
  (define p-bldgs1
    (append p-bldgs0 (list (hasheq 'id 14 'type 'pylon 'x opx 'y opy 'build-progress 1.0))))
  (define-values (pcx pcy)
    (solve-pro-simcity-layout-placement
     'photon-cannon 'Protoss otx oty (+ otx 6.0) (+ oty 6.0)
     #:enemy-x 148.5 #:enemy-y 132.5 #:ally-bldgs p-bldgs1
     #:mineral-patches outer-mins #:map-grids (mk-outer-grids #f)
     #:enemy-race 'Terran #:placement-dir 'auto #:allow-choke-wall? #f))
  (check-true "w69-p1-4-outer-photon-cannon-in-drop-pocket-clear-of-harvest"
              (and (in-drop-pocket-and-clear? pcx pcy)
                   (<= (sqrt (+ (sqr (- pcx opx)) (sqr (- pcy opy)))) 6.45)))
  (define p-bldgs2
    (append p-bldgs1 (list (hasheq 'id 15 'type 'photon-cannon 'x pcx 'y pcy 'build-progress 1.0))))
  (define-values (sbx sby)
    (solve-pro-simcity-layout-placement
     'shield-battery 'Protoss otx oty (+ otx 6.0) (+ oty 6.0)
     #:enemy-x 148.5 #:enemy-y 132.5 #:ally-bldgs p-bldgs2
     #:mineral-patches outer-mins #:map-grids (mk-outer-grids #f)
     #:enemy-race 'Terran #:placement-dir 'auto #:allow-choke-wall? #f))
  (check-true "w69-p1-4-outer-shield-battery-in-drop-pocket-clear-of-harvest"
              (and (in-drop-pocket-and-clear? sbx sby)
                   (<= (sqrt (+ (sqr (- sbx opx)) (sqr (- sby opy)))) 6.45)))

  ;; 6c. Zerg outer 3rd Spore Crawler & paired anti-drop Spine Crawler land inside drop pocket on creep
  (define z-bldgs0
    (list (hasheq 'id 21 'type 'hive 'x 32.5 'y 32.5 'build-progress 1.0)
          (hasheq 'id 22 'type 'hatchery 'x 56.5 'y 32.5 'build-progress 1.0)
          (hasheq 'id 23 'type 'hatchery 'x otx 'y oty 'build-progress 1.0)))
  (define-values (spx spy)
    (solve-pro-simcity-layout-placement
     'spore-crawler 'Zerg otx oty (+ otx 6.0) (+ oty 6.0)
     #:enemy-x 148.5 #:enemy-y 132.5 #:ally-bldgs z-bldgs0
     #:mineral-patches outer-mins #:map-grids (mk-outer-grids #t)
     #:enemy-race 'Terran #:placement-dir 'auto #:allow-choke-wall? #f))
  (check-true "w69-p1-4-outer-spore-crawler-in-drop-pocket-clear-of-harvest"
              (in-drop-pocket-and-clear? spx spy))
  (define z-bldgs1
    (append z-bldgs0 (list (hasheq 'id 24 'type 'spore-crawler 'x spx 'y spy 'build-progress 1.0))))
  (define-values (snx sny)
    (solve-pro-simcity-layout-placement
     'spine-crawler 'Zerg otx oty (+ otx 6.0) (+ oty 6.0)
     #:enemy-x 148.5 #:enemy-y 132.5 #:ally-bldgs z-bldgs1
     #:mineral-patches outer-mins #:map-grids (mk-outer-grids #t)
     #:enemy-race 'Terran #:placement-dir 'auto #:allow-choke-wall? #f))
  (check-true "w69-p1-4-outer-spine-crawler-paired-in-drop-pocket-clear-of-harvest"
              (in-drop-pocket-and-clear? snx sny)))

(printf "\n=============================================================================\n")
(printf "l93-pro-wall-grids-tests: ~a PASSED, ~a FAILED\n" pass-count fail-count)
(printf "=============================================================================\n")
(when (> fail-count 0) (exit 1))
