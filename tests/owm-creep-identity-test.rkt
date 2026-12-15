#lang racket/base

(require rackunit "../lib/opponent-world-model.rkt")

(define (tumor id x y #:kind [kind 'creep-tumor-burrowed] #:snapshot? [snapshot? #f])
  (hasheq 'id id 'type kind 'x x 'y y 'hp 50.0 'build-progress 1.0
          'display-type (if snapshot? 2 1)))

(define (observe! model frame buildings #:dead [dead '()])
  (void (step-opponent-world-model!
         model (hasheq 'frame frame 'enemy-race 'Zerg
                       'enemy-buildings buildings 'dead-unit-tags dead))))

(test-case "Dense adjacent tumors retain their own identities in either observation order"
  (define model (make-opponent-world-model 'Zerg))
  (define known (opponent-world-model-known-bldgs model))
  (define cluster
    (for/list ([i (in-range 400)])
      (tumor (+ 100 i) (+ 60.5 (modulo i 20)) (+ 68.5 (quotient i 20)))))
  (observe! model 1000 cluster)
  (check-equal? (hash-count known) 400)
  (observe! model 1004 (reverse cluster))
  (check-equal? (hash-count known) 400)
  (for ([b (in-list cluster)])
    (check-equal? (tracked-enemy-bldg-last-seen-frame (hash-ref known (hash-ref b 'id))) 1004))
  (observe! model 1008 (cdr cluster) #:dead '(100))
  (check-false (hash-has-key? known 100))
  (check-equal? (hash-count known) 399)
  (observe! model 4 (list (car cluster)))
  (check-equal? (hash-count known) 1))

(test-case "A live tumor replaces its fog snapshot on the same tile only"
  (define left (tumor 21 56.5 60.5 #:kind 'creep-tumor-queen))
  (define right (tumor 22 57.5 60.5))
  (define snapshot (tumor 23 56.5 60.5 #:snapshot? #t))
  (define mature (tumor 24 56.5 60.5))
  (for ([pair (in-list (list (list mature snapshot) (list snapshot mature)))])
    (define model (make-opponent-world-model 'Zerg))
    (define known (opponent-world-model-known-bldgs model))
    (observe! model 100 (list left right))
    (observe! model 104 (cons right pair))
    (check-equal? (sort (hash-keys known) <) '(22 24))
    (observe! model 108 (list mature right))
    (check-equal? (sort (hash-keys known) <) '(22 24))))
