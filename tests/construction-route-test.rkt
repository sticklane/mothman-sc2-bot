#lang racket/base
(require racket/list rackunit "../lib/bot-runtime.rkt" "../lib/fairplay/fairplay-types.rkt"
         (only-in "../lib/plan/worker-saturation-policy.rkt" make-builder-selector reachable-defense-anchor)
         (only-in "../lib/perception/frame-perception.rkt" build-frame-perception))
(define (record id type x y hp)
  (hash 'id id 'type type 'x x 'y y 'hp hp 'max-hp hp 'build-progress 1.0))
(define (orders enemy #:halted? [halted? #f] #:clears [clears +inf.0])
  (define rt (make-live-bot-runtime #:race 'Terran))
  (define workers
    (for/list ([i (in-range 16)])
      (hash-set (record (+ 100 i) 'scv (+ 74.0 (* 0.09 i)) 175.0 45)
                'order-ability-id 3666)))
  (define buildings
    (append
     (list (record 1 'orbital-command 72.5 171.5 1500)
           (record 2 'supply-depot 68.0 166.0 400)
           (record 3 'supply-depot 68.0 164.0 400)
           (record 4 'supply-depot 68.0 162.0 400)
           (record 5 'barracks 70.0 164.0 1000)
           (record 7 'refinery 69.0 175.0 500))
     (if halted?
         (list (hash-set* (record 6 'bunker 93.5 167.5 400) 'build-progress 0.5 'halted #t))
         '())))
  (define obs
    (hash 'race 'Terran 'enemy-race 'Terran 'minerals 350 'gas 35
          'supply-used 19 'supply-cap 39 'mineral-harvesters 16
          'base-x 72.5 'base-y 171.5 'natural-x 98.0 'natural-y 173.0
          'nat-x 98.0 'nat-y 173.0 'enemy-x 156.0 'enemy-y 48.0
          'ally-buildings buildings 'ally-units workers
          'enemy-buildings '()
          'mineral-patches
          (for/list ([i (in-range 8)])
            (hash 'id (+ 300 i) 'type 'mineral-field 'x (+ 71.0 (* 0.8 i))
                  'y 177.0 'minerals 1500))))
  (for*/list ([t (in-range 18856 18996 4)]
              [cmd (in-list
                    (let* ([wave (if (< t clears) enemy '())]
                           [result (step-live-bot-runtime! rt (hash-set* obs 'frame t 'enemy-units wave))])
                      (fairplay-step-result-wire-unit-commands (hash-ref result 'fairplay-step-result))))]
              #:when (or (= (fairplay-unit-cmd-ability-id cmd) 324)
                         (and (= (fairplay-unit-cmd-ability-id cmd) 1)
                              (equal? (fairplay-unit-cmd-target-unit-tag cmd) 6))))
    (list t (fairplay-unit-cmd-ability-id cmd) (fairplay-unit-cmd-unit-tags cmd)
          (fairplay-unit-cmd-target-x cmd) (fairplay-unit-cmd-target-y cmd))))
(define mobile (list (record 600 'siege-tank 82.1 167.3 175)))
(define siege (list (record 601 'siege-tank-sieged 87.5 166.3 175)))

;; A lost natural remains in the map anchors. In game 5208610 the only
;; remaining Orbital was 26 tiles from the natural. Mobile and sieged Tanks
;; covered different parts of the crossing.
(test-case "The defender stays behind a covered crossing"
  (for ([wave (list mobile siege)])
    (check-equal? (orders wave) '()))
  ;; With space for a local defense, keep building at the surviving base.
  (define local (orders (list (record 602 'siege-tank 89.0 171.0 175))))
  (check-not-equal? local '())
  (for ([c (in-list local)])
    (check-equal? (second c) 324)
    (check-true (< (fourth c) 84.5))))

(test-case "Halted construction can resume when the crossing clears"
  (define resumed (orders mobile #:halted? #t #:clears 18916))
  (check-not-equal? resumed '())
  (for ([c (in-list resumed)])
    (check-equal? (second c) 1)
    (check-true (>= (first c) 18916))))

(test-case "Builder safety is checked after placement and before a claim"
  (define origin (cons 72.5 171.5))
  (define nat (cons 98.0 173.0))
  (define far (record 100 'scv 74.0 175.0 45))
  (define near (record 101 'scv 96.0 166.0 19))
  (define (frame wave)
    (build-frame-perception 18856 (list far near) '() wave '() #:race 'Terran))
  (define (choose wave pool)
    ((make-builder-selector (frame wave) #f 72.5 171.5 (lambda (_) #f))
     pool 93.5 167.5 'construction))
  (check-equal? (choose '() (list far near)) far)
  (check-false (choose mobile (list far)))
  (check-equal? (choose mobile (list far near)) near)
  (check-equal? (choose mobile (list near far)) near)
  (check-equal? (choose (list (record 603 'viking-fighter 82.1 167.3 135)) (list far)) far)
  (check-equal? (reachable-defense-anchor (frame mobile) (list origin) nat) origin)
  (check-equal? (reachable-defense-anchor (frame mobile) (list origin nat) nat) nat)
  (check-equal? (reachable-defense-anchor (frame '()) (list origin) nat) nat))
