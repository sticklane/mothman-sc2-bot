#lang racket/base

(require racket/list
         rackunit
         "../lib/fairplay/human-attention-controller.rkt"
         "../lib/perception/frame-perception.rkt"
         "../lib/plan/worker-saturation-policy.rkt")

(define (line tag x y assigned ideal)
  (sat-base-info tag 'nexus x y #t #f assigned ideal #f
                 (for/list ([i (in-range (quotient ideal 2))]) (+ (* tag 100) i))))

(define main (line 1 124.5 48.5 10 8))
(define natural (line 2 95.5 50.5 27 10))
(define third (line 3 62.5 48.5 12 16))
(define new-base (line 4 31.5 47.5 0 16))

(define (probes b)
  (define patches (sat-base-info-mineral-patch-tags b))
  (for/list ([i (in-range (sat-base-info-assigned-harvesters b))])
    (sat-worker-info (+ (* (sat-base-info-tag b) 1000) i) 'probe
                     (sat-base-info-x b) (sat-base-info-y b)
                     298 (list-ref patches (modulo i (length patches)))
                     #f #f #f #f)))

(define (run bases #:st [st (make-worker-sat-state)] #:frame [frame 16576]
             #:workers [workers (append-map probes bases)] #:enemy [enemy '()]
             #:closed? [closed? #f])
  (define minerals
    (for*/list ([b (in-list bases)] [tag (in-list (sat-base-info-mineral-patch-tags b))])
      (sat-mineral-info tag (+ (sat-base-info-x b) (- (modulo tag 100) 3))
                        (- (sat-base-info-y b) 5) 900 (sat-base-info-tag b) #t)))
  (define fp (build-frame-perception frame '() '() enemy '() #:race 'Protoss))
  (filter (lambda (d) (eq? (sat-directive-reason d) 'inter-base-transfer))
          (evaluate-worker-saturation-policy!
           st #:loop frame #:perception fp #:race 'Protoss #:minerals 200 #:gas 100
           #:workers workers #:bases bases #:gas-buildings '() #:minerals-fields minerals
           #:closed-loop? closed?)))

(define (tags ds) (append-map sat-directive-unit-tags ds))
(define (check-batch ds donor count)
  (check-equal? (length (tags ds)) count)
  (check-equal? (length (remove-duplicates (tags ds))) count)
  (for ([tag (in-list (tags ds))]) (check-equal? (quotient tag 1000) donor))
  (for ([d (in-list ds)])
    (check-equal? (quotient (sat-directive-target-tag d) 100) 4)
    (check-true (<= (length (sat-directive-unit-tags d)) 2))))

(test-case "A depleted natural supplies the empty replacement before a small surplus at home"
  (for ([bs (list (list main natural third new-base) (list new-base third natural main))])
    (define ds (run bs))
    (check-batch ds 2 4)
    (check-true (andmap sat-directive-urgent? ds))))

(test-case "A proposal leaves both donors eligible until the order is admitted"
  (define st (make-worker-sat-state))
  (define bs (list natural main third new-base))
  (check-batch (run bs #:st st #:closed? #t) 2 4)
  (check-batch (run bs #:st st #:frame 16584 #:closed? #t) 2 4)
  (commit-worker-saturation-directives! st 'all)
  (check-batch (run bs #:st st #:frame 16592) 1 2)
  (check-batch (run bs #:st st #:frame 16648) 2 4))

(test-case "A quiet camera delivers both mineral batches to the distant expansion"
  (define bases (list main natural third new-base))
  (define ctrl (make-human-attention-controller #:initial-cam-x 95.5 #:initial-cam-y 50.5))
  (define fp
    (build-frame-perception
     16576
     (for/list ([w (in-list (append-map probes bases))])
       (hasheq 'id (sat-worker-info-tag w) 'type 'probe
               'x (sat-worker-info-x w) 'y (sat-worker-info-y w)
               'order-ability-id 298 'order-target-tag (sat-worker-info-order-target-tag w)))
     (for/list ([b (in-list bases)])
       (hasheq 'id (sat-base-info-tag b) 'type 'nexus 'build-progress 1.0
               'x (sat-base-info-x b) 'y (sat-base-info-y b)))
     '() '() #:race 'Protoss))
  (define ds (run bases #:closed? #t))
  (check-batch ds 2 4)
  (define pending
    (for/list ([d (in-list ds)])
      (sat-cmd->intent-cmd d (+ 28.5 (modulo (sat-directive-target-tag d) 100))
                           42.5 #:base-id 'base-4)))
  (for ([frame (in-range 16576 16976 4)] #:break (null? pending))
    (define r (step-human-attention-controller! ctrl fp frame pending '()))
    (for ([cmd (in-list (fairplay-step-result-wire-unit-commands r))])
      (define fb (fairplay-step-result-feedback r))
      (check-true (attention-feedback-fixation-ready? fb))
      (check-equal? (attention-feedback-focused-region-id fb) 'base-4)
      (define request
        (findf (lambda (it)
                 (and (equal? (sort (intent-cmd-unit-tags it) <)
                              (sort (fairplay-unit-cmd-unit-tags cmd) <))
                      (= (intent-cmd-ability-id it) (fairplay-unit-cmd-ability-id cmd))
                      (= (intent-cmd-target-unit-tag it) (fairplay-unit-cmd-target-unit-tag cmd))))
               pending))
      (check-not-false request (format "~a vs ~a" cmd pending))
      (set! pending (remq request pending))))
  (check-equal? pending '()))

(test-case "An unsafe route or an unavailable donor cannot hide other safe transfers"
  (define south (line 5 31.5 90.5 20 16))
  (define bs (list natural south new-base))
  (define blocked (hasheq 'id 90 'type 'roach 'x 65.0 'y 46.5 'hp 145))
  (check-batch (run bs #:enemy (list blocked)) 5 4)
  (check-equal? (run (list natural new-base) #:enemy (list blocked)) '())
  (check-batch (run bs #:workers (append (probes south)
                                         (for/list ([w (in-list (probes natural))])
                                           (struct-copy sat-worker-info w [carrying-minerals? #t]))))
               5 4))

(test-case "An exposed lead miner does not strand safe workers on the same line"
  (define miners
    (for/list ([i (in-range 8)])
      (sat-worker-info (+ 2000 i) 'probe 95.5 (if (< i 4) 44.5 58.5)
                       298 200 #f #f #f #f)))
  (define blocker (hasheq 'id 91 'type 'roach 'x 83.0 'y 44.5 'hp 145))
  (define ds (run (list natural new-base) #:workers miners #:enemy (list blocker)))
  (check-equal? (sort (tags ds) <) '(2004 2005 2006 2007)))

(test-case "No surplus is pulled from a threatened base or sent to a threatened destination"
  (define (danger b) (struct-copy sat-base-info b [enemy-threat-near? #t]))
  (check-equal? (run (list (danger natural) new-base)) '())
  (check-equal? (run (list natural (danger new-base))) '()))

(test-case "Passing scouts do not close the safe donor route"
  (define scouts
    (list (hasheq 'id 91 'type 'overseer 'x 63.0 'y 53.0 'hp 200)
          (hasheq 'id 92 'type 'changeling-zealot 'x 63.0 'y 47.0 'hp 5)))
  (check-batch (run (list main natural third new-base) #:enemy scouts) 2 4))

(test-case "In-flight miners fill the last vacancies without another transfer"
  (define filling (line 4 31.5 47.5 14 16))
  (define en-route
    (for/list ([tag '(2101 2102)])
      (sat-worker-info tag 'probe 86.0 50.5 298 400 #f #f #f #f)))
  (check-equal? (run (list natural filling)
                     #:workers (append (probes natural) (probes filling) en-route))
                '()))

(test-case "A blocked new base does not starve the other safe receiver"
  (define blocker (hash 'id 810 'type 'stalker 'x 48.0 'y 48.5 'hp 80))
  (define ds (run (list natural third new-base) #:enemy (list blocker)))
  (check-equal? (length (tags ds)) 4)
  (for ([d (in-list ds)]) (check-equal? (quotient (sat-directive-target-tag d) 100) 3)))
