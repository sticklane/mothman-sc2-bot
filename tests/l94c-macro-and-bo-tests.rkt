#lang racket/base

;; =============================================================================
;; Loop 94C Macro Brain & Build Order Unit Test Suite (`tests/l94c-macro-and-bo-tests.rkt`)
;;
;; Verifies Loop 94C Lane 4 fixes:
;;   1. ZvT BO (`lib/build-orders/zvt-16-hatch-macro-roach-ravager.rkt`): restores
;;      249.7s Roach Warren + Glial Reconstitution + Roach/Ravager benchmarks ahead
;;      of Baneling Nest while keeping +1 Melee and Hive Seismic Spines.
;;   2. Terran 1-base recovery (`lib/priority-macro-brain.rkt`): `midgame-1base-natural-due?`
;;      and `late-1base-commit-expand-due?` require >= 18 workers and yield while
;;      contained by ground static-defense proxy (< 2 Siege Tanks), so 17-SCV
;;      Cannon-Rush recovery is never starved by a 400M CC escrow at u=910.0.
;;   3. PvP early Stargate/Phoenix response (`lib/priority-macro-brain.rkt`):
;;      scouting enemy Stargate on 2 bases or >= 2 Phoenixes unlocks Twilight/Blink,
;;      counter-Stargate/Phoenix, and Shield Battery while deferring blind slow
;;      Forge and Robotics Bay (preserving 1-base peaceful Natural Nexus).
;; =============================================================================

(require racket/list
         racket/format
         "../lib/sc2-types.rkt"
         "../lib/econ-ledger.rkt"
         "../lib/build-orders/zvt-16-hatch-macro-roach-ravager.rkt"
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

(define (decision-trace dec)
  (define sched (macro-brain-decision-priority-schedule dec))
  (define cat-ht (and (priority-schedule-result? sched)
                      (priority-schedule-result-category-utilities sched)))
  (if (hash? cat-ht) (hash-ref cat-ht 'decision-trace '()) '()))

(define (cand-u dec sym)
  (define hit (findf (lambda (e) (eq? (priority-decision-entry-id e) sym))
                     (decision-trace dec)))
  (if hit (priority-decision-entry-utility-score hit) -1.0))

(define (scheduled-syms dec)
  (macro-brain-decision-scheduled-ids dec))

(printf "=== Loop 94C Macro Brain & Build Order Tests ===\n")

;; =============================================================================
;; 1. ZvT Build Order: Restored 249.7s Roach Warren + Roach/Ravager Core
;; =============================================================================
(let ()
  (define zvt-steps (build-order-spec-steps ZvT-BUILD-ORDER))
  (define zvt-syms (map pro-bo-goal-target-sym zvt-steps))
  (define rw-step (findf (lambda (g) (eq? (pro-bo-goal-target-sym g) 'roach-warren)) zvt-steps))
  (define bn-step (findf (lambda (g) (eq? (pro-bo-goal-target-sym g) 'baneling-nest)) zvt-steps))
  (define bench-syms (map pro-unit-timing-unit-sym ZvT-UNIT-BENCHMARKS))
  (check! (and rw-step bn-step
               (<= (pro-bo-goal-target-sec rw-step) 255.0)
               (< (pro-bo-goal-target-sec rw-step) (pro-bo-goal-target-sec bn-step))
               (not (not (memq 'glial-reconstitution zvt-syms)))
               (not (not (memq 'zerg-melee-weapons-1 zvt-syms)))
               (not (not (memq 'seismic-spines zvt-syms)))
               (not (not (memq 'roach bench-syms)))
               (not (not (memq 'ravager bench-syms))))
          (format "1a. ZvT BO restores 249.7s Roach Warren before BaneNest + Roach/Ravager benchmarks + Melee1/SeismicSpines (rw=~a bn=~a)"
                  (and rw-step (pro-bo-goal-target-sec rw-step))
                  (and bn-step (pro-bo-goal-target-sec bn-step))))

  ;; 1b: 3-base ZvT at 4:15 (5712f, 38 sup) schedules roach-warren ahead of baneling-nest!
  (reset-macro-escrow-tracker!)
  (define d1b
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Zerg #:enemy-race 'Terran #:frame 5712
      #:minerals 180 #:gas 60 #:supply-used 40 #:supply-cap 66 #:supply-left 26 #:pending-supply 0
      #:workers 32 #:active-bases 3 #:mineral-harvesters 26 #:gas-harvesters 6
      #:army-supply 8 #:enemy-threat-supply 0 #:under-attack? #f
      #:ready-building-counts (hasheq 'hatchery 3 'spawning-pool 1 'extractor 2)
      #:total-building-counts (hasheq 'hatchery 3 'spawning-pool 1 'extractor 2)
      #:unit-counts (hasheq 'drone 32 'queen 4 'zergling 4 'overlord 6)
      #:researched-upgrades '(metabolic-boost)
      #:open-facility-slots (hasheq 'townhall 3 'larva 4))))
  (check! (and (not (not (memq 'roach-warren (scheduled-syms d1b))))
               (not (memq 'baneling-nest (scheduled-syms d1b))))
          (format "1b. 3-base ZvT at 4:15 schedules roach-warren ahead of baneling-nest (sched=~s rw=~a bn=~a)"
                  (scheduled-syms d1b) (cand-u d1b 'roach-warren) (cand-u d1b 'baneling-nest))))

;; =============================================================================
;; 2. Terran 1-Base Recovery: Gate midgame-1base-natural-due? & late-1base-commit
;; =============================================================================
(let ()
  ;; 2a: Exact T vs Creepy q2087 state (f=7480, 17 SCVs, 55M/40G, 0 Tanks, Cannon=2):
  ;;     MUST NOT lock 400M command-center escrow at 910.0!
  (reset-macro-escrow-tracker!)
  (define d2a
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Terran #:enemy-race 'Protoss #:frame 7480
      #:minerals 55 #:gas 40 #:supply-used 27 #:supply-cap 39 #:supply-left 12 #:pending-supply 0
      #:workers 17 #:active-bases 1 #:mineral-harvesters 11 #:gas-harvesters 6
      #:army-supply 10 #:enemy-threat-supply 4 #:under-attack? #f
      #:ready-building-counts (hasheq 'command-center 1 'supply-depot 3 'barracks 1 'bunker 1 'factory 1 'refinery 2)
      #:total-building-counts (hasheq 'command-center 1 'supply-depot 3 'barracks 1 'bunker 1 'factory 1 'refinery 2)
      #:unit-counts (hasheq 'scv 17 'marine 10)
      #:enemy-building-counts (hasheq 'photon-cannon 2 'pylon 2 'gateway 1)
      #:open-facility-slots (hasheq 'townhall 1 'barracks 1 'factory 1)
      #:mirror-signals (hasheq 'proxy-all-in-posterior 0.80))))
  (check! (and (not (eq? (macro-brain-decision-saving-for d2a) 'command-center))
               (< (cand-u d2a 'command-center) 900.0)
               (not (not (memq 'factory-techlab (scheduled-syms d2a)))))
          (format "2a. 17-SCV Cannon Rush recovery (f=7480) never locks 910.0 CC escrow and schedules FacTL (sav=~s sched=~s cc=~a)"
                  (macro-brain-decision-saving-for d2a) (scheduled-syms d2a) (cand-u d2a 'command-center)))

  ;; 2b: Even with 20 SCVs (>=18), 1-base Terran with only 1 Tank (<2) under Cannon Rush holds CC!
  (reset-macro-escrow-tracker!)
  (define d2b
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Terran #:enemy-race 'Protoss #:frame 7480
      #:minerals 180 #:gas 130 #:supply-used 33 #:supply-cap 47 #:supply-left 14 #:pending-supply 0
      #:workers 20 #:active-bases 1 #:mineral-harvesters 14 #:gas-harvesters 6
      #:army-supply 13 #:enemy-threat-supply 4 #:under-attack? #f
      #:ready-building-counts (hasheq 'orbital-command 1 'supply-depot 4 'barracks 1 'bunker 1 'factory 1 'factory-techlab 1 'refinery 2)
      #:total-building-counts (hasheq 'orbital-command 1 'supply-depot 4 'barracks 1 'bunker 1 'factory 1 'factory-techlab 1 'refinery 2)
      #:unit-counts (hasheq 'scv 20 'marine 10 'siege-tank 1)
      #:enemy-building-counts (hasheq 'photon-cannon 2 'pylon 2)
      #:open-facility-slots (hasheq 'townhall 1 'barracks 1 'factory 1)
      #:mirror-signals (hasheq 'proxy-all-in-posterior 0.80))))
  (reset-macro-escrow-tracker!)
  (define d2b-sav
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Terran #:enemy-race 'Protoss #:frame 7480
      #:minerals 110 #:gas 95 #:supply-used 33 #:supply-cap 47 #:supply-left 14 #:pending-supply 0
      #:workers 20 #:active-bases 1 #:mineral-harvesters 14 #:gas-harvesters 6
      #:army-supply 13 #:enemy-threat-supply 4 #:under-attack? #f
      #:ready-building-counts (hasheq 'orbital-command 1 'supply-depot 4 'barracks 1 'bunker 1 'factory 1 'factory-techlab 1 'refinery 2)
      #:total-building-counts (hasheq 'orbital-command 1 'supply-depot 4 'barracks 1 'bunker 1 'factory 1 'factory-techlab 1 'refinery 2)
      #:unit-counts (hasheq 'scv 20 'marine 10 'siege-tank 1)
      #:enemy-building-counts (hasheq 'photon-cannon 2 'pylon 2)
      #:open-facility-slots (hasheq 'townhall 1 'barracks 1 'factory 1)
      #:mirror-signals (hasheq 'proxy-all-in-posterior 0.80))))
  (check! (and (< (cand-u d2b 'command-center) 550.0)
               (not (not (memq 'siege-tank (scheduled-syms d2b))))
               (eq? (macro-brain-decision-saving-for d2b-sav) 'siege-tank))
          (format "2b. 20-SCV Cannon Rush with 1 Tank (<2) trains/escrows Tank #2 instead of 910.0 CC escrow (sched=~s cc=~a lowSav=~s)"
                  (scheduled-syms d2b) (cand-u d2b 'command-center)
                  (macro-brain-decision-saving-for d2b-sav)))

  ;; 2c: Crippled 17-SCV 1-base Terran (no Cannons) does not starve SCV behind 910.0 CC escrow!
  (reset-macro-escrow-tracker!)
  (define d2c
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Terran #:enemy-race 'Protoss #:frame 7480
      #:minerals 60 #:gas 40 #:supply-used 27 #:supply-cap 39 #:supply-left 12 #:pending-supply 0
      #:workers 17 #:active-bases 1 #:mineral-harvesters 11 #:gas-harvesters 6
      #:army-supply 10 #:enemy-threat-supply 0 #:under-attack? #f
      #:ready-building-counts (hasheq 'orbital-command 1 'supply-depot 3 'barracks 1 'factory 1 'refinery 2)
      #:total-building-counts (hasheq 'orbital-command 1 'supply-depot 3 'barracks 1 'factory 1 'refinery 2)
      #:unit-counts (hasheq 'scv 17 'marine 10)
      #:open-facility-slots (hasheq 'townhall 1 'barracks 1 'factory 1))))
  (check! (and (< (cand-u d2c 'command-center) 900.0)
               (not (not (memq 'scv (scheduled-syms d2c)))))
          (format "2c. Crippled 17-SCV 1-base Terran schedules SCV instead of 910.0 CC escrow (sav=~s sched=~s cc=~a)"
                  (macro-brain-decision-saving-for d2c) (scheduled-syms d2c) (cand-u d2c 'command-center)))

  ;; 2d: Control - 20-SCV 1-base Terran with >= 2 Siege Tanks breaks out and escrows Natural CC@910!
  (reset-macro-escrow-tracker!)
  (define d2d
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Terran #:enemy-race 'Protoss #:frame 7480
      #:minerals 220 #:gas 80 #:supply-used 36 #:supply-cap 47 #:supply-left 11 #:pending-supply 0
      #:workers 20 #:active-bases 1 #:mineral-harvesters 14 #:gas-harvesters 6
      #:army-supply 16 #:enemy-threat-supply 0 #:under-attack? #f
      #:ready-building-counts (hasheq 'orbital-command 1 'supply-depot 4 'barracks 1 'bunker 1 'factory 1 'factory-techlab 1 'refinery 2)
      #:total-building-counts (hasheq 'orbital-command 1 'supply-depot 4 'barracks 1 'bunker 1 'factory 1 'factory-techlab 1 'refinery 2)
      #:unit-counts (hasheq 'scv 20 'marine 10 'siege-tank 2)
      #:enemy-building-counts (hasheq 'photon-cannon 1 'pylon 1)
      #:open-facility-slots (hasheq 'townhall 1 'barracks 1 'factory 1))))
  (check! (and (>= (cand-u d2d 'command-center) 910.0)
               (eq? (macro-brain-decision-saving-for d2d) 'command-center))
          (format "2d. Control: 20-SCV 1-base Terran with 2 Siege Tanks unlocks 910.0 Natural CC escrow (sav=~s cc=~a)"
                  (macro-brain-decision-saving-for d2d) (cand-u d2d 'command-center))))

;; =============================================================================
;; 3. PvP Early Stargate / Phoenix Response
;; =============================================================================
(let ()
  ;; 3a: 2-base PvP scouting enemy Stargate (0 Phoenixes yet, 4 Stalkers, 200M/160G):
  ;;     unlocks Twilight Council + Stargate + Battery ahead of blind slow Forge & Robotics Bay!
  (reset-macro-escrow-tracker!)
  (define d3a
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Protoss #:enemy-race 'Protoss #:frame 5200
      #:minerals 200 #:gas 160 #:supply-used 42 #:supply-cap 55 #:supply-left 13 #:pending-supply 0
      #:workers 30 #:active-bases 2 #:mineral-harvesters 20 #:gas-harvesters 10
      #:army-supply 12 #:enemy-threat-supply 6 #:under-attack? #f
      #:ready-building-counts (hasheq 'nexus 2 'pylon 6 'gateway 4 'cybernetics-core 1 'robotics-facility 1 'assimilator 3)
      #:total-building-counts (hasheq 'nexus 2 'pylon 6 'gateway 4 'cybernetics-core 1 'robotics-facility 1 'assimilator 3)
      #:unit-counts (hasheq 'probe 30 'stalker 4 'immortal 1)
      #:enemy-building-counts (hasheq 'nexus 2 'stargate 1)
      #:open-facility-slots (hasheq 'townhall 2 'gateway 2 'robotics-facility 1))))
  (check! (and (>= (cand-u d3a 'twilight-council) 844.0)
               (>= (cand-u d3a 'stargate) 843.0)
               (>= (cand-u d3a 'shield-battery) 842.0)
               (<= (cand-u d3a 'forge) 360.0)
               (<= (cand-u d3a 'robotics-bay) 360.0)
               (not (memq 'forge (scheduled-syms d3a)))
               (not (memq 'robotics-bay (scheduled-syms d3a))))
          (format "3a. 2-base PvP vs scouted enemy Stargate boosts Twilight@>=844/SG@>=843/Battery@>=842 and defers Forge/RoboBay (sched=~s tw=~a sg=~a bat=~a fg=~a rb=~a)"
                  (scheduled-syms d3a) (cand-u d3a 'twilight-council) (cand-u d3a 'stargate)
                  (cand-u d3a 'shield-battery) (cand-u d3a 'forge) (cand-u d3a 'robotics-bay)))

  ;; 3b: 2-base PvP vs 3 Phoenixes with Twilight ready -> prioritizes Blink@>=845 ahead of Stalker/Forge!
  (reset-macro-escrow-tracker!)
  (define d3b
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Protoss #:enemy-race 'Protoss #:frame 6000
      #:minerals 200 #:gas 160 #:supply-used 48 #:supply-cap 63 #:supply-left 15 #:pending-supply 0
      #:workers 34 #:active-bases 2 #:mineral-harvesters 22 #:gas-harvesters 12
      #:army-supply 14 #:enemy-threat-supply 10 #:under-attack? #t
      #:ready-building-counts (hasheq 'nexus 2 'pylon 7 'gateway 4 'cybernetics-core 1 'twilight-council 1 'shield-battery 1 'robotics-facility 1 'assimilator 4)
      #:total-building-counts (hasheq 'nexus 2 'pylon 7 'gateway 4 'cybernetics-core 1 'twilight-council 1 'shield-battery 1 'robotics-facility 1 'assimilator 4)
      #:unit-counts (hasheq 'probe 34 'stalker 5 'immortal 1)
      #:enemy-unit-counts (hasheq 'phoenix 3 'stalker 4)
      #:enemy-building-counts (hasheq 'nexus 2 'stargate 1)
      #:open-facility-slots (hasheq 'townhall 2 'gateway 2 'twilight-council 1))))
  (check! (and (not (not (memq 'blink (scheduled-syms d3b))))
               (>= (cand-u d3b 'blink) 845.0)
               (<= (cand-u d3b 'forge) 360.0)
               (<= (cand-u d3b 'robotics-bay) 360.0))
          (format "3b. 2-base PvP vs 3 Phoenixes schedules blink@>=845 and defers Forge/RoboBay (sched=~s blk=~a fg=~a rb=~a)"
                  (scheduled-syms d3b) (cand-u d3b 'blink) (cand-u d3b 'forge) (cand-u d3b 'robotics-bay)))

  ;; 3c: 2-base PvP vs 3 Phoenixes with Stargate ready -> trains counter-Phoenix@>=846!
  (reset-macro-escrow-tracker!)
  (define d3c
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Protoss #:enemy-race 'Protoss #:frame 6400
      #:minerals 200 #:gas 120 #:supply-used 52 #:supply-cap 71 #:supply-left 19 #:pending-supply 0
      #:workers 36 #:active-bases 2 #:mineral-harvesters 24 #:gas-harvesters 12
      #:army-supply 16 #:enemy-threat-supply 10 #:under-attack? #t
      #:ready-building-counts (hasheq 'nexus 2 'pylon 8 'gateway 4 'cybernetics-core 1 'twilight-council 1 'stargate 1 'shield-battery 2 'assimilator 4)
      #:total-building-counts (hasheq 'nexus 2 'pylon 8 'gateway 4 'cybernetics-core 1 'twilight-council 1 'stargate 1 'shield-battery 2 'assimilator 4)
      #:unit-counts (hasheq 'probe 36 'stalker 6 'phoenix 1)
      #:researched-upgrades '(blink)
      #:enemy-unit-counts (hasheq 'phoenix 3 'stalker 4)
      #:enemy-building-counts (hasheq 'nexus 2 'stargate 1)
      #:open-facility-slots (hasheq 'townhall 2 'gateway 2 'stargate 1))))
  (check! (and (not (not (memq 'phoenix (scheduled-syms d3c))))
               (>= (cand-u d3c 'phoenix) 846.0))
          (format "3c. 2-base PvP vs 3 Phoenixes with Stargate ready schedules counter-phoenix@>=846 (sched=~s phx=~a)"
                  (scheduled-syms d3c) (cand-u d3c 'phoenix)))

  ;; 3d: Control - 1-base peaceful PvP at 2:40 scouting enemy home Stargate (0 Phoenixes) STILL commits Nat Nexus!
  (reset-macro-escrow-tracker!)
  (define d3d
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Protoss #:enemy-race 'Protoss #:frame 3600
      #:minerals 260 #:gas 110 #:supply-used 28 #:supply-cap 39 #:supply-left 11 #:pending-supply 0
      #:workers 20 #:active-bases 1 #:mineral-harvesters 14 #:gas-harvesters 6
      #:army-supply 8 #:enemy-threat-supply 0 #:under-attack? #f
      #:ready-building-counts (hasheq 'nexus 1 'pylon 3 'gateway 2 'cybernetics-core 1 'assimilator 2)
      #:total-building-counts (hasheq 'nexus 1 'pylon 3 'gateway 2 'cybernetics-core 1 'assimilator 2)
      #:unit-counts (hasheq 'probe 20 'stalker 3 'zealot 1)
      #:enemy-building-counts (hasheq 'nexus 1 'stargate 1 'photon-cannon 1)
      #:mirror-signals (hasheq 'bayesian-rush 0.91 'win-prob 0.85)
      #:open-facility-slots (hasheq 'townhall 1 'gateway 2 'worker 1))))
  (check! (and (eq? (macro-brain-decision-saving-for d3d) 'nexus)
               (>= (cand-u d3d 'nexus) 740.0))
          (format "3d. Control: 1-base peaceful PvP scouting home Stargate still commits Nat Nexus@>=740 (sav=~s nex=~a)"
                  (macro-brain-decision-saving-for d3d) (cand-u d3d 'nexus))))

(printf "\n=== Loop 94C Macro Brain & BO Summary: ~a passed, ~a failed ===\n" passed failed)
(when (> failed 0)
  (exit 1))
