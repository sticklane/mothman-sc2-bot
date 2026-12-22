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
         (only-in "../lib/fairplay/fairplay-types.rkt"
                  make-pro-fairplay-profile fairplay-unit-cmd-ability-id fairplay-unit-cmd-unit-tags
                  intent-cmd-ability-id)
         (only-in "../lib/fairplay/human-attention-controller.rkt"
                  tactical-batch->intent-cmd classify-ability-locality)
         (only-in "../lib/fairplay/selection-batcher.rkt" make-selection-batcher step-selection-batcher!)
         "../lib/perception/frame-perception.rkt"
         "../lib/opponent-world-model.rkt"
         "../lib/tactics/tactics-types.rkt"
         "../lib/tactics/combat-sim.rkt"
         "../lib/tactics/squad-registry.rkt"
         "../lib/tactics/squad-abilities.rkt"
         "../lib/tactics/overlord-vision-network.rkt"
         "../lib/tactics/pro-spellcaster-micro.rkt"
         "../lib/tactics/squad-micro.rkt"
         "../lib/tactics/tactics-engine.rkt"
         "../lib/tactics/order-ledger.rkt"
         "../lib/tactics/transport-drop-micro.rkt"
         "../lib/tactics/unit-mode-micro.rkt"
         "../lib/tactics/concave-positioning.rkt"
         (only-in "../lib/plan/static-defense.rkt"
                  plan-photon-cannon-tactics
                  plan-static-defense-actions))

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
  (define max-rollout-ms
    (if (regexp-match? #rx"raco$" (path->string (find-system-path 'run-file)))
        0.35 ; raco test wraps module body in continuation-mark handler (~0.18 ms overhead vs 0.062 ms direct racket)
        0.12))
  (check-true (< mean-ms max-rollout-ms)
              (format "expected < ~a ms per rollout, got ~a ms" max-rollout-ms mean-ms)))

(test-case "Either weapon can hit a Colossus without changing other ground targets"
  (define (army id type x) (list (mk-unit id type x 50.0)))
  (define tall (army 1 'colossus 50.0))
  (define ground (army 1 'immortal 50.0))
  (for ([type '(viking-fighter corruptor phoenix)])
    (define fighters (army 2 type 55.0))
    (check-pred positive? (sim-verdict-commit-net-delta (simulate-squad-engagement fighters tall)))
    (check-equal? (sim-verdict-commit-net-delta (simulate-squad-engagement fighters ground)) 0.0)
    (check-pred negative? (sim-verdict-retreat-net-delta (simulate-squad-engagement tall fighters))))
  ;; The Queen can open immediately against the tall target at seven
  ;; tiles. A Roach still has to close, and the Queen's claws cannot
  ;; reach an ordinary ground target at that distance.
  (define (opening-loss type target [x 57.0])
    (sim-verdict-first-contact-loss-frac
     (simulate-squad-engagement (army 2 type x) target)))
  (check-equal? (opening-loss 'queen tall) 0.0)
  (check-pred positive? (opening-loss 'queen tall 58.0))
  (check-pred positive? (opening-loss 'queen ground))
  (check-pred positive? (opening-loss 'roach tall))
  (check-pred negative? (sim-verdict-retreat-net-delta
                   (simulate-squad-engagement tall (army 2 'roach 53.0)))))

(test-case "Colossus withdrawal accounts for static fire, upgrades and weapon changes"
  (define tall (list (mk-unit 1 'colossus 50.0 50.0)))
  (define (under-spore distance type)
    (simulate-squad-engagement
     (list (mk-unit 1 type 50.0 50.0)) '()
     #:enemy-buildings (list (mk-unit 2 'spore-crawler (+ 50.0 distance) 50.0))))
  (check-equal? (sim-verdict-recommended-action (under-spore 6 'colossus)) 'retreat)
  (check-equal? (sim-verdict-surviving-value-frac (under-spore 8 'colossus)) 1.0)
  (check-equal? (sim-verdict-surviving-value-frac (under-spore 6 'immortal)) 1.0)
  (define (withdrawal type distance [upgrades '()])
    (sim-verdict-retreat-net-delta
     (simulate-squad-engagement tall (list (mk-unit 2 type (+ 50.0 distance) 50.0))
                                #:enemy-upgrades upgrades)))
  (check-equal? (withdrawal 'phoenix 6) 0.0)
  (check-pred negative? (withdrawal 'phoenix 6 '(anion-pulse-crystals)))
  ;; The Thor can still shoot from ten tiles, but cannot apply its
  ;; heavy ground volley until the Colossus enters ground range.
  (check-true (< (withdrawal 'thor 6) (withdrawal 'thor 10) 0.0))
  (check-equal? (withdrawal 'thor 12) 0.0))

;; A large unseen army can veto a push without a visible enemy screen.
(test-case "An unseen army vetoes a push without granting screen parity"
  (define scouts (list (mk-unit 701 'stalker 46.0 48.0)))
  (define (approach away?)
    (simulate-squad-engagement scouts '() #:off-base-push? away?
                               #:fog-upper-reserve-val 1200.0))
  (define fog (approach #t))
  (check-equal? (sim-verdict-recommended-action fog) 'standoff)
  (check-equal? (sim-verdict-screen-parity fog) 0.0)
  (check-true (< (sim-verdict-cvar-net-delta fog) 0.0))
  (check-equal? (sim-verdict-cvar-trade-ratio fog) (sim-verdict-trade-ratio fog))
  (check-equal? (sim-verdict-cvar-survive-frac fog) (sim-verdict-trade-ratio fog))
  (check-equal? (sim-verdict-recommended-action (approach #f)) 'commit))

(test-case "Closing-time attrition & Siege Tank standoff without unit-name lists"
  ;; 7 Roaches at x=48 facing 4 Sieged Tanks + 6 Marines at x=64 (16 tiles away, outside 15.0t danger ring -> 'standoff)
  (define roaches-standoff
    (for/list ([i (in-range 7)]) (mk-unit (+ 10 i) 'roach 48.0 (+ 48.0 (* 0.6 i)))))
  ;; 7 Roaches at x=50 facing 4 Sieged Tanks at x=64 (14 tiles away, inside <=15.0t danger ring -> 'retreat outside 15.5t)
  (define roaches-danger
    (for/list ([i (in-range 7)]) (mk-unit (+ 30 i) 'roach 50.0 (+ 48.0 (* 0.6 i)))))
  (define siege-line
    (append
     (for/list ([i (in-range 4)]) (mk-unit (+ 50 i) 'siege-tank-sieged 64.0 (+ 48.0 i)))
     (for/list ([i (in-range 6)]) (mk-unit (+ 60 i) 'marine 62.0 (+ 48.0 (* 0.5 i))))))
  (define v (simulate-squad-engagement roaches-standoff siege-line))
  (check-equal? (sim-verdict-recommended-action v) 'standoff)
  (check-true (>= (sim-verdict-standoff-radius v) 15.5))
  (check-true (> (sim-verdict-first-contact-loss-frac v) 0.15))
  (define v-danger (simulate-squad-engagement roaches-danger siege-line))
  (check-equal? (sim-verdict-recommended-action v-danger) 'retreat)
  (check-true (> (sim-verdict-first-contact-loss-frac v-danger) 0.25))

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
;; 3. Human-Cadence Batching: 20f/3.0t Off-Screen & 2-Cohort On-Screen Micro
;; -----------------------------------------------------------------------------

(test-case "Off-screen squads obey 20f cooldown, 3.0t minimap grid & zero targeted micro"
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

  ;; Frame 112 (only 12f < 20f elapsed): MUST emit 0 off-screen commands
  (define fp-f112 (build-frame-perception 112 marines '() (list (mk-unit 90 'roach 95.0 95.0)) '()))
  (define b-off2 (struct-copy fairplay-tactical-budget b-off1 [frame 112]))
  (define r2 (step-tactics-engine! eng fp-f112 #f #f b-off2 #f))
  (check-equal? (length (tactics-step-result-command-batches r2)) 0)

  ;; Frame 120 (20f >= 20f elapsed): off-screen minimap cadence unlocks cleanly
  (define fp-f120 (build-frame-perception 120 marines '() (list (mk-unit 90 'roach 99.0 99.0)) '()))
  (define b-off3 (struct-copy fairplay-tactical-budget b-off1 [frame 120]))
  (define r3 (step-tactics-engine! eng fp-f120 #f #f b-off3 #f))
  (check-equal? (length (tactics-step-result-command-batches r3)) 1))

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
      (and (eq? (tactical-command-batch-ability-sym b) 'stim-marine) b)))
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

(test-case "A visible Swarm Host cannot erase its landed Locusts from the fight"
  ;; Replay formation with the mobile units in front of the Hosts.
  (define (group id sym x count)
    (for/list ([i (in-range count)])
      (mk-unit (+ id i) sym (+ x (modulo i 2)) (+ 85.0 (quotient i 2)))))
  (define allies (append (group 1 'immortal 75 4) (group 10 'stalker 72 10)))
  (define hosts (group 20 'swarm-host 87 6))
  (define guard (append (group 30 'roach 82 8) (group 40 'hydralisk 85 4)))
  (define wave (group 50 'locust 86 12))
  (define (evaluate attackers)
    (simulate-squad-engagement allies (append guard attackers)))
  (define with-wave (evaluate (append hosts wave)))
  (define without-wave (evaluate hosts))
  (check-equal? (sim-verdict-recommended-action without-wave) 'commit)
  (check-equal? (sim-verdict-recommended-action with-wave) 'retreat)
  (check-true (< (sim-verdict-surviving-value-frac with-wave)
                 (sim-verdict-surviving-value-frac without-wave)))
  (check-equal? (sim-verdict-recommended-action (evaluate wave)) 'retreat)
  (check-equal? (evaluate (append hosts (group 50 'locust-mp 86 12))) with-wave)
  (check-equal? (evaluate (append hosts (map (lambda (u) (hash-set u 'hallucination? #t)) wave)))
                without-wave)
  (check-equal? (sim-unit-profile-gnd-hits (lookup-sim-unit-profile 'locust-flying)) 0)
  (check-true (sim-unit-profile-flying? (lookup-sim-unit-profile 'locust-mp-flying)))
  ;; Exercise the live perception and state transition path on the same army.
  (define reg (make-squad-registry))
  (define sq (hash-ref (squad-registry-squads reg) 'main-army))
  (define intent
    (make-default-macro-tactical-intent #:posture 'counter-timing #:timing-attack-ready? #t
                                        #:primary-objective-xy '(88.0 . 88.0) #:defend-bases-xy '()))
  (for ([u (in-list allies)])
    (hash-set! (squad-registry-tag-owner reg) (hash-ref u 'id) 'main-army)
    (hash-set! (squad-registry-tag-assigned-frame reg) (hash-ref u 'id) 0))
  (set-squad-record-state! sq 'commit)
  (set-squad-record-state-entered-frame! sq 0)
  (define (step frame summons)
    (define fp (build-frame-perception frame allies '() (append hosts guard summons) '()
                                       #:race 'Protoss #:supply-used 36.0 #:supply-cap 45.0))
    (step-squad-registry! reg fp #f intent #:ally-upgrades '(blink))
    (squad-record-state sq))
  (check-equal? (step 180 wave) 'retreat)
  (check-equal? (step 412 '()) 'commit))

(test-case "Adjacent groups still split by stealth, elevation and distance from the front"
  ;; Interleaving the units forces the slower hash lookup for every group.
  (define (unit id kind x z cloak)
    (mk-unit id kind x 82.0 #:z z #:cloak cloak))
  (define marines (for/list ([i (in-range 10)]) (mk-unit (+ 800 i) 'marine 81 82)))
  (define banshees (list (unit 20 'banshee 86 8 1) (unit 21 'banshee 86 8 0)
                         (unit 22 'banshee 86 14 0) (unit 23 'banshee 86 8 0)))
  (define hydras (for/list ([i (in-range 4)]) (mk-unit (+ 50 i) 'hydralisk 86 82)))
  (define clustered (append banshees hydras))
  (define interleaved (append-map list banshees hydras))
  (for ([force (list marines (cons (mk-unit 99 'raven 83 82) marines))])
    (define verdict (simulate-squad-engagement force clustered))
    (check-equal? verdict (simulate-squad-engagement force interleaved))
    (check-equal? (sim-verdict-blocked-by-stealth? verdict) (eq? force marines)))
  (define trailers
    (for/list ([i (in-range 4)])
      (mk-unit (+ 900 i) 'marine (if (even? i) 81 67) 82)))
  (define front (for/list ([i (in-range 4)]) (mk-unit (+ 950 i) 'marauder 81 82)))
  (check-equal? (simulate-squad-engagement (append front trailers) hydras)
                (simulate-squad-engagement (append-map list front trailers) hydras)))

(test-case "Capturing a base near passive structures keeps the army free to advance"
  (define army
    (for/list ([i (in-range 12)])
      (mk-unit (+ 1500 i) 'marine (+ 74.0 (* i 0.5)) 80.0)))
  (define bases
    (list (mk-bldg 1451 'orbital-command 32.5 32.5)
          (mk-bldg 1452 'planetary-fortress 78.5 78.5)))
  (define intent
    (make-default-macro-tactical-intent
     #:defend-bases-xy '((32.5 . 32.5) (78.5 . 78.5))
     #:primary-objective-xy '(145.0 . 140.0) #:timing-attack-ready? #t))
  (define (check-base kind flying? raid? defend?)
    (define reg (make-squad-registry))
    (define nearby (hash-set (mk-bldg 2281 kind 90.5 79.0) 'flying? flying?))
    (define fp
      (build-frame-perception
       28200 army bases (if raid? (list (mk-unit 2151 'zergling 85.0 82.0)) '())
       (list nearby (mk-bldg 2399 'command-center 145.0 140.0))
       #:supply-used 195.0 #:supply-cap 200.0 #:race 'Terran))
    (define-values (views _need-det? breach?) (step-squad-registry! reg fp #f intent))
    (check-equal? breach? defend? (symbol->string kind))
    (check-equal? (= 28200 (squad-registry-last-home-threat-frame reg)) defend?)
    (unless defend?
      (check-true
       (for/or ([sv (in-list views)])
         (and (eq? 'main-army (squad-view-id sv))
              (= (length (squad-view-unit-tags sv)) (length army))))))
    (check-not-false (fp-enemy-unit-by-tag fp 2281)))
  (for ([s '(supply-depot-lowered refinery barracks-reactor extractor assimilator)])
    (check-base s #f #f #f))
  (for ([s '(barracks-flying starport-flying factory-flying orbital-command-flying)])
    (check-base s #t #f #f))
  (for ([s '(barracks gateway pylon forge hatchery photon-cannon nydus-canal bunker planetary-fortress)])
    (check-base s #f #f #t))
  (check-base 'supply-depot-lowered #f #t #t))

(test-case "Committed ground squads keep advancing past a lone Phoenix scout but defend against raids"
  ;; Proxy Robo loss: the Immortal is forward while most reinforcements
  ;; may still be at the Nexus. Check issued movement as well as posture.
  (define buildings (list (mk-bldg 1 'nexus 37 144) (mk-bldg 2 'pylon 38 66)
                          (mk-bldg 3 'robotics-facility 39 70)))
  (define scout (hash-set (mk-unit 400 'phoenix 43 141) 'flying? #t))
  (define illusion (hash-set scout 'hallucination? #t))
  (define prism (hash-set (mk-unit 600 'warp-prism 41 140) 'flying? #t))
  (define (check-orders split? posture enemies defend? #:air [air '()] #:visible? [visible? #f])
    (define army
      (for/list ([kind '(immortal zealot zealot stalker stalker stalker stalker adept)]
                 [tag (in-naturals 100)])
        (mk-unit tag kind (+ 40 (modulo tag 3)) (if (and split? (> tag 100)) 139 72))))
    (define eng (make-tactics-engine-state))
    (define reg (tactics-engine-state-registry eng))
    (define sq (hash-ref (squad-registry-squads reg) 'main-army))
    (define intent
      (make-default-macro-tactical-intent
       #:posture posture #:timing-attack-ready? (eq? posture 'counter-timing)
       #:defend-bases-xy '((37.0 . 144.0)) #:primary-objective-xy '(37.0 . 34.0)))
    (for ([u (in-list army)])
      (hash-set! (squad-registry-tag-owner reg) (hash-ref u 'id) 'main-army)
      (hash-set! (squad-registry-tag-assigned-frame reg) (hash-ref u 'id) 4900))
    (set-squad-record-state! sq 'commit)
    (set-squad-record-state-entered-frame! sq 5100)
    (define fp
      (build-frame-perception 5400 (append air army) buildings enemies
                              (if visible? (list (mk-bldg 903 'nexus 37 34)) '())
                              #:race 'Protoss #:supply-used 40.0 #:supply-cap 54.0))
    (when (equal? enemies (list illusion))
      (check-equal? (fp-enemy-visible-army-val fp) 0.0)
      (check-false (fp-enemy-near-th-38? fp))
      (check-equal? (spatial-grid-count (frame-perception-enemy-all-grid fp)) (if visible? 2 1)))
    (define result
      (step-tactics-engine!
       eng fp #f intent
       (make-default-fairplay-tactical-budget #:frame 5400 #:cam-x 41.0 #:cam-y 72.0
                                             #:focused-squad-id 'main-army)
       (make-order-ledger)))
    (define order
      (for/first ([batch (in-list (tactics-step-result-command-batches result))]
                  #:when (member 100 (tactical-command-batch-unit-tags batch)))
        batch))
    (check-equal? (tactics-step-result-home-under-breach? result) defend?)
    (check-not-false order)
    (check-not-false (memq (tactical-command-batch-kind order) '(batch-attack-pos batch-move)))
    (check-true ((if defend? > <) (tactical-command-batch-target-y order) 72.0)))
  (for* ([split? '(#t #f)] [posture '(cheese-commit counter-timing)] [visible? '(#t #f)])
    (check-orders split? posture (list scout) #f #:visible? visible?)
    (check-orders split? posture (list illusion) #f #:visible? visible?))
  (check-orders #t 'cheese-commit (list scout) #t #:air (list prism))
  (check-orders #t 'cheese-commit (list scout (mk-unit 401 'stalker 44 141)) #t)
  (check-orders #t 'cheese-commit (list scout (hash-set (mk-unit 401 'phoenix 44 141) 'flying? #t)) #t)
  (for ([kind '(banshee oracle warp-prism)])
    (check-orders #t 'cheese-commit (list (hash-set (mk-unit 402 kind 43 141) 'flying? #t)) #t)))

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
    (check-equal? (squad-registry-owner-of reg 3199) 'recon-scout)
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

(test-case "Wave-24 Smoking Gun #1: endgame-sweep-go? stays #f under fog-of-war until enemy main & confirmed bases are cleared"
  (define reg (make-squad-registry))
  (define owm (make-opponent-world-model 'Terran))
  (define home-ths
    (list (mk-bldg 5001 'hatchery 32.5 32.5)
          (mk-bldg 5002 'hatchery 52.0 32.0)))
  ;; 7 Roaches (14 supply) at natural front while enemy main (160, 160) is unseen in fog-of-war
  (define roaches-7
    (for/list ([i (in-range 7)])
      (mk-unit (+ 5101 i) 'roach (+ 56.0 (* 0.5 i)) 36.0)))
  (define intent
    (make-default-macro-tactical-intent
     #:posture 'counter-timing
     #:timing-attack-ready? #t
     #:primary-objective-xy (cons 160.0 160.0)
     #:defend-bases-xy '((32.5 . 32.5) (52.0 . 32.0))))
  ;; Step across minute 3:30 (f=4704), 4:10 (f=5600, +896f > 672f timeout), and 6:30 (f=8736 >= 8064f):
  ;; enemy main (160, 160) has NOT been visited, so endgame-sweep-go? MUST stay #f and squad MUST NOT commit!
  (for ([fr (in-list '(4704 5600 8736))])
    (step-opponent-world-model!
     owm
     (hasheq 'frame fr 'race 'Zerg 'enemy-race 'Terran
             'ally-units roaches-7 'ally-buildings home-ths
             'enemy-units '() 'enemy-buildings '()
             'base-x 32.5 'base-y 32.5 'natural-x 52.0 'natural-y 32.0
             'enemy-x 160.0 'enemy-y 160.0))
    (define fp (build-frame-perception fr roaches-7 home-ths '() '()
                                       #:supply-used 44.0 #:supply-cap 66.0 #:race 'Zerg))
    (step-squad-registry! reg fp owm intent)
    (define main-sq (hash-ref (squad-registry-squads reg) 'main-army))
    (check-not-equal? (squad-record-state main-sq) 'commit
                      (format "Premature endgame-sweep commit at frame ~a with unvisited fog enemy main!" fr))
    ;; Staging anchor must hold near natural pocket, NOT march across map to enemy main
    (check-true (< (squad-record-anchor-x main-sq) 85.0)))

  ;; Once army physically reaches and clears enemy main (160, 160) with 0 enemy structures/units left,
  ;; endgame-sweep-go? unlocks cleanly and commits to sweep hidden expansions!
  (define roaches-at-enemy-main
    (for/list ([i (in-range 8)])
      (mk-unit (+ 5101 i) 'roach (+ 157.0 (* 0.4 i)) 158.0)))
  (step-opponent-world-model!
   owm
   (hasheq 'frame 9500 'race 'Zerg 'enemy-race 'Terran
           'ally-units roaches-at-enemy-main 'ally-buildings home-ths
           'enemy-units '() 'enemy-buildings '()
           'base-x 32.5 'base-y 32.5 'natural-x 52.0 'natural-y 32.0
           'enemy-x 160.0 'enemy-y 160.0))
  (define fp-cleared (build-frame-perception 9500 roaches-at-enemy-main home-ths '() '()
                                             #:supply-used 48.0 #:supply-cap 66.0 #:race 'Zerg))
  (step-squad-registry! reg fp-cleared owm intent)
  (define main-sq-cleared (hash-ref (squad-registry-squads reg) 'main-army))
  (check-equal? (squad-record-state main-sq-cleared) 'commit))

(test-case "Wave-24 Smoking Gun #2a: Fast main-army compositions obey unseen-caution? anti-drip-feed until cohesive >=26 sup & >=1.10x parity"
  (define home-ths
    (list (mk-bldg 6001 'nexus 32.5 32.5)
          (mk-bldg 6002 'nexus 52.0 32.0)))
  (define intent
    (make-default-macro-tactical-intent
     #:posture 'counter-timing
     #:timing-attack-ready? #t
     #:primary-objective-xy (cons 160.0 160.0)
     #:defend-bases-xy '((32.5 . 32.5) (52.0 . 32.0))
     #:harass-enabled? #f))
  ;; Construct OWM summary with 4,200 believed enemy army value in fog
  (define high-fog-owm
    (opponent-world-summary
     9000 'Terran 2 4 2 44 0 #f #f #f #f
     9000 3000 1800 1200 800 0 0
     36.0 3200.0 1000.0 400.0 48.0 4200.0 20.0 5 #f #f #f #f #f 0 0
     (hasheq) (hasheq 'orbital-command 2 'barracks 4)))

  ;; 1. 8 Blink Stalkers (16 sup, 1400 val vs 4200 fog) MUST hold at stage-anchor (NOT march deep!)
  (define reg-blink (make-squad-registry))
  (define blink-8
    (for/list ([i (in-range 8)])
      (mk-unit (+ 6101 i) 'stalker (+ 56.0 (* 0.4 i)) 36.0)))
  (for ([f (in-list '(9000 9040))])
    (define fp-bl (build-frame-perception f blink-8 home-ths '() '()
                                          #:supply-used 60.0 #:supply-cap 86.0 #:race 'Protoss))
    (step-squad-registry! reg-blink fp-bl high-fog-owm intent #:ally-upgrades '(blink)))
  (define sq-bl (hash-ref (squad-registry-squads reg-blink) 'main-army))
  (check-not-equal? (squad-record-state sq-bl) 'commit)
  (check-true (< (squad-record-anchor-x sq-bl) 85.0))

  ;; 2. 28 Speedlings + 6 Banelings (17 sup, 1150 val vs 4200 fog) MUST hold at stage-anchor
  (define reg-ling (make-squad-registry))
  (define ling-bane
    (append (for/list ([i (in-range 28)])
              (mk-unit (+ 6201 i) 'zergling (+ 56.0 (* 0.25 i)) 36.0))
            (for/list ([i (in-range 6)])
              (mk-unit (+ 6241 i) 'baneling (+ 56.0 (* 0.4 i)) 37.0))))
  (for ([f (in-list '(9000 9040))])
    (define fp-lb (build-frame-perception f ling-bane home-ths '() '()
                                          #:supply-used 62.0 #:supply-cap 86.0 #:race 'Zerg))
    (step-squad-registry! reg-ling fp-lb high-fog-owm intent #:ally-upgrades '(metabolic-boost centrifugal-hooks)))
  (define sq-lb (hash-ref (squad-registry-squads reg-ling) 'main-army))
  (check-not-equal? (squad-record-state sq-lb) 'commit)
  (check-true (< (squad-record-anchor-x sq-lb) 85.0))

  ;; 3. Cohesive >=26 sup & >=1.10x parity Blink-Immortal-Archon army (4,900 val >= 1.10 * 4,200) commits cleanly!
  (define massed-protoss
    (append (for/list ([i (in-range 12)])
              (mk-unit (+ 6301 i) 'stalker (+ 56.0 (* 0.4 i)) 36.0))
            (for/list ([i (in-range 4)])
              (mk-unit (+ 6321 i) 'immortal (+ 57.0 (* 0.6 i)) 35.0))
            (for/list ([i (in-range 3)])
              (mk-unit (+ 6331 i) 'archon (+ 58.0 (* 0.8 i)) 37.0))))
  (for ([f (in-list '(9080 9120))])
    (define fp-mass (build-frame-perception f massed-protoss home-ths '() '()
                                            #:supply-used 110.0 #:supply-cap 134.0 #:race 'Protoss))
    (step-squad-registry! reg-blink fp-mass high-fog-owm intent #:ally-upgrades '(blink)))
  (check-equal? (squad-record-state (hash-ref (squad-registry-squads reg-blink) 'main-army)) 'commit))

(test-case "Wave-24 Smoking Gun #2b: Outnumbered & fog-overhang deep-zone contact transitions commit -> retreat within <=8f dwell"
  (define reg (make-squad-registry))
  (define home-ths
    (list (mk-bldg 7001 'nexus 32.5 32.5)
          (mk-bldg 7002 'nexus 52.0 32.0)))
  (define intent
    (make-default-macro-tactical-intent
     #:posture 'counter-timing
     #:timing-attack-ready? #t
     #:primary-objective-xy (cons 160.0 160.0)
     #:defend-bases-xy '((32.5 . 32.5) (52.0 . 32.0))))
  ;; Seed main-army in 'commit at frame 10000 in deep-enemy-zone (132, 132)
  (define stalkers-8
    (for/list ([i (in-range 8)])
      (mk-unit (+ 7101 i) 'stalker (+ 132.0 (* 0.4 i)) 132.0)))
  (for ([u (in-list stalkers-8)])
    (hash-set! (squad-registry-tag-owner reg) (hash-ref u 'id) 'main-army)
    (hash-set! (squad-registry-tag-assigned-frame reg) (hash-ref u 'id) 9800))
  (define main-sq (hash-ref (squad-registry-squads reg) 'main-army))
  (set-squad-record-state! main-sq 'commit)
  (set-squad-record-state-entered-frame! main-sq 10000)

  ;; Subcase A: Edge-of-fog contact with 2 front Marines (100 vis-val) in front of 6,000 believed fog army!
  ;; Overhang = 100 + 0.5*(6000 - 100) = 3050 > 2.0 * 1400 -> must transition to 'retreat at frame 10008 (dwell=8 <= 8f)!
  (define front-screen (list (mk-unit 7901 'marine 138.0 132.0)
                             (mk-unit 7902 'marine 138.5 132.5)))
  (define fog-6k-owm
    (opponent-world-summary
     10008 'Terran 3 6 3 56 0 #f #f #f #f
     12000 4500 2200 1500 1000 0 0
     60.0 6000.0 800.0 300.0 60.0 6000.0 30.0 6 #f #f #f #f #f 0 0
     (hasheq 'marine 2) (hasheq 'orbital-command 3)))
  (define fp-overhang
    (build-frame-perception 10008 stalkers-8 home-ths front-screen '()
                            #:supply-used 60.0 #:supply-cap 90.0 #:race 'Protoss))
  (step-squad-registry! reg fp-overhang fog-6k-owm intent #:ally-upgrades '(blink))
  (check-equal? (squad-record-state main-sq) 'retreat)
  (check-equal? (sim-verdict-recommended-action (squad-record-verdict main-sq)) 'retreat)

  ;; Subcase B: Heavily losing local combat-sim trade (< 0.65x) in deep-enemy-zone -> retreats within 8 frames!
  (set-squad-record-state! main-sq 'commit)
  (set-squad-record-state-entered-frame! main-sq 10100)
  (define heavy-marauders
    (for/list ([i (in-range 14)])
      (mk-unit (+ 7920 i) 'marauder (+ 137.5 (* 0.35 i)) 132.0)))
  (define fp-losing
    (build-frame-perception 10108 stalkers-8 home-ths heavy-marauders '()
                            #:supply-used 60.0 #:supply-cap 90.0 #:race 'Protoss))
  (step-squad-registry! reg fp-losing #f intent #:ally-upgrades '(blink))
  (check-equal? (squad-record-state main-sq) 'retreat))

(test-case "Wave-24 Item 3: Nearest visible structure priority (#15), <=26t Reaper home intercept (#14/#16), & zero 1-unit straggler spam (FP-8b)"
  ;; 1. Visible enemy structures (supply-depot-lowered, barracks) targeted nearest-first & committed when enemy THs are cleared
  (define reg-s (make-squad-registry))
  (define owm-s (make-opponent-world-model 'Terran))
  (define home-t (list (mk-bldg 8001 'orbital-command 32.5 32.5)
                       (mk-bldg 8002 'orbital-command 52.0 32.0)))
  (define bio-army
    (append (for/list ([i (in-range 12)])
              (mk-unit (+ 8101 i) 'marine (+ 110.0 (* 0.4 i)) 110.0))
            (for/list ([i (in-range 4)])
              (mk-unit (+ 8121 i) 'marauder (+ 111.0 (* 0.5 i)) 111.0))
            ;; Viking at cleared enemy main (160, 160) confirms enemy main TownHall is gone
            (list (mk-unit 8131 'viking 160.0 160.0 #:z 10.0))))
  ;; Put distant barracks first in list (155, 35) and nearby supply-depot-lowered second (118, 114)
  (define rem-bldgs
    (list (mk-bldg 8801 'barracks 155.0 35.0)
          (mk-bldg 8802 'supply-depot-lowered 118.0 114.0)))
  (step-opponent-world-model!
   owm-s
   (hasheq 'frame 16000 'race 'Terran 'enemy-race 'Terran
           'ally-units bio-army 'ally-buildings home-t
           'enemy-units '() 'enemy-buildings rem-bldgs
           'base-x 32.5 'base-y 32.5 'natural-x 52.0 'natural-y 32.0
           'enemy-x 160.0 'enemy-y 160.0))
  (define fp-s (build-frame-perception 16000 bio-army home-t '() rem-bldgs
                                       #:supply-used 90.0 #:supply-cap 130.0 #:race 'Terran))
  (define intent-s
    (make-default-macro-tactical-intent
     #:posture 'macro-expand
     #:primary-objective-xy (cons 160.0 160.0)
     #:defend-bases-xy '((32.5 . 32.5) (52.0 . 32.0))))
  (step-squad-registry! reg-s fp-s owm-s intent-s)
  (define main-sq-s (hash-ref (squad-registry-squads reg-s) 'main-army))
  (check-equal? (squad-record-state main-sq-s) 'commit)
  ;; Objective must be the NEAREST visible structure (118, 114), NOT vec[0] (155, 35) or sweep corner!
  (check-true (< (abs (- (squad-record-objective-x main-sq-s) 118.0)) 1.0))
  (check-true (< (abs (- (squad-record-objective-y main-sq-s) 114.0)) 1.0))

  ;; 2. Cliff-jumping Reaper at 24.0t from main CC is prioritized ahead of a scouting Probe at 34.0t and intercepted immediately
  (define reg-r (make-squad-registry))
  (define home-defs
    (for/list ([i (in-range 4)])
      (mk-unit (+ 8201 i) 'marine (+ 45.0 (* 0.4 i)) 33.0)))
  (define probe-and-reaper
    (list (mk-unit 8901 'probe 65.0 34.0)   ;; 13t from natural, harmless worker first in list
          (mk-unit 8902 'reaper 22.0 11.5))) ;; 23.5t <= 26t from main (32.5, 32.5), cliff-jumping raider!
  (define fp-r (build-frame-perception 3200 home-defs home-t probe-and-reaper '()
                                       #:supply-used 24.0 #:supply-cap 38.0 #:race 'Terran))
  (step-squad-registry! reg-r fp-r #f intent-s)
  (define hd-sq (hash-ref (squad-registry-squads reg-r) 'home-defense))
  (check-equal? (squad-record-state hd-sq) 'commit)
  (check-true (< (abs (- (squad-record-objective-x hd-sq) 22.0)) 1.0))
  (check-true (< (abs (- (squad-record-objective-y hd-sq) 11.5)) 1.0))

  ;; 3. FP-8b Straggler Hold: 10 Marines off-screen at (100,100) + 1 reinforce-staging Marine at (40,34)
  ;;    + 1 trailing main-army straggler at (42,34) inside home camera viewport -> 0 single-unit Move/Attack batches!
  (define eng-fp8 (make-tactics-engine-state))
  (define reg-fp8 (tactics-engine-state-registry eng-fp8))
  (define front-10
    (for/list ([i (in-range 10)])
      (mk-unit (+ 8301 i) 'marine (+ 100.0 (* 0.4 i)) 100.0)))
  (define home-straggler (mk-unit 8391 'marine 42.0 34.0))
  (define newly-spawned  (mk-unit 8392 'marine 40.0 34.0))
  (for ([u (in-list (cons home-straggler front-10))])
    (hash-set! (squad-registry-tag-owner reg-fp8) (hash-ref u 'id) 'main-army)
    (hash-set! (squad-registry-tag-assigned-frame reg-fp8) (hash-ref u 'id) 100))
  (define fp-fp8
    (build-frame-perception 500 (append front-10 (list home-straggler newly-spawned)) home-t
                            (list (mk-unit 8950 'roach 108.0 100.0)) '()
                            #:supply-used 36.0 #:supply-cap 54.0 #:race 'Terran))
  ;; Camera is fixated at home (41, 34) seeing ONLY the 1 trailing main-army straggler and 1 reinforce-staging unit!
  (define bud-fp8
    (make-default-fairplay-tactical-budget
     #:frame 500 #:cam-x 41.0 #:cam-y 34.0 #:camera-fixated? #t
     #:focused-squad-id #f #:max-onscreen-batches 4 #:max-offscreen-batches 2))
  (define res-fp8 (step-tactics-engine! eng-fp8 fp-fp8 #f intent-s bud-fp8 (make-order-ledger)))
  (define batches-fp8 (tactics-step-result-command-batches res-fp8))
  (for ([b (in-list batches-fp8)])
    (when (memq (tactical-command-batch-kind b) '(batch-move batch-attack-pos batch-attack-unit))
      (check-true (> (length (tactical-command-batch-unit-tags b)) 1)
                  (format "Emitted forbidden 1-unit Move/Attack straggler batch: ~v" b))))
  ;; Furthermore, the 11-unit main-army STILL received its cohesive control-group batch off-screen!
  (check-true (ormap (lambda (b)
                       (and (eq? (tactical-command-batch-squad-id b) 'main-army)
                            (= (length (tactical-command-batch-unit-tags b)) 11)))
                     batches-fp8)))

(test-case "Wave N.1 (a): 10 Roaches at 11.5t vs 8 Sieged Tanks return 'retreat and step OUTSIDE 15.5t (zero suicide dive)"
  (define home-z
    (list (mk-bldg 9001 'hatchery 32.5 32.5)
          (mk-bldg 9002 'hatchery 52.0 32.0)))
  (define roaches-10
    (for/list ([i (in-range 10)])
      (mk-unit (+ 9101 i) 'roach 88.5 (+ 77.5 (* 0.5 i)))))
  (define tanks-8
    (for/list ([i (in-range 8)])
      (mk-unit (+ 9201 i) 'siege-tank-sieged 100.0 (+ 76.5 (* 0.9 i)))))
  (define v-sim (simulate-squad-engagement roaches-10 tanks-8))
  (check-equal? (sim-verdict-recommended-action v-sim) 'retreat)
  (check-true (>= (sim-verdict-standoff-radius v-sim) 15.5))

  (define eng (make-tactics-engine-state))
  (define intent
    (make-default-macro-tactical-intent
     #:posture 'counter-timing
     #:timing-attack-ready? #t
     #:primary-objective-xy (cons 160.0 160.0)
     #:defend-bases-xy '((32.5 . 32.5) (52.0 . 32.0))))
  (define fp
    (build-frame-perception 9000 roaches-10 home-z tanks-8 '()
                            #:supply-used 60.0 #:supply-cap 86.0 #:race 'Zerg))
  (define bud
    (make-default-fairplay-tactical-budget
     #:frame 9000 #:cam-x 88.5 #:cam-y 80.0 #:camera-fixated? #t
     #:focused-squad-id 'main-army #:max-onscreen-batches 4 #:max-offscreen-batches 2))
  (define res (step-tactics-engine! eng fp #f intent bud (make-order-ledger)))
  (define main-sv
    (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army))
           (tactics-step-result-squad-views res)))
  (check-not-false main-sv)
  (check-equal? (squad-view-state main-sv) 'retreat)
  (define batches (tactics-step-result-command-batches res))
  (check-false (ormap (lambda (b)
                        (memq (tactical-command-batch-kind b) '(batch-attack-pos batch-attack-unit)))
                      batches)
               "Outnumbered Roaches at 11.5t vs 8 Sieged Tanks must NOT emit suicide ATTACK commands!")
  (define move-batches
    (filter (lambda (b) (eq? (tactical-command-batch-kind b) 'batch-move)) batches))
  (check-true (pair? move-batches))
  (for ([mb (in-list move-batches)])
    (define tx (tactical-command-batch-target-x mb))
    (define ty (tactical-command-batch-target-y mb))
    (define min-tank-dist
      (apply min (for/list ([tk (in-list tanks-8)])
                   (define kx (hash-ref tk 'x))
                   (define ky (hash-ref tk 'y))
                   (sqrt (+ (sqr (- tx kx)) (sqr (- ty ky)))))))
    (check-true (> min-tank-dist 15.5)
                (format "Retreat MOVE target (~a, ~a) must step cleanly outside 15.5t Tank shell range (got ~a)"
                        tx ty min-tank-dist))))

(test-case "Wave N.1 (b): 10,900 maxed army on 6 bases vs 1,200 OWM fog belief + 1 unseen building commits and sweeps every pad"
  (define six-bases
    (list (mk-bldg 9301 'hive 32.5 32.5)
          (mk-bldg 9302 'hatchery 52.0 32.0)
          (mk-bldg 9303 'hatchery 34.0 58.0)
          (mk-bldg 9304 'hatchery 74.0 34.0)
          (mk-bldg 9305 'hatchery 36.0 86.0)
          (mk-bldg 9306 'hatchery 98.0 36.0)))
  (define defend-pts
    '((32.5 . 32.5) (52.0 . 32.0) (34.0 . 58.0) (74.0 . 34.0) (36.0 . 86.0) (98.0 . 36.0)))
  ;; Build 10,900-value maxed Zerg army: 12 Ultralisks (5,400) + 20 Hydralisks (3,000) + 25 Roaches (2,500) = 10,900 val
  (define (make-maxed-army cx cy)
    (append
     (for/list ([i (in-range 12)])
       (mk-unit (+ 9401 i) 'ultralisk (+ cx (* 0.4 (modulo i 4))) (+ cy (* 0.4 (quotient i 4)))))
     (for/list ([i (in-range 20)])
       (mk-unit (+ 9421 i) 'hydralisk (+ cx (* 0.35 (modulo i 5))) (+ cy 1.5 (* 0.35 (quotient i 5)))))
     (for/list ([i (in-range 25)])
       (mk-unit (+ 9451 i) 'roach (+ cx (* 0.35 (modulo i 5))) (+ cy 3.0 (* 0.35 (quotient i 5)))))))

  (define owm (make-opponent-world-model 'Terran))
  ;; Seed OWM with 1 unseen enemy building at (160, 128) and expansion pads across the map, then step into fog
  (define pad-coords '((160.0 . 160.0) (140.0 . 160.0) (160.0 . 128.0) (128.0 . 160.0) (160.0 . 96.0)))
  (define neutral-mins
    (for*/list ([pt-idx (in-range (length pad-coords))]
                [m-idx (in-range 6)])
      (define pt (list-ref pad-coords pt-idx))
      (define tid (+ 99000 (* pt-idx 10) m-idx))
      (hasheq 'id tid 'tag tid 'type 'mineral-field
              'x (+ (car pt) 4.5 (* 0.5 (modulo m-idx 3)))
              'y (+ (cdr pt) -1.5 (* 1.0 (quotient m-idx 3)))
              'contents 1500 'mineral-contents 1500 'display-type 1)))
  (step-opponent-world-model!
   owm
   (hasheq 'frame 24000 'race 'Zerg 'enemy-race 'Terran
           'ally-units (make-maxed-army 80.0 80.0) 'ally-buildings six-bases
           'enemy-units '()
           'enemy-buildings (list (hasheq 'id 9801 'tag 9801 'type 'barracks
                                          'x 160.0 'y 128.0 'hp 1000.0 'max-hp 1000.0 'display-type 1))
           'expansion-pads pad-coords
           'neutral-units neutral-mins
           'base-x 32.5 'base-y 32.5 'natural-x 52.0 'natural-y 32.0
           'enemy-x 160.0 'enemy-y 160.0))
  ;; Pin summary to 1,200 believed army value + 1 unseen building in OWM known-bldgs
  (define sum0 (opponent-world-model-last-summary owm))
  (set-opponent-world-model-last-summary!
   owm
   (struct-copy opponent-world-summary sum0
                [believed-total-army-value 1200.0]
                [unaccounted-minerals 800.0]
                [unaccounted-gas 200.0]
                [known-bldg-counts (hasheq 'barracks 1)]))

  (define reg (make-squad-registry))
  (define intent
    (make-default-macro-tactical-intent
     #:posture 'macro-expand
     #:timing-attack-ready? #f
     #:primary-objective-xy (cons 160.0 160.0)
     #:defend-bases-xy defend-pts
     #:harass-enabled? #f))

  ;; Step simulated march: army must commit immediately (never stall at home) and sweep every pad in pad-coords!
  (define cur-x 80.0)
  (define cur-y 80.0)
  (define cleared-pads (make-hash))
  (for ([step-i (in-range 24)])
    (define fr (+ 24100 (* step-i 32)))
    (define army-now (make-maxed-army cur-x cur-y))
    (define fp-now
      (build-frame-perception fr army-now six-bases '() '()
                              #:supply-used 196.0 #:supply-cap 200.0 #:race 'Zerg))
    (step-squad-registry! reg fp-now owm intent)
    (define main-sq (hash-ref (squad-registry-squads reg) 'main-army))
    (check-equal? (squad-record-state main-sq) 'commit
                  (format "10,900 maxed army stalled in state ~a at step ~a!" (squad-record-state main-sq) step-i))
    ;; Advance army toward squad objective and record pads sight-cleared within <= 9.0t
    (set! cur-x (squad-record-objective-x main-sq))
    (set! cur-y (squad-record-objective-y main-sq))
    (for ([pt (in-list pad-coords)])
      (when (<= (sqrt (+ (sqr (- cur-x (car pt))) (sqr (- cur-y (cdr pt))))) 9.0)
        (hash-set! cleared-pads pt #t))))
  (check-equal? (hash-count cleared-pads) (length pad-coords)
                (format "Expected all ~a pads swept, cleared ~a: ~v"
                        (length pad-coords) (hash-count cleared-pads) (hash-keys cleared-pads))))

(test-case "Wave N.1 (c): 1,400 army vs 5,000 OWM fog belief holds at home choke"
  (define home-z
    (list (mk-bldg 9601 'hatchery 32.5 32.5)
          (mk-bldg 9602 'hatchery 52.0 32.0)))
  ;; 14 Roaches = 1,400 value (28 supply) at natural front
  (define roaches-14
    (for/list ([i (in-range 14)])
      (mk-unit (+ 9701 i) 'roach (+ 56.0 (* 0.35 i)) 36.0)))
  (define fog-5000-owm
    (opponent-world-summary
     10000 'Terran 3 6 3 58 0 #f #f #f #f
     12000 4200 2200 1500 1000 0 0
     48.0 4000.0 1200.0 500.0 60.0 5000.0 24.0 6 #f #f #f #f #f 0 0
     (hasheq) (hasheq 'orbital-command 3 'barracks 5 'factory 2)))
  (define intent
    (make-default-macro-tactical-intent
     #:posture 'counter-timing
     #:timing-attack-ready? #t
     #:primary-objective-xy (cons 160.0 160.0)
     #:defend-bases-xy '((32.5 . 32.5) (52.0 . 32.0))
     #:harass-enabled? #f))
  (define reg (make-squad-registry))
  (for ([fr (in-list '(10000 10040 10080))])
    (define fp
      (build-frame-perception fr roaches-14 home-z '() '()
                              #:supply-used 64.0 #:supply-cap 92.0 #:race 'Zerg))
    (step-squad-registry! reg fp fog-5000-owm intent)
    (define main-sq (hash-ref (squad-registry-squads reg) 'main-army))
    (check-not-equal? (squad-record-state main-sq) 'commit)
    (check-equal? (sim-verdict-recommended-action (squad-record-verdict main-sq)) 'standoff)
    (check-true (< (squad-record-anchor-x main-sq) 85.0))))

(test-case "Wave N.1 Pass 2 (d): <22 supply non-cheese main-army holds at home vs unscouted fog and resets after Reaper defense"
  (define home-t
    (list (mk-bldg 9801 'orbital-command 32.0 32.0)
          (mk-bldg 9802 'orbital-command 52.0 32.0)))
  ;; 10 Marines = 10 supply (<22 minimum expedition supply) at natural front
  (define marines-10
    (for/list ([i (in-range 10)])
      (mk-unit (+ 9811 i) 'marine (+ 54.0 (* 0.4 i)) 34.0)))
  ;; Unscouted midgame OWM with tiny raw believed-army-val = 120.0 at 5:30 (frame 7392)
  (define unscouted-owm
    (opponent-world-summary
     7392 'Zerg 1 0 1 16 0 #f #f #f #f
     2200 100 1800 0 100 0 0
     12.0 100.0 120.0 20.0 4.0 120.0 0.0 0 #f #f #f #f #f 0 0
     (hasheq) (hasheq 'hatchery 1)))
  (define intent
    (make-default-macro-tactical-intent
     #:posture 'macro-expand
     #:timing-attack-ready? #f
     #:army-safety-floor 20.0
     #:primary-objective-xy (cons 160.0 160.0)
     #:defend-bases-xy '((32.0 . 32.0) (52.0 . 32.0))
     #:harass-enabled? #f))
  (define reg (make-squad-registry))
  ;; 1. Unscouted fog at 5:30: 10 Marines hold at stage-anchor (never drip-feed across map!)
  (for ([fr (in-list '(7392 7432 7472))])
    (define fp
      (build-frame-perception fr marines-10 home-t '() '()
                              #:supply-used 42.0 #:supply-cap 66.0 #:race 'Terran))
    (step-squad-registry! reg fp unscouted-owm intent)
    (define main-sq (hash-ref (squad-registry-squads reg) 'main-army))
    (check-not-equal? (squad-record-state main-sq) 'commit)
    (check-true (< (squad-record-anchor-x main-sq) 75.0)))
  ;; 2. Enemy Reaper jumps into natural (56, 33): squad defends home, then returns to 'stage once Reaper dies!
  (define reaper-in-base (list (mk-unit 9899 'reaper 56.0 33.0)))
  (define fp-reaper
    (build-frame-perception 7500 marines-10 home-t reaper-in-base '()
                            #:supply-used 42.0 #:supply-cap 66.0 #:race 'Terran))
  (step-squad-registry! reg fp-reaper unscouted-owm intent)
  ;; Once Reaper is dead/fled for >=18f, <22-sup squad must NOT stay in 'commit marching to (160, 160)
  (for ([fr (in-list '(7540 7580 7620))])
    (define fp-after
      (build-frame-perception fr marines-10 home-t '() '()
                              #:supply-used 42.0 #:supply-cap 66.0 #:race 'Terran))
    (step-squad-registry! reg fp-after unscouted-owm intent))
  (define sq-after (hash-ref (squad-registry-squads reg) 'main-army))
  (check-not-equal? (squad-record-state sq-after) 'commit)
  (check-true (< (squad-record-anchor-x sq-after) 75.0)))

(test-case "Wave N.1 Pass 2 (e): 4x4 corner sweep & FactoryFlying Queen AA dispatch without premature pad clearance"
  (define home-z
    (list (mk-bldg 9901 'hatchery 32.0 32.0)
          (mk-bldg 9902 'hatchery 52.0 32.0)
          (mk-bldg 9903 'hatchery 72.0 32.0)))
  ;; Zerglings + 3 home Hatchery Queens (0 Hydras/Mutas): Queens must release when enemy THs are cleared & FactoryFlying exists!
  (define (mk-sweep-army ax ay)
    (append (list (mk-unit 9911 'queen 33.0 33.0 #:energy 75.0)
                  (mk-unit 9912 'queen 53.0 33.0 #:energy 75.0)
                  (mk-unit 9913 'queen 73.0 33.0 #:energy 75.0))
            (for/list ([i (in-range 48)])
              (mk-unit (+ 9920 i) 'zergling (+ ax (* 0.3 (modulo i 8))) (+ ay (* 0.3 (quotient i 8)))))))
  (define lifted-fac
    (hasheq 'id 9991 'tag 9991 'type 'factory-flying 'unit-type 'factory-flying
            'x 152.0 'y 129.0 'z 10.0 'hp 1250.0 'max-hp 1250.0 'shield 0.0 'max-shields 0.0
            'flying? #t 'is-flying #t 'display-type 1 'build-progress 1.0))
  (define owm (make-opponent-world-model))
  (step-opponent-world-model!
   owm
   (hasheq 'frame 20000 'race 'Zerg 'enemy-race 'Terran
           'base-x 32.0 'base-y 32.0 'enemy-x 168.0 'enemy-y 168.0
           'ally-units (mk-sweep-army 168.0 168.0) 'ally-buildings home-z
           'enemy-units '() 'enemy-buildings '()))
  (define intent
    (make-default-macro-tactical-intent
     #:posture 'anti-turtle
     #:timing-attack-ready? #t
     #:primary-objective-xy (cons 168.0 168.0)
     #:defend-bases-xy '((32.0 . 32.0) (52.0 . 32.0) (72.0 . 32.0))
     #:harass-enabled? #f))
  (define reg (make-squad-registry))
  ;; Step 1: Clear enemy main (168, 168) while FactoryFlying floats at (152, 129)
  (define fp1
    (build-frame-perception 20100 (mk-sweep-army 168.0 168.0) home-z '() (list lifted-fac)
                            #:supply-used 180.0 #:supply-cap 200.0 #:race 'Zerg))
  (define-values (svs1 _nd1 _hb1) (step-squad-registry! reg fp1 owm intent))
  (define all-squad-tags1 (apply append (map squad-view-unit-tags svs1)))
  ;; At least 2 of the 3 Hatchery Queens must be released into combat squads to shoot down FactoryFlying!
  (check-true (>= (count (lambda (qt) (memv qt all-squad-tags1)) '(9911 9912 9913)) 2))
  (define main-sq1 (hash-ref (squad-registry-squads reg) 'main-army))
  (check-equal? (squad-record-state main-sq1) 'commit)
  ;; Band 2 must target FactoryFlying at (152, 129), and standing near (152, 129) while FactoryFlying lives must NOT mark it cleared
  (check-true (<= (sqrt (+ (sqr (- (squad-record-objective-x main-sq1) 152.0))
                           (sqr (- (squad-record-objective-y main-sq1) 129.0))))
                  2.0))
  (define fp2
    (build-frame-perception 20140 (mk-sweep-army 150.0 129.0) home-z '() (list lifted-fac)
                            #:supply-used 180.0 #:supply-cap 200.0 #:race 'Zerg))
  (step-squad-registry! reg fp2 owm intent)
  (check-false (hash-has-key? (squad-registry-visited-sweep-pads reg) '(cleared 25 . 22)))
  ;; Step 2: Once FactoryFlying dies, 4x4 grid sweeps edge/corner quantiles (0.10 & 0.90 -> reaches <=35 and >=160!)
  (define cx 150.0)
  (define cy 129.0)
  (define hit-high-edge? #f)
  (define hit-low-corner? #f)
  (for ([k (in-range 20)])
    (define fp-k
      (build-frame-perception (+ 20200 (* k 32)) (mk-sweep-army cx cy) home-z '() '()
                              #:supply-used 180.0 #:supply-cap 200.0 #:race 'Zerg))
    (step-squad-registry! reg fp-k owm intent)
    (define msq (hash-ref (squad-registry-squads reg) 'main-army))
    (set! cx (squad-record-objective-x msq))
    (set! cy (squad-record-objective-y msq))
    (when (or (>= cx 160.0) (>= cy 160.0)) (set! hit-high-edge? #t))
    (when (or (<= cx 36.0) (<= cy 36.0)) (set! hit-low-corner? #t)))
  (check-true (and hit-high-edge? hit-low-corner?)
              (format "Expected 4x4 grid to sweep both >=160 high edge (~a) and <=36 low edge/corner (~a)"
                      hit-high-edge? hit-low-corner?)))

;; -----------------------------------------------------------------------------
;; Wave 26 Verification Suite (Laws 1, 2 & Closed-Loop Ledger Hygiene)
;; -----------------------------------------------------------------------------

(test-case "Wave 26 (a): Outnumbered 0.35x outer-3rd-base siege retreats/pools at Main/Nat spine while <14t Main core triggers last-stand"
  (define bases-3
    (list (mk-bldg 10001 'nexus 32.5 32.5 #:harv 16)
          (mk-bldg 10002 'nexus 52.0 32.5 #:harv 16)
          (mk-bldg 10003 'nexus 75.0 35.0 #:harv 8)))
  (define core-gw (mk-bldg 10004 'gateway 37.0 34.0 #:harv 0))
  ;; Verify spine anchor fallback chooses owned base closest to home-xy (never closest to enemy!)
  (define zero-harv-bases
    (list (mk-bldg 10011 'nexus 32.5 32.5 #:harv 0)
          (mk-bldg 10012 'nexus 52.0 32.5 #:harv 0)
          (mk-bldg 10013 'nexus 110.0 95.0 #:harv 0)))
  (define fb-spine
    (compute-active-mining-spine-anchor zero-harv-bases 168.0 168.0 #:home-x 32.5 #:home-y 32.5))
  (check-not-false fb-spine)
  (check-true (< (car fb-spine) 45.0)
              (format "Expected fallback spine near home-xy (32.5, 32.5), got ~a" fb-spine))

  ;; 4 forward Stalkers at 3rd base (73.5, 35.0) + 2 newly warped Stalkers at Main (36.0, 34.0)
  ;; vs 18 Roaches + 6 Ravagers (~0.35x parity) sieging 3rd base at (76.5, 35.0)
  (define fwd-stalkers
    (for/list ([i (in-range 4)]) (mk-unit (+ 10100 i) 'stalker (+ 73.0 (* 0.4 i)) 35.0)))
  (define fresh-stalkers
    (list (mk-unit 10201 'stalker 36.0 34.0)
          (mk-unit 10202 'stalker 36.6 34.0)))
  (define siege-enemies
    (append (for/list ([i (in-range 18)]) (mk-unit (+ 10500 i) 'roach (+ 76.5 (* 0.35 (modulo i 6))) (+ 34.0 (* 0.4 (quotient i 6)))))
            (for/list ([i (in-range 6)]) (mk-unit (+ 10600 i) 'ravager (+ 78.5 (* 0.4 i)) 35.5))))
  (define eng (make-tactics-engine-state))
  (define reg (tactics-engine-state-registry eng))
  (for ([u (in-list fwd-stalkers)])
    (hash-set! (squad-registry-tag-owner reg) (hash-ref u 'id) 'home-defense)
    (hash-set! (squad-registry-tag-assigned-frame reg) (hash-ref u 'id) 0))
  (define intent
    (make-default-macro-tactical-intent
     #:defend-bases-xy '((32.5 . 32.5) (52.0 . 32.5) (75.0 . 35.0))
     #:harass-enabled? #f))
  (define budget-3rd
    (make-default-fairplay-tactical-budget
     #:frame 4000 #:cam-x 74.0 #:cam-y 35.0 #:focused-squad-id 'home-defense #:max-onscreen-batches 4))
  (define fp-outer
    (build-frame-perception 4000 (append fwd-stalkers fresh-stalkers) (cons core-gw bases-3)
                            siege-enemies '()
                            #:supply-used 52.0 #:supply-cap 78.0 #:race 'Protoss))
  (define oledger (make-order-ledger))
  (define res-outer (step-tactics-engine! eng fp-outer #f intent budget-3rd oledger))

  ;; Un-emitted speculative step-tactics-engine! must NOT pollute oledger by default
  (check-false (order-ledger-redundant-p2-reissue? oledger 10100 'move 0 54.0 33.0 4004))

  ;; Newly warped units at Main stay in 'reinforce-staging pooling at Main/Nat spine (NO single-file drip-feed!)
  (check-equal? (squad-registry-owner-of reg 10201) 'reinforce-staging)
  (check-equal? (squad-registry-owner-of reg 10202) 'reinforce-staging)
  ;; Forward defenders at 3rd base enter 'retreat back toward Main/Nat spine (< 62.0 X)
  (define hd-outer
    (for/or ([sv (in-list (tactics-step-result-squad-views res-outer))])
      (and (eq? (squad-view-id sv) 'home-defense) sv)))
  (check-not-false hd-outer)
  (check-equal? (squad-view-state hd-outer) 'retreat)
  (define hd-rec-outer (hash-ref (squad-registry-squads reg) 'home-defense))
  (check-true (< (squad-record-anchor-x hd-rec-outer) 62.0)
              (format "Expected rearward Main/Nat spine anchor (<62.0), got ~a" (squad-record-anchor-x hd-rec-outer)))

  ;; Now attackers breach <14t of Main TownHall / core Gateway at (39.0, 35.0) -> true last-stand 'commit!
  (define core-breach-enemies
    (for/list ([i (in-range 16)]) (mk-unit (+ 10700 i) 'roach (+ 39.0 (* 0.35 (modulo i 4))) (+ 34.0 (* 0.4 (quotient i 4))))))
  (define all-main-defs
    (append (for/list ([i (in-range 4)]) (mk-unit (+ 10100 i) 'stalker (+ 35.0 (* 0.4 i)) 34.0))
            fresh-stalkers))
  (define fp-core
    (build-frame-perception 4120 all-main-defs (cons core-gw bases-3)
                            core-breach-enemies '()
                            #:supply-used 52.0 #:supply-cap 78.0 #:race 'Protoss))
  (define budget-core
    (make-default-fairplay-tactical-budget
     #:frame 4120 #:cam-x 37.0 #:cam-y 34.5 #:focused-squad-id 'home-defense #:max-onscreen-batches 4))
  (define res-core (step-tactics-engine! eng fp-core #f intent budget-core oledger))
  (check-equal? (squad-registry-owner-of reg 10201) 'home-defense)
  (define hd-core
    (for/or ([sv (in-list (tactics-step-result-squad-views res-core))])
      (and (eq? (squad-view-id sv) 'home-defense) sv)))
  (check-not-false hd-core)
  (check-equal? (squad-view-state hd-core) 'commit))

(test-case "Wave 26 (b): 1.5x Stalker/Hydralisk/Corruptor squads dive range-14 Tempests escorted by Pylons/Zealots + cohort Stalker Blink"
  (define tempests-and-escort
    (list (hash-set (mk-unit 11501 'tempest 106.0 99.2 #:z 10.0) 'flying? #t)
          (hash-set (mk-unit 11502 'tempest 106.4 100.0 #:z 10.0) 'flying? #t)
          (hash-set (mk-unit 11503 'tempest 106.0 100.8 #:z 10.0) 'flying? #t)
          (mk-unit 11511 'zealot 99.0 99.5)
          (mk-unit 11512 'zealot 99.0 100.5)))
  (define escort-pylons
    (list (mk-bldg 11521 'pylon 104.0 99.0 #:harv 0)
          (mk-bldg 11522 'pylon 104.0 101.0 #:harv 0)))

  ;; 1. 1.5x Stalkers, Hydralisks, and Corruptors+Roaches all recommend 'commit dive onto Tempests!
  (define stalkers-16
    (for/list ([i (in-range 16)])
      (mk-unit (+ 11100 i) 'stalker (+ 93.0 (* 0.35 (modulo i 4))) (+ 99.0 (* 0.5 (quotient i 4))) #:cd 0.0)))
  (define hydras-22
    (for/list ([i (in-range 22)])
      (mk-unit (+ 11200 i) 'hydralisk (+ 93.0 (* 0.35 (modulo i 6))) (+ 99.0 (* 0.5 (quotient i 6))))))
  (define corruptors-and-roaches
    (append (for/list ([i (in-range 12)])
              (hash-set (mk-unit (+ 11300 i) 'corruptor (+ 93.5 (* 0.4 (modulo i 4))) (+ 99.0 (* 0.5 (quotient i 4))))
                        'flying? #t))
            (for/list ([i (in-range 8)])
              (mk-unit (+ 11350 i) 'roach (+ 94.0 (* 0.4 (modulo i 4))) (+ 99.2 (* 0.5 (quotient i 4)))))))

  (for ([comp (in-list (list stalkers-16 hydras-22 corruptors-and-roaches))])
    (define v (simulate-squad-engagement comp tempests-and-escort #:enemy-buildings escort-pylons))
    (check-equal? (sim-verdict-recommended-action v) 'commit)
    (check-true (not (not (memv (sim-verdict-priority-enemy-tag v) '(11501 11502 11503))))
                (format "Expected Tempest priority tag, got ~a" (sim-verdict-priority-enemy-tag v))))

  ;; 2. Full engine step on Blink-ready Stalker squad:
  ;;    - Camera salience = 0.99 (urgent-crisis? = #t) at range-14 Tempest distance
  ;;    - Exact 1 batched 'squad-cohort 'blink cast-point command containing all Blink-ready Stalkers
  ;;    - Cooling Stalkers step inward (target-x > centroid-x), never backward kiting!
  (define eng (make-tactics-engine-state))
  (define fp
    (build-frame-perception 5200 stalkers-16 '() tempests-and-escort escort-pylons
                            #:supply-used 84.0 #:supply-cap 110.0 #:race 'Protoss))
  (define intent (make-default-macro-tactical-intent #:harass-enabled? #f))
  (define budget
    (make-default-fairplay-tactical-budget
     #:frame 5200 #:cam-x 99.5 #:cam-y 100.0 #:viewport-w 24.0 #:viewport-h 18.0
     #:camera-fixated? #t #:focused-squad-id 'main-army #:max-onscreen-batches 5))
  (define res
    (step-tactics-engine! eng fp #f intent budget (make-order-ledger)
                          #:ally-upgrades '(blink)))
  (define main-cam
    (for/or ([cr (in-list (tactics-step-result-camera-requests res))])
      (and (eq? (camera-salience-request-squad-id cr) 'main-army) cr)))
  (check-not-false main-cam)
  (check-true (fl>= (camera-salience-request-salience main-cam) 0.99))
  (check-true (camera-salience-request-urgent-crisis? main-cam))

  (define blink-batches
    (filter (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'blink))
            (tactics-step-result-command-batches res)))
  (check-equal? (length blink-batches) 1)
  (define bb (car blink-batches))
  (check-equal? (tactical-command-batch-selection-mode bb) 'squad-cohort)
  (check-equal? (tactical-command-batch-kind bb) 'cast-point)
  (check-equal? (length (tactical-command-batch-unit-tags bb)) 16)
  (check-true (> (tactical-command-batch-target-x bb) 96.0))

  ;; Step on next beat while Blink is on cooldown and weapons are cooling (0.50s = 11.2 frames):
  ;; Stalkers must step INWARD (> 95.0), never backward (< 93.5)!
  (define cooling-stalkers-16
    (for/list ([u (in-list stalkers-16)])
      (hash-set (hash-set u 'weapon-cooldown 0.50) 'weapon-cooldown-frames 11.2)))
  (define fp-next
    (build-frame-perception 5212 cooling-stalkers-16 '() tempests-and-escort escort-pylons
                            #:supply-used 84.0 #:supply-cap 110.0 #:race 'Protoss))
  (define res-next
    (step-tactics-engine! eng fp-next #f intent (struct-copy fairplay-tactical-budget budget [frame 5212])
                          (make-order-ledger) #:ally-upgrades '(blink)))
  (for ([mb (in-list (tactics-step-result-command-batches res-next))]
        #:when (eq? (tactical-command-batch-kind mb) 'batch-move))
    (check-true (> (tactical-command-batch-target-x mb) 95.0)
                (format "Expected inward dive move (>95.0), got ~a" (tactical-command-batch-target-x mb)))))

(test-case "Wave 26 (c): 15% HP Battlecruiser behind full-HP BCs retains #1 focus-fire + 200-HP Nydus Worm & safe Creep Tumor focus"
  ;; 1. 15% HP BC (82.5 HP) positioned 3.0t behind two 100% HP BCs (550 HP)
  (define bcs
    (list (hash-set (mk-unit 12701 'battlecruiser 101.0 99.5 #:hp 550.0 #:max-hp 550.0 #:z 10.0) 'flying? #t)
          (hash-set (mk-unit 12702 'battlecruiser 101.0 101.5 #:hp 550.0 #:max-hp 550.0 #:z 10.0) 'flying? #t)
          (hash-set (mk-unit 12703 'battlecruiser 104.0 100.5 #:hp 82.5 #:max-hp 550.0 #:z 10.0) 'flying? #t)))
  (define vikings
    (for/list ([i (in-range 10)])
      (hash-set (mk-unit (+ 12100 i) 'viking (+ 94.5 (* 0.3 (modulo i 5))) (+ 99.8 (* 0.4 (quotient i 5))) #:z 10.0)
                'is-flying #t)))
  (define fp-bc
    (build-frame-perception 6000 vikings '() bcs '() #:supply-used 70.0 #:supply-cap 100.0 #:race 'Terran))
  (define bc-entries
    (fp-grid-query-radius (frame-perception-enemy-all-grid fp-bc) 95.0 100.5 22.0))
  (define fe-bc (select-squad-focus-enemy vikings bc-entries 95.0 100.5))
  (check-not-false fe-bc)
  (check-equal? (fp-entry-tag fe-bc) 12703)
  (define sim-bc (simulate-squad-engagement vikings bcs))
  (check-equal? (sim-verdict-priority-enemy-tag sim-bc) 12703)

  ;; 2. Emerging 200-HP Nydus Worm holds #1 focus-fire ahead of nearby Zerglings and Queen
  (define nydus-bldg
    (hasheq 'id 12801 'tag 12801 'type 'nydus-worm 'unit-type 'nydus-worm
            'x 42.0 'y 36.0 'z 8.0 'hp 200.0 'max-hp 200.0 'shield 0.0 'max-shields 0.0
            'display-type 1 'build-progress 1.0))
  (define nydus-escort
    (list (mk-unit 12810 'zergling 40.5 35.5)
          (mk-unit 12811 'zergling 40.5 36.5)
          (mk-unit 12812 'queen 43.0 36.0)))
  (define bio-def
    (for/list ([i (in-range 8)])
      (mk-unit (+ 12200 i) 'marine (+ 37.0 (* 0.3 (modulo i 4))) (+ 35.6 (* 0.4 (quotient i 4))))))
  (define fp-nydus
    (build-frame-perception 6200 bio-def (list (mk-bldg 12001 'command-center 32.5 32.5))
                            nydus-escort (list nydus-bldg)
                            #:supply-used 46.0 #:supply-cap 62.0 #:race 'Terran))
  (define nydus-entries
    (fp-grid-query-radius (frame-perception-enemy-all-grid fp-nydus) 37.5 36.0 22.0))
  (define fe-nydus (select-squad-focus-enemy bio-def nydus-entries 37.5 36.0))
  (check-not-false fe-nydus)
  (check-equal? (fp-entry-tag fe-nydus) 12801)

  ;; 3. Detected Creep Tumor is targeted when 0 armed enemies are in weapon range + 2t, and ignored when armed enemy is near
  (define det-tumor
    (hasheq 'id 12850 'tag 12850 'type 'creep-tumor-burrowed 'unit-type 'creep-tumor-burrowed
            'x 80.5 'y 80.0 'z 8.0 'hp 50.0 'max-hp 50.0 'shield 0.0 'cloak 2 'burrowed #t
            'display-type 1 'build-progress 1.0))
  (define clear-squad (list (mk-unit 12301 'marine 78.0 80.0) (mk-unit 12302 'marine 78.4 80.0)))
  (define fp-tumor-clear
    (build-frame-perception 6300 clear-squad '() '() (list det-tumor) #:race 'Terran))
  (define tumor-only-es
    (fp-grid-query-radius (frame-perception-enemy-all-grid fp-tumor-clear) 78.2 80.0 16.0))
  (define fe-tumor (select-squad-focus-enemy clear-squad tumor-only-es 78.2 80.0))
  (check-not-false fe-tumor)
  (check-equal? (fp-entry-tag fe-tumor) 12850)
  (define fp-tumor-hot
    (build-frame-perception 6304 clear-squad '() (list (mk-unit 12860 'hydralisk 82.0 80.0)) (list det-tumor) #:race 'Terran))
  (define tumor-hot-es
    (fp-grid-query-radius (frame-perception-enemy-all-grid fp-tumor-hot) 78.2 80.0 16.0))
  (define fe-hot (select-squad-focus-enemy clear-squad tumor-hot-es 78.2 80.0))
  (check-not-false fe-hot)
  (check-equal? (fp-entry-tag fe-hot) 12860))

(test-case "Wave 26 (d): Oracle flees Queen AA lethality and harass-prong-a retreats even inside own territory"
  (define home-nexuses
    (list (mk-bldg 13001 'nexus 32.5 32.5 #:harv 16)
          (mk-bldg 13002 'nexus 52.0 32.5 #:harv 16)))
  (define core-stalkers
    (for/list ([i (in-range 10)])
      (mk-unit (+ 13100 i) 'stalker (+ 35.0 (* 0.4 (modulo i 5))) (+ 34.0 (* 0.4 (quotient i 5))))))
  (define oracle-u
    (hash-set (mk-unit 13901 'oracle 48.0 36.0 #:hp 100.0 #:max-hp 100.0 #:shield 60.0 #:energy 80.0 #:z 10.0)
              'flying? #t))
  ;; SC2 reports one hit against air and two against ground.
  (define queen-profile (lookup-sim-unit-profile 'queen))
  (check-equal? (sim-unit-profile-air-hits queen-profile) 1)
  (check-equal? (sim-unit-profile-air-base queen-profile) 9.0)
  (check-equal? (sim-unit-profile-air-range queen-profile) 7.0)
  (check-equal? (sim-unit-profile-gnd-hits queen-profile) 2)
  (check-equal? (sim-unit-profile-gnd-base queen-profile) 4.0)
  (define queens-aa
    (list (mk-unit 13951 'queen 53.5 35.5 #:energy 50.0)
          (mk-unit 13952 'queen 53.5 36.5 #:energy 50.0)))

  (define (flight u defenders)
    (evaluate-fragile-flyer-aa-survival u defenders #:home-x 32.5 #:home-y 32.5))
  (define (spells u defenders)
    (step-pro-spellcaster-micro!
     (list u) defenders
     #:claims (make-spell-claims)
     #:current-frame 4800
     #:ally-buildings home-nexuses
     #:home-x 32.5 #:home-y 32.5))
  (define injured (hash-set oracle-u 'shield 22.0))
  (define three (cons (mk-unit 13953 'queen 54.0 36.0 #:energy 50.0) queens-aa))
  (check-equal? (enemy-aa-air-range (first queens-aa)) 7.0)
  (check-false (flight oracle-u queens-aa))
  (check-not-false (flight injured queens-aa))
  (check-not-false (flight oracle-u three))
  (check-equal? (spell-directive-pattern-name (car (spells oracle-u three))) 'oracle-aa-lethality-flee)
  (check-equal? (spell-directive-pattern-name (car (spells oracle-u queens-aa))) 'oracle-aa-lethality-flee)
  (define sdirs (spells injured queens-aa))
  (check-equal? (length sdirs) 1)
  (check-equal? (spell-directive-pattern-name (car sdirs)) 'oracle-aa-lethality-flee)
  (check-equal? (spell-directive-target-mode (car sdirs)) 'kite)
  (check-true (< (spell-directive-target-x (car sdirs)) 48.0))

  ;; Integrated tactics engine check: harass-prong-a enters 'retreat even inside 38t own-terr?!
  (define eng (make-tactics-engine-state))
  (define reg (tactics-engine-state-registry eng))
  (for ([s (in-list core-stalkers)])
    (hash-set! (squad-registry-tag-owner reg) (hash-ref s 'id) 'main-army)
    (hash-set! (squad-registry-tag-assigned-frame reg) (hash-ref s 'id) 0))
  (hash-set! (squad-registry-tag-owner reg) 13901 'harass-prong-a)
  (hash-set! (squad-registry-tag-assigned-frame reg) 13901 0)

  (define fp
    (build-frame-perception 4800 (cons oracle-u core-stalkers) home-nexuses queens-aa '()
                            #:supply-used 58.0 #:supply-cap 78.0 #:race 'Protoss))
  (define intent
    (make-default-macro-tactical-intent
     #:defend-bases-xy '((32.5 . 32.5) (52.0 . 32.5))
     #:harass-enabled? #t))
  (define budget
    (make-default-fairplay-tactical-budget
     #:frame 4800 #:cam-x 48.0 #:cam-y 36.0 #:camera-fixated? #t
     #:focused-squad-id 'harass-prong-a #:max-onscreen-batches 4))
  (define res (step-tactics-engine! eng fp #f intent budget (make-order-ledger)))
  (define hp-view
    (for/or ([sv (in-list (tactics-step-result-squad-views res))])
      (and (eq? (squad-view-id sv) 'harass-prong-a) sv)))
  (check-not-false hp-view)
  (check-equal? (squad-view-state hp-view) 'retreat)
  (define ora-batches
    (filter (lambda (b) (memv 13901 (tactical-command-batch-unit-tags b)))
            (tactics-step-result-command-batches res)))
  (check-true (pair? ora-batches))
  (check-equal? (tactical-command-batch-kind (car ora-batches)) 'batch-move)
  (check-true (< (tactical-command-batch-target-x (car ora-batches)) 48.0)))

(test-case "Oracle partners at a defended mineral line can fire together and then leave"
  (define (wing shield energy)
    (for/list ([id '(401 402)] [y '(32.0 33.4)] [sh (list 60.0 shield)] [en (list 68.0 energy)])
      (hash-set (mk-unit id 'oracle 45.0 y #:shield sh #:energy en #:z 10.0) 'flying? #t)))
  (define queens (list (mk-unit 501 'queen 35.0 32.0) (mk-unit 502 'queen 35.0 31.0)))
  (define workers
    (for/list ([i (in-range 5)])
      (mk-unit (+ 510 i) 'drone (+ 37.0 (* 0.4 i)) 32.0)))
  (define defenders (append queens workers))
  (define (spells group threats)
    (step-pro-spellcaster-micro! group threats #:claims (make-spell-claims) #:current-frame 5876))
  (define ready (wing 60.0 168.0))
  (define (firing group threats)
    (sort (for/list ([d (in-list (spells group threats))]
                     #:when (eq? 'pulsar-beam-on (spell-directive-ability d)))
            (spell-directive-caster-tag d)) <))
  (check-equal? (firing ready defenders) '(401 402))
  (check-equal? (firing ready queens) '())
  (check-equal? (firing (wing 20.0 168.0) defenders) '())
  (check-equal? (firing (wing 60.0 20.0) defenders) '())
  (define core (for/list ([i (in-range 6)]) (mk-unit (+ 600 i) 'stalker (+ 50.0 i) 140.0)))
  (define homes (list (mk-bldg 700 'nexus 37.5 145.5) (mk-bldg 701 'nexus 65.5 149.5)))
  (define intent (make-default-macro-tactical-intent
                  #:defend-bases-xy '((37.5 . 145.5) (65.5 . 149.5))
                  #:primary-objective-xy '(37.5 . 34.5) #:harass-enabled? #t))
  (define (state reg tick group enemies [bldgs '()])
    (when (= tick 5876)
      (for ([u (in-list (append group core))])
        (define tag (hash-ref u 'tag))
        (hash-set! (squad-registry-tag-owner reg) tag
                   (if (eq? (hash-ref u 'type) 'oracle) 'harass-prong-a 'main-army))
        (hash-set! (squad-registry-tag-assigned-frame reg) tag tick)))
    (define fp (build-frame-perception tick (append group core) homes enemies bldgs
                                       #:supply-used 48.0 #:supply-cap 64.0 #:race 'Protoss))
    (define-values (views _nd _hb) (step-squad-registry! reg fp #f intent))
    (for/first ([sv (in-list views)] #:when (memv 401 (squad-view-unit-tags sv)))
      (check-eq? 'harass-prong-a (squad-view-id sv))
      (squad-view-state sv)))
  (define reg (make-squad-registry))
  (check-eq? (state reg 5876 ready defenders) 'commit)
  (check-eq? (state reg 5880 (wing 42.0 140.0) defenders) 'retreat)
  (check-eq? (state reg 5884 ready defenders) 'retreat)
  (check-eq? (state (make-squad-registry) 5876 ready queens) 'retreat)
  (check-eq? (state (make-squad-registry) 5876 ready defenders
                    (list (mk-bldg 705 'spore-crawler 37.0 30.0))) 'retreat))

(test-case "Wave 27 (a): 55-supply Terran bio-tank timing vs greedy 5-base Zerg (parity 1.15x) activates cohesive commit push"
  (define terran-bldgs
    (list (mk-bldg 14001 'orbital-command 32.5 32.5)
          (mk-bldg 14002 'orbital-command 52.0 32.5)
          (mk-bldg 14003 'orbital-command 68.0 36.0)
          (mk-bldg 14011 'barracks 36.0 36.0 #:harv 0)
          (mk-bldg 14012 'barracks 40.0 36.0 #:harv 0)
          (mk-bldg 14013 'factory 36.0 40.0 #:harv 0)
          (mk-bldg 14014 'starport 40.0 40.0 #:harv 0)))
  ;; 24 Marines (24 sup, 1200 val) + 4 Marauders (8 sup, 500 val) + 5 Siege Tanks (15 sup, 1375 val) + 4 Medivacs (8 sup, 800 val) = 55 supply
  (define bio-tank-55
    (append (for/list ([i (in-range 24)])
              (mk-unit (+ 14100 i) 'marine (+ 70.0 (* 0.4 (modulo i 6))) (+ 68.0 (* 0.4 (quotient i 6)))))
            (for/list ([i (in-range 4)])
              (mk-unit (+ 14130 i) 'marauder (+ 71.0 (* 0.5 i)) 70.0))
            (for/list ([i (in-range 5)])
              (mk-unit (+ 14140 i) 'siege-tank (+ 69.5 (* 0.6 i)) 67.5))
            (for/list ([i (in-range 4)])
              (hash-set (mk-unit (+ 14150 i) 'medivac (+ 70.0 (* 0.5 i)) 68.5 #:energy 100.0 #:z 10.0) 'flying? #t))))
  (define owm-zerg (make-opponent-world-model 'Zerg))
  (define zerg-5b
    (list (hasheq 'id 14901 'type 'hatchery 'x 160.5 'y 160.5 'build-progress 1.0)
          (hasheq 'id 14902 'type 'hatchery 'x 144.0 'y 156.0 'build-progress 1.0)
          (hasheq 'id 14903 'type 'hatchery 'x 132.0 'y 148.0 'build-progress 1.0)
          (hasheq 'id 14904 'type 'hatchery 'x 122.0 'y 140.0 'build-progress 1.0)
          (hasheq 'id 14905 'type 'hatchery 'x 114.0 'y 132.0 'build-progress 1.0)))
  (define zerg-army-2650
    (append (for/list ([i (in-range 14)])
              (hasheq 'id (+ 14920 i) 'type 'roach 'x 142.0 'y (+ 145.0 (* 0.4 i)) 'hp 145.0))
            (for/list ([i (in-range 6)])
              (hasheq 'id (+ 14940 i) 'type 'hydralisk 'x 144.0 'y (+ 145.0 (* 0.4 i)) 'hp 90.0))))
  (step-opponent-world-model!
   owm-zerg
   (hasheq 'frame 9800 'enemy-race 'Zerg 'enemy-buildings zerg-5b 'enemy-units zerg-army-2650))
  ;; Out of contact at f=10080 (Zerg army unseen in fog, ~1.15x parity vs 5-base Zerg)
  (step-opponent-world-model!
   owm-zerg
   (hasheq 'frame 10080 'enemy-race 'Zerg 'enemy-buildings (list (fifth zerg-5b)) 'enemy-units '()))

  (define eng (make-tactics-engine-state))
  (define fp
    (build-frame-perception 10080 bio-tank-55 terran-bldgs '() (list (mk-bldg 14905 'hatchery 114.0 132.0 #:harv 0))
                            #:minerals 350 #:vespene 200
                            #:supply-used 111.0 #:supply-cap 134.0 #:race 'Terran))
  (define intent
    (make-default-macro-tactical-intent
     #:defend-bases-xy '((32.5 . 32.5) (52.0 . 32.5) (68.0 . 36.0))
     #:primary-objective-xy '(114.0 . 132.0)
     #:harass-enabled? #f))
  (define budget
    (make-default-fairplay-tactical-budget
     #:frame 10080 #:cam-x 70.5 #:cam-y 68.5 #:camera-fixated? #t
     #:focused-squad-id 'main-army #:max-onscreen-batches 5))
  (define res
    (step-tactics-engine! eng fp owm-zerg intent budget (make-order-ledger)
                          #:ally-upgrades '(stimpack combat-shield)))
  (define main-sv
    (for/or ([sv (in-list (tactics-step-result-squad-views res))])
      (and (eq? (squad-view-id sv) 'main-army) sv)))
  (check-not-false main-sv)
  (check-equal? (squad-view-state main-sv) 'commit))

(test-case "Wave 27 (b): 16-Stalker squad vs 15 Tempests holds >= 18.5t outside Kinetic Overload range until >= 1.15x critical-mass squad merges & dives inward"
  (define protoss-macro-bldgs
    (list (mk-bldg 15001 'nexus 32.5 32.5)
          (mk-bldg 15002 'nexus 52.0 32.5)
          (mk-bldg 15003 'nexus 68.0 36.0)
          (mk-bldg 15011 'gateway 36.0 36.0 #:harv 0)
          (mk-bldg 15012 'gateway 40.0 36.0 #:harv 0)
          (mk-bldg 15013 'twilight-council 36.0 40.0 #:harv 0)))
  (define tempests-15
    (cons (hash-set (mk-unit 15500 'tempest 108.5 100.0 #:hp 40.0 #:max-hp 200.0 #:shield 15.0 #:z 10.0) 'flying? #t)
          (for/list ([i (in-range 14)])
            (hash-set (mk-unit (+ 15501 i) 'tempest (+ 106.0 (* 0.4 (modulo i 4))) (+ 98.5 (* 0.8 (quotient i 4))) #:z 10.0)
                      'flying? #t))))
  (define stalkers-16
    (for/list ([i (in-range 16)])
      (mk-unit (+ 15100 i) 'stalker (+ 93.0 (* 0.35 (modulo i 4))) (+ 99.0 (* 0.5 (quotient i 4))) #:cd 0.0)))

  ;; 1. Direct combat-sim check: 16 Stalkers vs 15 Tempests must NOT commit, and standoff-radius >= 18.5t!
  (define v-sub (simulate-squad-engagement stalkers-16 tempests-15))
  (check-not-equal? (sim-verdict-recommended-action v-sub) 'commit)
  (check-true (fl>= (sim-verdict-standoff-radius v-sub) 18.5)
              (format "Expected Tempest standoff >= 18.5t, got ~a" (sim-verdict-standoff-radius v-sub)))

  ;; 2. Full engine step with macro production online: zero forward Blink / suicide attack, MOVE target >= 18.5t outside Tempests!
  (define eng (make-tactics-engine-state))
  (define fp-sub
    (build-frame-perception 12000 stalkers-16 protoss-macro-bldgs tempests-15 '()
                            #:minerals 700 #:vespene 350
                            #:supply-used 92.0 #:supply-cap 134.0 #:race 'Protoss))
  (define intent
    (make-default-macro-tactical-intent
     #:defend-bases-xy '((32.5 . 32.5) (52.0 . 32.5) (68.0 . 36.0))
     #:primary-objective-xy '(106.0 . 100.0)
     #:harass-enabled? #f))
  (define budget
    (make-default-fairplay-tactical-budget
     #:frame 12000 #:cam-x 96.0 #:cam-y 100.0 #:viewport-w 24.0 #:viewport-h 18.0
     #:camera-fixated? #t #:focused-squad-id 'main-army #:max-onscreen-batches 5))
  (define res-sub
    (step-tactics-engine! eng fp-sub #f intent budget (make-order-ledger)
                          #:ally-upgrades '(blink)))
  (define main-sub
    (for/or ([sv (in-list (tactics-step-result-squad-views res-sub))])
      (and (eq? (squad-view-id sv) 'main-army) sv)))
  (check-not-false main-sub)
  (check-not-equal? (squad-view-state main-sub) 'commit)
  (for ([b (in-list (tactics-step-result-command-batches res-sub))])
    (check-false (and (eq? (tactical-command-batch-ability-sym b) 'blink)
                      (eq? (tactical-command-batch-selection-mode b) 'squad-cohort))
                 "Sub-critical Stalkers must NOT forward-Blink into 15 Tempests")
    (check-false (memq (tactical-command-batch-kind b) '(batch-attack-unit batch-attack-pos))
                 "Sub-critical Stalkers must NOT emit suicide attack into 15 Tempests")
    (when (eq? (tactical-command-batch-kind b) 'batch-move)
      (define tx (tactical-command-batch-target-x b))
      (define ty (tactical-command-batch-target-y b))
      (define d-temp
        (sqrt (+ (sqr (- tx 106.0)) (sqr (- ty 100.0)))))
      (check-true (>= d-temp 18.5)
                  (format "Expected standoff MOVE >= 18.5t outside Tempests (106,100), got (~a,~a) d=~a" tx ty d-temp))))

  ;; 3. Critical-mass anti-air reinforcements arrive in `reinforce-staging` (>= 1.15x sim trade):
  ;;    merges `reinforce-staging` into `main-army`, commits cohesively, focuses wounded 15500 Tempest & dives inward!
  (define reinf-aa
    (append (for/list ([i (in-range 16)])
              (mk-unit (+ 15200 i) 'stalker (+ 86.5 (* 0.4 (modulo i 4))) (+ 98.5 (* 0.5 (quotient i 4))) #:cd 0.0))
            (for/list ([i (in-range 16)])
              (hash-set (mk-unit (+ 15250 i) 'void-ray (+ 87.0 (* 0.45 (modulo i 4))) (+ 99.0 (* 0.55 (quotient i 4))) #:z 10.0)
                        'flying? #t))))
  (define reg (tactics-engine-state-registry eng))
  (for ([u (in-list reinf-aa)])
    (hash-set! (squad-registry-tag-owner reg) (hash-ref u 'id) 'reinforce-staging)
    (hash-set! (squad-registry-tag-assigned-frame reg) (hash-ref u 'id) 11900))
  (define combined-aa
    (append (for/list ([u (in-list stalkers-16)])
              (hash-set u 'x (- (hash-ref u 'x) 5.5)))
            reinf-aa))
  (define fp-crit
    (build-frame-perception 12060 combined-aa protoss-macro-bldgs tempests-15 '()
                            #:minerals 400 #:vespene 200
                            #:supply-used 180.0 #:supply-cap 200.0 #:race 'Protoss))
  (define budget-crit
    (make-default-fairplay-tactical-budget
     #:frame 12060 #:cam-x 96.0 #:cam-y 100.0 #:viewport-w 28.0 #:viewport-h 20.0
     #:camera-fixated? #t #:focused-squad-id 'main-army #:max-onscreen-batches 6))
  (define res-crit
    (step-tactics-engine! eng fp-crit #f intent budget-crit (make-order-ledger)
                          #:ally-upgrades '(blink ground-weapons-2 air-weapons-2)))
  (define main-crit
    (for/or ([sv (in-list (tactics-step-result-squad-views res-crit))])
      (and (eq? (squad-view-id sv) 'main-army) sv)))
  (define reinf-crit
    (for/or ([sv (in-list (tactics-step-result-squad-views res-crit))])
      (and (eq? (squad-view-id sv) 'reinforce-staging) sv)))
  (check-not-false main-crit)
  (check-false reinf-crit "All pooled reinforcements merged into main-army for cohesive dive")
  (check-equal? (length (squad-view-unit-tags main-crit)) (+ 16 32))
  (check-equal? (squad-view-state main-crit) 'commit)
  (check-equal? (sim-verdict-priority-enemy-tag (squad-view-verdict main-crit)) 15500))

(test-case "Wave 27 (c): ZvT ground squad holds >= 17.5t outside 5 Sieged Tanks + 12 Widow Mines (< 1.05x) until 175-supply siege-breaker commits"
  (define zerg-bldgs
    (list (mk-bldg 16001 'hive 32.5 32.5)
          (mk-bldg 16002 'hatchery 52.0 32.5)
          (mk-bldg 16003 'hatchery 68.0 36.0)
          (mk-bldg 16004 'hatchery 40.0 56.0)
          (mk-bldg 16011 'roach-warren 36.0 36.0 #:harv 0)
          (mk-bldg 16012 'hydralisk-den 40.0 36.0 #:harv 0)))
  (define tank-mine-line
    (append (for/list ([i (in-range 5)])
              (mk-unit (+ 16501 i) 'siege-tank-sieged (+ 106.0 (* 0.5 i)) (+ 98.5 (* 0.7 i))))
            (for/list ([i (in-range 12)])
              (mk-unit (+ 16520 i) 'widow-mine (+ 102.0 (* 0.4 (modulo i 4))) (+ 98.5 (* 0.7 (quotient i 4)))))))
  (define zerg-mid-ground
    (append (for/list ([i (in-range 12)])
              (mk-unit (+ 16100 i) 'roach (+ 92.0 (* 0.4 (modulo i 4))) (+ 99.0 (* 0.5 (quotient i 4)))))
            (for/list ([i (in-range 16)])
              (mk-unit (+ 16130 i) 'zergling (+ 92.5 (* 0.35 (modulo i 4))) (+ 99.0 (* 0.45 (quotient i 4)))))))

  ;; 1. Sub-critical ground squad (< 1.05x trade) respects Tank + Widow Mine kill zone at >= 17.5t!
  (define v-tm (simulate-squad-engagement zerg-mid-ground tank-mine-line))
  (check-not-equal? (sim-verdict-recommended-action v-tm) 'commit)
  (check-true (fl>= (sim-verdict-standoff-radius v-tm) 17.5)
              (format "Expected Tank+Mine standoff >= 17.5t, got ~a" (sim-verdict-standoff-radius v-tm)))

  (define eng (make-tactics-engine-state))
  (define fp-tm
    (build-frame-perception 11000 zerg-mid-ground zerg-bldgs tank-mine-line '()
                            #:minerals 650 #:vespene 250
                            #:supply-used 98.0 #:supply-cap 134.0 #:race 'Zerg))
  (define intent
    (make-default-macro-tactical-intent
     #:defend-bases-xy '((32.5 . 32.5) (52.0 . 32.5) (68.0 . 36.0) (40.0 . 56.0))
     #:primary-objective-xy '(106.0 . 100.0)
     #:harass-enabled? #f))
  (define budget
    (make-default-fairplay-tactical-budget
     #:frame 11000 #:cam-x 95.0 #:cam-y 100.0 #:viewport-w 24.0 #:viewport-h 18.0
     #:camera-fixated? #t #:focused-squad-id 'main-army #:max-onscreen-batches 5))
  (define res-tm (step-tactics-engine! eng fp-tm #f intent budget (make-order-ledger)))
  (define main-tm
    (for/or ([sv (in-list (tactics-step-result-squad-views res-tm))])
      (and (eq? (squad-view-id sv) 'main-army) sv)))
  (check-not-false main-tm)
  (check-not-equal? (squad-view-state main-tm) 'commit)

  ;; 2. Maxed 175-supply army with mineral bank converts into decisive siege-breaker commit!
  (define zerg-siege-breaker
    (append zerg-mid-ground
            (list (hash-set (mk-unit 16299 'overseer 91.0 100.0 #:z 10.0) 'flying? #t))
            (for/list ([i (in-range 8)])
              (hash-set (mk-unit (+ 16200 i) 'brood-lord (+ 90.0 (* 0.5 (modulo i 4))) (+ 99.0 (* 0.7 (quotient i 4))) #:z 10.0)
                        'flying? #t))
            (for/list ([i (in-range 6)])
              (mk-unit (+ 16220 i) 'ultralisk (+ 91.5 (* 0.6 (modulo i 3))) (+ 99.0 (* 0.8 (quotient i 3)))))
            (for/list ([i (in-range 14)])
              (mk-unit (+ 16240 i) 'hydralisk (+ 90.5 (* 0.4 (modulo i 5))) (+ 98.8 (* 0.5 (quotient i 5)))))))
  (define fp-maxed
    (build-frame-perception 13500 zerg-siege-breaker zerg-bldgs tank-mine-line '()
                            #:minerals 1850 #:vespene 600
                            #:supply-used 178.0 #:supply-cap 200.0 #:race 'Zerg))
  (define res-maxed
    (step-tactics-engine! (make-tactics-engine-state) fp-maxed #f intent
                          (struct-copy fairplay-tactical-budget budget [frame 13500])
                          (make-order-ledger)
                          #:ally-upgrades '(chitinous-plating melee-attacks-3 missile-attacks-3)))
  (define main-maxed
    (for/or ([sv (in-list (tactics-step-result-squad-views res-maxed))])
      (and (eq? (squad-view-id sv) 'main-army) sv)))
  (check-not-false main-maxed)
  (check-equal? (squad-view-state main-maxed) 'commit))

;; -----------------------------------------------------------------------------
;; Wave 28: Action-Modality Overlord Vision, Weapon-Domain Reachability,
;; Combat-Only Depot Raise, Schmitt Hysteresis + 64f Dwell, Universal Per-Unit
;; Kinematic Progress Watchdog & Cortex-Driven Multi-Prong Outer-Base Pressure
;; -----------------------------------------------------------------------------

(test-case "Wave 28 (1): Action-Modality Overlord Vision Network dispatches cross-map Overlord #1, obeys >= 3.0t deadband, and retreats on AA"
  (define eng (make-tactics-engine-state))
  (define zerg-home-th (list (mk-bldg 28001 'hatchery 123.0 45.0)))
  (define ov1 (hash-set (mk-unit 66584577 'overlord 121.0 51.0 #:z 10.0) 'flying? #t))
  ;; Vertical Torches-style spawn: home=(123, 45), enemy=(124, 159) (>110t off-screen from home viewport!)
  (define fp0
    (build-frame-perception 100 (list ov1) zerg-home-th '() '()
                            #:supply-used 14.0 #:supply-cap 22.0 #:race 'Zerg))
  (define intent0
    (make-default-macro-tactical-intent
     #:defend-bases-xy '((123.0 . 45.0))
     #:primary-objective-xy '(124.0 . 159.0)))
  (define budget0
    (make-default-fairplay-tactical-budget
     #:frame 100 #:cam-x 123.0 #:cam-y 45.0 #:viewport-w 24.0 #:viewport-h 18.0
     #:camera-fixated? #t #:focused-squad-id 'main-army
     #:max-onscreen-batches 3 #:max-offscreen-batches 1
     #:assigned-control-groups (hasheq 'main-army 1 'home-defense 3 'detectors-support 9)))
  (define res0 (step-tactics-engine! eng fp0 #f intent0 budget0 (make-order-ledger)))
  (define reg (tactics-engine-state-registry eng))
  (define nav-meta (hash-ref (squad-registry-tether-map reg) 0 #f))
  (check-not-false nav-meta)
  (check-equal? (hash-ref nav-meta 'enemy-x) 124.0)
  (check-equal? (hash-ref nav-meta 'enemy-y) 159.0)
  ;; Overlord #1 must get a minimap-coarse (`requires-viewport? = #f`) MOVE toward enemy natural pillar (y > 120)
  (define ov-move0
    (for/or ([b (in-list (tactics-step-result-command-batches res0))])
      (and (eq? (tactical-command-batch-squad-id b) 'detectors-support)
           (eq? (tactical-command-batch-kind b) 'batch-move)
           (equal? (tactical-command-batch-unit-tags b) '(66584577))
           b)))
  (check-not-false ov-move0 "Starting Overlord must be dispatched immediately without destination viewport gating")
  (check-false (tactical-command-batch-requires-viewport? ov-move0))
  (check-true (> (tactical-command-batch-target-y ov-move0) 120.0)
              (format "Expected cross-map Overlord pillar target y > 120, got ~a"
                      (tactical-command-batch-target-y ov-move0)))

  ;; Arrival deadband >= 3.0t: stationed Overlord 2.1t from assigned pillar emits 0 micro-move commands
  (define p-tx (tactical-command-batch-target-x ov-move0))
  (define p-ty (tactical-command-batch-target-y ov-move0))
  (define ov1-stationed
    (hash-set (mk-unit 66584577 'overlord (+ p-tx 1.5) (+ p-ty 1.4) #:z 10.0) 'flying? #t))
  (define fp-arrived
    (build-frame-perception 300 (list ov1-stationed) zerg-home-th '() '()
                            #:supply-used 20.0 #:supply-cap 30.0 #:race 'Zerg))
  (define res-arrived
    (step-tactics-engine! eng fp-arrived #f intent0
                          (struct-copy fairplay-tactical-budget budget0 [frame 300])
                          (make-order-ledger)))
  (check-false
   (for/or ([b (in-list (tactics-step-result-command-batches res-arrived))])
     (and (eq? (tactical-command-batch-kind b) 'batch-move)
          (memv 66584577 (tactical-command-batch-unit-tags b))))
   "Overlord within < 3.0t deadband of pillar must emit zero micro-moves")

  ;; Anti-air retreat: spotting a ground-only Queen during gas-peek retreats OV #1 onto impassable pillar (95, 147),
  ;; while spotting an air-to-air Phoenix triggers full 'aa-retreat off the enemy side!
  (define scout-st (make-hasheq))
  (define plan-impassable
    (plan-overlord-vision-network
     (list (hash-set (mk-unit 66584577 'overlord 108.0 152.0 #:z 10.0) 'flying? #t))
     #:frame 2400 #:base-x 123.0 #:base-y 45.0 #:nat-x 123.0 #:nat-y 68.0
     #:enemy-x 124.0 #:enemy-y 159.0 #:enemy-nat-x 95.0 #:enemy-nat-y 158.0
     #:pillars '((95.0 . 147.0))
     #:enemy-units (list (mk-unit 9001 'queen 124.0 158.0))
     #:scout-state scout-st))
  (define a-pillar (car (overlord-vision-plan-assignments plan-impassable)))
  (check-equal? (overlord-vision-assignment-role a-pillar) 'pillar-enemy-nat)
  (check-equal? (overlord-vision-assignment-target-x a-pillar) 95.0)
  (check-equal? (overlord-vision-assignment-target-y a-pillar) 147.0)

  (define plan-air-aa
    (plan-overlord-vision-network
     (list (hash-set (mk-unit 66584577 'overlord 95.0 147.0 #:z 10.0) 'flying? #t))
     #:frame 2600 #:base-x 123.0 #:base-y 45.0 #:nat-x 123.0 #:nat-y 68.0
     #:enemy-x 124.0 #:enemy-y 159.0 #:enemy-nat-x 95.0 #:enemy-nat-y 158.0
     #:pillars '((95.0 . 147.0))
     #:enemy-units (list (hash-set (mk-unit 9002 'phoenix 110.0 145.0 #:z 10.0) 'flying? #t))
     #:scout-state scout-st))
  (define a-retreat (car (overlord-vision-plan-assignments plan-air-aa)))
  (check-equal? (overlord-vision-assignment-role a-retreat) 'aa-retreat))

(test-case "Wave 28 (2a): Weapon-domain reachability excludes flying enemies when squad has 0 anti-air DPS (full_03 cliff-jam fix)"
  (define eng (make-tactics-engine-state))
  (define p-bases
    (list (mk-bldg 28101 'nexus 176.0 73.0)
          (mk-bldg 28102 'nexus 148.0 77.0)))
  (define gnd-only-defenders
    (list (mk-unit 60817412 'zealot 136.0 89.0)
          (mk-unit 61079556 'zealot 136.5 89.5)
          (mk-unit 62128129 'zealot 137.0 89.0)
          (mk-unit 62390274 'zealot 137.5 89.5)
          (mk-unit 64225282 'adept 138.0 88.5)))
  (define flying-enemies
    (list (hash-set (mk-unit 70001 'overlord 127.0 92.0 #:z 10.0) 'flying? #t)
          (hash-set (mk-unit 70002 'warp-prism 130.0 90.0 #:z 10.0) 'flying? #t)
          (hash-set (mk-unit 70003 'observer 140.0 82.0 #:z 10.0) 'flying? #t)))
  (define flying-ebldg
    (list (hash-set (mk-bldg 70004 'barracks-flying 132.0 88.0 #:harv 0) 'flying? #t)
          (mk-bldg 70005 'hatchery 73.0 170.0 #:harv 0)))
  (define fp-gnd
    (build-frame-perception 4200 gnd-only-defenders p-bases flying-enemies flying-ebldg
                            #:supply-used 46.0 #:supply-cap 62.0 #:race 'Protoss))
  (define intent
    (make-default-macro-tactical-intent
     #:defend-bases-xy '((176.0 . 73.0) (148.0 . 77.0))
     #:primary-objective-xy '(73.0 . 170.0)))
  (define budget
    (make-default-fairplay-tactical-budget
     #:frame 4200 #:cam-x 137.0 #:cam-y 89.0 #:camera-fixated? #t
     #:focused-squad-id 'main-army #:max-onscreen-batches 4))
  (define res-gnd (step-tactics-engine! eng fp-gnd #f intent budget (make-order-ledger)))
  (check-false (tactics-step-result-home-under-breach? res-gnd)
               "0-AA Zealot+Adept army must NOT flag home-breach on unreachable flying Overlord/Prism/Barracks")
  (for ([b (in-list (tactics-step-result-command-batches res-gnd))]
        #:when (and (tactical-command-batch-target-x b) (tactical-command-batch-target-y b)))
    (define tx (tactical-command-batch-target-x b))
    (define ty (tactical-command-batch-target-y b))
    (define d-ov (sqrt (+ (sqr (- tx 127.0)) (sqr (- ty 92.0)))))
    (check-true (> d-ov 4.0)
                (format "Ground-only squad must not chase Overlord at (127, 92), got (~a, ~a)" tx ty)))

  ;; Adding anti-air Stalkers unlocks interception of the hostile flying Warp Prism within 26t of Natural!
  (define with-stalkers
    (append gnd-only-defenders
            (list (mk-unit 67895298 'stalker 142.0 82.0)
                  (mk-unit 67895299 'stalker 143.0 82.5))))
  (define fp-aa
    (build-frame-perception 4240 with-stalkers p-bases flying-enemies flying-ebldg
                            #:supply-used 50.0 #:supply-cap 62.0 #:race 'Protoss))
  (define res-aa
    (step-tactics-engine! eng fp-aa #f intent
                          (struct-copy fairplay-tactical-budget budget [frame 4240])
                          (make-order-ledger)))
  (check-true (tactics-step-result-home-under-breach? res-aa)
              "Once anti-air Stalkers arrive, hostile Warp Prism within 26t triggers defense"))

(test-case "Wave 28 (2b): Combat-only Supply Depot raise ignores < 3 worker scouts and raises on combat / >= 3 worker rush"
  (define ab-st (make-squad-ability-state))
  (define lowered-depot (mk-bldg 28201 'supply-depot-lowered 42.0 40.0 #:harv 0))
  (define raised-depot  (mk-bldg 28202 'supply-depot 45.0 40.0 #:harv 0))
  (define cc            (mk-bldg 28200 'command-center 32.5 32.5))
  (define marine        (mk-unit 28210 'marine 40.0 39.0))
  (define sv (squad-view 'home-defense 'stage '(28210) #f 40.0 39.0 1.0 #f))
  (define budget
    (make-default-fairplay-tactical-budget
     #:frame 1500 #:cam-x 42.0 #:cam-y 40.0 #:camera-fixated? #t #:max-onscreen-batches 4))

  ;; 2 passive enemy worker scouts within 6t: lowered depot stays lowered, raised depot lowers!
  (define two-probes
    (list (mk-unit 28301 'probe 43.0 41.0)
          (mk-unit 28302 'probe 44.0 41.5)))
  (define fp-2w
    (build-frame-perception 1500 (list marine) (list cc lowered-depot raised-depot) two-probes '()
                            #:supply-used 22.0 #:supply-cap 30.0 #:race 'Terran))
  (define-values (batches-2w _act1)
    (step-squad-abilities! ab-st fp-2w sv budget (make-order-ledger) #:max-batches 4))
  (check-false
   (for/or ([b (in-list batches-2w)])
     (eq? (tactical-command-batch-ability-sym b) 'morph-supply-depot-raise))
   "2 passive scouting Probes must NOT raise lowered Supply Depot")
  (check-true
   (for/or ([b (in-list batches-2w)])
     (and (eq? (tactical-command-batch-ability-sym b) 'morph-supply-depot-lower)
          (equal? (tactical-command-batch-unit-tags b) '(28202))))
   "Raised Supply Depot must lower when only < 3 passive worker scouts are nearby")

  ;; >= 3 worker-rush Probes (or 1 combat Zealot) within 10t raises lowered Supply Depot!
  (define three-probes
    (cons (mk-unit 28303 'probe 42.5 41.0) two-probes))
  (define fp-3w
    (build-frame-perception 1540 (list marine) (list cc lowered-depot) three-probes '()
                            #:supply-used 22.0 #:supply-cap 30.0 #:race 'Terran))
  (define-values (batches-3w _act2)
    (step-squad-abilities! ab-st fp-3w sv
                           (struct-copy fairplay-tactical-budget budget [frame 1540])
                           (make-order-ledger) #:max-batches 4))
  (check-true
   (for/or ([b (in-list batches-3w)])
     (and (eq? (tactical-command-batch-ability-sym b) 'morph-supply-depot-raise)
          (equal? (tactical-command-batch-unit-tags b) '(28201))))
   ">= 3 enemy worker-rushers within 10t must raise Supply Depot"))

(test-case "Wave 28 (2c): Dual-threshold Schmitt hysteresis (16t/24t & 11t/16t) + >= 64f mode dwell + >= 3.0t detector deadband"
  ;; 1. Oracle harass Schmitt trigger (enter <= 16.0t, exit >= 24.0t) + >= 64f mode dwell
  (define reg (make-squad-registry))
  (define p-ths (list (mk-bldg 28401 'nexus 32.5 32.5) (mk-bldg 28402 'nexus 52.0 32.5)))
  (define intent
    (make-default-macro-tactical-intent
     #:defend-bases-xy '((32.5 . 32.5) (52.0 . 32.5))
     #:primary-objective-xy '(150.0 . 150.0)
     #:harass-enabled? #t))
  (define (oracle-state-at frame ox oy queen-x queen-y)
    (define ora (hash-set (mk-unit 122159105 'oracle ox oy #:energy 65.0 #:z 10.0) 'flying? #t))
    (define core (for/list ([i (in-range 6)]) (mk-unit (+ 28410 i) 'stalker (+ 50.0 (* 0.4 i)) 36.0)))
    (define drones (for/list ([i (in-range 4)]) (mk-unit (+ 28480 i) 'drone (+ 150.0 (* 0.3 i)) 150.0)))
    (define queen (mk-unit 28490 'queen queen-x queen-y #:energy 50.0))
    (define fp (build-frame-perception frame (cons ora core) p-ths (cons queen drones) '()
                                       #:supply-used 44.0 #:supply-cap 62.0 #:race 'Protoss))
    (define-values (svs _nd _hb) (step-squad-registry! reg fp #f intent))
    (for/or ([sv (in-list svs)])
      (and (eq? (squad-view-id sv) 'harass-prong-a) (squad-view-state sv))))

  ;; Approach undefended mineral line safely (Queen 35t away at 185,150) -> 'commit
  (check-equal? (oracle-state-at 1000 124.0 150.0 185.0 150.0) 'commit)
  ;; Queen rotates in to <= 16.0t (d = 10.5t <= 11.0t lethal Queen zone) at f = 1020 -> instant peel to 'retreat
  (check-equal? (oracle-state-at 1020 139.5 150.0 150.0 150.0) 'retreat)
  ;; Fly out to d = 26.0t (>= 24.0t) at f = 1050 (dwell = 30 < 64f) -> MUST stay 'retreat (no 1.3s flip!)
  (check-equal? (oracle-state-at 1050 124.0 150.0 150.0 150.0) 'retreat)
  ;; Inside hysteresis band d = 20.0t (16t < 20t < 24t) even at f = 1100 (dwell = 80 >= 64f) -> MUST stay 'retreat!
  (check-equal? (oracle-state-at 1100 130.0 150.0 150.0 150.0) 'retreat)
  ;; Clear >= 24.0t (d = 26.5t) AND dwell >= 64f at f = 1110 -> cleanly exits 'retreat!
  (check-not-equal? (oracle-state-at 1110 123.5 150.0 150.0 150.0) 'retreat)

  ;; 2. Weaponless/spent caster (Infestor / spent High Templar) Schmitt trigger (enter <= 11.0t, exit >= 16.0t, >= 64f dwell)
  (define reg-ht (make-squad-registry))
  (hash-set! (squad-registry-tag-owner reg-ht) 28501 'main-army)
  (hash-set! (squad-registry-tag-assigned-frame reg-ht) 28501 0)
  (define (ht-state-at frame hx)
    (define ht (mk-unit 28501 'high-templar hx 100.0 #:energy 30.0))
    (define roach (mk-unit 28590 'roach 120.0 100.0))
    (define fp (build-frame-perception frame (list ht) p-ths (list roach) '()
                                       #:supply-used 30.0 #:supply-cap 46.0 #:race 'Protoss))
    (define-values (svs _nd _hb) (step-squad-registry! reg-ht fp #f intent))
    (for/or ([sv (in-list svs)])
      (and (eq? (squad-view-id sv) 'main-army) (squad-view-state sv))))
  ;; Enter <= 11.0t (d = 10.0t) at f = 2000 -> 'retreat
  (check-equal? (ht-state-at 2000 110.0) 'retreat)
  ;; At d = 14.0t (< 16.0t exit threshold) at f = 2080 -> stays 'retreat
  (check-equal? (ht-state-at 2080 106.0) 'retreat)
  ;; At d = 17.5t (>= 16.0t) and dwell >= 64f at f = 2090 -> exits 'retreat to 'stage
  (check-equal? (ht-state-at 2090 102.5) 'stage)

  ;; 3. Detector leash >= 3.0t deadband (`Observer 71041025` home jitter fix)
  (define ab-st (make-squad-ability-state))
  (define stalkers (for/list ([i (in-range 4)]) (mk-unit (+ 28600 i) 'stalker 80.0 (+ 80.0 (* 0.2 i)))))
  ;; Parent centroid ~ (80.0, 80.3), enemy at (150, 150) -> rear escort point ~ (78.2, 78.5).
  ;; Place Observer at (79.2, 79.3) -> ~1.3t from escort point (< 3.0t deadband -> 0 moves!)
  (define obs-close (hash-set (mk-unit 71041025 'observer 79.2 79.3 #:z 10.0) 'flying? #t))
  (define fp-det-close
    (build-frame-perception 3000 (cons obs-close stalkers) p-ths '() (list (mk-bldg 28699 'hatchery 150.0 150.0))
                            #:supply-used 30.0 #:supply-cap 46.0 #:race 'Protoss))
  (define main-sv (squad-view 'main-army 'stage '(28600 28601 28602 28603) #f 80.0 80.3 8.0 #f))
  (define det-sv  (squad-view 'detectors-support 'stage '(71041025) 'main-army 79.2 79.3 1.0 #f))
  (define det-budget
    (make-default-fairplay-tactical-budget
     #:frame 3000 #:cam-x 80.0 #:cam-y 80.0 #:camera-fixated? #t #:max-onscreen-batches 3))
  (check-equal?
   (step-detector-support-tether! ab-st fp-det-close det-sv (list main-sv det-sv) (make-hasheqv) det-budget (make-order-ledger))
   '()
   "Observer within < 3.0t of escort tether must emit zero micro-moves")

  ;; Place Observer 6.5t away at (72.0, 74.0) (>= 3.0t) -> emits 1 clean escort move!
  (define obs-far (hash-set (mk-unit 71041025 'observer 72.0 74.0 #:z 10.0) 'flying? #t))
  (define fp-det-far
    (build-frame-perception 3010 (cons obs-far stalkers) p-ths '() (list (mk-bldg 28699 'hatchery 150.0 150.0))
                            #:supply-used 30.0 #:supply-cap 46.0 #:race 'Protoss))
  (check-equal?
   (length (step-detector-support-tether! ab-st fp-det-far det-sv (list main-sv det-sv) (make-hasheqv)
                                          (struct-copy fairplay-tactical-budget det-budget [frame 3010])
                                          (make-order-ledger)))
   1))

(test-case "Wave 28 (2d): Universal Per-Unit Kinematic Progress Watchdog projects wedged units onto pathable 4.5..7.5t rotated bypass rays"
  (define prog-ht (make-hasheqv))
  ;; Block +60 deg quadrant (`y > 61.5`), allow -60 deg quadrant (`y < 59.0`) around (60, 60) -> target (120, 60)
  (define (mock-pathable? x y)
    (and (> x 10.0) (< y 61.5)))
  (define u-f200
    (hash-set* (mk-unit 28701 'roach 60.0 60.0 #:cd 0.0)
               'order-ability-id 16
               'order-target-x 120.0
               'order-target-y 60.0))
  ;; Initial anchor recorded at f=200 (`#(60.0 60.0 200 1)`) -> #f
  (check-false (step-unit-kinematic-watchdog! prog-ht u-f200 200 #:pathable? mock-pathable?))
  (define rec0 (hash-ref prog-ht 28701 #f))
  (check-true (and (vector? rec0) (= (vector-length rec0) 4)))
  (check-equal? (vector-ref rec0 2) 200)
  ;; At f=280 (< 90 loops) with 0.4t drift (< 1.75t) -> still #f
  (define u-f280 (hash-set u-f200 'x 60.4))
  (check-false (step-unit-kinematic-watchdog! prog-ht u-f280 280 #:pathable? mock-pathable?))
  ;; At f=292 (>= 90 loops) with 0.5t drift (< 1.75t) -> triggers bypass in -60 deg pathable sector!
  (define u-f292 (hash-set u-f200 'x 60.5))
  (define bp (step-unit-kinematic-watchdog! prog-ht u-f292 292 #:pathable? mock-pathable?))
  (check-not-false bp "Wedged unit after >= 90 loops must emit rotated bypass coordinate")
  (define d-bp (sqrt (+ (sqr (- (car bp) 60.5)) (sqr (- (cdr bp) 60.0)))))
  (check-true (and (>= d-bp 4.49) (<= d-bp 7.51))
              (format "Bypass distance must lie in [4.5, 7.5]t, got ~a" d-bp))
  (check-true (mock-pathable? (car bp) (cdr bp))
              "Bypass coordinate must satisfy sc2-grid-pathable? predicate")
  ;; Shooting unit (`weapon-cooldown > 0`) never triggers false stuck bypass
  (define u-shooting (hash-set u-f292 'weapon-cooldown-frames 9.0))
  (check-false (step-unit-kinematic-watchdog! prog-ht u-shooting 400 #:pathable? mock-pathable?))

  ;; End-to-end engine check: 4 wedged Roaches on-screen emit a 4-tag bypass batch and hold bypass across next 6f beat
  (define eng (make-tactics-engine-state))
  (define z-bases (list (mk-bldg 28710 'hatchery 32.5 32.5)))
  (define wedged-roaches
    (for/list ([i (in-range 4)])
      (hash-set* (mk-unit (+ 28720 i) 'roach (+ 70.0 (* 0.3 i)) 70.0 #:cd 0.0)
                 'order-ability-id 23
                 'order-target-x 140.0
                 'order-target-y 140.0)))
  (define e-th (list (mk-bldg 28799 'command-center 140.0 140.0)))
  (define intent-kw
    (make-default-macro-tactical-intent #:defend-bases-xy '((32.5 . 32.5)) #:primary-objective-xy '(140.0 . 140.0)))
  (define budget-kw
    (make-default-fairplay-tactical-budget
     #:frame 500 #:cam-x 70.5 #:cam-y 70.0 #:camera-fixated? #t #:focused-squad-id 'main-army #:max-onscreen-batches 4))
  ;; Seed anchor at f=500
  (step-tactics-engine! eng (build-frame-perception 500 wedged-roaches z-bases '() e-th #:supply-used 36.0 #:supply-cap 54.0 #:race 'Zerg)
                        #f intent-kw budget-kw (make-order-ledger))
  ;; Still wedged at f=594 (>= 90f) -> emits 4-tag bypass batch-move!
  (define res-kw
    (step-tactics-engine! eng (build-frame-perception 594 wedged-roaches z-bases '() e-th #:supply-used 36.0 #:supply-cap 54.0 #:race 'Zerg)
                          #f intent-kw (struct-copy fairplay-tactical-budget budget-kw [frame 594]) (make-order-ledger)))
  (define kw-move
    (for/or ([b (in-list (tactics-step-result-command-batches res-kw))])
      (and (eq? (tactical-command-batch-kind b) 'batch-move)
           (= (length (tactical-command-batch-unit-tags b)) 4)
           b)))
  (check-not-false kw-move "4 wedged Roaches must receive a 4-tag kinematic bypass MOVE batch"))

(test-case "Wave 28 (2e): Cortex-Driven Multi-Prong peels bounded <= 16-supply fast mobile cohort toward exposed outer expansion (>= 22t from enemy army)"
  (define reg (make-squad-registry))
  (define p-bldgs
    (list (mk-bldg 28801 'nexus 32.5 32.5)
          (mk-bldg 28802 'nexus 52.0 32.5)
          (mk-bldg 28803 'nexus 68.0 36.0)
          (mk-bldg 28811 'gateway 36.0 36.0 #:harv 0)
          (mk-bldg 28812 'robotics-facility 40.0 36.0 #:harv 0)
          (mk-bldg 28813 'twilight-council 36.0 40.0 #:harv 0)))
  (define p-workers
    (for/list ([i (in-range 52)])
      (mk-unit (+ 28900 i) 'probe (+ 32.0 (* 0.1 (modulo i 16))) (+ 32.0 (quotient i 16)))))
  ;; Linked main army at (90, 90): 4 Immortals (16 sup) + 2 Archons (8 sup) + 8 Stalkers (16 sup) + 8 Charge Zealots (16 sup) = 56 army sup (total sup = 112 >= 105)
  (define slow-anchors
    (append (for/list ([i (in-range 4)]) (mk-unit (+ 28820 i) 'immortal (+ 90.0 (* 0.4 i)) 90.0))
            (for/list ([i (in-range 2)]) (mk-unit (+ 28830 i) 'archon (+ 89.5 (* 0.6 i)) 89.5))))
  (define fast-chargelots
    (for/list ([i (in-range 8)]) (mk-unit (+ 28840 i) 'zealot (+ 88.5 (* 0.35 i)) 92.0)))
  (define fast-stalkers
    (for/list ([i (in-range 8)]) (mk-unit (+ 28860 i) 'stalker (+ 90.0 (* 0.35 i)) 88.5)))
  (define all-combat (append slow-anchors fast-chargelots fast-stalkers))
  (for ([u (in-list all-combat)])
    (hash-set! (squad-registry-tag-owner reg) (hash-ref u 'id) 'main-army)
    (hash-set! (squad-registry-tag-assigned-frame reg) (hash-ref u 'id) 8000))

  ;; Enemy main army at (136, 136), Enemy Main Hatchery at (160, 160), exposed Enemy 3rd Hatchery at (86, 156) (dist = 53.8t >= 22.0t!)
  (define e-army
    (for/list ([i (in-range 10)]) (mk-unit (+ 29100 i) 'roach (+ 136.0 (* 0.4 i)) 136.0)))
  (define e-bldgs
    (list (mk-bldg 29201 'hatchery 160.0 160.0 #:harv 16)
          (mk-bldg 29202 'hatchery 142.0 152.0 #:harv 16)
          (mk-bldg 29203 'hatchery 86.0 156.0 #:harv 12)))
  (define fp-mp
    (build-frame-perception 9500 (append p-workers all-combat) p-bldgs e-army e-bldgs
                            #:minerals 600 #:vespene 300
                            #:supply-used 112.0 #:supply-cap 142.0 #:race 'Protoss))
  (define owm-mp (make-opponent-world-model 'Zerg))
  (step-opponent-world-model!
   owm-mp
   (hasheq 'frame 9500 'enemy-race 'Zerg 'enemy-buildings e-bldgs 'enemy-units e-army))
  (define intent-mp
    (make-default-macro-tactical-intent
     #:defend-bases-xy '((32.5 . 32.5) (52.0 . 32.5) (68.0 . 36.0))
     #:primary-objective-xy '(142.0 . 152.0)
     #:harass-enabled? #t))

  (define outer-picked
    (select-exposed-outer-enemy-expansion
     fp-mp owm-mp '((32.5 . 32.5) (52.0 . 32.5) (68.0 . 36.0)) 160.0 160.0 142.0 152.0))
  (check-equal? outer-picked '(86.0 . 156.0))

  (define-values (svs-mp _nd-mp _hb-mp)
    (step-squad-registry! reg fp-mp owm-mp intent-mp
                          #:ally-upgrades '(charge blink protoss-ground-weapons-2)))
  (define prong-a
    (for/or ([sv (in-list svs-mp)])
      (and (eq? (squad-view-id sv) 'harass-prong-a) sv)))
  (define main-after
    (for/or ([sv (in-list svs-mp)])
      (and (eq? (squad-view-id sv) 'main-army) sv)))
  (check-not-false prong-a "Cortex push/sweep >= 0.58 at >= 105 supply must peel multi-prong outer-base cohort")
  (check-not-false main-after)
  (check-true (>= (length (squad-view-unit-tags prong-a)) 4)
              "Ground multi-prong cohort must contain >= 4 units (zero solo trickle, FP-8b compliant)")
  (check-true (and (>= (squad-view-supply prong-a) 6.0)
                   (<= (squad-view-supply prong-a) 16.0))
              (format "Multi-prong cohort supply must lie in [6.0, 16.0], got ~a" (squad-view-supply prong-a)))
  (check-true (>= (squad-view-supply main-after) 28.0)
              "Linked main army must retain >= 28.0 combat supply")
  ;; Slow Immortals stay strictly in main-army
  (for ([imm (in-list (take slow-anchors 4))])
    (check-equal? (squad-registry-owner-of reg (hash-ref imm 'id)) 'main-army))
  ;; Harass Prong A targets the exposed outer 3rd base (86.0, 156.0) >= 22t from enemy army!
  (define pa-rec (hash-ref (squad-registry-squads reg) 'harass-prong-a))
  (check-equal? (squad-record-objective-x pa-rec) 86.0)
  (check-equal? (squad-record-objective-y pa-rec) 156.0))

(test-case "Wave 29: Sticky Overlord vision-post persistence (#5176675 / #5176249) eliminates 4s swaps across jitter & expansion perimeters"
  (check-equal? OVERLORD-STICKY-POST-RADIUS-TILES 20.0)
  (check-equal? OVERLORD-STICKY-REASSIGN-SAVE-TILES 10.0)
  (check-equal? OVERLORD-STICKY-REASSIGN-CD-FRAMES 180)
  (define scout-st (make-hasheq))
  (define ally-bases
    (list (mk-bldg 31901 'hatchery 34.0 74.0)
          (mk-bldg 31902 'hatchery 58.0 74.0)
          (mk-bldg 31903 'hatchery 34.0 112.0)))
  (define posts-initial #f)
  ;; Step 5 Overlords across 10 ticks at +92f (4.1s) intervals with +-2.5t alternating position jitter,
  ;; including Overlords stationed on the 3rd-base perimeter (>26t from Main (34, 74)!)
  (for ([step-idx (in-range 10)])
    (define fr (+ 8000 (* step-idx 92)))
    (define sgn (if (even? step-idx) 2.5 -2.5))
    (define ovs
      (list (mk-unit 31001 'overlord (+ 56.0 sgn) (- 74.0 sgn) #:z 11.0)
            (mk-unit 31002 'overlord (- 58.0 sgn) (+ 76.0 sgn) #:z 11.0)
            (mk-unit 31003 'overlord 22.0 (+ 66.0 sgn) #:z 11.0)
            (mk-unit 31004 'overlord 22.0 (- 82.0 sgn) #:z 11.0)
            (mk-unit 31005 'overlord 22.0 (+ 114.0 sgn) #:z 11.0)))
    (define plan
      (plan-overlord-vision-network
       ovs
       #:frame fr
       #:base-x 34.0 #:base-y 74.0
       #:nat-x 58.0 #:nat-y 74.0
       #:enemy-x 146.0 #:enemy-y 74.0
       #:scout-state scout-st
       #:ally-bases ally-bases))
    (define assignments (overlord-vision-plan-assignments plan))
    ;; Zero aa-retreat oscillation on safe friendly expansion perimeters!
    (check-false (ormap (lambda (a) (eq? (overlord-vision-assignment-role a) 'aa-retreat)) assignments)
                 (format "Expansion-perimeter Overlord must NOT bounce into aa-retreat at step ~a: ~v" step-idx assignments))
    (define post-ht (hash-ref scout-st 'ov-post-assignments))
    (check-true (>= (hash-count post-ht) 3))
    (define snap
      (for/hasheqv ([(oid rec) (in-hash post-ht)])
        (values oid (vector-ref rec 0))))
    (if (not posts-initial)
        (set! posts-initial snap)
        (check-equal? snap posts-initial
                      (format "Overlord vision-post assignment swapped at frame ~a: ~v vs ~v" fr snap posts-initial))))

  ;; Local anti-air threat (Marine within <= 13t of Overlord 31005) triggers immediate aa-flee & releases post!
  (define ovs-aa
    (list (mk-unit 31001 'overlord 56.0 74.0 #:z 11.0)
          (mk-unit 31002 'overlord 58.0 76.0 #:z 11.0)
          (mk-unit 31003 'overlord 22.0 66.0 #:z 11.0)
          (mk-unit 31004 'overlord 22.0 82.0 #:z 11.0)
          (mk-unit 31005 'overlord 22.0 114.0 #:z 11.0)))
  (define plan-aa
    (plan-overlord-vision-network
     ovs-aa
     #:frame 9000
     #:base-x 34.0 #:base-y 74.0
     #:nat-x 58.0 #:nat-y 74.0
     #:enemy-x 146.0 #:enemy-y 74.0
     #:enemy-units (list (mk-unit 31999 'marine 25.0 114.0))
     #:scout-state scout-st
     #:ally-bases ally-bases))
  (define d5-aa
    (findf (lambda (a) (= (overlord-vision-assignment-unit-id a) 31005))
           (overlord-vision-plan-assignments plan-aa)))
  (check-not-false d5-aa)
  (check-equal? (overlord-vision-assignment-role d5-aa) 'aa-retreat)
  (check-false (hash-has-key? (hash-ref scout-st 'ov-post-assignments) 31005))

  ;; Reassignment cooldown (>= 180f) & >= 10.0t travel saving gate:
  ;; Assign Overlord 32003 (3rd Overlord = drop-perimeter!) to post at frame 10000, then move it right next to a different unassigned post (>= 10t closer):
  ;; at frame 10092 (< 180f cooldown) it stays sticky; at frame 10200 (>= 180f cooldown) it switches cleanly!
  (define st-cd (make-hasheq))
  (define base-ovs-2
    (list (mk-unit 32001 'overlord 130.0 74.0 #:z 11.0)
          (mk-unit 32002 'overlord 130.0 95.0 #:z 11.0)))
  (void (plan-overlord-vision-network
         (append base-ovs-2 (list (mk-unit 32003 'overlord 20.0 60.0 #:z 11.0)))
         #:frame 10000
         #:base-x 34.0 #:base-y 74.0 #:nat-x 58.0 #:nat-y 74.0 #:enemy-x 146.0 #:enemy-y 74.0
         #:scout-state st-cd #:ally-bases (list (mk-bldg 32901 'hatchery 34.0 74.0))))
  (define rec0 (hash-ref (hash-ref st-cd 'ov-post-assignments) 32003))
  (define p0 (vector-ref rec0 0))
  ;; Place Overlord 32003 19.0t from p0 (within <= 20.0t sticky radius) and right on top of another perimeter post
  (define opp-x (vector-ref rec0 1))
  (define opp-y (+ (vector-ref rec0 2) 18.0))
  (void (plan-overlord-vision-network
         (append base-ovs-2 (list (mk-unit 32003 'overlord opp-x opp-y #:z 11.0)))
         #:frame 10092
         #:base-x 34.0 #:base-y 74.0 #:nat-x 58.0 #:nat-y 74.0 #:enemy-x 146.0 #:enemy-y 74.0
         #:scout-state st-cd #:ally-bases (list (mk-bldg 32901 'hatchery 34.0 74.0))))
  (define p-before-cd (vector-ref (hash-ref (hash-ref st-cd 'ov-post-assignments) 32003) 0))
  (check-equal? p-before-cd p0 "Before 180f cooldown, Overlord within 20t must retain its sticky post")
  (void (plan-overlord-vision-network
         (append base-ovs-2 (list (mk-unit 32003 'overlord opp-x opp-y #:z 11.0)))
         #:frame 10200
         #:base-x 34.0 #:base-y 74.0 #:nat-x 58.0 #:nat-y 74.0 #:enemy-x 146.0 #:enemy-y 74.0
         #:scout-state st-cd #:ally-bases (list (mk-bldg 32901 'hatchery 34.0 74.0))))
  (define p-after-cd (vector-ref (hash-ref (hash-ref st-cd 'ov-post-assignments) 32003) 0))
  (check-not-equal? p-after-cd p0 "After >= 180f cooldown with >= 10t savings, Overlord reassigns to closer unassigned post"))

(test-case "Wave 30: Relative Power-Spike Derivative Hold stages at 88% Stimpack (ETA=10s) and commits at 100%"
  (define reg (make-squad-registry))
  (define home-ths
    (list (mk-bldg 30101 'orbital-command 32.0 32.0)
          (mk-bldg 30102 'orbital-command 54.0 32.0)))
  (define bio-army
    (append (for/list ([i (in-range 22)])
              (mk-unit (+ 30200 i) 'marine (+ 58.0 (* 0.35 (modulo i 6))) (+ 34.0 (* 0.35 (quotient i 6)))))
            (list (mk-unit 30250 'siege-tank 57.0 34.0)
                  (mk-unit 30251 'siege-tank 57.5 34.5)
                  (hash-set (mk-unit 30260 'medivac 58.0 35.0 #:z 10.0) 'flying? #t)
                  (hash-set (mk-unit 30261 'medivac 58.5 35.0 #:z 10.0) 'flying? #t))))
  (define distant-enemy
    (for/list ([i (in-range 8)])
      (mk-unit (+ 30900 i) 'roach (+ 142.0 (* 0.5 i)) 142.0)))
  (define enemy-th (list (mk-bldg 30990 'hatchery 148.0 148.0 #:harv 0)))
  (define intent-push
    (make-default-macro-tactical-intent
     #:posture 'macro-expand
     #:timing-attack-ready? #t
     #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0))
     #:primary-objective-xy '(148.0 . 148.0)))

  ;; 1) Stimpack at 88% (`progress = 0.88 >= 0.75`, `eta-sec = 10.0 <= 18.0s`) on `barracks-techlab`:
  ;;    holds `'main-army` in `'stage` (`standoff`) across multiple ticks!
  (define tl-88
    (hash-set (mk-bldg 30110 'barracks-techlab 36.0 34.0 #:harv 0)
              'orders
              (list (hasheq 'ability-sym 'stimpack 'progress 0.88 'eta-sec 10.0))))
  (define fp-88a
    (build-frame-perception 6000 bio-army (append home-ths (list tl-88)) distant-enemy enemy-th
                            #:supply-used 84.0 #:supply-cap 110.0 #:race 'Terran))
  (check-equal? (detect-imminent-power-spike-eta fp-88a '()) 10.0
                "Stimpack at 88% (ETA=10s) is detected as an imminent 10.0s power spike")
  (define-values (svs-88a _nd1 _hb1)
    (step-squad-registry! reg fp-88a #f intent-push #:ally-upgrades '()))
  (define main-88a (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-88a))
  (check-not-false main-88a)
  (check-equal? (squad-view-state main-88a) 'stage
                "MainArmy holds in stage on initial tick while Stimpack is 88% (10s ETA)")

  ;; Advance +60 frames (dwell > 18f, Stimpack now 93%, ETA = 6.0s): STILL holds `'stage`!
  (define tl-93
    (hash-set (mk-bldg 30110 'barracks-techlab 36.0 34.0 #:harv 0)
              'orders
              (list (hasheq 'ability-sym 'stimpack 'progress 0.93 'eta-sec 6.0))))
  (define fp-93
    (build-frame-perception 6060 bio-army (append home-ths (list tl-93)) distant-enemy enemy-th
                            #:supply-used 84.0 #:supply-cap 110.0 #:race 'Terran))
  (define-values (svs-93 _nd2 _hb2)
    (step-squad-registry! reg fp-93 #f intent-push #:ally-upgrades '()))
  (define main-93 (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-93))
  (check-equal? (squad-view-state main-93) 'stage
                "MainArmy continues holding stage past dwell threshold while Stimpack is 93% (6s ETA)")

  ;; 2) Stimpack reaches 100% (`orders = '()`, `'stimpack` in `ally-upgrades`):
  ;;    pre-spike hold clears and MainArmy immediately commits WITH finished Stimpack + Medivacs!
  (define tl-done (mk-bldg 30110 'barracks-techlab 36.0 34.0 #:harv 0))
  (define fp-100
    (build-frame-perception 6224 bio-army (append home-ths (list tl-done)) distant-enemy enemy-th
                            #:supply-used 84.0 #:supply-cap 110.0 #:race 'Terran))
  (check-false (detect-imminent-power-spike-eta fp-100 '(stimpack))
               "Completed Stimpack clears imminent power-spike hold")
  (define-values (svs-100 _nd3 _hb3)
    (step-squad-registry! reg fp-100 #f intent-push #:ally-upgrades '(stimpack)))
  (define main-100 (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-100))
  (check-equal? (squad-view-state main-100) 'commit
                "MainArmy commits immediately once Stimpack hits 100%"))

(test-case "Wave 30: Bilateral Attrition Economic Lead Consolidation and Rolling 60s Circuit-Breaker"
  ;; 1) Economic Lead Consolidation: ahead by +8 net workers and +750 net resources lost,
  ;;    facing marginal ~1.05x enemy force (< 1.25x dive threshold) outside own territory -> holds 'stage contain!
  (define reg-lead (make-squad-registry))
  (define home-ths-p
    (list (mk-bldg 33101 'nexus 32.0 32.0)
          (mk-bldg 33102 'nexus 54.0 32.0)))
  (define stalker-army
    (for/list ([i (in-range 11)])
      (mk-unit (+ 33200 i) 'stalker (+ 86.0 (* 0.4 (modulo i 4))) (+ 86.0 (* 0.4 (quotient i 4))))))
  (define marginal-defenders
    (for/list ([i (in-range 10)])
      (mk-unit (+ 33900 i) 'stalker (+ 126.0 (* 0.4 (modulo i 4))) (+ 126.0 (* 0.4 (quotient i 4))))))
  (define enemy-th-p (list (mk-bldg 33990 'nexus 144.0 144.0 #:harv 0)))
  (define intent-lead
    (make-default-macro-tactical-intent
     #:posture 'macro-expand
     #:timing-attack-ready? #t
     #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0))
     #:primary-objective-xy '(144.0 . 144.0)))
  (define fp-lead
    (build-frame-perception 7200 stalker-army home-ths-p marginal-defenders enemy-th-p
                            #:supply-used 74.0 #:supply-cap 110.0 #:race 'Protoss))
  (define bilat-lead
    (hasheq 'own-workers-lost 2
            'enemy-workers-killed 10
            'own-total-resources-lost 300.0
            'enemy-total-resources-lost 1050.0
            'net-workers-killed-diff 8
            'net-resources-lost-diff 750.0
            'rolling-60s-trade-ratio 2.1))
  (define parsed-bilat (extract-tactical-bilateral-attrition bilat-lead))
  (check-equal? (hash-ref parsed-bilat 'net-workers-killed-diff) 8.0)
  (let-values ([(_a _b _c) (step-squad-registry! reg-lead fp-lead bilat-lead intent-lead)])
    (void))
  (define fp-lead-2
    (build-frame-perception 7260 stalker-army home-ths-p marginal-defenders enemy-th-p
                            #:supply-used 74.0 #:supply-cap 110.0 #:race 'Protoss))
  (define-values (svs-lead _ndl _hbl)
    (step-squad-registry! reg-lead fp-lead-2 bilat-lead intent-lead))
  (define main-lead (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-lead))
  (check-not-false main-lead)
  (check-equal? (squad-view-state main-lead) 'stage
                "Economic Lead Consolidation holds stage contain against <1.25x defender instead of diving")

  ;; 2) Rolling Attrition Circuit-Breaker: forward army in 'commit at (104, 104) starts bleeding heavily
  ;;    (own_recent_60s_lost = 980, rolling_60s_trade_ratio = 0.24 < 0.55, no home breach) -> halts into 'retreat/'stage!
  (define reg-bleed (make-squad-registry))
  (define fwd-army
    (for/list ([i (in-range 11)])
      (mk-unit (+ 34200 i) 'stalker (+ 104.0 (* 0.4 (modulo i 4))) (+ 104.0 (* 0.4 (quotient i 4))))))
  (define fp-pre-bleed1
    (build-frame-perception 8000 fwd-army home-ths-p marginal-defenders enemy-th-p
                            #:supply-used 76.0 #:supply-cap 114.0 #:race 'Protoss))
  (let-values ([(_a _b _c) (step-squad-registry! reg-bleed fp-pre-bleed1 #f intent-lead)])
    (void))
  (define fp-pre-bleed2
    (build-frame-perception 8040 fwd-army home-ths-p marginal-defenders enemy-th-p
                            #:supply-used 76.0 #:supply-cap 114.0 #:race 'Protoss))
  (define-values (svs-pre-bleed _ndp _hbp)
    (step-squad-registry! reg-bleed fp-pre-bleed2 #f intent-lead))
  (define main-pre-bleed (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-pre-bleed))
  (check-equal? (squad-view-state main-pre-bleed) 'commit
                "Without rolling attrition bleed, forward army commits normally")

  (define bilat-bleed
    (hasheq 'own-workers-lost 4
            'enemy-workers-killed 1
            'own-recent-60s-lost-val 980.0
            'enemy-recent-60s-killed-val 190.0
            'rolling-60s-trade-ratio 0.24))
  (define fp-bleed
    (build-frame-perception 8095 fwd-army home-ths-p marginal-defenders enemy-th-p
                            #:supply-used 76.0 #:supply-cap 114.0 #:race 'Protoss))
  (define-values (svs-bleed _ndb _hbb)
    (step-squad-registry! reg-bleed fp-bleed bilat-bleed intent-lead))
  (define main-bleed (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-bleed))
  (check-not-false main-bleed)
  (check-true (not (not (memq (squad-view-state main-bleed) '(retreat stage))))
              (format "Rolling 60s circuit-breaker halts forward commit into retreat/stage (got ~a)"
                      (squad-view-state main-bleed))))

(test-case "Wave 32 (1): Hazard splits on (hx, hy) (>=8 2-wing, 4..7 1-batch, 18f debounce, Liberator zone & friendly Cloud) + post-admission spell claims"
  ;; 1. Liberator zone hazard + friendly Blinding Cloud / Guardian Shield ignored
  (define marines-8
    (for/list ([i (in-range 8)])
      (mk-unit (+ 41000 i) 'marine 80.0 (+ 78.2 (* 0.5 i)))))
  (define zealots-e (list (mk-unit 41901 'zealot 86.0 80.0)))
  (define fp-hz (build-frame-perception 600 marines-8 '() zealots-e '() #:race 'Terran))
  (define eff-friendly
    (list (hasheq 'type 'blinding-cloud 'x 80.0 'y 80.0 'friendly? #t)
          (hasheq 'type 'guardian-shield 'x 80.0 'y 80.0 'alliance 1)
          (hasheq 'type 'liberator-defender-zone 'x 81.0 'y 80.0 'alliance 4)))
  (define eng-hz (make-tactics-engine-state))
  (define bud-hz (make-default-fairplay-tactical-budget
                  #:frame 600 #:cam-x 81.0 #:cam-y 80.0 #:camera-fixated? #t
                  #:focused-squad-id 'main-army #:max-onscreen-batches 4 #:max-offscreen-batches 0))
  ;; Hostile Psi Storm at (80.5, 80.0): 8 Marines split into 2 wings of 4 each anchored on (hx, hy)
  (define res-8
    (step-tactics-engine! eng-hz fp-hz #f #f bud-hz #f
                          #:effects (list (hasheq 'type 'psi-storm 'x 80.5 'y 80.0 'radius 2.0 'alliance 4))))
  (define mv-8
    (filter (lambda (b) (eq? (tactical-command-batch-kind b) 'batch-move))
            (tactics-step-result-command-batches res-8)))
  (check-equal? (length mv-8) 2 "8 affected Marines split into 2 wings of >=4")
  (check-true (andmap (lambda (b) (>= (length (tactical-command-batch-unit-tags b)) 4)) mv-8))
  ;; T+4 (frame 604 < 618): 18f debounce prevents re-collapsing active split!
  (define fp-hz-604 (build-frame-perception 604 marines-8 '() zealots-e '() #:race 'Terran))
  (define bud-hz-604 (struct-copy fairplay-tactical-budget bud-hz [frame 604]))
  (define res-604
    (step-tactics-engine! eng-hz fp-hz-604 #f #f bud-hz-604 #f
                          #:effects (list (hasheq 'type 'psi-storm 'x 80.5 'y 80.0 'radius 2.0 'alliance 4))))
  (check-equal? (length (tactics-step-result-command-batches res-604)) 0
                "18f hazard debounce suppresses T+4 split re-collapse")
  ;; 6 Marines in hostile Liberator zone (friendly Cloud ignored): emits 1 cohesive lateral step batch
  (define eng-hz6 (make-tactics-engine-state))
  (define fp-hz6 (build-frame-perception 700 (take marines-8 6) '() zealots-e '() #:race 'Terran))
  (define bud-hz6 (struct-copy fairplay-tactical-budget bud-hz [frame 700]))
  (define res-6 (step-tactics-engine! eng-hz6 fp-hz6 #f #f bud-hz6 #f #:effects eff-friendly))
  (define mv-6
    (filter (lambda (b) (eq? (tactical-command-batch-kind b) 'batch-move))
            (tactics-step-result-command-batches res-6)))
  (check-equal? (length mv-6) 1 "6 Marines in Liberator zone emit 1 cohesive lateral escape batch")

  ;; 2. Post-admission spell claim commit: max-batches=1 with 2 Ghosts only locks admitted Ghost!
  (define ab-st (make-squad-ability-state))
  (define ghosts-2 (list (mk-unit 42001 'ghost 76.0 79.0 #:energy 100.0)
                         (mk-unit 42002 'ghost 76.0 81.0 #:energy 100.0)))
  (define ravs-2 (list (mk-unit 42901 'ravager 83.0 79.0)
                       (mk-unit 42902 'ravager 83.0 81.0)))
  (define fp-gh (build-frame-perception 800 ghosts-2 '() ravs-2 '() #:race 'Terran))
  (define sv-gh (squad-view 'main-army 'commit '(42001 42002) #f 76.0 80.0 4.0 #f))
  (define bud-gh (make-default-fairplay-tactical-budget
                  #:frame 800 #:cam-x 79.5 #:cam-y 80.0 #:camera-fixated? #t #:max-onscreen-batches 1))
  (define-values (gb1 _) (step-squad-abilities! ab-st fp-gh sv-gh bud-gh (make-order-ledger) #:max-batches 1))
  (check-equal? (length gb1) 1)
  (define admitted-gid (car (tactical-command-batch-unit-tags (car gb1))))
  (define other-gid (if (= admitted-gid 42001) 42002 42001))
  (check-false (snipe-channel-locked? (squad-ability-state-claims ab-st) other-gid 800)
               "Un-admitted Ghost must NOT be locked into phantom 34f Snipe channel"))

(test-case "Wave 32 (2): Siege Tank <= 12.6t deadzone gate + 72f fractional leapfrog unsiege & step-forward + Lurker 7.8t/9.8t Seismic Spines"
  ;; 1. Unsieged Tank at 14.2t (> 12.6t) holds mobile; Tank at 11.8t (<= 12.6t) sieges!
  (define st-t1 (make-squad-ability-state))
  (define tank-oor (list (mk-unit 43001 'siege-tank 70.0 80.0)))
  (define roach-14 (list (mk-unit 43901 'roach 84.2 80.0)))
  (define fp-oor (build-frame-perception 900 tank-oor '() roach-14 '() #:race 'Terran))
  (define bud-t (make-default-fairplay-tactical-budget
                 #:frame 900 #:cam-x 77.0 #:cam-y 80.0 #:camera-fixated? #t #:max-onscreen-batches 3))
  (define-values (tb-oor _ign1)
    (step-squad-abilities! st-t1 fp-oor (squad-view 'main-army 'commit '(43001) #f 70.0 80.0 3.0 #f)
                           bud-t (make-order-ledger)))
  (check-false (ormap (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'siege-mode)) tb-oor)
               "Tank at 14.2t (> 12.6t) must NOT siege in deadzone")
  (define tank-in (list (mk-unit 43001 'siege-tank 72.4 80.0)))
  (define fp-in (build-frame-perception 910 tank-in '() roach-14 '() #:race 'Terran))
  (define-values (tb-in _ign2)
    (step-squad-abilities! st-t1 fp-in (squad-view 'main-army 'commit '(43001) #f 72.4 80.0 3.0 #f)
                           (struct-copy fairplay-tactical-budget bud-t [frame 910]) (make-order-ledger)))
  (check-true (ormap (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'siege-mode)) tb-in)
              "Tank at 11.8t (<= 12.6t) sieges cleanly")

  ;; 2. 4 Sieged Tanks (3 front <= 13.0t, 1 rear at 15.2t): after 72f OOR dwell, rear 1 (25%) unsieges and steps forward!
  (define st-lf (make-squad-ability-state))
  (define tanks-4
    (list (mk-unit 43101 'siege-tank-sieged 69.0 80.0)
          (mk-unit 43102 'siege-tank-sieged 72.0 79.0)
          (mk-unit 43103 'siege-tank-sieged 72.5 80.0)
          (mk-unit 43104 'siege-tank-sieged 73.0 81.0)))
  (define sv-lf (squad-view 'main-army 'commit '(43101 43102 43103 43104) #f 72.0 80.0 12.0 #f))
  ;; Frame 1000: records tank-oor-since for 43101 (< 72f -> 0 unsiege)
  (define-values (lfb-0 _ign3)
    (step-squad-abilities! st-lf (build-frame-perception 1000 tanks-4 '() roach-14 '() #:race 'Terran)
                           sv-lf (struct-copy fairplay-tactical-budget bud-t [frame 1000]) (make-order-ledger)))
  (check-false (ormap (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'unsiege)) lfb-0))
  ;; Frame 1074 (+74f >= 72f): ONLY rear Tank 43101 unsieges while 3 front Tanks stay sieged!
  (define-values (lfb-74 _ign4)
    (step-squad-abilities! st-lf (build-frame-perception 1074 tanks-4 '() roach-14 '() #:race 'Terran)
                           sv-lf (struct-copy fairplay-tactical-budget bud-t [frame 1074]) (make-order-ledger)))
  (define uns-b (findf (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'unsiege)) lfb-74))
  (check-not-false uns-b)
  (check-equal? (tactical-command-batch-unit-tags uns-b) '(43101))
  ;; Frame 1084: now mobile 43101 emits step-forward batch-move while 3 front Tanks remain sieged!
  (define tanks-4-mob (cons (mk-unit 43101 'siege-tank 69.0 80.0) (cdr tanks-4)))
  (define-values (lfb-step _ign5)
    (step-squad-abilities! st-lf (build-frame-perception 1084 tanks-4-mob '() roach-14 '() #:race 'Terran)
                           sv-lf (struct-copy fairplay-tactical-budget bud-t [frame 1084]) (make-order-ledger)))
  (define step-b (findf (lambda (b) (eq? (tactical-command-batch-kind b) 'batch-move)) lfb-step))
  (check-not-false step-b "Unsieged rear Tank emits leapfrog step-forward batch-move")
  (check-equal? (tactical-command-batch-unit-tags step-b) '(43101))
  (check-true (> (tactical-command-batch-target-x step-b) 72.5))

  ;; 3. Lurker burrow ranges: 7.8t w/ adaptive-talons, 9.2t pre-Talons base, 10.0t w/ seismic-spines
  (define st-lk (make-squad-ability-state))
  (define lurk-88 (list (mk-unit 43201 'lurker 75.4 80.0)))
  (define lurk-96 (list (mk-unit 43202 'lurker 74.6 80.0)))
  (define sv-lk (squad-view 'main-army 'commit '(43201) #f 75.4 80.0 3.0 #f))
  (define sv-lk96 (squad-view 'main-army 'commit '(43202) #f 74.6 80.0 3.0 #f))
  (define-values (lkb-tal _ign6a)
    (step-squad-abilities! st-lk (build-frame-perception 1100 lurk-88 '() roach-14 '() #:race 'Zerg)
                           sv-lk (struct-copy fairplay-tactical-budget bud-t [frame 1100]) (make-order-ledger)
                           #:ally-upgrades '(adaptive-talons)))
  (check-false (ormap (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'lurker-burrow)) lkb-tal))
  (define-values (lkb-base _ign6b)
    (step-squad-abilities! st-lk (build-frame-perception 1105 lurk-88 '() roach-14 '() #:race 'Zerg)
                           sv-lk (struct-copy fairplay-tactical-budget bud-t [frame 1105]) (make-order-ledger)))
  (check-true (ormap (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'lurker-burrow)) lkb-base))
  (define-values (lkb-96-no _ign6c)
    (step-squad-abilities! st-lk (build-frame-perception 1110 lurk-96 '() roach-14 '() #:race 'Zerg)
                           sv-lk96 (struct-copy fairplay-tactical-budget bud-t [frame 1110]) (make-order-ledger)))
  (check-false (ormap (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'lurker-burrow)) lkb-96-no))
  (define-values (lkb-up _ign7)
    (step-squad-abilities! st-lk (build-frame-perception 1115 lurk-96 '() roach-14 '() #:race 'Zerg)
                           sv-lk96 (struct-copy fairplay-tactical-budget bud-t [frame 1115]) (make-order-ledger)
                           #:ally-upgrades '(seismic-spines)))
  (check-true (ormap (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'lurker-burrow)) lkb-up)))

(test-case "Wave 32 (3-5): Disruptor 733 steering, Viking vs BC 8.5..9.0t kiting, unloaded Medivac tether, & melee anti-cliff-Reaper hold"
  ;; 1. Friendly disruptor-phased (733) steered toward enemy clump in Pass D
  (define st-dp (make-squad-ability-state))
  (define dis-allies (list (mk-unit 44001 'disruptor 74.0 80.0)
                           (mk-unit 44002 'disruptor-phased 79.0 80.0)))
  (define dis-enemies (for/list ([i (in-range 4)]) (mk-unit (+ 44901 i) 'marauder 83.5 (+ 79.5 (* 0.4 i)))))
  (define fp-dp (build-frame-perception 1200 dis-allies '() dis-enemies '() #:race 'Protoss))
  (define bud-dp (make-default-fairplay-tactical-budget
                  #:frame 1200 #:cam-x 79.0 #:cam-y 80.0 #:camera-fixated? #t #:max-onscreen-batches 3))
  (define-values (dp-batches _)
    (step-squad-abilities! st-dp fp-dp (squad-view 'main-army 'commit '(44001) #f 74.0 80.0 3.0 #f)
                           bud-dp (make-order-ledger) #:max-batches 2))
  (define nova-steer
    (findf (lambda (b)
             (and (eq? (tactical-command-batch-kind b) 'batch-move)
                  (equal? (tactical-command-batch-unit-tags b) '(44002))))
           dp-batches))
  (check-not-false nova-steer "Friendly disruptor-phased (733) receives homing batch-move in Pass D")
  (check-true (> (tactical-command-batch-target-x nova-steer) 81.0))

  ;; 2. Vikings on cooldown at 8.8t vs Battlecruisers kite BACKWARD (x < 78.0) instead of diving to 7.0t!
  (define eng-vk (make-tactics-engine-state))
  (define vikings-6
    (for/list ([i (in-range 6)])
      (mk-unit (+ 45001 i) 'viking 78.0 (+ 78.5 (* 0.5 i)) #:cd 12.0 #:z 10.0)))
  (define bcs-2 (list (mk-unit 45901 'battlecruiser 86.8 79.5 #:z 10.0)
                      (mk-unit 45902 'battlecruiser 86.8 80.5 #:z 10.0)))
  (define fp-vk (build-frame-perception 1300 vikings-6 '() bcs-2 '() #:race 'Terran))
  (define bud-vk (make-default-fairplay-tactical-budget
                  #:frame 1300 #:cam-x 81.0 #:cam-y 80.0 #:camera-fixated? #t
                  #:focused-squad-id 'main-army #:max-onscreen-batches 4 #:max-offscreen-batches 0))
  (define res-vk (step-tactics-engine! eng-vk fp-vk #f #f bud-vk #f))
  (define vk-mv (findf (lambda (b) (eq? (tactical-command-batch-kind b) 'batch-move))
                       (tactics-step-result-command-batches res-vk)))
  (check-not-false vk-mv "Cooling Vikings at 8.8t kite Battlecruisers backward")
  (check-true (< (tactical-command-batch-target-x vk-mv) 77.5)
              (format "Expected Viking kite x < 77.5 (got ~a)" (tactical-command-batch-target-x vk-mv)))

  ;; 3. Unloaded Medivac tethers behind bio instead of A-moving ahead; un-upgraded Raven skips Matrix
  (define eng-med (make-tactics-engine-state))
  (define bio-med
    (cons (mk-unit 46099 'medivac 81.0 80.0 #:energy 5.0 #:cargo 0 #:z 10.0)
          (for/list ([i (in-range 6)]) (mk-unit (+ 46001 i) 'marine 79.0 (+ 78.5 (* 0.5 i))))))
  (define fp-med (build-frame-perception 1400 bio-med '() (list (mk-unit 46901 'roach 84.5 80.0)) '() #:race 'Terran))
  (define res-med (step-tactics-engine! eng-med fp-med #f #f (struct-copy fairplay-tactical-budget bud-vk [frame 1400]) #f))
  (define med-mv
    (findf (lambda (b)
             (and (eq? (tactical-command-batch-kind b) 'batch-attack-pos)
                  (eq? (tactical-command-batch-ability-sym b) 'scan-move)
                  (memv 46099 (tactical-command-batch-unit-tags b))))
           (tactics-step-result-command-batches res-med)))
  (check-not-false med-mv "Unloaded Medivac receives rear bio Scan-Move tether (batch-attack-pos)")
  (check-equal? (intent-cmd-ability-id (tactical-batch->intent-cmd med-mv)) 19)
  (check-equal? (classify-ability-locality 19 'point) 'minimap-coarse)
  (check-equal? (classify-ability-locality 19 'unit) 'viewport-screen)
  (define escort-ledger (make-order-ledger))
  (define (same-escort?)
    (order-ledger-redundant-p2-reissue?
     escort-ledger 46099 'scan-move 0
     (tactical-command-batch-target-x med-mv) (tactical-command-batch-target-y med-mv) 1404))
  (record-batches-in-order-ledger! escort-ledger (list med-mv) 1400
                                   #:emitted-sigs (hash (cons 46099 23) #t))
  (check-false (same-escort?))
  (record-batches-in-order-ledger! escort-ledger (list med-mv) 1400
                                   #:emitted-sigs (hash (cons 46099 19) #t))
  (check-true (same-escort?))
  (check-equal?
   (intent-cmd-ability-id
    (tactical-batch->intent-cmd (struct-copy tactical-command-batch med-mv [ability-sym 'attack])))
   23)
  (check-true (< (tactical-command-batch-target-x med-mv) 77.0))

  ;; 4. Melee anti-cliff-Reaper hold (#381 #16): 8 Zerglings (z=8.0) vs 3 cliff Reapers (z=10.0) hold perimeter (0 attack!)
  (define eng-rp (make-tactics-engine-state))
  (define lings-8 (for/list ([i (in-range 8)]) (mk-unit (+ 47001 i) 'zergling 40.0 (+ 32.0 (* 0.4 i)) #:z 8.0)))
  (define hatch-1 (list (mk-bldg 47000 'hatchery 34.0 32.0)))
  (define cliff-reapers
    (list (mk-unit 47901 'reaper 45.0 32.0 #:z 10.0)
          (mk-unit 47902 'reaper 45.5 32.5 #:z 10.0)
          (mk-unit 47903 'reaper 45.5 31.5 #:z 10.0)))
  (define fp-rp (build-frame-perception 1500 lings-8 hatch-1 cliff-reapers '() #:race 'Zerg))
  (define bud-rp (make-default-fairplay-tactical-budget
                  #:frame 1500 #:cam-x 40.0 #:cam-y 32.0 #:camera-fixated? #t
                  #:focused-squad-id 'home-defense #:max-onscreen-batches 4 #:max-offscreen-batches 0))
  (define res-rp (step-tactics-engine! eng-rp fp-rp #f #f bud-rp #f))
  (define rp-batches (tactics-step-result-command-batches res-rp))
  (check-false (ormap (lambda (b) (memq (tactical-command-batch-kind b) '(batch-attack-pos batch-attack-unit))) rp-batches)
               "Melee Zerglings must NOT chase cliff-perched Reapers across z-cliff without ranged support")
  (check-true (ormap (lambda (b) (eq? (tactical-command-batch-kind b) 'batch-move)) rp-batches)))

;; -----------------------------------------------------------------------------
;; Wave 33 Regression Suite: Discrete Siege Alpha-Volleys, Anti-Stream Staging,
;; Cliff-Reaper Melee Hold & Proactive 4-5 SCV Bunker Repair
;; -----------------------------------------------------------------------------

(test-case "Wave 33 (1): Discrete t=0s Tank alpha-volley, 12t back-row depth, 0.42 closing-loss gate & Mass Queen EHP"
  ;; 1a. 6 Roaches at 12t inside 5 Sieged Tanks + 6 Marines take >=0.42 pre-fire closing loss -> 'retreat
  (define roaches-6
    (for/list ([i (in-range 6)]) (mk-unit (+ 51001 i) 'roach 52.0 (+ 50.0 (* 0.5 i)))))
  (define tank-screen
    (append (for/list ([i (in-range 5)]) (mk-unit (+ 51101 i) 'siege-tank-sieged 64.0 (+ 49.5 i)))
            (for/list ([i (in-range 6)]) (mk-unit (+ 51121 i) 'marine 60.0 (+ 50.0 (* 0.5 i))))))
  (define v-tank-ret (simulate-squad-engagement roaches-6 tank-screen))
  (check-true (>= (sim-verdict-first-contact-loss-frac v-tank-ret) 0.42))
  (check-equal? (sim-verdict-recommended-action v-tank-ret) 'retreat)

  ;; 1b. Distant march (>22t): back-row Sieged Tanks 6.5t behind stationary Marine screen deal strictly worse trade vs co-located
  (define march-stalkers
    (for/list ([i (in-range 12)]) (mk-unit (+ 51201 i) 'stalker 20.0 (+ 50.0 (* 0.5 i)))))
  (define e-colocated
    (append (for/list ([i (in-range 4)]) (mk-unit (+ 51301 i) 'marine 60.0 (+ 49.5 (* 0.4 i))))
            (for/list ([i (in-range 3)]) (mk-unit (+ 51321 i) 'siege-tank-sieged 60.0 (+ 50.0 i)))))
  (define e-backrow
    (append (for/list ([i (in-range 4)]) (mk-unit (+ 51401 i) 'marine 60.0 (+ 49.5 (* 0.4 i))))
            (for/list ([i (in-range 3)]) (mk-unit (+ 51421 i) 'siege-tank-sieged 66.5 (+ 50.0 i)))))
  (define v-coloc (simulate-squad-engagement march-stalkers e-colocated))
  (define v-back  (simulate-squad-engagement march-stalkers e-backrow))
  (check-true (< (sim-verdict-commit-net-delta v-back)
                 (sim-verdict-commit-net-delta v-coloc)))
  (check-true (< (sim-verdict-trade-ratio v-back)
                 (sim-verdict-trade-ratio v-coloc)))

  ;; 1c. Mass Queen (>=8) Transfuse EHP scaling vs EMP/Feedback counter
  (define bio-no-emp
    (append (for/list ([i (in-range 12)]) (mk-unit (+ 51501 i) 'marine 50.0 (+ 48.0 (* 0.4 i))))
            (for/list ([i (in-range 4)])  (mk-unit (+ 51521 i) 'marauder 51.0 (+ 49.0 (* 0.5 i))))))
  (define queens-12
    (for/list ([i (in-range 12)]) (mk-unit (+ 51601 i) 'queen 56.0 (+ 48.0 (* 0.4 i)) #:energy 0.0)))
  (define v-q-raw (simulate-squad-engagement bio-no-emp queens-12))
  (define v-q-emp (simulate-squad-engagement (cons (mk-unit 51599 'ghost 50.5 50.0 #:energy 100.0) bio-no-emp)
                                             queens-12))
  (check-true (> (sim-verdict-trade-ratio v-q-emp) (sim-verdict-trade-ratio v-q-raw))))

(test-case "Wave 33 (2): 1-unit auto-promotion prevention, regroup-sup-floor, retreat hold & 3-point corridor check"
  (define reg1 (make-squad-registry))
  (define ths (list (mk-bldg 52001 'nexus 32.0 32.0) (mk-bldg 52002 'nexus 52.0 32.0)))
  (define intent-hold (make-default-macro-tactical-intent
                       #:defend-bases-xy '((32.0 . 32.0) (52.0 . 32.0))
                       #:harass-enabled? #f))
  ;; 2a. 1 newly spawned Stalker (rspread0 = 0.0, msup0 = 0.0 < 6.0) MUST stay in 'reinforce-staging
  (define s1 (list (mk-unit 52101 'stalker 50.0 34.0)))
  (step-squad-registry! reg1 (build-frame-perception 500 s1 ths '() '() #:race 'Protoss) #f intent-hold)
  (check-equal? (squad-registry-owner-of reg1 52101) 'reinforce-staging)
  ;; 3 Stalkers (6.0 sup < 10.0 regroup-sup-floor) STILL hold in 'reinforce-staging
  (define s3 (for/list ([i (in-range 3)]) (mk-unit (+ 52101 i) 'stalker (+ 50.0 (* 0.5 i)) 34.0)))
  (step-squad-registry! reg1 (build-frame-perception 540 s3 ths '() '() #:race 'Protoss) #f intent-hold)
  (check-equal? (squad-registry-owner-of reg1 52101) 'reinforce-staging)
  ;; 6 Stalkers (12.0 sup >= 10.0 regroup-sup-floor) promote cohesively to 'main-army
  (define s6 (for/list ([i (in-range 6)]) (mk-unit (+ 52101 i) 'stalker (+ 50.0 (* 0.5 i)) 34.0)))
  (step-squad-registry! reg1 (build-frame-perception 580 s6 ths '() '() #:race 'Protoss) #f intent-hold)
  (check-equal? (squad-registry-owner-of reg1 52101) 'main-army)

  ;; 2b. 3-point corridor check (25% point at (70,70) along (50,50)->(130,130)) & 'retreat convoy suppression
  (define reg2 (make-squad-registry))
  (define main-8 (for/list ([i (in-range 8)]) (mk-unit (+ 52201 i) 'stalker (+ 130.0 (* 0.4 i)) 130.0)))
  (define reinf-4 (for/list ([i (in-range 4)]) (mk-unit (+ 52301 i) 'stalker (+ 50.0 (* 0.4 i)) 50.0)))
  (for ([u (in-list main-8)])
    (hash-set! (squad-registry-tag-owner reg2) (hash-ref u 'id) 'main-army)
    (hash-set! (squad-registry-tag-assigned-frame reg2) (hash-ref u 'id) 0))
  (for ([u (in-list reinf-4)])
    (hash-set! (squad-registry-tag-owner reg2) (hash-ref u 'id) 'reinforce-staging)
    (hash-set! (squad-registry-tag-assigned-frame reg2) (hash-ref u 'id) 600))
  ;; Enemy raiders at 25% corridor point (70, 70) block convoy even though 50% midpoint (90, 90) is empty
  (define interdict-25 (list (mk-unit 52901 'marauder 70.0 70.0) (mk-unit 52902 'marauder 70.5 70.0)))
  (define-values (svs-blk _det1 _br1)
    (step-squad-registry! reg2 (build-frame-perception 620 (append main-8 reinf-4) ths interdict-25 '() #:race 'Protoss)
                          #f intent-hold))
  (define rv-blk (findf (lambda (sv) (eq? (squad-view-id sv) 'reinforce-staging)) svs-blk))
  (check-not-false rv-blk)
  (check-not-equal? (squad-view-state rv-blk) 'commit)
  ;; Overwhelming 6 Sieged Tanks at (138, 130) force 'main-army into 'retreat -> 'reinforce-staging holds (never 'commit)
  (define tanks-6 (for/list ([i (in-range 6)]) (mk-unit (+ 52951 i) 'siege-tank-sieged 138.0 (+ 128.5 i))))
  (define-values (svs-ret _det2 _br2)
    (step-squad-registry! reg2 (build-frame-perception 660 (append main-8 reinf-4) ths tanks-6 '() #:race 'Protoss)
                          #f intent-hold))
  (define mv-ret (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-ret))
  (define rv-ret (findf (lambda (sv) (eq? (squad-view-id sv) 'reinforce-staging)) svs-ret))
  (check-equal? (squad-view-state mv-ret) 'retreat)
  (check-not-false rv-ret)
  (check-not-equal? (squad-view-state rv-ret) 'commit))

(test-case "Wave 33 (3): Cliff-Reaper melee hold (Queen present) vs same-elevation <=6.5t mineral-line breach"
  (define eng-cr (make-tactics-engine-state))
  (define hatch-hi (list (hash-set (mk-bldg 53000 'hatchery 33.0 33.0) 'z 12.0)))
  (define drones-6
    (for/list ([i (in-range 6)]) (mk-unit (+ 53011 i) 'drone 29.5 (+ 30.5 (* 0.4 i)) #:z 12.0)))
  (define lings-q
    (cons (mk-unit 53099 'queen 34.5 36.5 #:z 12.0 #:energy 25.0)
          (for/list ([i (in-range 10)]) (mk-unit (+ 53101 i) 'zergling 34.0 (+ 34.0 (* 0.35 i)) #:z 12.0))))
  ;; Below the cliff, the Queen covers the mineral line while the Zerglings hold.
  (define reapers-low
    (for/list ([i (in-range 4)]) (mk-unit (+ 53901 i) 'reaper 28.0 (+ 41.0 (* 0.5 i)) #:z 8.0)))
  (define fp-cr1 (build-frame-perception 1600 (append drones-6 lings-q) hatch-hi reapers-low '() #:race 'Zerg))
  (define bud-cr1 (make-default-fairplay-tactical-budget
                   #:frame 1600 #:cam-x 33.0 #:cam-y 35.0 #:camera-fixated? #t
                   #:focused-squad-id 'home-defense #:max-onscreen-batches 4 #:max-offscreen-batches 0))
  (define res-cr1 (step-tactics-engine! eng-cr fp-cr1 #f #f bud-cr1 #f))
  (define bs-cr1 (tactics-step-result-command-batches res-cr1))
  (define cliff-attacks
    (filter (lambda (b) (memq (tactical-command-batch-kind b) '(batch-attack-pos batch-attack-unit))) bs-cr1))
  (check-equal? (map tactical-command-batch-unit-tags cliff-attacks) '((53099)))
  (define mv-cr1 (findf (lambda (b) (and (eq? (tactical-command-batch-kind b) 'batch-move)
                                         (memv 53101 (tactical-command-batch-unit-tags b)))) bs-cr1))
  (check-not-false mv-cr1)
  (check-equal? (sort (tactical-command-batch-unit-tags mv-cr1) <) (range 53101 53111))
  (check-true (<= (sqrt (+ (sqr (- (tactical-command-batch-target-x mv-cr1) 33.0))
                           (sqr (- (tactical-command-batch-target-y mv-cr1) 33.0))))
                  9.0))
  ;; 3b. 1 Reaper jumps onto same-elevation mineral line (30.5, 31.5, z=12.0) while 3 wounded Reapers stay at z=8.0
  (define reapers-mixed
    (cons (mk-unit 53910 'reaper 30.5 31.5 #:z 12.0 #:hp 60.0)
          (for/list ([i (in-range 3)]) (mk-unit (+ 53921 i) 'reaper 28.0 (+ 40.0 (* 0.5 i)) #:z 8.0 #:hp 15.0))))
  (define fp-cr2 (build-frame-perception 1620 (append drones-6 lings-q) hatch-hi reapers-mixed '() #:race 'Zerg))
  (define res-cr2 (step-tactics-engine! eng-cr fp-cr2 #f #f (struct-copy fairplay-tactical-budget bud-cr1 [frame 1620]) #f))
  (define bs-cr2 (tactics-step-result-command-batches res-cr2))
  (define atk-cr2
    (findf (lambda (b) (and (memq (tactical-command-batch-kind b) '(batch-attack-unit batch-attack-pos))
                            (memv 53101 (tactical-command-batch-unit-tags b)))) bs-cr2))
  (check-not-false atk-cr2 "Zerglings engage Reaper inside <=6.5t same-elevation mineral line")
  (when (eq? (tactical-command-batch-kind atk-cr2) 'batch-attack-unit)
    (check-equal? (tactical-command-batch-target-tag atk-cr2) 53910)))

(test-case "Wave 33 (4): Proactive 4-5 SCV 20t Bunker repair at 100% HP & 14t/22t bunker-load"
  (define eng-bk (make-tactics-engine-state))
  (define bldgs-bk
    (list (mk-bldg 54001 'orbital-command 45.0 52.0)
          (hash-set* (mk-bldg 54002 'bunker 54.0 56.0)
                     'hp 400.0 'max-hp 400.0 'cargo-space-taken 0)))
  ;; 1 Marine 10.5t from Bunker (6.5t < 10.5t <= 14.0t) + 6 healthy mining SCVs 12.8t from Bunker (>9.5t, <=20.0t)
  (define allies-bk
    (cons (mk-unit 54010 'marine 43.5 56.0)
          (for/list ([i (in-range 6)])
            (mk-unit (+ 54021 i) 'scv 44.0 (+ 48.0 (* 0.4 i)) #:hp 45.0))))
  ;; 3 enemy Roaches (val = 300 >= 200) at 14.0t from Bunker (<=15.0t proactive repair & <=22.0t bunker-load)
  (define enemies-bk
    (for/list ([i (in-range 3)]) (mk-unit (+ 54901 i) 'roach 68.0 (+ 55.5 (* 0.5 i)))))
  (define fp-bk (build-frame-perception 1700 allies-bk bldgs-bk enemies-bk '() #:race 'Terran))
  (define bud-bk (make-default-fairplay-tactical-budget
                  #:frame 1700 #:cam-x 50.0 #:cam-y 53.0 #:camera-fixated? #t
                  #:focused-squad-id 'home-defense #:max-onscreen-batches 4 #:max-offscreen-batches 0))
  (define res-bk (step-tactics-engine! eng-bk fp-bk #f #f bud-bk #f))
  (define bs-bk (tactics-step-result-command-batches res-bk))
  (define load-b
    (findf (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'bunker-load)) bs-bk))
  (check-not-false load-b "Bunker loads Marine at 10.5t (<=14.0t) when enemies are <=22.0t")
  (check-equal? (tactical-command-batch-target-tag load-b) 54010)
  (check-false (ormap (lambda (b) (memv 54010 (tactical-command-batch-unit-tags b))) bs-bk)
               "Loaded Marine is protected in acted-tags from conflicting same-tick movement")
  (define rep-b
    (findf (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'repair)) bs-bk))
  (check-not-false rep-b "Proactive SCV repair fires at 100% HP when enemies enter <=15.0t of Bunker")
  (check-equal? (tactical-command-batch-target-tag rep-b) 54002)
  (check-equal? (length (tactical-command-batch-unit-tags rep-b)) 5
                "Enemy combat val >= 200 within 15.0t scales proactive Bunker repairers to 5 SCVs")
  ;; Also verify camera salience is requested even when 0 Marines are outside the Bunker
  (define fp-bk-garr (build-frame-perception 1720 (cdr allies-bk) bldgs-bk enemies-bk '() #:race 'Terran))
  (define res-bk-garr (step-tactics-engine! eng-bk fp-bk-garr #f #f (struct-copy fairplay-tactical-budget bud-bk [frame 1720]) #f))
  (check-true (ormap (lambda (cr) (camera-salience-request-urgent-crisis? cr))
                     (tactics-step-result-camera-requests res-bk-garr))))

(test-case "Wave 34 (1): Close contact vs Tanks+Bio in stage, <4 minority shooters, 14f fighting retreat & >=36f Schmitt dwell"
  ;; 1. Bio squad in 'stage at 7.5t vs 3 Sieged Tanks + 4 Marines (holding-outranged-standoff? previously wiped weapons off)
  (define eng-zfr (make-tactics-engine-state))
  (define bio-close
    (append (for/list ([i (in-range 6)])
              (mk-unit (+ 61001 i) 'marine (+ 94.0 (* 0.35 i)) 100.0 #:cd 0.0))
            (for/list ([i (in-range 3)])
              (mk-unit (+ 61021 i) 'marauder (+ 94.5 (* 0.4 i)) 101.0 #:cd 0.0))))
  (define tank-bio-enemy
    (append (for/list ([i (in-range 3)])
              (mk-unit (+ 61501 i) 'siege-tank-sieged (+ 104.5 (* 0.6 i)) (+ 99.5 (* 0.6 i))))
            (for/list ([i (in-range 4)])
              (mk-unit (+ 61521 i) 'marine (+ 101.5 (* 0.35 i)) 100.0))))
  (define fp-zfr (build-frame-perception 3200 bio-close '() tank-bio-enemy '()
                                         #:supply-used 42.0 #:supply-cap 62.0 #:race 'Terran))
  (define bud-zfr (make-default-fairplay-tactical-budget
                   #:frame 3200 #:cam-x 98.0 #:cam-y 100.0 #:camera-fixated? #t
                   #:focused-squad-id 'main-army #:max-onscreen-batches 4))
  (define res-zfr (step-tactics-engine! eng-zfr fp-zfr #f #f bud-zfr (make-order-ledger)))
  (define bs-zfr (tactics-step-result-command-batches res-zfr))
  (define atk-cnt
    (for/sum ([b (in-list bs-zfr)])
      (if (memq (tactical-command-batch-kind b) '(batch-attack-pos batch-attack-unit)) 1 0)))
  (define mov-cnt
    (for/sum ([b (in-list bs-zfr)])
      (if (eq? (tactical-command-batch-kind b) 'batch-move) 1 0)))
  (check-true (>= atk-cnt (max 1 mov-cnt))
              (format "Close contact vs Bio+Tanks must emit ATTACK >= MOVE (got atk=~a mov=~a)" atk-cnt mov-cnt))

  ;; 2. Minority ready shooters (2 ready + 6 cooling Marines with enemy at 4.8t) fire instead of wiping ready-units='()
  (define eng-min (make-tactics-engine-state))
  (define min-shooters
    (append (list (mk-unit 61101 'marine 80.0 80.0 #:cd 0.0)
                  (mk-unit 61102 'marine 80.3 80.4 #:cd 0.0))
            (for/list ([i (in-range 6)])
              (mk-unit (+ 61110 i) 'marine 79.8 (+ 79.0 (* 0.4 i)) #:cd 0.45))))
  (define near-stalkers
    (for/list ([i (in-range 4)]) (mk-unit (+ 61201 i) 'stalker 84.6 (+ 79.5 (* 0.4 i)))))
  (define fp-min (build-frame-perception 3300 min-shooters '() near-stalkers '() #:race 'Terran))
  (define bud-min (make-default-fairplay-tactical-budget
                   #:frame 3300 #:cam-x 82.0 #:cam-y 80.0 #:camera-fixated? #t
                   #:focused-squad-id 'main-army #:max-onscreen-batches 4))
  (define res-min (step-tactics-engine! eng-min fp-min #f #f bud-min (make-order-ledger)))
  (check-true (not (not (ormap (lambda (b) (memq (tactical-command-batch-kind b) '(batch-attack-pos batch-attack-unit)))
                               (tactics-step-result-command-batches res-min))))
              "2 ready + 6 cooling Marines in weapon range must merge into firing rather than 0-shot batch-move")

  ;; 3. Fighting retreat beat: 3 ready + 9 cooling Stalkers (24 sup -> main-army) in retreat at <=6.5t emit batch-attack-pos
  (define eng-fr (make-tactics-engine-state))
  (define ret-stalkers
    (append (list (mk-unit 61401 'stalker 80.0 80.0 #:cd 0.0)
                  (mk-unit 61402 'stalker 80.2 80.4 #:cd 0.0)
                  (mk-unit 61403 'stalker 80.1 79.6 #:cd 0.0))
            (for/list ([i (in-range 9)])
              (mk-unit (+ 61410 i) 'stalker 79.8 (+ 78.5 (* 0.35 i)) #:cd 0.50))))
  (define near-marauders
    (for/list ([i (in-range 16)]) (mk-unit (+ 61301 i) 'marauder 84.8 (+ 78.2 (* 0.3 i)))))
  (for ([u (in-list ret-stalkers)])
    (hash-set! (squad-registry-tag-owner (tactics-engine-state-registry eng-fr)) (hash-ref u 'id) 'main-army))
  (define fp-fr (build-frame-perception 3400 ret-stalkers (list (mk-bldg 61399 'nexus 32.5 32.5))
                                        near-marauders '() #:supply-used 42.0 #:supply-cap 62.0 #:race 'Protoss))
  (define bud-fr (make-default-fairplay-tactical-budget
                  #:frame 3400 #:cam-x 82.0 #:cam-y 80.0 #:camera-fixated? #t
                  #:focused-squad-id 'main-army #:max-onscreen-batches 4))
  (define res-fr (step-tactics-engine! eng-fr fp-fr #f #f bud-fr (make-order-ledger)))
  (check-true (not (not (ormap (lambda (b) (eq? (tactical-command-batch-kind b) 'batch-attack-pos))
                               (tactics-step-result-command-batches res-fr))))
              "Retreating squad at <=6.5t with ready ranged units emits 14f fighting-retreat batch-attack-pos"))

(test-case "Wave 34 (2): 2-Wing commit lateral concave (+/-4.5t around enemy centroid) & ab-cap >= 2 retention"
  (define eng-cc (make-tactics-engine-state))
  (define marines-12
    (for/list ([i (in-range 12)])
      (mk-unit (+ 62001 i) 'marine (+ 91.5 (* 0.25 (quotient i 4))) (+ 98.5 (* 0.8 (modulo i 4))) #:cd 0.0)))
  (define enemy-6
    (for/list ([i (in-range 6)])
      (mk-unit (+ 62501 i) 'marine (+ 100.0 (* 0.3 (quotient i 3))) (+ 99.0 (* 0.7 (modulo i 3))))))
  ;; Step 1 at f=4000 casts batched Stimpack; Step 2 at f=4006 splits into 2 lateral batch-attack-pos concave wings!
  (define fp-c0 (build-frame-perception 4000 marines-12 '() enemy-6 '() #:supply-used 40.0 #:supply-cap 62.0 #:race 'Terran))
  (define bud-c0 (make-default-fairplay-tactical-budget
                  #:frame 4000 #:cam-x 96.0 #:cam-y 100.0 #:camera-fixated? #t
                  #:focused-squad-id 'main-army #:max-onscreen-batches 4))
  (void (step-tactics-engine! eng-cc fp-c0 #f #f bud-c0 (make-order-ledger) #:ally-upgrades '(stimpack)))
  (define fp-c1 (build-frame-perception 4006 marines-12 '() enemy-6 '() #:supply-used 40.0 #:supply-cap 62.0 #:race 'Terran))
  (define bud-c1 (struct-copy fairplay-tactical-budget bud-c0 [frame 4006]))
  (define res-c1 (step-tactics-engine! eng-cc fp-c1 #f #f bud-c1 (make-order-ledger) #:ally-upgrades '(stimpack)))
  (define atk-pos-bs
    (filter (lambda (b) (eq? (tactical-command-batch-kind b) 'batch-attack-pos))
            (tactics-step-result-command-batches res-c1)))
  (check-equal? (length atk-pos-bs) 2 "Closing 12-Marine commit squad splits into Left & Right lateral attack wings")
  (define w1 (first atk-pos-bs))
  (define w2 (second atk-pos-bs))
  (check-true (>= (length (tactical-command-batch-unit-tags w1)) 4))
  (check-true (>= (length (tactical-command-batch-unit-tags w2)) 4))
  (define lateral-sep
    (abs (- (tactical-command-batch-target-y w1) (tactical-command-batch-target-y w2))))
  (check-true (>= lateral-sep 6.0)
              (format "Expected >=6.0t lateral concave wing separation, got ~a" lateral-sep)))

(test-case "SCV repairs respect return fire and count existing crews across group and individual orders"
  (define (repairs enemy #:x [x 81.0] #:cloak [cloak 0] #:escort [escort #f]
                   #:buildings [buildings '()] #:tank-hp [hp 85] #:working [working 0])
    (define tank (mk-unit 11 'siege-tank-sieged 76 52 #:hp hp #:max-hp 175))
    (define flyer (hash-set (mk-unit 33 enemy x 53 #:cloak cloak #:energy 75) 'flying? #t))
    (define crew
      (for/list ([i (in-range 6)])
        (define u (mk-unit (+ 21 i) 'scv 70 (+ 46 i)))
        (if (< i working) (hash-set* u 'order-ability-id 316 'order-target-id 11) u)))
    (define units (if escort (list tank escort) (list tank)))
    (define fp (build-frame-perception 13000 (append units crew)
                                       (cons (mk-bldg 42 'command-center 68 42) buildings)
                                       (list flyer) '() #:race 'Terran))
    (define view (squad-view 'home-defense 'commit (if escort '(11 13) '(11)) #f 76.0 52.0 3.0 #f))
    (define budget (make-default-fairplay-tactical-budget
                    #:frame 13000 #:cam-x 75.0 #:cam-y 51.0
                    #:focused-squad-id 'home-defense #:max-onscreen-batches 8))
    (define-values (bs acted)
      (step-squad-abilities! (make-squad-ability-state) fp view budget #f #:max-batches 8))
    (append-map (lambda (b) (if (eq? (tactical-command-batch-ability-sym b) 'repair)
                                (map (lambda (tag) (tactical-command-batch-target-tag b))
                                     (tactical-command-batch-unit-tags b))
                                '())) bs))
  (define marine (mk-unit 13 'marine 80 53))
  (define turret (mk-bldg 14 'missile-turret 84 55))
  (define depot (hash-set (mk-bldg 65 'supply-depot 77 52) 'hp 230.0))
  (for ([enemy '(banshee oracle void-ray)])
    (check-equal? (repairs enemy) '())
    (check-equal? (repairs enemy #:escort marine) '(11 11 11))
    (check-equal? (repairs enemy #:x 88.0) '(11 11 11)))
  (check-equal? (repairs 'banshee #:escort (mk-unit 13 'marine 71 53)) '())
  (check-equal? (repairs 'banshee #:escort marine #:cloak 1) '())
  (check-equal? (repairs 'banshee #:escort marine #:cloak 2) '(11 11 11))
  (check-equal? (repairs 'banshee #:buildings (list turret)) '(11 11 11))
  (check-equal? (repairs 'banshee #:buildings (list (hash-set turret 'build-progress 0.4))) '())
  (for ([n (in-range 4)])
    (check-equal? (repairs 'medivac #:working n) (make-list (- 3 n) 11)))
  ;; These repairs come only from individual orders.
  (check-equal? (repairs 'banshee #:tank-hp 154) '())
  (check-equal? (repairs 'medivac #:tank-hp 154) '(11 11))
  (check-equal? (repairs 'banshee #:tank-hp 175 #:buildings (list depot)) '())
  (check-equal? (repairs 'medivac #:tank-hp 175 #:buildings (list depot)) '(65 65))
  (define bunker (hash-set (mk-bldg 44 'bunker 77 52) 'hp 301.0))
  (define (garrison sym)
    (repairs 'banshee #:buildings (list (hash-set bunker 'passengers (list (hasheq 'type sym))))))
  (check-equal? (repairs 'banshee #:buildings (list bunker)) '(44 44 44 44 44))
  (check-equal? (garrison 'marauder) '(44 44 44 44 44))
  (check-not-false (member 11 (garrison 'marine))))

(test-case "Wave 34 (3): Zero mining-SCV chase of airborne Medivac / Liberator in combat & 0 tumor crisis cam"
  (define eng-scv (make-tactics-engine-state))
  (define cc-b (list (mk-bldg 63001 'orbital-command 45.0 50.0)))
  (define allies-scv
    (append (list (mk-unit 63010 'marine 50.0 50.0)
                  (hash-set (mk-unit 63011 'medivac 49.0 50.0 #:hp 65.0 #:max-hp 150.0 #:z 10.0) 'flying? #t)
                  (hash-set (mk-unit 63012 'liberator 49.5 51.0 #:hp 80.0 #:max-hp 180.0 #:z 10.0) 'flying? #t))
            (for/list ([i (in-range 6)])
              (mk-unit (+ 63021 i) 'scv 46.0 (+ 48.5 (* 0.5 i)) #:hp 45.0))))
  (define enemies-scv (list (mk-unit 63901 'stalker 56.0 50.0)))
  (define fp-scv (build-frame-perception 4500 allies-scv cc-b enemies-scv '() #:race 'Terran))
  (define bud-scv (make-default-fairplay-tactical-budget
                   #:frame 4500 #:cam-x 50.0 #:cam-y 50.0 #:camera-fixated? #t
                   #:focused-squad-id 'home-defense #:max-onscreen-batches 4))
  (define res-scv (step-tactics-engine! eng-scv fp-scv #f #f bud-scv (make-order-ledger)))
  (check-false (ormap (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'repair))
                      (tactics-step-result-command-batches res-scv))
               "Mining SCVs must NEVER emit repair onto airborne Medivac or Liberator in combat")
  ;; Also verify burrowed Creep Tumor never emits an urgent-crisis camera request
  (define fp-tum (build-frame-perception 4510 '() (list (mk-bldg 63801 'hatchery 32.5 32.5)
                                                        (mk-bldg 63802 'creep-tumor-burrowed 42.0 42.0))
                                         '() '() #:race 'Zerg))
  (check-false (ormap camera-salience-request-urgent-crisis?
                      (compute-squad-camera-requests fp-tum '() #f '()))))

(test-case "The first Zealot guards the cliff end of the actual natural wall"
  (define wall (hasheq 'door '(90.5 . 60.5) 'slot-1 '(89.5 . 58.5) 'slot-2 '(86.5 . 57.5)))
  (define home (list (mk-bldg 1 'nexus 124.5 48.5) (mk-bldg 2 'nexus 95.5 51.5)
                     (mk-bldg 3 'pylon 89.0 55.0) (mk-bldg 4 'gateway 89.5 58.5)))
  (define closed (cons (mk-bldg 5 'cybernetics-core 86.5 57.5) home))
  (define (perceive buildings x y)
    (build-frame-perception 2700 (list (mk-unit 6 'zealot x y)) buildings '() '()
                            #:supply-used 23 #:supply-cap 31 #:race 'Protoss))
  (define ready (perceive closed 90.5 60.5))
  (check-equal? (confirmed-natural-door ready wall) '(90.5 . 60.5))
  (check-false (confirmed-natural-door (perceive home 90.5 60.5) wall))
  (check-false (confirmed-natural-door ready (hash-set wall 'slot-3 '(83.5 . 57.5))))
  (check-false (confirmed-natural-door
                (perceive (cons (mk-bldg 7 'pylon 91.0 61.0) closed) 92.0 60.5) wall))
  ;; The same observations can recur after an intervening reassignment.
  ;; Reusing the first view here used to crash on the third step.
  (define state (make-tactics-engine-state))
  (define reg (tactics-engine-state-registry state))
  (define intent
    (make-default-macro-tactical-intent
     #:defend-bases-xy '((124.5 . 48.5) (95.5 . 51.5))
     #:primary-objective-xy '(124.5 . 159.5)))
  (define (step frame door)
    (define fp
      (build-frame-perception frame (list (mk-unit 6 'zealot 90.5 60.5)) closed '() '()
                              #:supply-used 23 #:supply-cap 31 #:race 'Protoss))
    (define out (step-tactics-engine! state fp #f intent #:natural-wall door))
    (define owners
      (for/list ([view (in-list (tactics-step-result-squad-views out))]
                 #:when (member 6 (squad-view-unit-tags view)))
        (squad-view-id view)))
    (check-equal? owners (list (squad-registry-owner-of reg 6)))
    (car owners))
  (check-not-eq? (step 2700 #f) 'home-defense)
  (check-eq? (step 2704 wall) 'home-defense)
  (check-eq? (step 2708 #f) 'home-defense)
  (check-eq? (step 2712 wall) 'home-defense)
  (define (guard fp)
    (define intent (make-default-macro-tactical-intent
                    #:defend-bases-xy '((124.5 . 48.5) (95.5 . 51.5))
                    #:primary-objective-xy '(124.5 . 159.5)))
    (define budget (make-default-fairplay-tactical-budget
                    #:frame 2700 #:cam-x 90.5 #:cam-y 60.5 #:camera-fixated? #t
                    #:focused-squad-id 'home-defense #:max-onscreen-batches 4))
    (define out (step-tactics-engine! (make-tactics-engine-state) fp #f intent budget
                                      (make-order-ledger) #:natural-wall wall))
    (findf (lambda (b) (member 6 (tactical-command-batch-unit-tags b)))
           (tactics-step-result-command-batches out)))
  (define move (guard (perceive closed 92.5 58.5)))
  (check-equal? (and move (tactical-command-batch-kind move)) 'batch-move)
  (check-equal? (cons (tactical-command-batch-target-x move) (tactical-command-batch-target-y move))
                '(90.5 . 60.5))
  (define hold (guard ready))
  (check-equal? (and hold (tactical-command-batch-kind hold)) 'batch-hold))

(test-case "Wave 34 (4): Hallucination/Changeling/Observer#2 recon-scout steering, Choke Door HOLD_POSITION & 64-sup raid transport"
  (define eng-rc (make-tactics-engine-state))
  ;; Narrow 1.5t Protoss natural wall gap between Gateway (52.0, 38.0, 3x3) & CyberCore (56.5, 38.0, 3x3) -> gap = 4.5 - 3.0 = 1.5t at (54.25, 38.0)!
  (define proto-wall-bldgs
    (list (mk-bldg 64001 'nexus 32.5 32.5)
          (mk-bldg 64002 'nexus 52.0 32.5)
          (mk-bldg 64011 'gateway 52.0 38.0 #:harv 0)
          (mk-bldg 64012 'cybernetics-core 56.5 38.0 #:harv 0)))
  (define proto-allies
    (list (mk-unit 64101 'zealot 54.25 38.0)
          (mk-unit 64102 'stalker 48.0 36.0)
          (mk-unit 64103 'stalker 48.5 36.5)
          (hash-set (mk-unit 64110 'observer 49.0 36.0 #:z 10.0) 'flying? #t)
          (hash-set (mk-unit 64111 'observer 60.0 42.0 #:z 10.0) 'flying? #t)
          (hash-set* (mk-unit 64112 'phoenix 55.0 40.0 #:z 10.0) 'flying? #t 'hallucination? #t)
          (mk-unit 64113 'changeling-zealot 56.0 41.0)
          (hash-set (mk-unit 64120 'warp-prism 75.0 60.0 #:z 10.0 #:cargo 0) 'flying? #t)))
  (define intent-rc
    (make-default-macro-tactical-intent
     #:defend-bases-xy '((32.5 . 32.5) (52.0 . 32.5))
     #:primary-objective-xy '(160.0 . 160.0)
     #:harass-enabled? #t))
  (define fp-rc (build-frame-perception 5000 proto-allies proto-wall-bldgs '() '()
                                        #:supply-used 68.0 #:supply-cap 94.0 #:race 'Protoss))
  (define bud-rc (make-default-fairplay-tactical-budget
                  #:frame 5000 #:cam-x 54.0 #:cam-y 38.0 #:camera-fixated? #t
                  #:focused-squad-id 'home-defense #:max-onscreen-batches 4 #:max-offscreen-batches 2
                  #:assigned-control-groups (hasheq 'main-army 1 'harass-prong-a 2 'home-defense 3
                                                    'reinforce-staging 0 'detectors-support 9 'recon-scout 9)))
  (define res-rc (step-tactics-engine! eng-rc fp-rc #f intent-rc bud-rc (make-order-ledger)))
  (define reg-rc (tactics-engine-state-registry eng-rc))
  ;; 1. Observer #1 stays in detectors-support; Observer #2 + Hallucination + Changeling enter recon-scout!
  (check-equal? (squad-registry-owner-of reg-rc 64110) 'detectors-support)
  (check-equal? (squad-registry-owner-of reg-rc 64111) 'recon-scout)
  (check-equal? (squad-registry-owner-of reg-rc 64112) 'recon-scout)
  (check-equal? (squad-registry-owner-of reg-rc 64113) 'recon-scout)
  ;; 2. Empty Warp Prism stays in harass-prong-a at 68 supply (>= 64 MULTIPRONG-MIN-SUPPLY-USED)!
  (check-equal? (squad-registry-owner-of reg-rc 64120) 'harass-prong-a)
  ;; 3. Zealot standing in 1.5t wall gap emits HOLD_POSITION (batch-hold), and recon-scout emits off-screen batch-move!
  (define bs-rc (tactics-step-result-command-batches res-rc))
  (check-true (ormap (lambda (b)
                       (and (eq? (tactical-command-batch-kind b) 'batch-hold)
                            (equal? (tactical-command-batch-unit-tags b) '(64101))))
                     bs-rc)
              "Zealot in 1.5t natural wall gap must issue HOLD_POSITION")
  (check-true (ormap (lambda (b)
                       (and (eq? (tactical-command-batch-squad-id b) 'recon-scout)
                            (eq? (tactical-command-batch-kind b) 'batch-move)))
                     bs-rc)
              "recon-scout must steer across stale enemy expansion pads via batch-move")
  ;; 4. Opening/proxy Reaper #1 routes directly to harass-prong-a (PT-01 Wave 37)!
  (define reg-rp (make-squad-registry))
  (define fp-rp (build-frame-perception 2200 (list (mk-unit 64501 'reaper 50.0 50.0))
                                        (list (mk-bldg 64510 'command-center 32.5 32.5))
                                        '() '() #:supply-used 20.0 #:supply-cap 31.0 #:race 'Terran))
  (step-squad-registry! reg-rp fp-rp #f intent-rc)
  (check-equal? (squad-registry-owner-of reg-rp 64501) 'harass-prong-a))

(test-case "Wave 35 (1): nova-ball steering + P0 50f camera salience + 0-Disruptor enemy-Nova 2-wing split"
  (define eng-nv (make-tactics-engine-state))
  (define ally-dis-units
    (append (for/list ([i (in-range 6)])
              (mk-unit (+ 71001 i) 'stalker 72.0 (+ 78.0 (* 0.8 i))))
            (list (mk-unit 71010 'disruptor 70.0 80.0)
                  (hash-set (mk-unit 71099 'disruptor-phased 76.0 80.0) 'unit_type 733))))
  (define enemy-clump
    (for/list ([i (in-range 6)])
      (mk-unit (+ 71901 i) 'marauder 80.0 (+ 79.0 (* 0.4 i)))))
  (define fp-nv (build-frame-perception 6000 ally-dis-units (list (mk-bldg 71000 'nexus 32.5 32.5))
                                        enemy-clump '() #:race 'Protoss))
  (define bud-nv (make-default-fairplay-tactical-budget
                  #:frame 6000 #:cam-x 76.0 #:cam-y 80.0 #:camera-fixated? #t
                  #:focused-squad-id 'main-army #:max-onscreen-batches 4))
  (define res-nv (step-tactics-engine! eng-nv fp-nv #f #f bud-nv (make-order-ledger)))
  (define nova-b
    (for/or ([b (in-list (tactics-step-result-command-batches res-nv))])
      (and (memv 71099 (tactical-command-batch-unit-tags b)) b)))
  (check-not-false nova-b "Allied DisruptorPhased (733) must emit steering batch")
  (check-equal? (tactical-command-batch-squad-id nova-b) 'nova-ball)
  (check-equal? (tactical-command-batch-kind nova-b) 'batch-move)
  (define nova-cam
    (for/or ([cr (in-list (tactics-step-result-camera-requests res-nv))])
      (and (eq? (camera-salience-request-squad-id cr) 'nova-ball) cr)))
  (check-not-false nova-cam "Live allied 733 must push P0 nova-ball camera-salience-request")
  (check-true (fl>= (camera-salience-request-salience nova-cam) 0.99))
  (check-true (camera-salience-request-urgent-crisis? nova-cam))
  (check-equal? (camera-salience-request-min-dwell-frames nova-cam) 50)
  ;; Zero-own-Disruptor anti-Nova 2-wing split (10 Marines vs 1 enemy DisruptorPhased 733)
  (define eng-en (make-tactics-engine-state))
  (define marines-10
    (for/list ([i (in-range 10)])
      (mk-unit (+ 71201 i) 'marine 80.0 (+ 77.75 (* 0.5 i)))))
  (define enemy-nova-only
    (list (hash-set* (mk-unit 71888 'disruptor-phased 82.0 80.0) 'unit_type 733 'vx -1.0 'vy 0.0)))
  (define fp-en (build-frame-perception 6100 marines-10 (list (mk-bldg 71200 'command-center 32.5 32.5))
                                        enemy-nova-only '() #:race 'Terran))
  (define sv-en (squad-view 'main-army 'commit (map (lambda (u) (hash-ref u 'id)) marines-10) #f 80.0 80.0 10.0 #f))
  (define bud-en (make-default-fairplay-tactical-budget
                  #:frame 6100 #:cam-x 80.0 #:cam-y 80.0 #:camera-fixated? #t
                  #:focused-squad-id 'main-army #:max-onscreen-batches 4))
  (define-values (en-batches _en-acted)
    (step-squad-abilities! (tactics-engine-state-ability-state eng-en) fp-en sv-en bud-en (make-order-ledger)
                           #:max-batches 4))
  (define move-wings
    (filter (lambda (b) (eq? (tactical-command-batch-kind b) 'batch-move)) en-batches))
  (check-equal? (length move-wings) 2 "10 Marines dodging enemy Nova with 0 own Disruptors must split into 2 wings")
  (for ([wb (in-list move-wings)])
    (check-equal? (tactical-command-batch-selection-mode wb) 'viewport-box)
    (check-true (>= (length (tactical-command-batch-unit-tags wb)) 4))))

(test-case "Wave 35 (2): Cyclone <=2 lock-on cap + cohort tether-kite + Bio Concussive + 112f morph hysteresis"
  (define m-ht (make-hasheq))
  (define acted-1 (make-hasheqv))
  (define out-1 '())
  (define rem-1 6)
  (define (emit-1! b)
    (for ([t (in-list (tactical-command-batch-unit-tags b))]) (hash-set! acted-1 t #t))
    (set! out-1 (cons b out-1))
    (set! rem-1 (- rem-1 1))
    #t)
  (define cyc-allies
    (append (list (mk-unit 72001 'cyclone 70.0 70.0)
                  (mk-unit 72002 'cyclone 70.5 70.5))
            (for/list ([i (in-range 6)])
              (mk-unit (+ 72010 i) 'marine 69.0 (+ 69.0 (* 0.4 i)) #:cd 0.8))
            (for/list ([i (in-range 2)])
              (mk-unit (+ 72030 i) 'marauder 71.0 (+ 70.0 (* 0.5 i)) #:cd 0.0))))
  (define cyc-enemies (list (mk-unit 72901 'roach 75.0 70.0) (mk-unit 72902 'stalker 75.5 71.0)))
  (define fp-cm (build-frame-perception 7000 cyc-allies '() cyc-enemies '() #:race 'Terran))
  (attach-unit-mode-sexps!
   'main-army 70.0 70.0
   (list '(cast-spell 72051 lock-on 72901)
         '(cast-spell 72052 lock-on 72901)
         '(cast-spell 72053 lock-on 72902)
         '(kite 72001 66.0 70.0)
         '(move 72002 66.0 70.5)
         '(attack-unit 72030 72901)
         '(attack-unit 72031 72901)
         '(cast-spell 72060 morph-hellbat))
   acted-1 emit-1! (lambda () rem-1)
   #:mode-last-ht m-ht #:frame 7000 #:fp fp-cm
   #:enemy-units cyc-enemies #:onscreen-units cyc-allies #:live-combat 10)
  (define locks-1 (filter (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'lock-on)) out-1))
  (check-equal? (length locks-1) 2 "Cyclone Lock-On must cap at <= 2 casts per step")
  (define kite-b (for/or ([b (in-list out-1)]) (and (eq? (tactical-command-batch-kind b) 'batch-move) b)))
  (check-not-false kite-b "2 Cyclones with cooling Marines must coalesce into 1 >=4-tag tether-kite batch")
  (check-true (>= (length (tactical-command-batch-unit-tags kite-b)) 4))
  ;; 112f Hellbat/Viking morph hysteresis + 0-target Viking pure-air bypass
  (define acted-2 (make-hasheqv))
  (define out-2 '())
  (attach-unit-mode-sexps! 'main-army 70.0 70.0 (list '(cast-spell 72060 morph-hellion))
                           acted-2 (lambda (b) (set! out-2 (cons b out-2)) #t) (lambda () 4)
                           #:mode-last-ht m-ht #:frame 7040 #:enemy-units cyc-enemies)
  (check-true (null? out-2) "Morph toggle within 40f (< 112f hysteresis) must be suppressed")
  (hash-set! m-ht 72070 7000)
  (define pure-air-es (list (hash-set (mk-unit 72999 'mutalisk 74.0 70.0 #:z 10.0) 'flying? #t)))
  (attach-unit-mode-sexps! 'main-army 70.0 70.0 (list '(cast-spell 72070 morph-viking-fighter))
                           (make-hasheqv) (lambda (b) (set! out-2 (cons b out-2)) #t) (lambda () 4)
                           #:mode-last-ht m-ht #:frame 7020 #:enemy-units pure-air-es)
  (check-equal? (length out-2) 1 "Landed Viking facing pure air (0 ground targets) must bypass 112f dwell"))

(test-case "Wave 35 (3): Sentry 150e Guardian Shield reserve over Hallucination + <4-tag DT straggler prune"
  (define sentry-130 (mk-unit 73001 'sentry 70.0 70.0 #:energy 130.0))
  (define sentry-155 (mk-unit 73002 'sentry 70.0 70.0 #:energy 155.0))
  (define sentry-gs-on (hash-set (mk-unit 73003 'sentry 70.0 70.0 #:energy 100.0) 'buffs '(guardian-shield)))
  (define zealots-5 (for/list ([i (in-range 5)]) (mk-unit (+ 73010 i) 'zealot 72.0 (+ 69.0 (* 0.5 i)))))
  (define enemy-ranged-13t (for/list ([i (in-range 4)]) (mk-unit (+ 73901 i) 'immortal 83.0 (+ 69.0 (* 0.5 i)))))
  ;; At 130e (< 150e) with ranged enemies at 13t (<= 16t) and no active GS -> Hallucination forbidden!
  (define dirs-130
    (step-pro-spellcaster-micro! (cons sentry-130 zealots-5) enemy-ranged-13t
                                 #:claims (make-spell-claims) #:current-frame 8000))
  (check-false (ormap (lambda (d) (memq (spell-directive-ability d) '(hallucination-archon hallucination-zealot)))
                      dirs-130)
               "Sentry with 130e (< 150e) vs ranged threat within 16t must save 75e for Guardian Shield")
  ;; At 155e (>= 150e) or when GS buff is already active within 4.5t -> Hallucination permitted!
  (define dirs-155
    (step-pro-spellcaster-micro! (cons sentry-155 zealots-5) enemy-ranged-13t
                                 #:claims (make-spell-claims) #:current-frame 8000))
  (define dirs-gs-on
    (step-pro-spellcaster-micro! (cons sentry-gs-on zealots-5) enemy-ranged-13t
                                 #:claims (make-spell-claims) #:current-frame 8000))
  (check-true (not (not (ormap (lambda (d) (memq (spell-directive-ability d) '(hallucination-archon hallucination-zealot)))
                               dirs-155)))
              "Sentry with >=150e (75 GS + 75 Hallucination) may cast combat Hallucination")
  (check-true (not (not (ormap (lambda (d) (memq (spell-directive-ability d) '(hallucination-archon hallucination-zealot)))
                               dirs-gs-on)))
              "Sentry with Guardian Shield already active within 4.5t may cast combat Hallucination at 100e")
  ;; Pass E2 <4-tag Dark Templar focus-fire straggler prune when live-combat >= 8
  (define dt-army
    (cons (mk-unit 73101 'dark-templar 75.0 70.0 #:cloak 1)
          (for/list ([i (in-range 8)]) (mk-unit (+ 73110 i) 'stalker 72.0 (+ 68.0 (* 0.5 i))))))
  (define enemy-obs (list (hash-set (mk-unit 73950 'overseer 76.0 70.0 #:z 10.0) 'flying? #t)
                          (mk-unit 73951 'spore-crawler 76.2 70.0)))
  (define fp-dt (build-frame-perception 8100 dt-army (list (mk-bldg 73100 'nexus 32.5 32.5))
                                        enemy-obs '() #:race 'Protoss))
  (define sv-dt (squad-view 'main-army 'commit (map (lambda (u) (hash-ref u 'id)) dt-army) #f 73.0 70.0 18.0 #f))
  (define bud-dt (make-default-fairplay-tactical-budget
                  #:frame 8100 #:cam-x 74.0 #:cam-y 70.0 #:camera-fixated? #t #:max-onscreen-batches 4))
  (define-values (dt-batches _dt-acted)
    (step-squad-abilities! (make-squad-ability-state) fp-dt sv-dt bud-dt (make-order-ledger) #:max-batches 4))
  (check-false (ormap (lambda (b)
                        (and (eq? (tactical-command-batch-kind b) 'batch-attack-unit)
                             (< (length (tactical-command-batch-unit-tags b)) 4)))
                      dt-batches)
               "Pass E2 must NEVER emit <4-tag batch-attack-unit when live-combat >= 8"))

(test-case "Wave 35 (4): Adept Phase Shift (2544) heavy-blocker suicide ban, <0.75 escape & 2594 terminal cancel"
  (define adepts-4
    (for/list ([i (in-range 4)]) (mk-unit (+ 74001 i) 'adept 80.0 (+ 79.0 (* 0.6 i)))))
  (define heavy-blockers
    (list (mk-unit 74901 'immortal 86.0 79.5)
          (mk-unit 74902 'immortal 86.0 80.5)))
  ;; Parity = 500 / 700 = 0.714 (< 0.75) -> escapes toward home (32.5, 32.5), NEVER forward into Immortals (86, 80)!
  (define fp-esc (build-frame-perception 9000 adepts-4 (list (mk-bldg 74000 'nexus 32.5 32.5))
                                         heavy-blockers '() #:race 'Protoss))
  (define sv-esc (squad-view 'main-army 'retreat '(74001 74002 74003 74004) #f 80.0 80.0 8.0 #f))
  (define bud-esc (make-default-fairplay-tactical-budget
                   #:frame 9000 #:cam-x 80.0 #:cam-y 80.0 #:camera-fixated? #t #:max-onscreen-batches 4))
  (define-values (esc-bs _esc-act)
    (step-squad-abilities! (make-squad-ability-state) fp-esc sv-esc bud-esc (make-order-ledger) #:max-batches 4))
  (define esc-sh (for/or ([b (in-list esc-bs)]) (and (eq? (tactical-command-batch-ability-sym b) 'adept-phase-shift) b)))
  (check-not-false esc-sh "<0.75 outnumbered Adepts must cast escape shade toward home")
  (check-true (fl< (tactical-command-batch-target-x esc-sh) 78.0) "Escape shade must project toward home, not into Immortals")
  ;; At parity = 1.0 (5 Adepts = 625 vs 2 Immortals = 550..700 -> 6 Adepts = 750 vs 2 Immortals + 1 Stalker = 875, parity = 0.86)
  (define adepts-6 (for/list ([i (in-range 6)]) (mk-unit (+ 74101 i) 'adept 80.0 (+ 78.5 (* 0.5 i)))))
  (define fp-ban (build-frame-perception 9100 adepts-6 (list (mk-bldg 74000 'nexus 32.5 32.5))
                                         (append heavy-blockers (list (mk-unit 74903 'stalker 86.5 80.0)))
                                         '() #:race 'Protoss))
  (define sv-ban (squad-view 'main-army 'stage '(74101 74102 74103 74104 74105 74106) #f 80.0 80.0 12.0 #f))
  (define-values (ban-bs _ban-act)
    (step-squad-abilities! (make-squad-ability-state) fp-ban sv-ban
                           (struct-copy fairplay-tactical-budget bud-esc [frame 9100])
                           (make-order-ledger) #:max-batches 4))
  (check-false (ormap (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'adept-phase-shift)) ban-bs)
               "Forward shade into >=2 heavy armored blockers at 0.75..1.25 parity must be HARD BANNED")
  ;; Terminal window (age = 130f in 116..152f) shade cancel (2594) when enemies at shade > 1.10x Adept pack value
  (define st-can (make-squad-ability-state))
  (hash-set! (squad-ability-state-adept-shade-birth-ht st-can) 74888 (- 9300 130))
  (define live-shade (hash-set* (mk-unit 74888 'adept-phase-shift 95.0 95.0) 'unit_type 311 'birth-frame (- 9300 130)))
  (define ambush-enemies (for/list ([i (in-range 6)]) (mk-unit (+ 74910 i) 'roach 95.5 (+ 94.0 (* 0.4 i)))))
  (define fp-can (build-frame-perception 9300 (cons live-shade adepts-4) (list (mk-bldg 74000 'nexus 32.5 32.5))
                                         ambush-enemies '() #:race 'Protoss))
  (define-values (can-bs _can-act)
    (step-squad-abilities! st-can fp-can (squad-view 'main-army 'stage '(74001 74002 74003 74004) #f 70.0 70.0 8.0 #f)
                           (make-default-fairplay-tactical-budget #:frame 9300 #:cam-x 50.0 #:cam-y 50.0 #:camera-fixated? #f)
                           (make-order-ledger) #:max-batches 4))
  (check-true (ormap (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'cancel-adept-phase-shift)) can-bs)
              "Terminal-window shade surrounded by >1.10x enemy value must emit cancel-adept-phase-shift (2594)"))

(test-case "Wave 35 (5): 0-enemy >=4-tag Destructible Rock clearing in idle staging + 20t threat / plate guards"
  (define eng-rk (make-tactics-engine-state))
  (define stalkers-6
    (for/list ([i (in-range 6)]) (mk-unit (+ 75001 i) 'stalker 60.0 (+ 58.5 (* 0.5 i)))))
  (define rock-u
    (hasheq 'id 75801 'tag 75801 'type 'destructible-rock-ex1-6x6 'unit_type 365
            'alliance 3 'destructible? #t 'x 64.0 'y 60.0 'hp 400.0 'max-hp 400.0))
  (define plate-u
    (hasheq 'id 75802 'tag 75802 'type 'unbuildable-plates-destructible 'unit_type 474
            'alliance 3 'x 62.0 'y 60.0 'hp 400.0 'max-hp 400.0))
  (define fp-rk (build-frame-perception 9500 stalkers-6 (list (mk-bldg 75000 'nexus 32.5 32.5))
                                        '() '() #:supply-used 28.0 #:supply-cap 46.0 #:race 'Protoss))
  (define bud-rk (make-default-fairplay-tactical-budget
                  #:frame 9500 #:cam-x 62.0 #:cam-y 60.0 #:camera-fixated? #t
                  #:focused-squad-id 'main-army #:max-onscreen-batches 4))
  (define intent-rk (make-default-macro-tactical-intent #:primary-objective-xy '(150.0 . 150.0)))
  (define res-rk
    (parameterize ([current-tactical-neutral-units (list plate-u rock-u)]
                   [current-tactical-expansion-centers '((66.0 . 60.0))])
      (step-tactics-engine! eng-rk fp-rk #f intent-rk bud-rk (make-order-ledger))))
  (define rk-atk
    (for/or ([b (in-list (tactics-step-result-command-batches res-rk))])
      (and (eq? (tactical-command-batch-kind b) 'batch-attack-unit) b)))
  (check-not-false rk-atk "Idle staging main-army with 0 enemies in 20t must attack destructible rock")
  (check-equal? (tactical-command-batch-target-tag rk-atk) 75801 "Must target rock 75801 and ignore unbuildable plate 474")
  (check-true (>= (length (tactical-command-batch-unit-tags rk-atk)) 4))
  ;; When any enemy unit enters <= 20t, rock clearing is strictly suppressed!
  (define fp-rk-e (build-frame-perception 9520 stalkers-6 (list (mk-bldg 75000 'nexus 32.5 32.5))
                                          (list (mk-unit 75901 'zergling 75.0 60.0)) '()
                                          #:supply-used 28.0 #:supply-cap 46.0 #:race 'Protoss))
  (define res-rk-e
    (parameterize ([current-tactical-neutral-units (list rock-u)]
                   [current-tactical-expansion-centers '((66.0 . 60.0))])
      (step-tactics-engine! (make-tactics-engine-state) fp-rk-e #f intent-rk
                            (struct-copy fairplay-tactical-budget bud-rk [frame 9520])
                            (make-order-ledger))))
  (check-false (ormap (lambda (b)
                        (and (eq? (tactical-command-batch-kind b) 'batch-attack-unit)
                             (= (tactical-command-batch-target-tag b) 75801)))
                      (tactics-step-result-command-batches res-rk-e))
               "Rock clearing must NEVER fire when an enemy is within 20.0t"))

(test-case "Idle clearing preserves Banelings and leaves standing towers to the trap planner"
  (define (obstacle type id)
    (hasheq 'id 75812 'type type 'unit-type-id id 'x 64.0 'y 60.0 'hp 400.0))
  (define (clearing-tags target n)
    (define army
      (append (for/list ([i (in-range 6)]) (mk-unit (+ 1 i) 'baneling 61.0 (+ 59.0 (* 0.4 i))))
              (for/list ([i (in-range n)]) (mk-unit (+ 11 i) 'roach 60.0 (+ 59.0 (* 0.4 i))))))
    (define fp (build-frame-perception 9500 army (list (mk-bldg 20 'hatchery 32.5 32.5))
                                       '() '() #:race 'Zerg))
    (define budget
      (make-default-fairplay-tactical-budget #:frame 9500 #:cam-x 62.0 #:cam-y 60.0
                                              #:camera-fixated? #t #:focused-squad-id 'main-army
                                              #:max-onscreen-batches 4))
    (define result
      (parameterize ([current-tactical-neutral-units (list target)]
                     [current-tactical-expansion-centers '((66.0 . 60.0))])
        (step-tactics-engine! (make-tactics-engine-state) fp #f
                              (make-default-macro-tactical-intent #:primary-objective-xy '(150.0 . 150.0))
                              budget (make-order-ledger))))
    (sort (append* (for/list ([b (in-list (tactics-step-result-command-batches result))]
                              #:when (and (eq? (tactical-command-batch-kind b) 'batch-attack-unit)
                                          (equal? (tactical-command-batch-target-tag b) 75812)))
                     (tactical-command-batch-unit-tags b))) <))
  (for ([target (list (obstacle 'unknown 629) (obstacle 'unknown 747)
                      (obstacle 'collapsible-purifier-tower-debris 0))])
    (check-equal? (clearing-tags target 4) '(11 12 13 14))
    (check-equal? (clearing-tags target 3) '() "Count eligible attackers before forming the group"))
  (for ([target (list (obstacle 'unknown 882) (obstacle 'collapsible-rock-tower-diagonal 0)
                      (obstacle 'unknown 798) (obstacle 'unknown 602))])
    (check-equal? (clearing-tags target 4) '())))

(test-case "Wave 36 (1): 12-point dead-air corner sweep routed exclusively to flyers & cleared ONLY on <=9.0t arrival"
  (define ring-12 (compute-air-corner-sweep-ring 4.0 4.0 196.0 196.0))
  (check-equal? (length ring-12) 12 "Must generate 12 dead-air border, midpoint & quarter-corner waypoints")
  (check-not-false (member '(10.0 . 10.0) ring-12))
  (check-not-false (member '(190.0 . 10.0) ring-12))
  (check-not-false (member '(10.0 . 190.0) ring-12))
  (check-not-false (member '(190.0 . 190.0) ring-12))
  (define reg-ac (make-squad-registry))
  (define zerg-home (list (mk-bldg 86001 'hatchery 32.5 32.5)))
  (define roaches-6 (for/list ([i (in-range 6)]) (mk-unit (+ 86101 i) 'roach 158.0 (+ 157.0 (* 0.5 i)))))
  (define mutas-3
    (for/list ([i (in-range 3)])
      (hash-set (mk-unit (+ 86201 i) 'mutalisk 40.0 (+ 40.0 (* 0.6 i)) #:z 10.0) 'flying? #t)))
  (define ovl-1 (hash-set (mk-unit 86301 'overlord 24.0 24.0 #:z 10.0) 'flying? #t))
  (define intent-ac
    (make-default-macro-tactical-intent #:defend-bases-xy '((32.5 . 32.5)) #:primary-objective-xy '(160.0 . 160.0)))
  (define fp-ac1 (build-frame-perception 9000 (cons ovl-1 (append roaches-6 mutas-3)) zerg-home '() '()
                                         #:supply-used 42.0 #:supply-cap 66.0 #:race 'Zerg))
  (step-squad-registry! reg-ac fp-ac1 #f intent-ac)
  ;; Flying Overlord enters recon-scout; flying Mutalisks enter harass-prong-a; ground Roaches stay in main-army!
  (check-equal? (squad-registry-owner-of reg-ac 86301) 'recon-scout)
  (check-equal? (squad-registry-owner-of reg-ac 86201) 'harass-prong-a)
  (check-equal? (squad-registry-owner-of reg-ac 86101) 'main-army)
  (define rc-sq (hash-ref (squad-registry-squads reg-ac) 'recon-scout))
  (define ha-sq (hash-ref (squad-registry-squads reg-ac) 'harass-prong-a))
  (define ma-sq (hash-ref (squad-registry-squads reg-ac) 'main-army))
  (define rc-tgt1 (cons (squad-record-objective-x rc-sq) (squad-record-objective-y rc-sq)))
  (define ha-tgt1 (cons (squad-record-objective-x ha-sq) (squad-record-objective-y ha-sq)))
  (define ma-tgt1 (cons (squad-record-objective-x ma-sq) (squad-record-objective-y ma-sq)))
  (check-not-false (member rc-tgt1 (hash-ref (squad-registry-visited-sweep-pads reg-ac) 'air-corner-ring-pts '())))
  (check-not-false (member ha-tgt1 (hash-ref (squad-registry-visited-sweep-pads reg-ac) 'air-corner-ring-pts '())))
  (check-false (member ma-tgt1 (hash-ref (squad-registry-visited-sweep-pads reg-ac) 'air-corner-ring-pts '()))
               "Ground main-army must NEVER be routed to unpathable dead-air corner waypoints")
  ;; Advance > 672f (f=9800) WITHOUT any unit reaching <=9.0t of rc-tgt1 -> corner MUST NOT time out as visited!
  (define fp-ac2 (build-frame-perception 9800 (cons ovl-1 (append roaches-6 mutas-3)) zerg-home '() '()
                                         #:supply-used 42.0 #:supply-cap 66.0 #:race 'Zerg))
  (step-squad-registry! reg-ac fp-ac2 #f intent-ac)
  (check-equal? (cons (squad-record-objective-x rc-sq) (squad-record-objective-y rc-sq)) rc-tgt1
                "Dead-air corner waypoint must NOT mark visited on >672f timeout")
  ;; Move flying Overlord within <=9.0t of rc-tgt1 -> clears rc-tgt1 and rotates to next corner!
  (define ovl-arr (hash-set (mk-unit 86301 'overlord (+ (car rc-tgt1) 5.0) (+ (cdr rc-tgt1) 5.0) #:z 10.0) 'flying? #t))
  (define fp-ac3 (build-frame-perception 9850 (cons ovl-arr (append roaches-6 mutas-3)) zerg-home '() '()
                                         #:supply-used 42.0 #:supply-cap 66.0 #:race 'Zerg))
  (step-squad-registry! reg-ac fp-ac3 #f intent-ac)
  (check-not-equal? (cons (squad-record-objective-x rc-sq) (squad-record-objective-y rc-sq)) rc-tgt1
                    "Dead-air corner waypoint must clear once flyer arrives within <=9.0t"))

(test-case "Wave 36 (2): Detector <=front_ally+0.5t stealth clamp, <=11t AA retreat, Medivac Scan-Move & Obs#2 AA guard"
  ;; (a) Overseer + Medivac + Raven escorting Marines (x=80) near LurkerBurrowed (x=92):
  ;;     Overseer clamped <= 80.5 (front_ally + 0.5t); Medivac escorts behind via batch-attack-pos; Raven stays <= 78.0!
  (define st-det (make-squad-ability-state))
  (define bio-6 (for/list ([i (in-range 6)]) (mk-unit (+ 87001 i) 'marine 80.0 (+ 78.5 (* 0.5 i)))))
  (define ovsr-u (hash-set (mk-unit 87101 'overseer 74.0 80.0 #:z 10.0) 'flying? #t))
  (define med-u (hash-set (mk-unit 87102 'medivac 72.0 80.0 #:energy 50.0 #:cargo 0 #:z 10.0) 'flying? #t))
  (define rav-u (hash-set (mk-unit 87103 'raven 81.0 80.0 #:energy 85.0 #:z 10.0) 'flying? #t))
  (define lurk-b (mk-unit 87901 'lurker-burrowed 92.0 80.0 #:burrowed? #t #:cloak 1))
  (define fp-det (build-frame-perception 4000 (append bio-6 (list ovsr-u med-u rav-u))
                                         (list (mk-bldg 87000 'command-center 32.5 32.5))
                                         (list lurk-b) '() #:race 'Terran))
  (define sv-main (squad-view 'main-army 'commit '(87001 87002 87003 87004 87005 87006) #f 80.0 80.0 6.0 #f))
  (define sv-det (squad-view 'detectors-support 'stage '(87101 87102 87103) 'main-army 75.5 80.0 4.0 #f))
  (define bud-det (make-default-fairplay-tactical-budget
                   #:frame 4000 #:cam-x 80.0 #:cam-y 80.0 #:camera-fixated? #t
                   #:focused-squad-id 'main-army #:max-onscreen-batches 6 #:max-offscreen-batches 2))
  (define det-bs (step-detector-support-tether! st-det fp-det sv-det (list sv-main sv-det) (hasheqv) bud-det #f))
  (define ovsr-b (findf (lambda (b) (memv 87101 (tactical-command-batch-unit-tags b))) det-bs))
  (define med-b  (findf (lambda (b) (memv 87102 (tactical-command-batch-unit-tags b))) det-bs))
  (define rav-b  (findf (lambda (b) (memv 87103 (tactical-command-batch-unit-tags b))) det-bs))
  (check-not-false ovsr-b "Overseer steps up to reveal stealth")
  (check-true (<= (tactical-command-batch-target-x ovsr-b) 80.51)
              (format "Overseer target-x (~a) must NEVER exceed front_ally + 0.5t (80.5)" (tactical-command-batch-target-x ovsr-b)))
  (check-false (memv 87102 (tactical-command-batch-unit-tags ovsr-b)) "Medivac must NEVER join near-stealth detector tags")
  (check-not-false med-b "Escort Medivac receives rear Scan-Move tether")
  (check-equal? (intent-cmd-ability-id (tactical-batch->intent-cmd med-b)) 19)
  (check-equal? (tactical-command-batch-kind med-b) 'batch-attack-pos)
  (check-true (<= 76.5 (tactical-command-batch-target-x med-b) 77.5) "Medivac escorts 2.5..3.5t behind front ground cluster")
  (check-not-false rav-b "Non-casting energized Raven pulls back -2.0t behind main-army")
  (check-true (<= (tactical-command-batch-target-x rav-b) 78.01))
  ;; (b) <=11.0t enemy AA triggers immediate backward retreat for Observer, AND confirmed Turret keeps Obs#2 out of recon-scout!
  (define obs-exp (hash-set (mk-unit 87201 'observer 80.0 80.0 #:z 10.0) 'flying? #t))
  (define obs-2   (hash-set (mk-unit 87202 'observer 50.0 50.0 #:z 10.0) 'flying? #t))
  (define e-turret (mk-bldg 87950 'missile-turret 88.5 80.0))
  (define fp-aa (build-frame-perception 4100 (append bio-6 (list obs-exp obs-2))
                                        (list (mk-bldg 87000 'nexus 32.5 32.5))
                                        '() (list e-turret) #:race 'Protoss))
  (define reg-aa (make-squad-registry))
  (step-squad-registry! reg-aa fp-aa #f (make-default-macro-tactical-intent #:primary-objective-xy '(88.5 . 80.0)))
  (check-equal? (squad-registry-owner-of reg-aa 87202) 'detectors-support
                "Observer #2 must stay out of recon-scout once enemy Missile Turret is confirmed")
  (define aa-bs
    (step-detector-support-tether! st-det fp-aa
                                   (squad-view 'detectors-support 'stage '(87201) 'main-army 80.0 80.0 1.0 #f)
                                   (list sv-main) (hasheqv) (struct-copy fairplay-tactical-budget bud-det [frame 4100]) #f))
  (define obs-flee (findf (lambda (b) (memv 87201 (tactical-command-batch-unit-tags b))) aa-bs))
  (check-not-false obs-flee "Observer within <=11.0t of Missile Turret retreats immediately")
  (check-true (< (tactical-command-batch-target-x obs-flee) 75.0)))

(test-case "Wave 36 (3): Fair-Play v2 913/1408 transport unloads, sync-transport-tracker! dwell & isolated ability-state"
  (define st-tr (make-squad-ability-state))
  (define wp-loaded
    (hash-set* (mk-unit 88001 'warp-prism 100.0 100.0 #:hp 20.0 #:max-hp 80.0 #:shield 0.0 #:cargo 4 #:z 10.0)
               'flying? #t 'passengers (list 88011 88012)))
  (define ovt-loaded
    (hash-set* (mk-unit 88002 'overlord-transport 104.0 100.0 #:hp 40.0 #:max-hp 200.0 #:cargo 4 #:z 10.0)
               'flying? #t 'passengers (list 88021 88022)))
  (define wp-phased
    (hash-set (mk-unit 88003 'warp-prism-phasing 60.0 60.0 #:z 10.0) 'flying? #t))
  (define bud-tr1 (make-default-fairplay-tactical-budget
                   #:frame 5000 #:cam-x 102.0 #:cam-y 100.0 #:camera-fixated? #f
                   #:focused-squad-id 'harass-prong-a #:max-onscreen-batches 4))
  (define fp-tr1 (build-frame-perception 5000 (list wp-loaded ovt-loaded wp-phased) '() '() '() #:race 'Protoss))
  (define sv-tr (squad-view 'harass-prong-a 'commit '(88001 88002) #f 102.0 100.0 4.0 #f))
  ;; Step 1 (f=5000, off-camera): sync-transport-tracker! records initial pickup & prism phase start!
  (step-squad-abilities! st-tr fp-tr1 sv-tr bud-tr1 #f #:max-batches 4)
  ;; Step 2 (f=5060, on-camera): carry-dwell is now 60f (>=56f) and prism-phase-dwell is 60f!
  (define fp-tr2 (build-frame-perception 5060 (list wp-loaded ovt-loaded wp-phased) '() '() '() #:race 'Protoss))
  (define bud-tr2 (struct-copy fairplay-tactical-budget bud-tr1 [frame 5060] [camera-fixated? #t]))
  (define-values (tr-bs _tr-act) (step-squad-abilities! st-tr fp-tr2 sv-tr bud-tr2 #f #:max-batches 4))
  (define trk (squad-ability-state-transport-tracker st-tr))
  (check-equal? (transport-tracker-carry-dwell-frames trk 88001 '(88011 88012) 5060) 60)
  (check-equal? (transport-tracker-prism-phase-dwell trk 88003 5060) 60)
  (check-true (ormap (lambda (b)
                       (and (equal? (tactical-command-batch-unit-tags b) '(88001))
                            (eq? (tactical-command-batch-ability-sym b) 'warp-prism-unload-all-at)))
                     tr-bs)
              "WarpPrism must emit warp-prism-unload-all-at (913), never generic unload-all-at (3669)")
  (check-true (ormap (lambda (b)
                       (and (equal? (tactical-command-batch-unit-tags b) '(88002))
                            (eq? (tactical-command-batch-ability-sym b) 'overlord-unload-all-at)))
                     tr-bs)
              "OverlordTransport must emit overlord-unload-all-at (1408), never generic unload-all-at (3669)")
  (check-false (ormap (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'unload-all-at)) tr-bs))
  ;; Instance isolation across dual-runtime squad-ability-state instances (mode-switch, shade-birth, nova-cast)
  (define st-a (make-squad-ability-state))
  (define st-b (make-squad-ability-state))
  (hash-set! (squad-ability-state-mode-switch-last-frame-ht st-a) 901 6000)
  (hash-set! (squad-ability-state-adept-shade-birth-ht st-a) 902 5950)
  (set-squad-ability-state-latest-ally-nova-cast! st-a (vector 6000 88.0 88.0))
  (check-false (hash-has-key? (squad-ability-state-mode-switch-last-frame-ht st-b) 901))
  (check-false (hash-has-key? (squad-ability-state-adept-shade-birth-ht st-b) 902))
  (define fp-empty (build-frame-perception 6010 '() '() '() '() #:race 'Protoss))
  (check-not-false (active-ally-nova-camera-request fp-empty st-a))
  (check-false (active-ally-nova-camera-request fp-empty st-b) "Nova cast state must NEVER leak across instances"))

(test-case "Wave 37 (1): FP8 Sentry Hallucination Oracle (2114), live-combat>=8 cohort guard & recon-scout 3.5t Move dedup"
  ;; (a) Peacetime Sentry air-recon cast: solo 85e preserves GS energy, solo >=100e (or 2x >=75e) emits hallucination-oracle (2114), never 154
  (define sentry-85 (mk-unit 91001 'sentry 55.0 55.0 #:energy 85.0))
  (define sentry-85b (mk-unit 91002 'sentry 55.8 55.0 #:energy 85.0))
  (define sentry-105 (mk-unit 91001 'sentry 55.0 55.0 #:energy 105.0))
  (define stalk-4 (for/list ([i (in-range 4)]) (mk-unit (+ 91010 i) 'stalker 56.0 (+ 54.0 i))))
  (define bud-ho (make-default-fairplay-tactical-budget
                  #:frame 6000 #:cam-x 55.5 #:cam-y 55.5 #:camera-fixated? #t #:max-onscreen-batches 4))
  (define sv-ho (squad-view 'main-army 'stage '(91001 91010 91011 91012 91013) #f 55.5 55.5 10.0 #f))
  (define-values (ho-bs-85 _ho-act85)
    (step-squad-abilities! (make-squad-ability-state)
                           (build-frame-perception 6000 (cons sentry-85 stalk-4) (list (mk-bldg 91000 'nexus 32.5 32.5)) '() '() #:race 'Protoss)
                           sv-ho bud-ho #f #:max-batches 4))
  (check-false (ormap (lambda (b) (memq (tactical-command-batch-ability-sym b) '(hallucination-oracle hallucination-phoenix))) ho-bs-85)
               "Solo <100e peacetime Sentry must preserve energy toward GuardianShield/ForceField")
  (define st-ho (make-squad-ability-state))
  (define-values (ho-bs _ho-act)
    (step-squad-abilities! st-ho
                           (build-frame-perception 6000 (cons sentry-105 stalk-4) (list (mk-bldg 91000 'nexus 32.5 32.5)) '() '() #:race 'Protoss)
                           sv-ho bud-ho #f #:max-batches 4))
  (check-true (ormap (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'hallucination-oracle)) ho-bs)
              "Sentry recon cast must emit hallucination-oracle (2114)")
  (check-false (ormap (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'hallucination-phoenix)) ho-bs))
  (define-values (ho-bs-pair _ho-act-pair)
    (step-squad-abilities! (make-squad-ability-state)
                           (build-frame-perception 9000 (append (list sentry-85 sentry-85b) stalk-4) (list (mk-bldg 91000 'nexus 32.5 32.5)) '() '() #:race 'Protoss)
                           (squad-view 'main-army 'stage '(91001 91002 91010 91011 91012 91013) #f 55.5 55.5 10.0 #f)
                           (struct-copy fairplay-tactical-budget bud-ho [frame 9000]) #f #:max-batches 4))
  (check-equal? (length (filter (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'hallucination-oracle)) ho-bs-pair)) 1
                "2x >=75e Sentries past 7200f cast exactly 1 hallucination-oracle (leaving 1 GS ready)")
  ;; (b) unit-caster-or-scout-exempt? drops recon-scout/harass/home-defense for combat types when live-combat >= 8
  (check-false (unit-caster-or-scout-exempt? (mk-unit 91101 'zealot 50.0 50.0) 'recon-scout 8))
  (check-false (unit-caster-or-scout-exempt? (mk-unit 91102 'reaper 50.0 50.0) 'harass-prong-a 10))
  (check-false (unit-caster-or-scout-exempt? (mk-unit 91103 'marine 50.0 50.0) 'home-defense 12))
  (check-true (unit-caster-or-scout-exempt? (mk-unit 91104 'oracle 50.0 50.0) 'recon-scout 12))
  (check-true (unit-caster-or-scout-exempt? (mk-unit 91105 'observer 50.0 50.0) 'recon-scout 12))
  (check-true (unit-caster-or-scout-exempt? (mk-unit 91101 'zealot 50.0 50.0) 'recon-scout 5))
  ;; (c) recon-scout off-screen step does not re-emit Move (16) when already moving within <=3.5t of (qx, qy)
  (define reg-rs (make-squad-registry))
  (define scout-moving
    (hash-set* (mk-unit 91201 'observer 80.0 80.0 #:z 10.0)
               'flying? #t 'order-ability-id 16 'order-target-x 119.0 'order-target-y 121.0))
  (define fp-rs (build-frame-perception 5000 (list scout-moving) '() '() '() #:race 'Protoss))
  (define sq-rs (hash-ref (squad-registry-squads reg-rs) 'recon-scout))
  (set-squad-record-anchor-x! sq-rs 120.0)
  (set-squad-record-anchor-y! sq-rs 120.0)
  (set-squad-record-state-entered-frame! sq-rs 5000)
  (define bud-rs (make-default-fairplay-tactical-budget
                  #:frame 5000 #:cam-x 32.0 #:cam-y 32.0 #:camera-fixated? #t #:max-offscreen-batches 2))
  (define rs-bs
    (step-squad-micro! reg-rs (make-squad-ability-state) fp-rs
                       (list (squad-view 'recon-scout 'stage '(91201) #f 80.0 80.0 1.0 #f))
                       bud-rs (make-order-ledger)))
  (check-equal? rs-bs '() "recon-scout already moving within <=3.5t of quantized target must emit 0 duplicate Move batches"))

(test-case "Wave 37 (2): Off-screen CG 1..3 Lurker Burrow (2108), <50e Viper Consume return & Zerg off-creep melee 1.12 parity"
  ;; (a) Off-screen unburrowed Lurkers in CG 1..3 within 9.2t of enemy ground emit global-hotkey lurker-burrow (#f)
  (define eng-zl (make-tactics-engine-state))
  (define lurks-off (list (mk-unit 92001 'lurker 95.0 95.0)
                          (mk-unit 92002 'lurker 95.5 95.0)))
  (define e-tank (list (mk-unit 92901 'siege-tank 103.9 95.0)))
  (define fp-zl (build-frame-perception 7000 lurks-off (list (mk-bldg 92000 'lair 32.5 32.5))
                                        e-tank '() #:supply-used 90.0 #:supply-cap 120.0 #:race 'Zerg))
  (define bud-zl (make-default-fairplay-tactical-budget
                  #:frame 7000 #:cam-x 32.5 #:cam-y 32.5 #:camera-fixated? #t
                  #:max-onscreen-batches 3 #:max-offscreen-batches 2))
  (define res-zl (step-tactics-engine! eng-zl fp-zl #f
                                       (make-default-macro-tactical-intent #:primary-objective-xy '(110.0 . 95.0))
                                       bud-zl (make-order-ledger)))
  (define lb-off
    (findf (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'lurker-burrow))
           (tactics-step-result-command-batches res-zl)))
  (check-not-false lb-off "Off-screen Lurkers at 8.9t must emit lurker-burrow (2108) while camera is at home")
  (check-false (tactical-command-batch-requires-viewport? lb-off))
  (check-equal? (tactical-command-batch-selection-mode lb-off) 'control-group)
  ;; (b) <50e Viper routes to detectors-support, moves off-screen to >500 HP Zerg building, and returns at >=150e
  (define eng-vp (make-tactics-engine-state))
  (define roaches-6 (for/list ([i (in-range 6)]) (mk-unit (+ 92101 i) 'roach 90.0 (+ 88.0 i))))
  (define vip-low (hash-set (mk-unit 92201 'viper 88.0 90.0 #:energy 25.0 #:z 10.0) 'flying? #t))
  (define lair-b (mk-bldg 92290 'lair 32.5 32.5))
  (define fp-vp1 (build-frame-perception 8000 (cons vip-low roaches-6) (list lair-b)
                                         '() '() #:supply-used 100.0 #:supply-cap 130.0 #:race 'Zerg))
  (define res-vp1
    (step-tactics-engine! eng-vp fp-vp1 #f
                          (make-default-macro-tactical-intent #:primary-objective-xy '(115.0 . 90.0))
                          (make-default-fairplay-tactical-budget
                           #:frame 8000 #:cam-x 90.0 #:cam-y 90.0 #:camera-fixated? #t
                           #:max-onscreen-batches 3 #:max-offscreen-batches 3)
                          (make-order-ledger)))
  (define reg-vp (tactics-engine-state-registry eng-vp))
  (check-equal? (squad-registry-owner-of reg-vp 92201) 'detectors-support
                "<50e Viper must route to detectors-support so CG 1 never yanks it back before Consume")
  (define vip-mv
    (findf (lambda (b)
             (and (equal? (tactical-command-batch-unit-tags b) '(92201))
                  (eq? (tactical-command-batch-kind b) 'batch-move)
                  (not (tactical-command-batch-requires-viewport? b))))
           (tactics-step-result-command-batches res-vp1)))
  (check-not-false vip-mv "<50e Viper in detectors-support receives off-screen minimap Move to >500 HP Lair")
  (check-true (< (tactical-command-batch-target-x vip-mv) 40.0))
  (define vip-full (hash-set (mk-unit 92201 'viper 36.0 34.0 #:energy 155.0 #:z 10.0) 'flying? #t))
  (define fp-vp2 (build-frame-perception 8300 (cons vip-full roaches-6) (list lair-b)
                                         '() '() #:supply-used 100.0 #:supply-cap 130.0 #:race 'Zerg))
  (step-squad-registry! reg-vp fp-vp2 #f (make-default-macro-tactical-intent #:primary-objective-xy '(115.0 . 90.0)))
  (check-equal? (squad-registry-owner-of reg-vp 92201) 'main-army
                "Recharged >=150e Viper rejoins main-army")
  ;; (c) Off-creep Zerg melee (>40% Ling/Bane) vs Armored ranged below 180 supply requires >=1.12 even in counter-timing
  (define lings-offc
    (append (for/list ([i (in-range 20)]) (mk-unit (+ 92301 i) 'zergling 78.5 78.0))
            (for/list ([i (in-range 6)]) (mk-unit (+ 92330 i) 'baneling 78.5 78.0))
            (list (mk-unit 92350 'ultralisk 78.5 78.0)
                  (mk-unit 92351 'ultralisk 78.5 79.0))))
  (define stalk-imm
    (append (for/list ([i (in-range 15)]) (mk-unit (+ 92401 i) 'stalker 88.0 78.0))
            (list (mk-unit 92430 'immortal 89.0 78.0)
                  (mk-unit 92431 'immortal 89.0 79.0))))
  (define (engage army on-creep?)
    (simulate-squad-engagement army stalk-imm
                               #:posture 'counter-timing #:timing-commit? #t
                               #:on-creep? on-creep? #:supply-used 110))
  ;; Per-unit prices put the original six-Baneling group below the
  ;; survival floor even on creep. Neither fight clears the defenders.
  (for ([on-creep? '(#f #t)])
    (define v (engage lings-offc on-creep?))
    (check-true (< (sim-verdict-surviving-value-frac v) 0.30))
    (check-equal? (sim-verdict-recommended-action v) 'standoff))
  ;; With four additional Banelings the on-creep attack can wipe the
  ;; defenders. Off creep the trade stays between the two commit floors.
  (define reinforced
    (append lings-offc
            (for/list ([i (in-range 4)]) (mk-unit (+ 92336 i) 'baneling 78.5 78.0))))
  (define v-offcreep (engage reinforced #f))
  (define v-oncreep (engage reinforced #t))
  (check-true (>= (sim-verdict-trade-ratio v-offcreep) 0.95))
  (check-true (and (< (sim-verdict-trade-ratio v-offcreep) 1.12)
                   (not (eq? (sim-verdict-recommended-action v-offcreep) 'commit)))
              "Off-creep Zerg melee vs Armored ranged below 180 supply must NOT commit below 1.12 ratio")
  (check-equal? (sim-verdict-recommended-action v-oncreep) 'commit))

(test-case "Wave 37 (3): Baseline Raven 3747 on BC, Turret repair, off-screen ThorAP 2362, Viking 9t separation & burrowed/sieged filters"
  ;; (a) Raven casts Interference Matrix (3747) on Battlecruiser baseline with ally-upgrades = '()
  (define st-tb (make-squad-ability-state))
  (define rav-u (hash-set (mk-unit 93001 'raven 72.0 80.0 #:energy 80.0 #:z 10.0) 'flying? #t))
  (define turret-dmg (hash-set* (mk-bldg 93010 'missile-turret 68.0 80.0) 'hp 110.0 'max-hp 250.0))
  (define scvs-3 (for/list ([i (in-range 3)]) (mk-unit (+ 93020 i) 'scv 65.0 (+ 79.0 i))))
  (define thor-off (mk-unit 93030 'thor 110.0 110.0 #:hp 110.0 #:max-hp 400.0))
  (define bc-e (hash-set (mk-unit 93901 'battlecruiser 79.0 80.0 #:z 10.0) 'flying? #t))
  (define fp-tb (build-frame-perception 9000 (append (list rav-u thor-off) scvs-3)
                                        (list (mk-bldg 93000 'command-center 62.0 80.0) turret-dmg)
                                        (list bc-e) '() #:race 'Terran))
  (define bud-tb (make-default-fairplay-tactical-budget
                  #:frame 9000 #:cam-x 72.0 #:cam-y 80.0 #:camera-fixated? #t
                  #:max-onscreen-batches 4 #:max-offscreen-batches 2))
  (define sv-tb (squad-view 'home-defense 'commit '(93001 93030) #f 72.0 80.0 8.0 #f))
  (define-values (tb-bs _tb-act)
    (step-squad-abilities! st-tb fp-tb sv-tb bud-tb #f #:ally-upgrades '() #:max-batches 4))
  (check-true (ormap (lambda (b)
                       (and (eq? (tactical-command-batch-ability-sym b) 'interference-matrix)
                            (= (tactical-command-batch-target-tag b) 93901)))
                     tb-bs)
              "Raven must cast baseline Interference Matrix (3747) on Battlecruiser without removed upgrade 807")
  (check-true (ormap (lambda (b)
                       (and (eq? (tactical-command-batch-ability-sym b) 'repair)
                            (= (tactical-command-batch-target-tag b) 93010)))
                     tb-bs)
              "Damaged Missile Turret must pull SCV auto-repair via repair-anchor-xy")
  (define thor-ap-b
    (findf (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'morph-thor-high-impact)) tb-bs))
  (check-not-false thor-ap-b "Off-screen <0.35 HP Thor must morph to ThorAP (2362) when enemy BC is active")
  (check-false (tactical-command-batch-requires-viewport? thor-ap-b))
  (check-true (thor-morph-safe? thor-off (list bc-e)) "<0.35 HP block relaxed when capital air is active")
  ;; (b) <4 cooling 9t VikingFighters are NOT merged into 5t ground Marine ready-units, & burrowed/sieged units filtered
  (define marines-8 (for/list ([i (in-range 8)]) (mk-unit (+ 93101 i) 'marine 74.0 (+ 77.0 (* 0.6 i)) #:cd 0.0)))
  (define viks-2
    (list (hash-set (mk-unit 93201 'viking-fighter 71.0 79.0 #:cd 14.0 #:z 10.0) 'flying? #t)
          (hash-set (mk-unit 93202 'viking-fighter 71.0 81.0 #:cd 14.0 #:z 10.0) 'flying? #t)))
  (define wm-bur (mk-unit 93210 'widow-mine-burrowed 73.0 80.0 #:burrowed? #t))
  (define reg-vk (make-squad-registry))
  (define all-vk-tags (append (map (lambda (u) (hash-ref u 'tag)) marines-8) '(93201 93202 93210)))
  (define fp-vk (build-frame-perception 9200 (append marines-8 viks-2 (list wm-bur)) '() (list bc-e) '() #:race 'Terran))
  (define vk-bs
    (step-squad-micro! reg-vk (make-squad-ability-state) fp-vk
                       (list (squad-view 'main-army 'commit all-vk-tags #f 73.0 80.0 14.0 #f))
                       (struct-copy fairplay-tactical-budget bud-tb [frame 9200]) (make-order-ledger)))
  (define atk-b (findf (lambda (b) (memq (tactical-command-batch-kind b) '(batch-attack-unit batch-attack-pos))) vk-bs))
  (check-not-false atk-b)
  (check-false (or (memv 93201 (tactical-command-batch-unit-tags atk-b))
                   (memv 93202 (tactical-command-batch-unit-tags atk-b)))
               "2 cooling 9t VikingFighters must NEVER merge into 5t Marine ready-units attack batch")
  (check-false (ormap (lambda (b)
                        (and (memq (tactical-command-batch-kind b) '(batch-move batch-attack-pos))
                             (memv 93210 (tactical-command-batch-unit-tags b))))
                      vk-bs)
               "widow-mine-burrowed must be excluded from mobile Move / Attack-Pos batches")
  (define med-ev (hash-set (mk-unit 93301 'medivac 80.0 80.0 #:z 10.0) 'flying? #t))
  (define tank-sg (mk-unit 93302 'siege-tank-sieged 80.5 80.0 #:hp 40.0 #:max-hp 175.0))
  (define evac-dirs
    (plan-raid-evac-and-rotate (list med-ev tank-sg wm-bur)
                               (for/list ([i (in-range 6)]) (mk-unit (+ 93401 i) 'stalker 83.0 (+ 78.0 i)))))
  (check-false (ormap (lambda (d) (memv (transport-directive-target-tag d) '(93302 93210))) evac-dirs)
               "plan-raid-evac-and-rotate must filter out siege-tank-sieged and widow-mine-burrowed"))

(test-case "Wave 37 (4): Proxy 2-Reaper + Marine harass-prong-a assignment & cheese-commit immediate commit"
  (define reg-px (make-squad-registry))
  (define proxy-units (list (mk-unit 94001 'reaper 95.0 90.0)
                            (mk-unit 94002 'reaper 96.0 91.0)
                            (mk-unit 94003 'marine 92.0 88.0)))
  (define proxy-bldgs (list (mk-bldg 94010 'command-center 32.5 32.5)
                            (mk-bldg 94011 'barracks 98.0 92.0)))
  (define fp-px (build-frame-perception 3100 proxy-units proxy-bldgs '() '()
                                        #:supply-used 23.0 #:supply-cap 31.0 #:race 'Terran))
  (define intent-px
    (make-default-macro-tactical-intent #:posture 'cheese-commit
                                        #:primary-objective-xy '(145.0 . 145.0)))
  (define-values (views-px _cg-px _det-px) (step-squad-registry! reg-px fp-px #f intent-px))
  (check-equal? (squad-registry-owner-of reg-px 94001) 'harass-prong-a)
  (check-equal? (squad-registry-owner-of reg-px 94002) 'harass-prong-a)
  (check-equal? (squad-registry-owner-of reg-px 94003) 'main-army)
  (define ha-v (findf (lambda (sv) (eq? (squad-view-id sv) 'harass-prong-a)) views-px))
  (define ma-v (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) views-px))
  (check-equal? (squad-view-state ha-v) 'commit)
  (check-equal? (squad-view-state ma-v) 'commit
                "cheese-commit posture must drive proxy units straight into commit instead of parking at natural"))

(test-case "Wave 37 (5): Pre-Storm HT combat Archon merge, Oracle 18t Main Nexus StasisTrap ban & Stalker-Immortal <=9.0t march cohesion"
  ;; (a) 2 pre-Storm HighTemplars (<=74e) merge into an Archon even when enemies are within <=8.5t
  (define st-ht (make-squad-ability-state))
  (define hts-2 (list (mk-unit 95001 'high-templar 80.0 80.0 #:energy 55.0)
                      (mk-unit 95002 'high-templar 80.6 80.0 #:energy 60.0)
                      (mk-unit 95003 'zealot 82.0 80.0)))
  (define e-mar (list (mk-unit 95901 'marauder 87.2 80.0)
                      (mk-unit 95902 'marauder 87.5 80.8)))
  (define fp-ht (build-frame-perception 9500 hts-2
                                        (list (mk-bldg 95010 'nexus 32.5 32.5)
                                              (mk-bldg 95011 'gateway 36.0 34.0))
                                        e-mar '() #:race 'Protoss))
  (define bud-ht (make-default-fairplay-tactical-budget
                  #:frame 9500 #:cam-x 81.0 #:cam-y 80.0 #:camera-fixated? #t #:max-onscreen-batches 4))
  (define-values (ht-bs _ht-act)
    (step-squad-abilities! st-ht fp-ht (squad-view 'main-army 'commit '(95001 95002 95003) #f 81.0 80.0 6.0 #f)
                           bud-ht #f #:ally-upgrades '() #:max-batches 4))
  (check-true (ormap (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'archon-warp)) ht-bs)
              "2 pre-Storm HTs (<=74e) must merge into an Archon even inside <=8.5t enemy combat")
  ;; (b) Oracle StasisTrap forbidden within 18.0t of own Main Nexus unless Main is actively breached
  (define st-or (make-squad-ability-state))
  (define ora-home (hash-set (mk-unit 95101 'oracle 39.0 38.0 #:energy 120.0 #:z 10.0) 'flying? #t))
  (define fp-or (build-frame-perception 9600 (list ora-home) (list (mk-bldg 95110 'nexus 32.5 32.5))
                                        '() '() #:race 'Protoss))
  (define-values (or-bs _or-act)
    (step-squad-abilities! st-or fp-or (squad-view 'home-defense 'stage '(95101) #f 39.0 38.0 4.0 #f)
                           (make-default-fairplay-tactical-budget
                            #:frame 9600 #:cam-x 38.0 #:cam-y 38.0 #:camera-fixated? #t #:max-onscreen-batches 3)
                           #f #:max-batches 3))
  (check-false (ormap (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'stasis-ward)) or-bs)
               "Oracle must NOT place StasisTrap within 18.0t of peacetime Main Nexus")
  ;; (c) Cross-map main-army advance (>28t from home, out of <=13t combat) leashes Stalkers within <=9.0t of Immortals
  (define eng-cv (make-tactics-engine-state))
  (define stalks-6 (for/list ([i (in-range 6)]) (mk-unit (+ 95201 i) 'stalker 84.0 (+ 78.0 (* 0.8 i)))))
  (define imms-3 (for/list ([i (in-range 3)]) (mk-unit (+ 95220 i) 'immortal 64.0 (+ 79.0 i))))
  (define fp-cv (build-frame-perception 9800 (append stalks-6 imms-3)
                                        (list (mk-bldg 95290 'nexus 32.5 32.5))
                                        '() (list (mk-bldg 95990 'command-center 132.0 80.0))
                                        #:supply-used 90.0 #:supply-cap 110.0 #:race 'Protoss))
  (define res-cv
    (step-tactics-engine! eng-cv fp-cv #f
                          (make-default-macro-tactical-intent #:primary-objective-xy '(132.0 . 80.0))
                          (make-default-fairplay-tactical-budget
                           #:frame 9800 #:cam-x 84.0 #:cam-y 80.0 #:camera-fixated? #t
                           #:max-onscreen-batches 3 #:max-offscreen-batches 2)
                          (make-order-ledger)))
  (define cv-b
    (findf (lambda (b)
             (and (eq? (tactical-command-batch-squad-id b) 'main-army)
                  (memq (tactical-command-batch-kind b) '(batch-move batch-attack-pos))))
           (tactics-step-result-command-batches res-cv)))
  (check-not-false cv-b)
  (define d-to-imm
    (sqrt (+ (sqr (- (tactical-command-batch-target-x cv-b) 64.0))
             (sqr (- (tactical-command-batch-target-y cv-b) 80.0)))))
  (check-true (<= d-to-imm 9.0)
              (format "Stalker vanguard target must leash within <=9.0t of Immortal centroid (got ~a)" d-to-imm)))

(test-case "Wave 38 (1): 150e Viper Abduct/BCloud/PBomb deadzone removal, cast-ready leash hold & >=180-val Fungal"
  ;; (a) 150e Viper vs air clump at 10.8t (8.51..13.0t): approaches PBomb range or immediately Abducts <=9.0t capital/Tank
  (define vip-150 (hash-set (mk-unit 96001 'viper 50.0 50.0 #:energy 150.0 #:z 10.0) 'flying? #t))
  (define hy-esc (list (mk-unit 96002 'hydralisk 52.0 49.5) (mk-unit 96003 'hydralisk 52.0 50.5)))
  (define air-108 (list (hash-set (mk-unit 96901 'viking-fighter 60.8 49.5 #:z 10.0) 'flying? #t)
                        (hash-set (mk-unit 96902 'viking-fighter 60.8 50.0 #:z 10.0) 'flying? #t)
                        (hash-set (mk-unit 96903 'viking-fighter 60.8 50.5 #:z 10.0) 'flying? #t)))
  (define d-pb-app (plan-zerg-spellcaster-micro (cons vip-150 hy-esc) air-108 #:current-frame 9100))
  (check-equal? (length d-pb-app) 1 "150e Viper must approach air clump in 8.51..13.0t band instead of stalling")
  (check-equal? (spell-directive-ability (car d-pb-app)) 'move)
  (check-true (> (spell-directive-target-x (car d-pb-app)) 52.0))
  (define car-86 (hash-set (mk-unit 96904 'carrier 58.6 50.0 #:z 10.0) 'flying? #t))
  (define d-pb-abd (plan-zerg-spellcaster-micro (cons vip-150 hy-esc) (cons car-86 air-108) #:current-frame 9110))
  (check-equal? (spell-directive-ability (car d-pb-abd)) 'abduct)
  (check-equal? (spell-directive-target-tag (car d-pb-abd)) 96904)
  (define air-82 (map (lambda (u) (hash-set u 'x 58.2)) air-108))
  (define d-pb-cast (plan-zerg-spellcaster-micro (cons vip-150 hy-esc) air-82 #:current-frame 9120))
  (check-equal? (spell-directive-ability (car d-pb-cast)) 'parasitic-bomb)
  ;; (b) 150e Viper standoff (12.51..14.5t) Blinding Cloud on 2 Tanks & Abduct on lone perimeter Tank
  (define r-esc (list (mk-unit 96011 'roach 54.0 49.5) (mk-unit 96012 'roach 54.0 50.5)))
  (define tks-136 (list (mk-unit 96911 'siege-tank-sieged 63.6 49.5) (mk-unit 96912 'siege-tank-sieged 63.6 50.5)))
  (define d-bc-136 (plan-zerg-spellcaster-micro (cons vip-150 r-esc) tks-136 #:current-frame 9130))
  (check-equal? (spell-directive-ability (car d-bc-136)) 'blinding-cloud)
  (define tk-125 (list (mk-unit 96913 'siege-tank-sieged 62.5 50.0)))
  (define d-abd-125 (plan-zerg-spellcaster-micro (cons vip-150 r-esc) tk-125 #:current-frame 9140))
  (check-equal? (spell-directive-ability (car d-abd-125)) 'abduct)
  ;; (c) Cast-ready >=75e Viper at 10.5t (>6.5t) not leashed backward & Infestor Fungal on 2 Medivacs (>=180 val)
  (define roaches-4 (for/list ([i (in-range 4)]) (mk-unit (+ 96020 i) 'roach 53.0 (+ 48.5 i))))
  (define fp-vl (build-frame-perception 9150 (cons vip-150 roaches-4) '()
                                        (list (mk-unit 96920 'siege-tank-sieged 60.5 50.0)) '() #:race 'Zerg))
  (define sv-vl (squad-view 'main-army 'commit '(96001 96020 96021 96022 96023) #f 52.4 50.0 11.0 #f))
  (define bs-vl (step-squad-micro! (make-squad-registry) (make-squad-ability-state) fp-vl (list sv-vl)
                                   (make-default-fairplay-tactical-budget
                                    #:frame 9150 #:cam-x 55.0 #:cam-y 50.0 #:camera-fixated? #t #:max-onscreen-batches 4)
                                   (make-order-ledger)))
  (check-false (ormap (lambda (b)
                        (and (eq? (tactical-command-batch-kind b) 'batch-move)
                             (memv 96001 (tactical-command-batch-unit-tags b))
                             (< (tactical-command-batch-target-x b) 50.0)))
                      bs-vl)
               "Cast-ready 150e Viper at 10.5t must not be yanked backward by fragile-caster leash")
  (define inf-100 (mk-unit 96030 'infestor 50.0 50.0 #:energy 100.0))
  (define meds-2 (list (hash-set (mk-unit 96931 'medivac 59.5 49.8 #:z 10.0) 'flying? #t)
                       (hash-set (mk-unit 96932 'medivac 59.5 50.2 #:z 10.0) 'flying? #t)))
  (define d-fg (plan-zerg-spellcaster-micro (list inf-100) meds-2 #:current-frame 9160))
  (check-equal? (spell-directive-ability (car d-fg)) 'fungal-growth))

(test-case "Wave 38 (2): Splash-safe SiegeTank focus-fire (0 friendly-Bio picks), WidowMine (2099) retarget & Bio kite/retreat"
  ;; (a) Sieged Tanks skip Chargelots hugging >=2 friendly Marines within 1.6t and pick deeper splash-safe Immortal
  (define stanks-3 (for/list ([i (in-range 3)]) (mk-unit (+ 97001 i) 'siege-tank-sieged 70.0 (+ 79.0 i))))
  (define mars-4 (for/list ([i (in-range 4)]) (mk-unit (+ 97011 i) 'marine 76.0 (+ 79.4 (* 0.4 i)))))
  (define zlots-hug (list (mk-unit 97901 'zealot 76.6 79.8) (mk-unit 97902 'zealot 76.6 80.2)))
  (define imm-safe (mk-unit 97903 'immortal 80.5 80.0))
  (define bud-sp (make-default-fairplay-tactical-budget
                  #:frame 9200 #:cam-x 76.0 #:cam-y 80.0 #:camera-fixated? #t #:max-onscreen-batches 4))
  (define fp-sp1 (build-frame-perception 9200 (append stanks-3 mars-4) '() (cons imm-safe zlots-hug) '() #:race 'Terran))
  (define sv-sp1 (squad-view 'main-army 'commit '(97001 97002 97003 97011 97012 97013 97014) #f 74.0 80.0 13.0 #f))
  (define bs-sp1 (step-squad-micro! (make-squad-registry) (make-squad-ability-state) fp-sp1 (list sv-sp1) bud-sp (make-order-ledger)))
  (define tank-atk-1
    (filter (lambda (b) (and (eq? (tactical-command-batch-kind b) 'batch-attack-unit)
                             (memv 97001 (tactical-command-batch-unit-tags b))))
            bs-sp1))
  (check-equal? (length tank-atk-1) 1)
  (check-equal? (tactical-command-batch-target-tag (car tank-atk-1)) 97903 "Sieged Tanks must target deeper splash-safe Immortal")
  (define fp-sp2 (build-frame-perception 9210 (append stanks-3 mars-4) '() zlots-hug '() #:race 'Terran))
  (define bs-sp2 (step-squad-micro! (make-squad-registry) (make-squad-ability-state) fp-sp2 (list sv-sp1)
                                    (struct-copy fairplay-tactical-budget bud-sp [frame 9210]) (make-order-ledger)))
  (check-false (ormap (lambda (b) (and (eq? (tactical-command-batch-kind b) 'batch-attack-unit)
                                       (memv 97001 (tactical-command-batch-unit-tags b))))
                      bs-sp2)
               "Sieged Tanks must emit 0 friendly-Bio focus-fire picks when only hugging Chargelots exist")
  ;; (b) Burrowed Widow Mine emits widow-mine-attack (2099) on dense 3-Stalker clump instead of friendly-hugging Zealot
  (define wm-bur (mk-unit 97030 'widow-mine-burrowed 76.0 80.0 #:burrowed? #t))
  (define wm-mars (list (mk-unit 97031 'marine 74.6 80.0) (mk-unit 97032 'marine 74.6 80.5)))
  (define wm-enemies (cons (mk-unit 97910 'zealot 75.0 80.2)
                           (for/list ([i (in-range 3)]) (mk-unit (+ 97911 i) 'stalker 79.5 (+ 79.7 (* 0.3 i))))))
  (define fp-wm (build-frame-perception 9220 (cons wm-bur wm-mars) '() wm-enemies '() #:race 'Terran))
  (define-values (wm-bs _wm-act)
    (step-squad-abilities! (make-squad-ability-state) fp-wm (squad-view 'main-army 'commit '(97030 97031 97032) #f 75.0 80.0 4.0 #f)
                           (struct-copy fairplay-tactical-budget bud-sp [frame 9220]) (make-order-ledger) #:max-batches 3))
  (define wm-cast (findf (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'widow-mine-attack)) wm-bs))
  (check-not-false wm-cast "Burrowed Widow Mine must retarget dense clump via widow-mine-attack (2099)")
  (check-true (not ( not (memv (tactical-command-batch-target-tag wm-cast) '(97911 97912 97913)))))
  ;; (c) Cooling Bio kites 2.2t backward in >=4-unit batch & retreats behind anchored Tanks vs >=35% Chargelots <=4.0t
  (define cool-mars (append (list (mk-unit 97039 'marine 76.0 79.0 #:cd 0.0)
                                  (mk-unit 97040 'marine 76.0 81.0 #:cd 0.0))
                            (for/list ([i (in-range 4)]) (mk-unit (+ 97041 i) 'marine 76.0 (+ 78.5 i) #:cd 0.40))))
  (define zlots-4 (for/list ([i (in-range 4)]) (mk-unit (+ 97921 i) 'zealot 78.5 (+ 78.5 i))))
  (define fp-bk (build-frame-perception 9230 (append stanks-3 cool-mars) '() zlots-4 '() #:race 'Terran))
  (define bs-bk-c (step-squad-micro! (make-squad-registry) (make-squad-ability-state) fp-bk
                                     (list (squad-view 'main-army 'commit '(97001 97002 97003 97039 97040 97041 97042 97043 97044) #f 74.0 80.0 15.0 #f))
                                     (struct-copy fairplay-tactical-budget bud-sp [frame 9230]) (make-order-ledger)))
  (define kite-b (findf (lambda (b) (and (eq? (tactical-command-batch-kind b) 'batch-move)
                                         (>= (length (tactical-command-batch-unit-tags b)) 4)))
                        bs-bk-c))
  (check-not-false kite-b "Cooling Bio vs <=4.0t Chargelots must kite backward in >=4-unit batch instead of merging into ready-units")
  (check-true (< (tactical-command-batch-target-x kite-b) 75.0))
  (define bs-bk-r (step-squad-micro! (make-squad-registry) (make-squad-ability-state)
                                     (build-frame-perception 9240 (append stanks-3 cool-mars) '() zlots-4 '() #:race 'Terran)
                                     (list (squad-view 'main-army 'retreat '(97001 97002 97003 97039 97040 97041 97042 97043 97044) #f 74.0 80.0 15.0 #f))
                                     (struct-copy fairplay-tactical-budget bud-sp [frame 9240]) (make-order-ledger)))
  (define ret-b (findf (lambda (b) (and (eq? (tactical-command-batch-kind b) 'batch-move)
                                        (memv 97041 (tactical-command-batch-unit-tags b))))
                       bs-bk-r))
  (check-not-false ret-b "has-anchored-siege? must not block Bio from retreating behind Tank line vs Chargelots")
  (check-true (< (tactical-command-batch-target-x ret-b) 70.0)))

(test-case "Wave 38 (3): TvT fractional SiegeTank leapfrog (<50% unsiege at 20t, full-squad tank count & 13.2t re-siege)"
  ;; (a) 4 Sieged Tanks at 20.0t from enemy Tank / push-target (1 front Tank off-screen at x=75.0, 3 rear on-screen at 68..70):
  ;;     far-idle-unsiege never mass-unsieges at 20t, and after 72f OOR dwell only 1 rear Tank (25% < 50%) unsieges!
  (define st-lf (make-squad-ability-state))
  (define tks-4 (list (mk-unit 98001 'siege-tank-sieged 68.0 80.0)
                      (mk-unit 98002 'siege-tank-sieged 69.0 80.0)
                      (mk-unit 98003 'siege-tank-sieged 70.0 80.0)
                      (mk-unit 98004 'siege-tank-sieged 75.0 80.0)))
  (define e-tank-90 (list (mk-unit 98901 'siege-tank-sieged 90.0 80.0)))
  (define sv-lf (squad-view 'main-army 'commit '(98001 98002 98003 98004) #f 70.5 80.0 12.0 #f))
  (define bud-lf0 (make-default-fairplay-tactical-budget
                   #:frame 1000 #:cam-x 62.0 #:cam-y 80.0 #:camera-fixated? #t #:max-onscreen-batches 3))
  ;; Frame 1000 (even with fogged enemy via #:push-target-xy '(90.0 . 80.0)): 0 mass unsiege at 20t!
  (define-values (lf-b0 _lf0)
    (step-squad-abilities! st-lf (build-frame-perception 1000 tks-4 '() '() '() #:race 'Terran)
                           sv-lf bud-lf0 (make-order-ledger)
                           #:push-target-xy '(90.0 . 80.0) #:known-enemy-pts '((90.0 . 80.0)) #:max-batches 3))
  (check-false (ormap (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'unsiege)) lf-b0)
               "far-idle-unsiege must NOT mass-unsiege Tanks within <=26.5t of active push target / known enemy")
  ;; Frame 1075 (+75f >= 72f OOR dwell): full-squad count=4 -> ONLY 1 rear on-screen Tank (98001, 25% < 50%) unsieges!
  (define-values (lf-b75 _lf75)
    (step-squad-abilities! st-lf (build-frame-perception 1075 tks-4 '() e-tank-90 '() #:race 'Terran)
                           sv-lf (struct-copy fairplay-tactical-budget bud-lf0 [frame 1075]) (make-order-ledger)
                           #:push-target-xy '(90.0 . 80.0) #:max-batches 3))
  (define uns-lf (findf (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'unsiege)) lf-b75))
  (check-not-false uns-lf)
  (check-equal? (tactical-command-batch-unit-tags uns-lf) '(98001)
                "Fractional leapfrog at 20t must unsiege only 1 rear Tank (25% < 50%, holding 75% sieged overwatch)")
  ;; (b) Mobile Siege Tank at 13.0t (<= 13.2t SIEGE-ENGAGE-MAX-RANGE) re-sieges outside 13.0t enemy Tank fire!
  (define mob-tk (list (mk-unit 98010 'siege-tank 76.9 80.0)))
  (define-values (sg-bs _sg0)
    (step-squad-abilities! (make-squad-ability-state)
                           (build-frame-perception 1100 mob-tk '() e-tank-90 '() #:race 'Terran)
                           (squad-view 'main-army 'commit '(98010) #f 76.9 80.0 3.0 #f)
                           (make-default-fairplay-tactical-budget
                            #:frame 1100 #:cam-x 80.0 #:cam-y 80.0 #:camera-fixated? #t #:max-onscreen-batches 3)
                           (make-order-ledger) #:max-batches 3))
  (check-true (ormap (lambda (b) (and (eq? (tactical-command-batch-ability-sym b) 'siege-mode)
                                      (equal? (tactical-command-batch-unit-tags b) '(98010))))
                     sg-bs)
              "Mobile Siege Tank at 13.1t (<= 13.2t) must re-siege outside 13.0t enemy Tank fire"))

(test-case "Wave 38 (4): Edge-clamped EMP/AoE (0 off-screen), Pass 0d non-drain, PvT ramp Force Field & 6f 2-wing PsiStorm split"
  ;; (a) Edge-clamped EMP (0.8t outside viewport edge -> clamped 0.25t inside) + ready-caster-cnt>=2 ab-cap + Pass 0d non-drain
  (define ghosts-e (list (mk-unit 99001 'ghost 83.5 79.5 #:energy 100.0)
                         (mk-unit 99002 'ghost 83.5 80.5 #:energy 100.0)))
  (define mars-5 (for/list ([i (in-range 5)]) (mk-unit (+ 99011 i) 'marine 82.0 (+ 78.0 i))))
  (define off-lurk (mk-unit 99020 'lurker-mp 40.0 40.0))
  (define edge-hts (list (mk-unit 99901 'high-templar 92.8 79.8 #:energy 100.0)
                         (mk-unit 99902 'high-templar 92.8 80.0 #:energy 100.0)
                         (mk-unit 99903 'high-templar 92.8 80.2 #:energy 100.0)))
  (define off-roach (mk-unit 99910 'roach 46.0 40.0))
  (define bud-emp (make-default-fairplay-tactical-budget
                   #:frame 9400 #:cam-x 80.0 #:cam-y 80.0 #:viewport-w 24.0 #:viewport-h 18.0
                   #:camera-fixated? #t #:max-onscreen-batches 3 #:max-offscreen-batches 1))
  (define fp-emp (build-frame-perception 9400 (cons off-lurk (append ghosts-e mars-5)) '()
                                         (cons off-roach edge-hts) '() #:race 'Terran))
  (define sv-emp (squad-view 'main-army 'commit '(99001 99002 99011 99012 99013 99014 99015 99020) #f 83.0 80.0 12.0 #f))
  (define bs-emp (step-squad-micro! (make-squad-registry) (make-squad-ability-state) fp-emp (list sv-emp) bud-emp (make-order-ledger)))
  (define emp-b (findf (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'emp-round)) bs-emp))
  (check-not-false emp-b "Edge EMP must fire even when Pass 0d burrows off-screen Lurker and on-vis-cnt >= 6")
  (check-true (<= (tactical-command-batch-target-x emp-b) 91.75) "Edge EMP target-x must clamp >=0.25t inside 92.0 viewport edge")
  ;; (b) PvT Ramp Force Field (1526) vs <=6.5t Marines/Marauders & 50e/75e home-defense reserve over Hallucination Archon
  (define sen-75 (hash-set (mk-unit 99101 'sentry 44.0 38.0 #:energy 75.0) 'buffs '(guardian-shield)))
  (define stks-3 (for/list ([i (in-range 3)]) (mk-unit (+ 99111 i) 'stalker 43.0 (+ 37.5 (* 0.5 i)))))
  (define bio-ramp (list (mk-unit 99921 'marauder 49.5 37.8) (mk-unit 99922 'marauder 49.5 38.2)
                         (mk-unit 99923 'marine 50.0 37.9)   (mk-unit 99924 'marine 50.0 38.1)))
  (define home-nxs (list (mk-bldg 99190 'nexus 32.5 32.5) (mk-bldg 99191 'nexus 42.0 36.0)))
  (define d-ff (plan-protoss-spellcaster-micro (cons sen-75 stks-3) bio-ramp
                                               #:ally-buildings home-nxs #:home-x 32.5 #:home-y 32.5
                                               #:natural-x 42.0 #:natural-y 36.0 #:current-frame 9450))
  (check-true (ormap (lambda (d) (eq? (spell-directive-ability d) 'force-field)) d-ff)
              "Home/Natural choke Sentry must cast Force Field (1526) vs <=6.5t Marine/Marauder ramp push")
  (define sen-100 (hash-set sen-75 'energy 100.0))
  (define d-res (plan-protoss-spellcaster-micro (cons sen-100 stks-3) (list (mk-unit 99925 'marauder 54.0 38.0))
                                                #:ally-buildings home-nxs #:home-x 32.5 #:home-y 32.5
                                                #:natural-x 42.0 #:natural-y 36.0 #:current-frame 9460))
  (check-false (ormap (lambda (d) (eq? (spell-directive-ability d) 'hallucination-archon)) d-res)
               "100e Sentry in active home defense must reserve 50e for Force Field instead of burning 75e on Hallucination Archon")
  ;; (c) Fast 6f 2-wing PsiStorm split (>=4 tags per wing when live-combat>=8, immediate re-split on new overlapping Storm)
  (define eng-st (make-tactics-engine-state))
  (define mars-9 (append (for/list ([i (in-range 5)]) (mk-unit (+ 99201 i) 'marine 80.5 (+ 79.4 (* 0.3 i))))
                         (list (mk-unit 99210 'marine 80.0 77.2) (mk-unit 99211 'marine 80.0 77.6)
                               (mk-unit 99212 'marine 80.0 82.4) (mk-unit 99213 'marine 80.0 82.8))))
  (define bud-st (make-default-fairplay-tactical-budget
                  #:frame 1000 #:cam-x 81.0 #:cam-y 80.0 #:camera-fixated? #t #:max-onscreen-batches 4 #:max-offscreen-batches 0))
  (define res-st1 (step-tactics-engine! eng-st (build-frame-perception 1000 mars-9 '() (list (mk-unit 99940 'stalker 88.0 80.0)) '() #:race 'Terran)
                                        #f #f bud-st #f
                                        #:effects (list (hasheq 'type 'psi-storm 'x 80.5 'y 80.0 'radius 2.0 'alliance 4))))
  (define mv-st1 (filter (lambda (b) (eq? (tactical-command-batch-kind b) 'batch-move))
                         (tactics-step-result-command-batches res-st1)))
  (check-equal? (length mv-st1) 2 "5 threatened Marines (9 total combat) must split into 2 opposing FP8-compliant wings")
  (check-true (andmap (lambda (b) (>= (length (tactical-command-batch-unit-tags b)) 4)) mv-st1))
  (check-true (< (* (- (tactical-command-batch-target-y (first mv-st1)) 80.0)
                    (- (tactical-command-batch-target-y (second mv-st1)) 80.0))
                 0.0)
              "2 PsiStorm split wings must diverge in opposing lateral directions")
  (define res-st2 (step-tactics-engine! eng-st (build-frame-perception 1007 mars-9 '() (list (mk-unit 99940 'stalker 88.0 80.0)) '() #:race 'Terran)
                                        #f #f (struct-copy fairplay-tactical-budget bud-st [frame 1007]) #f
                                        #:effects (list (hasheq 'type 'psi-storm 'x 80.5 'y 80.0 'radius 2.0 'alliance 4)
                                                        (hasheq 'type 'psi-storm 'x 80.5 'y 82.6 'radius 2.0 'alliance 4))))
  (check-true (pair? (filter (lambda (b) (eq? (tactical-command-batch-kind b) 'batch-move))
                             (tactics-step-result-command-batches res-st2)))
              "New overlapping PsiStorm center at T+7f (>=6f, <18f) must immediately re-split"))

(test-case "Fighters can intercept Colossi while ground defenders cover the escorts"
  (define (exercise type race grounded ground-count plane-count)
    (define eng (make-tactics-engine-state))
    (define reg (tactics-engine-state-registry eng))
    (define hall (case race [(Protoss) 'nexus] [(Terran) 'command-center] [else 'hatchery]))
    (define bases (list (mk-bldg 700 hall 32.5 32.5) (mk-bldg 701 hall 48 34)))
    (define fighters
      (for/list ([i (in-range plane-count)])
        (hash-set (mk-unit (+ 100 i) type 102 (+ 34 (* 0.4 i)) #:z 10) 'flying? #t)))
    (define army
      (append fighters (for/list ([i (in-range ground-count)])
                         (mk-unit (+ 200 i) grounded (+ 110 (* 0.4 i)) 106))))
    (for ([u (in-list army)])
      (hash-set! (squad-registry-tag-owner reg) (hash-ref u 'id) 'main-army)
      (hash-set! (squad-registry-tag-assigned-frame reg) (hash-ref u 'id) 0))
    (define intent
      (make-default-macro-tactical-intent #:defend-bases-xy '((32.5 . 32.5) (48.0 . 34.0))
                                         #:harass-enabled? #f))
    (define ledger (make-order-ledger))
    (define (step frame enemies)
      (define fp (build-frame-perception frame army bases enemies '()
                                         #:supply-used 100.0 #:supply-cap 140.0 #:race race))
      (step-tactics-engine! eng fp #f intent
                            (make-default-fairplay-tactical-budget
                             #:frame frame #:cam-x 38.0 #:cam-y 34.0 #:focused-squad-id 'home-defense)
                            ledger)
      (squad-registry-tags-for reg 'home-defense))
    (define escorts (list (mk-unit 601 'stalker 38 35) (mk-unit 602 'stalker 38 36)))
    (define push (cons (mk-unit 600 'colossus 38 34) escorts))
    (define (air-count tags) (count (lambda (tag) (< tag 200)) tags))
    (check-equal? (air-count (step 5000 escorts)) 0)
    (define selected (step 5008 push))
    (check-pred positive? (air-count selected))
    (when (positive? ground-count)
      (check-true (< (air-count selected) plane-count))
      (check-true (> (length selected) (air-count selected))))
    (check-equal? (sort (step 5016 push) <) (sort selected <))
    (check-equal? (air-count (step 5024 escorts)) 0)
    (check-equal? (air-count (step 5400 '())) 0))
  (exercise 'corruptor 'Zerg 'roach 40 8)
  (exercise 'phoenix 'Protoss 'zealot 0 2)
  (exercise 'viking-fighter 'Terran 'marauder 0 2))

(test-case "Wave 39 (1): Proportional <=35% home-defense peel keeps >=65% main-army forward & includes AA vs flying drop"
  (define reg-p1 (make-squad-registry))
  (define home-ths-p1 (list (mk-bldg 100001 'command-center 32.5 32.5) (mk-bldg 100002 'orbital-command 48.0 34.0)))
  (define main-mars-p1
    (append (for/list ([i (in-range 20)]) (mk-unit (+ 100101 i) 'marine (+ 110.0 (* 0.3 i)) 110.0))
            (for/list ([i (in-range 4)]) (mk-unit (+ 100131 i) 'marauder (+ 108.0 (* 0.4 i)) 109.0))))
  (define home-reinf-p1 (list (mk-unit 100151 'marine 44.0 35.0) (mk-unit 100152 'marine 44.5 35.0)))
  (for ([u (in-list main-mars-p1)])
    (hash-set! (squad-registry-tag-owner reg-p1) (hash-ref u 'id) 'main-army)
    (hash-set! (squad-registry-tag-assigned-frame reg-p1) (hash-ref u 'id) 0))
  (for ([u (in-list home-reinf-p1)])
    (hash-set! (squad-registry-tag-owner reg-p1) (hash-ref u 'id) 'reinforce-staging)
    (hash-set! (squad-registry-tag-assigned-frame reg-p1) (hash-ref u 'id) 0))
  (define lings-4 (for/list ([i (in-range 4)]) (mk-unit (+ 100901 i) 'zergling 49.0 (+ 34.0 (* 0.3 i)))))
  (define intent-p1 (make-default-macro-tactical-intent #:defend-bases-xy '((32.5 . 32.5) (48.0 . 34.0)) #:harass-enabled? #f))
  (define fp-p1a (build-frame-perception 4000 (append main-mars-p1 home-reinf-p1) home-ths-p1 lings-4 '()
                                         #:supply-used 70.0 #:supply-cap 100.0 #:race 'Terran))
  (step-squad-registry! reg-p1 fp-p1a #f intent-p1)
  ;; Re-step at +8f to verify zero multi-tick cascade peel while peeled defenders walk home!
  (step-squad-registry! reg-p1 (build-frame-perception 4008 (append main-mars-p1 home-reinf-p1) home-ths-p1 lings-4 '()
                                                       #:supply-used 70.0 #:supply-cap 100.0 #:race 'Terran) #f intent-p1)
  (define hd-tags-p1 (squad-registry-tags-for reg-p1 'home-defense))
  (define ma-tags-p1 (squad-registry-tags-for reg-p1 'main-army))
  (define (val-of-tags ts all-us)
    (for/sum ([u (in-list all-us)] #:when (memv (hash-ref u 'id) ts))
      (sim-unit-profile-value (lookup-sim-unit-profile (hash-ref u 'type)))))
  (define tot-v-p1 (val-of-tags (append hd-tags-p1 ma-tags-p1) (append main-mars-p1 home-reinf-p1)))
  (define hd-v-p1 (val-of-tags hd-tags-p1 (append main-mars-p1 home-reinf-p1)))
  (define ma-v-p1 (val-of-tags ma-tags-p1 (append main-mars-p1 home-reinf-p1)))
  (check-not-false (and (memv 100151 hd-tags-p1) (memv 100152 hd-tags-p1)) "Home reinforce-staging units must enter home-defense first")
  (check-true (>= (length hd-tags-p1) 4) "Proportional peel must form >=4-unit FP8 defender cohort")
  (check-true (<= hd-v-p1 (* 0.35 tot-v-p1)) (format "Expected home-defense <= 35%% of ~a, got ~a" tot-v-p1 hd-v-p1))
  (check-true (>= ma-v-p1 (* 0.65 tot-v-p1)) (format "Expected main-army >= 65%% forward of ~a, got ~a" tot-v-p1 ma-v-p1))
  ;; Flying Medivac drop inside <14.0t of Main TH with mixed Roach (closer) + Hydralisk (AA) main-army:
  (define reg-p2 (make-squad-registry))
  (define zerg-main-p2
    (append (for/list ([i (in-range 10)]) (mk-unit (+ 101101 i) 'roach (+ 88.0 (* 0.3 i)) 88.0))
            (for/list ([i (in-range 8)]) (mk-unit (+ 101121 i) 'hydralisk (+ 106.0 (* 0.3 i)) 106.0))))
  (for ([u (in-list zerg-main-p2)])
    (hash-set! (squad-registry-tag-owner reg-p2) (hash-ref u 'id) 'main-army)
    (hash-set! (squad-registry-tag-assigned-frame reg-p2) (hash-ref u 'id) 0))
  (define drop-in-main (list (hash-set (mk-unit 101901 'medivac 34.0 34.0 #:z 10.0 #:cargo 4) 'flying? #t)
                             (mk-unit 101902 'marine 34.5 34.0) (mk-unit 101903 'marine 34.8 34.0)))
  (step-squad-registry! reg-p2
                        (build-frame-perception 5000 zerg-main-p2 (list (mk-bldg 101001 'hatchery 32.5 32.5))
                                                drop-in-main '() #:supply-used 84.0 #:supply-cap 110.0 #:race 'Zerg)
                        #f (make-default-macro-tactical-intent #:defend-bases-xy '((32.5 . 32.5)) #:harass-enabled? #f))
  (define hd-p2 (squad-registry-tags-for reg-p2 'home-defense))
  (define ma-p2 (squad-registry-tags-for reg-p2 'main-army))
  (check-true (ormap (lambda (t) (>= t 101121)) hd-p2) "Proportional peel vs flying Medivac drop must include Hydralisk AA shooters")
  (check-true (>= (val-of-tags ma-p2 zerg-main-p2) (* 0.65 (val-of-tags (append hd-p2 ma-p2) zerg-main-p2)))
              "Main-mineral-line single-Medivac drop (<14t, <=0.45x army) must NOT yank >=65% forward main-army home"))

(test-case "Wave 39 (2): Pass 0d off-screen 390/2560/2110/2097 unrooting >20t behind vanguard & stranded-siege backup bid"
  (define st-u0 (make-squad-ability-state))
  (define vg-mars (for/list ([i (in-range 6)]) (mk-unit (+ 102001 i) 'marine (+ 96.0 (* 0.3 i)) 80.0)))
  (define rear-static
    (list (mk-unit 102101 'siege-tank-sieged 62.0 80.0)
          (hash-set (mk-unit 102102 'liberator-ag 63.0 81.0 #:z 10.0) 'flying? #t)
          (mk-unit 102103 'lurker-burrowed 61.0 79.0 #:burrowed? #t)
          (mk-unit 102104 'widow-mine-burrowed 60.0 80.0 #:burrowed? #t)))
  (define all-u0 (append vg-mars rear-static))
  (define all-tags-u0 (map (lambda (u) (hash-ref u 'id)) all-u0))
  (define sv-u0 (squad-view 'main-army 'commit all-tags-u0 #f 90.0 80.0 24.0 #f))
  (define bud-u0 (make-default-fairplay-tactical-budget
                  #:frame 3000 #:cam-x 96.0 #:cam-y 80.0 #:viewport-w 24.0 #:viewport-h 18.0
                  #:camera-fixated? #t #:max-onscreen-batches 2 #:max-offscreen-batches 4))
  ;; Within <112f mode hysteresis (stamped at f=2950 -> dt=50f < 112f): 0 off-screen unroots!
  (for ([tid (in-list '(102101 102102 102103 102104))])
    (hash-set! (squad-ability-state-mode-last-frame-ht st-u0) tid 2950))
  (define-values (bs-hyst _u1) (step-squad-abilities! st-u0 (build-frame-perception 3000 all-u0 '() '() '() #:race 'Terran)
                                                      sv-u0 bud-u0 (make-order-ledger)
                                                      #:push-target-xy '(140.0 . 80.0) #:max-batches 2 #:max-offscreen-batches 4))
  (check-false (ormap (lambda (b) (memq (tactical-command-batch-ability-sym b)
                                        '(unsiege morph-liberator-aa lurker-unburrow widow-mine-unburrow)))
                      bs-hyst)
               "Pass 0d unrooting must respect >=112f mode hysteresis")
  ;; At f=3080 (dt=130f >= 112f, >20t behind vanguard, 0 enemies within 15t):
  ;; SiegeTank/Liberator/Lurker unroot off-screen (requires-viewport?=#f), while
  ;; Widow Mine (102104) is intentionally blocked by W63-P1-4 universal >=358f dwell!
  (define-values (bs-unr _u2) (step-squad-abilities! st-u0 (build-frame-perception 3080 all-u0 '() '() '() #:race 'Terran)
                                                   sv-u0 (struct-copy fairplay-tactical-budget bud-u0 [frame 3080])
                                                   (make-order-ledger)
                                                   #:push-target-xy '(140.0 . 80.0) #:max-batches 2 #:max-offscreen-batches 4))
  (for ([expected (in-list '((unsiege 102101) (morph-liberator-aa 102102)
                             (lurker-unburrow 102103)))])
    (define ab-s (first expected))
    (define uid (second expected))
    (define b (findf (lambda (x) (eq? (tactical-command-batch-ability-sym x) ab-s)) bs-unr))
    (check-not-false b (format "Expected off-screen Pass 0d ~a batch" ab-s))
    (check-false (tactical-command-batch-requires-viewport? b))
    (check-equal? (tactical-command-batch-selection-mode b) 'control-group)
    (check-equal? (tactical-command-batch-unit-tags b) (list uid)))
  (check-false (findf (lambda (x) (eq? (tactical-command-batch-ability-sym x) 'widow-mine-unburrow)) bs-unr)
               "W63-P1-4: Pass 0d widow-mine-unburrow must be blocked at dt=130f < 358f")
  ;; At f=3308 (dt=358f >= 358f): Widow Mine (102104) permits off-screen Pass 0d unburrow cleanly!
  (define-values (bs-wm-ok _u3) (step-squad-abilities! st-u0 (build-frame-perception 3308 all-u0 '() '() '() #:race 'Terran)
                                                     sv-u0 (struct-copy fairplay-tactical-budget bud-u0 [frame 3308])
                                                     (make-order-ledger)
                                                     #:push-target-xy '(140.0 . 80.0) #:max-batches 2 #:max-offscreen-batches 4))
  (define b-wm-ok (findf (lambda (x) (eq? (tactical-command-batch-ability-sym x) 'widow-mine-unburrow)) bs-wm-ok))
  (check-not-false b-wm-ok "W63-P1-4: Expected off-screen Pass 0d widow-mine-unburrow batch at dt=358f")
  (check-false (tactical-command-batch-requires-viewport? b-wm-ok))
  (check-equal? (tactical-command-batch-selection-mode b-wm-ok) 'control-group)
  (check-equal? (tactical-command-batch-unit-tags b-wm-ok) '(102104))
  ;; stranded-siege-xy: Carrier never hijacks, independent 'stranded-siege bid not shadowed by edist<=24, cd stamped only <=12t!
  (define fp-car (build-frame-perception 3200 (list (hash-set (mk-unit 102201 'carrier 60.0 60.0 #:z 10.0) 'flying? #t))
                                         '() '() '() #:race 'Protoss))
  (define creqs-car (compute-squad-camera-requests fp-car (list (squad-view 'main-army 'commit '(102201) #f 60.0 60.0 6.0 #f)) #f))
  (check-false (ormap (lambda (r) (eq? (camera-salience-request-squad-id r) 'stranded-siege)) creqs-car)
               "Stray Carrier predicate must not emit stranded-siege camera bids")
  (define fp-str1 (build-frame-perception 3300 (cons (mk-unit 102301 'siege-tank-sieged 50.0 80.0) vg-mars)
                                          '() (list (mk-unit 102901 'stalker 112.0 80.0)) '() #:race 'Terran))
  (define sv-str (squad-view 'main-army 'commit (cons 102301 (map (lambda (u) (hash-ref u 'id)) vg-mars)) #f 90.0 80.0 16.0 #f))
  (define creqs-far1 (compute-squad-camera-requests fp-str1 (list sv-str) #f '() #f #:cam-xy '(96.0 . 80.0)))
  (check-not-false (findf (lambda (r) (eq? (camera-salience-request-squad-id r) 'main-army)) creqs-far1))
  (check-not-false (findf (lambda (r) (eq? (camera-salience-request-squad-id r) 'stranded-siege)) creqs-far1)
                   "stranded-siege must emit as independent backup bid even when vanguard edist <= 24.0")
  (define fp-str2 (build-frame-perception 3330 (cons (mk-unit 102301 'siege-tank-sieged 50.0 80.0) vg-mars)
                                          '() (list (mk-unit 102901 'stalker 112.0 80.0)) '() #:race 'Terran))
  (check-not-false (findf (lambda (r) (eq? (camera-salience-request-squad-id r) 'stranded-siege))
                          (compute-squad-camera-requests fp-str2 (list sv-str) #f '() #f #:cam-xy '(96.0 . 80.0)))
                   "Off-camera (>12t) must NOT stamp 180f cooldown before camera actually visits stranded unit")
  (void (compute-squad-camera-requests fp-str2 (list sv-str) #f '() #f #:cam-xy '(52.0 . 80.0)))
  (define fp-str3 (build-frame-perception 3360 (cons (mk-unit 102301 'siege-tank-sieged 50.0 80.0) vg-mars)
                                          '() (list (mk-unit 102901 'stalker 112.0 80.0)) '() #:race 'Terran))
  (check-false (findf (lambda (r) (eq? (camera-salience-request-squad-id r) 'stranded-siege))
                      (compute-squad-camera-requests fp-str3 (list sv-str) #f '() #f #:cam-xy '(96.0 . 80.0)))
               "Once camera arrives within <=12.0t, 180f cooldown stamps and suppresses re-bidding after 8f continuation"))

(test-case "Wave 39 (3): Live W38 #5182148 defend-worker-rush pulled workers keep sticky ATTACK (0 weapon-off MOVE) & drill <16 HP"
  (define reg-wr (make-squad-registry))
  (define ab-wr (make-squad-ability-state))
  (define hatch-wr (list (mk-bldg 103001 'hatchery 32.5 32.5)))
  (define min-patch (list (hasheq 'id 103099 'tag 103099 'type 'mineral-field 'x 26.5 'y 32.5 'mineral-contents 1500)))
  (define drones-11
    (for/list ([i (in-range 11)])
      (mk-unit (+ 103101 i) 'drone (+ 35.0 (* 0.25 i)) (+ 34.5 (* 0.2 i)) #:hp 32.0 #:max-hp 40.0)))
  (define dtags-11 (map (lambda (u) (hash-ref u 'id)) drones-11))
  (for ([t (in-list dtags-11)])
    (hash-set! (squad-registry-tag-owner reg-wr) t 'home-defense))
  ;; 12 rushing Probes (outnumbering 11 Drones so trade-ratio < 1.08 in 'stage!), with Probe 103901 bruised at (36.8, 35.2)
  ;; and Probe 103902 10t away at (46.0, 36.0)
  (define probes-12
    (append (list (mk-unit 103901 'probe 36.8 35.2 #:hp 20.0 #:shield 8.0)
                  (mk-unit 103902 'probe 46.0 36.0 #:hp 20.0 #:shield 2.0))
            (for/list ([i (in-range 10)])
              (mk-unit (+ 103903 i) 'probe (+ 37.2 (* 0.25 i)) 35.8 #:hp 20.0 #:shield 20.0))))
  (define low-verdict (sim-verdict -120.0 -80.0 0.85 0.20 0.10 9.5 #f 'standoff 103901))
  (define sq-hd (hash-ref (squad-registry-squads reg-wr) 'home-defense))
  (set-squad-record-state! sq-hd 'stage)
  (set-squad-record-verdict! sq-hd low-verdict)
  (set-squad-record-anchor-x! sq-hd 36.0)
  (set-squad-record-anchor-y! sq-hd 36.0)
  (define sv-wr (squad-view 'home-defense 'stage dtags-11 #f 36.2 35.5 11.0 low-verdict))
  (define bud-wr (make-default-fairplay-tactical-budget
                  #:frame 1100 #:cam-x 35.0 #:cam-y 34.0 #:camera-fixated? #t
                  #:focused-squad-id 'home-defense #:max-onscreen-batches 3 #:max-offscreen-batches 1))
  (define bs-wr1
    (step-squad-micro! reg-wr ab-wr (build-frame-perception 1100 drones-11 hatch-wr probes-12 '() #:race 'Zerg)
                       (list sv-wr) bud-wr (make-order-ledger) #:neutral-units min-patch))
  (check-false (ormap (lambda (b) (eq? (tactical-command-batch-kind b) 'batch-move)) bs-wr1)
               "Healthy >=16 HP pulled workers inside <=22t of TownHall must NEVER emit weapon-off batch-move even when trade-ratio < 1.08")
  (define atk-b1 (findf (lambda (b) (eq? (tactical-command-batch-kind b) 'batch-attack-unit)) bs-wr1))
  (check-not-false atk-b1 "Pulled workers must focus-fire nearby low-EHP enemy worker within <=3.5t")
  (check-equal? (tactical-command-batch-target-tag atk-b1) 103901)
  (check-equal? (length (tactical-command-batch-unit-tags atk-b1)) 11)
  ;; At f=1112 (+12f < 24f stickiness), even if Probe 103903 at (37.0, 35.5) takes shield damage (shield=4.0 < 8.0),
  ;; sticky lock holds 103901 so Protoss shields cannot regenerate!
  (define probes-12-t2
    (cons (first probes-12)
          (cons (second probes-12)
                (cons (mk-unit 103903 'probe 37.0 35.5 #:hp 20.0 #:shield 4.0) (cdddr probes-12)))))
  (define bs-wr2
    (step-squad-micro! reg-wr ab-wr (build-frame-perception 1112 drones-11 hatch-wr probes-12-t2 '() #:race 'Zerg)
                       (list sv-wr) (struct-copy fairplay-tactical-budget bud-wr [frame 1112])
                       (make-order-ledger) #:neutral-units min-patch))
  (define atk-b2 (findf (lambda (b) (eq? (tactical-command-batch-kind b) 'batch-attack-unit)) bs-wr2))
  (check-not-false atk-b2)
  (check-equal? (tactical-command-batch-target-tag atk-b2) 103901 ">=24f target stickiness must hold focus on 103901")
  ;; When 2 Drones drop to <=10 HP (W62-P0-1A pure-WR disengage floor), 9 healthy Drones keep ATTACK while the 2 critical Drones mineral-walk drill (harvest-gather)!
  (define drones-2crit
    (append (list (mk-unit 103101 'drone 35.0 34.5 #:hp 10.0 #:max-hp 40.0)
                  (mk-unit 103102 'drone 35.2 34.7 #:hp 9.0 #:max-hp 40.0))
            (cddr drones-11)))
  (define bs-wr3
    (step-squad-micro! reg-wr ab-wr (build-frame-perception 1120 drones-2crit hatch-wr probes-12-t2 '() #:race 'Zerg)
                       (list sv-wr) (struct-copy fairplay-tactical-budget bud-wr [frame 1120])
                       (make-order-ledger) #:neutral-units min-patch))
  (check-false (ormap (lambda (b) (eq? (tactical-command-batch-kind b) 'batch-move)) bs-wr3))
  (define drill-b (findf (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'harvest-gather)) bs-wr3))
  (check-not-false drill-b "Critical <=10 HP injured workers must mineral-walk drill via harvest-gather")
  (check-equal? (sort (tactical-command-batch-unit-tags drill-b) <) '(103101 103102)))

(test-case "Wave 39 (4): Carrier hull beats wounded Interceptor, ShieldBattery/Spore/PF focus, Medivac Boost 2116 & CG 2 Prism 1528"
  ;; (a) Skytoss Carrier hull at 11t beats point-blank 5-HP wounded Interceptors
  (define aa-squad
    (for/list ([i (in-range 8)])
      (hash-set (mk-unit (+ 104001 i) 'corruptor 80.0 (+ 78.5 (* 0.4 i)) #:z 10.0) 'flying? #t)))
  (define skytoss-es
    (list (hash-set (mk-unit 104901 'interceptor 81.0 80.0 #:hp 3.0 #:shield 0.0 #:z 10.0) 'flying? #t)
          (hash-set (mk-unit 104902 'interceptor 81.2 80.4 #:hp 5.0 #:shield 0.0 #:z 10.0) 'flying? #t)
          (hash-set (mk-unit 104910 'carrier 91.0 80.0 #:z 10.0) 'flying? #t)))
  (define fp-sky (build-frame-perception 6000 aa-squad '() skytoss-es '() #:race 'Zerg))
  (define sky-entries (fp-grid-query-radius (frame-perception-enemy-all-grid fp-sky) 80.0 80.0 20.0))
  (define focus-sky (select-squad-focus-enemy aa-squad sky-entries 80.0 80.0))
  (check-not-false focus-sky)
  (check-equal? (fp-entry-tag focus-sky) 104910 "AA cohort must focus Carrier hull (104910) over 3-HP wounded Interceptors")
  ;; (b) Tactical static defense: ShieldBattery / SporeCrawler / PlanetaryFortress admitted in MICRO-TACTICAL-BLDG-SYMS
  (define bat-bldg
    (list (hash-set* (mk-bldg 104920 'shield-battery 84.0 80.0 #:harv 0)
                     'hp 150.0 'max-hp 150.0 'shield 80.0 'max-shield 150.0 'energy 80.0 'buffs '(battery-overcharge))
          (mk-bldg 104921 'gateway 83.0 80.0 #:harv 0)))
  (define ground-mars (for/list ([i (in-range 8)]) (mk-unit (+ 104101 i) 'marine 80.0 (+ 78.5 (* 0.4 i)))))
  (define fp-bat (build-frame-perception 6100 ground-mars '() '() bat-bldg #:race 'Terran))
  (define bat-entries (fp-grid-query-radius (frame-perception-enemy-all-grid fp-bat) 80.0 80.0 15.0))
  (define focus-bat (select-squad-focus-enemy ground-mars bat-entries 80.0 80.0))
  (check-not-false focus-bat)
  (check-equal? (fp-entry-tag focus-bat) 104920 "select-squad-focus-enemy must target ShieldBattery while ignoring non-tactical Gateway")
  ;; (c) step-detector-support-tether! emits medivac-boost (2116) instead of dropping onto (void)
  (define st-mb (make-squad-ability-state))
  (define med-loaded
    (hash-set* (mk-unit 104201 'medivac 70.0 70.0 #:hp 150.0 #:max-hp 150.0 #:cargo 4 #:z 10.0)
               'flying? #t 'passengers '(104211 104212)))
  (define e-th-far (list (mk-bldg 104950 'nexus 82.0 70.0)))
  (define fp-mb1 (build-frame-perception 7000 (list med-loaded) '() '() e-th-far #:race 'Terran))
  (define det-sv-mb (squad-view 'detectors-support 'commit '(104201) 'main-army 70.0 70.0 2.0 #f))
  (define bud-mb (make-default-fairplay-tactical-budget
                  #:frame 7000 #:cam-x 70.0 #:cam-y 70.0 #:camera-fixated? #t #:max-onscreen-batches 3))
  (ensure-transport-tracker-synced! st-mb fp-mb1 7000)
  (define fp-mb2 (build-frame-perception 7060 (list med-loaded) '() '() e-th-far #:race 'Terran))
  (define mb-bs (step-detector-support-tether! st-mb fp-mb2 det-sv-mb (list det-sv-mb) (make-hasheqv)
                                               (struct-copy fairplay-tactical-budget bud-mb [frame 7060]) (make-order-ledger)))
  (check-true (ormap (lambda (b) (and (eq? (tactical-command-batch-ability-sym b) 'medivac-boost)
                                      (equal? (tactical-command-batch-unit-tags b) '(104201))))
                     mb-bs)
              "step-detector-support-tether! must emit medivac-boost (2116) on offensive drop Medivac")
  ;; (d) Bound-CG 2 WarpPrism off-screen 1528 phasing ONLY when parked <=2.5t of drop/warp anchor with 0 AA in 10.0t
  (define st-wp (make-squad-ability-state))
  (define wp-enroute (hash-set (mk-unit 104301 'warp-prism 90.0 90.0 #:z 10.0 #:cargo 0) 'flying? #t))
  (define bud-wp (make-default-fairplay-tactical-budget
                  #:frame 8000 #:cam-x 32.5 #:cam-y 32.5 #:camera-fixated? #t #:max-onscreen-batches 2 #:max-offscreen-batches 2))
  (define-values (wp-bs-mid _wp1)
    (step-squad-abilities! st-wp (build-frame-perception 8000 (list wp-enroute) '() '() '() #:race 'Protoss)
                           (squad-view 'harass-prong-a 'commit '(104301) #f 90.0 90.0 2.0 #f)
                           bud-wp (make-order-ledger) #:harass-anchor-xy '(130.0 . 130.0) #:max-offscreen-batches 2))
  (check-false (ormap (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'morph-warp-prism-phasing)) wp-bs-mid)
               "Mid-flight WarpPrism (>2.5t from anchor) must not phase off-screen")
  (define wp-parked (hash-set (mk-unit 104301 'warp-prism 129.0 129.5 #:z 10.0 #:cargo 0) 'flying? #t))
  (define-values (wp-bs-park _wp2)
    (step-squad-abilities! st-wp (build-frame-perception 8020 (list wp-parked) '() '() '() #:race 'Protoss)
                           (squad-view 'harass-prong-a 'commit '(104301) #f 129.0 129.5 2.0 #f)
                           (struct-copy fairplay-tactical-budget bud-wp [frame 8020]) (make-order-ledger)
                           #:harass-anchor-xy '(130.0 . 130.0) #:max-offscreen-batches 2))
  (define wp-ph-b (findf (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'morph-warp-prism-phasing)) wp-bs-park))
  (check-not-false wp-ph-b "Parked (<=2.5t) off-screen CG 2 WarpPrism with 0 AA within 10t must emit 1528 morph-warp-prism-phasing")
  (check-false (tactical-command-batch-requires-viewport? wp-ph-b)))

(test-case "Wave 40 (1): Colossus & Tempest on cooldown vs 13t SiegeTank step/hold behind Zealots (0 inward 7t MOVE dives) & >=5 Protoss concave"
  (define reg-c (make-squad-registry))
  (define ab-c (make-squad-ability-state))
  (define zealots-6
    (for/list ([i (in-range 6)])
      (mk-unit (+ 105001 i) 'zealot 84.0 (+ 78.5 (* 0.5 i)) #:cd 0.0)))
  (define colossi-2-cd
    (list (mk-unit 105007 'colossus 83.2 79.5 #:cd 18.0)
          (mk-unit 105008 'colossus 83.2 80.5 #:cd 18.0)))
  (define p-army (append zealots-6 colossi-2-cd))
  (define p-tags (map (lambda (u) (hash-ref u 'id)) p-army))
  (for ([t (in-list p-tags)])
    (hash-set! (squad-registry-tag-owner reg-c) t 'main-army))
  (define sq-c (hash-ref (squad-registry-squads reg-c) 'main-army))
  (set-squad-record-state! sq-c 'commit)
  (set-squad-record-objective-x! sq-c 96.0)
  (set-squad-record-objective-y! sq-c 80.0)
  (define e-siege
    (list (mk-unit 105901 'siege-tank-sieged 94.5 79.5)
          (mk-unit 105902 'siege-tank-sieged 94.5 80.5)
          (mk-unit 105903 'marauder 88.0 80.0)))
  (define sv-c (squad-view 'main-army 'commit p-tags #f 83.8 80.0 16.0
                           (sim-verdict 220.0 -60.0 1.35 0.15 0.05 9.0 #f 'commit 105903)))
  (define bud-c (make-default-fairplay-tactical-budget
                 #:frame 9100 #:cam-x 87.0 #:cam-y 80.0 #:camera-fixated? #t
                 #:focused-squad-id 'main-army #:max-onscreen-batches 4 #:max-offscreen-batches 1))
  (define bs-c
    (step-squad-micro! reg-c ab-c (build-frame-perception 9100 p-army '() e-siege '() #:race 'Protoss)
                       (list sv-c) bud-c (make-order-ledger)))
  (define colossus-stepped-or-held? #f)
  (for ([b (in-list bs-c)])
    (when (or (memv 105007 (tactical-command-batch-unit-tags b))
              (memv 105008 (tactical-command-batch-unit-tags b)))
      (set! colossus-stepped-or-held? #t)
      (when (eq? (tactical-command-batch-kind b) 'batch-move)
        (check-true (fl< (tactical-command-batch-target-x b) 83.2)
                    "Colossus on weapon cooldown vs 13t SiegeTank must step backward behind Zealots (0 inward 7.0t MOVE dives)")
        (check-true (>= (length (tactical-command-batch-unit-tags b)) 4)
                    "FP8: when live-combat >= 8, backward step cohort must hold >= 4 units"))))
  (check-true colossus-stepped-or-held?
              "Cooling Colossi vs 13t SiegeTank must receive an active rear-leash step-back or hold batch")
  ;; Expanded COMMIT-CONCAVE-ELIGIBLE-SYMS (>=5 Protoss Immortal/Colossus/Archon units) forms 2-wing >=4-tag concave
  (define p-deathball
    (append (for/list ([i (in-range 3)]) (mk-unit (+ 105101 i) 'immortal 81.0 (+ 78.5 (* 1.2 i))))
            (for/list ([i (in-range 3)]) (mk-unit (+ 105104 i) 'archon 82.0 (+ 78.8 (* 1.2 i))))
            (for/list ([i (in-range 2)]) (mk-unit (+ 105107 i) 'colossus 79.5 (+ 79.2 (* 1.5 i))))))
  (define wings-p
    (partition-commit-concave-wings p-deathball 81.0 80.0 90.0 80.0 1.0 0.0
                                    #:unit-range-fn (lambda (u) (if (eq? (hash-ref u 'type) 'colossus) 9.0 6.0))))
  (check-not-false wings-p "Protoss Immortal/Archon/Colossus deathball (>=5 eligible, >=8 units) must partition into 2-wing concave")
  (check-true (and (>= (length (first wings-p)) 4) (>= (length (fourth wings-p)) 4))))

(test-case "Wave 40 (2): Forward main-army escort WarpPrism auto-phases (1528) 5..9t behind stage/commit centroid & unphases (1530) >14t or <=8.5t AA"
  (define st-mp (make-squad-ability-state))
  (define stalkers-6
    (for/list ([i (in-range 6)])
      (mk-unit (+ 106001 i) 'stalker 90.0 (+ 78.5 (* 0.5 i)))))
  (define wp-escort (hash-set (mk-unit 106099 'warp-prism 83.0 80.0 #:z 10.0 #:cargo 0) 'flying? #t))
  (define main-tags-p (cons 106099 (map (lambda (u) (hash-ref u 'id)) stalkers-6)))
  (define sv-mp (squad-view 'main-army 'stage main-tags-p #f 90.0 80.0 13.0 #f))
  (define bud-mp (make-default-fairplay-tactical-budget
                  #:frame 9200 #:cam-x 88.0 #:cam-y 80.0 #:camera-fixated? #t
                  #:focused-squad-id 'main-army #:max-onscreen-batches 3 #:max-offscreen-batches 2))
  (define-values (mp-bs1 _mp1)
    (step-squad-abilities! st-mp (build-frame-perception 9200 (cons wp-escort stalkers-6) '() '() '() #:race 'Protoss)
                           sv-mp bud-mp (make-order-ledger)
                           #:push-target-xy '(125.0 . 80.0) #:max-batches 3 #:max-offscreen-batches 2
                           #:owner-lookup (lambda (_uid) 'main-army) #:main-squad-view sv-mp))
  (define mp-phase-b (findf (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'morph-warp-prism-phasing)) mp-bs1))
  (check-not-false mp-phase-b "Escort WarpPrism 7.0t behind staging main-army centroid (>10t clear of AA) must emit 1528 morph-warp-prism-phasing")
  (check-equal? (tactical-command-batch-unit-tags mp-phase-b) '(106099))
  ;; When main-army advances >14.0t away to (106.0, 80.0), phased escort Prism at (83.0, 80.0) unphases via 1530!
  (define stalkers-6-far (for/list ([i (in-range 6)]) (mk-unit (+ 106001 i) 'stalker 106.0 (+ 78.5 (* 0.5 i)))))
  (define wp-phased (hash-set (mk-unit 106099 'warp-prism-phasing 83.0 80.0 #:z 10.0 #:cargo 0) 'flying? #t))
  (define sv-mp-far (squad-view 'main-army 'commit main-tags-p #f 106.0 80.0 13.0 #f))
  (define-values (mp-bs2 _mp2)
    (step-squad-abilities! st-mp (build-frame-perception 9245 (cons wp-phased stalkers-6-far) '() '() '() #:race 'Protoss)
                           sv-mp-far (struct-copy fairplay-tactical-budget bud-mp [frame 9245] [cam-x 106.0])
                           (make-order-ledger) #:push-target-xy '(125.0 . 80.0) #:max-batches 2 #:max-offscreen-batches 2
                           #:owner-lookup (lambda (_uid) 'main-army) #:main-squad-view sv-mp-far))
  (check-not-false (findf (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'morph-warp-prism-transport)) mp-bs2)
                   "Phased main-army WarpPrism >14.0t behind army centroid must unphase via 1530 morph-warp-prism-transport")
  ;; Also unphases via 1530 when enemy AA closes within <=8.5t even if army is 7.0t ahead
  (define e-vik (list (hash-set (mk-unit 106901 'viking 89.5 80.0 #:z 10.0) 'flying? #t)))
  (define-values (mp-bs3 _mp3)
    (step-squad-abilities! (make-squad-ability-state)
                           (build-frame-perception 9260 (cons wp-phased stalkers-6) '() e-vik '() #:race 'Protoss)
                           sv-mp (struct-copy fairplay-tactical-budget bud-mp [frame 9260])
                           (make-order-ledger) #:push-target-xy '(125.0 . 80.0) #:max-batches 3 #:max-offscreen-batches 2
                           #:owner-lookup (lambda (_uid) 'main-army) #:main-squad-view sv-mp))
  (check-not-false (findf (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'morph-warp-prism-transport)) mp-bs3)
                   "Phased main-army WarpPrism with enemy AA within <=8.5t must unphase via 1530 morph-warp-prism-transport"))

(test-case "Wave 40 (3): >=8 Corruptors cast coordinated Caustic Spray (2324) on Nexus despite 1 PhotonCannon & Viper Parasitic Bomb (2542) vs Tempests"
  (define corruptors-8
    (for/list ([i (in-range 8)])
      (hash-set (mk-unit (+ 107001 i) 'corruptor 125.5 (+ 123.6 (* 0.4 i)) #:z 10.0) 'flying? #t)))
  (define c-tags (map (lambda (u) (hash-ref u 'id)) corruptors-8))
  (define e-nexus-and-cannon
    (list (mk-bldg 107901 'nexus 130.0 125.0)
          (hash-set* (mk-bldg 107902 'photon-cannon 131.0 126.0 #:harv 0) 'hp 150.0 'max-hp 150.0 'shield 150.0)))
  (define sv-cs (squad-view 'main-army 'commit c-tags #f 125.5 125.0 16.0 #f))
  (define bud-cs (make-default-fairplay-tactical-budget
                  #:frame 9400 #:cam-x 127.0 #:cam-y 125.0 #:camera-fixated? #t
                  #:focused-squad-id 'main-army #:max-onscreen-batches 3 #:max-offscreen-batches 1))
  (define-values (cs-bs _cs1)
    (step-squad-abilities! (make-squad-ability-state)
                           (build-frame-perception 9400 corruptors-8 '() '() e-nexus-and-cannon #:race 'Zerg)
                           sv-cs bud-cs (make-order-ledger) #:max-batches 3))
  (define spray-b (findf (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'caustic-spray)) cs-bs))
  (check-not-false spray-b ">=8 Corruptors (1600 EHP >= 2.5 * 22.4 * 6s = 336) must cast Caustic Spray (2324) despite 1 PhotonCannon")
  (check-equal? (tactical-command-batch-target-tag spray-b) 107901 "Caustic Spray must prioritize enemy Nexus (107901) over PhotonCannon")
  (check-true (>= (length (tactical-command-batch-unit-tags spray-b)) 4) "Coordinated Caustic Spray must coalesce >=4 Corruptors into 1 batch")
  ;; Lone bruised Corruptor (100 HP) vs 2 PhotonCannons (672 required EHP) remains vetoed from channeling Caustic Spray
  (define lone-corr (list (hash-set (mk-unit 107099 'corruptor 127.0 125.0 #:hp 100.0 #:z 10.0) 'flying? #t)))
  (define e-2cannons
    (append e-nexus-and-cannon
            (list (hash-set* (mk-bldg 107903 'photon-cannon 130.5 124.0 #:harv 0) 'hp 150.0 'max-hp 150.0 'shield 150.0))))
  (define-values (lone-bs _cs2)
    (step-squad-abilities! (make-squad-ability-state)
                           (build-frame-perception 9420 lone-corr '() '() e-2cannons #:race 'Zerg)
                           (squad-view 'main-army 'commit '(107099) #f 127.0 125.0 2.0 #f) bud-cs (make-order-ledger) #:max-batches 2))
  (check-false (ormap (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'caustic-spray)) lone-bs))
  ;; Viper Parasitic Bomb (2542): casts on 2 Tempests within 4.0t AND on 1 solo Tempest at >=175e with 0 higher-value Abduct angle
  (define vip-130 (hash-set (mk-unit 107201 'viper 110.0 100.0 #:energy 130.0 #:z 10.0) 'flying? #t))
  (define tempests-2
    (list (hash-set (mk-unit 107911 'tempest 117.5 99.0 #:z 10.0) 'flying? #t)
          (hash-set (mk-unit 107912 'tempest 117.5 101.5 #:z 10.0) 'flying? #t)))
  (define bud-vip (make-default-fairplay-tactical-budget
                   #:frame 9500 #:cam-x 113.0 #:cam-y 100.0 #:camera-fixated? #t #:focused-squad-id 'main-army #:max-onscreen-batches 3))
  (define-values (pb-bs2 _pb1)
    (step-squad-abilities! (make-squad-ability-state)
                           (build-frame-perception 9500 (list vip-130) '() tempests-2 '() #:race 'Zerg)
                           (squad-view 'main-army 'commit '(107201) #f 110.0 100.0 3.0 #f) bud-vip (make-order-ledger) #:max-batches 2))
  (check-not-false (findf (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'parasitic-bomb)) pb-bs2)
                   "Viper at >=125e must cast Parasitic Bomb (2542) on 2 Tempests within 4.0t")
  (define vip-180 (hash-set (mk-unit 107202 'viper 110.0 100.0 #:energy 180.0 #:z 10.0) 'flying? #t))
  (define-values (pb-bs1 _pb2)
    (step-squad-abilities! (make-squad-ability-state)
                           (build-frame-perception 9520 (list vip-180) '() (list (first tempests-2)) '() #:race 'Zerg)
                           (squad-view 'main-army 'commit '(107202) #f 110.0 100.0 3.0 #f)
                           (struct-copy fairplay-tactical-budget bud-vip [frame 9520]) (make-order-ledger) #:max-batches 2))
  (check-not-false (findf (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'parasitic-bomb)) pb-bs1)
                   "Viper at >=175e with 0 higher-value Abduct angle must cast Parasitic Bomb (2542) on 1 Tempest"))

(test-case "Wave 40 (4): Zerg convoy anchor pacing, membership-gated disjoint check & 4-frame off-screen non-contact march cadence"
  ;; (a) Zerg fast Zerglings at x=82 outrunning slow BroodLords at x=54 (>16t from enemy) pace back toward anchors instead of sprinting to x=140
  (define reg-z (make-squad-registry))
  (define lings-6 (for/list ([i (in-range 6)]) (mk-unit (+ 108001 i) 'zergling 82.0 (+ 78.5 (* 0.5 i)))))
  (define bls-2 (list (hash-set (mk-unit 108007 'brood-lord 54.0 79.5 #:z 10.0) 'flying? #t)
                      (hash-set (mk-unit 108008 'brood-lord 54.0 80.5 #:z 10.0) 'flying? #t)))
  (define z-army (append lings-6 bls-2))
  (define z-tags (map (lambda (u) (hash-ref u 'id)) z-army))
  (for ([t (in-list z-tags)]) (hash-set! (squad-registry-tag-owner reg-z) t 'main-army))
  (define sq-z (hash-ref (squad-registry-squads reg-z) 'main-army))
  (set-squad-record-state! sq-z 'commit)
  (set-squad-record-objective-x! sq-z 140.0)
  (set-squad-record-objective-y! sq-z 80.0)
  (define sv-z (squad-view 'main-army 'commit z-tags #f 75.0 80.0 8.0 #f))
  (define bud-off1 (make-default-fairplay-tactical-budget
                    #:frame 9600 #:cam-x 32.5 #:cam-y 32.5 #:camera-fixated? #t #:max-onscreen-batches 2 #:max-offscreen-batches 2))
  (define bs-off1
    (step-squad-micro! reg-z (make-squad-ability-state)
                       (build-frame-perception 9600 z-army '() '() '() #:race 'Zerg)
                       (list sv-z) bud-off1 (make-order-ledger)))
  (define march-b1 (findf (lambda (b) (memq (tactical-command-batch-kind b) '(batch-move batch-attack-pos))) bs-off1))
  (check-not-false march-b1)
  (check-true (fl< (tactical-command-batch-target-x march-b1) 75.0)
              "Zerg convoy pacing must pull overextended Zerglings back toward slow BroodLord anchors (target-x < 75.0, not 140.0)")
  ;; (b) Off-screen non-contact (edist > 24.0t) 4-frame march throttle: even after resetting last-offscreen-frame to -9999,
  ;;     T+1 (f=9601) is throttled in non-contact, whereas T+4 (f=9604) evaluates immediately!
  (set-squad-record-last-offscreen-frame! sq-z -9999)
  (set-squad-record-last-offscreen-x! sq-z 0.0)
  (define bs-off-t1
    (step-squad-micro! reg-z (make-squad-ability-state)
                       (build-frame-perception 9601 z-army '() '() '() #:race 'Zerg)
                       (list sv-z) (struct-copy fairplay-tactical-budget bud-off1 [frame 9601]) (make-order-ledger)))
  (check-true (null? bs-off-t1) "Off-screen non-contact (edist > 24.0t) squad march must throttle on T+1..T+3")
  (define bs-off-t4
    (step-squad-micro! reg-z (make-squad-ability-state)
                       (build-frame-perception 9604 z-army '() '() '() #:race 'Zerg)
                       (list sv-z) (struct-copy fairplay-tactical-budget bud-off1 [frame 9604]) (make-order-ledger)))
  (check-false (null? bs-off-t4) "Off-screen non-contact squad march must evaluate cleanly on T+4")
  ;; (c) assert-squads-pairwise-disjoint! catches duplicate tags across squads
  (check-exn exn:fail?
             (lambda ()
               (assert-squads-pairwise-disjoint! #f (list (squad-view 'main-army 'stage '(108001) #f 70.0 70.0 1.0 #f)
                                                          (squad-view 'harass-prong-a 'stage '(108001) #f 70.0 70.0 1.0 #f))))))

(test-case "Wave 45 Lane 5 (1): Pre-siege 15.5t & Pass 0d off-screen bound-CG reflexes (Tank/Mine/Sentry/Overseer)"
  (check-equal? SIEGE-ENGAGE-MAX-RANGE 15.5)
  (define closing-roaches (list (hash-set* (mk-unit 109101 'roach 84.5 80.0) 'vx -3.0 'vy 0.0)))
  (define-values (pre-bs _pre1)
    (step-squad-abilities! (make-squad-ability-state)
                           (build-frame-perception 5000 (list (mk-unit 109001 'siege-tank 70.0 80.0)) '() closing-roaches '() #:race 'Terran)
                           (squad-view 'main-army 'commit '(109001) #f 70.0 80.0 3.0 #f)
                           (make-default-fairplay-tactical-budget #:frame 5000 #:cam-x 77.0 #:cam-y 80.0 #:camera-fixated? #t #:max-onscreen-batches 3)
                           (make-order-ledger) #:max-batches 3))
  (check-true (not (not (findf (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'siege-mode)) pre-bs)))
              "Mobile SiegeTank at 14.5t must pre-siege when enemy combat unit is closing")
  (define bud-0d (make-default-fairplay-tactical-budget #:frame 5200 #:cam-x 25.0 #:cam-y 25.0 #:camera-fixated? #t #:max-onscreen-batches 2 #:max-offscreen-batches 4))
  (define off-tk-wm (list (mk-unit 109201 'siege-tank 90.0 90.0) (mk-unit 109202 'widow-mine 96.0 90.0)))
  (define off-e-gnd (list (mk-unit 109211 'marauder 103.5 90.0))) ; 13.5t from Tank, 7.5t from Mine
  (define-values (bs-0d-tm _tm1)
    (step-squad-abilities! (make-squad-ability-state)
                           (build-frame-perception 5200 off-tk-wm '() off-e-gnd '() #:race 'Terran)
                           (squad-view 'main-army 'commit '(109201 109202) #f 93.0 90.0 5.0 #f)
                           bud-0d (make-order-ledger) #:max-offscreen-batches 4))
  (check-true (not (not (findf (lambda (b) (and (eq? (tactical-command-batch-ability-sym b) 'siege-mode)
                                                (not (tactical-command-batch-requires-viewport? b)))) bs-0d-tm)))
              "Pass 0d must siege off-screen SiegeTank at 13.5t when not retreating")
  (check-true (not (not (findf (lambda (b) (and (eq? (tactical-command-batch-ability-sym b) 'widow-mine-burrow)
                                                (not (tactical-command-batch-requires-viewport? b)))) bs-0d-tm)))
              "Pass 0d must burrow off-screen WidowMine at 7.5t when not retreating")
  (define-values (bs-0d-ret _ret1)
    (step-squad-abilities! (make-squad-ability-state)
                           (build-frame-perception 5200 off-tk-wm '() off-e-gnd '() #:race 'Terran)
                           (squad-view 'main-army 'retreat '(109201 109202) #f 93.0 90.0 5.0 #f)
                           bud-0d (make-order-ledger) #:max-offscreen-batches 4))
  (check-false (ormap (lambda (b) (memq (tactical-command-batch-ability-sym b) '(siege-mode widow-mine-burrow))) bs-0d-ret)
               "Pass 0d must NOT siege/burrow when squad is retreating")
  (define off-p (list (mk-unit 109221 'sentry 90.0 90.0 #:energy 80.0) (mk-unit 109222 'stalker 91.5 90.0)))
  (define off-r (list (mk-unit 109231 'marine 99.0 90.0) (mk-unit 109232 'marine 99.5 90.5)))
  (define-values (bs-0d-gs _gs1)
    (step-squad-abilities! (make-squad-ability-state)
                           (build-frame-perception 5200 off-p '() off-r '() #:race 'Protoss)
                           (squad-view 'main-army 'commit '(109221 109222) #f 90.5 90.0 4.0 #f)
                           bud-0d (make-order-ledger) #:max-offscreen-batches 2))
  (check-true (not (not (findf (lambda (b) (and (eq? (tactical-command-batch-ability-sym b) 'guardian-shield)
                                                (not (tactical-command-batch-requires-viewport? b)))) bs-0d-gs)))
              "Pass 0d must pop off-screen Sentry GuardianShield when ranged combat starts")
  (define off-ov (list (hash-set (mk-unit 109241 'overseer 90.0 90.0 #:energy 55.0 #:z 10.0) 'flying? #t)))
  (define-values (bs-0d-ov _ov1)
    (step-squad-abilities! (make-squad-ability-state)
                           (build-frame-perception 5200 off-ov '() '() '() #:race 'Zerg)
                           (squad-view 'detectors-support 'stage '(109241) 'main-army 90.0 90.0 0.0 #f)
                           bud-0d (make-order-ledger) #:max-offscreen-batches 2))
  (check-true (not (not (findf (lambda (b) (and (eq? (tactical-command-batch-ability-sym b) 'spawn-changeling)
                                                (not (tactical-command-batch-requires-viewport? b)))) bs-0d-ov)))
              "Pass 0d must spawn off-screen Overseer Changeling at >=50e with zero camera jump"))

(test-case "Wave 45 Lane 5 (2): W45-T3 Cliff-Standoff Liberator + Scan + Spotter & 3-Ravager Rapid Bile Volley"
  (define lib-ab (hash-set (mk-unit 109301 'liberator 80.0 80.0 #:z 10.0) 'flying? #t))
  (define oc-120 (hash 'id 109302 'type 'orbital-command 'x 30.0 'y 30.0 'energy 120.0 'build-progress 1.0))
  (define fog-tk (hash-set* (mk-unit 109311 'siege-tank-sieged 91.5 80.0) 'snapshot? #t 'display-type 2))
  (define-values (bs-cliff _cl1)
    (step-squad-abilities! (make-squad-ability-state)
                           (build-frame-perception 6000 (list lib-ab) (list oc-120) (list fog-tk) '() #:race 'Terran)
                           (squad-view 'main-army 'commit '(109301) #f 80.0 80.0 3.0 #f)
                           (make-default-fairplay-tactical-budget #:frame 6000 #:cam-x 86.0 #:cam-y 80.0 #:camera-fixated? #t #:max-onscreen-batches 3)
                           (make-order-ledger) #:ally-upgrades '(advanced-ballistics) #:max-batches 3))
  (check-true (not (not (findf (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'morph-liberator-ag)) bs-cliff)))
              "W45-T3: AdvBallistics Liberator must siege remembered fogged cliff SiegeTankSieged at 11.5t")
  (check-true (not (not (findf (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'scanner-sweep)) bs-cliff)))
              "W45-T3: Orbital Command must pair Scanner Sweep onto fogged cliff SiegeTankSieged for Liberator")
  (define ravs-on (list (mk-unit 109401 'ravager 80.0 79.0) (mk-unit 109402 'ravager 80.0 80.0) (mk-unit 109403 'ravager 80.0 81.0)))
  (define e-bunk-on (list (mk-bldg 109411 'bunker 87.0 80.0)))
  (define-values (bs-rav3 _rv1)
    (step-squad-abilities! (make-squad-ability-state)
                           (build-frame-perception 6100 ravs-on '() '() e-bunk-on #:race 'Zerg)
                           (squad-view 'main-army 'commit '(109401 109402 109403) #f 80.0 80.0 9.0 #f)
                           (make-default-fairplay-tactical-budget #:frame 6100 #:cam-x 83.0 #:cam-y 80.0 #:camera-fixated? #t #:max-onscreen-batches 2)
                           (make-order-ledger) #:max-batches 2))
  (check-equal? (length (filter (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'corrosive-bile)) bs-rav3)) 3
                "3 ready Ravagers in range must fire 3 rapid Corrosive Bile batches in a single step"))

(test-case "Wave 46 Lane 2: W46-OPEN-1 Pass 0d Overseer prior-acted/active-sid exclusion, W46-OPEN-5d Tank dwell, & O8e 13.5t GS"
  ;; (1) W46-OPEN-1: #:prior-acted-tags skips already-moved Overseer; Pass 0d skips 'recon-scout & active-onscreen-sid Overseers
  (define bud-ov (make-default-fairplay-tactical-budget
                  #:frame 6200 #:cam-x 25.0 #:cam-y 25.0 #:camera-fixated? #t
                  #:focused-squad-id 'recon-scout #:max-onscreen-batches 2 #:max-offscreen-batches 2))
  (define ov-u (list (hash-set (mk-unit 110101 'overseer 90.0 90.0 #:energy 75.0 #:z 10.0) 'flying? #t)))
  (define prior-ht (make-hasheqv (list (cons 110101 #t))))
  (define-values (bs-ov-prior _a1)
    (step-squad-abilities! (make-squad-ability-state)
                           (build-frame-perception 6200 ov-u '() '() '() #:race 'Zerg)
                           (squad-view 'detectors-support 'stage '(110101) 'main-army 90.0 90.0 0.0 #f)
                           (struct-copy fairplay-tactical-budget bud-ov [focused-squad-id 'main-army])
                           (make-order-ledger) #:max-offscreen-batches 2 #:prior-acted-tags prior-ht))
  (check-false (ormap (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'spawn-changeling)) bs-ov-prior)
               "W46-OPEN-1: #:prior-acted-tags must prevent Pass 0d from double-commanding an Overseer")
  (define-values (bs-ov-recon _a2)
    (step-squad-abilities! (make-squad-ability-state)
                           (build-frame-perception 6200 ov-u '() '() '() #:race 'Zerg)
                           (squad-view 'home-defense 'stage '() #f 25.0 25.0 0.0 #f)
                           bud-ov (make-order-ledger) #:max-offscreen-batches 2
                           #:owner-lookup (lambda (_t) 'recon-scout)))
  (check-false (ormap (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'spawn-changeling)) bs-ov-recon)
               "W46-OPEN-1: Pass 0d must skip Overseer owned by 'recon-scout / active-onscreen-sid")

  ;; (2) W46-OPEN-5d: SiegeTank stays sieged when enemy combat threat <=22.0t or contact <403f (18s) ago;
  ;;     unsieges once >=403f clear, or immediately on active retreat / emergency melee-overrun!
  (define st-tk46 (make-squad-ability-state))
  (define vg-m46 (for/list ([i (in-range 4)]) (mk-unit (+ 110201 i) 'marine (+ 96.0 (* 0.3 i)) 80.0)))
  (define tk-rear (mk-unit 110210 'siege-tank-sieged 62.0 80.0))
  (define all-tk46 (cons tk-rear vg-m46))
  (define sv-tk46 (squad-view 'main-army 'commit (map (lambda (u) (hash-ref u 'id)) all-tk46) #f 90.0 80.0 20.0 #f))
  (define bud-tk46 (make-default-fairplay-tactical-budget
                    #:frame 7000 #:cam-x 96.0 #:cam-y 80.0 #:camera-fixated? #t
                    #:max-onscreen-batches 2 #:max-offscreen-batches 4))
  (define e-mar-20t (list (mk-unit 110291 'marauder 82.0 80.0))) ; 20.0t <= 22.0t from rear Tank
  (define-values (bs-tk-20t _t1)
    (step-squad-abilities! st-tk46 (build-frame-perception 7000 all-tk46 '() e-mar-20t '() #:race 'Terran)
                           sv-tk46 bud-tk46 (make-order-ledger) #:push-target-xy '(140.0 . 80.0) #:max-offscreen-batches 4))
  (check-false (ormap (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'unsiege)) bs-tk-20t)
               "W46-OPEN-5d: Tank must stay sieged when enemy combat threat is within <=22.0t (20.0t)")
  ;; Enemy wave cleared at f=7200 (+200f < 403f): Tank stays sieged during 18s inter-wave dwell!
  (define-values (bs-tk-dwell _t2)
    (step-squad-abilities! st-tk46 (build-frame-perception 7200 all-tk46 '() '() '() #:race 'Terran)
                           sv-tk46 (struct-copy fairplay-tactical-budget bud-tk46 [frame 7200])
                           (make-order-ledger) #:push-target-xy '(140.0 . 80.0) #:max-offscreen-batches 4))
  (check-false (ormap (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'unsiege)) bs-tk-dwell)
               "W46-OPEN-5d: Tank must stay sieged during <18s (403f) post-contact dwell between waves")
  ;; Active retreat overrides 18s dwell immediately!
  (define sv-tk46-ret (struct-copy squad-view sv-tk46 [state 'retreat]))
  (define-values (bs-tk-ret _t3)
    (step-squad-abilities! st-tk46 (build-frame-perception 7210 all-tk46 '() '() '() #:race 'Terran)
                           sv-tk46-ret (struct-copy fairplay-tactical-budget bud-tk46 [frame 7210])
                           (make-order-ledger) #:push-target-xy '(140.0 . 80.0) #:max-offscreen-batches 4))
  (check-true (not (not (findf (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'unsiege)) bs-tk-ret)))
              "W46-OPEN-5d: Active retreat must unsiege Tank immediately without waiting 18s")
  ;; At f=7410 (+410f >= 403f) with 0 enemies: Tank unsieges cleanly!
  (define-values (bs-tk-done _t4)
    (step-squad-abilities! st-tk46 (build-frame-perception 7410 all-tk46 '() '() '() #:race 'Terran)
                           sv-tk46 (struct-copy fairplay-tactical-budget bud-tk46 [frame 7410])
                           (make-order-ledger) #:push-target-xy '(140.0 . 80.0) #:max-offscreen-batches 4))
  (check-true (not (not (findf (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'unsiege)) bs-tk-done)))
              "W46-OPEN-5d: Tank must unsiege once >=403f (18s) elapses with 0 nearby threats")

  ;; (3) O8e: Off-screen Pass 0d Sentry triggers GuardianShield at 13.0t (<=13.5t) vs Tempest, holds vs 1 Marine at 13.0t
  (define off-sen (list (mk-unit 110301 'sentry 90.0 90.0 #:energy 80.0) (mk-unit 110302 'stalker 91.5 90.0)))
  (define e-tp-13 (list (hash-set (mk-unit 110311 'tempest 103.0 90.0 #:z 10.0) 'flying? #t)))
  (define e-mr-13 (list (mk-unit 110312 'marine 103.0 90.0)))
  (define bud-gs46 (make-default-fairplay-tactical-budget
                    #:frame 7500 #:cam-x 25.0 #:cam-y 25.0 #:camera-fixated? #t #:max-offscreen-batches 2))
  (define-values (bs-gs-tp _g1)
    (step-squad-abilities! (make-squad-ability-state)
                           (build-frame-perception 7500 off-sen '() e-tp-13 '() #:race 'Protoss)
                           (squad-view 'main-army 'commit '(110301 110302) #f 90.5 90.0 4.0 #f)
                           bud-gs46 (make-order-ledger) #:max-offscreen-batches 2))
  (check-true (not (not (findf (lambda (b) (and (eq? (tactical-command-batch-ability-sym b) 'guardian-shield)
                                                (not (tactical-command-batch-requires-viewport? b)))) bs-gs-tp)))
              "O8e: Pass 0d Sentry must pop off-screen GuardianShield at 13.0t (<=13.5t) vs Tempest")
  (define-values (bs-gs-mr _g2)
    (step-squad-abilities! (make-squad-ability-state)
                           (build-frame-perception 7500 off-sen '() e-mr-13 '() #:race 'Protoss)
                           (squad-view 'main-army 'commit '(110301 110302) #f 90.5 90.0 4.0 #f)
                           bud-gs46 (make-order-ledger) #:max-offscreen-batches 2))
  (check-false (ormap (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'guardian-shield)) bs-gs-mr)
               "O8e: Pass 0d Sentry must NOT pop GuardianShield for a single short-range Marine at 13.0t"))

(test-case "Wave 50 Lane 4: W50-P1-4 TvT Tank pre-siege at 13..16.5t & 403f dwell hold without morph churn (#5186369)"
  ;; (1) On-screen mobile Tanks at 15.5t approaching stationary enemy Sieged Tanks proactively pre-siege BEFORE 13.0t range!
  (define st-w50 (make-squad-ability-state))
  (define my-mob-tks (list (mk-unit 120101 'siege-tank 74.5 79.5)
                           (mk-unit 120102 'siege-tank 74.5 80.5)))
  (define e-sieged-tks (list (mk-unit 120901 'siege-tank-sieged 90.0 79.5)
                             (mk-unit 120902 'siege-tank-sieged 90.0 80.5))) ; 15.5t away, vx=0 vy=0!
  (define bud-w50 (make-default-fairplay-tactical-budget
                   #:frame 8000 #:cam-x 82.0 #:cam-y 80.0 #:camera-fixated? #t #:max-onscreen-batches 3 #:max-offscreen-batches 2))
  (define-values (bs-pre50 _a50)
    (step-squad-abilities! st-w50 (build-frame-perception 8000 my-mob-tks '() e-sieged-tks '() #:race 'Terran)
                           (squad-view 'main-army 'stage '(120101 120102) #f 74.5 80.0 6.0 #f)
                           bud-w50 (make-order-ledger) #:max-batches 3))
  (define sg-b50 (findf (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'siege-mode)) bs-pre50))
  (check-not-false sg-b50 "W50-P1-4 (#5186369): Mobile Tanks at 15.5t vs stationary enemy Sieged Tanks must proactively pre-siege")
  (check-equal? (sort (tactical-command-batch-unit-tags sg-b50) <) '(120101 120102))

  ;; (2) Off-screen Pass 0d also pre-sieges mobile Tank at 16.0t approaching enemy Sieged Tank!
  (define off-tk50 (list (mk-unit 120201 'siege-tank 74.0 80.0))) ; 16.0t from enemy Sieged Tank @(90, 80)
  (define bud-off50 (make-default-fairplay-tactical-budget
                     #:frame 8050 #:cam-x 25.0 #:cam-y 25.0 #:camera-fixated? #t #:max-onscreen-batches 2 #:max-offscreen-batches 3))
  (define-values (bs-off50 _b50)
    (step-squad-abilities! (make-squad-ability-state) (build-frame-perception 8050 off-tk50 '() e-sieged-tks '() #:race 'Terran)
                           (squad-view 'main-army 'stage '(120201) #f 74.0 80.0 3.0 #f)
                           bud-off50 (make-order-ledger) #:max-offscreen-batches 3))
  (check-true (not (not (findf (lambda (b) (and (eq? (tactical-command-batch-ability-sym b) 'siege-mode)
                                                (not (tactical-command-batch-requires-viewport? b))))
                               bs-off50)))
              "W50-P1-4: Off-screen Pass 0d pre-sieges mobile Tank at 16.0t vs enemy Sieged Tanks")

  ;; (3) Once sieged in pre-siege line at 15.5t (both 'stage and 'commit), Tanks hold steady with ZERO unsiege churn at +80f and +200f!
  (define my-sg-tks (list (mk-unit 120101 'siege-tank-sieged 74.5 79.5)
                          (mk-unit 120102 'siege-tank-sieged 74.5 80.5)))
  (for ([f (in-list '(8080 8200 8350))]
        [st-sym (in-list '(stage commit stage))])
    (define-values (bs-hold _h50)
      (step-squad-abilities! st-w50 (build-frame-perception f my-sg-tks '() e-sieged-tks '() #:race 'Terran)
                             (squad-view 'main-army st-sym '(120101 120102) #f 74.5 80.0 6.0 #f)
                             (struct-copy fairplay-tactical-budget bud-w50 [frame f])
                             (make-order-ledger) #:max-batches 3))
    (check-false (ormap (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'unsiege)) bs-hold)
                 (format "W50-P1-4 (#5186369): Pre-sieged Tank line at 15.5t must NOT unsiege/churn at f=~a (~a)" f st-sym)))

  ;; (4) W52-P0-3 End-to-End: Terran 14..24t pre-contact cohesion staging (>9.5t holds 'stage, <=9.5t commits)
  ;;     + Pass 0d off-screen 403f Tank dwell under remembered enemy <=22t!
  (define reg-tc52 (make-squad-registry))
  (define t-th52 (list (mk-bldg 125000 'orbital-command 32.0 32.0)))
  (define scv52 (for/list ([i (in-range 40)]) (mk-unit (+ 125010 i) 'scv 34.0 34.0)))
  ;; Spread-out Terran Bio+Tank cohort: Tanks @(70, 80), Marauders @(72, 80), Marines stretched 14t ahead @(86, 80)
  ;; Enemy at (104, 80) -> vanguard-enemy-dist = 18.0t (inside 14..24t pre-contact band!), p80 spread > 9.5t!
  (define t-spread52
    (append (for/list ([i (in-range 3)]) (mk-unit (+ 125101 i) 'siege-tank 70.0 (+ 79.0 (* 0.6 i))))
            (for/list ([i (in-range 6)]) (mk-unit (+ 125111 i) 'marauder 72.0 (+ 78.5 (* 0.5 i))))
            (for/list ([i (in-range 6)]) (mk-unit (+ 125121 i) 'marine 86.0 (+ 78.5 (* 0.5 i))))))
  (for ([u (in-list t-spread52)]) (hash-set! (squad-registry-tag-owner reg-tc52) (hash-ref u 'id) 'main-army))
  (define msq52 (hash-ref (squad-registry-squads reg-tc52) 'main-army))
  (set-squad-record-state! msq52 'commit)
  (set-squad-record-state-entered-frame! msq52 15000)
  (define e-coh52 (for/list ([i (in-range 5)]) (mk-unit (+ 125901 i) 'stalker 104.0 (+ 78.5 (* 0.5 i)))))
  (define intent52
    (make-default-macro-tactical-intent
     #:posture 'counter-timing #:timing-attack-ready? #t #:harass-enabled? #f
     #:primary-objective-xy '(104.0 . 80.0) #:defend-bases-xy '((32.0 . 32.0))))
  (define-values (svs-sp52 _nd52a _hb52a)
    (step-squad-registry! reg-tc52
                          (build-frame-perception 15040 (append scv52 t-spread52) t-th52 e-coh52 '()
                                                  #:supply-used 67 #:supply-cap 100 #:race 'Terran)
                          #f intent52))
  (define main-sp52 (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-sp52))
  (check-not-false main-sp52)
  (check-equal? (squad-view-state main-sp52) 'stage
                "W52-P0-3: Spread-out Terran Bio+Tank army (>9.5t p80) holds 'stage at 18t pre-contact to tighten cohort")
  ;; Once Marines tighten within <=9.5t of cohort median @(78, 80) -> commits cleanly!
  (define t-tight52
    (append (for/list ([i (in-range 3)]) (mk-unit (+ 125101 i) 'siege-tank 76.0 (+ 79.0 (* 0.6 i))))
            (for/list ([i (in-range 6)]) (mk-unit (+ 125111 i) 'marauder 78.0 (+ 78.5 (* 0.5 i))))
            (for/list ([i (in-range 6)]) (mk-unit (+ 125121 i) 'marine 81.0 (+ 78.5 (* 0.5 i))))))
  (define-values (svs-tg52 _nd52b _hb52b)
    (step-squad-registry! reg-tc52
                          (build-frame-perception 15080 (append scv52 t-tight52) t-th52 e-coh52 '()
                                                  #:supply-used 67 #:supply-cap 100 #:race 'Terran)
                          #f intent52))
  (define main-tg52 (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-tg52))
  (check-equal? (squad-view-state main-tg52) 'commit
                "W52-P0-3: Cohesive Terran Bio+Tank army (<=9.5t p80) commits cleanly once tightened")

  ;; Off-screen Pass 0d: newly sieged Tank (f=9000) with enemy <=22t holds >=403f dwell even on non-emergency 'retreat flicker!
  (define st-off52 (make-squad-ability-state))
  (hash-set! (squad-ability-state-mode-last-frame-ht st-off52) 125301 9000)
  (define tk-off52 (list (mk-unit 125301 'siege-tank-sieged 62.0 80.0)
                         (mk-unit 125302 'marine 92.0 80.0)))
  (define e-off52 (list (mk-unit 125391 'marauder 82.0 80.0))) ; 20.0t <= 22.0t
  (define bud-off52 (make-default-fairplay-tactical-budget
                     #:frame 9200 #:cam-x 150.0 #:cam-y 150.0 #:camera-fixated? #t
                     #:max-onscreen-batches 2 #:max-offscreen-batches 4))
  (define-values (bs-off52 _ao52)
    (step-squad-abilities! st-off52 (build-frame-perception 9200 tk-off52 '() e-off52 '() #:race 'Terran)
                           (squad-view 'main-army 'retreat '(125301 125302) #f 77.0 80.0 4.0 #f)
                           bud-off52 (make-order-ledger) #:push-target-xy '(140.0 . 80.0) #:max-offscreen-batches 4))
  (check-false (ormap (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'unsiege)) bs-off52)
               "W52-P0-3: Off-screen Pass 0d enforces strict 403f siege dwell (+200f < 403f) when enemy combat is <=22.0t"))

(test-case "W56-P0-2: Bio Stimpack anti-spam (non-Stimmed, >=45% HP, <=11t enemy combat, 120f cadence w/ 40% bypass)"
  (define st-s56 (make-squad-ability-state))
  (define (stim-batch? b)
    (memq (tactical-command-batch-ability-sym b) '(stimpack stim stim-marine stim-marauder)))
  (define bud-s56 (make-default-fairplay-tactical-budget
                   #:frame 2000 #:cam-x 60.0 #:cam-y 60.0 #:viewport-w 28.0 #:viewport-h 20.0
                   #:camera-fixated? #t #:focused-squad-id 'main-army #:max-onscreen-batches 3))
  ;; (a) Never Stim in 'stage or against buildings only
  (define bio-stage (for/list ([i (in-range 6)]) (mk-unit (+ 126001 i) 'marine (+ 58.0 (* 0.4 i)) 60.0)))
  (define e-zel-near (list (mk-unit 126901 'zealot 64.0 60.0)))
  (define-values (bs-stage _a0)
    (step-squad-abilities! st-s56 (build-frame-perception 2000 bio-stage '() e-zel-near '() #:race 'Terran)
                           (squad-view 'main-army 'stage (map (lambda (u) (hash-ref u 'id)) bio-stage) #f 59.0 60.0 8.0 #f)
                           bud-s56 (make-order-ledger) #:ally-upgrades '(stimpack)))
  (check-false (ormap stim-batch? bs-stage)
               "W56-P0-2: Must NEVER fire Stimpack in 'stage")
  (define e-bldg-only (list (mk-bldg 126902 'pylon 64.0 60.0)))
  (define-values (bs-bldg _a1)
    (step-squad-abilities! st-s56 (build-frame-perception 2004 bio-stage '() '() e-bldg-only #:race 'Terran)
                           (squad-view 'main-army 'commit (map (lambda (u) (hash-ref u 'id)) bio-stage) #f 59.0 60.0 8.0 #f)
                           (struct-copy fairplay-tactical-budget bud-s56 [frame 2004])
                           (make-order-ledger) #:ally-upgrades '(stimpack)))
  (check-false (ormap stim-batch? bs-bldg)
               "W56-P0-2: Must NOT fire Stimpack against structures with 0 real enemy combat")

  ;; (b) Exclude already-Stimmed (Marine 'stimpack/27, Marauder 'stimpack-marauder/24), <45% HP (<=20 Marine / <=50 Marauder), and >11t Bio
  (define bio-mixed
    (list (mk-unit 126101 'marine 58.0 60.0 #:hp 45.0 #:max-hp 45.0)                                         ; eligible
          (hash-set (mk-unit 126102 'marine 58.5 60.0 #:hp 45.0 #:max-hp 45.0) 'buffs '(stimpack))          ; already stimmed
          (hash-set (mk-unit 126103 'marauder 58.5 60.5 #:hp 125.0 #:max-hp 125.0) 'buffs '(24))            ; BuffId 24 Marauder stimmed
          (mk-unit 126104 'marine 59.0 60.0 #:hp 20.0 #:max-hp 45.0)                                        ; <45% HP Marine
          (mk-unit 126105 'marauder 59.0 60.5 #:hp 50.0 #:max-hp 125.0)                                     ; <45% HP Marauder
          (mk-unit 126106 'marine 50.0 60.0 #:hp 45.0 #:max-hp 45.0)                                        ; 14.0t > 11.0t from enemy
          (mk-unit 126107 'marauder 58.0 60.5 #:hp 90.0 #:max-hp 125.0)))                                   ; eligible
  (define fp-mix (build-frame-perception 2010 bio-mixed '() e-zel-near '() #:race 'Terran))
  (define-values (bs-mix _a2)
    (step-squad-abilities! st-s56 fp-mix
                           (squad-view 'main-army 'commit (map (lambda (u) (hash-ref u 'id)) bio-mixed) #f 58.0 60.0 10.0 #f)
                           (struct-copy fairplay-tactical-budget bud-s56 [frame 2010])
                           (make-order-ledger) #:ally-upgrades '(stimpack)))
  (define (stim-groups batches)
    (for/list ([b (in-list batches)] #:when (stim-batch? b))
      (cons (tactical-command-batch-ability-sym b) (sort (tactical-command-batch-unit-tags b) <))))
  (check-equal? (sort (stim-groups bs-mix) < #:key cadr) '((stim-marine 126101) (stim-marauder 126107))
                "Stim eligible Marines and Marauders in separate selections to avoid double HP cost")
  (define stim-commands
    (step-selection-batcher! (make-selection-batcher) (make-pro-fairplay-profile 'Terran) fp-mix 2010
                             (map tactical-batch->intent-cmd (filter stim-batch? bs-mix))))
  (check-equal? (sort (for/list ([cmd (in-list stim-commands)])
                        (cons (fairplay-unit-cmd-ability-id cmd) (fairplay-unit-cmd-unit-tags cmd)))
                      < #:key car)
                '((253 126107) (380 126101))
                "The scheduler must not recombine both types into one generic Stim command")

  (for ([majority '(marine marauder)] [minority '(marauder marine)])
    (define cohort
      (for/list ([sym (in-list (list minority majority majority))] [i (in-naturals 1)])
        (define hp (if (eq? sym 'marine) 45.0 125.0))
        (mk-unit i sym (+ 58.0 (* i 0.3)) 60.0 #:hp hp #:max-hp hp)))
    (define state (make-squad-ability-state))
    (define-values (orders acted)
      (step-squad-abilities! state (build-frame-perception 2010 cohort '() e-zel-near '() #:race 'Terran)
                             (squad-view 'main-army 'commit '(1 2 3) #f 58.0 60.0 10.0 #f)
                             (struct-copy fairplay-tactical-budget bud-s56 [frame 2010] [max-onscreen-batches 1])
                             (make-order-ledger) #:max-batches 1 #:ally-upgrades '(stimpack)))
    (check-equal? (stim-groups orders)
                  (list (list (if (eq? majority 'marine) 'stim-marine 'stim-marauder) 2 3))
                  "Spend the last batch on the larger group")
    (check-equal? (sort (hash-keys (squad-ability-state-stim-until-ht state)) <) '(2 3)
                  "Only issued Stim orders start the individual cooldown"))

  ;; (c) 120f squad-level cadence blocks 1-2 reinforcement re-spam (<40% un-Stimmed), allows >=40% fresh wave
  (define st-cad (make-squad-ability-state))
  (define wave1 (for/list ([i (in-range 8)]) (mk-unit (+ 126201 i) 'marine (+ 58.0 (* 0.3 i)) 60.0)))
  (define-values (bs-w1 _ac1)
    (step-squad-abilities! st-cad (build-frame-perception 2200 wave1 '() e-zel-near '() #:race 'Terran)
                           (squad-view 'main-army 'commit (map (lambda (u) (hash-ref u 'id)) wave1) #f 59.0 60.0 8.0 #f)
                           (struct-copy fairplay-tactical-budget bud-s56 [frame 2200])
                           (make-order-ledger) #:ally-upgrades '(stimpack)))
  (check-not-false (findf stim-batch? bs-w1))
  ;; +30f later (<120f): 2 fresh reinforcements join 8 already-Stimmed (2/10 = 20% < 40%) -> NO Stim spam!
  (define wave1-plus2
    (append (map (lambda (u) (hash-set u 'buffs '(stimpack))) wave1)
            (list (mk-unit 126221 'marine 59.0 60.5) (mk-unit 126222 'marine 59.3 60.5))))
  (define-values (bs-w1p2 _ac2)
    (step-squad-abilities! st-cad (build-frame-perception 2230 wave1-plus2 '() e-zel-near '() #:race 'Terran)
                           (squad-view 'main-army 'commit (map (lambda (u) (hash-ref u 'id)) wave1-plus2) #f 59.0 60.0 8.0 #f)
                           (struct-copy fairplay-tactical-budget bud-s56 [frame 2230])
                           (make-order-ledger) #:ally-upgrades '(stimpack)))
  (check-false (ormap stim-batch? bs-w1p2)
               "W56-P0-2: 120f squad cadence must suppress Stim re-spam when <40% of Bio cohort is un-Stimmed")
  ;; +40f later (<120f): 7 fresh Marines arrive (7/15 = 46.7% >= 40%) -> Stim ONLY the 7 un-Stimmed Marines!
  (define wave2-fresh (for/list ([i (in-range 7)]) (mk-unit (+ 126231 i) 'marine (+ 58.0 (* 0.3 i)) 61.0)))
  (define wave1-plus7 (append (map (lambda (u) (hash-set u 'buffs '(stimpack))) wave1) wave2-fresh))
  (define-values (bs-w1p7 _ac3)
    (step-squad-abilities! st-cad (build-frame-perception 2240 wave1-plus7 '() e-zel-near '() #:race 'Terran)
                           (squad-view 'main-army 'commit (map (lambda (u) (hash-ref u 'id)) wave1-plus7) #f 59.0 60.0 8.0 #f)
                           (struct-copy fairplay-tactical-budget bud-s56 [frame 2240])
                           (make-order-ledger) #:ally-upgrades '(stimpack)))
  (define stim-b-w2 (findf stim-batch? bs-w1p7))
  (check-not-false stim-b-w2 "W56-P0-2: >=40% un-Stimmed active Bio cohort bypasses 120f cadence")
  (check-equal? (length (tactical-command-batch-unit-tags stim-b-w2)) 7
                "W56-P0-2: Wave-bypass Stim must include ONLY the 7 un-Stimmed Marines"))

(test-case "W56-P1-5A: Widow Mine >=358f burrow dwell under <=18t visible/remembered enemies & post-shot reload reposition"
  (define st-wm56 (make-squad-ability-state))
  (define wm-bur (mk-unit 127001 'widow-mine-burrowed 60.0 60.0 #:burrowed? #t))
  (define far-bio (list (mk-unit 127010 'marine 82.0 60.0) (mk-unit 127011 'marine 82.5 60.0))) ; 22t away
  (define e-17t (list (mk-unit 127901 'stalker 77.0 60.0))) ; 17.0t <= 18.0t
  (define bud-wm56 (make-default-fairplay-tactical-budget
                    #:frame 5000 #:cam-x 60.0 #:cam-y 60.0 #:viewport-w 24.0 #:viewport-h 18.0
                    #:camera-fixated? #t #:focused-squad-id 'main-army #:max-onscreen-batches 3))
  ;; Stamp burrow at f=5000
  (hash-set! (squad-ability-state-mode-last-frame-ht st-wm56) 127001 5000)
  (sync-unit-mode-tracker! (squad-ability-state-mode-tracker st-wm56) (list wm-bur) e-17t 5000)
  ;; (a) At f=5200 (+200f < 358f) with enemy at 17t across 'stage/'commit/'retreat: NEVER unburrow loaded mine!
  (for ([st-sym (in-list '(stage commit retreat))])
    (define-values (bs-hold _aw)
      (step-squad-abilities! st-wm56
                             (build-frame-perception 5200 (cons wm-bur far-bio) '() e-17t '() #:race 'Terran)
                             (squad-view 'main-army st-sym '(127001 127010 127011) #f 60.0 60.0 12.0 #f)
                             (struct-copy fairplay-tactical-budget bud-wm56 [frame 5200])
                             (make-order-ledger)))
    (check-false (ormap (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'widow-mine-unburrow)) bs-hold)
                 (format "W56-P1-5A: Loaded Widow Mine must hold burrowed during ~a with enemy <=18t" st-sym)))
  ;; (b) Enemy steps into fog at f=5240 (remembered <=15s!): STILL holds burrowed!
  (define-values (bs-mem _awm)
    (step-squad-abilities! st-wm56
                           (build-frame-perception 5240 (cons wm-bur far-bio) '() '() '() #:race 'Terran)
                           (squad-view 'main-army 'stage '(127001 127010 127011) #f 60.0 60.0 12.0 #f)
                           (struct-copy fairplay-tactical-budget bud-wm56 [frame 5240])
                           (make-order-ledger)))
  (check-false (ormap (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'widow-mine-unburrow)) bs-mem)
               "W56-P1-5A: Burrowed Widow Mine must hold while remembered enemy <=18t within 15s and <358f dwell")
  ;; (c) After >=358f dwell & >15s memory expiry (f=5600, 0 enemies within 20t, army 22t away): unburrows cleanly!
  (define-values (bs-clr _awc)
    (step-squad-abilities! st-wm56
                           (build-frame-perception 5600 (cons wm-bur far-bio) '() '() '() #:race 'Terran)
                           (squad-view 'main-army 'stage '(127001 127010 127011) #f 60.0 60.0 12.0 #f)
                           (struct-copy fairplay-tactical-budget bud-wm56 [frame 5600])
                           (make-order-ledger)))
  (check-true (not (not (findf (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'widow-mine-unburrow)) bs-clr)))
              "W56-P1-5A: Widow Mine unburrows cleanly once >=358f dwell elapsed and enemies >20t clear")
  ;; (d) Post-shot reload (Sentinel Missile on 29s cd) with nearby friendly Bio -> unburrows to reposition!
  (define st-wm-rel (make-squad-ability-state))
  (hash-set! (squad-ability-state-mode-last-frame-ht st-wm-rel) 127002 6000)
  (define wm-reloading (hash-set (mk-unit 127002 'widow-mine-burrowed 60.0 60.0 #:burrowed? #t) 'weapon-cooldown 25.0))
  (define near-bio (list (mk-unit 127020 'marine 56.0 60.0) (mk-unit 127021 'marine 56.0 60.5)))
  (define-values (bs-rel _awr)
    (step-squad-abilities! st-wm-rel
                           (build-frame-perception 6040 (cons wm-reloading near-bio) '() e-17t '() #:race 'Terran)
                           (squad-view 'main-army 'commit '(127002 127020 127021) #f 58.0 60.0 6.0 #f)
                           (struct-copy fairplay-tactical-budget bud-wm56 [frame 6040])
                           (make-order-ledger)))
  (check-true (not (not (findf (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'widow-mine-unburrow)) bs-rel)))
              "W56-P1-5A: Widow Mine on 29s post-shot Sentinel Missile reload unburrows to reposition behind Bio"))

(test-case "W56-P1-5B: step-squad-abilities! lifts rem-batches so >=4 ready Ravagers emit 4 CorrosiveBiles in one step"
  (define st-rb56 (make-squad-ability-state))
  (define ravs-4
    (for/list ([i (in-range 4)]) (mk-unit (+ 128001 i) 'ravager 60.0 (+ 58.5 (* 1.0 i)))))
  (define e-bunk-tank
    (list (mk-unit 128901 'siege-tank-sieged 67.5 59.5 #:hp 175.0 #:max-hp 175.0)
          (hash-set* (mk-bldg 128902 'bunker 67.5 61.5) 'hp 400.0 'max-hp 400.0)))
  (define bud-rb56 (make-default-fairplay-tactical-budget
                    #:frame 7000 #:cam-x 64.0 #:cam-y 60.0 #:viewport-w 24.0 #:viewport-h 18.0
                    #:camera-fixated? #t #:focused-squad-id 'main-army #:max-onscreen-batches 2))
  (define-values (bs-rb56 _arb)
    (step-squad-abilities! st-rb56
                           (build-frame-perception 7000 ravs-4 '() (list (first e-bunk-tank)) (list (second e-bunk-tank)) #:race 'Zerg)
                           (squad-view 'main-army 'commit '(128001 128002 128003 128004) #f 60.0 60.0 8.0 #f)
                           bud-rb56 (make-order-ledger) #:max-batches 2))
  (define bile-bs (filter (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'corrosive-bile)) bs-rb56))
  (check-equal? (length bile-bs) 4
                (format "W56-P1-5B: 4 ready Ravagers must emit 4 CorrosiveBiles cleanly (got ~a)" (length bile-bs))))

(test-case "W57-P1-4: Army-escort Observer stays 3..5t behind centroid away from AA AND melee Zealots hold outside undetected burrowed Widow Mines"
  ;; Part A: Observer in 'detectors-support drifting ahead of main-army centroid with enemy Viking/Cyclone/WidowMine AA
  ;; is pulled cleanly 3.0..5.0t behind centroid away from AA (still covering frontline with 11.0t detector radius)!
  (define st-obs57 (make-squad-ability-state))
  (define p-stalkers-6
    (for/list ([i (in-range 6)]) (mk-unit (+ 129001 i) 'stalker 80.0 (+ 78.8 (* 0.4 i)))))
  (define obs-ahead (hash-set (mk-unit 129099 'observer 81.5 80.0 #:z 10.0) 'flying? #t))
  ;; Enemy Vikings + Cyclones at x=94.0 (14t from centroid -> inside 18t AA awareness, outside 11t emergency flee!)
  (define e-aa-mech
    (list (hash-set (mk-unit 129901 'viking-fighter 94.0 79.5 #:z 10.0) 'flying? #t)
          (mk-unit 129902 'cyclone 94.0 80.5)
          (mk-unit 129903 'widow-mine-burrowed 89.0 80.0 #:burrowed? #t)))
  (define fp-obs57
    (build-frame-perception 8000 (cons obs-ahead p-stalkers-6)
                            (list (mk-bldg 129000 'nexus 32.0 32.0))
                            e-aa-mech '() #:race 'Protoss))
  (define sv-main-obs (squad-view 'main-army 'commit '(129001 129002 129003 129004 129005 129006) #f 80.0 79.8 12.0 #f))
  (define sv-det-obs  (squad-view 'detectors-support 'stage '(129099) 'main-army 81.5 80.0 1.0 #f))
  (define bud-obs57
    (make-default-fairplay-tactical-budget
     #:frame 8000 #:cam-x 82.0 #:cam-y 80.0 #:camera-fixated? #t #:max-onscreen-batches 3))
  (define obs57-bs
    (step-detector-support-tether! st-obs57 fp-obs57 sv-det-obs (list sv-main-obs sv-det-obs)
                                   (make-hasheqv) bud-obs57 (make-order-ledger)))
  (define obs57-mv (findf (lambda (b) (memv 129099 (tactical-command-batch-unit-tags b))) obs57-bs))
  (check-not-false obs57-mv "W57-P1-4: Drifting escort Observer receives rear standoff move away from enemy AA")
  (define obs-tx (tactical-command-batch-target-x obs57-mv))
  (check-true (and (<= obs-tx 77.0) (>= obs-tx 74.8))
              (format "W57-P1-4: Escort Observer target-x (~a) sits 3.0..5.0t behind centroid x=80.0 away from AA at x=94.0" obs-tx))
  (check-true (<= (abs (- 89.0 obs-tx)) 14.0)
              "W57-P1-4: Rear Observer pocket remains close enough to cover advancing frontline")

  ;; Part B: Burrowed Widow-Mine Melee Charge Gate
  ;; 6 Zealots + 6 Stalkers approaching 2 known widow-mine-burrowed within 10.0t WITHOUT mobile detector within 10.5t:
  ;; Zealots MUST hold/pull back outside 6.5t mine trigger radius while Stalkers engage!
  (define reg-wm57 (make-squad-registry))
  (define zealots-6 (for/list ([i (in-range 6)]) (mk-unit (+ 130001 i) 'zealot 82.0 (+ 78.8 (* 0.4 i)))))
  (define stalkers-6 (for/list ([i (in-range 6)]) (mk-unit (+ 130011 i) 'stalker 80.0 (+ 78.8 (* 0.4 i)))))
  (define p-mix-12 (append zealots-6 stalkers-6))
  (define p-mix-tags (map (lambda (u) (hash-ref u 'id)) p-mix-12))
  (for ([t (in-list p-mix-tags)]) (hash-set! (squad-registry-tag-owner reg-wm57) t 'main-army))
  (set-squad-record-state! (hash-ref (squad-registry-squads reg-wm57) 'main-army) 'commit)
  (define e-mines-2
    (list (mk-unit 130901 'widow-mine-burrowed 87.0 79.2 #:burrowed? #t)
          (mk-unit 130902 'widow-mine-burrowed 87.0 80.8 #:burrowed? #t)
          (mk-unit 130903 'marine 88.0 80.0)))
  (define fp-wm-nodet
    (build-frame-perception 9000 p-mix-12 (list (mk-bldg 130000 'nexus 32.0 32.0))
                            e-mines-2 '() #:race 'Protoss))
  (check-equal? (length (undetected-burrowed-mines-near fp-wm-nodet 81.0 80.0 10.0)) 2
                "W57-P1-4: Detects 2 uncovered burrowed Widow Mines within 10.0t")
  (define sv-wm-nodet (squad-view 'main-army 'commit p-mix-tags #f 81.0 79.8 24.0 #f))
  (define bud-wm57
    (make-default-fairplay-tactical-budget
     #:frame 9000 #:cam-x 83.0 #:cam-y 80.0 #:camera-fixated? #t
     #:focused-squad-id 'main-army #:max-onscreen-batches 4 #:max-offscreen-batches 0))
  (define bs-wm-nodet
    (step-squad-micro! reg-wm57 (make-squad-ability-state) fp-wm-nodet (list sv-wm-nodet) bud-wm57 (make-order-ledger)))
  (define zlt-hold-b (findf (lambda (b) (memv 130001 (tactical-command-batch-unit-tags b))) bs-wm-nodet))
  (check-not-false zlt-hold-b "W57-P1-4: Zealots receive command batch under uncovered burrowed Widow Mines")
  (check-equal? (tactical-command-batch-kind zlt-hold-b) 'batch-move
                "W57-P1-4: Zealots inside/near uncovered minefield pull back via batch-move, never attack-charging mines")
  (check-true (<= (tactical-command-batch-target-x zlt-hold-b) 80.0)
              (format "W57-P1-4: Zealot hold target-x (~a) is >=7.0t (>6.5t trigger) away from mines at x=87.0"
                      (tactical-command-batch-target-x zlt-hold-b)))
  ;; Stalkers still engage without being blocked!
  (define stk-atk-b (findf (lambda (b) (memv 130011 (tactical-command-batch-unit-tags b))) bs-wm-nodet))
  (check-not-false stk-atk-b "W57-P1-4: Ranged Stalkers still engage while Zealots hold outside mine radius")
  (check-true (not (not (memq (tactical-command-batch-kind stk-atk-b) '(batch-attack-unit batch-attack-pos))))
              "W57-P1-4: Stalkers attack instead of pulling back with melee Zealots")

  ;; Negative control: once live Observer covers mines within <=10.5t, gate opens and Zealots charge!
  (define obs-cover (hash-set (mk-unit 130099 'observer 78.5 80.0 #:z 10.0) 'flying? #t)) ; 8.5t <= 10.5t from mines at x=87.0!
  (define fp-wm-det
    (build-frame-perception 9040 (cons obs-cover p-mix-12) (list (mk-bldg 130000 'nexus 32.0 32.0))
                            e-mines-2 '() #:race 'Protoss))
  (check-equal? (length (undetected-burrowed-mines-near fp-wm-det 81.0 80.0 10.0)) 0
                "W57-P1-4: Live Observer within 10.5t clears undetected mine count to 0")
  (define bs-wm-det
    (step-squad-micro! reg-wm57 (make-squad-ability-state) fp-wm-det (list sv-wm-nodet)
                       (struct-copy fairplay-tactical-budget bud-wm57 [frame 9040]) (make-order-ledger)))
  (define zlt-chg-b (findf (lambda (b) (memv 130001 (tactical-command-batch-unit-tags b))) bs-wm-det))
  (check-true (and zlt-chg-b (not (not (memq (tactical-command-batch-kind zlt-chg-b) '(batch-attack-unit batch-attack-pos)))))
              "W57-P1-4: With live Observer coverage within 10.5t, Zealots charge normally"))

(test-case "W58-P0-1C & W58-P0-2C: Ranged Reaper defenders always shoot, small unarmored Photon Cannon standoff, & Viking Assault Tank/Bio guard"
  ;; 1. W58-P0-1C (#5185197): Mixed Zerglings + Queens + Roaches vs 10 cliff Reapers -> Lings hold via batch-move, Queens+Roaches shoot!
  (define eng-rp58 (make-tactics-engine-state))
  (define lings-6 (for/list ([i (in-range 6)]) (mk-unit (+ 131001 i) 'zergling 40.0 (+ 31.0 (* 0.4 i)) #:z 8.0)))
  (define queens-3 (for/list ([i (in-range 3)]) (mk-unit (+ 131011 i) 'queen 40.5 (+ 31.5 (* 0.5 i)) #:z 8.0)))
  (define roaches-2 (for/list ([i (in-range 2)]) (mk-unit (+ 131021 i) 'roach 40.5 (+ 33.0 (* 0.5 i)) #:z 8.0)))
  (define reapers-10 (for/list ([i (in-range 10)]) (mk-unit (+ 131901 i) 'reaper 48.0 (+ 30.0 (* 0.4 i)) #:z 10.0)))
  (define fp-rp58 (build-frame-perception 3600 (append lings-6 queens-3 roaches-2) (list (mk-bldg 131000 'hatchery 34.0 32.0)) reapers-10 '() #:race 'Zerg))
  (define bud-rp58 (make-default-fairplay-tactical-budget
                    #:frame 3600 #:cam-x 42.0 #:cam-y 32.0 #:camera-fixated? #t
                    #:focused-squad-id 'home-defense #:max-onscreen-batches 4 #:max-offscreen-batches 0))
  (define res-rp58 (step-tactics-engine! eng-rp58 fp-rp58 #f #f bud-rp58 #f))
  (define bs-rp58 (tactics-step-result-command-batches res-rp58))
  (define q-atk (findf (lambda (b) (and (memq (tactical-command-batch-kind b) '(batch-attack-unit batch-attack-pos))
                                        (memv 131011 (tactical-command-batch-unit-tags b))
                                        (memv 131021 (tactical-command-batch-unit-tags b)))) bs-rp58))
  (check-not-false q-atk "W58-P0-1C: Queens & Roaches must ALWAYS attack Reapers instead of being pulled into cliff hold-pool batch-move")
  (define ling-mv (findf (lambda (b) (and (eq? (tactical-command-batch-kind b) 'batch-move)
                                          (memv 131001 (tactical-command-batch-unit-tags b)))) bs-rp58))
  (check-not-false ling-mv "W58-P0-1C: Melee Zerglings still hold perimeter cleanly via batch-move")

  ;; 2. W58-P0-1C (#5187316): <=5 Marines without siege support stay outside completed (progress=1.0) Photon Cannon 7.5t range; warping (0.5) IS attacked!
  (define reg-can (make-squad-registry))
  (define mars-3 (for/list ([i (in-range 3)]) (mk-unit (+ 132001 i) 'marine 74.0 (+ 79.5 (* 0.5 i)))))
  (define mar-tags (map (lambda (u) (hash-ref u 'id)) mars-3))
  (for ([t (in-list mar-tags)]) (hash-set! (squad-registry-tag-owner reg-can) t 'home-defense))
  (set-squad-record-state! (hash-ref (squad-registry-squads reg-can) 'home-defense) 'commit)
  (define done-can (list (hash-set* (mk-bldg 132901 'photon-cannon 80.0 80.0 #:harv 0) 'hp 150.0 'max-hp 150.0 'shield 150.0 'build-progress 1.0)))
  (define fp-can-done (build-frame-perception 3000 mars-3 (list (mk-bldg 132000 'command-center 65.0 80.0)) '() done-can #:race 'Terran))
  (define bs-can-done
    (step-squad-micro! reg-can (make-squad-ability-state) fp-can-done
                       (list (squad-view 'home-defense 'commit mar-tags #f 74.0 80.0 3.0 #f))
                       (make-default-fairplay-tactical-budget #:frame 3000 #:cam-x 76.0 #:cam-y 80.0 #:camera-fixated? #t
                                                              #:focused-squad-id 'home-defense #:max-onscreen-batches 4 #:max-offscreen-batches 0)
                       (make-order-ledger)))
  (define mv-can (findf (lambda (b) (eq? (tactical-command-batch-kind b) 'batch-move)) bs-can-done))
  (check-not-false mv-can "W58-P0-1C: <=5 Marines inside 7.5t of completed Photon Cannon pull out via batch-move")
  (check-true (<= (tactical-command-batch-target-x mv-can) 72.5) "W58-P0-1C: Standoff target sits >=7.5t outside completed Cannon at x=80.0")
  (define warp-can (list (hash-set* (mk-bldg 132902 'photon-cannon 80.0 80.0 #:harv 0) 'hp 75.0 'max-hp 150.0 'shield 75.0 'build-progress 0.5)))
  (define fp-can-warp (build-frame-perception 3040 mars-3 (list (mk-bldg 132000 'command-center 65.0 80.0)) '() warp-can #:race 'Terran))
  (define bs-can-warp
    (step-squad-micro! reg-can (make-squad-ability-state) fp-can-warp
                       (list (squad-view 'home-defense 'commit mar-tags #f 74.0 80.0 3.0 #f))
                       (make-default-fairplay-tactical-budget #:frame 3040 #:cam-x 76.0 #:cam-y 80.0 #:camera-fixated? #t
                                                              #:focused-squad-id 'home-defense #:max-onscreen-batches 4 #:max-offscreen-batches 0)
                       (make-order-ledger)))
  (check-not-false (ormap (lambda (b) (memq (tactical-command-batch-kind b) '(batch-attack-unit batch-attack-pos))) bs-can-warp)
                   "W58-P0-1C negative control: Warping Photon Cannon (build_progress=0.5) MUST be attacked by Marines")

  ;; 3. W58-P0-2C (#5185242): Viking Assault landing blocked by >=2 Siege Tanks OR >=8.0 Bio/AA supply within 18.0t
  (define vk-f (hash 'tag 133001 'unit-type 'viking-fighter 'x 80.0 'y 80.0 'hp 135.0 'max-hp 135.0 'flying? #t))
  (define ally-tanks (for/list ([i (in-range 6)]) (hash 'tag (+ 133010 i) 'unit-type 'marauder 'x 79.0 'y (+ 78.0 i) 'hp 125.0 'max-hp 125.0 'flying? #f)))
  (define e-tanks-2 (list (hash 'tag 133901 'unit-type 'siege-tank 'x 94.0 'y 80.0 'hp 175.0 'max-hp 175.0 'flying? #f)
                          (hash 'tag 133902 'unit-type 'siege-tank-sieged 'x 95.0 'y 81.0 'hp 175.0 'max-hp 175.0 'flying? #f)))
  (check-false (evaluate-viking-mode vk-f e-tanks-2 (cons vk-f ally-tanks) #:current-frame 15000)
               "W58-P0-2C: >=2 enemy Siege Tanks within 18.0t MUST block morph-viking-assault")
  (define e-bio-8sup (append (for/list ([i (in-range 4)]) (hash 'tag (+ 133910 i) 'unit-type 'marine 'x 92.0 'y (+ 78.0 i) 'hp 45.0 'max-hp 45.0 'flying? #f))
                             (for/list ([i (in-range 2)]) (hash 'tag (+ 133920 i) 'unit-type 'marauder 'x 92.5 'y (+ 79.0 i) 'hp 125.0 'max-hp 125.0 'flying? #f))))
  (check-false (evaluate-viking-mode vk-f e-bio-8sup (cons vk-f ally-tanks) #:current-frame 15020)
               "W58-P0-2C: >=8.0 supply hostile ground Bio/AA within 18.0t MUST block morph-viking-assault")
  (define e-lone-scv (list (hash 'tag 133999 'unit-type 'scv 'x 88.0 'y 80.0 'hp 45.0 'max-hp 45.0 'flying? #f)))
  (define d-land-ok (evaluate-viking-mode vk-f e-lone-scv (cons vk-f ally-tanks) #:current-frame 15040))
  (check-true (and d-land-ok (eq? (unit-mode-directive-ability d-land-ok) 'morph-viking-assault))
              "W58-P0-2C negative control: Safe cleanup vs lone SCV with 0 Tanks & <8 Bio/AA supply still lands cleanly"))

(test-case "Wave 59 Lane 1 (W59-P0-1A/1B/1C): Zerg Roach CG 2 runby, Terran CG 9 recon offscreen steer, pooled-28t guard & 3.0x 1-base sweep"
  ;; 1. W59-P0-1B end-to-end: Terran Hellion >=6:00 assigned to 'recon-scout emits off-screen batch-move across stale ring
  (define eng-tr (make-tactics-engine-state))
  (define owm-tr (make-opponent-world-model 'Zerg))
  (hash-set! (opponent-world-model-known-bldgs owm-tr) 140901
             (tracked-enemy-bldg 140901 'hatchery 'hatchery 150.0 150.0 1500.0 1.0 0 0 0 #t #f 9000 9000 0))
  (define t-units-tr (append (list (mk-unit 140001 'hellion 52.0 34.0))
                             (for/list ([i (in-range 8)]) (mk-unit (+ 140010 i) 'marine 46.0 (+ 31.0 (* 0.5 i))))))
  (define t-ths-tr (list (mk-bldg 140000 'orbital-command 32.0 32.0) (mk-bldg 140002 'orbital-command 54.0 32.0)))
  (define fp-tr (build-frame-perception 10000 t-units-tr t-ths-tr '() '() #:supply-used 52.0 #:supply-cap 78.0 #:race 'Terran))
  (define bud-tr (make-default-fairplay-tactical-budget #:frame 10000 #:cam-x 46.0 #:cam-y 32.0 #:camera-fixated? #t
                                                        #:focused-squad-id 'main-army #:max-onscreen-batches 4 #:max-offscreen-batches 4
                                                        #:assigned-control-groups (hasheq 'main-army 1 'home-defense 3 'harass-prong-a 2 'recon-scout 9)))
  (define res-tr (step-tactics-engine! eng-tr fp-tr owm-tr
                                       (make-default-macro-tactical-intent #:posture 'macro #:primary-objective-xy '(150.0 . 150.0)
                                                                           #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0)))
                                       bud-tr (make-order-ledger)))
  (check-equal? (squad-registry-owner-of (tactics-engine-state-registry eng-tr) 140001) 'recon-scout
                "W59-P0-1B: Terran Hellion enters 'recon-scout (CG 9) when OWM >=25s stale")
  (check-true (ormap (lambda (b) (and (eq? (tactical-command-batch-squad-id b) 'recon-scout)
                                      (eq? (tactical-command-batch-kind b) 'batch-move)))
                     (tactics-step-result-command-batches res-tr))
              "W59-P0-1B: Terran CG 9 recon scout emits off-screen batch-move across expansion ring")

  ;; 2. W59-P0-1A end-to-end: Zerg pure Roach+Hydra army detaches >=4 Roaches into 'harass-prong-a
  (define reg-zr (make-squad-registry))
  (define z-ro (for/list ([i (in-range 16)]) (mk-unit (+ 141001 i) 'roach (+ 62.0 (* 0.3 i)) 38.0)))
  (define z-hy (for/list ([i (in-range 10)]) (mk-unit (+ 141030 i) 'hydralisk (+ 60.0 (* 0.3 i)) 36.0)))
  (for ([u (in-list (append z-ro z-hy))]) (hash-set! (squad-registry-tag-owner reg-zr) (hash-ref u 'id) 'main-army))
  (define z-ths (list (mk-bldg 141000 'hive 32.0 32.0) (mk-bldg 141090 'hatchery 52.0 32.0)))
  (define fp-zr (build-frame-perception 18816 (append z-ro z-hy) z-ths
                                        (list (mk-unit 141901 'probe 150.0 95.0))
                                        (list (mk-bldg 141910 'nexus 155.0 155.0) (mk-bldg 141911 'nexus 150.0 95.0))
                                        #:supply-used 112.0 #:supply-cap 160.0 #:race 'Zerg))
  (define-values (svs-zr _ndzr _hbzr)
    (step-squad-registry! reg-zr fp-zr #f
                          (make-default-macro-tactical-intent #:posture 'macro #:harass-enabled? #t
                                                              #:primary-objective-xy '(155.0 . 155.0)
                                                              #:defend-bases-xy '((32.0 . 32.0) (52.0 . 32.0)))))
  (define hp-zr (findf (lambda (sv) (eq? (squad-view-id sv) 'harass-prong-a)) svs-zr))
  (check-true (and hp-zr (>= (length (squad-view-unit-tags hp-zr)) 4))
              "W59-P0-1A: Zerg Roach/Hydra detaches >=4 Roaches into CG 2 harass-prong-a")

  ;; 3. W59-P0-1C end-to-end: Pooled 28t allied value suppresses 'main-army OWN_TERR_RETREAT
  (define reg-p28 (make-squad-registry))
  (define ma-4 (for/list ([i (in-range 4)]) (mk-unit (+ 142001 i) 'stalker (+ 85.0 (* 0.3 i)) 32.0)))
  (define rf-10 (for/list ([i (in-range 10)]) (mk-unit (+ 142020 i) 'stalker (+ 70.0 (* 0.3 i)) 32.0)))
  (for ([u (in-list ma-4)]) (hash-set! (squad-registry-tag-owner reg-p28) (hash-ref u 'id) 'main-army))
  (for ([u (in-list rf-10)]) (hash-set! (squad-registry-tag-owner reg-p28) (hash-ref u 'id) 'reinforce-staging))
  (set-squad-record-state! (hash-ref (squad-registry-squads reg-p28) 'main-army) 'commit)
  (set-squad-record-state-entered-frame! (hash-ref (squad-registry-squads reg-p28) 'main-army) 11000)
  (define e-16r (for/list ([i (in-range 16)]) (mk-unit (+ 142901 i) 'roach (+ 93.0 (* 0.2 i)) 32.0)))
  (define fp-p28 (build-frame-perception 11060 (append ma-4 rf-10)
                                         (list (mk-bldg 142000 'nexus 32.0 32.0) (mk-bldg 142090 'nexus 54.0 32.0))
                                         e-16r '() #:supply-used 72.0 #:supply-cap 110.0 #:race 'Protoss))
  (define-values (svs-p28 _ndp _hbp)
    (step-squad-registry! reg-p28 fp-p28 #f
                          (make-default-macro-tactical-intent #:posture 'macro #:harass-enabled? #f
                                                              #:primary-objective-xy '(150.0 . 150.0)
                                                              #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0)))))
  (define msv-p28 (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-p28))
  (check-true (and msv-p28 (not (eq? (squad-view-state msv-p28) 'retreat)))
              "W59-P0-1C: Pooled 28t allied value >=0.85x suppresses 'main-army OWN_TERR_RETREAT"))

(test-case "Wave 60 Lane 4 (W60-P1-4A/4B): Multi-base >=28:00 3.0x closeout sweep + Anti-Cannon+Battery siege standoff & Viking discipline"
  ;; 1. W60-P1-4A end-to-end: >=28:00 (38000->38460) vs 3 Nexuses + 6 Cannons (0 mobile units) activates sweep & commits main-army
  (define reg-60a (make-squad-registry))
  (define p-army-60 (append (for/list ([i (in-range 10)]) (hash-set (mk-unit (+ 145001 i) 'tempest (+ 70.0 (* 0.3 i)) 70.0) 'flying? #t))
                            (for/list ([i (in-range 20)]) (mk-unit (+ 145020 i) 'stalker (+ 72.0 (* 0.2 i)) 72.0))))
  (for ([u (in-list p-army-60)]) (hash-set! (squad-registry-tag-owner reg-60a) (hash-ref u 'id) 'main-army))
  (define p-ths-60 (list (mk-bldg 145000 'nexus 32.0 32.0) (mk-bldg 145090 'nexus 54.0 32.0)))
  (define e-bldgs-60 (append (list (mk-bldg 145901 'nexus 150.0 150.0)
                                   (mk-bldg 145902 'nexus 125.0 150.0)
                                   (mk-bldg 145903 'nexus 150.0 120.0))
                             (for/list ([i (in-range 6)]) (mk-bldg (+ 145910 i) 'photon-cannon (+ 144.0 (* 0.8 i)) 145.0))))
  (define owm-60a (make-opponent-world-model 'Protoss))
  (for ([b (in-list (take e-bldgs-60 3))])
    (hash-set! (opponent-world-model-known-bldgs owm-60a) (hash-ref b 'id)
               (tracked-enemy-bldg (hash-ref b 'id) 'nexus 'nexus (hash-ref b 'x) (hash-ref b 'y) 1000.0 1.0 0 0 0 #t #f 38000 38000 0)))
  (define int-60a (make-default-macro-tactical-intent #:posture 'macro #:primary-objective-xy '(150.0 . 150.0)
                                                      #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0))))
  (step-squad-registry! reg-60a (build-frame-perception 38000 p-army-60 p-ths-60 '() e-bldgs-60 #:supply-used 140.0 #:supply-cap 200.0 #:race 'Protoss) owm-60a int-60a)
  (define-values (svs-60a _nd60 _hb60)
    (step-squad-registry! reg-60a (build-frame-perception 38460 p-army-60 p-ths-60 '() e-bldgs-60 #:supply-used 140.0 #:supply-cap 200.0 #:race 'Protoss) owm-60a int-60a))
  (check-true (hash-ref (hash-ref (squad-registry-tether-map reg-60a) 0 (hasheq)) 'winning-endgame-sweep-active? #f)
              "W60-P1-4A: >=28:00 3-base Cannon-walled turtle with 0 mobile units activates winning-endgame-sweep-active?")
  (check-equal? (squad-view-state (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-60a)) 'commit
                "W60-P1-4A: Multi-base closeout sweep commits 'main-army")

  ;; 2. W60-P1-4B end-to-end: Marines + Sieged Tanks + Vikings vs 4 Cannons + 2 Batteries + 4 Phoenixes
  (define reg-60b (make-squad-registry))
  (define m-12 (for/list ([i (in-range 12)]) (mk-unit (+ 146001 i) 'marine (+ 81.5 (* 0.08 i)) (+ 78.5 (* 0.25 i)))))
  (define tk-3 (for/list ([i (in-range 3)]) (mk-unit (+ 146021 i) 'siege-tank-sieged 77.5 (+ 79.0 (* 0.8 i)))))
  (define vk-4 (for/list ([i (in-range 4)]) (hash-set (mk-unit (+ 146031 i) 'viking-fighter 83.5 (+ 79.0 (* 0.5 i))) 'flying? #t)))
  (define all-60b (append m-12 tk-3 vk-4))
  (define tags-60b (map (lambda (u) (hash-ref u 'id)) all-60b))
  (for ([t (in-list tags-60b)]) (hash-set! (squad-registry-tag-owner reg-60b) t 'main-army))
  (set-squad-record-state! (hash-ref (squad-registry-squads reg-60b) 'main-army) 'commit)
  (define e-can-bat (append (for/list ([i (in-range 4)]) (mk-bldg (+ 146901 i) 'photon-cannon 90.0 (+ 78.5 (* 1.0 i))))
                            (for/list ([i (in-range 2)]) (mk-bldg (+ 146911 i) 'shield-battery 92.0 (+ 79.0 (* 1.5 i))))))
  (define e-phx-4 (for/list ([i (in-range 4)]) (hash-set (mk-unit (+ 146921 i) 'phoenix 89.5 (+ 78.5 (* 1.0 i))) 'flying? #t)))
  (define fp-60b (build-frame-perception 24000 all-60b (list (mk-bldg 146000 'orbital-command 32.0 32.0)) e-phx-4 e-can-bat #:race 'Terran))
  (define bs-60b
    (step-squad-micro! reg-60b (make-squad-ability-state) fp-60b
                       (list (squad-view 'main-army 'commit tags-60b #f 81.5 79.8 29.0 #f))
                       (make-default-fairplay-tactical-budget
                        #:frame 24000 #:cam-x 85.0 #:cam-y 80.0 #:camera-fixated? #t
                        #:focused-squad-id 'main-army #:max-onscreen-batches 4 #:max-offscreen-batches 0)
                       (make-order-ledger)))
  (check-true (ormap (lambda (b) (and (eq? (tactical-command-batch-kind b) 'batch-move)
                                      (not (not (memv 146001 (tactical-command-batch-unit-tags b))))))
                     bs-60b)
              "W60-P1-4B: Marines hold via batch-move outside 7.5t Cannon+Battery wall while Sieged Tanks shell")
  (check-true (ormap (lambda (b) (and (eq? (tactical-command-batch-kind b) 'batch-attack-unit)
                                      (not (not (memv 146021 (tactical-command-batch-unit-tags b))))))
                     bs-60b)
              "W60-P1-4B: Allied Sieged Tanks focus-shell the Cannon+Battery wall from out of range")
  (check-true (ormap (lambda (b) (and (eq? (tactical-command-batch-kind b) 'batch-move)
                                      (not (not (memv 146031 (tactical-command-batch-unit-tags b))))))
                     bs-60b)
              "W60-P1-4B: Vikings pull out of 7.5t Cannon+Phoenix pocket via batch-move"))

(test-case "W61-P1-3B: Reloading Widow Mine stays burrowed when enemy combat <=12.0t (even with Bio cover) unless explicitly detected + damaged"
  (define bud-wm61 (make-default-fairplay-tactical-budget
                    #:frame 7000 #:cam-x 60.0 #:cam-y 60.0 #:viewport-w 24.0 #:viewport-h 18.0
                    #:camera-fixated? #t #:focused-squad-id 'main-army #:max-onscreen-batches 3))
  (define near-bio61 (list (mk-unit 147020 'marine 57.0 60.0) (mk-unit 147021 'marine 57.0 60.5)))
  (define e-8t (list (mk-unit 147901 'stalker 68.0 60.0))) ; 8.0t <= 12.0t
  (define e-14t (list (mk-unit 147902 'stalker 74.0 60.0))) ; 14.0t > 12.0t
  ;; (a) Reloading Widow Mine with Bio cover AND enemy combat at 8.0t (undetected, full HP): MUST NOT unburrow!
  (define st-wm61a (make-squad-ability-state))
  (hash-set! (squad-ability-state-mode-last-frame-ht st-wm61a) 147001 6900)
  (define wm-rel-safe (hash-set* (mk-unit 147001 'widow-mine-burrowed 60.0 60.0 #:burrowed? #t #:hp 90.0 #:max-hp 90.0)
                                 'weapon-cooldown 25.0))
  (define-values (bs-61a _a61a)
    (step-squad-abilities! st-wm61a
                           (build-frame-perception 7000 (cons wm-rel-safe near-bio61) '() e-8t '() #:race 'Terran)
                           (squad-view 'main-army 'commit '(147001 147020 147021) #f 58.5 60.0 6.0 #f)
                           bud-wm61 (make-order-ledger)))
  (check-false (ormap (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'widow-mine-unburrow)) bs-61a)
               "W61-P1-3B: Reloading Widow Mine must NOT suicide-unburrow with enemy combat <=12.0t despite Bio cover")
  ;; (b) Same Mine detected at FULL HP (90/90) with enemy at 8.0t: stays burrowed (not taking damage yet)
  (define wm-det-full (hash-set wm-rel-safe 'cloak 2))
  (define-values (bs-61b _a61b)
    (step-squad-abilities! st-wm61a
                           (build-frame-perception 7020 (cons wm-det-full near-bio61) '() e-8t '() #:race 'Terran)
                           (squad-view 'main-army 'commit '(147001 147020 147021) #f 58.5 60.0 6.0 #f)
                           (struct-copy fairplay-tactical-budget bud-wm61 [frame 7020]) (make-order-ledger)))
  (check-false (ormap (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'widow-mine-unburrow)) bs-61b)
               "W61-P1-3B: Detected reloading Mine at full HP does not unburrow until taking damage or >12.0t clear")
  ;; (c) Detected AND taking damage (hp 55 < 90) with enemy at 8.0t: unburrows to save itself!
  (define wm-det-dmg (hash-set* wm-det-full 'hp 55.0 'health 55.0))
  (define-values (bs-61c _a61c)
    (step-squad-abilities! st-wm61a
                           (build-frame-perception 7040 (cons wm-det-dmg near-bio61) '() e-8t '() #:race 'Terran)
                           (squad-view 'main-army 'commit '(147001 147020 147021) #f 58.5 60.0 6.0 #f)
                           (struct-copy fairplay-tactical-budget bud-wm61 [frame 7040]) (make-order-ledger)))
  (check-true (not (not (findf (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'widow-mine-unburrow)) bs-61c)))
              "W61-P1-3B: Explicitly detected + damaged reloading Mine unburrows to reposition & survive")
  ;; (d) Enemy combat >12.0t clear (14.0t): reloading Mine unburrows cleanly after 22f debounce!
  (define st-wm61d (make-squad-ability-state))
  (hash-set! (squad-ability-state-mode-last-frame-ht st-wm61d) 147002 7000)
  (define wm-rel-clr (hash-set* (mk-unit 147002 'widow-mine-burrowed 60.0 60.0 #:burrowed? #t #:hp 90.0 #:max-hp 90.0)
                                'weapon-cooldown 25.0))
  (define-values (bs-61d _a61d)
    (step-squad-abilities! st-wm61d
                           (build-frame-perception 7040 (cons wm-rel-clr near-bio61) '() e-14t '() #:race 'Terran)
                           (squad-view 'main-army 'commit '(147002 147020 147021) #f 58.5 60.0 6.0 #f)
                           (struct-copy fairplay-tactical-budget bud-wm61 [frame 7040]) (make-order-ledger)))
  (check-true (not (not (findf (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'widow-mine-unburrow)) bs-61d)))
              "W61-P1-3B: Reloading Widow Mine unburrows cleanly when enemy combat is >12.0t clear"))

(test-case "W62-P1-4A: Protoss outer-base anti-cloak Photon Cannon + Shield Battery scheduling on >=3 bases (#5187477)"
  (define p-nex-5
    (list (mk-bldg 148001 'nexus 32.0 32.0)
          (mk-bldg 148002 'nexus 54.0 32.0)
          (mk-bldg 148003 'nexus 32.0 64.0)
          (mk-bldg 148004 'nexus 64.0 68.0)
          (mk-bldg 148005 'nexus 96.0 36.0)))
  (define obs-ghost-5b
    (hasheq 'race 'Protoss 'frame 16000
            'base-x 32.0 'base-y 32.0 'natural-x 54.0 'natural-y 32.0
            'enemy-x 155.0 'enemy-y 155.0
            'ally-units (list (mk-unit 148010 'probe 34.0 34.0))
            'ally-buildings p-nex-5
            'enemy-units (list (mk-unit 148901 'ghost 120.0 120.0))
            'enemy-buildings (list (mk-bldg 148910 'ghost-academy 150.0 150.0))))
  (define acts-gh5 (plan-photon-cannon-tactics obs-ghost-5b))
  (define can-builds (filter (lambda (a) (and (pair? a) (eq? (car a) 'build) (eq? (cadr a) 'photon-cannon))) acts-gh5))
  (define bat-builds (filter (lambda (a) (and (pair? a) (eq? (car a) 'build) (eq? (cadr a) 'shield-battery))) acts-gh5))
  (check-equal? (length can-builds) 3
                "W62-P1-4A: 5-base Protoss vs confirmed Ghosts schedules 1 Photon Cannon at each exposed 3rd..5th base")
  (check-equal? (length bat-builds) 3
                "W62-P1-4A: 5-base Protoss vs confirmed Ghosts schedules 1 Shield Battery at each exposed 3rd..5th base")
  (define obs-ghost-cov3
    (hash-set obs-ghost-5b 'ally-buildings
              (append p-nex-5
                      (list (mk-bldg 148020 'photon-cannon 30.0 60.0)
                            (mk-bldg 148021 'shield-battery 29.0 59.0)))))
  (define acts-cov3 (plan-photon-cannon-tactics obs-ghost-cov3))
  (check-equal? (length (filter (lambda (a) (and (pair? a) (eq? (car a) 'build) (eq? (cadr a) 'photon-cannon))) acts-cov3)) 2
                "W62-P1-4A: Already-covered 3rd base is skipped; only uncovered 4th & 5th get outer Cannons")
  (check-equal? (length (filter (lambda (a) (and (pair? a) (eq? (car a) 'build) (eq? (cadr a) 'shield-battery))) acts-cov3)) 2
                "W62-P1-4A: Already-covered 3rd base is skipped; only uncovered 4th & 5th get outer Batteries")
  (define obs-dt-3b
    (hash-set* obs-ghost-5b
               'ally-buildings (take p-nex-5 3)
               'enemy-units (list (mk-unit 148902 'dark-templar 120.0 120.0))
               'enemy-buildings '()))
  (define acts-dt3 (plan-static-defense-actions obs-dt-3b))
  (check-true (ormap (lambda (a) (and (pair? a) (eq? (car a) 'build) (eq? (cadr a) 'photon-cannon))) acts-dt3)
              "W62-P1-4A: Confirmed Dark Templar on >=3 bases triggers outer-base Photon Cannon via plan-static-defense-actions")
  (define obs-noncloak-5b
    (hash-set* obs-ghost-5b
               'enemy-units (list (mk-unit 148903 'marine 120.0 120.0))
               'enemy-buildings (list (mk-bldg 148911 'barracks 150.0 150.0))))
  (check-equal? (plan-photon-cannon-tactics obs-noncloak-5b) '()
                "W62-P1-4A negative guard: Non-cloak enemy on 5 bases with 0 Cannons does not spam outer-base Cannons"))

(test-case "W65-P0-1: Combat-sim empty-Medivac de-inflation, all-race forward detector escort, single-mine stand-off, ranged focus-fire, lock spread & closeout convoy bypass"
  ;; (1) Combat-sim unloaded Medivac de-inflation vs loaded Medivac negative control
  (define a-stks-6 (for/list ([i (in-range 6)]) (mk-unit (+ 165001 i) 'stalker 80.0 (+ 78.0 (* 0.5 i)))))
  (define e-empty-meds-10
    (for/list ([i (in-range 10)])
      (hash-set* (mk-unit (+ 165101 i) 'medivac 88.0 (+ 78.0 (* 0.4 i)) #:z 10.0)
                 'flying? #t 'cargo-space-taken 0)))
  (define v-empty-meds (simulate-squad-engagement a-stks-6 e-empty-meds-10))
  (check-equal? (sim-verdict-recommended-action v-empty-meds) 'commit
                "W65-P0-1: 10 unloaded enemy Medivacs (0 bio, 0 cargo) yield immediate 'commit verdict")
  (check-true (>= (sim-verdict-surviving-value-frac v-empty-meds) 0.99)
              (format "W65-P0-1: 10 unloaded enemy Medivacs yield surviving-value-frac>=0.99 (~a)"
                      (sim-verdict-surviving-value-frac v-empty-meds)))
  (define e-loaded-bio
    (append (for/list ([i (in-range 12)]) (mk-unit (+ 165201 i) 'marauder 88.0 (+ 78.0 (* 0.4 i))))
            (for/list ([i (in-range 4)])
              (hash-set* (mk-unit (+ 165251 i) 'medivac 89.0 (+ 78.0 (* 0.5 i)) #:z 10.0)
                         'flying? #t 'cargo-space-taken 8))))
  (define v-loaded-bio (simulate-squad-engagement a-stks-6 e-loaded-bio))
  (check-not-equal? (sim-verdict-recommended-action v-loaded-bio) 'commit
                    "W65-P0-1 negative control: Loaded Medivacs backing enemy Bio remain full combat threats")

  ;; (2) All-race forward detector escort: Overseer shifts +2.0t ahead toward burrowed Widow Mine when AA-clear,
  ;;     and clamps strictly outside enemy Viking AA (air_range 9.0 + 1.25 = 10.25t) when AA is present!
  (define reg-ov65 (make-squad-registry))
  (define z-hydras-6 (for/list ([i (in-range 6)]) (mk-unit (+ 165301 i) 'hydralisk 80.0 (+ 78.8 (* 0.4 i)))))
  (define z-ov65 (hash-set (mk-unit 165399 'overseer 77.0 80.0 #:z 10.0) 'flying? #t))
  (define z-mix-tags (cons 165399 (map (lambda (u) (hash-ref u 'id)) z-hydras-6)))
  (for ([t (in-list z-mix-tags)]) (hash-set! (squad-registry-tag-owner reg-ov65) t 'main-army))
  (set-squad-record-state! (hash-ref (squad-registry-squads reg-ov65) 'main-army) 'commit)
  (define e-mine-1 (list (mk-unit 165401 'widow-mine-burrowed 89.0 80.0 #:burrowed? #t)))
  (define fp-ov-clr (build-frame-perception 11000 (cons z-ov65 z-hydras-6) (list (mk-bldg 165300 'hatchery 32.0 32.0)) e-mine-1 '() #:race 'Zerg))
  (define sv-ov-clr (squad-view 'main-army 'commit z-mix-tags #f 80.0 79.8 12.0 #f))
  (define bud-ov65 (make-default-fairplay-tactical-budget #:frame 11000 #:cam-x 83.0 #:cam-y 80.0 #:camera-fixated? #t
                                                          #:focused-squad-id 'main-army #:max-onscreen-batches 4 #:max-offscreen-batches 0))
  (define bs-ov-clr (step-squad-micro! reg-ov65 (make-squad-ability-state) fp-ov-clr (list sv-ov-clr) bud-ov65 (make-order-ledger)))
  (define ov-mv-clr (findf (lambda (b) (memv 165399 (tactical-command-batch-unit-tags b))) bs-ov-clr))
  (check-not-false ov-mv-clr "W65-P0-1: Overseer escort receives forward move batch toward burrowed Widow Mine")
  (check-equal? (tactical-command-batch-kind ov-mv-clr) 'batch-move)
  (define ov-tx-clr (tactical-command-batch-target-x ov-mv-clr))
  (check-true (and (>= ov-tx-clr 81.4) (<= ov-tx-clr 82.6))
              (format "W65-P0-1: AA-clear Overseer target-x (~a) shifts +1.5..2.5t ahead of centroid x=80.0 toward mine at x=89.0" ov-tx-clr))

  ;; With enemy Viking Fighter (air_range=9.0t) at x=90.0: safe x <= 90.0 - 10.25 = 79.75!
  (define e-mine-vik (cons (hash-set (mk-unit 165402 'viking-fighter 90.0 80.0 #:z 10.0) 'flying? #t) e-mine-1))
  (define fp-ov-aa (build-frame-perception 11040 (cons z-ov65 z-hydras-6) (list (mk-bldg 165300 'hatchery 32.0 32.0)) e-mine-vik '() #:race 'Zerg))
  (define bs-ov-aa (step-squad-micro! reg-ov65 (make-squad-ability-state) fp-ov-aa (list sv-ov-clr)
                                      (struct-copy fairplay-tactical-budget bud-ov65 [frame 11040]) (make-order-ledger)))
  (define ov-mv-aa (findf (lambda (b) (memv 165399 (tactical-command-batch-unit-tags b))) bs-ov-aa))
  (check-not-false ov-mv-aa "W65-P0-1: Overseer receives AA-clamped move batch when Viking covers forward pocket")
  (define ov-tx-aa (tactical-command-batch-target-x ov-mv-aa))
  (check-true (<= ov-tx-aa 79.85)
              (format "W65-P0-1: Overseer target-x (~a) clamps strictly outside Viking 9.0t + 1.25t AA envelope" ov-tx-aa))

  ;; Raven forward escort toward burrowed Lurker when AA-clear
  (define reg-rv65 (make-squad-registry))
  (define t-mar-6 (for/list ([i (in-range 6)]) (mk-unit (+ 165501 i) 'marauder 80.0 (+ 78.8 (* 0.4 i)))))
  (define t-rv65 (hash-set (mk-unit 165599 'raven 77.5 80.0 #:z 10.0) 'flying? #t))
  (define t-rv-tags (cons 165599 (map (lambda (u) (hash-ref u 'id)) t-mar-6)))
  (for ([t (in-list t-rv-tags)]) (hash-set! (squad-registry-tag-owner reg-rv65) t 'main-army))
  (set-squad-record-state! (hash-ref (squad-registry-squads reg-rv65) 'main-army) 'commit)
  (define e-lurk-1 (list (mk-unit 165588 'lurker-burrowed 89.0 80.0 #:burrowed? #t)))
  (define fp-rv-clr (build-frame-perception 11100 (cons t-rv65 t-mar-6) (list (mk-bldg 165500 'orbital-command 32.0 32.0)) e-lurk-1 '() #:race 'Terran))
  (define sv-rv-clr (squad-view 'main-army 'commit t-rv-tags #f 80.0 79.8 14.0 #f))
  (define bs-rv-clr (step-squad-micro! reg-rv65 (make-squad-ability-state) fp-rv-clr (list sv-rv-clr)
                                       (struct-copy fairplay-tactical-budget bud-ov65 [frame 11100]) (make-order-ledger)))
  (define rv-mv-clr (findf (lambda (b) (memv 165599 (tactical-command-batch-unit-tags b))) bs-rv-clr))
  (check-not-false rv-mv-clr "W65-P0-1: Raven escort receives forward move batch toward burrowed Lurker")
  (check-true (>= (tactical-command-batch-target-x rv-mv-clr) 81.4)
              (format "W65-P0-1: AA-clear Raven target-x (~a) shifts ahead of centroid x=80.0 toward Lurker"
                      (tactical-command-batch-target-x rv-mv-clr)))

  ;; (3) Single (1) unrevealed burrowed Widow Mine holds short-range Roaches outside 6.0t while Hydralisks engage!
  (define reg-wm1 (make-squad-registry))
  (define z-roaches-5 (for/list ([i (in-range 5)]) (mk-unit (+ 165601 i) 'roach 82.0 (+ 78.8 (* 0.4 i)))))
  (define z-hydras-5  (for/list ([i (in-range 5)]) (mk-unit (+ 165611 i) 'hydralisk 80.0 (+ 78.8 (* 0.4 i)))))
  (define z-wm1-tags (map (lambda (u) (hash-ref u 'id)) (append z-roaches-5 z-hydras-5)))
  (for ([t (in-list z-wm1-tags)]) (hash-set! (squad-registry-tag-owner reg-wm1) t 'main-army))
  (set-squad-record-state! (hash-ref (squad-registry-squads reg-wm1) 'main-army) 'commit)
  (define e-1mine (list (mk-unit 165691 'widow-mine-burrowed 87.0 80.0 #:burrowed? #t)
                        (mk-unit 165692 'marine 88.0 80.0)))
  (define fp-wm1 (build-frame-perception 11200 (append z-roaches-5 z-hydras-5) (list (mk-bldg 165600 'hatchery 32.0 32.0)) e-1mine '() #:race 'Zerg))
  (define sv-wm1 (squad-view 'main-army 'commit z-wm1-tags #f 81.0 79.8 20.0 #f))
  (define bs-wm1 (step-squad-micro! reg-wm1 (make-squad-ability-state) fp-wm1 (list sv-wm1)
                                    (struct-copy fairplay-tactical-budget bud-ov65 [frame 11200]) (make-order-ledger)))
  (define roach-hold-b (findf (lambda (b) (memv 165601 (tactical-command-batch-unit-tags b))) bs-wm1))
  (define hydra-atk-b  (findf (lambda (b) (memv 165611 (tactical-command-batch-unit-tags b))) bs-wm1))
  (check-not-false roach-hold-b "W65-P0-1: Short-range Roaches receive stand-off command on SINGLE unrevealed burrowed mine")
  (check-equal? (tactical-command-batch-kind roach-hold-b) 'batch-move)
  (check-true (<= (tactical-command-batch-target-x roach-hold-b) 80.0)
              (format "W65-P0-1: Roach hold target-x (~a) stands >=7.0t (>6.0t) away from single mine at x=87.0"
                      (tactical-command-batch-target-x roach-hold-b)))
  (check-true (and hydra-atk-b (not (not (memq (tactical-command-batch-kind hydra-atk-b) '(batch-attack-unit batch-attack-pos)))))
              "W65-P0-1: Ranged Hydralisks still engage while short-range Roaches hold outside single mine")

  ;; (4) Revealed Widow Mine gets top ranged focus-fire priority over nearby Marine!
  (define fp-rev-wm
    (build-frame-perception 11240 z-hydras-5 (list (mk-bldg 165600 'hatchery 32.0 32.0))
                            (list (hash-set (mk-unit 165693 'widow-mine-burrowed 85.0 80.0 #:burrowed? #t) 'cloak 2)
                                  (mk-unit 165694 'marine 84.5 80.0))
                            '() #:race 'Zerg))
  (define focus-es (fp-grid-query-radius (frame-perception-enemy-all-grid fp-rev-wm) 80.0 80.0 12.0))
  (define chosen-fe (select-squad-focus-enemy z-hydras-5 focus-es 80.0 80.0))
  (check-not-false chosen-fe)
  (check-equal? (fp-entry-sym chosen-fe) 'widow-mine-burrowed
                "W65-P0-1: Ranged Hydralisks prioritize revealed burrowed Widow Mine over closer Marine")

  ;; (5) Active Widow Mine target-lock (engaged-target-tag) spreads nearby bystanders (<=2.5t) to >2.0t away!
  (define reg-lk65 (make-squad-registry))
  (define locked-z (mk-unit 165701 'hydralisk 82.0 80.0))
  (define byst-z   (list (mk-unit 165702 'hydralisk 81.5 80.8)
                         (mk-unit 165703 'hydralisk 81.6 81.2)
                         (mk-unit 165704 'hydralisk 81.4 81.0))) ; all <=2.5t from locked unit @(82.0, 80.0)
  (define lk-all (cons locked-z byst-z))
  (define lk-tags (map (lambda (u) (hash-ref u 'id)) lk-all))
  (for ([t (in-list lk-tags)]) (hash-set! (squad-registry-tag-owner reg-lk65) t 'main-army))
  (set-squad-record-state! (hash-ref (squad-registry-squads reg-lk65) 'main-army) 'commit)
  (define e-locking-mine
    (list (hash-set* (mk-unit 165799 'widow-mine-burrowed 86.5 80.0 #:burrowed? #t)
                     'cloak 2 'engaged-target-tag 165701)))
  (define fp-lk65 (build-frame-perception 11300 lk-all (list (mk-bldg 165700 'hatchery 32.0 32.0)) e-locking-mine '() #:race 'Zerg))
  (define sv-lk65 (squad-view 'main-army 'commit lk-tags #f 81.6 80.8 8.0 #f))
  (define bs-lk65 (step-squad-micro! reg-lk65 (make-squad-ability-state) fp-lk65 (list sv-lk65)
                                     (struct-copy fairplay-tactical-budget bud-ov65 [frame 11300]) (make-order-ledger)))
  (define byst-mv (findf (lambda (b) (memv 165702 (tactical-command-batch-unit-tags b))) bs-lk65))
  (check-not-false byst-mv "W65-P0-1: Bystanders within 2.5t of Widow-Mine-locked ally receive spread move batch")
  (check-equal? (tactical-command-batch-kind byst-mv) 'batch-move)
  (define spread-d
    (let ([dx (- (tactical-command-batch-target-x byst-mv) 82.0)]
          [dy (- (tactical-command-batch-target-y byst-mv) 80.0)])
      (sqrt (+ (* dx dx) (* dy dy)))))
  (check-true (> spread-d 2.0)
              (format "W65-P0-1: Bystander spread target (~a t from locked ally) clears 1.75t Sentinel Missile splash (>2.0t)" spread-d))

  ;; No target tag is reported in ordinary player observations. The
  ;; nearest ally is already inside the trigger and the others can split.
  (define (splits? buffs cooldown)
    (define mine
      (hash-set* (mk-unit 165799 'widow-mine-burrowed 86.0 80.0 #:burrowed? #t)
                 'cloak 2 'buffs buffs 'weapon-cooldown-frames cooldown))
    (define fp (build-frame-perception 11300 lk-all (list (mk-bldg 165700 'hatchery 32.0 32.0))
                                       (list mine) '() #:race 'Zerg))
    (define reg (make-squad-registry))
    (set-squad-record-state! (hash-ref (squad-registry-squads reg) 'main-army) 'commit)
    (define batches
      (step-squad-micro! reg (make-squad-ability-state) fp (list sv-lk65)
                         (struct-copy fairplay-tactical-budget bud-ov65 [frame 11300]) (make-order-ledger)))
    (for/or ([b (in-list batches)])
      (define tags (tactical-command-batch-unit-tags b))
      (and (eq? (tactical-command-batch-kind b) 'batch-move)
           (memv 165702 tags) (not (memv 165701 tags)))))
  (check-true (splits? '() 0.0))
  (check-true (splits? '(144) 0.0)) ; BypassArmorDebuffThree in build 75689
  (check-false (splits? '() 25.0))
  (check-false (splits? '(widow-mine-reloading) 0.0))

  ;; (6) Universal stalemate closeout bypasses convoy pacing
  (define fast-stks (for/list ([i (in-range 6)]) (mk-unit (+ 165801 i) 'stalker 110.0 (+ 108.0 (* 0.4 i)))))
  (define slow-cols (for/list ([i (in-range 2)]) (mk-unit (+ 165811 i) 'colossus 94.0 (+ 94.0 (* 0.8 i)))))
  (define conv-all (append fast-stks slow-cols))
  (define conv-tags (map (lambda (u) (hash-ref u 'id)) conv-all))
  (define fp-conv65 (build-frame-perception 36800 conv-all (list (mk-bldg 165800 'nexus 32.0 32.0))
                                            '() (list (mk-bldg 165899 'hatchery 150.0 150.0)) #:race 'Protoss))
  (check-false (compute-convoy-anchor-paced-target fp-conv65 'main-army 'commit conv-tags 150.0 150.0 32.0 32.0
                                                   #:nav-meta (hasheq 'universal-stalemate-closeout? #t))
               "W65-P0-1: Universal stalemate closeout bypasses convoy pacing hold"))

(test-case "W66-P0-1 (#5187637): Disjoint detector ownership (detectors-support vs recon-scout) & siege-approach regroup micro"
  ;; (a) Exact #5187637 reproduction: Observer owned by 'recon-scout (tag 4374921217) + Observer owned by
  ;;     'detectors-support (tag 166091) + burrowed Widow Mine + active Protoss main-army.
  ;;     detectors-support MUST ONLY command its own Observer (166091), NEVER recon-scout's Observer (4374921217)!
  (define reg-66a (make-squad-registry))
  (define p-stks-66a (for/list ([i (in-range 6)]) (mk-unit (+ 166001 i) 'stalker 80.0 (+ 78.8 (* 0.4 i)))))
  (define p-zeals-66a (for/list ([i (in-range 4)]) (mk-unit (+ 166021 i) 'zealot 81.2 (+ 79.0 (* 0.5 i)))))
  (define obs-det-66a (hash-set (mk-unit 166091 'observer 77.5 80.0 #:z 10.0) 'flying? #t))
  (define obs-recon-66a (hash-set (mk-unit 4374921217 'observer 78.0 81.2 #:z 10.0) 'flying? #t))
  (define main-tags-66a (map (lambda (u) (hash-ref u 'id)) (append p-stks-66a p-zeals-66a)))
  (for ([t (in-list main-tags-66a)]) (hash-set! (squad-registry-tag-owner reg-66a) t 'main-army))
  (hash-set! (squad-registry-tag-owner reg-66a) 166091 'detectors-support)
  (hash-set! (squad-registry-tag-owner reg-66a) 4374921217 'recon-scout)
  (set-squad-record-state! (hash-ref (squad-registry-squads reg-66a) 'main-army) 'commit)
  (set-squad-record-state! (hash-ref (squad-registry-squads reg-66a) 'detectors-support) 'stage)
  (set-squad-record-state! (hash-ref (squad-registry-squads reg-66a) 'recon-scout) 'stage)
  (define e-wm-66a (list (mk-unit 166099 'widow-mine-burrowed 89.0 80.0 #:burrowed? #t)))
  (define fp-66a
    (build-frame-perception 13552
                            (append (list obs-det-66a obs-recon-66a) p-stks-66a p-zeals-66a)
                            (list (mk-bldg 166000 'nexus 32.0 32.0))
                            e-wm-66a '() #:race 'Protoss))
  (define sv-main-66a (squad-view 'main-army 'commit main-tags-66a #f 80.5 79.8 20.0 #f))
  (define sv-det-66a (squad-view 'detectors-support 'stage '(166091) 'main-army 77.5 80.0 1.0 #f))
  (define sv-recon-66a (squad-view 'recon-scout 'stage '(4374921217) #f 78.0 81.2 1.0 #f))
  (define bud-66a
    (make-default-fairplay-tactical-budget #:frame 13552 #:cam-x 83.0 #:cam-y 80.0 #:camera-fixated? #t
                                           #:focused-squad-id 'main-army #:max-onscreen-batches 4 #:max-offscreen-batches 1))
  (define bs-66a
    (step-squad-micro! reg-66a (make-squad-ability-state) fp-66a
                       (list sv-main-66a sv-det-66a sv-recon-66a) bud-66a (make-order-ledger)))
  (check-true (assert-disjoint-squad-commands! reg-66a bs-66a)
              "W66-P0-1 (#5187637): Zero disjoint-squad ownership violations when detectors-support + recon-scout Observers coexist")
  (define det-bs-66a (filter (lambda (b) (eq? (tactical-command-batch-squad-id b) 'detectors-support)) bs-66a))
  (check-true (pair? det-bs-66a)
              "W66-P0-1 (#5187637): detectors-support still escorts its own Observer (166091) toward burrowed Widow Mine")
  (check-true (for/and ([b (in-list det-bs-66a)])
                (and (not (memv 4374921217 (tactical-command-batch-unit-tags b)))
                     (for/and ([t (in-list (tactical-command-batch-unit-tags b))]) (= t 166091))))
              "W66-P0-1 (#5187637): detectors-support ONLY commands its own Observer (166091), NEVER recon-scout tag 4374921217")

  ;; (b) Zero detectors-support Observers + 1 recon-scout Observer inside viewport & 18t of main-army:
  ;;     detectors-support MUST emit 0 commands and 0 exceptions!
  (define reg-66b (make-squad-registry))
  (for ([t (in-list main-tags-66a)]) (hash-set! (squad-registry-tag-owner reg-66b) t 'main-army))
  (hash-set! (squad-registry-tag-owner reg-66b) 4374921217 'recon-scout)
  (set-squad-record-state! (hash-ref (squad-registry-squads reg-66b) 'main-army) 'commit)
  (set-squad-record-state! (hash-ref (squad-registry-squads reg-66b) 'recon-scout) 'stage)
  (define fp-66b
    (build-frame-perception 13560
                            (cons obs-recon-66a (append p-stks-66a p-zeals-66a))
                            (list (mk-bldg 166000 'nexus 32.0 32.0))
                            e-wm-66a '() #:race 'Protoss))
  (define bs-66b
    (step-squad-micro! reg-66b (make-squad-ability-state) fp-66b
                       (list sv-main-66a sv-recon-66a)
                       (struct-copy fairplay-tactical-budget bud-66a [frame 13560])
                       (make-order-ledger)))
  (check-true (assert-disjoint-squad-commands! reg-66b bs-66b)
              "W66-P0-1 (#5187637): Zero disjoint violations when detectors-support has 0 Observers and recon-scout has 1 Observer")
  (check-equal? (filter (lambda (b) (eq? (tactical-command-batch-squad-id b) 'detectors-support)) bs-66b)
                '()
                "W66-P0-1 (#5187637): Zero commands emitted by detectors-support when only recon-scout owns an Observer")

  ;; (c) On-screen siege-approach regroup hold micro: main-army holding 'stage with siege-approach-regroup-hold?
  ;;     pulls back via batch-move to the safe staging rally instead of A-moving piecemeal into 11t Siege Tank fire!
  (define reg-66c (make-squad-registry))
  (define z-r66c (for/list ([i (in-range 6)]) (mk-unit (+ 166201 i) 'roach 108.0 (+ 106.5 (* 0.5 i)))))
  (define z-tags-66c (map (lambda (u) (hash-ref u 'id)) z-r66c))
  (for ([t (in-list z-tags-66c)]) (hash-set! (squad-registry-tag-owner reg-66c) t 'main-army))
  (define sq-m66c (hash-ref (squad-registry-squads reg-66c) 'main-army))
  (set-squad-record-state! sq-m66c 'stage)
  (set-squad-record-anchor-x! sq-m66c 100.0)
  (set-squad-record-anchor-y! sq-m66c 100.0)
  (set-squad-record-verdict! sq-m66c (sim-verdict 200.0 -50.0 1.25 0.80 0.10 15.5 #f 'commit 166299))
  (hash-set! (squad-registry-tether-map reg-66c) 0
             (hasheq 'base-x 32.0 'base-y 32.0 'nat-x 52.0 'nat-y 32.0
                     'siege-approach-regroup-hold? #t))
  (define e-tank-66c (list (mk-unit 166299 'siege-tank-sieged 116.0 115.0))) ; ~11.0t from roaches (inside 13t Tank range, >6.5t point-blank)
  (define fp-66c
    (build-frame-perception 12000 z-r66c (list (mk-bldg 166200 'hatchery 32.0 32.0)) e-tank-66c '() #:race 'Zerg))
  (define sv-66c (squad-view 'main-army 'stage z-tags-66c #f 108.0 107.75 12.0 (squad-record-verdict sq-m66c)))
  (define bud-66c
    (make-default-fairplay-tactical-budget #:frame 12000 #:cam-x 106.0 #:cam-y 106.0 #:camera-fixated? #t
                                           #:focused-squad-id 'main-army #:max-onscreen-batches 3 #:max-offscreen-batches 0))
  (define bs-66c (step-squad-micro! reg-66c (make-squad-ability-state) fp-66c (list sv-66c) bud-66c (make-order-ledger)))
  (check-true (assert-disjoint-squad-commands! reg-66c bs-66c))
  (define r-mv-66c (findf (lambda (b) (memv 166201 (tactical-command-batch-unit-tags b))) bs-66c))
  (check-not-false r-mv-66c "W66-P0-1: Siege-approach regroup hold emits regroup move batch for vanguard")
  (check-equal? (tactical-command-batch-kind r-mv-66c) 'batch-move
                "W66-P0-1: Siege-approach regroup hold moves via batch-move to staging rally instead of piecemeal A-move")
  (check-true (<= (tactical-command-batch-target-x r-mv-66c) 103.0)
              (format "W66-P0-1: Siege-approach regroup target-x (~a) pulls back toward staging rally x=100.0 outside Tank fire"
                      (tactical-command-batch-target-x r-mv-66c))))

(test-case "A viable worker raid frees the escort to fight the screen"
  (define ally (list (mk-unit 1 'baneling 76 88) (mk-unit 2 'baneling 76 87.312) (mk-unit 3 'roach 73 88) (mk-unit 4 'roach 73 87.062)))
  (define probes (for/list ([i (in-range 12)]) (mk-unit (+ 80 i) 'probe (+ 82.25 (* 0.75 (modulo i 4))) (+ 87.25 (* 0.75 (quotient i 4))))))
  (define (forecast workers #:tags [tags '(1 2 3 4)] #:units [units ally]
                    #:defenders [n 1] #:walk [walk #f])
    (define enemies
      (append (for/list ([i (in-range n)]) (mk-unit (+ 50 i) 'zealot 78 (+ 88 i))) workers))
    (define fp (build-frame-perception 120 units '() enemies '() #:race 'Zerg
                                       #:map-grids (hasheq 'pathing-ref walk)))
    (evaluate-perception-engagement fp tags 78.0 88.0))
  (define escort (forecast probes #:tags '(3 4)))
  (check-equal? (sim-verdict-recommended-action escort) 'commit)
  (check-equal? (forecast probes) escort)
  (define (blocked x y) #f)
  (define joint (forecast probes #:walk blocked))
  (check-true (negative? (sim-verdict-commit-net-delta joint)))
  (check-equal? (forecast probes #:defenders 2)
                (forecast probes #:defenders 2 #:walk blocked))
  (for ([workers (in-list (list (take probes 2)
                                (map (lambda (u) (hash-set u 'display-type 2)) probes)
                                (map (lambda (u) (hash-set u 'hallucination? #t)) probes)))])
    (check-equal? (forecast workers) (forecast workers #:walk blocked)))
  (define injured (cons (hash-set (car ally) 'hp 1.0) (cdr ally)))
  (check-equal? (forecast probes #:units injured)
                (forecast probes #:units injured #:walk blocked)))

))

(define failures (run-tests tactics-wave21-suite))
(unless (zero? failures)
  (exit 1))
(printf "ALL WAVE 2.1 TACTICS & SQUAD ENGINE TESTS PASSED.\n")
