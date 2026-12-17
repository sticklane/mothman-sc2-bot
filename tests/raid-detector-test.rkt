#lang racket/base

(require rackunit racket/list racket/match racket/math "../lib/bot-runtime.rkt"
         (only-in "../lib/sc2-placement.rkt" cacheable-simcity-site?)
         "../lib/perception/frame-perception.rkt"
         "../lib/macro/macro-types.rkt"
         "../lib/macro/resource-ledger.rkt"
         (only-in "../lib/macro/worker-and-expand-governor.rkt" schedule-first-raid-detector!))

;; Two staffed bases on a flat map. Give the bot exactly enough for one
;; detector and check the actual build action after normal camera arbitration.
(define grids
  (hash 'width 168 'height 168 'pathing-grid (make-bytes (* 168 168) 1)
        'placement-grid (make-bytes (* 168 168) 1)
        'terrain-height (make-bytes (* 168 168) 120)))

(define (unit id type x y [progress 1.0])
  (hash 'id id 'type type 'x x 'y y 'hp 100.0 'max-hp 100.0
        'display-type 1 'build-progress progress 'powered? #t 'order-count 0))

(define (patches start x dir)
  (for/list ([i (in-range 8)])
    (define offset (* (- i 3.5) 0.9))
    (hash 'id (+ start i) 'x (+ x (* dir (+ 4.6 offset)))
          'y (+ 27.9 offset) 'mineral-contents 1500)))

(define (run spec where [threat 'banshee] #:position [position #f])
  (match-define (list race worker th tech detector cost) spec)
  (define rt (make-live-bot-runtime #:race race))
  (define units
    (for/list ([i (in-range 24)])
      (unit (+ 10 i) worker (if (< i 12) 30.0 55.0) (+ 30.0 (* 0.3 (modulo i 12))))))
  (define buildings
    (append
     (list (unit 201 th 32.5 32.5) (unit 202 th 56.5 32.5))
     (case race
       [(Terran) (list (unit 203 'barracks 40.5 36.5) (unit 204 'supply-depot 34.0 37.0)
                       (unit 206 'factory 38.5 30.5))]
       [(Protoss) (cons (unit 204 'pylon 31.0 25.0)
                        (if (eq? where 'unpowered) '() (list (unit 205 'pylon 57.0 25.0))))]
       [else '()])
     (case where
       [(underway) (list (unit 208 detector 54.0 39.0 0.4))]
       [(covered) (list (unit 208 detector 54.0 39.0))]
       [(main-covered) (list (unit 208 detector 30.0 39.0))]
       [(natural-building) (list (unit 208 detector 54.0 39.0 0.4))]
       [else '()])
     (if (eq? where 'no-tech) '() (list (unit 207 tech 36.0 38.0)))))
  (define raider
    (hash-set* (unit 901 threat
                     (if position (car position)
                         (case where [(remote) 120.0] [(main natural-building) 34.0] [else 54.0]))
                     (if position (cdr position) 32.5))
               'flying? (eq? threat 'banshee) 'hallucination? (eq? where 'illusion)
               'display-type (if (eq? where 'snapshot) 2 1)
               'cloak (if (eq? threat 'marine) 3 2)))
  (define obs
    (hash 'race race 'enemy-race (if (eq? threat 'dark-templar) 'Protoss 'Terran)
          'live-obs? #t 'live-game? #t 'mineral-harvesters 24 'gas-harvesters 0
          'minerals (if (eq? where 'short) (sub1 cost) cost) 'gas 100
          'supply-used 34 'supply-cap 62 'map-grids grids
          'ally-units units 'ally-buildings buildings 'enemy-units (list raider) 'enemy-buildings '()
          'base-x 32.5 'base-y 32.5 'nat-x 56.5 'nat-y 32.5
          'natural-x 56.5 'natural-y 32.5 'enemy-x 140.0 'enemy-y 120.0
          'mineral-patches (append (patches 90000 32.5 -1) (patches 90050 56.5 1))
          'expansion-pads '((56.5 . 32.5) (86.5 . 32.5)) 'map-width 168 'map-height 168))
  (define first (step-live-bot-runtime! rt (hash-set obs 'frame 5800)))
  (define summary (hash-ref (hash-ref first 'telemetry) 'priority-summary))
  (define planned (hash-ref summary 'scheduled-ids))
  (define urgent? (and (memq where '(main natural main-covered natural-building)) (not (eq? threat 'marine))))
  (unless (if urgent? (equal? planned (list detector)) (not (memq detector planned)))
    (error 'raid-detector "~a ~a ~a unexpected first budget ~a" race where threat planned))
  (when (and (eq? where 'short) (not (eq? (hash-ref summary 'saving-for) detector)))
    (error 'raid-detector "~a did not save for ~a" race detector))
  (for*/first ([frame '(5800 5804 5808 5812)]
               [act (in-list (hash-ref (if (= frame 5800) first
                                          (step-live-bot-runtime! rt (hash-set obs 'frame frame))) 'actions))]
               #:when (and (memq (car act) '(build build-structure)) (eq? (cadr act) detector)))
    act))

(test-case "Only reuse a layout when it is independent of live fire"
  (for ([tower '(photon-cannon spore-crawler missile-turret)])
    (check-false (cacheable-simcity-site? tower 'mineral-line))
    (check-true (cacheable-simcity-site? tower 'auto)))
  (check-false (cacheable-simcity-site? 'shield-battery 'main)))

(test-case "A main detector covers the mineral line from a safe powered site"
  ;; An uncovered choke competes with the main mineral line. A Banshee
  ;; can also cover the first rear site, so check both attack directions.
  (for ([position '((34.0 . 32.5) (22.0 . 27.5))])
    (define built (run '(Protoss probe nexus forge photon-cannon 150) 'main #:position position))
    (check-not-false built)
    (define x (caddr built))
    (define y (cadddr built))
    (define (distance px py) (sqrt (+ (sqr (- x px)) (sqr (- y py)))))
    (check-true (<= (distance 31.0 25.0) 6.5))
    (check-true (<= (distance 27.9 27.9) 7.0))
    (check-true (> (distance (car position) (cdr position)) 8.0))))

(for ([spec '((Terran scv orbital-command engineering-bay missile-turret 100)
              (Protoss probe nexus forge photon-cannon 150)
              (Zerg drone hatchery spawning-pool spore-crawler 75))])
  (for* ([where '(main natural main-covered natural-building)] [threat '(banshee dark-templar)])
    (define action (run spec where threat))
    (define main? (memq where '(main natural-building)))
    (define (near? x y radius)
      (and action (<= (+ (sqr (- x (caddr action))) (sqr (- y (cadddr action)))) (sqr radius))))
    (unless (and (near? (if main? 27.9 61.1) 27.9 11.0)
                 (or (not (eq? (car spec) 'Protoss)) (near? (if main? 31.0 57.0) 25.0 6.5)))
      (error 'raid-detector "~a ~a ~a failed coverage or power check, got ~a" (car spec) where threat action)))
  (for ([where '(remote no-tech underway covered short illusion snapshot)])
    (when (run spec where) (error 'raid-detector "unexpected ~a build for ~a" (car spec) where)))
  (when (or (run spec 'natural 'marine)
            (and (eq? (car spec) 'Protoss) (run spec 'unpowered)))
    (error 'raid-detector "unexpected ~a response without a threat or power" (car spec))))
(test-case "Walking detector builders protect their own base in the ledger"
  (define workers (for/list ([i (in-range 24)]) (unit (+ 1 i) 'drone (if (< i 12) 32.0 60.0) 33.0)))
  (define homes (list (unit 50 'hatchery 32.5 32.5) (unit 51 'hatchery 60.5 32.5)))
  (define ready (hasheq 'hatchery 2 'spawning-pool 1))
  (define (response sites raid-xs)
    (define enemies (for/list ([x raid-xs] [i (in-naturals 90)]) (unit i 'banshee x 34.0)))
    (define fp (build-frame-perception 6400 workers homes enemies '() #:race 'Zerg))
    (define input
      (macro-step-input
       6400 'Zerg 'Terran 340 125 34 62 0 0 24 0
       ready (hash-set ready 'spore-crawler (max 1 (length sites))) (hasheq 'drone 24)
       #f '() '() (hasheq 'worker 24) (hasheq) (hasheq) #f fp #f #f
       (hasheq 'walking-sites (hasheq 'spore-crawler sites))))
    (define ledger (make-resource-ledger input))
    (schedule-first-raid-detector! ledger input)
    (list (resource-ledger-avail-min ledger)
          (map ledger-request-hint-xy (ledger-committed-requests ledger))))
  (define at-natural '((56.0 . 40.0)))
  (check-equal? (response at-natural '(34.0 61.0)) '(265 ((32.5 . 32.5))))
  (check-equal? (response at-natural '(61.0)) '(340 ()))
  (check-equal? (response '((56.0 . 40.0) (30.0 . 40.0)) '(34.0 61.0)) '(340 ()))
  (check-equal? (response '() '(34.0)) '(340 ())))

(displayln "Raid detector checks passed for Terran, Protoss and Zerg")
