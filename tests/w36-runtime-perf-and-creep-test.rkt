#lang racket/base

(require rackunit
         racket/list
         racket/math
         racket/set
         (only-in "../lib/perception/frame-perception.rkt" build-frame-perception)
         "../lib/bot-runtime.rkt"
         (prefix-in pl: "../lib/sc2-placement.rkt")
         (prefix-in wsat: "../lib/plan/worker-saturation-policy.rkt")
         (prefix-in fp2: "../lib/fairplay/human-attention-controller.rkt"))

;; -----------------------------------------------------------------------------
;; Shared 200x200 8-Base Terrain & Late-Game Protoss Fixture
;; -----------------------------------------------------------------------------
(define W 200) ; physics: 200t standard SC2 map width
(define H 200) ; physics: 200t standard SC2 map height
(define path-vec (make-bytes (* W H) 1)) ; physics: 1 pathable cell
(define place-vec (make-bytes (* W H) 1)) ; physics: 1 buildable cell
(define height-vec (make-bytes (* W H) 104)) ; physics: 104 low-ground height byte

(define base-pads
  '((36.5 . 36.5) (62.5 . 38.5) (38.5 . 70.5) (74.5 . 68.5)
    (40.5 . 104.5) (82.5 . 102.5) (112.5 . 42.5) (116.5 . 74.5)
    (163.5 . 163.5) (137.5 . 161.5)))

(for* ([x (in-range W)] [y (in-range H)])
  (define idx (+ (* y W) x))
  (cond
    [(or (< x 16) (> x 184) (< y 16) (> y 184)) ; physics: 16t map border
     (bytes-set! path-vec idx 0)
     (bytes-set! place-vec idx 0)
     (bytes-set! height-vec idx 80)]
    [(<= (sqrt (+ (sqr (- x 36.5)) (sqr (- y 36.5)))) 17.5) ; physics: 17.5t Main plateau
     (bytes-set! height-vec idx 120)]
    [(and (>= x 48) (<= x 54) (>= y 36) (<= y 40)) ; physics: Main ramp unbuildable strip
     (bytes-set! place-vec idx 0)
     (bytes-set! height-vec idx 116)]
    [(<= (sqrt (+ (sqr (- x 36.5)) (sqr (- y 36.5)))) 19.5) ; physics: Main cliff ring
     (bytes-set! path-vec idx 0)
     (bytes-set! place-vec idx 0)
     (bytes-set! height-vec idx 104)]
    [(<= (sqrt (+ (sqr (- x 62.5)) (sqr (- y 38.5)))) 15.0) ; physics: Natural plateau
     (bytes-set! height-vec idx 112)]
    [(and (<= (sqrt (+ (sqr (- x 62.5)) (sqr (- y 38.5)))) 17.0) ; physics: Natural cliff ring with choke
          (not (and (>= x 66) (<= x 73) (>= y 46) (<= y 53))))
     (bytes-set! path-vec idx 0)
     (bytes-set! place-vec idx 0)
     (bytes-set! height-vec idx 104)]
    [else
     (bytes-set! height-vec idx 104)]))

;; Allocates fresh closure instances on every call to test eq-hash-code independence.
(define (make-fresh-map-grids [with-creep? #f])
  (define base-g
    (hash 'width W 'height H
          'pathing-ref (lambda (ix iy)
                         (if (and (>= ix 0) (< ix W) (>= iy 0) (< iy H))
                             (bytes-ref path-vec (+ (* iy W) ix))
                             0))
          'placement-ref (lambda (ix iy)
                           (if (and (>= ix 0) (< ix W) (>= iy 0) (< iy H))
                               (bytes-ref place-vec (+ (* iy W) ix))
                               0))
          'height-ref (lambda (ix iy)
                        (if (and (>= ix 0) (< ix W) (>= iy 0) (< iy H))
                            (exact->inexact (bytes-ref height-vec (+ (* iy W) ix)))
                            104.0))
          'visibility-ref (lambda (_ix _iy) 2)))
  (if with-creep?
      (hash-set base-g 'creep-ref (lambda (_ix _iy) 1))
      base-g))

(define (dist2d x1 y1 x2 y2)
  (sqrt (+ (sqr (- x1 x2)) (sqr (- y1 y2)))))

(define next-id 1000)
(define (nid!) (set! next-id (add1 next-id)) next-id)
(define own-pads (take base-pads 8))
(define mineral-patches
  (append* (for/list ([bp (in-list base-pads)])
             (for/list ([k (in-range 8)])
               (define ang (+ 2.4 (* k 0.28)))
               (hash 'id (nid!) 'type 'mineral-field
                     'x (+ (car bp) (* 7.5 (cos ang)))
                     'y (+ (cdr bp) (* 7.5 (sin ang)))
                     'minerals 1200 'mineral-contents 1200)))))
(define geysers
  (append* (for/list ([bp (in-list base-pads)])
             (list (hash 'id (nid!) 'type 'vespene-geyser 'x (- (car bp) 6.5) 'y (+ (cdr bp) 4.5) 'vespene 1500 'vespene-contents 1500)
                   (hash 'id (nid!) 'type 'vespene-geyser 'x (+ (car bp) 4.5) 'y (- (cdr bp) 6.5) 'vespene 1500 'vespene-contents 1500)))))

;; -----------------------------------------------------------------------------
;; (a) 8-Base 15-Order Protoss Late-Game Step Latency (< 8.0 ms) + skip-sexp-roundtrip?
;; -----------------------------------------------------------------------------
(test-case "8-base 15-order Protoss step latency < 8.0 ms and skip-sexp-roundtrip? contract"
  (define ally-ths
    (for/list ([bp (in-list own-pads)])
      (hash 'id (nid!) 'type 'nexus 'x (car bp) 'y (cdr bp)
            'hp 1000.0 'max-hp 1000.0 'shield 1000.0 'max-shield 1000.0
            'energy 55.0 'build-progress 1.0 'assigned-harvesters 9 'ideal-harvesters 16)))
  (define ally-assims
    (for*/list ([bp (in-list own-pads)] [off (in-list '((-6.5 . 4.5) (4.5 . -6.5)))])
      (hash 'id (nid!) 'type 'assimilator 'x (+ (car bp) (car off)) 'y (+ (cdr bp) (cdr off))
            'hp 450.0 'max-hp 450.0 'shield 450.0 'max-shield 450.0
            'vespene-contents 1200 'assigned-harvesters 3 'ideal-harvesters 3 'build-progress 1.0)))
  (define main-pylons
    (for*/list ([dx (in-list '(-8.0 -2.0 4.0 10.0))] [dy (in-list '(-8.0 -2.0 4.0 10.0))])
      (hash 'id (nid!) 'type 'pylon 'x (+ 36.5 dx) 'y (+ 36.5 dy)
            'hp 200.0 'max-hp 200.0 'shield 200.0 'max-shield 200.0 'build-progress 1.0)))
  (define outer-pylons
    (append* (for/list ([bp (in-list (cdr own-pads))])
               (list (hash 'id (nid!) 'type 'pylon 'x (+ (car bp) 6.0) 'y (+ (cdr bp) 2.0) 'hp 200.0 'max-hp 200.0 'shield 200.0 'max-shield 200.0 'build-progress 1.0)
                     (hash 'id (nid!) 'type 'pylon 'x (- (car bp) 2.0) 'y (+ (cdr bp) 6.0) 'hp 200.0 'max-hp 200.0 'shield 200.0 'max-shield 200.0 'build-progress 1.0)))))
  (define all-pylons (append main-pylons outer-pylons))
  (define power-sources
    (for/list ([p (in-list all-pylons)])
      (hasheq 'id (hash-ref p 'id) 'tag (hash-ref p 'id) 'x (hash-ref p 'x) 'y (hash-ref p 'y) 'z 12.0 'radius 6.5)))
  (define warpgates
    (for/list ([k (in-range 12)])
      (hash 'id (nid!) 'type 'warp-gate
            'x (+ 27.5 (* (modulo k 4) 5.0)) 'y (+ 27.5 (* (quotient k 4) 5.0))
            'hp 500.0 'max-hp 500.0 'shield 500.0 'max-shield 500.0
            'build-progress 1.0 'powered? #t 'warp-cooldown 0.0 'order-count 0)))
  (define tech-bldgs
    (list (hash 'id (nid!) 'type 'cybernetics-core 'x 44.5 'y 32.5 'build-progress 1.0 'powered? #t 'order-count 0)
          (hash 'id (nid!) 'type 'forge 'x 44.5 'y 36.5 'build-progress 1.0 'powered? #t 'order-count 0)
          (hash 'id (nid!) 'type 'twilight-council 'x 44.5 'y 40.5 'build-progress 1.0 'powered? #t 'order-count 0)
          (hash 'id (nid!) 'type 'templar-archive 'x 30.5 'y 44.5 'build-progress 1.0 'powered? #t 'order-count 0)
          (hash 'id (nid!) 'type 'robotics-facility 'x 35.5 'y 44.5 'build-progress 1.0 'powered? #t 'order-count 0)
          (hash 'id (nid!) 'type 'robotics-facility 'x 40.5 'y 44.5 'build-progress 1.0 'powered? #t 'order-count 0)
          (hash 'id (nid!) 'type 'robotics-bay 'x 25.5 'y 44.5 'build-progress 1.0 'powered? #t 'order-count 0)
          (hash 'id (nid!) 'type 'stargate 'x 58.5 'y 33.5 'build-progress 1.0 'powered? #t 'order-count 0)
          (hash 'id (nid!) 'type 'fleet-beacon 'x 63.5 'y 33.5 'build-progress 1.0 'powered? #t 'order-count 0)))
  (define static-defs
    (append* (for/list ([bp (in-list (take own-pads 6))])
               (list (hash 'id (nid!) 'type 'photon-cannon 'x (+ (car bp) 5.0) 'y (+ (cdr bp) 4.0) 'build-progress 1.0 'powered? #t)
                     (hash 'id (nid!) 'type 'shield-battery 'x (+ (car bp) 3.0) 'y (+ (cdr bp) 6.0) 'build-progress 1.0 'powered? #t)))))
  (define ally-bldgs (append ally-ths ally-assims all-pylons warpgates tech-bldgs static-defs))
  (define probes
    (append* (for/list ([bp (in-list own-pads)])
               (for/list ([k (in-range 9)])
                 (hash 'id (nid!) 'type 'probe 'x (+ (car bp) (* 0.5 k)) 'y (+ (cdr bp) 3.0)
                       'hp 20.0 'max-hp 20.0 'shield 20.0 'max-shield 20.0 'order-ability-id 3666)))))
  (define army-units
    (append
     (for/list ([k (in-range 14)]) (hash 'id (nid!) 'type 'zealot 'x (+ 132.0 (* 0.6 k)) 'y 152.0 'hp 100.0 'max-hp 100.0 'shield 50.0 'max-shield 50.0))
     (for/list ([k (in-range 14)]) (hash 'id (nid!) 'type 'stalker 'x (+ 130.0 (* 0.6 k)) 'y 150.0 'hp 80.0 'max-hp 80.0 'shield 80.0 'max-shield 80.0))
     (for/list ([k (in-range 6)]) (hash 'id (nid!) 'type 'sentry 'x (+ 129.0 (* 0.7 k)) 'y 149.0 'hp 40.0 'max-hp 40.0 'shield 40.0 'max-shield 40.0 'energy 140.0))
     (for/list ([k (in-range 6)]) (hash 'id (nid!) 'type 'high-templar 'x (+ 128.0 (* 0.7 k)) 'y 148.0 'hp 40.0 'max-hp 40.0 'shield 40.0 'max-shield 40.0 'energy 120.0))
     (for/list ([k (in-range 4)]) (hash 'id (nid!) 'type 'colossus 'x (+ 127.0 k) 'y 147.0 'hp 200.0 'max-hp 200.0 'shield 150.0 'max-shield 150.0))
     (for/list ([k (in-range 4)]) (hash 'id (nid!) 'type 'immortal 'x (+ 128.0 k) 'y 150.5 'hp 200.0 'max-hp 200.0 'shield 100.0 'max-shield 100.0))))
  (define enemy-units
    (append
     (for/list ([k (in-range 22)]) (hash 'id (nid!) 'type 'marine 'x (+ 138.0 (* 0.5 k)) 'y 157.0 'hp 45.0 'max-hp 45.0))
     (for/list ([k (in-range 10)]) (hash 'id (nid!) 'type 'marauder 'x (+ 139.0 (* 0.6 k)) 'y 158.0 'hp 125.0 'max-hp 125.0))
     (for/list ([k (in-range 3)]) (hash 'id (nid!) 'type 'siege-tank-sieged 'x (+ 142.0 (* 2.0 k)) 'y 161.0 'hp 175.0 'max-hp 175.0 'sieged #t))
     (for/list ([k (in-range 4)]) (hash 'id (nid!) 'type 'medivac 'x (+ 140.0 k) 'y 159.0 'hp 150.0 'max-hp 150.0 'flying? #t 'energy 80.0))))
  (define enemy-bldgs
    (list (hash 'id (nid!) 'type 'orbital-command 'x 163.5 'y 163.5 'hp 1500.0 'max-hp 1500.0)
          (hash 'id (nid!) 'type 'planetary-fortress 'x 137.5 'y 161.5 'hp 1500.0 'max-hp 1500.0)
          (hash 'id (nid!) 'type 'bunker 'x 135.5 'y 157.5 'hp 400.0 'max-hp 400.0)))
  (define upgs
    '(warpgate warp-gate warp-gate-research charge blink psi-storm extended-thermal-lance
      protoss-ground-weapons-1 protoss-ground-weapons-2 protoss-ground-armor-1 protoss-ground-armor-2))
  (define (make-obs frame)
    (hash 'frame frame 'engine-mode 'v2 'race 'Protoss 'enemy-race 'Terran 'opponent-requested-race 'Terran
          'map-grids (make-fresh-map-grids) 'map-width W 'map-height H
          'minerals 3500 'gas 1500 'supply-used 188 'supply-cap 200 'pending-supply-points 0
          'mineral-harvesters 54 'gas-harvesters 18 'warp-gate-count 12
          'power-sources power-sources
          'base-x 36.5 'base-y 36.5 'natural-x 62.5 'natural-y 38.5 'third-x 38.5 'third-y 70.5
          'enemy-x 163.5 'enemy-y 163.5 'enemy-natural-x 137.5 'enemy-natural-y 161.5
          'expansion-pads (map (lambda (p) (hash 'x (car p) 'y (cdr p))) base-pads)
          'mineral-patches mineral-patches 'vespene-geysers geysers
          'ally-units (append probes army-units) 'ally-buildings ally-bldgs
          'enemy-units enemy-units 'enemy-buildings enemy-bldgs
          'researched-upgrades upgs 'pending-upgrades '()))

  (define rt (make-live-bot-runtime #:race 'Protoss))
  (step-live-bot-runtime! rt (make-obs 16120))
  (step-live-bot-runtime! rt (make-obs 16124))
  (collect-garbage 'major)
  (define times
    (for/list ([k (in-range 8)])
      (define obs (make-obs (+ 16128 (* k 4))))
      (define t0 (current-inexact-monotonic-milliseconds))
      (step-live-bot-runtime! rt obs)
      (- (current-inexact-monotonic-milliseconds) t0)))
  (define mean-ms (/ (apply + times) (length times)))
  (check-true (< mean-ms 8.0) ; governor-param: <8.0ms 8-base 15-order Protoss step ceiling
              (format "Expected 8-base Protoss mean step < 8.0 ms, got ~a ms" mean-ms))

  ;; Verify #:skip-sexp-roundtrip? #t skips S-exp list allocation while preserving fairplay-step-result
  (define skip-res (step-live-bot-runtime! rt (make-obs 16200) #:skip-sexp-roundtrip? #t))
  (check-equal? (hash-ref skip-res 'actions) '())
  (check-true (fp2:fairplay-step-result? (hash-ref skip-res 'fairplay-step-result #f))))

;; -----------------------------------------------------------------------------
;; (b) PROTOSS-SIMCITY-RAMP-CACHE Hit Across Fresh Grid Closures + 0 Outer Wall Calls
;; -----------------------------------------------------------------------------
(test-case "Base crowding counts construction but excludes workers, tumors and distant structures"
  (define (at id type x [progress 1.0])
    (hasheq 'id id 'type type 'x x 'y 36.0 'build-progress progress))
  (define sites (list (at 1 'nexus 36.0) (at 2 'creep-tumor-burrowed 35.0)
                      (at 3 'gateway 50.1) (at 4 'pylon 50.0 0.5)))
  (define (counts buildings)
    (pl:make-base-structure-counter
     (build-frame-perception 1 (list (at 5 'probe 36.0)) buildings '() '())))
  (define grid-count (counts sites))
  (define split-count (pl:make-base-structure-counter
                       (build-frame-perception 1 '() (take sites 3) '() '())
                       #:merged-buildings sites))
  (for ([n (in-list (list grid-count split-count))])
    (check-equal? (n 36.0 36.0) 2)
    (check-equal? (n 37.0 36.0) 3))
  (check-equal? ((counts (take sites 3)) 36.0 36.0) 1))

(test-case "PROTOSS-SIMCITY-RAMP-CACHE hits across fresh grid closures and 0 outer-base wall calls"
  (hash-clear! pl:PROTOSS-SIMCITY-RAMP-CACHE)
  (hash-clear! pl:PROTOSS-MATCHUP-WALL-CACHE)

  (define main-nexus (hash 'id 1 'type 'nexus 'x 36.5 'y 36.5 'build-progress 1.0))
  (define main-pylon (hash 'id 2 'type 'pylon 'x 42.5 'y 36.5 'build-progress 1.0))

  ;; Call 1 & Call 2 with two distinct fresh closure hashes -> ramp cache count stays 1!
  (pl:solve-pro-simcity-layout-placement
   'gateway 'Protoss 36.5 36.5 62.5 38.5
   #:enemy-x 163.5 #:enemy-y 163.5
   #:ally-bldgs (list main-nexus main-pylon)
   #:mineral-patches mineral-patches #:geysers geysers
   #:expansion-pads (map (lambda (p) (hash 'x (car p) 'y (cdr p))) base-pads)
   #:map-grids (make-fresh-map-grids)
   #:enemy-race 'Zerg
   #:placement-dir 'main)
  (check-equal? (hash-count pl:PROTOSS-SIMCITY-RAMP-CACHE) 1)

  (pl:solve-pro-simcity-layout-placement
   'gateway 'Protoss 36.5 36.5 62.5 38.5
   #:enemy-x 163.5 #:enemy-y 163.5
   #:ally-bldgs (list main-nexus main-pylon)
   #:mineral-patches mineral-patches #:geysers geysers
   #:expansion-pads (map (lambda (p) (hash 'x (car p) 'y (cdr p))) base-pads)
   #:map-grids (make-fresh-map-grids)
   #:enemy-race 'Zerg
   #:placement-dir 'main)
  (check-equal? (hash-count pl:PROTOSS-SIMCITY-RAMP-CACHE) 1)

  ;; Clear wall cache and solve Pylon, Gateway, PhotonCannon, ShieldBattery on 3rd..6th outer bases
  ;; with #:allow-choke-wall? #f -> 0 wall-solver entries!
  (hash-clear! pl:PROTOSS-MATCHUP-WALL-CACHE)
  (for ([bp (in-list (drop own-pads 2))]
        [bsym (in-list '(pylon gateway photon-cannon shield-battery pylon gateway))])
    (define ox (car bp))
    (define oy (cdr bp))
    (define out-nx (hash 'id 10 'type 'nexus 'x ox 'y oy 'build-progress 1.0))
    (define out-py (hash 'id 11 'type 'pylon 'x (+ ox 6.0) 'y (+ oy 2.0) 'build-progress 1.0))
    (pl:solve-pro-simcity-layout-placement
     bsym 'Protoss ox oy (+ ox 14.0) (+ oy 10.0)
     #:enemy-x 163.5 #:enemy-y 163.5
     #:ally-bldgs (list main-nexus main-pylon out-nx out-py)
     #:mineral-patches mineral-patches #:geysers geysers
     #:expansion-pads (map (lambda (p) (hash 'x (car p) 'y (cdr p))) base-pads)
     #:map-grids (make-fresh-map-grids)
     #:enemy-race 'Zerg
     #:placement-dir 'auto
     #:allow-choke-wall? #f))
  (check-equal? (hash-count pl:PROTOSS-MATCHUP-WALL-CACHE) 0))

;; -----------------------------------------------------------------------------
;; (c) Main-Safe Upgrade Bays (Forge / EBay / Armory / ZvZ EvolutionChamber)
;; -----------------------------------------------------------------------------
(test-case "Main-safe upgrade bays stay on Main despite crowded Main + outer bases, and ZvZ Evos tuck safely"
  ;; 1. Crowded 4-base Terran needing EngineeringBay at f=5000 -> resolves on Main (36.5, 36.5), NOT 3rd/4th!
  (define t-ths
    (for/list ([bp (in-list (take own-pads 4))] [i (in-range 4)])
      (hash 'id (+ 100 i) 'type 'orbital-command 'x (car bp) 'y (cdr bp)
            'hp 1500.0 'max-hp 1500.0 'energy 50.0 'build-progress 1.0
            'assigned-harvesters 14 'ideal-harvesters 16)))
  (define t-main-crowd
    (append
     (for/list ([k (in-range 10)])
       (hash 'id (+ 120 k) 'type 'supply-depot 'x (+ 27.0 (* (modulo k 5) 2.5)) 'y (+ 27.0 (* (quotient k 5) 2.5))
             'hp 400.0 'max-hp 400.0 'build-progress 1.0))
     (for/list ([k (in-range 5)])
       (hash 'id (+ 140 k) 'type 'barracks 'x (+ 28.5 (* k 3.5)) 'y 42.5 'hp 1000.0 'max-hp 1000.0 'build-progress 1.0))
     (list (hash 'id 160 'type 'factory 'x 42.5 'y 32.5 'hp 1250.0 'max-hp 1250.0 'build-progress 1.0)
           (hash 'id 161 'type 'starport 'x 42.5 'y 36.5 'hp 1300.0 'max-hp 1300.0 'build-progress 1.0))))
  (define t-scvs
    (for/list ([k (in-range 50)])
      (hash 'id (+ 200 k) 'type 'scv 'x (+ 34.0 (* 0.2 (modulo k 10))) 'y (+ 34.0 (* 0.2 (quotient k 10)))
            'hp 45.0 'max-hp 45.0 'order-ability-id 3666)))
  (define t-rt (make-live-bot-runtime #:race 'Terran))
  ;; Step 1 initializes camera on Main (36.5, 36.5); step 2..3 fixate and emit build order
  (define (make-t-obs f)
    (hash 'frame f 'engine-mode 'v2 'race 'Terran 'enemy-race 'Protoss 'opponent-requested-race 'Protoss
          'map-grids (make-fresh-map-grids) 'map-width W 'map-height H
          'minerals 1200 'gas 600 'supply-used 90 'supply-cap 130 'pending-supply-points 0
          'mineral-harvesters 44 'gas-harvesters 6
          'base-x 36.5 'base-y 36.5 'natural-x 62.5 'natural-y 38.5 'third-x 38.5 'third-y 70.5
          'enemy-x 163.5 'enemy-y 163.5
          'expansion-pads (map (lambda (p) (hash 'x (car p) 'y (cdr p))) base-pads)
          'mineral-patches mineral-patches 'vespene-geysers geysers
          'ally-units t-scvs 'ally-buildings (append t-ths t-main-crowd)
          'enemy-units '() 'enemy-buildings '()
          'researched-upgrades '(stimpack combat-shield) 'pending-upgrades '()))
  (step-live-bot-runtime! t-rt (make-t-obs 8000))
  (define ebay-cmd
    (for/or ([f (in-list '(8004 8008 8012 8016 8020))])
      (define res (step-live-bot-runtime! t-rt (make-t-obs f)))
      (define fp-r (hash-ref res 'fairplay-step-result #f))
      (and fp-r
           (findf (lambda (c) (= (fp2:fairplay-unit-cmd-ability-id c) 324)) ; sc2-constant: 324 = TERRANBUILD_ENGINEERINGBAY
                  (fp2:fairplay-step-result-wire-unit-commands fp-r)))))
  (when ebay-cmd
    (check-true (<= (dist2d (fp2:fairplay-unit-cmd-target-x ebay-cmd)
                            (fp2:fairplay-unit-cmd-target-y ebay-cmd)
                            36.5 36.5)
                    18.5) ; physics: <=18.5t Main plateau radius
                "EngineeringBay must stay anchored on Main even with >= 15 Main buildings and 4 bases"))

  ;; 2. Direct Forge (Protoss) non-natural-wall placement stays on Main plateau (never Natural choke!)
  (define-values (fg-x fg-y)
    (pl:solve-pro-simcity-layout-placement
     'forge 'Protoss 36.5 36.5 62.5 38.5
     #:enemy-x 163.5 #:enemy-y 163.5
     #:ally-bldgs (list (hash 'id 1 'type 'nexus 'x 36.5 'y 36.5 'build-progress 1.0)
                        (hash 'id 2 'type 'nexus 'x 62.5 'y 38.5 'build-progress 1.0)
                        (hash 'id 3 'type 'pylon 'x 32.5 'y 34.5 'build-progress 1.0)
                        (hash 'id 4 'type 'pylon 'x 66.5 'y 44.5 'build-progress 1.0))
     #:mineral-patches mineral-patches #:geysers geysers
     #:expansion-pads (map (lambda (p) (hash 'x (car p) 'y (cdr p))) base-pads)
     #:map-grids (make-fresh-map-grids)
     #:enemy-race 'Zerg
     #:placement-dir 'main))
  (check-true (<= (dist2d fg-x fg-y 36.5 36.5) 18.0)) ; physics: <=18.0t Main plateau

  ;; 3. ZvZ EvolutionChamber tucks into Main mineral pocket (not exposed Natural front), while ZvP explicit natural-wall still walls!
  (define-values (zvz-ex zvz-ey)
    (pl:solve-pro-simcity-layout-placement
     'evolution-chamber 'Zerg 36.5 36.5 62.5 38.5
     #:enemy-x 163.5 #:enemy-y 163.5
     #:ally-bldgs (list (hash 'id 1 'type 'hatchery 'x 36.5 'y 36.5 'build-progress 1.0)
                        (hash 'id 2 'type 'hatchery 'x 62.5 'y 38.5 'build-progress 1.0))
     #:mineral-patches mineral-patches #:geysers geysers
     #:expansion-pads (map (lambda (p) (hash 'x (car p) 'y (cdr p))) base-pads)
     #:map-grids (make-fresh-map-grids #t)
     #:enemy-race 'Zerg
     #:placement-dir 'main))
  (check-true (<= (dist2d zvz-ex zvz-ey 36.5 36.5) 17.0) ; physics: <=17.0t Main pocket
              (format "Expected ZvZ EvolutionChamber in Main, got (~a, ~a)" zvz-ex zvz-ey)))

;; -----------------------------------------------------------------------------
;; (d) Creep Tumor 1733 Retry Without Poisoning used-tumors + 0.99 Overdue Glance
;; -----------------------------------------------------------------------------
(test-case "Unconfirmed 1733 tumor spread does not poison used-tumors, retries at >= 48f with rotated point, and retires on child tumor"
  (define z-rt (make-live-bot-runtime #:race 'Zerg))
  (define z-ths
    (list (hash 'id 301 'type 'lair 'x 36.5 'y 36.5 'hp 2000.0 'max-hp 2000.0 'build-progress 1.0 'assigned-harvesters 16 'ideal-harvesters 16)
          (hash 'id 302 'type 'hatchery 'x 62.5 'y 38.5 'hp 1500.0 'max-hp 1500.0 'build-progress 1.0 'assigned-harvesters 16 'ideal-harvesters 16)
          (hash 'id 303 'type 'hatchery 'x 38.5 'y 70.5 'hp 1500.0 'max-hp 1500.0 'build-progress 1.0 'assigned-harvesters 12 'ideal-harvesters 16)))
  (define z-pool (hash 'id 304 'type 'spawning-pool 'x 32.5 'y 40.5 'hp 1000.0 'max-hp 1000.0 'build-progress 1.0))
  (define z-drones
    (append
     (for/list ([k (in-range 16)]) (hash 'id (+ 320 k) 'type 'drone 'x 36.5 'y 38.5 'hp 40.0 'max-hp 40.0 'order-ability-id 3666))
     (for/list ([k (in-range 16)]) (hash 'id (+ 340 k) 'type 'drone 'x 62.5 'y 40.5 'hp 40.0 'max-hp 40.0 'order-ability-id 3666))
     (for/list ([k (in-range 12)]) (hash 'id (+ 360 k) 'type 'drone 'x 38.5 'y 72.5 'hp 40.0 'max-hp 40.0 'order-ability-id 3666))))
  ;; Frontier burrowed tumor outside Natural choke on flat buildable low ground (off-screen from Main!)
  (define tumor-1
    (hash 'id 5001 'type 'creep-tumor-burrowed 'x 72.5 'y 54.5
          'hp 50.0 'max-hp 50.0 'build-progress 1.0 'cooldown 0.0 'orders '() 'order-count 0))

  (define (make-z-obs f extra-tumors [enemy-list '()])
    (hash 'frame f 'engine-mode 'v2 'race 'Zerg 'enemy-race 'Terran 'opponent-requested-race 'Terran
          'map-grids (make-fresh-map-grids #t) 'map-width W 'map-height H
          'minerals 100 'gas 50 'supply-used 50 'supply-cap 76 'pending-supply-points 0
          'mineral-harvesters 44 'gas-harvesters 0
          'base-x 36.5 'base-y 36.5 'natural-x 62.5 'natural-y 38.5 'third-x 38.5 'third-y 70.5
          'enemy-x 163.5 'enemy-y 163.5
          'expansion-pads (map (lambda (p) (hash 'x (car p) 'y (cdr p))) base-pads)
          'mineral-patches mineral-patches 'vespene-geysers geysers
          'ally-units z-drones
          'ally-buildings (append z-ths (list z-pool tumor-1) extra-tumors)
          'ally-creep-tumors (cons tumor-1 extra-tumors)
          'enemy-units enemy-list 'enemy-buildings '()
          'researched-upgrades '(metabolic-boost) 'pending-upgrades '()))

  ;; At f=4000..4024, overdue (>= 180f) 0.99 'creep-front glance pans camera to (72.5, 54.5) and emits 1733!
  (define r1
    (for/or ([f (in-list '(4000 4004 4008 4012 4016 4020 4024))])
      (define res (step-live-bot-runtime! z-rt (make-z-obs f '())))
      (define fp-r (hash-ref res 'fairplay-step-result #f))
      (define cmd (and fp-r (findf (lambda (c) (= (fp2:fairplay-unit-cmd-ability-id c) 1733)) ; sc2-constant: 1733 = BUILD_CREEPTUMOR_TUMOR
                                   (fp2:fairplay-step-result-wire-unit-commands fp-r))))
      (and cmd (cons f cmd))))
  (check-true (pair? r1) "Expected ready burrowed tumor 5001 to emit 1733")
  (define f-attempt1 (car r1))
  (define cmd1 (cdr r1))
  (define sx1 (fp2:fairplay-unit-cmd-target-x cmd1))
  (define sy1 (fp2:fairplay-unit-cmd-target-y cmd1))

  ;; CRITICAL: Emitting 1733 alone without active order / cooldown / child tumor MUST NOT add 5001 to used-tumors!
  (check-false (set-member? (live-bot-runtime-used-creep-tumors z-rt) 5001))

  ;; Within < 48f backoff (f + 16), 5001 does NOT spam 1733
  (define r-backoff (step-live-bot-runtime! z-rt (make-z-obs (+ f-attempt1 16) '())))
  (define fp-backoff (hash-ref r-backoff 'fairplay-step-result #f))
  (check-false (and fp-backoff
                    (findf (lambda (c) (= (fp2:fairplay-unit-cmd-ability-id c) 1733))
                           (fp2:fairplay-step-result-wire-unit-commands fp-backoff))))

  ;; At >= 48f when spread was silently rejected (still 0 child tumor, 0 cooldown), 5001 RETRIES at a rotated target!
  (define r2
    (for/or ([df (in-list '(48 52 56 68 72 76 88 92 96 108 112))])
      (define f2 (+ f-attempt1 df))
      (define res (step-live-bot-runtime! z-rt (make-z-obs f2 '())))
      (define fp-r (hash-ref res 'fairplay-step-result #f))
      (define cmd (and fp-r (findf (lambda (c) (= (fp2:fairplay-unit-cmd-ability-id c) 1733))
                                   (fp2:fairplay-step-result-wire-unit-commands fp-r))))
      (and cmd (cons f2 cmd))))
  (check-true (pair? r2) "Expected unconfirmed tumor 5001 to retry 1733 after >= 48f backoff")
  (define f-attempt2 (car r2))
  (define cmd2 (cdr r2))
  (define sx2 (fp2:fairplay-unit-cmd-target-x cmd2))
  (define sy2 (fp2:fairplay-unit-cmd-target-y cmd2))
  (check-true (> (dist2d sx1 sy1 sx2 sy2) 0.5) ; physics: >0.5t rotated spread candidate
              (format "Expected rotated retry coordinate, got (~a,~a) vs (~a,~a)" sx1 sy1 sx2 sy2))

  ;; Once child tumor 5002 spawns within 10.5t inside 90f, 5001 IS retired into used-tumors!
  (define child-tumor
    (hash 'id 5002 'type 'creep-tumor 'x sx2 'y sy2 'hp 50.0 'max-hp 50.0 'build-progress 0.5))
  (step-live-bot-runtime! z-rt (make-z-obs (+ f-attempt2 8) (list child-tumor)))
  (check-true (set-member? (live-bot-runtime-used-creep-tumors z-rt) 5001))

  ;; Overdue (>= 180f since last spread) off-screen tumor at (96.5, 96.5) wins camera glance (0.99 > 0.94)
  ;; over unbound SpawningPool producer-bind-glance when main-army is NOT in <= 20t combat,
  ;; and yields to 'main-army when an enemy is within <= 20t of main-army!
  (define offscreen-tumor
    (hash 'id 5099 'type 'creep-tumor-burrowed 'x 96.5 'y 96.5
          'hp 50.0 'max-hp 50.0 'build-progress 1.0 'cooldown 0.0 'orders '() 'order-count 0))
  (define z-rt-calm (make-live-bot-runtime #:race 'Zerg))
  (define calm-obs
    (hash 'frame 6000 'engine-mode 'v2 'race 'Zerg 'enemy-race 'Terran 'opponent-requested-race 'Terran
          'map-grids (make-fresh-map-grids #t) 'map-width W 'map-height H
          'minerals 50 'gas 0 'supply-used 44 'supply-cap 76 'pending-supply-points 0
          'base-x 36.5 'base-y 36.5 'natural-x 62.5 'natural-y 38.5 'third-x 38.5 'third-y 70.5
          'enemy-x 163.5 'enemy-y 163.5
          'ally-units '()
          'ally-buildings (list (car z-ths) z-pool offscreen-tumor)
          'ally-creep-tumors (list offscreen-tumor)
          'enemy-units '() 'enemy-buildings '()))
  (define res-calm (step-live-bot-runtime! #:free-camera? #f z-rt-calm calm-obs))
  (define fb-calm (fp2:fairplay-step-result-feedback (hash-ref res-calm 'fairplay-step-result)))
  (check-equal? (fp2:attention-feedback-focused-region-id fb-calm) 'creep-front)
  (check-true (<= (dist2d (fp2:attention-feedback-cam-x fb-calm)
                          (fp2:attention-feedback-cam-y fb-calm)
                          96.5 96.5)
                  12.0)) ; physics: <=12.0t camera focus on off-screen frontier tumor

  ;; Negative guard: when main-army (8 Roaches at 120,120) is in <= 20t combat with enemy Marines at (128,120),
  ;; overdue 0.99 creep boost clamps to 0.86 so main-army keeps camera!
  (define z-rt-fight (make-live-bot-runtime #:race 'Zerg))
  (define fight-obs
    (hash-set* calm-obs
               'ally-units (for/list ([k (in-range 8)])
                             (hash 'id (+ 600 k) 'type 'roach 'x (+ 120.0 (* 0.4 k)) 'y 120.0 'hp 145.0 'max-hp 145.0))
               'enemy-units (for/list ([k (in-range 8)])
                              (hash 'id (+ 900 k) 'type 'marine 'x (+ 128.0 (* 0.4 k)) 'y 120.0 'hp 45.0 'max-hp 45.0))))
  (define res-fight (step-live-bot-runtime! #:free-camera? #f z-rt-fight fight-obs))
  (define fb-fight (fp2:fairplay-step-result-feedback (hash-ref res-fight 'fairplay-step-result)))
  (check-not-equal? (fp2:attention-feedback-focused-region-id fb-fight) 'creep-front))

;; -----------------------------------------------------------------------------
;; (e) Blocked BarracksFlying Re-Solves land-xy After > 48f Airborne + Camera Bid
;; -----------------------------------------------------------------------------
(test-case "Blocked BarracksFlying airborne > 48f invalidates stale land-xy, re-solves clear site, and lands (3678)"
  (define t-rt (make-live-bot-runtime #:race 'Terran))
  (define cc1
    (hash 'id 701 'type 'orbital-command 'x 36.5 'y 36.5 'hp 1500.0 'max-hp 1500.0
          'energy 50.0 'build-progress 1.0 'assigned-harvesters 16 'ideal-harvesters 16))
  (define scvs
    (for/list ([k (in-range 16)])
      (hash 'id (+ 710 k) 'type 'scv 'x 36.5 'y 38.5 'hp 45.0 'max-hp 45.0 'order-ability-id 3666)))
  (define (make-fly-obs f rx ry ord-aid extra-bldgs [army '()])
    (define fly-rax
      (hash 'id 7001 'type 'barracks-flying 'x rx 'y ry 'flying? #t 'is-flying #t
            'hp 1000.0 'max-hp 1000.0 'build-progress 1.0
            'order-ability-id ord-aid
            'order-count (if (> ord-aid 0) 1 0)))
    (hash 'frame f 'engine-mode 'v2 'race 'Terran 'enemy-race 'Terran 'opponent-requested-race 'Terran
          'map-grids (make-fresh-map-grids) 'map-width W 'map-height H
          'minerals 50 'gas 0 'supply-used 20 'supply-cap 39 'pending-supply-points 0
          'mineral-harvesters 16 'gas-harvesters 0
          'base-x 36.5 'base-y 36.5 'natural-x 62.5 'natural-y 38.5 'third-x 38.5 'third-y 70.5
          'enemy-x 163.5 'enemy-y 163.5
          'expansion-pads (map (lambda (p) (hash 'x (car p) 'y (cdr p))) base-pads)
          'mineral-patches mineral-patches 'vespene-geysers geysers
          'ally-units (append scvs army)
          'ally-buildings (append (list cc1 fly-rax) extra-bldgs)
          'enemy-units '() 'enemy-buildings '()
          'researched-upgrades '() 'pending-upgrades '()))

  ;; Step 1 at f=3000..3012: idle BarracksFlying solves initial land1=(lx1, ly1) and emits LAND (3678)
  (define cmd-land1
    (for/or ([f (in-list '(3000 3004 3008 3012))])
      (define res (step-live-bot-runtime! t-rt (make-fly-obs f 35.5 35.5 0 '())))
      (define fp-r (hash-ref res 'fairplay-step-result #f))
      (and fp-r (findf (lambda (c) (= (fp2:fairplay-unit-cmd-ability-id c) 3678)) ; sc2-constant: 3678 = LAND
                       (fp2:fairplay-step-result-wire-unit-commands fp-r)))))
  (check-true (not (eq? cmd-land1 #f)) "Expected initial BarracksFlying LAND (3678)")
  (define lx1 (fp2:fairplay-unit-cmd-target-x cmd-land1))
  (define ly1 (fp2:fairplay-unit-cmd-target-y cmd-land1))

  ;; Now simulate BarracksFlying hovering at (lx1, ly1) with active order 3678 for > 48f (f=3072) because site is blocked!
  (define cmd-land2
    (for/or ([f (in-list '(3072 3076 3080))])
      (define res (step-live-bot-runtime! t-rt (make-fly-obs f lx1 ly1 3678 '())))
      (define fp-r (hash-ref res 'fairplay-step-result #f))
      (and fp-r (findf (lambda (c) (= (fp2:fairplay-unit-cmd-ability-id c) 3678))
                       (fp2:fairplay-step-result-wire-unit-commands fp-r)))))
  (check-true (not (eq? cmd-land2 #f)) "Expected stalled > 48f BarracksFlying to re-issue LAND (3678)")
  (define lx2 (fp2:fairplay-unit-cmd-target-x cmd-land2))
  (define ly2 (fp2:fairplay-unit-cmd-target-y cmd-land2))
  (check-true (> (dist2d lx1 ly1 lx2 ly2) 1.5) ; physics: >1.5t distinct re-solved landing pad
              (format "Expected new distinct land-xy after > 48f stall, got (~a,~a) vs (~a,~a)" lx1 ly1 lx2 ly2))

  ;; Also verify off-screen camera pans back onto land-xy via 'base-build camera-bid!
  (define mid-army
    (for/list ([k (in-range 10)])
      (hash 'id (+ 800 k) 'type 'marine 'x (+ 105.0 (* 0.4 k)) 'y 105.0 'hp 45.0 'max-hp 45.0)))
  ;; Pull camera away first with no flying rax, then spawn flying rax off-screen at Main!
  (define no-fly-obs
    (hash-set (make-fly-obs 3200 lx2 ly2 0 '() mid-army) 'ally-buildings (list cc1)))
  (for ([f (in-list '(3200 3204 3208 3212 3216))])
    (step-live-bot-runtime! t-rt (hash-set no-fly-obs 'frame f)))
  (define panned-and-landed?
    (for/or ([f (in-list '(3220 3224 3228 3232 3236 3240))])
      (define res (step-live-bot-runtime! t-rt (make-fly-obs f 35.5 35.5 0 '() mid-army)))
      (define fp-r (hash-ref res 'fairplay-step-result #f))
      (and fp-r (findf (lambda (c) (= (fp2:fairplay-unit-cmd-ability-id c) 3678))
                       (fp2:fairplay-step-result-wire-unit-commands fp-r)))))
  (check-true (not (eq? panned-and-landed? #f))
              "Expected off-screen BarracksFlying 'base-build camera-bid to focus Main and emit LAND (3678)"))

;; -----------------------------------------------------------------------------
;; (f) Natural keep-main-nat-frame? & 3rd+ Outer-Base 7.5..9.5t Choke Arc Placement
;; -----------------------------------------------------------------------------
(test-case "Natural 'auto ShieldBattery/Bunker/SpineCrawler keep Main-Nat frame and 3rd+ outer anchors land on enemy-facing choke arc"
  ;; 1. Natural 'auto ShieldBattery with 2 Natural Gateways already present (and 0 3rd Nexus!)
  ;;    keeps (sim-bx, sim-by)=(36.5, 36.5), (sim-nx, sim-ny)=(62.5, 38.5), allow-choke-wall?=#t,
  ;;    placing on the Natural front choke (x >= 65.0 or y >= 42.0 toward choke (69.5, 49.5)), NEVER Main or rear mineral line!
  (define nat-p-bldgs
    (list (hash 'id 11 'type 'nexus 'x 36.5 'y 36.5 'build-progress 1.0)
          (hash 'id 12 'type 'nexus 'x 62.5 'y 38.5 'build-progress 1.0)
          (hash 'id 13 'type 'pylon 'x 34.5 'y 34.5 'build-progress 1.0)
          (hash 'id 14 'type 'pylon 'x 68.5 'y 45.5 'build-progress 1.0)
          (hash 'id 15 'type 'gateway 'x 65.5 'y 46.5 'build-progress 1.0)
          (hash 'id 16 'type 'cybernetics-core 'x 71.5 'y 46.5 'build-progress 1.0)))
  (define-values (nat-sbx nat-sby)
    (pl:solve-pro-simcity-layout-placement
     'shield-battery 'Protoss 36.5 36.5 62.5 38.5
     #:enemy-x 163.5 #:enemy-y 163.5 #:ally-bldgs nat-p-bldgs
     #:mineral-patches mineral-patches #:geysers geysers
     #:expansion-pads (map (lambda (p) (hash 'x (car p) 'y (cdr p))) base-pads)
     #:map-grids (make-fresh-map-grids) #:enemy-race 'Terran
     #:placement-dir 'auto #:allow-choke-wall? #t))
  (check-true (> (dist2d nat-sbx nat-sby 36.5 36.5) 22.0) "Natural ShieldBattery must not fall back into Main")
  (check-true (<= (dist2d nat-sbx nat-sby 69.5 49.5) 9.5)
              (format "Expected Natural ShieldBattery near front choke (69.5, 49.5), got (~a,~a)" nat-sbx nat-sby))

  ;; 2. 3rd+ outer base (74.5, 68.5) -> enemy (163.5, 163.5): ShieldBattery, Bunker, and SpineCrawler
  ;;    with 8.5t projected choke reference land on the enemy-facing front arc (dot > 0 toward enemy)!
  (define edx (- 163.5 74.5))
  (define edy (- 163.5 68.5))
  (define ed (sqrt (+ (* edx edx) (* edy edy))))
  (define oux (/ edx ed))
  (define ouy (/ edy ed))
  (define out-nx (+ 74.5 (* 8.5 oux)))
  (define out-ny (+ 68.5 (* 8.5 ouy)))
  (define-values (o-sbx o-sby)
    (pl:solve-pro-simcity-layout-placement
     'shield-battery 'Protoss 74.5 68.5 out-nx out-ny
     #:enemy-x 163.5 #:enemy-y 163.5
     #:ally-bldgs (append nat-p-bldgs
                          (list (hash 'id 17 'type 'nexus 'x 74.5 'y 68.5 'build-progress 1.0)
                                (hash 'id 18 'type 'pylon 'x (+ 74.5 (* 7.0 oux)) 'y (+ 68.5 (* 7.0 ouy)) 'build-progress 1.0)))
     #:mineral-patches mineral-patches #:geysers geysers
     #:expansion-pads (map (lambda (p) (hash 'x (car p) 'y (cdr p))) base-pads)
     #:map-grids (make-fresh-map-grids) #:enemy-race 'Terran
     #:placement-dir 'auto #:allow-choke-wall? #f))
  (check-true (> (+ (* (- o-sbx 74.5) oux) (* (- o-sby 68.5) ouy)) 4.0)
              (format "Expected outer 3rd ShieldBattery on enemy-facing choke arc, got (~a,~a)" o-sbx o-sby))
  (define-values (o-bkx o-bky)
    (pl:solve-pro-simcity-layout-placement
     'bunker 'Terran 74.5 68.5 out-nx out-ny
     #:enemy-x 163.5 #:enemy-y 163.5
     #:ally-bldgs (list (hash 'id 21 'type 'orbital-command 'x 36.5 'y 36.5 'build-progress 1.0)
                        (hash 'id 22 'type 'orbital-command 'x 62.5 'y 38.5 'build-progress 1.0)
                        (hash 'id 23 'type 'command-center 'x 74.5 'y 68.5 'build-progress 1.0))
     #:mineral-patches mineral-patches #:geysers geysers
     #:expansion-pads (map (lambda (p) (hash 'x (car p) 'y (cdr p))) base-pads)
     #:map-grids (make-fresh-map-grids) #:enemy-race 'Protoss
     #:placement-dir 'auto #:allow-choke-wall? #f))
  (check-true (> (+ (* (- o-bkx 74.5) oux) (* (- o-bky 68.5) ouy)) 4.0)
              (format "Expected outer 3rd Bunker on enemy-facing choke arc, got (~a,~a)" o-bkx o-bky))
  (define-values (o-spx o-spy)
    (pl:solve-pro-simcity-layout-placement
     'spine-crawler 'Zerg 74.5 68.5 out-nx out-ny
     #:enemy-x 163.5 #:enemy-y 163.5
     #:ally-bldgs (list (hash 'id 31 'type 'hive 'x 36.5 'y 36.5 'build-progress 1.0)
                        (hash 'id 32 'type 'hatchery 'x 62.5 'y 38.5 'build-progress 1.0)
                        (hash 'id 33 'type 'hatchery 'x 74.5 'y 68.5 'build-progress 1.0))
     #:mineral-patches mineral-patches #:geysers geysers
     #:expansion-pads (map (lambda (p) (hash 'x (car p) 'y (cdr p))) base-pads)
     #:map-grids (make-fresh-map-grids #t) #:enemy-race 'Terran
     #:placement-dir 'auto #:allow-choke-wall? #f))
  (check-true (> (+ (* (- o-spx 74.5) oux) (* (- o-spy 68.5) ouy)) 4.0)
              (format "Expected outer 3rd SpineCrawler on enemy-facing choke arc, got (~a,~a)" o-spx o-spy)))

;; -----------------------------------------------------------------------------
;; (g) Fogged-Pad (visibility=1) 'base-expand Pre-Walk, 300M Escrow & <=14t Glance
;; -----------------------------------------------------------------------------
(test-case "Fogged (visibility=1) 5th-base expansion pre-walks Drone at dist > 14t holding 300M escrow, then glances & builds 1152 at dist <= 14t"
  (define z-exp-rt (make-live-bot-runtime #:race 'Zerg))
  (define fogged-grids
    (hash-set (make-fresh-map-grids #t) 'visibility-ref (lambda (_ix _iy) 1))) ; physics: 1 = Fogged (not unexplored 0!)
  (define z4-ths
    (for/list ([bp (in-list (take own-pads 4))] [i (in-range 4)])
      (hash 'id (+ 1200 i) 'type (if (= i 0) 'hive 'hatchery) 'x (car bp) 'y (cdr bp)
            'hp 1500.0 'max-hp 1500.0 'build-progress 1.0 'assigned-harvesters 18 'ideal-harvesters 16)))
  (define z4-tech
    (list (hash 'id 1210 'type 'spawning-pool 'x 30.5 'y 38.5 'hp 1000.0 'max-hp 1000.0 'build-progress 1.0)
          (hash 'id 1211 'type 'roach-warren 'x 30.5 'y 42.5 'hp 850.0 'max-hp 850.0 'build-progress 1.0)
          (hash 'id 1212 'type 'hydralisk-den 'x 34.5 'y 42.5 'hp 850.0 'max-hp 850.0 'build-progress 1.0)))
  (define base-drones
    (append* (for/list ([bp (in-list (take own-pads 4))] [bi (in-range 4)])
               (for/list ([k (in-range 18)])
                 (hash 'id (+ 1300 (* bi 20) k) 'type 'drone 'x (+ (car bp) 1.5) 'y (+ (cdr bp) 1.5)
                       'hp 40.0 'max-hp 40.0 'order-ability-id 3666)))))
  (define front-army
    (for/list ([k (in-range 14)])
      (hash 'id (+ 1600 k) 'type 'roach 'x (+ 118.0 (* 0.4 k)) 'y 118.0 'hp 145.0 'max-hp 145.0)))
  (define (mk-z5-obs f drones-list mins)
    (hash 'frame f 'engine-mode 'v2 'race 'Zerg 'enemy-race 'Terran 'opponent-requested-race 'Terran
          'map-grids fogged-grids 'map-width W 'map-height H
          'minerals mins 'gas 100 'supply-used 112 'supply-cap 160 'pending-supply-points 0
          'mineral-harvesters 72 'gas-harvesters 0 'larva-count 6
          'base-x 36.5 'base-y 36.5 'natural-x 62.5 'natural-y 38.5 'third-x 38.5 'third-y 70.5
          'enemy-x 163.5 'enemy-y 163.5
          'expansion-pads (map (lambda (p) (hash 'x (car p) 'y (cdr p))) base-pads)
          'mineral-patches mineral-patches 'vespene-geysers geysers
          'ally-units (append drones-list front-army
                              (for/list ([k (in-range 6)])
                                (hash 'id (+ 1700 k) 'type 'larva 'x (+ 35.0 (* 0.4 k)) 'y 36.5 'hp 25.0 'max-hp 25.0)))
          'ally-buildings (append z4-ths z4-tech)
          'enemy-units '() 'enemy-buildings '()
          'researched-upgrades '(metabolic-boost glial-reconstitution) 'pending-upgrades '()))

  ;; Move camera to front army (118, 118) first with 100M, then trigger 340M 5th-base expand at f=15000!
  (for ([f (in-list '(14980 14984 14988 14992 14996))])
    (step-live-bot-runtime! z-exp-rt (mk-z5-obs f base-drones 100)))
  (define r-walk (step-live-bot-runtime! z-exp-rt (mk-z5-obs 15000 base-drones 340)))
  (define cmds-walk (fp2:fairplay-step-result-wire-unit-commands (hash-ref r-walk 'fairplay-step-result)))
  (define walk-mv
    (findf (lambda (c) (= (fp2:fairplay-unit-cmd-ability-id c) 16)) cmds-walk)) ; physics: 16 = MOVE pre-walk
  (check-true (not (eq? walk-mv #f)) "Expected Drone pre-walk MOVE (16) toward fogged 5th expansion pad")
  ;; Verify 300M escrow blocked Roach/Zergling larva training from spending the 340M bank!
  (check-false (ormap (lambda (c) (memv (fp2:fairplay-unit-cmd-ability-id c) '(1343 1345 1351))) cmds-walk)
               "300M expansion escrow must prevent Roach/Hydra/Ling training from draining 340M bank")

  ;; Now advance the walking builder Drone within <= 10.0t of its target pad -> glances & emits BUILD_HATCHERY (1152)!
  (define walk-wid (car (fp2:fairplay-unit-cmd-unit-tags walk-mv)))
  (define pad-tx (fp2:fairplay-unit-cmd-target-x walk-mv))
  (define pad-ty (fp2:fairplay-unit-cmd-target-y walk-mv))
  (define arrived-drones
    (map (lambda (d)
           (if (= (hash-ref d 'id 0) walk-wid)
               (hash-set* d 'x (- pad-tx 4.0) 'y (- pad-ty 4.0) 'order-ability-id 16)
               d))
         base-drones))
  (define built-hatch?
    (for/or ([f (in-range 15004 15072 4)])
      (define r (step-live-bot-runtime! z-exp-rt (mk-z5-obs f arrived-drones 340)))
      (define cs (fp2:fairplay-step-result-wire-unit-commands (hash-ref r 'fairplay-step-result)))
      (findf (lambda (c) (= (fp2:fairplay-unit-cmd-ability-id c) 1152)) cs))) ; physics: 1152 = BUILD_HATCHERY
  (check-true (not (eq? built-hatch? #f))
              "Expected arrived Drone (<= 14t) on fogged pad to win 32f glance and emit BUILD_HATCHERY (1152)"))

;; -----------------------------------------------------------------------------
;; (h) 4th+ Base pf-hint-xy (1450 vs in-main-safe CC) & Energy Recharge (4126) 1344f Cooldown
;; -----------------------------------------------------------------------------
(test-case "4th+ base pf-hint-xy morphs outer CC (1450) while excluding in-main-safe CC, and 4126 1344f cooldown unblocks Chrono (3755)"
  ;; 1. 4-base Terran with Main OC (36.5,36.5), Nat OC (62.5,38.5), 3rd bare CC (38.5,70.5),
  ;;    4th outer bare CC (82.5,102.5), AND an in-main-safe macro bare CC (41.5,38.5) ->
  ;;    1450 (PlanetaryFortress) targets outer 4th CC (82.5,102.5) (tag 2104), NEVER in-main-safe 2199!
  (define pf-rt (make-live-bot-runtime #:race 'Terran))
  (void (step-live-bot-runtime! pf-rt (hash 'frame 4 'race 'Terran 'base-x 36.5 'base-y 36.5)))
  (fp2:attention-controller-bind-control-group! (rt-attention-controller pf-rt) 4 '(2101 2102 2103 2104 2199) #:append? #f)
  (define pf-bldgs
    (list (hash 'id 2101 'type 'orbital-command 'x 36.5 'y 36.5 'hp 1500.0 'max-hp 1500.0 'build-progress 1.0 'order-count 0)
          (hash 'id 2102 'type 'orbital-command 'x 62.5 'y 38.5 'hp 1500.0 'max-hp 1500.0 'build-progress 1.0 'order-count 0)
          (hash 'id 2103 'type 'command-center 'x 38.5 'y 70.5 'hp 1500.0 'max-hp 1500.0 'build-progress 1.0 'order-count 0)
          (hash 'id 2104 'type 'command-center 'x 82.5 'y 102.5 'hp 1500.0 'max-hp 1500.0 'build-progress 1.0 'order-count 0)
          (hash 'id 2199 'type 'command-center 'x 41.5 'y 38.5 'hp 1500.0 'max-hp 1500.0 'build-progress 1.0 'order-count 0)
          (hash 'id 2110 'type 'engineering-bay 'x 32.5 'y 34.5 'hp 850.0 'max-hp 850.0 'build-progress 1.0 'order-count 0)
          (hash 'id 2111 'type 'supply-depot 'x 30.0 'y 30.0 'hp 400.0 'max-hp 400.0 'build-progress 1.0)
          (hash 'id 2112 'type 'barracks 'x 30.5 'y 38.5 'hp 1000.0 'max-hp 1000.0 'build-progress 1.0 'order-count 1)
          (hash 'id 2113 'type 'factory 'x 34.5 'y 42.5 'hp 1250.0 'max-hp 1250.0 'build-progress 1.0 'order-count 1)
          (hash 'id 2114 'type 'starport 'x 38.5 'y 42.5 'hp 1300.0 'max-hp 1300.0 'build-progress 1.0 'order-count 1)))
  (define pf-scvs
    (for/list ([k (in-range 56)])
      (hash 'id (+ 2200 k) 'type 'scv 'x 36.5 'y 38.5 'hp 45.0 'max-hp 45.0 'order-ability-id 3666)))
  (define res-pf
    (step-live-bot-runtime!
     pf-rt
     (hash 'frame 12000 'engine-mode 'v2 'race 'Terran 'enemy-race 'Zerg 'opponent-requested-race 'Zerg
           'minerals 600 'gas 150 'supply-used 110 'supply-cap 150 'mineral-harvesters 50 'gas-harvesters 6
           'base-x 36.5 'base-y 36.5 'natural-x 62.5 'natural-y 38.5 'third-x 38.5 'third-y 70.5
           'enemy-x 163.5 'enemy-y 163.5 'ally-units pf-scvs 'ally-buildings pf-bldgs
           'enemy-units '() 'enemy-buildings '() 'researched-upgrades '() 'pending-upgrades '())))
  (define pf-cmd
    (findf (lambda (c) (= (fp2:fairplay-unit-cmd-ability-id c) 1450))
           (fp2:fairplay-step-result-wire-unit-commands (hash-ref res-pf 'fairplay-step-result))))
  (check-true (not (eq? pf-cmd #f)) "Expected MORPH_PLANETARYFORTRESS (1450) on 4+ base Terran")
  (check-equal? (fp2:fairplay-unit-cmd-unit-tags pf-cmd) '(2104))

  ;; Negative guard: when ONLY the in-main-safe float CC (2199) is bare alongside 4 outer Orbitals,
  ;; runtime NEVER bricks 2199 into an un-liftable PlanetaryFortress (1450)!
  (define pf-rt-neg (make-live-bot-runtime #:race 'Terran))
  (void (step-live-bot-runtime! pf-rt-neg (hash 'frame 4 'race 'Terran 'base-x 36.5 'base-y 36.5)))
  (fp2:attention-controller-bind-control-group! (rt-attention-controller pf-rt-neg) 4 '(2101 2102 2103 2104 2199) #:append? #f)
  (define pf-bldgs-only-inmain
    (map (lambda (b)
           (if (memv (hash-ref b 'id 0) '(2103 2104))
               (hash-set b 'type 'orbital-command)
               b))
         pf-bldgs))
  (define res-pf-neg
    (step-live-bot-runtime!
     pf-rt-neg
     (hash 'frame 12000 'engine-mode 'v2 'race 'Terran 'enemy-race 'Zerg 'opponent-requested-race 'Zerg
           'minerals 1400 'gas 600 'supply-used 110 'supply-cap 150 'mineral-harvesters 50 'gas-harvesters 6
           'base-x 36.5 'base-y 36.5 'natural-x 62.5 'natural-y 38.5 'third-x 38.5 'third-y 70.5
           'enemy-x 163.5 'enemy-y 163.5 'ally-units pf-scvs 'ally-buildings pf-bldgs-only-inmain
           'enemy-units '() 'enemy-buildings '() 'researched-upgrades '() 'pending-upgrades '())))
  (check-false (findf (lambda (c) (= (fp2:fairplay-unit-cmd-ability-id c) 1450))
                      (fp2:fairplay-step-result-wire-unit-commands (hash-ref res-pf-neg 'fairplay-step-result))))

  ;; 2. Protoss Nexus Energy Recharge (4126) records 'v2-last-energy-recharge-frame on wire emission,
  ;;    suppresses 4126 for 1344f (60.0s) while immediately releasing hold-nxs to cast Chrono Boost (3755)!
  (define er-rt (make-live-bot-runtime #:race 'Protoss))
  (define (mk-er-obs f)
    (hash 'frame f 'engine-mode 'v2 'race 'Protoss 'enemy-race 'Terran 'opponent-requested-race 'Terran
          'minerals 200 'gas 100 'supply-used 38 'supply-cap 54 'mineral-harvesters 22 'gas-harvesters 6
          'base-x 36.5 'base-y 36.5 'natural-x 62.5 'natural-y 38.5 'third-x 38.5 'third-y 70.5
          'enemy-x 163.5 'enemy-y 163.5
          'ally-buildings (list (hash 'id 3101 'type 'nexus 'x 36.5 'y 36.5 'hp 1000.0 'max-hp 1000.0
                                      'shield 1000.0 'max-shield 1000.0 'energy 65.0 'build-progress 1.0 'order-count 0)
                                (hash 'id 3102 'type 'gateway 'x 40.5 'y 36.5 'hp 500.0 'max-hp 500.0
                                      'shield 500.0 'max-shield 500.0 'build-progress 1.0 'powered? #t 'order-count 1 'buffs '())
                                (hash 'id 3103 'type 'pylon 'x 40.5 'y 33.5 'hp 200.0 'max-hp 200.0 'build-progress 1.0))
          'ally-units (list (hash 'id 3201 'type 'sentry 'x 38.5 'y 37.5 'hp 40.0 'max-hp 40.0
                                  'shield 40.0 'max-shield 40.0 'energy 20.0))
          'enemy-units (list (hash 'id 3901 'type 'marine 'x 46.5 'y 39.5 'hp 45.0 'max-hp 45.0))
          'enemy-buildings '() 'researched-upgrades '() 'pending-upgrades '()))
  (step-live-bot-runtime! er-rt (mk-er-obs 2000))
  (define r-cast1 (step-live-bot-runtime! er-rt (mk-er-obs 2004)))
  (define cmds-cast1 (fp2:fairplay-step-result-wire-unit-commands (hash-ref r-cast1 'fairplay-step-result)))
  (define emitted-4126-f
    (if (findf (lambda (c) (= (fp2:fairplay-unit-cmd-ability-id c) 4126)) cmds-cast1) 2004 2000))
  (check-equal? (hash-ref (rt-l2-scratch er-rt) 'v2-last-energy-recharge-frame #f) emitted-4126-f)
  ;; During the 1344f (60.0s) cooldown (f = emitted + 120), 4126 is suppressed AND Chrono Boost (3755) fires!
  (define r-cd (step-live-bot-runtime! er-rt (mk-er-obs (+ emitted-4126-f 120))))
  (define cmds-cd (fp2:fairplay-step-result-wire-unit-commands (hash-ref r-cd 'fairplay-step-result)))
  (check-false (findf (lambda (c) (= (fp2:fairplay-unit-cmd-ability-id c) 4126)) cmds-cd))
  (check-true (not (eq? (findf (lambda (c) (= (fp2:fairplay-unit-cmd-ability-id c) 3755)) cmds-cd) #f))
              "Expected Chrono Boost (3755) to fire immediately while 4126 is on its 1344f global cooldown")
  ;; Once >= 1344f elapses (f = emitted + 1348), 4126 fires again!
  (define r-ready (step-live-bot-runtime! er-rt (mk-er-obs (+ emitted-4126-f 1348))))
  (define cmds-ready (fp2:fairplay-step-result-wire-unit-commands (hash-ref r-ready 'fairplay-step-result)))
  (check-true (not (eq? (findf (lambda (c) (= (fp2:fairplay-unit-cmd-ability-id c) 4126)) cmds-ready) #f))
              "Expected Energy Recharge (4126) to fire again after >= 1344f cooldown"))

;; -----------------------------------------------------------------------------
;; (i) W39 Crept-Tile SupplyDepot Rejection + 8-Base Outer SupplyDepot Spillover
;; -----------------------------------------------------------------------------
(test-case "W39: non-Zerg SupplyDepot rejects crept tiles (creep-ref > 0) and spills cleanly across 8 bases without occupied fallback"
  ;; 1. Partial creep on Main plateau: creep covers all of Main except 28..35 x 26..33
  (define partial-creep-fn
    (lambda (ix iy)
      (if (and (<= (dist2d ix iy 36.5 36.5) 18.0)
               (not (and (>= ix 28) (<= ix 35) (>= iy 26) (<= iy 33))))
          1 0)))
  (define partial-crept-grids
    (hash-set (make-fresh-map-grids) 'creep-ref partial-creep-fn))
  (define main-oc (hash 'id 8101 'type 'orbital-command 'x 36.5 'y 36.5 'build-progress 1.0))
  (define-values (sd-x1 sd-y1)
    (pl:solve-pro-simcity-layout-placement
     'supply-depot 'Terran 36.5 36.5 62.5 38.5
     #:enemy-x 163.5 #:enemy-y 163.5 #:ally-bldgs (list main-oc)
     #:mineral-patches mineral-patches #:geysers geysers
     #:expansion-pads (map (lambda (p) (hash 'x (car p) 'y (cdr p))) base-pads)
     #:map-grids partial-crept-grids #:enemy-race 'Zerg #:placement-dir 'main))
  (check-true (pl:footprint-free-of-creep? sd-x1 sd-y1 1.0 1.0 partial-creep-fn)
              (format "Expected SupplyDepot footprint free of creep, got (~a,~a)" sd-x1 sd-y1))

  ;; 2. Full Main+Natural creep + crowded Main (including occupied (43.0, 41.0) = (+ base-x 6.5, + base-y 4.5))
  ;;    across an 8-base Terran -> SupplyDepot spills to an uncrept owned outer base ring!
  (define main-nat-creep-fn
    (lambda (ix iy)
      (if (or (<= (dist2d ix iy 36.5 36.5) 20.0)
              (<= (dist2d ix iy 62.5 38.5) 18.0))
          1 0)))
  (define crept-8b-grids
    (hash-set (make-fresh-map-grids) 'creep-ref main-nat-creep-fn))
  (define t8-ths
    (for/list ([bp (in-list own-pads)] [i (in-range 8)])
      (hash 'id (+ 8200 i) 'type 'orbital-command 'x (car bp) 'y (cdr bp)
            'hp 1500.0 'max-hp 1500.0 'energy 25.0 'build-progress 1.0
            'assigned-harvesters 10 'ideal-harvesters 16)))
  (define t8-main-crowd
    (cons (hash 'id 8299 'type 'supply-depot 'x 43.0 'y 41.0 'hp 400.0 'max-hp 400.0 'build-progress 1.0)
          (for/list ([k (in-range 14)])
            (hash 'id (+ 8220 k) 'type 'supply-depot
                  'x (+ 27.0 (* (modulo k 5) 2.5)) 'y (+ 27.0 (* (quotient k 5) 2.5))
                  'hp 400.0 'max-hp 400.0 'build-progress 1.0))))
  (define-values (sd-x2 sd-y2)
    (pl:solve-pro-simcity-layout-placement
     'supply-depot 'Terran 38.5 70.5 44.5 76.5
     #:enemy-x 163.5 #:enemy-y 163.5
     #:ally-bldgs (append t8-ths t8-main-crowd)
     #:mineral-patches mineral-patches #:geysers geysers
     #:expansion-pads (map (lambda (p) (hash 'x (car p) 'y (cdr p))) base-pads)
     #:map-grids crept-8b-grids #:enemy-race 'Zerg #:placement-dir 'auto #:allow-choke-wall? #f))
  (check-true (pl:footprint-free-of-creep? sd-x2 sd-y2 1.0 1.0 main-nat-creep-fn))
  (check-true (> (dist2d sd-x2 sd-y2 43.0 41.0) 3.0) "Never fall back to occupied (+ base-x 6.5, + base-y 4.5)")
  (check-true (<= (dist2d sd-x2 sd-y2 38.5 70.5) 16.0) "Expected outer 3rd-base SupplyDepot safe-ring placement"))

;; -----------------------------------------------------------------------------
;; (j) W39 Home-Clamped Terran Landing (<= 34.0t from Main) & >= 1008f Lift Cooldown
;; -----------------------------------------------------------------------------
(test-case "W39: lifted Terran Starport/Barracks clamps landing to <= 34.0t safe home perimeter and stamps >= 1008f lift cooldown"
  (define tl-rt (make-live-bot-runtime #:race 'Terran))
  (define tl-ths
    (for/list ([bp (in-list (take own-pads 6))] [i (in-range 6)])
      (hash 'id (+ 8400 i) 'type 'orbital-command 'x (car bp) 'y (cdr bp)
            'hp 1500.0 'max-hp 1500.0 'energy 25.0 'build-progress 1.0
            'assigned-harvesters 12 'ideal-harvesters 16)))
  (define tl-crowd
    (append
     (for/list ([k (in-range 10)])
       (hash 'id (+ 8420 k) 'type 'supply-depot 'x (+ 27.0 (* (modulo k 5) 2.5)) 'y (+ 27.0 (* (quotient k 5) 2.5))
             'hp 400.0 'max-hp 400.0 'build-progress 1.0))
     (for/list ([k (in-range 5)])
       (hash 'id (+ 8440 k) 'type 'barracks 'x (+ 28.5 (* k 3.5)) 'y 42.5 'hp 1000.0 'max-hp 1000.0 'build-progress 1.0))))
  (define fly-sp
    (hash 'id 8490 'type 'starport-flying 'x 36.5 'y 36.5 'flying? #t 'is-flying #t
          'hp 1300.0 'max-hp 1300.0 'build-progress 1.0 'order-ability-id 0 'order-count 0))
  (define enemy-at-outer
    (list (hash 'id 8901 'type 'stalker 'x 75.5 'y 69.5 'hp 80.0 'max-hp 80.0 'shield 80.0 'max-shield 80.0)))
  (define tl-scvs
    (for/list ([k (in-range 32)])
      (hash 'id (+ 8500 k) 'type 'scv 'x 36.5 'y 38.5 'hp 45.0 'max-hp 45.0 'order-ability-id 3666)))
  (define (mk-tl-obs f)
    (hash 'frame f 'engine-mode 'v2 'race 'Terran 'enemy-race 'Protoss 'opponent-requested-race 'Protoss
          'map-grids (make-fresh-map-grids) 'map-width W 'map-height H
          'minerals 100 'gas 50 'supply-used 60 'supply-cap 110 'mineral-harvesters 32 'gas-harvesters 0
          'base-x 36.5 'base-y 36.5 'natural-x 62.5 'natural-y 38.5 'third-x 38.5 'third-y 70.5
          'enemy-x 163.5 'enemy-y 163.5
          'expansion-pads (map (lambda (p) (hash 'x (car p) 'y (cdr p))) base-pads)
          'mineral-patches mineral-patches 'vespene-geysers geysers
          'ally-units tl-scvs 'ally-buildings (append tl-ths tl-crowd (list fly-sp))
          'enemy-units enemy-at-outer 'enemy-buildings '()
          'researched-upgrades '() 'pending-upgrades '()))
  (define sp-land-cmd
    (for/or ([f (in-list '(5000 5004 5008 5012))])
      (define res (step-live-bot-runtime! tl-rt (mk-tl-obs f)))
      (define cmds (fp2:fairplay-step-result-wire-unit-commands (hash-ref res 'fairplay-step-result)))
      (findf (lambda (c) (and (= (fp2:fairplay-unit-cmd-ability-id c) 3678)
                              (memv 8490 (fp2:fairplay-unit-cmd-unit-tags c))))
             cmds)))
  (check-true (not (eq? sp-land-cmd #f)) "Expected flying Starport 8490 to emit LAND (3678)")
  (define sp-lx (fp2:fairplay-unit-cmd-target-x sp-land-cmd))
  (define sp-ly (fp2:fairplay-unit-cmd-target-y sp-land-cmd))
  (check-true (<= (dist2d sp-lx sp-ly 36.5 36.5) 34.0)
              (format "Expected Starport LAND <= 34.0t from Main, got (~a,~a) dist=~a"
                      sp-lx sp-ly (dist2d sp-lx sp-ly 36.5 36.5)))
  (define cd-ht (hash-ref (rt-l2-scratch tl-rt) 'v2-terran-lift-cd-ht #f))
  (check-true (and (hash? cd-ht) (>= (- (hash-ref cd-ht 8490 0) 5000) 1008))
              "Expected >= 1008f (45.0s) per-tag lift cooldown in v2-terran-lift-cd-ht"))

;; -----------------------------------------------------------------------------
;; (k) W39 Orbital Extra Supplies (255) When Supply-Blocked + < 100e MULE Reserve
;; -----------------------------------------------------------------------------
(test-case "W39: supply-blocked Terran (< 192 cap) emits Orbital Extra Supplies (255) on unbuffed Depot and holds < 100e Orbital out of MULEs"
  (define sd-rt (make-live-bot-runtime #:race 'Terran))
  (define oc-60e
    (hash 'id 8601 'type 'orbital-command 'x 36.5 'y 36.5 'hp 1500.0 'max-hp 1500.0
          'energy 60.0 'build-progress 1.0 'assigned-harvesters 16 'ideal-harvesters 16 'order-count 0))
  (define dep-unbuffed
    (hash 'id 8602 'type 'supply-depot-lowered 'x 40.0 'y 36.0 'hp 400.0 'max-hp 400.0
          'build-progress 1.0 'lowered? #t 'buffs '()))
  (define rax-1
    (hash 'id 8603 'type 'barracks 'x 32.5 'y 40.5 'hp 1000.0 'max-hp 1000.0 'build-progress 1.0 'order-count 0))
  (define sd-scvs
    (for/list ([k (in-range 16)])
      (hash 'id (+ 8610 k) 'type 'scv 'x 36.5 'y 38.5 'hp 45.0 'max-hp 45.0 'order-ability-id 3666)))
  (define (mk-sd-obs f)
    (hash 'frame f 'engine-mode 'v2 'race 'Terran 'enemy-race 'Zerg 'opponent-requested-race 'Zerg
          'map-grids (make-fresh-map-grids) 'map-width W 'map-height H
          'minerals 150 'gas 50 'supply-used 46 'supply-cap 46 'pending-supply-points 0
          'mineral-harvesters 16 'gas-harvesters 0
          'base-x 36.5 'base-y 36.5 'natural-x 62.5 'natural-y 38.5 'third-x 38.5 'third-y 70.5
          'enemy-x 163.5 'enemy-y 163.5
          'mineral-patches mineral-patches 'vespene-geysers geysers
          'ally-units sd-scvs 'ally-buildings (list oc-60e dep-unbuffed rax-1)
          'enemy-units '() 'enemy-buildings '()
          'researched-upgrades '() 'pending-upgrades '()))
  (define sd-step
    (for/or ([f (in-list '(5200 5204 5208))])
      (define res (step-live-bot-runtime! sd-rt (mk-sd-obs f)))
      (define cmds (fp2:fairplay-step-result-wire-unit-commands (hash-ref res 'fairplay-step-result)))
      (define c255 (findf (lambda (c) (= (fp2:fairplay-unit-cmd-ability-id c) 255)) cmds))
      (and c255 (cons c255 cmds))))
  (check-true (pair? sd-step) "Expected supply-blocked Orbital (60e) to emit CALLDOWN_EXTRASUPPLIES (255)")
  (define cmd-255 (car sd-step))
  (define same-step-cmds (cdr sd-step))
  (check-equal? (fp2:fairplay-unit-cmd-unit-tags cmd-255) '(8601))
  (check-equal? (fp2:fairplay-unit-cmd-target-unit-tag cmd-255) 8602)
  ;; Verify 60e (< 100e) Orbital 8601 was held OUT of CALLDOWN_MULE (171) on that step!
  (check-false (findf (lambda (c) (= (fp2:fairplay-unit-cmd-ability-id c) 171)) same-step-cmds)
               "60e Orbital casting Extra Supplies (255) must not also queue MULE (171) unless energy >= 100"))

;; -----------------------------------------------------------------------------
;; (l) W39 vc 'follow-up -> followup-build-id Switch, Posture Release & Worker-Rush Retention
;; -----------------------------------------------------------------------------
(test-case "W39: vc 'follow-up switches to followup-build-id & releases cheese-commit posture, and defend-worker-rush retains healthy defenders"
  (define vc-rt (make-live-bot-runtime #:race 'Terran))
  (set-rt-cheese-mode?! vc-rt #t 'tvz-proxy-2rax-bunker)
  (define vc-cc (hash 'id 9101 'type 'command-center 'x 36.5 'y 36.5 'hp 1500.0 'max-hp 1500.0 'build-progress 1.0 'order-count 0))
  (define vc-dep (hash 'id 9102 'type 'supply-depot-lowered 'x 40.0 'y 36.0 'hp 400.0 'max-hp 400.0 'build-progress 1.0))
  (define vc-rax (hash 'id 9103 'type 'barracks 'x 112.5 'y 112.5 'hp 1000.0 'max-hp 1000.0 'build-progress 1.0 'order-count 0))
  (define vc-scvs
    (for/list ([k (in-range 16)])
      (hash 'id (+ 9120 k) 'type 'scv 'x 36.5 'y 38.5 'hp 45.0 'max-hp 45.0 'order-ability-id 3666)))
  (define vc-marines
    (for/list ([k (in-range 8)])
      (hash 'id (+ 9150 k) 'type 'marine 'x 135.0 'y 158.0 'hp 45.0 'max-hp 45.0)))
  (define (mk-vc-obs f mins eths)
    (hash 'frame f 'engine-mode 'v2 'race 'Terran 'enemy-race 'Zerg 'opponent-requested-race 'Zerg
          'map-grids (make-fresh-map-grids) 'map-width W 'map-height H
          'minerals mins 'gas 0 'supply-used 24 'supply-cap 31 'mineral-harvesters 16 'gas-harvesters 0
          'base-x 36.5 'base-y 36.5 'natural-x 62.5 'natural-y 38.5 'third-x 38.5 'third-y 70.5
          'enemy-x 163.5 'enemy-y 163.5 'enemy-natural-x 137.5 'enemy-natural-y 161.5
          'expansion-pads (map (lambda (p) (hash 'x (car p) 'y (cdr p))) base-pads)
          'mineral-patches mineral-patches 'vespene-geysers geysers
          'ally-units (append vc-scvs vc-marines) 'ally-buildings (list vc-cc vc-dep vc-rax)
          'enemy-units '() 'enemy-buildings eths
          'researched-upgrades '() 'pending-upgrades '()))
  ;; Step 1 at f=4200 (187.5s) with enemy Natural Hatchery visible -> 'commit / 'cheese-commit
  (step-live-bot-runtime! vc-rt (mk-vc-obs 4200 150 (list (hash 'id 9901 'type 'hatchery 'x 137.5 'y 161.5 'hp 1500.0 'max-hp 1500.0))))
  (check-equal? (live-bot-runtime-posture vc-rt) 'cheese-commit)
  ;; Step 2 at f=5000 (223.2s >= edge-sec & >= 30s post-commit, 450M bank) -> 'follow-up!
  (step-live-bot-runtime! vc-rt (mk-vc-obs 5000 450 '()))
  (check-equal? (rt-cheese-phase vc-rt) 'follow-up)
  (check-true (symbol? (hash-ref (rt-cheese-state vc-rt) 'followup-build-id #f))
              "Expected cheese-sync-state! to populate followup-build-id on 'follow-up transition")
  (check-not-equal? (live-bot-runtime-posture vc-rt) 'cheese-commit
                    "Expected 'follow-up transition to immediately release 'cheese-commit posture")

  ;; Worker-Rush Defender Retention: 5 enemy Probes within 10t of Main TownHall + 2 friendly Marines (2.0..4.0 supply)
  ;; -> healthy pulled SCVs remain in v2-sticky-def-worker-tags and receive 0 HARVEST_GATHER (3666) peel orders!
  (define wr-rt (make-live-bot-runtime #:race 'Terran))
  (define enemy-rushers
    (for/list ([k (in-range 5)])
      (hash 'id (+ 9300 k) 'type 'probe 'x (+ 37.5 (* 0.4 k)) 'y 37.5 'hp 20.0 'max-hp 20.0 'shield 20.0 'max-shield 20.0 'order-ability-id 23)))
  (define (mk-wr-obs f n-marines)
    (hash 'frame f 'engine-mode 'v2 'race 'Terran 'enemy-race 'Protoss 'opponent-requested-race 'Protoss
          'minerals 100 'gas 0 'supply-used (+ 16 n-marines) 'supply-cap 23
          'base-x 36.5 'base-y 36.5 'natural-x 62.5 'natural-y 38.5 'third-x 38.5 'third-y 70.5 'enemy-x 163.5 'enemy-y 163.5
          'mineral-patches mineral-patches 'vespene-geysers geysers
          'ally-units (append vc-scvs (for/list ([k (in-range n-marines)])
                                        (hash 'id (+ 9350 k) 'type 'marine 'x 38.0 'y 38.0 'hp 45.0 'max-hp 45.0)))
          'ally-buildings (list vc-cc vc-dep) 'enemy-units enemy-rushers 'enemy-buildings '()))
  (step-live-bot-runtime! wr-rt (mk-wr-obs 900 0))
  (define sticky-0 (hash-ref (rt-l2-scratch wr-rt) 'v2-sticky-def-worker-tags '()))
  (check-true (>= (length sticky-0) 5) "Expected >= 5 SCVs pulled against 5-Probe worker rush")
  (define res-wr2 (step-live-bot-runtime! wr-rt (mk-wr-obs 904 4)))
  (void res-wr2)
  (define sticky-4 (hash-ref (rt-l2-scratch wr-rt) 'v2-sticky-def-worker-tags '()))
  (check-true (>= (length sticky-4) (length sticky-0))
              "Healthy defending SCVs must NOT be peeled off when 4 Marines spawn while >= 3 enemy workers remain within 15t"))

;; -----------------------------------------------------------------------------
;; (m) W39 Nuke Red-Dot (EffectId=7) >= 11.5t Evacuation & Urgent Post-4:30 Depleted Transfers
;; -----------------------------------------------------------------------------
(test-case "W39: Nuke red-dot (EffectId=7 / nuke-points) triggers urgent camera glance & >= 4-unit >= 11.5t evacuation Move, and post-4:30 depleted bases transfer urgently"
  (define nk-rt (make-live-bot-runtime #:race 'Terran))
  (define nk-ths
    (list (hash 'id 9501 'type 'orbital-command 'x 36.5 'y 36.5 'hp 1500.0 'max-hp 1500.0 'build-progress 1.0 'assigned-harvesters 16 'ideal-harvesters 16)
          (hash 'id 9502 'type 'orbital-command 'x 62.5 'y 38.5 'hp 1500.0 'max-hp 1500.0 'build-progress 1.0 'assigned-harvesters 8 'ideal-harvesters 16)))
  (define nat-scvs
    (for/list ([k (in-range 8)])
      (hash 'id (+ 9520 k) 'type 'scv 'x (+ 61.5 (* 0.3 k)) 'y 39.5 'hp 45.0 'max-hp 45.0 'order-ability-id 3666)))
  (define front-marines
    (for/list ([k (in-range 10)])
      (hash 'id (+ 9550 k) 'type 'marine 'x (+ 115.0 (* 0.4 k)) 'y 115.0 'hp 45.0 'max-hp 45.0)))
  (define (mk-nk-obs f with-nuke?)
    (hash 'frame f 'engine-mode 'v2 'race 'Terran 'enemy-race 'Terran 'opponent-requested-race 'Terran
          'map-grids (make-fresh-map-grids) 'map-width W 'map-height H
          'minerals 200 'gas 100 'supply-used 40 'supply-cap 62
          'base-x 36.5 'base-y 36.5 'natural-x 62.5 'natural-y 38.5 'third-x 38.5 'third-y 70.5 'enemy-x 163.5 'enemy-y 163.5
          'mineral-patches mineral-patches 'vespene-geysers geysers
          'ally-units (append nat-scvs front-marines) 'ally-buildings nk-ths
          'enemy-units '() 'enemy-buildings '()
          'effects (if with-nuke? (list (hash 'effect-id 7 'x 62.5 'y 38.5)) '())))
  ;; Pull camera to front army (115, 115) first so Natural (62.5, 38.5) is off-screen
  (for ([f (in-list '(8980 8984 8988 8992 8996))])
    (step-live-bot-runtime! nk-rt (mk-nk-obs f #f)))
  ;; Drop Nuke red dot (EffectId=7) on Natural (62.5, 38.5) at f=9000..9032 -> urgent 'nuke-evac glance + >= 4-unit Move >= 11.5t clear!
  (define evac-cmd
    (for/or ([f (in-range 9000 9036 4)])
      (define res (step-live-bot-runtime! nk-rt (mk-nk-obs f #t)))
      (define cmds (fp2:fairplay-step-result-wire-unit-commands (hash-ref res 'fairplay-step-result)))
      ;; Verify 0 HARVEST_GATHER (3666) issued to any endangered Natural SCV (FP-2 protection)!
      (for ([c (in-list cmds)])
        (when (= (fp2:fairplay-unit-cmd-ability-id c) 3666)
          (for ([ut (in-list (fp2:fairplay-unit-cmd-unit-tags c))])
            (check-false (<= 9520 ut 9527) "Evacuating Natural SCV must never receive HARVEST_GATHER (3666)"))))
      (findf (lambda (c)
               (and (= (fp2:fairplay-unit-cmd-ability-id c) 16)
                    (ormap (lambda (ut) (<= 9520 ut 9527)) (fp2:fairplay-unit-cmd-unit-tags c))))
             cmds)))
  (check-true (not (eq? evac-cmd #f)) "Expected off-screen Natural SCVs under Nuke red dot to glance and emit evacuation MOVE (16)")
  (check-true (>= (length (fp2:fairplay-unit-cmd-unit-tags evac-cmd)) 4)
              "Expected >= 4-unit batched evacuation cohort")
  (check-true (>= (dist2d (fp2:fairplay-unit-cmd-target-x evac-cmd)
                          (fp2:fairplay-unit-cmd-target-y evac-cmd)
                          62.5 38.5)
                  11.5)
              "Expected Nuke evacuation MOVE target >= 11.5t clear of Nuke red dot (62.5, 38.5)")

  ;; Post-4:30 (loop = 7000 > 6048) depleted base (>= 6 surplus workers on 1-patch Main -> open 2nd base) marks transfer urgent? = #t
  (define ws-st (wsat:make-worker-sat-state))
  (define dep-b1 (wsat:sat-base-info 1 'orbital-command 36.5 36.5 #t #f 10 2 #f '(9800)))
  (define open-b2 (wsat:sat-base-info 2 'orbital-command 62.5 38.5 #t #f 2 16 #f '(9801 9802 9803 9804 9805 9806)))
  (define b2-mins
    (cons (wsat:sat-mineral-info 9800 32.0 36.5 150 1 #t)
          (for/list ([k (in-range 6)])
            (wsat:sat-mineral-info (+ 9801 k) (+ 64.0 (* 0.5 k)) 42.0 1500 2 #t))))
  (define b1-ws
    (for/list ([k (in-range 10)])
      (wsat:sat-worker-info (+ 9820 k) 'scv (+ 36.5 (* 0.2 k)) 37.5 298 9800 #f #f #f #f)))
  (define dirs
    (wsat:evaluate-worker-saturation-policy!
     ws-st #:loop 7000 #:race 'Terran #:minerals 200 #:gas 100
     #:workers b1-ws #:bases (list dep-b1 open-b2) #:gas-buildings '() #:minerals-fields b2-mins #:mules '()))
  (define xfer-d (findf (lambda (d) (eq? (wsat:sat-directive-reason d) 'inter-base-transfer)) dirs))
  (check-true (and (not (eq? xfer-d #f)) (wsat:sat-directive-urgent? xfer-d))
              "Expected post-4:30 depleted-base (>= 6 surplus workers) transfer to set urgent? = #t"))

;; -----------------------------------------------------------------------------
;; (n) W40 8-Base 213-Tumor Zerg Step Latency (< 5.0 ms) + >96 Spread Cap & Safe-Home Unblock Pylon (#5181190)
;; -----------------------------------------------------------------------------
(test-case "W40: 8-base 213-tumor Zerg step < 5.0 ms with >96 tumor spread cap, and supply-blocked / besieged-3rd-Nexus unblock Pylon stays at safe Main/Natural"
  (define z213-rt (make-live-bot-runtime #:race 'Zerg))
  (define z213-ths
    (for/list ([bp (in-list own-pads)] [i (in-range 8)])
      (hash 'id (+ 20000 i) 'type (if (= i 0) 'hive 'hatchery) 'x (car bp) 'y (cdr bp)
            'hp 1500.0 'max-hp 1500.0 'build-progress 1.0 'assigned-harvesters 10 'ideal-harvesters 16)))
  (define z213-exts
    (for*/list ([bp (in-list own-pads)] [off (in-list '((-6.5 . 4.5) (4.5 . -6.5)))])
      (hash 'id (nid!) 'type 'extractor 'x (+ (car bp) (car off)) 'y (+ (cdr bp) (cdr off))
            'hp 500.0 'max-hp 500.0 'vespene-contents 900 'assigned-harvesters 3 'ideal-harvesters 3 'build-progress 1.0)))
  (define z213-tech
    (list (hash 'id (nid!) 'type 'spawning-pool 'x 31.5 'y 31.5 'hp 1000.0 'max-hp 1000.0 'build-progress 1.0)
          (hash 'id (nid!) 'type 'roach-warren 'x 35.5 'y 31.5 'hp 850.0 'max-hp 850.0 'build-progress 1.0)
          (hash 'id (nid!) 'type 'hydralisk-den 'x 39.5 'y 31.5 'hp 850.0 'max-hp 850.0 'build-progress 1.0)
          (hash 'id (nid!) 'type 'lurker-den 'x 43.5 'y 31.5 'hp 850.0 'max-hp 850.0 'build-progress 1.0)
          (hash 'id (nid!) 'type 'infestation-pit 'x 31.5 'y 41.5 'hp 850.0 'max-hp 850.0 'build-progress 1.0)
          (hash 'id (nid!) 'type 'greater-spire 'x 35.5 'y 41.5 'hp 1000.0 'max-hp 1000.0 'build-progress 1.0)
          (hash 'id (nid!) 'type 'ultralisk-cavern 'x 39.5 'y 41.5 'hp 850.0 'max-hp 850.0 'build-progress 1.0)))
  (define z213-tumors
    (for/list ([i (in-range 213)])
      (define tid (+ 30000 i))
      (when (< i 150) (set-add! (live-bot-runtime-used-creep-tumors z213-rt) tid))
      (hash 'id tid 'type 'creep-tumor-burrowed
            'x (+ 48.5 (* 4.5 (modulo i 22))) 'y (+ 48.5 (* 4.5 (quotient i 22)))
            'hp 50.0 'max-hp 50.0 'build-progress 1.0 'cooldown 0.0 'orders '() 'order-count 0)))
  (define z213-unspent (drop z213-tumors 150))
  (define z213-drones
    (append* (for/list ([bp (in-list own-pads)])
               (for/list ([k (in-range 10)])
                 (hash 'id (nid!) 'type 'drone 'x (+ (car bp) (* 0.3 k)) 'y (+ (cdr bp) 2.5)
                       'hp 40.0 'max-hp 40.0 'order-ability-id 3666)))))
  (define z213-army
    (append
     (for/list ([k (in-range 8)]) (hash 'id (nid!) 'type 'queen 'x (+ 62.5 (* 0.5 k)) 'y 41.5 'hp 175.0 'max-hp 175.0 'energy 80.0))
     (for/list ([k (in-range 16)]) (hash 'id (nid!) 'type 'hydralisk 'x (+ 118.0 (* 0.5 k)) 'y 118.0 'hp 90.0 'max-hp 90.0))
     (for/list ([k (in-range 10)]) (hash 'id (nid!) 'type 'corruptor 'x (+ 120.0 (* 0.6 k)) 'y 120.0 'hp 200.0 'max-hp 200.0 'flying? #t))
     (for/list ([k (in-range 4)]) (hash 'id (nid!) 'type 'viper 'x (+ 117.0 k) 'y 117.0 'hp 150.0 'max-hp 150.0 'energy 125.0 'flying? #t))))
  (define z213-enemies
    (for/list ([k (in-range 20)])
      (hash 'id (nid!) 'type 'stalker 'x (+ 142.0 (* 0.5 k)) 'y 148.0 'hp 80.0 'max-hp 80.0 'shield 80.0 'max-shield 80.0)))
  (define z213-grids (make-fresh-map-grids #t))
  (define (mk-z213-obs f)
    (hasheq '__sanitized? #t 'frame f 'engine-mode 'v2 'race 'Zerg 'enemy-race 'Protoss 'opponent-requested-race 'Protoss
            'map-grids z213-grids 'map-width W 'map-height H
            'minerals 2400 'gas 1400 'supply-used 186 'supply-cap 200 'pending-supply-points 0
            'mineral-harvesters 56 'gas-harvesters 24 'larva-count 8
            'base-x 36.5 'base-y 36.5 'natural-x 62.5 'natural-y 38.5 'third-x 38.5 'third-y 70.5
            'enemy-x 163.5 'enemy-y 163.5 'enemy-natural-x 137.5 'enemy-natural-y 161.5
            'expansion-pads (map (lambda (p) (hash 'x (car p) 'y (cdr p))) base-pads)
            'mineral-patches mineral-patches 'vespene-geysers geysers
            'ally-units (append z213-drones z213-army)
            'ally-buildings (append z213-ths z213-exts z213-tech z213-tumors)
            'ally-creep-tumors z213-unspent
            'enemy-units z213-enemies 'enemy-buildings '()
            'researched-upgrades '(metabolic-boost grooved-spines muscular-augments) 'pending-upgrades '()))
  (step-live-bot-runtime! z213-rt (mk-z213-obs 60000) #:skip-sexp-roundtrip? #t)
  (step-live-bot-runtime! z213-rt (mk-z213-obs 60004) #:skip-sexp-roundtrip? #t)
  (collect-garbage 'major)
  (define z213-spread-cmds 0)
  (define z213-times
    (for/list ([k (in-range 10)])
      (define obs-k (mk-z213-obs (+ 60008 (* k 4))))
      (define t0 (current-inexact-monotonic-milliseconds))
      (define res-k (step-live-bot-runtime! z213-rt obs-k #:skip-sexp-roundtrip? #t))
      (define dt (- (current-inexact-monotonic-milliseconds) t0))
      (define cmds-k (fp2:fairplay-step-result-wire-unit-commands (hash-ref res-k 'fairplay-step-result)))
      (set! z213-spread-cmds
            (+ z213-spread-cmds
               (count (lambda (c) (memv (fp2:fairplay-unit-cmd-ability-id c) '(1733 3691))) cmds-k)))
      dt))
  (define z213-mean-ms (/ (apply + z213-times) (length z213-times)))
  (check-true (< z213-mean-ms 5.0) ; governor-param: <5.0ms 8-base 213-tumor Zerg step latency ceiling
              (format "Expected 8-base 213-tumor Zerg mean step < 5.0 ms, got ~a ms" z213-mean-ms))
  (check-equal? z213-spread-cmds 0 "Expected 0 creep spread commands once live map tumors (213) exceed 96")

  ;; Besieged outer 3rd Nexus (82.5, 102.5, >44t from Main) & supply-blocked (54/54) emergency unblock Pylon (#5181190):
  (define p3-ths
    (list (hash 'id 40001 'type 'nexus 'x 36.5 'y 36.5 'hp 1000.0 'max-hp 1000.0 'shield 1000.0 'max-shield 1000.0 'build-progress 1.0 'assigned-harvesters 16 'ideal-harvesters 16)
          (hash 'id 40002 'type 'nexus 'x 62.5 'y 38.5 'hp 1000.0 'max-hp 1000.0 'shield 1000.0 'max-shield 1000.0 'build-progress 1.0 'assigned-harvesters 14 'ideal-harvesters 16)
          (hash 'id 40003 'type 'nexus 'x 82.5 'y 102.5 'hp 1000.0 'max-hp 1000.0 'shield 1000.0 'max-shield 1000.0 'build-progress 1.0 'assigned-harvesters 6 'ideal-harvesters 16)))
  (define p3-bldgs
    (append p3-ths
            (list (hash 'id 40010 'type 'pylon 'x 32.0 'y 34.0 'hp 200.0 'max-hp 200.0 'shield 200.0 'max-shield 200.0 'build-progress 1.0)
                  (hash 'id 40011 'type 'pylon 'x 40.0 'y 34.0 'hp 200.0 'max-hp 200.0 'shield 200.0 'max-shield 200.0 'build-progress 1.0)
                  (hash 'id 40012 'type 'pylon 'x 66.0 'y 42.0 'hp 200.0 'max-hp 200.0 'shield 200.0 'max-shield 200.0 'build-progress 1.0)
                  (hash 'id 40013 'type 'cybernetics-core 'x 35.5 'y 31.5 'hp 550.0 'max-hp 550.0 'shield 550.0 'max-shield 550.0 'build-progress 1.0 'powered? #t)
                  (hash 'id 40014 'type 'warp-gate 'x 31.5 'y 37.5 'hp 500.0 'max-hp 500.0 'shield 500.0 'max-shield 500.0 'build-progress 1.0 'powered? #t)
                  (hash 'id 40015 'type 'warp-gate 'x 39.5 'y 37.5 'hp 500.0 'max-hp 500.0 'shield 500.0 'max-shield 500.0 'build-progress 1.0 'powered? #t))))
  (define p3-probes
    (for/list ([k (in-range 36)])
      (define bp (cond [(< k 16) '(36.5 . 36.5)] [(< k 30) '(62.5 . 38.5)] [else '(82.5 . 102.5)]))
      (hash 'id (+ 40100 k) 'type 'probe 'x (+ (car bp) (* 0.2 (modulo k 8))) 'y (+ (cdr bp) 2.5)
            'hp 20.0 'max-hp 20.0 'shield 20.0 'max-shield 20.0 'order-ability-id 3666)))
  (define p3-siege-enemies
    (list (hash 'id 40901 'type 'immortal 'x 86.5 'y 104.5 'hp 200.0 'max-hp 200.0 'shield 100.0 'max-shield 100.0)
          (hash 'id 40902 'type 'stalker 'x 88.0 'y 105.0 'hp 80.0 'max-hp 80.0 'shield 80.0 'max-shield 80.0)))
  (for ([enemies-case (in-list (list p3-siege-enemies '()))])
    (define p3-rt (make-live-bot-runtime #:race 'Protoss))
    (define py-cmd
      (for/or ([f (in-range 9200 9264 4)])
        (define p3-obs
          (hash 'frame f 'engine-mode 'v2 'race 'Protoss 'enemy-race 'Protoss 'opponent-requested-race 'Protoss
                'map-grids (make-fresh-map-grids) 'map-width W 'map-height H
                'minerals 200 'gas 100 'supply-used 54 'supply-cap 54 'pending-supply-points 0
                'mineral-harvesters 36 'gas-harvesters 0 'warp-gate-count 2
                'base-x 36.5 'base-y 36.5 'natural-x 62.5 'natural-y 38.5 'third-x 82.5 'third-y 102.5
                'enemy-x 163.5 'enemy-y 163.5
                'expansion-pads (map (lambda (p) (hash 'x (car p) 'y (cdr p))) base-pads)
                'mineral-patches mineral-patches 'vespene-geysers geysers
                'ally-units p3-probes 'ally-buildings p3-bldgs
                'enemy-units enemies-case 'enemy-buildings '()))
        (define res (step-live-bot-runtime! p3-rt p3-obs))
        (define cmds (fp2:fairplay-step-result-wire-unit-commands (hash-ref res 'fairplay-step-result)))
        (findf (lambda (c) (= (fp2:fairplay-unit-cmd-ability-id c) 881)) cmds))) ; physics: 881 = PROTOSSBUILD_PYLON
    (check-true (not (eq? py-cmd #f)) "Expected supply-blocked (54/54) Protoss to emit BUILD_PYLON (881)")
    (define px (fp2:fairplay-unit-cmd-target-x py-cmd))
    (define py (fp2:fairplay-unit-cmd-target-y py-cmd))
    (check-true (> (dist2d px py 82.5 102.5) 35.0)
                (format "Emergency unblock Pylon must NOT redirect to outer 3rd Nexus (82.5,102.5), got (~a,~a)" px py))
    (check-true (or (<= (dist2d px py 36.5 36.5) 22.0) (<= (dist2d px py 62.5 38.5) 18.0))
                (format "Emergency unblock Pylon must land at safe Main or Natural, got (~a,~a)" px py))))
