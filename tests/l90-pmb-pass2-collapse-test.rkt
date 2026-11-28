#lang racket/base

;; =============================================================================
;; Loop 90 Wave 2 Unit Tests: Single-Pass Brain Scoring & Pass-2 Deletion
;; (`tests/l90-pmb-pass2-collapse-test.rkt`)
;;
;; Verifies:
;;   1. Structural ratchet: zero `post-adjust-candidate` or `*-post?` defs in
;;      `lib/priority-macro-brain.rkt`, and strict boolean `blocking-allowed?`
;;      across every trace entry.
;;   2. Crisis defense (Zerg worker rush Spine escrow, Protoss 12-Pool Zealot
;;      wall, Terran early rush hold).
;;   3. Cloak & air detection (Terran Banshee, Protoss DT/Observer, Zerg DT/Spore).
;;   4. Siege & capital-air counters (ZvT anti-Tank Hive/Pit, PvP anti-Tempest
;;      Fleet Beacon + Void Ray cap, TvT core Siege Tank lock).
;;   5. Expansions (Protoss 3rd Nexus, Terran mined-out 3rd CC, Zerg natural
;;      Hatchery, zero-townhall emergency rebuild).
;;   6. Worker & supply preemption (tight supply preempt, worker saturation cap,
;;      Zerg gas-combat over Zergling).
;;   7. Tech transitions & upgrade gates (Terran Orbital priority, Protoss ground
;;      vs air upgrade priority, research-blocked Factory gas guard).
;; =============================================================================

(require racket/file
         racket/list
         racket/runtime-path
         racket/string
         "../lib/econ-ledger.rkt"
         "../lib/perception/frame-perception.rkt"
         "../lib/plan/macro-game-plan.rkt"
         "../lib/priority-macro-brain.rkt")

(define-runtime-path pmb-path "../lib/priority-macro-brain.rkt")

(define pass-count 0)
(define fail-count 0)

(define (check! ok? msg)
  (if ok?
      (set! pass-count (add1 pass-count))
      (begin
        (set! fail-count (add1 fail-count))
        (eprintf "FAIL: ~a\n" msg))))

(define (decision-trace dec)
  (define sched (macro-brain-decision-priority-schedule dec))
  (define cat-ht (priority-schedule-result-category-utilities sched))
  (if (hash? cat-ht) (hash-ref cat-ht 'decision-trace '()) '()))

(define (cand-entry dec sym)
  (findf (lambda (e) (eq? (priority-decision-entry-id e) sym))
         (decision-trace dec)))

(define (cand-u dec sym)
  (define hit (cand-entry dec sym))
  (if hit (priority-decision-entry-utility-score hit) -1.0))

(define (cand-blk? dec sym)
  (define hit (cand-entry dec sym))
  (and hit (eq? (priority-decision-entry-blocking-allowed? hit) #t)))

(define (all-trace-blk-strict-bool? dec)
  (andmap (lambda (e)
            (boolean? (priority-decision-entry-blocking-allowed? e)))
          (decision-trace dec)))

;; =============================================================================
;; Group 1: Structural Invariants (Zero Pass-2 / *-post? & Strict Bool blk?)
;; =============================================================================

(define pmb-lines (file->lines pmb-path))
(define (strip-line-comment s)
  (define idx (for/first ([ch (in-string s)]
                          [i (in-naturals)]
                          #:when (char=? ch #\;))
                i))
  (if idx (substring s 0 idx) s))

(define post-def-hits
  (for/list ([ln (in-list pmb-lines)]
             [lineno (in-naturals 1)]
             #:when (let ([code (strip-line-comment ln)])
                      (or (regexp-match? #px"\\(\\s*define\\s+\\(?\\s*post-adjust-candidate(?:\\s|\\)|$)" code)
                          (regexp-match? #px"\\(\\s*define\\s+\\(?\\s*[A-Za-z0-9_-]+-post\\?(?:\\s|\\)|$)" code))))
    (cons lineno ln)))

(check! (null? post-def-hits)
        (format "1a. lib/priority-macro-brain.rkt MUST have 0 post-adjust-candidate / *-post? defs: found ~s"
                post-def-hits))
(check! (< (length pmb-lines) 18000)
        (format "1b. lib/priority-macro-brain.rkt LOC ratchet (< 18000): got ~a"
                (length pmb-lines)))

;; =============================================================================
;; Group 2: Crisis Defense (Zerg / Protoss / Terran)
;; =============================================================================

;; 2a. Zerg worker rush at 6 Lings @ 65M: Spine Crawler (760) escrows with strict #t blk?,
;;     blocking extra Zergling so Spine #1 gets funded immediately.
(reset-macro-escrow-tracker!)
(define d-z-wr-spine
  (step-priority-macro-brain
   (make-macro-world-state
    #:race 'Zerg #:enemy-race 'Protoss #:frame 1830
    #:minerals 65 #:gas 0 #:supply-used 15 #:supply-cap 22 #:supply-left 7 #:pending-supply 0
    #:workers 12 #:active-bases 1 #:mineral-harvesters 5 #:gas-harvesters 0
    #:army-supply 3 #:enemy-threat-supply 15 #:under-attack? #t
    #:ready-building-counts (hasheq 'hatchery 1 'spawning-pool 1)
    #:total-building-counts (hasheq 'hatchery 1 'spawning-pool 1)
    #:unit-counts (hasheq 'drone 12 'zergling 6 'overlord 2)
    #:enemy-unit-counts (hasheq 'probe 15)
    #:open-facility-slots (hasheq 'larva 2 'townhall 1))))
(check! (and (all-trace-blk-strict-bool? d-z-wr-spine)
             (cand-blk? d-z-wr-spine 'spine-crawler)
             (>= (cand-u d-z-wr-spine 'spine-crawler) 760.0)
             (eq? (macro-brain-decision-saving-for d-z-wr-spine) 'spine-crawler)
             (not (memq 'zergling (macro-brain-decision-scheduled-ids d-z-wr-spine))))
        (format "2a. Zerg worker-rush Spine#1 escrow failed: sched=~s sav=~a u_sp=~a blk_sp=~a"
                (macro-brain-decision-scheduled-ids d-z-wr-spine)
                (macro-brain-decision-saving-for d-z-wr-spine)
                (cand-u d-z-wr-spine 'spine-crawler)
                (cand-blk? d-z-wr-spine 'spine-crawler)))

;; 2b. Protoss 12-Pool Ling rush @ 110M, 1 GW ready, 0 Zealots: train Zealot, suppress Nexus/Assim.
(reset-macro-escrow-tracker!)
(define d-p-12pool
  (step-priority-macro-brain
   (make-macro-world-state
    #:race 'Protoss #:enemy-race 'Zerg #:frame 2100
    #:minerals 110 #:gas 0 #:supply-used 18 #:supply-cap 23 #:supply-left 5 #:pending-supply 0
    #:workers 18 #:active-bases 1 #:mineral-harvesters 18 #:gas-harvesters 0
    #:army-supply 0 #:enemy-threat-supply 8 #:under-attack? #t
    #:ready-building-counts (hasheq 'nexus 1 'pylon 1 'gateway 1)
    #:total-building-counts (hasheq 'nexus 1 'pylon 1 'gateway 1)
    #:unit-counts (hasheq 'probe 18)
    #:enemy-unit-counts (hasheq 'zergling 8)
    #:open-facility-slots (hasheq 'townhall 1 'gateway 1))))
(check! (and (all-trace-blk-strict-bool? d-p-12pool)
             (not (not (memq 'zealot (macro-brain-decision-scheduled-ids d-p-12pool))))
             (not (memq 'nexus (macro-brain-decision-scheduled-ids d-p-12pool)))
             (not (memq 'assimilator (macro-brain-decision-scheduled-ids d-p-12pool))))
        (format "2b. Protoss 12-Pool MUST train Zealot and suppress Nexus/Assim: sched=~s sav=~a"
                (macro-brain-decision-scheduled-ids d-p-12pool)
                (macro-brain-decision-saving-for d-p-12pool)))

;; 2c. Terran early ground rush @ 110M, 1 Rax ready, 1 Marine vs 6 Zealots/Marauders: train Marine/Bunker, suppress CC/EBay.
(reset-macro-escrow-tracker!)
(define d-t-early-rush
  (step-priority-macro-brain
   (make-macro-world-state
    #:race 'Terran #:enemy-race 'Terran #:frame 2600
    #:minerals 110 #:gas 50 #:supply-used 18 #:supply-cap 23 #:supply-left 5 #:pending-supply 0
    #:workers 17 #:active-bases 1 #:mineral-harvesters 14 #:gas-harvesters 3
    #:army-supply 1 #:enemy-threat-supply 6 #:under-attack? #t
    #:ready-building-counts (hasheq 'command-center 1 'supply-depot 1 'barracks 1 'refinery 1)
    #:total-building-counts (hasheq 'command-center 1 'supply-depot 1 'barracks 1 'refinery 1)
    #:unit-counts (hasheq 'scv 17 'marine 1)
    #:enemy-unit-counts (hasheq 'marauder 3)
    #:open-facility-slots (hasheq 'townhall 1 'barracks 1))))
(check! (and (all-trace-blk-strict-bool? d-t-early-rush)
             (not (not (or (memq 'marine (macro-brain-decision-scheduled-ids d-t-early-rush))
                           (memq 'bunker (macro-brain-decision-scheduled-ids d-t-early-rush)))))
             (not (memq 'command-center (macro-brain-decision-scheduled-ids d-t-early-rush)))
             (not (memq 'engineering-bay (macro-brain-decision-scheduled-ids d-t-early-rush))))
        (format "2c. Terran proxy Marauder rush MUST prioritize Marine/Bunker and suppress CC/EBay: sched=~s"
                (macro-brain-decision-scheduled-ids d-t-early-rush)))

;; =============================================================================
;; Group 3: Cloak & Air Detection (Terran / Protoss / Zerg)
;; =============================================================================

;; 3a. Terran vs enemy Banshee @ 160M/100G, 0 EBay: Engineering Bay prioritized for Turret/detection.
(reset-macro-escrow-tracker!)
(define d-t-cloak-det
  (step-priority-macro-brain
   (make-macro-world-state
    #:race 'Terran #:enemy-race 'Terran #:frame 6000
    #:minerals 160 #:gas 100 #:supply-used 42 #:supply-cap 54 #:supply-left 12 #:pending-supply 0
    #:workers 32 #:active-bases 2 #:mineral-harvesters 26 #:gas-harvesters 6
    #:army-supply 10 #:enemy-threat-supply 6 #:under-attack? #t
    #:requires-detection? #t #:requires-anti-air? #t
    #:ready-building-counts (hasheq 'command-center 2 'orbital-command 1 'supply-depot 4 'barracks 2 'factory 1 'refinery 2)
    #:total-building-counts (hasheq 'command-center 2 'orbital-command 1 'supply-depot 4 'barracks 2 'factory 1 'refinery 2)
    #:unit-counts (hasheq 'scv 32 'marine 8 'siege-tank 1)
    #:enemy-unit-counts (hasheq 'banshee 2)
    #:open-facility-slots (hasheq 'townhall 2 'barracks 2 'factory 1))))
(check! (and (all-trace-blk-strict-bool? d-t-cloak-det)
             (>= (cand-u d-t-cloak-det 'engineering-bay) 1000.0)
             (not (not (memq 'engineering-bay (macro-brain-decision-scheduled-ids d-t-cloak-det)))))
        (format "3a. Terran vs Banshee MUST immediately schedule EngineeringBay (>=1000): sched=~s u_ebay=~a"
                (macro-brain-decision-scheduled-ids d-t-cloak-det)
                (cand-u d-t-cloak-det 'engineering-bay)))

;; 3b. Protoss vs Dark Templar @ 160M/100G, Robo ready, 0 Observer: Observer scheduled immediately.
(reset-macro-escrow-tracker!)
(define d-p-dt-obs
  (step-priority-macro-brain
   (make-macro-world-state
    #:race 'Protoss #:enemy-race 'Protoss #:frame 6200
    #:minerals 160 #:gas 100 #:supply-used 46 #:supply-cap 54 #:supply-left 8 #:pending-supply 0
    #:workers 34 #:active-bases 2 #:mineral-harvesters 28 #:gas-harvesters 6
    #:army-supply 12 #:enemy-threat-supply 6 #:under-attack? #t
    #:requires-detection? #t
    #:ready-building-counts (hasheq 'nexus 2 'pylon 5 'gateway 3 'cybernetics-core 1 'robotics-facility 1 'assimilator 2)
    #:total-building-counts (hasheq 'nexus 2 'pylon 5 'gateway 3 'cybernetics-core 1 'robotics-facility 1 'assimilator 2)
    #:unit-counts (hasheq 'probe 34 'stalker 6)
    #:enemy-unit-counts (hasheq 'dark-templar 2)
    #:open-facility-slots (hasheq 'townhall 2 'gateway 3 'robotics-facility 1))))
(check! (and (all-trace-blk-strict-bool? d-p-dt-obs)
             (>= (cand-u d-p-dt-obs 'observer) 1000.0)
             (not (not (memq 'observer (macro-brain-decision-scheduled-ids d-p-dt-obs)))))
        (format "3b. Protoss vs Dark Templar MUST immediately schedule Observer (>=1000): sched=~s u_obs=~a"
                (macro-brain-decision-scheduled-ids d-p-dt-obs)
                (cand-u d-p-dt-obs 'observer)))

;; 3c. Zerg vs Dark Templar @ 235M/100G, Pool ready, 0 Spore: Lair + Spore Crawler both scheduled!
(reset-macro-escrow-tracker!)
(define d-z-dt-spore
  (step-priority-macro-brain
   (make-macro-world-state
    #:race 'Zerg #:enemy-race 'Protoss #:frame 6000
    #:minerals 235 #:gas 100 #:supply-used 46 #:supply-cap 58 #:supply-left 12 #:pending-supply 0
    #:workers 34 #:active-bases 2 #:mineral-harvesters 28 #:gas-harvesters 6
    #:army-supply 12 #:enemy-threat-supply 6 #:under-attack? #t
    #:requires-detection? #t
    #:ready-building-counts (hasheq 'hatchery 2 'spawning-pool 1 'roach-warren 1 'extractor 2)
    #:total-building-counts (hasheq 'hatchery 2 'spawning-pool 1 'roach-warren 1 'extractor 2)
    #:unit-counts (hasheq 'drone 34 'queen 2 'roach 4 'zergling 4 'overlord 6)
    #:enemy-unit-counts (hasheq 'dark-templar 2)
    #:open-facility-slots (hasheq 'larva 4 'townhall 2))))
(check! (and (all-trace-blk-strict-bool? d-z-dt-spore)
             (>= (cand-u d-z-dt-spore 'lair) 1200.0)
             (>= (cand-u d-z-dt-spore 'spore-crawler) 1100.0)
             (not (not (memq 'lair (macro-brain-decision-scheduled-ids d-z-dt-spore))))
             (not (not (memq 'spore-crawler (macro-brain-decision-scheduled-ids d-z-dt-spore)))))
        (format "3c. Zerg vs Dark Templar @ 235M/100G MUST schedule Lair(>=1200) & SporeCrawler(>=1100): sched=~s u_lair=~a u_spore=~a"
                (macro-brain-decision-scheduled-ids d-z-dt-spore)
                (cand-u d-z-dt-spore 'lair)
                (cand-u d-z-dt-spore 'spore-crawler)))

;; =============================================================================
;; Group 4: Siege & Capital-Air Counters (ZvT / PvP / TvT)
;; =============================================================================

;; 4a. ZvT vs enemy Siege Tanks @ 250M/200G, 3 bases, 42 army, Lair+Evo+Spire ready, 0 Infestation Pit:
;;     Infestation Pit unlocked (not suppressed by zerg-defer-pit-dropper-for-army?) and scheduled!
(reset-macro-escrow-tracker!)
(define d-z-antitank-pit
  (step-priority-macro-brain
   (make-macro-world-state
    #:race 'Zerg #:enemy-race 'Terran #:frame 11500
    #:minerals 250 #:gas 200 #:supply-used 100 #:supply-cap 116 #:supply-left 16 #:pending-supply 0
    #:workers 58 #:active-bases 3 #:mineral-harvesters 44 #:gas-harvesters 14
    #:army-supply 42 #:enemy-threat-supply 0 #:under-attack? #f
    #:ready-building-counts (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'evolution-chamber 1 'roach-warren 1 'hydralisk-den 1 'spire 1 'extractor 5)
    #:total-building-counts (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'evolution-chamber 1 'roach-warren 1 'hydralisk-den 1 'spire 1 'extractor 5)
    #:unit-counts (hasheq 'drone 58 'queen 4 'roach 10 'hydralisk 8 'zergling 12 'overlord 12)
    #:enemy-unit-counts (hasheq 'siege-tank-sieged 4 'marine 20 'medivac 2)
    #:open-facility-slots (hasheq 'larva 6 'townhall 3))))
(check! (and (all-trace-blk-strict-bool? d-z-antitank-pit)
             (>= (cand-u d-z-antitank-pit 'infestation-pit) 600.0)
             (cand-blk? d-z-antitank-pit 'infestation-pit)
             (not (not (memq 'infestation-pit (macro-brain-decision-scheduled-ids d-z-antitank-pit)))))
        (format "4a. ZvT vs 4 Siege Tanks @ 42 army MUST unlock & schedule InfestationPit: sched=~s u_pit=~a blk=~a"
                (macro-brain-decision-scheduled-ids d-z-antitank-pit)
                (cand-u d-z-antitank-pit 'infestation-pit)
                (cand-blk? d-z-antitank-pit 'infestation-pit)))

;; 4b. PvP vs enemy Tempests @ 350M/250G, Stargate ready, 2 Void Rays, 0 Fleet Beacon:
;;     Fleet Beacon prioritized and Void Ray capped (NOT scheduled over Fleet Beacon).
(reset-macro-escrow-tracker!)
(define d-p-antitempest
  (step-priority-macro-brain
   (make-macro-world-state
    #:race 'Protoss #:enemy-race 'Protoss #:frame 12500
    #:minerals 350 #:gas 250 #:supply-used 110 #:supply-cap 130 #:supply-left 20 #:pending-supply 0
    #:workers 58 #:active-bases 3 #:mineral-harvesters 40 #:gas-harvesters 18
    #:army-supply 52 #:enemy-threat-supply 0 #:under-attack? #f
    #:requires-anti-air? #t
    #:ready-building-counts (hasheq 'nexus 3 'pylon 12 'gateway 6 'cybernetics-core 1 'twilight-council 1 'stargate 2 'assimilator 6)
    #:total-building-counts (hasheq 'nexus 3 'pylon 12 'gateway 6 'cybernetics-core 1 'twilight-council 1 'stargate 2 'assimilator 6)
    #:unit-counts (hasheq 'probe 58 'stalker 18 'void-ray 2 'immortal 2)
    #:enemy-unit-counts (hasheq 'tempest 4 'carrier 2)
    #:open-facility-slots (hasheq 'townhall 3 'gateway 6 'stargate 2))))
(check! (and (all-trace-blk-strict-bool? d-p-antitempest)
             (not (not (memq 'fleet-beacon (macro-brain-decision-scheduled-ids d-p-antitempest))))
             (not (memq 'void-ray (macro-brain-decision-scheduled-ids d-p-antitempest))))
        (format "4b. PvP vs Tempests with 2 VoidRays MUST schedule FleetBeacon and cap VoidRay: sched=~s u_fb=~a u_vr=~a"
                (macro-brain-decision-scheduled-ids d-p-antitempest)
                (cand-u d-p-antitempest 'fleet-beacon)
                (cand-u d-p-antitempest 'void-ray)))

;; 4c. TvT core Siege Tank priority @ 180M/140G, Factory+TechLab ready, 0 Tanks:
;;     Siege Tank scheduled immediately ahead of Widow Mine / Hellion.
(reset-macro-escrow-tracker!)
(define d-t-tvt-tank
  (step-priority-macro-brain
   (make-macro-world-state
    #:race 'Terran #:enemy-race 'Terran #:frame 5800
    #:minerals 180 #:gas 140 #:supply-used 46 #:supply-cap 62 #:supply-left 16 #:pending-supply 0
    #:workers 34 #:active-bases 2 #:mineral-harvesters 28 #:gas-harvesters 6
    #:army-supply 12 #:enemy-threat-supply 0 #:under-attack? #f
    #:ready-building-counts (hasheq 'command-center 2 'orbital-command 2 'supply-depot 5 'barracks 2 'factory 1 'factory-techlab 1 'refinery 2)
    #:total-building-counts (hasheq 'command-center 2 'orbital-command 2 'supply-depot 5 'barracks 2 'factory 1 'factory-techlab 1 'refinery 2)
    #:unit-counts (hasheq 'scv 34 'marine 10 'reaper 1)
    #:enemy-unit-counts (hasheq 'marine 10 'siege-tank 1)
    #:open-facility-slots (hasheq 'townhall 2 'barracks 2 'factory 1))))
(check! (and (all-trace-blk-strict-bool? d-t-tvt-tank)
             (not (not (memq 'siege-tank (macro-brain-decision-scheduled-ids d-t-tvt-tank))))
             (not (memq 'widow-mine (macro-brain-decision-scheduled-ids d-t-tvt-tank)))
             (not (memq 'hellion (macro-brain-decision-scheduled-ids d-t-tvt-tank))))
        (format "4c. TvT with ready Factory+TechLab and 0 Tanks MUST train SiegeTank (not WM/Hellion): sched=~s"
                (macro-brain-decision-scheduled-ids d-t-tvt-tank)))

;; =============================================================================
;; Group 5: Expansion Decisions (Protoss / Terran / Zerg / Zero-TH Rebuild)
;; =============================================================================

;; 5a. Protoss peaceful 2-base 3rd Nexus @ 420M/150G, 44 Probes, 2 Immortals, 0 threat.
(reset-macro-escrow-tracker!)
(define d-p-3rd-nex
  (step-priority-macro-brain
   (make-macro-world-state
    #:race 'Protoss #:enemy-race 'Zerg #:frame 7800
    #:minerals 420 #:gas 150 #:supply-used 68 #:supply-cap 86 #:supply-left 18 #:pending-supply 0
    #:workers 44 #:active-bases 2 #:mineral-harvesters 32 #:gas-harvesters 12
    #:army-supply 24 #:enemy-threat-supply 0 #:under-attack? #f
    #:ready-building-counts (hasheq 'nexus 2 'pylon 8 'gateway 4 'cybernetics-core 1 'robotics-facility 1 'assimilator 4)
    #:total-building-counts (hasheq 'nexus 2 'pylon 8 'gateway 4 'cybernetics-core 1 'robotics-facility 1 'assimilator 4)
    #:unit-counts (hasheq 'probe 44 'stalker 6 'zealot 2 'immortal 2)
    #:enemy-unit-counts (hasheq 'zergling 6 'queen 2)
    #:open-facility-slots (hasheq 'townhall 2 'gateway 4 'robotics-facility 1))))
(check! (and (all-trace-blk-strict-bool? d-p-3rd-nex)
             (>= (cand-u d-p-3rd-nex 'nexus) 595.0)
             (not (not (memq 'nexus (macro-brain-decision-scheduled-ids d-p-3rd-nex)))))
        (format "5a. Protoss peaceful 2b 44w @ 420M MUST schedule 3rd Nexus (>=595): sched=~s u_nex=~a"
                (macro-brain-decision-scheduled-ids d-p-3rd-nex)
                (cand-u d-p-3rd-nex 'nexus)))

;; 5b. Terran mined-out 2-base 3rd CC @ 420M/100G, 44 SCVs, depleting-bases=1, peaceful.
(reset-macro-escrow-tracker!)
(define d-t-3rd-cc
  (step-priority-macro-brain
   (make-macro-world-state
    #:race 'Terran #:enemy-race 'Zerg #:frame 9500
    #:minerals 420 #:gas 100 #:supply-used 74 #:supply-cap 94 #:supply-left 20 #:pending-supply 0
    #:workers 44 #:active-bases 2 #:mineral-harvesters 32 #:gas-harvesters 12
    #:depleting-bases 1
    #:army-supply 30 #:enemy-threat-supply 0 #:under-attack? #f
    #:ready-building-counts (hasheq 'orbital-command 2 'supply-depot 8 'barracks 3 'factory 1 'factory-techlab 1 'starport 1 'refinery 4)
    #:total-building-counts (hasheq 'orbital-command 2 'supply-depot 8 'barracks 3 'factory 1 'factory-techlab 1 'starport 1 'refinery 4)
    #:unit-counts (hasheq 'scv 44 'marine 18 'siege-tank 2 'medivac 2)
    #:enemy-unit-counts (hasheq 'roach 8 'zergling 12)
    #:open-facility-slots (hasheq 'townhall 2 'barracks 3 'factory 1 'starport 1))))
(check! (and (all-trace-blk-strict-bool? d-t-3rd-cc)
             (>= (cand-u d-t-3rd-cc 'command-center) 800.0)
             (not (not (memq 'command-center (macro-brain-decision-scheduled-ids d-t-3rd-cc)))))
        (format "5b. Terran depleting 2b 44w @ 420M MUST schedule 3rd CC (>=800): sched=~s u_cc=~a"
                (macro-brain-decision-scheduled-ids d-t-3rd-cc)
                (cand-u d-t-3rd-cc 'command-center)))

;; 5c. Zerg peaceful 1-base 16-Hatch @ 310M/0G, 16 Drones, 0 threat.
(reset-macro-escrow-tracker!)
(define d-z-nat-hatch
  (step-priority-macro-brain
   (make-macro-world-state
    #:race 'Zerg #:enemy-race 'Protoss #:frame 1200
    #:minerals 310 #:gas 0 #:supply-used 16 #:supply-cap 22 #:supply-left 6 #:pending-supply 0
    #:workers 16 #:active-bases 1 #:mineral-harvesters 16 #:gas-harvesters 0
    #:army-supply 0 #:enemy-threat-supply 0 #:under-attack? #f
    #:ready-building-counts (hasheq 'hatchery 1)
    #:total-building-counts (hasheq 'hatchery 1)
    #:unit-counts (hasheq 'drone 16 'overlord 2)
    #:enemy-unit-counts (hasheq)
    #:open-facility-slots (hasheq 'larva 2 'townhall 1))))
(check! (and (all-trace-blk-strict-bool? d-z-nat-hatch)
             (not (not (memq 'hatchery (macro-brain-decision-scheduled-ids d-z-nat-hatch)))))
        (format "5c. Zerg peaceful 16-Hatch @ 310M MUST schedule Hatchery: sched=~s"
                (macro-brain-decision-scheduled-ids d-z-nat-hatch)))

;; 5d. Zero-townhall emergency rebuild @ 420M/0G, 0 Nexus: Nexus gets u>=2500 & blk=#t & scheduled!
(reset-macro-escrow-tracker!)
(define d-p-zero-th
  (step-priority-macro-brain
   (make-macro-world-state
    #:race 'Protoss #:enemy-race 'Terran #:frame 7000
    #:minerals 420 #:gas 50 #:supply-used 24 #:supply-cap 40 #:supply-left 16 #:pending-supply 0
    #:workers 10 #:active-bases 0 #:mineral-harvesters 0 #:gas-harvesters 0
    #:army-supply 14 #:enemy-threat-supply 0 #:under-attack? #f
    #:ready-building-counts (hasheq 'pylon 4 'gateway 2)
    #:total-building-counts (hasheq 'pylon 4 'gateway 2)
    #:unit-counts (hasheq 'probe 10 'stalker 7)
    #:enemy-unit-counts (hasheq)
    #:open-facility-slots (hasheq 'gateway 2))))
(check! (and (all-trace-blk-strict-bool? d-p-zero-th)
             (>= (cand-u d-p-zero-th 'nexus) 2500.0)
             (cand-blk? d-p-zero-th 'nexus)
             (not (not (memq 'nexus (macro-brain-decision-scheduled-ids d-p-zero-th)))))
        (format "5d. Zero-townhall rebuild MUST give Nexus u>=2500, blk=#t & schedule: sched=~s u=~a blk=~a"
                (macro-brain-decision-scheduled-ids d-p-zero-th)
                (cand-u d-p-zero-th 'nexus)
                (cand-blk? d-p-zero-th 'nexus)))

;; =============================================================================
;; Group 6: Worker & Supply Preemption + Zerg Gas-Combat Tail
;; =============================================================================

;; 6a. Supply lockout preemption: Terran @ 23/23 (supply-left=0, pending=0), 120M -> Supply Depot >= 1350!
(reset-macro-escrow-tracker!)
(define d-t-sup-preempt
  (step-priority-macro-brain
   (make-macro-world-state
    #:race 'Terran #:enemy-race 'Protoss #:frame 3200
    #:minerals 120 #:gas 40 #:supply-used 23 #:supply-cap 23 #:supply-left 0 #:pending-supply 0
    #:workers 20 #:active-bases 1 #:mineral-harvesters 17 #:gas-harvesters 3
    #:army-supply 3 #:enemy-threat-supply 0 #:under-attack? #f
    #:ready-building-counts (hasheq 'command-center 1 'supply-depot 1 'barracks 1 'refinery 1)
    #:total-building-counts (hasheq 'command-center 1 'supply-depot 1 'barracks 1 'refinery 1)
    #:unit-counts (hasheq 'scv 20 'marine 3)
    #:enemy-unit-counts (hasheq)
    #:open-facility-slots (hasheq 'townhall 1 'barracks 1))))
(check! (and (all-trace-blk-strict-bool? d-t-sup-preempt)
             (>= (cand-u d-t-sup-preempt 'supply-depot) 1350.0)
             (cand-blk? d-t-sup-preempt 'supply-depot)
             (not (not (memq 'supply-depot (macro-brain-decision-scheduled-ids d-t-sup-preempt)))))
        (format "6a. Terran at 23/23 MUST preempt with SupplyDepot (>=1350, blk=#t): sched=~s u_dep=~a blk=~a"
                (macro-brain-decision-scheduled-ids d-t-sup-preempt)
                (cand-u d-t-sup-preempt 'supply-depot)
                (cand-blk? d-t-sup-preempt 'supply-depot)))

;; 6b. Worker saturation cap: 68 SCVs on 3 bases @ 400M/200G -> SCV demoted (u <= 25.0) & non-blocking!
(reset-macro-escrow-tracker!)
(define d-t-worker-cap
  (step-priority-macro-brain
   (make-macro-world-state
    #:race 'Terran #:enemy-race 'Zerg #:frame 11000
    #:minerals 400 #:gas 200 #:supply-used 130 #:supply-cap 160 #:supply-left 30 #:pending-supply 0
    #:workers 68 #:active-bases 3 #:mineral-harvesters 50 #:gas-harvesters 18
    #:army-supply 62 #:enemy-threat-supply 0 #:under-attack? #f
    #:ready-building-counts (hasheq 'command-center 3 'orbital-command 3 'supply-depot 14 'barracks 5 'factory 2 'factory-techlab 2 'starport 1 'refinery 6)
    #:total-building-counts (hasheq 'command-center 3 'orbital-command 3 'supply-depot 14 'barracks 5 'factory 2 'factory-techlab 2 'starport 1 'refinery 6)
    #:unit-counts (hasheq 'scv 68 'marine 36 'marauder 6 'siege-tank 4 'medivac 4)
    #:enemy-unit-counts (hasheq 'roach 16 'hydralisk 10)
    #:open-facility-slots (hasheq 'townhall 3 'barracks 5 'factory 2 'starport 1))))
(check! (and (all-trace-blk-strict-bool? d-t-worker-cap)
             (<= (cand-u d-t-worker-cap 'scv) 25.0)
             (not (cand-blk? d-t-worker-cap 'scv)))
        (format "6b. Terran at 68 SCVs on 3 bases MUST cap SCV (u<=25, blk=#f): u_scv=~a blk_scv=~a"
                (cand-u d-t-worker-cap 'scv)
                (cand-blk? d-t-worker-cap 'scv)))

;; 6c. Zerg gas-combat over Zergling (folded generic tail): 3b, ready Roach Warren + Lair, 100G, 10 Lings -> Roach > Zergling!
(reset-macro-escrow-tracker!)
(define d-z-gas-over-ling
  (step-priority-macro-brain
   (make-macro-world-state
    #:race 'Zerg #:enemy-race 'Protoss #:frame 6500
    #:minerals 180 #:gas 100 #:supply-used 68 #:supply-cap 86 #:supply-left 18 #:pending-supply 0
    #:workers 50 #:active-bases 3 #:mineral-harvesters 40 #:gas-harvesters 10
    #:army-supply 18 #:enemy-threat-supply 0 #:under-attack? #f
    #:ready-building-counts (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'roach-warren 1 'hydralisk-den 1 'evolution-chamber 1 'extractor 4)
    #:total-building-counts (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'roach-warren 1 'hydralisk-den 1 'evolution-chamber 1 'extractor 4)
    #:unit-counts (hasheq 'drone 50 'queen 4 'zergling 10 'roach 3 'overlord 9)
    #:enemy-unit-counts (hasheq 'zealot 6 'stalker 6)
    #:open-facility-slots (hasheq 'larva 4 'townhall 3))))
(check! (and (all-trace-blk-strict-bool? d-z-gas-over-ling)
             (>= (cand-u d-z-gas-over-ling 'roach) 480.0)
             (> (cand-u d-z-gas-over-ling 'roach) (cand-u d-z-gas-over-ling 'zergling))
             (not (not (memq 'roach (macro-brain-decision-scheduled-ids d-z-gas-over-ling)))))
        (format "6c. Zerg with ready RoachWarren & 100G & 10 Lings MUST rank Roach (>=480) > Zergling & schedule Roach: u_roach=~a u_ling=~a sched=~s"
                (cand-u d-z-gas-over-ling 'roach)
                (cand-u d-z-gas-over-ling 'zergling)
                (macro-brain-decision-scheduled-ids d-z-gas-over-ling)))

;; =============================================================================
;; Group 7: Tech Transitions, Upgrades & Research-Blocked Guards
;; =============================================================================

;; 7a. Terran Orbital Command priority (folded Pass-2 rule): 16 SCVs, Rax ready, CC ready, 0 OC @ 160M.
(reset-macro-escrow-tracker!)
(define d-t-orbital
  (step-priority-macro-brain
   (make-macro-world-state
    #:race 'Terran #:enemy-race 'Protoss #:frame 2600
    #:minerals 160 #:gas 50 #:supply-used 20 #:supply-cap 23 #:supply-left 3 #:pending-supply 1
    #:workers 18 #:active-bases 2 #:mineral-harvesters 15 #:gas-harvesters 3
    #:army-supply 2 #:enemy-threat-supply 0 #:under-attack? #f
    #:ready-building-counts (hasheq 'command-center 1 'supply-depot 1 'barracks 1 'refinery 1)
    #:total-building-counts (hasheq 'command-center 2 'supply-depot 2 'barracks 1 'refinery 1)
    #:unit-counts (hasheq 'scv 18 'marine 2)
    #:enemy-unit-counts (hasheq)
    #:open-facility-slots (hasheq 'townhall 1 'barracks 1))))
(check! (and (all-trace-blk-strict-bool? d-t-orbital)
             (>= (cand-u d-t-orbital 'orbital-command) 605.0)
             (not (not (memq 'orbital-command (macro-brain-decision-scheduled-ids d-t-orbital)))))
        (format "7a. Terran 18w with ready Rax & CC & 0 OC @ 160M MUST schedule OrbitalCommand (>=605): sched=~s u_oc=~a"
                (macro-brain-decision-scheduled-ids d-t-orbital)
                (cand-u d-t-orbital 'orbital-command)))

;; 7b. Protoss ground-vs-air upgrade tail: ground army (14) > air (0) -> Ground Weapons 1 outranks Air Weapons 1!
(reset-macro-escrow-tracker!)
(define d-p-upg-ground-over-air
  (step-priority-macro-brain
   (make-macro-world-state
    #:race 'Protoss #:enemy-race 'Zerg #:frame 8200
    #:minerals 220 #:gas 220 #:supply-used 84 #:supply-cap 102 #:supply-left 18 #:pending-supply 0
    #:workers 48 #:active-bases 2 #:mineral-harvesters 36 #:gas-harvesters 12
    #:army-supply 36 #:enemy-threat-supply 0 #:under-attack? #f
    #:ready-building-counts (hasheq 'nexus 2 'pylon 10 'gateway 5 'cybernetics-core 1 'forge 1 'robotics-facility 1 'assimilator 4)
    #:total-building-counts (hasheq 'nexus 2 'pylon 10 'gateway 5 'cybernetics-core 1 'forge 1 'robotics-facility 1 'assimilator 4)
    #:unit-counts (hasheq 'probe 48 'stalker 10 'zealot 2 'immortal 2)
    #:enemy-unit-counts (hasheq 'roach 12 'zergling 12)
    #:open-facility-slots (hasheq 'townhall 2 'gateway 5 'forge 1 'cybernetics-core 1 'robotics-facility 1))))
(define u-gw1 (cand-u d-p-upg-ground-over-air 'protoss-ground-weapons-1))
(define u-aw1 (cand-u d-p-upg-ground-over-air 'protoss-air-weapons-1))
(check! (and (all-trace-blk-strict-bool? d-p-upg-ground-over-air)
             (>= u-gw1 476.0)
             (or (< u-aw1 0.0) (> u-gw1 u-aw1)))
        (format "7b. Protoss ground army MUST prioritize GroundWeapons1 (>=476) over AirWeapons1: gw1=~a aw1=~a"
                u-gw1 u-aw1))

;; 7c. Research-blocked guard: Terran with 0 Factory & gas < 200 & BO goal = factory MUST NOT steal gas on Stimpack!
(reset-macro-escrow-tracker!)
(define d-t-res-block
  (step-priority-macro-brain
   (make-macro-world-state
    #:race 'Terran #:enemy-race 'Protoss #:frame 4600
    #:minerals 200 #:gas 120 #:supply-used 34 #:supply-cap 46 #:supply-left 12 #:pending-supply 0
    #:workers 26 #:active-bases 2 #:mineral-harvesters 20 #:gas-harvesters 6
    #:army-supply 8 #:enemy-threat-supply 0 #:under-attack? #f
    #:ready-building-counts (hasheq 'command-center 2 'orbital-command 1 'supply-depot 4 'barracks 2 'barracks-techlab 1 'refinery 2)
    #:total-building-counts (hasheq 'command-center 2 'orbital-command 1 'supply-depot 4 'barracks 2 'barracks-techlab 1 'refinery 2)
    #:unit-counts (hasheq 'scv 26 'marine 6 'marauder 1)
    #:enemy-unit-counts (hasheq 'stalker 3)
    #:open-facility-slots (hasheq 'townhall 2 'barracks 2 'barracks-techlab 1))))
(check! (and (all-trace-blk-strict-bool? d-t-res-block)
             (not (memq 'stimpack (macro-brain-decision-scheduled-ids d-t-res-block)))
             (not (not (memq 'factory (macro-brain-decision-scheduled-ids d-t-res-block)))))
        (format "7c. Terran needing Factory#1 @ 120G MUST build Factory and block Stimpack gas steal: sched=~s u_stim=~a"
                (macro-brain-decision-scheduled-ids d-t-res-block)
                (cand-u d-t-res-block 'stimpack)))

;; =============================================================================
;; Group 8: Loop 90 Wave 3 `obs-hash->macro-world-state` FramePerception Parity
;; =============================================================================

(define (mws-parity-equal? ws-raw ws-fp)
  (and (eq? (macro-world-state-race ws-raw) (macro-world-state-race ws-fp))
       (eq? (macro-world-state-enemy-race ws-raw) (macro-world-state-enemy-race ws-fp))
       (= (macro-world-state-workers ws-raw) (macro-world-state-workers ws-fp))
       (= (macro-world-state-active-bases ws-raw) (macro-world-state-active-bases ws-fp))
       (equal? (macro-world-state-gas-harvesters ws-raw) (macro-world-state-gas-harvesters ws-fp))
       (equal? (macro-world-state-ready-building-counts ws-raw)
               (macro-world-state-ready-building-counts ws-fp))
       (equal? (macro-world-state-total-building-counts ws-raw)
               (macro-world-state-total-building-counts ws-fp))
       (equal? (macro-world-state-unit-counts ws-raw)
               (macro-world-state-unit-counts ws-fp))
       (equal? (macro-world-state-enemy-unit-counts ws-raw)
               (macro-world-state-enemy-unit-counts ws-fp))
       (equal? (macro-world-state-enemy-building-counts ws-raw)
               (macro-world-state-enemy-building-counts ws-fp))
       (eq? (macro-world-state-requires-anti-air? ws-raw)
            (macro-world-state-requires-anti-air? ws-fp))
       (eq? (macro-world-state-requires-detection? ws-raw)
            (macro-world-state-requires-detection? ws-fp))))

;; 8a. Terran with cloaked Banshee + Refinery harvesters + pending SCV: exact parity with vs without fp!
(let* ([ally-u (append (for/list ([i (in-range 16)]) (hasheq 'tag (+ 100 i) 'type 'scv 'hp 45.0 'x 32.0 'y 32.0))
                       (for/list ([i (in-range 4)]) (hasheq 'tag (+ 200 i) 'type 'marine 'hp 45.0 'x 35.0 'y 35.0)))]
       [ally-b (list (hasheq 'tag 301 'type 'orbital-command 'hp 1500.0 'build-progress 1.0 'x 32.5 'y 32.5)
                     (hasheq 'tag 302 'type 'command-center 'hp 800.0 'build-progress 0.5 'x 50.5 'y 50.5)
                     (hasheq 'tag 303 'type 'supply-depot 'hp 400.0 'build-progress 1.0 'x 36.0 'y 34.0)
                     (hasheq 'tag 304 'type 'barracks 'hp 1000.0 'build-progress 1.0 'x 38.0 'y 34.0)
                     (hasheq 'tag 305 'type 'refinery 'hp 500.0 'build-progress 1.0 'assigned-harvesters 3 'x 30.0 'y 34.0))]
       [enemy-u (list (hasheq 'tag 401 'type 'banshee 'hp 140.0 'flying? #t 'cloaked #t 'x 40.0 'y 40.0))]
       [enemy-b (list (hasheq 'tag 501 'type 'starport 'hp 1300.0 'build-progress 1.0 'x 150.0 'y 150.0))]
       [obs-base (hasheq 'race 'Terran 'enemy-race 'Terran 'frame 5400
                         'minerals 180 'gas 110 'supply-used 20 'supply-cap 23 'supply-left 3
                         'pending-workers 1 'army-supply 4 'enemy-threat-supply 3 'under-attack? #t
                         'ally-units ally-u 'ally-buildings ally-b
                         'enemy-units enemy-u 'enemy-buildings enemy-b)]
       [fp (build-frame-perception 5400 ally-u ally-b enemy-u enemy-b
                                   #:race 'Terran #:minerals 180 #:vespene 110
                                   #:supply-used 20 #:supply-cap 23)]
       [ws-raw (obs-hash->macro-world-state obs-base 'Terran)]
       [ws-fp  (obs-hash->macro-world-state (hash-set obs-base 'frame-perception fp) 'Terran)])
  (reset-macro-escrow-tracker!)
  (define d-raw (step-priority-macro-brain ws-raw))
  (reset-macro-escrow-tracker!)
  (define d-fp  (step-priority-macro-brain ws-fp))
  (check! (and (mws-parity-equal? ws-raw ws-fp)
               (macro-world-state-requires-anti-air? ws-fp)
               (macro-world-state-requires-detection? ws-fp)
               (equal? (macro-brain-decision-scheduled-ids d-raw)
                       (macro-brain-decision-scheduled-ids d-fp))
               (eq? (macro-brain-decision-saving-for d-raw)
                    (macro-brain-decision-saving-for d-fp)))
          (format "8a. Terran obs-hash->macro-world-state fp parity failed: raw-sched=~s fp-sched=~s raw-aa=~a fp-aa=~a raw-det=~a fp-det=~a"
                  (macro-brain-decision-scheduled-ids d-raw)
                  (macro-brain-decision-scheduled-ids d-fp)
                  (macro-world-state-requires-anti-air? ws-raw)
                  (macro-world-state-requires-anti-air? ws-fp)
                  (macro-world-state-requires-detection? ws-raw)
                  (macro-world-state-requires-detection? ws-fp))))

;; 8b. Protoss with unpowered Gateway + in-progress Robo + enemy Medivac-only (NOT AA!) + cloaked DT: exact parity!
(let* ([ally-u (append (for/list ([i (in-range 22)]) (hasheq 'tag (+ 100 i) 'type 'probe 'hp 20.0 'shield 20.0 'x 32.0 'y 32.0))
                       (for/list ([i (in-range 4)]) (hasheq 'tag (+ 200 i) 'type 'stalker 'hp 80.0 'shield 80.0 'x 36.0 'y 36.0)))]
       [ally-b (list (hasheq 'tag 301 'type 'nexus 'hp 1000.0 'shield 1000.0 'build-progress 1.0 'x 32.5 'y 32.5)
                     (hasheq 'tag 302 'type 'pylon 'hp 200.0 'shield 200.0 'build-progress 1.0 'x 35.0 'y 33.0)
                     (hasheq 'tag 303 'type 'gateway 'hp 500.0 'shield 500.0 'build-progress 1.0 'powered? #t 'x 36.0 'y 34.0)
                     (hasheq 'tag 304 'type 'gateway 'hp 500.0 'shield 500.0 'build-progress 1.0 'powered? #f 'x 44.0 'y 44.0)
                     (hasheq 'tag 305 'type 'cybernetics-core 'hp 550.0 'shield 550.0 'build-progress 1.0 'powered? #t 'x 37.0 'y 35.0)
                     (hasheq 'tag 306 'type 'robotics-facility 'hp 450.0 'shield 450.0 'build-progress 0.6 'powered? #t 'x 38.0 'y 36.0)
                     (hasheq 'tag 307 'type 'assimilator 'hp 450.0 'shield 450.0 'build-progress 1.0 'assigned-harvesters 3 'x 30.0 'y 34.0))]
       [enemy-u (list (hasheq 'tag 401 'type 'medivac 'hp 150.0 'flying? #t 'x 90.0 'y 90.0)
                      (hasheq 'tag 402 'type 'dark-templar 'hp 40.0 'shield 80.0 'cloaked #t 'x 42.0 'y 42.0))]
       [enemy-b (list (hasheq 'tag 501 'type 'dark-shrine 'hp 500.0 'shield 500.0 'build-progress 1.0 'x 150.0 'y 150.0))]
       [obs-base (hasheq 'race 'Protoss 'enemy-race 'Protoss 'frame 6000
                         'minerals 200 'gas 120 'supply-used 30 'supply-cap 39 'supply-left 9
                         'army-supply 8 'enemy-threat-supply 2 'under-attack? #t
                         'ally-units ally-u 'ally-buildings ally-b
                         'enemy-units enemy-u 'enemy-buildings enemy-b)]
       [fp (build-frame-perception 6000 ally-u ally-b enemy-u enemy-b
                                   #:race 'Protoss #:minerals 200 #:vespene 120
                                   #:supply-used 30 #:supply-cap 39)]
       [ws-raw (obs-hash->macro-world-state obs-base 'Protoss)]
       [ws-fp  (obs-hash->macro-world-state (hash-set obs-base 'frame-perception fp) 'Protoss)])
  (reset-macro-escrow-tracker!)
  (define d-raw (step-priority-macro-brain ws-raw))
  (reset-macro-escrow-tracker!)
  (define d-fp  (step-priority-macro-brain ws-fp))
  (check! (and (mws-parity-equal? ws-raw ws-fp)
               (= (hash-ref (macro-world-state-ready-building-counts ws-fp) 'gateway 0) 1)
               (= (hash-ref (macro-world-state-total-building-counts ws-fp) 'gateway 0) 2)
               (not (macro-world-state-requires-anti-air? ws-fp))
               (macro-world-state-requires-detection? ws-fp)
               (equal? (macro-brain-decision-scheduled-ids d-raw)
                       (macro-brain-decision-scheduled-ids d-fp))
               (eq? (macro-brain-decision-saving-for d-raw)
                    (macro-brain-decision-saving-for d-fp)))
          (format "8b. Protoss unpowered GW + Medivac/DT fp parity failed: rdy-gw=~a tot-gw=~a aa=~a det=~a"
                  (hash-ref (macro-world-state-ready-building-counts ws-fp) 'gateway 0)
                  (hash-ref (macro-world-state-total-building-counts ws-fp) 'gateway 0)
                  (macro-world-state-requires-anti-air? ws-fp)
                  (macro-world-state-requires-detection? ws-fp))))

;; 8c. Zerg vs Mutalisk + burrowed Creep Tumor (excluded from detection!) + O(1) zero-raw-list proof:
(let* ([ally-u (append (for/list ([i (in-range 20)]) (hasheq 'tag (+ 100 i) 'type 'drone 'hp 40.0 'x 32.0 'y 32.0))
                       (for/list ([i (in-range 6)]) (hasheq 'tag (+ 200 i) 'type 'zergling 'hp 35.0 'x 36.0 'y 36.0))
                       (list (hasheq 'tag 250 'type 'queen 'hp 175.0 'x 33.0 'y 33.0)
                             (hasheq 'tag 251 'type 'overlord 'hp 200.0 'x 33.0 'y 33.0)))]
       [ally-b (list (hasheq 'tag 301 'type 'hatchery 'hp 1500.0 'build-progress 1.0 'x 32.5 'y 32.5)
                     (hasheq 'tag 302 'type 'hatchery 'hp 1500.0 'build-progress 1.0 'x 50.5 'y 50.5)
                     (hasheq 'tag 303 'type 'spawning-pool 'hp 1000.0 'build-progress 1.0 'x 36.0 'y 34.0)
                     (hasheq 'tag 304 'type 'extractor 'hp 500.0 'build-progress 1.0 'assigned-harvesters 3 'x 30.0 'y 34.0))]
       [enemy-u (list (hasheq 'tag 401 'type 'mutalisk 'hp 120.0 'flying? #t 'x 48.0 'y 48.0)
                      (hasheq 'tag 402 'type 'creep-tumor-burrowed 'hp 50.0 'burrowed #t 'x 80.0 'y 80.0))]
       [enemy-b (list (hasheq 'tag 501 'type 'spire 'hp 850.0 'build-progress 1.0 'x 150.0 'y 150.0))]
       [obs-base (hasheq 'race 'Zerg 'enemy-race 'Zerg 'frame 6800
                         'minerals 220 'gas 140 'supply-used 25 'supply-cap 36 'supply-left 11
                         'army-supply 5 'enemy-threat-supply 2 'under-attack? #f
                         'ally-units ally-u 'ally-buildings ally-b
                         'enemy-units enemy-u 'enemy-buildings enemy-b)]
       [fp (build-frame-perception 6800 ally-u ally-b enemy-u enemy-b
                                   #:race 'Zerg #:minerals 220 #:vespene 140
                                   #:supply-used 25 #:supply-cap 36)]
       [ws-raw (obs-hash->macro-world-state obs-base 'Zerg)]
       [ws-fp  (obs-hash->macro-world-state (hash-set obs-base 'frame-perception fp) 'Zerg)]
       ;; O(1) proof: empty raw unit/building lists with fp attached MUST yield identical world state!
       [obs-fp-only (hasheq 'race 'Zerg 'enemy-race 'Zerg 'frame 6800
                            'minerals 220 'gas 140 'supply-used 25 'supply-cap 36 'supply-left 11
                            'army-supply 5 'enemy-threat-supply 2 'under-attack? #f
                            'ally-units '() 'ally-buildings '()
                            'enemy-units '() 'enemy-buildings '()
                            'frame-perception fp)]
       [ws-fp-only (obs-hash->macro-world-state obs-fp-only 'Zerg)])
  (check! (and (mws-parity-equal? ws-raw ws-fp)
               (mws-parity-equal? ws-raw ws-fp-only)
               (macro-world-state-requires-anti-air? ws-fp-only)
               (not (macro-world-state-requires-detection? ws-fp-only))
               (= (macro-world-state-workers ws-fp-only) 20)
               (= (macro-world-state-active-bases ws-fp-only) 2)
               (= (macro-world-state-gas-harvesters ws-fp-only) 3))
          (format "8c. Zerg Mutalisk/CreepTumor fp parity & zero-list O(1) projection failed: w=~a b=~a gh=~a aa=~a det=~a"
                  (macro-world-state-workers ws-fp-only)
                  (macro-world-state-active-bases ws-fp-only)
                  (macro-world-state-gas-harvesters ws-fp-only)
                  (macro-world-state-requires-anti-air? ws-fp-only)
                  (macro-world-state-requires-detection? ws-fp-only))))

;; =============================================================================
;; Group 9: Loop 90 Wave 3 Declarative Plan Synthesis (`macro-game-plan.rkt`)
;; =============================================================================

;; 9a. Zerg vs Terran Siege Tanks: delegated plan synthesis emits ZvT anti-Tank T3 goals!
(reset-macro-escrow-tracker!)
(let* ([ws (make-macro-world-state
            #:race 'Zerg #:enemy-race 'Terran #:frame 11500
            #:minerals 250 #:gas 200 #:supply-used 100 #:supply-cap 116 #:supply-left 16 #:pending-supply 0
            #:workers 58 #:active-bases 3 #:mineral-harvesters 44 #:gas-harvesters 14
            #:army-supply 42 #:enemy-threat-supply 0 #:under-attack? #f
            #:ready-building-counts (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'evolution-chamber 1 'roach-warren 1 'hydralisk-den 1 'extractor 5)
            #:total-building-counts (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'evolution-chamber 1 'roach-warren 1 'hydralisk-den 1 'extractor 5)
            #:unit-counts (hasheq 'drone 58 'queen 4 'roach 10 'hydralisk 8 'zergling 12 'overlord 12)
            #:enemy-unit-counts (hasheq 'siege-tank-sieged 4 'marine 20 'medivac 2)
            #:open-facility-slots (hasheq 'larva 6 'townhall 3))]
       [dp (synthesize-dynamic-macro-plan ws)]
       [tmap (dynamic-macro-plan-translated-next-actions dp)])
  (check! (and (dynamic-macro-plan? dp)
               (hash-has-key? tmap 'spire)
               (hash-has-key? tmap 'infestation-pit))
          (format "9a. Zerg declarative plan synthesis MUST produce Spire & InfestationPit vs 4 Siege Tanks: keys=~s"
                  (hash-keys tmap))))

;; 9b. Terran TvT 1-1-1: delegated plan synthesis produces Orbital / FactoryTechLab / SiegeTank goals!
(reset-macro-escrow-tracker!)
(let* ([ws (make-macro-world-state
            #:race 'Terran #:enemy-race 'Terran #:frame 5800
            #:minerals 180 #:gas 140 #:supply-used 46 #:supply-cap 62 #:supply-left 16 #:pending-supply 0
            #:workers 34 #:active-bases 2 #:mineral-harvesters 28 #:gas-harvesters 6
            #:army-supply 12 #:enemy-threat-supply 0 #:under-attack? #f
            #:ready-building-counts (hasheq 'orbital-command 2 'supply-depot 5 'barracks 2 'factory 1 'factory-techlab 1 'refinery 2)
            #:total-building-counts (hasheq 'orbital-command 2 'supply-depot 5 'barracks 2 'factory 1 'factory-techlab 1 'refinery 2)
            #:unit-counts (hasheq 'scv 34 'marine 10 'reaper 1)
            #:enemy-unit-counts (hasheq 'marine 10 'siege-tank 1)
            #:open-facility-slots (hasheq 'townhall 2 'barracks 2 'factory 1))]
       [dp (synthesize-dynamic-macro-plan ws)]
       [tmap (dynamic-macro-plan-translated-next-actions dp)])
  (check! (and (dynamic-macro-plan? dp)
               (hash-has-key? tmap 'siege-tank)
               (hash-has-key? tmap 'starport))
          (format "9b. Terran TvT declarative plan synthesis MUST produce SiegeTank & Starport: keys=~s"
                  (hash-keys tmap))))

;; 9c. Protoss PvP vs Tempests: delegated plan synthesis produces Fleet Beacon & Stalker/Carrier goals!
(reset-macro-escrow-tracker!)
(let* ([ws (make-macro-world-state
            #:race 'Protoss #:enemy-race 'Protoss #:frame 12500
            #:minerals 350 #:gas 250 #:supply-used 110 #:supply-cap 130 #:supply-left 20 #:pending-supply 0
            #:workers 58 #:active-bases 3 #:mineral-harvesters 40 #:gas-harvesters 18
            #:army-supply 52 #:enemy-threat-supply 0 #:under-attack? #f
            #:requires-anti-air? #t
            #:ready-building-counts (hasheq 'nexus 3 'pylon 12 'gateway 6 'cybernetics-core 1 'twilight-council 1 'stargate 2 'assimilator 6)
            #:total-building-counts (hasheq 'nexus 3 'pylon 12 'gateway 6 'cybernetics-core 1 'twilight-council 1 'stargate 2 'assimilator 6)
            #:unit-counts (hasheq 'probe 58 'stalker 18 'void-ray 2 'immortal 2)
            #:enemy-unit-counts (hasheq 'tempest 4 'carrier 2)
            #:open-facility-slots (hasheq 'townhall 3 'gateway 6 'stargate 2))]
       [dp (synthesize-dynamic-macro-plan ws)]
       [tmap (dynamic-macro-plan-translated-next-actions dp)])
  (check! (and (dynamic-macro-plan? dp)
               (hash-has-key? tmap 'fleet-beacon))
          (format "9c. Protoss PvP vs Tempests declarative plan synthesis MUST produce FleetBeacon: keys=~s"
                  (hash-keys tmap))))

;; =============================================================================
;; Group 10: Loop 90 Wave 3B Unified 5-Regime Engine & BO Fallback Deferral
;; =============================================================================

;; 10a. Cloak-air-crisis regime: Zerg vs 3 Mutalisks @ 250M/200G with HydraliskDen & Spire ready
;;      MUST schedule anti-muta Hydralisk/Corruptor via unified regime engine!
(reset-macro-escrow-tracker!)
(define d-w3b-z-muta
  (step-priority-macro-brain
   (make-macro-world-state
    #:race 'Zerg #:enemy-race 'Zerg #:frame 8200
    #:minerals 250 #:gas 200 #:supply-used 72 #:supply-cap 96 #:supply-left 24 #:pending-supply 0
    #:workers 44 #:active-bases 3 #:mineral-harvesters 32 #:gas-harvesters 12
    #:army-supply 28 #:enemy-threat-supply 6 #:under-attack? #t
    #:requires-anti-air? #t
    #:ready-building-counts (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'roach-warren 1 'hydralisk-den 1 'spire 1 'extractor 4 'spore-crawler 3)
    #:total-building-counts (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'roach-warren 1 'hydralisk-den 1 'spire 1 'extractor 4 'spore-crawler 3)
    #:unit-counts (hasheq 'drone 44 'queen 4 'roach 10 'hydralisk 2)
    #:enemy-unit-counts (hasheq 'mutalisk 4 'zergling 8)
    #:open-facility-slots (hasheq 'larva 6 'townhall 3))))
(check! (and (all-trace-blk-strict-bool? d-w3b-z-muta)
             (or (memq 'hydralisk (macro-brain-decision-scheduled-ids d-w3b-z-muta))
                 (memq 'corruptor (macro-brain-decision-scheduled-ids d-w3b-z-muta))))
        (format "10a. Cloak-air-crisis regime MUST schedule Hydralisk/Corruptor vs 4 Mutalisks: sched=~s"
                (macro-brain-decision-scheduled-ids d-w3b-z-muta)))

;; 10b. Siege-t3-counter regime: Protoss vs turtle Terran (6 Siege Tanks + 4 Missile Turrets)
;;      with Stargate + Fleet Beacon ready @ 350M/250G MUST schedule Tempest via unified turtle ladder!
(reset-macro-escrow-tracker!)
(define d-w3b-p-turtle
  (step-priority-macro-brain
   (make-macro-world-state
    #:race 'Protoss #:enemy-race 'Terran #:frame 13500
    #:minerals 350 #:gas 250 #:supply-used 108 #:supply-cap 140 #:supply-left 32 #:pending-supply 0
    #:workers 58 #:active-bases 3 #:mineral-harvesters 40 #:gas-harvesters 18
    #:army-supply 50 #:enemy-threat-supply 0 #:under-attack? #f
    #:ready-building-counts (hasheq 'nexus 3 'pylon 14 'warp-gate 6 'cybernetics-core 1 'twilight-council 1 'forge 1 'robotics-facility 1 'stargate 2 'fleet-beacon 1 'assimilator 6)
    #:total-building-counts (hasheq 'nexus 3 'pylon 14 'warp-gate 6 'cybernetics-core 1 'twilight-council 1 'forge 1 'robotics-facility 1 'stargate 2 'fleet-beacon 1 'assimilator 6)
    #:unit-counts (hasheq 'probe 58 'stalker 14 'immortal 3 'tempest 1)
    #:enemy-unit-counts (hasheq 'siege-tank 6 'liberator 2 'marine 12)
    #:enemy-building-counts (hasheq 'missile-turret 4 'planetary-fortress 1 'bunker 2)
    #:open-facility-slots (hasheq 'townhall 3 'warp-gate 6 'stargate 2 'robotics-facility 1))))
(check! (and (all-trace-blk-strict-bool? d-w3b-p-turtle)
             (not (not (memq 'tempest (macro-brain-decision-scheduled-ids d-w3b-p-turtle)))))
        (format "10b. Siege-t3-counter regime MUST schedule Tempest vs turtle mech: sched=~s u_temp=~a"
                (macro-brain-decision-scheduled-ids d-w3b-p-turtle)
                (cand-u d-w3b-p-turtle 'tempest)))

;; 10c. Early-cheese-hold regime + final-bo-goal fallback deferral guard:
;;      Terran on 1 base holding 4 early enemy Reapers @ 120M/60G MUST NOT fallback-save
;;      for deferred greedy tech (EngineeringBay/Armory) or expansion (CommandCenter)!
(reset-macro-escrow-tracker!)
(define d-w3b-t-reaper-defer
  (step-priority-macro-brain
   (make-macro-world-state
    #:race 'Terran #:enemy-race 'Terran #:frame 3400
    #:minerals 120 #:gas 60 #:supply-used 22 #:supply-cap 31 #:supply-left 9 #:pending-supply 0
    #:workers 18 #:active-bases 1 #:mineral-harvesters 15 #:gas-harvesters 3
    #:army-supply 4 #:enemy-threat-supply 6 #:under-attack? #t
    #:ready-building-counts (hasheq 'command-center 1 'supply-depot 2 'barracks 1 'refinery 1)
    #:total-building-counts (hasheq 'command-center 1 'supply-depot 2 'barracks 1 'refinery 1)
    #:unit-counts (hasheq 'scv 18 'marine 4)
    #:enemy-unit-counts (hasheq 'reaper 4)
    #:open-facility-slots (hasheq 'townhall 1 'barracks 1))))
(check! (and (all-trace-blk-strict-bool? d-w3b-t-reaper-defer)
             (not (memq (macro-brain-decision-saving-for d-w3b-t-reaper-defer)
                        '(command-center orbital-command engineering-bay armory))))
        (format "10c. Early-cheese-hold MUST suppress deferred tech/expand fallback saving vs 4 Reapers: saving=~s sched=~s"
                (macro-brain-decision-saving-for d-w3b-t-reaper-defer)
                (macro-brain-decision-scheduled-ids d-w3b-t-reaper-defer)))

;; 10d. Steady-macro regime: Terran TvP with 2 Rax + Factory + Starport ready @ 150M/100G
;;      MUST schedule Medivac #1 via unified steady-macro regime!
(reset-macro-escrow-tracker!)
(define d-w3b-t-medivac
  (step-priority-macro-brain
   (make-macro-world-state
    #:race 'Terran #:enemy-race 'Protoss #:frame 6200
    #:minerals 150 #:gas 100 #:supply-used 52 #:supply-cap 70 #:supply-left 18 #:pending-supply 0
    #:workers 36 #:active-bases 2 #:mineral-harvesters 28 #:gas-harvesters 8
    #:army-supply 16 #:enemy-threat-supply 0 #:under-attack? #f
    #:ready-building-counts (hasheq 'orbital-command 2 'supply-depot 6 'barracks 2 'barracks-techlab 1 'factory 1 'starport 1 'refinery 2)
    #:total-building-counts (hasheq 'orbital-command 2 'supply-depot 6 'barracks 2 'barracks-techlab 1 'factory 1 'starport 1 'refinery 2)
    #:unit-counts (hasheq 'scv 36 'marine 12 'marauder 2)
    #:enemy-unit-counts (hasheq 'stalker 6 'zealot 2)
    #:open-facility-slots (hasheq 'townhall 2 'barracks 2 'factory 1 'starport 1))))
(check! (and (all-trace-blk-strict-bool? d-w3b-t-medivac)
             (not (not (memq 'medivac (macro-brain-decision-scheduled-ids d-w3b-t-medivac)))))
        (format "10d. Steady-macro regime MUST schedule Medivac #1 on TvP 1-1-1: sched=~s u_med=~a"
                (macro-brain-decision-scheduled-ids d-w3b-t-medivac)
                (cand-u d-w3b-t-medivac 'medivac)))

;; ============================================================================
;; Group 11 (Loop 90B Track 2): 5 Live-Audit Macro Fixes (#3188 P1-P3)
;; ============================================================================

;; 11a. Anti-Capital-Air Protoss (>= 6 Stalkers vs Tempests):
;;      Blink (>= 920) & FleetBeacon (>= 910) strictly outrank Stalker (<= 840, never 1060.9),
;;      and Carrier/Tempest (>= 900) outrank Stalker once FleetBeacon is ready!
(reset-macro-escrow-tracker!)
(define d-l90b-p-cap-air-tech
  (step-priority-macro-brain
   (make-macro-world-state
    #:race 'Protoss #:enemy-race 'Protoss #:frame 10800
    #:minerals 460 #:gas 360 #:supply-used 96 #:supply-cap 140 #:supply-left 44 #:pending-supply 0
    #:workers 50 #:active-bases 3 #:mineral-harvesters 38 #:gas-harvesters 12
    #:army-supply 46 #:enemy-threat-supply 20 #:under-attack? #f #:requires-anti-air? #t
    #:ready-building-counts (hasheq 'nexus 3 'pylon 14 'warp-gate 6 'cybernetics-core 1
                                    'twilight-council 1 'stargate 2 'assimilator 6)
    #:total-building-counts (hasheq 'nexus 3 'pylon 14 'warp-gate 6 'cybernetics-core 1
                                    'twilight-council 1 'stargate 2 'assimilator 6)
    #:unit-counts (hasheq 'probe 50 'stalker 10 'void-ray 2)
    #:enemy-unit-counts (hasheq 'tempest 4 'stalker 6)
    #:enemy-building-counts (hasheq 'stargate 2 'fleet-beacon 1)
    #:open-facility-slots (hasheq 'townhall 3 'warp-gate 4 'stargate 1 'twilight-council 1))))
(check! (and (>= (cand-u d-l90b-p-cap-air-tech 'blink) 920.0)
             (>= (cand-u d-l90b-p-cap-air-tech 'fleet-beacon) 910.0)
             (<= (cand-u d-l90b-p-cap-air-tech 'stalker) 840.0)
             (not (not (memq 'blink (macro-brain-decision-scheduled-ids d-l90b-p-cap-air-tech))))
             (not (not (memq 'fleet-beacon (macro-brain-decision-scheduled-ids d-l90b-p-cap-air-tech)))))
        (format "11a. Protoss >=6 Stalkers vs Tempests MUST promote Blink(>=920) & FleetBeacon(>=910) above Stalker(<=840): blink=~a fb=~a st=~a sched=~s"
                (cand-u d-l90b-p-cap-air-tech 'blink)
                (cand-u d-l90b-p-cap-air-tech 'fleet-beacon)
                (cand-u d-l90b-p-cap-air-tech 'stalker)
                (macro-brain-decision-scheduled-ids d-l90b-p-cap-air-tech)))

;; 11b. Anti-Capital-Air Zerg (>= 6 Corruptors vs Tempests):
;;      Flyer Armor 1/2 (>= 1680) and InfestationPit/Hive/Viper (>= 1660) strictly outrank Corruptor (1650)!
(reset-macro-escrow-tracker!)
(define d-l90b-z-cap-air-armor1-pit
  (step-priority-macro-brain
   (make-macro-world-state
    #:race 'Zerg #:enemy-race 'Protoss #:frame 11200
    #:minerals 400 #:gas 300 #:supply-used 110 #:supply-cap 150 #:supply-left 40 #:pending-supply 0
    #:workers 56 #:active-bases 3 #:mineral-harvesters 42 #:gas-harvesters 14
    #:army-supply 54 #:enemy-threat-supply 24 #:under-attack? #f #:requires-anti-air? #t
    #:ready-building-counts (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'spire 1 'extractor 6)
    #:total-building-counts (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'spire 1 'extractor 6)
    #:unit-counts (hasheq 'drone 56 'queen 4 'corruptor 8 'zergling 12)
    #:enemy-unit-counts (hasheq 'tempest 5 'carrier 2)
    #:enemy-building-counts (hasheq 'stargate 3 'fleet-beacon 1)
    #:open-facility-slots (hasheq 'townhall 3 'larva 6 'spire 1))))
(reset-macro-escrow-tracker!)
(define d-l90b-z-cap-air-armor2-viper
  (step-priority-macro-brain
   (make-macro-world-state
    #:race 'Zerg #:enemy-race 'Protoss #:frame 13400
    #:minerals 500 #:gas 450 #:supply-used 124 #:supply-cap 160 #:supply-left 36 #:pending-supply 0
    #:workers 58 #:active-bases 4 #:mineral-harvesters 44 #:gas-harvesters 14
    #:army-supply 66 #:enemy-threat-supply 28 #:under-attack? #f #:requires-anti-air? #t
    #:ready-building-counts (hasheq 'hatchery 3 'hive 1 'spawning-pool 1 'infestation-pit 1 'spire 1 'extractor 6)
    #:total-building-counts (hasheq 'hatchery 3 'hive 1 'spawning-pool 1 'infestation-pit 1 'spire 1 'extractor 6)
    #:unit-counts (hasheq 'drone 58 'queen 4 'corruptor 10 'viper 0)
    #:researched-upgrades '(zerg-flyer-armor-1)
    #:enemy-unit-counts (hasheq 'tempest 6 'carrier 3)
    #:enemy-building-counts (hasheq 'stargate 3 'fleet-beacon 1)
    #:open-facility-slots (hasheq 'townhall 4 'larva 6 'spire 1))))
(check! (and (>= (cand-u d-l90b-z-cap-air-armor1-pit 'zerg-flyer-armor-1) 1680.0)
             (>= (cand-u d-l90b-z-cap-air-armor1-pit 'infestation-pit) 1660.0)
             (> (cand-u d-l90b-z-cap-air-armor1-pit 'zerg-flyer-armor-1)
                (cand-u d-l90b-z-cap-air-armor1-pit 'corruptor))
             (not (not (memq 'zerg-flyer-armor-1 (macro-brain-decision-scheduled-ids d-l90b-z-cap-air-armor1-pit))))
             (not (not (memq 'infestation-pit (macro-brain-decision-scheduled-ids d-l90b-z-cap-air-armor1-pit))))
             (>= (cand-u d-l90b-z-cap-air-armor2-viper 'zerg-flyer-armor-2) 1680.0)
             (>= (cand-u d-l90b-z-cap-air-armor2-viper 'viper) 1660.0)
             (not (not (memq 'zerg-flyer-armor-2 (macro-brain-decision-scheduled-ids d-l90b-z-cap-air-armor2-viper))))
             (not (not (memq 'viper (macro-brain-decision-scheduled-ids d-l90b-z-cap-air-armor2-viper)))))
        (format "11b. Zerg >=6 Corruptors vs Tempests MUST promote FlyerArmor1/2(>=1680) & Pit/Viper(>=1660) above Corruptor(1650): a1=~a pit=~a corr=~a s1=~s | a2=~a vip=~a s2=~s"
                (cand-u d-l90b-z-cap-air-armor1-pit 'zerg-flyer-armor-1)
                (cand-u d-l90b-z-cap-air-armor1-pit 'infestation-pit)
                (cand-u d-l90b-z-cap-air-armor1-pit 'corruptor)
                (macro-brain-decision-scheduled-ids d-l90b-z-cap-air-armor1-pit)
                (cand-u d-l90b-z-cap-air-armor2-viper 'zerg-flyer-armor-2)
                (cand-u d-l90b-z-cap-air-armor2-viper 'viper)
                (macro-brain-decision-scheduled-ids d-l90b-z-cap-air-armor2-viper)))

;; 11c. Zerg Busy-Hatchery Lair Escrow Deadlock Guard:
;;      When all Hatcheries are busy (`open-facility-slots townhall = 0`), Lair MUST NOT lock escrow,
;;      and when Lair is due with >= 100M/75G & <= 1 open Hatchery slot, non-critical Queen yields!
(reset-macro-escrow-tracker!)
(define d-l90b-z-lair-busy-hatch
  (step-priority-macro-brain
   (make-macro-world-state
    #:race 'Zerg #:enemy-race 'Terran #:frame 5400
    #:minerals 160 #:gas 110 #:supply-used 46 #:supply-cap 66 #:supply-left 20 #:pending-supply 0
    #:workers 34 #:active-bases 2 #:mineral-harvesters 28 #:gas-harvesters 6
    #:army-supply 12 #:enemy-threat-supply 0 #:under-attack? #f #:requires-anti-air? #t
    #:ready-building-counts (hasheq 'hatchery 2 'spawning-pool 1 'extractor 2)
    #:total-building-counts (hasheq 'hatchery 2 'spawning-pool 1 'extractor 2)
    #:unit-counts (hasheq 'drone 34 'queen 2 'zergling 8)
    #:enemy-building-counts (hasheq 'starport 1 'starport-techlab 1)
    #:open-facility-slots (hasheq 'townhall 0 'larva 4))))
(reset-macro-escrow-tracker!)
(define d-l90b-z-lair-pauses-queen
  (step-priority-macro-brain
   (make-macro-world-state
    #:race 'Zerg #:enemy-race 'Terran #:frame 7000
    #:minerals 125 #:gas 85 #:supply-used 46 #:supply-cap 66 #:supply-left 20 #:pending-supply 0
    #:workers 34 #:active-bases 2 #:mineral-harvesters 28 #:gas-harvesters 6
    #:army-supply 12 #:enemy-threat-supply 0 #:under-attack? #f
    #:ready-building-counts (hasheq 'hatchery 2 'spawning-pool 1 'roach-warren 1 'extractor 2)
    #:total-building-counts (hasheq 'hatchery 2 'spawning-pool 1 'roach-warren 1 'extractor 2)
    #:unit-counts (hasheq 'drone 34 'queen 2 'zergling 8)
    #:open-facility-slots (hasheq 'townhall 1 'larva 3))))
(check! (and (not (eq? (macro-brain-decision-saving-for d-l90b-z-lair-busy-hatch) 'lair))
             (not (memq 'lair (macro-brain-decision-scheduled-ids d-l90b-z-lair-busy-hatch)))
             (pair? (macro-brain-decision-scheduled-ids d-l90b-z-lair-busy-hatch))
             (<= (cand-u d-l90b-z-lair-pauses-queen 'queen) 380.0)
             (not (memq 'queen (macro-brain-decision-scheduled-ids d-l90b-z-lair-pauses-queen))))
        (format "11c. Busy Hatchery MUST NOT deadlock Lair escrow & due Lair pauses non-critical Queen: busySav=~a busySched=~s qU=~a qSched=~s"
                (macro-brain-decision-saving-for d-l90b-z-lair-busy-hatch)
                (macro-brain-decision-scheduled-ids d-l90b-z-lair-busy-hatch)
                (cand-u d-l90b-z-lair-pauses-queen 'queen)
                (macro-brain-decision-scheduled-ids d-l90b-z-lair-pauses-queen)))

;; 11d. PvP Natural Nexus Escrow Hysteresis:
;;      Once >= 150M is escrowed for Nexus, a single scout flicker (`under-attack? #t`, threat 1,
;;      `bayesian-rush 0.96`) keeps Nexus committed, while genuine threat (6 supply) or < 2:15 Stargate drops it!
(reset-macro-escrow-tracker!)
(define d-l90b-pvp-nat-commit1
  (step-priority-macro-brain
   (make-macro-world-state
    #:race 'Protoss #:enemy-race 'Protoss #:frame 3360
    #:minerals 220 #:gas 90 #:supply-used 28 #:supply-cap 39 #:supply-left 11 #:pending-supply 0
    #:workers 20 #:active-bases 1 #:mineral-harvesters 14 #:gas-harvesters 6
    #:army-supply 8 #:enemy-threat-supply 0 #:under-attack? #f
    #:ready-building-counts (hasheq 'nexus 1 'pylon 3 'gateway 2 'cybernetics-core 1 'assimilator 2)
    #:total-building-counts (hasheq 'nexus 1 'pylon 3 'gateway 2 'cybernetics-core 1 'assimilator 2)
    #:unit-counts (hasheq 'probe 20 'stalker 3 'zealot 1)
    #:open-facility-slots (hasheq 'townhall 1 'gateway 2))))
(define d-l90b-pvp-nat-hysteresis-hold
  (step-priority-macro-brain
   (make-macro-world-state
    #:race 'Protoss #:enemy-race 'Protoss #:frame 3400
    #:minerals 240 #:gas 100 #:supply-used 28 #:supply-cap 39 #:supply-left 11 #:pending-supply 0
    #:workers 20 #:active-bases 1 #:mineral-harvesters 14 #:gas-harvesters 6
    #:army-supply 8 #:enemy-threat-supply 1 #:under-attack? #t
    #:ready-building-counts (hasheq 'nexus 1 'pylon 3 'gateway 2 'cybernetics-core 1 'assimilator 2)
    #:total-building-counts (hasheq 'nexus 1 'pylon 3 'gateway 2 'cybernetics-core 1 'assimilator 2)
    #:unit-counts (hasheq 'probe 20 'stalker 3 'zealot 1)
    #:enemy-unit-counts (hasheq 'probe 1)
    #:mirror-signals (hasheq 'bayesian-rush 0.96 'win-prob 0.55)
    #:open-facility-slots (hasheq 'townhall 1 'gateway 2))))
(define d-l90b-pvp-nat-real-threat-drop
  (step-priority-macro-brain
   (make-macro-world-state
    #:race 'Protoss #:enemy-race 'Protoss #:frame 3440
    #:minerals 240 #:gas 100 #:supply-used 28 #:supply-cap 39 #:supply-left 11 #:pending-supply 0
    #:workers 20 #:active-bases 1 #:mineral-harvesters 14 #:gas-harvesters 6
    #:army-supply 4 #:enemy-threat-supply 6 #:under-attack? #t
    #:ready-building-counts (hasheq 'nexus 1 'pylon 3 'gateway 2 'cybernetics-core 1 'assimilator 2)
    #:total-building-counts (hasheq 'nexus 1 'pylon 3 'gateway 2 'cybernetics-core 1 'assimilator 2)
    #:unit-counts (hasheq 'probe 20 'stalker 2)
    #:enemy-unit-counts (hasheq 'stalker 3)
    #:open-facility-slots (hasheq 'townhall 1 'gateway 2))))
(check! (and (eq? (macro-brain-decision-saving-for d-l90b-pvp-nat-commit1) 'nexus)
             (eq? (macro-brain-decision-saving-for d-l90b-pvp-nat-hysteresis-hold) 'nexus)
             (not (eq? (macro-brain-decision-saving-for d-l90b-pvp-nat-real-threat-drop) 'nexus)))
        (format "11d. PvP Nat Nexus hysteresis MUST hold through scout flicker & drop on >=4 threat: c1=~a hold=~a drop=~a"
                (macro-brain-decision-saving-for d-l90b-pvp-nat-commit1)
                (macro-brain-decision-saving-for d-l90b-pvp-nat-hysteresis-hold)
                (macro-brain-decision-saving-for d-l90b-pvp-nat-real-threat-drop)))

;; 11e. Early-Cheese Flood Regime Priority:
;;      (1) T vs 6 Lings @ f=2240 blocks CC escrow and builds Bunker/Marine;
;;      (2) P vs 8 Lings @ f=3648 with open GW schedules Zealot over CyberCore;
;;      (3) Z vs 12 Marines @ f=4480 schedules Zergling/BanelingNest over Drone/Queen.
(reset-macro-escrow-tracker!)
(define d-l90b-t-6lings-bunker
  (step-priority-macro-brain
   (make-macro-world-state
    #:race 'Terran #:enemy-race 'Zerg #:frame 2240
    #:minerals 230 #:gas 40 #:supply-used 20 #:supply-cap 31 #:supply-left 11 #:pending-supply 0
    #:workers 18 #:active-bases 1 #:mineral-harvesters 15 #:gas-harvesters 3
    #:army-supply 1 #:enemy-threat-supply 3 #:under-attack? #f
    #:ready-building-counts (hasheq 'command-center 1 'supply-depot 2 'barracks 1 'refinery 1)
    #:total-building-counts (hasheq 'command-center 1 'supply-depot 2 'barracks 1 'refinery 1)
    #:unit-counts (hasheq 'scv 18 'marine 1)
    #:enemy-unit-counts (hasheq 'zergling 6)
    #:enemy-building-counts (hasheq 'spawning-pool 1 'hatchery 1)
    #:open-facility-slots (hasheq 'townhall 1 'barracks 1))))
(reset-macro-escrow-tracker!)
(define d-l90b-p-lings-zealot-over-cyber
  (step-priority-macro-brain
   (make-macro-world-state
    #:race 'Protoss #:enemy-race 'Zerg #:frame 3648
    #:minerals 180 #:gas 60 #:supply-used 22 #:supply-cap 31 #:supply-left 9 #:pending-supply 0
    #:workers 16 #:active-bases 1 #:mineral-harvesters 13 #:gas-harvesters 3
    #:army-supply 4 #:enemy-threat-supply 6 #:under-attack? #t
    #:ready-building-counts (hasheq 'nexus 1 'pylon 3 'gateway 2 'assimilator 1)
    #:total-building-counts (hasheq 'nexus 1 'pylon 3 'gateway 2 'assimilator 1)
    #:unit-counts (hasheq 'probe 16 'zealot 2)
    #:enemy-unit-counts (hasheq 'zergling 8)
    #:open-facility-slots (hasheq 'townhall 1 'gateway 1))))
(reset-macro-escrow-tracker!)
(define d-l90b-z-12marines-ling-bane
  (step-priority-macro-brain
   (make-macro-world-state
    #:race 'Zerg #:enemy-race 'Terran #:frame 4480
    #:minerals 200 #:gas 75 #:supply-used 34 #:supply-cap 52 #:supply-left 18 #:pending-supply 0
    #:workers 26 #:active-bases 2 #:mineral-harvesters 23 #:gas-harvesters 3
    #:army-supply 4 #:enemy-threat-supply 12 #:under-attack? #f
    #:ready-building-counts (hasheq 'hatchery 2 'spawning-pool 1 'extractor 1)
    #:total-building-counts (hasheq 'hatchery 2 'spawning-pool 1 'extractor 1)
    #:unit-counts (hasheq 'drone 26 'queen 2 'zergling 4)
    #:enemy-unit-counts (hasheq 'marine 12)
    #:open-facility-slots (hasheq 'townhall 2 'larva 4))))
(check! (and (not (eq? (macro-brain-decision-saving-for d-l90b-t-6lings-bunker) 'command-center))
             (not (not (memq 'bunker (macro-brain-decision-scheduled-ids d-l90b-t-6lings-bunker))))
             (not (not (memq 'zealot (macro-brain-decision-scheduled-ids d-l90b-p-lings-zealot-over-cyber))))
             (not (memq 'cybernetics-core (macro-brain-decision-scheduled-ids d-l90b-p-lings-zealot-over-cyber)))
             (not (not (memq 'baneling-nest (macro-brain-decision-scheduled-ids d-l90b-z-12marines-ling-bane))))
             (not (not (memq 'zergling (macro-brain-decision-scheduled-ids d-l90b-z-12marines-ling-bane))))
             (<= (cand-u d-l90b-z-12marines-ling-bane 'drone) 155.0))
        (format "11e. Early-cheese flood priority failed: tSav=~a tSched=~s | pSched=~s | zSched=~s dU=~a"
                (macro-brain-decision-saving-for d-l90b-t-6lings-bunker)
                (macro-brain-decision-scheduled-ids d-l90b-t-6lings-bunker)
                (macro-brain-decision-scheduled-ids d-l90b-p-lings-zealot-over-cyber)
                (macro-brain-decision-scheduled-ids d-l90b-z-12marines-ling-bane)
                (cand-u d-l90b-z-12marines-ling-bane 'drone)))

;; 11f. Zerg Midgame Supply Block Fix:
;;      (1) At raw-supply-left <= 2 (`74/76`), block Overseer/Extractor preemption & schedule Overlord@1350;
;;      (2) On 3 bases at `76/76` with 1 Overlord pending (`0 + 8 = 8 <= 3 * 3`), keep Overlord@1350 active!
(reset-macro-escrow-tracker!)
(define d-l90b-z-tight-sup-no-preempt
  (step-priority-macro-brain
   (make-macro-world-state
    #:race 'Zerg #:enemy-race 'Protoss #:frame 8400
    #:minerals 130 #:gas 90 #:supply-used 74 #:supply-cap 76 #:supply-left 2 #:pending-supply 0
    #:workers 48 #:active-bases 3 #:mineral-harvesters 40 #:gas-harvesters 8
    #:army-supply 26 #:enemy-threat-supply 12 #:under-attack? #f #:requires-detection? #t
    #:ready-building-counts (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'roach-warren 1 'extractor 3)
    #:total-building-counts (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'roach-warren 1 'extractor 3)
    #:unit-counts (hasheq 'drone 48 'queen 4 'overlord 8 'roach 10 'zergling 8)
    #:enemy-unit-counts (hasheq 'dark-templar 1)
    #:open-facility-slots (hasheq 'townhall 3 'larva 5))))
(reset-macro-escrow-tracker!)
(define d-l90b-z-3base-wave-ov-active
  (step-priority-macro-brain
   (make-macro-world-state
    #:race 'Zerg #:enemy-race 'Terran #:frame 8600
    #:minerals 160 #:gas 80 #:supply-used 76 #:supply-cap 76 #:supply-left 0 #:pending-supply 1
    #:workers 50 #:active-bases 3 #:mineral-harvesters 42 #:gas-harvesters 8
    #:army-supply 26 #:enemy-threat-supply 0 #:under-attack? #f
    #:ready-building-counts (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'roach-warren 1 'extractor 3)
    #:total-building-counts (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'roach-warren 1 'extractor 3)
    #:unit-counts (hasheq 'drone 50 'queen 4 'overlord 8 'roach 10 'zergling 8)
    #:open-facility-slots (hasheq 'townhall 3 'larva 6))))
(check! (and (>= (cand-u d-l90b-z-tight-sup-no-preempt 'overlord) 1350.0)
             (not (not (memq 'overlord (macro-brain-decision-scheduled-ids d-l90b-z-tight-sup-no-preempt))))
             (<= (cand-u d-l90b-z-tight-sup-no-preempt 'overseer) 300.0)
             (not (memq 'overseer (macro-brain-decision-scheduled-ids d-l90b-z-tight-sup-no-preempt)))
             (not (memq 'extractor (macro-brain-decision-scheduled-ids d-l90b-z-tight-sup-no-preempt)))
             (>= (cand-u d-l90b-z-3base-wave-ov-active 'overlord) 1350.0)
             (not (not (memq 'overlord (macro-brain-decision-scheduled-ids d-l90b-z-3base-wave-ov-active)))))
        (format "11f. Zerg midgame supply fix failed: tightOv=~a tightOvs=~a tightSched=~s | waveOv=~a waveSched=~s"
                (cand-u d-l90b-z-tight-sup-no-preempt 'overlord)
                (cand-u d-l90b-z-tight-sup-no-preempt 'overseer)
                (macro-brain-decision-scheduled-ids d-l90b-z-tight-sup-no-preempt)
                (cand-u d-l90b-z-3base-wave-ov-active 'overlord)
                (macro-brain-decision-scheduled-ids d-l90b-z-3base-wave-ov-active)))

;; =============================================================================
;; Group 12: Loop 91 Wave 3C Live-Audit Regression Guards (#3237)
;; =============================================================================

;; 12a. Terran TvZ Early-Wall Calm vs Scouting Lings (no 3-Bunker panic on 3-5 Lings!):
;;      (1) Walled 2-base Terran at f=3972 vs 3 non-attacking Zerglings stays calm (no bunker@910);
;;      (2) Walled 2-base Terran at f=4032 vs 5 non-attacking Zerglings on 2 Hatch stays calm;
;;      (3) Same walled Terran under active attack (`under-attack? #t`) STILL builds bunker!
(reset-macro-escrow-tracker!)
(define d-l91-t-walled-3lings-calm
  (step-priority-macro-brain
   (make-macro-world-state
    #:race 'Terran #:enemy-race 'Zerg #:frame 3972
    #:minerals 160 #:gas 100 #:supply-used 34 #:supply-cap 46 #:supply-left 12 #:pending-supply 0
    #:workers 26 #:active-bases 2 #:mineral-harvesters 20 #:gas-harvesters 6
    #:army-supply 4 #:enemy-threat-supply 1.5 #:under-attack? #f
    #:ready-building-counts (hasheq 'command-center 1 'orbital-command 1 'supply-depot 2 'barracks 1 'refinery 1)
    #:total-building-counts (hasheq 'command-center 1 'orbital-command 1 'supply-depot 2 'barracks 1 'refinery 1)
    #:unit-counts (hasheq 'scv 26 'marine 1 'reaper 1)
    #:enemy-unit-counts (hasheq 'zergling 3)
    #:enemy-building-counts (hasheq 'hatchery 2 'spawning-pool 1)
    #:open-facility-slots (hasheq 'townhall 2 'barracks 1))))
(reset-macro-escrow-tracker!)
(define d-l91-t-walled-5lings-calm
  (step-priority-macro-brain
   (make-macro-world-state
    #:race 'Terran #:enemy-race 'Zerg #:frame 4032
    #:minerals 170 #:gas 105 #:supply-used 36 #:supply-cap 46 #:supply-left 10 #:pending-supply 0
    #:workers 28 #:active-bases 2 #:mineral-harvesters 22 #:gas-harvesters 6
    #:army-supply 4 #:enemy-threat-supply 2.5 #:under-attack? #f
    #:ready-building-counts (hasheq 'command-center 1 'orbital-command 1 'supply-depot 2 'barracks 1 'refinery 1)
    #:total-building-counts (hasheq 'command-center 1 'orbital-command 1 'supply-depot 2 'barracks 1 'refinery 1)
    #:unit-counts (hasheq 'scv 28 'marine 1 'reaper 1)
    #:enemy-unit-counts (hasheq 'zergling 5)
    #:enemy-building-counts (hasheq 'hatchery 2 'spawning-pool 1)
    #:open-facility-slots (hasheq 'townhall 2 'barracks 1))))
(reset-macro-escrow-tracker!)
(define d-l91-t-walled-under-attack-bunker
  (step-priority-macro-brain
   (make-macro-world-state
    #:race 'Terran #:enemy-race 'Zerg #:frame 3972
    #:minerals 160 #:gas 40 #:supply-used 30 #:supply-cap 46 #:supply-left 16 #:pending-supply 0
    #:workers 24 #:active-bases 2 #:mineral-harvesters 18 #:gas-harvesters 6
    #:army-supply 2 #:enemy-threat-supply 4.0 #:under-attack? #t
    #:ready-building-counts (hasheq 'command-center 1 'orbital-command 1 'supply-depot 2 'barracks 1 'refinery 1)
    #:total-building-counts (hasheq 'command-center 1 'orbital-command 1 'supply-depot 2 'barracks 1 'refinery 1)
    #:unit-counts (hasheq 'scv 24 'marine 1 'reaper 1)
    #:enemy-unit-counts (hasheq 'zergling 6)
    #:enemy-building-counts (hasheq 'hatchery 2 'spawning-pool 1)
    #:open-facility-slots (hasheq 'townhall 2 'barracks 1))))
(check! (and (not (eq? (macro-brain-decision-saving-for d-l91-t-walled-3lings-calm) 'bunker))
             (not (memq 'bunker (macro-brain-decision-scheduled-ids d-l91-t-walled-3lings-calm)))
             (< (cand-u d-l91-t-walled-3lings-calm 'bunker) 900.0)
             (not (eq? (macro-brain-decision-saving-for d-l91-t-walled-5lings-calm) 'bunker))
             (not (memq 'bunker (macro-brain-decision-scheduled-ids d-l91-t-walled-5lings-calm)))
             (< (cand-u d-l91-t-walled-5lings-calm 'bunker) 900.0)
             (not (not (memq 'bunker (macro-brain-decision-scheduled-ids d-l91-t-walled-under-attack-bunker)))))
        (format "12a. Walled TvZ MUST stay calm vs 3-5 scouting Lings & still build Bunker under attack: 3L(sav=~a sched=~s bU=~a) 5L(sav=~a sched=~s bU=~a) atk(sched=~s)"
                (macro-brain-decision-saving-for d-l91-t-walled-3lings-calm)
                (macro-brain-decision-scheduled-ids d-l91-t-walled-3lings-calm)
                (cand-u d-l91-t-walled-3lings-calm 'bunker)
                (macro-brain-decision-saving-for d-l91-t-walled-5lings-calm)
                (macro-brain-decision-scheduled-ids d-l91-t-walled-5lings-calm)
                (cand-u d-l91-t-walled-5lings-calm 'bunker)
                (macro-brain-decision-scheduled-ids d-l91-t-walled-under-attack-bunker)))

;; 12b. Zerg Infestation Pit No Ordinary-AA Bleed & Strict == 0 Singleton Guard:
;;      (1) Vs non-capital Protoss air (Oracle/Phoenix/VoidRay, 0 Corruptors, 0 HydraDen),
;;          Zerg MUST NOT schedule or elevate infestation-pit ahead of hydralisk-den;
;;      (2) With infestation-pit already in progress (in-progress-tech-etas OR total=1),
;;          Zerg MUST NEVER schedule a 2nd infestation-pit even with >= 6 Corruptors vs Tempests!
(reset-macro-escrow-tracker!)
(define d-l91-z-noncap-air-no-pit
  (step-priority-macro-brain
   (make-macro-world-state
    #:race 'Zerg #:enemy-race 'Protoss #:frame 7200
    #:minerals 220 #:gas 180 #:supply-used 68 #:supply-cap 82 #:supply-left 14 #:pending-supply 0
    #:workers 46 #:active-bases 3 #:mineral-harvesters 34 #:gas-harvesters 12
    #:army-supply 22 #:enemy-threat-supply 10 #:under-attack? #f #:requires-anti-air? #t
    #:ready-building-counts (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'roach-warren 1 'extractor 4)
    #:total-building-counts (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'roach-warren 1 'extractor 4)
    #:unit-counts (hasheq 'drone 46 'queen 4 'roach 8 'zergling 8)
    #:enemy-unit-counts (hasheq 'phoenix 3 'oracle 1 'void-ray 2)
    #:enemy-building-counts (hasheq 'nexus 2 'stargate 2)
    #:open-facility-slots (hasheq 'townhall 3 'larva 5))))
(reset-macro-escrow-tracker!)
(define d-l91-z-cap-air-no-double-pit-eta
  (step-priority-macro-brain
   (make-macro-world-state
    #:race 'Zerg #:enemy-race 'Protoss #:frame 11800
    #:minerals 450 #:gas 350 #:supply-used 110 #:supply-cap 130 #:supply-left 20 #:pending-supply 0
    #:workers 64 #:active-bases 4 #:mineral-harvesters 48 #:gas-harvesters 16
    #:army-supply 46 #:enemy-threat-supply 20 #:under-attack? #f #:requires-anti-air? #t
    #:ready-building-counts (hasheq 'hatchery 3 'lair 1 'spawning-pool 1 'spire 1 'extractor 6)
    #:total-building-counts (hasheq 'hatchery 3 'lair 1 'spawning-pool 1 'spire 1 'extractor 6)
    #:unit-counts (hasheq 'drone 64 'queen 4 'corruptor 8 'roach 10)
    #:enemy-unit-counts (hasheq 'tempest 4 'carrier 2)
    #:enemy-building-counts (hasheq 'nexus 3 'stargate 2 'fleet-beacon 1)
    #:open-facility-slots (hasheq 'townhall 4 'larva 6 'spire 1))
   #:in-progress-tech-etas (hasheq 'infestation-pit 22.0)))
(check! (and (not (memq 'infestation-pit (macro-brain-decision-scheduled-ids d-l91-z-noncap-air-no-pit)))
             (not (eq? (macro-brain-decision-saving-for d-l91-z-noncap-air-no-pit) 'infestation-pit))
             (or (memq 'hydralisk-den (macro-brain-decision-scheduled-ids d-l91-z-noncap-air-no-pit))
                 (>= (cand-u d-l91-z-noncap-air-no-pit 'hydralisk-den) (cand-u d-l91-z-noncap-air-no-pit 'infestation-pit)))
             (not (memq 'infestation-pit (macro-brain-decision-scheduled-ids d-l91-z-cap-air-no-double-pit-eta)))
             (not (eq? (macro-brain-decision-saving-for d-l91-z-cap-air-no-double-pit-eta) 'infestation-pit)))
        (format "12b. Zerg infestation-pit MUST NOT bleed on non-cap AA or double-build when in-progress: noncap(sched=~s sav=~a hdU=~a pitU=~a) eta(sched=~s sav=~a)"
                (macro-brain-decision-scheduled-ids d-l91-z-noncap-air-no-pit)
                (macro-brain-decision-saving-for d-l91-z-noncap-air-no-pit)
                (cand-u d-l91-z-noncap-air-no-pit 'hydralisk-den)
                (cand-u d-l91-z-noncap-air-no-pit 'infestation-pit)
                (macro-brain-decision-scheduled-ids d-l91-z-cap-air-no-double-pit-eta)
                (macro-brain-decision-saving-for d-l91-z-cap-air-no-double-pit-eta)))

(printf "l90-pmb-pass2-collapse-test: ~a/~a passed (~a failed)\n"
        pass-count (+ pass-count fail-count) fail-count)
(unless (= fail-count 0)
  (exit 1))
