#lang racket/base

;; =============================================================================
;; Loop 93 Priority Macro Brain Regression Suite
;; Covers all 4 PMB fixes from #3265/#3266:
;;   1. Rank 1: Protoss 1-base Terran proxy-Robo gate requires >=2 Gateways AND
;;      >=6 army supply when cloak/mines are unconfirmed; cloak/mine bypasses.
;;   2. Rank 2: Terran 2nd Refinery timing raises refinery #2 urgency >=585.0
;;      (above engineering-bay / barracks-reactor) once Factory is started/ready
;;      on 1 Refinery in TvT/TvZ (or whenever FactoryTechLab + Starport pending).
;;   3. Rank 4 + Rank 6: Protoss anti-mass-biological-caster (>=8 Queens /
;;      Infestors / Ravagers) triggers TemplarArchive + Psi Storm / HT / Archon;
;;      PvP gates mandatory TemplarArchive on (or (tb? 'robotics-bay) (>= HT 2)).
;;   4. Rank 5: 3-race anti-Swarm-Host counters (>=3 swarm-host / burrowed):
;;      Zerg Spire+Mutalisk+Baneling (bypassing ZvZ zero-air suppression),
;;      Terran Armory+Hellbat+Banshee+Viking (bypassing zero-air Viking cap),
;;      Protoss Stargate+Oracle/VoidRay/Phoenix+Zealot runby.
;; =============================================================================

(require racket/file
         racket/list
         "../lib/econ-ledger.rkt"
         "../lib/priority-macro-brain.rkt")

(define pass-cnt 0)
(define fail-cnt 0)

(define (check! cond-val msg)
  (if cond-val
      (begin
        (set! pass-cnt (add1 pass-cnt))
        (printf "  [PASS] ~a\n" msg))
      (begin
        (set! fail-cnt (add1 fail-cnt))
        (printf "  [FAIL] ~a\n" msg))))

(define (decision-cand-u dec sym)
  (define sched (macro-brain-decision-priority-schedule dec))
  (define cat-ht (priority-schedule-result-category-utilities sched))
  (define util-ht (if (hash? cat-ht) (hash-ref cat-ht 'candidate-utilities (hasheq)) (hasheq)))
  (hash-ref util-ht sym 0.0))

(printf "=== Loop 93 Priority Macro Brain Regression Suite ===\n")

;; ---------------------------------------------------------------------------
;; 0. Monolith LOC Budget Ratchet (< 18,000 LOC)
;; ---------------------------------------------------------------------------
(let ([pmb-lines (file->lines "lib/priority-macro-brain.rkt")])
  (check! (< (length pmb-lines) 18000)
          (format "0. priority-macro-brain.rkt stays < 18,000 LOC (got ~a)" (length pmb-lines))))

;; ---------------------------------------------------------------------------
;; 1. Rank 1: Protoss 1-Base Terran Proxy-Robo Gate (>=2 GW AND >=6 Army Supply)
;; ---------------------------------------------------------------------------

;; 1a. PvT 1-base proxy Barracks/Marauder rush on 1 Gateway & 2 army supply (no cloak/mine):
;;     must NOT schedule RoboticsFacility; builds Gateway #2 / defending Gateway units first.
(reset-macro-escrow-tracker!)
(let* ([dec-1gw
        (step-priority-macro-brain
         (make-macro-world-state
          #:race 'Protoss #:enemy-race 'Terran #:frame 3232
          #:minerals 185 #:gas 115 #:supply-used 24 #:supply-cap 31 #:supply-left 7
          #:workers 21 #:active-bases 1 #:mineral-harvesters 15 #:gas-harvesters 6
          #:army-supply 2 #:enemy-threat-supply 6 #:under-attack? #f
          #:ready-building-counts (hasheq 'nexus 1 'pylon 3 'gateway 1 'cybernetics-core 1
                                          'shield-battery 1 'assimilator 2)
          #:total-building-counts (hasheq 'nexus 1 'pylon 3 'gateway 1 'cybernetics-core 1
                                          'shield-battery 1 'assimilator 2)
          #:unit-counts (hasheq 'probe 21 'adept 1)
          #:enemy-unit-counts (hasheq 'marauder 2)
          #:enemy-building-counts (hasheq 'barracks 2 'barracks-techlab 2)
          #:open-facility-slots (hasheq 'townhall 1 'gateway 0 'cybernetics-core 1)
          #:mirror-signals (hasheq 'proxy-all-in-posterior 0.85 'rush-prob 0.85)))]
       ;; 1b. PvT 1-base proxy with 2 Gateways but only 4 army supply (no cloak/mine):
       ;;     still defers RoboticsFacility until >=6 army supply.
       [_ (reset-macro-escrow-tracker!)]
       [dec-2gw-low-army
        (step-priority-macro-brain
         (make-macro-world-state
          #:race 'Protoss #:enemy-race 'Terran #:frame 3400
          #:minerals 175 #:gas 115 #:supply-used 26 #:supply-cap 39 #:supply-left 13
          #:workers 22 #:active-bases 1 #:mineral-harvesters 16 #:gas-harvesters 6
          #:army-supply 4 #:enemy-threat-supply 6 #:under-attack? #f
          #:ready-building-counts (hasheq 'nexus 1 'pylon 3 'gateway 2 'cybernetics-core 1
                                          'shield-battery 1 'assimilator 2)
          #:total-building-counts (hasheq 'nexus 1 'pylon 3 'gateway 2 'cybernetics-core 1
                                          'shield-battery 1 'assimilator 2)
          #:unit-counts (hasheq 'probe 22 'stalker 2)
          #:enemy-unit-counts (hasheq 'marauder 2)
          #:enemy-building-counts (hasheq 'barracks 2 'barracks-techlab 2)
          #:open-facility-slots (hasheq 'townhall 1 'gateway 2 'cybernetics-core 1)
          #:mirror-signals (hasheq 'proxy-all-in-posterior 0.85 'rush-prob 0.85)))]
       ;; 1c. PvT 1-base proxy with >=2 Gateways AND >=6 army supply:
       ;;     unlocks RoboticsFacility@>=640 cleanly.
       [_ (reset-macro-escrow-tracker!)]
       [dec-2gw-ready
        (step-priority-macro-brain
         (make-macro-world-state
          #:race 'Protoss #:enemy-race 'Terran #:frame 3600
          #:minerals 180 #:gas 120 #:supply-used 30 #:supply-cap 39 #:supply-left 9
          #:workers 22 #:active-bases 1 #:mineral-harvesters 16 #:gas-harvesters 6
          #:army-supply 6 #:enemy-threat-supply 6 #:under-attack? #f
          #:ready-building-counts (hasheq 'nexus 1 'pylon 3 'gateway 2 'cybernetics-core 1
                                          'shield-battery 1 'assimilator 2)
          #:total-building-counts (hasheq 'nexus 1 'pylon 3 'gateway 2 'cybernetics-core 1
                                          'shield-battery 1 'assimilator 2)
          #:unit-counts (hasheq 'probe 22 'stalker 3)
          #:enemy-unit-counts (hasheq 'marine 2 'marauder 1)
          #:enemy-building-counts (hasheq 'barracks 1 'barracks-techlab 1)
          #:open-facility-slots (hasheq 'townhall 1 'gateway 0 'cybernetics-core 1)
          #:mirror-signals (hasheq 'proxy-all-in-posterior 0.85 'rush-prob 0.85)))]
       ;; 1d. PvT 1-base proxy WITH confirmed Widow Mine / StarportTechLab even on 1 GW / 2 army:
       ;;     bypasses the 2-GW/6-army gate and unlocks RoboticsFacility immediately for detection.
       [_ (reset-macro-escrow-tracker!)]
       [dec-cloak-bypass
        (step-priority-macro-brain
         (make-macro-world-state
          #:race 'Protoss #:enemy-race 'Terran #:frame 3232
          #:minerals 185 #:gas 115 #:supply-used 24 #:supply-cap 31 #:supply-left 7
          #:workers 21 #:active-bases 1 #:mineral-harvesters 15 #:gas-harvesters 6
          #:army-supply 2 #:enemy-threat-supply 4 #:under-attack? #f
          #:ready-building-counts (hasheq 'nexus 1 'pylon 3 'gateway 1 'cybernetics-core 1
                                          'shield-battery 1 'assimilator 2)
          #:total-building-counts (hasheq 'nexus 1 'pylon 3 'gateway 1 'cybernetics-core 1
                                          'shield-battery 1 'assimilator 2)
          #:unit-counts (hasheq 'probe 21 'stalker 1)
          #:enemy-unit-counts (hasheq 'widow-mine 1)
          #:open-facility-slots (hasheq 'townhall 1 'gateway 0 'cybernetics-core 1)
          #:mirror-signals (hasheq 'proxy-all-in-posterior 0.85 'rush-prob 0.85)))])
  (check! (and (not (memq 'robotics-facility (macro-brain-decision-scheduled-ids dec-1gw)))
               (not (eq? (macro-brain-decision-saving-for dec-1gw) 'robotics-facility))
               (not (not (memq 'gateway (macro-brain-decision-scheduled-ids dec-1gw)))))
          (format "1a. PvT 1-GW/2-army proxy defers Robo and schedules Gateway #2 (sched=~s sav=~s)"
                  (macro-brain-decision-scheduled-ids dec-1gw)
                  (macro-brain-decision-saving-for dec-1gw)))
  (check! (and (not (memq 'robotics-facility (macro-brain-decision-scheduled-ids dec-2gw-low-army)))
               (not (eq? (macro-brain-decision-saving-for dec-2gw-low-army) 'robotics-facility)))
          (format "1b. PvT 2-GW/4-army proxy still defers Robo until >=6 army (sched=~s sav=~s)"
                  (macro-brain-decision-scheduled-ids dec-2gw-low-army)
                  (macro-brain-decision-saving-for dec-2gw-low-army)))
  (check! (and (not (not (memq 'robotics-facility (macro-brain-decision-scheduled-ids dec-2gw-ready))))
               (>= (decision-cand-u dec-2gw-ready 'robotics-facility) 640.0))
          (format "1c. PvT 2-GW/6-army proxy unlocks RoboticsFacility@>=640 (sched=~s robo-u=~a)"
                  (macro-brain-decision-scheduled-ids dec-2gw-ready)
                  (decision-cand-u dec-2gw-ready 'robotics-facility)))
  (check! (and (not (not (memq 'robotics-facility (macro-brain-decision-scheduled-ids dec-cloak-bypass))))
               (>= (decision-cand-u dec-cloak-bypass 'robotics-facility) 640.0))
          (format "1d. PvT confirmed Widow Mine bypasses 2-GW/6-army gate for Robo (sched=~s robo-u=~a)"
                  (macro-brain-decision-scheduled-ids dec-cloak-bypass)
                  (decision-cand-u dec-cloak-bypass 'robotics-facility))))

;; ---------------------------------------------------------------------------
;; 2. Rank 2: Terran 2nd Refinery Timing Once Factory Is Started/Ready
;; ---------------------------------------------------------------------------

;; 2a. TvT on 1 Refinery with Factory started, 2 CCs, EBay/RaxReactor competing:
;;     refinery #2 gets u >= 585.0 and beats engineering-bay / barracks-reactor!
(reset-macro-escrow-tracker!)
(let* ([dec-tvt-ref2
        (step-priority-macro-brain
         (make-macro-world-state
          #:race 'Terran #:enemy-race 'Terran #:frame 4100
          #:minerals 130 #:gas 40 #:supply-used 31 #:supply-cap 47 #:supply-left 16
          #:workers 24 #:active-bases 2 #:mineral-harvesters 21 #:gas-harvesters 3
          #:army-supply 7 #:enemy-threat-supply 0 #:under-attack? #f
          #:ready-building-counts (hasheq 'orbital-command 1 'command-center 1 'supply-depot 3
                                          'barracks 1 'refinery 1)
          #:total-building-counts (hasheq 'orbital-command 1 'command-center 1 'supply-depot 3
                                          'barracks 1 'factory 1 'refinery 1)
          #:unit-counts (hasheq 'scv 24 'marine 5 'reaper 2)
          #:open-facility-slots (hasheq 'townhall 1 'barracks 1)))]
       ;; 2b. TvZ on 1 Refinery with Factory started & 19 workers (below default 20w TvZ gas gate):
       ;;     refinery #2 still schedules with u >= 585.0!
       [_ (reset-macro-escrow-tracker!)]
       [dec-tvz-ref2
        (step-priority-macro-brain
         (make-macro-world-state
          #:race 'Terran #:enemy-race 'Zerg #:frame 3800
          #:minerals 125 #:gas 30 #:supply-used 25 #:supply-cap 39 #:supply-left 14
          #:workers 19 #:active-bases 2 #:mineral-harvesters 16 #:gas-harvesters 3
          #:army-supply 6 #:enemy-threat-supply 0 #:under-attack? #f
          #:ready-building-counts (hasheq 'orbital-command 1 'command-center 1 'supply-depot 3
                                          'barracks 1 'refinery 1)
          #:total-building-counts (hasheq 'orbital-command 1 'command-center 1 'supply-depot 3
                                          'barracks 1 'factory 1 'refinery 1)
          #:unit-counts (hasheq 'scv 19 'marine 6)
          #:open-facility-slots (hasheq 'townhall 1 'barracks 1)))]
       ;; 2c. TvP on 1 Refinery with Factory started & both FactoryTechLab + Starport pending:
       ;;     refinery #2 gets u >= 585.0 and schedules cleanly!
       [_ (reset-macro-escrow-tracker!)]
       [dec-tvp-ref2
        (step-priority-macro-brain
         (make-macro-world-state
          #:race 'Terran #:enemy-race 'Protoss #:frame 4000
          #:minerals 130 #:gas 40 #:supply-used 28 #:supply-cap 47 #:supply-left 19
          #:workers 22 #:active-bases 2 #:mineral-harvesters 19 #:gas-harvesters 3
          #:army-supply 6 #:enemy-threat-supply 0 #:under-attack? #f
          #:ready-building-counts (hasheq 'orbital-command 1 'command-center 1 'supply-depot 3
                                          'barracks 1 'refinery 1)
          #:total-building-counts (hasheq 'orbital-command 1 'command-center 1 'supply-depot 3
                                          'barracks 1 'factory 1 'refinery 1)
          #:unit-counts (hasheq 'scv 22 'marine 6)
          #:open-facility-slots (hasheq 'townhall 1 'barracks 1)))]
       ;; 2d. Control: TvT with 1-base Natural CC lock active (1 CC, no Factory yet):
       ;;     must NOT rush Refinery #2 ahead of Natural CC!
       [_ (reset-macro-escrow-tracker!)]
       [dec-1base-cc
        (step-priority-macro-brain
         (make-macro-world-state
          #:race 'Terran #:enemy-race 'Terran #:frame 2200
          #:minerals 280 #:gas 25 #:supply-used 20 #:supply-cap 23 #:supply-left 3
          #:workers 18 #:active-bases 1 #:mineral-harvesters 15 #:gas-harvesters 3
          #:army-supply 2 #:enemy-threat-supply 0 #:under-attack? #f
          #:ready-building-counts (hasheq 'orbital-command 1 'supply-depot 1 'barracks 1 'refinery 1)
          #:total-building-counts (hasheq 'orbital-command 1 'supply-depot 1 'barracks 1 'refinery 1)
          #:unit-counts (hasheq 'scv 18 'marine 2)
          #:open-facility-slots (hasheq 'townhall 1 'barracks 1)))])
  (check! (and (not (not (memq 'refinery (macro-brain-decision-scheduled-ids dec-tvt-ref2))))
               (>= (decision-cand-u dec-tvt-ref2 'refinery) 585.0)
               (> (decision-cand-u dec-tvt-ref2 'refinery) (decision-cand-u dec-tvt-ref2 'engineering-bay))
               (> (decision-cand-u dec-tvt-ref2 'refinery) (decision-cand-u dec-tvt-ref2 'barracks-reactor)))
          (format "2a. TvT Factory started on 1 Refinery prioritizes refinery#2@>=585 over EBay/RaxReactor (sched=~s ref-u=~a eb-u=~a rr-u=~a)"
                  (macro-brain-decision-scheduled-ids dec-tvt-ref2)
                  (decision-cand-u dec-tvt-ref2 'refinery)
                  (decision-cand-u dec-tvt-ref2 'engineering-bay)
                  (decision-cand-u dec-tvt-ref2 'barracks-reactor)))
  (check! (and (not (not (memq 'refinery (macro-brain-decision-scheduled-ids dec-tvz-ref2))))
               (>= (decision-cand-u dec-tvz-ref2 'refinery) 585.0))
          (format "2b. TvZ Factory started on 1 Refinery (19w) prioritizes refinery#2@>=585 (sched=~s ref-u=~a)"
                  (macro-brain-decision-scheduled-ids dec-tvz-ref2)
                  (decision-cand-u dec-tvz-ref2 'refinery)))
  (check! (and (not (not (memq 'refinery (macro-brain-decision-scheduled-ids dec-tvp-ref2))))
               (>= (decision-cand-u dec-tvp-ref2 'refinery) 585.0))
          (format "2c. TvP Factory started w/ FacTL+Starport pending prioritizes refinery#2@>=585 (sched=~s ref-u=~a)"
                  (macro-brain-decision-scheduled-ids dec-tvp-ref2)
                  (decision-cand-u dec-tvp-ref2 'refinery)))
  (check! (not (memq 'refinery (macro-brain-decision-scheduled-ids dec-1base-cc)))
          (format "2d. Control: 1-base Terran pre-Factory does not rush Refinery #2 ahead of Nat CC (sched=~s sav=~s)"
                  (macro-brain-decision-scheduled-ids dec-1base-cc)
                  (macro-brain-decision-saving-for dec-1base-cc))))

;; ---------------------------------------------------------------------------
;; 3. Rank 4 + Rank 6: Protoss Anti-Mass-Caster TemplarArchive & PvP Guard
;; ---------------------------------------------------------------------------

;; 3a. PvZ vs >=8 Queens/Infestors/Ravagers with Twilight ready & 0 TemplarArchive:
;;     triggers templar-archive@>=615 even when RoboticsBay/Colossus already exist!
(reset-macro-escrow-tracker!)
(let* ([dec-pvz-ta
        (step-priority-macro-brain
         (make-macro-world-state
          #:race 'Protoss #:enemy-race 'Zerg #:frame 9800
          #:minerals 320 #:gas 240 #:supply-used 92 #:supply-cap 134 #:supply-left 42
          #:workers 50 #:active-bases 3 #:mineral-harvesters 38 #:gas-harvesters 12
          #:army-supply 42 #:enemy-threat-supply 24 #:under-attack? #f
          #:ready-building-counts (hasheq 'nexus 3 'pylon 14 'warp-gate 6 'cybernetics-core 1
                                          'twilight-council 1 'robotics-facility 1 'robotics-bay 1 'assimilator 6)
          #:total-building-counts (hasheq 'nexus 3 'pylon 14 'warp-gate 6 'cybernetics-core 1
                                          'twilight-council 1 'robotics-facility 1 'robotics-bay 1 'assimilator 6)
          #:unit-counts (hasheq 'probe 50 'stalker 10 'immortal 2 'colossus 2)
          #:enemy-unit-counts (hasheq 'queen 10 'zergling 8)
          #:open-facility-slots (hasheq 'townhall 3 'warp-gate 4 'robotics-facility 1)))]
       ;; 3b. PvZ vs >=8 Queens/Infestors/Ravagers with TemplarArchive ready:
       ;;     prioritizes psi-storm + high-templar (and morphs archon with >=2 HT).
       [_ (reset-macro-escrow-tracker!)]
       [dec-pvz-storm-ht
        (step-priority-macro-brain
         (make-macro-world-state
          #:race 'Protoss #:enemy-race 'Zerg #:frame 10800
          #:minerals 350 #:gas 380 #:supply-used 98 #:supply-cap 142 #:supply-left 44
          #:workers 52 #:active-bases 3 #:mineral-harvesters 40 #:gas-harvesters 12
          #:army-supply 46 #:enemy-threat-supply 26 #:under-attack? #f
          #:ready-building-counts (hasheq 'nexus 3 'pylon 16 'warp-gate 6 'cybernetics-core 1
                                          'twilight-council 1 'templar-archive 1 'robotics-facility 1
                                          'robotics-bay 1 'assimilator 6)
          #:total-building-counts (hasheq 'nexus 3 'pylon 16 'warp-gate 6 'cybernetics-core 1
                                          'twilight-council 1 'templar-archive 1 'robotics-facility 1
                                          'robotics-bay 1 'assimilator 6)
          #:unit-counts (hasheq 'probe 52 'stalker 10 'colossus 2 'high-templar 2)
          #:enemy-unit-counts (hasheq 'queen 6 'infestor 2 'ravager 2)
          #:open-facility-slots (hasheq 'townhall 3 'warp-gate 4 'templar-archive 1 'robotics-facility 1)))]
       ;; 3c. Rank 6 PvP guard: PvP with Twilight + Robo ready, NO RoboticsBay yet, <2 enemy HT:
       ;;     must NOT trigger mandatory TemplarArchive@615 ahead of RoboticsBay!
       [_ (reset-macro-escrow-tracker!)]
       [dec-pvp-no-rbay
        (step-priority-macro-brain
         (make-macro-world-state
          #:race 'Protoss #:enemy-race 'Protoss #:frame 8600
          #:minerals 220 #:gas 210 #:supply-used 78 #:supply-cap 110 #:supply-left 32
          #:workers 46 #:active-bases 3 #:mineral-harvesters 34 #:gas-harvesters 12
          #:army-supply 32 #:enemy-threat-supply 18 #:under-attack? #f
          #:ready-building-counts (hasheq 'nexus 3 'pylon 12 'warp-gate 6 'cybernetics-core 1
                                          'twilight-council 1 'robotics-facility 1 'assimilator 4)
          #:total-building-counts (hasheq 'nexus 3 'pylon 12 'warp-gate 6 'cybernetics-core 1
                                          'twilight-council 1 'robotics-facility 1 'assimilator 4)
          #:unit-counts (hasheq 'probe 46 'stalker 10 'immortal 3)
          #:enemy-unit-counts (hasheq 'zealot 6 'stalker 8)
          #:open-facility-slots (hasheq 'townhall 3 'warp-gate 4 'robotics-facility 1)))]
       ;; 3d. Rank 6 PvP positive control: PvP WITH RoboticsBay started (or >=2 enemy HT):
       ;;     triggers TemplarArchive@>=615 cleanly!
       [_ (reset-macro-escrow-tracker!)]
       [dec-pvp-with-rbay
        (step-priority-macro-brain
         (make-macro-world-state
          #:race 'Protoss #:enemy-race 'Protoss #:frame 8800
          #:minerals 220 #:gas 220 #:supply-used 82 #:supply-cap 118 #:supply-left 36
          #:workers 48 #:active-bases 3 #:mineral-harvesters 36 #:gas-harvesters 12
          #:army-supply 34 #:enemy-threat-supply 18 #:under-attack? #f
          #:ready-building-counts (hasheq 'nexus 3 'pylon 12 'warp-gate 6 'cybernetics-core 1
                                          'twilight-council 1 'robotics-facility 1 'assimilator 6)
          #:total-building-counts (hasheq 'nexus 3 'pylon 12 'warp-gate 6 'cybernetics-core 1
                                          'twilight-council 1 'robotics-facility 1 'robotics-bay 1 'assimilator 6)
          #:unit-counts (hasheq 'probe 48 'stalker 10 'immortal 3)
          #:enemy-unit-counts (hasheq 'zealot 6 'stalker 8)
          #:open-facility-slots (hasheq 'townhall 3 'warp-gate 4 'robotics-facility 1)))])
  (check! (and (not (not (memq 'templar-archive (macro-brain-decision-scheduled-ids dec-pvz-ta))))
               (>= (decision-cand-u dec-pvz-ta 'templar-archive) 615.0))
          (format "3a. PvZ vs >=8 Queens triggers templar-archive@>=615 (sched=~s ta-u=~a)"
                  (macro-brain-decision-scheduled-ids dec-pvz-ta)
                  (decision-cand-u dec-pvz-ta 'templar-archive)))
  (check! (and (not (not (memq 'psi-storm (macro-brain-decision-scheduled-ids dec-pvz-storm-ht))))
               (not (not (memq 'archon (macro-brain-decision-scheduled-ids dec-pvz-storm-ht))))
               (not (not (memq 'high-templar (macro-brain-decision-scheduled-ids dec-pvz-storm-ht)))))
          (format "3b. PvZ vs >=8 Queens+Infestors+Ravagers schedules psi-storm, archon, high-templar (sched=~s)"
                  (macro-brain-decision-scheduled-ids dec-pvz-storm-ht)))
  (check! (and (< (decision-cand-u dec-pvp-no-rbay 'templar-archive) 615.0)
               (not (memq 'templar-archive (macro-brain-decision-scheduled-ids dec-pvp-no-rbay))))
          (format "3c. PvP without RoboticsBay and <2 enemy HT defers TemplarArchive behind RoboticsBay (sched=~s ta-u=~a rbay-u=~a)"
                  (macro-brain-decision-scheduled-ids dec-pvp-no-rbay)
                  (decision-cand-u dec-pvp-no-rbay 'templar-archive)
                  (decision-cand-u dec-pvp-no-rbay 'robotics-bay)))
  (check! (and (not (not (memq 'templar-archive (macro-brain-decision-scheduled-ids dec-pvp-with-rbay))))
               (>= (decision-cand-u dec-pvp-with-rbay 'templar-archive) 615.0))
          (format "3d. PvP once RoboticsBay is started unlocks TemplarArchive@>=615 (sched=~s ta-u=~a)"
                  (macro-brain-decision-scheduled-ids dec-pvp-with-rbay)
                  (decision-cand-u dec-pvp-with-rbay 'templar-archive))))

;; ---------------------------------------------------------------------------
;; 4. Rank 5: 3-Race Anti-Swarm-Host Counters (>=3 swarm-host / burrowed)
;; ---------------------------------------------------------------------------

;; 4a. ZvZ vs >=3 Swarm Hosts (0 enemy air!): bypasses zvz-no-enemy-air-combat?
;;     and builds Spire + BanelingNest; with Spire+BaneNest ready, trains Mutalisk + Baneling!
(reset-macro-escrow-tracker!)
(let* ([dec-zvz-sh-tech
        (step-priority-macro-brain
         (make-macro-world-state
          #:race 'Zerg #:enemy-race 'Zerg #:frame 8200
          #:minerals 420 #:gas 320 #:supply-used 78 #:supply-cap 116 #:supply-left 38
          #:workers 48 #:active-bases 3 #:mineral-harvesters 36 #:gas-harvesters 12
          #:army-supply 30 #:enemy-threat-supply 18 #:under-attack? #f
          #:ready-building-counts (hasheq 'hatchery 2 'lair 1 'spawning-pool 1
                                          'roach-warren 1 'hydralisk-den 1 'extractor 4)
          #:total-building-counts (hasheq 'hatchery 2 'lair 1 'spawning-pool 1
                                          'roach-warren 1 'hydralisk-den 1 'extractor 4)
          #:unit-counts (hasheq 'drone 48 'queen 4 'roach 8 'hydralisk 5)
          #:enemy-unit-counts (hasheq 'swarm-host 2 'swarm-host-burrowed 2 'roach 6)
          #:open-facility-slots (hasheq 'townhall 2 'larva 8)))]
       [_ (reset-macro-escrow-tracker!)]
       [dec-zvz-sh-units
        (step-priority-macro-brain
         (make-macro-world-state
          #:race 'Zerg #:enemy-race 'Zerg #:frame 9600
          #:minerals 450 #:gas 350 #:supply-used 84 #:supply-cap 130 #:supply-left 46
          #:workers 50 #:active-bases 3 #:mineral-harvesters 38 #:gas-harvesters 12
          #:army-supply 34 #:enemy-threat-supply 20 #:under-attack? #f
          #:ready-building-counts (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'roach-warren 1
                                          'spire 1 'baneling-nest 1 'extractor 5)
          #:total-building-counts (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'roach-warren 1
                                          'spire 1 'baneling-nest 1 'extractor 5)
          #:unit-counts (hasheq 'drone 50 'queen 4 'zergling 10 'roach 8)
          #:enemy-unit-counts (hasheq 'swarm-host 4 'roach 6)
          #:open-facility-slots (hasheq 'townhall 2 'larva 9)))]
       ;; 4b. TvZ vs >=3 Swarm Hosts (0 enemy air!): pivots to Armory+Hellbat & Banshee/Viking!
       [_ (reset-macro-escrow-tracker!)]
       [dec-tvz-sh-tech
        (step-priority-macro-brain
         (make-macro-world-state
          #:race 'Terran #:enemy-race 'Zerg #:frame 8600
          #:minerals 420 #:gas 260 #:supply-used 76 #:supply-cap 110 #:supply-left 34
          #:workers 48 #:active-bases 3 #:mineral-harvesters 36 #:gas-harvesters 12
          #:army-supply 28 #:enemy-threat-supply 18 #:under-attack? #f
          #:ready-building-counts (hasheq 'orbital-command 3 'supply-depot 11 'barracks 3 'bunker 1
                                          'engineering-bay 1 'factory 1 'factory-techlab 1 'starport 1 'refinery 4)
          #:total-building-counts (hasheq 'orbital-command 3 'supply-depot 11 'barracks 3 'bunker 1
                                          'engineering-bay 1 'factory 1 'factory-techlab 1 'starport 1 'refinery 4)
          #:unit-counts (hasheq 'scv 48 'marine 14 'siege-tank 2)
          #:enemy-unit-counts (hasheq 'swarm-host 3 'swarm-host-burrowed 1 'roach 6)
          #:open-facility-slots (hasheq 'townhall 3 'barracks 2 'factory 1 'starport 1)))]
       [_ (reset-macro-escrow-tracker!)]
       [dec-tvz-sh-units
        (step-priority-macro-brain
         (make-macro-world-state
          #:race 'Terran #:enemy-race 'Zerg #:frame 9600
          #:minerals 520 #:gas 320 #:supply-used 84 #:supply-cap 126 #:supply-left 42
          #:workers 50 #:active-bases 3 #:mineral-harvesters 38 #:gas-harvesters 12
          #:army-supply 34 #:enemy-threat-supply 18 #:under-attack? #f
          #:ready-building-counts (hasheq 'orbital-command 3 'supply-depot 13 'barracks 3 'bunker 1
                                          'engineering-bay 1 'factory 1 'factory-techlab 1 'armory 1
                                          'starport 2 'starport-techlab 1 'refinery 4)
          #:total-building-counts (hasheq 'orbital-command 3 'supply-depot 13 'barracks 3 'bunker 1
                                          'engineering-bay 1 'factory 1 'factory-techlab 1 'armory 1
                                          'starport 2 'starport-techlab 1 'refinery 4)
          #:unit-counts (hasheq 'scv 50 'marine 14 'siege-tank 2)
          #:enemy-unit-counts (hasheq 'swarm-host 4 'roach 6)
          #:open-facility-slots (hasheq 'townhall 3 'barracks 2 'factory 1 'starport 2)))]
       ;; 4c. PvZ vs >=3 Swarm Hosts (0 enemy air!): pivots to Stargate -> Oracle/VoidRay/Phoenix + Zealot!
       [_ (reset-macro-escrow-tracker!)]
       [dec-pvz-sh-tech
        (step-priority-macro-brain
         (make-macro-world-state
          #:race 'Protoss #:enemy-race 'Zerg #:frame 8600
          #:minerals 360 #:gas 240 #:supply-used 78 #:supply-cap 118 #:supply-left 40
          #:workers 48 #:active-bases 3 #:mineral-harvesters 36 #:gas-harvesters 12
          #:army-supply 30 #:enemy-threat-supply 18 #:under-attack? #f
          #:ready-building-counts (hasheq 'nexus 3 'pylon 12 'warp-gate 6 'cybernetics-core 1
                                          'robotics-facility 1 'assimilator 5)
          #:total-building-counts (hasheq 'nexus 3 'pylon 12 'warp-gate 6 'cybernetics-core 1
                                          'robotics-facility 1 'assimilator 5)
          #:unit-counts (hasheq 'probe 48 'stalker 10 'immortal 2)
          #:enemy-unit-counts (hasheq 'swarm-host 2 'swarm-host-burrowed 2 'roach 6)
          #:open-facility-slots (hasheq 'townhall 3 'warp-gate 4 'robotics-facility 1)))]
       [_ (reset-macro-escrow-tracker!)]
       [dec-pvz-sh-units
        (step-priority-macro-brain
         (make-macro-world-state
          #:race 'Protoss #:enemy-race 'Zerg #:frame 9600
          #:minerals 550 #:gas 360 #:supply-used 86 #:supply-cap 134 #:supply-left 48
          #:workers 50 #:active-bases 3 #:mineral-harvesters 38 #:gas-harvesters 12
          #:army-supply 36 #:enemy-threat-supply 20 #:under-attack? #f
          #:ready-building-counts (hasheq 'nexus 3 'pylon 14 'warp-gate 6 'cybernetics-core 1
                                          'stargate 2 'robotics-facility 1 'assimilator 6)
          #:total-building-counts (hasheq 'nexus 3 'pylon 14 'warp-gate 6 'cybernetics-core 1
                                          'stargate 2 'robotics-facility 1 'assimilator 6)
          #:unit-counts (hasheq 'probe 50 'stalker 10 'immortal 2)
          #:enemy-unit-counts (hasheq 'swarm-host 4 'roach 6 'hydralisk 4)
          #:open-facility-slots (hasheq 'townhall 3 'warp-gate 4 'stargate 2 'robotics-facility 1)))])
  (check! (and (not (not (memq 'spire (macro-brain-decision-scheduled-ids dec-zvz-sh-tech))))
               (not (not (memq 'baneling-nest (macro-brain-decision-scheduled-ids dec-zvz-sh-tech)))))
          (format "4a1. ZvZ vs >=3 Swarm Hosts bypasses zero-air Spire suppression & schedules Spire + BanelingNest (sched=~s)"
                  (macro-brain-decision-scheduled-ids dec-zvz-sh-tech)))
  (check! (and (not (not (memq 'mutalisk (macro-brain-decision-scheduled-ids dec-zvz-sh-units))))
               (not (not (memq 'baneling (macro-brain-decision-scheduled-ids dec-zvz-sh-units)))))
          (format "4a2. ZvZ vs >=3 Swarm Hosts trains Mutalisk + Baneling (sched=~s)"
                  (macro-brain-decision-scheduled-ids dec-zvz-sh-units)))
  (check! (and (not (not (memq 'armory (macro-brain-decision-scheduled-ids dec-tvz-sh-tech))))
               (not (not (memq 'starport-techlab (macro-brain-decision-scheduled-ids dec-tvz-sh-tech)))))
          (format "4b1. TvZ vs >=3 Swarm Hosts schedules Armory + StarportTechLab (sched=~s)"
                  (macro-brain-decision-scheduled-ids dec-tvz-sh-tech)))
  (check! (and (not (not (memq 'hellbat (macro-brain-decision-scheduled-ids dec-tvz-sh-units))))
               (not (not (memq 'banshee (macro-brain-decision-scheduled-ids dec-tvz-sh-units))))
               (not (not (memq 'viking-fighter (macro-brain-decision-scheduled-ids dec-tvz-sh-units)))))
          (format "4b2. TvZ vs >=3 Swarm Hosts schedules Hellbat + Banshee + Viking (sched=~s)"
                  (macro-brain-decision-scheduled-ids dec-tvz-sh-units)))
  (check! (and (not (not (memq 'stargate (macro-brain-decision-scheduled-ids dec-pvz-sh-tech))))
               (>= (decision-cand-u dec-pvz-sh-tech 'stargate) 625.0))
          (format "4c1. PvZ vs >=3 Swarm Hosts schedules Stargate@>=625 (sched=~s sg-u=~a)"
                  (macro-brain-decision-scheduled-ids dec-pvz-sh-tech)
                  (decision-cand-u dec-pvz-sh-tech 'stargate)))
  (check! (and (not (not (memq 'oracle (macro-brain-decision-scheduled-ids dec-pvz-sh-units))))
               (not (not (memq 'void-ray (macro-brain-decision-scheduled-ids dec-pvz-sh-units))))
               (not (not (memq 'zealot (macro-brain-decision-scheduled-ids dec-pvz-sh-units)))))
          (format "4c2. PvZ vs >=3 Swarm Hosts schedules Oracle + VoidRay + Zealot runby (sched=~s)"
                  (macro-brain-decision-scheduled-ids dec-pvz-sh-units))))

;; ---------------------------------------------------------------------------
;; 5. #3271 #1 Secondary: Gas-Short Escrow Must Not Block 0-Gas Gas Harvesters
;; ---------------------------------------------------------------------------
(reset-macro-escrow-tracker!)
(let* ([dec-p-gas-short-assim
        ;; Exact Mothman-P vs Z-Base f=15008 pattern: 3 bases, 4 Assimilators (< 6),
        ;; 345M/139G, saving for Colossus (300M/200G, gas-short!). Assimilator (75M/0G)
        ;; MUST schedule instead of being blocked by Colossus's 300M mineral floor!
        (step-priority-macro-brain
         (make-macro-world-state
          #:race 'Protoss #:enemy-race 'Zerg #:frame 15008
          #:minerals 345 #:gas 139 #:supply-used 98 #:supply-cap 142 #:supply-left 44
          #:workers 54 #:active-bases 3 #:mineral-harvesters 42 #:gas-harvesters 12
          #:army-supply 44 #:enemy-threat-supply 20 #:under-attack? #f
          #:ready-building-counts (hasheq 'nexus 3 'pylon 16 'warp-gate 6 'cybernetics-core 1
                                          'robotics-facility 1 'robotics-bay 1 'assimilator 4)
          #:total-building-counts (hasheq 'nexus 3 'pylon 16 'warp-gate 6 'cybernetics-core 1
                                          'robotics-facility 1 'robotics-bay 1 'assimilator 4)
          #:unit-counts (hasheq 'probe 54 'stalker 12 'immortal 3 'colossus 1)
          #:enemy-unit-counts (hasheq 'roach 16 'ravager 4)
          #:open-facility-slots (hasheq 'townhall 3 'warp-gate 4 'robotics-facility 1)))]
       [_ (reset-macro-escrow-tracker!)]
       [dec-t-gas-short-ref
        ;; 2-base TvT with 2 Refineries (< 4), 190M/95G, saving for gas-short Siege Tank (150M/125G):
        ;; Refinery #3 (75M/0G) MUST schedule cleanly despite SiegeTank's 150M mineral floor!
        (step-priority-macro-brain
         (make-macro-world-state
          #:race 'Terran #:enemy-race 'Terran #:frame 5500
          #:minerals 190 #:gas 95 #:supply-used 58 #:supply-cap 86 #:supply-left 28
          #:workers 38 #:active-bases 2 #:mineral-harvesters 32 #:gas-harvesters 6
          #:army-supply 20 #:enemy-threat-supply 12 #:under-attack? #f
          #:ready-building-counts (hasheq 'orbital-command 2 'supply-depot 9 'barracks 4 'bunker 1
                                          'engineering-bay 1 'factory 1 'factory-techlab 1 'starport 1 'refinery 2)
          #:total-building-counts (hasheq 'orbital-command 2 'supply-depot 9 'barracks 4 'bunker 1
                                          'engineering-bay 1 'factory 1 'factory-techlab 1 'starport 1 'refinery 2)
          #:unit-counts (hasheq 'scv 38 'marine 14 'siege-tank 2)
          #:enemy-unit-counts (hasheq 'siege-tank 3 'marine 8)
          #:open-facility-slots (hasheq 'townhall 2 'barracks 0 'factory 1 'starport 0)))]
       [_ (reset-macro-escrow-tracker!)]
       [dec-z-gas-short-ext
        ;; 3-base Zerg with 3 Extractors (< 6), HydraDen ready, 210M/140G, saving for Spire (200M/200G):
        ;; Extractor #4 (25M/0G) MUST schedule cleanly despite Spire's 200M mineral floor!
        (step-priority-macro-brain
         (make-macro-world-state
          #:race 'Zerg #:enemy-race 'Terran #:frame 8600
          #:minerals 210 #:gas 140 #:supply-used 84 #:supply-cap 124 #:supply-left 40
          #:workers 50 #:active-bases 3 #:mineral-harvesters 41 #:gas-harvesters 9
          #:army-supply 34 #:enemy-threat-supply 18 #:under-attack? #f #:requires-anti-air? #t
          #:ready-building-counts (hasheq 'hatchery 2 'lair 1 'spawning-pool 1
                                          'roach-warren 1 'hydralisk-den 1 'extractor 3)
          #:total-building-counts (hasheq 'hatchery 2 'lair 1 'spawning-pool 1
                                          'roach-warren 1 'hydralisk-den 1 'extractor 3)
          #:unit-counts (hasheq 'drone 50 'queen 4 'roach 10 'ravager 2)
          #:enemy-unit-counts (hasheq 'battlecruiser 2 'marine 8)
          #:open-facility-slots (hasheq 'townhall 2 'larva 6)))])
  (check! (and (eq? (macro-brain-decision-saving-for dec-p-gas-short-assim) 'colossus)
               (not (not (memq 'assimilator (macro-brain-decision-scheduled-ids dec-p-gas-short-assim)))))
          (format "5a. Protoss saving for gas-short Colossus (345M/139G) still schedules Assimilator #5 (< 2*3 bases) (sav=~s sched=~s)"
                  (macro-brain-decision-saving-for dec-p-gas-short-assim)
                  (macro-brain-decision-scheduled-ids dec-p-gas-short-assim)))
  (check! (and (eq? (macro-brain-decision-saving-for dec-t-gas-short-ref) 'siege-tank)
               (not (not (memq 'refinery (macro-brain-decision-scheduled-ids dec-t-gas-short-ref)))))
          (format "5b. Terran saving for gas-short SiegeTank (190M/80G) still schedules Refinery #3 (< 2*2 bases) (sav=~s sched=~s)"
                  (macro-brain-decision-saving-for dec-t-gas-short-ref)
                  (macro-brain-decision-scheduled-ids dec-t-gas-short-ref)))
  (check! (and (eq? (macro-brain-decision-saving-for dec-z-gas-short-ext) 'spire)
               (not (not (memq 'extractor (macro-brain-decision-scheduled-ids dec-z-gas-short-ext)))))
          (format "5c. Zerg saving for gas-short Spire (210M/140G) still schedules Extractor #4 (< 2*3 bases) (sav=~s sched=~s)"
                  (macro-brain-decision-saving-for dec-z-gas-short-ext)
                  (macro-brain-decision-scheduled-ids dec-z-gas-short-ext))))

;; ---------------------------------------------------------------------------
;; 6. #3271 #4 Secondary: 2-Base Terran Barracks #3 Ahead of Urgent 3rd CC
;; ---------------------------------------------------------------------------
(reset-macro-escrow-tracker!)
(let* ([dec-t-2rax-escrow
        ;; 2-base Terran @ 6:45 (9072f), 2 Barracks (< 3), 130M (< 150M), low army (16),
        ;; enemy Protoss midgame active: escrows Barracks #3 ahead of 3rd CC!
        (step-priority-macro-brain
         (make-macro-world-state
          #:race 'Terran #:enemy-race 'Protoss #:frame 9072
          #:minerals 130 #:gas 120 #:supply-used 62 #:supply-cap 94 #:supply-left 32
          #:workers 46 #:active-bases 2 #:mineral-harvesters 34 #:gas-harvesters 12
          #:army-supply 16 #:enemy-threat-supply 14 #:under-attack? #f
          #:ready-building-counts (hasheq 'orbital-command 2 'supply-depot 10 'barracks 2
                                          'barracks-techlab 1 'factory 1 'factory-techlab 1
                                          'starport 1 'starport-reactor 1 'engineering-bay 1 'refinery 4)
          #:total-building-counts (hasheq 'orbital-command 2 'supply-depot 10 'barracks 2
                                          'barracks-techlab 1 'factory 1 'factory-techlab 1
                                          'starport 1 'starport-reactor 1 'engineering-bay 1 'refinery 4)
          #:unit-counts (hasheq 'scv 46 'marine 10 'siege-tank 2)
          #:enemy-unit-counts (hasheq 'phoenix 4 'stalker 8 'zealot 4)
          #:open-facility-slots (hasheq 'townhall 2 'barracks 0 'factory 0 'starport 0)))]
       [_ (reset-macro-escrow-tracker!)]
       [dec-t-2rax-vs-puck
        ;; Same state at 260M (< 400M): schedules Barracks #3 cleanly ahead of 3rd CC!
        (step-priority-macro-brain
         (make-macro-world-state
          #:race 'Terran #:enemy-race 'Protoss #:frame 9072
          #:minerals 260 #:gas 120 #:supply-used 62 #:supply-cap 94 #:supply-left 32
          #:workers 46 #:active-bases 2 #:mineral-harvesters 34 #:gas-harvesters 12
          #:army-supply 16 #:enemy-threat-supply 14 #:under-attack? #f
          #:ready-building-counts (hasheq 'orbital-command 2 'supply-depot 10 'barracks 2
                                          'barracks-techlab 1 'factory 1 'factory-techlab 1
                                          'starport 1 'starport-reactor 1 'engineering-bay 1 'refinery 4)
          #:total-building-counts (hasheq 'orbital-command 2 'supply-depot 10 'barracks 2
                                          'barracks-techlab 1 'factory 1 'factory-techlab 1
                                          'starport 1 'starport-reactor 1 'engineering-bay 1 'refinery 4)
          #:unit-counts (hasheq 'scv 46 'marine 10 'siege-tank 2)
          #:enemy-unit-counts (hasheq 'phoenix 4 'stalker 8 'zealot 4)
          #:open-facility-slots (hasheq 'townhall 2 'barracks 0 'factory 0 'starport 0)))]
       [_ (reset-macro-escrow-tracker!)]
       [dec-t-3rax-ok
        ;; Control: once Barracks #3 is already started, 3rd CC@920 resumes cleanly!
        (step-priority-macro-brain
         (make-macro-world-state
          #:race 'Terran #:enemy-race 'Protoss #:frame 9072
          #:minerals 260 #:gas 120 #:supply-used 62 #:supply-cap 94 #:supply-left 32
          #:workers 46 #:active-bases 2 #:mineral-harvesters 34 #:gas-harvesters 12
          #:army-supply 16 #:enemy-threat-supply 14 #:under-attack? #f
          #:ready-building-counts (hasheq 'orbital-command 2 'supply-depot 10 'barracks 2
                                          'barracks-techlab 1 'factory 1 'factory-techlab 1
                                          'starport 1 'starport-reactor 1 'engineering-bay 1 'refinery 4)
          #:total-building-counts (hasheq 'orbital-command 2 'supply-depot 10 'barracks 3
                                          'barracks-techlab 1 'factory 1 'factory-techlab 1
                                          'starport 1 'starport-reactor 1 'engineering-bay 1 'refinery 4)
          #:unit-counts (hasheq 'scv 46 'marine 10 'siege-tank 2)
          #:enemy-unit-counts (hasheq 'phoenix 4 'stalker 8 'zealot 4)
          #:open-facility-slots (hasheq 'townhall 2 'barracks 0 'factory 0 'starport 0)))]
       [_ (reset-macro-escrow-tracker!)]
       [dec-t-2rax-420m
        ;; Control: when minerals >= 400 already banked on 2 Barracks, 3rd CC builds immediately!
        (step-priority-macro-brain
         (make-macro-world-state
          #:race 'Terran #:enemy-race 'Protoss #:frame 9072
          #:minerals 420 #:gas 120 #:supply-used 62 #:supply-cap 94 #:supply-left 32
          #:workers 46 #:active-bases 2 #:mineral-harvesters 34 #:gas-harvesters 12
          #:army-supply 16 #:enemy-threat-supply 14 #:under-attack? #f
          #:ready-building-counts (hasheq 'orbital-command 2 'supply-depot 10 'barracks 2
                                          'barracks-techlab 1 'factory 1 'factory-techlab 1
                                          'starport 1 'starport-reactor 1 'engineering-bay 1 'refinery 4)
          #:total-building-counts (hasheq 'orbital-command 2 'supply-depot 10 'barracks 2
                                          'barracks-techlab 1 'factory 1 'factory-techlab 1
                                          'starport 1 'starport-reactor 1 'engineering-bay 1 'refinery 4)
          #:unit-counts (hasheq 'scv 46 'marine 10 'siege-tank 2)
          #:enemy-unit-counts (hasheq 'phoenix 4 'stalker 8 'zealot 4)
          #:open-facility-slots (hasheq 'townhall 2 'barracks 0 'factory 0 'starport 0)))])
  (check! (and (eq? (macro-brain-decision-saving-for dec-t-2rax-escrow) 'barracks)
               (> (decision-cand-u dec-t-2rax-escrow 'barracks)
                  (decision-cand-u dec-t-2rax-escrow 'command-center)))
          (format "6a1. 2-base Terran w/ 2 Rax at 130M escrows Barracks #3 ahead of 3rd CC (sav=~s rax-u=~a cc-u=~a)"
                  (macro-brain-decision-saving-for dec-t-2rax-escrow)
                  (decision-cand-u dec-t-2rax-escrow 'barracks)
                  (decision-cand-u dec-t-2rax-escrow 'command-center)))
  (check! (and (not (not (memq 'barracks (macro-brain-decision-scheduled-ids dec-t-2rax-vs-puck))))
               (> (decision-cand-u dec-t-2rax-vs-puck 'barracks)
                  (decision-cand-u dec-t-2rax-vs-puck 'command-center)))
          (format "6a2. 2-base Terran w/ 2 Rax & low army vs active midgame schedules Barracks #3 ahead of 3rd CC (sched=~s rax-u=~a cc-u=~a)"
                  (macro-brain-decision-scheduled-ids dec-t-2rax-vs-puck)
                  (decision-cand-u dec-t-2rax-vs-puck 'barracks)
                  (decision-cand-u dec-t-2rax-vs-puck 'command-center)))
  (check! (and (>= (decision-cand-u dec-t-3rax-ok 'command-center) 920.0)
               (eq? (macro-brain-decision-saving-for dec-t-3rax-ok) 'command-center))
          (format "6b. Control: once Barracks #3 is started, urgent 3rd CC@920 resumes cleanly (sav=~s cc-u=~a)"
                  (macro-brain-decision-saving-for dec-t-3rax-ok)
                  (decision-cand-u dec-t-3rax-ok 'command-center)))
  (check! (not (not (memq 'command-center (macro-brain-decision-scheduled-ids dec-t-2rax-420m))))
          (format "6c. Control: at 420M (>=400M) 2-base Terran drops 3rd CC immediately (sched=~s cc-u=~a)"
                  (macro-brain-decision-scheduled-ids dec-t-2rax-420m)
                  (decision-cand-u dec-t-2rax-420m 'command-center))))

;; ---------------------------------------------------------------------------
;; 7. #3283/#3284 Early Ling-Rush Fixes: Terran 4-6 Ling Reactor & Zerg 12-Pool
;; ---------------------------------------------------------------------------
(reset-macro-escrow-tracker!)
(let* ([dec-t-6ling-reactor
        ;; 7a. 1-base Terran vs 6-Ling wave (0 Roaches/Ravagers, Factory ready, Bunker ready):
        ;;     triggers terran-pure-ling-flood-reactor-mode? -> factory-reactor + barracks-reactor!
        (step-priority-macro-brain
         (make-macro-world-state
          #:race 'Terran #:enemy-race 'Zerg #:frame 3600
          #:minerals 200 #:gas 110 #:supply-used 28 #:supply-cap 39 #:supply-left 11
          #:workers 20 #:active-bases 1 #:mineral-harvesters 17 #:gas-harvesters 3
          #:army-supply 8 #:enemy-threat-supply 3 #:under-attack? #f
          #:ready-building-counts (hasheq 'orbital-command 1 'supply-depot 3 'barracks 1
                                          'bunker 1 'factory 1 'refinery 1)
          #:total-building-counts (hasheq 'orbital-command 1 'supply-depot 3 'barracks 1
                                          'bunker 1 'factory 1 'refinery 1)
          #:unit-counts (hasheq 'scv 20 'marine 6 'hellion 1)
          #:enemy-unit-counts (hasheq 'zergling 6)
          #:open-facility-slots (hasheq 'townhall 1 'barracks 1 'factory 1)))]
       [_ (reset-macro-escrow-tracker!)]
       [dec-t-4ling-attack-reactor
        ;; 7b. 1-base Terran vs 4-Ling wave WITH under-attack?=#t:
        ;;     triggers terran-pure-ling-flood-reactor-mode? -> factory-reactor@>=930!
        (step-priority-macro-brain
         (make-macro-world-state
          #:race 'Terran #:enemy-race 'Zerg #:frame 3400
          #:minerals 160 #:gas 90 #:supply-used 26 #:supply-cap 39 #:supply-left 13
          #:workers 19 #:active-bases 1 #:mineral-harvesters 16 #:gas-harvesters 3
          #:army-supply 7 #:enemy-threat-supply 2 #:under-attack? #t
          #:ready-building-counts (hasheq 'orbital-command 1 'supply-depot 3 'barracks 1
                                          'bunker 1 'factory 1 'refinery 1)
          #:total-building-counts (hasheq 'orbital-command 1 'supply-depot 3 'barracks 1
                                          'bunker 1 'factory 1 'refinery 1)
          #:unit-counts (hasheq 'scv 19 'marine 5 'hellion 1)
          #:enemy-unit-counts (hasheq 'zergling 4)
          #:open-facility-slots (hasheq 'townhall 1 'barracks 1 'factory 1)))]
       [_ (reset-macro-escrow-tracker!)]
       [dec-z-12pool-2lings
        ;; 7c. ZvZ @ 85s (1904f < 2688f), SpawningPool just completed, 2 enemy Lings arrived:
        ;;     must immediately train Zergling@960 ahead of Drone@590 / Extractor@490!
        (step-priority-macro-brain
         (make-macro-world-state
          #:race 'Zerg #:enemy-race 'Zerg #:frame 1904
          #:minerals 120 #:gas 0 #:supply-used 18 #:supply-cap 28 #:supply-left 10
          #:workers 18 #:active-bases 2 #:mineral-harvesters 18 #:gas-harvesters 0
          #:army-supply 0 #:enemy-threat-supply 1 #:under-attack? #f
          #:ready-building-counts (hasheq 'hatchery 2 'spawning-pool 1)
          #:total-building-counts (hasheq 'hatchery 2 'spawning-pool 1)
          #:unit-counts (hasheq 'drone 18 'overlord 2)
          #:enemy-unit-counts (hasheq 'zergling 2)
          #:open-facility-slots (hasheq 'townhall 2 'larva 3)))]
       [_ (reset-macro-escrow-tracker!)]
       [dec-z-12pool-1ling-attack
        ;; 7d. ZvZ @ 85s (1904f < 2688f), 1 visible Ling + under-attack?=#t:
        ;;     must immediately train Zergling@960 ahead of Drone / Extractor!
        (step-priority-macro-brain
         (make-macro-world-state
          #:race 'Zerg #:enemy-race 'Zerg #:frame 1904
          #:minerals 100 #:gas 0 #:supply-used 17 #:supply-cap 28 #:supply-left 11
          #:workers 17 #:active-bases 2 #:mineral-harvesters 17 #:gas-harvesters 0
          #:army-supply 0 #:enemy-threat-supply 1 #:under-attack? #t
          #:ready-building-counts (hasheq 'hatchery 2 'spawning-pool 1)
          #:total-building-counts (hasheq 'hatchery 2 'spawning-pool 1)
          #:unit-counts (hasheq 'drone 17 'overlord 2)
          #:enemy-unit-counts (hasheq 'zergling 1)
          #:open-facility-slots (hasheq 'townhall 2 'larva 3)))]
       [_ (reset-macro-escrow-tracker!)]
       [dec-z-post2m-2lings-calm
        ;; 7e. Control: ZvZ AFTER 2:00 (frame 3000 >= 2688f) with only 2 calm scouting Lings:
        ;;     does NOT panic-lock into 960.0 Zergling rush override!
        (step-priority-macro-brain
         (make-macro-world-state
          #:race 'Zerg #:enemy-race 'Zerg #:frame 3000
          #:minerals 150 #:gas 0 #:supply-used 24 #:supply-cap 36 #:supply-left 12
          #:workers 22 #:active-bases 2 #:mineral-harvesters 22 #:gas-harvesters 0
          #:army-supply 2 #:enemy-threat-supply 0 #:under-attack? #f
          #:ready-building-counts (hasheq 'hatchery 2 'spawning-pool 1)
          #:total-building-counts (hasheq 'hatchery 2 'spawning-pool 1)
          #:unit-counts (hasheq 'drone 22 'zergling 4 'overlord 3)
          #:enemy-unit-counts (hasheq 'zergling 2)
          #:open-facility-slots (hasheq 'townhall 2 'larva 3)))])
  (check! (and (not (not (memq 'factory-reactor (macro-brain-decision-scheduled-ids dec-t-6ling-reactor))))
               (not (not (memq 'barracks-reactor (macro-brain-decision-scheduled-ids dec-t-6ling-reactor))))
               (>= (decision-cand-u dec-t-6ling-reactor 'factory-reactor) 930.0)
               (not (memq 'factory-techlab (macro-brain-decision-scheduled-ids dec-t-6ling-reactor))))
          (format "7a. 1-base Terran vs 6-Ling wave triggers FactoryReactor + BarracksReactor (sched=~s fr-u=~a)"
                  (macro-brain-decision-scheduled-ids dec-t-6ling-reactor)
                  (decision-cand-u dec-t-6ling-reactor 'factory-reactor)))
  (check! (and (not (not (memq 'factory-reactor (macro-brain-decision-scheduled-ids dec-t-4ling-attack-reactor))))
               (>= (decision-cand-u dec-t-4ling-attack-reactor 'factory-reactor) 930.0))
          (format "7b. 1-base Terran vs 4-Ling wave under attack triggers FactoryReactor (sched=~s fr-u=~a)"
                  (macro-brain-decision-scheduled-ids dec-t-4ling-attack-reactor)
                  (decision-cand-u dec-t-4ling-attack-reactor 'factory-reactor)))
  (check! (and (not (not (memq 'zergling (macro-brain-decision-scheduled-ids dec-z-12pool-2lings))))
               (>= (decision-cand-u dec-z-12pool-2lings 'zergling) 960.0)
               (not (memq 'drone (macro-brain-decision-scheduled-ids dec-z-12pool-2lings)))
               (not (memq 'extractor (macro-brain-decision-scheduled-ids dec-z-12pool-2lings))))
          (format "7c. ZvZ <2:00 vs 2 enemy Lings immediately prioritizes Zergling@960 over Drone/Extractor (sched=~s ling-u=~a)"
                  (macro-brain-decision-scheduled-ids dec-z-12pool-2lings)
                  (decision-cand-u dec-z-12pool-2lings 'zergling)))
  (check! (and (not (not (memq 'zergling (macro-brain-decision-scheduled-ids dec-z-12pool-1ling-attack))))
               (>= (decision-cand-u dec-z-12pool-1ling-attack 'zergling) 960.0)
               (not (memq 'drone (macro-brain-decision-scheduled-ids dec-z-12pool-1ling-attack))))
          (format "7d. ZvZ <2:00 vs 1 enemy Ling under attack prioritizes Zergling@960 over Drone (sched=~s ling-u=~a)"
                  (macro-brain-decision-scheduled-ids dec-z-12pool-1ling-attack)
                  (decision-cand-u dec-z-12pool-1ling-attack 'zergling)))
  (check! (< (decision-cand-u dec-z-post2m-2lings-calm 'zergling) 960.0)
          (format "7e. Control: ZvZ post-2:00 w/ 2 calm scouting Lings does not fire 960.0 rush lock (sched=~s ling-u=~a)"
                  (macro-brain-decision-scheduled-ids dec-z-post2m-2lings-calm)
                  (decision-cand-u dec-z-post2m-2lings-calm 'zergling))))

(printf "\n=== Summary: ~a passed, ~a failed ===\n" pass-cnt fail-cnt)
(when (> fail-cnt 0) (exit 1))
