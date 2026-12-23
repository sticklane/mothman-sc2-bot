#lang racket/base

(require rackunit racket/list
         "../lib/bot-runtime.rkt"
         "../lib/fairplay/fairplay-types.rkt"
         "../lib/fairplay/human-attention-controller.rkt"
         "../lib/tactics/opening-scout.rkt"
         "../lib/perception/frame-perception.rkt")

(define mps-8
  (for/list ([i (in-range 8)])
    (hash 'id (+ 42901 i) 'type 'mineral-field 'x (+ 26.5 (* 1.0 i)) 'y 29.5 'mineral-contents 1500)))
(define home-nex
  (hash 'id 42001 'type 'nexus 'x 32.5 'y 32.5 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0))
(define home-pyl
  (hash 'id 42002 'type 'pylon 'x 36.0 'y 35.0 'hp 200 'max-hp 200 'shield 200 'max-shield 200 'build-progress 1.0))
(define home-probes-15
  (for/list ([i (in-range 15)])
    (hash 'id (+ 42102 i) 'type 'probe 'x (+ 29.0 (* 0.25 i)) 'y 30.5
          'hp 20 'max-hp 20 'shield 20 'max-shield 20 'order-ability-id 298 'order-target-id 42901)))
(define (worker sh)
  (hash 'id 42101 'type 'probe 'x 132.0 'y 135.0
        'hp 20 'max-hp 20 'shield sh 'max-shield 20 'order-ability-id 0))
(define scvs
  (for/list ([x '(132.7 133.6 134.5)] [i (in-naturals 1)])
    (hash 'id i 'type 'scv 'x x 'y 135.0 'hp 45 'max-hp 45)))
(define (scene w foes)
  (build-frame-perception 1100 (list w) (list home-nex home-pyl) foes null #:race 'Protoss))

(test-case "A damaged scout leaves a blocked approach while moving scouts keep exploring"
  (define (leave w foes) (scout-return? (scene w foes) w 1100 'macro-expand 1 #t))
  (check-false (leave (worker 20) (take scvs 1)))
  (check-false (leave (worker 15) null))
  (check-false (leave (worker 15) (list (hash-set (car scvs) 'display-type 2))))
  (check-true (leave (worker 15) (take scvs 1)))
  (check-true (leave (hash-set* (worker 15) 'hp 35 'max-hp 40 'hull-hp 20) (take scvs 1)))
  (check-false (leave (worker 20) scvs))
  (check-false (leave (hash-set (worker 15) 'order-ability-id 16) scvs))
  (check-true (leave (hash-set (worker 15) 'order-ability-id 23) scvs)))

(test-case "Two approaching workers turn a scout back before a hit"
  (define w (worker 20))
  (define (pair-at x)
    (list (hash-set* (car scvs) 'x x 'y 134.5) (hash-set* (cadr scvs) 'x x 'y 135.5)))
  (define (turn? old now [frame 1104] [scout w])
    (define fp (build-frame-perception frame (list scout) null now null #:previous (scene scout old)))
    (scout-return? fp scout frame 'macro-expand 1 #t))
  (define before (pair-at 137.7))
  (define after (pair-at 137.0))
  ;; A carrier and an empty worker heading to the same resource can
  ;; both close on a scout that is crossing their path.
  (define (crossing? scout previous current cargo)
    (define (loaded pair) (cons (hash-set (car pair) cargo #t) (cdr pair)))
    (turn? (loaded previous) (loaded current) 1104 scout))
  (define moving (hash-set w 'order-ability-id 16))
  (for ([cargo '(carrying-minerals? carrying-vespene?)])
    (check-false (crossing? moving before after cargo))
    (check-true (crossing? (hash-set moving 'shield 15) before after cargo))
    (check-true (crossing? w before after cargo))
    (check-true (crossing? moving (pair-at 134.4) (pair-at 133.7) cargo)))
  ;; The miner cannot mask two other approaching workers.
  (define (three-at x)
    (cons (hash-set* (third scvs) 'x x 'carrying-minerals? #t) (pair-at x)))
  (check-true (turn? (three-at 137.7) (three-at 137.0) 1104 moving))
  (check-true (turn? before after 1104 moving))
  (check-true (turn? before after))
  (check-false (turn? after before))
  (check-false (turn? before before))
  (check-false (turn? (pair-at 137.25) after)) ; slowing down in a mineral line
  (check-false (turn? (pair-at 141.0) after)) ; discontinuous position
  (check-false (turn? (pair-at 137.7)
                      (list (car after) (hash-set (cadr after) 'y 136.0))))
  (check-false (turn? before after 1200))
  (check-false (turn? (take before 1) after))
  (check-false (turn? (map (lambda (e) (hash-set e 'display-type 2)) before) after)))

(test-case "A close pursuit interrupts the orbit through the live controller"
  (define rt (make-live-bot-runtime #:race 'Protoss))
  (define (step frame w enemies)
    (define res
      (step-live-bot-runtime!
       rt (hash 'frame frame 'race 'Protoss 'enemy-race 'Terran
                'minerals 60 'gas 0 'supply-used 16 'supply-cap 23
                'base-x 32.5 'base-y 32.5 'natural-x 60.5 'natural-y 48.5
                'enemy-x 140.5 'enemy-y 140.5 'enemy-natural-x 112.5 'enemy-natural-y 124.5
                'ally-buildings (list home-nex home-pyl)
                'ally-units (cons w home-probes-15) 'enemy-units enemies
                'mineral-patches mps-8)))
    (for/list ([c (in-list (fairplay-step-result-wire-unit-commands (hash-ref res 'fairplay-step-result)))]
               #:when (member 42101 (fairplay-unit-cmd-unit-tags c)))
      (list (fairplay-unit-cmd-ability-id c) (fairplay-unit-cmd-target-x c) (fairplay-unit-cmd-target-y c))))
  (step 672 (hash-set* (worker 20) 'x 37.5 'y 35.5) null)
  (step 1000 (hash-set* (worker 20) 'x 116.0 'y 127.0) null)
  (check-equal? (hash-ref (rt-scout-state rt) 'v2-scout-phase) 'orbit-enemy-main)
  (define cmds (step 1100 (worker 15) scvs))
  (check-equal? (hash-ref (rt-scout-state rt) 'v2-scout-phase) 'returning-home)
  (check-equal? (map car cmds) '(16))
  (check-= (cadar cmds) 32.5 1.5)
  (check-= (caddar cmds) 32.5 1.5)
  (step 1300 (hash-set* (worker 20) 'x 39.0 'y 35.0) null)
  (check-false (hash-ref (rt-scout-state rt) 'v2-scout-worker-id #f))
  (check-true (hash-ref (rt-scout-state rt) 'v2-scout-dispatched?)))

(test-case "A closed wall exhausts the ring without surveying the main"
  (define st (make-hasheq))
  (start-scout-orbit! st 0 0 1000)
  (define (advance frame) (advance-scout-orbit! st frame 0 0 (cons 10 10)))
  (advance 1063)
  (check-equal? (hash-ref st 'v2-scout-orbit-steps) 0)
  (for ([frame '(1064 1128 1192)])
    (advance frame)
    (check-false (scout-orbit-blocked? st #f)))
  (advance 1256)
  (check-true (scout-orbit-blocked? st #f))
  (check-equal? (scout-coverage st) 0)
  (check-false (scout-surveyed? (scout-coverage st))))

(test-case "A skipped leg leaves the fourth quadrant available for a real third visit"
  (define st (make-hasheq))
  (start-scout-orbit! st 0 0 1000)
  (advance-scout-orbit! st 1004 0 0 (cons 0 0))
  (advance-scout-orbit! st 1068 0 0 (cons 10 0))
  (advance-scout-orbit! st 1120 10 10 (cons 10 10))
  (check-equal? (scout-coverage st) 2)
  (check-false (scout-orbit-blocked? st #t))
  (check-false (scout-surveyed? (scout-coverage st)))
  (advance-scout-orbit! st 1180 0 10 (cons 0 10))
  (check-true (scout-surveyed? (scout-coverage st)))
  (start-scout-orbit! st 0 0 1200)
  (check-equal? (scout-coverage st) 0))

(test-case "Two quadrants rerouted around terrain cannot count the same view twice"
  (define st (make-hasheq))
  (start-scout-orbit! st 0 0 1000)
  (advance-scout-orbit! st 1004 -3 0 (cons 0 0))
  (advance-scout-orbit! st 1028 3 0 (cons 0 0))
  (advance-scout-orbit! st 1052 -2 0 (cons -1 1))
  (check-equal? (scout-coverage st) 1)
  (check-true (scout-orbit-blocked? st #t))
  (check-false (scout-surveyed? (scout-coverage st))))
