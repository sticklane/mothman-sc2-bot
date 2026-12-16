#lang racket/base

(require rackunit racket/set
         "../lib/bot-runtime.rkt"
         "../lib/opponent-world-model.rkt"
         "../lib/neural/owm-training-frame.rkt")

(test-case "A composition-based prediction informs play without becoming a sighting"
  (define rt (make-live-bot-runtime #:race 'Protoss))
  (define (enemy id type)
    (hash 'id id 'type type 'x 141.0 'y 140.0 'hp 35 'max-hp 35 'build-progress 1.0))
  (define obs
    (hash 'race 'Protoss 'enemy-race 'Zerg 'enable-opponent-world-model #t
          'base-x 40.0 'base-y 40.0 'enemy-x 140.0 'enemy-y 140.0
          'natural-x 68.0 'natural-y 40.0 'minerals 50 'gas 0
          'supply-used 12 'supply-cap 15
          'ally-buildings (list (hash 'id 201 'type 'nexus 'x 40.0 'y 40.0 'build-progress 1.0))
          'ally-units (for/list ([i (in-range 12)])
                        (hash 'id (+ 100 i) 'type 'probe 'x 36.0 'y 40.0 'hp 20 'shield 20))
          'enemy-buildings (list (enemy 301 'hatchery) (enemy 302 'extractor) (enemy 303 'baneling-nest))
          'enemy-units (for/list ([i (in-range 8)]) (enemy (+ 400 i) 'zergling))))
  (for ([f '(6720 7168)])
    (define result (step-live-bot-runtime! rt (hash-set obs 'frame f) #:skip-sexp-roundtrip? #t))
    (define owm (rt-opponent-world-model rt))
    (define trace (hash-ref result 'telemetry))
    (define predicted 'zergling-movementspeed)
    (check-not-false (memq predicted (owm-calibrated-upgrades owm)))
    (check-not-false (memq predicted (hash-ref trace 'enemy-upgrades)))
    (check-false (set-member? (opponent-world-model-observed-upgrades-set owm) predicted))
    (define row (line->training-frame (hash-ref (owm-belief-telemetry-snapshot owm #f f) 'net-input-line)))
    (check-equal? (owm-training-frame-upgrades row) 0.0)))

(test-case "Unit observations and runtime telemetry count each Zerg weapon level once"
  (define rt (make-live-bot-runtime #:race 'Protoss))
  (define (unit id type tier)
    (hash 'id id 'type type 'x 141.0 'y 140.0 'hp 35 'max-hp 35
          'build-progress 1.0 'attack-upgrade-level tier))
  (define army (list (unit 400 'zergling 1) (unit 401 'roach 2) (unit 402 'mutalisk 3)))
  (define expected '(zerg-melee-weapons-1 zerg-missile-weapons-1 zerg-missile-weapons-2
                     zerg-flyer-weapons-1 zerg-flyer-weapons-2 zerg-flyer-weapons-3))
  (for ([f '(6720 7168)])
    (define obs
      (hash 'race 'Protoss 'enemy-race 'Zerg 'enable-opponent-world-model #t
            'base-x 40.0 'base-y 40.0 'enemy-x 140.0 'enemy-y 140.0
            'frame f 'enemy-units army 'enemy-buildings (list (unit 301 'hatchery 0))))
    (define result (step-live-bot-runtime! rt obs #:skip-sexp-roundtrip? #t))
    (define owm (rt-opponent-world-model rt))
    (define row (line->training-frame (hash-ref (owm-belief-telemetry-snapshot owm #f f) 'net-input-line)))
    (check-equal? (owm-training-frame-upgrades row) 6.0)
    (define upgrades (hash-ref (hash-ref result 'telemetry) 'enemy-upgrades))
    (for ([u expected]) (check-not-false (memq u upgrades)))
    (for ([u upgrades])
      (check-false (regexp-match? #rx"^zerg-.*-attacks-" (symbol->string u))))))
