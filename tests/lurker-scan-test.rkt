#lang racket/base

(require rackunit racket/list
         "../lib/bot-runtime.rkt"
         "../lib/fairplay/fairplay-types.rkt")

(define (effect x y [id 12] [alliance 4])
  (hash 'type (case id [(12) 'lurker-spines] [(6) 'scanner-sweep] [else 'corrosive-bile])
        'effect-id id 'x x 'y y 'alliance alliance 'friendly? (= alliance 1)))
(define spines (effect 39.0 34.0))
(define (unit tag type x y)
  (hash 'id tag 'type type 'x x 'y y 'hp 100 'max-hp 100 'build-progress 1.0))
(define (run effects #:support [support '()] #:buildings [buildings '()]
             #:energy [energy 55.0] #:enemies [enemies '()] #:troops [troops 'marine]
             #:duration [duration 60])
  (define rt (make-live-bot-runtime #:race 'Terran))
  (define patches
    (for/list ([i (in-range 6)])
      (hash 'id (+ 500 i) 'type 'mineral-field 'x (+ 25.0 (* 0.8 i)) 'y 32.0
            'minerals 1500 'mineral-contents 1500)))
  (define obs
    (hash 'race 'Terran 'enemy-race 'Zerg 'minerals 300 'gas 100 'supply-used 60 'supply-cap 100
          'base-x 32.0 'base-y 32.0 'natural-x 60.0 'natural-y 32.0 'enemy-x 160.0 'enemy-y 160.0
          'mineral-patches patches
          'ally-buildings
          (append buildings
                  (for/list ([tag '(301 302)] [x '(32.0 60.0)])
                    (hash-set (unit tag 'orbital-command x 32.0) 'energy energy)))
          'ally-units
          (append support (for/list ([i (in-range 4)])
                            (unit (+ 401 i) troops (+ 34.0 (* i 0.5)) 34.0)))
          'enemy-units enemies))
  (for*/list ([df (in-range 0 duration 4)]
              [cmd (in-list
                    (fairplay-step-result-wire-unit-commands
                     (hash-ref (step-live-bot-runtime!
                                rt (hash-set* obs 'frame (+ 8000 df)
                                              'effects (if (procedure? effects) (effects df) effects)))
                               'fairplay-step-result)))]
              #:when (= (fairplay-unit-cmd-ability-id cmd) 399))
    (list df (fairplay-unit-cmd-target-x cmd) (fairplay-unit-cmd-target-y cmd))))

;; The same two Orbitals have mineral patches in range throughout. Holding
;; the input energy constant makes duplicate scans observable.
(for ([energy '(50.0 55.0 100.0 150.0 200.0)])
  (test-case (format "Spines with no visible attacker take priority over MULEs at ~a energy" energy)
    (check-equal? (run (list spines) #:energy energy) '((0 39.0 34.0)))))

(test-case "Scan the attack, not the unit list"
  (define delayed (lambda (df) (if (< df 16) '() (list spines))))
  (check-equal? (run delayed #:troops 'siege-tank-sieged) '((16 39.0 34.0)))
  (check-equal? (run (list spines) #:energy 49.0) '())
  (check-equal? (run (list spines) #:troops 'scv) '())
  (check-equal? (run (list (effect 86.0 100.0))) '()))

(test-case "Ignore friendly effects, missing coordinates and unrelated hazards"
  (check-equal? (run (list (effect 39.0 34.0 12 1) (effect 39.0 34.0 12 2)
                           (hash 'effect-id 12) (effect 39.0 34.0 11))) '()))

(test-case "Skip areas where the Lurker can already be seen"
  (define revealed
    (hash-set* (unit 601 'lurker-mp-burrowed 40.0 34.0) 'burrowed #t 'cloak 2 'detected? #t))
  (define raven (hash-set (unit 710 'raven 38.0 34.0) 'flying? #t))
  (define turret (unit 711 'missile-turret 38.0 34.0))
  (check-equal? (run (list spines) #:support (list raven)) '())
  (check-equal? (run (list spines) #:buildings (list turret)) '())
  (check-equal? (run (list spines) #:enemies (list revealed)) '())
  (check-equal? (run (list spines (effect 40.0 36.0 6 1))) '())
  (check-equal? (run (list spines) #:buildings (list (hash-set turret 'build-progress 0.5)))
                '((0 39.0 34.0))))

(test-case "Adjacent impacts share a scan until it expires"
  (define scans
    (run (lambda (df) (if (< df 32) (list spines) (list (effect 41.0 32.0))))
         #:duration 300))
  (check-equal? (length scans) 2)
  (check-equal? (first scans) '(0 39.0 34.0))
  (check-true (>= (car (second scans)) 224))
  (check-equal? (cdr (second scans)) '(41.0 32.0)))

(test-case "Keep the existing immediate response to a cloaked unit"
  (define dt (hash-set* (unit 601 'dark-templar 36.0 34.0) 'cloak 1 'detected? #f))
  (check-equal? (run '() #:enemies (list dt)) '((0 36.0 34.0))))
