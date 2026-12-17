#lang racket/base

(require rackunit
         "../lib/bot-runtime.rkt"
         "../lib/fairplay/fairplay-types.rkt"
         "../lib/sc2-placement.rkt")

;; Model a lost natural with one surviving patch and a fresh third.
;; The wire provides coordinates and can report zero contents through fog.
(define natural '(144.5 . 58.5))
(define third '(110.5 . 41.5))
(define (line xy count amount)
  (for/list ([i (in-range count)])
    (hasheq 'id (+ (* 100 (floor (car xy))) i)
            'x (+ (car xy) (- (* i 2) 7)) 'y (+ (cdr xy) 6)
            'mineral-contents amount)))
(define elsewhere (append (line '(142.5 . 33.5) 8 550)
                          (line '(36.5 . 140.5) 8 0)
                          (line '(68.5 . 125.5) 8 0)))
(define short (line natural 1 510))
(define full (line third 8 0))
(define (visibility x y) (if (and (> x 120) (> y 50)) 2 1))

(define (select patches #:prefer? [prefer? #t] #:blocked? [blocked? #f])
  (define-values (x y)
    (select-uncamped-expansion-pad
     (list natural third) prefer?
     #:base-x 142.5 #:base-y 33.5 #:nat-x 144.5 #:nat-y 58.5
     #:third-x 110.5 #:third-y 41.5 #:enemy-x 36.5 #:enemy-y 140.5
     #:frame 17000 #:live-obs? #t #:visibility-ref visibility
     #:map-minerals patches
     #:enemy-units (if blocked? (list (hasheq 'type 'stalker 'x 111.0 'y 42.5)) '())))
  (cons x y))

(test-case "Lost mineral capacity changes both the natural and normal site choice"
  (for ([prefer? '(#t #f)])
    (check-equal? (select (append elsewhere short full) #:prefer? prefer?) third)
    (check-equal? (select (append elsewhere (line natural 4 600) full) #:prefer? prefer?) third)
    (check-equal? (select (append elsewhere (line natural 5 600) full) #:prefer? prefer?) natural)
    (check-equal? (select (append elsewhere (line natural 8 0) full) #:prefer? prefer?) third)
    (check-equal? (select (append elsewhere (line natural 8 600) full) #:prefer? prefer?) natural))
  (check-equal? (select (append elsewhere short short short short short full)) third)
  (check-equal? (select (append short full)) natural "A partial sample cannot establish depletion")
  (check-equal? (select (append elsewhere short full) #:blocked? #t) natural)
  (check-equal? (select (append elsewhere full) #:blocked? #t) '(#f . #f)))

(define (unit id type x y hp)
  (hasheq 'id id 'type type 'x x 'y y 'hp hp 'max-hp hp 'build-progress 1.0))

(define (builder-walk patches)
  (define rt (make-live-bot-runtime #:race 'Terran))
  (define miners
    (for/list ([i (in-range 22)]) (unit (+ 10 i) 'scv 142.0 (+ 30.0 (* i 0.3)) 45)))
  (define home (list (unit 100 'command-center 142.5 33.5 1500)
                     (unit 101 'barracks 136.5 35.5 1000)
                     (unit 102 'supply-depot 137.0 30.0 400)))
  (for*/first ([f (in-range 17000 17128 4)]
               #:do [(define step
                       (step-live-bot-runtime!
                        rt (hash 'frame f 'race 'Terran 'enemy-race 'Zerg 'engine-mode 'v2
                                 'base-x 142.5 'base-y 33.5 'enemy-x 36.5 'enemy-y 140.5
                                 'natural-x 144.5 'natural-y 58.5 'third-x 110.5 'third-y 41.5
                                 'map-width 184 'map-height 184 'minerals 1100 'gas 0
                                 'supply-used 22 'supply-cap 31 'ally-buildings home 'ally-units miners
                                 'expansion-pads (list natural third) 'mineral-patches patches
                                 'enemy-buildings '() 'enemy-units '())))]
               [cmd (in-list (fairplay-step-result-wire-unit-commands
                              (hash-ref step 'fairplay-step-result)))]
               #:when (= 16 (fairplay-unit-cmd-ability-id cmd)))
    (cons (fairplay-unit-cmd-target-x cmd) (fairplay-unit-cmd-target-y cmd))))

(test-case "The expansion builder walks to the selected mineral line"
  (check-equal? (builder-walk (append elsewhere short full)) '(111.0 . 42.0))
  (check-equal? (builder-walk (append elsewhere (line natural 8 850) full)) '(144.0 . 60.0)))
