#lang racket/base

(require rackunit racket/list
         "../lib/plan/macro-ability-policy.rkt"
         "../lib/perception/frame-perception.rkt"
         "../lib/bot-runtime.rkt"
         "../lib/fairplay/fairplay-types.rkt")

(define (unit tag type x y hp)
  (hasheq 'id tag 'tag tag 'type type 'unit-type type 'x x 'y y 'hp hp 'max-hp hp 'build-progress 1.0))

;; The main is already injected. The natural loses its buff while its Queen
;; is crossing to reinforce a second Queen at the main.
(define buildings
  (list (hash-set (unit 1 'lair 124.5 159.5 2000) 'buffs '(11))
        (unit 2 'hatchery 95.5 157.5 1500)
        (unit 3 'hatchery 90.5 132.5 1500)
        (unit 4 'creep-tumor-burrowed 98.0 147.0 50)
        (unit 5 'spawning-pool 127.5 155.5 1000)))
(define raid (hash-set (unit 6 'battlecruiser 134.9 167.7 550) 'flying? #t))
(define queen
  (hash-set* (unit 7 'queen 108.5 151.5 175) 'order-ability-id 23
             'order-target-x 134.0 'order-target-y 167.0 'energy 43))
(define defender
  (hash-set* (unit 8 'queen 129.5 155.9 175) 'order-ability-id 23
             'order-target-id 6 'energy 26))
(define (pairs q enemies)
  (define queens (list q defender))
  (define fp (build-frame-perception 7773 queens buildings enemies '() #:race 'Zerg))
  (define decision
    (plan-zerg-queen-macro-abilities #:queens queens #:hatcheries (frame-perception-ally-ths fp)
                                       #:loop 7773 #:perception fp #:active-tumor-count 1))
  (zerg-queen-ability-decision-inject-pairs decision))

(test-case "An air defender keeps an observed attack on the intruder while approaching"
  (check-false (assv 7 (pairs queen (list raid))))
  (check-false (assv 7 (pairs (hash-set* queen 'order-target-id 6
                                         'order-target-x #f 'order-target-y #f)
                              (list raid)))))
(test-case "Inject remains available without a matching live threat"
  (for ([enemies (list '() (list (hash-set raid 'x 119.0))
                       (list (hash-set* raid 'type 'overlord 'unit-type 'overlord))
                       (list (hash-set raid 'display-type 2)))])
    (check-equal? (assv 7 (pairs queen enemies)) '(7 . 2)))
  (check-equal? (assv 7 (pairs (hash-set queen 'order-ability-id 0) (list raid))) '(7 . 2))
  (check-equal? (assv 7 (pairs (hash-set queen 'order-target-id 9) (list raid))) '(7 . 2))
  (check-equal? (assv 7 (pairs (hash-set queen 'order-target-x 146.0)
                              (list (hash-set raid 'x 146.0))))
                '(7 . 2)))

(test-case "Inject releases after the attacker leaves through the live command path"
  (define rt (make-live-bot-runtime #:race 'Zerg))
  (define obs
    (hash 'race 'Zerg 'enemy-race 'Terran 'base-x 124.5 'base-y 159.5
          'natural-x 95.5 'natural-y 157.5 'enemy-x 36.5 'enemy-y 48.5
          'minerals 50 'gas 56 'supply-used 51 'supply-cap 74
          'expansion-pads '((124.5 . 159.5) (95.5 . 157.5) (90.5 . 132.5))
          'ally-buildings buildings 'ally-units (list queen defender)))
  (define (casts start end enemies)
    (for*/list ([frame (in-range start end 6)]
                [cmd (in-list (fairplay-step-result-wire-unit-commands
                               (hash-ref (step-live-bot-runtime!
                                          rt (hash-set* obs 'frame frame 'enemy-units enemies))
                                         'fairplay-step-result)))]
                #:when (and (member 7 (fairplay-unit-cmd-unit-tags cmd))
                            (= 251 (fairplay-unit-cmd-ability-id cmd))))
      (fairplay-unit-cmd-target-unit-tag cmd)))
  (define during (casts 7773 7905 (list raid)))
  (define after (casts 7905 8121 '()))
  (check-equal? during '())
  (check-not-false (member 2 after)))
