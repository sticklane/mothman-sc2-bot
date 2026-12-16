#lang racket/base

;; =============================================================================
;; Loop 94B P0/P1 Unit Tests:
;;   1. P0-2 (`lib/sc2-placement.rkt`): Protoss SimCity Open-Plateau Spine,
;;      Ramp-Wall Pylon Exclusion, Robo/Twilight Flank Exclusion, >= 2.0t
;;      Immortal-Safe Egress Clearance, and >= 3.0t Main-to-Ramp Corridor
;;      (4-corner synthetic grids + all 14 live SC2 Competition spawns).
;;   2. P1-1a (`lib/opponent-world-model.rkt`): Realistic 1-Base Unseen/Army
;;      Envelope, Unverified Sight-Cliff Protection, and Positive All-In Guards.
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
         "../lib/sc2-placement.rkt"
         "../lib/opponent-world-model.rkt")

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

;; Build a synthetic 128x128 2-tier main+natural map grid with a clear ramp at `(rx, ry)`.
(define (make-synthetic-plateau-grids bx by nx ny rx ry)
  (define w 128)
  (define h 128)
  (define n (* w h))
  (define pgrid (make-bytes n 1))
  (define bgrid (make-bytes n 1))
  (define hgrid (make-bytes n 112))
  ;; High-ground main plateau (36x36 box around main base, bounded before ramp)
  (define min-x (max 4 (exact-floor (- bx 18.0))))
  (define max-x (min (- w 4) (exact-floor (+ bx 18.0))))
  (define min-y (max 4 (exact-floor (- by 18.0))))
  (define max-y (min (- h 4) (exact-floor (+ by 18.0))))
  (for* ([y (in-range min-y max-y)]
         [x (in-range min-x max-x)])
    (define idx (+ x (* y w)))
    (bytes-set! hgrid idx 160))
  ;; Carve cliff wall along edge separating main from natural except at 3-tile ramp opening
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
      ;; Ramp slope tiles: pathable, non-buildable, intermediate height
      [(and (>= proj -1.5) (<= proj 1.5) (<= lat 2.0))
       (bytes-set! pgrid idx 1)
       (bytes-set! bgrid idx 0)
       (bytes-set! hgrid idx 136)]
      ;; Cliff wall bordering the ramp
      [(and (>= proj -1.5) (<= proj 1.5) (> lat 2.0) (<= lat 18.0))
       (bytes-set! pgrid idx 0)
       (bytes-set! bgrid idx 0)
       (bytes-set! hgrid idx 136)]
      ;; Beyond the cliff is low-ground natural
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
;; Section 1 & 2: P0-2 Protoss SimCity Open-Plateau Spine, Corridor & >= 2.0t Gap
;; =============================================================================
(printf "[1/3] Testing P0-2 Protoss SimCity spine anchoring, Robo/Twilight flank exclusion & >= 2.0t egress...\n")

(define 4-quad-scenarios
  ;; (name bx by nx ny rx ry mdx mdy)
  (list (list 'SW 28.5 28.5 64.5 28.5 42.5 28.5 -1.0  0.0)
        (list 'SE 98.5 28.5 62.5 28.5 84.5 28.5  1.0  0.0)
        (list 'NE 98.5 98.5 62.5 98.5 84.5 98.5  1.0  0.0)
        (list 'NW 28.5 98.5 64.5 98.5 42.5 98.5 -1.0  0.0)))

(for ([sc (in-list 4-quad-scenarios)])
  (match-define (list cname bx by nx ny rx ry mdx mdy) sc)
  (define mgrids (make-synthetic-plateau-grids bx by nx ny rx ry))
  (define mps (mk-mineral-arc bx by mdx mdy))
  (define sign-x (if (> nx bx) 1.0 -1.0))
  ;; Initial main-ramp wall ONLY (exact Loop 93 post-skip-pre-gw1-dup-pylon state!):
  ;; Nexus + ramp-wall Pylon (inside ramp lip) + ramp-wall Gateway + CyberCore!
  (define ramp-pylon-x (- rx (* 3.5 sign-x)))
  (define ramp-pylon-y (+ ry 2.0))
  (define init-bldgs
    (list (hash 'id 1 'type 'nexus            'x bx 'y by)
          (hash 'id 2 'type 'pylon            'x ramp-pylon-x 'y ramp-pylon-y)
          (hash 'id 3 'type 'gateway          'x (- rx (* 2.0 sign-x)) 'y (- ry 2.0))
          (hash 'id 4 'type 'cybernetics-core 'x (- rx (* 2.0 sign-x)) 'y (+ ry 3.5))))
  ;; 1a. Pylon #2 MUST anchor in the open main plateau (NOT cling to ramp-wall Pylon via lone-artosis-pair!)
  (define-values (p2x p2y)
    (solve-pro-simcity-layout-placement 'pylon 'Protoss bx by nx ny
                                        #:enemy-x 96.0 #:enemy-y 96.0
                                        #:ally-bldgs init-bldgs
                                        #:mineral-patches mps
                                        #:map-grids mgrids))
  (define p2-dist-ramp (dist2d p2x p2y rx ry))
  (define p2-dist-corr (point-to-segment-dist2d p2x p2y bx by rx ry))
  (define p2-gap (min-edge-gap-to-bldgs 'pylon p2x p2y init-bldgs))
  (check! (and (> p2-dist-ramp 7.0)
               (>= p2-dist-corr 2.95)
               (>= p2-gap 1.99))
          (format "P0-2a[~a] Pylon #2 must anchor in open plateau away from ramp & corridor with >=2.0t gap: pt=(~a,~a) dramp=~a dcorr=~a gap=~a"
                  cname p2x p2y p2-dist-ramp p2-dist-corr p2-gap))

  ;; 1b. Sequential buildout: Pylon #2 -> Robo -> Twilight -> Pylon #3 -> Gateway #2 -> Gateway #3
  (define cur-bldgs (cons (hash 'id 5 'type 'pylon 'x p2x 'y p2y) init-bldgs))
  (define next-id 6)
  (for ([btype (in-list '(robotics-facility twilight-council pylon gateway gateway))])
    (define-values (px py)
      (solve-pro-simcity-layout-placement btype 'Protoss bx by nx ny
                                          #:enemy-x 96.0 #:enemy-y 96.0
                                          #:ally-bldgs cur-bldgs
                                          #:mineral-patches mps
                                          #:map-grids mgrids))
    (define d-corr (point-to-segment-dist2d px py bx by rx ry))
    (define d-main (dist2d px py bx by))
    (define d-nat (dist2d px py nx ny))
    (define gap (min-edge-gap-to-bldgs btype px py cur-bldgs))
    ;; RoboticsFacility and TwilightCouncil MUST NEVER route into natural flank/choke wedging!
    (when (memq btype '(robotics-facility twilight-council))
      (check! (and (< d-main d-nat)
                   (>= gap 1.99)
                   (>= d-corr 2.95))
              (format "P0-2b[~a] ~a must stay in open main plateau (never natural 1.0t flank) with >=2.0t gap & >=3.0t corridor: pt=(~a,~a) dmain=~a dnat=~a gap=~a dcorr=~a"
                      cname btype px py d-main d-nat gap d-corr)))
    ;; Pylon #3 must keep >= 2.0t gap & >= 3.0t corridor
    (when (eq? btype 'pylon)
      (check! (and (>= gap 1.99) (>= d-corr 2.95))
              (format "P0-2c[~a] Pylon #3 must maintain >=2.0t gap & >=3.0t corridor: pt=(~a,~a) gap=~a dcorr=~a"
                      cname px py gap d-corr)))
    ;; Main gateways must never bisect main Nexus-to-ramp corridor
    (when (eq? btype 'gateway)
      (check! (>= d-corr 2.95)
              (format "P0-2d[~a] Gateway must stay >=3.0t off Nexus-to-ramp corridor: pt=(~a,~a) dcorr=~a"
                      cname px py d-corr)))
    (set! cur-bldgs (cons (hash 'id next-id 'type btype 'x px 'y py) cur-bldgs))
    (set! next-id (add1 next-id))))

;; =============================================================================
;; Section 3: P0-2 Live 14-Spawn SC2 Competition Map Pool Protoss SimCity Audit
;; =============================================================================
(printf "[2/3] Auditing P0-2 Protoss SimCity across live SC2 Competition map spawns...\n")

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
  (define spawn-pass 0)
  (define spawn-total 0)
  (for ([m (in-list maps)])
    (define mname (hash-ref m 'name "map"))
    (define w (hash-ref m 'w))
    (define h (hash-ref m 'h))
    (define pgrid (hex->bytes (hash-ref m 'walk)))
    (define bgrid (hex->bytes (hash-ref m 'place)))
    (define hgrid (hex->bytes (hash-ref m 'height)))
    (define mgrids (make-bytes-grids w h pgrid bgrid hgrid))
    (for ([sp (in-list (hash-ref m 'spawns))]
          [sidx (in-naturals)])
      (define bx (exact->inexact (hash-ref sp 'bx)))
      (define by (exact->inexact (hash-ref sp 'by)))
      (define nx (exact->inexact (hash-ref sp 'nx)))
      (define ny (exact->inexact (hash-ref sp 'ny)))
      (define ex (exact->inexact (hash-ref sp 'ex)))
      (define ey (exact->inexact (hash-ref sp 'ey)))
      (define rgeom (find-main-ramp-geometry bx by nx ny mgrids))
      (define rx (exact->inexact (hash-ref rgeom 'ramp-x)))
      (define ry (exact->inexact (hash-ref rgeom 'ramp-y)))
      ;; Place real PvP main-ramp wall first, then test SimCity buildout!
      (define wall (solve-protoss-matchup-wall bx by nx ny 'Protoss #:map-grids mgrids #:enemy-x ex #:enemy-y ey))
      (define w-pyl (hash-ref wall 'pylon #f))
      (define w-gw  (hash-ref wall 'slot-1 #f))
      (define w-cyb (hash-ref wall 'slot-2 #f))
      (when (and (pair? w-pyl) (pair? w-gw) (pair? w-cyb))
        (set! spawn-total (add1 spawn-total))
        (define init-b
          (list (hash 'id 1 'type 'nexus            'x bx 'y by)
                (hash 'id 2 'type 'pylon            'x (car w-pyl) 'y (cdr w-pyl))
                (hash 'id 3 'type 'gateway          'x (car w-gw)  'y (cdr w-gw))
                (hash 'id 4 'type 'cybernetics-core 'x (car w-cyb) 'y (cdr w-cyb))))
        (define-values (p2x p2y)
          (solve-pro-simcity-layout-placement 'pylon 'Protoss bx by nx ny
                                              #:enemy-x ex #:enemy-y ey
                                              #:ally-bldgs init-b #:map-grids mgrids))
        ;; With PvP confirmed, plan the expansion field even before the
        ;; Nexus starts. Include both mineral lines and all reserved pads.
        (define (resources kind)
          (for/list ([pt (in-list (hash-ref m kind))] [id (in-naturals 500)])
            (hash 'id id 'x (car pt) 'y (cadr pt) 'mineral-contents 1500)))
        (define-values (px py)
          (solve-pro-simcity-layout-placement
           'pylon 'Protoss bx by nx ny #:enemy-x ex #:enemy-y ey
           #:ally-bldgs init-b #:map-grids mgrids #:enemy-race 'Protoss
           #:mineral-patches (resources 'minerals) #:geysers (resources 'geysers)
           #:expansion-pads (hash-ref m 'pads)))
        (check! (and px py (<= 5.5 (dist2d px py nx ny) SC2-NEXUS-FAST-WARP-RADIUS)
                     (not (placement-point-overlaps-expansion-pad? px py (hash-ref m 'pads))))
                (format "~a spawn ~a natural Pylon (~a, ~a) must support fast warps" mname sidx px py))
        (define b-after-p2 (cons (hash 'id 5 'type 'pylon 'x p2x 'y p2y) init-b))
        (define-values (rbx rby)
          (solve-pro-simcity-layout-placement 'robotics-facility 'Protoss bx by nx ny
                                              #:enemy-x ex #:enemy-y ey
                                              #:ally-bldgs b-after-p2 #:map-grids mgrids))
        (define b-after-rb (cons (hash 'id 6 'type 'robotics-facility 'x rbx 'y rby) b-after-p2))
        (define-values (tcx tcy)
          (solve-pro-simcity-layout-placement 'twilight-council 'Protoss bx by nx ny
                                              #:enemy-x ex #:enemy-y ey
                                              #:ally-bldgs b-after-rb #:map-grids mgrids))
        (define (h-at x y)
          (define ix (max 0 (min (sub1 w) (exact-floor x))))
          (define iy (max 0 (min (sub1 h) (exact-floor y))))
          (bytes-ref hgrid (+ ix (* iy w))))
        (define main-h (h-at bx by))
        (define (on-main-hg? x y) (<= (abs (- (h-at x y) main-h)) 1))
        (define p2-ok? (and (on-main-hg? p2x p2y)
                            (>= (min-edge-gap-to-bldgs 'pylon p2x p2y init-b) 1.99)
                            (>= (point-to-segment-dist2d p2x p2y bx by rx ry) 2.95)))
        (define rb-ok? (and (on-main-hg? rbx rby)
                            (>= (min-edge-gap-to-bldgs 'robotics-facility rbx rby b-after-p2) 1.99)
                            (>= (point-to-segment-dist2d rbx rby bx by rx ry) 2.95)))
        (define tc-ok? (and (on-main-hg? tcx tcy)
                            (>= (min-edge-gap-to-bldgs 'twilight-council tcx tcy b-after-rb) 1.99)
                            (>= (point-to-segment-dist2d tcx tcy bx by rx ry) 2.95)))
        (when (and p2-ok? rb-ok? tc-ok?)
          (set! spawn-pass (add1 spawn-pass)))
        (check! (and p2-ok? rb-ok? tc-ok?)
                (format "P0-2-live[~a#sp~a] p2=(~a,~a ok=~a gap=~a corr=~a) robo=(~a,~a ok=~a gap=~a corr=~a) twi=(~a,~a ok=~a gap=~a corr=~a)"
                        mname sidx
                        p2x p2y p2-ok? (min-edge-gap-to-bldgs 'pylon p2x p2y init-b) (point-to-segment-dist2d p2x p2y bx by rx ry)
                        rbx rby rb-ok? (min-edge-gap-to-bldgs 'robotics-facility rbx rby b-after-p2) (point-to-segment-dist2d rbx rby bx by rx ry)
                        tcx tcy tc-ok? (min-edge-gap-to-bldgs 'twilight-council tcx tcy b-after-rb) (point-to-segment-dist2d tcx tcy bx by rx ry))))))
  (printf "  Live SC2 map pool Protoss SimCity Immortal-safe audit: ~a/~a spawns PASS\n" spawn-pass spawn-total)
  (check! (and (> spawn-total 0) (= spawn-pass spawn-total))
          (format "P0-2-live-pool must pass 100%% of spawns (~a/~a)" spawn-pass spawn-total)))

;; =============================================================================
;; Section 4: P1-1a OWM 1-Base Unseen/Army Cap & Unverified Sight-Cliff Protection
;; =============================================================================
(printf "[3/3] Testing P1-1a OWM 1-base unseen/arm envelope & unverified sight-cliff guard...\n")

(define (mk-owm-obs frame erace our-race ally-u enemy-b enemy-u
                    #:terrain-height-fn [thfn #f]
                    #:pad-elevations [pelev #f])
  (define base
    (hasheq 'frame frame
            'enemy-race erace
            'our-race our-race
            'base-x 32.0 'base-y 32.0
            'natural-x 54.0 'natural-y 36.0
            'enemy-x 160.0 'enemy-y 160.0
            'enemy-exp-x 140.0 'enemy-exp-y 144.0
            'enemy-third-x 122.0 'enemy-third-y 150.0
            'enemy-fourth-x 106.0 'enemy-fourth-y 156.0
            'ally-units ally-u
            'enemy-buildings enemy-b
            'enemy-units enemy-u))
  (define b1 (if thfn (hash-set base 'terrain-height-fn thfn) base))
  (if pelev (hash-set b1 'pad-elevations pelev) b1))

;; 4a. Unverified ground sight-cliff check (ground Stalker 7.0t from enemy natural, NO pad-z):
;;     MUST NOT flip stopped-expanding?=#t, collapse eff-bases 2->1, or spike arm to 1405!
(let* ([owm (make-opponent-world-model 'Terran)]
       [t-bldgs (list (hasheq 'id 101 'type 'orbital-command 'x 160.0 'y 160.0 'hp 1500 'build-progress 1.0)
                      (hasheq 'id 102 'type 'barracks        'x 152.0 'y 154.0 'hp 1000 'build-progress 1.0)
                      (hasheq 'id 103 'type 'barracks        'x 150.0 'y 156.0 'hp 1000 'build-progress 1.0))]
       [marines (for/list ([i (in-range 7)])
                  (hasheq 'id (+ 200 i) 'type 'marine 'x 148.0 'y (+ 150.0 (* 0.4 i)) 'hp 45 'max-hp 45))]
       ;; Ground unit passing 7.0t away from enemy natural (140, 144) without verified elevation
       [ground-passby (list (hasheq 'id 1 'type 'stalker 'x 133.0 'y 144.0 'hp 80 'shield 80))]
       [_ (step-opponent-world-model! owm (mk-owm-obs 5376 'Terran 'Protoss '() t-bldgs marines))]
       [s-260 (step-opponent-world-model! owm (mk-owm-obs 5824 'Terran 'Protoss ground-passby t-bldgs marines))]
       [unseen-m (opponent-world-summary-unaccounted-minerals s-260)]
       [arm-v (opponent-world-summary-believed-total-army-value s-260)]
       [est-b (owm-estimated-enemy-bases s-260)])
  (check! (and (not (opponent-world-summary-stopped-expanding? s-260))
               (>= est-b 2)
               (< unseen-m 1200)
               (< arm-v 950))
          (format "P1-1a(4a) Unverified 7.0t ground passby must NOT collapse b=1/1 or spike arm: stop=~a est-b=~a unseen=~aM arm=~a"
                  (opponent-world-summary-stopped-expanding? s-260) est-b unseen-m arm-v)))

;; 4b. Confirmed 1-base Terran at 6:00 (f=8064, 3 Rax + 1 Factory, 4 Marines, 0 gases) AND
;;     confirmed 1-base 2-gas Terran at 5:20 (f=7168, 2 Rax + 1 Factory + 1 Starport, 0 seen units):
;;     unseen-min MUST stay <= 1350M (never 2603M!) and arm MUST stay <= 1350 (never 1694..1892!).
(let* ([owm1 (make-opponent-world-model 'Terran)]
       [t-bldgs-6m (list (hasheq 'id 301 'type 'orbital-command 'x 160.0 'y 160.0 'hp 1500 'build-progress 1.0)
                         (hasheq 'id 302 'type 'barracks        'x 152.0 'y 154.0 'hp 1000 'build-progress 1.0)
                         (hasheq 'id 303 'type 'barracks        'x 150.0 'y 156.0 'hp 1000 'build-progress 1.0)
                         (hasheq 'id 304 'type 'barracks        'x 148.0 'y 158.0 'hp 1000 'build-progress 1.0)
                         (hasheq 'id 305 'type 'factory         'x 155.0 'y 152.0 'hp 1250 'build-progress 1.0))]
       [marines4 (for/list ([i (in-range 4)])
                   (hasheq 'id (+ 350 i) 'type 'marine 'x 148.0 'y (+ 150.0 (* 0.4 i)) 'hp 45 'max-hp 45))]
       [s-6m (step-opponent-world-model! owm1 (mk-owm-obs 8064 'Terran 'Protoss '() t-bldgs-6m marines4))]
       [u-6m (opponent-world-summary-unaccounted-minerals s-6m)]
       [a-6m (opponent-world-summary-believed-total-army-value s-6m)])
  (check! (and (opponent-world-summary-stopped-expanding? s-6m)
               (<= u-6m 1200)
               (<= a-6m 1350))
          (format "P1-1a(4b1) 1-base 3-Rax+Fac at 6:00 must cap unseen<=1200M & arm<=1350 (not 2603M/1694): stop=~a unseen=~aM arm=~a"
                  (opponent-world-summary-stopped-expanding? s-6m) u-6m a-6m)))

(let* ([owm2 (make-opponent-world-model 'Terran)]
       [t-111 (list (hasheq 'id 401 'type 'orbital-command 'x 160.0 'y 160.0 'hp 1500 'build-progress 1.0)
                    (hasheq 'id 402 'type 'refinery        'x 165.0 'y 155.0 'hp 500  'build-progress 1.0)
                    (hasheq 'id 403 'type 'refinery        'x 155.0 'y 165.0 'hp 500  'build-progress 1.0)
                    (hasheq 'id 404 'type 'barracks        'x 152.0 'y 154.0 'hp 1000 'build-progress 1.0)
                    (hasheq 'id 405 'type 'barracks        'x 150.0 'y 156.0 'hp 1000 'build-progress 1.0)
                    (hasheq 'id 406 'type 'factory         'x 155.0 'y 152.0 'hp 1250 'build-progress 1.0)
                    (hasheq 'id 407 'type 'starport        'x 158.0 'y 150.0 'hp 1300 'build-progress 1.0))]
       [s-111 (step-opponent-world-model! owm2 (mk-owm-obs 7168 'Terran 'Terran '() t-111 '()))]
       [u-111 (opponent-world-summary-unaccounted-minerals s-111)]
       [a-111 (opponent-world-summary-believed-total-army-value s-111)])
  (check! (and (opponent-world-summary-stopped-expanding? s-111)
               (<= u-111 1350)
               (<= a-111 1350)
               (>= a-111 650))
          (format "P1-1a(4b2) 1-base 1-1-1 2-gas at 5:20 must keep unseen<=1350M & arm in [650,1350] (not 1892): stop=~a unseen=~aM arm=~a"
                  (opponent-world-summary-stopped-expanding? s-111) u-111 a-111)))

;; 4c. Positive guards: flying scout clearing empty natural on 1-base 2-gas Protoss at 3:20 (4480f)
;;     STILL triggers stopped-expanding?=#t and believed-total-army-supply >= 12!
(let* ([owm3 (make-opponent-world-model 'Protoss)]
       [p-1b (list (hasheq 'id 501 'type 'nexus       'x 160.0 'y 160.0 'hp 2000 'build-progress 1.0)
                   (hasheq 'id 502 'type 'assimilator 'x 156.0 'y 162.0 'hp 900  'build-progress 1.0 'vespene-contents 1850)
                   (hasheq 'id 503 'type 'assimilator 'x 162.0 'y 156.0 'hp 900  'build-progress 1.0 'vespene-contents 1850))]
       [flyer (list (hasheq 'id 9 'type 'observer 'x 140.0 'y 144.0 'hp 40 'flying? #t))]
       [stalker1 (list (hasheq 'id 550 'type 'stalker 'x 152.0 'y 152.0 'hp 160))]
       [s-p1b (step-opponent-world-model! owm3 (mk-owm-obs 4480 'Protoss 'Terran flyer p-1b stalker1))])
  (check! (and (opponent-world-summary-stopped-expanding? s-p1b)
               (>= (opponent-world-summary-believed-total-army-supply s-p1b) 12))
          (format "P1-1a(4c) Flyer-verified 1-base 2-gas Protoss @3:20 must keep stopped-expanding?=#t & sup>=12: stop=~a sup=~a"
                  (opponent-world-summary-stopped-expanding? s-p1b)
                  (opponent-world-summary-believed-total-army-supply s-p1b))))

;; 4d. Happy-path matchup deadlines preserve realistic ladder variance & l91-2c contracts
(check! (and (= (happy-path-expected-bases 'Protoss (exact-round (* 160 22.4)) 'Protoss) 1)
             (= (happy-path-expected-bases 'Protoss (exact-round (* 205 22.4)) 'Protoss) 2)
             (= (happy-path-expected-bases 'Zerg    (exact-round (* 270 22.4)) 'Protoss) 3)
             (= (happy-path-expected-bases 'Zerg    (exact-round (* 65 22.4))  'Terran)  1)
             (= (happy-path-expected-bases 'Terran  (exact-round (* 115 22.4)) 'Zerg)    1))
        "P1-1a(4d) happy-path-expected-bases preserves PvP/PvZ pro-curve contracts with realistic ladder variance")

;; 4e. Elevation-verified ground unit at same elevation clears empty pad; low-ground unit does NOT
(let* ([owm4 (make-opponent-world-model 'Terran)]
       [t-main (list (hasheq 'id 601 'type 'command-center 'x 160.0 'y 160.0 'hp 1500 'build-progress 1.0))]
       [elevs (hasheq 'enemy-natural 12.0)]
       [low-gnd (list (hasheq 'id 11 'type 'marine 'x 136.0 'y 144.0 'z 8.0 'flying? #f))]
       [hi-gnd  (list (hasheq 'id 12 'type 'marine 'x 136.0 'y 144.0 'z 12.0 'flying? #f))]
       [s-low (step-opponent-world-model! owm4 (mk-owm-obs 4480 'Terran 'Protoss low-gnd t-main '() #:pad-elevations elevs))]
       [s-hi  (step-opponent-world-model! owm4 (mk-owm-obs 4500 'Terran 'Protoss hi-gnd  t-main '() #:pad-elevations elevs))])
  (check! (and (not (opponent-world-summary-stopped-expanding? s-low))
               (opponent-world-summary-stopped-expanding? s-hi))
          (format "P1-1a(4e) Low-ground unit must NOT clear high-ground nat while same-elev ground unit DOES: low=~a hi=~a"
                  (opponent-world-summary-stopped-expanding? s-low)
                  (opponent-world-summary-stopped-expanding? s-hi))))

(printf "\n=== l94-p0-simcity-and-owm-tests: ~a/~a passed (~a failed) ===\n"
        pass-cnt (+ pass-cnt fail-cnt) fail-cnt)
(when (> fail-cnt 0) (exit 1))
