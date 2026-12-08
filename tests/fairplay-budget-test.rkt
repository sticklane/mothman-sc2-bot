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
         "../builds/cheese/pvt-proxy-4gate-zealot-stalker.rkt"
         "../lib/fairplay/fairplay-types.rkt"
         "../lib/fairplay/selection-batcher.rkt"
         "../lib/fairplay/human-attention-controller.rkt"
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

   ;; --------------------------------------------------------------------------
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
     (void (step-live-bot-runtime! rt-det (hash 'frame 4 'race 'Protoss 'base-x 32.0 'base-y 32.0)))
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
       (void (step-live-bot-runtime! rt-det (mk-det-obs f))))
     (define fb-det (attention-controller-feedback (rt-attention-controller rt-det) 8120))
     (define cg9-tags (hash-ref (attention-feedback-bound-control-group-tags fb-det) 9 '()))
     (check-true (and (memv obs-tag cg9-tags) #t)
                 "Off-screen home-spawned Observer must receive 'detector-bind glance and bind into CG 9 within <=120f"))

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

   (test-case "W41-P1-1c: Active >=6-enemy-worker rush within 15.0t holds healthy 18..22t defenders and keeps camera on Main (#5182246)"
     (define rt-wr (make-live-bot-runtime #:race 'Terran))
     (void (step-live-bot-runtime! rt-wr (hash 'frame 4 'race 'Terran 'base-x 32.0 'base-y 32.0)))
     ;; Move camera away first so we also verify 1.18 'home-defense crisis salience pulls camera back to Main!
     (define ctrl-wr (rt-attention-controller rt-wr))
     (void (step-human-attention-controller!
            ctrl-wr #f 400 '()
            (list (make-camera-bid #:region-id 'base-build #:focus-x 90.0 #:focus-y 90.0
                                   #:salience 1.12 #:urgent-crisis? #f #:min-dwell-loops 8))))
     ;; Healthy defender 85112 sits at 20.0t from Main TownHall (32, 32) -> (52.0, 32.0), inside 18..22t ring!
     (define def-20t-tag 85112)
     (define (mk-wr-obs f)
       (hash 'frame f 'race 'Terran 'enemy-race 'Protoss
             'minerals 200 'gas 0 'supply-used 15 'supply-cap 23
             'mineral-harvesters 12 'vespene-harvesters 0
             'base-x 32.0 'base-y 32.0 'natural-x 60.0 'natural-y 32.0 'enemy-x 152.0 'enemy-y 152.0
             'mineral-patches (list (hash 'id 85901 'type 'mineral-field 'x 26.0 'y 32.0 'mineral-contents 1500))
             'ally-buildings (list (hash 'id 85001 'type 'command-center 'x 32.0 'y 32.0 'hp 1500.0 'max-hp 1500.0 'build-progress 1.0))
             'ally-units
             (append
              (for/list ([i (in-range 11)])
                (hash 'id (+ 85101 i) 'type 'scv 'x (+ 33.0 (* 0.4 i)) 'y 32.0 'hp 45.0 'max-hp 45.0))
              (list (hash 'id def-20t-tag 'type 'scv 'x 52.0 'y 32.0 'hp 45.0 'max-hp 45.0
                          'orders (list (hash 'ability-id 23 'target-x 36.0 'target-y 32.0)))))
             'enemy-units
             (for/list ([i (in-range 8)])
               (hash 'id (+ 85201 i) 'type 'probe 'x (+ 34.0 (* 0.5 i)) 'y 32.5
                     'hp 20.0 'max-hp 20.0 'shield 20.0 'max-shield 20.0))))
     (define peeled-20t-to-gather? #f)
     (for ([f (in-range 500 548 4)])
       (define r (step-live-bot-runtime! rt-wr (mk-wr-obs f)))
       (for ([c (in-list (step-wire-cmds r))])
         (when (and (memv (fairplay-unit-cmd-ability-id c) '(1 295 298 1183 3666))
                    (memv def-20t-tag (fairplay-unit-cmd-unit-tags c)))
           (set! peeled-20t-to-gather? #t))))
     (check-false peeled-20t-to-gather?
                  "Healthy worker-rush defender at 20.0t (<=22.0t) must NOT be peeled back to gather during active rush")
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
                   "Post-proxy train-batch must select home Barracks 87011 (<=30t) ahead of stranded proxy Barracks 87010 (>30t)"))))

(unless (= (run-tests fairplay-budget-suite) 0)
  (exit 1))
(printf "[FAIRPLAY_BUDGET_TESTS] ALL PASSED\n")
