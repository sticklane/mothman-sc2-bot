#lang racket/base

(require rackunit
         racket/list
         racket/promise
         "../lib/tactics/order-ledger.rkt"
         "../lib/tactics/squad-micro.rkt"
         "../lib/tactics/squad-registry.rkt"
         "../lib/tactics/squad-abilities.rkt"
         "../lib/fairplay/camera-scheduler.rkt"
         (only-in "../lib/fairplay/fairplay-types.rkt" camera-bid-region-id)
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
                #:death-frame [death-frame #f] #:ordered [ordered 0]
                #:reload-target [target #f]
                #:attack-point [point #f]
                #:support [support 60.0] #:budget [budget 1])
  (define front (first (units 1 1 60.0 'marine 45.0 order)))
  (define army (append (list (if target
                                (hash-set* front 'engaged-target-tag target
                                           'order-target-id ordered
                                           'order-target-x (and point (car point))
                                           'order-target-y (and point (cdr point))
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
  (define model (make-opponent-world-model 'Zerg))
  (when death-frame
    (step-opponent-world-model! model (hasheq 'frame death-frame 'our-race 'Terran
                                              'enemy-race 'Zerg 'enemy-units enemy
                                              'dead-unit-tags '(999))))
  (define result
    (step-tactics-engine!
     (make-tactics-engine-state) fp model intent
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
    (define (attack-move target left [order 23])
      (orders 14 #:order order #:support 56.0 #:left left #:reload-target target
              #:attack-point '(65.0 . 80.0)))
    (check-equal? (attack-move 0 63.0) withdraw
                  "An attack-move can lose its target tag between volleys")
    (check-equal? (attack-move 0 63.0 3674) withdraw)
    (check-equal? (attack-move 0 63.0 16) all)
    (check-equal? (attack-move 150 63.0) all "Respect an explicit target on the other front")
    (check-equal? (attack-move 0 66.5) (reload 100 23 66.5))
    (check-equal? (reload 0) all "No target or attack point to protect")
    (check-equal? (reload 150) all "The engaged enemy is at the other front")
    (check-equal? (reload 999) all "Lost sight of the engaged enemy")
    (define (retarget frame ordered [gap 63.0])
      (orders 14 #:order 23 #:support 56.0 #:left gap #:reload-target 999
              #:ordered ordered #:death-frame frame))
    (check-equal? (retarget 3000 999) withdraw "A second target is in range on the kill frame")
    (check-equal? (retarget 3000 0) withdraw)
    (check-equal? (retarget 2996 999) all "No stale kill reports")
    (check-equal? (retarget 3000 150) all "Respect a different explicit target")
    (check-equal? (retarget 3000 999 66.5) (reload 999 23 66.5))
    (check-equal? (reload 100 23 66.5) '((batch-attack-pos 1 2 3 4 5 10 11 12 13 14))
                  "The target has left Marine range, so the group can join the other attack")
    (check-equal? (reload 100 16) all "A Move order will continue carrying the wing away"))
  (test-case "A routine regroup respects an attack-move during reload across races"
    (define (step unit race favorable? target)
      (define reg (make-squad-registry))
      (define sid 'reinforce-staging)
      (define sq (hash-ref (squad-registry-squads reg) sid))
      (define tags '(1 2 3 4 5))
      (define wing (delay favorable?))
      (for ([t tags]) (hash-set! (squad-registry-tag-owner reg) t sid))
      (hash-set! (squad-registry-tether-map reg) 0
                 (hasheq 'field-fights (hasheq sid (delay (for/hasheqv ([t tags]) (values t wing))))))
      (set-squad-record-state! sq 'regroup)
      (set-squad-record-anchor-x! sq 34.0)
      (set-squad-record-anchor-y! sq 130.0)
      (define allies
        (for/list ([u (units 5 1 45.0 unit 45.0 23)])
          (hash-set* u 'order-target-id target 'engaged-target-tag 0 'weapon-cooldown-frames 8.0
                     'order-target-x 48.0 'order-target-y 80.0)))
      (define fp (build-frame-perception 344 allies '() (units 1 100 48.0 'stalker 80.0)
                                         '() #:race race))
      (step-squad-micro!
       reg (make-squad-ability-state) fp
       (list (squad-view sid 'regroup tags #f 45.0 80.0 10.0 #f))
       (make-default-fairplay-tactical-budget
        #:frame 344 #:cam-x 34.0 #:cam-y 130.0 #:max-onscreen-batches 0 #:max-offscreen-batches 1)
       (make-order-ledger)))
    (for ([unit '(marine stalker hydralisk)] [race '(Terran Protoss Zerg)])
      (check-equal? (step unit race #t 0) '() (symbol->string unit))
      (check-true (pair? (step unit race #f 0)) "Allow withdrawal from a losing exchange")
      (check-true (pair? (step unit race #t 150)) "Respect an explicit order target")))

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
                         #:rally [rally 0]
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
             (fighters 1 13 'stalker 130.5 (if detached? 109.0 146.2) 80.0 80.0)
             (fighters rally 14 'stalker 130.5 109.0 80.0 80.0))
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
  (test-case "A free reinforcement group can rally without pulling the last group out of combat"
    (define main '(batch-attack-unit 1 2 3 4 5 6 7))
    (for ([survivors '((14 15) (14 15 16) (14 15 16 17))])
      (define (orders-for foes) (separate-orders 2 foes #:rally (length survivors)))
      (check-equal? (orders-for 1) (list main (cons 'batch-move survivors)))
      (for ([foes '(0 14)])
        (check-not-false (member (append '(batch-move 10 11 12 13) survivors)
                                 (orders-for foes))))))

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

;; The vanguard is fighting elsewhere. The three remaining groups
;; share one staging assignment and a single distant retreat anchor.
(define (reinforcement-returns foes)
  (define (group n tag x y sym health shields)
    (for/list ([u (in-list (units n tag x sym health))] [i (in-naturals)])
      (hash-set* u 'y (+ y (* 0.4 i)) 'shield shields 'max-shield shields)))
  (define fp
    (build-frame-perception
     320
     (append (group 7 1 78.5 89.0 'zealot 100.0 50.0)
             (group 4 10 130.5 145.0 'stalker 80.0 80.0)
             (group 4 20 36.5 25.0 'stalker 80.0 80.0)
             (group 4 30 142.5 61.0 'stalker 80.0 80.0))
     (group 1 90 33.5 138.5 'nexus 1000.0 1000.0)
     (append (group 2 100 81.5 89.0 'hydralisk 90.0 0.0)
             (group 1 110 134.0 145.0 'hydralisk 90.0 0.0)
             (group foes 120 40.0 25.0 'hydralisk 90.0 0.0)
             (group 1 150 146.0 61.0 'hydralisk 90.0 0.0))
     '() #:race 'Protoss #:supply-used 38 #:supply-cap 46))
  (define result
    (step-tactics-engine!
     (make-tactics-engine-state) fp (make-opponent-world-model 'Zerg)
     (make-default-macro-tactical-intent
      #:primary-objective-xy '(142.5 . 33.5) #:defend-bases-xy '((33.5 . 138.5)) #:harass-enabled? #f)
     (make-default-fairplay-tactical-budget
      #:frame 320 #:cam-x 33.5 #:cam-y 138.5 #:viewport-w +inf.0 #:viewport-h +inf.0
      #:focused-squad-id 'main-army #:max-onscreen-batches 8 #:max-offscreen-batches 0)))
  (define staging
    (findf (lambda (sv) (eq? (squad-view-id sv) 'reinforce-staging))
           (tactics-step-result-squad-views result)))
  (check-equal? (squad-view-state staging) 'retreat)
  (for/list ([b (in-list (tactics-step-result-command-batches result))]
             #:when (eq? (tactical-command-batch-squad-id b) 'reinforce-staging))
    (cons (tactical-command-batch-kind b) (sort (tactical-command-batch-unit-tags b) <))))

(module+ test
  (test-case "Only the outmatched Stalkers return while the other two groups fight"
    (check-equal? (reinforcement-returns 1) '())
    (check-equal? (reinforcement-returns 14) '((batch-move 20 21 22 23)))))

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
  (test-case "An ordinary retreat can leave a wing firing on its way home"
    (define (depart favorable? separate? [gap 6.5] #:other-gap [other-gap 4.0] #:global? [global? #f]
                    #:sid [sid 'reinforce-staging] #:latched? [latched? #f]
                    #:anchor [anchor #f] #:camera [camera #f] #:emergency? [emergency? #f]
                    #:crossing [crossing #f] #:report [report void]
                    #:lead [lead #f] #:previous [previous #f] #:wing [shooters #f])
      (define reg (make-squad-registry))
      (define sq (hash-ref (squad-registry-squads reg) sid))
      (when emergency?
        (hash-set! (squad-registry-visited-sweep-pads reg)
                   (cons 'early-wipe-disengage-until sid) 360))
      (define tags (if separate? '(1 2 3 4 5 10 11 12 13 14) '(1 2 3 4 5)))
      (define left (delay favorable?))
      (define right (delay #t))
      (for ([t tags]) (hash-set! (squad-registry-tag-owner reg) t sid))
      (hash-set! (squad-registry-tether-map reg) 0
                 (hasheq 'cohort-retreat-latched? latched?
                         'local-kill? (lambda (tag) (eqv? tag 999))
                         'cohort-retreat-sids (if latched? (list sid) '())
                         'field-fights (hasheq sid (delay (for/hasheqv ([t tags])
                                                          (values t (if (< t 10) left right)))))))
      (set-squad-record-state! sq 'retreat)
      (set-squad-record-anchor-x! sq (or anchor (if crossing 105.0 34.0)))
      (set-squad-record-anchor-y! sq (if (or anchor crossing) 80.0 130.0))
      (define wing (or shooters (units 5 1 45.0 'marine 45.0)))
      (define fp
        (build-frame-perception
         344 (append (if lead (cons lead (cdr wing)) wing)
                     (units (if separate? 5 0) 10 125.0 'marine 45.0))
         '() (append (or crossing (units 1 100 (+ 45.0 gap) 'stalker 80.0))
                     (units (if separate? 5 0) 110 (+ 125.0 other-gap) 'stalker 80.0))
         '() #:race 'Terran
         #:previous (and previous (build-frame-perception 340 '() '() previous '() #:race 'Terran))))
      (for/list ([b (in-list
                     (step-squad-micro!
                      reg (make-squad-ability-state) fp
                      (list (squad-view sid 'retreat tags #f (if separate? 85.0 45.0) 80.0 10.0 #f))
                      (make-default-fairplay-tactical-budget
                       #:viewport-w (if global? +inf.0 24.0) #:viewport-h (if global? +inf.0 18.0)
                       #:frame 344 #:cam-x (or camera 34.0) #:cam-y (if camera 80.0 130.0)
                       #:focused-squad-id sid
                       #:max-onscreen-batches (if camera 1 0) #:max-offscreen-batches (if camera 0 1))
                      (make-order-ledger)))])
        (report b)
        (cons (tactical-command-batch-kind b) (sort (tactical-command-batch-unit-tags b) <))))
    ;; The first Marine has acquired the pursuer just beyond range.
    ;; A Move here delays the entire line's opening volley.
    (define acquiring (hash-set (car (units 1 1 45.0 'marine 45.0 23)) 'engaged-target-tag 100))
    (define (withdraw old-x [lead acquiring] #:emergency? [emergency? #f])
      (depart #f #f #:camera 45.0 #:lead lead #:emergency? emergency?
              #:crossing (units 5 100 51.2 'marine 45.0)
              #:previous (and old-x (units 5 100 old-x 'marine 45.0))))
    (define leave '((batch-move 1 2 3 4 5)))
    (define (short-retreat #:winning? [winning? #t] #:other? [other? #t]
                           #:emergency? [emergency? #f] #:order [order 23]
                           #:gap [gap 4.0] #:target [target 100])
      (define shooters
        (for/list ([u (units 5 1 45.0 'roach 145.0 order)])
          (hash-set* u 'order-target-id target 'engaged-target-tag target
                     'weapon-cooldown-frames 12.0)))
      (depart winning? other? gap #:anchor 38.0 #:wing shooters #:emergency? emergency?))
    (check-equal? (short-retreat) '())
    (check-equal? (short-retreat #:winning? #f) leave)
    (check-equal? (short-retreat #:other? #f) leave)
    (check-equal? (short-retreat #:emergency? #t) '((batch-move 1 2 3 4 5 10 11 12 13 14)))
    (check-equal? (short-retreat #:target 110) leave)
    (check-equal? (short-retreat #:gap 8.0) leave)
    (check-equal? (short-retreat #:order 16) leave)
    (define (volley sym gap #:target [target 100] #:winning? [winning? #t]
                    #:emergency? [emergency? #f])
      (define shooters
        (for/list ([u (units 5 1 45.0 sym 80.0 23)])
          (hash-set* u 'order-target-id target 'engaged-target-tag target
                     'weapon-cooldown-frames 12.0)))
      (depart winning? #t gap #:camera 45.0 #:wing shooters #:emergency? emergency?
              #:crossing (units 1 100 (+ 45.0 gap) sym 80.0)))
    (for ([sym '(marine hydralisk)] [edge '(5.3 5.7)])
      (check-equal? (volley sym edge) '() "Keep firing across a camera handoff")
      (check-equal? (volley sym edge #:winning? #f) leave)
      (check-equal? (volley sym edge #:emergency? #t) leave)
      (check-equal? (volley sym edge #:target 110) leave)
      (check-equal? (volley sym edge #:target 999) '() "Retain fire through a confirmed kill")
      (check-equal? (volley sym edge #:target 999 #:winning? #f) leave)
      (check-equal? (volley sym edge #:target 999 #:emergency? #t) leave)
      (check-equal? (volley sym 3.0) leave "Still kite when the target stays in range"))
    (check-equal? (withdraw 51.7) '())
    (check-equal? (withdraw #f) leave)
    (check-equal? (withdraw 51.2) leave)
    (check-equal? (withdraw 50.7) leave)
    (check-equal? (withdraw 51.7 #f) leave)
    (check-equal? (withdraw 51.7 (hash-set acquiring 'weapon-cooldown-frames 10.0)) leave)
    (check-equal? (withdraw 51.7 (hash-set acquiring 'order-ability-id 16)) leave)
    (check-equal? (withdraw 51.7 (hash-set acquiring 'engaged-target-tag 999)) leave)
    (check-equal? (withdraw 51.7 #:emergency? #t) leave)
    ;; The other contact at x=125 pulls the army midpoint to x=85.
    ;; Only the left wing at x=45 needs to turn around the Stalkers.
    (for* ([sid '(main-army reinforce-staging)]
           [camera '(#f 45.0 135.5)]
           #:unless (and (eq? sid 'reinforce-staging) (equal? camera 135.5)))
      ;; Off camera the whole reinforcement group may still need a single
      ;; order. Only a group at one contact can take its local detour.
      (define split? (or (eq? sid 'main-army) (and camera #t)))
      (define (destination blockers)
        (define move #f)
        (check-equal? (depart #f split? #:other-gap 6.5
                              #:sid sid #:latched? #t
                              #:camera camera #:crossing blockers #:report (lambda (b) (set! move b)))
                      (if (and split? (eq? sid 'reinforce-staging) (null? blockers))
                          '((batch-move 1 2 3 4 5 10 11 12 13 14))
                          '((batch-move 1 2 3 4 5))))
        (cons (tactical-command-batch-target-x move) (tactical-command-batch-target-y move)))
      (define clear (destination '()))
      (define blocked (destination (units 4 100 50.0 'stalker 80.0)))
      ;; If the camera is on the other contact and it stays to fight,
      ;; use the anchor rather than that contact's projected step.
      (when (equal? camera 135.5)
        (check-equal? clear '(105.0 . 81.0)))
      (check-true (> (car clear) 45.0))
      (check-true (<= (car blocked) 45.0))
      (check-true (> (abs (- (cdr blocked) 80.0)) 1.0)))
    (check-equal? (depart #t #t) '((batch-attack-pos 1 2 3 4 5)))
    (check-equal? (depart #t #f) '((batch-move 1 2 3 4 5)))
    (check-equal? (depart #f #t) '((batch-move 1 2 3 4 5)))
    (check-equal? (depart #f #t #:other-gap 6.5) '((batch-move 1 2 3 4 5 10 11 12 13 14)))
    ;; The distant anchor puts the first step just beyond the camera's
    ;; vertical margin. The minimap must not add the other contact.
    (check-equal? (depart #f #t #:other-gap 6.5 #:camera 45.0 #:latched? #t) leave)
    (check-equal? (depart #f #t #:other-gap 6.5 #:camera 125.0 #:latched? #t)
                  '((batch-move 10 11 12 13 14)))
    ;; A forced evacuation still recalls both contacts. Use the common
    ;; anchor at (34,130) and not the visible contact's first step.
    (define emergency-click #f)
    (check-equal? (depart #f #t #:other-gap 6.5 #:camera 45.0 #:emergency? #t
                          #:report (lambda (b) (set! emergency-click b)))
                  '((batch-move 1 2 3 4 5 10 11 12 13 14)))
    (check-equal? (list (tactical-command-batch-target-x emergency-click)
                        (tactical-command-batch-target-y emergency-click))
                  '(33.0 129.0))
    ;; Even before either side fires, the cohort verdict covers several fights.
    (for ([camera '(#f 45.0)])
      (check-equal? (depart #f #t #:other-gap 6.5 #:sid 'main-army #:latched? #t
                            #:camera camera)
                    '((batch-move 1 2 3 4 5)))
      (check-equal? (depart #t #t #:other-gap 6.5 #:sid 'main-army #:emergency? #t
                            #:camera camera)
                    '((batch-move 1 2 3 4 5 10 11 12 13 14))))
    ;; A viewport step can only affect the visible group. Do not pull
    ;; it out of its fight or redirect a viewport click to the far side.
    (check-equal? (depart #f #t #:other-gap 6.5 #:sid 'main-army #:latched? #t
                          #:camera 125.0) '())
    (check-equal? (depart #t #t #:other-gap 6.5 #:sid 'main-army #:emergency? #t
                          #:camera 125.0) '((batch-move 10 11 12 13 14)))
    (check-equal? (depart #t #t #:other-gap 6.5 #:sid 'main-army) '())
    (check-equal? (depart #t #f #:sid 'main-army #:latched? #t)
                  '((batch-move 1 2 3 4 5)))
    ;; With unrestricted selection, the staging anchor is on screen even
    ;; when both reinforcement groups are in separate remote battles.
    (define (global-depart favorable? #:emergency? [emergency? #f] #:split? [split? #t])
      (depart favorable? split? #:camera 34.0 #:global? #t #:other-gap 6.5
              #:emergency? emergency?))
    (check-equal? (global-depart #t) '())
    (check-equal? (global-depart #f) leave)
    (check-equal? (global-depart #t #:split? #f) leave)
    (check-equal? (global-depart #t #:emergency? #t) '((batch-move 1 2 3 4 5 10 11 12 13 14)))
    (parameterize ([current-separate-retreats? #t])
      (check-equal? (depart #f #t #:other-gap 6.5) '((batch-move 1 2 3 4 5)))
      (check-equal? (depart #t #t #:other-gap 6.5) '())
      (check-equal? (depart #t #f) '((batch-move 1 2 3 4 5))))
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
               (define members (append-map field-camera-bid-unit-tags (filter field-camera-bid? bids)))
               (check-equal? (sort members <) '(11 12 13 14 15 16 17 30 31 32 33 34 35))
               (for ([frame (in-range 336 481 4)])
                 (step-camera-scheduler! sched profile frame bids)
                 (when (camera-scheduler-fixation-ready? sched profile frame)
                   (for ([site '((36 26) (132 146) (73 93))])
                     (when (and (<= (abs (- (car site) (camera-scheduler-cam-x sched))) 12)
                                (<= (abs (- (cadr site) (camera-scheduler-cam-y sched))) 9))
                       (hash-set! seen site #t)))))))
    (check-equal? (hash-count seen) 3))

  (test-case "Waiting follows the surviving units when the primary camera view changes"
    (define profile (make-pro-fairplay-profile 'Terran))
    (define (choose old-id new-id tags #:reset? [reset? #f] #:skip? [skip? #f])
      (define sched (make-camera-scheduler #:initial-x 32.0 #:initial-y 32.0))
      (define (wing id x tags salience)
        (salience-req->camera-bid (field-camera-request id x 32.0 salience #t 28 tags)))
      (define hold (salience-req->camera-bid (camera-salience-request 'home-defense 32.0 32.0 1.14 #t 28)))
      (step-camera-scheduler! sched profile 100 (list hold (wing old-id 80.0 '(1 2 3) 1.08)))
      (when reset? (reset-camera-scheduler! sched))
      (when skip? (step-camera-scheduler! sched profile 112 (list hold)))
      (step-camera-scheduler! sched profile 152
                              (list (wing new-id 80.0 tags 1.08)
                                    (wing 'other 135.0 '(10 11) 1.14)))
      (camera-scheduler-focused-region-id sched))
    (check-equal? (current-field-scheduling) 'handoff)
    (parameterize ([current-field-scheduling 'region])
      (check-equal? (choose 'reinforce-staging 'field-2 '(2 3 4)) 'other))
    (for ([policy '(units handoff)])
      (parameterize ([current-field-scheduling policy])
        (check-equal? (choose 'main-army 'field-2 '(2 3 4)) 'field-2)
        (check-equal? (choose 'field-1 'main-army '(2 3 4)) 'main-army)))
    (parameterize ([current-field-scheduling 'handoff])
      (check-equal? (choose 'reinforce-staging 'field-2 '(2 3 4)) 'field-2)
      (check-equal? (choose 'field-1 'reinforce-staging '(2 3 4)) 'reinforce-staging)
      (check-equal? (choose 'reinforce-staging 'reinforce-staging '(4 5 6)) 'other)
      (check-equal? (choose 'field-1 'field-1 '(1 2) #:reset? #t) 'other)
      (check-equal? (choose 'field-1 'field-1 '(1 2) #:skip? #t) 'other)))

  (test-case "A completed field visit can yield to the next fight without a crisis override"
    (define profile (make-pro-fairplay-profile 'Terran #:min-crisis-dwell-loops 28))
    (define here (field-camera-bid 'field-1 80.0 32.0 1.08 #t 28 '(1 2)))
    (define next (field-camera-bid 'field-3 135.0 32.0 1.24 #t 28 '(3 4)))
    (define (visit #:pending? [pending? #f] #:ready? [ready? #t] #:jump [jump 108]
                   #:orders [orders '()])
      (define sched (make-camera-scheduler #:initial-x 32.0 #:initial-y 32.0))
      (step-camera-scheduler! sched profile 100 (list here))
      (check-equal? (camera-scheduler-focused-region-id sched) 'field-1)
      (camera-scheduler-notify-screen-status! sched 104 #:fixated? ready?
                                              #:has-pending-onscreen-work? pending?
                                              #:did-onscreen-work? ready?)
      (step-camera-scheduler! sched profile jump (append (list here next) orders)
                              #:viewport-orders orders)
      (camera-scheduler-focused-region-id sched))
    (check-equal? (visit) 'field-3)
    (parameterize ([current-field-scheduling 'region])
      (check-equal? (visit) 'field-1))
    (parameterize ([current-field-scheduling 'units])
      (check-equal? (visit) 'field-1))
    (parameterize ([current-field-scheduling 'handoff])
      (check-equal? (visit) 'field-3)
      (check-equal? (visit #:pending? #t) 'field-1)
      (define shot (salience-req->camera-bid (camera-salience-request 'main-army 84.0 32.0 0.62 #f 24)))
      (check-equal? (visit #:orders (list shot)) 'field-1)
      (check-equal? (visit #:orders (list next)) 'field-3)
      (check-equal? (visit #:ready? #f) 'field-1)
      (check-equal? (visit #:jump 107) 'field-1)))

  (test-case "A camera visit elsewhere lets one marching wing fire on a repeat regroup"
    (define rally '(39.0 . 135.0))
    (define move (list (list 'batch-move '(30 31 32 33 34 35) rally)))
    (check-equal? (regroup rally) (list (list 'batch-attack-pos '(30 31 32 33 34 35) rally)))
    (check-equal? (regroup #f) '())
    (check-equal? (regroup '(142.5 . 33.5)) move)
    (check-equal? (regroup rally #:cooldown 9.0) move)
    (check-equal? (regroup rally #:gap 10.0) move)
    (check-equal? (regroup rally #:foes 14) move)))

(define (escort-orders #:gap [gap 6.7] #:commit? [commit? #t] #:cooldown [cd 0.0]
                       #:withdraw? [withdraw? #f] #:camera [camera 48.0]
                       #:mode [mode 'regroup] #:army-x [army-x 120.0]
                       #:evacuate? [evacuate? #f] #:kind [kind 'batch-attack-unit]
                       #:air [air 'banshee] #:cloak [cloak 0] #:other-x [other-x #f])
  (define sid 'reinforce-staging)
  (define reg (make-squad-registry))
  (define sq (hash-ref (squad-registry-squads reg) sid))
  (define tags '(1 2 3 4 5 6 10 11 12 13 14))
  (define left (delay commit?))
  (define right (delay #f))
  (for ([t tags]) (hash-set! (squad-registry-tag-owner reg) t sid))
  (hash-set! (squad-registry-tag-owner reg) 20 'main-army)
  (when evacuate?
    (hash-set! (squad-registry-visited-sweep-pads reg)
               (cons 'early-wipe-disengage-until sid) 360))
  (hash-set! (squad-registry-tether-map reg) 0
             (hasheq 'cohort-retreat-latched? (eq? mode 'retreat)
                     'cohort-retreat-sids (cond [withdraw? (list sid)]
                                                [(eq? mode 'retreat) '(main-army)]
                                                [else '()])
                     'field-fights (hasheq sid (delay (for/hasheqv ([t tags])
                                                      (values t (if (< t 10) left right)))))))
  (set-squad-record-state! sq mode)
  (set-squad-record-anchor-x! sq 45.0)
  (set-squad-record-anchor-y! sq 74.0)
  (define fp
    (build-frame-perception
     344 (append (for/list ([u (units 5 1 45.0 'marine 45.0)])
                   (hash-set u 'weapon-cooldown-frames cd))
                 (units 1 6 43.0 'siege-tank 175.0)
                 (units 5 10 112.0 'marine 45.0)
                 (units 1 20 army-x 'marine 45.0))
     '() (append (list (hash-set* (car (units 1 100 (+ 45.0 gap) air 140.0))
                                  'flying? #t 'cloak cloak))
                 (if other-x (units 1 101 other-x 'marine 45.0) '())
                 (units 5 110 116.0 'marine 45.0))
     '() #:race 'Terran))
  (for/list ([b (in-list
                 (step-squad-micro!
                  reg (make-squad-ability-state) fp
                  (list (squad-view sid mode tags #f 76.0 80.0 10.0 #f))
                  (make-default-fairplay-tactical-budget
                   #:frame 344 #:cam-x camera #:cam-y 80.0 #:focused-squad-id sid
                   #:max-onscreen-batches 1 #:max-offscreen-batches 0)
                  (make-order-ledger)))]
             #:when (eq? (tactical-command-batch-kind b) kind))
    (cons (tactical-command-batch-target-tag b) (sort (tactical-command-batch-unit-tags b) <))))

(module+ verification (provide escort-orders))

(module+ test
  (test-case "Only the assigned wall guard needs the periodic door check"
    (define (visit? frame door [order 0])
      (define fp (build-frame-perception frame (units 1 157 45.0 'zealot 100.0 order)
                                         '() '() '() #:race 'Protoss))
      (define guard (squad-view 'home-defense 'stage '(157) #f 45.0 80.0 2.0 #f))
      (for/or ([r (compute-squad-camera-requests fp (list guard) #f
                                                #:nav-meta (hasheq 'choke-door-tag door))])
        (eq? (camera-salience-request-squad-id r) 'home-defense)))
    (check-false (visit? 440 #f))
    (check-false (visit? 444 158))
    (check-true (visit? 448 157))
    (check-false (visit? 452 157))
    (check-true (visit? 540 157))
    (check-false (visit? 632 157 18)))

  (test-case "An escort can close a short gap during a rally or a separate withdrawal"
    (define issue escort-orders)
    (check-equal? (issue) '((100 1 2 3 4 5)))
    (check-equal? (issue #:mode 'retreat) '((100 1 2 3 4 5)))
    (check-equal? (issue #:mode 'retreat #:army-x 49.0) '())
    (check-equal? (issue #:mode 'retreat #:withdraw? #t) '())
    (check-equal? (issue #:mode 'retreat #:evacuate? #t) '())
    (check-equal? (issue #:mode 'retreat #:commit? #f) '())
    (define leave '((1 2 3 4 5 6)))
    (check-equal? (map cdr (issue #:mode 'retreat #:evacuate? #t #:kind 'batch-move)) leave)
    (check-equal? (map cdr (issue #:mode 'retreat #:army-x 49.0 #:kind 'batch-move)) leave)
    (check-equal? (issue #:mode 'retreat #:gap 9.0) '())
    (check-equal? (issue #:mode 'retreat #:other-x 54.0) '())
    (check-equal? (issue #:gap 9.0) '())
    (check-equal? (issue #:commit? #f) '())
    (check-equal? (issue #:withdraw? #t) '())
    (check-equal? (issue #:cooldown 12.0) '())
    (check-equal? (issue #:air 'overlord) '())
    (check-equal? (issue #:camera 36.0) '())
    (check-equal? (issue #:cloak 1) '())
    (check-equal? (issue #:other-x 49.0) '()))

  (test-case "A routine rally through a firing line lets the deploying tank's escort shoot"
    (define (orders #:enemy [x 50.0] #:order [mode 388] #:state [state 'regroup]
                    #:second-tank? [second? #f] #:escort [escort 16]
                    #:previous-x [old-x #f] #:elapsed [elapsed 4] #:rally [rally 150.0]
                    #:home? [home? #f] #:gun-x [gun-x #f] #:packing? [packing? #f]
                    #:single? [single? #f] #:report [report void] #:held [held #f]
                    #:unit [unit 'marine] #:foes [foes 5] #:crossing [crossing #f])
      (define sid 'reinforce-staging)
      (define reg (make-squad-registry))
      (define sq (hash-ref (squad-registry-squads reg) sid))
      (define tags '(1 2 3 4 5 6 10 11 12 13 14))
      (define left (delay #f))
      (define right (delay #f))
      (for ([t tags]) (hash-set! (squad-registry-tag-owner reg) t sid))
      (hash-set! (squad-registry-tether-map reg) 0
                 (hasheq 'field-fights
                         (hasheq sid (delay (for/hasheqv ([t tags] #:when (or (not single?) (< t 10)))
                                              (values t (if (< t 10) left right)))))))
      (set-squad-record-state! sq state)
      (set-squad-record-anchor-x! sq rally)
      (set-squad-record-anchor-y! sq 81.0)
      (define abilities (make-squad-ability-state))
      ;; One hotkey attempt eight loops ago. Only the observation can
      ;; establish that the tank is actually deploying.
      (hash-set! (squad-ability-state-mode-last-frame-ht abilities) 6 336)
      (when second? (hash-set! (squad-ability-state-mode-last-frame-ht abilities) 14 336))
      (define ledger (make-order-ledger))
      (when held
        (for ([t '(1 2 3 4 5 6)])
          (order-ledger-record-issued! ledger t 'hold-position 'hold-position #:frame (- 344 held))))
      (define fp
        (build-frame-perception
         344 (append (units 5 1 45.0 'marine 45.0 escort)
                     (if gun-x (units 1 6 45.0 'marine 45.0 escort)
                         (units 1 6 43.0 'siege-tank 175.0 mode))
                     (if gun-x (units 1 20 gun-x 'siege-tank-sieged 175.0 (if packing? 390 0)) '())
                     (units 4 10 112.0 'marine 45.0 16)
                     (if second? (units 1 14 110.0 'siege-tank 175.0 388)
                         (units 1 14 112.0 'marine 45.0 16)))
         (if home? (units 1 200 39.0 'command-center 1500.0) '())
         (append (units foes 100 x unit 45.0)
                     (units 5 110 116.0 'marine 45.0))
         '() #:race 'Terran
         #:previous (and old-x
                         (build-frame-perception
                          (- 344 elapsed) '() '() (units foes 100 old-x 'marine 45.0)
                          '() #:race 'Terran))))
      (when crossing
        ;; Keep the two known selections but use the registry's real
        ;; engagement forecast with the current visible opposition.
        (define source (make-squad-registry))
        (define-values (_views _n _b)
          (step-squad-registry! source fp (make-opponent-world-model 'Terran)
                                (make-default-macro-tactical-intent)))
        (define assess (hash-ref (hash-ref (squad-registry-tether-map source) 0) 'unsafe-crossing?))
        (hash-update! (squad-registry-tether-map reg) 0
                      (lambda (meta)
                        (hash-set meta 'unsafe-crossing?
                                  (lambda (tags x y)
                                    (crossing (sort tags <))
                                    (assess tags x y))))))
      (for/list ([b (in-list
                     (step-squad-micro!
                      reg abilities fp
                      (list (squad-view sid state tags #f 76.0 80.0 10.0 #f))
                      (make-default-fairplay-tactical-budget
                       #:frame 344 #:cam-x 34.0 #:cam-y 130.0 #:focused-squad-id sid
                       #:max-onscreen-batches 0 #:max-offscreen-batches 1)
                      ledger))])
        (report b)
        (cons (tactical-command-batch-kind b) (sort (tactical-command-batch-unit-tags b) <))))
    (check-equal? (orders) '((batch-attack-pos 1 2 3 4 5 6)))
    ;; One minimap click can cover both deployments, or just the second.
    (check-equal? (orders #:second-tank? #t)
                  '((batch-attack-pos 1 2 3 4 5 6 10 11 12 13 14)))
    (check-equal? (orders #:second-tank? #t #:enemy 40.0)
                  '((batch-attack-pos 10 11 12 13 14)))
    (define move '((batch-move 1 2 3 4 5 6 10 11 12 13 14)))
    ;; A deployed tank is outside the moving selection. The first wing
    ;; sees the pursuers before its own rifles can reach them.
    (define screen '((batch-attack-pos 1 2 3 4 5 6)))
    (define (target b)
      (cons (tactical-command-batch-target-x b) (tactical-command-batch-target-y b)))
    (define waypoint #f)
    (check-equal? (orders #:gun-x 25.0 #:enemy 54.0
                          #:report (lambda (b) (set! waypoint (target b)))) move)
    (for ([single? '(#f #t)])
      (check-equal? (orders #:gun-x 40.0 #:enemy 54.0 #:single? single?
                            #:report (lambda (b) (check-equal? (target b) waypoint))) screen))
    (check-equal? (orders #:gun-x 40.0 #:enemy 54.0 #:packing? #t) move)
    (check-equal? (orders #:gun-x 40.0 #:enemy 36.0) move)
    (check-equal? (orders #:gun-x 40.0 #:enemy 54.0 #:state 'retreat) move)
    (check-equal? (orders #:gun-x 40.0 #:enemy 54.0 #:escort 0) move)
    ;; Wait only outside tank range. An incoming enemy can cross the
    ;; gun's range before the escort gets its own first shot.
    (check-equal? (orders #:gun-x 40.0 #:enemy 56.0
                          #:report (lambda (b)
                                     (check-equal? (target b) '(#f . #f))
                                     (check-true (assert-disjoint-squad-commands! #f (list b)))))
                  '((batch-hold 1 2 3 4 5 6)))
    (define remote-only '((batch-move 10 11 12 13 14)))
    (check-equal? (orders #:gun-x 40.0 #:enemy 56.0 #:escort 18 #:held 80) remote-only)
    (check-equal? (orders #:gun-x 35.0 #:enemy 52.0 #:unit 'stalker) screen)
    (check-equal? (orders #:gun-x 35.0 #:enemy 52.0 #:unit 'stalker #:escort 18 #:held 80) move)
    (check-equal? (orders #:gun-x 40.0 #:enemy 53.0 #:previous-x 53.5 #:escort 18 #:held 152) remote-only)
    (check-equal? (orders #:gun-x 40.0 #:enemy 56.0 #:previous-x 55.5 #:escort 18 #:held 80) move)
    (check-equal? (orders #:gun-x 40.0 #:enemy 56.0 #:escort 18 #:held 300) move)
    (define checked '())
    (define (record tags) (set! checked (cons tags checked)))
    (define (expired foes #:rally [rally 150.0] #:state [state 'regroup]
                     #:previous [prior #f] #:packing? [packing? #f])
      (orders #:gun-x 40.0 #:enemy 56.0 #:escort 18 #:held 300
              #:rally rally #:state state #:previous-x prior #:packing? packing?
              #:foes foes #:crossing record))
    (check-equal? (expired 9) remote-only)
    (check-equal? (expired 2) move)
    (check-equal? (expired 9 #:state 'retreat) move)
    (check-equal? (expired 9 #:packing? #t) move)
    (check-equal? (expired 9 #:previous 55.5) move)
    (check-equal? (expired 9 #:rally 12.0) move)
    (check-equal? checked '((1 2 3 4 5 6) (1 2 3 4 5 6))
                  "One assessment per exposed wing. Other fronts cannot lend fighters.")
    (check-equal? (orders #:gun-x 40.0 #:enemy 53.0 #:escort 18 #:held 300 #:previous-x 53.5) remote-only)
    (check-equal? (orders #:gun-x 40.0 #:enemy 53.0 #:escort 18 #:held 300 #:previous-x 53.0) move)
    (check-equal? (orders #:gun-x 40.0 #:enemy 53.0 #:escort 18 #:held 300 #:previous-x 53.5 #:elapsed 20) move)
    (check-equal? (orders #:gun-x 40.0 #:enemy 56.0 #:escort 18 #:held 80 #:packing? #t) move)
    (check-equal? (orders #:gun-x 40.0 #:enemy 56.0 #:escort 18 #:held 80 #:state 'retreat) move)
    (check-equal? (orders #:gun-x 40.0 #:enemy 56.0 #:escort 18) move)
    (for ([bad (list (tactical-command-batch 'main-army 'control-group #f 'batch-hold 'hold-position '(1) 0 5.0 2.0 #f)
                     (tactical-command-batch 'main-army 'control-group #f 'batch-hold 'hold-position '(1) 9 #f #f #f)
                     (tactical-command-batch 'main-army 'viewport-box #f 'batch-hold 'hold-position '(1) 0 #f #f #f))])
      (check-exn exn:fail? (lambda () (assert-disjoint-squad-commands! #f (list bad)))))
    (check-equal? (orders #:order 16) move)
    ;; A routine rally through the enemy must not cancel an existing
    ;; volley. A retreat or a route away from the enemy still takes it.
    (check-equal? (orders #:escort 23 #:order 23) '((batch-move 10 11 12 13 14)))
    (check-equal? (orders #:escort 23 #:order 23 #:enemy 40.0) move)
    (check-equal? (orders #:escort 23 #:order 23 #:enemy 57.0) move)
    (check-equal? (orders #:escort 23 #:order 23 #:state 'retreat) move)
    (define (waiting old-x [elapsed 4])
      (orders #:escort 0 #:order 0 #:enemy 51.6 #:previous-x old-x #:elapsed elapsed))
    (check-equal? (waiting 52.2) '((batch-move 10 11 12 13 14)))
    (check-equal? (waiting 51.1) move)
    (check-equal? (waiting 51.6) move)
    (check-equal? (waiting 52.2 20) move)
    (check-equal? (waiting #f) move)
    (check-equal? (orders #:escort 0 #:order 0 #:enemy 51.6 #:previous-x 52.2 #:rally 69.0)
                  '((batch-move 10 11 12 13 14)))
    ;; At home the short waypoint stays in place. In the field, the
    ;; muster guard moves that same waypoint away from the enemy.
    (check-equal? (orders #:escort 0 #:order 0 #:enemy 51.6 #:previous-x 52.2
                          #:rally 48.0 #:home? #t) move)
    (check-equal? (orders #:escort 0 #:order 0 #:enemy 51.6 #:previous-x 52.2 #:rally 48.0)
                  '((batch-move 10 11 12 13 14)))
    (check-equal? (orders #:escort 0 #:order 0 #:enemy 51.6 #:previous-x 51.1 #:rally 69.0) move)
    (check-equal? (orders #:enemy 40.0) move)
    (check-equal? (orders #:enemy 54.0) move)
    (check-equal? (orders #:state 'retreat) move))

  (test-case "A marching wing can return fire at the same rally point with the camera at home"
    (define rally '(39.0 . 135.0))
    (define main '(batch-move (1 2 3 4 5 6 7 8 9 10) (39.0 . 135.0)))
    (define move (list main (list 'batch-move '(30 31 32 33 34 35) rally)))
    (define (march #:target [target rally] #:gap [gap 6.0] #:foes [foes 4] #:cooldown [cd 0.0])
      (regroup target #:offscreen? #t #:gap gap #:foes foes #:cooldown cd))
    (check-equal? (march)
                  (list main (list 'batch-attack-pos '(30 31 32 33 34 35) rally)))
    (check-equal? (march #:gap 10.0) move)
    (check-equal? (march #:foes 14) move)
    (check-equal? (march #:cooldown 9.0) move)
    (check-equal? (march #:target '(142.5 . 33.5)) move))

  (test-case "An idle wing about to enter range can shoot while regrouping off camera"
    (define (depart gap foes)
      (regroup #f #:gap gap #:foes foes #:offscreen? #t))
    (define main '(batch-move (1 2 3 4 5 6 7 8 9 10) (39.0 . 135.0)))
    (define regroup-both (list main '(batch-move (30 31 32 33 34 35) (39.0 . 135.0))))
    (check-equal? (depart 7.5 2)
                  (list main '(batch-attack-pos (30 31 32 33 34 35) (39.0 . 135.0))))
    (check-equal? (depart 10.0 2) regroup-both)
    (check-equal? (depart 7.5 14) regroup-both)))

(module+ test
  (test-case "Sustained field rotation leaves jump budget for a new emergency"
    (define profile (make-pro-fairplay-profile 'Terran))
    (define start 4000)
    (define end (+ start (* 3 1344)))
    (define (longest-gap frames)
      (apply max (map - (append frames (list end)) (cons start frames))))
    (for* ([n '(2 3 4 5)] [pending? '(#f #t)] [first-salience '(1.08 1.14)])
      (define sched (make-camera-scheduler #:initial-x 32.0 #:initial-y 32.0))
      (define bids
        (for/list ([i (in-range n)])
          (field-camera-bid (string->symbol (format "field-~a" i)) (+ 32.0 (* i 30)) 32.0
                            (if (zero? i) first-salience 1.08) #t 28 (list i))))
      (define visits
        (for/list ([frame (in-range start end 4)]
                   #:do [(define moved? (step-camera-scheduler! sched profile frame bids))
                         (define ready? (camera-scheduler-fixation-ready? sched profile frame))
                         (camera-scheduler-notify-screen-status!
                          sched frame #:fixated? ready? #:did-onscreen-work? ready?
                          #:has-pending-onscreen-work? pending?)]
                   #:when moved?)
          (cons frame (camera-scheduler-focused-region-id sched))))
      (define label (format "~a fields, pending ~a, priority ~a" n pending? first-salience))
      ;; The slowest two-field handoff needs 40 loops to clear hysteresis.
      (check-true (<= (longest-gap (map car visits)) 40) label)
      (check-true (<= (camera-scheduler-spm-peak sched) 58) label)
      (for ([bid (in-list bids)])
        (define times
          (for/list ([v (in-list visits)] #:when (eq? (cdr v) (camera-bid-region-id bid)))
            (car v)))
        (check-true (<= (longest-gap times) (* n 40)) label))
      (step-camera-scheduler! sched profile (+ end 28)
                              (list (field-camera-bid 'home-defense 32.0 112.0 1.2 #t 28 '(6))))
      (check-equal? (camera-scheduler-focused-region-id sched) 'home-defense label)))

  (test-case "A burst of emergency jumps cannot leave a field repaying the entire burst"
    (define sched (make-camera-scheduler #:initial-x 32.0 #:initial-y 32.0))
    (define profile (make-pro-fairplay-profile 'Terran))
    (define (bid id x) (field-camera-bid id x 32.0 1.08 #t 8 (list x)))
    (for ([frame (in-range 4000 4192 8)] [i (in-naturals)])
      (define x (if (even? i) 112.0 32.0))
      (step-camera-scheduler! sched profile frame (list (bid 'home-defense x)))
      (check-equal? (camera-scheduler-cam-x sched) x)
      (camera-scheduler-notify-screen-status! sched (+ frame 4) #:fixated? #t))
    (define fields (list (bid 'field-1 32.0) (bid 'field-2 112.0)))
    (for ([frame (in-range 4188 4216 4)])
      (step-camera-scheduler! sched profile frame fields))
    (check-equal? (camera-scheduler-focused-region-id sched) 'field-2)))
