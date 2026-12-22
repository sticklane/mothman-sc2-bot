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
         (struct-out field-camera-bid)
         current-field-scheduling
         build-preview-bid
         staged-idle-transfer-bid
         budget-wait-bid
         delayed-defense-bid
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
         camera-scheduler-notify-screen-status!
         synthesize-base-tour-bids
         step-camera-scheduler!
         move-free-camera!
         FAIRPLAY-MIN-SACCADE-DWELL-LOOPS
         FAIRPLAY-POST-TASK-EXIT-LOOPS
         BASE-TOUR-INTERVAL-LOOPS
         OVERDUE-BUILD-WAIT-LOOPS
         OVERDUE-UNBOUND-SYNC-WAIT-LOOPS
         OVERDUE-UNBOUND-SYNC-MAX-SPM
         UNBOUND-SYNC-GLANCE-DWELL-LOOPS
         STARVED-UNBOUND-SYNC-OVERRIDE-WAIT-LOOPS
         STARVED-UNBOUND-SYNC-OVERRIDE-MAX-SPM
         TRANSIENT-BUILD-WAIT-KEEP-LOOPS
         OVERDUE-WARP-WAIT-LOOPS
         OVERDUE-MACRO-WAIT-LOOPS
         OVERDUE-MACRO-GLANCE-DWELL-LOOPS
         OVERDUE-MACRO-MAX-SPM
         ACTIVE-COMBAT-GLANCE-ALLOW-LOOPS
         ACTIVE-COMBAT-ROUTINE-SALIENCE-CAP
         EMERGENCY-CRISIS-GLANCE-DWELL-LOOPS
         URGENT-ECON-GLANCE-INTERVAL-LOOPS
         URGENT-ECON-GLANCE-MAX-SPM
         URGENT-ECON-GLANCE-DWELL-LOOPS
         NOVA-BALL-HOLD-MAX-LOOPS
         NOVA-BALL-CRISIS-MIN-SALIENCE
         ACTIVE-BATTLE-CASTER-HOLD-LOOPS
         HIGH-STAKES-BATTLE-CRISIS-MIN-SALIENCE
         HIGH-STAKES-BATTLE-CRISIS-MIN-DWELL-LOOPS
         URGENT-RETREAT-BATTLE-MIN-SALIENCE
         high-stakes-battle-crisis-bid?
         active-urgent-retreat-or-battle-bid?)

;; The controller verifies a continuous request from the same worker.
;; Both types share one visit budget, separate from routine base tours.
(struct delayed-worker-bid camera-bid () #:transparent)
(struct staged-idle-transfer-bid delayed-worker-bid () #:transparent)
(struct delayed-defense-bid delayed-worker-bid () #:transparent)
(struct budget-wait-bid camera-bid () #:transparent)
(struct build-preview-bid camera-bid () #:transparent)
(struct field-camera-bid camera-bid (unit-tags) #:transparent)

;; Waits follow the units across camera label changes. A completed field
;; visit may yield once its pending work and post-action delay are clear.
(define current-field-scheduling
  (make-parameter 'handoff
                  (lambda (policy)
                    (unless (memq policy '(region units handoff))
                      (raise-argument-error 'current-field-scheduling
                                            "(or/c 'region 'units 'handoff)" policy))
                    policy)))

(define BASE-TOUR-INTERVAL-LOOPS 96) ; pro-data: ~4.3s periodic human base macro glance cadence
(define BASE-TOUR-BASE-SALIENCE 0.36) ; governor-param: baseline salience for due macro base tour
(define OVERDUE-BUILD-WAIT-LOOPS 32) ; pro-data: 1.43s (32f) max off-screen build/proxy wait before camera glance
(define OVERDUE-UNBOUND-SYNC-WAIT-LOOPS 28) ; pro-data: 1.25s (28f) max wait before camera flicks to bind newly ready off-screen producer
(define OVERDUE-UNBOUND-SYNC-MAX-SPM 60.0) ; pro-data: allow unbound producer bind glance up to <= 60.0 rolling SPM
(define UNBOUND-SYNC-GLANCE-DWELL-LOOPS 8) ; pro-data: 8f (0.36s) producer bind glance request dwell (4f fixation + 4f exit)
(define OVERDUE-PRODUCER-SYNC-PRIORITY-BONUS 0.06) ; governor-param: priority boost for overdue completed producer bind over routine warp/build
(define PRODUCER-SYNC-MIN-SALIENCE 0.85) ; governor-param: salience threshold distinguishing completed producer/tech sync from TownHall sync
(define OVERDUE-WARP-WAIT-LOOPS 60) ; pro-data: ~2.7s max off-screen Protoss Warp-In wait before Pylon glance
(define OVERDUE-MACRO-WAIT-LOOPS 80) ; pro-data: ~3.6s max off-screen macro/saturation wait before home glance
(define OVERDUE-MACRO-GLANCE-DWELL-LOOPS 8) ; pro-data: 0.36s (8f = 357ms physiological saccade floor) brief human macro/saturation glance dwell
(define OVERDUE-MACRO-GLANCE-CD-LOOPS 64) ; pro-data: ~2.9s min interval between routine macro glances keeps match-wide mean <= 48.0 SPM
(define OVERDUE-MACRO-MAX-SPM 44.0) ; pro-data: <= 44.0 rolling SPM ceiling for routine macro glances preserves match-wide mean <= 48.0 and combat reserve
(define OVERDUE-MACRO-SALIENCE-FLOOR 1.08) ; governor-param: beats on-screen P0/P1 distant army + 0.08 hysteresis
(define HOME-DEFENSE-ACTIVE-SALIENCE 0.75) ; governor-param: active on-screen home-defense salience floor
(define HOME-DEFENSE-GLANCE-ALLOW-LOOPS 48) ; pro-data: 2.14s active home-defense dwell before brief Warp/Build glance
(define ACTIVE-COMBAT-GLANCE-ALLOW-LOOPS 52) ; pro-data: 2.32s (52f) active main-army battle dwell before 8f emergency glance (>85% battle camera presence)
(define ACTIVE-COMBAT-GLANCE-CD-LOOPS 48) ; pro-data: >=2.14s (48f) minimum cooldown between 8f emergency glances during decisive combat
(define ACTIVE-COMBAT-ROUTINE-SALIENCE-CAP 0.88) ; governor-param: <=0.88 salience ceiling for routine base tour / P2 saturation during active combat
(define EMERGENCY-CRISIS-GLANCE-DWELL-LOOPS 8) ; pro-data: 8f (0.36s) emergency P0 build/warp/inject glance request dwell
(define URGENT-ECON-GLANCE-INTERVAL-LOOPS 134) ; pro-data: 6.0s (134f) minimum cadence for base-1..4 economy glances during standoffs
(define URGENT-ECON-GLANCE-MAX-SPM 48.0) ; pro-data: <=48.0 rolling SPM ceiling for base-1..4 combat economy glances
(define URGENT-ECON-GLANCE-DWELL-LOOPS 8) ; pro-data: 8f (0.36s) brief base-1..4 economy glance request dwell
(define URGENT-ECON-GLANCE-MIN-SALIENCE 0.78) ; governor-param: P0/P1 idle-worker/geyser salience floor (> P2 0.62 routine sat/tour)
(define COMBAT-EXPAND-GLANCE-WAIT-LOOPS 48) ; pro-data: 2.14s (48f) off-screen expansion/build wait before brief combat glance
(define COMBAT-EXPAND-GLANCE-MAX-SPM 54.0) ; pro-data: <=54.0 rolling SPM ceiling for combat build/warp/expand glance
(define TRANSIENT-EXPAND-WAIT-KEEP-LOOPS 24) ; pro-data: <24f (~1.1s) transient <300M flicker retention for base-expand
(define TRANSIENT-BUILD-WAIT-KEEP-LOOPS 24) ; pro-data: <24f (~1.1s) transient mineral-dip wait retention for build/warp intents
(define STARVED-UNBOUND-SYNC-OVERRIDE-WAIT-LOOPS 268) ; pro-data: 12.0s (268f) max combat starvation before forced CG 5..8 bind glance
(define STARVED-UNBOUND-SYNC-OVERRIDE-MAX-SPM 55.0) ; pro-data: <=55.0 rolling SPM ceiling for forced combat CG 5..8 bind glance
(define NOVA-BALL-HOLD-MAX-LOOPS 50) ; physics: 2.23s (>= 48f SC2 DisruptorPhased lifetime) max Nova focus hold
(define NOVA-BALL-CRISIS-MIN-SALIENCE 0.98) ; governor-param: P0 crisis salience threshold for active Nova ball
(define ACTIVE-BATTLE-CASTER-HOLD-LOOPS 112) ; physics: 5.0s (112f) high-stakes spellcaster / >=1500-val battle crisis glance hold
(define HIGH-STAKES-BATTLE-CRISIS-MIN-SALIENCE 1.12) ; governor-param: >=1.12 salience signals active spellcaster / >=1500-val battle crisis
(define HIGH-STAKES-BATTLE-CRISIS-MIN-DWELL-LOOPS 36) ; pro-data: >=36f crisis request dwell signals high-stakes active battle
(define URGENT-RETREAT-BATTLE-MIN-SALIENCE 0.96) ; governor-param: >=0.96 active urgent retreat / battle crisis beats routine macro glances
(define PERIMETER-WATCH-MIN-FRAME 5376) ; pro-data: >= 4.0m match duration before 1-base perimeter scout checks
(define PERIMETER-WATCH-INTERVAL-LOOPS 160) ; pro-data: ~7.1s (~8.4 SPM) routine 1-base perimeter check interval
(define PERIMETER-WATCH-FORCE-LOOPS 224) ; governor-param: ~10.0s max 0-jump siege lock before brief perimeter glance
(define PERIMETER-WATCH-MAX-SPM 12.0) ; governor-param: only emit perimeter-watch when rolling 60s SPM < 12.0
(define PERIMETER-WATCH-STEP-TILES 18.0) ; physics: >= 12.0t camera shift toward map center (72, 72)
(define PERIMETER-WATCH-DWELL-LOOPS 24) ; pro-data: 1.07s perimeter scout dwell
(define PERIMETER-WATCH-SALIENCE 0.94) ; governor-param: beats non-crisis 1-base staging salience + hysteresis
(define MAP-CENTER-COORD 72.0) ; physics: canonical mid-map reference coordinate
(define PERIMETER-COORD-MIN 20.0) ; physics: safe camera margin inside map bounds
(define PERIMETER-COORD-MAX 140.0) ; physics: safe camera margin inside map bounds
(define SNAPSHOT-GAP-RESET-LOOPS 64) ; physics: > 64f step jump marks synthetic scenario/snapshot teleport
(define LOCAL-PAN-MIN-DIST 4.5) ; physics: ignore sub-4.5t jitter when target is already centered
(define LOCAL-PAN-MAX-DIST 11.5) ; physics: <11.5t ceiling for local smooth pan so SC2 fixed-point quantization never crosses 12.0t SPM jump threshold
(define SWITCH-HYSTERESIS-MARGIN 0.08) ; governor-param: salience margin required to leave active screen

(define (base-macro-region? reg)
  (and (symbol? reg)
       (or (eq? reg 'base-macro)
           (let ([s (symbol->string reg)])
             (and (>= (string-length s) 11) ; governor-param: "base-macro-" prefix length
                  (string=? (substring s 0 11) "base-macro-")))))) ; governor-param: per-base macro region prefix

(define (unbound-sync-region? reg)
  (and (memq reg '(producer-bind-glance unbound-macro-sync)) #t))

(define (home-macro-or-base-region? reg)
  (and (symbol? reg)
       (or (unbound-sync-region? reg)
           (memq reg '(base-warp base-expand base-build base-build-gas remote-build
                       base-macro cg-macro-prod crawler-reposition
                       unit-morph-glance creep-front))
           (base-macro-region? reg)
           (let ([s (symbol->string reg)])
             (and (>= (string-length s) 5) ; governor-param: "base-" region prefix length
                  (string=? (substring s 0 5) "base-")))))) ; governor-param: per-base region prefix

(define (urgent-infra-or-warp-region? reg)
  (and (memq reg '(base-warp base-expand base-build base-build-gas remote-build)) #t))

(define TRANSIENT-BUILD-WAIT-LAST-SEEN-KEYS
  '((base-expand . __base-expand-last-seen)
    (base-build . __base-build-last-seen)
    (base-build-gas . __base-build-gas-last-seen)
    (remote-build . __remote-build-last-seen)
    (base-warp . __base-warp-last-seen)))

(define (transient-wait-last-seen-key reg)
  (define p (assq reg TRANSIENT-BUILD-WAIT-LAST-SEEN-KEYS))
  (and p (cdr p)))

(define (transient-wait-sentinel-key? k)
  (and (ormap (lambda (p) (eq? k (cdr p))) TRANSIENT-BUILD-WAIT-LAST-SEEN-KEYS) #t))

(define (per-base-econ-glance-region? reg)
  (and (symbol? reg)
       (let ([s (symbol->string reg)])
         (and (> (string-length s) 5) ; governor-param: "base-" prefix length
              (string=? (substring s 0 5) "base-")
              (let ([digits (substring s 5)]) ; governor-param: positive integer suffix after "base-"
                (and (for/and ([ch (in-string digits)])
                       (char<=? #\0 ch #\9))
                     (let ([n (string->number digits)])
                       (and (exact-positive-integer? n) #t))))))))

(define (emergency-combat-glance-region? reg)
  (or (urgent-infra-or-warp-region? reg)
      (unbound-sync-region? reg)
      (eq? reg 'unit-morph-glance)
      (base-macro-region? reg)
      (per-base-econ-glance-region? reg)
      (eq? reg 'perimeter-watch)))

(define (active-nova-ball-crisis-bid? b)
  (and (eq? (camera-bid-region-id b) 'nova-ball)
       (camera-bid-urgent-crisis? b)
       (>= (camera-bid-salience b) NOVA-BALL-CRISIS-MIN-SALIENCE)))

(define (high-stakes-battle-crisis-bid? b)
  (and (memq (camera-bid-region-id b) '(main-army home-defense))
       (camera-bid-urgent-crisis? b)
       (>= (camera-bid-salience b) HIGH-STAKES-BATTLE-CRISIS-MIN-SALIENCE)
       (>= (camera-bid-min-dwell-loops b) HIGH-STAKES-BATTLE-CRISIS-MIN-DWELL-LOOPS)))

(define (routine-macro-glance-region? reg)
  (and (memq reg '(detector-bind enemy-scan orbital-scan worker-scout-bind)) #t))

(define (active-urgent-retreat-or-battle-bid? b)
  (and (memq (camera-bid-region-id b)
             '(main-army home-defense urgent-retreat disengage-retreat))
       (or (camera-bid-urgent-crisis? b)
           (>= (camera-bid-salience b) URGENT-RETREAT-BATTLE-MIN-SALIENCE))))

(struct camera-scheduler
  (cam-x
   cam-y
   focused-region-id
   last-jump-frame
   dwell-until-frame
   last-crisis-override-frame
   last-macro-glance-frame
   last-unbound-sync-frame
   last-pan-frame
   home-defense-since-frame
   nova-hold-since-frame
   continuous-since-frame
   last-step-frame
   spm-jump-frames
   base-last-visited-ht
   base-xy-ht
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
   -1000 ; governor-param: macro glance ready at match start
   -1000 ; governor-param: unbound producer sync glance ready at match start
   -100 ; physics: local pan ready at match start
   -1 ; governor-param: not in home-defense at match start
   -1 ; governor-param: not in active Nova focus hold at match start
   0
   -1
   '()
   (make-hasheq)
   (make-hasheq)
   (make-hasheq)
   0
   0.0
   #f))

(define SCHED-TOTAL-SPM-JUMPS-HT (make-weak-hasheq))
(define SCHED-LAST-EVAC-JUMP-HT (make-weak-hasheq))
(define SCHED-SCREEN-STATE-HT (make-weak-hasheq))
(define SCHED-FIELD-WAITS (make-weak-hasheq))

;; Event-driven viewport task-completion tracker:
;; vector layout: #(entered-frame last-onscreen-work-frame fixated-zero-pending-since-frame)
(define (camera-scheduler-notify-screen-status! sched frame
                                                #:fixated? [fixated? #t]
                                                #:has-pending-onscreen-work? [has-pending? #f]
                                                #:did-onscreen-work? [did-work? #f])
  (define entered-f (max 0 (camera-scheduler-last-jump-frame sched))) ; physics: 0 initial frame floor
  (define prev (hash-ref SCHED-SCREEN-STATE-HT sched #f))
  (define same-visit?
    (and (vector? prev) (= (vector-ref prev 0) entered-f)))
  (define last-work-f
    (cond
      [did-work? frame]
      [same-visit? (vector-ref prev 1)]
      [else -1000])) ; governor-param: -1000 no-work-yet sentinel
  (define zero-pending-since-f
    (cond
      [(or (not fixated?) has-pending?) -1000] ; governor-param: -1000 pending-or-unfixated sentinel
      [(and same-visit? (>= (vector-ref prev 2) entered-f)) (vector-ref prev 2)]
      [else frame]))
  (hash-set! SCHED-SCREEN-STATE-HT sched
             (vector entered-f last-work-f zero-pending-since-f))
  (void))

(define (camera-scheduler-screen-task-complete? sched frame best-onscreen next viewport-orders)
  (define st (hash-ref SCHED-SCREEN-STATE-HT sched #f))
  (define entered-f (max 0 (camera-scheduler-last-jump-frame sched))) ; physics: 0 initial frame floor
  (and (vector? st)
       (= (vector-ref st 0) entered-f)
       (>= (vector-ref st 2) entered-f)
       (>= (- frame (vector-ref st 1)) FAIRPLAY-POST-TASK-EXIT-LOOPS)
       (or (not best-onscreen)
           ;; A continuing fight stays urgent between volleys. When this
           ;; visit has no deferred work, let another field take its turn.
           (and (field-camera-bid? best-onscreen) (field-camera-bid? next)
                ;; Last step's empty queue can precede a new shot this step.
                (not (for/or ([order (in-list viewport-orders)])
                       (in-fairplay-viewport? (camera-scheduler-cam-x sched)
                                             (camera-scheduler-cam-y sched)
                                             (camera-bid-focus-x order)
                                             (camera-bid-focus-y order)))))
           (and (not (camera-bid-urgent-crisis? best-onscreen))
                (or (home-macro-or-base-region? (camera-bid-region-id best-onscreen))
                    (routine-macro-glance-region? (camera-bid-region-id best-onscreen)))))))

(define (reset-camera-scheduler! sched
                                 #:initial-x [ix 32.0] ; physics: default spawn X
                                 #:initial-y [iy 32.0] ; physics: default spawn Y
                                 #:initial-region [reg 'base-main]
                                 #:sync-wire-cam? [sync-wire? #f])
  (hash-remove! SCHED-TOTAL-SPM-JUMPS-HT sched)
  (hash-remove! SCHED-LAST-EVAC-JUMP-HT sched)
  (hash-remove! SCHED-SCREEN-STATE-HT sched)
  (hash-remove! SCHED-FIELD-WAITS sched)
  (set-camera-scheduler-cam-x! sched (exact->inexact ix))
  (set-camera-scheduler-cam-y! sched (exact->inexact iy))
  (set-camera-scheduler-focused-region-id! sched reg)
  (set-camera-scheduler-last-jump-frame! sched -100) ; physics: fixated at frame 0
  (set-camera-scheduler-dwell-until-frame! sched 0)
  (set-camera-scheduler-last-crisis-override-frame! sched -1000) ; governor-param: reset cd
  (set-camera-scheduler-last-macro-glance-frame! sched -1000) ; governor-param: reset macro glance cd
  (set-camera-scheduler-last-unbound-sync-frame! sched -1000) ; governor-param: reset unbound sync cd
  (set-camera-scheduler-last-pan-frame! sched -100) ; physics: reset pan cd
  (set-camera-scheduler-home-defense-since-frame! sched -1) ; governor-param: reset home-defense timer
  (set-camera-scheduler-nova-hold-since-frame! sched -1) ; governor-param: reset Nova focus hold timer
  (set-camera-scheduler-continuous-since-frame! sched 0)
  (set-camera-scheduler-last-step-frame! sched -1)
  (set-camera-scheduler-spm-jump-frames! sched '())
  (hash-clear! (camera-scheduler-base-last-visited-ht sched))
  (hash-clear! (camera-scheduler-base-xy-ht sched))
  (hash-clear! (camera-scheduler-offscreen-wait-since-ht sched))
  (set-camera-scheduler-total-emitted-cam-moves! sched 0)
  (set-camera-scheduler-rolling-60s-spm-peak! sched 0.0)
  (set-camera-scheduler-needs-wire-sync?! sched (and sync-wire? #t))
  (void))

;; A spectator move updates the reported center and move count only.
;; It spends no screen changes and never starts a fixation or dwell.
(define (move-free-camera! sched frame x y region)
  (set-camera-scheduler-last-step-frame! sched frame)
  (set-camera-scheduler-cam-x! sched x)
  (set-camera-scheduler-cam-y! sched y)
  (set-camera-scheduler-focused-region-id! sched region)
  (set-camera-scheduler-needs-wire-sync?! sched #f)
  (set-camera-scheduler-total-emitted-cam-moves!
   sched (add1 (camera-scheduler-total-emitted-cam-moves sched)))
  (fairplay-camera-move x y #f))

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

;; Pace repeated transfers between continuing fights. Check every suffix
;; ending at the proposed jump so a burst across a minute boundary is
;; charged exactly once. Keep the initial response fast, then spread
;; the remaining visits over the minute. History is newest first.
(define FIELD-RESERVE 4) ; governor-param: same four jumps held for emergencies by routine scheduling
(define (field-rotation-ready? jumps frame cap)
  (define limit (exact-floor cap))
  (define burst (max 1 (quotient limit 6))) ; governor-param: ten seconds of the profile's minute allowance
  (define rate (- limit FIELD-RESERVE burst))
  ;; A custom profile with no residual rate still uses the hard cap.
  (or (not (positive? rate))
      ;; Emergency and production jumps can exceed the rotation budget.
      ;; Once a full interval passes, resume at the sustained rate even
      ;; after such a burst. The independent hard cap always applies.
      (and (pair? jumps) (>= (* (- frame (car jumps)) rate) FAIRPLAY-LOOPS-PER-MIN))
      (for/and ([earliest (in-list jumps)] [count (in-naturals 2)])
        (<= (* (- count burst) FAIRPLAY-LOOPS-PER-MIN)
            (* (- frame earliest) rate)))))

(define (camera-scheduler-fixation-ready? sched profile frame)
  (>= (- frame (camera-scheduler-last-jump-frame sched))
      (fairplay-profile-post-jump-fixation-loops profile)))

(define (camera-scheduler-dwell-remaining-loops sched frame)
  (max 0 (- (camera-scheduler-dwell-until-frame sched) frame)))

(define (camera-scheduler-mark-base-visited! sched base-id frame)
  (hash-set! (camera-scheduler-base-last-visited-ht sched) base-id frame))

(define (mark-bases-in-viewport-visited! sched cx cy frame)
  (define visited-ht (camera-scheduler-base-last-visited-ht sched))
  (for ([(bsym bpt) (in-hash (camera-scheduler-base-xy-ht sched))])
    (when (in-fairplay-viewport? cx cy (car bpt) (cdr bpt))
      (hash-set! visited-ht bsym frame))))

;; Generates low-priority human base-check camera bids for owned TownHalls that
;; have not been looked at in >= BASE-TOUR-INTERVAL-LOOPS (~4.3s).
(define (synthesize-base-tour-bids sched base-id-xy-list frame routine-dwell)
  (define visited-ht (camera-scheduler-base-last-visited-ht sched))
  (define xy-ht (camera-scheduler-base-xy-ht sched))
  (define live-syms (make-hasheq))
  (define bids
    (for/fold ([acc '()]) ([entry (in-list base-id-xy-list)])
      (define bid-sym (car entry))
      (define bx (exact->inexact (cadr entry)))
      (define by (exact->inexact (cddr entry)))
      (hash-set! live-syms bid-sym #t)
      (hash-set! xy-ht bid-sym (cons bx by))
      (cond
        [(in-fairplay-viewport? (camera-scheduler-cam-x sched)
                                (camera-scheduler-cam-y sched)
                                bx by)
         (hash-set! visited-ht bid-sym frame)
         acc]
        [else
         (define last-v (hash-ref! visited-ht bid-sym (lambda () frame)))
         (define age (max 0 (- frame last-v)))
         (if (>= age BASE-TOUR-INTERVAL-LOOPS) ; pro-data: base due for macro/saturation glance
             (let ([age-bonus (min 0.25 (* 0.0008 (exact->inexact (- age BASE-TOUR-INTERVAL-LOOPS))))]) ; governor-param: starvation boost
               (cons (camera-bid bid-sym
                                 bx
                                 by
                                 (+ BASE-TOUR-BASE-SALIENCE age-bonus)
                                 #f
                                 routine-dwell)
                     acc))
             acc)])))
  ;; Prune destroyed TownHalls so 1-surviving-base sieges accurately reflect <= 1 live base
  (for ([k (in-list (hash-keys xy-ht))])
    (unless (hash-has-key? live-syms k)
      (hash-remove! xy-ht k)
      (hash-remove! visited-ht k)))
  bids)

;; Synthesizes a 18.0t perimeter scout bid toward (72, 72) when frame >= 5376,
;; > 160 loops elapsed since the last >= 12.0t jump, and rolling 60s SPM < 12.0
;; (prevents sub-6.0 SPM camera freeze during long 1-surviving-base sieges).
(define (maybe-synthesize-perimeter-watch-bid sched frame spm-now)
  (define eff-last-jump
    (max (camera-scheduler-last-jump-frame sched)
         (camera-scheduler-continuous-since-frame sched)))
  (define dt-no-jump (- frame eff-last-jump))
  (define tot-saccades (hash-ref SCHED-TOTAL-SPM-JUMPS-HT sched 0)) ; physics: 0 initial saccade count
  (define cum-spm
    (if (> frame 0) ; physics: positive elapsed frame guard
        (* (exact->inexact FAIRPLAY-LOOPS-PER-MIN)
           (/ (exact->inexact tot-saccades)
              (exact->inexact frame)))
        0.0)) ; physics: 0.0 SPM at frame 0
  (cond
    [(and (>= frame PERIMETER-WATCH-MIN-FRAME)
          (or (and (> dt-no-jump PERIMETER-WATCH-INTERVAL-LOOPS)
                   (< spm-now PERIMETER-WATCH-MAX-SPM))
              (and (> tot-saccades 8) ; pro-data: > 8 prior saccades restricts floor assist to multi-minute live matches
                   (> dt-no-jump BASE-TOUR-INTERVAL-LOOPS)
                   (< spm-now 34.0) ; governor-param: <= 34.0 rolling 60s SPM ceiling keeps headroom below 42.0 cap
                   (< cum-spm 6.8)))) ; pro-data: < 6.8 cumulative match-wide SPM floor prevents sub-6.0 camera freeze
     (define cx (camera-scheduler-cam-x sched))
     (define cy (camera-scheduler-cam-y sched))
     (define-values (tx0 ty0)
       (if (>= (fairplay-dist2d cx cy MAP-CENTER-COORD MAP-CENTER-COORD) 14.0) ; physics: >= 14t clear of center
           (values MAP-CENTER-COORD MAP-CENTER-COORD)
           (let ([bpts (hash-values (camera-scheduler-base-xy-ht sched))])
             (if (and (pair? bpts)
                      (>= (fairplay-dist2d cx cy (caar bpts) (cdar bpts)) 14.0)) ; physics: >= 14t clear of base
                 (values (caar bpts) (cdar bpts))
                 (values 32.0 32.0))))) ; physics: fallback spawn corner reference
     (define dx (- tx0 cx))
     (define dy (- ty0 cy))
     (define d (max 1e-6 (fairplay-dist2d cx cy tx0 ty0)))
     (define wx
       (max PERIMETER-COORD-MIN
            (min PERIMETER-COORD-MAX
                 (+ cx (* PERIMETER-WATCH-STEP-TILES (/ dx d))))))
     (define wy
       (max PERIMETER-COORD-MIN
            (min PERIMETER-COORD-MAX
                 (+ cy (* PERIMETER-WATCH-STEP-TILES (/ dy d))))))
     (list (camera-bid 'perimeter-watch wx wy
                       PERIMETER-WATCH-SALIENCE
                       #f
                       PERIMETER-WATCH-DWELL-LOOPS))]
    [else '()]))

;; Deduplicate bids by region-id, keeping the highest-salience bid per region
;; and promoting overdue home-base macro/warp/saturation/tour bids when
;; rolling SPM <= 40.0 (allowing base-warp/expand/build glances during extended
;; home-defense once home-defense has dwelt >= 48 loops).
(define (coalesce-camera-bids sched bids frame spm-now
                              last-townhall-dying? onscreen-high-stakes-kw? race-sym spm-cap)
  (define by-reg (make-hasheq))
  (define overdue-regs (make-hasheq))
  (define producer-sync-regs (make-hasheq))
  (define combat-glance-regs (make-hasheq))
  ;; Rebuild this small table to keep repeated waits and cancellations from
  ;; making the cleanup scan traverse slots deleted over the entire game.
  (define wait-ht (make-hasheq))
  (for ([(k v) (in-hash (camera-scheduler-offscreen-wait-since-ht sched))])
    (hash-set! wait-ht k v))
  (set-camera-scheduler-offscreen-wait-since-ht! sched wait-ht)
  (define visited-ht (camera-scheduler-base-last-visited-ht sched))
  (define seen-offscreen (make-hasheq))
  (define field-policy (current-field-scheduling))
  ;; A field can switch from the parent squad's bid to a wing bid or
  ;; lose its lowest tag. Keep elapsed wait only for units still asking
  ;; offscreen. Splits preserve their own wait and arrivals start fresh.
  (define prior-field (hash-ref SCHED-FIELD-WAITS sched #f))
  (define next-field #f)
  (define (field-wait-since b)
    (unless next-field (set! next-field (make-hasheqv)))
    (for/fold ([oldest frame]) ([tag (in-list (field-camera-bid-unit-tags b))])
      (define since (if prior-field (min frame (hash-ref prior-field tag frame)) frame))
      (hash-set! next-field tag since)
      (min oldest since)))
  (define cx0 (camera-scheduler-cam-x sched))
  (define cy0 (camera-scheduler-cam-y sched))
  (define eff-last-th-dying?
    (or last-townhall-dying?
        (and (= (hash-count (camera-scheduler-base-xy-ht sched)) 1) ; physics: single surviving TownHall in base table
             (let ([th-pt (car (hash-values (camera-scheduler-base-xy-ht sched)))])
               (for/or ([b (in-list bids)])
                 (and (eq? (camera-bid-region-id b) 'home-defense)
                      (camera-bid-urgent-crisis? b)
                      (<= (fairplay-dist2d (camera-bid-focus-x b)
                                           (camera-bid-focus-y b)
                                           (car th-pt)
                                           (cdr th-pt))
                          14.0))))))) ; physics: <=14.0t active breach on sole surviving TownHall
  (define defending-home-crisis?
    (or (and (eq? (camera-scheduler-focused-region-id sched) 'home-defense)
             (< frame (camera-scheduler-dwell-until-frame sched)))
        (for/or ([b (in-list bids)])
          (and (eq? (camera-bid-region-id b) 'home-defense)
               (in-fairplay-viewport? cx0 cy0
                                      (camera-bid-focus-x b)
                                      (camera-bid-focus-y b))
               (or (camera-bid-urgent-crisis? b)
                   (>= (camera-bid-salience b) HOME-DEFENSE-ACTIVE-SALIENCE))))))
  (define active-army-crisis?
    (for/or ([b (in-list bids)])
      (and (eq? (camera-bid-region-id b) 'main-army)
           (camera-bid-urgent-crisis? b)
           (in-fairplay-viewport? cx0 cy0
                                  (camera-bid-focus-x b)
                                  (camera-bid-focus-y b)))))
  (define onscreen-nova-crisis?
    (for/or ([b (in-list bids)])
      (and (active-nova-ball-crisis-bid? b)
           (in-fairplay-viewport? cx0 cy0
                                  (camera-bid-focus-x b)
                                  (camera-bid-focus-y b)))))
  (define offscreen-nova-crisis?
    (for/or ([b (in-list bids)])
      (and (active-nova-ball-crisis-bid? b)
           (not (in-fairplay-viewport? cx0 cy0
                                       (camera-bid-focus-x b)
                                       (camera-bid-focus-y b))))))
  (cond
    [onscreen-nova-crisis?
     (when (< (camera-scheduler-nova-hold-since-frame sched) 0) ; governor-param: -1 inactive Nova timer sentinel
       (set-camera-scheduler-nova-hold-since-frame! sched frame))]
    [(not offscreen-nova-crisis?)
     (when (and (>= (camera-scheduler-nova-hold-since-frame sched) 0) ; governor-param: release early-detonated Nova hold
                (eq? (camera-scheduler-focused-region-id sched) 'nova-ball))
       (set-camera-scheduler-dwell-until-frame!
        sched
        (min (camera-scheduler-dwell-until-frame sched)
             (max frame
                  (+ (camera-scheduler-last-jump-frame sched)
                     FAIRPLAY-MIN-SACCADE-DWELL-LOOPS)))))
     (set-camera-scheduler-nova-hold-since-frame! sched -1)]) ; governor-param: -1 inactive Nova timer sentinel
  (define nova-hold-elapsed
    (if (and onscreen-nova-crisis? (>= (camera-scheduler-nova-hold-since-frame sched) 0)) ; governor-param: nonnegative active Nova timer
        (max 0 (- frame (camera-scheduler-nova-hold-since-frame sched))) ; physics: nonnegative elapsed Nova frames
        0)) ; physics: 0 elapsed Nova frames when inactive
  (define active-nova-focus-hold?
    (and onscreen-nova-crisis?
         (< nova-hold-elapsed NOVA-BALL-HOLD-MAX-LOOPS)))
  (define active-combat-crisis?
    (or defending-home-crisis? active-army-crisis? active-nova-focus-hold?))
  (define offscreen-combat-crisis?
    (for/or ([b (in-list bids)])
      (and (camera-bid-urgent-crisis? b)
           (memq (camera-bid-region-id b) '(main-army home-defense nova-ball strategic-recall))
           (not (in-fairplay-viewport? cx0 cy0
                                       (camera-bid-focus-x b)
                                       (camera-bid-focus-y b))))))
  (define active-urgent-retreat-or-battle?
    (or active-combat-crisis?
        offscreen-combat-crisis?
        (and (ormap active-urgent-retreat-or-battle-bid? bids) #t)))
  (define offscreen-home-or-recall-crisis?
    (for/or ([b (in-list bids)])
      (and (camera-bid-urgent-crisis? b)
           (memq (camera-bid-region-id b) '(home-defense nova-ball strategic-recall))
           (not (in-fairplay-viewport? cx0 cy0
                                       (camera-bid-focus-x b)
                                       (camera-bid-focus-y b))))))
  (define home-breach-or-nova-crisis?
    (or defending-home-crisis?
        active-nova-focus-hold?
        offscreen-nova-crisis?
        offscreen-home-or-recall-crisis?))
  (cond
    [active-combat-crisis?
     (when (< (camera-scheduler-home-defense-since-frame sched) 0) ; governor-param: -1 inactive combat timer sentinel
       (set-camera-scheduler-home-defense-since-frame! sched frame))]
    [else
     (set-camera-scheduler-home-defense-since-frame! sched -1)]) ; governor-param: -1 inactive combat timer sentinel
  (define combat-elapsed
    (if (and active-combat-crisis? (>= (camera-scheduler-home-defense-since-frame sched) 0)) ; governor-param: nonnegative active timer
        (max 0 (- frame (camera-scheduler-home-defense-since-frame sched))) ; physics: nonnegative elapsed combat frames
        0)) ; physics: 0 elapsed combat frames when inactive
  (define onscreen-high-stakes-battle?
    (or onscreen-high-stakes-kw?
        (for/or ([b (in-list bids)])
          (and (high-stakes-battle-crisis-bid? b)
               (in-fairplay-viewport? cx0 cy0
                                      (camera-bid-focus-x b)
                                      (camera-bid-focus-y b))))))
  (define active-high-stakes-battle-hold?
    (and onscreen-high-stakes-battle?
         (< combat-elapsed ACTIVE-BATTLE-CASTER-HOLD-LOOPS)))
  ;; A long-waiting worker order can use one combat glance, leaving room
  ;; for the return jump. Never interrupt a safety task or a requested dwell.
  (define worker-window?
    (and (ormap delayed-worker-bid? bids)
         (not eff-last-th-dying?)
         (not active-high-stakes-battle-hold?)
         (not offscreen-home-or-recall-crisis?)
         (not (for/or ([b (in-list bids)])
                (or (high-stakes-battle-crisis-bid? b)
                    (memq (camera-bid-region-id b)
                          '(nuke-evac raid-evac nova-ball strategic-recall urgent-retreat disengage-retreat)))))
         (>= frame (camera-scheduler-dwell-until-frame sched))
         (<= (+ spm-now 2) spm-cap) ; governor-param: one destination jump and one return
         (>= (- frame (camera-scheduler-last-macro-glance-frame sched))
             URGENT-ECON-GLANCE-INTERVAL-LOOPS)))
  (define req-combat-dwell
    (cond
      [active-high-stakes-battle-hold? ACTIVE-BATTLE-CASTER-HOLD-LOOPS]
      [active-army-crisis? ACTIVE-COMBAT-GLANCE-ALLOW-LOOPS]
      [else HOME-DEFENSE-GLANCE-ALLOW-LOOPS]))
  (define req-glance-cd
    (if active-combat-crisis?
        ACTIVE-COMBAT-GLANCE-CD-LOOPS
        OVERDUE-MACRO-GLANCE-CD-LOOPS))
  (define glance-cd-ready?
    (and (<= spm-now OVERDUE-MACRO-MAX-SPM)
         (>= (- frame (camera-scheduler-last-macro-glance-frame sched))
             req-glance-cd)))
  (define unbound-sync-cd-ready?
    (and (<= spm-now OVERDUE-UNBOUND-SYNC-MAX-SPM)
         (>= (- frame (camera-scheduler-last-unbound-sync-frame sched))
             ACTIVE-COMBAT-GLANCE-CD-LOOPS)))
  (define eff-last-jump
    (max (camera-scheduler-last-jump-frame sched)
         (camera-scheduler-continuous-since-frame sched)))
  (define dt-no-jump (- frame eff-last-jump))
  (define has-unbound-sync?
    (ormap (lambda (b) (unbound-sync-region? (camera-bid-region-id b))) bids))
  (define low-spm-non-main-macro-chain?
    (and (eq? race-sym 'Terran)
         (not active-combat-crisis?)
         (not (memq (camera-scheduler-focused-region-id sched) '(main-army home-defense nova-ball)))
         (<= spm-now 6.0))) ; governor-param: <=6.0 near-zero SPM Terran non-army viewport chains Build->MULE without 64f/80f idle stall
  (define offscreen-seen-this-step (make-hasheq))
  (for ([b (in-list bids)])
    (unless (in-fairplay-viewport? cx0 cy0
                                   (camera-bid-focus-x b)
                                   (camera-bid-focus-y b))
      (define breg (camera-bid-region-id b))
      (hash-set! offscreen-seen-this-step breg #t)
      (when (unbound-sync-region? breg)
        (hash-set! offscreen-seen-this-step 'unbound-macro-sync #t))))

  (for ([b (in-list bids)])
    (define reg (camera-bid-region-id b))
    (define wait-key (if (unbound-sync-region? reg) 'unbound-macro-sync reg))
    (define by-unit? (and (not (eq? field-policy 'region)) (field-camera-bid? b)))
    (define bx (camera-bid-focus-x b))
    (define by (camera-bid-focus-y b))
    (define onscreen?
      (in-fairplay-viewport? cx0 cy0 bx by))
    (define-values (age-boost wait-loops)
      (cond
        [onscreen?
         (unless (hash-has-key? offscreen-seen-this-step wait-key)
           (hash-remove! wait-ht wait-key)
           (let ([lsk (transient-wait-last-seen-key wait-key)])
             (when lsk
               (hash-remove! wait-ht lsk))))
         (values 0.0 0)]
        [else
         (unless by-unit? (hash-set! seen-offscreen wait-key #t))
         (let ([lsk (transient-wait-last-seen-key wait-key)])
           (when lsk
             (hash-set! wait-ht lsk frame)))
         (define since
           (if by-unit?
               (field-wait-since b)
               (hash-ref! wait-ht wait-key (lambda () frame))))
         (define waited (max 0 (- frame since)))
         (values (min 0.55 (* 0.004 (exact->inexact waited))) ; governor-param: anti-starvation boost beats non-crisis hysteresis
                 waited)]))
    (define unvisited-loops
      (if (and (not onscreen?) (hash-has-key? visited-ht reg))
          (max 0 (- frame (hash-ref visited-ht reg frame)))
          0))
    (define eff-wait-loops (max wait-loops unvisited-loops))
    (define per-base-econ? (per-base-econ-glance-region? reg))
    (define urgent-econ-bid?
      (and per-base-econ?
           (or (camera-bid-urgent-crisis? b)
               (>= (camera-bid-salience b) URGENT-ECON-GLANCE-MIN-SALIENCE)
               (<= (camera-bid-min-dwell-loops b) EMERGENCY-CRISIS-GLANCE-DWELL-LOOPS))))
    (define worker-ready?
      (and worker-window? (not onscreen?)
           (or (and (staged-idle-transfer-bid? b) urgent-econ-bid?)
               (and (delayed-defense-bid? b) (memq reg '(base-build remote-build)) #t))))
    (define starved-unbound-sync-ready?
      (and (unbound-sync-region? reg)
           (not onscreen?)
           (not active-nova-focus-hold?)
           (not offscreen-nova-crisis?)
           (not eff-last-th-dying?)
           (not active-high-stakes-battle-hold?)
           (>= wait-loops STARVED-UNBOUND-SYNC-OVERRIDE-WAIT-LOOPS)
           (<= spm-now STARVED-UNBOUND-SYNC-OVERRIDE-MAX-SPM)
           (>= (- frame (camera-scheduler-last-unbound-sync-frame sched))
               ACTIVE-COMBAT-GLANCE-CD-LOOPS)
           (>= dt-no-jump FAIRPLAY-MIN-SACCADE-DWELL-LOOPS)))
    (define combat-build-req-wait
      (if (eq? reg 'base-warp)
          OVERDUE-WARP-WAIT-LOOPS
          COMBAT-EXPAND-GLANCE-WAIT-LOOPS))
    (define combat-build-home-ok?
      (if (eq? reg 'base-expand)
          (not home-breach-or-nova-crisis?)
          (and (not active-nova-focus-hold?)
               (not offscreen-nova-crisis?)
               (not offscreen-home-or-recall-crisis?)
               (not eff-last-th-dying?)
               (or (not defending-home-crisis?)
                   (>= combat-elapsed HOME-DEFENSE-GLANCE-ALLOW-LOOPS)))))
    (define combat-expand-glance-ready?
      (and (urgent-infra-or-warp-region? reg)
           (not onscreen?)
           (not active-high-stakes-battle-hold?)
           (or active-combat-crisis? offscreen-combat-crisis?)
           combat-build-home-ok?
           (>= wait-loops combat-build-req-wait)
           (<= spm-now COMBAT-EXPAND-GLANCE-MAX-SPM)
           (>= (- frame (camera-scheduler-last-macro-glance-frame sched))
               ACTIVE-COMBAT-GLANCE-CD-LOOPS)
           (>= (max combat-elapsed dt-no-jump) FAIRPLAY-MIN-SACCADE-DWELL-LOOPS)))
    (define low-spm-p1-macro?
      (and low-spm-non-main-macro-chain?
           (or (urgent-infra-or-warp-region? reg)
               urgent-econ-bid?
               (and (base-macro-region? reg)
                    (>= (camera-bid-salience b) URGENT-ECON-GLANCE-MIN-SALIENCE)))))
    (define req-wait-loops
      (cond
        [(unbound-sync-region? reg) OVERDUE-UNBOUND-SYNC-WAIT-LOOPS]
        [(memq reg '(base-expand base-build base-build-gas remote-build)) OVERDUE-BUILD-WAIT-LOOPS]
        [(eq? reg 'unit-morph-glance) OVERDUE-UNBOUND-SYNC-WAIT-LOOPS]
        [(eq? reg 'base-warp) OVERDUE-WARP-WAIT-LOOPS]
        [(and active-combat-crisis? per-base-econ?) URGENT-ECON-GLANCE-INTERVAL-LOOPS]
        [(or urgent-econ-bid? low-spm-p1-macro?) OVERDUE-BUILD-WAIT-LOOPS]
        [else OVERDUE-MACRO-WAIT-LOOPS]))
    (define reg-req-combat-dwell
      (cond
        [active-high-stakes-battle-hold? ACTIVE-BATTLE-CASTER-HOLD-LOOPS]
        [starved-unbound-sync-ready? FAIRPLAY-MIN-SACCADE-DWELL-LOOPS]
        [active-army-crisis? ACTIVE-COMBAT-GLANCE-ALLOW-LOOPS]
        [(unbound-sync-region? reg) FAIRPLAY-MIN-SACCADE-DWELL-LOOPS]
        [else req-combat-dwell]))
    (define reg-cd-ready?
      (cond
        [worker-ready? #t]
        [starved-unbound-sync-ready? #t]
        [(unbound-sync-region? reg) unbound-sync-cd-ready?]
        [combat-expand-glance-ready? #t]
        [(and (or active-combat-crisis? offscreen-combat-crisis?) per-base-econ?)
         (and (<= spm-now URGENT-ECON-GLANCE-MAX-SPM)
              (>= (- frame (camera-scheduler-last-macro-glance-frame sched))
                  (if active-combat-crisis?
                      URGENT-ECON-GLANCE-INTERVAL-LOOPS
                      ACTIVE-COMBAT-GLANCE-CD-LOOPS)))]
        [low-spm-p1-macro?
         (>= (- frame (camera-scheduler-last-macro-glance-frame sched))
             16)] ; pro-data: 16f (0.71s) low-SPM non-army Build->MULE/Inject/Chrono chain spacing
        [else glance-cd-ready?]))
    (define combat-permits-reg?
      (cond
        [(or active-nova-focus-hold? offscreen-nova-crisis?) #f]
        ;; Keep the wait age for a builder approaching the site, but
        ;; don't interrupt a fight before the build can be issued.
        [(and (build-preview-bid? b)
              (or active-combat-crisis? offscreen-combat-crisis?)) #f]
        [worker-ready? #t]
        [starved-unbound-sync-ready? #t]
        [combat-expand-glance-ready? #t]
        [active-combat-crisis?
         (and (>= combat-elapsed reg-req-combat-dwell)
              (if per-base-econ?
                  urgent-econ-bid?
                  (emergency-combat-glance-region? reg)))]
        [offscreen-combat-crisis?
         (or (unbound-sync-region? reg)
             (and urgent-econ-bid?
                  (not eff-last-th-dying?)
                  (or (camera-bid-urgent-crisis? b)
                      (not offscreen-home-or-recall-crisis?))))]
        [else #t]))
    (define suppressed-by-active-combat?
      (and (or active-combat-crisis? offscreen-combat-crisis?)
           (not onscreen?)
           (or (home-macro-or-base-region? reg)
               (eq? reg 'perimeter-watch))
           (not (and combat-permits-reg? reg-cd-ready?))))
    (define suppressed-routine-macro-glance?
      (and active-urgent-retreat-or-battle?
           (routine-macro-glance-region? reg)
           (not (camera-bid-urgent-crisis? b))))
    (define tot-saccades-c (hash-ref SCHED-TOTAL-SPM-JUMPS-HT sched 0)) ; physics: 0 initial saccade count
    (define cum-spm-c
      (if (> frame 0) ; physics: positive elapsed frame guard
          (* (exact->inexact FAIRPLAY-LOOPS-PER-MIN)
             (/ (exact->inexact tot-saccades-c)
                (exact->inexact frame)))
          0.0)) ; physics: 0.0 SPM at frame 0
    (define force-perim-watch?
      (and (eq? reg 'perimeter-watch)
           (not onscreen?)
           glance-cd-ready?
           combat-permits-reg?
           (or (and (>= dt-no-jump PERIMETER-WATCH-FORCE-LOOPS)
                    (< spm-now PERIMETER-WATCH-MAX-SPM))
               (and (>= frame PERIMETER-WATCH-MIN-FRAME)
                    (> tot-saccades-c 8) ; pro-data: > 8 prior saccades restricts floor assist to multi-minute matches
                    (>= dt-no-jump BASE-TOUR-INTERVAL-LOOPS)
                    (< spm-now 34.0) ; governor-param: <= 34.0 rolling 60s SPM ceiling
                    (< cum-spm-c 6.8))))) ; pro-data: < 6.8 cumulative match-wide SPM floor clears on-screen hysteresis
    (define overdue-macro?
      (or force-perim-watch?
          (and (not onscreen?)
               reg-cd-ready?
               combat-permits-reg?
               (home-macro-or-base-region? reg)
               (or worker-ready?
                   (>= wait-loops req-wait-loops)
                   (and (camera-bid-urgent-crisis? b)
                        (emergency-combat-glance-region? reg)
                        (>= wait-loops (if active-combat-crisis? reg-req-combat-dwell OVERDUE-BUILD-WAIT-LOOPS)))
                   (and (not active-combat-crisis?)
                        (not offscreen-combat-crisis?)
                        (not has-unbound-sync?)
                        (<= spm-now 36.0) ; governor-param: cap empty timer-only base tours at <=36.0 SPM so headroom stays reserved for event-driven work
                        (>= (- frame (camera-scheduler-last-macro-glance-frame sched)) 80) ; pro-data: 3.6s (80f) min spacing between empty timer base tours
                        (>= unvisited-loops BASE-TOUR-INTERVAL-LOOPS))))))
    (define is-producer-sync-bid?
      (and (unbound-sync-region? reg)
           (or (>= (camera-bid-salience b) PRODUCER-SYNC-MIN-SALIENCE)
               starved-unbound-sync-ready?)))
    (define raw-sal (+ (camera-bid-salience b) age-boost))
    (define eff-sal
      (cond
        [overdue-macro?
         (max raw-sal
              (+ OVERDUE-MACRO-SALIENCE-FLOOR
                 (if is-producer-sync-bid? OVERDUE-PRODUCER-SYNC-PRIORITY-BONUS 0.0)
                 (* 0.15 (camera-bid-salience b)) ; governor-param: preserve P0/P1 warp/expand/macro > P2 sat > tour ordering
                 (min 0.08 (* 0.0005 (exact->inexact (max 0 (- eff-wait-loops req-wait-loops)))))))] ; governor-param: tie-break oldest overdue base
        [(or suppressed-by-active-combat? suppressed-routine-macro-glance?)
         (min ACTIVE-COMBAT-ROUTINE-SALIENCE-CAP raw-sal)]
        [else raw-sal]))
    (define eff-crisis?
      (if (or suppressed-by-active-combat? suppressed-routine-macro-glance?)
          #f
          (or (camera-bid-urgent-crisis? b) overdue-macro?)))
    (define eff-dwell
      (cond
        [force-perim-watch? PERIMETER-WATCH-DWELL-LOOPS]
        [(and overdue-macro? (unbound-sync-region? reg))
         (max UNBOUND-SYNC-GLANCE-DWELL-LOOPS (camera-bid-min-dwell-loops b))]
        [(and overdue-macro? per-base-econ? (or active-combat-crisis? offscreen-combat-crisis?))
         URGENT-ECON-GLANCE-DWELL-LOOPS]
        [(and overdue-macro? active-combat-crisis?)
         (max EMERGENCY-CRISIS-GLANCE-DWELL-LOOPS
              OVERDUE-MACRO-GLANCE-DWELL-LOOPS)]
        [overdue-macro? OVERDUE-MACRO-GLANCE-DWELL-LOOPS]
        [else (camera-bid-min-dwell-loops b)]))
    (define eff-bid
      (cond
        [(and by-unit? (eq? field-policy 'handoff))
         (field-camera-bid reg bx by eff-sal eff-crisis? eff-dwell (field-camera-bid-unit-tags b))]
        [else
         ((if worker-ready? delayed-worker-bid camera-bid)
          reg bx by eff-sal eff-crisis? eff-dwell)]))
    (define prev (hash-ref by-reg reg #f))
    (define prev-overdue? (hash-ref overdue-regs reg #f))
    (define cur-overdue? (and overdue-macro? #t))
    (define cur-combat-glance?
      (and cur-overdue?
           (not eff-last-th-dying?)
           (or worker-ready? combat-expand-glance-ready?
               (and urgent-econ-bid?
                    (<= spm-now URGENT-ECON-GLANCE-MAX-SPM)))))
    (define replace-prev?
      (cond
        [(not prev) #t]
        [(and cur-overdue? (not prev-overdue?)) #t]
        [(and prev-overdue? (not cur-overdue?)) #f]
        [(and (camera-bid-urgent-crisis? eff-bid)
              (not (camera-bid-urgent-crisis? prev)))
         #t]
        [(and (camera-bid-urgent-crisis? prev)
              (not (camera-bid-urgent-crisis? eff-bid)))
         #f]
        [else (> eff-sal (camera-bid-salience prev))]))
    ;; Keep the offscreen wait above. An unaffordable order cannot win
    ;; the view or displace another task at the same base.
    (when (and replace-prev? (not (budget-wait-bid? b)))
      (hash-set! by-reg reg eff-bid)
      (if (and cur-overdue? is-producer-sync-bid?)
          (hash-set! producer-sync-regs reg #t)
          (hash-remove! producer-sync-regs reg))
      (if cur-combat-glance?
          (hash-set! combat-glance-regs reg #t)
          (hash-remove! combat-glance-regs reg))
      (if cur-overdue?
          (hash-set! overdue-regs reg #t)
          (hash-remove! overdue-regs reg))))
  (cond [next-field (hash-set! SCHED-FIELD-WAITS sched next-field)]
        [prior-field (hash-remove! SCHED-FIELD-WAITS sched)])
  ;; Clean stale wait entries for regions that no longer request camera, retaining
  ;; build/expand/warp regions across <24f transient mineral flickers.
  (for ([k (in-list (hash-keys wait-ht))])
    (cond
      [(transient-wait-sentinel-key? k) (void)]
      [(not (hash-has-key? seen-offscreen k))
       (define lsk (transient-wait-last-seen-key k))
       (define keep-transient-build?
         (and lsk
              (let ([last-s (hash-ref wait-ht lsk -1000)]) ; governor-param: -1000 never-seen sentinel
                (and (>= frame last-s)
                     (< (- frame last-s) TRANSIENT-BUILD-WAIT-KEEP-LOOPS)))))
       (unless keep-transient-build?
         (hash-remove! wait-ht k)
         (when lsk
           (hash-remove! wait-ht lsk)))]))
  (define (offscreen-hd-crisis? b)
    (and (camera-bid-urgent-crisis? b)
         (eq? (camera-bid-region-id b) 'home-defense)
         (not (in-fairplay-viewport? cx0 cy0
                                     (camera-bid-focus-x b)
                                     (camera-bid-focus-y b)))))
  (define (overdue-producer-sync? b)
    (define reg (camera-bid-region-id b))
    (and (unbound-sync-region? reg)
         (hash-ref overdue-regs reg #f)
         (hash-ref producer-sync-regs reg #f)))
  (define (active-nova-priority? b)
    (and (active-nova-ball-crisis-bid? b)
         (or active-nova-focus-hold? offscreen-nova-crisis?)))
  (define sorted-bids
    (sort (hash-values by-reg)
          (lambda (a b)
            (define ra (camera-bid-region-id a))
            (define rb (camera-bid-region-id b))
            (define ca? (camera-bid-urgent-crisis? a))
            (define cb? (camera-bid-urgent-crisis? b))
            (define na? (active-nova-priority? a))
            (define nb? (active-nova-priority? b))
            (define pa? (or (offscreen-hd-crisis? a) (overdue-producer-sync? a)))
            (define pb? (or (offscreen-hd-crisis? b) (overdue-producer-sync? b)))
            (define cga? (hash-ref combat-glance-regs ra #f))
            (define cgb? (hash-ref combat-glance-regs rb #f))
            (define sa (camera-bid-salience a))
            (define sb (camera-bid-salience b))
            (cond
              [(not (eq? ca? cb?)) ca?]
              [(not (eq? na? nb?)) na?]
              [(not (eq? pa? pb?)) pa?]
              [(not (eq? cga? cgb?)) cga?]
              [(not (= sa sb)) (> sa sb)]
              [else
               (define ia? (urgent-infra-or-warp-region? ra))
               (define ib? (urgent-infra-or-warp-region? rb))
               (if (not (eq? ia? ib?))
                   ia?
                   (symbol<? ra rb))]))))
  (values sorted-bids overdue-regs combat-glance-regs))

;; Evaluates all camera bids for the current step and returns either `#f` or a
;; single `fairplay-camera-move`. Never violates rolling SPM or dwell locks.
(define (step-camera-scheduler! sched profile frame all-bids
                                #:viewport-orders [viewport-orders '()]
                                #:evacuation-pending? [evacuation-pending? #f]
                                #:last-townhall-dying? [last-townhall-dying? #f]
                                #:onscreen-high-stakes-battle? [onscreen-high-stakes-battle-kw? #f])
  ;; Handle match/rewind resets cleanly
  (when (and (< frame (camera-scheduler-last-jump-frame sched))
             (>= (camera-scheduler-last-jump-frame sched) 0))
    (reset-camera-scheduler! sched
                             #:initial-x (camera-scheduler-cam-x sched)
                             #:initial-y (camera-scheduler-cam-y sched)
                             #:initial-region (camera-scheduler-focused-region-id sched)))

  (define prev-step-f (camera-scheduler-last-step-frame sched))
  (define sync-needed? (camera-scheduler-needs-wire-sync? sched))
  (when (or sync-needed?
            (< prev-step-f 0)
            (> (- frame prev-step-f) SNAPSHOT-GAP-RESET-LOOPS))
    (set-camera-scheduler-continuous-since-frame! sched frame))
  (set-camera-scheduler-last-step-frame! sched frame)
  (when sync-needed?
    (set-camera-scheduler-needs-wire-sync?! sched #f))

  (define spm-now (camera-scheduler-rolling-60s-spm sched frame))
  (when (> spm-now (camera-scheduler-rolling-60s-spm-peak sched))
    (set-camera-scheduler-rolling-60s-spm-peak! sched spm-now))

  (define perim-bids (maybe-synthesize-perimeter-watch-bid sched frame spm-now))
  (define-values (ranked overdue-regs combat-glance-regs)
    (coalesce-camera-bids sched (append all-bids perim-bids) frame spm-now
                          last-townhall-dying? onscreen-high-stakes-battle-kw?
                          (fairplay-profile-race profile)
                          (fairplay-profile-rolling-60s-spm-cap profile)))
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
       (define (evac-ready? reg)
         (define prev (camera-scheduler-focused-region-id sched))
         (or (eq? reg 'nuke-evac)
             (and (not (home-macro-or-base-region? prev))
                  (not (routine-macro-glance-region? prev))
                  (not (eq? prev 'raid-evac))
                  (>= (- frame (hash-ref SCHED-LAST-EVAC-JUMP-HT sched -9999)) 112)))) ; governor-param: 5s between raid overrides
       ;; Give the caster a normal visit before interrupting Nova tracking.
       ;; A remote evacuation cannot select its workers until the camera arrives.
       (define evacuation
         (and (eq? (car ranked) best-onscreen)
              (active-nova-ball-crisis-bid? best-onscreen)
              (>= (camera-scheduler-nova-hold-since-frame sched) 0)
              (>= (- frame (camera-scheduler-nova-hold-since-frame sched))
                  FAIRPLAY-MIN-SACCADE-DWELL-LOOPS)
              (for/first ([b (in-list ranked)]
                          #:when (and (memq (camera-bid-region-id b) '(raid-evac nuke-evac))
                                      (camera-bid-urgent-crisis? b)
                                      (> (camera-bid-salience b) (camera-bid-salience best-onscreen))
                                      (evac-ready? (camera-bid-region-id b))
                                      (not (in-fairplay-viewport? cx cy (camera-bid-focus-x b)
                                                                 (camera-bid-focus-y b)))))
                b)))
       (define best-overall (or evacuation (car ranked)))
       (define bx (camera-bid-focus-x best-overall))
       (define by (camera-bid-focus-y best-overall))
       (define dist (fairplay-dist2d cx cy bx by))
       (cond
         ;; 1. Best target is already inside viewport (< 12.0t):
         ;;    W54-P0-1: Any local pan with raw dist >= 11.5t requires >= 16f dwell since last jump,
         ;;    and pans >= 11.85t trim to 11.80t so SC2 fixed-point quantization NEVER crosses 12.0t!
         [(< dist FAIRPLAY-SPM-MIN-JUMP-TILES)
          (set-camera-scheduler-focused-region-id! sched (camera-bid-region-id best-overall))
          (when (active-nova-ball-crisis-bid? best-overall)
            (when (< (camera-scheduler-nova-hold-since-frame sched) 0) ; governor-param: -1 inactive Nova timer sentinel
              (set-camera-scheduler-nova-hold-since-frame! sched frame))
            (define nova-since (camera-scheduler-nova-hold-since-frame sched))
            (when (< (- frame nova-since) NOVA-BALL-HOLD-MAX-LOOPS)
              (define nova-end
                (+ nova-since
                   (min NOVA-BALL-HOLD-MAX-LOOPS
                        (max FAIRPLAY-MIN-SACCADE-DWELL-LOOPS
                             (camera-bid-min-dwell-loops best-overall)))))
              (when (> nova-end (camera-scheduler-dwell-until-frame sched))
                (set-camera-scheduler-dwell-until-frame! sched nova-end))))
          (define pan-box-w (if (camera-bid-urgent-crisis? best-overall) 9.0 16.0)) ; physics: 9.0t crisis co-frame box vs 16.0t routine comfort box
          (define pan-box-h (if (camera-bid-urgent-crisis? best-overall) 7.0 12.0)) ; physics: 7.0t crisis co-frame box vs 12.0t routine comfort box
          (define dt-pan-jump (- frame (camera-scheduler-last-jump-frame sched)))
          (define do-local-pan?
            (and (>= dist LOCAL-PAN-MIN-DIST)
                 (or (< dist LOCAL-PAN-MAX-DIST)
                     (>= dt-pan-jump FAIRPLAY-MIN-SACCADE-DWELL-LOOPS))
                 (not (in-fairplay-viewport? cx cy bx by pan-box-w pan-box-h))
                 (>= (- frame (camera-scheduler-last-pan-frame sched))
                     FAIRPLAY-SMOOTH-PAN-CD-LOOPS)))
          (define pan-scale
            (if (and do-local-pan? (>= dist 11.85)) (/ 11.80 dist) 1.0)) ; physics: 11.80t trim stays 0.20t below 12.0t SC2 quantization threshold
          (define pan-tx (if do-local-pan? (+ cx (* (- bx cx) pan-scale)) cx))
          (define pan-ty (if do-local-pan? (+ cy (* (- by cy) pan-scale)) cy))
          (define eff-cx pan-tx)
          (define eff-cy pan-ty)
          (unless (for/or ([b (in-list all-bids)])
                    (and (if (unbound-sync-region? (camera-bid-region-id best-overall))
                             (unbound-sync-region? (camera-bid-region-id b))
                             (eq? (camera-bid-region-id b) (camera-bid-region-id best-overall)))
                         (not (in-fairplay-viewport? eff-cx eff-cy
                                                     (camera-bid-focus-x b)
                                                     (camera-bid-focus-y b)))))
            (hash-remove! (camera-scheduler-offscreen-wait-since-ht sched)
                          (camera-bid-region-id best-overall))
            (let ([lsk (transient-wait-last-seen-key (camera-bid-region-id best-overall))])
              (when lsk
                (hash-remove! (camera-scheduler-offscreen-wait-since-ht sched) lsk)))
            (when (unbound-sync-region? (camera-bid-region-id best-overall))
              (hash-remove! (camera-scheduler-offscreen-wait-since-ht sched) 'unbound-macro-sync)
              (hash-remove! (camera-scheduler-offscreen-wait-since-ht sched) 'producer-bind-glance)))
          (cond
            ;; Smooth local edge-pan when target drifted near viewport edge (4.5..11.8t)
            [do-local-pan?
             (set-camera-scheduler-cam-x! sched pan-tx)
             (set-camera-scheduler-cam-y! sched pan-ty)
             (set-camera-scheduler-last-pan-frame! sched frame)
             (mark-bases-in-viewport-visited! sched pan-tx pan-ty frame)
             (set-camera-scheduler-total-emitted-cam-moves!
              sched (add1 (camera-scheduler-total-emitted-cam-moves sched)))
             (fairplay-camera-move pan-tx pan-ty #f)]
            [else #f])]

         ;; 2. Best target requires an off-screen saccade jump (>= 12.0t):
         [else
          (define best-reg (camera-bid-region-id best-overall))
          (define is-unbound-sync-reg? (unbound-sync-region? best-reg))
          (define is-macro-glance? (hash-ref overdue-regs best-reg #f))
          (define is-unbound-sync-glance? (and is-macro-glance? is-unbound-sync-reg?))
          (define has-pending-unbound-sync?
            (and (<= spm-now OVERDUE-UNBOUND-SYNC-MAX-SPM)
                 (>= (- frame (camera-scheduler-last-unbound-sync-frame sched))
                     ACTIVE-COMBAT-GLANCE-CD-LOOPS)
                 (for/or ([b (in-list all-bids)])
                   (and (unbound-sync-region? (camera-bid-region-id b))
                        (>= (camera-bid-salience b) PRODUCER-SYNC-MIN-SALIENCE)
                        (not (in-fairplay-viewport? cx cy
                                                    (camera-bid-focus-x b)
                                                    (camera-bid-focus-y b)))))))
          (define spm-cap (fairplay-profile-rolling-60s-spm-cap profile))
          (define reserve-spm-for-sync?
            (and has-pending-unbound-sync? (not is-unbound-sync-reg?)))
          (define is-combat-or-crisis-jump?
            (or (camera-bid-urgent-crisis? best-overall)
                (active-urgent-retreat-or-battle-bid? best-overall)
                (memq best-reg '(main-army home-defense urgent-retreat disengage-retreat))))
          (define routine-spm-margin
            (cond
              [is-combat-or-crisis-jump? 1.0] ; governor-param: combat/crisis jumps may use final 4 SPM reserve up to hard 42 SPM cap
              [reserve-spm-for-sync? 5.0]     ; governor-param: preserve 4 SPM combat reserve + 1 SPM producer sync slot
              [else 4.0]))                    ; governor-param: stop routine base tours/macro glances at 38/42 SPM to keep battle reserve
          (define eff-spm-for-cap
            (if (and (> frame 0) (< frame 1300) (not is-unbound-sync-glance?)) ; physics: <58.0s (1300f) sub-minute rate guard keeps <60s match mean-spm <= 42.0
                (* spm-now (/ (exact->inexact FAIRPLAY-LOOPS-PER-MIN)
                              (exact->inexact (max 336 frame)))) ; physics: >=15.0s (336f) denominator floor
                spm-now))
          (define spm-headroom?
            (<= (+ eff-spm-for-cap routine-spm-margin)
                (+ spm-cap 1e-9))) ; governor-param: hard SPM ceiling
          (define dt-last-jump (- frame (camera-scheduler-last-jump-frame sched)))
          (define debounce-ok? (>= dt-last-jump FAIRPLAY-SPM-MIN-DT-LOOPS))
          (define timer-dwell-done? (>= frame (camera-scheduler-dwell-until-frame sched)))
          (define onscreen-nova-hold?
            (and (not evacuation) best-onscreen
                 (active-nova-ball-crisis-bid? best-onscreen)
                 (>= (camera-scheduler-nova-hold-since-frame sched) 0) ; governor-param: active Nova hold timer
                 (< (- frame (camera-scheduler-nova-hold-since-frame sched))
                    NOVA-BALL-HOLD-MAX-LOOPS)))
          (define is-nova-crisis-jump? (active-nova-ball-crisis-bid? best-overall))
          (define is-evac-crisis-jump?
            (and (memq best-reg '(nuke-evac raid-evac))
                 (camera-bid-urgent-crisis? best-overall)))
          (define best-wait-key (if is-unbound-sync-reg? 'unbound-macro-sync best-reg))
          (define best-wait-loops
            (let ([since (hash-ref (camera-scheduler-offscreen-wait-since-ht sched) best-wait-key #f)])
              (if (exact-integer? since) (max 0 (- frame since)) 0)))
          (define eff-last-th-dying?
            (or last-townhall-dying?
                (and (= (hash-count (camera-scheduler-base-xy-ht sched)) 1) ; physics: single surviving TownHall in base table
                     best-onscreen
                     (eq? (camera-bid-region-id best-onscreen) 'home-defense)
                     (camera-bid-urgent-crisis? best-onscreen)
                     (let ([th-pt (car (hash-values (camera-scheduler-base-xy-ht sched)))])
                       (<= (fairplay-dist2d (camera-bid-focus-x best-onscreen)
                                            (camera-bid-focus-y best-onscreen)
                                            (car th-pt)
                                            (cdr th-pt))
                           14.0))))) ; physics: <=14.0t active breach on sole surviving TownHall
          (define onscreen-combat-elapsed
            (if (and best-onscreen (>= (camera-scheduler-home-defense-since-frame sched) 0)) ; governor-param: nonnegative active combat timer
                (max 0 (- frame (camera-scheduler-home-defense-since-frame sched))) ; physics: nonnegative elapsed combat frames
                0)) ; physics: 0 elapsed combat frames when inactive
          (define onscreen-high-stakes-hold?
            (and (or onscreen-high-stakes-battle-kw?
                     (and best-onscreen (high-stakes-battle-crisis-bid? best-onscreen)))
                 (< onscreen-combat-elapsed ACTIVE-BATTLE-CASTER-HOLD-LOOPS)))
          (define meaningful-offscreen-demand?
            (or (camera-bid-urgent-crisis? best-overall)
                (active-urgent-retreat-or-battle-bid? best-overall)
                is-macro-glance?
                is-unbound-sync-reg?
                (>= (camera-bid-salience best-overall) 0.62))) ; governor-param: >= 0.62 salience requires real contact/standoff/macro demand (never snap off home base at T+8 for <= 0.55 peacetime transit)
          (define cur-focused-reg0 (camera-scheduler-focused-region-id sched))
          (define base-to-base-routine-hop?
            (and (home-macro-or-base-region? cur-focused-reg0)
                 (home-macro-or-base-region? best-reg)
                 (not is-unbound-sync-reg?)
                 (not (eq? best-reg 'base-warp))))
          (define min-task-release-dwell
            (if base-to-base-routine-hop?
                16 ; pro-data: 16f (0.71s) base-to-base tour floor prevents 192-SPM base-hop thrash while keeping 8f army<->base snap-back
                FAIRPLAY-MIN-SACCADE-DWELL-LOOPS))
          (define task-complete-release?
            (and meaningful-offscreen-demand?
                 (not onscreen-nova-hold?)
                 (not onscreen-high-stakes-hold?)
                 (not eff-last-th-dying?)
                 (>= dt-last-jump min-task-release-dwell)
                 (camera-scheduler-screen-task-complete? sched frame best-onscreen best-overall
                                                         viewport-orders)))
          (define routine-dwell-done?
            (or timer-dwell-done? task-complete-release?))
          (define starved-unbound-sync-beats-crisis?
            (and is-unbound-sync-glance?
                 (not eff-last-th-dying?)
                 (not onscreen-high-stakes-hold?)
                 (>= best-wait-loops STARVED-UNBOUND-SYNC-OVERRIDE-WAIT-LOOPS)
                 (<= spm-now STARVED-UNBOUND-SYNC-OVERRIDE-MAX-SPM)))
          (define combat-glance-beats-crisis?
            (and (hash-ref combat-glance-regs best-reg #f)
                 (not eff-last-th-dying?)
                 (not onscreen-high-stakes-hold?)
                 (or (delayed-worker-bid? best-overall)
                     (<= spm-now COMBAT-EXPAND-GLANCE-MAX-SPM))))
          (define unbound-sync-override-ok?
            (and (not onscreen-nova-hold?)
                 (not onscreen-high-stakes-hold?)
                 is-unbound-sync-glance?
                 (>= dt-last-jump FAIRPLAY-MIN-SACCADE-DWELL-LOOPS)))
          (define combat-glance-override-ok?
            (and (not onscreen-nova-hold?)
                 combat-glance-beats-crisis?
                 (>= dt-last-jump FAIRPLAY-MIN-SACCADE-DWELL-LOOPS)))
          (define nova-crisis-override-ok?
            (and (not onscreen-nova-hold?)
                 is-nova-crisis-jump?
                 (>= dt-last-jump FAIRPLAY-MIN-SACCADE-DWELL-LOOPS)))
          (define evac-override-cd-ok? (evac-ready? best-reg))
          (define evac-crisis-override-ok?
            (and (not onscreen-nova-hold?)
                 is-evac-crisis-jump?
                 evac-override-cd-ok?
                 (>= dt-last-jump FAIRPLAY-MIN-SACCADE-DWELL-LOOPS)))
          (define crisis-override-ok?
            (and (not onscreen-nova-hold?)
                 (camera-bid-urgent-crisis? best-overall)
                 (not (and onscreen-high-stakes-hold?
                           (or (home-macro-or-base-region? best-reg)
                               (eq? best-reg 'perimeter-watch))))
                 (>= dt-last-jump
                     (max FAIRPLAY-MIN-SACCADE-DWELL-LOOPS
                          (fairplay-profile-min-crisis-dwell-loops profile)))
                 (>= (- frame (camera-scheduler-last-crisis-override-frame sched))
                     (fairplay-profile-crisis-override-cd-loops profile))))
          ;; A split evacuation can take two selections. Allow a ready
          ;; click exactly at expiry without renewing the visit.
          (define finishing-evacuation?
            (and is-nova-crisis-jump? evacuation-pending?
                 (<= frame (camera-scheduler-dwell-until-frame sched))
                 (eq? cur-focused-reg0 'raid-evac)))
          (define beats-onscreen?
            (and (not finishing-evacuation?)
                 (not onscreen-nova-hold?)
                 (not (and onscreen-high-stakes-hold?
                           (or (home-macro-or-base-region? best-reg)
                               (eq? best-reg 'perimeter-watch))))
                 (or (not best-onscreen)
                     (and (eq? best-overall best-onscreen)
                          (or (and is-evac-crisis-jump?
                                   evac-override-cd-ok?
                                   (not (in-fairplay-viewport? cx cy bx by 20.0 13.0))) ; physics: recenter P0 evac mineral line inside 22x15 box-select margin
                              (and (camera-bid-urgent-crisis? best-overall)
                                   (hash-empty? overdue-regs)
                                   (not has-pending-unbound-sync?)
                                   (not (for/or ([b (in-list all-bids)])
                                          (not (eq? (camera-bid-region-id b) best-reg))))
                                   (not (in-fairplay-viewport? cx cy bx by 20.0 14.0))))) ; physics: recenter isolated urgent >=12.0t rim target outside 20x14 after dwell
                     is-nova-crisis-jump?
                     (and is-evac-crisis-jump? evac-override-cd-ok? (not (eq? best-overall best-onscreen)))
                     starved-unbound-sync-beats-crisis?
                     combat-glance-beats-crisis?
                     (and (active-urgent-retreat-or-battle-bid? best-overall)
                          (routine-macro-glance-region? (camera-bid-region-id best-onscreen))
                          (not (camera-bid-urgent-crisis? best-onscreen)))
                     (and (camera-bid-urgent-crisis? best-overall)
                          (not (camera-bid-urgent-crisis? best-onscreen)))
                     (> (camera-bid-salience best-overall)
                        (+ (camera-bid-salience best-onscreen) SWITCH-HYSTERESIS-MARGIN)))))
          (cond
            [(and spm-headroom?
                  (or (not (and (field-camera-bid? best-overall)
                                (field-camera-bid? best-onscreen)))
                      (memq best-reg '(home-defense urgent-retreat disengage-retreat))
                      (field-rotation-ready? (camera-scheduler-spm-jump-frames sched) frame spm-cap))
                  debounce-ok?
                  (>= dt-last-jump FAIRPLAY-MIN-SACCADE-DWELL-LOOPS) ; physics: W54-P0-1 unconditional 16f FP-7 dwell floor on every >=11.5t move
                  (or routine-dwell-done?
                      crisis-override-ok?
                      unbound-sync-override-ok?
                      combat-glance-override-ok?
                      nova-crisis-override-ok?
                      evac-crisis-override-ok?)
                  beats-onscreen?)
             (define req-dwell
               (max FAIRPLAY-MIN-SACCADE-DWELL-LOOPS
                    (cond
                      [is-nova-crisis-jump?
                       (min NOVA-BALL-HOLD-MAX-LOOPS
                            (camera-bid-min-dwell-loops best-overall))]
                      [(and (not routine-dwell-done?) evac-crisis-override-ok?)
                       (max FAIRPLAY-MIN-SACCADE-DWELL-LOOPS
                            (camera-bid-min-dwell-loops best-overall))]
                      [(or starved-unbound-sync-beats-crisis?
                           combat-glance-beats-crisis?)
                       OVERDUE-MACRO-GLANCE-DWELL-LOOPS]
                      [(or is-macro-glance?
                           is-unbound-sync-reg?
                           (memq best-reg '(unit-morph-glance creep-front))
                           (base-macro-region? best-reg)
                           (per-base-econ-glance-region? best-reg))
                       (max OVERDUE-MACRO-GLANCE-DWELL-LOOPS
                            (camera-bid-min-dwell-loops best-overall))]
                      [(and (not routine-dwell-done?) crisis-override-ok?)
                       (max (fairplay-profile-min-crisis-dwell-loops profile)
                            (camera-bid-min-dwell-loops best-overall))]
                      [else
                       (max (fairplay-profile-min-routine-dwell-loops profile)
                            (camera-bid-min-dwell-loops best-overall))])))
             (set-camera-scheduler-cam-x! sched bx)
             (set-camera-scheduler-cam-y! sched by)
             (set-camera-scheduler-focused-region-id! sched best-reg)
             (if is-nova-crisis-jump?
                 (set-camera-scheduler-nova-hold-since-frame! sched frame)
                 (set-camera-scheduler-nova-hold-since-frame! sched -1)) ; governor-param: -1 inactive Nova timer sentinel
             (if (or (eq? best-reg 'home-defense)
                     (and (eq? best-reg 'main-army)
                          (camera-bid-urgent-crisis? best-overall)))
                 (set-camera-scheduler-home-defense-since-frame! sched frame)
                 (set-camera-scheduler-home-defense-since-frame! sched -1)) ; governor-param: -1 inactive combat timer sentinel
             (set-camera-scheduler-last-jump-frame! sched frame)
             (set-camera-scheduler-dwell-until-frame! sched (+ frame req-dwell))
             (hash-set! SCHED-SCREEN-STATE-HT sched (vector frame -1000 -1000)) ; governor-param: reset screen task tracker on new saccade
             (cond
               [is-unbound-sync-glance?
                (set-camera-scheduler-last-unbound-sync-frame! sched frame)]
               ;; A perimeter check never visited a mineral line. Charging
               ;; it against the economy cooldown can starve idle workers.
               [(and is-macro-glance? (not (eq? best-reg 'perimeter-watch)))
                (set-camera-scheduler-last-macro-glance-frame! sched frame)])
             (when (and (not routine-dwell-done?)
                        crisis-override-ok?
                        (not is-unbound-sync-glance?)
                        (not combat-glance-override-ok?))
               (set-camera-scheduler-last-crisis-override-frame! sched frame))
             (when is-evac-crisis-jump?
               (hash-set! SCHED-LAST-EVAC-JUMP-HT sched frame))
             (define new-jumps (cons frame (camera-scheduler-spm-jump-frames sched)))
             (set-camera-scheduler-spm-jump-frames! sched new-jumps)
             (hash-update! SCHED-TOTAL-SPM-JUMPS-HT sched add1 0) ; physics: increment cumulative >= 12.0t saccade counter
             (define new-spm (exact->inexact (length new-jumps)))
             (when (> new-spm (camera-scheduler-rolling-60s-spm-peak sched))
               (set-camera-scheduler-rolling-60s-spm-peak! sched new-spm))
             (hash-remove! (camera-scheduler-offscreen-wait-since-ht sched) best-reg)
             (let ([lsk (transient-wait-last-seen-key best-reg)])
               (when lsk
                 (hash-remove! (camera-scheduler-offscreen-wait-since-ht sched) lsk)))
             (when is-unbound-sync-reg?
               (hash-remove! (camera-scheduler-offscreen-wait-since-ht sched) 'unbound-macro-sync)
               (hash-remove! (camera-scheduler-offscreen-wait-since-ht sched) 'producer-bind-glance))
             (when (hash-has-key? (camera-scheduler-base-last-visited-ht sched)
                                  (camera-bid-region-id best-overall))
               (hash-set! (camera-scheduler-base-last-visited-ht sched)
                          (camera-bid-region-id best-overall)
                          frame))
             (mark-bases-in-viewport-visited! sched bx by frame)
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
