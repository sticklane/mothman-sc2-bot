#lang racket/base

;; =============================================================================
;; Loop 94C Unit Tests (Lane 2):
;;   1. OWM Multi-Base (`eff-bases = 2, 3+`) Standing-Army Conservation Caps,
;;      Corroborated-Production Bounds & Non-Double-Counting of Visible Armies.
;;   2. Terran SimCity `>= 2.0t` Tank-Safe Egress Clearance & Ramp-Corridor
;;      Protection across 4-Quadrant Synthetic Grids + All 14 Live SC2 Spawns.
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

(define (make-synthetic-plateau-grids bx by nx ny rx ry)
  (define w 128)
  (define h 128)
  (define n (* w h))
  (define pgrid (make-bytes n 1))
  (define bgrid (make-bytes n 1))
  (define hgrid (make-bytes n 112))
  (define min-x (max 4 (exact-floor (- bx 20.0))))
  (define max-x (min (- w 4) (exact-floor (+ bx 20.0))))
  (define min-y (max 4 (exact-floor (- by 20.0))))
  (define max-y (min (- h 4) (exact-floor (+ by 20.0))))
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

(define (mk-owm-obs frame erace our-race ally-u enemy-b enemy-u #:dead-tags [dead-tags '()])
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
          'enemy-units enemy-u
          'dead-unit-tags dead-tags))

;; =============================================================================
;; Section 1: OWM Multi-Base (`eff-bases = 2, 3+`) Conservation Caps & Non-Double-Count
;; =============================================================================
(printf "[1/3] Testing OWM 2-base/3-base unseen standing-army caps & non-double-counting...\n")

;; 1a. 2-base Zerg at 6:00 (f=8064) & 7:00 (f=9408) with visible Ravager/Roach/Queen army:
;;     unseen-min must NOT explode to 2539M/1668M, and believed-total-army-value must NOT double-count visible units!
(let* ([owm (make-opponent-world-model 'Zerg)]
       [z-bldgs (list (hasheq 'id 101 'type 'lair       'x 160.0 'y 160.0 'hp 2000 'build-progress 1.0)
                      (hasheq 'id 102 'type 'hatchery   'x 140.0 'y 144.0 'hp 1500 'build-progress 1.0)
                      (hasheq 'id 103 'type 'extractor  'x 164.0 'y 156.0 'hp 500  'build-progress 1.0)
                      (hasheq 'id 104 'type 'extractor  'x 156.0 'y 164.0 'hp 500  'build-progress 1.0))]
       [flyer-3rd (list (hasheq 'id 1 'type 'medivac 'x 122.0 'y 150.0 'hp 150 'flying? #t))]
       [z-army-6m (append (list (hasheq 'id 201 'type 'queen 'x 142.0 'y 144.0 'hp 175)
                                (hasheq 'id 202 'type 'queen 'x 143.0 'y 144.0 'hp 175))
                          (for/list ([i (in-range 5)])
                            (hasheq 'id (+ 210 i) 'type 'ravager 'x 136.0 'y (+ 140.0 (* 0.5 i)) 'hp 120)))]
       [z-army-7m (append (list (hasheq 'id 201 'type 'queen 'x 142.0 'y 144.0 'hp 175)
                                (hasheq 'id 202 'type 'queen 'x 143.0 'y 144.0 'hp 175))
                          (for/list ([i (in-range 3)])
                            (hasheq 'id (+ 210 i) 'type 'ravager 'x 136.0 'y (+ 140.0 (* 0.5 i)) 'hp 120))
                          (for/list ([i (in-range 7)])
                            (hasheq 'id (+ 220 i) 'type 'roach 'x 134.0 'y (+ 140.0 (* 0.5 i)) 'hp 145)))]
       [_ (step-opponent-world-model! owm (mk-owm-obs 3584 'Zerg 'Terran '() z-bldgs '()))]
       [s-6m (step-opponent-world-model! owm (mk-owm-obs 8064 'Zerg 'Terran flyer-3rd z-bldgs z-army-6m))]
       [snap-6m (owm-belief-telemetry-snapshot owm #f 8064)]
       [fog (step-opponent-world-model! owm (mk-owm-obs 9408 'Zerg 'Terran flyer-3rd z-bldgs z-army-7m))]
       [fog-snap (owm-belief-telemetry-snapshot owm #f 9408)]
       [s-7m (step-opponent-world-model!
              owm (mk-owm-obs 9412 'Zerg 'Terran flyer-3rd z-bldgs z-army-7m
                              #:dead-tags '(213 214)))]
       [snap-7m (owm-belief-telemetry-snapshot owm #f 9412)])
  ;; Two Ravagers left vision. Until their deaths are reported all five
  ;; count toward known army value, leaving no room for extra inferred units.
  (check! (and (= (hash-ref (opponent-world-summary-known-unit-counts fog) 'ravager) 5)
               (<= (opponent-world-summary-unaccounted-minerals fog) 1000)
               (= (opponent-world-summary-believed-total-army-value fog)
                  (opponent-world-summary-known-army-value fog))
               (<= (hash-ref fog-snap 'believed-army-val)
                   (opponent-world-summary-known-army-value fog)))
          "1a Fogged Ravagers remain in the observed army exactly once")
  (check! (and (= (hash-ref (opponent-world-summary-known-unit-counts s-7m) 'ravager) 3)
               (= (- (opponent-world-summary-known-army-value fog)
                     (opponent-world-summary-known-army-value s-7m))
                  500)) ; physics: two Ravagers at 100M + 1.5 * 100G each
          "1a Confirmed deaths remove exactly two Ravagers including their Roach costs")
  (check! (and (<= (opponent-world-summary-unaccounted-minerals s-6m) 1150)
               (<= (opponent-world-summary-believed-total-army-value s-6m) 1900)
               (<= (hash-ref snap-6m 'believed-army-val)
                   (opponent-world-summary-believed-total-army-value s-6m)))
          (format "1a(6m) 2-base Zerg @6:00 must cap unseen<=1150M & arm<=1900 (not 2539M/1947): unM=~a armVal=~a unw=~a"
                  (opponent-world-summary-unaccounted-minerals s-6m)
                  (opponent-world-summary-believed-total-army-value s-6m)
                  (hash-ref snap-6m 'believed-army-val)))
  (check! (and (<= (opponent-world-summary-unaccounted-minerals s-7m) 1000)
               (<= (opponent-world-summary-believed-total-army-value s-7m) 2250)
               (<= (hash-ref snap-7m 'believed-army-val)
                   (opponent-world-summary-believed-total-army-value s-7m)))
          (format "1a(7m) 2-base Zerg @7:00 with visible army must cap unseen<=1000M & arm<=2250 (not 1668M/3071): unM=~a armVal=~a unw=~a"
                  (opponent-world-summary-unaccounted-minerals s-7m)
                  (opponent-world-summary-believed-total-army-value s-7m)
                  (hash-ref snap-7m 'believed-army-val))))

;; 1b. 2-base Terran at 5:40 (f=7616, empty-3rd flyby < 6:30, 5 prod bldgs, 7 Marines seen) &
;;     3-base Terran at 7:40 (f=10304, 22 Marines seen):
;;     must NOT spike unseen to 1262M..2108M or double-count visible Marines!
(let* ([owm (make-opponent-world-model 'Terran)]
       [t-bldgs (list (hasheq 'id 301 'type 'orbital-command 'x 160.0 'y 160.0 'hp 1500 'build-progress 1.0)
                      (hasheq 'id 302 'type 'orbital-command 'x 140.0 'y 144.0 'hp 1500 'build-progress 1.0)
                      (hasheq 'id 303 'type 'barracks        'x 152.0 'y 152.0 'hp 1000 'build-progress 1.0)
                      (hasheq 'id 304 'type 'barracks        'x 150.0 'y 152.0 'hp 1000 'build-progress 1.0)
                      (hasheq 'id 305 'type 'barracks        'x 148.0 'y 152.0 'hp 1000 'build-progress 1.0)
                      (hasheq 'id 306 'type 'factory         'x 154.0 'y 150.0 'hp 1250 'build-progress 1.0)
                      (hasheq 'id 307 'type 'starport        'x 156.0 'y 148.0 'hp 1300 'build-progress 1.0))]
       [ov-3rd (list (hasheq 'id 2 'type 'overlord 'x 122.0 'y 150.0 'hp 200 'flying? #t))]
       [marines-7 (for/list ([i (in-range 7)])
                    (hasheq 'id (+ 400 i) 'type 'marine 'x 135.0 'y (+ 140.0 (* 0.4 i)) 'hp 45))]
       [marines-22 (for/list ([i (in-range 22)])
                     (hasheq 'id (+ 400 i) 'type 'marine 'x 135.0 'y (+ 140.0 (* 0.4 i)) 'hp 45))]
       [_ (step-opponent-world-model! owm (mk-owm-obs 4928 'Terran 'Zerg '() t-bldgs marines-7))]
       [s-540 (step-opponent-world-model! owm (mk-owm-obs 7616 'Terran 'Zerg ov-3rd t-bldgs marines-7))]
       [snap-540 (owm-belief-telemetry-snapshot owm #f 7616)]
       [s-740 (step-opponent-world-model! owm (mk-owm-obs 10304 'Terran 'Zerg '() t-bldgs marines-22))]
       [snap-740 (owm-belief-telemetry-snapshot owm #f 10304)])
  (check! (and (<= (opponent-world-summary-unaccounted-minerals s-540) 1250)
               (<= (hash-ref snap-540 'believed-army-val) 1050))
          (format "1b(5:40) 2-base Terran empty-3rd flyby <6:30 must stay bounded (not 1262M/1017+): unM=~a armVal=~a unw=~a"
                  (opponent-world-summary-unaccounted-minerals s-540)
                  (opponent-world-summary-believed-total-army-value s-540)
                  (hash-ref snap-540 'believed-army-val)))
  (check! (and (<= (opponent-world-summary-unaccounted-minerals s-740) 1900)
               (<= (opponent-world-summary-believed-total-army-value s-740) 2350))
          (format "1b(7:40) 2/3-base Terran w/ 22 Marines seen must cap unseen<=1900M & not double-count: unM=~a armVal=~a unw=~a"
                  (opponent-world-summary-unaccounted-minerals s-740)
                  (opponent-world-summary-believed-total-army-value s-740)
                  (hash-ref snap-740 'believed-army-val))))

;; 1c. Positive guards: (i) zero-seen-units 2-base 6-Gate all-in still reports strong fog threat (>= 1400);
;;     (ii) 4-base late-game enemy at 10:00 (13440f) still scales >= 2500 (not clamped to 2-base!).
(let* ([owm-allin (make-opponent-world-model 'Protoss)]
       [six-gates (list (hasheq 'id 501 'type 'nexus   'x 160.0 'y 160.0 'build-progress 1.0)
                        (hasheq 'id 502 'type 'nexus   'x 140.0 'y 144.0 'build-progress 1.0)
                        (hasheq 'id 503 'type 'gateway 'x 155.0 'y 155.0 'build-progress 1.0)
                        (hasheq 'id 504 'type 'gateway 'x 153.0 'y 155.0 'build-progress 1.0)
                        (hasheq 'id 505 'type 'gateway 'x 151.0 'y 155.0 'build-progress 1.0)
                        (hasheq 'id 506 'type 'gateway 'x 149.0 'y 155.0 'build-progress 1.0)
                        (hasheq 'id 507 'type 'gateway 'x 147.0 'y 155.0 'build-progress 1.0)
                        (hasheq 'id 508 'type 'gateway 'x 145.0 'y 155.0 'build-progress 1.0))]
       [s-allin (step-opponent-world-model! owm-allin (mk-owm-obs 7980 'Protoss 'Zerg '() six-gates '()))]
       [owm-late (make-opponent-world-model 'Terran)]
       [four-ccs (list (hasheq 'id 601 'type 'orbital-command 'x 160.0 'y 160.0 'build-progress 1.0)
                       (hasheq 'id 602 'type 'orbital-command 'x 140.0 'y 144.0 'build-progress 1.0)
                       (hasheq 'id 603 'type 'orbital-command 'x 122.0 'y 150.0 'build-progress 1.0)
                       (hasheq 'id 604 'type 'command-center  'x 106.0 'y 156.0 'build-progress 1.0))]
       [s-late (step-opponent-world-model! owm-late (mk-owm-obs 13440 'Terran 'Protoss '() four-ccs '()))])
  (check! (and (opponent-world-summary-stopped-expanding? s-allin)
               (>= (opponent-world-summary-believed-total-army-value s-allin) 1400))
          (format "1c(i) 2-base 6-Gate all-in under fog must keep strong threat >=1400: stop=~a arm=~a"
                  (opponent-world-summary-stopped-expanding? s-allin)
                  (opponent-world-summary-believed-total-army-value s-allin)))
  (check! (>= (opponent-world-summary-believed-total-army-value s-late) 2500)
          (format "1c(ii) 4-base enemy @10:00 under fog must scale >=2500: arm=~a unM=~a"
                  (opponent-world-summary-believed-total-army-value s-late)
                  (opponent-world-summary-unaccounted-minerals s-late)))
  (define owm-fog-z (make-opponent-world-model 'Zerg))
  (define s-fog-z
    (step-opponent-world-model!
     owm-fog-z
     (mk-owm-obs 9000 'Zerg 'Terran '()
                 (list (hasheq 'id 650 'type 'spawning-pool 'x 158.0 'y 158.0 'build-progress 1.0))
                 '())))
  (define owm-fog-t (make-opponent-world-model 'Terran))
  (define s-fog-t
    (step-opponent-world-model!
     owm-fog-t
     (mk-owm-obs 9000 'Terran 'Protoss '()
                 (list (hasheq 'id 651 'type 'command-center 'x 160.0 'y 160.0 'build-progress 1.0))
                 '())))
  (check! (and (>= (opponent-world-summary-believed-total-army-value s-fog-z) 2100)
               (>= (opponent-world-summary-believed-total-army-value s-fog-t) 2100))
          (format "1c(iii) Pure unscouted 0-known 3-base fog @6:42 must preserve >=2100 threat (w15-tac-3/5 parity): Z=~a T=~a"
                  (opponent-world-summary-believed-total-army-value s-fog-z)
                  (opponent-world-summary-believed-total-army-value s-fog-t))))

;; =============================================================================
;; Section 2: Terran SimCity >= 2.0t Tank-Safe Building Gaps (4 Quadrants)
;; =============================================================================
(printf "[2/3] Testing Terran SimCity >= 2.0t Tank-safe clearance & ramp-corridor protection (4 quadrants)...\n")

(define 4-quad-scenarios
  (list (list 'SW 28.5 28.5 64.5 28.5 42.5 28.5 -1.0  0.0)
        (list 'SE 98.5 28.5 62.5 28.5 84.5 28.5  1.0  0.0)
        (list 'NE 98.5 98.5 62.5 98.5 84.5 98.5  1.0  0.0)
        (list 'NW 28.5 98.5 64.5 98.5 42.5 98.5 -1.0  0.0)))

(for ([sc (in-list 4-quad-scenarios)])
  (match-define (list cname bx by nx ny rx ry mdx mdy) sc)
  (define mgrids (make-synthetic-plateau-grids bx by nx ny rx ry))
  (define mps (mk-mineral-arc bx by mdx mdy))
  (define wall (solve-terran-ramp-wall bx by nx ny #:map-grids mgrids))
  (define d1 (hash-ref wall 'depot-1))
  (define d2 (hash-ref wall 'depot-2))
  (define rb (hash-ref wall 'barracks))
  (define init-bldgs
    (list (hash 'id 1 'type 'orbital-command 'x bx       'y by)
          (hash 'id 2 'type 'supply-depot    'x (car d1) 'y (cdr d1))
          (hash 'id 3 'type 'supply-depot    'x (car d2) 'y (cdr d2))
          (hash 'id 4 'type 'barracks        'x (car rb) 'y (cdr rb))))
  (define cur-bldgs init-bldgs)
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
    (check! (and (>= gap 1.99) (>= d-corr 2.95))
            (format "2a[~a] Terran ~a must maintain >=2.0t Tank-safe gap & >=3.0t ramp corridor: pt=(~a,~a) gap=~a dcorr=~a"
                    cname btype px py gap d-corr))
    (set! cur-bldgs (cons (hash 'id next-id 'type btype 'x px 'y py) cur-bldgs))
    (set! next-id (add1 next-id))))

;; A new spawn estimate can move the inferred natural and proposed wall.
;; Two grounded Depots identify the previous Barracks slot. A single
;; Depot is insufficient evidence to override the corrected ramp.
(let* ([bx 28.5] [by 98.5] [nx 64.5] [ny 98.5]
       [grids (make-synthetic-plateau-grids bx by nx ny 42.5 98.5)]
       [wall (solve-terran-ramp-wall bx by nx ny #:map-grids grids)])
  (define (piece id key type)
    (define p (hash-ref wall key))
    (hash 'id id 'type type 'x (car p) 'y (cdr p)))
  (define d1 (piece 2 'depot-1 'supply-depot-lowered))
  (define d2 (piece 3 'depot-2 'supply-depot))
  (define (placement buildings)
    (define-values (x y)
      (solve-pro-simcity-layout-placement
       'barracks 'Terran bx by nx ny #:enemy-x 96.0 #:enemy-y 96.0
       #:ally-bldgs (cons (hash 'id 1 'type 'orbital-command 'x bx 'y by) buildings)
       #:map-grids grids))
    (cons x y))
  (check! (equal? (placement (list d1 d2)) (hash-ref wall 'barracks))
          "Two Depots retain the original slot for repairing the wall")
  (check! (not (equal? (placement (list d1)) (hash-ref wall 'barracks)))
          "One Depot cannot establish an old wall")
  (check! (equal? (placement (list d1 (piece 4 'barracks 'barracks-flying)))
                  (placement (list d1)))
          "A flying Barracks cannot establish an old wall"))

;; =============================================================================
;; Section 3: Live 14-Spawn Real SC2 Competition Map Pool Terran SimCity Audit
;; =============================================================================
(printf "[3/3] Auditing Terran SimCity Tank-safe >= 1.75t..2.0t clearance across 14 live SC2 spawns...\n")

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
    (define (h-at x y)
      (define ix (max 0 (min (sub1 w) (exact-floor x))))
      (define iy (max 0 (min (sub1 h) (exact-floor y))))
      (bytes-ref hgrid (+ ix (* iy w))))
    (for ([sp (in-list (hash-ref m 'spawns))]
          [sidx (in-naturals)])
      (define bx (exact->inexact (hash-ref sp 'bx)))
      (define by (exact->inexact (hash-ref sp 'by)))
      (define nx (exact->inexact (hash-ref sp 'nx)))
      (define ny (exact->inexact (hash-ref sp 'ny)))
      (define ex (exact->inexact (hash-ref sp 'ex)))
      (define ey (exact->inexact (hash-ref sp 'ey)))
      (define main-h (h-at bx by))
      (define wall (solve-terran-ramp-wall bx by nx ny #:map-grids mgrids))
      (define d1 (hash-ref wall 'depot-1 #f))
      (define d2 (hash-ref wall 'depot-2 #f))
      (define rb (hash-ref wall 'barracks #f))
      (when (and (pair? d1) (pair? d2) (pair? rb))
        (set! spawn-total (add1 spawn-total))
        (define cur-b
          (list (hash 'id 1 'type 'orbital-command 'x bx       'y by)
                (hash 'id 2 'type 'supply-depot    'x (car d1) 'y (cdr d1))
                (hash 'id 3 'type 'supply-depot    'x (car d2) 'y (cdr d2))
                (hash 'id 4 'type 'barracks        'x (car rb) 'y (cdr rb))))
        (define next-id 5)
        (define all-ok? #t)
        (define bad-info '())
        (for ([btype (in-list '(factory barracks starport barracks supply-depot))])
          (define-values (px py)
            (solve-pro-simcity-layout-placement btype 'Terran bx by nx ny
                                                #:enemy-x ex #:enemy-y ey
                                                #:ally-bldgs cur-b #:map-grids mgrids))
          (define gap (min-edge-gap-to-bldgs btype px py cur-b))
          (define d-corr (point-to-segment-dist2d px py bx by (car rb) (cdr rb)))
          (define on-hg? (<= (abs (- (h-at px py) main-h)) 1))
          (unless (and on-hg? (>= gap 1.74) (>= d-corr 2.95))
            (set! all-ok? #f)
            (set! bad-info (cons (list btype px py 'hg on-hg? 'gap gap 'corr d-corr) bad-info)))
          (set! cur-b (cons (hash 'id next-id 'type btype 'x px 'y py) cur-b))
          (set! next-id (add1 next-id)))
        (when all-ok? (set! spawn-pass (add1 spawn-pass)))
        (check! all-ok?
                (format "3-live[~a#sp~a] Terran SimCity Tank-safe audit failed: ~s" mname sidx bad-info)))))
  (printf "  Live SC2 map pool Terran SimCity Tank-safe audit: ~a/~a spawns PASS\n" spawn-pass spawn-total)
  (check! (and (> spawn-total 0) (= spawn-pass spawn-total))
          (format "3-live-pool must pass 100%% of spawns (~a/~a)" spawn-pass spawn-total)))

(printf "\n=== l94c-owm-and-simcity-tests: ~a/~a passed (~a failed) ===\n"
        pass-cnt (+ pass-cnt fail-cnt) fail-cnt)
(when (> fail-cnt 0) (exit 1))
