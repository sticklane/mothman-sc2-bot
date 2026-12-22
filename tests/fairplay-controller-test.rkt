#lang racket/base

;; =============================================================================
;; `tests/fairplay-controller-test.rkt`
;; Comprehensive Unit, Property & MPQ Replay Suite for `lib/fairplay/*` and
;; `tools/audit-human-fairplay.rkt`.
;; =============================================================================

(require rackunit
         rackunit/text-ui
         racket/file
         racket/flonum
         racket/list
         racket/math
         racket/path
         racket/runtime-path
         racket/set
         racket/string
         (only-in "../lib/neural/goal-cortex.rkt"
                  goal-directive?
                  goal-directive-activations
                  goal-activations?)
         "../lib/fairplay/fairplay-types.rkt"
         "../lib/fairplay/camera-scheduler.rkt"
         "../lib/fairplay/selection-batcher.rkt"
         "../lib/fairplay/human-attention-controller.rkt"
         "../lib/macro/macro-types.rkt"
         (only-in "../lib/macro/engine.rkt" make-macro-engine-state)
         "../lib/macro/resource-ledger.rkt"
         "../lib/macro/bo-executor.rkt"
         "../builds/schema.rkt"
         (only-in "../builds/registry.rkt" lookup-playbook-by-id)
         (only-in "../lib/opponent-world-model.rkt" opponent-world-summary)
         "../lib/plan/worker-saturation-policy.rkt"
         (only-in "../lib/plan/macro-ability-policy.rkt"
                  score-warp-reinforcement
                  fast-home-warp?
                  cannon-covered-warp?
                  make-macro-policy-latch
                  macro-oc-info
                  macro-self-unit-info
                  macro-enemy-info
                  macro-th-info
                  evaluate-terran-mule-policy
                  terran-oc-mule-allowed?
                  terran-mule-policy-result-uphill-scan-reserve?
                  terran-mule-policy-result-oc-energy-floor-ht
                  plan-zerg-queen-macro-abilities
                  zerg-queen-ability-decision-inject-pairs)
         "../lib/tactics/tactics-types.rkt"
         (only-in "../lib/tactics/concave-positioning.rkt"
                  plan-high-ground-vision-actions)
         (only-in "../lib/tactics/mode-and-stealth-safety.rkt"
                  make-mode-stealth-state
                  ms-unit-info
                  ms-directive-ability-id
                  ms-directive-unit-tags
                  mode-stealth-plan-directives
                  plan-mode-and-stealth-safety!)
         "../lib/perception/frame-perception.rkt"
         "../lib/sc2-game-constants.rkt"
         "../lib/sc2-tech-graph.rkt"
         "../lib/sc2-typed-commands.rkt"
         (prefix-in placement: "../lib/sc2-placement.rkt")
         (only-in "../lib/bot-runtime.rkt"
                  make-live-bot-runtime
                  [step-live-bot-runtime! runtime-step!]
                  rt-active-physical-refusals
                  current-step-stage-profiler
                  set-rt-skip-build-order?!
                  mothman-engine-v2-mode?
                  rt-scout-state
                  rt-attention-controller
                  rt-cheese-state
                  set-rt-cheese-mode?!
                  set-rt-cheese-profile!
                  cheese-mode-active?
                  rt-cheese-phase
                  rt-cheese-proxy-xy
                  rt-cheese-opening-viability
                  rt-cheese-proxy-worker-tags
                  ally-forward-or-proxy-structure?
                  evaluate-xelnaga-watchtower-scout-holds
                  hallucination-recon-scout-unit?
                  prepare-ally-units-for-tactics
                  rt-zero-econ-last-stand?
                  live-bot-runtime-posture
                  rt-l2-scratch
                  rt-endgame-sweep-state
                  rt-cheese-committed?
                  nexus-recall-decision?
                  nexus-recall-decision-nexus-tag
                  nexus-recall-decision-target-x
                  nexus-recall-decision-target-y
                  nexus-recall-decision-mode
                  nexus-recall-decision-captured-tags
                  nexus-recall-decision-captured-supply
                  nexus-recall-decision-ability-id
                  evaluate-protoss-nexus-strategic-recall)
         (only-in "../lib/sc2-protobuf-ws.rkt"
                  encode-uint32
                  encode-int32
                  encode-float32
                  encode-point2d
                  encode-submessage-field
                  decode-sc2-response
                  sc2-response-observation
                  sc2-observation->runtime-obs-hash
                  sc2-raw-camera-move?
                  sc2-raw-unit-command?
                  sc2-raw-unit-command-ability-id
                  sc2-raw-unit-command-unit-tags
                  fairplay-step-result->sc2-raw-actions)
         "../tools/audit-human-fairplay.rkt")

(define-runtime-path REPO-ROOT "..")

;; These historical traces audit the human viewport, fixation, and selection
;; rules. The production defaults are covered in global-runtime-test.rkt.
(define (step-live-bot-runtime! rt obs)
  (runtime-step! rt obs #:free-camera? #f))

(define-simple-check (check-null v) (null? v))

(define (check-blocked-retreat obs injured)
  ;; Occupy the mineral line with the attackers. Both wounded Drones
  ;; should now walk away from contact without targeting a mineral.
  (define patches
    (for/list ([patch (in-list (hash-ref obs 'mineral-patches))])
      (hash-set patch 'x 36.0)))
  (define result
    (step-live-bot-runtime! (make-live-bot-runtime #:race 'Zerg)
                            (hash-set obs 'mineral-patches patches)))
  (define cmds (fairplay-step-result-wire-unit-commands (hash-ref result 'fairplay-step-result)))
  (check-true
   (for/or ([cmd (in-list cmds)])
     (and (= (fairplay-unit-cmd-ability-id cmd) 16)
          (set=? (list->seteqv (fairplay-unit-cmd-unit-tags cmd)) injured)
          (< (fairplay-unit-cmd-target-x cmd) (hash-ref obs 'base-x))))))

;; =============================================================================
;; 1. Locality Classification & Cross-Module Adapter Contract Tests
;; =============================================================================

(define fairplay-suite
  (test-suite
   "Human Fair-Play & Attention Controller Suite"

(test-case "Immutable ability locality classification across Macro, Minimap & Viewport"
  ;; Global hotkeys
  (check-equal? (classify-ability-locality 560 'none) 'global-hotkey)   ; TRAIN_MARINE
  (check-equal? (classify-ability-locality 1343 'none) 'global-hotkey)  ; LARVATRAIN_ZERGLING
  (check-equal? (classify-ability-locality 730 'none) 'global-hotkey)   ; RESEARCH_STIMPACK
  (check-equal? (classify-ability-locality 1516 'none) 'global-hotkey)  ; MORPH_ORBITAL
  ;; Minimap coarse (TargetPoint Move / Patrol / Attack-Move ONLY!)
  (check-equal? (classify-ability-locality 16 'point) 'minimap-coarse)  ; MOVE point
  (check-equal? (classify-ability-locality 23 'point) 'minimap-coarse)  ; ATTACK-MOVE point
  (check-equal? (classify-ability-locality 17 'point) 'minimap-coarse)  ; PATROL point
  ;; Viewport required (ALL unit-targets, builds, Warp-Ins, Scan 399 / raw_abil=4448, Rally, spells, Siege/Burrow, Archon)
  (check-equal? (classify-ability-locality 399 'point) 'viewport-screen); SCANNER_SWEEP (raw_abil=4448)
  (check-equal? (classify-ability-locality 3673 'point) 'viewport-screen); RALLY_UNITS point
  (check-equal? (classify-ability-locality 23 'unit) 'viewport-screen)  ; ATTACK focus-fire!
  (check-equal? (classify-ability-locality 3666 'unit) 'viewport-screen); HARVEST_GATHER
  (check-equal? (classify-ability-locality 321 'point) 'viewport-screen); BUILD_BARRACKS
  (check-equal? (classify-ability-locality 1414 'point) 'viewport-screen); WARP_IN_STALKER
  (check-equal? (classify-ability-locality 251 'unit) 'viewport-screen) ; INJECT_LARVA
  (check-equal? (classify-ability-locality 171 'unit) 'viewport-screen) ; CALLDOWN_MULE
  (check-equal? (classify-ability-locality 3755 'unit) 'viewport-screen); CHRONO_BOOST
  (check-equal? (classify-ability-locality 1036 'point) 'viewport-screen); PSI_STORM
  (check-equal? (classify-ability-locality 388 'none) 'global-hotkey)   ; SIEGE_MODE (W45-F1 bound-CG NoTarget)
  (check-equal? (classify-ability-locality 1766 'none) 'viewport-screen)); MORPH_ARCHON

(test-case "Cross-module bridges: macro-order, sat-directive, and tactical-command-batch"
  ;; A single intent covers the three assigned primary slots before event pricing.
  (define m-ord
    (macro-order 'train-batch 'marine 3 'barracks-reactor 'auto #f #f 'T1-core 'bio-prod))
  (define m-intents (macro-order->intent-cmds m-ord '(101 102 103)))
  (check-equal? (length m-intents) 1)
  (check-equal? (intent-cmd-ability-id (car m-intents)) 560)
  (check-equal? (intent-cmd-unit-tags (car m-intents)) '(101 102 103))

  ;; 2. Gas Assimilator build -> UnitTarget (882) on geyser tag
  (define g-ord
    (macro-order 'build 'assimilator 1 'worker 'main #f '(34.0 . 36.0) 'T1-core 'gas-1))
  (define g-intents
    (macro-order->intent-cmds g-ord '(201) #:target-unit-tag 9001))
  (check-equal? (length g-intents) 1)
  (check-equal? (intent-cmd-ability-id (car g-intents)) 882)
  (check-equal? (intent-cmd-target-kind (car g-intents)) 'unit)
  (check-equal? (intent-cmd-target-unit-tag (car g-intents)) 9001)

  ;; 3. Saturation directive -> 3666 viewport-screen intent
  (define sc (sat-directive 'harvest-gather '(301 302 303) 9001 #f 'gas-fill))
  (define s-it (sat-cmd->intent-cmd sc 32.0 32.0 #:base-id 'base-main))
  (check-true (intent-cmd? s-it))
  (check-equal? (intent-cmd-ability-id s-it) 3666)
  (check-equal? (intent-cmd-unit-tags s-it) '(301 302 303))

  ;; 4. Tactical batch & camera salience request -> intent-cmd & camera-bid
  (define tb
    (tactical-command-batch 'main-army 'viewport-box #t 'batch-attack-unit 'attack
                            '(401 402 403 404 405) 8888 80.0 80.0 #f))
  (define t-it (tactical-batch->intent-cmd tb))
  (check-true (intent-cmd? t-it))
  (check-equal? (intent-cmd-source t-it) 'tactical-viewport)
  (check-equal? (intent-cmd-target-unit-tag t-it) 8888)

  (define creq (camera-salience-request 'home-defense 32.0 32.0 0.95 #t 24))
  (define cbid (salience-req->camera-bid creq))
  (check-true (camera-bid-urgent-crisis? cbid))
  (check-equal? (camera-bid-min-dwell-loops cbid) 24))

;; =============================================================================
;; 2. Post-Jump 4-Frame Visual Fixation Lock & P0..P4 Locality Coupling
;; =============================================================================

(test-case "P0 off-screen viewport command withholds execution until jump + 4-loop fixation"
  (define ctrl (make-human-attention-controller #:initial-cam-x 32.0 #:initial-cam-y 32.0))
  (attention-controller-bind-control-group! ctrl 5 '(101 102)) ; bound Barracks in CG 5

  ;; At frame 100, a P0 crisis focus-fire (ability 23, target-kind 'unit) arrives at (120, 120)
  ;; alongside a global-hotkey Marine train on CG 5.
  (define p0-focus
    (make-intent-cmd #:source 'tactical-viewport
                     #:priority 0
                     #:squad-or-group-id 'home-defense
                     #:unit-tags '(401 402 403 404)
                     #:ability-id 23
                     #:target-kind 'unit
                     #:target-x 120.0
                     #:target-y 120.0
                     #:target-unit-tag 9999))
  (define macro-train
    (macro-order->intent-cmds
     (macro-order 'train-batch 'marine 2 'barracks 'auto #f #f 'T1-core 'bio-prod)
     '(101 102)))

  ;; Step at frame 100: camera MUST jump to (120, 120), fixation-ready? MUST become #f,
  ;; P0 focus-fire MUST be withheld (0 offscreen/0ms clicks!), while global-hotkey train fires!
  (define r100 (step-human-attention-controller! ctrl #f 100 (cons p0-focus macro-train)))
  (check-true (fairplay-camera-move? (fairplay-step-result-wire-camera-action r100)))
  (check-equal? (fairplay-camera-move-cam-x (fairplay-step-result-wire-camera-action r100)) 120.0)
  (check-false (attention-feedback-fixation-ready? (fairplay-step-result-feedback r100)))
  (check-equal? (map fairplay-unit-cmd-ability-id (fairplay-step-result-wire-unit-commands r100))
                '(560 560))

  ;; Frames 101, 102, 103 (dt = 1, 2, 3 < 4): P0 viewport action STILL withheld during eye fixation!
  (for ([f (in-list '(101 102 103))])
    (define rf (step-human-attention-controller! ctrl #f f (list p0-focus)))
    (check-false (attention-feedback-fixation-ready? (fairplay-step-result-feedback rf)))
    (check-null (fairplay-step-result-wire-unit-commands rf)))

  ;; Frame 104 (dt = 4 == 178ms): fixation completes -> batched P0 focus-fire executes cleanly!
  (define r104 (step-human-attention-controller! ctrl #f 104 (list p0-focus)))
  (check-true (attention-feedback-fixation-ready? (fairplay-step-result-feedback r104)))
  (check-equal? (length (fairplay-step-result-wire-unit-commands r104)) 1)
  (define emitted (car (fairplay-step-result-wire-unit-commands r104)))
  (check-equal? (fairplay-unit-cmd-ability-id emitted) 23)
  (check-equal? (fairplay-unit-cmd-unit-tags emitted) '(401 402 403 404))
  (check-equal? (fairplay-unit-cmd-target-unit-tag emitted) 9999))

;; =============================================================================
;; 3. Archon Morph (1766) Exact 2-Tag Pair Chunking & Typed Wire Codec
;; =============================================================================

(test-case "Archon morph (1766) chunks into exact 2-tag Templar pairs and drops odd singleton"
  (define ctrl (make-human-attention-controller #:initial-cam-x 50.0 #:initial-cam-y 50.0))
  (define archon-it
    (make-intent-cmd #:source 'tactical-viewport
                     #:priority 1
                     #:squad-or-group-id 'main-army
                     #:unit-tags '(501 502 503 504 505) ; 5 Templars -> 2 pairs + 1 dropped odd tag
                     #:ability-id 1766
                     #:target-kind 'none
                     #:target-x 50.0
                     #:target-y 50.0))
  (define res (step-human-attention-controller! ctrl #f 40 (list archon-it)))
  (define cmds (fairplay-step-result-wire-unit-commands res))
  (check-equal? (length cmds) 2)
  (for ([c (in-list cmds)])
    (check-equal? (fairplay-unit-cmd-ability-id c) 1766)
    (check-equal? (length (fairplay-unit-cmd-unit-tags c)) 2))
  (check-equal? (sort (append-map fairplay-unit-cmd-unit-tags cmds) <)
                '(501 502 503 504))
  ;; Verify Layer-1 TypedSc2WireAction conversion emits WireCmdArchon structs
  (define typed-acts (fairplay-step-result->typed-wire-actions res))
  (check-equal? (length typed-acts) 2)
  (check-true (andmap WireCmdArchon? typed-acts)))

(test-case "fairplay-step-result->typed-wire-actions encodes camera, none, point, unit, and 1766"
  (define synth-res
    (fairplay-step-result
     (fairplay-camera-move 64.0 72.0 #f)
     (list (fairplay-unit-cmd 560 'none 0.0 0.0 0 '(101 102) #f)
           (fairplay-unit-cmd 23 'point 80.0 84.0 0 '(401 402 403) #f)
           (fairplay-unit-cmd 23 'unit 80.0 84.0 9001 '(401 402 403) #f)
           (fairplay-unit-cmd 1766 'none 0.0 0.0 0 '(501 502) #t))
     (attention-controller-feedback (make-human-attention-controller))
     (attention-controller-telemetry (make-human-attention-controller))))
  (define typed-list (fairplay-step-result->typed-wire-actions synth-res))
  (check-equal? (length typed-list) 5)
  (check-true (WireCameraMove? (list-ref typed-list 0)))
  (check-true (WireCmdNone? (list-ref typed-list 1)))
  (check-true (WireCmdPoint? (list-ref typed-list 2)))
  (check-true (WireCmdUnit? (list-ref typed-list 3)))
  (check-true (WireCmdArchon? (list-ref typed-list 4))))

(test-case "Offline research table covers all 85 SC2-TECH-GRAPH upgrades + tactical ability aliases"
  ;; Ensure offline mode (SC2-LIVE-DATA-ACTIVE? = #f) resolves every single SC2-TECH-GRAPH research node
  (define prev-live (unbox SC2-LIVE-DATA-ACTIVE?))
  (dynamic-wind
    (lambda () (set-box! SC2-LIVE-DATA-ACTIVE? #f))
    (lambda ()
      (define research-nodes
        (filter (lambda (n) (eq? (sc2-tech-node-kind n) 'research))
                SC2-TECH-NODES-LIST))
      (check-true (>= (length research-nodes) 85))
      (for ([n (in-list research-nodes)])
        (define usym (sc2-tech-node-id n))
        (define ab-id (resolve-symbol-ability-id 'research usym))
        (check-true (and (exact-positive-integer? ab-id) (> ab-id 0))
                    (format "Missing offline research ability ID for ~a" usym))
        (check-equal? (classify-ability-locality ab-id 'none) 'global-hotkey
                      (format "Research ~a (~a) must classify as global-hotkey" usym ab-id))
        (define r-ord
          (macro-order 'research usym 1 (sc2-tech-node-producer-slot n) 'auto #f #f 'T2-macro 'upg))
        (define r-its (macro-order->intent-cmds r-ord '(888)))
        (check-equal? (length r-its) 1 (format "macro-order->intent-cmds dropped research ~a" usym))
        (check-equal? (intent-cmd-ability-id (car r-its)) ab-id)))
    (lambda () (set-box! SC2-LIVE-DATA-ACTIVE? prev-live)))

  ;; Verify tactical ability aliases (archon-warp, 13 Sentry hallucinations, burrow-lurker, etc.)
  (check-equal? (resolve-symbol-ability-id 'ability 'archon-warp) 1766)
  (define tb-archon
    (tactical-command-batch 'main-army 'viewport-box #t 'batch-ability-no-target 'archon-warp
                            '(601 602) 0 50.0 50.0 #f))
  (define it-archon (tactical-batch->intent-cmd tb-archon))
  (check-true (intent-cmd? it-archon))
  (check-equal? (intent-cmd-ability-id it-archon) 1766)

  (for ([hsym '(hallucination-archon
                hallucination-colossus
                hallucination-high-templar
                hallucination-immortal
                hallucination-phoenix
                hallucination-probe
                hallucination-stalker
                hallucination-void-ray
                hallucination-warp-prism
                hallucination-zealot
                hallucination-oracle
                hallucination-disruptor
                hallucination-adept)])
    (define hid (resolve-symbol-ability-id 'ability hsym))
    (check-true (exact-positive-integer? hid) (format "Missing hallucination ~a" hsym))
    (check-equal? (classify-ability-locality hid 'none) 'global-hotkey))

  (check-equal? (resolve-symbol-ability-id 'ability 'burrow-lurker) 2108)
  (check-equal? (resolve-symbol-ability-id 'ability 'unburrow-lurker) 2110)
  (check-equal? (resolve-symbol-ability-id 'ability 'burrow-widow-mine) 2095)
  (check-equal? (resolve-symbol-ability-id 'ability 'unburrow-widow-mine) 2097)
  (check-equal? (resolve-symbol-ability-id 'ability 'attack-unit) 23)
  (check-equal? (resolve-symbol-ability-id 'ability 'baneling-explode) 42)
  (check-equal? (resolve-symbol-ability-id 'spell 'viper-consume-structure) 2073)
  (check-equal? (resolve-symbol-ability-id 'spell 'effect-repair) 3685)
  (check-equal? (resolve-symbol-ability-id 'ability 'bunker-unload) 408)
  (check-equal? (resolve-symbol-ability-id 'ability 'nydus-unload) 1438)
  (check-equal? (resolve-symbol-ability-id 'ability 'nydus-worm-unload) 2371))

;; =============================================================================
;; 4. Harvest Fair-Play Guards: Loop-0 Split, 3667 Return, 32f Decel-Skip & Drill Ban
;; =============================================================================

(test-case "Blocks loop-0 splits, explicit 3667 return, <=31f Move->Gather decel skips, and enemy-TH drills"
  (define ctrl (make-human-attention-controller #:initial-cam-x 32.0 #:initial-cam-y 32.0))

  ;; 1. Loop 0 gather split & explicit 3667 return are suppressed
  (define r0
    (step-human-attention-controller!
     ctrl #f 0
     (list (make-intent-cmd #:source 'macro-sat #:unit-tags '(701 702) #:ability-id 3666
                            #:target-kind 'unit #:target-x 32.0 #:target-y 32.0 #:target-unit-tag 8001)
           (make-intent-cmd #:source 'macro-sat #:unit-tags '(701) #:ability-id 3667
                            #:target-kind 'none #:target-x 32.0 #:target-y 32.0))))
  (check-null (fairplay-step-result-wire-unit-commands r0))

  ;; 2. Worker 701 moves at frame 200 -> 3666 blocked at frames 204, 212, 228, 231; allowed at 232!
  (define r-move
    (step-human-attention-controller!
     ctrl #f 200
     (list (make-intent-cmd #:source 'tactical-viewport #:unit-tags '(701) #:ability-id 16
                            #:target-kind 'point #:target-x 34.0 #:target-y 34.0))))
  (check-equal? (length (fairplay-step-result-wire-unit-commands r-move)) 1)

  (for ([f (in-list '(204 212 228 231))])
    (define rf
      (step-human-attention-controller!
       ctrl #f f
       (list (make-intent-cmd #:source 'worker-retreat #:unit-tags '(701) #:ability-id 3666
                              #:target-kind 'unit #:target-x 30.0 #:target-y 30.0 #:target-unit-tag 8001))))
    (check-null (fairplay-step-result-wire-unit-commands rf)))

  (define r232
    (step-human-attention-controller!
     ctrl #f 232
     (list (make-intent-cmd #:source 'worker-retreat #:unit-tags '(701) #:ability-id 3666
                            #:target-kind 'unit #:target-x 30.0 #:target-y 30.0 #:target-unit-tag 8001))))
  (check-equal? (length (fairplay-step-result-wire-unit-commands r232)) 1)
  (check-equal? (fairplay-unit-cmd-ability-id (car (fairplay-step-result-wire-unit-commands r232))) 3666)

  ;; 3. Enemy-TownHall mineral-walk phase-drill blocked via FramePerception
  (define fp-enemy-base
    (build-frame-perception
     300
     (list (hash 'id 701 'type 'scv 'x 135.0 'y 135.0))
     '()
     '()
     (list (hash 'id 9500 'type 'nexus 'x 140.0 'y 140.0))
     #:race 'Terran))
  (define ctrl-enemy (make-human-attention-controller #:initial-cam-x 138.0 #:initial-cam-y 138.0))
  (define r-drill
    (step-human-attention-controller!
     ctrl-enemy fp-enemy-base 300
     (list (make-intent-cmd #:source 'tactical-viewport #:unit-tags '(701 702 703 704)
                            #:ability-id 3666 #:target-kind 'unit
                            #:target-x 142.0 #:target-y 142.0 #:target-unit-tag 8999))))
  (check-null (fairplay-step-result-wire-unit-commands r-drill))

  ;; 4. Legal on-screen control-group binding: off-screen Barracks NOT bound until camera visits
  (define fp-two-bases
    (build-frame-perception
     400
     '()
     (list (hash 'id 10 'type 'command-center 'x 32.0 'y 32.0)
           (hash 'id 99 'type 'barracks 'x 110.0 'y 110.0))
     '()
     '()
     #:race 'Terran))
  (define ctrl-cg (make-human-attention-controller #:initial-cam-x 32.0 #:initial-cam-y 32.0))
  (define r-cg1
    (step-human-attention-controller!
     ctrl-cg fp-two-bases 400
     (list (make-intent-cmd #:source 'macro-train #:unit-tags '(99) #:ability-id 560 #:target-kind 'none))))
  ;; Off-screen unbound Barracks (99) is withheld; on-screen CC (10) IS bound into CG 4!
  (check-null (fairplay-step-result-wire-unit-commands r-cg1))
  (check-equal? (hash-ref (attention-feedback-bound-control-group-tags (fairplay-step-result-feedback r-cg1)) 4 '())
                '(10)))

;; =============================================================================
;; 5. High-Load Stress Simulation: 3-Minute Full Match & FP-2..FP-8 Audit Gate
;; =============================================================================

(test-case "3-minute 50-unit stress test obeys 380 APM / 320 EPM / 44 SPM caps and passes FP-2..FP-8"
  (define ctrl (make-human-attention-controller #:profile (make-pro-fairplay-profile 'Terran)
                                                #:initial-cam-x 32.0
                                                #:initial-cam-y 32.0))
  (define squad-tags (for/list ([i (in-range 1 31)]) (+ 1000 i))) ; 30 Marines
  (define harass-tags '(2001 2002 2003 2004))
  (define rax-tags '(301 302 303))
  (attention-controller-bind-control-group! ctrl 1 squad-tags)
  (attention-controller-bind-control-group! ctrl 2 harass-tags)
  (attention-controller-bind-control-group! ctrl 5 rax-tags)

  ;; Simulate 4,032 loops (3.0 minutes at 4-frame step = 1,008 steps) under heavy demand:
  ;; - Unbatched 30-unit per-unit concave/kite flood every step (tests mandatory squad coalescing!)
  ;; - Periodic camera transitions between Main Base (32, 32), Natural (60, 48), and Front (96, 88)
  ;; - Off-screen harass prong attempting minimap moves every step (tests 45f/3.0t throttle!)
  ;; - Continuous macro production on CG 5
  (define recorded '())
  (for ([frame (in-range 4 4036 4)])
    (define phase (modulo (quotient frame 48) 3))
    (define-values (focus-x focus-y focus-reg)
      (case phase
        [(0) (values 96.0 88.0 'main-army)]
        [(1) (values 32.0 32.0 'base-main)]
        [else (values 60.0 48.0 'base-nat)]))

    ;; Generate 30 per-unit radial offset intents to verify selection-batcher collapses them into 1-2 batches!
    (define ab-now (if (even? (quotient frame 12)) 23 16))
    (define per-unit-flood
      (for/list ([u (in-list squad-tags)] [k (in-naturals)])
        (make-intent-cmd #:source 'tactical-viewport
                         #:priority 2
                         #:squad-or-group-id 'main-army
                         #:unit-tags (list u)
                         #:ability-id ab-now
                         #:target-kind 'point
                         #:target-x (+ 96.0 (* 0.25 (- k 15)))
                         #:target-y (+ 88.0 (* 0.15 (modulo k 5)))
                         #:allow-2box-split? (= (modulo frame 72) 0))))

    (define offscreen-harass
      (make-intent-cmd #:source 'tactical-squad
                       #:priority 3
                       #:squad-or-group-id 'harass-prong-a
                       #:unit-tags harass-tags
                       #:ability-id 23
                       #:target-kind 'point
                       #:target-x (+ 140.5 (* 0.1 (modulo frame 16)))
                       #:target-y 44.3))

    (define macro-intents
      (if (= (modulo frame 24) 0)
          (list (make-intent-cmd #:source 'macro-train
                                 #:priority 1
                                 #:squad-or-group-id 'cg-macro-prod
                                 #:unit-tags rax-tags
                                 #:ability-id 560
                                 #:target-kind 'none))
          '()))

    (define explicit-bid
      (list (make-camera-bid #:region-id focus-reg
                             #:focus-x focus-x
                             #:focus-y focus-y
                             #:salience 0.85
                             #:urgent-crisis? #f
                             #:min-dwell-loops 40)))

    (define res
      (step-human-attention-controller!
       ctrl #f frame
       (append macro-intents per-unit-flood (list offscreen-harass))
       explicit-bid))
    (set! recorded (cons (cons frame res) recorded)))

  (define tel (attention-controller-telemetry ctrl))
  (check-true (<= (fairplay-telemetry-rolling-60s-apm-peak tel) 540.0))
  (check-true (<= (fairplay-telemetry-rolling-60s-epm-peak tel) 260.0))
  (check-true (<= (fairplay-telemetry-rolling-60s-spm-peak tel) 62.0))

  ;; Convert full 3-minute trace into exact SC2 replay events and run FP-2..FP-8 gate!
  (define trace-evs
    (controller-step-results->trace-events (reverse recorded)
                                           #:initial-cam-xy '(32.0 . 32.0)))
  (define audit
    (audit-event-trace-fairplay trace-evs 4032
                                #:initial-cam-xy '(32.0 . 32.0)
                                #:combat-army-count 34
                                #:strict-bot? #t))
  (define gates (hash-ref audit 'gates))
  (define metrics (hash-ref audit 'metrics))
  (for ([gk '(FP2_MINERAL_DECEL_SKIPS
              FP3_OPENING_SPLIT_AND_BOUNCE_LOCK
              FP4_MINERAL_DRILL_STACKS
              FP5_HUMAN_APM_AND_BURST
              FP6_HUMAN_EPM_AND_SPAM_RATIO
              FP7_HUMAN_SPM_AND_FIXATION_DWELL
              FP8_VIEWPORT_LOCALITY_AND_BATCHING)])
    (check-true (hash-ref gates gk) (format "Expected ~a to PASS; metrics=~s" gk metrics)))
  (check-true (hash-ref audit 'pass))
  (check-true (>= (hash-ref metrics 'avg_combat_batch_tags) 4.0)))

;; =============================================================================
;; 6. Negative Adversarial Replay Audit Tests & Static + MPQ Corpus Verification
;; =============================================================================

(test-case "Adversarial trace injections trigger each FP-2..FP-8 failure mode accurately"
  ;; FP-2 failure: worker Move at f=100 -> Gather at f=112 (dt=12f decel skip)
  (define bad-decel
    (audit-event-trace-fairplay
     (list (fairplay-trace-ev 100 0 'cmd '(move point 34.0 34.0 0 (701) 16))
           (fairplay-trace-ev 112 0 'cmd '(worker-gather unit 32.0 32.0 8001 (701) 3666)))
     1500
     #:worker-tags (seteqv 701)
     #:strict-bot? #t))
  (check-false (hash-ref (hash-ref bad-decel 'gates) 'FP2_MINERAL_DECEL_SKIPS))

  ;; FP-3 failure: loop-0 worker split
  (define bad-f0
    (audit-event-trace-fairplay
     (list (fairplay-trace-ev 0 0 'cmd '(worker-gather unit 32.0 32.0 8001 (701 702) 3666)))
     1500
     #:strict-bot? #t))
  (check-false (hash-ref (hash-ref bad-f0 'gates) 'FP3_OPENING_SPLIT_AND_BOUNCE_LOCK))

  ;; FP-4 failure: 4 workers mineral-drilling (3666 at f=400 -> 23 at f=404)
  (define bad-drill
    (audit-event-trace-fairplay
     (list (fairplay-trace-ev 400 0 'cmd '(worker-gather unit 32.0 32.0 8001 (701 702 703 704) 3666))
           (fairplay-trace-ev 404 0 'cmd '(attack unit 33.0 33.0 9001 (701 702 703 704) 23)))
     1500
     #:strict-bot? #t))
  (check-false (hash-ref (hash-ref bad-drill 'gates) 'FP4_MINERAL_DRILL_STACKS))

  ;; FP-7 & FP-8 failure: camera jump at f=200 + viewport click 1 loop later, plus offscreen click
  (define bad-vp
    (audit-event-trace-fairplay
     (list (fairplay-trace-ev 0 0 'cam-update '(32.0 32.0))
           (fairplay-trace-ev 200 0 'cam-update '(100.0 100.0))
           (fairplay-trace-ev 201 0 'cmd '(viewport-action point 100.0 100.0 0 (501) 1036))
           (fairplay-trace-ev 220 0 'cmd '(attack unit 30.0 30.0 9999 (501 502 503 504) 23)))
     1500
     #:strict-bot? #t))
  (check-false (hash-ref (hash-ref bad-vp 'gates) 'FP7_HUMAN_SPM_AND_FIXATION_DWELL))
  (check-false (hash-ref (hash-ref bad-vp 'gates) 'FP8_VIEWPORT_LOCALITY_AND_BATCHING)))

(test-case "FP-1 static scanner & real MPQ pro_corpus .SC2Replay decoding pass"
  ;; Static check on owned fairplay files, tool, and test
  (define owned-paths
    (list (build-path REPO-ROOT "lib" "fairplay")
          (build-path REPO-ROOT "tools" "audit-human-fairplay.rkt")
          (build-path REPO-ROOT "tests" "fairplay-controller-test.rkt")))
  (define st (audit-static-fairplay owned-paths))
  (check-true (hash-ref st 'pass) (format "Static audit failed: ~s" st))
  (check-equal? (hash-ref st 'em_dash_hits) 0)
  (check-equal? (hash-ref st 'en_dash_hits) 0)
  (check-equal? (hash-ref st 'fairplay_layering_hits) 0)

  ;; Real MPQ .SC2Replay decoding on replays/pro_corpus/
  (define pro-dir (build-path REPO-ROOT "replays" "pro_corpus"))
  (when (directory-exists? pro-dir)
    (define rep (audit-replay-path-or-dir pro-dir #:limit 3))
    (check-true (hash-ref rep 'pass) (format "MPQ replay audit failed: ~s" rep))
    (check-equal? (hash-ref rep 'replays_passed) 3)
    (for ([r (in-list (hash-ref rep 'reports))])
      (check-true (> (hash-ref r 'events_decoded 0) 200)))))

  (test-case "Wave 2.2A full-repo static fairplay audit and v2 step-live-bot-runtime! cutover"
    ;; 1. Full-repo static audit across builds/, lib/, bots/, sim/ passes with 0 banned exploits
    (define full-st (audit-static-fairplay))
    (check-true (hash-ref full-st 'pass))
    (check-equal? (hash-ref full-st 'banned_exploit_hits) 0)
    (check-equal? (hash-ref full-st 'fairplay_layering_hits) 0)
    (check-equal? (hash-ref full-st 'em_dash_hits) 0)
    (check-equal? (hash-ref full-st 'en_dash_hits) 0)

    ;; 2. Exercise the legacy viewport rules on v2, including opening and snapshot centering.
    (check-true (mothman-engine-v2-mode? (hash)))
    (define rt-macro (make-live-bot-runtime #:race 'Terran))
    (define res-m1
      (step-live-bot-runtime!
       rt-macro
       (hash 'frame 4
             'race 'Terran
             'enemy-race 'Zerg
             'minerals 50
             'gas 0
             'supply-used 12
             'supply-cap 15
             'mineral-harvesters 12
             'vespene-harvesters 0
             'base-x 32.0
             'base-y 32.0
             'natural-x 48.0
             'natural-y 40.0
             'enemy-x 160.0
             'enemy-y 160.0
             'ally-buildings (list (hash 'id 501 'type 'command-center 'x 32.0 'y 32.0
                                         'hp 1500 'max-hp 1500 'build-progress 1.0
                                         'assigned-harvesters 12 'ideal-harvesters 16))
             'ally-units (for/list ([i (in-range 12)])
                           (hash 'id (+ 601 i) 'type 'scv 'x 30.0 'y 32.0 'hp 45 'max-hp 45
                                 'order-ability-id 295 'order-target-id 901))
             'mineral-patches (list (hash 'id 901 'type 'mineral-field 'x 26.0 'y 32.0 'mineral-contents 1500)))))
    (define fp-m1 (hash-ref res-m1 'fairplay-step-result #f))
    (check-true (fairplay-step-result? fp-m1))
    (define wire-m1 (fairplay-step-result->sc2-raw-actions fp-m1))
    ;; SCV (524) trained immediately on tick 1 because CC at (32, 32) is centered & fixated!
    (check-true (ormap (lambda (c)
                         (and (sc2-raw-unit-command? c)
                              (= (sc2-raw-unit-command-ability-id c) 524)))
                       wire-m1))

    ;; 3. Mid-fight tactical unit test at (100, 100) centers camera on combat squad on tick 1
    ;;    with fixation-ready? = #t and emits 1 batched squad command!
    (define rt-fight (make-live-bot-runtime #:race 'Terran #:skip-build-order? #t))
    (set-rt-skip-build-order?! rt-fight #t)
    (define res-f1
      (step-live-bot-runtime!
       rt-fight
       (hash 'frame 0
             'race 'Terran
             'enemy-race 'Zerg
             'base-x 32.0
             'base-y 32.0
             'enemy-x 110.0
             'enemy-y 100.0
             'ally-units (for/list ([i (in-range 8)])
                           (hash 'id (+ 1001 i) 'type 'marine
                                 'x (+ 99.0 (* 0.4 i)) 'y 100.0
                                 'hp 45 'max-hp 45))
             'enemy-units (for/list ([i (in-range 6)])
                            (hash 'id (+ 2001 i) 'type 'zergling
                                  'x (+ 103.5 (* 0.4 i)) 'y 100.0
                                  'hp 35 'max-hp 35)))))
    (define fp-f1 (hash-ref res-f1 'fairplay-step-result #f))
    (check-true (fairplay-step-result? fp-f1))
    (define fb-f1 (fairplay-step-result-feedback fp-f1))
    (check-true (attention-feedback-fixation-ready? fb-f1))
    (check-true (< (abs (- (attention-feedback-cam-x fb-f1) 100.4)) 3.0))
    (define wire-f1 (fairplay-step-result->sc2-raw-actions fp-f1))
    (check-true (ormap sc2-raw-camera-move? wire-f1))
    (check-false (ormap sc2-raw-camera-move? wire-m1))
    (check-true (ormap (lambda (c)
                         (and (sc2-raw-unit-command? c)
                              (>= (length (sc2-raw-unit-command-unit-tags c)) 4)))
                       wire-f1))
    ;; Verify 0 BotActionRejects on projected S-expressions
    (for ([a (in-list (hash-ref res-f1 'actions '()))])
      (check-false (BotActionReject? (parse-bot-action-sexp a))))

    ;; 4. Synthetic frame-0 warmup -> midgame (frame 12000) snapshot jump re-centers camera,
    ;;    leaves remote Hatcheries unbound and produces 0 BotActionRejects.
    (define rt-snap (make-live-bot-runtime #:race 'Zerg))
    (void (step-live-bot-runtime! rt-snap (hash 'frame 0 'race 'Zerg 'base-x 32.0 'base-y 32.0)))
    (define res-snap
      (step-live-bot-runtime!
       rt-snap
       (hash 'frame 12000
             'race 'Zerg
             'enemy-race 'Terran
             'minerals 800
             'gas 400
             'supply-used 110
             'supply-cap 160
             'larva-count 10
             'base-x 32.0
             'base-y 32.0
             'enemy-x 160.0
             'enemy-y 160.0
             'ally-buildings (for/list ([i (in-range 5)])
                               (hash 'id (+ 3001 i) 'type 'hatchery
                                     'x (+ 32.0 (* 22.0 i)) 'y 32.0
                                     'hp 1500 'max-hp 1500 'build-progress 1.0))
             'ally-units (append
                          (for/list ([i (in-range 8)])
                            (hash 'id (+ 3101 i) 'type 'roach
                                  'x (+ 95.0 (* 0.5 i)) 'y 96.0
                                  'hp 145 'max-hp 145))
                          (for/list ([i (in-range 5)])
                            (hash 'id (+ 3201 i) 'type 'larva
                                  'x (+ 33.0 (* 22.0 i)) 'y 33.0
                                  'hp 25 'max-hp 25)))
             'enemy-units (list (hash 'id 4001 'type 'marine 'x 100.0 'y 96.0 'hp 45 'max-hp 45)))))
    (define fb-snap (fairplay-step-result-feedback (hash-ref res-snap 'fairplay-step-result)))
    (check-true (attention-feedback-fixation-ready? fb-snap))
    (check-true (< (abs (- (attention-feedback-cam-x fb-snap) 96.75)) 4.0))
    ;; The opening camera is on the Roaches, away from all five Hatcheries.
    (check-equal? (hash-ref (attention-feedback-bound-control-group-tags fb-snap) 4 '()) '())
    (for ([a (in-list (hash-ref res-snap 'actions '()))])
      (check-false (BotActionReject? (parse-bot-action-sexp a))))

    ;; 5. Terran OC MULE positional call + geometric factory-techlab fallback (add-on-tag = 0)
    (define rt-tmid (make-live-bot-runtime #:race 'Terran))
    (define res-tmid
      (step-live-bot-runtime!
       rt-tmid
       (hash 'frame 9000
             'race 'Terran
             'enemy-race 'Zerg
             'minerals 1600
             'gas 700
             'supply-used 90
             'supply-cap 140
             'mineral-harvesters 48
             'vespene-harvesters 12
             'researched-upgrades '(stimpack combat-shield drilling-claws)
             'base-x 32.0
             'base-y 32.0
             'ally-buildings (list (hash 'id 5001 'type 'orbital-command 'x 32.0 'y 32.0
                                         'hp 1500 'max-hp 1500 'energy 120.0 'build-progress 1.0 'order-count 1)
                                   (hash 'id 5011 'type 'orbital-command 'x 52.0 'y 32.0
                                         'hp 1500 'max-hp 1500 'energy 20.0 'build-progress 1.0 'order-count 1)
                                   (hash 'id 5012 'type 'orbital-command 'x 72.0 'y 32.0
                                         'hp 1500 'max-hp 1500 'energy 20.0 'build-progress 1.0 'order-count 1)
                                   (hash 'id 5002 'type 'barracks 'x 38.0 'y 32.0
                                         'hp 1000 'max-hp 1000 'build-progress 1.0 'order-count 1)
                                   (hash 'id 5003 'type 'factory 'x 38.0 'y 36.0
                                         'hp 1250 'max-hp 1250 'build-progress 1.0 'add-on-tag 0)
                                   (hash 'id 5004 'type 'factory-techlab 'x 40.5 'y 35.5
                                         'hp 400 'max-hp 400 'build-progress 1.0))
             'ally-units (for/list ([i (in-range 16)])
                           (hash 'id (+ 5101 i) 'type 'scv 'x 30.0 'y 32.0 'hp 45 'max-hp 45))
             'enemy-units (for/list ([i (in-range 10)])
                            (hash 'id (+ 6001 i) 'type 'roach 'x 120.0 'y 120.0 'hp 145 'max-hp 145))
             'mineral-patches (list (hash 'id 5901 'type 'mineral-field 'x 26.0 'y 32.0 'mineral-contents 1500)))))
    (define wire-tmid (fairplay-step-result->sc2-raw-actions (hash-ref res-tmid 'fairplay-step-result)))
    ;; MULE (171) + Siege Tank (591) on geometric factory-techlab, and 0 orders on busy Barracks 5002!
    (check-true (ormap (lambda (c) (and (sc2-raw-unit-command? c) (= (sc2-raw-unit-command-ability-id c) 171))) wire-tmid))
    (check-true (ormap (lambda (c) (and (sc2-raw-unit-command? c) (= (sc2-raw-unit-command-ability-id c) 591))) wire-tmid))
    (check-false (ormap (lambda (c) (and (sc2-raw-unit-command? c) (memv 5002 (sc2-raw-unit-command-unit-tags c)))) wire-tmid))
    (for ([a (in-list (hash-ref res-tmid 'actions '()))])
      (check-false (BotActionReject? (parse-bot-action-sexp a))))

    ;; 6. Pass 4 regressions: 'addon with target-xy emits 'point ('base-build viewport-screen)
    ;;    while coordinate-less 'addon keeps 'none fallback; smooth-pan holds obs+1 pre-pan
    ;;    viewport locality; live Zerg 0-Larva observation never sends LARVATRAIN_* to Hatchery!
    (define addon-ord
      (macro-order 'addon 'barracks-techlab 1 'barracks 'main #f '(48.5 . 43.5) 'T1-core 'addon-tl))
    (define addon-its (macro-order->intent-cmds addon-ord '(5002) #:target-xy '(48.5 . 43.5)))
    (check-equal? (length addon-its) 1)
    (check-equal? (intent-cmd-squad-or-group-id (car addon-its)) 'base-build)
    (check-equal? (intent-cmd-target-kind (car addon-its)) 'point)
    (check-equal? (intent-cmd-target-x (car addon-its)) 48.5)
    (check-equal? (intent-cmd-target-y (car addon-its)) 43.5)
    (check-equal? (classify-ability-locality 421 'point) 'viewport-screen)
    (define addon-its-notgt (macro-order->intent-cmds addon-ord '(5002)))
    (check-equal? (intent-cmd-target-kind (car addon-its-notgt)) 'none)

    (define ctrl-pan (make-human-attention-controller #:initial-cam-x 30.0 #:initial-cam-y 44.0))
    (define pan-edge-it
      (make-intent-cmd #:source 'tactical-viewport
                       #:priority 1
                       #:squad-or-group-id 'main-army
                       #:unit-tags '(701 702 703 704)
                       #:ability-id 23
                       #:target-kind 'unit
                       #:target-x 47.0 ; outside cam-x0=30.0 (+-12 -> <=42), inside panned cam-x=39.0 (+-12 -> <=51)
                       #:target-y 44.0
                       #:target-unit-tag 9901))
    (define r-pan1
      (step-human-attention-controller!
       ctrl-pan #f 40
       (list pan-edge-it)
       (list (make-camera-bid #:region-id 'main-army #:focus-x 39.0 #:focus-y 44.0 #:salience 0.90))))
    (check-true (fairplay-camera-move? (fairplay-step-result-wire-camera-action r-pan1)))
    ;; At frame 40 (obs+1 before ECameraUpdate at obs+2), (47, 44) is still off-screen from (30, 44)!
    (check-null (fairplay-step-result-wire-unit-commands r-pan1))
    ;; At frame 44 (+4 loops later), cam-x0 IS 39.0 and no new wire-cam fires -> (47, 44) executes!
    (define r-pan2
      (step-human-attention-controller! ctrl-pan #f 44 (list pan-edge-it)))
    (check-equal? (length (fairplay-step-result-wire-unit-commands r-pan2)) 1)

    (define rt-z0l (make-live-bot-runtime #:race 'Zerg))
    (define res-z0l
      (step-live-bot-runtime!
       rt-z0l
       (hash 'frame 200
             'race 'Zerg
             'enemy-race 'Terran
             'minerals 200
             'gas 0
             'supply-used 13
             'supply-cap 14
             'mineral-harvesters 12
             'vespene-harvesters 0
             'base-x 32.0
             'base-y 32.0
             'ally-buildings (list (hash 'id 7001 'type 'hatchery 'x 32.0 'y 32.0
                                         'hp 1500 'max-hp 1500 'build-progress 1.0))
             'ally-units (append
                          (for/list ([i (in-range 12)])
                            (hash 'id (+ 7101 i) 'type 'drone 'x 30.0 'y 32.0 'hp 40 'max-hp 40
                                  'order-ability-id 1183 'order-target-id 7901))
                          (list (hash 'id 7201 'type 'egg 'x 33.0 'y 32.0 'hp 200 'max-hp 200
                                      'order-ability-id 1344))) ; Overlord egg already morphing!
             'mineral-patches (list (hash 'id 7901 'type 'mineral-field 'x 26.0 'y 32.0 'mineral-contents 1500)))))
    (define wire-z0l (fairplay-step-result->sc2-raw-actions (hash-ref res-z0l 'fairplay-step-result)))
    ;; Zero Larva in live obs -> MUST NOT send LARVATRAIN_* (1342..1356) to Hatchery tag 7001!
    (check-false (ormap (lambda (c)
                          (and (sc2-raw-unit-command? c)
                               (memv 7001 (sc2-raw-unit-command-unit-tags c))
                               (memv (sc2-raw-unit-command-ability-id c)
                                     '(1342 1343 1344 1345 1346 1348 1351 1352 1353 1354 1356))))
                        wire-z0l)))

  (test-case "Wave 2.4 (a): Overdue off-screen base-expand & worker-saturation win 18f home glance <= 4.5s under continuous main-army crisis"
    (check-equal? BASE-TOUR-INTERVAL-LOOPS 96)
    (define ctrl (make-human-attention-controller #:profile (make-pro-fairplay-profile 'Protoss)
                                                  #:initial-cam-x 32.0
                                                  #:initial-cam-y 32.0))
    (define fp-mid
      (build-frame-perception
       4
       (append
        (for/list ([i (in-range 10)])
          (hash 'id (+ 8101 i) 'type 'stalker 'x 120.0 'y 120.0 'hp 80 'max-hp 80 'shield 80 'max-shield 80))
        (list (hash 'id 8201 'type 'probe 'x 58.0 'y 48.0 'hp 20 'max-hp 20 'shield 20 'max-shield 20)
              (hash 'id 8202 'type 'probe 'x 30.0 'y 32.0 'hp 20 'max-hp 20 'shield 20 'max-shield 20)
              (hash 'id 8203 'type 'probe 'x 31.0 'y 32.0 'hp 20 'max-hp 20 'shield 20 'max-shield 20)))
       (list (hash 'id 8001 'type 'nexus 'x 32.0 'y 32.0 'hp 1000 'max-hp 1000 'build-progress 1.0)
             (hash 'id 8002 'type 'nexus 'x 60.0 'y 48.0 'hp 1000 'max-hp 1000 'build-progress 1.0))
       (list (hash 'id 9101 'type 'roach 'x 123.0 'y 120.0 'hp 145 'max-hp 145))
       '()
       #:race 'Protoss))

    ;; Continuous distant main-army crisis at (120, 120) across 1,600 frames (~71s)
    (define expand-placed-frame #f)
    (define sat-transferred-frame #f)
    (define glance-jump-frame #f)
    (define army-return-frame #f)
    (define recorded '())

    (for ([frame (in-range 4 1604 4)])
      (define army-crisis-bid
        (list (make-camera-bid #:region-id 'main-army
                               #:focus-x 120.0
                               #:focus-y 120.0
                               #:salience (if (< frame 140) 0.95 0.85)
                               #:urgent-crisis? (< frame 140)
                               #:min-dwell-loops 24)))
      ;; Off-screen 3rd-base Nexus expand at (60, 48) starting at frame 8 until placed
      (define exp-intents
        (if (and (>= frame 8) (not expand-placed-frame))
            (list (make-intent-cmd #:source 'macro-build
                                   #:priority 1
                                   #:squad-or-group-id 'base-expand
                                   #:unit-tags '(8201)
                                   #:ability-id 880
                                   #:target-kind 'point
                                   #:target-x 60.0
                                   #:target-y 48.0))
            '()))
      ;; Off-screen worker saturation transfer (3666) at (32, 32) starting at frame 8 until executed
      (define sat-dir (sat-directive 'harvest-gather '(8202 8203) 9901 #f 'mineral-balance))
      (define sat-intents
        (if (and (>= frame 8) (not sat-transferred-frame))
            (list (sat-cmd->intent-cmd sat-dir 32.0 32.0 #:base-id 'base-1))
            '()))
      ;; Ongoing distant army combat commands (varied target to stay active)
      (define army-it
        (make-intent-cmd #:source 'tactical-squad
                         #:priority 2
                         #:squad-or-group-id 'main-army
                         #:unit-tags '(8101 8102 8103 8104 8105 8106 8107 8108)
                         #:ability-id 23
                         #:target-kind 'point
                         #:target-x (+ 120.0 (* 2.5 (modulo (quotient frame 24) 3)))
                         #:target-y 120.0))

      (define res
        (step-human-attention-controller!
         ctrl fp-mid frame
         (append exp-intents sat-intents (list army-it))
         army-crisis-bid))
      (set! recorded (cons (cons frame res) recorded))

      (define wcam (fairplay-step-result-wire-camera-action res))
      (define fb (fairplay-step-result-feedback res))
      (define wcmds (fairplay-step-result-wire-unit-commands res))

      ;; On ANY >= 12t jump, 4-frame post-jump visual fixation MUST lock immediately
      (when (fairplay-camera-move? wcam)
        (when (and (not glance-jump-frame)
                   (> frame 4)
                   (< (fairplay-dist2d (fairplay-camera-move-cam-x wcam)
                                       (fairplay-camera-move-cam-y wcam)
                                       60.0 48.0)
                      2.0))
          (set! glance-jump-frame frame)
          ;; Verify brief 16-loop macro glance dwell!
          (check-equal? (attention-feedback-dwell-remaining-loops fb) OVERDUE-MACRO-GLANCE-DWELL-LOOPS)
          (check-false (attention-feedback-fixation-ready? fb)))
        (when (and glance-jump-frame
                   (not army-return-frame)
                   (> frame glance-jump-frame)
                   (< (fairplay-dist2d (fairplay-camera-move-cam-x wcam)
                                       (fairplay-camera-move-cam-y wcam)
                                       120.0 120.0)
                      2.0))
          (set! army-return-frame frame)))

      (for ([c (in-list wcmds)])
        (when (= (fairplay-unit-cmd-ability-id c) 880)
          (set! expand-placed-frame frame))
        (when (= (fairplay-unit-cmd-ability-id c) 3666)
          (set! sat-transferred-frame frame))))

    ;; 1. base-expand won a home glance and executed within <= 4.5s (<= 100 loops from frame 8)
    (check-true (integer? glance-jump-frame))
    (check-true (integer? expand-placed-frame))
    (check-true (<= (- expand-placed-frame 8) 100)
                (format "Expected base-expand within <= 100 loops (4.5s), got ~a" (- expand-placed-frame 8)))
    ;; 4-loop fixation lock honored between jump and placement
    (check-true (>= (- expand-placed-frame glance-jump-frame) 4))
    ;; Camera returned cleanly to main-army right after >= 16f glance dwell!
    (check-true (integer? army-return-frame))
    (check-true (<= OVERDUE-MACRO-GLANCE-DWELL-LOOPS (- army-return-frame glance-jump-frame) 24))
    ;; 2. Next home glance serviced worker-saturation (3666) at base-1 cleanly!
    (check-true (integer? sat-transferred-frame))
    (check-true (<= (- sat-transferred-frame army-return-frame) 104))
    ;; 3. Rolling 60s SPM strictly <= 62.0 and full FP-7 / FP-8a trace audit PASS!
    (define tel (attention-controller-telemetry ctrl))
    (check-true (<= (fairplay-telemetry-rolling-60s-spm-peak tel) 62.0))
    (define trace-evs
      (controller-step-results->trace-events (reverse recorded) #:initial-cam-xy '(32.0 . 32.0)))
    (define audit
      (audit-event-trace-fairplay trace-evs 1600
                                  #:initial-cam-xy '(32.0 . 32.0)
                                  #:combat-army-count 10
                                  #:strict-bot? #t))
    (check-true (hash-ref (hash-ref audit 'gates) 'FP7_HUMAN_SPM_AND_FIXATION_DWELL))
    (check-true (hash-ref (hash-ref audit 'gates) 'FP8_VIEWPORT_LOCALITY_AND_BATCHING))

    ;; 4. Active on-screen home-defense crisis is NEVER interrupted by routine worker-saturation/tour!
    (define ctrl-hd (make-human-attention-controller #:initial-cam-x 32.0 #:initial-cam-y 32.0))
    (for ([frame (in-range 4 220 4)])
      (define hd-res
        (step-human-attention-controller!
         ctrl-hd #f frame
         (list (make-intent-cmd #:source 'macro-sat
                                #:priority 2
                                #:squad-or-group-id 'base-3
                                #:unit-tags '(8202 8203)
                                #:ability-id 3666
                                #:target-kind 'unit
                                #:target-x 84.0
                                #:target-y 48.0
                                #:target-unit-tag 9901))
         (list (make-camera-bid #:region-id 'home-defense
                                #:focus-x 32.0
                                #:focus-y 32.0
                                #:salience 0.96
                                #:urgent-crisis? #t
                                #:min-dwell-loops 24))))
      (check-equal? (attention-feedback-cam-x (fairplay-step-result-feedback hd-res)) 32.0)))

  (test-case "Wave 2.4 (b): FP-4 19.0t enemy-TH gather suppression (3666/298) across target, resource & worker with 14.0t own-ready-TH safe zone"
    ;; 1. All 7 enemy TownHall types block 3666 and 298 at 18.6t (<= 19.0t) when no own ready TH is within 14.0t
    (for ([eth-sym '(hatchery lair hive nexus command-center orbital-command planetary-fortress)]
          [ab-id '(3666 298 3666 298 3666 298 3666)])
      (define fp-eth
        (build-frame-perception
         300
         (list (hash 'id 701 'type 'scv 'x 90.0 'y 140.0))
         (list (hash 'id 10 'type 'command-center 'x 32.0 'y 32.0 'build-progress 1.0)
               ;; Own IN-PROGRESS CC at (120, 140) is NOT ready -> must NOT exempt enemy TH!
               (hash 'id 11 'type 'command-center 'x 120.0 'y 140.0 'build-progress 0.5))
         '()
         (list (hash 'id 9500 'type eth-sym 'x 140.0 'y 140.0))
         #:race 'Terran))
      (define ctrl-e (make-human-attention-controller #:initial-cam-x 122.0 #:initial-cam-y 140.0))
      ;; Target at (121.4, 140.0) -> distance 18.6t <= 19.0t from enemy TH at (140, 140)
      (define r-tgt
        (step-human-attention-controller!
         ctrl-e fp-eth 300
         (list (make-intent-cmd #:source 'macro-sat
                                #:squad-or-group-id 'base-2
                                #:unit-tags '(701)
                                #:ability-id ab-id
                                #:target-kind 'unit
                                #:target-x 121.4
                                #:target-y 140.0
                                #:target-unit-tag 8999))))
      (check-null (fairplay-step-result-wire-unit-commands r-tgt)
                  (format "Expected ~a at 18.6t from ~a to be suppressed" ab-id eth-sym)))

    ;; 2. Target (tx, ty) is safe at (32, 32), BUT target resource unit (8800) is 18.5t from enemy Hatchery
    (define fp-res-unit
      (build-frame-perception
       320
       (list (hash 'id 702 'type 'scv 'x 32.0 'y 32.0))
       (list (hash 'id 10 'type 'command-center 'x 32.0 'y 32.0 'build-progress 1.0)
             (hash 'id 8800 'type 'refinery 'x 121.5 'y 140.0 'build-progress 1.0))
       '()
       (list (hash 'id 9501 'type 'hatchery 'x 140.0 'y 140.0))
       #:race 'Terran))
    (define ctrl-ru (make-human-attention-controller #:initial-cam-x 32.0 #:initial-cam-y 32.0))
    (define r-ru
      (step-human-attention-controller!
       ctrl-ru fp-res-unit 320
       (list (make-intent-cmd #:source 'macro-sat
                              #:squad-or-group-id 'base-1
                              #:unit-tags '(702)
                              #:ability-id 3666
                              #:target-kind 'unit
                              #:target-x 32.0
                              #:target-y 32.0
                              #:target-unit-tag 8800))))
    (check-null (fairplay-step-result-wire-unit-commands r-ru))

    ;; 3. Target (tx, ty) is safe at home (30, 32), BUT acting worker (703) is 18.5t from enemy Hatchery (not <= 14t of own TH)
    (define fp-actor
      (build-frame-perception
       340
       (list (hash 'id 703 'type 'scv 'x 121.5 'y 140.0))
       (list (hash 'id 10 'type 'command-center 'x 32.0 'y 32.0 'build-progress 1.0))
       '()
       (list (hash 'id 9502 'type 'hatchery 'x 140.0 'y 140.0))
       #:race 'Terran))
    (define ctrl-ac (make-human-attention-controller #:initial-cam-x 32.0 #:initial-cam-y 32.0))
    (define r-ac
      (step-human-attention-controller!
       ctrl-ac fp-actor 340
       (list (make-intent-cmd #:source 'worker-retreat
                              #:squad-or-group-id 'base-1
                              #:unit-tags '(703)
                              #:ability-id 3666
                              #:target-kind 'unit
                              #:target-x 30.0
                              #:target-y 32.0
                              #:target-unit-tag 8001))))
    (check-null (fairplay-step-result-wire-unit-commands r-ac))

    ;; 4. Enemy proxy Hatchery at (47.0, 32.0) (17.0t from patch at (30, 32)), while own READY CC is at (32, 32) (<= 14.0t): ALLOWED!
    (define fp-own-safe
      (build-frame-perception
       360
       (list (hash 'id 704 'type 'scv 'x 31.0 'y 32.0))
       (list (hash 'id 10 'type 'command-center 'x 32.0 'y 32.0 'build-progress 1.0))
       '()
       (list (hash 'id 9503 'type 'hatchery 'x 47.0 'y 32.0))
       #:race 'Terran))
    (define ctrl-safe (make-human-attention-controller #:initial-cam-x 32.0 #:initial-cam-y 32.0))
    (define r-safe
      (step-human-attention-controller!
       ctrl-safe fp-own-safe 360
       (list (make-intent-cmd #:source 'macro-sat
                              #:squad-or-group-id 'base-1
                              #:unit-tags '(704)
                              #:ability-id 3666
                              #:target-kind 'unit
                              #:target-x 30.0
                              #:target-y 32.0
                              #:target-unit-tag 8001))))
    (check-equal? (length (fairplay-step-result-wire-unit-commands r-safe)) 1))

  (test-case "Wave 2.4 (c): FP-8b <= 8.0t straggler coalescing, <= 12% standalone straggler rate-limit, and caster/scout/<4-army exemptions"
    ;; 1. Small < 4-unit early-game army (3 Marines): 1-unit combat commands pass 100% unimpeded
    (define fp-small
      (build-frame-perception
       200
       (list (hash 'id 901 'type 'marine 'x 40.0 'y 40.0)
             (hash 'id 902 'type 'marine 'x 41.0 'y 40.0)
             (hash 'id 903 'type 'marine 'x 42.0 'y 40.0))
       '() '() '() #:race 'Terran))
    (define ctrl-sm (make-human-attention-controller #:initial-cam-x 40.0 #:initial-cam-y 40.0))
    (define r-sm
      (step-human-attention-controller!
       ctrl-sm fp-small 200
       (list (make-intent-cmd #:source 'tactical-viewport
                              #:squad-or-group-id 'main-army
                              #:unit-tags '(901)
                              #:ability-id 23
                              #:target-kind 'point
                              #:target-x 44.0
                              #:target-y 40.0))))
    (check-equal? (length (fairplay-step-result-wire-unit-commands r-sm)) 1)

    ;; 2. >= 4 live combat units: caster spells & scouts (1st Reaper, 1st Adept, Oracle, Observer, Overseer) pass unimpeded!
    (define fp-scouts
      (build-frame-perception
       400
       (list (hash 'id 1101 'type 'stalker 'x 50.0 'y 50.0)
             (hash 'id 1102 'type 'stalker 'x 51.0 'y 50.0)
             (hash 'id 1103 'type 'stalker 'x 52.0 'y 50.0)
             (hash 'id 1104 'type 'stalker 'x 53.0 'y 50.0)
             (hash 'id 1201 'type 'adept 'x 54.0 'y 50.0)
             (hash 'id 1202 'type 'oracle 'x 55.0 'y 50.0)
             (hash 'id 1203 'type 'observer 'x 56.0 'y 50.0)
             (hash 'id 1204 'type 'high-templar 'x 52.0 'y 51.0))
       '() '() '() #:race 'Protoss))
    (define ctrl-sc (make-human-attention-controller #:profile (make-pro-fairplay-profile 'Protoss)
                                                     #:initial-cam-x 52.0
                                                     #:initial-cam-y 50.0))
    (define r-sc
      (step-human-attention-controller!
       ctrl-sc fp-scouts 400
       (list ;; 1st Adept scout Move
             (make-intent-cmd #:source 'tactical-viewport #:squad-or-group-id 'harass-prong-a
                              #:unit-tags '(1201) #:ability-id 16 #:target-kind 'point #:target-x 58.0 #:target-y 50.0)
             ;; Oracle scout Move
             (make-intent-cmd #:source 'tactical-viewport #:squad-or-group-id 'harass-prong-b
                              #:unit-tags '(1202) #:ability-id 16 #:target-kind 'point #:target-x 59.0 #:target-y 52.0)
             ;; Observer detector Move
             (make-intent-cmd #:source 'tactical-viewport #:squad-or-group-id 'detectors-support
                              #:unit-tags '(1203) #:ability-id 16 #:target-kind 'point #:target-x 57.0 #:target-y 53.0)
             ;; Single-caster Psi Storm (1036)
             (make-intent-cmd #:source 'tactical-viewport #:squad-or-group-id 'main-army
                              #:unit-tags '(1204) #:ability-id 1036 #:target-kind 'point #:target-x 56.0 #:target-y 50.0)
             ;; Single-unit Stalker Blink (3687)
             (make-intent-cmd #:source 'tactical-viewport #:squad-or-group-id 'main-army
                              #:unit-tags '(1101) #:ability-id 3687 #:target-kind 'point #:target-x 48.0 #:target-y 50.0))))
    (check-equal? (length (fairplay-step-result-wire-unit-commands r-sc)) 5)

    ;; 3. Same-step <= 8.0t straggler coalescing + heavy lone-straggler spam rate-limited <= 12.0%!
    (define squad8 '(2101 2102 2103 2104 2105 2106 2107 2108))
    (define near-strag 2109)
    (define far-strags '(2110 2111 2112))
    (define fp-spam
      (build-frame-perception
       4
       (for/list ([t (in-list (append squad8 (list near-strag) far-strags))])
         (hash 'id t 'type 'marine 'x 96.0 'y 88.0 'hp 45 'max-hp 45))
       '() '() '() #:race 'Terran))
    (define ctrl-sp (make-human-attention-controller #:initial-cam-x 96.0 #:initial-cam-y 88.0))
    (attention-controller-bind-control-group! ctrl-sp 1 squad8)
    (attention-controller-bind-control-group! ctrl-sp 2 far-strags)

    ;; Verify on first combat step that `near-strag` (targeting 5.0t <= 8.0t from squad8) coalesces into 9-unit batch!
    (define r-coal
      (step-human-attention-controller!
       ctrl-sp fp-spam 4
       (list (make-intent-cmd #:source 'tactical-viewport
                              #:squad-or-group-id 'main-army
                              #:unit-tags squad8
                              #:ability-id 23
                              #:target-kind 'point
                              #:target-x 96.0
                              #:target-y 88.0)
             (make-intent-cmd #:source 'tactical-viewport
                              #:squad-or-group-id 'reinforce-staging
                              #:unit-tags (list near-strag)
                              #:ability-id 16
                              #:target-kind 'point
                              #:target-x 100.0
                              #:target-y 91.0))))
    (define coal-cmds (fairplay-step-result-wire-unit-commands r-coal))
    (check-equal? (length coal-cmds) 1)
    (check-equal? (length (fairplay-unit-cmd-unit-tags (car coal-cmds))) 9)
    (check-true (and (memv near-strag (fairplay-unit-cmd-unit-tags (car coal-cmds))) #t))

    ;; Now flood 2,400 frames of continuous lone-straggler spam (> 8.0t away) alongside periodic squad batches!
    (define spam-recorded (list (cons 4 r-coal)))
    (for ([frame (in-range 8 2404 4)])
      (define squad-intents
        (if (zero? (modulo frame 28))
            (list (make-intent-cmd #:source 'tactical-viewport
                                   #:priority 2
                                   #:squad-or-group-id 'main-army
                                   #:unit-tags squad8
                                   #:ability-id (if (even? (quotient frame 28)) 23 16)
                                   #:target-kind 'point
                                   #:target-x (+ 92.0 (* 3.0 (modulo (quotient frame 28) 5)))
                                   #:target-y (+ 84.0 (* 2.5 (modulo (quotient frame 56) 4)))))
            '()))
      ;; Every single step, 3 lone stragglers spam distinct > 8.0t off-squad Move/Patrol/Attack commands!
      (define straggler-flood
        (list (make-intent-cmd #:source 'tactical-squad
                               #:priority 2
                               #:squad-or-group-id 'strag-a
                               #:unit-tags '(2110)
                               #:ability-id 23
                               #:target-kind 'point
                               #:target-x (+ 24.0 (* 3.0 (modulo frame 7)))
                               #:target-y 24.0)
              (make-intent-cmd #:source 'tactical-squad
                               #:priority 2
                               #:squad-or-group-id 'strag-b
                               #:unit-tags '(2111)
                               #:ability-id 16
                               #:target-kind 'point
                               #:target-x 24.0
                               #:target-y (+ 140.0 (* 3.0 (modulo frame 5))))
              (make-intent-cmd #:source 'tactical-squad
                               #:priority 2
                               #:squad-or-group-id 'strag-c
                               #:unit-tags '(2112)
                               #:ability-id 17
                               #:target-kind 'point
                               #:target-x 150.0
                               #:target-y (+ 24.0 (* 3.0 (modulo frame 9))))))
      (define rf
        (step-human-attention-controller!
         ctrl-sp fp-spam frame
         (append squad-intents straggler-flood)))
      (set! spam-recorded (cons (cons frame rf) spam-recorded)))

    (define spam-trace
      (controller-step-results->trace-events (reverse spam-recorded) #:initial-cam-xy '(96.0 . 88.0)))
    (define spam-audit
      (audit-event-trace-fairplay spam-trace 2400
                                  #:initial-cam-xy '(96.0 . 88.0)
                                  #:combat-army-count 12
                                  #:strict-bot? #t))
    (define spam-metrics (hash-ref spam-audit 'metrics))
    (check-true (<= (hash-ref spam-metrics 'single_unit_combat_pct) 12.0)
                (format "Expected single_unit_combat_pct <= 12.0%, got ~a%"
                        (hash-ref spam-metrics 'single_unit_combat_pct)))
    (check-true (>= (hash-ref spam-metrics 'avg_combat_batch_tags) 4.0))
    (check-true (hash-ref spam-audit 'pass)
                (format "Expected full FP-2..FP-8 audit PASS under straggler spam: ~s" spam-audit)))

  (test-case "Wave 2.4 Pass 2 (1): FP-6 epm-dedup=20, move-alias canonicalization & pinned-border Overlord Move suppression"
    (define prof (make-pro-fairplay-profile 'Zerg))
    (check-equal? (fairplay-profile-epm-dedup-loops prof) 20)

    (define ctrl (make-human-attention-controller #:profile prof
                                                  #:initial-cam-x 140.0
                                                  #:initial-cam-y 172.0))
    ;; Overlord 3001 pinned at map edge (140.0, 172.0), receiving oscillating Move (16) / Scan-Move (19)
    ;; commands across (140.9, 172.0) and (141.9, 172.6) (`round(tx/2)` = 70 vs 71 bucket boundary!)
    (define fp-ov
      (build-frame-perception
       4
       (list (hash 'id 3001 'type 'overlord 'x 140.0 'y 172.0 'hp 200 'max-hp 200))
       '() '() '() #:race 'Zerg))
    (define ov-recorded '())
    (define emitted-ov-moves 0)
    (for ([frame (in-range 4 704 4)])
      (define odd-step? (odd? (quotient frame 4)))
      (define tx (if odd-step? 141.9 140.9))
      (define ty (if odd-step? 172.6 172.0))
      (define ab (if (= (modulo frame 12) 0) 19 16))
      (define rf
        (step-human-attention-controller!
         ctrl fp-ov frame
         (list (make-intent-cmd #:source 'tactical-viewport
                                #:priority 2
                                #:squad-or-group-id 'detectors-support
                                #:unit-tags '(3001)
                                #:ability-id ab
                                #:target-kind 'point
                                #:target-x tx
                                #:target-y ty))))
      (set! emitted-ov-moves (+ emitted-ov-moves (length (fairplay-step-result-wire-unit-commands rf))))
      (set! ov-recorded (cons (cons frame rf) ov-recorded)))

    ;; Pinned flyer 64-loop backoff + 3.5t Euclidean dedup cuts 175 attempts down to <= 12 spaced moves (> 64f apart)!
    (check-true (<= emitted-ov-moves 12)
                (format "Expected <= 12 spaced moves on pinned Overlord, got ~a" emitted-ov-moves))
    ;; Even if SC2_x64 clamps wire coordinates to (140.0, 172.0), spacing > 64f (> 16f) yields 0.0% dup_spam_pct!
    (define clamped-evs
      (for/list ([ev (in-list (controller-step-results->trace-events (reverse ov-recorded)
                                                                     #:initial-cam-xy '(140.0 . 172.0)))])
        (if (eq? (fairplay-trace-ev-kind ev) 'cmd)
            (let ([d (fairplay-trace-ev-data ev)])
              (fairplay-trace-ev (fairplay-trace-ev-gl ev)
                                 (fairplay-trace-ev-uid ev)
                                 'cmd
                                 (list (list-ref d 0) (list-ref d 1) 140.0 172.0
                                       (list-ref d 4) (list-ref d 5) 16)))
            ev)))
    (define ov-audit
      (audit-event-trace-fairplay clamped-evs 700
                                  #:initial-cam-xy '(140.0 . 172.0)
                                  #:strict-bot? #t))
    (check-equal? (hash-ref (hash-ref ov-audit 'metrics) 'dup_spam_pct) 0.0)
    (check-true (hash-ref (hash-ref ov-audit 'gates) 'FP6_HUMAN_EPM_AND_SPAM_RATIO)))

  (test-case "Perimeter checks cannot indefinitely postpone mining while the camera follows a battle"
    (define ctrl (make-human-attention-controller #:profile (make-pro-fairplay-profile 'Protoss)
                                                  #:initial-cam-x 128.0 #:initial-cam-y 120.0))
    (define bases '((72.0 . 171.0) (93.0 . 143.0) (98.0 . 173.0)))
    (define (unit id type pt)
      (hasheq 'id id 'type type 'x (car pt) 'y (cdr pt) 'hp 100 'max-hp 100 'build-progress 1.0))
    (define fp
      (build-frame-perception
       11000
       (for/list ([i (in-range 48)]) (unit (+ 500 i) 'probe (list-ref bases (quotient i 16))))
       (for/list ([pt (in-list bases)] [id (in-naturals 10)]) (unit id 'nexus pt))
       '() '() #:race 'Protoss))
    (define army (make-camera-bid #:region-id 'main-army #:focus-x 128.0 #:focus-y 120.0
                                  #:salience 0.95 #:urgent-crisis? #t #:min-dwell-loops 24))
    (define pending
      (for*/list ([i (in-range 3)] [j (in-range 0 16 3)])
        (define pt (list-ref bases i))
        (define start (+ 500 (* 16 i)))
        (define tags (range (+ start j) (+ start (min 16 (+ j 3)))))
        (define dir (sat-directive 'harvest-gather tags (+ 800 (* 16 i) j) #t 'idle-worker-recovery))
        (sat-cmd->intent-cmd dir (+ (car pt) (/ j 3.0)) (+ (cdr pt) 6.0)
                             #:base-id (list-ref '(base-1 base-2 base-3) i))))
    (define sent (mutable-seteqv))
    (for ([frame (in-range 11000 (+ 11000 FAIRPLAY-LOOPS-PER-MIN) 4)] #:break (null? pending))
      (define res (step-human-attention-controller! ctrl fp frame pending (list army)))
      (for* ([cmd (in-list (fairplay-step-result-wire-unit-commands res))]
             #:when (= (fairplay-unit-cmd-ability-id cmd) 3666)
             [tag (in-list (fairplay-unit-cmd-unit-tags cmd))])
        (set-add! sent tag))
      (set! pending (filter (lambda (it)
                              (not (andmap (lambda (tag) (set-member? sent tag)) (intent-cmd-unit-tags it))))
                            pending)))
    (check-equal? (set-count sent) 48))

  (test-case "Wave 2.4 Pass 2 (2): FP-7 perimeter-watch maintains mean_spm >= 7.0 on long 1-surviving-base siege"
    (define ctrl (make-human-attention-controller #:profile (make-pro-fairplay-profile 'Terran)
                                                  #:initial-cam-x 32.0
                                                  #:initial-cam-y 32.0))
    ;; Player built 2 bases early (`distinct-player-th-cnt = 2`), lost natural at frame 5400,
    ;; and sits under a 1-base siege until frame 16128 (12m total)!
    (define recorded '())
    (for ([frame (in-range 4 16132 4)])
      (define th-list
        (if (< frame 5400)
            (list (hash 'id 10 'type 'command-center 'x 32.0 'y 32.0 'build-progress 1.0)
                  (hash 'id 11 'type 'command-center 'x 60.0 'y 48.0 'build-progress 1.0))
            (list (hash 'id 10 'type 'command-center 'x 32.0 'y 32.0 'build-progress 1.0))))
      (define fp-siege
        (build-frame-perception
         frame
         (for/list ([i (in-range 6)])
           (hash 'id (+ 4101 i) 'type 'marine 'x 35.0 'y 35.0 'hp 45 'max-hp 45))
         th-list
         (list (hash 'id 9901 'type 'siege-tank-sieged 'x 54.0 'y 54.0 'hp 175 'max-hp 175))
         '()
         #:race 'Terran))
      ;; Continuous home-defense siege bid at surviving main base (32, 32)
      (define siege-bids
        (list (make-camera-bid #:region-id 'home-defense
                               #:focus-x 34.0
                               #:focus-y 34.0
                               #:salience 0.92
                               #:urgent-crisis? #t
                               #:min-dwell-loops 24)))
      (define rf (step-human-attention-controller! ctrl fp-siege frame '() siege-bids))
      (set! recorded (cons (cons frame rf) recorded)))

    (define trace-evs
      (controller-step-results->trace-events (reverse recorded) #:initial-cam-xy '(32.0 . 32.0)))
    (define siege-audit
      (audit-event-trace-fairplay trace-evs 16128
                                  #:initial-cam-xy '(32.0 . 32.0)
                                  #:player-th-coords (list (vector 0 16128 32.0 32.0)
                                                           (vector 800 5400 60.0 48.0))
                                  #:combat-army-count 6
                                  #:strict-bot? #t))
    (define sm (hash-ref siege-audit 'metrics))
    (check-true (>= (hash-ref sm 'mean_spm) 7.0)
                (format "Expected mean_spm >= 7.0 on 1-surviving-base siege, got ~a" (hash-ref sm 'mean_spm)))
    (check-true (<= (hash-ref sm 'mean_spm) 42.0))
    (check-true (hash-ref (hash-ref siege-audit 'gates) 'FP7_HUMAN_SPM_AND_FIXATION_DWELL)))

  (test-case "Wave 2.4 Pass 2 (3): FP-8b >= 4-tag 2-box wing floor, <= 12.0t 2..3-tag coalescing & >= 4.5 running mean guard"
    (define all10 '(5101 5102 5103 5104 5105 5106 5107 5108 5109 5110))
    (define fp-10
      (build-frame-perception
       4
       (for/list ([t (in-list all10)])
         (hash 'id t 'type 'roach 'x 80.0 'y 80.0 'hp 145 'max-hp 145))
       '() '() '() #:race 'Zerg))
    (define ctrl (make-human-attention-controller #:profile (make-pro-fairplay-profile 'Zerg)
                                                 #:initial-cam-x 80.0
                                                 #:initial-cam-y 80.0))

    ;; 1. Before any >= 4-tag combat batch is emitted (`emitted-combat-8plus == 0`), a lone 3-tag batch MUST be withheld!
    (define r-pre
      (step-human-attention-controller!
       ctrl fp-10 4
       (list (make-intent-cmd #:source 'tactical-viewport
                              #:squad-or-group-id 'harass-prong-a
                              #:unit-tags '(5108 5109 5110)
                              #:ability-id 23
                              #:target-kind 'point
                              #:target-x 82.0
                              #:target-y 80.0))))
    (check-null (fairplay-step-result-wire-unit-commands r-pre))

    ;; 2. 2-box split on 6 units (4 vs 2 with >= 4.5t span) when army >= 8 collapses to 1 single 6-tag batch (no < 4 wing!)
    (define r-wing
      (step-human-attention-controller!
       ctrl fp-10 8
       (append
        (for/list ([t '(5101 5102 5103 5104)])
          (make-intent-cmd #:source 'tactical-viewport
                           #:squad-or-group-id 'main-army
                           #:unit-tags (list t)
                           #:ability-id 23
                           #:target-kind 'point
                           #:target-x 77.0
                           #:target-y 80.0
                           #:allow-2box-split? #t))
        (for/list ([t '(5105 5106)])
          (make-intent-cmd #:source 'tactical-viewport
                           #:squad-or-group-id 'main-army
                           #:unit-tags (list t)
                           #:ability-id 23
                           #:target-kind 'point
                           #:target-x 84.0
                           #:target-y 80.0
                           #:allow-2box-split? #t)))))
    (check-equal? (length (fairplay-step-result-wire-unit-commands r-wing)) 1)
    (check-equal? (length (fairplay-unit-cmd-unit-tags (car (fairplay-step-result-wire-unit-commands r-wing)))) 6)

    ;; 3. Same-step 2-tag + 3-tag combat batches within <= 12.0t coalesce into a single 5-tag batch!
    (define r-merge23
      (step-human-attention-controller!
       ctrl fp-10 36
       (list (make-intent-cmd #:source 'tactical-viewport
                              #:squad-or-group-id 'harass-prong-a
                              #:unit-tags '(5106 5107)
                              #:ability-id 16
                              #:target-kind 'point
                              #:target-x 76.0
                              #:target-y 76.0)
             (make-intent-cmd #:source 'tactical-viewport
                              #:squad-or-group-id 'harass-prong-b
                              #:unit-tags '(5108 5109 5110)
                              #:ability-id 16
                              #:target-kind 'point
                              #:target-x 85.0
                              #:target-y 82.0)))) ; dist = sqrt(81+36) = 10.82t <= 12.0t!
    (check-equal? (length (fairplay-step-result-wire-unit-commands r-merge23)) 1)
    (check-equal? (length (fairplay-unit-cmd-unit-tags (car (fairplay-step-result-wire-unit-commands r-merge23)))) 5)

    ;; 4. Flood distant (> 12.0t) 2-tag and 3-tag batches every 4 frames alongside occasional 5-tag main-army batches:
    ;;    running mean combat batch size MUST stay >= 4.3 (>= 4.0 FP-8b gate)!
    (define sub4-recorded (list (cons 8 r-wing) (cons 36 r-merge23)))
    (attention-controller-bind-control-group! ctrl 1 '(5101 5102 5103 5104 5105))
    (attention-controller-bind-control-group! ctrl 2 '(5106 5107))
    (attention-controller-bind-control-group! ctrl 0 '(5108 5109 5110))
    (for ([frame (in-range 40 1640 4)])
      (define main5
        (if (zero? (modulo frame 64))
            (list (make-intent-cmd #:source 'tactical-viewport
                                   #:squad-or-group-id 'main-army
                                   #:unit-tags '(5101 5102 5103 5104 5105)
                                   #:ability-id 23
                                   #:target-kind 'point
                                   #:target-x (+ 78.0 (* 4.0 (modulo (quotient frame 64) 3)))
                                   #:target-y 80.0))
            '()))
      (define flood23
        (list (make-intent-cmd #:source 'tactical-squad
                               #:squad-or-group-id 'harass-prong-a
                               #:unit-tags '(5106 5107)
                               #:ability-id 23
                               #:target-kind 'point
                               #:target-x (+ 24.0 (* 4.0 (modulo frame 5)))
                               #:target-y 24.0)
              (make-intent-cmd #:source 'tactical-squad
                               #:squad-or-group-id 'harass-prong-b
                               #:unit-tags '(5108 5109 5110)
                               #:ability-id 16
                               #:target-kind 'point
                               #:target-x 144.0
                               #:target-y (+ 140.0 (* 4.0 (modulo frame 7))))))
      (define rf (step-human-attention-controller! ctrl fp-10 frame (append main5 flood23)))
      (set! sub4-recorded (cons (cons frame rf) sub4-recorded)))

    (define sub4-trace
      (controller-step-results->trace-events (reverse sub4-recorded) #:initial-cam-xy '(80.0 . 80.0)))
    (define sub4-audit
      (audit-event-trace-fairplay sub4-trace 1640
                                  #:initial-cam-xy '(80.0 . 80.0)
                                  #:combat-army-count 10
                                  #:strict-bot? #t))
    (define m23 (hash-ref sub4-audit 'metrics))
    (check-true (>= (hash-ref m23 'avg_combat_batch_tags) 4.3)
                (format "Expected avg_combat_batch_tags >= 4.3 under 2..3-tag flood, got ~a"
                        (hash-ref m23 'avg_combat_batch_tags)))
    (check-true (hash-ref (hash-ref sub4-audit 'gates) 'FP8_VIEWPORT_LOCALITY_AND_BATCHING)))

  (test-case "Wave 2.4 Pass 2 (4): Protoss base-warp glances to Main Pylon after >= 48f home-defense dwell and returns cleanly"
    (define w-ord
      (macro-order 'warp-in-batch 'stalker 3 'warp-gate 'auto #f '(34.0 . 34.0) 'T1-core 'warp-def))
    (define w-its
      (macro-order->intent-cmds w-ord '(6001 6002 6003)
                                #:warp-points '((34.0 . 34.0) (35.5 . 34.0) (34.0 . 35.5))))
    (check-equal? (length w-its) 3)
    (check-true (andmap (lambda (it) (eq? (intent-cmd-squad-or-group-id it) 'base-warp)) w-its))

    ;; Protoss camera is defending Pylon-less 3rd base at (88, 48) (`home-defense`), while WarpGates
    ;; need Main Pylon at (34, 34) (`macro-warp` -> `'base-warp`, wait >= 60f, hd-dwell >= 48f)!
    (define ctrl (make-human-attention-controller #:profile (make-pro-fairplay-profile 'Protoss)
                                                  #:initial-cam-x 88.0
                                                  #:initial-cam-y 48.0))
    (define warped-frame #f)
    (define returned-hd-frame #f)
    (for ([frame (in-range 4 200 4)])
      (define cur-w-its (if warped-frame '() w-its))
      (define hd-bid
        (list (make-camera-bid #:region-id 'home-defense
                               #:focus-x 88.0
                               #:focus-y 48.0
                               #:salience 0.96
                               #:urgent-crisis? #t
                               #:min-dwell-loops 24)))
      (define res (step-human-attention-controller! ctrl #f frame cur-w-its hd-bid))
      (define fb (fairplay-step-result-feedback res))
      ;; During the first < 48 loops of home-defense (frames 4..48), camera MUST remain on (88, 48)!
      (when (< (- frame 4) 48)
        (check-equal? (attention-feedback-cam-x fb) 88.0))
      (when (pair? (fairplay-step-result-wire-unit-commands res))
        (define cids (map fairplay-unit-cmd-ability-id (fairplay-step-result-wire-unit-commands res)))
        (when (memv 1414 cids)
          (set! warped-frame frame)
          (check-equal? (count (lambda (id) (= id 1414)) cids) 3)))
      (when (and warped-frame
                 (not returned-hd-frame)
                 (> frame warped-frame)
                 (< (abs (- (attention-feedback-cam-x fb) 88.0)) 1.0))
        (set! returned-hd-frame frame)))

    ;; Warp-In succeeded shortly after 60f wait (>= 48f hd-dwell + 60f warp wait + 4f fixation = frame 68)!
    (check-true (integer? warped-frame))
    (check-true (<= warped-frame 84)
                (format "Expected Protoss Warp-In during extended home-defense by frame <= 84, got ~a" warped-frame))
    ;; Camera snapped cleanly back to home-defense at (88, 48) after the 18f Pylon glance!
    (check-true (integer? returned-hd-frame))
    (check-true (<= (- returned-hd-frame warped-frame) 24)))

  (test-case "Wave N.1 (1): Encapsulated unbound-macro-sync glances >= 28f to bind newly completed off-screen CC & Factory"
    (check-equal? OVERDUE-UNBOUND-SYNC-WAIT-LOOPS 28)
    (define ctrl (make-human-attention-controller #:profile (make-pro-fairplay-profile 'Terran)
                                                  #:initial-cam-x 32.0
                                                  #:initial-cam-y 32.0))
    ;; Frame 4: bind Main CC (501) on-screen, then jump camera to distant main-army crisis at (120, 120)
    (define fp-init
      (build-frame-perception
       4
       (list (hash 'id 6101 'type 'marine 'x 120.0 'y 120.0 'hp 45 'max-hp 45))
       (list (hash 'id 501 'type 'command-center 'x 32.0 'y 32.0 'build-progress 1.0)
             (hash 'id 502 'type 'command-center 'x 60.0 'y 48.0 'build-progress 0.45)
             (hash 'id 503 'type 'factory 'x 63.0 'y 48.0 'build-progress 0.45))
       '() '() #:race 'Terran))
    (for ([frame (in-range 4 100 4)])
      (define rf
        (step-human-attention-controller!
         ctrl fp-init frame '()
         (list (make-camera-bid #:region-id 'main-army
                                #:focus-x 120.0 #:focus-y 120.0
                                #:salience 0.95 #:urgent-crisis? #t #:min-dwell-loops 24))))
      ;; In-progress CC (502) & Factory (503) MUST NOT pull camera away from army while < 100% built!
      (when (> frame 4)
        (check-equal? (attention-feedback-cam-x (fairplay-step-result-feedback rf)) 120.0)))

    ;; Frame 100: Natural CC (502) and Factory (503) complete off-screen at (60..63, 48) with ZERO intents emitted yet!
    (define fp-done
      (build-frame-perception
       100
       (list (hash 'id 6101 'type 'marine 'x 120.0 'y 120.0 'hp 45 'max-hp 45))
       (list (hash 'id 501 'type 'command-center 'x 32.0 'y 32.0 'build-progress 1.0)
             (hash 'id 502 'type 'command-center 'x 60.0 'y 48.0 'build-progress 1.0)
             (hash 'id 503 'type 'factory 'x 63.0 'y 48.0 'build-progress 1.0))
       '() '() #:race 'Terran))
    (define bind-jump-frame #f)
    (define bound-frame #f)
    (define return-army-frame #f)
    (for ([frame (in-range 100 220 4)])
      (define rf
        (step-human-attention-controller!
         ctrl fp-done frame '()
         (list (make-camera-bid #:region-id 'main-army
                                #:focus-x 120.0 #:focus-y 120.0
                                #:salience 0.95 #:urgent-crisis? #t #:min-dwell-loops 24))))
      (define wcam (fairplay-step-result-wire-camera-action rf))
      (define fb (fairplay-step-result-feedback rf))
      (define cgs (attention-feedback-bound-control-group-tags fb))
      (when (and (fairplay-camera-move? wcam)
                 (not bind-jump-frame)
                 (< (fairplay-dist2d (fairplay-camera-move-cam-x wcam)
                                     (fairplay-camera-move-cam-y wcam)
                                     60.0 48.0)
                    4.0))
        (set! bind-jump-frame frame)
        (check-equal? (attention-feedback-dwell-remaining-loops fb) OVERDUE-MACRO-GLANCE-DWELL-LOOPS)
        (check-false (attention-feedback-fixation-ready? fb)))
      (when (and (not bound-frame)
                 (memv 502 (hash-ref cgs 4 '()))
                 (memv 503 (hash-ref cgs 6 '())))
        (set! bound-frame frame))
      (when (and bound-frame
                 (not return-army-frame)
                 (> frame bound-frame)
                 (< (abs (- (attention-feedback-cam-x fb) 120.0)) 1.0))
        (set! return-army-frame frame)))

    ;; Glance jumped right at 100 + 28 = 128, bound both CC 502 (CG 4) and Factory 503 (CG 6) at 132, and returned by 152!
    (check-equal? bind-jump-frame 128)
    (check-equal? bound-frame 132)
    (check-true (and (integer? return-army-frame) (<= (- return-army-frame bind-jump-frame) 24)))

    ;; Now while camera watches army at (120, 120), global-hotkey SCV (524) on CC 502 & Tank (591) on Factory 503 fire 100% off-screen!
    (define r-prod
      (step-human-attention-controller!
       ctrl fp-done 224
       (list (make-intent-cmd #:source 'macro-train #:priority 1 #:squad-or-group-id 'cg-macro-prod
                              #:unit-tags '(502) #:ability-id 524 #:target-kind 'none #:target-x 60.0 #:target-y 48.0)
             (make-intent-cmd #:source 'macro-train #:priority 1 #:squad-or-group-id 'cg-macro-prod
                              #:unit-tags '(503) #:ability-id 591 #:target-kind 'none #:target-x 63.0 #:target-y 48.0))))
    (check-equal? (sort (map fairplay-unit-cmd-ability-id (fairplay-step-result-wire-unit-commands r-prod)) <)
                  '(524 591)))

  (test-case "Wave N.1 (2): Orbital Scanner Sweep (399 / raw_abil=4448) strictly gated to viewport-screen with 0 off-screen violations"
    (define ctrl (make-human-attention-controller #:profile (make-pro-fairplay-profile 'Terran)
                                                  #:initial-cam-x 32.0
                                                  #:initial-cam-y 32.0))
    (define fp-oc
      (build-frame-perception
       40
       (list (hash 'id 7101 'type 'scv 'x 30.0 'y 32.0 'hp 45 'max-hp 45))
       (list (hash 'id 7001 'type 'orbital-command 'x 32.0 'y 32.0 'energy 100.0 'build-progress 1.0))
       '() '() #:race 'Terran))
    (define scan-it
      (make-intent-cmd #:source 'macro-ability
                       #:priority 1
                       #:squad-or-group-id 'base-macro
                       #:unit-tags '(7001)
                       #:ability-id 399
                       #:target-kind 'point
                       #:target-x 96.0
                       #:target-y 112.0))
    ;; Frame 40: OC 7001 is bound in CG 4 on-screen, BUT scan target (96, 112) is off-screen -> MUST withhold 399 and jump camera!
    (define r40 (step-human-attention-controller! ctrl fp-oc 40 (list scan-it)))
    (check-null (fairplay-step-result-wire-unit-commands r40))
    (check-true (fairplay-camera-move? (fairplay-step-result-wire-camera-action r40)))
    (check-equal? (fairplay-camera-move-cam-x (fairplay-step-result-wire-camera-action r40)) 96.0)
    ;; Frames 41..43: withheld during 4-loop visual fixation
    (for ([f '(41 42 43)])
      (check-null (fairplay-step-result-wire-unit-commands
                   (step-human-attention-controller! ctrl fp-oc f (list scan-it)))))
    ;; Frame 44: executes cleanly inside active viewport!
    (define r44 (step-human-attention-controller! ctrl fp-oc 44 (list scan-it)))
    (check-equal? (map fairplay-unit-cmd-ability-id (fairplay-step-result-wire-unit-commands r44)) '(399))
    ;; Audit trace with raw_abil=4448 (abil_link=139, cmd_idx=0 -> 'viewport-action in replay parser): 0 violations!
    (define raw-evs
      (for/list ([ev (in-list (controller-step-results->trace-events
                               (list (cons 40 r40) (cons 44 r44))
                               #:initial-cam-xy '(32.0 . 32.0)))])
        (if (eq? (fairplay-trace-ev-kind ev) 'cmd)
            (let ([d (fairplay-trace-ev-data ev)])
              (fairplay-trace-ev (fairplay-trace-ev-gl ev) (fairplay-trace-ev-uid ev) 'cmd
                                 (list 'viewport-action (list-ref d 1) (list-ref d 2) (list-ref d 3)
                                       (list-ref d 4) (list-ref d 5) 4448)))
            ev)))
    (define audit4448 (audit-event-trace-fairplay raw-evs 800 #:initial-cam-xy '(32.0 . 32.0) #:strict-bot? #t))
    (check-equal? (hash-ref (hash-ref audit4448 'metrics) 'offscreen_viewport_violations) 0)
    (check-equal? (hash-ref (hash-ref audit4448 'metrics) 'fixation_lock_violations) 0))

  (test-case "Wave N.1 (3): Small 4..7-unit pack non-splitting & morphing BanelingCocoon batch floor (#5169561 regression)"
    ;; 1. 5 Zerglings (3 + 2 wing split with >= 4.5t span) NEVER split into < 4-unit sub-batches -> 1 cohesive 5-tag batch!
    (define fp-5lings
      (build-frame-perception
       20
       (for/list ([t '(9101 9102 9103 9104 9105)])
         (hash 'id t 'type 'zergling 'x 70.0 'y 70.0 'hp 35 'max-hp 35))
       '() '() '() #:race 'Zerg))
    (define ctrl5 (make-human-attention-controller #:profile (make-pro-fairplay-profile 'Zerg)
                                                   #:initial-cam-x 70.0 #:initial-cam-y 70.0))
    (define r-5split
      (step-human-attention-controller!
       ctrl5 fp-5lings 20
       (append
        (for/list ([t '(9101 9102 9103)])
          (make-intent-cmd #:source 'tactical-viewport #:squad-or-group-id 'main-army
                           #:unit-tags (list t) #:ability-id 23 #:target-kind 'point
                           #:target-x 66.0 #:target-y 70.0 #:allow-2box-split? #t))
        (for/list ([t '(9104 9105)])
          (make-intent-cmd #:source 'tactical-viewport #:squad-or-group-id 'main-army
                           #:unit-tags (list t) #:ability-id 23 #:target-kind 'point
                           #:target-x 75.0 #:target-y 70.0 #:allow-2box-split? #t)))))
    (check-equal? (length (fairplay-step-result-wire-unit-commands r-5split)) 1)
    (check-equal? (length (fairplay-unit-cmd-unit-tags (car (fairplay-step-result-wire-unit-commands r-5split)))) 5)

    ;; 2. 6 Zerglings split across two squads (`main-army` 3 Attack + `harass-prong-a` 3 Move) on screen -> 1 cohesive 6-tag batch!
    (define fp-6lings
      (build-frame-perception
       48
       (for/list ([t '(9101 9102 9103 9104 9105 9106)])
         (hash 'id t 'type 'zergling 'x 70.0 'y 70.0 'hp 35 'max-hp 35))
       '() '() '() #:race 'Zerg))
    (define r-6merge
      (step-human-attention-controller!
       ctrl5 fp-6lings 48
       (list (make-intent-cmd #:source 'tactical-viewport #:squad-or-group-id 'main-army
                              #:unit-tags '(9101 9102 9103) #:ability-id 23 #:target-kind 'point
                              #:target-x 65.0 #:target-y 68.0)
             (make-intent-cmd #:source 'tactical-viewport #:squad-or-group-id 'harass-prong-a
                              #:unit-tags '(9104 9105 9106) #:ability-id 16 #:target-kind 'point
                              #:target-x 78.0 #:target-y 74.0)))) ; dist = 14.3t <= 24.0t viewport pack merge!
    (check-equal? (length (fairplay-step-result-wire-unit-commands r-6merge)) 1)
    (check-equal? (length (fairplay-unit-cmd-unit-tags (car (fairplay-step-result-wire-unit-commands r-6merge)))) 6)

    ;; 3. #5169561 exact scenario: 7 active Banelings/Zerglings + 1 morphing `baneling-cocoon` (= 8 audit combat units),
    ;;    with Zergling 9201 later dying as a cocoon (excluded via non-combat-tags) while 2-unit harass-prong-a spams!
    (define fp-cocoon8
      (build-frame-perception
       4
       (append
        (list (hash 'id 9200 'type 'baneling-cocoon 'x 80.0 'y 80.0 'hp 50 'max-hp 50)
              (hash 'id 9201 'type 'zergling 'x 80.0 'y 80.0 'hp 35 'max-hp 35))
        (for/list ([t '(9202 9203 9204 9205 9206 9207)])
          (hash 'id t 'type 'baneling 'x 80.0 'y 80.0 'hp 30 'max-hp 30)))
       '() '() '() #:race 'Zerg))
    (define ctrl-zc (make-human-attention-controller #:profile (make-pro-fairplay-profile 'Zerg)
                                                     #:initial-cam-x 80.0 #:initial-cam-y 80.0))
    (define zc-rec '())
    (for ([frame (in-range 4 900 4)])
      (define pack-its
        (cond
          ;; First 13 steps (every 20f): 4-unit Baneling pack without 9201 (matching #5169561's 13 clean batches)
          [(and (<= frame 260) (= (modulo frame 20) 4))
           (list (make-intent-cmd #:source 'tactical-viewport #:squad-or-group-id 'main-army
                                  #:unit-tags '(9202 9203 9204 9205) #:ability-id 23 #:target-kind 'point
                                  #:target-x (+ 78.0 (* 2.5 (modulo (quotient frame 20) 4))) #:target-y 80.0))]
          ;; Next steps: 5-unit main pack containing 9201 (which later dies as a cocoon!)
          [(zero? (modulo frame 28))
           (list (make-intent-cmd #:source 'tactical-viewport #:squad-or-group-id 'main-army
                                  #:unit-tags '(9201 9202 9203 9204 9205) #:ability-id 23 #:target-kind 'point
                                  #:target-x (+ 76.0 (* 3.0 (modulo (quotient frame 28) 4))) #:target-y 82.0))]
          [else '()]))
      ;; Continuous distant 2-Baneling harass-prong-a spam every 8 frames!
      (define prong2
        (if (zero? (modulo frame 8))
            (list (make-intent-cmd #:source 'tactical-squad #:squad-or-group-id 'harass-prong-a
                                   #:unit-tags '(9206 9207) #:ability-id 23 #:target-kind 'point
                                   #:target-x (+ 24.0 (* 3.0 (modulo frame 5))) #:target-y 24.0))
            '()))
      (define rf (step-human-attention-controller! ctrl-zc fp-cocoon8 frame (append pack-its prong2)))
      (set! zc-rec (cons (cons frame rf) zc-rec)))
    (define zc-evs
      (controller-step-results->trace-events (reverse zc-rec) #:initial-cam-xy '(80.0 . 80.0)))
    (define zc-audit
      (audit-event-trace-fairplay zc-evs 900
                                  #:initial-cam-xy '(80.0 . 80.0)
                                  #:non-combat-tags (seteqv 9200 9201) ; 9201 died mid-morph as BanelingCocoon!
                                  #:combat-army-count 8
                                  #:strict-bot? #t))
    (check-true (>= (hash-ref (hash-ref zc-audit 'metrics) 'avg_combat_batch_tags) 4.0)
                (format "Expected #5169561 cocoon-death regression avg_combat_batch_tags >= 4.0, got ~a"
                        (hash-ref (hash-ref zc-audit 'metrics) 'avg_combat_batch_tags)))
    (check-true (hash-ref (hash-ref zc-audit 'gates) 'FP8_VIEWPORT_LOCALITY_AND_BATCHING)))

  (test-case "A busy Gateway and three early Barracks trigger a powered main Battery without map grids"
    (define (unit id sym x y [ability 0])
      (hash 'id id 'type sym 'x x 'y y 'hp 100 'max-hp 100 'build-progress 1.0
            'order-count (if (zero? ability) 0 1) 'order-ability-id ability 'order-progress 0.9))
    (define buildings
      (list (unit 1 'nexus 32.5 32.5 1006) (unit 2 'nexus 56.5 32.5 1006)
            (unit 3 'pylon 36.0 32.0) (unit 4 'pylon 56.0 38.0)
            (unit 5 'cybernetics-core 38.5 35.5 1568) (unit 6 'gateway 39.5 30.5 922)
            (unit 7 'assimilator 28.5 28.5) (unit 8 'assimilator 36.5 28.5)))
    (define obs
      (hash 'frame (SC2-SECONDS->FRAMES 164) 'race 'Protoss 'enemy-race 'Terran
            'minerals 160 'gas 101 'supply-used 28 'supply-cap 46
            'base-x 32.5 'base-y 32.5 'natural-x 56.5 'natural-y 32.5 'enemy-x 128.5 'enemy-y 128.5
            'ally-buildings buildings
            'ally-units (for/list ([i (in-range 24)])
                          (unit (+ 100 i) 'probe (+ 31.0 (modulo i 4)) (+ 34.0 (quotient i 4))))
            'mineral-patches (for/list ([i (in-range 8)])
                               (hash-set (unit (+ 200 i) 'mineral-field (+ 29.0 i) 39.5) 'mineral-contents 1000))
            'enemy-buildings (cons (unit 300 'barracks-reactor 125.0 124.0)
                                   (for/list ([i (in-range 3)])
                                     (unit (+ 310 i) 'barracks (+ 122.5 (* 4 i)) 124.5)))))
    (define result (step-live-bot-runtime! (make-live-bot-runtime #:race 'Protoss) obs))
    (define commands (fairplay-step-result-wire-unit-commands (hash-ref result 'fairplay-step-result)))
    (define battery (findf (lambda (cmd) (= (fairplay-unit-cmd-ability-id cmd) 895)) commands))
    (check-not-false battery)
    (check-true (placement:pylon-powers-point? (fairplay-unit-cmd-target-x battery)
                                               (fairplay-unit-cmd-target-y battery)
                                               buildings 6.45)))

  (test-case "Wave N.1 Pass 2: remote-build & same-region wait-ht isolation + multi-base auto build spillover"
    (check-equal? OVERDUE-BUILD-WAIT-LOOPS 32)
    ;; 1. Simultaneous on-screen Main ChronoBoost ('base-macro) + on-screen Main Pylon ('base-build)
    ;;    + off-screen (120, 120) Proxy Gateway ('macro-build -> 'remote-build) MUST NOT wipe wait-ht,
    ;;    jumping camera to (120, 120) within <= 40 loops (32f wait) and placing 883 4 loops later!
    (define ctrl-proxy (make-human-attention-controller #:profile (make-pro-fairplay-profile 'Protoss)
                                                        #:initial-cam-x 32.0 #:initial-cam-y 32.0))
    (define proxy-jump-f #f)
    (define proxy-place-f #f)
    (for ([frame (in-range 4 64 4)] #:unless proxy-place-f)
      (define on-chrono
        (make-intent-cmd #:source 'macro-ability #:priority 1 #:squad-or-group-id 'default
                         #:unit-tags '(8001) #:ability-id 3755 #:target-kind 'unit
                         #:target-x 32.0 #:target-y 32.0 #:target-unit-tag (+ 8000 frame)))
      (define on-pylon
        (make-intent-cmd #:source 'macro-build #:priority 1 #:squad-or-group-id 'base-build
                         #:unit-tags '(8101) #:ability-id 881 #:target-kind 'point
                         #:target-x 34.0 #:target-y 34.0))
      (define off-proxy-gw
        (make-intent-cmd #:source 'macro-build #:priority 1 #:squad-or-group-id 'base-build
                         #:unit-tags '(8102) #:ability-id 883 #:target-kind 'point
                         #:target-x 120.0 #:target-y 120.0))
      (define r (step-human-attention-controller!
                 ctrl-proxy #f frame (list on-chrono on-pylon off-proxy-gw)))
      (define wcam (fairplay-step-result-wire-camera-action r))
      (when (and (fairplay-camera-move? wcam)
                 (not proxy-jump-f)
                 (< (fairplay-dist2d (fairplay-camera-move-cam-x wcam)
                                     (fairplay-camera-move-cam-y wcam)
                                     120.0 120.0)
                    2.0))
        (set! proxy-jump-f frame))
      (for ([c (in-list (fairplay-step-result-wire-unit-commands r))])
        (when (and (= (fairplay-unit-cmd-ability-id c) 883)
                   (< (fairplay-dist2d (fairplay-unit-cmd-target-x c)
                                       (fairplay-unit-cmd-target-y c)
                                       120.0 120.0)
                      2.0))
          (set! proxy-place-f frame))))
    (check-true (integer? proxy-jump-f) "Expected camera jump to off-screen proxy (120, 120)")
    (check-true (<= (- proxy-jump-f 4) 40)
                (format "Expected proxy jump within <= 40 loops, got ~a" (- proxy-jump-f 4)))
    (check-equal? proxy-place-f (+ proxy-jump-f 4))

    ;; 2. Same-region ('base-macro) coexistence: continuous on-screen P1 MULE (32, 32)
    ;;    alongside off-screen P2 ScannerSweep (96, 112) under on-screen 'main-army crisis
    ;;    preserves wait-ht['base-macro] and promotes cur-overdue? at 80f (frame 84 -> scan 88)!
    (define ctrl-same (make-human-attention-controller #:profile (make-pro-fairplay-profile 'Terran)
                                                       #:initial-cam-x 32.0 #:initial-cam-y 32.0))
    (define same-jump-f #f)
    (define same-scan-f #f)
    (for ([frame (in-range 4 120 4)] #:unless same-scan-f)
      (define on-mule
        (make-intent-cmd #:source 'macro-ability #:priority 1 #:squad-or-group-id 'base-macro
                         #:unit-tags '(9001) #:ability-id 171 #:target-kind 'unit
                         #:target-x 32.0 #:target-y 32.0 #:target-unit-tag (+ 9100 frame)))
      (define off-scan
        (make-intent-cmd #:source 'macro-ability #:priority 2 #:squad-or-group-id 'base-macro
                         #:unit-tags '(9002) #:ability-id 399 #:target-kind 'point
                         #:target-x 96.0 #:target-y 112.0))
      (define on-army-crisis
        (list (make-camera-bid #:region-id 'main-army #:focus-x 32.0 #:focus-y 32.0
                               #:salience 0.92 #:urgent-crisis? #t #:min-dwell-loops 24)))
      (define r (step-human-attention-controller!
                 ctrl-same #f frame (list on-mule off-scan) on-army-crisis))
      (define wcam (fairplay-step-result-wire-camera-action r))
      (when (and (fairplay-camera-move? wcam)
                 (not same-jump-f)
                 (< (fairplay-dist2d (fairplay-camera-move-cam-x wcam)
                                     (fairplay-camera-move-cam-y wcam)
                                     96.0 112.0)
                    2.0))
        (set! same-jump-f frame))
      (for ([c (in-list (fairplay-step-result-wire-unit-commands r))])
        (when (= (fairplay-unit-cmd-ability-id c) 399)
          (set! same-scan-f frame))))
    (check-equal? same-jump-f 84)
    (check-equal? same-scan-f 88)

    ;; 3. Multi-base 'auto infrastructure placement spillover in step-live-bot-runtime!:
    ;;    (a) Main (32, 32) crowded (>= 7 structures), Natural (60, 48) ready (< 6 structures) -> spills to Natural!
    (define main-8-bldgs
      (list (hash 'id 10001 'type 'nexus 'x 32.0 'y 32.0 'hp 1000 'max-hp 1000 'build-progress 1.0)
            (hash 'id 10011 'type 'assimilator 'x 28.0 'y 34.0 'hp 450 'max-hp 450 'build-progress 1.0)
            (hash 'id 10012 'type 'assimilator 'x 36.0 'y 28.0 'hp 450 'max-hp 450 'build-progress 1.0)
            (hash 'id 10013 'type 'pylon 'x 35.0 'y 35.0 'hp 200 'max-hp 200 'build-progress 1.0)
            (hash 'id 10014 'type 'pylon 'x 30.0 'y 36.0 'hp 200 'max-hp 200 'build-progress 1.0)
            (hash 'id 10015 'type 'pylon 'x 36.0 'y 32.0 'hp 200 'max-hp 200 'build-progress 1.0)
            (hash 'id 10016 'type 'gateway 'x 37.0 'y 35.0 'hp 500 'max-hp 500 'build-progress 1.0 'order-count 1)
            (hash 'id 10017 'type 'cybernetics-core 'x 34.0 'y 37.0 'hp 550 'max-hp 550 'build-progress 1.0)))
    (define nat-nexus
      (hash 'id 10002 'type 'nexus 'x 60.0 'y 48.0 'hp 1000 'max-hp 1000 'build-progress 1.0))
    (define third-nexus
      (hash 'id 10003 'type 'nexus 'x 92.0 'y 48.0 'hp 1000 'max-hp 1000 'build-progress 1.0))
    (define probes-3base
      (append
       (for/list ([i (in-range 12)])
         (hash 'id (+ 10101 i) 'type 'probe 'x 31.0 'y 32.0 'hp 20 'max-hp 20 'shield 20 'max-shield 20))
       (for/list ([i (in-range 12)])
         (hash 'id (+ 10201 i) 'type 'probe 'x 59.0 'y 48.0 'hp 20 'max-hp 20 'shield 20 'max-shield 20))
       (for/list ([i (in-range 12)])
         (hash 'id (+ 10301 i) 'type 'probe 'x 91.0 'y 48.0 'hp 20 'max-hp 20 'shield 20 'max-shield 20))))
    (define spillover-build-aids '(881 883 884 889 893)) ; Pylon, Gateway, Forge, Stargate, Robo
    (define rt-nat (make-live-bot-runtime #:race 'Protoss))
    (define nat-spill-xy #f)
    (for ([frame (in-range 6000 6160 4)] #:unless nat-spill-xy)
      (define res
        (step-live-bot-runtime!
         rt-nat
         (hash 'frame frame
               'race 'Protoss
               'enemy-race 'Terran
               'minerals 1400
               'gas 400
               'supply-used 66
               'supply-cap 68
               'mineral-harvesters 36
               'vespene-harvesters 6
               'base-x 32.0 'base-y 32.0
               'natural-x 60.0 'natural-y 48.0
               'third-x 92.0 'third-y 48.0
               'ally-buildings (append main-8-bldgs (list nat-nexus third-nexus))
               'ally-units probes-3base
               'mineral-patches (list (hash 'id 10901 'type 'mineral-field 'x 26.0 'y 32.0 'mineral-contents 1500)
                                      (hash 'id 10902 'type 'mineral-field 'x 66.0 'y 48.0 'mineral-contents 1500)
                                      (hash 'id 10903 'type 'mineral-field 'x 98.0 'y 48.0 'mineral-contents 1500)))))
      (define fp-res (hash-ref res 'fairplay-step-result))
      (for ([c (in-list (fairplay-step-result-wire-unit-commands fp-res))] #:unless nat-spill-xy)
        (when (memv (fairplay-unit-cmd-ability-id c) spillover-build-aids)
          (set! nat-spill-xy (cons (fairplay-unit-cmd-target-x c) (fairplay-unit-cmd-target-y c))))))
    (check-true (pair? nat-spill-xy) "Expected Protoss auto build command emitted via remote-build camera jump to Natural")
    (check-true (<= (fairplay-dist2d (car nat-spill-xy) (cdr nat-spill-xy) 60.0 48.0) 14.0)
                (format "Expected spillover build near Natural (60, 48), got ~a" nat-spill-xy))

    ;;    (b) Once Natural (60, 48) ALSO has >= 6 structures, auto builds spill to Third (92, 48)!
    (define nat-extra-5
      (list (hash 'id 10021 'type 'assimilator 'x 56.0 'y 50.0 'hp 450 'max-hp 450 'build-progress 1.0)
            (hash 'id 10022 'type 'assimilator 'x 64.0 'y 44.0 'hp 450 'max-hp 450 'build-progress 1.0)
            (hash 'id 10023 'type 'pylon 'x 63.0 'y 51.0 'hp 200 'max-hp 200 'build-progress 1.0)
            (hash 'id 10024 'type 'pylon 'x 58.0 'y 52.0 'hp 200 'max-hp 200 'build-progress 1.0)
            (hash 'id 10025 'type 'gateway 'x 64.0 'y 51.0 'hp 500 'max-hp 500 'build-progress 1.0 'order-count 1)))
    (define rt-third (make-live-bot-runtime #:race 'Protoss))
    (define third-spill-xy #f)
    (for ([frame (in-range 6000 6160 4)] #:unless third-spill-xy)
      (define res
        (step-live-bot-runtime!
         rt-third
         (hash 'frame frame
               'race 'Protoss
               'enemy-race 'Terran
               'minerals 1400
               'gas 400
               'supply-used 66
               'supply-cap 68
               'mineral-harvesters 36
               'vespene-harvesters 6
               'base-x 32.0 'base-y 32.0
               'natural-x 60.0 'natural-y 48.0
               'third-x 92.0 'third-y 48.0
               'ally-buildings (append main-8-bldgs (list nat-nexus) nat-extra-5 (list third-nexus))
               'ally-units probes-3base
               'mineral-patches (list (hash 'id 10901 'type 'mineral-field 'x 26.0 'y 32.0 'mineral-contents 1500)
                                      (hash 'id 10902 'type 'mineral-field 'x 66.0 'y 48.0 'mineral-contents 1500)
                                      (hash 'id 10903 'type 'mineral-field 'x 98.0 'y 48.0 'mineral-contents 1500)))))
      (define fp-res (hash-ref res 'fairplay-step-result))
      (for ([c (in-list (fairplay-step-result-wire-unit-commands fp-res))] #:unless third-spill-xy)
        (when (memv (fairplay-unit-cmd-ability-id c) spillover-build-aids)
          (set! third-spill-xy (cons (fairplay-unit-cmd-target-x c) (fairplay-unit-cmd-target-y c))))))
    (check-true (pair? third-spill-xy) "Expected Protoss auto build command emitted via remote-build camera jump to Third")
    (check-true (<= (fairplay-dist2d (car third-spill-xy) (cdr third-spill-xy) 92.0 48.0) 14.0)
                (format "Expected spillover build near Third (92, 48), got ~a" third-spill-xy)))

  ;; ===========================================================================
  ;; Wave 26 Verification Suite: Closed-Loop Wire Confirmation, Coalesced Base
  ;; Saturation, Law 3 Active-Combat Camera Lock, and 5-State Build Lifecycle
  ;; ===========================================================================

  (test-case "Wave 26 (a): Off-screen RALLY_WORKERS + multi-worker transfer never mutate latches when withheld, then fire & commit on arrival"
    (define st (make-worker-sat-state))
    ;; Camera starts distant at (120, 120) watching army; bases are at (32, 32) and (62, 32)
    (define ctrl (make-human-attention-controller #:profile (make-pro-fairplay-profile 'Terran)
                                                  #:initial-cam-x 120.0
                                                  #:initial-cam-y 120.0))
    (define b-main (sat-base-info 101 'command-center 32.0 32.0 #t #f 18 16 #f '(501)))
    (define b-nat  (sat-base-info 102 'command-center 62.0 32.0 #t #f 4 16 #f '(502 503)))
    (define m-main (sat-mineral-info 501 26.0 32.0 1500 101 #t))
    (define m-nat1 (sat-mineral-info 502 68.0 32.0 1500 102 #t))
    (define m-nat2 (sat-mineral-info 503 68.0 34.0 1500 102 #t))
    (define ws-main
      (for/list ([i (in-range 6)])
        (sat-worker-info (+ 1101 i) 'scv 27.0 (+ 30.0 (* 0.4 i)) 298 501 #f #f #f #f)))
    ;; Ground-truth rally-targets shows Main CC (101) and Nat CC (102) are UN-RALLIED ('())
    (define rally-gt (hasheqv 101 '() 102 '()))

    ;; Step 1 at frame 200 while camera is held at (120, 120) on active army crisis (< 64f dwell):
    ;; Both RALLY_WORKERS (3690) and multi-worker transfer (3666) MUST be withheld off-screen,
    ;; AND ZERO cooldowns/latches in `st` may mutate!
    (define props-200
      (evaluate-worker-saturation-proposals
       st #:loop 200 #:race 'Terran #:minerals 200 #:gas 50
       #:workers ws-main #:bases (list b-main b-nat) #:gas-buildings '()
       #:minerals-fields (list m-main m-nat1 m-nat2)
       #:th-rally-targets rally-gt))
    (define rally-p200 (filter (lambda (d) (eq? (sat-directive-kind d) 'rally-workers)) props-200))
    (define xfer-p200 (filter (lambda (d) (eq? (sat-directive-kind d) 'harvest-gather)) props-200))
    (check-equal? (length rally-p200) 2)
    (check-equal? (length xfer-p200) 1)
    ;; Multi-worker early-natural transfer is batched into 1 multi-tag directive (>= 2 workers)!
    (define xfer-tags-expected (sat-directive-unit-tags (car xfer-p200)))
    (define xfer-lead-wtag (car xfer-tags-expected))
    (check-true (>= (length xfer-tags-expected) 2))

    ;; Verify ZERO mutation before commit helper runs!
    (check-equal? (hash-count (worker-sat-state-th-worker-rally-target st)) 0)
    (check-equal? (hash-count (worker-sat-state-xfer-base-cooldown st)) 0)
    (check-equal? (hash-count (worker-sat-state-transfer-cooldown-until st)) 0)

    (define its-200
      (append
       (for/list ([rd (in-list rally-p200)])
         (define th-tag (car (sat-directive-unit-tags rd)))
         (sat-cmd->intent-cmd rd (if (= th-tag 101) 26.0 68.0) 32.0
                              #:base-id (if (= th-tag 101) 'base-1 'base-2)))
       (list (sat-cmd->intent-cmd (car xfer-p200) 68.0 32.0 #:base-id 'base-2))))
    ;; Verify per-base macro rally IDs never collide ('base-macro-1 vs 'base-macro-2)
    (check-equal? (intent-cmd-squad-or-group-id (first its-200)) 'base-macro-1)
    (check-equal? (intent-cmd-squad-or-group-id (second its-200)) 'base-macro-2)

    (define res-200
      (step-human-attention-controller!
       ctrl #f 200 its-200
       (list (make-camera-bid #:region-id 'main-army #:focus-x 120.0 #:focus-y 120.0
                              #:salience 0.99 #:urgent-crisis? #t #:min-dwell-loops 24))))
    (check-null (fairplay-step-result-wire-unit-commands res-200))
    (check-equal? (hash-count (fairplay-step-result-emitted-cmd-sigs res-200)) 0)
    (commit-worker-saturation-directives! st (fairplay-step-result-emitted-cmd-sigs res-200))

    ;; Latches MUST STILL be 100% untouched after withheld off-screen step!
    (check-equal? (hash-count (worker-sat-state-th-worker-rally-target st)) 0)
    (check-equal? (hash-count (worker-sat-state-xfer-base-cooldown st)) 0)
    (check-equal? (hash-count (worker-sat-state-transfer-cooldown-until st)) 0)

    ;; Now release army crisis and step forward so camera visits bases, waits 4f fixation,
    ;; and fires BOTH Nat CC RALLY_WORKERS (3690) and the multi-worker transfer (3666)!
    (define main-rally-committed? #f)
    (define nat-rally-committed? #f)
    (define xfer-committed? #f)
    (for ([frame (in-range 204 320 4)])
      (define cur-rally-gt
        (hasheqv 101 (if main-rally-committed? (list (hasheq 'x 26.0 'y 32.0 'tag 501)) '())
                 102 (if nat-rally-committed? (list (hasheq 'x 68.0 'y 32.0 'tag 502)) '())))
      (define props
        (evaluate-worker-saturation-proposals
         st #:loop frame #:race 'Terran #:minerals 200 #:gas 50
         #:workers ws-main #:bases (list b-main b-nat) #:gas-buildings '()
         #:minerals-fields (list m-main m-nat1 m-nat2)
         #:th-rally-targets cur-rally-gt))
      (define its
        (filter values
                (for/list ([sd (in-list props)])
                  (define is-r? (eq? (sat-directive-kind sd) 'rally-workers))
                  (define u0 (car (sat-directive-unit-tags sd)))
                  (if is-r?
                      (sat-cmd->intent-cmd sd (if (= u0 101) 26.0 68.0) 32.0
                                           #:base-id (if (= u0 101) 'base-1 'base-2))
                      (sat-cmd->intent-cmd sd 68.0 32.0 #:base-id 'base-2)))))
      (define rf (step-human-attention-controller! ctrl #f frame its '()))
      (define sigs (fairplay-step-result-emitted-cmd-sigs rf))
      (commit-worker-saturation-directives! st sigs)
      (when (emitted-cmd-sig-present? sigs 101 3690)
        (set! main-rally-committed? #t))
      (when (emitted-cmd-sig-present? sigs 102 3690)
        (set! nat-rally-committed? #t))
      (when (emitted-cmd-sig-present? sigs xfer-lead-wtag 3666)
        (set! xfer-committed? #t)))

    (check-true nat-rally-committed? "Expected Nat CC (102) RALLY_WORKERS (3690) to fire & commit on camera arrival")
    (check-true xfer-committed? "Expected batched multi-worker transfer (3666) to fire & commit on camera arrival")
    (check-true (hash-has-key? (worker-sat-state-th-worker-rally-target st) 102))
    (check-true (hash-has-key? (worker-sat-state-xfer-base-cooldown st) 101))
    (check-true (hash-has-key? (worker-sat-state-transfer-cooldown-until st) xfer-lead-wtag)))

  (test-case "Wave 26 (b): 3-worker gas refill + mineral transfer coalesce & admit in 1 fixated base visit without 48f self-lockout"
    (define ctrl (make-human-attention-controller #:profile (make-pro-fairplay-profile 'Terran)
                                                  #:initial-cam-x 32.0
                                                  #:initial-cam-y 32.0))
    ;; Three separate 1-worker gas gather intents onto Refinery 601 PLUS a 2-worker mineral transfer onto Patch 501
    ;; on the SAME fixated `'base-1` visit at frame 120:
    (define res
      (step-human-attention-controller!
       ctrl #f 120
       (list (make-intent-cmd #:source 'macro-sat #:priority 1 #:squad-or-group-id 'base-1
                              #:unit-tags '(7101) #:ability-id 3666 #:target-kind 'unit
                              #:target-x 34.0 #:target-y 30.0 #:target-unit-tag 601)
             (make-intent-cmd #:source 'macro-sat #:priority 1 #:squad-or-group-id 'base-1
                              #:unit-tags '(7102) #:ability-id 3666 #:target-kind 'unit
                              #:target-x 34.0 #:target-y 30.0 #:target-unit-tag 601)
             (make-intent-cmd #:source 'macro-sat #:priority 1 #:squad-or-group-id 'base-1
                              #:unit-tags '(7103) #:ability-id 3666 #:target-kind 'unit
                              #:target-x 34.0 #:target-y 30.0 #:target-unit-tag 601)
             (make-intent-cmd #:source 'macro-sat #:priority 2 #:squad-or-group-id 'base-1
                              #:unit-tags '(7104 7105) #:ability-id 3666 #:target-kind 'unit
                              #:target-x 28.0 #:target-y 32.0 #:target-unit-tag 501))))
    (define wcmds (fairplay-step-result-wire-unit-commands res))
    (define gas-cmd (findf (lambda (c) (= (fairplay-unit-cmd-target-unit-tag c) 601)) wcmds))
    (define min-cmd (findf (lambda (c) (= (fairplay-unit-cmd-target-unit-tag c) 501)) wcmds))
    (check-true (fairplay-unit-cmd? gas-cmd) "Expected coalesced 3-worker gas refill batch admitted")
    (check-equal? (fairplay-unit-cmd-unit-tags gas-cmd) '(7101 7102 7103))
    (check-true (fairplay-unit-cmd? min-cmd) "Expected secondary mineral batch admitted in same base visit without 48f self-lockout")
    (check-equal? (fairplay-unit-cmd-unit-tags min-cmd) '(7104 7105))
    ;; Subsequent routine `'macro-sat` at frame 140 (< 48f later) IS properly gated by 48f base-sat cooldown!
    (define res-140
      (step-human-attention-controller!
       ctrl #f 140
       (list (make-intent-cmd #:source 'macro-sat #:priority 2 #:squad-or-group-id 'base-1
                              #:unit-tags '(7106) #:ability-id 3666 #:target-kind 'unit
                              #:target-x 28.0 #:target-y 32.0 #:target-unit-tag 502))))
    (check-null (fairplay-step-result-wire-unit-commands res-140)))

  (test-case "Wave 26 (c): Law 3 active-combat crisis (main-army 0.99) holds >= 75% camera dwell with zero routine tour/sat preemption"
    (define ctrl (make-human-attention-controller #:profile (make-pro-fairplay-profile 'Zerg)
                                                  #:initial-cam-x 110.0
                                                  #:initial-cam-y 110.0))
    (define fp-battle
      (build-frame-perception
       2000
       (append
        (for/list ([i (in-range 12)])
          (hash 'id (+ 9101 i) 'type 'roach 'x 110.0 'y 110.0 'hp 145 'max-hp 145))
        (list (hash 'id 9401 'type 'queen 'x 33.0 'y 32.0 'energy 50.0))
        (for/list ([t '(9301 9302 9303 9304)])
          (hash 'id t 'type 'drone 'x (if (< t 9303) 32.0 62.0) 'y (if (< t 9303) 32.0 48.0))))
       (list (hash 'id 9001 'type 'hatchery 'x 32.0 'y 32.0 'build-progress 1.0)
             (hash 'id 9002 'type 'hatchery 'x 62.0 'y 48.0 'build-progress 1.0)
             (hash 'id 9003 'type 'hatchery 'x 32.0 'y 76.0 'build-progress 1.0))
       (for/list ([i (in-range 12)])
         (hash 'id (+ 9201 i) 'type 'stalker 'x 114.0 'y 112.0 'hp 80 'max-hp 80 'shield 80 'max-shield 80))
       '()
       #:race 'Zerg))
    ;; Bind Hatcheries in CG 4 upfront so unbound-macro-sync is already satisfied
    (attention-controller-bind-control-group! ctrl 4 '(9001 9002 9003))

    (define total-steps 0)
    (define army-onscreen-steps 0)
    (define routine-tour-jumps 0)
    (define inject-fired? #f)
    (define recorded '())

    (for ([frame (in-range 2004 2404 4)])
      (set! total-steps (add1 total-steps))
      (define combat-bid
        (list (make-camera-bid #:region-id 'main-army
                               #:focus-x 110.0
                               #:focus-y 110.0
                               #:salience 0.99
                               #:urgent-crisis? #t
                               #:min-dwell-loops 24)))
      ;; Constant P2 routine saturation pressure at base-1/base-2 + one P1 InjectLarva (251) at frame 2020
      (define sat-its
        (list (make-intent-cmd #:source 'macro-sat #:priority 2 #:squad-or-group-id 'base-1
                               #:unit-tags '(9301 9302) #:ability-id 3666 #:target-kind 'unit
                               #:target-x 32.0 #:target-y 32.0 #:target-unit-tag 9501)
              (make-intent-cmd #:source 'macro-sat #:priority 2 #:squad-or-group-id 'base-2
                               #:unit-tags '(9303 9304) #:ability-id 3666 #:target-kind 'unit
                               #:target-x 62.0 #:target-y 48.0 #:target-unit-tag 9502)))
      (define inject-its
        (if (and (>= frame 2020) (not inject-fired?))
            (list (make-intent-cmd #:source 'macro-ability #:priority 1 #:squad-or-group-id 'base-macro-1
                                   #:unit-tags '(9401) #:ability-id 251 #:target-kind 'unit
                                   #:target-x 32.0 #:target-y 32.0 #:target-unit-tag 9001))
            '()))
      (define res
        (step-human-attention-controller!
         ctrl fp-battle frame (append sat-its inject-its) combat-bid))
      (set! recorded (cons (cons frame res) recorded))
      (define fb (fairplay-step-result-feedback res))
      (when (in-fairplay-viewport? (attention-feedback-cam-x fb)
                                   (attention-feedback-cam-y fb)
                                   110.0 110.0)
        (set! army-onscreen-steps (add1 army-onscreen-steps)))
      (when (and (fairplay-camera-move? (fairplay-step-result-wire-camera-action res))
                 (memq (attention-feedback-focused-region-id fb) '(base-1 base-2 base-3)))
        (set! routine-tour-jumps (add1 routine-tour-jumps)))
      (for ([c (in-list (fairplay-step-result-wire-unit-commands res))])
        (when (= (fairplay-unit-cmd-ability-id c) 251)
          (set! inject-fired? #t))))

    (define combat-presence-frac (/ (exact->inexact army-onscreen-steps) (exact->inexact total-steps)))
    (check-equal? routine-tour-jumps 0 "Routine base tour / P2 saturation must NEVER preempt active 0.99 main-army crisis")
    (check-true inject-fired? "Emergency P1 per-base InjectLarva glance should fire cleanly after >= 64f combat dwell")
    (check-true (>= combat-presence-frac 0.75)
                (format "Expected >= 75%% active combat camera presence, got ~a" combat-presence-frac))
    ;; Verify FP-7 short-dwell-violations == 0 across the entire combat + emergency-glance trace!
    (define trace-evs
      (controller-step-results->trace-events (reverse recorded) #:initial-cam-xy '(110.0 . 110.0)))
    (define audit
      (audit-event-trace-fairplay trace-evs 400
                                  #:initial-cam-xy '(110.0 . 110.0)
                                  #:combat-army-count 12
                                  #:strict-bot? #t))
    (check-true (hash-ref (hash-ref audit 'gates) 'FP7_HUMAN_SPM_AND_FIXATION_DWELL)))

  (test-case "Wave 26 (d): Unexplored-fog MOVE -> BUILD_* with 400M walking escrow + halted Terran CC SMART (1) auto-resume"
    ;; 1. Unexplored natural at (59.5, 48.5), just inside the local 32-tile radius.
    ;;    Bot has 430M (enough for 400M CC OR 50M Marines, NOT both!).
    ;;    Step 1 must emit MOVE (16) toward (59.5, 48.5) while escrowing 400M in `rt-construction-table`
    ;;    so idle Barracks CANNOT spend the 400M on Marines while the SCV walks; then once fog clears
    ;;    (`visibility == 2`), SCV automatically issues BUILD_COMMANDCENTER (318)!
    (define fog-vis-box (box 0))
    (define mgrids-fog
      (hasheq 'width 160 'height 160
              'visibility-ref (lambda (ix iy)
                                (if (and (>= ix 52) (<= ix 70) (>= iy 40) (<= iy 56))
                                    (unbox fog-vis-box)
                                    2))
              'placement-ref (lambda (_ix _iy) 1)
              'pathing-ref (lambda (_ix _iy) 1)))
    (define scvs-22
      (for/list ([i (in-range 22)])
        (hash 'id (+ 12101 i) 'type 'scv 'x 30.0 'y (+ 29.0 (* 0.20 i)) 'hp 45 'max-hp 45
              'order-ability-id 295 'order-target-id 12901)))
    (define main-cc
      (hash 'id 12001 'type 'orbital-command 'x 32.5 'y 32.5 'hp 1500 'max-hp 1500 'energy 25
            'build-progress 1.0 'assigned-harvesters 19 'ideal-harvesters 16
            'rally-targets (list (hasheq 'x 26.0 'y 32.0 'tag 12901))))
    (define main-refs-2
      (list (hash 'id 12005 'type 'refinery 'x 28.5 'y 36.5 'hp 500 'max-hp 500 'build-progress 1.0
                  'assigned-harvesters 3 'ideal-harvesters 3 'vespene-contents 1800)
            (hash 'id 12006 'type 'refinery 'x 36.5 'y 28.5 'hp 500 'max-hp 500 'build-progress 1.0
                  'assigned-harvesters 0 'ideal-harvesters 3 'vespene-contents 1800)))
    (define idle-rax-3
      (list (hash 'id 12011 'type 'barracks 'x 37.5 'y 32.5 'hp 1000 'max-hp 1000 'build-progress 1.0 'order-count 0
                  'add-on-tag 12014)
            (hash 'id 12014 'type 'barracks-reactor 'x 40.0 'y 32.0 'hp 400 'max-hp 400 'build-progress 1.0)
            (hash 'id 12012 'type 'barracks 'x 37.5 'y 36.5 'hp 1000 'max-hp 1000 'build-progress 1.0 'order-count 0
                  'add-on-tag 12015)
            (hash 'id 12015 'type 'barracks-techlab 'x 40.0 'y 36.0 'hp 400 'max-hp 400 'build-progress 1.0)
            (hash 'id 12016 'type 'factory 'x 37.5 'y 40.5 'hp 1250 'max-hp 1250 'build-progress 1.0 'order-count 0)
            (hash 'id 12017 'type 'starport 'x 33.5 'y 40.5 'hp 1300 'max-hp 1300 'build-progress 1.0 'order-count 0)))
    (define depots-3
      (list (hash 'id 12021 'type 'supply-depot 'x 28.0 'y 27.0 'hp 400 'max-hp 400 'build-progress 1.0)
            (hash 'id 12022 'type 'supply-depot 'x 30.0 'y 27.0 'hp 400 'max-hp 400 'build-progress 1.0)
            (hash 'id 12023 'type 'supply-depot 'x 32.0 'y 27.0 'hp 400 'max-hp 400 'build-progress 1.0)
            (hash 'id 12024 'type 'supply-depot 'x 34.0 'y 27.0 'hp 400 'max-hp 400 'build-progress 1.0)))
    (define mps-main
      (for/list ([i (in-range 8)])
        (hash 'id (+ 12901 i) 'type 'mineral-field 'x 26.0 'y (+ 28.0 i) 'mineral-contents 1500)))

    (define (fog-step rt frame cur-scvs [dead '()])
      (step-live-bot-runtime!
       rt
       (hash 'frame frame
             'dead-unit-tags dead
             'race 'Terran
             'enemy-race 'Zerg
             'minerals 420
             'gas 0
             'supply-used 22
             'supply-cap 47
             'mineral-harvesters 19
             'gas-harvesters 3
             'researched-upgrades '(stimpack combat-shield)
             'base-x 32.5 'base-y 32.5
             'natural-x 59.5 'natural-y 48.5
             'third-x 92.5 'third-y 48.5
             'enemy-x 128.5 'enemy-y 128.5
             'expansion-candidates (list (cons 59.5 48.5) (cons 92.5 48.5))
             'map-grids mgrids-fog
             'ally-buildings (append (list main-cc) main-refs-2 idle-rax-3 depots-3)
             'ally-units cur-scvs
             'mineral-patches mps-main)))
    (define rt-fog (make-live-bot-runtime #:race 'Terran))
    (define walk-wid #f)
    (define move-to-fog-emitted? #f)
    (define marines-trained-during-escrow 0)

    ;; A local site can require a long detour. Sample a final approach
    ;; across the 20 second timeout while the expansion is still in fog.
    (define first-builder #f)
    (for ([frame (in-sequences (in-range 5600 5704 4) (in-range 6040 6084 4))])
      (define cur-scvs
        (map (lambda (w)
               (if (and walk-wid (= (hash-ref w 'id 0) walk-wid))
                   (hash-set* w 'x (if (< frame 6040) 45.0 49.0) 'y 42.0 'order-ability-id 16)
                   w))
             scvs-22))
      (define r (fog-step rt-fog frame cur-scvs))
      (define wcmds (fairplay-step-result-wire-unit-commands (hash-ref r 'fairplay-step-result)))
      (for ([c (in-list wcmds)])
        (define aid (fairplay-unit-cmd-ability-id c))
        ;; Must NOT emit BUILD_COMMANDCENTER (318) while target cell is unexplored (`visibility == 0`)!
        (check-false (= aid 318) "Must not emit BUILD_COMMANDCENTER (318) into visibility == 0 fog")
        (when (and (= aid 16)
                   (<= (fairplay-dist2d (fairplay-unit-cmd-target-x c)
                                        (fairplay-unit-cmd-target-y c)
                                        59.5 48.5)
                       6.0))
          (set! move-to-fog-emitted? #t)
          (set! walk-wid (car (fairplay-unit-cmd-unit-tags c)))
          (unless first-builder (set! first-builder walk-wid)))
        (when (and walk-wid (= aid 560))
          (set! marines-trained-during-escrow
                (+ marines-trained-during-escrow (length (fairplay-unit-cmd-unit-tags c)))))))

    (check-true move-to-fog-emitted? "Expected MOVE (16) walk-to-reveal command toward unexplored expansion pad")
    ;; With 420M - 400M CC escrow = 20M (< 50M Marine cost!), ZERO Marines may steal the 400M CC escrow!
    (check-equal? marines-trained-during-escrow 0
                  "400M walking-builder escrow must prevent Marines (50M) from robbing the expansion")

    ;; Now reveal fog (`visibility := 2`) as builder approaches (54.0, 46.0) -> BUILD_COMMANDCENTER (318) fires!
    (set-box! fog-vis-box 2)
    (define build-cc-emitted? #f)
    (for ([frame (in-range 6084 6180 4)] #:unless build-cc-emitted?)
      (define cur-scvs
        (map (lambda (w)
               (if (and walk-wid (= (hash-ref w 'id 0) walk-wid))
                   (hash-set* w 'x 54.0 'y 46.0 'order-ability-id 16)
                   w))
             scvs-22))
      (define r (fog-step rt-fog frame cur-scvs))
      (for ([c (in-list (fairplay-step-result-wire-unit-commands (hash-ref r 'fairplay-step-result)))])
        (when (= (fairplay-unit-cmd-ability-id c) 318)
          (check-equal? (fairplay-unit-cmd-unit-tags c) (list first-builder)
                        "A slow approach must finish with the original SCV")
          (set! build-cc-emitted? #t))))
    (check-false (hash-has-key? (hash-ref (rt-l2-scratch rt-fog) 'v2-failed-builder-cd-ht) first-builder)
                 "An advancing SCV must not be recalled at 20 seconds")
    (check-true build-cc-emitted? "Expected BUILD_COMMANDCENTER (318) once fog at pad transitions to visible")

    ;; An accepted build can remain queued at home without a foundation.
    (define (check-stalled-order changed?)
      (define rt (make-live-bot-runtime #:race 'Terran))
      (define builder #f)
      (define walker #f)
      (define recalled #f)
      (for ([f (in-sequences (in-range 5600 5704 4) (in-range 6040 6372 4))])
        (set-box! fog-vis-box (if (< f 6084) 0 2))
        (define units
          (for/list ([w (in-list scvs-22)])
            (cond
              [(equal? builder (hash-ref w 'id))
               (hash-set* w 'order-ability-id 318
                          'order-target-x (if changed? 92.5 59.5) 'order-target-y 48.5)]
              [(equal? walker (hash-ref w 'id))
               (hash-set* w 'x (cond [(< f 6040) 45.0] [(< f 6084) 49.0] [else 54.0])
                          'y (if (< f 6084) 42.0 46.0) 'order-ability-id 16)]
              [else w])))
        (define result (fog-step rt f units))
        (for ([cmd (in-list (fairplay-step-result-wire-unit-commands
                             (hash-ref result 'fairplay-step-result)))])
          (define ids (fairplay-unit-cmd-unit-tags cmd))
          (case (fairplay-unit-cmd-ability-id cmd)
            [(318) (unless builder (set! builder (car ids)))]
            [(16) (when (< (abs (- (fairplay-unit-cmd-target-x cmd) 59.5)) 6.0)
                    (set! walker (car ids)))
                  (when (and (memv builder ids)
                             (< (fairplay-dist2d (fairplay-unit-cmd-target-x cmd)
                                                 (fairplay-unit-cmd-target-y cmd)
                                                 32.5 32.5)
                                3.0))
                    (set! recalled f))])))
      (check-not-false builder)
      (if changed?
          (check-false recalled "A new expansion order must keep its builder")
          (check-not-false recalled "The old order must be interrupted even inside the main")))
    (check-stalled-order #f)
    (check-stalled-order #t)

    ;; A stationary worker at the same local site must rotate to another
    ;; pad. Repeating the same destination can tie up the entire economy.
    (set-box! fog-vis-box 0)
    (define rt-stuck (make-live-bot-runtime #:race 'Terran))
    (define dispatches '())
    (for ([f (in-sequences (in-range 5600 5640 4) (in-range 6048 6152 4))])
      (define result (fog-step rt-stuck f scvs-22))
      (for ([cmd (in-list (fairplay-step-result-wire-unit-commands
                            (hash-ref result 'fairplay-step-result)))]
            #:when (memv (fairplay-unit-cmd-ability-id cmd) '(16 318)))
        (define x (fairplay-unit-cmd-target-x cmd))
        (define y (fairplay-unit-cmd-target-y cmd))
        (when (and (real? x) (real? y))
          (for ([pad (in-list '(59.5 92.5))]
                #:when (< (fairplay-dist2d x y pad 48.5) 2.0))
            (set! dispatches (cons (list f pad) dispatches))))))
    (check-true (for/or ([d (in-list dispatches)]) (= (second d) 59.5))
                (format "Initial local expansion missing: ~a" dispatches))
    (check-true (for/or ([d (in-list dispatches)]) (= (second d) 92.5))
                (format "Try the other expansion after a stall: ~a" dispatches))
    (check-false (for/or ([d (in-list dispatches)])
                   (and (> (first d) 6084) (= (second d) 59.5)))
                 "A failed pad stays unavailable during builder rotation")

    ;; The replacement builder must not walk straight through the same ambush.
    ;; Remove the actual SCV selected by the controller after its first MOVE.
    (define (lose-builder confirmed?)
      (define rt (make-live-bot-runtime #:race 'Terran))
      (define killed #f)
      (define death-frame #f)
      (define retried '())
      (define trained? #f)
      (define refusal #f)
      (for ([f (in-range 5600 6240 4)])
        (define alive (filter (lambda (w) (not (eqv? killed (hash-ref w 'id)))) scvs-22))
        (define r (fog-step rt f alive (if (and confirmed? (eqv? f death-frame)) (list killed) '())))
        (when (eqv? f death-frame)
          (set! refusal (hash-ref (rt-active-physical-refusals rt f) 'command-center #f)))
        (for ([c (in-list (fairplay-step-result-wire-unit-commands (hash-ref r 'fairplay-step-result)))])
          (define aid (fairplay-unit-cmd-ability-id c))
          (when (and killed (< (- f death-frame) (SC2-SECONDS->FRAMES 20.0)) (= aid 560))
            (set! trained? #t))
          (define x (fairplay-unit-cmd-target-x c))
          (define y (fairplay-unit-cmd-target-y c))
          (when (and (memv aid '(16 318)) (real? x) (real? y)
                     (or (< (fairplay-dist2d x y 59.5 48.5) 2.0)
                         (< (fairplay-dist2d x y 92.5 48.5) 2.0)))
            (cond
              [killed (set! retried (cons (list (- f death-frame) x) retried))]
              [else
               (set! killed (car (fairplay-unit-cmd-unit-tags c)))
               (set! death-frame (+ f 4))]))))
      (check-not-false killed)
      (cond
        [confirmed?
         (check-equal? (and refusal (car refusal)) 'expansion-builder-killed)
         (check-true trained? "Release the dead SCV's walking escrow for Marines")
         (check-not-equal? retried '() "Resume expansion after the short pause")
         (for ([retry (in-list retried)])
           (check-true (>= (car retry) (SC2-SECONDS->FRAMES 20.0)))
           (check-= (second retry) 92.5 2.0 "Use the other pad after a confirmed loss"))]
        [else
         (check-false refusal)
         (check-true (for/or ([retry (in-list retried)]) (< (car retry) (SC2-SECONDS->FRAMES 20.0)))
                     "An absent unit alone does not confirm a dangerous route")]))
    (lose-builder #t)
    (lose-builder #f)

    ;; A distant third can look like a proxy. The opening times out on
    ;; the first observation. Keep the SCV assigned while it walks in fog.
    (let ()
      (define rt (make-live-bot-runtime #:race 'Terran #:cheese-mode? #t
                                        #:cheese-profile 'tvz-reaper-fe-hellion-banshee))
      (define nat (hash-set* main-cc 'id 12002 'x 59.5 'y 48.5))
      (define miners
        (append scvs-22
                (for/list ([w (in-list scvs-22)])
                  (hash-set* w 'id (+ 2000 (hash-ref w 'id)) 'x 57.0
                             'y (+ 16 (hash-ref w 'y)) 'order-target-id 14901))))
      (define patches
        (append mps-main
                (for/list ([m (in-list mps-main)])
                  (hash-set* m 'id (+ 2000 (hash-ref m 'id)) 'x 53.0 'y (+ 16 (hash-ref m 'y))))))
      (define grids (hash-set mgrids-fog 'visibility-ref (lambda (x y) (if (> y 55) 0 2))))
      (define sent (mutable-seteqv))
      (for ([f (in-range 15904 16064 4)])
        (define obs
          (hash 'frame f 'race 'Terran 'enemy-race 'Zerg 'minerals 449 'gas 0
                'supply-used 44 'supply-cap 75 'mineral-harvesters 41 'gas-harvesters 3
                'researched-upgrades '(stimpack combat-shield)
                'base-x 32.5 'base-y 32.5 'natural-x 59.5 'natural-y 48.5
                'third-x 30.5 'third-y 78.5 'enemy-x 128.5 'enemy-y 128.5
                'expansion-candidates '((30.5 . 78.5))
                'map-grids grids 'ally-buildings (append (list main-cc nat) main-refs-2 idle-rax-3 depots-3)
                'ally-units (for/list ([w (in-list miners)])
                              (if (set-member? sent (hash-ref w 'id))
                                  (hash-set* w 'x 43.0 'y 40.0 'order-ability-id 16)
                                  w))
                'mineral-patches patches))
        (define step (hash-ref (step-live-bot-runtime! rt obs) 'fairplay-step-result))
        (for ([c (in-list (fairplay-step-result-wire-unit-commands step))]
              #:when (memv (fairplay-unit-cmd-ability-id c) '(16 318)))
          (when (< (fairplay-dist2d (fairplay-unit-cmd-target-x c)
                                    (fairplay-unit-cmd-target-y c) 30.5 78.5) 2.0)
            (for ([id (in-list (fairplay-unit-cmd-unit-tags c))]) (set-add! sent id)))))
      (check-equal? (rt-cheese-phase rt) 'fallback)
      (check-equal? (set-count sent) 1 "Keep one live builder on the third after fallback"))

    ;; 2. Halted incomplete Terran CC (`'halted #t`, `build-progress 0.55`) automatically dispatches
    ;;    nearest free safe SCV via SMART (1) targeting `b.id`!
    (define rt-halt (make-live-bot-runtime #:race 'Terran))
    (define halted-cc
      (hash 'id 12555 'type 'command-center 'x 36.5 'y 34.5 'hp 850 'max-hp 1500 'hp-pct 0.57
            'build-progress 0.55 'halted #t 'rally-targets '()))
    (define smart-resume-emitted? #f)
    (for ([frame (in-range 1000 1080 4)] #:unless smart-resume-emitted?)
      (define r-h
        (step-live-bot-runtime!
         rt-halt
         (hash 'frame frame
               'race 'Terran
               'enemy-race 'Protoss
               'minerals 100
               'gas 0
               'supply-used 18
               'supply-cap 39
               'mineral-harvesters 18
               'gas-harvesters 0
               'base-x 32.5 'base-y 32.5
               'natural-x 60.5 'natural-y 48.5
               'ally-buildings (append (list main-cc halted-cc) depots-3)
               'ally-units scvs-22
               'mineral-patches mps-main)))
      (for ([c (in-list (fairplay-step-result-wire-unit-commands (hash-ref r-h 'fairplay-step-result)))])
        (when (and (= (fairplay-unit-cmd-ability-id c) 1)
                   (eq? (fairplay-unit-cmd-target-kind c) 'unit)
                   (= (fairplay-unit-cmd-target-unit-tag c) 12555))
          (set! smart-resume-emitted? #t))))
    (check-true smart-resume-emitted? "Expected SMART (1) targeting halted CC 12555 to auto-resume construction"))

  ;; ===========================================================================
  ;; 27. Wave 27: Single-Source Forward/Proxy Lifecycle & Continuous Opening Viability
  ;; ===========================================================================
  (test-case "Wave 27: in-progress proxy buildings set proxy-built-any? and avoid 95s false abort while 0-proxy deadlocks abort cleanly"
    (define home-xy '(32.5 . 32.5))
    (define nat-xy '(60.5 . 48.5))
    (define pxy '(92.0 . 92.0))
    ;; Spatial predicate checks across proxy cluster, off-axis forward proxy, home/nat, and tumors
    (check-true (ally-forward-or-proxy-structure?
                 (hash 'id 1 'type 'barracks 'x 95.0 'y 76.0 'build-progress 0.35)
                 home-xy nat-xy pxy))
    (check-true (ally-forward-or-proxy-structure?
                 (hash 'id 2 'type 'pylon 'x 36.0 'y 86.0 'build-progress 0.25)
                 home-xy nat-xy pxy))
    (check-false (ally-forward-or-proxy-structure?
                  (hash 'id 3 'type 'supply-depot 'x 36.5 'y 35.5 'build-progress 1.0)
                  home-xy nat-xy pxy))
    (check-false (ally-forward-or-proxy-structure?
                  (hash 'id 4 'type 'bunker 'x 62.0 'y 50.0 'build-progress 1.0)
                  home-xy nat-xy pxy))
    (check-false (ally-forward-or-proxy-structure?
                  (hash 'id 5 'type 'creep-tumor-burrowed 'x 90.0 'y 90.0 'build-progress 1.0)
                  home-xy nat-xy pxy))

    (define main-cc
      (hash 'id 21001 'type 'command-center 'x 32.5 'y 32.5 'hp 1500 'max-hp 1500 'build-progress 1.0))
    (define main-depot
      (hash 'id 21002 'type 'supply-depot 'x 37.0 'y 34.0 'hp 400 'max-hp 400 'build-progress 1.0))
    (define scvs-16
      (for/list ([i (in-range 16)])
        (hash 'id (+ 21100 i) 'type 'scv 'x (+ 30.0 (* 0.3 i)) 'y 31.0
              'hp 45 'max-hp 45 'order-ability-id 295 'order-target-id 21901)))
    (define mps-main
      (for/list ([i (in-range 8)])
        (hash 'id (+ 21901 i) 'type 'mineral-field 'x (+ 26.5 (* 1.0 i)) 'y 29.5 'mineral-contents 1500)))

    ;; (a) In-progress proxy Barracks placed at 62.0s (frame 1388, build-progress 0.35)
    ;;     sets proxy-built-any? = #t, persists proxy-xy, and NEVER aborts at 95.0s..105.0s!
    (define rt-prax (make-live-bot-runtime #:race 'Terran))
    (set-rt-cheese-mode?! rt-prax #t)
    (set-rt-cheese-profile! rt-prax 'tvp-proxy-2rax-marauder)
    (define inprog-rax-62s
      (hash 'id 21501 'type 'barracks 'x 95.0 'y 76.0 'hp 420 'max-hp 1000 'build-progress 0.35))
    (step-live-bot-runtime!
     rt-prax
     (hash 'frame 1388 ; 62.0s
           'race 'Terran 'enemy-race 'Protoss
           'minerals 160 'gas 40 'supply-used 16 'supply-cap 23
           'base-x 32.5 'base-y 32.5 'natural-x 60.5 'natural-y 48.5 'enemy-x 128.5 'enemy-y 128.5
           'ally-buildings (list main-cc main-depot inprog-rax-62s)
           'ally-units scvs-16
           'mineral-patches mps-main))
    (check-true (hash-ref (rt-cheese-state rt-prax) 'proxy-built-any? #f)
                "In-progress proxy Barracks at 62s must set proxy-built-any? = #t")
    (check-true (pair? (rt-cheese-proxy-xy rt-prax))
                "Proxy coordinate must be stored onto rt-cheese-state")
    (check-true (>= (rt-cheese-opening-viability rt-prax) 0.68)
                "Placed in-progress proxy Barracks must keep high opening-viability")

    (for ([f (in-list '(2128 2150 2352))]) ; 95.0s, 96.0s, 105.0s (still constructing -> 107.7s)
      (step-live-bot-runtime!
       rt-prax
       (hash 'frame f
             'race 'Terran 'enemy-race 'Protoss
             'minerals 180 'gas 60 'supply-used 17 'supply-cap 23
             'base-x 32.5 'base-y 32.5 'natural-x 60.5 'natural-y 48.5 'enemy-x 128.5 'enemy-y 128.5
             'ally-buildings (list main-cc main-depot)
             'in-progress-buildings (list (hash-set inprog-rax-62s 'build-progress 0.72))
             'ally-units scvs-16
             'mineral-patches mps-main))
      (check-true (cheese-mode-active? rt-prax)
                  (format "In-progress proxy Barracks in in-progress-buildings must NOT abort at frame ~a" f))
      (check-false (eq? (rt-cheese-phase rt-prax) 'fallback)))

    ;; (b) Protoss in-progress proxy Pylon placed at 57s..96s (pvt-proxy-4gate-zealot-stalker)
    (define rt-ppyl (make-live-bot-runtime #:race 'Protoss))
    (set-rt-cheese-mode?! rt-ppyl #t)
    (set-rt-cheese-profile! rt-ppyl 'pvt-proxy-4gate-zealot-stalker)
    (define main-nex
      (hash 'id 22001 'type 'nexus 'x 32.5 'y 32.5 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0))
    (define probes-16
      (for/list ([i (in-range 16)])
        (hash 'id (+ 22100 i) 'type 'probe 'x (+ 30.0 (* 0.3 i)) 'y 31.0
              'hp 20 'max-hp 20 'shield 20 'max-shield 20 'order-ability-id 298 'order-target-id 21901)))
    (define inprog-pylon
      (hash 'id 22501 'type 'pylon 'x 36.0 'y 86.0 'hp 120 'max-hp 200 'shield 120 'max-shield 200 'build-progress 0.35))
    (step-live-bot-runtime!
     rt-ppyl
     (hash 'frame 2150 ; 96.0s
           'race 'Protoss 'enemy-race 'Terran
           'minerals 200 'gas 50 'supply-used 18 'supply-cap 23
           'base-x 32.5 'base-y 32.5 'natural-x 60.5 'natural-y 48.5 'enemy-x 128.5 'enemy-y 128.5
           'ally-buildings (list main-nex)
           'in-progress-buildings (list inprog-pylon)
           'ally-units probes-16
           'mineral-patches mps-main))
    (check-true (hash-ref (rt-cheese-state rt-ppyl) 'proxy-built-any? #f))
    (check-true (cheese-mode-active? rt-ppyl) "Forward proxy Pylon must prevent 95s abort")

    ;; (c) Active BUILD_BARRACKS (321) order on site at 96.0s with 0 placed foundations does NOT abort
    (define rt-constructing (make-live-bot-runtime #:race 'Terran))
    (set-rt-cheese-mode?! rt-constructing #t)
    (set-rt-cheese-profile! rt-constructing 'tvp-proxy-2rax-marauder)
    (define proxy-scv-building
      (hash 'id 21199 'type 'scv 'x 94.5 'y 75.5 'hp 45 'max-hp 45
            'order-ability-id 321 'order-target-x 95.0 'order-target-y 76.0))
    (step-live-bot-runtime!
     rt-constructing
     (hash 'frame 2150 ; 96.0s
           'race 'Terran 'enemy-race 'Protoss
           'minerals 150 'gas 0 'supply-used 17 'supply-cap 23
           'base-x 32.5 'base-y 32.5 'natural-x 60.5 'natural-y 48.5 'enemy-x 128.5 'enemy-y 128.5
           'ally-buildings (list main-cc main-depot)
           'ally-units (cons proxy-scv-building scvs-16)
           'mineral-patches mps-main))
    (check-true (cheese-mode-active? rt-constructing)
                "Active BUILD_BARRACKS worker on proxy site must prevent abort at 96.0s")

    ;; (d) Zero proxy buildings AND zero active BUILD_* builders at 96.0s DOES abort cleanly to 'fallback
    (define rt-deadlock (make-live-bot-runtime #:race 'Terran))
    (set-rt-cheese-mode?! rt-deadlock #t)
    (set-rt-cheese-profile! rt-deadlock 'tvp-proxy-2rax-marauder)
    (step-live-bot-runtime!
     rt-deadlock
     (hash 'frame 2150 ; 96.0s
           'race 'Terran 'enemy-race 'Protoss
           'minerals 350 'gas 0 'supply-used 16 'supply-cap 23
           'base-x 32.5 'base-y 32.5 'natural-x 60.5 'natural-y 48.5 'enemy-x 128.5 'enemy-y 128.5
           'ally-buildings (list main-cc main-depot)
           'ally-units scvs-16
           'mineral-patches mps-main))
    (check-true (< (rt-cheese-opening-viability rt-deadlock) 0.22)
                "Zero proxy structures and zero active builders at 96.0s must drop opening-viability < 0.22")
    (check-false (cheese-mode-active? rt-deadlock))
    (check-equal? (rt-cheese-phase rt-deadlock) 'fallback)

    ;; (e) Late-dispatch proxy playbook (pvt-proxy-stargate-voidray, dispatch 65s) stays viable at 96.0s
    (define rt-late-sg (make-live-bot-runtime #:race 'Protoss))
    (set-rt-cheese-mode?! rt-late-sg #t)
    (set-rt-cheese-profile! rt-late-sg 'pvt-proxy-stargate-voidray)
    (step-live-bot-runtime!
     rt-late-sg
     (hash 'frame 2150 ; 96.0s
           'race 'Protoss 'enemy-race 'Terran
           'minerals 180 'gas 150 'supply-used 22 'supply-cap 31
           'base-x 32.5 'base-y 32.5 'natural-x 60.5 'natural-y 48.5 'enemy-x 128.5 'enemy-y 128.5
           'ally-buildings (list main-nex)
           'ally-units probes-16
           'mineral-patches mps-main))
    (check-true (cheese-mode-active? rt-late-sg)
                "65s-dispatch proxy Stargate must remain viable at 96.0s during cross-map walk"))

  ;; ===========================================================================
  ;; 28. Wave 27: Non-Depleted Geyser Accounting & Late-Game Gas Transfer (18:00)
  ;; ===========================================================================
  (test-case "Wave 27: depleted Refineries/Assimilators at 18:00 are excluded from ready-geysers so replacement geysers build and workers evacuate"
    ;; Terran 18:00 (frame 24192): 4 Orbitals (Main, Nat, 3rd, 4th), 4 depleted Refineries on Main/Nat
    ;; (vespene-contents = 0), and 4 open live Vespene Geysers (vespene-contents = 2250) on 3rd/4th bases.
    (define rt-gas-t (make-live-bot-runtime #:race 'Terran))
    (define ocs-4
      (list (hash 'id 30001 'type 'orbital-command 'x 32.5 'y 32.5 'hp 1500 'max-hp 1500 'build-progress 1.0 'energy 60.0)
            (hash 'id 30002 'type 'orbital-command 'x 60.5 'y 48.5 'hp 1500 'max-hp 1500 'build-progress 1.0 'energy 60.0)
            (hash 'id 30003 'type 'orbital-command 'x 92.5 'y 48.5 'hp 1500 'max-hp 1500 'build-progress 1.0 'energy 60.0)
            (hash 'id 30004 'type 'orbital-command 'x 92.5 'y 82.5 'hp 1500 'max-hp 1500 'build-progress 1.0 'energy 60.0)))
    (define depleted-refs-4
      (list (hash 'id 30101 'type 'refinery 'x 35.5 'y 28.5 'hp 500 'max-hp 500 'build-progress 1.0
                  'vespene-contents 0 'assigned-harvesters 3 'ideal-harvesters 0)
            (hash 'id 30102 'type 'refinery 'x 28.5 'y 35.5 'hp 500 'max-hp 500 'build-progress 1.0
                  'vespene-contents 0 'assigned-harvesters 3 'ideal-harvesters 0)
            (hash 'id 30103 'type 'refinery 'x 63.5 'y 44.5 'hp 500 'max-hp 500 'build-progress 1.0
                  'vespene-contents 0 'assigned-harvesters 3 'ideal-harvesters 0)
            (hash 'id 30104 'type 'refinery 'x 56.5 'y 51.5 'hp 500 'max-hp 500 'build-progress 1.0
                  'vespene-contents 0 'assigned-harvesters 3 'ideal-harvesters 0)))
    (define tech-bldgs-t
      (list (hash 'id 30201 'type 'barracks 'x 38.5 'y 36.5 'hp 1000 'max-hp 1000 'build-progress 1.0 'add-on-tag 30211)
            (hash 'id 30211 'type 'barracks-techlab 'x 41.0 'y 36.0 'hp 400 'max-hp 400 'build-progress 1.0)
            (hash 'id 30202 'type 'factory 'x 38.5 'y 41.5 'hp 1250 'max-hp 1250 'build-progress 1.0 'add-on-tag 30212)
            (hash 'id 30212 'type 'factory-techlab 'x 41.0 'y 41.0 'hp 400 'max-hp 400 'build-progress 1.0)
            (hash 'id 30203 'type 'starport 'x 44.5 'y 36.5 'hp 1300 'max-hp 1300 'build-progress 1.0 'add-on-tag 30213)
            (hash 'id 30213 'type 'starport-reactor 'x 47.0 'y 36.0 'hp 400 'max-hp 400 'build-progress 1.0)))
    (define geysers-all
      (list (hash 'id 30801 'type 'vespene-geyser 'x 35.5 'y 28.5 'vespene-contents 0)
            (hash 'id 30802 'type 'vespene-geyser 'x 28.5 'y 35.5 'vespene-contents 0)
            (hash 'id 30803 'type 'vespene-geyser 'x 63.5 'y 44.5 'vespene-contents 0)
            (hash 'id 30804 'type 'vespene-geyser 'x 56.5 'y 51.5 'vespene-contents 0)
            (hash 'id 30901 'type 'vespene-geyser 'x 95.5 'y 44.5 'vespene-contents 2250)
            (hash 'id 30902 'type 'vespene-geyser 'x 88.5 'y 51.5 'vespene-contents 2250)
            (hash 'id 30903 'type 'vespene-geyser 'x 95.5 'y 78.5 'vespene-contents 2250)
            (hash 'id 30904 'type 'vespene-geyser 'x 88.5 'y 85.5 'vespene-contents 2250)))
    (define mps-exp
      (append
       (for/list ([i (in-range 8)])
         (hash 'id (+ 30701 i) 'type 'mineral-field 'x (+ 88.5 (* 1.0 i)) 'y 45.5 'mineral-contents 1500))
       (for/list ([i (in-range 8)])
         (hash 'id (+ 30721 i) 'type 'mineral-field 'x (+ 88.5 (* 1.0 i)) 'y 79.5 'mineral-contents 1500))))
    (define min-tag-set (for/seteqv ([m (in-list mps-exp)]) (hash-ref m 'id 0)))
    (define depleted-ref-tag-set (list->seteqv '(30101 30102 30103 30104)))
    (define open-exp-geyser-set (list->seteqv '(30901 30902 30903 30904)))
    ;; 6 SCVs stuck targeting depleted Refineries + 38 SCVs mining expansion minerals
    (define scvs-stuck-gas
      (list (hash 'id 30501 'type 'scv 'x 35.0 'y 29.0 'hp 45 'max-hp 45 'order-ability-id 295 'order-target-id 30101)
            (hash 'id 30502 'type 'scv 'x 35.4 'y 29.0 'hp 45 'max-hp 45 'order-ability-id 295 'order-target-id 30101)
            (hash 'id 30503 'type 'scv 'x 35.8 'y 29.0 'hp 45 'max-hp 45 'order-ability-id 295 'order-target-id 30101)
            (hash 'id 30504 'type 'scv 'x 63.0 'y 45.0 'hp 45 'max-hp 45 'order-ability-id 295 'order-target-id 30103)
            (hash 'id 30505 'type 'scv 'x 63.4 'y 45.0 'hp 45 'max-hp 45 'order-ability-id 295 'order-target-id 30103)
            (hash 'id 30506 'type 'scv 'x 63.8 'y 45.0 'hp 45 'max-hp 45 'order-ability-id 295 'order-target-id 30103)))
    (define scvs-exp-min
      (for/list ([i (in-range 38)])
        (define mp-id (+ (if (< i 20) 30701 30721) (modulo i 8)))
        (hash 'id (+ 30510 i) 'type 'scv
              'x (if (< i 20) (+ 90.0 (* 0.2 i)) (+ 90.0 (* 0.2 (- i 20))))
              'y (if (< i 20) 47.0 81.0)
              'hp 45 'max-hp 45 'order-ability-id 295 'order-target-id mp-id)))

    (define built-replacement-refinery? #f)
    (define evacuated-depleted-scvs? #f)
    (define sent-to-depleted-refinery? #f)
    (for ([f (in-range 24192 24296 4)])
      (define r-t
        (step-live-bot-runtime!
         rt-gas-t
         (hash 'frame f
               'race 'Terran 'enemy-race 'Protoss
               'minerals 1800 'gas 20
               'supply-used 90 'supply-cap 150
               'researched-upgrades '(stimpack combat-shield)
               'base-x 32.5 'base-y 32.5 'natural-x 60.5 'natural-y 48.5
               'third-x 92.5 'third-y 48.5 'enemy-x 140.5 'enemy-y 140.5
               'ally-buildings (append ocs-4 depleted-refs-4 tech-bldgs-t)
               'ally-units (append scvs-stuck-gas scvs-exp-min)
               'mineral-patches mps-exp
               'geysers geysers-all)))
      (for ([c (in-list (fairplay-step-result-wire-unit-commands (hash-ref r-t 'fairplay-step-result)))])
        (define aid (fairplay-unit-cmd-ability-id c))
        (define ttag (fairplay-unit-cmd-target-unit-tag c))
        (when (and (= aid 320) (set-member? open-exp-geyser-set ttag)) ; 320 = BUILD_REFINERY
          (set! built-replacement-refinery? #t))
        (when (and (= aid 3666) (set-member? depleted-ref-tag-set ttag))
          (set! sent-to-depleted-refinery? #t))
        (when (and (= aid 3666)
                   (set-member? min-tag-set ttag)
                   (ormap (lambda (wt) (<= 30501 wt 30506)) (fairplay-unit-cmd-unit-tags c)))
          (set! evacuated-depleted-scvs? #t))))
    (check-true built-replacement-refinery?
                "Depleted Refineries at 18:00 must be excluded from ready-geysers so BUILD_REFINERY (320) fires on 3rd/4th base")
    (check-true evacuated-depleted-scvs?
                "SCVs lingering on depleted Refineries must evacuate to active expansion mineral patches")
    (check-false sent-to-depleted-refinery?
                 "Must NEVER send HARVEST_GATHER onto a depleted (vespene-contents = 0) Refinery")

    ;; Protoss 18:00: depleted Main Assimilator (31101, vespene = 0) + newly completed 3rd-base
    ;; Assimilator (31105, vespene = 2250, assigned = 0) + open 3rd-base geyser (30902):
    ;; Probes on 31101 transfer directly to live Assimilator 31105 AND BUILD_ASSIMILATOR (882) builds on 30902!
    (define rt-gas-p (make-live-bot-runtime #:race 'Protoss))
    (define nexuses-3
      (list (hash 'id 31001 'type 'nexus 'x 32.5 'y 32.5 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0)
            (hash 'id 31002 'type 'nexus 'x 60.5 'y 48.5 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0)
            (hash 'id 31003 'type 'nexus 'x 92.5 'y 48.5 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0)))
    (define assim-bldgs
      (list (hash 'id 31101 'type 'assimilator 'x 35.5 'y 28.5 'hp 450 'max-hp 450 'shield 450 'max-shield 450
                  'build-progress 1.0 'vespene-contents 0 'assigned-harvesters 3 'ideal-harvesters 3)
            (hash 'id 31105 'type 'assimilator 'x 95.5 'y 44.5 'hp 450 'max-hp 450 'shield 450 'max-shield 450
                  'build-progress 1.0 'vespene-contents 2250 'assigned-harvesters 0 'ideal-harvesters 3)
            (hash 'id 31201 'type 'pylon 'x 38.5 'y 35.5 'hp 200 'max-hp 200 'shield 200 'max-shield 200 'build-progress 1.0)
            (hash 'id 31205 'type 'gateway 'x 38.5 'y 39.5 'hp 500 'max-hp 500 'shield 500 'max-shield 500 'build-progress 1.0)
            (hash 'id 31202 'type 'cybernetics-core 'x 41.5 'y 35.5 'hp 550 'max-hp 550 'shield 550 'max-shield 550 'build-progress 1.0)
            (hash 'id 31203 'type 'robotics-facility 'x 41.5 'y 39.5 'hp 450 'max-hp 450 'shield 450 'max-shield 450 'build-progress 1.0)
            (hash 'id 31204 'type 'stargate 'x 45.5 'y 39.5 'hp 600 'max-hp 600 'shield 600 'max-shield 600 'build-progress 1.0)))
    (define probes-all
      (append
       (for/list ([i (in-range 3)])
         (hash 'id (+ 31501 i) 'type 'probe 'x (+ 35.0 (* 0.3 i)) 'y 29.0
               'hp 20 'max-hp 20 'shield 20 'max-shield 20 'order-ability-id 298 'order-target-id 31101))
       (for/list ([i (in-range 34)])
         (hash 'id (+ 31510 i) 'type 'probe 'x (+ 90.0 (* 0.2 i)) 'y 47.0
               'hp 20 'max-hp 20 'shield 20 'max-shield 20 'order-ability-id 298 'order-target-id (+ 30701 (modulo i 8))))))
    (define built-replacement-assim? #f)
    (define staffed-live-assim? #f)
    (for ([f (in-range 24192 24296 4)])
      (define r-p
        (step-live-bot-runtime!
         rt-gas-p
         (hash 'frame f
               'race 'Protoss 'enemy-race 'Zerg
               'minerals 1600 'gas 25
               'supply-used 84 'supply-cap 140
               'base-x 32.5 'base-y 32.5 'natural-x 60.5 'natural-y 48.5
               'third-x 92.5 'third-y 48.5 'enemy-x 140.5 'enemy-y 140.5
               'ally-buildings (append nexuses-3 assim-bldgs)
               'ally-units probes-all
               'mineral-patches (take mps-exp 8)
               'geysers (take geysers-all 6))))
      (for ([c (in-list (fairplay-step-result-wire-unit-commands (hash-ref r-p 'fairplay-step-result)))])
        (define aid (fairplay-unit-cmd-ability-id c))
        (define ttag (fairplay-unit-cmd-target-unit-tag c))
        (when (and (= aid 882) (= ttag 30902)) ; 882 = BUILD_ASSIMILATOR on open 3rd-base geyser
          (set! built-replacement-assim? #t))
        (when (and (= aid 3666) (= ttag 31105)) ; HARVEST_GATHER onto live 3rd-base Assimilator
          (set! staffed-live-assim? #t))))
    (check-true built-replacement-assim? "Expected BUILD_ASSIMILATOR (882) on open 3rd-base geyser 30902")
    (check-true staffed-live-assim? "Expected HARVEST_GATHER (3666) staffing live replacement Assimilator 31105"))

  ;; ===========================================================================
  ;; 29. Wave 28: Race-Appropriate Scout Role & Steal-Proof Builder Ownership
  ;; ===========================================================================
  (test-case "Wave 28: macro Zerg skips 00:30 Drone worker scout while Protoss/Terran leased scout is steal-proof against pick-builder-worker"
    (define mps-8
      (for/list ([i (in-range 8)])
        (hash 'id (+ 40901 i) 'type 'mineral-field 'x (+ 26.5 (* 1.0 i)) 'y 29.5 'mineral-contents 1500)))

    ;; (a) Macro Zerg (`not cheese?`): Overlord #1 holds opening scout role -> 0 Drone worker scout at 00:30..00:40!
    (define rt-z-macro (make-live-bot-runtime #:race 'Zerg))
    (define drones-16
      (for/list ([i (in-range 16)])
        (hash 'id (+ 40101 i) 'type 'drone 'x (+ 30.0 (* 0.3 i)) 'y 31.0
              'hp 40 'max-hp 40 'order-ability-id 1183 'order-target-id 40901)))
    (define ov-1 (hash 'id 40201 'type 'overlord 'x 40.0 'y 40.0 'hp 200 'max-hp 200 'flying? #t))
    (for ([f (in-list '(672 720 784 896))])
      (step-live-bot-runtime!
       rt-z-macro
       (hash 'frame f
             'race 'Zerg 'enemy-race 'Terran
             'minerals 200 'gas 0 'supply-used 16 'supply-cap 22
             'base-x 32.5 'base-y 32.5 'natural-x 60.5 'natural-y 48.5
             'enemy-x 140.5 'enemy-y 140.5 'enemy-natural-x 112.5 'enemy-natural-y 124.5
             'ally-buildings (list (hash 'id 40001 'type 'hatchery 'x 32.5 'y 32.5 'hp 1500 'max-hp 1500 'build-progress 1.0))
             'ally-units (cons ov-1 drones-16)
             'mineral-patches mps-8)))
    (check-false (hash-ref (rt-scout-state rt-z-macro) 'v2-scout-worker-id #f)
                 "Macro Zerg must NEVER lease a 00:30 Drone worker scout (Overlord #1 scouts)")

    ;; (b) Protoss dispatches opening Probe scout at frame 672 and NEVER steals it for subsequent BUILD_* orders!
    (define rt-p-scout (make-live-bot-runtime #:race 'Protoss))
    ;; Put Probe 41101 closest to natural/enemy so it is selected as `'v2-scout-worker-id` at frame 672
    (define probes-16
      (cons (hash 'id 41101 'type 'probe 'x 37.5 'y 35.5
                  'hp 20 'max-hp 20 'shield 20 'max-shield 20 'order-ability-id 298 'order-target-id 40901)
            (for/list ([i (in-range 1 16)])
              (hash 'id (+ 41101 i) 'type 'probe 'x (+ 28.0 (* 0.25 i)) 'y 30.5
                    'hp 20 'max-hp 20 'shield 20 'max-shield 20 'order-ability-id 298 'order-target-id 40901))))
    (define r-disp
      (step-live-bot-runtime!
       rt-p-scout
       (hash 'frame 672
             'race 'Protoss 'enemy-race 'Terran
             'minerals 60 'gas 0 'supply-used 16 'supply-cap 23
             'base-x 32.5 'base-y 32.5 'natural-x 60.5 'natural-y 48.5
             'enemy-x 140.5 'enemy-y 140.5 'enemy-natural-x 112.5 'enemy-natural-y 124.5
             'ally-buildings (list (hash 'id 41001 'type 'nexus 'x 32.5 'y 32.5 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0)
                                   (hash 'id 41002 'type 'pylon 'x 36.0 'y 35.0 'hp 200 'max-hp 200 'shield 200 'max-shield 200 'build-progress 1.0))
             'ally-units probes-16
             'mineral-patches mps-8)))
    (define swid (hash-ref (rt-scout-state rt-p-scout) 'v2-scout-worker-id #f))
    (check-equal? swid 41101 "Expected Probe 41101 leased as opening worker scout")
    (check-equal? (hash-ref (rt-scout-state rt-p-scout) 'v2-scout-phase #f) 'to-enemy-nat)

    ;; Now at frame 700..724 give Protoss 350 minerals so macro engine issues BUILD_GATEWAY (883) / BUILD_NEXUS (880)
    ;; while leased scout 41101 is STILL right next to Pylon (36.5, 35.5) (closest worker to build site!).
    ;; `pick-builder-worker` MUST exclude `41101` and pick a home Probe `41102..41116`!
    (define build-actor-tags '())
    (for ([f (in-range 700 728 4)])
      (define r-b
        (step-live-bot-runtime!
         rt-p-scout
         (hash 'frame f
               'race 'Protoss 'enemy-race 'Terran
               'minerals 350 'gas 0 'supply-used 16 'supply-cap 23
               'base-x 32.5 'base-y 32.5 'natural-x 60.5 'natural-y 48.5
               'enemy-x 140.5 'enemy-y 140.5 'enemy-natural-x 112.5 'enemy-natural-y 124.5
               'ally-buildings (list (hash 'id 41001 'type 'nexus 'x 32.5 'y 32.5 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0)
                                     (hash 'id 41002 'type 'pylon 'x 36.0 'y 35.0 'hp 200 'max-hp 200 'shield 200 'max-shield 200 'build-progress 1.0))
               'ally-units (cons (hash 'id 41101 'type 'probe 'x 36.5 'y 35.5
                                       'hp 20 'max-hp 20 'shield 20 'max-shield 20 'order-ability-id 16
                                       'order-target-x 112.5 'order-target-y 124.5)
                                 (cdr probes-16))
               'mineral-patches mps-8)))
      (for ([c (in-list (fairplay-step-result-wire-unit-commands (hash-ref r-b 'fairplay-step-result)))])
        (when (memv (fairplay-unit-cmd-ability-id c) '(880 881 882 883 884))
          (set! build-actor-tags (append build-actor-tags (fairplay-unit-cmd-unit-tags c))))))
    (check-true (pair? build-actor-tags) "Expected macro BUILD_* command emitted")
    (check-false (memv 41101 build-actor-tags)
                 "pick-builder-worker must NEVER steal leased scout 41101 for a structure build"))

  ;; ===========================================================================
  ;; 30. Wave 28: Monotonic 8.5t Perimeter Orbit, 3 Return Triggers & Safe <=14t Handback
  ;; ===========================================================================
  (test-case "Wave 28: scout advances monotonically through enemy nat -> 8.5t clearance orbit -> returning-home -> <=14.0t release with 0 FP-4 drops"
    (define mps-8
      (for/list ([i (in-range 8)])
        (hash 'id (+ 42901 i) 'type 'mineral-field 'x (+ 26.5 (* 1.0 i)) 'y 29.5 'mineral-contents 1500)))
    (define home-nex
      (hash 'id 42001 'type 'nexus 'x 32.5 'y 32.5 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0))
    (define home-pyl
      (hash 'id 42002 'type 'pylon 'x 36.0 'y 35.0 'hp 200 'max-hp 200 'shield 200 'max-shield 200 'build-progress 1.0))
    (define home-probes-15
      (for/list ([i (in-range 15)])
        (hash 'id (+ 42102 i) 'type 'probe 'x (+ 29.0 (* 0.25 i)) 'y 30.5
              'hp 20 'max-hp 20 'shield 20 'max-shield 20 'order-ability-id 298 'order-target-id 42901)))
    (define enemy-nex
      (hash 'id 49001 'type 'nexus 'x 140.5 'y 140.5 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0))

    (define rt-orb (make-live-bot-runtime #:race 'Protoss))
    (define (step-scout-at! frame sx sy #:hp [hp 20] #:sh [sh 20] #:see-main? [see-main? #f])
      (define sw (hash 'id 42101 'type 'probe 'x sx 'y sy
                       'hp hp 'max-hp 20 'shield sh 'max-shield 20
                       'order-ability-id 0))
      (step-live-bot-runtime!
       rt-orb
       (hash 'frame frame
             'race 'Protoss 'enemy-race 'Protoss
             'minerals 80 'gas 0 'supply-used 16 'supply-cap 23
             'base-x 32.5 'base-y 32.5 'natural-x 60.5 'natural-y 48.5
             'enemy-x 140.5 'enemy-y 140.5 'enemy-natural-x 112.5 'enemy-natural-y 124.5
             'ally-buildings (list home-nex home-pyl)
             'ally-units (cons sw home-probes-15)
             'enemy-buildings (if see-main? (list enemy-nex) '())
             'mineral-patches mps-8)))

    ;; 1. Dispatch at frame 672 -> 'to-enemy-nat
    (step-scout-at! 672 37.5 35.5)
    (check-equal? (hash-ref (rt-scout-state rt-orb) 'v2-scout-worker-id #f) 42101)
    (check-equal? (hash-ref (rt-scout-state rt-orb) 'v2-scout-phase #f) 'to-enemy-nat)

    ;; 2. Arrive within <= 9.0t of enemy natural (112.5, 124.5) at frame 1000 -> latches 'v2-scout-nat-visited? and 'orbit-enemy-main!
    (define r-nat (step-scout-at! 1000 116.0 127.0))
    (check-true (hash-ref (rt-scout-state rt-orb) 'v2-scout-nat-visited? #f))
    (check-equal? (hash-ref (rt-scout-state rt-orb) 'v2-scout-phase #f) 'orbit-enemy-main)
    ;; 3. Arrival within <= 4.0t of quadrant 0 waypoint (`(133.4, 135.8)`) advances `orbit-idx = 1`, `orbit-steps = 1`,
    ;;    and even after walking > 20t away from enemy natural, phase NEVER reverts to `'to-enemy-nat`!
    (define r-orb0 (step-scout-at! 1060 132.0 135.0 #:see-main? #t))
    (check-equal? (hash-ref (rt-scout-state rt-orb) 'v2-scout-phase #f) 'orbit-enemy-main)
    (check-equal? (hash-ref (rt-scout-state rt-orb) 'v2-scout-orbit-idx 0) 1)
    (check-equal? (hash-ref (rt-scout-state rt-orb) 'v2-scout-orbit-steps 0) 1)
    (for ([c (in-list (fairplay-step-result-wire-unit-commands (hash-ref r-orb0 'fairplay-step-result)))])
      (when (and (= (fairplay-unit-cmd-ability-id c) 16)
                 (memv 42101 (fairplay-unit-cmd-unit-tags c)))
        ;; Quantized 3.0t minimap waypoint must NEVER target solid 5x5 TownHall center (140.5, 140.5)!
        (check-true (>= (fairplay-dist2d (fairplay-unit-cmd-target-x c)
                                         (fairplay-unit-cmd-target-y c)
                                         140.5 140.5)
                        5.0)
                    "Orbit waypoint must stay clear of solid 5x5 enemy TownHall center")))

    ;; 4. Stuck watchdog (`< 1.75t` displacement over `>= 64f` at frame 1128) advances `orbit-idx = 2`,
    ;;    `orbit-steps = 2` (staying in `'orbit-enemy-main` until `orbit-steps >= 3` sweeps back-of-main tech pocket),
    ;;    and on the 3rd orbit step (`frame 1196`) transitions automatically to `'returning-home`!
    (step-scout-at! 1128 132.5 135.2 #:see-main? #t)
    (check-equal? (hash-ref (rt-scout-state rt-orb) 'v2-scout-orbit-idx 0) 2)
    (check-equal? (hash-ref (rt-scout-state rt-orb) 'v2-scout-orbit-steps 0) 2)
    (check-equal? (hash-ref (rt-scout-state rt-orb) 'v2-scout-phase #f) 'orbit-enemy-main)
    (define r-ret (step-scout-at! 1196 132.5 135.2 #:see-main? #t))
    (check-equal? (hash-ref (rt-scout-state rt-orb) 'v2-scout-orbit-idx 0) 3)
    (check-equal? (hash-ref (rt-scout-state rt-orb) 'v2-scout-orbit-steps 0) 3)
    (check-equal? (hash-ref (rt-scout-state rt-orb) 'v2-scout-phase #f) 'returning-home)
    ;; While within 19.0t of enemy Nexus (`dist = 9.2t`), emits coarse MOVE (16) home and 0 HARVEST_GATHER (3666)!
    (define ret-cmds (fairplay-step-result-wire-unit-commands (hash-ref r-ret 'fairplay-step-result)))
    (check-false (ormap (lambda (c)
                          (and (= (fairplay-unit-cmd-ability-id c) 3666)
                               (memv 42101 (fairplay-unit-cmd-unit-tags c))))
                        ret-cmds)
                 "Returning scout near enemy TownHall must NEVER receive HARVEST_GATHER (0 FP-4 drops)")
    (check-true (and (ormap (lambda (c)
                              (and (= (fairplay-unit-cmd-ability-id c) 16)
                                   (memv 42101 (fairplay-unit-cmd-unit-tags c))
                                   (<= (fairplay-dist2d (fairplay-unit-cmd-target-x c)
                                                        (fairplay-unit-cmd-target-y c)
                                                        32.5 32.5)
                                       6.0)))
                            ret-cmds)
                     #t)
                "Returning scout must receive coarse minimap MOVE (16) toward home base")

    ;; 5. Still > 14.0t from own Nexus (`dist = 16.5t` at `(49.0, 32.5)`): keep `'v2-scout-worker-id` leased!
    (step-scout-at! 1312 49.0 32.5)
    (check-equal? (hash-ref (rt-scout-state rt-orb) 'v2-scout-worker-id #f) 42101
                  "Returning scout at 16.5t (> 14.0t) must stay leased until safely inside 14.0t")

    ;; 6. Once <= 14.0t of own ready Nexus (`dist = 8.5t` at `(41.0, 32.5)`): release `'v2-scout-worker-id` cleanly
    ;;    and NEVER re-dispatch a 2nd opening worker scout!
    (step-scout-at! 1360 41.0 32.5)
    (check-false (hash-ref (rt-scout-state rt-orb) 'v2-scout-worker-id #f)
                 "Returned scout inside <= 14.0t of own ready TownHall must release cleanly")
    (check-true (hash-ref (rt-scout-state rt-orb) 'v2-scout-dispatched? #f)
                "v2-scout-dispatched? must stay latched so a 2nd worker scout is not sent")

    ;; 7. Verify `< 55%` combined HP+shields (`18/40 = 45%`) and `frame > 2128` return triggers independently
    (define rt-lowhp (make-live-bot-runtime #:race 'Protoss))
    (step-live-bot-runtime!
     rt-lowhp
     (hash 'frame 672 'race 'Protoss 'enemy-race 'Terran
           'minerals 60 'gas 0 'supply-used 16 'supply-cap 23
           'base-x 32.5 'base-y 32.5 'natural-x 60.5 'natural-y 48.5
           'enemy-x 140.5 'enemy-y 140.5 'enemy-natural-x 112.5 'enemy-natural-y 124.5
           'ally-buildings (list home-nex home-pyl)
           'ally-units (cons (hash 'id 42101 'type 'probe 'x 37.5 'y 35.5
                                   'hp 20 'max-hp 20 'shield 20 'max-shield 20 'order-ability-id 0)
                             home-probes-15)
           'mineral-patches mps-8))
    (step-live-bot-runtime!
     rt-lowhp
     (hash 'frame 900 'race 'Protoss 'enemy-race 'Terran
           'minerals 60 'gas 0 'supply-used 16 'supply-cap 23
           'base-x 32.5 'base-y 32.5 'natural-x 60.5 'natural-y 48.5
           'enemy-x 140.5 'enemy-y 140.5 'enemy-natural-x 112.5 'enemy-natural-y 124.5
           'ally-buildings (list home-nex home-pyl)
           'ally-units (cons (hash 'id 42101 'type 'probe 'x 115.0 'y 125.0
                                   'hp 18 'max-hp 20 'shield 0 'max-shield 20 'order-ability-id 0)
                             home-probes-15)
           'mineral-patches mps-8))
    (check-equal? (hash-ref (rt-scout-state rt-lowhp) 'v2-scout-phase #f) 'returning-home
                  "Damaged Probe at 18/40 (45% < 55%) must immediately transition to returning-home")

    (define rt-timeout (make-live-bot-runtime #:race 'Terran))
    (define scvs-16
      (cons (hash 'id 43101 'type 'scv 'x 37.5 'y 35.5 'hp 45 'max-hp 45 'order-ability-id 0)
            (for/list ([i (in-range 15)])
              (hash 'id (+ 43102 i) 'type 'scv 'x (+ 29.0 (* 0.25 i)) 'y 30.5 'hp 45 'max-hp 45 'order-ability-id 295 'order-target-id 42901))))
    (step-live-bot-runtime!
     rt-timeout
     (hash 'frame 672 'race 'Terran 'enemy-race 'Zerg
           'minerals 60 'gas 0 'supply-used 16 'supply-cap 23
           'base-x 32.5 'base-y 32.5 'natural-x 60.5 'natural-y 48.5
           'enemy-x 140.5 'enemy-y 140.5 'enemy-natural-x 112.5 'enemy-natural-y 124.5
           'ally-buildings (list (hash 'id 43001 'type 'command-center 'x 32.5 'y 32.5 'hp 1500 'max-hp 1500 'build-progress 1.0))
           'ally-units scvs-16
           'mineral-patches mps-8))
    (step-live-bot-runtime!
     rt-timeout
     (hash 'frame 2140 'race 'Terran 'enemy-race 'Zerg
           'minerals 60 'gas 0 'supply-used 16 'supply-cap 23
           'base-x 32.5 'base-y 32.5 'natural-x 60.5 'natural-y 48.5
           'enemy-x 140.5 'enemy-y 140.5 'enemy-natural-x 112.5 'enemy-natural-y 124.5
           'ally-buildings (list (hash 'id 43001 'type 'command-center 'x 32.5 'y 32.5 'hp 1500 'max-hp 1500 'build-progress 1.0))
           'ally-units (cons (hash 'id 43101 'type 'scv 'x 110.0 'y 120.0 'hp 45 'max-hp 45 'order-ability-id 0)
                             (cdr scvs-16))
           'mineral-patches mps-8))
    (check-equal? (hash-ref (rt-scout-state rt-timeout) 'v2-scout-phase #f) 'returning-home
                  "Scout still out past frame 2128 must transition automatically to returning-home"))

  ;; ===========================================================================
  ;; 31. Wave 28: Finished Proxy Worker Release & Cross-Map Return (>18t -> <=14t)
  ;; ===========================================================================
  (test-case "Wave 28: finished idle proxy workers release from rt-cheese-proxy-worker-tags and walk home via minimap MOVE until <=14.0t"
    (define mps-main
      (for/list ([i (in-range 8)])
        (hash 'id (+ 44901 i) 'type 'mineral-field 'x (+ 26.5 (* 1.0 i)) 'y 29.5 'mineral-contents 1500)))
    (define main-cc (hash 'id 44001 'type 'command-center 'x 32.5 'y 32.5 'hp 1500 'max-hp 1500 'build-progress 1.0))
    (define main-dep (hash 'id 44002 'type 'supply-depot-lowered 'x 37.0 'y 34.0 'hp 400 'max-hp 400 'build-progress 1.0))
    (define proxy-rax-1 (hash 'id 44501 'type 'barracks 'x 95.0 'y 76.0 'hp 1000 'max-hp 1000 'build-progress 1.0))
    (define proxy-rax-2 (hash 'id 44502 'type 'barracks 'x 95.0 'y 81.0 'hp 1000 'max-hp 1000 'build-progress 1.0))
    (define home-scvs
      (for/list ([i (in-range 14)])
        (hash 'id (+ 44101 i) 'type 'scv 'x (+ 30.0 (* 0.25 i)) 'y 31.0
              'hp 45 'max-hp 45 'order-ability-id 295 'order-target-id 44901)))

    (define rt-px (make-live-bot-runtime #:race 'Terran))
    (set-rt-cheese-mode?! rt-px #t)
    (set-rt-cheese-profile! rt-px 'tvp-proxy-2rax-marauder)
    (hash-set! (rt-cheese-state rt-px) 'proxy-worker-tags '(44199))
    (hash-set! (rt-cheese-state rt-px) 'proxy-xy '(95.0 . 76.0))
    (hash-set! (rt-cheese-state rt-px) 'proxy-xy-resolved #t)

    ;; Idle SCV 44199 at (96.0, 76.0) after both Proxy Barracks completed:
    ;; 1) Released from `rt-cheese-proxy-worker-tags`
    ;; 2) Enrolled into `'v2-returning-worker-ht` and sent home via coarse `MOVE (16)` (no cross-map `HARVEST_GATHER`!)
    (define px-obs
       (hash 'frame 2160
             'race 'Terran 'enemy-race 'Protoss
             'minerals 100 'gas 50 'supply-used 18 'supply-cap 23
             'base-x 32.5 'base-y 32.5 'natural-x 60.5 'natural-y 48.5 'enemy-x 128.5 'enemy-y 128.5
             'ally-buildings (list main-cc main-dep proxy-rax-1 proxy-rax-2)
             'ally-units (cons (hash 'id 44199 'type 'scv 'x 96.0 'y 76.0 'hp 45 'max-hp 45 'order-ability-id 0)
                               home-scvs)
             'mineral-patches mps-main))
    (define r-px1 (step-live-bot-runtime! rt-px px-obs))
    (check-false (set-member? (rt-cheese-proxy-worker-tags rt-px) 44199)
                 "Finished idle proxy SCV 44199 must be released from rt-cheese-proxy-worker-tags once proxy Barracks are placed")
    (define first-cmds (fairplay-step-result-wire-unit-commands (hash-ref r-px1 'fairplay-step-result)))
    (check-false (memv 44199 (append-map fairplay-unit-cmd-unit-tags first-cmds)))
    (define px1-cmds
      (append-map
       (lambda (frame)
         (define r (step-live-bot-runtime! rt-px (hash-set px-obs 'frame frame)))
         (fairplay-step-result-wire-unit-commands (hash-ref r 'fairplay-step-result)))
       (range 2164 2260 4)))
    (check-true (and (ormap (lambda (c)
                              (and (= (fairplay-unit-cmd-ability-id c) 16)
                                   (memv 44199 (fairplay-unit-cmd-unit-tags c))))
                            px1-cmds)
                     #t)
                "Released cross-map proxy SCV 44199 (> 18.0t from own TH) must receive minimap MOVE (16) home")
    (check-false (ormap (lambda (c)
                          (and (= (fairplay-unit-cmd-ability-id c) 3666)
                               (memv 44199 (fairplay-unit-cmd-unit-tags c))))
                        px1-cmds)
                 "Cross-map returning SCV 44199 must NOT receive HARVEST_GATHER before reaching <= 14.0t of own TH")

    ;; Once SCV 44199 arrives at (38.0, 33.0) (dist = 5.5t <= 14.0t from Main CC), it leaves ret-wht!
    (step-live-bot-runtime!
     rt-px
     (hash 'frame 2360
           'race 'Terran 'enemy-race 'Protoss
           'minerals 100 'gas 50 'supply-used 18 'supply-cap 23
           'base-x 32.5 'base-y 32.5 'natural-x 60.5 'natural-y 48.5 'enemy-x 128.5 'enemy-y 128.5
           'ally-buildings (list main-cc main-dep proxy-rax-1 proxy-rax-2)
           'ally-units (cons (hash 'id 44199 'type 'scv 'x 38.0 'y 33.0 'hp 45 'max-hp 45 'order-ability-id 0)
                             home-scvs)
           'mineral-patches mps-main))
    (define ret-ht-after (hash-ref (rt-scout-state rt-px) 'v2-returning-worker-ht (hasheqv)))
    (check-false (hash-has-key? ret-ht-after 44199)
                 "Arrived proxy SCV inside <= 14.0t of own ready CC must be released back to normal mining"))

  ;; ===========================================================================
  ;; 32. Wave 28: Global Action-Modality Supply Depot Lowering (On/Off-Screen & <3 Worker Scout Filter)
  ;; ===========================================================================
  (test-case "Wave 28: completed raised SupplyDepots lower (556) on-screen and off-screen when 0 combat ground enemies are within 9.0t (ignoring <3 worker scouts)"
    (define mps-main
      (for/list ([i (in-range 8)])
        (hash 'id (+ 45901 i) 'type 'mineral-field 'x (+ 26.5 (* 1.0 i)) 'y 29.5 'mineral-contents 1500)))
    (define main-cc (hash 'id 45001 'type 'command-center 'x 32.5 'y 32.5 'hp 1500 'max-hp 1500 'build-progress 1.0))
    (define raised-dep (hash 'id 45002 'type 'supply-depot 'x 38.0 'y 35.0 'hp 400 'max-hp 400 'build-progress 1.0))
    (define scvs-12
      (for/list ([i (in-range 12)])
        (hash 'id (+ 45101 i) 'type 'scv 'x (+ 30.0 (* 0.25 i)) 'y 31.0
              'hp 45 'max-hp 45 'order-ability-id 295 'order-target-id 45901)))

    ;; (a) On-screen raised SupplyDepot with 2 passive enemy Probe scouts (< 3) + 1 flying Overlord within 5.0t -> lowers (556)!
    (define rt-on (make-live-bot-runtime #:race 'Terran))
    (define r-on
      (step-live-bot-runtime!
       rt-on
       (hash 'frame 400
             'race 'Terran 'enemy-race 'Protoss
             'minerals 100 'gas 0 'supply-used 14 'supply-cap 23
             'base-x 32.5 'base-y 32.5 'natural-x 60.5 'natural-y 48.5 'enemy-x 140.5 'enemy-y 140.5
             'ally-buildings (list main-cc raised-dep)
             'ally-units scvs-12
             'enemy-units (list (hash 'id 49101 'type 'probe 'x 40.0 'y 36.0 'hp 20 'max-hp 20 'shield 20 'max-shield 20)
                                (hash 'id 49102 'type 'probe 'x 41.0 'y 36.0 'hp 20 'max-hp 20 'shield 20 'max-shield 20)
                                (hash 'id 49103 'type 'overlord 'x 39.0 'y 35.0 'hp 200 'max-hp 200 'flying? #t))
             'mineral-patches mps-main)))
    (check-true (and (ormap (lambda (c)
                              (and (= (fairplay-unit-cmd-ability-id c) 556)
                                   (memv 45002 (fairplay-unit-cmd-unit-tags c))))
                            (fairplay-step-result-wire-unit-commands (hash-ref r-on 'fairplay-step-result)))
                     #t)
                "Raised SupplyDepot must lower (556) despite <3 passive enemy worker scouts and flying Overlords")

    ;; (b) Off-screen raised SupplyDepot at (38.0, 35.0) while camera starts at 3rd base (92.5, 48.5):
    ;;     peacetime glance moves camera over (38.0, 35.0), fixates 4f, and emits wire 556!
    (define rt-off (make-live-bot-runtime #:race 'Terran))
    ;; Initialize at frame 100 with camera pulled to 3rd base (92.5, 48.5) via combat unit centroid
    (define third-cc (hash 'id 45003 'type 'orbital-command 'x 92.5 'y 48.5 'hp 1500 'max-hp 1500 'build-progress 1.0))
    (define marines-third
      (for/list ([i (in-range 6)])
        (hash 'id (+ 45201 i) 'type 'marine 'x (+ 92.0 (* 0.4 i)) 'y 49.0 'hp 45 'max-hp 45)))
    (define lowered-offscreen? #f)
    (for ([f (in-range 200 280 4)] #:unless lowered-offscreen?)
      (define r-off
        (step-live-bot-runtime!
         rt-off
         (hash 'frame f
               'race 'Terran 'enemy-race 'Zerg
               'minerals 100 'gas 0 'supply-used 22 'supply-cap 39
               'base-x 32.5 'base-y 32.5 'natural-x 60.5 'natural-y 48.5
               'third-x 92.5 'third-y 48.5 'enemy-x 140.5 'enemy-y 140.5
               'ally-buildings (list main-cc third-cc raised-dep)
               'ally-units (append marines-third scvs-12)
               'mineral-patches mps-main)))
      (for ([c (in-list (fairplay-step-result-wire-unit-commands (hash-ref r-off 'fairplay-step-result)))])
        (when (and (= (fairplay-unit-cmd-ability-id c) 556)
                   (memv 45002 (fairplay-unit-cmd-unit-tags c)))
          (set! lowered-offscreen? #t))))
    (check-true lowered-offscreen?
                "Off-screen raised SupplyDepot at Main must glance camera, fixate 4f, and emit 556 (LOWER)")

    ;; (c) Combat ground enemy within 9.0t (Zergling at 4.0t) OR >= 3 worker rushers within 9.0t -> stays RAISED (no 556)!
    (define rt-ling (make-live-bot-runtime #:race 'Terran))
    (define r-ling
      (step-live-bot-runtime!
       rt-ling
       (hash 'frame 400
             'race 'Terran 'enemy-race 'Zerg
             'minerals 100 'gas 0 'supply-used 14 'supply-cap 23
             'base-x 32.5 'base-y 32.5 'natural-x 60.5 'natural-y 48.5 'enemy-x 140.5 'enemy-y 140.5
             'ally-buildings (list main-cc raised-dep)
             'ally-units scvs-12
             'enemy-units (list (hash 'id 49201 'type 'zergling 'x 41.0 'y 36.0 'hp 35 'max-hp 35))
             'mineral-patches mps-main)))
    (check-false (ormap (lambda (c) (= (fairplay-unit-cmd-ability-id c) 556))
                        (fairplay-step-result-wire-unit-commands (hash-ref r-ling 'fairplay-step-result)))
                 "Raised SupplyDepot must NOT lower when an enemy ground combat unit is within 9.0t")

    (define rt-3w (make-live-bot-runtime #:race 'Terran))
    (define r-3w
      (step-live-bot-runtime!
       rt-3w
       (hash 'frame 400
             'race 'Terran 'enemy-race 'Protoss
             'minerals 100 'gas 0 'supply-used 14 'supply-cap 23
             'base-x 32.5 'base-y 32.5 'natural-x 60.5 'natural-y 48.5 'enemy-x 140.5 'enemy-y 140.5
             'ally-buildings (list main-cc raised-dep)
             'ally-units scvs-12
             'enemy-units (for/list ([i (in-range 3)])
                            (hash 'id (+ 49301 i) 'type 'probe 'x (+ 40.0 (* 0.5 i)) 'y 36.0
                                  'hp 20 'max-hp 20 'shield 20 'max-shield 20))
             'mineral-patches mps-main)))
    (check-false (ormap (lambda (c) (= (fairplay-unit-cmd-ability-id c) 556))
                        (fairplay-step-result-wire-unit-commands (hash-ref r-3w 'fairplay-step-result)))
                 "Raised SupplyDepot must NOT lower when >= 3 enemy worker rushers are within 9.0t"))

  (test-case "Wave 29 (a): PvZ 00:17 (frame 377) Pylon AIE (72.5, 171.5) vs (175.5, 76.5) 14-Pylon natural-wall spawn symmetry"
    (define paie-grids
      (hash 'width 200
            'height 200
            'pathing-ref (lambda (x y) (if (and (<= 16 x 188) (<= 16 y 188)) 1 0))
            'placement-ref (lambda (x y) (if (and (<= 16 x 188) (<= 16 y 188)) 1 0))
            'height-ref (lambda (_x _y) 128)
            'creep-ref #f))
    (for ([cfg (in-list (list (list 72.5 171.5 96.5 162.5 175.5 76.5)
                              (list 175.5 76.5 151.5 85.5 72.5 171.5)))])
      (define bx (first cfg))
      (define by (second cfg))
      (define nx (third cfg))
      (define ny (fourth cfg))
      (define ex (fifth cfg))
      (define ey (sixth cfg))
      (define rt-pvz (make-live-bot-runtime #:race 'Protoss))
      (define probes
        (for/list ([i (in-range 14)])
          (hash 'id (+ 60101 i) 'type 'probe
                'x (+ bx (* 0.3 (modulo i 7))) 'y (+ by -2.0 (* 0.4 (quotient i 7)))
                'hp 20 'max-hp 20 'shield 20 'max-shield 20)))
      (define mps
        (for/list ([i (in-range 8)])
          (hash 'id (+ 60901 i) 'type 'mineral-field
                'x (+ bx -6.0) 'y (+ by -3.5 (* 1.0 i)) 'mineral-contents 1500)))
      (define saw-home-wall-cmd? #f)
      (for ([f (in-range 360 404 4)])
        (define res
          (step-live-bot-runtime!
           rt-pvz
           (hash 'frame f 'race 'Protoss 'enemy-race 'Zerg
                 'minerals 100 'gas 0 'supply-used 14 'supply-cap 15
                 'base-x bx 'base-y by 'natural-x nx 'natural-y ny 'enemy-x ex 'enemy-y ey
                 'map-width 200.0 'map-height 200.0 'map-grids paie-grids
                 'ally-buildings (list (hash 'id 60001 'type 'nexus 'x bx 'y by
                                             'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0))
                 'ally-units probes
                 'mineral-patches mps)))
        (for ([c (in-list (fairplay-step-result-wire-unit-commands (hash-ref res 'fairplay-step-result)))])
          (define aid (fairplay-unit-cmd-ability-id c))
          (when (memv aid '(16 881))
            (define tx (fairplay-unit-cmd-target-x c))
            (define ty (fairplay-unit-cmd-target-y c))
            (define d-own (fairplay-dist2d tx ty bx by))
            (define d-en  (fairplay-dist2d tx ty ex ey))
            (check-true (<= d-own 44.0)
                        (format "PvZ 14-Pylon cmd ~a target (~a, ~a) must be <= 44.0t from own base (~a, ~a), got ~a"
                                aid tx ty bx by d-own))
            (check-true (< d-own d-en)
                        (format "PvZ 14-Pylon cmd ~a target (~a, ~a) must be closer to own base than enemy (~a, ~a)"
                                aid tx ty ex ey))
            (set! saw-home-wall-cmd? #t))))
      (check-true saw-home-wall-cmd? "PvZ 14-supply opening must dispatch builder toward own natural wall")))

  (test-case "Wave 29 (b): FP-4a Mined-Out Overflow Runtime Guard (#5175266 / #5175701) emits 0 gather on distant unowned patches"
    (define rt-mo (make-live-bot-runtime #:race 'Zerg))
    (define drones-16
      (for/list ([i (in-range 16)])
        (hash 'id (+ 61101 i) 'type 'drone
              'x (+ 32.0 (* 0.3 (modulo i 8))) 'y (+ 32.0 (* 0.3 (quotient i 8)))
              'hp 40 'max-hp 40 'order-ability-id 0 'order-target-id 0)))
    ;; Home & Natural mineral patches are completely mined out (mineral-contents = 0),
    ;; while distant unscouted/enemy expansion patches (#5175266 / #5175701) have 1500M!
    (define mps-mo
      (list (hash 'id 61901 'type 'mineral-field 'x 26.0 'y 32.0 'mineral-contents 0)
            (hash 'id 61902 'type 'mineral-field 'x 56.0 'y 32.0 'mineral-contents 0)
            (hash 'id 61911 'type 'mineral-field 'x 97.0 'y 71.5 'mineral-contents 1500)
            (hash 'id 61912 'type 'mineral-field 'x 33.0 'y 148.5 'mineral-contents 1500)))
    (define recorded-mo '())
    (for ([f (in-range 16400 16460 4)])
      (define res-mo
        (step-live-bot-runtime!
         rt-mo
         (hash 'frame f 'race 'Zerg 'enemy-race 'Protoss
               'minerals 100 'gas 50 'supply-used 36 'supply-cap 46
               'base-x 32.0 'base-y 32.0 'natural-x 60.0 'natural-y 32.0 'enemy-x 148.0 'enemy-y 148.0
               'ally-buildings (list (hash 'id 61001 'type 'hatchery 'x 32.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0)
                                     (hash 'id 61002 'type 'hatchery 'x 60.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0))
               'ally-units drones-16
               'mineral-patches mps-mo)))
      (define fpr (hash-ref res-mo 'fairplay-step-result))
      (set! recorded-mo (cons (cons f fpr) recorded-mo))
      (for ([c (in-list (fairplay-step-result-wire-unit-commands fpr))])
        (check-false (memv (fairplay-unit-cmd-ability-id c) '(166 295 298 1183 3666 3690))
                     (format "Mined-out home bases must NEVER emit gather/worker-rally onto distant unowned patch: ~v" c))))
    (define mo-trace (controller-step-results->trace-events (reverse recorded-mo) #:initial-cam-xy '(32.0 . 32.0)))
    (define mo-audit (audit-event-trace-fairplay mo-trace 16460 #:initial-cam-xy '(32.0 . 32.0) #:strict-bot? #t))
    (check-true (hash-ref (hash-ref mo-audit 'gates) 'FP4_MINERAL_DRILL_STACKS)))

  (test-case "Wave 29 (c): Zero-Economy Last-Stand (#5176675) rallies surviving units & passes clean capital-air/upgrades"
    ;; 1. Zero workers, 36M (<50M), 3 idle Larva (unaffordable!), frame 20000 (>6720) -> last-stand active & rallies Overlords!
    (define rt-zls (make-live-bot-runtime #:race 'Zerg))
    (define ovs-5
      (for/list ([i (in-range 5)])
        (hash 'id (+ 62101 i) 'type 'overlord 'x (+ 17.0 (* 0.5 i)) 'y 68.0 'hp 200 'max-hp 200 'flying? #t 'order-ability-id 0)))
    (define larvas-3
      (for/list ([i (in-range 3)])
        (hash 'id (+ 62201 i) 'type 'larva 'x (+ 34.0 (* 0.3 i)) 'y 73.0 'hp 25 'max-hp 25)))
    (define rallied-overlord? #f)
    (for ([f (in-range 20000 20128 4)])
      (define res-zls
        (step-live-bot-runtime!
         rt-zls
         (hash 'frame f 'race 'Zerg 'enemy-race 'Terran
               'minerals 36 'gas 120 'supply-used 0 'supply-cap 42
               'base-x 34.0 'base-y 74.0 'natural-x 58.0 'natural-y 74.0 'enemy-x 146.0 'enemy-y 74.0
               'ally-buildings (list (hash 'id 62001 'type 'hatchery 'x 34.0 'y 74.0 'hp 1500 'max-hp 1500 'build-progress 1.0))
               'ally-units (append ovs-5 larvas-3)
               'enemy-units (list (hash 'id 62901 'type 'battlecruiser 'x 140.0 'y 74.0 'hp 550 'max-hp 550 'flying? #t
                                        'attack-upgrade-level 2 'armor-upgrade-level 2)
                                  (hash 'id 62902 'type 'battlecruiser 'x 141.0 'y 75.0 'hp 550 'max-hp 550 'flying? #t
                                        'attack-upgrade-level 2 'armor-upgrade-level 2)
                                  (hash 'id 62903 'type 'battlecruiser 'x 142.0 'y 73.0 'hp 550 'max-hp 550 'flying? #t
                                        'attack-upgrade-level 2 'armor-upgrade-level 2)
                                  (hash 'id 62904 'type 'ghost 'x 138.0 'y 74.0 'hp 100 'max-hp 100 'cloak 1
                                        'attack-upgrade-level 2 'armor-upgrade-level 1)))))
      (define tel-zls (hash-ref res-zls 'telemetry))
      (check-true (rt-zero-econ-last-stand? rt-zls))
      (check-true (hash-ref tel-zls 'zero-econ-last-stand? #f))
      (check-equal? (hash-ref tel-zls 'fap-posture) 'attack)
      (check-true (>= (hash-ref tel-zls 'enemy-capital-air-count 0) 3))
      (check-true (>= (hash-ref tel-zls 'enemy-capital-air-value 0.0) 2000.0))
      (define e-upgs (hash-ref tel-zls 'enemy-upgrades '()))
      (check-not-false (memq 'terran-ship-weapons-2 e-upgs))
      (check-not-false (memq 'terran-vehicle-and-ship-plating-2 e-upgs))
      (check-not-false (memq 'personal-cloaking e-upgs))
      (for ([c (in-list (fairplay-step-result-wire-unit-commands (hash-ref res-zls 'fairplay-step-result)))])
        (when (and (= (fairplay-unit-cmd-ability-id c) 16)
                   (memv 62101 (fairplay-unit-cmd-unit-tags c)))
          (set! rallied-overlord? #t))))
    (check-true rallied-overlord? "Zero-economy last-stand must glance to surviving Overlords and rally them toward enemy objective")

    ;; 2. When minerals >= 50 and Larva >= 1, worker recovery IS possible -> zero-econ-last-stand? MUST be #f!
    (define rt-rec (make-live-bot-runtime #:race 'Zerg))
    (void (step-live-bot-runtime!
           rt-rec
           (hash 'frame 20000 'race 'Zerg 'enemy-race 'Terran
                 'minerals 50 'gas 0 'supply-used 0 'supply-cap 14
                 'base-x 34.0 'base-y 74.0 'natural-x 58.0 'natural-y 74.0 'enemy-x 146.0 'enemy-y 74.0
                 'ally-buildings (list (hash 'id 63001 'type 'hatchery 'x 34.0 'y 74.0 'hp 1500 'max-hp 1500 'build-progress 1.0))
                 'ally-units (list (hash 'id 63201 'type 'larva 'x 34.0 'y 73.0 'hp 25 'max-hp 25)))))
    (check-false (rt-zero-econ-last-stand? rt-rec)))

  ;; ===========================================================================
  ;; Wave 32 Regression Tests:
  ;;   (a) 2-wing Storm split during 18f cooldown & <4-unit wing splits step to
  ;;       safe wing instead of Storm midpoint (0 FP-8 violations)
  ;;   (b) Mixed bound+unbound Barracks/Zergling batches admit bound/on-screen
  ;;       tags immediately while withholding only unbound off-screen tags
  ;;   (c) Effect metadata preservation (type, x, y, alliance, friendly?, owner,
  ;;       radius, effect-id) across decode-effect-bytes & runtime obs hashes
  ;; ===========================================================================

  (test-case "A mixed hotkey can address a type but cannot pick half its Marines for free"
    (define fp
      (build-frame-perception
       100 (for/list ([tag (in-range 1 7)])
             (hasheq 'id tag 'type (if (< tag 5) 'marine 'marauder)
                     'x 80.0 'y 80.0 'hp 45 'max-hp 45))
       '() '() '() #:race 'Terran))
    (define (run tags groups #:visible? [visible? #f] #:cap [cap 540.0])
      (define sb (make-selection-batcher))
      (for ([members (in-list groups)] [k (in-naturals)])
        (selection-batcher-bind-group! sb k members))
      (define issued
        (step-selection-batcher!
         sb (make-pro-fairplay-profile 'Terran #:rolling-60s-apm-cap cap) fp 100
         (list (make-intent-cmd #:source 'tactical-squad #:squad-or-group-id 'home-defense
                                #:unit-tags tags #:ability-id 16 #:target-kind 'point
                                #:target-x 95.0 #:target-y 80.0))
         #:in-view? (lambda (_) visible?)))
      (list (map fairplay-unit-cmd-unit-tags issued) (selection-batcher-total-apm-events sb)))
    (define packed '((1 2 3 4 5 6)))
    (check-equal? (run '(1 2 3 4 5 6) packed) '(((1 2 3 4 5 6)) 2))
    (check-equal? (run '(1 2 3 4) packed) '(((1 2 3 4)) 3))
    (check-equal? (run '(1 2 5 6) packed) '(((1 2 5 6)) 4))
    (check-equal? (run '(1 2 5 6) packed #:visible? #t) '(((1 2 5 6)) 2))
    (check-equal? (run '(1 2 5 6) packed #:cap 3.0) '(() 0))
    (check-equal? (run '(1 2 5 6) '((1 2 5) (2 5 6))) '(((1 2 5 6)) 3))
    (check-equal? (run '(1 2 5 6) '((1 2 3 4 5 6) (1 2) (5 6))) '(((1 2 5 6)) 3))
    (check-equal? (run '(1 2 5 6) '((1 2 5 6) (1 2 3 4 5 6))) '(((1 2 5 6)) 2)))

  (test-case "A mixed production key trains from the requested type while the camera stays at the fight"
    (define ctrl (make-human-attention-controller #:initial-cam-x 100.0 #:initial-cam-y 100.0))
    (define fp
      (build-frame-perception
       100 '() (list (hasheq 'id 1 'type 'barracks 'x 30.0 'y 30.0 'build-progress 1.0)
                     (hasheq 'id 2 'type 'factory 'x 35.0 'y 30.0 'build-progress 1.0))
       '() '() #:race 'Terran))
    (attention-controller-bind-control-group! ctrl 5 '(1 2))
    (define step
      (step-human-attention-controller!
       ctrl fp 100
       (macro-order->intent-cmds
        (macro-order 'train-batch 'marine 1 'barracks 'auto #f #f 'T1-core 'bio-prod) '(1))
       (list (camera-bid 'main-army 100.0 100.0 1.0 #t 24))))
    (check-false (fairplay-step-result-wire-camera-action step))
    (check-equal? (map fairplay-unit-cmd-unit-tags (fairplay-step-result-wire-unit-commands step))
                  '((1)))
    (check-equal? (fairplay-telemetry-total-replay-apm-events (fairplay-step-result-telemetry step)) 3))

  (test-case "Keep two wings while a visible Starport joins the Barracks key"
    (define sb (make-selection-batcher))
    (define army (range 1 13))
    (define fp
      (build-frame-perception
       100 (for/list ([t army])
             (hasheq 'id t 'type 'marine 'x (+ 30.0 (* 40.0 (quotient (sub1 t) 4)))
                     'y 80.0 'hp 45 'max-hp 45))
       (list (hasheq 'id 21 'type 'barracks 'x 30.0 'y 30.0 'build-progress 1.0)
             (hasheq 'id 22 'type 'starport 'x 32.0 'y 30.0 'build-progress 1.0)
             (hasheq 'id 23 'type 'starport 'x 90.0 'y 90.0 'build-progress 1.0))
       '() '() #:race 'Terran))
    (selection-batcher-bind-group! sb 1 army)
    (selection-batcher-bind-group! sb 5 '(21))
    (for ([start '(1 5)] [frame '(100 132)])
      (define wing (range start (+ start 4)))
      (step-selection-batcher!
       sb (make-pro-fairplay-profile 'Terran) fp frame
       (list (make-intent-cmd #:source 'tactical-squad #:squad-or-group-id 'main-army
                              #:unit-tags wing #:ability-id 16 #:target-kind 'point
                              #:target-x 40.0 #:target-y 80.0))
       #:in-view? (lambda (t) (memv t wing))))
    ;; The runtime refreshes visible army members with a steal list
    ;; that includes the usual detector key, currently a saved wing.
    (check-false (current-preserve-wings?))
    (parameterize ([current-preserve-wings? #t])
      (selection-batcher-bind-group! sb 1 '(5 6 7 8) #:steal-from-cgs '(0 1 2 3 7 9)))
    (selection-batcher-sync-onscreen-groups! sb fp 30.0 30.0 #t)
    (define groups (selection-batcher-control-groups-hash sb))
    (check-equal? (hash-ref groups 8) '(1 2 3 4))
    (check-equal? (hash-ref groups 7) '(5 6 7 8))
    (check-equal? (hash-ref groups 5) '(21 22))
    (define before (selection-batcher-total-apm-events sb))
    (define issued
      (step-selection-batcher!
       sb (make-pro-fairplay-profile 'Terran #:rolling-60s-apm-cap (+ before 5.0)) fp 164
       (for/list ([t '(21 22)] [ability '(560 620)])
         (make-intent-cmd #:source 'train-batch #:unit-tags (list t)
                          #:ability-id ability #:target-kind 'none))
       #:in-view? (lambda (_) #f)))
    (check-equal? (map fairplay-unit-cmd-unit-tags issued) '((21) (22)))
    (check-equal? (- (selection-batcher-total-apm-events sb) before) 5)
    (parameterize ([current-preserve-wings? #t])
      (selection-batcher-bind-group! sb 3 '(5) #:steal-from-cgs '(0 1 2 3 7 9)))
    (check-equal? (hash-ref (selection-batcher-control-groups-hash sb) 7) '(6 7 8)))

  (test-case "Switch Stim types on a recalled key and keep the full group selected"
    (define sb (make-selection-batcher))
    (define fp
      (build-frame-perception
       100 (for/list ([tag (in-range 1 9)])
             (hasheq 'id tag 'type (if (< tag 5) 'marine 'marauder)
                     'x 80.0 'y 80.0 'hp 45 'max-hp 45))
       '() '() '() #:race 'Terran))
    (selection-batcher-bind-group! sb 1 (range 1 9))
    (define (run frame cap tags ability)
      (map fairplay-unit-cmd-unit-tags
           (step-selection-batcher!
            sb (make-pro-fairplay-profile 'Terran #:rolling-60s-apm-cap cap) fp frame
            (list (make-intent-cmd #:source 'tactical-viewport #:unit-tags tags
                                   #:squad-or-group-id 'main-army #:ability-id ability
                                   #:target-kind (if (= ability 16) 'point 'none)
                                   #:target-x (case frame [(220) 65.0] [(260) 76.0] [else 90.0])
                                   #:target-y 90.0))
            #:in-view? (lambda (_) #f))))
    (check-equal? (run 100 3.0 '(1 2 3 4) 380) '((1 2 3 4)))
    (check-equal? (run 120 4.0 '(5 6 7 8) 253) '())
    (check-equal? (run 140 5.0 '(5 6 7 8) 253) '((5 6 7 8)))
    ;; Tab did not isolate the Marauders for a shared ability.
    (check-equal? (run 160 6.0 '(5 6 7 8) 16) '())
    (check-equal? (run 180 6.0 (range 1 9) 16) (list (range 1 9)))
    ;; Isolate the type by portrait, then a full-group order needs a recall.
    (check-equal? (run 220 8.0 '(5 6 7 8) 16) '((5 6 7 8)))
    (check-equal? (run 260 9.0 (range 1 9) 16) '()))

  (test-case "Three production types share the last key without displacing a third fight"
    (define sb (make-selection-batcher))
    (define army (range 1 17))
    (define fp
      (build-frame-perception
       100 (for/list ([t army])
             (hasheq 'id t 'type 'marine 'x (+ 30.0 (* 40.0 (quotient (sub1 t) 4)))
                     'y 80.0 'hp 45 'max-hp 45))
       (for/list ([t '(21 22 23 24)] [type '(barracks factory starport factory)])
         (hasheq 'id t 'type type 'x (if (= t 24) 90.0 30.0) 'y 30.0 'build-progress 1.0))
       '() '() #:race 'Terran))
    (define (move tags x)
      (make-intent-cmd #:source 'tactical-squad #:squad-or-group-id 'main-army
                       #:unit-tags tags #:ability-id 16 #:target-kind 'point
                       #:target-x x #:target-y 80.0))
    (selection-batcher-bind-group! sb 1 army)
    (selection-batcher-bind-group! sb 5 '(21))
    (for ([start '(1 5 9)] [frame '(100 132 164)])
      (define wing (range start (+ start 4)))
      (step-selection-batcher!
       sb (make-pro-fairplay-profile 'Terran) fp frame (list (move wing 40.0))
       #:in-view? (lambda (t) (memv t wing))))
    (selection-batcher-sync-onscreen-groups! sb fp 30.0 30.0 #f)
    (check-equal? (hash-ref (selection-batcher-control-groups-hash sb) 5) '(21))
    (selection-batcher-sync-onscreen-groups! sb fp 30.0 30.0 #t)
    (define groups (selection-batcher-control-groups-hash sb))
    (check-equal? (hash-ref groups 5) '(21 22 23))
    (check-equal? (hash-ref groups 6) '(9 10 11 12))
    (check-equal? (hash-ref groups 7) '(5 6 7 8))
    (check-equal? (hash-ref groups 8) '(1 2 3 4))
    (define before (selection-batcher-total-apm-events sb))
    (define (remote frame budget cmd)
      (map fairplay-unit-cmd-unit-tags
           (step-selection-batcher!
            sb (make-pro-fairplay-profile 'Terran #:rolling-60s-apm-cap (+ before budget))
            fp frame (list cmd) #:in-view? (lambda (_) #f))))
    ;; Recall, isolate the Factory by portrait, train, then recall the wing and move.
    (define train (make-intent-cmd #:source 'train-batch #:unit-tags '(22)
                                   #:ability-id 614 #:target-kind 'none))
    (check-equal? (remote 196 2.0 train) '())
    (check-equal? (remote 216 3.0 train) '((22)))
    (check-equal? (remote 236 5.0 (move '(9 10 11 12) 118.0)) '((9 10 11 12)))
    (check-equal? (- (selection-batcher-total-apm-events sb) before) 5))

  (test-case "Mode switches keep a mixed selection only for a complete two-type Tab"
    (define (follow-up race kind ability actors #:third? [third? #f])
      (define sb (make-selection-batcher))
      (define army '(1 2 3 4 5 6))
      (define fp
        (build-frame-perception
         100 (for/list ([tag army])
               (hasheq 'id tag 'type
                       (cond [(<= tag 2) kind]
                             [(and third? (= tag 3)) 'marauder]
                             [else (case race [(Protoss) 'zealot] [(Zerg) 'roach] [else 'marine])])
                       'x 80.0 'y 80.0 'hp 100 'max-hp 100))
         '() '() '() #:race race))
      (selection-batcher-bind-group! sb 1 army)
      (define (issue frame cap tags id)
        (map fairplay-unit-cmd-unit-tags
             (step-selection-batcher!
              sb (make-pro-fairplay-profile race #:rolling-60s-apm-cap cap) fp frame
              (list (make-intent-cmd #:source 'tactical-viewport #:unit-tags tags
                                     #:squad-or-group-id 'main-army #:ability-id id
                                     #:target-kind (if (= id 16) 'point 'none)
                                     #:target-x 90.0 #:target-y 90.0))
              #:in-view? (lambda (_) #f))))
      ;; Recall, Tab and cast. A failed attempt consumes no selection.
      (check-equal? (issue 100 2.0 actors ability) '())
      (check-equal? (issue 120 3.0 actors ability) (list actors))
      (check-equal? (selection-batcher-total-apm-events sb) 3)
      (issue 140 4.0 army 16))
    (for ([race '(Terran Terran Terran Terran Protoss Protoss Zerg Zerg)]
          [kind '(siege-tank siege-tank-sieged widow-mine widow-mine-burrowed
                  warp-prism warp-prism-phasing lurker-mp lurker-mp-burrowed)]
          [ability '(388 390 2095 2097 1528 1530 2108 2110)])
      (check-equal? (follow-up race kind ability '(1 2)) '((1 2 3 4 5 6))))
    ;; All of these require isolating portraits, then recalling the army.
    (check-equal? (follow-up 'Terran 'siege-tank 388 '(1)) '())
    (check-equal? (follow-up 'Terran 'siege-tank 388 '(1 2) #:third? #t) '())
    (check-equal? (follow-up 'Zerg 'lurker-mp 3661 '(1 2)) '()))

  (test-case "A spare key remembers a visible wing until a producer needs it"
    (define sb (make-selection-batcher))
    (define tags (range 1 9))
    (selection-batcher-bind-group! sb 1 tags)
    (define fp
      (build-frame-perception
       100 (for/list ([tag tags])
             (hasheq 'id tag 'type 'marine 'x (if (< tag 5) 30.0 80.0)
                     'y 80.0 'hp 45 'max-hp 45))
       '() '() '() #:race 'Terran))
    (define (issue frame units visible? x)
      (map fairplay-unit-cmd-unit-tags
           (step-selection-batcher!
            sb (make-pro-fairplay-profile 'Terran) fp frame
            (list (make-intent-cmd #:source 'tactical-squad #:squad-or-group-id 'main-army
                                   #:unit-tags units #:ability-id 16 #:target-kind 'point
                                   #:target-x x #:target-y 80.0))
            #:in-view? visible?)))
    (check-equal? (issue 100 '(1 2 3 4) (lambda (t) (< t 5)) 40.0) '((1 2 3 4)))
    (check-equal? (selection-batcher-total-apm-events sb) 3)
    (check-equal? (hash-ref (selection-batcher-control-groups-hash sb) 8) '(1 2 3 4))
    (check-equal? (issue 132 tags (lambda (_) #f) 62.0) (list tags))
    (check-equal? (issue 164 '(1 2 3 4) (lambda (_) #f) 50.0) '((1 2 3 4)))
    (check-equal? (selection-batcher-total-apm-events sb) 7)
    (selection-batcher-bind-group! sb 8 '(90))
    (check-equal? (hash-ref (selection-batcher-control-groups-hash sb) 8) '(90))
    (check-equal? (hash-ref (selection-batcher-control-groups-hash sb) 1) tags))

  (test-case "Tab between complete Stim subgroups and save the visible selection"
    (define (run marines marauders cap)
      (define sb (make-selection-batcher))
      (define fp
        (build-frame-perception
         100 (for/list ([tag (in-range 1 9)])
               (hasheq 'id tag 'type (if (< tag 5) 'marine 'marauder)
                       'x (if (< tag 7) 30.0 80.0) 'y 80.0 'hp 45 'max-hp 45))
         '() '() '() #:race 'Terran))
      (selection-batcher-bind-group! sb 0 (range 1 9))
      (define (stim tags ability)
        (make-intent-cmd #:source 'tactical-viewport #:squad-or-group-id 'reinforce-staging
                         #:unit-tags tags #:ability-id ability #:target-kind 'none))
      (define cmds
        (step-selection-batcher!
         sb (make-pro-fairplay-profile 'Terran #:rolling-60s-apm-cap cap) fp 100
         (list (stim marines 380) (stim marauders 253))
         #:in-view? (lambda (tag) (< tag 7))))
      (check-equal? (for/hash ([cmd (in-list cmds)])
                      (values (fairplay-unit-cmd-ability-id cmd) (fairplay-unit-cmd-unit-tags cmd)))
                    (hash 380 marines 253 marauders))
      (list (selection-batcher-total-apm-events sb)
            (hash-ref (selection-batcher-control-groups-hash sb) 8 '())))
    (check-equal? (run '(1 2 3 4) '(5 6) 5.0) '(5 (1 2 3 4 5 6)))
    (check-equal? (run '(1 2 3 4) '(5 6) 4.0) '(4 ()))
    ;; Matching the union alone is insufficient if the type assignments differ.
    (check-equal? (run '(1 2 3 5) '(4 6) 5.0) '(4 ()))
    ;; A wounded Marine left out of Stim needs a fresh box to join the key.
    (check-equal? (run '(1 2 3) '(5 6) 5.0) '(4 ()))
    (check-equal? (run '(1 2 3) '(5 6) 6.0) '(6 (1 2 3 4 5 6))))

  (test-case "Recall two saved reinforcement groups without moving a third fight"
    (define sb (make-selection-batcher))
    (define tags (range 1 13))
    (selection-batcher-bind-group! sb 0 tags)
    (define fp
      (build-frame-perception
       100 (for/list ([tag tags])
             (hasheq 'id tag 'type (if (odd? tag) 'marine 'marauder)
                     'x (+ 30.0 (* 40.0 (quotient (sub1 tag) 4))) 'y 80.0
                     'hp 45 'max-hp 45))
       '() '() '() #:race 'Terran))
    (define (issue frame actors visible x)
      (define cmds
        (step-selection-batcher!
         sb (make-pro-fairplay-profile 'Terran) fp frame
         (list (make-intent-cmd #:source 'tactical-squad #:squad-or-group-id 'reinforce-staging
                                #:unit-tags actors #:ability-id 16 #:target-kind 'point
                                #:target-x x #:target-y 80.0))
         #:in-view? (lambda (t) (and (memv t visible) #t))))
      (check-equal? (map fairplay-unit-cmd-unit-tags cmds) (list actors)))
    (issue 100 (range 1 5) (range 1 5) 32.0)
    (issue 132 (range 5 9) (range 5 9) 72.0)
    (define groups (selection-batcher-control-groups-hash sb))
    (check-equal? (hash-ref groups 0) tags)
    (check-equal? (hash-ref groups 8) (range 1 5))
    (check-equal? (hash-ref groups 7) (range 5 9))
    (check-equal? (selection-batcher-total-apm-events sb) 6)
    (issue 164 (range 1 9) '() 55.0)
    (check-equal? (selection-batcher-total-apm-events sb) 9))

  (test-case "A tank on a spare key can ride with its escort on a combined recall"
    (define sb (make-selection-batcher))
    (define wanted '(1 2 3 4 5))
    (define fp
      (build-frame-perception
       100 (for/list ([tag (in-range 1 8)])
             (hasheq 'id tag 'type (if (memv tag '(1 2 7)) 'siege-tank 'marine)
                     'x (if (= tag 1) 30.0 80.0) 'y 80.0 'hp 45 'max-hp 45))
       '() '() '() #:race 'Terran))
    (selection-batcher-bind-group! sb 0 '(1 6 7))
    (selection-batcher-bind-group! sb 1 '(2 3 4 5))
    (selection-batcher-bind-group! sb 8 '(2))
    (define (move frame cap visible)
      (map fairplay-unit-cmd-unit-tags
           (step-selection-batcher!
            sb (make-pro-fairplay-profile 'Terran #:rolling-60s-apm-cap cap) fp frame
            (list (make-intent-cmd #:source 'tactical-squad #:squad-or-group-id 'reinforce-staging
                                   #:unit-tags wanted #:ability-id 16 #:target-kind 'point
                                   #:target-x 55.0 #:target-y 80.0))
            #:in-view? (lambda (t) (and (memv t visible) #t)))))
    ;; Recall 0 and 1, drop the extra Marine and tank, then Move.
    (check-equal? (move 100 4.0 '()) '())
    (check-equal? (selection-batcher-total-apm-events sb) 0)
    (check-equal? (move 132 5.0 '(3 4 5)) (list wanted))
    (check-equal? (selection-batcher-total-apm-events sb) 5)
    (check-equal? (hash-ref (selection-batcher-control-groups-hash sb) 8) '(2)))

  (test-case "A shared click must not reverse a fighter's Move"
    (define (issued x n ability group)
      (define units
        (for/list ([tag (in-range 1 (+ 2 n))])
          (hasheq 'id tag 'type 'stalker 'x (if (= tag 1) x 51.0)
                  'y 50.0 'hp 80 'max-hp 80)))
      (define fp (build-frame-perception 100 units '() '() '() #:race 'Protoss))
      (define (order src squad tags ab tx)
        (make-intent-cmd #:source src #:squad-or-group-id squad #:unit-tags tags
                         #:ability-id ab #:target-kind 'point #:target-x tx #:target-y 50.0
                         #:allow-2box-split? (eq? src 'tactical-viewport)))
      (define cmds
        (step-selection-batcher!
         (make-selection-batcher) (make-pro-fairplay-profile 'Protoss) fp 100
         (list (order 'tactical-viewport group '(1) 16 45.0)
               (order 'tactical-squad 'home-defense (range 2 (+ 2 n)) ability 55.0))))
      (for/list ([c cmds])
        (list (fairplay-unit-cmd-ability-id c) (fairplay-unit-cmd-unit-tags c)
              (fairplay-unit-cmd-target-x c))))
    ;; One active selection box. Keep a nearby fighter on its own course.
    (check-equal? (issued 50.0 4 16 'home-defense) '((16 (2 3 4 5) 55.0)))
    ;; The same destinations are compatible from behind both points.
    (check-equal? (issued 42.0 4 16 'home-defense) '((16 (1 2 3 4 5) 55.0)))
    ;; A small group can join another squad's attack after the first merge.
    (check-equal? (issued 50.0 4 23 'main-army) '((23 (2 3 4 5) 55.0)))
    (check-equal? (issued 42.0 4 23 'main-army) '((23 (1 2 3 4 5) 55.0))))

  (test-case "Dodge clicks survive ordinary moves, narrow exits and the shared split cooldown"
    (define left '(1 2 3 4))
    (define right '(5 6 7 8))
    (define reserve '(9 10 11 12))
    (define marines
      (for/list ([tag (in-range 1 13)])
        (hasheq 'id tag 'type 'marine 'x 100.0 'y 100.0 'hp 45 'max-hp 45)))
    (define (controller)
      (make-human-attention-controller #:profile (make-pro-fairplay-profile 'Terran)
                                       #:initial-cam-x 100.0 #:initial-cam-y 100.0))
    (define (move tags x [kind 'aoe-dodge])
      (tactical-batch->intent-cmd
       (tactical-command-batch 'main-army 'viewport-box #t 'batch-move kind tags 0 x 100.0 #f)))
    (define (wire ctrl frame intents)
      (define fp (build-frame-perception frame marines '() '() '() #:race 'Terran))
      (define result (step-human-attention-controller! ctrl fp frame intents))
      (sort (for/list ([cmd (in-list (fairplay-step-result-wire-unit-commands result))])
              (check-equal? (fairplay-unit-cmd-ability-id cmd) 16)
              (list (fairplay-unit-cmd-target-x cmd) (fairplay-unit-cmd-unit-tags cmd)))
            < #:key car))
    (for ([order (list values reverse)])
      (define ctrl (controller))
      ;; A larger routine move cannot claim the endangered group or pull
      ;; either exit toward the middle. Both selection boxes are occupied.
      (check-equal? (wire ctrl 100 (order (list (move left 95.0) (move right 105.0)
                                                (move (append left reserve) 100.0 'move))))
                    (list (list 95.0 left) (list 105.0 right)))
      ;; The next click must use an actual exit, even under contention.
      (check-equal? (wire ctrl 104 (order (list (move '(1 2 3 4 5) 94.0) (move '(6 7 8) 106.0)
                                                (move reserve 106.0 'move))))
                    (list (list 94.0 (append left right))))
      (check-equal? (wire (controller) 100 (order (list (move left 96.0) (move right 98.0 'move))))
                    (list (list 96.0 left)))
      (check-equal? (wire (controller) 100 (order (list (move left 96.0) (move right 96.0 'move))))
                    (list (list 96.0 (append left right))))
      (check-equal? (wire (controller) 100 (order (list (move left 96.0) (move right 104.0 'move))))
                    (list (list 96.0 left) (list 104.0 right)))
      (check-equal? (wire (controller) 100 (order (list (move '(1 2 3 4 5) 98.0)
                                                        (move '(6 7 8) 102.0))))
                    (list (list 98.0 (append left right))))))

  (test-case "Wave 32 (a): 2-wing Storm split during 18f cooldown or <4-unit wing steps to safe wing instead of Storm midpoint"
    (define ctrl (make-human-attention-controller #:profile (make-pro-fairplay-profile 'Terran)
                                                  #:initial-cam-x 100.0
                                                  #:initial-cam-y 100.0))
    (define marines-8
      (for/list ([i (in-range 8)])
        (hash 'id (+ 70101 i) 'type 'marine
              'x (if (< i 4) 98.5 101.5) 'y 100.0
              'hp 45 'max-hp 45)))
    (define fp-storm
      (build-frame-perception 100 marines-8 '() '() '() #:race 'Terran))

    ;; Frame 100 (cooldown ready, 4+4 tags, Storm centered at (100.0, 100.0)):
    ;; Emits 2 legal 4-unit lateral wing batches to (95.0, 100.0) and (105.0, 100.0).
    (define r100
      (step-human-attention-controller!
       ctrl fp-storm 100
       (list (make-intent-cmd #:source 'tactical-viewport #:priority 1 #:squad-or-group-id 'main-army
                              #:unit-tags '(70101 70102 70103 70104) #:ability-id 16 #:target-kind 'point
                              #:target-x 95.0 #:target-y 100.0 #:allow-2box-split? #t)
             (make-intent-cmd #:source 'tactical-viewport #:priority 1 #:squad-or-group-id 'main-army
                              #:unit-tags '(70105 70106 70107 70108) #:ability-id 16 #:target-kind 'point
                              #:target-x 105.0 #:target-y 100.0 #:allow-2box-split? #t))))
    (define cmds-100 (fairplay-step-result-wire-unit-commands r100))
    (check-equal? (length cmds-100) 2)

    ;; Frame 104 (dt = 4 < 18f cooldown active! Storm centered at (100.0, 100.0)):
    ;; Re-emitted 2-wing split (5 left -> (94.0, 96.0), 3 right -> (106.0, 104.0)) MUST select
    ;; the larger safe wing (94.0, 96.0) in 1 legal 8-tag batch and NEVER average into (98.5, 99.0) inside Storm!
    (define r104
      (step-human-attention-controller!
       ctrl fp-storm 104
       (list (make-intent-cmd #:source 'tactical-viewport #:priority 1 #:squad-or-group-id 'main-army
                              #:unit-tags '(70101 70102 70103 70104 70105) #:ability-id 16 #:target-kind 'point
                              #:target-x 94.0 #:target-y 96.0 #:allow-2box-split? #t)
             (make-intent-cmd #:source 'tactical-viewport #:priority 1 #:squad-or-group-id 'main-army
                              #:unit-tags '(70106 70107 70108) #:ability-id 16 #:target-kind 'point
                              #:target-x 106.0 #:target-y 104.0 #:allow-2box-split? #t))))
    (define cmds-104 (fairplay-step-result-wire-unit-commands r104))
    (check-equal? (length cmds-104) 1)
    (define c104 (car cmds-104))
    (check-equal? (fairplay-unit-cmd-unit-tags c104) '(70101 70102 70103 70104 70105 70106 70107 70108))
    (check-true (< (fairplay-dist2d (fairplay-unit-cmd-target-x c104)
                                    (fairplay-unit-cmd-target-y c104)
                                    94.0 96.0)
                   0.01)
                (format "Expected safe larger wing (94.0, 96.0), got (~a, ~a)"
                        (fairplay-unit-cmd-target-x c104) (fairplay-unit-cmd-target-y c104)))
    (check-true (> (fairplay-dist2d (fairplay-unit-cmd-target-x c104)
                                    (fairplay-unit-cmd-target-y c104)
                                    100.0 100.0)
                   5.0)
                "2-wing split during 18f cooldown must NEVER collapse toward Storm center (100, 100)")

    ;; Frame 200 (cooldown ready, 2+5 asymmetric <4-unit wing split around Nova at (100.0, 100.0)):
    ;; Selects the 5-unit right wing (105.0, 102.0) for all 7 units in 1 batch (0 FP-8 violations).
    (define r200
      (step-human-attention-controller!
       ctrl fp-storm 200
       (list (make-intent-cmd #:source 'tactical-viewport #:priority 1 #:squad-or-group-id 'main-army
                              #:unit-tags '(70101 70102) #:ability-id 16 #:target-kind 'point
                              #:target-x 95.0 #:target-y 98.0 #:allow-2box-split? #t)
             (make-intent-cmd #:source 'tactical-viewport #:priority 1 #:squad-or-group-id 'main-army
                              #:unit-tags '(70103 70104 70105 70106 70107) #:ability-id 16 #:target-kind 'point
                              #:target-x 105.0 #:target-y 102.0 #:allow-2box-split? #t))))
    (define cmds-200 (fairplay-step-result-wire-unit-commands r200))
    (check-equal? (length cmds-200) 1)
    (define c200 (car cmds-200))
    (check-equal? (fairplay-unit-cmd-unit-tags c200) '(70101 70102 70103 70104 70105 70106 70107))
    (check-true (< (fairplay-dist2d (fairplay-unit-cmd-target-x c200)
                                    (fairplay-unit-cmd-target-y c200)
                                    105.0 102.0)
                   0.01))

    (define split-trace
      (controller-step-results->trace-events (list (cons 100 r100) (cons 104 r104) (cons 200 r200))
                                             #:initial-cam-xy '(100.0 . 100.0)))
    (define split-audit
      (audit-event-trace-fairplay split-trace 1000
                                  #:initial-cam-xy '(100.0 . 100.0)
                                  #:combat-army-count 8
                                  #:strict-bot? #t))
    (check-true (hash-ref (hash-ref split-audit 'gates) 'FP8_VIEWPORT_LOCALITY_AND_BATCHING)))

  (test-case "Wave 32 (b): Mixed bound+unbound Barracks/Zergling batch admits bound/on-screen tags immediately and withholds only unbound off-screen tags"
    ;; 1. Verify OVERDUE-MACRO-MAX-SPM = 44.0, OVERDUE-MACRO-GLANCE-DWELL-LOOPS = 8, and lockstep morph IDs
    (check-equal? OVERDUE-MACRO-MAX-SPM 44.0)
    (check-equal? OVERDUE-MACRO-GLANCE-DWELL-LOOPS 8)
    (check-equal? GLOBAL-HOTKEY-NONE-IDS GLOBAL-MACRO-NONE-ABILITY-IDS)
    (for ([ab-id '(1450 1220 2112 1156 1162 80 4121 2330 2332 1448 1372)])
      (check-true (set-member? GLOBAL-HOTKEY-NONE-IDS ab-id)
                  (format "Expected ability ~a in GLOBAL-HOTKEY-NONE-IDS" ab-id))
      (check-true (set-member? GLOBAL-MACRO-NONE-ABILITY-IDS ab-id)
                  (format "Expected ability ~a in GLOBAL-MACRO-NONE-ABILITY-IDS" ab-id))
      (check-equal? (classify-ability-locality ab-id 'none) 'global-hotkey))
    (check-equal? (resolve-symbol-ability-id 'morph-bldg 'morph-lurker-den) 2112)
    (check-equal? (resolve-symbol-ability-id 'build 'lurker-den) 1163)
    (check-equal? (classify-ability-locality 1156 'point) 'viewport-screen)
    (check-equal? (classify-ability-locality 1162 'point) 'viewport-screen)

    ;; 2. Mixed Terran Barracks batch: 71001 & 71002 bound in CG 5 at (32, 32), 71003 unbound off-screen at (60, 48),
    ;;    while camera is fixated on main-army fight at (120, 120).
    (define ctrl-t (make-human-attention-controller #:profile (make-pro-fairplay-profile 'Terran)
                                                    #:initial-cam-x 120.0
                                                    #:initial-cam-y 120.0))
    (attention-controller-bind-control-group! ctrl-t 4 '(71000))
    (attention-controller-bind-control-group! ctrl-t 5 '(71001 71002))
    (define fp-terran
      (build-frame-perception
       100
       (list (hash 'id 71101 'type 'marine 'x 120.0 'y 120.0 'hp 45 'max-hp 45))
       (list (hash 'id 71000 'type 'command-center 'x 32.0 'y 32.0 'build-progress 1.0)
             (hash 'id 71001 'type 'barracks 'x 34.0 'y 32.0 'build-progress 1.0)
             (hash 'id 71002 'type 'barracks 'x 37.0 'y 32.0 'build-progress 1.0)
             (hash 'id 71003 'type 'barracks 'x 60.0 'y 48.0 'build-progress 1.0))
       '() '() #:race 'Terran))
    (define mixed-rax-it
      (macro-order->intent-cmds
       (macro-order 'train-batch 'marine 3 'barracks 'auto #f #f 'T1-core 'bio-prod)
       '(71001 71002 71003) #:target-xy '(34.0 . 32.0)))
    (define army-bid
      (list (make-camera-bid #:region-id 'main-army #:focus-x 120.0 #:focus-y 120.0
                             #:salience 0.95 #:urgent-crisis? #t #:min-dwell-loops 24)))
    (define rt-100 (step-human-attention-controller! ctrl-t fp-terran 100 mixed-rax-it army-bid))
    ;; Zero camera jump on frame 100, bound 71001 & 71002 fire 560 immediately, unbound 71003 withheld!
    (check-false (fairplay-step-result-wire-camera-action rt-100))
    (define cmds-rt-100 (fairplay-step-result-wire-unit-commands rt-100))
    (check-equal? (map fairplay-unit-cmd-ability-id cmds-rt-100) '(560 560))
    (check-equal? (sort (map fairplay-unit-cmd-unit-tags cmds-rt-100) < #:key car)
                  '((71001) (71002)))
    (check-equal? (fairplay-telemetry-offscreen-queued-for-cam (fairplay-step-result-telemetry rt-100)) 1)

    ;; 3. Mixed Zerg Baneling morph (4121): 72001..72003 bound in CG 1 (at (60, 48)), 72004 unbound on-screen at (118, 120),
    ;;    and 72005 newly rallied unbound off-screen at (32, 32) while camera is fixated at (120, 120).
    (define ctrl-z (make-human-attention-controller #:profile (make-pro-fairplay-profile 'Zerg)
                                                    #:initial-cam-x 120.0
                                                    #:initial-cam-y 120.0))
    (attention-controller-bind-control-group! ctrl-z 4 '(72000))
    (attention-controller-bind-control-group! ctrl-z 1 '(72001 72002 72003))
    (define fp-zerg
      (build-frame-perception
       100
       (list (hash 'id 72001 'type 'zergling 'x 60.0 'y 48.0 'hp 35 'max-hp 35)
             (hash 'id 72002 'type 'zergling 'x 60.5 'y 48.0 'hp 35 'max-hp 35)
             (hash 'id 72003 'type 'zergling 'x 61.0 'y 48.0 'hp 35 'max-hp 35)
             (hash 'id 72004 'type 'zergling 'x 118.0 'y 120.0 'hp 35 'max-hp 35)
             (hash 'id 72005 'type 'zergling 'x 32.0 'y 32.0 'hp 35 'max-hp 35))
       (list (hash 'id 72000 'type 'hatchery 'x 32.0 'y 32.0 'build-progress 1.0))
       '() '() #:race 'Zerg))
    (define mixed-bane-it
      (make-intent-cmd #:source 'macro-train #:priority 1 #:squad-or-group-id 'cg-macro-prod
                       #:unit-tags '(72001 72002 72003 72004 72005) #:ability-id 4121 #:target-kind 'none
                       #:target-x 60.0 #:target-y 48.0))
    (define rz-100 (step-human-attention-controller! ctrl-z fp-zerg 100 (list mixed-bane-it) army-bid))
    (check-false (fairplay-step-result-wire-camera-action rz-100))
    (define cmds-rz-100 (fairplay-step-result-wire-unit-commands rz-100))
    (check-equal? (length cmds-rz-100) 1)
    (check-equal? (fairplay-unit-cmd-ability-id (car cmds-rz-100)) 4121)
    (check-equal? (fairplay-unit-cmd-unit-tags (car cmds-rz-100)) '(72001 72002 72003 72004))
    (check-equal? (fairplay-telemetry-offscreen-queued-for-cam (fairplay-step-result-telemetry rz-100)) 1)

    (define z-trace
      (controller-step-results->trace-events (list (cons 100 rz-100)) #:initial-cam-xy '(120.0 . 120.0)))
    (define z-audit
      (audit-event-trace-fairplay z-trace 1000 #:initial-cam-xy '(120.0 . 120.0) #:strict-bot? #t))
    (check-true (hash-ref z-audit 'pass))
    (for ([gk '(FP5_HUMAN_APM_AND_BURST
                FP6_HUMAN_EPM_AND_SPAM_RATIO
                FP7_HUMAN_SPM_AND_FIXATION_DWELL
                FP8_VIEWPORT_LOCALITY_AND_BATCHING)])
      (check-true (hash-ref (hash-ref z-audit 'gates) gk))))

  (test-case "Wave 32 (c): Effect metadata (type, effect-id, x, y, alliance, friendly?, owner, radius) preserved end-to-end"
    (define (enc-effect eff-id pts alliance owner radius)
      (bytes-append
       (encode-uint32 1 eff-id)
       (apply bytes-append
              (for/list ([pt (in-list pts)])
                (encode-submessage-field 2 (encode-point2d (car pt) (cdr pt)))))
       (encode-int32 3 alliance)
       (encode-int32 4 owner)
       (encode-float32 5 radius)))
    (define raw-bytes
      (bytes-append
       ;; Friendly Blinding Cloud (effect-id=10, alliance=1, owner=1, radius=2.0)
       (encode-submessage-field 5 (enc-effect 10 '((74.5 . 82.0)) 1 1 2.0))
       ;; Hostile Liberator Defender Zone (effect-id=9, alliance=4, owner=2, radius=5.0)
       (encode-submessage-field 5 (enc-effect 9 '((96.0 . 64.0)) 4 2 5.0))
       ;; Hostile Nuke Persistent (effect-id=7, alliance=4, owner=2, radius=8.0)
       (encode-submessage-field 5 (enc-effect 7 '((32.5 . 36.5)) 4 2 8.0))
       ;; Hostile Temporal Field -> normalized type 'force-field, effect-id=4, radius=1.5
       (encode-submessage-field 5 (enc-effect 4 '((50.0 . 52.0)) 4 2 1.5))))
    (define obs-inner (bytes-append (encode-uint32 9 600) (encode-submessage-field 5 raw-bytes)))
    (define resp-obs (encode-submessage-field 3 obs-inner))
    (define full-resp (bytes-append (encode-submessage-field 10 resp-obs) (encode-int32 99 3)))
    (define dec (decode-sc2-response full-resp))
    (define obs-h (sc2-observation->runtime-obs-hash (sc2-response-observation dec)))
    (define effs (hash-ref obs-h 'effects '()))
    (check-equal? (length effs) 4)

    (define e-cloud (first effs))
    (check-equal? (hash-ref e-cloud 'type) 'blinding-cloud)
    (check-equal? (hash-ref e-cloud 'effect-id) 10)
    (check-true (< (abs (- (hash-ref e-cloud 'x) 74.5)) 1e-3))
    (check-true (< (abs (- (hash-ref e-cloud 'y) 82.0)) 1e-3))
    (check-equal? (hash-ref e-cloud 'alliance) 1)
    (check-true (hash-ref e-cloud 'friendly?))
    (check-equal? (hash-ref e-cloud 'owner) 1)
    (check-true (< (abs (- (hash-ref e-cloud 'radius) 2.0)) 1e-3))

    (define e-lib (second effs))
    (check-equal? (hash-ref e-lib 'type) 'liberator-defender-zone)
    (check-equal? (hash-ref e-lib 'effect-id) 9)
    (check-equal? (hash-ref e-lib 'alliance) 4)
    (check-false (hash-ref e-lib 'friendly?))
    (check-equal? (hash-ref e-lib 'owner) 2)
    (check-true (< (abs (- (hash-ref e-lib 'radius) 5.0)) 1e-3))

    (define e-nuke (third effs))
    (check-equal? (hash-ref e-nuke 'type) 'nuke-persistent)
    (check-equal? (hash-ref e-nuke 'effect-id) 7)
    (check-false (hash-ref e-nuke 'friendly?))
    (check-true (< (abs (- (hash-ref e-nuke 'radius) 8.0)) 1e-3))

    (define e-tf (fourth effs))
    (check-equal? (hash-ref e-tf 'type) 'force-field)
    (check-equal? (hash-ref e-tf 'effect-id) 4)
    (check-false (hash-ref e-tf 'friendly?))
    (check-true (< (abs (- (hash-ref e-tf 'radius) 1.5)) 1e-3)))

  ;; ===========================================================================
  ;; Wave 33 Regression Tests:
  ;;   (a) Off-screen newly completed Main RoboticsFacility + Stargate + RoboticsBay
  ;;       win a bind glance and enter CG 6..8 within <= 48 loops at 38..41 SPM
  ;;       under Natural/3rd base-warp + home-defense contention (0 FP violations)
  ;;   (b) Explicit 'producer-bind-glance bid & <= 44.0 SPM headroom with decoupled
  ;;       last-unbound-sync-frame cooldown
  ;; ===========================================================================

  (test-case "Wave 33 (a): Off-screen Main RoboticsFacility + Stargate win bind glance <= 48f at 38..41 SPM under base-warp + home-defense contention"
    (check-equal? OVERDUE-UNBOUND-SYNC-WAIT-LOOPS 28)
    (check-equal? OVERDUE-UNBOUND-SYNC-MAX-SPM 60.0)
    (check-equal? UNBOUND-SYNC-GLANCE-DWELL-LOOPS 8)
    (check-equal? UNBOUND-PRODUCER-SYNC-SALIENCE 0.89)
    (check-equal? UNBOUND-MACRO-SYNC-SALIENCE 0.72)

    (define ctrl (make-human-attention-controller #:profile (make-pro-fairplay-profile 'Protoss)
                                                  #:initial-cam-x 82.5
                                                  #:initial-cam-y 52.5))
    (define def-stalkers '(80101 80102 80103 80104 80105 80106 80107 80108))
    (define wgate-tags '(80011 80012 80013 80014))
    (attention-controller-bind-control-group! ctrl 3 def-stalkers)
    (attention-controller-bind-control-group! ctrl 4 '(80001 80002 80003))
    (attention-controller-bind-control-group! ctrl 5 wgate-tags)

    (define recorded '())
    (define spm-at-complete #f)
    (define bind-jump-frame #f)
    (define bound-cg67-frame #f)
    (define offscreen-trained? #f)
    (define t-complete 1340)

    (for ([frame (in-range 4 1564 4)])
      (define done? (>= frame t-complete))
      (define phase (quotient (max 0 (- frame 40)) 32))
      (define-values (hd-x hd-y)
        (cond
          [(< frame 40) (values 82.5 52.5)]
          [(< frame 1256)
           (if (even? phase) (values 56.5 34.5) (values 38.5 66.5))]
          [else (values 82.5 52.5)]))
      (define stalker-units
        (for/list ([t (in-list def-stalkers)] [k (in-naturals)])
          (hash 'id t 'type 'stalker 'x (+ hd-x (* 0.4 k)) 'y hd-y
                'hp 80 'max-hp 80 'shield 80 'max-shield 80)))
      (define bldgs
        (list (hash 'id 80001 'type 'nexus 'x 32.5 'y 32.5 'build-progress 1.0)
              (hash 'id 80002 'type 'nexus 'x 56.5 'y 34.5 'build-progress 1.0)
              (hash 'id 80003 'type 'nexus 'x 38.5 'y 66.5 'build-progress 1.0)
              (hash 'id 80004 'type 'nexus 'x 82.5 'y 96.5 'build-progress (if done? 1.0 0.5))
              (hash 'id 80021 'type 'robotics-facility 'x 29.0 'y 30.5 'build-progress (if done? 1.0 0.6))
              (hash 'id 80022 'type 'stargate 'x 36.0 'y 34.5 'build-progress (if done? 1.0 0.6))
              (hash 'id 80023 'type 'robotics-bay 'x 31.5 'y 35.5 'build-progress (if done? 1.0 0.6))))
      (define fp-step (build-frame-perception frame stalker-units bldgs '() '() #:race 'Protoss))
      (define warp-intents
        (cond
          [(<= 1260 frame 1324)
           (list (make-intent-cmd #:source 'macro-warp #:priority 0 #:squad-or-group-id 'base-warp
                                  #:unit-tags wgate-tags #:ability-id 1414 #:target-kind 'point
                                  #:target-x 38.5 #:target-y 66.5))]
          [(>= frame 1336)
           (list (make-intent-cmd #:source 'macro-warp #:priority 0 #:squad-or-group-id 'base-warp
                                  #:unit-tags wgate-tags #:ability-id 1414 #:target-kind 'point
                                  #:target-x 56.5 #:target-y 34.5))]
          [else '()]))
      (define prod-intents
        (if (and bound-cg67-frame (> frame (+ bound-cg67-frame 20)) (not offscreen-trained?))
            (list (make-intent-cmd #:source 'macro-train #:priority 1 #:squad-or-group-id 'cg-macro-prod
                                   #:unit-tags '(80021) #:ability-id 979 #:target-kind 'none
                                   #:target-x 29.0 #:target-y 30.5)
                  (make-intent-cmd #:source 'macro-train #:priority 1 #:squad-or-group-id 'cg-macro-prod
                                   #:unit-tags '(80022) #:ability-id 950 #:target-kind 'none
                                   #:target-x 36.0 #:target-y 34.5))
            '()))
      (define combat-intents
        (if (= (modulo frame 24) 0)
            (list (make-intent-cmd #:source 'tactical-squad #:priority 2 #:squad-or-group-id 'home-defense
                                   #:unit-tags def-stalkers #:ability-id 23 #:target-kind 'point
                                   #:target-x (+ hd-x 3.0) #:target-y hd-y))
            '()))
      (define hd-bid
        (list (make-camera-bid #:region-id 'home-defense #:focus-x hd-x #:focus-y hd-y
                               #:salience 0.96 #:urgent-crisis? #t #:min-dwell-loops 24)))
      (define rf
        (step-human-attention-controller!
         ctrl fp-step frame (append warp-intents prod-intents combat-intents) hd-bid))
      (set! recorded (cons (cons frame rf) recorded))
      (define fb (fairplay-step-result-feedback rf))
      (define wcam (fairplay-step-result-wire-camera-action rf))
      (define cgs (attention-feedback-bound-control-group-tags fb))
      (when (= frame t-complete)
        (set! spm-at-complete (attention-feedback-spm-rolling-60s fb)))
      (when (and done? (not bind-jump-frame) (fairplay-camera-move? wcam)
                 (< (fairplay-dist2d (fairplay-camera-move-cam-x wcam)
                                     (fairplay-camera-move-cam-y wcam)
                                     32.5 33.5)
                    6.0))
        (set! bind-jump-frame frame)
        (check-false (attention-feedback-fixation-ready? fb)))
      (when (and done? (not bound-cg67-frame)
                 (memv 80021 (hash-ref cgs 6 '()))
                 (memv 80022 (hash-ref cgs 7 '()))
                 (memv 80023 (hash-ref cgs 8 '())))
        (set! bound-cg67-frame frame)
        ;; Completed producers in Main bound ahead of unbound 4th Nexus (80004)!
        (check-false (memv 80004 (hash-ref cgs 4 '()))))
      (define cids (map fairplay-unit-cmd-ability-id (fairplay-step-result-wire-unit-commands rf)))
      (when (and (memv 979 cids) (memv 950 cids))
        (set! offscreen-trained? #t)))

    (check-true (and (real? spm-at-complete) (<= 38.0 spm-at-complete 41.0))
                (format "Expected 38..41 SPM at completion, got ~a" spm-at-complete))
    (check-true (integer? bind-jump-frame))
    (check-true (integer? bound-cg67-frame))
    (check-true (<= (- bound-cg67-frame t-complete) 48)
                (format "Expected Robo+Stargate bound in CG 6/7 within <= 48 loops, got ~a"
                        (- bound-cg67-frame t-complete)))
    (check-true offscreen-trained? "Bound Robo (CG 6) & Stargate (CG 7) must train Immortal + VoidRay off-screen")

    (define w33-trace
      (controller-step-results->trace-events (reverse recorded) #:initial-cam-xy '(82.5 . 52.5)))
    (define w33-audit
      (audit-event-trace-fairplay w33-trace 1560
                                  #:initial-cam-xy '(82.5 . 52.5)
                                  #:combat-army-count 8
                                  #:strict-bot? #t))
    (define w33-m (hash-ref w33-audit 'metrics))
    (check-equal? (hash-ref w33-m 'short_dwell_violations) 0)
    (check-equal? (hash-ref w33-m 'fixation_lock_violations) 0)
    (check-equal? (hash-ref w33-m 'offscreen_viewport_violations) 0)
    (check-true (hash-ref w33-audit 'pass) (format "Expected full FP audit pass; metrics=~s" w33-m)))

  (test-case "Wave 33 (b): Explicit 'producer-bind-glance bid wins up to <= 44.0 SPM with 0 dwell/fixation violations"
    (define prof46 (make-pro-fairplay-profile 'Protoss #:rolling-60s-spm-cap 46.0))
    (define ctrl (make-human-attention-controller #:profile prof46 #:initial-cam-x 82.5 #:initial-cam-y 52.5))
    (attention-controller-bind-control-group! ctrl 4 '(81001))
    (define rec '())
    (define pb-bound-frame #f)
    (for ([frame (in-range 4 1564 4)])
      (define done? (>= frame 1380))
      (define ph (quotient frame 32))
      (define-values (hx hy) (if (< frame 1376) (if (even? ph) (values 56.5 34.5) (values 82.5 66.5)) (values 82.5 66.5)))
      (define fp-b
        (build-frame-perception frame '()
                                (list (hash 'id 81001 'type 'nexus 'x 32.5 'y 32.5 'build-progress 1.0)
                                      (hash 'id 81021 'type 'robotics-facility 'x 30.0 'y 31.0 'build-progress (if done? 1.0 0.5))
                                      (hash 'id 81022 'type 'stargate 'x 35.0 'y 34.0 'build-progress (if done? 1.0 0.5)))
                                '() '() #:race 'Protoss))
      (define bids
        (append (list (make-camera-bid #:region-id 'home-defense #:focus-x hx #:focus-y hy #:salience 0.95 #:urgent-crisis? #t #:min-dwell-loops 24))
                (if (and done? (not pb-bound-frame))
                    (list (make-camera-bid #:region-id 'producer-bind-glance #:focus-x 30.0 #:focus-y 31.0 #:salience 0.94 #:urgent-crisis? #f #:min-dwell-loops 12))
                    '())))
      (define rf (step-human-attention-controller! ctrl fp-b frame '() bids))
      (set! rec (cons (cons frame rf) rec))
      (define cgs (attention-feedback-bound-control-group-tags (fairplay-step-result-feedback rf)))
      (when (and done? (not pb-bound-frame) (memv 81021 (hash-ref cgs 6 '())) (memv 81022 (hash-ref cgs 7 '())))
        (set! pb-bound-frame frame)))
    (check-true (and (integer? pb-bound-frame) (<= (- pb-bound-frame 1380) 48)))
    (define aud (audit-event-trace-fairplay (controller-step-results->trace-events (reverse rec) #:initial-cam-xy '(82.5 . 52.5))
                                            1560 #:initial-cam-xy '(82.5 . 52.5) #:strict-bot? #f))
    (check-equal? (hash-ref (hash-ref aud 'metrics) 'short_dwell_violations) 0)
    (check-equal? (hash-ref (hash-ref aud 'metrics) 'fixation_lock_violations) 0)
    (check-equal? (hash-ref (hash-ref aud 'metrics) 'offscreen_viewport_violations) 0))

  ;; ===========================================================================
  ;; Wave 34 Regression Tests:
  ;;   (a) DEFAULT-SQUAD-CG-MAP ('reinforce-staging -> 0, 'recon-scout -> 9),
  ;;       #:auto-sweep-cg1-exclude-tags (list/seteqv/hash + CG 9), & #:steal-from-cgs
  ;;   (b) BUILD_* decel exemption & same-tick Build + Shift-Gather (3666) admission
  ;;   (c) Point RALLY_WORKERS (3690) 'minimap-coarse from bound CG 4 / on-screen TH
  ;;   (d) 'base-1..base-4 brief 8f economy glances every >= 134f at <= 38.0 SPM
  ;; ===========================================================================

  (test-case "Wave 34 (a): DEFAULT-SQUAD-CG-MAP, #:auto-sweep-cg1-exclude-tags, and #:steal-from-cgs exclusive combat CGs"
    (check-equal? (hash-ref DEFAULT-SQUAD-CG-MAP 'main-army) 1)
    (check-equal? (hash-ref DEFAULT-SQUAD-CG-MAP 'harass-prong-a) 2)
    (check-equal? (hash-ref DEFAULT-SQUAD-CG-MAP 'home-defense) 3)
    (check-equal? (hash-ref DEFAULT-SQUAD-CG-MAP 'harass-prong-b) 2)
    (check-equal? (hash-ref DEFAULT-SQUAD-CG-MAP 'reinforce-staging) 0)
    (check-equal? (hash-ref DEFAULT-SQUAD-CG-MAP 'casters) 6)
    (check-equal? (hash-ref DEFAULT-SQUAD-CG-MAP 'detectors-support) 7)
    (check-equal? (hash-ref DEFAULT-SQUAD-CG-MAP 'worker-scout) 9)
    (check-equal? (hash-ref DEFAULT-SQUAD-CG-MAP 'recon-scout) 9)

    ;; 1. #:auto-sweep-cg1-exclude-tags (list, seteqv, hash) + CG 9 exclusion
    (define fp-home
      (build-frame-perception
       200
       (list (hash 'id 90101 'type 'stalker  'x 32.0 'y 32.0 'hp 80 'max-hp 80) ; main-army candidate
             (hash 'id 90102 'type 'zealot   'x 33.0 'y 32.0 'hp 100 'max-hp 100) ; reinforce-staging
             (hash 'id 90103 'type 'reaper   'x 34.0 'y 32.0 'hp 60 'max-hp 60) ; recon-scout (in CG 9)
             (hash 'id 90104 'type 'immortal 'x 35.0 'y 32.0 'hp 200 'max-hp 200)) ; excluded via set/hash
       (list (hash 'id 90001 'type 'nexus 'x 32.0 'y 32.0 'build-progress 1.0)
             (hash 'id 90005 'type 'gateway 'x 35.0 'y 34.0 'build-progress 1.0))
       '() '() #:race 'Protoss))
    (for ([excl-arg (list '(90102 90104)
                          (seteqv 90102 90104)
                          (hasheqv 90102 #t 90104 'reinforce-staging))])
      (define ctrl-sw (make-human-attention-controller #:initial-cam-x 32.0 #:initial-cam-y 32.0))
      (attention-controller-bind-control-group! ctrl-sw 9 '(90103))
      (define r-sw
        (step-human-attention-controller!
         ctrl-sw fp-home 200 '() '()
         #:auto-sweep-cg1-exclude-tags excl-arg))
      (define cgs-sw (attention-feedback-bound-control-group-tags (fairplay-step-result-feedback r-sw)))
      (check-equal? (hash-ref cgs-sw 1 '()) '(90101))
      (check-equal? (hash-ref cgs-sw 4 '()) '(90001))
      (check-equal? (hash-ref cgs-sw 5 '()) '(90005))
      (check-equal? (hash-ref cgs-sw 9 '()) '(90103)))

    ;; 2. #:steal-from-cgs removes reassigned units from prior combat CGs cleanly
    (define ctrl-st (make-human-attention-controller #:initial-cam-x 32.0 #:initial-cam-y 32.0))
    (attention-controller-bind-control-group! ctrl-st 0 '(91001 91002))
    (attention-controller-bind-control-group! ctrl-st 1 '(91003 91004 91005 91006))
    ;; Merge 91001, 91002 from CG 0 ('reinforce-staging) into CG 1 ('main-army)
    (attention-controller-bind-control-group! ctrl-st 1 '(91001 91002)
                                              #:append? #t #:steal-from-cgs '(0 1 2 3))
    ;; Peel 91005, 91006 from CG 1 into CG 2 ('harass-prong-a)
    (attention-controller-bind-control-group! ctrl-st 2 '(91005 91006)
                                              #:append? #t #:steal-from-cgs '(0 1 2 3))
    (define cgs-st (attention-feedback-bound-control-group-tags (attention-controller-feedback ctrl-st)))
    (check-equal? (hash-ref cgs-st 0 '()) '())
    (check-equal? (hash-ref cgs-st 1 '()) '(91001 91002 91003 91004))
    (check-equal? (hash-ref cgs-st 2 '()) '(91005 91006)))

  (test-case "Wave 34 (b): BUILD_* decel exemption and same-tick Build + Shift-Gather (3666) admission with 0 decel-skips"
    (define ctrl-b (make-human-attention-controller #:profile (make-pro-fairplay-profile 'Protoss)
                                                    #:initial-cam-x 32.0 #:initial-cam-y 32.0))
    ;; Pre-consume base-1 48f saturation cd at frame 400 to verify queued post-build 3666 is NOT blocked
    (define fp-b400
      (build-frame-perception
       400
       (list (hash 'id 92001 'type 'probe 'x 30.0 'y 32.0 'hp 20 'max-hp 20
                   'order-ability-id 298 'order-target-id 92901)
             (hash 'id 92002 'type 'probe 'x 31.0 'y 32.0 'hp 20 'max-hp 20)
             (hash 'id 92003 'type 'scv   'x 32.0 'y 33.0 'hp 45 'max-hp 45))
       (list (hash 'id 92100 'type 'nexus 'x 32.0 'y 32.0 'build-progress 1.0))
       '() '() #:race 'Protoss))
    (define r400
      (step-human-attention-controller!
       ctrl-b fp-b400 400
       (list (make-intent-cmd #:source 'macro-sat #:priority 2 #:squad-or-group-id 'base-1
                              #:unit-tags '(92002) #:ability-id 3666 #:target-kind 'unit
                              #:target-x 28.0 #:target-y 32.0 #:target-unit-tag 92902))))
    (check-equal? (length (fairplay-step-result-wire-unit-commands r400)) 1)

    ;; At frame 412 (< 48f base-sat cd!): Probe 92001 (currently mining 92901!) places BUILD_PYLON (881, P2)
    ;; AND shift-queues HARVEST_GATHER (3666, queue?=#t, P1) back onto 92901 on the SAME tick!
    (define r412
      (step-human-attention-controller!
       ctrl-b fp-b400 412
       (list (make-intent-cmd #:source 'macro-sat #:priority 1 #:squad-or-group-id 'base-1
                              #:unit-tags '(92001) #:ability-id 3666 #:target-kind 'unit
                              #:target-x 28.0 #:target-y 32.0 #:target-unit-tag 92901 #:queue? #t)
             (make-intent-cmd #:source 'macro-build #:priority 2 #:squad-or-group-id 'base-build
                              #:unit-tags '(92001) #:ability-id 881 #:target-kind 'point
                              #:target-x 35.0 #:target-y 34.0 #:queue? #f))))
    (define cmds-412 (fairplay-step-result-wire-unit-commands r412))
    (check-equal? (map fairplay-unit-cmd-ability-id cmds-412) '(881 3666))
    (check-false (fairplay-unit-cmd-queue? (first cmds-412)))
    (check-true (fairplay-unit-cmd-queue? (second cmds-412)))

    ;; Post-build unqueued 3666 just 8 loops after BUILD_SUPPLY_DEPOT (319) also succeeds (< 32f)!
    (define r420
      (step-human-attention-controller!
       ctrl-b fp-b400 420
       (list (make-intent-cmd #:source 'macro-build #:priority 1 #:squad-or-group-id 'base-build
                              #:unit-tags '(92003) #:ability-id 319 #:target-kind 'point
                              #:target-x 36.0 #:target-y 35.0))))
    (define r428
      (step-human-attention-controller!
       ctrl-b fp-b400 428
       (list (make-intent-cmd #:source 'worker-retreat #:priority 1 #:squad-or-group-id 'base-1
                              #:unit-tags '(92003) #:ability-id 3666 #:target-kind 'unit
                              #:target-x 28.0 #:target-y 32.0 #:target-unit-tag 92901))))
    (check-equal? (map fairplay-unit-cmd-ability-id (fairplay-step-result-wire-unit-commands r428)) '(3666))
    (define b-trace
      (controller-step-results->trace-events
       (list (cons 400 r400) (cons 412 r412) (cons 420 r420) (cons 428 r428))
       #:initial-cam-xy '(32.0 . 32.0)))
    (define b-aud
      (audit-event-trace-fairplay b-trace 500 #:initial-cam-xy '(32.0 . 32.0)
                                  #:worker-tags (seteqv 92001 92002 92003) #:strict-bot? #t))
    (check-equal? (hash-ref (hash-ref b-aud 'metrics) 'decel_skips) 0)
    (check-true (hash-ref (hash-ref b-aud 'gates) 'FP2_MINERAL_DECEL_SKIPS)))

  (test-case "Wave 34 (c): Point RALLY_WORKERS (3690) executes via 'minimap-coarse from bound CG 4 or on-screen TownHall"
    (check-equal? (classify-ability-locality 3690 'point) 'minimap-coarse)
    (check-equal? (classify-ability-locality 3690 'unit) 'viewport-screen)

    (define pt-sd (sat-directive 'rally-workers '(93001) 93501 #t 'cross-base-rally))
    (define pt-it (sat-cmd->intent-cmd pt-sd 68.0 32.0 #:base-id 'base-1 #:target-kind 'point))
    (check-equal? (intent-cmd-ability-id pt-it) 3690)
    (check-equal? (intent-cmd-target-kind pt-it) 'point)
    (check-equal? (intent-cmd-target-unit-tag pt-it) 0)

    (define fp-rly
      (build-frame-perception
       600
       '()
       (list (hash 'id 93001 'type 'command-center 'x 32.0 'y 32.0 'build-progress 1.0) ; bound in CG 4
             (hash 'id 93002 'type 'command-center 'x 62.0 'y 32.0 'build-progress 1.0) ; unbound off-screen initially
             (hash 'id 93003 'type 'command-center 'x 120.0 'y 120.0 'build-progress 1.0)) ; on-screen at (120, 120)
       '() '() #:race 'Terran))
    (define ctrl-rly (make-human-attention-controller #:initial-cam-x 120.0 #:initial-cam-y 120.0))
    (attention-controller-bind-control-group! ctrl-rly 4 '(93001))

    (define r-rly
      (step-human-attention-controller!
       ctrl-rly fp-rly 600
       (list pt-it
             ;; Unbound off-screen TH 93002 MUST be withheld!
             (make-intent-cmd #:source 'macro-rally #:priority 1 #:squad-or-group-id 'base-macro-2
                              #:unit-tags '(93002) #:ability-id 3690 #:target-kind 'point
                              #:target-x 32.0 #:target-y 96.0)
             ;; On-screen TH 93003 at (120, 120) CAN rally off-screen via minimap-coarse!
             (make-intent-cmd #:source 'macro-rally #:priority 1 #:squad-or-group-id 'base-macro-3
                              #:unit-tags '(93003) #:ability-id 3690 #:target-kind 'point
                              #:target-x 32.0 #:target-y 96.0))))
    (define rly-cmds (fairplay-step-result-wire-unit-commands r-rly))
    (check-equal? (length rly-cmds) 2)
    (define rly-actors (sort (append-map fairplay-unit-cmd-unit-tags rly-cmds) <))
    (check-equal? rly-actors '(93001 93003))
    (define rly-trace (controller-step-results->trace-events (list (cons 600 r-rly)) #:initial-cam-xy '(120.0 . 120.0)))
    (define rly-aud (audit-event-trace-fairplay rly-trace 700 #:initial-cam-xy '(120.0 . 120.0) #:strict-bot? #t))
    (check-equal? (hash-ref (hash-ref rly-aud 'metrics) 'offscreen_viewport_violations) 0)
    (check-equal? (hash-ref (hash-ref rly-aud 'metrics) 'fixation_lock_violations) 0))

  (test-case "Wave 34 (d): 'base-1..base-4 brief 8f economy glances every >= 134f at <= 38.0 SPM during mid-map standoffs"
    (check-equal? URGENT-ECON-GLANCE-INTERVAL-LOOPS 134)
    (check-equal? URGENT-ECON-GLANCE-MAX-SPM 48.0)
    (check-equal? URGENT-ECON-GLANCE-DWELL-LOOPS 8)

    (define ctrl-ec (make-human-attention-controller #:profile (make-pro-fairplay-profile 'Protoss)
                                                     #:initial-cam-x 96.0 #:initial-cam-y 96.0))
    (define bldgs-ec
      (list (hash 'id 94001 'type 'nexus 'x 32.0 'y 32.0 'build-progress 1.0)
            (hash 'id 94002 'type 'nexus 'x 60.0 'y 32.0 'build-progress 1.0)
            (hash 'id 94003 'type 'nexus 'x 32.0 'y 64.0 'build-progress 1.0)
            (hash 'id 94004 'type 'nexus 'x 32.0 'y 96.0 'build-progress 1.0)))
    (attention-controller-bind-control-group! ctrl-ec 4 '(94001 94002 94003 94004))
    (define done-bases (make-hasheq))
    (define glance-frames '())
    (define rec-ec '())

    (for ([frame (in-range 4 764 4)])
      (define fp-ec
        (build-frame-perception
         frame
         (append
          (for/list ([i (in-range 10)])
            (hash 'id (+ 94101 i) 'type 'stalker 'x 96.0 'y 96.0 'hp 80 'max-hp 80 'shield 80 'max-shield 80))
          (for/list ([b bldgs-ec] [tag (in-naturals 94201)])
            (hash 'id tag 'type 'probe 'x (hash-ref b 'x) 'y (hash-ref b 'y))))
         bldgs-ec
         (list (hash 'id 94901 'type 'siege-tank-sieged 'x 111.0 'y 96.0 'hp 175 'max-hp 175))
         '() #:race 'Protoss))
      (define standoff-bid
        (list (make-camera-bid #:region-id 'main-army #:focus-x 96.0 #:focus-y 96.0
                               #:salience 1.08 #:urgent-crisis? #t #:min-dwell-loops 28)))
      (define econ-its
        (for/fold ([acc '()])
                  ([bspec '((base-1 32.0 32.0 94201 94501)
                            (base-2 60.0 32.0 94202 94502)
                            (base-3 32.0 64.0 94203 94503)
                            (base-4 32.0 96.0 94204 94504))])
          (define bsym (first bspec))
          (if (hash-ref done-bases bsym #f)
              acc
              (cons (sat-cmd->intent-cmd
                     (sat-directive 'harvest-gather (list (fourth bspec)) (fifth bspec) #t 'gas-refill)
                     (second bspec) (third bspec) #:base-id bsym)
                    acc))))
      (define rf (step-human-attention-controller! ctrl-ec fp-ec frame econ-its standoff-bid))
      (set! rec-ec (cons (cons frame rf) rec-ec))
      (define fb (fairplay-step-result-feedback rf))
      (when (and (fairplay-camera-move? (fairplay-step-result-wire-camera-action rf))
                 (memq (attention-feedback-focused-region-id fb) '(base-1 base-2 base-3 base-4)))
        (set! glance-frames (cons frame glance-frames)))
      (for ([c (in-list (fairplay-step-result-wire-unit-commands rf))]
            #:when (= (fairplay-unit-cmd-ability-id c) 3666))
        (case (fairplay-unit-cmd-target-unit-tag c)
          [(94501) (hash-set! done-bases 'base-1 frame)]
          [(94502) (hash-set! done-bases 'base-2 frame)]
          [(94503) (hash-set! done-bases 'base-3 frame)]
          [(94504) (hash-set! done-bases 'base-4 frame)])))

    (for ([bsym '(base-1 base-2 base-3 base-4)])
      (check-true (integer? (hash-ref done-bases bsym #f))
                  (format "Expected ~a urgent economy glance to saturate during standoff" bsym)))
    (define gf-chron (reverse glance-frames))
    (for ([f1 (in-list gf-chron)] [f2 (in-list (cdr gf-chron))])
      (check-true (>= (- f2 f1) 134) (format "Expected >= 134f between economy glances, got ~a->~a" f1 f2)))
    (define ec-aud
      (audit-event-trace-fairplay
       (controller-step-results->trace-events (reverse rec-ec) #:initial-cam-xy '(96.0 . 96.0))
       760 #:initial-cam-xy '(96.0 . 96.0) #:combat-army-count 10 #:strict-bot? #t))
    (define ec-m (hash-ref ec-aud 'metrics))
    (check-equal? (hash-ref ec-m 'short_dwell_violations) 0)
    (check-equal? (hash-ref ec-m 'fixation_lock_violations) 0)
    (check-equal? (hash-ref ec-m 'offscreen_viewport_violations) 0))

  ;; ===========================================================================
  ;; Wave 35 Regression Tests:
  ;;   (a) 'nova-ball + 'main-army opposite Move (16) isolation (#5178582 repro)
  ;;       & 0.75t / 4f fine steering bypass
  ;;   (b) 'nova-ball 48f camera focus hold against overdue-macro?
  ;;   (c) 2594 / 2596 off-screen bound-CG Adept shade cancel
  ;;   (d) 1725 / 1729 / 1727 / 1731 Spine & Spore 'viewport-screen admission
  ;;   (e) CG 4 home Nexus casting 3757 ('strategic-recall) onto fixated disc
  ;; ===========================================================================

  (test-case "Wave 35 (a): 'nova-ball + 'main-army opposite Move (16) never merge (#5178582 repro) and 1.2t steering passes after 4f"
    (for ([gsym '(worker-scout nova-ball adept-shades)])
      (check-true (set-member? NON-STRAGGLER-RALLY-GROUPS gsym)))
    (check-false (set-member? NON-STRAGGLER-RALLY-GROUPS 'recon-scout))
    (for ([usym '(adept-phase-shift disruptor-phased spine-crawler-uprooted spore-crawler-uprooted)])
      (check-true (set-member? NON-STRAGGLER-UNIT-SYMS usym)))
    (check-equal? NOVA-BALL-STEER-DEDUP-DIST-TILES 0.75)
    (check-equal? NOVA-BALL-STEER-MIN-GAP-LOOPS 4)

    (define ctrl (make-human-attention-controller #:profile (make-pro-fairplay-profile 'Protoss)
                                                  #:initial-cam-x 112.0 #:initial-cam-y 50.0))
    (define stalker-tags '(95101 95102 95103 95104 95105 95106 95107 95108))
    (define (mk-fp frame nova-tx nova-ty)
      (build-frame-perception
       frame
       (append
        (for/list ([t (in-list stalker-tags)] [k (in-naturals)])
          (hash 'id t 'type 'stalker 'x (+ 108.0 (* 0.3 k)) 'y 50.0 'hp 80 'max-hp 80 'shield 80 'max-shield 80))
        (list (hash 'id 95109 'type 'disruptor 'x 106.0 'y 50.0 'hp 100 'max-hp 100 'shield 100 'max-shield 100)
              (hash 'id 95110 'type 'disruptor 'x 106.5 'y 50.0 'hp 100 'max-hp 100 'shield 100 'max-shield 100)
              (if nova-tx
                  (hash 'id 95201 'type 'disruptor-phased 'x 112.0 'y 50.0 'hp 1 'max-hp 1
                        'order-ability-id 16 'order-target-x nova-tx 'order-target-y nova-ty)
                  (hash 'id 95201 'type 'disruptor-phased 'x 112.0 'y 50.0 'hp 1 'max-hp 1))
              (hash 'id 95301 'type 'adept-phase-shift 'x 114.0 'y 52.0 'hp 1 'max-hp 1)
              (hash 'id 95302 'type 'adept-phase-shift 'x 114.5 'y 52.0 'hp 1 'max-hp 1)))
       '() '() '() #:race 'Protoss))

    ;; Frame 100 (#5178582 repro): 'main-army kites backward to (102.0, 46.0) (even accidentally listing 95201),
    ;; while 'nova-ball steers forward to (116.0, 50.0) and 'adept-shades steers to (119.0, 54.0).
    (define nova-b100
      (tactical-batch->intent-cmd
       (tactical-command-batch 'nova-ball 'single-caster #t 'batch-move 'move '(95201) 0 116.0 50.0 #f)))
    (define army-b100
      (make-intent-cmd #:source 'tactical-viewport #:priority 2 #:squad-or-group-id 'main-army
                       #:unit-tags (append stalker-tags '(95201)) #:ability-id 16 #:target-kind 'point
                       #:target-x 102.0 #:target-y 46.0))
    (define shade-b100
      (make-intent-cmd #:source 'tactical-viewport #:priority 2 #:squad-or-group-id 'adept-shades
                       #:unit-tags '(95301 95302) #:ability-id 16 #:target-kind 'point
                       #:target-x 119.0 #:target-y 54.0))
    (define r100 (step-human-attention-controller! ctrl (mk-fp 100 #f #f) 100 (list army-b100 nova-b100 shade-b100)))
    (define cmds100 (fairplay-step-result-wire-unit-commands r100))
    (check-equal? (length cmds100) 3)
    (define c-nova100 (findf (lambda (c) (equal? (fairplay-unit-cmd-unit-tags c) '(95201))) cmds100))
    (define c-army100 (findf (lambda (c) (equal? (fairplay-unit-cmd-unit-tags c) stalker-tags)) cmds100))
    (define c-shade100 (findf (lambda (c) (equal? (fairplay-unit-cmd-unit-tags c) '(95301 95302))) cmds100))
    (check-not-false c-nova100)
    (check-not-false c-army100)
    (check-not-false c-shade100)
    (check-equal? (fairplay-unit-cmd-target-x c-nova100) 116.0)
    (check-equal? (fairplay-unit-cmd-target-x c-army100) 102.0)

    ;; Frame 102 (dt = 2 < 4f min gap): 'nova-ball 1.2t shift is suppressed before 4f!
    (define r102
      (step-human-attention-controller!
       ctrl (mk-fp 102 116.0 50.0) 102
       (list (make-intent-cmd #:source 'tactical-viewport #:priority 0 #:squad-or-group-id 'nova-ball
                              #:unit-tags '(95201) #:ability-id 16 #:target-kind 'point
                              #:target-x 117.2 #:target-y 50.0))))
    (check-null (fairplay-step-result-wire-unit-commands r102))

    ;; Frame 104 (dt = 4 >= 4f, dist = 1.204t > 0.75t inside same 2.0t cell (116.0,50.0)->(116.8,50.9)):
    ;; 'nova-ball fine steering PASSES while off-screen 'tactical-viewport (103.2, 46.0) left of panned cam-x=117.2 is withheld!
    (define r104
      (step-human-attention-controller!
       ctrl (mk-fp 104 116.0 50.0) 104
       (list (make-intent-cmd #:source 'tactical-viewport #:priority 0 #:squad-or-group-id 'nova-ball
                              #:unit-tags '(95201) #:ability-id 16 #:target-kind 'point
                              #:target-x 116.8 #:target-y 50.9)
             (make-intent-cmd #:source 'tactical-viewport #:priority 2 #:squad-or-group-id 'main-army
                              #:unit-tags stalker-tags #:ability-id 16 #:target-kind 'point
                              #:target-x 103.2 #:target-y 46.0))))
    (define cmds104 (fairplay-step-result-wire-unit-commands r104))
    (check-equal? (length cmds104) 1)
    (check-equal? (fairplay-unit-cmd-unit-tags (car cmds104)) '(95201))
    (check-true (< (fairplay-dist2d (fairplay-unit-cmd-target-x (car cmds104))
                                    (fairplay-unit-cmd-target-y (car cmds104))
                                    116.8 50.9)
                   1e-3))

    ;; Frame 108 (dt = 4, sub-0.75t jitter 0.36t -> suppressed so stationary targets never spam):
    (define r108
      (step-human-attention-controller!
       ctrl (mk-fp 108 116.8 50.9) 108
       (list (make-intent-cmd #:source 'tactical-viewport #:priority 0 #:squad-or-group-id 'nova-ball
                              #:unit-tags '(95201) #:ability-id 16 #:target-kind 'point
                              #:target-x 117.1 #:target-y 51.1))))
    (check-null (fairplay-step-result-wire-unit-commands r108)))

  (test-case "Wave 35 (b): 'nova-ball 48f camera focus hold blocks routine overdue-macro? mid-Nova with <= 42 SPM & >= 16f dwell"
    (check-equal? NOVA-BALL-HOLD-MAX-LOOPS 50)
    (check-equal? NOVA-BALL-CRISIS-MIN-SALIENCE 0.98)
    (define ctrl (make-human-attention-controller #:profile (make-pro-fairplay-profile 'Protoss)
                                                  #:initial-cam-x 110.0 #:initial-cam-y 50.0))
    (attention-controller-bind-control-group! ctrl 4 '(96001))
    (attention-controller-bind-control-group! ctrl 5 '(96011 96012))
    (define stalkers-8
      (for/list ([i (in-range 8)])
        (hash 'id (+ 96101 i) 'type 'stalker 'x (+ 108.0 (* 0.4 i)) 'y 50.0 'hp 80 'max-hp 80 'shield 80 'max-shield 80)))
    (define bldgs
      (list (hash 'id 96001 'type 'nexus 'x 32.0 'y 32.0 'build-progress 1.0)
            (hash 'id 96011 'type 'warp-gate 'x 35.0 'y 32.0 'build-progress 1.0)
            (hash 'id 96012 'type 'warp-gate 'x 37.0 'y 32.0 'build-progress 1.0)))
    (define rec '())
    (define jumped-during-nova? #f)
    (define post-nova-warp-f #f)

    ;; Frames 4..44: off-screen home Warp-In (32, 32) + Chrono (32, 32) accumulate wait under army crisis.
    ;; Frames 48..92 (48f Nova flight!): 'nova-ball P0 crisis bid holds focus right across the 60f/64f/80f
    ;; overdue-macro? thresholds; overdue-macro? MUST NOT yank camera home mid-Nova!
    ;; Frames 96..136: Nova completes -> overdue Warp-In glances home cleanly and fires 1414 after 4f fixation!
    (for ([frame (in-range 4 140 4)])
      (define nova-live? (<= 48 frame 92))
      (define nx (+ 110.0 (* 0.12 (max 0 (- frame 48)))))
      (define fp-s
        (build-frame-perception
         frame
         (if nova-live?
             (cons (hash 'id 96201 'type 'disruptor-phased 'x nx 'y 50.0 'hp 1 'max-hp 1) stalkers-8)
             stalkers-8)
         bldgs '() '() #:race 'Protoss))
      (define warp-its
        (if post-nova-warp-f
            '()
            (list (make-intent-cmd #:source 'macro-warp #:priority 1 #:squad-or-group-id 'base-warp
                                   #:unit-tags '(96011 96012) #:ability-id 1414 #:target-kind 'point
                                   #:target-x 32.0 #:target-y 32.0)
                  (make-intent-cmd #:source 'macro-ability #:priority 1 #:squad-or-group-id 'base-macro-1
                                   #:unit-tags '(96001) #:ability-id 3755 #:target-kind 'unit
                                   #:target-x 35.0 #:target-y 32.0 #:target-unit-tag 96011))))
      (define bids
        (append (list (make-camera-bid #:region-id 'main-army #:focus-x 110.0 #:focus-y 50.0
                                       #:salience 1.02 #:urgent-crisis? #t #:min-dwell-loops 24))
                (if nova-live?
                    (list (make-camera-bid #:region-id 'nova-ball #:focus-x nx #:focus-y 50.0
                                           #:salience 0.99 #:urgent-crisis? #t #:min-dwell-loops 48))
                    '())))
      (define rf (step-human-attention-controller! ctrl fp-s frame warp-its bids))
      (set! rec (cons (cons frame rf) rec))
      (define fb (fairplay-step-result-feedback rf))
      (when nova-live?
        (check-equal? (attention-feedback-focused-region-id fb) 'nova-ball)
        (when (< (fairplay-dist2d (attention-feedback-cam-x fb) (attention-feedback-cam-y fb) 32.0 32.0) 20.0)
          (set! jumped-during-nova? #t)))
      (for ([c (in-list (fairplay-step-result-wire-unit-commands rf))]
            #:when (= (fairplay-unit-cmd-ability-id c) 1414))
        (set! post-nova-warp-f frame)))

    (check-false jumped-during-nova? "overdue-macro? must NEVER yank camera home during active 48f Nova flight")
    (check-true (and (integer? post-nova-warp-f) (> post-nova-warp-f 92))
                (format "Expected overdue Warp-In after Nova completion (> 92), got ~a" post-nova-warp-f))
    (define aud-b
      (audit-event-trace-fairplay (controller-step-results->trace-events (reverse rec) #:initial-cam-xy '(110.0 . 50.0))
                                  200 #:initial-cam-xy '(110.0 . 50.0) #:combat-army-count 8 #:strict-bot? #t))
    (define mb (hash-ref aud-b 'metrics))
    (check-equal? (hash-ref mb 'short_dwell_violations) 0)
    (check-equal? (hash-ref mb 'fixation_lock_violations) 0)
    (check-equal? (hash-ref mb 'offscreen_viewport_violations) 0)
    (check-true (<= (hash-ref mb 'peak_60s_spm) 62.0)))

  (test-case "Wave 35 (c): 2594 / 2596 Adept shade cancel fires via CG 1 / CG 2 hotkey off-screen without camera jump"
    (for ([ab-id '(2594 2596)])
      (check-true (set-member? GLOBAL-HOTKEY-NONE-IDS ab-id))
      (check-true (set-member? GLOBAL-MACRO-NONE-ABILITY-IDS ab-id))
      (check-equal? (classify-ability-locality ab-id 'none) 'global-hotkey))
    (check-equal? (resolve-symbol-ability-id 'ability 'cancel-adept-phase-shift) 2594)
    (check-equal? (resolve-symbol-ability-id 'ability 'cancel-adept-shade) 2596)

    (define ctrl (make-human-attention-controller #:profile (make-pro-fairplay-profile 'Protoss)
                                                  #:initial-cam-x 32.0 #:initial-cam-y 32.0))
    (attention-controller-bind-control-group! ctrl 1 '(97101 97102 97103 97104))
    (attention-controller-bind-control-group! ctrl 2 '(97105 97106))
    (define fp-ad
      (build-frame-perception
       200
       (list (hash 'id 97101 'type 'adept 'x 108.0 'y 96.0 'hp 70 'max-hp 70 'shield 70 'max-shield 70)
             (hash 'id 97102 'type 'adept 'x 108.5 'y 96.0 'hp 70 'max-hp 70 'shield 70 'max-shield 70)
             (hash 'id 97103 'type 'adept 'x 109.0 'y 96.0 'hp 70 'max-hp 70 'shield 70 'max-shield 70)
             (hash 'id 97104 'type 'adept 'x 109.5 'y 96.0 'hp 70 'max-hp 70 'shield 70 'max-shield 70)
             (hash 'id 97105 'type 'adept 'x 112.0 'y 98.0 'hp 70 'max-hp 70 'shield 70 'max-shield 70)
             (hash 'id 97106 'type 'adept 'x 112.5 'y 98.0 'hp 70 'max-hp 70 'shield 70 'max-shield 70)
             ;; Unbound off-screen Adept 97107 MUST be withheld while bound CG 1/2 Adepts fire immediately!
             (hash 'id 97107 'type 'adept 'x 64.0 'y 48.0 'hp 70 'max-hp 70 'shield 70 'max-shield 70))
       (list (hash 'id 97001 'type 'nexus 'x 32.0 'y 32.0 'build-progress 1.0))
       '() '() #:race 'Protoss))
    ;; Even when tactical-command-batch sets requires-viewport? = #t, 2594 uses 'global-hotkey!
    (define cancel-it
      (tactical-batch->intent-cmd
       (tactical-command-batch 'main-army 'control-group #t 'batch-ability-no-target
                               'cancel-adept-phase-shift
                               '(97101 97102 97103 97104 97105 97106 97107)
                               0 #f #f #f)))
    (define r200 (step-human-attention-controller! ctrl fp-ad 200 (list cancel-it)))
    (check-false (fairplay-step-result-wire-camera-action r200))
    (define cmds200 (fairplay-step-result-wire-unit-commands r200))
    (check-equal? (length cmds200) 1)
    (check-equal? (fairplay-unit-cmd-ability-id (car cmds200)) 2594)
    (check-equal? (fairplay-unit-cmd-unit-tags (car cmds200)) '(97101 97102 97103 97104 97105 97106))
    (define aud-c
      (audit-event-trace-fairplay (controller-step-results->trace-events (list (cons 200 r200)) #:initial-cam-xy '(32.0 . 32.0))
                                  300 #:initial-cam-xy '(32.0 . 32.0) #:strict-bot? #t))
    (check-equal? (hash-ref (hash-ref aud-c 'metrics) 'offscreen_viewport_violations) 0)
    (check-true (hash-ref aud-c 'pass)))

  (test-case "Wave 35 (d): Spine (1725 / 1729) & Spore (1727 / 1731) Uproot / Root strictly gated to 'viewport-screen"
    (check-equal? (resolve-symbol-ability-id 'spell 'spine-crawler-uproot) 1725)
    (check-equal? (resolve-symbol-ability-id 'spell 'spine-crawler-root) 1729)
    (check-equal? (resolve-symbol-ability-id 'spell 'spore-crawler-uproot) 1727)
    (check-equal? (resolve-symbol-ability-id 'spell 'spore-crawler-root) 1731)
    (check-equal? (classify-ability-locality 1725 'none) 'viewport-screen)
    (check-equal? (classify-ability-locality 1727 'none) 'viewport-screen)
    (check-equal? (classify-ability-locality 1729 'point) 'viewport-screen)
    (check-equal? (classify-ability-locality 1731 'point) 'viewport-screen)

    (define ctrl (make-human-attention-controller #:profile (make-pro-fairplay-profile 'Zerg)
                                                  #:initial-cam-x 92.0 #:initial-cam-y 64.0))
    (define roaches-10
      (for/list ([i (in-range 10)])
        (hash 'id (+ 98101 i) 'type 'roach 'x (+ 90.0 (* 0.4 i)) 'y 64.0 'hp 145 'max-hp 145)))
    (define fp-up
      (build-frame-perception
       40 roaches-10
       (list (hash 'id 98001 'type 'hatchery 'x 32.0 'y 32.0 'build-progress 1.0)
             (hash 'id 98002 'type 'hatchery 'x 92.0 'y 64.0 'build-progress 1.0)
             (hash 'id 98011 'type 'spine-crawler 'x 35.0 'y 33.0 'build-progress 1.0)
             (hash 'id 98012 'type 'spore-crawler 'x 29.0 'y 31.0 'build-progress 1.0))
       '() '() #:race 'Zerg))
    (define uproot-its
      (list (make-intent-cmd #:source 'macro-ability #:priority 2 #:squad-or-group-id 'spine-reposition
                             #:unit-tags '(98011) #:ability-id 1725 #:target-kind 'none #:target-x 35.0 #:target-y 33.0)
            (make-intent-cmd #:source 'macro-ability #:priority 2 #:squad-or-group-id 'spine-reposition
                             #:unit-tags '(98012) #:ability-id 1727 #:target-kind 'none #:target-x 29.0 #:target-y 31.0)))
    ;; Frame 40: crawlers at Main (32, 32) are off-screen -> withheld while camera jumps!
    (define ru40 (step-human-attention-controller! ctrl fp-up 40 uproot-its))
    (check-null (fairplay-step-result-wire-unit-commands ru40))
    (check-true (fairplay-camera-move? (fairplay-step-result-wire-camera-action ru40)))
    (for ([f '(41 42 43)])
      (check-null (fairplay-step-result-wire-unit-commands (step-human-attention-controller! ctrl fp-up f uproot-its))))
    (define ru44 (step-human-attention-controller! ctrl fp-up 44 uproot-its))
    (check-equal? (sort (map fairplay-unit-cmd-ability-id (fairplay-step-result-wire-unit-commands ru44)) <) '(1725 1727))

    ;; Frame 80 (>= 32f routine dwell): uprooted crawlers arrive at 3rd (92, 64); 1729/1731 withhold, jump, fixate 4f, and fire!
    (define fp-rt
      (build-frame-perception
       80
       (append roaches-10
               (list (hash 'id 98011 'type 'spine-crawler-uprooted 'x 93.0 'y 65.0 'hp 300 'max-hp 300)
                     (hash 'id 98012 'type 'spore-crawler-uprooted 'x 89.0 'y 62.0 'hp 400 'max-hp 400)))
       (list (hash 'id 98001 'type 'hatchery 'x 32.0 'y 32.0 'build-progress 1.0)
             (hash 'id 98002 'type 'hatchery 'x 92.0 'y 64.0 'build-progress 1.0))
       '() '() #:race 'Zerg))
    (define root-its
      (list (make-intent-cmd #:source 'macro-ability #:priority 1 #:squad-or-group-id 'spine-reposition
                             #:unit-tags '(98011) #:ability-id 1729 #:target-kind 'point #:target-x 94.0 #:target-y 66.0)
            (make-intent-cmd #:source 'macro-ability #:priority 1 #:squad-or-group-id 'spine-reposition
                             #:unit-tags '(98012) #:ability-id 1731 #:target-kind 'point #:target-x 89.0 #:target-y 62.0)))
    (define rr80 (step-human-attention-controller! ctrl fp-rt 80 root-its))
    (check-null (fairplay-step-result-wire-unit-commands rr80))
    (for ([f '(81 82 83)])
      (check-null (fairplay-step-result-wire-unit-commands (step-human-attention-controller! ctrl fp-rt f root-its))))
    (define rr84 (step-human-attention-controller! ctrl fp-rt 84 root-its))
    (check-equal? (sort (map fairplay-unit-cmd-ability-id (fairplay-step-result-wire-unit-commands rr84)) <) '(1729 1731))
    (define aud-d
      (audit-event-trace-fairplay
       (controller-step-results->trace-events (list (cons 40 ru40) (cons 44 ru44) (cons 80 rr80) (cons 84 rr84))
                                              #:initial-cam-xy '(92.0 . 64.0))
       200 #:initial-cam-xy '(92.0 . 64.0) #:strict-bot? #t))
    (check-equal? (hash-ref (hash-ref aud-d 'metrics) 'offscreen_viewport_violations) 0)
    (check-equal? (hash-ref (hash-ref aud-d 'metrics) 'fixation_lock_violations) 0))

  (test-case "Wave 35 (e): CG 4 home Nexus casts 3757 ('strategic-recall) onto fixated (recall-tx, recall-ty) while unbound Nexus is withheld"
    (check-equal? (classify-ability-locality 3757 'point) 'viewport-screen)
    (check-equal? (resolve-symbol-ability-id 'macro-ability 'strategic-recall) 3757)

    (define ctrl (make-human-attention-controller #:profile (make-pro-fairplay-profile 'Protoss)
                                                  #:initial-cam-x 32.0 #:initial-cam-y 32.0))
    (define fp-rec
      (build-frame-perception
       40
       (list (hash 'id 99101 'type 'stalker 'x 116.0 'y 112.0 'hp 80 'max-hp 80 'shield 80 'max-shield 80))
       (list (hash 'id 99001 'type 'nexus 'x 32.0 'y 32.0 'energy 65.0 'build-progress 1.0) ; bound in CG 4 on frame 40
             (hash 'id 99002 'type 'nexus 'x 60.0 'y 48.0 'energy 65.0 'build-progress 1.0)) ; unbound off-screen
       '() '() #:race 'Protoss))
    (define recall-bound
      (make-intent-cmd #:source 'macro-ability #:priority 0 #:squad-or-group-id 'strategic-recall
                       #:unit-tags '(99001) #:ability-id 3757 #:target-kind 'point
                       #:target-x 116.0 #:target-y 112.0))
    (define recall-unbound
      (make-intent-cmd #:source 'macro-ability #:priority 0 #:squad-or-group-id 'strategic-recall
                       #:unit-tags '(99002) #:ability-id 3757 #:target-kind 'point
                       #:target-x 116.0 #:target-y 112.0))

    ;; Frame 40: Nexus 99001 syncs into CG 4 at (32, 32), target (116, 112) is off-screen -> withhold & jump to 'strategic-recall!
    (define r40 (step-human-attention-controller! ctrl fp-rec 40 (list recall-bound recall-unbound)))
    (check-null (fairplay-step-result-wire-unit-commands r40))
    (check-true (fairplay-camera-move? (fairplay-step-result-wire-camera-action r40)))
    (check-equal? (attention-feedback-focused-region-id (fairplay-step-result-feedback r40)) 'strategic-recall)
    (for ([f '(41 42 43)])
      (check-null (fairplay-step-result-wire-unit-commands
                   (step-human-attention-controller! ctrl fp-rec f (list recall-bound recall-unbound)))))

    ;; Frame 44: fixated at (116, 112) -> off-screen CG 4 Nexus 99001 casts 3757 while unbound 99002 is withheld!
    (define r44 (step-human-attention-controller! ctrl fp-rec 44 (list recall-bound recall-unbound)))
    (define cmds44 (fairplay-step-result-wire-unit-commands r44))
    (check-equal? (length cmds44) 1)
    (check-equal? (fairplay-unit-cmd-ability-id (car cmds44)) 3757)
    (check-equal? (fairplay-unit-cmd-unit-tags (car cmds44)) '(99001))
    (check-true (emitted-cmd-sig-present? (fairplay-step-result-emitted-cmd-sigs r44) 99001 3757))
    (check-false (emitted-cmd-sig-present? (fairplay-step-result-emitted-cmd-sigs r44) 99002 3757))
    (define aud-e
      (audit-event-trace-fairplay (controller-step-results->trace-events (list (cons 40 r40) (cons 44 r44)) #:initial-cam-xy '(32.0 . 32.0))
                                  200 #:initial-cam-xy '(32.0 . 32.0) #:strict-bot? #t))
    (check-equal? (hash-ref (hash-ref aud-e 'metrics) 'offscreen_viewport_violations) 0)
    (check-equal? (hash-ref (hash-ref aud-e 'metrics) 'fixation_lock_violations) 0)
    (check-true (hash-ref aud-e 'pass)))

  (test-case "Wave 37 (a): Watchtower 1.8t stand-pad, 2.8t arrival deadband, 3.5t active MOVE suppression & arrived latch"
    (define towers (list (hash 'id 9991 'type-id 149 'type 'xelnaga-tower 'x 51.0 'y 133.0)))
    (define base-army
      (append
       (for/list ([i (in-range 6)])
         (hash 'id (+ 9101 i) 'type 'stalker 'x 46.0 'y 120.0 'hp 80.0 'shield 80.0 'build-progress 1.0))
       (list (hash 'id 9150 'type 'zealot 'x 45.0 'y 122.0 'hp 100.0 'shield 50.0 'build-progress 1.0))))
    (define-values (wt-ht wt-mvs)
      (evaluate-xelnaga-watchtower-scout-holds
       #:loop 3000 #:base-x 32.0 #:base-y 145.0 #:enemy-x 168.0 #:enemy-y 32.0
       #:neutral-units towers #:ally-units base-army #:enemy-units '()))
    (check-equal? (hash-count wt-ht) 1)
    (check-equal? (length wt-mvs) 1)
    (define mv0 (car wt-mvs))
    (define pad-d (fairplay-dist2d (vector-ref mv0 1) (vector-ref mv0 2) 51.0 133.0))
    (check-true (and (> pad-d 1.75) (< pad-d 1.85)))
    ;; Active MOVE (16) order targeting within 3.5t of (51, 133) suppresses re-emission
    (define enroute-army
      (append (take base-army 6)
              (list (hash 'id 9150 'type 'zealot 'x 47.0 'y 126.0 'hp 100.0 'shield 50.0 'build-progress 1.0
                          'order-ability-id 16 'order-target-x 51.0 'order-target-y 132.0))))
    (define-values (_e-ht e-mvs)
      (evaluate-xelnaga-watchtower-scout-holds
       #:loop 3048 #:base-x 32.0 #:base-y 145.0 #:enemy-x 168.0 #:enemy-y 32.0
       #:neutral-units towers #:ally-units enroute-army #:enemy-units '()
       #:existing-assignments wt-ht))
    (check-null e-mvs)
    ;; Arrived scout stopped at 2.1t (> 1.5t, <= 2.8t) inside capture ring emits 0 repeat moves
    (define arrived-army
      (append (take base-army 6)
              (list (hash 'id 9150 'type 'zealot 'x 50.0 'y 134.8 'hp 100.0 'shield 50.0 'build-progress 1.0))))
    (define-values (_a-ht a-mvs)
      (evaluate-xelnaga-watchtower-scout-holds
       #:loop 3096 #:base-x 32.0 #:base-y 145.0 #:enemy-x 168.0 #:enemy-y 32.0
       #:neutral-units towers #:ally-units arrived-army #:enemy-units '()
       #:existing-assignments wt-ht))
    (check-null a-mvs))

  (test-case "Wave 37 (b): Oracle (2114) recon summon, WarpPrism cargo army-count, and >=2 mixed-caster batch credit"
    ;; 1. WarpPrism cargo passengers count toward live-combat-army-count (= 8)
    (define fp-prism
      (build-frame-perception
       5000
       (list (hash 'id 92101 'type 'zealot 'x 80.0 'y 80.0 'hp 100 'max-hp 100 'shield 50 'max-shield 50)
             (hash 'id 92102 'type 'zealot 'x 80.5 'y 80.0 'hp 100 'max-hp 100 'shield 50 'max-shield 50)
             (hash 'id 92103 'type 'stalker 'x 81.0 'y 80.0 'hp 80 'max-hp 80 'shield 80 'max-shield 80)
             (hash 'id 92104 'type 'stalker 'x 81.5 'y 80.0 'hp 80 'max-hp 80 'shield 80 'max-shield 80)
             (hash 'id 92105 'type 'sentry 'x 82.0 'y 80.0 'hp 40 'max-hp 40 'shield 40 'max-shield 40)
             (hash 'id 92200 'type 'warp-prism 'x 82.5 'y 80.0 'hp 80 'max-hp 80 'shield 100 'max-shield 100
                   'cargo-space-taken 8
                   'passengers (list (hash 'id 92106 'type 'zealot 'hp 150 'max-hp 150)
                                     (hash 'id 92107 'type 'zealot 'hp 150 'max-hp 150)
                                     (hash 'id 92108 'type 'immortal 'hp 300 'max-hp 300)
                                     (hash 'id 92109 'type 'stalker 'hp 160 'max-hp 160))))
       '() '() '() #:race 'Protoss))
    (check-equal? (live-combat-army-count fp-prism) 9) ; 4 Gateway + 1 Sentry + 4 WarpPrism cargo passengers = 9
    ;; Mixed 4 combat + 1 Sentry batch is credited as 5 tags in both selection-batcher and audit-event-trace-fairplay
    (define ctrl-m (make-human-attention-controller #:profile (make-pro-fairplay-profile 'Protoss)
                                                    #:initial-cam-x 81.0 #:initial-cam-y 80.0))
    (define r-mix
      (step-human-attention-controller!
       ctrl-m fp-prism 5000
       (list (make-intent-cmd #:source 'tactical-viewport #:priority 2 #:squad-or-group-id 'main-army
                              #:unit-tags '(92101 92102 92103 92104 92105) #:ability-id 16
                              #:target-kind 'point #:target-x 86.0 #:target-y 82.0))))
    (check-equal? (length (fairplay-step-result-wire-unit-commands r-mix)) 1)
    (define aud-mix
      (audit-event-trace-fairplay
       (controller-step-results->trace-events (list (cons 5000 r-mix)) #:initial-cam-xy '(81.0 . 80.0))
       5100 #:initial-cam-xy '(81.0 . 80.0)
       #:non-combat-tags (seteqv 92105 92200)
       #:combat-tags (seteqv 92101 92102 92103 92104 92105)
       #:combat-army-count 8 #:strict-bot? #t))
    (check-equal? (hash-ref (hash-ref aud-mix 'metrics) 'avg_combat_batch_tags) 5.0)
    (check-true (hash-ref aud-mix 'pass))

    ;; 2. Runtime Protoss peacetime recon summon emits hallucination-oracle (2114), not Phoenix (154)
    (define rt-rec (make-live-bot-runtime #:race 'Protoss))
    (void (step-live-bot-runtime! rt-rec (hash 'frame 4 'race 'Protoss 'base-x 32.0 'base-y 32.0)))
    (define res-rec
      (step-live-bot-runtime!
       rt-rec
       (hash 'frame 4800 'race 'Protoss 'enemy-race 'Zerg
             'minerals 300 'gas 150 'supply-used 44 'supply-cap 62
             'base-x 32.0 'base-y 32.0 'natural-x 52.0 'natural-y 36.0 'enemy-x 160.0 'enemy-y 160.0
             'ally-buildings (list (hash 'id 92301 'type 'nexus 'x 32.0 'y 32.0 'hp 1000 'max-hp 1000 'build-progress 1.0)
                                   (hash 'id 92302 'type 'nexus 'x 52.0 'y 36.0 'hp 1000 'max-hp 1000 'build-progress 1.0))
             'ally-units (list (hash 'id 92310 'type 'sentry 'x 34.0 'y 33.0 'hp 40 'max-hp 40 'shield 40 'max-shield 40
                                     'energy 125.0 'build-progress 1.0)))))
    (define wire-rec (fairplay-step-result->sc2-raw-actions (hash-ref res-rec 'fairplay-step-result)))
    (check-true (ormap (lambda (c) (and (sc2-raw-unit-command? c) (= (sc2-raw-unit-command-ability-id c) 2114))) wire-rec))
    (check-false (ormap (lambda (c) (and (sc2-raw-unit-command? c) (= (sc2-raw-unit-command-ability-id c) 154))) wire-rec)))

  (test-case "Wave 37 (c): Zerg CG 4 Larva priority & 0.89 unbound Hatchery producer salience"
    ;; 1. Unbound off-screen completed Zerg Hatchery gets 0.89 UNBOUND-PRODUCER-SYNC-SALIENCE (> 0.80 P1 contention)
    (define ctrl-zh (make-human-attention-controller #:profile (make-pro-fairplay-profile 'Zerg)
                                                     #:initial-cam-x 32.0 #:initial-cam-y 32.0))
    (attention-controller-bind-control-group! ctrl-zh 4 '(93001))
    (define fp-zh
      (build-frame-perception
       40 '()
       (list (hash 'id 93001 'type 'hatchery 'x 32.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0)
             (hash 'id 93002 'type 'hatchery 'x 88.0 'y 64.0 'hp 1500 'max-hp 1500 'build-progress 1.0))
       '() '() #:race 'Zerg))
    (define r-zh
      (step-human-attention-controller!
       ctrl-zh fp-zh 40 '()
       (list (make-camera-bid #:region-id 'base-main #:focus-x 32.0 #:focus-y 32.0 #:salience 0.80 #:min-dwell-loops 16))))
    (check-equal? (attention-feedback-focused-region-id (fairplay-step-result-feedback r-zh)) 'unbound-macro-sync)

    ;; 2. Runtime prioritizes Larva at bound CG 4 Hatchery ahead of closer Larva at unbound off-screen Hatchery
    (define rt-zl (make-live-bot-runtime #:race 'Zerg))
    (define drones-20
      (for/list ([i (in-range 20)])
        (hash 'id (+ 93301 i) 'type 'drone 'x 30.0 'y 32.0 'hp 40 'max-hp 40)))
    (define queens-4
      (for/list ([i (in-range 4)])
        (hash 'id (+ 93401 i) 'type 'queen 'x 33.0 'y 32.0 'hp 175 'max-hp 175)))
    (define bldgs-zl
      (list (hash 'id 93001 'type 'hatchery 'x 32.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0)
            (hash 'id 93002 'type 'hatchery 'x 58.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0)
            (hash 'id 93003 'type 'hatchery 'x 96.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0)
            (hash 'id 93004 'type 'spawning-pool 'x 35.0 'y 34.0 'hp 1000 'max-hp 1000 'build-progress 1.0)))
    (void (step-live-bot-runtime! rt-zl (hash 'frame 4 'race 'Zerg 'base-x 32.0 'base-y 32.0)))
    (define ctrl-zl (rt-attention-controller rt-zl))
    (attention-controller-bind-control-group! ctrl-zl 4 '(93001 93003) #:append? #f) ; Main & 3rd bound; Nat 93002 unbound!
    (define res-zl
      (step-live-bot-runtime!
       rt-zl
       (hash 'frame 8000 'race 'Zerg 'enemy-race 'Protoss
             'minerals 400 'gas 0 'supply-used 30 'supply-cap 52 'larva-count 4
             'mineral-harvesters 20 'vespene-harvesters 0
             'base-x 32.0 'base-y 32.0 'natural-x 58.0 'natural-y 32.0 'enemy-x 160.0 'enemy-y 160.0
             'ally-buildings bldgs-zl
             'ally-units (append drones-20 queens-4
                                 (list (hash 'id 93101 'type 'larva 'x 59.0 'y 32.0 'hp 25 'max-hp 25) ; closer, unbound 93002
                                       (hash 'id 93102 'type 'larva 'x 59.5 'y 32.0 'hp 25 'max-hp 25)
                                       (hash 'id 93201 'type 'larva 'x 97.0 'y 32.0 'hp 25 'max-hp 25) ; farther, bound 93003
                                       (hash 'id 93202 'type 'larva 'x 97.5 'y 32.0 'hp 25 'max-hp 25))))))
    (define wire-zl (fairplay-step-result->sc2-raw-actions (hash-ref res-zl 'fairplay-step-result)))
    (define morph-cmds
      (filter (lambda (c) (and (sc2-raw-unit-command? c) (memv (sc2-raw-unit-command-ability-id c) '(1342 1343 1344))))
              wire-zl))
    (check-true (pair? morph-cmds))
    (check-true (and (ormap (lambda (c) (or (memv 93201 (sc2-raw-unit-command-unit-tags c))
                                            (memv 93202 (sc2-raw-unit-command-unit-tags c))))
                            morph-cmds)
                     #t)))

  (test-case "Wave 37 (d): Post-cheese (>= 210.0s, posture != cheese-commit) stranded proxy Barracks lifts (3679) and lands home (3678)"
    (define rt-prx (make-live-bot-runtime #:race 'Terran))
    (define (mk-prx-obs f flying?)
      (hash 'frame f 'race 'Terran 'enemy-race 'Protoss
            'minerals 200 'gas 50 'supply-used 34 'supply-cap 46
            'mineral-harvesters 24 'vespene-harvesters 3
            'base-x 32.0 'base-y 32.0 'natural-x 52.0 'natural-y 36.0 'enemy-x 160.0 'enemy-y 160.0
            'ally-buildings (list (hash 'id 94001 'type 'orbital-command 'x 32.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0 'order-count 1)
                                  (hash 'id 94002 'type 'orbital-command 'x 52.0 'y 36.0 'hp 1500 'max-hp 1500 'build-progress 1.0 'order-count 1)
                                  (hash 'id 94010 'type (if flying? 'barracks-flying 'barracks)
                                        'x 98.0 'y 96.0 'hp 1000 'max-hp 1000 'build-progress 1.0
                                        'flying? flying? 'order-count 0))
            'ally-units (for/list ([i (in-range 12)])
                          (hash 'id (+ 94101 i) 'type 'scv 'x 30.0 'y 32.0 'hp 45 'max-hp 45))))
    (define lifted? #f)
    (for ([f '(4720 4724 4728 4732 4736)])
      (define r (step-live-bot-runtime! rt-prx (mk-prx-obs f #f)))
      (define w (fairplay-step-result->sc2-raw-actions (hash-ref r 'fairplay-step-result)))
      (when (ormap (lambda (c) (and (sc2-raw-unit-command? c)
                                    (= (sc2-raw-unit-command-ability-id c) 3679)
                                    (memv 94010 (sc2-raw-unit-command-unit-tags c))))
                   w)
        (set! lifted? #t)))
    (check-true lifted? "Expected post-cheese stranded proxy Barracks 94010 to lift (3679)")
    (define landed? #f)
    (for ([f '(4768 4772 4776 4780)])
      (define r (step-live-bot-runtime! rt-prx (mk-prx-obs f #t)))
      (define w (fairplay-step-result->sc2-raw-actions (hash-ref r 'fairplay-step-result)))
      (when (ormap (lambda (c) (and (sc2-raw-unit-command? c)
                                    (= (sc2-raw-unit-command-ability-id c) 3678)
                                    (memv 94010 (sc2-raw-unit-command-unit-tags c))))
                   w)
        (set! landed? #t)))
    (check-true landed? "Expected flying proxy Barracks 94010 to land home (3678)"))

  (test-case "Wave 37 (e): Off-screen Pass 0d Lurker Burrow (2108) and ThorAP (2362) execute ONLY for bound CG 1..3 units without camera jump"
    (for ([ab-id '(2108 2362)])
      (check-true (set-member? GLOBAL-HOTKEY-NONE-IDS ab-id))
      (check-true (set-member? GLOBAL-MACRO-NONE-ABILITY-IDS ab-id))
      (check-equal? (classify-ability-locality ab-id 'none) 'global-hotkey))
    (define ctrl-z (make-human-attention-controller #:profile (make-pro-fairplay-profile 'Zerg)
                                                    #:initial-cam-x 32.0 #:initial-cam-y 32.0))
    (attention-controller-bind-control-group! ctrl-z 1 '(95101 95102))
    (define fp-z
      (build-frame-perception
       240
       (list (hash 'id 95101 'type 'lurker 'x 96.0 'y 68.0 'hp 200 'max-hp 200)
             (hash 'id 95102 'type 'lurker 'x 96.6 'y 68.0 'hp 200 'max-hp 200)
             (hash 'id 95103 'type 'lurker 'x 97.2 'y 68.0 'hp 200 'max-hp 200)
             (hash 'id 95201 'type 'thor 'x 98.0 'y 68.0 'hp 400 'max-hp 400))
       '() '() '()))
    (define tb-lk (tactical-command-batch 'main-army 'control-group #f 'batch-ability-no-target 'lurker-burrow '(95101 95102 95103) 0 #f #f #f))
    (define tb-th (tactical-command-batch 'main-army 'control-group #f 'batch-ability-no-target 'morph-thor-high-impact '(95201) 0 #f #f #f))
    (define res-z
      (step-human-attention-controller!
       ctrl-z fp-z 240
       (list (tactical-batch->intent-cmd tb-lk)
             (tactical-batch->intent-cmd tb-th))))
    (check-false (fairplay-step-result-wire-camera-action res-z))
    (define cmds-z (fairplay-step-result-wire-unit-commands res-z))
    (check-equal? (length cmds-z) 1)
    (check-equal? (fairplay-unit-cmd-ability-id (car cmds-z)) 2108)
    (check-equal? (fairplay-unit-cmd-unit-tags (car cmds-z)) '(95101 95102)))

  (test-case "Wave 38 (a): base-expand 32f overdue wait, <24f transient flicker persistence, and 48f/16f non-home-breach combat glance"
    ;; 1. Calm off-screen base-expand (1152) with a 12f (<24f) mineral-flicker gap at frames 16..24
    ;;    retains wait-ht['base-expand] (since=4) and jumps at frame 36 (32f wait), placing 1152 at frame 40!
    (define ctrl-exp (make-human-attention-controller #:profile (make-pro-fairplay-profile 'Zerg)
                                                      #:initial-cam-x 32.0 #:initial-cam-y 32.0))
    (define exp-it
      (make-intent-cmd #:source 'macro-build #:priority 2 #:squad-or-group-id 'base-expand
                       #:unit-tags '(96011) #:ability-id 1152 #:target-kind 'point
                       #:target-x 84.0 #:target-y 96.0))
    (define calm-jump-f #f)
    (define calm-place-f #f)
    (for ([frame (in-range 4 64 4)] #:unless calm-place-f)
      (define on-hold
        (list (make-camera-bid #:region-id 'base-main #:focus-x 32.0 #:focus-y 32.0
                               #:salience 0.85 #:min-dwell-loops 24)))
      (define cur-its (if (memv frame '(16 20)) '() (list exp-it)))
      (define r (step-human-attention-controller! ctrl-exp #f frame cur-its on-hold))
      (define wcam (fairplay-step-result-wire-camera-action r))
      (when (and (fairplay-camera-move? wcam) (not calm-jump-f)
                 (< (fairplay-dist2d (fairplay-camera-move-cam-x wcam) (fairplay-camera-move-cam-y wcam) 84.0 96.0) 2.0))
        (set! calm-jump-f frame))
      (for ([c (in-list (fairplay-step-result-wire-unit-commands r))])
        (when (= (fairplay-unit-cmd-ability-id c) 1152)
          (set! calm-place-f frame))))
    (check-equal? calm-jump-f 36)
    (check-equal? calm-place-f 40)

    ;; 2. Under active non-home-breach combat ('main-army crisis on-screen, SPM <= 38.0),
    ;;    off-screen base-expand with a 1-step flicker at frame 24 still wins a 16f glance at wait >= 48f (frame 52)!
    (define ctrl-cbt (make-human-attention-controller #:profile (make-pro-fairplay-profile 'Zerg)
                                                      #:initial-cam-x 120.0 #:initial-cam-y 120.0))
    (define cbt-jump-f #f)
    (define cbt-place-f #f)
    (define cbt-return-f #f)
    (for ([frame (in-range 4 100 4)])
      (define army-bid
        (list (make-camera-bid #:region-id 'main-army #:focus-x 120.0 #:focus-y 120.0
                               #:salience 0.96 #:urgent-crisis? #t #:min-dwell-loops 24)))
      (define cur-its
        (if (or cbt-place-f (= frame 24)) '() (list exp-it)))
      (define r (step-human-attention-controller! ctrl-cbt #f frame cur-its army-bid))
      (define wcam (fairplay-step-result-wire-camera-action r))
      (define fb (fairplay-step-result-feedback r))
      (when (and (fairplay-camera-move? wcam) (not cbt-jump-f)
                 (< (fairplay-dist2d (fairplay-camera-move-cam-x wcam) (fairplay-camera-move-cam-y wcam) 84.0 96.0) 2.0))
        (set! cbt-jump-f frame)
        (check-equal? (attention-feedback-dwell-remaining-loops fb) OVERDUE-MACRO-GLANCE-DWELL-LOOPS))
      (for ([c (in-list (fairplay-step-result-wire-unit-commands r))])
        (when (= (fairplay-unit-cmd-ability-id c) 1152)
          (set! cbt-place-f frame)))
      (when (and cbt-place-f (not cbt-return-f) (> frame cbt-place-f)
                 (< (fairplay-dist2d (attention-feedback-cam-x fb) (attention-feedback-cam-y fb) 120.0 120.0) 2.0))
        (set! cbt-return-f frame)))
    (check-equal? cbt-jump-f 52)
    (check-equal? cbt-place-f 56)
    (check-equal? (- cbt-return-f cbt-jump-f) 8))

  (test-case "Wave 38 (b): Nexus Energy Recharge (4126) & Chrono (3755) CG 4 remote locality vs unbound off-screen Nexus withholding"
    (define ctrl-p (make-human-attention-controller #:profile (make-pro-fairplay-profile 'Protoss)
                                                    #:initial-cam-x 92.0 #:initial-cam-y 64.0))
    ;; Bind home Nexus 96001 in CG 4; leave newly completed 3rd Nexus 96002 unbound off-screen at (60, 36)!
    (attention-controller-bind-control-group! ctrl-p 4 '(96001))
    (define fp-p
      (build-frame-perception
       200
       (list (hash 'id 96101 'type 'sentry 'x 90.0 'y 63.0 'hp 40 'max-hp 40 'shield 40 'max-shield 40 'energy 35.0))
       (list (hash 'id 96001 'type 'nexus 'x 32.0 'y 32.0 'hp 1000 'max-hp 1000 'energy 65.0 'build-progress 1.0)
             (hash 'id 96002 'type 'nexus 'x 60.0 'y 36.0 'hp 1000 'max-hp 1000 'energy 65.0 'build-progress 1.0)
             (hash 'id 96010 'type 'gateway 'x 91.0 'y 64.0 'hp 500 'max-hp 500 'build-progress 1.0 'order-count 1))
       '() '() #:race 'Protoss))
    ;; 1. Unbound off-screen Nexus 96002 MUST be withheld from casting 4126 or 3755 before CG 4 sync (0 leaks!)
    (define r-unbound
      (step-human-attention-controller!
       ctrl-p fp-p 200
       (list (make-intent-cmd #:source 'macro-ability #:priority 1 #:squad-or-group-id 'base-macro-2
                              #:unit-tags '(96002) #:ability-id 4126 #:target-kind 'unit
                              #:target-x 90.0 #:target-y 63.0 #:target-unit-tag 96101)
             (make-intent-cmd #:source 'macro-ability #:priority 1 #:squad-or-group-id 'base-macro-2
                              #:unit-tags '(96002) #:ability-id 3755 #:target-kind 'unit
                              #:target-x 91.0 #:target-y 64.0 #:target-unit-tag 96010))
       (list (make-camera-bid #:region-id 'main-army #:focus-x 92.0 #:focus-y 64.0
                              #:salience 0.96 #:urgent-crisis? #t #:min-dwell-loops 24))))
    (check-null (fairplay-step-result-wire-unit-commands r-unbound))

    ;; 2. Bound CG 4 home Nexus 96001 casts 4126 directly onto front-line Sentry 96101 inside fixated combat viewport!
    (define r-bound
      (step-human-attention-controller!
       ctrl-p fp-p 204
       (list (make-intent-cmd #:source 'macro-ability #:priority 1 #:squad-or-group-id 'base-macro-1
                              #:unit-tags '(96001) #:ability-id 4126 #:target-kind 'unit
                              #:target-x 90.0 #:target-y 63.0 #:target-unit-tag 96101))
       (list (make-camera-bid #:region-id 'main-army #:focus-x 92.0 #:focus-y 64.0
                              #:salience 0.96 #:urgent-crisis? #t #:min-dwell-loops 24))))
    (define cmds-b (fairplay-step-result-wire-unit-commands r-bound))
    (check-equal? (length cmds-b) 1)
    (check-equal? (fairplay-unit-cmd-ability-id (car cmds-b)) 4126)
    (check-equal? (fairplay-unit-cmd-unit-tags (car cmds-b)) '(96001))
    (check-equal? (fairplay-unit-cmd-target-unit-tag (car cmds-b)) 96101))

  (test-case "Wave 39 (a): Starved CG 8 upgrade-bay unbound-sync (>= 268f, SPM <= 39.0) beats high-salience on-screen combat crisis (unless last TownHall dying)"
    (check-equal? STARVED-UNBOUND-SYNC-OVERRIDE-WAIT-LOOPS 268)
    (check-equal? STARVED-UNBOUND-SYNC-OVERRIDE-MAX-SPM 55.0)
    (define ctrl-u (make-human-attention-controller #:profile (make-pro-fairplay-profile 'Terran)
                                                    #:initial-cam-x 120.0 #:initial-cam-y 120.0))
    (attention-controller-bind-control-group! ctrl-u 4 '(97001 97002))
    (define marines-10
      (for/list ([i (in-range 10)])
        (hash 'id (+ 97101 i) 'type 'marine 'x (+ 118.0 (* 0.4 i)) 'y 120.0 'hp 45 'max-hp 45)))
    (define fp-u
      (build-frame-perception
       100 marines-10
       (list (hash 'id 97001 'type 'orbital-command 'x 32.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0)
             (hash 'id 97002 'type 'orbital-command 'x 62.0 'y 36.0 'hp 1500 'max-hp 1500 'build-progress 1.0)
             (hash 'id 97011 'type 'engineering-bay 'x 34.0 'y 34.0 'hp 850 'max-hp 850 'build-progress 1.0)
             (hash 'id 97012 'type 'armory 'x 36.0 'y 35.0 'hp 750 'max-hp 750 'build-progress 1.0))
       (list (hash 'id 97901 'type 'siege-tank-sieged 'x 131.0 'y 120.0 'hp 175 'max-hp 175))
       '() #:race 'Terran))
    (define sync-jump-f #f)
    (define cg8-bound-f #f)
    (define return-combat-f #f)
    (define rec-u '())
    (for ([frame (in-range 100 432 4)])
      ;; Salience 1.48 (> 1.36 - 0.08 = 1.28) previously starved CG 8 binding indefinitely!
      (define crisis-bids
        (list (make-camera-bid #:region-id 'main-army #:focus-x 120.0 #:focus-y 120.0
                               #:salience 1.48 #:urgent-crisis? #t #:min-dwell-loops 24)))
      (define rf (step-human-attention-controller! ctrl-u fp-u frame '() crisis-bids))
      (set! rec-u (cons (cons frame rf) rec-u))
      (define wcam (fairplay-step-result-wire-camera-action rf))
      (define fb (fairplay-step-result-feedback rf))
      (define cg8 (hash-ref (attention-feedback-bound-control-group-tags fb) 8 '()))
      (when (and (fairplay-camera-move? wcam) (not sync-jump-f)
                 (< (fairplay-dist2d (fairplay-camera-move-cam-x wcam) (fairplay-camera-move-cam-y wcam) 35.0 34.5) 4.0))
        (set! sync-jump-f frame)
        (check-equal? (attention-feedback-dwell-remaining-loops fb) OVERDUE-MACRO-GLANCE-DWELL-LOOPS))
      (when (and (not cg8-bound-f) (memv 97011 cg8) (memv 97012 cg8))
        (set! cg8-bound-f frame))
      (when (and cg8-bound-f (not return-combat-f) (> frame cg8-bound-f)
                 (< (fairplay-dist2d (attention-feedback-cam-x fb) (attention-feedback-cam-y fb) 120.0 120.0) 2.0))
        (set! return-combat-f frame)))
    (check-equal? sync-jump-f 368)
    (check-equal? cg8-bound-f 372)
    (check-equal? (- return-combat-f sync-jump-f) 8)
    ;; Bound CG 8 upgrade bays now fire research off-screen at 0 SPM during combat!
    (define r-upg
      (step-human-attention-controller!
       ctrl-u fp-u 436
       (list (make-intent-cmd #:source 'macro-train #:priority 1 #:squad-or-group-id 'cg-macro-prod
                              #:unit-tags '(97011) #:ability-id 652 #:target-kind 'none)
             (make-intent-cmd #:source 'macro-train #:priority 1 #:squad-or-group-id 'cg-macro-prod
                              #:unit-tags '(97012) #:ability-id 855 #:target-kind 'none))
       (list (make-camera-bid #:region-id 'main-army #:focus-x 120.0 #:focus-y 120.0
                              #:salience 1.48 #:urgent-crisis? #t #:min-dwell-loops 24))))
    (check-equal? (sort (map fairplay-unit-cmd-ability-id (fairplay-step-result-wire-unit-commands r-upg)) <) '(652 855))
    (define aud-u
      (audit-event-trace-fairplay (controller-step-results->trace-events (reverse rec-u) #:initial-cam-xy '(120.0 . 120.0))
                                  440 #:initial-cam-xy '(120.0 . 120.0) #:combat-army-count 10 #:strict-bot? #t))
    (check-equal? (hash-ref (hash-ref aud-u 'metrics) 'short_dwell_violations) 0)
    (check-equal? (hash-ref (hash-ref aud-u 'metrics) 'fixation_lock_violations) 0)

    ;; Last surviving TownHall actively dying under <=14.0t breach NEVER yields camera to distant unbound bay
    (define ctrl-ls (make-human-attention-controller #:profile (make-pro-fairplay-profile 'Terran)
                                                     #:initial-cam-x 34.0 #:initial-cam-y 32.0))
    (define fp-ls
      (build-frame-perception
       100 '()
       (list (hash 'id 97501 'type 'command-center 'x 32.0 'y 32.0 'hp 400.0 'max-hp 1500.0 'build-progress 1.0)
             (hash 'id 97512 'type 'armory 'x 96.0 'y 32.0 'hp 750.0 'max-hp 750.0 'build-progress 1.0))
       (list (hash 'id 97999 'type 'roach 'x 36.0 'y 32.0 'hp 145.0 'max-hp 145.0))
       '() #:race 'Terran))
    (for ([frame (in-range 100 420 4)])
      (define rls
        (step-human-attention-controller!
         ctrl-ls fp-ls frame '()
         (list (make-camera-bid #:region-id 'home-defense #:focus-x 34.0 #:focus-y 32.0
                                #:salience 1.48 #:urgent-crisis? #t #:min-dwell-loops 24))))
      (check-equal? (attention-feedback-cam-x (fairplay-step-result-feedback rls)) 34.0)))

  (test-case "Wave 39 (b): 24f transient mineral-flicker wait retention & 16f combat glance for 'base-build, 'remote-build & 'base-warp"
    (check-equal? TRANSIENT-BUILD-WAIT-KEEP-LOOPS 24)
    ;; 1. Off-screen 'base-build (Armory 331) with <24f mineral flickers at frames 20, 24 & 40
    ;;    wins a 16f combat glance at wait >= 48f (frame 52), places 331 at 56, and returns at 68!
    (define ctrl-bb (make-human-attention-controller #:profile (make-pro-fairplay-profile 'Terran)
                                                     #:initial-cam-x 120.0 #:initial-cam-y 120.0))
    (define arm-it
      (make-intent-cmd #:source 'macro-build #:priority 2 #:squad-or-group-id 'base-build
                       #:unit-tags '(97201) #:ability-id 331 #:target-kind 'point
                       #:target-x 36.0 #:target-y 34.0))
    (define bb-jump-f #f)
    (define bb-place-f #f)
    (define bb-ret-f #f)
    (for ([frame (in-range 4 96 4)])
      (define army-bid
        (list (make-camera-bid #:region-id 'main-army #:focus-x 120.0 #:focus-y 120.0
                               #:salience 1.32 #:urgent-crisis? #t #:min-dwell-loops 24)))
      (define cur-its (if (or bb-place-f (memv frame '(20 24 40))) '() (list arm-it)))
      (define r (step-human-attention-controller! ctrl-bb #f frame cur-its army-bid))
      (define wcam (fairplay-step-result-wire-camera-action r))
      (define fb (fairplay-step-result-feedback r))
      (when (and (fairplay-camera-move? wcam) (not bb-jump-f)
                 (< (fairplay-dist2d (fairplay-camera-move-cam-x wcam) (fairplay-camera-move-cam-y wcam) 36.0 34.0) 2.0))
        (set! bb-jump-f frame)
        (check-equal? (attention-feedback-dwell-remaining-loops fb) OVERDUE-MACRO-GLANCE-DWELL-LOOPS))
      (for ([c (in-list (fairplay-step-result-wire-unit-commands r))])
        (when (= (fairplay-unit-cmd-ability-id c) 331) (set! bb-place-f frame)))
      (when (and bb-place-f (not bb-ret-f) (> frame bb-place-f)
                 (< (fairplay-dist2d (attention-feedback-cam-x fb) (attention-feedback-cam-y fb) 120.0 120.0) 2.0))
        (set! bb-ret-f frame)))
    (check-equal? bb-jump-f 52)
    (check-equal? bb-place-f 56)
    (check-equal? (- bb-ret-f bb-jump-f) 8)

    ;; 2. Off-screen 'base-warp (1414) with <24f flicker at frames 28..32 wins 16f combat glance at 60f wait (frame 64)
    (define ctrl-wp (make-human-attention-controller #:profile (make-pro-fairplay-profile 'Protoss)
                                                     #:initial-cam-x 120.0 #:initial-cam-y 120.0))
    (define wp-it
      (make-intent-cmd #:source 'macro-warp #:priority 1 #:squad-or-group-id 'base-warp
                       #:unit-tags '(97301 97302) #:ability-id 1414 #:target-kind 'point
                       #:target-x 34.0 #:target-y 34.0))
    (define wp-jump-f #f)
    (define wp-fire-f #f)
    (define wp-ret-f #f)
    (for ([frame (in-range 4 108 4)])
      (define army-bid
        (list (make-camera-bid #:region-id 'main-army #:focus-x 120.0 #:focus-y 120.0
                               #:salience 1.32 #:urgent-crisis? #t #:min-dwell-loops 24)))
      (define cur-its (if (or wp-fire-f (memv frame '(28 32))) '() (list wp-it)))
      (define r (step-human-attention-controller! ctrl-wp #f frame cur-its army-bid))
      (define wcam (fairplay-step-result-wire-camera-action r))
      (define fb (fairplay-step-result-feedback r))
      (when (and (fairplay-camera-move? wcam) (not wp-jump-f)
                 (< (fairplay-dist2d (fairplay-camera-move-cam-x wcam) (fairplay-camera-move-cam-y wcam) 34.0 34.0) 2.0))
        (set! wp-jump-f frame))
      (for ([c (in-list (fairplay-step-result-wire-unit-commands r))])
        (when (= (fairplay-unit-cmd-ability-id c) 1414) (set! wp-fire-f frame)))
      (when (and wp-fire-f (not wp-ret-f) (> frame wp-fire-f)
                 (< (fairplay-dist2d (attention-feedback-cam-x fb) (attention-feedback-cam-y fb) 120.0 120.0) 2.0))
        (set! wp-ret-f frame)))
    (check-equal? wp-jump-f 64)
    (check-equal? wp-fire-f 68)
    (check-equal? (- wp-ret-f wp-jump-f) 8))

  (test-case "Wave 39 (c): Dynamic base-1..12 economy glance regions & base-6 urgent evacuation under offscreen-combat-crisis?"
    (define ctrl-b6 (make-human-attention-controller #:profile (make-pro-fairplay-profile 'Zerg)
                                                     #:initial-cam-x 32.0 #:initial-cam-y 32.0))
    ;; Camera starts on base-1 (32, 32) while off-screen main-army crisis is at (96, 132)
    ;; and 6th base ('base-6) at (140, 48) emits an urgent offline-base-evac saturation directive!
    (define evac-it
      (sat-cmd->intent-cmd
       (sat-directive 'harvest-gather '(97601 97602) 97699 #t 'offline-base-evac)
       140.0 48.0 #:base-id 'base-6))
    (define b6-evac-f #f)
    (define rec-b6 '())
    (for ([frame (in-range 4 280 4)])
      (define bids
        (list (make-camera-bid #:region-id 'base-1 #:focus-x 32.0 #:focus-y 32.0
                               #:salience 1.12 #:urgent-crisis? #f #:min-dwell-loops 16)
              (make-camera-bid #:region-id 'main-army #:focus-x 96.0 #:focus-y 132.0
                               #:salience 1.02 #:urgent-crisis? #t #:min-dwell-loops 24)))
      (define r (step-human-attention-controller! ctrl-b6 #f frame (if b6-evac-f '() (list evac-it)) bids))
      (set! rec-b6 (cons (cons frame r) rec-b6))
      (for ([c (in-list (fairplay-step-result-wire-unit-commands r))])
        (when (and (= (fairplay-unit-cmd-ability-id c) 3666)
                   (= (fairplay-unit-cmd-target-unit-tag c) 97699))
          (set! b6-evac-f frame))))
    (check-true (integer? b6-evac-f) "Expected base-6 urgent offline-base-evac glance to fire during combat crisis")
    (define aud-b6
      (audit-event-trace-fairplay (controller-step-results->trace-events (reverse rec-b6) #:initial-cam-xy '(32.0 . 32.0))
                                  280 #:initial-cam-xy '(32.0 . 32.0) #:strict-bot? #t))
    (check-equal? (hash-ref (hash-ref aud-b6 'metrics) 'short_dwell_violations) 0)
    (check-equal? (hash-ref (hash-ref aud-b6 'metrics) 'offscreen_viewport_violations) 0))

  (test-case "An offscreen Hold can only reach the Marines already on a control group"
    (define profile (make-pro-fairplay-profile 'Terran))
    (define tags '(1 2 3 4 5 6))
    (define fp
      (build-frame-perception
       200 (cons (hash 'id 7 'type 'siege-tank-sieged 'x 94.0 'y 72.0 'hp 175 'max-hp 175)
                 (for/list ([t tags])
                   (hash 'id t 'type 'marine 'x (+ 96.0 t) 'y 72.0 'hp 45 'max-hp 45)))
       '() '() '() #:race 'Terran))
    (define intent
      (tactical-batch->intent-cmd
       (tactical-command-batch 'reinforce-staging 'control-group #f 'batch-hold 'hold-position
                               tags 0 #f #f #f)))
    (define (issue members expected-events)
      (define ctrl (make-human-attention-controller #:profile profile #:initial-cam-x 32.0 #:initial-cam-y 32.0))
      (when members (attention-controller-bind-control-group! ctrl 1 members))
      (define result (step-human-attention-controller! ctrl fp 200 (list intent)))
      (check-false (fairplay-step-result-wire-camera-action result))
      (check-equal? (fairplay-telemetry-total-replay-apm-events (fairplay-step-result-telemetry result))
                    expected-events)
      (for/list ([cmd (in-list (fairplay-step-result-wire-unit-commands result))])
        (list (fairplay-unit-cmd-ability-id cmd) (fairplay-unit-cmd-target-kind cmd)
              (fairplay-unit-cmd-unit-tags cmd))))
    (check-equal? (issue #f 0) '())
    ;; One recall and one Hold, with the sixth Marine still unselected.
    (check-equal? (issue '(1 2 3 4 5) 2) '((18 none (1 2 3 4 5))))
    ;; Tab cannot restrict Hold. Isolate the Marines by portrait first.
    (check-equal? (issue '(1 2 3 4 5 7) 3) '((18 none (1 2 3 4 5)))))

  (test-case "Wave 39 (d): Bound-CG off-screen mode-unroot & Prism-phase hotkeys (390, 2560, 2110, 2097, 1528, 1530) at 0 SPM"
    (for ([ab-id '(390 1528 1530 2097 2110 2560)])
      (check-true (set-member? GLOBAL-HOTKEY-NONE-IDS ab-id))
      (check-true (set-member? GLOBAL-MACRO-NONE-ABILITY-IDS ab-id))
      (check-equal? (classify-ability-locality ab-id 'none) 'global-hotkey))
    (define ctrl-hk (make-human-attention-controller #:profile (make-pro-fairplay-profile 'Terran)
                                                     #:initial-cam-x 32.0 #:initial-cam-y 32.0))
    (attention-controller-bind-control-group! ctrl-hk 1 '(98101 98102 98103 98104))
    (attention-controller-bind-control-group! ctrl-hk 2 '(98201))
    (define fp-hk
      (build-frame-perception
       200
       (list (hash 'id 98101 'type 'siege-tank-sieged 'x 96.0 'y 72.0 'hp 175 'max-hp 175)
             (hash 'id 98111 'type 'siege-tank-sieged 'x 98.0 'y 72.0 'hp 175 'max-hp 175)
             (hash 'id 98102 'type 'liberator-ag 'x 96.5 'y 72.0 'hp 180 'max-hp 180)
             (hash 'id 98112 'type 'liberator-ag 'x 98.5 'y 72.0 'hp 180 'max-hp 180)
             (hash 'id 98103 'type 'lurker-mp-burrowed 'x 97.0 'y 72.0 'hp 200 'max-hp 200)
             (hash 'id 98113 'type 'lurker-mp-burrowed 'x 99.0 'y 72.0 'hp 200 'max-hp 200)
             (hash 'id 98104 'type 'widow-mine-burrowed 'x 97.5 'y 72.0 'hp 90 'max-hp 90)
             (hash 'id 98114 'type 'widow-mine-burrowed 'x 99.5 'y 72.0 'hp 90 'max-hp 90)
             (hash 'id 98201 'type 'warp-prism 'x 132.0 'y 48.0 'hp 80 'max-hp 80 'shield 100 'max-shield 100)
             (hash 'id 98211 'type 'warp-prism 'x 134.0 'y 48.0 'hp 80 'max-hp 80 'shield 100 'max-shield 100))
       '() '() '()))
    (define its-200
      (map tactical-batch->intent-cmd
           (list (tactical-command-batch 'main-army 'control-group #f 'batch-ability-no-target 'unsiege '(98101 98111) 0 #f #f #f)
                 (tactical-command-batch 'main-army 'control-group #f 'batch-ability-no-target 'morph-liberator-aa '(98102 98112) 0 #f #f #f)
                 (tactical-command-batch 'main-army 'control-group #f 'batch-ability-no-target 'lurker-unburrow '(98103 98113) 0 #f #f #f)
                 (tactical-command-batch 'main-army 'control-group #f 'batch-ability-no-target 'widow-mine-unburrow '(98104 98114) 0 #f #f #f)
                 (tactical-command-batch 'harass-prong-a 'control-group #t 'batch-ability-no-target 'morph-warp-prism-phasing '(98201 98211) 0 #f #f #f))))
    (define r200 (step-human-attention-controller! ctrl-hk fp-hk 200 its-200))
    (check-false (fairplay-step-result-wire-camera-action r200))
    (define cmds200 (fairplay-step-result-wire-unit-commands r200))
    (check-equal? (sort (map fairplay-unit-cmd-ability-id cmds200) <) '(390 1528 2097 2110 2560))
    (check-equal? (sort (append-map fairplay-unit-cmd-unit-tags cmds200) <) '(98101 98102 98103 98104 98201))
    ;; Step 224: bound CG 2 WarpPrism unphases back to Transport (1530) off-screen at 0 SPM while unbound 98211 is withheld
    (define r224
      (step-human-attention-controller!
       ctrl-hk fp-hk 224
       (list (tactical-batch->intent-cmd
              (tactical-command-batch 'harass-prong-a 'control-group #f 'batch-ability-no-target 'morph-warp-prism-transport '(98201 98211) 0 #f #f #f)))))
    (check-false (fairplay-step-result-wire-camera-action r224))
    (check-equal? (map fairplay-unit-cmd-ability-id (fairplay-step-result-wire-unit-commands r224)) '(1530))
    (check-equal? (fairplay-unit-cmd-unit-tags (car (fairplay-step-result-wire-unit-commands r224))) '(98201))
    (define aud-hk
      (audit-event-trace-fairplay
       (controller-step-results->trace-events (list (cons 200 r200) (cons 224 r224)) #:initial-cam-xy '(32.0 . 32.0))
       300 #:initial-cam-xy '(32.0 . 32.0) #:strict-bot? #t))
    (check-equal? (hash-ref (hash-ref aud-hk 'metrics) 'offscreen_viewport_violations) 0))

  (test-case "Wave 39 (e): Orbital Supply Drop (255) CG 4 locality & cross-base HARVEST_GATHER (3666) source-worker locality"
    ;; 1. Ability 255 (CALLDOWN_EXTRA_SUPPLIES): bound CG 4 OC -> on-screen Depot succeeds;
    ;;    unbound off-screen OC OR off-screen target Depot is strictly withheld!
    (define ctrl-sd (make-human-attention-controller #:profile (make-pro-fairplay-profile 'Terran)
                                                     #:initial-cam-x 88.0 #:initial-cam-y 64.0))
    (attention-controller-bind-control-group! ctrl-sd 4 '(99001))
    (define fp-sd
      (build-frame-perception
       200 '()
       (list (hash 'id 99001 'type 'orbital-command 'x 32.0 'y 32.0 'energy 75.0 'build-progress 1.0)
             (hash 'id 99002 'type 'orbital-command 'x 60.0 'y 36.0 'energy 75.0 'build-progress 1.0)
             (hash 'id 99010 'type 'supply-depot 'x 89.0 'y 63.0 'hp 400.0 'max-hp 400.0 'build-progress 1.0)
             (hash 'id 99011 'type 'supply-depot 'x 35.0 'y 34.0 'hp 400.0 'max-hp 400.0 'build-progress 1.0))
       '() '() #:race 'Terran))
    (define r-sd-leak
      (step-human-attention-controller!
       ctrl-sd fp-sd 200
       (list (make-intent-cmd #:source 'macro-ability #:priority 0 #:squad-or-group-id 'base-macro-2
                              #:unit-tags '(99002) #:ability-id 255 #:target-kind 'unit
                              #:target-x 89.0 #:target-y 63.0 #:target-unit-tag 99010)
             (make-intent-cmd #:source 'macro-ability #:priority 0 #:squad-or-group-id 'base-macro-1
                              #:unit-tags '(99001) #:ability-id 255 #:target-kind 'unit
                              #:target-x 35.0 #:target-y 34.0 #:target-unit-tag 99011))
       (list (make-camera-bid #:region-id 'main-army #:focus-x 88.0 #:focus-y 64.0
                              #:salience 1.25 #:urgent-crisis? #t #:min-dwell-loops 24))))
    (check-null (fairplay-step-result-wire-unit-commands r-sd-leak))
    (define r-sd-ok
      (step-human-attention-controller!
       ctrl-sd fp-sd 204
       (list (make-intent-cmd #:source 'macro-ability #:priority 0 #:squad-or-group-id 'base-macro-3
                              #:unit-tags '(99001) #:ability-id 255 #:target-kind 'unit
                              #:target-x 89.0 #:target-y 63.0 #:target-unit-tag 99010))
       (list (make-camera-bid #:region-id 'main-army #:focus-x 88.0 #:focus-y 64.0
                              #:salience 1.25 #:urgent-crisis? #t #:min-dwell-loops 24))))
    (define sd-cmds (fairplay-step-result-wire-unit-commands r-sd-ok))
    (check-equal? (length sd-cmds) 1)
    (check-equal? (fairplay-unit-cmd-ability-id (car sd-cmds)) 255)
    (check-equal? (fairplay-unit-cmd-unit-tags (car sd-cmds)) '(99001))
    (check-equal? (fairplay-unit-cmd-target-unit-tag (car sd-cmds)) 99010)

    ;; 2. Cross-base HARVEST_GATHER (3666) locality: never selects off-screen workers or clicks off-screen patch;
    ;;    stages on-screen source workers via minimap MOVE (16), then fires 3666 once co-screen!
    (define fp-xf-src
      (build-frame-perception
       200
       (list (hash 'id 99101 'type 'scv 'x 30.0 'y 32.0 'hp 45 'max-hp 45)
             (hash 'id 99102 'type 'scv 'x 30.5 'y 32.0 'hp 45 'max-hp 45))
       (list (hash 'id 99201 'type 'command-center 'x 32.0 'y 32.0 'build-progress 1.0)
             (hash 'id 99204 'type 'command-center 'x 32.0 'y 96.0 'build-progress 1.0))
       '() '() #:race 'Terran))
    (define xfer-it
      (sat-cmd->intent-cmd
       (sat-directive 'harvest-gather '(99101 99102) 99504 #f 'inter-base-transfer)
       26.0 96.0 #:base-id 'base-4))
    ;; (a) Camera at destination (26, 96) with source workers 64t off-screen at (30, 32) -> 0 omniscient selection!
    (define ctrl-dst (make-human-attention-controller #:initial-cam-x 26.0 #:initial-cam-y 96.0))
    (attention-controller-bind-control-group! ctrl-dst 4 '(99201 99204))
    (define r-dst (step-human-attention-controller! ctrl-dst fp-xf-src 200 (list xfer-it)))
    (check-null (fairplay-step-result-wire-unit-commands r-dst))
    ;; (b) Camera fixated at source base (32, 32) -> acquires source workers on-screen while withholding off-screen target click!
    (define ctrl-src (make-human-attention-controller #:initial-cam-x 32.0 #:initial-cam-y 32.0))
    (attention-controller-bind-control-group! ctrl-src 4 '(99201 99204))
    (define r-src (step-human-attention-controller! ctrl-src fp-xf-src 200 (list xfer-it)))
    (check-null (fairplay-step-result-wire-unit-commands r-src))
    ;; (c) Next step after dwell (frame 236 -> fixated at 240): camera jumps to base-4 (26, 96) & fires 3666 cleanly with 0 FP-8/FP-2 violations!
    (define r-j260 (step-human-attention-controller! ctrl-src fp-xf-src 236 (list xfer-it)))
    (check-true (fairplay-camera-move? (fairplay-step-result-wire-camera-action r-j260)))
    (define r-g264 (step-human-attention-controller! ctrl-src fp-xf-src 240 (list xfer-it)))
    (check-equal? (map fairplay-unit-cmd-ability-id (fairplay-step-result-wire-unit-commands r-g264)) '(3666))
    (check-equal? (fairplay-unit-cmd-unit-tags (car (fairplay-step-result-wire-unit-commands r-g264))) '(99101 99102))
    (define aud-xf
      (audit-event-trace-fairplay
       (controller-step-results->trace-events (list (cons 200 r-src) (cons 236 r-j260) (cons 240 r-g264)) #:initial-cam-xy '(32.0 . 32.0))
       320 #:initial-cam-xy '(32.0 . 32.0) #:worker-tags (seteqv 99101 99102) #:strict-bot? #t))
    (check-equal? (hash-ref (hash-ref aud-xf 'metrics) 'decel_skips) 0)
    (check-equal? (hash-ref (hash-ref aud-xf 'metrics) 'offscreen_viewport_violations) 0))

  (test-case "W44-P0-1 (a/b): Random first-sighting mismatch pivot (>45s) & bo-executor abort proxy builder recall"
    ;; (a) Random ('Unknown) enemy first sighted at 70.7s as 'Protoss while running zvz-13-12-ling-bane
    ;;     immediately pivots rt-cheese-state to 'fallback instead of freezing past 45.0s
    (define rt-rnd (make-live-bot-runtime #:race 'Zerg #:cheese-mode? #t #:cheese-profile 'zvz-13-12-ling-bane))
    (define (mk-rnd-obs f er)
      (hash 'frame f 'race 'Zerg 'enemy-race er
            'minerals 180 'gas 50 'supply-used 14 'supply-cap 22
            'base-x 32.0 'base-y 32.0 'natural-x 58.0 'natural-y 32.0 'enemy-x 160.0 'enemy-y 160.0
            'ally-buildings (list (hash 'id 87101 'type 'hatchery 'x 32.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0)
                                  (hash 'id 87102 'type 'spawning-pool 'x 35.0 'y 30.0 'hp 900 'max-hp 900 'build-progress 1.0))
            'ally-units (for/list ([i (in-range 13)])
                          (hash 'id (+ 87201 i) 'type 'drone 'x 30.0 'y 32.0 'hp 40 'max-hp 40))))
    (void (step-live-bot-runtime! rt-rnd (mk-rnd-obs 224 'Unknown)))
    (void (step-live-bot-runtime! rt-rnd (mk-rnd-obs 1120 'Unknown))) ; 50.0s (>45.0s): still unrevealed Random
    (check-true (cheese-mode-active? rt-rnd))
    (define r-rev (step-live-bot-runtime! rt-rnd (mk-rnd-obs 1584 'Protoss))) ; 70.7s first sighting: Protoss != zvz
    (check-equal? (rt-cheese-phase rt-rnd) 'fallback)
    (check-true (hash-ref (rt-cheese-state rt-rnd) 'fallback-triggered? #f))
    (check-false (cheese-mode-active? rt-rnd))
    (check-false (regexp-match? #rx"zvz-13-12" (hash-ref (hash-ref r-rev 'telemetry) 'priority-log-line "")))

    ;; (b) Declarative bo-executor abort immediately syncs rt-cheese-state to 'fallback
    ;;     and recalls pre-dispatched walking proxy SCV (321 -> MOVE 16 home) on the same step
    (define rt-ab (make-live-bot-runtime #:race 'Terran #:cheese-mode? #t #:cheese-profile 'tvp-proxy-2rax-marauder))
    (define (mk-ab-obs f enemy-bldgs pscv-x pscv-y proxy-ab)
      (hash 'frame f 'race 'Terran 'enemy-race 'Protoss
            'minerals 250 'gas 50 'supply-used 15 'supply-cap 23
            'base-x 32.0 'base-y 32.0 'natural-x 54.0 'natural-y 34.0 'enemy-x 160.0 'enemy-y 160.0
            'ally-buildings (list (hash 'id 87301 'type 'command-center 'x 32.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0)
                                  (hash 'id 87302 'type 'supply-depot 'x 36.0 'y 35.0 'hp 400 'max-hp 400 'build-progress 1.0))
            'ally-units (cons (hash 'id 87499 'type 'scv 'x pscv-x 'y pscv-y 'hp 45 'max-hp 45 'order-ability-id proxy-ab)
                              (for/list ([i (in-range 14)])
                                (hash 'id (+ 87401 i) 'type 'scv 'x 30.0 'y 32.0 'hp 45 'max-hp 45)))
            'enemy-buildings enemy-bldgs))
    (for ([f '(400 408 416)])
      (void (step-live-bot-runtime! rt-ab (mk-ab-obs f '() 33.0 33.0 0))))
    (check-true (cheese-mode-active? rt-ab))
    (define disp-pws (hash-ref (rt-cheese-state rt-ab) 'dispatched-proxy-builder-tags '()))
    (check-true (pair? disp-pws) "Expected proxy SCV to be dispatched before bo-executor abort")
    (define pwid0 (car disp-pws))
    (define cannon-rush-bldgs
      (list (hash 'id 87501 'type 'pylon 'x 40.0 'y 34.0 'hp 200 'max-hp 200 'shield 200 'max-shield 200 'build-progress 1.0)
            (hash 'id 87502 'type 'photon-cannon 'x 41.5 'y 34.0 'hp 150 'max-hp 150 'shield 150 'max-shield 150 'build-progress 0.70)))
    (define r-ab
      (step-live-bot-runtime!
       rt-ab
       (hash 'frame 1748 'race 'Terran 'enemy-race 'Protoss
             'minerals 250 'gas 50 'supply-used 15 'supply-cap 23
             'base-x 32.0 'base-y 32.0 'natural-x 54.0 'natural-y 34.0 'enemy-x 160.0 'enemy-y 160.0
             'ally-buildings (list (hash 'id 87301 'type 'command-center 'x 32.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0)
                                   (hash 'id 87302 'type 'supply-depot 'x 36.0 'y 35.0 'hp 400 'max-hp 400 'build-progress 1.0))
             'ally-units (for/list ([i (in-range 15)])
                           (define wid (if (= i 14) 87499 (+ 87401 i)))
                           (hash 'id wid 'type 'scv
                                 'x (if (= wid pwid0) 92.0 30.0)
                                 'y (if (= wid pwid0) 92.0 32.0)
                                 'hp 45 'max-hp 45
                                 'order-ability-id (if (= wid pwid0) 321 0)))
             'enemy-buildings cannon-rush-bldgs)))
    (check-equal? (rt-cheese-phase rt-ab) 'fallback)
    (check-false (cheese-mode-active? rt-ab))
    (define ab-cmds (fairplay-step-result-wire-unit-commands (hash-ref r-ab 'fairplay-step-result)))
    (check-false (ormap (lambda (c) (= (fairplay-unit-cmd-ability-id c) 321)) ab-cmds))
    (check-true (and (ormap (lambda (c) (and (= (fairplay-unit-cmd-ability-id c) 16)
                                             (memv pwid0 (fairplay-unit-cmd-unit-tags c))))
                            ab-cmds)
                     #t)))

  (test-case "W44-P0-1 (c): Fog-blind 30.0s cheese-edge-detected? holds mid-map commit & presses in counter-timing on arrival"
    (define rt-rr (make-live-bot-runtime #:race 'Zerg #:cheese-mode? #t #:cheese-profile 'zvt-26d-roach-ravager-bust))
    (define (mk-rr-obs f army-x army-y bel-eval)
      (hash 'frame f 'race 'Zerg 'enemy-race 'Terran
            'minerals 250 'gas 50 'supply-used 62 'supply-cap 76
            'base-x 32.0 'base-y 32.0 'natural-x 58.0 'natural-y 32.0
            'enemy-x 160.0 'enemy-y 160.0 'enemy-natural-x 138.0 'enemy-natural-y 152.0
            'enemy-believed-army-value bel-eval
            'ally-buildings (list (hash 'id 87601 'type 'hatchery 'x 32.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0)
                                  (hash 'id 87602 'type 'hatchery 'x 58.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0)
                                  (hash 'id 87603 'type 'spawning-pool 'x 35.0 'y 30.0 'hp 900 'max-hp 900 'build-progress 1.0)
                                  (hash 'id 87604 'type 'roach-warren 'x 36.0 'y 34.0 'hp 850 'max-hp 850 'build-progress 1.0))
            'ally-units (append (for/list ([i (in-range 19)])
                                  (hash 'id (+ 87610 i) 'type 'drone 'x 30.0 'y 32.0 'hp 40 'max-hp 40))
                                (for/list ([i (in-range 12)])
                                  (hash 'id (+ 87640 i) 'type 'roach 'x army-x 'y army-y 'hp 145 'max-hp 145))
                                (for/list ([i (in-range 4)])
                                  (hash 'id (+ 87660 i) 'type 'ravager 'x army-x 'y army-y 'hp 120 'max-hp 120))
                                (for/list ([i (in-range 8)])
                                  (hash 'id (+ 87670 i) 'type 'zergling 'x army-x 'y army-y 'hp 35 'max-hp 35)))))
    ;; Commit at 280.4s (f=6280 >= 280.0s hit-trigger) with 2,200 Roach-Ravager-Ling vs 625 believed (0 visible in fog)
    (void (step-live-bot-runtime! rt-rr (mk-rr-obs 6280 60.0 60.0 625.0)))
    (check-equal? (rt-cheese-phase rt-rr) 'commit)
    (check-equal? (live-bot-runtime-posture rt-rr) 'cheese-commit)
    ;; 31.1s later (311.4s, f=6976) mid-map at (92, 92) (>26t from enemy bases, 0 kills): MUST stay in 'commit!
    (void (step-live-bot-runtime! rt-rr (mk-rr-obs 6976 92.0 92.0 625.0)))
    (check-equal? (rt-cheese-phase rt-rr) 'commit)
    (check-equal? (live-bot-runtime-posture rt-rr) 'cheese-commit)
    ;; Even near enemy natural (126, 142, <=26t), if believed enemy army is 2,300 (2,400 < 1.15 * 2,300 despite 0 visible), hold 'commit!
    (void (step-live-bot-runtime! rt-rr (mk-rr-obs 7000 126.0 142.0 2300.0)))
    (check-equal? (rt-cheese-phase rt-rr) 'commit)
    ;; At enemy natural (<=26t) with >=1.15x believed army edge (2,000 vs 625): graduates to 'follow-up in 'counter-timing!
    (void (step-live-bot-runtime! rt-rr (mk-rr-obs 7025 126.0 142.0 625.0)))
    (check-equal? (rt-cheese-phase rt-rr) 'follow-up)
    (check-true (hash-ref (rt-cheese-state rt-rr) 'edge-detected? #f))
    (check-equal? (live-bot-runtime-posture rt-rr) 'counter-timing))

  (test-case "W44-P0-2: [(addon) pad-blocked lift starvation guards & rt-addon-swap-state landing pad deduplication"
    (define open-grids
      (hash 'width 200 'height 200
            'placement-pred (lambda (_x _y) #t)
            'pathing-pred (lambda (_x _y) #t)))
    ;; (a) Never lift a stranded non-cheese proxy Barracks or the last grounded Barracks when Factory=0 or defend-rush
    (define rt-ad (make-live-bot-runtime #:race 'Terran))
    (define (mk-ad-obs f extra-bldgs enemies)
      (hash 'frame f 'race 'Terran 'enemy-race 'Protoss
            'minerals 300 'gas 120 'supply-used 21 'supply-cap 31
            'base-x 32.0 'base-y 32.0 'natural-x 54.0 'natural-y 34.0 'enemy-x 160.0 'enemy-y 160.0
            'map-grids open-grids
            'ally-buildings (append (list (hash 'id 87701 'type 'orbital-command 'x 32.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0 'order-count 1)
                                          (hash 'id 87702 'type 'refinery 'x 36.0 'y 28.0 'hp 500 'max-hp 500 'build-progress 1.0)
                                          (hash 'id 87703 'type 'supply-depot 'x 40.5 'y 33.5 'hp 400 'max-hp 400 'build-progress 1.0)
                                          ;; Home Barracks 87711 has East addon pad (40.5, 33.5) blocked by Depot 87703
                                          (hash 'id 87711 'type 'barracks 'x 38.0 'y 34.0 'hp 1000 'max-hp 1000 'build-progress 1.0 'order-count 0)
                                          ;; Stranded forward proxy Barracks 87710 (>40t from Main, <210s so Pass 0e lift not active)
                                          (hash 'id 87710 'type 'barracks 'x 104.0 'y 104.0 'hp 1000 'max-hp 1000 'build-progress 1.0 'order-count 0))
                                    extra-bldgs)
            'ally-units (for/list ([i (in-range 16)])
                          (hash 'id (+ 87730 i) 'type 'scv 'x 30.0 'y 32.0 'hp 45 'max-hp 45))
            'enemy-units enemies))
    (for ([f '(1800 1808 1816)])
      (define r0 (step-live-bot-runtime! rt-ad (mk-ad-obs f '() '())))
      (define c0 (fairplay-step-result-wire-unit-commands (hash-ref r0 'fairplay-step-result)))
      ;; Wait: 2 grounded Rax exist (87711 + 87710), check 87710 stranded proxy is NEVER lifted by [(addon)!
      (check-false (ormap (lambda (c) (and (= (fairplay-unit-cmd-ability-id c) 3679)
                                           (memv 87710 (fairplay-unit-cmd-unit-tags c))))
                          c0)))
    ;; With ONLY 1 grounded Barracks (no 87710) and 0 Factories (or defend-rush), 87711 MUST stay grounded!
    (define rt-ad1 (make-live-bot-runtime #:race 'Terran))
    (for ([f '(1800 1808 1816)])
      (define obs1
        (hash-set (mk-ad-obs f '() '()) 'ally-buildings
                  (filter (lambda (b) (not (= (hash-ref b 'id 0) 87710)))
                          (hash-ref (mk-ad-obs f '() '()) 'ally-buildings))))
      (define r1 (step-live-bot-runtime! rt-ad1 obs1))
      (define c1 (fairplay-step-result-wire-unit-commands (hash-ref r1 'fairplay-step-result)))
      (check-false (ormap (lambda (c) (= (fairplay-unit-cmd-ability-id c) 3679)) c1)))

    ;; (b) Two airborne barracks-flying (87810 in-flight order-count=1, 87811 order-count=0) never share the same landing tile
    (define rt-dup (make-live-bot-runtime #:race 'Terran))
    (define (mk-dup-obs f b1-oc include-b2?)
      (hash 'frame f 'race 'Terran 'enemy-race 'Protoss
            'minerals 200 'gas 50 'supply-used 24 'supply-cap 39
            'base-x 32.0 'base-y 32.0 'natural-x 54.0 'natural-y 34.0 'enemy-x 160.0 'enemy-y 160.0
            'ally-buildings (append (list (hash 'id 87801 'type 'orbital-command 'x 32.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0 'order-count 1)
                                          (hash 'id 87810 'type 'barracks-flying 'x 98.0 'y 96.0 'hp 1000 'max-hp 1000 'build-progress 1.0 'flying? #t 'order-count b1-oc))
                                    (if include-b2?
                                        (list (hash 'id 87811 'type 'barracks-flying 'x 102.0 'y 96.0 'hp 1000 'max-hp 1000 'build-progress 1.0 'flying? #t 'order-count 0))
                                        '()))
            'ally-units (for/list ([i (in-range 12)])
                          (hash 'id (+ 87830 i) 'type 'scv 'x 30.0 'y 32.0 'hp 45 'max-hp 45))))
    (define land1-xy #f)
    (define visited-first? #f)
    (for ([f (in-range 4768 4868 4)] #:unless land1-xy)
      (define r (step-live-bot-runtime! rt-dup (mk-dup-obs f 0 #f)))
      (define fb (fairplay-step-result-feedback (hash-ref r 'fairplay-step-result)))
      (when (and (attention-feedback-fixation-ready? fb)
                 (in-fairplay-viewport? (attention-feedback-cam-x fb) (attention-feedback-cam-y fb) 98.0 96.0))
        (set! visited-first? #t))
      (for ([c (in-list (fairplay-step-result-wire-unit-commands (hash-ref r 'fairplay-step-result)))])
        (when (and (= (fairplay-unit-cmd-ability-id c) 3678) (memv 87810 (fairplay-unit-cmd-unit-tags c)))
          (set! land1-xy (cons (fairplay-unit-cmd-target-x c) (fairplay-unit-cmd-target-y c))))))
    (check-true visited-first?)
    (check-true (pair? land1-xy))
    (define land2-xy #f)
    (for ([f (in-range 4872 4972 4)] #:unless land2-xy)
      (define r (step-live-bot-runtime! rt-dup (mk-dup-obs f 1 #t))) ; 87810 has order-count=1 in flight!
      (for ([c (in-list (fairplay-step-result-wire-unit-commands (hash-ref r 'fairplay-step-result)))])
        (when (and (= (fairplay-unit-cmd-ability-id c) 3678) (memv 87811 (fairplay-unit-cmd-unit-tags c)))
          (set! land2-xy (cons (fairplay-unit-cmd-target-x c) (fairplay-unit-cmd-target-y c))))))
    (check-true (pair? land2-xy))
    (check-true (>= (sqrt (+ (sqr (- (car land1-xy) (car land2-xy)))
                             (sqr (- (cdr land1-xy) (cdr land2-xy)))))
                    2.9)))

  (test-case "W44-P0-3 / W45 CG 6: Exclude viper, infestor, infestor-burrowed, high-templar, ghost, raven from CG 1 and wire Attack-Move (23)"
    (for ([cfg (in-list (list (list 'Zerg 'roach '(viper infestor infestor-burrowed))
                              (list 'Protoss 'stalker '(high-templar))
                              (list 'Terran 'marine '(ghost raven))))])
      (define r-sym (car cfg))
      (define combat-sym (cadr cfg))
      (define caster-syms (caddr cfg))
      (define rt-c (make-live-bot-runtime #:race r-sym))
      (set-rt-skip-build-order?! rt-c #t)
      (define combat-tags (for/list ([i (in-range 10)]) (+ 87901 i)))
      (define caster-tags (for/list ([i (in-range (length caster-syms))]) (+ 87951 i)))
      (define (mk-c-obs f ax ay)
        (hash 'frame f 'race r-sym 'enemy-race 'Terran
              'minerals 0 'gas 0 'supply-used 40 'supply-cap 60
              'base-x 32.0 'base-y 32.0 'natural-x 54.0 'natural-y 34.0 'enemy-x 160.0 'enemy-y 160.0
              'ally-buildings (list (hash 'id 87900 'type (case r-sym [(Zerg) 'hatchery] [(Protoss) 'nexus] [else 'command-center])
                                          'x 32.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0))
              'ally-units (append (for/list ([t (in-list combat-tags)] [i (in-naturals)])
                                    (hash 'id t 'type combat-sym 'x (+ ax (* 0.4 i)) 'y ay
                                          'hp 145 'max-hp 145 'shield 80 'max-shield 80))
                                  (for/list ([t (in-list caster-tags)] [cs (in-list caster-syms)] [i (in-naturals)])
                                    (hash 'id t 'type cs 'x (+ ax (* 0.5 i)) 'y (- ay 1.0)
                                          'hp 90 'max-hp 90 'shield 40 'max-shield 40 'energy 30.0)))
              'enemy-buildings (list (hash 'id 87990 'type 'command-center 'x 152.0 'y 152.0 'hp 1500 'max-hp 1500))))
      ;; Pre-poison CG 1 with caster-tags to verify runtime purges them and binds them exclusively into CG 6
      (attention-controller-bind-control-group! (rt-attention-controller rt-c) 1 caster-tags #:append? #f)
      (for ([f '(4 8 16 24 64 112)])
        (define ax (if (< f 32) 34.0 88.0)) ; on-screen at (34, 32) first, then off-screen at (88, 88)!
        (define ay (if (< f 32) 32.0 88.0))
        (define r (step-live-bot-runtime! rt-c (mk-c-obs f ax ay)))
        (define fb (fairplay-step-result-feedback (hash-ref r 'fairplay-step-result)))
        (define cgs (attention-feedback-bound-control-group-tags fb))
        (define cg1 (hash-ref cgs 1 '()))
        (define cg6 (hash-ref cgs 6 '()))
        (for ([ct (in-list caster-tags)])
          (check-false (and (memv ct cg1) #t) "Primary fragile caster must NEVER appear in CG 1")
          (when (>= f 8)
            (check-true (and (memv ct cg6) #t) "On-screen primary fragile caster must bind into CG 6")))
        (for ([cmd (in-list (fairplay-step-result-wire-unit-commands (hash-ref r 'fairplay-step-result)))])
          (when (= (fairplay-unit-cmd-ability-id cmd) 23)
            (for ([ct (in-list caster-tags)])
              (check-false (and (memv ct (fairplay-unit-cmd-unit-tags cmd)) #t)
                           "Primary fragile caster must NEVER receive wire Attack-Move (23)")))))))

  (test-case "W44-P1-1: Pre-Pool Zerg worker-rush keeps >=5 miners and executes batched 4+ pure MOVE kite arcs with 0 FP4"
    (define rt-zk (make-live-bot-runtime #:race 'Zerg))
    (define drone-tags (for/list ([i (in-range 14)]) (+ 88001 i)))
    (define drone-set (list->seteqv drone-tags))
    (define (mk-zk-obs f pool-bp pool-hp)
      (hash 'frame f 'race 'Zerg 'enemy-race 'Protoss
            'minerals 95 'gas 0 'supply-used 14 'supply-cap 22
            'base-x 32.0 'base-y 32.0 'natural-x 58.0 'natural-y 32.0 'enemy-x 152.0 'enemy-y 152.0
            'mineral-patches (for/list ([i (in-range 6)])
                               (hash 'id (+ 88901 i) 'type 'mineral-field 'x 25.0 'y (+ 29.0 (* 1.2 i)) 'mineral-contents 1500))
            'ally-buildings (list (hash 'id 88000 'type 'hatchery 'x 32.0 'y 32.0 'z 12.0 'hp 1400.0 'max-hp 1500.0 'build-progress 1.0)
                                  (hash 'id 87999 'type 'spawning-pool 'x 35.0 'y 28.5 'z 12.0 'hp pool-hp 'max-hp 900.0 'build-progress pool-bp))
            'ally-units (for/list ([t (in-list drone-tags)] [i (in-naturals)])
                          (hash 'id t 'type 'drone
                                'x (if (< i 5) 26.5 (+ 33.5 (* 0.35 (- i 5))))
                                'y (if (< i 5) (+ 29.5 (* 1.0 i)) 33.0)
                                'z 12.0 'hp 40.0 'max-hp 40.0))
            'enemy-units (for/list ([i (in-range 15)])
                           (hash 'id (+ 88201 i) 'type 'probe 'x (+ 35.5 (* 0.20 i)) 'y 33.5 'z 12.0
                                 'hp 20.0 'max-hp 20.0 'shield 20.0 'max-shield 20.0))))
    (define step-pairs '())
    (define kite-move-batches 0)
    (for ([f (in-range 968 1060 4)])
      (define r (step-live-bot-runtime! rt-zk (mk-zk-obs f 0.45 850.0)))
      (define fp-r (hash-ref r 'fairplay-step-result))
      (set! step-pairs (cons (cons f fp-r) step-pairs))
      (define leased (hash-ref (hash-ref r 'telemetry) 'leased-def-worker-tags))
      (check-true (<= (length leased) 9) "14 plateau Drones minus >=5 miners reserves <=9 kiting Drones")
      (for ([cmd (in-list (fairplay-step-result-wire-unit-commands fp-r))])
        (define d-in-cmd (filter (lambda (t) (set-member? drone-set t)) (fairplay-unit-cmd-unit-tags cmd)))
        (when (pair? d-in-cmd)
          (check-not-equal? (fairplay-unit-cmd-ability-id cmd) 23 "Zero Attack (23) orders allowed while pre-Pool kiting")
          (when (= (fairplay-unit-cmd-ability-id cmd) 16)
            (check-true (>= (length d-in-cmd) 4) "Pre-Pool kite MOVE (16) must be batched (4+ Drones)")
            (set! kite-move-batches (add1 kite-move-batches))))))
    (check-true (>= kite-move-batches 2) "Expected batched pure MOVE (16) kite-retreat orbit batches")
    (define aud-zk
      (audit-event-trace-fairplay
       (controller-step-results->trace-events (reverse step-pairs) #:initial-cam-xy '(32.0 . 32.0))
       1100 #:initial-cam-xy '(32.0 . 32.0) #:worker-tags drone-set #:strict-bot? #t))
    (check-equal? (hash-ref (hash-ref aud-zk 'metrics) 'drill_stack_violations) 0)
    (check-equal? (hash-ref (hash-ref aud-zk 'metrics) 'decel_skips) 0)
    (check-equal? (hash-ref (hash-ref aud-zk 'metrics) 'offscreen_viewport_violations) 0)
    ;; Once SpawningPool takes actual damage dropping HP below 0.55 of construction-expected HP
    ;; (at bp=0.65, exp-mhp = 900*(0.10 + 0.90*0.65) = 616.5; 300.0/616.5 = 0.487 < 0.55), emergency defense lifts kite-only mode
    (define r-lowhp (step-live-bot-runtime! rt-zk (mk-zk-obs 1072 0.65 300.0)))
    (check-true (> (length (hash-ref (hash-ref r-lowhp 'telemetry) 'leased-def-worker-tags)) 9)))

  (test-case "W45-OPEN-1: Construction-HP normalization (10% Pool start) + immediate pre-Pool kite + post-Pool 4-miner/6-ling surround"
    (define rt-z1 (make-live-bot-runtime #:race 'Zerg))
    (define drone-tags (for/list ([i (in-range 14)]) (+ 89001 i)))
    (define drone-set (list->seteqv drone-tags))
    (define (mk-z1-obs f pool-rec n-drones n-lings)
      (hash 'frame f 'race 'Zerg 'enemy-race 'Protoss
            'minerals 140 'gas 0 'supply-used (+ n-drones (quotient n-lings 2)) 'supply-cap 22
            'base-x 32.0 'base-y 32.0 'natural-x 58.0 'natural-y 32.0 'enemy-x 152.0 'enemy-y 152.0
            'mineral-patches (for/list ([i (in-range 6)])
                               (hash 'id (+ 89901 i) 'type 'mineral-field 'x 25.0 'y (+ 29.0 (* 1.2 i)) 'mineral-contents 1500))
            'ally-buildings (append (list (hash 'id 89000 'type 'hatchery 'x 32.0 'y 32.0 'z 12.0 'hp 1450.0 'max-hp 1500.0 'build-progress 1.0))
                                    (if pool-rec (list pool-rec) '()))
            'ally-units (append (for/list ([t (in-list (take drone-tags n-drones))] [i (in-naturals)])
                                  (hash 'id t 'type 'drone
                                        'x (if (< i 5) 26.5 (+ 33.5 (* 0.35 (- i 5))))
                                        'y (if (< i 5) (+ 29.5 (* 1.0 i)) 33.0)
                                        'z 12.0 'hp 40.0 'max-hp 40.0))
                                (for/list ([i (in-range n-lings)])
                                  (hash 'id (+ 89101 i) 'type 'zergling 'x 34.0 'y 31.5 'z 12.0 'hp 35.0 'max-hp 35.0)))
            'enemy-units (for/list ([i (in-range 15)])
                           (hash 'id (+ 89201 i) 'type 'probe 'x (+ 35.5 (* 0.20 i)) 'y 33.5 'z 12.0
                                 'hp 20.0 'max-hp 20.0 'shield 20.0 'max-shield 20.0))))
    ;; (a) Pre-Pool with NO SpawningPool yet (zerg-has-pool? = #f): MUST kite immediately with 4+ MOVE (16) and >=5 miners!
    (define no-pool-kites 0)
    (for ([f (in-range 836 892 4)])
      (define r (step-live-bot-runtime! rt-z1 (mk-z1-obs f #f 14 0)))
      (check-true (<= (length (hash-ref (hash-ref r 'telemetry) 'leased-def-worker-tags)) 9))
      (for ([cmd (in-list (fairplay-step-result-wire-unit-commands (hash-ref r 'fairplay-step-result)))])
        (define ds (filter (lambda (t) (set-member? drone-set t)) (fairplay-unit-cmd-unit-tags cmd)))
        (when (pair? ds)
          (check-not-equal? (fairplay-unit-cmd-ability-id cmd) 23)
          (when (= (fairplay-unit-cmd-ability-id cmd) 16)
            (check-true (>= (length ds) 4))
            (set! no-pool-kites (add1 no-pool-kites))))))
    (check-true (>= no-pool-kites 1) "Expected immediate pre-Pool MOVE (16) kite before SpawningPool starts")
    ;; (b) Newly started SpawningPool at 10% starting HP (bp=0.05, hp=130.5/900.0, 0 damage): MUST NOT disable kiting!
    ;;     Under W46-OPEN-3, when minerals < 100 and mineral pocket is clear it keeps >=5 miners (<=9 leased);
    ;;     at 140M (>=100M funded) it evacuates all 14 Drones into pure MOVE (16) kiting with zero Attack (23)!
    (define fresh-pool (hash 'id 88999 'type 'spawning-pool 'x 35.0 'y 28.5 'z 12.0 'hp 130.5 'max-hp 900.0 'build-progress 0.05))
    (define r-fp-low (step-live-bot-runtime! rt-z1 (hash-set (mk-z1-obs 1152 fresh-pool 14 0) 'minerals 95)))
    (check-true (<= (length (hash-ref (hash-ref r-fp-low 'telemetry) 'leased-def-worker-tags)) 9)
                "Undamaged 10%-HP SpawningPool under construction at <100M keeps >=5 miners")
    (define r-fp (step-live-bot-runtime! rt-z1 (mk-z1-obs 1160 fresh-pool 14 0)))
    (check-false (ormap (lambda (c)
                          (and (= (fairplay-unit-cmd-ability-id c) 23)
                               (ormap (lambda (t) (set-member? drone-set t)) (fairplay-unit-cmd-unit-tags c))))
                        (fairplay-step-result-wire-unit-commands (hash-ref r-fp 'fairplay-step-result)))
                 "Undamaged 10%-HP SpawningPool under construction must NOT trigger zerg-vital-bldg-below-55? Attack (23)")
    ;; (c) W47-OPEN-1 latch holds across Pool completion while 0 Zerglings are out (all 9 Drones keep kiting);
    ;;     once 1 Zergling hatches (<4 Lings, still outnumbered 9+2=11 < 13 Probes), post-Pool keeps >=4 miners (leased <= 5);
    ;;     once 6 Zerglings hatch (zerg-live-lings >= 4), release miner cap so Drones join 6 Zerglings in surround!
    (define ready-pool (hash 'id 88999 'type 'spawning-pool 'x 35.0 'y 28.5 'z 12.0 'hp 900.0 'max-hp 900.0 'build-progress 1.0))
    (define r-wait-ling (step-live-bot-runtime! rt-z1 (mk-z1-obs 2200 ready-pool 9 0)))
    (check-equal? (length (hash-ref (hash-ref r-wait-ling 'telemetry) 'leased-def-worker-tags)) 9
                  "Latched pre-Pool all-evac must remain active after Pool completes until Zerglings actually hatch")
    (define r-out (step-live-bot-runtime! rt-z1 (mk-z1-obs 2228 ready-pool 9 1)))
    (check-true (<= (length (hash-ref (hash-ref r-out 'telemetry) 'leased-def-worker-tags)) 5)
                "Outnumbered post-Pool Zerg with 1..3 Zerglings must keep >=4 miners")
    (define r-surr (step-live-bot-runtime! rt-z1 (mk-z1-obs 2260 ready-pool 9 6)))
    (check-true (>= (length (hash-ref (hash-ref r-surr 'telemetry) 'leased-def-worker-tags)) 8)
                "Once >=4 Zerglings hatch, healthy Drones join Zerglings in synchronized surround"))

  (test-case "W45-OPEN-4b: Siege addon lift lockout (<26t enemy or airborne family or >=max(1, total-rax - 1) grounded)"
    (define open-grids
      (hash 'width 200 'height 200 'placement-pred (lambda (_x _y) #t) 'pathing-pred (lambda (_x _y) #t)))
    (define (mk-siege-obs f enemies bldgs)
      (hash 'frame f 'race 'Terran 'enemy-race 'Protoss
            'minerals 400 'gas 200 'supply-used 60 'supply-cap 78
            'base-x 32.0 'base-y 32.0 'natural-x 54.0 'natural-y 34.0 'enemy-x 160.0 'enemy-y 160.0
            'map-grids open-grids
            'ally-buildings bldgs
            'ally-units (for/list ([i (in-range 16)])
                          (hash 'id (+ 89330 i) 'type 'scv 'x 30.0 'y 32.0 'hp 45 'max-hp 45))
            'enemy-units enemies))
    ;; (a) 4 blocked Barracks + ready Factory under <26t home siege -> ZERO 3679 LIFT commands!
    (define rt-sg (make-live-bot-runtime #:race 'Terran))
    (define siege-bldgs
      (list (hash 'id 89301 'type 'orbital-command 'x 32.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0 'order-count 1)
            (hash 'id 89302 'type 'factory 'x 36.0 'y 26.0 'hp 1250 'max-hp 1250 'build-progress 1.0 'order-count 1)
            (hash 'id 89303 'type 'supply-depot 'x 40.5 'y 33.5 'hp 400 'max-hp 400 'build-progress 1.0)
            (hash 'id 89304 'type 'supply-depot 'x 40.5 'y 37.5 'hp 400 'max-hp 400 'build-progress 1.0)
            (hash 'id 89311 'type 'barracks 'x 38.0 'y 34.0 'hp 1000 'max-hp 1000 'build-progress 1.0 'order-count 0)
            (hash 'id 89312 'type 'barracks 'x 38.0 'y 38.0 'hp 1000 'max-hp 1000 'build-progress 1.0 'order-count 0)
            (hash 'id 89313 'type 'barracks 'x 38.0 'y 30.0 'hp 1000 'max-hp 1000 'build-progress 1.0 'order-count 0)
            (hash 'id 89314 'type 'barracks 'x 44.0 'y 34.0 'hp 1000 'max-hp 1000 'build-progress 1.0 'order-count 0)))
    (define siege-enemies
      (list (hash 'id 89390 'type 'stalker 'x 48.0 'y 34.0 'hp 80 'max-hp 80 'shield 80 'max-shield 80)))
    (for ([f '(5000 5008 5016)])
      (define r (step-live-bot-runtime! rt-sg (mk-siege-obs f siege-enemies siege-bldgs)))
      (check-false (ormap (lambda (c) (= (fairplay-unit-cmd-ability-id c) 3679))
                          (fairplay-step-result-wire-unit-commands (hash-ref r 'fairplay-step-result)))
                   "Under <=26t home siege, ZERO Barracks addon relocation lifts (3679) may fire"))
    ;; (b) Home safe, but 1 of 4 Barracks already airborne (barracks-flying) -> ZERO additional 3679 lifts!
    (define rt-air (make-live-bot-runtime #:race 'Terran))
    (define air-bldgs
      (cons (hash 'id 89315 'type 'barracks-flying 'x 42.0 'y 40.0 'hp 1000 'max-hp 1000 'build-progress 1.0 'flying? #t 'order-count 1)
            (filter (lambda (b) (not (= (hash-ref b 'id 0) 89314))) siege-bldgs)))
    (for ([f '(5000 5008 5016)])
      (define r (step-live-bot-runtime! rt-air (mk-siege-obs f '() air-bldgs)))
      (check-false (ormap (lambda (c) (= (fairplay-unit-cmd-ability-id c) 3679))
                          (fairplay-step-result-wire-unit-commands (hash-ref r 'fairplay-step-result)))
                   "While 1 Barracks is already airborne, ZERO additional Barracks may lift")))

  (test-case "W45 CG 5/6/7/9 Pro-Parity Split & Legal Zerg Egg-Hotkeying (CG 1/2/6)"
    ;; (a) Zerg CG 5 Queens, CG 6 Casters, CG 7 Detectors, CG 1/2/6 Legal Egg-Hotkeying from CG-4-bound Hatchery
    (define rt-ze (make-live-bot-runtime #:race 'Zerg))
    (set-rt-skip-build-order?! rt-ze #t)
    (define z-obs
      (hash 'frame 4000 'race 'Zerg 'enemy-race 'Terran
            'minerals 200 'gas 200 'supply-used 60 'supply-cap 80
            'base-x 32.0 'base-y 32.0 'natural-x 58.0 'natural-y 32.0 'enemy-x 160.0 'enemy-y 160.0
            'ally-buildings (list (hash 'id 89501 'type 'hatchery 'x 32.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0)
                                  (hash 'id 89502 'type 'hatchery 'x 112.0 'y 112.0 'hp 1500 'max-hp 1500 'build-progress 1.0))
            'ally-units (list (hash 'id 89511 'type 'queen 'x 33.0 'y 33.0 'hp 175 'max-hp 175 'energy 25.0)
                              (hash 'id 89512 'type 'viper 'x 34.0 'y 32.0 'hp 150 'max-hp 150 'energy 50.0)
                              (hash 'id 89513 'type 'overseer 'x 34.5 'y 33.0 'hp 200 'max-hp 200 'energy 50.0)
                              ;; Morphing Eggs near CG-4-bound Hatchery 89501 (32, 32)
                              (hash 'id 89521 'type 'egg 'x 33.5 'y 30.5 'hp 200 'max-hp 200 'order-ability-id 1343) ; Zergling -> CG 1
                              (hash 'id 89522 'type 'egg 'x 33.0 'y 30.5 'hp 200 'max-hp 200 'order-ability-id 1346) ; Mutalisk -> CG 2
                              (hash 'id 89523 'type 'egg 'x 32.5 'y 30.5 'hp 200 'max-hp 200 'order-ability-id 1354) ; Viper -> CG 6
                              (hash 'id 89524 'type 'egg 'x 32.0 'y 30.5 'hp 200 'max-hp 200 'order-ability-id 1342) ; Drone -> NOT bound!
                              ;; Morphing Zergling Egg near UNBOUND far Hatchery 89502 (112, 112) -> MUST NOT bind!
                              (hash 'id 89525 'type 'egg 'x 113.0 'y 111.0 'hp 200 'max-hp 200 'order-ability-id 1343))))
    ;; Cold-init first, then restrict CG 4 to ONLY Hatchery 89501 (leaving 89502 unbound off-screen)
    (void (step-live-bot-runtime! rt-ze (hash-set z-obs 'ally-units (take (hash-ref z-obs 'ally-units) 3))))
    (attention-controller-bind-control-group! (rt-attention-controller rt-ze) 4 '(89501) #:append? #f)
    (define r-ze (step-live-bot-runtime! rt-ze (hash-set z-obs 'frame 4008)))
    (define cgs-ze (attention-feedback-bound-control-group-tags (fairplay-step-result-feedback (hash-ref r-ze 'fairplay-step-result))))
    (check-true (and (memv 89511 (hash-ref cgs-ze 5 '())) #t) "Zerg Queen must bind into CG 5")
    (check-true (and (memv 89512 (hash-ref cgs-ze 6 '())) #t) "Zerg Viper must bind into CG 6")
    (check-true (and (memv 89513 (hash-ref cgs-ze 7 '())) #t) "Zerg Overseer detector must bind into CG 7")
    (check-true (and (memv 89521 (hash-ref cgs-ze 1 '())) #t) "CG-4 Zergling Egg must egg-hotkey into CG 1")
    (check-true (and (memv 89522 (hash-ref cgs-ze 2 '())) #t) "CG-4 Mutalisk Egg must egg-hotkey into CG 2")
    (check-true (and (memv 89523 (hash-ref cgs-ze 6 '())) #t) "CG-4 Viper Egg must egg-hotkey into CG 6")
    (check-false (and (memv 89524 (hash-ref cgs-ze 1 '())) #t) "Drone Egg must NEVER egg-hotkey into CG 1")
    (check-false (and (memv 89525 (hash-ref cgs-ze 1 '())) #t) "Egg at UNBOUND off-screen Hatchery must NEVER egg-hotkey into CG 1"))

  (test-case "W45 HT >=50e Storm Merge Guard, TvZ Creep-Edge Scan & W45-R1 Runtime Telemetry"
    ;; (a) HT Archon merge guard: never merge HTs with >=50e when PsiStorm researched unless <40% HP survival emergency
    (define rt-ht (make-live-bot-runtime #:race 'Protoss))
    (define (mk-ht-obs f ht-en ht-hp)
      (hash 'frame f 'race 'Protoss 'enemy-race 'Zerg
            'minerals 50 'gas 50 'supply-used 110 'supply-cap 130
            'base-x 32.0 'base-y 32.0 'natural-x 54.0 'natural-y 34.0 'enemy-x 160.0 'enemy-y 160.0
            'researched-upgrades '(psi-storm)
            'ally-buildings (list (hash 'id 89601 'type 'nexus 'x 32.0 'y 32.0 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0)
                                  (hash 'id 89602 'type 'templar-archive 'x 36.0 'y 30.0 'hp 500 'max-hp 500 'shield 500 'max-shield 500 'build-progress 1.0))
            'ally-units (list (hash 'id 89611 'type 'high-templar 'x 34.0 'y 32.0 'hp ht-hp 'max-hp 40.0 'shield 40.0 'max-shield 40.0 'energy ht-en)
                              (hash 'id 89612 'type 'high-templar 'x 35.0 'y 32.0 'hp ht-hp 'max-hp 40.0 'shield 40.0 'max-shield 40.0 'energy ht-en)
                              (hash 'id 89613 'type 'stalker 'x 36.0 'y 33.0 'hp 80.0 'max-hp 80.0 'shield 80.0 'max-shield 80.0))
            'enemy-units (list (hash 'id 89690 'type 'roach 'x 140.0 'y 140.0 'hp 145.0 'max-hp 145.0))))
    (for ([f '(8000 8008 8016)])
      (define r-hi (step-live-bot-runtime! rt-ht (mk-ht-obs f 55.0 40.0)))
      (check-false (ormap (lambda (c) (= (fairplay-unit-cmd-ability-id c) 1766))
                          (fairplay-step-result-wire-unit-commands (hash-ref r-hi 'fairplay-step-result)))
                   "Healthy HTs with >=50.0e and PsiStorm researched must NEVER Archon-merge (1766)"))
    ;; (b) W50-P0-2 TvZ Creep-Edge Scan: suppressed on <3 OCs / <12:00 normal bank to protect MULEs,
    ;;     unlocked on >=3 Orbitals with >=150e overflow (or >=1500M / >=12:00) within 14t of enemy creep edge!
    (define rt-cs-blk (make-live-bot-runtime #:race 'Terran))
    (define creep-grids
      (hash 'width 200 'height 200
            'placement-pred (lambda (_x _y) #t)
            'pathing-pred (lambda (_x _y) #t)
            'creep-pred (lambda (x y) (and (>= x 86) (<= x 110) (>= y 86) (<= y 110)))))
    (define cs-obs-1oc
      (hash 'frame 9800 'race 'Terran 'enemy-race 'Zerg
            'minerals 200 'gas 100 'supply-used 70 'supply-cap 90
            'base-x 32.0 'base-y 32.0 'natural-x 54.0 'natural-y 34.0 'enemy-x 160.0 'enemy-y 160.0
            'map-grids creep-grids
            'ally-buildings (list (hash 'id 89801 'type 'orbital-command 'x 32.0 'y 32.0 'hp 1500 'max-hp 1500 'energy 115.0 'build-progress 1.0))
            'ally-units (for/list ([i (in-range 6)])
                          (hash 'id (+ 89810 i) 'type 'marine 'x 80.0 'y (+ 80.0 (* 0.4 i)) 'hp 45 'max-hp 45))))
    (define saw-creep-scan-1oc? #f)
    (for ([f (in-range 9800 9900 4)])
      (define r-cs (step-live-bot-runtime! rt-cs-blk (hash-set cs-obs-1oc 'frame f)))
      (when (ormap (lambda (c) (= (fairplay-unit-cmd-ability-id c) 399))
                   (fairplay-step-result-wire-unit-commands (hash-ref r-cs 'fairplay-step-result)))
        (set! saw-creep-scan-1oc? #t)))
    (check-false saw-creep-scan-1oc? "W50-P0-2: <3 OCs / <12:00 normal bank must NOT burn OC energy on speculative TvZ creep scans")
    (define rt-cs (make-live-bot-runtime #:race 'Terran))
    (define cs-obs-3oc
      (hash-set* cs-obs-1oc
                 'minerals 1600
                 'ally-buildings (list (hash 'id 89801 'type 'orbital-command 'x 32.0 'y 32.0 'hp 1500 'max-hp 1500 'energy 155.0 'build-progress 1.0)
                                       (hash 'id 89802 'type 'orbital-command 'x 54.0 'y 34.0 'hp 1500 'max-hp 1500 'energy 80.0 'build-progress 1.0)
                                       (hash 'id 89803 'type 'orbital-command 'x 32.0 'y 60.0 'hp 1500 'max-hp 1500 'energy 70.0 'build-progress 1.0))))
    (define saw-creep-scan? #f)
    (for ([f (in-range 9800 9900 4)])
      (define r-cs (step-live-bot-runtime! rt-cs (hash-set cs-obs-3oc 'frame f)))
      (define result (hash-ref r-cs 'fairplay-step-result))
      (define groups (attention-feedback-bound-control-group-tags (fairplay-step-result-feedback result)))
      (for ([cmd (in-list (fairplay-step-result-wire-unit-commands result))]
            #:when (= (fairplay-unit-cmd-ability-id cmd) 399))
        (for ([tag (in-list (fairplay-unit-cmd-unit-tags cmd))])
          (check-not-false (memv tag (hash-ref groups 4 '())))))
      (when (ormap (lambda (c) (= (fairplay-unit-cmd-ability-id c) 399))
                   (fairplay-step-result-wire-unit-commands (hash-ref r-cs 'fairplay-step-result)))
        (set! saw-creep-scan? #t)))
    (check-true saw-creep-scan? "TvZ >=3 Orbitals with >=1500M / >=150e overflow and >=4 combat units within 14t of enemy creep edge must emit Scanner Sweep (399)")
    ;; (b) W45-R1 Runtime Telemetry: active BO goal, saving-for, and remembered-enemy-threat-supply populated
    (define rt-tel (make-live-bot-runtime #:race 'Terran))
    (define r-tel
      (step-live-bot-runtime!
       rt-tel
       (hash 'frame 400 'race 'Terran 'enemy-race 'Zerg
             'minerals 100 'gas 0 'supply-used 14 'supply-cap 15
             'base-x 32.0 'base-y 32.0 'natural-x 54.0 'natural-y 34.0 'enemy-x 160.0 'enemy-y 160.0
             'ally-buildings (list (hash 'id 89701 'type 'command-center 'x 32.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0))
             'ally-units (for/list ([i (in-range 14)])
                           (hash 'id (+ 89710 i) 'type 'scv 'x 30.0 'y 32.0 'hp 45 'max-hp 45))
             'enemy-units (list (hash 'id 89790 'type 'roach 'x 120.0 'y 120.0 'hp 145 'max-hp 145)))))
    (define tel-h (hash-ref r-tel 'telemetry))
    (check-true (hash-has-key? tel-h 'bo-active-goal) "v2-tel must expose 'bo-active-goal")
    (check-true (hash-has-key? tel-h 'saving-for) "v2-tel must expose 'saving-for")
    (check-true (hash? (hash-ref tel-h 'priority-summary #f)) "v2-tel must expose 'priority-summary hash")
    (check-true (> (hash-ref tel-h 'remembered-enemy-threat-supply 0) 0)
                "v2-tel must populate 'remembered-enemy-threat-supply from OWM/visible enemy threat"))

  (test-case "W46-OPEN-3: Zerg 0-miner evac once Pool started + wide 8.5..12.0t open-side loop (0 FP4 / 0 FP8)"
    (define rt-z3 (make-live-bot-runtime #:race 'Zerg))
    (define drone-tags (for/list ([i (in-range 14)]) (+ 94001 i)))
    (define drone-set (list->seteqv drone-tags))
    (define (mk-z3-obs f mins n-drones probes-in-min?)
      (hash 'frame f 'race 'Zerg 'enemy-race 'Protoss
            'minerals mins 'gas 0 'supply-used n-drones 'supply-cap 22
            'base-x 32.0 'base-y 32.0 'natural-x 58.0 'natural-y 32.0 'enemy-x 152.0 'enemy-y 152.0
            'mineral-patches (for/list ([i (in-range 6)])
                               (hash 'id (+ 94901 i) 'type 'mineral-field 'x 25.0 'y (+ 29.0 (* 1.2 i)) 'mineral-contents 1500))
            'ally-buildings (list (hash 'id 94000 'type 'hatchery 'x 32.0 'y 32.0 'z 12.0 'hp 1450.0 'max-hp 1500.0 'build-progress 1.0)
                                  (hash 'id 93999 'type 'spawning-pool 'x 35.0 'y 28.5 'z 12.0 'hp 450.0 'max-hp 900.0 'build-progress 0.45))
            'ally-units (for/list ([t (in-list (take drone-tags n-drones))] [i (in-naturals)])
                          (hash 'id t 'type 'drone 'x (+ 33.5 (* 0.25 i)) 'y 32.5 'z 12.0 'hp 40.0 'max-hp 40.0))
            'enemy-units (for/list ([i (in-range 15)])
                           (hash 'id (+ 94201 i) 'type 'probe
                                 'x (if (and probes-in-min? (< i 6)) (+ 25.5 (* 0.3 i)) (+ 35.5 (* 0.20 i)))
                                 'y (if (and probes-in-min? (< i 6)) (+ 30.0 (* 0.8 i)) 33.5)
                                 'z 12.0 'hp 20.0 'max-hp 20.0 'shield 20.0 'max-shield 20.0))))
    ;; (a) Pool started + 110M (>=100M) -> zerg-min-keep-target=0 (all 14 Drones kite) + wide 8.5..12.0t open-side loop
    (define step-pairs '())
    (define open-loop-hits 0)
    (for ([f (in-range 1280 1360 4)])
      (define r (step-live-bot-runtime! rt-z3 (mk-z3-obs f 110 14 #f)))
      (define fp-r (hash-ref r 'fairplay-step-result))
      (set! step-pairs (cons (cons f fp-r) step-pairs))
      (check-equal? (length (hash-ref (hash-ref r 'telemetry) 'leased-def-worker-tags)) 14
                    "Pool started & >=100M must drop zerg-min-keep-target to 0 and lease all 14 Drones")
      (for ([cmd (in-list (fairplay-step-result-wire-unit-commands fp-r))])
        (define ds (filter (lambda (t) (set-member? drone-set t)) (fairplay-unit-cmd-unit-tags cmd)))
        (when (pair? ds)
          (check-not-equal? (fairplay-unit-cmd-ability-id cmd) 23 "Zero Attack (23) while pre-Pool kiting")
          (when (= (fairplay-unit-cmd-ability-id cmd) 16)
            (define tx (fairplay-unit-cmd-target-x cmd))
            (define ty (fairplay-unit-cmd-target-y cmd))
            (define r-base (sqrt (+ (sqr (- tx 32.0)) (sqr (- ty 32.0)))))
            (define d-min (sqrt (+ (sqr (- tx 25.0)) (sqr (- ty 32.0)))))
            (check-true (and (>= r-base 8.0) (<= r-base 12.5) (> tx 32.0) (>= d-min 7.5))
                        (format "Expected wide 8.5..12.0t open-side kite waypoint away from minerals, got (~a,~a) r=~a dmin=~a"
                                tx ty r-base d-min))
            (set! open-loop-hits (add1 open-loop-hits))))))
    (check-true (>= open-loop-hits 2) "Expected >=2 wide open-side pure MOVE (16) kite waypoints")
    ;; (b) Pool started + <100M (40M) + >=4 Probes inside <=6.5t mineral pocket + only 4 Drones left -> STILL kites all 4!
    (define r-4d (step-live-bot-runtime! rt-z3 (mk-z3-obs 1420 40 4 #t)))
    (check-equal? (length (hash-ref (hash-ref r-4d 'telemetry) 'leased-def-worker-tags)) 4
                  "Even with <100M and only 4 Drones left, >=4 Probes in mineral pocket drops keep-target to 0")
    (define aud-z3
      (audit-event-trace-fairplay
       (controller-step-results->trace-events (reverse step-pairs) #:initial-cam-xy '(32.0 . 32.0))
       1450 #:initial-cam-xy '(32.0 . 32.0) #:worker-tags drone-set #:strict-bot? #t))
    (check-equal? (hash-ref (hash-ref aud-z3 'metrics) 'drill_stack_violations) 0)
    (check-equal? (hash-ref (hash-ref aud-z3 'metrics) 'offscreen_viewport_violations) 0))

  (test-case "W46-O1c: Zerg Hatchery combat staging rally emits 211 (RALLY_HATCHERY_UNITS), not 3673"
    (define rt-zr (make-live-bot-runtime #:race 'Zerg))
    (define open-grids (hash 'width 200 'height 200 'placement-pred (lambda (_x _y) #t) 'pathing-pred (lambda (_x _y) #t)))
    (define zr-obs
      (hash 'frame 4000 'race 'Zerg 'enemy-race 'Protoss
            'minerals 100 'gas 0 'supply-used 40 'supply-cap 52
            'base-x 32.0 'base-y 32.0 'natural-x 54.0 'natural-y 32.0 'enemy-x 160.0 'enemy-y 160.0
            'map-grids open-grids
            'ally-buildings (list (hash 'id 94501 'type 'hatchery 'x 32.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0)
                                  (hash 'id 94502 'type 'hatchery 'x 54.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0))))
    (define saw-211? #f)
    (define saw-3673? #f)
    (for ([f (in-range 4000 4280 4)])
      (define r (step-live-bot-runtime! rt-zr (hash-set zr-obs 'frame f)))
      (for ([cmd (in-list (fairplay-step-result-wire-unit-commands (hash-ref r 'fairplay-step-result)))])
        (when (= (fairplay-unit-cmd-ability-id cmd) 211) (set! saw-211? #t))
        (when (= (fairplay-unit-cmd-ability-id cmd) 3673) (set! saw-3673? #t))))
    (check-true saw-211? "Zerg Hatchery combat staging rally must emit AbilityId 211 (RALLY_HATCHERY_UNITS)")
    (check-false saw-3673? "Zerg Hatcheries must NEVER emit generic 3673 (RALLY_UNITS)")
    (define pr-ht (hash-ref (rt-l2-scratch rt-zr) 'v2-prod-rally-ht #f))
    (check-true (and (hash? pr-ht) (hash-has-key? pr-ht 94501) (hash-has-key? pr-ht 94502))
                "Committed 211 Hatchery rally must record both Hatcheries in v2-prod-rally-ht"))

  (test-case "W46-O6: 32f in-flight Overseer morph TTL stops multi-step morph stacking and clears on cocoon"
    (define rt-ov (make-live-bot-runtime #:race 'Zerg))
    (define (mk-ov-obs f ov1-type)
      (hash 'frame f 'race 'Zerg 'enemy-race 'Terran
            'minerals 500 'gas 500 'supply-used 70 'supply-cap 110
            'base-x 32.0 'base-y 32.0 'natural-x 54.0 'natural-y 32.0 'enemy-x 160.0 'enemy-y 160.0
            'ally-buildings (list (hash 'id 95001 'type 'lair 'x 32.0 'y 32.0 'hp 2000 'max-hp 2000 'build-progress 1.0)
                                  (hash 'id 95002 'type 'hatchery 'x 54.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0)
                                  (hash 'id 95003 'type 'spawning-pool 'x 35.0 'y 28.0 'hp 1000 'max-hp 1000 'build-progress 1.0))
            'ally-units (append
                         (for/list ([i (in-range 24)]) (hash 'id (+ 95100 i) 'type 'drone 'x 30.0 'y 32.0 'hp 40 'max-hp 40))
                         (for/list ([i (in-range 12)]) (hash 'id (+ 95200 i) 'type 'roach 'x 36.0 'y 32.0 'hp 145 'max-hp 145))
                         (list (hash 'id 95301 'type ov1-type 'x 33.0 'y 33.0 'hp 200 'max-hp 200)
                               (hash 'id 95302 'type 'overlord 'x 34.0 'y 33.0 'hp 200 'max-hp 200)
                               (hash 'id 95303 'type 'overlord 'x 35.0 'y 33.0 'hp 200 'max-hp 200)))
            'enemy-units (list (hash 'id 95901 'type 'banshee 'x 110.0 'y 110.0 'hp 140 'max-hp 140 'cloaked? #t))))
    (define morph-cmds-f1 0)
    (define morph-cmds-f2 0)
    (define r1 (step-live-bot-runtime! rt-ov (mk-ov-obs 10000 'overlord)))
    (for ([c (in-list (fairplay-step-result-wire-unit-commands (hash-ref r1 'fairplay-step-result)))])
      (when (= (fairplay-unit-cmd-ability-id c) 1448)
        (set! morph-cmds-f1 (+ morph-cmds-f1 (length (fairplay-unit-cmd-unit-tags c))))))
    (check-equal? morph-cmds-f1 1 "First step should emit exactly 1 MORPH_OVERSEER (1448)")
    (define ttl-ht (hash-ref (rt-l2-scratch rt-ov) 'v2-inflight-morph-ttl-ht #f))
    (check-true (and (hash? ttl-ht) (= (length (hash-ref ttl-ht 'overseer '())) 1))
                "Emitted 1448 must record 1 in-flight Overseer morph with 32f TTL")
    ;; Next step (+4f) before OverlordCocoon materializes: TTL must hold count so ZERO extra 1448 fires!
    (define r2 (step-live-bot-runtime! rt-ov (mk-ov-obs 10004 'overlord)))
    (for ([c (in-list (fairplay-step-result-wire-unit-commands (hash-ref r2 'fairplay-step-result)))])
      (when (= (fairplay-unit-cmd-ability-id c) 1448)
        (set! morph-cmds-f2 (+ morph-cmds-f2 (length (fairplay-unit-cmd-unit-tags c))))))
    (check-equal? morph-cmds-f2 0 "Within 32f TTL, second step must NOT stack a duplicate MORPH_OVERSEER (1448)")
    ;; Once 95301 materializes as 'overlord-cocoon, TTL entry clears immediately!
    (void (step-live-bot-runtime! rt-ov (mk-ov-obs 10008 'overlord-cocoon)))
    (check-null (hash-ref (hash-ref (rt-l2-scratch rt-ov) 'v2-inflight-morph-ttl-ht) 'overseer '())))

  (test-case "W46-O7a: Last surviving mined-out Terran Orbital floats (3679) when safe, blocked under threat"
    (define open-grids (hash 'width 200 'height 200 'placement-pred (lambda (_x _y) #t) 'pathing-pred (lambda (_x _y) #t)))
    (define (mk-oc-obs enemies)
      (hash 'frame 18000 'race 'Terran 'enemy-race 'Terran
            'minerals 20 'gas 200 'supply-used 40 'supply-cap 70
            'base-x 32.0 'base-y 32.0 'natural-x 54.0 'natural-y 32.0 'enemy-x 160.0 'enemy-y 160.0
            'map-grids open-grids
            'expansion-pads '((32.0 . 32.0) (54.0 . 32.0) (84.0 . 36.0))
            'mineral-patches (for/list ([i (in-range 6)])
                               (hash 'id (+ 95501 i) 'type 'mineral-field 'x 88.0 'y (+ 33.0 (* 1.2 i)) 'mineral-contents 1500))
            'ally-buildings (list (hash 'id 95401 'type 'orbital-command 'x 32.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0 'order-count 0))
            'ally-units (for/list ([i (in-range 12)]) (hash 'id (+ 95410 i) 'type 'scv 'x 30.0 'y 32.0 'hp 45 'max-hp 45))
            'enemy-units enemies))
    ;; Safe mined-out last OC -> MUST lift (3679)!
    (define rt-oc1 (make-live-bot-runtime #:race 'Terran))
    (define r-safe (step-live-bot-runtime! rt-oc1 (mk-oc-obs '())))
    (check-true (and (ormap (lambda (c) (and (= (fairplay-unit-cmd-ability-id c) 3679) (memv 95401 (fairplay-unit-cmd-unit-tags c))))
                            (fairplay-step-result-wire-unit-commands (hash-ref r-safe 'fairplay-step-result)))
                     #t)
                "Safe last surviving mined-out Orbital Command must emit LIFT (3679)")
    ;; Threatened last OC (enemy <=26t) -> MUST NOT lift!
    (define rt-oc2 (make-live-bot-runtime #:race 'Terran))
    (define r-thr (step-live-bot-runtime! rt-oc2 (mk-oc-obs (list (hash 'id 95499 'type 'marine 'x 46.0 'y 32.0 'hp 45 'max-hp 45)))))
    (check-false (ormap (lambda (c) (= (fairplay-unit-cmd-ability-id c) 3679))
                        (fairplay-step-result-wire-unit-commands (hash-ref r-thr 'fairplay-step-result)))
                 "Threatened last Orbital Command (enemy <=26t) must NOT lift"))

  (test-case "W46-O7d & W46-O8b: Hallucination >=125e/2-base gate + 180s backoff & Terran stale-ring scan"
    (define (has-ab? res aid)
      (ormap (lambda (c) (= (fairplay-unit-cmd-ability-id c) aid))
             (fairplay-step-result-wire-unit-commands (hash-ref res 'fairplay-step-result))))
    (define (mk-hl-obs f n-bases n-sentries s-en gas-rate)
      (hash 'frame f 'race 'Protoss 'enemy-race 'Protoss
            'minerals 300 'gas 100 'supply-used 40 'supply-cap 62 'gas-income-rate gas-rate
            'base-x 32.0 'base-y 32.0 'natural-x 54.0 'natural-y 34.0 'enemy-x 160.0 'enemy-y 160.0
            'ally-buildings (take (list (hash 'id 96001 'type 'nexus 'x 32.0 'y 32.0 'hp 1000 'max-hp 1000 'build-progress 1.0)
                                        (hash 'id 96002 'type 'nexus 'x 54.0 'y 34.0 'hp 1000 'max-hp 1000 'build-progress 1.0))
                                  n-bases)
            'ally-units (for/list ([i (in-range n-sentries)])
                          (hash 'id (+ 96010 i) 'type 'sentry 'x (+ 34.0 (* 0.5 i)) 'y 33.0
                                'hp 40 'max-hp 40 'shield 40 'max-shield 40 'energy s-en 'build-progress 1.0))))
    ;; (a) 1 base + 0 gas rate even with 130e Sentry -> BLOCKED!
    (define rt-hl1 (make-live-bot-runtime #:race 'Protoss))
    (void (step-live-bot-runtime! rt-hl1 (hash 'frame 4 'race 'Protoss 'base-x 32.0 'base-y 32.0)))
    (check-false (has-ab? (step-live-bot-runtime! rt-hl1 (mk-hl-obs 4800 1 1 130.0 0.0)) 2114)
                 "1-base 0-gas-rate Protoss must NOT cast hallucination-oracle (2114)")
    ;; (b) 2 bases + 1 Sentry at 80e (<125e, reserves 75e for Guardian Shield) -> BLOCKED!
    (check-false (has-ab? (step-live-bot-runtime! rt-hl1 (mk-hl-obs 4808 2 1 80.0 108.0)) 2114)
                 "Single Sentry <125e must reserve energy for Guardian Shield and NOT cast 2114")
    ;; (c) 2 bases + 1 Sentry at 125e -> ALLOWED! Then unchanged enemy state backs off cadence to 180s (4032f)!
    (check-true (has-ab? (step-live-bot-runtime! rt-hl1 (mk-hl-obs 4816 2 1 125.0 108.0)) 2114)
                "2-base >=125e Sentry must cast hallucination-oracle (2114)")
    (check-false (has-ab? (step-live-bot-runtime! rt-hl1 (mk-hl-obs 6400 2 1 140.0 108.0)) 2114)
                 "Unchanged enemy state after prior hallucination must back off past 65s (to 180s)")
    (check-true (has-ab? (step-live-bot-runtime! rt-hl1 (mk-hl-obs 8880 2 1 140.0 108.0)) 2114)
                "After 180s (4032f) backoff, hallucination-oracle (2114) recasts cleanly")
    ;; (d) W46-O8b + W50-P0-2: Stale-ring scan is gated off on 2 OCs <12:00 / <1500M to protect MULEs,
    ;;     and fires once >=3 Orbitals + (>=12:00 or >=1500M or >=150e overflow) holds!
    (define rt-rs-blk (make-live-bot-runtime #:race 'Terran))
    (define rs-obs-2oc
      (hash 'frame 8000 'race 'Terran 'enemy-race 'Protoss
            'minerals 300 'gas 150 'supply-used 60 'supply-cap 90 'enemy-confirmed-bases 1
            'base-x 32.0 'base-y 32.0 'natural-x 54.0 'natural-y 34.0 'enemy-x 160.0 'enemy-y 160.0
            'expansion-pads '((32.0 . 32.0) (54.0 . 34.0) (136.0 . 158.0) (160.0 . 160.0))
            'ally-buildings (list (hash 'id 96201 'type 'orbital-command 'x 32.0 'y 32.0 'hp 1500 'max-hp 1500 'energy 110.0 'build-progress 1.0)
                                  (hash 'id 96202 'type 'orbital-command 'x 54.0 'y 34.0 'hp 1500 'max-hp 1500 'energy 80.0 'build-progress 1.0))
            'ally-units (for/list ([i (in-range 16)]) (hash 'id (+ 96210 i) 'type 'scv 'x 30.0 'y 32.0 'hp 45 'max-hp 45))))
    (define saw-2oc-ring-scan? #f)
    (for ([f '(8000 8008 8016 8024 8032)])
      (define r (step-live-bot-runtime! rt-rs-blk (hash-set rs-obs-2oc 'frame f)))
      (when (ormap (lambda (c) (= (fairplay-unit-cmd-ability-id c) 399))
                   (fairplay-step-result-wire-unit-commands (hash-ref r 'fairplay-step-result)))
        (set! saw-2oc-ring-scan? #t)))
    (check-false saw-2oc-ring-scan? "W50-P0-2: 2-OC Terran <12:00 / <1500M must NOT spend OC energy on speculative stale-ring scans")
    (define rt-rs (make-live-bot-runtime #:race 'Terran))
    (define rs-obs
      (hash-set* rs-obs-2oc
                 'minerals 1600
                 'ally-buildings (list (hash 'id 96201 'type 'orbital-command 'x 32.0 'y 32.0 'hp 1500 'max-hp 1500 'energy 155.0 'build-progress 1.0)
                                       (hash 'id 96202 'type 'orbital-command 'x 54.0 'y 34.0 'hp 1500 'max-hp 1500 'energy 80.0 'build-progress 1.0)
                                       (hash 'id 96203 'type 'orbital-command 'x 32.0 'y 60.0 'hp 1500 'max-hp 1500 'energy 60.0 'build-progress 1.0))))
    (define ring-scan-pt #f)
    (for ([f '(8000 8008 8016 8024 8032)])
      (define r (step-live-bot-runtime! rt-rs (hash-set rs-obs 'frame f)))
      (for ([c (in-list (fairplay-step-result-wire-unit-commands (hash-ref r 'fairplay-step-result)))])
        (when (= (fairplay-unit-cmd-ability-id c) 399)
          (set! ring-scan-pt (cons (fairplay-unit-cmd-target-x c) (fairplay-unit-cmd-target-y c))))))
    (check-true (and (pair? ring-scan-pt)
                     (<= (sqrt (+ (sqr (- (car ring-scan-pt) 136.0)) (sqr (- (cdr ring-scan-pt) 158.0)))) 8.0))
                (format "Terran >=3 OCs with >=1500M / >=150e overflow & <=1 confirmed enemy base must scan stale ring pad (136,158), got ~a" ring-scan-pt)))

  (test-case "W46-O3b: OWM greed-punish override bypasses goal-net-defensive-hold? for cohesive >=32-sup army"
    (define rt-gp (make-live-bot-runtime #:race 'Protoss))
    (define gp-obs
      (hash 'frame 9000 'race 'Protoss 'enemy-race 'Protoss
            'minerals 200 'gas 150 'supply-used 90 'supply-cap 110 'enemy-confirmed-bases 4
            'base-x 32.0 'base-y 32.0 'natural-x 54.0 'natural-y 34.0 'enemy-x 160.0 'enemy-y 160.0
            'ally-buildings (list (hash 'id 96401 'type 'nexus 'x 32.0 'y 32.0 'hp 1000 'max-hp 1000 'build-progress 1.0)
                                  (hash 'id 96402 'type 'nexus 'x 54.0 'y 34.0 'hp 1000 'max-hp 1000 'build-progress 1.0))
            'ally-units (append
                         (for/list ([i (in-range 24)]) (hash 'id (+ 96410 i) 'type 'probe 'x 30.0 'y 32.0 'hp 20 'max-hp 20 'shield 20 'max-shield 20))
                         (for/list ([i (in-range 18)]) (hash 'id (+ 96500 i) 'type 'stalker 'x (+ 60.0 (* 0.4 (modulo i 6))) 'y (+ 36.0 (* 0.5 (quotient i 6)))
                                                             'hp 80 'max-hp 80 'shield 80 'max-shield 80)))
            'enemy-buildings (list (hash 'id 96601 'type 'fleet-beacon 'x 158.0 'y 158.0 'hp 500 'max-hp 500 'build-progress 1.0)
                                   (hash 'id 96602 'type 'stargate 'x 155.0 'y 158.0 'hp 600 'max-hp 600 'build-progress 1.0)
                                   (hash 'id 96603 'type 'stargate 'x 152.0 'y 158.0 'hp 600 'max-hp 600 'build-progress 1.0))))
    (define r-gp (step-live-bot-runtime! rt-gp gp-obs))
    (check-not-equal? (hash-ref (rt-l2-scratch rt-gp) 'v2-last-tac-pos 'hold) 'defend
                      "Cohesive >=32-sup Protoss army vs 4-base FleetBeacon/2-SG greed must not clamp to defend")
    (check-equal? (hash-ref (rt-l2-scratch rt-gp) 'v2-last-tac-pos 'hold) 'attack
                  "Cohesive >=32-sup army punishing enemy tech/base greed must release to 'attack"))

  (test-case "W47-OPEN-1: Cyclic pre-Pool kite waypoint advancement + injured-Drone non-eviction + 14t/96f all-evac exit hysteresis"
    (define rt-k1 (make-live-bot-runtime #:race 'Zerg))
    (define drone-tags (for/list ([i (in-range 12)]) (+ 97001 i)))
    (define injured-tags (take drone-tags 3)) ; 3 injured Drones at 10 HP (<= SC2-FIGHTING-WORKER-DISENGAGE-HP)
    (define drone-set (list->seteqv drone-tags))
    (define (mk-k1-obs f mins probe-x)
      (hash 'frame f 'race 'Zerg 'enemy-race 'Protoss
            'minerals mins 'gas 0 'supply-used 12 'supply-cap 22
            'base-x 32.0 'base-y 32.0 'natural-x 58.0 'natural-y 32.0 'enemy-x 152.0 'enemy-y 152.0
            'mineral-patches (for/list ([i (in-range 6)])
                               (hash 'id (+ 97901 i) 'type 'mineral-field 'x 25.0 'y (+ 29.0 (* 1.2 i)) 'mineral-contents 1500))
            'ally-buildings (list (hash 'id 97000 'type 'hatchery 'x 32.0 'y 32.0 'z 12.0 'hp 1450.0 'max-hp 1500.0 'build-progress 1.0)
                                  (hash 'id 96999 'type 'spawning-pool 'x 35.0 'y 28.5 'z 12.0 'hp 450.0 'max-hp 900.0 'build-progress 0.35))
            'ally-units (for/list ([t (in-list drone-tags)] [i (in-naturals)])
                          (hash 'id t 'type 'drone
                                'x (+ 34.0 (* 0.25 i)) 'y 32.5 'z 12.0
                                'hp (if (< i 3) 10.0 40.0) 'max-hp 40.0))
            'enemy-units (for/list ([i (in-range 12)])
                           (hash 'id (+ 97201 i) 'type 'probe
                                 'x (+ probe-x (* 0.25 i)) 'y 33.0 'z 12.0
                                 'hp 20.0 'max-hp 20.0 'shield 20.0 'max-shield 20.0))))
    (define step-pairs '())
    (define kite-wps '())
    (define injured-kite-hits 0)
    (for ([f (in-range 1280 1444 4)])
      (define r (step-live-bot-runtime! rt-k1 (mk-k1-obs f 120 35.0)))
      (define fp-r (hash-ref r 'fairplay-step-result))
      (set! step-pairs (cons (cons f fp-r) step-pairs))
      (define leased (hash-ref (hash-ref r 'telemetry) 'leased-def-worker-tags))
      (check-equal? (length leased) 12
                    "All 12 Drones including 3 injured 10-HP Drones must stay leased during pre-Pool all-evac")
      (for ([it (in-list injured-tags)])
        (check-true (and (memv it leased) #t)
                    "Injured 10-HP kiting Drone must NEVER be evicted by SC2-FIGHTING-WORKER-DISENGAGE-HP"))
      (for ([cmd (in-list (fairplay-step-result-wire-unit-commands fp-r))])
        (define ds (filter (lambda (t) (set-member? drone-set t)) (fairplay-unit-cmd-unit-tags cmd)))
        (when (pair? ds)
          (check-not-equal? (fairplay-unit-cmd-ability-id cmd) 23 "Zero Attack (23) while pre-Pool kiting")
          (check-not-equal? (fairplay-unit-cmd-ability-id cmd) 3666 "Zero worker-gather (3666) eviction while pre-Pool all-evac active")
          (when (= (fairplay-unit-cmd-ability-id cmd) 16)
            (set! kite-wps (cons (cons (fairplay-unit-cmd-target-x cmd) (fairplay-unit-cmd-target-y cmd)) kite-wps))
            (when (andmap (lambda (it) (and (memv it ds) #t)) injured-tags)
              (set! injured-kite-hits (add1 injured-kite-hits)))))))
    ;; Count distinct waypoints separated by >= 2.0t to prove cyclic progression (zero static corner parking!)
    (define distinct-wps
      (for/fold ([acc '()]) ([pt (in-list (reverse kite-wps))])
        (if (ormap (lambda (q) (< (sqrt (+ (sqr (- (car pt) (car q))) (sqr (- (cdr pt) (cdr q))))) 2.0)) acc)
            acc
            (cons pt acc))))
    (check-true (>= (length distinct-wps) 3)
                (format "Cyclic pre-Pool kite must advance across >=3 distinct perimeter waypoints (got ~a: ~a)"
                        (length distinct-wps) distinct-wps))
    (check-true (>= injured-kite-hits 3) "All 3 injured Drones must participate in batched MOVE (16) kite cohorts")
    ;; (b) Exit hysteresis: move Probes outside 14.0t (x=52.0, dist=20t) and drop minerals <100M (40M)
    ;; Must stay latched for <96f (f=1444..1536), then cleanly unlatch at f=1540 (96f clear)!
    (for ([f (in-range 1444 1540 4)])
      (define r-hold (step-live-bot-runtime! rt-k1 (mk-k1-obs f 40 52.0)))
      (check-true (eq? (hash-ref (rt-l2-scratch rt-k1) 'v2-prepool-all-evac-latched? #f) #t)
                  (format "all-evac? must stay latched during 96f hysteresis at f=~a" f))
      (check-equal? (length (hash-ref (hash-ref r-hold 'telemetry) 'leased-def-worker-tags)) 12
                    "All 12 Drones must remain evacuated during <96f clear window"))
    (define r-exit (step-live-bot-runtime! rt-k1 (mk-k1-obs 1540 40 52.0)))
    (check-false (hash-ref (rt-l2-scratch rt-k1) 'v2-prepool-all-evac-latched? #f)
                 "all-evac? must unlatch once 0 enemy workers remain within 14.0t for >=96f")
    (check-equal? (length (hash-ref (hash-ref r-exit 'telemetry) 'leased-def-worker-tags)) 0
                  "Drones must release cleanly once 14t/96f exit hysteresis completes")
    (define aud-k1
      (audit-event-trace-fairplay
       (controller-step-results->trace-events (reverse step-pairs) #:initial-cam-xy '(32.0 . 32.0))
       1460 #:initial-cam-xy '(32.0 . 32.0) #:worker-tags drone-set #:strict-bot? #t))
    (check-equal? (hash-ref (hash-ref aud-k1 'metrics) 'drill_stack_violations) 0)
    (check-equal? (hash-ref (hash-ref aud-k1 'metrics) 'offscreen_viewport_violations) 0)
    (check-equal? (hash-ref (hash-ref aud-k1 'metrics) 'decel_skips) 0))

  (test-case "W47-OPEN-2a: Midgame mineral-line Oracle & Blink-Stalker batched worker evac + 13t/48f resume (0 FP-4 / 0 FP-8)"
    (define open-grids (hash 'width 200 'height 200 'placement-pred (lambda (_x _y) #t) 'pathing-pred (lambda (_x _y) #t)))
    (define scv-tags (for/list ([i (in-range 10)]) (+ 98101 i)))
    (define scv-set (list->seteqv scv-tags))
    (define (mk-raid-obs f th2-type enemies scv-x scv-ab)
      (hash 'frame f 'race 'Terran 'enemy-race 'Protoss
            'minerals 200 'gas 100 'supply-used 70 'supply-cap 110
            'base-x 32.0 'base-y 32.0 'natural-x 60.0 'natural-y 32.0 'enemy-x 160.0 'enemy-y 160.0
            'map-grids open-grids
            'mineral-patches (append
                              (for/list ([i (in-range 6)])
                                (hash 'id (+ 98901 i) 'type 'mineral-field 'x 25.0 'y (+ 29.0 (* 1.2 i)) 'mineral-contents 1500))
                              (for/list ([i (in-range 6)])
                                (hash 'id (+ 98951 i) 'type 'mineral-field 'x 99.0 'y (+ 29.0 (* 1.2 i)) 'mineral-contents 1500)))
            'ally-buildings (list (hash 'id 98001 'type 'orbital-command 'x 32.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0)
                                  (hash 'id 98002 'type th2-type 'x 92.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0))
            'ally-units (append
                         (for/list ([i (in-range 8)])
                           (hash 'id (+ 98020 i) 'type 'scv 'x 27.0 'y (+ 29.5 (* 0.8 i)) 'hp 45 'max-hp 45 'order-ability-id 3666))
                         (for/list ([t (in-list scv-tags)] [i (in-naturals)])
                           (hash 'id t 'type 'scv 'x scv-x 'y (+ 29.5 (* 0.6 i)) 'hp 45 'max-hp 45 'order-ability-id scv-ab)))
            'enemy-units enemies))
    ;; (a) Oracle Pulsar Beam raid at outer Planetary Fortress (PF has 0 AA!):
    ;;     Camera starts at Main (32,32), glances to raided PF (92,32), emits batched MOVE (16) toward safe Main (32,32)!
    (define rt-or (make-live-bot-runtime #:race 'Terran))
    (void (step-live-bot-runtime! rt-or (mk-raid-obs 11960 'planetary-fortress '() 96.5 3666)))
    (define or-step-pairs '())
    (define or-evac-cmd #f)
    (define oracle-e (list (hash 'id 98801 'type 'oracle 'x 96.0 'y 32.0 'hp 100 'max-hp 100 'shield 60 'max-shield 60)))
    (for ([f (in-range 12000 12044 4)])
      (define r (step-live-bot-runtime! rt-or (mk-raid-obs f 'planetary-fortress oracle-e 96.5 (if or-evac-cmd 16 3666))))
      (define fp-r (hash-ref r 'fairplay-step-result))
      (set! or-step-pairs (cons (cons f fp-r) or-step-pairs))
      (for ([cmd (in-list (fairplay-step-result-wire-unit-commands fp-r))])
        (define ss (filter (lambda (t) (set-member? scv-set t)) (fairplay-unit-cmd-unit-tags cmd)))
        (when (pair? ss)
          (check-not-equal? (fairplay-unit-cmd-ability-id cmd) 3666 "Must not send SCVs back to gather under Oracle")
          (when (= (fairplay-unit-cmd-ability-id cmd) 16)
            (check-true (>= (length ss) 4) "Mineral-line evac MOVE (16) must be batched (4+ SCVs)")
            (set! or-evac-cmd cmd)))))
    (check-true (and or-evac-cmd #t) "Oracle raid at PF mineral line must emit batched MOVE (16) evacuation")
    (check-true (< (fairplay-unit-cmd-target-x or-evac-cmd) 45.0)
                (format "Evacuated SCVs must head toward safe adjacent Main (32,32), got (~a,~a)"
                        (fairplay-unit-cmd-target-x or-evac-cmd) (fairplay-unit-cmd-target-y or-evac-cmd)))
    ;; Oracle leaves (>13.0t away at x=120.0): must hold for 48f hysteresis, then exit & resume mining!
    (define oracle-far (list (hash 'id 98801 'type 'oracle 'x 120.0 'y 32.0 'hp 100 'max-hp 100 'shield 60 'max-shield 60)))
    (for ([f (in-range 12044 12092 4)])
      (define r-h (step-live-bot-runtime! rt-or (mk-raid-obs f 'planetary-fortress oracle-far 94.0 16)))
      (set! or-step-pairs (cons (cons f (hash-ref r-h 'fairplay-step-result)) or-step-pairs))
      (check-true (hash-has-key? (hash-ref (rt-l2-scratch rt-or) 'v2-raid-evac-state-ht) 98002)
                  (format "Raid evac must stay latched during 48f >13.0t exit hysteresis at f=~a" f)))
    (define saw-resume-gather? #f)
    (for ([f (in-range 12092 12120 4)])
      (define r-res (step-live-bot-runtime! rt-or (mk-raid-obs f 'planetary-fortress oracle-far 94.0 0)))
      (define fp-r (hash-ref r-res 'fairplay-step-result))
      (set! or-step-pairs (cons (cons f fp-r) or-step-pairs))
      (check-false (hash-has-key? (hash-ref (rt-l2-scratch rt-or) 'v2-raid-evac-state-ht) 98002)
                   "Raid evac must exit once Oracle is >13.0t away for >=48f")
      (for ([cmd (in-list (fairplay-step-result-wire-unit-commands fp-r))])
        (when (and (= (fairplay-unit-cmd-ability-id cmd) 3666)
                   (ormap (lambda (t) (set-member? scv-set t)) (fairplay-unit-cmd-unit-tags cmd)))
          (set! saw-resume-gather? #t))))
    (check-true saw-resume-gather? "Evacuated SCVs must cleanly resume HARVEST_GATHER (3666) after 48f clear hysteresis")
    (define aud-or
      (audit-event-trace-fairplay
       (controller-step-results->trace-events (reverse or-step-pairs) #:initial-cam-xy '(32.0 . 32.0))
       12120 #:initial-cam-xy '(32.0 . 32.0) #:worker-tags scv-set #:strict-bot? #t))
    (check-equal? (hash-ref (hash-ref aud-or 'metrics) 'drill_stack_violations) 0)
    (check-equal? (hash-ref (hash-ref aud-or 'metrics) 'offscreen_viewport_violations) 0)
    (check-equal? (hash-ref (hash-ref aud-or 'metrics) 'decel_skips) 0)
    ;; (b) Blink Stalker pack raid on outer base -> batched MOVE (16) evacuation
    (define rt-st (make-live-bot-runtime #:race 'Terran))
    (void (step-live-bot-runtime! rt-st (mk-raid-obs 13960 'orbital-command '() 96.5 3666)))
    (define stalker-pack
      (for/list ([i (in-range 5)])
        (hash 'id (+ 98850 i) 'type 'stalker 'x (+ 95.0 (* 0.4 i)) 'y 32.5 'hp 80 'max-hp 80 'shield 80 'max-shield 80)))
    (define st-evac-cmd #f)
    (for ([f (in-range 14000 14044 4)])
      (define r (step-live-bot-runtime! rt-st (mk-raid-obs f 'orbital-command stalker-pack 96.5 (if st-evac-cmd 16 3666))))
      (for ([cmd (in-list (fairplay-step-result-wire-unit-commands (hash-ref r 'fairplay-step-result)))])
        (define ss (filter (lambda (t) (set-member? scv-set t)) (fairplay-unit-cmd-unit-tags cmd)))
        (when (and (= (fairplay-unit-cmd-ability-id cmd) 16) (>= (length ss) 4))
          (set! st-evac-cmd cmd))))
    (check-true (and st-evac-cmd #t) "Blink Stalker raid on outer mineral line must emit batched MOVE (16) evacuation")
    ;; (c) Early-game <3:00 1-base worker rush is NOT hijacked by midgame raid-evac
    (define rt-ewr (make-live-bot-runtime #:race 'Terran))
    (define ewr-obs
      (hash 'frame 1200 'race 'Terran 'enemy-race 'Protoss
            'minerals 100 'gas 0 'supply-used 14 'supply-cap 15
            'base-x 32.0 'base-y 32.0 'natural-x 58.0 'natural-y 32.0 'enemy-x 160.0 'enemy-y 160.0
            'ally-buildings (list (hash 'id 98701 'type 'command-center 'x 32.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0))
            'ally-units (for/list ([i (in-range 14)]) (hash 'id (+ 98710 i) 'type 'scv 'x 30.0 'y 32.0 'hp 45 'max-hp 45))
            'enemy-units (for/list ([i (in-range 6)]) (hash 'id (+ 98750 i) 'type 'probe 'x 35.0 'y 32.0 'hp 20 'max-hp 20 'shield 20 'max-shield 20))))
    (void (step-live-bot-runtime! rt-ewr ewr-obs))
    (check-equal? (hash-count (hash-ref (rt-l2-scratch rt-ewr) 'v2-raid-evac-state-ht (hasheqv))) 0
                  "Early-game <3:00 1-base worker rush must NOT trigger midgame raid-evac"))

  (test-case "W47-OPEN-3: Terran addon build on occupied Factory never spins/emits illegal addon cmd; legal swap fires only with valid donor"
    (define open-grids (hash 'width 200 'height 200 'placement-pred (lambda (_x _y) #t) 'pathing-pred (lambda (_x _y) #t)))
    (define (mk-fac-obs f bldgs)
      (hash 'frame f 'race 'Terran 'enemy-race 'Zerg
            'minerals 500 'gas 300 'supply-used 50 'supply-cap 90
            'base-x 32.0 'base-y 32.0 'natural-x 58.0 'natural-y 32.0 'enemy-x 160.0 'enemy-y 160.0
            'map-grids open-grids
            'ally-buildings bldgs
            'ally-units (for/list ([i (in-range 16)]) (hash 'id (+ 99120 i) 'type 'scv 'x 30.0 'y 32.0 'hp 45 'max-hp 45))
            'enemy-units (append
                          (for/list ([i (in-range 16)]) (hash 'id (+ 99200 i) 'type 'roach 'x 130.0 'y 130.0 'hp 145 'max-hp 145))
                          (for/list ([i (in-range 8)]) (hash 'id (+ 99250 i) 'type 'hydralisk 'x 132.0 'y 132.0 'hp 90 'max-hp 90)))))
    ;; (a) 1 Factory already occupied by FactoryReactor + 1 bare Barracks (NO TechLab donor):
    ;;     MUST NOT emit illegal BUILD_TECHLAB_FACTORY (454) or BUILD_REACTOR_FACTORY (455) onto occupied Factory 99102,
    ;;     and MUST NOT leave a stuck reservation or spin-lift when home is under siege / no valid donor exists!
    (define rt-occ (make-live-bot-runtime #:race 'Terran))
    (define occ-bldgs
      (list (hash 'id 99101 'type 'orbital-command 'x 32.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0 'order-count 1)
            (hash 'id 99102 'type 'factory 'x 38.0 'y 40.0 'hp 1250 'max-hp 1250 'build-progress 1.0 'order-count 0 'add-on-tag 99103)
            (hash 'id 99103 'type 'factory-reactor 'x 40.5 'y 39.5 'hp 400 'max-hp 400 'build-progress 1.0)
            (hash 'id 99104 'type 'barracks 'x 38.0 'y 34.0 'hp 1000 'max-hp 1000 'build-progress 1.0 'order-count 1)))
    (define occ-lift-cnt 0)
    (for ([f '(9000 9008 9016 9024 9032)])
      (define r (step-live-bot-runtime! rt-occ (mk-fac-obs f occ-bldgs)))
      (for ([cmd (in-list (fairplay-step-result-wire-unit-commands (hash-ref r 'fairplay-step-result)))])
        (when (memv 99102 (fairplay-unit-cmd-unit-tags cmd))
          (check-false (memv (fairplay-unit-cmd-ability-id cmd) '(454 455))
                       "Occupied Factory with Reactor must NEVER receive illegal BUILD_TECHLAB/REACTOR_FACTORY (454/455)")
          (when (= (fairplay-unit-cmd-ability-id cmd) 3679)
            (set! occ-lift-cnt (add1 occ-lift-cnt))))))
    (check-true (<= occ-lift-cnt 1)
                "Occupied Factory must NEVER spin-lift across repeated steps when no matching TechLab donor exists")
    ;; (b) Occupied Factory-Reactor + idle Barracks-TechLab donor (2 grounded Barracks so rax floor is safe):
    ;;     Verify ZERO illegal 454/455 commands and if a 2-way swap lift fires, airborne buildings land cleanly on swapped pads!
    (define rt-sw (make-live-bot-runtime #:race 'Terran))
    (define sw-bldgs
      (list (hash 'id 99201 'type 'orbital-command 'x 32.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0 'order-count 1)
            (hash 'id 99202 'type 'factory 'x 38.0 'y 40.0 'hp 1250 'max-hp 1250 'build-progress 1.0 'order-count 0 'add-on-tag 99203)
            (hash 'id 99203 'type 'factory-reactor 'x 40.5 'y 39.5 'hp 400 'max-hp 400 'build-progress 1.0)
            (hash 'id 99204 'type 'barracks 'x 38.0 'y 34.0 'hp 1000 'max-hp 1000 'build-progress 1.0 'order-count 0 'add-on-tag 99205)
            (hash 'id 99205 'type 'barracks-techlab 'x 40.5 'y 33.5 'hp 400 'max-hp 400 'build-progress 1.0 'order-count 0)
            (hash 'id 99206 'type 'barracks 'x 38.0 'y 28.0 'hp 1000 'max-hp 1000 'build-progress 1.0 'order-count 1)))
    (define saw-illegal-454? #f)
    (define saw-2way-lift? #f)
    (for ([f '(9000 9008 9016)])
      (define r (step-live-bot-runtime! rt-sw (mk-fac-obs f sw-bldgs)))
      (for ([cmd (in-list (fairplay-step-result-wire-unit-commands (hash-ref r 'fairplay-step-result)))])
        (when (and (memv 99202 (fairplay-unit-cmd-unit-tags cmd))
                   (memv (fairplay-unit-cmd-ability-id cmd) '(454 455)))
          (set! saw-illegal-454? #t))
        (when (and (= (fairplay-unit-cmd-ability-id cmd) 3679)
                   (memv 99202 (fairplay-unit-cmd-unit-tags cmd))
                   (memv 99204 (fairplay-unit-cmd-unit-tags cmd)))
          (set! saw-2way-lift? #t))))
    (check-false saw-illegal-454? "Occupied Factory must NEVER receive illegal 454/455 even with TechLab donor present")
    (when saw-2way-lift?
      ;; Once both lifted into flying state, Factory must land onto donor TechLab pad (38,34) and Barracks onto (38,40)
      (define sw-air-bldgs
        (list (hash 'id 99201 'type 'orbital-command 'x 32.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0 'order-count 1)
              (hash 'id 99202 'type 'factory-flying 'x 38.0 'y 40.0 'hp 1250 'max-hp 1250 'build-progress 1.0 'flying? #t 'order-count 0)
              (hash 'id 99203 'type 'factory-reactor 'x 40.5 'y 39.5 'hp 400 'max-hp 400 'build-progress 1.0)
              (hash 'id 99204 'type 'barracks-flying 'x 38.0 'y 34.0 'hp 1000 'max-hp 1000 'build-progress 1.0 'flying? #t 'order-count 0)
              (hash 'id 99205 'type 'barracks-techlab 'x 40.5 'y 33.5 'hp 400 'max-hp 400 'build-progress 1.0 'order-count 0)
              (hash 'id 99206 'type 'barracks 'x 38.0 'y 28.0 'hp 1000 'max-hp 1000 'build-progress 1.0 'order-count 1)))
      (define fac-land-xy #f)
      (define rax-land-xy #f)
      (for ([f '(9024 9028 9032)])
        (define r-air (step-live-bot-runtime! rt-sw (mk-fac-obs f sw-air-bldgs)))
        (for ([cmd (in-list (fairplay-step-result-wire-unit-commands (hash-ref r-air 'fairplay-step-result)))])
          (when (= (fairplay-unit-cmd-ability-id cmd) 3678)
            (when (memv 99202 (fairplay-unit-cmd-unit-tags cmd))
              (set! fac-land-xy (cons (fairplay-unit-cmd-target-x cmd) (fairplay-unit-cmd-target-y cmd))))
            (when (memv 99204 (fairplay-unit-cmd-unit-tags cmd))
              (set! rax-land-xy (cons (fairplay-unit-cmd-target-x cmd) (fairplay-unit-cmd-target-y cmd)))))))
      (check-equal? fac-land-xy '(38.0 . 34.0) "2-way swap must land Factory onto donor Barracks TechLab pad")
      (check-equal? rax-land-xy '(38.0 . 40.0) "2-way swap must land donor Barracks onto Factory Reactor pad")))

  ;; ===========================================================================
  ;; Wave 48 Phase 2 Lane 1: W48-OPEN-1 (vc Pre-Signature-Unit Grace & Clean Fallback)
  ;;                         & W48-OPEN-5 (Universal Shift-Queued CG 9 Ring Recon)
  ;; ===========================================================================
  (test-case "W48-OPEN-1: vc Proxy Stargate & 12-Pool stay active past 2:02 while alive, yet fall back cleanly on proxy death or Main breach"
    (define mps-w48
      (for/list ([i (in-range 8)])
        (hash 'id (+ 99300 i) 'type 'mineral-field 'x (+ 26.0 (* 0.8 i)) 'y 32.0 'minerals 1500)))
    (define main-nex-w48
      (hash 'id 99310 'type 'nexus 'x 37.0 'y 34.0 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0))
    (define main-pylon-w48
      (hash 'id 99311 'type 'pylon 'x 41.0 'y 44.0 'hp 200 'max-hp 200 'shield 200 'max-shield 200 'build-progress 1.0))
    (define main-gate-w48
      (hash 'id 99312 'type 'gateway 'x 46.0 'y 42.0 'hp 500 'max-hp 500 'shield 500 'max-shield 500 'build-progress 1.0))
    (define main-cyber-w48
      (hash 'id 99313 'type 'cybernetics-core 'x 35.0 'y 45.0 'hp 550 'max-hp 550 'shield 550 'max-shield 550 'build-progress 0.90))
    (define main-ass1-w48
      (hash 'id 99314 'type 'assimilator 'x 30.0 'y 37.0 'hp 300 'max-hp 300 'shield 300 'max-shield 300 'build-progress 1.0))
    (define main-ass2-w48
      (hash 'id 99315 'type 'assimilator 'x 41.0 'y 27.0 'hp 300 'max-hp 300 'shield 300 'max-shield 300 'build-progress 1.0))
    (define nat-pylon-w48
      (hash 'id 99316 'type 'pylon 'x 72.0 'y 36.0 'hp 200 'max-hp 200 'shield 200 'max-shield 200 'build-progress 1.0))
    (define proxy-pylon-w48
      (hash 'id 99317 'type 'pylon 'x 37.0 'y 103.0 'hp 200 'max-hp 200 'shield 200 'max-shield 200 'build-progress 1.0))
    (define proxy-sg-w48
      (hash 'id 99318 'type 'stargate 'x 40.0 'y 103.0 'hp 600 'max-hp 600 'shield 600 'max-shield 600 'build-progress 0.45))
    (define probes-20-w48
      (for/list ([i (in-range 20)])
        (hash 'id (+ 99330 i) 'type 'probe 'x (+ 34.0 (* 0.3 i)) 'y 33.0
              'hp 20 'max-hp 20 'shield 20 'max-shield 20 'order-ability-id 298 'order-target-id 99300)))
    ;; (a) #5186054 repro: pvt-proxy-stargate-voidray at f=2736 (2:02) with Cyber finishing & proxy Pylon/Stargate alive
    ;;     (or even pre-proxy at 2:02 while Cyber is finishing and 0 builders died) MUST NOT prematurely abort to :fallback!
    (define rt-sg-pre (make-live-bot-runtime #:race 'Protoss))
    (set-rt-cheese-mode?! rt-sg-pre #t)
    (set-rt-cheese-profile! rt-sg-pre 'pvt-proxy-stargate-voidray)
    (step-live-bot-runtime!
     rt-sg-pre
     (hash 'frame 2736 ; 2:02 exact #5186054 abort frame
           'race 'Protoss 'enemy-race 'Terran
           'minerals 220 'gas 150 'supply-used 21 'supply-cap 31
           'base-x 37.0 'base-y 34.0 'natural-x 65.0 'natural-y 30.0 'enemy-x 37.0 'enemy-y 145.0
           'ally-buildings (list main-nex-w48 main-pylon-w48 main-gate-w48 main-cyber-w48 main-ass1-w48 main-ass2-w48 nat-pylon-w48)
           'ally-units probes-20-w48
           'mineral-patches mps-w48))
    (check-true (cheese-mode-active? rt-sg-pre)
                "#5186054: pvt-proxy-stargate-voidray must NOT prematurely :fallback at f=2736 (2:02) before Cyber/Stargate completes")
    (check-false (eq? (rt-cheese-phase rt-sg-pre) 'fallback)
                 "#5186054: cheese phase must remain active at 2:02")
    ;; With alive proxy Pylon + Stargate building Void Ray at 2:20 (f=3136), stays active with high viability
    (step-live-bot-runtime!
     rt-sg-pre
     (hash 'frame 3136 ; 2:20
           'race 'Protoss 'enemy-race 'Terran
           'minerals 260 'gas 180 'supply-used 22 'supply-cap 39
           'base-x 37.0 'base-y 34.0 'natural-x 65.0 'natural-y 30.0 'enemy-x 37.0 'enemy-y 145.0
           'ally-buildings (list main-nex-w48 main-pylon-w48 main-gate-w48 main-cyber-w48 main-ass1-w48 main-ass2-w48 proxy-pylon-w48 proxy-sg-w48)
           'ally-units probes-20-w48
           'mineral-patches mps-w48))
    (check-true (cheese-mode-active? rt-sg-pre)
                "Active proxy Stargate building signature Void Ray at 2:20 must remain active")
    (check-true (>= (rt-cheese-opening-viability rt-sg-pre) 0.68)
                "Alive proxy Pylon + Stargate must maintain >= 0.68 opening-viability")
    ;; (b) Proxy structure destroyed at 2:30 (f=3360) with 0 forward buildings & <4 combat supply -> clean :fallback & lock release!
    (step-live-bot-runtime!
     rt-sg-pre
     (hash 'frame 3360 ; 2:30
           'race 'Protoss 'enemy-race 'Terran
           'minerals 420 'gas 180 'supply-used 22 'supply-cap 31
           'base-x 37.0 'base-y 34.0 'natural-x 65.0 'natural-y 30.0 'enemy-x 37.0 'enemy-y 145.0
           'ally-buildings (list main-nex-w48 main-pylon-w48 main-gate-w48 main-cyber-w48 main-ass1-w48 main-ass2-w48)
           'ally-units probes-20-w48
           'mineral-patches mps-w48))
    (check-false (cheese-mode-active? rt-sg-pre)
                 "Destroyed proxy Pylon/Stargate with 0 rebuilds must cleanly exit cheese mode")
    (check-equal? (rt-cheese-phase rt-sg-pre) 'fallback
                  "Destroyed proxy must transition cleanly to 'fallback")
    (check-equal? (hash-ref (rt-cheese-state rt-sg-pre) 'proxy-worker-tags '()) '()
                  "Fallback must release proxy-worker-tags cleanly")
    (check-false (hash-ref (rt-cheese-state rt-sg-pre) 'committed? #f)
                 "Fallback must clear committed? lock cleanly")
    ;; (c) #5186470 repro: zvp-12pool-ling-flood commits at 1:40 and stays active at 2:45 (f=3696) vs passive 1-base Protoss
    ;;     holding at home, while still falling back cleanly if enemy breaches our Main!
    (define rt-12p (make-live-bot-runtime #:race 'Zerg))
    (set-rt-cheese-mode?! rt-12p #t)
    (set-rt-cheese-profile! rt-12p 'zvp-12pool-ling-flood)
    (define z-hatch-w48 (hash 'id 99401 'type 'hatchery 'x 32.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0))
    (define z-pool-w48 (hash 'id 99402 'type 'spawning-pool 'x 36.0 'y 36.0 'hp 1000 'max-hp 1000 'build-progress 1.0))
    (define z-drones-14
      (for/list ([i (in-range 14)])
        (hash 'id (+ 99410 i) 'type 'drone 'x (+ 29.0 (* 0.3 i)) 'y 31.0 'hp 40 'max-hp 40)))
    (define z-lings-12
      (for/list ([i (in-range 12)])
        (hash 'id (+ 99440 i) 'type 'zergling 'x (+ 55.0 (* 0.3 i)) 'y 55.0 'hp 35 'max-hp 35)))
    (define passive-e-protoss-home
      (list (hash 'id 99480 'type 'zealot 'x 158.0 'y 156.0 'hp 100 'max-hp 100 'shield 50 'max-shield 50)
            (hash 'id 99481 'type 'zealot 'x 159.0 'y 156.0 'hp 100 'max-hp 100 'shield 50 'max-shield 50)))
    (define passive-e-bldgs-home
      (list (hash 'id 99490 'type 'nexus 'x 160.0 'y 160.0 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0)
            (hash 'id 99491 'type 'gateway 'x 155.0 'y 155.0 'hp 500 'max-hp 500 'shield 500 'max-shield 500 'build-progress 1.0)))
    (for ([f '(2252 3696)]) ; 1:40 commit + 2:45 exact #5186470 false-abort frame
      (step-live-bot-runtime!
       rt-12p
       (hash 'frame f 'race 'Zerg 'enemy-race 'Protoss
             'minerals 200 'gas 50 'supply-used 22 'supply-cap 28
             'base-x 32.0 'base-y 32.0 'natural-x 58.0 'natural-y 32.0 'enemy-x 160.0 'enemy-y 160.0
             'ally-buildings (list z-hatch-w48 z-pool-w48)
             'ally-units (append z-drones-14 z-lings-12)
             'enemy-units passive-e-protoss-home
             'enemy-buildings passive-e-bldgs-home
             'mineral-patches mps-w48)))
    (check-true (cheese-mode-active? rt-12p)
                "#5186470: zvp-12pool-ling-flood must stay active at 2:45 (f=3696) when enemy merely defends on 1 base at home")
    (check-equal? (rt-cheese-phase rt-12p) 'commit
                  "#5186470: zvp-12pool-ling-flood must remain in 'commit phase while attacking")
    ;; Active Main breach (enemy Photon Cannon inside Main perimeter) triggers clean :fallback!
    (step-live-bot-runtime!
     rt-12p
     (hash 'frame 3740 'race 'Zerg 'enemy-race 'Protoss
           'minerals 200 'gas 50 'supply-used 22 'supply-cap 28
           'base-x 32.0 'base-y 32.0 'natural-x 58.0 'natural-y 32.0 'enemy-x 160.0 'enemy-y 160.0
           'ally-buildings (list z-hatch-w48 z-pool-w48)
           'ally-units (append z-drones-14 z-lings-12)
           'enemy-units passive-e-protoss-home
           'enemy-buildings (cons (hash 'id 99499 'type 'photon-cannon 'x 36.0 'y 34.0 'hp 150 'max-hp 150 'shield 150 'max-shield 150 'build-progress 1.0)
                                  passive-e-bldgs-home)
           'mineral-patches mps-w48))
    (check-equal? (rt-cheese-phase rt-12p) 'fallback
                  "Active enemy Photon Cannon breaching Main must cleanly trigger 'fallback"))

  (test-case "W48-OPEN-5: Past 3:30 stale enemy expansion pads trigger shift-queued (queue? = #t) CG 9 ring recon for Zerg, Protoss, and Terran with 0 FP-8/dup violations"
    (define exp-pads-w48
      (list '(32.0 . 32.0) '(58.0 . 32.0)
            '(140.0 . 145.0) ; enemy natural
            '(120.0 . 160.0) ; enemy 3rd
            '(160.0 . 118.0) ; enemy 4th
            '(160.0 . 160.0))) ; enemy main
    (define mps-rr
      (for/list ([i (in-range 8)])
        (hash 'id (+ 99500 i) 'type 'mineral-field 'x (+ 26.0 (* 0.8 i)) 'y 32.0 'minerals 1500)))
    (define (verify-race-ring-recon! race ally-bldgs ally-units expected-scout-tags
                                     #:keep-tag [keep-tag #f]
                                     #:researched-upgrades [res-upgs '()]
                                     #:start-frame [start-f 4800])
      (define rt-rr (make-live-bot-runtime #:race race))
      (define step-pairs '())
      (define nonq-moves '())
      (define queued-moves '())
      (define dispatched-tags (mutable-seteqv))
      (for ([f (in-range start-f (+ start-f 64) 4)]) ; past 3:30 (4704f), allows camera bind + shift-queue dispatch
        (define r
          (step-live-bot-runtime!
           rt-rr
           (hash 'frame f 'race race 'enemy-race 'Terran
                 'minerals 200 'gas 100 'supply-used 40 'supply-cap 60
                 'base-x 32.0 'base-y 32.0 'natural-x 58.0 'natural-y 32.0
                 'enemy-x 160.0 'enemy-y 160.0
                 'expansion-pads exp-pads-w48
                 'researched-upgrades res-upgs
                 'ally-buildings ally-bldgs
                 'ally-units ally-units
                 'mineral-patches mps-rr)))
        (define fp-r (hash-ref r 'fairplay-step-result))
        (set! step-pairs (cons (cons f fp-r) step-pairs))
        (define step-nonq-tags (mutable-seteqv))
        (for ([cmd (in-list (fairplay-step-result-wire-unit-commands fp-r))])
          (define ab (fairplay-unit-cmd-ability-id cmd))
          (define ts (fairplay-unit-cmd-unit-tags cmd))
          (define q? (fairplay-unit-cmd-queue? cmd))
          (unless (or q? (memv ab '(195 196 197 198 211 3673 3674 3690))) ; exclude building rally updates co-emitted with train
            (for ([t (in-list ts)])
              (check-false (set-member? step-nonq-tags t)
                           (format "W48-OPEN-5 (~a f=~a): zero duplicate non-queued tag ~a collisions" race f t))
              (set-add! step-nonq-tags t)))
          (when (and (= ab 16)
                     (= (length ts) 1)
                     (memv (car ts) expected-scout-tags)
                     (> (fairplay-unit-cmd-target-x cmd) 80.0)) ; heading toward stale enemy-side expansion ring, not home staging
            (set-add! dispatched-tags (car ts))
            (if q?
                (set! queued-moves (cons cmd queued-moves))
                (set! nonq-moves (cons cmd nonq-moves))))))
      (check-true (pair? nonq-moves)
                  (format "W48-OPEN-5 (~a): must emit initial WP1 MOVE (16, queue?=#f) to stale expansion pad" race))
      (check-true (pair? queued-moves)
                  (format "W48-OPEN-5 (~a): must emit shift-queued WP2..3 MOVE (16, queue?=#t) along expansion ring" race))
      (check-equal? (set-count dispatched-tags) 1
                    (format "W48-OPEN-5 (~a): max 1 active ring-scout dispatched per cycle (got ~a)" race (set-count dispatched-tags)))
      (when keep-tag
        (check-false (set-member? dispatched-tags keep-tag)
                     (format "W48-OPEN-5 (~a): primary army Observer/detector ~a must stay with main army" race keep-tag)))
      (define aud
        (audit-event-trace-fairplay
         (controller-step-results->trace-events (reverse step-pairs) #:initial-cam-xy '(32.0 . 32.0))
         (+ start-f 64) #:initial-cam-xy '(32.0 . 32.0) #:strict-bot? #t))
      (check-equal? (hash-ref (hash-ref aud 'metrics) 'offscreen_viewport_violations) 0
                    (format "W48-OPEN-5 (~a): 0 FP-8 off-screen viewport violations" race))
      (check-equal? (hash-ref (hash-ref aud 'metrics) 'drill_stack_violations) 0
                    (format "W48-OPEN-5 (~a): 0 drill stack violations" race)))
    ;; 1a. Zerg (Speed Overlord): edge-safe Overlord once pneumatized-carapace ready -> shift-queued across stale enemy pads
    (verify-race-ring-recon!
     'Zerg
     (list (hash 'id 99510 'type 'hatchery 'x 32.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0)
           (hash 'id 99511 'type 'spawning-pool 'x 36.0 'y 36.0 'hp 1000 'max-hp 1000 'build-progress 1.0))
     (append (for/list ([i (in-range 12)]) (hash 'id (+ 99520 i) 'type 'drone 'x 30.0 'y 32.0 'hp 40 'max-hp 40))
             (for/list ([i (in-range 6)]) (hash 'id (+ 99540 i) 'type 'zergling 'x (+ 34.0 (* 0.5 i)) 'y 34.0 'hp 35 'max-hp 35))
             (list (hash 'id 99560 'type 'overlord 'x 36.0 'y 36.0 'hp 200 'max-hp 200)))
     '(99560)
     #:researched-upgrades '(pneumatized-carapace))
    ;; 1b. Zerg (Spare Zergling midgame at >=4:00 with 2 Lings, <4 combat army so 0 FP-8b straggler hold): 1 spare Ling shift-queued
    (verify-race-ring-recon!
     'Zerg
     (list (hash 'id 99510 'type 'hatchery 'x 32.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0)
           (hash 'id 99511 'type 'spawning-pool 'x 36.0 'y 36.0 'hp 1000 'max-hp 1000 'build-progress 1.0))
     (append (for/list ([i (in-range 12)]) (hash 'id (+ 99520 i) 'type 'drone 'x 30.0 'y 32.0 'hp 40 'max-hp 40))
             (list (hash 'id 99570 'type 'zergling 'x 34.0 'y 34.0 'hp 35 'max-hp 35)
                   (hash 'id 99571 'type 'zergling 'x 36.0 'y 34.0 'hp 35 'max-hp 35)))
     '(99570 99571)
     #:researched-upgrades '()
     #:start-frame 5400)
    ;; 2a. Protoss (2 Observers): 99640 with main army at (34,34), spare 99641 at (40,38) -> spare 99641 scouts, 99640 stays!
    (verify-race-ring-recon!
     'Protoss
     (list (hash 'id 99610 'type 'nexus 'x 32.0 'y 32.0 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0)
           (hash 'id 99611 'type 'cybernetics-core 'x 36.0 'y 36.0 'hp 550 'max-hp 550 'shield 550 'max-shield 550 'build-progress 1.0))
     (append (for/list ([i (in-range 12)]) (hash 'id (+ 99620 i) 'type 'probe 'x 30.0 'y 32.0 'hp 20 'max-hp 20 'shield 20 'max-shield 20))
             (for/list ([i (in-range 4)]) (hash 'id (+ 99630 i) 'type 'stalker 'x 34.0 'y 34.0 'hp 80 'max-hp 80 'shield 80 'max-shield 80))
             (list (hash 'id 99640 'type 'observer 'x 34.0 'y 34.0 'hp 40 'max-hp 40 'shield 20 'max-shield 20)
                   (hash 'id 99641 'type 'observer 'x 40.0 'y 38.0 'hp 40 'max-hp 40 'shield 20 'max-shield 20)))
     '(99640 99641)
     #:keep-tag 99640)
    ;; 2b. Protoss (Hallucination Oracle): existing hallucination-oracle scouts expansion ring with shift-queue!
    (verify-race-ring-recon!
     'Protoss
     (list (hash 'id 99610 'type 'nexus 'x 32.0 'y 32.0 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0))
     (append (for/list ([i (in-range 12)]) (hash 'id (+ 99620 i) 'type 'probe 'x 30.0 'y 32.0 'hp 20 'max-hp 20 'shield 20 'max-shield 20))
             (list (hash 'id 99650 'type 'oracle 'x 36.0 'y 34.0 'hp 100 'max-hp 100 'shield 60 'max-shield 60 'is-hallucination #t 'hallucination? #t)))
     '(99650))
    ;; 3. Terran: 1 early Reaper (1 Orbital, before W46 O8b 2-Orbital ring scans) -> Reaper shift-queued across stale pads
    (verify-race-ring-recon!
     'Terran
     (list (hash 'id 99710 'type 'orbital-command 'x 32.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0 'energy 50.0)
           (hash 'id 99711 'type 'barracks 'x 36.0 'y 36.0 'hp 1000 'max-hp 1000 'build-progress 1.0))
     (append (for/list ([i (in-range 12)]) (hash 'id (+ 99720 i) 'type 'scv 'x 30.0 'y 32.0 'hp 45 'max-hp 45))
             (list (hash 'id 99740 'type 'reaper 'x 36.0 'y 34.0 'hp 60 'max-hp 60)))
     '(99740)))

  (test-case "Expansion scouts skip a remembered town hall and still check open pads"
    (define rt (make-live-bot-runtime #:race 'Zerg))
    (define orders '())
    (define (step f)
      (define obs
        (hash 'frame f 'race 'Zerg 'enemy-race 'Terran 'enable-opponent-world-model #t
              'base-x 32.0 'base-y 32.0 'natural-x 58.0 'natural-y 32.0
              'enemy-x 160.0 'enemy-y 160.0
              'minerals 200 'gas 100 'supply-used 40 'supply-cap 60
              'expansion-pads '((32.0 . 32.0) (58.0 . 32.0) (140.0 . 145.0)
                                (120.0 . 160.0) (160.0 . 118.0) (160.0 . 160.0))
              'ally-buildings (list (hash 'id 1 'type 'hatchery 'x 32.0 'y 32.0 'build-progress 1.0))
              'ally-units (append
                           (for/list ([i (in-range 12)])
                             (hash 'id (+ 100 i) 'type 'drone 'x 30.0 'y 32.0 'hp 40 'max-hp 40))
                           (for/list ([id '(300 301)])
                             (hash 'id id 'type 'zergling 'x 34.0 'y 34.0 'hp 35 'max-hp 35)))
              'enemy-buildings
              (if (= f 3800)
                  (list (hash 'id 500 'type 'command-center 'x 140.0 'y 145.0
                              'hp 1500 'max-hp 1500 'build-progress 1.0))
                  '())))
      (define step-result (hash-ref (step-live-bot-runtime! rt obs) 'fairplay-step-result))
      (for ([cmd (in-list (fairplay-step-result-wire-unit-commands step-result))]
            #:when (and (= 16 (fairplay-unit-cmd-ability-id cmd))
                        (member (fairplay-unit-cmd-unit-tags cmd) '((300) (301)))
                        (or (fairplay-unit-cmd-queue? cmd)
                            (> (fairplay-unit-cmd-target-x cmd) 80.0))))
        (set! orders (cons (cons (fairplay-unit-cmd-target-x cmd)
                                 (fairplay-unit-cmd-target-y cmd)) orders))))
    (step 3800)
    (for ([f (in-range 5400 5464 4)]) (step f))
    (define (visits? x y radius)
      (for/or ([pt (in-list orders)])
        (<= (+ (sqr (- (car pt) x)) (sqr (- (cdr pt) y))) (sqr radius))))
    (check-false (visits? 140 145 10) (format "Known expansion in scout route ~a" orders))
    (check-true (visits? 120 160 4))
    (check-equal? (length orders) 1
                  "The second open pad is across the occupied base from the first"))

  (test-case "W49-OPEN-1: Hard-gate worker-rush & defend-worker-rush to < 3:30 (4704f), <= 4.0 combat sup, and 0 nearby PF/Bunker/Tank"
    (define own-hatches
      (list (hash 'id 98001 'type 'hatchery 'x 32.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0)
            (hash 'id 98002 'type 'hatchery 'x 58.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0)))
    (define own-drones
      (for/list ([i (in-range 14)])
        (hash 'id (+ 98010 i) 'type 'drone 'x (+ 29.0 (* 0.3 i)) 'y 32.0 'hp 40 'max-hp 40)))
    (define repairing-scvs-6
      (for/list ([i (in-range 6)])
        (hash 'id (+ 98100 i) 'type 'scv 'x (+ 70.0 (* 0.5 i)) 'y 32.0 'hp 45 'max-hp 45)))
    (define proxy-pf
      (list (hash 'id 98150 'type 'planetary-fortress 'x 72.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0)))
    (define proxy-bunker
      (list (hash 'id 98151 'type 'bunker 'x 72.0 'y 32.0 'hp 400 'max-hp 400 'build-progress 1.0)))
    (define rush-probes-12
      (for/list ([i (in-range 12)])
        (hash 'id (+ 98200 i) 'type 'probe 'x (+ 40.0 (* 0.4 i)) 'y 32.0 'hp 20 'max-hp 20 'shield 20 'max-shield 20)))
    (define enemy-marines-6
      (for/list ([i (in-range 6)])
        (hash 'id (+ 98250 i) 'type 'marine 'x (+ 44.0 (* 0.4 i)) 'y 34.0 'hp 45 'max-hp 45)))
    ;; 1a. Frame-perception unit checks
    (define fp-real-12probe
      (build-frame-perception 1500 own-drones (list (car own-hatches)) rush-probes-12 '() #:race 'Zerg))
    (check-true (threat-summary-worker-rush? (fp-threat-summary fp-real-12probe))
                "Real 12-Probe rush at f=1500 (1:07) must still trigger threat-summary-worker-rush?")
    (define fp-pf-f8200
      (build-frame-perception 8200 own-drones own-hatches repairing-scvs-6 proxy-pf #:race 'Zerg))
    (check-false (threat-summary-worker-rush? (fp-threat-summary fp-pf-f8200))
                 "6 repairing SCVs at proxy PF at f=8200 (6:06, #5186380) must NEVER trigger worker-rush")
    (define fp-probes-f24000
      (build-frame-perception 24000 own-drones own-hatches (take rush-probes-12 6) '() #:race 'Zerg))
    (check-false (threat-summary-worker-rush? (fp-threat-summary fp-probes-f24000))
                 "6 enemy Probes near expansion at f=24000 (17:50, #5187140) must NEVER trigger worker-rush")
    (define fp-early-pf
      (build-frame-perception 3000 own-drones own-hatches repairing-scvs-6 proxy-pf #:race 'Zerg))
    (check-false (threat-summary-worker-rush? (fp-threat-summary fp-early-pf))
                 "Early (<3:30) proxy PF within 30t with repairing SCVs must NOT trigger worker-rush")
    (define fp-early-bunker
      (build-frame-perception 3000 own-drones own-hatches repairing-scvs-6 proxy-bunker #:race 'Zerg))
    (check-false (threat-summary-worker-rush? (fp-threat-summary fp-early-bunker))
                 "Early (<3:30) proxy Bunker within 30t with repairing SCVs must NOT trigger worker-rush")
    (define fp-early-combat-pull
      (build-frame-perception 3000 own-drones (list (car own-hatches))
                              (append (take rush-probes-12 6) enemy-marines-6) '() #:race 'Zerg))
    (check-false (threat-summary-worker-rush? (fp-threat-summary fp-early-combat-pull))
                 "Early (<3:30) 6-Marine (>4.0 combat sup) + 6-worker pull must NOT trigger pure worker-rush")

    ;; 1b. Closed-loop step-live-bot-runtime! checks (#5186380 f=8200, #5187140 f=24000, real f=1500)
    (define mps-w49
      (for/list ([i (in-range 8)])
        (hash 'id (+ 98300 i) 'type 'mineral-field 'x (+ 26.0 (* 0.8 i)) 'y 32.0 'minerals 1500)))
    (define rt-pf (make-live-bot-runtime #:race 'Zerg))
    (for ([f (in-range 8200 8232 8)])
      (define r
        (step-live-bot-runtime!
         rt-pf
         (hash 'frame f 'race 'Zerg 'enemy-race 'Terran
               'minerals 400 'gas 150 'supply-used 52 'supply-cap 66
               'base-x 32.0 'base-y 32.0 'natural-x 58.0 'natural-y 32.0
               'enemy-x 160.0 'enemy-y 160.0
               'ally-buildings (append own-hatches
                                       (list (hash 'id 98003 'type 'spawning-pool 'x 36.0 'y 36.0 'hp 1000 'max-hp 1000 'build-progress 1.0)
                                             (hash 'id 98004 'type 'roach-warren 'x 38.0 'y 36.0 'hp 850 'max-hp 850 'build-progress 1.0)))
               'ally-units (append own-drones
                                   (for/list ([i (in-range 6)])
                                     (hash 'id (+ 98050 i) 'type 'roach 'x (+ 48.0 (* 0.5 i)) 'y 32.0 'hp 145 'max-hp 145)))
               'enemy-units repairing-scvs-6
               'enemy-buildings proxy-pf
               'mineral-patches mps-w49)))
      (define pline (hash-ref (hash-ref r 'telemetry) 'priority-log-line ""))
      (check-not-eq? (live-bot-runtime-posture rt-pf) 'defend-worker-rush
                     (format "#5186380 repro f=~a: proxy PF + 6 SCVs must NEVER set defend-worker-rush posture" f))
      (check-false (regexp-match? #rx"post=defend-worker-rush" pline)
                   (format "#5186380 repro f=~a: MACRO_V2 log must NOT show post=defend-worker-rush (got ~a)" f pline)))

    (define rt-late (make-live-bot-runtime #:race 'Zerg))
    (for ([f (in-range 24000 24032 8)])
      (define r
        (step-live-bot-runtime!
         rt-late
         (hash 'frame f 'race 'Zerg 'enemy-race 'Protoss
               'minerals 800 'gas 400 'supply-used 110 'supply-cap 130
               'base-x 32.0 'base-y 32.0 'natural-x 58.0 'natural-y 32.0
               'enemy-x 160.0 'enemy-y 160.0
               'ally-buildings (append own-hatches
                                       (list (hash 'id 98003 'type 'spawning-pool 'x 36.0 'y 36.0 'hp 1000 'max-hp 1000 'build-progress 1.0)))
               'ally-units own-drones
               'enemy-units (take rush-probes-12 6)
               'enemy-buildings '()
               'mineral-patches mps-w49)))
      (define pline (hash-ref (hash-ref r 'telemetry) 'priority-log-line ""))
      (check-not-eq? (live-bot-runtime-posture rt-late) 'defend-worker-rush
                     (format "#5187140 repro f=~a: late-game 6 Probes must NEVER set defend-worker-rush posture" f))
      (check-false (regexp-match? #rx"post=defend-worker-rush" pline)
                   (format "#5187140 repro f=~a: MACRO_V2 log must NOT show post=defend-worker-rush" f)))

    (define rt-real (make-live-bot-runtime #:race 'Zerg))
    (define saw-real-wr? #f)
    (for ([f (in-range 1500 1540 8)])
      (define r
        (step-live-bot-runtime!
         rt-real
         (hash 'frame f 'race 'Zerg 'enemy-race 'Protoss
               'minerals 200 'gas 0 'supply-used 14 'supply-cap 22
               'base-x 32.0 'base-y 32.0 'natural-x 58.0 'natural-y 32.0
               'enemy-x 160.0 'enemy-y 160.0
               'ally-buildings (list (car own-hatches))
               'ally-units own-drones
               'enemy-units rush-probes-12
               'enemy-buildings '()
               'mineral-patches mps-w49)))
      (define pline (hash-ref (hash-ref r 'telemetry) 'priority-log-line ""))
      (when (or (eq? (live-bot-runtime-posture rt-real) 'defend-worker-rush)
                (regexp-match? #rx"post=defend-worker-rush" pline))
        (set! saw-real-wr? #t)))
    (check-true saw-real-wr?
                "Real 12-Probe rush at f=1500 must STILL trigger defend-worker-rush cleanly"))

  (test-case "W49-OPEN-3: Winning-endgame sweep (sup >= 90, 0 visible enemies >= 25s) advances across pads + corners with active orders and 0 FP-8 violations"
    (define exp-pads-sw
      '((32.0 . 32.0) (58.0 . 32.0) (32.0 . 60.0)
        (160.0 . 160.0) (134.0 . 160.0) (34.0 . 74.0)))
    (define mps-sw
      (for/list ([i (in-range 8)])
        (hash 'id (+ 98400 i) 'type 'mineral-field 'x (+ 26.0 (* 0.8 i)) 'y 32.0 'minerals 1500)))
    (define ally-bldgs-sw
      (list (hash 'id 98410 'type 'orbital-command 'x 32.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0 'energy 20.0)
            (hash 'id 98411 'type 'orbital-command 'x 58.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0 'energy 20.0)))
    (define (make-army-at ax ay)
      (append
       (for/list ([i (in-range 12)])
         (hash 'id (+ 98420 i) 'type 'scv 'x (+ 29.0 (* 0.3 i)) 'y 32.0 'hp 45 'max-hp 45))
       (for/list ([i (in-range 30)])
         (hash 'id (+ 98500 i) 'type 'marauder
               'x (+ ax (* 0.3 (modulo i 6))) 'y (+ ay (* 0.3 (quotient i 6)))
               'hp 125 'max-hp 125))
       (for/list ([i (in-range 30)])
         (hash 'id (+ 98600 i) 'type 'marine
               'x (+ ax 2.5 (* 0.3 (modulo i 6))) 'y (+ ay (* 0.3 (quotient i 6)))
               'hp 45 'max-hp 45))
       (for/list ([i (in-range 4)])
         (hash 'id (+ 98700 i) 'type 'medivac
               'x (+ ax 1.0 (* 0.5 i)) 'y (+ ay 2.0)
               'hp 150 'max-hp 150 'energy 100 'flying? #t))))
    (define rt-sw (make-live-bot-runtime #:race 'Terran))
    (define step-pairs-sw '())
    (define seen-active-wps (mutable-set))
    (define emitted-atk-targets (mutable-set))
    (define emitted-atk-cmd-cnt 0)
    (define army-x 134.0)
    (define army-y 160.0)
    (define moved-to-first-wp? #f)
    (define sweep-activated? #f)
    ;; Run from f=28000 through f=29760 (78.6s total: 25s trigger + >53s covering arrival + multiple 20s dwell timeouts)
    (for ([f (in-range 28000 29776 16)])
      (define r
        (step-live-bot-runtime!
         rt-sw
         (hash 'frame f 'race 'Terran 'enemy-race 'Terran
               'minerals 2000 'gas 1000 'supply-used 150 'supply-cap 200
               'map-width 200.0 'map-height 200.0
               'base-x 32.0 'base-y 32.0 'natural-x 58.0 'natural-y 32.0
               'enemy-x 160.0 'enemy-y 160.0
               'expansion-pads exp-pads-sw
               'ally-buildings ally-bldgs-sw
               'ally-units (make-army-at army-x army-y)
               'enemy-units '()
               'enemy-buildings '()
               'mineral-patches mps-sw)))
      (define fp-r (hash-ref r 'fairplay-step-result))
      (set! step-pairs-sw (cons (cons f fp-r) step-pairs-sw))
      (define sw-st (rt-endgame-sweep-state rt-sw))
      (when (hash-ref sw-st 'sweep-active? #f)
        (set! sweep-activated? #t)
        (define awp (hash-ref sw-st 'active-wp #f))
        (when (pair? awp)
          (set-add! seen-active-wps (cons (exact-round (car awp)) (exact-round (cdr awp))))
          ;; Simulate army arriving at the very first sweep waypoint to prove <=14t visit advancement,
          ;; then stay stationary so subsequent waypoints prove the 20s (448f) dwell timeout!
          (when (and (not moved-to-first-wp?) (>= f 28640))
            (set! moved-to-first-wp? #t)
            (set! army-x (car awp))
            (set! army-y (cdr awp)))))
      (for ([cmd (in-list (fairplay-step-result-wire-unit-commands fp-r))])
        (when (and (>= f 28560)
                   (memv (fairplay-unit-cmd-ability-id cmd) '(16 23))
                   (>= (length (fairplay-unit-cmd-unit-tags cmd)) 4))
          (set! emitted-atk-cmd-cnt (+ emitted-atk-cmd-cnt 1))
          (set-add! emitted-atk-targets
                    (cons (exact-round (fairplay-unit-cmd-target-x cmd))
                          (exact-round (fairplay-unit-cmd-target-y cmd)))))))
    (define sw-st-final (rt-endgame-sweep-state rt-sw))
    (define sw-wps (hash-ref sw-st-final 'waypoints '()))
    (check-true sweep-activated?
                "Winning-endgame sweep must activate once sup >= 80 and 0 enemies visible for >= 25s (560f)")
    (check-true (ormap (lambda (pt) (and (<= (abs (- (car pt) 34.0)) 1.0) (<= (abs (- (cdr pt) 74.0)) 1.0))) sw-wps)
                "Sweep waypoint list must include #5186446 hidden expansion pad (34, 74)")
    (check-true (ormap (lambda (pt) (or (>= (car pt) 166.0) (>= (cdr pt) 166.0) (<= (car pt) 26.0) (<= (cdr pt) 26.0))) sw-wps)
                "Sweep waypoint list must include playable map corners beyond expansion pads")
    (check-true (>= (set-count seen-active-wps) 3)
                (format "Sweep must deterministically advance across >= 3 distinct waypoints via visit + 20s dwell timeout (got ~a: ~s)"
                        (set-count seen-active-wps) (set->list seen-active-wps)))
    (check-true (>= emitted-atk-cmd-cnt 2)
                (format "Sweep must keep emitting batched army orders instead of stalling at orders=0 (got ~a)" emitted-atk-cmd-cnt))
    (check-true (>= (set-count emitted-atk-targets) 2)
                (format "Sweep wire commands must target >= 2 distinct map coordinates (got ~a: ~s)"
                        (set-count emitted-atk-targets) (set->list emitted-atk-targets)))
    (define sw-aud
      (audit-event-trace-fairplay
       (controller-step-results->trace-events (reverse step-pairs-sw) #:initial-cam-xy '(32.0 . 32.0))
       29776 #:initial-cam-xy '(32.0 . 32.0) #:strict-bot? #t))
    (check-equal? (hash-ref (hash-ref sw-aud 'metrics) 'offscreen_viewport_violations) 0
                  "W49-OPEN-3 sweep must produce 0 off-screen viewport violations")
    (check-equal? (hash-ref (hash-ref sw-aud 'metrics) 'drill_stack_violations) 0
                  "W49-OPEN-3 sweep must produce 0 drill stack violations")
    (check-equal? (hash-ref (hash-ref sw-aud 'metrics) 'decel_skips) 0
                  "W49-OPEN-3 sweep must produce 0 mineral decel skips")
    (check-equal? (hash-ref (hash-ref sw-aud 'metrics) 'fixation_lock_violations) 0
                  "W49-OPEN-3 sweep must produce 0 fixation lock violations")
    (check-true (hash-ref (hash-ref sw-aud 'gates) 'FP8_SELECTION_COHESION #t)
                "W49-OPEN-3 sweep must pass FP8_SELECTION_COHESION with 0 FP-8 violations"))

  (test-case "W50-P0-2: Terran 2-3 OCs under uphill-scan-reserve? cap reserve to <=1 OC (<=100e) and drop MULEs on other >=50e OCs without <12:00 speculative scans"
    ;; 1a. Pure policy check: 3 OCs under uphill-scan-reserve? (blind sieged tank on uphill enemy)
    (define latch-w50 (make-macro-policy-latch))
    (define tk-sieged-w50 (macro-self-unit-info 'siege-tank-sieged 32 70.0 70.0 8.0 #f #f #t))
    (define e-uphill-w50 (macro-enemy-info 'marauder 51 70.0 82.0 10.0 0 #f #f))
    (define scvs-w50
      (for/list ([i (in-range 16)])
        (macro-self-unit-info 'scv 45 (+ 28.0 (* 0.2 i)) 30.0 8.0 #f #t #t)))
    (define ths3-w50
      (list (macro-th-info 7101 'orbital-command 30.0 30.0 #t #f)
            (macro-th-info 7102 'orbital-command 56.0 30.0 #t #f)
            (macro-th-info 7103 'orbital-command 82.0 30.0 #t #f)))
    (define pol-3oc-uphill
      (evaluate-terran-mule-policy
       #:latch latch-w50 #:loop 7500
       #:ready-ocs (list (macro-oc-info 7101 30.0 30.0 95.0)
                         (macro-oc-info 7102 56.0 30.0 60.0)
                         (macro-oc-info 7103 82.0 30.0 55.0))
       #:self-units (append (list (macro-self-unit-info 'barracks 21 36.0 34.0 8.0 #t #f #t) tk-sieged-w50) scvs-w50)
       #:enemy-units (list e-uphill-w50)
       #:townhalls ths3-w50
       #:worker-count 40
       #:known-enemy-race 'Terran))
    (define fl-ht (terran-mule-policy-result-oc-energy-floor-ht pol-3oc-uphill))
    (check-true (terran-mule-policy-result-uphill-scan-reserve? pol-3oc-uphill)
                "Blind uphill sieged tank must set uphill-scan-reserve?")
    (check-equal? (hash-ref fl-ht 7101) 100.0
                  "Top-1 OC under >=2-OC uphill-scan-reserve? must cap reserve at 100.0e (never 150.0e!)")
    (check-equal? (hash-ref fl-ht 7102) 50.0
                  "OC #2 must keep 50.0e MULE floor under uphill-scan-reserve?")
    (check-equal? (hash-ref fl-ht 7103) 50.0
                  "OC #3 must keep 50.0e MULE floor under uphill-scan-reserve?")
    (check-false (terran-oc-mule-allowed? pol-3oc-uphill 7101 95.0)
                 "Top-1 OC at 95e holds <=100e uphill scan reserve")
    (check-true (terran-oc-mule-allowed? pol-3oc-uphill 7101 100.0)
                "Top-1 OC at 100e drops MULE while keeping 50e emergency scan")
    (check-true (terran-oc-mule-allowed? pol-3oc-uphill 7102 60.0)
                "OC #2 at 60e immediately drops MULE")
    (check-true (terran-oc-mule-allowed? pol-3oc-uphill 7103 55.0)
                "OC #3 at 55e immediately drops MULE")

    ;; 1b. Closed-loop runtime check: 2 OCs (105e, 60e) at f=8000 (<12:00, 300M) drop MULEs (171) and fire 0 speculative Scans (399)
    (define rt-m50 (make-live-bot-runtime #:race 'Terran))
    (define mps-m50
      (for/list ([i (in-range 8)])
        (hash 'id (+ 71500 i) 'type 'mineral-field 'x (+ 25.0 (* 0.8 i)) 'y 32.0 'minerals 1500 'mineral-contents 1500)))
    (define mule-obs-w50
      (hash 'frame 8000 'race 'Terran 'enemy-race 'Protoss
            'minerals 300 'gas 100 'supply-used 62 'supply-cap 90 'enemy-confirmed-bases 1
            'base-x 32.0 'base-y 32.0 'natural-x 54.0 'natural-y 34.0 'enemy-x 160.0 'enemy-y 160.0
            'expansion-pads '((32.0 . 32.0) (54.0 . 34.0) (136.0 . 158.0) (160.0 . 160.0))
            'mineral-patches mps-m50
            'ally-buildings (list (hash 'id 71201 'type 'orbital-command 'x 32.0 'y 32.0 'hp 1500 'max-hp 1500 'energy 105.0 'build-progress 1.0)
                                  (hash 'id 71202 'type 'orbital-command 'x 54.0 'y 34.0 'hp 1500 'max-hp 1500 'energy 60.0 'build-progress 1.0)
                                  (hash 'id 71203 'type 'barracks 'x 36.0 'y 36.0 'hp 1000 'max-hp 1000 'build-progress 1.0))
            'ally-units (append (for/list ([i (in-range 16)]) (hash 'id (+ 71210 i) 'type 'scv 'x 30.0 'y 32.0 'hp 45 'max-hp 45))
                                (list (hash 'id 71250 'type 'siege-tank-sieged 'x 70.0 'y 70.0 'z 8.0 'hp 175 'max-hp 175 'sieged #t)))
            'enemy-units (list (hash 'id 71290 'type 'stalker 'x 70.0 'y 82.0 'z 10.0 'hp 80 'max-hp 80 'shield 80 'max-shield 80))))
    (define mule-oc-tags-emitted (mutable-seteqv))
    (define spec-scan-count 0)
    (define m50-pairs '())
    ;; Seed initial camera at Main (32.0, 32.0) with no distant tank combat so Main is fixated,
    ;; then test 2 OCs (105e, 60e) under uphill-scan-reserve? (sieged tank + uphill enemy) at f=8000..8048
    (define m50-init-res
      (step-live-bot-runtime!
       rt-m50
       (hash-set* mule-obs-w50 'frame 7980 'enemy-units '()
                  'ally-units (for/list ([i (in-range 16)]) (hash 'id (+ 71210 i) 'type 'scv 'x 30.0 'y 32.0 'hp 45 'max-hp 45))
                  'ally-buildings (list (hash 'id 71201 'type 'orbital-command 'x 32.0 'y 32.0 'hp 1500 'max-hp 1500 'energy 20.0 'build-progress 1.0)
                                        (hash 'id 71202 'type 'orbital-command 'x 54.0 'y 34.0 'hp 1500 'max-hp 1500 'energy 20.0 'build-progress 1.0)
                                        (hash 'id 71203 'type 'barracks 'x 36.0 'y 36.0 'hp 1000 'max-hp 1000 'build-progress 1.0)))))
    (define m50-init-fb (fairplay-step-result-feedback (hash-ref m50-init-res 'fairplay-step-result)))
    (define m50-cam0 (cons (attention-feedback-cam-x m50-init-fb) (attention-feedback-cam-y m50-init-fb)))
    (for ([f (in-range 8000 8052 4)])
      (define r (step-live-bot-runtime! rt-m50 (hash-set mule-obs-w50 'frame f)))
      (define fp-r (hash-ref r 'fairplay-step-result))
      (set! m50-pairs (cons (cons f fp-r) m50-pairs))
      (for ([c (in-list (fairplay-step-result-wire-unit-commands fp-r))])
        (when (= (fairplay-unit-cmd-ability-id c) 171) ; CALLDOWN_MULE
          (for ([t (in-list (fairplay-unit-cmd-unit-tags c))])
            (set-add! mule-oc-tags-emitted t)))
        (when (= (fairplay-unit-cmd-ability-id c) 399) ; SCANNER_SWEEP
          (set! spec-scan-count (add1 spec-scan-count)))))
    (check-equal? spec-scan-count 0
                  "W50-P0-2: 2-OC Terran <12:00 / <1500M must emit 0 speculative Scanner Sweeps (399)")
    (check-true (and (set-member? mule-oc-tags-emitted 71201)
                     (set-member? mule-oc-tags-emitted 71202))
                (format "W50-P0-2: Both 105e OC #1 and 60e OC #2 must emit MULE (171) under uphill-scan-reserve? (got ~s)"
                        (set->list mule-oc-tags-emitted)))
    (define m50-aud
      (audit-event-trace-fairplay
       (controller-step-results->trace-events (reverse m50-pairs) #:initial-cam-xy m50-cam0)
       8056 #:initial-cam-xy m50-cam0 #:strict-bot? #t))
    (check-equal? (hash-ref (hash-ref m50-aud 'metrics) 'offscreen_viewport_violations) 0
                  "W50-P0-2 must produce 0 FP-8 off-screen viewport violations"))

  (test-case "W50-P0-3: Zerg overdue uninjected Hatchery preempts creep glance (1.05 > 0.90), reaches 24t assist Queen, and queues <=2 stacked injects at >=50e"
    ;; 2a. Pure policy check: 22t cross-base assist Queen reaches uninjected Hatchery (widened 18t -> 24t)
    (define dec-24t
      (plan-zerg-queen-macro-abilities
       #:queens (list (hasheq 'id 72001 'type 'queen 'x 34.0 'y 32.0 'energy 30.0 'hp 175.0 'max-hp 175.0))
       #:hatcheries (list (hasheq 'id 72101 'type 'hatchery 'x 56.0 'y 32.0 'build-progress 1.0)) ; 22.0t away!
       #:loop 5000 #:active-tumor-count 2))
    (check-equal? (zerg-queen-ability-decision-inject-pairs dec-24t) '((72001 . 72101))
                  "W50-P0-3: Ready >=25e Queen at 22.0t (<=24.0t) must reach overdue uninjected Hatchery")
    ;; 2b. Pure policy check: >=50e pinned Queen stacks 2nd inject onto already-injected Hatchery (capped at <=2!)
    (define dec-stack-ok
      (plan-zerg-queen-macro-abilities
       #:queens (list (hasheq 'id 72002 'type 'queen 'x 34.0 'y 32.0 'energy 55.0 'hp 175.0 'max-hp 175.0))
       #:hatcheries (list (hasheq 'id 72102 'type 'hatchery 'x 32.0 'y 32.0 'build-progress 1.0 'buffs '(inject-larva)))
       #:loop 5000 #:active-tumor-count 2))
    (check-equal? (zerg-queen-ability-decision-inject-pairs dec-stack-ok) '((72002 . 72102))
                  "W50-P0-3: >=50e pinned Queen must queue stacked inject onto already-injected Hatchery (stack 1 -> 2)")
    (define dec-stack-cap
      (plan-zerg-queen-macro-abilities
       #:queens (list (hasheq 'id 72002 'type 'queen 'x 34.0 'y 32.0 'energy 80.0 'hp 175.0 'max-hp 175.0))
       #:hatcheries (list (hasheq 'id 72102 'type 'hatchery 'x 32.0 'y 32.0 'build-progress 1.0 'buffs '(inject-larva)))
       #:hatch-inject-stacks (hasheqv 72102 2)
       #:loop 5000 #:active-tumor-count 2))
    (check-equal? (zerg-queen-ability-decision-inject-pairs dec-stack-cap) '()
                  "W50-P0-3: Hatchery already at 2 stacked injects must NOT queue a 3rd inject")

    ;; 2c. Closed-loop runtime check: off-screen overdue uninjected Natural Hatchery (62.5, 38.5) with 55e Queen
    ;;     preempts overdue off-screen Creep Tumor (96.5, 96.5), emits initial 251 (queue?=#f), then stacked 251 (queue?=#t), and stops at <=2!
    (define rt-z50 (make-live-bot-runtime #:race 'Zerg))
    (define z50-grids
      (hash 'width 200 'height 200
            'pathing-ref (lambda (_x _y) 1)
            'placement-ref (lambda (_x _y) 1)
            'creep-ref (lambda (_x _y) 1)
            'visibility-ref (lambda (_x _y) 2)))
    (define z50-mps
      (for/list ([i (in-range 6)])
        (hash 'id (+ 72500 i) 'type 'mineral-field 'x (+ 25.0 (* 0.8 i)) 'y 32.0 'minerals 1500 'mineral-contents 1500)))
    (define z50-tumor
      (hash 'id 72901 'type 'creep-tumor-burrowed 'x 96.5 'y 96.5
            'hp 50.0 'max-hp 50.0 'build-progress 1.0 'cooldown 0.0 'orders '() 'order-count 0))
    (define z50-h1-injected? #f)
    (define z50-q-en 55.0)
    (define saw-nonq-inj? #f)
    (define saw-queued-inj? #f)
    (define total-inj-emitted 0)
    (define creep-during-uninj 0)
    (define z50-pairs '())
    ;; Seed initial camera at Main (32.0, 32.0) before Natural Hatchery becomes overdue uninjected
    (define z50-init-res
      (step-live-bot-runtime!
       rt-z50
       (hash 'frame 5976 'race 'Zerg 'enemy-race 'Terran
             'map-grids z50-grids 'map-width 200.0 'map-height 200.0
             'minerals 100 'gas 50 'supply-used 44 'supply-cap 76
             'base-x 32.0 'base-y 32.0 'natural-x 62.5 'natural-y 38.5 'enemy-x 160.0 'enemy-y 160.0
             'mineral-patches z50-mps
             'ally-buildings (list (hash 'id 72301 'type 'hatchery 'x 32.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0 'buffs '(inject-larva))
                                   (hash 'id 72302 'type 'hatchery 'x 62.5 'y 38.5 'hp 1500 'max-hp 1500 'build-progress 1.0 'buffs '(inject-larva))
                                   (hash 'id 72303 'type 'spawning-pool 'x 36.0 'y 36.0 'hp 1000 'max-hp 1000 'build-progress 1.0))
             'ally-units (list (hash 'id 72401 'type 'queen 'x 63.5 'y 38.5 'hp 175 'max-hp 175 'energy 10.0)))))
    (define z50-init-fb (fairplay-step-result-feedback (hash-ref z50-init-res 'fairplay-step-result)))
    (define z50-cam0 (cons (attention-feedback-cam-x z50-init-fb) (attention-feedback-cam-y z50-init-fb)))
    (for ([f '(6000 6004 6008 6012 6016 6020 6024 6028)])
      (define obs-z
        (hash 'frame f 'race 'Zerg 'enemy-race 'Terran
              'map-grids z50-grids 'map-width 200.0 'map-height 200.0
              'minerals 100 'gas 50 'supply-used 44 'supply-cap 76
              'base-x 32.0 'base-y 32.0 'natural-x 62.5 'natural-y 38.5 'enemy-x 160.0 'enemy-y 160.0
              'mineral-patches z50-mps
              'ally-buildings (list (hash 'id 72301 'type 'hatchery 'x 32.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0 'buffs '(inject-larva))
                                    (hash 'id 72302 'type 'hatchery 'x 62.5 'y 38.5 'hp 1500 'max-hp 1500 'build-progress 1.0
                                          'buffs (if z50-h1-injected? '(inject-larva) '()))
                                    (hash 'id 72303 'type 'spawning-pool 'x 36.0 'y 36.0 'hp 1000 'max-hp 1000 'build-progress 1.0)
                                    z50-tumor)
              'ally-creep-tumors (list z50-tumor)
              'ally-units (list (hash 'id 72401 'type 'queen 'x 63.5 'y 38.5 'hp 175 'max-hp 175 'energy z50-q-en))))
      (define r (step-live-bot-runtime! rt-z50 obs-z))
      (define fp-r (hash-ref r 'fairplay-step-result))
      (set! z50-pairs (cons (cons f fp-r) z50-pairs))
      (define was-uninj? (not z50-h1-injected?))
      (for ([c (in-list (fairplay-step-result-wire-unit-commands fp-r))])
        (when (and was-uninj? (= (fairplay-unit-cmd-ability-id c) 1733))
          (set! creep-during-uninj (add1 creep-during-uninj)))
        (when (and (= (fairplay-unit-cmd-ability-id c) 251)
                   (= (fairplay-unit-cmd-target-unit-tag c) 72302))
          (set! total-inj-emitted (add1 total-inj-emitted))
          (if (fairplay-unit-cmd-queue? c)
              (set! saw-queued-inj? #t)
              (set! saw-nonq-inj? #t))
          (set! z50-h1-injected? #t)
          (set! z50-q-en (max 0.0 (- z50-q-en 25.0))))))
    (check-equal? creep-during-uninj 0
                  "W50-P0-3: Off-screen Creep Tumor glance (1733) must be suppressed while overdue Hatchery has ready >=25e Queen")
    (check-true saw-nonq-inj?
                "W50-P0-3: Overdue uninjected Hatchery (salience 1.05 > 0.90/0.99 creep) must pan camera and emit initial Inject (251)")
    (check-true saw-queued-inj?
                "W50-P0-3: >=50e Queen must emit stacked follow-up Inject (251, queue?=#t) on the same base cycle")
    (check-equal? total-inj-emitted 2
                  (format "W50-P0-3: Stacked injects must cap strictly at <=2 (got ~a)" total-inj-emitted))
    (define z50-aud
      (audit-event-trace-fairplay
       (controller-step-results->trace-events (reverse z50-pairs) #:initial-cam-xy z50-cam0)
       6032 #:initial-cam-xy z50-cam0 #:strict-bot? #t))
    (check-equal? (hash-ref (hash-ref z50-aud 'metrics) 'offscreen_viewport_violations) 0
                  "W50-P0-3 must produce 0 FP-8 off-screen viewport violations"))

  (test-case "W50-P1-4: Terran past 3:30 with 0 Reapers/Hellions and >=6 Marines dispatches 1 spare Marine on shift-queued CG 9 expansion-ring recon (0 FP-8 / 0 dup)"
    (define exp-pads-t50
      (list '(32.0 . 32.0) '(58.0 . 32.0)
            '(140.0 . 145.0) '(120.0 . 160.0) '(160.0 . 118.0) '(160.0 . 160.0)))
    (define mps-t50
      (for/list ([i (in-range 8)])
        (hash 'id (+ 73500 i) 'type 'mineral-field 'x (+ 26.0 (* 0.8 i)) 'y 32.0 'minerals 1500)))
    (define t50-bldgs
      (list (hash 'id 73101 'type 'orbital-command 'x 32.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0 'energy 40.0)
            (hash 'id 73102 'type 'orbital-command 'x 58.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0 'energy 40.0)
            (hash 'id 73103 'type 'barracks 'x 36.0 'y 36.0 'hp 1000 'max-hp 1000 'build-progress 1.0)))
    (define t50-scvs
      (for/list ([i (in-range 16)])
        (hash 'id (+ 73200 i) 'type 'scv 'x 30.0 'y 32.0 'hp 45 'max-hp 45)))
    (define t50-marines-8
      (for/list ([i (in-range 8)])
        (hash 'id (+ 73300 i) 'type 'marine 'x (+ 35.0 (* 0.5 i)) 'y 35.0 'hp 45 'max-hp 45)))
    (define t50-marine-tags (map (lambda (u) (hash-ref u 'id)) t50-marines-8))

    ;; 3a. >=6 Marines (8 Marines, 0 Reapers/Hellions) past 3:30 (f=5400): dispatches exactly 1 spare Marine on shift-queued CG 9 route
    (define rt-t50 (make-live-bot-runtime #:race 'Terran))
    (define t50-pairs '())
    (define nonq-m '())
    (define queued-m '())
    (define disp-m-tags (mutable-seteqv))
    (for ([f (in-range 5400 5464 4)])
      (define r
        (step-live-bot-runtime!
         rt-t50
         (hash 'frame f 'race 'Terran 'enemy-race 'Protoss
               'minerals 200 'gas 100 'supply-used 42 'supply-cap 60
               'base-x 32.0 'base-y 32.0 'natural-x 58.0 'natural-y 32.0 'enemy-x 160.0 'enemy-y 160.0
               'expansion-pads exp-pads-t50
               'ally-buildings t50-bldgs
               'ally-units (append t50-scvs t50-marines-8)
               'mineral-patches mps-t50)))
      (define fp-r (hash-ref r 'fairplay-step-result))
      (set! t50-pairs (cons (cons f fp-r) t50-pairs))
      (define step-nonq (mutable-seteqv))
      (for ([cmd (in-list (fairplay-step-result-wire-unit-commands fp-r))])
        (define ab (fairplay-unit-cmd-ability-id cmd))
        (define ts (fairplay-unit-cmd-unit-tags cmd))
        (define q? (fairplay-unit-cmd-queue? cmd))
        (unless (or q? (memv ab '(195 196 197 198 211 3673 3674 3690)))
          (for ([t (in-list ts)])
            (check-false (set-member? step-nonq t)
                         (format "W50-P1-4 (f=~a): zero duplicate non-queued tag ~a collisions" f t))
            (set-add! step-nonq t)))
        (when (and (= ab 16) (= (length ts) 1) (memv (car ts) t50-marine-tags)
                   (> (fairplay-unit-cmd-target-x cmd) 80.0))
          (set-add! disp-m-tags (car ts))
          (if q? (set! queued-m (cons cmd queued-m)) (set! nonq-m (cons cmd nonq-m))))))
    (check-true (pair? nonq-m)
                "W50-P1-4: Terran with >=6 Marines & 0 Reapers/Hellions must emit initial WP1 MOVE (16, queue?=#f)")
    (check-true (pair? queued-m)
                "W50-P1-4: Terran spare Marine must emit shift-queued WP2..3 MOVE (16, queue?=#t) along expansion ring")
    (check-equal? (set-count disp-m-tags) 1
                  (format "W50-P1-4: Must dispatch exactly 1 spare Marine while keeping main army intact (got ~a)" (set-count disp-m-tags)))
    (define t50-aud
      (audit-event-trace-fairplay
       (controller-step-results->trace-events (reverse t50-pairs) #:initial-cam-xy '(32.0 . 32.0))
       5464 #:initial-cam-xy '(32.0 . 32.0) #:strict-bot? #t))
    (check-equal? (hash-ref (hash-ref t50-aud 'metrics) 'offscreen_viewport_violations) 0
                  "W50-P1-4: 0 FP-8 off-screen viewport violations")
    (check-equal? (hash-ref (hash-ref t50-aud 'metrics) 'drill_stack_violations) 0
                  "W50-P1-4: 0 drill stack violations")

    ;; 3b. Negative guard: <6 Marines (only 4 Marines, 0 Reapers/Hellions) must NOT peel a Marine off small army
    (define rt-t50-small (make-live-bot-runtime #:race 'Terran))
    (define saw-small-m-scout? #f)
    (for ([f (in-range 5400 5440 4)])
      (define r
        (step-live-bot-runtime!
         rt-t50-small
         (hash 'frame f 'race 'Terran 'enemy-race 'Protoss
               'minerals 200 'gas 100 'supply-used 36 'supply-cap 60
               'base-x 32.0 'base-y 32.0 'natural-x 58.0 'natural-y 32.0 'enemy-x 160.0 'enemy-y 160.0
               'expansion-pads exp-pads-t50
               'ally-buildings t50-bldgs
               'ally-units (append t50-scvs (take t50-marines-8 4))
               'mineral-patches mps-t50)))
      (for ([cmd (in-list (fairplay-step-result-wire-unit-commands (hash-ref r 'fairplay-step-result)))])
        (when (and (= (fairplay-unit-cmd-ability-id cmd) 16)
                   (fairplay-unit-cmd-queue? cmd)
                   (> (fairplay-unit-cmd-target-x cmd) 80.0))
          (set! saw-small-m-scout? #t))))
    (check-false saw-small-m-scout?
                 "W50-P1-4: <6 Marines must NOT strip a Marine off small main army for ring recon"))

  ;; ===========================================================================
  ;; Wave 51 Phase 2 Lane 1: W51-P1-4 (vc Protoss/Zerg 3:45..4:15 Cheese Bailout)
  ;;                         & W51-P1-3 (Runtime Zero-Gas-Harvest Freeze Guard)
  ;; ===========================================================================
  (test-case "W51-P1-4: vc Protoss/Zerg cheese-commit preserves W48-OPEN-1 grace (2:02..3:15) & graduates to :follow-up by 3:45..4:15"
    (define mps-w51
      (for/list ([i (in-range 8)])
        (hash 'id (+ 99600 i) 'type 'mineral-field 'x (+ 26.0 (* 0.8 i)) 'y 32.0 'minerals 1500)))
    ;; (a) Protoss pvp-proxy-robo-immortal (#5186459 / #5186456 repro):
    ;;     stays alive through 2:02..3:15 pre-signature window, then graduates cleanly to 'follow-up
    ;;     at 3:45 (f=5040) once Immortal spawned & opponent stabilized without a >=1.6x wipe.
    (define rt-pc (make-live-bot-runtime #:race 'Protoss #:cheese-mode? #t #:cheese-profile 'pvp-proxy-robo-immortal))
    (define p-base-bldgs
      (list (hash 'id 99610 'type 'nexus 'x 34.0 'y 32.0 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0)
            (hash 'id 99611 'type 'pylon 'x 39.0 'y 38.0 'hp 200 'max-hp 200 'shield 200 'max-shield 200 'build-progress 1.0)
            (hash 'id 99612 'type 'gateway 'x 42.0 'y 38.0 'hp 500 'max-hp 500 'shield 500 'max-shield 500 'build-progress 1.0)
            (hash 'id 99613 'type 'gateway 'x 45.0 'y 38.0 'hp 500 'max-hp 500 'shield 500 'max-shield 500 'build-progress 1.0)
            (hash 'id 99614 'type 'cybernetics-core 'x 37.0 'y 42.0 'hp 550 'max-hp 550 'shield 550 'max-shield 550 'build-progress 1.0)
            (hash 'id 99615 'type 'assimilator 'x 30.0 'y 36.0 'hp 450 'max-hp 450 'shield 450 'max-shield 450
                  'build-progress 1.0 'vespene-contents 1800 'assigned-harvesters 3 'ideal-harvesters 3)
            (hash 'id 99616 'type 'assimilator 'x 38.0 'y 27.0 'hp 450 'max-hp 450 'shield 450 'max-shield 450
                  'build-progress 1.0 'vespene-contents 1800 'assigned-harvesters 3 'ideal-harvesters 3)
            (hash 'id 99617 'type 'pylon 'x 96.0 'y 96.0 'hp 200 'max-hp 200 'shield 200 'max-shield 200 'build-progress 1.0)
            (hash 'id 99618 'type 'robotics-facility 'x 99.0 'y 96.0 'hp 450 'max-hp 450 'shield 450 'max-shield 450 'build-progress 1.0)))
    (define p-probes-22
      (for/list ([i (in-range 22)])
        (hash 'id (+ 99620 i) 'type 'probe 'x (+ 31.0 (* 0.25 i)) 'y 32.0
              'hp 20 'max-hp 20 'shield 20 'max-shield 20 'order-ability-id 298 'order-target-id 99600)))
    (define e-pvp-stab-bldgs
      (list (hash 'id 99680 'type 'nexus 'x 160.0 'y 160.0 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0)
            (hash 'id 99681 'type 'nexus 'x 138.0 'y 152.0 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0)
            (hash 'id 99682 'type 'gateway 'x 144.0 'y 148.0 'hp 500 'max-hp 500 'shield 500 'max-shield 500 'build-progress 1.0)
            (hash 'id 99683 'type 'shield-battery 'x 141.0 'y 149.0 'hp 200 'max-hp 200 'shield 200 'max-shield 200 'build-progress 1.0)))
    (define e-pvp-stab-units
      (list (hash 'id 99690 'type 'stalker 'x 142.0 'y 148.0 'hp 80 'max-hp 80 'shield 80 'max-shield 80)
            (hash 'id 99691 'type 'stalker 'x 143.0 'y 148.0 'hp 80 'max-hp 80 'shield 80 'max-shield 80)
            (hash 'id 99692 'type 'stalker 'x 144.0 'y 147.0 'hp 80 'max-hp 80 'shield 80 'max-shield 80)
            (hash 'id 99693 'type 'immortal 'x 145.0 'y 148.0 'hp 200 'max-hp 200 'shield 100 'max-shield 100)))
    ;; Pre-signature grace at 2:02 (f=2736) & 3:15 (f=4368): must stay active in cheese opening!
    (for ([f '(2736 4368)])
      (void (step-live-bot-runtime!
             rt-pc
             (hash 'frame f 'race 'Protoss 'enemy-race 'Protoss
                   'minerals 250 'gas 120 'supply-used 28 'supply-cap 39
                   'base-x 34.0 'base-y 32.0 'natural-x 60.0 'natural-y 32.0
                   'enemy-x 160.0 'enemy-y 160.0 'enemy-natural-x 138.0 'enemy-natural-y 152.0
                   'ally-buildings p-base-bldgs
                   'ally-units (append p-probes-22
                                       (list (hash 'id 99650 'type 'stalker 'x 98.0 'y 98.0 'hp 80 'max-hp 80 'shield 80 'max-shield 80)
                                             (hash 'id 99651 'type 'stalker 'x 99.0 'y 98.0 'hp 80 'max-hp 80 'shield 80 'max-shield 80)))
                   'enemy-buildings e-pvp-stab-bldgs
                   'enemy-units e-pvp-stab-units
                   'mineral-patches mps-w51))))
    (check-true (cheese-mode-active? rt-pc)
                "W51-P1-4: pvp-proxy-robo-immortal must preserve W48-OPEN-1 pre-signature grace through 3:15")
    (check-equal? (rt-cheese-phase rt-pc) 'build
                  "W51-P1-4: pvp-proxy-robo-immortal must remain in 'build at 3:15 before Immortal spawns")
    ;; W66-P0-2: At 3:45 (f=5040 = 225s = spec-hit-min-sec < 265s), pvp-proxy-robo-immortal holds
    ;; its +40s post-hit window, then graduates cleanly to 'follow-up at 4:25 (f=5936 = 265s)!
    (void (step-live-bot-runtime!
           rt-pc
           (hash 'frame 5040 'race 'Protoss 'enemy-race 'Protoss
                 'minerals 420 'gas 140 'supply-used 36 'supply-cap 47
                 'base-x 34.0 'base-y 32.0 'natural-x 60.0 'natural-y 32.0
                 'enemy-x 160.0 'enemy-y 160.0 'enemy-natural-x 138.0 'enemy-natural-y 152.0
                 'own-total-resources-lost 300 'enemy-total-resources-lost 250
                 'ally-buildings p-base-bldgs
                 'ally-units (append p-probes-22
                                     (list (hash 'id 99650 'type 'stalker 'x 132.0 'y 144.0 'hp 80 'max-hp 80 'shield 80 'max-shield 80)
                                           (hash 'id 99651 'type 'stalker 'x 133.0 'y 144.0 'hp 80 'max-hp 80 'shield 80 'max-shield 80)
                                           (hash 'id 99652 'type 'immortal 'x 134.0 'y 145.0 'hp 200 'max-hp 200 'shield 100 'max-shield 100)))
                 'enemy-buildings e-pvp-stab-bldgs
                 'enemy-units e-pvp-stab-units
                 'mineral-patches mps-w51)))
    (check-true (not (not (memq (rt-cheese-phase rt-pc) '(build commit))))
                "W66-P0-2: pvp-proxy-robo-immortal (min-sec=225s) must NOT bail out before 225+40=265s")
    (void (step-live-bot-runtime!
           rt-pc
           (hash 'frame 5936 'race 'Protoss 'enemy-race 'Protoss
                 'minerals 420 'gas 140 'supply-used 36 'supply-cap 47
                 'base-x 34.0 'base-y 32.0 'natural-x 60.0 'natural-y 32.0
                 'enemy-x 160.0 'enemy-y 160.0 'enemy-natural-x 138.0 'enemy-natural-y 152.0
                 'own-total-resources-lost 300 'enemy-total-resources-lost 250
                 'ally-buildings p-base-bldgs
                 'ally-units (append p-probes-22
                                     (list (hash 'id 99650 'type 'stalker 'x 132.0 'y 144.0 'hp 80 'max-hp 80 'shield 80 'max-shield 80)
                                           (hash 'id 99651 'type 'stalker 'x 133.0 'y 144.0 'hp 80 'max-hp 80 'shield 80 'max-shield 80)
                                           (hash 'id 99652 'type 'immortal 'x 134.0 'y 145.0 'hp 200 'max-hp 200 'shield 100 'max-shield 100)))
                 'enemy-buildings e-pvp-stab-bldgs
                 'enemy-units e-pvp-stab-units
                 'mineral-patches mps-w51)))
    (check-equal? (rt-cheese-phase rt-pc) 'follow-up
                  "W51-P1-4/W66-P0-2: Stabilized PvP defense past spec-hit-min-sec+40s (4:25) must graduate to 'follow-up")
    (check-false (eq? (live-bot-runtime-posture rt-pc) 'cheese-commit)
                 "W51-P1-4/W66-P0-2: Graduated PvP cheese past spec-hit-min-sec+40s must exit 'cheese-commit immediately")

    ;; (b) Zerg zvt-26d-roach-ravager-bust (#5186442 / #5185904 repro):
    ;;     stays alive through 3:15 (f=4368), then graduates cleanly to 'follow-up at 4:15 (f=5712)
    ;;     against a healthy 2-base Terran instead of staying locked until 5:18!
    (define rt-zc (make-live-bot-runtime #:race 'Zerg #:cheese-mode? #t #:cheese-profile 'zvt-26d-roach-ravager-bust))
    (define z-bldgs-w51
      (list (hash 'id 99701 'type 'hatchery 'x 34.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0)
            (hash 'id 99702 'type 'hatchery 'x 60.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0)
            (hash 'id 99703 'type 'spawning-pool 'x 37.0 'y 36.0 'hp 1000 'max-hp 1000 'build-progress 1.0)
            (hash 'id 99704 'type 'roach-warren 'x 39.0 'y 36.0 'hp 850 'max-hp 850 'build-progress 1.0)
            (hash 'id 99705 'type 'extractor 'x 30.0 'y 36.0 'hp 500 'max-hp 500 'build-progress 1.0
                  'vespene-contents 1800 'assigned-harvesters 3 'ideal-harvesters 3)))
    (define z-drones-26
      (for/list ([i (in-range 26)])
        (hash 'id (+ 99710 i) 'type 'drone 'x (+ 31.0 (* 0.25 i)) 'y 32.0 'hp 40 'max-hp 40)))
    (define e-zvt-2b-bldgs
      (list (hash 'id 99780 'type 'orbital-command 'x 160.0 'y 160.0 'hp 1500 'max-hp 1500 'build-progress 1.0)
            (hash 'id 99781 'type 'command-center 'x 138.0 'y 152.0 'hp 1500 'max-hp 1500 'build-progress 1.0)
            (hash 'id 99782 'type 'bunker 'x 135.0 'y 148.0 'hp 400 'max-hp 400 'build-progress 1.0)))
    (define e-zvt-units
      (list (hash 'id 99790 'type 'marine 'x 136.0 'y 149.0 'hp 45 'max-hp 45)
            (hash 'id 99791 'type 'marine 'x 137.0 'y 149.0 'hp 45 'max-hp 45)
            (hash 'id 99792 'type 'marauder 'x 136.0 'y 148.0 'hp 125 'max-hp 125)))
    (void (step-live-bot-runtime!
           rt-zc
           (hash 'frame 4368 'race 'Zerg 'enemy-race 'Terran
                 'minerals 200 'gas 100 'supply-used 42 'supply-cap 52
                 'base-x 34.0 'base-y 32.0 'natural-x 60.0 'natural-y 32.0
                 'enemy-x 160.0 'enemy-y 160.0 'enemy-natural-x 138.0 'enemy-natural-y 152.0
                 'ally-buildings z-bldgs-w51
                 'ally-units (append z-drones-26
                                     (for/list ([i (in-range 6)])
                                       (hash 'id (+ 99750 i) 'type 'roach 'x 62.0 'y 36.0 'hp 145 'max-hp 145)))
                 'enemy-buildings e-zvt-2b-bldgs
                 'enemy-units e-zvt-units
                 'mineral-patches mps-w51)))
    (check-equal? (rt-cheese-phase rt-zc) 'build
                  "W51-P1-4: zvt-26d-roach-ravager-bust must stay active at 3:15 before signature Ravagers")
    ;; W66-P0-2: At 4:15 (f=5712 = 255s < spec-hit-min-sec+40s), zvt-26d MUST survive to hit its
    ;; Ravager timing instead of aborting before commit, then graduate cleanly past spec-hit-min-sec+40s (f=7280 = 325s)!
    (void (step-live-bot-runtime!
           rt-zc
           (hash 'frame 5712 'race 'Zerg 'enemy-race 'Terran
                 'minerals 350 'gas 120 'supply-used 50 'supply-cap 60
                 'base-x 34.0 'base-y 32.0 'natural-x 60.0 'natural-y 32.0
                 'enemy-x 160.0 'enemy-y 160.0 'enemy-natural-x 138.0 'enemy-natural-y 152.0
                 'enemy-estimated-workers 30
                 'ally-buildings z-bldgs-w51
                 'ally-units (append z-drones-26
                                     (for/list ([i (in-range 8)])
                                       (hash 'id (+ 99750 i) 'type 'roach 'x 80.0 'y 80.0 'hp 145 'max-hp 145)))
                 'enemy-buildings e-zvt-2b-bldgs
                 'enemy-units e-zvt-units
                 'mineral-patches mps-w51)))
    (check-equal? (rt-cheese-phase rt-zc) 'build
                  "W66-P0-2: zvt-26d-roach-ravager-bust must survive past 4:15 (f=5712) before spec-hit-min-sec+40s")
    (void (step-live-bot-runtime!
           rt-zc
           (hash 'frame 7280 'race 'Zerg 'enemy-race 'Terran
                 'minerals 350 'gas 120 'supply-used 50 'supply-cap 60
                 'base-x 34.0 'base-y 32.0 'natural-x 60.0 'natural-y 32.0
                 'enemy-x 160.0 'enemy-y 160.0 'enemy-natural-x 138.0 'enemy-natural-y 152.0
                 'enemy-estimated-workers 30
                 'ally-buildings z-bldgs-w51
                 'ally-units (append z-drones-26
                                     (for/list ([i (in-range 8)])
                                       (hash 'id (+ 99750 i) 'type 'roach 'x 80.0 'y 80.0 'hp 145 'max-hp 145)))
                 'enemy-buildings e-zvt-2b-bldgs
                 'enemy-units e-zvt-units
                 'mineral-patches mps-w51)))
    (check-equal? (rt-cheese-phase rt-zc) 'follow-up
                  "W51-P1-4/W66-P0-2: zvt-26d-roach-ravager-bust must graduate to 'follow-up past spec-hit-min-sec+40s (f=7280)")
    (check-false (eq? (live-bot-runtime-posture rt-zc) 'cheese-commit)
                 "W51-P1-4/W66-P0-2: Graduated Zerg cheese past spec-hit-min-sec+40s must exit 'cheese-commit immediately")

    ;; (c) Dying 1-base opponent exception at 4:15 (<=1 base, <12 workers, overwhelming army): stays in 'commit!
    (define rt-pc-kill (make-live-bot-runtime #:race 'Protoss #:cheese-mode? #t #:cheese-profile 'pvp-proxy-robo-immortal))
    (void (step-live-bot-runtime!
           rt-pc-kill
           (hash 'frame 5712 'race 'Protoss 'enemy-race 'Protoss
                 'minerals 200 'gas 100 'supply-used 42 'supply-cap 47
                 'base-x 34.0 'base-y 32.0 'natural-x 60.0 'natural-y 32.0
                 'enemy-x 160.0 'enemy-y 160.0
                 'enemy-confirmed-bases 1 'enemy-estimated-workers 7
                 'enemy-workers-killed 10 'enemy-total-resources-lost 900 'own-total-resources-lost 100
                 'ally-buildings p-base-bldgs
                 'ally-units (append p-probes-22
                                     (list (hash 'id 99850 'type 'immortal 'x 152.0 'y 152.0 'hp 200 'max-hp 200 'shield 100 'max-shield 100)
                                           (hash 'id 99851 'type 'immortal 'x 153.0 'y 152.0 'hp 200 'max-hp 200 'shield 100 'max-shield 100)
                                           (hash 'id 99852 'type 'stalker 'x 151.0 'y 152.0 'hp 80 'max-hp 80 'shield 80 'max-shield 80)
                                           (hash 'id 99853 'type 'stalker 'x 151.0 'y 153.0 'hp 80 'max-hp 80 'shield 80 'max-shield 80)
                                           (hash 'id 99854 'type 'stalker 'x 152.0 'y 153.0 'hp 80 'max-hp 80 'shield 80 'max-shield 80)
                                           (hash 'id 99855 'type 'stalker 'x 153.0 'y 153.0 'hp 80 'max-hp 80 'shield 80 'max-shield 80)))
                 'enemy-buildings (list (hash 'id 99880 'type 'nexus 'x 160.0 'y 160.0 'hp 400 'max-hp 1000 'shield 0 'max-shield 1000 'build-progress 1.0))
                 'enemy-units (list (hash 'id 99890 'type 'zealot 'x 158.0 'y 158.0 'hp 100 'max-hp 100 'shield 50 'max-shield 50))
                 'mineral-patches mps-w51)))
    (check-equal? (rt-cheese-phase rt-pc-kill) 'commit
                  "W51-P1-4: Dying 1-base enemy (<12 workers) at 4:15 must stay in 'commit to finish the kill"))

  (test-case "W51-P1-3: Completed non-depleted Assimilator with 0 harvesters (gas < 300, workers >= 20) is immediately re-staffed by wsat with 0 FP violations"
    (define rt-gas51 (make-live-bot-runtime #:race 'Protoss))
    (define mps-g51
      (for/list ([i (in-range 8)])
        (hash 'id (+ 99900 i) 'type 'mineral-field 'x (+ 26.0 (* 0.8 i)) 'y 32.0 'mineral-contents 1500)))
    (define bldgs-g51
      (list (hash 'id 99910 'type 'nexus 'x 34.0 'y 32.0 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000
                  'build-progress 1.0 'assigned-harvesters 20 'ideal-harvesters 16)
            (hash 'id 99911 'type 'assimilator 'x 30.0 'y 37.0 'hp 450 'max-hp 450 'shield 450 'max-shield 450
                  'build-progress 1.0 'vespene-contents 1800 'assigned-harvesters 0 'ideal-harvesters 3)
            (hash 'id 99912 'type 'assimilator 'x 38.0 'y 27.0 'hp 450 'max-hp 450 'shield 450 'max-shield 450
                  'build-progress 1.0 'vespene-contents 0 'assigned-harvesters 0 'ideal-harvesters 0)
            (hash 'id 99913 'type 'pylon 'x 39.0 'y 38.0 'hp 200 'max-hp 200 'shield 200 'max-shield 200 'build-progress 1.0)
            (hash 'id 99914 'type 'gateway 'x 42.0 'y 38.0 'hp 500 'max-hp 500 'shield 500 'max-shield 500 'build-progress 1.0)
            (hash 'id 99915 'type 'cybernetics-core 'x 37.0 'y 42.0 'hp 550 'max-hp 550 'shield 550 'max-shield 550 'build-progress 1.0)))
    (define probes-22-g51
      (for/list ([i (in-range 22)])
        (hash 'id (+ 99920 i) 'type 'probe 'x (+ 28.0 (* 0.25 i)) 'y 32.5
              'hp 20 'max-hp 20 'shield 20 'max-shield 20
              'order-ability-id 298 'order-target-id (+ 99900 (modulo i 8)))))
    (define g51-pairs '())
    (define staffed-live-count 0)
    (define targeted-depleted? #f)
    (for ([f (in-range 18000 18040 4)])
      (define r
        (step-live-bot-runtime!
         rt-gas51
         (hash 'frame f 'race 'Protoss 'enemy-race 'Zerg
               'minerals 60 'gas 120 'supply-used 42 'supply-cap 60
               'base-x 34.0 'base-y 32.0 'natural-x 60.0 'natural-y 32.0 'enemy-x 160.0 'enemy-y 160.0
               'ally-buildings bldgs-g51
               'ally-units probes-22-g51
               ;; Minor transient non-lethal poke near base must NOT freeze live Assimilator staffing!
               'enemy-units (list (hash 'id 99990 'type 'zergling 'x 44.0 'y 42.0 'hp 35 'max-hp 35))
               'mineral-patches mps-g51)))
      (define fp-r (hash-ref r 'fairplay-step-result))
      (set! g51-pairs (cons (cons f fp-r) g51-pairs))
      (define step-nonq (mutable-seteqv))
      (for ([cmd (in-list (fairplay-step-result-wire-unit-commands fp-r))])
        (define ab (fairplay-unit-cmd-ability-id cmd))
        (define ts (fairplay-unit-cmd-unit-tags cmd))
        (define ttag (fairplay-unit-cmd-target-unit-tag cmd))
        (unless (or (fairplay-unit-cmd-queue? cmd) (memv ab '(195 196 197 198 211 3673 3674 3690)))
          (for ([t (in-list ts)])
            (check-false (set-member? step-nonq t)
                         (format "W51-P1-3 (f=~a): zero duplicate non-queued tag ~a collisions" f t))
            (set-add! step-nonq t)))
        (when (and (= ab 3666) (= ttag 99911))
          (set! staffed-live-count (max staffed-live-count (length ts))))
        (when (and (= ab 3666) (= ttag 99912))
          (set! targeted-depleted? #t))))
    (check-true (>= staffed-live-count 3)
                (format "W51-P1-3: Completed non-depleted Assimilator 99911 must be immediately re-staffed with 3 Probes (got ~a)" staffed-live-count))
    (check-false targeted-depleted?
                 "W51-P1-3: Depleted Assimilator 99912 (vespene=0) must NEVER receive HARVEST_GATHER")
    (define g51-aud
      (audit-event-trace-fairplay
       (controller-step-results->trace-events (reverse g51-pairs) #:initial-cam-xy '(34.0 . 32.0))
       18040 #:initial-cam-xy '(34.0 . 32.0) #:strict-bot? #t))
    (check-equal? (hash-ref (hash-ref g51-aud 'metrics) 'offscreen_viewport_violations) 0
                  "W51-P1-3: 0 FP-8 off-screen viewport violations")
    (check-equal? (hash-ref (hash-ref g51-aud 'metrics) 'drill_stack_violations) 0
                  "W51-P1-3: 0 FP-4 drill stack violations")
    (check-equal? (hash-ref (hash-ref g51-aud 'metrics) 'decel_skips) 0
                  "W51-P1-3: 0 mineral decel skips")
    (check-equal? (hash-ref (hash-ref g51-aud 'metrics) 'fixation_lock_violations) 0
                  "W51-P1-3: 0 fixation lock violations")
    (check-true (hash-ref (hash-ref g51-aud 'gates) 'FP8_SELECTION_COHESION #t)
                "W51-P1-3: must pass FP8_SELECTION_COHESION with 0 FP-8 violations"))

  (test-case "W52-P0-2: Unified bot-runtime + pro-spellcaster-micro Queen stacked inject emits 0 duplicate 251 collisions and blocks Creep Tumor energy theft"
    (define rt-w52z (make-live-bot-runtime #:race 'Zerg))
    (define w52z-grids
      (hash 'width 200 'height 200
            'pathing-ref (lambda (_x _y) 1)
            'placement-ref (lambda (_x _y) 1)
            'creep-ref (lambda (_x _y) 1)
            'visibility-ref (lambda (_x _y) 2)))
    (define w52z-mps
      (for/list ([i (in-range 6)])
        (hash 'id (+ 78500 i) 'type 'mineral-field 'x (+ 25.0 (* 0.8 i)) 'y 32.0 'minerals 1500 'mineral-contents 1500)))
    (define w52z-pairs '())
    (define nonq-inj-cnt 0)
    (define queued-inj-cnt 0)
    (define q-tumor-cnt 0)
    (define dup-q-tag-cnt 0)
    (define h1-injected? #f)
    (define q1-en 80.0)
    ;; Seed camera right on Main Hatchery (32.0, 32.0) so BOTH macro and pro-spellcaster-micro see Queen 78401 on-screen!
    (define init-r
      (step-live-bot-runtime!
       rt-w52z
       (hash 'frame 5976 'race 'Zerg 'enemy-race 'Terran
             'map-grids w52z-grids 'map-width 200.0 'map-height 200.0
             'minerals 100 'gas 50 'supply-used 36 'supply-cap 60
             'base-x 32.0 'base-y 32.0 'natural-x 62.5 'natural-y 38.5 'enemy-x 160.0 'enemy-y 160.0
             'mineral-patches w52z-mps
             'ally-buildings (list (hash 'id 78301 'type 'hatchery 'x 32.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0 'buffs '(inject-larva))
                                   (hash 'id 78303 'type 'spawning-pool 'x 36.0 'y 36.0 'hp 1000 'max-hp 1000 'build-progress 1.0))
             'ally-units (list (hash 'id 78401 'type 'queen 'x 34.0 'y 32.0 'hp 175 'max-hp 175 'energy 10.0)))))
    (define init-fb (fairplay-step-result-feedback (hash-ref init-r 'fairplay-step-result)))
    (define w52z-cam0 (cons (attention-feedback-cam-x init-fb) (attention-feedback-cam-y init-fb)))
    ;; Simulate realistic SC2 walk delay: Hatchery stays uninjected on f=6000..6004 (Queen walking 2t),
    ;; then turns injected at f=6008 while Queen energy drops 80 -> 55 -> 30!
    (for ([f '(6000 6004 6008 6012 6016 6020)])
      (when (>= f 6008) (set! h1-injected? #t))
      (define obs-z
        (hash 'frame f 'race 'Zerg 'enemy-race 'Terran
              'map-grids w52z-grids 'map-width 200.0 'map-height 200.0
              'minerals 100 'gas 50 'supply-used 36 'supply-cap 60
              'base-x 32.0 'base-y 32.0 'natural-x 62.5 'natural-y 38.5 'enemy-x 160.0 'enemy-y 160.0
              'mineral-patches w52z-mps
              'ally-buildings (list (hash 'id 78301 'type 'hatchery 'x 32.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0
                                          'buffs (if h1-injected? '(inject-larva) '()))
                                    (hash 'id 78303 'type 'spawning-pool 'x 36.0 'y 36.0 'hp 1000 'max-hp 1000 'build-progress 1.0))
              'ally-units (list (hash 'id 78401 'type 'queen 'x 34.0 'y 32.0 'hp 175 'max-hp 175 'energy q1-en))))
      (define r (step-live-bot-runtime! rt-w52z obs-z))
      (define fp-r (hash-ref r 'fairplay-step-result))
      (set! w52z-pairs (cons (cons f fp-r) w52z-pairs))
      (define seen-nonq-q (mutable-seteqv))
      (for ([c (in-list (fairplay-step-result-wire-unit-commands fp-r))])
        (define ab (fairplay-unit-cmd-ability-id c))
        (define ts (fairplay-unit-cmd-unit-tags c))
        (unless (fairplay-unit-cmd-queue? c)
          (for ([t (in-list ts)])
            (when (set-member? seen-nonq-q t)
              (set! dup-q-tag-cnt (add1 dup-q-tag-cnt)))
            (set-add! seen-nonq-q t)))
        (when (and (memv ab '(1694 3691)) (memv 78401 ts))
          (set! q-tumor-cnt (add1 q-tumor-cnt)))
        (when (and (= ab 251) (memv 78401 ts) (= (fairplay-unit-cmd-target-unit-tag c) 78301))
          (if (fairplay-unit-cmd-queue? c)
              (set! queued-inj-cnt (add1 queued-inj-cnt))
              (set! nonq-inj-cnt (add1 nonq-inj-cnt)))
          (set! q1-en (max 0.0 (- q1-en 25.0))))))
    (check-equal? dup-q-tag-cnt 0
                  "W52-P0-2: 0 duplicate non-queued unit-tag commands between pro-spellcaster-micro and bot-runtime")
    (check-equal? nonq-inj-cnt 1
                  (format "W52-P0-2: Uninjected Hatchery during Queen walk must emit exactly 1 non-queued 251 (got ~a)" nonq-inj-cnt))
    (check-equal? queued-inj-cnt 1
                  (format "W52-P0-2: >=50e Queen must emit exactly 1 stacked follow-up 251 (queue?=#t, got ~a)" queued-inj-cnt))
    (check-equal? q-tumor-cnt 0
                  "W52-P0-2: Pinned Inject Queen must emit 0 Creep Tumors while Hatchery needs inject/stack or energy <75e")
    (define w52z-aud
      (audit-event-trace-fairplay
       (controller-step-results->trace-events (reverse w52z-pairs) #:initial-cam-xy w52z-cam0)
       6024 #:initial-cam-xy w52z-cam0 #:strict-bot? #t))
    (check-equal? (hash-ref (hash-ref w52z-aud 'metrics) 'offscreen_viewport_violations) 0
                  "W52-P0-2: 0 FP-8 off-screen viewport violations"))

  (test-case "W52-P1-4: Tactical Scans in concave-positioning, mode-and-stealth-safety & bot-runtime enforce MULE-first OC reserve while active cloaked DT/Banshee scans fire immediately"
    ;; (a) concave-positioning `plan-high-ground-vision-actions`:
    ;;     2 OCs <100e at f=8000 (<12:00, 300M) -> 0 non-cloak uphill scans!
    (define hg-ocs-low
      (list (hasheq 'id 79001 'type 'orbital-command 'x 32.0 'y 32.0 'energy 80.0 'build-progress 1.0)
            (hasheq 'id 79002 'type 'orbital-command 'x 60.0 'y 32.0 'energy 65.0 'build-progress 1.0)))
    (check-equal? (plan-high-ground-vision-actions
                   'Terran '() hg-ocs-low '()
                   #:uphill-x 90.0 #:uphill-y 90.0
                   #:uphill-reserve-oc-tag 79001 #:loop 8000 #:avail-min 300)
                  '()
                  "W52-P1-4: Non-cloak uphill scan must NOT drain <100e OCs below MULE-first reserve")
    ;;     Designated reserve OC >=100e fires scan (leaving non-reserve OC for MULEs), and respects 30s (672f) cooldown!
    (define hg-ocs-res
      (list (hasheq 'id 79001 'type 'orbital-command 'x 32.0 'y 32.0 'energy 105.0 'build-progress 1.0)
            (hasheq 'id 79002 'type 'orbital-command 'x 60.0 'y 32.0 'energy 120.0 'build-progress 1.0)))
    (define hg-res-act
      (plan-high-ground-vision-actions
       'Terran '() hg-ocs-res '()
       #:uphill-x 90.0 #:uphill-y 90.0
       #:uphill-reserve-oc-tag 79001 #:loop 8000 #:avail-min 300 #:last-tactical-scan-loop 7000))
    (check-equal? (length hg-res-act) 1
                  "W52-P1-4: Designated reserve OC >=100e may cast uphill scan")
    (check-equal? (second (first hg-res-act)) 79001
                  "W52-P1-4: Non-cloak uphill scan must use ONLY designated reserve OC 79001 (leaving OC 79002 for MULEs)")
    (check-equal? (plan-high-ground-vision-actions
                   'Terran '() hg-ocs-res '()
                   #:uphill-x 90.0 #:uphill-y 90.0
                   #:uphill-reserve-oc-tag 79001 #:loop 8400 #:avail-min 300 #:last-tactical-scan-loop 8000)
                  '()
                  "W52-P1-4: Non-cloak uphill scan must obey >=30s (672f) tactical scan cooldown")
    ;;     Active cloaked DT at uphill -> fires IMMEDIATELY even on 55e OC during cooldown!
    (define hg-dt (hasheq 'id 79099 'type 'dark-templar 'x 90.0 'y 90.0 'cloak 1 'detected? #f))
    (define hg-ocs-55
      (list (hasheq 'id 79001 'type 'orbital-command 'x 32.0 'y 32.0 'energy 55.0 'build-progress 1.0)))
    (define hg-cloak-act
      (plan-high-ground-vision-actions
       'Terran '() hg-ocs-55 (list hg-dt)
       #:uphill-x 90.0 #:uphill-y 90.0
       #:uphill-reserve-oc-tag 79001 #:loop 8400 #:avail-min 300 #:last-tactical-scan-loop 8000))
    (check-equal? (length hg-cloak-act) 1
                  "W52-P1-4: Active cloaked DT must trigger immediate Scanner Sweep at >=50e regardless of MULE reserve/cooldown")

    ;; (b) mode-and-stealth-safety `plan-mode-and-stealth-safety!`:
    (define st-ms52 (make-mode-stealth-state))
    (define ms-oc1 (ms-unit-info 79101 132 30.0 30.0 0.0 0.0 2.75 #f #f #f #f 60.0 1.0 0 #f #f #t #f #t #f))
    (define ms-oc2 (ms-unit-info 79102 132 60.0 30.0 0.0 0.0 2.75 #f #f #f #f 75.0 1.0 0 #f #f #t #f #t #f))
    (define ms-mar (ms-unit-info 79110 48  40.0 30.0 0.0 0.0 0.375 #f #f #f #f 0.0 1.0 0 #f #f #f #f #f #t))
    ;;     Non-combat cloaked unit (e.g. non-combat structure/unit 85 with combat?=#f) respects MULE-first <100e reserve
    (define ms-noncombat-cloak (ms-unit-info 79190 85 45.0 30.0 0.0 0.0 0.5 #f #f #t #f 0.0 1.0 0 #f #f #f #f #f #f))
    (define ms-p-nc
      (plan-mode-and-stealth-safety!
       st-ms52 #:loop 8000
       #:self-units (list ms-oc1 ms-oc2 ms-mar)
       #:enemy-units (list ms-noncombat-cloak)
       #:uphill-reserve-oc-tag 79101 #:avail-min 300))
    (check-equal? (mode-stealth-plan-directives ms-p-nc) '()
                  "W52-P1-4: mode-and-stealth-safety must block non-cloak/non-combat tactical scan on <100e OCs")
    ;;     Active cloaked Dark Templar (76) -> IMMEDIATELY scans at 60e!
    (define ms-dt (ms-unit-info 79191 76 42.0 30.0 0.0 0.0 0.375 #f #f #t #f 0.0 1.0 0 #f #f #f #f #f #t))
    (define ms-p-dt
      (plan-mode-and-stealth-safety!
       st-ms52 #:loop 8004
       #:self-units (list ms-oc1 ms-oc2 ms-mar)
       #:enemy-units (list ms-dt)
       #:uphill-reserve-oc-tag 79101 #:avail-min 300))
    (check-equal? (map ms-directive-ability-id (mode-stealth-plan-directives ms-p-dt)) '(399)
                  "W52-P1-4: Active cloaked DT in mode-and-stealth-safety must fire immediate Scanner Sweep (399) at >=50e")
    (check-equal? (ms-directive-unit-tags (first (mode-stealth-plan-directives ms-p-dt))) '(79101)
                  "W52-P1-4: Emergency DT scan prefers designated reserve OC 79101 when >=50e")

    ;; (c) Closed-loop bot-runtime: 2 OCs (75e, 60e) at f=8000 (<12:00, 300M) with active cloaked DT -> fires 399 immediately!
    (define rt-w52t (make-live-bot-runtime #:race 'Terran))
    (define w52t-mps
      (for/list ([i (in-range 6)])
        (hash 'id (+ 79500 i) 'type 'mineral-field 'x (+ 25.0 (* 0.8 i)) 'y 32.0 'minerals 1500 'mineral-contents 1500)))
    (define saw-dt-scan-rt? #f)
    (for ([f '(7996 8000 8004 8008 8012)])
      (define r
        (step-live-bot-runtime!
         rt-w52t
         (hash 'frame f 'race 'Terran 'enemy-race 'Protoss
               'minerals 300 'gas 100 'supply-used 60 'supply-cap 100
               'base-x 32.0 'base-y 32.0 'natural-x 60.0 'natural-y 32.0 'enemy-x 160.0 'enemy-y 160.0
               'mineral-patches w52t-mps
               'ally-buildings (list (hash 'id 79301 'type 'orbital-command 'x 32.0 'y 32.0 'hp 1500 'max-hp 1500 'energy 55.0 'build-progress 1.0)
                                     (hash 'id 79302 'type 'orbital-command 'x 60.0 'y 32.0 'hp 1500 'max-hp 1500 'energy 55.0 'build-progress 1.0))
               'ally-units (list (hash 'id 79401 'type 'marine 'x 34.0 'y 34.0 'hp 45 'max-hp 45)
                                 (hash 'id 79402 'type 'marine 'x 34.5 'y 34.0 'hp 45 'max-hp 45)
                                 (hash 'id 79403 'type 'marine 'x 35.0 'y 34.0 'hp 45 'max-hp 45)
                                 (hash 'id 79404 'type 'marine 'x 35.5 'y 34.0 'hp 45 'max-hp 45))
               'enemy-units (list (hash 'id 79901 'type 'dark-templar 'x 36.0 'y 34.0 'hp 40 'max-hp 40 'shield 80 'max-shield 80 'cloak 1 'detected? #f)))))
      (define fp-r (hash-ref r 'fairplay-step-result))
      (for ([c (in-list (fairplay-step-result-wire-unit-commands fp-r))])
        (when (= (fairplay-unit-cmd-ability-id c) 399)
          (set! saw-dt-scan-rt? #t))))
    (check-true saw-dt-scan-rt?
                "W52-P1-4: Closed-loop bot-runtime must fire immediate Scanner Sweep (399) on active cloaked DT at 55e even <12:00 / 300M"))

   (test-case "W53-P1-4: Terran placement & 200-supply TvT late-game step latency budget"
     (define w 176)
     (define h 176)
     (define total (* w h))
     (define path-b (make-bytes total 0))
     (define place-b (make-bytes total 0))
     (define height-b (make-bytes total 10))
     (for* ([y (in-range h)]
            [x (in-range w)])
       (define idx (+ (* y w) x))
       (define in-b (and (>= x 8) (< x (- w 8)) (>= y 8) (< y (- h 8))))
       (define am (and (>= x 18) (<= x 44) (>= y 18) (<= y 44)))
       (define ar (and (>= x 44) (<= x 47) (>= y 32) (<= y 35)))
       (define ac (and (not ar)
                       (or (and (>= x 45) (<= x 46) (>= y 18) (<= y 46))
                           (and (>= y 45) (<= y 46) (>= x 18) (<= x 46))
                           (and (>= y 16) (<= y 17) (>= x 16) (<= x 46))
                           (and (>= x 16) (<= x 17) (>= y 16) (<= y 46)))))
       (define p? (and in-b (not ac)))
       (bytes-set! path-b idx (if p? 1 0))
       (bytes-set! place-b idx (if (and p? (not ar)) 1 0))
       (bytes-set! height-b idx (cond [am 12] [ar 11] [else 10])))
     (define (mk-ref b)
       (lambda (ix iy)
         (define x (if (exact-integer? ix) ix (inexact->exact (floor ix))))
         (define y (if (exact-integer? iy) iy (inexact->exact (floor iy))))
         (if (and (>= x 0) (< x w) (>= y 0) (< y h))
             (bytes-ref b (+ (* y w) x))
             0)))
     (define mg (hash 'width w 'height h
                      'pathing-ref (mk-ref path-b)
                      'placement-ref (mk-ref place-b)
                      'height-ref (mk-ref height-b)))
     ;; 1. Cold Terran ramp wall correctness & fast witness-path BFS latency
     (collect-garbage)
     (define t-rw0 (current-inexact-monotonic-milliseconds))
     (define rwall (placement:solve-terran-ramp-wall 32.5 32.5 52.5 36.5 #:map-grids mg))
     (define dt-rw (- (current-inexact-monotonic-milliseconds) t-rw0))
     (check-true (hash? rwall) "W53-P1-4: ramp wall returns hash")
     (check-true (pair? (hash-ref rwall 'barracks #f)) "W53-P1-4: ramp wall places barracks slot")
     (check-true (pair? (hash-ref rwall 'depot-1 #f)) "W53-P1-4: ramp wall places depot-1 slot")
     (check-true (pair? (hash-ref rwall 'depot-2 #f)) "W53-P1-4: ramp wall places depot-2 slot")
     (check-true (< dt-rw 40.0)
                 (format "W53-P1-4: cold solve-terran-ramp-wall must be < 40ms, got ~a ms" dt-rw))

     ;; 2. Realistic 7-base 200-supply Terran TvT state (65 SCVs, 16 Tanks, 60 Bio, 14 Vikings, 6 Medivacs, 45+ bldgs vs 160 enemies & 40 bldgs)
     (define ally-bases
       '((32.5 32.5 12 orbital-command 110)
         (52.5 36.5 10 orbital-command 85)
         (74.5 52.5 10 planetary-fortress 0)
         (36.5 64.5 10 orbital-command 65)
         (96.5 68.5 10 planetary-fortress 0)
         (56.5 82.5 10 orbital-command 55)
         (28.5 92.5 10 command-center 0)))
     (define enemy-bases
       '((144.5 144.5 12 orbital-command)
         (124.5 138.5 10 orbital-command)
         (106.5 120.5 10 planetary-fortress)
         (140.5 110.5 10 orbital-command)
         (86.5 108.5 10 planetary-fortress)
         (120.5 94.5 10 orbital-command)))
     (define pads
       (append (map (lambda (b) (cons (first b) (second b))) ally-bases)
               (map (lambda (b) (cons (first b) (second b))) enemy-bases)))
     (define mins
       (for*/list ([b (in-list (append ally-bases enemy-bases))]
                   [k (in-range 8)])
         (define ang (+ 2.3 (* k 0.25)))
         (hash 'id (+ 90000 (* (exact-round (first b)) 10) k) 'type 'mineral-field
               'x (+ (first b) (* 6.5 (cos ang))) 'y (+ (second b) (* 6.5 (sin ang)))
               'mineral-contents 900)))
     (define geys
       (for*/list ([b (in-list (append ally-bases enemy-bases))]
                   [k (in-list '(-1 1))])
         (define ang (+ 2.3 (* k 1.15)))
         (hash 'id (+ 95000 (* (exact-round (first b)) 10) (+ k 2)) 'type 'vespene-geyser
               'x (+ (first b) (* 7.0 (cos ang))) 'y (+ (second b) (* 7.0 (sin ang)))
               'vespene-contents 1500)))
     (define (mk-u id tp x y [hp 55] [fly? #f])
       (hash 'id id 'type tp 'x x 'y y 'z 10 'hp hp 'max-hp hp 'shield 0 'max-shield 0
             'energy 0 'max-energy 0 'weapon-cooldown 0.0 'is-flying fly? 'flying? fly?
             'burrowed #f 'cloaked #f 'build-progress 1.0 'orders '()))
     (define (mk-b id tp x y [hp 1000] [z 12] [en 0])
       (hash 'id id 'type tp 'x x 'y y 'z z 'hp hp 'max-hp hp 'shield 0 'max-shield 0
             'energy en 'max-energy (if (> en 0) 200 0) 'build-progress 1.0
             'is-flying #f 'flying? #f 'orders '()))
     (define ally-u
       (append
        (for/list ([i (in-range 65)])
          (define b (list-ref ally-bases (modulo i 7)))
          (mk-u (+ 81001 i) 'scv (+ (first b) (* 3.2 (cos (* 0.45 i)))) (+ (second b) (* 3.2 (sin (* 0.45 i)))) 45 #f))
        (for/list ([i (in-range 16)])
          (mk-u (+ 82001 i) (if (< i 10) 'siege-tank-sieged 'siege-tank) (+ 82.0 (* 2.4 (modulo i 4))) (+ 76.0 (* 2.4 (quotient i 4))) 175 #f))
        (for/list ([i (in-range 46)])
          (mk-u (+ 82101 i) 'marine (+ 86.0 (* 0.9 (modulo i 8))) (+ 80.0 (* 0.9 (quotient i 8))) 55 #f))
        (for/list ([i (in-range 14)])
          (mk-u (+ 82201 i) 'marauder (+ 88.0 (* 1.2 (modulo i 5))) (+ 83.0 (* 1.2 (quotient i 5))) 125 #f))
        (for/list ([i (in-range 14)])
          (mk-u (+ 82301 i) 'viking-fighter (+ 84.0 (* 1.3 (modulo i 5))) (+ 86.0 (* 1.3 (quotient i 5))) 135 #t))
        (for/list ([i (in-range 6)])
          (mk-u (+ 82401 i) 'medivac (+ 83.0 (* 1.8 i)) (+ 82.0 (* 1.2 (modulo i 2))) 150 #t))))
     (define ally-b
       (append
        (for/list ([b (in-list ally-bases)] [i (in-naturals)])
          (mk-b (+ 83001 i) (fourth b) (first b) (second b) 1500 (third b) (fifth b)))
        (for/list ([i (in-range 10)])
          (mk-b (+ 83101 i) 'barracks (+ 23.5 (* 7.0 (modulo i 3))) (+ 23.5 (* 5.0 (quotient i 3))) 1000 12 0))
        (for/list ([i (in-range 4)])
          (mk-b (+ 83151 i) 'factory (+ 48.5 (* 7.0 (modulo i 2))) (+ 27.5 (* 5.0 (quotient i 2))) 1250 10 0))
        (for/list ([i (in-range 2)])
          (mk-b (+ 83171 i) 'starport 62.5 (+ 27.5 (* 5.0 i)) 1300 10 0))
        (for/list ([i (in-range 18)])
          (mk-b (+ 83201 i) (if (even? i) 'supply-depot-lowered 'supply-depot)
                (+ 19.0 (* 2.0 (modulo i 6))) (+ 19.0 (* 2.0 (quotient i 6))) 400 12 0))
        (for/list ([i (in-range 8)])
          (define b (list-ref ally-bases (modulo i 7)))
          (mk-b (+ 83301 i) 'missile-turret (- (first b) 5.0) (- (second b) 4.0) 250 (third b) 0))
        (list (mk-b 83401 'sensor-tower 66.0 46.0 200 10 0)
              (mk-b 83402 'sensor-tower 44.0 74.0 200 10 0))))
     (define enemy-u
       (append
        (for/list ([i (in-range 60)])
          (define b (list-ref enemy-bases (modulo i 6)))
          (mk-u (+ 85001 i) 'scv (+ (first b) 3.0) (+ (second b) (* 0.3 (modulo i 10))) 45 #f))
        (for/list ([i (in-range 16)])
          (mk-u (+ 85101 i) 'siege-tank-sieged (+ 96.0 (* 2.3 (modulo i 4))) (+ 90.0 (* 2.3 (quotient i 4))) 175 #f))
        (for/list ([i (in-range 64)])
          (mk-u (+ 85201 i) 'marine (+ 92.0 (* 0.9 (modulo i 8))) (+ 87.0 (* 0.9 (quotient i 8))) 55 #f))
        (for/list ([i (in-range 20)])
          (mk-u (+ 85401 i) 'viking-fighter (+ 95.0 (* 1.3 (modulo i 5))) (+ 92.0 (* 1.3 (quotient i 5))) 135 #t))))
     (define enemy-b
       (append
        (for/list ([b (in-list enemy-bases)] [i (in-naturals)])
          (mk-b (+ 86001 i) (fourth b) (first b) (second b) 1500 (third b) 0))
        (for/list ([i (in-range 34)])
          (mk-b (+ 86101 i) (if (< i 14) 'barracks 'supply-depot)
                (+ 126.5 (* 3.0 (modulo i 7))) (+ 126.5 (* 3.0 (quotient i 7))) 600 10 0))))
     ;; Verify spatial-grid SimCity placement correctness & < 10ms per query
     (collect-garbage)
     (for ([bsym (in-list '(barracks starport supply-depot missile-turret sensor-tower))])
       (define t0 (current-inexact-monotonic-milliseconds))
       (define-values (px py)
         (placement:solve-pro-simcity-layout-placement
          bsym 'Terran 32.5 32.5 52.5 36.5
          #:enemy-x 144.5 #:enemy-y 144.5
          #:ally-bldgs ally-b #:mineral-patches mins #:geysers geys
          #:expansion-pads pads #:map-grids mg #:frame 21000
          #:enemy-race 'Terran #:placement-dir 'auto))
       (define dt (- (current-inexact-monotonic-milliseconds) t0))
       (check-true (and (real? px) (real? py) (placement:placement-in-playable-bounds? px py))
                   (format "W53-P1-4: simcity(~a) must return playable coordinates" bsym))
       (check-true (< dt 10.0)
                   (format "W53-P1-4: simcity(~a) must stay < 10ms, got ~a ms" bsym dt)))
     ;; Verify terran-addon-pad-clear? accuracy (clear vs blocked by building)
     (define addon-obs-clear
       (hash 'map-grids mg 'ally-buildings (list (mk-b 89001 'barracks 30.5 30.5 1000 12 0))
             'enemy-buildings '() 'enemy-units '() 'mineral-patches '() 'geysers '()))
     (define addon-obs-blocked
       (hash 'map-grids mg
             'ally-buildings (list (mk-b 89001 'barracks 30.5 30.5 1000 12 0)
                                   (mk-b 89002 'supply-depot 33.0 30.0 400 12 0))
             'enemy-buildings '() 'enemy-units '() 'mineral-patches '() 'geysers '()))
     (check-true (placement:terran-addon-pad-clear? 30.5 30.5 addon-obs-clear)
                 "W53-P1-4: terran-addon-pad-clear? detects clear east addon pad")
     (check-false (placement:terran-addon-pad-clear? 30.5 30.5 addon-obs-blocked)
                  "W53-P1-4: terran-addon-pad-clear? detects blocked east addon pad")

     ;; 3. Full 200-supply TvT step-live-bot-runtime! budget check (p95 <= 25ms, max <= 100ms)
     (define (mk-tvt-obs f)
       (hash 'frame f 'race 'Terran 'enemy-race 'Terran 'opponent-requested-race 'Terran
             'minerals 1850 'gas 980 'supply-used 186 'supply-cap 200 'supply-left 14
             'pending-supply 0 'pending-workers 0 'depleting-bases 1 'busy-facilities 6 'busy-townhalls 2
             'enemy-workers-killed 40 'mineral-patch-id 90000 'mineral-harvesters 53 'ideal-mineral-harvesters 64
             'gas-harvesters 12 'ideal-gas-harvesters 12 'army-supply 140 'our-terrain-z 12 'enemy-terrain-z 12
             'base-x 32.5 'base-y 32.5 'natural-x 52.5 'natural-y 36.5 'third-x 74.5 'third-y 52.5
             'enemy-x 144.5 'enemy-y 144.5 'enemy-expand-x 124.5 'enemy-expand-y 138.5
             'ally-units ally-u 'ally-buildings ally-b 'enemy-units enemy-u 'enemy-buildings enemy-b
             'mineral-patches mins 'geysers geys 'effects '() 'visible-sectors '(0 1 2 3 9 10 18 19)
             'researched-upgrades '(terran-stimpack terran-combat-shield) 'pending-upgrades '()
             'expansion-candidates pads 'map-grids mg))
     ;; Benchmark the deployed runtime by default. The same workload and
     ;; thresholds can be run under the historical camera policy.
     (define legacy? (equal? (getenv "MOTHMAN_TEST_LEGACY_CAMERA") "1"))
     (define mode (if legacy? 'legacy 'free))
     (define step! (if legacy? step-live-bot-runtime! runtime-step!))
     (define rt-perf (make-live-bot-runtime #:bot-name 'w53-tvt-perf #:race 'Terran))
     (for ([w-i (in-range 4)])
       (void (step! rt-perf (mk-tvt-obs (+ 20000 (* w-i 4))))))
     (collect-garbage)
     (define last-prof (make-hasheq))
     (define step-dts
       (for/list ([i (in-range 12)])
         (define prof (make-hasheq))
         (define t0 (current-inexact-monotonic-milliseconds))
         (parameterize ([current-step-stage-profiler prof])
           (void (step! rt-perf (mk-tvt-obs (+ 20020 (* i 4))))))
         (set! last-prof prof)
         (- (current-inexact-monotonic-milliseconds) t0)))
     (define sorted-dts (sort step-dts <))
     (define p95-dt (list-ref sorted-dts (min (sub1 (length sorted-dts))
                                              (max 0 (sub1 (inexact->exact (ceiling (* 0.95 (length sorted-dts)))))))))
     (define max-dt (last sorted-dts))
     (check-true (and (hash-has-key? last-prof 'stage0-perception)
                      (hash-has-key? last-prof 'stage2c-placement-exec)
                      (hash-has-key? last-prof 'stage3-wsat-defense)
                      (hash-has-key? last-prof 'stage4-tactics)
                      (hash-has-key? last-prof 'stage5-fairplay))
                 "W53-P1-4: current-step-stage-profiler records all stage timings")
     (check-true (<= p95-dt 25.0)
                 (format "W53-P1-4: ~a camera 200-supply TvT step p95 must be <= 25ms, got ~a ms" mode p95-dt))
     (check-true (<= max-dt 100.0)
                 (format "W53-P1-4: ~a camera 200-supply TvT step max must be <= 100ms, got ~a ms" mode max-dt)))

  ;; ===========================================================================
  ;; Wave 54 Phase 2 Lane 1: W54-P0-1 (FP7 Diagonal Pan Guard),
  ;;   W54-P0-3A (Adept-Shade Worker Evac), W54-P0-3B (vc Terran 2:45 Bailout),
  ;;   W54-P0-3C (14+ Workers Gas Floor & Zerg 1-Bootstrap-Tumor Guard)
  ;; ===========================================================================
  (test-case "W54-P0-1: Diagonal 12.5t viewport corner pan and 11.98t edge shift enforce 8f saccade dwell & last-jump-frame (0 FP7 short_dwell_violations)"
    (define prof (make-pro-fairplay-profile 'Zerg))
    (define sched (make-camera-scheduler #:initial-x 75.3 #:initial-y 85.9))
    (define cam-evs '())
    (define (rec-move! f mv)
      (when (fairplay-camera-move? mv)
        (set! cam-evs
              (cons (fairplay-trace-ev f 1 'cam-update
                                       (list (fairplay-camera-move-cam-x mv)
                                             (fairplay-camera-move-cam-y mv)))
                    cam-evs))))
    ;; 1. Saccade jump at f=1000 from (75.3, 85.9) -> (84.2, 105.4) (dist ~21.3t)
    (define mv1
      (step-camera-scheduler!
       sched prof 1000
       (list (camera-bid 'main-army 84.2 105.4 0.98 #t 8))))
    (check-true (fairplay-camera-move? mv1)
                "W54-P0-1: Initial off-screen saccade jump at f=1000 must fire")
    (rec-move! 1000 mv1)
    ;; 2. At f=1004 (+4f < 8f!), request BOTH a 12.5t diagonal viewport-corner move (+10.0, +7.5)
    ;;    and the exact #5185032 gl=19622 11.98t edge move (+3.0, +11.6): NEITHER may bypass 8f saccade floor!
    (define mv-corner-early
      (step-camera-scheduler!
       sched prof 1004
       (list (camera-bid 'main-army 94.2 112.9 0.99 #t 8)))) ; dist = 12.5t inside 24x18 corner!
    (check-false mv-corner-early
                 "W54-P0-1: 12.5t diagonal viewport-corner pan at +4f MUST NOT bypass 8f saccade floor")
    (define mv-edge-early
      (step-camera-scheduler!
       sched prof 1004
       (list (camera-bid 'main-army 87.2 117.0 0.99 #t 8)))) ; dist = 11.98t (#5185032 gl=19622 repro!)
    (check-false mv-edge-early
                 "W54-P0-1: 11.98t edge pan at +4f MUST NOT bypass 8f saccade floor")
    ;; 3. After >=8f dwell (f=1012), diagonal 12.5t corner jump fires AND updates last-jump-frame=1012,
    ;;    so a follow-up 33t jump at f=1016 (+4f < 8f after 1012!) is ALSO blocked!
    (define mv-corner-ok
      (step-camera-scheduler!
       sched prof 1012
       (list (camera-bid 'main-army 94.2 112.9 0.99 #t 8))))
    (check-true (fairplay-camera-move? mv-corner-ok)
                "W54-P0-1: 12.5t corner jump after >=8f dwell must execute cleanly")
    (rec-move! 1012 mv-corner-ok)
    (check-true (>= (camera-scheduler-dwell-remaining-loops sched 1012) 8)
                "W54-P0-1: 12.5t corner jump must lock >=8f dwell & update last-jump-frame")
    (check-false (camera-scheduler-fixation-ready? sched prof 1012)
                 "W54-P0-1: 12.5t corner jump must reset fixation lock via last-jump-frame")
    (define mv-followup-early
      (step-camera-scheduler!
       sched prof 1016
       (list (camera-bid 'home-defense 75.3 86.1 1.15 #t 8))))
    (check-false mv-followup-early
                 "W54-P0-1: Follow-up jump +4f after corner jump must be blocked by 8f saccade floor")
    (define mv-followup-ok
      (step-camera-scheduler!
       sched prof 1020
       (list (camera-bid 'home-defense 75.3 86.1 1.15 #t 8))))
    (check-true (fairplay-camera-move? mv-followup-ok)
                "W54-P0-1: Follow-up jump +8f after corner jump must succeed")
    (rec-move! 1020 mv-followup-ok)
    (define aud-fp7
      (audit-event-trace-fairplay
       (reverse cam-evs) 1100 #:initial-cam-xy '(75.3 . 85.9) #:strict-bot? #t))
    (check-equal? (hash-ref (hash-ref aud-fp7 'metrics) 'short_dwell_violations) 0
                  "W54-P0-1: FP7 audit must report exactly 0 short_dwell_violations"))

  (test-case "W54-P0-3A: adept-phase-shift within 12t of mineral line at 4:00 triggers clean batched SCV evac before Shade completes (0 FP-4 / 0 FP-8)"
    (define open-grids (hash 'width 200 'height 200 'placement-pred (lambda (_x _y) #t) 'pathing-pred (lambda (_x _y) #t)))
    (define nat-scv-tags (for/list ([i (in-range 10)]) (+ 97101 i)))
    (define nat-scv-set (list->seteqv nat-scv-tags))
    (define (mk-shade-obs f enemies scv-x scv-ab)
      (hash 'frame f 'race 'Terran 'enemy-race 'Protoss
            'minerals 200 'gas 80 'supply-used 40 'supply-cap 54
            'base-x 32.0 'base-y 32.0 'natural-x 64.0 'natural-y 32.0 'enemy-x 160.0 'enemy-y 160.0
            'map-grids open-grids
            'mineral-patches (append
                              (for/list ([i (in-range 6)])
                                (hash 'id (+ 97901 i) 'type 'mineral-field 'x 25.0 'y (+ 29.0 (* 1.2 i)) 'mineral-contents 1500))
                              (for/list ([i (in-range 6)])
                                (hash 'id (+ 97951 i) 'type 'mineral-field 'x 71.0 'y (+ 29.0 (* 1.2 i)) 'mineral-contents 1500)))
            'ally-buildings (list (hash 'id 97001 'type 'orbital-command 'x 32.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0)
                                  (hash 'id 97002 'type 'command-center 'x 64.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0))
            'ally-units (append
                         (for/list ([i (in-range 8)])
                           (hash 'id (+ 97020 i) 'type 'scv 'x 27.0 'y (+ 29.5 (* 0.8 i)) 'hp 45 'max-hp 45 'order-ability-id 3666))
                         (for/list ([t (in-list nat-scv-tags)] [i (in-naturals)])
                           (hash 'id t 'type 'scv 'x scv-x 'y (+ 29.5 (* 0.6 i)) 'hp 45 'max-hp 45 'order-ability-id scv-ab))
                         ;; 2 defending Marines at Natural (100 val < 2.5 * 275 Shade threat -> must still pull SCVs!)
                         (list (hash 'id 97090 'type 'marine 'x 63.0 'y 34.0 'hp 45 'max-hp 45)
                               (hash 'id 97091 'type 'marine 'x 63.5 'y 34.5 'hp 45 'max-hp 45)))
            'enemy-units enemies))
    (define rt-sh (make-live-bot-runtime #:race 'Terran))
    (void (step-live-bot-runtime! rt-sh (mk-shade-obs 5340 '() 68.5 3666)))
    ;; Two invulnerable 0-HP Adept Shades (unit-type 801) at 11.2t from Natural TH (between 9.5t and 12.0t!) at 4:00 (f=5376)
    (define shade-enemies
      (list (hash 'id 97801 'type 'adept-phase-shift 'unit-type 801 'x 75.2 'y 32.0 'hp 0 'max-hp 0 'shield 0 'max-shield 0)
            (hash 'id 97802 'type 'adept-phase-shift 'unit-type 801 'x 75.4 'y 33.0 'hp 0 'max-hp 0 'shield 0 'max-shield 0)))
    (define sh-pairs '())
    (define sh-evac-cmd #f)
    (for ([f (in-range 5376 5424 4)])
      (define r (step-live-bot-runtime! rt-sh (mk-shade-obs f shade-enemies 68.5 (if sh-evac-cmd 16 3666))))
      (define fp-r (hash-ref r 'fairplay-step-result))
      (set! sh-pairs (cons (cons f fp-r) sh-pairs))
      (for ([cmd (in-list (fairplay-step-result-wire-unit-commands fp-r))])
        (define ss (filter (lambda (t) (set-member? nat-scv-set t)) (fairplay-unit-cmd-unit-tags cmd)))
        (when (pair? ss)
          (check-not-equal? (fairplay-unit-cmd-ability-id cmd) 3666
                            "W54-P0-3A: Must not gather back into incoming Adept Shade")
          (when (= (fairplay-unit-cmd-ability-id cmd) 16)
            (check-true (>= (length ss) 4)
                        "W54-P0-3A: Adept-Shade evac MOVE (16) must be a single human box-select batch (4+ SCVs)")
            (set! sh-evac-cmd cmd)))))
    (check-true (and sh-evac-cmd #t)
                "W54-P0-3A: adept-phase-shift within 12.0t at 4:00 must trigger batched SCV evacuation BEFORE Shade completes")
    ;; Once Shades disappear/die, SCVs exit evac after 48f hysteresis and resume mining cleanly!
    (define saw-sh-resume? #f)
    (for ([f (in-range 5424 5508 4)])
      (define r (step-live-bot-runtime! rt-sh (mk-shade-obs f '() 66.0 (if (< f 5472) 16 0))))
      (define fp-r (hash-ref r 'fairplay-step-result))
      (set! sh-pairs (cons (cons f fp-r) sh-pairs))
      (for ([cmd (in-list (fairplay-step-result-wire-unit-commands fp-r))])
        (when (and (= (fairplay-unit-cmd-ability-id cmd) 3666)
                   (ormap (lambda (t) (set-member? nat-scv-set t)) (fairplay-unit-cmd-unit-tags cmd)))
          (set! saw-sh-resume? #t))))
    (check-false (hash-has-key? (hash-ref (rt-l2-scratch rt-sh) 'v2-raid-evac-state-ht) 97002)
                 "W54-P0-3A: Raid evac must clear once Adept Shades leave/die for >=48f")
    (check-true saw-sh-resume?
                "W54-P0-3A: Evacuated SCVs must cleanly resume HARVEST_GATHER (3666) after Adepts clear")
    (define aud-sh
      (audit-event-trace-fairplay
       (controller-step-results->trace-events (reverse sh-pairs) #:initial-cam-xy '(32.0 . 32.0))
       5512 #:initial-cam-xy '(32.0 . 32.0) #:worker-tags nat-scv-set #:strict-bot? #t))
    (check-equal? (hash-ref (hash-ref aud-sh 'metrics) 'drill_stack_violations) 0
                  "W54-P0-3A: 0 FP-4 drill stack violations")
    (check-equal? (hash-ref (hash-ref aud-sh 'metrics) 'offscreen_viewport_violations) 0
                  "W54-P0-3A: 0 FP-8 off-screen viewport violations")
    (check-equal? (hash-ref (hash-ref aud-sh 'metrics) 'short_dwell_violations) 0
                  "W54-P0-3A: 0 FP-7 short dwell violations"))

  (test-case "W54-P0-3B: vc Terran cheese preserves 2:00..2:40 proxy pressure & graduates cleanly to :follow-up by 2:45..3:15 once held"
    (define mps-t
      (for/list ([i (in-range 8)])
        (hash 'id (+ 96600 i) 'type 'mineral-field 'x (+ 26.0 (* 0.8 i)) 'y 32.0 'minerals 1500)))
    (define t-base-bldgs
      (list (hash 'id 96610 'type 'orbital-command 'x 34.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0)
            (hash 'id 96611 'type 'supply-depot 'x 39.0 'y 38.0 'hp 400 'max-hp 400 'build-progress 1.0)
            (hash 'id 96612 'type 'refinery 'x 30.0 'y 36.0 'hp 500 'max-hp 500
                  'build-progress 1.0 'vespene-contents 1800 'assigned-harvesters 3 'ideal-harvesters 3)
            (hash 'id 96613 'type 'barracks 'x 96.0 'y 96.0 'hp 1000 'max-hp 1000 'build-progress 1.0)
            (hash 'id 96614 'type 'barracks-techlab 'x 98.5 'y 95.5 'hp 400 'max-hp 400 'build-progress 1.0)
            (hash 'id 96615 'type 'barracks 'x 96.0 'y 100.0 'hp 1000 'max-hp 1000 'build-progress 1.0)
            (hash 'id 96616 'type 'barracks-techlab 'x 98.5 'y 99.5 'hp 400 'max-hp 400 'build-progress 1.0)))
    (define t-scvs-18
      (for/list ([i (in-range 18)])
        (hash 'id (+ 96620 i) 'type 'scv 'x (+ 31.0 (* 0.25 i)) 'y 32.0 'hp 45 'max-hp 45 'order-ability-id 295 'order-target-id 96600)))
    (define e-stab-bldgs
      (list (hash 'id 96680 'type 'nexus 'x 160.0 'y 160.0 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0)
            (hash 'id 96681 'type 'nexus 'x 138.0 'y 152.0 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0)
            (hash 'id 96682 'type 'gateway 'x 144.0 'y 148.0 'hp 500 'max-hp 500 'shield 500 'max-shield 500 'build-progress 1.0)
            (hash 'id 96683 'type 'cybernetics-core 'x 141.0 'y 149.0 'hp 550 'max-hp 550 'shield 550 'max-shield 550 'build-progress 1.0)))
    (define e-stab-units
      (list (hash 'id 96690 'type 'stalker 'x 142.0 'y 148.0 'hp 80 'max-hp 80 'shield 80 'max-shield 80)
            (hash 'id 96691 'type 'stalker 'x 143.0 'y 148.0 'hp 80 'max-hp 80 'shield 80 'max-shield 80)
            (hash 'id 96692 'type 'stalker 'x 144.0 'y 147.0 'hp 80 'max-hp 80 'shield 80 'max-shield 80)
            (hash 'id 96693 'type 'zealot 'x 145.0 'y 148.0 'hp 100 'max-hp 100 'shield 50 'max-shield 50)))
    (define rt-tc (make-live-bot-runtime #:race 'Terran #:cheese-mode? #t #:cheese-profile 'tvp-proxy-2rax-marauder))
    ;; (a) At 2:20 (f=3136): lethal proxy pressure stays active (< 2:45 bailout horizon!)
    (void (step-live-bot-runtime!
           rt-tc
           (hash 'frame 3136 'race 'Terran 'enemy-race 'Protoss
                 'minerals 220 'gas 75 'supply-used 30 'supply-cap 39
                 'base-x 34.0 'base-y 32.0 'natural-x 60.0 'natural-y 32.0
                 'enemy-x 160.0 'enemy-y 160.0 'enemy-natural-x 138.0 'enemy-natural-y 152.0
                 'ally-buildings t-base-bldgs
                 'ally-units (append t-scvs-18
                                     (list (hash 'id 96650 'type 'marauder 'x 132.0 'y 144.0 'hp 125 'max-hp 125)
                                           (hash 'id 96651 'type 'marauder 'x 133.0 'y 144.0 'hp 125 'max-hp 125)
                                           (hash 'id 96652 'type 'marauder 'x 134.0 'y 145.0 'hp 125 'max-hp 125)
                                           (hash 'id 96653 'type 'marauder 'x 135.0 'y 145.0 'hp 125 'max-hp 125)))
                 'enemy-buildings e-stab-bldgs
                 'enemy-units e-stab-units
                 'mineral-patches mps-t)))
    (check-true (cheese-mode-active? rt-tc)
                "W54-P0-3B: vc Terran proxy must remain active at 2:20 (< 2:45)")
    (check-true (not (not (memq (rt-cheese-phase rt-tc) '(build commit))))
                "W54-P0-3B: vc Terran proxy must preserve lethal 2:00..2:45 pressure before 2:45")
    ;; (b) W66-P0-2: tvp-proxy-2rax-marauder (spec-hit-min-sec=195s) holds at 2:45 (f=3696 = 165s < 235s)
    ;;     and graduates cleanly to 'follow-up past spec-hit-min-sec+40s at 3:55 (f=5264 = 235s)!
    (void (step-live-bot-runtime!
           rt-tc
           (hash 'frame 3696 'race 'Terran 'enemy-race 'Protoss
                 'minerals 420 'gas 90 'supply-used 30 'supply-cap 39
                 'base-x 34.0 'base-y 32.0 'natural-x 60.0 'natural-y 32.0
                 'enemy-x 160.0 'enemy-y 160.0 'enemy-natural-x 138.0 'enemy-natural-y 152.0
                 'own-total-resources-lost 250 'enemy-total-resources-lost 175
                 'ally-buildings t-base-bldgs
                 'ally-units (append t-scvs-18
                                     (list (hash 'id 96650 'type 'marauder 'x 132.0 'y 144.0 'hp 125 'max-hp 125)
                                           (hash 'id 96651 'type 'marauder 'x 133.0 'y 144.0 'hp 125 'max-hp 125)))
                 'enemy-buildings e-stab-bldgs
                 'enemy-units e-stab-units
                 'mineral-patches mps-t)))
    (check-true (not (not (memq (rt-cheese-phase rt-tc) '(build commit))))
                "W66-P0-2: tvp-proxy-2rax-marauder (min-sec=195s) must NOT bail out before 195+40=235s")
    (void (step-live-bot-runtime!
           rt-tc
           (hash 'frame 5264 'race 'Terran 'enemy-race 'Protoss
                 'minerals 420 'gas 90 'supply-used 30 'supply-cap 39
                 'base-x 34.0 'base-y 32.0 'natural-x 60.0 'natural-y 32.0
                 'enemy-x 160.0 'enemy-y 160.0 'enemy-natural-x 138.0 'enemy-natural-y 152.0
                 'own-total-resources-lost 250 'enemy-total-resources-lost 175
                 'ally-buildings t-base-bldgs
                 'ally-units (append t-scvs-18
                                     (list (hash 'id 96650 'type 'marauder 'x 132.0 'y 144.0 'hp 125 'max-hp 125)
                                           (hash 'id 96651 'type 'marauder 'x 133.0 'y 144.0 'hp 125 'max-hp 125)))
                 'enemy-buildings e-stab-bldgs
                 'enemy-units e-stab-units
                 'mineral-patches mps-t)))
    (check-equal? (rt-cheese-phase rt-tc) 'follow-up
                  "W54-P0-3B/W66-P0-2: Held vc Terran proxy past spec-hit-min-sec+40s (3:55) must graduate cleanly to 'follow-up")
    (check-false (eq? (live-bot-runtime-posture rt-tc) 'cheese-commit)
                 "W54-P0-3B/W66-P0-2: Graduated vc Terran cheese past spec-hit-min-sec+40s must exit 'cheese-commit immediately"))

  (test-case "W54-P0-3C: 16 Probes + 33 gas + 1 ready Assimilator staffs >=3 gas harvesters (0 GAS_ZERO_HARVEST_FREEZE) & Zerg 1-bootstrap-tumor guard"
    ;; (a) 16 Probes + 33 gas + 1 ready non-depleted Assimilator at 0 harvesters (midgame f=14000,
    ;;     mirroring #5185511 low-worker / low-gas state): must staff >=3 gas harvesters cleanly!
    (define rt-g54 (make-live-bot-runtime #:race 'Protoss))
    (define g54-mps
      (for/list ([i (in-range 8)])
        (hash 'id (+ 95800 i) 'type 'mineral-field 'x (+ 25.0 (* 0.8 i)) 'y 32.0 'minerals 1500 'mineral-contents 1500)))
    (define g54-bldgs
      (list (hash 'id 95901 'type 'nexus 'x 32.0 'y 32.0 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000
                  'build-progress 1.0 'assigned-harvesters 16 'ideal-harvesters 16)
            (hash 'id 95902 'type 'gateway 'x 38.0 'y 36.0 'hp 500 'max-hp 500 'shield 500 'max-shield 500 'build-progress 1.0)
            (hash 'id 95903 'type 'cybernetics-core 'x 40.0 'y 32.0 'hp 550 'max-hp 550 'shield 550 'max-shield 550 'build-progress 1.0)
            (hash 'id 95911 'type 'assimilator 'x 29.0 'y 38.0 'hp 450 'max-hp 450 'shield 450 'max-shield 450
                  'build-progress 1.0 'vespene-contents 1600 'assigned-harvesters 0 'ideal-harvesters 3)))
    (define g54-probes
      (for/list ([i (in-range 16)])
        (hash 'id (+ 95920 i) 'type 'probe 'x (+ 28.0 (* 0.3 i)) 'y 32.5
              'hp 20 'max-hp 20 'shield 20 'max-shield 20 'order-ability-id 298 'order-target-id (+ 95800 (modulo i 8)))))
    (define g54-assigned (mutable-seteqv))
    (define g54-pairs '())
    (for ([f '(14000 14008 14016 14024 14032)])
      (define probes-now
        (for/list ([p (in-list g54-probes)])
          (define pid (hash-ref p 'id))
          (if (set-member? g54-assigned pid)
              (hash-set (hash-set p 'order-ability-id 298) 'order-target-id 95911)
              p)))
      (define bldgs-now
        (for/list ([b (in-list g54-bldgs)])
          (if (= (hash-ref b 'id) 95911)
              (hash-set b 'assigned-harvesters (set-count g54-assigned))
              b)))
      (define r
        (step-live-bot-runtime!
         rt-g54
         (hash 'frame f 'race 'Protoss 'enemy-race 'Terran
               'minerals 240 'gas 33 'supply-used 28 'supply-cap 46
               'base-x 32.0 'base-y 32.0 'natural-x 60.0 'natural-y 32.0 'enemy-x 160.0 'enemy-y 160.0
               'ally-buildings bldgs-now 'ally-units probes-now 'mineral-patches g54-mps)))
      (define fp-r (hash-ref r 'fairplay-step-result))
      (set! g54-pairs (cons (cons f fp-r) g54-pairs))
      (for ([c (in-list (fairplay-step-result-wire-unit-commands fp-r))])
        (when (and (memv (fairplay-unit-cmd-ability-id c) '(298 3666))
                   (= (fairplay-unit-cmd-target-unit-tag c) 95911))
          (for ([t (in-list (fairplay-unit-cmd-unit-tags c))])
            (set-add! g54-assigned t)))))
    (check-true (>= (set-count g54-assigned) 3)
                (format "W54-P0-3C: 16 Probes + 33 gas + 1 ready Assimilator must staff >=3 gas harvesters (got ~a)"
                        (set-count g54-assigned)))
    (define aud-g54
      (audit-event-trace-fairplay
       (controller-step-results->trace-events (reverse g54-pairs) #:initial-cam-xy '(32.0 . 32.0))
       14040 #:initial-cam-xy '(32.0 . 32.0) #:strict-bot? #t))
    (check-equal? (hash-ref (hash-ref aud-g54 'metrics) 'offscreen_viewport_violations) 0
                  "W54-P0-3C: 0 FP-8 off-screen viewport violations")
    (check-equal? (hash-ref (hash-ref aud-g54 'metrics) 'drill_stack_violations) 0
                  "W54-P0-3C: 0 FP-4 drill stack violations")

    ;; (b) Zerg 1-bootstrap-tumor guard: when active-tumor-count < 2 and all ready Hatcheries have
    ;;     an active inject (queen-spawn-larva-timer present), a >=50e Queen drops the 1st bootstrap Creep Tumor!
    (define rt-zt (make-live-bot-runtime #:race 'Zerg))
    (define zt-grids
      (hash 'width 200 'height 200
            'pathing-ref (lambda (_x _y) 1)
            'placement-ref (lambda (_x _y) 1)
            'creep-ref (lambda (_x _y) 1)
            'visibility-ref (lambda (_x _y) 2)))
    (define zt-mps
      (for/list ([i (in-range 6)])
        (hash 'id (+ 95500 i) 'type 'mineral-field 'x (+ 25.0 (* 0.8 i)) 'y 32.0 'minerals 1500 'mineral-contents 1500)))
    (define saw-bootstrap-tumor? #f)
    (for ([f '(6100 6108 6116 6124)])
      (define r
        (step-live-bot-runtime!
         rt-zt
         (hash 'frame f 'race 'Zerg 'enemy-race 'Zerg
               'map-grids zt-grids 'map-width 200.0 'map-height 200.0
               'minerals 150 'gas 50 'supply-used 40 'supply-cap 60
               'base-x 32.0 'base-y 32.0 'natural-x 62.5 'natural-y 38.5 'enemy-x 160.0 'enemy-y 160.0
               'mineral-patches zt-mps
               'ally-buildings (list (hash 'id 95301 'type 'hatchery 'x 32.0 'y 32.0 'hp 1500 'max-hp 1500
                                           'build-progress 1.0 'buffs '(queen-spawn-larva-timer))
                                     (hash 'id 95302 'type 'spawning-pool 'x 36.0 'y 36.0 'hp 1000 'max-hp 1000 'build-progress 1.0))
               'ally-units (list (hash 'id 95401 'type 'queen 'x 35.0 'y 32.0 'hp 175 'max-hp 175 'energy 55.0)))))
      (define fp-r (hash-ref r 'fairplay-step-result))
      (for ([c (in-list (fairplay-step-result-wire-unit-commands fp-r))])
        (when (and (memv (fairplay-unit-cmd-ability-id c) '(1694 3691))
                   (memv 95401 (fairplay-unit-cmd-unit-tags c)))
          (set! saw-bootstrap-tumor? #t))))
    (check-true saw-bootstrap-tumor?
                "W54-P0-3C: >=50e Queen must drop 1st bootstrap Creep Tumor when active-tumor-count < 2 and all ready Hatcheries are injected"))

  ;; ===========================================================================
  ;; Wave 55 Phase 2 Lane 3:
  ;;   W55-P0-3 (Universal >=7:00 Mineral-Line Worker Evac),
  ;;   W55-P1-4 (vc Protoss/Zerg >=2:30 Zero-Damage Walled-2-Base Bailout),
  ;;   W55-P1-5A (Distant 20t Assist Queen Dynamic-TTL Walk Dedup, 0 Dup Jitter)
  ;; ===========================================================================
  (test-case "W55-P0-3: Mid/late (>=7:00) Roach/Bio/Zealot raid (<10t, <1.0x 14t defense) triggers clean batched worker evac to adjacent safe base & resumes mining (0 FP-4 / 0 FP-8)"
    (define open-grids-55 (hash 'width 200 'height 200 'placement-pred (lambda (_x _y) #t) 'pathing-pred (lambda (_x _y) #t)))
    (define third-probe-tags (for/list ([i (in-range 10)]) (+ 94101 i)))
    (define third-probe-set (list->seteqv third-probe-tags))
    (define (mk-w55-evac-obs f enemies probe-x probe-ab #:extra-def [extra-def '()])
      (hash 'frame f 'race 'Protoss 'enemy-race 'Zerg
            'minerals 400 'gas 200 'supply-used 95 'supply-cap 120
            'base-x 32.0 'base-y 32.0 'natural-x 64.0 'natural-y 32.0 'enemy-x 160.0 'enemy-y 160.0
            'map-grids open-grids-55
            'mineral-patches (append
                              (for/list ([i (in-range 6)])
                                (hash 'id (+ 94901 i) 'type 'mineral-field 'x 25.0 'y (+ 29.0 (* 1.2 i)) 'mineral-contents 1500))
                              (for/list ([i (in-range 6)])
                                (hash 'id (+ 94931 i) 'type 'mineral-field 'x 64.0 'y (+ 38.0 (* 1.2 i)) 'mineral-contents 1500))
                              (for/list ([i (in-range 6)])
                                (hash 'id (+ 94961 i) 'type 'mineral-field 'x 102.0 'y (+ 29.0 (* 1.2 i)) 'mineral-contents 1500)))
            'ally-buildings (list (hash 'id 94001 'type 'nexus 'x 32.0 'y 32.0 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0)
                                  (hash 'id 94002 'type 'nexus 'x 64.0 'y 32.0 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0)
                                  (hash 'id 94003 'type 'nexus 'x 96.0 'y 32.0 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0))
            'ally-units (append
                         (for/list ([i (in-range 8)])
                           (hash 'id (+ 94020 i) 'type 'probe 'x 27.0 'y (+ 29.5 (* 0.8 i)) 'hp 20 'max-hp 20 'shield 20 'max-shield 20 'order-ability-id 3666))
                         (for/list ([i (in-range 8)])
                           (hash 'id (+ 94040 i) 'type 'probe 'x 64.0 'y (+ 35.5 (* 0.6 i)) 'hp 20 'max-hp 20 'shield 20 'max-shield 20 'order-ability-id 3666))
                         (for/list ([t (in-list third-probe-tags)] [i (in-naturals)])
                           (hash 'id t 'type 'probe 'x probe-x 'y (+ 29.5 (* 0.6 i)) 'hp 20 'max-hp 20 'shield 20 'max-shield 20 'order-ability-id probe-ab))
                         extra-def)
            'enemy-units enemies))
    ;; (a) >=7:00 (f=9500) Roach+Marauder+Zealot raid (6.0 supply, <10.0t of 3rd Nexus at 96,32) with <1.0x local 14t defense
    ;;     (1 lone Stalker = 200 val < 337.5 raid val) triggers clean batched MOVE (16) toward safe Natural (64,32)!
    (define rt-w55e (make-live-bot-runtime #:race 'Protoss))
    (void (step-live-bot-runtime! rt-w55e (mk-w55-evac-obs 9460 '() 99.5 3666)))
    (define raid-enemies-55
      (list (hash 'id 94801 'type 'roach 'x 104.5 'y 32.0 'hp 145 'max-hp 145)
            (hash 'id 94802 'type 'roach 'x 104.8 'y 33.0 'hp 145 'max-hp 145)
            (hash 'id 94803 'type 'zealot 'x 104.2 'y 31.0 'hp 100 'max-hp 100 'shield 50 'max-shield 50)))
    (define weak-def-55
      (list (hash 'id 94090 'type 'stalker 'x 95.0 'y 35.0 'hp 80 'max-hp 80 'shield 80 'max-shield 80)))
    (define ev55-pairs '())
    (define ev55-cmd #f)
    (for ([f (in-range 9500 9560 4)])
      (define r (step-live-bot-runtime! rt-w55e (mk-w55-evac-obs f raid-enemies-55 99.5 (if ev55-cmd 16 3666) #:extra-def weak-def-55)))
      (define fp-r (hash-ref r 'fairplay-step-result))
      (set! ev55-pairs (cons (cons f fp-r) ev55-pairs))
      (for ([cmd (in-list (fairplay-step-result-wire-unit-commands fp-r))])
        (define ps (filter (lambda (t) (set-member? third-probe-set t)) (fairplay-unit-cmd-unit-tags cmd)))
        (when (pair? ps)
          (check-not-equal? (fairplay-unit-cmd-ability-id cmd) 3666
                            "W55-P0-3: Must not gather back into mid/late Roach/Zealot raid")
          (when (= (fairplay-unit-cmd-ability-id cmd) 16)
            (check-true (>= (length ps) 4)
                        "W55-P0-3: Evac MOVE (16) must be a single human box-select batch (>=4 Probes)")
            (check-true (<= (abs (- (fairplay-unit-cmd-target-x cmd) 64.0)) 2.0)
                        "W55-P0-3: Evac destination must target safest adjacent Natural Nexus (64,32)")
            (set! ev55-cmd cmd)))))
    (check-true (and ev55-cmd #t)
                "W55-P0-3: Mid/late (>=7:00) Roach/Zealot raid (<10t, >=3.0 supply, <1.0x defense) must trigger batched Probe evac")
    ;; Threat clears >13.0t for >=48f -> evac clears and Probes resume HARVEST_GATHER (3666) cleanly!
    (define saw-w55-resume? #f)
    (for ([f (in-range 9560 9660 4)])
      (define r (step-live-bot-runtime! rt-w55e (mk-w55-evac-obs f '() 97.5 (if (< f 9608) 16 0) #:extra-def weak-def-55)))
      (define fp-r (hash-ref r 'fairplay-step-result))
      (set! ev55-pairs (cons (cons f fp-r) ev55-pairs))
      (for ([cmd (in-list (fairplay-step-result-wire-unit-commands fp-r))])
        (when (and (= (fairplay-unit-cmd-ability-id cmd) 3666)
                   (ormap (lambda (t) (set-member? third-probe-set t)) (fairplay-unit-cmd-unit-tags cmd)))
          (set! saw-w55-resume? #t))))
    (check-false (hash-has-key? (hash-ref (rt-l2-scratch rt-w55e) 'v2-raid-evac-state-ht) 94003)
                 "W55-P0-3: Raid evac must clear once mid/late raiders stay >13.0t for >=48f")
    (check-true saw-w55-resume?
                "W55-P0-3: Evacuated Probes must cleanly resume HARVEST_GATHER (3666) after threat clears")
    (define aud-w55e
      (audit-event-trace-fairplay
       (controller-step-results->trace-events (reverse ev55-pairs) #:initial-cam-xy '(32.0 . 32.0))
       9664 #:initial-cam-xy '(32.0 . 32.0) #:worker-tags third-probe-set #:strict-bot? #t))
    (check-equal? (hash-ref (hash-ref aud-w55e 'metrics) 'drill_stack_violations) 0
                  "W55-P0-3: 0 FP-4 drill stack violations")
    (check-equal? (hash-ref (hash-ref aud-w55e 'metrics) 'offscreen_viewport_violations) 0
                  "W55-P0-3: 0 FP-8 off-screen viewport violations")
    (check-equal? (hash-ref (hash-ref aud-w55e 'metrics) 'short_dwell_violations) 0
                  "W55-P0-3: 0 FP-7 short dwell violations")
    ;; (b) Strong local defense (>=1.0x within 14t: 3 Immortals = 1275 val >> 325 raid val) must NOT falsely pull workers!
    (define rt-w55-def (make-live-bot-runtime #:race 'Protoss))
    (define strong-def-55
      (list (hash 'id 94091 'type 'immortal 'x 94.0 'y 34.0 'hp 200 'max-hp 200 'shield 100 'max-shield 100)
            (hash 'id 94092 'type 'immortal 'x 94.5 'y 34.5 'hp 200 'max-hp 200 'shield 100 'max-shield 100)
            (hash 'id 94093 'type 'immortal 'x 95.0 'y 34.0 'hp 200 'max-hp 200 'shield 100 'max-shield 100)))
    (void (step-live-bot-runtime! rt-w55-def (mk-w55-evac-obs 9500 raid-enemies-55 99.5 3666 #:extra-def strong-def-55)))
    (check-false (hash-has-key? (hash-ref (rt-l2-scratch rt-w55-def) 'v2-raid-evac-state-ht (hasheqv)) 94003)
                 "W55-P0-3: >=1.0x local 14t defense must hold line without falsely pulling workers"))

  (test-case "An Overlord scouting two Queens does not end the Ling Bane attack before it leaves home"
    (define (unit id type x y)
      (hasheq 'id id 'type type 'x x 'y y 'hp 100 'max-hp 100 'build-progress 1.0))
    (define (opening frame lings banes speed? #:front? [front? #f])
      (hasheq 'frame frame 'race 'Zerg 'enemy-race 'Zerg
              'minerals 120 'gas 90 'supply-used 22 'supply-cap 30
              'base-x 124.0 'base-y 48.0 'natural-x 95.0 'natural-y 50.0
              'enemy-x 124.0 'enemy-y 159.0 'enemy-natural-x 95.0 'enemy-natural-y 157.0
              'researched-upgrades (if speed? '(metabolic-boost) '())
              'ally-buildings
              (list (unit 1 'hatchery 124.0 48.0) (unit 2 'spawning-pool 127.0 52.0)
                    (unit 3 'baneling-nest 120.0 45.0) (unit 4 'extractor 131.0 51.0))
              'ally-units
              (append
               (list (unit 5 'overlord 100.0 148.0) (unit 6 'overlord 120.0 45.0))
               (for/list ([i (in-range 15)]) (unit (+ 50 i) 'drone (+ 120.0 (* 0.3 i)) 47.0))
               (for/list ([i (in-range (+ lings banes))])
                 (unit (+ 80 i) (if (< i banes) 'baneling 'zergling)
                       (+ (if front? 95.0 124.0) (* 0.3 i)) (if front? 141.0 48.0))))
              'enemy-buildings (list (unit 11 'hatchery 124.0 159.0) (unit 12 'hatchery 95.0 157.0))
              'enemy-units (list (unit 13 'queen 93.0 152.0) (unit 14 'queen 93.0 151.0))
              'mineral-patches
              (for/list ([i (in-range 8)])
                (hasheq 'id (+ 20 i) 'type 'mineral-field 'x (+ 120.0 (* 0.8 i)) 'y 43.0 'minerals 1500))))
    (define (new-game)
      (make-live-bot-runtime #:race 'Zerg #:cheese-mode? #t #:cheese-profile 'zvz-13-12-ling-bane))
    (define (phase! rt obs)
      (void (step-live-bot-runtime! rt obs))
      (rt-cheese-phase rt))
    (define rt (new-game))
    (check-eq? (phase! rt (opening 3400 12 0 #f)) 'build)
    (check-eq? (phase! rt (opening 3504 11 1 #t)) 'build)
    ;; At 22.4 loops per second, the first tick at or after 168s is 3764.
    (check-eq? (phase! rt (opening 3763 10 4 #t)) 'build)
    (check-eq? (phase! rt (opening 3764 10 4 #t)) 'commit)
    (check-eq? (phase! rt (opening 3900 10 4 #t #:front? #t)) 'commit)
    (check-eq? (phase! (new-game) (opening 3820 12 1 #t)) 'build)
    (check-eq? (phase! (new-game) (opening 3820 14 0 #t)) 'build)
    (check-eq? (phase! (new-game) (opening 3820 13 1 #f)) 'build)
    ;; The same defense can stop a wave that is already at the natural.
    (check-eq? (phase! (new-game) (opening 3504 11 1 #t #:front? #t)) 'fallback)
    (check-eq? (phase! (new-game) (opening 4660 11 1 #t)) 'fallback)
    (define breach
      (hash-set (opening 3504 11 1 #t) 'enemy-units
                (for/list ([i (in-range 14)])
                  (unit (+ 200 i) 'zergling (+ 124.0 (* 0.2 i)) 48.0))))
    (check-eq? (phase! (new-game) breach) 'fallback))

  (test-case "W55-P1-4: vc Protoss/Zerg >=2:30 (3360f) zero-damage walled-2-base bailout graduates cleanly while preserving damaging cheese & pre-signature proxy grace"
    (define mps-55c
      (for/list ([i (in-range 8)])
        (hash 'id (+ 93600 i) 'type 'mineral-field 'x (+ 26.0 (* 0.8 i)) 'y 32.0 'minerals 1500)))
    ;; (a) vc Zerg committed with 0 damage against confirmed walled 2-base Protoss at 2:35 (f=3472) -> graduates to 'follow-up!
    (define rt-z55 (make-live-bot-runtime #:race 'Zerg #:cheese-mode? #t #:cheese-profile 'zvp-12pool-ling-flood))
    (define z55-bldgs
      (list (hash 'id 93610 'type 'hatchery 'x 32.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0)
            (hash 'id 93611 'type 'spawning-pool 'x 36.0 'y 36.0 'hp 1000 'max-hp 1000 'build-progress 1.0)))
    (define z55-drones
      (for/list ([i (in-range 14)])
        (hash 'id (+ 93620 i) 'type 'drone 'x (+ 29.0 (* 0.3 i)) 'y 31.0 'hp 40 'max-hp 40)))
    (define z55-lings
      (for/list ([i (in-range 10)])
        (hash 'id (+ 93650 i) 'type 'zergling 'x (+ 130.0 (* 0.3 i)) 'y 144.0 'hp 35 'max-hp 35)))
    (define e-walled-2b-p
      (list (hash 'id 93680 'type 'nexus 'x 160.0 'y 160.0 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0)
            (hash 'id 93681 'type 'nexus 'x 138.0 'y 152.0 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0)
            (hash 'id 93682 'type 'gateway 'x 141.0 'y 148.0 'hp 500 'max-hp 500 'shield 500 'max-shield 500 'build-progress 1.0)
            (hash 'id 93683 'type 'cybernetics-core 'x 144.0 'y 148.0 'hp 550 'max-hp 550 'shield 550 'max-shield 550 'build-progress 1.0)
            (hash 'id 93684 'type 'shield-battery 'x 140.0 'y 150.0 'hp 200 'max-hp 200 'shield 200 'max-shield 200 'build-progress 1.0)))
    (define e-walled-2b-u
      (list (hash 'id 93690 'type 'zealot 'x 142.0 'y 149.0 'hp 100 'max-hp 100 'shield 50 'max-shield 50)
            (hash 'id 93691 'type 'stalker 'x 143.0 'y 149.0 'hp 80 'max-hp 80 'shield 80 'max-shield 80)))
    ;; Commit at 1:40 (f=2252), then at 2:35 (f=3472) with 0 damage vs walled 2-base Protoss -> bailout to 'follow-up!
    (void (step-live-bot-runtime!
           rt-z55
           (hash 'frame 2252 'race 'Zerg 'enemy-race 'Protoss
                 'minerals 180 'gas 0 'supply-used 20 'supply-cap 28
                 'base-x 32.0 'base-y 32.0 'natural-x 58.0 'natural-y 32.0 'enemy-x 160.0 'enemy-y 160.0
                 'ally-buildings z55-bldgs 'ally-units (append z55-drones z55-lings)
                 'mineral-patches mps-55c)))
    (check-equal? (rt-cheese-phase rt-z55) 'commit
                  "W55-P1-4: 12-pool commits cleanly at 1:40")
    (void (step-live-bot-runtime!
           rt-z55
           (hash 'frame 3472 'race 'Zerg 'enemy-race 'Protoss
                 'minerals 320 'gas 0 'supply-used 22 'supply-cap 28
                 'base-x 32.0 'base-y 32.0 'natural-x 58.0 'natural-y 32.0
                 'enemy-x 160.0 'enemy-y 160.0 'enemy-natural-x 138.0 'enemy-natural-y 152.0
                 'ally-buildings z55-bldgs 'ally-units (append z55-drones z55-lings)
                 'enemy-buildings e-walled-2b-p 'enemy-units e-walled-2b-u
                 'mineral-patches mps-55c)))
    (check-true (and (memq (rt-cheese-phase rt-z55) '(follow-up fallback)) #t)
                (format "W55-P1-4: vc Zerg at 2:35 with 0 damage vs walled 2-base Protoss must graduate immediately (got ~a)"
                        (rt-cheese-phase rt-z55)))
    (check-false (eq? (live-bot-runtime-posture rt-z55) 'cheese-commit)
                 "W55-P1-4: Graduated vc Zerg at 2:35 must exit 'cheese-commit immediately")
    ;; (b) Active damaging vc Zerg cheese at 2:35 (killing enemy workers) stays committed!
    (define rt-z55-dmg (make-live-bot-runtime #:race 'Zerg #:cheese-mode? #t #:cheese-profile 'zvp-12pool-ling-flood))
    (void (step-live-bot-runtime!
           rt-z55-dmg
           (hash 'frame 2252 'race 'Zerg 'enemy-race 'Protoss
                 'minerals 180 'gas 0 'supply-used 20 'supply-cap 28
                 'base-x 32.0 'base-y 32.0 'natural-x 58.0 'natural-y 32.0 'enemy-x 160.0 'enemy-y 160.0
                 'ally-buildings z55-bldgs 'ally-units (append z55-drones z55-lings)
                 'mineral-patches mps-55c)))
    (void (step-live-bot-runtime!
           rt-z55-dmg
           (hash 'frame 3472 'race 'Zerg 'enemy-race 'Protoss
                 'minerals 200 'gas 0 'supply-used 22 'supply-cap 28
                 'base-x 32.0 'base-y 32.0 'natural-x 58.0 'natural-y 32.0
                 'enemy-x 160.0 'enemy-y 160.0 'enemy-natural-x 138.0 'enemy-natural-y 152.0
                 'enemy-workers-killed 3 'enemy-total-resources-lost 250
                 'ally-buildings z55-bldgs 'ally-units (append z55-drones z55-lings)
                 'enemy-buildings e-walled-2b-p 'enemy-units e-walled-2b-u
                 'mineral-patches mps-55c)))
    (check-equal? (rt-cheese-phase rt-z55-dmg) 'commit
                  "W55-P1-4: Active damaging vc Zerg cheese at 2:35 (3 Probes killed) must stay in 'commit")
    ;; (c) vc Protoss committed with signature Immortal at 2:35 with 0 damage vs walled 2-base Protoss -> graduates to 'follow-up!
    (define rt-p55 (make-live-bot-runtime #:race 'Protoss #:cheese-mode? #t #:cheese-profile 'pvp-proxy-robo-immortal))
    (define p55-bldgs
      (list (hash 'id 93710 'type 'nexus 'x 34.0 'y 32.0 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0)
            (hash 'id 93711 'type 'pylon 'x 39.0 'y 38.0 'hp 200 'max-hp 200 'shield 200 'max-shield 200 'build-progress 1.0)
            (hash 'id 93712 'type 'gateway 'x 42.0 'y 38.0 'hp 500 'max-hp 500 'shield 500 'max-shield 500 'build-progress 1.0)
            (hash 'id 93713 'type 'cybernetics-core 'x 37.0 'y 42.0 'hp 550 'max-hp 550 'shield 550 'max-shield 550 'build-progress 1.0)
            (hash 'id 93714 'type 'pylon 'x 96.0 'y 96.0 'hp 200 'max-hp 200 'shield 200 'max-shield 200 'build-progress 1.0)
            (hash 'id 93715 'type 'robotics-facility 'x 99.0 'y 96.0 'hp 450 'max-hp 450 'shield 450 'max-shield 450 'build-progress 1.0)))
    (define p55-probes
      (for/list ([i (in-range 20)])
        (hash 'id (+ 93720 i) 'type 'probe 'x (+ 31.0 (* 0.25 i)) 'y 32.0 'hp 20 'max-hp 20 'shield 20 'max-shield 20)))
    (void (step-live-bot-runtime!
           rt-p55
           (hash 'frame 3472 'race 'Protoss 'enemy-race 'Protoss
                 'minerals 400 'gas 120 'supply-used 34 'supply-cap 47
                 'base-x 34.0 'base-y 32.0 'natural-x 60.0 'natural-y 32.0
                 'enemy-x 160.0 'enemy-y 160.0 'enemy-natural-x 138.0 'enemy-natural-y 152.0
                 'ally-buildings p55-bldgs
                 'ally-units (append p55-probes
                                     (list (hash 'id 93750 'type 'immortal 'x 134.0 'y 146.0 'hp 200 'max-hp 200 'shield 100 'max-shield 100)
                                           (hash 'id 93751 'type 'stalker 'x 133.0 'y 146.0 'hp 80 'max-hp 80 'shield 80 'max-shield 80)))
                 'enemy-buildings e-walled-2b-p
                 'enemy-units e-walled-2b-u
                 'mineral-patches mps-55c)))
    (check-equal? (rt-cheese-phase rt-p55) 'follow-up
                  "W55-P1-4: vc Protoss at 2:35 with 0 damage vs walled 2-base Protoss must graduate immediately to 'follow-up")
    (check-false (eq? (live-bot-runtime-posture rt-p55) 'cheese-commit)
                 "W55-P1-4: Graduated vc Protoss at 2:35 must exit 'cheese-commit immediately"))

  (test-case "W55-P1-5A: Distant 20t assist Queen walking to inject (251) is NOT double-commanded across 120f walk (0 dup jitter)"
    (define rt-w55z (make-live-bot-runtime #:race 'Zerg))
    (define w55z-grids
      (hash 'width 200 'height 200
            'pathing-ref (lambda (_x _y) 1)
            'placement-ref (lambda (_x _y) 1)
            'creep-ref (lambda (_x _y) 1)
            'visibility-ref (lambda (_x _y) 2)))
    (define w55z-mps
      (for/list ([i (in-range 6)])
        (hash 'id (+ 92500 i) 'type 'mineral-field 'x (+ 55.0 (* 0.8 i)) 'y 32.0 'minerals 1500 'mineral-contents 1500)))
    ;; Seed camera on uninjected Natural Hatchery (52.0, 32.0) while 35e assist Queen starts 20.0t away at (32.0, 32.0)
    ;; plus a 2nd 35e Queen at (30.0, 32.0) that must NOT duplicate-inject while Queen 1 is walking!
    (void (step-live-bot-runtime!
           rt-w55z
           (hash 'frame 15976 'race 'Zerg 'enemy-race 'Terran
                 'map-grids w55z-grids 'map-width 200.0 'map-height 200.0
                 'minerals 200 'gas 100 'supply-used 90 'supply-cap 120
                 'base-x 52.0 'base-y 32.0 'natural-x 32.0 'natural-y 32.0 'enemy-x 160.0 'enemy-y 160.0
                 'mineral-patches w55z-mps
                 'ally-buildings (list (hash 'id 92301 'type 'hatchery 'x 52.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0 'buffs '(inject-larva))
                                       (hash 'id 92302 'type 'hatchery 'x 32.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0 'buffs '(inject-larva))
                                       (hash 'id 92303 'type 'spawning-pool 'x 36.0 'y 36.0 'hp 1000 'max-hp 1000 'build-progress 1.0))
                 'ally-units (list (hash 'id 92401 'type 'queen 'x 32.0 'y 32.0 'hp 175 'max-hp 175 'energy 10.0)
                                   (hash 'id 92402 'type 'queen 'x 30.0 'y 32.0 'hp 175 'max-hp 175 'energy 10.0)))))
    (define inj-cmds-w55 0)
    (define q1-walking? #f)
    ;; Walk 20t over 128 frames (f=16000..16128, WELL past the old 48f TTL!) with Hatchery 92301 uninjected during transit!
    (for ([f (in-range 16000 16132 4)])
      (define q1-x (min 50.0 (+ 32.0 (* 0.14 (exact->inexact (- f 16000))))))
      (define r
        (step-live-bot-runtime!
         rt-w55z
         (hash 'frame f 'race 'Zerg 'enemy-race 'Terran
               'map-grids w55z-grids 'map-width 200.0 'map-height 200.0
               'minerals 200 'gas 100 'supply-used 90 'supply-cap 120
               'base-x 52.0 'base-y 32.0 'natural-x 32.0 'natural-y 32.0 'enemy-x 160.0 'enemy-y 160.0
               'mineral-patches w55z-mps
               'ally-buildings (list (hash 'id 92301 'type 'hatchery 'x 52.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0 'buffs '())
                                     (hash 'id 92302 'type 'hatchery 'x 32.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0 'buffs '(inject-larva))
                                     (hash 'id 92303 'type 'spawning-pool 'x 36.0 'y 36.0 'hp 1000 'max-hp 1000 'build-progress 1.0))
               'ally-units (list (hash 'id 92401 'type 'queen 'x q1-x 'y 32.0 'hp 175 'max-hp 175 'energy 35.0
                                       'order-ability-id (if q1-walking? 251 0)
                                       'order-target-id (if q1-walking? 92301 0))
                                 (hash 'id 92402 'type 'queen 'x 30.0 'y 32.0 'hp 175 'max-hp 175 'energy 35.0)))))
      (define fp-r (hash-ref r 'fairplay-step-result))
      (for ([c (in-list (fairplay-step-result-wire-unit-commands fp-r))])
        (when (and (= (fairplay-unit-cmd-ability-id c) 251)
                   (= (fairplay-unit-cmd-target-unit-tag c) 92301))
          (set! inj-cmds-w55 (add1 inj-cmds-w55))
          (set! q1-walking? #t))))
    (check-equal? inj-cmds-w55 1
                  (format "W55-P1-5A: Distant 20t assist Queen en-route across 128f walk must emit exactly 1 inject (251) with 0 dup jitter (got ~a)"
                          inj-cmds-w55)))

  (test-case "Warp delay affects travel without overriding safety or fixation"
    (define (rank type distance #:powered? [powered? #t] #:progress [progress 1.0]
                  #:safe? [safe? #t] #:visible? [visible? #t] #:breach? [breach? #f]
                  #:forward? [forward? #f] #:front [front 12.0] #:prism? [prism? #f]
                  #:home [home 12.0])
      (define building
        (hash 'id 71 'type type 'x (+ 40.0 distance) 'y 40.0
              'powered? powered? 'build-progress progress))
      (define fp (build-frame-perception 6000 '() (list building) '() '() #:race 'Protoss))
      (score-warp-reinforcement
       fp 40.0 40.0 (lambda (b) (>= (hash-ref b 'build-progress) 1.0))
       home 18.0 front #:breach? breach? #:forward? forward?
       #:safe? safe? #:on-camera? visible? #:prism? prism?
       #:outer? (and forward? (not prism?)) #:proxy-penalty 0.0))
    (define slow (rank 'gateway 4.0))
    (define fast (rank 'warp-gate 6.5))
    (check-true (< fast slow))
    (check-equal? (rank 'warp-gate 6.6) slow)
    (check-equal? (rank 'warp-gate 4.0 #:powered? #f) slow)
    (check-equal? (rank 'warp-gate 4.0 #:progress 0.6) slow)
    (check-equal? (rank 'nexus 7.0) fast)
    (check-equal? (rank 'nexus 7.1) slow)
    (check-true (< slow (rank 'nexus 6.0 #:visible? #f)))
    (check-true (< (rank 'gateway 4.0 #:breach? #t)
                   (rank 'nexus 6.0 #:breach? #t #:safe? #f)))
    (define contested-home (rank 'nexus 6.0 #:breach? #t #:safe? #f))
    (check-true (< contested-home (rank 'gateway 4.0 #:breach? #t #:home 37.0)))
    (check-true (< (rank 'warp-gate 4.0 #:breach? #t #:home 37.0) contested-home))
    (check-true (< (rank 'gateway 4.0 #:forward? #t #:prism? #t)
                   (rank 'nexus 6.0 #:forward? #t)))
    (check-true (< (rank 'gateway 4.0 #:front 1.0)
                   (rank 'warp-gate 4.0 #:front 50.0))))

  (test-case "A fast warp under a working Cannon can reinforce against Zerglings"
    (define (scene #:power [power #t] #:progress [progress 1.0] #:enemy [extra '()])
      (build-frame-perception
       7308 '()
       (list (hash 'id 1 'type 'nexus 'x 40.0 'y 36.0 'build-progress 1.0)
             (hash 'id 2 'type 'photon-cannon 'x 40.0 'y 40.0
                   'powered? power 'build-progress progress))
       (cons (hash 'id 3 'type 'zergling 'x 39.0 'y 40.0) extra) '() #:race 'Protoss))
    (define (ready? b) (= (hash-ref b 'build-progress) 1.0))
    (define (covered fp) (cannon-covered-warp? fp 47.0 40.0 ready?))
    (define fp (scene))
    (check-true (fast-home-warp? fp 40.0 42.0 6.0 ready?))
    (check-false (fast-home-warp? fp 40.0 44.0 8.0 ready?))
    (check-true (covered fp))
    (check-false (cannon-covered-warp? fp 47.1 40.0 ready?))
    (check-false (covered (scene #:power #f)))
    (check-false (covered (scene #:progress 0.8)))
    (check-false (covered (scene #:enemy (list (hash 'id 4 'type 'roach 'x 42.0 'y 40.0))))))

  (test-case "W56-P1-4 (a): Forward Phasing Warp Prism & outer Pylon (>22t) trigger >=16f camera jump + 4f fixation and warp forward (0 FP-7/FP-8 violations)"
    (define w56-grids
      (hash 'width 200 'height 200
            'pathing-ref (lambda (_x _y) 1)
            'placement-ref (lambda (_x _y) 1)
            'creep-ref (lambda (_x _y) 0)
            'visibility-ref (lambda (_x _y) 2)))
    (define w56-mps
      (for/list ([i (in-range 8)])
        (hash 'id (+ 95000 i) 'type 'mineral-field 'x (+ 26.0 (* 0.8 i)) 'y 32.0 'minerals 1500 'mineral-contents 1500)))
    (define w56-probes
      (for/list ([i (in-range 16)])
        (hash 'id (+ 95100 i) 'type 'probe 'x (+ 28.0 (* 0.25 i)) 'y 31.0 'hp 20 'max-hp 20 'shield 20 'max-shield 20
              'order-ability-id 3666 'order-target-id (+ 95000 (modulo i 8)))))
    (define w56-fwd-stalkers
      (for/list ([i (in-range 6)])
        (hash 'id (+ 95200 i) 'type 'stalker 'x (+ 104.0 (* 0.8 i)) 'y 105.0 'hp 80 'max-hp 80 'shield 80 'max-shield 80)))
    (define (w56-warp-aid? aid)
      (and (memv aid '(1413 1414 1416 1417 1418 1419)) #t))
    (define (mk-w56-base-bldgs extra-bldgs [wg-cd 0.0])
      (append
       (list (hash 'id 95301 'type 'nexus 'x 32.0 'y 32.0 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0 'energy 20.0)
             (hash 'id 95302 'type 'nexus 'x 60.0 'y 32.0 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0 'energy 20.0)
             (hash 'id 95303 'type 'pylon 'x 40.0 'y 36.0 'hp 200 'max-hp 200 'shield 200 'max-shield 200 'build-progress 1.0)
             (hash 'id 95304 'type 'cybernetics-core 'x 37.0 'y 38.0 'hp 550 'max-hp 550 'shield 550 'max-shield 550 'build-progress 1.0)
             (hash 'id 95311 'type 'warp-gate 'x 42.0 'y 38.0 'hp 500 'max-hp 500 'shield 500 'max-shield 500 'build-progress 1.0 'powered? #t 'cooldown wg-cd)
             (hash 'id 95312 'type 'warp-gate 'x 44.0 'y 36.0 'hp 500 'max-hp 500 'shield 500 'max-shield 500 'build-progress 1.0 'powered? #t 'cooldown wg-cd)
             (hash 'id 95313 'type 'warp-gate 'x 42.0 'y 34.0 'hp 500 'max-hp 500 'shield 500 'max-shield 500 'build-progress 1.0 'powered? #t 'cooldown wg-cd)
             (hash 'id 95314 'type 'warp-gate 'x 40.0 'y 32.0 'hp 500 'max-hp 500 'shield 500 'max-shield 500 'build-progress 1.0 'powered? #t 'cooldown wg-cd))
       extra-bldgs))

    (define (reinforcements outer-x #:enemies [enemies '()] #:effects [effects '()]
                            #:until [until 6517])
      (define rt (make-live-bot-runtime #:race 'Protoss))
      (define outer (hash 'id 95390 'type 'pylon 'x outer-x 'y 32.0 'hp 200 'shield 200
                          'max-hp 200 'max-shield 200 'build-progress 1.0))
      (define (observe frame cd)
        (step-live-bot-runtime!
         rt (hash 'frame frame 'race 'Protoss 'enemy-race 'Protoss
                  'map-grids w56-grids 'map-width 200.0 'map-height 200.0
                  'minerals 900 'gas 400 'supply-used 60 'supply-cap 110
                  'researched-upgrades '(warp-gate-research)
                  'base-x 32.0 'base-y 32.0 'natural-x 60.0 'natural-y 32.0
                  'enemy-x 160.0 'enemy-y 160.0 'mineral-patches w56-mps
                  'power-sources (list (hash 'tag 95303 'type 'pylon 'x 40.0 'y 36.0 'radius 6.5)
                                       (hash-set* outer 'tag 95390 'radius 6.5))
                  'ally-buildings (mk-w56-base-bldgs (list outer) cd)
                  'ally-units (append w56-probes
                                      (for/list ([u (in-list w56-fwd-stalkers)])
                                        (hash-set* u 'x 60.0 'y 31.0)))
                  'enemy-units enemies 'effects effects)))
      (void (observe 6460 10.0))
      (reset-human-attention-controller! (rt-attention-controller rt)
                                         #:initial-cam-x 40.0 #:initial-cam-y 36.0)
      (define targets
        (for*/list ([frame (in-range 6500 until)]
                    [c (in-list (fairplay-step-result-wire-unit-commands
                                 (hash-ref (observe frame 0.0) 'fairplay-step-result)))]
                    #:when (w56-warp-aid? (fairplay-unit-cmd-ability-id c)))
          (cons (fairplay-unit-cmd-target-x c) (fairplay-unit-cmd-target-y c))))
      targets)

    ;; Reinforce the same natural with a Pylon just outside or inside
    ;; Nexus support. The rear Pylon is powered by the four Warp Gates.
    (for ([outer-x '(68.0 66.0)])
      (define targets (reinforcements outer-x))
      (check-true (pair? targets) (format "No reinforcement with Pylon at x=~a" outer-x))
      (for ([pt (in-list targets)])
        (define-values (x y) (if (= outer-x 68.0) (values 40.0 36.0) (values outer-x 32.0)))
        (check-true (<= (fairplay-dist2d (car pt) (cdr pt) x y) 6.5)
                    (format "Unexpected target ~a with outer Pylon at ~a" pt outer-x))))

    ;; The outer Pylon is fast. A deployment circle there must move the
    ;; actual wire targets, even if the Liberator itself is out of sight.
    (define (outer-distance pt)
      (fairplay-dist2d (car pt) (cdr pt) 66.0 32.0))
    (for ([eid '(8 9)])
      (define zone (hash 'effect-id eid 'alliance 4 'x 66.0 'y 32.0 'radius 5.0))
      (define clear (reinforcements 66.0 #:effects (list zone)))
      (check-true (pair? clear))
      (check-true (andmap (lambda (pt) (< 5.65 (outer-distance pt) 6.5)) clear))
      (define friendly (reinforcements 66.0 #:effects (list (hash-set zone 'alliance 1))))
      (check-true (pair? friendly))
      (check-true (andmap (lambda (pt) (< (outer-distance pt) 5.0)) friendly)))
    ;; A Banshee covers the entire forward field. Leave time for the
    ;; camera to return to the rear Pylon and actually issue a warp.
    (for ([kind '(banshee tempest viking liberator)])
      (define enemy (hash 'id 23456 'type kind 'x 66.0 'y 32.0 'hp 100 'max-hp 100
                          'flying? #t 'is-flying #t))
      (define ground-fire? (memq kind '(banshee tempest)))
      (define pts (reinforcements 66.0 #:enemies (list enemy)
                                  #:until (if ground-fire? 6601 6517)))
      (check-true (pair? pts) (format "No reinforcement against ~a" kind))
      (for ([pt (in-list pts)])
        (check-true (<= (if ground-fire?
                            (fairplay-dist2d (car pt) (cdr pt) 40.0 36.0)
                            (outer-distance pt))
                        6.5) (format "Unexpected warp against ~a at ~a" kind pt))))

    ;; (1) Live safe Phasing Warp Prism at (98, 102) off-screen while Main Pylon (40, 36) is ON-SCREEN:
    ;;     Must bid >=16f-dwell 'warp-in-forward camera jump to Prism, wait 4f fixation, then warp at Prism!
    (define rt-prism (make-live-bot-runtime #:race 'Protoss))
    (define prism-unit
      (hash 'id 95401 'type 'warp-prism-phasing 'x 98.0 'y 102.0 'hp 80 'max-hp 80 'shield 100 'max-shield 100 'is-flying #t 'radius 3.75))
    (define prism-ps
      (list (hash 'tag 95303 'id 95303 'type 'pylon 'x 40.0 'y 36.0 'radius 6.5)
            (hash 'tag 95401 'id 95401 'type 'warp-prism-phasing 'x 98.0 'y 102.0 'radius 3.75)))
    ;; Warmup at f=5960 then place camera in Main (32, 32) as after a routine Main macro glance
    (void (step-live-bot-runtime!
           rt-prism
           (hash 'frame 5960 'race 'Protoss 'enemy-race 'Terran
                 'map-grids w56-grids 'map-width 200.0 'map-height 200.0
                 'minerals 900 'gas 400 'supply-used 60 'supply-cap 110
                 'researched-upgrades '(warp-gate-research)
                 'base-x 32.0 'base-y 32.0 'natural-x 60.0 'natural-y 32.0 'enemy-x 160.0 'enemy-y 160.0
                 'mineral-patches w56-mps
                 'power-sources prism-ps
                 'ally-buildings (mk-w56-base-bldgs '() 10.0)
                 'ally-units (append w56-probes w56-fwd-stalkers (list prism-unit))
                 'enemy-units '())))
    (reset-human-attention-controller! (rt-attention-controller rt-prism) #:initial-cam-x 32.0 #:initial-cam-y 32.0)
    (define prism-pairs '())
    (define prism-jump-f #f)
    (define prism-jump-dwell #f)
    (define prism-jump-reg #f)
    (define prism-warp-during-fix 0)
    (define prism-warp-cmds '())
    (for ([f (in-list '(6000 6001 6002 6003 6004 6005 6006 6008 6012 6016))])
      (define obs-p
        (hash 'frame f 'race 'Protoss 'enemy-race 'Terran
              'map-grids w56-grids 'map-width 200.0 'map-height 200.0
              'minerals 900 'gas 400 'supply-used 60 'supply-cap 110
              'researched-upgrades '(warp-gate-research)
              'base-x 32.0 'base-y 32.0 'natural-x 60.0 'natural-y 32.0 'enemy-x 160.0 'enemy-y 160.0
              'mineral-patches w56-mps
              'power-sources prism-ps
              'ally-buildings (mk-w56-base-bldgs '() (if (pair? prism-warp-cmds) 20.0 0.0))
              'ally-units (append w56-probes w56-fwd-stalkers (list prism-unit))
              'enemy-units '()))
      (define r (step-live-bot-runtime! rt-prism obs-p))
      (define fp-r (hash-ref r 'fairplay-step-result))
      (define fb (fairplay-step-result-feedback fp-r))
      (set! prism-pairs (cons (cons f fp-r) prism-pairs))
      (define cm (fairplay-step-result-wire-camera-action fp-r))
      (when (and (not prism-jump-f)
                 (fairplay-camera-move? cm)
                 (<= (fairplay-dist2d (fairplay-camera-move-cam-x cm) (fairplay-camera-move-cam-y cm) 98.0 102.0) 4.0))
        (set! prism-jump-f f)
        (set! prism-jump-dwell (attention-feedback-dwell-remaining-loops fb))
        (set! prism-jump-reg (attention-feedback-focused-region-id fb)))
      (for ([c (in-list (fairplay-step-result-wire-unit-commands fp-r))]
            #:when (w56-warp-aid? (fairplay-unit-cmd-ability-id c)))
        (when (and prism-jump-f (< (- f prism-jump-f) 4))
          (set! prism-warp-during-fix (add1 prism-warp-during-fix)))
        (set! prism-warp-cmds (cons (list f (fairplay-unit-cmd-target-x c) (fairplay-unit-cmd-target-y c)) prism-warp-cmds))))
    (check-true (integer? prism-jump-f)
                "W56-P1-4: Camera must jump to off-screen safe Phasing Warp Prism at (98, 102)")
    (check-equal? prism-jump-reg 'warp-in-forward
                  "W56-P1-4: Forward Warp Prism camera glance must bid 'warp-in-forward")
    (check-true (and (integer? prism-jump-dwell) (>= prism-jump-dwell 16))
                (format "W56-P1-4: Forward warp-in camera jump must enforce >=16f dwell (got ~a)" prism-jump-dwell))
    (check-equal? prism-warp-during-fix 0
                  "W56-P1-4: Zero warp-in commands allowed during 4f post-jump fixation window")
    (check-true (>= (length prism-warp-cmds) 2)
                (format "W56-P1-4: Expected >=2 batched Warp-Ins after 4f fixation at Prism (got ~a)" (length prism-warp-cmds)))
    (for ([wc (in-list prism-warp-cmds)])
      (check-true (>= (- (first wc) prism-jump-f) 4)
                  "W56-P1-4: Warp-In must fire only after >=4f fixation")
      (check-true (<= (fairplay-dist2d (second wc) (third wc) 98.0 102.0) 4.5)
                  (format "W56-P1-4: Warp-In target (~a, ~a) must land inside Phasing Warp Prism (98, 102) field, not Main"
                          (second wc) (third wc)))
      (check-true (> (fairplay-dist2d (second wc) (third wc) 32.0 32.0) 22.0)
                  "W56-P1-4: Forward Prism Warp-In must be >22t from Main TH"))
    (define aud-prism
      (audit-event-trace-fairplay
       (controller-step-results->trace-events (reverse prism-pairs) #:initial-cam-xy '(32.0 . 32.0))
       6020 #:initial-cam-xy '(32.0 . 32.0) #:strict-bot? #t))
    (define m-prism (hash-ref aud-prism 'metrics))
    (check-equal? (hash-ref m-prism 'short_dwell_violations) 0 "W56-P1-4 Prism: 0 FP-7 short dwell violations")
    (check-equal? (hash-ref m-prism 'fixation_lock_violations) 0 "W56-P1-4 Prism: 0 fixation lock violations")
    (check-equal? (hash-ref m-prism 'offscreen_viewport_violations) 0 "W56-P1-4 Prism: 0 FP-8 off-screen violations")
    (check-equal? (hash-ref m-prism 'drill_stack_violations) 0 "W56-P1-4 Prism: 0 FP-4 drill stack violations")

    ;; (2) No Prism -- Safe forward outer Pylon at (92, 60) (>22t from Main) vs on-screen Main Pylon (40, 36):
    ;;     Must jump cleanly to forward outer Pylon (>=16f dwell), wait 4f fixation, and warp there instead of Main!
    (define rt-fwdp (make-live-bot-runtime #:race 'Protoss))
    (define fwd-pylon-b (hash 'id 95390 'type 'pylon 'x 92.0 'y 60.0 'hp 200 'max-hp 200 'shield 200 'max-shield 200 'build-progress 1.0))
    (define fwdp-ps
      (list (hash 'tag 95303 'id 95303 'type 'pylon 'x 40.0 'y 36.0 'radius 6.5)
            (hash 'tag 95390 'id 95390 'type 'pylon 'x 92.0 'y 60.0 'radius 6.5)))
    (void (step-live-bot-runtime!
           rt-fwdp
           (hash 'frame 6460 'race 'Protoss 'enemy-race 'Terran
                 'map-grids w56-grids 'map-width 200.0 'map-height 200.0
                 'minerals 900 'gas 400 'supply-used 60 'supply-cap 110
                 'researched-upgrades '(warp-gate-research)
                 'base-x 32.0 'base-y 32.0 'natural-x 60.0 'natural-y 32.0 'enemy-x 160.0 'enemy-y 160.0
                 'mineral-patches w56-mps
                 'power-sources fwdp-ps
                 'ally-buildings (mk-w56-base-bldgs (list fwd-pylon-b) 10.0)
                 'ally-units (append w56-probes w56-fwd-stalkers)
                 'enemy-units '())))
    (reset-human-attention-controller! (rt-attention-controller rt-fwdp) #:initial-cam-x 32.0 #:initial-cam-y 32.0)
    (define fwdp-pairs '())
    (define fwdp-jump-f #f)
    (define fwdp-jump-dwell #f)
    (define fwdp-warp-cmds '())
    (for ([f (in-list '(6500 6501 6502 6503 6504 6505 6506 6508 6512))])
      (define obs-fp
        (hash 'frame f 'race 'Protoss 'enemy-race 'Terran
              'map-grids w56-grids 'map-width 200.0 'map-height 200.0
              'minerals 900 'gas 400 'supply-used 60 'supply-cap 110
              'researched-upgrades '(warp-gate-research)
              'base-x 32.0 'base-y 32.0 'natural-x 60.0 'natural-y 32.0 'enemy-x 160.0 'enemy-y 160.0
              'mineral-patches w56-mps
              'power-sources fwdp-ps
              'ally-buildings (mk-w56-base-bldgs (list fwd-pylon-b) (if (pair? fwdp-warp-cmds) 20.0 0.0))
              'ally-units (append w56-probes w56-fwd-stalkers)
              'enemy-units '()))
      (define r (step-live-bot-runtime! rt-fwdp obs-fp))
      (define fp-r (hash-ref r 'fairplay-step-result))
      (define fb (fairplay-step-result-feedback fp-r))
      (set! fwdp-pairs (cons (cons f fp-r) fwdp-pairs))
      (define cm (fairplay-step-result-wire-camera-action fp-r))
      (when (and (not fwdp-jump-f)
                 (fairplay-camera-move? cm)
                 (<= (fairplay-dist2d (fairplay-camera-move-cam-x cm) (fairplay-camera-move-cam-y cm) 92.0 60.0) 4.0))
        (set! fwdp-jump-f f)
        (set! fwdp-jump-dwell (attention-feedback-dwell-remaining-loops fb)))
      (for ([c (in-list (fairplay-step-result-wire-unit-commands fp-r))]
            #:when (w56-warp-aid? (fairplay-unit-cmd-ability-id c)))
        (set! fwdp-warp-cmds (cons (list f (fairplay-unit-cmd-target-x c) (fairplay-unit-cmd-target-y c)) fwdp-warp-cmds))))
    (check-true (integer? fwdp-jump-f)
                "W56-P1-4: Camera must jump to off-screen forward outer Pylon at (92, 60)")
    (check-true (and (integer? fwdp-jump-dwell) (>= fwdp-jump-dwell 16))
                (format "W56-P1-4: Forward Pylon camera jump must enforce >=16f dwell (got ~a)" fwdp-jump-dwell))
    (check-true (>= (length fwdp-warp-cmds) 2)
                (format "W56-P1-4: Expected >=2 Warp-Ins at forward outer Pylon (got ~a)" (length fwdp-warp-cmds)))
    (for ([wc (in-list fwdp-warp-cmds)])
      (check-true (>= (- (first wc) fwdp-jump-f) 4)
                  "W56-P1-4: Forward Pylon Warp-In must wait >=4f fixation")
      (check-true (<= (fairplay-dist2d (second wc) (third wc) 92.0 60.0) 6.5)
                  (format "W56-P1-4: Warp-In (~a, ~a) must land at forward outer Pylon (92, 60), not Main"
                          (second wc) (third wc))))
    (define aud-fwdp
      (audit-event-trace-fairplay
       (controller-step-results->trace-events (reverse fwdp-pairs) #:initial-cam-xy '(32.0 . 32.0))
       6516 #:initial-cam-xy '(32.0 . 32.0) #:strict-bot? #t))
    (define m-fwdp (hash-ref aud-fwdp 'metrics))
    (check-equal? (hash-ref m-fwdp 'short_dwell_violations) 0 "W56-P1-4 FwdPylon: 0 FP-7 short dwell violations")
    (check-equal? (hash-ref m-fwdp 'fixation_lock_violations) 0 "W56-P1-4 FwdPylon: 0 fixation lock violations")
    (check-equal? (hash-ref m-fwdp 'offscreen_viewport_violations) 0 "W56-P1-4 FwdPylon: 0 FP-8 off-screen violations")

    ;; (3a) Unsafe AA-trapped Phasing Prism at (102, 102) with enemy Missile Turret (108, 102):
    ;;      Even while camera inspects/rescues the Prism on-screen, ZERO Warp-Ins may land under enemy AA!
    (define rt-aa (make-live-bot-runtime #:race 'Protoss))
    (define aa-prism (hash 'id 95411 'type 'warp-prism-phasing 'x 102.0 'y 102.0 'hp 80 'max-hp 80 'shield 100 'max-shield 100 'is-flying #t 'radius 3.75))
    (define safe-fwd-pylon (hash 'id 95395 'type 'pylon 'x 76.0 'y 60.0 'hp 200 'max-hp 200 'shield 200 'max-shield 200 'build-progress 1.0))
    (define enemy-aa-turret
      (list (hash 'id 95801 'type 'missile-turret 'x 108.0 'y 102.0 'hp 250 'max-hp 250 'build-progress 1.0)))
    (define aa-ps
      (list (hash 'tag 95303 'id 95303 'type 'pylon 'x 40.0 'y 36.0 'radius 6.5)
            (hash 'tag 95395 'id 95395 'type 'pylon 'x 76.0 'y 60.0 'radius 6.5)
            (hash 'tag 95411 'id 95411 'type 'warp-prism-phasing 'x 102.0 'y 102.0 'radius 3.75)))
    (void (step-live-bot-runtime!
           rt-aa
           (hash 'frame 6960 'race 'Protoss 'enemy-race 'Terran
                 'map-grids w56-grids 'map-width 200.0 'map-height 200.0
                 'minerals 900 'gas 400 'supply-used 60 'supply-cap 110
                 'researched-upgrades '(warp-gate-research)
                 'base-x 32.0 'base-y 32.0 'natural-x 60.0 'natural-y 32.0 'enemy-x 160.0 'enemy-y 160.0
                 'mineral-patches w56-mps
                 'power-sources aa-ps
                 'ally-buildings (mk-w56-base-bldgs (list safe-fwd-pylon) 10.0)
                 'ally-units (append w56-probes
                                     (list (hash 'id 95290 'type 'stalker 'x 74.0 'y 62.0 'hp 80 'max-hp 80 'shield 80 'max-shield 80)
                                           (hash 'id 95291 'type 'stalker 'x 75.0 'y 62.0 'hp 80 'max-hp 80 'shield 80 'max-shield 80)
                                           aa-prism))
                 'enemy-buildings enemy-aa-turret
                 'enemy-units '())))
    (reset-human-attention-controller! (rt-attention-controller rt-aa) #:initial-cam-x 102.0 #:initial-cam-y 102.0)
    (define aa-prism-warps 0)
    (for ([f (in-list '(7000 7004 7008))])
      (define r
        (step-live-bot-runtime!
         rt-aa
         (hash 'frame f 'race 'Protoss 'enemy-race 'Terran
               'map-grids w56-grids 'map-width 200.0 'map-height 200.0
               'minerals 900 'gas 400 'supply-used 60 'supply-cap 110
               'researched-upgrades '(warp-gate-research)
               'base-x 32.0 'base-y 32.0 'natural-x 60.0 'natural-y 32.0 'enemy-x 160.0 'enemy-y 160.0
               'mineral-patches w56-mps
               'power-sources aa-ps
               'ally-buildings (mk-w56-base-bldgs (list safe-fwd-pylon) 0.0)
               'ally-units (append w56-probes
                                   (list (hash 'id 95290 'type 'stalker 'x 74.0 'y 62.0 'hp 80 'max-hp 80 'shield 80 'max-shield 80)
                                         (hash 'id 95291 'type 'stalker 'x 75.0 'y 62.0 'hp 80 'max-hp 80 'shield 80 'max-shield 80)
                                         aa-prism))
               'enemy-buildings enemy-aa-turret
               'enemy-units '())))
      (for ([c (in-list (fairplay-step-result-wire-unit-commands (hash-ref r 'fairplay-step-result)))]
            #:when (w56-warp-aid? (fairplay-unit-cmd-ability-id c)))
        (when (<= (fairplay-dist2d (fairplay-unit-cmd-target-x c) (fairplay-unit-cmd-target-y c) 102.0 102.0) 10.0)
          (set! aa-prism-warps (add1 aa-prism-warps)))))
    (check-equal? aa-prism-warps 0
                  "W56-P1-4: Must emit ZERO Warp-Ins on AA-trapped Prism (102, 102) even while on-screen")

    ;; (3b) Forward Pylon at (102, 102) camped by enemy Sieged Tank (108, 102) + Zealots (103, 102)
    ;;      is skipped in favor of safe forward outer Pylon at (76, 60)!
    (define rt-tank (make-live-bot-runtime #:race 'Protoss))
    (define camped-pylon (hash 'id 95396 'type 'pylon 'x 102.0 'y 102.0 'hp 200 'max-hp 200 'shield 200 'max-shield 200 'build-progress 1.0))
    (define camp-enemies
      (list (hash 'id 95805 'type 'siege-tank-sieged 'x 108.0 'y 102.0 'hp 175 'max-hp 175 'sieged #t)
            (hash 'id 95806 'type 'zealot 'x 103.0 'y 102.0 'hp 100 'max-hp 100 'shield 50 'max-shield 50)))
    (define tank-ps
      (list (hash 'tag 95303 'id 95303 'type 'pylon 'x 40.0 'y 36.0 'radius 6.5)
            (hash 'tag 95395 'id 95395 'type 'pylon 'x 76.0 'y 60.0 'radius 6.5)
            (hash 'tag 95396 'id 95396 'type 'pylon 'x 102.0 'y 102.0 'radius 6.5)))
    (void (step-live-bot-runtime!
           rt-tank
           (hash 'frame 7460 'race 'Protoss 'enemy-race 'Terran
                 'map-grids w56-grids 'map-width 200.0 'map-height 200.0
                 'minerals 900 'gas 400 'supply-used 60 'supply-cap 110
                 'researched-upgrades '(warp-gate-research)
                 'base-x 32.0 'base-y 32.0 'natural-x 60.0 'natural-y 32.0 'enemy-x 160.0 'enemy-y 160.0
                 'mineral-patches w56-mps
                 'power-sources tank-ps
                 'ally-buildings (mk-w56-base-bldgs (list safe-fwd-pylon camped-pylon) 10.0)
                 'ally-units (append w56-probes
                                     (list (hash 'id 95292 'type 'stalker 'x 74.0 'y 62.0 'hp 80 'max-hp 80 'shield 80 'max-shield 80)
                                           (hash 'id 95293 'type 'stalker 'x 75.0 'y 62.0 'hp 80 'max-hp 80 'shield 80 'max-shield 80)))
                 'enemy-units camp-enemies)))
    (reset-human-attention-controller! (rt-attention-controller rt-tank) #:initial-cam-x 32.0 #:initial-cam-y 32.0)
    (define tank-warp-cmds '())
    (for ([f (in-list '(7500 7504 7508))])
      (define r
        (step-live-bot-runtime!
         rt-tank
         (hash 'frame f 'race 'Protoss 'enemy-race 'Terran
               'map-grids w56-grids 'map-width 200.0 'map-height 200.0
               'minerals 900 'gas 400 'supply-used 60 'supply-cap 110
               'researched-upgrades '(warp-gate-research)
               'base-x 32.0 'base-y 32.0 'natural-x 60.0 'natural-y 32.0 'enemy-x 160.0 'enemy-y 160.0
               'mineral-patches w56-mps
               'power-sources tank-ps
               'ally-buildings (mk-w56-base-bldgs (list safe-fwd-pylon camped-pylon) (if (pair? tank-warp-cmds) 20.0 0.0))
               'ally-units (append w56-probes
                                   (list (hash 'id 95292 'type 'stalker 'x 74.0 'y 62.0 'hp 80 'max-hp 80 'shield 80 'max-shield 80)
                                         (hash 'id 95293 'type 'stalker 'x 75.0 'y 62.0 'hp 80 'max-hp 80 'shield 80 'max-shield 80)))
               'enemy-units camp-enemies)))
      (for ([c (in-list (fairplay-step-result-wire-unit-commands (hash-ref r 'fairplay-step-result)))]
            #:when (w56-warp-aid? (fairplay-unit-cmd-ability-id c)))
        (set! tank-warp-cmds (cons (cons (fairplay-unit-cmd-target-x c) (fairplay-unit-cmd-target-y c)) tank-warp-cmds))))
    (check-true (>= (length tank-warp-cmds) 2)
                "W56-P1-4: Must warp cleanly at safe forward Pylon (76, 60) when closer Pylon is Tank/melee-camped")
    (for ([pt (in-list tank-warp-cmds)])
      (check-true (<= (fairplay-dist2d (car pt) (cdr pt) 76.0 60.0) 6.5)
                  (format "W56-P1-4: Warp-In (~a, ~a) must skip Tank/melee-camped Pylon (102, 102) and land at safe forward Pylon (76, 60)"
                          (car pt) (cdr pt)))))

  (test-case "W56-P1-4 (b): Acute Main breach (<=14t) reinforces Main Pylon immediately instead of distant forward Prism"
    (define w56b-grids
      (hash 'width 200 'height 200
            'pathing-ref (lambda (_x _y) 1)
            'placement-ref (lambda (_x _y) 1)
            'creep-ref (lambda (_x _y) 0)
            'visibility-ref (lambda (_x _y) 2)))
    (define w56b-mps
      (for/list ([i (in-range 8)])
        (hash 'id (+ 95500 i) 'type 'mineral-field 'x (+ 26.0 (* 0.8 i)) 'y 32.0 'minerals 1500 'mineral-contents 1500)))
    (define w56b-probes
      (for/list ([i (in-range 16)])
        (hash 'id (+ 95600 i) 'type 'probe 'x (+ 28.0 (* 0.25 i)) 'y 31.0 'hp 20 'max-hp 20 'shield 20 'max-shield 20
              'order-ability-id 3666 'order-target-id (+ 95500 (modulo i 8)))))
    (define w56b-fwd-stalkers
      (for/list ([i (in-range 6)])
        (hash 'id (+ 95700 i) 'type 'stalker 'x (+ 104.0 (* 0.8 i)) 'y 105.0 'hp 80 'max-hp 80 'shield 80 'max-shield 80)))
    (define w56b-prism
      (hash 'id 95750 'type 'warp-prism-phasing 'x 98.0 'y 102.0 'hp 80 'max-hp 80 'shield 100 'max-shield 100 'is-flying #t 'radius 3.75))
    (define w56b-breach-enemies
      (list (hash 'id 95901 'type 'zealot 'x 22.0 'y 30.0 'hp 100 'max-hp 100 'shield 50 'max-shield 50)
            (hash 'id 95902 'type 'zealot 'x 22.5 'y 31.0 'hp 100 'max-hp 100 'shield 50 'max-shield 50)
            (hash 'id 95903 'type 'zealot 'x 23.0 'y 29.5 'hp 100 'max-hp 100 'shield 50 'max-shield 50)))
    (define (mk-w56b-bldgs wg-cd)
      (list (hash 'id 95811 'type 'nexus 'x 32.0 'y 32.0 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0 'energy 20.0)
            (hash 'id 95812 'type 'nexus 'x 60.0 'y 32.0 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0 'energy 20.0)
            ;; A closer Pylon without a supporting Warp Gate or Nexus.
            (hash 'id 95815 'type 'pylon 'x 37.0 'y 26.0 'build-progress 1.0)
            (hash 'id 95813 'type 'pylon 'x 40.0 'y 36.0 'hp 200 'max-hp 200 'shield 200 'max-shield 200 'build-progress 1.0)
            (hash 'id 95814 'type 'cybernetics-core 'x 37.0 'y 38.0 'hp 550 'max-hp 550 'shield 550 'max-shield 550 'build-progress 1.0)
            (hash 'id 95821 'type 'warp-gate 'x 42.0 'y 38.0 'hp 500 'max-hp 500 'shield 500 'max-shield 500 'build-progress 1.0 'powered? #t 'cooldown wg-cd)
            (hash 'id 95822 'type 'warp-gate 'x 44.0 'y 36.0 'hp 500 'max-hp 500 'shield 500 'max-shield 500 'build-progress 1.0 'powered? #t 'cooldown wg-cd)
            (hash 'id 95823 'type 'warp-gate 'x 42.0 'y 34.0 'hp 500 'max-hp 500 'shield 500 'max-shield 500 'build-progress 1.0 'powered? #t 'cooldown wg-cd)
            (hash 'id 95824 'type 'warp-gate 'x 40.0 'y 32.0 'hp 500 'max-hp 500 'shield 500 'max-shield 500 'build-progress 1.0 'powered? #t 'cooldown wg-cd)))
    (define w56b-ps
      (list (hash 'tag 95815 'id 95815 'type 'pylon 'x 37.0 'y 26.0 'radius 6.5)
            (hash 'tag 95813 'id 95813 'type 'pylon 'x 40.0 'y 36.0 'radius 6.5)
            (hash 'tag 95750 'id 95750 'type 'warp-prism-phasing 'x 98.0 'y 102.0 'radius 3.75)))
    (define rt-breach (make-live-bot-runtime #:race 'Protoss))
    (void (step-live-bot-runtime!
           rt-breach
           (hash 'frame 5960 'race 'Protoss 'enemy-race 'Protoss
                 'map-grids w56b-grids 'map-width 200.0 'map-height 200.0
                 'minerals 900 'gas 400 'supply-used 60 'supply-cap 110
                 'researched-upgrades '(warp-gate-research)
                 'base-x 32.0 'base-y 32.0 'natural-x 60.0 'natural-y 32.0 'enemy-x 160.0 'enemy-y 160.0
                 'mineral-patches w56b-mps
                 'power-sources w56b-ps
                 'ally-buildings (mk-w56b-bldgs 10.0)
                 'ally-units (append w56b-probes w56b-fwd-stalkers (list w56b-prism))
                 'enemy-units '())))
    (reset-human-attention-controller! (rt-attention-controller rt-breach) #:initial-cam-x 32.0 #:initial-cam-y 32.0)
    (define r-b0
      (step-live-bot-runtime!
       rt-breach
       (hash 'frame 6000 'race 'Protoss 'enemy-race 'Protoss
             'map-grids w56b-grids 'map-width 200.0 'map-height 200.0
             'minerals 900 'gas 400 'supply-used 60 'supply-cap 110
             'researched-upgrades '(warp-gate-research)
             'base-x 32.0 'base-y 32.0 'natural-x 60.0 'natural-y 32.0 'enemy-x 160.0 'enemy-y 160.0
             'mineral-patches w56b-mps
             'power-sources w56b-ps
             'ally-buildings (mk-w56b-bldgs 0.0)
             'ally-units (append w56b-probes w56b-fwd-stalkers (list w56b-prism))
             'enemy-units w56b-breach-enemies)))
    (define fp-b0 (hash-ref r-b0 'fairplay-step-result))
    (define b0-warps
      (filter (lambda (c) (memv (fairplay-unit-cmd-ability-id c) '(1413 1414 1416 1417 1418 1419)))
              (fairplay-step-result-wire-unit-commands fp-b0)))
    (check-true (>= (length b0-warps) 2)
                (format "W56-P1-4 (b): Acute Main breach (<=14t) must reinforce Main immediately on tick 1 (got ~a warps)" (length b0-warps)))
    (for ([c (in-list b0-warps)])
      (check-true (<= (fairplay-dist2d (fairplay-unit-cmd-target-x c) (fairplay-unit-cmd-target-y c) 40.0 36.0) 6.5)
                  "With both Pylons visible, reinforce through the fast field")
      (check-true (<= (fairplay-dist2d (fairplay-unit-cmd-target-x c) (fairplay-unit-cmd-target-y c) 32.0 32.0) 22.0)
                  (format "W56-P1-4 (b): Acute Main breach warp (~a, ~a) must reinforce Main (<=22t), not distant Prism"
                          (fairplay-unit-cmd-target-x c) (fairplay-unit-cmd-target-y c))))
    (define aud-b0
      (audit-event-trace-fairplay
       (controller-step-results->trace-events (list (cons 6000 fp-b0)) #:initial-cam-xy '(32.0 . 32.0))
       6004 #:initial-cam-xy '(32.0 . 32.0) #:strict-bot? #t))
    (check-equal? (hash-ref (hash-ref aud-b0 'metrics) 'short_dwell_violations) 0
                  "W56-P1-4 (b): 0 FP-7 short dwell violations")
    (check-equal? (hash-ref (hash-ref aud-b0 'metrics) 'offscreen_viewport_violations) 0
                  "W56-P1-4 (b): 0 FP-8 off-screen violations"))

  ;; ===========================================================================
  ;; Wave 57 Phase 2 Lane 3:
  ;;   W57-P0-2 (Long-Range <=14.5t Worker Evac, Min Cohort 2, First-Death Trigger)
  ;;   W57-P0-3 (>=2:15 Pre-Spawn Proxy-Stall & Home-Invasion Bailout)
  ;;   W57-P1-5 (>=5.0x Overwhelming Army Endgame Sweep Override)
  ;; ===========================================================================
  (test-case "W57-P0-2: Tempest & Sieged Tank at 13.5t from 3-SCV outer base + first-worker-death trigger emit clean batched MOVE (16) evac (0 FP-4 / 0 FP-8)"
    (define w57-grids
      (hash 'width 200 'height 200
            'pathing-ref (lambda (_x _y) 1)
            'placement-ref (lambda (_x _y) 1)
            'creep-ref (lambda (_x _y) 0)
            'visibility-ref (lambda (_x _y) 2)))
    (define outer-3-scvs '(97101 97102 97103))
    (define outer-3-set (list->seteqv outer-3-scvs))
    (define (mk-w57-evac-obs f th2-type enemies scv-tags-now scv-ab #:dead-tags [dead-tags '()])
      (hash 'frame f 'race 'Terran 'enemy-race 'Protoss
            'minerals 200 'gas 100 'supply-used 70 'supply-cap 110
            'base-x 32.0 'base-y 32.0 'natural-x 60.0 'natural-y 32.0 'enemy-x 160.0 'enemy-y 160.0
            'map-grids w57-grids 'map-width 200.0 'map-height 200.0
            'dead-unit-tags dead-tags
            'mineral-patches (append
                              (for/list ([i (in-range 6)])
                                (hash 'id (+ 97201 i) 'type 'mineral-field 'x 25.0 'y (+ 29.0 (* 1.2 i)) 'mineral-contents 1500))
                              (for/list ([i (in-range 6)])
                                (hash 'id (+ 97251 i) 'type 'mineral-field 'x 99.0 'y (+ 29.0 (* 1.2 i)) 'mineral-contents 1500)))
            'ally-buildings (list (hash 'id 97001 'type 'orbital-command 'x 32.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0)
                                  (hash 'id 97002 'type th2-type 'x 92.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0))
            'ally-units (append
                         (for/list ([i (in-range 8)])
                           (hash 'id (+ 97020 i) 'type 'scv 'x 27.0 'y (+ 29.5 (* 0.8 i)) 'hp 45 'max-hp 45 'order-ability-id 3666))
                         (for/list ([t (in-list scv-tags-now)] [i (in-naturals)])
                           (hash 'id t 'type 'scv 'x 96.5 'y (+ 30.5 (* 0.8 i)) 'hp 45 'max-hp 45 'order-ability-id scv-ab)))
            'enemy-units enemies))

    ;; (a) Tempest at 13.5t (x=112.5 vs mineral centroid x=99.0) raiding a 3-SCV outer mineral line:
    ;;     Must trigger evac immediately (<=14.5t enter, min cohort 2), emit ONE batched MOVE (16)
    ;;     of all 3 SCVs toward safe Main (32,32), stay latched at 15.5t (<=17.0t), and clear >17.0t!
    (define rt-tmp (make-live-bot-runtime #:race 'Terran))
    (void (step-live-bot-runtime! rt-tmp (mk-w57-evac-obs 11960 'orbital-command '() outer-3-scvs 3666)))
    (define tmp-pairs '())
    (define tmp-evac-cmd #f)
    (define tempest-13.5t
      (list (hash 'id 97801 'type 'tempest 'x 112.5 'y 32.0 'hp 200 'max-hp 200 'shield 100 'max-shield 100 'flying? #t)))
    (for ([f (in-range 12000 12044 4)])
      (define r (step-live-bot-runtime! rt-tmp (mk-w57-evac-obs f 'orbital-command tempest-13.5t outer-3-scvs (if tmp-evac-cmd 16 3666))))
      (define fp-r (hash-ref r 'fairplay-step-result))
      (set! tmp-pairs (cons (cons f fp-r) tmp-pairs))
      (for ([cmd (in-list (fairplay-step-result-wire-unit-commands fp-r))])
        (define ss (filter (lambda (t) (set-member? outer-3-set t)) (fairplay-unit-cmd-unit-tags cmd)))
        (when (pair? ss)
          (check-not-equal? (fairplay-unit-cmd-ability-id cmd) 3666 "W57-P0-2: Must not send SCVs back to gather under Tempest at 13.5t")
          (when (= (fairplay-unit-cmd-ability-id cmd) 16)
            (check-equal? (length ss) 3 "W57-P0-2: 3-SCV outer mineral line evac MOVE (16) must be ONE batched cohort")
            (set! tmp-evac-cmd cmd)))))
    (check-true (and tmp-evac-cmd #t)
                "W57-P0-2: Tempest at 13.5t from 3-SCV outer mineral line must emit batched MOVE (16) evacuation")
    (check-true (< (fairplay-unit-cmd-target-x tmp-evac-cmd) 45.0)
                (format "W57-P0-2: Evacuated SCVs must target safe adjacent Main (32,32), got (~a,~a)"
                        (fairplay-unit-cmd-target-x tmp-evac-cmd) (fairplay-unit-cmd-target-y tmp-evac-cmd)))
    ;; Tempest drifts to 15.5t (x=114.5, still <=17.0t long-range clear radius): evac MUST stay latched!
    (define tempest-15.5t
      (list (hash 'id 97801 'type 'tempest 'x 114.5 'y 32.0 'hp 200 'max-hp 200 'shield 100 'max-shield 100 'flying? #t)))
    (for ([f (in-range 12044 12104 4)])
      (define r (step-live-bot-runtime! rt-tmp (mk-w57-evac-obs f 'orbital-command tempest-15.5t outer-3-scvs 16)))
      (set! tmp-pairs (cons (cons f (hash-ref r 'fairplay-step-result)) tmp-pairs)))
    (check-true (hash-has-key? (hash-ref (rt-l2-scratch rt-tmp) 'v2-raid-evac-state-ht) 97002)
                "W57-P0-2: Tempest at 15.5t (<=17.0t) must keep evac latched past 48f")
    ;; Tempest leaves to 19.0t (x=118.0, >17.0t): clears after 48f hysteresis!
    (define tempest-19.0t
      (list (hash 'id 97801 'type 'tempest 'x 118.0 'y 32.0 'hp 200 'max-hp 200 'shield 100 'max-shield 100 'flying? #t)))
    (for ([f (in-range 12104 12164 4)])
      (define r (step-live-bot-runtime! rt-tmp (mk-w57-evac-obs f 'orbital-command tempest-19.0t outer-3-scvs 0)))
      (set! tmp-pairs (cons (cons f (hash-ref r 'fairplay-step-result)) tmp-pairs)))
    (check-false (hash-has-key? (hash-ref (rt-l2-scratch rt-tmp) 'v2-raid-evac-state-ht) 97002)
                 "W57-P0-2: Tempest >17.0t away for >=48f must clear evac cleanly")
    (define aud-tmp
      (audit-event-trace-fairplay
       (controller-step-results->trace-events (reverse tmp-pairs) #:initial-cam-xy '(32.0 . 32.0))
       12164 #:initial-cam-xy '(32.0 . 32.0) #:worker-tags outer-3-set #:strict-bot? #t))
    (check-equal? (hash-ref (hash-ref aud-tmp 'metrics) 'drill_stack_violations) 0 "W57-P0-2 Tempest: 0 FP-4 drill stacks")
    (check-equal? (hash-ref (hash-ref aud-tmp 'metrics) 'offscreen_viewport_violations) 0 "W57-P0-2 Tempest: 0 FP-8 off-screen leaks")
    (check-equal? (hash-ref (hash-ref aud-tmp 'metrics) 'short_dwell_violations) 0 "W57-P0-2 Tempest: 0 FP-7 short dwell")

    ;; (b) Sieged Tank at 13.5t (x=112.5) shelling a 3-SCV outer Planetary Fortress at 4:00 (f=5376 >= 3:30):
    ;;     PF (6t range) is outranged by Sieged Tank (13t range), so evac MUST fire cleanly!
    (define rt-tk (make-live-bot-runtime #:race 'Terran))
    (void (step-live-bot-runtime! rt-tk (mk-w57-evac-obs 5340 'planetary-fortress '() outer-3-scvs 3666)))
    (define tk-evac-cmd #f)
    (define sieged-tank-13.5t
      (list (hash 'id 97810 'type 'siege-tank-sieged 'x 112.5 'y 32.0 'hp 175 'max-hp 175 'sieged #t)))
    (for ([f (in-range 5376 5424 4)])
      (define r (step-live-bot-runtime! rt-tk (mk-w57-evac-obs f 'planetary-fortress sieged-tank-13.5t outer-3-scvs (if tk-evac-cmd 16 3666))))
      (for ([cmd (in-list (fairplay-step-result-wire-unit-commands (hash-ref r 'fairplay-step-result)))])
        (define ss (filter (lambda (t) (set-member? outer-3-set t)) (fairplay-unit-cmd-unit-tags cmd)))
        (when (and (= (fairplay-unit-cmd-ability-id cmd) 16) (>= (length ss) 2))
          (set! tk-evac-cmd cmd))))
    (check-true (and tk-evac-cmd #t)
                "W57-P0-2: Sieged Tank at 13.5t shelling 3-SCV outer PF at 4:00 must emit batched MOVE (16) evacuation")

    ;; (c) First-worker-death immediate trigger: SCV 97103 dies within <=14.5t of mineral line while
    ;;     a standard Marine sits at 13.0t (outside <10t standard enter radius, <=16.0t death watch)
    ;;     with <1.0x local defense -> immediately evacuates remaining 2 SCVs as a batched MOVE (16)!
    (define rt-fd (make-live-bot-runtime #:race 'Terran))
    (void (step-live-bot-runtime! rt-fd (mk-w57-evac-obs 10000 'orbital-command '() outer-3-scvs 3666)))
    (define fd-pairs '())
    (define fd-evac-cmd #f)
    (define rem-2-scvs '(97101 97102))
    (define rem-2-set (list->seteqv rem-2-scvs))
    (define marine-13.0t
      (list (hash 'id 97820 'type 'marine 'x 112.0 'y 32.0 'hp 45 'max-hp 45)))
    (for ([f (in-range 10004 10048 4)])
      (define dtags (if (= f 10004) '(97103) '()))
      (define r (step-live-bot-runtime! rt-fd (mk-w57-evac-obs f 'orbital-command marine-13.0t rem-2-scvs (if fd-evac-cmd 16 3666) #:dead-tags dtags)))
      (define fp-r (hash-ref r 'fairplay-step-result))
      (set! fd-pairs (cons (cons f fp-r) fd-pairs))
      (for ([cmd (in-list (fairplay-step-result-wire-unit-commands fp-r))])
        (define ss (filter (lambda (t) (set-member? rem-2-set t)) (fairplay-unit-cmd-unit-tags cmd)))
        (when (and (= (fairplay-unit-cmd-ability-id cmd) 16) (= (length ss) 2))
          (set! fd-evac-cmd cmd))))
    (check-true (and fd-evac-cmd #t)
                "W57-P0-2: First worker death within <=14.5t with enemy combat <=16.0t & <1.0x defense must immediately evacuate remaining 2 SCVs")
    (define aud-fd
      (audit-event-trace-fairplay
       (controller-step-results->trace-events (reverse fd-pairs) #:initial-cam-xy '(32.0 . 32.0))
       10048 #:initial-cam-xy '(32.0 . 32.0) #:worker-tags rem-2-set #:strict-bot? #t))
    (check-equal? (hash-ref (hash-ref aud-fd 'metrics) 'drill_stack_violations) 0 "W57-P0-2 First-Death: 0 FP-4 drill stacks")
    (check-equal? (hash-ref (hash-ref aud-fd 'metrics) 'offscreen_viewport_violations) 0 "W57-P0-2 First-Death: 0 FP-8 off-screen leaks"))

  (test-case "W57-P0-3: >=2:15 pre-spawn proxy-stall bailout graduates unstarted proxy tech OR >=2 invading Reapers even when (not sig-unit-ever-spawned?) while preserving healthy active proxy"
    (define mps-w57p
      (for/list ([i (in-range 8)])
        (hash 'id (+ 97300 i) 'type 'mineral-field 'x (+ 26.0 (* 0.8 i)) 'y 32.0 'minerals 1500)))
    (define base-p-bldgs
      (list (hash 'id 97310 'type 'nexus 'x 37.0 'y 34.0 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0)
            (hash 'id 97311 'type 'pylon 'x 41.0 'y 44.0 'hp 200 'max-hp 200 'shield 200 'max-shield 200 'build-progress 1.0)
            (hash 'id 97312 'type 'gateway 'x 46.0 'y 42.0 'hp 500 'max-hp 500 'shield 500 'max-shield 500 'build-progress 1.0)
            (hash 'id 97313 'type 'cybernetics-core 'x 35.0 'y 45.0 'hp 550 'max-hp 550 'shield 550 'max-shield 550 'build-progress 1.0)))
    (define proxy-pylon-57
      (hash 'id 97317 'type 'pylon 'x 37.0 'y 103.0 'hp 200 'max-hp 200 'shield 200 'max-shield 200 'build-progress 1.0))
    (define proxy-sg-57
      (hash 'id 97318 'type 'stargate 'x 40.0 'y 103.0 'hp 600 'max-hp 600 'shield 600 'max-shield 600 'build-progress 0.45))
    (define probes-20-57
      (for/list ([i (in-range 20)])
        (hash 'id (+ 97330 i) 'type 'probe 'x (+ 34.0 (* 0.3 i)) 'y 33.0
              'hp 20 'max-hp 20 'shield 20 'max-shield 20 'order-ability-id 3666)))

    ;; (a) #5185191/#5184886 stalled proxy at 2:20 (f=3136 >= 3024f) with proxy Stargate NOT started
    ;;     (even with proxy Pylon placed and 0 Void Rays spawned / uncommitted): must graduate to 'follow-up!
    (define rt-stall (make-live-bot-runtime #:race 'Protoss #:cheese-mode? #t #:cheese-profile 'pvt-proxy-stargate-voidray))
    (void (step-live-bot-runtime!
           rt-stall
           (hash 'frame 3136 'race 'Protoss 'enemy-race 'Terran
                 'minerals 280 'gas 140 'supply-used 22 'supply-cap 31
                 'base-x 37.0 'base-y 34.0 'natural-x 65.0 'natural-y 30.0 'enemy-x 37.0 'enemy-y 145.0
                 'ally-buildings (append base-p-bldgs (list proxy-pylon-57))
                 'ally-units probes-20-57
                 'enemy-units '()
                 'mineral-patches mps-w57p)))
    (check-equal? (rt-cheese-phase rt-stall) 'follow-up
                  "W57-P0-3: Stalled proxy at 2:20 without started Stargate must graduate immediately to 'follow-up")
    (check-false (hash-ref (rt-cheese-state rt-stall) 'committed? #f)
                 "W57-P0-3: Stalled proxy bailout must keep cst 'committed? = #f")
    (check-false (eq? (live-bot-runtime-posture rt-stall) 'cheese-commit)
                 "W57-P0-3: Stalled proxy bailout must exit 'cheese-commit immediately")

    ;; (b) #5185191 >=2 invading Reapers inside Main perimeter at 2:20 (f=3136) BEFORE proxy produces
    ;;     (even when proxy Stargate IS constructing): must graduate immediately to 'follow-up!
    (define rt-reap (make-live-bot-runtime #:race 'Protoss #:cheese-mode? #t #:cheese-profile 'pvt-proxy-stargate-voidray))
    (define invading-reapers
      (list (hash 'id 97390 'type 'reaper 'x 33.0 'y 35.0 'hp 60 'max-hp 60)
            (hash 'id 97391 'type 'reaper 'x 35.0 'y 36.0 'hp 60 'max-hp 60)))
    (void (step-live-bot-runtime!
           rt-reap
           (hash 'frame 3136 'race 'Protoss 'enemy-race 'Terran
                 'minerals 260 'gas 140 'supply-used 22 'supply-cap 39
                 'base-x 37.0 'base-y 34.0 'natural-x 65.0 'natural-y 30.0 'enemy-x 37.0 'enemy-y 145.0
                 'ally-buildings (append base-p-bldgs (list proxy-pylon-57 proxy-sg-57))
                 'ally-units probes-20-57
                 'enemy-units invading-reapers
                 'mineral-patches mps-w57p)))
    (check-equal? (rt-cheese-phase rt-reap) 'follow-up
                  "W57-P0-3: >=2 invading Reapers in Main before proxy produces must graduate immediately to 'follow-up")
    (check-false (eq? (live-bot-runtime-posture rt-reap) 'cheese-commit)
                 "W57-P0-3: Home-invasion pre-spawn bailout must exit 'cheese-commit immediately")

    ;; (c) Preserves W48-OPEN-1: healthy active proxy Stargate constructing at 2:20 with safe home stays in 'build!
    (define rt-ok (make-live-bot-runtime #:race 'Protoss #:cheese-mode? #t #:cheese-profile 'pvt-proxy-stargate-voidray))
    (void (step-live-bot-runtime!
           rt-ok
           (hash 'frame 3136 'race 'Protoss 'enemy-race 'Terran
                 'minerals 260 'gas 140 'supply-used 22 'supply-cap 39
                 'base-x 37.0 'base-y 34.0 'natural-x 65.0 'natural-y 30.0 'enemy-x 37.0 'enemy-y 145.0
                 'ally-buildings (append base-p-bldgs (list proxy-pylon-57 proxy-sg-57))
                 'ally-units probes-20-57
                 'enemy-units '()
                 'mineral-patches mps-w57p)))
    (check-equal? (rt-cheese-phase rt-ok) 'build
                  "W57-P0-3: Healthy active proxy Stargate constructing at 2:20 with safe home must preserve W48-OPEN-1 'build"))

  (test-case "W57-P1-5: 9,750 (sup >= 90) winning army with 1 visible enemy Marine (sup=1 < 12, >=5.0x ratio) activates winning-endgame-sweep-active? and keeps advancing (#5185190)"
    (define exp-pads-57
      '((32.0 . 32.0) (58.0 . 32.0) (32.0 . 60.0)
        (160.0 . 160.0) (134.0 . 160.0) (34.0 . 74.0)))
    (define mps-57s
      (for/list ([i (in-range 8)])
        (hash 'id (+ 97400 i) 'type 'mineral-field 'x (+ 26.0 (* 0.8 i)) 'y 32.0 'minerals 1500)))
    (define ally-bldgs-57s
      (list (hash 'id 97410 'type 'orbital-command 'x 32.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0 'energy 20.0)
            (hash 'id 97411 'type 'orbital-command 'x 58.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0 'energy 20.0)))
    (define (mk-w57-winning-army ax ay)
      (append
       (for/list ([i (in-range 12)])
         (hash 'id (+ 97420 i) 'type 'scv 'x (+ 29.0 (* 0.3 i)) 'y 32.0 'hp 45 'max-hp 45))
       (for/list ([i (in-range 30)])
         (hash 'id (+ 97500 i) 'type 'marauder
               'x (+ ax (* 0.3 (modulo i 6))) 'y (+ ay (* 0.3 (quotient i 6)))
               'hp 125 'max-hp 125))
       (for/list ([i (in-range 30)])
         (hash 'id (+ 97600 i) 'type 'marine
               'x (+ ax 2.5 (* 0.3 (modulo i 6))) 'y (+ ay (* 0.3 (quotient i 6)))
               'hp 45 'max-hp 45))
       (for/list ([i (in-range 10)])
         (hash 'id (+ 97700 i) 'type 'medivac
               'x (+ ax 1.0 (* 0.5 i)) 'y (+ ay 2.0)
               'hp 150 'max-hp 150 'energy 100 'flying? #t))
       (for/list ([i (in-range 8)])
         (hash 'id (+ 97750 i) 'type 'siege-tank
               'x (+ ax 1.5 (* 0.5 i)) 'y (+ ay 3.5)
               'hp 175 'max-hp 175))))
    ;; 1 stray visible enemy Marine (sup=1.0 < 12.0, val=50, army ratio > 19x >= 5.0x)
    (define stray-marine
      (list (hash 'id 97901 'type 'marine 'x 80.0 'y 90.0 'hp 45 'max-hp 45)))
    (define rt-sw57 (make-live-bot-runtime #:race 'Terran))
    (define step-pairs-57 '())
    (define seen-wps-57 (mutable-set))
    (define atk-cmds-57 0)
    (define atk-tgts-57 (mutable-set))
    (define ax-57 134.0)
    (define ay-57 160.0)
    (define moved-first-57? #f)
    (define sweep-on-57? #f)
    (for ([f (in-range 28000 29776 16)])
      (define r
        (step-live-bot-runtime!
         rt-sw57
         (hash 'frame f 'race 'Terran 'enemy-race 'Terran
               'minerals 2000 'gas 1000 'supply-used 168 'supply-cap 200
               'map-width 200.0 'map-height 200.0
               'base-x 32.0 'base-y 32.0 'natural-x 58.0 'natural-y 32.0
               'enemy-x 160.0 'enemy-y 160.0
               'expansion-pads exp-pads-57
               'ally-buildings ally-bldgs-57s
               'ally-units (mk-w57-winning-army ax-57 ay-57)
               'enemy-units stray-marine
               'enemy-buildings '()
               'mineral-patches mps-57s)))
      (define fp-r (hash-ref r 'fairplay-step-result))
      (set! step-pairs-57 (cons (cons f fp-r) step-pairs-57))
      (define sw-st (rt-endgame-sweep-state rt-sw57))
      (when (hash-ref sw-st 'sweep-active? #f)
        (set! sweep-on-57? #t)
        (define awp (hash-ref sw-st 'active-wp #f))
        (when (pair? awp)
          (set-add! seen-wps-57 (cons (exact-round (car awp)) (exact-round (cdr awp))))
          (when (and (not moved-first-57?) (>= f 28640))
            (set! moved-first-57? #t)
            (set! ax-57 (car awp))
            (set! ay-57 (cdr awp)))))
      (for ([cmd (in-list (fairplay-step-result-wire-unit-commands fp-r))])
        (when (and (>= f 28560)
                   (memv (fairplay-unit-cmd-ability-id cmd) '(16 23))
                   (>= (length (fairplay-unit-cmd-unit-tags cmd)) 4))
          (set! atk-cmds-57 (add1 atk-cmds-57))
          (set-add! atk-tgts-57
                    (cons (exact-round (fairplay-unit-cmd-target-x cmd))
                          (exact-round (fairplay-unit-cmd-target-y cmd)))))))
    (check-true sweep-on-57?
                "W57-P1-5: 9,750 (sup>=90) winning army with 1 visible Marine (<12 sup, >=5.0x) must activate winning-endgame-sweep-active?")
    (check-true (>= (set-count seen-wps-57) 2)
                (format "W57-P1-5: Overwhelming sweep must advance across >=2 distinct waypoints (got ~a)" (set-count seen-wps-57)))
    (check-true (>= atk-cmds-57 2)
                (format "W57-P1-5: Overwhelming sweep must keep emitting batched army orders (got ~a)" atk-cmds-57))
    (define aud-57s
      (audit-event-trace-fairplay
       (controller-step-results->trace-events (reverse step-pairs-57) #:initial-cam-xy '(32.0 . 32.0))
       29776 #:initial-cam-xy '(32.0 . 32.0) #:strict-bot? #t))
    (check-equal? (hash-ref (hash-ref aud-57s 'metrics) 'offscreen_viewport_violations) 0 "W57-P1-5 Sweep: 0 FP-8 off-screen")
    (check-equal? (hash-ref (hash-ref aud-57s 'metrics) 'drill_stack_violations) 0 "W57-P1-5 Sweep: 0 FP-4 drill stacks")
    (check-equal? (hash-ref (hash-ref aud-57s 'metrics) 'decel_skips) 0 "W57-P1-5 Sweep: 0 decel skips")
    (check-equal? (hash-ref (hash-ref aud-57s 'metrics) 'fixation_lock_violations) 0 "W57-P1-5 Sweep: 0 fixation locks")

    ;; Negative guard: >=12.0 visible enemy combat supply (14 Marines = 14 sup) must NOT trigger overwhelming sweep!
    (define rt-sw57-neg (make-live-bot-runtime #:race 'Terran))
    (define enemy-14-marines
      (for/list ([i (in-range 14)])
        (hash 'id (+ 97920 i) 'type 'marine 'x (+ 80.0 (* 0.4 i)) 'y 90.0 'hp 45 'max-hp 45)))
    (for ([f (in-range 28000 28700 32)])
      (void (step-live-bot-runtime!
             rt-sw57-neg
             (hash 'frame f 'race 'Terran 'enemy-race 'Terran
                   'minerals 2000 'gas 1000 'supply-used 168 'supply-cap 200
                   'map-width 200.0 'map-height 200.0
                   'base-x 32.0 'base-y 32.0 'natural-x 58.0 'natural-y 32.0
                   'enemy-x 160.0 'enemy-y 160.0
                   'expansion-pads exp-pads-57
                   'ally-buildings ally-bldgs-57s
                   'ally-units (mk-w57-winning-army 134.0 160.0)
                   'enemy-units enemy-14-marines
                   'enemy-buildings '()
                   'mineral-patches mps-57s))))
    (check-false (hash-ref (rt-endgame-sweep-state rt-sw57-neg) 'sweep-active? #f)
                 "W57-P1-5: >=12.0 visible enemy combat supply (14 Marines) must NOT falsely activate overwhelming sweep"))

  ;; ===========================================================================
  ;; Wave 58 Phase 2 Lane 1:
  ;;   W58-P0-1A (Pre-Pool >=4-Waypoint >=5t Ring + Equal/Ahead Surround-Attack),
  ;;   W58-P0-1B (Proxy Pylon/Warping Cannon Strict Worker-Pull Priority),
  ;;   W58-P0-1D (Never Full-Evac 1-Base Sole Mineral Line),
  ;;   W58-P1-4B (Per-Hatchery 650f Single-Queen Zerg Inject Dedup Latch)
  ;; ===========================================================================
  (test-case "W58-P0-1A: Equal/ahead pre-Pool Drones (15 vs 12 Probes) or <4 open ring waypoints surround-attack (>20 HP) & pull injured (<20 HP) with 0 FP-4/FP-8"
    (define mps-58a
      (for/list ([i (in-range 6)])
        (hash 'id (+ 98101 i) 'type 'mineral-field 'x 25.0 'y (+ 29.0 (* 1.2 i)) 'mineral-contents 1500)))
    (define (mk-58a-obs f n-healthy n-inj grids)
      (hash 'frame f 'race 'Zerg 'enemy-race 'Protoss
            'minerals 140 'gas 0 'supply-used (+ n-healthy n-inj) 'supply-cap 22
            'base-x 32.0 'base-y 32.0 'natural-x 58.0 'natural-y 32.0 'enemy-x 152.0 'enemy-y 152.0
            'map-grids grids 'mineral-patches mps-58a
            'ally-buildings (list (hash 'id 98100 'type 'hatchery 'x 32.0 'y 32.0 'z 12.0 'hp 1450.0 'max-hp 1500.0 'build-progress 1.0)
                                  (hash 'id 98099 'type 'spawning-pool 'x 35.0 'y 28.5 'z 12.0 'hp 450.0 'max-hp 900.0 'build-progress 0.35))
            'ally-units (append
                         (for/list ([i (in-range n-healthy)])
                           (hash 'id (+ 98120 i) 'type 'drone 'x (+ 33.5 (* 0.25 i)) 'y 32.5 'z 12.0 'hp 40.0 'max-hp 40.0))
                         (for/list ([i (in-range n-inj)])
                           (hash 'id (+ 98150 i) 'type 'drone 'x (+ 34.0 (* 0.3 i)) 'y 33.2 'z 12.0 'hp 8.0 'max-hp 40.0)))
            'enemy-units (for/list ([i (in-range 12)])
                           (hash 'id (+ 98200 i) 'type 'probe 'x (+ 35.5 (* 0.25 i)) 'y 33.5 'z 12.0 'hp 20.0 'max-hp 20.0 'shield 20.0 'max-shield 20.0))))
    ;; (a) 15 Drones (13 healthy >20 HP + 2 injured <20 HP) vs 12 Probes: surround with healthy Drones and mineral walk the injured pair.
    (define rt-58a1 (make-live-bot-runtime #:race 'Zerg))
    (define healthy-set-58a (for/seteqv ([i (in-range 13)]) (+ 98120 i)))
    (define inj-set-58a (for/seteqv ([i (in-range 2)]) (+ 98150 i)))
    (define healthy-atk-batches 0)
    (define mineral-walks-58a 0)
    (define pairs-58a '())
    (for ([f (in-range 960 1020 4)])
      (define r (step-live-bot-runtime! rt-58a1 (mk-58a-obs f 13 2 #f)))
      (define fp-r (hash-ref r 'fairplay-step-result))
      (set! pairs-58a (cons (cons f fp-r) pairs-58a))
      (define leased (hash-ref (hash-ref r 'telemetry) 'leased-def-worker-tags))
      (check-true (>= (length leased) 12) "W58-P0-1A: Equal/ahead healthy Drones must lease for surround-attack")
      (for ([it (in-set inj-set-58a)])
        (check-false (and (memv it leased) #t) "W58-P0-1A: Injured <20 HP Drones must NOT be leased into surround-attack"))
      (for ([cmd (in-list (fairplay-step-result-wire-unit-commands fp-r))])
        (define hs (filter (lambda (t) (set-member? healthy-set-58a t)) (fairplay-unit-cmd-unit-tags cmd)))
        (define is (filter (lambda (t) (set-member? inj-set-58a t)) (fairplay-unit-cmd-unit-tags cmd)))
        (when (and (= (fairplay-unit-cmd-ability-id cmd) 23) (>= (length hs) 4))
          (set! healthy-atk-batches (add1 healthy-atk-batches)))
        (when (pair? is)
          (check-true (null? hs))
          (check-equal? (list->seteqv is) inj-set-58a)
          (check-equal? (fairplay-unit-cmd-ability-id cmd) 3666)
          (check-not-false (memv (fairplay-unit-cmd-target-unit-tag cmd)
                                 (map (lambda (p) (hash-ref p 'id)) mps-58a)))
          (set! mineral-walks-58a (add1 mineral-walks-58a)))))
    (check-true (>= healthy-atk-batches 1) "W58-P0-1A: Healthy >20 HP Drones (>= rushers) must emit batched ATTACK (23) surround")
    (check-true (positive? mineral-walks-58a) "Wounded Drones must mineral walk to safety")
    (check-blocked-retreat (mk-58a-obs 960 13 2 #f) inj-set-58a)
    (define aud-58a
      (audit-event-trace-fairplay
       (controller-step-results->trace-events (reverse pairs-58a) #:initial-cam-xy '(32.0 . 32.0))
       1030 #:initial-cam-xy '(32.0 . 32.0) #:worker-tags (set-union healthy-set-58a inj-set-58a) #:strict-bot? #t))
    (check-equal? (hash-ref (hash-ref aud-58a 'metrics) 'drill_stack_violations) 0 "W58-P0-1A: 0 FP-4 drill stacks")
    (check-equal? (hash-ref (hash-ref aud-58a 'metrics) 'offscreen_viewport_violations) 0 "W58-P0-1A: 0 FP-8 off-screen")
    ;; (b) Strictly outnumbered (10 Drones vs 12 Probes) on constrained 2-point map (<4 open ring waypoints): NEVER 2-point ping-pong!
    (define rt-58a2 (make-live-bot-runtime #:race 'Zerg))
    (define tight-2pt-grids
      (hash 'width 200 'height 200 'placement-pred (lambda (_x _y) #t)
            'pathing-pred (lambda (x y) (and (<= x 43.0) (>= y 29.0) (<= y 35.0)))))
    (define tight-atk-cnt 0)
    (define tight-move-cnt 0)
    (for ([f (in-range 960 1012 4)])
      (define r (step-live-bot-runtime! rt-58a2 (mk-58a-obs f 10 0 tight-2pt-grids)))
      (for ([cmd (in-list (fairplay-step-result-wire-unit-commands (hash-ref r 'fairplay-step-result)))])
        (when (ormap (lambda (t) (and (>= t 98120) (< t 98130))) (fairplay-unit-cmd-unit-tags cmd))
          (when (= (fairplay-unit-cmd-ability-id cmd) 23) (set! tight-atk-cnt (add1 tight-atk-cnt)))
          (when (= (fairplay-unit-cmd-ability-id cmd) 16) (set! tight-move-cnt (add1 tight-move-cnt))))))
    (check-true (>= tight-atk-cnt 1) "W58-P0-1A: <4 open ring waypoints must fall back to batched surround ATTACK (23)")
    (check-equal? tight-move-cnt 0 "W58-P0-1A: <4 open ring waypoints must emit ZERO 2-point ping-pong MOVE (16) commands"))

  (test-case "W58-P0-1B: Proxy Pylon/Cannon rush worker-pull strictly prioritizes warping Cannon (4) -> proxy Pylon (4) -> Probe (1) and never pulls into completed Cannon (7.5t)"
    (define mps-58b
      (for/list ([i (in-range 6)])
        (hash 'id (+ 98301 i) 'type 'mineral-field 'x 25.0 'y (+ 29.0 (* 1.2 i)) 'mineral-contents 1500)))
    (define scv-tags-58b (for/list ([i (in-range 14)]) (+ 98320 i)))
    (define scv-set-58b (list->seteqv scv-tags-58b))
    (define (mk-58b-obs f ebldgs eunits)
      (hash 'frame f 'race 'Terran 'enemy-race 'Protoss
            'minerals 120 'gas 0 'supply-used 14 'supply-cap 23
            'base-x 32.0 'base-y 32.0 'natural-x 58.0 'natural-y 32.0 'enemy-x 160.0 'enemy-y 160.0
            'mineral-patches mps-58b
            'ally-buildings (list (hash 'id 98300 'type 'command-center 'x 32.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0))
            'ally-units (for/list ([t (in-list scv-tags-58b)] [i (in-naturals)])
                          (hash 'id t 'type 'scv 'x (+ 28.0 (* 0.3 i)) 'y (+ 30.0 (* 0.25 i)) 'hp 45 'max-hp 45 'order-ability-id 3666))
            'enemy-buildings ebldgs 'enemy-units eunits))
    ;; (a) Proxy Pylon (13t from CC) + Probe at 1:23 (f=1864): NOT lone-harass; pulls 4 SCVs on Pylon + 1 SCV on Probe!
    (define rt-58b1 (make-live-bot-runtime #:race 'Terran))
    (define proxy-pylon-58b (hash 'id 98381 'type 'pylon 'x 44.0 'y 36.0 'hp 100 'max-hp 200 'shield 100 'max-shield 200 'build-progress 0.40))
    (define proxy-probe-58b (hash 'id 98382 'type 'probe 'x 45.0 'y 36.5 'hp 20 'max-hp 20 'shield 20 'max-shield 20 'order-ability-id 0))
    (define pylon-atk-n 0)
    (for ([f '(1864 1868 1872 1876 1880)])
      (define r (step-live-bot-runtime! rt-58b1 (mk-58b-obs f (list proxy-pylon-58b) (list proxy-probe-58b))))
      (for ([c (in-list (fairplay-step-result-wire-unit-commands (hash-ref r 'fairplay-step-result)))])
        (when (and (= (fairplay-unit-cmd-ability-id c) 23) (= (fairplay-unit-cmd-target-unit-tag c) 98381))
          (set! pylon-atk-n (max pylon-atk-n (length (fairplay-unit-cmd-unit-tags c)))))))
    (check-true (>= pylon-atk-n 3) (format "W58-P0-1B: In-base proxy Pylon must pull 3..4 SCVs onto Pylon (got ~a)" pylon-atk-n))
    ;; (b) Warping Photon Cannon (bp=0.25) + Proxy Pylon + Probe at 1:48 (f=2436): P1 Cannon (4) -> P2 Pylon (4) -> P3 Probe (1)!
    (define rt-58b2 (make-live-bot-runtime #:race 'Terran))
    (define warp-cannon-58b (hash 'id 98383 'type 'photon-cannon 'x 42.5 'y 35.0 'hp 60 'max-hp 150 'shield 60 'max-shield 150 'build-progress 0.25))
    (define cannon-atk-n 0)
    (define pylon-atk-n2 0)
    (define probe-atk-n2 0)
    (for ([f '(2436 2440 2444 2448 2452)])
      (define r (step-live-bot-runtime! rt-58b2 (mk-58b-obs f (list proxy-pylon-58b warp-cannon-58b) (list proxy-probe-58b))))
      (for ([c (in-list (fairplay-step-result-wire-unit-commands (hash-ref r 'fairplay-step-result)))])
        (when (= (fairplay-unit-cmd-ability-id c) 23)
          (define n (length (fairplay-unit-cmd-unit-tags c)))
          (cond [(= (fairplay-unit-cmd-target-unit-tag c) 98383) (set! cannon-atk-n (max cannon-atk-n n))]
                [(= (fairplay-unit-cmd-target-unit-tag c) 98381) (set! pylon-atk-n2 (max pylon-atk-n2 n))]
                [(= (fairplay-unit-cmd-target-unit-tag c) 98382) (set! probe-atk-n2 (max probe-atk-n2 n))]))))
    (check-equal? cannon-atk-n 4 "W58-P0-1B: Priority 1 warping Photon Cannon must pull 4 SCVs")
    (check-true (>= pylon-atk-n2 3) "W58-P0-1B: Priority 2 proxy Pylon must pull 3..4 SCVs")
    (check-equal? probe-atk-n2 1 "W58-P0-1B: Priority 3 enemy Probe must pull 1 SCV")
    ;; (c) Completed Photon Cannon (bp=1.0) at 13t + Pylon/Probe inside its 7.5t kill zone: ZERO SCVs pulled!
    (define rt-58b3 (make-live-bot-runtime #:race 'Terran))
    (define done-cannon-58b (hash 'id 98384 'type 'photon-cannon 'x 42.5 'y 35.0 'hp 150 'max-hp 150 'shield 150 'max-shield 150 'build-progress 1.0))
    (for ([f '(2900 2904 2908)])
      (define r (step-live-bot-runtime! rt-58b3 (mk-58b-obs f (list proxy-pylon-58b done-cannon-58b) (list proxy-probe-58b))))
      (check-equal? (length (hash-ref (hash-ref r 'telemetry) 'leased-def-worker-tags)) 0
                    "W58-P0-1B: Completed Photon Cannon (bp>=1.0) & targets inside its 7.5t kill zone must pull ZERO workers")
      (for ([c (in-list (fairplay-step-result-wire-unit-commands (hash-ref r 'fairplay-step-result)))])
        (when (ormap (lambda (t) (set-member? scv-set-58b t)) (fairplay-unit-cmd-unit-tags c))
          (check-not-equal? (fairplay-unit-cmd-ability-id c) 23 "W58-P0-1B: ZERO worker ATTACK (23) into completed Photon Cannon")))))

  (test-case "W58-P0-1D: 1-base Protoss under mass Reapers NEVER full-evacs sole mineral line; keeps >=20 HP Probes mining & pulls only <20 HP wounded Probes (0 FP-4/FP-8)"
    (define open-grids-58d (hash 'width 200 'height 200 'placement-pred (lambda (_x _y) #t) 'pathing-pred (lambda (_x _y) #t)))
    (define mps-58d
      (for/list ([i (in-range 6)])
        (hash 'id (+ 98401 i) 'type 'mineral-field 'x 25.0 'y (+ 29.0 (* 1.2 i)) 'mineral-contents 1500)))
    (define healthy-ptags (for/list ([i (in-range 13)]) (+ 98420 i)))
    (define wounded-ptags '(98450 98451))
    (define healthy-pset (list->seteqv healthy-ptags))
    (define wounded-pset (list->seteqv wounded-ptags))
    (define reapers-58d
      (for/list ([i (in-range 6)])
        (hash 'id (+ 98480 i) 'type 'reaper 'x (+ 34.0 (* 0.3 i)) 'y 32.5 'hp 60 'max-hp 60)))
    (define (mk-58d-obs f enemies)
      (hash 'frame f 'race 'Protoss 'enemy-race 'Terran
            'minerals 160 'gas 80 'supply-used 22 'supply-cap 31
            'base-x 32.0 'base-y 32.0 'natural-x 58.0 'natural-y 32.0 'enemy-x 160.0 'enemy-y 160.0
            'map-grids open-grids-58d 'mineral-patches mps-58d
            'ally-buildings (list (hash 'id 98400 'type 'nexus 'x 32.0 'y 32.0 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0)
                                  (hash 'id 98409 'type 'gateway 'x 38.0 'y 36.0 'hp 500 'max-hp 500 'shield 500 'max-shield 500 'build-progress 1.0))
            'ally-units (append
                         (for/list ([t (in-list healthy-ptags)] [i (in-naturals)])
                           (hash 'id t 'type 'probe 'x 27.0 'y (+ 29.0 (* 0.45 i)) 'hp 20 'max-hp 20 'shield 20 'max-shield 20 'order-ability-id 3666))
                         (for/list ([t (in-list wounded-ptags)] [i (in-naturals)])
                           (hash 'id t 'type 'probe 'x 28.0 'y (+ 31.0 (* 0.8 i)) 'hp 12 'max-hp 20 'shield 0 'max-shield 20 'order-ability-id 3666))
                         (list (hash 'id 98470 'type 'stalker 'x 35.0 'y 34.0 'hp 80 'max-hp 80 'shield 80 'max-shield 80)
                               (hash 'id 98471 'type 'stalker 'x 35.5 'y 34.5 'hp 80 'max-hp 80 'shield 80 'max-shield 80)))
            'enemy-units enemies))
    (define rt-58d (make-live-bot-runtime #:race 'Protoss))
    (void (step-live-bot-runtime! rt-58d (mk-58d-obs 5340 '())))
    (define pairs-58d '())
    (define wounded-move-hits 0)
    (for ([f (in-range 5376 5420 4)])
      (define r (step-live-bot-runtime! rt-58d (mk-58d-obs f reapers-58d)))
      (define fp-r (hash-ref r 'fairplay-step-result))
      (set! pairs-58d (cons (cons f fp-r) pairs-58d))
      (check-false (hash-has-key? (hash-ref (rt-l2-scratch rt-58d) 'v2-raid-evac-state-ht (hasheqv)) 98400)
                   "W58-P0-1D: 1-base player (grounded-th-cnt <= 1) must NEVER latch full-base raid-evac-state-ht")
      (define evac-wht-58d (hash-ref (rt-l2-scratch rt-58d) 'v2-raid-evac-worker-ht (hasheqv)))
      (for ([ht (in-set healthy-pset)])
        (check-false (hash-has-key? evac-wht-58d ht)
                     "W58-P0-1D: Healthy >=20 HP Probes on 1 base must NEVER be entered into raid-evac-worker-ht"))
      (for ([c (in-list (fairplay-step-result-wire-unit-commands fp-r))])
        (define hs (filter (lambda (t) (set-member? healthy-pset t)) (fairplay-unit-cmd-unit-tags c)))
        (define ws (filter (lambda (t) (set-member? wounded-pset t)) (fairplay-unit-cmd-unit-tags c)))
        (when (and (= (fairplay-unit-cmd-ability-id c) 16) (>= (length hs) 2))
          (fail "W58-P0-1D: Healthy >=20 HP Probes on 1 base must NEVER receive batched full-evac MOVE (16)"))
        (when (and (= (fairplay-unit-cmd-ability-id c) 16) (pair? ws) (null? hs))
          (set! wounded-move-hits (add1 wounded-move-hits)))))
    (check-true (>= wounded-move-hits 1) "W58-P0-1D: Critically wounded <20 HP Probes on 1 base must still pull briefly via MOVE (16)")
    (define aud-58d
      (audit-event-trace-fairplay
       (controller-step-results->trace-events (reverse pairs-58d) #:initial-cam-xy '(32.0 . 32.0))
       5424 #:initial-cam-xy '(32.0 . 32.0) #:worker-tags (set-union healthy-pset wounded-pset) #:strict-bot? #t))
    (check-equal? (hash-ref (hash-ref aud-58d 'metrics) 'drill_stack_violations) 0 "W58-P0-1D: 0 FP-4 drill stacks")
    (check-equal? (hash-ref (hash-ref aud-58d 'metrics) 'offscreen_viewport_violations) 0 "W58-P0-1D: 0 FP-8 off-screen"))

  (test-case "W58-P1-4B: Per-Hatchery 650f single-Queen Zerg Inject latch blocks cross-Queen double-clicks while allowing owner >=50e stack and early clear on owner death or buff expiry"
    (define w58z-grids
      (hash 'width 200 'height 200 'pathing-ref (lambda (_x _y) 1) 'placement-ref (lambda (_x _y) 1)
            'creep-ref (lambda (_x _y) 1) 'visibility-ref (lambda (_x _y) 2)))
    (define w58z-mps
      (for/list ([i (in-range 6)])
        (hash 'id (+ 98500 i) 'type 'mineral-field 'x (+ 25.0 (* 0.8 i)) 'y 32.0 'minerals 1500 'mineral-contents 1500)))
    (define (mk-58z-obs f h-buffs queens)
      (hash 'frame f 'race 'Zerg 'enemy-race 'Protoss
            'map-grids w58z-grids 'map-width 200.0 'map-height 200.0
            'minerals 200 'gas 100 'supply-used 60 'supply-cap 90
            'base-x 32.0 'base-y 32.0 'natural-x 62.0 'natural-y 32.0 'enemy-x 160.0 'enemy-y 160.0
            'mineral-patches w58z-mps
            'ally-buildings (list (hash 'id 98501 'type 'hatchery 'x 32.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0 'buffs h-buffs)
                                  (hash 'id 98503 'type 'hatchery 'x 48.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0 'buffs '(inject-larva))
                                  (hash 'id 98502 'type 'spawning-pool 'x 36.0 'y 36.0 'hp 1000 'max-hp 1000 'build-progress 1.0)
                                  (hash 'id 98504 'type 'creep-tumor-burrowed 'x 90.0 'y 90.0 'hp 50 'max-hp 50 'build-progress 1.0))
            'ally-creep-tumors (list (hash 'id 98504 'type 'creep-tumor-burrowed 'x 90.0 'y 90.0 'hp 50 'max-hp 50 'build-progress 1.0))
            'ally-units queens))
    ;; (a) Q1 (35e) injects H1 at f=6000; Q2 (65e >=50e) must emit ZERO duplicate 251 on H1 during 650f window (before AND after buff lands)!
    (define rt-58z (make-live-bot-runtime #:race 'Zerg))
    (void (step-live-bot-runtime! rt-58z (mk-58z-obs 5976 '(inject-larva)
                                                     (list (hash 'id 98511 'type 'queen 'x 34.0 'y 32.0 'hp 175 'max-hp 175 'energy 10.0)
                                                           (hash 'id 98512 'type 'queen 'x 35.0 'y 33.0 'hp 175 'max-hp 175 'energy 10.0)))))
    (define q1-injs 0)
    (define q2-injs 0)
    (for ([f (in-range 6000 6220 4)])
      (define h-buffs (if (>= f 6040) '(inject-larva) '()))
      (define r (step-live-bot-runtime!
                 rt-58z
                 (mk-58z-obs f h-buffs
                             (list (hash 'id 98511 'type 'queen 'x 34.0 'y 32.0 'hp 175 'max-hp 175 'energy (if (>= f 6040) 10.0 35.0))
                                   (hash 'id 98512 'type 'queen 'x 35.0 'y 33.0 'hp 175 'max-hp 175 'energy 65.0)))))
      (for ([c (in-list (fairplay-step-result-wire-unit-commands (hash-ref r 'fairplay-step-result)))])
        (when (and (= (fairplay-unit-cmd-ability-id c) 251) (= (fairplay-unit-cmd-target-unit-tag c) 98501))
          (when (memv 98511 (fairplay-unit-cmd-unit-tags c)) (set! q1-injs (add1 q1-injs)))
          (when (memv 98512 (fairplay-unit-cmd-unit-tags c)) (set! q2-injs (add1 q2-injs))))))
    (check-equal? q1-injs 1 "W58-P1-4B: Owner Q1 must emit exactly 1 Inject (251) on H1")
    (check-equal? q2-injs 0 "W58-P1-4B: Second Queen Q2 (>=50e) must emit ZERO duplicate 251 on H1 within Q1's 650f latch")
    ;; (b) Early clear when H1 loses buff after landing: Q2 immediately injects H1 once buff expires!
    (define q2-after-clear 0)
    (for ([f '(6240 6244 6248)])
      (define r (step-live-bot-runtime!
                 rt-58z
                 (mk-58z-obs f '() (list (hash 'id 98511 'type 'queen 'x 34.0 'y 32.0 'hp 175 'max-hp 175 'energy 10.0)
                                         (hash 'id 98512 'type 'queen 'x 35.0 'y 33.0 'hp 175 'max-hp 175 'energy 65.0)))))
      (for ([c (in-list (fairplay-step-result-wire-unit-commands (hash-ref r 'fairplay-step-result)))])
        (when (and (= (fairplay-unit-cmd-ability-id c) 251) (= (fairplay-unit-cmd-target-unit-tag c) 98501)
                   (memv 98512 (fairplay-unit-cmd-unit-tags c)))
          (set! q2-after-clear (add1 q2-after-clear)))))
    (check-equal? q2-after-clear 1 "W58-P1-4B: Once buff clears after landing, 650f latch clears so Q2 injects H1 cleanly")
    ;; (c) Early clear if assigned owner Queen dies before buff lands: backup Queen immediately takes over!
    (define rt-58zd (make-live-bot-runtime #:race 'Zerg))
    (void (step-live-bot-runtime! rt-58zd (mk-58z-obs 7000 '()
                                                      (list (hash 'id 98521 'type 'queen 'x 34.0 'y 32.0 'hp 175 'max-hp 175 'energy 35.0)
                                                            (hash 'id 98522 'type 'queen 'x 35.0 'y 33.0 'hp 175 'max-hp 175 'energy 35.0)))))
    (define backup-inj 0)
    (for ([f '(7008 7012 7016)])
      (define r (step-live-bot-runtime! rt-58zd (mk-58z-obs f '() (list (hash 'id 98522 'type 'queen 'x 35.0 'y 33.0 'hp 175 'max-hp 175 'energy 35.0)))))
      (for ([c (in-list (fairplay-step-result-wire-unit-commands (hash-ref r 'fairplay-step-result)))])
        (when (and (= (fairplay-unit-cmd-ability-id c) 251) (= (fairplay-unit-cmd-target-unit-tag c) 98501)
                   (memv 98522 (fairplay-unit-cmd-unit-tags c)))
          (set! backup-inj (add1 backup-inj)))))
    (check-equal? backup-inj 1 "W58-P1-4B: When assigned owner Queen dies before buff lands, latch clears early so backup Queen takes over"))

  (test-case "W59-P1-4C: >=3:00 with 0 live Creep Tumors lets a >=50e Queen near an already-injected Hatchery drop 1 bootstrap Tumor even when another Hatchery is uninjected (keeping Inject #1 priority-0 & 0 FP violations)"
    (define w59z-grids
      (hash 'width 200 'height 200 'pathing-ref (lambda (_x _y) 1) 'placement-ref (lambda (_x _y) 1)
            'creep-ref (lambda (_x _y) 1) 'visibility-ref (lambda (_x _y) 2)))
    (define w59z-mps
      (for/list ([i (in-range 6)])
        (hash 'id (+ 99100 i) 'type 'mineral-field 'x (+ 25.0 (* 0.8 i)) 'y 32.0 'minerals 1500 'mineral-contents 1500)))
    ;; (a) Main H1 injected (Q1=55e), distant Natural H2 UNINJECTED (no nearby Queen -> all-ready-hatches-injected-w54?=#f),
    ;;     0 live tumors at f=5000 (>=4032): Q1 must drop 1 bootstrap Creep Tumor with 0 FP violations!
    (define rt-59c (make-live-bot-runtime #:race 'Zerg))
    (define saw-59c-tumor? #f)
    (define pairs-59c '())
    (for ([f '(5000 5008 5016 5024)])
      (define r
        (step-live-bot-runtime!
         rt-59c
         (hash 'frame f 'race 'Zerg 'enemy-race 'Zerg
               'map-grids w59z-grids 'map-width 200.0 'map-height 200.0
               'minerals 180 'gas 60 'supply-used 46 'supply-cap 68
               'base-x 32.0 'base-y 32.0 'natural-x 62.0 'natural-y 38.0 'third-x 86.0 'third-y 52.0
               'enemy-x 160.0 'enemy-y 160.0
               'mineral-patches w59z-mps
               'ally-buildings (list (hash 'id 99101 'type 'hatchery 'x 32.0 'y 32.0 'hp 1500 'max-hp 1500
                                           'build-progress 1.0 'buffs '(queen-spawn-larva-timer))
                                     (hash 'id 99102 'type 'hatchery 'x 62.0 'y 38.0 'hp 1500 'max-hp 1500
                                           'build-progress 1.0 'buffs '()) ; uninjected Natural!
                                     (hash 'id 99103 'type 'spawning-pool 'x 36.0 'y 36.0 'hp 1000 'max-hp 1000 'build-progress 1.0))
               'ally-units (list (hash 'id 99111 'type 'queen 'x 35.0 'y 32.0 'hp 175 'max-hp 175 'energy 55.0)))))
      (define fp-r (hash-ref r 'fairplay-step-result))
      (set! pairs-59c (cons (cons f fp-r) pairs-59c))
      (for ([c (in-list (fairplay-step-result-wire-unit-commands fp-r))])
        (when (and (memv (fairplay-unit-cmd-ability-id c) '(1694 3691))
                   (memv 99111 (fairplay-unit-cmd-unit-tags c)))
          (set! saw-59c-tumor? #t))))
    (check-true saw-59c-tumor?
                "W59-P1-4C: >=50e Queen near injected Hatchery at >=3:00 with 0 live tumors must drop 1 bootstrap Creep Tumor even when another Hatchery is uninjected")
    (define aud-59c
      (audit-event-trace-fairplay
       (controller-step-results->trace-events (reverse pairs-59c) #:initial-cam-xy '(32.0 . 32.0))
       5032 #:initial-cam-xy '(32.0 . 32.0) #:strict-bot? #t))
    (check-equal? (hash-ref (hash-ref aud-59c 'metrics) 'offscreen_viewport_violations) 0
                  "W59-P1-4C: 0 FP-8 off-screen viewport violations")
    (check-equal? (hash-ref (hash-ref aud-59c 'metrics) 'drill_stack_violations) 0
                  "W59-P1-4C: 0 FP-4 drill stack violations")
    ;; (b) Converse Inject #1 priority-0 guard: when Q1's own Hatchery H1 is UNINJECTED, Q1 injects FIRST (0 tumors)!
    (define rt-59c2 (make-live-bot-runtime #:race 'Zerg))
    (define saw-59c2-inj? #f)
    (define saw-59c2-tumor? #f)
    (for ([f '(5000 5008 5016)])
      (define r-59c2
        (step-live-bot-runtime!
         rt-59c2
         (hash 'frame f 'race 'Zerg 'enemy-race 'Zerg
               'map-grids w59z-grids 'map-width 200.0 'map-height 200.0
               'minerals 180 'gas 60 'supply-used 46 'supply-cap 68
               'base-x 32.0 'base-y 32.0 'natural-x 62.0 'natural-y 38.0 'enemy-x 160.0 'enemy-y 160.0
               'mineral-patches w59z-mps
               'ally-buildings (list (hash 'id 99201 'type 'hatchery 'x 32.0 'y 32.0 'hp 1500 'max-hp 1500
                                           'build-progress 1.0 'buffs '()) ; uninjected!
                                     (hash 'id 99203 'type 'spawning-pool 'x 36.0 'y 36.0 'hp 1000 'max-hp 1000 'build-progress 1.0))
               'ally-units (list (hash 'id 99211 'type 'queen 'x 35.0 'y 32.0 'hp 175 'max-hp 175 'energy 55.0)))))
      (for ([c (in-list (fairplay-step-result-wire-unit-commands (hash-ref r-59c2 'fairplay-step-result)))])
        (when (and (= (fairplay-unit-cmd-ability-id c) 251) (memv 99211 (fairplay-unit-cmd-unit-tags c)))
          (set! saw-59c2-inj? #t))
        (when (and (memv (fairplay-unit-cmd-ability-id c) '(1694 3691)) (memv 99211 (fairplay-unit-cmd-unit-tags c)))
          (set! saw-59c2-tumor? #t))))
    (check-true saw-59c2-inj?
                "W59-P1-4C: Uninjected local Hatchery still gets Inject #1 (251) priority-0")
    (check-false saw-59c2-tumor?
                 "W59-P1-4C: Queen next to uninjected Hatchery emits 0 Creep Tumors before Inject #1"))

  (test-case "W60-P1-4A (#5189593): Past 28:00 (37632f) >=3.0x multi-base Cannon turtle activates sweep with 0 FP violations; intact >1500v mobile army does not"
    (define exp-pads-60 '((32.0 . 32.0) (58.0 . 32.0) (160.0 . 160.0) (132.0 . 160.0) (160.0 . 128.0)))
    (define ally-bldgs-60
      (list (hash 'id 99501 'type 'nexus 'x 32.0 'y 32.0 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0)
            (hash 'id 99502 'type 'nexus 'x 58.0 'y 32.0 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0)))
    (define mps-60
      (for/list ([i (in-range 6)]) (hash 'id (+ 99510 i) 'type 'mineral-field 'x (+ 25.0 (* 0.8 i)) 'y 32.0 'mineral-contents 1500)))
    (define ally-army-60
      (append (for/list ([i (in-range 12)])
                (hash 'id (+ 99520 i) 'type 'tempest 'x (+ 92.0 (* 0.4 i)) 'y 92.0 'hp 200 'max-hp 200 'shield 125 'max-shield 125 'flying? #t))
              (for/list ([i (in-range 20)])
                (hash 'id (+ 99550 i) 'type 'stalker 'x (+ 90.0 (* 0.3 i)) 'y 94.0 'hp 80 'max-hp 80 'shield 80 'max-shield 80))))
    (define e-3nex-6can
      (append (list (hash 'id 99801 'type 'nexus 'x 160.0 'y 160.0 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0)
                    (hash 'id 99802 'type 'nexus 'x 132.0 'y 160.0 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0)
                    (hash 'id 99803 'type 'nexus 'x 160.0 'y 128.0 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0))
              (for/list ([i (in-range 6)])
                (hash 'id (+ 99810 i) 'type 'photon-cannon 'x (+ 154.0 (* 1.0 i)) 'y 154.0 'hp 150 'max-hp 150 'shield 150 'max-shield 150 'build-progress 1.0))))
    ;; (a) Positive: f=38000..38700 (>=28:00), 3 Nexuses + 6 Cannons + 14 Marines (14 sup >=12, 700v <=1500) -> sweep activates with 0 FP violations!
    (define rt-60p (make-live-bot-runtime #:race 'Protoss))
    (define e-14-m60 (for/list ([i (in-range 14)]) (hash 'id (+ 99830 i) 'type 'marine 'x (+ 150.0 (* 0.4 i)) 'y 150.0 'hp 45 'max-hp 45)))
    (define pairs-60p '())
    (for ([f (in-range 38000 38700 32)])
      (define r (step-live-bot-runtime!
                 rt-60p
                 (hash 'frame f 'race 'Protoss 'enemy-race 'Protoss
                       'minerals 2000 'gas 1000 'supply-used 168 'supply-cap 200
                       'map-width 200.0 'map-height 200.0
                       'base-x 32.0 'base-y 32.0 'natural-x 58.0 'natural-y 32.0 'enemy-x 160.0 'enemy-y 160.0
                       'expansion-pads exp-pads-60 'ally-buildings ally-bldgs-60 'ally-units ally-army-60
                       'enemy-units e-14-m60 'enemy-buildings e-3nex-6can 'mineral-patches mps-60)))
      (set! pairs-60p (cons (cons f (hash-ref r 'fairplay-step-result)) pairs-60p)))
    (check-true (hash-ref (rt-endgame-sweep-state rt-60p) 'sweep-active? #f)
                "W60-P1-4A: Past 28:00 multi-base turtle (<=1500 mobile val, >=3.0x) activates winning-endgame-sweep-active?")
    (define aud-60p
      (audit-event-trace-fairplay
       (controller-step-results->trace-events (reverse pairs-60p) #:initial-cam-xy '(32.0 . 32.0))
       38732 #:initial-cam-xy '(32.0 . 32.0) #:strict-bot? #t))
    (check-equal? (hash-ref (hash-ref aud-60p 'metrics) 'offscreen_viewport_violations) 0 "W60-P1-4A Sweep: 0 FP-8 off-screen")
    (check-equal? (hash-ref (hash-ref aud-60p 'metrics) 'drill_stack_violations) 0 "W60-P1-4A Sweep: 0 FP-4 drill stacks")
    (check-equal? (hash-ref (hash-ref aud-60p 'metrics) 'decel_skips) 0 "W60-P1-4A Sweep: 0 decel skips")
    ;; (b) Negative guard: Past 28:00 vs 3-base enemy with intact 16 Stalkers (32 sup >=12, 2800v > 1500) must NOT sweep!
    (define rt-60n (make-live-bot-runtime #:race 'Protoss))
    (define e-16-stk (for/list ([i (in-range 16)]) (hash 'id (+ 99860 i) 'type 'stalker 'x (+ 150.0 (* 0.4 i)) 'y 150.0 'hp 80 'max-hp 80 'shield 80 'max-shield 80)))
    (for ([f (in-range 38000 38700 32)])
      (void (step-live-bot-runtime!
             rt-60n
             (hash 'frame f 'race 'Protoss 'enemy-race 'Protoss
                   'minerals 2000 'gas 1000 'supply-used 168 'supply-cap 200
                   'map-width 200.0 'map-height 200.0
                   'base-x 32.0 'base-y 32.0 'natural-x 58.0 'natural-y 32.0 'enemy-x 160.0 'enemy-y 160.0
                   'expansion-pads exp-pads-60 'ally-buildings ally-bldgs-60 'ally-units ally-army-60
                   'enemy-units e-16-stk 'enemy-buildings e-3nex-6can 'mineral-patches mps-60))))
    (check-false (hash-ref (rt-endgame-sweep-state rt-60n) 'sweep-active? #f)
                 "W60-P1-4A negative guard: Past 28:00 3-base enemy with >=12 mobile sup and >1500 mobile val does NOT falsely sweep"))

  ;; ===========================================================================
  ;; Wave 61 Lane 1: W61-P0-1E (#5189887) Zerg Pre-Pool Worker-Rush Surround
  ;; ===========================================================================
  (test-case "W61-P0-1E (#5189887): 14 Drones vs 12 Probes disables stale pre-Pool kite-preserve & commits healthy (>20 HP) surround with 0 FP-4/FP-8"
    (define mps-61e
      (for/list ([i (in-range 6)])
        (hash 'id (+ 99901 i) 'type 'mineral-field 'x 25.0 'y (+ 29.0 (* 1.2 i)) 'mineral-contents 1500)))
    (define (mk-61e-obs f n-healthy n-inj extra-enemies)
      (hash 'frame f 'race 'Zerg 'enemy-race 'Protoss
            'minerals 140 'gas 0 'supply-used (+ n-healthy n-inj) 'supply-cap 22
            'base-x 32.0 'base-y 32.0 'natural-x 58.0 'natural-y 32.0 'enemy-x 152.0 'enemy-y 152.0
            'mineral-patches mps-61e
            'ally-buildings (list (hash 'id 99900 'type 'hatchery 'x 32.0 'y 32.0 'z 12.0 'hp 1450.0 'max-hp 1500.0 'build-progress 1.0)
                                  (hash 'id 99899 'type 'spawning-pool 'x 35.0 'y 28.5 'z 12.0 'hp 450.0 'max-hp 900.0 'build-progress 0.40))
            'ally-units (append
                         (for/list ([i (in-range n-healthy)])
                           (hash 'id (+ 99920 i) 'type 'drone 'x (+ 33.5 (* 0.25 i)) 'y 32.5 'z 12.0 'hp 40.0 'max-hp 40.0))
                         (for/list ([i (in-range n-inj)])
                           (hash 'id (+ 99950 i) 'type 'drone 'x (+ 34.0 (* 0.3 i)) 'y 33.2 'z 12.0 'hp 8.0 'max-hp 40.0)))
            'enemy-units (append
                          (for/list ([i (in-range 12)])
                            (hash 'id (+ 99970 i) 'type 'probe 'x (+ 35.5 (* 0.20 i)) 'y 33.5 'z 12.0 'hp 20.0 'max-hp 20.0 'shield 20.0 'max-shield 20.0))
                          extra-enemies)))
    ;; (a) 14 Drones (12 healthy >20 HP + 2 injured 15 HP) vs 12 Probes with stale all-evac latch seeded:
    ;;     MUST unlatch all-evac, emit batched ATTACK (23) surround for healthy Drones & MOVE (16) pullback for injured!
    (define rt-61e1 (make-live-bot-runtime #:race 'Zerg))
    (hash-set! (rt-l2-scratch rt-61e1) 'v2-prepool-all-evac-latched? #t)
    (hash-set! (rt-l2-scratch rt-61e1) 'v2-prepool-all-evac-last-frame 956)
    (define healthy-set-61e (for/seteqv ([i (in-range 12)]) (+ 99920 i)))
    (define inj-set-61e (for/seteqv ([i (in-range 2)]) (+ 99950 i)))
    (define atk-batches-61e 0)
    (define mineral-walks-61e 0)
    (define pairs-61e '())
    (for ([f (in-range 960 1020 4)])
      (define r (step-live-bot-runtime! rt-61e1 (mk-61e-obs f 12 2 '())))
      (define fp-r (hash-ref r 'fairplay-step-result))
      (set! pairs-61e (cons (cons f fp-r) pairs-61e))
      (check-false (hash-ref (rt-l2-scratch rt-61e1) 'v2-prepool-all-evac-latched? #f)
                   "W61-P0-1E: Equal/ahead pure worker rush (12+ healthy Drones vs 12 Probes) must unlatch stale all-evac")
      (for ([cmd (in-list (fairplay-step-result-wire-unit-commands fp-r))])
        (define hs (filter (lambda (t) (set-member? healthy-set-61e t)) (fairplay-unit-cmd-unit-tags cmd)))
        (define is (filter (lambda (t) (set-member? inj-set-61e t)) (fairplay-unit-cmd-unit-tags cmd)))
        (when (and (= (fairplay-unit-cmd-ability-id cmd) 23) (>= (length hs) 4))
          (set! atk-batches-61e (add1 atk-batches-61e)))
        (when (pair? is)
          (check-true (null? hs))
          (check-equal? (list->seteqv is) inj-set-61e)
          (check-equal? (fairplay-unit-cmd-ability-id cmd) 3666)
          (check-not-false (memv (fairplay-unit-cmd-target-unit-tag cmd)
                                 (map (lambda (p) (hash-ref p 'id)) mps-61e)))
          (set! mineral-walks-61e (add1 mineral-walks-61e)))))
    (check-true (>= atk-batches-61e 1) "W61-P0-1E: Healthy >20 HP Drones (>= rushers) must emit batched ATTACK (23) surround")
    (check-true (positive? mineral-walks-61e) "Wounded Drones must mineral walk to safety")
    (check-blocked-retreat (mk-61e-obs 960 12 2 '()) inj-set-61e)
    (define aud-61e
      (audit-event-trace-fairplay
       (controller-step-results->trace-events (reverse pairs-61e) #:initial-cam-xy '(32.0 . 32.0))
       1030 #:initial-cam-xy '(32.0 . 32.0) #:worker-tags (set-union healthy-set-61e inj-set-61e) #:strict-bot? #t))
    (check-equal? (hash-ref (hash-ref aud-61e 'metrics) 'drill_stack_violations) 0 "W61-P0-1E: 0 FP-4 drill stacks")
    (check-equal? (hash-ref (hash-ref aud-61e 'metrics) 'offscreen_viewport_violations) 0 "W61-P0-1E: 0 FP-8 off-screen")
    ;; (b) Converse: strictly outnumbered (10 Drones vs 12 Probes) preserves cyclic MOVE (16) kiting with 0 ATTACK (23)!
    (define rt-61e2 (make-live-bot-runtime #:race 'Zerg))
    (define outnum-moves 0)
    (define outnum-atks 0)
    (for ([f (in-range 960 1020 4)])
      (define r (step-live-bot-runtime! rt-61e2 (mk-61e-obs f 10 0 '())))
      (for ([cmd (in-list (fairplay-step-result-wire-unit-commands (hash-ref r 'fairplay-step-result)))])
        (when (ormap (lambda (t) (and (>= t 99920) (< t 99930))) (fairplay-unit-cmd-unit-tags cmd))
          (when (= (fairplay-unit-cmd-ability-id cmd) 16) (set! outnum-moves (add1 outnum-moves)))
          (when (= (fairplay-unit-cmd-ability-id cmd) 23) (set! outnum-atks (add1 outnum-atks))))))
    (check-true (>= outnum-moves 1) "W61-P0-1E converse: Strictly outnumbered 10 Drones vs 12 Probes preserves cyclic MOVE (16) kiting")
    (check-equal? outnum-atks 0 "W61-P0-1E converse: Strictly outnumbered 10 Drones vs 12 Probes emits 0 ATTACK (23)"))

  ;; ===========================================================================
  ;; Wave 62 Lane 1: W62-P0-1A (#5189895) Pre-Pool Surround Latch & 197M Pool Miners
  ;; ===========================================================================
  (test-case "W62-P0-1A (#5189895): 15 Drones (4 injured 15 HP) vs 12 Probes stays latched in surround, mines past 197M for Pool, 0 FP-4/FP-8"
    (define mps-62a
      (for/list ([i (in-range 6)])
        (hash 'id (+ 99101 i) 'type 'mineral-field 'x 25.0 'y (+ 29.0 (* 1.2 i)) 'mineral-contents 1500)))
    (define (mk-62a-obs f n-healthy n-mid15 enemies #:mins [mins 197] #:has-pool? [has-pool? #f])
      (hash 'frame f 'race 'Zerg 'enemy-race 'Protoss
            'minerals mins 'gas 0 'supply-used (+ n-healthy n-mid15) 'supply-cap 22
            'base-x 32.0 'base-y 32.0 'natural-x 58.0 'natural-y 32.0 'enemy-x 152.0 'enemy-y 152.0
            'mineral-patches mps-62a
            'ally-buildings (append
                             (list (hash 'id 99100 'type 'hatchery 'x 32.0 'y 32.0 'z 12.0 'hp 1450.0 'max-hp 1500.0 'build-progress 1.0))
                             (if has-pool?
                                 (list (hash 'id 99099 'type 'spawning-pool 'x 35.0 'y 28.5 'z 12.0 'hp 450.0 'max-hp 900.0 'build-progress 0.40))
                                 '()))
            'ally-units (append
                         (for/list ([i (in-range n-healthy)])
                           (hash 'id (+ 99120 i) 'type 'drone 'x (+ 33.5 (* 0.25 i)) 'y 32.5 'z 12.0 'hp 40.0 'max-hp 40.0))
                         (for/list ([i (in-range n-mid15)])
                           (hash 'id (+ 99150 i) 'type 'drone 'x (+ 34.0 (* 0.30 i)) 'y 33.2 'z 12.0 'hp 17.0 'max-hp 40.0)))
            'enemy-units enemies))
    (define probes-12
      (for/list ([i (in-range 12)])
        (hash 'id (+ 99170 i) 'type 'probe 'x (+ 35.5 (* 0.20 i)) 'y 33.5 'z 12.0 'hp 20.0 'max-hp 20.0 'shield 20.0 'max-shield 20.0)))
    (define rt-62a (make-live-bot-runtime #:race 'Zerg))
    (define mid15-set (for/seteqv ([i (in-range 4)]) (+ 99150 i)))
    (define all-drones-62a (set-union (for/seteqv ([i (in-range 11)]) (+ 99120 i)) mid15-set))
    (define saw-mid15-atk? #f)
    (define saw-min-2-miners? #t)
    (define pairs-62a '())
    ;; Phase 1: 15 Drones (11 healthy + 4 at 15 HP) vs 12 Probes at 197M, Pool=NONE -> latches surround & keeps >=2 miners!
    (for ([f (in-range 960 1004 4)])
      (define r (step-live-bot-runtime! rt-62a (mk-62a-obs f 11 4 probes-12 #:mins 197 #:has-pool? #f)))
      (define fp-r (hash-ref r 'fairplay-step-result))
      (set! pairs-62a (cons (cons f fp-r) pairs-62a))
      (check-true (eq? (hash-ref (rt-l2-scratch rt-62a) 'v2-prepool-surround-latched? #f) #t)
                  "W62-P0-1A: 15 live Drones (4 at 15 HP) vs 12 Probes must latch pure-WR surround")
      (check-false (hash-ref (rt-l2-scratch rt-62a) 'v2-prepool-all-evac-latched? #f)
                   "W62-P0-1A: Latched surround must NEVER flip into all-evac kiting")
      (define leased-cnt (length (hash-ref (rt-l2-scratch rt-62a) 'v2-sticky-def-worker-tags '())))
      (when (> leased-cnt 13) ; 15 Drones - 2 miners = max 13 leased defenders while <200M & Pool=NONE
        (set! saw-min-2-miners? #f))
      (for ([cmd (in-list (fairplay-step-result-wire-unit-commands fp-r))])
        (when (and (= (fairplay-unit-cmd-ability-id cmd) 23)
                   (ormap (lambda (t) (set-member? mid15-set t)) (fairplay-unit-cmd-unit-tags cmd)))
          (set! saw-mid15-atk? #t))))
    (check-true saw-mid15-atk? "W62-P0-1A: 15 HP Drones (>10 HP threshold) must stay in surround ATTACK (23)")
    (check-true saw-min-2-miners? "W62-P0-1A: Must keep >=2 miners off leased defenders while Pool=NONE and minerals=197 (<200M)")
    ;; Phase 2: Mid-fight attrition drops to 11 Drones (7 healthy + 4 at 15 HP) vs 12 Probes -> MUST STAY LATCHED!
    (for ([f (in-range 1004 1020 4)])
      (define r (step-live-bot-runtime! rt-62a (mk-62a-obs f 7 4 probes-12 #:mins 205 #:has-pool? #f)))
      (set! pairs-62a (cons (cons f (hash-ref r 'fairplay-step-result)) pairs-62a))
      (check-true (eq? (hash-ref (rt-l2-scratch rt-62a) 'v2-prepool-surround-latched? #f) #t)
                  "W62-P0-1A: Mid-fight attrition to 11 Drones vs 12 Probes must remain latched in surround"))
    ;; Phase 3: Armed Zealot arrives -> surround latch clears cleanly!
    (define zealot-1 (hash 'id 99199 'type 'zealot 'x 37.0 'y 34.0 'z 12.0 'hp 100.0 'max-hp 100.0 'shield 50.0 'max-shield 50.0))
    (void (step-live-bot-runtime! rt-62a (mk-62a-obs 1024 7 4 (cons zealot-1 probes-12) #:mins 205 #:has-pool? #f)))
    (check-false (hash-ref (rt-l2-scratch rt-62a) 'v2-prepool-surround-latched? #f)
                 "W62-P0-1A: Armed enemy Zealot arrival must clear pure-WR surround latch")
    (define aud-62a
      (audit-event-trace-fairplay
       (controller-step-results->trace-events (reverse pairs-62a) #:initial-cam-xy '(32.0 . 32.0))
       1030 #:initial-cam-xy '(32.0 . 32.0) #:worker-tags all-drones-62a #:strict-bot? #t))
    (check-equal? (hash-ref (hash-ref aud-62a 'metrics) 'drill_stack_violations) 0 "W62-P0-1A: 0 FP-4 drill stacks")
    (check-equal? (hash-ref (hash-ref aud-62a 'metrics) 'offscreen_viewport_violations) 0 "W62-P0-1A: 0 FP-8 off-screen"))

  ;; ===========================================================================
  ;; Wave 62 Lane 1: W62-P0-1B Unfixed vc Cheese Openings
  ;; ===========================================================================
  (test-case "W62-P0-1B: pvz-32p early defense+WarpPrism, tvz-proxy-2rax forward Bunker+Fac, zvt-26d 3rd Hatch <=4:00"
    ;; (a) pvz-32p-8gate-chargelot-prism: early Zealot/Adept/Stalker strictly ahead of Twilight/Robo & WarpPrism ahead of Gateways #2..8
    (define pb-pvz8 (lookup-playbook-by-id 'pvz-32p-8gate-chargelot-prism))
    (define steps-pvz8 (bo-playbook-steps pb-pvz8))
    (define (first-idx-of steps sym)
      (define s (findf (lambda (st) (eq? (bo-step-target-sym st) sym)) steps))
      (and s (bo-step-index s)))
    (define idx-z1 (first-idx-of steps-pvz8 'zealot))
    (define idx-ad (first-idx-of steps-pvz8 'adept))
    (define idx-sk (first-idx-of steps-pvz8 'stalker))
    (define idx-tw (first-idx-of steps-pvz8 'twilight-council))
    (define idx-rb (first-idx-of steps-pvz8 'robotics-facility))
    (define idx-wp (first-idx-of steps-pvz8 'warp-prism))
    (define gate2-step (findf (lambda (st) (and (eq? (bo-step-target-sym st) 'gateway) (= (bo-step-target-count st) 2))) steps-pvz8))
    (check-true (and idx-z1 idx-ad idx-sk idx-tw idx-rb (< idx-z1 idx-tw) (< idx-ad idx-tw) (< idx-sk idx-tw) (< idx-tw idx-rb))
                "W62-P0-1B: pvz-32p must schedule Zealot+Adept+Stalker strictly ahead of Twilight/Robo")
    (check-true (and idx-wp gate2-step (< idx-wp (bo-step-index gate2-step)))
                "W62-P0-1B: pvz-32p must schedule WarpPrism strictly ahead of Gateways #2..8")
    (check-equal? (hash-ref (bo-cheese-meta-hit-trigger (bo-playbook-cheese-meta pb-pvz8)) 'key-unit-req #f) 'warp-prism
                  "W62-P0-1B: pvz-32p hit-trigger key-unit-req must be 'warp-prism")
    ;; (b) tvz-proxy-2rax-bunker: proxy-forward, enemy-natural Bunker (never mid-map), & <=2:30 bailout -> Factory recovery
    (define pb-tvz2 (lookup-playbook-by-id 'tvz-proxy-2rax-bunker))
    (check-equal? (bo-cheese-meta-proxy-kind (bo-playbook-cheese-meta pb-tvz2)) 'proxy-forward
                  "W62-P0-1B: tvz-proxy-2rax-bunker proxy-kind must target 'proxy-forward (not 'off-path-mid)")
    ;; (c) zvt-26d-roach-ravager-bust: lifts 2-base cap to 3, adds <=3:50 expand step, & releases 26-Drone cap <=4:00
    (define pb-zvt26 (lookup-playbook-by-id 'zvt-26d-roach-ravager-bust))
    (check-equal? (bo-handoff-spec-max-bases (bo-playbook-handoff pb-zvt26)) 3
                  "W62-P0-1B: zvt-26d-roach-ravager-bust handoff max-bases must allow 3rd Hatchery")
    (check-true (<= (bo-handoff-spec-worker-cap-release-sec (bo-playbook-handoff pb-zvt26)) 240.0)
                "W62-P0-1B: zvt-26d-roach-ravager-bust must release 26-Drone cap <=4:00 (240.0s)")
    (define exp3-step
      (findf (lambda (st) (and (eq? (bo-step-kind st) 'expand) (= (bo-step-target-count st) 3)))
             (bo-playbook-steps pb-zvt26)))
    (check-true (and exp3-step (<= (bo-trigger-threshold (bo-step-trigger exp3-step)) 240.0))
                "W62-P0-1B: zvt-26d-roach-ravager-bust must include <=4:00 3rd Hatchery expand step")
    ;; (d) Direct bo-executor runtime verification across all 3 vc cheese openings:
    (define (mk-62b-owm f er cb cg ew bsup bval kb ku)
      (opponent-world-summary f er cb cg cb ew 0 #f #f #f #f
                              2000 600 800 400 200 0 0 bsup bval 0 0 bsup bval 0 3 #f #f #f #f #f 0 0 ku kb))
    (define (mk-62b-inp f r er m g su sc lv mh gh rdy tot us prod rupg slots owm pb anch)
      (macro-step-input f r er m g su sc 0 lv mh gh rdy tot us prod rupg '()
                        slots (hasheq) (hasheq) #f #f owm pb anch))
    ;;     (i) pvz-32p stays active at f=5800 (4:19) on 2 bases with Robo+Twilight & commits warp-prism!
    (define st-pvz8 (make-macro-engine-state))
    (define inp-pvz8
      (mk-62b-inp 5800 'Protoss 'Zerg 350 150 38 54 0 28 4
                  (hasheq 'nexus 2 'pylon 4 'gateway 2 'assimilator 2 'cybernetics-core 1 'twilight-council 1 'robotics-facility 1)
                  (hasheq 'nexus 2 'pylon 4 'gateway 2 'assimilator 2 'cybernetics-core 1 'twilight-council 1 'robotics-facility 1)
                  (hasheq 'probe 32 'zealot 1 'adept 1 'stalker 1)
                  (hasheq 'zealot 1 'adept 1 'stalker 1)
                  '(warp-gate-research)
                  (hasheq 'worker 28 'townhall-any 2 'gateway 2 'twilight-council 1 'robotics-facility 1)
                  (mk-62b-owm 5800 'Zerg 2 2 34 10 500 (hasheq 'hatchery 2) (hasheq 'zergling 6))
                  pb-pvz8 (hasheq 'main '(32.0 . 32.0) 'natural '(58.0 . 32.0))))
    (define ldg-pvz8 (make-resource-ledger inp-pvz8))
    (define-values (w-pvz8 sc-pvz8) (build-bo-eval-world-and-scouts st-pvz8 inp-pvz8))
    (define bo-pvz8 (run-bo-executor! st-pvz8 ldg-pvz8 inp-pvz8 w-pvz8 sc-pvz8))
    (check-equal? (bo-playbook-id (bo-front-result-active-playbook (bo-exec-outcome-front-result bo-pvz8)))
                  'pvz-32p-8gate-chargelot-prism
                  "W62-P0-1B: pvz-32p must stay active past 4:15 (f=5800) while Twilight+Robo stage WarpPrism")
    (check-true (and (ormap (lambda (cr) (eq? (ledger-request-id cr) 'warp-prism))
                            (ledger-committed-requests ldg-pvz8))
                     #t)
                "W62-P0-1B: pvz-32p must commit warp-prism on ready Robo ahead of Gateways #2..8")
    ;;     (ii) tvz-proxy-2rax-bunker places Bunker near enemy natural approach (never 40..50t mid-map),
    ;;          bails at 2:25 vs defended 2-base Zerg, & prioritizes Factory once 2nd CC is started!
    (define st-tvz2-bk (make-macro-engine-state))
    (define inp-tvz2-bk
      (mk-62b-inp 2550 'Terran 'Zerg 160 0 18 23 0 17 0
                  (hasheq 'orbital-command 1 'supply-depot 2 'barracks 2)
                  (hasheq 'orbital-command 1 'supply-depot 2 'barracks 2)
                  (hasheq 'scv 17 'marine 4) (hasheq 'marine 4) '()
                  (hasheq 'worker 15 'townhall-any 1 'barracks 0)
                  (mk-62b-owm 2550 'Zerg 2 1 20 2 100 (hasheq 'hatchery 2) (hasheq 'zergling 2))
                  pb-tvz2 (hasheq 'main '(32.0 . 32.0) 'natural '(58.0 . 32.0) 'proxy '(105.0 . 105.0) 'enemy-main '(160.0 . 160.0))))
    (define ldg-tvz2-bk (make-resource-ledger inp-tvz2-bk))
    (define-values (w-tvz2-bk sc-tvz2-bk) (build-bo-eval-world-and-scouts st-tvz2-bk inp-tvz2-bk))
    (void (run-bo-executor! st-tvz2-bk ldg-tvz2-bk inp-tvz2-bk w-tvz2-bk sc-tvz2-bk))
    (define bk-cr (findf (lambda (cr) (eq? (ledger-request-id cr) 'bunker)) (ledger-committed-requests ldg-tvz2-bk)))
    (define bk-xy (and bk-cr (ledger-request-hint-xy bk-cr)))
    (check-true (and (pair? bk-xy) (<= (sqrt (+ (sqr (- (car bk-xy) 160.0)) (sqr (- (cdr bk-xy) 160.0)))) 22.0))
                (format "W62-P0-1B: tvz-proxy-2rax-bunker must target enemy-natural approach <=22t from enemy main, not mid-map (got ~a)" bk-xy))
    (define st-tvz2 (make-macro-engine-state))
    (define inp-tvz2
      (mk-62b-inp 3248 'Terran 'Zerg 250 120 24 31 0 17 3
                  (hasheq 'orbital-command 1 'supply-depot 2 'barracks 2 'refinery 1)
                  (hasheq 'orbital-command 1 'command-center 2 'supply-depot 2 'barracks 2 'refinery 1)
                  (hasheq 'scv 17 'marine 6) (hasheq 'marine 6) '()
                  (hasheq 'worker 17 'townhall-any 1 'barracks 2)
                  (mk-62b-owm 3248 'Zerg 2 1 28 6 400 (hasheq 'hatchery 2 'spine-crawler 1) (hasheq 'queen 2 'zergling 6))
                  pb-tvz2 (hasheq 'main '(32.0 . 32.0) 'natural '(58.0 . 32.0) 'proxy '(110.0 . 110.0) 'enemy-main '(160.0 . 160.0))))
    (define ldg-tvz2 (make-resource-ledger inp-tvz2))
    (define-values (w-tvz2 sc-tvz2) (build-bo-eval-world-and-scouts st-tvz2 inp-tvz2))
    (define bo-tvz2 (run-bo-executor! st-tvz2 ldg-tvz2 inp-tvz2 w-tvz2 sc-tvz2))
    (check-equal? (bo-playbook-id (bo-front-result-active-playbook (bo-exec-outcome-front-result bo-tvz2)))
                  'TvZ-REAPER-FE-111-BIO-TANK
                  "W62-P0-1B: tvz-proxy-2rax-bunker must bail cleanly by 2:25 vs defended 2-base Zerg")
    (check-true (and (ormap (lambda (cr) (eq? (ledger-request-id cr) 'factory))
                            (ledger-committed-requests ldg-tvz2))
                     #t)
                "W62-P0-1B: post-bailout Terran with 2nd CC + Refinery must immediately commit Factory <=3:10")
    ;;     (iii) W62-P0-1B / W66-P0-2: zvt-26d-roach-ravager-bust stays active at 3:50 (f=5152 < spec-hit-min-sec+40s)
    ;;           and graduates cleanly to ZvT-16-HATCH-MACRO once past spec-hit-min-sec+40s (f=7280 = 325s) vs held Terran 2-base Bunker!
    (define st-zvt26 (make-macro-engine-state))
    (define inp-zvt26
      (mk-62b-inp 5152 'Zerg 'Terran 340 120 46 56 3 20 6
                  (hasheq 'hatchery 2 'spawning-pool 1 'roach-warren 1 'extractor 2)
                  (hasheq 'hatchery 2 'spawning-pool 1 'roach-warren 1 'extractor 2)
                  (hasheq 'drone 26 'queen 2 'roach 8 'ravager 2) (hasheq 'roach 8 'ravager 2) '()
                  (hasheq 'worker 20 'larva 3 'townhall-any 2)
                  (mk-62b-owm 5152 'Terran 2 2 38 14 900 (hasheq 'orbital-command 2 'bunker 1 'factory 1) (hasheq 'marine 8 'marauder 2))
                  pb-zvt26 (hasheq 'main '(32.0 . 32.0) 'natural '(58.0 . 32.0) 'third '(32.0 . 68.0))))
    (define ldg-zvt26 (make-resource-ledger inp-zvt26))
    (define-values (w-zvt26 sc-zvt26) (build-bo-eval-world-and-scouts st-zvt26 inp-zvt26))
    (define bo-zvt26 (run-bo-executor! st-zvt26 ldg-zvt26 inp-zvt26 w-zvt26 sc-zvt26))
    (check-equal? (bo-playbook-id (bo-front-result-active-playbook (bo-exec-outcome-front-result bo-zvt26)))
                  'zvt-26d-roach-ravager-bust
                  "W66-P0-2: zvt-26d-roach-ravager-bust must NOT self-abort at 3:50 (f=5152) before spec-hit-min-sec+40s")
    (define inp-zvt26-late
      (mk-62b-inp 7280 'Zerg 'Terran 340 120 46 56 3 20 6
                  (hasheq 'hatchery 2 'spawning-pool 1 'roach-warren 1 'extractor 2)
                  (hasheq 'hatchery 2 'spawning-pool 1 'roach-warren 1 'extractor 2)
                  (hasheq 'drone 26 'queen 2 'roach 8 'ravager 2) (hasheq 'roach 8 'ravager 2) '()
                  (hasheq 'worker 20 'larva 3 'townhall-any 2)
                  (mk-62b-owm 7280 'Terran 2 2 38 14 900 (hasheq 'orbital-command 2 'bunker 1 'factory 1) (hasheq 'marine 8 'marauder 2))
                  pb-zvt26 (hasheq 'main '(32.0 . 32.0) 'natural '(58.0 . 32.0) 'third '(32.0 . 68.0))))
    (define ldg-zvt26-late (make-resource-ledger inp-zvt26-late))
    (define-values (w-zvt26-late sc-zvt26-late) (build-bo-eval-world-and-scouts st-zvt26 inp-zvt26-late))
    (define bo-zvt26-late (run-bo-executor! st-zvt26 ldg-zvt26-late inp-zvt26-late w-zvt26-late sc-zvt26-late))
    (check-equal? (bo-playbook-id (bo-front-result-active-playbook (bo-exec-outcome-front-result bo-zvt26-late)))
                  'ZvT-16-HATCH-MACRO
                  "W62-P0-1B/W66-P0-2: zvt-26d-roach-ravager-bust must graduate cleanly past spec-hit-min-sec+40s (f=7280) when Terran 2-base Bunker holds"))

  ;; ===========================================================================
  ;; Wave 62 Lane 1: W62-P0-1C (#5188648) Post-12m Terran MULE-First OC Budget
  ;; ===========================================================================
  (test-case "W62-P0-1C (#5188648): Post-12m (f=20000) <3000M Terran drops MULEs instead of burning speculative scans, while preserving anti-Cloak scan"
    (define mps-62c
      (for/list ([i (in-range 8)])
        (hash 'id (+ 98500 i) 'type 'mineral-field 'x (+ 25.0 (* 0.8 i)) 'y 32.0 'minerals 1500 'mineral-contents 1500)))
    ;; (a) f=20000 (~14:53), 400M (<3000M), 3 OCs (105e, 70e, 60e), 0 active cloak:
    ;;     MUST drop MULEs (171) on OCs and emit 0 speculative Scanner Sweeps (399), with 0 FP-8!
    (define rt-62c1 (make-live-bot-runtime #:race 'Terran))
    (define obs-62c-base
      (hash 'frame 20000 'race 'Terran 'enemy-race 'Protoss
            'minerals 400 'gas 200 'supply-used 130 'supply-cap 160 'enemy-confirmed-bases 1
            'base-x 32.0 'base-y 32.0 'natural-x 54.0 'natural-y 34.0 'enemy-x 160.0 'enemy-y 160.0
            'expansion-pads '((32.0 . 32.0) (54.0 . 34.0) (136.0 . 158.0) (160.0 . 160.0))
            'mineral-patches mps-62c
            'ally-buildings (list (hash 'id 98201 'type 'orbital-command 'x 32.0 'y 32.0 'hp 1500 'max-hp 1500 'energy 105.0 'build-progress 1.0)
                                  (hash 'id 98202 'type 'orbital-command 'x 54.0 'y 34.0 'hp 1500 'max-hp 1500 'energy 70.0 'build-progress 1.0)
                                  (hash 'id 98203 'type 'orbital-command 'x 32.0 'y 56.0 'hp 1500 'max-hp 1500 'energy 60.0 'build-progress 1.0)
                                  (hash 'id 98204 'type 'barracks 'x 36.0 'y 36.0 'hp 1000 'max-hp 1000 'build-progress 1.0))
            'ally-units (append (for/list ([i (in-range 16)]) (hash 'id (+ 98210 i) 'type 'scv 'x 30.0 'y 32.0 'hp 45 'max-hp 45))
                                (list (hash 'id 98250 'type 'siege-tank-sieged 'x 70.0 'y 70.0 'z 8.0 'hp 175 'max-hp 175 'sieged #t)))
            'enemy-units (list (hash 'id 98290 'type 'stalker 'x 70.0 'y 82.0 'z 10.0 'hp 80 'max-hp 80 'shield 80 'max-shield 80))))
    (define init-62c
      (step-live-bot-runtime!
       rt-62c1
       (hash-set* obs-62c-base 'frame 19980 'enemy-units '()
                  'ally-units (for/list ([i (in-range 16)]) (hash 'id (+ 98210 i) 'type 'scv 'x 30.0 'y 32.0 'hp 45 'max-hp 45))
                  'ally-buildings (list (hash 'id 98201 'type 'orbital-command 'x 32.0 'y 32.0 'hp 1500 'max-hp 1500 'energy 20.0 'build-progress 1.0)
                                        (hash 'id 98202 'type 'orbital-command 'x 54.0 'y 34.0 'hp 1500 'max-hp 1500 'energy 20.0 'build-progress 1.0)
                                        (hash 'id 98203 'type 'orbital-command 'x 32.0 'y 56.0 'hp 1500 'max-hp 1500 'energy 20.0 'build-progress 1.0)
                                        (hash 'id 98204 'type 'barracks 'x 36.0 'y 36.0 'hp 1000 'max-hp 1000 'build-progress 1.0)))))
    (define fb-62c0 (fairplay-step-result-feedback (hash-ref init-62c 'fairplay-step-result)))
    (define cam-62c0 (cons (attention-feedback-cam-x fb-62c0) (attention-feedback-cam-y fb-62c0)))
    (define mule-tags-62c (mutable-seteqv))
    (define spec-scans-62c 0)
    (define pairs-62c '())
    (for ([f (in-range 20000 20052 4)])
      (define r (step-live-bot-runtime! rt-62c1 (hash-set obs-62c-base 'frame f)))
      (define fp-r (hash-ref r 'fairplay-step-result))
      (set! pairs-62c (cons (cons f fp-r) pairs-62c))
      (for ([c (in-list (fairplay-step-result-wire-unit-commands fp-r))])
        (when (= (fairplay-unit-cmd-ability-id c) 171)
          (for ([t (in-list (fairplay-unit-cmd-unit-tags c))]) (set-add! mule-tags-62c t)))
        (when (= (fairplay-unit-cmd-ability-id c) 399)
          (set! spec-scans-62c (add1 spec-scans-62c)))))
    (check-equal? spec-scans-62c 0 "W62-P0-1C: Post-12m (f=20000) <3000M Terran must emit 0 speculative scans (399)")
    (check-true (>= (set-count mule-tags-62c) 2)
                (format "W62-P0-1C: Post-12m (f=20000) <3000M Terran must drop MULEs (171) across OCs (got ~s)" (set->list mule-tags-62c)))
    (define aud-62c
      (audit-event-trace-fairplay
       (controller-step-results->trace-events (reverse pairs-62c) #:initial-cam-xy cam-62c0)
       20056 #:initial-cam-xy cam-62c0 #:strict-bot? #t))
    (check-equal? (hash-ref (hash-ref aud-62c 'metrics) 'offscreen_viewport_violations) 0
                  "W62-P0-1C must produce 0 FP-8 off-screen viewport violations")
    ;; (b) f=20000, 400M, active cloaked DT (cloak=1): emergency anti-Cloak Scanner Sweep (399) fires immediately!
    (define rt-62c2 (make-live-bot-runtime #:race 'Terran))
    (define saw-cloak-scan-62c? #f)
    (for ([f '(19996 20000 20004 20008 20012)])
      (define r
        (step-live-bot-runtime!
         rt-62c2
         (hash 'frame f 'race 'Terran 'enemy-race 'Protoss
               'minerals 400 'gas 150 'supply-used 120 'supply-cap 150
               'base-x 32.0 'base-y 32.0 'natural-x 54.0 'natural-y 34.0 'enemy-x 160.0 'enemy-y 160.0
               'mineral-patches mps-62c
               'ally-buildings (list (hash 'id 98301 'type 'orbital-command 'x 32.0 'y 32.0 'hp 1500 'max-hp 1500 'energy 65.0 'build-progress 1.0)
                                     (hash 'id 98302 'type 'orbital-command 'x 54.0 'y 34.0 'hp 1500 'max-hp 1500 'energy 55.0 'build-progress 1.0)
                                     (hash 'id 98303 'type 'orbital-command 'x 32.0 'y 56.0 'hp 1500 'max-hp 1500 'energy 55.0 'build-progress 1.0))
               'ally-units (for/list ([i (in-range 4)]) (hash 'id (+ 98401 i) 'type 'marine 'x (+ 34.0 (* 0.5 i)) 'y 34.0 'hp 45 'max-hp 45))
               'enemy-units (list (hash 'id 98901 'type 'dark-templar 'x 36.0 'y 34.0 'hp 40 'max-hp 40 'shield 80 'max-shield 80 'cloak 1 'detected? #f)))))
      (for ([c (in-list (fairplay-step-result-wire-unit-commands (hash-ref r 'fairplay-step-result)))])
        (when (= (fairplay-unit-cmd-ability-id c) 399) (set! saw-cloak-scan-62c? #t))))
    (check-true saw-cloak-scan-62c?
                "W62-P0-1C: Post-12m (f=20000) <3000M Terran must preserve immediate L66-MS-4c anti-Cloak Scanner Sweep (399)"))

  ;; ===========================================================================
  ;; Wave 64 Lane W64-P0-2 (#5188635, #5190051, #5190050):
  ;;   1. LotV Armory Plating 2297/2298/2299 global-hotkey dispatch
  ;;   2. Live W63 FP8 Regression (#5190051): live-combat-army-count parity,
  ;;      AUDIT-COMBAT-ARMY-FLOOR=6 protection, SMART=1 combat batching, & <=16t coalescing
  ;;   3. Zerg Pre-Pool Probe-Rush Single-Drone Trickle Fix (#5190050)
  ;; ===========================================================================
  (test-case "W64-P0-2/W66-P0-2 (#5188635/#5187627): Armory Vehicle & Ship Plating resolves to SC2 4.10.0 864/865/866 primary, keeps BOTH 864..866 & 2297..2299 as 'global-hotkey, & dispatches off-screen"
    (check-equal? (resolve-symbol-ability-id 'research 'terran-vehicle-and-ship-plating-1) 864)
    (check-equal? (resolve-symbol-ability-id 'research 'terran-vehicle-and-ship-plating-2) 865)
    (check-equal? (resolve-symbol-ability-id 'research 'terran-vehicle-and-ship-plating-3) 866)
    (for ([ab-id '(864 865 866 2297 2298 2299 3700)])
      (check-true (set-member? GLOBAL-HOTKEY-NONE-IDS ab-id)
                  (format "W66-P0-2: Armory Plating ~a must be in GLOBAL-HOTKEY-NONE-IDS" ab-id))
      (check-equal? (classify-ability-locality ab-id 'none) 'global-hotkey
                    (format "W66-P0-2: Armory Plating ~a must classify as 'global-hotkey (not 'viewport-screen)" ab-id)))
    ;; Bound Armory off-screen at (32, 32) while camera is at (120, 120) dispatches 864 immediately!
    (define ctrl-arm (make-human-attention-controller #:profile (make-pro-fairplay-profile 'Terran)
                                                      #:initial-cam-x 120.0 #:initial-cam-y 120.0))
    (attention-controller-bind-control-group! ctrl-arm 5 '(96401))
    (define fp-arm
      (build-frame-perception
       12000 '()
       (list (hash 'id 96401 'type 'armory 'x 32.0 'y 32.0 'hp 750 'max-hp 750 'build-progress 1.0))
       '() '() #:race 'Terran))
    (define ord-arm (macro-order 'research 'terran-vehicle-and-ship-plating-1 1 'T2-macro 'armory #f 100 100 0))
    (define icmds-arm (macro-order->intent-cmds ord-arm '(96401) #:target-xy '(32.0 . 32.0)))
    (check-equal? (length icmds-arm) 1)
    (check-equal? (intent-cmd-ability-id (car icmds-arm)) 864)
    (define step-arm (step-human-attention-controller! ctrl-arm fp-arm 12000 icmds-arm))
    (check-true (and (ormap (lambda (c) (= (fairplay-unit-cmd-ability-id c) 864))
                            (fairplay-step-result-wire-unit-commands step-arm))
                     #t)
                "W66-P0-2: Off-screen CG-bound Armory must emit SC2 4.10.0 plating 864 via global hotkey"))

  (test-case "W64-P0-2 (#5190051): FP8 live-combat-army-count parity, >=6 sub-4 batch guard, SMART=1 combat batching & <=16t coalescing"
    ;; (a) live-combat-army-count 1-for-1 parity with audit-human-fairplay.rkt true-combat-type-names:
    ;;     counts burrowed Widow Mines/Lurkers/Roaches/Infestors, combat casters, & warping Gateway units,
    ;;     while excluding Queens, Medivacs, Observers, Overlords, and workers!
    (define fp-parity
      (build-frame-perception
       6000
       (list (hash 'id 96501 'type 'marine 'x 80.0 'y 80.0 'hp 45 'max-hp 45)
             (hash 'id 96502 'type 'widow-mine-burrowed 'x 81.0 'y 80.0 'hp 90 'max-hp 90)
             (hash 'id 96503 'type 'lurker-burrowed 'x 82.0 'y 80.0 'hp 200 'max-hp 200)
             (hash 'id 96504 'type 'roach-burrowed 'x 83.0 'y 80.0 'hp 145 'max-hp 145)
             (hash 'id 96505 'type 'infestor-burrowed 'x 84.0 'y 80.0 'hp 90 'max-hp 90)
             (hash 'id 96506 'type 'ghost 'x 85.0 'y 80.0 'hp 100 'max-hp 100)
             (hash 'id 96507 'type 'stalker 'x 86.0 'y 80.0 'hp 80 'max-hp 80 'build-progress 0.50) ; warping Gateway unit
             ;; Excluded non-combat types (must NOT inflate count)
             (hash 'id 96520 'type 'queen 'x 78.0 'y 80.0 'hp 175 'max-hp 175)
             (hash 'id 96521 'type 'medivac 'x 78.5 'y 80.0 'hp 150 'max-hp 150)
             (hash 'id 96522 'type 'observer 'x 79.0 'y 80.0 'hp 40 'max-hp 40)
             (hash 'id 96523 'type 'scv 'x 79.5 'y 80.0 'hp 45 'max-hp 45))
       '() '() '() #:race 'Terran))
    (check-equal? (live-combat-army-count fp-parity) 7
                  "W64-P0-2: live-combat-army-count must count burrowed combat units, combat casters, & warping units (7) while excluding Queen/Medivac/Observer/SCV")
    ;; Genuine caster/scout exemption in NON-STRAGGLER-UNIT-SYMS preserved
    (check-true (set-member? NON-STRAGGLER-UNIT-SYMS 'ghost))
    (check-true (set-member? NON-STRAGGLER-UNIT-SYMS 'infestor-burrowed))

    ;; (b) Exact #5190051 repro at live-combat-cnt = 6 (4 Marines + 1 Viking + 1 burrowed WidowMine):
    ;;     standalone 2-tag MOVE (16) and 2-tag SMART (1) commands MUST be withheld before a >=4-tag batch,
    ;;     and two nearby 2-tag batches (14.5t <= 16.0t) MUST coalesce into a single 4-tag batch!
    (define fp-5190051
      (build-frame-perception
       10512
       (list (hash 'id 96601 'type 'marine 'x 80.0 'y 80.0 'hp 45 'max-hp 45)
             (hash 'id 96602 'type 'marine 'x 80.5 'y 80.0 'hp 45 'max-hp 45)
             (hash 'id 96603 'type 'marine 'x 81.0 'y 80.0 'hp 45 'max-hp 45)
             (hash 'id 96604 'type 'marine 'x 81.5 'y 80.0 'hp 45 'max-hp 45)
             (hash 'id 96605 'type 'viking-fighter 'x 82.0 'y 80.0 'hp 135 'max-hp 135)
             (hash 'id 96606 'type 'widow-mine-burrowed 'x 82.5 'y 80.0 'hp 90 'max-hp 90))
       '() '() '() #:race 'Terran))
    (check-equal? (live-combat-army-count fp-5190051) 6)
    (define ctrl-fp8 (make-human-attention-controller #:profile (make-pro-fairplay-profile 'Terran)
                                                      #:initial-cam-x 82.0 #:initial-cam-y 80.0))
    ;; Step 1: Standalone 2-tag MOVE (16) at live=6 with tot8=0 MUST be withheld!
    (define r-2u-move
      (step-human-attention-controller!
       ctrl-fp8 fp-5190051 10512
       (list (make-intent-cmd #:source 'tactical-viewport #:priority 2 #:squad-or-group-id 'main-army
                              #:unit-tags '(96601 96605) #:ability-id 16
                              #:target-kind 'point #:target-x 86.0 #:target-y 80.0))))
    (check-equal? (length (fairplay-step-result-wire-unit-commands r-2u-move)) 0
                  "W64-P0-2: Standalone 2-tag MOVE at live-combat=6 must be withheld before >=4-tag batch")
    ;; Step 2: Standalone 2-tag SMART (1) at live=6 with tot8=0 MUST also be withheld!
    (define r-2u-smart
      (step-human-attention-controller!
       ctrl-fp8 fp-5190051 10536
       (list (make-intent-cmd #:source 'tactical-viewport #:priority 2 #:squad-or-group-id 'main-army
                              #:unit-tags '(96602 96603) #:ability-id 1
                              #:target-kind 'point #:target-x 87.0 #:target-y 80.0))))
    (check-equal? (length (fairplay-step-result-wire-unit-commands r-2u-smart)) 0
                  "W64-P0-2: Standalone 2-tag SMART (1) combat move at live-combat=6 must be withheld")
    ;; Step 3: Two 2-tag combat batches separated by 14.5t (<= 16.0t) at live-combat=8 coalesce into ONE 4-tag batch!
    (define fp-coal16
      (build-frame-perception
       10560
       (list (hash 'id 96601 'type 'marine 'x 80.0 'y 80.0 'hp 45 'max-hp 45)
             (hash 'id 96602 'type 'marine 'x 80.5 'y 80.0 'hp 45 'max-hp 45)
             (hash 'id 96603 'type 'marine 'x 81.0 'y 80.0 'hp 45 'max-hp 45)
             (hash 'id 96604 'type 'marine 'x 81.5 'y 80.0 'hp 45 'max-hp 45)
             (hash 'id 96605 'type 'viking-fighter 'x 82.0 'y 80.0 'hp 135 'max-hp 135)
             (hash 'id 96606 'type 'widow-mine-burrowed 'x 82.5 'y 80.0 'hp 90 'max-hp 90)
             (hash 'id 96607 'type 'marine 'x 83.0 'y 80.0 'hp 45 'max-hp 45)
             (hash 'id 96608 'type 'marine 'x 83.5 'y 80.0 'hp 45 'max-hp 45))
       '() '() '() #:race 'Terran))
    (define r-coal16
      (step-human-attention-controller!
       ctrl-fp8 fp-coal16 10560
       (list (make-intent-cmd #:source 'tactical-viewport #:priority 2 #:squad-or-group-id 'main-army
                              #:unit-tags '(96601 96602) #:ability-id 16
                              #:target-kind 'point #:target-x 75.0 #:target-y 80.0)
             (make-intent-cmd #:source 'tactical-viewport #:priority 2 #:squad-or-group-id 'harass-prong-a
                              #:unit-tags '(96603 96604) #:ability-id 1
                              #:target-kind 'point #:target-x 89.5 #:target-y 80.0))))
    (define coal-cmds (fairplay-step-result-wire-unit-commands r-coal16))
    (check-equal? (length coal-cmds) 1
                  "W64-P0-2: Two 2-tag combat batches separated by 14.5t (<=16t) must coalesce into 1 batch")
    (check-equal? (length (fairplay-unit-cmd-unit-tags (car coal-cmds))) 4
                  "W64-P0-2: Coalesced 2+2 combat batch must carry all 4 unit tags")
    ;; Verify strict FP8 audit on the emitted trace: avg_combat_batch_tags >= 4.0 and 0.0% single-unit!
    (define aud-5190051
      (audit-event-trace-fairplay
       (controller-step-results->trace-events
        (list (cons 10512 r-2u-move) (cons 10536 r-2u-smart) (cons 10560 r-coal16))
        #:initial-cam-xy '(82.0 . 80.0))
       10600 #:initial-cam-xy '(82.0 . 80.0)
       #:combat-tags (seteqv 96601 96602 96603 96604 96605 96606 96607 96608)
       #:combat-army-count 8 #:strict-bot? #t))
    (check-true (hash-ref (hash-ref aud-5190051 'gates) 'FP8_VIEWPORT_LOCALITY_AND_BATCHING)
                "W64-P0-2: Replayed #5190051 trace must PASS FP8_VIEWPORT_LOCALITY_AND_BATCHING")
    (check-true (>= (hash-ref (hash-ref aud-5190051 'metrics) 'avg_combat_batch_tags) 4.0))
    (check-equal? (hash-ref (hash-ref aud-5190051 'metrics) 'single_unit_combat_pct) 0.0))

  (test-case "W64-P0-2 (#5190050): Zerg pre-Pool Probe-rush holds mineral line vs 15.6t kiting Probes (0 trickle), launches cohesive >=8-Drone surround <=8.5t, & disengages when >=4 Probes kite >11t"
    (define mps-50
      (for/list ([i (in-range 6)])
        (hash 'id (+ 96701 i) 'type 'mineral-field 'x (+ 124.0 (* 0.5 i)) 'y 42.0 'mineral-contents 1500)))
    (define (mk-50-obs f drones probes #:mins [mins 180] #:has-pool? [has-pool? #t])
      (hash 'frame f 'race 'Zerg 'enemy-race 'Protoss
            'minerals mins 'gas 0 'supply-used (length drones) 'supply-cap 22
            'base-x 124.0 'base-y 48.0 'natural-x 102.0 'natural-y 48.0 'enemy-x 32.0 'enemy-y 150.0
            'mineral-patches mps-50
            'ally-buildings (append
                             (list (hash 'id 96700 'type 'hatchery 'x 124.0 'y 48.0 'z 12.0 'hp 1500.0 'max-hp 1500.0 'build-progress 1.0))
                             (if has-pool?
                                 (list (hash 'id 96699 'type 'spawning-pool 'x 127.0 'y 52.0 'z 12.0 'hp 450.0 'max-hp 900.0 'build-progress 0.40))
                                 '()))
            'ally-units drones
            'enemy-units probes))
    (define rt-50 (make-live-bot-runtime #:race 'Zerg))
    (define drones-home
      (for/list ([i (in-range 14)])
        (hash 'id (+ 96720 i) 'type 'drone 'x (+ 123.0 (* 0.35 i)) 'y 44.5 'z 12.0 'hp 40.0 'max-hp 40.0)))
    (define drone-set-50 (for/seteqv ([i (in-range 14)]) (+ 96720 i)))
    ;; (a) 11 Probes camping/kiting at (111, 55) = 14.8..15.6t from Hatchery (124, 48):
    ;;     MUST NOT latch surround, MUST lease 0 chasing Drones, MUST emit 0 ATTACK (23) trickle orders!
    (define probes-15t
      (for/list ([i (in-range 11)])
        (hash 'id (+ 96760 i) 'type 'probe 'x (+ 110.5 (* 0.25 i)) 'y 55.0 'z 12.0
              'hp 20.0 'max-hp 20.0 'shield 20.0 'max-shield 20.0)))
    (define far-atk-cmds 0)
    (define pairs-50 '())
    (for ([f (in-range 1000 1044 4)])
      (define r (step-live-bot-runtime! rt-50 (mk-50-obs f drones-home probes-15t #:mins 180 #:has-pool? #f)))
      (define fp-r (hash-ref r 'fairplay-step-result))
      (set! pairs-50 (cons (cons f fp-r) pairs-50))
      (check-false (hash-ref (rt-l2-scratch rt-50) 'v2-prepool-surround-latched? #f)
                   "W64-P0-2: Probes kiting at 15.6t (>8.5t) must NOT latch pre-Pool surround")
      (check-equal? (length (hash-ref (rt-l2-scratch rt-50) 'v2-sticky-def-worker-tags '())) 0
                    "W64-P0-2: Probes kiting at 15.6t must NOT lease any Drones to trickle out")
      (for ([cmd (in-list (fairplay-step-result-wire-unit-commands fp-r))])
        (when (and (= (fairplay-unit-cmd-ability-id cmd) 23)
                   (ormap (lambda (t) (set-member? drone-set-50 t)) (fairplay-unit-cmd-unit-tags cmd)))
          (set! far-atk-cmds (add1 far-atk-cmds)))))
    (check-equal? far-atk-cmds 0 "W64-P0-2: Zero Drone ATTACK (23) orders when Probes kite outside 8.5t")

    ;; (b) Probes commit inside <=8.5t of Hatchery / morphing Spawning Pool (127, 52):
    ;;     MUST latch cohesive surround, keep >=2 miners when Pool=NONE & mins=180 (<200M),
    ;;     and emit ONLY cohesive >=8-Drone ATTACK (23) batches (zero 1..3-Drone trickles)!
    (define probes-close-50
      (for/list ([i (in-range 11)])
        (hash 'id (+ 96760 i) 'type 'probe 'x (+ 125.0 (* 0.20 i)) 'y 51.0 'z 12.0
              'hp 20.0 'max-hp 20.0 'shield 20.0 'max-shield 20.0)))
    (define cohesive-8plus-atks 0)
    (define small-trickle-atks 0)
    (for ([f (in-range 1044 1084 4)])
      (define r (step-live-bot-runtime! rt-50 (mk-50-obs f drones-home probes-close-50 #:mins 180 #:has-pool? #f)))
      (define fp-r (hash-ref r 'fairplay-step-result))
      (set! pairs-50 (cons (cons f fp-r) pairs-50))
      (check-true (eq? (hash-ref (rt-l2-scratch rt-50) 'v2-prepool-surround-latched? #f) #t)
                  "W64-P0-2: 11 Probes inside <=8.5t vs 14 Drones must latch cohesive surround")
      (define leased-cnt (length (hash-ref (rt-l2-scratch rt-50) 'v2-sticky-def-worker-tags '())))
      (check-true (and (>= leased-cnt 8) (<= leased-cnt 12))
                  (format "W64-P0-2: Must pull >=8 cohesive Drones while keeping >=2 miners <200M (got ~a)" leased-cnt))
      (for ([cmd (in-list (fairplay-step-result-wire-unit-commands fp-r))])
        (when (= (fairplay-unit-cmd-ability-id cmd) 23)
          (define ds (filter (lambda (t) (set-member? drone-set-50 t)) (fairplay-unit-cmd-unit-tags cmd)))
          (when (pair? ds)
            (if (>= (length ds) 8)
                (set! cohesive-8plus-atks (add1 cohesive-8plus-atks))
                (set! small-trickle-atks (add1 small-trickle-atks)))))))
    (check-true (>= cohesive-8plus-atks 1) "W64-P0-2: Must emit cohesive >=8-Drone ATTACK (23) batch when Probes enter <=8.5t")
    (check-equal? small-trickle-atks 0 "W64-P0-2: Must emit ZERO <8-Drone trickle ATTACK (23) orders")

    ;; (c) Probes kite back out past >11.0t (to 15.6t) with >=4 Probes alive:
    ;;     MUST immediately clear surround latch, release all Drones as a group, & keep 0 FP-4 / 0 FP-8!
    (define drones-drifted
      (for/list ([i (in-range 14)])
        (hash 'id (+ 96720 i) 'type 'drone 'x (+ 115.0 (* 0.30 i)) 'y 51.0 'z 12.0 'hp 40.0 'max-hp 40.0 'order-ability-id 23)))
    (define saw-group-recall? #f)
    (for ([f (in-range 1084 1120 4)])
      (define r (step-live-bot-runtime! rt-50 (mk-50-obs f drones-drifted probes-15t #:mins 80 #:has-pool? #t)))
      (define fp-r (hash-ref r 'fairplay-step-result))
      (set! pairs-50 (cons (cons f fp-r) pairs-50))
      (check-false (hash-ref (rt-l2-scratch rt-50) 'v2-prepool-surround-latched? #f)
                   "W64-P0-2: >=4 Probes kiting out past 11.0t must clear surround latch immediately")
      (check-equal? (length (hash-ref (rt-l2-scratch rt-50) 'v2-sticky-def-worker-tags '())) 0
                    "W64-P0-2: Disengaging surround must release all leased Drones as a group")
      (for ([cmd (in-list (fairplay-step-result-wire-unit-commands fp-r))])
        (when (and (= (fairplay-unit-cmd-ability-id cmd) 3666)
                   (ormap (lambda (t) (set-member? drone-set-50 t)) (fairplay-unit-cmd-unit-tags cmd)))
          (set! saw-group-recall? #t))))
    (check-true saw-group-recall? "W64-P0-2: Disengaged Drones must immediately recall to Hatchery minerals as a group")
    (define aud-50
      (audit-event-trace-fairplay
       (controller-step-results->trace-events (reverse pairs-50) #:initial-cam-xy '(124.0 . 48.0))
       1140 #:initial-cam-xy '(124.0 . 48.0) #:worker-tags drone-set-50 #:strict-bot? #t))
    (check-equal? (hash-ref (hash-ref aud-50 'metrics) 'drill_stack_violations) 0 "W64-P0-2: 0 FP-4 drill stacks")
    (check-equal? (hash-ref (hash-ref aud-50 'metrics) 'offscreen_viewport_violations) 0 "W64-P0-2: 0 FP-8 off-screen"))

  (test-case "W71-P0-B: Typed goal-directive telemetry plumbing with 0 [GOAL_NET] string regexes in lib/bot-runtime.rkt"
    (define br-src (file->string (build-path REPO-ROOT "lib" "bot-runtime.rkt")))
    (check-false (string-contains? br-src "parse-goal-net-push-hold")
                 "W71-P0-B: parse-goal-net-push-hold string regex parser must be deleted from lib/bot-runtime.rkt")
    (check-false (string-contains? br-src "#rx\"push=")
                 "W71-P0-B: Zero #rx\"push= regex parsing allowed in lib/bot-runtime.rkt")
    (check-false (string-contains? br-src "#rx\"hold=")
                 "W71-P0-B: Zero #rx\"hold= regex parsing allowed in lib/bot-runtime.rkt")

    ;; Step on f=2244 (22 * 102) so both step telemetry AND 22-frame state-log typed accessors execute
    (define rt-gd (make-live-bot-runtime #:race 'Protoss))
    (define gd-obs
      (hash 'frame 2244 'race 'Protoss 'enemy-race 'Terran
            'minerals 240 'gas 90 'supply-used 24 'supply-cap 31
            'base-x 37.0 'base-y 34.0 'natural-x 65.0 'natural-y 30.0 'enemy-x 37.0 'enemy-y 145.0
            'ally-buildings (list (hash 'id 98101 'type 'nexus 'x 37.0 'y 34.0 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0)
                                  (hash 'id 98102 'type 'pylon 'x 41.0 'y 44.0 'hp 200 'max-hp 200 'shield 200 'max-shield 200 'build-progress 1.0)
                                  (hash 'id 98103 'type 'gateway 'x 46.0 'y 42.0 'hp 500 'max-hp 500 'shield 500 'max-shield 500 'build-progress 1.0))
            'ally-units (for/list ([i (in-range 20)])
                          (hash 'id (+ 98120 i) 'type 'probe 'x (+ 34.0 (* 0.3 i)) 'y 33.0
                                'hp 20 'max-hp 20 'shield 20 'max-shield 20))))
    (define res-gd (step-live-bot-runtime! rt-gd gd-obs))
    (define tel-gd (hash-ref res-gd 'telemetry))
    (define gdir (hash-ref tel-gd 'goal-directive #f))
    (check-true (goal-directive? gdir)
                "W71-P0-B: telemetry must carry typed goal-directive struct")
    (check-true (goal-activations? (goal-directive-activations gdir))
                "W71-P0-B: goal-directive must expose typed goal-activations")
    (define p-simp (hash-ref tel-gd 'goal-posture-simplex #f))
    (define t-probs (hash-ref tel-gd 'goal-tactical-probs #f))
    (check-true (and (flvector? p-simp) (= (flvector-length p-simp) 4))
                "W71-P0-B: telemetry must carry 4-dim flvector goal-posture-simplex")
    (check-true (and (flvector? t-probs) (>= (flvector-length t-probs) 3))
                "W71-P0-B: telemetry must carry flvector goal-tactical-probs")
    (check-true (hash? (hash-ref tel-gd 'state-log #f))
                "W71-P0-B: 22-frame state-log hash must build cleanly from typed goal-directive"))

  (test-case "W71-P0-1: vc pvt-proxy-stargate-voidray non-abort progression through 220s (f=2232..4928)"
    (define rt-vc-p
      (make-live-bot-runtime #:race 'Protoss
                             #:cheese-mode? #t
                             #:cheese-profile 'pvt-proxy-stargate-voidray))
    (define mps-vcp
      (for/list ([i (in-range 8)])
        (hash 'id (+ 98200 i) 'type 'mineral-field 'x (+ 26.0 (* 0.8 i)) 'y 32.0 'minerals 1500)))
    (define home-probes-19
      (for/list ([i (in-range 19)])
        (hash 'id (+ 98220 i) 'type 'probe 'x (+ 34.0 (* 0.25 i)) 'y 33.0
              'hp 20 'max-hp 20 'shield 20 'max-shield 20 'order-ability-id 3666)))
    ;; Dedicated proxy Probe on-site at (39.0, 103.0) (> 28t from Main (37,34) & > 22t from Natural (65,30))
    (define proxy-probe-tag 98249)
    (define proxy-probe-u
      (hash 'id proxy-probe-tag 'type 'probe 'x 39.0 'y 103.0
            'hp 20 'max-hp 20 'shield 20 'max-shield 20))
    (define proxy-pylon-u
      (hash 'id 98260 'type 'pylon 'x 37.0 'y 103.0
            'hp 200 'max-hp 200 'shield 200 'max-shield 200 'build-progress 1.0))
    (define (mk-vcp-home-bldgs cyber-prog)
      (list (hash 'id 98210 'type 'nexus 'x 37.0 'y 34.0 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0)
            (hash 'id 98211 'type 'pylon 'x 41.0 'y 44.0 'hp 200 'max-hp 200 'shield 200 'max-shield 200 'build-progress 1.0)
            (hash 'id 98212 'type 'gateway 'x 46.0 'y 42.0 'hp 500 'max-hp 500 'shield 500 'max-shield 500 'build-progress 1.0)
            (hash 'id 98213 'type 'assimilator 'x 33.0 'y 30.0 'hp 450 'max-hp 450 'shield 450 'max-shield 450 'build-progress 1.0)
            (hash 'id 98214 'type 'assimilator 'x 33.0 'y 38.0 'hp 450 'max-hp 450 'shield 450 'max-shield 450 'build-progress 1.0)
            (hash 'id 98215 'type 'cybernetics-core 'x 35.0 'y 45.0 'hp 550 'max-hp 550 'shield 550 'max-shield 550 'build-progress cyber-prog)))

    ;; Stage 1 (99.6s / f=2232) & Stage 2 (100.0s / f=2240): CyberCore warping, unscouted enemy main fog prior, 0 home enemies
    (for ([f '(2232 2240 2464)])
      (void (step-live-bot-runtime!
             rt-vc-p
             (hash 'frame f 'race 'Protoss 'enemy-race 'Terran
                   'minerals 220 'gas 110 'supply-used 22 'supply-cap 31
                   'base-x 37.0 'base-y 34.0 'natural-x 65.0 'natural-y 30.0 'enemy-x 37.0 'enemy-y 145.0
                   'ally-buildings (append (mk-vcp-home-bldgs 0.72) (list proxy-pylon-u))
                   'ally-units (cons proxy-probe-u home-probes-19)
                   'enemy-units '()
                   'mineral-patches mps-vcp)))
      (check-equal? (rt-cheese-phase rt-vc-p) 'build
                    (format "W71-P0-1 Stage 1/2 (f=~a): pvt-proxy-stargate-voidray must stay in 'build" f))
      (check-equal? (live-bot-runtime-posture rt-vc-p) 'cheese-commit
                    (format "W71-P0-1 Stage 1/2 (f=~a): posture must hold 'cheese-commit (never clobbered to 'macro-expand)" f)))

    ;; Stage 3 (135.0s / f=3024 & 140.0s / f=3136): CyberCore finishing (0.94), proxy Pylon + forward proxy Probe alive on-site,
    ;; Stargate not yet placed -> must NOT graduate to 'follow-up or recall proxy Probe to home minerals!
    (for ([f '(3024 3136)])
      (define r-3
        (step-live-bot-runtime!
         rt-vc-p
         (hash 'frame f 'race 'Protoss 'enemy-race 'Terran
               'minerals 260 'gas 160 'supply-used 22 'supply-cap 31
               'base-x 37.0 'base-y 34.0 'natural-x 65.0 'natural-y 30.0 'enemy-x 37.0 'enemy-y 145.0
               'ally-buildings (append (mk-vcp-home-bldgs 0.94) (list proxy-pylon-u))
               'ally-units (cons proxy-probe-u home-probes-19)
               'enemy-units '()
               'mineral-patches mps-vcp)))
      (check-equal? (rt-cheese-phase rt-vc-p) 'build
                    (format "W71-P0-1 Stage 3 (f=~a): active proxy Pylon + CyberCore + forward Probe must keep 'build" f))
      (check-equal? (live-bot-runtime-posture rt-vc-p) 'cheese-commit
                    (format "W71-P0-1 Stage 3 (f=~a): posture must hold 'cheese-commit" f))
      (define fp-3 (hash-ref r-3 'fairplay-step-result))
      (define recalled-proxy-probe?
        (ormap (lambda (cmd)
                 (and (= (fairplay-unit-cmd-ability-id cmd) 3666)
                      (memv proxy-probe-tag (fairplay-unit-cmd-unit-tags cmd))))
               (fairplay-step-result-wire-unit-commands fp-3)))
      (check-false recalled-proxy-probe?
                   (format "W71-P0-1 Stage 3 (f=~a): proxy Probe must NOT be recalled to home minerals" f)))

    ;; 150.0s (f=3360): CyberCore complete, proxy Stargate warping (0.45)
    (define proxy-sg-warping
      (hash 'id 98261 'type 'stargate 'x 40.0 'y 103.0
            'hp 300 'max-hp 600 'shield 300 'max-shield 600 'build-progress 0.45))
    (void (step-live-bot-runtime!
           rt-vc-p
           (hash 'frame 3360 'race 'Protoss 'enemy-race 'Terran
                 'minerals 180 'gas 120 'supply-used 24 'supply-cap 39
                 'base-x 37.0 'base-y 34.0 'natural-x 65.0 'natural-y 30.0 'enemy-x 37.0 'enemy-y 145.0
                 'ally-buildings (append (mk-vcp-home-bldgs 1.0) (list proxy-pylon-u proxy-sg-warping))
                 'ally-units (append (list proxy-probe-u
                                           (hash 'id 98270 'type 'stalker 'x 48.0 'y 40.0 'hp 80 'max-hp 80 'shield 80 'max-shield 80))
                                     home-probes-19)
                 'enemy-units '()
                 'mineral-patches mps-vcp)))
    (check-equal? (rt-cheese-phase rt-vc-p) 'build "W71-P0-1 (150s): proxy Stargate warping stays in 'build")
    (check-equal? (live-bot-runtime-posture rt-vc-p) 'cheese-commit "W71-P0-1 (150s): posture stays 'cheese-commit")

    ;; 190.0s..220.0s (f=4256..4928): Proxy Stargate + Shield Battery online, Void Rays spawned -> commits & holds 'cheese-commit through 220s!
    (define proxy-sg-ready
      (hash 'id 98261 'type 'stargate 'x 40.0 'y 103.0
            'hp 600 'max-hp 600 'shield 600 'max-shield 600 'build-progress 1.0))
    (define proxy-bat-ready
      (hash 'id 98262 'type 'shield-battery 'x 38.0 'y 106.0
            'hp 150 'max-hp 150 'shield 150 'max-shield 150 'energy 100.0 'build-progress 1.0))
    (define commit-combat-units
      (list (hash 'id 98270 'type 'stalker 'x 40.0 'y 110.0 'hp 80 'max-hp 80 'shield 80 'max-shield 80)
            (hash 'id 98271 'type 'stalker 'x 41.0 'y 110.0 'hp 80 'max-hp 80 'shield 80 'max-shield 80)
            (hash 'id 98272 'type 'void-ray 'x 39.0 'y 112.0 'hp 150 'max-hp 150 'shield 100 'max-shield 100 'flying? #t)
            (hash 'id 98273 'type 'void-ray 'x 41.0 'y 112.0 'hp 150 'max-hp 150 'shield 100 'max-shield 100 'flying? #t)))
    ;; Contested enemy Terran defenders at enemy Main (37.0, 140.0) so push is actively fighting (not empty-base auto-won)
    (define enemy-defenders-140
      (append
       (for/list ([i (in-range 8)])
         (hash 'id (+ 98280 i) 'type 'marine 'x (+ 35.0 (* 0.4 i)) 'y 140.0 'hp 45 'max-hp 45))
       (list (hash 'id 98290 'type 'siege-tank 'x 37.0 'y 142.0 'hp 175 'max-hp 175)
             (hash 'id 98291 'type 'viking-fighter 'x 38.0 'y 141.0 'hp 135 'max-hp 135 'flying? #t))))
    (for ([f '(4256 4480 4928)])
      (void (step-live-bot-runtime!
             rt-vc-p
             (hash 'frame f 'race 'Protoss 'enemy-race 'Terran
                   'minerals 160 'gas 80 'supply-used 34 'supply-cap 47
                   'base-x 37.0 'base-y 34.0 'natural-x 65.0 'natural-y 30.0 'enemy-x 37.0 'enemy-y 145.0
                   'ally-buildings (append (mk-vcp-home-bldgs 1.0) (list proxy-pylon-u proxy-sg-ready proxy-bat-ready))
                   'ally-units (append (cons proxy-probe-u commit-combat-units) home-probes-19)
                   'enemy-units enemy-defenders-140
                   'mineral-patches mps-vcp)))
      (check-true (cheese-mode-active? rt-vc-p)
                  (format "W71-P0-1 (f=~a): cheese-mode-active? must remain #t through 220s" f))
      (check-true (and (memq (rt-cheese-phase rt-vc-p) '(build commit)) #t)
                  (format "W71-P0-1 (f=~a): phase must remain active ('build/'commit), got ~a" f (rt-cheese-phase rt-vc-p)))
      (check-equal? (live-bot-runtime-posture rt-vc-p) 'cheese-commit
                    (format "W71-P0-1 (f=~a): posture must remain 'cheese-commit through 220s" f))))

  (test-case "W71-P0-1: vc tvt-1base-111-tank-bunker non-abort progression through 220s (f=2232..4928)"
    (define rt-vc-t
      (make-live-bot-runtime #:race 'Terran
                             #:cheese-mode? #t
                             #:cheese-profile 'tvt-1base-111-tank-bunker))
    (define mps-vct
      (for/list ([i (in-range 8)])
        (hash 'id (+ 98300 i) 'type 'mineral-field 'x (+ 26.0 (* 0.8 i)) 'y 32.0 'minerals 1500)))
    (define home-scvs-22
      (for/list ([i (in-range 22)])
        (hash 'id (+ 98320 i) 'type 'scv 'x (+ 29.0 (* 0.25 i)) 'y 32.0
              'hp 45 'max-hp 45 'order-ability-id 3666)))
    (define (mk-vct-bldgs f)
      (append
       (list (hash 'id 98310 'type 'orbital-command 'x 32.0 'y 32.0 'hp 1500 'max-hp 1500 'energy 55.0 'build-progress 1.0)
             (hash 'id 98311 'type 'supply-depot 'x 38.0 'y 36.0 'hp 400 'max-hp 400 'build-progress 1.0)
             (hash 'id 98312 'type 'supply-depot 'x 40.0 'y 36.0 'hp 400 'max-hp 400 'build-progress 1.0)
             (hash 'id 98313 'type 'barracks 'x 42.0 'y 34.0 'hp 1000 'max-hp 1000 'build-progress 1.0)
             (hash 'id 98314 'type 'barracks-reactor 'x 44.5 'y 33.5 'hp 400 'max-hp 400 'build-progress 1.0)
             (hash 'id 98315 'type 'refinery 'x 28.0 'y 28.0 'hp 500 'max-hp 500 'build-progress 1.0)
             (hash 'id 98316 'type 'refinery 'x 28.0 'y 36.0 'hp 500 'max-hp 500 'build-progress 1.0)
             (hash 'id 98317 'type 'factory 'x 36.0 'y 40.0 'hp 1250 'max-hp 1250
                   'build-progress (if (>= f 3024) 1.0 0.65)))
       (if (>= f 3024)
           (list (hash 'id 98318 'type 'factory-techlab 'x 38.5 'y 39.5 'hp 400 'max-hp 400 'build-progress 1.0)
                 (hash 'id 98319 'type 'starport 'x 36.0 'y 44.0 'hp 1300 'max-hp 1300
                       'build-progress (if (>= f 3808) 1.0 0.55))
                 (hash 'id 98350 'type 'supply-depot 'x 42.0 'y 38.0 'hp 400 'max-hp 400 'build-progress 1.0))
           '())))
    (define (mk-vct-combat f)
      (append
       (for/list ([i (in-range (if (>= f 3808) 10 4))])
         (hash 'id (+ 98360 i) 'type 'marine 'x (+ 45.0 (* 0.3 i)) 'y 34.0 'hp 45 'max-hp 45))
       (if (>= f 3808)
           (list (hash 'id 98380 'type 'siege-tank 'x 44.0 'y 38.0 'hp 175 'max-hp 175)
                 (hash 'id 98381 'type 'siege-tank 'x 45.5 'y 38.0 'hp 175 'max-hp 175)
                 (hash 'id 98382 'type 'viking-fighter 'x 44.0 'y 40.0 'hp 135 'max-hp 135 'flying? #t))
           '())))
    (for ([f '(2232 2240 3024 3808 4480 4928)])
      (void (step-live-bot-runtime!
             rt-vc-t
             (hash 'frame f 'race 'Terran 'enemy-race 'Terran
                   'minerals 180 'gas 120 'supply-used (if (>= f 3808) 40 26) 'supply-cap (if (>= f 3024) 47 39)
                   'base-x 32.0 'base-y 32.0 'natural-x 58.0 'natural-y 32.0 'enemy-x 160.0 'enemy-y 160.0
                   'ally-buildings (mk-vct-bldgs f)
                   'ally-units (append (mk-vct-combat f) home-scvs-22)
                   'enemy-units '()
                   'mineral-patches mps-vct)))
      (check-true (cheese-mode-active? rt-vc-t)
                  (format "W71-P0-1 TvT 1-1-1 (f=~a): cheese-mode-active? must remain #t through 220s" f))
      (check-true (and (memq (rt-cheese-phase rt-vc-t) '(build commit)) #t)
                  (format "W71-P0-1 TvT 1-1-1 (f=~a): phase must remain active ('build/'commit), got ~a" f (rt-cheese-phase rt-vc-t)))
      (check-equal? (live-bot-runtime-posture rt-vc-t) 'cheese-commit
                    (format "W71-P0-1 TvT 1-1-1 (f=~a): posture must hold 'cheese-commit through 220s" f))))

  (test-case "W72-P0-3.2: Strategic Nexus Recall (<0.68x parity, >=8-sup HV floor, 12f camera-transit latch, unbound >=50e home Nexus fallback, & Mothership 142 Recall)"
    (define home-nx-low (hash 'id 99100 'type 'nexus 'x 32.0 'y 32.0 'hp 1000.0 'shield 1000.0 'energy 24.0 'build-progress 1.0))
    (define nat-nx-rdy  (hash 'id 99101 'type 'nexus 'x 56.0 'y 36.0 'hp 1000.0 'shield 1000.0 'energy 68.0 'build-progress 1.0))
    ;; (A) High-value cohort (2 Immortals = 8.0 supply, 750v) at (92, 62) -> min-nx-d = 39.1t > 30.0t (was blocked by >40t & >=14 sup & <0.45x!)
    ;; Facing 1425v Terran Bio-Tank ambush -> parity = 750 / 1425 = 0.526x (< 0.68x, >= 0.45x!), AND only unbound nat-nx-rdy (#99101) has >=50e!
    (define hv-allies
      (list (hash 'id 99201 'type 'immortal 'x 92.0 'y 62.0 'hp 200.0 'shield 100.0)
            (hash 'id 99202 'type 'immortal 'x 93.0 'y 62.0 'hp 200.0 'shield 100.0)))
    (define ambush-1425v
      (append (for/list ([i (in-range 12)])
                (hash 'id (+ 99300 i) 'type 'marine 'x (+ 99.0 (* 0.35 i)) 'y 64.0 'hp 45.0))
              (list (hash 'id 99320 'type 'siege-tank-sieged 'x 102.0 'y 65.0 'hp 175.0)
                    (hash 'id 99321 'type 'siege-tank-sieged 'x 103.0 'y 65.0 'hp 175.0)
                    (hash 'id 99322 'type 'siege-tank-sieged 'x 104.0 'y 65.0 'hp 175.0))))
    (define latch-ht (make-hasheq))
    (define dec-a
      (evaluate-protoss-nexus-strategic-recall
       #:loop 9000 #:last-recall-loop -9999
       #:base-x 32.0 #:base-y 32.0 #:nat-x 56.0 #:nat-y 36.0
       #:ally-bldgs (list home-nx-low nat-nx-rdy)
       #:ally-units hv-allies
       #:enemy-units ambush-1425v
       #:bound-cg4-tags '(99100) ; CG4 Nexus #99100 has <50e, so fallback must pick safe Natural Nexus #99101!
       #:recall-latch-ht latch-ht))
    (check-true (nexus-recall-decision? dec-a)
                "0.55x (<0.68x) parity at 39t (>30t) with 8-sup HV cohort & fallback >=50e home Nexus triggers Recall")
    (check-equal? (nexus-recall-decision-nexus-tag dec-a) 99101
                  "Falls back to safe >=50e Natural Nexus when CG4 Main Nexus lacks energy")
    (check-equal? (nexus-recall-decision-ability-id dec-a) 3757)
    (check-equal? (nexus-recall-decision-mode dec-a) 'wipe-save)

    ;; (B) 12f (0.54s) sticky camera-transit latch: at loop 9004 (+4f FairPlay camera jump),
    ;; 5-Stalker cohort (10.0 sup) loses 2 Stalkers down to 3 Stalkers (6.0 sup < 10.0 unlatched floor) -> latch MUST keep Recall alive!
    (define latch-ht-b (make-hasheq))
    (define stalkers-5
      (for/list ([i (in-range 5)])
        (hash 'id (+ 99400 i) 'type 'stalker 'x (+ 95.0 (* 0.5 i)) 'y 70.0 'hp 80.0 'shield 80.0)))
    (define ambush-heavy
      (for/list ([i (in-range 8)])
        (hash 'id (+ 99500 i) 'type 'siege-tank-sieged 'x (+ 102.0 (* 0.5 i)) 'y 72.0 'hp 175.0)))
    (define dec-b0
      (evaluate-protoss-nexus-strategic-recall
       #:loop 10000 #:base-x 32.0 #:base-y 32.0 #:nat-x 56.0 #:nat-y 36.0
       #:ally-bldgs (list nat-nx-rdy) #:ally-units stalkers-5 #:enemy-units ambush-heavy
       #:bound-cg4-tags '(99101) #:recall-latch-ht latch-ht-b))
    (check-true (nexus-recall-decision? dec-b0) "10-sup Stalker cohort latches Recall at f=10000")
    (define stalkers-3-rem (take stalkers-5 3)) ; 6.0 supply remaining during 4f camera jump!
    (define dec-b4
      (evaluate-protoss-nexus-strategic-recall
       #:loop 10004 #:base-x 32.0 #:base-y 32.0 #:nat-x 56.0 #:nat-y 36.0
       #:ally-bldgs (list nat-nx-rdy) #:ally-units stalkers-3-rem #:enemy-units ambush-heavy
       #:bound-cg4-tags '(99101) #:recall-latch-ht latch-ht-b))
    (check-true (nexus-recall-decision? dec-b4)
                "12f sticky camera-transit latch preserves Recall at +4f after losing 2 units down to 6.0 supply")
    (check-equal? (nexus-recall-decision-nexus-tag dec-b4) 99101)
    (check-equal? (nexus-recall-decision-target-x dec-b4) (nexus-recall-decision-target-x dec-b0))
    ;; At +16f (> 12f TTL), 6.0-supply non-HV cohort no longer re-triggers Recall
    (check-false
     (evaluate-protoss-nexus-strategic-recall
      #:loop 10016 #:base-x 32.0 #:base-y 32.0 #:nat-x 56.0 #:nat-y 36.0
      #:ally-bldgs (list nat-nx-rdy) #:ally-units stalkers-3-rem #:enemy-units ambush-heavy
      #:bound-cg4-tags '(99101) #:recall-latch-ht latch-ht-b)
     "Sticky recall latch expires cleanly past 12f TTL when surviving supply < unlatched floor")

    ;; (C) Mothership Mass Recall (142) when Nexus Recall is on 2912f cooldown (or 0e Nexuses) and safe Mothership sits at home!
    (define home-mothership
      (hash 'id 99600 'type 'mothership 'x 36.0 'y 36.0 'hp 350.0 'shield 350.0 'flying? #t 'build-progress 1.0))
    (define dec-ms
      (evaluate-protoss-nexus-strategic-recall
       #:loop 10500 #:last-recall-loop 9500 ; Nexus 3757 on 2912f cooldown!
       #:last-mothership-recall-loop -9999
       #:base-x 32.0 #:base-y 32.0 #:nat-x 56.0 #:nat-y 36.0
       #:ally-bldgs (list home-nx-low)
       #:ally-units (cons home-mothership stalkers-5)
       #:enemy-units ambush-heavy
       #:bound-cg4-tags '(99100)))
    (check-true (nexus-recall-decision? dec-ms) "Safe allied Mothership rescues outgunned expedition when Nexus Recall is on cooldown")
    (check-equal? (nexus-recall-decision-nexus-tag dec-ms) 99600)
    (check-equal? (nexus-recall-decision-ability-id dec-ms) 142 "Mothership Strategic Recall emits wire ability 142"))))

(unless (= (run-tests fairplay-suite) 0)
  (exit 1))
(printf "[FAIRPLAY_CONTROLLER_TESTS] ALL PASSED\n")
