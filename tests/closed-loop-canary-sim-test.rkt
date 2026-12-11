#lang racket/base

(require rackunit
         racket/list
         racket/set
         "../lib/fairplay/fairplay-types.rkt"
         "../tools/closed-loop-canary-sim.rkt")

(define (mk-fb frame cx cy)
  (attention-feedback frame cx cy 24.0 18.0 #t 'main-army 16 0.0 0.0 0.0 30 (hasheqv)))

;; =============================================================================
;; 1. Viewport (`24x16`), `4f` Fixation & Wire Control-Group (`CG 0..9`) Tests
;; =============================================================================

(test-case "canary-in-viewport-24x16? enforces strict 24x16 camera rectangle"
  (check-equal? CANARY-VIEWPORT-W 24.0)
  (check-equal? CANARY-VIEWPORT-H 16.0)
  (check-true (canary-in-viewport-24x16? 32.5 32.5 32.5 32.5))
  (check-true (canary-in-viewport-24x16? 32.5 32.5 44.5 40.5))
  (check-false (canary-in-viewport-24x16? 32.5 32.5 44.6 32.5))
  ;; |dy| = 8.5 exceeds strict 24x16 half-height 8.0
  (check-false (canary-in-viewport-24x16? 32.5 32.5 32.5 41.0)))

(test-case "canary-apply-wire-cg-cmd! updates CG 0..9 strictly from wire commands"
  (define w (make-canary-world 'zvt_210_marine_33_bane_lurker 'unit_cg 'Zerg 'Terran))
  (check-equal? (canary-world-wire-cg-cmds-emitted w) 0)
  (for ([g (in-range 10)])
    (check-equal? (vector-ref (canary-world-wire-cgs w) g) '()))

  (canary-apply-wire-cg-cmd! w '(control-group-set 1 (101 103 102 101)))
  (canary-apply-wire-cg-cmd! w '(control-group-set 4 (200)))
  (check-equal? (canary-world-wire-cg-cmds-emitted w) 2)
  (check-equal? (vector-ref (canary-world-wire-cgs w) 1) '(101 102 103))
  (check-equal? (vector-ref (canary-world-wire-cgs w) 4) '(200))

  (canary-apply-wire-cg-cmd! w '(control-group-append 4 (205 200)))
  (check-equal? (vector-ref (canary-world-wire-cgs w) 4) '(200 205))

  (canary-apply-wire-cg-cmd! w '(control-group-steal 2 (102 109)))
  (check-equal? (vector-ref (canary-world-wire-cgs w) 1) '(101 103))
  (check-equal? (vector-ref (canary-world-wire-cgs w) 2) '(102 109))

  (canary-apply-wire-cg-cmd! w '(control-group-append-steal 2 (103)))
  (check-equal? (vector-ref (canary-world-wire-cgs w) 1) '(101))
  (check-equal? (vector-ref (canary-world-wire-cgs w) 2) '(102 103 109))
  (check-equal? (canary-world-wire-cg-cmds-emitted w) 5))

(test-case "canary-verify-wire-step! catches 4f fixation and missing off-screen wire CGs"
  (define w (make-canary-world 'tvt_8base_siege_tank_line 'unit_verify 'Terran 'Terran))
  (define off-rax (spawn-bldg! w 1 'barracks 82.5 38.5 #:ready? #t))
  (define rtag (canary-bldg-tag off-rax))

  ;; Step at frame 10: jump camera to (56.5, 34.5)
  (set-canary-world-frame! w 10)
  (define jump-res
    (fairplay-step-result
     (fairplay-camera-move 56.5 34.5 #f)
     '()
     (mk-fb 10 56.5 34.5)
     (fairplay-telemetry 0 1 0 0 0 0 0 0.0 0.0 2.0)))
  (canary-verify-wire-step! w jump-res '())
  (check-equal? (canary-world-fixation-4f-violations w) 0)

  ;; Step at frame 12 (dt=2 < 4f fixation): viewport-screen build command violates 4f fixation!
  (set-canary-world-frame! w 12)
  (define early-res
    (fairplay-step-result
     #f
     (list (fairplay-unit-cmd 319 'point 56.5 34.5 0 '(101) #f))
     (mk-fb 12 56.5 34.5)
     (fairplay-telemetry 1 0 1 1 0 0 0 10.0 10.0 2.0)))
  (canary-verify-wire-step! w early-res '())
  (check-equal? (canary-world-fixation-4f-violations w) 1)

  ;; Step at frame 16 (dt=6 >= 4f fixation): off-screen Barracks train (560) WITHOUT wire CG -> violation!
  (set-canary-world-frame! w 16)
  (define unbound-train-res
    (fairplay-step-result
     #f
     (list (fairplay-unit-cmd 560 'none 0.0 0.0 0 (list rtag) #f))
     (mk-fb 16 56.5 34.5)
     (fairplay-telemetry 1 0 1 1 0 0 0 10.0 10.0 2.0)))
  (canary-verify-wire-step! w unbound-train-res '())
  (check-equal? (canary-world-offscreen-missing-wire-cg w) 1)

  ;; Now emit explicit wire `(control-group-set 5 (rtag))` and train again -> 0 additional violations!
  (set-canary-world-frame! w 20)
  (canary-verify-wire-step! w unbound-train-res (list (list 'control-group-set 5 (list rtag))))
  (check-equal? (canary-world-offscreen-missing-wire-cg w) 1))

;; =============================================================================
;; 2. LotV Production, Addons, Power Fields, Morphs & Combat Physics Unit Tests
;; =============================================================================

(test-case "Terran TechLab vs Reactor enforcement on unit production"
  (define w (make-canary-world 'tvt_8base_siege_tank_line 'unit_terran 'Terran 'Terran))
  (set-canary-world-minerals! w 1000)
  (set-canary-world-gas! w 500)
  (spawn-bldg! w 1 'supply-depot 28.0 28.0 #:ready? #t)
  (define naked-rax (spawn-bldg! w 1 'barracks 36.0 32.0 #:ready? #t))
  (define rx-rax (spawn-bldg! w 1 'barracks 36.0 36.0 #:ready? #t))
  (set-canary-bldg-addon-kind! rx-rax 'reactor)
  (define tl-rax (spawn-bldg! w 1 'barracks 36.0 28.0 #:ready? #t))
  (define tl-addon (spawn-bldg! w 1 'barracks-techlab 38.5 27.5 #:ready? #t))
  (set-canary-bldg-addon-tag! tl-rax (canary-bldg-tag tl-addon))
  (set-canary-bldg-addon-kind! tl-rax 'techlab)

  ;; Marauder (563) rejected on naked and Reactor Barracks, accepted on TechLab Barracks
  (define fp-mar
    (fairplay-step-result
     #f
     (list (fairplay-unit-cmd 563 'none 0.0 0.0 0
                              (list (canary-bldg-tag naked-rax)
                                    (canary-bldg-tag rx-rax)
                                    (canary-bldg-tag tl-rax))
                              #f))
     (mk-fb 0 32.5 32.5)
     (fairplay-telemetry 1 0 1 1 0 0 0 0.0 0.0 0.0)))
  (execute-wire-commands! w fp-mar)
  (check-equal? (length (canary-bldg-orders naked-rax)) 0)
  (check-equal? (length (canary-bldg-orders rx-rax)) 0)
  (check-equal? (length (canary-bldg-orders tl-rax)) 1)

  ;; Reactor Barracks accepts 2 simultaneous Marine (560) orders; naked accepts only 1
  (define fp-m2
    (fairplay-step-result
     #f
     (list (fairplay-unit-cmd 560 'none 0.0 0.0 0 (list (canary-bldg-tag rx-rax) (canary-bldg-tag naked-rax)) #f)
           (fairplay-unit-cmd 560 'none 0.0 0.0 0 (list (canary-bldg-tag rx-rax) (canary-bldg-tag naked-rax)) #f))
     (mk-fb 0 32.5 32.5)
     (fairplay-telemetry 2 0 2 2 0 0 0 0.0 0.0 0.0)))
  (execute-wire-commands! w fp-m2)
  (check-equal? (length (canary-bldg-orders rx-rax)) 2)
  (check-equal? (length (canary-bldg-orders naked-rax)) 1))

(test-case "Protoss WarpGate cooldown and Pylon / WarpPrismPhasing power circles"
  (define w (make-canary-world 'pvp_26_tempest_and_offscreen_robo 'unit_protoss 'Protoss 'Protoss))
  (set-canary-world-minerals! w 1000)
  (set-canary-world-gas! w 500)
  (set-canary-world-researched-upgrades! w '(warp-gate-research))
  (spawn-bldg! w 1 'pylon 35.0 35.0 #:ready? #t)
  (spawn-bldg! w 1 'cybernetics-core 36.0 34.0 #:ready? #t)
  (define wg (spawn-bldg! w 1 'warp-gate 34.0 36.0 #:ready? #t))
  (define prism (spawn-unit! w 1 'warp-prism-phasing 90.0 90.0))

  (check-true (point-has-ally-pylon-power? w 38.0 38.0))
  (check-true (point-has-ally-pylon-power? w 92.0 90.0))
  (check-false (point-has-ally-pylon-power? w 70.0 70.0))
  (check-equal? (canary-unit-type prism) 'warp-prism-phasing)

  ;; Warp-in Stalker (1414) at unpowered (70, 70) fails; inside Prism power (91, 90) succeeds and sets 23s cooldown!
  (define fp-warp
    (fairplay-step-result
     #f
     (list (fairplay-unit-cmd 1414 'point 70.0 70.0 0 (list (canary-bldg-tag wg)) #f)
           (fairplay-unit-cmd 1414 'point 91.0 90.0 0 (list (canary-bldg-tag wg)) #f))
     (mk-fb 0 90.0 90.0)
     (fairplay-telemetry 2 0 2 2 0 0 0 0.0 0.0 0.0)))
  (execute-wire-commands! w fp-warp)
  (check-equal? (length (canary-world-pending-warps w)) 1)
  (check-equal? (canary-bldg-warp-cd-sec wg) 23.0)
  (advance-world-physics! w 120)
  (check-equal? (hash-ref (canary-world-produced-counts w) 'stalker 0) 1))

(test-case "Zerg Inject, Baneling morph cocoon, and CreepTumorBurrowed maturation"
  (define w (make-canary-world 'zvt_210_marine_33_bane_lurker 'unit_zerg 'Zerg 'Terran))
  (set-canary-world-minerals! w 800)
  (set-canary-world-gas! w 400)
  (spawn-bldg! w 1 'spawning-pool 35.0 35.0 #:ready? #t)
  (spawn-bldg! w 1 'baneling-nest 36.0 32.0 #:ready? #t)
  (define h0 (findf (lambda (b) (and (= (canary-bldg-owner b) 1) (eq? (canary-bldg-type b) 'hatchery)))
                    (canary-world-buildings w)))
  (define q (spawn-unit! w 1 'queen 33.5 33.5))
  (set-canary-unit-energy! q 75.0)
  (define zling (spawn-unit! w 1 'zergling 34.0 34.0))

  ;; Issue Inject (251), Queen Tumor (3691), and Morph Baneling (4121)
  (define fp-z
    (fairplay-step-result
     #f
     (list (fairplay-unit-cmd 251 'unit 32.5 32.5 (canary-bldg-tag h0) (list (canary-unit-tag q)) #f)
           (fairplay-unit-cmd 3691 'point 38.0 34.0 0 (list (canary-unit-tag q)) #f)
           (fairplay-unit-cmd 4121 'none 0.0 0.0 0 (list (canary-unit-tag zling)) #f))
     (mk-fb 0 32.5 32.5)
     (fairplay-telemetry 3 0 3 3 0 0 0 0.0 0.0 0.0)))
  (execute-wire-commands! w fp-z)
  (check-equal? (canary-world-banelings-morphed w) 1)
  (check-equal? (canary-unit-type zling) 'baneling-cocoon)

  ;; Advance 30s (672 frames): Inject pops +3 larva (3 -> 6), Baneling hatches, Tumor matures & cools down!
  (for ([_ (in-range 28)])
    (advance-world-physics! w 24))
  (check-equal? (hash-ref (canary-world-produced-counts w) 'baneling 0) 1)
  (define larva-cnt
    (count (lambda (u) (and (= (canary-unit-owner u) 1) (eq? (canary-unit-type u) 'larva)))
           (canary-world-units w)))
  (check-equal? larva-cnt 6)
  (define burrowed-tumors
    (filter (lambda (b) (and (= (canary-bldg-owner b) 1) (eq? (canary-bldg-type b) 'creep-tumor-burrowed)))
            (canary-world-buildings w)))
  (check-equal? (length burrowed-tumors) 1)
  (check-equal? (canary-bldg-tumor-cd-sec (car burrowed-tumors)) 0.0)

  ;; Multi-building CG 8 research smart-cast dispatches 2nd upgrade to idle Evolution Chamber #2
  (define evo1 (spawn-bldg! w 1 'evolution-chamber 28.0 28.0 #:ready? #t))
  (define evo2 (spawn-bldg! w 1 'evolution-chamber 30.0 28.0 #:ready? #t))
  (set-canary-world-minerals! w 600)
  (set-canary-world-gas! w 600)
  (define fp-evos
    (fairplay-step-result
     #f
     (list (fairplay-unit-cmd 1186 'none 0.0 0.0 0 (list (canary-bldg-tag evo1) (canary-bldg-tag evo2)) #f)
           (fairplay-unit-cmd 1189 'none 0.0 0.0 0 (list (canary-bldg-tag evo1) (canary-bldg-tag evo2)) #f))
     (mk-fb 0 32.5 32.5)
     (fairplay-telemetry 2 0 2 2 0 0 0 0.0 0.0 0.0)))
  (execute-wire-commands! w fp-evos)
  (check-equal? (map canary-order-sym (canary-bldg-orders evo1)) '(zerg-melee-weapons-1))
  (check-equal? (map canary-order-sym (canary-bldg-orders evo2)) '(zerg-ground-armor-1)))

(test-case "Cliff elevation z, Reaper cliff jump, Sieged Tank 13t splash, and Psi Storm AoE"
  (define w (make-canary-world 'all_mass_reaper_cliff_harass 'unit_combat 'Terran 'Terran))
  ;; Reaper at (43.5, 48.0) z=8.0 jumps directly across unpathable cliff y=45..46 onto Main z=12.0!
  (define rpr (spawn-unit! w 2 'reaper 40.0 48.0 #:order-ab 16 #:order-tx 40.0 #:order-ty 42.0))
  (check-equal? (canary-unit-z rpr) 8.0)
  (for ([_ (in-range 10)])
    (advance-world-physics! w 8))
  (check-true (< (canary-unit-y rpr) 44.0))
  (check-equal? (canary-unit-z rpr) 12.0)

  ;; Sieged Tank at 12.5t hits clumped Marines with 13t range + 1.25t splash; Psi Storm damages units in radius
  (define tk (spawn-unit! w 2 'siege-tank-sieged 100.0 100.0 #:order-ab 18))
  (define m1 (spawn-unit! w 1 'marine 88.0 100.0 #:order-ab 18))
  (define m2 (spawn-unit! w 1 'marine 88.6 100.0 #:order-ab 18))
  (set-canary-world-effects!
   w (list (canary-effect 'psi-storm 2 88.0 100.0 1.5 28.0 2.0)))
  (check-not-false tk)
  (advance-world-physics! w 16)
  (check-true (< (canary-unit-hp m1) 45.0))
  (check-true (< (canary-unit-hp m2) 45.0)))

;; =============================================================================
;; 3. Closed-Loop Determinism & Canonical Suite Smoke Tests
;; =============================================================================

(test-case "closed-loop Canary world steps deterministically through bot-runtime + fairplay"
  (define w1 (make-canary-world 'pvt_proxy_concussive_marauder 'det_a 'Terran 'Terran))
  (define w2 (make-canary-world 'pvt_proxy_concussive_marauder 'det_b 'Terran 'Terran))
  (for ([_ (in-range 25)])
    (step-canary-world! w1 8)
    (step-canary-world! w2 8))
  (check-equal? (canary-world-frame w1) 200)
  (check-equal? (canary-world-minerals w1) (canary-world-minerals w2))
  (check-equal? (canary-world-gas w1) (canary-world-gas w2))
  (check-equal? (canary-world-cam-x w1) (canary-world-cam-x w2))
  (check-equal? (canary-world-cam-y w1) (canary-world-cam-y w2))
  (check-equal? (length (canary-world-units w1)) (length (canary-world-units w2)))
  (check-equal? (length (canary-world-buildings w1)) (length (canary-world-buildings w2))))

(test-case "all 84 canonical Canary-84 scenarios are registered and Wave 34..72 physics + telemetry pass"
  (check-equal? (length CANONICAL-CANARY84-SCENARIOS) 84)
  (check-equal? (length CANONICAL-CANARY82-SCENARIOS) 84)
  (check-equal? (length CANONICAL-CANARY64-SCENARIOS) 84)
  (check-equal? CANONICAL-CANARY62-SCENARIOS CANONICAL-CANARY64-SCENARIOS)
  (check-equal? CANONICAL-CANARY60-SCENARIOS CANONICAL-CANARY62-SCENARIOS)
  (check-equal? CANONICAL-CANARY58-SCENARIOS CANONICAL-CANARY60-SCENARIOS)
  (check-equal? CANONICAL-CANARY56-SCENARIOS CANONICAL-CANARY58-SCENARIOS)
  (check-equal? CANONICAL-CANARY54-SCENARIOS CANONICAL-CANARY56-SCENARIOS)
  (check-equal? CANONICAL-CANARY52-SCENARIOS CANONICAL-CANARY54-SCENARIOS)
  (check-equal? CANONICAL-CANARY50-SCENARIOS CANONICAL-CANARY52-SCENARIOS)
  (check-equal? CANONICAL-CANARY48-SCENARIOS CANONICAL-CANARY50-SCENARIOS)
  (check-equal? CANONICAL-CANARY46-SCENARIOS CANONICAL-CANARY48-SCENARIOS)
  (check-equal? CANONICAL-CANARY44-SCENARIOS CANONICAL-CANARY48-SCENARIOS)
  (check-equal? CANONICAL-CANARY42-SCENARIOS CANONICAL-CANARY46-SCENARIOS)
  (check-equal? CANONICAL-CANARY40-SCENARIOS CANONICAL-CANARY46-SCENARIOS)
  (check-equal? CANONICAL-CANARY38-SCENARIOS CANONICAL-CANARY46-SCENARIOS)
  (check-equal? CANONICAL-CANARY36-SCENARIOS CANONICAL-CANARY46-SCENARIOS)
  (check-equal? CANONICAL-CANARY34-SCENARIOS CANONICAL-CANARY46-SCENARIOS)
  (check-equal? CANONICAL-CANARY32-SCENARIOS CANONICAL-CANARY46-SCENARIOS)
  (check-equal? CANONICAL-CANARY30-SCENARIOS CANONICAL-CANARY46-SCENARIOS)
  (check-equal? CANONICAL-CANARY28-SCENARIOS CANONICAL-CANARY46-SCENARIOS)
  (check-equal? CANONICAL-CANARY26-SCENARIOS CANONICAL-CANARY46-SCENARIOS)
  (check-equal? CANONICAL-CANARY24-SCENARIOS CANONICAL-CANARY46-SCENARIOS)
  (check-equal? CANONICAL-CANARY22-SCENARIOS CANONICAL-CANARY46-SCENARIOS)
  (check-equal? CANONICAL-CANARY20-SCENARIOS CANONICAL-CANARY46-SCENARIOS)
  (check-equal? CANONICAL-CANARY18-SCENARIOS CANONICAL-CANARY46-SCENARIOS)
  (check-equal? CANONICAL-CANARY16-SCENARIOS CANONICAL-CANARY46-SCENARIOS)
  (check-equal? CANONICAL-CANARY14-SCENARIOS CANONICAL-CANARY46-SCENARIOS)
  (check-equal? CANONICAL-CANARY12-SCENARIOS CANONICAL-CANARY46-SCENARIOS)
  (check-equal? CANONICAL-CANARY10-SCENARIOS CANONICAL-CANARY46-SCENARIOS)
  (check-equal? CANONICAL-CANARY8-SCENARIOS CANONICAL-CANARY46-SCENARIOS)
  (check-equal? CANONICAL-CANARY6-SCENARIOS CANONICAL-CANARY46-SCENARIOS)
  (check-not-false (memq 'all_scout_peel_and_poke_harvest_parity CANONICAL-CANARY26-SCENARIOS))
  (check-not-false (memq 'zvz_roach_safe_pocket_and_weapons_on CANONICAL-CANARY26-SCENARIOS))
  (check-not-false (memq 'pvp_robo_headroom_gs_nova_and_recall CANONICAL-CANARY26-SCENARIOS))
  (check-not-false (memq 'proxy_4gate_adept_cancel_uproot_and_rocks CANONICAL-CANARY26-SCENARIOS))
  (check-not-false (memq 'zvt_200cap_antilift_and_creep_retry CANONICAL-CANARY26-SCENARIOS))
  (check-not-false (memq 'tvt_deepfog_upgs_reland_and_protoss_perf CANONICAL-CANARY26-SCENARIOS))
  (check-not-false (memq 'zvp_v1parity_3hatch_lurker_burrow_and_fp8_watchtower CANONICAL-CANARY26-SCENARIOS))
  (check-not-false (memq 'tvt_antibc_turret_matrix_and_pvt_observer_airshare CANONICAL-CANARY26-SCENARIOS))
  (check-not-false (memq 'tvt_handoff_escape_leapfrog_and_tvp_ghost_emp_splashsafe CANONICAL-CANARY26-SCENARIOS))
  (check-not-false (memq 'zerg_6base_viper_broodlord_and_protoss_1base_choke_hold CANONICAL-CANARY26-SCENARIOS))
  (check-not-false (memq 'terran_cg8_upgs_supply255_creptdepot_home_land CANONICAL-CANARY26-SCENARIOS))
  (check-not-false (memq 'multiprong_35pct_peel_offscreen_unroot_vc_grad_nuke_workerrush CANONICAL-CANARY26-SCENARIOS))
  (check-not-false (memq 'protoss_5base_pvt_storm_colossus_prism_and_safe_pylon CANONICAL-CANARY26-SCENARIOS))
  (check-not-false (memq 'zerg_213tumor_perf_broodlord_causticspray_flyer_upgs CANONICAL-CANARY26-SCENARIOS))
  (check-not-false (memq 'w41_nuke_320f_keepout_mode_exit_cancel_scan_and_fp2_smart CANONICAL-CANARY26-SCENARIOS))
  (check-not-false (memq 'w41_zvt_hive_t3_ultralisk_viper_abduct_and_cg9_observer CANONICAL-CANARY26-SCENARIOS))
  (check-not-false (memq 'w42_cliff_geyser_stall_break_raven_vanguard_and_viking_15_5t_standoff CANONICAL-CANARY26-SCENARIOS))
  (check-not-false (memq 'w42_worker_rush_2miner_zergling_safe_rear_depot_and_oracle_ht_energy CANONICAL-CANARY26-SCENARIOS))
  (check-not-false (memq 'w43_fp4_relocated_cc_post_coalesce_guard_and_tank_melee_ff_18t_leapfrog CANONICAL-CANARY28-SCENARIOS))
  (check-not-false (memq 'w43_viper_75e_hold_corruptor_bl_staging_owm_lair_unlatch_and_endgame_sweep CANONICAL-CANARY28-SCENARIOS))
  (check-not-false (memq 'w44_cheese_fog_commit_addon_lift_guard_and_cg9_caster_no_amove CANONICAL-CANARY28-SCENARIOS))
  (check-not-false (memq 'w44_cliff_air_convoy_splash_headroom_camera_coframe_and_guardian_shield CANONICAL-CANARY28-SCENARIOS))
  (check-not-false (memq 'w45_pro_cg_egg_hotkey_urgent_retreat_and_prepool_kite_hp_norm CANONICAL-CANARY30-SCENARIOS))
  (check-not-false (memq 'w45_anti_tie_convoy_median_owm_causal_pad_bc_tl_swap_and_pro_spells CANONICAL-CANARY30-SCENARIOS))
  (check-not-false (memq 'w46_pass0d_recon_disjoint_zerg_speed_convoy_rally211_and_prepool_0miner_kite CANONICAL-CANARY32-SCENARIOS))
  (check-not-false (memq 'w46_anti_tempest_bl_unlock_turret_escrow_zero_gas_bile_and_1oc_float CANONICAL-CANARY32-SCENARIOS))
  (check-not-false (memq 'w47_prepool_cyclic_kite_raid_evac_and_iso2_muster_hold CANONICAL-CANARY34-SCENARIOS))
  (check-not-false (memq 'w47_terran_addon_deadlock_viking_cap_outer_aa_and_protoss_comp_spine CANONICAL-CANARY34-SCENARIOS))
  (check-not-false (memq 'w48_vc_cheese_commit_launch_no_early_fallback_and_ring_recon CANONICAL-CANARY36-SCENARIOS))
  (check-not-false (memq 'w48_anti_bc_stargate_focus_tvt_vikings_zvp_harass_and_tank_cannon_guard CANONICAL-CANARY36-SCENARIOS))
  (check-not-false (memq 'w49_worker_rush_cap_pf_discipline_and_endgame_sweep_progress CANONICAL-CANARY38-SCENARIOS))
  (check-not-false (memq 'w49_midgame_tech_floor_tvz_3rdcc_ghost_cap_runby_and_rally_muster CANONICAL-CANARY38-SCENARIOS))
  (check-not-false (memq 'w50_unclamped_worker_sat_mule_first_stacked_inject_and_terran_ring_recon CANONICAL-CANARY40-SCENARIOS))
  (check-not-false (memq 'w50_tvt_presiege_early_wipe_retreat_deathball_hold_rax_scale_and_zero_sav_archon CANONICAL-CANARY40-SCENARIOS))
  (check-not-false (memq 'w51_universal_weapons_first_upgrades_vc_bailout_gas_freeze_and_ghost_cap CANONICAL-CANARY42-SCENARIOS))
  (check-not-false (memq 'w51_mixed_anti_pf_tank_sentry_gs_ht_storm_robo_waste_and_biotank_sync CANONICAL-CANARY42-SCENARIOS))
  (check-not-false (memq 'w52_nat_cc_unblocked_rax_cap_unified_inject_and_mule_first_tactical_scans CANONICAL-CANARY44-SCENARIOS))
  (check-not-false (memq 'w52_tvp_no_bc_corruptor_escrow_viper_defend_wipe_terran_coh_and_endgame_untrap CANONICAL-CANARY44-SCENARIOS))
  (check-not-false (memq 'w53_protoss_static_cap_lurker_splash_800m_flush_415_bays_and_idle_forge CANONICAL-CANARY46-SCENARIOS))
  (check-not-false (memq 'w53_universal_high_gas_escrow_queen_cap_anti_tank_pf_and_200sup_tvt_perf CANONICAL-CANARY46-SCENARIOS))
  (check-not-false (memq 'w54_fp7_corner_pan_adept_shade_evac_gas_floor_vc_terran_and_zvz_drone CANONICAL-CANARY48-SCENARIOS))
  (check-not-false (memq 'w54_defend_retreat_upg_margin_tvt_closeout_8nx_static_cap_escrow_and_zvz_muta CANONICAL-CANARY48-SCENARIOS))
  (check-not-false (memq 'w55_ta_storm_uncond_pvt_bio_core_zvt_bl_viper_tvt_medivac_parity_and_owm_neg CANONICAL-CANARY50-SCENARIOS))
  (check-not-false (memq 'w55_multibase_breach_retreat_allrace_cohesion_midlate_evac_harass_inject_viper CANONICAL-CANARY50-SCENARIOS))
  (check-not-false (memq 'w56_p0_aoe_dodge_stimmed_marine_kite_tempest_bane_and_closeout_no_yoyo CANONICAL-CANARY52-SCENARIOS))
  (check-not-false (memq 'w56_pro_openings_forward_warpin_prism_widow_mine_dwell_bile_snipe_and_neural CANONICAL-CANARY52-SCENARIOS))
  (check-not-false (memq 'w57_viking_air_kite_capital_muster_thor_surge_and_universal_disengage_evac CANONICAL-CANARY54-SCENARIOS))
  (check-not-false (memq 'w57_proxy_215_bailout_reaper_def_pvt_mech_obs_mine_gate_owm_wipe_and_5x_sweep CANONICAL-CANARY54-SCENARIOS))
  (check-not-false (memq 'w58_prepool_surround_proxy_cannon_reaper_ranged_1base_evac_and_650f_inject CANONICAL-CANARY56-SCENARIOS))
  (check-not-false (memq 'w58_corruptor_tempest_kite_viking_guard_disengage_ht_bl_comp_and_owm_10b CANONICAL-CANARY56-SCENARIOS))
  (check-not-false (memq 'w59_zerg_cg2_roach_terran_cg9_pooled_retreat_3x_closeout_and_zvp_lurker_upg CANONICAL-CANARY58-SCENARIOS))
  (check-not-false (memq 'w59_mine_358f_bile_cadence_tank_standoff_tempest_focus_def_econ_creep_and_vct_nat CANONICAL-CANARY58-SCENARIOS))
  (check-not-false (memq 'w60_owm_midlate_unclamp_bio_shield_conc_tvp_ghost_and_tvz_nat_fac_balance CANONICAL-CANARY60-SCENARIOS))
  (check-not-false (memq 'w60_zerg_missile_track_zvz_ling_decay_zero_cd_overseer_spore_bstar_28m_sweep_and_cannon_standoff CANONICAL-CANARY60-SCENARIOS))

  ;; Quick physics check on Wave 35 abilities (76 GS, 2346 Nova, 3757 Recall, 2544/2594 Adept, 1725/1729 Spine)
  (define wp (make-canary-world 'pvp_robo_headroom_gs_nova_and_recall 'unit_w35 'Protoss 'Protoss))
  (define nx0 (findf (lambda (b) (and (= (canary-bldg-owner b) 1) (eq? (canary-bldg-type b) 'nexus)))
                     (canary-world-buildings wp)))
  (set-canary-bldg-energy! nx0 75.0)
  (canary-apply-wire-cg-cmd! wp (list 'control-group-set 4 (list (canary-bldg-tag nx0))))
  (define imm0 (spawn-unit! wp 1 'immortal 110.0 110.0))
  (define adp0 (spawn-unit! wp 1 'adept 90.0 90.0))
  (execute-wire-commands!
   wp
   (fairplay-step-result
    #f
    (list (fairplay-unit-cmd 3757 'point 110.0 110.0 0 (list (canary-bldg-tag nx0)) #f)
          (fairplay-unit-cmd 2544 'point 98.0 98.0 0 (list (canary-unit-tag adp0)) #f))
    (mk-fb 0 110.0 110.0)
    (fairplay-telemetry 2 0 2 2 0 0 0 0.0 0.0 0.0)))
  (check-true (< (canary-unit-x imm0) 40.0))
  (execute-wire-commands!
   wp
   (fairplay-step-result
    #f
    (list (fairplay-unit-cmd 2594 'none 0.0 0.0 0 (list (canary-unit-tag adp0)) #f))
    (mk-fb 8 32.5 32.5)
    (fairplay-telemetry 1 0 1 1 0 0 0 0.0 0.0 0.0)))
  (check-equal? (count (lambda (u) (and (> (canary-unit-hp u) 0.0) (eq? (canary-unit-type u) 'adept-phase-shift)))
                       (canary-world-units wp))
                0)

  ;; Wave 36 physics check: WarpPrism 913 unload & Corruptor air weapon vs FactoryFlying
  (define prm0 (spawn-unit! wp 1 'warp-prism 80.0 80.0))
  (set-canary-unit-in-bunker-tag! imm0 (canary-unit-tag prm0))
  (execute-wire-commands!
   wp
   (fairplay-step-result
    #f
    (list (fairplay-unit-cmd 913 'point 82.0 81.0 0 (list (canary-unit-tag prm0)) #f))
    (mk-fb 16 80.0 80.0)
    (fairplay-telemetry 1 0 1 1 0 0 0 0.0 0.0 0.0)))
  (check-false (canary-unit-in-bunker-tag imm0))
  (check-equal? (canary-unit-x imm0) 82.0)
  (define ff0 (spawn-bldg! wp 2 'factory-flying 120.0 120.0 #:ready? #t))
  (set-canary-bldg-flying?! ff0 #t)
  (spawn-unit! wp 1 'corruptor 116.0 120.0 #:order-ab 23 #:order-tx 120.0 #:order-ty 120.0)
  (advance-world-physics! wp 32)
  (check-true (< (canary-bldg-hp ff0) 1250.0))

  ;; Wave 37 physics check: ViperConsume 2073, Raven Matrix 3747, ThorAP 2362 & Hallucination Oracle 2114
  (define vp0 (spawn-unit! wp 1 'viper 34.0 34.0))
  (set-canary-unit-energy! vp0 35.0)
  (define rv0 (spawn-unit! wp 1 'raven 70.0 70.0))
  (set-canary-unit-energy! rv0 90.0)
  (define th0 (spawn-unit! wp 1 'thor 95.0 95.0))
  (define sn0 (spawn-unit! wp 1 'sentry 33.0 33.0))
  (set-canary-unit-energy! sn0 90.0)
  (define bc0 (spawn-unit! wp 2 'battlecruiser 76.0 70.0 #:order-ab 18))
  (execute-wire-commands!
   wp
   (fairplay-step-result
    #f
    (list (fairplay-unit-cmd 2073 'unit 32.5 32.5 (canary-bldg-tag nx0) (list (canary-unit-tag vp0)) #f)
          (fairplay-unit-cmd 3747 'unit 76.0 70.0 (canary-unit-tag bc0) (list (canary-unit-tag rv0)) #f)
          (fairplay-unit-cmd 2362 'none 0.0 0.0 0 (list (canary-unit-tag th0)) #f)
          (fairplay-unit-cmd 2114 'none 0.0 0.0 0 (list (canary-unit-tag sn0)) #f))
    (mk-fb 24 32.5 32.5)
    (fairplay-telemetry 4 0 4 4 0 0 0 0.0 0.0 0.0)))
  (check-true (>= (canary-unit-energy vp0) 95.0))
  (check-equal? (canary-unit-type th0) 'thor-ap)
  (check-equal? (hash-ref (canary-world-script-state wp) 'raven-matrix-3747-casts 0) 1)
  (check-equal? (hash-ref (canary-world-script-state wp) 'hallucination-oracle-2114-casts 0) 1)

  ;; Wave 38 physics check: Ghost EMP 1628, Viper Abduct 2067, Ramp Force Field 1526 & Nexus 4126 1344f CD
  (define gh0 (spawn-unit! wp 1 'ghost 74.0 70.0))
  (set-canary-unit-energy! gh0 100.0)
  (define ea0 (spawn-unit! wp 2 'archon 78.0 70.0 #:order-ab 18))
  (set-canary-unit-energy! vp0 150.0)
  (set-canary-unit-x! vp0 71.0)
  (set-canary-unit-y! vp0 70.0)
  (set-canary-unit-energy! sn0 30.0)
  (set-canary-bldg-energy! nx0 120.0)
  (set-canary-world-frame! wp 2000)
  (execute-wire-commands!
   wp
   (fairplay-step-result
    #f
    (list (fairplay-unit-cmd 1628 'point 78.0 70.0 0 (list (canary-unit-tag gh0)) #f)
          (fairplay-unit-cmd 2067 'unit 78.0 70.0 (canary-unit-tag ea0) (list (canary-unit-tag vp0)) #f)
          (fairplay-unit-cmd 4126 'unit 33.0 33.0 (canary-unit-tag sn0) (list (canary-bldg-tag nx0)) #f)
          (fairplay-unit-cmd 1526 'point 36.0 34.0 0 (list (canary-unit-tag sn0)) #f))
    (mk-fb 2000 74.0 70.0)
    (fairplay-telemetry 4 0 4 4 0 0 0 0.0 0.0 0.0)))
  (check-equal? (hash-ref (canary-world-script-state wp) 'emp-round-1628-casts 0) 1)
  (check-equal? (hash-ref (canary-world-script-state wp) 'viper-abduct-2067-casts 0) 1)
  (check-equal? (hash-ref (canary-world-script-state wp) 'energy-recharge-4126-casts 0) 1)
  (check-equal? (hash-ref (canary-world-script-state wp) 'ramp-force-field-1526-casts 0) 1)
  (set-canary-world-frame! wp 2100)
  (execute-wire-commands!
   wp
   (fairplay-step-result
    #f
    (list (fairplay-unit-cmd 4126 'unit 33.0 33.0 (canary-unit-tag sn0) (list (canary-bldg-tag nx0)) #f))
    (mk-fb 2100 33.0 33.0)
    (fairplay-telemetry 1 0 1 1 0 0 0 0.0 0.0 0.0)))
  (check-equal? (hash-ref (canary-world-script-state wp) 'energy-recharge-4126-cd-violations 0) 1)

  ;; Wave 39 physics check: Orbital Extra Supplies 255 (+8 cap), crept-tile Depot reject, & Nuke >= 11.5t evac
  (define wt39 (make-canary-world 'terran_cg8_upgs_supply255_creptdepot_home_land 'unit_w39 'Terran 'Zerg))
  (define oc39 (spawn-bldg! wt39 1 'orbital-command 35.5 32.5 #:ready? #t))
  (set-canary-bldg-energy! oc39 65.0)
  (define dep39 (spawn-bldg! wt39 1 'supply-depot-lowered 38.0 34.0 #:ready? #t))
  (spawn-bldg! wt39 2 'creep-tumor-burrowed 52.0 34.5 #:ready? #t)
  (refresh-creep-grid! wt39)
  (define scv39 (findf (lambda (u) (and (= (canary-unit-owner u) 1) (eq? (canary-unit-type u) 'scv)))
                       (canary-world-units wt39)))
  (set-canary-world-minerals! wt39 300)
  (set-canary-world-effects! wt39 (list (canary-effect 'nuke-dot 2 35.0 35.0 8.0 0.0 10.0)))
  (execute-wire-commands!
   wt39
   (fairplay-step-result
    #f
    (list (fairplay-unit-cmd 255 'unit 38.0 34.0 (canary-bldg-tag dep39) (list (canary-bldg-tag oc39)) #f)
          (fairplay-unit-cmd 319 'point 53.0 34.5 0 (list (canary-unit-tag scv39)) #f)
          (fairplay-unit-cmd 16 'point 20.0 20.0 0 (list (canary-unit-tag scv39)) #f))
    (mk-fb 100 35.5 32.5)
    (fairplay-telemetry 3 0 3 3 0 0 0 0.0 0.0 0.0)))
  (check-equal? (hash-ref (canary-world-script-state wt39) 'supply-drop-255-casts 0) 1)
  (check-equal? (hash-ref (canary-world-script-state wt39) 'crept-tile-depot-cmds 0) 1)
  (check-equal? (length (canary-world-action-errors wt39)) 1)
  (check-equal? (hash-ref (canary-world-script-state wt39) 'nuke-evac-ge11-5t-batches 0) 1)

  ;; Wave 40 physics check: coordinated Corruptor Caustic Spray 2324 & Colossus rear-leash vs 13t SiegeTank
  (define wz40 (make-canary-world 'zerg_213tumor_perf_broodlord_causticspray_flyer_upgs 'unit_w40 'Zerg 'Protoss))
  (define enx40 (spawn-bldg! wz40 2 'nexus 120.0 120.0 #:ready? #t))
  (define c40a (spawn-unit! wz40 1 'corruptor 115.0 120.0))
  (define c40b (spawn-unit! wz40 1 'corruptor 115.5 120.5))
  (define col40 (spawn-unit! wz40 1 'colossus 100.0 100.0))
  (spawn-unit! wz40 2 'siege-tank-sieged 111.0 100.0 #:order-ab 18)
  (execute-wire-commands!
   wz40
   (fairplay-step-result
    #f
    (list (fairplay-unit-cmd 2324 'unit 120.0 120.0 (canary-bldg-tag enx40)
                             (list (canary-unit-tag c40a) (canary-unit-tag c40b)) #f)
          (fairplay-unit-cmd 16 'point 97.5 100.0 0 (list (canary-unit-tag col40)) #f))
    (mk-fb 120 115.0 120.0)
    (fairplay-telemetry 2 0 2 2 0 0 0 0.0 0.0 0.0)))
  (check-equal? (hash-ref (canary-world-script-state wz40) 'caustic-spray-2324-casts 0) 1)
  (check-equal? (hash-ref (canary-world-script-state wz40) 'caustic-spray-2324-max-batch 0) 2)
  (check-equal? (hash-ref (canary-world-script-state wz40) 'colossus-rear-leash-holds 0) 1)
  (check-equal? (hash-ref (canary-world-script-state wz40) 'colossus-inward-dive-violations 0) 0)

  ;; Wave 42 physics check: Raven AAM 3753, Oracle Stasis Ward 2505, & OrbitalCommandFlying 3678 crept reject -> reland
  (define wt42 (make-canary-world 'w42_cliff_geyser_stall_break_raven_vanguard_and_viking_15_5t_standoff 'unit_w42 'Terran 'Protoss))
  (define rv42 (spawn-unit! wt42 1 'raven 100.0 100.0))
  (set-canary-unit-energy! rv42 120.0)
  (define et42 (spawn-unit! wt42 2 'tempest 108.5 100.0 #:order-ab 18))
  (define or42 (spawn-unit! wt42 1 'oracle 80.0 80.0))
  (set-canary-unit-energy! or42 75.0)
  (define foc42 (spawn-bldg! wt42 1 'orbital-command-flying 55.0 34.5 #:ready? #t))
  (set-canary-bldg-flying?! foc42 #t)
  (hash-set! (canary-world-script-state wt42) 'w42-reland-test-oc-tag (canary-bldg-tag foc42))
  (execute-wire-commands!
   wt42
   (fairplay-step-result
    #f
    (list (fairplay-unit-cmd 3753 'unit 108.5 100.0 (canary-unit-tag et42) (list (canary-unit-tag rv42)) #f)
          (fairplay-unit-cmd 2505 'point 82.0 80.0 0 (list (canary-unit-tag or42)) #f)
          (fairplay-unit-cmd 3678 'point 56.5 34.5 0 (list (canary-bldg-tag foc42)) #f))
    (mk-fb 140 100.0 100.0)
    (fairplay-telemetry 3 0 3 3 0 0 0 0.0 0.0 0.0)))
  (check-equal? (hash-ref (canary-world-script-state wt42) 'raven-aam-3753-casts 0) 1)
  (check-equal? (hash-ref (canary-world-script-state wt42) 'oracle-stasis-ward-2505-casts 0) 1)
  (check-true (canary-bldg-flying? foc42))
  (execute-wire-commands!
   wt42
   (fairplay-step-result
    #f
    (list (fairplay-unit-cmd 3678 'point 38.5 66.5 0 (list (canary-bldg-tag foc42)) #f))
    (mk-fb 148 38.5 66.5)
    (fairplay-telemetry 1 0 1 1 0 0 0 0.0 0.0 0.0)))
  (check-false (canary-bldg-flying? foc42))
  (check-equal? (canary-bldg-type foc42) 'orbital-command)
  (check-true (hash-ref (canary-world-script-state wt42) 'w42-oc-relanded-clean-pad? #f))

  ;; Wave 43 physics check: Sieged Tank splash-safe enemy structure redirect & melee-overrun MORPH_UNSIEGE 390
  (define wt43 (make-canary-world 'w43_fp4_relocated_cc_post_coalesce_guard_and_tank_melee_ff_18t_leapfrog 'unit_w43 'Terran 'Protoss))
  (define tk43 (spawn-unit! wt43 1 'siege-tank-sieged 96.0 96.0))
  (define py43 (spawn-bldg! wt43 2 'pylon 105.0 100.0 #:ready? #t))
  (hash-set! (canary-world-script-state wt43) 'w43-watch-tank-ff #t)
  (hash-set! (canary-world-script-state wt43) 'w43-watch-tank-melee-unsiege #t)
  (execute-wire-commands!
   wt43
   (fairplay-step-result
    #f
    (list (fairplay-unit-cmd 23 'unit 105.0 100.0 (canary-bldg-tag py43) (list (canary-unit-tag tk43)) #f)
          (fairplay-unit-cmd 390 'none 0.0 0.0 0 (list (canary-unit-tag tk43)) #f))
    (mk-fb 160 100.0 98.0)
    (fairplay-telemetry 2 0 2 2 0 0 0 0.0 0.0 0.0)))
  (check-equal? (hash-ref (canary-world-script-state wt43) 'w43-tank-safe-struct-redirects 0) 1)
  (check-equal? (hash-ref (canary-world-script-state wt43) 'w43-tank-melee-overrun-390 0) 1)
  (check-equal? (canary-unit-type tk43) 'siege-tank)

  ;; Wave 44 physics check: pre-impact GuardianShield 76 <= 11.5t & 2-Immortal batched Move 16 release
  (define wp44 (make-canary-world 'w44_cliff_air_convoy_splash_headroom_camera_coframe_and_guardian_shield 'unit_w44 'Protoss 'Terran))
  (define sn44 (spawn-unit! wp44 1 'sentry 96.0 97.5))
  (set-canary-unit-energy! sn44 95.0)
  (spawn-unit! wp44 2 'marine 96.0 108.5 #:order-ab 18)
  (define im44a (spawn-unit! wp44 1 'immortal 56.5 34.5))
  (define im44b (spawn-unit! wp44 1 'immortal 57.2 34.5))
  (hash-set! (canary-world-script-state wp44) 'w44-watch-preimpact-gs #t)
  (hash-set! (canary-world-script-state wp44) 'w44-watch-2immortal-reinforce #t)
  (hash-set! (canary-world-script-state wp44) 'w44-reinforce-imm-tags
             (list (canary-unit-tag im44a) (canary-unit-tag im44b)))
  (execute-wire-commands!
   wp44
   (fairplay-step-result
    #f
    (list (fairplay-unit-cmd 76 'none 0.0 0.0 0 (list (canary-unit-tag sn44)) #f)
          (fairplay-unit-cmd 16 'point 80.0 80.0 0 (list (canary-unit-tag im44a) (canary-unit-tag im44b)) #f))
    (mk-fb 180 96.0 95.8)
    (fairplay-telemetry 2 0 2 2 0 0 0 0.0 0.0 0.0)))
  (check-equal? (hash-ref (canary-world-script-state wp44) 'w44-preimpact-gs-76-casts 0) 1)
  (check-equal? (hash-ref (canary-world-script-state wp44) 'w44-2immortal-batch-move-releases 0) 1)

  ;; Wave 45 physics check: Overseer 181, Ravager Bile 2338, Ghost Snipe 2714, & egg-hotkey wire CG bind
  (define w45 (make-canary-world 'w45_pro_cg_egg_hotkey_urgent_retreat_and_prepool_kite_hp_norm 'unit_w45 'Zerg 'Terran))
  (define ov45 (spawn-unit! w45 1 'overseer 90.0 90.0))
  (set-canary-unit-energy! ov45 90.0)
  (define rv45 (spawn-unit! w45 1 'ravager 92.0 92.0))
  (define gh45 (spawn-unit! w45 1 'ghost 93.0 92.0))
  (set-canary-unit-energy! gh45 80.0)
  (define ev45 (spawn-unit! w45 2 'viper 98.0 92.0 #:order-ab 18))
  (define eg45 (spawn-unit! w45 1 'egg 32.5 32.5))
  (canary-apply-wire-cg-cmd! w45 (list 'control-group-append 1 (list (canary-unit-tag eg45))))
  (execute-wire-commands!
   w45
   (fairplay-step-result
    #f
    (list (fairplay-unit-cmd 181 'none 0.0 0.0 0 (list (canary-unit-tag ov45)) #f)
          (fairplay-unit-cmd 2338 'point 98.0 92.0 0 (list (canary-unit-tag rv45)) #f)
          (fairplay-unit-cmd 2714 'unit 98.0 92.0 (canary-unit-tag ev45) (list (canary-unit-tag gh45)) #f))
    (mk-fb 200 32.5 32.5)
    (fairplay-telemetry 3 0 3 3 0 0 0 0.0 0.0 0.0)))
  (check-equal? (hash-ref (canary-world-script-state w45) 'w45-egg-hotkey-cg1-binds 0) 1)
  (check-equal? (hash-ref (canary-world-script-state w45) 'w45-overseer-181-casts 0) 1)
  (check-equal? (hash-ref (canary-world-script-state w45) 'w45-ravager-bile-2338-casts 0) 1)
  (check-equal? (hash-ref (canary-world-script-state w45) 'w45-ghost-snipe-2714-casts 0) 1)

  ;; Wave 46 physics check: Zerg Hatchery combat rally 211 & Oracle Stasis Ward 2505 trap spawn
  (define w46 (make-canary-world 'w46_pass0d_recon_disjoint_zerg_speed_convoy_rally211_and_prepool_0miner_kite 'unit_w46 'Zerg 'Protoss))
  (define h46 (findf (lambda (b) (and (= (canary-bldg-owner b) 1) (eq? (canary-bldg-type b) 'hatchery)))
                     (canary-world-buildings w46)))
  (execute-wire-commands!
   w46
   (fairplay-step-result
    #f
    (list (fairplay-unit-cmd 211 'point 50.0 36.0 0 (list (canary-bldg-tag h46)) #f))
    (mk-fb 220 50.0 36.0)
    (fairplay-telemetry 1 0 1 1 0 0 0 0.0 0.0 0.0)))
  (check-equal? (hash-ref (canary-world-script-state w46) 'w46-hatch-rally-211-cmds 0) 1)
  (check-equal? (canary-bldg-rally-x h46) 50.0)
  (check-equal? (canary-bldg-rally-y h46) 36.0)

  ;; Wave 62..72 Canary-84 physics check: CANONICAL-CANARY84-SCENARIOS = 84, Infestor Neural 249, & extra buffs
  (check-equal? (length CANONICAL-CANARY84-SCENARIOS) 84)
  (check-equal? (length CANONICAL-CANARY82-SCENARIOS) 84)
  (check-equal? (length CANONICAL-CANARY80-SCENARIOS) 84)
  (check-equal? (length CANONICAL-CANARY64-SCENARIOS) 84)
  (check-equal? (length CANONICAL-CANARY62-SCENARIOS) 84)
  (check-equal? (length CANONICAL-CANARY60-SCENARIOS) 84)
  (check-equal? (length CANONICAL-CANARY58-SCENARIOS) 84)
  (check-equal? (length CANONICAL-CANARY56-SCENARIOS) 84)
  (check-equal? (length CANONICAL-CANARY54-SCENARIOS) 84)
  (check-equal? (length CANONICAL-CANARY52-SCENARIOS) 84)
  (check-true (and (memq 'w72_continuous_no72_worker_curve_escrow_bypass_and_ravager_cap CANONICAL-CANARY84-SCENARIOS) #t))
  (check-true (and (memq 'w72_strategic_recall_outer_base_retention_and_standoff_casters CANONICAL-CANARY84-SCENARIOS) #t))
  (check-true (and (memq 'w71_vc_non_abort_and_8to10m_rax_gate_quartet CANONICAL-CANARY82-SCENARIOS) #t))
  (check-true (and (memq 'w71_twin_iql_cvar_arbiter_and_tempest_tank_muster CANONICAL-CANARY82-SCENARIOS) #t))
  (check-true (and (memq 'w57_viking_air_kite_capital_muster_thor_surge_and_universal_disengage_evac CANONICAL-CANARY56-SCENARIOS) #t))
  (check-true (and (memq 'w57_proxy_215_bailout_reaper_def_pvt_mech_obs_mine_gate_owm_wipe_and_5x_sweep CANONICAL-CANARY56-SCENARIOS) #t))
  (check-true (and (memq 'w58_prepool_surround_proxy_cannon_reaper_ranged_1base_evac_and_650f_inject CANONICAL-CANARY56-SCENARIOS) #t))
  (check-true (and (memq 'w58_corruptor_tempest_kite_viking_guard_disengage_ht_bl_comp_and_owm_10b CANONICAL-CANARY56-SCENARIOS) #t))
  (check-true (and (memq 'w59_zerg_cg2_roach_terran_cg9_pooled_retreat_3x_closeout_and_zvp_lurker_upg CANONICAL-CANARY58-SCENARIOS) #t))
  (check-true (and (memq 'w59_mine_358f_bile_cadence_tank_standoff_tempest_focus_def_econ_creep_and_vct_nat CANONICAL-CANARY58-SCENARIOS) #t))
  (check-true (and (memq 'w60_owm_midlate_unclamp_bio_shield_conc_tvp_ghost_and_tvz_nat_fac_balance CANONICAL-CANARY60-SCENARIOS) #t))
  (check-true (and (memq 'w60_zerg_missile_track_zvz_ling_decay_zero_cd_overseer_spore_bstar_28m_sweep_and_cannon_standoff CANONICAL-CANARY60-SCENARIOS) #t))
  (check-true (and (memq 'w61_vc_cheese_proxy_fixes_prepool_surround_and_zerg_pvt_anti_tank_muta_comp CANONICAL-CANARY62-SCENARIOS) #t))
  (check-true (and (memq 'w61_proportional_tank_standoff_mine_reload_tempest_focus_cg9_cg2_and_neural_owm CANONICAL-CANARY62-SCENARIOS) #t))
  (check-true (and (memq 'w62_prepool_latched_surround_post12m_mule_vc_openings_and_tvp_ghost_vik_zvz_chargelot CANONICAL-CANARY64-SCENARIOS) #t))
  (check-true (and (memq 'w62_viking_land_guard_staggered_tank_leapfrog_anti_ghost_3obs_cannon_tempo_and_cg_telemetry CANONICAL-CANARY64-SCENARIOS) #t))
  (define w56 (make-canary-world 'w56_pro_openings_forward_warpin_prism_widow_mine_dwell_bile_snipe_and_neural
                                 'unit_w56 'Zerg 'Terran))
  (set-canary-world-researched-upgrades! w56 '(neural-parasite))
  (define inf56 (spawn-unit! w56 1 'infestor 90.0 90.0))
  (set-canary-unit-energy! inf56 125.0)
  (define ebc56 (spawn-unit! w56 2 'battlecruiser 97.5 90.0 #:order-ab 18))
  (execute-wire-commands!
   w56
   (fairplay-step-result
    #f
    (list (fairplay-unit-cmd 249 'unit 97.5 90.0 (canary-unit-tag ebc56) (list (canary-unit-tag inf56)) #f))
    (mk-fb 240 94.0 90.0)
    (fairplay-telemetry 1 0 1 1 0 0 0 0.0 0.0 0.0)))
  (check-equal? (hash-ref (canary-world-script-state w56) 'w56-s52-neural-249 0) 1)
  (check-true (<= (canary-unit-energy inf56) 26.0))

  (define sr
    (run-canary-subrun 'all_scout_peel_and_poke_harvest_parity 'short_smoke 'Zerg 'Zerg 85.0 #:dt-frames 8))
  (check-equal? (hash-ref sr 'scenario_id) "all_scout_peel_and_poke_harvest_parity")
  (check-true (> (hash-ref sr 'frames_simulated) 1800))
  (check-true (<= (hash-ref sr 'peak_lone_scout_peeled_workers) 1))
  (check-equal? (hash-ref sr 'clump_6plus_patch_evac_cmds) 0)
  (check-equal? (hash-ref sr 'reinforce_swept_into_cg1) 0)
  (define fp (hash-ref sr 'fairplay))
  (check-equal? (hash-ref fp 'fixation_4f_violations) 0)
  (check-true (<= (hash-ref fp 'peak_60s_apm) 380.0))
  (check-true (<= (hash-ref fp 'peak_60s_spm) 42.0)))
