#lang racket/base
(require rackunit rackunit/text-ui racket/list
         "../lib/bot-runtime.rkt"
         "../lib/fairplay/fairplay-types.rkt"
         "../lib/perception/frame-perception.rkt"
         "../lib/sc2-placement.rkt")

;; A second Barracks is under construction when Marauders reach the ramp.
;; Inspect the actual commands for the completed Barracks across camera steps.
(define (u id type x y [progress 1.0])
  (hash 'id id 'type type 'x x 'y y 'build-progress progress 'hp 100 'max-hp 100))

(define (barracks-commands blocked? #:established? [ready? #f] #:siege? [siege? #f]
                           #:other-ready? [other? #f] #:tag [tag 2])
  (define start (if ready? 4600 3944))
  (define rt (make-live-bot-runtime #:race 'Terran))
  (define grids
    (hash 'width 168 'height 168 'pathing-ref (lambda (x y) 1)
          'placement-ref (lambda (x y) (if (and blocked? (= x 55) (= y 40)) 0 1))))
  (define bldgs
    (list (u 1 'orbital-command 37.5 34.5) (u 2 'barracks 53.5 40.5)
          (u 3 'supply-depot 53.0 38.0) (u 4 'bunker 50.5 41.5)
          (u 5 'refinery 30.5 37.5) (u 6 'refinery 41.5 27.5)
          (u 7 'factory 53.5 46.5 (if ready? 1.0 0.5)) (u 8 'barracks 42.5 42.5 (if other? 1.0 0.2))
          (u 9 'command-center 65.5 30.5 (if ready? 1.0 0.4)) (u 10 'supply-depot 44.0 53.0)))
  (define (commands-at f)
    (define obs
      (hash 'frame f 'race 'Terran 'enemy-race 'Terran 'enable-opponent-world-model #t
            'map-grids grids 'base-x 37.5 'base-y 34.5 'natural-x 65.5 'natural-y 30.5
            'enemy-x 37.5 'enemy-y 144.5 'minerals 75 'gas 200 'supply-used 22 'supply-cap 31
            'ally-buildings bldgs
            'ally-units (for/list ([i (in-range 22)]) (u (+ 100 i) 'scv 35.5 33.5))
            'enemy-units (if siege?
                             (list (u 503 'siege-tank-sieged 70.5 40.0))
                             (list (u 501 'marauder 55.0 32.0) (u 502 'marauder 57.0 32.0)))))
    (define res (step-live-bot-runtime! rt obs))
    (fairplay-step-result-wire-unit-commands (hash-ref res 'fairplay-step-result)))
  (for*/list ([f (in-range start (+ start 32) 4)]
              [cmd (in-list (commands-at f))]
              #:when (member tag (fairplay-unit-cmd-unit-tags cmd)))
    (fairplay-unit-cmd-ability-id cmd)))

(define suite
  (test-suite
   "Terran add-on availability"
   (test-case "A blocked Barracks trains a Marine during a breach"
     (define ids (barracks-commands #t))
     (check-not-false (member 560 ids))
     (check-false (member 421 ids))
     (check-false (member 3679 ids)))
   (test-case "The opening needs a Marine even with a clear pad and no defenders"
     (check-not-false (member 560 (barracks-commands #f))))
   (test-case "After the natural and Factory finish, only a clear pad allows the Tech Lab"
     (define clear (barracks-commands #f #:established? #t))
     (define blocked (barracks-commands #t #:established? #t))
     (check-not-false (member 421 clear))
     (check-not-false (member 560 blocked))
     (check-false (member 421 blocked))
     (check-false (member 3679 blocked)))
   (test-case "A tank covers the add-on pad but cannot reach the Barracks"
     (define issued (barracks-commands #f #:established? #t #:siege? #t))
     (check-false (member 421 issued))
     (check-false (member 422 issued))
     (check-false (member 3679 issued))
     (check-not-false (member 560 issued)))
   (test-case "The safe Barracks can take the add-on order"
     (define issued (barracks-commands #f #:established? #t #:siege? #t #:other-ready? #t #:tag 8))
     (check-not-false (member 421 issued)))
   (test-case "Pad safety applies without terrain grids and follows the site through fog"
     (define exposed (u 2 'factory 58.5 77.5))
     (define safe (u 7 'factory 50.5 70.5))
     (define (check-pad f enemies losses want?)
       (define fp (build-frame-perception f '() (list exposed safe) enemies '() #:race 'Terran))
       (define-values (open? clear? lift-blocked?)
         (make-terran-addon-checks (hash) #f #f #f (lambda (_) #f) (lambda () #f)
                                   #:perception fp #:recent-building-losses losses))
       (check-false (lift-blocked? 'factory #f))
       (check-equal? (open? exposed 'factory) want?)
       (check-equal? (clear? exposed) want?)
       (check-equal? (clear? 58.5 77.5) want?)
       (check-true (open? safe 'factory))
       (check-true (clear? safe)))
     (define (lost type) (list (vector 61.0 77.0 (+ 18000 destroyed-site-lifetime) type 0.02)))
     (define tank (u 321 'siege-tank-sieged 75.5 77.0))
     (check-pad 18000 (list tank) '() #f)
     (check-pad 18000 (list (hash-set tank 'x 76.0)) '() #t)
     (check-pad 18000 (list (u 321 'phoenix 63.0 77.0)) '() #t)
     (check-pad 18080 '() (lost 'factory-reactor) #f)
     (check-pad 18080 '() (lost 'factory-techlab) #f)
     (check-pad 18080 '() (lost 'supply-depot) #t)
     (check-pad 18100 '() (lost 'factory-techlab) #t)
     (check-pad 18100 (list tank) (lost 'factory-techlab) #f))
   (test-case "Pending lifts change eligibility without rebuilding the frame index"
     (define pending '())
     (define-values (add! airborne? blocked?) (make-terran-lift-checks (lambda () pending)))
     (add! 1 (hash) 'barracks #t)
     (add! 2 (hash) 'barracks #f)
     (add! 3 (hash 'in-transit? #t) 'factory #t)
     (check-true (blocked?))
     (check-true (airborne? 'factory))
     (add! 4 (hash) 'barracks #t)
     (check-false (blocked?))
     (check-false (airborne? 'barracks))
     (set! pending '(4))
     (check-true (airborne? 'barracks))
     (check-true (blocked?))
     (set! pending '())
     (check-false (blocked?)))
   (test-case "Only relocatable parents may plan around a blocked pad"
     (define b (u 2 'barracks 53.5 40.5))
     (define grids (hash 'pathing-ref (lambda (x y) 1) 'placement-ref (lambda (x y) 0)))
     (define airborne #f)
     (define-values (open? clear? blocked?)
       (make-terran-addon-checks (hash 'map-grids grids) grids #f #f
                                 (lambda (family) (eq? airborne family)) (lambda () #t)))
     (check-false (clear? b))
     (check-false (open? b 'barracks))
     (check-true (open? (u 3 'factory 40.5 47.5) 'factory))
     (set! airborne 'factory)
     (check-true (blocked? 'factory #f))
     (check-false (blocked? 'starport #f)))))

(unless (zero? (run-tests suite)) (error 'terran-addon "failed"))
