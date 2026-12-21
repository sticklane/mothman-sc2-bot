#lang racket/base
(require rackunit racket/list
         "../lib/fairplay/camera-scheduler.rkt"
         "../lib/fairplay/human-attention-controller.rkt"
         "../lib/perception/frame-perception.rkt"
         "../lib/macro/macro-types.rkt")

;; A minute of combat and construction at other bases fills the camera
;; budget. A builder is ready at the fourth as the old bids disappear.
(define (run sym #:tier [tier 'T1-core] #:change [change #f] #:window [window 320])
  (define start 10140)

  (define ctrl (make-human-attention-controller #:initial-cam-x 65.5 #:initial-cam-y 149.5))
  (define-values (race worker hall)
    (case sym
      [(missile-turret) (values 'Terran 'scv 'command-center)]
      [(photon-cannon) (values 'Protoss 'probe 'nexus)]
      [else (values 'Zerg 'drone 'hatchery)]))
  (define (observed x)
    (build-frame-perception
     start
     (for/list ([tag '(101 102)])
       (hasheq 'id tag 'type worker 'x x 'y 154.0 'order-ability-id 3666))
     (for/list ([p '((37.5 . 145.5) (65.5 . 149.5) (30.5 . 117.5) (92.5 . 151.5))] [id (in-naturals 1)])
       (hasheq 'id id 'type hall 'x (car p) 'y (cdr p) 'build-progress 1.0))
     '() '() #:race race))
  (define fp (observed 92.5))
  (define remote (observed 65.5))
  (define combat (list (camera-bid 'main-army 40.0 116.0 1.10 #t 12)
                       (camera-bid 'home-defense 65.5 149.5 1.18 #t 12)))
  (define (orders x tag)
    (macro-order->intent-cmds
     (macro-order 'build sym 1 'worker 'auto #f '(92.5 . 151.5) tier 'air-defense)
     (list tag) #:target-xy (cons x 158.0)))
  (define last-jump #f)
  (define sent '())
  (for ([frame (in-range (- start 1344) (+ start window) 4)])
    (define age (- frame start))
    (define pending
      (cond
        [(or (< age 0) (and (eq? change 'gap) (= age 120))) '()]
        [(and (eq? change 'worker) (>= age 120)) (orders 93.0 102)]
        [(and (eq? change 'site) (>= age 120)) (orders 95.0 101)]
        [else (orders 93.0 101)]))
    (define bids
      (if (and (>= age 0) (memq change '(raid-evac nuke-evac urgent-retreat strategic-recall)))
          (cons (camera-bid change 65.5 149.5 1.20 #t 12) combat)
          combat))
    (define sight
      (if (or (eq? change 'distant)
              (and (eq? change 'departed) (>= age 120)))
          remote fp))
    (define out
      (step-human-attention-controller!
       ctrl sight frame pending
       (if (< age 0) (cons (camera-bid 'base-build 30.5 130.0 0.80 #f 12) bids) bids)))
    (define fb (fairplay-step-result-feedback out))
    (define spm (attention-feedback-spm-rolling-60s fb))
    (when (zero? age) (check-true (> spm OVERDUE-MACRO-MAX-SPM)))
    (check-true (<= spm (fairplay-profile-rolling-60s-spm-cap (attention-controller-profile ctrl))))
    (when (fairplay-step-result-wire-camera-action out)
      (when last-jump (check-true (>= (- frame last-jump) FAIRPLAY-MIN-SACCADE-DWELL-LOOPS)))
      (set! last-jump frame))
    (for ([cmd (in-list (fairplay-step-result-wire-unit-commands out))])
      (check-true (attention-feedback-fixation-ready? fb))
      (check-equal? (fairplay-unit-cmd-unit-tags cmd) (intent-cmd-unit-tags (car pending)))
      (check-equal? (fairplay-unit-cmd-ability-id cmd) (intent-cmd-ability-id (car pending)))
      (check-equal? (fairplay-unit-cmd-target-x cmd) (intent-cmd-target-x (car pending)))
      (check-equal? (fairplay-unit-cmd-target-y cmd) (intent-cmd-target-y (car pending)))
      (check-true (< spm (fairplay-profile-rolling-60s-spm-cap (attention-controller-profile ctrl))))
      (set! sent (cons age sent))))
  (reverse sent))

(for ([sym '(spore-crawler missile-turret photon-cannon)])
  (test-case (format "A delayed ~a gets one visit with room to return" sym)
    (define sent (run sym #:window 260))
    (check-equal? (length sent) 1)
    (check-true (>= (car sent) URGENT-ECON-GLANCE-INTERVAL-LOOPS))))

(for ([change '(gap worker site)])
  (test-case (format "A change to the ~a restarts the wait" change)
    (define sent (run 'spore-crawler #:change change))
    (check-equal? (length sent) 1)
    (check-true (>= (car sent) (+ 120 URGENT-ECON-GLANCE-INTERVAL-LOOPS)))))

(test-case "The extra glance requires the builder and site on one screen"
  (for ([change '(distant departed)])
    (check-equal? (run 'spore-crawler #:change change) '())))

(test-case "An emitted construction order starts a fresh wait"
  (define sent (run 'spore-crawler))
  (check-equal? (length sent) 2)
  (check-true (>= (- (second sent) (first sent)) URGENT-ECON-GLANCE-INTERVAL-LOOPS)))

(test-case "Routine construction cannot use the delayed defense visit"
  (check-equal? (run 'spore-crawler #:tier 'T2-macro) '())
  (check-equal? (run 'evolution-chamber) '()))

(test-case "Emergency camera tasks retain priority"
  (for ([region '(raid-evac nuke-evac urgent-retreat strategic-recall)])
    ;; A normal visit still becomes possible when the rolling count falls.
    (check-equal? (run 'spore-crawler #:change region)
                  (run 'spore-crawler #:tier 'T2-macro #:change region))))

;; The placement is already in view. Centering on it would fit both
;; points, but the current camera still excludes the ungrouped worker.
(for ([race '(Zerg Protoss Terran)]
      [worker '(drone probe scv)]
      [building '(spawning-pool gateway barracks)])
  (test-case (format "Visit the offscreen ~a before placing a visible ~a" worker building)
    (define ctrl (make-human-attention-controller #:initial-cam-x 42.0 #:initial-cam-y 32.0))
    (define pending
      (macro-order->intent-cmds
       (macro-order 'build building 1 'worker 'auto #f '(38.5 . 32.0) 'T1-core 'production)
       '(101) #:target-xy (cons 38.5 32.0)))
    (define sent #f)
    (define saw-worker? #f)
    (for ([frame (in-range 910 990 4)] #:break sent)
      (define fp
        (build-frame-perception frame (list (hasheq 'id 101 'type worker 'x 28.0 'y 32.0))
                                '() '() '() #:race race))
      (define out (step-human-attention-controller! ctrl fp frame pending '()))
      (define fb (fairplay-step-result-feedback out))
      (for ([cmd (in-list (fairplay-step-result-wire-unit-commands out))])
        (check-true saw-worker?)
        (check-true (attention-feedback-fixation-ready? fb))
        (check-equal? (fairplay-unit-cmd-unit-tags cmd) '(101))
        (check-equal? (fairplay-unit-cmd-ability-id cmd) (intent-cmd-ability-id (car pending)))
        (check-equal? (fairplay-unit-cmd-target-x cmd) 38.5)
        (set! sent #t))
      (set! saw-worker? (in-fairplay-viewport? (attention-feedback-cam-x fb)
                                              (attention-feedback-cam-y fb) 28.0 32.0)))
    (check-true sent)))

(test-case "A partial builder dispatch binds only workers sent from the screen"
  (define ctrl (make-human-attention-controller #:initial-cam-x 32.0 #:initial-cam-y 32.0))
  (define fp
    (build-frame-perception
     112 (for/list ([tag '(101 102 103)] [x '(32.0 90.0 33.0)])
           (hasheq 'id tag 'type 'scv 'x x 'y 32.0))
     '() '() '() #:race 'Terran))
  (attention-controller-bind-control-group! ctrl 9 '(103))
  (define depart
    (make-intent-cmd #:source 'macro-build #:priority 2 #:squad-or-group-id 'base-build
                     #:unit-tags '(101 102) #:ability-id 16 #:target-kind 'point
                     #:target-x 110.0 #:target-y 110.0))
  (define result (step-human-attention-controller! ctrl fp 112 (list depart) '()))
  (check-equal? (map fairplay-unit-cmd-unit-tags (fairplay-step-result-wire-unit-commands result))
                '((101)))
  (define groups (attention-feedback-bound-control-group-tags (fairplay-step-result-feedback result)))
  (check-equal? (sort (hash-ref groups 9 '()) <) '(101 103)))
