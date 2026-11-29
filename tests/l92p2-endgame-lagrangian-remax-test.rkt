#lang racket/base

;; =============================================================================
;; Unit Tests: Phase-2 Endgame Depletion Horizon, Lagrangian Shadow-Price,
;; Orthogonal Tier-3 Counter-Remax & Maxout Queen Larva Reservoir
;; =============================================================================

(require rackunit
         rackunit/text-ui
         racket/list
         racket/math
         racket/set
         "../lib/perception/frame-perception.rkt"
         "../lib/plan/endgame-supply-cycling.rkt"
         "../lib/plan/macro-game-plan.rkt"
         "../lib/econ/escrow-engine.rkt"
         "../lib/plan/macro-ability-policy.rkt"
         "../lib/priority-macro-brain.rkt")

(define (mk-unit id sym x y [extra '()])
  (for/fold ([h (hasheq 'id id 'tag id 'unit-type sym 'type sym 'x x 'y y 'hp 100.0 'max-hp 100.0)])
            ([kv (in-list extra)])
    (hash-set h (car kv) (cdr kv))))

(define (goal-ids plan)
  (map endgame-goal-spec-id (endgame-split-map-plan-goal-specs plan)))

(define (find-goal plan sym)
  (findf (lambda (g) (eq? (endgame-goal-spec-id g) sym))
         (endgame-split-map-plan-goal-specs plan)))

(define l92p2-econ-suite
  (test-suite
   "Phase-2 Endgame Depletion Horizon, Lagrangian Shadow-Price & Orthogonal T3 Remax"

   ;; -------------------------------------------------------------------------
   ;; 1. Upgrade #1: Exact 83.0s / 79.0s Patch-Halving Depletion Pre-Expand
   ;; -------------------------------------------------------------------------
   (test-case "Upgrade #1: Race TownHall lead times (83s P/T, 79s Z) trigger 488.0 pre-expand"
     (check-= SC2-ENDGAME-TH-LEAD-SEC-PT 83.0 1e-6)
     (check-= SC2-ENDGAME-TH-LEAD-SEC-ZERG 79.0 1e-6)
     (check-= (race-townhall-half-deplete-lead-sec 'Protoss) 83.0 1e-6)
     (check-= (race-townhall-half-deplete-lead-sec 'Terran) 83.0 1e-6)
     (check-= (race-townhall-half-deplete-lead-sec 'Zerg) 79.0 1e-6)

     ;; At tau_half = 81.0s (below 83.0s P/T lead, above 79.0s Zerg lead) with modest 600M bank:
     (define p-at-81
       (plan-endgame-split-map-goals
        'Protoss
        #:active-bases 4
        #:total-bases 4
        #:minerals 600
        #:gas 300
        #:min-base-half-deplete-sec 81.0
        #:expiring-base-count 1))
     (define t-at-81
       (plan-endgame-split-map-goals
        'Terran
        #:active-bases 4
        #:total-bases 4
        #:minerals 600
        #:gas 300
        #:min-base-half-deplete-sec 81.0
        #:expiring-base-count 1))
     (define z-at-81
       (plan-endgame-split-map-goals
        'Zerg
        #:active-bases 4
        #:total-bases 4
        #:minerals 600
        #:gas 300
        #:min-base-half-deplete-sec 81.0
        #:expiring-base-count 1))
     (define z-at-78
       (plan-endgame-split-map-goals
        'Zerg
        #:active-bases 4
        #:total-bases 4
        #:minerals 600
        #:gas 300
        #:min-base-half-deplete-sec 78.5
        #:expiring-base-count 1))

     (check-true (endgame-split-map-plan-pre-expand-due? p-at-81))
     (check-equal? (endgame-split-map-plan-desired-total-bases p-at-81) 5)
     (check-= (endgame-goal-spec-priority (find-goal p-at-81 'nexus)) 488.0 1e-6)

     (check-true (endgame-split-map-plan-pre-expand-due? t-at-81))
     (check-= (endgame-goal-spec-priority (find-goal t-at-81 'command-center)) 488.0 1e-6)

     ;; Zerg waits until <= 79.0s, then fires Hatchery #5 at 488.0!
     (check-false (endgame-split-map-plan-pre-expand-due? z-at-81))
     (check-true (endgame-split-map-plan-pre-expand-due? z-at-78))
     (check-= (endgame-goal-spec-priority (find-goal z-at-78 'hatchery)) 488.0 1e-6)

     ;; Escrow engine & macro-game-plan threading of #:min-base-half-deplete-sec
     (check-= (compute-expansion-escrow-priority 470.0 #:race 'Protoss #:min-base-half-deplete-sec 82.0)
              488.0 1e-6)
     (check-= (compute-expansion-escrow-priority 470.0 #:race 'Zerg #:min-base-half-deplete-sec 82.0)
              470.0 1e-6)
     (check-= (compute-expansion-escrow-priority 470.0 #:race 'Zerg #:min-base-half-deplete-sec 78.0)
              488.0 1e-6)

     (define gp-exp
       (build-macro-game-plan
        #:race 'Terran
        #:enemy-race 'Zerg
        #:frame 14000
        #:workers 42
        #:active-bases 4
        #:total-bases 4
        #:army-supply 80
        #:enemy-threat-supply 0
        #:under-attack? #f
        #:supply-used 145
        #:minerals 500
        #:gas 300
        #:min-base-half-deplete-sec 80.0))
     (check-true (>= (macro-game-plan-target-bases gp-exp) 5))
     (check-true (>= (macro-game-plan-expand-urgency gp-exp) 1.35))

     (define flow-exp
       (compute-flow-balance
        #:plan #f
        #:race 'Protoss
        #:minerals 450
        #:gas 250
        #:workers 36
        #:active-bases 4
        #:total-bases 4
        #:mineral-harvesters 28
        #:gas-harvesters 8
        #:ready-bldg-counts (hasheq 'nexus 4 'assimilator 4)
        #:total-bldg-counts (hasheq 'nexus 4 'assimilator 4)
        #:min-base-half-deplete-sec 80.0))
     (check-true (escrow-flow-report-need-expansion? flow-exp)))

   ;; -------------------------------------------------------------------------
   ;; 2. Upgrade #2: Dynamic Shadow-Price lambda_gas & Smoothstep mu_sup Lagrangian
   ;; -------------------------------------------------------------------------
   (test-case "Upgrade #2: Dynamic lambda_gas flips cleanly between 2500M/300G and 500M/2200G"
     (define lam-min-rich (compute-dynamic-gas-shadow-price 2500.0 300.0))
     (define lam-gas-rich (compute-dynamic-gas-shadow-price 500.0 2200.0))
     (define lam-split-600-2000 (compute-dynamic-gas-shadow-price 600.0 2000.0))
     (define lam-with-rates
       (compute-dynamic-gas-shadow-price 400.0 200.0 #:mineral-rate 20.0 #:gas-rate 5.0))
     (check-= lam-min-rich 4.0 1e-6)
     (check-= lam-gas-rich 0.6 1e-6)
     (check-= lam-split-600-2000 0.6 1e-6)
     ;; (400 + 60*20) / max(200, 200 + 60*5) = 1600 / 500 = 3.2
     (check-= lam-with-rates 3.2 1e-6)

     ;; Hermite smoothstep supply-pinch multiplier 3t^2 - 2t^3 on [176, 198]
     (check-= (compute-supply-pinch-multiplier 160.0) 0.0 1e-6)
     (check-= (compute-supply-pinch-multiplier 176.0) 0.0 1e-6)
     (check-= (compute-supply-pinch-multiplier 187.0) 0.5 1e-6)
     (check-= (compute-supply-pinch-multiplier 198.0) 1.0 1e-6)
     (check-= (compute-supply-pinch-multiplier 200.0) 1.0 1e-6)
     (check-true (< (compute-supply-pinch-multiplier 180.0)
                    (compute-supply-pinch-multiplier 192.0)))

     ;; Balanced below 176 supply -> exact 0.0
     (check-= (score-unit-endgame-lagrangian 'marine #:supply-used 120.0 #:minerals 400.0 #:gas 200.0)
              0.0 1e-6)
     (check-= (score-unit-endgame-lagrangian 'ultralisk #:supply-used 150.0 #:minerals 600.0 #:gas 350.0)
              0.0 1e-6)

     ;; Near 200 supply (balanced bank): strongly penalizes T1 clutter, boosts T3
     (define ling-near-200
       (score-unit-endgame-lagrangian 'zergling #:supply-used 198.0 #:minerals 1200.0 #:gas 700.0))
     (define ultra-near-200
       (score-unit-endgame-lagrangian 'ultralisk #:supply-used 198.0 #:minerals 1200.0 #:gas 700.0))
     (check-true (< ling-near-200 -20.0))
     (check-true (> ultra-near-200 12.0))

     ;; Gas-starved 2500M / 300G -> boosts mineral-only zergling/zealot/hellbat, penalizes gas-dense
     (for ([m-unit (in-list '(zergling zealot hellbat))])
       (define sc (score-unit-endgame-lagrangian m-unit #:supply-used 188.0 #:minerals 2500.0 #:gas 300.0))
       (check-true (> sc 15.0))
       (check-true (<= -45.0 sc 45.0)))
     (check-true (< (score-unit-endgame-lagrangian 'viper #:supply-used 180.0 #:minerals 2500.0 #:gas 300.0) 0.0))

     ;; Mined-out mineral-starved / gas-rich 600M / 2000G (and 500M / 2200G) split map ->
     ;; boosts archon, high-templar, viper, infestor, ghost, ravager and penalizes mineral-only!
     (for ([g-unit (in-list '(archon high-templar viper infestor ghost ravager))])
       (define sc-split
         (score-unit-endgame-lagrangian g-unit #:supply-used 192.0 #:minerals 600.0 #:gas 2000.0))
       (check-true (> sc-split 15.0))
       (check-true (<= sc-split 45.0)))
     (check-true (<= (score-unit-endgame-lagrangian 'zealot #:supply-used 196.0 #:minerals 500.0 #:gas 2200.0)
                     -40.0)))

   (test-case "Upgrade #2: Gas-rich / mineral-poor (<500M, >=1200G) prioritizes gas-dense morphs in cycling & Brain"
     ;; Backward-compatible 1.5 default when omitted, dynamic when minerals/gas or #:gas-shadow-weight given
     (check-= (unit-value-per-supply 'viper) (/ (+ 100.0 (* 1.5 200.0)) 3.0) 1e-6)
     (check-= (unit-value-per-supply 'viper #:gas-shadow-weight 3.0) (/ (+ 100.0 (* 3.0 200.0)) 3.0) 1e-6)
     (check-= (unit-value-per-supply 'viper #:minerals 500.0 #:gas 2200.0)
              (/ (+ 100.0 (* 0.6 200.0)) 3.0) 1e-6)

     ;; Protoss at 196/200 with 250M / 1500G (cannot afford 350M Carrier, CAN afford HT/Archon!)
     (define p-clutter
       (for/list ([i (in-range 8)]) (mk-unit (+ 3000 i) 'zealot 70.0 70.0)))
     (define p-gas-rich-dir
       (evaluate-maxout-supply-cycling
        'Protoss
        #:supply-used 196.0
        #:minerals 250.0
        #:gas 1500.0
        #:ally-units p-clutter
        #:ally-ths (list (mk-unit 50 'nexus 32.0 32.0))
        #:enemy-base-pts (list '(155.0 . 155.0))
        #:desired-t3-units '(carrier colossus)
        #:ready-bldg-counts (hasheq 'fleet-beacon 1 'robotics-bay 1 'templar-archive 1)))
     (check-true (maxout-cycling-directive-active? p-gas-rich-dir))
     ;; Prioritizes archon / high-templar without blocking on unaffordable 350M Carrier or 300M Colossus!
     (check-not-false (or (memq 'archon (maxout-cycling-directive-blocked-t3-units p-gas-rich-dir))
                          (memq 'high-templar (maxout-cycling-directive-blocked-t3-units p-gas-rich-dir))))
     (check-false (memq 'carrier (maxout-cycling-directive-blocked-t3-units p-gas-rich-dir)))

     ;; Priority Macro Brain integration at supply-used = 188:
     ;; Mineral-poor / gas-rich (300M / 1600G) schedules gas-dense High Templar / Viper without blocking on Carrier / Ultralisk
     (reset-macro-escrow-tracker!)
     (define ws-z-gas-rich
       (make-macro-world-state
        #:race 'Zerg
        #:enemy-race 'Terran
        #:frame 18000
        #:minerals 220
        #:gas 1600
        #:supply-used 188
        #:supply-cap 200
        #:supply-left 12
        #:workers 62
        #:active-bases 5
        #:gas-harvesters 18
        #:mineral-harvesters 44
        #:ready-building-counts (hasheq 'hatchery 4 'hive 1 'spawning-pool 1 'infestation-pit 1
                                        'ultralisk-cavern 1 'extractor 6)
        #:total-building-counts (hasheq 'hatchery 4 'hive 1 'spawning-pool 1 'infestation-pit 1
                                        'ultralisk-cavern 1 'extractor 6)
        #:unit-counts (hasheq 'drone 62 'queen 5 'zergling 30 'hydralisk 16 'ultralisk 2)
        #:open-facility-slots (hasheq 'larva 8 'townhall 2 'worker 5)
        #:army-supply 116
        #:enemy-unit-counts (hasheq 'siege-tank 6 'marine 20)))
     (define dec-z-gas-rich (step-priority-macro-brain ws-z-gas-rich))
     (define acts-z-gas-rich (macro-brain-decision-scheduled-actions dec-z-gas-rich))
     ;; Viper (100M/200G) or Infestor (100M/150G) trains immediately at 220M/1600G without Ultralisk (275M) escrow-locking!
     (check-true (or (not (not (member '(train viper) acts-z-gas-rich)))
                     (not (not (member '(train infestor) acts-z-gas-rich))))))

   ;; -------------------------------------------------------------------------
   ;; 3. Upgrade #4A: Pre-Unlocked Orthogonal Tier-3 Tech-Switch & <165 Remax
   ;; -------------------------------------------------------------------------
   (test-case "Upgrade #4A: Pre-unlocks dormant orthogonal T3 at >=190 sup (or >=180 hinted) & flips remax weights across all 3 races"
     ;; Zerg on Greater Spire -> pre-unlocks Ultralisk Cavern + Lurker Den; on Ultralisk Cavern -> Spire/Greater Spire
     (define z-ortho-gnd
       (plan-endgame-split-map-goals
        'Zerg
        #:active-bases 5 #:total-bases 5
        #:minerals 2300 #:gas 1100 #:supply-used 194 #:workers 64
        #:ready-bldg-counts (hasheq 'hive 1 'greater-spire 1 'spire 1 'hydralisk-den 1)
        #:total-bldg-counts (hasheq 'hive 1 'greater-spire 1 'spire 1 'hydralisk-den 1)))
     (check-not-false (memq 'ultralisk-cavern (goal-ids z-ortho-gnd)))
     (check-not-false (memq 'lurker-den (goal-ids z-ortho-gnd)))

     (define z-ortho-air
       (plan-endgame-split-map-goals
        'Zerg
        #:active-bases 5 #:total-bases 5
        #:minerals 1700 #:gas 850 #:supply-used 182 #:workers 64
        #:enemy-anti-counter-hint 'orthogonal-air-t3
        #:ready-bldg-counts (hasheq 'hive 1 'ultralisk-cavern 1 'lurker-den 1)
        #:total-bldg-counts (hasheq 'hive 1 'ultralisk-cavern 1 'lurker-den 1)))
     (check-not-false (memq 'spire (goal-ids z-ortho-air)))

     ;; Protoss orthogonal pair: Fleet Beacon -> Robo Bay + Templar Archive/Dark Shrine; Ground T3 -> 2nd Stargate + Fleet Beacon
     (define p-ortho-gnd
       (plan-endgame-split-map-goals
        'Protoss
        #:active-bases 5 #:total-bases 5
        #:minerals 2300 #:gas 1100 #:supply-used 192 #:workers 66
        #:ready-bldg-counts (hasheq 'cybernetics-core 1 'stargate 2 'fleet-beacon 1 'robotics-facility 1 'twilight-council 1)
        #:total-bldg-counts (hasheq 'cybernetics-core 1 'stargate 2 'fleet-beacon 1 'robotics-facility 1 'twilight-council 1)))
     (check-not-false (memq 'robotics-bay (goal-ids p-ortho-gnd)))
     (check-not-false (memq 'templar-archive (goal-ids p-ortho-gnd)))

     (define p-ortho-air
       (plan-endgame-split-map-goals
        'Protoss
        #:active-bases 5 #:total-bases 5
        #:minerals 1700 #:gas 900 #:supply-used 184 #:workers 66
        #:enemy-anti-counter-hint 'orthogonal-air-t3
        #:ready-bldg-counts (hasheq 'cybernetics-core 1 'robotics-facility 2 'robotics-bay 1 'templar-archive 1 'stargate 1)
        #:total-bldg-counts (hasheq 'cybernetics-core 1 'robotics-facility 2 'robotics-bay 1 'templar-archive 1 'stargate 1)))
     (check-not-false (memq 'fleet-beacon (goal-ids p-ortho-air)))
     (check-equal? (endgame-goal-spec-target-count (find-goal p-ortho-air 'stargate)) 2)

     ;; Terran orthogonal pair: Fusion Core -> Ghost Academy + Armory; Ghost/Armory -> Starport + Fusion Core
     (define t-ortho-gnd
       (plan-endgame-split-map-goals
        'Terran
        #:active-bases 5 #:total-bases 5
        #:minerals 2300 #:gas 1050 #:supply-used 193 #:workers 58
        #:ready-bldg-counts (hasheq 'barracks 8 'factory 2 'starport 2 'fusion-core 1)
        #:total-bldg-counts (hasheq 'barracks 8 'factory 2 'starport 2 'fusion-core 1)))
     (check-not-false (memq 'ghost-academy (goal-ids t-ortho-gnd)))
     (check-not-false (memq 'armory (goal-ids t-ortho-gnd)))

     (define t-ortho-air
       (plan-endgame-split-map-goals
        'Terran
        #:active-bases 5 #:total-bases 5
        #:minerals 1700 #:gas 850 #:supply-used 183 #:workers 58
        #:enemy-anti-counter-hint 'orthogonal-air-t3
        #:ready-bldg-counts (hasheq 'barracks 8 'factory 2 'ghost-academy 1 'armory 1 'starport 1)
        #:total-bldg-counts (hasheq 'barracks 8 'factory 2 'ghost-academy 1 'armory 1 'starport 1)))
     (check-not-false (memq 'fusion-core (goal-ids t-ortho-air)))
     (check-true (>= (endgame-goal-spec-target-count (find-goal t-ortho-air 'starport)) 2))

     ;; Post-200v200 Remax (< 165 supply) weight switch across all 3 races in build-macro-game-plan:
     (define z-remax-base
       (build-macro-game-plan
        #:race 'Zerg #:enemy-race 'Protoss #:frame 18000 #:workers 62 #:active-bases 5 #:total-bases 5
        #:army-supply 60 #:enemy-threat-supply 0 #:under-attack? #f #:supply-used 130 #:minerals 2000 #:gas 1200
        #:ready-bldg-counts (hasheq 'hive 1 'ultralisk-cavern 1 'lurker-den 1 'greater-spire 1)))
     (define z-remax-gnd
       (build-macro-game-plan
        #:race 'Zerg #:enemy-race 'Protoss #:frame 18000 #:workers 62 #:active-bases 5 #:total-bases 5
        #:army-supply 60 #:enemy-threat-supply 0 #:under-attack? #f #:supply-used 130 #:minerals 2000 #:gas 1200
        #:ready-bldg-counts (hasheq 'hive 1 'ultralisk-cavern 1 'lurker-den 1 'greater-spire 1)
        #:enemy-anti-counter-hint 'orthogonal-ground-t3))
     (check-true (> (+ (macro-game-plan-comp-weight z-remax-gnd 'ultralisk)
                       (macro-game-plan-comp-weight z-remax-gnd 'lurker))
                    (+ (macro-game-plan-comp-weight z-remax-base 'ultralisk)
                       (macro-game-plan-comp-weight z-remax-base 'lurker))))

     (define p-remax-base
       (build-macro-game-plan
        #:race 'Protoss #:enemy-race 'Terran #:frame 18000 #:workers 62 #:active-bases 5 #:total-bases 5
        #:army-supply 65 #:enemy-threat-supply 0 #:under-attack? #f #:supply-used 132 #:minerals 2000 #:gas 1200
        #:ready-bldg-counts (hasheq 'fleet-beacon 1 'stargate 2 'robotics-bay 1)))
     (define p-remax-air
       (build-macro-game-plan
        #:race 'Protoss #:enemy-race 'Terran #:frame 18000 #:workers 62 #:active-bases 5 #:total-bases 5
        #:army-supply 65 #:enemy-threat-supply 0 #:under-attack? #f #:supply-used 132 #:minerals 2000 #:gas 1200
        #:ready-bldg-counts (hasheq 'fleet-beacon 1 'stargate 2 'robotics-bay 1)
        #:enemy-anti-counter-hint 'orthogonal-air-t3))
     (check-true (> (+ (macro-game-plan-comp-weight p-remax-air 'carrier)
                       (macro-game-plan-comp-weight p-remax-air 'tempest))
                    (+ (macro-game-plan-comp-weight p-remax-base 'carrier)
                       (macro-game-plan-comp-weight p-remax-base 'tempest))))

     (define t-remax-base
       (build-macro-game-plan
        #:race 'Terran #:enemy-race 'Zerg #:frame 18000 #:workers 56 #:active-bases 5 #:total-bases 5
        #:army-supply 68 #:enemy-threat-supply 0 #:under-attack? #f #:supply-used 134 #:minerals 2000 #:gas 1200
        #:ready-bldg-counts (hasheq 'fusion-core 1 'starport 2 'starport-techlab 1 'ghost-academy 1 'armory 1)))
     (define t-remax-air
       (build-macro-game-plan
        #:race 'Terran #:enemy-race 'Zerg #:frame 18000 #:workers 56 #:active-bases 5 #:total-bases 5
        #:army-supply 68 #:enemy-threat-supply 0 #:under-attack? #f #:supply-used 134 #:minerals 2000 #:gas 1200
        #:ready-bldg-counts (hasheq 'fusion-core 1 'starport 2 'starport-techlab 1 'ghost-academy 1 'armory 1)
        #:enemy-anti-counter-hint 'orthogonal-air-t3))
     (check-true (> (macro-game-plan-comp-weight t-remax-air 'battlecruiser)
                    (macro-game-plan-comp-weight t-remax-base 'battlecruiser))))

   ;; -------------------------------------------------------------------------
   ;; 4. Upgrade #4B: 200/200 Multi-Hatchery Queen Larva Reservoir
   ;; -------------------------------------------------------------------------
   (test-case "Upgrade #4B: Injects all <19-larva Hatcheries incl. Macro Hatch at 200/200, orders by lowest larva, preempts creep"
     (define h-main  (hasheq 'id 101 'type 'hive     'x 32.0 'y 32.0 'build-progress 1.0 'buffs '() 'larva-count 9))
     (define h-macro (hasheq 'id 102 'type 'hatchery 'x 39.0 'y 34.0 'build-progress 1.0 'buffs '() 'larva-count 1))
     (define h-nat   (hasheq 'id 103 'type 'lair     'x 58.0 'y 32.0 'build-progress 1.0 'buffs '() 'larva-count 5))
     (define h-third (hasheq 'id 104 'type 'hatchery 'x 34.0 'y 66.0 'build-progress 1.0 'buffs '() 'larva-count 11))
     (define h-full  (hasheq 'id 105 'type 'hatchery 'x 72.0 'y 64.0 'build-progress 1.0 'buffs '() 'larva-count 19))

     ;; Case A: Only 2 Queens have >= 25e (including 1 mobile Queen 20t from Macro Hatch) at 198/200 supply;
     ;; total larva = 45 < 60 (12 * 5). Lowest-larva hatches (102=1, 103=5 or 101=9) get injected first,
     ;; 19-larva capped Hatchery 105 is skipped, and 25..40e Queens do NOT spend on Creep Tumors!
     (define q-mid   (hasheq 'id 201 'type 'queen 'x 36.0 'y 33.0 'energy 30.0))
     (define q-creep (hasheq 'id 202 'type 'queen 'x 54.0 'y 35.0 'energy 32.0))
     (define q-dry   (hasheq 'id 203 'type 'queen 'x 72.0 'y 63.0 'energy 40.0))
     (define dec-scarce
       (plan-zerg-queen-macro-abilities
        #:queens (list q-mid q-creep q-dry)
        #:hatcheries (list h-main h-macro h-nat h-third h-full)
        #:loop 16000
        #:supply-used 198.0
        #:active-tumor-count 4))
     (define pairs-scarce (zerg-queen-ability-decision-inject-pairs dec-scarce))
     ;; Macro Hatchery 102 (1 larva) is injected first, followed by Natural 103 (5 larva)!
     (check-equal? (cdr (first pairs-scarce)) 102)
     (check-equal? (cdr (second pairs-scarce)) 103)
     ;; Capped 19-larva Hatchery 105 is NEVER injected even though Queen 203 has 40e right next to it!
     (check-false (memv 105 (map cdr pairs-scarce)))
     ;; Because uninjected <19-larva Hatcheries (101, 104) remain while total larva (45) < 60,
     ;; Queen 203 (40e < 50e) holds energy for Inject instead of burning 25e on a Creep Tumor!
     (check-pred null? (zerg-queen-ability-decision-creep-queen-tags dec-scarce))

     ;; Case B: At full 200/200 maxout with 5 Queens across 5 <19-larva Hatcheries (incl. Macro Hatch),
     ;; ALL 5 Hatcheries receive inject-larva without pausing!
     (define h5-open (hash-set h-full 'larva-count 4))
     (define all-5-queens
       (list (hasheq 'id 211 'type 'queen 'x 33.0 'y 32.0 'energy 28.0)
             (hasheq 'id 212 'type 'queen 'x 40.0 'y 34.0 'energy 28.0)
             (hasheq 'id 213 'type 'queen 'x 59.0 'y 32.0 'energy 28.0)
             (hasheq 'id 214 'type 'queen 'x 35.0 'y 66.0 'energy 28.0)
             (hasheq 'id 215 'type 'queen 'x 73.0 'y 64.0 'energy 28.0)))
     (define dec-200
       (plan-zerg-queen-macro-abilities
        #:queens all-5-queens
        #:hatcheries (list h-main h-macro h-nat h-third h5-open)
        #:loop 18000
        #:supply-used 200.0
        #:active-tumor-count 8))
     (define pairs-200 (zerg-queen-ability-decision-inject-pairs dec-200))
     (check-equal? (length pairs-200) 5)
     ;; Ordered strictly by lowest nearby larva count: 102(1), 105(4), 103(5), 101(9), 104(11)
     (check-equal? (map cdr pairs-200) '(102 105 103 101 104)))))

(define failures (run-tests l92p2-econ-suite))
(unless (zero? failures)
  (exit 1))
(printf "l92p2-endgame-lagrangian-remax-test: ALL TESTS PASSED\n")
