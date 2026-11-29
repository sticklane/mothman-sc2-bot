#lang racket/base

;; Regression & Unit Test Suite:
;;   1. Immediate Post-Hold 3rd-Base Rebound (`post-pressure-third-base-rebound-ready?`)
;;   2. 3rd-Base 5th-6th Vespene Ramp (`third-base-vespene-ramp-ready?`, 40Z / 42P-T, <350G vs >=600G float)

(require racket/list
         "../lib/sc2-game-constants.rkt"
         "../lib/econ-ledger.rkt"
         "../lib/econ/escrow-engine.rkt"
         "../lib/plan/macro-game-plan.rkt"
         "../lib/plan/worker-saturation-policy.rkt"
         "../lib/priority-macro-brain.rkt")

(define pass-cnt 0)
(define fail-cnt 0)

(define (check! ok? msg)
  (if ok?
      (begin
        (set! pass-cnt (add1 pass-cnt))
        (printf "  [PASS] ~a\n" msg))
      (begin
        (set! fail-cnt (add1 fail-cnt))
        (printf "  [FAIL] ~a\n" msg))))

(define (sched-ids dec)
  (macro-brain-decision-scheduled-ids dec))

(define STALE-ANTI-ALLIN-WEIGHTS
  '((two-base-timing . 0.55)
    (defensive-anti-allin . 0.45)))

(printf "=== Post-Hold 3rd-Base Rebound & 5th-6th Gas Ramp Tests ===\n")

;; -----------------------------------------------------------------------------
;; 1. Pure Predicate `post-pressure-third-base-rebound-ready?`
;; -----------------------------------------------------------------------------
(let ()
  ;; 1a. Zerg ready at 175s (2:55), 28 workers, 2/2 bases, EHP covers 1.05x imminent wave
  (check! (post-pressure-third-base-rebound-ready?
           'Zerg
           #:frame (SC2-SECONDS->FRAMES 175.0)
           #:active-bases 2 #:total-bases 2
           #:workers 28
           #:ally-army-ehp 950.0 #:imminent-enemy-ehp 1000.0 #:defender-bonus 150.0
           #:under-immediate-attack? #f #:early-crisis? #f #:enemy-one-base-allin? #f)
          "1a. Zerg post-pressure-third-base-rebound-ready? true at 175s, 28w, (950+150) >= 1.05*1000")

  ;; 1b. Protoss ready at 245s (4:05), 34 workers, 2/2 bases, EHP covers 1.05x imminent wave
  (check! (post-pressure-third-base-rebound-ready?
           'Protoss
           #:frame (SC2-SECONDS->FRAMES 245.0)
           #:active-bases 2 #:total-bases 2
           #:workers 34
           #:ally-army-ehp 1000.0 #:imminent-enemy-ehp 1050.0 #:defender-bonus 150.0
           #:under-immediate-attack? #f #:early-crisis? #f #:enemy-one-base-allin? #f)
          "1b. Protoss post-pressure-third-base-rebound-ready? true at 245s, 34w, (1000+150) >= 1.05*1050")

  ;; 1c. Terran ready at 245s (4:05), 34 workers, 2/2 bases, EHP covers 1.05x imminent wave
  (check! (post-pressure-third-base-rebound-ready?
           'Terran
           #:frame (SC2-SECONDS->FRAMES 245.0)
           #:active-bases 2 #:total-bases 2
           #:workers 34
           #:ally-army-ehp 900.0 #:imminent-enemy-ehp 950.0 #:defender-bonus 150.0
           #:under-immediate-attack? #f #:early-crisis? #f #:enemy-one-base-allin? #f)
          "1c. Terran post-pressure-third-base-rebound-ready? true at 245s, 34w, (900+150) >= 1.05*950")

  ;; 1d. Negative guard: under immediate attack, early crisis, or 1-base all-in
  (check! (and (not (post-pressure-third-base-rebound-ready?
                     'Protoss #:frame (SC2-SECONDS->FRAMES 260.0) #:active-bases 2 #:total-bases 2
                     #:workers 36 #:ally-army-ehp 1200.0 #:imminent-enemy-ehp 800.0
                     #:under-immediate-attack? #t))
               (not (post-pressure-third-base-rebound-ready?
                     'Zerg #:frame (SC2-SECONDS->FRAMES 190.0) #:active-bases 2 #:total-bases 2
                     #:workers 30 #:ally-army-ehp 1200.0 #:imminent-enemy-ehp 800.0
                     #:early-crisis? #t))
               (not (post-pressure-third-base-rebound-ready?
                     'Terran #:frame (SC2-SECONDS->FRAMES 260.0) #:active-bases 2 #:total-bases 2
                     #:workers 36 #:ally-army-ehp 1200.0 #:imminent-enemy-ehp 800.0
                     #:enemy-one-base-allin? #t)))
          "1d. Negative guard: blocks rebound under active attack, early crisis, or unheld 1-base all-in")

  ;; 1e. Negative guard: insufficient defender EHP (< 1.05 * imm_ehp)
  (check! (not (post-pressure-third-base-rebound-ready?
                'Terran #:frame (SC2-SECONDS->FRAMES 260.0) #:active-bases 2 #:total-bases 2
                #:workers 36 #:ally-army-ehp 800.0 #:imminent-enemy-ehp 950.0 #:defender-bonus 150.0))
          "1e. Negative guard: blocks rebound when (800+150)=950 < 1.05*950=997.5")

  ;; 1f. Negative guard: base count != 2/2, frame too early, or workers below threshold
  (check! (and (not (post-pressure-third-base-rebound-ready?
                     'Zerg #:frame (SC2-SECONDS->FRAMES 170.0) #:active-bases 2 #:total-bases 2 #:workers 30))
               (not (post-pressure-third-base-rebound-ready?
                     'Zerg #:frame (SC2-SECONDS->FRAMES 190.0) #:active-bases 2 #:total-bases 2 #:workers 27))
               (not (post-pressure-third-base-rebound-ready?
                     'Protoss #:frame (SC2-SECONDS->FRAMES 240.0) #:active-bases 2 #:total-bases 2 #:workers 36))
               (not (post-pressure-third-base-rebound-ready?
                     'Protoss #:frame (SC2-SECONDS->FRAMES 260.0) #:active-bases 2 #:total-bases 2 #:workers 33))
               (not (post-pressure-third-base-rebound-ready?
                     'Protoss #:frame (SC2-SECONDS->FRAMES 260.0) #:active-bases 2 #:total-bases 3 #:workers 36)))
          "1f. Negative guard: enforces exact timing (175s Z / 245s P-T), worker (28/34), and 2/2 base gates"))

;; -----------------------------------------------------------------------------
;; 2. Declarative Plan + Escrow Engine + Saturation Policy + PMB 3rd-Base Unlock
;; -----------------------------------------------------------------------------
(let ()
  ;; 2a. `build-macro-game-plan` + `compute-expansion-escrow-priority` unlock 3rd base despite stale anti-allin weights
  (define plan-p
    (build-macro-game-plan
     #:race 'Protoss #:enemy-race 'Terran
     #:frame (SC2-SECONDS->FRAMES 250.0)
     #:workers 34 #:active-bases 2 #:total-bases 2
     #:army-supply 16 #:enemy-threat-supply 0 #:under-attack? #f
     #:ready-bldg-counts (hasheq 'nexus 2 'gateway 2 'cybernetics-core 1 'shield-battery 1)
     #:total-bldg-counts (hasheq 'nexus 2 'gateway 2 'cybernetics-core 1 'shield-battery 1)
     #:unit-counts (hasheq 'probe 34 'stalker 6 'immortal 1)
     #:enemy-unit-counts (hasheq 'marine 8 'marauder 2)
     #:enemy-building-counts (hasheq 'command-center 2 'barracks 3)
     #:scenario-weights STALE-ANTI-ALLIN-WEIGHTS))
  (check! (and (>= (macro-game-plan-target-bases plan-p) 3)
               (>= (macro-game-plan-expand-urgency plan-p) 1.25)
               (>= (compute-expansion-escrow-priority 480.0 #:race 'Protoss #:post-pressure-rebound? #t) 565.0)
               (= (compute-expansion-escrow-priority 480.0 #:race 'Protoss #:min-base-half-deplete-sec 60.0) 488.0))
          "2a. build-macro-game-plan & compute-expansion-escrow-priority unlock 3rd base under stale 2-base/anti-allin weights")

  ;; 2b. Zerg post-hold 3rd Hatchery unlock at 3:05 (28w) even after early combat & anti-allin weights
  (reset-macro-escrow-tracker!)
  (define dec-z-rebound
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Zerg #:enemy-race 'Terran
      #:frame (SC2-SECONDS->FRAMES 185.0)
      #:minerals 210 #:gas 40 #:supply-used 44 #:supply-cap 58 #:supply-left 14
      #:workers 28 #:active-bases 2 #:mineral-harvesters 25 #:gas-harvesters 3
      #:army-supply 14 #:enemy-threat-supply 0 #:under-attack? #f
      #:ready-building-counts (hasheq 'hatchery 2 'spawning-pool 1 'baneling-nest 1 'spine-crawler 1 'extractor 1)
      #:total-building-counts (hasheq 'hatchery 2 'spawning-pool 1 'baneling-nest 1 'spine-crawler 1 'extractor 1)
      #:researched-upgrades '(metabolic-boost)
      #:unit-counts (hasheq 'drone 28 'queen 2 'zergling 16 'overlord 5)
      #:enemy-unit-counts (hasheq 'marine 6 'hellion 2)
      #:enemy-building-counts (hasheq 'command-center 2 'barracks 2)
      #:mirror-signals (hasheq 'scenario-weights STALE-ANTI-ALLIN-WEIGHTS)
      #:open-facility-slots (hasheq 'townhall 2 'larva 4))
     #:scenario-weights STALE-ANTI-ALLIN-WEIGHTS))
  (check! (eq? (macro-brain-decision-saving-for dec-z-rebound) 'hatchery)
          (format "2b. Zerg post-hold at 3:05 (28w, 210M) escrows 3rd Hatchery despite defensive-anti-allin weights (sav=~s sched=~s)"
                  (macro-brain-decision-saving-for dec-z-rebound) (sched-ids dec-z-rebound)))

  ;; 2c. Protoss post-hold 3rd Nexus unlock at 4:15 (34w, 2 Gateways, WarpGate done) escrows at 240M & builds at 410M
  (reset-macro-escrow-tracker!)
  (define (mk-p-rebound mins [extra-ms (hasheq)] [under-atk? #f])
    (make-macro-world-state
     #:race 'Protoss #:enemy-race 'Terran
     #:frame (SC2-SECONDS->FRAMES 255.0)
     #:minerals mins #:gas 40 #:supply-used 54 #:supply-cap 70 #:supply-left 16
     #:workers 34 #:active-bases 2 #:mineral-harvesters 28 #:gas-harvesters 6
     #:army-supply 16 #:enemy-threat-supply 0 #:under-attack? under-atk?
     #:ready-building-counts (hasheq 'nexus 2 'pylon 6 'warp-gate 2 'cybernetics-core 1
                                     'twilight-council 1 'shield-battery 1 'assimilator 2)
     #:total-building-counts (hasheq 'nexus 2 'pylon 6 'warp-gate 2 'cybernetics-core 1
                                     'twilight-council 1 'shield-battery 1 'assimilator 2)
     #:researched-upgrades '(warp-gate-research)
     #:unit-counts (hasheq 'probe 34 'stalker 7 'adept 1)
     #:enemy-unit-counts (hasheq 'marine 8 'marauder 2)
     #:enemy-building-counts (hasheq 'command-center 2 'barracks 2)
     #:mirror-signals (hash-set extra-ms 'scenario-weights STALE-ANTI-ALLIN-WEIGHTS)
     #:open-facility-slots (hasheq 'townhall 2 'warp-gate 2)))
  (define dec-p-esc (step-priority-macro-brain (mk-p-rebound 240) #:scenario-weights STALE-ANTI-ALLIN-WEIGHTS))
  (reset-macro-escrow-tracker!)
  (define dec-p-bld (step-priority-macro-brain (mk-p-rebound 410) #:scenario-weights STALE-ANTI-ALLIN-WEIGHTS))
  (check! (and (eq? (macro-brain-decision-saving-for dec-p-esc) 'nexus)
               (not (not (memq 'nexus (sched-ids dec-p-bld)))))
          (format "2c. Protoss post-hold at 4:15 (34w, 2 WG) escrows Nexus at 240M (sav=~s) and schedules Nexus at 410M (sched=~s)"
                  (macro-brain-decision-saving-for dec-p-esc) (sched-ids dec-p-bld)))

  ;; 2d. Terran post-hold 3rd CC unlock at 4:15 (34w, Stim pending) escrows at 240M & builds at 410M
  (reset-macro-escrow-tracker!)
  (define (mk-t-rebound mins)
    (make-macro-world-state
     #:race 'Terran #:enemy-race 'Protoss
     #:frame (SC2-SECONDS->FRAMES 255.0)
     #:minerals mins #:gas 50 #:supply-used 54 #:supply-cap 70 #:supply-left 16
     #:workers 34 #:active-bases 2 #:mineral-harvesters 28 #:gas-harvesters 6
     #:army-supply 16 #:enemy-threat-supply 0 #:under-attack? #f
     #:ready-building-counts (hasheq 'orbital-command 2 'supply-depot 6 'barracks 3 'barracks-techlab 1
                                     'factory 1 'factory-techlab 1 'starport 1 'bunker 1 'refinery 2)
     #:total-building-counts (hasheq 'orbital-command 2 'supply-depot 6 'barracks 3 'barracks-techlab 1
                                     'factory 1 'factory-techlab 1 'starport 1 'bunker 1 'refinery 2)
     #:pending-upgrades '(stimpack)
     #:unit-counts (hasheq 'scv 34 'marine 10 'marauder 3)
     #:enemy-unit-counts (hasheq 'stalker 4 'zealot 2)
     #:enemy-building-counts (hasheq 'nexus 2 'gateway 3)
     #:mirror-signals (hasheq 'scenario-weights STALE-ANTI-ALLIN-WEIGHTS)
     #:open-facility-slots (hasheq 'townhall 2 'barracks 1 'barracks-techlab 0 'factory 1 'starport 0)))
  (define dec-t-esc (step-priority-macro-brain (mk-t-rebound 240) #:scenario-weights STALE-ANTI-ALLIN-WEIGHTS))
  (reset-macro-escrow-tracker!)
  (define dec-t-bld (step-priority-macro-brain (mk-t-rebound 410) #:scenario-weights STALE-ANTI-ALLIN-WEIGHTS))
  (check! (and (eq? (macro-brain-decision-saving-for dec-t-esc) 'command-center)
               (not (not (memq 'command-center (sched-ids dec-t-bld)))))
          (format "2d. Terran post-hold at 4:15 (34w, 2 Rax) escrows 3rd CC at 240M (sav=~s) and schedules CC at 410M (sched=~s)"
                  (macro-brain-decision-saving-for dec-t-esc) (sched-ids dec-t-bld)))

  ;; 2e. Negative PMB guards: active attack, 1-base proxy all-in, or overwhelming imminent EHP suppresses 3rd Nexus
  (reset-macro-escrow-tracker!)
  (define dec-p-atk (step-priority-macro-brain (mk-p-rebound 410 (hasheq) #t) #:scenario-weights STALE-ANTI-ALLIN-WEIGHTS))
  (reset-macro-escrow-tracker!)
  (define dec-p-1b (step-priority-macro-brain (mk-p-rebound 410 (hasheq 'enemy-one-base-allin? #t)) #:scenario-weights STALE-ANTI-ALLIN-WEIGHTS))
  (reset-macro-escrow-tracker!)
  (define dec-p-low-ehp (step-priority-macro-brain (mk-p-rebound 410 (hasheq 'imminent-enemy-ehp 2600.0)) #:scenario-weights STALE-ANTI-ALLIN-WEIGHTS))
  (check! (and (not (memq 'nexus (sched-ids dec-p-atk)))
               (not (memq 'nexus (sched-ids dec-p-1b)))
               (not (memq 'nexus (sched-ids dec-p-low-ehp))))
          (format "2e. Negative PMB guard: blocks 3rd Nexus under attack (~s), 1-base all-in (~s), or low EHP (~s)"
                  (sched-ids dec-p-atk) (sched-ids dec-p-1b) (sched-ids dec-p-low-ehp)))

  ;; 2f. Survival Tech Protection: WarpGate, Stimpack, MetabolicBoost, and Lair are NEVER starved when cash-ready
  (reset-macro-escrow-tracker!)
  (define dec-wg
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Protoss #:enemy-race 'Terran #:frame (SC2-SECONDS->FRAMES 255.0)
      #:minerals 240 #:gas 60 #:supply-used 52 #:supply-cap 70 #:supply-left 18 #:workers 34 #:active-bases 2
      #:mineral-harvesters 28 #:gas-harvesters 6 #:army-supply 16 #:enemy-threat-supply 0 #:under-attack? #f
      #:ready-building-counts (hasheq 'nexus 2 'pylon 6 'gateway 2 'cybernetics-core 1 'assimilator 2)
      #:total-building-counts (hasheq 'nexus 2 'pylon 6 'gateway 2 'cybernetics-core 1 'assimilator 2)
      #:unit-counts (hasheq 'probe 34 'stalker 7)
      #:open-facility-slots (hasheq 'townhall 2 'gateway 2 'cybernetics-core 1))))
  (reset-macro-escrow-tracker!)
  (define dec-stim
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Terran #:enemy-race 'Protoss #:frame (SC2-SECONDS->FRAMES 255.0)
      #:minerals 240 #:gas 120 #:supply-used 52 #:supply-cap 70 #:supply-left 18 #:workers 34 #:active-bases 2
      #:mineral-harvesters 28 #:gas-harvesters 6 #:army-supply 16 #:enemy-threat-supply 0 #:under-attack? #f
      #:ready-building-counts (hasheq 'orbital-command 2 'supply-depot 6 'barracks 2 'barracks-techlab 1 'factory 1 'refinery 2)
      #:total-building-counts (hasheq 'orbital-command 2 'supply-depot 6 'barracks 2 'barracks-techlab 1 'factory 1 'refinery 2)
      #:unit-counts (hasheq 'scv 34 'marine 10 'marauder 3)
      #:open-facility-slots (hasheq 'townhall 2 'barracks 1 'barracks-techlab 1 'factory 1))))
  (reset-macro-escrow-tracker!)
  (define dec-speed
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Zerg #:enemy-race 'Terran #:frame (SC2-SECONDS->FRAMES 185.0)
      #:minerals 200 #:gas 110 #:supply-used 44 #:supply-cap 58 #:supply-left 14 #:workers 28 #:active-bases 2
      #:mineral-harvesters 25 #:gas-harvesters 3 #:army-supply 12 #:enemy-threat-supply 0 #:under-attack? #f
      #:ready-building-counts (hasheq 'hatchery 2 'spawning-pool 1 'extractor 1)
      #:total-building-counts (hasheq 'hatchery 2 'spawning-pool 1 'extractor 1)
      #:unit-counts (hasheq 'drone 28 'queen 2 'zergling 12 'overlord 5)
      #:open-facility-slots (hasheq 'townhall 2 'larva 4 'spawning-pool 1))))
  (reset-macro-escrow-tracker!)
  (define dec-lair
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Zerg #:enemy-race 'Terran #:frame (SC2-SECONDS->FRAMES 210.0)
      #:minerals 200 #:gas 110 #:supply-used 48 #:supply-cap 66 #:supply-left 18 #:workers 32 #:active-bases 2
      #:mineral-harvesters 26 #:gas-harvesters 6 #:army-supply 14 #:enemy-threat-supply 0 #:under-attack? #f
      #:ready-building-counts (hasheq 'hatchery 2 'spawning-pool 1 'roach-warren 1 'extractor 2)
      #:total-building-counts (hasheq 'hatchery 2 'spawning-pool 1 'roach-warren 1 'extractor 2)
      #:researched-upgrades '(metabolic-boost)
      #:unit-counts (hasheq 'drone 32 'queen 2 'roach 5 'overlord 6)
      #:open-facility-slots (hasheq 'townhall 2 'larva 4))))
  (check! (and (not (not (memq 'warp-gate-research (sched-ids dec-wg))))
               (not (not (memq 'stimpack (sched-ids dec-stim))))
               (not (not (memq 'metabolic-boost (sched-ids dec-speed))))
               (not (not (memq 'lair (sched-ids dec-lair)))))
          (format "2f. Core cash-ready tech never starved by 3rd-base rebound (wg=~s stim=~s speed=~s lair=~s)"
                  (sched-ids dec-wg) (sched-ids dec-stim) (sched-ids dec-speed) (sched-ids dec-lair)))

  ;; 2f2. Fleet Beacon vs Tempests & 1-OC Cannon-Rush Siege Tank are never starved by 3rd-base rebound
  (reset-macro-escrow-tracker!)
  (define dec-fb-tempest
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Protoss #:enemy-race 'Protoss #:frame (SC2-SECONDS->FRAMES 270.0)
      #:minerals 340 #:gas 210 #:supply-used 62 #:supply-cap 86 #:workers 38 #:active-bases 2
      #:mineral-harvesters 28 #:gas-harvesters 10 #:army-supply 22 #:enemy-threat-supply 10
      #:under-attack? #f #:requires-anti-air? #t
      #:ready-building-counts (hasheq 'nexus 2 'pylon 9 'warp-gate 4 'cybernetics-core 1 'stargate 1 'assimilator 4)
      #:total-building-counts (hasheq 'nexus 2 'pylon 9 'warp-gate 4 'cybernetics-core 1 'stargate 1 'assimilator 4)
      #:researched-upgrades '(warp-gate-research)
      #:unit-counts (hasheq 'probe 38 'stalker 8 'void-ray 1)
      #:enemy-unit-counts (hasheq 'tempest 2 'stalker 3)
      #:open-facility-slots (hasheq 'townhall 2 'warp-gate 2 'stargate 1))))
  (reset-macro-escrow-tracker!)
  (define dec-1oc-tank
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Terran #:enemy-race 'Protoss #:frame (SC2-SECONDS->FRAMES 260.0)
      #:minerals 220 #:gas 140 #:supply-used 46 #:supply-cap 62 #:workers 34 #:active-bases 2
      #:mineral-harvesters 28 #:gas-harvesters 6 #:army-supply 14 #:enemy-threat-supply 6 #:under-attack? #f
      #:ready-building-counts (hasheq 'orbital-command 1 'command-center 1 'supply-depot 5
                                      'barracks 2 'factory 1 'factory-techlab 1 'bunker 1 'refinery 2)
      #:total-building-counts (hasheq 'orbital-command 1 'command-center 1 'supply-depot 5
                                      'barracks 2 'factory 1 'factory-techlab 1 'bunker 1 'refinery 2)
      #:unit-counts (hasheq 'scv 34 'marine 8 'siege-tank 1)
      #:enemy-unit-counts (hasheq 'stalker 2)
      #:enemy-building-counts (hasheq 'nexus 1 'photon-cannon 2 'pylon 2)
      #:open-facility-slots (hasheq 'townhall 2 'barracks 1 'factory 1))))
  (check! (not (not (memq 'fleet-beacon (sched-ids dec-fb-tempest))))
          (format "2f2. PvP vs Tempests schedules cash-ready fleet-beacon ahead of 3rd Nexus (sched=~s)"
                  (sched-ids dec-fb-tempest)))
  (check! (not (not (memq 'siege-tank (sched-ids dec-1oc-tank))))
          (format "2f3. 1-OC cannon-rush defense schedules cash-ready siege-tank ahead of 3rd CC (sched=~s)"
                  (sched-ids dec-1oc-tank)))

  ;; 2g. Worker saturation policy kickstarts Zerg 3rd Hatchery at 3:45 (5040f <= 6048f) with >=28 workers
  (define sat-st (make-worker-sat-state))
  (define b1 (sat-base-info 1 'hatchery 30.0 30.0 #t #f 16 16 #f '(501 502 503 504 505 506)))
  (define b2 (sat-base-info 2 'hatchery 60.0 30.0 #t #f 14 16 #f '(511 512 513 514 515 516)))
  (define b3 (sat-base-info 3 'hatchery 60.0 60.0 #f #f 0 16 #f '(521 522 523 524 525 526)))
  (define mins-all
    (append (for/list ([i (in-range 6)]) (sat-mineral-info (+ 501 i) 26.0 (+ 28.0 i) 1500 1 #t))
            (for/list ([i (in-range 6)]) (sat-mineral-info (+ 511 i) 56.0 (+ 28.0 i) 1500 2 #t))
            (for/list ([i (in-range 6)]) (sat-mineral-info (+ 521 i) 56.0 (+ 58.0 i) 1500 3 #t))))
  (define drones-30
    (append (for/list ([i (in-range 16)]) (sat-worker-info (+ 100 i) 'drone 27.0 30.0 298 501 #f #f #f #f))
            (for/list ([i (in-range 14)]) (sat-worker-info (+ 200 i) 'drone 57.0 30.0 298 511 #f #f #f #f))))
  (define sat-dirs
    (evaluate-worker-saturation-policy!
     sat-st #:loop 5040 #:race 'Zerg #:minerals 120 #:gas 40
     #:workers drones-30 #:bases (list b1 b2 b3) #:gas-buildings '() #:minerals-fields mins-all))
  (define xfer-to-b3
    (filter (lambda (d)
              (and (eq? (sat-directive-kind d) 'harvest-gather)
                   (memv (sat-directive-target-tag d) '(521 522 523 524 525 526))))
            sat-dirs))
  (check! (pair? xfer-to-b3)
          (format "2g. worker-saturation-policy kickstarts coming-online Zerg 3rd Hatchery at 3:45 (5040f) with 30w (dirs=~s)"
                  xfer-to-b3)))

;; -----------------------------------------------------------------------------
;; 3. 3rd-Base 5th-6th Vespene Ramp (< 350G) vs Gas-Float Suppression (>= 600G)
;; -----------------------------------------------------------------------------
(let ()
  ;; 3a. Zerg 3 bases completed, 40 workers, 200M/180G, 4 Extractors -> unlocks & schedules Extractor #5
  (reset-macro-escrow-tracker!)
  (define (mk-z-gas4 gas-amt)
    (make-macro-world-state
     #:race 'Zerg #:enemy-race 'Terran #:frame (SC2-SECONDS->FRAMES 330.0)
     #:minerals 220 #:gas gas-amt #:supply-used 76 #:supply-cap 102
     #:workers 40 #:active-bases 3 #:mineral-harvesters 28 #:gas-harvesters 12
     #:army-supply 28 #:enemy-threat-supply 6 #:under-attack? #f
     #:ready-building-counts (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'roach-warren 1 'hydralisk-den 1
                                     'evolution-chamber 2 'extractor 4)
     #:total-building-counts (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'roach-warren 1 'hydralisk-den 1
                                     'evolution-chamber 2 'extractor 4)
     #:researched-upgrades '(metabolic-boost)
     #:unit-counts (hasheq 'drone 40 'queen 4 'roach 8 'hydralisk 4 'overlord 12)
     #:open-facility-slots (hasheq 'townhall 3 'larva 5)))
  (define dec-z-gas5 (step-priority-macro-brain (mk-z-gas4 180)))
  (reset-macro-escrow-tracker!)
  (define dec-z-float (step-priority-macro-brain (mk-z-gas4 620)))
  (check! (not (not (memq 'extractor (sched-ids dec-z-gas5))))
          (format "3a. Zerg on 3 bases at 40w, 220M/180G unlocks Extractor #5 (sched=~s)"
                  (sched-ids dec-z-gas5)))
  (check! (not (memq 'extractor (sched-ids dec-z-float)))
          (format "3b. Zerg gas-floating at 620G suppresses Extractor #5 (sched=~s)"
                  (sched-ids dec-z-float)))

  ;; 3c/3d/3e. Protoss with 3rd Nexus at 0.72 progress (active=2, total=3) & 42w unlocks Assimilator #5,
  ;;           while 0.30 progress (<0.65) or 620G float suppresses it!
  (define (mk-p-3rd-prog prog gas-amt [act-bases 2])
    (obs-hash->macro-world-state
     (hasheq 'race 'Protoss 'enemy-race 'Terran 'frame (SC2-SECONDS->FRAMES 340.0)
             'active-bases act-bases
             'minerals 230 'gas gas-amt 'supply-used 82 'supply-cap 110
             'army-supply 30 'enemy-threat-supply 6 'under-attack? #f
             'ally-units (append (for/list ([i (in-range 42)]) (hasheq 'id (+ 10 i) 'type 'probe))
                                 (for/list ([i (in-range 9)]) (hasheq 'id (+ 100 i) 'type 'stalker))
                                 (for/list ([i (in-range 3)]) (hasheq 'id (+ 130 i) 'type 'immortal)))
             'ally-buildings (append
                              (for/list ([i (in-range 8)]) (hasheq 'id (+ 200 i) 'type 'pylon 'build-progress 1.0))
                              (list (hasheq 'id 1 'type 'nexus 'build-progress 1.0)
                                    (hasheq 'id 2 'type 'nexus 'build-progress 1.0)
                                    (hasheq 'id 3 'type 'nexus 'build-progress prog)
                                    (hasheq 'id 4 'type 'cybernetics-core 'build-progress 1.0)
                                    (hasheq 'id 5 'type 'twilight-council 'build-progress 1.0)
                                    (hasheq 'id 6 'type 'robotics-facility 'build-progress 1.0)
                                    (hasheq 'id 16 'type 'robotics-bay 'build-progress 1.0)
                                    (hasheq 'id 7 'type 'forge 'build-progress 1.0)
                                    (hasheq 'id 8 'type 'warp-gate 'build-progress 1.0)
                                    (hasheq 'id 9 'type 'warp-gate 'build-progress 1.0)
                                    (hasheq 'id 10 'type 'warp-gate 'build-progress 1.0)
                                    (hasheq 'id 11 'type 'warp-gate 'build-progress 1.0)
                                    (hasheq 'id 12 'type 'assimilator 'build-progress 1.0)
                                    (hasheq 'id 13 'type 'assimilator 'build-progress 1.0)
                                    (hasheq 'id 14 'type 'assimilator 'build-progress 1.0)
                                    (hasheq 'id 15 'type 'assimilator 'build-progress 1.0)))
             'researched-upgrades '(warp-gate-research)
             'open-facility-slots (hasheq 'townhall 2 'warp-gate 1 'robotics-facility 0))))
  (reset-macro-escrow-tracker!)
  (define dec-p-prog72 (step-priority-macro-brain (mk-p-3rd-prog 0.72 180 2)))
  (reset-macro-escrow-tracker!)
  (define dec-p-prog30 (step-priority-macro-brain (mk-p-3rd-prog 0.30 180 2)))
  (reset-macro-escrow-tracker!)
  (define dec-p-float (step-priority-macro-brain (mk-p-3rd-prog 1.0 620 3)))
  (check! (not (not (memq 'assimilator (sched-ids dec-p-prog72))))
          (format "3c. Protoss w/ 3rd Nexus at 0.72 progress (active=2, total=3), 42w, 230M/180G schedules Assimilator #5 (sched=~s)"
                  (sched-ids dec-p-prog72)))
  (check! (not (memq 'assimilator (sched-ids dec-p-prog30)))
          (format "3d. Negative guard: Protoss w/ 3rd Nexus at 0.30 progress (<0.65, active=2) holds 5th Assimilator (sched=~s)"
                  (sched-ids dec-p-prog30)))
  (check! (not (memq 'assimilator (sched-ids dec-p-float)))
          (format "3e. Protoss gas-floating at 620G suppresses Assimilator #5 (sched=~s)"
                  (sched-ids dec-p-float)))

  ;; 3f/3g. Terran on 3 bases, 42w, 220M/200G with 5 Refineries schedules Refinery #6, and suppresses at 620G!
  (define (mk-t-gas5 gas-amt)
    (make-macro-world-state
     #:race 'Terran #:enemy-race 'Zerg #:frame (SC2-SECONDS->FRAMES 360.0)
     #:minerals 230 #:gas gas-amt #:supply-used 88 #:supply-cap 118
     #:workers 42 #:active-bases 3 #:mineral-harvesters 27 #:gas-harvesters 15
     #:army-supply 34 #:enemy-threat-supply 8 #:under-attack? #f
     #:ready-building-counts (hasheq 'orbital-command 3 'supply-depot 10 'barracks 5 'barracks-techlab 1
                                     'barracks-reactor 3 'factory 1 'factory-techlab 1 'starport 1
                                     'engineering-bay 2 'armory 1 'refinery 5)
     #:total-building-counts (hasheq 'orbital-command 3 'supply-depot 10 'barracks 5 'barracks-techlab 1
                                     'barracks-reactor 3 'factory 1 'factory-techlab 1 'starport 1
                                     'engineering-bay 2 'armory 1 'refinery 5)
     #:researched-upgrades '(stimpack combat-shields)
     #:unit-counts (hasheq 'scv 42 'marine 18 'marauder 3 'siege-tank 3 'medivac 2)
     #:open-facility-slots (hasheq 'townhall 3 'barracks 1 'factory 0 'starport 0)))
  (reset-macro-escrow-tracker!)
  (define dec-t-gas6 (step-priority-macro-brain (mk-t-gas5 200)))
  (reset-macro-escrow-tracker!)
  (define dec-t-float (step-priority-macro-brain (mk-t-gas5 620)))
  (check! (not (not (memq 'refinery (sched-ids dec-t-gas6))))
          (format "3f. Terran on 3 bases at 42w, 230M/200G unlocks Refinery #6 (sched=~s)"
                  (sched-ids dec-t-gas6)))
  (check! (not (memq 'refinery (sched-ids dec-t-float)))
          (format "3g. Terran gas-floating at 620G suppresses Refinery #6 (sched=~s)"
                  (sched-ids dec-t-float)))
  (check! (and (third-base-vespene-ramp-ready?
                'Zerg #:active-bases 2 #:total-bases 3 #:third-base-progress 0.65
                #:workers 40 #:minerals 150 #:gas 349)
               (not (third-base-vespene-ramp-ready?
                     'Zerg #:active-bases 2 #:total-bases 3 #:third-base-progress 0.65
                     #:workers 40 #:minerals 150 #:gas 350))
               (not (third-base-vespene-ramp-ready?
                     'Protoss #:active-bases 3 #:total-bases 3 #:third-base-progress 1.0
                     #:workers 41 #:minerals 200 #:gas 150)))
          "3h. Exact boundary check on third-base-vespene-ramp-ready? (0.65 progress, 40Z/42P-T, 150M, <350G)"))

(printf "=== Summary: ~a passed, ~a failed ===\n" pass-cnt fail-cnt)
(when (> fail-cnt 0)
  (exit 1))
