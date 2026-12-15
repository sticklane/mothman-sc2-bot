#lang racket/base

(require racket/list rackunit
         "../lib/bot-runtime.rkt"
         "../lib/perception/frame-perception.rkt"
         "../lib/tactics/cannon-defense.rkt"
         "../lib/fairplay/fairplay-types.rkt")

;; Replay 237fdb68. The main, Pylons and Cannon use tracker coordinates.
;; Exercise both orientations with synthetic worker positions and orders.
(define (check-wall race side)
  (define rt (make-live-bot-runtime #:race race))
  (define-values (worker hall)
    (case race [(Zerg) (values 'drone 'hatchery)]
               [(Protoss) (values 'probe 'nexus)]
               [else (values 'scv 'command-center)]))
  (define (x n) (+ 37.0 (* side (- n 37.0))))
  (define (unit tag type px py)
    (hash 'id tag 'type type 'x (x px) 'y py 'hp 40 'max-hp 40))
  (define (pylon tag px py progress)
    (hash-set (unit tag 'pylon px py) 'build-progress progress))
  (define (wall f)
    (define a (pylon 610 25.0 34.0 (min 1.0 (/ (- f 1800) 400.0))))
    (define b (pylon 620 26.0 36.0 (min 1.0 (/ (- f 1820) 400.0))))
    (define c (pylon 630 25.0 38.0 (min 1.0 (/ (- f 1840) 400.0))))
    (define cannon (hash-set (unit 640 'photon-cannon 24.0 36.0) 'build-progress 0.1))
    (define targets
      (cond [(< f 1824) (list a)]
            [(< f 1844) (list b a)]
            [(< f 2240) (list c a b)]
            [(< f 2336) (list c a b cannon)]
            [else (list c b cannon)]))
    (if (zero? (modulo f 8)) targets (reverse targets)))
  (define orders (make-hasheqv))
  (define first-group '())
  (define cannon-group '())
  (define switched? #f)
  (define continued? #f)
  (define (observation f)
    (hash 'frame f 'race race 'enemy-race 'Protoss
          'minerals 40 'gas 0 'supply-used 16 'supply-cap 23
          'base-x 37.0 'base-y 34.0 'enemy-x 37.0 'enemy-y 145.0
          'natural-x 53.0 'natural-y 44.0
          'mineral-patches
          (for/list ([i (in-range 8)])
            (hash-set (unit (+ 8000 i) 'mineral-field 30.0 (+ 31.0 i)) 'mineral-contents 1500))
          'ally-buildings (list (hash-set (unit 10 hall 37.0 34.0) 'build-progress 1.0))
          'ally-units
          (for/list ([i (in-range 16)])
            (define id (+ i 100))
            (define target (hash-ref orders id 0))
            (define active? (and (> target 0) (not (and (>= f 2336) (= target 610)))))
            (hash-set* (unit id worker (if active? 27.5 31.0) (+ 33.0 (* 0.3 i)))
                       'order-ability-id (if active? 23 3666)
                       'order-target-id (if active? target 0)))
          'enemy-buildings (wall f)
          'enemy-units (list (unit 650 'probe 27.0 36.0))))
  (for ([f (in-range 1804 2420 4)])
    (define res (step-live-bot-runtime! rt (observation f)))
    (define leased (hash-ref (hash-ref res 'telemetry) 'leased-def-worker-tags))
    (check-true (<= (length leased) 12) "Leave at least four miners")
    (for ([cmd (in-list (fairplay-step-result-wire-unit-commands (hash-ref res 'fairplay-step-result)))]
          #:when (= (fairplay-unit-cmd-ability-id cmd) 23))
      (define target (fairplay-unit-cmd-target-unit-tag cmd))
      (define group (fairplay-unit-cmd-unit-tags cmd))
      (when (and (= target 610) (< f 2240) (> (length group) (length first-group)))
        (set! first-group group))
      (when (and (= target 640) (< f 2336)) (set! cannon-group group))
      (when (and (memv target '(620 630)) (>= f 2336)) (set! continued? #t))
      (for ([id (in-list group)])
        (when (and (< f 2336)
                   (or (memv target '(620 630))
                       (and (memv id first-group) (not (= target 610)))))
          (set! switched? #t))
        (hash-set! orders id target))))
  (check-false switched? "Keep hitting the original Pylon despite observation order and fresh construction")
  (check-equal? (length first-group) 6)
  (check-equal? (length cannon-group) 4)
  (check-true continued? "Once the old Pylon disappears reacquire a live target"))

(for* ([race '(Terran Protoss Zerg)] [side '(1.0 -1.0)])
  (test-case (format "Maintain focus against a Pylon wall, ~a, side ~a" race side)
    (check-wall race side)))

(test-case "Use observed focus even when another Pylon is older and the closer workers are already busy"
  (define a (hash 'id 200 'type 'pylon 'x 35.0 'y 33.0 'build-progress 0.85))
  (define b (hash-set* a 'id 220 'x 37.0 'build-progress 0.65))
  (define c (hash-set* a 'id 240 'type 'photon-cannon 'x 36.0 'y 35.0))
  (define defenders
    (for/list ([i (in-range 10)])
      (hash 'id (+ 10 i) 'type 'drone 'x (if (< i 6) 36.0 42.0) 'y 34.0
            'order-ability-id (if (< i 6) 3674 3666) 'order-target-id (if (< i 6) 220 0))))
  (define (plan cs ps [probes '()])
    (define fp (build-frame-perception 2000 defenders '() probes (append cs ps) #:race 'Zerg))
    (cannon-pull-plan fp cs ps probes '(10 11 12 13 14 15)))
  (define built-a (hash-set a 'build-progress 1.0))
  (define built-b (hash-set b 'build-progress 1.0))
  (check-equal? (plan '() (list built-a built-b)) (list (cons built-b 6)))
  (check-equal? (plan '() (list built-a (hash-set built-b 'id 221))) (list (cons built-a 4)))
  (define orders (plan (list c) (list a b)))
  (check-equal? orders (list (cons c 4) (cons b 6)))
  (define groups (cannon-pull-groups orders defenders))
  (check-equal? (cdar groups) (drop defenders 6))
  (check-equal? (cdadr groups) (take defenders 6))
  (check-equal? (cdar (cannon-pull-groups orders (take defenders 3))) (take defenders 3))
  (check-equal? (plan '() (list a (hash-set b 'display-type 2))) (list (cons a 4)))
  (check-equal? (plan (list (hash-remove c 'id)) (list (hash-set b 'display-type 2))) '())
  (check-equal? (plan '() (list (hash-set b 'display-type 2))
                      (list (hash-set* b 'id 250 'type 'probe))) '())
  (check-equal? (plan '() (list b (hash-set a 'x 65.0))) (list (cons b 4))))
