#lang racket/base

;; =============================================================================
;; Loop 92 Priority Macro Brain Regression Suite
;; Covers all 4 PMB fixes from #3244/#3245:
;;   1. Rank 1: T2.5/T3 tech escrow grace (672f), backoff exemption, and Protoss
;;      anti-capital-air Fleet Beacon (1660.0) & Blink (25G/gas-income) unlock.
;;   2. Rank 2A: Terran sustained 1-base Ling-flood hold past 210s (blocks
;;      midgame CC@910) + pure-Ling Reactor mode (factory-reactor/barracks-reactor/
;;      hellion over factory-techlab/barracks-techlab/marauder/siege-tank).
;;   3. Rank 2B: ZvZ Ling-flood Baneling Nest unblock (>=1 Spine + >=50G, even
;;      with 0 Queens and <12 Lings) while keeping Roach Warren suppressed.
;;   4. Rank 3: ZvT anti-Siege-Tank (>=4 Tanks) T3 tech ladder (865..920,
;;      escrow >=50G, backoff-exempt) above Hydra/Bane/Ravager.
;; =============================================================================

(require racket/file
         racket/list
         "../lib/econ-ledger.rkt"
         "../lib/plan/macro-ability-policy.rkt"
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

(printf "=== Loop 92 Priority Macro Brain Regression Suite ===\n")

;; ---------------------------------------------------------------------------
;; 0. Monolith LOC Budget Ratchet (< 18,000 LOC)
;; ---------------------------------------------------------------------------
(let ([pmb-lines (file->lines "lib/priority-macro-brain.rkt")])
  (check! (< (length pmb-lines) 18000)
          (format "0. priority-macro-brain.rkt stays < 18,000 LOC (got ~a)" (length pmb-lines))))

;; ---------------------------------------------------------------------------
;; 1. Rank 1: T2.5/T3 Escrow Grace, Backoff Exemption & Protoss Anti-Cap-Air
;; ---------------------------------------------------------------------------

;; 1a. Protoss vs Tempests with <2 live Void Rays & 199G escrows Fleet Beacon (1660.0)
;;     instead of spending on Void Ray (1520.0) or Stalker (840.0), and schedules at 205G.
(reset-macro-escrow-tracker!)
(let* ([mk-pvp-tempest
        (lambda (m g)
          (make-macro-world-state
           #:race 'Protoss #:enemy-race 'Protoss #:frame 9932
           #:minerals m #:gas g #:supply-used 94 #:supply-cap 134 #:supply-left 40 #:pending-supply 0
           #:workers 48 #:active-bases 3 #:mineral-harvesters 36 #:gas-harvesters 12
           #:army-supply 46 #:enemy-threat-supply 20 #:under-attack? #f #:requires-anti-air? #t
           #:ready-building-counts (hasheq 'nexus 3 'pylon 14 'warp-gate 6 'cybernetics-core 1
                                           'twilight-council 1 'stargate 2 'assimilator 6)
           #:total-building-counts (hasheq 'nexus 3 'pylon 14 'warp-gate 6 'cybernetics-core 1
                                           'twilight-council 1 'stargate 2 'assimilator 6)
           #:unit-counts (hasheq 'probe 48 'stalker 14 'void-ray 1)
           #:enemy-unit-counts (hasheq 'tempest 4 'stalker 6)
           #:enemy-building-counts (hasheq 'fleet-beacon 1)
           #:open-facility-slots (hasheq 'townhall 3 'warp-gate 4 'stargate 2)))]
       [dec-escrow (step-priority-macro-brain (mk-pvp-tempest 350 199))]
       [dec-lowgas (step-priority-macro-brain (mk-pvp-tempest 350 40))]
       [dec-build  (step-priority-macro-brain (mk-pvp-tempest 350 205))])
  (check! (and (eq? (macro-brain-decision-saving-for dec-escrow) 'fleet-beacon)
               (not (memq 'void-ray (macro-brain-decision-scheduled-ids dec-escrow)))
               (not (memq 'stalker (macro-brain-decision-scheduled-ids dec-escrow)))
               (>= (decision-cand-u dec-escrow 'fleet-beacon) 1660.0))
          (format "1a1. PvP anti-Tempest at 199G w/ 1 VoidRay escrows fleet-beacon@>=1660 over VR/Stalker (saving=~s sched=~s u=~a)"
                  (macro-brain-decision-saving-for dec-escrow)
                  (macro-brain-decision-scheduled-ids dec-escrow)
                  (decision-cand-u dec-escrow 'fleet-beacon)))
  (check! (and (eq? (macro-brain-decision-saving-for dec-lowgas) 'fleet-beacon)
               (not (memq 'stalker (macro-brain-decision-scheduled-ids dec-lowgas))))
          (format "1a2. PvP anti-Tempest at 40G still escrows fleet-beacon without 150G floor trap (saving=~s sched=~s)"
                  (macro-brain-decision-saving-for dec-lowgas)
                  (macro-brain-decision-scheduled-ids dec-lowgas)))
  (check! (and (memq 'fleet-beacon (macro-brain-decision-scheduled-ids dec-build))
               (not (memq 'void-ray (macro-brain-decision-scheduled-ids dec-build))))
          (format "1a3. PvP anti-Tempest at 350M/205G schedules fleet-beacon immediately over void-ray (sched=~s)"
                  (macro-brain-decision-scheduled-ids dec-build))))

;; 1b. All 8 T2.5/T3 tech buildings get 672f escrow grace (no 224f timeout) AND
;;     fleet-beacon stays exempt even if forced into escrow backoff.
(let ([t25-t3-syms '(fleet-beacon greater-spire fusion-core robotics-bay
                     templar-archive dark-shrine lurker-den ultralisk-cavern)])
  (for ([sym (in-list t25-t3-syms)])
    (reset-macro-escrow-tracker!)
    (define race (cond [(memq sym '(greater-spire lurker-den ultralisk-cavern)) 'Zerg]
                       [(eq? sym 'fusion-core) 'Terran]
                       [else 'Protoss]))
    (macro-escrow-sync-entry! race 'Protoss 8000 80 2 #:workers 40 #:gas 50)
    (macro-escrow-record-decision! race 'Protoss 8000 80 2 sym '())
    (macro-escrow-sync-entry! race 'Protoss 8120 90 2 #:workers 40 #:gas 80)
    (macro-escrow-record-decision! race 'Protoss 8120 90 2 sym '())
    (macro-escrow-sync-entry! race 'Protoss 8260 95 2 #:workers 40 #:gas 110)
    (macro-escrow-record-decision! race 'Protoss 8260 95 2 sym '())
    (define st-400 (macro-escrow-sync-entry! race 'Protoss 8400 99 2 #:workers 40 #:gas 140))
    (check! (and (not (macro-escrow-in-backoff? st-400 8400 sym))
                 (eq? (hash-ref st-400 'active-id #f) sym))
            (format "1b. ~a receives 672f escrow grace (not expired at +400f)" sym))))

;; Force fleet-beacon past 672f timeout into backoff; anti-Tempest exemption must still escrow it!
(reset-macro-escrow-tracker!)
(let ()
  (macro-escrow-sync-entry! 'Protoss 'Protoss 8000 100 3 #:workers 48 #:gas 50)
  (macro-escrow-record-decision! 'Protoss 'Protoss 8000 100 3 'fleet-beacon '())
  (macro-escrow-sync-entry! 'Protoss 'Protoss 8700 100 3 #:workers 48 #:gas 50) ; forces expiry -> backoff until 8812
  (define dec-backoff
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Protoss #:enemy-race 'Protoss #:frame 8720
      #:minerals 320 #:gas 160 #:supply-used 94 #:supply-cap 134 #:supply-left 40 #:pending-supply 0
      #:workers 48 #:active-bases 3 #:mineral-harvesters 36 #:gas-harvesters 12
      #:army-supply 46 #:enemy-threat-supply 18 #:under-attack? #f #:requires-anti-air? #t
      #:ready-building-counts (hasheq 'nexus 3 'pylon 14 'warp-gate 6 'cybernetics-core 1
                                      'twilight-council 1 'stargate 2 'assimilator 6)
      #:total-building-counts (hasheq 'nexus 3 'pylon 14 'warp-gate 6 'cybernetics-core 1
                                      'twilight-council 1 'stargate 2 'assimilator 6)
      #:unit-counts (hasheq 'probe 48 'stalker 14 'void-ray 1)
      #:enemy-unit-counts (hasheq 'tempest 4 'stalker 6)
      #:open-facility-slots (hasheq 'townhall 3 'warp-gate 4 'stargate 2))))
  (check! (eq? (macro-brain-decision-saving-for dec-backoff) 'fleet-beacon)
          (format "1b-ex. fleet-beacon stays backoff-exempt under anti-Tempest (saving=~s)"
                  (macro-brain-decision-saving-for dec-backoff))))

;; 1c. Anti-Tempest Blink escrows at 40G (below old 100G floor trap) when Twilight ready + >=6 Stalkers
(reset-macro-escrow-tracker!)
(let ([dec-blink
       (step-priority-macro-brain
        (make-macro-world-state
         #:race 'Protoss #:enemy-race 'Protoss #:frame 7200
         #:minerals 200 #:gas 45 #:supply-used 68 #:supply-cap 94 #:supply-left 26 #:pending-supply 0
         #:workers 40 #:active-bases 2 #:mineral-harvesters 30 #:gas-harvesters 10
         #:army-supply 28 #:enemy-threat-supply 12 #:under-attack? #f #:requires-anti-air? #t
         #:ready-building-counts (hasheq 'nexus 2 'pylon 10 'warp-gate 4 'cybernetics-core 1
                                         'twilight-council 1 'assimilator 4)
         #:total-building-counts (hasheq 'nexus 2 'pylon 10 'warp-gate 4 'cybernetics-core 1
                                         'twilight-council 1 'stargate 1 'assimilator 4)
         #:unit-counts (hasheq 'probe 40 'stalker 8)
         #:enemy-unit-counts (hasheq 'tempest 2 'stalker 4)
         #:open-facility-slots (hasheq 'townhall 2 'warp-gate 3 'twilight-council 1)))])
  (check! (and (eq? (macro-brain-decision-saving-for dec-blink) 'blink)
               (not (memq 'stalker (macro-brain-decision-scheduled-ids dec-blink))))
          (format "1c. Anti-Tempest Blink escrows at 45G over Stalker instead of 100G trap (saving=~s sched=~s)"
                  (macro-brain-decision-saving-for dec-blink)
                  (macro-brain-decision-scheduled-ids dec-blink))))

;; ---------------------------------------------------------------------------
;; 2. Rank 2A: Terran Sustained 1-Base Ling Flood & Reactor Tech
;; ---------------------------------------------------------------------------

;; 2a. Post-210s (frame=5500, 245s) sustained 1-base Ling flood blocks CC@910.0
(reset-macro-escrow-tracker!)
(let* ([dec-flood
        (step-priority-macro-brain
         (make-macro-world-state
          #:race 'Terran #:enemy-race 'Zerg #:frame 5500
          #:minerals 350 #:gas 75 #:supply-used 34 #:supply-cap 47 #:supply-left 13 #:pending-supply 0
          #:workers 20 #:active-bases 1 #:mineral-harvesters 14 #:gas-harvesters 6
          #:army-supply 10 #:enemy-threat-supply 8 #:under-attack? #f
          #:ready-building-counts (hasheq 'orbital-command 1 'supply-depot 3 'barracks 1
                                          'factory 1 'bunker 1 'refinery 1)
          #:total-building-counts (hasheq 'orbital-command 1 'supply-depot 3 'barracks 1
                                          'factory 1 'bunker 1 'refinery 1)
          #:unit-counts (hasheq 'scv 20 'marine 6 'hellion 2)
          #:enemy-unit-counts (hasheq 'zergling 14)
          #:open-facility-slots (hasheq 'townhall 1 'barracks 1 'factory 1)))]
       [dec-wall-dmg
        (step-priority-macro-brain
         (obs-hash->macro-world-state
          (hasheq 'race 'Terran 'enemy-race 'Zerg 'frame 5800
                  'minerals 350 'gas 75 'supply-used 42 'supply-cap 55 'supply-left 13
                  'army-supply 18 'enemy-threat-supply 6 'under-attack? #f
                  'ally-units (append
                               (for/list ([i (in-range 20)]) (hasheq 'id (+ 10 i) 'type 'scv))
                               (for/list ([i (in-range 10)]) (hasheq 'id (+ 50 i) 'type 'marine))
                               (for/list ([i (in-range 4)])  (hasheq 'id (+ 70 i) 'type 'hellion)))
                  'ally-buildings (list (hasheq 'id 1 'type 'orbital-command 'build-progress 1.0 'hp 1500 'max-hp 1500)
                                        (hasheq 'id 2 'type 'supply-depot 'build-progress 1.0 'hp 180 'max-hp 400)
                                        (hasheq 'id 3 'type 'supply-depot 'build-progress 1.0 'hp 400 'max-hp 400)
                                        (hasheq 'id 4 'type 'barracks 'build-progress 1.0 'hp 1000 'max-hp 1000)
                                        (hasheq 'id 5 'type 'factory 'build-progress 1.0 'hp 1250 'max-hp 1250)
                                        (hasheq 'id 6 'type 'bunker 'build-progress 1.0 'hp 400 'max-hp 400)
                                        (hasheq 'id 7 'type 'refinery 'build-progress 1.0 'hp 500 'max-hp 500))
                  'enemy-units (for/list ([i (in-range 12)]) (hasheq 'id (+ 200 i) 'type 'zergling))
                  'open-facility-slots (hasheq 'townhall 1 'barracks 1 'factory 1))))])
  (check! (and (not (eq? (macro-brain-decision-saving-for dec-flood) 'command-center))
               (not (memq 'command-center (macro-brain-decision-scheduled-ids dec-flood))))
          (format "2a1. Sustained 1-base Terran Ling flood at 245s blocks CC@910 (saving=~s sched=~s)"
                  (macro-brain-decision-saving-for dec-flood)
                  (macro-brain-decision-scheduled-ids dec-flood)))
  (check! (and (not (eq? (macro-brain-decision-saving-for dec-wall-dmg) 'command-center))
               (not (memq 'command-center (macro-brain-decision-scheduled-ids dec-wall-dmg))))
          (format "2a2. Damaged wall Depot at 259s keeps CC blocked even at army=18 (saving=~s sched=~s)"
                  (macro-brain-decision-saving-for dec-wall-dmg)
                  (macro-brain-decision-scheduled-ids dec-wall-dmg))))

;; 2b. Pure Zergling flood suppresses factory-techlab/barracks-techlab/marauder/siege-tank
;;     and builds factory-reactor + barracks-reactor + hellion; Roaches unlock TechLab again.
(reset-macro-escrow-tracker!)
(let* ([dec-fac-reac
        (step-priority-macro-brain
         (make-macro-world-state
          #:race 'Terran #:enemy-race 'Zerg #:frame 3800
          #:minerals 160 #:gas 75 #:supply-used 31 #:supply-cap 47 #:supply-left 16 #:pending-supply 0
          #:workers 20 #:active-bases 1 #:mineral-harvesters 14 #:gas-harvesters 6
          #:army-supply 7 #:enemy-threat-supply 6 #:under-attack? #f
          #:ready-building-counts (hasheq 'orbital-command 1 'supply-depot 3 'barracks 1
                                          'factory 1 'bunker 1 'refinery 1)
          #:total-building-counts (hasheq 'orbital-command 1 'supply-depot 3 'barracks 1
                                          'factory 1 'bunker 1 'refinery 1)
          #:unit-counts (hasheq 'scv 20 'marine 5 'hellion 1)
          #:enemy-unit-counts (hasheq 'zergling 12)
          #:open-facility-slots (hasheq 'townhall 1 'barracks 1 'factory 1)))]
       [dec-rax-reac
        (step-priority-macro-brain
         (make-macro-world-state
          #:race 'Terran #:enemy-race 'Zerg #:frame 4600
          #:minerals 160 #:gas 75 #:supply-used 35 #:supply-cap 47 #:supply-left 12 #:pending-supply 0
          #:workers 20 #:active-bases 1 #:mineral-harvesters 14 #:gas-harvesters 6
          #:army-supply 9 #:enemy-threat-supply 6 #:under-attack? #f
          #:ready-building-counts (hasheq 'orbital-command 1 'supply-depot 3 'barracks 1
                                          'factory 1 'factory-reactor 1 'bunker 1 'refinery 1)
          #:total-building-counts (hasheq 'orbital-command 1 'supply-depot 3 'barracks 1
                                          'factory 1 'factory-reactor 1 'bunker 1 'refinery 1)
          #:unit-counts (hasheq 'scv 20 'marine 5 'hellion 2)
          #:enemy-unit-counts (hasheq 'zergling 12)
          #:open-facility-slots (hasheq 'townhall 1 'barracks 1 'factory 2)))]
       [dec-roaches
        (step-priority-macro-brain
         (make-macro-world-state
          #:race 'Terran #:enemy-race 'Zerg #:frame 4600
          #:minerals 160 #:gas 100 #:supply-used 35 #:supply-cap 47 #:supply-left 12 #:pending-supply 0
          #:workers 22 #:active-bases 1 #:mineral-harvesters 16 #:gas-harvesters 6
          #:army-supply 10 #:enemy-threat-supply 8 #:under-attack? #f
          #:ready-building-counts (hasheq 'orbital-command 1 'supply-depot 3 'barracks 1
                                          'factory 1 'bunker 1 'refinery 1)
          #:total-building-counts (hasheq 'orbital-command 1 'supply-depot 3 'barracks 1
                                          'factory 1 'bunker 1 'refinery 1)
          #:unit-counts (hasheq 'scv 22 'marine 6 'hellion 2)
          #:enemy-unit-counts (hasheq 'zergling 10 'roach 4)
          #:open-facility-slots (hasheq 'townhall 1 'barracks 1 'factory 1)))])
  (check! (and (memq 'factory-reactor (macro-brain-decision-scheduled-ids dec-fac-reac))
               (not (memq 'factory-techlab (macro-brain-decision-scheduled-ids dec-fac-reac)))
               (not (memq 'barracks-techlab (macro-brain-decision-scheduled-ids dec-fac-reac)))
               (not (memq 'marauder (macro-brain-decision-scheduled-ids dec-fac-reac))))
          (format "2b1. Pure Ling flood prioritizes factory-reactor over TechLab/Marauder (sched=~s)"
                  (macro-brain-decision-scheduled-ids dec-fac-reac)))
  (check! (and (memq 'barracks-reactor (macro-brain-decision-scheduled-ids dec-rax-reac))
               (memq 'hellion (macro-brain-decision-scheduled-ids dec-rax-reac))
               (not (memq 'barracks-techlab (macro-brain-decision-scheduled-ids dec-rax-reac))))
          (format "2b2. Pure Ling flood builds barracks-reactor + hellions once factory-reactor exists (sched=~s)"
                  (macro-brain-decision-scheduled-ids dec-rax-reac)))
  (check! (not (memq 'factory-reactor (macro-brain-decision-scheduled-ids dec-roaches)))
          (format "2b3. Control: enemy Roaches exit pure-Ling Reactor mode (sched=~s)"
                  (macro-brain-decision-scheduled-ids dec-roaches))))

;; ---------------------------------------------------------------------------
;; 3. Rank 2B: ZvZ Ling-Flood Baneling Nest Unblock
;; ---------------------------------------------------------------------------
(reset-macro-escrow-tracker!)
(let* ([dec-zvz-bn
        (step-priority-macro-brain
         (make-macro-world-state
          #:race 'Zerg #:enemy-race 'Zerg #:frame 4200
          #:minerals 130 #:gas 120 #:supply-used 22 #:supply-cap 30 #:supply-left 8 #:pending-supply 0
          #:workers 15 #:active-bases 1 #:mineral-harvesters 12 #:gas-harvesters 3
          #:army-supply 3 #:enemy-threat-supply 6 #:under-attack? #t
          #:ready-building-counts (hasheq 'hatchery 1 'spawning-pool 1 'extractor 1 'spine-crawler 1)
          #:total-building-counts (hasheq 'hatchery 1 'spawning-pool 1 'extractor 1 'spine-crawler 1)
          #:unit-counts (hasheq 'drone 15 'overlord 3 'zergling 6)
          #:enemy-unit-counts (hasheq 'zergling 12)
          #:open-facility-slots (hasheq 'townhall 1 'larva 3)))]
       [dec-zvz-nospine
        (step-priority-macro-brain
         (make-macro-world-state
          #:race 'Zerg #:enemy-race 'Zerg #:frame 3600
          #:minerals 130 #:gas 120 #:supply-used 20 #:supply-cap 30 #:supply-left 10 #:pending-supply 0
          #:workers 15 #:active-bases 1 #:mineral-harvesters 12 #:gas-harvesters 3
          #:army-supply 3 #:enemy-threat-supply 6 #:under-attack? #t
          #:ready-building-counts (hasheq 'hatchery 1 'spawning-pool 1 'extractor 1)
          #:total-building-counts (hasheq 'hatchery 1 'spawning-pool 1 'extractor 1)
          #:unit-counts (hasheq 'drone 15 'overlord 3 'zergling 6)
          #:enemy-unit-counts (hasheq 'zergling 12)
          #:open-facility-slots (hasheq 'townhall 1 'larva 3)))])
  (check! (and (memq 'baneling-nest (macro-brain-decision-scheduled-ids dec-zvz-bn))
               (not (memq 'roach-warren (macro-brain-decision-scheduled-ids dec-zvz-bn))))
          (format "3a. ZvZ Ling flood w/ 0 Queens + 1 Spine + 120G unblocks baneling-nest (sched=~s)"
                  (macro-brain-decision-scheduled-ids dec-zvz-bn)))
  (check! (not (memq 'baneling-nest (macro-brain-decision-scheduled-ids dec-zvz-nospine)))
          (format "3b. Control: ZvZ Ling flood w/ 0 Spines holds baneling-nest until Spine #1 (sched=~s)"
                  (macro-brain-decision-scheduled-ids dec-zvz-nospine))))

;; ---------------------------------------------------------------------------
;; 4. Rank 3: ZvT Anti-Siege-Tank (>=4 Tanks) T3 Tech Ladder Priority
;; ---------------------------------------------------------------------------
(reset-macro-escrow-tracker!)
(let* ([mk-zvt-tanks
        (lambda (m g rdy tot u-cnts open-slots)
          (make-macro-world-state
           #:race 'Zerg #:enemy-race 'Terran #:frame 12500
           #:minerals m #:gas g #:supply-used 110 #:supply-cap 154 #:supply-left 44 #:pending-supply 0
           #:workers 60 #:active-bases 3 #:mineral-harvesters 42 #:gas-harvesters 18
           #:army-supply 32 #:enemy-threat-supply 28 #:under-attack? #f
           #:ready-building-counts rdy #:total-building-counts tot
           #:unit-counts u-cnts
           #:enemy-unit-counts (hasheq 'siege-tank-sieged 6 'marine 24 'medivac 2)
           #:open-facility-slots open-slots))]
       [base-u (hasheq 'drone 60 'overlord 18 'queen 4 'zergling 12 'roach 6 'hydralisk 6 'ravager 2)]
       [dec-pit
        (step-priority-macro-brain
         (mk-zvt-tanks 160 110
                       (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'roach-warren 1 'baneling-nest 1
                               'hydralisk-den 1 'extractor 6)
                       (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'roach-warren 1 'baneling-nest 1
                               'hydralisk-den 1 'extractor 6)
                       base-u
                       (hasheq 'townhall 3 'larva 8)))]
       [dec-hive-esc
        (step-priority-macro-brain
         (mk-zvt-tanks 250 80
                       (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'roach-warren 1 'baneling-nest 1
                               'hydralisk-den 1 'infestation-pit 1 'extractor 6)
                       (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'roach-warren 1 'baneling-nest 1
                               'hydralisk-den 1 'infestation-pit 1 'extractor 6)
                       base-u
                       (hasheq 'townhall 3 'larva 8)))]
       [dec-spire
        (step-priority-macro-brain
         (mk-zvt-tanks 250 220
                       (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'roach-warren 1 'baneling-nest 1
                               'hydralisk-den 1 'infestation-pit 1 'extractor 6)
                       (hasheq 'hatchery 2 'lair 1 'hive 1 'spawning-pool 1 'roach-warren 1 'baneling-nest 1
                               'hydralisk-den 1 'infestation-pit 1 'extractor 6)
                       base-u
                       (hasheq 'townhall 3 'larva 8)))]
       [dec-gspire-esc
        (step-priority-macro-brain
         (mk-zvt-tanks 200 80
                       (hasheq 'hatchery 2 'hive 1 'spawning-pool 1 'roach-warren 1 'baneling-nest 1
                               'hydralisk-den 1 'infestation-pit 1 'spire 1 'extractor 6)
                       (hasheq 'hatchery 2 'hive 1 'spawning-pool 1 'roach-warren 1 'baneling-nest 1
                               'hydralisk-den 1 'infestation-pit 1 'spire 1 'extractor 6)
                       (hash-set base-u 'viper 4)
                       (hasheq 'townhall 3 'larva 8 'spire 1)))]
       [dec-viper-esc
        (step-priority-macro-brain
         (mk-zvt-tanks 200 80
                       (hasheq 'hatchery 2 'hive 1 'spawning-pool 1 'roach-warren 1 'baneling-nest 1
                               'hydralisk-den 1 'infestation-pit 1 'spire 1 'extractor 6)
                       (hasheq 'hatchery 2 'hive 1 'spawning-pool 1 'roach-warren 1 'baneling-nest 1
                               'hydralisk-den 1 'infestation-pit 1 'spire 1 'extractor 6)
                       base-u
                       (hasheq 'townhall 3 'larva 8 'spire 1)))]
       [dec-bl
        (step-priority-macro-brain
         (mk-zvt-tanks 250 200
                       (hasheq 'hatchery 2 'hive 1 'spawning-pool 1 'roach-warren 1 'baneling-nest 1
                               'hydralisk-den 1 'infestation-pit 1 'greater-spire 1 'extractor 6)
                       (hasheq 'hatchery 2 'hive 1 'spawning-pool 1 'roach-warren 1 'baneling-nest 1
                               'hydralisk-den 1 'infestation-pit 1 'greater-spire 1 'extractor 6)
                       (hash-set (hash-set base-u 'corruptor 4) 'viper 4)
                       (hasheq 'townhall 3 'larva 8)))])
  (check! (and (memq 'infestation-pit (macro-brain-decision-scheduled-ids dec-pit))
               (>= (decision-cand-u dec-pit 'infestation-pit) 880.0))
          (format "4a1. ZvT vs 6 Tanks schedules infestation-pit@>=880 over Spire/Hydra/Bane (sched=~s u=~a)"
                  (macro-brain-decision-scheduled-ids dec-pit)
                  (decision-cand-u dec-pit 'infestation-pit)))
  (check! (and (eq? (macro-brain-decision-saving-for dec-hive-esc) 'hive)
               (>= (decision-cand-u dec-hive-esc 'hive) 880.0)
               (not (memq 'hydralisk (macro-brain-decision-scheduled-ids dec-hive-esc))))
          (format "4a2. ZvT vs 6 Tanks at 80G escrows hive@>=880 without Hydra gas drain (saving=~s sched=~s u=~a)"
                  (macro-brain-decision-saving-for dec-hive-esc)
                  (macro-brain-decision-scheduled-ids dec-hive-esc)
                  (decision-cand-u dec-hive-esc 'hive)))
  (check! (and (memq 'spire (macro-brain-decision-scheduled-ids dec-spire))
               (>= (decision-cand-u dec-spire 'spire) 870.0))
          (format "4a3. ZvT vs 6 Tanks schedules spire@>=870 above Hydra/Bane (sched=~s u=~a)"
                  (macro-brain-decision-scheduled-ids dec-spire)
                  (decision-cand-u dec-spire 'spire)))
  (check! (and (eq? (macro-brain-decision-saving-for dec-gspire-esc) 'greater-spire)
               (>= (decision-cand-u dec-gspire-esc 'greater-spire) 890.0)
               (not (memq 'hydralisk (macro-brain-decision-scheduled-ids dec-gspire-esc))))
          (format "4a4. ZvT vs 6 Tanks at 80G escrows greater-spire@>=890 above Hydra (saving=~s sched=~s u=~a)"
                  (macro-brain-decision-saving-for dec-gspire-esc)
                  (macro-brain-decision-scheduled-ids dec-gspire-esc)
                  (decision-cand-u dec-gspire-esc 'greater-spire)))
  (check! (and (eq? (macro-brain-decision-saving-for dec-viper-esc) 'viper)
               (>= (decision-cand-u dec-viper-esc 'viper) 910.0)
               (not (memq 'hydralisk (macro-brain-decision-scheduled-ids dec-viper-esc))))
          (format "4a5. ZvT vs 6 Tanks at 80G escrows viper@>=910 above Hydra/Bane (saving=~s sched=~s u=~a)"
                  (macro-brain-decision-saving-for dec-viper-esc)
                  (macro-brain-decision-scheduled-ids dec-viper-esc)
                  (decision-cand-u dec-viper-esc 'viper)))
  (check! (and (memq 'brood-lord (macro-brain-decision-scheduled-ids dec-bl))
               (>= (decision-cand-u dec-bl 'brood-lord) 915.0))
          (format "4a6. ZvT vs 6 Tanks schedules brood-lord@>=915 once GreaterSpire+Corruptors ready (sched=~s u=~a)"
                  (macro-brain-decision-scheduled-ids dec-bl)
                  (decision-cand-u dec-bl 'brood-lord))))

;; ---------------------------------------------------------------------------
;; 5. #3249 Item 4: ZvZ Zero-Air-Combat Spire Escrow Suppression
;; ---------------------------------------------------------------------------
(reset-macro-escrow-tracker!)
(let* ([mk-zvz-ground
        (lambda (raa? eu-ht eb-ht)
          (make-macro-world-state
           #:race 'Zerg #:enemy-race 'Zerg #:frame 7688
           #:minerals 65 #:gas 170 #:supply-used 80 #:supply-cap 100 #:supply-left 20 #:pending-supply 0
           #:workers 42 #:active-bases 3 #:mineral-harvesters 30 #:gas-harvesters 12
           #:army-supply 38 #:enemy-threat-supply 0 #:under-attack? #f #:requires-anti-air? raa?
           #:ready-building-counts (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'roach-warren 1
                                           'baneling-nest 1 'hydralisk-den 1 'lurker-den 1
                                           'evolution-chamber 1 'extractor 4)
           #:total-building-counts (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'roach-warren 1
                                           'baneling-nest 1 'hydralisk-den 1 'lurker-den 1
                                           'evolution-chamber 1 'extractor 4)
           #:unit-counts (hasheq 'drone 42 'overlord 12 'queen 3 'roach 14 'ravager 2 'hydralisk 4)
           #:enemy-unit-counts eu-ht
           #:enemy-building-counts eb-ht
           #:open-facility-slots (hasheq 'townhall 3 'larva 6)))]
       [dec-zvz-noair
        (step-priority-macro-brain
         (mk-zvz-ground #f
                        (hasheq 'queen 11 'overlord 10 'overseer 2)
                        (hasheq 'hatchery 4 'spawning-pool 1 'lair 1)))]
       [dec-zvz-overseer-raa
        (step-priority-macro-brain
         (mk-zvz-ground #t
                        (hasheq 'queen 11 'overlord 10 'overseer 2 'overseer-siege-mode 1)
                        (hasheq 'hatchery 4 'spawning-pool 1 'lair 1)))]
       [dec-zvz-mutas
        (step-priority-macro-brain
         (make-macro-world-state
          #:race 'Zerg #:enemy-race 'Zerg #:frame 8200
          #:minerals 220 #:gas 210 #:supply-used 90 #:supply-cap 116 #:supply-left 26 #:pending-supply 0
          #:workers 46 #:active-bases 3 #:mineral-harvesters 34 #:gas-harvesters 12
          #:army-supply 44 #:enemy-threat-supply 12 #:under-attack? #f #:requires-anti-air? #t
          #:ready-building-counts (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'roach-warren 1
                                          'hydralisk-den 1 'extractor 4)
          #:total-building-counts (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'roach-warren 1
                                          'hydralisk-den 1 'extractor 4)
          #:unit-counts (hasheq 'drone 46 'overlord 12 'queen 4 'roach 12 'hydralisk 8)
          #:enemy-unit-counts (hasheq 'mutalisk 6 'zergling 10 'overseer 1)
          #:enemy-building-counts (hasheq 'hatchery 3 'spawning-pool 1 'lair 1 'spire 1)
          #:open-facility-slots (hasheq 'townhall 3 'larva 6)))])
  (check! (and (not (eq? (macro-brain-decision-saving-for dec-zvz-noair) 'spire))
               (not (memq 'spire (macro-brain-decision-scheduled-ids dec-zvz-noair))))
          (format "5a. ZvZ vs 0 air combat (Queen+Overlord+Overseer) never escrows spire (saving=~s sched=~s)"
                  (macro-brain-decision-saving-for dec-zvz-noair)
                  (macro-brain-decision-scheduled-ids dec-zvz-noair)))
  (check! (and (not (eq? (macro-brain-decision-saving-for dec-zvz-overseer-raa) 'spire))
               (not (memq 'spire (macro-brain-decision-scheduled-ids dec-zvz-overseer-raa))))
          (format "5b. ZvZ with req-aa=#t but Overseer/Overlord-only never escrows spire (saving=~s sched=~s)"
                  (macro-brain-decision-saving-for dec-zvz-overseer-raa)
                  (macro-brain-decision-scheduled-ids dec-zvz-overseer-raa)))
  (check! (or (memq 'spire (macro-brain-decision-scheduled-ids dec-zvz-mutas))
              (eq? (macro-brain-decision-saving-for dec-zvz-mutas) 'spire))
          (format "5c. Control: ZvZ vs real Mutalisks + enemy Spire still builds spire (saving=~s sched=~s)"
                  (macro-brain-decision-saving-for dec-zvz-mutas)
                  (macro-brain-decision-scheduled-ids dec-zvz-mutas))))

;; ---------------------------------------------------------------------------
;; 6. #3257 Polish: L20-P0-2 #13 Parity, 1-OC TvP/TvR 3:50 Scan & 2-Base Queen Cap
;; ---------------------------------------------------------------------------

;; 6a. L20-P0-2 #13 parity: 0 Ravagers / 0 Banelings / 0 Hydras at 85G lets initial
;;     Baneling/Ravager morphs happen before locking Hive escrow (while >=2 Rav/Bane locks Hive@885).
(reset-macro-escrow-tracker!)
(let ([dec-l20-13
       (step-priority-macro-brain
        (make-macro-world-state
         #:race 'Zerg #:enemy-race 'Terran #:frame 12800
         #:minerals 180 #:gas 85 #:supply-used 118 #:supply-cap 152 #:workers 60 #:active-bases 4
         #:mineral-harvesters 46 #:gas-harvesters 14
         #:army-supply 58 #:enemy-threat-supply 32 #:under-attack? #f
         #:ready-building-counts (hasheq 'hatchery 3 'lair 1 'spawning-pool 1 'roach-warren 1
                                         'baneling-nest 1 'infestation-pit 1 'extractor 7)
         #:total-building-counts (hasheq 'hatchery 3 'lair 1 'spawning-pool 1 'roach-warren 1
                                         'baneling-nest 1 'infestation-pit 1 'extractor 7)
         #:unit-counts (hasheq 'drone 60 'queen 5 'roach 6 'zergling 24 'overlord 18)
         #:enemy-unit-counts (hasheq 'siege-tank 6 'marine 20 'medivac 2)
         #:open-facility-slots (hasheq 'townhall 4 'larva 8)))])
  (check! (or (not (not (memq 'ravager (macro-brain-decision-scheduled-ids dec-l20-13))))
              (not (not (memq 'baneling (macro-brain-decision-scheduled-ids dec-l20-13)))))
          (format "6a. ZvT vs 6 Tanks with 0 Ravager/Baneling/Hydra morphs initial Ravager/Baneling (sched=~s)"
                  (macro-brain-decision-scheduled-ids dec-l20-13))))

;; 6b. #3256 #1: 1-OC TvP/TvR holds Scan reserve from 3:50 (5152f); 1 Turret or cloak-seen 2 Turrets
;;     keeps Scan reserve, while Raven clears it cleanly.
(let* ([oc1 (macro-oc-info 101 30.0 30.0 55.0)]
       [oc2 (macro-oc-info 102 56.0 30.0 60.0)]
       [th1 (list (macro-th-info 101 'orbital-command 30.0 30.0 #t #f))]
       [th2 (list (macro-th-info 101 'orbital-command 30.0 30.0 #t #f)
                  (macro-th-info 102 'orbital-command 56.0 30.0 #t #f))]
       [rax (macro-self-unit-info 'barracks 21 38.0 34.0 8.0 #t #f #t)]
       [t1  (macro-self-unit-info 'missile-turret 23 32.0 32.0 8.0 #t #f #t)]
       [t2  (macro-self-unit-info 'missile-turret 23 56.0 32.0 8.0 #t #f #t)]
       [rvn (macro-self-unit-info 'raven 56 36.0 32.0 8.0 #f #f #t)]
       [p-1oc-5152
        (evaluate-terran-mule-policy
         #:latch (make-macro-policy-latch) #:loop 5152 #:ready-ocs (list oc1)
         #:self-units (list rax) #:enemy-units '() #:townhalls th1 #:worker-count 20
         #:known-enemy-race 'Random)]
       [p-1turret-dt
        (evaluate-terran-mule-policy
         #:latch (make-macro-policy-latch) #:loop 6100 #:ready-ocs (list oc1 oc2)
         #:self-units (list rax t1) #:enemy-units '() #:townhalls th2 #:worker-count 36
         #:known-enemy-race 'Protoss #:cloak-threat-known? #t)]
       [p-2turret-cloak
        (evaluate-terran-mule-policy
         #:latch (make-macro-policy-latch) #:loop 6100 #:ready-ocs (list oc1 oc2)
         #:self-units (list rax t1 t2) #:enemy-units '() #:townhalls th2 #:worker-count 36
         #:known-enemy-race 'Protoss #:cloak-threat-known? #t)]
       [p-raven-cloak
        (evaluate-terran-mule-policy
         #:latch (make-macro-policy-latch) #:loop 6100 #:ready-ocs (list oc1 oc2)
         #:self-units (list rax rvn) #:enemy-units '() #:townhalls th2 #:worker-count 36
         #:known-enemy-race 'Protoss #:cloak-threat-known? #t)])
  (check! (and (equal? (terran-mule-policy-result-proactive-scan-oc-tags p-1oc-5152) '(101))
               (not (terran-oc-mule-allowed? p-1oc-5152 101 55.0)))
          (format "6b1. 1-OC TvR at 5152f (3:50) holds proactive anti-DT Scan reserve (tags=~s)"
                  (terran-mule-policy-result-proactive-scan-oc-tags p-1oc-5152)))
  (check! (and (= (length (terran-mule-policy-result-proactive-scan-oc-tags p-1turret-dt)) 2)
               (= (length (terran-mule-policy-result-proactive-scan-oc-tags p-2turret-cloak)) 2)
               (null? (terran-mule-policy-result-proactive-scan-oc-tags p-raven-cloak)))
          (format "6b2. Cloak-seen keeps Scan reserve with 1-2 Turrets and clears on Raven (t1=~s t2=~s rvn=~s)"
                  (terran-mule-policy-result-proactive-scan-oc-tags p-1turret-dt)
                  (terran-mule-policy-result-proactive-scan-oc-tags p-2turret-cloak)
                  (terran-mule-policy-result-proactive-scan-oc-tags p-raven-cloak))))

;; 6c. #3256 #4: On <=2 Hatcheries with >=5 Queens and HydraDen started, Queen #6+ yields to 3rd Hatch!
(reset-macro-escrow-tracker!)
(let* ([dec-q5-gas-esc
        (step-priority-macro-brain
         (make-macro-world-state
          #:race 'Zerg #:enemy-race 'Terran #:frame 6048
          #:minerals 220 #:gas 40 #:supply-used 68 #:supply-cap 86 #:supply-left 18 #:pending-supply 0
          #:workers 38 #:active-bases 2 #:mineral-harvesters 32 #:gas-harvesters 6
          #:army-supply 26 #:enemy-threat-supply 6 #:under-attack? #f #:requires-anti-air? #t
          #:ready-building-counts (hasheq 'hatchery 1 'lair 1 'spawning-pool 1 'hydralisk-den 1
                                          'spore-crawler 2 'extractor 3)
          #:total-building-counts (hasheq 'hatchery 1 'lair 1 'spawning-pool 1 'hydralisk-den 1
                                          'spore-crawler 2 'extractor 3)
          #:unit-counts (hasheq 'drone 38 'overlord 9 'overseer 2 'queen 5 'zergling 8 'hydralisk 8)
          #:enemy-unit-counts (hasheq 'banshee 2 'marine 6)
          #:enemy-building-counts (hasheq 'starport 2 'starport-techlab 2)
          #:open-facility-slots (hasheq 'townhall 2 'larva 4)))]
       [dec-q5-hatch3
        (step-priority-macro-brain
         (make-macro-world-state
          #:race 'Zerg #:enemy-race 'Terran #:frame 6048
          #:minerals 220 #:gas 60 #:supply-used 72 #:supply-cap 94 #:supply-left 22 #:pending-supply 0
          #:workers 38 #:active-bases 2 #:mineral-harvesters 32 #:gas-harvesters 6
          #:army-supply 34 #:enemy-threat-supply 6 #:under-attack? #f #:requires-anti-air? #t
          #:ready-building-counts (hasheq 'hatchery 1 'lair 1 'spawning-pool 1 'hydralisk-den 1
                                          'spore-crawler 2 'extractor 3)
          #:total-building-counts (hasheq 'hatchery 1 'lair 1 'spawning-pool 1 'hydralisk-den 1
                                          'spore-crawler 2 'extractor 3)
          #:unit-counts (hasheq 'drone 38 'overlord 10 'overseer 2 'queen 5 'zergling 8 'hydralisk 12)
          #:enemy-unit-counts (hasheq 'banshee 2 'marine 6)
          #:enemy-building-counts (hasheq 'starport 2 'starport-techlab 2)
          #:open-facility-slots (hasheq 'townhall 2 'larva 4)))])
  (check! (and (not (memq 'queen (macro-brain-decision-scheduled-ids dec-q5-gas-esc)))
               (< (decision-cand-u dec-q5-gas-esc 'queen) (decision-cand-u dec-q5-gas-esc 'hatchery)))
          (format "6c1. 2-base Zerg w/ 5 Queens + HydraDen blocks Queen #6+ mineral drain even during Hydra gas escrow (sched=~s u_q=~a u_h=~a)"
                  (macro-brain-decision-scheduled-ids dec-q5-gas-esc)
                  (decision-cand-u dec-q5-gas-esc 'queen)
                  (decision-cand-u dec-q5-gas-esc 'hatchery)))
  (check! (and (eq? (macro-brain-decision-saving-for dec-q5-hatch3) 'hatchery)
               (not (memq 'queen (macro-brain-decision-scheduled-ids dec-q5-hatch3)))
               (< (decision-cand-u dec-q5-hatch3 'queen) (decision-cand-u dec-q5-hatch3 'hatchery)))
          (format "6c2. 2-base Zerg w/ 5 Queens + HydraDen escrows 3rd Hatchery ahead of Queen #6+ (saving=~s sched=~s u_q=~a u_h=~a)"
                  (macro-brain-decision-saving-for dec-q5-hatch3)
                  (macro-brain-decision-scheduled-ids dec-q5-hatch3)
                  (decision-cand-u dec-q5-hatch3 'queen)
                  (decision-cand-u dec-q5-hatch3 'hatchery))))

(printf "=== Loop 92 Macro Brain Tests: ~a/~a passed (~a failed) ===\n"
        pass-cnt (+ pass-cnt fail-cnt) fail-cnt)
(when (> fail-cnt 0) (exit 1))
