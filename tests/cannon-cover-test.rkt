#lang racket/base
(require rackunit racket/list
         "../lib/perception/frame-perception.rkt"
         "../lib/tactics/tactics-types.rkt"
         "../lib/tactics/tactics-engine.rkt")

(define (unit id sym x y [hp 100.0])
  (hasheq 'id id 'tag id 'type sym 'unit-type sym 'x x 'y y 'z 12.0
          'hp hp 'max-hp hp 'shield 0.0 'energy 0.0 'weapon-cooldown 0.0 'build-progress 1.0))

;; Based on a one-base defense. Two Zealots fought beyond Cannon range
;; with a Sentry and an Adept behind them. The Adept's position is estimated.
(define hall (unit 30 'nexus 124.5 159.5 1000.0))
(define tower (unit 32 'photon-cannon 122.0 154.0))
(define forward (unit 33 'photon-cannon 120.0 148.0))
(define base (list hall tower forward (unit 34 'gateway 116.5 151.5)))
(define pack (list (unit 100 'zergling 106.0 147.0 35.0)
                   (unit 101 'zergling 105.0 149.0 35.0)
                   (unit 102 'zergling 107.0 148.0 35.0)))
(define army (list (unit 1 'zealot 109.0 151.0) (unit 2 'zealot 109.0 152.0)
                   (unit 3 'sentry 114.0 152.0) (unit 4 'adept 114.0 150.0)))
(define (run units bs enemies focus? #:eng [eng (make-tactics-engine-state)]
             #:frame [frame 8160] #:budget [n 4] #:camera-x [cx 112.0])
  (define fp (build-frame-perception frame units bs enemies '() #:race 'Protoss))
  (define budget
    (make-default-fairplay-tactical-budget
     #:frame frame #:cam-x (if focus? cx 1.0) #:cam-y 151.0 #:camera-fixated? focus?
     #:focused-squad-id 'home-defense #:max-onscreen-batches n #:max-offscreen-batches 1))
  (tactics-step-result-command-batches (step-tactics-engine! eng fp #f #f budget #f)))

(define (command orders id)
  (findf (lambda (b) (memv id (tactical-command-batch-unit-tags b))) orders))
(define (back-to-cover orders id)
  (define b (command orders id))
  (check-not-false b)
  (check-eq? (tactical-command-batch-kind b) 'batch-move)
  (check-true (< (magnitude (make-rectangular (- (tactical-command-batch-target-x b) 122.0)
                                              (- (tactical-command-batch-target-y b) 154.0))) 7.0)))

(for ([focus? '(#t #f)])
  (test-case (format "Do not turn a regroup into a pursuit when escorts join, focused ~a" focus?)
    (for ([n '(2 3 4)])
      (define orders (run (take army n) base pack focus?))
      (for ([id (in-range 1 (add1 n))] #:unless (and focus? (= id 4))) ; Adept may cast
        (back-to-cover orders id))))
  (test-case (format "Fight at the threatened Cannon instead of following the other wave, focused ~a" focus?)
    (define eng (make-tactics-engine-state))
    (define (respond f enemies [bs base])
      (run (take army 3) bs enemies focus? #:eng eng #:frame f))
    (define (engage orders)
      (define b (command orders 1))
      (check-eq? (tactical-command-batch-kind b) (if focus? 'batch-attack-unit 'batch-attack-pos))
      b)
    (back-to-cover (respond 8160 pack) 1)
    ;; Inside the second Cannon's range, outside the first and clear of the Gateway.
    (define split (cons (unit 120 'zergling 114.0 145.0) pack))
    (define b (engage (respond 8220 split)))
    (if focus?
        (check-equal? (tactical-command-batch-target-tag b) 120)
        (check-true (> (tactical-command-batch-target-x b) 111.0)))
    (back-to-cover (respond 8280 split (cons (hash-set forward 'powered? #f) (remq forward base))) 1)
    (engage (respond 8340 pack (list hall (last base))))
    (engage (respond 8400 (cons (unit 121 'roach 106.0 149.0) pack)))
    (engage (respond 8460 pack (cons (unit 40 'nexus 90.5 145.5) base)))
    (back-to-cover (respond 8520 pack) 1)))

(test-case "Use the minimap to recall the Zealots when only the Sentry is visible"
  (define orders (run (take army 3) base pack #t #:camera-x 123.0))
  (for ([id '(1 2 3)]) (back-to-cover orders id))
  (for ([b orders])
    (check-false (tactical-command-batch-requires-viewport? b))))

(test-case "Ranged escorts fire in place without dragging the Zealots forward"
  (for ([sym '(sentry stalker immortal)])
    (define escort (unit 3 sym 110.0 150.0))
    (define (respond u [budget 4])
      (run (list (first army) (second army) u) base pack #t #:budget budget))
    (define orders (respond escort))
    (back-to-cover orders 1)
    (check-eq? (tactical-command-batch-kind (command orders 3)) 'batch-hold)
    (for ([bs (list (respond (hash-set escort 'weapon-cooldown 16.0))
                    (respond (hash-set escort 'x 115.0)) (respond escort 1))])
      (back-to-cover bs 1)
      (back-to-cover bs 3))))
