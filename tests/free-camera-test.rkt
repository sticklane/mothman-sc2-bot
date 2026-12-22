#lang racket/base

(require rackunit
         racket/list
         "../lib/fairplay/human-attention-controller.rkt"
         "../lib/perception/frame-perception.rkt"
         "../lib/tactics/tactics-types.rkt")

(define (unit tag type x [display 1])
  (hasheq 'tag tag 'type type 'x x 'y 32.0 'display-type display 'hp 45.0))
(define halls (list (unit 12 'command-center 64.0) (unit 11 'command-center 32.0)))
(define (view frame [enemies (list (unit 6 'stalker 150.0))])
  (build-frame-perception
   frame (list (unit 1 'scv 31.0) (unit 2 'marine 94.0) (unit 3 'marine 96.0)
               (hash-set (unit 4 'marine 180.0) 'in-transit? #t))
   halls enemies (list (unit 5 'pylon 120.0 2)) #:race 'Terran))
(define (cam-x result)
  (fairplay-camera-move-cam-x (fairplay-step-result-wire-camera-action result)))

(parameterize ([current-free-camera? #t])
  (test-case "Every occupied area gets a turn even with zero budget"
    (define ctrl
      (make-human-attention-controller
       #:profile (make-pro-fairplay-profile #:rolling-60s-apm-cap 0.0
                                            #:rolling-60s-epm-cap 0.0
                                            #:rolling-60s-spm-cap 0.0)))
    (define (step f [fp (view f)])
      (step-human-attention-controller! ctrl fp f '()
                                        (list (camera-bid 'emergency 10.0 10.0 1.0 #t 100))))
    (check-equal? (for/list ([f (in-range 5)]) (cam-x (step f)))
                  '(32.0 64.0 94.0 150.0 32.0))
    (define tel (attention-controller-telemetry ctrl))
    (check-equal? (fairplay-telemetry-total-emitted-cam-moves tel) 5)
    (check-equal? (fairplay-telemetry-total-replay-apm-events tel) 0)
    (check-equal? (fairplay-telemetry-total-estimated-epm-events tel) 0)
    (check-equal? (fairplay-telemetry-rolling-60s-spm-peak tel) 0.0)
    (check-equal? (cam-x (step 5)) 64.0)
    (check-equal? (cam-x (step 6)) 94.0)
    (check-equal? (cam-x (step 7 (view 7 (list (unit 6 'stalker 150.0 2))))) 32.0)
    (reset-human-attention-controller! ctrl)
    (check-equal? (cam-x (step 8)) 32.0)
    (check-false (fairplay-step-result-wire-camera-action
                  (step 9 (build-frame-perception 9 null null null null)))))

  (test-case "Use the latest visible position even after losing every town hall"
    (define ctrl (make-human-attention-controller))
    (define (step f x)
      (define fp
        (build-frame-perception
         f (list (unit 1 'marine 15.0)) null
         (list (hash-set (unit 2 'stalker 48.0) 'is-shimmer? #t)
               (unit 4 'stalker x))
         (list (hash-set (unit 3 'pylon 80.0) 'snapshot? #t))))
      (cam-x (step-human-attention-controller! ctrl fp f null)))
    (check-equal? (step 100 100.0) 15.0)
    (check-equal? (step 101 120.0) 120.0)
    (check-equal? (step 102 130.0) 15.0)
    (check-equal? (step 1 140.0) 15.0))

  (test-case "Raw unit orders share the event cap independently of the tour"
    (define ctrl
      (make-human-attention-controller
       #:profile (make-pro-fairplay-profile #:rolling-60s-apm-cap 2.0)))
    (define (move tags x priority)
      (make-intent-cmd #:source 'tactical-squad #:squad-or-group-id 'main-army
                       #:unit-tags tags #:ability-id 16 #:priority priority
                       #:target-kind 'point #:target-x x #:target-y 72.5))
    (define step
      (step-human-attention-controller!
       ctrl (view 600) 600 (list (move '(2 4 6 999) 130.5 0) (move '(3) 70.25 1)
                                 (move '(1) 31.0 2))))
    (define cmds (fairplay-step-result-wire-unit-commands step))
    (check-equal? (map fairplay-unit-cmd-unit-tags cmds) '((2) (3)))
    (check-equal? (map fairplay-unit-cmd-target-x cmds) '(130.5 70.25))
    (check-true (emitted-cmd-sig-present? (fairplay-step-result-emitted-cmd-sigs step) 3 16))
    (check-equal? (cam-x step) 32.0)
    (define tel (attention-controller-telemetry ctrl))
    (check-equal? (fairplay-telemetry-total-replay-apm-events tel) 2)
    (check-equal? (fairplay-telemetry-total-estimated-epm-events tel) 2)
    (check-equal? (fairplay-telemetry-offscreen-queued-for-cam tel) 0)
    (define budget (attention-feedback->tactical-budget (attention-controller-feedback ctrl)))
    (check-true (fairplay-tactical-budget-camera-fixated? budget))
    (check-equal? (fairplay-tactical-budget-viewport-w budget) +inf.0)
    (check-equal? (fairplay-tactical-budget-max-onscreen-batches budget) 0)
    (define next (step-human-attention-controller! ctrl (view 601) 601 (list (move '(1) 31.0 0))))
    (check-equal? (cam-x next) 64.0)
    (check-equal? (fairplay-step-result-wire-unit-commands next) '())))
