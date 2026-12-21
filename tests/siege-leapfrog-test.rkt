#lang racket/base
(require rackunit racket/list
         "../lib/perception/frame-perception.rkt"
         "../lib/tactics/concave-positioning.rkt"
         "../lib/tactics/tactics-types.rkt"
         "../lib/tactics/squad-registry.rkt"
         "../lib/tactics/squad-abilities.rkt"
         "../lib/tactics/squad-micro.rkt"
         "../lib/tactics/order-ledger.rkt")

(define (unit tag sym x)
  (hasheq 'id tag 'tag tag 'type sym 'unit-type sym 'x x 'y 45.0
          'hp 200.0 'max-hp 200.0 'build-progress 1.0 'display-type 1))

;; The forward unit may still be moving when the rear gun loses range.
;; The rear gun cannot provide cover for its own relocation.
(define (plan flags state frame)
  (define units
    (for/list ([deployed? flags] [tag (in-naturals 1)])
      (unit tag (if deployed? 'siege-tank-sieged 'siege-tank) (+ 90.0 tag))))
  (plan-fractional-siege-leapfrog
   units 110.0 45.0 frame #:state-ht state
   #:sieged-pred (lambda (u) (eq? (hash-ref u 'type) 'siege-tank-sieged))
   #:in-range-pred (lambda (_) #f)))

(test-case "wait for front cover without consuming the next movement window"
  (define state (make-hash))
  (check-eq? (hash-ref (plan '(#t #f) state 100) 1) 'hold-sieged)
  (check-eq? (hash-ref (plan '(#t #t) state 101) 1) 'unsiege)
  (check-eq? (hash-ref (plan '(#t #t) state 102) 1) 'hold-sieged))

(test-case "a rear gun cannot substitute for a mobile front gun"
  (define (steps flags)
    (define orders (plan flags (make-hash) 100))
    (for/list ([tag '(1 2)]) (hash-ref orders tag)))
  (check-equal? (steps '(#f #t #t #t #t #f)) '(hold-sieged hold-sieged))
  (define ready (steps '(#f #t #t #t #t #t)))
  (check-eq? (caar ready) 'step-forward)
  (check-eq? (cadr ready) 'unsiege))

(test-case "the squad keeps a lone burrowed Lurker until its partner is in position"
  (define reg (make-squad-registry))
  (define st (make-squad-ability-state))
  (define ledger (make-order-ledger))
  (define rear (unit 1 'lurker-burrowed 92.0))
  (define (issued frame front)
    (define army (list rear (unit 2 front 98.0)))
    (define fp (build-frame-perception frame army '() (list (unit 3 'marine 104.0)) '() #:race 'Zerg))
    (define view (squad-view 'main-army 'commit '(1 2) #f 95.0 45.0 6.0 #f))
    (define budget
      (make-default-fairplay-tactical-budget #:frame frame #:cam-x 98.0 #:cam-y 45.0
                                            #:focused-squad-id 'main-army
                                            #:camera-fixated? #t #:max-onscreen-batches 4))
    (for*/list ([b (in-list (step-squad-micro! reg st fp (list view) budget ledger))]
                #:when (eq? (tactical-command-batch-ability-sym b) 'lurker-unburrow)
                [tag (in-list (tactical-command-batch-unit-tags b))])
      tag))
  (define ready (+ 15000 SIEGE-LEAPFROG-OOR-MIN-FRAMES))
  (check-equal? (issued 15000 'lurker) '())
  (check-equal? (issued ready 'lurker) '())
  (check-equal? (issued (+ ready 4) 'lurker-burrowed) '(1)))

(test-case "a deployed gun covers a scouting screen until the firing lane is clear"
  (define (release? x idle state)
    (define gun (hash-set (unit 1 'siege-tank-sieged 92.0) 'sieged-idle-frames idle))
    (define army (list gun (unit 2 'marine x)))
    (define fp (build-frame-perception 15000 army '() '() '() #:race 'Terran))
    (define view (squad-view 'reinforce-staging state '(1 2) #f 95.0 45.0 6.0 #f))
    (define budget
      (make-default-fairplay-tactical-budget #:frame 15000 #:cam-x 94.0 #:cam-y 45.0
                                            #:focused-squad-id 'reinforce-staging
                                            #:camera-fixated? #t #:max-onscreen-batches 4))
    (for/or ([b (in-list (step-squad-micro! (make-squad-registry) (make-squad-ability-state)
                                            fp (list view) budget (make-order-ledger)))])
      (and (eq? (tactical-command-batch-ability-sym b) 'unsiege)
           (equal? (tactical-command-batch-unit-tags b) '(1)))))
  (check-false (release? 94.0 0 'regroup))
  (check-true (release? 98.0 0 'regroup))
  (check-true (release? 94.0 SIEGE-LEAPFROG-OOR-MIN-FRAMES 'regroup))
  (check-true (release? 94.0 0 'retreat)))
