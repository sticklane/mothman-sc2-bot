#lang racket/base

(require rackunit
         racket/list
         "../lib/fairplay/camera-scheduler.rkt"
         "../lib/fairplay/human-attention-controller.rkt"
         "../lib/perception/frame-perception.rkt"
         "../lib/plan/worker-saturation-policy.rkt")

(test-case "A legal target never selects an unbound offscreen actor"
  (define (unit tag type x)
    (hasheq 'id tag 'type type 'x x 'y 32.0 'hp 45.0 'hp-max 45.0))
  (define fp
    (build-frame-perception
     600 (list (unit 1 'marine 92.0) (unit 2 'marine 94.0)
               (unit 3 'marauder 96.0))
     '() (list (unit 100 'stalker 34.0)) '() #:race 'Terran))
  (define (send tags ability kind target-x)
    (define ctrl (make-human-attention-controller #:initial-cam-x 32.0 #:initial-cam-y 32.0))
    ;; The bound Marine and Marauder share a hotkey. A remote Marine
    ;; in the same squad has never been selected.
    (attention-controller-bind-control-group! ctrl 1 '(1 3))
    (define step
      (step-human-attention-controller!
       ctrl fp 600
       (list (make-intent-cmd #:source 'tactical-squad #:priority 1
                              #:squad-or-group-id 'main-army #:unit-tags tags
                              #:ability-id ability #:target-kind kind
                              #:target-unit-tag (if (eq? kind 'unit) 100 0)
                              #:target-x target-x #:target-y 32.0))))
    (sort (append-map fairplay-unit-cmd-unit-tags
                      (fairplay-step-result-wire-unit-commands step)) <))
  (check-equal? (send '(1 2) 16 'point 75.0) '(1))
  (check-equal? (send '(2) 16 'point 34.0) '())
  (check-equal? (send '(1 2 3) 23 'unit 34.0) '(1 3))
  (check-equal? (send '(3) 23 'unit 34.0) '(3)))

(test-case "A tactical mineral walk selects workers before visiting the remote patch"
  (define (worker tag x)
    (hasheq 'id tag 'type 'scv 'x x 'y 32.0 'order-ability-id 16))
  (define fp
    (build-frame-perception 600 (list (worker 11 32.0) (worker 12 33.0)
                                      (worker 13 134.0) (worker 14 42.0))
                            null null null #:race 'Terran))
  (define order
    (make-intent-cmd #:source 'macro-scout #:priority 0 #:squad-or-group-id 'evacuation
                     #:unit-tags '(11 12 13) #:ability-id 3666 #:target-kind 'unit
                     #:target-unit-tag 801 #:target-x 90.0 #:target-y 32.0))
  (define (controller)
    (define ctrl (make-human-attention-controller #:initial-cam-x 32.0 #:initial-cam-y 32.0))
    (attention-controller-bind-control-group! ctrl 9 '(14))
    ctrl)
  (define (selected r)
    (sort (hash-ref (attention-feedback-bound-control-group-tags (fairplay-step-result-feedback r))
                    9 null) <))
  (define ctrl (controller))
  (define first-step (step-human-attention-controller! ctrl fp 600 (list order)))
  (check-equal? (selected first-step) '(11 12 14))
  (check-equal? (fairplay-step-result-wire-unit-commands first-step) null)
  (define visits null)
  (define sent
    (parameterize ([current-attention-observer
                    (lambda (frame x y fixed? intents explicit bids sync tour r)
                      (when (pair? (fairplay-step-result-wire-unit-commands r))
                        (check-true fixed?)
                        (check-true (in-fairplay-viewport? x y 90.0 32.0)))
                      (when (fairplay-step-result-wire-camera-action r)
                        (set! visits (cons frame visits))))])
      (for/or ([f (in-range 604 700 4)])
        (define r (step-human-attention-controller! ctrl fp f (list order)))
        (define cmds (fairplay-step-result-wire-unit-commands r))
        (and (pair? cmds) (cons f cmds)))))
  (check-not-false sent)
  (check-true (< (last visits) (car sent)))
  (check-equal? (sort (append-map fairplay-unit-cmd-unit-tags (cdr sent)) <) '(11 12))
  (check-equal? (fairplay-unit-cmd-target-unit-tag (cadr sent)) 801)
  ;; A withdrawn or queued request cannot complete a stale transfer.
  (define fresh (controller))
  (define queued (struct-copy intent-cmd order [queue? #t]))
  (check-equal? (selected (step-human-attention-controller! fresh fp 600 (list queued))) '(14))
  (step-human-attention-controller! fresh fp 604 (list order))
  (for ([f (in-range 608 680 4)])
    (check-equal? (fairplay-step-result-wire-unit-commands
                   (step-human-attention-controller! fresh fp f null)) null)))

(test-case "A bound worker can use the current view without a return trip"
  (define ctrl (make-human-attention-controller #:initial-cam-x 32.0 #:initial-cam-y 32.0))
  (define fp
    (build-frame-perception
     600 (list (hasheq 'id 11 'type 'scv 'x 90.0 'y 90.0)
               (hasheq 'id 12 'type 'scv 'x 90.0 'y 90.0 'order-ability-id 16
                       'order-target-x 33.0 'order-target-y 32.0))
     '() '() '() #:race 'Terran))
  (attention-controller-bind-control-group! ctrl 9 '(11))
  (define result
    (step-human-attention-controller!
     ctrl fp 600
     (list (sat-cmd->intent-cmd
            (sat-directive 'harvest-gather '(11 12) 808 #t 'gas-refill)
            33.0 32.0 #:base-id 'base-1))))
  (check-false (fairplay-step-result-wire-camera-action result))
  (check-equal? (append-map fairplay-unit-cmd-unit-tags (fairplay-step-result-wire-unit-commands result))
                '(11)))

(test-case "Travel to a mineral line when the next gather will fit at fixation"
  (define fp
    (build-frame-perception
     600 (list (hasheq 'id 11 'type 'scv 'x 32.0 'y 32.0)
               (hasheq 'id 12 'type 'scv 'x 90.0 'y 90.0)
               (hasheq 'id 13 'type 'marine 'x 33.0 'y 32.0))
     '() '() '() #:race 'Terran))
  (define (gather tag x base)
    (sat-cmd->intent-cmd
     (sat-directive 'harvest-gather (list tag) (+ 800 tag) #t 'gas-refill)
     x x #:base-id base))
  (define remote (gather 12 90.0 'base-2))
  (define retreat
    (make-intent-cmd #:source 'urgent-retreat #:priority 1
                     #:squad-or-group-id 'main-army #:unit-tags '(13)
                     #:ability-id 16 #:target-kind 'point #:target-x 28.0 #:target-y 32.0))
  (define (check-window profile duration [competing #f])
    (define ctrl (make-human-attention-controller #:profile profile))
    (define (step age requests)
      (step-human-attention-controller! ctrl fp (+ 600 age) requests))
    (define (sent r)
      (append-map fairplay-unit-cmd-unit-tags (fairplay-step-result-wire-unit-commands r)))
    (check-equal? (sent (step 0 (list (gather 11 32.0 'base-1)))) '(11))
    (for ([age (in-range 4 (- duration 4) 4)])
      (define pending (step age (list remote)))
      (check-false (fairplay-step-result-wire-camera-action pending))
      (check-equal? (sent pending) '()))
    (define requests (if (eq? competing 'retreat) (list remote retreat) (list remote)))
    (define jump
      (step-human-attention-controller!
       ctrl fp (+ 600 (- duration 4)) requests
       (if (eq? competing 'fight)
           (list (field-camera-bid 'field-1 140.0 50.0 1.08 #t 28 '(21 22)))
           '())))
    (check-equal? (sent jump) '())
    (cond
      [(eq? competing 'fight)
       (check-equal? (attention-feedback-cam-x (fairplay-step-result-feedback jump)) 140.0)]
      [(eq? competing 'retreat)
       (check-false (fairplay-step-result-wire-camera-action jump))
       (check-equal? (sent (step duration requests)) '(13))]
      [else
       (check-not-false (fairplay-step-result-wire-camera-action jump))
       (check-equal? (sent (step duration (list remote))) '(12))]))
  ;; Leave enough room for the order alone, but not a fresh selection.
  (check-window (make-pro-fairplay-profile 'Terran #:rolling-5s-burst-apm-cap 36.0)
                FAIRPLAY-LOOPS-PER-5S)
  (check-window (make-pro-fairplay-profile 'Terran #:rolling-60s-apm-cap 3.0)
                FAIRPLAY-LOOPS-PER-MIN)
  (check-window (make-pro-fairplay-profile 'Terran #:rolling-60s-epm-cap 1.0)
                FAIRPLAY-LOOPS-PER-MIN)
  (for ([competing '(retreat fight)])
    (check-window (make-pro-fairplay-profile 'Terran #:rolling-5s-burst-apm-cap 36.0)
                  FAIRPLAY-LOOPS-PER-5S competing)))

;; A mined-out main is in view during home defense. The receiving mineral
;; line is a full camera jump away. Alternate between the two combat bids
;; for a minute before saturation asks to move the stranded workers.
(define start 20184)
(define groups '((101 102 103) (104 105 106) (107 108 109)))
(define (run-transfer #:urgent? [urgent? #t] #:order [order 0] #:protect [protect #f]
                      #:source [source '(175.0 79.0)] #:switch [switch #f]
                      #:groups [batches groups] #:record [record void] #:busy [busy '()]
                      #:window [window 400])
  (define ctrl (make-human-attention-controller #:initial-cam-x 169.3 #:initial-cam-y 81.3))
  (define fp
    (build-frame-perception
     start
     (for/list ([tag (append* batches)])
       (hasheq 'id tag 'type 'scv 'x (first source) 'y (second source) 'order-ability-id (if (memv tag busy) 295 order)))
     (list (hasheq 'id 1 'type 'orbital-command 'x 175.0 'y 76.0 'build-progress 1.0)
           (hasheq 'id 4 'type 'orbital-command 'x 149.0 'y 74.0 'build-progress 1.0)
           (hasheq 'id 5 'type 'orbital-command 'x 119.0 'y 69.0 'build-progress 1.0)
           (hasheq 'id 6 'type 'orbital-command 'x 177.0 'y 123.0 'build-progress 1.0)
           (hasheq 'id 2 'type 'command-center 'x 154.0 'y 104.0 'build-progress 1.0))
     '() '() #:race 'Terran))
  (define pending
    (for/list ([tags batches] [patch (in-naturals 3004)])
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
      (record age patch)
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

(test-case "A limited camera visit restarts the most idle workers first"
  (define sent '())
  (run-transfer #:groups '((101) (102 103 104) (105 106))
                #:record (lambda (age patch) (set! sent (cons (cons age patch) sent))))
  (check-equal? (length sent) 3)
  (define first-visit (apply min (map car sent)))
  (check-equal? (sort (for/list ([s sent] #:when (= (car s) first-visit)) (cdr s)) <)
                '(3005 3006))
  (check-equal? (cdar sent) 3004))

(test-case "A large batch of busy workers cannot displace waiting idle workers"
  (define sent '())
  (run-transfer #:source '(154.0 108.0) #:groups '((101 102 103) (104) (105 106))
                #:busy '(101 102 103) #:window 240
                #:record (lambda (age patch) (set! sent (cons (cons age patch) sent))))
  ;; Busy workers cannot earn the follow-up glance on their own.
  (check-equal? (sort (map cdr sent) <) '(3005 3006)))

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

(test-case "A partial return and a new arrival leave other pending gather targets intact"
  (define state (make-worker-sat-state))
  (define patches '(100 101 102 103 104))
  (define (requests age tags)
    (define ds
      (evaluate-worker-saturation-policy!
       state #:loop (+ start age) #:race 'Zerg #:minerals 200 #:gas 100 #:gas-buildings '()
       #:closed-loop? #t
       #:workers (for/list ([tag tags]) (sat-worker-info tag 'drone 66.0 153.0 0 0 #f #f #f #f))
       #:bases (list (sat-base-info 1 'hatchery 65.5 149.5 #t #f 0 10 #f patches))
       #:minerals-fields (for/list ([tag patches])
                           (sat-mineral-info tag (+ 65.0 (- tag 100)) 154.5 900 1 #t))))
    (for*/hasheqv ([d ds] #:when (eq? (sat-directive-reason d) 'idle-worker-recovery)
                  [tag (sat-directive-unit-tags d)])
      (values tag (sat-directive-target-tag d))))
  (define initial (requests 0 (range 41 50)))
  (check-equal? (hash-count initial) 9)
  (commit-worker-saturation-directives! state (list (cons 41 3666)))
  (define after (requests 4 (range 41 50)))
  (check-equal? after (hash-remove initial 41))
  (define joined (requests 8 (cons 39 (range 42 50))))
  (check-equal? (hash-count joined) 9)
  (check-equal? (hash-remove joined 39) after)
  (check-equal? (hash-keys (worker-sat-state-idle-last-loop state)) '(41)))

(test-case "An idle retry cannot repeatedly take the only gather click from waiting miners"
  (define state (make-worker-sat-state))
  (define patches '(100 101 102 103 104 105))
  (define tags (range 41 53))
  (define issued
    (for/fold ([served '()]) ([age (in-range 0 164 4)])
      ;; All workers still report idle. A click is available less often
      ;; than a retry, and unit order changes between observations.
      ;; Three miners with lower tags become idle after the original queue.
      ;; None have ever been issued a gather, so last order time cannot
      ;; distinguish them from the groups still waiting for a first click.
      (define present (if (zero? age) tags (append '(38 39 40) tags)))
      (define roster (if (even? (quotient age 4)) present (reverse present)))
      (define ds
        (evaluate-worker-saturation-policy!
         state #:loop (+ start age) #:race 'Zerg #:minerals 200 #:gas 100 #:gas-buildings '()
         #:closed-loop? #t
         #:workers (for/list ([t roster]) (sat-worker-info t 'drone 66.0 153.0 0 0 #f #f #f #f))
         #:bases (list (sat-base-info 1 'hatchery 65.5 149.5 #t #f 0 12 #f patches))
         #:minerals-fields (for/list ([t patches])
                             (sat-mineral-info t (+ 65.0 (- t 100)) 154.5 900 1 #t))))
      (define admitted
        (and (zero? (modulo age 40))
             (for/first ([d ds] #:when (eq? (sat-directive-reason d) 'idle-worker-recovery))
               (sat-directive-unit-tags d))))
      (commit-worker-saturation-directives!
       state (and admitted (for/list ([t admitted]) (cons t 3666))))
      (if admitted (append served (list admitted)) served)))
  (check-equal? issued '((41 42 43) (44 45 46) (47 48 49) (50 51 52) (38 39 40))))

(test-case "Overflow groups sharing a patch and evacuees keep their separate requests"
  (for ([evacuate? '(#t #f)])
    (define state (make-worker-sat-state))
    (define tags (range 101 113))
    (define (requests age workers)
      (define ds
        (evaluate-worker-saturation-policy!
         state #:loop (+ start age) #:race 'Terran #:minerals 200 #:gas 100 #:gas-buildings '()
         #:closed-loop? #t
         #:workers (for/list ([tag workers])
                     (sat-worker-info tag 'scv (if evacuate? 32.0 64.0) 31.0 0 0 #f #f #f #f))
         #:bases (list (sat-base-info 1 'command-center 32.0 30.0 #t #f 0 0 #f '())
                       (sat-base-info 2 'command-center 64.0 30.0 #t #f 0 6 #f '(201 202 203)))
         #:minerals-fields (for/list ([tag '(201 202 203)])
                             (sat-mineral-info tag 64.0 (+ 34.0 (- tag 201)) 900 2 #t))))
      (for*/hasheqv ([d ds] #:when (eq? (sat-directive-reason d)
                                       (if evacuate? 'offline-base-evac 'idle-worker-recovery))
                    [tag (sat-directive-unit-tags d)])
        (values tag (sat-directive-target-tag d))))
    (define initial (requests 0 tags))
    (check-equal? (hash-count initial) 12)
    (check-equal? (requests 4 (reverse tags)) initial)
    (check-equal? (requests 8 (append (cdr tags) (list (car tags)))) initial)))

(test-case "Forty idle arrivals keep their destinations through observation churn and combat bids"
  (define halls '((1 175.5 76.5 12) (2 149.5 74.5 16) (3 154.0 104.0 16) (4 119.0 69.0 16)))
  (define bases
    (for/list ([h halls])
      (sat-base-info (first h) 'orbital-command (second h) (third h) #t #f 0 (fourth h) #f
                     (for/list ([i (in-range (quotient (fourth h) 2))]) (+ (* 100 (first h)) i)))))
  (define patches
    (for*/list ([b bases] [tag (sat-base-info-mineral-patch-tags b)])
      (sat-mineral-info tag (+ (sat-base-info-x b) 5.0)
                        (+ (sat-base-info-y b) (- (modulo tag 100) 3))
                        900 (sat-base-info-tag b) #t)))
  (define workers
    (for/list ([tag (in-range 1001 1041)])
      (sat-worker-info tag 'scv 170.0 76.0 0 0 #f #f #f #f)))
  (define fp
    (build-frame-perception
     start
     (for/list ([w workers])
       (hasheq 'id (sat-worker-info-tag w) 'type 'scv 'x 170.0 'y 76.0 'order-ability-id 0))
     (for/list ([h halls])
       (hasheq 'id (first h) 'type 'orbital-command 'x (second h) 'y (third h) 'build-progress 1.0))
     '() '() #:race 'Terran))
  (define st (make-worker-sat-state))
  (define ctrl (make-human-attention-controller #:initial-cam-x 140.0 #:initial-cam-y 87.0))
  (define bids (list (camera-bid 'main-army 140.0 87.0 1.10 #t 12)
                     (camera-bid 'home-defense 119.0 69.0 1.18 #t 12)))
  (define (requests age)
    (define n (modulo (quotient age 4) (length workers)))
    (define ds
      (evaluate-worker-saturation-policy!
       st #:loop (+ start age) #:perception fp #:race 'Terran #:minerals 250 #:gas 150
       #:workers (append (drop workers n) (take workers n)) #:bases bases #:gas-buildings '()
       #:minerals-fields patches #:closed-loop? #t))
    (for/list ([d ds] #:when (eq? (sat-directive-reason d) 'idle-worker-recovery))
      (define patch (findf (lambda (m) (= (sat-mineral-info-tag m) (sat-directive-target-tag d))) patches))
      (sat-cmd->intent-cmd d (sat-mineral-info-x patch) (sat-mineral-info-y patch)
                           #:base-id (list-ref '(base-1 base-2 base-3 base-4) (sub1 (quotient (sat-directive-target-tag d) 100))))))
  (define initial (requests 0))
  (check-equal? (sort (append-map intent-cmd-unit-tags initial) <) (range 1001 1041))
  (define sent
    (for/or ([age (in-range -1344 540 4)])
      (define pending (if (negative? age) '() (requests age)))
      (when (>= age 0) (check-equal? pending initial))
      (define r (step-human-attention-controller! ctrl fp (+ start age) pending bids))
      (for/or ([c (in-list (fairplay-step-result-wire-unit-commands r))])
        (and (= (fairplay-unit-cmd-ability-id c) 3666) (fairplay-unit-cmd-unit-tags c)))))
  (check-not-false sent)
  (when sent
    (commit-worker-saturation-directives! st (for/list ([tag sent]) (cons tag 3666)))
    (check-equal? (sort (hash-keys (worker-sat-state-idle-last-loop st)) <) (sort sent <))))

(test-case "A blocked evacuee cannot strand a clear worker at a full receiving line"
  (define (recover blocked-tag)
    (define fp
      (build-frame-perception
       start '() '() (list (hasheq 'id 888 'type 'marine 'x 43.0 'y 26.0 'hp 45)) '()
       #:race 'Terran))
    (define dirs
      (evaluate-worker-saturation-policy!
       (make-worker-sat-state) #:loop start #:race 'Terran #:minerals 200 #:gas 100
       #:perception fp #:closed-loop? #t #:gas-buildings '()
       #:workers (for/list ([tag '(101 102 103)])
                   (sat-worker-info tag 'scv 32.0 (if (= tag blocked-tag) 22.0 38.0) 0 0 #f #f #f #f))
       #:bases (list (sat-base-info 1 'command-center 32.0 30.0 #t #f 0 0 #f '())
                     (sat-base-info 2 'command-center 64.0 30.0 #t #f 2 2 #f '(201)))
       #:minerals-fields (list (sat-mineral-info 201 64.0 35.0 900 2 #t))))
    (append* (for/list ([d dirs] #:when (eq? (sat-directive-reason d) 'offline-base-evac))
               (sat-directive-unit-tags d))))
  (check-equal? (recover 101) '(102 103))
  (check-equal? (recover 102) '(101 103))
  (check-equal? (recover 103) '(101 102)))
