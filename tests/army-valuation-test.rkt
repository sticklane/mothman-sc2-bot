#lang racket/base
(require rackunit "../lib/mirror-mind-predictor.rkt")

(define (scores ours theirs)
  (call-with-values
   (lambda ()
     (compute-calibrated-advantage-breakdown
      (hash 'frame 9000 'worker-count 35 'enemy-workers 31)
      #:ally-units ours #:enemy-units theirs))
   list))

(test-case "Repeated units and stacks use the same combat supply and trade value"
  (define ours (list (hash 'type 'zergling 'count 7)
                     (hash 'type 'siege-tank-sieged 'count 3)))
  (define theirs (list (hash 'type 'marine 'count 9)))
  (define expanded
    (append (build-list 7 (lambda (_) (hash 'type 'zergling)))
            (build-list 3 (lambda (_) (hash 'type 'siege-tank)))
            (list (hash 'type 'pylon) (hash 'type 'egg) (hash 'type 'unknown))))
  (define result (scores ours theirs))
  (check-equal? result (scores expanded (build-list 9 (lambda (_) (hash 'type 'marine)))))
  (check-equal? (list-ref result 2) 12.5)
  (check-equal? (list-ref result 3) 9.0)
  (check-equal? (list-ref (scores theirs ours) 2) 9.0))

(test-case "A count-only observation agrees with visible units and the public estimates"
  (define obs (hasheq 'frame 9000 'worker-count 35 'enemy-workers 31
                      'unit-counts (hasheq 'zergling 5 'barracks 2)
                      'enemy-unit-counts (hasheq 'marine 6)))
  (define-values (win lead supply enemy _trade)
    (compute-calibrated-advantage-breakdown obs))
  (check-equal? supply 2.5)
  (check-equal? enemy 6.0)
  (check-equal? win (compute-calibrated-win-prob obs))
  (check-equal? lead (compute-calibrated-snowball-adv obs))
  (check-equal? win (car (scores (list (hasheq 'type 'zergling 'count 5))
                                 (list (hasheq 'type 'marine 'count 6))))))
