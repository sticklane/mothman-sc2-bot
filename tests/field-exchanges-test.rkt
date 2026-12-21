#lang racket/base

(require rackunit
         racket/list
         racket/promise
         "../lib/tactics/order-ledger.rkt"
         "../lib/tactics/squad-micro.rkt"
         "../lib/tactics/squad-registry.rkt"
         "../lib/tactics/squad-abilities.rkt"
         "../lib/fairplay/camera-scheduler.rkt"
         (only-in "../lib/fairplay/human-attention-controller.rkt"
                  salience-req->camera-bid make-pro-fairplay-profile)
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

(define (separate-orders main-foes wing-foes [wing-x 133.5] #:detached? [detached? #f]
                         #:march [march #f] #:raw? [raw? #f])
  (define (fighters n start sym x y hp shield)
    (for/list ([u (in-list (units n start x sym hp))] [i (in-naturals)])
      (define fighter (hash-set* u 'y (+ y (* 0.4 i)) 'shield shield 'max-shield shield))
      (if (and march (eq? sym 'stalker))
          (hash-set* fighter 'order-ability-id 16
                     'order-target-x (car march) 'order-target-y (cdr march))
          fighter)))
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
  (define batches (tactics-step-result-command-batches result))
  (if raw? batches
      (for/list ([b (in-list batches)])
        (cons (tactical-command-batch-kind b)
              (sort (tactical-command-batch-unit-tags b) <)))))

(module+ test
  (test-case "A retreat stays a Move even when the wing could fire en route"
    (define b (last (separate-orders 2 0 #:raw? #t)))
    (define rally (cons (tactical-command-batch-target-x b) (tactical-command-batch-target-y b)))
    (check-not-false (member '(batch-move 10 11 12 13) (separate-orders 2 1 #:march rally))))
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

;; The camera sees the northern bio group, whose control group also
;; includes a southern wing already marching to the regroup point.
(define (regroup march #:gap [gap 6.0] #:foes [foes 4] #:cooldown [cooldown 0.0]
                 #:offscreen? [offscreen? #f] #:requests [requests void])
  (define (group n start x y sym hp [shield 0.0])
    (for/list ([u (in-list (units n start x sym hp))] [i (in-naturals)])
      (define soldier (hash-set* u 'y (+ y (* i 0.7)) 'shield shield 'max-shield shield))
      (if (and march (<= 30 start 32))
          (hash-set* soldier 'order-ability-id 16 'weapon-cooldown-frames cooldown
                     'order-target-x (car march) 'order-target-y (cdr march))
          soldier)))
  (define fp
    (build-frame-perception
     336
     (append (group 10 1 73.0 93.0 'marine 45.0)
             (group 7 11 132.0 146.0 'marine 45.0)
             (group 2 30 36.0 26.0 'marauder 125.0)
             (group 4 32 36.0 27.4 'marine 45.0))
     (group 1 90 33.5 138.5 'command-center 1500.0)
     (append (group foes 100 (+ 36.0 gap) 26.0 'stalker 80.0 80.0)
             (group 5 150 136.0 146.0 'stalker 80.0 80.0)
             (group 7 180 82.0 93.0 'stalker 80.0 80.0))
     '() #:race 'Terran #:supply-used 29 #:supply-cap 15))
  (define intent (make-default-macro-tactical-intent
                  #:primary-objective-xy '(142.5 . 33.5)
                  #:defend-bases-xy '((33.5 . 138.5)) #:harass-enabled? #f))
  (define result
    (step-tactics-engine!
     (make-tactics-engine-state) fp (make-opponent-world-model 'Protoss) intent
     (make-default-fairplay-tactical-budget
      #:frame 336 #:cam-x (if offscreen? 33.5 132.0) #:cam-y (if offscreen? 138.5 146.0)
      #:focused-squad-id 'reinforce-staging
      #:max-onscreen-batches 1 #:max-offscreen-batches (if offscreen? 2 0))))
  (requests (tactics-step-result-camera-requests result))
  (for/list ([b (in-list (tactics-step-result-command-batches result))])
    (list (tactical-command-batch-kind b)
          (sort (tactical-command-batch-unit-tags b) <)
          (cons (tactical-command-batch-target-x b) (tactical-command-batch-target-y b)))))

(module+ test
  (test-case "An offscreen retreat can leave a distant wing firing on its way home"
    (define (depart favorable? separate? [gap 6.5])
      (define reg (make-squad-registry))
      (define sid 'reinforce-staging)
      (define sq (hash-ref (squad-registry-squads reg) sid))
      (define tags (if separate? '(1 2 3 4 5 10 11 12 13 14) '(1 2 3 4 5)))
      (define left (delay favorable?))
      (define right (delay #t))
      (for ([t tags]) (hash-set! (squad-registry-tag-owner reg) t sid))
      (hash-set! (squad-registry-tether-map reg) 0
                 (hasheq 'field-fights (hasheq sid (delay (for/hasheqv ([t tags])
                                                          (values t (if (< t 10) left right)))))))
      (set-squad-record-state! sq 'retreat)
      (set-squad-record-anchor-x! sq 34.0)
      (set-squad-record-anchor-y! sq 130.0)
      (define fp
        (build-frame-perception
         344 (append (units 5 1 45.0 'marine 45.0) (units (if separate? 5 0) 10 125.0 'marine 45.0))
         '() (append (units 1 100 (+ 45.0 gap) 'stalker 80.0)
                     (units (if separate? 5 0) 110 129.0 'stalker 80.0))
         '() #:race 'Terran))
      (for/list ([b (in-list
                     (step-squad-micro!
                      reg (make-squad-ability-state) fp
                      (list (squad-view sid 'retreat tags #f (if separate? 85.0 45.0) 80.0 10.0 #f))
                      (make-default-fairplay-tactical-budget
                       #:frame 344 #:cam-x 34.0 #:cam-y 130.0 #:focused-squad-id sid
                       #:max-onscreen-batches 0 #:max-offscreen-batches 1)
                      (make-order-ledger)))])
        (cons (tactical-command-batch-kind b) (sort (tactical-command-batch-unit-tags b) <))))
    (check-equal? (depart #t #t) '((batch-attack-pos 1 2 3 4 5)))
    (check-equal? (depart #t #f) '((batch-move 1 2 3 4 5)))
    (check-equal? (depart #f #t) '((batch-move 1 2 3 4 5)))
    (check-equal? (depart #t #t 10.0) '((batch-move 1 2 3 4 5))))

  (test-case "A retreat only cancels the exchange when the withdrawing army is local"
    (define (visit main-x keep? [latched 'main-army])
      (define reg (make-squad-registry))
      (define sid 'reinforce-staging)
      (define sq (hash-ref (squad-registry-squads reg) sid))
      (define tags '(1 2 3 4 5 10 11 12 13 14))
      (define left (delay keep?))
      ;; A shared withdrawal must spare the wing still winning its fight.
      (define right (delay #t))
      (for ([t tags]) (hash-set! (squad-registry-tag-owner reg) t sid))
      (hash-set! (squad-registry-tag-owner reg) 20 'main-army)
      (hash-set! (squad-registry-tether-map reg) 0
                 (hasheq 'cohort-retreat-latched? #t 'cohort-retreat-sids (list latched)
                         'field-fights (hasheq sid (delay (for/hasheqv ([t tags])
                                                          (values t (if (< t 10) left right)))))))
      (set-squad-record-state! sq 'retreat)
      (set-squad-record-anchor-x! sq 34.0)
      (set-squad-record-anchor-y! sq 130.0)
      (define fp
        (build-frame-perception
         344 (append (units 5 1 45.0 'marine 45.0) (units 5 10 125.0 'marine 45.0)
                     (units 1 20 main-x 'marine 45.0))
         '() (append (units 1 100 49.0 'stalker 80.0) (units 5 110 129.0 'stalker 80.0))
         '() #:race 'Terran))
      (define batches
        (step-squad-micro!
         reg (make-squad-ability-state) fp
         (list (squad-view sid 'retreat tags #f 85.0 80.0 10.0 #f))
         (make-default-fairplay-tactical-budget
          #:frame 344 #:cam-x 46.0 #:cam-y 80.0 #:focused-squad-id sid
          #:max-onscreen-batches 1 #:max-offscreen-batches 0)
         (make-order-ledger)))
      (for ([b batches])
        (check-true (andmap (lambda (tag) (< tag 10)) (tactical-command-batch-unit-tags b))))
      (for/list ([b batches] #:when (eq? (tactical-command-batch-kind b) 'batch-attack-unit))
        (cons (tactical-command-batch-target-tag b) (sort (tactical-command-batch-unit-tags b) <))))
    (check-equal? (visit 110.0 #t) '((100 1 2 3 4 5)))
    (check-equal? (visit 51.0 #t) '())
    (check-equal? (visit 110.0 #f) '())
    (check-equal? (visit 110.0 #t 'reinforce-staging) '()))

  (test-case "Two distant wings on one control group each get a camera turn"
    (define profile (make-pro-fairplay-profile 'Terran))
    (define sched (make-camera-scheduler #:initial-x 33.5 #:initial-y 138.5))
    (define seen (make-hash))
    (regroup #f #:offscreen? #t
             #:requests
             (lambda (requests)
               (define bids (map salience-req->camera-bid requests))
               (for ([frame (in-range 336 481 4)])
                 (step-camera-scheduler! sched profile frame bids)
                 (when (camera-scheduler-fixation-ready? sched profile frame)
                   (for ([site '((36 26) (132 146) (73 93))])
                     (when (and (<= (abs (- (car site) (camera-scheduler-cam-x sched))) 12)
                                (<= (abs (- (cadr site) (camera-scheduler-cam-y sched))) 9))
                       (hash-set! seen site #t)))))))
    (check-equal? (hash-count seen) 3))

  (test-case "A camera visit elsewhere lets one marching wing fire on a repeat regroup"
    (define rally '(39.0 . 135.0))
    (define move (list (list 'batch-move '(30 31 32 33 34 35) rally)))
    (check-equal? (regroup rally) (list (list 'batch-attack-pos '(30 31 32 33 34 35) rally)))
    (check-equal? (regroup #f) '())
    (check-equal? (regroup '(142.5 . 33.5)) move)
    (check-equal? (regroup rally #:cooldown 9.0) move)
    (check-equal? (regroup rally #:gap 10.0) move)
    (check-equal? (regroup rally #:foes 14) move)))

(module+ test
  (test-case "An idle wing about to enter range can shoot while regrouping off camera"
    (define (depart gap foes)
      (regroup #f #:gap gap #:foes foes #:offscreen? #t))
    (define main '(batch-move (1 2 3 4 5 6 7 8 9 10) (39.0 . 135.0)))
    (define regroup-both (list main '(batch-move (30 31 32 33 34 35) (39.0 . 135.0))))
    (check-equal? (depart 7.5 2)
                  (list main '(batch-attack-pos (30 31 32 33 34 35) (39.0 . 135.0))))
    (check-equal? (depart 10.0 2) regroup-both)
    (check-equal? (depart 7.5 14) regroup-both)))
