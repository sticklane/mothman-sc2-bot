#lang racket/base

;; =============================================================================
;; Loop 94B P1 Macro Brain Unit Test Suite (`tests/l94-p1-macro-fixes-tests.rkt`)
;;
;; Verifies Loop 94B P1-2a and P1-3 fixes in `lib/priority-macro-brain.rkt`:
;;   1. P1-2a: Protoss anti-Tempest / capital-air with Fleet Beacon ready selects
;;      and escrows `tempest` (never deadlocking on `carrier` escrow when runtime
;;      forbids Carriers against Tempests/capital air), both with open and busy
;;      Stargate slots, while preserving pre-FleetBeacon VoidRay->FleetBeacon unlock.
;;   2. P1-3: Terran vs ground static-defense proxy (Cannon Rush / Proxy Bunker /
;;      Proxy Spine) with 0 enemy air/Stargate prioritizes `factory-techlab` and
;;      `siege-tank` BEFORE `starport`, while immediately flipping back to
;;      `starport` if enemy Stargate/air appears or on unseen 1-base 2-gas proxy.
;; =============================================================================

(require racket/list
         racket/format
         "../lib/econ-ledger.rkt"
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

(printf "=== Loop 94B P1 Macro Brain Tests ===\n")

;; =============================================================================
;; 1. P1-2a: Protoss Anti-Tempest / Capital-Air Tempest-Over-Carrier
;; =============================================================================
(let ()
  (define (mk-p-cap-air erace mins gas e-units open-sg)
    (make-macro-world-state
     #:race 'Protoss #:enemy-race erace #:frame 12000
     #:minerals mins #:gas gas #:supply-used 104 #:supply-cap 142 #:supply-left 38 #:pending-supply 0
     #:workers 52 #:active-bases 3 #:mineral-harvesters 40 #:gas-harvesters 12
     #:army-supply 52 #:enemy-threat-supply 20 #:under-attack? #f #:requires-anti-air? #t
     #:ready-building-counts (hasheq 'nexus 3 'pylon 16 'warp-gate 6 'cybernetics-core 1
                                     'twilight-council 1 'stargate 2 'fleet-beacon 1 'assimilator 6)
     #:total-building-counts (hasheq 'nexus 3 'pylon 16 'warp-gate 6 'cybernetics-core 1
                                     'twilight-council 1 'stargate 2 'fleet-beacon 1 'assimilator 6)
     #:unit-counts (hasheq 'probe 52 'stalker 14 'void-ray 2)
     #:enemy-unit-counts e-units
     #:open-facility-slots (hasheq 'townhall 3 'warp-gate 4 'stargate open-sg)))

  ;; 1a: PvP vs 4 Tempests at 280M/190G (affordable Tempest, unaffordable Carrier) -> schedules tempest!
  (reset-macro-escrow-tracker!)
  (define d1a (step-priority-macro-brain (mk-p-cap-air 'Protoss 280 190 (hasheq 'tempest 4 'stalker 6) 2)))
  (check! (and (not (not (memq 'tempest (scheduled-syms d1a))))
               (>= (cand-u d1a 'tempest) 1520.0)
               (> (cand-u d1a 'tempest) (cand-u d1a 'carrier))
               (not (eq? (macro-brain-decision-saving-for d1a) 'carrier)))
          (format "1a. PvP vs 4 Tempests (280M/190G, FB ready) schedules tempest@>=1520, never escrows carrier (sched=~s saving=~s u_t=~a u_c=~a)"
                  (scheduled-syms d1a) (macro-brain-decision-saving-for d1a)
                  (cand-u d1a 'tempest) (cand-u d1a 'carrier)))

  ;; 1b: PvP vs 4 Tempests at 200M/140G -> escrows tempest (NOT carrier)!
  (reset-macro-escrow-tracker!)
  (define d1b (step-priority-macro-brain (mk-p-cap-air 'Protoss 200 140 (hasheq 'tempest 4 'stalker 6) 2)))
  (check! (and (eq? (macro-brain-decision-saving-for d1b) 'tempest)
               (not (eq? (macro-brain-decision-saving-for d1b) 'carrier)))
          (format "1b. PvP vs 4 Tempests (200M/140G, FB ready) escrows tempest instead of carrier (saving=~s sched=~s u_t=~a u_c=~a)"
                  (macro-brain-decision-saving-for d1b) (scheduled-syms d1b)
                  (cand-u d1b 'tempest) (cand-u d1b 'carrier)))

  ;; 1c: PvP vs 4 Tempests with busy Stargates (open-sg=0) -> carrier NEVER hijacks saving-for!
  (reset-macro-escrow-tracker!)
  (define d1c (step-priority-macro-brain (mk-p-cap-air 'Protoss 280 190 (hasheq 'tempest 4 'stalker 6) 0)))
  (check! (and (not (eq? (macro-brain-decision-saving-for d1c) 'carrier))
               (>= (cand-u d1c 'tempest) (cand-u d1c 'carrier)))
          (format "1c. PvP vs 4 Tempests (open-sg=0) never hijacks saving-for=carrier (saving=~s sched=~s u_t=~a u_c=~a)"
                  (macro-brain-decision-saving-for d1c) (scheduled-syms d1c)
                  (cand-u d1c 'tempest) (cand-u d1c 'carrier)))

  ;; 1d: PvT vs 3 Battlecruisers (capital air) with FB ready -> schedules tempest over carrier!
  (reset-macro-escrow-tracker!)
  (define d1d (step-priority-macro-brain (mk-p-cap-air 'Terran 300 200 (hasheq 'battlecruiser 3 'marine 8) 2)))
  (check! (and (not (not (memq 'tempest (scheduled-syms d1d))))
               (>= (cand-u d1d 'tempest) 1520.0)
               (not (eq? (macro-brain-decision-saving-for d1d) 'carrier)))
          (format "1d. PvT vs 3 Battlecruisers (FB ready) schedules tempest over carrier (sched=~s saving=~s u_t=~a u_c=~a)"
                  (scheduled-syms d1d) (macro-brain-decision-saving-for d1d)
                  (cand-u d1d 'tempest) (cand-u d1d 'carrier)))

  ;; 1e: Control - Pre-FleetBeacon PvP vs 3 Tempests (2 VoidRays) still schedules fleet-beacon!
  (reset-macro-escrow-tracker!)
  (define d1e
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Protoss #:enemy-race 'Protoss #:frame 11000
      #:minerals 350 #:gas 250 #:supply-used 98 #:supply-cap 134 #:supply-left 36 #:pending-supply 0
      #:workers 50 #:active-bases 3 #:mineral-harvesters 38 #:gas-harvesters 12
      #:army-supply 48 #:enemy-threat-supply 18 #:under-attack? #f #:requires-anti-air? #t
      #:ready-building-counts (hasheq 'nexus 3 'pylon 14 'warp-gate 6 'cybernetics-core 1
                                      'twilight-council 1 'stargate 2 'assimilator 6)
      #:total-building-counts (hasheq 'nexus 3 'pylon 14 'warp-gate 6 'cybernetics-core 1
                                      'twilight-council 1 'stargate 2 'assimilator 6)
      #:unit-counts (hasheq 'probe 50 'stalker 14 'void-ray 2)
      #:enemy-unit-counts (hasheq 'tempest 3 'stalker 6)
      #:open-facility-slots (hasheq 'townhall 3 'warp-gate 4 'stargate 1))))
  (check! (and (not (not (memq 'fleet-beacon (scheduled-syms d1e))))
               (not (memq 'void-ray (scheduled-syms d1e))))
          (format "1e. Control: pre-FleetBeacon PvP vs 3 Tempests (2 VR) still builds fleet-beacon (sched=~s)"
                  (scheduled-syms d1e))))

;; =============================================================================
;; 2. P1-3: Terran Ground Static-Defense Proxy Tank-Before-Starport
;; =============================================================================
(let ()
  ;; 2a: TvP Cannon Rush (Factory ready, 0 FacTL, 0 Starport, 175M/110G) -> factory-techlab BEFORE starport!
  (reset-macro-escrow-tracker!)
  (define d2a
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Terran #:enemy-race 'Protoss #:frame 3900
      #:minerals 175 #:gas 110 #:supply-used 29 #:supply-cap 39 #:supply-left 10
      #:workers 19 #:active-bases 1 #:mineral-harvesters 13 #:gas-harvesters 6
      #:army-supply 8 #:enemy-threat-supply 6 #:under-attack? #t
      #:ready-building-counts (hasheq 'orbital-command 1 'supply-depot 3 'barracks 1 'bunker 1 'factory 1 'refinery 2)
      #:total-building-counts (hasheq 'orbital-command 1 'supply-depot 3 'barracks 1 'bunker 1 'factory 1 'refinery 2)
      #:unit-counts (hasheq 'scv 19 'marine 8)
      #:enemy-building-counts (hasheq 'photon-cannon 2 'pylon 2 'forge 1)
      #:open-facility-slots (hasheq 'townhall 1 'barracks 1 'factory 1)
      #:mirror-signals (hasheq 'proxy-all-in-posterior 0.80))))
  (check! (and (not (not (memq 'factory-techlab (scheduled-syms d2a))))
               (>= (cand-u d2a 'factory-techlab) 750.0)
               (not (memq 'starport (scheduled-syms d2a)))
               (<= (cand-u d2a 'starport) 240.0))
          (format "2a. TvP Cannon Rush (0 air, Fac ready) schedules factory-techlab@>=750 ahead of starport (sched=~s ftl=~a sp=~a)"
                  (scheduled-syms d2a) (cand-u d2a 'factory-techlab) (cand-u d2a 'starport)))

  ;; 2b: TvP Cannon Rush while factory-techlab is building (tb=1, rb=0, 200M/110G) -> starport deferred!
  (reset-macro-escrow-tracker!)
  (define d2b
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Terran #:enemy-race 'Protoss #:frame 4100
      #:minerals 200 #:gas 110 #:supply-used 30 #:supply-cap 39 #:supply-left 9
      #:workers 20 #:active-bases 1 #:mineral-harvesters 14 #:gas-harvesters 6
      #:army-supply 8 #:enemy-threat-supply 6 #:under-attack? #t
      #:ready-building-counts (hasheq 'orbital-command 1 'supply-depot 3 'barracks 1 'bunker 1 'factory 1 'refinery 2)
      #:total-building-counts (hasheq 'orbital-command 1 'supply-depot 3 'barracks 1 'bunker 1 'factory 1 'factory-techlab 1 'refinery 2)
      #:unit-counts (hasheq 'scv 20 'marine 8)
      #:enemy-building-counts (hasheq 'photon-cannon 2 'pylon 2 'forge 1)
      #:open-facility-slots (hasheq 'townhall 1 'barracks 1 'factory 0)
      #:mirror-signals (hasheq 'proxy-all-in-posterior 0.80))))
  (check! (and (not (memq 'starport (scheduled-syms d2b)))
               (<= (cand-u d2b 'starport) 240.0))
          (format "2b. TvP Cannon Rush (FacTL building, 110G) defers starport to protect Tank #1 gas (sched=~s sp=~a)"
                  (scheduled-syms d2b) (cand-u d2b 'starport)))

  ;; 2c: TvP Cannon Rush with factory-techlab ready (160M/130G, 0 Tanks, 0 Starport) -> schedules siege-tank!
  (reset-macro-escrow-tracker!)
  (define d2c
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Terran #:enemy-race 'Protoss #:frame 4400
      #:minerals 160 #:gas 130 #:supply-used 31 #:supply-cap 39 #:supply-left 8
      #:workers 20 #:active-bases 1 #:mineral-harvesters 14 #:gas-harvesters 6
      #:army-supply 9 #:enemy-threat-supply 6 #:under-attack? #t
      #:ready-building-counts (hasheq 'orbital-command 1 'supply-depot 3 'barracks 1 'bunker 1 'factory 1 'factory-techlab 1 'refinery 2)
      #:total-building-counts (hasheq 'orbital-command 1 'supply-depot 3 'barracks 1 'bunker 1 'factory 1 'factory-techlab 1 'refinery 2)
      #:unit-counts (hasheq 'scv 20 'marine 9)
      #:enemy-building-counts (hasheq 'photon-cannon 2 'pylon 2 'forge 1)
      #:open-facility-slots (hasheq 'townhall 1 'barracks 1 'factory 1)
      #:mirror-signals (hasheq 'proxy-all-in-posterior 0.80))))
  (check! (and (not (not (memq 'siege-tank (scheduled-syms d2c))))
               (>= (cand-u d2c 'siege-tank) 755.0)
               (not (memq 'starport (scheduled-syms d2c))))
          (format "2c. TvP Cannon Rush (FacTL ready, 160M/130G) schedules siege-tank@>=755 ahead of starport (sched=~s tank=~a sp=~a)"
                  (scheduled-syms d2c) (cand-u d2c 'siege-tank) (cand-u d2c 'starport)))

  ;; 2d: TvP Cannon Rush with factory-techlab ready at 110M/95G -> escrows siege-tank!
  (reset-macro-escrow-tracker!)
  (define d2d
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Terran #:enemy-race 'Protoss #:frame 4400
      #:minerals 110 #:gas 95 #:supply-used 31 #:supply-cap 39 #:supply-left 8
      #:workers 20 #:active-bases 1 #:mineral-harvesters 14 #:gas-harvesters 6
      #:army-supply 9 #:enemy-threat-supply 6 #:under-attack? #t
      #:ready-building-counts (hasheq 'orbital-command 1 'supply-depot 3 'barracks 1 'bunker 1 'factory 1 'factory-techlab 1 'refinery 2)
      #:total-building-counts (hasheq 'orbital-command 1 'supply-depot 3 'barracks 1 'bunker 1 'factory 1 'factory-techlab 1 'refinery 2)
      #:unit-counts (hasheq 'scv 20 'marine 9)
      #:enemy-building-counts (hasheq 'photon-cannon 2 'pylon 2 'forge 1)
      #:open-facility-slots (hasheq 'townhall 1 'barracks 1 'factory 1)
      #:mirror-signals (hasheq 'proxy-all-in-posterior 0.80))))
  (check! (eq? (macro-brain-decision-saving-for d2d) 'siege-tank)
          (format "2d. TvP Cannon Rush (FacTL ready, 110M/95G) escrows siege-tank (saving=~s sched=~s)"
                  (macro-brain-decision-saving-for d2d) (scheduled-syms d2d)))

  ;; 2e: TvT Proxy Bunker & TvZ Proxy Spine -> factory-techlab@>=750 ahead of starport!
  (reset-macro-escrow-tracker!)
  (define d2e-tvt
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Terran #:enemy-race 'Terran #:frame 3800
      #:minerals 175 #:gas 110 #:supply-used 28 #:supply-cap 39 #:supply-left 11
      #:workers 19 #:active-bases 1 #:mineral-harvesters 13 #:gas-harvesters 6
      #:army-supply 8 #:enemy-threat-supply 6 #:under-attack? #t
      #:ready-building-counts (hasheq 'orbital-command 1 'supply-depot 3 'barracks 1 'bunker 1 'factory 1 'refinery 2)
      #:total-building-counts (hasheq 'orbital-command 1 'supply-depot 3 'barracks 1 'bunker 1 'factory 1 'refinery 2)
      #:unit-counts (hasheq 'scv 19 'marine 8)
      #:enemy-building-counts (hasheq 'bunker 1 'barracks 1)
      #:open-facility-slots (hasheq 'townhall 1 'barracks 1 'factory 1)
      #:mirror-signals (hasheq 'proxy-all-in-posterior 0.80))))
  (reset-macro-escrow-tracker!)
  (define d2e-tvz
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Terran #:enemy-race 'Zerg #:frame 3800
      #:minerals 175 #:gas 110 #:supply-used 28 #:supply-cap 39 #:supply-left 11
      #:workers 19 #:active-bases 1 #:mineral-harvesters 13 #:gas-harvesters 6
      #:army-supply 8 #:enemy-threat-supply 6 #:under-attack? #t
      #:ready-building-counts (hasheq 'orbital-command 1 'supply-depot 3 'barracks 1 'bunker 1 'factory 1 'refinery 2)
      #:total-building-counts (hasheq 'orbital-command 1 'supply-depot 3 'barracks 1 'bunker 1 'factory 1 'refinery 2)
      #:unit-counts (hasheq 'scv 19 'marine 8)
      #:enemy-building-counts (hasheq 'spine-crawler 2)
      #:open-facility-slots (hasheq 'townhall 1 'barracks 1 'factory 1)
      #:mirror-signals (hasheq 'proxy-all-in-posterior 0.80))))
  (check! (and (not (not (memq 'factory-techlab (scheduled-syms d2e-tvt))))
               (>= (cand-u d2e-tvt 'factory-techlab) 750.0)
               (not (not (memq 'factory-techlab (scheduled-syms d2e-tvz))))
               (>= (cand-u d2e-tvz 'factory-techlab) 750.0))
          (format "2e. TvT Proxy Bunker & TvZ Proxy Spine prioritize factory-techlab@>=750 (tvt=~s/~a tvz=~s/~a)"
                  (scheduled-syms d2e-tvt) (cand-u d2e-tvt 'factory-techlab)
                  (scheduled-syms d2e-tvz) (cand-u d2e-tvz 'factory-techlab)))

  ;; 2f: Control - TvP Cannon Rush WITH enemy Stargate seen -> flips immediately back to starport!
  (reset-macro-escrow-tracker!)
  (define d2f
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Terran #:enemy-race 'Protoss #:frame 3900
      #:minerals 175 #:gas 110 #:supply-used 29 #:supply-cap 39 #:supply-left 10
      #:workers 19 #:active-bases 1 #:mineral-harvesters 13 #:gas-harvesters 6
      #:army-supply 8 #:enemy-threat-supply 6 #:under-attack? #t
      #:ready-building-counts (hasheq 'orbital-command 1 'supply-depot 3 'barracks 1 'bunker 1 'factory 1 'refinery 2)
      #:total-building-counts (hasheq 'orbital-command 1 'supply-depot 3 'barracks 1 'bunker 1 'factory 1 'refinery 2)
      #:unit-counts (hasheq 'scv 19 'marine 8)
      #:enemy-building-counts (hasheq 'photon-cannon 2 'stargate 1)
      #:open-facility-slots (hasheq 'townhall 1 'barracks 1 'factory 1)
      #:mirror-signals (hasheq 'proxy-all-in-posterior 0.80))))
  (check! (and (not (not (memq 'starport (scheduled-syms d2f))))
               (>= (cand-u d2f 'starport) 665.0)
               (> (cand-u d2f 'starport) (cand-u d2f 'factory-techlab))
               (not (memq 'factory-techlab (scheduled-syms d2f))))
          (format "2f. Control: TvP Cannon+Stargate flips immediately back to starport@>=665 over FacTL (sched=~s sp=~a ftl=~a)"
                  (scheduled-syms d2f) (cand-u d2f 'starport) (cand-u d2f 'factory-techlab)))

  ;; 2g: Control - Unseen TvP 1-base 2-gas proxy (0 Cannons, 0 Forge) still builds starport ahead of FacTL!
  (reset-macro-escrow-tracker!)
  (define d2g
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Terran #:enemy-race 'Protoss #:frame 3900
      #:minerals 175 #:gas 110 #:supply-used 29 #:supply-cap 39 #:supply-left 10
      #:workers 19 #:active-bases 1 #:mineral-harvesters 13 #:gas-harvesters 6
      #:army-supply 8 #:enemy-threat-supply 6 #:under-attack? #t
      #:ready-building-counts (hasheq 'orbital-command 1 'supply-depot 3 'barracks 1 'bunker 1 'factory 1 'refinery 2)
      #:total-building-counts (hasheq 'orbital-command 1 'supply-depot 3 'barracks 1 'bunker 1 'factory 1 'refinery 2)
      #:unit-counts (hasheq 'scv 19 'marine 8)
      #:open-facility-slots (hasheq 'townhall 1 'barracks 1 'factory 1)
      #:mirror-signals (hasheq 'proxy-all-in-posterior 0.80 'enemy-1base-double-gas? #t))))
  (check! (and (not (not (memq 'starport (scheduled-syms d2g))))
               (>= (cand-u d2g 'starport) 665.0)
               (<= (cand-u d2g 'factory-techlab) 240.0))
          (format "2g. Control: unseen TvP 1b2g proxy (0 Cannons) keeps starport@>=665 over FacTL (sched=~s sp=~a ftl=~a)"
                  (scheduled-syms d2g) (cand-u d2g 'starport) (cand-u d2g 'factory-techlab)))

  ;; 2h: Control - Peaceful 2-base macro TvP at 4:00 seeing enemy home Cannon does NOT trigger ground-static-proxy!
  (reset-macro-escrow-tracker!)
  (define d2h
    (step-priority-macro-brain
     (make-macro-world-state
      #:race 'Terran #:enemy-race 'Protoss #:frame 5376
      #:minerals 175 #:gas 110 #:supply-used 42 #:supply-cap 54 #:supply-left 12
      #:workers 30 #:active-bases 2 #:mineral-harvesters 24 #:gas-harvesters 6
      #:army-supply 12 #:enemy-threat-supply 0 #:under-attack? #f
      #:ready-building-counts (hasheq 'orbital-command 2 'supply-depot 4 'barracks 1 'factory 1 'refinery 2)
      #:total-building-counts (hasheq 'orbital-command 2 'supply-depot 4 'barracks 1 'factory 1 'refinery 2)
      #:unit-counts (hasheq 'scv 30 'marine 12)
      #:enemy-building-counts (hasheq 'nexus 2 'photon-cannon 1 'forge 1)
      #:open-facility-slots (hasheq 'townhall 2 'barracks 1 'factory 1)
      #:mirror-signals (hasheq 'proxy-all-in-posterior 0.10))))
  (check! (< (cand-u d2h 'factory-techlab) 750.0)
          (format "2h. Control: peaceful 2-base TvP seeing enemy home Cannon does not trigger 750 proxy FacTL (ftl=~a sched=~s)"
                  (cand-u d2h 'factory-techlab) (scheduled-syms d2h))))

(printf "\n=== Loop 94B P1 Macro Brain Summary: ~a passed, ~a failed ===\n" passed failed)
(when (> failed 0)
  (exit 1))
