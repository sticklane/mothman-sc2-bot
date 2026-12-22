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
