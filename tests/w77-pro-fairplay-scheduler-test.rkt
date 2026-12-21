#lang racket/base

;; =============================================================================
;; `tests/w77-pro-fairplay-scheduler-test.rkt`
;; Wave 77 First-Principles Pro Fair-Play & Event-Driven Attention/Micro Suite:
;;   1. W77-1: Event-driven task-completion camera release at 8f (357ms = 4f
;;      visual fixation + 4f post-action exit) even on 16f routine bids once
;;      on-screen tasks drain, vs continuous multi-second battle hold.
;;   2. W77-2: Zero 3.5t spatial combat point lockout -- fine 0.6..1.8t combat
;;      arc-steering & 4f Move<->Attack stutter-steps pass 100%, while <=0.35t
;;      stationary polling jitter & pinned border Overlords stay suppressed.
;;   3. W77-3: Dynamic FP-8b <4-unit specialist/pullback admission (12f gap when
;;      running mean >=6.0, <=32% sub-4 cap) + 2x empirical pro EPM/APM/SPM
;;      profile & tactical cadence unlocks.
;;   4. W77-4: Real human pro replay calibration pass vs strict superhuman
;;      off-screen / <8f teleport rejection.
;; =============================================================================

(require rackunit
         rackunit/text-ui
         racket/file
         racket/list
         racket/math
         racket/path
         racket/set
         "../lib/fairplay/fairplay-types.rkt"
         "../lib/fairplay/camera-scheduler.rkt"
         "../lib/fairplay/selection-batcher.rkt"
         "../lib/fairplay/human-attention-controller.rkt"
         "../lib/perception/frame-perception.rkt"
         "../lib/tactics/tactics-types.rkt"
         "../lib/tactics/squad-micro.rkt"
         "../tools/audit-human-fairplay.rkt")

(define (steps->trace step-pairs [init-xy '(32.0 . 32.0)])
  (define cam-x (car init-xy))
  (define cam-y (cdr init-xy))
  (define evs '())
  (define last-sel #f)
  (for ([pr (in-list step-pairs)])
    (define gl (car pr))
    (define sr (cdr pr))
    (define wc (fairplay-step-result-wire-camera-action sr))
    (when (fairplay-camera-move? wc)
      (set! cam-x (fairplay-camera-move-cam-x wc))
      (set! cam-y (fairplay-camera-move-cam-y wc))
      (set! evs (cons (fairplay-trace-ev gl 0 'cam-update (list cam-x cam-y)) evs)))
    (for ([cmd (in-list (fairplay-step-result-wire-unit-commands sr))])
      (define tags (fairplay-unit-cmd-unit-tags cmd))
      (unless (equal? tags last-sel)
        (set! last-sel tags)
        (set! evs (cons (fairplay-trace-ev gl 0 'sel-delta (list 10 (length tags) tags)) evs)))
      (define tk (fairplay-unit-cmd-target-kind cmd))
      (define tx (if (eq? tk 'point) (fairplay-unit-cmd-target-x cmd) #f))
      (define ty (if (eq? tk 'point) (fairplay-unit-cmd-target-y cmd) #f))
      (define ttag (if (eq? tk 'unit) (fairplay-unit-cmd-target-unit-tag cmd) 0))
      (set! evs
            (cons (fairplay-trace-ev
                   gl 0 'cmd
                   (list 'other tk tx ty ttag tags (fairplay-unit-cmd-ability-id cmd)))
                  evs))))
  (reverse evs))

(define w77-suite
  (test-suite
   "Wave 77 First-Principles Pro Fair-Play & Event-Driven Scheduler Suite"

   (test-case "An unfunded preview waits through combat without losing the builder's place"
     (define profile (make-pro-fairplay-profile 'Terran))
     (define fight (camera-bid 'main-army 32.0 32.0 1.08 #t 28))
     (define preview (build-preview-bid 'base-build 90.0 90.0 0.88 #f 12))
     (define funded (camera-bid 'base-build 90.0 90.0 0.88 #f 12))
     (define (first-visit build battles)
       (define sched (make-camera-scheduler #:initial-region 'main-army))
       (for/first ([frame (in-range 4 145 4)]
                   #:when (begin
                            (step-camera-scheduler! sched profile frame
                                                    (cons (build frame) battles))
                            (= (camera-scheduler-cam-x sched) 90.0)))
         frame))
     (check-false (first-visit (lambda (_) preview) (list fight)))
     (check-true (exact-positive-integer? (first-visit (lambda (_) preview) '())))
     (check-true (< (first-visit (lambda (_) funded) (list fight)) 100))
     (check-equal? (first-visit (lambda (f) (if (< f 100) preview funded)) (list fight)) 100))

   (test-case "W77-1: Event-driven task-completion camera release at 8f (357ms) vs continuous battle hold"
     (check-equal? FAIRPLAY-MIN-SACCADE-DWELL-LOOPS 8)
     (check-equal? FAIRPLAY-POST-TASK-EXIT-LOOPS 4)
     (check-equal? OVERDUE-MACRO-GLANCE-DWELL-LOOPS 8)

     (define ctrl (make-human-attention-controller #:profile (make-pro-fairplay-profile 'Protoss)
                                                   #:initial-cam-x 110.0 #:initial-cam-y 110.0))
     (define stalkers
       (for/list ([i (in-range 8)])
         (hash 'id (+ 10101 i) 'type 'stalker 'x (+ 108.0 (* 0.4 i)) 'y 110.0
               'hp 80 'max-hp 80 'shield 80 'max-shield 80)))
     (define nexuses
       (list (hash 'id 10001 'type 'nexus 'x 32.0 'y 32.0 'build-progress 1.0)
             (hash 'id 10002 'type 'nexus 'x 60.0 'y 36.0 'build-progress 1.0)))
     (attention-controller-bind-control-group! ctrl 4 '(10001 10002))
     (attention-controller-bind-control-group! ctrl 1 (map (lambda (u) (hash-ref u 'id)) stalkers))

     ;; Routine 16f P1 build at Main (34, 34) while peacetime main-army marches at (110, 110):
     ;; Wait 32f -> jump home at f=36 (even though bid asked for routine-dwell=16!),
     ;; place Pylon (881) at f=40 (+4f fixation), and release via task-completion at f=44 (+8f total = 357ms)!
     (define pylon-it
       (make-intent-cmd #:source 'macro-build #:priority 1 #:squad-or-group-id 'base-build
                        #:unit-tags '(10201) #:ability-id 881 #:target-kind 'point
                        #:target-x 34.0 #:target-y 34.0))
     (define home-jump-f #f)
     (define pylon-fire-f #f)
     (define army-return-f #f)
     (define rec '())

     (define builder (hash 'id 10201 'type 'probe 'x 33.0 'y 34.0))
     (for ([frame (in-range 4 160 4)])
       (define fp (build-frame-perception frame (cons builder stalkers) nexuses '() '() #:race 'Protoss))
       (define active-fight? (>= frame 60))
       (define army-bid
         (list (make-camera-bid #:region-id 'main-army #:focus-x 110.0 #:focus-y 110.0
                                #:salience (if active-fight? 1.05 0.72)
                                #:urgent-crisis? active-fight?
                                #:min-dwell-loops 24)))
       (define its (if pylon-fire-f '() (list pylon-it)))
       (define r (step-human-attention-controller! ctrl fp frame its army-bid))
       (set! rec (cons (cons frame r) rec))
       (define wc (fairplay-step-result-wire-camera-action r))
       (define fb (fairplay-step-result-feedback r))
       (when (and (fairplay-camera-move? wc)
                  (not home-jump-f)
                  (< (fairplay-dist2d (fairplay-camera-move-cam-x wc)
                                      (fairplay-camera-move-cam-y wc)
                                      34.0 34.0)
                     3.0))
         (set! home-jump-f frame))
       (for ([c (in-list (fairplay-step-result-wire-unit-commands r))])
         (when (= (fairplay-unit-cmd-ability-id c) 881)
           (set! pylon-fire-f frame)))
       (when (and pylon-fire-f
                  (not army-return-f)
                  (> frame pylon-fire-f)
                  (< (fairplay-dist2d (attention-feedback-cam-x fb)
                                      (attention-feedback-cam-y fb)
                                      110.0 110.0)
                     2.0))
         (set! army-return-f frame))
       ;; Once active fight starts at f>=60 with no overdue home tasks, camera holds battle continuously
       (when (>= frame 64)
         (check-true (< (fairplay-dist2d (attention-feedback-cam-x fb)
                                         (attention-feedback-cam-y fb)
                                         110.0 110.0)
                        2.0)
                     "Active battle must hold continuous camera focus without premature release")))

     (check-true (integer? home-jump-f))
     (check-equal? pylon-fire-f (+ home-jump-f 4))
     (check-equal? (- army-return-f home-jump-f) 8
                   "Completed home build glance must release at T+8 (357ms) instead of waiting 16f")
     (define aud
       (audit-event-trace-fairplay (steps->trace (reverse rec) '(110.0 . 110.0))
                                   160 #:initial-cam-xy '(110.0 . 110.0)
                                   #:combat-army-count 8 #:strict-bot? #t))
     (check-equal? (hash-ref (hash-ref aud 'metrics) 'short_dwell_violations) 0)
     (check-equal? (hash-ref (hash-ref aud 'metrics) 'fixation_lock_violations) 0)
     (check-equal? (hash-ref (hash-ref aud 'metrics) 'offscreen_viewport_violations) 0))

   (test-case "W77-2: Sub-2-tile (0.6..1.8t) combat arc-steering & 4f Move<->Attack stutter-step pass 100% without 3.5t lockout"
     (check-equal? COMBAT-PT-JITTER-DEDUP-DIST-TILES 0.35)
     (define ctrl (make-human-attention-controller #:profile (make-pro-fairplay-profile 'Protoss)
                                                   #:initial-cam-x 90.0 #:initial-cam-y 90.0))
     (define army-tags '(20101 20102 20103 20104 20105 20106 20107 20108))
     (define fp
       (build-frame-perception
        100
        (for/list ([t (in-list army-tags)] [k (in-naturals)])
          (hash 'id t 'type 'stalker 'x (+ 88.0 (* 0.3 k)) 'y 90.0 'hp 80 'max-hp 80 'shield 80 'max-shield 80))
        '() '() '() #:race 'Protoss))

     ;; 1. Consecutive 8f (pro p50=9f rhythm) Move (16) arc-steering adjustments of 0.6t and 1.1t
     ;;    plus immediate 4f >1.5t (1.8t) urgent dodge inside the same 2.0t..3.5t envelope ALL pass!
     (define r100
       (step-human-attention-controller!
        ctrl fp 100
        (list (make-intent-cmd #:source 'tactical-viewport #:priority 2 #:squad-or-group-id 'main-army
                               #:unit-tags army-tags #:ability-id 16 #:target-kind 'point
                               #:target-x 92.0 #:target-y 90.0))))
     (define r108
       (step-human-attention-controller!
        ctrl fp 108
        (list (make-intent-cmd #:source 'tactical-viewport #:priority 2 #:squad-or-group-id 'main-army
                               #:unit-tags army-tags #:ability-id 16 #:target-kind 'point
                               #:target-x 92.6 #:target-y 90.0))))
     (define r116
       (step-human-attention-controller!
        ctrl fp 116
        (list (make-intent-cmd #:source 'tactical-viewport #:priority 2 #:squad-or-group-id 'main-army
                               #:unit-tags army-tags #:ability-id 16 #:target-kind 'point
                               #:target-x 92.6 #:target-y 91.1))))
     (define r120-dodge
       (step-human-attention-controller!
        ctrl fp 120
        (list (make-intent-cmd #:source 'tactical-viewport #:priority 2 #:squad-or-group-id 'main-army
                               #:unit-tags army-tags #:ability-id 16 #:target-kind 'point
                               #:target-x 94.4 #:target-y 91.1))))
     (check-equal? (length (fairplay-step-result-wire-unit-commands r100)) 1)
     (check-equal? (length (fairplay-step-result-wire-unit-commands r108)) 1
                   "0.6t combat arc-steering at +8f must NOT be killed by 3.5t or 2.0t bucket dedup")
     (check-equal? (length (fairplay-step-result-wire-unit-commands r116)) 1
                   "1.1t combat concave adjustment at +8f must emit cleanly")
     (check-equal? (length (fairplay-step-result-wire-unit-commands r120-dodge)) 1
                   "1.8t (>1.5t) urgent dodge at +4f must emit immediately")

     ;; 2. Stationary <=0.35t identical-ability polling even after +8f IS suppressed
     (define r128-noop
       (step-human-attention-controller!
        ctrl fp 128
        (list (make-intent-cmd #:source 'tactical-viewport #:priority 2 #:squad-or-group-id 'main-army
                               #:unit-tags army-tags #:ability-id 16 #:target-kind 'point
                               #:target-x 94.55 #:target-y 91.20))))
     (check-equal? (fairplay-step-result-wire-unit-commands r128-noop) '()
                   "<=0.35t stationary polling duplicate must be suppressed")

     ;; 3. Move (16) -> Attack (23) -> Move (16) stutter-step at 0.0t target shift passes every 4f!
     (define r132-atk
       (step-human-attention-controller!
        ctrl fp 132
        (list (make-intent-cmd #:source 'tactical-viewport #:priority 2 #:squad-or-group-id 'main-army
                               #:unit-tags army-tags #:ability-id 23 #:target-kind 'point
                               #:target-x 94.55 #:target-y 91.20))))
     (define r136-kite
       (step-human-attention-controller!
        ctrl fp 136
        (list (make-intent-cmd #:source 'tactical-viewport #:priority 2 #:squad-or-group-id 'main-army
                               #:unit-tags army-tags #:ability-id 16 #:target-kind 'point
                               #:target-x 90.4 #:target-y 90.0))))
     (check-equal? (map fairplay-unit-cmd-ability-id (fairplay-step-result-wire-unit-commands r132-atk)) '(23))
     (check-equal? (map fairplay-unit-cmd-ability-id (fairplay-step-result-wire-unit-commands r136-kite)) '(16)))

   (test-case "W77-3: Dynamic <4-unit specialist/pullback admission (12f gap when avg>=6.0) & 2x pro profile bounds"
     (define prof (make-pro-fairplay-profile 'Terran))
     (check-equal? (fairplay-profile-rolling-60s-apm-cap prof) 540.0)
     (check-equal? (fairplay-profile-rolling-5s-burst-apm-cap prof) 900.0)
     (check-equal? (fairplay-profile-rolling-60s-epm-cap prof) 260.0)
     (check-equal? (fairplay-profile-rolling-60s-spm-cap prof) 62.0)
     (check-equal? (fairplay-profile-minimap-cmd-cd-loops prof) 20)
     (check-equal? OFFSCREEN-SQUAD-CADENCE-FRAMES 20)
     (check-equal? ONSCREEN-MICRO-BEAT-FRAMES 6)

     (define ctrl (make-human-attention-controller #:profile prof
                                                   #:initial-cam-x 80.0 #:initial-cam-y 80.0))
     (define m-tags '(30101 30102 30103 30104 30105 30106 30107 30108 30109 30110))
     (define fp
       (build-frame-perception
        200
        (for/list ([t (in-list m-tags)] [k (in-naturals)])
          (hash 'id t 'type 'marine 'x (+ 78.0 (* 0.35 k)) 'y 80.0 'hp 45 'max-hp 45))
        '() '() '() #:race 'Terran))

     ;; Emit five 10-Marine squad batches so running 8+ mean batch size = 10.0 (>= 6.0) and 2/7 = 28.6% <= 32%
     (for ([k (in-range 5)])
       (define f (+ 196 (* 4 k)))
       (define r
         (step-human-attention-controller!
          ctrl fp f
          (list (make-intent-cmd #:source 'tactical-viewport #:priority 2 #:squad-or-group-id 'main-army
                                 #:unit-tags m-tags #:ability-id 23 #:target-kind 'point
                                 #:target-x (+ 80.0 (* 1.8 k)) #:target-y 80.0))))
       (check-equal? (length (fairplay-step-result-wire-unit-commands r)) 1))

     ;; Now two 2-Marine wounded pullback commands spaced 12f apart (f=220 and f=232, < old 64f gap!) BOTH pass
     (define r220
       (step-human-attention-controller!
        ctrl fp 220
        (list (make-intent-cmd #:source 'tactical-viewport #:priority 1 #:squad-or-group-id 'main-army
                               #:unit-tags '(30101 30102) #:ability-id 16 #:target-kind 'point
                               #:target-x 74.0 #:target-y 80.0))))
     (define r232
       (step-human-attention-controller!
        ctrl fp 232
        (list (make-intent-cmd #:source 'tactical-viewport #:priority 1 #:squad-or-group-id 'main-army
                               #:unit-tags '(30103 30104) #:ability-id 16 #:target-kind 'point
                               #:target-x 73.0 #:target-y 80.0))))
     (check-equal? (length (fairplay-step-result-wire-unit-commands r220)) 1)
     (check-equal? (length (fairplay-step-result-wire-unit-commands r232)) 1
                   "Dynamic 12f sub-4 gap must admit 2-unit wounded pullback when running batch mean >= 6.0")

     (define aud
       (audit-event-trace-fairplay
        (steps->trace (list (cons 220 r220) (cons 232 r232)) '(80.0 . 80.0))
        300 #:initial-cam-xy '(80.0 . 80.0) #:combat-army-count 3 #:strict-bot? #t))
     (check-true (hash-ref aud 'pass)))

   (test-case "W77-4: Strict bot auditor blocks <8f saccade & off-screen teleport while calibrated pro corpus replays pass"
     ;; 1. Synthetic <8f (6f >= 6f debounce, < 8f saccade floor) bounce + off-screen viewport build MUST fail strict-bot?=#t
     (define bad-evs
       (list (fairplay-trace-ev 100 0 'cam-update '(64.0 64.0))
             (fairplay-trace-ev 106 0 'cam-update '(96.0 96.0)) ; 6f >= 6f debounce, < 8f short dwell!
             (fairplay-trace-ev 120 0 'sel-delta '(10 1 (501)))
             (fairplay-trace-ev 120 0 'cmd '(viewport-action point 32.0 32.0 0 (501) 881)))) ; off-screen build!
     (define bad-aud
       (audit-event-trace-fairplay bad-evs 200 #:initial-cam-xy '(32.0 . 32.0) #:strict-bot? #t))
     (check-false (hash-ref bad-aud 'pass))
     (check-false (hash-ref (hash-ref bad-aud 'gates) 'FP7_HUMAN_SPM_AND_FIXATION_DWELL))
     (check-false (hash-ref (hash-ref bad-aud 'gates) 'FP8_VIEWPORT_LOCALITY_AND_BATCHING))

     ;; 2. When replays/pro_corpus is present locally, verify real >=200-APM pro replays pass human calibration
     (define pro-dir (build-path "replays" "pro_corpus"))
     (when (directory-exists? pro-dir)
       (define rps
         (sort (find-files (lambda (p)
                             (and (file-exists? p)
                                  (regexp-match? #rx"\\.SC2Replay$" (path->string p))
                                  (> (file-size p) 10000)))
                           pro-dir)
               string<? #:key path->string))
       (define valid-rep
         (for/or ([rp (in-list (take rps (min 5 (length rps))))])
           (define r (audit-replay-fairplay (path->string rp) #:strict-all-players? #f))
           (and (hash? r) (pair? (hash-ref r 'players '())) r)))
       (when valid-rep
         (for ([pa (in-list (hash-ref valid-rep 'players '()))])
           (define gs (hash-ref pa 'gates))
           (check-true (hash-ref gs 'FP6_HUMAN_EPM_AND_SPAM_RATIO))
           (check-true (hash-ref gs 'FP7_HUMAN_SPM_AND_FIXATION_DWELL))))))))

(unless (= (run-tests w77-suite) 0)
  (exit 1))
(printf "[W77_PRO_FAIRPLAY_SCHEDULER_TESTS] ALL PASSED\n")
