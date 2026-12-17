#lang racket/base
(require rackunit racket/list racket/match
         "../lib/bot-runtime.rkt"
         "../lib/fairplay/fairplay-types.rkt"
         "../lib/fairplay/human-attention-controller.rkt")

;; Screen 43, PvP. Rounded tracker positions with synthetic worker
;; locations, orders and health. A forward Stalker is with two Zealots.
(define (unit tag type x y hp)
  (hash 'id tag 'tag tag 'type type 'x (exact->inexact x) 'y (exact->inexact y)
        'hp hp 'max-hp hp 'build-progress 1.0 'buffs '()))
(define (trial cam x y mode)
  (define rt (make-live-bot-runtime #:race 'Protoss))
  (define buildings
    (list (unit 1 'nexus 37 145 1000)
          (hash-set* (unit 2 'shield-battery 45 141 150) 'energy 50.0 'is-powered #t)
          (unit 3 'gateway 54 138 500) (unit 4 'gateway 52 141 500)
          (unit 5 'pylon 50 137 200) (unit 6 'pylon 66 144 200)))
  (define obs
    (hash 'race 'Protoss 'enemy-race (if (eq? mode 'banshee) 'Terran 'Protoss) 'minerals 0 'gas 0
          'supply-used 30 'supply-cap 50 'mineral-harvesters 16
          'base-x 37.0 'base-y 145.0 'natural-x 30.0 'natural-y 117.0
          'enemy-x 37.0 'enemy-y 34.0 'ally-buildings buildings
          'expansion-pads '((37.0 . 145.0) (30.0 . 117.0))))
  (define units
    (append (list (unit 270 'stalker x y 80) (unit 268 (if (eq? mode 'ground) 'zealot 'stalker) 93 97 80)
                  (unit 260 'zealot 89 96 100) (unit 261 'zealot 92 99 100))
            (for/list ([i (in-range (if (eq? mode 'empty) 0 16))])
               (hash-set (unit (+ i 100) 'probe (+ 32 (modulo i 7)) (+ 148 (quotient i 7)) 20) 'order-ability-id 3666))))
  (define raid
    (hash-set* (unit 272 (if (eq? mode 'banshee) 'banshee 'oracle) 34 149 100)
               'energy 60.0 'flying? #t 'buffs (if (eq? mode 'banshee) '() '(99))))
  (define (step t es)
    (define result
      (step-live-bot-runtime! rt (hash-set* obs 'frame t 'ally-units units 'enemy-units es
                                'ally-buildings (if (and (not (eq? mode 'main)) (>= t 5000))
                                                    (cons (hash-set (unit 7 'nexus 30 117 100) 'build-progress 0.12) buildings) buildings))))
    (for/list ([cmd (in-list (fairplay-step-result-wire-unit-commands (hash-ref result 'fairplay-step-result)))]
               #:when (ormap (lambda (id) (memv id '(270 268))) (fairplay-unit-cmd-unit-tags cmd)))
      (list t (fairplay-unit-cmd-unit-tags cmd) (fairplay-unit-cmd-ability-id cmd)
            (fairplay-unit-cmd-target-x cmd) (fairplay-unit-cmd-target-y cmd)
            (fairplay-unit-cmd-target-unit-tag cmd))))
  (step 4960 '())
  (reset-human-attention-controller! (rt-attention-controller rt) #:initial-cam-x cam #:initial-cam-y 145.0)
  (append*
   (for/list ([t (in-range 4980 5100 4)])
     (step t (cond
               [(and (eq? mode 'clear) (>= t 5004)) '()]
               [(eq? mode 'both) (list raid (unit 301 'stalker 65 144 80))]
               [else (list raid)])))))

(define (intercept? cmd)
  (match-define (list _ tags ability x y target) cmd)
  (and (member 268 tags) (member 270 tags) (= ability 23)
       (or (= target 272) (and (< x 42) (> y 143)))))

(for* ([cam '(37.0 92.0)] [mode '(main natural both banshee)])
  (test-case (format "The air defense pair reaches the wire with camera ~a and ~a" cam mode)
    (define commands (trial cam 44 139 mode))
    (check-true (ormap intercept? commands))
    (check-false (for/or ([cmd (in-list commands)])
                   (and (member 268 (cadr cmd)) (< (list-ref cmd 4) 120.0))))))

(test-case "A perimeter fight cannot divert both reinforcements before contact"
  (define commands (trial 37.0 55 135 'both))
  (check-true (ormap intercept? commands))
  (check-false (for/or ([cmd (in-list commands)])
                 (and (member 270 (cadr cmd)) (> (list-ref cmd 3) 60.0)))))

(for ([mode '(ground empty)])
  (test-case (format "No paired dispatch with ~a" mode)
    (define commands (trial 37.0 44 139 mode))
    (check-false (ormap intercept? commands))
    (check-true (for/or ([cmd (in-list commands)])
                  (and (member 268 (cadr cmd)) (< (list-ref cmd 4) 120.0))))))

(test-case "The forward Stalker rejoins the ground squad when the raid ends"
  (define commands (trial 37.0 44 139 'clear))
  (check-true (ormap intercept? commands))
  (check-true (for/or ([cmd (in-list commands)] #:when (> (car cmd) 5004))
                (define tags (cadr cmd))
                (and (member 268 tags) (member 260 tags) (not (member 270 tags))))))
