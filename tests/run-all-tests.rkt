#lang racket/base

;; =============================================================================
;; `#lang sc-bot` & Clean-Sheet v2 Unified Test Runner (`tests/run-all-tests.rkt`)
;;
;; Verifies:
;;   1. Core `#lang sc-bot` compiler, capability semiring, 7-component `sc-grade`
;;      algebra, 12-family soundness mutation suite, resugaring, and chordal coloring.
;;   2. Persistent perception grid, Hinze-Paterson finger tree, Huet focus zipper,
;;      geometry/wall-in solvers, combat evaluation, Mirror-Mind, and OWM.
;;   3. All 4 race bot definitions (`bots/Mothman-{Z,P,T,R}.rkt`), replay decompiler,
;;      crash/contract self-checks, and live v2 `step-live-bot-runtime!`.
;;   4. With --full, all active v2 domain & wire unit suites (`builds`, `macro`, `tactics`,
;;      `fairplay`, `typed-commands`, `sc2-protobuf-ws`, `worker-saturation-policy`,
;;      `macro-ability-policy`, `mode-and-stealth-safety`, `frame-perception`,
;;      and `canonical-base-counting`).
;; =============================================================================

(require racket/list
         racket/math
         racket/runtime-path
         "../compiler/syntax.rkt"
         "../lib/sc2-types.rkt"
         "../lib/sc2-game-constants.rkt"
         "../lib/sc2-bayesian.rkt"
         (except-in "../lib/sc2-geometry.rkt" aabb-overlaps?)
         "../lib/sc2-pathing.rkt"
         "../lib/sc2-placement.rkt"
         "../lib/sc2-combat-eval.rkt"
         "../lib/sc2-logging.rkt"
         "../lib/perception-grid.rkt"
         "../lib/econ-ledger.rkt"
         (except-in "../lib/plan-sim.rkt"
                    MORPH-VIKING-ASSAULT-ABILITY-ID
                    MORPH-VIKING-FIGHTER-ABILITY-ID)
         "../lib/tactics-sim.rkt"
         "../lib/mirror-mind-predictor.rkt"
         "../lib/opponent-world-model.rkt"
         "../lib/bot-runtime.rkt"
         "../bots/Mothman-Z.rkt"
         "../bots/Mothman-P.rkt"
         "../bots/Mothman-T.rkt"
         "../bots/Mothman-R.rkt"
         "../tools/sc2-replay-decompiler.rkt"
         (except-in "../lib/bot-crash-fuzzer.rkt" compute-shadow-ledger)
         "../lib/sc2-proto-wire-verifier.rkt")

(define-runtime-path HERE ".")
(current-directory (simplify-path (build-path HERE "..")))

(define ALL-SUB-SUITES
  '("builds-dsl-and-validator-test.rkt"
    "goal-cortex-test.rkt"
    "macro-engine-test.rkt"
    "counter-comp-solver-test.rkt"
    "tactics-squad-and-sim-test.rkt"
    "prismatic-alignment-test.rkt"
    "scan-coverage-test.rkt"
    "pro-spellcaster-micro-test.rkt"
    "squad-tactics-test.rkt"
    "fairplay-budget-test.rkt"
    "fairplay-controller-test.rkt"
    "worker-transfer-attention-test.rkt"
    "construction-route-test.rkt"
    "geyser-construction-test.rkt"
    "gas-transfer-safety-test.rkt"
    "typed-commands-test.rkt"
    "worker-saturation-policy-test.rkt"
    "mineral-transfer-donors-test.rkt"
    "expansion-relocation-test.rkt"
    "macro-ability-policy-test.rkt"
    "l66-mode-and-stealth-safety-test.rkt"
    "l89-frame-perception-test.rkt"
    "l96b-canonical-base-counting-test.rkt"
    "sc2-protobuf-ws-test.rkt"
    "sc2-proto-full-audit-test.rkt"
    "live-game-clock-test.rkt"
    "wire-schema-contract-test.rkt"
    "w35-runtime-ports-test.rkt"
    "w36-runtime-perf-and-creep-test.rkt"
    "w40-squad-cohesion-test.rkt"
    "w40-combat-sim-turtle-test.rkt"
    "bo-executor-test.rkt"
    "infra-scaler-test.rkt"
    "resource-ledger-test.rkt"
    "greater-spire-research-test.rkt"
    "brood-escort-test.rkt"
    "morph-parents-test.rkt"
    "morph-muster-test.rkt"
    "zerg-larva-budget-test.rkt"
    "supply-governor-test.rkt"
    "defender-before-research-test.rkt"
    "squad-abilities-test.rkt"
    "squad-micro-test.rkt"
    "squad-registry-test.rkt"
    "recent-contact-test.rkt"
    "local-combat-loss-test.rkt"
    "mineral-melee-breach-test.rkt"
    "worker-target-test.rkt"
    "mineral-evac-route-test.rkt"
    "evac-arrival-test.rkt"
    "terran-addon-test.rkt"
    "training-slots-test.rkt"
    "l73-wire-governor-test.rkt"
    "w74-mineral-defense-and-vc-protoss-test.rkt"
    "w75-mineral-hazards-pro-parity-and-arbiter-test.rkt"
    "w76-harass-econ-queen-actuation-and-aa-test.rkt"
    "w77-pro-fairplay-scheduler-test.rkt"))

;; The default command checks the core runtime and small policy suites.
;; The release command also runs the simulations, training and wire tests.
(define full? (member "--full" (vector->list (current-command-line-arguments))))
(when (member "--list" (vector->list (current-command-line-arguments)))
  (for ([file (in-list ALL-SUB-SUITES)])
    (displayln (build-path HERE file)))
  (exit 0))
(define SUB-SUITE-FILES
  (if full?
      ALL-SUB-SUITES
      '("builds-dsl-and-validator-test.rkt"
        "squad-abilities-test.rkt"
        "squad-micro-test.rkt"
        "squad-registry-test.rkt"
        "l89-frame-perception-test.rkt"
        "l96b-canonical-base-counting-test.rkt")))

(define total-assertions 0)
(define suite-start-total-ms (current-inexact-monotonic-milliseconds))

(define (assert-true! cond-val [msg "assertion failed"])
  (set! total-assertions (add1 total-assertions))
  (unless cond-val
    (error 'assert-true! "~a" msg)))

(define (assert-eq! actual expected [msg "equality assertion failed"])
  (set! total-assertions (add1 total-assertions))
  (unless (equal? actual expected)
    (error 'assert-eq! "~a: expected ~v, got ~v" msg expected actual)))

(define-syntax-rule (run-suite label body ...)
  (begin
    (printf "  [TEST] ~a ... " label)
    (flush-output)
    (define t0 (current-inexact-monotonic-milliseconds))
    (let ()
      body ...)
    (define elapsed-ms (inexact->exact (round (- (current-inexact-monotonic-milliseconds) t0))))
    (printf "OK (~a ms)\n" elapsed-ms)
    (flush-output)))

(printf "============================================================================\n")
(printf "  Running #lang sc-bot & Clean-Sheet v2 Verification Suite\n")
(printf "============================================================================\n\n")

;; 1.1 Morton 2D Encoding & Persistent Perception Grid
(run-suite "1.1 Morton 2D Encoding & Persistent Perception Grid Crit-Bit Query"
  (define pts '((10 20 101) (35 42 102) (60 70 103) (102 112 104) (61 71 105) (8 9 106)))
  (for ([p (in-list pts)])
    (define k (morton-encode-2d (first p) (second p)))
    (define-values (dx dy) (morton-decode-2d k))
    (assert-eq! dx (first p))
    (assert-eq! dy (second p)))
  (define pg (make-perception-grid))
  (define entries
    (for/list ([p (in-list pts)])
      (unit-entry (third p) 'marine 10 45 50 (first p) (second p))))
  (define pg1 (perception-grid-ingest-frame! pg 1 '() entries))
  (define in-box (perception-grid-query-box pg1 'enemy 58 68 65 75))
  (assert-eq! (length in-box) 2)
  (define in-box-ids (map unit-entry-id in-box))
  (assert-true! (and (member 103 in-box-ids) (member 105 in-box-ids))))

;; 1.2 Hinze-Paterson 2-3 Monoidal Finger Tree
(run-suite "1.2 Hinze-Paterson 2-3 Monoidal Finger Tree: Cached Measure & O(log N) split-by-dps"
  (define units
    (for/list ([i (in-range 1 21)])
      (unit-entry i 'marine 10 45 50 (+ 30 (* i 2)) 32)))
  (define ft (ft-from-list units))
  (define m (ft-measure ft))
  (assert-eq! (combat-measure-count m) 20)
  (assert-eq! (combat-measure-dps m) 200)
  (assert-eq! (combat-measure-hp m) 900)
  (assert-eq! (combat-measure-cost m) 1000)
  (define-values (van res) (split-by-dps ft 135))
  (assert-eq! (combat-measure-count (ft-measure van)) 14)
  (assert-eq! (combat-measure-count (ft-measure res)) 6)
  (define recombined (ft-append van res))
  (assert-eq! (combat-measure-dps (ft-measure recombined)) 200)
  (assert-eq! (length (ft-to-list recombined)) 20))

;; 1.3 Huet Focus Zipper
(run-suite "1.3 Huet Focus Zipper: O(|b1 - b2|) Choke Switching & O(1) Speculative Rollback"
  (define z0 (make-zipper '(base-main choke-nat choke-third bridge-center enemy-nat)))
  (assert-eq! (zipper-focus z0) 'base-main)
  (define z-cp (zipper-checkpoint z0))
  (define z2 (zipper-move-to-index z-cp 3))
  (assert-eq! (zipper-focus z2) 'bridge-center)
  (define z-upd (zipper-update z2 (lambda (_x) 'fortified-bridge)))
  (assert-eq! (zipper-focus z-upd) 'fortified-bridge)
  (define z-rb (zipper-rollback z-upd))
  (assert-eq! (zipper-focus z-rb) 'base-main))

;; 2.1 CapUnit 5-Element Capability Semiring & 7-Component sc-grade Algebra
(run-suite "2.1 CapUnit 5-Element Capability Semiring & 7-Component sc-grade Algebra"
  (for ([c (in-list CAP-ELEMENTS)])
    (assert-true! (cap-valid? c))
    (assert-eq! (cap-add 'Zero c) c)
    (assert-eq! (cap-add c 'Zero) c)
    (assert-eq! (cap-mul 'Zero c) 'Zero)
    (assert-eq! (cap-mul 'One c) c))
  (assert-eq! (cap-add 'One 'One) 'Many)
  (assert-eq! (cap-add 'Borrowed 'Borrowed) 'Shared)
  (assert-true! (cap-leq? 'One 'One))
  (assert-true! (not (cap-leq? 'Many 'One)))
  (define g1 (sc-grade 'One 100 50 2 3 'fixated 'visible-only))
  (define g2 (sc-grade 'One 150 25 2 4 'saccade 'scouted-memory))
  (define g-seq (grade-seq g1 g2))
  (define g-par (grade-par g1 g2))
  (assert-eq! (sc-grade-cap g-seq) 'One)
  (assert-eq! (sc-grade-cap g-par) 'Many)
  (assert-eq! (sc-grade-minerals g-seq) 250)
  (assert-eq! (sc-grade-gas g-seq) 75)
  (assert-eq! (sc-grade-supply g-seq) 4)
  (assert-eq! (sc-grade-apm g-seq) 7))

;; 2.2 12/12 (100%) Soundness Mutation Kill Rate
(run-suite "2.2 12/12 (100%) Soundness Mutation Kill Rate across All Safety Families"
  (define report (run-soundness-mutation-suite))
  (assert-eq! (hash-ref report 'total) 12)
  (assert-eq! (hash-ref report 'killed) 12)
  (assert-eq! (hash-ref report 'kill-rate) 1)
  (for ([fam (in-list ALL-MUTATION-FAMILIES)])
    (assert-true! (check-mutation-killed? fam))))

;; 2.3 3-Span Provenance Resugaring, Chordal Coloring & Auto-Repair
(run-suite "2.3 3-Span Provenance Resugaring (0 Gensym Leaks), Chordal Coloring & Auto-Repair"
  (define raw-pspan
    (make-provenance-span
     "bots/Mothman-Z.rkt:24:2"
     "compiler/syntax.rkt:def-posture"
     "bots/Mothman-Z.rkt:31:0"
     '(seq>> (train drone_104) (build spawning-pool_209) (morph tmp$lair))))
  (assert-true! (verify-zero-gensym-leaks? raw-pspan))
  (define resugared (resugar-macro-step raw-pspan))
  (assert-eq! (provenance-span-expr resugared)
              '(seq>> (train drone) (build spawning-pool) (morph lair)))
  (define squad-graph
    '((vanguard . (flank-left support-casters))
      (flank-left . (vanguard support-casters))
      (support-casters . (vanguard flank-left drop-harass))
      (drop-harass . (support-casters))))
  (define coloring (chordal-color-squads squad-graph))
  (assert-true! (verify-proper-coloring? squad-graph coloring))
  (define over-demand (sc-grade 'Many 900 500 20 50 'offscreen-error 'maphack-error))
  (define budget (sc-grade 'One 400 200 10 20 'saccade 'diffusion-prior))
  (define repaired (auto-repair-bot-grade over-demand budget))
  (assert-true! (grade-leq? repaired budget)))

;; 3.1 Build-Order Combinator Compatibility Shim & Choke Wall-In Solver
(run-suite "3.1 Build-Order Combinator Shim, Wall-In Solver, FAP Hysteresis & Combat Eval"
  (define bo
    (seq>> (auto-supply 'Zerg (bo-step '(train drone) 50 0 1))
           (saturate-bases 'Zerg 2)))
  (define steps (compile-build-order bo))
  (assert-true! (>= (length steps) 7))
  (assert-eq! (first steps) '(train overlord))
  (define ffe-wall (solve-choke-wall-in 30 30 9 PROTOSS-FFE-BUILDINGS))
  (assert-true! (wall-solution-valid-ref ffe-wall))
  (assert-true! (wall-solution-zergling-tight-ref ffe-wall))
  (assert-eq! (fap-posture-with-hysteresis -20 'hold) 'retreat)
  (assert-eq! (fap-posture-with-hysteresis 30 'retreat) 'attack)
  (assert-true! (> (lanchester-snowball-advantage 400 200) 0)))

;; 4.1 Race Bot Specs Compile & Pass Coeffect-Effect Grades
(run-suite "4.1 Mothman Z/P/T/R Bot Specs Compile & Pass Coeffect-Effect Grades"
  (define budget (sc-grade 'Many 1000 1000 30 40 'saccade 'diffusion-prior))
  (for ([b (in-list (list zerg-overmind-12hatch-bot
                          protoss-stardust-ffe-bot
                          terran-pluto-siege-ghost-bot
                          random-chameleon-allrace-bot))])
    (assert-true! (bot-spec? b))
    (assert-true! (check-bot-grade! (bot-spec-grade b) budget (bot-spec-name b)))))

;; 5.1 Replay Decompiler, v2 Live Runtime, Mirror-Mind & Contract Self-Checks
(run-suite "5.1 Replay Decompiler, v2 Live Runtime, Random Morphing & Contract Self-Checks"
  (define dec (decompile-sc2-replay-to-sc-bot "replays/Serral_ZvP_2024.SC2Replay"
                                              #:player-name 'Serral
                                              #:race 'Zerg))
  (assert-true! (hash-ref dec 'grade-valid?))
  (assert-true! (verify-decompiled-replay-convergence dec))
  (define rt (make-zerg-overmind-runtime))
  (define res
    (step-live-bot-runtime!
     rt
     (hash 'frame 120
           'minerals 250
           'gas 50
           'supply-used 13
           'supply-cap 14
           'supply-left 1
           'pending-supply 0
           'ally-units (list (hash 'id 10 'type 'drone 'x 32.5 'y 32.5 'hp 40)
                             (hash 'id 11 'type 'larva 'x 32.0 'y 32.0 'hp 25))
           'ally-buildings (list (hash 'id 101 'type 'hatchery 'x 32.5 'y 32.5 'hp 1500 'build-progress 1.0))
           'enemy-units '())))
  (define acts (hash-ref res 'actions))
  (assert-true! (pair? acts))
  (assert-true! (sc-grade? (derive-grades-from-bot-ast acts)))
  (for ([actual-r '(Zerg Protoss Terran)])
    (define rt-rand (make-random-chameleon-runtime))
    (define unit-sym (case actual-r [(Zerg) 'drone] [(Protoss) 'probe] [(Terran) 'scv]))
    (define r-res
      (step-live-bot-runtime!
       rt-rand
       (hash 'frame 0 'actual-race actual-r 'minerals 200 'gas 0
             'supply-used 12 'supply-cap 15 'supply-left 3
             'ally-units (list (hash 'id 10 'type unit-sym 'x 32.5 'y 32.5 'hp 40))
             'ally-buildings '() 'enemy-units '())))
    (assert-eq! (hash-ref r-res 'actual-race) actual-r))
  (define self-chk (run-contract-self-checks! #:print-report? #f))
  (assert-eq! (car self-chk) (cdr self-chk)))

;; 6. Active v2 Domain, Policy, Perception & Wire Unit Suites
(for ([sub-file (in-list SUB-SUITE-FILES)])
  (collect-garbage 'major)
  (run-suite (format "Sub-Suite ~a" sub-file)
    (define p (build-path HERE sub-file))
    (assert-true! (file-exists? p) (format "missing sub-suite ~a" sub-file))
    (dynamic-require p #f)))

(define total-elapsed-ms
  (inexact->exact (round (- (current-inexact-monotonic-milliseconds) suite-start-total-ms))))
(printf "\n============================================================================\n")
(printf "  ~a #lang sc-bot & v2 TESTS PASSED (~a core assertions + ~a sub-suites, ~a ms total)!\n"
        (if full? "ALL" "FAST") total-assertions (length SUB-SUITE-FILES) total-elapsed-ms)
(printf "============================================================================\n")
