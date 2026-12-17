#lang racket/base
(require rackunit racket/list
         "../lib/perception/frame-perception.rkt"
         "../lib/tactics/tactics-types.rkt"
         "../lib/tactics/squad-registry.rkt"
         "../lib/tactics/squad-abilities.rkt"
         "../lib/tactics/squad-micro.rkt"
         "../lib/tactics/order-ledger.rkt")

;; Two fixed firing positions. A Zergling can be in view of both guns and
;; still be outside the range of one. Keep the real squad command budget.
(define (unit tag sym x)
  (hasheq 'id tag 'tag tag 'type sym 'x x 'y 45.0 'hp 35.0 'max-hp 35.0
          'build-progress 1.0 'display-type 1))
(define left (unit 10 'siege-tank-sieged 132.0))
(define right (unit 11 'siege-tank-sieged 144.0))
(define flank (list (unit 100 'zergling 129.0) (unit 101 'zergling 149.0)))
(define center (unit 102 'zergling 138.0))
(define (orders enemies #:ally [ally #f] #:budget [limit 4])
  (define army (if ally (list left right ally) (list left right)))
  (define fp (build-frame-perception 17000 army '() enemies '() #:race 'Terran))
  (define sv (squad-view 'main-army 'commit (if ally '(10 11 12) '(10 11)) #f 138.0 45.0 13.0 #f))
  (define budget
    (make-default-fairplay-tactical-budget #:frame 17000 #:cam-x 138.0 #:cam-y 45.0
                                           #:camera-fixated? #t #:max-onscreen-batches limit))
  (define batches (step-squad-micro! (make-squad-registry) (make-squad-ability-state)
                                     fp (list sv) budget (make-order-ledger)))
  (check-true (<= (length batches) limit))
  (sort (for*/list ([b (in-list batches)]
                    #:when (eq? (tactical-command-batch-kind b) 'batch-attack-unit)
                    [tag (in-list (tactical-command-batch-unit-tags b))])
          (list tag (tactical-command-batch-target-tag b)))
        < #:key car))

(test-case "a gun with no target in range receives no attack order"
  (check-equal? (orders (cdr flank)) '((11 101)))
  (check-equal? (orders (list (unit 103 'zergling 133.5))) '()) ; inside the friendly blast radius
  (check-equal? (orders (list (unit 103 'zergling 133.8))) '((11 103))))

(test-case "split fire only when a common safe shot is unavailable"
  (check-equal? (orders flank) '((10 100) (11 101)))
  (check-equal? (orders (reverse flank)) '((10 100) (11 101)))
  (check-equal? (length (orders flank #:budget 1)) 1)
  (check-equal? (orders (cons center flank) #:budget 1) '((10 102) (11 102))))

(test-case "an unseen central target cannot displace either visible flank"
  (for ([enemy (list (hash-set center 'cloak 1) (hash-set center 'snapshot? #t)
                     (hash-set center 'display-type 2))])
    (check-equal? (orders (cons enemy flank)) '((10 100) (11 101)))))

(test-case "keep infantry clear of splash and leave them a command"
  (define marine (unit 12 'marine 138.5))
  (check-equal? (orders (cons center flank) #:ally marine) '((10 100) (11 101) (12 102)))
  (define limited (orders (cons center flank) #:ally marine #:budget 2))
  (check-equal? (length limited) 2)
  (check-equal? (last limited) '(12 102))
  (check-not-false (member (first limited) '((10 100) (11 101)))))
