#lang racket/base

;; =============================================================================
;; `tests/l96-macro-counters-and-pvp-test.rkt`
;; Macro Counter-Composition, Anti-Armored Rush, Pure-Tempest Mobility,
;; 1-Base Oversaturation Expand, & Attribute Counter Suppression Exemption Tests
;; =============================================================================

(require racket/list
         "../lib/econ-ledger.rkt"
         "../lib/plan/macro-game-plan.rkt"
         "../lib/priority-macro-brain.rkt")

(define passed 0)
(define failed 0)

(define (check! ok? msg)
  (if ok?
      (begin
        (set! passed (add1 passed))
        (printf "  [PASS] ~a\n" msg))
      (begin
        (set! failed (add1 failed))
        (eprintf "  [FAIL] ~a\n" msg))))

(define (cat-ht dec)
  (define sched (macro-brain-decision-priority-schedule dec))
  (if (priority-schedule-result? sched)
      (priority-schedule-result-category-utilities sched)
      (hasheq)))

(define (decision-trace dec)
  (define ht (cat-ht dec))
  (if (hash? ht) (hash-ref ht 'decision-trace '()) '()))

(define (cand-u dec sym)
  (define hit (findf (lambda (e) (eq? (priority-decision-entry-id e) sym))
                     (decision-trace dec)))
  (if hit (priority-decision-entry-utility-score hit) -1.0))

(define (suppressed-syms dec)
  (define ht (cat-ht dec))
  (if (hash? ht) (hash-ref ht 'suppressed-non-counter-units '()) '()))

(define (sched-syms dec)
  (macro-brain-decision-scheduled-ids dec))

(printf "=== Macro Counter-Composition & PvP/PvT Regression Suite ===\n")

;; =============================================================================
;; 1. Pure Helpers & Game-Plan Counter Composition (`lib/plan/macro-game-plan.rkt`)
;; =============================================================================
(let ()
  ;; 1a: Surplus Queen combat count, sustain ground thresholds, & Ghost target
  (define u3q (hasheq 'queen 3 'zergling 12))
  (define u6q (hasheq 'queen 6 'roach 4))
  (define u8q-lr (hasheq 'queen 8 'zergling 20 'roach 8))
  (define u10q (hasheq 'queen 10 'zergling 8))
  (define u24q (hasheq 'queen 24))
  (check! (and (= (enemy-surplus-queen-combat-cnt u3q) 0)
               (not (enemy-sustained-bio-caster-ground? u3q))
               (not (enemy-high-sustain-ground-mass? u3q))
               (= (terran-anti-sustain-ghost-target u3q 0) 0)
               (not (enemy-high-sustain-ground-mass? u8q-lr))
               (= (terran-anti-sustain-ghost-target u8q-lr 0) 0)
               (= (enemy-surplus-queen-combat-cnt u6q) 3)
               (enemy-sustained-bio-caster-ground? u6q)
               (not (enemy-high-sustain-ground-mass? u6q))
               (= (enemy-surplus-queen-combat-cnt u10q) 7)
               (enemy-sustained-bio-caster-ground? u10q)
               (enemy-high-sustain-ground-mass? u10q)
               (= (terran-anti-sustain-ghost-target u10q 0) 4)
               (= (terran-anti-sustain-ghost-target u24q 0) 8))
          "1a. Surplus Queen count (>3), sustain dominance (>=10 or >=8 w/ >=60% share), and Ghost target scale accurately")

  ;; 1b: Attribute-driven counter suppression exemption across Light / Armored / Caster & AA-root guard
  (define e-light (hasheq 'marine 12 'medivac 1))
  (define e-few-light (hasheq 'marine 3))
  (define e-armored (hasheq 'marauder 5 'siege-tank 2))
  (define e-casters (hasheq 'queen 8))
  (define e-cap-air-tanks (hasheq 'battlecruiser 2 'siege-tank 2))
  (check! (and (counter-role-exempt-from-suppression? 'Zerg 'baneling e-light)
               (counter-role-exempt-from-suppression? 'Terran 'hellbat e-light)
               (counter-role-exempt-from-suppression? 'Protoss 'colossus e-light)
               (counter-role-exempt-from-suppression? 'Protoss 'high-templar e-light)
               (not (counter-role-exempt-from-suppression? 'Zerg 'baneling e-few-light))
               (counter-role-exempt-from-suppression? 'Protoss 'immortal e-armored)
               (counter-role-exempt-from-suppression? 'Zerg 'ravager e-armored)
               (counter-role-exempt-from-suppression? 'Zerg 'lurker e-armored)
               (counter-role-exempt-from-suppression? 'Terran 'ghost e-casters)
               (counter-role-exempt-from-suppression? 'Protoss 'archon e-casters)
               (counter-role-exempt-from-suppression? 'Zerg 'lurker e-casters)
               ;; AA-root guard: with opp-cap-air-override?=#t, 0 Spire, and <225M/275G, do not exempt ground gas morphs
               (not (counter-role-exempt-from-suppression?
                     'Zerg 'ravager e-cap-air-tanks
                     #:opp-cap-air-override? #t #:total-bldg-counts (hasheq 'lair 1) #:minerals 210 #:gas 210))
               (counter-role-exempt-from-suppression?
                'Zerg 'ravager e-cap-air-tanks
                #:opp-cap-air-override? #t #:total-bldg-counts (hasheq 'lair 1 'spire 1) #:minerals 210 #:gas 210))
          "1b. counter-role-exempt-from-suppression? honors Light/Armored/Caster SC2 attributes and AA-root gas protection")

  ;; 1c: Anti-Armored rush Robotics Facility unlock helper
  (check! (and (protoss-anti-armored-rush-robo-ready?
                (hasheq 'cybernetics-core 1) (hasheq 'cybernetics-core 1) (hasheq 'stalker 1 'zealot 1))
               (protoss-anti-armored-rush-robo-ready?
                (hasheq 'cybernetics-core 1) (hasheq 'cybernetics-core 1 'shield-battery 1) (hasheq 'stalker 1))
               (not (protoss-anti-armored-rush-robo-ready?
                     (hasheq 'cybernetics-core 1) (hasheq 'cybernetics-core 1) (hasheq 'stalker 1)))
               (not (protoss-anti-armored-rush-robo-ready?
                     (hasheq) (hasheq 'cybernetics-core 1 'shield-battery 1) (hasheq 'stalker 2))))
          "1c. protoss-anti-armored-rush-robo-ready? unlocks at CyberCore ready + (>=2 GW units or >=1 ShieldBattery)")

  ;; 1d: Pure outranging kiter air helper (Tempests without slow capital ships)
  (check! (and (enemy-pure-outranging-kiter-air? (hasheq 'tempest 1 'stalker 4) 1)
               (enemy-pure-outranging-kiter-air? (hasheq 'tempest 3) 3)
               (not (enemy-pure-outranging-kiter-air? (hasheq 'tempest 2) 3))
               (not (enemy-pure-outranging-kiter-air? (hasheq 'tempest 3 'carrier 1) 1))
               (not (enemy-pure-outranging-kiter-air? (hasheq 'tempest 2 'battlecruiser 1) 1))
               (not (enemy-pure-outranging-kiter-air? (hasheq 'tempest 2 'brood-lord 1) 1)))
          "1d. enemy-pure-outranging-kiter-air? distinguishes pure Tempests from Carrier/BC/BroodLord fleets")

  ;; 1e: 1-base oversaturated hold release helper
  (check! (and (one-base-oversaturated-hold-release?
                #:active-bases 1 #:total-bases 1 #:workers 26 #:army-supply 14
                #:enemy-threat-supply 6 #:under-attack? #f)
               (not (one-base-oversaturated-hold-release?
                     #:active-bases 1 #:total-bases 1 #:workers 26 #:army-supply 14
                     #:enemy-threat-supply 6 #:under-attack? #t))
               (not (one-base-oversaturated-hold-release?
                     #:active-bases 1 #:total-bases 1 #:workers 20 #:army-supply 14
                     #:enemy-threat-supply 0 #:under-attack? #f))
               (not (one-base-oversaturated-hold-release?
                     #:active-bases 1 #:total-bases 1 #:workers 26 #:army-supply 8
                     #:enemy-threat-supply 0 #:under-attack? #f))
               (not (one-base-oversaturated-hold-release?
                     #:active-bases 2 #:total-bases 2 #:workers 32 #:army-supply 18
                     #:enemy-threat-supply 0 #:under-attack? #f)))
          "1e. one-base-oversaturated-hold-release? enforces 1-base, >=24w, >=12 army, peaceful, and threat coverage")

  ;; 1f: build-macro-game-plan counter-composition weights & tech roots vs 12 enemy Queens across P / Z / T
  (define p-q-plan
    (build-macro-game-plan
     #:race 'Protoss #:enemy-race 'Zerg #:frame 9000 #:supply-used 90 #:workers 46
     #:active-bases 3 #:total-bases 3 #:minerals 300 #:gas 200 #:army-supply 36 #:enemy-threat-supply 16 #:under-attack? #f
     #:ready-bldg-counts (hasheq 'nexus 3 'cybernetics-core 1 'robotics-facility 1 'twilight-council 1)
     #:total-bldg-counts (hasheq 'nexus 3 'cybernetics-core 1 'robotics-facility 1 'twilight-council 1)
     #:unit-counts (hasheq 'probe 46 'stalker 8 'immortal 2 'zealot 4)
     #:enemy-unit-counts (hasheq 'queen 12 'zergling 10)))
  (define z-q-plan
    (build-macro-game-plan
     #:race 'Zerg #:enemy-race 'Zerg #:frame 9000 #:supply-used 96 #:workers 50
     #:active-bases 3 #:total-bases 3 #:minerals 300 #:gas 200 #:army-supply 40 #:enemy-threat-supply 16 #:under-attack? #f
     #:ready-bldg-counts (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'roach-warren 1 'hydralisk-den 1)
     #:total-bldg-counts (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'roach-warren 1 'hydralisk-den 1)
     #:unit-counts (hasheq 'drone 50 'queen 4 'roach 12 'hydralisk 6)
     #:enemy-unit-counts (hasheq 'queen 12 'roach 4)))
  (define t-q-plan
    (build-macro-game-plan
     #:race 'Terran #:enemy-race 'Zerg #:frame 9000 #:supply-used 92 #:workers 46
     #:active-bases 3 #:total-bases 3 #:minerals 300 #:gas 200 #:army-supply 38 #:enemy-threat-supply 16 #:under-attack? #f
     #:ready-bldg-counts (hasheq 'orbital-command 3 'barracks 3 'factory 1 'starport 1)
     #:total-bldg-counts (hasheq 'orbital-command 3 'barracks 3 'factory 1 'starport 1)
     #:unit-counts (hasheq 'scv 46 'marine 14 'marauder 4 'siege-tank 2)
     #:enemy-unit-counts (hasheq 'queen 12 'zergling 8)))
  (check! (and (>= (macro-game-plan-comp-weight p-q-plan 'colossus) 0.16)
               (<= (macro-game-plan-comp-weight p-q-plan 'zealot) 0.06)
               (memq 'robotics-bay (macro-game-plan-desired-tech-roots p-q-plan))
               (memq 'templar-archive (macro-game-plan-desired-tech-roots p-q-plan))
               (= (macro-game-plan-comp-weight z-q-plan 'roach) 0.0)
               (>= (macro-game-plan-comp-weight z-q-plan 'lurker) 0.18)
               (>= (macro-game-plan-comp-weight z-q-plan 'hydralisk) 0.22)
               (memq 'lurker-den (macro-game-plan-desired-tech-roots z-q-plan))
               (>= (macro-game-plan-comp-weight t-q-plan 'ghost) 0.12)
               (>= (macro-game-plan-comp-weight t-q-plan 'siege-tank) 0.16)
               (memq 'ghost-academy (macro-game-plan-desired-tech-roots t-q-plan)))
          "1f. build-macro-game-plan pivots P (Colossus/Templar), Z (Hydra/Lurker, 0 Roach), and T (Ghost/Tank) vs 12 Queens"))

;; =============================================================================
;; 2. Fix 1: Anti-Mass-Queen / Sustained-Caster Macro Brain Across P / Z / T
;; =============================================================================
(let ()
  ;; 2a: Protoss vs 12 Queens caps Zealot at 4 (<500M) and schedules Colossus + Extended Thermal Lance
  (reset-macro-escrow-tracker!)
  (define dp-col
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Protoss #:enemy-race 'Zerg #:frame 8400
      #:minerals 460 #:gas 360 #:supply-used 86 #:supply-cap 118 #:supply-left 32
      #:workers 46 #:active-bases 3 #:mineral-harvesters 34 #:gas-harvesters 12
      #:army-supply 34 #:enemy-threat-supply 18 #:under-attack? #f
      #:researched-upgrades '(warp-gate-research)
      #:ready-building-counts (hasheq 'nexus 3 'pylon 10 'warp-gate 5 'cybernetics-core 1
                                      'robotics-facility 1 'robotics-bay 1 'assimilator 6)
      #:total-building-counts (hasheq 'nexus 3 'pylon 10 'warp-gate 5 'cybernetics-core 1
                                      'robotics-facility 1 'robotics-bay 1 'assimilator 6)
      #:unit-counts (hasheq 'probe 46 'zealot 4 'stalker 6 'immortal 2 'colossus 1)
      #:enemy-unit-counts (hasheq 'queen 12 'zergling 8)
      #:open-facility-slots (hasheq 'townhall 3 'warp-gate 5 'robotics-facility 1 'robotics-bay 1))))
  (check! (and (not (memq 'zealot (sched-syms dp-col)))
               (not (not (memq 'colossus (sched-syms dp-col))))
               (not (not (memq 'extended-thermal-lance (sched-syms dp-col))))
               (>= (cand-u dp-col 'extended-thermal-lance) 646.0)
               (>= (cand-u dp-col 'colossus) 644.0))
          (format "2a. Protoss vs 12 Queens caps Zealot<=4 (<500M) and schedules Colossus + ThermalLance (sched=~s)"
                  (sched-syms dp-col)))

  ;; 2b: Protoss vs 12 Queens builds Templar Archive & High Templar (Feedback + Storm)
  (reset-macro-escrow-tracker!)
  (define dp-ta
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Protoss #:enemy-race 'Zerg #:frame 7600
      #:minerals 220 #:gas 230 #:supply-used 76 #:supply-cap 102 #:supply-left 26
      #:workers 42 #:active-bases 3 #:mineral-harvesters 30 #:gas-harvesters 12
      #:army-supply 28 #:enemy-threat-supply 16 #:under-attack? #f
      #:researched-upgrades '(warp-gate-research)
      #:ready-building-counts (hasheq 'nexus 3 'pylon 9 'warp-gate 4 'cybernetics-core 1
                                      'robotics-facility 1 'robotics-bay 1 'twilight-council 1 'assimilator 5)
      #:total-building-counts (hasheq 'nexus 3 'pylon 9 'warp-gate 4 'cybernetics-core 1
                                      'robotics-facility 1 'robotics-bay 1 'twilight-council 1 'assimilator 5)
      #:unit-counts (hasheq 'probe 42 'zealot 4 'stalker 6 'immortal 2)
      #:enemy-unit-counts (hasheq 'queen 12)
      #:open-facility-slots (hasheq 'townhall 3 'warp-gate 4 'robotics-facility 0 'twilight-council 0))))
  (reset-macro-escrow-tracker!)
  (define dp-ht
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Protoss #:enemy-race 'Zerg #:frame 8800
      #:minerals 280 #:gas 360 #:supply-used 84 #:supply-cap 114 #:supply-left 30
      #:workers 46 #:active-bases 3 #:mineral-harvesters 34 #:gas-harvesters 12
      #:army-supply 32 #:enemy-threat-supply 18 #:under-attack? #f
      #:researched-upgrades '(warp-gate-research)
      #:ready-building-counts (hasheq 'nexus 3 'pylon 10 'warp-gate 4 'cybernetics-core 1
                                      'robotics-facility 1 'robotics-bay 1 'twilight-council 1
                                      'templar-archive 1 'assimilator 6)
      #:total-building-counts (hasheq 'nexus 3 'pylon 10 'warp-gate 4 'cybernetics-core 1
                                      'robotics-facility 1 'robotics-bay 1 'twilight-council 1
                                      'templar-archive 1 'assimilator 6)
      #:unit-counts (hasheq 'probe 46 'zealot 4 'stalker 6 'immortal 2 'colossus 1)
      #:enemy-unit-counts (hasheq 'queen 14)
      #:open-facility-slots (hasheq 'townhall 3 'warp-gate 3 'robotics-facility 0 'templar-archive 1))))
  (check! (and (not (not (memq 'templar-archive (sched-syms dp-ta))))
               (not (not (memq 'psi-storm (sched-syms dp-ht))))
               (not (not (memq 'high-templar (sched-syms dp-ht))))
               (not (memq 'zealot (sched-syms dp-ht))))
          (format "2b. Protoss vs 12-14 Queens schedules TemplarArchive (ta=~s) -> PsiStorm + HighTemplar (ht=~s)"
                  (sched-syms dp-ta) (sched-syms dp-ht)))

  ;; 2c: Zerg vs 12 Queens caps Roach at 12 (<600M, HydraDen ready) and schedules LurkerDen + Hydralisk/Ravager
  (reset-macro-escrow-tracker!)
  (define dz-ld
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Zerg #:enemy-race 'Zerg #:frame 8200
      #:minerals 320 #:gas 240 #:supply-used 92 #:supply-cap 122 #:supply-left 30
      #:workers 48 #:active-bases 3 #:mineral-harvesters 36 #:gas-harvesters 12
      #:army-supply 38 #:enemy-threat-supply 18 #:under-attack? #f
      #:researched-upgrades '(metabolic-boost)
      #:ready-building-counts (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'roach-warren 1
                                      'hydralisk-den 1 'extractor 4)
      #:total-building-counts (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'roach-warren 1
                                      'hydralisk-den 1 'extractor 4)
      #:unit-counts (hasheq 'drone 48 'queen 4 'roach 12 'hydralisk 4 'overlord 11)
      #:enemy-unit-counts (hasheq 'queen 12 'roach 4)
      #:open-facility-slots (hasheq 'townhall 3 'larva 5))))
  (check! (and (not (memq 'roach (sched-syms dz-ld)))
               (not (not (memq 'lurker-den (sched-syms dz-ld))))
               (or (memq 'hydralisk (sched-syms dz-ld))
                   (memq 'ravager (sched-syms dz-ld))))
          (format "2c. Zerg vs 12 Queens caps Roach<=12 and schedules LurkerDen + Hydra/Ravager (sched=~s)"
                  (sched-syms dz-ld)))

  ;; 2d: Zerg vs 12 Queens with LurkerDen ready morphs Lurkers (>=646.0)
  (reset-macro-escrow-tracker!)
  (define dz-lurk
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Zerg #:enemy-race 'Zerg #:frame 9200
      #:minerals 240 #:gas 220 #:supply-used 98 #:supply-cap 130 #:supply-left 32
      #:workers 50 #:active-bases 3 #:mineral-harvesters 38 #:gas-harvesters 12
      #:army-supply 42 #:enemy-threat-supply 20 #:under-attack? #f
      #:researched-upgrades '(metabolic-boost)
      #:ready-building-counts (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'roach-warren 1
                                      'hydralisk-den 1 'lurker-den 1 'extractor 5)
      #:total-building-counts (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'roach-warren 1
                                      'hydralisk-den 1 'lurker-den 1 'extractor 5)
      #:unit-counts (hasheq 'drone 50 'queen 4 'roach 12 'hydralisk 6 'lurker 1 'overlord 12)
      #:enemy-unit-counts (hasheq 'queen 14)
      #:open-facility-slots (hasheq 'townhall 3 'larva 4))))
  (check! (and (not (not (memq 'lurker (sched-syms dz-lurk))))
               (>= (cand-u dz-lurk 'lurker) 646.0)
               (not (memq 'roach (sched-syms dz-lurk))))
          (format "2d. Zerg vs 14 Queens with LurkerDen ready morphs Lurker@>=646 (sched=~s u=~a)"
                  (sched-syms dz-lurk) (cand-u dz-lurk 'lurker)))

  ;; 2e: Terran TvZ <11424f vs 12 Queens unlocks GhostAcademy (exempt from premature TvZ GhostAcademy block)
  (reset-macro-escrow-tracker!)
  (define dt-ga
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Terran #:enemy-race 'Zerg #:frame 6720
      #:minerals 260 #:gas 140 #:supply-used 72 #:supply-cap 102 #:supply-left 30
      #:workers 38 #:active-bases 2 #:mineral-harvesters 28 #:gas-harvesters 10
      #:army-supply 28 #:enemy-threat-supply 16 #:under-attack? #f
      #:researched-upgrades '(stimpack combat-shield)
      #:ready-building-counts (hasheq 'orbital-command 2 'supply-depot 8 'barracks 3 'barracks-techlab 1
                                      'barracks-reactor 2 'factory 1 'factory-techlab 1 'starport 1 'refinery 3)
      #:total-building-counts (hasheq 'orbital-command 2 'supply-depot 8 'barracks 3 'barracks-techlab 1
                                      'barracks-reactor 2 'factory 1 'factory-techlab 1 'starport 1 'refinery 3)
      #:unit-counts (hasheq 'scv 38 'marine 14 'marauder 3 'siege-tank 3 'medivac 2)
      #:enemy-unit-counts (hasheq 'queen 12 'zergling 8)
      #:open-facility-slots (hasheq 'townhall 2 'barracks 0 'factory 0 'starport 0))))
  (check! (and (not (not (memq 'ghost-academy (sched-syms dt-ga))))
               (>= (cand-u dt-ga 'ghost-academy) 628.0))
          (format "2e. TvZ @ 6720f vs 12 Queens unlocks & schedules GhostAcademy@>=628 (sched=~s u=~a)"
                  (sched-syms dt-ga) (cand-u dt-ga 'ghost-academy)))

  ;; 2f: Terran vs 12 Queens with GhostAcademy + BarracksTechLab + FactoryTechLab ready trains Ghost + SiegeTank
  (reset-macro-escrow-tracker!)
  (define dt-ghost
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Terran #:enemy-race 'Zerg #:frame 7800
      #:minerals 340 #:gas 280 #:supply-used 84 #:supply-cap 118 #:supply-left 34
      #:workers 42 #:active-bases 2 #:mineral-harvesters 30 #:gas-harvesters 12
      #:army-supply 34 #:enemy-threat-supply 18 #:under-attack? #f
      #:researched-upgrades '(stimpack combat-shield)
      #:ready-building-counts (hasheq 'orbital-command 2 'supply-depot 9 'barracks 3 'barracks-techlab 1
                                      'barracks-reactor 2 'ghost-academy 1 'factory 1 'factory-techlab 1 'refinery 4)
      #:total-building-counts (hasheq 'orbital-command 2 'supply-depot 9 'barracks 3 'barracks-techlab 1
                                      'barracks-reactor 2 'ghost-academy 1 'factory 1 'factory-techlab 1 'refinery 4)
      #:unit-counts (hasheq 'scv 42 'marine 14 'marauder 3 'siege-tank 2 'ghost 1)
      #:enemy-unit-counts (hasheq 'queen 12)
      #:open-facility-slots (hasheq 'townhall 2 'barracks 1 'factory 1))))
  (check! (and (not (not (memq 'ghost (sched-syms dt-ghost))))
               (not (not (memq 'siege-tank (sched-syms dt-ghost))))
               (>= (cand-u dt-ghost 'ghost) 665.0)
               (>= (cand-u dt-ghost 'siege-tank) 650.0))
          (format "2f. TvZ vs 12 Queens schedules Ghost@>=665 + SiegeTank@>=650 (sched=~s)"
                  (sched-syms dt-ghost)))

  ;; 2g: Negative control -- standard 2-base TvZ vs 8 macro Queens + 20 Lings + 8 Roaches (<60% Queen share) blocks premature GhostAcademy
  (reset-macro-escrow-tracker!)
  (define dt-std-ctrl
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Terran #:enemy-race 'Zerg #:frame 8800
      #:minerals 300 #:gas 180 #:supply-used 74 #:supply-cap 102 #:supply-left 28
      #:workers 44 #:active-bases 2 #:mineral-harvesters 34 #:gas-harvesters 10
      #:army-supply 30 #:enemy-threat-supply 16 #:under-attack? #f
      #:ready-building-counts (hasheq 'orbital-command 2 'supply-depot 10 'barracks 4 'barracks-techlab 1
                                      'factory 1 'factory-techlab 1 'starport 1 'refinery 4)
      #:total-building-counts (hasheq 'orbital-command 2 'supply-depot 10 'barracks 4 'barracks-techlab 1
                                      'factory 1 'factory-techlab 1 'starport 1 'refinery 4)
      #:unit-counts (hasheq 'scv 44 'marine 20 'siege-tank 2 'medivac 2)
      #:enemy-unit-counts (hasheq 'queen 8 'zergling 20 'roach 8)
      #:open-facility-slots (hasheq 'townhall 2 'barracks 2 'factory 0 'starport 0))))
  (check! (and (not (memq 'ghost-academy (sched-syms dt-std-ctrl)))
               (not (eq? (macro-brain-decision-saving-for dt-std-ctrl) 'ghost-academy)))
          (format "2g. Control: 2-base TvZ vs 8 Queens + 20 Lings + 8 Roaches (<60% share) blocks GhostAcademy (sched=~s saving=~s)"
                  (sched-syms dt-std-ctrl) (macro-brain-decision-saving-for dt-std-ctrl))))

;; =============================================================================
;; 3. Fix 2: PvT Proxy-Marauder RoboticsFacility + Immortal Unlock
;; =============================================================================
(let ()
  ;; 3a: PvT vs 4 Proxy Marauders w/ 1 Stalker + 1 Zealot (<4 Stalkers!) + WG researched schedules RoboticsFacility & suppresses GW#3
  (reset-macro-escrow-tracker!)
  (define dm-robo
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Protoss #:enemy-race 'Terran #:frame 3600
      #:minerals 230 #:gas 115 #:supply-used 28 #:supply-cap 39 #:supply-left 11
      #:workers 19 #:active-bases 1 #:mineral-harvesters 13 #:gas-harvesters 6
      #:army-supply 6 #:enemy-threat-supply 8 #:under-attack? #t
      #:researched-upgrades '(warp-gate-research)
      #:ready-building-counts (hasheq 'nexus 1 'pylon 3 'warp-gate 2 'cybernetics-core 1 'assimilator 2)
      #:total-building-counts (hasheq 'nexus 1 'pylon 3 'warp-gate 2 'cybernetics-core 1 'assimilator 2)
      #:unit-counts (hasheq 'probe 19 'stalker 1 'zealot 1)
      #:enemy-unit-counts (hasheq 'marauder 4)
      #:open-facility-slots (hasheq 'townhall 1 'warp-gate 1))))
  (check! (and (not (not (memq 'robotics-facility (sched-syms dm-robo))))
               (not (memq 'gateway (sched-syms dm-robo)))
               (>= (cand-u dm-robo 'robotics-facility) 880.0))
          (format "3a. PvT vs 4 Proxy Marauders w/ 1 Stalker + 1 Zealot unlocks RoboticsFacility & suppresses GW#3 (sched=~s u=~a)"
                  (sched-syms dm-robo) (cand-u dm-robo 'robotics-facility)))

  ;; 3b: PvT vs 3 Proxy Marauders w/ 1 ShieldBattery + 1 Stalker @ 120M/100G (<150M Robo) escrows RoboticsFacility & blocks GW#3
  (reset-macro-escrow-tracker!)
  (define dm-esc
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Protoss #:enemy-race 'Terran #:frame 3400
      #:minerals 120 #:gas 100 #:supply-used 25 #:supply-cap 39 #:supply-left 14
      #:workers 18 #:active-bases 1 #:mineral-harvesters 12 #:gas-harvesters 6
      #:army-supply 4 #:enemy-threat-supply 6 #:under-attack? #t
      #:pending-upgrades '(warp-gate-research)
      #:ready-building-counts (hasheq 'nexus 1 'pylon 3 'gateway 2 'cybernetics-core 1 'shield-battery 1 'assimilator 2)
      #:total-building-counts (hasheq 'nexus 1 'pylon 3 'gateway 2 'cybernetics-core 1 'shield-battery 1 'assimilator 2)
      #:unit-counts (hasheq 'probe 18 'stalker 1)
      #:enemy-unit-counts (hasheq 'marauder 3)
      #:open-facility-slots (hasheq 'townhall 1 'gateway 0 'cybernetics-core 0))))
  (check! (and (eq? (macro-brain-decision-saving-for dm-esc) 'robotics-facility)
               (not (memq 'gateway (sched-syms dm-esc))))
          (format "3b. PvT vs 3 Proxy Marauders w/ 1 Battery + 1 Stalker @ 120M/100G escrows RoboticsFacility (saving=~s sched=~s)"
                  (macro-brain-decision-saving-for dm-esc) (sched-syms dm-esc)))

  ;; 3c: PvT vs 5 Proxy Marauders w/ RoboticsFacility ready boosts & schedules Immortal (@>=1160)
  (reset-macro-escrow-tracker!)
  (define dm-imm
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Protoss #:enemy-race 'Terran #:frame 4300
      #:minerals 290 #:gas 115 #:supply-used 32 #:supply-cap 47 #:supply-left 15
      #:workers 20 #:active-bases 1 #:mineral-harvesters 14 #:gas-harvesters 6
      #:army-supply 6 #:enemy-threat-supply 10 #:under-attack? #t
      #:researched-upgrades '(warp-gate-research)
      #:ready-building-counts (hasheq 'nexus 1 'pylon 4 'warp-gate 2 'cybernetics-core 1
                                      'robotics-facility 1 'shield-battery 1 'assimilator 2)
      #:total-building-counts (hasheq 'nexus 1 'pylon 4 'warp-gate 2 'cybernetics-core 1
                                      'robotics-facility 1 'shield-battery 1 'assimilator 2)
      #:unit-counts (hasheq 'probe 20 'stalker 2)
      #:enemy-unit-counts (hasheq 'marauder 5)
      #:open-facility-slots (hasheq 'townhall 1 'warp-gate 2 'robotics-facility 1))))
  (check! (and (not (not (memq 'immortal (sched-syms dm-imm))))
               (>= (cand-u dm-imm 'immortal) 1160.0))
          (format "3c. PvT vs 5 Proxy Marauders w/ Robo ready schedules Immortal@>=1160 ahead of Stalker (sched=~s u=~a)"
                  (sched-syms dm-imm) (cand-u dm-imm 'immortal)))

  ;; 3d: PvT vs 4 Proxy Marauders w/ Robo building & 1 Battery boosts ShieldBattery #2 (@>=885)
  (reset-macro-escrow-tracker!)
  (define dm-bat2
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Protoss #:enemy-race 'Terran #:frame 3900
      #:minerals 140 #:gas 20 #:supply-used 30 #:supply-cap 47 #:supply-left 17
      #:workers 19 #:active-bases 1 #:mineral-harvesters 13 #:gas-harvesters 6
      #:army-supply 6 #:enemy-threat-supply 8 #:under-attack? #t
      #:researched-upgrades '(warp-gate-research)
      #:ready-building-counts (hasheq 'nexus 1 'pylon 4 'warp-gate 2 'cybernetics-core 1 'shield-battery 1 'assimilator 2)
      #:total-building-counts (hasheq 'nexus 1 'pylon 4 'warp-gate 2 'cybernetics-core 1
                                      'robotics-facility 1 'shield-battery 1 'assimilator 2)
      #:unit-counts (hasheq 'probe 19 'stalker 2)
      #:enemy-unit-counts (hasheq 'marauder 4)
      #:open-facility-slots (hasheq 'townhall 1 'warp-gate 0))))
  (check! (and (not (not (memq 'shield-battery (sched-syms dm-bat2))))
               (>= (cand-u dm-bat2 'shield-battery) 885.0))
          (format "3d. PvT vs 4 Proxy Marauders w/ Robo pending & 1 Battery schedules ShieldBattery #2@>=885 (sched=~s u=~a)"
                  (sched-syms dm-bat2) (cand-u dm-bat2 'shield-battery))))

;; =============================================================================
;; 4. Fix 3: PvP / PvX Pure-Tempest Blink-Before-FleetBeacon & 0-VoidRay Cap
;; =============================================================================
(let ()
  ;; 4a: PvP vs pure Tempests escrows Stargate #1 first when stargate=0 @ 115G, then unlocks Blink@>=1720 once SG#1 exists (<300G)
  (reset-macro-escrow-tracker!)
  (define dt-sg1-first
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Protoss #:enemy-race 'Protoss #:frame 8200
      #:minerals 220 #:gas 115 #:supply-used 76 #:supply-cap 110 #:supply-left 34
      #:workers 40 #:active-bases 2 #:mineral-harvesters 30 #:gas-harvesters 10
      #:army-supply 36 #:enemy-threat-supply 16 #:under-attack? #f #:requires-anti-air? #t
      #:ready-building-counts (hasheq 'nexus 2 'pylon 12 'gateway 4 'cybernetics-core 1
                                      'robotics-facility 1 'twilight-council 1 'assimilator 4)
      #:total-building-counts (hasheq 'nexus 2 'pylon 12 'gateway 4 'cybernetics-core 1
                                      'robotics-facility 1 'twilight-council 1 'assimilator 4)
      #:unit-counts (hasheq 'probe 40 'stalker 8 'immortal 3 'observer 1)
      #:enemy-unit-counts (hasheq 'tempest 4)
      #:enemy-building-counts (hasheq 'stargate 2 'fleet-beacon 1)
      #:open-facility-slots (hasheq 'townhall 2 'gateway 4 'robotics-facility 1 'twilight-council 1))))
  (reset-macro-escrow-tracker!)
  (define dt-blink0
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Protoss #:enemy-race 'Protoss #:frame 7200
      #:minerals 165 #:gas 160 #:supply-used 62 #:supply-cap 86 #:supply-left 24
      #:workers 36 #:active-bases 2 #:mineral-harvesters 26 #:gas-harvesters 10
      #:army-supply 18 #:enemy-threat-supply 10 #:under-attack? #f #:requires-anti-air? #t
      #:researched-upgrades '(warp-gate-research)
      #:ready-building-counts (hasheq 'nexus 2 'pylon 8 'warp-gate 4 'cybernetics-core 1
                                      'twilight-council 1 'assimilator 4)
      #:total-building-counts (hasheq 'nexus 2 'pylon 8 'warp-gate 4 'cybernetics-core 1
                                      'twilight-council 1 'stargate 1 'assimilator 4)
      #:unit-counts (hasheq 'probe 36 'stalker 8)
      #:enemy-unit-counts (hasheq 'tempest 2 'stalker 3)
      #:open-facility-slots (hasheq 'townhall 2 'warp-gate 2 'twilight-council 1))))
  (check! (and (eq? (macro-brain-decision-saving-for dt-sg1-first) 'stargate)
               (not (not (memq 'blink (sched-syms dt-blink0))))
               (>= (cand-u dt-blink0 'blink) 1720.0))
          (format "4a. PvP vs pure Tempests escrows SG#1 first (sav=~s), then schedules Blink@>=1720 once SG#1 started (sched=~s u=~a)"
                  (macro-brain-decision-saving-for dt-sg1-first) (sched-syms dt-blink0) (cand-u dt-blink0 'blink)))

  ;; 4b: PvP vs 3 pure Tempests on 2 bases (Twilight+Stargate ready, Blink unstarted, 220M/120G) escrows Blink, NOT FleetBeacon
  (reset-macro-escrow-tracker!)
  (define dt-no-fb-lock
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Protoss #:enemy-race 'Protoss #:frame 8200
      #:minerals 220 #:gas 120 #:supply-used 70 #:supply-cap 94 #:supply-left 24
      #:workers 38 #:active-bases 2 #:mineral-harvesters 28 #:gas-harvesters 10
      #:army-supply 20 #:enemy-threat-supply 14 #:under-attack? #f #:requires-anti-air? #t
      #:researched-upgrades '(warp-gate-research)
      #:ready-building-counts (hasheq 'nexus 2 'pylon 9 'warp-gate 4 'cybernetics-core 1
                                      'twilight-council 1 'stargate 1 'assimilator 4)
      #:total-building-counts (hasheq 'nexus 2 'pylon 9 'warp-gate 4 'cybernetics-core 1
                                      'twilight-council 1 'stargate 1 'assimilator 4)
      #:unit-counts (hasheq 'probe 38 'stalker 9)
      #:enemy-unit-counts (hasheq 'tempest 3 'stalker 4)
      #:open-facility-slots (hasheq 'townhall 2 'warp-gate 2 'twilight-council 1 'stargate 1))))
  (check! (and (eq? (macro-brain-decision-saving-for dt-no-fb-lock) 'blink)
               (not (eq? (macro-brain-decision-saving-for dt-no-fb-lock) 'fleet-beacon))
               (<= (cand-u dt-no-fb-lock 'fleet-beacon) 495.0))
          (format "4b. PvP vs 3 pure Tempests (2b, Blink unstarted) escrows Blink instead of FleetBeacon (saving=~s u_fb=~a)"
                  (macro-brain-decision-saving-for dt-no-fb-lock) (cand-u dt-no-fb-lock 'fleet-beacon)))

  ;; 4c: PvP vs 4 pure Tempests caps VoidRay at 0 even with 0 VoidRays & ready Stargate
  (reset-macro-escrow-tracker!)
  (define dt-vr0
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Protoss #:enemy-race 'Protoss #:frame 8600
      #:minerals 280 #:gas 180 #:supply-used 74 #:supply-cap 102 #:supply-left 28
      #:workers 40 #:active-bases 2 #:mineral-harvesters 28 #:gas-harvesters 12
      #:army-supply 24 #:enemy-threat-supply 18 #:under-attack? #f #:requires-anti-air? #t
      #:researched-upgrades '(warp-gate-research blink)
      #:ready-building-counts (hasheq 'nexus 2 'pylon 10 'warp-gate 4 'cybernetics-core 1
                                      'twilight-council 1 'stargate 1 'assimilator 4)
      #:total-building-counts (hasheq 'nexus 2 'pylon 10 'warp-gate 4 'cybernetics-core 1
                                      'twilight-council 1 'stargate 1 'assimilator 4)
      #:unit-counts (hasheq 'probe 40 'stalker 11)
      #:enemy-unit-counts (hasheq 'tempest 4)
      #:open-facility-slots (hasheq 'townhall 2 'warp-gate 2 'stargate 1))))
  (check! (not (memq 'void-ray (sched-syms dt-vr0)))
          (format "4c. PvP vs 4 pure Tempests caps VoidRay at 0 (sched=~s)"
                  (sched-syms dt-vr0)))

  ;; 4d: Once Blink researched + >=12 Stalkers + >=3 active bases, FleetBeacon unlocks (@>=1660) & schedules
  (reset-macro-escrow-tracker!)
  (define dt-fb-ok
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Protoss #:enemy-race 'Protoss #:frame 10400
      #:minerals 340 #:gas 220 #:supply-used 94 #:supply-cap 126 #:supply-left 32
      #:workers 48 #:active-bases 3 #:mineral-harvesters 36 #:gas-harvesters 12
      #:army-supply 36 #:enemy-threat-supply 18 #:under-attack? #f #:requires-anti-air? #t
      #:researched-upgrades '(warp-gate-research blink)
      #:ready-building-counts (hasheq 'nexus 3 'pylon 13 'warp-gate 6 'cybernetics-core 1
                                      'twilight-council 1 'stargate 2 'assimilator 6)
      #:total-building-counts (hasheq 'nexus 3 'pylon 13 'warp-gate 6 'cybernetics-core 1
                                      'twilight-council 1 'stargate 2 'assimilator 6)
      #:unit-counts (hasheq 'probe 48 'stalker 14)
      #:enemy-unit-counts (hasheq 'tempest 3 'stalker 4)
      #:open-facility-slots (hasheq 'townhall 3 'warp-gate 3 'stargate 2))))
  (check! (and (not (not (memq 'fleet-beacon (sched-syms dt-fb-ok))))
               (>= (cand-u dt-fb-ok 'fleet-beacon) 1660.0))
          (format "4d. PvP vs 3 Tempests w/ Blink + 14 Stalkers + 3 bases unlocks FleetBeacon@>=1660 (sched=~s u=~a)"
                  (sched-syms dt-fb-ok) (cand-u dt-fb-ok 'fleet-beacon)))

  ;; 4e: Control -- vs mixed Carrier + Tempest capital fleet, FleetBeacon unlocks on 2 bases without 12-Stalker/3b gate
  (reset-macro-escrow-tracker!)
  (define dt-mixed-cap
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Protoss #:enemy-race 'Protoss #:frame 8600
      #:minerals 340 #:gas 220 #:supply-used 74 #:supply-cap 102 #:supply-left 28
      #:workers 40 #:active-bases 2 #:mineral-harvesters 28 #:gas-harvesters 12
      #:army-supply 24 #:enemy-threat-supply 22 #:under-attack? #f #:requires-anti-air? #t
      #:researched-upgrades '(warp-gate-research blink)
      #:ready-building-counts (hasheq 'nexus 2 'pylon 10 'warp-gate 4 'cybernetics-core 1
                                      'twilight-council 1 'stargate 1 'assimilator 4)
      #:total-building-counts (hasheq 'nexus 2 'pylon 10 'warp-gate 4 'cybernetics-core 1
                                      'twilight-council 1 'stargate 1 'assimilator 4)
      #:unit-counts (hasheq 'probe 40 'stalker 8)
      #:enemy-unit-counts (hasheq 'tempest 2 'carrier 2)
      #:open-facility-slots (hasheq 'townhall 2 'warp-gate 2 'stargate 1))))
  (check! (not (not (memq 'fleet-beacon (sched-syms dt-mixed-cap))))
          (format "4e. Control: vs mixed Tempest+Carrier capital fleet, 2-base FleetBeacon schedules immediately (sched=~s)"
                  (sched-syms dt-mixed-cap))))

;; =============================================================================
;; 5. Fix 4: PvP 1-Base Oversaturation Natural Nexus Unlock
;; =============================================================================
(let ()
  ;; 5a: PvP 1-base Stalker/Blink post-proxy hold (28 Probes, 16 army, 0 Battery, 0 Immortal, peaceful) schedules Nexus!
  (reset-macro-escrow-tracker!)
  (define dpvp-nat1
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Protoss #:enemy-race 'Protoss #:frame 5600
      #:minerals 420 #:gas 110 #:supply-used 46 #:supply-cap 62 #:supply-left 16
      #:workers 28 #:active-bases 1 #:mineral-harvesters 22 #:gas-harvesters 6
      #:army-supply 16 #:enemy-threat-supply 6 #:under-attack? #f
      #:researched-upgrades '(warp-gate-research)
      #:pending-upgrades '(blink)
      #:ready-building-counts (hasheq 'nexus 1 'pylon 5 'warp-gate 3 'cybernetics-core 1
                                      'twilight-council 1 'assimilator 2)
      #:total-building-counts (hasheq 'nexus 1 'pylon 5 'warp-gate 3 'cybernetics-core 1
                                      'twilight-council 1 'assimilator 2)
      #:unit-counts (hasheq 'probe 28 'stalker 8)
      #:enemy-unit-counts (hasheq 'stalker 3)
      #:mirror-signals (hasheq 'proxy-all-in-posterior 0.72 'enemy-1base-double-gas? #t)
      #:open-facility-slots (hasheq 'townhall 1 'warp-gate 2 'twilight-council 0))))
  (check! (not (not (memq 'nexus (sched-syms dpvp-nat1))))
          (format "5a. PvP 1-base oversaturated Stalker/Blink hold (28w, 16 army, 0 Battery, 0 Immortal) schedules Natural Nexus (sched=~s)"
                  (sched-syms dpvp-nat1)))

  ;; 5b: PvP 1-base Stalker hold vs 1 enemy Phoenix (6 Stalkers >= 2*1 air, 26w, 260M) escrows Natural Nexus!
  (reset-macro-escrow-tracker!)
  (define dpvp-nat-phx
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Protoss #:enemy-race 'Protoss #:frame 4800
      #:minerals 260 #:gas 90 #:supply-used 42 #:supply-cap 54 #:supply-left 12
      #:workers 26 #:active-bases 1 #:mineral-harvesters 20 #:gas-harvesters 6
      #:army-supply 14 #:enemy-threat-supply 4 #:under-attack? #f #:requires-anti-air? #t
      #:researched-upgrades '(warp-gate-research)
      #:ready-building-counts (hasheq 'nexus 1 'pylon 5 'warp-gate 3 'cybernetics-core 1 'assimilator 2)
      #:total-building-counts (hasheq 'nexus 1 'pylon 5 'warp-gate 3 'cybernetics-core 1 'assimilator 2)
      #:unit-counts (hasheq 'probe 26 'stalker 6 'zealot 1)
      #:enemy-unit-counts (hasheq 'phoenix 1 'stalker 1)
      #:open-facility-slots (hasheq 'townhall 1 'warp-gate 1))))
  (check! (and (eq? (macro-brain-decision-saving-for dpvp-nat-phx) 'nexus)
               (>= (cand-u dpvp-nat-phx 'nexus) 910.0))
          (format "5b. PvP 1-base 26w w/ 6 Stalkers vs 1 Phoenix escrows Natural Nexus@>=910 (saving=~s u=~a)"
                  (macro-brain-decision-saving-for dpvp-nat-phx) (cand-u dpvp-nat-phx 'nexus)))

  ;; 5c: Negative control -- under active 1-base proxy attack w/ 0 Battery & 8 army vs 12 threat holds Nexus
  (reset-macro-escrow-tracker!)
  (define dpvp-hold-ctrl
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Protoss #:enemy-race 'Protoss #:frame 3800
      #:minerals 410 #:gas 100 #:supply-used 30 #:supply-cap 46 #:supply-left 16
      #:workers 22 #:active-bases 1 #:mineral-harvesters 16 #:gas-harvesters 6
      #:army-supply 8 #:enemy-threat-supply 12 #:under-attack? #t
      #:researched-upgrades '(warp-gate-research)
      #:ready-building-counts (hasheq 'nexus 1 'pylon 4 'warp-gate 3 'cybernetics-core 1 'assimilator 2)
      #:total-building-counts (hasheq 'nexus 1 'pylon 4 'warp-gate 3 'cybernetics-core 1 'assimilator 2)
      #:unit-counts (hasheq 'probe 22 'stalker 4)
      #:enemy-unit-counts (hasheq 'stalker 5 'zealot 1)
      #:mirror-signals (hasheq 'proxy-all-in-posterior 0.85)
      #:open-facility-slots (hasheq 'townhall 1 'warp-gate 3))))
  (check! (not (memq 'nexus (sched-syms dpvp-hold-ctrl)))
          (format "5c. Control: active PvP proxy attack (22w, 8 army vs 12 threat, 0 Battery) holds Natural Nexus (sched=~s)"
                  (sched-syms dpvp-hold-ctrl))))

;; =============================================================================
;; 6. Fix 5: Zerg Anti-Bio Baneling & Backbone Counter Suppression Exemption
;; =============================================================================
(let ()
  ;; 6a: Zerg in army-wipe-counter-pivot-recovery vs 16 Marines exempts Baneling from suppression & morphs Baneling!
  (reset-macro-escrow-tracker!)
  (define dz-bane
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Zerg #:enemy-race 'Terran #:frame 9600
      #:minerals 180 #:gas 120 #:supply-used 76 #:supply-cap 110 #:supply-left 34
      #:peak-supply-reached 140
      #:workers 46 #:active-bases 3 #:mineral-harvesters 36 #:gas-harvesters 10
      #:army-supply 18 #:enemy-threat-supply 20 #:under-attack? #f
      #:researched-upgrades '(metabolic-boost centrifugal-hooks)
      #:ready-building-counts (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'baneling-nest 1
                                      'spine-crawler 2 'spore-crawler 3 'extractor 4)
      #:total-building-counts (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'baneling-nest 1
                                      'spine-crawler 2 'spore-crawler 3 'extractor 4)
      #:unit-counts (hasheq 'drone 46 'queen 4 'zergling 20 'baneling 1 'overlord 13)
      #:enemy-unit-counts (hasheq 'marine 16 'medivac 2)
      #:opp-commitment-ht (hasheq 'dominant-path 'bio-ball
                                  'recommended-counter-units '(ultralisk)
                                  'suppressed-non-counter-units '(baneling roach))
      #:loss-recovery-ht (hasheq 'mode 'army-wipe-counter-pivot-recovery
                                 'unlock-locked-path? #t)
      #:open-facility-slots (hasheq 'townhall 3 'larva 4))))
  (check! (and (not (memq 'baneling (suppressed-syms dz-bane)))
               (not (not (memq 'baneling (sched-syms dz-bane))))
               (>= (cand-u dz-bane 'baneling) 600.0))
          (format "6a. Zerg wipe-pivot vs 16 Marines exempts 'baneling from suppression and morphs Baneling@>=600 (supp=~s sched=~s u=~a)"
                  (suppressed-syms dz-bane) (sched-syms dz-bane) (cand-u dz-bane 'baneling)))

  ;; 6b: Surviving Baneling, Ravager, Lurker, & HighTemplar stay in core-backbone-syms during army-wipe-counter-pivot-recovery
  (reset-macro-escrow-tracker!)
  (define dz-backbone
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Zerg #:enemy-race 'Protoss #:frame 10000
      #:minerals 200 #:gas 150 #:supply-used 80 #:supply-cap 114 #:supply-left 34
      #:peak-supply-reached 145
      #:workers 46 #:active-bases 3 #:mineral-harvesters 36 #:gas-harvesters 10
      #:army-supply 24 #:enemy-threat-supply 18 #:under-attack? #f
      #:ready-building-counts (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'baneling-nest 1
                                      'roach-warren 1 'hydralisk-den 1 'lurker-den 1 'extractor 4)
      #:total-building-counts (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'baneling-nest 1
                                      'roach-warren 1 'hydralisk-den 1 'lurker-den 1 'extractor 4)
      #:unit-counts (hasheq 'drone 46 'queen 3 'zergling 6 'baneling 2 'roach 4 'ravager 2 'hydralisk 4 'lurker 2 'overlord 13)
      #:enemy-unit-counts (hasheq 'stalker 2 'sentry 1)
      #:opp-commitment-ht (hasheq 'dominant-path 'gateway-core
                                  'recommended-counter-units '(hydralisk)
                                  'suppressed-non-counter-units '())
      #:loss-recovery-ht (hasheq 'mode 'army-wipe-counter-pivot-recovery)
      #:open-facility-slots (hasheq 'townhall 3 'larva 4))))
  (reset-macro-escrow-tracker!)
  (define dp-backbone
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Protoss #:enemy-race 'Terran #:frame 10000
      #:minerals 200 #:gas 200 #:supply-used 80 #:supply-cap 114 #:supply-left 34
      #:peak-supply-reached 145
      #:workers 46 #:active-bases 3 #:mineral-harvesters 34 #:gas-harvesters 12
      #:army-supply 24 #:enemy-threat-supply 18 #:under-attack? #f
      #:researched-upgrades '(warp-gate-research)
      #:ready-building-counts (hasheq 'nexus 3 'pylon 12 'warp-gate 5 'cybernetics-core 1
                                      'twilight-council 1 'templar-archive 1 'robotics-facility 1 'assimilator 6)
      #:total-building-counts (hasheq 'nexus 3 'pylon 12 'warp-gate 5 'cybernetics-core 1
                                      'twilight-council 1 'templar-archive 1 'robotics-facility 1 'assimilator 6)
      #:unit-counts (hasheq 'probe 46 'stalker 6 'immortal 2 'high-templar 2)
      #:enemy-unit-counts (hasheq 'marauder 2)
      #:opp-commitment-ht (hasheq 'dominant-path 'bio-core
                                  'recommended-counter-units '(immortal)
                                  'suppressed-non-counter-units '())
      #:loss-recovery-ht (hasheq 'mode 'army-wipe-counter-pivot-recovery)
      #:open-facility-slots (hasheq 'townhall 3 'warp-gate 4 'robotics-facility 1))))
  (check! (and (not (memq 'baneling (suppressed-syms dz-backbone)))
               (not (memq 'ravager (suppressed-syms dz-backbone)))
               (not (memq 'lurker (suppressed-syms dz-backbone)))
               (not (memq 'high-templar (suppressed-syms dp-backbone))))
          (format "6b. core-backbone-syms protects surviving baneling/ravager/lurker/high-templar during wipe-pivot (z=~s p=~s)"
                  (suppressed-syms dz-backbone) (suppressed-syms dp-backbone)))

  ;; 6c: Negative control -- explicit opp-suppressed 'baneling stays suppressed vs pure Armored (0 Light, 0 Casters)
  (reset-macro-escrow-tracker!)
  (define dz-bane-ctrl
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Zerg #:enemy-race 'Protoss #:frame 9600
      #:minerals 180 #:gas 120 #:supply-used 76 #:supply-cap 110 #:supply-left 34
      #:peak-supply-reached 140
      #:workers 46 #:active-bases 3 #:mineral-harvesters 36 #:gas-harvesters 10
      #:army-supply 18 #:enemy-threat-supply 16 #:under-attack? #f
      #:ready-building-counts (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'baneling-nest 1
                                      'hydralisk-den 1 'extractor 4)
      #:total-building-counts (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'baneling-nest 1
                                      'hydralisk-den 1 'extractor 4)
      #:unit-counts (hasheq 'drone 46 'queen 4 'zergling 10 'hydralisk 4 'overlord 13)
      #:enemy-unit-counts (hasheq 'immortal 4)
      #:opp-commitment-ht (hasheq 'dominant-path 'robo-immortal
                                  'recommended-counter-units '(hydralisk zergling)
                                  'suppressed-non-counter-units '(baneling))
      #:loss-recovery-ht (hasheq 'mode 'army-wipe-counter-pivot-recovery)
      #:open-facility-slots (hasheq 'townhall 3 'larva 4))))
  (check! (and (memq 'baneling (suppressed-syms dz-bane-ctrl))
               (not (memq 'baneling (sched-syms dz-bane-ctrl))))
          (format "6c. Control: vs pure 4 Immortals (0 Light), opp-suppressed 'baneling remains suppressed (supp=~s sched=~s)"
                  (suppressed-syms dz-bane-ctrl) (sched-syms dz-bane-ctrl))))

(printf "=== Summary: ~a passed, ~a failed ===\n" passed failed)
(when (> failed 0)
  (exit 1))
