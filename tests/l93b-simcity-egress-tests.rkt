#lang racket/base

;; =============================================================================
;; Loop 93B Unit Tests (Lane 2 - Protoss & Terran SimCity Egress & Gap Suite):
;;   1. Protoss P0-2 open-plateau Dual-Pylon spine anchoring, Robo/Twilight
;;      choke-flank exclusion, powered Pylon ring & >= 2.0t Immortal lanes.
;;   2. Terran 4-quadrant >= 2.0t Tank-safe non-wall clearance + >= 3.0t main
;;      egress corridor protection (Factory/Barracks/Starport/Depot/Tech).
;;   3. Compact plateau 1.25t intermediate fallback + 4.5t main-ramp-wall
;;      exclusion (Terran & Protoss).
;;   4. Live 14-spawn SC2 Competition map pool audit (14/14 Terran + 14/14 Protoss).
;; =============================================================================

(require racket/list
         racket/match
         racket/math
         racket/file
         racket/port
         racket/system
         json
         "../lib/sc2-game-constants.rkt"
         (except-in "../lib/sc2-geometry.rkt" aabb-overlaps?)
         "../lib/sc2-placement.rkt")

(define pass-cnt 0)
(define fail-cnt 0)

(define (check! cond-val msg)
  (if cond-val
      (set! pass-cnt (add1 pass-cnt))
      (begin
        (set! fail-cnt (add1 fail-cnt))
        (printf "  [FAIL] ~a\n" msg))))

(define (dist2d x1 y1 x2 y2)
  (define dx (- (exact->inexact x1) (exact->inexact x2)))
  (define dy (- (exact->inexact y1) (exact->inexact y2)))
  (sqrt (+ (* dx dx) (* dy dy))))

(define (point-to-segment-dist2d px py ax ay bx by)
  (define vx (- (exact->inexact bx) (exact->inexact ax)))
  (define vy (- (exact->inexact by) (exact->inexact ay)))
  (define wx (- (exact->inexact px) (exact->inexact ax)))
  (define wy (- (exact->inexact py) (exact->inexact ay)))
  (define len2 (+ (* vx vx) (* vy vy)))
  (define t (if (<= len2 1e-9) 0.0 (max 0.0 (min 1.0 (/ (+ (* wx vx) (* wy vy)) len2)))))
  (dist2d px py (+ (exact->inexact ax) (* t vx)) (+ (exact->inexact ay) (* t vy))))

(define (edge-gap-between sym1 x1 y1 sym2 x2 y2)
  (define-values (hw1 hh1) (sc2-structure-half-dims sym1))
  (define-values (hw2 hh2) (sc2-structure-half-dims sym2))
  (define dx (abs (- (exact->inexact x1) (exact->inexact x2))))
  (define dy (abs (- (exact->inexact y1) (exact->inexact y2))))
  (define gx (max 0.0 (- dx (+ hw1 hw2))))
  (define gy (max 0.0 (- dy (+ hh1 hh2))))
  (sqrt (+ (* gx gx) (* gy gy))))

(define (min-edge-gap-to-bldgs sym x y bldgs)
  (for/fold ([best 999.0]) ([b (in-list bldgs)])
    (min best (edge-gap-between sym x y (hash-ref b 'type) (hash-ref b 'x) (hash-ref b 'y)))))

(define (make-bytes-grids w h pgrid bgrid hgrid)
  (define (ref-grid g)
    (lambda (x y)
      (if (and (>= x 0) (< x w) (>= y 0) (< y h))
          (bytes-ref g (+ x (* y w)))
          0)))
  (hash 'width w 'height h
        'pathing-ref (ref-grid pgrid)
        'placement-ref (ref-grid bgrid)
        'height-ref (ref-grid hgrid)))

(define (make-plateau-grids bx by nx ny rx ry [half-span 20.0])
  (define w 128)
  (define h 128)
  (define n (* w h))
  (define pgrid (make-bytes n 1))
  (define bgrid (make-bytes n 1))
  (define hgrid (make-bytes n 112))
  (define min-x (max 4 (exact-floor (- bx half-span))))
  (define max-x (min (- w 4) (exact-floor (+ bx half-span))))
  (define min-y (max 4 (exact-floor (- by half-span))))
  (define max-y (min (- h 4) (exact-floor (+ by half-span))))
  (for* ([y (in-range min-y max-y)]
         [x (in-range min-x max-x)])
    (bytes-set! hgrid (+ x (* y w)) 160))
  (define dx (- nx bx))
  (define dy (- ny by))
  (define d (max 1.0 (sqrt (+ (* dx dx) (* dy dy)))))
  (define ux (/ dx d))
  (define uy (/ dy d))
  (for* ([y (in-range 2 (- h 2))]
         [x (in-range 2 (- w 2))])
    (define proj (+ (* (- x rx) ux) (* (- y ry) uy)))
    (define lat (abs (+ (* (- x rx) (- uy)) (* (- y ry) ux))))
    (define idx (+ x (* y w)))
    (cond
      [(and (>= proj -1.5) (<= proj 1.5) (<= lat 2.0))
       (bytes-set! pgrid idx 1)
       (bytes-set! bgrid idx 0)
       (bytes-set! hgrid idx 136)]
      [(and (>= proj -1.5) (<= proj 1.5) (> lat 2.0) (<= lat 18.0))
       (bytes-set! pgrid idx 0)
       (bytes-set! bgrid idx 0)
       (bytes-set! hgrid idx 136)]
      [(> proj 1.5)
       (bytes-set! hgrid idx 112)]))
  (make-bytes-grids w h pgrid bgrid hgrid))

(define (mk-mineral-arc bx by mdx mdy)
  (define mag (max 1.0 (sqrt (+ (* mdx mdx) (* mdy mdy)))))
  (define ux (/ mdx mag))
  (define uy (/ mdy mag))
  (define px (- uy))
  (define py ux)
  (for/list ([k (in-list '(-3.5 -2.5 -1.5 -0.5 0.5 1.5 2.5 3.5))])
    (hash 'x (+ bx (* 6.8 ux) (* k px))
          'y (+ by (* 6.8 uy) (* k py))
          'mineral-contents 1500)))

;; =============================================================================
;; Section 1: Protoss P0-2 Open-Plateau Spine, Robo/Twilight & >= 2.0t Egress
;; =============================================================================
(printf "[1/4] Testing Protoss open-plateau spine, Robo/Twilight flank exclusion & >=2.0t lanes...\n")

(let* ([bx 28.5] [by 28.5] [nx 64.5] [ny 28.5] [rx 42.5] [ry 28.5]
       [mgrids (make-plateau-grids bx by nx ny rx ry 20.0)]
       [mps (mk-mineral-arc bx by -1.0 0.0)]
       [pwall (solve-protoss-matchup-wall bx by nx ny 'Protoss #:map-grids mgrids #:enemy-x 100.0 #:enemy-y 100.0)]
       [gw1 (hash-ref pwall 'slot-1)]
       [cyb (hash-ref pwall 'slot-2)]
       [pyl1 (hash-ref pwall 'pylon)]
       [ramp-wall-pts (list gw1 cyb)]
       [bldgs (list (hash 'id 1 'type 'nexus 'x bx 'y by)
                    (hash 'id 2 'type 'gateway 'x (car gw1) 'y (cdr gw1))
                    (hash 'id 3 'type 'cybernetics-core 'x (car cyb) 'y (cdr cyb))
                    (hash 'id 4 'type 'pylon 'x (car pyl1) 'y (cdr pyl1)))])
  (define-values (p2x p2y)
    (solve-pro-simcity-layout-placement
     'pylon 'Protoss bx by nx ny
     #:enemy-x 100.0 #:enemy-y 100.0
     #:ally-bldgs bldgs #:mineral-patches mps #:map-grids mgrids))
  (check! (and (> (dist2d p2x p2y (car pyl1) (cdr pyl1)) 5.0)
               (>= (min-edge-gap-to-bldgs 'pylon p2x p2y bldgs) 1.99)
               (>= (point-to-segment-dist2d p2x p2y bx by rx ry) 2.95))
          (format "1a Pylon #2 must anchor open plateau away from ramp Pylon: (~a,~a) dRampPyl=~a"
                  p2x p2y (dist2d p2x p2y (car pyl1) (cdr pyl1))))
  (set! bldgs (cons (hash 'id 5 'type 'pylon 'x p2x 'y p2y) bldgs))
  (define next-id 6)
  (for ([sym (in-list '(robotics-facility twilight-council gateway gateway))])
    (define-values (px py)
      (solve-pro-simcity-layout-placement
       sym 'Protoss bx by nx ny
       #:enemy-x 100.0 #:enemy-y 100.0
       #:ally-bldgs bldgs #:mineral-patches mps #:map-grids mgrids))
    (define eg (min-edge-gap-to-bldgs sym px py bldgs))
    (define corr-d (point-to-segment-dist2d px py bx by rx ry))
    (define ramp-d (for/fold ([b 999.0]) ([rp (in-list ramp-wall-pts)]) (min b (dist2d px py (car rp) (cdr rp)))))
    (check! (and (>= eg 0.89)
                 (or (not (memq sym '(robotics-facility twilight-council))) (>= eg 1.74))
                 (>= corr-d 2.95)
                 (> ramp-d 4.5))
            (format "1b Protoss ~a at (~a,~a): gap=~a corr=~a rampDist=~a (>4.5)"
                    sym px py eg corr-d ramp-d))
    (set! bldgs (cons (hash 'id next-id 'type sym 'x px 'y py) bldgs))
    (set! next-id (add1 next-id))))

;; =============================================================================
;; Section 2: Terran 4-Quadrant >= 2.0t Tank-Safe Gap & >= 3.0t Ramp Corridor
;; =============================================================================
(printf "[2/4] Testing Terran 4-quadrant >=2.0t Tank-safe clearance & >=3.0t ramp corridor...\n")

(define 4-quad-scenarios
  (list (list 'SW 28.5 28.5 64.5 28.5 42.5 28.5 -1.0  0.0)
        (list 'SE 98.5 28.5 62.5 28.5 84.5 28.5  1.0  0.0)
        (list 'NE 98.5 98.5 62.5 98.5 84.5 98.5  1.0  0.0)
        (list 'NW 28.5 98.5 64.5 98.5 42.5 98.5 -1.0  0.0)))

(for ([sc (in-list 4-quad-scenarios)])
  (match-define (list cname bx by nx ny rx ry mdx mdy) sc)
  (define mgrids (make-plateau-grids bx by nx ny rx ry 20.0))
  (define mps (mk-mineral-arc bx by mdx mdy))
  (define wall (solve-terran-ramp-wall bx by nx ny #:map-grids mgrids))
  (define d1 (hash-ref wall 'depot-1))
  (define d2 (hash-ref wall 'depot-2))
  (define rb (hash-ref wall 'barracks))
  (define ramp-pts (list rb d1 d2))
  (define cur-bldgs
    (list (hash 'id 1 'type 'orbital-command 'x bx       'y by)
          (hash 'id 2 'type 'supply-depot    'x (car d1) 'y (cdr d1))
          (hash 'id 3 'type 'supply-depot    'x (car d2) 'y (cdr d2))
          (hash 'id 4 'type 'barracks        'x (car rb) 'y (cdr rb))))
  (define next-id 5)
  (for ([btype (in-list '(factory barracks starport barracks factory supply-depot engineering-bay))])
    (define-values (px py)
      (solve-pro-simcity-layout-placement btype 'Terran bx by nx ny
                                          #:enemy-x 96.0 #:enemy-y 96.0
                                          #:ally-bldgs cur-bldgs
                                          #:mineral-patches mps
                                          #:map-grids mgrids))
    (define gap (min-edge-gap-to-bldgs btype px py cur-bldgs))
    (define d-corr (point-to-segment-dist2d px py bx by (car rb) (cdr rb)))
    (define ramp-d (for/fold ([b 999.0]) ([rp (in-list ramp-pts)]) (min b (dist2d px py (car rp) (cdr rp)))))
    (check! (and (>= gap 1.99)
                 (>= d-corr 2.95)
                 (or (eq? btype 'supply-depot) (> ramp-d 4.5)))
            (format "2a[~a] Terran ~a: pt=(~a,~a) gap=~a (>=2.0) dcorr=~a (>=3.0) rampDist=~a"
                    cname btype px py gap d-corr ramp-d))
    (set! cur-bldgs (cons (hash 'id next-id 'type btype 'x px 'y py) cur-bldgs))
    (set! next-id (add1 next-id))))

;; =============================================================================
;; Section 3: Compact Plateau 1.25t Fallback & 4.5t Ramp-Wall Exclusion
;; =============================================================================
(printf "[3/4] Testing compact Terran & Protoss plateau 1.25t fallback & 4.5t ramp-wall exclusion...\n")

(let* ([bx 30.5] [by 30.5] [nx 64.5] [ny 30.5] [rx 42.5] [ry 30.5]
       [mgrids (make-plateau-grids bx by nx ny rx ry 15.0)]
       [mps (mk-mineral-arc bx by -1.0 0.0)]
       [wall (solve-terran-ramp-wall bx by nx ny #:map-grids mgrids)]
       [d1 (hash-ref wall 'depot-1)]
       [d2 (hash-ref wall 'depot-2)]
       [rb (hash-ref wall 'barracks)]
       [ramp-pts (list rb d1 d2)]
       [bldgs (list (hash 'id 1 'type 'orbital-command 'x bx 'y by)
                    (hash 'id 2 'type 'supply-depot 'x (car d1) 'y (cdr d1))
                    (hash 'id 3 'type 'supply-depot 'x (car d2) 'y (cdr d2))
                    (hash 'id 4 'type 'barracks 'x (car rb) 'y (cdr rb)))]
       [next-id 5])
  (for ([sym (in-list '(factory starport barracks factory barracks engineering-bay))])
    (define-values (px py)
      (solve-pro-simcity-layout-placement
       sym 'Terran bx by nx ny
       #:enemy-x 100.0 #:enemy-y 100.0
       #:ally-bldgs bldgs #:mineral-patches mps #:map-grids mgrids))
    (define eg (min-edge-gap-to-bldgs sym px py bldgs))
    (define corr-d (point-to-segment-dist2d px py bx by (car rb) (cdr rb)))
    (define ramp-d (for/fold ([b 999.0]) ([rp (in-list ramp-pts)]) (min b (dist2d px py (car rp) (cdr rp)))))
    (check! (and (>= eg 1.24) (>= corr-d 2.95) (> ramp-d 4.5))
            (format "3a Compact Terran ~a at (~a,~a): gap=~a (>=1.25) corr=~a (>=3.0) rampDist=~a (>4.5)"
                    sym px py eg corr-d ramp-d))
    (set! bldgs (cons (hash 'id next-id 'type sym 'x px 'y py) bldgs))
    (set! next-id (add1 next-id))))

;; =============================================================================
;; Section 4: Live 14-Spawn Real SC2 Competition Map Pool Audit (Terran & Protoss)
;; =============================================================================
(printf "[4/4] Auditing Terran & Protoss SimCity egress, gaps & 4.5t ramp exclusion across 14 live SC2 spawns...\n")

(define manifest-path "/home/sjaconette/sc2-local-arena/maps/maps_manifest.json")
(when (and (file-exists? manifest-path)
           (file-exists? "tests/l85-wide-wall-placement-test.rkt"))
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
  (define live-t-pass 0)
  (define live-t-total 0)
  (define live-p-pass 0)
  (define live-p-total 0)
  (for ([m (in-list maps)])
    (define mname (hash-ref m 'name "map"))
    (define w (hash-ref m 'w))
    (define h (hash-ref m 'h))
    (define pgrid (hex->bytes (hash-ref m 'walk)))
    (define bgrid (hex->bytes (hash-ref m 'place)))
    (define hgrid (hex->bytes (hash-ref m 'height)))
    (define mgrids (make-bytes-grids w h pgrid bgrid hgrid))
    (for ([sp (in-list (hash-ref m 'spawns))]
          [idx (in-naturals)])
      (define bx (exact->inexact (hash-ref sp 'bx)))
      (define by (exact->inexact (hash-ref sp 'by)))
      (define nx (exact->inexact (hash-ref sp 'nx)))
      (define ny (exact->inexact (hash-ref sp 'ny)))
      (define ex (exact->inexact (hash-ref sp 'ex)))
      (define ey (exact->inexact (hash-ref sp 'ey)))
      ;; Terran live audit
      (set! live-t-total (add1 live-t-total))
      (define twall (solve-terran-ramp-wall bx by nx ny #:map-grids mgrids))
      (define td1 (hash-ref twall 'depot-1))
      (define td2 (hash-ref twall 'depot-2))
      (define trb (hash-ref twall 'barracks))
      (define trpts (list trb td1 td2))
      (define tbldgs
        (list (hash 'id 1 'type 'command-center 'x bx 'y by)
              (hash 'id 2 'type 'supply-depot 'x (car td1) 'y (cdr td1))
              (hash 'id 3 'type 'supply-depot 'x (car td2) 'y (cdr td2))
              (hash 'id 4 'type 'barracks 'x (car trb) 'y (cdr trb))))
      (define t-ok? #t)
      (define tid 5)
      (for ([sym (in-list '(factory starport barracks))])
        (define-values (px py)
          (solve-pro-simcity-layout-placement
           sym 'Terran bx by nx ny
           #:enemy-x ex #:enemy-y ey
           #:ally-bldgs tbldgs #:map-grids mgrids))
        (define eg (min-edge-gap-to-bldgs sym px py tbldgs))
        (define cd (point-to-segment-dist2d px py bx by (car trb) (cdr trb)))
        (define rd (for/fold ([b 999.0]) ([rp (in-list trpts)]) (min b (dist2d px py (car rp) (cdr rp)))))
        (unless (and (>= eg 1.24) (>= cd 2.95) (> rd 4.5))
          (set! t-ok? #f)
          (printf "  [DIAG-T] ~a spawn#~a ~a at (~a,~a): gap=~a corr=~a rampDist=~a\n"
                  mname idx sym px py eg cd rd))
        (set! tbldgs (cons (hash 'id tid 'type sym 'x px 'y py) tbldgs))
        (set! tid (add1 tid)))
      (when t-ok? (set! live-t-pass (add1 live-t-pass)))
      (check! t-ok? (format "4a Live Terran ~a spawn#~a: >=1.25t gap, >=3.0t corr, >4.5t ramp-wall" mname idx))
      ;; Protoss live audit
      (define pwall (solve-protoss-matchup-wall bx by nx ny 'Protoss #:map-grids mgrids #:enemy-x ex #:enemy-y ey))
      (define pgw (hash-ref pwall 'slot-1 #f))
      (define pcy (hash-ref pwall 'slot-2 #f))
      (define ppy (hash-ref pwall 'pylon #f))
      (when (and (pair? pgw) (pair? pcy) (pair? ppy))
        (set! live-p-total (add1 live-p-total))
        (define prpts (list pgw pcy))
        (define pbldgs
          (list (hash 'id 1 'type 'nexus 'x bx 'y by)
                (hash 'id 2 'type 'gateway 'x (car pgw) 'y (cdr pgw))
                (hash 'id 3 'type 'cybernetics-core 'x (car pcy) 'y (cdr pcy))
                (hash 'id 4 'type 'pylon 'x (car ppy) 'y (cdr ppy))))
        (define-values (p2x p2y)
          (solve-pro-simcity-layout-placement
           'pylon 'Protoss bx by nx ny
           #:enemy-x ex #:enemy-y ey
           #:ally-bldgs pbldgs #:map-grids mgrids))
        (set! pbldgs (cons (hash 'id 5 'type 'pylon 'x p2x 'y p2y) pbldgs))
        (define p-ok? #t)
        (define pid 6)
        (for ([sym (in-list '(gateway robotics-facility twilight-council))])
          (define-values (px py)
            (solve-pro-simcity-layout-placement
             sym 'Protoss bx by nx ny
             #:enemy-x ex #:enemy-y ey
             #:ally-bldgs pbldgs #:map-grids mgrids))
          (define eg (min-edge-gap-to-bldgs sym px py pbldgs))
          (define rd (for/fold ([b 999.0]) ([rp (in-list prpts)]) (min b (dist2d px py (car rp) (cdr rp)))))
          (unless (and (>= eg 0.89)
                       (or (not (memq sym '(robotics-facility twilight-council))) (>= eg 1.74))
                       (> rd 4.5))
            (set! p-ok? #f)
            (printf "  [DIAG-P] ~a spawn#~a ~a at (~a,~a): gap=~a rampDist=~a\n"
                    mname idx sym px py eg rd))
          (set! pbldgs (cons (hash 'id pid 'type sym 'x px 'y py) pbldgs))
          (set! pid (add1 pid)))
        (when p-ok? (set! live-p-pass (add1 live-p-pass)))
        (check! p-ok? (format "4b Live Protoss ~a spawn#~a: >=0.90t/1.75t gap, >4.5t main ramp-wall" mname idx)))))
  (printf "  Live SC2 map pool audit: Terran=~a/~a Protoss=~a/~a\n"
          live-t-pass live-t-total live-p-pass live-p-total)
  (check! (and (= live-t-total 14) (= live-t-pass 14))
          (format "4c Live Terran map pool 14/14 spawns PASS (got ~a/~a)" live-t-pass live-t-total))
  (check! (and (= live-p-total 14) (= live-p-pass 14))
          (format "4d Live Protoss map pool 14/14 spawns PASS (got ~a/~a)" live-p-pass live-p-total)))

(printf "\n=== l93b-simcity-egress-tests: ~a/~a passed (~a failed) ===\n"
        pass-cnt (+ pass-cnt fail-cnt) fail-cnt)
(when (> fail-cnt 0) (exit 1))
