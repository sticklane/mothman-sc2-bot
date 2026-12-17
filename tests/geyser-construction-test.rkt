#lang racket/base

(require rackunit
         "../lib/bot-runtime.rkt"
         "../lib/fairplay/fairplay-types.rkt"
         (only-in "../lib/sc2-protobuf-ws.rkt" sc2-image-grid compute-ground-bfs-distances)
         (only-in "../lib/sc2-placement.rkt" sc2-ground-bfs-dist-at))

;; A worker can approach a geyser but cannot stand on its center tile.
;; Stamp the same 3x3 footprint as the wire reader, then use real ground
;; distances through builder selection and the action governor.
(define (terrain blocked?)
  (define cells (make-bytes (* 128 128) 1))
  (when blocked?
    (for* ([xy '((37 . 33) (47 . 43))]
           [dx (in-range -1 2)] [dy (in-range -1 2)])
      (bytes-set! cells (+ (car xy) dx (* 128 (+ (cdr xy) dy))) 0)))
  (compute-ground-bfs-distances (sc2-image-grid 8 128 128 cells #f #f) 40.5 40.5))

(define (check-gas race blocked? #:attack [attack #f] #:alternative? [alternative? #f])
  (define-values (worker hall gas-building ability)
    (case race
      [(Protoss) (values 'probe 'nexus 'assimilator 882)]
      [(Terran) (values 'scv 'command-center 'refinery 320)]
      [(Zerg) (values 'drone 'hatchery 'extractor 1154)]))
  (define home (terrain blocked?))
  (when blocked?
    (check-false (sc2-ground-bfs-dist-at home 37.5 33.5 1))
    (check-not-false (sc2-ground-bfs-dist-at home 37.5 33.5 2)))
  (define rt (make-live-bot-runtime #:race race))
  (define (unit id type x y)
    (hash 'id id 'type type 'x x 'y y 'hp 40 'max-hp 40 'build-progress 1.0))
  (define patches
    (for/list ([xy '((42 . 33) (47 . 40) (41 . 34) (46 . 35)
                     (45 . 34) (47 . 38) (48 . 39) (47 . 36))]
               [i (in-naturals)])
      (hash-set* (unit (+ 800 i) 'mineral-field (car xy) (+ 0.5 (cdr xy)))
                 'minerals 1500 'mineral-contents 1500)))
  (define target (hash-set (unit 901 'vespene-geyser 37.5 33.5) 'vespene-contents 2250))
  (define second-vent (hash-set (unit 902 'vespene-geyser 47.5 43.5) 'vespene-contents (if alternative? 2250 0)))
  (define miners
    (for/list ([i (in-range 18)])
      (hash-set* (unit (+ 100 i) worker 44.0 (+ 35.5 (* i 0.4)))
                 'order-ability-id 3666 'order-target-id (+ 800 (modulo i 8)))))
  (define structures
    (cons (hash-set* (unit 200 hall 40.5 40.5)
                     'assigned-harvesters 18 'ideal-harvesters 16)
          (case race
            [(Protoss) (list (unit 201 'pylon 34.0 40.0) (unit 202 'gateway 34.5 43.5)
                             (unit 203 'cybernetics-core 37.5 46.5))]
            [(Terran) (list (unit 201 'supply-depot 34.0 40.0) (unit 202 'barracks 34.5 43.5))]
            [(Zerg) (list (unit 201 'spawning-pool 34.0 40.0))])))
  (define built (hash-set* (unit 210 gas-building (if alternative? 47.5 37.5)
                                 (if alternative? 43.5 33.5))
                           'vespene-contents 2250 'assigned-harvesters 0 'ideal-harvesters 3))
  (define ordered? #f)
  (define staffed? #f)
  (for ([f (in-range 1400 1560 4)] #:break staffed?)
    (define covered? (and attack (< f 1440)))
    (define geysers (if ordered? (list (if alternative? target second-vent)) (list target second-vent)))
    (define obs
      (hash 'frame f 'race race 'enemy-race 'Zerg 'opponent-requested-race 'Zerg
            'base-x 40.5 'base-y 40.5 'natural-x 66.5 'natural-y 41.5
            'enemy-x 110.5 'enemy-y 110.5 'map-width 128 'map-height 128
            'our-ground-bfs home 'map-grids (hash 'our-ground-bfs home)
            'army-supply 0 'worker-supply 18 'mineral-harvesters 18 'gas-harvesters 0
            'supply-used 18 'supply-cap 30 'supply-left 12 'minerals 450 'gas 0
            'mineral-patches patches 'geysers geysers 'neutral-units (append patches geysers)
            'ally-buildings (if ordered? (cons built structures) structures)
            'ally-units miners 'enemy-units
            (if covered? (list (unit 401 attack 28.5 33.5)) '())))
    (define out (step-live-bot-runtime! rt obs #:skip-sexp-roundtrip? #t))
    (define step (hash-ref out 'fairplay-step-result))
    (for ([cmd (in-list (fairplay-step-result-wire-unit-commands step))])
      (define id (fairplay-unit-cmd-target-unit-tag cmd))
      (define ab (fairplay-unit-cmd-ability-id cmd))
      (when (and (= ab ability) (or (not alternative?) (not ordered?)))
        (check-eq? (fairplay-unit-cmd-target-kind cmd) 'unit)
        (when covered? (check-not-equal? id 901 "Do not start construction in weapon range"))
        (when alternative? (check-true covered? "Choose an open alternative while the threat remains"))
        (check-equal? id (if alternative? 902 901))
        (check-true (<= 100 (car (fairplay-unit-cmd-unit-tags cmd)) 117))
        (set! ordered? #t))
      (when (and (= ab 3666) (= id 210)) (set! staffed? #t))))
  (check-true ordered? "Send the build command to the live geyser")
  (check-true staffed? "Send a worker to the completed gas structure"))

(for* ([race '(Protoss Terran Zerg)] [blocked? '(#f #t)])
  (test-case (format "~a gas construction and staffing, blocked tiles ~a" race blocked?)
    (check-gas race blocked?)))

(for ([race '(Protoss Terran Zerg)])
  (test-case (format "~a redirects construction to an unguarded vent" race)
    (check-gas race #t #:attack 'siege-tank #:alternative? #t))
  (test-case (format "~a waits for a clear vent and resumes gas construction" race)
    (check-gas race #t #:attack 'siege-tank)))

(module+ test
  (require "../lib/perception/frame-perception.rkt"
           (only-in "../lib/sc2-placement.rkt" preferred-geyser-sites))
  (define main (hasheq 'x 65.5 'y 168.5))
  (define other (hasheq 'x 76.5 'y 178.5))
  (define natural (hasheq 'x 102.5 'y 180.5))
  (define home-xy (cons 72.5 171.5))
  (define outer-xy (cons 98.5 173.5))
  (define (sites vents #:hint [hint home-xy] #:enemy [enemy #f]
                 #:losses [losses '()] #:frame [frame 8000])
    (define fp (build-frame-perception frame '() '() (if enemy (list enemy) '()) '() #:race 'Protoss))
    (preferred-geyser-sites fp 'assimilator vents hint losses frame))
  (define (threat sym x)
    (hash 'id 400 'type sym 'x x 'y 168.5 'hp 100 'max-hp 100 'build-progress 1.0))
  (test-case "A base hint wins over the visible main, but cannot force an unavailable vent"
    (check-equal? (sites (list main natural) #:hint outer-xy) (list natural))
    (check-equal? (sites (list main) #:hint outer-xy) (list main))
    (check-equal? (sites (list main natural) #:hint #f) (list main natural)))
  (test-case "Weapon range includes the gas foundation and excludes air-only weapons"
    (for ([gun (list (threat 'siege-tank 56.5) (threat 'siege-tank-sieged 50.5)
                     (threat 'tempest 53.5))])
      (check-equal? (sites (list main natural) #:enemy gun) (list natural))
      (check-equal? (sites (list main) #:enemy gun) '()))
    (for ([gun (list (threat 'siege-tank 52.0) (threat 'phoenix 62.0))])
      (check-equal? (sites (list main natural) #:enemy gun) (list main))))
  (test-case "After losing sight of the attacker prefer a different vent, even at the same base"
    (define losses (list (vector 65.5 168.5 8200 'assimilator 0.7)))
    (check-equal? (sites (list main natural) #:losses losses) (list natural))
    (check-equal? (sites (list main other natural) #:losses losses) (list other))
    (check-equal? (sites (list main) #:losses losses) (list main))
    (check-equal? (sites (list main natural) #:losses losses #:frame 8200) (list main))))
