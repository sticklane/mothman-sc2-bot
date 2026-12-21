#lang racket/base

(require rackunit
         racket/list
         "../lib/bot-runtime.rkt"
         "../lib/fairplay/fairplay-types.rkt"
         "../lib/tactics/combat-sim.rkt"
         "../lib/perception/frame-perception.rkt"
         "../lib/tactics/squad-micro.rkt")

(define (ship id y #:shield [shield 150] #:x [x 82.0] #:cloak [cloak 0])
  (hash 'id id 'type 'carrier 'hp 300 'max-hp 300 'shield shield 'max-shield 150
        'x x 'y y 'flying #t 'cloak cloak))

(define (pick targets orders #:ability [ability 23] #:wing [wing 'viking-fighter])
  (define allies
    (for/list ([target orders] [id (in-naturals 1)])
      (hash 'id id 'type wing 'hp 100 'max-hp 100 'x 75.0 'y 95.0 'flying #t
            'order-ability-id ability 'order-target-id target)))
  (define fp (build-frame-perception 101 allies '() targets '() #:race 'Terran))
  (define all (fp-grid-query-radius (frame-perception-enemy-all-grid fp) 75.0 95.0 30.0))
  (define entries
    (for/list ([u targets])
      (for/first ([ee (in-list all)] #:when (= (fp-entry-tag ee) (hash-ref u 'id))) ee)))
  (define hit (select-squad-focus-enemy allies entries 75.0 95.0))
  (and hit (fp-entry-tag hit)))

(module+ test
  (define a (ship 51 94.0))
  (define b (ship 52 96.0))
  (test-case "Enemy list order cannot break an ongoing volley between equal targets"
    (for* ([targets (list (list a b) (list b a))]
           [ability '(23 3674)]
           [wing '(viking-fighter corruptor)])
      (check-equal? (pick targets '(52 52 51 52) #:ability ability #:wing wing) 52)
      (check-equal? (pick targets '(51 52 51 51) #:ability ability #:wing wing) 51)))
  (test-case "No active attack preference preserves the existing order"
    (check-equal? (pick (list a b) '(52 52 52 52) #:ability 16) 51)
    (check-equal? (pick (list b a) '(51 52 51 52)) 52)
    (check-equal? (pick (list a b) '(0 0 0 0)) 51))
  (test-case "Release a missing, hidden or distant target and take a better shot"
    (define orders '(52 52 52 52))
    (check-equal? (pick (list a) orders) 51)
    (check-equal? (pick (list (ship 52 96.0 #:cloak 1) a) orders) 51)
    (check-equal? (pick (list (ship 52 96.0 #:x 96.0) a) orders) 51)
    (check-equal? (pick (list b (ship 51 94.0 #:shield 80)) orders) 51))
  (test-case "Equally wounded targets stay focused while a weaker hull takes priority"
    (define damaged (ship 52 96.0 #:shield 70))
    (check-equal? (pick (list (ship 51 94.0 #:shield 70) damaged) '(52 52 52)) 52)
    (check-equal? (pick (list (ship 51 94.0 #:shield 50) damaged) '(52 52 52)) 51)))

(define (combatant tag type x y [energy 0.0])
  (define p (lookup-sim-unit-profile type))
  (define hp (sim-unit-profile-max-hp p))
  (hash 'id tag 'type type 'x x 'y y 'hp hp 'max-hp hp 'energy energy
        'build-progress 1.0 'flying (sim-unit-profile-flying? p)))

(define (choose squad other reverse?)
  (define allies
    (for/list ([type squad] [tag (in-naturals 1)])
      (combatant tag type 75.0 88.0)))
  (define targets (list (combatant 200 'viking-fighter 80.0 88.0)
                        (combatant 201 other 80.0 89.0)))
  (define fp (build-frame-perception 24 allies '() targets '() #:race 'Zerg))
  (define entries (fp-grid-query-radius (frame-perception-enemy-all-grid fp) 75.0 88.0 30.0))
  (fp-entry-tag (select-squad-focus-enemy allies (if reverse? (reverse entries) entries) 75.0 88.0)))

;; Opening formation from a Viking screen in front of Banshees.
(define (first-volley reverse?)
  (define (wing start type positions)
    (for/list ([xy positions] [id (in-naturals start)])
      (combatant id type (+ 0.0 (car xy)) (+ 0.0 (cadr xy)))))
  (define allies
    (append (wing 1 'corruptor '((74 88) (74 86) (75 88) (74 89) (73 88)
                                 (76 86) (76 89) (73 89) (73 86) (74 85)))
            (list (combatant 11 'viper 72.0 88.0 160.0)
                  (combatant 12 'viper 71.0 90.0 160.0)
                  (combatant 13 'viper 71.0 86.0 160.0))))
  (define enemies
    (append (wing 100 'viking-fighter '((85 88) (85 86) (86 88) (85 89)
                                       (84 88) (87 86) (87 89) (84 89)
                                       (84 86) (85 85) (88 88) (85.5 91)
                                       (82.5 88) (87 85) (88 89) (84 91)))
            (wing 200 'banshee '((87 91) (88 91) (86 92) (85 92.5)))))
  (define rt (make-live-bot-runtime #:race 'Zerg #:skip-build-order? #t))
  (define obs
    (hash 'frame 20 'base-x 142.5 'base-y 33.5 'natural-x 144.5 'natural-y 58.5
          'enemy-x 33.5 'enemy-y 138.5 'race 'Zerg 'enemy-race 'Terran
          'minerals 0 'gas 0 'supply-used 29 'supply-cap 200
          'ally-buildings (list (combatant 30 'hatchery 142.5 33.5))
          'ally-units allies 'enemy-units (if reverse? (reverse enemies) enemies)))
  (define step (step-live-bot-runtime! rt obs #:skip-sexp-roundtrip? #t))
  (for/first ([cmd (fairplay-step-result-wire-unit-commands (hash-ref step 'fairplay-step-result))]
              #:when (= (fairplay-unit-cmd-ability-id cmd) 23))
    (list (fairplay-unit-cmd-target-unit-tag cmd)
          (sort (fairplay-unit-cmd-unit-tags cmd) <))))

(module+ test
  (test-case "Take an earlier shot at the screen before chasing a mobile tank"
    (define (target tank-x guard-x #:hidden? [hidden? #f] #:reverse? [reverse? #f])
      (define allies
        (for/list ([t (in-range 1 6)]) (combatant t 'marine 75.0 (+ 88.0 (* 0.2 t)))))
      (define enemies
        (list (combatant 100 'siege-tank tank-x 88.0)
              (hash-set (combatant 101 'marine guard-x 88.0) 'cloak (if hidden? 1 0))))
      (define fp (build-frame-perception 24 allies '() enemies '() #:race 'Terran))
      (define entries (fp-grid-query-radius (frame-perception-enemy-all-grid fp) 75.0 88.0 30.0))
      (fp-entry-tag (select-squad-focus-enemy allies (if reverse? (reverse entries) entries)
                                              75.0 88.0)))
    (for ([rev? '(#f #t)])
      (check-equal? (target 84.0 81.5 #:reverse? rev?) 101)
      (check-equal? (target 84.0 80.0 #:reverse? rev?) 101)
      (check-equal? (target 80.0 79.0 #:reverse? rev?) 100)
      (check-equal? (target 84.0 85.0 #:reverse? rev?) 100)
      (check-equal? (target 84.0 81.5 #:hidden? #t #:reverse? rev?) 100)))

  (test-case "The Corruptors fire on the front Viking without sending the Vipers"
    (for ([rev? '(#f #t)])
      (check-equal? (first-volley rev?) (list 112 (range 1 11)))))
  (test-case "Only weapons that threaten the current group contribute damage"
    (for ([rev? '(#f #t)])
      (check-equal? (choose '(corruptor) 'banshee rev?) 200)
      (check-equal? (choose '(viking-fighter) 'banshee rev?) 200)
      (check-equal? (choose '(hydralisk) 'mutalisk rev?) 201)
      (check-equal? (choose '(corruptor hydralisk) 'banshee rev?) 201)
      (check-equal? (choose '(corruptor hydralisk) 'mutalisk rev?) 200)
      (check-equal? (choose '(hydralisk colossus) 'mutalisk rev?) 200)
      (check-equal? (choose '(corruptor colossus) 'banshee rev?) 201))))
