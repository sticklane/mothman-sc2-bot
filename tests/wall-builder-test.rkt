#lang racket/base

(require rackunit racket/list
         "../lib/bot-runtime.rkt"
         "../lib/fairplay/fairplay-types.rkt"
         (only-in "../lib/sc2-placement.rkt" solve-protoss-matchup-wall))

;; Narrow the path just beyond the natural so the wall solver can choose
;; its own Pylon position. Exercise the actual commands after arbitration.
(define (open-tile x y)
  (if (and (<= 0 x 159) (<= 0 y 89)
           (or (not (<= 67 x 70)) (<= 28 y 36))) 1 0))
(define grids
  (hash 'width 160 'height 90 'pathing-ref open-tile 'placement-ref open-tile
        'height-ref (lambda (x y) 128.0)))
(define base
  (hash 'type 'nexus 'x 32.5 'y 32.5 'id 100 'hp 1000 'shield 1000
        'build-progress 1.0 'busy? #t 'order-ability-id 1006))
(define patches
  (for/list ([i (in-range 8)])
    (hash 'type 'mineral-field 'x 26.5 'y (+ 29.0 i) 'id (+ 9000 i)
          'minerals 1500 'mineral-contents 1500)))

(define wall
  (solve-protoss-matchup-wall 32.5 32.5 59.5 32.5 'Zerg #:force-natural-choke? #t
                              #:map-grids grids #:enemy-x 132.5 #:enemy-y 32.5))
(define (orders #:power [power 0.7] #:bank [bank 130] #:threat? [threat? #f]
                #:site [site (hash-ref wall 'pylon)] #:enemy [enemy 'Zerg]
                #:profile [profile #f] #:funded-at [funded-at 820] #:danger-at [danger-at +inf.0])
  (define rt
    (if profile
        (make-live-bot-runtime #:bot-name 'Mothman-PC #:race 'Protoss
                               #:cheese-mode? #t #:cheese-profile profile)
        (make-live-bot-runtime #:bot-name 'Mothman-P2 #:race 'Protoss)))
  (define pylon
    (hash 'type 'pylon 'id 121 'x (car site) 'y (cdr site)
          'hp 175 'shield 175 'build-progress power))
  (define walker #f)
  (for*/list ([f (in-range 700 (+ funded-at 24) 4)]
              [cmd (in-list
                    (let* ([ready? (>= f 820)]
                           [progress (if ready? 1.0 power)]
                           [workers
                            (for/list ([id (in-range 200 215)])
                              (define walking? (and walker (= id (car (fairplay-unit-cmd-unit-tags walker)))))
                              (define arrived? (and walking? ready?))
                              (hash 'type 'probe 'id id 'hp 20 'shield 20
                                    'x (if arrived? (fairplay-unit-cmd-target-x walker) 30.0)
                                    'y (if arrived? (fairplay-unit-cmd-target-y walker) (+ 29.0 (* (- id 200) 0.4)))
                                    'order-ability-id (cond [arrived? 0] [walking? 16] [else 3666])
                                    'order-target-x (if walking? (fairplay-unit-cmd-target-x walker) 26.5)
                                    'order-target-y (if walking? (fairplay-unit-cmd-target-y walker) 32.5)))]
                           [obs
                            (hash 'frame f 'race 'Protoss 'enemy-race enemy 'opponent-requested-race enemy
                                  'minerals (if (>= f funded-at) 240 bank) 'gas 0 'supply-used (if ready? 16 15)
                                  'supply-cap (if ready? 23 15) 'mineral-harvesters 15
                                  'base-x 32.5 'base-y 32.5 'natural-x 59.5 'natural-y 32.5
                                  'nat-x 59.5 'nat-y 32.5 'enemy-x 132.5 'enemy-y 32.5
                                  'map-width 160 'map-height 90 'map-grids grids 'mineral-patches patches
                                  'expansion-pads '((32.5 . 32.5) (59.5 . 32.5) (132.5 . 32.5))
                                  'ally-buildings (list base (hash-set pylon 'build-progress progress))
                                  'ally-units workers 'enemy-buildings '()
                                  'enemy-units (if (or threat? (>= f danger-at))
                                                   (list (hash 'type 'zergling 'id 501 'x (car site)
                                                               'y (cdr site) 'hp 35))
                                                   '()))]
                           [step (step-live-bot-runtime! rt obs)])
                      (fairplay-step-result-wire-unit-commands (hash-ref step 'fairplay-step-result))))]
              #:when (and (memv (fairplay-unit-cmd-ability-id cmd) '(16 883))
                          (or (> (fairplay-unit-cmd-target-x cmd) 50.0)
                              (and walker (equal? (fairplay-unit-cmd-unit-tags cmd)
                                                  (fairplay-unit-cmd-unit-tags walker))))
                          (< (fairplay-unit-cmd-target-x cmd) 78.0)))
    (when (and (not walker) (= (fairplay-unit-cmd-ability-id cmd) 16)) (set! walker cmd))
    (list f (fairplay-unit-cmd-ability-id cmd) (fairplay-unit-cmd-unit-tags cmd)
          (fairplay-unit-cmd-target-x cmd) (fairplay-unit-cmd-target-y cmd))))

(module+ test
  (define (before-power moves) (filter (lambda (c) (< (car c) 820)) moves))
  (test-case "The staged Probe builds the wall Gateway only when power arrives"
    (define cmds (orders))
    (define walk (before-power cmds))
    (check-equal? (map second walk) '(16))
    (define gate (findf (lambda (c) (= (second c) 883)) cmds))
    (check-equal? (third gate) (third (car walk)))
    (check-equal? (drop gate 3) (list (car (hash-ref wall 'slot-1)) (cdr (hash-ref wall 'slot-1)))))
  (test-case "Keep an idle wall Probe on site while saving for the Gateway"
    (define cmds (orders #:funded-at 852))
    (define gate (findf (lambda (c) (= (second c) 883)) cmds))
    (check-not-false gate)
    (check-true (>= (first gate) 852))
    (check-equal? (third gate) (third (car cmds)))
    (check-equal? (takef cmds (lambda (c) (< (first c) (first gate)))) (list (car cmds))))
  (test-case "Release the wall Probe if the site becomes unsafe while saving"
    (define cmds (orders #:funded-at 868 #:danger-at 820))
    (check-not-false (findf (lambda (c) (and (<= 820 (first c) 867) (= (second c) 16)
                                              (< (fourth c) 50.0))) cmds)))
  (test-case "The shared timing opening also uses the PvZ wall"
    (define cmds (orders #:profile 'pvz-32p-8gate-chargelot-prism))
    (check-equal? (map second (before-power cmds)) '(16)))
  (test-case "No advance walk before the trip can finish or when the wall is unsafe"
    (for ([cmds (list (orders #:power 0.1) (orders #:bank 0) (orders #:threat? #t)
                      (orders #:site '(37.0 . 31.0)) (orders #:enemy 'Terran)
                      (orders #:profile 'pvz-cannon-rush))])
      (check-equal? (before-power cmds) '()))))
