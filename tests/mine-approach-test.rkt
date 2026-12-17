#lang racket/base

(require rackunit racket/list
         "../lib/perception/frame-perception.rkt"
         "../lib/tactics/tactics-types.rkt"
         "../lib/tactics/tactics-engine.rkt"
         "../lib/tactics/squad-micro.rkt")

(define (unit id kind x y hp)
  (hasheq 'tag id 'id id 'type kind 'unit-type kind 'x x 'y y 'z 12.0
          'hp hp 'max-hp hp 'energy 0.0 'weapon-cooldown 0.0 'build-progress 1.0))

;; Approximate tracker positions just after a third Queen joined the defense.
;; The two forward Queens can already shoot the Marines near the natural.
(define halls (list (unit 30 'hatchery 40.5 69.5 1500) (unit 31 'hatchery 42.5 40.5 1500)))
(define front (list (unit 1 'queen 51.0 66.0 175) (unit 2 'queen 51.0 70.0 175)))
(define reinforcement (unit 3 'queen 40.0 66.0 175))
(define guards
  (for/list ([xy '((55 70) (55 70) (56 70) (55 71) (56 70) (56 67) (55 71) (57 66))]
             [id (in-naturals 100)])
    (unit id 'marine (exact->inexact (car xy)) (exact->inexact (cadr xy)) 45)))

(define (mine kind x y)
  (hash-set (unit 150 kind x y 90) 'cloak (if (eq? kind 'widow-mine-burrowed) 2 0)))

(define (pick allies enemies)
  (define fp (build-frame-perception 5280 allies halls enemies '() #:race 'Zerg))
  (define es (fp-grid-query-radius (frame-perception-enemy-all-grid fp) 51.0 68.0 32.0))
  (define chosen (select-squad-focus-enemy allies es 51.0 68.0))
  (and chosen (fp-entry-tag chosen)))

(define (commands eng frame allies enemies #:bases [bases halls] #:race [race 'Zerg])
  (define fp (build-frame-perception frame allies bases enemies '() #:race race))
  (define budget (make-default-fairplay-tactical-budget
                  #:frame frame #:cam-x 52.0 #:cam-y 69.0 #:camera-fixated? #t
                  #:focused-squad-id 'home-defense #:max-onscreen-batches 1 #:max-offscreen-batches 1))
  (define result (step-tactics-engine! eng fp #f #f budget #f))
  (for/list ([b (in-list (tactics-step-result-command-batches result))]
             #:when (and (eq? (tactical-command-batch-kind b) 'batch-attack-unit)
                         (memv 1 (tactical-command-batch-unit-tags b))))
    (tactical-command-batch-target-tag b)))

(for ([mode '(widow-mine widow-mine-burrowed)])
  (define distant (mine mode 59.0 72.0))
  (define nearby (mine mode 55.0 68.0))
  (test-case (format "Fire on the screen instead of walking past it toward ~a" mode)
    (for ([allies (list front (cons reinforcement front)
                        (cons (unit 4 'zergling 52.0 69.0 35) front))])
      (for ([wave (list guards (reverse guards))])
        (check-true (<= 100 (pick allies (cons distant wave)) 107)))))
  (test-case (format "A live ~a in reach still gets priority, including with a late reinforcement" mode)
    (check-equal? (pick (cons reinforcement front) (cons nearby guards)) 150)
    (check-equal? (pick front (list distant)) 150)
    (check-equal? (pick front (list distant (unit 100 'marine 68.0 68.0 45))) 150)
    (check-equal? (pick front (list distant (unit 100 'medivac 54.0 68.0 150)))
                  (if (eq? mode 'widow-mine) 100 150))
    (for ([guard (list (hash-set (car guards) 'cloak 1)
                       (hash-set (car guards) 'display-type 2)
                       (hash-set (car guards) 'hallucination #t))])
      (check-equal? (pick front (list distant guard)) 150)))
  (test-case (format "The same home squad changes orders as ~a comes into range" mode)
    (define eng (make-tactics-engine-state))
    (define shots (commands eng 5280 front (cons distant guards)))
    (check-equal? (length shots) 1)
    (check-true (<= 100 (car shots) 107))
    (check-equal? (commands eng 5320 front (cons nearby guards)) '(150))))

(test-case "A Queen's long anti-air weapon cannot reach a mine on the ground"
  (define lone (list (unit 1 'queen 51.0 69.0 175)))
  (define guard (unit 100 'marine 55.0 69.0 45))
  (check-equal? (pick lone (list (mine 'widow-mine-burrowed 58.0 69.0) guard)) 100)
  ;; Ground range 5, plus the two collision radii from the shared table.
  (check-equal? (pick lone (list (mine 'widow-mine-burrowed 57.125 69.0) guard)) 150)
  (check-equal? (pick lone (list (mine 'widow-mine-burrowed 57.15 69.0) guard)) 100))

(test-case "A ground-only guard cannot screen a mine against flying attackers"
  (define flyers (list (hash-set (unit 1 'banshee 51.0 69.0 140) 'flying? #t)))
  (define wm (mine 'widow-mine-burrowed 61.0 69.0))
  (check-equal? (pick flyers (list wm (unit 100 'marauder 55.0 69.0 125))) 150)
  (check-equal? (pick flyers (list wm (unit 100 'marine 55.0 69.0 45))) 100))

(test-case "Use the firing line of the actual weapon across races"
  (for ([kind '(stalker marauder hydralisk)])
    (define shooters (list (unit 1 kind 51.0 68.0 100)))
    (define wm (mine 'widow-mine-burrowed 60.0 68.0))
    (check-equal? (pick shooters (list wm (unit 100 'marine 55.0 68.0 45))) 100)
    (check-equal? (pick shooters (list wm (unit 100 'marine 66.0 68.0 45))) 150)))

(define (ship kind x)
  (hash-set (unit 103 kind x 69.0 150) 'flying? #t))

(test-case "Stalkers fire on the Marine until they can hit the Medivac"
  (define squad (for/list ([x '(51.5 52.0 52.5)] [i (in-naturals 1)]) (unit i 'stalker x 69.0 80)))
  (define bases (list (unit 30 'nexus 50.0 68.5 1000) (unit 31 'nexus 28.0 44.5 1000)))
  (define eng (make-tactics-engine-state))
  (define (orders frame x)
    (commands eng frame squad (list (ship 'medivac x) (unit 101 'marine 49.5 73.5 45))
              #:bases bases #:race 'Protoss))
  (check-equal? (orders 9030 62.0) '(101))
  (check-equal? (orders 9070 58.0) '(103)))

(test-case "Keep the ship when loaded, reachable or unscreened"
  (define line (list (unit 1 'stalker 51.0 69.0 80)))
  (define marine (unit 101 'marine 55.0 69.0 45))
  ;; A transport Overlord has the existing passive unit penalty near Marines.
  (define overlord (ship 'overlord-transport 61.0))
  (check-equal? (pick line (list marine overlord)) 101)
  (check-equal? (pick line (list overlord)) 103)
  (for ([kind '(medivac warp-prism)])
    (define far (ship kind 61.0))
    (check-equal? (pick line (list marine far)) 101)
    (check-equal? (pick line (list far marine)) 101)
    (check-equal? (pick line (list far)) 103)
    (check-equal? (pick line (list far (hash-set marine 'x 64.0))) 103)
    (check-equal? (pick line (list marine (ship kind 56.0))) 103)
    (define mixed (append line (list (unit 2 'stalker 51.0 68.0 80)
                                     (unit 3 'stalker 56.0 69.0 80))))
    (check-equal? (pick mixed (list marine far)) 103)
    (for ([loaded (list (hash-set far 'cargo-space-taken 1)
                        (hash-set far 'cargo_space_taken 1)
                        (hash-set far 'passengers '(5)))])
      (check-equal? (pick line (list marine loaded)) 103)))
  ;; A Stalker reaches six tiles plus both collision radii.
  (check-equal? (pick line (list marine (ship 'medivac 58.375))) 103)
  (check-equal? (pick line (list marine (ship 'medivac 58.4))) 101))
