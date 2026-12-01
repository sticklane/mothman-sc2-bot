#lang racket/base

;; =============================================================================
;; Layer 4.5 Human Camera & SPM Scheduler (`lib/fairplay/camera-scheduler.rkt`)
;;
;; Enforces:
;;   1. Hard rolling 60-second SPM ceiling (`<= 44.0` screens/min by default,
;;      matching Blizzard SCameraUpdateEvent jumps >= 12.0 tiles at >= 6 loops).
;;   2. Realistic human dwell locks (>= 32 loops / 1.43s routine dwell;
;;      >= 18 loops / 0.80s crisis override dwell with 90-loop override cd).
;;   3. Mandatory post-saccade visual fixation lock (4 loops = 178ms after any
;;      >= 12.0-tile camera jump before viewport-targeted clicks can fire).
;;   4. Periodic base-tour bids so owned bases receive camera visits for legal
;;      building binds, Warp-In, Inject/MULE/Chrono, and saturation transfers.
;; =============================================================================

(require racket/flonum
         racket/list
         racket/math
         "fairplay-types.rkt")

(provide camera-scheduler?
         make-camera-scheduler
         reset-camera-scheduler!
         camera-scheduler-cam-x
         camera-scheduler-cam-y
         camera-scheduler-focused-region-id
         camera-scheduler-fixation-ready?
         camera-scheduler-dwell-remaining-loops
         camera-scheduler-rolling-60s-spm
         camera-scheduler-total-moves
         camera-scheduler-spm-peak
         camera-scheduler-mark-base-visited!
         synthesize-base-tour-bids
         step-camera-scheduler!)

(define BASE-TOUR-INTERVAL-LOOPS 135) ; pro-data: ~6.0s periodic human base macro glance cadence
(define BASE-TOUR-BASE-SALIENCE 0.36) ; governor-param: baseline salience for due macro base tour
(define LOCAL-PAN-MIN-DIST 4.5) ; physics: ignore sub-4.5t jitter when target is already centered
(define SWITCH-HYSTERESIS-MARGIN 0.08) ; governor-param: salience margin required to leave active screen

(struct camera-scheduler
  (cam-x
   cam-y
   focused-region-id
   last-jump-frame
   dwell-until-frame
   last-crisis-override-frame
   last-pan-frame
   spm-jump-frames
   base-last-visited-ht
   offscreen-wait-since-ht
   total-emitted-cam-moves
   rolling-60s-spm-peak
   needs-wire-sync?)
  #:mutable
  #:transparent)

(define (make-camera-scheduler #:initial-x [ix 32.0] ; physics: default main-base spawn X
                               #:initial-y [iy 32.0] ; physics: default main-base spawn Y
                               #:initial-region [reg 'base-main])
  (camera-scheduler
   (exact->inexact ix)
   (exact->inexact iy)
   reg
   -100 ; physics: initialized fixated on starting main base at frame 0
   0
   -1000 ; governor-param: crisis override ready at match start
   -100 ; physics: local pan ready at match start
   '()
   (make-hasheq)
   (make-hasheq)
   0
   0.0
   #f))

(define (reset-camera-scheduler! sched
                                 #:initial-x [ix 32.0] ; physics: default spawn X
                                 #:initial-y [iy 32.0] ; physics: default spawn Y
                                 #:initial-region [reg 'base-main]
                                 #:sync-wire-cam? [sync-wire? #f])
  (set-camera-scheduler-cam-x! sched (exact->inexact ix))
  (set-camera-scheduler-cam-y! sched (exact->inexact iy))
  (set-camera-scheduler-focused-region-id! sched reg)
  (set-camera-scheduler-last-jump-frame! sched -100) ; physics: fixated at frame 0
  (set-camera-scheduler-dwell-until-frame! sched 0)
  (set-camera-scheduler-last-crisis-override-frame! sched -1000) ; governor-param: reset cd
  (set-camera-scheduler-last-pan-frame! sched -100) ; physics: reset pan cd
  (set-camera-scheduler-spm-jump-frames! sched '())
  (hash-clear! (camera-scheduler-base-last-visited-ht sched))
  (hash-clear! (camera-scheduler-offscreen-wait-since-ht sched))
  (set-camera-scheduler-total-emitted-cam-moves! sched 0)
  (set-camera-scheduler-rolling-60s-spm-peak! sched 0.0)
  (set-camera-scheduler-needs-wire-sync?! sched (and sync-wire? #t))
  (void))

(define (camera-scheduler-total-moves sched)
  (camera-scheduler-total-emitted-cam-moves sched))

(define (camera-scheduler-spm-peak sched)
  (camera-scheduler-rolling-60s-spm-peak sched))

(define (prune-spm-window! sched frame)
  (define cutoff (- frame FAIRPLAY-LOOPS-PER-MIN)) ; physics: 60s rolling window
  (define kept
    (filter (lambda (jf) (> jf cutoff))
            (camera-scheduler-spm-jump-frames sched)))
  (set-camera-scheduler-spm-jump-frames! sched kept)
  kept)

(define (camera-scheduler-rolling-60s-spm sched frame)
  (define kept (prune-spm-window! sched frame))
  (exact->inexact (length kept)))

(define (camera-scheduler-fixation-ready? sched profile frame)
  (>= (- frame (camera-scheduler-last-jump-frame sched))
      (fairplay-profile-post-jump-fixation-loops profile)))

(define (camera-scheduler-dwell-remaining-loops sched frame)
  (max 0 (- (camera-scheduler-dwell-until-frame sched) frame)))

(define (camera-scheduler-mark-base-visited! sched base-id frame)
  (hash-set! (camera-scheduler-base-last-visited-ht sched) base-id frame))

;; Generates low-priority human base-check camera bids for owned TownHalls that
;; have not been looked at in >= BASE-TOUR-INTERVAL-LOOPS (~6.0s).
(define (synthesize-base-tour-bids sched base-id-xy-list frame routine-dwell)
  (define visited-ht (camera-scheduler-base-last-visited-ht sched))
  (for/fold ([acc '()]) ([entry (in-list base-id-xy-list)])
    (define bid-sym (car entry))
    (define bx (cadr entry))
    (define by (cddr entry))
    (cond
      [(in-fairplay-viewport? (camera-scheduler-cam-x sched)
                              (camera-scheduler-cam-y sched)
                              bx by)
       (hash-set! visited-ht bid-sym frame)
       acc]
      [else
       (define last-v (hash-ref visited-ht bid-sym -1000)) ; pro-data: unvisited base sentinel
       (define age (- frame last-v))
       (if (>= age BASE-TOUR-INTERVAL-LOOPS) ; pro-data: base due for macro/saturation glance
           (let ([age-bonus (min 0.25 (* 0.0008 (exact->inexact (- age BASE-TOUR-INTERVAL-LOOPS))))]) ; governor-param: starvation boost
             (cons (camera-bid bid-sym
                               (exact->inexact bx)
                               (exact->inexact by)
                               (+ BASE-TOUR-BASE-SALIENCE age-bonus)
                               #f
                               routine-dwell)
                   acc))
           acc)])))

;; Deduplicate bids by region-id, keeping the highest-salience bid per region
;; and applying an aging boost to off-screen intents waiting for camera service.
(define (coalesce-camera-bids sched bids frame)
  (define by-reg (make-hasheq))
  (define wait-ht (camera-scheduler-offscreen-wait-since-ht sched))
  (define seen-offscreen (make-hasheq))
  (for ([b (in-list bids)])
    (define reg (camera-bid-region-id b))
    (define bx (camera-bid-focus-x b))
    (define by (camera-bid-focus-y b))
    (define onscreen?
      (in-fairplay-viewport? (camera-scheduler-cam-x sched)
                             (camera-scheduler-cam-y sched)
                             bx by))
    (define-values (age-boost wait-loops)
      (cond
        [onscreen?
         (hash-remove! wait-ht reg)
         (values 0.0 0)]
        [else
         (hash-set! seen-offscreen reg #t)
         (define since (hash-ref! wait-ht reg (lambda () frame)))
         (define waited (max 0 (- frame since)))
         (values (min 0.55 (* 0.004 (exact->inexact waited))) ; governor-param: anti-starvation boost beats non-crisis hysteresis
                 waited)]))
    (define overdue-macro?
      (and (not onscreen?)
           (memq reg '(base-expand base-build base-build-gas cg-macro-prod unbound-macro-sync base-macro))
           (>= wait-loops 112))) ; pro-data: >=5.0s overdue macro/expansion triggers brief crisis-eligible glance
    (define eff-sal (+ (camera-bid-salience b) age-boost))
    (define eff-crisis?
      (or (camera-bid-urgent-crisis? b) overdue-macro?))
    (define eff-dwell
      (if (and overdue-macro? (not (camera-bid-urgent-crisis? b)))
          18 ; pro-data: 18f brief crisis macro glance
          (camera-bid-min-dwell-loops b)))
    (define eff-bid
      (camera-bid reg bx by eff-sal eff-crisis? eff-dwell))
    (define prev (hash-ref by-reg reg #f))
    (when (or (not prev)
              (> eff-sal (camera-bid-salience prev))
              (and (camera-bid-urgent-crisis? eff-bid)
                   (not (camera-bid-urgent-crisis? prev))))
      (hash-set! by-reg reg eff-bid)))
  ;; Clean stale wait entries for regions that no longer request camera
  (for ([k (in-list (hash-keys wait-ht))])
    (unless (hash-has-key? seen-offscreen k)
      (hash-remove! wait-ht k)))
  (sort (hash-values by-reg)
        (lambda (a b)
          (cond
            [(not (eq? (camera-bid-urgent-crisis? a) (camera-bid-urgent-crisis? b)))
             (camera-bid-urgent-crisis? a)]
            [else (> (camera-bid-salience a) (camera-bid-salience b))]))))

;; Evaluates all camera bids for the current step and returns either `#f` or a
;; single `fairplay-camera-move`. Never violates rolling SPM or dwell locks.
(define (step-camera-scheduler! sched profile frame all-bids)
  ;; Handle match/rewind resets cleanly
  (when (and (< frame (camera-scheduler-last-jump-frame sched))
             (>= (camera-scheduler-last-jump-frame sched) 0))
    (reset-camera-scheduler! sched
                             #:initial-x (camera-scheduler-cam-x sched)
                             #:initial-y (camera-scheduler-cam-y sched)
                             #:initial-region (camera-scheduler-focused-region-id sched)))

  (define sync-needed? (camera-scheduler-needs-wire-sync? sched))
  (when sync-needed?
    (set-camera-scheduler-needs-wire-sync?! sched #f))

  (define spm-now (camera-scheduler-rolling-60s-spm sched frame))
  (when (> spm-now (camera-scheduler-rolling-60s-spm-peak sched))
    (set-camera-scheduler-rolling-60s-spm-peak! sched spm-now))

  (define ranked (coalesce-camera-bids sched all-bids frame))
  (define cam-mv
    (cond
      [(null? ranked) #f]
      [else
       (define cx (camera-scheduler-cam-x sched))
       (define cy (camera-scheduler-cam-y sched))
       ;; Highest salience currently inside the active viewport
       (define best-onscreen
         (for/first ([b (in-list ranked)]
                     #:when (in-fairplay-viewport? cx cy
                                                   (camera-bid-focus-x b)
                                                   (camera-bid-focus-y b)))
           b))
       (define best-overall (car ranked))
       (define bx (camera-bid-focus-x best-overall))
       (define by (camera-bid-focus-y best-overall))
       (define dist (fairplay-dist2d cx cy bx by))
       (cond
         ;; 1. Best target is already inside viewport (or < 12t local pan):
         [(< dist FAIRPLAY-SPM-MIN-JUMP-TILES)
          (set-camera-scheduler-focused-region-id! sched (camera-bid-region-id best-overall))
          (hash-remove! (camera-scheduler-offscreen-wait-since-ht sched)
                        (camera-bid-region-id best-overall))
          (cond
            ;; Smooth local edge-pan when target drifted near viewport edge (4.5..11.9t)
            [(and (>= dist LOCAL-PAN-MIN-DIST)
                  (not (in-fairplay-viewport? cx cy bx by 16.0 12.0)) ; physics: inner 16x12 comfort box
                  (>= (- frame (camera-scheduler-last-pan-frame sched))
                      FAIRPLAY-SMOOTH-PAN-CD-LOOPS))
             (set-camera-scheduler-cam-x! sched bx)
             (set-camera-scheduler-cam-y! sched by)
             (set-camera-scheduler-last-pan-frame! sched frame)
             (set-camera-scheduler-total-emitted-cam-moves!
              sched (add1 (camera-scheduler-total-emitted-cam-moves sched)))
             (fairplay-camera-move bx by #f)]
            [else #f])]

         ;; 2. Best target requires an off-screen saccade jump (>= 12.0t):
         [else
          (define spm-cap (fairplay-profile-rolling-60s-spm-cap profile))
          (define spm-headroom? (<= (+ spm-now 1.0) (+ spm-cap 1e-9))) ; governor-param: hard SPM ceiling
          (define dt-last-jump (- frame (camera-scheduler-last-jump-frame sched)))
          (define debounce-ok? (>= dt-last-jump FAIRPLAY-SPM-MIN-DT-LOOPS))
          (define routine-dwell-done? (>= frame (camera-scheduler-dwell-until-frame sched)))
          (define crisis-override-ok?
            (and (camera-bid-urgent-crisis? best-overall)
                 (>= dt-last-jump (fairplay-profile-min-crisis-dwell-loops profile))
                 (>= (- frame (camera-scheduler-last-crisis-override-frame sched))
                     (fairplay-profile-crisis-override-cd-loops profile))))
          (define beats-onscreen?
            (or (not best-onscreen)
                (and (camera-bid-urgent-crisis? best-overall)
                     (not (camera-bid-urgent-crisis? best-onscreen)))
                (> (camera-bid-salience best-overall)
                   (+ (camera-bid-salience best-onscreen) SWITCH-HYSTERESIS-MARGIN))))
          (cond
            [(and spm-headroom?
                  debounce-ok?
                  (or routine-dwell-done? crisis-override-ok?)
                  beats-onscreen?)
             (define req-dwell
               (max (if (and (not routine-dwell-done?) crisis-override-ok?)
                        (fairplay-profile-min-crisis-dwell-loops profile)
                        (fairplay-profile-min-routine-dwell-loops profile))
                    (camera-bid-min-dwell-loops best-overall)))
             (set-camera-scheduler-cam-x! sched bx)
             (set-camera-scheduler-cam-y! sched by)
             (set-camera-scheduler-focused-region-id! sched (camera-bid-region-id best-overall))
             (set-camera-scheduler-last-jump-frame! sched frame)
             (set-camera-scheduler-dwell-until-frame! sched (+ frame req-dwell))
             (when (and (not routine-dwell-done?) crisis-override-ok?)
               (set-camera-scheduler-last-crisis-override-frame! sched frame))
             (define new-jumps (cons frame (camera-scheduler-spm-jump-frames sched)))
             (set-camera-scheduler-spm-jump-frames! sched new-jumps)
             (define new-spm (exact->inexact (length new-jumps)))
             (when (> new-spm (camera-scheduler-rolling-60s-spm-peak sched))
               (set-camera-scheduler-rolling-60s-spm-peak! sched new-spm))
             (hash-remove! (camera-scheduler-offscreen-wait-since-ht sched)
                           (camera-bid-region-id best-overall))
             (set-camera-scheduler-total-emitted-cam-moves!
              sched (add1 (camera-scheduler-total-emitted-cam-moves sched)))
             (fairplay-camera-move bx by #f)]
            [else
             ;; Keep focused-region-id aligned with active on-screen work while dwelling
             (when best-onscreen
               (set-camera-scheduler-focused-region-id! sched (camera-bid-region-id best-onscreen)))
             #f])])]))
  (cond
    [cam-mv cam-mv]
    [sync-needed?
     (when (> frame 0) ; physics: hold 4-loop visual fixation lock on mid-replay scenario teleports
       (set-camera-scheduler-last-jump-frame! sched frame))
     (set-camera-scheduler-total-emitted-cam-moves!
      sched (add1 (camera-scheduler-total-emitted-cam-moves sched)))
     (fairplay-camera-move (camera-scheduler-cam-x sched)
                           (camera-scheduler-cam-y sched)
                           #f)]
    [else #f]))
