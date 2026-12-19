#lang racket/base

(require rackunit
         racket/list
         "../lib/perception/frame-perception.rkt"
         "../lib/tactics/tactics-engine.rkt"
         "../lib/tactics/tactics-types.rkt"
         "../lib/opponent-world-model.rkt")

(define (units n start x sym hp [order 0])
  (for/list ([i (in-range n)])
    (define id (+ start i))
    (hasheq 'id id 'tag id 'type sym 'x x 'y (+ 80.0 (* 0.4 i))
            'health hp 'hp hp 'max-hp hp 'order-ability-id order
            'display-type 1 'build-progress 1.0)))

;; Two wings on the same control group, off camera. Only the first
;; Marine on the left is in range when the others are behind him.
(define (orders right-foes #:left [left 63.0] #:order [order 0]
                #:support [support 60.0] #:budget [budget 1])
  (define army (append (units 1 1 60.0 'marine 45.0 order)
                       (units 4 2 support 'marine 45.0 order)
                       (units 5 10 127.0 'marine 45.0)))
  (define enemy (append (units 1 100 left 'zergling 35.0)
                        (units right-foes 150 130.0 'zergling 35.0)))
  (define fp (build-frame-perception 3000 army '() enemy '() #:race 'Terran))
  (define intent (make-default-macro-tactical-intent
                  #:primary-objective-xy '(155.0 . 151.0)
                  #:defend-bases-xy '((35.0 . 25.0)) #:harass-enabled? #f))
  (define result
    (step-tactics-engine!
     (make-tactics-engine-state) fp (make-opponent-world-model 'Zerg) intent
     (make-default-fairplay-tactical-budget
      #:frame 3000 #:cam-x 35.0 #:cam-y 25.0 #:max-offscreen-batches budget)))
  (for/list ([b (in-list (tactics-step-result-command-batches result))])
    (cons (tactical-command-batch-kind b)
          (sort (tactical-command-batch-unit-tags b) <))))

(module+ test
  (test-case "Idle support stays with a winning shooter when the distant wing withdraws"
    (check-equal? (orders 14 #:support 56.0) '((batch-move 10 11 12 13 14)))
    (check-equal? (orders 14 #:budget 0) '()))
  (test-case "A distant attack cannot steal the other wing's volley"
    (check-equal? (orders 1) '((batch-attack-pos 1 2 3 4 5)))
    (check-equal? (orders 0) '((batch-attack-pos 1 2 3 4 5 10 11 12 13 14))))
  (test-case "Without a shot or with a pending move preserve the original group action"
    (define all '((batch-move 1 2 3 4 5 10 11 12 13 14)))
    (check-equal? (orders 14 #:left 70.0) '((batch-attack-pos 1 2 3 4 5 10 11 12 13 14)))
    (check-equal? (orders 14 #:order 16) all)))
