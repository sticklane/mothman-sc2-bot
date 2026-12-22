#lang racket/base
(require rackunit racket/list racket/match
         (only-in "../lib/perception/frame-perception.rkt" build-frame-perception)
         "../lib/bot-runtime.rkt"
         "../lib/fairplay/fairplay-types.rkt"
         "../lib/fairplay/human-attention-controller.rkt")

;; Screen 43, PvP. Rounded tracker positions with synthetic worker
;; locations, orders and health. A forward Stalker is with two Zealots.
(define (unit tag type x y hp)
  (hash 'id tag 'tag tag 'type type 'x (exact->inexact x) 'y (exact->inexact y)
        'hp hp 'max-hp hp 'build-progress 1.0 'buffs '()))
(define (trial cam x y mode #:free-camera? [free-camera? #t])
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
      (step-live-bot-runtime! rt #:free-camera? free-camera? (hash-set* obs 'frame t 'ally-units units 'enemy-units es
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

(test-case "Visit the missing Stalker before its first off-screen intercept"
  (define selected? #f)
  (define saw-partial? #f)
  (define (observe frame x y fix? intents explicit orders sync tour result)
    (when (>= frame 4980)
      (define groups
        (attention-feedback-bound-control-group-tags (fairplay-step-result-feedback result)))
      (define defense (hash-ref groups 3 '()))
      (when (and (memv 270 defense) (not (memv 268 defense)))
        (set! saw-partial? #t))
      (when (and fix? (in-fairplay-viewport? x y 93.0 97.0))
        (set! selected? #t))
      (unless selected?
        (check-false (memv 268 defense))
        (for ([c (in-list (fairplay-step-result-wire-unit-commands result))])
          (check-false (memv 268 (fairplay-unit-cmd-unit-tags c)))))))
  (define commands
    (parameterize ([current-attention-observer observe])
      (trial 37.0 44 139 'clear #:free-camera? #f)))
  (check-true saw-partial?)
  (check-true selected?)
  (check-true (ormap intercept? commands)))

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

;; PvP replay 53c79d54, tracker sample 12480. The aircraft and three
;; Stalkers use observed coordinates. The ground fight, mining and
;; camera positions are synthetic. Check actual orders after batching.
(define (response cam n air?)
  (define rt (make-live-bot-runtime #:race 'Protoss))
  (define buildings
    (list (unit 1 'nexus 32 136 1000)
          (unit 3 'gateway 47 131 500) (unit 4 'gateway 46 127 500)
          (unit 5 'pylon 50 137 200) (unit 6 'pylon 40 144 200)))
  (define obs
    (hash 'race 'Protoss 'enemy-race 'Protoss 'minerals 0 'gas 0
          'supply-used 40 'supply-cap 50 'mineral-harvesters 16
          'base-x 32.0 'base-y 136.0 'natural-x 31.0 'natural-y 113.0
          'enemy-x 144.0 'enemy-y 31.0 'ally-buildings buildings
          'expansion-pads '((32.0 . 136.0) (31.0 . 113.0))))
  (define units
    (append (list (unit 270 'stalker 51 101 80) (unit 268 'stalker 51 105 80)
                  (unit 269 'stalker 54 104 80)
                  (unit 260 'immortal 51 102 200) (unit 261 'immortal 52 99 200) (unit 262 'immortal 53 101 200))
            (if (= n 5) (list (unit 250 'immortal 53 100 200) (unit 251 'immortal 51 100 200)) '())
            (for/list ([i (in-range 16)])
               (hash-set (unit (+ i 100) 'probe (+ 28 (modulo i 7)) (+ 140 (quotient i 7)) 20) 'order-ability-id 3666))))
  (define raid
    (hash-set* (unit 272 'oracle 32 143 100)
               'energy 60.0 'flying? #t 'buffs '(99)))
  (define enemy (list (unit 301 'stalker 56 108 80)))
  (define (step t es)
    (define result (step-live-bot-runtime! rt (hash-set* obs 'frame t 'ally-units units 'enemy-units es)))
    (for/list ([cmd (in-list (fairplay-step-result-wire-unit-commands (hash-ref result 'fairplay-step-result)))]
               #:when (ormap (lambda (id) (memv id '(270 268 269 260 261 262))) (fairplay-unit-cmd-unit-tags cmd)))
      (list t (fairplay-unit-cmd-unit-tags cmd) (fairplay-unit-cmd-ability-id cmd)
            (fairplay-unit-cmd-target-x cmd) (fairplay-unit-cmd-target-y cmd)
            (fairplay-unit-cmd-target-unit-tag cmd))))
  (step 12420 enemy)
  (reset-human-attention-controller! (rt-attention-controller rt) #:initial-cam-x (car cam) #:initial-cam-y (cdr cam))
  (append* (for/list ([t (in-range 12480 12600 4)])
             (step t (if (and air? (< t 12544)) (cons raid enemy) enemy)))))

(for* ([cam '((32.0 . 136.0) (51.0 . 101.0))] [n '(3 5)])
  (test-case (format "Anti-air leaves a ground fight with ~a Immortals, camera ~a" n cam)
    (define orders (response cam n #t))
    (define (intercept-move? cmd)
      (match-define (list _ tags ab x y _) cmd)
      (and (= ab 16) (equal? tags '(268 269 270)) (< x 36.0) (> y 140.0)))
    (define during (filter (lambda (c) (< (car c) 12544)) orders))
    (check-true (ormap intercept-move? during))
    (check-true (for/or ([c (in-list during)])
                  (and (= (caddr c) 23) (member 260 (cadr c)) (> (cadddr c) 50.0))))
    (for ([c (in-list during)] #:when (member 268 (cadr c)))
      (check-true (intercept-move? c)))
    (check-false (ormap intercept-move? (filter (lambda (c) (>= (car c) 12544)) orders)))
    (define normal (response cam n #f))
    (check-false (ormap intercept-move? normal))
    (check-true (for/or ([c (in-list normal)])
                  (and (member 268 (cadr c)) (member 260 (cadr c)) (= 23 (caddr c)))))))

(test-case "Only complete, separated groups can move independently below the batch audit threshold"
  (define (dispatch n back front [tx 32.0])
    (define fp
      (build-frame-perception
       80 (for/list ([tag (in-range 1 (add1 n))]) (unit tag 'stalker 80 80 80))
       '() '() '() #:race 'Protoss))
    (define ctrl
      (make-human-attention-controller #:profile (make-pro-fairplay-profile 'Protoss)
                                       #:initial-cam-x 80.0 #:initial-cam-y 80.0))
    (define orders
      (list (make-intent-cmd #:source 'tactical-squad #:priority 1
                             #:squad-or-group-id 'home-defense #:unit-tags back
                             #:ability-id 16 #:target-kind 'point #:target-x tx #:target-y 81.0)
            (make-intent-cmd #:source 'tactical-viewport #:priority 2
                             #:squad-or-group-id 'main-army #:unit-tags front
                             #:ability-id 23 #:target-kind 'point #:target-x 83.0 #:target-y 81.0)))
    (for/list ([c (in-list (fairplay-step-result-wire-unit-commands
                            (step-human-attention-controller! ctrl fp 80 orders)))])
      (fairplay-unit-cmd-unit-tags c)))
  (define guards '(1 2 3))
  (define fighters '(4 5 6))
  (check-not-false (member guards (dispatch 6 guards fighters)))
  (check-equal? (dispatch 7 guards fighters) '())
  (check-false (member '(1) (dispatch 6 '(1) '(2 3 4 5 6))))
  (check-false (member guards (dispatch 8 guards '(4 5 6 7 8))))
  (check-equal? (dispatch 6 guards fighters 82.0) '((1 2 3 4 5 6))))

(test-case "A bound defense group can intercept a sighted raider while the rest of a small army is busy"
  ;; Two Stalkers and a Zealot at the natural, four other fighters.
  ;; The main army has no simultaneous order to merge with the intercept.
  (define guards '(1 2 3))
  (define (dispatch n #:bound [bound guards] #:actors [actors guards]
                    #:display [display 1] #:x [x 38.0] #:ability [ability 23])
    (define ctrl
      (make-human-attention-controller #:profile (make-pro-fairplay-profile 'Protoss)
                                       #:initial-cam-x 65.0 #:initial-cam-y 145.0))
    (define fp
      (build-frame-perception
       80 (for/list ([tag (in-range 1 (add1 n))])
            (unit tag (if (= tag 3) 'zealot 'stalker) 65 145 80))
       (list (unit 20 'nexus 38 146 1000))
       (list (hash-set* (unit 30 'oracle 38 145 100) 'flying? #t 'display-type display))
       '() #:race 'Protoss))
    (attention-controller-bind-control-group! ctrl 3 bound)
    (define order
      (make-intent-cmd #:source 'tactical-squad #:priority 1
                       #:squad-or-group-id 'home-defense #:unit-tags actors
                       #:ability-id ability #:target-kind 'point #:target-x x #:target-y 145.0))
    (map fairplay-unit-cmd-unit-tags
         (fairplay-step-result-wire-unit-commands
          (step-human-attention-controller! ctrl fp 80 (list order)))))
  (check-equal? (dispatch 7) (list guards))
  (check-equal? (dispatch 6 #:actors '(1 2) #:bound '(1 2)) '((1 2)))
  (check-equal? (dispatch 8) '())
  (check-equal? (dispatch 7 #:actors '(1 2)) '())
  (check-equal? (dispatch 7 #:actors '(1) #:bound '(1)) '())
  (check-equal? (dispatch 7 #:bound '()) '())
  (check-equal? (dispatch 7 #:display 2) '())
  (check-equal? (dispatch 7 #:x 25.0) '())
  (check-equal? (dispatch 7 #:ability 16) '()))
