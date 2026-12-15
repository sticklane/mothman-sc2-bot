#lang racket/base
(require rackunit
         (only-in "../lib/plan/worker-saturation-policy.rkt" worker-defense-miner-reserve)
         "../lib/bot-runtime.rkt" "../lib/fairplay/fairplay-types.rkt")

;; Exercise the handoff between attack assignments and evacuation through
;; the action governor. The injected health and position changes are inputs.
(define (run race side damage)
  (define injured? (= damage 15))
  (define replaced? #f)
  (define returned? #f)
  (define rt (make-live-bot-runtime #:race race))
  (define-values (worker hall hp shield guard)
    (case race
      [(Protoss) (values 'probe 'nexus 20 20 'zealot)]
      [(Zerg) (values 'drone 'hatchery 40 0 'queen)]
      [(Terran) (values 'scv 'command-center 45 0 'marine)]))
  (define (x dx) (+ 40.0 (* dx side)))
  (define patches
    (for/list ([i (in-range 8)])
      (hash 'id (+ 8000 i) 'type 'mineral-field 'x (x -6.0) 'y (+ 36.5 i)
            'minerals 1500 'mineral-contents 1500)))
  (define (frame! f)
    ;; The center worker takes a hit at contact, then steps out of reach.
    (define miners
      (for/list ([i (in-range 14)])
        (define lost (if (and (= i 7) (>= f 1840)) damage 0))
        (hash 'id (+ 100 i) 'type worker
              'x (x (if (and injured? (= i 7) (>= f 1852)) -6.5 -3.5))
              'y (+ 36.5 (* i 0.5))
              'hp (- (+ hp shield) lost) 'max-hp (+ hp shield)
              'hull-hp (- hp (max 0 (- lost shield))) 'shield (max 0 (- shield lost))
              'order-ability-id (if (< f 1808) 3666 23))))
    (define attackers
      (for/list ([i (in-range (if (<= 1800 f 1900) 6 0))])
        (hash 'id (+ 300 i) 'type 'zergling 'x (x (if (< f 1836) 5.0 -2.6))
              'y (+ 39.0 (* 0.5 i)) 'hp 35 'max-hp 35)))
    (define obs
      (hash 'frame f 'race race 'enemy-race 'Zerg
            'base-x 40.0 'base-y 40.0 'enemy-x (x 35.0) 'enemy-y 140.0
            'natural-x (x 20.0) 'natural-y 40.0
            'minerals 80 'gas 0 'supply-used 16 'supply-cap 23
            'mineral-patches patches
            'ally-buildings (list (hash 'id 200 'type hall 'x 40.0 'y 40.0 'build-progress 1.0))
            'ally-units (cons (hash 'id 500 'type guard 'x 40.0 'y 43.0
                                    'hp 100 'max-hp 100)
                              miners)
            'enemy-units attackers))
    (define step (hash-ref (step-live-bot-runtime! rt obs) 'fairplay-step-result))
    (define tags (hash-ref (rt-l2-scratch rt) 'v2-sticky-def-worker-tags '()))
    (define cmds (fairplay-step-result-wire-unit-commands step))
    (when (= f 1836)
      (check-not-false (memv 107 tags))
      (check-equal? (length tags) 8))
    (when (<= 1840 f 1888)
      (cond
        [injured?
         (check-false (memv 107 tags))
         (when (= (length tags) 8) (set! replaced? #t))]
        [else (check-not-false (memv 107 tags))])
      (when (= f 1840)
        (define moves
          (for/list ([cmd (in-list cmds)]
                     #:when (and (= 16 (fairplay-unit-cmd-ability-id cmd))
                                 (memv 107 (fairplay-unit-cmd-unit-tags cmd))))
            cmd))
        (cond
          [injured?
           (check-equal? (length moves) 1)
           (check-equal? (fairplay-unit-cmd-unit-tags (car moves)) '(107))
           (check-true (negative? (* side (- (fairplay-unit-cmd-target-x (car moves)) (x -3.5)))))]
          [else (check-equal? moves '())]))
      (when injured?
        (for ([cmd (in-list cmds)] #:when (memv 107 (fairplay-unit-cmd-unit-tags cmd)))
          (check-not-equal? (fairplay-unit-cmd-ability-id cmd) 23)
          (when (= (fairplay-unit-cmd-ability-id cmd) 3666) (set! returned? #t))))))
  (for ([f (in-range 1752 1892 4)]) (frame! f))
  (when injured?
    (check-true replaced? "A healthy miner can replace the wounded defender")
    (check-true returned? "A worker out of reach gets a gather order")))

(for* ([race '(Protoss Terran Zerg)] [side '(1 -1)] [damage '(15 5)])
  (test-case (format "~a worker rotation, side ~a, damage ~a" race side damage)
    (run race side damage)))

;; Start in contact, then cross the eight-attacker threshold with only
;; six healthy defenders left. The last two workers are badly wounded.
(define (worker-melee race)
  (define rt (make-live-bot-runtime #:race race))
  (define-values (worker hall hp shield)
    (case race
      [(Protoss) (values 'probe 'nexus 20 20)]
      [(Zerg) (values 'drone 'hatchery 40 0)]
      [(Terran) (values 'scv 'command-center 45 0)]))
  (define patches
    (for/list ([i (in-range 8)])
      (hash 'id (+ 8000 i) 'type 'mineral-field 'x 34.0 'y (+ 36.5 i)
            'minerals 1500 'mineral-contents 1500)))
  (define expected (if (eq? race 'Zerg) '(100 101 102 103) '(100 101 102 103 104 105)))
  (define resumed? #f)
  (define peeled? #f)
  (for ([f (in-range 300 448 4)])
    (define opening? (< f 340))
    (define miners
      (for/list ([i (in-range (if opening? 12 8))])
        (define hurt? (and (not opening?) (>= i 6)))
        (hash 'id (+ 100 i) 'type worker 'x 36.5 'y (+ 38.5 (* i 0.3))
              'hp (if hurt? 5 (+ hp shield)) 'max-hp (+ hp shield)
              'hull-hp (if hurt? 5 hp) 'shield (if hurt? 0 shield)
              'order-ability-id (cond [(= f 300) 3666] [(<= 348 f 376) 0] [else 23]))))
    (define attackers
      (for/list ([i (in-range (cond [opening? 10] [(< f 404) 6] [else 0]))])
        (hash 'id (+ 300 i) 'type 'probe 'x 35.9 'y (+ 38.5 (* i 0.3))
              'hp 40 'max-hp 40 'shield 20 'hull-hp 20)))
    (define obs
      (hash 'frame f 'race race 'enemy-race 'Protoss
            'base-x 40.0 'base-y 40.0 'enemy-x 75.0 'enemy-y 140.0
            'natural-x 60.0 'natural-y 40.0
            'minerals 40 'gas 0 'supply-used (length miners) 'supply-cap 23
            'mineral-patches patches
            'ally-buildings (list (hash 'id 200 'type hall 'x 40.0 'y 40.0 'build-progress 1.0))
            'ally-units miners 'enemy-units attackers))
    (define step (hash-ref (step-live-bot-runtime! rt obs) 'fairplay-step-result))
    (define tags (hash-ref (rt-l2-scratch rt) 'v2-sticky-def-worker-tags '()))
    (define cmds (fairplay-step-result-wire-unit-commands step))
    (when (= f 336) (check-true (>= (length tags) 8)))
    (when (<= 340 f 400)
      (check-equal? (sort tags <) expected)
      (for ([cmd (in-list cmds)])
        (define ids (fairplay-unit-cmd-unit-tags cmd))
        (case (fairplay-unit-cmd-ability-id cmd)
          [(23)
           (check-false (memv 106 ids))
           (check-false (memv 107 ids))
           (when (and (>= f 348) (equal? (sort ids <) expected))
             (set! resumed? #t))]
          [(16 3666)
           (for ([id (in-list expected)]) (check-false (memv id ids)))
           (when (and (memv 106 ids) (memv 107 ids)) (set! peeled? #t))])))
    (when (= f 444) (check-equal? tags '())))
  (check-true resumed? "Healthy defenders get a new attack order after going idle")
  (check-true peeled? "Wounded workers withdraw together"))

(for ([race '(Terran Zerg Protoss)])
  (test-case (format "~a holds contact as the worker rush thins" race)
    (worker-melee race)))

(test-case "Reserve relaxes only for an existing worker melee"
  (define (reserve available enemies previous #:melee? [melee? #t]
                   #:cannon? [cannon? #f] #:evac? [evac? #f] #:floor [floor 0])
    (worker-defense-miner-reserve available enemies previous
                                  #:funding-floor floor #:cannon? cannon?
                                  #:evacuating? evac? #:worker-melee? melee?))
  (check-equal? (reserve 6 8 6) 0)
  (check-equal? (reserve 6 7 6) 0)
  (check-equal? (reserve 6 7 6 #:floor 2) 2)
  (check-equal? (reserve 6 7 0) 6)
  (check-equal? (reserve 6 7 6 #:melee? #f) 6)
  (check-equal? (reserve 6 7 6 #:cannon? #t) 4)
  (check-equal? (reserve 6 2 6 #:evac? #t) 0)
  (check-equal? (reserve 6 2 6) 6)
  (check-equal? (reserve 9 3 9) 4)
  (check-equal? (reserve 16 3 16) 6))
