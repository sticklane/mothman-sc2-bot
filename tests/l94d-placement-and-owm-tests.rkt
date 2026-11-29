#lang racket/base

;; =============================================================================
;; Loop 94D Unit Tests (Lane 2):
;;   1. SimCity 1.25t intermediate fallback + egress-corridor preservation +
;;      4.5t main-ramp-wall exclusion (Terran + Protoss + 14 live SC2 spawns).
;;   2. OWM observed 2-base/3-base unseen tightening + destroyed-expansion
;;      anti-all-in-spike guard + pure unscouted 0-known fog preservation.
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

(define (make-compact-plateau-grids bx by nx ny rx ry [half-span 15.0])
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
;; Section 1: SimCity 1.25t Fallback, Egress Preservation & 4.5t Ramp Exclusion
;; =============================================================================
(printf "[1/3] Testing Terran & Protoss SimCity 1.25t fallback, egress corridor & 4.5t ramp-wall exclusion...\n")

;; 1a. Compact Terran main plateau (LeyLines/Magannatha style): sequential Factory/Starport/Barracks
;;     must stay > 4.5t from main-ramp wall Barracks/Depots, >= 1.25t gap, and >= 3.0t off TH->Ramp!
(let* ([bx 30.5] [by 30.5] [nx 64.5] [ny 30.5] [rx 42.5] [ry 30.5]
       [mgrids (make-compact-plateau-grids bx by nx ny rx ry 15.0)]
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
       #:ally-bldgs bldgs #:mineral-patches mps
       #:map-grids mgrids))
    (define eg (min-edge-gap-to-bldgs sym px py bldgs))
    (define corr-d (point-to-segment-dist2d px py bx by (car rb) (cdr rb)))
    (define min-ramp-d
      (for/fold ([best 999.0]) ([rp (in-list ramp-pts)])
        (min best (dist2d px py (car rp) (cdr rp)))))
    (check! (and (>= eg 1.24)
                 (>= corr-d 2.95)
                 (> min-ramp-d 4.5))
            (format "1a Compact Terran ~a at (~a,~a): gap=~a (>=1.25) corr=~a (>=3.0) rampDist=~a (>4.5)"
                    sym px py eg corr-d min-ramp-d))
    (set! bldgs (cons (hash 'id next-id 'type sym 'x px 'y py) bldgs))
    (set! next-id (add1 next-id))))

;; 1b. Compact Protoss main plateau (Persephone style): Gateway/Robo/Twilight after ramp wall
;;     must stay > 4.5t from main-ramp wall CyberCore/Gateway/Door, >= 0.90t gap, >= 3.0t off egress!
(let* ([bx 30.5] [by 30.5] [nx 64.5] [ny 30.5] [rx 42.5] [ry 30.5]
       [mgrids (make-compact-plateau-grids bx by nx ny rx ry 15.0)]
       [mps (mk-mineral-arc bx by -1.0 0.0)]
       [pwall (solve-protoss-matchup-wall bx by nx ny 'Protoss #:map-grids mgrids #:enemy-x 100.0 #:enemy-y 100.0)]
       [gw1 (hash-ref pwall 'slot-1)]
       [cyb (hash-ref pwall 'slot-2)]
       [pyl1 (hash-ref pwall 'pylon)]
       [ramp-wall-pts (list gw1 cyb)]
       [bldgs (list (hash 'id 1 'type 'nexus 'x bx 'y by)
                    (hash 'id 2 'type 'gateway 'x (car gw1) 'y (cdr gw1))
                    (hash 'id 3 'type 'cybernetics-core 'x (car cyb) 'y (cdr cyb))
                    (hash 'id 4 'type 'pylon 'x (car pyl1) 'y (cdr pyl1)))]
       [next-id 5])
  (define-values (p2x p2y)
    (solve-pro-simcity-layout-placement
     'pylon 'Protoss bx by nx ny
     #:enemy-x 100.0 #:enemy-y 100.0
     #:ally-bldgs bldgs #:mineral-patches mps
     #:map-grids mgrids))
  (set! bldgs (cons (hash 'id next-id 'type 'pylon 'x p2x 'y p2y) bldgs))
  (set! next-id (add1 next-id))
  (for ([sym (in-list '(gateway robotics-facility twilight-council gateway))])
    (define-values (px py)
      (solve-pro-simcity-layout-placement
       sym 'Protoss bx by nx ny
       #:enemy-x 100.0 #:enemy-y 100.0
       #:ally-bldgs bldgs #:mineral-patches mps
       #:map-grids mgrids))
    (define eg (min-edge-gap-to-bldgs sym px py bldgs))
    (define corr-d (point-to-segment-dist2d px py bx by rx ry))
    (define min-ramp-d
      (for/fold ([best 999.0]) ([rp (in-list ramp-wall-pts)])
        (min best (dist2d px py (car rp) (cdr rp)))))
    (check! (and (>= eg 0.89)
                 (>= corr-d 2.95)
                 (> min-ramp-d 4.5))
            (format "1b Compact Protoss ~a at (~a,~a): gap=~a (>=0.90) corr=~a (>=3.0) rampDist=~a (>4.5)"
                    sym px py eg corr-d min-ramp-d))
    (set! bldgs (cons (hash 'id next-id 'type sym 'x px 'y py) bldgs))
    (set! next-id (add1 next-id))))

;; =============================================================================
;; Section 2: Live 14-Spawn SC2 Competition Map Pool Audit (Terran & Protoss)
;; =============================================================================
(printf "[2/3] Auditing Terran & Protoss 4.5t ramp-wall exclusion & >=1.25t gap across 14 live SC2 spawns...\n")

(define manifest-path "/home/sjaconette/sc2-local-arena/maps/maps_manifest.json")
(define live-t-pass 0)
(define live-t-total 0)
(define live-p-pass 0)
(define live-p-total 0)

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
      (check! t-ok? (format "2a Live Terran ~a spawn#~a: >=1.25t gap, >=3.0t corr, >4.5t ramp-wall" mname idx))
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
          (unless (and (>= eg 0.89) (> rd 4.5))
            (set! p-ok? #f)
            (printf "  [DIAG-P] ~a spawn#~a ~a at (~a,~a): gap=~a rampDist=~a\n"
                    mname idx sym px py eg rd))
          (set! pbldgs (cons (hash 'id pid 'type sym 'x px 'y py) pbldgs))
          (set! pid (add1 pid)))
        (when p-ok? (set! live-p-pass (add1 live-p-pass)))
        (check! p-ok? (format "2b Live Protoss ~a spawn#~a: >=0.90t gap, >4.5t main ramp-wall" mname idx)))))

  (printf "  Live SC2 map pool audit: Terran=~a/~a Protoss=~a/~a\n"
          live-t-pass live-t-total live-p-pass live-p-total)
  (check! (and (= live-t-total 14) (= live-t-pass 14))
          (format "2c Live Terran map pool 14/14 spawns PASS (got ~a/~a)" live-t-pass live-t-total))
  (check! (and (= live-p-total 14) (= live-p-pass 14))
          (format "2d Live Protoss map pool 14/14 spawns PASS (got ~a/~a)" live-p-pass live-p-total)))

;; =============================================================================
;; Section 3: OWM Observed 2/3-Base Tightening & Destroyed-Expansion Guard
;; =============================================================================
(printf "[3/3] Testing OWM observed 2/3-base tightening, destroyed-expansion guard & pure-fog parity...\n")

;; 3a. T_PolyMorph q2344 f=9408: observed 3-base Zerg at 7:00 with 3 Queens + 11 Zerglings seen
;;     must tighten unseen <= 1550M & armVal <= 1850 (not 2006M)!
;; 3b. T_PolyMorph q2344 f=9856..10304: destroying enemy 3rd Hatchery (b=3/3 -> b=2/2) with flyer over
;;     empty 3rd pad must NOT flip stopped-expanding-strong? (0.85 all-in) and must keep unseen <= 1050M!
(let* ([owm (make-opponent-world-model 'Zerg)]
       [h1 (hasheq 'id 101 'type 'lair 'x 160.0 'y 160.0 'hp 2000 'build-progress 1.0)]
       [h2 (hasheq 'id 102 'type 'hatchery 'x 140.0 'y 144.0 'hp 1500 'build-progress 1.0)]
       [h3 (hasheq 'id 103 'type 'hatchery 'x 122.0 'y 150.0 'hp 1500 'build-progress 1.0)]
       [ex1 (hasheq 'id 104 'type 'extractor 'x 164.0 'y 156.0 'hp 500 'build-progress 1.0)]
       [ex2 (hasheq 'id 105 'type 'extractor 'x 156.0 'y 164.0 'hp 500 'build-progress 1.0)]
       [rw  (hasheq 'id 106 'type 'roach-warren 'x 155.0 'y 155.0 'hp 850 'build-progress 1.0)]
       [hd  (hasheq 'id 107 'type 'hydralisk-den 'x 153.0 'y 155.0 'hp 850 'build-progress 1.0)]
       [flyer-3rd (list (hasheq 'id 1 'type 'medivac 'x 122.0 'y 150.0 'hp 150 'flying? #t))]
       [z-army-7m (append (list (hasheq 'id 201 'type 'queen 'x 160.0 'y 158.0 'hp 175)
                                (hasheq 'id 202 'type 'queen 'x 140.0 'y 142.0 'hp 175)
                                (hasheq 'id 203 'type 'queen 'x 122.0 'y 148.0 'hp 175))
                          (for/list ([i (in-range 11)])
                            (hasheq 'id (+ 210 i) 'type 'zergling 'x 135.0 'y (+ 142.0 (* 0.3 i)) 'hp 35)))]
       [z-army-720 (append (list (hasheq 'id 201 'type 'queen 'x 160.0 'y 158.0 'hp 175)
                                 (hasheq 'id 202 'type 'queen 'x 140.0 'y 142.0 'hp 175))
                           (for/list ([i (in-range 7)])
                             (hasheq 'id (+ 210 i) 'type 'zergling 'x 135.0 'y (+ 142.0 (* 0.3 i)) 'hp 35)))]
       [_ (step-opponent-world-model! owm (mk-owm-obs 4928 'Zerg 'Terran '() (list h1 h2 ex1 ex2 rw) '()))]
       [s-9408 (step-opponent-world-model! owm (mk-owm-obs 9408 'Zerg 'Terran '() (list h1 h2 h3 ex1 ex2 rw hd) z-army-7m))]
       [snap-9408 (owm-belief-telemetry-snapshot owm #f 9408)]
       [s-9856 (step-opponent-world-model! owm (mk-owm-obs 9856 'Zerg 'Terran flyer-3rd (list h1 h2 ex1 ex2 rw hd) z-army-720
                                                           #:dead-tags '(103 203 217 218 219 220)))]
       [snap-9856 (owm-belief-telemetry-snapshot owm #f 9856)])
  (check! (and (<= (opponent-world-summary-unaccounted-minerals s-9408) 1300)
               (<= (hash-ref snap-9408 'believed-army-val) 1750)
               (<= (opponent-world-summary-believed-total-army-value s-9408) 2150))
          (format "3a Observed 3-base Zerg @7:00 (q2344) must cap unM<=1300 (not 2006M): unM=~a snapArm=~a armVal=~a"
                  (opponent-world-summary-unaccounted-minerals s-9408)
                  (hash-ref snap-9408 'believed-army-val)
                  (opponent-world-summary-believed-total-army-value s-9408)))
  (check! (and (<= (opponent-world-summary-unaccounted-minerals s-9856) 1050)
               (< (opponent-world-summary-unaccounted-minerals s-9856)
                  (opponent-world-summary-unaccounted-minerals s-9408))
               (<= (hash-ref snap-9856 'believed-army-val) 1300)
               (<= (opponent-world-summary-believed-total-army-value s-9856) 1500))
          (format "3b Destroyed 3rd Hatchery @7:20 (q2344) must drop unseen & NOT trigger all-in spike (not 1675M/1746): unM=~a snapArm=~a armVal=~a"
                  (opponent-world-summary-unaccounted-minerals s-9856)
                  (hash-ref snap-9856 'believed-army-val)
                  (opponent-world-summary-believed-total-army-value s-9856))))

;; 3c. Observed 2-base Terran Bio @6:40 (P_Axe q2319): tightened 2-base envelope with visible Marines
(let* ([owm (make-opponent-world-model 'Terran)]
       [t-bldgs (list (hasheq 'id 301 'type 'orbital-command 'x 160.0 'y 160.0 'build-progress 1.0)
                      (hasheq 'id 302 'type 'orbital-command 'x 140.0 'y 144.0 'build-progress 1.0)
                      (hasheq 'id 303 'type 'barracks 'x 152.0 'y 155.0 'build-progress 1.0)
                      (hasheq 'id 304 'type 'barracks 'x 152.0 'y 150.0 'build-progress 1.0)
                      (hasheq 'id 305 'type 'barracks 'x 148.0 'y 155.0 'build-progress 1.0)
                      (hasheq 'id 306 'type 'barracks 'x 148.0 'y 150.0 'build-progress 1.0)
                      (hasheq 'id 307 'type 'barracks 'x 144.0 'y 155.0 'build-progress 1.0)
                      (hasheq 'id 308 'type 'factory  'x 144.0 'y 150.0 'build-progress 1.0)
                      (hasheq 'id 309 'type 'starport 'x 140.0 'y 155.0 'build-progress 1.0))]
       [marines8 (for/list ([i (in-range 8)])
                   (hasheq 'id (+ 400 i) 'type 'marine 'x 135.0 'y (+ 140.0 (* 0.4 i)) 'hp 45))]
       [_ (step-opponent-world-model! owm (mk-owm-obs 5376 'Terran 'Protoss '() (take t-bldgs 4) '()))]
       [s-640 (step-opponent-world-model! owm (mk-owm-obs 8960 'Terran 'Protoss '() t-bldgs marines8))])
  (check! (<= (opponent-world-summary-unaccounted-minerals s-640) 1400)
          (format "3c Observed 2-base Terran Bio @6:40 (q2319) must tighten unM<=1400 (not 1550M): unM=~a armVal=~a"
                  (opponent-world-summary-unaccounted-minerals s-640)
                  (opponent-world-summary-believed-total-army-value s-640))))

;; 3d. Pure unscouted 0-known 3-base fog @6:42 (w15-tac-3 / w15-tac-5 parity) must stay >= 2100!
(let* ([owm-z (make-opponent-world-model 'Zerg)]
       [sz (step-opponent-world-model!
            owm-z
            (mk-owm-obs 9000 'Zerg 'Terran '()
                        (list (hasheq 'id 650 'type 'spawning-pool 'x 158.0 'y 158.0 'build-progress 1.0))
                        '()))]
       [owm-t (make-opponent-world-model 'Terran)]
       [st (step-opponent-world-model!
            owm-t
            (mk-owm-obs 9000 'Terran 'Protoss '()
                        (list (hasheq 'id 651 'type 'command-center 'x 160.0 'y 160.0 'build-progress 1.0))
                        '()))])
  (check! (and (>= (opponent-world-summary-believed-total-army-value sz) 2100)
               (>= (opponent-world-summary-believed-total-army-value st) 2100))
          (format "3d Pure unscouted 0-known 3-base fog @6:42 must preserve >=2100 (w15-tac-3/5): Z=~a T=~a"
                  (opponent-world-summary-believed-total-army-value sz)
                  (opponent-world-summary-believed-total-army-value st))))

(printf "\n=== l94d-placement-and-owm-tests: ~a/~a passed (~a failed) ===\n"
        pass-cnt (+ pass-cnt fail-cnt) fail-cnt)
(when (> fail-cnt 0) (exit 1))
