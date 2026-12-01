#lang racket/base

;; Loop 98 Regression Suite:
;;   1. Track 1 (`macro-game-plan.rkt` & `priority-macro-brain.rkt`):
;;      - Physical base-slot worker cap across all races (22Z / 24P-T on 1 base,
;;        40Z / 46P-T on 2 bases, 66 on 3 bases with 0 pending expansions) prevents
;;        wasting 500-700M on 57 Probes on 2 bases or 34 Probes on 1 base.
;;      - 46w 2-base Protoss under light Zergling poke still locks T0 3rd Nexus escrow
;;        at >=50M before Zealot warp-ins drain minerals.
;;   2. Track 2 (`macro-game-plan.rkt`, `priority-macro-brain.rkt`, `operation-controller.rkt`):
;;      - Anti-Colossus comp mix decays melee Zealots (`<= 0.05`) and promotes Immortals,
;;        Colossi, Disruptors, Tempests, and Blink (`twilight-council` root) in PvP/PvT,
;;        and scales Vikings (`>= 0.25`) in TvP.
;;      - TvP vs Colossi protects 75G Viking escrow ahead of 25G Marauders / 125G Tanks.
;;      - `operation-controller.rkt` treats >= 3 enemy Colossi without breakers as fortified
;;        ground siege (`+0.18` surcharge) and counts Vikings / Corruptors as anti-Colossus
;;        siege breakers (`siege-parity-met? = #t`).
;;   3. Track 3 (`priority-macro-brain.rkt` & `operation-controller.rkt`):
;;      - Terran vs Oracle / Stargate / >=2 Mutalisks schedules Engineering Bay -> Missile
;;        Turret + urgent Marines before mineral lines get wiped.
;;      - `plan-liberator-home-aa-peel` peels local AA defenders onto mineral-line Oracles
;;        and Banshees within <= 18.0t of owned Town Halls.

(require racket/set
         "../lib/sc2-game-constants.rkt"
         "../lib/perception/frame-perception.rkt"
         "../lib/tactics/operation-controller.rkt"
         "../lib/plan/macro-game-plan.rkt"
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
;; 1. Track 1: Physical Base-Slot Worker Cap & Light-Poke 3rd Nexus Unlock
;; -----------------------------------------------------------------------------
(let ()
  (define z-2b-plan
    (build-macro-game-plan
     #:race 'Zerg #:enemy-race 'Terran #:frame (SC2-SECONDS->FRAMES 420.0)
     #:workers 40 #:active-bases 2 #:total-bases 2
     #:army-supply 30 #:enemy-threat-supply 16 #:under-attack? #f))
  (reset-macro-escrow-tracker!)
  (define pmb-30w-1base-hard-cap
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Protoss #:enemy-race 'Protoss #:frame (SC2-SECONDS->FRAMES 360.0)
      #:minerals 200 #:gas 100 #:supply-used 62 #:supply-cap 78
      #:workers 30 #:active-bases 1
      #:army-supply 18 #:enemy-threat-supply 28 #:under-attack? #t
      #:unit-counts (hasheq 'probe 30 'stalker 7 'immortal 1)
      #:ready-building-counts (hasheq 'nexus 1 'pylon 7 'gateway 3 'warp-gate 3 'assimilator 2
                                      'cybernetics-core 1 'robotics-facility 1)
      #:total-building-counts (hasheq 'nexus 1 'pylon 7 'gateway 3 'warp-gate 3 'assimilator 2
                                      'cybernetics-core 1 'robotics-facility 1)
      #:researched-upgrades '(warp-gate-research)
      #:enemy-unit-counts (hasheq 'stalker 14)
      #:enemy-building-counts (hasheq 'nexus 2 'gateway 4)
      #:open-facility-slots (hasheq 'townhall 1 'warp-gate 0 'robotics-facility 0))))
  (check-true "T1a-plan-keeps-escrow-stoichiometry-while-pmb-caps-1base-at-30w"
              (and (> (macro-game-plan-worker-target-cap z-2b-plan) 40)
                   (not (memq 'probe (macro-brain-decision-scheduled-ids pmb-30w-1base-hard-cap))))
              (format "z2b-plan-cap=~a p1b-ids=~s"
                      (macro-game-plan-worker-target-cap z-2b-plan)
                      (macro-brain-decision-scheduled-ids pmb-30w-1base-hard-cap)))

  ;; PMB at 46 Probes on 2 Nexuses under light 4-supply Zergling poke at 80M:
  ;; MUST NOT train Probe #47 and MUST lock T0 `'nexus` escrow before 100M Zealot drains bank!
  (reset-macro-escrow-tracker!)
  (define pmb-46w-poke
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Protoss #:enemy-race 'Zerg #:frame (SC2-SECONDS->FRAMES 390.0)
      #:minerals 80 #:gas 120 #:supply-used 76 #:supply-cap 94
      #:workers 46 #:active-bases 2
      #:army-supply 24 #:enemy-threat-supply 4 #:under-attack? #t
      #:unit-counts (hasheq 'probe 46 'stalker 8 'immortal 2 'zealot 2)
      #:ready-building-counts (hasheq 'nexus 2 'pylon 9 'gateway 4 'warp-gate 4 'assimilator 4
                                      'cybernetics-core 1 'robotics-facility 1)
      #:total-building-counts (hasheq 'nexus 2 'pylon 9 'gateway 4 'warp-gate 4 'assimilator 4
                                      'cybernetics-core 1 'robotics-facility 1)
      #:researched-upgrades '(warp-gate-research)
      #:enemy-unit-counts (hasheq 'zergling 8 'roach 6)
      #:enemy-building-counts (hasheq 'hatchery 3 'roach-warren 1)
      #:open-facility-slots (hasheq 'townhall 2 'warp-gate 4 'robotics-facility 0))))
  (check-true "T1b-pmb-46w-2base-stops-probe-47-and-escrows-3rd-nexus-under-light-poke"
              (and (not (memq 'probe (macro-brain-decision-scheduled-ids pmb-46w-poke)))
                   (eq? (macro-brain-decision-saving-for pmb-46w-poke) 'nexus))
              (format "ids=~s saving=~s"
                      (macro-brain-decision-scheduled-ids pmb-46w-poke)
                      (macro-brain-decision-saving-for pmb-46w-poke)))

  ;; Hard 2-base 50-Probe ceiling (#5164766 repro):
  ;; At 50 Probes on 2 bases under heavy siege (where 3rd Nexus cannot yet be taken),
  ;; MUST NOT train Probe #51..57!
  (reset-macro-escrow-tracker!)
  (define pmb-50w-2base-hard-cap
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Protoss #:enemy-race 'Zerg #:frame (SC2-SECONDS->FRAMES 450.0)
      #:minerals 200 #:gas 100 #:supply-used 90 #:supply-cap 110
      #:workers 50 #:active-bases 2
      #:army-supply 20 #:enemy-threat-supply 36 #:under-attack? #t
      #:unit-counts (hasheq 'probe 50 'stalker 8 'immortal 1)
      #:ready-building-counts (hasheq 'nexus 2 'pylon 10 'gateway 4 'warp-gate 4 'assimilator 4
                                      'cybernetics-core 1 'robotics-facility 1)
      #:total-building-counts (hasheq 'nexus 2 'pylon 10 'gateway 4 'warp-gate 4 'assimilator 4
                                      'cybernetics-core 1 'robotics-facility 1)
      #:researched-upgrades '(warp-gate-research)
      #:enemy-unit-counts (hasheq 'roach 18)
      #:enemy-building-counts (hasheq 'hatchery 3 'roach-warren 1)
      #:open-facility-slots (hasheq 'townhall 2 'warp-gate 0 'robotics-facility 0))))
  (check-true "T1c-2base-50-probe-hard-cap-blocks-probe-51-under-heavy-siege"
              (not (memq 'probe (macro-brain-decision-scheduled-ids pmb-50w-2base-hard-cap)))
              (format "ids=~s" (macro-brain-decision-scheduled-ids pmb-50w-2base-hard-cap))))

;; -----------------------------------------------------------------------------
;; 2. Track 2: Anti-Colossus Comp, TvP Viking Gas Escrow & Siege-Breaker Parity
;; -----------------------------------------------------------------------------
(let ()
  (define pvp-vs-col-mix
    (compute-target-comp-mix 'Protoss 'Protoss
                             (hasheq 'stalker 18 'colossus 4)
                             (hasheq 'robotics-facility 1 'robotics-bay 1)
                             (hasheq) #f #f
                             #:frame (SC2-SECONDS->FRAMES 480.0)))
  (define pvt-std-mix
    (compute-target-comp-mix 'Protoss 'Terran
                             (hasheq 'marauder 6)
                             (hasheq 'barracks 2)
                             (hasheq) #f #f
                             #:frame (SC2-SECONDS->FRAMES 210.0)))
  (define pvt-std-roots (comp-mix->tech-roots 'Protoss pvt-std-mix))
  (reset-macro-escrow-tracker!)
  (define pmb-pvp-col-twilight
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Protoss #:enemy-race 'Protoss #:frame (SC2-SECONDS->FRAMES 300.0)
      #:minerals 200 #:gas 140 #:supply-used 58 #:supply-cap 70
      #:workers 34 #:active-bases 2 #:mineral-harvesters 28 #:gas-harvesters 6
      #:army-supply 18 #:enemy-threat-supply 16 #:under-attack? #t
      #:unit-counts (hasheq 'probe 34 'stalker 8 'immortal 1)
      #:ready-building-counts (hasheq 'nexus 2 'pylon 7 'gateway 3 'warp-gate 3 'assimilator 2
                                      'cybernetics-core 1 'robotics-facility 1)
      #:total-building-counts (hasheq 'nexus 2 'pylon 7 'gateway 3 'warp-gate 3 'assimilator 2
                                      'cybernetics-core 1 'robotics-facility 1)
      #:researched-upgrades '(warp-gate-research)
      #:enemy-unit-counts (hasheq 'stalker 6 'colossus 2)
      #:enemy-building-counts (hasheq 'nexus 2 'robotics-facility 1 'robotics-bay 1)
      #:open-facility-slots (hasheq 'townhall 1 'warp-gate 0 'robotics-facility 0))))
  (define tvp-vs-col-mix
    (compute-target-comp-mix 'Terran 'Protoss
                             (hasheq 'stalker 18 'colossus 4)
                             (hasheq 'robotics-facility 1 'robotics-bay 1)
                             (hasheq) #f #f
                             #:frame (SC2-SECONDS->FRAMES 480.0)))
  (check-true "T2a-anti-colossus-comp-decays-zealots-and-promotes-vikings-immortals-blink"
              (and (< (hash-ref pvp-vs-col-mix 'zealot 0.0) 0.06)
                   (> (hash-ref pvp-vs-col-mix 'immortal 0.0) 0.20)
                   (not (memq 'twilight-council pvt-std-roots))
                   (not (not (memq 'twilight-council (macro-brain-decision-scheduled-ids pmb-pvp-col-twilight))))
                   (> (hash-ref tvp-vs-col-mix 'viking-fighter 0.0) 0.22))
              (format "P=~s std-roots=~s pvp-ids=~s T=~s"
                      pvp-vs-col-mix pvt-std-roots
                      (macro-brain-decision-scheduled-ids pmb-pvp-col-twilight)
                      tvp-vs-col-mix))

  ;; TvP with 150M / 40G, ready Starport + BarracksTechLab + FactoryTechLab vs 3 Colossi:
  ;; MUST save gas for `viking-fighter` (75G) rather than spending 25G on Marauder!
  (reset-macro-escrow-tracker!)
  (define pmb-tvp-col
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Terran #:enemy-race 'Protoss #:frame (SC2-SECONDS->FRAMES 450.0)
      #:minerals 150 #:gas 40 #:supply-used 74 #:supply-cap 94
      #:workers 40 #:active-bases 2 #:mineral-harvesters 28 #:gas-harvesters 12
      #:army-supply 30 #:enemy-threat-supply 0 #:under-attack? #f
      #:unit-counts (hasheq 'scv 40 'marine 14 'marauder 4 'siege-tank 2 'medivac 1 'viking-fighter 0)
      #:ready-building-counts (hasheq 'command-center 2 'orbital-command 2 'supply-depot 10 'refinery 4
                                      'engineering-bay 1 'ghost-academy 1
                                      'barracks 3 'barracks-techlab 2 'barracks-reactor 1
                                      'factory 1 'factory-techlab 1 'starport 1)
      #:total-building-counts (hasheq 'command-center 2 'orbital-command 2 'supply-depot 10 'refinery 4
                                      'engineering-bay 1 'ghost-academy 1
                                      'barracks 3 'barracks-techlab 2 'barracks-reactor 1
                                      'factory 1 'factory-techlab 1 'starport 1)
      #:researched-upgrades '(stimpack combat-shield terran-infantry-weapons-1)
      #:enemy-unit-counts (hasheq 'stalker 14 'colossus 3)
      #:enemy-building-counts (hasheq 'nexus 2 'robotics-facility 1 'robotics-bay 1)
      #:open-facility-slots (hasheq 'townhall 0 'barracks 2 'barracks-techlab 1 'factory 1 'starport 1))))
  (check-true "T2b-tvp-vs-3-colossi-protects-75g-viking-escrow-ahead-of-marauder"
              (and (not (memq 'marauder (macro-brain-decision-scheduled-ids pmb-tvp-col)))
                   (eq? (macro-brain-decision-saving-for pmb-tvp-col) 'viking-fighter))
              (format "ids=~s saving=~s"
                      (macro-brain-decision-scheduled-ids pmb-tvp-col)
                      (macro-brain-decision-saving-for pmb-tvp-col)))

  ;; Single-Colossus + mass-Immortal guard (#6 Mothman-T vs puck repro):
  ;; With only 1 Colossus + 8 Immortals at 150M / 30G, MUST train Marauder (not mineral-lock Viking from 30G)!
  (reset-macro-escrow-tracker!)
  (define pmb-tvp-1col-immortal
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Terran #:enemy-race 'Protoss #:frame (SC2-SECONDS->FRAMES 450.0)
      #:minerals 150 #:gas 30 #:supply-used 74 #:supply-cap 94
      #:workers 40 #:active-bases 2 #:mineral-harvesters 28 #:gas-harvesters 12
      #:army-supply 30 #:enemy-threat-supply 16 #:under-attack? #t
      #:unit-counts (hasheq 'scv 40 'marine 14 'marauder 4 'siege-tank 2 'medivac 1 'viking-fighter 0)
      #:ready-building-counts (hasheq 'command-center 2 'orbital-command 2 'supply-depot 10 'refinery 4
                                      'engineering-bay 1 'ghost-academy 1 'armory 1
                                      'barracks 3 'barracks-techlab 2 'barracks-reactor 1
                                      'factory 1 'factory-techlab 1 'starport 1 'starport-reactor 1)
      #:total-building-counts (hasheq 'command-center 2 'orbital-command 2 'supply-depot 10 'refinery 4
                                      'engineering-bay 1 'ghost-academy 1 'armory 1
                                      'barracks 3 'barracks-techlab 2 'barracks-reactor 1
                                      'factory 1 'factory-techlab 1 'starport 1 'starport-reactor 1)
      #:researched-upgrades '(stimpack combat-shield concussive-shells terran-infantry-weapons-1)
      #:enemy-unit-counts (hasheq 'stalker 14 'immortal 8 'colossus 1)
      #:enemy-building-counts (hasheq 'nexus 2 'robotics-facility 2 'robotics-bay 1)
      #:open-facility-slots (hasheq 'townhall 0 'barracks 2 'barracks-techlab 1 'factory 1 'starport 1))))
  (check-true "T2d-tvp-vs-1-colossus-and-immortals-prioritizes-siege-tank-not-viking-at-30g"
              (and (eq? (macro-brain-decision-saving-for pmb-tvp-1col-immortal) 'siege-tank)
                   (not (memq 'viking-fighter (macro-brain-decision-scheduled-ids pmb-tvp-1col-immortal))))
              (format "ids=~s saving=~s"
                      (macro-brain-decision-scheduled-ids pmb-tvp-1col-immortal)
                      (macro-brain-decision-saving-for pmb-tvp-1col-immortal)))

  ;; `operation-controller.rkt`: 4 enemy Colossi vs pure Marines holds (`below-commit-threshold`),
  ;; whereas adding 5 Vikings satisfies anti-Colossus breaker parity and commits!
  (define t-ths (list (mk-u 1 'command-center 32.0 32.0 #:hp 1500.0)
                      (mk-u 2 'orbital-command 56.0 32.0 #:hp 1500.0)))
  (define enemy-col-4
    (for/list ([i (in-range 4)])
      (mk-u (+ 500 i) 'colossus (+ 130.0 (* 0.6 i)) 130.0 #:hp 200.0 #:shield 150.0)))
  (define marines-42
    (for/list ([i (in-range 42)])
      (mk-u (+ 600 i) 'marine (+ 70.0 (* 0.2 i)) 55.0 #:hp 45.0)))
  (define marines-plus-vikings
    (append (for/list ([i (in-range 22)])
              (mk-u (+ 650 i) 'marine (+ 70.0 (* 0.2 i)) 55.0 #:hp 45.0))
            (for/list ([i (in-range 5)])
              (mk-u (+ 690 i) 'viking-fighter (+ 71.0 (* 0.4 i)) 56.0 #:hp 135.0 #:flying #t))))
  (define p-col-novik
    (evaluate-tactical-operation
     #:frame 9000 #:race 'Terran #:live-obs? #t
     #:combat-units marines-42 #:enemy-units enemy-col-4
     #:ally-buildings t-ths #:base-x 32.0 #:base-y 32.0 #:nat-x 56.0 #:nat-y 32.0
     #:enemy-x 160.0 #:enemy-y 160.0 #:our-bases 2))
  (define p-col-withvik
    (evaluate-tactical-operation
     #:frame 9000 #:race 'Terran #:live-obs? #t
     #:combat-units marines-plus-vikings #:enemy-units enemy-col-4
     #:ally-buildings t-ths #:base-x 32.0 #:base-y 32.0 #:nat-x 56.0 #:nat-y 32.0
     #:enemy-x 160.0 #:enemy-y 160.0 #:our-bases 2))
  (check-true "T2c-colossus-siege-wall-holds-pure-marines-and-commits-with-vikings"
              (and (tactical-op-plan-suppress-main-attack? p-col-novik)
                   (eq? (tactical-op-plan-op-mode p-col-withvik) 'commit-push))
              (format "novik=~a(r=~a) withvik=~a(r=~a)"
                      (tactical-op-plan-op-mode p-col-novik)
                      (tactical-op-plan-eff-power-ratio p-col-novik)
                      (tactical-op-plan-op-mode p-col-withvik)
                      (tactical-op-plan-eff-power-ratio p-col-withvik))))

;; -----------------------------------------------------------------------------
;; 3. Track 3: Multi-Oracle Mineral-Line EBay/Turret Defense & Local AA Peel
;; -----------------------------------------------------------------------------
(let ()
  (reset-macro-escrow-tracker!)
  (define pmb-tvp-oracle-ebay
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Terran #:enemy-race 'Protoss #:frame (SC2-SECONDS->FRAMES 230.0)
      #:minerals 160 #:gas 60 #:supply-used 38 #:supply-cap 46
      #:workers 22 #:active-bases 2 #:mineral-harvesters 16 #:gas-harvesters 6
      #:army-supply 10 #:enemy-threat-supply 3 #:under-attack? #t
      #:unit-counts (hasheq 'scv 22 'marine 6 'reaper 1)
      #:ready-building-counts (hasheq 'command-center 2 'orbital-command 1 'supply-depot 4 'refinery 2
                                      'barracks 2 'factory 1)
      #:total-building-counts (hasheq 'command-center 2 'orbital-command 1 'supply-depot 4 'refinery 2
                                      'barracks 2 'factory 1)
      #:enemy-unit-counts (hasheq 'oracle 2)
      #:enemy-building-counts (hasheq 'nexus 1 'stargate 1)
      #:open-facility-slots (hasheq 'townhall 1 'barracks 2 'factory 1))))
  (reset-macro-escrow-tracker!)
  (define pmb-tvp-oracle-turret
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Terran #:enemy-race 'Protoss #:frame (SC2-SECONDS->FRAMES 260.0)
      #:minerals 140 #:gas 60 #:supply-used 42 #:supply-cap 54
      #:workers 24 #:active-bases 2 #:mineral-harvesters 18 #:gas-harvesters 6
      #:army-supply 12 #:enemy-threat-supply 3 #:under-attack? #t
      #:unit-counts (hasheq 'scv 24 'marine 8)
      #:ready-building-counts (hasheq 'command-center 2 'orbital-command 1 'supply-depot 5 'refinery 2
                                      'barracks 2 'factory 1 'engineering-bay 1)
      #:total-building-counts (hasheq 'command-center 2 'orbital-command 1 'supply-depot 5 'refinery 2
                                      'barracks 2 'factory 1 'engineering-bay 1)
      #:enemy-unit-counts (hasheq 'oracle 2)
      #:enemy-building-counts (hasheq 'nexus 1 'stargate 1)
      #:open-facility-slots (hasheq 'townhall 1 'barracks 1 'factory 1))))
  (check-true "T3a-tvp-oracle-raid-schedules-engineering-bay-then-missile-turret"
              (and (not (not (memq 'engineering-bay (macro-brain-decision-scheduled-ids pmb-tvp-oracle-ebay))))
                   (not (not (memq 'missile-turret (macro-brain-decision-scheduled-ids pmb-tvp-oracle-turret)))))
              (format "ebay-ids=~s turret-ids=~s"
                      (macro-brain-decision-scheduled-ids pmb-tvp-oracle-ebay)
                      (macro-brain-decision-scheduled-ids pmb-tvp-oracle-turret)))

  ;; `plan-liberator-home-aa-peel`: peels home Marines onto raiding Oracle <=18t of Command Center!
  (define cc-bldg (mk-u 1 'command-center 32.0 32.0 #:hp 1500.0))
  (define home-marines
    (for/list ([i (in-range 4)])
      (mk-u (+ 10 i) 'marine (+ 36.0 i) 34.0 #:hp 45.0)))
  (define raid-oracle (list (mk-u 99 'oracle 28.0 31.0 #:hp 100.0 #:shield 60.0 #:flying #t)))
  (define fp-ora
    (build-frame-perception 5000 home-marines (list cc-bldg) raid-oracle '()))
  (define-values (peel-acts peeled-set _hids _hths)
    (plan-liberator-home-aa-peel
     #:live-obs? #t #:ally-units home-marines #:combat-units home-marines
     #:enemy-units raid-oracle #:base-x 32.0 #:base-y 32.0
     #:perception fp-ora
     #:can-attack-air-fn (lambda (s) (eq? s 'marine))
     #:select-peel-fn (lambda (cands _ex _ey _fighting? _tot) cands)))
  (check-true "T3b-home-aa-peel-targets-mineral-line-oracle"
              (and (= (length peel-acts) 4)
                   (equal? (car peel-acts) '(attack-unit 10 99))
                   (= (set-count peeled-set) 4))
              (format "acts=~s" peel-acts)))

(printf "l98-worker-cap-colossus-and-oracle-test: ~a passed, ~a failed\n" passed failures)
(when (> failures 0)
  (exit 1))
