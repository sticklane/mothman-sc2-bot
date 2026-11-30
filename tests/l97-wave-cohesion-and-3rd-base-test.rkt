#lang racket/base

;; Loop 97 Regression Suite:
;;   1. Track 1A (`operation-controller.rkt`):
;;      - Completed enemy Natural/3rd (>26t) + eco-behind + +1 upgrade vs >=1200 standing
;;        enemy army floors `base-commit-thresh` at >= 0.90 (stops sub-parity suicide commits).
;;      - Once in `'commit-push` inside <=22t local clash, holds `'commit-push` down to
;;        `retreat-thresh` instead of snapping backward to `'pre-arc-hold` (`zero_fire_retreat`).
;;   2. Track 1B (`staging-groups.rkt`):
;;      - Under `combat-suppress-attack? #t` + active combat production, sub-threshold
;;        (`< min-sup`) cross-map reinforcement trickles batch for `2 * max-wait` instead
;;        of leaking every 4.3s, while still releasing at `2 * max-wait` or `>= min-sup`.
;;   3. Track 2A & 2B (`operation-controller.rkt` & `multiprong-coordinator.rkt`):
;;      - High-sustain caster ball (`>= 8` Queens/Infestors/Vipers) adds +0.18 surcharge
;;        until `>= 3` splash/EMP breakers join.
;;      - Greedy 4-base opponent vs 2-base Mothman (`greedy-outer-base-punish-ok?`) dispatches
;;        bounded non-Ling/Zealot mobile raid packs (e.g. Hellions/Roaches/Stalkers) onto
;;        unguarded outer expansions even when outnumbered (< 0.90x total army supply).
;;   4. Track 3A & 3B (`macro-game-plan.rkt`, `escrow-engine.rkt`, `priority-macro-brain.rkt`):
;;      - `two-base-oversaturated-third-due?` unlocks 3rd-base target & >= 1.45 urgency at
;;        42 Probes/SCVs (36 Drones), and schedules/escrows 3rd Nexus/Hatchery even vs
;;        Skytoss/Roaches or without Roach Warren.
;;      - `compute-target-comp-mix` scales Vikings / Blink Stalkers + Tempests / Corruptors
;;        and decays ground-only Immortals/Colossi/Tanks vs mass capital air (>= 4).

(require racket/set
         "../lib/sc2-game-constants.rkt"
         "../lib/opponent-world-model.rkt"
         "../lib/tactics/operation-controller.rkt"
         "../lib/tactics/staging-groups.rkt"
         "../lib/tactics/multiprong-coordinator.rkt"
         "../lib/plan/macro-game-plan.rkt"
         "../lib/econ/escrow-engine.rkt"
         "../lib/priority-macro-brain.rkt")

(define failures 0)
(define passed 0)

(define (check-true label ok? [detail ""])
  (if ok?
      (set! passed (add1 passed))
      (begin
        (set! failures (add1 failures))
        (printf "FAIL [~a]: ~a\n" label detail))))

(define (mk-u id sym x y #:hp [hp 100.0] #:shield [sh 0.0] #:flying [fly #f] #:bp [bp 1.0])
  (hasheq 'id id 'tag id 'type sym 'raw-type sym
          'x x 'y y 'z 8.0
          'hp hp 'health hp 'max-hp hp
          'shield sh 'shields sh 'max-shield sh
          'flying fly 'is-flying fly
          'build-progress bp))

;; -----------------------------------------------------------------------------
;; 1. Track 1A: Commit Floor vs Standing Army & 22t Clash Commit Stability
;; -----------------------------------------------------------------------------
(let ()
  (define ally-ths
    (list (mk-u 1 'nexus 32.0 32.0 #:hp 1000.0 #:shield 1000.0)
          (mk-u 2 'nexus 56.0 32.0 #:hp 1000.0 #:shield 1000.0)))
  (define enemy-completed-3ths
    (list (mk-u 10 'hatchery 160.0 160.0 #:hp 1500.0 #:bp 1.0)
          (mk-u 11 'hatchery 132.0 160.0 #:hp 1500.0 #:bp 1.0)
          (mk-u 12 'hatchery 160.0 120.0 #:hp 1500.0 #:bp 1.0)
          (mk-u 13 'hatchery 115.0 155.0 #:hp 1500.0 #:bp 1.0)))
  ;; 8 Stalkers (~1400 val) vs 16 Roaches (~1600-2000 val): ~0.72x sub-parity army
  (define stalkers-8
    (for/list ([i (in-range 8)])
      (mk-u (+ 100 i) 'stalker (+ 70.0 (* 0.4 i)) 55.0 #:hp 80.0 #:shield 80.0)))
  (define enemy-roaches-16
    (for/list ([i (in-range 16)])
      (mk-u (+ 200 i) 'roach (+ 130.0 (* 0.4 i)) 130.0 #:hp 145.0)))
  (define eco-behind-owm
    (owm-control-signals
     4 4 3 #f #f #f #f
     4 4 1800 300 12000 2000
     62 0 4 4 0
     0 0 #f #f #f 0.0 #f #f
     32 2000 32 2000 0 #f #f 0 0 0
     -1 'MacroStandard))
  (define p-subparity
    (evaluate-tactical-operation
     #:frame 9000 #:race 'Protoss #:live-obs? #t
     #:combat-units stalkers-8 #:enemy-units enemy-roaches-16
     #:ally-buildings ally-ths #:enemy-buildings enemy-completed-3ths
     #:owm-signals eco-behind-owm
     #:ally-upgrades '(protoss-ground-weapons-1) #:enemy-upgrades '()
     #:base-x 32.0 #:base-y 32.0 #:nat-x 56.0 #:nat-y 32.0
     #:enemy-x 160.0 #:enemy-y 160.0 #:our-bases 2 #:our-workers 40))
  (check-true "T1a-subparity-army-holds-despite-eco-behind-and-upg-lead"
              (and (not (eq? (tactical-op-plan-op-mode p-subparity) 'commit-push))
                   (eq? (tactical-op-plan-rationale p-subparity) 'below-commit-threshold)
                   (tactical-op-plan-suppress-main-attack? p-subparity))
              (format "mode=~a rat=~a ratio=~a"
                      (tactical-op-plan-op-mode p-subparity)
                      (tactical-op-plan-rationale p-subparity)
                      (tactical-op-plan-eff-power-ratio p-subparity)))

  ;; 22t local clash commit stability: once `'commit-push` is active on `op-state`,
  ;; stepping into <=22t local clash at ~0.85x (above retreat-thresh) stays `'commit-push`!
  (define st-clash (make-tactical-op-state))
  (define stalkers-12-far
    (for/list ([i (in-range 12)])
      (mk-u (+ 300 i) 'stalker (+ 90.0 (* 0.3 i)) 90.0 #:hp 80.0 #:shield 80.0)))
  (define roaches-11-far
    (for/list ([i (in-range 11)])
      (mk-u (+ 400 i) 'roach (+ 125.0 (* 0.3 i)) 125.0 #:hp 145.0)))
  (define p-commit-open
    (evaluate-tactical-operation
     #:frame 9200 #:race 'Protoss #:live-obs? #t
     #:combat-units stalkers-12-far #:enemy-units roaches-11-far
     #:ally-buildings ally-ths
     #:base-x 32.0 #:base-y 32.0 #:nat-x 56.0 #:nat-y 32.0
     #:enemy-x 160.0 #:enemy-y 160.0 #:our-bases 2 #:state st-clash))
  ;; Step into <=22t contact with 10 Stalkers vs 11 Roaches (~0.82-0.88x > retreat-thresh)
  (define stalkers-10-in22
    (for/list ([i (in-range 10)])
      (mk-u (+ 300 i) 'stalker (+ 110.0 (* 0.3 i)) 110.0 #:hp 80.0 #:shield 80.0)))
  (define p-commit-clash
    (evaluate-tactical-operation
     #:frame 9220 #:race 'Protoss #:live-obs? #t
     #:combat-units stalkers-10-in22 #:enemy-units roaches-11-far
     #:ally-buildings ally-ths
     #:base-x 32.0 #:base-y 32.0 #:nat-x 56.0 #:nat-y 32.0
     #:enemy-x 160.0 #:enemy-y 160.0 #:our-bases 2 #:state st-clash))
  (check-true "T1b-already-committed-22t-clash-stays-commit-push-above-retreat-thresh"
              (and (eq? (tactical-op-plan-op-mode p-commit-open) 'commit-push)
                   (eq? (tactical-op-plan-op-mode p-commit-clash) 'commit-push))
              (format "open=~a clash=~a ratio=~a"
                      (tactical-op-plan-op-mode p-commit-open)
                      (tactical-op-plan-op-mode p-commit-clash)
                      (tactical-op-plan-eff-power-ratio p-commit-clash))))

;; -----------------------------------------------------------------------------
;; 2. Track 1B: Sub-Threshold Cross-Map Trickle Batching Under Hold/Regroup
;; -----------------------------------------------------------------------------
(let ()
  (define z-bldgs
    (list (mk-u 1 'hatchery 32.5 32.5 #:hp 1500.0)
          (mk-u 2 'hatchery 62.5 32.5 #:hp 1500.0)))
  (define front-roaches
    (for/list ([i (in-range 6)])
      (mk-u (+ 50 i) 'roach 115.0 (+ 110.0 i) #:hp 145.0)))
  (define trickle-roach (list (mk-u 90 'roach 35.0 32.5 #:hp 145.0)))
  (define mgr (make-staging-group-manager))
  (void
   (step-staging-groups! mgr #:frame 8000 #:live-obs? #t
                         #:ally-units (append front-roaches trickle-roach)
                         #:combat-units (append front-roaches trickle-roach)
                         #:ally-buildings z-bldgs #:enemy-units '()
                         #:in-production-counts (hasheq 'roach 3)
                         #:combat-suppress-attack? #t
                         #:base-x 32.5 #:base-y 32.5 #:nat-x 62.5 #:nat-y 32.5
                         #:enemy-anchor-x 165.0 #:enemy-anchor-y 165.0))
  ;; At +105f (> single 96f Zerg wait, < 192f 2-cycle wait), lone 2-supply Roach STILL batches!
  (define r-105
    (step-staging-groups! mgr #:frame 8105 #:live-obs? #t
                          #:ally-units (append front-roaches trickle-roach)
                          #:combat-units (append front-roaches trickle-roach)
                          #:ally-buildings z-bldgs #:enemy-units '()
                          #:in-production-counts (hasheq 'roach 3)
                          #:combat-suppress-attack? #t
                          #:base-x 32.5 #:base-y 32.5 #:nat-x 62.5 #:nat-y 32.5
                          #:enemy-anchor-x 165.0 #:enemy-anchor-y 165.0))
  ;; At +196f (>= 2 * 96f), bounded anti-stall releases cleanly!
  (define r-196
    (step-staging-groups! mgr #:frame 8196 #:live-obs? #t
                          #:ally-units (append front-roaches trickle-roach)
                          #:combat-units (append front-roaches trickle-roach)
                          #:ally-buildings z-bldgs #:enemy-units '()
                          #:in-production-counts (hasheq 'roach 3)
                          #:combat-suppress-attack? #t
                          #:base-x 32.5 #:base-y 32.5 #:nat-x 62.5 #:nat-y 32.5
                          #:enemy-anchor-x 165.0 #:enemy-anchor-y 165.0))
  (check-true "T1c-sub-threshold-cross-map-trickle-holds-through-105f-and-releases-at-196f"
              (and (memq 'main-reinforce (staging-step-result-staging-groups r-105))
                   (memq 'main-reinforce (staging-step-result-dispatched-groups r-196)))
              (format "r105=~a r196=~a"
                      (staging-step-result-staging-groups r-105)
                      (staging-step-result-dispatched-groups r-196))))

;; -----------------------------------------------------------------------------
;; 3. Track 2A & 2B: High-Sustain Ball Surcharge & Greedy Outer-Base Multiprong
;; -----------------------------------------------------------------------------
(let ()
  (define ally-ths
    (list (mk-u 1 'nexus 32.0 32.0 #:hp 1000.0 #:shield 1000.0)
          (mk-u 2 'nexus 56.0 32.0 #:hp 1000.0 #:shield 1000.0)))
  (define enemy-queens-10
    (for/list ([i (in-range 10)])
      (mk-u (+ 500 i) 'queen (+ 130.0 (* 0.4 i)) 130.0 #:hp 175.0)))
  (define stalkers-9
    (for/list ([i (in-range 9)])
      (mk-u (+ 600 i) 'stalker (+ 70.0 (* 0.4 i)) 55.0 #:hp 80.0 #:shield 80.0)))
  (define stalkers-plus-colossi
    (append (for/list ([i (in-range 6)])
              (mk-u (+ 620 i) 'stalker (+ 70.0 (* 0.4 i)) 55.0 #:hp 80.0 #:shield 80.0))
            (for/list ([i (in-range 3)])
              (mk-u (+ 640 i) 'colossus (+ 71.0 (* 0.5 i)) 56.0 #:hp 200.0 #:shield 150.0))))
  (define p-nosplash
    (evaluate-tactical-operation
     #:frame 9500 #:race 'Protoss #:live-obs? #t
     #:combat-units stalkers-9 #:enemy-units enemy-queens-10
     #:ally-buildings ally-ths #:base-x 32.0 #:base-y 32.0 #:nat-x 56.0 #:nat-y 32.0
     #:enemy-x 160.0 #:enemy-y 160.0 #:our-bases 2))
  (define p-withsplash
    (evaluate-tactical-operation
     #:frame 9500 #:race 'Protoss #:live-obs? #t
     #:combat-units stalkers-plus-colossi #:enemy-units enemy-queens-10
     #:ally-buildings ally-ths #:base-x 32.0 #:base-y 32.0 #:nat-x 56.0 #:nat-y 32.0
     #:enemy-x 160.0 #:enemy-y 160.0 #:our-bases 2))
  (check-true "T2a-high-sustain-queen-ball-adds-surcharge-without-splash-and-clears-with-colossi"
              (and (tactical-op-plan-suppress-main-attack? p-nosplash)
                   (eq? (tactical-op-plan-rationale p-nosplash) 'below-commit-threshold)
                   (eq? (tactical-op-plan-op-mode p-withsplash) 'commit-push))
              (format "nosplash=~a(~a,r=~a) withsplash=~a(r=~a)"
                      (tactical-op-plan-op-mode p-nosplash)
                      (tactical-op-plan-rationale p-nosplash)
                      (tactical-op-plan-eff-power-ratio p-nosplash)
                      (tactical-op-plan-op-mode p-withsplash)
                      (tactical-op-plan-eff-power-ratio p-withsplash)))

  ;; Greedy 4-base opponent vs 2-base Terran: outnumbered (26 sup vs 36 sup) still dispatches Hellion/Marine raid!
  (define mp-st (make-multiprong-state))
  (define t-ths-2
    (list (mk-u 1 'command-center 30.0 30.0 #:hp 1500.0)
          (mk-u 2 'orbital-command 56.0 30.0 #:hp 1500.0)))
  (define e-ths-4
    (list (mk-u 10 'hatchery 160.0 160.0 #:hp 1500.0)
          (mk-u 11 'hatchery 134.0 160.0 #:hp 1500.0)
          (mk-u 12 'hatchery 160.0 124.0 #:hp 1500.0)
          (mk-u 13 'hatchery 60.0 150.0 #:hp 1500.0))) ;; exposed outer 4th base far from enemy army
  (define t-army-26
    (append (for/list ([i (in-range 4)]) (mk-u (+ 700 i) 'hellion (+ 62.0 i) 65.0 #:hp 90.0))
            (for/list ([i (in-range 18)]) (mk-u (+ 720 i) 'marine (+ 60.0 (* 0.3 i)) 55.0 #:hp 45.0))))
  (define e-army-36
    (for/list ([i (in-range 18)]) (mk-u (+ 800 i) 'roach (+ 132.0 (* 0.3 i)) 152.0 #:hp 145.0)))
  (define mp-res
    (step-multiprong-coordinator!
     mp-st #:frame 8500 #:live-obs? #t #:race 'Terran
     #:ally-units t-army-26 #:combat-units t-army-26 #:ally-townhalls t-ths-2
     #:enemy-units e-army-36 #:enemy-townhalls e-ths-4
     #:base-x 30.0 #:base-y 30.0 #:enemy-x 160.0 #:enemy-y 160.0))
  (check-true "T2b-greedy-4base-opponent-triggers-bounded-non-ling-outer-base-raid"
              (and (memq (multiprong-result-mode mp-res) '(counter-backstab dual-prong))
                   (>= (set-count (multiprong-result-handled-tags mp-res)) 2)
                   (<= (set-count (multiprong-result-handled-tags mp-res)) 6))
              (format "mode=~a claimed=~a"
                      (multiprong-result-mode mp-res)
                      (set-count (multiprong-result-handled-tags mp-res)))))

;; -----------------------------------------------------------------------------
;; 4. Track 3A & 3B: Two-Base Oversaturation 3rd Base & Anti-Capital-Air Comp
;; -----------------------------------------------------------------------------
(let ()
  (check-true "T3a-two-base-oversaturated-predicate-zerg-36-protoss-44"
              (and (two-base-oversaturated-third-due?
                    'Zerg #:active-bases 2 #:total-bases 2 #:workers 36 #:army-supply 16)
                   (not (two-base-oversaturated-third-due?
                         'Protoss #:active-bases 2 #:total-bases 2 #:workers 42 #:army-supply 20))
                   (two-base-oversaturated-third-due?
                    'Protoss #:active-bases 2 #:total-bases 2 #:workers 44 #:army-supply 20)))

  (define plan-oversat
    (build-macro-game-plan
     #:race 'Protoss #:enemy-race 'Protoss #:frame (SC2-SECONDS->FRAMES 380.0)
     #:workers 44 #:active-bases 2 #:total-bases 2
     #:army-supply 22 #:enemy-threat-supply 0 #:under-attack? #f
     #:enemy-unit-counts (hasheq 'tempest 4)
     #:enemy-building-counts (hasheq 'nexus 2 'fleet-beacon 1)))
  (check-true "T3b-macro-plan-unlocks-3rd-base-and-high-urgency-on-44w-2base-vs-tempests"
              (and (>= (macro-game-plan-target-bases plan-oversat) 3)
                   (>= (macro-game-plan-expand-urgency plan-oversat) 1.45))
              (format "tgt=~a urg=~a"
                      (macro-game-plan-target-bases plan-oversat)
                      (macro-game-plan-expand-urgency plan-oversat)))

  (define prio-oversat
    (compute-expansion-escrow-priority 480.0 #:race 'Protoss #:two-base-oversaturated? #t))
  (check-true "T3c-escrow-priority-elevates-to-645-on-two-base-oversaturation"
              (>= prio-oversat 645.0)
              (format "prio=~a" prio-oversat))

  ;; PMB live decision: Protoss at 46 Probes on 2 bases with 420M vs Tempests schedules 3rd Nexus!
  (reset-macro-escrow-tracker!)
  (define pmb-p-vs-tempest
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Protoss #:enemy-race 'Protoss #:frame (SC2-SECONDS->FRAMES 420.0)
      #:minerals 420 #:gas 120 #:supply-used 94 #:supply-cap 118
      #:workers 46 #:active-bases 2
      #:army-supply 30 #:enemy-threat-supply 0 #:under-attack? #f
      #:unit-counts (hasheq 'probe 46 'stalker 13 'observer 1)
      #:ready-building-counts (hasheq 'nexus 2 'pylon 10 'gateway 4 'warp-gate 4 'assimilator 4
                                      'cybernetics-core 1 'twilight-council 1 'stargate 1 'fleet-beacon 1)
      #:total-building-counts (hasheq 'nexus 2 'pylon 10 'gateway 4 'warp-gate 4 'assimilator 4
                                      'cybernetics-core 1 'twilight-council 1 'stargate 1 'fleet-beacon 1)
      #:researched-upgrades '(warp-gate-research blink)
      #:enemy-unit-counts (hasheq 'tempest 4)
      #:enemy-building-counts (hasheq 'nexus 3 'fleet-beacon 1))))
  (define p-ids (macro-brain-decision-scheduled-ids pmb-p-vs-tempest))
  (define p-save (macro-brain-decision-saving-for pmb-p-vs-tempest))
  (check-true "T3d-pmb-46w-2base-protoss-vs-tempests-expands-3rd-nexus"
              (or (not (not (memq 'nexus p-ids)))
                  (eq? p-save 'nexus))
              (format "ids=~s saving=~s" p-ids p-save))

  ;; Anti-capital-siege air comp mix scaling across P / T / Z
  (define mix-p-sky
    (compute-target-comp-mix 'Protoss 'Protoss
                             (hasheq 'tempest 6)
                             (hasheq 'fleet-beacon 1 'stargate 2)
                             (hasheq) #f #f
                             #:frame (SC2-SECONDS->FRAMES 540.0)))
  (define mix-t-sky
    (compute-target-comp-mix 'Terran 'Protoss
                             (hasheq 'tempest 4 'carrier 2)
                             (hasheq 'fleet-beacon 1)
                             (hasheq) #f #f
                             #:frame (SC2-SECONDS->FRAMES 540.0)))
  (define mix-z-sky
    (compute-target-comp-mix 'Zerg 'Protoss
                             (hasheq 'carrier 4 'tempest 2)
                             (hasheq 'fleet-beacon 1)
                             (hasheq) #f #f
                             #:frame (SC2-SECONDS->FRAMES 540.0)))
  (check-true "T3e-anti-capital-air-comp-scales-aa-and-decays-ground-only-heavy-units"
              (and (= (hash-ref mix-p-sky 'colossus 0.0) 0.0)
                   (< (hash-ref mix-p-sky 'immortal 0.0) 0.08)
                   (> (+ (hash-ref mix-p-sky 'stalker 0.0)
                         (hash-ref mix-p-sky 'tempest 0.0)
                         (hash-ref mix-p-sky 'carrier 0.0))
                      0.70)
                   (> (hash-ref mix-t-sky 'viking-fighter 0.0) 0.25)
                   (> (hash-ref mix-z-sky 'corruptor 0.0) 0.35))
              (format "P=~s T=~s Z=~s" mix-p-sky mix-t-sky mix-z-sky)))

(printf "l97-wave-cohesion-and-3rd-base-test: ~a passed, ~a failed\n" passed failures)
(when (> failures 0)
  (exit 1))
