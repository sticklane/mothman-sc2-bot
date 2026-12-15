#lang racket/base
(require rackunit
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
