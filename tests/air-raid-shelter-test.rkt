#lang racket/base
(require rackunit
         "../lib/bot-runtime.rkt"
         "../lib/fairplay/fairplay-types.rkt")

;; A flying raider trails a group of workers. The spare base lies much
;; farther east than the detector. Compare actual group MOVE destinations.
(define (retreat race tower #:x [x 49.0] #:progress [progress 1.0]
                  #:arrive? [arrive? #f] #:power [powered? #t] #:crossfire? [crossfire? #f])
  (define-values (worker hall)
    (case race [(Zerg) (values 'drone 'hatchery)] [(Terran) (values 'scv 'command-center)]
          [else (values 'probe 'nexus)]))
  (define rt (make-live-bot-runtime #:race race))
  (define (point id type x y hp)
    (hash 'id id 'type type 'x x 'y y 'hp hp 'max-hp hp))
  (define workers
    (for/list ([i (in-range 12)])
      (hash-set* (point (+ 100 i) worker 39.0 (+ 37.25 (* 0.5 i)) 40)
                 'order-ability-id 3666 'order-target-tag 8000)))
  (define enemies
    (append (list (hash-set* (point 501 'banshee 34.0 40.0 140)
                             'flying? #t 'cloak 1))
            (if crossfire? (list (point 502 'marine 51.0 45.0 45)) '())))
  (define minerals
    (for/list ([i (in-range 8)])
      (hash-set (point (+ 8000 i) 'mineral-field 38.0 (+ 36.5 i) 1500)
                'mineral-contents 1500)))
  (define obs
    (hash 'frame 11000 'race race 'enemy-race 'Terran
          'base-x 44.0 'base-y 40.0 'enemy-x 140.0 'enemy-y 140.0
          'natural-x 90.0 'natural-y 40.0 'minerals 80 'gas 0 'supply-used 12 'supply-cap 40
          'expansion-pads '((44.0 . 40.0) (90.0 . 40.0)) 'mineral-patches minerals
          'ally-buildings (list (point 1 hall 44.0 40.0 1500)
                                (point 2 hall 90.0 40.0 1500)
                                (hash-set* (point 3 tower x 40.0 200)
                                           'build-progress progress 'powered? powered?))
          'ally-units workers 'enemy-units '()))
  (void (step-live-bot-runtime! rt obs))
  (define arrived
    (for/list ([w (in-list workers)])
      (hash-set* w 'x 51.0 'order-ability-id 0)))
  (define targets
    (for*/list ([f (in-range 11020 11100 4)]
                [cmd (in-list
                      (fairplay-step-result-wire-unit-commands
                       (hash-ref (step-live-bot-runtime!
                                  rt (hash-set* obs 'frame f 'enemy-units enemies
                                                 'ally-units (if (and arrive? (>= f 11052))
                                                                 arrived workers)))
                                 'fairplay-step-result)))]
                #:when (and (= (fairplay-unit-cmd-ability-id cmd) 16)
                            (pair? (cdr (fairplay-unit-cmd-unit-tags cmd)))
                            (andmap (lambda (id) (<= 100 id 111)) (fairplay-unit-cmd-unit-tags cmd))))
      (cons (fairplay-unit-cmd-target-x cmd) (fairplay-unit-cmd-target-y cmd))))
  (check-not-equal? targets '())
  targets)

(for ([race '(Zerg Terran Protoss)] [tower '(spore-crawler missile-turret photon-cannon)])
  (test-case (format "~a workers take cover behind a nearby detector" race)
    (for ([p (in-list (retreat race tower))])
      (check-true (< 49.0 (car p) 52.0))
      (check-= (cdr p) 40.0 1.0)))
  (test-case (format "~a workers skip unfinished or contested cover" race)
    (for ([p (in-list (append (retreat race tower #:progress 0.9)
                              (retreat race tower #:x 32.0)))])
      (check-= (car p) 90.0 1.0))
    (for ([p (in-list (retreat race tower #:crossfire? #t))])
      (check-true (> (abs (- (car p) 51.0)) 5.0)))))

(test-case "Arriving under cover does not send the group on to the exposed expansion"
  (for ([p (in-list (retreat 'Terran 'missile-turret #:arrive? #t))])
    (check-= (car p) 51.0 1.0)))

(test-case "An unpowered Cannon cannot protect fleeing Probes"
  (for ([p (in-list (retreat 'Protoss 'photon-cannon #:power #f))])
    (check-= (car p) 90.0 1.0)))
