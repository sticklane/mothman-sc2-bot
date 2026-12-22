#lang racket/base
(require rackunit racket/list
         "../lib/bot-runtime.rkt"
         "../lib/fairplay/fairplay-types.rkt"
         "../lib/tactics/tactics-engine.rkt"
         "../lib/tactics/squad-registry.rkt")

;; A guard at the natural shares a squad with reinforcements still in
;; contact across the map. Check the actual orders as well as ownership.
(define (unit id kind x y [hp 80])
  (hasheq 'id id 'type kind 'x x 'y y 'hp hp 'max-hp hp 'build-progress 1.0))
(define bases (list (unit 1 'nexus 40.0 40.0 1000) (unit 2 'nexus 66.0 44.0 1000)))
(define workers
  (for/list ([i (in-range 12)])
    (hash-set* (unit (+ 100 i) 'probe 36.0 (+ 37.25 (* 0.5 i)) 20)
               'shield 20 'order-ability-id 3666 'order-target-tag 8000)))
(define patches
  (for/list ([i (in-range 8)])
    (hash-set (unit (+ 8000 i) 'mineral-field 34.0 (+ 36.5 i) 1500) 'mineral-contents 1500)))
(define army
  (list (unit 10 'stalker 68.0 41.0) (unit 11 'stalker 107.0 28.0)
        (unit 12 'sentry 107.0 30.0) (unit 13 'zealot 108.0 27.0) (unit 14 'zealot 109.0 26.0)))
(define obs
  (hash 'race 'Protoss 'enemy-race 'Protoss 'base-x 40.0 'base-y 40.0
        'enemy-x 140.0 'enemy-y 140.0 'natural-x 66.0 'natural-y 44.0
        'minerals 80 'gas 0 'supply-used 22 'supply-cap 44
        'expansion-pads '((40.0 . 40.0) (66.0 . 44.0))
        'ally-buildings bases 'mineral-patches patches 'ally-units (append army workers)))

(define (exercise raider guard-x)
  (define rt (make-live-bot-runtime #:race 'Protoss))
  (define scene
    (hash-set obs 'ally-units (cons (unit 10 'stalker guard-x 41.0) (append (cdr army) workers))))
  (define enemy (hash-set (unit 300 raider 32.0 40.0) 'flying? #t))
  (define forward (unit 301 'stalker 108.0 30.0))
  (define home-orders 0)
  (define field-orders 0)
  (define covering-orders 0)
  (for ([frame (in-range 5740 6020 4)])
    (define enemies (if (< frame 5820) (list forward) (list enemy forward)))
    (define res (step-live-bot-runtime! rt (hash-set* scene 'frame frame 'enemy-units enemies)))
    (define reg (tactics-engine-state-registry (rt-tactics-engine-state rt)))
    (when (>= frame 5820)
      (define squad (hash-ref (squad-registry-squads reg) 'home-defense))
      (check-eq? (squad-registry-owner-of reg 10) 'home-defense)
      (check-= (squad-record-objective-x squad) 32.0 1.0)
      (for ([cmd (in-list (fairplay-step-result-wire-unit-commands
                           (hash-ref res 'fairplay-step-result)))])
        (define tags (fairplay-unit-cmd-unit-tags cmd))
        (define target (fairplay-unit-cmd-target-unit-tag cmd))
        (define x (fairplay-unit-cmd-target-x cmd))
        (when (memv 10 tags)
          (check-true (or (eqv? target 300) (< 0.0 x 44.0)))
          (set! home-orders (add1 home-orders)))
        (when (and (memv 11 tags) (eqv? target 301))
          (set! covering-orders (add1 covering-orders)))
        (when (and (memv 13 tags) (or (eqv? target 301) (> x 90.0)))
          (set! field-orders (add1 field-orders))))))
  (check-true (positive? home-orders))
  (check-true (positive? covering-orders))
  (check-true (positive? field-orders)))

(for* ([raider '(oracle banshee void-ray)] [x '(68.0 90.0)])
  (test-case (format "Guard at ~a responds to ~a while the ground fight continues" x raider)
    (exercise raider x)))
