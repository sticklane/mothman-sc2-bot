#lang racket/base
(require rackunit racket/list
         "../lib/perception/frame-perception.rkt"
         (only-in "../lib/tactics/squad-registry.rkt" squad-registry-owner-of)
         "../lib/tactics/tactics-types.rkt"
         "../lib/tactics/tactics-engine.rkt")

(define (unit tag kind x y #:cloak [cloak 3] #:cd [cd 0.0] #:energy [energy 0.0])
  (hasheq 'tag tag 'id tag 'type kind 'unit-type kind 'x x 'y y 'z 10.0
          'hp 100 'max-hp 100 'build-progress 1.0 'cloak cloak
          'energy energy 'weapon-cooldown cd
          'flying? (and (memq kind '(overseer overseer-siege-mode observer observer-siege-mode
                                     overlord medivac viking-fighter phoenix corruptor mutalisk)) #t)))

(define (group start n kind x y #:cloak [cloak 3] #:energy [energy 0.0])
  (for/list ([i (in-range n)])
    (unit (+ start i) kind x (+ y (* i 0.25)) #:cloak cloak #:energy energy)))

(define (fight #:engine [engine (make-tactics-engine-state)] #:frame [frame 224]
               #:wing [wing (group 1 4 'viking-fighter 80.0 90.0)]
               #:stealth [stealth (group 10 4 'ghost 80.0 88.0 #:cloak 4)]
               #:line [line (group 20 8 'marauder 81.0 89.0)]
               #:air [air (group 100 2 'overseer 89.0 90.0)]
               #:ground [ground (append (group 110 20 'zergling 85.0 87.0)
                                        (group 140 2 'ultralisk 87.0 89.0))]
               #:budget [cap 3] #:home [home #f])
  (define us (append line stealth wing))
  (define bases (if home (list (unit 30 'command-center 74.0 90.0)) '()))
  (define fp (build-frame-perception frame us bases (append ground air) '() #:race 'Terran))
  (define budget
    (make-default-fairplay-tactical-budget
     #:frame frame #:cam-x 84.0 #:cam-y 89.0 #:camera-fixated? #t
     #:focused-squad-id (if home 'home-defense 'main-army)
     #:max-onscreen-batches cap #:max-offscreen-batches 1))
  (tactics-step-result-command-batches (step-tactics-engine! engine fp #f #f budget #f)))

(define (shots orders)
  (for/list ([b (in-list orders)]
             #:when (and (eq? (tactical-command-batch-kind b) 'batch-attack-unit)
                         (memv (tactical-command-batch-target-tag b) '(100 101))))
    (sort (tactical-command-batch-unit-tags b) <)))

(test-case "An immediate detector volley preserves a ground order during defense and withdrawal"
  (for* ([home '(#t #f)] [cap '(3 4)] [cloak '(1 2 4)])
    (define bs (fight #:home home #:budget cap #:stealth (group 10 4 'ghost 80.0 88.0 #:cloak cloak)))
    (check-equal? (shots bs) '((1 2 3 4)))
    (check-true (<= (length bs) cap))
    (define tags (append-map tactical-command-batch-unit-tags bs))
    (check-equal? (remove-duplicates tags) tags)
    (check-not-false (memv 20 tags)))
  (define bs (fight #:budget 2))
  (check-equal? (shots bs) '())
  (check-not-false (memv 20 (append-map tactical-command-batch-unit-tags bs))))

(test-case "Stealth and detection have to overlap now"
  (define engine (make-tactics-engine-state))
  (for ([f '(224 248 272 296)] [x '(80.0 75.0 80.0 80.0)] [c '(4 4 3 2)])
    (define bs (fight #:home #t #:engine engine #:frame f #:stealth (group 10 4 'ghost x 88.0 #:cloak c)))
    (check-equal? (shots bs) (if (member f '(224 296)) '((1 2 3 4)) '())))
  (check-equal? (shots (fight #:home #t #:stealth '())) '()))

(test-case "Keep reloading, grounded and distant aircraft out of the volley"
  (define wing (list (unit 1 'viking-fighter 80.0 90.0)
                     (unit 2 'viking-fighter 80.0 90.0 #:cd 20.0)
                     (unit 3 'viking-assault 80.0 90.0)
                     (unit 4 'viking-fighter 77.0 90.0)))
  (check-equal? (shots (fight #:wing wing #:home #t)) '((1)))
  (check-equal? (shots (fight #:home #t #:air (group 100 2 'overseer 90.6 90.0))) '())
  (check-equal? (shots (fight #:home #t #:air (group 100 2 'overseer 90.3 90.0))) '((1 2 3 4))))

(test-case "Ignore missing or hidden detectors and combat air with priority"
  (define obs (unit 100 'observer 88.0 90.0 #:cloak 2))
  (for ([e (list (hash-set obs 'cloak 1) (hash-set obs 'snapshot? #t)
                 (hash-set obs 'display-type 2) (hash-set obs 'hallucination #t)
                 (unit 100 'overlord 88.0 90.0))])
    (check-equal? (shots (fight #:home #t #:air (list e))) '()))
  (check-equal? (shots (fight #:home #t #:air (list obs))) '((1 2 3 4)))
  (check-equal? (shots (fight #:home #t #:air (list obs (unit 170 'mutalisk 85.0 90.0)))) '()))

(test-case "Repositioning idle air cannot take the only remaining ground shot"
  (define bs (fight #:budget 2 #:home #t))
  (check-true (for/or ([b (in-list bs)])
                (and (memv 20 (tactical-command-batch-unit-tags b))
                     (eq? 'batch-attack-unit (tactical-command-batch-kind b))))))

(test-case "Only local fighters cover exposed defenders and leave when detection ends"
  (define engine (make-tactics-engine-state))
  (define (owner tag) (squad-registry-owner-of (tactics-engine-state-registry engine) tag))
  (define wing
    (list (unit 1 'viking-fighter 80.0 90.0)
          (unit 2 'viking-fighter 77.0 90.0)
          (unit 3 'viking-fighter 115.0 90.0)))
  (fight #:engine engine #:wing wing #:home #t)
  (check-eq? (owner 1) 'home-defense)
  (check-eq? (owner 2) 'home-defense)
  (check-not-eq? (owner 3) 'home-defense)
  (fight #:engine engine #:frame 248 #:wing wing #:home #t
         #:stealth (group 10 4 'ghost 80.0 88.0 #:cloak 3))
  (check-not-eq? (owner 1) 'home-defense)
  (check-not-eq? (owner 2) 'home-defense))
