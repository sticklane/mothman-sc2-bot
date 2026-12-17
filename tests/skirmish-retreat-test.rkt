#lang racket/base

(require rackunit
         "../lib/bot-runtime.rkt"
         "../lib/fairplay/fairplay-types.rkt"
         "../lib/fairplay/human-attention-controller.rkt"
         racket/list)

;; A mirrored skirmish closes after the group has already withdrawn.
;; Simulate observed positions and cooldowns independently of our orders.
(define (pursuit dist #:size [n 5] #:cd [cd 0.0] #:pursuer [pursuer 'reaper])
  (define start 20)
  (define rt (make-live-bot-runtime #:race 'Terran))
  (define (entity tag sym x y hp)
    (hash 'id tag 'tag tag 'type sym 'x x 'y y 'hp hp 'max-hp hp 'build-progress 1.0))
  (define (team enemy? size)
    (for/list ([i (in-range size)])
      (define front? (< i 3))
      (define x (+ 76.5 (if enemy? dist 0.0) (* (if enemy? 1.0 -1.0) (if front? 0.0 0.9))))
      (hash-set* (entity (+ (if enemy? 400 100) i) (if front? (if enemy? pursuer 'reaper) 'hellion)
                         x (+ 88.0 (if front? (- i 1) (- i 3.5))) (if front? 60 90))
                 'weapon-cooldown-frames (if enemy? 0.0 cd))))
  (define obs (hash 'race 'Terran 'enemy-race 'Terran
                    'base-x 142.5 'base-y 33.5 'enemy-x 33.5 'enemy-y 138.5
                    'minerals 0 'gas 0 'supply-used 7 'supply-cap 24
                    'ally-buildings (list (entity 50 'command-center 142.5 33.5 1500))
                    'ally-units (team #f n) 'enemy-units (team #t 5)))
  (for*/list ([f (in-range start 52 4)]
              [cmd (in-list
                    (let ()
                      (reset-human-attention-controller!
                       (rt-attention-controller rt) #:initial-cam-x 80.0 #:initial-cam-y 88.0)
                      (define enemies
                        (for/list ([u (in-list (team #t 5))])
                          (if (< f 36) (hash-update u 'x (lambda (x) (+ x (- 7.0 dist)))) u)))
                      (define result (step-live-bot-runtime!
                                      rt (hash-set* obs 'frame f 'enemy-units enemies)))
                      (fairplay-step-result-wire-unit-commands
                       (hash-ref result 'fairplay-step-result))))])
    (list f (fairplay-unit-cmd-ability-id cmd)
          (sort (fairplay-unit-cmd-unit-tags cmd) <) (fairplay-unit-cmd-target-unit-tag cmd))))

(define (attacks rows) (filter (lambda (row) (= (cadr row) 23)) rows))

(test-case "Front rank fires at the pursuer in reach while the rear rank escapes"
  (define orders (pursuit 5.5))
  (define fire (attacks orders))
  (check-equal? (length fire) 1)
  (check-equal? (cddar fire) '((100 101 102) 401))
  (define shot (caar fire))
  (check-true (>= shot 36))
  (check-not-false (member (list shot 16 '(103 104) 0) orders))
  (check-not-false (member (list (+ shot 4) 16 '(100 101 102 103 104) 0) orders)))

(test-case "A smaller team can return fire together"
  (check-equal? (map caddr (attacks (pursuit 5.5 #:size 3))) '((100 101 102))))

(test-case "No chase or turn with cooling weapons"
  (check-equal? (attacks (pursuit 6.1)) '())
  (check-equal? (attacks (pursuit 5.5 #:cd 12.0)) '())
  (check-equal? (attacks (pursuit 5.5 #:cd 2.0)) '())
  (check-equal? (attacks (pursuit 5.5 #:pursuer 'marauder)) '()))
