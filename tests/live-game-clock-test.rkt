#lang racket/base
(require rackunit
         (only-in "../lib/sc2-protobuf-ws.rkt"
                  sc2-data sc2-unit-data-entry sc2-weapon-data
                  register-sc2-response-data! reset-sc2-live-response-data!
                  sc2-weapon-cooldown-loops->seconds)
         "../lib/sc2-game-constants.rkt"
         (only-in "../lib/macro/tech-dag.rkt" race-worker-speed)
         "../lib/perception/frame-perception.rkt"
         "../lib/tactics/worker-intercept.rkt")

;; ResponseData samples. The client gives movement in tiles per Normal
;; second and weapon periods in Normal seconds. Build times are in loops.
(define (entry id name speed frames weapons)
  (sc2-unit-data-entry id name #t 1 '() speed 0.0 weapons
                       50 0 1.0 0.0 0 frames '() 0 0 #f 10.0))
(define workers
  (for/list ([id '(45 84 104)] [name '("SCV" "Probe" "Drone")])
    (entry id name 2.8125 272 (list (sc2-weapon-data 1 5.0 '() 1 0.1 1.5)))))
(define units
  (append workers
          (list (entry 48 "Marine" 2.25 400 (list (sc2-weapon-data 3 6.0 '() 1 5.0 0.86083984375)))
                (entry 105 "Zergling" 2.953125 384 (list (sc2-weapon-data 1 5.0 '() 1 0.1 0.696044921875))))))
(define (install!)
  (register-sc2-response-data! (sc2-data '() units '() '() '())))
(define (speed sym) (hash-ref (sc2-unit-combat-stats sym) 'speed))

(test-case "Reloading game data converts rates and periods once, leaving loop counts alone"
  (define fallback (speed 'drone))
  (dynamic-wind
   reset-sc2-live-response-data!
   (lambda ()
     (for ([i (in-range 2)])
       (install!)
       (for ([sym '(scv probe drone)] [race '(Terran Protoss Zerg)])
         (check-= (race-worker-speed race) (speed sym) 1e-6)
         (check-= (speed sym) 3.9375 1e-6)
         (check-= (sc2-weapon-spec-period (sc2-ground-weapon sym)) (/ 24 22.4) 1e-6)
         (check-equal? (sc2-unit-build-frames sym) 272))
       (check-= (speed 'marine) 3.15 1e-6)
       (for ([w (list (sc2-ground-weapon 'marine) (sc2-air-weapon 'marine))])
         (check-= (sc2-weapon-spec-period w) 0.6149 0.0001)
         (check-equal? (sc2-weapon-spec-base w) 6.0))
       (check-= (sc2-weapon-spec-period (sc2-ground-weapon 'zergling)) 0.4972 0.0001)
       (check-equal? (sc2-unit-build-frames 'zergling) 384)
       (check-= (sc2-weapon-cooldown-loops->seconds 14) 0.625 1e-6)))
   reset-sc2-live-response-data!)
  (check-equal? (speed 'drone) fallback))

;; Replay 70a6cef7, loop 2752. Eight Zerglings, four Larvae and 952 HP.
;; The trailing miner is a fixture chosen to reproduce the logged damage budget.
(test-case "An empty natural waits for reinforcement unless damage during the crossing threatens it"
  (define (unit id type x y hp)
    (hash 'id id 'type type 'x x 'y y 'hp hp 'build-progress 1.0))
  (define attackers
    (for/list ([i (in-range 8)]) (unit (+ 100 i) 'zergling 146.5 (+ 72.0 (* i 0.75)) 35)))
  (define allies
    (cons (unit 8 'drone 181.646 75.0 40)
          (for/list ([i (in-range 4)]) (unit (+ 10 i) 'larva 176.0 74.0 25))))
  (define (plan hp)
    (define bases (list (unit 1 'hatchery 175.5 76.5 1500)
                        (unit 2 'hatchery 149.5 74.5 hp)
                        (unit 3 'spawning-pool 178.0 80.0 1000)))
    (define fp (build-frame-perception 2752 allies bases attackers '() #:race 'Zerg))
    (define-values (orders decision)
      (worker-defense-plan fp attackers '() (lambda (_) #t) (lambda (_x _y) #f)
                           #:patches '() #:engaged? #f))
    (check-equal? orders (if (crossing-wait? decision) '() attackers))
    decision)
  (dynamic-wind
   install!
   (lambda ()
     (define hold (plan 952))
     (check-equal? (crossing-reason hold) 'larva-available)
     (check-= (crossing-walk hold) 6.62 0.01)
     (check-= (crossing-budget hold) 693.0 1.0)
     (check-equal? (crossing-reason (plan 670)) 'health-margin))
   reset-sc2-live-response-data!))
