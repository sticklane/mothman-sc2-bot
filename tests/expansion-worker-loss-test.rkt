#lang racket/base
(require rackunit racket/set
         "../lib/bot-runtime.rkt"
         "../lib/fairplay/fairplay-types.rkt"
         "../lib/sc2-placement.rkt")

(define (unit id type x y [hp 45] [progress 1.0])
  (hasheq 'id id 'type type 'x x 'y y 'hp hp 'max-hp hp 'build-progress progress))

;; Natural and builder loss tiles from the replay. Simulate fog, a funded
;; expansion and a free third. Inspect the first walk after losing the site.
(define (retry dead [progress 0.15])
  (define rt (make-live-bot-runtime #:race 'Terran))
  (define miners
    (for/list ([i (in-range 22)]) (unit (+ 10 i) 'scv 142.0 (+ 30.0 (* i 0.3)))))
  (define home (list (unit 100 'command-center 142.5 33.5 1500)
                     (unit 101 'barracks 136.5 35.5 1000)
                     (unit 102 'supply-depot 137.0 30.0 400)))
  (for*/first ([f (in-range 5240 5296 4)]
               #:do [(define lost? (>= f 5256))
                     (define step
                       (step-live-bot-runtime!
                        rt (hash 'frame f 'race 'Terran 'enemy-race 'Zerg
                                 'base-x 142.5 'base-y 33.5 'enemy-x 36.5 'enemy-y 140.5
                                 'natural-x 144.5 'natural-y 58.5 'third-x 110.5 'third-y 41.5
                                 'map-width 184 'map-height 184
                                 'minerals (if lost? 1100 20) 'gas 0 'supply-used 22 'supply-cap 31
                                 'ally-buildings
                                 (if lost? home (cons (unit 103 'command-center 144.5 58.5 250 progress) home))
                                 'ally-units
                                 (if lost? miners (list* (unit 1 'scv 144.0 56.0 10)
                                                         (unit 2 'scv 142.0 55.0 10) miners))
                                 'dead-unit-tags (if (= f 5256) (cons 103 dead) '())
                                 'enemy-buildings '() 'enemy-units '())))]
               #:when lost?
               [cmd (in-list (fairplay-step-result-wire-unit-commands
                              (hash-ref step 'fairplay-step-result)))]
               #:when (= 16 (fairplay-unit-cmd-ability-id cmd)))
    (list (fairplay-unit-cmd-target-x cmd) (fairplay-unit-cmd-target-y cmd))))

(test-case "reroute a funded builder only after two confirmed losses"
  (check-equal? (retry '(1 2)) '(111.0 42.0))
  (check-equal? (retry '(1 2) 1.0) '(144.0 60.0))
  (check-equal? (retry '(1 1)) '(144.0 60.0))
  (check-equal? (retry '()) '(144.0 60.0)))

(test-case "remember only our last observed workers with explicit death events"
  (define before
    (hasheqv 1 (unit 1 'probe 10 10) 2 (unit 2 'drone 11 10)
             3 (unit 3 'drone 12 10) 4 (unit 4 'mule 12 10)
             5 (unit 5 'scv 12 10) 6 (hash-set (unit 6 'scv 12 10) 'in-transit? #t)))
  (define losses
    (update-worker-death-sites '() before (hasheqv 3 (unit 3 'extractor 12 10))
                               (seteqv 1 2 3 4 6 7) 5105))
  (check-equal? (list->set losses) (set (vector 10 10 5105) (vector 11 10 5105)))
  (define (advance f)
    (update-worker-death-sites losses #hasheqv() #hasheqv() (seteqv 1 2) f))
  (check-equal? (advance 5110) losses)
  (check-equal? (advance 0) '())
  (check-equal? (advance (+ 5106 destroyed-site-lifetime)) '()))

(test-case "a held site can be reclaimed with cover, but never into siege fire"
  (define escort
    (for/list ([i (in-range 12)])
      (hash-set (unit (+ i 30) 'stalker 146.5 (+ 52.0 i)) 'supply 2.0)))
  (define (only-site army enemy #:bases [bases (list (unit 10 'nexus 142.5 33.5))]
                     #:lost [lost '(#(144 58 7944 nexus 0.2))])
    (define-values (x y)
      (select-uncamped-expansion-pad
       '() #t #:base-x 142.5 #:base-y 33.5 #:nat-x 144.5 #:nat-y 58.5
       #:third-x 110.5 #:third-y 41.5 #:enemy-x 36.5 #:enemy-y 140.5
       #:pad-available? (lambda (x y) (= x 144.5))
       #:frame 5897 #:townhalls bases #:posture 'attack
       #:worker-deaths '(#(144 56 5105) #(142 55 5236))
       #:recent-building-losses lost
       #:ally-combat-units army #:enemy-units enemy))
    (list x y))
  (check-equal? (only-site '() '()) '(#f #f))
  (for ([lost (in-list '(() (#(144 58 7944 pylon 0.2)) (#(144 58 7944 nexus 1.0))
                          (#(110 41 7944 nexus 0.2)) (#(144 58 5897 nexus 0.2))))])
    (check-equal? (only-site '() '() #:lost lost) '(144.5 58.5)))
  (check-equal? (only-site '() '() #:bases '()) '(144.5 58.5))
  (check-equal? (only-site escort '()) '(144.5 58.5))
  (check-equal? (only-site escort (list (unit 70 'siege-tank-sieged 156.5 58.5))) '(#f #f)))
