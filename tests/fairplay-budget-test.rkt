#lang racket/base

;; =============================================================================
;; `tests/fairplay-budget-test.rkt`
;; Wave 41 Lane 2 (`w41-runtime-fp2-nuke`) Regression Suite:
;;   1. `FP2` 32-loop post-move decel-skip guard on unit-targeted `AbilityId.SMART` (`1`)
;;      (`#5183667`: halted-Refinery auto-resume `ab-id = 1` within `< 32f` of `MOVE 16`).
;;   2. Full-duration `320f` (`+24f` post-disappearance / `340f` cap) Nuke strike-zone
;;      persistence, `<= 15.5t` worker & `<= 13.0t` mineral/gas (`sat-gas-info`) keep-out,
;;      `<= 11.5t` tactical keep-out (with ranged `Attack 23` exception on visible `ghost`),
;;      `<= 10.5t` immobilized mode-exit (`390/2110/2097/2560/1530/1529`) before radial
;;      `13.5t` evacuation `MOVE`, and `Alert=1` `320f` Orbital `50e` reserve + fog-edge scan.
;;   3. Off-screen `CG 9` `'detector-bind` camera glance (`0.94` salience, `>= 48f` unbound,
;;      `268f` per-tag throttle) binding stranded Robo `Observers` into `CG 9` (`#5183744`).
;;   4. Post-proxy PvT/TvT handoff (`warp-gate-research` chrono target, safe home/Natural
;;      Pylon warp preference + `0.92` multi-WG bank salience, home-first `'train-batch`,
;;      `<= 1` concurrent proxy `Barracks` float-home lift cap) and `22.0t` worker-rush
;;      defender hold + `>= 1.12` (`1.18`) `'home-defense` camera salience (`#5182246`).
;; =============================================================================

(require rackunit
         rackunit/text-ui
         racket/list
         racket/math
         racket/set
         "../builds/schema.rkt"
         "../builds/registry.rkt"
         "../builds/cheese/pvt-proxy-4gate-zealot-stalker.rkt"
         "../lib/opponent-world-model.rkt"
         (only-in "../lib/sc2-placement.rkt" select-uncamped-expansion-pad)
         (only-in "../lib/macro/engine.rkt"
                  make-macro-engine-state
                  step-macro-engine!
                  macro-step-input
                  macro-step-output-orders
                  macro-step-output-posture
                  macro-order-kind
                  macro-order-sym)
         "../lib/fairplay/fairplay-types.rkt"
         "../lib/fairplay/camera-scheduler.rkt"
         "../lib/fairplay/selection-batcher.rkt"
         "../lib/fairplay/human-attention-controller.rkt"
         "../lib/tactics/tactics-types.rkt"
         "../lib/perception/frame-perception.rkt"
         (only-in "../lib/bot-runtime.rkt"
                  make-live-bot-runtime
                  step-live-bot-runtime!
                  set-rt-skip-build-order?!
                  rt-attention-controller)
         "../tools/audit-human-fairplay.rkt")

(define (dist2d x1 y1 x2 y2)
  (sqrt (+ (sqr (- x1 x2)) (sqr (- y1 y2)))))

(define (step-wire-cmds res)
  (fairplay-step-result-wire-unit-commands (hash-ref res 'fairplay-step-result)))

(define fairplay-budget-suite
  (test-suite
   "Wave 41 Fair-Play FP2 Decel Guard, 320f Nuke Keep-Out, CG 9 Detector Bind & Post-Proxy Suite"

   (test-case "Individual air escapes keep their destinations beside a ground withdrawal"
     (for ([type '(oracle raven viper)] [race '(Protoss Terran Zerg)])
       (define units
         (for/list ([tag '(1 2 3 4 5)])
           (define air? (<= tag 2))
           (define sym (if air? type 'marine))
           (hasheq 'tag tag 'id tag 'type sym 'unit-type sym 'flying? air?
                   'x (+ 64.0 tag) 'y 56.0 'hp 40.0 'max-hp 40.0 'build-progress 1.0)))
       (define fp (build-frame-perception 200 units '() '() '() #:race race))
       (define (issue second-x)
         (define ctrl (make-human-attention-controller #:profile (make-pro-fairplay-profile race)
                                                      #:initial-cam-x 66.0 #:initial-cam-y 56.0))
         (define (move mode tags x)
           (tactical-batch->intent-cmd
            (tactical-command-batch 'home-defense mode #t 'batch-move 'move tags 0 x 56.0 #f)))
         (define intents (list (move 'single-caster '(1) 75.0)
                               (move 'single-caster '(2) second-x)
                               (move 'viewport-box '(3 4 5) 62.0)))
         (fairplay-step-result-wire-unit-commands
          (step-human-attention-controller! ctrl fp 200 intents)))
       (define (points x)
         (sort (for/list ([c (in-list (issue x))])
                 (cons (fairplay-unit-cmd-target-x c) (fairplay-unit-cmd-unit-tags c)))
               < #:key car))
       (check-equal? (points 57.0) '((57.0 2) (62.0 3 4 5) (75.0 1)))
       (check-equal? (points 75.0) '((62.0 3 4 5) (75.0 1 2)))))

   ;; --------------------------------------------------------------------------
   (test-case "Attack, kite and resume the same target inside the duplicate window"
     (define tags '(1 2 3 4))
     (define prof (make-pro-fairplay-profile 'Terran))
     (define attack
       (make-intent-cmd #:source 'tactical-viewport #:squad-or-group-id 'reinforce-staging
                        #:unit-tags tags #:ability-id 23 #:target-kind 'unit #:target-unit-tag 100))
     (define (resume #:queued? [queued? #f] #:moving [moving tags] #:active [active 0]
                     #:blocked? [blocked? #f])
       (define sb (make-selection-batcher))
       (define move
         (make-intent-cmd #:source 'tactical-viewport #:squad-or-group-id 'reinforce-staging
                          #:unit-tags moving #:ability-id 16 #:target-kind 'point
                          #:target-x 26.0 #:target-y 32.0 #:queue? queued?))
       (define (issue frame it n [budget prof])
         (define fp
           (build-frame-perception
            frame (for/list ([t (in-range 1 9)])
                    (hash 'id t 'type 'marine 'x 32.0 'y 32.0 'hp 45.0 'max-hp 45.0
                          'order-ability-id (if (<= t n) 23 16)
                          'order-target-id (if (<= t n) 100 0)))
            '() (list (hash 'id 100 'type 'stalker 'x 36.0 'y 32.0 'hp 80.0 'max-hp 80.0))
            '() #:race 'Terran))
         (map fairplay-unit-cmd-ability-id
              (step-selection-batcher! sb budget fp frame (list it))))
       (check-equal? (issue 420 attack 0) '(23))
       (check-equal? (issue 424 attack 0) '())
       (check-equal? (issue 428 move 0 (if blocked? (struct-copy fairplay-profile prof [rolling-60s-apm-cap 1.0]) prof))
                     (if blocked? '() '(16)))
       (define volley (issue 436 attack active))
       (when (pair? volley) (check-equal? (issue 440 attack 0) '()))
       volley)
     (check-equal? (resume #:active 2) '(23))
     (check-equal? (resume #:active 4) '())
     (check-equal? (resume #:queued? #t) '())
     (check-equal? (resume #:moving '(5 6 7 8)) '())
     (check-equal? (resume #:blocked? #t) '()))

   (test-case "An attention trace separates the command view from a new camera destination"
     (define (step)
       (define ctrl (make-human-attention-controller #:initial-cam-x 32.0 #:initial-cam-y 32.0))
       (step-human-attention-controller!
        ctrl (build-frame-perception 200 '() '() '() '() #:race 'Terran) 200 '()
        (list (camera-bid 'main-army 80.0 80.0 1.0 #t 8))))
     (define plain (step))
     (define seen #f)
     (define traced
       (parameterize ([current-attention-observer
                       (lambda (frame x y ready? intents explicit _orders _sync _tour result)
                         (set! seen (list frame x y ready? intents (map camera-bid-region-id explicit) result)))])
         (step)))
     (check-equal? plain traced)
     (check-equal? seen (list 200 32.0 32.0 #f '() '(main-army) traced))
     (check-equal? (attention-feedback-focused-region-id (fairplay-step-result-feedback traced)) 'main-army)
     (check-true (fairplay-camera-move? (fairplay-step-result-wire-camera-action traced))))

   ;; 1. Bulletproof FP2 Decel-Skip Guard on Unit-Targeted AbilityId.SMART (1)
   ;; --------------------------------------------------------------------------
   (test-case "W41-FP2: Unit-targeted AbilityId.SMART (1) is suppressed within <32 loops of MOVE (16) and passes at >=32 loops (#5183667)"
     (define ctrl (make-human-attention-controller #:profile (make-pro-fairplay-profile 'Terran)
                                                   #:initial-cam-x 32.0 #:initial-cam-y 32.0))
     (define scv-tag 83099649)
     (define ref-tag 114032642)
     (define fp-fn
       (lambda (gl)
         (build-frame-perception
          gl
          (list (hash 'id scv-tag 'type 'scv 'x 33.0 'y 33.0 'hp 45.0 'max-hp 45.0))
          (list (hash 'id 91001 'type 'command-center 'x 32.0 'y 32.0 'hp 1500.0 'max-hp 1500.0 'build-progress 1.0)
                (hash 'id ref-tag 'type 'refinery 'x 35.0 'y 34.0 'hp 500.0 'max-hp 500.0 'build-progress 1.0))
          '() '() #:race 'Terran)))

     ;; Loop 0 unit-targeted SMART (1) split is suppressed
     (define r0
       (step-human-attention-controller!
        ctrl (fp-fn 0) 0
        (list (make-intent-cmd #:source 'macro-sat #:priority 1 #:squad-or-group-id 'base-1
                               #:unit-tags (list scv-tag) #:ability-id 1
                               #:target-kind 'unit #:target-x 35.0 #:target-y 34.0 #:target-unit-tag ref-tag))))
     (check-equal? (fairplay-step-result-wire-unit-commands r0) '())

     ;; Same-step MOVE (16) + unit-targeted SMART (1) suppresses SMART (1)
     (define r-same
       (step-human-attention-controller!
        ctrl (fp-fn 14700) 14700
        (list (make-intent-cmd #:source 'tactical-viewport #:priority 0 #:squad-or-group-id 'home-defense
                               #:unit-tags (list scv-tag) #:ability-id 16
                               #:target-kind 'point #:target-x 34.0 #:target-y 34.0)
              (make-intent-cmd #:source 'macro-sat #:priority 1 #:squad-or-group-id 'base-1
                               #:unit-tags (list scv-tag) #:ability-id 1
                               #:target-kind 'unit #:target-x 35.0 #:target-y 34.0 #:target-unit-tag ref-tag))))
     (check-equal? (map fairplay-unit-cmd-ability-id (fairplay-step-result-wire-unit-commands r-same)) '(16))

     ;; Exact #5183667 sequence: MOVE (16) at gl=14761 -> unit-SMART (1) at gl=14777 (+16f) & gl=14792 (+31f) blocked, gl=14793 (+32f) admitted
     (define r-14761
       (step-human-attention-controller!
        ctrl (fp-fn 14761) 14761
        (list (make-intent-cmd #:source 'tactical-viewport #:priority 0 #:squad-or-group-id 'home-defense
                               #:unit-tags (list scv-tag) #:ability-id 16
                               #:target-kind 'point #:target-x 30.0 #:target-y 31.0))))
     (check-equal? (map fairplay-unit-cmd-ability-id (fairplay-step-result-wire-unit-commands r-14761)) '(16))

     (define smart-ref-it
       (make-intent-cmd #:source 'macro-sat #:priority 1 #:squad-or-group-id 'base-1
                        #:unit-tags (list scv-tag) #:ability-id 1
                        #:target-kind 'unit #:target-x 35.0 #:target-y 34.0 #:target-unit-tag ref-tag))
     (define r-14777 (step-human-attention-controller! ctrl (fp-fn 14777) 14777 (list smart-ref-it)))
     (check-equal? (fairplay-step-result-wire-unit-commands r-14777) '()
                   "Unit-targeted SMART (1) at +16 loops after MOVE (16) must be suppressed")
     (define r-14792 (step-human-attention-controller! ctrl (fp-fn 14792) 14792 (list smart-ref-it)))
     (check-equal? (fairplay-step-result-wire-unit-commands r-14792) '()
                   "Unit-targeted SMART (1) at +31 loops after MOVE (16) must be suppressed")
     (define r-14793 (step-human-attention-controller! ctrl (fp-fn 14793) 14793 (list smart-ref-it)))
     (check-equal? (map fairplay-unit-cmd-ability-id (fairplay-step-result-wire-unit-commands r-14793)) '(1)
                   "Unit-targeted SMART (1) at +32 loops after MOVE (16) must pass")
     (check-equal? (fairplay-unit-cmd-target-unit-tag (car (fairplay-step-result-wire-unit-commands r-14793))) ref-tag)

     (define trace-evs
       (controller-step-results->trace-events
        (list (cons 14700 r-same)
              (cons 14761 r-14761)
              (cons 14777 r-14777)
              (cons 14792 r-14792)
              (cons 14793 r-14793))
        #:initial-cam-xy '(32.0 . 32.0)))
     ;; Simulate replay wire where SMART (1) on Refinery audits as 'worker-gather
     (define wire-like-evs
       (for/list ([ev (in-list trace-evs)])
         (if (and (eq? (fairplay-trace-ev-kind ev) 'cmd)
                  (= (list-ref (fairplay-trace-ev-data ev) 6) 1))
             (struct-copy fairplay-trace-ev ev
                          [data (cons 'worker-gather (cdr (fairplay-trace-ev-data ev)))])
             ev)))
     (define aud
       (audit-event-trace-fairplay wire-like-evs 14850
                                   #:initial-cam-xy '(32.0 . 32.0)
                                   #:worker-tags (seteqv scv-tag)
                                   #:strict-bot? #t))
     (check-equal? (hash-ref (hash-ref aud 'metrics) 'decel_skips) 0))

   ;; --------------------------------------------------------------------------
   ;; 2. Full-Duration 320f Nuke Keep-Out, Gas/Mineral Evac, Mode-Exit & Alert=1
   ;; --------------------------------------------------------------------------
   (test-case "W41-P0-1a: 320f Nuke zone latch (+24f fog guard), <=13.0t mineral+Refinery keep-out, and immobilized mode-exit (390/2110/2097/2560/1530)"
     (define rt-nk (make-live-bot-runtime #:race 'Terran))
     (void (step-live-bot-runtime! rt-nk (hash 'frame 4 'race 'Terran 'base-x 32.0 'base-y 32.0)))
     (define ctrl-nk (rt-attention-controller rt-nk))
     ;; Bind immobilized combat units into CG 1 so off-screen/on-screen mode-exits are legal
     (attention-controller-bind-control-group! ctrl-nk 1 '(71001 71002 71003 71004 71005))

     (define mps-nat
       (list (hash 'id 79001 'type 'mineral-field 'x 56.0 'y 32.0 'mineral-contents 1500)
             (hash 'id 79002 'type 'mineral-field 'x 56.0 'y 34.0 'mineral-contents 1500)))
     (define mps-main
       (list (hash 'id 79011 'type 'mineral-field 'x 26.0 'y 32.0 'mineral-contents 1500)
             (hash 'id 79012 'type 'mineral-field 'x 26.0 'y 34.0 'mineral-contents 1500)))
     (define bldgs-nk
       (list (hash 'id 70001 'type 'orbital-command 'x 32.0 'y 32.0 'hp 1500.0 'max-hp 1500.0 'energy 60.0 'build-progress 1.0)
             (hash 'id 70002 'type 'orbital-command 'x 60.0 'y 32.0 'hp 1500.0 'max-hp 1500.0 'energy 60.0 'build-progress 1.0)
             ;; Refinery right inside <= 13.0t of Natural Nuke strike at (62.0, 32.0)!
             (hash 'id 70003 'type 'refinery 'x 61.0 'y 35.0 'hp 500.0 'max-hp 500.0
                   'vespene-contents 1500 'assigned-harvesters 0 'ideal-harvesters 3 'build-progress 1.0)))

     (define (mk-nuke-obs f nuke-pts unsieged?)
       (define workers-nk
         (for/list ([i (in-range 8)])
           (hash 'id (+ 72001 i) 'type 'scv
                 'x (+ 58.0 (* 0.5 i)) 'y 33.0 'hp 45.0 'max-hp 45.0)))
       (define combat-nk
         (list (hash 'id 71001 'type (if unsieged? 'siege-tank 'siege-tank-sieged)
                     'x 63.0 'y 32.0 'hp 175.0 'max-hp 175.0)
               (hash 'id 71002 'type (if unsieged? 'widow-mine 'widow-mine-burrowed)
                     'x 63.5 'y 32.5 'hp 90.0 'max-hp 90.0 'burrowed (not unsieged?))
               (hash 'id 71003 'type (if unsieged? 'liberator 'liberator-ag)
                     'x 64.0 'y 32.0 'hp 180.0 'max-hp 180.0 'flying? #t)
               (hash 'id 71004 'type (if unsieged? 'lurker-mp 'lurker-mp-burrowed)
                     'x 62.5 'y 33.0 'hp 200.0 'max-hp 200.0 'burrowed (not unsieged?))
               (hash 'id 71005 'type (if unsieged? 'warp-prism 'warp-prism-phasing)
                     'x 62.0 'y 34.0 'hp 80.0 'max-hp 80.0 'shield 100.0 'max-shield 100.0 'flying? #t)
               ;; Ranged units already outside > 11.5t of (62.0, 32.0) at (47.0, 32.0) (dist = 15.0t)
               (hash 'id 73001 'type 'marine 'x 47.0 'y 32.0 'hp 45.0 'max-hp 45.0)
               (hash 'id 73002 'type 'marine 'x 47.5 'y 32.0 'hp 45.0 'max-hp 45.0)
               (hash 'id 73003 'type 'marine 'x 47.0 'y 32.5 'hp 45.0 'max-hp 45.0)
               (hash 'id 73004 'type 'marine 'x 47.5 'y 32.5 'hp 45.0 'max-hp 45.0)))
       (hash 'frame f 'race 'Terran 'enemy-race 'Terran
             'minerals 300 'gas 150 'supply-used 40 'supply-cap 62
             'mineral-harvesters 8 'vespene-harvesters 0
             'base-x 32.0 'base-y 32.0 'natural-x 60.0 'natural-y 32.0 'enemy-x 150.0 'enemy-y 150.0
             'nuke-points nuke-pts
             'mineral-patches (append mps-main mps-nat)
             'ally-buildings bldgs-nk
             'ally-units (append workers-nk combat-nk)
             'enemy-units (list (hash 'id 88001 'type 'ghost 'x 69.0 'y 32.0 'hp 100.0 'max-hp 100.0
                                      'order-ability-id 1622))))

     (define seen-exits (mutable-seteqv))
     (define nuked-gather-leaks 0)
     ;; Phase 1 (frames 6000..6012): red dot visible at (62.0, 32.0); immobilized units must emit mode-exit (390/2097/2560/2110/1530)
     (for ([f '(6000 6004 6008 6012)])
       (define r (step-live-bot-runtime! rt-nk (mk-nuke-obs f '((62.0 . 32.0)) #f)))
       (for ([c (in-list (step-wire-cmds r))])
         (define ab (fairplay-unit-cmd-ability-id c))
         (when (memv ab '(390 2097 2560 2110 1530))
           (set-add! seen-exits ab))
         (when (and (memv ab '(1 295 298 1183 3666 171))
                    (memv (fairplay-unit-cmd-target-unit-tag c) '(70003 79001 79002)))
           (set! nuked-gather-leaks (add1 nuked-gather-leaks)))))
     (check-equal? (sort (set->list seen-exits) <) '(390 1530 2097 2110 2560)
                   "All 5 immobilized modes inside <=10.5t of Nuke must emit immediate mode-exit")

     ;; Phase 2 (frames 6016..6032): red dot temporarily vanishes into fog ('nuke-points = '()) for +16..20f (<= 24f guard),
     ;; and immobilized units finished unrooting -> must STILL evacuate radially outside 11.5t and NEVER gather Refinery 70003!
     (define post-unroot-evac? #f)
     (for ([f '(6016 6020 6024 6028 6032)])
       (define r (step-live-bot-runtime! rt-nk (mk-nuke-obs f '() #t)))
       (for ([c (in-list (step-wire-cmds r))])
         (define ab (fairplay-unit-cmd-ability-id c))
         (when (and (= ab 16)
                    (ormap (lambda (t) (memv t '(71001 71002 71003 71004 71005 72001)))
                           (fairplay-unit-cmd-unit-tags c))
                    (> (dist2d (fairplay-unit-cmd-target-x c)
                               (fairplay-unit-cmd-target-y c)
                               62.0 32.0)
                       11.5))
           (set! post-unroot-evac? #t))
         (when (and (memv ab '(1 295 298 1183 3666 171))
                    (memv (fairplay-unit-cmd-target-unit-tag c) '(70003 79001 79002)))
           (set! nuked-gather-leaks (add1 nuked-gather-leaks)))))
     (check-true post-unroot-evac?
                 "Unrooted units and workers must still evacuate radially (>11.5t) during +24f post-disappearance guard")
     (check-equal? nuked-gather-leaks 0
                   "Zero gather or MULE commands may target mineral patches or Refinery within <=13.0t of active Nuke")

     ;; Phase 3 (visible across 300f calldown at frames 6048..6300): still zero gather leaks into Refinery 70003 or Nat minerals
     (for ([f (in-range 6048 6304 20)])
       (define r (step-live-bot-runtime! rt-nk (mk-nuke-obs f '((62.0 . 32.0)) #t)))
       (for ([c (in-list (step-wire-cmds r))])
         (define ab (fairplay-unit-cmd-ability-id c))
         (when (and (memv ab '(1 295 298 1183 3666 171))
                    (memv (fairplay-unit-cmd-target-unit-tag c) '(70003 79001 79002)))
           (set! nuked-gather-leaks (add1 nuked-gather-leaks)))))
     (check-equal? nuked-gather-leaks 0))

   (test-case "W41-P0-1b: Alert=1 ('alerts '(1)) 320f window reserves 50e on OrbitalCommand and emits fog-edge ScannerSweep (399)"
     (define rt-al (make-live-bot-runtime #:race 'Terran))
     (void (step-live-bot-runtime! rt-al (hash 'frame 4 'race 'Terran 'base-x 32.0 'base-y 32.0)))
     (define (mk-alert-obs f alerts)
       (hash 'frame f 'race 'Terran 'enemy-race 'Terran
             'minerals 200 'gas 100 'supply-used 28 'supply-cap 46
             'mineral-harvesters 16 'vespene-harvesters 3
             'base-x 32.0 'base-y 32.0 'natural-x 56.0 'natural-y 32.0 'enemy-x 156.0 'enemy-y 32.0
             'alerts alerts
             'nuke-points '()
             'mineral-patches (list (hash 'id 79101 'type 'mineral-field 'x 26.0 'y 32.0 'mineral-contents 1500))
             'ally-buildings (list (hash 'id 74001 'type 'orbital-command 'x 32.0 'y 32.0
                                         'hp 1500.0 'max-hp 1500.0 'energy 75.0 'build-progress 1.0)
                                   (hash 'id 74002 'type 'bunker 'x 62.0 'y 32.0
                                         'hp 400.0 'max-hp 400.0 'build-progress 1.0))
             'ally-units (for/list ([i (in-range 12)])
                           (hash 'id (+ 74101 i) 'type 'scv 'x 29.0 'y 32.0 'hp 45.0 'max-hp 45.0))))
     (define scan-fired? #f)
     (define mule-drained? #f)
     ;; Frame 7000 fires Alert=1 once; frames 7004..7024 have alerts='() (verifying 320f latch!)
     (for ([f '(7000 7004 7008 7012 7016 7020 7024)])
       (define r (step-live-bot-runtime! rt-al (mk-alert-obs f (if (= f 7000) '(1) '()))))
       (for ([c (in-list (step-wire-cmds r))])
         (when (= (fairplay-unit-cmd-ability-id c) 399)
           (set! scan-fired? #t)
           ;; Forward-most structure is Bunker at (62, 32) toward enemy (156, 32) -> fog-edge scan ~ (69.5, 32)
           (check-true (> (fairplay-unit-cmd-target-x c) 66.0)))
         (when (= (fairplay-unit-cmd-ability-id c) 171)
           (set! mule-drained? #t))))
     (check-true scan-fired? "Alert=1 with hidden red dot must emit fog-edge ScannerSweep (399)")
     (check-false mule-drained? "75e OrbitalCommand must reserve 50e for Nuke scan instead of dropping MULE (171)"))

   ;; --------------------------------------------------------------------------
   ;; 3. Off-Screen CG 9 'detector-bind Camera Glance (#5183744)
   ;; --------------------------------------------------------------------------
   (test-case "W41-P0-2: Unbound home-spawned Robo Observer (>=48f unbound) triggers 'detector-bind glance and binds into CG 9"
     (define rt-det (make-live-bot-runtime #:race 'Protoss))
     (void (step-live-bot-runtime! rt-det #:free-camera? #f (hash 'frame 4 'race 'Protoss 'base-x 32.0 'base-y 32.0)))
     (define obs-tag 81099)
     (define (mk-det-obs f)
       (hash 'frame f 'race 'Protoss 'enemy-race 'Terran
             'minerals 200 'gas 100 'supply-used 44 'supply-cap 62
             'mineral-harvesters 20 'vespene-harvesters 6
             'base-x 32.0 'base-y 32.0 'natural-x 56.0 'natural-y 32.0 'enemy-x 152.0 'enemy-y 152.0
             'mineral-patches (list (hash 'id 81901 'type 'mineral-field 'x 26.0 'y 32.0 'mineral-contents 1500))
             'ally-buildings (list (hash 'id 81001 'type 'nexus 'x 32.0 'y 32.0 'hp 1000.0 'max-hp 1000.0 'shield 1000.0 'max-shield 1000.0 'build-progress 1.0)
                                   (hash 'id 81002 'type 'robotics-facility 'x 36.0 'y 35.0 'hp 450.0 'max-hp 450.0 'shield 450.0 'max-shield 450.0 'build-progress 1.0))
             'ally-units (append
                          (for/list ([i (in-range 10)])
                            (hash 'id (+ 81101 i) 'type 'probe 'x 29.0 'y 32.0 'hp 20.0 'max-hp 20.0 'shield 20.0 'max-shield 20.0))
                          ;; Main army forward at (104, 104) pulling routine camera attention off-screen from home Robo (36, 35)
                          (for/list ([i (in-range 8)])
                            (hash 'id (+ 81201 i) 'type 'stalker 'x (+ 104.0 (* 0.5 i)) 'y 104.0
                                  'hp 80.0 'max-hp 80.0 'shield 80.0 'max-shield 80.0))
                          (list (hash 'id obs-tag 'type 'observer 'x 36.0 'y 35.0
                                      'hp 40.0 'max-hp 40.0 'shield 20.0 'max-shield 20.0 'flying? #t)))))
     (for ([f (in-range 8000 8120 8)])
       (void (step-live-bot-runtime! rt-det #:free-camera? #f (mk-det-obs f))))
     (define fb-det (attention-controller-feedback (rt-attention-controller rt-det) 8120))
     (define cg7-tags (hash-ref (attention-feedback-bound-control-group-tags fb-det) 7 '()))
     (check-true (and (memv obs-tag cg7-tags) #t)
                 "Off-screen home-spawned Observer must receive 'detector-bind glance and bind into CG 7 within <=120f"))

   ;; --------------------------------------------------------------------------
   ;; 4. Post-Proxy PvT/TvT Handoff & Worker-Rush 22.0t Hold (#5183287, #5182251, #5182246)
   ;; --------------------------------------------------------------------------
   (test-case "W41-P1-1a: pvt-proxy-4gate-zealot-stalker chronos warp-gate-research and post-proxy warps pick safe home Pylon over unescorted >30t proxy Pylon"
     (check-true (and (memq 'warp-gate-research
                            (bo-energy-hints-chrono-targets
                             (bo-playbook-energy-hints pvt-proxy-4gate-zealot-stalker)))
                      #t)
                 "pvt-proxy-4gate-zealot-stalker must include warp-gate-research in #:chrono-targets")

     (define rt-pw (make-live-bot-runtime #:race 'Protoss))
     (void (step-live-bot-runtime! rt-pw (hash 'frame 4 'race 'Protoss 'base-x 32.0 'base-y 32.0)))
     (define (mk-post-proxy-obs f)
       (hash 'frame f 'race 'Protoss 'enemy-race 'Terran
             'minerals 900 'gas 300 'supply-used 46 'supply-cap 78
             'mineral-harvesters 24 'vespene-harvesters 6
             'researched-upgrades '(warp-gate-research)
             'base-x 32.0 'base-y 32.0 'natural-x 56.0 'natural-y 32.0 'enemy-x 152.0 'enemy-y 152.0
             'mineral-patches (list (hash 'id 82901 'type 'mineral-field 'x 26.0 'y 32.0 'mineral-contents 1500))
             'ally-buildings
             (list (hash 'id 82001 'type 'nexus 'x 32.0 'y 32.0 'hp 1000.0 'max-hp 1000.0 'shield 1000.0 'max-shield 1000.0 'build-progress 1.0)
                   (hash 'id 82002 'type 'nexus 'x 56.0 'y 32.0 'hp 1000.0 'max-hp 1000.0 'shield 1000.0 'max-shield 1000.0 'build-progress 1.0)
                   (hash 'id 82003 'type 'cybernetics-core 'x 36.0 'y 35.0 'hp 550.0 'max-hp 550.0 'shield 550.0 'max-shield 550.0 'build-progress 1.0)
                   ;; Safe Natural Pylon (dist-nat <= 18.0t) vs unescorted >30.0t stranded proxy Pylon at (118.0, 116.0)
                   (hash 'id 82010 'type 'pylon 'x 54.0 'y 35.0 'hp 200.0 'max-hp 200.0 'shield 200.0 'max-shield 200.0 'build-progress 1.0)
                   (hash 'id 82011 'type 'pylon 'x 118.0 'y 116.0 'hp 200.0 'max-hp 200.0 'shield 200.0 'max-shield 200.0 'build-progress 1.0)
                   (hash 'id 82021 'type 'warp-gate 'x 35.0 'y 32.0 'hp 500.0 'max-hp 500.0 'shield 500.0 'max-shield 500.0 'build-progress 1.0 'powered? #t)
                   (hash 'id 82022 'type 'warp-gate 'x 38.0 'y 32.0 'hp 500.0 'max-hp 500.0 'shield 500.0 'max-shield 500.0 'build-progress 1.0 'powered? #t)
                   (hash 'id 82023 'type 'warp-gate 'x 41.0 'y 32.0 'hp 500.0 'max-hp 500.0 'shield 500.0 'max-shield 500.0 'build-progress 1.0 'powered? #t))
             'ally-units
             (for/list ([i (in-range 16)])
               (hash 'id (+ 82101 i) 'type 'probe 'x 29.0 'y 32.0 'hp 20.0 'max-hp 20.0 'shield 20.0 'max-shield 20.0))))
     (define warp-pts '())
     (for ([f (in-range 9000 9064 4)])
       (define r (step-live-bot-runtime! rt-pw (mk-post-proxy-obs f)))
       (for ([c (in-list (step-wire-cmds r))])
         (when (<= 1413 (fairplay-unit-cmd-ability-id c) 1419)
           (set! warp-pts (cons (cons (fairplay-unit-cmd-target-x c)
                                      (fairplay-unit-cmd-target-y c))
                                warp-pts)))))
     (check-true (pair? warp-pts) "Expected 3 ready WarpGates with 500M to warp in post-proxy")
     (for ([pt (in-list warp-pts)])
       (check-true (< (dist2d (car pt) (cdr pt) 54.0 35.0) 8.0)
                   (format "Post-proxy warp ~a must use safe Natural Pylon (54, 35), never stranded proxy Pylon (118, 116)" pt))))

   (test-case "W41-P1-1b: Proxy Barracks float-home lifts at most 1 Barracks at a time when grounded home Barracks < 1 (#5182251)"
     (define rt-rx (make-live-bot-runtime #:race 'Terran))
     (define (mk-two-proxy-rax-obs f rax1-flying?)
       (hash 'frame f 'race 'Terran 'enemy-race 'Protoss
             'minerals 300 'gas 50 'supply-used 28 'supply-cap 46
             'mineral-harvesters 18 'vespene-harvesters 0
             'base-x 32.0 'base-y 32.0 'natural-x 54.0 'natural-y 34.0 'enemy-x 156.0 'enemy-y 156.0
             'ally-buildings (list (hash 'id 84001 'type 'orbital-command 'x 32.0 'y 32.0 'hp 1500.0 'max-hp 1500.0 'build-progress 1.0 'order-count 1)
                                   (hash 'id 84010 'type (if rax1-flying? 'barracks-flying 'barracks)
                                         'x 102.0 'y 98.0 'hp 1000.0 'max-hp 1000.0 'build-progress 1.0
                                         'flying? rax1-flying? 'order-count 0)
                                   (hash 'id 84011 'type 'barracks
                                         'x 106.0 'y 98.0 'hp 1000.0 'max-hp 1000.0 'build-progress 1.0
                                         'flying? #f 'order-count 0))
             'ally-units (for/list ([i (in-range 12)])
                           (hash 'id (+ 84101 i) 'type 'scv 'x 30.0 'y 32.0 'hp 45.0 'max-hp 45.0))))
     (define lifted-tags-phase1 (mutable-seteqv))
     (for ([f '(5000 5004 5008 5012 5016)])
       (define r (step-live-bot-runtime! rt-rx (mk-two-proxy-rax-obs f #f)))
       (for ([c (in-list (step-wire-cmds r))])
         (when (= (fairplay-unit-cmd-ability-id c) 3679)
           (for ([t (in-list (fairplay-unit-cmd-unit-tags c))])
             (set-add! lifted-tags-phase1 t)))))
     (check-equal? (set-count lifted-tags-phase1) 1
                   "At most 1 proxy Barracks may lift on the same float-home phase when 0 grounded home Barracks exist")
     ;; While rax1 (84010) is flying, rax2 (84011) must NOT lift (3679) so Marine production continues!
     (define rax2-lifted-while-rax1-flying? #f)
     (for ([f '(5024 5028 5032 5036)])
       (define r (step-live-bot-runtime! rt-rx (mk-two-proxy-rax-obs f #t)))
       (for ([c (in-list (step-wire-cmds r))])
         (when (and (= (fairplay-unit-cmd-ability-id c) 3679)
                    (memv 84011 (fairplay-unit-cmd-unit-tags c)))
           (set! rax2-lifted-while-rax1-flying? #t))))
     (check-false rax2-lifted-while-rax1-flying?
                  "2nd proxy Barracks 84011 must stay grounded while 84010 is flying and grounded home Barracks < 1"))

   (test-case "W41-P1-1c & W43-P0-3c: Pre-combat >=6-enemy-worker rush holds <=11.5t plateau defenders, mineral-walk recalls >11.5t (0 MOVE 16), and keeps camera on Main (#5182246, #5184702)"
     (define rt-wr (make-live-bot-runtime #:race 'Terran))
     (void (step-live-bot-runtime! rt-wr #:free-camera? #f (hash 'frame 4 'race 'Terran 'base-x 32.0 'base-y 32.0)))
     ;; Move camera away first so we also verify 1.18 'home-defense crisis salience pulls camera back to Main!
     (define ctrl-wr (rt-attention-controller rt-wr))
     (void (step-human-attention-controller!
            ctrl-wr #f 400 '()
            (list (make-camera-bid #:region-id 'base-build #:focus-x 90.0 #:focus-y 90.0
                                   #:salience 1.12 #:urgent-crisis? #f #:min-dwell-loops 8))))
     ;; Healthy plateau defender 85111 sits at 10.5t (<= 11.5t), while over-extended 85112 sits at 16.0t (> 11.5t)!
     (define def-10t-tag 85111)
     (define def-16t-tag 85112)
     (define (mk-wr-obs f)
       (hash 'frame f 'race 'Terran 'enemy-race 'Protoss
             'minerals 200 'gas 0 'supply-used 15 'supply-cap 23
             'mineral-harvesters 12 'vespene-harvesters 0
             'base-x 32.0 'base-y 32.0 'natural-x 60.0 'natural-y 32.0 'enemy-x 152.0 'enemy-y 152.0
             'mineral-patches (list (hash 'id 85901 'type 'mineral-field 'x 26.0 'y 32.0 'mineral-contents 1500))
             'ally-buildings (list (hash 'id 85001 'type 'command-center 'x 32.0 'y 32.0 'z 12.0 'hp 1500.0 'max-hp 1500.0 'build-progress 1.0))
             'ally-units
             (append
              (for/list ([i (in-range 10)])
                (hash 'id (+ 85101 i) 'type 'scv 'x (+ 33.0 (* 0.4 i)) 'y 32.0 'z 12.0 'hp 45.0 'max-hp 45.0))
              (list (hash 'id def-10t-tag 'type 'scv 'x 42.5 'y 32.0 'z 12.0 'hp 45.0 'max-hp 45.0
                          'orders (list (hash 'ability-id 23 'target-x 36.0 'target-y 32.0)))
                    (hash 'id def-16t-tag 'type 'scv 'x 48.0 'y 32.0 'z 12.0 'hp 45.0 'max-hp 45.0
                          'orders (list (hash 'ability-id 23 'target-x 48.0 'target-y 32.0)))))
             'enemy-units
             (for/list ([i (in-range 8)])
               (hash 'id (+ 85201 i) 'type 'probe 'x (+ 34.0 (* 0.5 i)) 'y 32.5 'z 12.0
                     'hp 20.0 'max-hp 20.0 'shield 20.0 'max-shield 20.0))))
     (define peeled-10t-to-gather? #f)
     (define recalled-16t-via-gather? #f)
     (define recalled-16t-via-move16? #f)
     (for ([f (in-range 500 548 4)])
       (define r (step-live-bot-runtime! rt-wr #:free-camera? #f (mk-wr-obs f)))
       (for ([c (in-list (step-wire-cmds r))])
         (when (and (memv (fairplay-unit-cmd-ability-id c) '(1 295 298 1183 3666))
                    (memv def-10t-tag (fairplay-unit-cmd-unit-tags c)))
           (set! peeled-10t-to-gather? #t))
         (when (and (memv (fairplay-unit-cmd-ability-id c) '(1 295 298 1183 3666))
                    (memv def-16t-tag (fairplay-unit-cmd-unit-tags c)))
           (set! recalled-16t-via-gather? #t))
         (when (and (= (fairplay-unit-cmd-ability-id c) 16)
                    (memv def-16t-tag (fairplay-unit-cmd-unit-tags c)))
           (set! recalled-16t-via-move16? #t))))
     (check-false peeled-10t-to-gather?
                  "Healthy worker-rush defender at 10.5t (<=11.5t plateau leash) must NOT be peeled back to gather")
     (check-true recalled-16t-via-gather?
                 "Over-extended >11.5t worker (16.0t) must be recalled via mineral-walk HARVEST_GATHER onto Main patch")
     (check-false recalled-16t-via-move16?
                  "Over-extended >11.5t worker must NEVER receive passive MOVE (16) during pre-combat worker rush")
     (define fb-wr (attention-controller-feedback ctrl-wr 548))
     (check-true (< (dist2d (attention-feedback-cam-x fb-wr) (attention-feedback-cam-y fb-wr) 32.0 32.0) 12.0)
                 "1.18 'home-defense crisis salience during >=6-enemy-worker rush must win camera over 1.12 build glance"))

   (test-case "W41-P0-1c & W41-P1-1d: Mid-morph WarpPrism (1528->1529), <=11.5t tactical keep-out, and home-first train-batch ranking"
     ;; 1. Mid-morph WarpPrism (order-ability-id 1528) inside <=10.5t of Nuke emits 1529, and zero Move/Attack targets <=11.5t non-Ghost points
     (define rt-wp (make-live-bot-runtime #:race 'Protoss))
     (void (step-live-bot-runtime! rt-wp (hash 'frame 4 'race 'Protoss 'base-x 32.0 'base-y 32.0)))
     (define saw-1529? #f)
     (define bad-tactical-into-nuke? #f)
     (for ([f '(6400 6404 6408)])
       (define r
         (step-live-bot-runtime!
          rt-wp
          (hash 'frame f 'race 'Protoss 'enemy-race 'Terran
                'minerals 200 'gas 100 'supply-used 36 'supply-cap 54
                'base-x 32.0 'base-y 32.0 'natural-x 56.0 'natural-y 32.0 'enemy-x 152.0 'enemy-y 152.0
                'nuke-points '((34.0 . 34.0))
                'ally-buildings (list (hash 'id 86001 'type 'nexus 'x 32.0 'y 32.0 'hp 1000.0 'max-hp 1000.0 'shield 1000.0 'max-shield 1000.0 'build-progress 1.0))
                'ally-units (list (hash 'id 86101 'type 'warp-prism 'x 35.0 'y 34.0 'hp 80.0 'max-hp 80.0 'shield 100.0 'max-shield 100.0 'flying? #t 'order-ability-id 1528)
                                  (hash 'id 86102 'type 'stalker 'x 50.0 'y 34.0 'hp 80.0 'max-hp 80.0 'shield 80.0 'max-shield 80.0)
                                  (hash 'id 86103 'type 'stalker 'x 50.5 'y 34.0 'hp 80.0 'max-hp 80.0 'shield 80.0 'max-shield 80.0)
                                  (hash 'id 86104 'type 'stalker 'x 51.0 'y 34.0 'hp 80.0 'max-hp 80.0 'shield 80.0 'max-shield 80.0)
                                  (hash 'id 86105 'type 'stalker 'x 51.5 'y 34.0 'hp 80.0 'max-hp 80.0 'shield 80.0 'max-shield 80.0))
                'enemy-units (list (hash 'id 86201 'type 'marine 'x 35.0 'y 35.0 'hp 45.0 'max-hp 45.0)))))
       (for ([c (in-list (step-wire-cmds r))])
         (when (= (fairplay-unit-cmd-ability-id c) 1529) (set! saw-1529? #t))
         (when (and (memv (fairplay-unit-cmd-ability-id c) '(16 17 23))
                    (eq? (fairplay-unit-cmd-target-kind c) 'point)
                    (<= (dist2d (fairplay-unit-cmd-target-x c) (fairplay-unit-cmd-target-y c) 34.0 34.0) 11.5))
           (set! bad-tactical-into-nuke? #t))))
     (check-true saw-1529? "Mid-morph WarpPrism (1528) inside <=10.5t of Nuke must cancel phasing via 1529")
     (check-false bad-tactical-into-nuke? "Tactical Move/Patrol/Attack point inside <=11.5t of active Nuke must be stripped/clamped")

     ;; 2. Post-proxy 'train-batch ranks home Barracks (<=30.0t) ahead of stranded >30.0t proxy Barracks
     (define rt-tb (make-live-bot-runtime #:race 'Terran))
     (void (step-live-bot-runtime! rt-tb (hash 'frame 4 'race 'Terran 'base-x 32.0 'base-y 32.0)))
     (define (mk-tb-obs f)
       (hash 'frame f 'race 'Terran 'enemy-race 'Protoss
             'minerals 900 'gas 0 'supply-used 78 'supply-cap 79
             'mineral-harvesters 24 'vespene-harvesters 6
             'base-x 32.0 'base-y 32.0 'natural-x 56.0 'natural-y 32.0 'enemy-x 156.0 'enemy-y 32.0
             'mineral-patches (list (hash 'id 87901 'type 'mineral-field 'x 26.0 'y 32.0 'mineral-contents 1500))
             'ally-buildings (list (hash 'id 87001 'type 'orbital-command 'x 32.0 'y 32.0 'hp 1500.0 'max-hp 1500.0 'build-progress 1.0 'order-count 1)
                                   (hash 'id 87002 'type 'orbital-command 'x 56.0 'y 32.0 'hp 1500.0 'max-hp 1500.0 'build-progress 1.0 'order-count 1)
                                   ;; Stranded proxy Barracks listed FIRST in ally-buildings, home Barracks listed SECOND!
                                   (hash 'id 87010 'type 'barracks 'x 108.0 'y 104.0 'hp 1000.0 'max-hp 1000.0 'build-progress 1.0 'order-count 0)
                                   (hash 'id 87011 'type 'barracks 'x 36.0 'y 35.0 'hp 1000.0 'max-hp 1000.0 'build-progress 1.0 'order-count 0))
             'ally-units (for/list ([i (in-range 16)])
                           (hash 'id (+ 87101 i) 'type 'scv 'x 30.0 'y 32.0 'hp 45.0 'max-hp 45.0))))
     (attention-controller-bind-control-group! (rt-attention-controller rt-tb) 5 '(87010 87011))
     (define marine-train-cmds
       (apply append
              (for/list ([f '(3600 3604 3608)])
                (filter (lambda (c) (= (fairplay-unit-cmd-ability-id c) 560))
                        (step-wire-cmds (step-live-bot-runtime! rt-tb (mk-tb-obs f)))))))
     (check-true (pair? marine-train-cmds) "Expected 900M Terran at 78/79 supply to train 1 Marine (560)")
     (check-equal? (fairplay-unit-cmd-unit-tags (car marine-train-cmds)) '(87011)
                   "Post-proxy train-batch must select home Barracks 87011 (<=30t) ahead of stranded proxy Barracks 87010 (>30t)"))

   ;; --------------------------------------------------------------------------
   ;; 5. Wave 43 Bulletproof FP-4a Relocated-CC / Wire Gate & Post-Coalesce FP-4b
   ;; --------------------------------------------------------------------------
   (test-case "W43-FP4a: Birth-pinned relocated CC refuses <=19.5t fogged/enemy-pad minerals and last-mile wire gate drops <=19.0t gather/SMART (#5183654)"
     ;; (a) Last-mile selection-batcher FP-4a wire gate: relocated OC (42,40)->(104,107) drops gather/SMART at (104,114.5) near hazard (104,132)
     (define ctrl-fp4a (make-human-attention-controller #:profile (make-pro-fairplay-profile 'Terran)
                                                        #:initial-cam-x 104.0 #:initial-cam-y 111.0))
     (define oc-tag 54001665)
     (define scv1 54525953)
     (define mp-haz 14417921)
     ;; Observe OC born at (42.0, 40.0) first, then relocated to (104.0, 107.0)
     (define fp-birth
       (build-frame-perception 100
         (list (hash 'id scv1 'type 'scv 'x 42.0 'y 41.0 'hp 45.0 'max-hp 45.0))
         (list (hash 'id oc-tag 'type 'orbital-command 'x 42.0 'y 40.0 'hp 1500.0 'max-hp 1500.0 'build-progress 1.0))
         '() '() #:race 'Terran))
     (void (step-human-attention-controller! ctrl-fp4a fp-birth 100 '()))
     (define fp-reloc
       (build-frame-perception 44057
         (list (hash 'id scv1 'type 'scv 'x 104.0 'y 109.0 'hp 45.0 'max-hp 45.0))
         (list (hash 'id oc-tag 'type 'orbital-command 'x 104.0 'y 107.0 'hp 1500.0 'max-hp 1500.0 'build-progress 1.0))
         '() '() #:race 'Terran))
     (parameterize ([current-fairplay-fp4a-hazard-pts '((104.0 . 132.0))])
       (define r-g3666
         (step-human-attention-controller!
          ctrl-fp4a fp-reloc 44057
          (list (make-intent-cmd #:source 'macro-sat #:priority 1 #:squad-or-group-id 'base-2
                                 #:unit-tags (list scv1) #:ability-id 3666
                                 #:target-kind 'unit #:target-x 104.0 #:target-y 114.5 #:target-unit-tag mp-haz))))
       (check-equal? (fairplay-step-result-wire-unit-commands r-g3666) '()
                     "Relocated OC must NOT exempt (104, 114.5) within 17.5t <= 19.0t of hazard pad (104, 132)")
       (define r-gsmart
         (step-human-attention-controller!
          ctrl-fp4a fp-reloc 44065
          (list (make-intent-cmd #:source 'macro-sat #:priority 1 #:squad-or-group-id 'base-2
                                 #:unit-tags (list scv1) #:ability-id 1
                                 #:target-kind 'unit #:target-x 104.0 #:target-y 114.5 #:target-unit-tag mp-haz))))
       (check-equal? (fairplay-step-result-wire-unit-commands r-gsmart) '()
                     "Resource-targeted SMART (1) within <=19.0t of hazard pad without built-in-place TH must also drop"))
     ;; Built-in-place TH at (104.0, 107.0) DOES allow <= 14.0t mineral gather at (104.0, 114.5)
     (parameterize ([current-fairplay-fp4a-built-in-place-th-pts '((104.0 . 107.0))]
                    [current-fairplay-fp4a-hazard-pts '((104.0 . 132.0))])
       (define r-ok
         (step-human-attention-controller!
          ctrl-fp4a fp-reloc 44073
          (list (make-intent-cmd #:source 'macro-sat #:priority 1 #:squad-or-group-id 'base-2
                                 #:unit-tags (list scv1) #:ability-id 3666
                                 #:target-kind 'unit #:target-x 104.0 #:target-y 114.5 #:target-unit-tag mp-haz))))
       (check-equal? (map fairplay-unit-cmd-ability-id (fairplay-step-result-wire-unit-commands r-ok)) '(3666)))
     ;; (b) Full bot-runtime #5183654 scenario: OC born at (42,40), relocated to (104,107) with fogged pad (104,132)
     (define rt-rel (make-live-bot-runtime #:race 'Terran))
     (void (step-live-bot-runtime! rt-rel
             (hash 'frame 4 'race 'Terran 'base-x 42.0 'base-y 40.0
                   'ally-buildings (list (hash 'id oc-tag 'type 'orbital-command 'x 42.0 'y 40.0 'hp 1500.0 'max-hp 1500.0 'build-progress 1.0)))))
     (define bad-haz-gathers 0)
     (for ([f (in-range 39700 39764 8)])
       (define r
         (step-live-bot-runtime! rt-rel
           (hash 'frame f 'race 'Terran 'enemy-race 'Terran
                 'minerals 200 'gas 0 'supply-used 16 'supply-cap 31
                 'base-x 42.0 'base-y 40.0 'natural-x 68.0 'natural-y 40.0 'enemy-x 155.0 'enemy-y 133.0
                 'expansion-pads '((68.0 . 40.0) (104.0 . 107.0) (104.0 . 132.0))
                 'mineral-patches (list (hash 'id mp-haz 'type 'mineral-field 'x 104.0 'y 114.5 'mineral-contents 1500)
                                        (hash 'id 14417922 'type 'mineral-field 'x 104.0 'y 99.5 'mineral-contents 1500))
                 'ally-buildings (list (hash 'id oc-tag 'type 'orbital-command 'x 104.0 'y 107.0 'hp 1500.0 'max-hp 1500.0 'build-progress 1.0))
                 'ally-units (list (hash 'id scv1 'type 'scv 'x 104.0 'y 105.0 'hp 45.0 'max-hp 45.0)))))
       (for ([c (in-list (step-wire-cmds r))])
         (when (and (memv (fairplay-unit-cmd-ability-id c) '(1 166 295 298 1183 3666))
                    (= (fairplay-unit-cmd-target-unit-tag c) mp-haz))
           (set! bad-haz-gathers (add1 bad-haz-gathers)))))
     (check-equal? bad-haz-gathers 0
                   "Relocated OC at (104,107) must emit 0 gather orders onto (104,114.5) near fogged pad (104,132)"))

   (test-case "W43-FP4b: Post-coalesce FP-4b trims <=20-loop recent-gather workers (including resource SMART=1) to <=2 per >=3-unit attack batch"
     (define ctrl-fp4b (make-human-attention-controller #:profile (make-pro-fairplay-profile 'Terran)
                                                        #:initial-cam-x 32.0 #:initial-cam-y 32.0))
     (define fp-4b
       (lambda (gl)
         (build-frame-perception gl
           (for/list ([t '(9101 9102 9103 9104 9105)])
             (hash 'id t 'type 'scv 'x 33.0 'y 32.0 'hp 45.0 'max-hp 45.0))
           (list (hash 'id 9601 'type 'command-center 'x 32.0 'y 32.0 'hp 1500.0 'max-hp 1500.0 'build-progress 1.0)
                 (hash 'id 9701 'type 'refinery 'x 34.0 'y 34.0 'hp 500.0 'max-hp 500.0 'build-progress 1.0))
           (list (hash 'id 9901 'type 'probe 'x 35.0 'y 32.0 'hp 20.0 'max-hp 20.0 'shield 20.0 'max-shield 20.0))
           '() #:race 'Terran)))
     (define r-450
       (step-human-attention-controller! ctrl-fp4b (fp-4b 450) 450
         (list (make-intent-cmd #:source 'macro-sat #:priority 1 #:squad-or-group-id 'base-1
                                #:unit-tags '(9105) #:ability-id 3666
                                #:target-kind 'unit #:target-x 26.0 #:target-y 32.0 #:target-unit-tag 9801))))
     (define r-500
       (step-human-attention-controller! ctrl-fp4b (fp-4b 500) 500
         (list (make-intent-cmd #:source 'macro-sat #:priority 1 #:squad-or-group-id 'base-1
                                #:unit-tags '(9101 9102 9103) #:ability-id 3666
                                #:target-kind 'unit #:target-x 26.0 #:target-y 32.0 #:target-unit-tag 9801)
               (make-intent-cmd #:source 'macro-sat #:priority 1 #:squad-or-group-id 'base-1
                                #:unit-tags '(9104) #:ability-id 1
                                #:target-kind 'unit #:target-x 34.0 #:target-y 34.0 #:target-unit-tag 9701))))
     ;; Five separate 1-worker Attack (23) intents coalesce into one 5-tag batch at gl=512 (+12f <= 16f)
     (define r-512
       (step-human-attention-controller! ctrl-fp4b (fp-4b 512) 512
         (for/list ([t '(9101 9102 9103 9104 9105)])
           (make-intent-cmd #:source 'tactical-viewport #:priority 0 #:squad-or-group-id 'home-defense
                            #:unit-tags (list t) #:ability-id 23
                            #:target-kind 'point #:target-x 35.0 #:target-y 32.0))))
     (define cmds-512 (fairplay-step-result-wire-unit-commands r-512))
     (check-equal? (length cmds-512) 1)
     (define admitted-512 (fairplay-unit-cmd-unit-tags (car cmds-512)))
     (check-equal? (length admitted-512) 3 "4 recent-gather SCVs trimmed to 2 + 1 non-recent SCV (9105) = 3 total")
     (check-true (and (memv 9105 admitted-512) #t))
     (check-equal? (count (lambda (t) (memv t '(9101 9102 9103 9104))) admitted-512) 2)
     ;; Enemy-unit SMART (1) onto Probe 9901 at gl=516 (+16f <= 20f) also trims recent-gather SCVs to <= 2
     (define r-516
       (step-human-attention-controller! ctrl-fp4b (fp-4b 516) 516
         (for/list ([t '(9101 9102 9103 9104)])
           (make-intent-cmd #:source 'tactical-viewport #:priority 0 #:squad-or-group-id 'home-defense
                            #:unit-tags (list t) #:ability-id 1
                            #:target-kind 'unit #:target-x 35.0 #:target-y 32.0 #:target-unit-tag 9901))))
     (check-equal? (length (fairplay-unit-cmd-unit-tags (car (fairplay-step-result-wire-unit-commands r-516)))) 2)
     (define aud-4b
       (audit-event-trace-fairplay
        (controller-step-results->trace-events (list (cons 450 r-450) (cons 500 r-500) (cons 512 r-512))
                                               #:initial-cam-xy '(32.0 . 32.0))
        540 #:initial-cam-xy '(32.0 . 32.0) #:worker-tags (seteqv 9101 9102 9103 9104 9105) #:strict-bot? #t))
     (check-equal? (hash-ref (hash-ref aud-4b 'metrics) 'drill_stack_violations) 0))

   (test-case "W43-P0-2 & W43-P0-3: Endgame >=1200s finish push (<184 supply) and Zerg 336f worker-rush latch, plateau z-filter & pre-Pool keep-miners>=3"
     ;; (a) Endgame finish push (#5183654): macro-expand at >=1200s, 128/200 supply, 50 vs 10 army, 1 enemy base -> 'attack!
     (define rt-eg (make-live-bot-runtime #:race 'Terran))
     (define (mk-eg-obs f)
       (hash 'frame f 'race 'Terran 'enemy-race 'Terran
             'minerals 400 'gas 200 'supply-used 128 'supply-cap 200
             'min-income-rate 220.0 'enemy-confirmed-bases 1
             'base-x 32.0 'base-y 32.0 'natural-x 58.0 'natural-y 32.0 'enemy-x 152.0 'enemy-y 152.0
             'ally-buildings (list (hash 'id 93001 'type 'orbital-command 'x 32.0 'y 32.0 'hp 1500.0 'max-hp 1500.0 'build-progress 1.0))
             'ally-units (append (for/list ([i (in-range 18)])
                                   (hash 'id (+ 93201 i) 'type 'scv 'x 30.0 'y 32.0 'hp 45.0 'max-hp 45.0))
                                 (for/list ([i (in-range 25)])
                                   (hash 'id (+ 93101 i) 'type 'marauder 'x (+ 60.0 (* 0.3 i)) 'y 60.0 'hp 125.0 'max-hp 125.0)))
             'enemy-units (list (hash 'id 93901 'type 'marine 'x 148.0 'y 148.0 'hp 45.0 'max-hp 45.0))))
     (void (step-live-bot-runtime! rt-eg (mk-eg-obs 27000)))
     (void (step-live-bot-runtime! rt-eg (mk-eg-obs 27012)))
     (define eg-res (step-live-bot-runtime! rt-eg (mk-eg-obs 27024)))
     (check-false (hash-ref (hash-ref eg-res 'telemetry) 'zero-econ-last-stand?))
     (check-equal? (hash-ref (hash-ref eg-res 'telemetry) 'fap-posture) 'attack
                   "Endgame >=1200s with >=1.8x (>=36) combat supply and <=1 enemy base / <450 income must push in macro-expand")
     ;; (b) Zerg pre-Pool keep-miners>=3, incomplete-Pool keep-miners>=2, z-plateau filter, and 336f posture latch (#5184702)
     (define rt-zwr (make-live-bot-runtime #:race 'Zerg))
     (define off-plat-drone 94112)
     (define (mk-zwr-obs f pool-bp probes-x mins)
       (hash 'frame f 'race 'Zerg 'enemy-race 'Protoss
             'minerals mins 'gas 0 'supply-used 14 'supply-cap 22
             'base-x 32.0 'base-y 32.0 'natural-x 58.0 'natural-y 32.0 'enemy-x 152.0 'enemy-y 152.0
             'mineral-patches (list (hash 'id 94901 'type 'mineral-field 'x 26.0 'y 32.0 'mineral-contents 1500))
             'ally-buildings (append (list (hash 'id 94001 'type 'hatchery 'x 32.0 'y 32.0 'z 12.0 'hp 1500.0 'max-hp 1500.0 'build-progress 1.0))
                                     (if pool-bp (list (hash 'id 94002 'type 'spawning-pool 'x 35.0 'y 29.0 'z 12.0 'hp 1000.0 'max-hp 1000.0 'build-progress pool-bp)) '()))
             'ally-units (append (for/list ([i (in-range 11)])
                                   (hash 'id (+ 94101 i) 'type 'drone 'x (+ 30.0 (* 0.4 i)) 'y 32.0 'z 12.0 'hp 40.0 'max-hp 40.0))
                                 ;; 94112 is within 9.0t 2D (41.0, 32.0) but down-ramp at z=10.0 (|dz|=2.0 >= 0.45)!
                                 (list (hash 'id off-plat-drone 'type 'drone 'x 41.0 'y 32.0 'z 10.0 'hp 40.0 'max-hp 40.0)))
             'enemy-units (for/list ([i (in-range 13)])
                            (hash 'id (+ 94201 i) 'type 'probe 'x (+ probes-x (* 0.3 i)) 'y 32.5 'z (if (< probes-x 42.0) 12.0 10.0)
                                  'hp 20.0 'max-hp 20.0 'shield 20.0 'max-shield 20.0))))
     (define r-pre-pool (step-live-bot-runtime! rt-zwr (mk-zwr-obs 700 #f 35.0 120)))
     (define leased-pre (hash-ref (hash-ref r-pre-pool 'telemetry) 'leased-def-worker-tags))
     (check-false (and (memv off-plat-drone leased-pre) #t) "Off-plateau Drone (|dz|=2.0 >= 0.45) must not be leased")
     (check-true (<= (length leased-pre) 8) "11 eligible plateau Drones minus keep-miners>=3 pre-Pool allows <=8 leased defenders")
     ;; At f=784 (+84f <= 336f latch), Probes dip down-ramp to 52.0 (>15t): posture must stay latched in defend-worker-rush!
     (define r-latched (step-live-bot-runtime! rt-zwr (mk-zwr-obs 784 #f 52.0 160)))
     (check-true (regexp-match? #rx"defend-worker-rush" (hash-ref (hash-ref r-latched 'telemetry) 'priority-log-line ""))
                 "336f worker-rush latch must hold defend-worker-rush at f=784 without flickering to macro-expand")
     ;; Incomplete SpawningPool (build-progress 0.60, minerals 60 < 100) enforces keep-miners >= 2 (<= 9 of 11 plateau Drones leased)
     (define r-inc-pool (step-live-bot-runtime! rt-zwr (mk-zwr-obs 900 0.60 35.0 60)))
     (check-true (<= (length (hash-ref (hash-ref r-inc-pool 'telemetry) 'leased-def-worker-tags)) 9)))

   (test-case "W43-P1-1: 2688f destroyed-TH pad cooldown, Random-Unknown followup rebind, PvT 3-Gate before 3rd, and TvP GhostAcademy/270s 3rd CC"
     ;; (a) 2688f (120s) destroyed outer TownHall pad cooldown unless posture='attack AND ally-army-within-14t >= 24.0
     (define pads '((58.0 . 32.0) (92.0 . 36.0) (36.0 . 88.0)))
     (define ths-2b (list (hash 'id 1 'type 'nexus 'x 32.0 'y 32.0 'build-progress 1.0)
                          (hash 'id 2 'type 'nexus 'x 58.0 'y 32.0 'build-progress 1.0)))
     (define dead-3rd (list (vector 92.0 36.0 4000)))
     (define big-army-at-3rd
       (for/list ([i (in-range 14)])
         (hash 'id (+ 500 i) 'type 'stalker 'x 90.0 'y 36.0 'supply 2.0))) ; 28.0 supply within 14.0t
     (define-values (px-hold _py-hold)
       (select-uncamped-expansion-pad pads #f #:base-x 32.0 #:base-y 32.0 #:nat-x 58.0 #:nat-y 32.0
                                      #:third-x 92.0 #:third-y 36.0 #:enemy-x 160.0 #:enemy-y 160.0
                                      #:townhalls ths-2b #:ally-combat-units big-army-at-3rd
                                      #:frame 5000 #:destroyed-th-pads dead-3rd #:posture 'hold))
     (check-equal? px-hold 36.0 "Destroyed outer pad (92,36) must stay blocked <2688f when posture != 'attack")
     (define-values (px-atk _py-atk)
       (select-uncamped-expansion-pad pads #f #:base-x 32.0 #:base-y 32.0 #:nat-x 58.0 #:nat-y 32.0
                                      #:third-x 92.0 #:third-y 36.0 #:enemy-x 160.0 #:enemy-y 160.0
                                      #:townhalls ths-2b #:ally-combat-units big-army-at-3rd
                                      #:frame 5000 #:destroyed-th-pads dead-3rd #:posture 'attack))
     (check-equal? px-atk 92.0 ">=24.0 supply within 14.0t in 'attack unlocks destroyed outer pad early")
     ;; (b) Registry PvT & Random-vs-Unknown Terran + dynamic followup re-resolution (#5184651)
     (for ([s (in-range 6)])
       (check-not-equal? (cheese-build-spec-id (select-cheese-build-spec 'Protoss 'Terran 'auto s))
                         'pvt-proxy-4gate-zealot-stalker))
     (check-equal? (cheese-build-spec-id (select-cheese-build-spec 'Terran 'Unknown 'auto 0 #:started-as-random? #t))
                   'tvt-proxy-2rax-reaper)
     (check-equal? (hash-ref (cheese-followup-plan 'tvt-proxy-2rax-reaper 'Protoss) 'followup-build-id)
                   'TvP-REAPER-FE-3RAX-STIM)
     (check-equal? (hash-ref (cheese-followup-plan 'pvt-proxy-stargate-voidray 'Zerg) 'followup-build-id)
                   'PvZ-19-NEXUS-STARGATE-ORACLE-ARCHON)
     ;; (c) PvT Gateway #2/#3 before 3rd Nexus & TvP GhostAcademy <3b/<5-Rax hold + 270s unscouted 3rd CC unlock (#5184647)
     (define pvt-steps (bo-playbook-steps (lookup-playbook-by-id 'PvT-19-NEXUS-BLINK-COLOSSUS)))
     (define gw3-idx (bo-step-index (last (filter (lambda (s) (eq? (bo-step-target-sym s) 'gateway)) pvt-steps))))
     (define nex3-idx (bo-step-index (second (filter (lambda (s) (eq? (bo-step-kind s) 'expand)) pvt-steps))))
     (check-true (< gw3-idx nex3-idx) "PvT-19-NEXUS-BLINK-COLOSSUS must start Gateway #2/#3 before 3rd Nexus")
     (define st-tvp (make-macro-engine-state))
     (define rdy-tvp2b (hasheq 'orbital-command 2 'supply-depot 6 'refinery 3 'barracks 3 'barracks-techlab 1
                               'barracks-reactor 1 'factory 1 'factory-techlab 1 'starport 1 'starport-reactor 1 'engineering-bay 1))
     (define owm-unscouted-1b
       (opponent-world-summary 6200 'Protoss 1 1 2 22 0 #f #f #f #f 0 0 0 0 0 0 0 18 900 0 0 18 900 4 0
                               #f #f #t #t #f 0 0 (hasheq 'stalker 4) (hasheq 'gateway 2 'cybernetics-core 1)))
     (define out-tvp
       (step-macro-engine! st-tvp
         (macro-step-input 6200 'Terran 'Protoss 500 200 54 70 0 0 34 6 rdy-tvp2b rdy-tvp2b
                           (hasheq 'scv 40 'marine 10 'marauder 4 'medivac 2) #f '() '()
                           (hasheq 'worker 34 'townhall-any 2) (hasheq) (hasheq) #f #f owm-unscouted-1b
                           (lookup-playbook-by-id 'TvP-REAPER-FE-3RAX-STIM) (hasheq))))
     (check-false (and (ormap (lambda (o) (eq? (macro-order-sym o) 'ghost-academy)) (macro-step-output-orders out-tvp)) #t)
                  "TvP on 2 bases / 3 Barracks without enemy Templar tech must NOT order premature GhostAcademy")
     (check-true (and (ormap (lambda (o) (eq? (macro-order-kind o) 'expand)) (macro-step-output-orders out-tvp)) #t)
                 "TvP at >=270s (f=6200 = 276.8s) with merely unscouted enemy Natural must unlock in-main-safe 3rd CC"))

   ;; --------------------------------------------------------------------------
   ;; 6. Wave 45 Pro-Parity CG 0/6/7/9 Split, Zerg Egg-Hotkeying, NoTarget Hotkeys,
   ;;    Urgent 16f Retreat Bypass, Shift-Queued Waypoints & Retreat Camera Priority
   ;; --------------------------------------------------------------------------
   (test-case "W45-CG-1: Race-aware CG 0/6/7/9 slot split eliminates CG 0 collision and separates Queens (5), Casters (6), Detectors (7), Scouts (9)"
     (define slots-ht (make-immutable-hasheq SQUAD-CG-SLOTS))
     (for ([ht (in-list (list slots-ht DEFAULT-SQUAD-CG-MAP))])
       (check-equal? (hash-ref ht 'main-army) 1)
       (check-equal? (hash-ref ht 'squad-main) 1)
       (check-equal? (hash-ref ht 'harass-prong-a) 2)
       (check-equal? (hash-ref ht 'harass-prong) 2)
       (check-equal? (hash-ref ht 'harass-prong-b) 2)
       (check-equal? (hash-ref ht 'home-defense) 3)
       (check-equal? (hash-ref ht 'squad-home) 3)
       (check-equal? (hash-ref ht 'casters) 6)
       (check-equal? (hash-ref ht 'caster-core) 6)
       (check-equal? (hash-ref ht 'detectors-support) 7)
       (check-equal? (hash-ref ht 'siege-line) 7)
       (check-equal? (hash-ref ht 'worker-scout) 9)
       (check-equal? (hash-ref ht 'recon-scout) 9)
       (check-equal? (hash-ref ht 'reinforce-staging) 0)
       (check-equal? (hash-ref ht 'rally-wave) 0))
     (define sb (make-selection-batcher))
     (define fp-mix
       (build-frame-perception 400
         (list (hash 'id 1001 'type 'roach 'x 32.0 'y 32.0 'hp 145 'max-hp 145)
               (hash 'id 1002 'type 'queen 'x 33.0 'y 32.0 'hp 175 'max-hp 175)
               (hash 'id 1003 'type 'viper 'x 34.0 'y 32.0 'hp 150 'max-hp 150)
               (hash 'id 1004 'type 'overseer 'x 35.0 'y 32.0 'hp 200 'max-hp 200)
               (hash 'id 1005 'type 'raven 'x 36.0 'y 32.0 'hp 140 'max-hp 140)
               (hash 'id 1006 'type 'observer 'x 37.0 'y 32.0 'hp 40 'max-hp 40))
         (list (hash 'id 1000 'type 'hatchery 'x 32.0 'y 32.0 'build-progress 1.0))
         '() '() #:race 'Zerg))
     (selection-batcher-sync-onscreen-groups! sb fp-mix 32.0 32.0 #t)
     (define cgs (selection-batcher-control-groups-hash sb))
     (check-equal? (hash-ref cgs 1 '()) '(1001))
     (check-equal? (hash-ref cgs 5 '()) '(1002))
     (check-equal? (hash-ref cgs 6 '()) '(1003 1005))
     (check-equal? (hash-ref cgs 7 '()) '(1004 1006)))

   (test-case "W45-CG-2: Legal Zerg Egg-Hotkeying binds CG-4 Hatchery Eggs into CG 1/2/6 with zero camera jump and rejects unbound/far tags"
     (define sb (make-selection-batcher))
     (check-equal? (selection-batcher-egg-hotkey-bind! sb '(2001 2002) 1) '())
     (selection-batcher-bind-group! sb 4 '(2000))
     (define fp-egg
       (build-frame-perception 600
         (list (hash 'id 2001 'type 'egg 'x 34.0 'y 32.0 'hp 200 'max-hp 200)
               (hash 'id 2002 'type 'egg 'x 35.0 'y 33.0 'hp 200 'max-hp 200)
               (hash 'id 2003 'type 'egg 'x 33.0 'y 34.0 'hp 200 'max-hp 200)
               (hash 'id 2099 'type 'zergling 'x 110.0 'y 110.0 'hp 35 'max-hp 35))
         (list (hash 'id 2000 'type 'hatchery 'x 32.0 'y 32.0 'build-progress 1.0))
         '() '() #:race 'Zerg))
     (check-equal? (zerg-egg-target-cg-for-unit-sym 'zergling) 1)
     (check-equal? (zerg-egg-target-cg-for-unit-sym 'mutalisk) 2)
     (check-equal? (zerg-egg-target-cg-for-unit-sym 'viper) 6)
     (check-equal? (zerg-egg-target-cg-for-unit-sym 'drone) #f)
     (check-equal? (selection-batcher-egg-hotkey-bind! sb '(2001 2099) 1 #:fp fp-egg) '(2001))
     (check-equal? (selection-batcher-egg-hotkey-bind! sb '(2002) (zerg-egg-target-cg-for-unit-sym 'mutalisk) #:fp fp-egg) '(2002))
     (check-equal? (selection-batcher-egg-hotkey-bind! sb '(2003) (zerg-egg-target-cg-for-unit-sym 'viper) #:fp fp-egg) '(2003))
     (define cgs-e (selection-batcher-control-groups-hash sb))
     (check-equal? (hash-ref cgs-e 1 '()) '(2001))
     (check-equal? (hash-ref cgs-e 2 '()) '(2002))
     (check-equal? (hash-ref cgs-e 6 '()) '(2003)))

   (test-case "W45-F1: Symmetric bound-CG NoTarget hotkeys (388/2095/3661/3662/2364/76/181) execute off-screen with 0 camera jumps & 0 FP-8a leaks"
     (for ([ab-id '(388 2095 3661 3662 2364 76 181)])
       (check-true (and (memv ab-id BOUND-CG-TACTICAL-HOTKEY-NONE-IDS) #t))
       (check-true (set-member? GLOBAL-HOTKEY-NONE-IDS ab-id))
       (check-equal? (classify-ability-locality ab-id 'none) 'global-hotkey))
     (define ctrl (make-human-attention-controller #:profile (make-pro-fairplay-profile 'Terran)
                                                   #:initial-cam-x 32.0 #:initial-cam-y 32.0))
     (attention-controller-bind-control-group! ctrl 7 '(3001 3002 3004))
     (attention-controller-bind-control-group! ctrl 6 '(3003))
     (define fp-off
       (build-frame-perception 800
         (list (hash 'id 3001 'type 'siege-tank 'x 118.0 'y 118.0 'hp 175 'max-hp 175)
               (hash 'id 3002 'type 'widow-mine 'x 119.0 'y 118.0 'hp 90 'max-hp 90)
               (hash 'id 3003 'type 'sentry 'x 120.0 'y 118.0 'hp 40 'max-hp 40 'shield 40 'max-shield 40 'energy 80)
               (hash 'id 3004 'type 'overseer 'x 121.0 'y 118.0 'hp 200 'max-hp 200 'energy 60))
         (list (hash 'id 3000 'type 'command-center 'x 32.0 'y 32.0 'build-progress 1.0))
         '() '() #:race 'Terran))
     (define r-off
       (step-human-attention-controller!
        ctrl fp-off 800
        (list (make-intent-cmd #:source 'tactical-squad #:priority 1 #:squad-or-group-id 'siege-line
                               #:unit-tags '(3001) #:ability-id 388 #:target-kind 'none #:target-x 118.0 #:target-y 118.0)
              (make-intent-cmd #:source 'tactical-squad #:priority 1 #:squad-or-group-id 'siege-line
                               #:unit-tags '(3002) #:ability-id 2095 #:target-kind 'none #:target-x 119.0 #:target-y 118.0)
              (make-intent-cmd #:source 'tactical-squad #:priority 1 #:squad-or-group-id 'casters
                               #:unit-tags '(3003) #:ability-id 76 #:target-kind 'none #:target-x 120.0 #:target-y 118.0)
              (make-intent-cmd #:source 'tactical-squad #:priority 1 #:squad-or-group-id 'detectors-support
                               #:unit-tags '(3004) #:ability-id 181 #:target-kind 'none #:target-x 121.0 #:target-y 118.0))))
     (check-false (fairplay-step-result-wire-camera-action r-off)
                  "Bound-CG NoTarget hotkeys must fire off-screen with zero camera jump")
     (check-equal? (sort (map fairplay-unit-cmd-ability-id (fairplay-step-result-wire-unit-commands r-off)) <)
                   '(76 181 388 2095))
     (define aud-nt
       (audit-event-trace-fairplay
        (controller-step-results->trace-events (list (cons 800 r-off)) #:initial-cam-xy '(32.0 . 32.0))
        840 #:initial-cam-xy '(32.0 . 32.0) #:strict-bot? #t))
     (check-equal? (hash-ref (hash-ref aud-nt 'metrics) 'offscreen_viewport_violations) 0))

   (test-case "W45-RET-1: Urgent off-screen retreat ('urgent-retreat / 'disengage-retreat) on bound CG uses 16f minimap cadence instead of 45f lockout"
     (define ctrl (make-human-attention-controller #:profile (make-pro-fairplay-profile 'Terran)
                                                   #:initial-cam-x 32.0 #:initial-cam-y 32.0))
     (define army-tags '(4001 4002 4003 4004))
     (attention-controller-bind-control-group! ctrl 1 army-tags)
     (define (mk-ret-fp f)
       (build-frame-perception f
         (for/list ([t (in-list army-tags)] [i (in-naturals)])
           (hash 'id t 'type 'marine 'x (+ 112.0 (* 0.5 i)) 'y 112.0 'hp 45 'max-hp 45))
         (list (hash 'id 4000 'type 'command-center 'x 32.0 'y 32.0 'build-progress 1.0))
         '() '() #:race 'Terran))
     ;; Frame 1000: routine off-screen A-move starts 45f routine minimap lockout
     (define r1000
       (step-human-attention-controller!
        ctrl (mk-ret-fp 1000) 1000
        (list (make-intent-cmd #:source 'tactical-squad #:priority 2 #:squad-or-group-id 'main-army
                               #:unit-tags army-tags #:ability-id 23 #:target-kind 'point #:target-x 132.0 #:target-y 132.0))))
     (check-equal? (map fairplay-unit-cmd-ability-id (fairplay-step-result-wire-unit-commands r1000)) '(23))
     ;; Frame 1012 (+12f < 16f): urgent retreat still respects 16f cadence
     (define ret-batch
       (tactical-command-batch 'main-army 'control-group #f 'batch-move 'urgent-retreat army-tags 0 54.0 54.0 #f))
     (define ret-it (tactical-batch->intent-cmd ret-batch))
     (check-equal? (intent-cmd-source ret-it) 'urgent-retreat)
     (define r1012 (step-human-attention-controller! ctrl (mk-ret-fp 1012) 1012 (list ret-it)))
     (check-equal? (fairplay-step-result-wire-unit-commands r1012) '())
     ;; Frame 1016 (+16f >= 16f): urgent retreat immediately fires off-screen minimap MOVE (16)!
     (define r1016 (step-human-attention-controller! ctrl (mk-ret-fp 1016) 1016 (list ret-it)))
     (check-equal? (map fairplay-unit-cmd-ability-id (fairplay-step-result-wire-unit-commands r1016)) '(16))
     ;; Frame 1032 (+16f after 1016): 'disengage-retreat also passes at 16f, while routine move stays locked until +45f
     (define r1030-routine
       (step-human-attention-controller!
        ctrl (mk-ret-fp 1030) 1030
        (list (make-intent-cmd #:source 'tactical-squad #:priority 2 #:squad-or-group-id 'main-army
                               #:unit-tags army-tags #:ability-id 23 #:target-kind 'point #:target-x 138.0 #:target-y 138.0))))
     (check-equal? (fairplay-step-result-wire-unit-commands r1030-routine) '())
     (define r1032-diseng
       (step-human-attention-controller!
        ctrl (mk-ret-fp 1032) 1032
        (list (make-intent-cmd #:source 'disengage-retreat #:priority 1 #:squad-or-group-id 'main-army
                               #:unit-tags army-tags #:ability-id 16 #:target-kind 'point #:target-x 42.0 #:target-y 42.0))))
     (check-equal? (map fairplay-unit-cmd-ability-id (fairplay-step-result-wire-unit-commands r1032-diseng)) '(16)))

   (test-case "W45-SQ-CAM: Shift-queued distinct (>3.5t) waypoints never dedup/collapse on recon-scout/harass-prong & retreat (>=0.96) beats detector-bind/enemy-scan"
     ;; (a) Same-tick + follow-up shift-queued multi-waypoint minimap route on recon-scout (Observer) & harass-prong-a (4 Hellions)
     (define ctrl-sq (make-human-attention-controller #:profile (make-pro-fairplay-profile 'Protoss)
                                                      #:initial-cam-x 32.0 #:initial-cam-y 32.0))
     (attention-controller-bind-control-group! ctrl-sq 9 '(5001))
     (attention-controller-bind-control-group! ctrl-sq 2 '(5011 5012 5013 5014))
     (define (mk-sq-fp f)
       (build-frame-perception f
         (list (hash 'id 5001 'type 'observer 'x 60.0 'y 60.0 'hp 40 'max-hp 40 'shield 20 'max-shield 20 'flying? #t)
               (hash 'id 5011 'type 'hellion 'x 58.0 'y 60.0 'hp 90 'max-hp 90)
               (hash 'id 5012 'type 'hellion 'x 58.5 'y 60.0 'hp 90 'max-hp 90)
               (hash 'id 5013 'type 'hellion 'x 59.0 'y 60.0 'hp 90 'max-hp 90)
               (hash 'id 5014 'type 'hellion 'x 59.5 'y 60.0 'hp 90 'max-hp 90))
         (list (hash 'id 5000 'type 'nexus 'x 32.0 'y 32.0 'build-progress 1.0))
         '() '() #:race 'Protoss))
     (define r-same-sq
       (step-human-attention-controller!
        ctrl-sq (mk-sq-fp 1200) 1200
        (list (make-intent-cmd #:source 'tactical-squad #:priority 2 #:squad-or-group-id 'recon-scout
                               #:unit-tags '(5001) #:ability-id 16 #:target-kind 'point #:target-x 81.0 #:target-y 42.0 #:queue? #f)
              (make-intent-cmd #:source 'tactical-squad #:priority 2 #:squad-or-group-id 'recon-scout
                               #:unit-tags '(5001) #:ability-id 16 #:target-kind 'point #:target-x 120.0 #:target-y 42.0 #:queue? #t)
              (make-intent-cmd #:source 'tactical-squad #:priority 2 #:squad-or-group-id 'recon-scout
                               #:unit-tags '(5001) #:ability-id 16 #:target-kind 'point #:target-x 120.0 #:target-y 99.0 #:queue? #t))))
     (define sq-cmds (fairplay-step-result-wire-unit-commands r-same-sq))
     (check-equal? (length sq-cmds) 3 "All 3 distinct (>3.5t) shift-queued recon-scout waypoints must emit in sequence")
     (check-equal? (map fairplay-unit-cmd-queue? sq-cmds) '(#f #t #t))
     (check-equal? (map (lambda (c) (cons (fairplay-unit-cmd-target-x c) (fairplay-unit-cmd-target-y c))) sq-cmds)
                   '((81.0 . 42.0) (120.0 . 42.0) (120.0 . 99.0)))
     ;; Duplicate <=3.5t shift-queued waypoint at +4f is deduped, while distinct >3.5t follow-up on harass-prong-a passes even when Observer hasn't moved
     (define r-dup-sq
       (step-human-attention-controller!
        ctrl-sq (mk-sq-fp 1204) 1204
        (list (make-intent-cmd #:source 'tactical-squad #:priority 2 #:squad-or-group-id 'recon-scout
                               #:unit-tags '(5001) #:ability-id 16 #:target-kind 'point #:target-x 120.5 #:target-y 99.5 #:queue? #t)
              (make-intent-cmd #:source 'tactical-squad #:priority 2 #:squad-or-group-id 'recon-scout
                               #:unit-tags '(5001) #:ability-id 16 #:target-kind 'point #:target-x 144.0 #:target-y 132.0 #:queue? #t))))
     (check-equal? (length (fairplay-step-result-wire-unit-commands r-dup-sq)) 1)
     (check-equal? (fairplay-unit-cmd-target-x (car (fairplay-step-result-wire-unit-commands r-dup-sq))) 144.0)
     ;; (b) Camera priority: active urgent retreat (salience 0.96) beats aged routine detector-bind (0.94) & enemy-scan (0.90) with <=42 SPM & >=16f dwell
     (define prof-cam (make-pro-fairplay-profile 'Terran))
     (define sched (make-camera-scheduler #:initial-x 32.0 #:initial-y 32.0))
     ;; First age detector-bind (0.94) and enemy-scan (0.90) while camera dwells on home
     (void (step-camera-scheduler! sched prof-cam 200
             (list (make-camera-bid #:region-id 'detector-bind #:focus-x 64.0 #:focus-y 32.0 #:salience 0.94 #:urgent-crisis? #f #:min-dwell-loops 8))))
     ;; At f=240 (40f wait, normally +0.16 age-boost -> 1.10!), active main-army urgent retreat (0.96) arrives and MUST beat detector-bind & enemy-scan!
     (define mv-ret
       (step-camera-scheduler! sched prof-cam 240
         (list (make-camera-bid #:region-id 'detector-bind #:focus-x 64.0 #:focus-y 32.0 #:salience 0.94 #:urgent-crisis? #f #:min-dwell-loops 8)
               (make-camera-bid #:region-id 'enemy-scan #:focus-x 96.0 #:focus-y 32.0 #:salience 0.90 #:urgent-crisis? #f #:min-dwell-loops 8)
               (make-camera-bid #:region-id 'main-army #:focus-x 120.0 #:focus-y 120.0 #:salience 0.96 #:urgent-crisis? #f #:min-dwell-loops 28))))
     (check-true (fairplay-camera-move? mv-ret))
     (check-equal? (fairplay-camera-move-cam-x mv-ret) 120.0)
     (check-equal? (camera-scheduler-focused-region-id sched) 'main-army)
     (check-true (>= (camera-scheduler-dwell-remaining-loops sched 240) 16))
     (check-true (<= (camera-scheduler-rolling-60s-spm sched 240) 42.0)))))

(unless (= (run-tests fairplay-budget-suite) 0)
  (exit 1))
(printf "[FAIRPLAY_BUDGET_TESTS] ALL PASSED\n")
