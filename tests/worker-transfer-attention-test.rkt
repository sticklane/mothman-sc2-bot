#lang racket/base

(require rackunit
         racket/list
         "../lib/fairplay/camera-scheduler.rkt"
         "../lib/fairplay/human-attention-controller.rkt"
         "../lib/perception/frame-perception.rkt"
         "../lib/plan/worker-saturation-policy.rkt")

;; A mined-out main is in view during home defense. The receiving mineral
;; line is a full camera jump away. Alternate between the two combat bids
;; for a minute before saturation asks to move the stranded workers.
(define start 20184)
(define groups '((101 102 103) (104 105 106) (107 108 109)))
(define (run-transfer #:urgent? [urgent? #t] #:order [order 0] #:protect [protect #f]
                      #:source [source '(175.0 79.0)] #:switch [switch #f]
                      #:window [window 400])
  (define ctrl (make-human-attention-controller #:initial-cam-x 169.3 #:initial-cam-y 81.3))
  (define fp
    (build-frame-perception
     start
     (for/list ([tag (append* groups)])
       (hasheq 'id tag 'type 'scv 'x (first source) 'y (second source) 'order-ability-id order))
     (list (hasheq 'id 1 'type 'orbital-command 'x 175.0 'y 76.0 'build-progress 1.0)
           (hasheq 'id 4 'type 'orbital-command 'x 149.0 'y 74.0 'build-progress 1.0)
           (hasheq 'id 5 'type 'orbital-command 'x 119.0 'y 69.0 'build-progress 1.0)
           (hasheq 'id 6 'type 'orbital-command 'x 177.0 'y 123.0 'build-progress 1.0)
           (hasheq 'id 2 'type 'command-center 'x 154.0 'y 104.0 'build-progress 1.0))
     '() '() #:race 'Terran))
  (define pending
    (for/list ([tags groups] [patch (in-naturals 3004)])
      (sat-cmd->intent-cmd
       (sat-directive 'harvest-gather tags patch urgent? 'offline-base-evac)
       (+ 154.0 (- patch 3004)) 110.0 #:base-id 'base-5)))
  (define combat (list (camera-bid 'main-army 140.0 87.0 1.10 #t 12)
                       (camera-bid 'home-defense 169.3 81.3 1.18 #t 12)))
  (define last-jump #f)
  (define first-selection #f)
  (define sent '())
  (for ([frame (in-range (- start 1344) (+ start window) 4)])
    (define age (- frame start))
    (when (and (eq? switch 'patch) (= age 120))
      (set! pending
            (for/list ([it pending])
              (struct-copy intent-cmd it [target-unit-tag (+ 100 (intent-cmd-target-unit-tag it))]))))
    (define r
      (step-human-attention-controller!
       ctrl fp frame (if (or (< age 0) (and (eq? switch 'gap) (= age 120))) '() pending)
       (if (and protect (>= frame start)) (cons protect combat) combat)))
    (define fb (fairplay-step-result-feedback r))
    (when (and (not first-selection) (>= age 0) (attention-feedback-fixation-ready? fb)
               (in-fairplay-viewport? (attention-feedback-cam-x fb) (attention-feedback-cam-y fb)
                                      (first source) (second source) 23.0 15.0))
      (set! first-selection age))
    (define spm (attention-feedback-spm-rolling-60s fb))
    (when (= frame start) (check-true (> spm URGENT-ECON-GLANCE-MAX-SPM)))
    (check-true (<= spm (fairplay-profile-rolling-60s-spm-cap (attention-controller-profile ctrl))))
    (when (fairplay-step-result-wire-camera-action r)
      (when last-jump (check-true (>= (- frame last-jump) FAIRPLAY-MIN-SACCADE-DWELL-LOOPS)))
      (set! last-jump frame))
    (for ([cmd (in-list (fairplay-step-result-wire-unit-commands r))])
      (check-true (attention-feedback-fixation-ready? fb))
      (check-not-false first-selection)
      (check-equal? (attention-feedback-focused-region-id fb) 'base-5)
      (define patch (fairplay-unit-cmd-target-unit-tag cmd))
      (define requested (findf (lambda (it) (= patch (intent-cmd-target-unit-tag it))) pending))
      (check-not-false requested)
      (check-equal? (fairplay-unit-cmd-unit-tags cmd) (intent-cmd-unit-tags requested))
      (set! pending (remq requested pending))
      (set! sent (cons (- frame start) sent))))
  (when (equal? source '(119.0 69.0))
    (if (and urgent? (zero? order) (not protect))
        (check-true (>= first-selection URGENT-ECON-GLANCE-INTERVAL-LOOPS))
        (check-false first-selection)))
  (reverse sent))

(test-case "Staged idle transfers get spaced destination visits during sustained camera contention"
  (define sent (run-transfer))
  (check-equal? (length sent) (length groups))
  (check-true (>= (first sent) URGENT-ECON-GLANCE-INTERVAL-LOOPS))
  (check-true (>= (- (last sent) (first sent)) URGENT-ECON-GLANCE-INTERVAL-LOOPS)))

(test-case "Routine saturation and workers with orders keep the regular glance budget"
  (check-equal? (run-transfer #:urgent? #f) '())
  (check-equal? (run-transfer #:order 295) '()))

(test-case "An idle source outside both combat screens gets selected before the destination"
  (define remote '(119.0 69.0))
  (define sent (run-transfer #:source remote #:window 540))
  (check-equal? (length sent) (length groups))
  (check-true (>= (first sent) (* 2 URGENT-ECON-GLANCE-INTERVAL-LOOPS)))
  (check-equal? (run-transfer #:source remote #:order 295) '())
  (check-equal? (run-transfer #:source remote #:protect (camera-bid 'raid-evac 169.3 81.3 1.20 #t 12)) '())
  (check-equal? (run-transfer #:source remote #:urgent? #f) '()))

(test-case "Local idle recovery waits for the same worker and destination"
  (define local '(154.0 104.0))
  (for ([change '(#f patch gap)])
    (define sent (run-transfer #:source local #:switch change #:window (if change 540 400)))
    (check-equal? (length sent) (length groups))
    (check-true (>= (first sent) (+ (if change 120 0) URGENT-ECON-GLANCE-INTERVAL-LOOPS))))
  (check-equal? (run-transfer #:source local #:order 295) '())
  (check-equal? (run-transfer #:source local #:urgent? #f) '()))

(test-case "Evacuation and retreat retain priority over a staged worker transfer"
  (for ([region '(raid-evac nuke-evac urgent-retreat strategic-recall)])
    (check-equal? (run-transfer #:protect (camera-bid region 169.3 81.3 1.20 #t 12)) '())))

(test-case "A withheld gather survives a one-miner shift, never a stale target"
  (define state (make-worker-sat-state))
  (define (request frame occupied [patches '(100 101)])
    (define (worker tag target)
      (sat-worker-info tag 'drone 66.0 153.0 (if (zero? target) 0 1183) target #f #f #f #f))
    (define directives
      (evaluate-worker-saturation-policy!
       state #:loop frame #:race 'Zerg #:minerals 200 #:gas 100 #:gas-buildings '()
       #:closed-loop? #t
       #:workers (cons (worker 41 0)
                       (for/list ([t (in-list occupied)] [i (in-naturals 50)]) (worker i t)))
       #:bases (list (sat-base-info 1 'hatchery 65.5 149.5 #t #f (length occupied)
                                    (* 2 (length patches)) #f patches))
       #:minerals-fields
       (for/list ([tag (in-list patches)])
         (sat-mineral-info tag (+ 65.0 (- tag 100)) 154.5 900 1 #t))))
    (for/first ([d (in-list directives)] #:when (eq? (sat-directive-reason d) 'idle-worker-recovery))
      (sat-directive-target-tag d)))
  (check-equal? (request start '(101)) 100)
  (for ([age (in-range 4 160 4)])
    (check-equal? (request (+ start age) (if (odd? (quotient age 32)) '(100) '(101))) 100))
  (check-false (hash-has-key? (worker-sat-state-idle-last-loop state) 41))
  (check-false (hash-has-key? (worker-sat-state-worker-patch-assignment state) 41))
  (check-equal? (request (+ start 160) '(100 100)) 101)
  (check-equal? (request (+ start 164) '() '(100)) 100)
  (reset-worker-sat-state! state)
  (check-equal? (request (+ start 168) '(100)) 101)
  (commit-worker-saturation-directives! state (list (cons 41 3666)))
  (check-equal? (hash-ref (worker-sat-state-worker-patch-assignment state) 41) 101)
  (check-false (request (+ start 172) '(100))))
