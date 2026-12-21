#lang racket/base

(require rackunit
         "../lib/fairplay/fairplay-types.rkt"
         "../lib/fairplay/human-attention-controller.rkt"
         "../lib/perception/frame-perception.rkt")

(define (unit tag x)
  (hash 'id tag 'type 'stalker 'x x 'y 80.0 'hp 80 'max-hp 80))

(define (selection-after-gap second-x change)
  (define ctrl (make-human-attention-controller #:initial-cam-x 32.0 #:initial-cam-y 32.0))
  (define request
    (make-intent-cmd #:source 'tactical-squad #:squad-or-group-id 'reinforce-staging
                     #:unit-tags '(101 102) #:ability-id 16
                     #:target-kind 'point #:target-x 52.0 #:target-y 52.0))
  (define (step frame units intents)
    (define fp (build-frame-perception frame units '() '() '() #:race 'Protoss))
    (define sync #f)
    (define (observe f x y ready? proposals explicit orders bids tours result)
      (set! sync (map camera-bid-focus-x bids)))
    (define result
      (parameterize ([current-attention-observer observe])
        (step-human-attention-controller!
         ctrl fp frame intents (list (camera-bid 'main-army 32.0 32.0 1.14 #t 36)))))
    (check-equal? (fairplay-step-result-wire-unit-commands result) '())
    sync)
  (step 4 (list (unit 101 80.0) (unit 102 second-x)) (list request))
  (case change
    [(reset) (reset-human-attention-controller! ctrl)]
    [(bound) (attention-controller-bind-control-group! ctrl 0 '(101 102))])
  (step 8 (if (eq? change 'lost) (list (unit 103 90.0))
              (list (unit 101 81.0) (unit 102 second-x))) '()))

(test-case "A pending selection tracks the unit without repeating the order"
  (check-equal? (selection-after-gap 82.0 'move) '(81.0))
  (for ([change '(reset bound lost)])
    (check-equal? (selection-after-gap 82.0 change) '() (symbol->string change))))

(test-case "A scattered army cannot claim a single selection visit"
  (check-equal? (selection-after-gap 140.0 'move) '()))
