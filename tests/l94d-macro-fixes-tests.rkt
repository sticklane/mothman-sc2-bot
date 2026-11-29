#lang racket/base

;; Loop 94D Lane 3 Regression Tests:
;; 1. Zerg Lair escrow at gas >= 75 (macro/BO Lair never starved by 50M Drones/Lings).
;; 2. Zerg 2-base 3rd Hatchery priority over extra Queens (>= 2) and peaceful Banelings.
;; 3. Zerg >= 2 Liberators/Banshees immediately prioritize Spire + Corruptor/Hydralisk
;;    above extra Queens and Banelings.
;; 4. Terran early Zerg ground proxy (Proxy Hatchery / >= 4 Roaches, 0 Spire/air) suppresses
;;    Starport / StarportTechLab / Viking and prioritizes SiegeTank + Bunker + Marauder,
;;    while immediately unlocking Starport/Viking when Spire or air combat appears.

(require racket/list
         "../lib/sc2-types.rkt"
         "../lib/econ-ledger.rkt"
         "../lib/priority-macro-brain.rkt"
         "../lib/sc2-game-constants.rkt")

(define failures '())
(define passed 0)

(define (check! cond-val msg)
  (if cond-val
      (begin
        (set! passed (+ passed 1))
        (printf "  [PASS] ~a\n" msg))
      (begin
        (set! failures (cons msg failures))
        (printf "  [FAIL] ~a\n" msg))))

(define (decision-trace dec)
  (define sched (macro-brain-decision-priority-schedule dec))
  (define cat-ht (and (priority-schedule-result? sched)
                      (priority-schedule-result-category-utilities sched)))
  (if (hash? cat-ht) (hash-ref cat-ht 'decision-trace '()) '()))

(define (cand-u dec sym)
  (define hit (findf (lambda (e) (eq? (priority-decision-entry-id e) sym))
                     (decision-trace dec)))
  (if hit (priority-decision-entry-utility-score hit) -1.0))

(define (cand-blk? dec sym)
  (define hit (findf (lambda (e) (eq? (priority-decision-entry-id e) sym))
                     (decision-trace dec)))
  (and hit (priority-decision-entry-blocking-allowed? hit)))

(define (sched-ids dec) (macro-brain-decision-scheduled-ids dec))
(define (saving-sym dec) (macro-brain-decision-saving-for dec))

(printf "=== Loop 94D Lane 3: PMB Macro Fixes Tests ===\n")

;; ---------------------------------------------------------------------------
;; 1. Zerg Lair escrow at gas >= 75 (Z_Rusty q2347)
;; ---------------------------------------------------------------------------
(let ()
  (reset-macro-escrow-tracker!)
  (define d-lair-esc
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Zerg #:enemy-race 'Terran
      #:frame (SC2-SECONDS->FRAMES 270.0)
      #:minerals 100 #:gas 85 #:supply-used 46 #:supply-cap 66
      #:workers 34 #:active-bases 3 #:mineral-harvesters 31 #:gas-harvesters 3
      #:army-supply 10 #:enemy-threat-supply 0 #:under-attack? #f
      #:ready-building-counts (hasheq 'hatchery 2 'spawning-pool 1 'roach-warren 1 'extractor 2)
      #:total-building-counts (hasheq 'hatchery 3 'spawning-pool 1 'roach-warren 1 'extractor 2)
      #:unit-counts (hasheq 'drone 34 'queen 3 'zergling 8 'roach 3 'overlord 7)
      #:open-facility-slots (hasheq 'townhall 2 'larva 4))))
  (check! (and (eq? (saving-sym d-lair-esc) 'lair)
               (>= (cand-u d-lair-esc 'lair) 585.0)
               (cand-blk? d-lair-esc 'lair)
               (not (memq 'drone (sched-ids d-lair-esc)))
               (not (memq 'zergling (sched-ids d-lair-esc))))
          (format "1a. Zerg macro Lair escrows at 100M/85G ahead of Drone/Ling drain (saving=~s sched=~s u_lair=~a blk=~a)"
                  (saving-sym d-lair-esc) (sched-ids d-lair-esc)
                  (cand-u d-lair-esc 'lair) (cand-blk? d-lair-esc 'lair)))

  (reset-macro-escrow-tracker!)
  (define d-lair-low-gas
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Zerg #:enemy-race 'Terran
      #:frame (SC2-SECONDS->FRAMES 270.0)
      #:minerals 100 #:gas 40 #:supply-used 46 #:supply-cap 66
      #:workers 34 #:active-bases 3 #:mineral-harvesters 31 #:gas-harvesters 3
      #:army-supply 10 #:enemy-threat-supply 0 #:under-attack? #f
      #:ready-building-counts (hasheq 'hatchery 2 'spawning-pool 1 'roach-warren 1 'extractor 2)
      #:total-building-counts (hasheq 'hatchery 3 'spawning-pool 1 'roach-warren 1 'extractor 2)
      #:unit-counts (hasheq 'drone 34 'queen 3 'zergling 8 'roach 3 'overlord 7)
      #:open-facility-slots (hasheq 'townhall 2 'larva 4))))
  (check! (and (not (eq? (saving-sym d-lair-low-gas) 'lair))
               (not (cand-blk? d-lair-low-gas 'lair)))
          (format "1b. Control: Zerg macro Lair does NOT mineral-lock when gas < 75 (saving=~s blk=~a sched=~s)"
                  (saving-sym d-lair-low-gas) (cand-blk? d-lair-low-gas 'lair) (sched-ids d-lair-low-gas))))

;; ---------------------------------------------------------------------------
;; 2. Zerg 2-base 3rd Hatchery priority over extra Queens (>= 2) & peaceful Banelings
;; ---------------------------------------------------------------------------
(let ()
  (reset-macro-escrow-tracker!)
  (define d-hatch3-vs-queen
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Zerg #:enemy-race 'Terran
      #:frame (SC2-SECONDS->FRAMES 170.0)
      #:minerals 200 #:gas 50 #:supply-used 34 #:supply-cap 46
      #:workers 26 #:active-bases 2 #:mineral-harvesters 23 #:gas-harvesters 3
      #:army-supply 6 #:enemy-threat-supply 0 #:under-attack? #f
      #:ready-building-counts (hasheq 'hatchery 2 'spawning-pool 1 'extractor 1)
      #:total-building-counts (hasheq 'hatchery 2 'spawning-pool 1 'extractor 1)
      #:unit-counts (hasheq 'drone 26 'queen 2 'zergling 4 'overlord 5)
      #:open-facility-slots (hasheq 'townhall 2 'larva 3))))
  (check! (and (eq? (saving-sym d-hatch3-vs-queen) 'hatchery)
               (>= (cand-u d-hatch3-vs-queen 'hatchery) 608.0)
               (not (memq 'queen (sched-ids d-hatch3-vs-queen)))
               (< (cand-u d-hatch3-vs-queen 'queen) (cand-u d-hatch3-vs-queen 'hatchery)))
          (format "2a. Peaceful 2-base ZvT (26w, 2 Queens, 0 RW) escrows 3rd Hatch ahead of Queen #3 (saving=~s sched=~s u_h=~a u_q=~a)"
                  (saving-sym d-hatch3-vs-queen) (sched-ids d-hatch3-vs-queen)
                  (cand-u d-hatch3-vs-queen 'hatchery) (cand-u d-hatch3-vs-queen 'queen)))

  (reset-macro-escrow-tracker!)
  (define d-hatch3-vs-bane
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Zerg #:enemy-race 'Terran
      #:frame (SC2-SECONDS->FRAMES 290.0)
      #:minerals 210 #:gas 60 #:supply-used 48 #:supply-cap 66
      #:workers 32 #:active-bases 2 #:mineral-harvesters 29 #:gas-harvesters 3
      #:army-supply 14 #:enemy-threat-supply 0 #:under-attack? #f
      #:ready-building-counts (hasheq 'hatchery 2 'spawning-pool 1 'roach-warren 1 'baneling-nest 1 'extractor 2)
      #:total-building-counts (hasheq 'hatchery 2 'spawning-pool 1 'roach-warren 1 'baneling-nest 1 'extractor 2)
      #:unit-counts (hasheq 'drone 32 'queen 2 'zergling 12 'roach 4 'overlord 7)
      #:enemy-unit-counts (hasheq 'marine 18)
      #:open-facility-slots (hasheq 'townhall 2 'larva 4))))
  (check! (and (eq? (saving-sym d-hatch3-vs-bane) 'hatchery)
               (not (memq 'baneling (sched-ids d-hatch3-vs-bane)))
               (< (cand-u d-hatch3-vs-bane 'baneling) (cand-u d-hatch3-vs-bane 'hatchery)))
          (format "2b. Peaceful 2-base ZvT yields Banelings below 3rd Hatchery when no home breach (saving=~s sched=~s u_h=~a u_b=~a)"
                  (saving-sym d-hatch3-vs-bane) (sched-ids d-hatch3-vs-bane)
                  (cand-u d-hatch3-vs-bane 'hatchery) (cand-u d-hatch3-vs-bane 'baneling)))

  (reset-macro-escrow-tracker!)
  (define d-breach-bane
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Zerg #:enemy-race 'Terran
      #:frame (SC2-SECONDS->FRAMES 210.0)
      #:minerals 180 #:gas 80 #:supply-used 42 #:supply-cap 54
      #:workers 30 #:active-bases 2 #:mineral-harvesters 27 #:gas-harvesters 3
      #:army-supply 8 #:enemy-threat-supply 16 #:under-attack? #t
      #:ready-building-counts (hasheq 'hatchery 2 'spawning-pool 1 'baneling-nest 1 'extractor 1)
      #:total-building-counts (hasheq 'hatchery 2 'spawning-pool 1 'baneling-nest 1 'extractor 1)
      #:unit-counts (hasheq 'drone 30 'queen 2 'zergling 8 'overlord 6)
      #:enemy-unit-counts (hasheq 'marine 18)
      #:open-facility-slots (hasheq 'townhall 2 'larva 4))))
  (check! (and (not (not (memq 'baneling (sched-ids d-breach-bane))))
               (> (cand-u d-breach-bane 'baneling) 600.0))
          (format "2c. Control: Under active home breach, Banelings immediately schedule at full priority (sched=~s u_b=~a)"
                  (sched-ids d-breach-bane) (cand-u d-breach-bane 'baneling))))

;; ---------------------------------------------------------------------------
;; 3. Zerg >= 2 Liberators/Banshees -> Spire + Corruptor / Hydralisk above Queens & Banelings
;; ---------------------------------------------------------------------------
(let ()
  (reset-macro-escrow-tracker!)
  (define d-lib-spire
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Zerg #:enemy-race 'Terran
      #:frame (SC2-SECONDS->FRAMES 360.0)
      #:minerals 175 #:gas 150 #:supply-used 68 #:supply-cap 90
      #:workers 46 #:active-bases 3 #:mineral-harvesters 40 #:gas-harvesters 6
      #:army-supply 18 #:enemy-threat-supply 12 #:under-attack? #f
      #:ready-building-counts (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'baneling-nest 1 'extractor 3)
      #:total-building-counts (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'baneling-nest 1 'extractor 3)
      #:unit-counts (hasheq 'drone 46 'queen 3 'zergling 14 'baneling 4 'overlord 10)
      #:enemy-unit-counts (hasheq 'liberator 2 'liberator-ag 1 'marine 18)
      #:open-facility-slots (hasheq 'townhall 3 'larva 5))))
  (check! (and (or (eq? (saving-sym d-lib-spire) 'spire)
                   (not (not (memq 'spire (sched-ids d-lib-spire)))))
               (>= (cand-u d-lib-spire 'spire) 1010.0)
               (> (cand-u d-lib-spire 'spire) (cand-u d-lib-spire 'queen))
               (> (cand-u d-lib-spire 'spire) (cand-u d-lib-spire 'baneling)))
          (format "3a. ZvT vs 3 Liberators (incl. liberator-ag) escrows Spire above Queens & Banelings (saving=~s sched=~s u_sp=~a u_q=~a u_b=~a)"
                  (saving-sym d-lib-spire) (sched-ids d-lib-spire)
                  (cand-u d-lib-spire 'spire) (cand-u d-lib-spire 'queen) (cand-u d-lib-spire 'baneling)))

  (reset-macro-escrow-tracker!)
  (define d-lib-corr
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Zerg #:enemy-race 'Terran
      #:frame (SC2-SECONDS->FRAMES 410.0)
      #:minerals 200 #:gas 140 #:supply-used 74 #:supply-cap 98
      #:workers 50 #:active-bases 3 #:mineral-harvesters 44 #:gas-harvesters 6
      #:army-supply 20 #:enemy-threat-supply 18 #:under-attack? #f
      #:ready-building-counts (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'baneling-nest 1 'spire 1 'extractor 4)
      #:total-building-counts (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'baneling-nest 1 'spire 1 'extractor 4)
      #:unit-counts (hasheq 'drone 50 'queen 4 'zergling 16 'baneling 4 'overlord 11)
      #:enemy-unit-counts (hasheq 'liberator 4 'marine 18)
      #:open-facility-slots (hasheq 'townhall 3 'larva 6))))
  (check! (and (not (not (memq 'corruptor (sched-ids d-lib-corr))))
               (>= (cand-u d-lib-corr 'corruptor) 1005.0)
               (> (cand-u d-lib-corr 'corruptor) (cand-u d-lib-corr 'queen))
               (> (cand-u d-lib-corr 'corruptor) (cand-u d-lib-corr 'baneling)))
          (format "3b. ZvT vs 4 Liberators with Spire ready schedules Corruptors above Queens & Banelings (sched=~s u_c=~a u_q=~a u_b=~a)"
                  (sched-ids d-lib-corr) (cand-u d-lib-corr 'corruptor)
                  (cand-u d-lib-corr 'queen) (cand-u d-lib-corr 'baneling)))

  (reset-macro-escrow-tracker!)
  (define d-ban-spire-hydra
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Zerg #:enemy-race 'Terran
      #:frame (SC2-SECONDS->FRAMES 340.0)
      #:minerals 260 #:gas 210 #:supply-used 62 #:supply-cap 86
      #:workers 44 #:active-bases 3 #:mineral-harvesters 38 #:gas-harvesters 6
      #:army-supply 14 #:enemy-threat-supply 8 #:under-attack? #f
      #:ready-building-counts (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'hydralisk-den 1 'baneling-nest 1 'spore-crawler 2 'extractor 3)
      #:total-building-counts (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'hydralisk-den 1 'baneling-nest 1 'spore-crawler 2 'extractor 3)
      #:unit-counts (hasheq 'drone 44 'queen 4 'overseer 1 'zergling 10 'hydralisk 2 'overlord 9)
      #:enemy-unit-counts (hasheq 'banshee 2 'marine 14)
      #:open-facility-slots (hasheq 'townhall 3 'larva 5))))
  (check! (and (or (eq? (saving-sym d-ban-spire-hydra) 'spire)
                   (not (not (memq 'spire (sched-ids d-ban-spire-hydra)))))
               (>= (cand-u d-ban-spire-hydra 'spire) 1010.0)
               (>= (cand-u d-ban-spire-hydra 'hydralisk) 990.0)
               (> (cand-u d-ban-spire-hydra 'hydralisk) (cand-u d-ban-spire-hydra 'queen))
               (> (cand-u d-ban-spire-hydra 'hydralisk) (cand-u d-ban-spire-hydra 'baneling)))
          (format "3c. ZvT vs 2 Banshees (< 6 Hydras) prioritizes Spire & Hydralisk above extra Queens & Banelings (saving=~s sched=~s u_sp=~a u_hy=~a u_q=~a u_b=~a)"
                  (saving-sym d-ban-spire-hydra) (sched-ids d-ban-spire-hydra) (cand-u d-ban-spire-hydra 'spire)
                  (cand-u d-ban-spire-hydra 'hydralisk) (cand-u d-ban-spire-hydra 'queen)
                  (cand-u d-ban-spire-hydra 'baneling))))

;; ---------------------------------------------------------------------------
;; 4. Terran early Zerg ground proxy suppression (T_Chance q2380)
;; ---------------------------------------------------------------------------
(let ()
  (reset-macro-escrow-tracker!)
  (define d-tvz-proxy-tank
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Terran #:enemy-race 'Zerg
      #:frame (SC2-SECONDS->FRAMES 240.0)
      #:minerals 100 #:gas 100 #:supply-used 34 #:supply-cap 46
      #:workers 22 #:active-bases 1 #:mineral-harvesters 16 #:gas-harvesters 6
      #:army-supply 10 #:enemy-threat-supply 14 #:under-attack? #t
      #:natural-blocked? #t
      #:ready-building-counts (hasheq 'orbital-command 1 'supply-depot 4 'barracks 1 'barracks-techlab 1
                                      'bunker 1 'factory 1 'factory-techlab 1 'starport 1 'refinery 2)
      #:total-building-counts (hasheq 'orbital-command 1 'supply-depot 4 'barracks 1 'barracks-techlab 1
                                      'bunker 1 'factory 1 'factory-techlab 1 'starport 1 'refinery 2)
      #:unit-counts (hasheq 'scv 22 'marine 6 'marauder 2 'siege-tank 1)
      #:enemy-unit-counts (hasheq 'roach 6 'ravager 2)
      #:enemy-building-counts (hasheq 'hatchery 1 'roach-warren 1)
      #:open-facility-slots (hasheq 'townhall 1 'barracks 1 'factory 1 'starport 1))))
  (check! (and (eq? (saving-sym d-tvz-proxy-tank) 'siege-tank)
               (>= (cand-u d-tvz-proxy-tank 'siege-tank) 755.0)
               (not (memq 'starport-techlab (sched-ids d-tvz-proxy-tank)))
               (not (memq 'viking-fighter (sched-ids d-tvz-proxy-tank)))
               (<= (cand-u d-tvz-proxy-tank 'starport-techlab) 220.0)
               (<= (cand-u d-tvz-proxy-tank 'viking-fighter) 220.0))
          (format "4a. TvZ Proxy Hatch + Roaches (0 air) escrows SiegeTank@755 and suppresses StarportTechLab/Viking (saving=~s sched=~s u_t=~a u_sptl=~a u_vk=~a)"
                  (saving-sym d-tvz-proxy-tank) (sched-ids d-tvz-proxy-tank)
                  (cand-u d-tvz-proxy-tank 'siege-tank)
                  (cand-u d-tvz-proxy-tank 'starport-techlab)
                  (cand-u d-tvz-proxy-tank 'viking-fighter)))

  (reset-macro-escrow-tracker!)
  (define d-tvz-proxy-ftl-bunk
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Terran #:enemy-race 'Zerg
      #:frame (SC2-SECONDS->FRAMES 180.0)
      #:minerals 200 #:gas 100 #:supply-used 28 #:supply-cap 38
      #:workers 20 #:active-bases 1 #:mineral-harvesters 14 #:gas-harvesters 6
      #:army-supply 6 #:enemy-threat-supply 8 #:under-attack? #f
      #:natural-blocked? #t
      #:ready-building-counts (hasheq 'orbital-command 1 'supply-depot 3 'barracks 1 'factory 1 'refinery 2)
      #:total-building-counts (hasheq 'orbital-command 1 'supply-depot 3 'barracks 1 'factory 1 'refinery 2)
      #:unit-counts (hasheq 'scv 20 'marine 4)
      #:enemy-unit-counts (hasheq 'roach 4)
      #:enemy-building-counts (hasheq 'hatchery 1)
      #:open-facility-slots (hasheq 'townhall 1 'barracks 1 'factory 1))))
  (check! (and (not (not (memq 'factory-techlab (sched-ids d-tvz-proxy-ftl-bunk))))
               (not (not (memq 'bunker (sched-ids d-tvz-proxy-ftl-bunk))))
               (>= (cand-u d-tvz-proxy-ftl-bunk 'factory-techlab) 750.0)
               (>= (cand-u d-tvz-proxy-ftl-bunk 'bunker) 745.0)
               (not (memq 'starport (sched-ids d-tvz-proxy-ftl-bunk)))
               (<= (cand-u d-tvz-proxy-ftl-bunk 'starport) 220.0))
          (format "4b. TvZ early Proxy Hatch schedules FactoryTechLab@750 + Bunker@745 and suppresses Starport (sched=~s u_ftl=~a u_bk=~a u_sp=~a)"
                  (sched-ids d-tvz-proxy-ftl-bunk)
                  (cand-u d-tvz-proxy-ftl-bunk 'factory-techlab)
                  (cand-u d-tvz-proxy-ftl-bunk 'bunker)
                  (cand-u d-tvz-proxy-ftl-bunk 'starport)))

  (reset-macro-escrow-tracker!)
  (define d-tvz-proxy-marauder
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Terran #:enemy-race 'Zerg
      #:frame (SC2-SECONDS->FRAMES 255.0)
      #:minerals 160 #:gas 60 #:supply-used 38 #:supply-cap 54
      #:workers 24 #:active-bases 1 #:mineral-harvesters 18 #:gas-harvesters 6
      #:army-supply 14 #:enemy-threat-supply 14 #:under-attack? #t
      #:natural-blocked? #t
      #:ready-building-counts (hasheq 'orbital-command 1 'supply-depot 4 'barracks 1 'barracks-techlab 1
                                      'bunker 1 'factory 1 'factory-techlab 1 'refinery 2)
      #:total-building-counts (hasheq 'orbital-command 1 'supply-depot 4 'barracks 1 'barracks-techlab 1
                                      'bunker 1 'factory 1 'factory-techlab 1 'refinery 2)
      #:unit-counts (hasheq 'scv 24 'marine 6 'marauder 1 'siege-tank 2)
      #:enemy-unit-counts (hasheq 'roach 8)
      #:enemy-building-counts (hasheq 'hatchery 1 'roach-warren 1)
      #:open-facility-slots (hasheq 'townhall 1 'barracks 1 'factory 0))))
  (check! (and (not (not (memq 'marauder (sched-ids d-tvz-proxy-marauder))))
               (>= (cand-u d-tvz-proxy-marauder 'marauder) 670.0)
               (not (memq 'starport (sched-ids d-tvz-proxy-marauder))))
          (format "4c. TvZ Proxy Hatch + Roaches trains Marauder@670 on open RaxTL while Factory builds Tank (sched=~s u_mar=~a)"
                  (sched-ids d-tvz-proxy-marauder) (cand-u d-tvz-proxy-marauder 'marauder)))

  (reset-macro-escrow-tracker!)
  (define d-tvz-spire-control
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Terran #:enemy-race 'Zerg
      #:frame (SC2-SECONDS->FRAMES 300.0)
      #:minerals 200 #:gas 120 #:supply-used 40 #:supply-cap 54
      #:workers 24 #:active-bases 2 #:mineral-harvesters 18 #:gas-harvesters 6
      #:army-supply 14 #:enemy-threat-supply 10 #:under-attack? #f
      #:ready-building-counts (hasheq 'orbital-command 2 'supply-depot 4 'barracks 1 'barracks-techlab 1
                                      'bunker 1 'factory 1 'factory-techlab 1 'starport 1 'refinery 2)
      #:total-building-counts (hasheq 'orbital-command 2 'supply-depot 4 'barracks 1 'barracks-techlab 1
                                      'bunker 1 'factory 1 'factory-techlab 1 'starport 1 'refinery 2)
      #:unit-counts (hasheq 'scv 24 'marine 6 'siege-tank 2)
      #:enemy-unit-counts (hasheq 'roach 4 'mutalisk 4)
      #:enemy-building-counts (hasheq 'hatchery 2 'roach-warren 1 'spire 1)
      #:open-facility-slots (hasheq 'townhall 2 'barracks 1 'factory 0 'starport 1))))
  (check! (> (cand-u d-tvz-spire-control 'viking-fighter) 220.0)
          (format "4d. Control: Enemy Spire + Mutalisks immediately unlocks Viking above ground-proxy deferral (u_vk=~a sched=~s)"
                  (cand-u d-tvz-spire-control 'viking-fighter) (sched-ids d-tvz-spire-control))))

(printf "\nSummary: ~a passed, ~a failed\n" passed (length failures))
(unless (null? failures)
  (for ([f (in-list (reverse failures))])
    (printf "  FAILED: ~a\n" f))
  (exit 1))
