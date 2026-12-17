#lang racket/base
(require rackunit
         "../lib/opponent-world-model.rkt"
         (only-in "../lib/sc2-game-constants.rkt"
                  register-sc2-live-unit-data! reset-sc2-live-game-data!)
         (only-in "../lib/sc2-tech-graph.rkt"
                  lookup-sc2-tech-node sc2-tech-node-build-frames
                  lookup-sc2-transition-edge sc2-transition-edge-build-frames))

(define (sight model race f sym progress [snapshot? #f])
  (define b (hasheq 'id 7 'type sym 'x 80.5 'y 83.5 'hp 300
                    'snapshot? snapshot? 'build-progress progress))
  (step-opponent-world-model!
   model (hasheq 'frame f 'enemy-race race 'enemy-buildings (list b)))
  (hash-ref (opponent-world-model-known-bldgs model) 7))

(define (air-eta race sym progress)
  (hash-ref (owm-forward-threat-etas
             (hasheq 'enemy-race race 'frame 4200 'unaccounted-gas 1000
                     'air-rush-dist 112.0 'enemy-buildings
                     (list (hasheq 'type sym 'build-progress progress))))
            'air-harass-eta-sec))

(module+ test
  (for ([spec '((Zerg spire 1600) (Terran starport 800) (Protoss twilight-council 800)
                (Protoss robotics-facility 1040) (Protoss pylon 400)
                (Zerg spawning-pool 1040) (Zerg hatchery 1600) (Zerg nydus-worm 320)
                (Zerg lurker-den 1280) (Terran bunker 640))])
    (define race (car spec))
    (define sym (cadr spec))
    (define duration (caddr spec))
    (test-case (format "A quarter-built ~a has one construction schedule" sym)
      (define rec (sight (make-opponent-world-model race) race 4000 sym 0.25))
      (check-equal? (tracked-enemy-bldg-start-frame rec) (- 4000 (/ duration 4)))
      (check-equal? (tracked-enemy-bldg-ready-frame rec) (+ 4000 (* 3/4 duration)))
      (check-equal? (sc2-tech-node-build-frames (lookup-sc2-tech-node sym)) duration)
      (check-equal? (sc2-transition-edge-build-frames (lookup-sc2-transition-edge sym)) duration)))
  (test-case "Visible construction refreshes the forecast, fog does not"
    (define model (make-opponent-world-model 'Terran))
    (define (observe f bp [snap? #f]) (sight model 'Terran f 'starport bp snap?))
    (define first (observe 4000 0.5))
    (define fog (observe 4150 0.5 #t))
    (define stalled (observe 4300 0.5))
    (check-equal? (tracked-enemy-bldg-ready-frame first) 4400)
    (check-equal? (tracked-enemy-bldg-ready-frame fog) 4400)
    (check-equal? (tracked-enemy-bldg-last-seen-frame fog) 4000)
    (check-equal? (tracked-enemy-bldg-start-frame stalled) 3600)
    (check-equal? (tracked-enemy-bldg-ready-frame stalled) 4700)
    (check-equal? (tracked-enemy-bldg-ready-frame (observe 4700 1.0)) 4700))
  (test-case "First sight in fog still has time left on the building"
    (define model (make-opponent-world-model 'Terran))
    (define rec (sight model 'Terran 4000 'starport 0.5 #t))
    (check-equal? (tracked-enemy-bldg-ready-frame rec) 4400)
    (check-equal? (tracked-enemy-bldg-ready-frame (sight model 'Terran 4600 'starport 0.5 #t)) 4400)
    (check-equal? (tracked-enemy-bldg-ready-frame (sight model 'Terran 4604 'starport 0.75)) 4804))
  (test-case "Forecast a morph from its own progress while retaining the original base start"
    (define model (make-opponent-world-model 'Zerg))
    (define hatch (sight model 'Zerg 2400 'hatchery 1.0))
    (define lair (sight model 'Zerg 4600 'lair 0.5))
    (check-equal? (tracked-enemy-bldg-start-frame lair) (tracked-enemy-bldg-start-frame hatch))
    (check-equal? (tracked-enemy-bldg-ready-frame lair) 5240))
  (test-case "Observed and unobserved production use the same times with gas available"
    (check-= (air-eta 'Zerg 'spire 0.5) (+ (/ 800 22.4) 24.0 20.0) 0.001)
    (check-= (air-eta 'Zerg 'lair 1.0) (+ (/ 1600 22.4) 24.0 20.0) 0.001)
    (check-= (air-eta 'Terran 'factory 1.0) (+ (/ 800 22.4) 30.0 (/ 112 4.13)) 0.001)
    (check-= (air-eta 'Protoss 'cybernetics-core 1.0) (+ (/ 960 22.4) 37.0 20.0) 0.001))
  (test-case "Use the match's Lurker Den data when it differs from the fallback"
    (dynamic-wind
      (lambda ()
        (register-sc2-live-unit-data! 'lurker-den-mp 100 150 0 1920 0 #f 0.0 0.0 0.0 0.0 #f #f))
      (lambda ()
        (define den (sight (make-opponent-world-model 'Zerg) 'Zerg 4000 'lurker-den-mp 0.5))
        (check-equal? (tracked-enemy-bldg-ready-frame den) 4960)
        (check-equal? (sc2-tech-node-build-frames (lookup-sc2-tech-node 'lurker-den)) 1920))
      reset-sc2-live-game-data!)))
