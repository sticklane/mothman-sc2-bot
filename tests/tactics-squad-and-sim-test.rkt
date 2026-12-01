#lang racket/base

;; =============================================================================
;; `tests/tactics-squad-and-sim-test.rkt`
;; Wave 2.1 Unit & Physics Verification Suite for Clean-Sheet `lib/tactics/`
;; =============================================================================

(require rackunit
         rackunit/text-ui
         racket/flonum
         racket/list
         racket/math
         "../lib/perception/frame-perception.rkt"
         "../lib/opponent-world-model.rkt"
         "../lib/tactics/tactics-types.rkt"
         "../lib/tactics/combat-sim.rkt"
         "../lib/tactics/squad-registry.rkt"
         "../lib/tactics/squad-abilities.rkt"
         "../lib/tactics/squad-micro.rkt"
         "../lib/tactics/tactics-engine.rkt"
         "../lib/tactics/order-ledger.rkt"
         "../lib/tactics/concave-positioning.rkt")

(define (mk-unit id sym x y
                 #:hp [hp #f]
                 #:max-hp [max-hp #f]
                 #:shield [sh #f]
                 #:energy [en 0.0]
                 #:z [z 8.0]
                 #:cd [cd 0.0]
                 #:cloak [cloak 0]
                 #:burrowed? [burrowed? #f]
                 #:cargo [cargo 0])
  (define p (lookup-sim-unit-profile sym))
  (define eff-mhp (or max-hp (sim-unit-profile-max-hp p)))
  (define eff-hp (or hp eff-mhp))
  (define eff-sh (or sh (sim-unit-profile-max-shield p)))
  (hasheq 'id id
          'tag id
          'type sym
          'unit-type sym
          'x (exact->inexact x)
          'y (exact->inexact y)
          'z (exact->inexact z)
          'hp (exact->inexact eff-hp)
          'max-hp (exact->inexact eff-mhp)
          'shield (exact->inexact eff-sh)
          'max-shields (sim-unit-profile-max-shield p)
          'energy (exact->inexact en)
          'weapon-cooldown (exact->inexact cd)
          'cloak cloak
          'burrowed burrowed?
          'cargo-space-taken cargo
          'display-type 1
          'build-progress 1.0))

(define (mk-bldg id sym x y #:rem-min [rem-min 1500.0] #:harv [harv 16])
  (hasheq 'id id
          'tag id
          'type sym
          'unit-type sym
          'x (exact->inexact x)
          'y (exact->inexact y)
          'z 8.0
          'hp 1500.0
          'max-hp 1500.0
          'shield 0.0
          'display-type 1
          'build-progress 1.0
          'remaining-minerals (exact->inexact rem-min)
          'assigned-harvesters harv))

;; -----------------------------------------------------------------------------
;; 1. Combat Simulator Speed (< 0.12 ms) & 7 Physical Laws
;; -----------------------------------------------------------------------------

(define tactics-wave21-suite
  (test-suite
   "Wave 2.1 Tactics & Squad Simulation Engine"

(test-case "16-step combat-sim latency < 0.12 ms on mixed 200-supply armies"
  (define allies
    (append
     (for/list ([i (in-range 14)]) (mk-unit (+ 100 i) 'roach (+ 60.0 (* 0.4 i)) 60.0))
     (for/list ([i (in-range 6)])  (mk-unit (+ 120 i) 'ravager (+ 58.0 (* 0.5 i)) 59.0))
     (for/list ([i (in-range 10)]) (mk-unit (+ 140 i) 'hydralisk (+ 57.0 (* 0.4 i)) 61.0))
     (list (mk-unit 160 'queen 56.0 60.0 #:energy 100.0))))
  (define enemies
    (append
     (for/list ([i (in-range 18)]) (mk-unit (+ 200 i) 'marine (+ 72.0 (* 0.3 i)) 60.0))
     (for/list ([i (in-range 6)])  (mk-unit (+ 230 i) 'marauder (+ 71.0 (* 0.4 i)) 61.0))
     (for/list ([i (in-range 3)])  (mk-unit (+ 250 i) 'siege-tank-sieged (+ 75.0 i) 60.0))
     (for/list ([i (in-range 2)])  (mk-unit (+ 260 i) 'medivac (+ 74.0 i) 60.0 #:energy 80.0))))
  ;; Warm up JIT
  (for ([_ (in-range 40)])
    (simulate-squad-engagement allies enemies
                               #:ally-upgrades '(glial-reconstitution grooved-spines zerg-missile-weapons-1)
                               #:enemy-upgrades '(stimpack terran-infantry-weapons-1)))
  (define t0 (current-inexact-milliseconds))
  (define iters 400)
  (for ([_ (in-range iters)])
    (simulate-squad-engagement allies enemies
                               #:ally-upgrades '(glial-reconstitution grooved-spines zerg-missile-weapons-1)
                               #:enemy-upgrades '(stimpack terran-infantry-weapons-1)))
  (define elapsed-ms (- (current-inexact-milliseconds) t0))
  (define mean-ms (/ elapsed-ms (exact->inexact iters)))
  (printf "  [bench] combat-sim 16-step rollout mean = ~a ms\n"
          (/ (round (* mean-ms 1000.0)) 1000.0))
  (check-true (< mean-ms 0.12)
              (format "expected < 0.12 ms per rollout, got ~a ms" mean-ms)))

(test-case "Closing-time attrition & Siege Tank standoff without unit-name lists"
  ;; 7 Roaches at x=50 facing 4 Sieged Tanks + 6 Marines at x=64 (14 tiles away)
  (define roaches
    (for/list ([i (in-range 7)]) (mk-unit (+ 10 i) 'roach 50.0 (+ 48.0 (* 0.6 i)))))
  (define siege-line
    (append
     (for/list ([i (in-range 4)]) (mk-unit (+ 50 i) 'siege-tank-sieged 64.0 (+ 48.0 i)))
     (for/list ([i (in-range 6)]) (mk-unit (+ 60 i) 'marine 62.0 (+ 48.0 (* 0.5 i))))))
  (define v (simulate-squad-engagement roaches siege-line))
  (check-equal? (sim-verdict-recommended-action v) 'standoff)
  (check-true (>= (sim-verdict-standoff-radius v) 15.4))
  (check-true (> (sim-verdict-first-contact-loss-frac v) 0.25))

  ;; Conversely, overwhelming Roach + Ravager + Viper force breaks the same line cleanly
  (define breaker-force
    (append
     (for/list ([i (in-range 18)]) (mk-unit (+ 100 i) 'roach 52.0 (+ 46.0 (* 0.5 i))))
     (for/list ([i (in-range 6)])  (mk-unit (+ 130 i) 'ravager 51.0 (+ 48.0 i)))
     (list (mk-unit 150 'viper 52.0 50.0 #:energy 150.0))))
  (define v-break
    (simulate-squad-engagement breaker-force siege-line
                               #:ally-upgrades '(glial-reconstitution zerg-missile-weapons-2)))
  (check-equal? (sim-verdict-recommended-action v-break) 'commit))

(test-case "Cliff high-ground 0-vision gating vs flying Observer spotter"
  (define low-stalkers
    (for/list ([i (in-range 8)]) (mk-unit (+ 10 i) 'stalker 45.0 (+ 45.0 (* 0.5 i)) #:z 8.0)))
  (define high-marauders
    (for/list ([i (in-range 4)]) (mk-unit (+ 40 i) 'marauder 50.0 (+ 45.0 (* 0.5 i)) #:z 10.0)))
  ;; Without high-ground vision, ground Stalkers deal 0 uphill DPS -> standoff/retreat
  (define v-blind (simulate-squad-engagement low-stalkers high-marauders))
  (check-not-equal? (sim-verdict-recommended-action v-blind) 'commit)
  ;; Adding 1 flying Observer unlocks uphill vision -> Stalkers crush 4 Marauders
  (define v-vis
    (simulate-squad-engagement (cons (mk-unit 99 'observer 47.0 46.0 #:z 10.0) low-stalkers)
                               high-marauders))
  (check-equal? (sim-verdict-recommended-action v-vis) 'commit))

(test-case "Cloak & burrow stealth physics gates undetected Lurkers / DTs"
  (define marines
    (for/list ([i (in-range 14)]) (mk-unit (+ 10 i) 'marine 50.0 (+ 50.0 (* 0.4 i)))))
  (define lurkers
    (for/list ([i (in-range 3)])
      (mk-unit (+ 70 i) 'lurker-burrowed 58.0 (+ 50.0 i) #:cloak 1 #:burrowed? #t)))
  (define v-no-det (simulate-squad-engagement marines lurkers #:allow-orbital-scan? #f))
  (check-true (sim-verdict-blocked-by-stealth? v-no-det))
  (check-equal? (sim-verdict-recommended-action v-no-det) 'await-detector)

  ;; Enabling Orbital Scan or mobile Raven unlocks targeted DPS
  (define v-scan (simulate-squad-engagement (cons (mk-unit 95 'raven 51.0 51.0) marines)
                                            lurkers
                                            #:ally-upgrades '(stimpack terran-infantry-weapons-2)))
  (check-false (sim-verdict-blocked-by-stealth? v-scan)))

(test-case "Choke aperture flux cap reduces melee swarm trade ratio vs open field"
  (define lings
    (for/list ([i (in-range 24)]) (mk-unit (+ 10 i) 'zergling 46.0 (+ 48.0 (* 0.25 i)))))
  (define zealots-stalkers
    (append
     (for/list ([i (in-range 4)]) (mk-unit (+ 60 i) 'zealot 51.0 (+ 49.0 (* 0.6 i))))
     (for/list ([i (in-range 5)]) (mk-unit (+ 70 i) 'stalker 53.0 (+ 48.5 (* 0.6 i))))))
  (define v-open  (simulate-squad-engagement lings zealots-stalkers #:choke-width 24.0))
  (define v-choke (simulate-squad-engagement lings zealots-stalkers #:choke-width 2.8))
  (check-true (< (sim-verdict-trade-ratio v-choke) (sim-verdict-trade-ratio v-open))))

(test-case "Counterfactual Commit vs Retreat prevents ZERO_KILL_COLLAPSE"
  ;; Slow Marines trapped at d=2.5t inside 5 Sieged Tanks + 6 Marauders:
  ;; turning around loses the whole squad for 0 kills, so fighting beats retreating
  (define trapped-marines
    (for/list ([i (in-range 8)]) (mk-unit (+ 10 i) 'marine 60.0 (+ 60.0 (* 0.4 i)))))
  (define ambush
    (append
     (for/list ([i (in-range 4)]) (mk-unit (+ 40 i) 'siege-tank-sieged 68.0 (+ 60.0 i)))
     (for/list ([i (in-range 6)]) (mk-unit (+ 50 i) 'marauder 62.0 (+ 60.0 (* 0.5 i))))))
  (define v-trapped (simulate-squad-engagement trapped-marines ambush))
  (check-true (> (sim-verdict-commit-net-delta v-trapped)
                 (sim-verdict-retreat-net-delta v-trapped)))
  (check-equal? (sim-verdict-recommended-action v-trapped) 'commit))

;; -----------------------------------------------------------------------------
;; 2. Single-Owner Squad Partition, Convoy Merge & Own-Territory Non-Retreat
;; -----------------------------------------------------------------------------

(test-case "Bijective squad ownership, convoy staging, and own-territory non-retreat"
  (define eng (make-tactics-engine-state))
  (define home-ths
    (list (mk-bldg 1 'command-center 32.5 32.5)
          (mk-bldg 2 'orbital-command 45.0 45.0)))
  ;; Main army of 10 Marines at (100, 100), plus 2 newly spawned Marines at (44, 44)
  (define main-units
    (for/list ([i (in-range 10)]) (mk-unit (+ 100 i) 'marine (+ 100.0 (* 0.5 i)) 100.0)))
  (define trickle-units
    (list (mk-unit 201 'marine 44.0 44.0)
          (mk-unit 202 'marauder 44.5 44.5)
          (mk-unit 301 'raven 99.0 99.0)))
  (define fp1
    (build-frame-perception 100 (append main-units trickle-units) home-ths '() '()
                            #:supply-used 40.0 #:supply-cap 54.0 #:race 'Terran))
  ;; Seed main-units into 'main-army first, then check trickle staging
  (define reg (tactics-engine-state-registry eng))
  (for ([u (in-list main-units)])
    (hash-set! (squad-registry-tag-owner reg) (hash-ref u 'id) 'main-army)
    (hash-set! (squad-registry-tag-assigned-frame reg) (hash-ref u 'id) 0))

  (define intent1 (make-default-macro-tactical-intent
                   #:defend-bases-xy '((32.5 . 32.5) (45.0 . 45.0))
                   #:harass-enabled? #f))
  (define budget1 (make-default-fairplay-tactical-budget
                   #:frame 100 #:cam-x 100.0 #:cam-y 100.0 #:focused-squad-id 'main-army))
  (define res1 (step-tactics-engine! eng fp1 #f intent1 budget1 (make-order-ledger)))

  ;; 3-supply trickle (1 Marine + 1 Marauder = 3 sup < 6.0 min convoy) stays in 'reinforce-staging ('regroup)
  (define reinf-v
    (for/or ([sv (in-list (tactics-step-result-squad-views res1))])
      (and (eq? (squad-view-id sv) 'reinforce-staging) sv)))
  (check-not-false reinf-v)
  (check-equal? (squad-view-state reinf-v) 'regroup)
  (check-equal? (squad-registry-owner-of reg 201) 'reinforce-staging)
  (check-equal? (squad-registry-owner-of reg 301) 'detectors-support)

  ;; Home breach at natural (47, 47) immediately pulls reinforcements & holds own territory (NEVER 'retreat)
  (define attackers
    (for/list ([i (in-range 12)]) (mk-unit (+ 500 i) 'roach 47.0 (+ 46.0 (* 0.4 i)))))
  (define fp2
    (build-frame-perception 120 (append main-units trickle-units) home-ths attackers '()
                            #:supply-used 40.0 #:supply-cap 54.0 #:race 'Terran))
  (define res2 (step-tactics-engine! eng fp2 #f intent1 budget1 (make-order-ledger)))
  (check-true (tactics-step-result-home-under-breach? res2))
  (define hd-v
    (for/or ([sv (in-list (tactics-step-result-squad-views res2))])
      (and (eq? (squad-view-id sv) 'home-defense) sv)))
  (check-not-false hd-v)
  (check-not-equal? (squad-view-state hd-v) 'retreat))

(test-case "assert-disjoint-squad-commands! rejects cross-squad theft, duplicates & offscreen focus-fire"
  (define reg (make-squad-registry))
  (hash-set! (squad-registry-tag-owner reg) 101 'main-army)
  (hash-set! (squad-registry-tag-owner reg) 102 'home-defense)
  ;; Cross-squad tag theft -> contract error
  (check-exn
   exn:fail?
   (lambda ()
     (assert-disjoint-squad-commands!
      reg
      (list (tactical-command-batch 'main-army 'viewport-box #t 'batch-move 'move '(101 102) 0 50.0 50.0 #f)))))
  ;; Same-tick duplicate unit tag -> contract error
  (check-exn
   exn:fail?
   (lambda ()
     (assert-disjoint-squad-commands!
      reg
      (list (tactical-command-batch 'main-army 'viewport-box #t 'batch-move 'move '(101) 0 50.0 50.0 #f)
            (tactical-command-batch 'main-army 'viewport-box #t 'batch-attack-pos 'attack '(101) 0 60.0 60.0 #f)))))
  ;; Off-screen targeted focus-fire -> contract error
  (check-exn
   exn:fail?
   (lambda ()
     (assert-disjoint-squad-commands!
      reg
      (list (tactical-command-batch 'main-army 'control-group #f 'batch-attack-unit 'attack '(101) 999 #f #f #f)))))
  ;; 3-tag Archon merge -> contract error
  (hash-set! (squad-registry-tag-owner reg) 103 'main-army)
  (hash-set! (squad-registry-tag-owner reg) 104 'main-army)
  (check-exn
   exn:fail?
   (lambda ()
     (assert-disjoint-squad-commands!
      reg
      (list (tactical-command-batch 'main-army 'viewport-box #t 'batch-ability-no-target 'archon-warp '(101 103 104) 0 #f #f #f))))))

;; -----------------------------------------------------------------------------
;; 3. Human-Cadence Batching: 45f/3.0t Off-Screen & 2-Cohort On-Screen Micro
;; -----------------------------------------------------------------------------

(test-case "Off-screen squads obey 45f cooldown, 3.0t minimap grid & zero targeted micro"
  (define eng (make-tactics-engine-state))
  (define marines
    (for/list ([i (in-range 8)]) (mk-unit (+ 10 i) 'marine (+ 80.0 (* 0.4 i)) 80.0)))
  (define enemies
    (list (mk-unit 90 'roach 85.0 80.0)))
  (define fp-f100 (build-frame-perception 100 marines '() enemies '() #:supply-used 16.0 #:supply-cap 30.0))
  ;; Camera is at home (32, 32), while main-army is off-screen at (80, 80)
  (define b-off1
    (make-default-fairplay-tactical-budget
     #:frame 100 #:cam-x 32.0 #:cam-y 32.0 #:focused-squad-id #f
     #:max-onscreen-batches 2 #:max-offscreen-batches 1))
  (define r1 (step-tactics-engine! eng fp-f100 #f #f b-off1 #f))
  (define bs1 (tactics-step-result-command-batches r1))
  (check-equal? (length bs1) 1)
  (define cmd1 (car bs1))
  (check-false (tactical-command-batch-requires-viewport? cmd1))
  (check-equal? (tactical-command-batch-selection-mode cmd1) 'control-group)
  (check-equal? (tactical-command-batch-target-tag cmd1) 0)
  ;; Verify 3.0-tile minimap grid quantization
  (check-true (< (abs (- (tactical-command-batch-target-x cmd1)
                         (* 3.0 (round (/ (tactical-command-batch-target-x cmd1) 3.0)))))
                 1e-6))

  ;; Frame 120 (only 20f < 45f elapsed): MUST emit 0 off-screen commands
  (define fp-f120 (build-frame-perception 120 marines '() (list (mk-unit 90 'roach 95.0 95.0)) '()))
  (define b-off2 (struct-copy fairplay-tactical-budget b-off1 [frame 120]))
  (define r2 (step-tactics-engine! eng fp-f120 #f #f b-off2 #f))
  (check-equal? (length (tactics-step-result-command-batches r2)) 0))

(test-case "On-screen fixated squad batches Stim + 2-cohort stutter-step + AoE split + 2-tag Archon"
  (define eng (make-tactics-engine-state))
  ;; 4 ready Marines (cd=0) + 4 cooling Marines (cd=9f) vs closing Zealots on camera
  (define bio
    (append
     (for/list ([i (in-range 4)]) (mk-unit (+ 10 i) 'marine (+ 60.0 (* 0.3 i)) 60.0 #:cd 0.0))
     (for/list ([i (in-range 4)]) (mk-unit (+ 20 i) 'marine (+ 59.5 (* 0.3 i)) 60.5 #:cd 9.0))))
  (define zealots
    (for/list ([i (in-range 3)]) (mk-unit (+ 80 i) 'zealot (+ 63.5 (* 0.3 i)) 60.0)))
  (define fp-on (build-frame-perception 200 bio '() zealots '() #:supply-used 20.0 #:supply-cap 40.0))

  ;; Unfixated camera (post-saccade 4f lock) -> 0 on-screen commands
  (define b-unfix
    (make-default-fairplay-tactical-budget
     #:frame 200 #:cam-x 60.0 #:cam-y 60.0 #:camera-fixated? #f
     #:focused-squad-id 'main-army #:max-onscreen-batches 3 #:max-offscreen-batches 0))
  (check-equal? (length (tactics-step-result-command-batches
                         (step-tactics-engine! eng fp-on #f #f b-unfix #f)))
                0)

  ;; Fixated camera -> frame 208 triggers 1 squad-wide Stimpack batch for all 8 Marines (zero duplicate tags!)
  (define b-fix (struct-copy fairplay-tactical-budget b-unfix [frame 208] [camera-fixated? #t]))
  (define r-fix
    (step-tactics-engine! eng fp-on #f #f b-fix #f #:ally-upgrades '(stimpack)))
  (define batches (tactics-step-result-command-batches r-fix))
  (check-equal? (length batches) 1)
  (define stim-b
    (for/or ([b (in-list batches)])
      (and (eq? (tactical-command-batch-ability-sym b) 'stimpack) b)))
  (check-not-false stim-b)
  (check-equal? (length (tactical-command-batch-unit-tags stim-b)) 8)

  ;; Next beat (frame 216, Stim already active): emits exact 2 cohorts (ready focus-fire + cooling shared move)
  (define fp-on2 (build-frame-perception 216 bio '() zealots '() #:supply-used 20.0 #:supply-cap 40.0))
  (define b-fix2 (struct-copy fairplay-tactical-budget b-fix [frame 216]))
  (define r-fix2
    (step-tactics-engine! eng fp-on2 #f #f b-fix2 #f #:ally-upgrades '(stimpack)))
  (define batches2 (tactics-step-result-command-batches r-fix2))
  (check-equal? (length batches2) 2)
  (check-true (ormap (lambda (b) (eq? (tactical-command-batch-kind b) 'batch-attack-unit)) batches2))
  (check-true (ormap (lambda (b) (eq? (tactical-command-batch-kind b) 'batch-move)) batches2))

  ;; Live Psi Storm hazard on squad immediately triggers <= 2 lateral wing split batches
  (define fp-storm (build-frame-perception 220 bio '() zealots '() #:supply-used 20.0 #:supply-cap 40.0))
  (define b-storm (struct-copy fairplay-tactical-budget b-fix [frame 220] [max-onscreen-batches 2]))
  (define r-storm
    (step-tactics-engine! eng fp-storm #f #f b-storm #f
                          #:ally-upgrades '(stimpack)
                          #:effects (list (hasheq 'type 'psi-storm 'x 60.2 'y 60.2 'radius 2.0))))
  (define storm-batches (tactics-step-result-command-batches r-storm))
  (check-true (and (>= (length storm-batches) 1) (<= (length storm-batches) 2)))
  (check-true (andmap (lambda (b) (eq? (tactical-command-batch-kind b) 'batch-move)) storm-batches))

  ;; Dry High Templars emit exact 2-tag Archon merge even when 3 dry HTs are present
  (define eng-p (make-tactics-engine-state))
  (define hts
    (list (mk-unit 31 'high-templar 70.0 70.0 #:energy 20.0)
          (mk-unit 32 'high-templar 70.5 70.0 #:energy 15.0)
          (mk-unit 33 'high-templar 71.0 70.0 #:energy 10.0)
          (mk-unit 34 'zealot 72.0 70.0)))
  (define fp-p (build-frame-perception 300 hts '() (list (mk-unit 91 'roach 75.0 70.0)) '()))
  (define b-p (make-default-fairplay-tactical-budget
               #:frame 300 #:cam-x 70.5 #:cam-y 70.0 #:camera-fixated? #t
               #:focused-squad-id 'main-army #:max-onscreen-batches 3 #:max-offscreen-batches 0))
  (define r-p (step-tactics-engine! eng-p fp-p #f #f b-p #f))
  (define arch-b
    (for/or ([b (in-list (tactics-step-result-command-batches r-p))])
      (and (eq? (tactical-command-batch-ability-sym b) 'archon-warp) b)))
  (check-not-false arch-b)
  (check-equal? (length (tactical-command-batch-unit-tags arch-b)) 2))

(test-case "Inlined compute-active-mining-spine-anchor shifts forward when home bases deplete"
  (define ths
    (list (mk-bldg 1 'nexus 32.0 32.0 #:rem-min 50.0  #:harv 0)
          (mk-bldg 2 'nexus 46.0 46.0 #:rem-min 80.0  #:harv 1)
          (mk-bldg 3 'nexus 68.0 52.0 #:rem-min 4800.0 #:harv 16)))
  (define spine (compute-active-mining-spine-anchor ths 160.0 160.0 #:fallback-pt '(46.0 . 46.0)))
  (check-true (pair? spine))
  (check-true (> (car spine) 68.0)))

(test-case "Fresh and stepped opponent-world-model integrate cleanly with step-tactics-engine!"
  (define eng (make-tactics-engine-state))
  (define fresh-owm (make-opponent-world-model 'Protoss))
  (check-false (opponent-world-model-last-summary fresh-owm))
  (define stalkers
    (for/list ([i (in-range 6)]) (mk-unit (+ 400 i) 'stalker (+ 55.0 (* 0.5 i)) 55.0)))
  (define fp-a (build-frame-perception 180 stalkers (list (mk-bldg 1 'nexus 32.5 32.5)) '() '()
                                       #:supply-used 24.0 #:supply-cap 38.0 #:race 'Protoss))
  ;; Fresh OWM (last-summary = #f) must not crash on owm-next-stale-ring-pad
  (define res-fresh (step-tactics-engine! eng fp-a fresh-owm #f #f #f))
  (check-true (tactics-step-result? res-fresh))

  ;; Stepped OWM (last-summary populated) + summary pass-through
  (define enemy-dt (mk-unit 901 'dark-templar 62.0 55.0 #:cloak 1))
  (step-opponent-world-model!
   fresh-owm
   (hasheq 'frame 224
           'enemy-race 'Protoss
           'ally-units stalkers
           'enemy-units (list enemy-dt)
           'enemy-buildings (list (mk-bldg 950 'dark-shrine 155.0 155.0))))
  (check-true (opponent-world-summary? (opponent-world-model-last-summary fresh-owm)))
  (define fp-b (build-frame-perception 224 stalkers (list (mk-bldg 1 'nexus 32.5 32.5)) (list enemy-dt) '()
                                       #:supply-used 24.0 #:supply-cap 38.0 #:race 'Protoss))
  (define res-stepped (step-tactics-engine! eng fp-b fresh-owm #f #f #f))
  (check-true (tactics-step-result-needs-mobile-detector? res-stepped)))

(test-case "Unit-mode 5-elem point (morph-liberator-ag), 4-elem unit (lock-on), & 2/4-elem burrow translation"
  (define acted (make-hasheqv))
  (define emitted '())
  (define rem 5)
  (define (emit! b)
    (for ([t (in-list (tactical-command-batch-unit-tags b))])
      (hash-set! acted t #t))
    (set! emitted (cons b emitted))
    (set! rem (- rem 1)))
  (attach-unit-mode-sexps!
   'main-army 60.0 60.0
   (list '(cast-spell 701 morph-liberator-ag 64.5 61.5)
         '(cast-spell 702 lock-on 888)
         '(burrow-down 703)
         '(burrow-down 704 burrow-widow-mine 2095)
         '(burrow-down 705 burrow-widow-mine 2095)
         '(cast-spell 706 morph-hellbat))
   acted emit! (lambda () rem))
  (define out (reverse emitted))
  ;; Verify 5-elem Liberator Defender Zone -> 'cast-point
  (define lib-b
    (for/or ([b (in-list out)])
      (and (eq? (tactical-command-batch-ability-sym b) 'morph-liberator-ag) b)))
  (check-not-false lib-b)
  (check-equal? (tactical-command-batch-kind lib-b) 'cast-point)
  (check-equal? (tactical-command-batch-target-x lib-b) 64.5)
  ;; Verify 4-elem Lock-On -> 'cast-unit
  (define cyc-b
    (for/or ([b (in-list out)])
      (and (eq? (tactical-command-batch-ability-sym b) 'lock-on) b)))
  (check-not-false cyc-b)
  (check-equal? (tactical-command-batch-kind cyc-b) 'cast-unit)
  (check-equal? (tactical-command-batch-target-tag cyc-b) 888)
  ;; Verify Widow Mine 4-elem burrows coalesced into 1 multi-tag batch
  (define wm-b
    (for/or ([b (in-list out)])
      (and (eq? (tactical-command-batch-ability-sym b) 'burrow-widow-mine) b)))
  (check-not-false wm-b)
  (check-equal? (tactical-command-batch-kind wm-b) 'batch-ability-no-target)
  (check-equal? (tactical-command-batch-unit-tags wm-b) '(704 705))
  ;; Verify 2-elem burrow-down emitted cleanly
  (check-true (ormap (lambda (b)
                       (and (eq? (tactical-command-batch-ability-sym b) 'burrow-down)
                            (equal? (tactical-command-batch-unit-tags b) '(703))))
                     out))
  ;; End-to-end live Liberator + Widow Mine mode trigger inside step-tactics-engine!
  (define eng-m (make-tactics-engine-state))
  (define mech-allies
    (list (mk-unit 801 'liberator 60.0 60.0)
          (mk-unit 802 'widow-mine 58.0 60.0)
          (mk-unit 803 'widow-mine 58.5 60.5)
          (mk-unit 804 'marauder 59.0 60.0)))
  (define ground-enemies
    (list (mk-unit 910 'roach 65.0 60.0)
          (mk-unit 911 'roach 65.5 60.5)))
  (define fp-m (build-frame-perception 300 mech-allies '() ground-enemies '()
                                       #:supply-used 20.0 #:supply-cap 40.0 #:race 'Terran))
  (define b-m (make-default-fairplay-tactical-budget
               #:frame 300 #:cam-x 60.0 #:cam-y 60.0 #:camera-fixated? #t
               #:focused-squad-id 'main-army #:max-onscreen-batches 4 #:max-offscreen-batches 0))
  (define res-m (step-tactics-engine! eng-m fp-m #f #f b-m #f))
  (define bs-m (tactics-step-result-command-batches res-m))
  (check-true (ormap (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'morph-liberator-ag)) bs-m)))

(test-case "Cross-map engagement contact invariance, Locust summon kiting, and 224f mode dwell hysteresis"
  ;; 1. 10 Corruptors at (76, 76) vs 2 Carriers at (132, 132): cross-map distance must NOT clip Corruptor DPS
  (define corruptors
    (for/list ([i (in-range 10)]) (mk-unit (+ 900 i) 'corruptor (+ 76.0 (* 0.5 i)) 76.0 #:hp 200.0)))
  (define carriers
    (for/list ([i (in-range 2)]) (mk-unit (+ 950 i) 'carrier (+ 132.0 (* 2.0 i)) 132.0 #:hp 300.0 #:shield 150.0)))
  (define v-corr (simulate-squad-engagement corruptors carriers #:posture 'counter-timing #:timing-commit? #t))
  (check-equal? (sim-verdict-recommended-action v-corr) 'commit)
  (check-true (> (sim-verdict-trade-ratio v-corr) 2.0))

  ;; 2. 6 Stalkers + 2 Sentries at (54, 36) vs 2 Sieged Tanks + Bunker + 12 Bio at (134, 134): must NOT commit blindly
  (define home-stalkers
    (append (for/list ([i (in-range 6)]) (mk-unit (+ 960 i) 'stalker (+ 54.0 (* 0.5 i)) 36.0 #:hp 80.0 #:shield 80.0))
            (for/list ([i (in-range 2)]) (mk-unit (+ 970 i) 'sentry (+ 53.0 i) 35.5 #:hp 40.0 #:shield 40.0))))
  (define siege-line
    (append (for/list ([i (in-range 2)]) (mk-unit (+ 980 i) 'siege-tank-sieged (+ 135.0 i) 135.0 #:hp 175.0))
            (for/list ([i (in-range 9)]) (mk-unit (+ 985 i) 'marine (+ 133.0 (* 0.3 i)) 133.0 #:hp 45.0))
            (for/list ([i (in-range 3)]) (mk-unit (+ 995 i) 'marauder (+ 132.5 (* 0.5 i)) 134.0 #:hp 125.0))))
  (define v-siege
    (simulate-squad-engagement home-stalkers siege-line
                               #:enemy-buildings (list (mk-bldg 999 'bunker 134.0 134.0))
                               #:posture 'macro-expand))
  (check-not-equal? (sim-verdict-recommended-action v-siege) 'commit)

  ;; 3. 10 Marines vs 12 timed Locusts within 18t: zero-permanent-value summon wave triggers kite retreat
  (define marines
    (for/list ([i (in-range 10)]) (mk-unit (+ 1010 i) 'marine (+ 92.0 (* 0.4 i)) 92.0 #:hp 55.0)))
  (define locusts
    (for/list ([i (in-range 12)]) (mk-unit (+ 1030 i) 'locust (+ 104.0 (* 0.4 i)) 104.0 #:hp 50.0)))
  (define v-locust (simulate-squad-engagement marines locusts))
  (check-equal? (sim-verdict-recommended-action v-locust) 'retreat))

(test-case "Mixed-owner on-screen support-tags partition cleanly by squad-registry owner without crash"
  ;; Reproduces Canary #4 / #16: co-located Adepts, Blink Stalkers, and dry High Templars owned across
  ;; 'main-army, 'harass-prong-a, and 'home-defense inside the active viewport must partition batches
  ;; by exact squad-registry owner so assert-disjoint-squad-commands! raises zero exceptions.
  (define eng (make-tactics-engine-state))
  (define reg (tactics-engine-state-registry eng))
  (define allies1
    (list (mk-unit 2001 'stalker 70.0 70.0 #:hp 20.0 #:shield 0.0)
          (mk-unit 2002 'immortal 70.5 70.0)
          (mk-unit 2003 'high-templar 71.0 70.0 #:energy 15.0)
          (mk-unit 2004 'high-templar 71.5 70.0 #:energy 10.0)
          (mk-unit 2005 'adept 70.0 71.0)
          (mk-unit 2006 'adept 70.5 71.0)
          (mk-unit 2007 'high-templar 71.0 71.0 #:energy 20.0)))
  (define enemies1
    (list (mk-unit 3001 'marine 75.0 70.5)
          (mk-unit 3002 'marine 75.5 70.5)
          (mk-unit 3003 'marauder 76.0 71.0)))
  (define intent1
    (make-default-macro-tactical-intent
     #:posture 'counter-timing
     #:harass-enabled? #t
     #:cycling-raid '(2005)
     #:leased-worker-tags '(2006)))
  (define fp1 (build-frame-perception 500 allies1 '() enemies1 '()
                                      #:supply-used 30.0 #:supply-cap 54.0 #:race 'Protoss))
  (define bud1 (make-default-fairplay-tactical-budget
                #:frame 500 #:cam-x 71.0 #:cam-y 70.5 #:camera-fixated? #t
                #:focused-squad-id 'harass-prong-a #:max-onscreen-batches 6 #:max-offscreen-batches 2))
  (define res1
    (step-tactics-engine! eng fp1 #f intent1 bud1 #f
                          #:ally-upgrades '(blink resonating-glaives)))
  (define batches1 (tactics-step-result-command-batches res1))
  ;; Verify multi-squad Adept shade (2005 in harass-prong-a, 2006 in home-defense) split cleanly by owner
  (for ([b (in-list batches1)])
    (for ([t (in-list (tactical-command-batch-unit-tags b))])
      (define owner (squad-registry-owner-of reg t))
      (when owner
        (check-equal? (tactical-command-batch-squad-id b) owner))))
  (check-true
   (ormap (lambda (b)
            (and (eq? (tactical-command-batch-ability-sym b) 'archon-warp)
                 (= (length (tactical-command-batch-unit-tags b)) 2)))
          batches1)))

(test-case "Persephone 152x176 dynamic sweep bounds (x<152, SW corner included) + Changeling exclusion + FP-8b >=4 batching"
  ;; 1. Verify PersephoneAIE_v4 (152x176, NW=(37,145), SW=(37,31)) never produces x >= 152.0 across 9 timeout cycles
  ;;    and excludes friendly Changelings from combat squads
  (define reg (make-squad-registry))
  (define allies-p
    (append (for/list ([i (in-range 10)])
              (mk-unit (+ 3101 i) 'stalker (+ 114.0 (* 0.4 i)) 119.0))
            (list (mk-unit 3199 'changeling-zergling 115.0 120.0))))
  (define bldgs-p (list (mk-bldg 3001 'nexus 37.0 145.0)))
  (define intent-p
    (make-default-macro-tactical-intent
     #:posture 'counter-timing
     #:timing-attack-ready? #t
     #:primary-objective-xy (cons 37.0 31.0)
     #:defend-bases-xy (list (cons 37.0 145.0))))
  (for ([step-i (in-range 10)])
    (define fr (+ 18000 (* step-i 700)))
    (define fp-s (build-frame-perception fr allies-p bldgs-p '() '()
                                         #:supply-used 60.0 #:supply-cap 100.0 #:race 'Protoss))
    (step-squad-registry! reg fp-s #f intent-p)
    (check-false (squad-registry-owner-of reg 3199))
    (define main-sq (hash-ref (squad-registry-squads reg) 'main-army))
    (define ox (squad-record-objective-x main-sq))
    (define oy (squad-record-objective-y main-sq))
    (check-true (< ox 152.0))
    (check-true (and (>= ox 28.0) (<= oy 176.0))))

  ;; 2. Verify 8-unit combat squad with 6 ready + 2 cooling does NOT split into a 2-unit sub-batch (FP-8b >=4 rule)
  (define eng-b (make-tactics-engine-state))
  (define squad-8
    (append (for/list ([i (in-range 6)])
              (mk-unit (+ 4101 i) 'marine 80.0 (+ 78.0 (* 0.5 i)) #:cd 0.0))
            (for/list ([i (in-range 2)])
              (mk-unit (+ 4111 i) 'marine 80.0 (+ 81.5 (* 0.5 i)) #:cd 10.0))))
  (define zeals-4
    (for/list ([i (in-range 4)])
      (mk-unit (+ 4201 i) 'zealot 84.2 (+ 79.0 (* 0.6 i)))))
  (define fp-b (build-frame-perception 600 squad-8 '() zeals-4 '()
                                       #:supply-used 24.0 #:supply-cap 46.0 #:race 'Terran))
  (define bud-b (make-default-fairplay-tactical-budget
                 #:frame 600 #:cam-x 81.0 #:cam-y 80.0 #:camera-fixated? #t
                 #:focused-squad-id 'main-army #:max-onscreen-batches 4 #:max-offscreen-batches 0))
  (define res-b (step-tactics-engine! eng-b fp-b #f #f bud-b #f))
  (for ([b (in-list (tactics-step-result-command-batches res-b))])
    (when (memq (tactical-command-batch-kind b) '(batch-move batch-attack-pos batch-attack-unit))
      (check-true (>= (length (tactical-command-batch-unit-tags b)) 4)))))

))

(define failures (run-tests tactics-wave21-suite))
(unless (zero? failures)
  (exit 1))
(printf "ALL WAVE 2.1 TACTICS & SQUAD ENGINE TESTS PASSED.\n")
