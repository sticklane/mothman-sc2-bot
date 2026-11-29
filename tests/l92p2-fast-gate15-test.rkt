#lang racket/base

;; =============================================================================
;; Unit & Self-Verification Suite: `tests/l92p2-fast-gate15-test.rkt`
;;
;; Verifies Gate 1.5 Fast-Iteration Tooling Lane A (`fast-gate15`):
;;   1. Clean baseline passes `headless-macro-sim` (`27/27` trajectories, `0`
;;      escrow/cloak/expansion/supply failures, LotV 900M/1800M patch depletion).
;;   2. Clean baseline passes `closed-loop-stability-audit` (`20/20` canonical
;;      80-tick scenarios + `.sexp`/`.json` `--fixtures-dir` loader).
;;   3. Clean baseline passes `behavioral-diff-gate` (`450` deterministic states
;;      = `150 Protoss + 150 Terran + 150 Zerg`, `0.0%` self-drift).
;;   4. Fault injection proves `headless-macro-sim` FAILS on an injected `100G`
;;      unescrowed gas-bleed leak during active tech escrow.
;;   5. Fault injection proves `closed-loop-stability-audit` FAILS on:
;;      (a) an injected `attack <-> retreat-regroup` posture oscillator,
;;      (b) a zero-displacement stalled mobile squad (wire-lease pin),
;;      (c) siege/unsiege mode oscillation under steady threat, and
;;      (d) a non-emergency ready-weapon transport pickup clip.
;;   6. Perturbation proves `behavioral-diff-gate --expect-races Z` FAILS when
;;      a Terran decision is perturbed, while `--expect-races T,Z` PASSES.
;; =============================================================================

(require json
         rackunit
         rackunit/text-ui
         racket/file
         racket/list
         racket/path
         racket/string
         "../lib/sc2-game-constants.rkt"
         "../lib/priority-macro-brain.rkt"
         "../lib/headless-macro-sim.rkt"
         "../lib/closed-loop-stability-audit.rkt"
         "../tools/behavioral-diff-gate.rkt")

(define l92p2-fast-gate15-suite
  (test-suite
   "Loop 92 Phase-2 Gate 1.5 Headless Macro, Dynamical Stability & Behavioral Diff Gates"

   ;; -------------------------------------------------------------------------
   ;; 1. Clean Baseline: Pillar 1 (`headless-macro-sim`, 27/27 PASS)
   ;; -------------------------------------------------------------------------
   (test-case "Clean baseline passes all 27 (3 races x 9 scripts) headless macro trajectories"
     (define rep (run-headless-macro-sim))
     (check-equal? (hms-suite-report-trajectories-run rep) 27)
     (check-equal? (hms-suite-report-trajectories-passed rep) 27)
     (check-equal? (hms-suite-report-trajectories-failed rep) 0)
     (check-equal? (hms-suite-report-escrow-starvation-failures rep) 0)
     (check-equal? (hms-suite-report-cloak-detection-failures rep) 0)
     (check-equal? (hms-suite-report-peaceful-expansion-failures rep) 0)
     (check-equal? (hms-suite-report-supply-deadlock-failures rep) 0)

     ;; Verify LotV 4x900M + 4x1800M patch depletion & split-map expansion milestones
     (define results (hms-suite-report-results rep))
     (define p-peace
       (findf (lambda (r)
                (and (eq? (hms-trajectory-result-race r) 'Protoss)
                     (eq? (hms-trajectory-result-script r) 'peaceful-macro-3base)))
              results))
     (define z-split
       (findf (lambda (r)
                (and (eq? (hms-trajectory-result-race r) 'Zerg)
                     (eq? (hms-trajectory-result-script r) 'split-map-200-14m00)))
              results))
     (check-not-false p-peace)
     (check-true (>= (hms-trajectory-result-final-bases p-peace) 3))
     (check-true (>= (hms-trajectory-result-depleting-bases p-peace) 1))
     (check-true (< (hms-trajectory-result-supply-blocked-ratio p-peace) 0.08))
     (check-not-false z-split)
     (check-true (>= (hms-trajectory-result-final-bases z-split) 4))

     (define js (hms-suite-report->jsexpr rep))
     (check-true (hash-ref js 'passed #f))
     (check-equal? (hash-ref js 'trajectories_run 0) 27))

   ;; -------------------------------------------------------------------------
   ;; 2. Clean Baseline: Pillar 2 (`closed-loop-stability-audit`, >= 18/18 PASS + Fixtures)
   ;; -------------------------------------------------------------------------
   (test-case "Clean baseline passes all 20 canonical 80-tick stability scenarios and .sexp/.json fixtures"
     (define tmp-dir (make-temporary-file "gate15-fixtures-~a" 'directory (string->path "/tmp")))
     (dynamic-wind
       void
       (lambda ()
         ;; Write one .sexp incident fixture and one .json incident fixture
         ;; matching `tools/extract-incident-fixture.py` schema
         (define sexp-path (build-path tmp-dir "inc-protoss.sexp"))
         (define json-path (build-path tmp-dir "inc-terran.json"))
         (call-with-output-file sexp-path
           (lambda (p)
             (write
              '((incident-id . "inc-protoss-sexp")
                (race . "P")
                (frame-start . 5000)
                (frame-end . 5320)
                (expected-invariant . "posture_flips_per_15s<=3")
                (snapshots
                 ((frame . 5000)
                  (ally-units
                   ((tag . 10001) (type . "stalker") (x . 70.0) (y . 70.0) (hp . 80.0) (shields . 80.0))
                   ((tag . 10002) (type . "stalker") (x . 71.0) (y . 70.0) (hp . 80.0) (shields . 80.0))
                   ((tag . 10003) (type . "immortal") (x . 69.5) (y . 70.5) (hp . 200.0) (shields . 100.0)))
                  (enemy-units
                   ((tag . 20001) (type . "roach") (x . 138.0) (y . 138.0) (hp . 145.0))))))
              p))
           #:exists 'replace)
         (call-with-output-file json-path
           (lambda (p)
             (write-json
              (hasheq 'incident-id "inc-terran-json"
                      'race "T"
                      'frame-start 6000
                      'frame-end 6320
                      'expected-invariant "stalled_mobile_squad_frames==0"
                      'snapshots
                      (list (hasheq 'frame 6000
                                    'ally-units
                                    (list (hasheq 'tag 10101 'type "marine" 'x 72.0 'y 72.0 'hp 55.0 'shields 0.0)
                                          (hasheq 'tag 10102 'type "marauder" 'x 71.0 'y 72.0 'hp 125.0 'shields 0.0)
                                          (hasheq 'tag 10103 'type "marauder" 'x 71.5 'y 71.0 'hp 125.0 'shields 0.0))
                                    'enemy-units
                                    (list (hasheq 'tag 20101 'type "stalker" 'x 140.0 'y 140.0 'hp 80.0 'shields 80.0)))))
              p))
           #:exists 'replace)

         (define rep (run-closed-loop-stability-audit #:fixtures-dir tmp-dir))
         (check-true (>= (clsa-suite-report-scenarios-run rep) 20))
         (check-equal? (clsa-suite-report-scenarios-run rep) 22)
         (check-equal? (clsa-suite-report-scenarios-passed rep) 22)
         (check-equal? (clsa-suite-report-scenarios-failed rep) 0)
         (check-true (<= (clsa-suite-report-max-posture-flips-per-15s rep) 3))
         (check-equal? (clsa-suite-report-total-stalled-mobile-squad-frames rep) 0)
         (check-equal? (clsa-suite-report-total-siege-unsiege-oscillations rep) 0)
         (check-equal? (clsa-suite-report-total-clipped-ready-weapon-pickups rep) 0))
       (lambda ()
         (when (directory-exists? tmp-dir)
           (delete-directory/files tmp-dir)))))

   ;; -------------------------------------------------------------------------
   ;; 3. Clean Baseline & Collateral Perturbation: Pillar 3 (`behavioral-diff-gate`)
   ;; -------------------------------------------------------------------------
   (test-case "Behavioral diff gate writes 450-state baseline (0.0% self-drift) and catches unexpected Terran drift"
     (define tmp-dir (make-temporary-file "gate15-bdg-~a" 'directory (string->path "/tmp")))
     (dynamic-wind
       void
       (lambda ()
         (define base-path (build-path tmp-dir "baseline.sexp"))
         (define-values (written-entries _ms)
           (write-behavioral-baseline! base-path))
         (check-equal? (length written-entries) 450)
         (check-equal? (count (lambda (e) (eq? (bdg-entry-race e) 'Protoss)) written-entries) 150)
         (check-equal? (count (lambda (e) (eq? (bdg-entry-race e) 'Terran)) written-entries) 150)
         (check-equal? (count (lambda (e) (eq? (bdg-entry-race e) 'Zerg)) written-entries) 150)

         ;; Clean self-check must report 0.0% drift across all 3 races
         (define clean-rep
           (check-behavioral-baseline base-path
                                      #:expect-races ""
                                      #:max-unexpected-drift 0.0))
         (check-true (bdg-check-report-passed? clean-rep))
         (for ([rd (in-list (bdg-check-report-race-drifts clean-rep))])
           (check-equal? (bdg-race-drift-changed-states rd) 0))

         ;; Perturb a Terran decision while declaring `--expect-races Z` -> MUST FAIL!
         (define terran-perturber
           (lambda (e)
             (if (and (eq? (bdg-entry-race e) 'Terran)
                      (eq? (bdg-entry-scenario e) 'macro-3base))
                 (struct-copy bdg-entry e
                              [top3-pmb-ids '(battlecruiser fusion-core scv)]
                              [worker-cap (+ 7 (bdg-entry-worker-cap e))])
                 e)))
         (define fail-rep
           (check-behavioral-baseline base-path
                                      #:expect-races "Z"
                                      #:max-unexpected-drift 0.0
                                      #:perturber terran-perturber
                                      #:parallel? #f))
         (check-false (bdg-check-report-passed? fail-rep))
         (check-true (pair? (bdg-check-report-failure-reasons fail-rep)))
         (check-true (string-contains? (car (bdg-check-report-failure-reasons fail-rep)) "Terran"))

         ;; Declaring `--expect-races T,Z` authorizes Terran changes while Protoss stays 0.0% -> PASS!
         (define auth-rep
           (check-behavioral-baseline base-path
                                      #:expect-races "T,Z"
                                      #:max-unexpected-drift 0.0
                                      #:perturber terran-perturber
                                      #:parallel? #f))
         (check-true (bdg-check-report-passed? auth-rep)))
       (lambda ()
         (when (directory-exists? tmp-dir)
           (delete-directory/files tmp-dir)))))

   ;; -------------------------------------------------------------------------
   ;; 4. Fault Injection: Pillar 1 (`headless-macro-sim` Gas-Bleed Escrow Leak)
   ;; -------------------------------------------------------------------------
   (test-case "Fault injection proves headless-macro-sim catches an unescrowed 100G gas-bleed escrow leak"
     ;; Inject a synthetic unescrowed 100G leak whenever Zerg is saving gas for Lair/tech
     ;; (modeling a lower-priority Roach/Ravager/Baneling spend ignoring escrow floors).
     (define gas-bleed-injector
       (lambda (st dec frame)
         (define sav (macro-brain-decision-saving-for dec))
         (when (and (not (eq? sav 'none))
                    (> (hms-state-gas st) 0)
                    (or (< (modulo frame (SC2-SECONDS->FRAMES 18.0)) HMS-DEFAULT-DT-FRAMES)
                        (>= (hms-state-gas st) 80)))
           (define leak (min (hms-state-gas st) 100))
           (set-hms-state-gas! st (- (hms-state-gas st) leak)))))

     (define leak-res
       (run-headless-macro-trajectory
        'Zerg 'capital-air-skytoss-8m00
        #:horizon-frames (SC2-SECONDS->FRAMES 600.0)
        #:fault-injector gas-bleed-injector))
     (check-false (hms-trajectory-result-passed? leak-res))
     (check-true (> (hms-trajectory-result-escrow-starvation-failures leak-res) 0))
     (check-true (pair? (hms-trajectory-result-diagnostics leak-res))))

   ;; -------------------------------------------------------------------------
   ;; 5. Fault Injection: Pillar 2 (`closed-loop-stability-audit` Dynamical Faults)
   ;; -------------------------------------------------------------------------
   (test-case "Fault injection proves closed-loop-stability-audit catches posture oscillation, squad stall, siege thrash & clipped pickup"
     ;; (a) Injected `attack <-> retreat-regroup` limit-cycle oscillator
     (define osc-res
       (run-closed-loop-stability-scenario
        'overwhelming-attack-push
        #:fault-injector
        (lambda (ctx tick _frame)
          (clsa-force-posture! ctx (if (even? tick) 'attack 'retreat-regroup)))))
     (check-false (clsa-scenario-result-passed? osc-res))
     (check-true (> (clsa-scenario-result-posture-flips-per-15s osc-res) 3))

     ;; (b) Injected wire-lease / builder role-lease pin causing zero-displacement squad stall
     (define stall-res
       (run-closed-loop-stability-scenario
        'overwhelming-attack-push
        #:fault-injector
        (lambda (ctx _tick _frame)
          (clsa-force-posture! ctx 'attack)
          (clsa-pin-mobile-units! ctx 9999))))
     (check-false (clsa-scenario-result-passed? stall-res))
     (check-true (> (clsa-scenario-result-stalled-mobile-squad-frames stall-res) 0))

     ;; (c) Injected rapid siege/unsiege mode thrashing under steady threat
     (define siege-thrash-res
       (run-closed-loop-stability-scenario
        'siege-tank-line
        #:fault-injector
        (lambda (ctx tick _frame)
          (when (and (> tick 0) (zero? (modulo tick 8)))
            (clsa-force-mode-toggle! ctx 100)))))
     (check-false (clsa-scenario-result-passed? siege-thrash-res))
     (check-true (> (clsa-scenario-result-siege-unsiege-oscillations siege-thrash-res) 0))

     ;; (d) Injected non-emergency ready-weapon backswing pickup clip
     (define clip-res
       (run-closed-loop-stability-scenario
        'warp-prism-immortal-backswing
        #:fault-injector
        (lambda (ctx tick _frame)
          (when (= tick 10)
            (clsa-force-ready-weapon-pickup! ctx 102)))))
     (check-false (clsa-scenario-result-passed? clip-res))
     (check-true (> (clsa-scenario-result-clipped-ready-weapon-pickups clip-res) 0)))))

(define failures (run-tests l92p2-fast-gate15-suite))
(unless (zero? failures)
  (exit 1))
(printf "l92p2-fast-gate15-test: ALL TESTS PASSED\n")
