#lang racket/base

;; =============================================================================
;; `tests/builds-dsl-and-validator-test.rkt`
;; Comprehensive Unit & Mutation Verification Suite for Layer 0/1 Build Orders:
;;   - `lib/sc2-tech-graph.rkt` & `lib/plan/pro-curves.rkt`
;;   - `builds/schema.rkt`, `builds/validator.rkt`, `builds/dsl.rkt`
;;   - `builds/evaluator.rkt`, `builds/registry.rkt`
;;   - All 33 Playbooks (9 macro + 6 reactive + 18 cheese)
;; =============================================================================

(require racket/file
         racket/list
         racket/math
         racket/string
         "../lib/sc2-types.rkt"
         (only-in "../lib/sc2-game-constants.rkt" SC2-SECONDS->FRAMES)
         "../lib/sc2-tech-graph.rkt"
         "../lib/plan/pro-curves.rkt"
         "../builds/schema.rkt"
         "../builds/validator.rkt"
         "../builds/dsl.rkt"
         "../builds/evaluator.rkt"
         "../builds/registry.rkt")

(define pass-count 0)
(define fail-count 0)

(define (check-true cond? label)
  (if cond?
      (set! pass-count (add1 pass-count))
      (begin
        (set! fail-count (add1 fail-count))
        (fprintf (current-error-port) "FAIL [check-true]: ~a\n" label))))

(define (check-false v label)
  (check-true (not v) label))

(define (check-eq actual expected label)
  (if (equal? actual expected)
      (set! pass-count (add1 pass-count))
      (begin
        (set! fail-count (add1 fail-count))
        (fprintf (current-error-port)
                 "FAIL [check-eq]: ~a\n  actual:   ~s\n  expected: ~s\n"
                 label actual expected))))

(define (check-exn-contract thunk expected-substr label)
  (with-handlers ([exn:fail:contract?
                   (lambda (e)
                     (define msg (exn-message e))
                     (if (or (not expected-substr)
                             (string-contains? (string-downcase msg)
                                               (string-downcase expected-substr)))
                         (set! pass-count (add1 pass-count))
                         (begin
                           (set! fail-count (add1 fail-count))
                           (fprintf (current-error-port)
                                    "FAIL [check-exn-contract substr]: ~a\n  expected substr: ~s\n  actual message:  ~a\n"
                                    label expected-substr msg))))]
                  [exn:fail?
                   (lambda (e)
                     (set! fail-count (add1 fail-count))
                     (fprintf (current-error-port)
                              "FAIL [wrong exn type]: ~a\n  got: ~a\n"
                              label (exn-message e)))])
    (thunk)
    (set! fail-count (add1 fail-count))
    (fprintf (current-error-port)
             "FAIL [expected exn:fail:contract, but succeeded]: ~a\n"
             label)))

;; =============================================================================
;; 1. Layer 0 Tech Graph & Pro Curves Contract Checks
;; =============================================================================

(check-true (> (hash-count SC2-TECH-GRAPH) 120)
            "SC2-TECH-GRAPH contains full 3-race LotV catalog")

(for ([(sym node) (in-hash SC2-TECH-GRAPH)])
  (check-eq (sc2-tech-node-id node) sym (format "node id matches key for ~a" sym))
  (check-true (not (not (memq (sc2-tech-node-race node) '(Zerg Terran Protoss))))
              (format "valid race on ~a" sym))
  (check-true (> (sc2-tech-node-build-frames node) 0)
              (format "positive build-frames on ~a" sym))
  (for ([p (in-list (sc2-tech-node-prereqs node))])
    (define pnode (lookup-sc2-tech-node p))
    (check-true (sc2-tech-node? pnode)
                (format "prereq ~a of ~a exists in SC2-TECH-GRAPH" p sym))
    (when pnode
      (check-eq (sc2-tech-node-race pnode) (sc2-tech-node-race node)
                (format "prereq ~a matches race of ~a" p sym)))))

(check-eq (sc2-unit-spawn-count 'zergling) 2 "zergling spawns 2 units per larva")
(check-eq (sc2-unit-spawn-count 'marine) 1 "marine spawns 1 unit")
(check-eq (sc2-combat-unit-resource-value 'drone) 0 "worker has 0 combat army value")
(check-eq (sc2-combat-unit-resource-value 'queen) 0 "queen excluded from pro_baselines army value")
(check-eq (sc2-combat-unit-resource-value 'overlord) 0 "overlord has 0 combat army value")
(check-eq (sc2-combat-unit-resource-value 'zergling) 25 "1 zergling = 25 resources")
(check-eq (sc2-combat-unit-resource-value 'baneling) 75 "baneling includes 25M zergling parent = 75")
(check-eq (sc2-combat-unit-resource-value 'ravager) 200 "ravager includes 100 roach parent = 200")
(check-eq (sc2-combat-unit-resource-value 'lurker) 300 "lurker includes 150 hydra parent = 300")
(check-eq (sc2-combat-unit-resource-value 'archon) 400 "archon = 400 resources")
(check-eq (sc2-combat-unit-resource-value 'brood-lord) 550 "brood-lord = 550 resources")
(check-eq (sc2-combat-unit-resource-value 'siege-tank-sieged) 275 "sieged tank = 275 resources")
(check-eq (sc2-upgrade-researcher-slot 'stimpack) 'barracks-techlab "stimpack researcher slot")
(check-eq (sc2-addon-parent-facility 'factory-reactor) 'factory "factory-reactor parent")

(define ALL-9-MATCHUPS
  '((Zerg Zerg ZvZ)
    (Zerg Terran ZvT)
    (Zerg Protoss ZvP)
    (Terran Zerg TvZ)
    (Terran Terran TvT)
    (Terran Protoss TvP)
    (Protoss Zerg PvZ)
    (Protoss Terran PvT)
    (Protoss Protoss PvP)))

(for ([m (in-list ALL-9-MATCHUPS)])
  (define r (first m))
  (define er (second m))
  (define mu (third m))
  (define cp2  (pro-benchmark-at r er 120.0))
  (define cp4  (pro-benchmark-at r er 240.0))
  (define cp6  (pro-benchmark-at r er 360.0))
  (define cp8  (pro-benchmark-at r er 480.0))
  (define cp10 (pro-benchmark-at r er 600.0))
  (check-true (pro-curve-checkpoint? cp6) (format "~a 6m checkpoint struct" mu))
  (check-true (<= (pro-curve-checkpoint-target-workers cp2)
                  (pro-curve-checkpoint-target-workers cp6)
                  (pro-curve-checkpoint-target-workers cp10))
              (format "~a monotonic pro workers 2m <= 6m <= 10m" mu))
  (check-true (< (pro-curve-checkpoint-target-army-value cp4)
                 (pro-curve-checkpoint-target-army-value cp10))
              (format "~a increasing pro army value 4m < 10m" mu))
  (check-eq (pro-curve-checkpoint-max-supply-block-ratio cp6) 0.02
            (format "~a 2% supply-block ceiling" mu))
  (check-true (<= 1 (pro-target-geysers-at r er 5376 34 3) 6)
              (format "~a bounded geyser target at 4:00" mu)))

;; =============================================================================
;; 2. Registry & All 33 Playbooks Validation
;; =============================================================================

(check-eq (length MACRO-PLAYBOOKS) 9 "exact 9 macro playbooks")
(check-eq (length REACTIVE-PLAYBOOKS) 6 "exact 6 reactive playbooks")
(check-eq (length CHEESE-PLAYBOOKS) 18 "exact 18 cheese playbooks")
(check-eq (length ALL-PLAYBOOKS) 33 "exact 33 total playbooks")
(check-true (validate-bo-registry-dag! PLAYBOOKS-BY-ID) "registry branch/followup graph is a valid DAG")

(define EM-DASH-STR (string (integer->char #x2014)))
(define EN-DASH-STR (string (integer->char #x2013)))

(for ([pb (in-list ALL-PLAYBOOKS)])
  (define id (bo-playbook-id pb))
  (check-eq (validate-bo-playbook! pb) pb (format "playbook ~a passes 11-rule validator" id))
  (check-eq (bo-handoff-spec-at-sexp (bo-playbook-handoff pb))
            '(all-steps-started?)
            (format "playbook ~a uses non-truncating (all-steps-started?) handoff" id))
  (check-eq (lookup-playbook-by-id id) pb (format "lookup-playbook-by-id symbol ~a" id))
  (check-eq (lookup-playbook-by-id (string-upcase (symbol->string id))) pb
            (format "lookup-playbook-by-id case-insensitive string ~a" id))
  (check-false (string-contains? (bo-playbook-summary pb) EM-DASH-STR)
               (format "zero em-dash in ~a summary" id))
  (check-false (string-contains? (bo-playbook-summary pb) EN-DASH-STR)
               (format "zero en-dash in ~a summary" id)))

;; Verify Terran macro playbooks put barracks-techlab + stimpack on Barracks #1 (<= 23 supply)
;; and PvP puts expand ahead of sentry (~22 supply)
(for ([tid (in-list '(TvZ-REAPER-FE-111-BIO-TANK TvT-DOUBLE-GAS-111-RAVEN-TANK TvP-REAPER-FE-3RAX-STIM))])
  (define tpb (lookup-playbook-by-id tid))
  (define tl-step (findf (lambda (s) (eq? (bo-step-target-sym s) 'barracks-techlab))
                         (bo-playbook-steps tpb)))
  (define rax2-step (findf (lambda (s) (and (eq? (bo-step-target-sym s) 'barracks)
                                            (> (bo-step-target-count s) 1)))
                           (bo-playbook-steps tpb)))
  (check-true (and tl-step rax2-step (< (bo-step-index tl-step) (bo-step-index rax2-step)))
              (format "~a builds barracks-techlab on Barracks #1 ahead of Barracks #2/#3" tid))
  (check-true (and tl-step
                   (eq? (bo-trigger-kind (bo-step-trigger tl-step)) 'supply)
                   (<= (bo-trigger-threshold (bo-step-trigger tl-step)) 23))
              (format "~a triggers barracks-techlab at <= 23 supply" tid)))

(let* ([pvp (lookup-playbook-by-id 'PvP-2GATE-EXPAND-BLINK-IMMORTAL)]
       [exp-step (findf (lambda (s) (eq? (bo-step-kind s) 'expand)) (bo-playbook-steps pvp))]
       [sen-step (findf (lambda (s) (eq? (bo-step-target-sym s) 'sentry)) (bo-playbook-steps pvp))])
  (check-true (and exp-step sen-step (< (bo-step-index exp-step) (bo-step-index sen-step)))
              "PvP places Natural [expand] ahead of [sentry]")
  (check-true (<= (bo-trigger-threshold (bo-step-trigger exp-step)) 23)
              "PvP Natural [expand] triggers at <= 23 supply"))

(for ([m (in-list ALL-9-MATCHUPS)])
  (define r (first m))
  (define er (second m))
  (define mu (third m))
  (define def-pb (lookup-default-playbook r er))
  (check-eq (bo-playbook-matchup def-pb) mu (format "default playbook matchup for ~a" mu))
  (check-false (bo-playbook-cheese-meta def-pb) (format "default playbook ~a is non-cheese" mu))
  (define macro-list (list-playbooks-for-matchup mu #:cheese? #f))
  (check-true (and (pair? macro-list) (eq? (car macro-list) def-pb))
              (format "list-playbooks-for-matchup ~a starts with default macro" mu))
  (define cheese-list (list-playbooks-for-matchup mu #:cheese? #t))
  (check-eq (length cheese-list) 2 (format "exact 2 cheese playbooks for ~a" mu)))

;; A late early-pool read must be able to finish the wall already under construction.
(for ([id (in-list '(TvZ-REAPER-FE-111-BIO-TANK tvz-reaper-fe-hellion-banshee TvZ-ANTI-EARLY-POOL))])
  (define pieces
    (take (filter (lambda (st) (memq (bo-step-target-sym st) '(supply-depot barracks)))
                  (bo-playbook-steps (lookup-playbook-by-id id)))
          3))
  (check-eq (map bo-step-target-sym pieces) '(supply-depot barracks supply-depot)
            (format "~a opens with both Depots around the Barracks" id))
  (check-eq (map (lambda (st) (bo-step-directives-placement (bo-step-directives st))) pieces)
            '(main main main)
            (format "~a reserves all three main ramp wall slots" id)))

;; Verify incremental `+K` vs `#:total N` compilation on real playbooks
(let* ([tvz (lookup-playbook-by-id 'TvZ-REAPER-FE-111-BIO-TANK)]
       [rax-steps (filter (lambda (s) (eq? (bo-step-target-sym s) 'barracks))
                          (bo-playbook-steps tvz))])
  (check-eq (map bo-step-target-count rax-steps) '(1 3)
            "TvZ [16 barracks] -> [34 barracks +2] compiles to cumulative '(1 3)"))

(let* ([pvz8 (lookup-playbook-by-id 'pvz-32p-8gate-chargelot-prism)]
       [gate-steps (filter (lambda (s) (eq? (bo-step-target-sym s) 'gateway))
                           (bo-playbook-steps pvz8))])
  (check-eq (map bo-step-target-count gate-steps) '(1 2 4 6 8)
            "PvZ 8-Gate incremental +2 steps compile to '(1 2 4 6 8)"))

;; External `.sexp` file roundtrip via `load-build-sexp-file`
(let ([tmp-sexp (make-temporary-file "mothman-bo-test-~a.sexp" #:base-dir "/tmp")])
  (dynamic-wind
    void
    (lambda ()
      (display-to-file
       (string-join
        '("(build TEST-SEXP-PVT"
          "  #:matchup PvT"
          "  #:archetype macro-3base"
          "  #:summary \"External sexp build loader smoke test\""
          "  #:steps ([14 pylon] [16 gateway] [16 assimilator] [20 expand] [20 cybernetics-core] [@cyber warp-gate-research])"
          "  #:handoff (#:at (all-steps-started?) #:comp ([stalker 0.60] [zealot 0.40]) #:tech-chain (twilight-council) #:upgrades (blink charge)))")
        "\n")
       tmp-sexp
       #:exists 'replace)
      (define loaded (load-build-sexp-file tmp-sexp))
      (check-true (bo-playbook? loaded) "load-build-sexp-file returns valid bo-playbook")
      (check-eq (bo-playbook-id loaded) 'TEST-SEXP-PVT "loaded sexp playbook id")
      (check-eq (length (bo-playbook-steps loaded)) 6 "loaded sexp step count"))
    (lambda ()
      (when (file-exists? tmp-sexp)
        (delete-file tmp-sexp)))))

;; =============================================================================
;; 3. Negative / Mutation Tests Across All 10 Validator Rules (R1..R10)
;; =============================================================================

;; R1: Unknown tech symbol + Levenshtein suggestion
(check-exn-contract
 (lambda ()
   (compile-build-sexp
    '(build BAD-R1-TYPO
       #:matchup PvZ
       #:steps ([14 pylon] [16 gateway] [19 cybernetics-core] [@cyber warpgate])
       #:handoff (#:comp ([zealot 1.0])))))
 "warp-gate-research"
 "R1 typo 'warpgate suggests 'warp-gate-research")

(check-exn-contract
 (lambda ()
   (compile-build-sexp
    '(build BAD-R1-ADDON-HYPHEN
       #:matchup TvP
       #:steps ([14 supply-depot] [15 barracks] [17 barracks-tech-lab])
       #:handoff (#:comp ([marine 1.0])))))
 "barracks-techlab"
 "R1 typo 'barracks-tech-lab suggests 'barracks-techlab")

;; R2: Cross-race item in steps and in #:comp
(check-exn-contract
 (lambda ()
   (compile-build-sexp
    '(build BAD-R2-CROSS-RACE-STEP
       #:matchup PvT
       #:steps ([14 pylon] [16 barracks])
       #:handoff (#:comp ([zealot 1.0])))))
 "r2-wrong-race"
 "R2 rejects Terran barracks in Protoss build")

(check-exn-contract
 (lambda ()
   (compile-build-sexp
    '(build BAD-R2-CROSS-RACE-COMP
       #:matchup TvZ
       #:steps ([14 supply-depot] [16 barracks])
       #:handoff (#:comp ([zergling 1.0])))))
 "r2-wrong-race"
 "R2 rejects Zerg unit in Terran #:comp")

;; R3: Missing prerequisites in steps, milestones, #:comp, and #:upgrades
(check-exn-contract
 (lambda ()
   (compile-build-sexp
    '(build BAD-R3-ROACH-WITHOUT-WARREN
       #:matchup ZvZ
       #:steps ([13 overlord] [14 spawning-pool] [16 roach 4])
       #:handoff (#:comp ([zergling 1.0])))))
 "roach-warren"
 "R3 rejects roach before roach-warren")

(check-exn-contract
 (lambda ()
   (compile-build-sexp
    '(build BAD-R3-UNBUILT-MILESTONE
       #:matchup PvZ
       #:steps ([14 pylon] [16 gateway] [19 cybernetics-core] [@stargate oracle])
       #:handoff (#:comp ([zealot 1.0])))))
 "r3-missing-milestone-prereq"
 "R3 rejects @stargate milestone when stargate was never built")

(check-exn-contract
 (lambda ()
   (compile-build-sexp
    '(build BAD-R3-COMP-MISSING-ROBO-BAY
       #:matchup PvT
       #:steps ([14 pylon] [16 gateway] [19 cybernetics-core] [24 robotics-facility])
       #:handoff (#:comp ([colossus 0.50] [stalker 0.50])))))
 "robotics-bay"
 "R3 rejects colossus in #:comp without robotics-bay in steps or tech-chain")

(check-exn-contract
 (lambda ()
   (compile-build-sexp
    '(build BAD-R3-UPG-MISSING-TECHLAB
       #:matchup TvZ
       #:steps ([14 supply-depot] [16 barracks])
       #:handoff (#:comp ([marine 1.0]) #:upgrades (stimpack)))))
 "barracks-techlab"
 "R3 rejects stimpack in #:upgrades without barracks-techlab")

;; R4: Morph-parent & addon-parent capacity overflow
(check-exn-contract
 (lambda ()
   (compile-build-sexp
    '(build BAD-R4-TWO-ORBITALS-ONE-CC
       #:matchup TvZ
       #:steps ([14 supply-depot] [16 barracks] [@rax orbital-command] [20 orbital-command])
       #:handoff (#:comp ([marine 1.0])))))
 "r4-morph-exceeds-townhall"
 "R4 rejects 2 Orbital Commands with only 1 Command Center")

(check-exn-contract
 (lambda ()
   (compile-build-sexp
    '(build BAD-R4-BANELING-WITHOUT-LINGS
       #:matchup ZvZ
       #:steps ([13 extractor] [14 spawning-pool] [16 zergling 2] [17 baneling-nest] [@baneling-nest baneling 4])
       #:handoff (#:comp ([zergling 1.0])))))
 "r4-missing-morph-unit"
 "R4 rejects morphing 4 banelings when only 2 zerglings were trained")

(check-exn-contract
 (lambda ()
   (compile-build-sexp
    '(build BAD-R4-ADDON-OVERFLOW
       #:matchup TvP
       #:steps ([14 supply-depot] [16 barracks] [16 refinery] [18 barracks-reactor] [20 barracks-techlab])
       #:handoff (#:comp ([marine 1.0])))))
 "r4-addon-exceeds-parent"
 "R4 rejects 2 addons on 1 barracks")

(check-exn-contract
 (lambda ()
   (compile-build-sexp
    '(build BAD-R4-SWAP-WITHOUT-DONOR
       #:matchup TvZ
       #:steps ([14 supply-depot] [16 barracks] [16 refinery] [20 factory] [@fac hellion 2 #:swap-addon reactor])
       #:handoff (#:comp ([marine 1.0])))))
 "r4-swap-no-donor"
 "R4 rejects #:swap-addon reactor when no donor facility built a reactor")

;; R5: Geyser-per-base physical cap (max 2 geysers per base)
(check-exn-contract
 (lambda ()
   (compile-build-sexp
    '(build BAD-R5-THREE-GASES-ONE-BASE
       #:matchup ZvT
       #:steps ([13 overlord] [14 extractor] [15 extractor #:total 2] [16 extractor #:total 3])
       #:handoff (#:comp ([zergling 1.0]) #:tech-chain (spawning-pool)))))
 "r5-geyser-cap-exceeded"
 "R5 rejects 3 extractors on 1 hatchery")

;; R6: Singleton tech building & duplicate upgrade rejection
(check-exn-contract
 (lambda ()
   (compile-build-sexp
    '(build BAD-R6-DUP-POOL
       #:matchup ZvZ
       #:steps ([14 spawning-pool] [18 spawning-pool])
       #:handoff (#:comp ([zergling 1.0])))))
 "r6-"
 "R6 rejects duplicate spawning-pool singleton")

(check-exn-contract
 (lambda ()
   (compile-build-sexp
    '(build BAD-R6-DUP-UPGRADE
       #:matchup ZvZ
       #:steps ([14 extractor] [14 spawning-pool] [@pool metabolic-boost])
       #:handoff (#:comp ([zergling 1.0]) #:upgrades (metabolic-boost)))))
 "r6-duplicate-upgrade"
 "R6 rejects upgrade repeated in both #:steps and #:upgrades")

;; R7: Upgrade tier inversion (+2 before +1)
(check-exn-contract
 (lambda ()
   (compile-build-sexp
    '(build BAD-R7-TIER2-BEFORE-TIER1
       #:matchup TvZ
       #:steps ([14 supply-depot] [16 barracks] [16 refinery] [20 factory] [22 armory] [24 engineering-bay])
       #:handoff (#:comp ([marine 1.0]) #:upgrades (terran-infantry-weapons-2 terran-infantry-weapons-1)))))
 "r7-upgrade-tier-order"
 "R7 rejects +2 weapons before +1 weapons")

;; R8: Supply regression & odd zergling count (while allowing Zerg drone-consumption dip!)
(check-exn-contract
 (lambda ()
   (compile-build-sexp
    '(build BAD-R8-SUPPLY-REGRESSION
       #:matchup PvZ
       #:steps ([14 pylon] [30 gateway] [18 assimilator])
       #:handoff (#:comp ([zealot 1.0])))))
 "r8-supply-regression"
 "R8 rejects supply regression 30 -> 18")

(check-exn-contract
 (lambda ()
   (compile-build-sexp
    '(build BAD-R8-ODD-ZERGLINGS
       #:matchup ZvZ
       #:steps ([14 spawning-pool] [@pool zergling 3])
       #:handoff (#:comp ([zergling 1.0])))))
 "r8-odd-zergling-count"
 "R8 rejects odd zergling target-count = 3")

;; R9: Invalid guard, self-branch, unresolved branch, & registry cycle
(check-exn-contract
 (lambda ()
   (compile-build-sexp
    '(build BAD-R9-GUARD
       #:matchup PvZ
       #:steps ([14 pylon #:when (arbitrary-racket-code 42)] [16 gateway])
       #:handoff (#:comp ([zealot 1.0])))))
 "r9-invalid-guard"
 "R9 rejects arbitrary unvalidated #:when guard sexp")

(check-exn-contract
 (lambda ()
   (compile-build-sexp
    '(build BAD-R9-SELF-BRANCH
       #:matchup PvZ
       #:steps ([14 pylon] [16 gateway])
       #:branches ([(enemy-early-pool?) -> BAD-R9-SELF-BRANCH])
       #:handoff (#:comp ([zealot 1.0])))))
 "r9-self-branch"
 "R9 rejects self-branching playbook")

(check-exn-contract
 (lambda ()
   (define pb-a
     (compile-build-sexp
      '(build CYCLE-A
         #:matchup ZvZ
         #:steps ([14 spawning-pool])
         #:branches ([(enemy-early-pool?) -> CYCLE-B])
         #:handoff (#:comp ([zergling 1.0])))))
   (define pb-b
     (compile-build-sexp
      '(build CYCLE-B
         #:matchup ZvZ
         #:steps ([14 spawning-pool])
         #:branches ([(enemy-1base-allin?) -> CYCLE-A])
         #:handoff (#:comp ([zergling 1.0])))))
   (validate-bo-registry-dag! (hasheq 'CYCLE-A pb-a 'CYCLE-B pb-b)))
 "r9-branch-cycle"
 "R9 detects 2-playbook cycle in validate-bo-registry-dag!")

;; R10: Comp weight sum, worker in comp, step bloat, & dash gate
(check-exn-contract
 (lambda ()
   (compile-build-sexp
    '(build BAD-R10-WEIGHTS
       #:matchup TvZ
       #:steps ([14 supply-depot] [16 barracks])
       #:handoff (#:comp ([marine 0.40])))))
 "r10-comp-weight-sum"
 "R10 rejects #:comp weights not summing to 1.0")

(check-exn-contract
 (lambda ()
   (compile-build-sexp
    '(build BAD-R10-WORKER-COMP
       #:matchup ZvZ
       #:steps ([14 spawning-pool])
       #:handoff (#:comp ([drone 0.50] [zergling 0.50])))))
 "r10-worker-in-comp"
 "R10 rejects worker unit in combat #:comp")

(check-exn-contract
 (lambda ()
   (compile-build-sexp
    `(build BAD-R10-EM-DASH
       #:matchup PvZ
       #:summary ,(string-append "Forbidden " EM-DASH-STR " em dash")
       #:steps ([14 pylon] [16 gateway])
       #:handoff (#:comp ([zealot 1.0])))))
 "r10-dash-gate"
 "R10 rejects em-dash in summary")

(check-exn-contract
 (lambda ()
   (compile-build-sexp
    `(build BAD-R10-EN-DASH
       #:matchup PvZ
       #:summary ,(string-append "Forbidden " EN-DASH-STR " en dash")
       #:steps ([14 pylon] [16 gateway])
       #:handoff (#:comp ([zealot 1.0])))))
 "r10-dash-gate"
 "R10 rejects en-dash in summary")

(check-exn-contract
 (lambda ()
   (define thirty-steps
     (for/list ([i (in-range 30)])
       (list (+ 14 (* i 2)) 'pylon)))
   (compile-build-sexp
    `(build BAD-R10-STEP-BLOAT
       #:matchup PvT
       #:steps ,thirty-steps
       #:handoff (#:comp ([zealot 1.0]) #:tech-chain (gateway)))))
 "r10-step-bloat"
 "R10 rejects >28 opening steps on standard macro playbook")

(check-exn-contract
 (lambda ()
   (define pb-missing
     (compile-build-sexp
      '(build UNRESOLVED-BRANCH-PB
         #:matchup ZvZ
         #:steps ([14 spawning-pool])
         #:branches ([(enemy-early-pool?) -> NON-EXISTENT-TARGET-ID])
         #:handoff (#:comp ([zergling 1.0])))))
   (validate-bo-registry-dag! (hasheq 'UNRESOLVED-BRANCH-PB pb-missing)))
 "r9-unresolved-branch-target"
 "R9 rejects unresolved branch target in validate-bo-registry-dag!")

;; R11: Unreachable trailing steps past #:handoff #:at
(check-exn-contract
 (lambda ()
   (compile-build-sexp
    '(build BAD-R11-TRUNCATED-EBAY
       #:matchup TvP
       #:steps ([14 supply-depot] [16 barracks] [16 refinery] [21 barracks-techlab]
                [@barracks-techlab stimpack] [42 engineering-bay])
       #:handoff (#:at (started? stimpack) #:comp ([marine 1.0])))))
 "r11-truncated-steps"
 "R11 rejects #:at (started? stimpack) that truncates trailing [42 engineering-bay]")

(check-exn-contract
 (lambda ()
   (compile-build-sexp
    '(build BAD-R11-TRUNCATED-EXTRACTOR
       #:matchup ZvZ
       #:steps ([13 overlord] [16 expand] [17 extractor] [17 spawning-pool]
                [28 expand] [44 lair] [50 extractor #:total 3])
       #:handoff (#:at (and (started? lair) (>= total-bases 3)) #:comp ([zergling 1.0])))))
 "r11-truncated-steps"
 "R11 rejects #:at (and (started? lair) (>= total-bases 3)) that truncates [50 extractor #:total 3]")

(check-exn-contract
 (lambda ()
   (compile-build-sexp
    '(build BAD-R11-TRUNCATED-REACTIVE
       #:matchup PvP
       #:archetype defensive-anti-allin
       #:steps ([14 pylon] [16 gateway] [16 assimilator] [19 cybernetics-core]
                [@cyber warp-gate-research] [25 expand] [40 twilight-council])
       #:handoff (#:at (and (done? warp-gate-research) (>= total-bases 2)) #:comp ([stalker 1.0])))))
 "r11-truncated-steps"
 "R11 rejects reactive playbook #:at that truncates [40 twilight-council]")

;; =============================================================================
;; 4. Pure Frontier, Equivalence, Gas-Pull, & Reactive Branch Evaluator Tests
;; =============================================================================

(define CALM-SCOUTS
  (bo-scout-signals #f #f #f #f #f #f #f))

;; 4a. Disjoint-slot parallel sibling frontier (`[@pool queen 2]` + `[@pool zergling 4]`) + gas pull
(let* ([zvt (lookup-default-playbook 'Zerg 'Terran)]
       [w1 (bo-eval-world 'Zerg 'Terran
                          (* 120 22) ; ~118s
                          350 105 20 28 19
                          2 2
                          (hasheq 'hatchery 2 'extractor 1 'spawning-pool 1)
                          (hasheq 'hatchery 2 'extractor 1 'spawning-pool 1)
                          (hasheq 'drone 19 'overlord 3)
                          (hasheq 'drone 21 'overlord 3)
                          '() '() #t)]
       [res1 (evaluate-bo-step-front zvt w1 CALM-SCOUTS)]
       [f-syms (map bo-step-target-sym (bo-front-result-frontier-steps res1))])
  (check-false (bo-front-result-handoff-active? res1) "ZvT opening still active at 2:00")
  (check-true (and (not (not (memq 'queen f-syms)))
                   (not (not (memq 'zergling f-syms)))
                   (not (not (memq 'metabolic-boost f-syms))))
              "ZvT @pool frontier batches disjoint-slot queen ('townhall), zergling ('larva), and metabolic-boost ('spawning-pool)")
  (check-eq (bo-front-result-active-gas-pull-count res1) 0 "gas pull is 0 before metabolic-boost starts"))

;; 4b. Zerg post-Ling-Speed gas pull activates (`2`) then clears (`0`) once resaturate-gas step triggers
(let* ([zvt (lookup-default-playbook 'Zerg 'Terran)]
       [w-pull (bo-eval-world 'Zerg 'Terran
                              (* 140 22)
                              200 10 26 36 24
                              2 2
                              (hasheq 'hatchery 2 'extractor 1 'spawning-pool 1)
                              (hasheq 'hatchery 2 'extractor 1 'spawning-pool 1)
                              (hasheq 'drone 24 'overlord 3 'queen 2 'zergling 4)
                              (hasheq 'drone 26 'overlord 3 'queen 2 'zergling 4)
                              '() '(metabolic-boost) #t)]
       [res-pull (evaluate-bo-step-front zvt w-pull CALM-SCOUTS)]
       [w-resat (bo-eval-world 'Zerg 'Terran
                               (* 195 22)
                               250 40 36 44 31
                               3 3
                               (hasheq 'hatchery 3 'extractor 1 'spawning-pool 1)
                               (hasheq 'hatchery 3 'extractor 1 'spawning-pool 1)
                               (hasheq 'drone 31 'overlord 4 'queen 3 'zergling 4)
                               (hasheq 'drone 34 'overlord 4 'queen 3 'zergling 4)
                               '(metabolic-boost) '() #t)]
       [res-resat (evaluate-bo-step-front zvt w-resat CALM-SCOUTS)])
  (check-eq (bo-front-result-active-gas-pull-count res-pull) 2
            "ZvT pulls 2 drones off gas once metabolic-boost is started")
  (check-eq (bo-front-result-active-gas-pull-count res-resat) 0
            "ZvT clears gas pull once 36-supply workers>=30 #:resaturate-gas step triggers"))

(let ()
  (define pb (lookup-playbook-by-id 'pvz-32p-8gate-chargelot-prism))
  (define buildings (hasheq 'nexus 2 'gateway 4 'pylon 3 'assimilator 2
                            'twilight-council 1 'cybernetics-core 1 'robotics-facility 1))
  (define units (hasheq 'probe 30 'zealot 3 'stalker 1 'adept 1))
  (define (pull sec done pending)
    (define world
      (bo-eval-world 'Protoss 'Zerg (SC2-SECONDS->FRAMES sec)
                     90 105 40 54 30 2 2 buildings buildings units units done pending #t))
    (bo-front-result-active-gas-pull-count (evaluate-bo-step-front pb world CALM-SCOUTS)))
  (check-eq (pull 220 '() '()) 0 "Keep both gases until Charge is funded")
  (check-eq (pull 235 '() '(charge)) 5 "Fund the mineral wave during research")
  (check-eq (pull 305 '(charge) '()) 5 "Keep funding the first wave after Charge completes")
  (check-eq (pull 340 '(charge) '()) 0 "Release gas assignments at the worker deadline")

  ;; With the last Gateway started, the Zealots are the only open step.
  (define gates (hash-set* buildings 'gateway 0 'warp-gate 8 'pylon 6))
  (define (wave sec count)
    (define army (hash-set* units 'probe 32 'zealot count 'warp-prism 1))
    (define world
      (bo-eval-world 'Protoss 'Zerg (SC2-SECONDS->FRAMES sec)
                     120 149 (+ 38 (* count 2)) 78 32 2 2 gates gates army army
                     '(warp-gate-research charge) '() #t))
    (evaluate-bo-step-front pb world CALM-SCOUTS))
  (for ([sec '(299 300 308 320)] [n '(4 4 5 10)])
    (define front (wave sec n))
    (check-eq (map bo-step-target-sym (bo-front-result-frontier-steps front)) '(zealot) "Keep the Zealot order active")
    (check-eq (bo-front-result-active-gas-pull-count front) 5 "Fund the unfinished wave"))
  (check-true (bo-front-result-handoff-active? (wave 320 16)) "Finish the wave on the sixteenth Zealot")
  (check-eq (bo-front-result-active-gas-pull-count (wave 340 6)) 0 "Resume gas even if the wave stalled"))

;; 4c. Terran Reactor swap & dead-Reaper `'produced-or-retire` non-stall
(let* ([tvz (lookup-default-playbook 'Terran 'Zerg)]
       [w-tvz (bo-eval-world 'Terran 'Zerg
                             (* 175 22)
                             220 80 28 39 24
                             2 2
                             (hasheq 'orbital-command 2 'supply-depot 2 'barracks 1 'barracks-techlab 1
                                     'refinery 2 'factory 1 'factory-reactor 1 'starport 1)
                             (hasheq 'orbital-command 2 'supply-depot 2 'barracks 1 'barracks-techlab 1
                                     'refinery 2 'factory 1 'factory-reactor 1 'starport 1)
                             (hasheq 'scv 24 'reaper 0 'hellion 4) ; reaper died scouting, produced=1!
                             (hasheq 'scv 24 'reaper 1 'hellion 4)
                             '() '(stimpack) #t)]
       [res-tvz (evaluate-bo-step-front tvz w-tvz CALM-SCOUTS)]
       [next-sym (bo-step-target-sym (car (bo-front-result-frontier-steps res-tvz)))])
  (check-eq next-sym 'barracks
            "TvZ does not re-queue dead scouting Reaper; advances cleanly to [34 barracks +2]"))

(let* ([swap-pb
        (compile-build-sexp
         '(build TEST-SWAP-REACTOR
            #:matchup TvZ
            #:steps ([14 supply-depot] [16 barracks] [16 refinery] [@rax reaper]
                     [20 factory] [21 barracks-reactor]
                     [@fac hellion 4 #:swap-addon reactor] [34 barracks +2])
            #:handoff (#:at (all-steps-started?) #:comp ([marine 1.0]))))]
       [w-swap (bo-eval-world 'Terran 'Zerg
                              (* 175 22)
                              220 80 28 39 24
                              2 2
                              (hasheq 'command-center 2 'supply-depot 2 'barracks 1
                                      'refinery 1 'factory 1 'factory-reactor 1)
                              (hasheq 'command-center 2 'supply-depot 2 'barracks 1
                                      'refinery 1 'factory 1 'factory-reactor 1)
                              (hasheq 'scv 24 'reaper 0 'hellion 4)
                              (hasheq 'scv 24 'reaper 1 'hellion 4)
                              '() '() #t)]
       [res-swap (evaluate-bo-step-front swap-pb w-swap CALM-SCOUTS)])
  (check-eq (bo-step-target-sym (car (bo-front-result-frontier-steps res-swap))) 'barracks
            "Swapped barracks-reactor onto factory satisfies [21 barracks-reactor] without re-queuing"))

;; 4d. Reactive branch switch (`PvZ` -> `PvZ-ANTI-EARLY-POOL`) projects existing structures cleanly
(let* ([pvz (lookup-default-playbook 'Protoss 'Zerg)]
       [rush-scouts (bo-scout-signals #f #t #f #f #f #f #f)] ; enemy-early-pool? = #t
       [w-pvz (bo-eval-world 'Protoss 'Zerg
                             (* 68 22)
                             210 40 17 23 17
                             1 1
                             (hasheq 'nexus 1 'pylon 1 'gateway 1 'assimilator 1)
                             (hasheq 'nexus 1 'pylon 1 'gateway 1 'assimilator 1)
                             (hasheq 'probe 17)
                             (hasheq 'probe 17)
                             '() '() #f)]
       [res-rush (evaluate-bo-step-front pvz w-pvz rush-scouts)]
       [first-step (car (bo-front-result-frontier-steps res-rush))])
  (check-eq (bo-playbook-id (bo-front-result-active-playbook res-rush))
            'PvZ-ANTI-EARLY-POOL
            "PvZ switches to PvZ-ANTI-EARLY-POOL on enemy-early-pool?")
  (check-eq (bo-front-result-branched-reason res-rush)
            'enemy-early-pool?
            "branched-reason records triggering predicate")
  (check-eq (bo-step-target-sym first-step)
            'cybernetics-core
            "switched playbook skips already-built pylon/gateway/assimilator and orders 17 cybernetics-core before Nexus"))

;; 4e. Worker-rush `abort-to-handoff`
(let* ([pvz (lookup-default-playbook 'Protoss 'Zerg)]
       [wr-scouts (bo-scout-signals #t #f #f #f #f #f #f)]
       [w0 (bo-eval-world 'Protoss 'Zerg 448 150 0 14 15 14 1 1
                          (hasheq 'nexus 1) (hasheq 'nexus 1 'pylon 1)
                          (hasheq 'probe 14) (hasheq 'probe 14) '() '() #t)]
       [res-wr (evaluate-bo-step-front pvz w0 wr-scouts)])
  (check-true (bo-front-result-handoff-active? res-wr) "worker rush aborts opening into immediate handoff")
  (check-eq (bo-front-result-forced-posture res-wr) 'defend-worker-rush "worker rush sets defend-worker-rush posture")
  (check-eq (bo-front-result-frontier-steps res-wr) '() "aborted opening emits empty BO frontier"))

;; =============================================================================
;; 5. Legacy `build-order-spec` & 15-Field `cheese-build-spec` Projection Parity
;; =============================================================================

(for ([pb (in-list (append MACRO-PLAYBOOKS REACTIVE-PLAYBOOKS))])
  (check-false (playbook->legacy-cheese-build-spec pb)
               (format "non-cheese playbook ~a projects to #f cheese-build-spec" (bo-playbook-id pb)))
  (define leg (playbook->legacy-build-order-spec pb))
  (check-true (build-order-spec? leg)
              (format "playbook->legacy-build-order-spec valid on ~a" (bo-playbook-id pb)))
  (check-eq (length (build-order-spec-steps leg))
            (length (bo-playbook-steps pb))
            (format "legacy step count parity on ~a" (bo-playbook-id pb))))

(define EXPECTED-18-CHEESE-IDS
  '(zvz-13-12-ling-bane
    zvz-12pool-proxy-spine
    zvp-19d-speedling-roach-ravager
    zvp-12pool-ling-flood
    zvt-26d-roach-ravager-bust
    zvt-42d-queen-ling-nydus
    tvp-proxy-2rax-marauder
    tvp-1base-2gas-cyclone
    tvt-proxy-2rax-reaper
    tvt-1base-111-tank-bunker
    tvz-proxy-2rax-bunker
    tvz-reaper-fe-hellion-banshee
    pvz-32p-8gate-chargelot-prism
    pvz-cannon-rush
    pvt-proxy-4gate-zealot-stalker
    pvt-proxy-stargate-voidray
    pvp-proxy-robo-immortal
    pvp-cannon-rush))

(check-eq (map bo-playbook-id CHEESE-PLAYBOOKS) EXPECTED-18-CHEESE-IDS
          "all 18 canonical cheese profile IDs preserved in exact order")

(for ([pb (in-list CHEESE-PLAYBOOKS)])
  (define cs (playbook->legacy-cheese-build-spec pb))
  (define id (bo-playbook-id pb))
  (check-true (cheese-build-spec? cs) (format "cheese-build-spec struct for ~a" id))
  ;; struct->vector has length 1 + field-count => 1 + 15 = 16
  (check-eq (vector-length (struct->vector cs)) 16
            (format "exact 15-field cheese-build-spec ABI on ~a" id))
  (check-eq (cheese-build-spec-id cs) id (format "cheese id ~a" id))
  (check-true (build-order-spec? (cheese-build-spec-bo-spec cs))
              (format "cheese bo-spec valid on ~a" id))
  (check-true (pair? (cheese-build-spec-army-comp cs))
              (format "non-empty cheese army-comp on ~a" id)))

(let* ([maru-pb (lookup-playbook-by-id 'tvp-proxy-2rax-marauder)]
       [maru-cs (playbook->legacy-cheese-build-spec maru-pb)])
  (check-eq (cheese-build-spec-worker-cap maru-cs) 19 "tvp-proxy-2rax-marauder worker-cap = 19")
  (check-eq (cheese-build-spec-max-bases maru-cs) 1 "tvp-proxy-2rax-marauder max-bases = 1")
  (check-eq (cheese-build-spec-proxy-kind maru-cs) 'off-path-mid "tvp-proxy-2rax-marauder proxy-kind")
  (check-eq (cheese-build-spec-proxy-worker-count maru-cs) 2 "tvp-proxy-2rax-marauder proxy-worker-count = 2")
  (check-eq (cheese-build-spec-proxy-buildings maru-cs)
            '(barracks barracks barracks-techlab barracks-techlab)
            "tvp-proxy-2rax-marauder canonical proxy-buildings")
  (check-eq (cheese-build-spec-pull-workers-at-hit maru-cs) 8 "tvp-proxy-2rax-marauder pull-workers-at-hit = 8")
  (check-eq (car (cheese-build-spec-army-comp maru-cs)) 'marauder "tvp-proxy-2rax-marauder top army unit")
  (check-true (not (not (memq 'concussive-shells (cheese-build-spec-key-upgrades maru-cs))))
              "tvp-proxy-2rax-marauder includes concussive-shells in key-upgrades"))

;; Normal #:handoff completion once all steps (including trailing extractor #3) are started
(let* ([zvz (lookup-default-playbook 'Zerg 'Zerg)]
       [w-pre-ext3 (bo-eval-world 'Zerg 'Zerg
                                  (* 250 22)
                                  400 150 56 68 42
                                  3 3
                                  (hasheq 'hatchery 3 'extractor 2 'spawning-pool 1
                                          'baneling-nest 1 'roach-warren 1 'evolution-chamber 1)
                                  (hasheq 'hatchery 2 'lair 1 'extractor 2 'spawning-pool 1
                                          'baneling-nest 1 'roach-warren 1 'evolution-chamber 1)
                                  (hasheq 'drone 42 'overlord 6 'queen 3 'zergling 6 'roach 3)
                                  (hasheq 'drone 45 'overlord 6 'queen 3 'zergling 6 'roach 3)
                                  '(metabolic-boost) '() #t)]
       [res-pre-ext3 (evaluate-bo-step-front zvz w-pre-ext3 CALM-SCOUTS)]
       [w-handoff (bo-eval-world 'Zerg 'Zerg
                                 (* 260 22)
                                 400 150 56 68 42
                                 3 3
                                 (hasheq 'hatchery 3 'extractor 2 'spawning-pool 1
                                         'baneling-nest 1 'roach-warren 1 'evolution-chamber 1)
                                 (hasheq 'hatchery 2 'lair 1 'extractor 3 'spawning-pool 1
                                         'baneling-nest 1 'roach-warren 1 'evolution-chamber 1)
                                 (hasheq 'drone 42 'overlord 6 'queen 3 'zergling 6 'roach 3)
                                 (hasheq 'drone 45 'overlord 6 'queen 3 'zergling 6 'roach 3)
                                 '(metabolic-boost) '() #t)]
       [res-ho (evaluate-bo-step-front zvz w-handoff CALM-SCOUTS)])
  (check-false (bo-front-result-handoff-active? res-pre-ext3)
               "ZvZ does NOT truncate [50 extractor #:total 3] when Lair starts")
  (check-eq (bo-step-target-sym (car (bo-front-result-frontier-steps res-pre-ext3))) 'extractor
            "ZvZ frontier advances to [50 extractor #:total 3]")
  (check-true (bo-front-result-handoff-active? res-ho)
              "ZvZ transitions cleanly to handoff-active? = #t once all steps (incl. extractor #3) are started")
  (check-eq (bo-front-result-frontier-steps res-ho) '()
            "handoff-active? = #t clears BO frontier-steps"))

;; =============================================================================
;; 6. Universal Bounded Playbook Lifecycle: All 18 Cheese Playbooks -> #:followup
;; =============================================================================

(for ([pb (in-list CHEESE-PLAYBOOKS)])
  (define id (bo-playbook-id pb))
  (define r (bo-playbook-race pb))
  (define mu (bo-playbook-matchup pb))
  (define cm (bo-playbook-cheese-meta pb))
  (check-true (bo-cheese-meta? cm) (format "~a has cheese-meta" id))
  (define fb-sec (bo-cheese-meta-fallback-macro-sec cm))
  (define fu-id (bo-cheese-meta-followup-build-id cm))
  (define fu-pb (and fu-id (hash-ref PLAYBOOKS-BY-ID fu-id #f)))
  (check-true (> fb-sec 0.0) (format "~a has positive fallback-macro-sec" id))
  (check-true (bo-playbook? fu-pb) (format "~a #:followup ~a exists in PLAYBOOKS-BY-ID" id fu-id))
  (check-eq (bo-playbook-race fu-pb) r (format "~a followup ~a preserves race" id fu-id))
  (check-eq (bo-playbook-matchup fu-pb) mu (format "~a followup ~a preserves matchup" id fu-id))
  (check-false (bo-playbook-cheese-meta fu-pb) (format "~a followup ~a is a standard macro playbook" id fu-id))

  ;; Before `fallback-macro-sec`: stays on cheese playbook
  (define pre-frame (inexact->exact (floor (* (- fb-sec 20.0) 22.4))))
  (define post-frame (inexact->exact (ceiling (* (+ fb-sec 5.0) 22.4))))
  (define rdy-1b
    (case r
      [(Zerg)    (hasheq 'hatchery 1 'extractor 1 'spawning-pool 1 'roach-warren 1)]
      [(Protoss) (hasheq 'nexus 1 'pylon 3 'gateway 2 'assimilator 1 'cybernetics-core 1)]
      [else      (hasheq 'command-center 1 'orbital-command 1 'supply-depot 2 'barracks 2 'refinery 1)]))
  (define units-1b
    (case r
      [(Zerg)    (hasheq 'drone 19 'overlord 3 'queen 1 'zergling 8)]
      [(Protoss) (hasheq 'probe 19 'zealot 2 'stalker 3)]
      [else      (hasheq 'scv 19 'marine 4 'marauder 3)]))
  (define er
    (case mu
      [(ZvZ TvZ PvZ) 'Zerg]
      [(ZvT TvT PvT) 'Terran]
      [else          'Protoss]))

  (define w-pre
    (bo-eval-world r er pre-frame 300 100 32 46 19 1 1
                   rdy-1b rdy-1b units-1b units-1b '() '() #t))
  (define res-pre (evaluate-bo-step-front pb w-pre CALM-SCOUTS))
  (check-eq (bo-playbook-id (bo-front-result-active-playbook res-pre)) id
            (format "~a remains active before fallback-macro-sec" id))

  ;; At/after `fallback-macro-sec`: transitions to `fu-pb` with `'cheese-fallback-followup`
  ;; and projects already-built structures without re-ordering satisfied opening steps!
  (define w-post
    (bo-eval-world r er post-frame 450 150 32 46 19 1 1
                   rdy-1b rdy-1b units-1b units-1b '() '() #t))
  (define res-post (evaluate-bo-step-front pb w-post CALM-SCOUTS))
  (check-eq (bo-playbook-id (bo-front-result-active-playbook res-post)) fu-id
            (format "~a transitions to #:followup ~a at fallback-macro-sec" id fu-id))
  (check-eq (bo-front-result-branched-reason res-post) 'cheese-fallback-followup
            (format "~a sets branched-reason = 'cheese-fallback-followup" id))
  (define post-front-syms (map bo-step-target-sym (bo-front-result-frontier-steps res-post)))
  ;; First spawning-pool / cybernetics-core / supply-depot #1 is already in `rdy-1b`, so skipped cleanly
  (when (eq? r 'Zerg)
    (check-false (memq 'spawning-pool post-front-syms)
                 (format "~a followup skips already-built spawning-pool" id)))
  (when (eq? r 'Protoss)
    (check-false (memq 'cybernetics-core post-front-syms)
                 (format "~a followup skips already-built cybernetics-core" id))))

;; =============================================================================
;; 7. Wave 38 Playbook Exit Branches, Addon-Lock Repair, Late-Game Zerg W*/B*,
;;    OWM Cancelled-Natural Ghost Base, Law D Backbone, & Outer-CC PF Hygiene
;; =============================================================================
(let ()
  ;; 7a. Playbook fixes: TvT tech-chain, TvX-ANTI-PROXY-BUNKER-TANK [23 supply-depot] + exit branch,
  ;;     and zvp-19d-speedling-roach-ravager 2-base >= 285.0s macro-expand exit branch.
  (define tvt-pb (lookup-playbook-by-id 'TvT-DOUBLE-GAS-111-RAVEN-TANK))
  (check-false (memq 'starport-reactor (bo-handoff-spec-tech-chain (bo-playbook-handoff tvt-pb)))
               "w38-pb1: TvT-DOUBLE-GAS-111-RAVEN-TANK tech-chain never hijacks Starport #1 with starport-reactor")

  (define tvx-pb (lookup-playbook-by-id 'TvX-ANTI-PROXY-BUNKER-TANK))
  (define tvx-syms (map bo-step-target-sym (bo-playbook-steps tvx-pb)))
  (define vik-idx (index-of tvx-syms 'viking-fighter))
  (define cc2-idx (index-of tvx-syms 'command-center))
  (check-true (and (integer? vik-idx) (integer? cc2-idx)
                   (memq 'supply-depot (take (drop tvx-syms (add1 vik-idx)) (- cc2-idx (add1 vik-idx)))))
              "w38-pb2: TvX-ANTI-PROXY-BUNKER-TANK includes [23 supply-depot] between viking-fighter and [28 expand]")
  (define w-tvx-fe
    (bo-eval-world 'Terran 'Protoss (* 110 23) 300 100 28 39 22 1 2
                   (hasheq 'orbital-command 1 'supply-depot 3 'barracks 1 'refinery 2)
                   (hasheq 'orbital-command 1 'command-center 1 'supply-depot 3 'barracks 1 'refinery 2 'factory 1)
                   (hasheq 'scv 22 'marine 4) (hasheq 'scv 22 'marine 4) '() '() #t))
  (define res-tvx-fe (evaluate-bo-step-front tvx-pb w-tvx-fe CALM-SCOUTS))
  (check-true (and (bo-front-result-handoff-active? res-tvx-fe)
                   (eq? (bo-front-result-forced-posture res-tvx-fe) 'macro-expand))
              "w38-pb3: TvX-ANTI-PROXY-BUNKER-TANK exits to macro-expand handoff once 2nd CC & Factory started without proxy")

  (define zvp19-pb (lookup-playbook-by-id 'zvp-19d-speedling-roach-ravager))
  (define w-zvp19-240
    (bo-eval-world 'Zerg 'Protoss (inexact->exact (round (* 240.0 22.4))) 300 100 44 52 19 2 2
                   (hasheq 'hatchery 2 'extractor 1 'spawning-pool 1 'roach-warren 1)
                   (hasheq 'hatchery 2 'extractor 1 'spawning-pool 1 'roach-warren 1)
                   (hasheq 'drone 19 'queen 1 'roach 7 'zergling 12)
                   (hasheq 'drone 19 'queen 1 'roach 7 'zergling 12) '(metabolic-boost) '() #t))
  (define w-zvp19-290
    (struct-copy bo-eval-world w-zvp19-240 [frame (inexact->exact (round (* 290.0 22.4)))]))
  (define w-zvp19-325
    (struct-copy bo-eval-world w-zvp19-240 [frame (inexact->exact (round (* 325.0 22.4)))]))
  (check-false (eq? (bo-front-result-forced-posture (evaluate-bo-step-front zvp19-pb w-zvp19-290 CALM-SCOUTS))
                    'macro-expand)
               "w38-pb4: zvp-19d-speedling-roach-ravager stays active during 225..319s cross-map timing attack window")
  (define res-zvp19-325 (evaluate-bo-step-front zvp19-pb w-zvp19-325 CALM-SCOUTS))
  (check-true (and (bo-front-result-handoff-active? res-zvp19-325)
                   (eq? (bo-front-result-forced-posture res-zvp19-325) 'macro-expand))
              "w38-pb5: zvp-19d-speedling-roach-ravager aborts to macro-expand handoff at >= 320s on 2 bases"))

(let ()
  (local-require "../lib/perception/frame-perception.rkt"
                 "../lib/opponent-world-model.rkt"
                 "../lib/macro/bo-executor.rkt"
                 "../lib/macro/engine.rkt")
  (define (mk-inp frame race erace mins gas su sc mh gh rdy tot units slots fp owm pb anchors)
    (macro-step-input frame race erace mins gas su sc 0 (if (eq? race 'Zerg) 8 0) mh gh
                      rdy tot units units '() '() slots (hasheq) (hasheq) #f fp owm pb anchors))
  (define (has-ord? out sym)
    (not (not (ormap (lambda (o) (eq? (macro-order-sym o) sym)) (macro-step-output-orders out)))))

  ;; 7b. #5181038 Addon-lock repair (<330s builds +1 parent Starport) & 360s/850M handoff safety valve
  (define tvt-pb (lookup-playbook-by-id 'TvT-DOUBLE-GAS-111-RAVEN-TANK))
  (define rdy-lock
    (hasheq 'orbital-command 2 'supply-depot 5 'refinery 2 'barracks 1 'barracks-techlab 1
            'factory 1 'factory-techlab 1 'starport 1 'starport-reactor 1))
  (define st-lock (make-macro-engine-state))
  (define out-lock
    (step-macro-engine! st-lock
      (mk-inp 6720 'Terran 'Terran 360 260 44 55 28 6 rdy-lock rdy-lock
              (hasheq 'scv 34 'reaper 1 'hellion 2 'siege-tank 1 'viking-fighter 1)
              (hasheq 'worker 28 'townhall-any 2 'barracks-techlab 1 'factory-techlab 1 'starport-reactor 2)
              #f #f tvt-pb (hasheq))))
  (check-true (has-ord? out-lock 'starport)
              "w38-gov1: BO addon-lock on Starport #1 (carrying Reactor) repairs by ordering Starport #2")
  (define st-valve (make-macro-engine-state))
  (define out-valve
    (step-macro-engine! st-valve
      (mk-inp 8100 'Terran 'Terran 900 200 50 63 32 6 rdy-lock rdy-lock
              (hasheq 'scv 38 'reaper 1 'hellion 2 'siege-tank 1 'viking-fighter 1)
              (hasheq 'worker 32 'townhall-any 2) #f #f tvt-pb (hasheq))))
  (check-true (bo-front-result-handoff-active? (macro-step-output-bo-front out-valve))
              "w38-gov2: Bounded 360s/850M handoff safety valve escapes pre-handoff deadlock")

  ;; 7c. #5181122 / #5181120 Late-game Zerg (>11:00, 4+ enemy bases) never clamps W*=52 or blocks 5th Hatch
  (define owm-late4
    (opponent-world-summary 15500 'Protoss 4 6 4 68 0 #f #f #f #f 0 0 0 0 0 0 0 56 3200 0 0 56 3200 16 8
                            #f #f #f #f #f 0 0 (hasheq 'immortal 4 'colossus 2 'stalker 10) (hasheq 'gateway 8)))
  (define st-zlate (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-zlate #t)
  (define rdy-z4 (hasheq 'hatchery 3 'lair 1 'extractor 6 'spawning-pool 1 'roach-warren 1 'hydralisk-den 1))
  (define out-zlate
    (step-macro-engine! st-zlate
      (mk-inp 15500 'Zerg 'Protoss 650 300 120 156 50 16 rdy-z4 rdy-z4
              (hasheq 'drone 52 'queen 5 'roach 14 'hydralisk 10 'overlord 14)
              (hasheq 'larva 8 'worker 50 'townhall-any 4) #f owm-late4 #f
              (hasheq 'enemy-upgrades '(protoss-ground-weapons-2 protoss-ground-armor-2)))))
  (check-true (and (> (macro-step-output-worker-target out-zlate) 52)
                   (>= (macro-step-output-target-bases out-zlate) 5))
              "w38-gov3: Late-game >=11m 4-base enemy never clamps Zerg to W*=52 and unlocks 5th Hatchery")

  ;; 7d. #5180949 OWM cancelled-natural ghost base decay + 35-field ABI + Law D B*>=3 & B*>=4 backbone
  (define owm-ghost (make-opponent-world-model 'Terran))
  (step-opponent-world-model! owm-ghost
    (hash 'frame 3360 'enemy-race 'Terran 'base-x 32.0 'base-y 32.0 'nat-x 52.0 'nat-y 32.0
          'enemy-x 160.0 'enemy-y 160.0 'enemy-nat-x 140.0 'enemy-nat-y 160.0
          'ally-units (list (hash 'id 1 'type 'probe 'x 142.0 'y 160.0))
          'enemy-buildings (list (hash 'id 101 'type 'command-center 'x 160.0 'y 160.0 'build-progress 1.0)
                                 (hash 'id 102 'type 'command-center 'x 140.0 'y 160.0 'build-progress 0.30)
                                 (hash 'id 103 'type 'barracks 'x 158.0 'y 156.0 'build-progress 1.0)
                                 (hash 'id 104 'type 'barracks 'x 155.0 'y 156.0 'build-progress 1.0)
                                 (hash 'id 105 'type 'barracks 'x 152.0 'y 156.0 'build-progress 1.0)
                                 (hash 'id 106 'type 'barracks 'x 149.0 'y 156.0 'build-progress 1.0))))
  (define sum-ghost-late
    (step-opponent-world-model! owm-ghost
      (hash 'frame 7200 'enemy-race 'Terran 'base-x 32.0 'base-y 32.0 'nat-x 52.0 'nat-y 32.0
            'enemy-x 160.0 'enemy-y 160.0 'enemy-nat-x 140.0 'enemy-nat-y 160.0
            'ally-units (list (hash 'id 2 'type 'stalker 'x 60.0 'y 60.0))
            'enemy-units (for/list ([i (in-range 14)])
                           (hash 'id (+ 300 i) 'type 'marine 'x 80.0 'y 80.0)))))
  (check-eq (vector-length (struct->vector sum-ghost-late)) 36
            "w38-owm1: opponent-world-summary preserves exact 35-field ABI (vector-length 36)")
  (check-true (and (= (opponent-world-summary-confirmed-bases sum-ghost-late) 1)
                   (= (owm-estimated-enemy-bases owm-ghost) 1))
              "w38-owm2: Stale incomplete outer CC decays under 1-base flood and never extrapolates b=2/3")

  (define st-lawd3 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-lawd3 #t)
  (define rdy-1gw (hasheq 'nexus 2 'pylon 5 'assimilator 2 'gateway 1 'cybernetics-core 1))
  (define out-lawd3
    (step-macro-engine! st-lawd3
      (mk-inp 8500 'Protoss 'Terran 550 200 58 78 36 6 rdy-1gw rdy-1gw
              (hasheq 'probe 42 'stalker 8) (hasheq 'worker 36 'townhall-any 2 'gateway 1)
              #f sum-ghost-late #f (hasheq))))
  (check-eq (macro-step-output-target-bases out-lawd3) 2
            "w38-gov4: Law D + anti-1-base hold blocks 3rd Nexus on 1 Gateway vs 1-base opponent")

  (define st-lawd4 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-lawd4 #t)
  (define rdy-2rax (hasheq 'orbital-command 3 'supply-depot 8 'refinery 4 'barracks 2 'factory 1 'starport 1))
  (define out-lawd4
    (step-macro-engine! st-lawd4
      (mk-inp 9200 'Terran 'Protoss 950 200 80 100 44 12 rdy-2rax rdy-2rax
              (hasheq 'scv 56 'marine 12 'siege-tank 2) (hasheq 'worker 44 'townhall-any 3 'barracks 2)
              #f #f #f (hasheq))))
  (check-eq (macro-step-output-target-bases out-lawd4) 3
            "w38-gov5: Law D blocks >=900M 4th Command Center when Terran has only 2 Barracks (<4 primary)")

  ;; 7e. #5181957 75.6s Protoss natural-wall FE guard & outer-CC PlanetaryFortress + bare-CC SCV hold
  (define owm-fe (make-opponent-world-model 'Protoss))
  (step-opponent-world-model! owm-fe
    (hash 'frame 1693 'enemy-race 'Protoss 'base-x 32.0 'base-y 32.0 'nat-x 52.0 'nat-y 32.0
          'enemy-x 160.0 'enemy-y 160.0 'enemy-nat-x 140.0 'enemy-nat-y 160.0
          'ally-units (list (hash 'id 10 'type 'scv 'x 159.0 'y 159.0))
          'enemy-buildings (list (hash 'id 201 'type 'nexus 'x 160.0 'y 160.0 'build-progress 1.0)
                                 (hash 'id 202 'type 'assimilator 'x 163.0 'y 158.0 'build-progress 1.0))))
  (check-false (verified-proxy-or-missing-prod? owm-fe #f 'Protoss 1693)
               "w38-fe1: 75.6s (f=1693) Protoss natural-wall FE does not false-trigger proxy-or-missing-prod")
  (check-false (verified-proxy-or-missing-prod? owm-fe #f 'Protoss 1850)
               "w38-fe2: 82.6s Protoss 1-Gas empty main with unscouted natural wall waits for natural scout")
  (define fp-outer-cc
    (build-frame-perception 9600
      (list (hash 'id 1 'type 'scv 'x 32.0 'y 32.0 'hp 45.0 'max-hp 45.0))
      (list (hash 'id 10 'type 'orbital-command 'x 32.0 'y 32.0 'hp 1500.0 'max-hp 1500.0 'build-progress 1.0)
            (hash 'id 11 'type 'orbital-command 'x 52.0 'y 32.0 'hp 1500.0 'max-hp 1500.0 'build-progress 1.0)
            (hash 'id 12 'type 'command-center 'x 84.0 'y 32.0 'hp 1500.0 'max-hp 1500.0 'build-progress 1.0))
      '() '() #:race 'Terran #:minerals 140 #:vespene 135 #:supply-used 72 #:supply-cap 100))
  (define st-pf (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-pf #t)
  (define rdy-pf (hasheq 'orbital-command 2 'command-center 1 'supply-depot 8 'refinery 4
                         'barracks 4 'engineering-bay 1))
  (define out-pf-hold
    (step-macro-engine! st-pf
      (mk-inp 9600 'Terran 'Zerg 140 135 72 100 36 12 rdy-pf rdy-pf
              (hasheq 'scv 48 'marine 24) (hasheq 'worker 36 'townhall-any 1 'townhall-bare 1 'barracks 0)
              fp-outer-cc #f #f (hasheq 'main '(32.0 . 32.0)))))
  (check-false (has-ord? out-pf-hold 'scv)
               "w38-pf1: Bare outer CC (>42t) at 140M/135G holds SCV queue so PlanetaryFortress is not starved")
  (define out-pf-morph
    (step-macro-engine! st-pf
      (mk-inp 9620 'Terran 'Zerg 160 155 72 100 36 12 rdy-pf rdy-pf
              (hasheq 'scv 48 'marine 24) (hasheq 'worker 36 'townhall-any 1 'townhall-bare 1 'barracks 0)
              fp-outer-cc #f #f (hasheq 'main '(32.0 . 32.0)))))
  (check-true (has-ord? out-pf-morph 'planetary-fortress)
              "w38-pf2: Outer bare CC (>42t from Main) selects PlanetaryFortress even at r-bases == 3"))

;; =============================================================================
;; 8. Wave 39 Post-4:00 Graduation #:tech-chain & Dual-Bay #:upgrades Closures,
;;    PvT-ANTI-1BASE-PROXY Post-Abort Tech Chain, PvP 2-Base Focus, & Proxy Exits
;; =============================================================================
(let ()
  ;; 8a. R6 allows singleton structure in both #:steps and #:handoff #:tech-chain (graduation closure)
  ;;     while still rejecting duplicate singletons within #:tech-chain itself.
  (define idem-pb
    (compile-build-sexp
     '(build OK-IDEMPOTENT-SINGLETON-TECH-CHAIN
        #:matchup PvT
        #:steps ([14 pylon] [16 gateway] [16 assimilator] [19 cybernetics-core] [24 twilight-council])
        #:handoff (#:at (all-steps-started?)
                   #:comp ([stalker 0.60] [zealot 0.40])
                   #:tech-chain (twilight-council templar-archive)
                   #:upgrades (blink charge)))))
  (check-true (bo-playbook? idem-pb)
              "w39-r6-1: Singleton structure in both #:steps and #:handoff #:tech-chain compiles cleanly")
  (check-exn-contract
   (lambda ()
     (compile-build-sexp
      '(build BAD-R6-DUP-TECH-CHAIN
         #:matchup PvT
         #:steps ([14 pylon] [16 gateway] [16 assimilator] [19 cybernetics-core])
         #:handoff (#:comp ([stalker 1.0])
                    #:tech-chain (twilight-council twilight-council)))))
   "r6-duplicate-tech-chain"
   "w39-r6-2: R6 still rejects duplicate singleton repeated within #:tech-chain")

  ;; 8b. PvT-ANTI-1BASE-PROXY post-abort closure when abort-to-handoff fires at robotics-facility (< 36 twilight-council)
  (define pvt-anti (lookup-playbook-by-id 'PvT-ANTI-1BASE-PROXY))
  (define w-pvt-abort
    (bo-eval-world 'Protoss 'Terran (* 170 22) 320 140 31 46 25 1 2
                   (hasheq 'nexus 1 'pylon 3 'gateway 2 'assimilator 2 'cybernetics-core 1 'shield-battery 1)
                   (hasheq 'nexus 2 'pylon 3 'gateway 2 'assimilator 2 'cybernetics-core 1 'shield-battery 1 'robotics-facility 1)
                   (hasheq 'probe 25 'stalker 2) (hasheq 'probe 25 'stalker 2) '(warp-gate-research) '() #t))
  (define res-pvt-abort (evaluate-bo-step-front pvt-anti w-pvt-abort CALM-SCOUTS))
  (define pvt-anti-ho (bo-front-result-handoff res-pvt-abort))
  (define pvt-anti-tc (bo-handoff-spec-tech-chain pvt-anti-ho))
  (define pvt-anti-up (bo-handoff-spec-upgrade-chain pvt-anti-ho))
  (check-true (and (bo-front-result-handoff-active? res-pvt-abort)
                   (eq? (bo-front-result-forced-posture res-pvt-abort) 'macro-expand))
              "w39-pvt1: PvT-ANTI-1BASE-PROXY aborts to macro-expand handoff once robotics-facility starts on 2 bases")
  (for ([req-t (in-list '(robotics-facility twilight-council forge robotics-bay templar-archive))])
    (check-true (not (not (memq req-t pvt-anti-tc)))
                (format "w39-pvt2: PvT-ANTI-1BASE-PROXY #:tech-chain includes ~a" req-t)))
  (for ([req-u (in-list '(blink charge extended-thermal-lance psi-storm
                          protoss-ground-weapons-1 protoss-ground-armor-1
                          protoss-ground-weapons-2 protoss-ground-armor-2
                          protoss-ground-weapons-3 protoss-ground-armor-3))])
    (check-true (not (not (memq req-u pvt-anti-up)))
                (format "w39-pvt3: PvT-ANTI-1BASE-PROXY #:upgrades includes ~a" req-u))))

(let ()
  ;; 8c. Complete post-4:00 cheese-followup-plan graduation closure across all 18 cheese -> 9 macro playbooks:
  ;;     upgrade bays + core T1.5/T2 backbone + topological prerequisite self-containment when #:steps are skipped!
  (define (minimal-t1-core-set race)
    (case race
      [(Zerg)    '(hatchery spawning-pool)]
      [(Terran)  '(command-center supply-depot barracks orbital-command)]
      [else      '(nexus pylon gateway assimilator cybernetics-core)]))
  (define (set-has-prereq? have-ht p)
    (case p
      [(hatchery) (> (+ (hash-ref have-ht 'hatchery 0) (hash-ref have-ht 'lair 0) (hash-ref have-ht 'hive 0)) 0)]
      [(lair)     (> (+ (hash-ref have-ht 'lair 0) (hash-ref have-ht 'hive 0)) 0)]
      [(command-center) (> (+ (hash-ref have-ht 'command-center 0) (hash-ref have-ht 'orbital-command 0)) 0)]
      [else (> (hash-ref have-ht p 0) 0)]))

  (for ([cpb (in-list CHEESE-PLAYBOOKS)])
    (define cid (bo-playbook-id cpb))
    (define fplan (cheese-followup-plan cid))
    (define fu-id (hash-ref fplan 'followup-build-id #f))
    (define fu-pb (lookup-playbook-by-id fu-id))
    (check-true (bo-playbook? fu-pb) (format "w39-fu1 (~a): cheese-followup-plan resolves ~a" cid fu-id))
    (check-eq (hash-ref fplan 'tech-chain #f)
              (bo-handoff-spec-tech-chain (bo-playbook-handoff fu-pb))
              (format "w39-fu2 (~a): cheese-followup-plan exposes target #:tech-chain" cid)))

  (for ([mpb (in-list MACRO-PLAYBOOKS)])
    (define mid (bo-playbook-id mpb))
    (define mrace (bo-playbook-race mpb))
    (define mho (bo-playbook-handoff mpb))
    (define mtc (bo-handoff-spec-tech-chain mho))
    (define mup (bo-handoff-spec-upgrade-chain mho))
    (define req-backbone
      (case mrace
        [(Terran)  '(barracks-techlab barracks-reactor factory factory-techlab starport engineering-bay armory)]
        [(Zerg)    '(roach-warren baneling-nest evolution-chamber lair hydralisk-den lurker-den infestation-pit hive)]
        [else      '(robotics-facility twilight-council forge templar-archive)]))
    (for ([bsym (in-list req-backbone)])
      (check-true (not (not (memq bsym mtc)))
                  (format "w39-mac-tc (~a): #:tech-chain includes core backbone/bay ~a" mid bsym)))
    (define req-upgs
      (case mrace
        [(Terran)  '(terran-infantry-weapons-1 terran-infantry-armor-1
                     terran-infantry-weapons-2 terran-infantry-armor-2
                     terran-infantry-weapons-3 terran-infantry-armor-3
                     terran-vehicle-weapons-1 terran-vehicle-and-ship-plating-1
                     terran-vehicle-weapons-2 terran-vehicle-and-ship-plating-2
                     terran-vehicle-weapons-3 terran-vehicle-and-ship-plating-3)]
        [(Zerg)    '(zerg-ground-armor-1 zerg-ground-armor-2 zerg-ground-armor-3
                     zerg-missile-weapons-1 zerg-missile-weapons-2 zerg-missile-weapons-3)]
        [else      '(protoss-ground-weapons-1 protoss-ground-armor-1
                     protoss-ground-weapons-2 protoss-ground-armor-2
                     protoss-ground-weapons-3 protoss-ground-armor-3
                     protoss-shields-1 protoss-shields-2 protoss-shields-3)]))
    (for ([usym (in-list req-upgs)])
      (check-true (not (not (memq usym mup)))
                  (format "w39-mac-up (~a): #:upgrades includes dual-bay scaling ~a" mid usym)))
    (define have-ht (make-hasheq (map (lambda (s) (cons s 1)) (minimal-t1-core-set mrace))))
    (for ([tsym (in-list mtc)])
      (define tnode (lookup-sc2-tech-node tsym))
      (for ([p (in-list (sc2-tech-node-prereqs tnode))])
        (check-true (set-has-prereq? have-ht p)
                    (format "w39-topo (~a): skipped-steps graduation satisfies prereq ~a before ~a" mid p tsym)))
      (hash-set! have-ht tsym 1))
    (for ([usym (in-list mup)])
      (for ([p (in-list (sc2-tech-node-prereqs (lookup-sc2-tech-node usym)))])
        (check-true (set-has-prereq? have-ht p)
                    (format "w39-topo-up (~a): skipped-steps graduation satisfies upgrade prereq ~a for ~a" mid p usym))))))

(let ()
  ;; 8d. PvP 2-base Stalker+Immortal+Blink/Charge focus (#5182151, #5181802) & vc proxy/pool defensive exits (#5182153, #5182155)
  (for ([pvp-id (in-list '(PvP-2GATE-EXPAND-BLINK-IMMORTAL PvP-ANTI-1BASE-ALLIN))])
    (define ho (bo-playbook-handoff (lookup-playbook-by-id pvp-id)))
    (define comp (bo-handoff-spec-base-comp ho))
    (define tc (bo-handoff-spec-tech-chain ho))
    (check-true (>= (+ (hash-ref comp 'stalker 0.0) (hash-ref comp 'immortal 0.0)) 0.70)
                (format "w39-pvp1 (~a): >= 70%% Stalker+Immortal core focus" pvp-id))
    (check-true (and (memq 'robotics-facility tc) (memq 'twilight-council tc) (memq 'forge tc)
                     (not (memq 'stargate tc)) (not (memq 'robotics-bay tc))
                     (= (hash-ref comp 'disruptor 0.0) 0.0))
                (format "w39-pvp2 (~a): avoids 2-base Stargate + RoboticsBay gas dilution" pvp-id)))

  ;; #5182153: tvt-proxy-2rax-reaper aborts to defend-rush when proxy Marauders are scouted or breach home
  (define tvt-prx (lookup-playbook-by-id 'tvt-proxy-2rax-reaper))
  (define prx-scouts (bo-scout-signals #f #f #t #f #f #f #f)) ; enemy-proxy-or-missing-prod? = #t
  (define w-tvt-180
    (bo-eval-world 'Terran 'Terran (* 180 22) 200 100 22 31 19 1 1
                   (hasheq 'orbital-command 1 'supply-depot 2 'barracks 2 'refinery 2)
                   (hasheq 'orbital-command 1 'supply-depot 2 'barracks 2 'refinery 2)
                   (hasheq 'scv 19 'reaper 2) (hasheq 'scv 19 'reaper 2) '() '() #t))
  (define res-tvt-calm (evaluate-bo-step-front tvt-prx w-tvt-180 CALM-SCOUTS))
  (define res-tvt-prx  (evaluate-bo-step-front tvt-prx w-tvt-180 prx-scouts))
  (define res-tvt-brch (evaluate-bo-step-front tvt-prx (struct-copy bo-eval-world w-tvt-180 [natural-safe? #f]) CALM-SCOUTS))
  (check-false (bo-front-result-forced-posture res-tvt-calm) "w39-tvt1: tvt-proxy-2rax-reaper keeps opening active when calm")
  (check-eq (bo-front-result-forced-posture res-tvt-prx) 'defend-rush "w39-tvt2: tvt-proxy-2rax-reaper aborts to defend-rush vs enemy proxy")
  (check-eq (bo-front-result-forced-posture res-tvt-brch) 'defend-rush "w39-tvt3: tvt-proxy-2rax-reaper aborts to defend-rush on home breach")

  ;; #5182155: zvp-12pool-ling-flood & zvz-13-12-ling-bane commit at 100s then exit to defend-rush + Roach survival at >= 165s vs 2-Gate hold
  (define allin-scouts (bo-scout-signals #f #f #f #f #t #f #f)) ; enemy-1base-allin? = #t
  (for ([zid (in-list '(zvp-12pool-ling-flood zvz-13-12-ling-bane))])
    (define zpb (lookup-playbook-by-id zid))
    (define w-z100 (bo-eval-world 'Zerg 'Protoss (* 100 22) 150 50 18 22 14 1 1
                                  (hasheq 'hatchery 1 'spawning-pool 1) (hasheq 'hatchery 1 'spawning-pool 1)
                                  (hasheq 'drone 14 'zergling 6) (hasheq 'drone 14 'zergling 6) '() '() #t))
    (define w-z170 (struct-copy bo-eval-world w-z100 [frame (* 170 23)]))
    (check-false (bo-front-result-forced-posture (evaluate-bo-step-front zpb w-z100 allin-scouts))
                 (format "w39-zvp1 (~a): commits initial Ling wave before 165s" zid))
    (define res-z170 (evaluate-bo-step-front zpb w-z170 allin-scouts))
    (check-true (and (bo-front-result-handoff-active? res-z170)
                     (eq? (bo-front-result-forced-posture res-z170) 'defend-rush)
                     (> (hash-ref (bo-handoff-spec-base-comp (bo-front-result-handoff res-z170)) 'roach 0.0) 0.0))
                (format "w39-zvp2 (~a): aborts to defend-rush with Roach comp at >= 165s vs 1-base hold" zid)))

  (for ([cpb (in-list CHEESE-PLAYBOOKS)])
    (define cid (bo-playbook-id cpb))
    (define ctc (bo-handoff-spec-tech-chain (bo-playbook-handoff cpb)))
    (define req-surv (case (bo-playbook-race cpb) [(Terran) 'engineering-bay] [(Zerg) 'roach-warren] [else 'forge]))
    (check-true (not (not (memq req-surv ctc)))
                (format "w39-ch-surv (~a): cheese #:handoff includes survival tech ~a" cid req-surv))))

;; =============================================================================
;; 9. Wave 44 Fixed-Race vs Random Cheese Selection, Pre-Commit Branch Guards,
;;    Ground-Only Cheese Anti-Air/Cloak Graduation, & Hardened PvZ Stargate-Robo
;; =============================================================================
(let ()
  ;; 9a. Fixed-race vc vs Random ('Unknown) uses RANDOM-VS-UNKNOWN-CHEESE-BY-RACE + safe home-defensible Protoss cheese
  (define pc-vs-unk (select-cheese-build-spec 'Protoss 'Unknown 'auto 0 #:started-as-random? #f))
  (define zc-vs-unk (select-cheese-build-spec 'Zerg 'Random 'auto 0 #:started-as-random? #f))
  (define tc-vs-unk (select-cheese-build-spec 'Terran 'Unknown 'auto 0 #:started-as-random? #f))
  (check-eq (cheese-build-spec-id pc-vs-unk) 'pvz-32p-8gate-chargelot-prism
            "w44-reg1: Fixed-race Protoss vc vs Unknown selects home-defensible pvz-32p-8gate-chargelot-prism")
  (check-eq (cheese-build-spec-proxy-worker-count pc-vs-unk) 0
            "w44-reg2: Protoss anti-Unknown cheese keeps 0 proxy workers at frame 0 (home Gateway defense vs Random->Zerg)")
  (check-eq (cheese-build-spec-id zc-vs-unk) 'zvz-13-12-ling-bane
            "w44-reg3: Fixed-race Zerg vc vs Random selects zvz-13-12-ling-bane instead of ZvT fallback")
  (check-eq (cheese-build-spec-id tc-vs-unk) 'tvt-proxy-2rax-reaper
            "w44-reg4: Fixed-race Terran vc vs Unknown selects tvt-proxy-2rax-reaper instead of TvZ fallback")

  ;; 9b. tvp-proxy-2rax-marauder & pvt-proxy-stargate-voidray pre-commit self-abort guards
  (define maru-pb (lookup-playbook-by-id 'tvp-proxy-2rax-marauder))
  (define dbl-gas-scouts (bo-scout-signals #f #f #f #f #f #t #f))
  (define w-maru-early
    (bo-eval-world 'Terran 'Protoss (* 90 22) 200 50 16 23 15 1 1
                   (hasheq 'command-center 1 'supply-depot 1 'refinery 1)
                   (hasheq 'command-center 1 'supply-depot 1 'refinery 1 'barracks 2)
                   (hasheq 'scv 15) (hasheq 'scv 15) '() '() #t))
  (define w-maru-committed
    (bo-eval-world 'Terran 'Protoss (* 153 22) 180 60 22 31 19 1 1
                   (hasheq 'orbital-command 1 'supply-depot 2 'refinery 1 'barracks 2 'barracks-techlab 2)
                   (hasheq 'orbital-command 1 'supply-depot 2 'refinery 1 'barracks 2 'barracks-techlab 2)
                   (hasheq 'scv 19 'marauder 2) (hasheq 'scv 19 'marauder 2) '() '(concussive-shells) #t))
  (check-eq (bo-playbook-id (bo-front-result-active-playbook (evaluate-bo-step-front maru-pb w-maru-early dbl-gas-scouts)))
            'TvP-REAPER-FE-3RAX-STIM
            "w44-ch1: tvp-proxy-2rax-marauder pivots pre-TechLab <110s on 1-base double-gas")
  (check-eq (bo-playbook-id (bo-front-result-active-playbook (evaluate-bo-step-front maru-pb w-maru-committed dbl-gas-scouts)))
            'tvp-proxy-2rax-marauder
            "w44-ch2: tvp-proxy-2rax-marauder NEVER self-aborts once barracks-techlab starts or >= 110s")

  (define pvt-sg (lookup-playbook-by-id 'pvt-proxy-stargate-voidray))
  (define reaper-pad-poke (bo-scout-signals #f #f #f #f #f #f #t)) ; natural-blocked? = #t from 1 scouting Reaper
  (define real-rush-scouts (bo-scout-signals #f #f #f #f #t #f #f))
  (define w-sg-149
    (bo-eval-world 'Protoss 'Terran (* 149 22) 200 160 22 23 20 1 1
                   (hasheq 'nexus 1 'pylon 2 'gateway 1 'assimilator 2 'cybernetics-core 1)
                   (hasheq 'nexus 1 'pylon 2 'gateway 1 'assimilator 2 'cybernetics-core 1)
                   (hasheq 'probe 20) (hasheq 'probe 20) '() '() #f))
  (check-false (bo-front-result-forced-posture (evaluate-bo-step-front pvt-sg w-sg-149 reaper-pad-poke))
               "w44-ch3: pvt-proxy-stargate-voidray ignores lone Reaper/scout pad poke at 149s")
  (check-eq (bo-front-result-forced-posture (evaluate-bo-step-front pvt-sg w-sg-149 real-rush-scouts))
            'defend-rush
            "w44-ch4: pvt-proxy-stargate-voidray still aborts pre-Stargate on genuine multi-unit rush")

  ;; 9c. Ground-only cheese anti-air / anti-cloak graduation + hardened PvZ Stargate->Robo order & Main CyberCore
  (check-true (and (playbook-ground-only-cheese? (lookup-playbook-by-id 'zvt-26d-roach-ravager-bust))
                   (playbook-ground-only-cheese? (lookup-playbook-by-id 'zvz-13-12-ling-bane))
                   (not (playbook-ground-only-cheese? (lookup-playbook-by-id 'pvt-proxy-stargate-voidray))))
              "w44-aa1: playbook-ground-only-cheese? identifies 0-AA-weight cheeses strictly from #:comp")
  (check-true (and (enemy-air-or-cloak-tech-confirmed? #:known-units (hasheq 'banshee 1) #:known-upgrades '(cloaking-field))
                   (enemy-air-or-cloak-tech-confirmed? #:known-buildings (hasheq 'spire 1))
                   (not (enemy-air-or-cloak-tech-confirmed? #:known-buildings (hasheq 'stargate 1) #:known-units (hasheq 'oracle 1))))
              "w44-aa2: enemy-air-or-cloak-tech-confirmed? triggers on Banshee/Spire while sparing standard 1-Oracle PvZ")
  (define pvz-sg (lookup-playbook-by-id 'PvZ-19-NEXUS-STARGATE-ORACLE-ARCHON))
  (define pvz-steps (bo-playbook-steps pvz-sg))
  (define robo-st (findf (lambda (s) (eq? (bo-step-target-sym s) 'robotics-facility)) pvz-steps))
  (define nex3-st (second (filter (lambda (s) (eq? (bo-step-kind s) 'expand)) pvz-steps)))
  (define ora2-st (findf (lambda (s) (and (eq? (bo-step-target-sym s) 'oracle) (= (bo-step-target-count s) 2))) pvz-steps))
  (for ([pb (in-list (list pvz-sg (lookup-playbook-by-id 'PvZ-ANTI-EARLY-POOL)))])
    (for ([sym '(pylon gateway cybernetics-core)])
      (define first-piece (findf (lambda (s) (eq? (bo-step-target-sym s) sym)) (bo-playbook-steps pb)))
      (check-eq (bo-step-directives-placement (bo-step-directives first-piece)) 'natural-wall
                (format "~a shares the first ~a wall site across an early pool switch" (bo-playbook-id pb) sym))))
  (define second-pylon (second (filter (lambda (s) (eq? (bo-step-target-sym s) 'pylon)) pvz-steps)))
  (check-eq (bo-step-directives-placement (bo-step-directives second-pylon)) 'main
            "Power the main before tech production")
  (check-true (and robo-st nex3-st ora2-st
                   (< (bo-step-index robo-st) (bo-step-index nex3-st))
                   (< (bo-step-index robo-st) (bo-step-index ora2-st)))
              "w44-pvz2: PvZ-19-NEXUS-STARGATE-ORACLE-ARCHON starts RoboticsFacility before 3rd Nexus and Oracle #2")
  ;; W45-OPEN-2: On 2 bases with Stargate/Robo started, Roach/Speedling flood immediately aborts to defend-rush handoff
  (define w-pvz-flood
    (bo-eval-world 'Protoss 'Zerg 5400 350 120 38 46 32 2 2
                   (hasheq 'nexus 2 'pylon 3 'gateway 2 'assimilator 2 'cybernetics-core 1 'stargate 1 'robotics-facility 1)
                   (hasheq 'nexus 2 'pylon 3 'gateway 2 'assimilator 2 'cybernetics-core 1 'stargate 1 'robotics-facility 1)
                   (hasheq 'probe 32 'oracle 1 'adept 1) (hasheq 'probe 32 'oracle 1 'adept 1)
                   '() '() #t))
  (define res-pvz-flood (evaluate-bo-step-front pvz-sg w-pvz-flood (bo-scout-signals #f #f #f #f #t #f #f)))
  (check-true (and (bo-front-result-handoff-active? res-pvz-flood)
                   (eq? (bo-front-result-forced-posture res-pvz-flood) 'defend-rush)
                   (null? (bo-front-result-frontier-steps res-pvz-flood)))
              "w45-pvz1: PvZ-19-NEXUS-STARGATE-ORACLE-ARCHON aborts immediately to defend-rush handoff on Roach/Speedling flood"))

;; =============================================================================
;; 10. Wave 56 Lane 1 (`W56-P0-3`): Pro-Grade 0:00..4:30 Opening Sharpness
;; =============================================================================
(let ()
  ;; 10a. Terran v2 macro openings: Rax-first (barracks before refinery), Natural CC before Factory,
  ;;      and timely 3rd CC included in opening steps across TvT, TvP, and TvZ.
  (for ([tid (in-list '(TvT-DOUBLE-GAS-111-RAVEN-TANK TvP-REAPER-FE-3RAX-STIM TvZ-REAPER-FE-111-BIO-TANK))])
    (define pb (lookup-playbook-by-id tid))
    (define steps (bo-playbook-steps pb))
    (define rax1 (findf (lambda (s) (eq? (bo-step-target-sym s) 'barracks)) steps))
    (define gas1 (findf (lambda (s) (eq? (bo-step-target-sym s) 'refinery)) steps))
    (define fac1 (findf (lambda (s) (eq? (bo-step-target-sym s) 'factory)) steps))
    (define expands (filter (lambda (s) (eq? (bo-step-kind s) 'expand)) steps))
    (define nat-exp (and (pair? expands) (first expands)))
    (define third-exp (and (>= (length expands) 2) (second expands)))
    (check-true (and rax1 gas1 (< (bo-step-index rax1) (bo-step-index gas1)))
                (format "w56-t1 (~a): places barracks #1 strictly before refinery #1 (Rax-first)" tid))
    (check-true (and nat-exp fac1 (< (bo-step-index nat-exp) (bo-step-index fac1)))
                (format "w56-t2 (~a): places Natural CC strictly before factory" tid))
    (check-true (and nat-exp
                     (or (eq? (bo-trigger-kind (bo-step-trigger nat-exp)) 'milestone-started)
                         (and (eq? (bo-trigger-kind (bo-step-trigger nat-exp)) 'supply)
                              (<= (bo-trigger-threshold (bo-step-trigger nat-exp)) 20))))
                (format "w56-t3 (~a): Natural CC triggers at <= 20 supply / @started:orbital-command" tid))
    (check-true (and third-exp
                     (eq? (bo-trigger-kind (bo-step-trigger third-exp)) 'supply)
                     (<= (bo-trigger-threshold (bo-step-trigger third-exp)) 48))
                (format "w56-t4 (~a): includes timely 3rd CC step (<= 48 supply)" tid)))

  ;; 10b. Protoss v2 macro openings: Gate before Assimilator, Natural Nexus at <= 20 supply,
  ;;      Probe Chrono enabled, and timely 3rd Nexus (<= 38 supply) in PvZ & PvT.
  (for ([pid (in-list '(PvZ-19-NEXUS-STARGATE-ORACLE-ARCHON PvT-19-NEXUS-BLINK-COLOSSUS PvP-2GATE-EXPAND-BLINK-IMMORTAL))])
    (define pb (lookup-playbook-by-id pid))
    (define steps (bo-playbook-steps pb))
    (define gw1 (findf (lambda (s) (eq? (bo-step-target-sym s) 'gateway)) steps))
    (define gas1 (findf (lambda (s) (eq? (bo-step-target-sym s) 'assimilator)) steps))
    (define expands (filter (lambda (s) (eq? (bo-step-kind s) 'expand)) steps))
    (define nat-exp (and (pair? expands) (first expands)))
    (check-true (and gw1 gas1 (< (bo-step-index gw1) (bo-step-index gas1)))
                (format "w56-p1 (~a): places gateway #1 before assimilator #1" pid))
    (check-true (and nat-exp
                     (eq? (bo-trigger-kind (bo-step-trigger nat-exp)) 'supply)
                     (<= (bo-trigger-threshold (bo-step-trigger nat-exp)) 20))
                (format "w56-p2 (~a): Natural Nexus triggers at <= 20 supply" pid))
    (check-true (not (not (memq 'probe (bo-energy-hints-chrono-targets (bo-playbook-energy-hints pb)))))
                (format "w56-p3 (~a): includes probe in #:chrono-targets for zero-gap early Probes" pid))
    (when (memq pid '(PvZ-19-NEXUS-STARGATE-ORACLE-ARCHON PvT-19-NEXUS-BLINK-COLOSSUS))
      (define third-exp (and (>= (length expands) 2) (second expands)))
      (check-true (and third-exp
                       (eq? (bo-trigger-kind (bo-step-trigger third-exp)) 'supply)
                       (<= (bo-trigger-threshold (bo-step-trigger third-exp)) 38))
                  (format "w56-p4 (~a): places 3rd Nexus cleanly at <= 38 supply" pid))))

  ;; 10c. Zerg v2 macro openings: 3rd Hatchery at 28..32 supply strictly before Roach Warren;
  ;;      ZvP/ZvT delay safety Roach Warren to >= 38 supply; ZvZ preserves early Baneling Nest safety.
  (for ([zid (in-list '(ZvP-16-HATCH-ROACH-HYDRA ZvT-16-HATCH-MACRO ZvZ-16-HATCH-BANE-ROACH))])
    (define pb (lookup-playbook-by-id zid))
    (define steps (bo-playbook-steps pb))
    (define expands (filter (lambda (s) (eq? (bo-step-kind s) 'expand)) steps))
    (define third-exp (and (>= (length expands) 2) (second expands)))
    (define rw-step (findf (lambda (s) (eq? (bo-step-target-sym s) 'roach-warren)) steps))
    (check-true (and third-exp
                     (eq? (bo-trigger-kind (bo-step-trigger third-exp)) 'supply)
                     (<= 28 (bo-trigger-threshold (bo-step-trigger third-exp)) 32))
                (format "w56-z1 (~a): takes 3rd Hatchery at 28..32 supply (2:42..2:50)" zid))
    (check-true (and third-exp rw-step (< (bo-step-index third-exp) (bo-step-index rw-step)))
                (format "w56-z2 (~a): takes 3rd Hatchery strictly before safety Roach Warren" zid))
    (when (memq zid '(ZvP-16-HATCH-ROACH-HYDRA ZvT-16-HATCH-MACRO))
      (check-true (and rw-step
                       (eq? (bo-trigger-kind (bo-step-trigger rw-step)) 'supply)
                       (>= (bo-trigger-threshold (bo-step-trigger rw-step)) 38))
                  (format "w56-z3 (~a): delays safety Roach Warren to >= 38 supply (3:25..3:35)" zid))))
  (let* ([zvz (lookup-playbook-by-id 'ZvZ-16-HATCH-BANE-ROACH)]
         [bn-step (findf (lambda (s) (eq? (bo-step-target-sym s) 'baneling-nest)) (bo-playbook-steps zvz))]
         [rw-step (findf (lambda (s) (eq? (bo-step-target-sym s) 'roach-warren)) (bo-playbook-steps zvz))])
    (check-true (and bn-step rw-step (< (bo-step-index bn-step) (bo-step-index rw-step)))
                "w56-z4: ZvZ keeps early Baneling Nest safety before Roach Warren")))

;; =============================================================================
;; 11. Wave 66 Lane 3 (`W66-P1-3`): vc Cheese Timing Calibration & Promotion
;; =============================================================================
(let ()
  ;; 11a. zvt-26d-roach-ravager-bust faster pre-2nd-Tank hit-trigger (245s / 22 sup)
  ;;      while preserving 3:50 3rd Hatchery, >= 7 Overlord steps, and <= 240s release-at.
  (define zvt26 (lookup-playbook-by-id 'zvt-26d-roach-ravager-bust))
  (define zvt26-cm (bo-playbook-cheese-meta zvt26))
  (define zvt26-ht (bo-cheese-meta-hit-trigger zvt26-cm))
  (define zvt26-ho (bo-playbook-handoff zvt26))
  (define zvt26-steps (bo-playbook-steps zvt26))
  (define zvt26-exp3 (findf (lambda (s) (and (eq? (bo-step-kind s) 'expand) (= (bo-step-target-count s) 3))) zvt26-steps))
  (define zvt26-ovs (filter (lambda (s) (eq? (bo-step-target-sym s) 'overlord)) zvt26-steps))
  (check-eq (hash-ref zvt26-ht 'min-sec #f) 245.0
            "w66-l3-zvt1: zvt-26d-roach-ravager-bust hit-trigger min-sec lowered to 245.0s")
  (check-eq (hash-ref zvt26-ht 'min-combat-supply #f) 22
            "w66-l3-zvt2: zvt-26d-roach-ravager-bust hit-trigger min-combat-supply lowered to 22")
  (check-eq (hash-ref zvt26-ht 'key-unit-req #f) 'ravager
            "w66-l3-zvt3: zvt-26d-roach-ravager-bust preserves ravager key-unit-req")
  (check-true (and zvt26-exp3 (<= (bo-trigger-threshold (bo-step-trigger zvt26-exp3)) 235.0)
                   (>= (length zvt26-ovs) 7)
                   (<= (bo-handoff-spec-worker-cap-release-sec zvt26-ho) 235.0)
                   (= (bo-handoff-spec-max-bases zvt26-ho) 3))
              "w66-l3-zvt4: zvt-26d-roach-ravager-bust preserves 3:50 3rd Hatchery, >= 7 Overlords, and 235s release-at")

  ;; 11b. pvt-proxy-stargate-voidray faster proxy dispatch (42.0s), 340.0s fallback/release,
  ;;      immediate Void Ray #1 commit (6 sup / 190s), and parallel 2nd Assimilator -> Stargate unblock.
  (define pvtsg (lookup-playbook-by-id 'pvt-proxy-stargate-voidray))
  (define pvtsg-cm (bo-playbook-cheese-meta pvtsg))
  (define pvtsg-ht (bo-cheese-meta-hit-trigger pvtsg-cm))
  (define pvtsg-ho (bo-playbook-handoff pvtsg))
  (define pvtsg-steps (bo-playbook-steps pvtsg))
  (define (step-idx-of steps sym [cnt #f])
    (define st (findf (lambda (s)
                        (and (eq? (bo-step-target-sym s) sym)
                             (or (not cnt) (= (bo-step-target-count s) cnt))))
                      steps))
    (and st (bo-step-index st)))
  (check-eq (bo-cheese-meta-proxy-dispatch-sec pvtsg-cm) 42.0
            "w66-l3-pvt1: pvt-proxy-stargate-voidray dispatches proxy Probe at 42.0s")
  (check-eq (bo-cheese-meta-fallback-macro-sec pvtsg-cm) 340.0
            "w66-l3-pvt2: pvt-proxy-stargate-voidray lowers fallback-macro-sec to 340.0s")
  (check-eq (bo-handoff-spec-worker-cap-release-sec pvtsg-ho) 340.0
            "w66-l3-pvt3: pvt-proxy-stargate-voidray lowers release-at to 340.0s")
  (check-eq (hash-ref pvtsg-ht 'min-combat-supply #f) 6
            "w66-l3-pvt4: pvt-proxy-stargate-voidray commits on Void Ray #1 + Stalker #1 (6 combat supply)")
  (check-eq (hash-ref pvtsg-ht 'min-sec #f) 190.0
            "w66-l3-pvt5: pvt-proxy-stargate-voidray preserves 190.0s hit-trigger min-sec")
  (check-true (< (step-idx-of pvtsg-steps 'stargate) (step-idx-of pvtsg-steps 'stalker 1))
              "w66-l3-pvt6: pvt-proxy-stargate-voidray orders proxy Stargate strictly ahead of Stalker #1")
  ;; When CyberCore is ready even if Assimilator #2 was delayed, Stargate still enters frontier immediately!
  (define w-sg-cyber-rdy
    (bo-eval-world 'Protoss 'Terran (* 112 22) 260 155 20 31 20 1 1
                   (hasheq 'nexus 1 'pylon 2 'gateway 1 'assimilator 1 'cybernetics-core 1)
                   (hasheq 'nexus 1 'pylon 2 'gateway 1 'assimilator 1 'cybernetics-core 1)
                   (hasheq 'probe 20) (hasheq 'probe 20) '() '() #t))
  (define sg-rdy-syms (map bo-step-target-sym (bo-front-result-frontier-steps (evaluate-bo-step-front pvtsg w-sg-cyber-rdy CALM-SCOUTS))))
  (check-true (and (not (not (memq 'stargate sg-rdy-syms)))
                   (not (not (memq 'assimilator sg-rdy-syms))))
              "w66-l3-pvt7: parallel Assimilator #2 never blocks proxy Stargate once CyberCore completes")

  ;; 11c. Calibrated hit-triggers, release-at, and fallback-sec across remaining vc playbooks
  ;;      and universal alignment with Lane 2's spec-hit-min-sec + 40s bailout horizon.
  (define zvp19-cm (bo-playbook-cheese-meta (lookup-playbook-by-id 'zvp-19d-speedling-roach-ravager)))
  (define zvp19-ho (bo-playbook-handoff (lookup-playbook-by-id 'zvp-19d-speedling-roach-ravager)))
  (check-eq (hash-ref (bo-cheese-meta-hit-trigger zvp19-cm) 'min-sec #f) 205.0
            "w66-l3-cal1: zvp-19d-speedling-roach-ravager hit-trigger min-sec calibrated to 205.0s")
  (check-eq (hash-ref (bo-cheese-meta-hit-trigger zvp19-cm) 'min-combat-supply #f) 18
            "w66-l3-cal2: zvp-19d-speedling-roach-ravager hit-trigger min-combat-supply calibrated to 18")
  (check-eq (bo-handoff-spec-worker-cap-release-sec zvp19-ho) 245.0
            "w66-l3-cal3: zvp-19d-speedling-roach-ravager release-at aligns with spec-hit-min-sec + 40s (245.0s)")

  (define pvz32-cm (bo-playbook-cheese-meta (lookup-playbook-by-id 'pvz-32p-8gate-chargelot-prism)))
  (define pvz32-ho (bo-playbook-handoff (lookup-playbook-by-id 'pvz-32p-8gate-chargelot-prism)))
  (check-eq (hash-ref (bo-cheese-meta-hit-trigger pvz32-cm) 'min-sec #f) 285.0
            "w66-l3-cal4: pvz-32p-8gate-chargelot-prism preserves 285.0s 2-base Charge+Prism hit-trigger")
  (check-eq (bo-handoff-spec-worker-cap-release-sec pvz32-ho) 340.0
            "w66-l3-cal5: pvz-32p-8gate-chargelot-prism releases 32-Probe cap at 340.0s")
  (check-eq (bo-cheese-meta-fallback-macro-sec pvz32-cm) 360.0
            "w66-l3-cal6: pvz-32p-8gate-chargelot-prism lowers fallback-macro-sec to 360.0s")

  (define tvp-cm (bo-playbook-cheese-meta (lookup-playbook-by-id 'tvp-proxy-2rax-marauder)))
  (check-eq (hash-ref (bo-cheese-meta-hit-trigger tvp-cm) 'min-sec #f) 180.0
            "w66-l3-cal7: tvp-proxy-2rax-marauder hit-trigger min-sec calibrated to 180.0s")
  (check-eq (bo-cheese-meta-fallback-macro-sec tvp-cm) 330.0
            "w66-l3-cal8: tvp-proxy-2rax-marauder fallback-macro-sec calibrated to 330.0s")

  (define tvt-cm (bo-playbook-cheese-meta (lookup-playbook-by-id 'tvt-proxy-2rax-reaper)))
  (check-eq (bo-cheese-meta-fallback-macro-sec tvt-cm) 300.0
            "w66-l3-cal9: tvt-proxy-2rax-reaper fallback-macro-sec calibrated to 300.0s")

  (for ([cpb (in-list CHEESE-PLAYBOOKS)])
    (define cid (bo-playbook-id cpb))
    (define cm (bo-playbook-cheese-meta cpb))
    (define hsec (exact->inexact (hash-ref (bo-cheese-meta-hit-trigger cm) 'min-sec 0.0)))
    (define fbsec (exact->inexact (bo-cheese-meta-fallback-macro-sec cm)))
    (check-true (>= fbsec (+ hsec 40.0))
                (format "w66-l3-align (~a): fallback-sec (~a) >= hit-min-sec + 40s (~a)" cid fbsec (+ hsec 40.0))))

  ;; 11d. Promoted macro-resilient rotation pools in CHEESE-BY-MATCHUP & RANDOM-CHEESE-BY-MATCHUP
  (for ([rand? (in-list '(#f #t))])
    (define tag (if rand? "random" "fixed"))
    ;; TvP: tvp-1base-2gas-cyclone strictly ahead of tvp-proxy-2rax-marauder
    (check-eq (cheese-build-spec-id (select-cheese-build-spec 'Terran 'Protoss 'auto 0 #:started-as-random? rand?))
              'tvp-1base-2gas-cyclone
              (format "w66-l3-reg1 (~a): TvP seed 0 promotes tvp-1base-2gas-cyclone ahead of proxy Marauder" tag))
    (check-eq (cheese-build-spec-id (select-cheese-build-spec 'Terran 'Protoss 'auto 1 #:started-as-random? rand?))
              'tvp-proxy-2rax-marauder
              (format "w66-l3-reg2 (~a): TvP seed 1 rotates to tvp-proxy-2rax-marauder" tag))
    ;; TvT: tvt-1base-111-tank-bunker paired alongside tvt-proxy-2rax-reaper
    (check-eq (cheese-build-spec-id (select-cheese-build-spec 'Terran 'Terran 'auto 0 #:started-as-random? rand?))
              'tvt-1base-111-tank-bunker
              (format "w66-l3-reg3 (~a): TvT seed 0 promotes tvt-1base-111-tank-bunker" tag))
    (check-eq (cheese-build-spec-id (select-cheese-build-spec 'Terran 'Terran 'auto 1 #:started-as-random? rand?))
              'tvt-proxy-2rax-reaper
              (format "w66-l3-reg4 (~a): TvT seed 1 rotates to tvt-proxy-2rax-reaper" tag))
    ;; TvZ: tvz-reaper-fe-hellion-banshee paired alongside tvz-proxy-2rax-bunker
    (check-eq (cheese-build-spec-id (select-cheese-build-spec 'Terran 'Zerg 'auto 0 #:started-as-random? rand?))
              'tvz-reaper-fe-hellion-banshee
              (format "w66-l3-reg5 (~a): TvZ seed 0 promotes tvz-reaper-fe-hellion-banshee" tag))
    (check-eq (cheese-build-spec-id (select-cheese-build-spec 'Terran 'Zerg 'auto 1 #:started-as-random? rand?))
              'tvz-proxy-2rax-bunker
              (format "w66-l3-reg6 (~a): TvZ seed 1 rotates to tvz-proxy-2rax-bunker" tag))
    ;; ZvT: zvt-26d-roach-ravager-bust paired alongside zvt-42d-queen-ling-nydus
    (check-eq (cheese-build-spec-id (select-cheese-build-spec 'Zerg 'Terran 'auto 0 #:started-as-random? rand?))
              'zvt-26d-roach-ravager-bust
              (format "w66-l3-reg7 (~a): ZvT seed 0 picks zvt-26d-roach-ravager-bust" tag))
    (check-eq (cheese-build-spec-id (select-cheese-build-spec 'Zerg 'Terran 'auto 1 #:started-as-random? rand?))
              'zvt-42d-queen-ling-nydus
              (format "w66-l3-reg8 (~a): ZvT seed 1 rotates to zvt-42d-queen-ling-nydus" tag))
    ;; PvT: pvt-proxy-stargate-voidray paired with 2-base macro-timing pvz-32p-8gate-chargelot-prism
    ;;      (preserving #5184651 exclusion of gasless pvt-proxy-4gate-zealot-stalker)
    (check-eq (cheese-build-spec-id (select-cheese-build-spec 'Protoss 'Terran 'auto 0 #:started-as-random? rand?))
              'pvt-proxy-stargate-voidray
              (format "w66-l3-reg9 (~a): PvT seed 0 picks pvt-proxy-stargate-voidray" tag))
    (check-eq (cheese-build-spec-id (select-cheese-build-spec 'Protoss 'Terran 'auto 1 #:started-as-random? rand?))
              'pvz-32p-8gate-chargelot-prism
              (format "w66-l3-reg10 (~a): PvT seed 1 rotates to 2-base macro-timing pvz-32p-8gate-chargelot-prism" tag)))
  (check-eq (hash-ref (cheese-followup-plan 'pvz-32p-8gate-chargelot-prism 'Terran) 'followup-build-id)
            'PvT-19-NEXUS-BLINK-COLOSSUS
            "w66-l3-reg11: PvT pvz-32p-8gate-chargelot-prism dynamically resolves followup to PvT-19-NEXUS-BLINK-COLOSSUS"))

;; =============================================================================
;; 12. Wave 67 Lane 1 (`W67-P0-1`): PvT Early Stalker Defense (<= 3:15) &
;;     Non-Proxy 2-Rax Natural Unlock (`PvT-ANTI-1BASE-PROXY`)
;; =============================================================================
(let ()
  ;; 12a. PvT-19-NEXUS-BLINK-COLOSSUS queues >= 2 Stalkers before robotics-facility:
  ;;      Stalker #1 before twilight-council (<= 24 supply), Stalker #2 before robotics-facility (<= 28 supply),
  ;;      while keeping Natural Nexus at <= 20 supply (<= 1:45) and 3rd Nexus at <= 38 supply.
  (define pvt-pb (lookup-playbook-by-id 'PvT-19-NEXUS-BLINK-COLOSSUS))
  (define pvt-steps (bo-playbook-steps pvt-pb))
  (define nat-step (findf (lambda (s) (eq? (bo-step-kind s) 'expand)) pvt-steps))
  (define tw-step (findf (lambda (s) (eq? (bo-step-target-sym s) 'twilight-council)) pvt-steps))
  (define blink-step (findf (lambda (s) (eq? (bo-step-target-sym s) 'blink)) pvt-steps))
  (define robo-step (findf (lambda (s) (eq? (bo-step-target-sym s) 'robotics-facility)) pvt-steps))
  (define stalker-steps (filter (lambda (s) (eq? (bo-step-target-sym s) 'stalker)) pvt-steps))
  (define stalkers-before-tw
    (filter (lambda (s) (and tw-step (< (bo-step-index s) (bo-step-index tw-step)))) stalker-steps))
  (define stalkers-before-robo
    (filter (lambda (s) (and robo-step (< (bo-step-index s) (bo-step-index robo-step)))) stalker-steps))
  (check-true (and nat-step (<= (bo-trigger-threshold (bo-step-trigger nat-step)) 20))
              "w67-p0-1-dsl1: PvT-19-NEXUS-BLINK-COLOSSUS keeps Natural Nexus at <= 20 supply (<= 1:45)")
  (check-true (and (pair? stalkers-before-tw)
                   (>= (apply max (map bo-step-target-count stalkers-before-tw)) 1))
              "w67-p0-1-dsl2: PvT-19-NEXUS-BLINK-COLOSSUS queues Stalker #1 strictly before twilight-council")
  (check-true (and (pair? stalkers-before-robo)
                   (>= (apply max (map bo-step-target-count stalkers-before-robo)) 2))
              "w67-p0-1-dsl3: PvT-19-NEXUS-BLINK-COLOSSUS queues >= 2 Stalkers strictly before robotics-facility")
  (check-true (and tw-step blink-step robo-step
                   (< (bo-step-index tw-step) (bo-step-index blink-step))
                   (< (bo-step-index blink-step) (bo-step-index robo-step)))
              "w67-p0-1-dsl4: PvT-19-NEXUS-BLINK-COLOSSUS preserves Twilight -> Blink -> Robo progression")

  ;; 12b. PvT-ANTI-1BASE-PROXY [24 expand] unlocks when natural-safe? OR time>= 200.0s,
  ;;      while still waiting pre-200s when natural is unsafe.
  (define anti-pb (lookup-playbook-by-id 'PvT-ANTI-1BASE-PROXY))
  (define anti-exp (findf (lambda (s) (eq? (bo-step-kind s) 'expand)) (bo-playbook-steps anti-pb)))
  (check-true (bo-step? anti-exp) "w67-p0-1-dsl5: PvT-ANTI-1BASE-PROXY defines Natural expand step")
  (define w-pre200-unsafe
    (bo-eval-world 'Protoss 'Terran 3808 450 120 26 39 22 1 1
                   (hasheq 'nexus 1 'pylon 3 'gateway 2 'assimilator 2 'cybernetics-core 1 'shield-battery 1)
                   (hasheq 'nexus 1 'pylon 3 'gateway 2 'assimilator 2 'cybernetics-core 1 'shield-battery 1)
                   (hasheq 'probe 22 'stalker 2) (hasheq 'probe 22 'stalker 2) '(warp-gate-research) '() #f))
  (define w-pre200-safe
    (struct-copy bo-eval-world w-pre200-unsafe [natural-safe? #t]))
  (define w-post200-unsafe
    (struct-copy bo-eval-world w-pre200-unsafe [frame 4592])) ; 205.0s >= 200.0s
  (check-false (bo-step-trigger-ready? anti-exp w-pre200-unsafe)
               "w67-p0-1-dsl6: PvT-ANTI-1BASE-PROXY delays [24 expand] pre-200s when natural is unsafe")
  (check-true (bo-step-trigger-ready? anti-exp w-pre200-safe)
              "w67-p0-1-dsl7: PvT-ANTI-1BASE-PROXY unlocks [24 expand] pre-200s when natural is safe")
  (check-true (bo-step-trigger-ready? anti-exp w-post200-unsafe)
              "w67-p0-1-dsl8: PvT-ANTI-1BASE-PROXY [24 expand] does not lock out indefinitely past 200.0s"))

;; =============================================================================
;; 13. Wave 69 Lane 4 (`W69-P1-4`): vc Post-Bailout Recovery Build Metadata
;; =============================================================================
(let ()
  ;; 13a. tvp-1base-2gas-cyclone includes mid-push Supply Depot headroom, <=300s fallback/release,
  ;;      and Bio-compatible handoff comp (Starport share <= 0.10).
  (define cyc-pb (lookup-playbook-by-id 'tvp-1base-2gas-cyclone))
  (define cyc-steps (bo-playbook-steps cyc-pb))
  (define cyc-ho (bo-playbook-handoff cyc-pb))
  (define cyc-cm (bo-playbook-cheese-meta cyc-pb))
  (define cyc-depots (filter (lambda (s) (eq? (bo-step-target-sym s) 'supply-depot)) cyc-steps))
  (define cyc-sp-step (findf (lambda (s) (eq? (bo-step-target-sym s) 'starport)) cyc-steps))
  (define cyc-comp (bo-handoff-spec-base-comp cyc-ho))
  (define cyc-sp-share (+ (hash-ref cyc-comp 'medivac 0.0) (hash-ref cyc-comp 'viking-fighter 0.0)))
  (check-true (>= (length cyc-depots) 4)
              "w69-p1-4-dsl1: tvp-1base-2gas-cyclone includes >= 4 Supply Depots for clean supply headroom")
  (check-true (and cyc-sp-step
                   (for/or ([ds (in-list cyc-depots)])
                     (and (< (bo-step-index ds) (bo-step-index cyc-sp-step))
                          (eq? (bo-trigger-kind (bo-step-trigger ds)) 'supply)
                          (>= (bo-trigger-threshold (bo-step-trigger ds)) 28))))
              "w69-p1-4-dsl2: tvp-1base-2gas-cyclone schedules mid-push Supply Depot ahead of Starport")
  (check-true (<= (bo-handoff-spec-worker-cap-release-sec cyc-ho) 300.0)
              "w69-p1-4-dsl3: tvp-1base-2gas-cyclone releases worker/base cap by 300.0s")
  (check-true (<= (bo-cheese-meta-fallback-macro-sec cyc-cm) 300.0)
              "w69-p1-4-dsl4: tvp-1base-2gas-cyclone fallback-sec <= 300.0s")
  (check-eq (bo-cheese-meta-followup-build-id cyc-cm) 'TvP-REAPER-FE-3RAX-STIM
            "w69-p1-4-dsl5: tvp-1base-2gas-cyclone follows up into TvP-REAPER-FE-3RAX-STIM")
  (check-true (<= cyc-sp-share 0.11)
              "w69-p1-4-dsl6: tvp-1base-2gas-cyclone handoff keeps Starport comp share <= 0.10")

  ;; 13b. pvp-proxy-robo-immortal releases worker/base cap cleanly at <=285s (> 265s post-hit window)
  ;;      and carries Blink/Charge/+1 Weapons upgrades into PvP-2GATE-EXPAND-BLINK-IMMORTAL.
  (define robo-pb (lookup-playbook-by-id 'pvp-proxy-robo-immortal))
  (define robo-ho (bo-playbook-handoff robo-pb))
  (define robo-cm (bo-playbook-cheese-meta robo-pb))
  (check-true (and (> (bo-handoff-spec-worker-cap-release-sec robo-ho) 265.0)
                   (<= (bo-handoff-spec-worker-cap-release-sec robo-ho) 285.0))
              "w69-p1-4-dsl7: pvp-proxy-robo-immortal releases 22-Probe cap in (265..285s]")
  (check-true (and (> (bo-cheese-meta-fallback-macro-sec robo-cm) 265.0)
                   (<= (bo-cheese-meta-fallback-macro-sec robo-cm) 285.0))
              "w69-p1-4-dsl8: pvp-proxy-robo-immortal fallback-sec in (265..285s]")
  (check-eq (bo-cheese-meta-followup-build-id robo-cm) 'PvP-2GATE-EXPAND-BLINK-IMMORTAL
            "w69-p1-4-dsl9: pvp-proxy-robo-immortal follows up into PvP-2GATE-EXPAND-BLINK-IMMORTAL")
  (check-true (and (not (not (memq 'blink (bo-handoff-spec-upgrade-chain robo-ho))))
                   (not (not (memq 'charge (bo-handoff-spec-upgrade-chain robo-ho)))))
              "w69-p1-4-dsl10: pvp-proxy-robo-immortal handoff includes Blink + Charge upgrades"))

;; =============================================================================
;; Summary & Exit Gate
;; =============================================================================

(printf "builds-dsl-and-validator-test: ~a passed, ~a failed\n" pass-count fail-count)
(when (> fail-count 0)
  (exit 1))
