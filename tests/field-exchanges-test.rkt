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
                #:reload-target [target #f]
                #:support [support 60.0] #:budget [budget 1])
  (define front (first (units 1 1 60.0 'marine 45.0 order)))
  (define army (append (list (if target
                                (hash-set* front 'engaged-target-tag target
                                           'weapon-cooldown-frames 10.0)
                                front))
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
  (test-case "A winning wing keeps an active attack through reload while its target stays in reach"
    (define withdraw '((batch-move 10 11 12 13 14)))
    (define all '((batch-move 1 2 3 4 5 10 11 12 13 14)))
    (define (reload target [order 23] [left 63.0])
      (orders 14 #:order order #:support 56.0 #:left left #:reload-target target))
    (check-equal? (reload 100) withdraw)
    (check-equal? (reload 150) all "The engaged enemy is at the other front")
    (check-equal? (reload 999) all "Lost sight of the engaged enemy")
    (check-equal? (reload 100 23 66.5) '((batch-attack-pos 1 2 3 4 5 10 11 12 13 14))
                  "The target has left Marine range, so the group can join the other attack")
    (check-equal? (reload 100 16) all "A Move order will continue carrying the wing away"))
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

(define (separate-orders main-foes wing-foes [wing-x 133.5] #:detached? [detached? #f])
  (define (fighters n start sym x y hp shield)
    (for/list ([u (in-list (units n start x sym hp))] [i (in-naturals)])
      (hash-set* u 'y (+ y (* 0.4 i)) 'shield shield 'max-shield shield)))
  (define fp
    (build-frame-perception
     28
     (append (fighters 7 1 'zealot 78.5 89.0 100.0 50.0)
             (fighters 3 10 'stalker 130.5 145.0 80.0 80.0)
             (fighters 1 13 'stalker 130.5 (if detached? 109.0 146.2) 80.0 80.0))
     (fighters 1 90 'nexus 142.5 33.5 1000.0 1000.0)
     (append (fighters main-foes 100 'hydralisk 81.5 89.0 90.0 0.0)
             (fighters wing-foes 200 'hydralisk wing-x 145.0 90.0 0.0))
     '() #:race 'Protoss #:supply-used 22 #:supply-cap 15))
  (define intent (make-default-macro-tactical-intent
                  #:primary-objective-xy '(33.5 . 138.5)
                  #:defend-bases-xy '((142.5 . 33.5)) #:harass-enabled? #f))
  (define result
    (step-tactics-engine!
     (make-tactics-engine-state) fp (make-opponent-world-model 'Zerg) intent
     (make-default-fairplay-tactical-budget
      #:frame 28 #:cam-x 80.0 #:cam-y 90.0 #:max-offscreen-batches 2)))
  (for/list ([b (in-list (tactics-step-result-command-batches result))])
    (cons (tactical-command-batch-kind b)
          (sort (tactical-command-batch-unit-tags b) <))))

(module+ test
  (test-case "A separate reinforcement squad keeps a favorable volley while the main army fights"
    (define main '((batch-attack-unit 1 2 3 4 5 6 7)))
    (define recall '(batch-move 10 11 12 13))
    (check-equal? (separate-orders 2 1) main)
    (check-equal? (separate-orders 2 1 #:detached? #t) (append main (list recall)))
    (check-equal? (separate-orders 2 0) (append main (list recall)))
    (check-equal? (separate-orders 2 1 141.0) (append main (list recall)))
    (check-not-false (member recall (separate-orders 2 14)))
    (check-not-false (member '(batch-attack-pos 10 11 12 13) (separate-orders 0 1)))))

;; Two wings face a Queen and a larger pack. The third fight varies.
(define (melee-orders gap #:order [order 0] #:foes [foes 1]
                      #:target [target 'zergling] #:cooldown [cooldown 0.0] #:camera [camera #f]
                      #:visit [visit #f])
  (define ready
    (for/list ([u (in-list (units 4 1 80.0 'zergling 35.0 order))])
      (hash-set u 'weapon-cooldown-frames cooldown)))
  (define army (append ready
                       (units 8 10 132.0 'zergling 35.0)
                       (units 1 20 32.0 'zergling 35.0)))
  (define enemies (append (units foes 100 (+ 80.0 gap) target 35.0)
                          (units 14 110 133.5 'zergling 35.0)
                          (units 1 150 34.5 'queen 175.0)))
  (define home (hash-set (car (units 1 90 142.5 'hatchery 1500.0)) 'y 33.5))
  (define state (make-tactics-engine-state))
  (define owm (make-opponent-world-model 'Zerg))
  (define intent (make-default-macro-tactical-intent
                  #:primary-objective-xy '(33.5 . 138.5)
                  #:defend-bases-xy '((142.5 . 33.5)) #:harass-enabled? #f))
  (define (run frame cam)
    (define fp (build-frame-perception frame army (list home) enemies '()
                                       #:race 'Zerg #:supply-used 7 #:supply-cap 14))
    (step-tactics-engine!
     state fp owm intent
     (make-default-fairplay-tactical-budget
      #:frame frame #:cam-x (or cam 142.5) #:cam-y (if cam 80.0 33.5)
      #:focused-squad-id 'reinforce-staging #:max-offscreen-batches 1)))
  (when visit (run 136 #f))
  (define result (run (or visit 136) camera))
  (for/list ([b (in-list (tactics-step-result-command-batches result))])
    (cons (tactical-command-batch-kind b)
          (sort (tactical-command-batch-unit-tags b) <))))

(module+ test
  (test-case "A local melee group about to engage keeps its favorable fight"
    (define retreat '(batch-move 10 11 12 13 14 15 16 17 20))
    (define all '(batch-move 1 2 3 4 10 11 12 13 14 15 16 17 20))
    (for ([camera '(32.0 80.0 132.0)])
      (check-equal? (melee-orders 1.3 #:camera camera) (list retreat))
      (check-equal? (melee-orders 4.0 #:camera camera) (list all)))
    ;; A camera visit while the previous minimap order is cooling down
    ;; can produce a short step. Later the full group is available again.
    (check-equal? (melee-orders 1.3 #:camera 80.0 #:visit 140) '())
    (check-equal? (melee-orders 4.0 #:camera 80.0 #:visit 140) '((batch-move 1 2 3 4)))
    (check-equal? (melee-orders 1.3 #:camera 132.0 #:visit 156) (list retreat))
    (check-equal? (melee-orders 4.0 #:camera 132.0 #:visit 156) (list all))
    (check-equal? (melee-orders 1.3) (list retreat))
    (check-equal? (melee-orders 1.3 #:cooldown 10.0) (list all))
    (check-equal? (melee-orders 1.3 #:target 'marine) (list all))
    (check-equal? (melee-orders 4.0) (list all))
    (check-equal? (melee-orders 1.3 #:order 16) (list all))
    (check-equal? (melee-orders 1.3 #:foes 9) (list all))))
