#lang racket/base

(require rackunit racket/list
         "../lib/bot-runtime.rkt"
         "../lib/fairplay/fairplay-types.rkt"
         "../lib/fairplay/human-attention-controller.rkt")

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

(define (opening enemy #:interrupt? [interrupt? #f] #:profile [profile #f])
  (define rt
    (if profile
        (make-live-bot-runtime #:bot-name 'Mothman-PC #:race 'Protoss
                               #:cheese-mode? #t #:cheese-profile profile)
        (make-live-bot-runtime #:bot-name 'Mothman-P #:race 'Protoss)))
  (define obs
    (hash 'race 'Protoss 'enemy-race enemy 'opponent-requested-race enemy
          'gas 0 'supply-cap 15 'base-x 32.5 'base-y 32.5
          'natural-x 59.5 'natural-y 32.5 'nat-x 59.5 'nat-y 32.5
          'enemy-x 132.5 'enemy-y 32.5 'map-width 160 'map-height 90 'map-grids grids
          'expansion-pads '((32.5 . 32.5) (59.5 . 32.5) (132.5 . 32.5))
          'mineral-patches patches 'vespene-geysers '() 'ally-buildings (list base)
          'enemy-units '() 'enemy-buildings '()))
  (define walking #f)
  (define pylon #f)
  (define (commands frame)
    (when (and interrupt? (= frame 260)) (set! walking #f))
    (define count (if (< frame (if profile 272 188)) 12 13))
    (define workers
      (for/list ([id (in-range 200 (+ 200 count))])
        (define moved? (and walking (member id (fairplay-unit-cmd-unit-tags walking))))
        (define arrived? (and moved? (>= frame (if profile 300 364))))
        (hash 'type 'probe 'id id 'hp 20 'max-hp 20 'shield 20 'max-shield 20
              'x (if arrived? (fairplay-unit-cmd-target-x walking) 28.5)
              'y (if arrived? (fairplay-unit-cmd-target-y walking) (+ 30.0 (* 0.4 (- id 200))))
              'order-ability-id (if moved? 16 3666))))
    (define bank
      (cond [pylon 0]
            [profile (cond [(< frame 80) 0] [(< frame 120) 5] [(< frame 292) 35] [else 100])]
            [(< frame 188) 40]
            [(< frame 380) 65]
            [else 100]))
    (define out
      (step-live-bot-runtime!
       rt (hash-set* obs 'frame frame 'minerals bank 'supply-used (add1 count)
                     'ally-buildings (if pylon (list base pylon) (list base))
                     'ally-units workers 'mineral-harvesters count)))
    (define result (hash-ref out 'fairplay-step-result))
    (fairplay-step-result-wire-unit-commands result))
  (for*/list ([frame (in-range 0 480 4)]
              [c (in-list (commands frame))]
              #:when (or (= (fairplay-unit-cmd-ability-id c) 881)
                         (and (not pylon) (= (fairplay-unit-cmd-ability-id c) 16)
                              (> (fairplay-unit-cmd-target-x c) 50))))
    (case (fairplay-unit-cmd-ability-id c)
      [(16) (set! walking c)]
      [(881)
       (set! pylon (hash 'type 'pylon 'id 500 'build-progress 0.1 'hp 20 'shield 20
                         'x (fairplay-unit-cmd-target-x c) 'y (fairplay-unit-cmd-target-y c)))])
    (list frame c)))

(module+ test
  (test-case "The reserved wall builder travels at 14 supply and waits for funding"
    (define orders (opening 'Zerg))
    (check-equal? (map (lambda (o) (fairplay-unit-cmd-ability-id (second o))) orders) '(16 881))
    (define walk (second (first orders)))
    (define build (second (second orders)))
    (check-true (<= 188 (first (first orders)) 379))
    (check-true (>= (first (second orders)) 380))
    (check-equal? (length (fairplay-unit-cmd-unit-tags walk)) 1)
    (check-equal? (fairplay-unit-cmd-unit-tags walk) (fairplay-unit-cmd-unit-tags build))
    (check-= (fairplay-unit-cmd-target-x walk) (fairplay-unit-cmd-target-x build) 2.0)
    (check-= (fairplay-unit-cmd-target-y walk) (fairplay-unit-cmd-target-y build) 2.0))
  (test-case "An interrupted walk resumes with the same Probe"
    (define cmds (map second (opening 'Zerg #:interrupt? #t)))
    (check-equal? (map fairplay-unit-cmd-ability-id cmds) '(16 16 881))
    (check-equal? (length (remove-duplicates (map fairplay-unit-cmd-unit-tags cmds))) 1))
  (define timing 'pvz-32p-8gate-chargelot-prism)
  (test-case "The two-base PvZ timing sends one builder at 13 supply after mining begins"
    (define orders (opening 'Zerg #:profile timing))
    (define cmds (map second orders))
    (check-equal? (map fairplay-unit-cmd-ability-id cmds) '(16 881))
    (check-true (<= 120 (first (first orders)) 271))
    (check-true (> (fairplay-unit-cmd-target-x (second cmds)) 50))
    (check-true (>= (first (second orders)) 292))
    (check-equal? (fairplay-unit-cmd-unit-tags (first cmds))
                  (fairplay-unit-cmd-unit-tags (second cmds))))
  (test-case "PvT and the Forge rush still build at home"
    (for ([orders (list (opening 'Terran)
                        (opening 'Terran #:profile timing)
                        (opening 'Zerg #:profile 'pvz-cannon-rush))])
      (define cmds (map second orders))
      (check-equal? (map fairplay-unit-cmd-ability-id cmds) '(881))
      (check-true (< (fairplay-unit-cmd-target-x (first cmds)) 50)))))

(module+ test
  (require (only-in "../lib/sc2-placement.rkt" solve-protoss-matchup-wall))
  (test-case "An early Pool interrupts the timing without losing the Core's wall slot"
    (define rt (make-live-bot-runtime #:bot-name 'Mothman-PC #:race 'Protoss
                                      #:cheese-mode? #t #:cheese-profile timing))
    (define wall
      (solve-protoss-matchup-wall 32.5 32.5 59.5 32.5 'Zerg #:force-natural-choke? #t
                                  #:map-grids grids #:enemy-x 132.5 #:enemy-y 32.5))
    (define core (hash-ref wall 'slot-2))
    (define (unit id type pt)
      (hash 'id id 'type type 'x (car pt) 'y (cdr pt) 'build-progress 1.0 'hp 100))
    (define obs
      (hash 'frame 2300 'race 'Protoss 'enemy-race 'Zerg 'opponent-requested-race 'Zerg
            'minerals 250 'gas 75 'supply-used 19 'supply-cap 23
            'mineral-harvesters 16 'gas-harvesters 3
            'base-x 32.5 'base-y 32.5 'natural-x 59.5 'natural-y 32.5
            'nat-x 59.5 'nat-y 32.5 'enemy-x 132.5 'enemy-y 32.5
            'map-width 160 'map-height 90 'map-grids grids 'mineral-patches patches
            'expansion-pads '((32.5 . 32.5) (59.5 . 32.5) (132.5 . 32.5))
            'ally-buildings (list base (unit 120 'pylon (hash-ref wall 'pylon))
                                  (unit 121 'gateway (hash-ref wall 'slot-1))
                                  (unit 127 'assimilator '(39.5 . 35.5)))
            'ally-units (for/list ([i (in-range 19)])
                          (unit (+ 200 i) 'probe (cons 30.0 (+ 29.0 (* i 0.4)))))
            'enemy-buildings (list (unit 996 'hatchery '(132.5 . 32.5))
                                   (unit 995 'spawning-pool '(128.5 . 32.5)))
            'enemy-units (for/list ([i (in-range 6)])
                           (unit (+ 1000 i) 'zergling (cons (+ 132.5 i) 32.5)))))
    (define (step state frame)
      (hash-ref (step-live-bot-runtime! #:free-camera? #f rt (hash-set state 'frame frame)) 'fairplay-step-result))
    ;; The Gateway starts off screen and unbound. Train at first fixation,
    ;; then return to the mineral line to select the builder.
    (define initial (step obs 2300))
    (check-equal? (fairplay-step-result-wire-unit-commands initial) '())
    (check-not-false (fairplay-step-result-wire-camera-action initial))
    (define production (step obs 2304))
    (check-equal?
     (for/list ([cmd (in-list (fairplay-step-result-wire-unit-commands production))]
                #:when (= 916 (fairplay-unit-cmd-ability-id cmd)))
       (fairplay-unit-cmd-unit-tags cmd))
     '((121)))
    (define paid
      (hash-set* obs 'minerals 150 'supply-used 21 'ally-buildings
                 (for/list ([b (in-list (hash-ref obs 'ally-buildings))])
                   (if (= 121 (hash-ref b 'id))
                       (hash-set* b 'busy? #t 'order-ability-id 916)
                       b))))
    (define cmds
      (append-map (lambda (f) (fairplay-step-result-wire-unit-commands (step paid f)))
                  '(2308 2312 2316)))
    (check-false (member 916 (map fairplay-unit-cmd-ability-id cmds)))
    (check-true
     (for/or ([cmd (in-list cmds)])
       (and (= 16 (fairplay-unit-cmd-ability-id cmd))
            (for/or ([tag (in-list (fairplay-unit-cmd-unit-tags cmd))]) (<= 200 tag 218))
            (<= (abs (- (car core) (fairplay-unit-cmd-target-x cmd))) 2.0)
            (<= (abs (- (cdr core) (fairplay-unit-cmd-target-y cmd))) 2.0))))))

(module+ test
  (test-case "A fast Pool can fund the second wall Gateway without delaying the first Zealot"
    (define wall
      (solve-protoss-matchup-wall 32.5 32.5 59.5 32.5 'Zerg #:force-natural-choke? #t
                                  #:map-grids grids #:enemy-x 132.5 #:enemy-y 32.5))
    (define gate (hash-ref wall 'slot-1))
    (define second-slot (hash-ref wall 'slot-2))
    (define (unit id type pt)
      (hash 'id id 'type type 'x (car pt) 'y (cdr pt) 'build-progress 1.0 'hp 100))
    ;; This natural wall is outside the 32-tile radius of the only Nexus.
    (check-true (> (car gate) (+ 32.5 32)))
    (define (dispatch bank progress #:lings [lings 4] #:first [first gate]
                      #:second? [second? #f] #:breach? [breach? #f]
                      #:fallback? [fallback? #f] #:workers [workers 19]
                      #:follow-through? [follow? #f])
      (define rt
        (if fallback?
            (make-live-bot-runtime #:bot-name 'Mothman-PC #:race 'Protoss
                                   #:cheese-mode? #t #:cheese-profile timing)
            (make-live-bot-runtime #:race 'Protoss)))
      (define buildings
        (list base (unit 120 'pylon (hash-ref wall 'pylon))
              (hash-set (unit 121 'gateway first) 'build-progress progress)
              (unit 127 'assimilator '(39.5 . 35.5))))
      (define obs
        (hash 'enable-opponent-world-model #t 'race 'Protoss 'enemy-race 'Zerg
              'opponent-requested-race 'Zerg 'minerals bank 'gas 12 'supply-used (add1 workers) 'supply-cap 23
              'mineral-harvesters (- workers 3) 'gas-harvesters 3
              'base-x 32.5 'base-y 32.5 'natural-x 59.5 'natural-y 32.5
              'nat-x 59.5 'nat-y 32.5 'enemy-x 132.5 'enemy-y 32.5
              'map-width 160 'map-height 90 'map-grids grids 'mineral-patches patches
              'expansion-pads '((32.5 . 32.5) (59.5 . 32.5) (132.5 . 32.5))
              'ally-buildings (if second?
                                  (cons (hash-set (unit 122 'gateway second-slot)
                                                  'build-progress 0.1) buildings)
                                  buildings)
              'ally-units (for/list ([i (in-range workers)])
                            (unit (+ 200 i) 'probe (cons 30.0 (+ 29.0 (* i 0.4)))))
              'enemy-buildings (list (unit 996 'hatchery '(132.5 . 32.5))
                                     (unit 995 'spawning-pool '(128.5 . 32.5)))
              'enemy-units (for/list ([i (in-range lings)])
                             (unit (+ 1000 i) 'zergling (cons (+ (if breach? 40.5 132.5) i) 32.5)))))
      (define issued? #f)
      (define (commands frame)
        ;; Observe the second foundation and debit the Gateway. The first
        ;; production slot opens with only 190 minerals in the bank.
        (define current
          (if (and follow? issued?)
              (hash-set* obs
                         'minerals (if (< frame 1864) 160 190)
                         'ally-buildings
                         (list base (unit 120 'pylon (hash-ref wall 'pylon))
                               (hash-set (unit 121 'gateway first) 'build-progress
                                         (if (< frame 1864) 0.96 1.0))
                               (hash-set (unit 122 'gateway second-slot) 'build-progress 0.05)
                               (unit 127 'assimilator '(39.5 . 35.5))))
              obs))
        (define result
          (step-live-bot-runtime!
           rt (hash-set* current 'frame frame
                         'enemy-units (if (< frame 1792) '() (hash-ref obs 'enemy-units)))))
        (fairplay-step-result-wire-unit-commands (hash-ref result 'fairplay-step-result)))
      (for*/first ([frame (in-range (if fallback? 1736 1792) (if follow? 1868 1812) 4)]
                   [cmd (in-list (commands frame))]
                   [ability (in-value (fairplay-unit-cmd-ability-id cmd))]
                   #:do [(when (= 883 ability)
                           (when follow? (check-false issued?))
                           (set! issued? #t))]
                   #:when (= (if follow? 916 883) ability))
        (if follow?
            (list issued? frame (fairplay-unit-cmd-unit-tags cmd))
            (cons (fairplay-unit-cmd-target-x cmd) (fairplay-unit-cmd-target-y cmd)))))
    (check-equal? (dispatch 310 0.71) second-slot)
    (check-false (dispatch 310 0.71 #:lings 0))
    (check-false (dispatch 310 0.71 #:first '(38.5 . 38.5)))
    (check-false (dispatch 310 0.71 #:breach? #t))
    (check-false (dispatch 410 0.71 #:second? #t))
    ;; At 99% there is no time to mine the Zealot cost after the Pylon and Gateway.
    (check-false (dispatch 310 0.99))
    (check-equal? (dispatch 350 0.99) second-slot)
    ;; The Pool is seen before the lings. Economic recovery after dropping
    ;; our timing must not override a confirmed wave at an unfinished wall.
    (check-equal? (dispatch 310 0.93 #:fallback? #t #:workers 18) second-slot)
    (check-equal? (dispatch 310 0.93 #:fallback? #t #:workers 18 #:follow-through? #t)
                  '(#t 1864 (121)))
    (check-false (dispatch 310 1.0 #:fallback? #t #:workers 18))
    (check-equal? (dispatch 350 0.93 #:fallback? #t) second-slot)
    (check-false (dispatch 350 0.93 #:fallback? #t #:lings 0))
    (check-false (dispatch 350 0.93 #:fallback? #t #:second? #t))
    (check-false (dispatch 310 0.99 #:fallback? #t))))
