#lang racket/base

;; =============================================================================
;; `tests/l95c-gas-starve-and-anti-siege-test.rkt`
;; Loop 95C Lane 2 Regression Suite:
;;   1. Part A: Proportional `< 115M & >= 260G` Mineral-Starved Gas-Harvester Pull,
;;      `>= 150G` `saving-gas` Core Tech Protection, Schmitt Hysteresis, &
;;      `< 135M & >= 260G` Extra-Geyser Suppression (`> 2` Geysers)
;;   2. Part B: ZvT Anti-Mass-Siege-Tank Escalation (`>= 2` Tanks Ravager Morph +
;;      `comp-mix >= 0.24`, `>= 4` Tanks 3-Base `InfestationPit -> Hive -> Viper`
;;      & `Spire -> GreaterSpire -> BroodLord`) & TvT Anti-Mass-Reaper (`>= 4`
;;      Reapers `< 9000f` Counter Priority over Naked 3rd Barracks / Unescorted CC)
;; =============================================================================

(require racket/list
         "../lib/econ/escrow-engine.rkt"
         "../lib/plan/worker-saturation-policy.rkt"
         "../lib/plan/macro-game-plan.rkt"
         "../lib/priority-macro-brain.rkt")

(define passed 0)
(define failed 0)

(define (check! cond-val msg)
  (if cond-val
      (begin
        (set! passed (add1 passed))
        (printf "  [PASS] ~a\n" msg))
      (begin
        (set! failed (add1 failed))
        (eprintf "  [FAIL] ~a\n" msg))))

(define (mk-w tag x y #:type [ut 'probe] #:ab [ab 298] #:tgt [tgt 0])
  (sat-worker-info tag ut x y ab tgt #f #f #f #f))

(define (mk-b tag x y #:type [ut 'nexus] #:asgn [asgn 10] #:ideal [ideal 16] #:patches [patches '()])
  (sat-base-info tag ut x y #t #f asgn ideal #f patches))

(define (mk-g tag x y #:type [ut 'assimilator] #:asgn [asgn 3] #:base [nb 1])
  (sat-gas-info tag ut x y #t 1800 asgn 3 nb #f))

(define (mk-m tag x y #:owner [owner 1])
  (sat-mineral-info tag x y 1500 owner #t))

(printf "=== Loop 95C Gas-Starve Pull, ZvT Anti-Siege-Tank & TvT Anti-Mass-Reaper Tests ===\n")

;; -----------------------------------------------------------------------------
;; Part A.1: Entry boundaries & proportional target harvesters
;; -----------------------------------------------------------------------------
(check! (and (mineral-starved-gas-pull-active? 2 90 265)
             (mineral-starved-gas-pull-active? 3 114 260)
             (not (mineral-starved-gas-pull-active? 1 70 340))
             (not (mineral-starved-gas-pull-active? 2 115 320))
             (not (mineral-starved-gas-pull-active? 2 85 259)))
        "A1. mineral-starved-gas-pull-active? enforces >=2 geysers, <115M, >=260G, and >=2.25x ratio")

(check! (and (= (mineral-starved-gas-target-harvesters 2 6 85 290) 3)
             (= (mineral-starved-gas-target-harvesters 3 9 90 310) 3)
             (= (mineral-starved-gas-target-harvesters 4 12 95 340) 4)
             (= (mineral-starved-gas-target-harvesters 6 18 100 360) 6)
             (= (mineral-starved-gas-target-harvesters 3 2 90 310) 2)
             (= (mineral-starved-gas-target-harvesters 3 9 140 310) 9))
        "A2. mineral-starved-gas-target-harvesters caps to min(normal, max(3, geysers)) so gas income never hits 0")

;; -----------------------------------------------------------------------------
;; Part A.2: >= 150G saving-gas core tech/unit protection (pure + PMB live)
;; -----------------------------------------------------------------------------
(check! (and (not (mineral-starved-gas-pull-active? 3 80 300 #:saving-gas-cost 150))
             (not (mineral-starved-gas-pull-active? 3 80 300 #:saving-gas-cost 200))
             (not (mineral-starved-gas-pull-active? 4 120 240 #:saving-gas-cost 150 #:currently-pulled? #t))
             (= (mineral-starved-gas-target-harvesters 3 9 80 300 #:saving-gas-cost 150) 9)
             (= (mineral-starved-gas-target-harvesters 4 12 80 300 #:saving-gas-cost 200) 12))
        "A3. >=150G saving-gas-cost blocks entry and immediately cancels active pull")

;; Live PMB saving-for >=150G tech/units at 90M / 280G: Spire, Colossus, RoboBay, FleetBeacon, Blink, Hive, InfestationPit
(let ()
  (reset-macro-escrow-tracker!)
  ;; 1) Zerg saving for Spire (200M/200G) vs Battlecruiser at 90M/280G on 4 Extractors (12 gas harvesters)
  (define ws-spire
    (make-macro-world-state
     #:race 'Zerg #:enemy-race 'Terran #:frame 6000
     #:minerals 90 #:gas 280 #:supply-used 62 #:supply-cap 76
     #:workers 40 #:active-bases 2 #:gas-harvesters 12 #:mineral-harvesters 28
     #:ready-building-counts (hasheq 'hatchery 1 'lair 1 'spawning-pool 1 'hydralisk-den 1 'extractor 4)
     #:total-building-counts (hasheq 'hatchery 1 'lair 1 'spawning-pool 1 'hydralisk-den 1 'extractor 4)
     #:unit-counts (hasheq 'drone 40 'overlord 8 'queen 4 'zergling 16)
     #:enemy-unit-counts (hasheq 'battlecruiser 1)
     #:open-facility-slots (hasheq 'larva 4 'townhall 2 'spawning-pool 1)
     #:army-supply 16 #:requires-anti-air? #t))
  (define dec-spire (step-priority-macro-brain ws-spire))
  (define des-w-spire (hash-ref (macro-brain-decision-flow-demand dec-spire) 'desired-gas-workers 0))
  (check! (and (eq? (macro-brain-decision-saving-for dec-spire) 'spire)
               (> des-w-spire 4))
          (format "A4. Live PMB saving for Spire (200G) at 90M/280G protects gas harvesters (sav=~a des-gas-w=~a)"
                  (macro-brain-decision-saving-for dec-spire) des-w-spire))

  ;; 2) Protoss saving for Colossus (300M/200G) at 95M/285G on 4 Assimilators
  (reset-macro-escrow-tracker!)
  (define ws-colossus
    (make-macro-world-state
     #:race 'Protoss #:enemy-race 'Terran #:frame 7200
     #:minerals 95 #:gas 285 #:supply-used 72 #:supply-cap 86
     #:workers 42 #:active-bases 2 #:gas-harvesters 12 #:mineral-harvesters 30
     #:ready-building-counts (hasheq 'nexus 2 'pylon 6 'gateway 4 'warp-gate 4 'cybernetics-core 1
                                     'robotics-facility 1 'robotics-bay 1 'assimilator 4)
     #:total-building-counts (hasheq 'nexus 2 'pylon 6 'gateway 4 'warp-gate 4 'cybernetics-core 1
                                     'robotics-facility 1 'robotics-bay 1 'assimilator 4)
     #:unit-counts (hasheq 'probe 42 'stalker 8 'zealot 4 'immortal 2)
     #:enemy-unit-counts (hasheq 'marine 18 'marauder 4 'medivac 2)
     #:open-facility-slots (hasheq 'townhall 0 'warp-gate 2 'robotics-facility 1 'robotics-bay 1)
     #:army-supply 28))
  (define dec-colossus (step-priority-macro-brain ws-colossus))
  (define des-w-colossus (hash-ref (macro-brain-decision-flow-demand dec-colossus) 'desired-gas-workers 0))
  (check! (and (eq? (macro-brain-decision-saving-for dec-colossus) 'colossus)
               (> des-w-colossus 4))
          (format "A5. Live PMB saving for Colossus (200G) at 95M/285G protects gas harvesters (sav=~a des-gas-w=~a)"
                  (macro-brain-decision-saving-for dec-colossus) des-w-colossus))

  ;; 3) Zerg saving for InfestationPit (100M/100G -> Hive T3 chain) at 85M/275G on 4 Extractors vs 5 Siege Tanks
  (reset-macro-escrow-tracker!)
  (define ws-pit
    (make-macro-world-state
     #:race 'Zerg #:enemy-race 'Terran #:frame 8200
     #:minerals 85 #:gas 275 #:supply-used 84 #:supply-cap 100
     #:workers 46 #:active-bases 3 #:gas-harvesters 12 #:mineral-harvesters 34
     #:ready-building-counts (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'roach-warren 1 'spire 1 'extractor 4)
     #:total-building-counts (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'roach-warren 1 'spire 1 'extractor 4)
     #:unit-counts (hasheq 'drone 46 'overlord 11 'queen 4 'roach 6 'ravager 6 'zergling 12)
     #:enemy-unit-counts (hasheq 'siege-tank 3 'siege-tank-sieged 2 'marine 8)
     #:open-facility-slots (hasheq 'larva 0 'townhall 3 'spawning-pool 1 'roach-warren 1 'spire 1)
     #:army-supply 38))
  (define dec-pit (step-priority-macro-brain ws-pit))
  (define des-w-pit (hash-ref (macro-brain-decision-flow-demand dec-pit) 'desired-gas-workers 0))
  (check! (and (eq? (macro-brain-decision-saving-for dec-pit) 'infestation-pit)
               (> des-w-pit 4))
          (format "A6. Live PMB saving for InfestationPit->Hive chain at 85M/275G protects gas harvesters (sav=~a des-gas-w=~a)"
                  (macro-brain-decision-saving-for dec-pit) des-w-pit))

  ;; 4) Protoss saving for RoboticsBay (150M/150G) at 95M/275G on 4 Assimilators
  (reset-macro-escrow-tracker!)
  (define ws-robobay
    (make-macro-world-state
     #:race 'Protoss #:enemy-race 'Terran #:frame 6800
     #:minerals 95 #:gas 275 #:supply-used 66 #:supply-cap 82
     #:workers 40 #:active-bases 2 #:gas-harvesters 12 #:mineral-harvesters 28
     #:ready-building-counts (hasheq 'nexus 2 'pylon 6 'gateway 4 'warp-gate 4 'cybernetics-core 1
                                     'robotics-facility 1 'assimilator 4)
     #:total-building-counts (hasheq 'nexus 2 'pylon 6 'gateway 4 'warp-gate 4 'cybernetics-core 1
                                     'robotics-facility 1 'assimilator 4)
     #:unit-counts (hasheq 'probe 40 'stalker 8 'zealot 4 'immortal 2)
     #:enemy-unit-counts (hasheq 'marine 18 'marauder 4 'medivac 2)
     #:open-facility-slots (hasheq 'townhall 0 'warp-gate 2 'robotics-facility 0)
     #:army-supply 28))
  (define dec-robobay (step-priority-macro-brain ws-robobay))
  (define des-w-robobay (hash-ref (macro-brain-decision-flow-demand dec-robobay) 'desired-gas-workers 0))
  (check! (and (eq? (macro-brain-decision-saving-for dec-robobay) 'robotics-bay)
               (> des-w-robobay 4))
          (format "A6b. Live PMB saving for RoboticsBay (150G) at 95M/275G protects gas harvesters (sav=~a des-gas-w=~a)"
                  (macro-brain-decision-saving-for dec-robobay) des-w-robobay))

  ;; 5) Once surplus gas >= saving_gas + 160G (e.g. 95M / 420G saving for 200G Colossus), bottleneck is 100% minerals -> pull to 4!
  (reset-macro-escrow-tracker!)
  (define dec-colossus-420g
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Protoss #:enemy-race 'Terran #:frame 7200
      #:minerals 95 #:gas 420 #:supply-used 72 #:supply-cap 86
      #:workers 42 #:active-bases 2 #:gas-harvesters 12 #:mineral-harvesters 30
      #:ready-building-counts (hasheq 'nexus 2 'pylon 6 'gateway 4 'warp-gate 4 'cybernetics-core 1
                                      'robotics-facility 1 'robotics-bay 1 'assimilator 4)
      #:total-building-counts (hasheq 'nexus 2 'pylon 6 'gateway 4 'warp-gate 4 'cybernetics-core 1
                                      'robotics-facility 1 'robotics-bay 1 'assimilator 4)
      #:unit-counts (hasheq 'probe 42 'stalker 8 'sentry 2 'immortal 2)
      #:enemy-unit-counts (hasheq 'marine 18 'marauder 6)
      #:open-facility-slots (hasheq 'townhall 2 'warp-gate 4 'robotics-facility 1)
      #:army-supply 30)))
  (define des-w-col-420g (hash-ref (macro-brain-decision-flow-demand dec-colossus-420g) 'desired-gas-workers 0))
  (check! (= des-w-col-420g 4)
          (format "A6c. Live PMB saving for Colossus (200G) at 95M/420G (>=360G surplus) pulls gas harvesters to 4 (got ~a)"
                  des-w-col-420g)))

;; -----------------------------------------------------------------------------
;; Part A.3: Schmitt hysteresis + physical worker-saturation-policy transfer
;; -----------------------------------------------------------------------------
(check! (and (mineral-starved-gas-pull-active? 3 145 215 #:currently-pulled? #t)
             (mineral-starved-gas-pull-active? 3 184 195 #:currently-pulled? #t)
             (not (mineral-starved-gas-pull-active? 3 185 240 #:currently-pulled? #t))
             (not (mineral-starved-gas-pull-active? 3 140 194 #:currently-pulled? #t)))
        "A7. Schmitt trigger stays active while <185M & >=195G and releases at >=185M or <195G")

(let ()
  (define st (make-worker-sat-state))
  (define b1 (mk-b 1 30.0 30.0 #:asgn 10 #:ideal 16 #:patches '(501 502 503 504)))
  (define b2 (mk-b 2 60.0 30.0 #:asgn 8 #:ideal 16 #:patches '(601 602 603 604)))
  (define mins (list (mk-m 501 25.0 29.0 #:owner 1) (mk-m 502 25.0 31.0 #:owner 1)
                     (mk-m 503 24.0 28.0 #:owner 1) (mk-m 504 24.0 32.0 #:owner 1)
                     (mk-m 601 55.0 29.0 #:owner 2) (mk-m 602 55.0 31.0 #:owner 2)
                     (mk-m 603 54.0 28.0 #:owner 2) (mk-m 604 54.0 32.0 #:owner 2)))
  (define gases (list (mk-g 11 30.0 24.0 #:asgn 3 #:base 1)
                      (mk-g 12 34.0 24.0 #:asgn 3 #:base 1)
                      (mk-g 13 60.0 24.0 #:asgn 3 #:base 2)))
  (define min-ws
    (append (for/list ([i (in-range 10)]) (mk-w (+ 100 i) 26.0 (+ 28.0 (* 0.3 i)) #:tgt 501))
            (for/list ([i (in-range 8)]) (mk-w (+ 150 i) 56.0 (+ 28.0 (* 0.3 i)) #:tgt 601))))
  (define gas-ws
    (append (for/list ([i (in-range 3)]) (mk-w (+ 200 i) 30.0 25.0 #:tgt 11))
            (for/list ([i (in-range 3)]) (mk-w (+ 210 i) 34.0 25.0 #:tgt 12))
            (for/list ([i (in-range 3)]) (mk-w (+ 220 i) 60.0 25.0 #:tgt 13))))
  (define all-ws (append min-ws gas-ws))
  (define min-tags '(501 502 503 504 601 602 603 604))

  ;; Step 1: Enter pull at 90M / 295G on 3 geysers (9 gas workers -> target 3, pulls 6 surplus to minerals!)
  (define dirs1
    (evaluate-worker-saturation-policy!
     st #:loop 3500 #:race 'Protoss #:minerals 90 #:gas 295
     #:workers all-ws #:bases (list b1 b2) #:gas-buildings gases #:minerals-fields mins))
  (define pull-dirs1
    (filter (lambda (d)
              (and (eq? (sat-directive-kind d) 'harvest-gather)
                   (memv (sat-directive-target-tag d) min-tags)
                   (ormap (lambda (t) (>= t 200)) (sat-directive-unit-tags d))))
            dirs1))
  (define pulled-cnt1 (for/sum ([d (in-list pull-dirs1)]) (length (sat-directive-unit-tags d))))
  (check! (= pulled-cnt1 6)
          (format "A8. evaluate-worker-saturation-policy! pulls 6 surplus gas workers (9->3) onto minerals at 90M/295G (pulled=~a)"
                  pulled-cnt1))

  ;; Step 2: Stay pulled in hysteresis band (155M / 215G) with 3 gas workers left -> 0 gas refills!
  (define gas-ws-after-pull
    (list (mk-w 200 30.0 25.0 #:tgt 11)
          (mk-w 210 34.0 25.0 #:tgt 12)
          (mk-w 220 60.0 25.0 #:tgt 13)))
  (define gases-after-pull
    (list (mk-g 11 30.0 24.0 #:asgn 1 #:base 1)
          (mk-g 12 34.0 24.0 #:asgn 1 #:base 1)
          (mk-g 13 60.0 24.0 #:asgn 1 #:base 2)))
  (define dirs2
    (evaluate-worker-saturation-policy!
     st #:loop 3700 #:race 'Protoss #:minerals 155 #:gas 215
     #:workers (append min-ws gas-ws-after-pull)
     #:bases (list b1 b2) #:gas-buildings gases-after-pull #:minerals-fields mins))
  (define gas-refill-dirs2
    (filter (lambda (d)
              (and (eq? (sat-directive-kind d) 'harvest-gather)
                   (memv (sat-directive-target-tag d) '(11 12 13))))
            dirs2))
  (check! (null? gas-refill-dirs2)
          "A9. Schmitt hysteresis holds 3 gas workers (1/geyser) without refilling at 155M/215G")

  ;; Step 3: Exit hysteresis once minerals recover >= 185M (210M / 215G) -> refills gas!
  (define dirs3
    (evaluate-worker-saturation-policy!
     st #:loop 3900 #:race 'Protoss #:minerals 210 #:gas 215
     #:mineral-demand-rate 600.0 #:gas-demand-rate 320.0
     #:workers (append min-ws gas-ws-after-pull)
     #:bases (list b1 b2) #:gas-buildings gases-after-pull #:minerals-fields mins))
  (define gas-refill-dirs3
    (filter (lambda (d)
              (and (eq? (sat-directive-kind d) 'harvest-gather)
                   (memv (sat-directive-target-tag d) '(11 12 13))))
            dirs3))
  (check! (pair? gas-refill-dirs3)
          "A10. Recovery to >=185M (210M/215G) releases Schmitt latch and resumes gas refill"))

;; Live PMB mineral-starved pull (not saving for >=150G tech) caps desired-gas-workers to max(3, geysers)
(let ()
  (reset-macro-escrow-tracker!)
  (define ws-pull
    (make-macro-world-state
     #:race 'Terran #:enemy-race 'Zerg #:frame 6200
     #:minerals 85 #:gas 290 #:supply-used 64 #:supply-cap 78
     #:workers 38 #:active-bases 2 #:gas-harvesters 9 #:mineral-harvesters 29
     #:ready-building-counts (hasheq 'command-center 2 'orbital-command 2 'supply-depot 6
                                     'barracks 3 'barracks-reactor 2 'barracks-techlab 1
                                     'factory 1 'starport 1 'refinery 3)
     #:total-building-counts (hasheq 'command-center 2 'orbital-command 2 'supply-depot 6
                                     'barracks 3 'barracks-reactor 2 'barracks-techlab 1
                                     'factory 1 'starport 1 'refinery 3)
     #:unit-counts (hasheq 'scv 38 'marine 14 'medivac 2)
     #:researched-upgrades '(stimpack combat-shield)
     #:open-facility-slots (hasheq 'townhall 2 'barracks 4 'factory 1 'starport 1)
     #:army-supply 18))
  (define dec-pull (step-priority-macro-brain ws-pull))
  (define des-w-pull (hash-ref (macro-brain-decision-flow-demand dec-pull) 'desired-gas-workers 99))
  (check! (= des-w-pull 3)
          (format "A11. Live PMB at 85M/290G (no >=150G save) sets desired-gas-workers = 3 on 3 Refineries (got ~a)"
                  des-w-pull))

  (reset-macro-escrow-tracker!)
  (define ws-pull4
    (make-macro-world-state
     #:race 'Terran #:enemy-race 'Zerg #:frame 7400
     #:minerals 90 #:gas 310 #:supply-used 78 #:supply-cap 94
     #:workers 46 #:active-bases 3 #:gas-harvesters 12 #:mineral-harvesters 34
     #:ready-building-counts (hasheq 'command-center 3 'orbital-command 3 'supply-depot 8
                                     'barracks 4 'barracks-reactor 3 'barracks-techlab 1
                                     'factory 1 'starport 1 'refinery 4)
     #:total-building-counts (hasheq 'command-center 3 'orbital-command 3 'supply-depot 8
                                     'barracks 4 'barracks-reactor 3 'barracks-techlab 1
                                     'factory 1 'starport 1 'refinery 4)
     #:unit-counts (hasheq 'scv 46 'marine 20 'medivac 2)
     #:researched-upgrades '(stimpack combat-shield)
     #:open-facility-slots (hasheq 'townhall 3 'barracks 5 'factory 1 'starport 1)
     #:army-supply 24))
  (define dec-pull4 (step-priority-macro-brain ws-pull4))
  (define des-w-pull4 (hash-ref (macro-brain-decision-flow-demand dec-pull4) 'desired-gas-workers 99))
  (check! (= des-w-pull4 4)
          (format "A11b. Live PMB at 90M/310G on 4 Refineries sets desired-gas-workers = 4 (1/geyser, got ~a)"
                  des-w-pull4)))

;; -----------------------------------------------------------------------------
;; Part A.4: Extra-geyser suppression (< 135M & >= 260G suppresses 3rd+ geyser)
;; -----------------------------------------------------------------------------
(check! (and (mineral-starved-extra-geyser-suppressed? 2 110 275)
             (mineral-starved-extra-geyser-suppressed? 3 134 260)
             (not (mineral-starved-extra-geyser-suppressed? 1 100 300))
             (not (mineral-starved-extra-geyser-suppressed? 2 135 300))
             (not (mineral-starved-extra-geyser-suppressed? 2 100 259)))
        "A12. mineral-starved-extra-geyser-suppressed? gates strictly on >=2 geysers, <135M, and >=260G")

(let ()
  (define gp-sup
    (build-macro-game-plan
     #:race 'Protoss #:enemy-race 'Terran #:frame 6400
     #:workers 44 #:active-bases 3 #:total-bases 3
     #:army-supply 26 #:enemy-threat-supply 0 #:under-attack? #f
     #:minerals 110 #:gas 280))
  (check! (<= (macro-game-plan-target-gas-geysers gp-sup) 2)
          (format "A13. build-macro-game-plan caps target-gas-geysers <= 2 at 110M/280G (got ~a)"
                  (macro-game-plan-target-gas-geysers gp-sup)))

  (reset-macro-escrow-tracker!)
  (define ws-no-3rd-gas
    (make-macro-world-state
     #:race 'Protoss #:enemy-race 'Terran #:frame 6400
     #:minerals 110 #:gas 280 #:supply-used 68 #:supply-cap 84
     #:workers 44 #:active-bases 3 #:gas-harvesters 6 #:mineral-harvesters 38
     #:ready-building-counts (hasheq 'nexus 3 'pylon 6 'gateway 4 'warp-gate 4 'cybernetics-core 1 'assimilator 2)
     #:total-building-counts (hasheq 'nexus 3 'pylon 6 'gateway 4 'warp-gate 4 'cybernetics-core 1 'assimilator 2)
     #:unit-counts (hasheq 'probe 44 'stalker 8 'zealot 4)
     #:open-facility-slots (hasheq 'townhall 3 'warp-gate 2)
     #:army-supply 24))
  (define dec-no-3rd-gas (step-priority-macro-brain ws-no-3rd-gas))
  (check! (and (not (memq 'assimilator (macro-brain-decision-scheduled-ids dec-no-3rd-gas)))
               (not (eq? (macro-brain-decision-saving-for dec-no-3rd-gas) 'assimilator)))
          (format "A14. step-priority-macro-brain suppresses 3rd Assimilator at 110M/280G (sched=~a sav=~a)"
                  (macro-brain-decision-scheduled-ids dec-no-3rd-gas)
                  (macro-brain-decision-saving-for dec-no-3rd-gas))))

;; -----------------------------------------------------------------------------
;; Part B.1: ZvT Anti-Siege-Tank (>= 2 Tanks Ravager >= 0.24 & morph; >= 4 Tanks 3-base T3)
;; -----------------------------------------------------------------------------
(let ()
  (define gp-2tank
    (build-macro-game-plan
     #:race 'Zerg #:enemy-race 'Terran #:frame 5600
     #:workers 38 #:active-bases 2 #:total-bases 3
     #:army-supply 24 #:enemy-threat-supply 12 #:under-attack? #f
     #:enemy-unit-counts (hasheq 'siege-tank 1 'siege-tank-sieged 1 'marine 12 'medivac 1)
     #:ready-bldg-counts (hasheq 'hatchery 1 'lair 1 'spawning-pool 1 'roach-warren 1 'baneling-nest 1)))
  (define rav-w (macro-game-plan-comp-weight gp-2tank 'ravager))
  (check! (>= rav-w 0.24)
          (format "B1. ZvT comp-mix raises 'ravager weight >= 0.24 vs 2 Siege Tanks + Bio (got ~a)"
                  rav-w))

  (check! (and (= (zerg-anti-tank-ravager-target 1) 0)
               (= (zerg-anti-tank-ravager-target 2) 3)
               (= (zerg-anti-tank-ravager-target 4) 5)
               (= (zerg-anti-tank-ravager-target 8) 7))
          "B2. zerg-anti-tank-ravager-target follows min(7, max(3, enemy-tanks + 1)) for >= 2 Tanks"))

;; Live PMB ZvT >= 2 Siege Tanks schedules Ravager morph (even with Marine+Tank bio-mech!)
(let ()
  (reset-macro-escrow-tracker!)
  (define ws-rav
    (make-macro-world-state
     #:race 'Zerg #:enemy-race 'Terran #:frame 5800
     #:minerals 130 #:gas 110 #:supply-used 66 #:supply-cap 82
     #:workers 38 #:active-bases 2 #:gas-harvesters 6 #:mineral-harvesters 32
     #:ready-building-counts (hasheq 'hatchery 1 'lair 1 'spawning-pool 1 'roach-warren 1 'baneling-nest 1 'extractor 2)
     #:total-building-counts (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'roach-warren 1 'baneling-nest 1 'extractor 2)
     #:unit-counts (hasheq 'drone 38 'overlord 9 'queen 3 'roach 3 'ravager 0 'zergling 14)
     #:enemy-unit-counts (hasheq 'siege-tank 1 'siege-tank-sieged 1 'marine 14)
     #:open-facility-slots (hasheq 'larva 3 'townhall 2 'roach 3 'zergling 14)
     #:army-supply 20))
  (define dec-rav (step-priority-macro-brain ws-rav))
  (check! (memq 'ravager (macro-brain-decision-scheduled-ids dec-rav))
          (format "B3. ZvT vs 2 Siege Tanks + 14 Marines schedules 'ravager morph at 130M/110G (sched=~a)"
                  (macro-brain-decision-scheduled-ids dec-rav)))

  ;; Non-starvation guard 1: Lair unstarted on 2 bases at 160M/110G (< 175G) -> morphs Lair before Ravager!
  (reset-macro-escrow-tracker!)
  (define ws-rav-lair
    (make-macro-world-state
     #:race 'Zerg #:enemy-race 'Terran #:frame 5200
     #:minerals 160 #:gas 110 #:supply-used 58 #:supply-cap 74
     #:workers 34 #:active-bases 2 #:gas-harvesters 6 #:mineral-harvesters 28
     #:ready-building-counts (hasheq 'hatchery 2 'spawning-pool 1 'roach-warren 1 'extractor 2)
     #:total-building-counts (hasheq 'hatchery 2 'spawning-pool 1 'roach-warren 1 'extractor 2)
     #:unit-counts (hasheq 'drone 34 'overlord 8 'queen 3 'roach 3 'ravager 0 'zergling 10)
     #:enemy-unit-counts (hasheq 'siege-tank 2 'marine 8)
     #:open-facility-slots (hasheq 'larva 3 'townhall 2 'roach 3)
     #:army-supply 16))
  (define dec-rav-lair (step-priority-macro-brain ws-rav-lair))
  (check! (and (memq 'lair (macro-brain-decision-scheduled-ids dec-rav-lair))
               (not (memq 'ravager (macro-brain-decision-scheduled-ids dec-rav-lair))))
          (format "B4. Ravager morph yields to unstarted Lair at 160M/110G (<175G) (sched=~a)"
                  (macro-brain-decision-scheduled-ids dec-rav-lair)))

  ;; Non-starvation guard 2: Capital Air (Battlecruiser) + 2 Tanks with Spire unstarted at 210M/210G -> builds Spire!
  (reset-macro-escrow-tracker!)
  (define ws-rav-spire
    (make-macro-world-state
     #:race 'Zerg #:enemy-race 'Terran #:frame 6400
     #:minerals 210 #:gas 210 #:supply-used 68 #:supply-cap 84
     #:workers 38 #:active-bases 2 #:gas-harvesters 6 #:mineral-harvesters 32
     #:ready-building-counts (hasheq 'hatchery 1 'lair 1 'spawning-pool 1 'roach-warren 1 'extractor 3)
     #:total-building-counts (hasheq 'hatchery 1 'lair 1 'spawning-pool 1 'roach-warren 1 'extractor 3)
     #:unit-counts (hasheq 'drone 38 'overlord 9 'queen 4 'roach 3 'ravager 0 'zergling 12)
     #:enemy-unit-counts (hasheq 'battlecruiser 1 'siege-tank 2)
     #:open-facility-slots (hasheq 'larva 3 'townhall 2 'roach 3)
     #:army-supply 18 #:requires-anti-air? #t))
  (define dec-rav-spire (step-priority-macro-brain ws-rav-spire))
  (check! (and (memq 'spire (macro-brain-decision-scheduled-ids dec-rav-spire))
               (not (memq 'ravager (macro-brain-decision-scheduled-ids dec-rav-spire))))
          (format "B5. Ravager morph never starves Spire (200M/200G) vs Capital Air + Tanks (sched=~a)"
                  (macro-brain-decision-scheduled-ids dec-rav-spire))))

;; Part B.1b: ZvT >= 4 Siege Tanks on >= 3 bases unlocks InfestationPit -> Hive -> Viper & Spire -> GreaterSpire -> BroodLord
(let ()
  (define gp-4tank
    (build-macro-game-plan
     #:race 'Zerg #:enemy-race 'Terran #:frame 7600
     #:workers 40 #:active-bases 3 #:total-bases 3
     #:army-supply 18 #:enemy-threat-supply 18 #:under-attack? #f
     #:enemy-unit-counts (hasheq 'siege-tank 2 'siege-tank-sieged 2 'marine 10)
     #:ready-bldg-counts (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'roach-warren 1)))
  (define roots (macro-game-plan-desired-tech-roots gp-4tank))
  (check! (and (memq 'infestation-pit roots)
               (memq 'hive roots)
               (memq 'spire roots)
               (memq 'greater-spire roots))
          (format "B6. 3-base ZvT vs 4 Siege Tanks unlocks Pit/Hive & Spire/GreaterSpire in desired-tech-roots (~a)"
                  roots))

  ;; Step 1 of T3 chain: Lair ready on 3 bases (36w, 18 army on Ling+Roach+Ravager) -> schedules InfestationPit / Spire!
  (reset-macro-escrow-tracker!)
  (define ws-t3-step1
    (make-macro-world-state
     #:race 'Zerg #:enemy-race 'Terran #:frame 7600
     #:minerals 220 #:gas 160 #:supply-used 68 #:supply-cap 86
     #:workers 36 #:active-bases 3 #:gas-harvesters 9 #:mineral-harvesters 27
     #:ready-building-counts (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'roach-warren 1 'extractor 3)
     #:total-building-counts (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'roach-warren 1 'extractor 3)
     #:unit-counts (hasheq 'drone 36 'overlord 9 'queen 3 'roach 4 'ravager 5 'zergling 8)
     #:enemy-unit-counts (hasheq 'siege-tank 3 'siege-tank-sieged 2)
     #:open-facility-slots (hasheq 'larva 2 'townhall 3 'roach 0)
     #:army-supply 27))
  (define dec-t3-step1 (step-priority-macro-brain ws-t3-step1))
  (check! (or (memq 'infestation-pit (macro-brain-decision-scheduled-ids dec-t3-step1))
              (memq 'spire (macro-brain-decision-scheduled-ids dec-t3-step1)))
          (format "B7. 3-base ZvT vs 5 Siege Tanks schedules InfestationPit/Spire immediately (sched=~a)"
                  (macro-brain-decision-scheduled-ids dec-t3-step1)))

  ;; Step 2 of T3 chain: Hive + Spire ready vs 6 Siege Tanks -> schedules Viper (>=2 target) / GreaterSpire!
  (reset-macro-escrow-tracker!)
  (define ws-t3-hive
    (make-macro-world-state
     #:race 'Zerg #:enemy-race 'Terran #:frame 9200
     #:minerals 280 #:gas 420 #:supply-used 98 #:supply-cap 118
     #:workers 50 #:active-bases 3 #:gas-harvesters 12 #:mineral-harvesters 38
     #:ready-building-counts (hasheq 'hatchery 2 'hive 1 'spawning-pool 1 'roach-warren 1
                                     'infestation-pit 1 'spire 1 'extractor 5)
     #:total-building-counts (hasheq 'hatchery 2 'hive 1 'spawning-pool 1 'roach-warren 1
                                     'infestation-pit 1 'spire 1 'extractor 5)
     #:unit-counts (hasheq 'drone 50 'overlord 13 'queen 4 'roach 6 'ravager 7 'corruptor 2 'viper 1)
     #:enemy-unit-counts (hasheq 'siege-tank 4 'siege-tank-sieged 2 'liberator-ag 1)
     #:open-facility-slots (hasheq 'larva 3 'townhall 3 'spire 1 'infestation-pit 1)
     #:army-supply 44))
  (define dec-t3-hive (step-priority-macro-brain ws-t3-hive))
  (define viper-goal
    (findf (lambda (n) (eq? (plan-goal-node-id n) 'viper))
           (dynamic-macro-plan-all-goals (macro-brain-decision-dynamic-plan dec-t3-hive))))
  (check! (and viper-goal
               (>= (plan-goal-node-target-count viper-goal) 2)
               (or (memq 'viper (macro-brain-decision-scheduled-ids dec-t3-hive))
                   (memq 'greater-spire (macro-brain-decision-scheduled-ids dec-t3-hive))))
          (format "B8. 3-base Hive+Spire ZvT vs 6 Tanks unlocks Viper (target=~a >= 2) & GreaterSpire (sched=~a)"
                  (and viper-goal (plan-goal-node-target-count viper-goal))
                  (macro-brain-decision-scheduled-ids dec-t3-hive))))

;; -----------------------------------------------------------------------------
;; Part B.2: TvT Anti-Mass-Reaper (>= 4 Reapers, frame < 9000, < 0.65x counters)
;; -----------------------------------------------------------------------------
(check! (and (terran-anti-mass-reaper-deficit? 'Terran #:frame 5400 #:enemy-reapers 4 #:hellions 2)
             (terran-anti-mass-reaper-deficit? 'Terran #:frame 8400 #:enemy-reapers 10 #:hellions 4 #:marauders 1 #:siege-tanks 0)
             (not (terran-anti-mass-reaper-deficit? 'Terran #:frame 8400 #:enemy-reapers 10 #:hellions 3 #:marauders 0 #:siege-tanks 2))
             (not (terran-anti-mass-reaper-deficit? 'Terran #:frame 9000 #:enemy-reapers 10 #:hellions 0))
             (not (terran-anti-mass-reaper-deficit? 'Terran #:frame 5400 #:enemy-reapers 3 #:hellions 0))
             (not (terran-anti-mass-reaper-deficit? 'Protoss #:frame 5400 #:enemy-reapers 8 #:hellions 0)))
        "B9. terran-anti-mass-reaper-deficit? enforces Terran, frame<9000, reapers>=4, and (H+M+2*T)<0.65*R")

;; TvT at frame 7800 (<9000) vs 10 Reapers with 10 Marines + 4 Hellions (4 < 6.5):
;; Must prioritize Hellion / Marauder / Siege Tank ahead of naked 3rd Barracks and unescorted 3rd CommandCenter!
(let ()
  (reset-macro-escrow-tracker!)
  (define ws-reaper-mid
    (make-macro-world-state
     #:race 'Terran #:enemy-race 'Terran #:frame 7800
     #:minerals 420 #:gas 150 #:supply-used 58 #:supply-cap 74
     #:workers 36 #:active-bases 2 #:gas-harvesters 6 #:mineral-harvesters 30
     #:ready-building-counts (hasheq 'orbital-command 2 'supply-depot 6
                                     'barracks 2 'barracks-techlab 1 'barracks-reactor 1
                                     'factory 1 'factory-techlab 1 'bunker 1 'refinery 2)
     #:total-building-counts (hasheq 'orbital-command 2 'supply-depot 6
                                     'barracks 2 'barracks-techlab 1 'barracks-reactor 1
                                     'factory 1 'factory-techlab 1 'bunker 1 'refinery 2)
     #:unit-counts (hasheq 'scv 36 'marine 10 'hellion 2 'marauder 0 'siege-tank 0)
     #:enemy-unit-counts (hasheq 'reaper 10)
     #:open-facility-slots (hasheq 'townhall 2 'barracks 3 'barracks-techlab 1 'factory 1 'factory-techlab 1)
     #:army-supply 14 #:enemy-threat-supply 0 #:under-attack? #f))
  (define dec-reaper-mid (step-priority-macro-brain ws-reaper-mid))
  (define sids (macro-brain-decision-scheduled-ids dec-reaper-mid))
  (check! (and (or (memq 'siege-tank sids) (memq 'hellion sids))
               (memq 'marauder sids)
               (not (memq 'barracks sids))
               (not (memq 'command-center sids)))
          (format "B10. TvT @ 7800f vs 10 Reapers schedules SiegeTank/Hellion + Marauder ahead of naked 3rd Rax & CC (sched=~a)"
                  sids))

  ;; Bare Factory (no TechLab yet) + 4 Hellions vs 12 Reapers (4 < 7.8): keeps pumping Hellions past old 4-cap!
  (reset-macro-escrow-tracker!)
  (define ws-reaper-hellion5
    (make-macro-world-state
     #:race 'Terran #:enemy-race 'Terran #:frame 7600
     #:minerals 280 #:gas 40 #:supply-used 54 #:supply-cap 70
     #:workers 32 #:active-bases 2 #:gas-harvesters 3 #:mineral-harvesters 29
     #:ready-building-counts (hasheq 'orbital-command 2 'supply-depot 5
                                     'barracks 2 'barracks-reactor 1 'factory 1 'bunker 1 'refinery 2)
     #:total-building-counts (hasheq 'orbital-command 2 'supply-depot 5
                                     'barracks 2 'barracks-reactor 1 'factory 1 'bunker 1 'refinery 2)
     #:unit-counts (hasheq 'scv 32 'marine 10 'hellion 4)
     #:enemy-unit-counts (hasheq 'reaper 12)
     #:open-facility-slots (hasheq 'townhall 2 'barracks 3 'factory 1)
     #:army-supply 18 #:enemy-threat-supply 12 #:under-attack? #f))
  (define dec-reaper-hellion5 (step-priority-macro-brain ws-reaper-hellion5))
  (define sids-h5 (macro-brain-decision-scheduled-ids dec-reaper-hellion5))
  (check! (and (memq 'hellion sids-h5)
               (not (memq 'barracks sids-h5))
               (not (memq 'command-center sids-h5)))
          (format "B11. TvT vs 12 Reapers at <50G lifts 4-Hellion cap & blocks 3rd Rax/CC while 4 < 0.65*12 (sched=~a)"
                  sids-h5))

  ;; Bare Factory + 2 Hellions + >=50G vs 12 Reapers attaches FactoryTechLab for Siege Tank #1 (no TVT_ZERO_TANK)!
  (reset-macro-escrow-tracker!)
  (define dec-reaper-ftl
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Terran #:enemy-race 'Terran #:frame 6200
      #:minerals 120 #:gas 65 #:supply-used 42 #:supply-cap 54
      #:workers 26 #:active-bases 2 #:gas-harvesters 6 #:mineral-harvesters 20
      #:ready-building-counts (hasheq 'orbital-command 2 'supply-depot 4
                                      'barracks 2 'barracks-reactor 1 'factory 1 'bunker 1 'refinery 2)
      #:total-building-counts (hasheq 'orbital-command 2 'supply-depot 4
                                      'barracks 2 'barracks-reactor 1 'factory 1 'bunker 1 'refinery 2)
      #:unit-counts (hasheq 'scv 26 'marine 8 'hellion 2)
      #:enemy-unit-counts (hasheq 'reaper 12)
      #:open-facility-slots (hasheq 'townhall 2 'barracks 2 'factory 1)
      #:army-supply 12 #:enemy-threat-supply 12 #:under-attack? #f)))
  (define sids-ftl (macro-brain-decision-scheduled-ids dec-reaper-ftl))
  (check! (and (memq 'factory-techlab sids-ftl)
               (not (memq 'hellion sids-ftl)))
          (format "B11b. TvT vs 12 Reapers w/ 2 Hellions & >=50G attaches FactoryTechLab for SiegeTank #1 (sched=~a)"
                  sids-ftl))

  ;; Defensive Bunker #1 when bunkers == 0 and under-attack? vs >= 4 Reapers (ahead of unescorted CC)
  (reset-macro-escrow-tracker!)
  (define ws-reaper-bunker
    (make-macro-world-state
     #:race 'Terran #:enemy-race 'Terran #:frame 4800
     #:minerals 410 #:gas 60 #:supply-used 34 #:supply-cap 46
     #:workers 22 #:active-bases 1 #:gas-harvesters 3 #:mineral-harvesters 19
     #:ready-building-counts (hasheq 'orbital-command 1 'supply-depot 3
                                     'barracks 2 'factory 1 'refinery 1)
     #:total-building-counts (hasheq 'orbital-command 1 'supply-depot 3
                                     'barracks 2 'factory 1 'refinery 1)
     #:unit-counts (hasheq 'scv 22 'marine 4 'hellion 1)
     #:enemy-unit-counts (hasheq 'reaper 6)
     #:open-facility-slots (hasheq 'townhall 1 'barracks 2 'factory 1)
     #:army-supply 6 #:enemy-threat-supply 6 #:under-attack? #t))
  (define dec-reaper-bunker (step-priority-macro-brain ws-reaper-bunker))
  (define sids-bunk (macro-brain-decision-scheduled-ids dec-reaper-bunker))
  (check! (and (memq 'hellion sids-bunk)
               (memq 'bunker sids-bunk)
               (not (memq 'command-center sids-bunk))
               (not (memq 'barracks sids-bunk)))
          (format "B12. TvT under attack vs 6 Reapers w/ 0 Bunkers schedules Hellion + 1st Bunker before 2nd CC & 3rd Rax (sched=~a)"
                  sids-bunk))

  ;; Once counter parity is met (4 Hellions + 2 Siege Tanks = 8 >= 0.65 * 10 = 6.5), 3rd CC unlocks cleanly!
  (reset-macro-escrow-tracker!)
  (define ws-reaper-stab
    (make-macro-world-state
     #:race 'Terran #:enemy-race 'Terran #:frame 7900
     #:minerals 430 #:gas 140 #:supply-used 68 #:supply-cap 86
     #:workers 40 #:active-bases 2 #:gas-harvesters 6 #:mineral-harvesters 34
     #:ready-building-counts (hasheq 'orbital-command 2 'supply-depot 7
                                     'barracks 4 'barracks-techlab 1 'barracks-reactor 1 'engineering-bay 1
                                     'factory 2 'factory-techlab 1 'starport 1 'bunker 1 'refinery 2)
     #:total-building-counts (hasheq 'orbital-command 2 'supply-depot 7
                                     'barracks 4 'barracks-techlab 1 'barracks-reactor 1 'engineering-bay 1
                                     'factory 2 'factory-techlab 1 'starport 1 'bunker 1 'refinery 2)
     #:unit-counts (hasheq 'scv 40 'marine 10 'hellion 3 'siege-tank 4)
     #:enemy-unit-counts (hasheq 'reaper 10)
     #:open-facility-slots (hasheq 'townhall 0 'barracks 0 'factory 0)
     #:army-supply 28 #:enemy-threat-supply 0 #:under-attack? #f))
  (define dec-reaper-stab (step-priority-macro-brain ws-reaper-stab))
  (check! (memq 'command-center (macro-brain-decision-scheduled-ids dec-reaper-stab))
          (format "B13. TvT once Reaper counter floor is met (4H+2T=8 >= 6.5) unlocks 3rd CommandCenter (sched=~a)"
                  (macro-brain-decision-scheduled-ids dec-reaper-stab))))

(printf "=== Summary: ~a passed, ~a failed ===\n" passed failed)
(when (> failed 0)
  (exit 1))
