#lang racket/base

;; =============================================================================
;; Layer 4.5 Human Fair-Play Contracts (`lib/fairplay/fairplay-types.rkt`)
;; Zero dependency on `lib/bot-runtime.rkt` or `lib/sc2-protobuf-ws.rkt`.
;; =============================================================================

(require racket/flonum
         racket/math)

(provide current-free-camera?
         fairplay-minimap-coordinate
         FAIRPLAY-VIEWPORT-WIDTH
         FAIRPLAY-VIEWPORT-HEIGHT
         FAIRPLAY-LOOPS-PER-SEC
         FAIRPLAY-LOOPS-PER-MIN
         FAIRPLAY-LOOPS-PER-5S
         FAIRPLAY-SPM-MIN-JUMP-TILES
         FAIRPLAY-SPM-MIN-DT-LOOPS
         FAIRPLAY-MIN-SACCADE-DWELL-LOOPS
         FAIRPLAY-POST-TASK-EXIT-LOOPS
         FAIRPLAY-MINIMAP-GRID-TILES
         FAIRPLAY-EPM-POINT-BUCKET-TILES
         FAIRPLAY-DECEL-GUARD-LOOPS
         FAIRPLAY-DRILL-ATK-GUARD-LOOPS
         FAIRPLAY-SAT-BASE-CADENCE-LOOPS
         FAIRPLAY-2BOX-SPLIT-CD-LOOPS
         FAIRPLAY-2BOX-MIN-SEP-TILES
         FAIRPLAY-SMOOTH-PAN-CD-LOOPS
         FAIRPLAY-STRAGGLER-COALESCE-TILES
         FAIRPLAY-STRAGGLER-DEFER-LOOPS
         FAIRPLAY-STRAGGLER-MAX-FRAC
         (struct-out fairplay-profile)
         (struct-out intent-cmd)
         (struct-out camera-bid)
         (struct-out fairplay-camera-move)
         (struct-out fairplay-unit-cmd)
         (struct-out attention-feedback)
         (struct-out fairplay-telemetry)
         (struct-out fairplay-step-result)
         make-pro-fairplay-profile
         make-intent-cmd
         make-camera-bid
         locality-class?
         intent-priority?
         fairplay-dist2d
         in-fairplay-viewport?
         quantize-fairplay-grid)

;; Live play opts in across planning and dispatch. Standalone replay tests
;; can still exercise the human camera and selection model.
(define current-free-camera? (make-parameter #f))

;; Canonical SC2 LotV Faster viewport & clock constants
(define FAIRPLAY-VIEWPORT-WIDTH 24.0) ; physics: standard 16:9 SC2 camera ground width in tiles
(define FAIRPLAY-VIEWPORT-HEIGHT 18.0) ; physics: standard 16:9 SC2 camera ground height in tiles
(define FAIRPLAY-LOOPS-PER-SEC 22.4) ; physics: SC2 Faster game loops per real second
(define FAIRPLAY-LOOPS-PER-MIN 1344) ; physics: 60s * 22.4 loops/sec = 1344 loops/min
(define FAIRPLAY-LOOPS-PER-5S 112) ; physics: 5s * 22.4 loops/sec = 112 loops
(define FAIRPLAY-SPM-MIN-JUMP-TILES 12.0) ; pro-data: >= 12.0t camera shift counts as new screen focus
(define FAIRPLAY-SPM-MIN-DT-LOOPS 6) ; pro-data: >= 0.27s debounce against continuous drag/pan
(define FAIRPLAY-MIN-SACCADE-DWELL-LOOPS 8) ; pro-data: 8f (357ms = 4f fixation + 4f exit; pro p10=9f across 22,062 saccades)
(define FAIRPLAY-POST-TASK-EXIT-LOOPS 4) ; pro-data: 4f (178ms; pro p25=4f, p50=6f post-last-click camera exit)
(define FAIRPLAY-MINIMAP-GRID-TILES 3.0) ; physics: coarse human minimap click resolution in tiles
(define FAIRPLAY-EPM-POINT-BUCKET-TILES 2.0) ; pro-data: 2.0t spatial bucket for EPM command dedup
(define FAIRPLAY-DECEL-GUARD-LOOPS 32) ; physics: 1.43s (> 28f) post-move/build gather decel-skip blocker
(define FAIRPLAY-DRILL-ATK-GUARD-LOOPS 20) ; physics: 0.89s (> 16f) post-gather worker attack drill-stack blocker
(define FAIRPLAY-SAT-BASE-CADENCE-LOOPS 32) ; pro-data: 1.43s per-base human saturation check cadence
(define FAIRPLAY-2BOX-SPLIT-CD-LOOPS 8) ; pro-data: 0.36s (8f) human 2-box wing split interval vs splash
(define FAIRPLAY-2BOX-MIN-SEP-TILES 4.5) ; physics: minimum spatial separation for 2-box splash split
(define FAIRPLAY-SMOOTH-PAN-CD-LOOPS 8) ; pro-data: 0.36s local camera tracking pan interval
(define FAIRPLAY-STRAGGLER-COALESCE-TILES 8.0) ; governor-param: 8.0t same-step 1-unit combat batch merge radius
(define FAIRPLAY-STRAGGLER-DEFER-LOOPS 64) ; pro-data: 2.86s (64f) lone straggler hold window for group formation
(define FAIRPLAY-STRAGGLER-MAX-FRAC 0.12) ; governor-param: <= 12% ceiling on standalone 1-unit combat straggler batches

(define (intent-priority? v)
  (and (exact-integer? v) (<= 0 v 4)))

(define (locality-class? v)
  (and (memq v '(global-hotkey minimap-coarse viewport-screen)) #t))

(define (fairplay-dist2d x1 y1 x2 y2)
  (define dx (fl- (exact->inexact x1) (exact->inexact x2)))
  (define dy (fl- (exact->inexact y1) (exact->inexact y2)))
  (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))

(define (in-fairplay-viewport? cx cy x y
                               [w FAIRPLAY-VIEWPORT-WIDTH]
                               [h FAIRPLAY-VIEWPORT-HEIGHT])
  (define fcx (exact->inexact cx))
  (define fcy (exact->inexact cy))
  (define fx (exact->inexact x))
  (define fy (exact->inexact y))
  (define hw (fl* 0.5 (exact->inexact w))) ; physics: half viewport width
  (define hh (fl* 0.5 (exact->inexact h))) ; physics: half viewport height
  (or (current-free-camera?)
      (and (fl>= fx (fl- fcx hw))
           (fl<= fx (fl+ fcx hw))
           (fl>= fy (fl- fcy hh))
           (fl<= fy (fl+ fcy hh)))))

(define (fairplay-minimap-coordinate v)
  (if (current-free-camera?) (exact->inexact v)
      (quantize-fairplay-grid v FAIRPLAY-MINIMAP-GRID-TILES)))

(define (quantize-fairplay-grid v grid-tiles)
  (define g (exact->inexact grid-tiles))
  (fl* (flround (fl/ (exact->inexact v) g)) g))

(struct fairplay-profile
  (name                        ;; Symbol
   race                        ;; 'Protoss | 'Terran | 'Zerg
   rolling-60s-apm-cap         ;; Flonum
   rolling-5s-burst-apm-cap    ;; Flonum
   rolling-60s-epm-cap         ;; Flonum
   rolling-60s-spm-cap         ;; Flonum
   min-routine-dwell-loops     ;; Exact-Positive-Integer
   min-crisis-dwell-loops      ;; Exact-Positive-Integer
   crisis-override-cd-loops    ;; Exact-Positive-Integer
   post-jump-fixation-loops    ;; Exact-Positive-Integer
   epm-dedup-loops             ;; Exact-Positive-Integer
   minimap-cmd-cd-loops)       ;; Exact-Positive-Integer
  #:transparent)

(struct intent-cmd
  (source                      ;; Symbol
   priority                    ;; 0..4
   squad-or-group-id           ;; Symbol
   unit-tags                   ;; (Listof Exact-Positive-Integer)
   ability-id                  ;; Exact-Positive-Integer
   target-kind                 ;; 'none | 'point | 'unit
   target-x                    ;; Flonum
   target-y                    ;; Flonum
   target-unit-tag             ;; Exact-Nonnegative-Integer
   queue?                      ;; Boolean
   allow-2box-split?)          ;; Boolean
  #:transparent)

(struct camera-bid
  (region-id                   ;; Symbol
   focus-x                     ;; Flonum
   focus-y                     ;; Flonum
   salience                    ;; Flonum
   urgent-crisis?              ;; Boolean
   min-dwell-loops)            ;; Exact-Positive-Integer
  #:transparent)

(struct fairplay-camera-move
  (cam-x                       ;; Flonum
   cam-y                       ;; Flonum
   z)                          ;; #f or Flonum
  #:transparent)

(struct fairplay-unit-cmd
  (ability-id                  ;; Exact-Positive-Integer
   target-kind                 ;; 'none | 'point | 'unit
   target-x                    ;; Flonum
   target-y                    ;; Flonum
   target-unit-tag             ;; Exact-Nonnegative-Integer
   unit-tags                   ;; Non-empty (Listof Exact-Positive-Integer); exact length 2 when ability-id = 1766
   queue?)                     ;; Boolean
  #:transparent)

(struct attention-feedback
  (frame                       ;; Exact-Nonnegative-Integer
   cam-x                       ;; Flonum
   cam-y                       ;; Flonum
   viewport-w                  ;; Flonum (24.0)
   viewport-h                  ;; Flonum (18.0)
   fixation-ready?             ;; Boolean
   focused-region-id           ;; Symbol
   dwell-remaining-loops       ;; Exact-Nonnegative-Integer
   apm-rolling-60s             ;; Flonum
   epm-rolling-60s             ;; Flonum
   spm-rolling-60s             ;; Flonum
   apm-step-budget-events      ;; Exact-Nonnegative-Integer
   bound-control-group-tags)   ;; Immutable-HashTable: Exact-Nonnegative-Integer -> (Listof Exact-Positive-Integer)
  #:transparent)

(struct fairplay-telemetry
  (total-emitted-cmds
   total-emitted-cam-moves
   total-replay-apm-events
   total-estimated-epm-events
   redundant-noop-suppressed
   offscreen-queued-for-cam
   budget-deferred-count
   rolling-60s-apm-peak
   rolling-60s-epm-peak
   rolling-60s-spm-peak)
  #:transparent)

(struct fairplay-step-result
  (wire-camera-action          ;; #f or fairplay-camera-move
   wire-unit-commands          ;; (Listof fairplay-unit-cmd)
   feedback                    ;; attention-feedback
   telemetry)                  ;; fairplay-telemetry
  #:transparent)

(define (make-pro-fairplay-profile [race 'Terran]
                                   #:name [name 'pro-balanced-2026]
                                   #:rolling-60s-apm-cap [apm-cap 540.0] ; pro-data: pro p75 rolling 60s APM cap (542.0 across 70 >=200-APM games)
                                   #:rolling-5s-burst-apm-cap [burst-cap 900.0] ; pro-data: pro p75 5s burst APM (948.0; allows Rapid-Fire Warp-In & Larva hold-repeat)
                                   #:rolling-60s-epm-cap [epm-cap 260.0] ; pro-data: pro p90 rolling 60s EPM governor ceiling (260.0; mean 165)
                                   #:rolling-60s-spm-cap [spm-cap 62.0] ; pro-data: pro p50-p75 rolling 60s SPM ceiling (p50=62, p75=70)
                                   #:min-routine-dwell-loops [routine-dwell 24] ; pro-data: 1.07s baseline screen dwell (released at 8f upon task completion when >=0.62 demand waits)
                                   #:min-crisis-dwell-loops [crisis-dwell 8] ; pro-data: 0.36s (8f) crisis override saccade floor
                                   #:crisis-override-cd-loops [crisis-cd 36] ; governor-param: 1.61s (36f) crisis override cooldown
                                   #:post-jump-fixation-loops [fixation 4] ; physics: 178ms post-jump visual fixation
                                   #:epm-dedup-loops [epm-dedup 20] ; pro-data: 0.89s (> 16f replay gl) non-combat exact no-op dedup window
                                   #:minimap-cmd-cd-loops [minimap-cd 20]) ; pro-data: 0.89s (20f) off-screen bound-CG minimap cadence
  (fairplay-profile
   name
   (if (memq race '(Protoss Terran Zerg)) race 'Terran)
   (exact->inexact apm-cap)
   (exact->inexact burst-cap)
   (exact->inexact epm-cap)
   (exact->inexact spm-cap)
   routine-dwell
   crisis-dwell
   crisis-cd
   fixation
   epm-dedup
   minimap-cd))

(define (make-intent-cmd #:source source
                         #:priority [priority 2]
                         #:squad-or-group-id [squad-or-group-id 'default]
                         #:unit-tags unit-tags
                         #:ability-id ability-id
                         #:target-kind [target-kind 'none]
                         #:target-x [target-x 0.0]
                         #:target-y [target-y 0.0]
                         #:target-unit-tag [target-unit-tag 0]
                         #:queue? [queue? #f]
                         #:allow-2box-split? [allow-2box-split? #f])
  (intent-cmd
   source
   priority
   squad-or-group-id
   unit-tags
   ability-id
   target-kind
   (exact->inexact target-x)
   (exact->inexact target-y)
   target-unit-tag
   (and queue? #t)
   (and allow-2box-split? #t)))

(define (make-camera-bid #:region-id region-id
                         #:focus-x focus-x
                         #:focus-y focus-y
                         #:salience [salience 0.5]
                         #:urgent-crisis? [urgent-crisis? #f]
                         #:min-dwell-loops [min-dwell-loops 32]) ; pro-data: default 32-loop human dwell
  (camera-bid
   region-id
   (exact->inexact focus-x)
   (exact->inexact focus-y)
   (exact->inexact salience)
   (and urgent-crisis? #t)
   (max 1 min-dwell-loops)))
