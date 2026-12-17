#lang racket/base
(require rackunit racket/set racket/list
         "../lib/macro/morph-parents.rkt"
         "../lib/macro/resource-ledger.rkt"
         "../lib/macro/macro-types.rkt"
         "../lib/perception/frame-perception.rkt")

(define (unit id [sym 'zergling] [x 32.0] #:energy [e 0] #:hp [hp 100])
  (hasheq 'id id 'tag id 'unit-type sym 'type sym 'hp hp 'max-hp 100
          'x x 'y 32.0 'build-progress 1.0 'energy e))
(define (choose units #:target [target 'baneling] #:count [n 1]
                #:bound [bound (seteqv)] #:visible [visible '()]
                #:owners [owners #hasheqv()] #:claimed [claimed (seteqv)]
                #:enemy [enemy '()] #:static [static '()] #:storm [storm #f])
  (define fp (build-frame-perception 0 units '() enemy static #:race 'Zerg))
  (map (lambda (u) (hash-ref u 'id))
       (select-morph-parents fp target n claimed bound
                             (lambda (u) (memv (hash-ref u 'id) visible))
                             (lambda (tag) (hash-has-key? owners tag))
                             #:storm-soon? storm
                             #:order-aids (lambda (u) (hash-ref u 'aids '())))))

(test-case "Use reachable reserves without blocking a funded batch"
  (define group (map unit (range 1 11)))
  (define owners (for/hasheqv ([id (in-range 1 7)])
                   (values id (if (odd? id) 'harass-prong-a 'harass-prong-b))))
  (define bound (list->seteqv (range 1 10)))
  (define (pick n)
    (choose group #:count n #:bound bound #:visible '(10) #:owners owners))
  (check-equal? (pick 1) '(7))
  (check-equal? (pick 7) '(7 8 9 10 1 2 3))
  (check-equal? (choose group #:count 7 #:bound bound #:visible '(10)) '(1 2 3 4 5 6 7))
  (check-equal? (choose group #:count 6 #:bound (seteqv 2) #:owners owners) '(2 7 8 9 10 1))
  (check-equal? (choose (take group 6) #:count 8 #:owners owners) '(1 2 3 4 5 6)))

(test-case "Skip unavailable units and avoid enemies that can interrupt the morph"
  (define candidates
    (list (unit 0) (unit 1) (hash-set (unit 2) 'hallucination #t)
          (hash-set (unit 3) 'build-progress 0.4) (unit 4 'roach)
          (unit 5) (unit 6 'zergling 75.0)))
  (define (pick enemy static)
    (choose candidates #:count 5 #:claimed (seteqv 1) #:enemy enemy #:static static))
  (check-equal? (pick (list (unit 7 'marine 44.0)) '()) '(6))
  (check-equal? (pick '() (list (unit 8 'photon-cannon 40.0))) '(6))
  (check-equal? (pick (list (unit 9 'probe)) (list (unit 10 'pylon))) '(5 6)))

(test-case "Other unit morphs still respect channeling and Overlord exceptions"
  (for ([source '(roach hydralisk corruptor)] [target '(ravager lurker brood-lord)])
    (check-equal? (choose (list (unit 1 source) (unit 2 source))
                          #:bound (seteqv 2) #:target target) '(2)))
  (check-equal? (choose (list (hash-set (unit 1 'corruptor) 'aids '(2324)))
                        #:target 'brood-lord) '())
  (for ([target '(overseer overlord-transport)])
    (check-equal? (choose (list (unit 1 'overlord)) #:target target
                          #:enemy (list (unit 2 'marine))) '(1))))

(test-case "Templars merge in complete pairs and preserve Storm unless injured"
  (define templars (list (unit 1 'high-templar #:energy 75)
                         (unit 2 'high-templar #:energy 20)
                         (unit 3 'dark-templar)
                         (unit 4 'high-templar #:energy 90 #:hp 20)))
  (check-equal? (choose templars #:target 'archon #:count 2) '(3 2 1 4))
  (check-equal? (choose templars #:target 'archon #:count 2 #:storm #t) '(3 2))
  (check-equal? (choose (list (first templars) (last templars)) #:target 'archon #:storm #t) '())
  (check-equal? (choose (list (second templars) (last templars)) #:target 'archon #:storm #t) '(2 4)))

(test-case "An observed morph and a pending command claim one parent together"
  (define hydra (hash-set (unit 1 'hydralisk) 'aids '(2332)))
  (define cor (hash-set (unit 2 'corruptor) 'aids '(1372)))
  (define units (list hydra cor (unit 3 'hydralisk) (unit 4 'corruptor) (unit 5 'egg)))
  (define fp (build-frame-perception 100 units '() '() '() #:race 'Zerg))
  (define ordered (make-hasheq))
  (for ([u (in-list units)])
    (record-ordered-parent! ordered (hash-ref u 'type) u (lambda (u) (hash-ref u 'aids '()))))
  (define counts (make-hasheq '((hydralisk . 2) (corruptor . 3))))
  (define pending (make-hasheq '((lurker (1 . 120)) (brood-lord (2 . 120)))))
  (define slots (make-hasheq))
  (define claimed (mutable-seteqv))
  (define morphing (mutable-seteqv))
  (reconcile-morph-parents! fp 100 counts slots claimed morphing ordered pending (make-hasheq)
                            (lambda (u) (hash-ref u 'type)))
  (check-equal? (hash-ref slots 'hydralisk) 1)
  (check-equal? (hash-ref slots 'corruptor) 1)
  (check-equal? (hash-ref counts 'corruptor) 2)
  (check-equal? (hash-ref counts 'brood-lord) 1)
  (check-equal? (hash-ref counts 'lurker) 1)
  (for ([s (list claimed morphing)])
    (check-equal? (sort (set->list s) <) '(1 2))))

(test-case "Keep an exposed Hydra fighting during a Lurker morph"
  (define front (unit 1 'hydralisk 97.4))
  (define rear (unit 2 'hydralisk 84.7))
  (define (select group hostile)
    (choose group #:target 'lurker #:bound (seteqv 1) #:count 2 #:enemy hostile))
  (define wave (list (unit 3 'marine 110.6)))
  (check-equal? (select (list front rear) wave) '(2))
  (check-equal? (select (list front) wave) '())
  (check-equal? (select (list front) (list (unit 4 'siege-tank-sieged 111.0))) '())
  (check-equal? (select (list front) (list (unit 5 'corruptor 110.6))) '(1))
  (check-equal? (select (list front rear) '()) '(1 2)))

(test-case "Lurker funding follows the advancing front and excludes a pending parent once"
  (define hydras (list (unit 1 'hydralisk 97.4) (unit 2 'hydralisk 84.7) (unit 3 'hydralisk 98.0)))
  (define (capacity x)
    (define fp (build-frame-perception 100 hydras '() (list (unit 4 'marine x)) '() #:race 'Zerg))
    (define ordered (make-hasheq))
    (for ([u (in-list hydras)]) (record-ordered-parent! ordered 'hydralisk u (lambda (_) '())))
    (define counts (make-hasheq '((hydralisk . 3))))
    (define slots (make-hasheq))
    (define claimed (mutable-seteqv))
    (define pending (make-hasheq '((lurker (3 . 120)))))
    (reconcile-morph-parents! fp 100 counts slots claimed (mutable-seteqv) ordered pending
                              (make-hasheq) (lambda (u) (hash-ref u 'type)))
    (define bases (hasheq 'hive 1 'lurker-den 1))
    (define ledger
      (make-resource-ledger
       (macro-step-input 100 'Zerg 'Terran 200 300 30 60 0 0 16 6
                         bases bases counts #f '() '() slots #hasheq() #hasheq() #f fp #f #f #hasheq())))
    (define available (ledger-open-slot-count ledger 'hydralisk))
    (check-equal? available (length (choose hydras #:count 3 #:target 'lurker #:claimed claimed
                                           #:enemy (list (unit 4 'marine x)))))
    (check-equal? (hash-ref counts 'hydralisk) 2)
    available)
  (check-equal? (capacity 110.6) 1)
  (check-equal? (capacity 98.0) 0)
  (check-equal? (capacity 130.0) 2))
