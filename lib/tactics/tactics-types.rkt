#lang racket/base

;; =============================================================================
;; Layer 3/4 Clean-Sheet Tactics & Squad Contracts (`lib/tactics/tactics-types.rkt`)
;; =============================================================================

(provide (struct-out macro-tactical-intent)
         (struct-out muster-intent) make-opening-intent
         (struct-out fairplay-tactical-budget)
         global-tactical-budget?
         (struct-out camera-salience-request)
         (struct-out field-camera-request)
         (struct-out sim-verdict)
         (struct-out squad-view)
         (struct-out tactical-command-batch)
         (struct-out tactics-step-result)
         CANONICAL-SQUAD-IDS
         CANONICAL-SQUAD-STATES
         make-default-macro-tactical-intent
         make-default-fairplay-tactical-budget)

(struct macro-tactical-intent
  (posture                ;; 'defend-rush | 'counter-timing | 'macro-expand | 'anti-turtle | 'cheese-build | 'cheese-commit
   timing-attack-ready?   ;; Boolean
   army-safety-floor      ;; Flonum
   primary-objective-xy   ;; (cons Flonum Flonum) or #f
   urgent-scout-pad-xy    ;; (cons Flonum Flonum) or #f
   defend-bases-xy        ;; (Listof (cons Flonum Flonum))
   leased-worker-tags     ;; (Listof Exact-Positive-Integer)
   cycling-raid           ;; #f or maxout-cycling-directive
   allow-orbital-scan?    ;; Boolean
   harass-enabled?)       ;; Boolean
  #:transparent)

(struct muster-intent macro-tactical-intent (producer) #:transparent)

(define (make-opening-intent producer posture ready? floor objective scout bases leases raid scan? harass?)
  (if producer
      (muster-intent posture ready? floor objective scout bases leases raid scan? harass? producer)
      (macro-tactical-intent posture ready? floor objective scout bases leases raid scan? harass?)))

(struct fairplay-tactical-budget
  (frame                   ;; Exact-Nonnegative-Integer
   cam-x                   ;; Flonum
   cam-y                   ;; Flonum
   viewport-w              ;; Flonum (24.0)
   viewport-h              ;; Flonum (18.0)
   camera-fixated?         ;; Boolean
   focused-squad-id        ;; Symbol or #f
   max-onscreen-batches    ;; Exact-Nonnegative-Integer
   max-offscreen-batches   ;; Exact-Nonnegative-Integer
   assigned-control-groups) ;; (HashTable Symbol Exact-Nonnegative-Integer)
  #:transparent)

;; An unbounded command viewport leaves the observer camera independent
;; of unit selection. The same batch limits and order ledger still apply.
(define (global-tactical-budget? budget)
  (and (eqv? +inf.0 (fairplay-tactical-budget-viewport-w budget))
       (eqv? +inf.0 (fairplay-tactical-budget-viewport-h budget))))

(struct camera-salience-request
  (squad-id               ;; Symbol
   focus-x                ;; Flonum
   focus-y                ;; Flonum
   salience               ;; Flonum 0.0 .. 1.0
   urgent-crisis?         ;; Boolean
   min-dwell-frames)      ;; Exact-Positive-Integer
  #:transparent)

;; Keep the command owner separate from the units asking for camera time.
(struct field-camera-request camera-salience-request (unit-tags) #:transparent)

(struct sim-verdict
  (commit-net-delta        ;; Flonum
   retreat-net-delta       ;; Flonum
   trade-ratio             ;; Flonum
   surviving-value-frac    ;; Flonum
   first-contact-loss-frac ;; Flonum
   standoff-radius         ;; Flonum
   blocked-by-stealth?     ;; Boolean
   recommended-action      ;; 'commit | 'standoff | 'retreat | 'await-detector
   priority-enemy-tag)     ;; Exact-Nonnegative-Integer
  #:transparent)

(struct squad-view
  (id                     ;; Symbol
   state                  ;; 'regroup | 'stage | 'commit | 'retreat
   unit-tags              ;; (Listof Exact-Positive-Integer)
   tether-squad-id        ;; Symbol or #f
   centroid-x             ;; Flonum
   centroid-y             ;; Flonum
   supply                 ;; Flonum
   verdict)               ;; sim-verdict or #f
  #:transparent)

(struct tactical-command-batch
  (squad-id               ;; Symbol
   selection-mode         ;; 'control-group | 'control-group-support | 'viewport-box | 'viewport-type-click | 'single-caster
   requires-viewport?     ;; Boolean
   kind                   ;; 'batch-attack-pos | 'batch-move | 'batch-attack-unit | 'batch-hold | 'batch-ability-no-target | 'cast-point | 'cast-unit
   ability-sym            ;; Symbol
   unit-tags              ;; Non-empty (Listof Exact-Positive-Integer)
   target-tag             ;; Exact-Nonnegative-Integer
   target-x               ;; Flonum or #f
   target-y               ;; Flonum or #f
   queue?)                ;; Boolean
  #:transparent)

(struct tactics-step-result
  (next-state             ;; Any (tactics-engine-state)
   command-batches        ;; (Listof tactical-command-batch)
   camera-requests        ;; (Listof camera-salience-request)
   squad-views            ;; (Listof squad-view)
   control-group-sync     ;; (HashTable Exact-Nonnegative-Integer (Listof Exact-Positive-Integer))
   needs-mobile-detector? ;; Boolean
   home-under-breach?)    ;; Boolean
  #:transparent)

(define CANONICAL-SQUAD-IDS
  '(home-defense main-army reinforce-staging harass-prong-a harass-prong-b detectors-support))

(define CANONICAL-SQUAD-STATES
  '(regroup stage commit retreat))

(define (make-default-macro-tactical-intent
         #:posture [posture 'macro-expand]
         #:timing-attack-ready? [timing-attack-ready? #f]
         #:army-safety-floor [army-safety-floor 0.0]
         #:primary-objective-xy [primary-objective-xy #f]
         #:urgent-scout-pad-xy [urgent-scout-pad-xy #f]
         #:defend-bases-xy [defend-bases-xy '()]
         #:leased-worker-tags [leased-worker-tags '()]
         #:cycling-raid [cycling-raid #f]
         #:allow-orbital-scan? [allow-orbital-scan? #t]
         #:harass-enabled? [harass-enabled? #t])
  (macro-tactical-intent
   posture
   timing-attack-ready?
   army-safety-floor
   primary-objective-xy
   urgent-scout-pad-xy
   defend-bases-xy
   leased-worker-tags
   cycling-raid
   allow-orbital-scan?
   harass-enabled?))

(define (make-default-fairplay-tactical-budget
         #:frame [frame 0]
         #:cam-x [cam-x 32.0] ; physics: default local viewport origin X
         #:cam-y [cam-y 32.0] ; physics: default local viewport origin Y
         #:viewport-w [viewport-w 24.0] ; physics: SC2 camera viewport width in tiles
         #:viewport-h [viewport-h 18.0] ; physics: SC2 camera viewport height in tiles
         #:camera-fixated? [camera-fixated? #t]
         #:focused-squad-id [focused-squad-id 'main-army]
         #:max-onscreen-batches [max-onscreen-batches 3] ; governor-param: default per-beat viewport batch budget
         #:max-offscreen-batches [max-offscreen-batches 1] ; governor-param: default off-screen minimap batch budget
         #:assigned-control-groups [assigned-control-groups (hasheq 'main-army 1 'home-defense 2 'reinforce-staging 3 'harass-prong-a 4 'harass-prong-b 5)])
  (fairplay-tactical-budget
   frame
   cam-x
   cam-y
   viewport-w
   viewport-h
   camera-fixated?
   focused-squad-id
   max-onscreen-batches
   max-offscreen-batches
   assigned-control-groups))
