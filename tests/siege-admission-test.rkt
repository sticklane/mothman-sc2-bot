#lang racket/base

(require rackunit racket/list
         "../lib/perception/frame-perception.rkt"
         "../lib/tactics/tactics-types.rkt"
         "../lib/tactics/squad-abilities.rkt"
         "../lib/tactics/order-ledger.rkt"
         (prefix-in fp: "../lib/fairplay/human-attention-controller.rkt"))

(define (unit tag type x y)
  (hasheq 'id tag 'tag tag 'type type 'x x 'y y 'hp 100.0 'max-hp 100.0
          'health 100.0 'display-type 1 'build-progress 1.0))

(define (scene tick)
  (build-frame-perception
   tick (list (unit 1 'siege-tank 90.0 89.0) (unit 2 'siege-tank 90.0 91.0))
   '() (list (unit 3 'marauder 100.0 90.0)) '() #:race 'Terran))

(define (plan state pending tick visible?)
  (define-values (batches _)
    (parameterize ([current-siege-requests pending])
      (step-squad-abilities!
       state (scene tick) (squad-view 'main-army 'commit '(1 2) #f 90.0 90.0 6.0 #f)
       (make-default-fairplay-tactical-budget
        #:frame tick #:cam-x (if visible? 90.0 25.0) #:cam-y (if visible? 90.0 25.0)
        #:camera-fixated? #t #:max-onscreen-batches 3 #:max-offscreen-batches 4)
       (make-order-ledger) #:max-batches 3 #:max-offscreen-batches 4)))
  (filter (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'siege-mode)) batches))

(define (actors batches)
  (sort (append-map tactical-command-batch-unit-tags batches) <))

(test-case "Only the hotkeyed Tank starts its dwell when the controller splits a pair"
  (define ctrl (fp:make-human-attention-controller
                #:initial-cam-x 25.0 #:initial-cam-y 25.0
                #:profile (fp:make-pro-fairplay-profile 'Terran)))
  (fp:attention-controller-bind-control-group! ctrl 1 '(1))
  (define state (make-squad-ability-state))
  (define modes (squad-ability-state-mode-last-frame-ht state))
  (define pending (make-hasheqv))
  (define batches (plan state pending 140 #f))
  (check-equal? (actors batches) '(1 2))
  (define out (fp:step-human-attention-controller!
               ctrl (scene 140) 140 (map fp:tactical-batch->intent-cmd batches)))
  (define sent (fp:fairplay-step-result-emitted-cmd-sigs out))
  (check-true (hash-has-key? sent '(1 . 388)))
  (check-false (hash-has-key? sent '(2 . 388)))
  (settle-siege-requests! pending modes 140 sent)
  (check-equal? (hash-ref modes 1) 140)
  (check-equal? (hash-ref modes '(1 . offscreen-siege-try)) 140)
  (check-false (hash-has-key? modes 2))
  (check-false (hash-has-key? modes '(2 . offscreen-siege-try)))
  (check-equal? (actors (plan state pending 144 #t)) '(2))
  (settle-siege-requests! pending modes 144 (hash '(2 . 388) #t))
  (check-equal? (hash-ref modes 2) 144)
  (check-false (hash-has-key? modes '(2 . offscreen-siege-try)))
  (check-equal? (plan state pending 148 #f) '())
  (check-equal? (actors (plan state pending 176 #f)) '(1)))

(test-case "Another actor or ability cannot start a deployment timer"
  (for ([visible? '(#t #f)])
    (define state (make-squad-ability-state))
    (define modes (squad-ability-state-mode-last-frame-ht state))
    (define pending (make-hasheqv))
    (hash-set! modes 1 40)
    (check-equal? (actors (plan state pending 140 visible?)) '(1 2))
    (settle-siege-requests! pending modes 140 (hash '(1 . 16) #t '(2 . 390) #t '(3 . 388) #t))
    (check-true (hash-empty? pending))
    (check-equal? (hash-ref modes 1) 40)
    (check-false (hash-has-key? modes 2))
    (check-false (hash-has-key? modes 3))
    (check-equal? (actors (plan state pending 144 (not visible?))) '(1 2))))

(test-case "A Tank omitted from an Unsiege selection can retry on the next tick"
  (define ctrl (fp:make-human-attention-controller
                #:initial-cam-x 25.0 #:initial-cam-y 25.0
                #:profile (fp:make-pro-fairplay-profile 'Terran)))
  (fp:attention-controller-bind-control-group! ctrl 1 '(1))
  (define state (make-squad-ability-state))
  (define modes (squad-ability-state-mode-last-frame-ht state))
  (define pending (make-hasheqv))
  (define (retreat tick)
    (define fp
      (build-frame-perception
       tick (list (unit 1 'siege-tank-sieged 90.0 89.0)
                  (unit 2 'siege-tank-sieged 90.0 91.0))
       '() '() '() #:race 'Terran))
    (define-values (batches _)
      (parameterize ([current-siege-requests pending])
        (step-squad-abilities!
         state fp (squad-view 'main-army 'retreat '(1 2) #f 90.0 90.0 6.0 #f)
         (make-default-fairplay-tactical-budget
          #:frame tick #:cam-x 25.0 #:cam-y 25.0 #:camera-fixated? #t
          #:max-onscreen-batches 3 #:max-offscreen-batches 4)
         (make-order-ledger) #:max-batches 3 #:max-offscreen-batches 4)))
    (values fp (filter (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'unsiege)) batches)))
  (define-values (fp batches) (retreat 140))
  (check-equal? (actors batches) '(1 2))
  (define sent
    (fp:fairplay-step-result-emitted-cmd-sigs
     (fp:step-human-attention-controller! ctrl fp 140 (map fp:tactical-batch->intent-cmd batches))))
  (check-true (hash-has-key? sent '(1 . 390)))
  (check-false (hash-has-key? sent '(2 . 390)))
  (settle-siege-requests! pending modes 140 sent)
  (check-equal? (hash-ref modes '(1 . offscreen-unroot-try)) 140)
  (define-values (_ next) (retreat 144))
  (check-equal? (actors next) '(2))
  (settle-siege-requests! pending modes 144 (hash '(2 . 388) #t))
  (check-false (hash-has-key? modes '(2 . offscreen-unroot-try)))
  (define-values (_later retry) (retreat 156))
  (check-equal? (actors retry) '(1 2)))

(test-case "Losing the camera during a firefight preserves covering fire"
  (define state (make-squad-ability-state))
  (define (withdraw tick foes [visible? #f] #:visiting [visiting #f] #:main [main 'retreat])
    (define owner (squad-view 'main-army main '(1) #f 90.0 90.0 6.0 #f))
    (define focus
      (if visiting (squad-view 'reinforce-staging visiting '(10) #f 25.0 25.0 6.0 #f) owner))
    (define fp
      (build-frame-perception
       tick (list (unit 1 'siege-tank-sieged 90.0 90.0) (unit 10 'marine 25.0 25.0))
       '() foes '() #:race 'Terran))
    (define cam (if visible? 90.0 25.0))
    (define-values (batches _)
      (parameterize ([current-siege-requests (make-hasheqv)])
        (step-squad-abilities!
         state fp focus
         (make-default-fairplay-tactical-budget
          #:frame tick #:cam-x cam #:cam-y cam #:camera-fixated? #t
          #:max-onscreen-batches 3 #:max-offscreen-batches 4)
         (make-order-ledger) #:max-batches 3 #:max-offscreen-batches 4
         #:main-squad-view owner
         #:owner-lookup (lambda (tag) (if (= tag 1) 'main-army 'reinforce-staging)))))
    (actors (filter (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'unsiege)) batches)))
  (define enemy (unit 2 'siege-tank-sieged 102.0 90.0))
  (check-equal? (withdraw 140 (list enemy) #t) '())
  (check-equal? (withdraw 144 (list enemy)) '())
  (check-equal? (withdraw 148 (list (unit 3 'marine 95.5 90.0))) '())
  (check-equal? (withdraw 152 (list (unit 3 'marine 98.0 90.0))) '(1))
  (check-equal? (withdraw 156 (list (hash-set enemy 'display-type 2))) '(1))
  (check-equal? (withdraw 160 (list (hash-set enemy 'cloak 1))) '(1))
  (check-equal? (withdraw 164 (list (unit 4 'banshee 94.0 90.0))) '(1))
  (define close (unit 5 'marine 91.0 90.0))
  (check-equal? (withdraw 168 (list enemy close)) '())
  (check-equal? (withdraw 172 (list close)) '(1))
  (check-equal? (withdraw 176 (list (unit 6 'zergling 91.0 90.0))) '(1))
  (check-equal? (withdraw 180 '()) '(1))
  (check-equal? (withdraw 184 (list close enemy) #:visiting 'retreat) '())
  (check-equal? (withdraw 188 (list close enemy) #:visiting 'commit) '())
  (define outside (unit 3 'marine 98.0 90.0))
  (check-equal? (withdraw 192 (list outside) #:visiting 'commit) '(1))
  (check-equal? (withdraw 196 (list outside) #:visiting 'retreat #:main 'commit) '())
  (check-equal? (withdraw 200 (list enemy) #t) '()))
