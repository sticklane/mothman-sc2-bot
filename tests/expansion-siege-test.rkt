#lang racket/base
(require rackunit "../lib/sc2-placement.rkt")

;; Use the two recorded cells from the ZvT replay. The exact tank position
;; within its cell and the escort are synthetic inputs.
(define (unit id type x y)
  (hasheq 'id id 'type type 'x x 'y y 'hp 100 'radius 0.875))

(define defenses (list (unit 1 'hatchery 72.5 171.5) (unit 2 'hatchery 98.5 173.5)))
(define escort
  (for/list ([i (in-range 14)])
    (hash-set (unit (+ 10 i) 'hydralisk 154.5 (+ 98.0 i)) 'supply 2.0)))
(define tank (unit 90 'siege-tank-sieged 156.5 88.5))
(define (pick now fog #:frame [frame 22844] #:fallen [fallen (list (vector 154.5 104.5 22580))])
  (define-values (x y)
    (select-uncamped-expansion-pad
     (list (hash 'x 154.5 'y 104.5 'remaining-resources 12000))
     #f #:base-x 72.5 #:base-y 171.5 #:nat-x 98.5 #:nat-y 173.5
     #:third-x 70.5 #:third-y 124.5 #:enemy-x 175.5 #:enemy-y 76.5
     #:townhalls defenses #:ally-combat-units escort #:posture 'attack
     #:enemy-units now #:owm-enemy-units fog #:destroyed-th-pads fallen #:frame frame))
  (cons x y))
(define safe '(70.5 . 124.5))
(define exposed '(154.5 . 104.5))

(test-case "escort cannot clear a site within deployed ground range"
  (check-equal? (pick (list tank) '()) safe)
  (check-equal? (pick (list tank) '() #:fallen '()) safe)
  (check-equal? (pick (list (unit 91 'tempest 154.5 91.5)) '()) safe)
  (check-equal? (pick (list (unit 92 'brood-lord 154.5 91.5)) '()) safe))

(test-case "keep an escorted recovery outside reach"
  (check-equal? (pick '() '()) exposed)
  (check-equal? (pick (list (hash-set tank 'y 87.5)) '()) exposed)
  (check-equal? (pick (list (unit 91 'tempest 154.5 90.5)) '()) exposed)
  (check-equal? (pick (list (hash-set tank 'is-hallucination #t)) '()) exposed))

(test-case "only recent sightings can block a rebuild"
  (check-equal? (pick '() (list (hash-set tank 'last-seen-frame 22500))) safe)
  (check-equal? (pick '() (list (hash-set tank 'last-seen-frame 10000))) exposed))

(require "../lib/opponent-world-model.rkt"
         (only-in "../lib/sc2-protobuf-ws.rkt" sc2-image-grid))

(define (observe! model frame units #:clear? [clear? #f] #:dead [dead '()])
  (define cells (make-bytes (* 200 200) 1))
  (when clear? (bytes-set! cells (+ 156 (* 200 88)) 2))
  (void (step-opponent-world-model!
         model (hash 'frame frame 'enemy-race 'Terran 'our-race 'Zerg
                     'enemy-units units 'dead-unit-tags dead
                     'visibility-grid (sc2-image-grid 8 200 200 cells #f #t)))))

(test-case "fog preserves a deployed tank until we see its tile clear"
  (define model (make-opponent-world-model 'Terran))
  (observe! model 22500 (list tank))
  (check-equal? (owm-hidden-siege-tanks model) '())
  (observe! model 22844 '())
  (check-equal? (pick '() (owm-hidden-siege-tanks model)) safe)
  (observe! model 22848 '() #:clear? #t)
  (check-equal? (owm-hidden-siege-tanks model) '())
  (observe! model 22852 '())
  (check-equal? (pick '() (owm-hidden-siege-tanks model)) exposed)
  (check-true (hash-has-key? (opponent-world-model-known-units model) 90)))

(for ([mode '(moved dead reset expired)])
  (test-case (format "drop siege position after ~a" mode)
    (define model (make-opponent-world-model 'Terran))
    (observe! model 22500 (list tank))
    (observe! model 22504 '())
    (check-equal? (length (owm-hidden-siege-tanks model)) 1)
    (case mode
      [(moved) (observe! model 22508 (list (hash-set tank 'type 'siege-tank)))]
      [(dead) (observe! model 22508 '() #:dead '(90))]
      [(reset) (observe! model 16 '())]
      [(expired) (observe! model 25000 '())])
    (check-equal? (owm-hidden-siege-tanks model) '())))

(test-case "repeated losses extend the delay on that site alone"
  (define (lose pads frame x type)
    (update-destroyed-th-pads pads (list (vector x 104.5 (+ frame destroyed-site-lifetime) type)) frame))
  (define once (lose '() 22580 154.5 'hatchery))
  (define other (lose once 22780 70.5 'nexus))
  (check-equal? (lose other 23000 154.5 'spawning-pool) other)
  (define twice (lose other 23308 154.5 'hatchery))
  (check-equal? (lose twice 23308 154.5 'hatchery) twice)
  (check-equal? (length twice) 2)
  (define retained (update-destroyed-th-pads twice '() 26000))
  (check-equal? retained (list (vector 154.5 104.5 23308 2)))
  (check-equal? (pick '() '() #:frame 26000 #:fallen retained) safe)
  (check-equal? (update-destroyed-th-pads twice '() 28684) '())
  (check-equal? (update-destroyed-th-pads twice '() 0) '()))

(test-case "lone deployed tank covers early natural, lone scout does not"
  (define (natural enemy)
    (define-values (x y)
      (select-uncamped-expansion-pad
       '((70.5 . 124.5)) #t #:base-x 72.5 #:base-y 171.5 #:nat-x 98.5 #:nat-y 173.5
       #:third-x 70.5 #:third-y 124.5 #:frame 1800 #:townhalls (list (car defenses))
       #:enemy-units (list enemy)))
    (cons x y))
  (check-equal? (natural (unit 90 'siege-tank-sieged 98.5 157.5)) safe)
  (check-equal? (natural (unit 90 'probe 98.5 173.5)) '(98.5 . 173.5)))
