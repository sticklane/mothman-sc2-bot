#lang racket/base
(require rackunit racket/list
         "../lib/perception/frame-perception.rkt"
         "../lib/tactics/tactics-types.rkt"
         "../lib/tactics/tactics-engine.rkt"
         "../lib/tactics/squad-registry.rkt")

(define (unit id sym x y [hp 100.0])
  (hasheq 'id id 'tag id 'type sym 'unit-type sym 'x x 'y y 'z 12.0
          'hp hp 'max-hp hp 'shield 0.0 'energy 0.0 'weapon-cooldown 0.0 'build-progress 1.0))
(define wall
  (list (unit 30 'nexus 124.5 48.5 1000.0)
        (unit 31 'pylon 121.0 58.0)
        (unit 32 'forge 126.5 59.5)
        (unit 33 'gateway 116.5 58.5)
        (unit 34 'cybernetics-core 120.5 61.5)
        (unit 35 'photon-cannon 122.0 54.0)
        (unit 36 'pylon 126.0 54.0)))
(define (result eng frame units bs enemies focus? plan)
  (define fp (build-frame-perception frame units bs enemies '() #:race 'Protoss))
  (define budget
    (make-default-fairplay-tactical-budget
     #:frame frame #:cam-x (if focus? 117.0 1.0) #:cam-y 57.0 #:camera-fixated? focus?
     #:focused-squad-id 'home-defense #:max-onscreen-batches 4 #:max-offscreen-batches 1))
  (step-tactics-engine! eng fp #f #f budget #f #:natural-wall plan))
(define (step eng frame units bs enemies [focus? #t] [plan #f])
  (tactics-step-result-command-batches (result eng frame units bs enemies focus? plan)))

(define (pack x y)
  (for/list ([i (in-range 8)])
    (unit (+ 100 i) 'zergling x (+ y (* 0.5 i)) 35.0)))
(define (guard eng)
  (hash-ref (hash-ref (squad-registry-tether-map (tactics-engine-state-registry eng)) 0)
            'choke-door-tag))
(define (commands-for tag orders)
  (filter (lambda (b) (memv tag (tactical-command-batch-unit-tags b))) orders))

;; With one Nexus the natural defaults to the main. The Pylon and Core
;; have a one-tile gap but the Zerglings have already entered production.
(for* ([n '(1 2)] [focus? '(#t #f)])
  (test-case (format "Defend inside the base with ~a defenders, camera focused ~a" n focus?)
    (define eng (make-tactics-engine-state))
    (define units (take (list (unit 1 'zealot 115.5 56.0) (unit 2 'zealot 115.0 55.0)) n))
    (define attacks 0)
    (for ([f (in-range 6908 6972 4)])
      (define out (result eng f units wall (pack 111.0 54.0) focus? #f))
      (define orders (tactics-step-result-command-batches out))
      (for ([req (in-list (tactics-step-result-camera-requests out))])
        (check-not-equal? (cons (camera-salience-request-focus-x req)
                                (camera-salience-request-focus-y req))
                          '(120.75 . 59.75)))
      (check-false (guard eng))
      (for ([b (in-list orders)])
        (check-false (and (eq? (tactical-command-batch-kind b) 'batch-move)
                          (< (abs (- (tactical-command-batch-target-x b) 120.75)) 1.0)
                          (< (abs (- (tactical-command-batch-target-y b) 59.75)) 1.0)))
        (when (eq? (tactical-command-batch-kind b) 'batch-attack-unit)
          (set! attacks (add1 attacks)))))
    (when focus? (check-true (positive? attacks)))))

(define plan (hasheq 'slot-1 '(116.5 . 58.5) 'slot-2 '(120.5 . 58.5) 'door '(118.5 . 58.5)))
(define buildings (list (car wall) (unit 33 'gateway 116.5 58.5)
                        (unit 34 'cybernetics-core 120.5 58.5)))

;; In a one-base opening the first Zealot arrived 227 loops into the
;; Core's 800-loop warp. The natural was over 30 tiles from the Nexus.
(for ([focus? '(#t #f)])
  (test-case (format "Cover the planned gap during warp-in, focused ~a" focus?)
    (define eng (make-tactics-engine-state))
    (define door '(117.5 . 57.5))
    (define layout (hasheq 'slot-1 '(118.5 . 59.5) 'slot-2 '(115.5 . 55.5)
                           'door door 'sealed? #t 'grid-solved? #t))
    (define home (list (unit 30 'nexus 120.5 23.5) (unit 31 'pylon 121.0 58.0)
                       (unit 33 'gateway 118.5 59.5)))
    (define core (unit 34 'cybernetics-core 115.5 55.5))
    (define (warping fraction)
      (cons (hash-set core 'build-progress fraction) home))
    (define (run f bs x enemies)
      (define out (result eng f (list (unit 8 'zealot x 57.5)) bs enemies focus? layout))
      (commands-for 8 (tactics-step-result-command-batches out)))
    (define wave (pack 117.5 62.0))
    (define approach (run 2288 (warping (/ 227.0 800.0)) 119.0 '()))
    (check-equal? (guard eng) 8)
    (check-equal? (map tactical-command-batch-kind approach) '(batch-move))
    ;; A remote control group approaches via the integer minimap grid.
    (check-equal? (cons (tactical-command-batch-target-x (car approach))
                        (tactical-command-batch-target-y (car approach)))
                  (if focus? door '(117.0 . 57.0)))
    (define hold (run 2320 (warping 0.32) 117.5 wave))
    (check-equal? (guard eng) 8)
    (check-equal? (map tactical-command-batch-kind hold) (if focus? '(batch-hold) '()))
    (for ([bs (list home (warping 0.0) (cons (hash-set core 'x 113.5) home))]
          [f '(2324 2328 2332)])
      (run f bs 117.5 wave)
      (check-false (guard eng)))
    (run 2336 (warping 0.01) 117.5 wave)
    (check-equal? (guard eng) 8)
    (run 2340 (warping 0.02) 117.5 (pack 117.5 49.0))
    (check-false (guard eng))))

(test-case "Hold an occupied wall against an approach, release on breach and restore after clearing"
  (define eng (make-tactics-engine-state))
  (define units (list (unit 1 'zealot 118.5 58.5)))
  (define (hold f enemies)
    (define orders (step eng f units buildings enemies #t plan))
    (check-equal? (guard eng) 1)
    (check-equal? (map tactical-command-batch-kind (commands-for 1 orders)) '(batch-hold)))
  (hold 7100 '())
  (hold 7112 (pack 118.5 62.0))
  (define breached (step eng 7124 units buildings (pack 123.0 49.0) #t plan))
  (check-false (guard eng))
  (check-false (member 'batch-hold (map tactical-command-batch-kind breached)))
  (hold 7352 '()))

(test-case "A passing Zealot stays free to fight while the guard returns"
  (define eng (make-tactics-engine-state))
  (define first (unit 1 'zealot 117.0 54.0))
  (define second (unit 2 'zealot 118.5 58.5))
  (define enemy (list (unit 100 'zergling 118.5 62.0)))
  (define start (step eng 7600 (list first) buildings enemy #t plan))
  (check-equal? (map tactical-command-batch-kind (commands-for 1 start)) '(batch-move))
  (for ([frame (in-range 7604 7640 4)])
    (define bs (step eng frame (list first second) buildings enemy #t plan))
    (check-equal? (guard eng) 1)
    (for ([b (in-list (commands-for 1 bs))])
      (check-eq? (tactical-command-batch-kind b) 'batch-move)
      (check-equal? (cons (tactical-command-batch-target-x b) (tactical-command-batch-target-y b))
                    (hash-ref plan 'door)))
    (check-equal? (map tactical-command-batch-kind (commands-for 2 bs)) '(batch-attack-unit))))

;; The first Zealot can catch a Zergling in the main, then chase it
;; outside the Cannon's range as the next wave crosses the ramp.
(for ([focus? '(#t #f)])
  (test-case (format "Stop a chase and cover a split Zergling wave, camera focused ~a" focus?)
    (define base (filter (lambda (u) (not (= (hash-ref u 'id) 34))) wall))
    (define (orders #:x [x 115.0] #:enemies [enemies (take (pack 110.0 56.0) 1)]
                    #:bs [bs base] #:units [units '()])
      (commands-for 1
        (step (make-tactics-engine-state) 3376 (cons (unit 1 'zealot x 56.0) units)
              bs enemies focus?)))
    (define (attacking? bs)
      (check-equal? (map tactical-command-batch-kind bs)
                    (list (if focus? 'batch-attack-unit 'batch-attack-pos))))
    (for* ([n '(1 8)] [x '(110.0 104.0 99.0)])
      (define moves (orders #:x (+ x 5.0) #:enemies (take (pack x 56.0) n)))
      (check-equal? (map tactical-command-batch-kind moves) '(batch-move))
      (define b (car moves))
      (check-true (< (magnitude (make-rectangular (- (tactical-command-batch-target-x b) 122.0)
                                                 (- (tactical-command-batch-target-y b) 54.0))) 7.0)))
    (define split (orders #:enemies (list (unit 100 'zergling 110.0 56.0)
                                          (unit 202 'zergling 124.0 51.0))))
    (attacking? split)
    (if focus?
        (check-equal? (tactical-command-batch-target-tag (car split)) 202)
        (check-true (> (tactical-command-batch-target-x (car split)) 120.0)))
    (attacking? (orders #:x 111.0))
    (attacking? (orders #:enemies (pack 116.0 56.0)))
    (attacking? (orders #:enemies (list (unit 100 'zergling 110.0 56.0)
                                        (unit 203 'roach 110.0 57.0))))
    (attacking? (orders #:units (list (unit 52 'probe 109.0 55.5))))
    (attacking? (orders #:bs (cons (unit 98 'gateway 108.0 54.5) base)))
    (attacking? (orders #:bs (cons (unit 90 'nexus 96.0 62.0) base)))
    (define tower (findf (lambda (b) (= (hash-ref b 'id) 35)) base))
    (define no-tower (remq tower base))
    (attacking? (orders #:bs no-tower))
    (attacking? (orders #:bs (cons (hash-set tower 'powered? #f) no-tower)))
    (attacking? (orders #:bs (cons (hash-set tower 'build-progress 0.5) no-tower)))))

;; A worker line can be defended at a gap that was never part of the
;; natural wall plan. Keep the unit already there, even with a Zealot free.
(for* ([nexus? '(#t #f)] [direction '(1.0 -1.0)] [cooldown '(0.0 20.0)])
  (test-case (format "Guard a staffed production gap, Nexus ~a, approach ~a, cooldown ~a"
                     nexus? direction cooldown)
    (define eng (make-tactics-engine-state))
    (define (at id kind dx dy)
      (unit id kind (+ 117.0 (* dx direction)) (+ 57.0 (* dy direction))))
    (define sides (list (at 33 'gateway -1.0 -2.0) (at 34 'cybernetics-core 2.0 1.0)))
    (define bs (if nexus? (cons (at 30 'nexus -5.0 5.0) sides) sides))
    (define army (list (hash-set (at 1 'adept 0.0 0.0) 'weapon-cooldown cooldown)
                       (at 2 'zealot -3.0 1.0)))
    (define workers (for/list ([i (in-range 5)]) (at (+ 50 i) 'probe (- i 8.0) 6.0)))
    (define wave (for/list ([i (in-range 8)]) (at (+ 100 i) 'zergling 4.0 (- (* i 0.5) 5.0))))
    (define (check-step f guard? #:ws [ws workers] #:bs [buildings bs] #:enemy [enemy wave]
                        #:staging? [staging? #f])
      (define out (step eng f (append army ws) buildings enemy))
      (define batches (commands-for 1 out))
      (define orders (map tactical-command-batch-kind batches))
      (check-equal? (guard eng) (and guard? 1) (format "registry at ~a" f))
      (cond
        [guard?
         (check-equal? orders '(batch-hold))
         (check-equal? (map tactical-command-batch-selection-mode batches) '(single-caster))]
        ;; Without a Nexus the released Adept stages with home defense.
        ;; Its normal volley holds only while a shot is ready.
        [(and staging? (not nexus?) (zero? cooldown))
         (check-equal? orders '(batch-hold))
         (check-equal? (map tactical-command-batch-selection-mode batches) '(viewport-box))]
        [(and staging? (not nexus?)) (check-equal? orders '(batch-move))]
        [else (check-false (member 'batch-hold orders))]))
    (check-step 180 #t)
    (check-step 184 #f #:enemy (cons (at 120 'zergling -2.0 2.0) wave))
    (check-step 204 #t)
    (check-step 208 #f #:staging? #t #:ws (for/list ([w (in-list workers)]) (hash-set w 'x 65.0)))
    (check-step 228 #t)
    (check-step 232 #f #:staging? #t #:bs (cons (at 33 'gateway 6.0 2.0) (remq (car sides) bs)))
    (check-step 236 #f #:staging? #t #:enemy (cons (at 120 'roach 3.0 -2.0) wave))
    (check-step 240 #f #:enemy '())))

;; The paired speedling drill placed the Adept just inside the diagonal
;; corners. The two starts mirror the same observed sub-tile displacement.
(for* ([direction '(1.0 -1.0)] [focus? '(#t #f)])
  (test-case (format "Keep an offset Adept between the wall corners, facing ~a, focused ~a"
                     direction focus?)
    (define eng (make-tactics-engine-state))
    (define (at id kind dx dy)
      (unit id kind (+ 117.0 (* dx direction)) (+ 57.0 (* dy direction))))
    (define sides (list (at 33 'gateway -1.5 -1.5) (at 34 'cybernetics-core 1.5 1.5)))
    (define cover (list (at 31 'pylon -4.0 -1.0) (at 32 'shield-battery 1.0 -1.0)))
    (define army (list (at 2 'stalker -0.44 1.82) (at 3 'stalker -0.44 3.0)
                       (at 4 'probe -4.0 7.0) (at 5 'probe -6.0 8.0)))
    (define wave
      (for/list ([i (in-range 18)])
        (at (+ 100 i) 'zergling (+ 2.0 (* (modulo i 6) 0.6)) (- (* (quotient i 6) 0.7) 4.0))))
    (define adept (at 1 'adept -0.479248046875 0.760986328125))
    (define (run f defender enemies [buildings sides])
      (define out (step eng f (cons defender army) (append buildings cover) enemies focus?))
      (map tactical-command-batch-kind (commands-for 1 out)))
    (define held (run 180 adept wave))
    (check-equal? (guard eng) 1)
    (check-equal? held (if focus? '(batch-hold) '()))
    (check-false (memq 'batch-hold (run 184 adept (cons (at 200 'zergling -2.0 2.0) wave))))
    (check-false (guard eng))
    (run 188 adept wave)
    (check-equal? (guard eng) 1)
    ;; A runner can fit on just one side even when the other is blocked.
    (run 192 (at 1 'adept -0.5 1.5) wave)
    (check-false (guard eng))
    (run 196 adept wave (list (car sides)))
    (check-false (guard eng))
    (run 200 adept wave (list (car sides) (hash-set (cadr sides) 'build-progress 0.5)))
    (check-false (guard eng))
    (run 204 (at 1 'adept 0.0 0.0) wave
         (list (at 33 'gateway -2.0 0.0) (at 34 'cybernetics-core 2.0 0.0)))
    (check-equal? (guard eng) 1)
    ;; Adjacent buildings share a straight edge. There is no door to staff.
    (run 208 (at 1 'adept 0.0 2.0) wave
         (list (at 33 'gateway -1.5 0.0) (at 34 'cybernetics-core 1.5 0.0)))
    (check-false (guard eng))))

(test-case "Request the camera at a staffed gap and keep the defender out of remote attacks"
  (define eng (make-tactics-engine-state))
  (define line (list (unit 33 'gateway 115.5 55.5) (unit 34 'cybernetics-core 118.5 58.5)))
  (define units (list (unit 1 'adept 116.5 57.0) (unit 2 'stalker 115.0 58.0)
                      (unit 3 'probe 111.0 61.0)))
  (define wave (pack 120.0 52.0))
  (define off (result eng 512 units line wave #f #f))
  (check-equal? (guard eng) 1)
  (check-equal? (commands-for 1 (tactics-step-result-command-batches off)) '())
  (check-true (for/or ([req (in-list (tactics-step-result-camera-requests off))])
                (and (= (camera-salience-request-focus-x req) 116.5)
                     (= (camera-salience-request-focus-y req) 57.0))))
  (check-equal? (map tactical-command-batch-kind (commands-for 1 (step eng 520 units line wave)))
                '(batch-hold)))

;; A second wave reached a remote production wall while both fresh
;; Zealots were walking 35 tiles back to the mineral line.
(define (between-waves focus? #:enemies [enemies (pack 57.0 22.0)]
                       #:frame [frame 3720] #:broken? [broken? #f]
                       #:returning [returning '()] #:first [first enemies]
                       #:extra [extra '()] #:drift? [drift? #f] #:build? [build? #f])
  (define eng (make-tactics-engine-state))
  (define plan (hasheq 'slot-1 '(56.5 . 19.5) 'slot-2 '(54.5 . 23.5)
                       'door '(55.5 . 21.5) 'sealed? #t 'grid-solved? #t))
  (define bs (list (unit 31 'gateway 56.5 19.5) (unit 32 'gateway 54.5 23.5)
                   (unit 33 'pylon 52.0 18.0) (unit 30 'nexus 19.5 15.5)))
  (define plug (unit 1 'zealot 55.1 21.1 16.0))
  (define support (unit 2 'zealot 53.8 21.2 150.0))
  (define probe (unit 4 'probe 16.0 14.0 40.0))
  (define (run f allies buildings foes)
    (define fp (build-frame-perception f (cons probe allies) buildings foes '() #:race 'Protoss))
    (define budget
      (make-default-fairplay-tactical-budget
       #:frame f #:cam-x (if focus? 55.0 19.0) #:cam-y 21.0 #:camera-fixated? focus?
       #:focused-squad-id 'home-defense #:max-onscreen-batches 4 #:max-offscreen-batches 1))
    (tactics-step-result-command-batches
     (step-tactics-engine! eng fp #f #f budget #f #:natural-wall plan)))
  (run 2960 (list plug) bs first)
  (run 3520 (list plug support) bs enemies)
  (define allies (list* plug support (unit 3 'zealot 51.5 21.5 150.0) extra))
  (define drifting (list plug (unit 2 'zealot 46.0 19.0 150.0)))
  (define orders
    (append* (for/list ([f (in-range frame (+ frame 80) 4)])
               (define late? (> f frame))
               (define buildings
                 (cond [broken? (cdr bs)]
                       [(and build? late?) (cons (unit 35 'pylon 54.0 21.0) bs)]
                       [else bs]))
               (run f (cond [(and drift? late?) drifting]
                            [drift? (list plug support)]
                            [else allies])
                    buildings returning))))
  (define reg (tactics-engine-state-registry eng))
  (define hd (hash-ref (squad-registry-squads reg) 'home-defense))
  (values (squad-registry-tags-for reg 'home-defense)
          (squad-record-anchor-x hd) orders))

(for ([focus? '(#t #f)])
  (test-case (format "Cover a wounded wall guard through a lull, focused ~a" focus?)
    (define-values (tags x orders) (between-waves focus?))
    (check-equal? (sort tags <) '(1 2 3))
    (check-true (<= 50.0 x 55.5))
    (for ([b orders] #:when (eq? (tactical-command-batch-kind b) 'batch-move))
      (check-true (>= (tactical-command-batch-target-x b) 48.0)))))

(test-case "A scout, a lost wall or a long quiet spell releases the reserves"
  (define (released? thunk)
    (define-values (tags x orders) (thunk))
    (check-false (memv 2 tags))
    (check-false (memv 3 tags)))
  (released? (lambda () (between-waves #t #:enemies (take (pack 57.0 22.0) 1))))
  (released? (lambda () (between-waves #t #:first '())))
  (released? (lambda () (between-waves #t #:first (pack 21.0 16.0))))
  (released? (lambda () (between-waves #t #:broken? #t)))
  (released? (lambda () (between-waves #t #:frame 4800))))

(test-case "A runby past the door takes priority over holding the wall"
  (define-values (tags x orders) (between-waves #t #:returning (pack 23.0 16.0)))
  (check-true (< x 45.0)))

(test-case "A distant reinforcement stays available to the main army"
  (define-values (tags x orders)
    (between-waves #t #:extra (list (unit 5 'zealot 13.0 15.0 150.0))))
  (check-equal? (sort tags <) '(1 2 3)))

(test-case "A reserve already walking away must return to its original post"
  (define-values (tags x orders) (between-waves #t #:drift? #t))
  (check-true (> x 50.0))
  (check-not-false
   (for/or ([b (in-list (commands-for 2 orders))])
     (and (memq (tactical-command-batch-kind b) '(batch-move batch-attack-pos))
          (> (tactical-command-batch-target-x b) 50.0)))))

(test-case "A new structure blocks the reserve's previous post"
  (define-values (tags x orders) (between-waves #t #:drift? #t #:build? #t))
  (check-equal? (sort tags <) '(1 2))
  (check-equal? x 46.0))

;; The first fighter can emerge at a two-tile opening before the
;; production line has a second completed Gateway or a Core.
(for* ([sign '(1.0 -1.0)] [focus? '(#t #f)])
  (test-case (format "Screen the Gateway against approaching melee, side ~a, focused ~a" sign focus?)
    (define eng (make-tactics-engine-state))
    (define (at id type x y) (unit id type (+ 117.0 x) (+ 57.0 (* sign y))))
    (define nexus (at 30 'nexus 24.5 -16.5))
    (define pylon (at 31 'pylon 0.0 -2.0))
    (define gateway (at 32 'gateway -0.5 2.5))
    (define wall (list nexus pylon gateway))
    (define zealot (at 1 'zealot 0.0 0.0))
    (define probe (at 2 'probe 24.0 -17.0))
    (define wave (for/list ([i (in-range 4)]) (at (+ i 10) 'zergling -16.0 (+ i 10.0))))
    (define (run frame #:bs [bs wall] #:wave [es wave] #:guard [u zealot]
                 #:posture [posture 'defend-rush] #:walk [walk #f])
      (define fp (build-frame-perception frame (list u probe) bs es '() #:race 'Protoss
                                         #:map-grids (and walk (hash 'pathing-ref walk))))
      (define budget (make-default-fairplay-tactical-budget
                      #:frame frame #:cam-x (if focus? 117.0 1.0) #:cam-y 57.0
                      #:camera-fixated? focus? #:focused-squad-id 'home-defense
                      #:max-onscreen-batches 4 #:max-offscreen-batches 1))
      (define out (step-tactics-engine! eng fp #f (make-default-macro-tactical-intent #:posture posture)
                                        budget #f))
      (commands-for 1 (tactics-step-result-command-batches out)))
    (define opening (run 2360))
    (check-equal? (guard eng) 1)
    (check-equal? (map tactical-command-batch-kind opening)
                  (if focus? '(batch-hold) '(batch-move)))
    (unless focus?
      (check-equal? (cons (tactical-command-batch-target-x (car opening))
                          (tactical-command-batch-target-y (car opening)))
                    '(117.0 . 57.0)))
    ;; A melee unit wrapping the Pylon can be closer to home than
    ;; the guard. A runner that has cleared the Pylon needs pursuit.
    (run 2361 #:wave (cons (at 99 'zergling 1.25 -2.4) wave))
    (check-equal? (guard eng) 1)
    (run 2362 #:wave (cons (at 99 'zergling 2.25 -2.4) wave))
    (check-false (guard eng))
    (run 2363 #:guard (at 1 'zealot 1.5 -2.5)
         #:wave (cons (at 99 'zergling 2.4 -2.5) wave))
    (check-equal? (guard eng) 1)
    (run 2364 #:wave (cons (at 99 'zergling 5.0 -3.0) wave))
    (check-false (guard eng))
    (run 2368)
    (check-equal? (guard eng) 1)
    (run 2372 #:wave (list (at 99 'roach -4.0 1.0)))
    (check-false (guard eng))
    (run 2376 #:bs (list nexus gateway))
    (check-false (guard eng))
    (run 2380 #:bs (cons (at 35 'nexus 4.5 -10.5) wall))
    (check-false (guard eng))
    (run 2384 #:guard (at 1 'zealot -7.0 0.0))
    (check-false (guard eng))
    (run 2388 #:posture 'macro-expand)
    (check-false (guard eng))
    (run 2389 #:posture 'macro-expand
         #:wave (list (hash-set (at 99 'zergling 1.25 -2.4) 'snapshot? #t)))
    (check-false (guard eng))
    (run 2390 #:posture 'macro-expand #:guard (at 1 'zealot 1.5 -2.5)
         #:wave (cons (at 99 'zergling 2.4 -2.5) wave))
    (check-equal? (guard eng) 1)
    (run 2391 #:guard (at 1 'zealot 1.5 -2.5)
         #:wave (list (at 99 'zergling 2.4 -2.5) (at 98 'zergling 3.15 -2.5)))
    (check-equal? (guard eng) 1)
    (define held (hash-ref (hash-ref (squad-registry-tether-map (tactics-engine-state-registry eng)) 0)
                           'choke-door-xy))
    (check-equal? held (cons 118.5 (- 57.0 (* sign 2.5))))
    (run 2392 #:wave '())
    (check-false (guard eng))
    (run 2396 #:wave (cons (at 99 'zergling 23.0 -16.0) wave))
    (check-false (guard eng))
    (run 2400 #:bs (list nexus gateway (hash-set pylon 'build-progress 0.9)))
    (check-false (guard eng))
    (check-false (occupied-wall-guard
                  (build-frame-perception 2404 (list zealot probe (at 4 'zealot 7.0 -5.0))
                                          wall wave '() #:race 'Protoss) #t))
    (define flank (list (at 99 'zergling -8.0 -5.0)))
    (define corner (run 2460 #:wave flank))
    (check-equal? (guard eng) 1)
    (define pt (hash-ref (hash-ref (squad-registry-tether-map (tactics-engine-state-registry eng)) 0)
                         'choke-door-xy))
    (check-true (> (car pt) 118.0))
    (check-equal? (cdr pt) (- 57.0 (* sign 3.0)))
    (when focus?
      (check-equal? (map tactical-command-batch-kind corner) '(batch-move))
      (check-equal? (tactical-command-batch-target-y (car corner)) (cdr pt)))
    (run 2464 #:wave flank #:walk (lambda (x y) (if (= y (cdr pt)) 0 1)))
    (check-false (guard eng))
    (run 2468 #:wave flank #:walk (lambda (_x _y) 1))
    (check-equal? (guard eng) 1)
    (run 2472 #:wave flank #:bs (cons (at 45 'shield-battery 1.5 -3.0) wall))
    (check-false (guard eng))))

(test-case "Respond to visible melee damage away from the occupied Gateway"
  (define probe (unit 2 'probe 100.0 40.0))
  (define guard (hash-set (unit 1 'zealot 87.4 30.9) 'shield 35.0))
  (define nexus (unit 3 'nexus 124.5 48.5))
  (define pylon (unit 4 'pylon 86.0 31.0))
  (define gate (unit 5 'gateway 85.5 35.5))
  (define core (hash-set* (unit 6 'cybernetics-core 81.5 30.5)
                          'hp 35.0 'max-hp 1100.0))
  (define ling (unit 7 'zergling 81.5 28.6))
  (define (post b es [fighter guard])
    (define pair (occupied-wall-guard
                  (build-frame-perception 3100 (list fighter probe) (list nexus pylon gate b)
                                          es '() #:race 'Protoss) #t))
    (and pair (cdr pair)))
  (define healthy (hash-set core 'hp 1100.0))
  (define quiet (post healthy (list ling)))
  (define damaged (hash-set core 'hp 100.0))
  (check-equal? (post damaged (list ling)) quiet)
  (define clustered (for/list ([i (in-range 4)])
                      (hash-set* ling 'x (+ 80.0 (* 0.75 i)) 'id (+ i 15) 'tag (+ i 15))))
  (check-not-equal? (post damaged clustered) quiet)
  (define halfway (hash-set (unit 1 'zealot 82.8 28.9) 'shield 35.0))
  (check-equal? (post core (list ling) halfway) (cons 81.5 28.6))
  (define touching (hash-set halfway 'x 82.2))
  (check-equal? (post core (list ling) touching) quiet)
  (check-false (post healthy (list ling) halfway))
  (check-false (post core (list ling) (hash-set* halfway 'hp 5.0 'shield 0.0)))
  (check-equal? (post core (list ling) (hash-set* guard 'hp 5.0 'shield 0.0)) quiet)
  (check-false (post core (list ling) (unit 1 'zealot 75.0 29.0)))
  (check-false (post core (list ling (unit 9 'roach 81.5 29.0))))
  (check-equal? (post core (list ling)) (cons 81.5 28.6))
  (check-equal? (post core (list (hash-set ling 'snapshot? #t))) quiet)
  (check-equal? (post core (list (hash-set ling 'y 27.0))) quiet)
  (check-equal? (post (hash-set core 'build-progress 0.02) (list ling)) quiet)
  (check-not-equal? (post core (list ling (unit 8 'zergling 84.5 30.0)))
                    (cons 81.5 28.6)))

(test-case "A lone first Zealot keeps the tile between a Gateway and a cliff"
  (define buildings (list (unit 30 'nexus 40.5 34.5) (unit 31 'gateway 31.5 32.5)))
  (define guard (unit 1 'zealot 30.5 30.5))
  (define (check-post enemies #:cliff? [cliff? #t])
    (define (walk x y) (if (and cliff? (= x 30) (= y 29)) 0 1))
    (occupied-wall-guard
     (build-frame-perception 2500 (list guard (unit 2 'probe 40.0 32.0)) buildings enemies '()
                             #:race 'Protoss #:map-grids (hash 'pathing-ref walk))))
  (check-equal? (check-post '()) (cons 1 (cons 30.5 30.5)))
  (check-equal? (check-post (list (unit 5 'zergling 29.5 30.5))) (check-post '()))
  (check-false (check-post '() #:cliff? #f))
  (check-false (check-post (list (unit 5 'zergling 35.5 30.5))))
  (check-false (check-post (list (unit 5 'roach 27.5 30.5)))))

(test-case "Reach an opening from a nearby spawn only with a second wall building"
  (define (post other)
    (occupied-wall-guard
     (build-frame-perception 2500 (list (unit 1 'zealot 33.5 30.5) (unit 2 'probe 40.0 32.0))
                             (append other (list (unit 30 'nexus 40.5 34.5) (unit 31 'gateway 31.5 32.5)))
                             '() '() #:race 'Protoss
                             #:map-grids (hash 'pathing-ref (lambda (x y) (if (and (= x 30) (= y 29)) 0 1))))))
  (check-false (post '()))
  (check-equal? (post (list (unit 32 'gateway 28.5 32.5))) (cons 1 (cons 30.5 30.5))))

(test-case "Finish the move onto the door before holding"
  (define (orders x target)
    (define u (hash-set* (unit 1 'zealot x 58.5)
                         'order-ability-id 16 'order-target-x target 'order-target-y 58.5))
    (define out (step (make-tactics-engine-state) 7112 (list u) buildings '() #t plan))
    (map tactical-command-batch-kind (commands-for 1 out)))
  (check-equal? (orders 118.94 118.5) '())
  (check-equal? (orders 118.55 118.5) '(batch-hold))
  (check-equal? (orders 118.94 120.0) '(batch-hold)))

(test-case "Maintain the occupied cliff gap when support arrives, then release for transit"
  (define engine (make-tactics-engine-state))
  (define buildings
    (list (unit 30 'nexus 10.5 11.5) (unit 31 'nexus 40.5 34.5)
          (unit 33 'warp-gate 31.5 32.5) (unit 34 'warp-gate 28.5 34.5)))
  (define pack (list (unit 42 'zergling 27.5 30.5) (unit 43 'zergling 28.5 30.5)))
  (define (run frame x enemies [support-x 34.0])
    (define fp
      (build-frame-perception frame
                              (list (unit 10 'probe 41.0 36.0) (unit 1 'zealot x 30.5)
                                    (unit 2 'stalker support-x 30.5))
                              buildings enemies '() #:race 'Protoss
                              #:map-grids (hash 'pathing-ref (lambda (x y) (if (and (= x 30) (= y 29)) 0 1)))))
    (define budget
      (make-default-fairplay-tactical-budget
       #:frame frame #:cam-x 30.5 #:cam-y 30.5 #:camera-fixated? #t
       #:focused-squad-id 'home-defense #:max-onscreen-batches 4 #:max-offscreen-batches 1))
    (map tactical-command-batch-kind
         (commands-for 1 (tactics-step-result-command-batches
                          (step-tactics-engine! engine fp #f #f budget #f)))))
  (check-equal? (run 4028 30.5 pack) '(batch-hold))
  (check-equal? (guard engine) 1)
  (check-equal? (run 4040 29.5 pack) '(batch-move))
  (run 4052 30.5 '())
  (check-false (guard engine))
  (run 4064 33.5 pack)
  (check-false (guard engine))
  (run 4076 30.5 (cons (unit 44 'roach 25.5 31.5) pack))
  (check-false (guard engine))
  (run 4088 30.5 (cons (unit 44 'zergling 35.5 31.5) pack))
  (check-false (guard engine))
  (run 4100 29.5 pack 31.3)
  (check-false (guard engine))
  (run 4112 29.5 pack 32.0)
  (check-equal? (guard engine) 1)
  ;; A supporting Stalker obstructs a move to the center. The Zealot is
  ;; already in the gap and can hold where it stands without displacing it.
  (check-equal? (run 4124 30.2 pack 31.4) '(batch-hold))
  (check-equal? (guard engine) 1)
  (run 4136 29.9 pack 31.4)
  (check-false (guard engine)))

(for ([sign '(1.0 -1.0)])
  (test-case (format "A wave at the inside Pylon has passed the door, direction ~a" sign)
    (define (at tag sym x y)
      (unit tag sym (+ 50.0 (* sign x)) (+ 50.0 (* sign y))))
    (define guard (at 1 'adept 0.48 -0.76))
    (define line (list guard (at 2 'probe 3.0 -7.0)))
    (define wall (list (at 3 'gateway 1.5 1.5) (at 4 'cybernetics-core -1.5 -1.5)
                       (at 5 'nexus 3.5 -2.5)))
    (define pylon (at 6 'pylon 4.0 1.0))
    (define wave (list (at 10 'zergling 3.5 2.3) (at 11 'zergling 4.5 2.3)))
    (define (post power enemies)
      (occupied-wall-guard
       (build-frame-perception 212 line (cons power wall) enemies '() #:race 'Protoss)))
    (define hit (hash-set pylon 'hp 80.0))
    (check-not-false (post pylon wave))
    (check-false (post hit wave))
    (check-not-false (post hit (cons (at 12 'zergling 0.5 0.3) wave)))
    (check-not-false (post hit (map (lambda (u) (hash-set u 'display-type 2)) wave)))))
