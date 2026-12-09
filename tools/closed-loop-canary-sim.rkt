#lang racket/base

;; =============================================================================
;; `tools/closed-loop-canary-sim.rkt`
;; End-to-End Closed-Loop Canary-6 SC2 World & Wire Fair-Play Simulator.
;;
;; Runs the live v2 cognitive & fair-play pipeline in closed loop:
;;   obs-hash -> `step-live-bot-runtime!` (`lib/bot-runtime.rkt`)
;;            -> `step-human-attention-controller!` (`lib/fairplay/`)
;;            -> `camera-scheduler.rkt` + `selection-batcher.rkt`
;;            -> Wire Action Verifier + Deterministic LotV World Physics.
;;
;; Models:
;;   - Real `(cam-x, cam-y)` viewport (`24x16`) + `4f` post-jump visual fixation
;;   - Independent wire `CG 0..9` table updated ONLY from emitted wire
;;     `action_control_group` commands (plus comparative controller CG snapshot)
;;   - Unit production timers & Terran addon enforcement (`TechLab` vs `Reactor`)
;;   - Protoss `WarpGate` cooldowns + `Pylon` (`6.5t`) / `WarpPrismPhasing` (`3.75t`) power
;;   - Zerg `Larva` passive/Inject spawn + `morph-unit-batch` (`Baneling`, `Ravager`,
;;     `Lurker`, `BroodLord`, `Overseer`) + `CreepTumorBurrowed` maturation & spread
;;   - Full LotV upgrades (`+1/+2/+3`, `Stimpack`, `CentrifugalHooks`, `Blink`,
;;     `Charge`, `SeismicSpines`, etc.)
;;   - Spatial movement, cliff elevation `z` (`8.0` vs `12.0` + ramp + Reaper cliff
;;     jumps), high-ground vision, Sieged Tank `13.0t` splash, `Psionic Storm`
;;     hazard effects, `Bunker` garrison + SCV `Repair` (`3685`), and drip-feed tracking.
;; =============================================================================

(require json
         racket/cmdline
         racket/file
         racket/flonum
         racket/format
         racket/future
         racket/list
         racket/match
         racket/math
         racket/path
         racket/place
         racket/port
         racket/runtime-path
         racket/set
         racket/string
         "../lib/sc2-game-constants.rkt"
         "../lib/sc2-tech-graph.rkt"
         "../lib/bot-runtime.rkt"
         (only-in "../builds/schema.rkt"
                  bo-playbook?
                  bo-playbook-id)
         (only-in "../lib/macro/macro-types.rkt"
                  macro-engine-state?
                  macro-engine-state-active-playbook
                  macro-engine-state-bo-handoff-active?
                  set-macro-engine-state-bo-handoff-active?!
                  macro-engine-state-last-comp-mix
                  macro-engine-state-cap-air-latched?
                  set-macro-engine-state-cap-air-latched?!)
         (only-in "../lib/tactics/tactics-engine.rkt"
                  tactics-engine-state?
                  tactics-engine-state-registry)
         (only-in "../lib/tactics/squad-registry.rkt"
                  squad-registry-squads
                  squad-registry-tag-owner
                  squad-registry-visited-sweep-pads
                  squad-registry-owner-of
                  squad-registry-tags-for
                  squad-record-state
                  set-squad-record-state!
                  squad-record-objective-x
                  squad-record-objective-y)
         (only-in "../builds/registry.rkt"
                  cheese-build-spec?
                  cheese-build-spec-id)
         (only-in "../lib/tactics/squad-micro.rkt"
                  compute-convoy-anchor-paced-target)
         (only-in "../lib/opponent-world-model.rkt"
                  owm-estimated-enemy-bases
                  opponent-world-model-last-summary
                  opponent-world-summary?
                  opponent-world-summary-known-bldg-counts
                  owm-early-pool-latched?
                  owm-upper-quantile-fog-army-value)
         "../lib/fairplay/fairplay-types.rkt"
         "../lib/fairplay/human-attention-controller.rkt"
         "../lib/fairplay/camera-scheduler.rkt"
         "../lib/fairplay/selection-batcher.rkt"
         "audit-human-fairplay.rkt")

(provide
 CANONICAL-CANARY42-SCENARIOS
 CANONICAL-CANARY40-SCENARIOS
 CANONICAL-CANARY38-SCENARIOS
 CANONICAL-CANARY36-SCENARIOS
 CANONICAL-CANARY34-SCENARIOS
 CANONICAL-CANARY32-SCENARIOS
 CANONICAL-CANARY30-SCENARIOS
 CANONICAL-CANARY28-SCENARIOS
 CANONICAL-CANARY26-SCENARIOS
 CANONICAL-CANARY24-SCENARIOS
 CANONICAL-CANARY22-SCENARIOS
 CANONICAL-CANARY20-SCENARIOS
 CANONICAL-CANARY18-SCENARIOS
 CANONICAL-CANARY16-SCENARIOS
 CANONICAL-CANARY14-SCENARIOS
 CANONICAL-CANARY12-SCENARIOS
 CANONICAL-CANARY10-SCENARIOS
 CANONICAL-CANARY8-SCENARIOS
 CANONICAL-CANARY6-SCENARIOS
 CANARY-VIEWPORT-W
 CANARY-VIEWPORT-H
 CANARY-DEFAULT-DT-FRAMES
 (struct-out canary-order)
 (struct-out canary-unit)
 (struct-out canary-bldg)
 (struct-out canary-resource)
 (struct-out canary-effect)
 (struct-out canary-world)
 canary-in-viewport-24x16?
 canary-apply-wire-cg-cmd!
 canary-verify-wire-step!
 spawn-unit!
 spawn-bldg!
 point-has-ally-pylon-power?
 refresh-creep-grid!
 execute-wire-commands!
 advance-world-physics!
 make-canary-world
 step-canary-world!
 run-canary-subrun
 run-canary-scenario
 run-closed-loop-canary-suite
 canary-place-worker
 format-canary-suite-report)

(define-runtime-path SELF-MODULE-PATH "closed-loop-canary-sim.rkt")

;; =============================================================================
;; 1. Canonical Constants, Ability Tables & Unit Combat Physics
;; =============================================================================

(define CANARY-VIEWPORT-W 24.0)
(define CANARY-VIEWPORT-H 16.0)
(define CANARY-DEFAULT-DT-FRAMES 8)
(define CANARY-MAP-W 200)
(define CANARY-MAP-H 200)

(define CANONICAL-CANARY42-SCENARIOS
  '(zvt_210_marine_33_bane_lurker
    pvp_26_tempest_and_offscreen_robo
    tvt_8base_siege_tank_line
    pvt_proxy_concussive_marauder
    zvp_early_voidray_to_tempest
    all_mass_reaper_cliff_harass
    all_scout_peel_and_poke_harvest_parity
    zvz_roach_safe_pocket_and_weapons_on
    pvp_robo_headroom_gs_nova_and_recall
    proxy_4gate_adept_cancel_uproot_and_rocks
    zvt_200cap_antilift_and_creep_retry
    tvt_deepfog_upgs_reland_and_protoss_perf
    zvp_v1parity_3hatch_lurker_burrow_and_fp8_watchtower
    tvt_antibc_turret_matrix_and_pvt_observer_airshare
    tvt_handoff_escape_leapfrog_and_tvp_ghost_emp_splashsafe
    zerg_6base_viper_broodlord_and_protoss_1base_choke_hold
    terran_cg8_upgs_supply255_creptdepot_home_land
    multiprong_35pct_peel_offscreen_unroot_vc_grad_nuke_workerrush
    protoss_5base_pvt_storm_colossus_prism_and_safe_pylon
    zerg_213tumor_perf_broodlord_causticspray_flyer_upgs
    w41_nuke_320f_keepout_mode_exit_cancel_scan_and_fp2_smart
    w41_zvt_hive_t3_ultralisk_viper_abduct_and_cg9_observer
    w42_cliff_geyser_stall_break_raven_vanguard_and_viking_15_5t_standoff
    w42_worker_rush_2miner_zergling_safe_rear_depot_and_oracle_ht_energy
    w43_fp4_relocated_cc_post_coalesce_guard_and_tank_melee_ff_18t_leapfrog
    w43_viper_75e_hold_corruptor_bl_staging_owm_lair_unlatch_and_endgame_sweep
    w44_cheese_fog_commit_addon_lift_guard_and_cg9_caster_no_amove
    w44_cliff_air_convoy_splash_headroom_camera_coframe_and_guardian_shield
    w45_pro_cg_egg_hotkey_urgent_retreat_and_prepool_kite_hp_norm
    w45_anti_tie_convoy_median_owm_causal_pad_bc_tl_swap_and_pro_spells
    w46_pass0d_recon_disjoint_zerg_speed_convoy_rally211_and_prepool_0miner_kite
    w46_anti_tempest_bl_unlock_turret_escrow_zero_gas_bile_and_1oc_float
    w47_prepool_cyclic_kite_raid_evac_and_iso2_muster_hold
    w47_terran_addon_deadlock_viking_cap_outer_aa_and_protoss_comp_spine
    w48_vc_cheese_commit_launch_no_early_fallback_and_ring_recon
    w48_anti_bc_stargate_focus_tvt_vikings_zvp_harass_and_tank_cannon_guard
    w49_worker_rush_cap_pf_discipline_and_endgame_sweep_progress
    w49_midgame_tech_floor_tvz_3rdcc_ghost_cap_runby_and_rally_muster
    w50_unclamped_worker_sat_mule_first_stacked_inject_and_terran_ring_recon
    w50_tvt_presiege_early_wipe_retreat_deathball_hold_rax_scale_and_zero_sav_archon
    w51_universal_weapons_first_upgrades_vc_bailout_gas_freeze_and_ghost_cap
    w51_mixed_anti_pf_tank_sentry_gs_ht_storm_robo_waste_and_biotank_sync))

(define CANONICAL-CANARY40-SCENARIOS CANONICAL-CANARY42-SCENARIOS)

(define CANONICAL-CANARY38-SCENARIOS CANONICAL-CANARY40-SCENARIOS)

(define CANONICAL-CANARY36-SCENARIOS CANONICAL-CANARY38-SCENARIOS)

(define CANONICAL-CANARY34-SCENARIOS CANONICAL-CANARY36-SCENARIOS)

(define CANONICAL-CANARY32-SCENARIOS CANONICAL-CANARY34-SCENARIOS)

(define CANONICAL-CANARY30-SCENARIOS CANONICAL-CANARY32-SCENARIOS)

(define CANONICAL-CANARY28-SCENARIOS CANONICAL-CANARY30-SCENARIOS)

(define CANONICAL-CANARY26-SCENARIOS CANONICAL-CANARY28-SCENARIOS)
(define CANONICAL-CANARY24-SCENARIOS CANONICAL-CANARY28-SCENARIOS)
(define CANONICAL-CANARY22-SCENARIOS CANONICAL-CANARY28-SCENARIOS)
(define CANONICAL-CANARY20-SCENARIOS CANONICAL-CANARY28-SCENARIOS)
(define CANONICAL-CANARY18-SCENARIOS CANONICAL-CANARY28-SCENARIOS)
(define CANONICAL-CANARY16-SCENARIOS CANONICAL-CANARY28-SCENARIOS)
(define CANONICAL-CANARY14-SCENARIOS CANONICAL-CANARY28-SCENARIOS)
(define CANONICAL-CANARY12-SCENARIOS CANONICAL-CANARY28-SCENARIOS)
(define CANONICAL-CANARY10-SCENARIOS CANONICAL-CANARY28-SCENARIOS)
(define CANONICAL-CANARY8-SCENARIOS CANONICAL-CANARY28-SCENARIOS)
(define CANONICAL-CANARY6-SCENARIOS CANONICAL-CANARY28-SCENARIOS)

;; Base layout on 200x200 map:
;;   0: Our Main (32.5, 32.5) z=12.0 plateau
;;   1: Our Nat  (56.5, 34.5) z=8.0  (24.1t from Main -> off-screen from Main!)
;;   2: Our 3rd  (38.5, 66.5) z=8.0  (34.5t from Main -> off-screen from Main!)
;;   3: Our 4th  (82.5, 38.5) z=8.0  (50.4t from Main -> > 44.0t outer base!)
;;   4: Our 5th  (44.5, 96.5) z=8.0  (65.1t from Main -> > 44.0t outer base!)
;;   5: Our 6th  (108.5, 48.5) z=8.0
;;   6: Our 7th  (58.5, 124.5) z=8.0
;;   7: Our 8th  (92.5, 76.5) z=8.0
(define PLAYER-BASE-SITES
  '((32.5 . 32.5)
    (56.5 . 34.5)
    (38.5 . 66.5)
    (82.5 . 38.5)
    (44.5 . 96.5)
    (108.5 . 48.5)
    (58.5 . 124.5)
    (92.5 . 76.5)))

(define ENEMY-BASE-SITES
  '((167.5 . 167.5)
    (143.5 . 165.5)
    (161.5 . 133.5)
    (117.5 . 161.5)
    (155.5 . 103.5)))

;; Reverse ability-id -> symbol tables matching `human-attention-controller.rkt`
(define BUILD-SYM-BY-ID
  (hasheqv
   1152 'hatchery 1154 'extractor 1155 'spawning-pool 1156 'evolution-chamber
   1157 'hydralisk-den 1158 'spire 1159 'ultralisk-cavern 1160 'infestation-pit
   1161 'nydus-network 1162 'baneling-nest 1163 'lurker-den 1165 'roach-warren
   1166 'spine-crawler 1167 'spore-crawler 1768 'nydus-worm
   318 'command-center 319 'supply-depot 320 'refinery 321 'barracks
   322 'engineering-bay 323 'missile-turret 324 'bunker 326 'sensor-tower
   327 'ghost-academy 328 'factory 329 'starport 331 'armory 333 'fusion-core
   880 'nexus 881 'pylon 882 'assimilator 883 'gateway 884 'forge
   885 'fleet-beacon 886 'twilight-council 887 'photon-cannon 889 'stargate
   890 'templar-archive 891 'dark-shrine 892 'robotics-bay 893 'robotics-facility
   894 'cybernetics-core 895 'shield-battery))

(define ADDON-SYM-BY-ID
  (hasheqv
   421 'barracks-techlab 422 'barracks-reactor
   454 'factory-techlab 455 'factory-reactor
   487 'starport-techlab 488 'starport-reactor
   3682 'techlab 3683 'reactor))

(define TRAIN-SYM-BY-ID
  (hasheqv
   1342 'drone 1343 'zergling 1344 'overlord 1345 'hydralisk
   1346 'mutalisk 1348 'ultralisk 1351 'roach 1352 'infestor
   1353 'corruptor 1354 'viper 1356 'swarm-host 1632 'queen
   524 'scv 560 'marine 561 'reaper 562 'ghost 563 'marauder
   591 'siege-tank 594 'thor 595 'hellion 596 'hellbat 597 'cyclone
   614 'widow-mine 620 'medivac 621 'banshee 622 'raven 623 'battlecruiser
   624 'viking-fighter 626 'liberator
   1006 'probe 916 'zealot 917 'stalker 919 'high-templar 920 'dark-templar
   921 'sentry 922 'adept 976 'warp-prism 977 'observer 978 'colossus
   979 'immortal 994 'disruptor 946 'phoenix 948 'carrier 950 'void-ray
   954 'oracle 955 'tempest 110 'mothership))

(define WARP-SYM-BY-ID
  (hasheqv
   1413 'zealot 1414 'stalker 1416 'high-templar
   1417 'dark-templar 1418 'sentry 1419 'adept))

(define UNIT-MORPH-SYM-BY-ID
  (hasheqv
   4121 'baneling 2330 'ravager 2332 'lurker
   1372 'brood-lord 1448 'overseer 2708 'overlord-transport
   1766 'archon))

(define BLDG-MORPH-SYM-BY-ID
  (hasheqv
   1216 'lair 1218 'hive 1220 'greater-spire 2112 'lurker-den
   1516 'orbital-command 1450 'planetary-fortress
   1518 'warp-gate 1520 'gateway))

;; Reverse research ability-id -> canonical `SC2-TECH-GRAPH` upgrade symbol
(define RESEARCH-SYM-BY-ID
  (let ([ht (make-hasheqv)])
    (for ([n (in-list SC2-TECH-NODES-LIST)]
          #:when (eq? (sc2-tech-node-kind n) 'research))
      (define sym (sc2-tech-node-id n))
      (define aid (resolve-symbol-ability-id 'research sym))
      (when (and (exact-positive-integer? aid) (not (hash-has-key? ht aid)))
        (hash-set! ht aid sym)))
    ht))

;; Unit combat stats:
;; sym -> #(max-hp max-shield armor speed-tps gnd-range air-range gnd-dps air-dps splash-r flying? attrs)
;; attrs: list of symbols ('light 'armored 'biological 'mechanical 'psionic 'massive 'cliff-walk)
(define UNIT-COMBAT-STATS
  (hasheq
   ;; Workers & support
   'drone              #(40.0    0.0 0 3.94  1.0  0.0  4.6  0.0 0.0 #f (light biological))
   'scv                #(45.0    0.0 0 3.94  1.0  0.0  4.6  0.0 0.0 #f (light biological mechanical))
   'probe              #(20.0   20.0 0 3.94  1.0  0.0  4.6  0.0 0.0 #f (light mechanical))
   'mule               #(60.0    0.0 0 3.94  0.0  0.0  0.0  0.0 0.0 #f (light mechanical))
   'larva              #(25.0    0.0 10 0.0  0.0  0.0  0.0  0.0 0.0 #f (light biological))
   'egg                #(200.0   0.0 10 0.0  0.0  0.0  0.0  0.0 0.0 #f (biological))
   'baneling-cocoon    #(35.0    0.0 2 0.0   0.0  0.0  0.0  0.0 0.0 #f (biological))
   'ravager-cocoon     #(120.0   0.0 1 0.0   0.0  0.0  0.0  0.0 0.0 #f (biological))
   'lurker-egg         #(200.0   0.0 1 0.0   0.0  0.0  0.0  0.0 0.0 #f (biological))
   'brood-lord-cocoon  #(225.0   0.0 1 0.0   0.0  0.0  0.0  0.0 0.0 #t (biological))
   'overseer-cocoon    #(200.0   0.0 1 0.0   0.0  0.0  0.0  0.0 0.0 #t (biological))
   'overlord           #(200.0   0.0 0 0.90  0.0  0.0  0.0  0.0 0.0 #t (armored biological))
   'overlord-transport #(200.0   0.0 0 1.88  0.0  0.0  0.0  0.0 0.0 #t (armored biological))
   'overseer           #(200.0   0.0 1 2.62  0.0  0.0  0.0  0.0 0.0 #t (armored biological))
   ;; Zerg combat
   'queen              #(175.0   0.0 1 1.31  5.0  8.0 11.2 12.6 0.0 #f (biological psionic))
   'zergling           #(35.0    0.0 0 4.13  1.0  0.0 10.0  0.0 0.0 #f (light biological))
   'baneling           #(35.0    0.0 0 3.50  0.8  0.0 35.0  0.0 2.2 #f (biological))
   'roach              #(145.0   0.0 1 3.15  4.0  0.0 11.2  0.0 0.0 #f (armored biological))
   'ravager            #(120.0   0.0 1 3.85  6.0  0.0 14.0  0.0 0.0 #f (biological))
   'hydralisk          #(90.0    0.0 0 3.15  5.0  5.0 20.4 20.4 0.0 #f (light biological))
   'lurker             #(200.0   0.0 1 4.13  0.0  0.0  0.0  0.0 0.0 #f (armored biological))
   'lurker-burrowed    #(200.0   0.0 1 0.00  8.0  0.0 21.0  0.0 1.4 #f (armored biological))
   'mutalisk           #(120.0   0.0 0 5.60  3.0  3.0 11.9 11.9 0.0 #t (light biological))
   'corruptor          #(200.0   0.0 2 4.72  0.0  6.0  0.0 14.7 0.0 #t (armored biological))
   'viper              #(150.0   0.0 1 4.13  0.0  0.0  0.0  0.0 0.0 #t (armored biological psionic))
   'infestor           #(90.0    0.0 0 3.15  0.0  0.0  0.0  0.0 0.0 #f (armored biological psionic))
   'swarm-host         #(160.0   0.0 1 3.15  0.0  0.0  0.0  0.0 0.0 #f (armored biological))
   'ultralisk          #(500.0   0.0 2 4.13  1.2  0.0 42.0  0.0 1.5 #f (armored biological massive))
   'brood-lord         #(225.0   0.0 1 1.97 10.0  0.0 26.0  0.0 0.0 #t (armored biological massive))
   ;; Terran combat
   'marine             #(45.0    0.0 0 3.15  5.0  5.0  9.8  9.8 0.0 #f (light biological))
   'marauder           #(125.0   0.0 1 3.15  6.0  0.0 13.4  0.0 0.0 #f (armored biological))
   'reaper             #(60.0    0.0 0 5.25  5.0  0.0 10.1  0.0 0.0 #f (light biological cliff-walk))
   'ghost              #(100.0   0.0 0 3.94  6.0  6.0 14.4 14.4 0.0 #f (biological psionic))
   'hellion            #(90.0    0.0 0 5.95  5.0  0.0  8.8  0.0 1.0 #f (light mechanical))
   'hellbat            #(135.0   0.0 0 3.15  2.0  0.0 18.0  0.0 1.2 #f (biological light mechanical))
   'widow-mine         #(90.0    0.0 0 3.94  0.0  0.0  0.0  0.0 0.0 #f (light mechanical))
   'widow-mine-burrowed #(90.0   0.0 0 0.00  5.0  5.0 16.0 16.0 1.75 #f (light mechanical))
   'cyclone            #(120.0   0.0 1 4.72  6.0  6.0 18.0 18.0 0.0 #f (armored mechanical))
   'siege-tank         #(175.0   0.0 1 3.15  7.0  0.0 25.0  0.0 0.0 #f (armored mechanical))
   'siege-tank-sieged  #(175.0   0.0 1 0.00 13.0  0.0 22.0  0.0 1.25 #f (armored mechanical))
   'thor               #(400.0   0.0 1 2.62  7.0 10.0 45.0 28.0 0.5 #f (armored mechanical massive))
   'thor-ap            #(400.0   0.0 1 2.62  7.0 11.0 45.0 52.0 0.0 #f (armored mechanical massive))
   'medivac            #(150.0   0.0 1 3.50  0.0  0.0  0.0  0.0 0.0 #t (armored mechanical))
   'viking-fighter     #(135.0   0.0 0 3.85  0.0  9.0  0.0 14.0 0.0 #t (armored mechanical))
   'viking             #(135.0   0.0 0 3.85  0.0  9.0  0.0 14.0 0.0 #t (armored mechanical))
   'viking-assault     #(135.0   0.0 0 3.15  6.0  0.0 16.5  0.0 0.0 #f (armored mechanical))
   'liberator          #(180.0   0.0 0 4.72  0.0  5.0  0.0 10.0 1.2 #t (armored mechanical))
   'liberator-ag       #(180.0   0.0 0 0.00 10.0  0.0 58.0  0.0 0.0 #t (armored mechanical))
   'banshee            #(140.0   0.0 0 3.85  6.0  0.0 27.0  0.0 0.0 #t (light mechanical))
   'raven              #(140.0   0.0 1 4.13  0.0  0.0  0.0  0.0 0.0 #t (light mechanical))
   'battlecruiser      #(550.0   0.0 3 2.62  6.0  6.0 49.8 31.1 0.0 #t (armored mechanical massive))
   ;; Protoss combat
   'zealot             #(100.0  50.0 1 3.15  1.0  0.0 18.6  0.0 0.0 #f (light biological))
   'stalker            #(80.0   80.0 1 4.13  6.0  6.0 13.4 13.4 0.0 #f (armored mechanical))
   'sentry             #(40.0   40.0 1 3.15  5.0  5.0  8.4  8.4 0.0 #f (light mechanical psionic))
   'adept              #(70.0   70.0 1 3.50  4.0  0.0 11.0  0.0 0.0 #f (light biological))
   'high-templar       #(40.0   40.0 0 2.62  6.0  0.0  3.2  0.0 0.0 #f (light biological psionic))
   'dark-templar       #(40.0   80.0 1 3.94  1.0  0.0 37.2  0.0 0.0 #f (light biological psionic))
   'archon             #(10.0  350.0 0 3.94  3.0  3.0 28.0 28.0 1.0 #f (psionic massive))
   'observer           #(40.0   20.0 0 3.01  0.0  0.0  0.0  0.0 0.0 #t (light mechanical))
   'warp-prism         #(80.0  100.0 0 4.13  0.0  0.0  0.0  0.0 0.0 #t (armored mechanical))
   'warp-prism-phasing #(80.0  100.0 0 0.00  0.0  0.0  0.0  0.0 0.0 #t (armored mechanical))
   'immortal           #(200.0 100.0 1 3.15  6.0  0.0 27.5  0.0 0.0 #f (armored mechanical))
   'colossus           #(200.0 150.0 1 3.15  7.0  0.0 22.0  0.0 1.2 #f (armored mechanical massive))
   'disruptor          #(100.0 100.0 1 3.15  0.0  0.0  0.0  0.0 0.0 #f (armored mechanical))
   'disruptor-phased   #(100.0   0.0 10 4.25 0.0  0.0  0.0  0.0 1.5 #f (invulnerable))
   'adept-phase-shift  #(100.0   0.0 10 4.65 0.0  0.0  0.0  0.0 0.0 #f (invulnerable))
   'spine-crawler-uprooted #(300.0 0.0 2 1.40 0.0 0.0  0.0  0.0 0.0 #f (armored biological structure))
   'spore-crawler-uprooted #(400.0 0.0 1 1.40 0.0 0.0  0.0  0.0 0.0 #f (armored biological structure))
   'destructible-rock  #(400.0   0.0 0 0.00  0.0  0.0  0.0  0.0 0.0 #f (armored structure))
   'xelnaga-tower      #(10000.0 0.0 10 0.00 0.0  0.0  0.0  0.0 0.0 #f (invulnerable structure))
   'phoenix            #(120.0  60.0 0 5.95  0.0  5.0  0.0 16.0 0.0 #t (light mechanical))
   'void-ray           #(150.0 100.0 0 3.85  6.0  6.0 22.0 22.0 0.0 #t (armored mechanical))
   'oracle             #(100.0  60.0 0 5.60  4.0  0.0 24.4  0.0 0.0 #t (light mechanical psionic))
   'interceptor        #(40.0   40.0 0 7.50  2.0  2.0 10.6 10.6 0.0 #t (light mechanical))
   'carrier            #(300.0 150.0 2 2.62  8.0  8.0 37.0 37.0 0.0 #t (armored mechanical massive))
   'tempest            #(200.0 100.0 2 3.15 10.0 14.0 17.0 22.0 0.0 #t (armored mechanical massive))
   'mothership         #(350.0 350.0 2 2.62  7.0  7.0 28.0 28.0 0.0 #t (armored mechanical psionic massive))))

(define (lookup-unit-stats sym)
  (hash-ref UNIT-COMBAT-STATS sym #(100.0 0.0 0 3.15 5.0 0.0 10.0 0.0 0.0 #f ())))

(define BLDG-MAX-HP-SHIELD
  (hasheq
   'hatchery '(1500.0 . 0.0) 'lair '(2000.0 . 0.0) 'hive '(2500.0 . 0.0)
   'extractor '(500.0 . 0.0) 'spawning-pool '(1000.0 . 0.0) 'roach-warren '(850.0 . 0.0)
   'baneling-nest '(850.0 . 0.0) 'evolution-chamber '(750.0 . 0.0)
   'hydralisk-den '(850.0 . 0.0) 'lurker-den '(850.0 . 0.0) 'infestation-pit '(850.0 . 0.0)
   'spire '(850.0 . 0.0) 'greater-spire '(1000.0 . 0.0) 'ultralisk-cavern '(850.0 . 0.0)
   'nydus-network '(850.0 . 0.0) 'nydus-worm '(300.0 . 0.0)
   'spine-crawler '(300.0 . 0.0) 'spore-crawler '(400.0 . 0.0)
   'creep-tumor '(50.0 . 0.0) 'creep-tumor-queen '(50.0 . 0.0) 'creep-tumor-burrowed '(50.0 . 0.0)
   'command-center '(1500.0 . 0.0) 'orbital-command '(1500.0 . 0.0) 'planetary-fortress '(1500.0 . 0.0)
   'supply-depot '(400.0 . 0.0) 'supply-depot-lowered '(400.0 . 0.0) 'refinery '(500.0 . 0.0)
   'barracks '(1000.0 . 0.0) 'factory '(1250.0 . 0.0) 'starport '(1300.0 . 0.0)
   'barracks-flying '(1000.0 . 0.0) 'factory-flying '(1250.0 . 0.0) 'starport-flying '(1300.0 . 0.0)
   'command-center-flying '(1500.0 . 0.0) 'orbital-command-flying '(1500.0 . 0.0)
   'barracks-techlab '(400.0 . 0.0) 'barracks-reactor '(400.0 . 0.0)
   'factory-techlab '(400.0 . 0.0) 'factory-reactor '(400.0 . 0.0)
   'starport-techlab '(400.0 . 0.0) 'starport-reactor '(400.0 . 0.0)
   'engineering-bay '(850.0 . 0.0) 'armory '(750.0 . 0.0) 'ghost-academy '(1250.0 . 0.0)
   'fusion-core '(750.0 . 0.0) 'bunker '(400.0 . 0.0) 'missile-turret '(250.0 . 0.0)
   'sensor-tower '(200.0 . 0.0)
   'nexus '(1000.0 . 1000.0) 'pylon '(200.0 . 200.0) 'assimilator '(450.0 . 450.0)
   'gateway '(500.0 . 500.0) 'warp-gate '(500.0 . 500.0) 'cybernetics-core '(550.0 . 550.0)
   'forge '(400.0 . 400.0) 'photon-cannon '(150.0 . 150.0) 'shield-battery '(150.0 . 150.0)
   'twilight-council '(500.0 . 500.0) 'robotics-facility '(450.0 . 450.0)
   'robotics-bay '(500.0 . 500.0) 'stargate '(600.0 . 600.0) 'fleet-beacon '(500.0 . 500.0)
   'templar-archive '(500.0 . 500.0) 'dark-shrine '(500.0 . 500.0)))

(define (lookup-bldg-hp-sh sym)
  (hash-ref BLDG-MAX-HP-SHIELD sym '(600.0 . 0.0)))

;; =============================================================================
;; 2. Mutable World Structs
;; =============================================================================

(struct canary-order
  (ability-id
   sym
   kind            ;; 'train | 'research | 'morph-bldg | 'addon
   target-id
   tx
   ty
   elapsed-frames
   total-frames)
  #:mutable
  #:transparent)

(struct canary-unit
  (tag
   owner           ;; 1 = ally, 2 = enemy
   type
   x
   y
   z
   hp
   max-hp
   shield
   max-shield
   energy
   max-energy
   order-ab-id
   order-tgt-id
   order-tx
   order-ty
   morph-sym
   morph-rem-frames
   morph-tot-frames
   stim-rem-sec
   slow-rem-sec
   blink-cd-sec
   out-of-combat-sec
   atk-upg
   arm-upg
   shd-upg
   in-bunker-tag
   spawn-frame)
  #:mutable
  #:transparent)

(struct canary-bldg
  (tag
   owner           ;; 1 = ally, 2 = enemy
   type
   x
   y
   z
   hp
   max-hp
   shield
   max-shield
   energy
   max-energy
   build-progress
   build-rem-frames
   build-tot-frames
   builder-tag
   halted?
   flying?
   lowered?
   addon-tag
   addon-kind      ;; #f | 'techlab | 'reactor | 'addon-building
   warp-cd-sec
   chrono-rem-sec
   inject-rem-sec
   larva-acc-sec
   tumor-cd-sec
   tumor-used?
   vespene-contents
   rally-target-id
   rally-x
   rally-y
   passengers      ;; list of canary-unit tags inside Bunker
   orders          ;; list of canary-order
   ever-seen-by-ally?)
  #:mutable
  #:transparent)

(struct canary-resource
  (tag
   kind            ;; 'mineral | 'geyser
   base-idx
   x
   y
   contents)
  #:mutable
  #:transparent)

(struct canary-effect
  (type            ;; 'psi-storm | 'scanner-sweep | 'corrosive-bile | 'liberator-defender-zone
   owner           ;; 1 = ally, 2 = enemy
   x
   y
   radius
   dps
   rem-sec)
  #:mutable
  #:transparent)

(struct canary-world
  (scenario-id
   subrun-id
   race
   enemy-race
   frame
   minerals
   gas
   min-frac
   gas-frac
   researched-upgrades
   enemy-upgrades
   units
   buildings
   resources
   effects
   mule-timers     ;; list of (cons patch-tag rem-sec)
   pending-warps   ;; list of (vector sym x y rem-frames)
   action-errors   ;; list of hasheq for next step obs
   dead-tags-step  ;; list of tags killed in previous step
   next-tag
   ;; Terrain, Creep & Fog Grids (200x200 bytes)
   pathing-bytes
   placement-bytes
   height-vec      ;; bytes of terrain z
   creep-bytes
   explored-bytes  ;; 0 = unexplored, 1 = explored
   vis-bytes       ;; 0 = unexplored, 1 = fogged, 2 = visible
   map-grids       ;; persistent map-grids hasheq for O(1) placement/BFS cache hits
   enemy-reveal-ht ;; tag -> reveal-until-frame (when firing from fog/high-ground)
   ;; Camera & Independent Wire Control-Group Verifier State
   cam-x
   cam-y
   last-jump-frame
   wire-cgs        ;; 10-element vector updated ONLY from emitted wire action_control_group cmds
   ctrl-cgs        ;; latest snapshot of controller's internal CGs for diagnostic comparison
   trace-step-results ;; reverse list of (cons frame fairplay-step-result)
   worker-tags-seen
   non-combat-tags-seen
   mineral-tags-set
   own-th-coords-seen
   enemy-th-coords-seen
   combat-tl-rev
   peak-combat-cnt
   ;; Diagnostic & Scenario Counters
   wire-cg-cmds-emitted
   fixation-4f-violations
   offscreen-24x16-violations
   offscreen-28x22-violations
   offscreen-missing-wire-cg
   offscreen-missing-ctrl-cg
   produced-counts       ;; hasheq: sym -> total produced/morphed count
   banelings-morphed
   queen-tumors-spawned
   child-tumors-spread
   peak-unspent-min-sub185
   sum-unspent-min-sub185
   samples-sub185
   offscreen-completed-robo-sg-tags
   wire-cg5-bound-robo-sg-tags
   ctrl-cg-bound-robo-sg-tags
   factory-techlab-hellion-blocks
   peak-bunker-repair-scvs
   proactive-bunker-repair-scvs
   total-combat-deaths
   drip-feed-deaths
   cliff-chase-ling-deaths
   owm-rush-peak
   w16-freeze-frames-post4m
   workers-at-6m00
   workers-at-6m45
   workers-at-7m30
   worker-target-at-7m30
   queens-by-6m45
   spores-by-6m45
   upg-22-by-11m?
   script-state          ;; mutable hasheq for scenario wave scheduling
   runtime)
  #:mutable
  #:transparent)

;; =============================================================================
;; 3. Geometry, Terrain Plateau, Creep & Fog-of-War Helpers
;; =============================================================================

(define (dist2d x1 y1 x2 y2)
  (define dx (- (exact->inexact x1) (exact->inexact x2)))
  (define dy (- (exact->inexact y1) (exact->inexact y2)))
  (sqrt (+ (* dx dx) (* dy dy))))

(define (canary-in-viewport-24x16? cx cy x y)
  (and (<= (abs (- (exact->inexact x) (exact->inexact cx))) (* 0.5 CANARY-VIEWPORT-W))
       (<= (abs (- (exact->inexact y) (exact->inexact cy))) (* 0.5 CANARY-VIEWPORT-H))))

(define (grid-idx ix iy)
  (+ (* iy CANARY-MAP-W) ix))

(define (in-grid? ix iy)
  (and (exact-integer? ix) (exact-integer? iy)
       (<= 0 ix (sub1 CANARY-MAP-W))
       (<= 0 iy (sub1 CANARY-MAP-H))))

(define (build-map-terrain-grids)
  (define sz (* CANARY-MAP-W CANARY-MAP-H))
  (define path-b (make-bytes sz 1))
  (define place-b (make-bytes sz 1))
  (define z-bytes (make-bytes sz 8))
  ;; Map borders (2 tiles) unpathable/unbuildable
  (for* ([iy (in-range CANARY-MAP-H)]
         [ix (in-range CANARY-MAP-W)])
    (define idx (grid-idx ix iy))
    (when (or (< ix 4) (>= ix (- CANARY-MAP-W 4))
              (< iy 4) (>= iy (- CANARY-MAP-H 4)))
      (bytes-set! path-b idx 0)
      (bytes-set! place-b idx 0))
    ;; Player Main high-ground plateau: [16..45] x [16..45], z=12, cliff wall at perimeter
    ;; except walkable ramp at ix in [43..47], iy in [31..37]
    (when (and (<= 16 ix 45) (<= 16 iy 45))
      (bytes-set! z-bytes idx 12))
    (when (and (or (and (or (= ix 45) (= ix 46)) (<= 16 iy 46))
                   (and (or (= iy 45) (= iy 46)) (<= 16 ix 46)))
               (not (and (<= 44 ix 47) (<= 31 iy 37))))
      (bytes-set! path-b idx 0)
      (bytes-set! place-b idx 0))
    ;; Ramp unbuildable (walkable only)
    (when (and (<= 44 ix 47) (<= 31 iy 37))
      (bytes-set! z-bytes idx 10)
      (bytes-set! place-b idx 0))
    ;; Symmetric Enemy Main high-ground plateau: [154..183] x [154..183], z=12,
    ;; ramp at ix in [152..155], iy in [162..168]
    (when (and (<= 154 ix 183) (<= 154 iy 183))
      (bytes-set! z-bytes idx 12))
    (when (and (or (and (or (= ix 153) (= ix 154)) (<= 153 iy 183))
                   (and (or (= iy 153) (= iy 154)) (<= 153 ix 183)))
               (not (and (<= 152 ix 155) (<= 162 iy 168))))
      (bytes-set! path-b idx 0)
      (bytes-set! place-b idx 0))
    (when (and (<= 152 ix 155) (<= 162 iy 168))
      (bytes-set! z-bytes idx 10)
      (bytes-set! place-b idx 0)))
  (values path-b place-b z-bytes))

(define (world-z-at w x y)
  (define ix (max 0 (min (sub1 CANARY-MAP-W) (exact-floor x))))
  (define iy (max 0 (min (sub1 CANARY-MAP-H) (exact-floor y))))
  (exact->inexact (bytes-ref (canary-world-height-vec w) (grid-idx ix iy))))

(define (world-pathable-at? w x y)
  (define ix (exact-floor x))
  (define iy (exact-floor y))
  (and (in-grid? ix iy)
       (> (bytes-ref (canary-world-pathing-bytes w) (grid-idx ix iy)) 0)))

(define (world-buildable-at? w x y)
  (define ix (exact-floor x))
  (define iy (exact-floor y))
  (and (in-grid? ix iy)
       (> (bytes-ref (canary-world-placement-bytes w) (grid-idx ix iy)) 0)))

(define (world-crept-at? w x y)
  (define ix (exact-floor x))
  (define iy (exact-floor y))
  (and (in-grid? ix iy)
       (> (bytes-ref (canary-world-creep-bytes w) (grid-idx ix iy)) 0)))

(define ONES-ROW-BYTES (make-bytes CANARY-MAP-W 1))
(define TWOS-ROW-BYTES (make-bytes CANARY-MAP-W 2))

(define (paint-circle-bytes! buf cx cy rad val)
  (define r (exact->inexact rad))
  (define r2 (* r r))
  (define src (if (= val 2) TWOS-ROW-BYTES ONES-ROW-BYTES))
  (define y0 (max 0 (exact-floor (- cy r))))
  (define y1 (min (sub1 CANARY-MAP-H) (exact-ceiling (+ cy r))))
  (for ([iy (in-range y0 (add1 y1))])
    (define dy (- (+ iy 0.5) cy))
    (define rem2 (- r2 (* dy dy)))
    (when (>= rem2 0.0)
      (define hw (sqrt rem2))
      (define x0 (max 0 (exact-ceiling (- cx hw 0.5))))
      (define x1 (min (sub1 CANARY-MAP-W) (exact-floor (- (+ cx hw) 0.5))))
      (when (<= x0 x1)
        (define span (+ 1 (- x1 x0)))
        (bytes-copy! buf (+ (* iy CANARY-MAP-W) x0) src 0 span)))))

(define (paint-vis-circle! eb vb cx cy rad)
  (define r (exact->inexact rad))
  (define r2 (* r r))
  (define y0 (max 0 (exact-floor (- cy r))))
  (define y1 (min (sub1 CANARY-MAP-H) (exact-ceiling (+ cy r))))
  (for ([iy (in-range y0 (add1 y1))])
    (define dy (- (+ iy 0.5) cy))
    (define rem2 (- r2 (* dy dy)))
    (when (>= rem2 0.0)
      (define hw (sqrt rem2))
      (define x0 (max 0 (exact-ceiling (- cx hw 0.5))))
      (define x1 (min (sub1 CANARY-MAP-W) (exact-floor (- (+ cx hw) 0.5))))
      (when (<= x0 x1)
        (define s (+ (* iy CANARY-MAP-W) x0))
        (define span (+ 1 (- x1 x0)))
        (bytes-copy! eb s ONES-ROW-BYTES 0 span)
        (bytes-copy! vb s TWOS-ROW-BYTES 0 span)))))

(define (refresh-creep-grid! w)
  (define cb (canary-world-creep-bytes w))
  (bytes-fill! cb 0)
  (for ([b (in-list (canary-world-buildings w))]
        #:when (>= (canary-bldg-build-progress b) 1.0))
    (define bt (canary-bldg-type b))
    (cond
      [(memq bt '(hatchery lair hive))
       (paint-circle-bytes! cb (canary-bldg-x b) (canary-bldg-y b) 12.5 1)]
      [(memq bt '(creep-tumor creep-tumor-queen creep-tumor-burrowed))
       (paint-circle-bytes! cb (canary-bldg-x b) (canary-bldg-y b) 10.5 1)])))

(define (refresh-visibility-grid! w)
  (define eb (canary-world-explored-bytes w))
  (define vb (canary-world-vis-bytes w))
  ;; O(1) C memcpy downgrades previously visible cells to fogged (1), preserving unexplored (0)
  (bytes-copy! vb 0 eb)
  (for ([u (in-list (canary-world-units w))]
        #:when (and (= (canary-unit-owner u) 1)
                    (> (canary-unit-hp u) 0.0)
                    (not (memq (canary-unit-type u) '(larva egg)))))
    (define sr
      (case (canary-unit-type u)
        [(overlord overseer observer) 11.0]
        [else 9.5]))
    (paint-vis-circle! eb vb (canary-unit-x u) (canary-unit-y u) sr))
  (for ([b (in-list (canary-world-buildings w))]
        #:when (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)))
    (define sr
      (if (memq (canary-bldg-type b) '(hatchery lair hive command-center orbital-command planetary-fortress nexus))
          11.0
          9.0))
    (paint-vis-circle! eb vb (canary-bldg-x b) (canary-bldg-y b) sr))
  (for ([eff (in-list (canary-world-effects w))]
        #:when (and (= (canary-effect-owner eff) 1)
                    (eq? (canary-effect-type eff) 'scanner-sweep)
                    (> (canary-effect-rem-sec eff) 0.0)))
    (paint-vis-circle! eb vb (canary-effect-x eff) (canary-effect-y eff) 13.0)))

(define (world-vis-at w x y)
  (define ix (max 0 (min (sub1 CANARY-MAP-W) (exact-floor x))))
  (define iy (max 0 (min (sub1 CANARY-MAP-H) (exact-floor y))))
  (bytes-ref (canary-world-vis-bytes w) (grid-idx ix iy)))

(define (ally-has-high-ground-vision-at? w tx ty tz)
  (or (<= tz 8.5)
      (for/or ([u (in-list (canary-world-units w))]
               #:when (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0)))
        (define fly? (vector-ref (lookup-unit-stats (canary-unit-type u)) 9))
        (and (or fly? (>= (canary-unit-z u) (- tz 0.5)))
             (<= (dist2d (canary-unit-x u) (canary-unit-y u) tx ty) 10.5)))
      (for/or ([b (in-list (canary-world-buildings w))]
               #:when (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)))
        (and (or (canary-bldg-flying? b) (>= (canary-bldg-z b) (- tz 0.5)))
             (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) tx ty) 10.5)))
      (for/or ([eff (in-list (canary-world-effects w))]
               #:when (and (= (canary-effect-owner eff) 1)
                           (eq? (canary-effect-type eff) 'scanner-sweep)
                           (> (canary-effect-rem-sec eff) 0.0)))
        (<= (dist2d (canary-effect-x eff) (canary-effect-y eff) tx ty) 13.0))))

;; =============================================================================
;; 4. World Initialization, Tag Allocation, Power Fields & Supply
;; =============================================================================

(define (alloc-tag! w)
  (define t (canary-world-next-tag w))
  (set-canary-world-next-tag! w (add1 t))
  t)

(define (spawn-unit! w owner sym x y
                     #:atk-upg [atk 0]
                     #:arm-upg [arm 0]
                     #:shd-upg [shd 0]
                     #:order-ab [oab 0]
                     #:order-tgt [otgt 0]
                     #:order-tx [otx #f]
                     #:order-ty [oty #f])
  (define tag (alloc-tag! w))
  (define st (lookup-unit-stats sym))
  (define mhp0 (vector-ref st 0))
  (define mhp
    (if (and (eq? sym 'marine)
             (memq 'combat-shield
                   (if (= owner 1)
                       (canary-world-researched-upgrades w)
                       (canary-world-enemy-upgrades w))))
        55.0
        mhp0))
  (define msh (vector-ref st 1))
  (define fly? (vector-ref st 9))
  (define max-en
    (if (memq sym '(queen high-templar sentry oracle infestor viper ghost raven medivac banshee battlecruiser))
        200.0
        0.0))
  (define init-en
    (case sym
      [(queen) 25.0]
      [(high-templar sentry oracle infestor viper medivac banshee) 50.0]
      [(ghost raven) 75.0]
      [else 0.0]))
  (define z (if fly? 12.0 (world-z-at w x y)))
  (define u
    (canary-unit tag owner sym
                 (exact->inexact x) (exact->inexact y) z
                 mhp mhp msh msh init-en max-en
                 oab otgt otx oty
                 #f 0 0 0.0 0.0 0.0 10.0
                 atk arm shd #f (canary-world-frame w)))
  (set-canary-world-units! w (cons u (canary-world-units w)))
  (when (= owner 1)
    (cond
      [(memq sym '(scv probe drone mule))
       (set-add! (canary-world-worker-tags-seen w) tag)]
      [(memq sym '(larva egg overlord overlord-transport overseer observer medivac warp-prism warp-prism-phasing raven queen high-templar sentry oracle infestor viper disruptor disruptor-phased adept-phase-shift spine-crawler-uprooted spore-crawler-uprooted))
       (set-add! (canary-world-non-combat-tags-seen w) tag)]))
  u)

(define (spawn-bldg! w owner sym x y
                     #:ready? [ready? #t]
                     #:build-frames [bf 400]
                     #:builder-tag [btag 0])
  (define tag (alloc-tag! w))
  (define hp+sh (lookup-bldg-hp-sh sym))
  (define mhp (car hp+sh))
  (define msh (cdr hp+sh))
  (define bp (if ready? 1.0 0.05))
  (define hp0 (if ready? mhp (max 25.0 (* 0.15 mhp))))
  (define sh0 (if ready? msh (* 0.15 msh)))
  (define max-en
    (if (memq sym '(nexus orbital-command shield-battery)) 200.0 0.0))
  (define init-en
    (if (and ready? (memq sym '(nexus orbital-command shield-battery))) 50.0 0.0))
  (define vesp
    (if (memq sym '(refinery assimilator extractor)) 2250 0))
  (define b
    (canary-bldg tag owner sym
                 (exact->inexact x) (exact->inexact y) (world-z-at w x y)
                 hp0 mhp sh0 msh init-en max-en
                 bp (if ready? 0 (max 1 bf)) (max 1 bf) btag
                 #f #f (eq? sym 'supply-depot-lowered)
                 0 #f 0.0 0.0 0.0 0.0
                 (if (and (memq sym '(creep-tumor creep-tumor-queen creep-tumor-burrowed)) (not ready?))
                     11.43
                     0.0)
                 #f vesp 0 #f #f '() '() #f))
  (set-canary-world-buildings! w (cons b (canary-world-buildings w)))
  (when (memq sym '(hatchery lair hive command-center orbital-command planetary-fortress nexus))
    (if (= owner 1)
        (set-canary-world-own-th-coords-seen!
         w (cons (cons (exact->inexact x) (exact->inexact y))
                 (canary-world-own-th-coords-seen w)))
        (set-canary-world-enemy-th-coords-seen!
         w (cons (cons (exact->inexact x) (exact->inexact y))
                 (canary-world-enemy-th-coords-seen w)))))
  b)

(define (populate-base-resources! w base-idx bx by)
  ;; Mineral arc placed 6.5t away from map center (100, 100) so expansions are open toward center
  (define away-ang (atan (- by 100.0) (- bx 100.0)))
  (for ([i (in-range 8)])
    (define da (* (- i 3.5) 0.22))
    (define ang (+ away-ang da))
    (define mx (+ bx (* 6.5 (cos ang))))
    (define my (+ by (* 6.5 (sin ang))))
    (define mtag (alloc-tag! w))
    (define cap (if (< i 4) 900.0 1800.0))
    (set-add! (canary-world-mineral-tags-set w) mtag)
    (set-canary-world-resources!
     w (cons (canary-resource mtag 'mineral base-idx mx my cap)
             (canary-world-resources w))))
  (for ([g (in-list '(-1.15 1.15))])
    (define ang (+ away-ang g))
    (define gx (+ bx (* 7.2 (cos ang))))
    (define gy (+ by (* 7.2 (sin ang))))
    (define gtag (alloc-tag! w))
    (set-canary-world-resources!
     w (cons (canary-resource gtag 'geyser base-idx gx gy 2250.0)
             (canary-world-resources w)))))

(define (point-has-ally-pylon-power? w x y)
  (or (for/or ([b (in-list (canary-world-buildings w))]
               #:when (and (= (canary-bldg-owner b) 1)
                           (> (canary-bldg-hp b) 0.0)
                           (>= (canary-bldg-build-progress b) 1.0)
                           (eq? (canary-bldg-type b) 'pylon)))
        (<= (dist2d x y (canary-bldg-x b) (canary-bldg-y b)) 6.5))
      (for/or ([u (in-list (canary-world-units w))]
               #:when (and (= (canary-unit-owner u) 1)
                           (> (canary-unit-hp u) 0.0)
                           (eq? (canary-unit-type u) 'warp-prism-phasing)))
        (<= (dist2d x y (canary-unit-x u) (canary-unit-y u)) 3.75))))

(define (protoss-bldg-needs-power? sym)
  (not (not (memq sym '(gateway warp-gate cybernetics-core forge twilight-council
                        robotics-facility robotics-bay stargate fleet-beacon
                        templar-archive dark-shrine photon-cannon shield-battery)))))

(define (unit-supply-weight sym)
  (case sym
    [(zergling baneling baneling-cocoon) 0.5]
    [(ravager ravager-cocoon lurker lurker-egg lurker-burrowed) 3.0]
    [(archon brood-lord brood-lord-cocoon) 4.0]
    [(larva egg overlord overseer overseer-cocoon overlord-transport mule interceptor
            disruptor-phased adept-phase-shift spine-crawler-uprooted spore-crawler-uprooted) 0.0]
    [(siege-tank-sieged) 3.0]
    [(thor-ap) 6.0]
    [(viking-assault) 2.0]
    [(liberator-ag) 3.0]
    [(widow-mine-burrowed) 2.0]
    [(warp-prism-phasing) 2.0]
    [else
     (define nd (lookup-sc2-tech-node sym))
     (if nd (exact->inexact (sc2-tech-node-supply-cost nd)) 1.0)]))

(define (recompute-ally-supply w)
  (define dropped-tags
    (hash-ref (canary-world-script-state w) 'supply-dropped-depot-tags '()))
  (define cap-raw
    (+ (for/sum ([b (in-list (canary-world-buildings w))]
                 #:when (and (= (canary-bldg-owner b) 1)
                             (> (canary-bldg-hp b) 0.0)
                             (>= (canary-bldg-build-progress b) 1.0)))
         (case (canary-bldg-type b)
           [(hatchery lair hive) 6]
           [(command-center orbital-command planetary-fortress nexus) 15]
           [(supply-depot supply-depot-lowered)
            (if (memv (canary-bldg-tag b) dropped-tags) 16 8)]
           [(pylon) 8]
           [else 0]))
       (for/sum ([u (in-list (canary-world-units w))]
                 #:when (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0)))
         (if (memq (canary-unit-type u) '(overlord overseer overseer-cocoon overlord-transport))
             8
             0))))
  (define supply-cap (min 200 cap-raw))
  (define hall-sup-ht (hash-ref (canary-world-script-state w) 'hallucinated-unit-expire-ht #f))
  (define used-units
    (for/fold ([s 0.0]) ([u (in-list (canary-world-units w))]
                         #:when (and (= (canary-unit-owner u) 1)
                                     (> (canary-unit-hp u) 0.0)
                                     (not (and (hash? hall-sup-ht) (hash-has-key? hall-sup-ht (canary-unit-tag u))))))
      (define ut (canary-unit-type u))
      (cond
        [(eq? ut 'egg)
         (define ms (canary-unit-morph-sym u))
         (define nd (and ms (lookup-sc2-tech-node ms)))
         (+ s (if nd (exact->inexact (sc2-tech-node-supply-cost nd)) 0.0))]
        [else (+ s (unit-supply-weight ut))])))
  (define used-orders
    (for*/fold ([s 0.0]) ([b (in-list (canary-world-buildings w))]
                          #:when (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0))
                          [o (in-list (canary-bldg-orders b))]
                          #:when (eq? (canary-order-kind o) 'train))
      (define nd (lookup-sc2-tech-node (canary-order-sym o)))
      (+ s (if nd (exact->inexact (sc2-tech-node-supply-cost nd)) 0.0))))
  (define used-warps
    (for/fold ([s 0.0]) ([pw (in-list (canary-world-pending-warps w))])
      (define nd (lookup-sc2-tech-node (vector-ref pw 0)))
      (+ s (if nd (exact->inexact (sc2-tech-node-supply-cost nd)) 2.0))))
  (values (inexact->exact (ceiling (- (+ used-units used-orders used-warps) 1e-9)))
          supply-cap))

(define (ally-has-prereq? w req-sym)
  (or (memq req-sym (canary-world-researched-upgrades w))
      (for/or ([b (in-list (canary-world-buildings w))]
               #:when (and (= (canary-bldg-owner b) 1)
                           (> (canary-bldg-hp b) 0.0)
                           (>= (canary-bldg-build-progress b) 1.0)))
        (define bt (canary-bldg-type b))
        (or (eq? bt req-sym)
            (and (eq? req-sym 'hatchery) (memq bt '(hatchery lair hive)))
            (and (eq? req-sym 'lair) (memq bt '(lair hive)))
            (and (eq? req-sym 'command-center) (memq bt '(command-center orbital-command planetary-fortress)))
            (and (eq? req-sym 'supply-depot) (memq bt '(supply-depot supply-depot-lowered)))
            (and (eq? req-sym 'gateway) (memq bt '(gateway warp-gate)))
            (and (eq? req-sym 'spire) (memq bt '(spire greater-spire)))))))

(define (make-canary-world scenario-id subrun-id race enemy-race)
  (random-seed 20260333)
  (define-values (path-b place-b z-b) (build-map-terrain-grids))
  (when (eq? scenario-id 'zvt_200cap_antilift_and_creep_retry)
    (for* ([iy (in-range 185 CANARY-MAP-H)]
           [ix (in-range 185 CANARY-MAP-W)])
      (define idx (grid-idx ix iy))
      (bytes-set! path-b idx 0)
      (bytes-set! place-b idx 0)
      (bytes-set! z-b idx 4)))
  (define creep-b (make-bytes (* CANARY-MAP-W CANARY-MAP-H) 0))
  (define exp-b (make-bytes (* CANARY-MAP-W CANARY-MAP-H) 0))
  (define vis-b (make-bytes (* CANARY-MAP-W CANARY-MAP-H) 0))
  (define persistent-grids
    (hasheq 'width CANARY-MAP-W
            'height CANARY-MAP-H
            'pathing-ref (lambda (ix iy) (if (in-grid? ix iy) (bytes-ref path-b (grid-idx ix iy)) 0))
            'placement-ref (lambda (ix iy) (if (in-grid? ix iy) (bytes-ref place-b (grid-idx ix iy)) 0))
            'height-ref (lambda (ix iy) (if (in-grid? ix iy) (exact->inexact (bytes-ref z-b (grid-idx ix iy))) 8.0))
            'creep-ref (lambda (ix iy) (if (in-grid? ix iy) (bytes-ref creep-b (grid-idx ix iy)) 0))
            'visibility-ref (lambda (ix iy) (if (in-grid? ix iy) (bytes-ref vis-b (grid-idx ix iy)) 0))))
  (define rt (make-live-bot-runtime #:race race))
  (when (and (eq? scenario-id 'proxy_4gate_adept_cancel_uproot_and_rocks)
             (eq? subrun-id 'pvt_proxy_4gate_and_adept_cancel))
    (set-rt-cheese-mode?! rt #t 'pvt-proxy-4gate-zealot-stalker))
  (when (and (eq? scenario-id 'tvt_deepfog_upgs_reland_and_protoss_perf)
             (eq? subrun-id 'pvz_poolfirst_and_8base_prism_perf))
    (set-rt-cheese-mode?! rt #t 'pvz-32p-8gate-chargelot-prism))
  (when (and (eq? scenario-id 'multiprong_35pct_peel_offscreen_unroot_vc_grad_nuke_workerrush)
             (eq? subrun-id 'protoss_vc_followup_grad_and_4nexus_6fac))
    (set-rt-cheese-mode?! rt #t 'pvt-proxy-4gate-zealot-stalker))
  (when (eq? scenario-id 'w44_cheese_fog_commit_addon_lift_guard_and_cg9_caster_no_amove)
    (case subrun-id
      [(zc_fog_roach_ravager_commit_and_cg9_viper_infestor_no_amove)
       (set-rt-cheese-mode?! rt #t 'zvp-19d-speedling-roach-ravager)]
      [(pc_vs_random_safe_cheese_and_cg9_ht_no_amove)
       (set-rt-cheese-mode?! rt #t 'auto)]
      [(tc_proxy_2rax_reaper_abort_sync_and_addon_lift_pad_dedup)
       (set-rt-cheese-mode?! rt #t 'tvt-proxy-2rax-reaper)]
      [else (void)]))
  (when (and (eq? scenario-id 'w47_terran_addon_deadlock_viking_cap_outer_aa_and_protoss_comp_spine)
             (eq? subrun-id 'zerg_w47_12pool_cheese_commit_zero_home_spine))
    (set-rt-cheese-mode?! rt #t 'zvp-12pool-ling-flood))
  (when (eq? scenario-id 'w48_vc_cheese_commit_launch_no_early_fallback_and_ring_recon)
    (case subrun-id
      [(protoss_w48_vc_proxy_stargate_and_ring_recon)
       (set-rt-cheese-mode?! rt #t 'pvt-proxy-stargate-voidray)]
      [(zerg_w48_12pool_commit_launch_and_ring_recon)
       (set-rt-cheese-mode?! rt #t 'zvp-12pool-ling-flood)]
      [(terran_w48_post_fallback_factory_expand_and_ring_recon)
       (set-rt-cheese-mode?! rt #t 'tvz-proxy-2rax-bunker)]
      [else (void)]))
  (when (eq? scenario-id 'w51_universal_weapons_first_upgrades_vc_bailout_gas_freeze_and_ghost_cap)
    (case subrun-id
      [(protoss_w51_vc_proxy_robo_immortal_bailout)
       (set-rt-cheese-mode?! rt #t 'pvp-proxy-robo-immortal)]
      [(zerg_w51_upg_430_weapons_first_and_vc_bailout)
       (set-rt-cheese-mode?! rt #t 'zvt-26d-roach-ravager-bust)]
      [else (void)]))
  (define w
    (canary-world
     scenario-id subrun-id race enemy-race
     0 SC2-STARTING-MINERALS SC2-STARTING-GAS 0.0 0.0
     '() '()
     '() '() '() '() '() '() '() '()
     100
     path-b place-b z-b creep-b exp-b vis-b persistent-grids (make-hasheqv)
     32.5 32.5 -100
     (make-vector 10 '())
     (hasheqv)
     '()
     (mutable-seteqv) (mutable-seteqv) (mutable-seteqv)
     '() '() '() 0
     0 0 0 0 0 0
     (make-hasheq)
     0 0 0
     0 0.0 0
     (mutable-seteqv) (mutable-seteqv) (mutable-seteqv)
     0 0 0 0 0 0
     0.0 0
     0 0 0 0 0 0 #f
     (make-hasheq)
     rt))
  ;; Populate resources on all player + enemy expansion bases
  (for ([pt (in-list PLAYER-BASE-SITES)] [idx (in-naturals 0)])
    (populate-base-resources! w idx (car pt) (cdr pt)))
  (for ([pt (in-list ENEMY-BASE-SITES)] [idx (in-naturals 20)])
    (populate-base-resources! w idx (car pt) (cdr pt)))
  (set-canary-world-resources! w (reverse (canary-world-resources w)))

  ;; Spawn initial player TownHall + 12 workers (+ Overlord + 3 Larva for Zerg)
  (define th-sym (case race [(Zerg) 'hatchery] [(Terran) 'command-center] [else 'nexus]))
  (define w-sym (case race [(Zerg) 'drone] [(Terran) 'scv] [else 'probe]))
  (spawn-bldg! w 1 th-sym 32.5 32.5 #:ready? #t)
  (define main-mins
    (filter (lambda (r) (and (eq? (canary-resource-kind r) 'mineral)
                             (= (canary-resource-base-idx r) 0)))
            (canary-world-resources w)))
  (for ([i (in-range SC2-STARTING-WORKERS)])
    (define mp (list-ref main-mins (modulo i (length main-mins))))
    (spawn-unit! w 1 w-sym
                 (+ 30.5 (* 0.45 (modulo i 6)))
                 (+ 30.5 (* 0.45 (quotient i 6)))
                 #:order-ab 3666
                 #:order-tgt (canary-resource-tag mp)))
  (when (eq? race 'Zerg)
    (spawn-unit! w 1 'overlord 35.0 35.0)
    (for ([k (in-range 3)])
      (spawn-unit! w 1 'larva (+ 31.0 (* 1.2 k)) 29.5)))

  ;; Spawn initial Enemy Main TownHall
  (define eth-sym
    (cond
      [(eq? subrun-id 'pc_vs_random_safe_cheese_and_cg9_ht_no_amove) 'command-center]
      [else (case enemy-race [(Zerg) 'hatchery] [(Terran) 'command-center] [else 'nexus])]))
  (spawn-bldg! w 2 eth-sym 167.5 167.5 #:ready? #t)

  (refresh-creep-grid! w)
  (refresh-visibility-grid! w)
  w)

;; =============================================================================
;; 5. Independent Wire Control-Group & Human Fair-Play Step Verifier
;; =============================================================================

;; Updates `wire-cgs[0..9]` ONLY when an explicit wire control-group command is emitted.
(define (canary-apply-wire-cg-cmd! w act)
  (define cgs (canary-world-wire-cgs w))
  (match act
    [(list (and op (or 'control-group-set 'control-group-append
                       'control-group-steal 'control-group-append-steal))
           (? exact-integer? idx) raw-tags _ ...)
     (when (<= 0 idx 9)
       (define tags
         (filter (lambda (t) (and (exact-integer? t) (> t 0)))
                 (if (list? raw-tags) raw-tags (list raw-tags))))
       (set-canary-world-wire-cg-cmds-emitted!
        w (add1 (canary-world-wire-cg-cmds-emitted w)))
       (when (memv idx '(1 2 6))
         (define sst-eg (canary-world-script-state w))
         (for ([et (in-list tags)])
           (define eu (findf (lambda (u) (and (= (canary-unit-tag u) et)
                                              (= (canary-unit-owner u) 1)
                                              (memq (canary-unit-type u) '(egg larva))))
                             (canary-world-units w)))
           (when eu
             (hash-update! sst-eg (if (= idx 6) 'w45-egg-hotkey-cg6-binds 'w45-egg-hotkey-cg1-binds) add1 0)
             (when (not (canary-in-viewport-24x16? (canary-world-cam-x w) (canary-world-cam-y w)
                                                   (canary-unit-x eu) (canary-unit-y eu)))
               (hash-update! sst-eg 'w45-offscreen-egg-hotkey-binds add1 0)))))
       (case op
         [(control-group-set)
          (vector-set! cgs idx (remove-duplicates (sort tags <) =))]
         [(control-group-append)
          (vector-set! cgs idx (remove-duplicates (sort (append (vector-ref cgs idx) tags) <) =))]
         [(control-group-steal)
          (for ([g (in-range 10)])
            (vector-set! cgs g (if (= g idx)
                                   (remove-duplicates (sort tags <) = )
                                   (filter (lambda (x) (not (memv x tags))) (vector-ref cgs g)))))]
         [(control-group-append-steal)
          (for ([g (in-range 10)])
            (unless (= g idx)
              (vector-set! cgs g (filter (lambda (x) (not (memv x tags))) (vector-ref cgs g)))))
          (vector-set! cgs idx (remove-duplicates (sort (append (vector-ref cgs idx) tags) <) =))]))]
    [_ (void)]))

(define (prune-dead-wire-cgs! w alive-ally-tags)
  (define cgs (canary-world-wire-cgs w))
  (for ([g (in-range 10)])
    (vector-set! cgs g (filter (lambda (t) (set-member? alive-ally-tags t))
                               (vector-ref cgs g)))))

(define (lookup-entity-xy w tag)
  (or (for/or ([u (in-list (canary-world-units w))] #:when (= (canary-unit-tag u) tag))
        (cons (canary-unit-x u) (canary-unit-y u)))
      (for/or ([b (in-list (canary-world-buildings w))] #:when (= (canary-bldg-tag b) tag))
        (cons (canary-bldg-x b) (canary-bldg-y b)))
      (for/or ([r (in-list (canary-world-resources w))] #:when (= (canary-resource-tag r) tag))
        (cons (canary-resource-x r) (canary-resource-y r)))))

(define (larva-near-cg4-hatch? w ltag cg4-tags)
  (define lu
    (findf (lambda (u) (and (= (canary-unit-tag u) ltag)
                            (eq? (canary-unit-type u) 'larva)))
           (canary-world-units w)))
  (and lu
       (for/or ([htag (in-list cg4-tags)])
         (define hb (findf (lambda (b) (= (canary-bldg-tag b) htag))
                           (canary-world-buildings w)))
         (and hb (<= (dist2d (canary-unit-x lu) (canary-unit-y lu)
                             (canary-bldg-x hb) (canary-bldg-y hb))
                     7.5)))))

(define (canary-verify-wire-step! w fp-res bot-actions)
  (define frame (canary-world-frame w))
  ;; 1. Apply any explicit wire control-group commands
  (for ([act (in-list bot-actions)])
    (canary-apply-wire-cg-cmd! w act))

  ;; 2. Pre-step camera anchor (SC2 stamps ECmd at obs+1 before ECameraUpdate at obs+2)
  (define cam-x0 (canary-world-cam-x w))
  (define cam-y0 (canary-world-cam-y w))
  (define cam-mv (and fp-res (fairplay-step-result-wire-camera-action fp-res)))
  (when (fairplay-camera-move? cam-mv)
    (define nx (fairplay-camera-move-cam-x cam-mv))
    (define ny (fairplay-camera-move-cam-y cam-mv))
    (define d (dist2d cam-x0 cam-y0 nx ny))
    (define dt (- frame (canary-world-last-jump-frame w)))
    (when (and (>= d FAIRPLAY-SPM-MIN-JUMP-TILES)
               (>= dt FAIRPLAY-SPM-MIN-DT-LOOPS))
      (set-canary-world-last-jump-frame! w frame))
    (set-canary-world-cam-x! w nx)
    (set-canary-world-cam-y! w ny))

  (define eff-cx (if cam-mv cam-x0 (canary-world-cam-x w)))
  (define eff-cy (if cam-mv cam-y0 (canary-world-cam-y w)))
  (define fix-ok? (>= (- frame (canary-world-last-jump-frame w)) 4))

  ;; Snapshot controller internal CG bindings for diagnostic tracking
  (define fb (and fp-res (fairplay-step-result-feedback fp-res)))
  (define ctrl-cgs-ht (if fb (attention-feedback-bound-control-group-tags fb) (hasheqv)))
  (set-canary-world-ctrl-cgs! w ctrl-cgs-ht)

  ;; Track offscreen Robo/Stargate CG 5..7 binding (`CG 6 = Robo, CG 7 = Stargate`)
  (define cg57-set
    (SetUnion
     (for*/seteqv ([g (in-list '(5 6 7))] [t (in-list (vector-ref (canary-world-wire-cgs w) g))]) t)
     (for*/seteqv ([g (in-list '(5 6 7))] [t (in-list (hash-ref ctrl-cgs-ht g '()))]) t)))
  (define ctrl-all-cg-set
    (for*/seteqv ([(_idx ts) (in-hash ctrl-cgs-ht)] [t (in-list ts)]) t))
  (for ([rtag (in-set (canary-world-offscreen-completed-robo-sg-tags w))])
    (when (set-member? cg57-set rtag)
      (set-add! (canary-world-wire-cg5-bound-robo-sg-tags w) rtag))
    (when (set-member? ctrl-all-cg-set rtag)
      (set-add! (canary-world-ctrl-cg-bound-robo-sg-tags w) rtag)))

  (define wire-all-cg-set
    (for*/seteqv ([g (in-range 10)] [t (in-list (vector-ref (canary-world-wire-cgs w) g))]) t))
  (define wire-cg4-list (vector-ref (canary-world-wire-cgs w) 4))
  (define ctrl-cg4-list (hash-ref ctrl-cgs-ht 4 '()))

  ;; 3. Verify every emitted wire unit command
  (for ([cmd (in-list (if fp-res (fairplay-step-result-wire-unit-commands fp-res) '()))])
    (define ab-id (fairplay-unit-cmd-ability-id cmd))
    (define tk (fairplay-unit-cmd-target-kind cmd))
    (define tx (fairplay-unit-cmd-target-x cmd))
    (define ty (fairplay-unit-cmd-target-y cmd))
    (define ttag (fairplay-unit-cmd-target-unit-tag cmd))
    (define tags (fairplay-unit-cmd-unit-tags cmd))
    (define loc (classify-ability-locality ab-id tk))
    (case loc
      [(viewport-screen)
       (unless fix-ok?
         (set-canary-world-fixation-4f-violations!
          w (add1 (canary-world-fixation-4f-violations w))))
       (define tgt-xy
         (cond
           [(or (not (= tx 0.0)) (not (= ty 0.0))) (cons tx ty)]
           [(and (eq? tk 'unit) (> ttag 0)) (lookup-entity-xy w ttag)]
           [else #f]))
       (when tgt-xy
         (unless (canary-in-viewport-24x16? eff-cx eff-cy (car tgt-xy) (cdr tgt-xy))
           (set-canary-world-offscreen-24x16-violations!
            w (add1 (canary-world-offscreen-24x16-violations w))))
         (unless (or (in-fairplay-viewport? cam-x0 cam-y0 (car tgt-xy) (cdr tgt-xy) 28.0 22.0)
                     (in-fairplay-viewport? (canary-world-cam-x w) (canary-world-cam-y w) (car tgt-xy) (cdr tgt-xy) 28.0 22.0))
           (set-canary-world-offscreen-28x22-violations!
            w (add1 (canary-world-offscreen-28x22-violations w)))))]
      [(global-hotkey)
       (for ([t (in-list tags)])
         (define ent-xy (lookup-entity-xy w t))
         (define onscreen-24x16?
           (and fix-ok? ent-xy (canary-in-viewport-24x16? eff-cx eff-cy (car ent-xy) (cdr ent-xy))))
         (define in-wire-cg?
           (or (set-member? wire-all-cg-set t)
               (larva-near-cg4-hatch? w t wire-cg4-list)))
         (define in-ctrl-cg?
           (or (set-member? ctrl-all-cg-set t)
               (larva-near-cg4-hatch? w t ctrl-cg4-list)))
         (unless (or onscreen-24x16? in-wire-cg?)
           (set-canary-world-offscreen-missing-wire-cg!
            w (add1 (canary-world-offscreen-missing-wire-cg w))))
         (unless (or (and fix-ok? ent-xy (in-fairplay-viewport? eff-cx eff-cy (car ent-xy) (cdr ent-xy)))
                     in-ctrl-cg?)
           (set-canary-world-offscreen-missing-ctrl-cg!
            w (add1 (canary-world-offscreen-missing-ctrl-cg w)))))]
      [else (void)]))

  (when fp-res
    (set-canary-world-trace-step-results!
     w (cons (cons frame fp-res) (canary-world-trace-step-results w)))))

;; =============================================================================
;; 6. Observation Hash Builder (`obs` -> `step-live-bot-runtime!`)
;; =============================================================================

(define (build-canary-obs-hash w)
  (define frame (canary-world-frame w))
  (define-values (sup-used sup-cap) (recompute-ally-supply w))
  ;; Count assigned harvesters per ready TownHall and Gas structure
  (define th-assigned (make-hasheqv))
  (define gas-assigned (make-hasheqv))
  (define ally-ths
    (filter (lambda (b)
              (and (= (canary-bldg-owner b) 1)
                   (> (canary-bldg-hp b) 0.0)
                   (>= (canary-bldg-build-progress b) 1.0)
                   (not (canary-bldg-flying? b))
                   (memq (canary-bldg-type b)
                         '(hatchery lair hive command-center orbital-command planetary-fortress nexus))))
            (canary-world-buildings w)))
  (define gas-by-tag (make-hasheqv))
  (for ([b (in-list (canary-world-buildings w))]
        #:when (and (= (canary-bldg-owner b) 1)
                    (> (canary-bldg-hp b) 0.0)
                    (>= (canary-bldg-build-progress b) 1.0)
                    (memq (canary-bldg-type b) '(refinery assimilator extractor))))
    (hash-set! gas-by-tag (canary-bldg-tag b) b))

  (define min-harvesters 0)
  (define gas-harvesters 0)
  (for ([u (in-list (canary-world-units w))]
        #:when (and (= (canary-unit-owner u) 1)
                    (> (canary-unit-hp u) 0.0)
                    (memq (canary-unit-type u) '(scv probe drone))
                    (= (canary-unit-order-ab-id u) 3666)))
    (define ttag (canary-unit-order-tgt-id u))
    (cond
      [(hash-has-key? gas-by-tag ttag)
       (set! gas-harvesters (add1 gas-harvesters))
       (hash-update! gas-assigned ttag add1 0)]
      [(pair? ally-ths)
       (define best-th
         (argmin (lambda (th)
                   (dist2d (canary-unit-x u) (canary-unit-y u)
                           (canary-bldg-x th) (canary-bldg-y th)))
                 ally-ths))
       (when (<= (dist2d (canary-unit-x u) (canary-unit-y u)
                         (canary-bldg-x best-th) (canary-bldg-y best-th))
                 14.5)
         (set! min-harvesters (add1 min-harvesters))
         (hash-update! th-assigned (canary-bldg-tag best-th) add1 0))]))

  (define ally-unit-hashes
    (for/list ([u (in-list (canary-world-units w))]
               #:when (and (= (canary-unit-owner u) 1)
                           (> (canary-unit-hp u) 0.0)
                           (not (canary-unit-in-bunker-tag u))))
      (define ut (canary-unit-type u))
      (define st (lookup-unit-stats ut))
      (define fly? (vector-ref st 9))
      (define burr? (not (not (memq ut '(lurker-burrowed widow-mine-burrowed)))))
      (define oab (canary-unit-order-ab-id u))
      (define otgt (canary-unit-order-tgt-id u))
      (define otx (canary-unit-order-tx u))
      (define oty (canary-unit-order-ty u))
      (define is-build-ord?
        (or (<= 318 oab 333) (<= 880 oab 895) (<= 1152 oab 1167) (= oab 1768)))
      (define ords
        (if (> oab 0)
            (list (hasheq 'ability-id oab
                          'target-id otgt
                          'target-x otx
                          'target-y oty
                          'progress (if (> (canary-unit-morph-tot-frames u) 0)
                                        (- 1.0 (/ (exact->inexact (canary-unit-morph-rem-frames u))
                                                  (exact->inexact (canary-unit-morph-tot-frames u))))
                                        0.0)))
            '()))
      (define gs-buff?
        (for/or ([eff (in-list (canary-world-effects w))])
          (and (= (canary-effect-owner eff) 1)
               (eq? (canary-effect-type eff) 'guardian-shield)
               (> (canary-effect-rem-sec eff) 0.0)
               (<= (dist2d (canary-unit-x u) (canary-unit-y u)
                           (canary-effect-x eff) (canary-effect-y eff))
                   4.5))))
      (define utid
        (case ut
          [(disruptor-phased) 733]
          [(adept-phase-shift) 311]
          [else 0]))
      (hasheq 'id (canary-unit-tag u)
              'tag (canary-unit-tag u)
              'type ut
              'type-id utid
              'unit-type utid
              'unit_type utid
              'birth-frame (canary-unit-spawn-frame u)
              'x (canary-unit-x u)
              'y (canary-unit-y u)
              'z (canary-unit-z u)
              'hp (max 1 (exact-round (+ (canary-unit-hp u) (canary-unit-shield u))))
              'hull-hp (max 1 (exact-round (canary-unit-hp u)))
              'max-hp (max 1 (exact-round (+ (canary-unit-max-hp u) (canary-unit-max-shield u))))
              'shield (max 0 (exact-round (canary-unit-shield u)))
              'max-shield (max 0 (exact-round (canary-unit-max-shield u)))
              'energy (canary-unit-energy u)
              'energy-max (canary-unit-max-energy u)
              'flying? fly?
              'is-flying fly?
              'burrowed burr?
              'is-burrowed burr?
              'sieged (not (not (memq ut '(siege-tank-sieged liberator-ag widow-mine-burrowed lurker-burrowed))))
              'weapon-cooldown
              (let ([wcd-ht (hash-ref (canary-world-script-state w) 'unit-weapon-cd-ht #f)])
                (if (hash? wcd-ht)
                    (/ (exact->inexact (hash-ref wcd-ht (canary-unit-tag u) 0)) SC2-FASTER-FPS)
                    0.0))
              'weapon-cooldown-frames
              (let ([wcd-ht (hash-ref (canary-world-script-state w) 'unit-weapon-cd-ht #f)])
                (if (hash? wcd-ht) (hash-ref wcd-ht (canary-unit-tag u) 0) 0))
              'is-hallucination
              (let ([h-ht (hash-ref (canary-world-script-state w) 'hallucinated-unit-expire-ht #f)])
                (and (hash? h-ht) (hash-has-key? h-ht (canary-unit-tag u))))
              'hallucination?
              (let ([h-ht (hash-ref (canary-world-script-state w) 'hallucinated-unit-expire-ht #f)])
                (and (hash? h-ht) (hash-has-key? h-ht (canary-unit-tag u))))
              'carrying-minerals? #f
              'carrying-vespene? #f
              'has-build-order? is-build-ord?
              'orders ords
              'order-count (length ords)
              'order-ability-id oab
              'order-target-id otgt
              'order-target-x otx
              'order-target-y oty
              'passengers (if (memq ut '(warp-prism warp-prism-phasing medivac overlord-transport))
                              (for/list ([pu (in-list (canary-world-units w))]
                                         #:when (and (= (canary-unit-owner pu) 1)
                                                     (> (canary-unit-hp pu) 0.0)
                                                     (eqv? (canary-unit-in-bunker-tag pu) (canary-unit-tag u))))
                                (hasheq 'tag (canary-unit-tag pu)
                                        'id (canary-unit-tag pu)
                                        'type (canary-unit-type pu)
                                        'hp (max 1 (exact-round (+ (canary-unit-hp pu) (canary-unit-shield pu))))
                                        'max-hp (max 1 (exact-round (+ (canary-unit-max-hp pu) (canary-unit-max-shield pu))))))
                              '())
              'cargo-space-taken (if (memq ut '(warp-prism warp-prism-phasing medivac overlord-transport))
                                     (for/sum ([pu (in-list (canary-world-units w))]
                                               #:when (and (= (canary-unit-owner pu) 1)
                                                           (> (canary-unit-hp pu) 0.0)
                                                           (eqv? (canary-unit-in-bunker-tag pu) (canary-unit-tag u))))
                                       (if (memq (canary-unit-type pu) '(immortal siege-tank siege-tank-sieged archon)) 4 2))
                                     0)
              'cargo-space-max (if (memq ut '(warp-prism warp-prism-phasing medivac overlord-transport)) 8 0)
              'buffs (append (if (> (canary-unit-stim-rem-sec u) 0.0) '(stimpack) '())
                             (if gs-buff? '(guardian-shield) '()))
              'build-progress 1.0)))

  ;; Synthesize in-transit building records + unpaid mineral/gas escrow for workers walking to build sites
  ;; (matching `sc2-protobuf-ws.rkt:6354` so `bot-runtime.rkt:5724` `covered-in-transit?` never skips escrow!)
  (define-values (in-transit-bldgs in-transit-min in-transit-gas)
    (for/fold ([acc '()] [em 0] [eg 0])
              ([u (in-list (canary-world-units w))]
               #:when (and (= (canary-unit-owner u) 1)
                           (> (canary-unit-hp u) 0.0)
                           (memq (canary-unit-type u) '(scv probe drone))))
      (define oab (canary-unit-order-ab-id u))
      (define bsym (hash-ref BUILD-SYM-BY-ID oab #f))
      (define otx (canary-unit-order-tx u))
      (define oty (canary-unit-order-ty u))
      (if (and bsym otx oty
               (not (for/or ([b (in-list (canary-world-buildings w))]
                             #:when (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)))
                      (and (eq? (canary-bldg-type b) bsym)
                           (<= (dist2d otx oty (canary-bldg-x b) (canary-bldg-y b)) 5.0)))))
          (let* ([nd (lookup-sc2-tech-node bsym)]
                 [mc (if nd (sc2-tech-node-min-cost nd) 100)]
                 [gc (if nd (sc2-tech-node-gas-cost nd) 0)])
            (values
             (cons (hasheq 'id (+ 9000000 (canary-unit-tag u))
                           'type bsym
                           'x otx 'y oty 'z (world-z-at w otx oty)
                           'hp 200 'max-hp 500 'hp-pct 1.0
                           'build-progress 0.05
                           'vespene 2250 'vespene-contents 2250
                           'assigned-harvesters 0 'ideal-harvesters 0
                           'warp-cooldown 0.0 'rally-targets '()
                           'in-transit? #t 'powered? #t 'orders '() 'halted #f 'buffs '())
                   acc)
             (+ em mc)
             (+ eg gc)))
          (values acc em eg))))

  (define ally-bldg-hashes
    (append
     (for/list ([b (in-list (canary-world-buildings w))]
                #:when (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)))
       (define bt (canary-bldg-type b))
       (define bp (canary-bldg-build-progress b))
       (define powered?
         (if (and (eq? (canary-world-race w) 'Protoss) (protoss-bldg-needs-power? bt))
             (point-has-ally-pylon-power? w (canary-bldg-x b) (canary-bldg-y b))
             #t))
       (define ords
         (for/list ([o (in-list (canary-bldg-orders b))])
           (hasheq 'ability-id (canary-order-ability-id o)
                   'ability-sym (canary-order-sym o)
                   'progress (min 0.99 (/ (exact->inexact (canary-order-elapsed-frames o))
                                          (exact->inexact (max 1 (canary-order-total-frames o))))))))
       (define wg-busy? (and (eq? bt 'warp-gate) (> (canary-bldg-warp-cd-sec b) 0.0)))
       (define eff-oc (if wg-busy? (max 1 (length ords)) (length ords)))
       (define buffs
         (append (if (> (canary-bldg-chrono-rem-sec b) 0.0) '(chrono-boost) '())
                 (if (> (canary-bldg-inject-rem-sec b) 0.0) '(queen-spawn-larva-timer) '())
                 (if (memv (canary-bldg-tag b)
                           (hash-ref (canary-world-script-state w) 'supply-dropped-depot-tags '()))
                     '(supply-drop)
                     '())))
       (define rallies
         (cond
           [(> (canary-bldg-rally-target-id b) 0)
            (define rtid (canary-bldg-rally-target-id b))
            (list (hasheq 'tag rtid
                          'target-id rtid
                          'x (or (canary-bldg-rally-x b) (canary-bldg-x b))
                          'y (or (canary-bldg-rally-y b) (canary-bldg-y b))))]
           [(and (canary-bldg-rally-x b) (canary-bldg-rally-y b))
            (list (hasheq 'x (canary-bldg-rally-x b) 'y (canary-bldg-rally-y b)))]
           [else '()]))
       (hasheq 'id (canary-bldg-tag b)
               'tag (canary-bldg-tag b)
               'type bt
               'x (canary-bldg-x b)
               'y (canary-bldg-y b)
               'z (canary-bldg-z b)
               'hp (max 1 (exact-round (+ (canary-bldg-hp b) (canary-bldg-shield b))))
               'max-hp (max 1 (exact-round (+ (canary-bldg-max-hp b) (canary-bldg-max-shield b))))
               'hp-pct (/ (+ (canary-bldg-hp b) (canary-bldg-shield b))
                          (max 1.0 (+ (canary-bldg-max-hp b) (canary-bldg-max-shield b))))
               'shield (max 0 (exact-round (canary-bldg-shield b)))
               'max-shield (max 0 (exact-round (canary-bldg-max-shield b)))
               'energy (canary-bldg-energy b)
               'energy-max (canary-bldg-max-energy b)
               'build-progress bp
               'halted (canary-bldg-halted? b)
               'flying? (canary-bldg-flying? b)
               'lowered? (canary-bldg-lowered? b)
               'powered? powered?
               'has-addon? (> (canary-bldg-addon-tag b) 0)
               'add-on-tag (canary-bldg-addon-tag b)
               'addon (canary-bldg-addon-kind b)
               'addon-ready? (not (not (memq (canary-bldg-addon-kind b) '(techlab reactor))))
               'warp-cooldown (canary-bldg-warp-cd-sec b)
               'cooldown (if (eq? bt 'warp-gate)
                             (canary-bldg-warp-cd-sec b)
                             (canary-bldg-tumor-cd-sec b))
               'vespene (canary-bldg-vespene-contents b)
               'vespene-contents (canary-bldg-vespene-contents b)
               'assigned-harvesters (cond
                                      [(memq bt '(refinery assimilator extractor))
                                       (hash-ref gas-assigned (canary-bldg-tag b) 0)]
                                      [(memq bt '(hatchery lair hive command-center orbital-command planetary-fortress nexus))
                                       (hash-ref th-assigned (canary-bldg-tag b) 0)]
                                      [else 0])
               'ideal-harvesters (cond
                                   [(memq bt '(refinery assimilator extractor))
                                    (if (> (canary-bldg-vespene-contents b) 0) 3 0)]
                                   [(memq bt '(hatchery lair hive command-center orbital-command planetary-fortress nexus))
                                    16]
                                   [else 0])
               'cargo-space-taken (* 1 (length (canary-bldg-passengers b)))
               'cargo-space-max (if (eq? bt 'bunker) 4 0)
               'rally-targets rallies
               'buffs buffs
               'orders ords
               'order-count eff-oc
               'order-ability-id (if (pair? (canary-bldg-orders b))
                                     (canary-order-ability-id (car (canary-bldg-orders b)))
                                     0)))
     in-transit-bldgs))

  ;; Visible or weapon-revealed enemy units
  (define rev-ht (canary-world-enemy-reveal-ht w))
  (define enemy-unit-hashes
    (for/fold ([acc '()]) ([u (in-list (canary-world-units w))]
                           #:when (and (= (canary-unit-owner u) 2)
                                       (> (canary-unit-hp u) 0.0)
                                       (not (canary-unit-in-bunker-tag u))))
      (define vis?
        (or (= (world-vis-at w (canary-unit-x u) (canary-unit-y u)) 2)
            (<= frame (hash-ref rev-ht (canary-unit-tag u) -1))))
      (if (not vis?)
          acc
          (let* ([ut (canary-unit-type u)]
                 [st (lookup-unit-stats ut)]
                 [fly? (vector-ref st 9)])
            (cons (hasheq 'id (canary-unit-tag u)
                          'tag (canary-unit-tag u)
                          'type ut
                          'x (canary-unit-x u)
                          'y (canary-unit-y u)
                          'z (canary-unit-z u)
                          'hp (max 1 (exact-round (+ (canary-unit-hp u) (canary-unit-shield u))))
                          'hull-hp (max 1 (exact-round (canary-unit-hp u)))
                          'max-hp (max 1 (exact-round (+ (canary-unit-max-hp u) (canary-unit-max-shield u))))
                          'shield (max 0 (exact-round (canary-unit-shield u)))
                          'max-shield (max 0 (exact-round (canary-unit-max-shield u)))
                          'energy (canary-unit-energy u)
                          'flying? fly?
                          'is-flying fly?
                          'cloak (if (or (eq? ut 'dark-templar)
                                         (and (eq? ut 'banshee)
                                              (memq 'cloaking-field (canary-world-enemy-upgrades w))))
                                     2
                                     0)
                          'is-burrowed (not (not (memq ut '(lurker-burrowed widow-mine-burrowed))))
                          'burrowed (not (not (memq ut '(lurker-burrowed widow-mine-burrowed))))
                          'display-type 1
                          'attack-upgrade-level (canary-unit-atk-upg u)
                          'armor-upgrade-level (canary-unit-arm-upg u)
                          'shield-upgrade-level (canary-unit-shd-upg u))
                  acc)))))

  ;; Visible + fog-snapshot enemy structures (including cancelled/dead fogged structures until re-sighted!)
  (define sst-obs (canary-world-script-state w))
  (define rem-fog-snaps
    (filter (lambda (sb) (< (world-vis-at w (canary-bldg-x sb) (canary-bldg-y sb)) 2))
            (hash-ref sst-obs 'dead-fog-enemy-bldg-snaps '())))
  (hash-set! sst-obs 'dead-fog-enemy-bldg-snaps rem-fog-snaps)
  (define enemy-bldg-hashes
    (append
     (for/list ([sb (in-list rem-fog-snaps)])
       (define is-proxy? (< (dist2d (canary-bldg-x sb) (canary-bldg-y sb) 32.5 32.5) 85.0))
       (hasheq 'id (canary-bldg-tag sb) 'tag (canary-bldg-tag sb)
               'type (canary-bldg-type sb) 'x (canary-bldg-x sb) 'y (canary-bldg-y sb) 'z (canary-bldg-z sb)
               'hp 200 'max-hp (max 1 (exact-round (+ (canary-bldg-max-hp sb) (canary-bldg-max-shield sb))))
               'hp-pct 0.25 'build-progress (canary-bldg-build-progress sb)
               'flying? #f 'is-flying #f 'display-type 2 'snapshot? #t 'is-proxy? is-proxy?))
     (for/fold ([acc '()]) ([b (in-list (canary-world-buildings w))]
                            #:when (and (= (canary-bldg-owner b) 2) (> (canary-bldg-hp b) 0.0)))
      (define v (world-vis-at w (canary-bldg-x b) (canary-bldg-y b)))
      (when (= v 2)
        (set-canary-bldg-ever-seen-by-ally?! b #t))
      (if (not (or (= v 2) (canary-bldg-ever-seen-by-ally? b)))
          acc
          (let ([is-proxy? (< (dist2d (canary-bldg-x b) (canary-bldg-y b) 32.5 32.5) 85.0)])
            (cons (hasheq 'id (canary-bldg-tag b)
                          'tag (canary-bldg-tag b)
                          'type (canary-bldg-type b)
                          'x (canary-bldg-x b)
                          'y (canary-bldg-y b)
                          'z (canary-bldg-z b)
                          'hp (max 1 (exact-round (+ (canary-bldg-hp b) (canary-bldg-shield b))))
                          'max-hp (max 1 (exact-round (+ (canary-bldg-max-hp b) (canary-bldg-max-shield b))))
                          'hp-pct (/ (+ (canary-bldg-hp b) (canary-bldg-shield b))
                                     (max 1.0 (+ (canary-bldg-max-hp b) (canary-bldg-max-shield b))))
                          'build-progress (canary-bldg-build-progress b)
                          'flying? (canary-bldg-flying? b)
                          'is-flying (canary-bldg-flying? b)
                          'display-type (if (= v 2) 1 2)
                          'snapshot? (not (= v 2))
                          'is-proxy? is-proxy?)
                  acc))))))

  (define pending-upgs
    (for*/list ([b (in-list (canary-world-buildings w))]
                #:when (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0))
                [o (in-list (canary-bldg-orders b))]
                #:when (eq? (canary-order-kind o) 'research))
      (canary-order-sym o)))

  (define power-sources
    (if (not (eq? (canary-world-race w) 'Protoss))
        '()
        (append
         (for/list ([b (in-list (canary-world-buildings w))]
                    #:when (and (= (canary-bldg-owner b) 1)
                                (> (canary-bldg-hp b) 0.0)
                                (>= (canary-bldg-build-progress b) 1.0)
                                (eq? (canary-bldg-type b) 'pylon)))
           (hasheq 'tag (canary-bldg-tag b)
                   'x (canary-bldg-x b)
                   'y (canary-bldg-y b)
                   'radius 6.5))
         (for/list ([u (in-list (canary-world-units w))]
                    #:when (and (= (canary-unit-owner u) 1)
                                (> (canary-unit-hp u) 0.0)
                                (eq? (canary-unit-type u) 'warp-prism-phasing)))
           (hasheq 'tag (canary-unit-tag u)
                   'x (canary-unit-x u)
                   'y (canary-unit-y u)
                   'radius 3.75)))))

  (define mineral-patches
    (for/list ([r (in-list (canary-world-resources w))]
               #:when (and (eq? (canary-resource-kind r) 'mineral)
                           (> (canary-resource-contents r) 0.5)))
      (define mc (exact-round (canary-resource-contents r)))
      (hasheq 'id (canary-resource-tag r)
              'tag (canary-resource-tag r)
              'type 'mineral-field
              'x (canary-resource-x r)
              'y (canary-resource-y r)
              'minerals mc
              'mineral-contents mc)))

  (define geysers
    (for/list ([r (in-list (canary-world-resources w))]
               #:when (eq? (canary-resource-kind r) 'geyser))
      (define vc (exact-round (canary-resource-contents r)))
      (hasheq 'id (canary-resource-tag r)
              'tag (canary-resource-tag r)
              'type 'vespene-geyser
              'x (canary-resource-x r)
              'y (canary-resource-y r)
              'vespene vc
              'vespene-contents vc)))

  (define effect-hashes
    (for/list ([eff (in-list (canary-world-effects w))]
               #:when (> (canary-effect-rem-sec eff) 0.0))
      (define friendly? (= (canary-effect-owner eff) 1))
      (hasheq 'type (canary-effect-type eff)
              'effect-id (if (eq? (canary-effect-type eff) 'nuke-dot) 7 0)
              'x (canary-effect-x eff)
              'y (canary-effect-y eff)
              'radius (canary-effect-radius eff)
              'alliance (if friendly? 1 4)
              'friendly? friendly?
              'owner (canary-effect-owner eff))))
  (define nuke-pts
    (for/list ([eff (in-list (canary-world-effects w))]
               #:when (and (> (canary-effect-rem-sec eff) 0.0)
                           (eq? (canary-effect-type eff) 'nuke-dot)))
      (cons (canary-effect-x eff) (canary-effect-y eff))))

  (define neutral-unit-hashes
    (for/list ([nu (in-list (canary-world-units w))]
               #:when (and (= (canary-unit-owner nu) 3) (> (canary-unit-hp nu) 0.0)))
      (define nut (canary-unit-type nu))
      (define nutid (if (eq? nut 'xelnaga-tower) 149 478))
      (hasheq 'id (canary-unit-tag nu)
              'tag (canary-unit-tag nu)
              'type nut
              'type-id nutid
              'unit-type nutid
              'unit_type nutid
              'alliance 3
              'destructible? (eq? nut 'destructible-rock)
              'x (canary-unit-x nu)
              'y (canary-unit-y nu)
              'z (canary-unit-z nu)
              'hp (max 1 (exact-round (canary-unit-hp nu)))
              'health (max 1.0 (canary-unit-hp nu))
              'max-hp (max 1 (exact-round (canary-unit-max-hp nu))))))

  (define map-grids (canary-world-map-grids w))

  (define exp-cands
    (append (cdr PLAYER-BASE-SITES)
            (hash-ref sst-obs 'extra-expansion-pads '())))
  (define base-obs-ht
    (hasheq 'frame frame
            'race (canary-world-race w)
            'actual-race (canary-world-race w)
            'enemy-race (canary-world-enemy-race w)
            'opponent-requested-race (canary-world-enemy-race w)
            'minerals (max 0 (- (canary-world-minerals w) in-transit-min))
            'gas (max 0 (- (canary-world-gas w) in-transit-gas))
            'supply-used sup-used
            'supply-cap sup-cap
            'supply-left (max 0 (- sup-cap sup-used))
            'mineral-harvesters min-harvesters
            'gas-harvesters gas-harvesters
            'vespene-harvesters gas-harvesters
            'map-width 200.0
            'map-height 200.0
            'base-x 32.5 'base-y 32.5
            'natural-x 56.5 'natural-y 34.5
            'third-x 38.5 'third-y 66.5
            'enemy-x 167.5 'enemy-y 167.5
            'enemy-expand-x 143.5 'enemy-expand-y 165.5
            'enemy-natural-x 143.5 'enemy-natural-y 165.5
            'enemy-third-x 161.5 'enemy-third-y 133.5
            'enemy-fourth-x 117.5 'enemy-fourth-y 161.5
            'expansion-candidates exp-cands
            'expansion-pads exp-cands
            'ally-units ally-unit-hashes
            'ally-buildings ally-bldg-hashes
            'enemy-units enemy-unit-hashes
            'enemy-buildings enemy-bldg-hashes
            'neutral-units neutral-unit-hashes
            'mineral-patches mineral-patches
            'geysers geysers
            'power-sources power-sources
            'researched-upgrades (canary-world-researched-upgrades w)
            'pending-upgrades pending-upgs
            'effects effect-hashes
            'nuke-points nuke-pts
            'nuke-alert (pair? nuke-pts)
            'action-errors (canary-world-action-errors w)
            'dead-unit-tags (canary-world-dead-tags-step w)
            'map-grids map-grids))
  (if (hash-ref (canary-world-script-state w) 'zerg-213tumor-perf-armed #f)
      (hash-set* base-obs-ht
                 '__sanitized? #t
                 'ally-creep-tumors
                 (filter (lambda (bh)
                           (and (eq? (hash-ref bh 'type #f) 'creep-tumor-burrowed)
                                (not (set-member? (live-bot-runtime-used-creep-tumors (canary-world-runtime w))
                                                  (hash-ref bh 'id 0)))))
                         ally-bldg-hashes))
      base-obs-ht))

;; =============================================================================
;; 7. Wire Unit-Command Executor (SC2 Server Physics)
;; =============================================================================

(define (deduct-cost! w mcost gcost)
  (and (>= (canary-world-minerals w) mcost)
       (>= (canary-world-gas w) gcost)
       (begin
         (set-canary-world-minerals! w (- (canary-world-minerals w) mcost))
         (set-canary-world-gas! w (- (canary-world-gas w) gcost))
         #t)))

(define (push-action-error! w tag code)
  (set-canary-world-action-errors!
   w (cons (hasheq 'unit-tag tag 'result code)
           (canary-world-action-errors w))))

(define (warpgate-cd-sec sym)
  (case sym
    [(zealot) 20.0]
    [(stalker sentry adept) 23.0]
    [(high-templar dark-templar) 32.0]
    [else 23.0]))

(define (execute-wire-commands! w fp-res
                                #:pre-cam-x [pre-cam-x (canary-world-cam-x w)]
                                #:pre-cam-y [pre-cam-y (canary-world-cam-y w)])
  (set-canary-world-action-errors! w '())
  (when fp-res
    (define unit-by-tag (make-hasheqv))
    (for ([u (in-list (canary-world-units w))] #:when (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0)))
      (hash-set! unit-by-tag (canary-unit-tag u) u))
    (define bldg-by-tag (make-hasheqv))
    (for ([b (in-list (canary-world-buildings w))] #:when (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)))
      (hash-set! bldg-by-tag (canary-bldg-tag b) b))

    (for ([cmd (in-list (fairplay-step-result-wire-unit-commands fp-res))])
      (define ab-id (fairplay-unit-cmd-ability-id cmd))
      (define tk (fairplay-unit-cmd-target-kind cmd))
      (define tx (fairplay-unit-cmd-target-x cmd))
      (define ty (fairplay-unit-cmd-target-y cmd))
      (define ttag (fairplay-unit-cmd-target-unit-tag cmd))
      (define tags (fairplay-unit-cmd-unit-tags cmd))

      (cond
        ;; 1. Smart / Move / Patrol / Attack / Hold / Stop / Gather / Repair
        [(memv ab-id '(1 16 17 18 23 168 316 3665 3666 3674 3685 3793 3794 3795))
         (define sst-w (canary-world-script-state w))
         (when (and (= ab-id 16) (eq? tk 'point) (hash-ref sst-w 'w45-watch-prepool-kite #f))
           (define dr-cnt
             (count (lambda (t)
                      (define u0 (hash-ref unit-by-tag t #f))
                      (and u0 (eq? (canary-unit-type u0) 'drone)))
                    tags))
           (when (>= dr-cnt 2)
             (hash-update! sst-w 'w45-prepool-kite-move16-batches add1 0)))
         (when (and (= ab-id 16) (eq? tk 'point) (hash-ref sst-w 'w46-watch-prepool-0miner-kite #f))
           (define dr-cnt
             (count (lambda (t)
                      (define u0 (hash-ref unit-by-tag t #f))
                      (and u0 (eq? (canary-unit-type u0) 'drone)))
                    tags))
           (when (and (>= dr-cnt 2)
                      (>= (dist2d tx ty 27.0 32.5) 7.0))
             (hash-update! sst-w 'w46-prepool-open-kite-batches add1 0)))
         (when (and (= ab-id 16) (eq? tk 'point) (hash-ref sst-w 'w47-watch-prepool-cyclic #f))
           (define dr-cnt
             (count (lambda (t)
                      (define u0 (hash-ref unit-by-tag t #f))
                      (and u0 (eq? (canary-unit-type u0) 'drone)))
                    tags))
           (when (>= dr-cnt 2)
             (define inj-tags (hash-ref sst-w 'w47-injured-drone-tags '()))
             (when (for/or ([t (in-list tags)]) (memv t inj-tags))
               (hash-update! sst-w 'w47-prepool-lowhp-in-kite-batches add1 0))
             (define prev-wps (hash-ref sst-w 'w47-prepool-distinct-waypoints '()))
             (unless (for/or ([wp (in-list prev-wps)])
                       (< (dist2d tx ty (car wp) (cdr wp)) 3.0))
               (hash-set! sst-w 'w47-prepool-distinct-waypoints (cons (cons tx ty) prev-wps)))))
         (when (and (= ab-id 3666) (hash-ref sst-w 'w47-watch-prepool-cyclic #f))
           (when (for/or ([t (in-list tags)])
                   (define u0 (hash-ref unit-by-tag t #f))
                   (and u0 (eq? (canary-unit-type u0) 'drone)))
             (hash-update! sst-w 'w47-prepool-gather-evict-violations add1 0)))
         (when (and (= ab-id 16) (eq? tk 'point) (hash-ref sst-w 'w47-watch-pf-raid-evac #f))
           (define nat-scvs (hash-ref sst-w 'w47-pf-nat-scv-tags '()))
           (define hit-cnt (count (lambda (t) (memv t nat-scvs)) tags))
           (when (and (>= hit-cnt 4)
                      (> (dist2d tx ty 56.5 34.5) 10.0))
             (hash-update! sst-w 'w47-raid-evac-move16-batches add1 0)))
         (when (and (or (= ab-id 3666)
                        (and (= ab-id 1) (eq? tk 'unit) (set-member? (canary-world-mineral-tags-set w) ttag)))
                    (hash-ref sst-w 'w47-watch-pf-raid-resume #f))
           (define nat-scvs (hash-ref sst-w 'w47-pf-nat-scv-tags '()))
           (when (for/or ([t (in-list tags)]) (memv t nat-scvs))
             (hash-update! sst-w 'w47-raid-resume-gather-cmds add1 0)))
         (when (and (= ab-id 16) (eq? tk 'point) (fairplay-unit-cmd-queue? cmd)
                    (hash-ref sst-w 'w45-watch-cg9-queue #f))
           (hash-update! sst-w 'w45-cg9-queued-move16-cmds add1 0))
         (when (and (= ab-id 16) (eq? tk 'point) (hash-ref sst-w 'w48-watch-ring-recon #f)
                    (= (length tags) 1) (> tx 80.0))
           (define exp-ts (hash-ref sst-w 'w48-ring-expected-tags '()))
           (when (or (null? exp-ts) (memv (car tags) exp-ts))
             (if (fairplay-unit-cmd-queue? cmd)
                 (hash-update! sst-w 'w48-ring-queued-moves add1 0)
                 (hash-update! sst-w 'w48-ring-initial-moves add1 0))))
         (when (and (= ab-id 16) (eq? tk 'point) (hash-ref sst-w 'w50-watch-early-wipe-retreat #f)
                    (>= (length tags) 2) (< tx 88.0))
           (hash-update! sst-w 'w50-s40-early-wipe-move16-cmds add1 0))
         (when (and (or (= ab-id 3666) (= ab-id 1)) (eq? tk 'unit) (> ttag 0)
                    (hash-ref sst-w 'w51-watch-gas-freeze #f))
           (define gb-gf (hash-ref bldg-by-tag ttag #f))
           (when (and gb-gf (memq (canary-bldg-type gb-gf) '(assimilator refinery extractor)))
             (if (> (canary-bldg-vespene-contents gb-gf) 0)
                 (hash-update! sst-w 'w51-s41-gas-refill-cmds add1 0)
                 (hash-update! sst-w 'w51-s41-depleted-gas-violations add1 0))))
         (when (and (= ab-id 16) (eq? tk 'point) (hash-ref sst-w 'w45-watch-urgent-retreat #f)
                    (for/or ([t (in-list tags)]) (memv t (hash-ref sst-w 'w45-retreat-army-tags '()))))
           (define u-ret
             (for/or ([t (in-list tags)])
               (and (memv t (hash-ref sst-w 'w45-retreat-army-tags '()))
                    (hash-ref unit-by-tag t #f))))
           (when (or (< (dist2d tx ty 32.5 32.5) 95.0)
                     (and u-ret
                          (< (dist2d tx ty 32.5 32.5)
                             (- (dist2d (canary-unit-x u-ret) (canary-unit-y u-ret) 32.5 32.5) 1.5))))
             (hash-set! sst-w 'w45-last-retreat-move16-frame (canary-world-frame w))
             (when (and (>= (hash-ref sst-w 'w45-retreat-start-frame -1) 0)
                        (< (hash-ref sst-w 'w45-urgent-retreat-move16-frame -1) 0))
               (hash-set! sst-w 'w45-urgent-retreat-move16-frame (canary-world-frame w)))))
         (when (and (memv ab-id '(16 23)) (eq? tk 'point) (hash-ref sst-w 'w45-watch-concave #f)
                    (>= (length tags) 2)
                    (for/or ([t (in-list tags)])
                      (define u0 (hash-ref unit-by-tag t #f))
                      (and u0 (memq (canary-unit-type u0) '(stalker immortal zealot colossus)))))
           (hash-set! sst-w 'w45-concave-wing-targets
                      (cons (list (canary-world-frame w) tx ty) (hash-ref sst-w 'w45-concave-wing-targets '()))))
         (when (and (= ab-id 16)
                    (memv (hash-ref sst-w 'w41-fp2-scv-tag -1) tags)
                    (< (hash-ref sst-w 'w41-fp2-scv-move-frame -1) 0))
           (hash-set! sst-w 'w41-fp2-scv-move-frame (canary-world-frame w)))
         (when (and (= ab-id 1) (eq? tk 'unit) (> ttag 0))
           (define hb0 (hash-ref bldg-by-tag ttag #f))
           (when (and hb0 (canary-bldg-halted? hb0) (eq? (canary-bldg-type hb0) 'refinery))
             (hash-update! sst-w 'w41-halted-refinery-smart1-cmds add1 0)
             (define mf0 (hash-ref sst-w 'w41-fp2-scv-move-frame -1))
             (when (and (>= mf0 0) (memv (hash-ref sst-w 'w41-fp2-scv-tag -1) tags))
               (hash-set! sst-w 'w41-fp2-smart1-dt (- (canary-world-frame w) mf0)))))
         (when (hash-ref sst-w 'w41-nuke-keepout-watch #f)
           (define nk-start (hash-ref sst-w 'w41-nuke-start-frame -9999))
           (define nk-xy (hash-ref sst-w 'w41-nuke-xy '(56.5 . 34.5)))
           (define dt-nk (- (canary-world-frame w) nk-start))
           (when (<= 80 dt-nk 316)
             (cond
               [(and (memv ab-id '(1 16 17 23 3666 168 316 3685)) (eq? tk 'point))
                (when (<= (dist2d tx ty (car nk-xy) (cdr nk-xy)) 11.0)
                  (hash-update! sst-w 'w41-nuke-keepout-reentry-violations add1 0))]
               [(and (memv ab-id '(1 3666 168 316 3685)) (eq? tk 'unit) (> ttag 0))
                (define txy0 (lookup-entity-xy w ttag))
                (when (and txy0 (<= (dist2d (car txy0) (cdr txy0) (car nk-xy) (cdr nk-xy)) 11.0))
                  (hash-update! sst-w 'w41-nuke-keepout-reentry-violations add1 0))])))
         (when (and (= ab-id 3666)
                    (eq? tk 'unit)
                    (>= (/ (exact->inexact (canary-world-frame w)) SC2-FASTER-FPS) 240.0)
                    (set-member? (canary-world-mineral-tags-set w) ttag)
                    (>= (length tags) 6))
           (hash-update! sst-w 'clump-6plus-patch-evac-cmds add1 0))
         (when (and (or (= ab-id 3666)
                        (and (= ab-id 1) (eq? tk 'unit) (set-member? (canary-world-mineral-tags-set w) ttag)))
                    (hash-ref sst-w 'w43-watch-fp4a-reloc #f))
           (define gxy (or (and (> ttag 0) (lookup-entity-xy w ttag)) (cons tx ty)))
           (when gxy
             (if (<= (dist2d (car gxy) (cdr gxy) 104.0 132.0) 19.0)
                 (hash-update! sst-w 'w43-reloc-hazard-fp4a-violations add1 0)
                 (when (<= (dist2d (car gxy) (cdr gxy) 104.0 107.0) 14.5)
                   (hash-update! sst-w 'w43-reloc-safe-patch-gathers add1 0)))))
         (when (hash-ref sst-w 'w43-watch-fp4b #f)
           (define ght (hash-ref! sst-w 'w43-fp4b-last-gather-ht (lambda () (make-hasheqv))))
           (when (or (= ab-id 3666)
                     (and (= ab-id 1) (eq? tk 'unit) (set-member? (canary-world-mineral-tags-set w) ttag)))
             (define wtags
               (filter (lambda (t)
                         (define u0 (hash-ref unit-by-tag t #f))
                         (and u0 (memq (canary-unit-type u0) '(scv probe drone))))
                       tags))
             (for ([t (in-list wtags)])
               (hash-set! ght t (canary-world-frame w)))
             (when (and (>= (length wtags) 3)
                        (< (hash-ref sst-w 'w43-main-gather-fired-frame -1) 0))
               (hash-set! sst-w 'w43-main-gather-fired-frame (canary-world-frame w))))
           (when (or (memv ab-id '(23 3674))
                     (and (= ab-id 1) (eq? tk 'unit)
                          (for/or ([eu (in-list (canary-world-units w))])
                            (and (= (canary-unit-owner eu) 2) (> (canary-unit-hp eu) 0.0)
                                 (= (canary-unit-tag eu) ttag)))))
             (define wtags
               (filter (lambda (t)
                         (define u0 (hash-ref unit-by-tag t #f))
                         (and u0 (memq (canary-unit-type u0) '(scv probe drone))))
                       tags))
             (when (pair? wtags)
               (define rec16
                 (count (lambda (t)
                          (<= (- (canary-world-frame w) (hash-ref ght t -9999)) 16))
                        wtags))
               (when (>= rec16 3)
                 (hash-update! sst-w 'w43-fp4b-drill-violations add1 0))
               (when (<= 1 rec16 2)
                 (hash-update! sst-w 'w43-fp4b-trimmed-atk-batches add1 0))
               (when (and (= rec16 0) (>= (length wtags) 3))
                 (hash-update! sst-w 'w43-fp4b-post20-full-atk-batches add1 0)))))
         (when (and (= ab-id 23)
                    (hash-ref sst-w 'w43-watch-viper-infestor-hold #f)
                    (for/or ([t (in-list tags)])
                      (define u0 (hash-ref unit-by-tag t #f))
                      (and u0 (memq (canary-unit-type u0) '(viper infestor)))))
           (hash-update! sst-w 'w43-viper-infestor-attack23-violations add1 0))
         (when (and (= ab-id 23) (hash-ref sst-w 'w44-watch-cg9-casters #f))
           (when (for/or ([t (in-list tags)])
                   (define u0 (hash-ref unit-by-tag t #f))
                   (and u0 (memq (canary-unit-type u0) '(viper infestor infestor-burrowed high-templar))))
             (hash-update! sst-w 'w44-cg9-caster-attack23-violations add1 0))
           (when (for/or ([t (in-list tags)])
                   (define u0 (hash-ref unit-by-tag t #f))
                   (and u0
                        (memq (canary-unit-type u0) '(roach hydralisk zergling stalker zealot immortal))
                        (not (canary-in-viewport-24x16? pre-cam-x pre-cam-y
                                                        (canary-unit-x u0) (canary-unit-y u0)))))
             (hash-update! sst-w 'w44-cg1-offscreen-attack23-cmds add1 0)))
         (when (and (= ab-id 23)
                    (hash-ref sst-w 'w44-watch-cliff-convoy #f)
                    (for/or ([t (in-list tags)])
                      (define u0 (hash-ref unit-by-tag t #f))
                      (and u0 (memq (canary-unit-type u0) '(brood-lord viper)))))
           (define g-us
             (filter (lambda (au)
                       (and (= (canary-unit-owner au) 1) (> (canary-unit-hp au) 0.0)
                            (memq (canary-unit-type au) '(roach hydralisk lurker ultralisk))))
                     (canary-world-units w)))
           (define f-us
             (filter (lambda (au)
                       (and (= (canary-unit-owner au) 1) (> (canary-unit-hp au) 0.0)
                            (memq (canary-unit-type au) '(brood-lord viper))))
                     (canary-world-units w)))
           (when (and (pair? g-us) (pair? f-us))
             (define gn (exact->inexact (length g-us)))
             (define fn (exact->inexact (length f-us)))
             (define gcx (/ (for/fold ([s 0.0]) ([u0 (in-list g-us)]) (+ s (canary-unit-x u0))) gn))
             (define gcy (/ (for/fold ([s 0.0]) ([u0 (in-list g-us)]) (+ s (canary-unit-y u0))) gn))
             (define fcx (/ (for/fold ([s 0.0]) ([u0 (in-list f-us)]) (+ s (canary-unit-x u0))) fn))
             (define fcy (/ (for/fold ([s 0.0]) ([u0 (in-list f-us)]) (+ s (canary-unit-y u0))) fn))
             (when (> (dist2d fcx fcy gcx gcy) 11.0)
               (hash-update! sst-w 'w44-cliff-flyer-premature-attack23-violations add1 0))))
         (when (= ab-id 23)
           (define engaged-atk?
             (for/or ([t (in-list tags)])
               (define cu (hash-ref unit-by-tag t #f))
               (and cu
                    (not (memq (canary-unit-type cu) '(scv probe drone mule larva egg overlord overseer observer)))
                    (for/or ([eu (in-list (canary-world-units w))])
                      (and (= (canary-unit-owner eu) 2)
                           (> (canary-unit-hp eu) 0.0)
                           (not (memq (canary-unit-type eu) '(scv probe drone larva egg overlord overseer observer)))
                           (<= (dist2d (canary-unit-x cu) (canary-unit-y cu)
                                       (canary-unit-x eu) (canary-unit-y eu))
                               14.0))))))
           (when engaged-atk?
             (hash-update! sst-w 'engaged-attack-cmds add1 0))
           (let ([wcd-ht (hash-ref sst-w 'unit-weapon-cd-ht #f)])
             (when (and (hash? wcd-ht)
                        (eq? tk 'unit)
                        (for/or ([t (in-list tags)])
                          (define u0 (hash-ref unit-by-tag t #f))
                          (and u0 (eq? (canary-unit-type u0) 'marine)))
                        (for/or ([t (in-list tags)])
                          (define u0 (hash-ref unit-by-tag t #f))
                          (and u0 (memq (canary-unit-type u0) '(viking viking-fighter))
                               (> (hash-ref wcd-ht t 0) 6))))
               (hash-update! sst-w 'cooling-viking-merged-into-marine-atk add1 0)))
           (when (and (eq? tk 'unit) (> ttag 0))
             (define rock-u
               (findf (lambda (nu)
                        (and (= (canary-unit-owner nu) 3)
                             (> (canary-unit-hp nu) 0.0)
                             (eq? (canary-unit-type nu) 'destructible-rock)
                             (= (canary-unit-tag nu) ttag)))
                      (canary-world-units w)))
             (when rock-u
               (hash-update! sst-w 'rock-clear-batches add1 0)
               (hash-set! sst-w 'min-rock-clear-batch-tags
                          (min (length tags) (hash-ref sst-w 'min-rock-clear-batch-tags 999))))
             (when (and (hash-ref sst-w 'worker-rush-watch #f)
                        (for/or ([t (in-list tags)])
                          (define u0 (hash-ref unit-by-tag t #f))
                          (and u0 (memq (canary-unit-type u0) '(drone scv probe)))))
               (hash-update! sst-w 'worker-rush-attack-cmds add1 0)
               (define wr-tgt
                 (findf (lambda (eu) (and (= (canary-unit-owner eu) 2) (> (canary-unit-hp eu) 0.0)
                                          (= (canary-unit-tag eu) ttag)))
                        (canary-world-units w)))
               (when (and wr-tgt (< (abs (- (canary-unit-z wr-tgt) 12.0)) 0.45)
                          (<= (dist2d (canary-unit-x wr-tgt) (canary-unit-y wr-tgt) 32.5 32.5) 15.5))
                 (hash-update! sst-w 'w42-wr-plateau-sticky-atks add1 0)))
             (when (and (hash-ref sst-w 'w42-watch-ht-psiblast #f)
                        (for/or ([t (in-list tags)])
                          (define u0 (hash-ref unit-by-tag t #f))
                          (and u0 (eq? (canary-unit-type u0) 'high-templar)
                               (for/or ([eu (in-list (canary-world-units w))])
                                 (and (= (canary-unit-owner eu) 2) (> (canary-unit-hp eu) 0.0)
                                      (<= (dist2d (canary-unit-x u0) (canary-unit-y u0)
                                                  (canary-unit-x eu) (canary-unit-y eu))
                                          28.0))))))
               (hash-update! sst-w 'w42-ht-psiblast-attack23-violations add1 0))
             (define te-any
               (findf (lambda (eu) (and (= (canary-unit-owner eu) 2) (> (canary-unit-hp eu) 0.0)
                                        (= (canary-unit-tag eu) ttag)))
                      (canary-world-units w)))
             (when (and te-any
                        (for/or ([t (in-list tags)])
                          (define u0 (hash-ref unit-by-tag t #f))
                          (and u0 (memq (canary-unit-type u0)
                                        '(hydralisk corruptor marine viking-fighter viking stalker)))))
               (cond
                 [(eq? (canary-unit-type te-any) 'carrier)
                  (hash-update! sst-w 'carrier-hull-focus-cmds add1 0)]
                 [(and (eq? (canary-unit-type te-any) 'interceptor)
                       (for/or ([ce (in-list (canary-world-units w))])
                         (and (= (canary-unit-owner ce) 2) (> (canary-unit-hp ce) 0.0)
                              (eq? (canary-unit-type ce) 'carrier)
                              (<= (dist2d (canary-unit-x te-any) (canary-unit-y te-any)
                                          (canary-unit-x ce) (canary-unit-y ce))
                                  16.0))))
                  (hash-update! sst-w 'interceptor-focus-violations add1 0)]))
             (when (for/or ([t (in-list tags)])
                     (define u0 (hash-ref unit-by-tag t #f))
                     (and u0 (eq? (canary-unit-type u0) 'siege-tank-sieged)))
               (define te-bldg
                 (findf (lambda (eb) (and (= (canary-bldg-owner eb) 2) (> (canary-bldg-hp eb) 0.0)
                                          (= (canary-bldg-tag eb) ttag)))
                        (canary-world-buildings w)))
               (when (and te-bldg (hash-ref sst-w 'w43-watch-tank-ff #f))
                 (hash-update! sst-w 'w43-tank-safe-struct-redirects add1 0))
               (define te
                 (findf (lambda (eu) (and (= (canary-unit-owner eu) 2) (> (canary-unit-hp eu) 0.0)
                                          (= (canary-unit-tag eu) ttag)))
                        (canary-world-units w)))
               (when te
                 (when (hash-ref sst-w 'w43-watch-tank-ff #f)
                   (define f-sup
                     (for/fold ([s 0.0]) ([au (in-list (canary-world-units w))]
                                          #:when (and (= (canary-unit-owner au) 1) (> (canary-unit-hp au) 0.0)
                                                      (not (vector-ref (lookup-unit-stats (canary-unit-type au)) 9))
                                                      (<= (dist2d (canary-unit-x te) (canary-unit-y te)
                                                                  (canary-unit-x au) (canary-unit-y au))
                                                          1.65)))
                       (+ s (unit-supply-weight (canary-unit-type au)))))
                   (define e-sup
                     (for/fold ([s 0.0]) ([eu2 (in-list (canary-world-units w))]
                                          #:when (and (= (canary-unit-owner eu2) 2) (> (canary-unit-hp eu2) 0.0)
                                                      (not (vector-ref (lookup-unit-stats (canary-unit-type eu2)) 9))
                                                      (<= (dist2d (canary-unit-x te) (canary-unit-y te)
                                                                  (canary-unit-x eu2) (canary-unit-y eu2))
                                                          1.65)))
                       (+ s (unit-supply-weight (canary-unit-type eu2)))))
                   (when (and (> f-sup 0.0) (>= f-sup (* 0.45 e-sup)))
                     (hash-update! sst-w 'w43-tank-ff-2eq2-violations add1 0)))
                 (define near-ally-bio
                   (count (lambda (au)
                            (and (= (canary-unit-owner au) 1) (> (canary-unit-hp au) 0.0)
                                 (memq (canary-unit-type au) '(marine marauder ghost))
                                 (<= (dist2d (canary-unit-x te) (canary-unit-y te)
                                             (canary-unit-x au) (canary-unit-y au))
                                     1.65)))
                          (canary-world-units w)))
                 (if (or (>= near-ally-bio 2)
                         (and (>= near-ally-bio 1) (memq (canary-unit-type te) '(zealot zergling ultralisk))))
                     (hash-update! sst-w 'tank-friendly-bio-focus-violations add1 0)
                     (hash-update! sst-w 'tank-splashsafe-deep-focus-cmds add1 0)))))
           (when (and (= ab-id 23) (hash-ref sst-w 'w48-watch-protoss-anti-bc #f)
                      (= ttag (hash-ref sst-w 'w48-injured-bc-tag -1))
                      (>= (length tags) 4))
             (hash-update! sst-w 'w48-s36-injured-bc-focus-batches add1 0)))
         (when (and (memv ab-id '(16 23)) (eq? tk 'point))
           (when (and (hash-ref sst-w 'w49-watch-endgame-sweep #f)
                      (>= (canary-world-frame w) 1008)
                      (= ab-id 23)
                      (>= (length tags) 4))
             (hash-update! sst-w 'w49-s37-sweep-atk23-cmds add1 0)
             (define tset (hash-ref sst-w 'w49-s37-sweep-atk23-targets #f))
             (when (set-mutable? tset)
               (set-add! tset (cons (exact-round tx) (exact-round ty)))))
           (when (and (hash-ref sst-w 'w49-watch-runby-prong #f)
                      (>= (length tags) 4)
                      (let ([rt-rb (canary-world-runtime w)])
                        (define te-rb (and rt-rb (rt-tactics-engine-state rt-rb)))
                        (define sr-rb (and (tactics-engine-state? te-rb) (tactics-engine-state-registry te-rb)))
                        (define hp-ts (if sr-rb (squad-registry-tags-for sr-rb 'harass-prong-a) '()))
                        (and (pair? hp-ts)
                             (for/or ([t (in-list tags)]) (memv t hp-ts)))))
             (when (and (= ab-id 16) (not (fairplay-unit-cmd-queue? cmd)))
               (hash-update! sst-w 'w49-s38-runby-flank-moves add1 0))
             (when (and (= ab-id 23) (fairplay-unit-cmd-queue? cmd))
               (hash-update! sst-w 'w49-s38-runby-shift-atks add1 0))
             (when (and (= ab-id 23) (not (fairplay-unit-cmd-queue? cmd)))
               (hash-update! sst-w 'w49-s38-runby-direct-atks add1 0)))
           (when (and (= ab-id 23)
                      (hash-ref sst-w 'w43-watch-tank-18t-commit #f)
                      (for/or ([t (in-list tags)])
                        (define u0 (hash-ref unit-by-tag t #f))
                        (and u0 (eq? (canary-unit-type u0) 'siege-tank-sieged)
                             (> (dist2d (canary-unit-x u0) (canary-unit-y u0) tx ty) 13.0))))
             (hash-update! sst-w 'w43-rooted-tank-gt13t-amove-violations add1 0))
           (when (and (= ab-id 16)
                      (hash-ref sst-w 'w43-watch-viper-infestor-hold #f)
                      (for/or ([t (in-list tags)])
                        (define u0 (hash-ref unit-by-tag t #f))
                        (and u0 (memq (canary-unit-type u0) '(viper infestor)))))
             (hash-update! sst-w 'w43-viper-infestor-move-holds add1 0))
           (when (and (= ab-id 16)
                      (hash-ref sst-w 'w44-watch-cg9-casters #f)
                      (for/or ([t (in-list tags)])
                        (define u0 (hash-ref unit-by-tag t #f))
                        (and u0 (memq (canary-unit-type u0) '(viper infestor infestor-burrowed high-templar)))))
             (hash-update! sst-w 'w44-cg9-caster-move16-escorts add1 0))
           (when (and (= ab-id 16)
                      (hash-ref sst-w 'w44-watch-cliff-convoy #f)
                      (for/or ([t (in-list tags)])
                        (define u0 (hash-ref unit-by-tag t #f))
                        (and u0 (memq (canary-unit-type u0) '(brood-lord viper)))))
             (hash-update! sst-w 'w44-cliff-flyer-convoy-move16-cmds add1 0))
           (when (and (= ab-id 16)
                      (hash-ref sst-w 'w44-watch-2immortal-reinforce #f)
                      (>= (length tags) 2))
             (define imm-ts (hash-ref sst-w 'w44-reinforce-imm-tags '()))
             (when (and (>= (length imm-ts) 2)
                        (for/and ([it (in-list imm-ts)]) (memv it tags)))
               (hash-update! sst-w 'w44-2immortal-batch-move-releases add1 0)))
           (when (and (hash-ref sst-w 'w43-watch-zero-army-endgame-sweep #f)
                      (< (/ (exact->inexact (canary-world-frame w)) SC2-FASTER-FPS) 30.0)
                      (for/or ([t (in-list tags)])
                        (define u0 (hash-ref unit-by-tag t #f))
                        (and u0 (memq (canary-unit-type u0) '(marine marauder)))))
             (define rear-tks
               (filter (lambda (au)
                         (and (= (canary-unit-owner au) 1) (> (canary-unit-hp au) 0.0)
                              (memq (canary-unit-type au) '(siege-tank siege-tank-sieged))))
                       (canary-world-units w)))
             (define bio-us0
               (filter (lambda (au)
                         (and (= (canary-unit-owner au) 1) (> (canary-unit-hp au) 0.0)
                              (memq (canary-unit-type au) '(marine marauder))))
                       (canary-world-units w)))
             (when (and (pair? rear-tks) (pair? bio-us0))
               (define tn (exact->inexact (length rear-tks)))
               (define tcx (/ (for/fold ([s 0.0]) ([tu (in-list rear-tks)]) (+ s (canary-unit-x tu))) tn))
               (define tcy (/ (for/fold ([s 0.0]) ([tu (in-list rear-tks)]) (+ s (canary-unit-y tu))) tn))
               (define bn (exact->inexact (length bio-us0)))
               (define bcx (/ (for/fold ([s 0.0]) ([bu (in-list bio-us0)]) (+ s (canary-unit-x bu))) bn))
               (define bcy (/ (for/fold ([s 0.0]) ([bu (in-list bio-us0)]) (+ s (canary-unit-y bu))) bn))
               (when (> (dist2d bcx bcy tcx tcy) 10.0)
                 (cond
                   [(> (dist2d tx ty tcx tcy) 20.0)
                    (hash-update! sst-w 'w43-convoy-bypass-forward-cmds add1 0)]
                   [(< (dist2d tx ty tcx tcy) 9.5)
                    (hash-update! sst-w 'w43-convoy-backward-leash-pulls add1 0)]))))
           (when (and (= ab-id 23)
                      (hash-ref sst-w 'w42-watch-ht-psiblast #f)
                      (for/or ([t (in-list tags)])
                        (define u0 (hash-ref unit-by-tag t #f))
                        (and u0 (eq? (canary-unit-type u0) 'high-templar)
                             (for/or ([eu (in-list (canary-world-units w))])
                               (and (= (canary-unit-owner eu) 2) (> (canary-unit-hp eu) 0.0)
                                    (<= (dist2d (canary-unit-x u0) (canary-unit-y u0)
                                                (canary-unit-x eu) (canary-unit-y eu))
                                        28.0))))))
             (hash-update! sst-w 'w42-ht-psiblast-attack23-violations add1 0))
           (when (and (= ab-id 16)
                      (hash-ref sst-w 'w42-watch-ht-psiblast #f)
                      (for/or ([t (in-list tags)])
                        (define u0 (hash-ref unit-by-tag t #f))
                        (and u0 (eq? (canary-unit-type u0) 'high-templar))))
             (define near-ranged-e
               (filter (lambda (eu) (and (= (canary-unit-owner eu) 2) (> (canary-unit-hp eu) 0.0)))
                       (canary-world-units w)))
             (when (and (pair? near-ranged-e)
                        (for/and ([eu (in-list near-ranged-e)])
                          (>= (dist2d tx ty (canary-unit-x eu) (canary-unit-y eu)) 10.5)))
               (hash-update! sst-w 'w42-ht-rear-leash-holds add1 0)))
           (when (and (hash-ref sst-w 'w42-watch-viking-standoff #f)
                      (for/or ([t (in-list tags)])
                        (define u0 (hash-ref unit-by-tag t #f))
                        (and u0 (memq (canary-unit-type u0) '(viking viking-fighter)))))
             (define tempests
               (filter (lambda (eu) (and (= (canary-unit-owner eu) 2) (> (canary-unit-hp eu) 0.0)
                                         (eq? (canary-unit-type eu) 'tempest)))
                       (canary-world-units w)))
             (when (pair? tempests)
               (define md-cmd
                 (apply min (map (lambda (eu) (dist2d tx ty (canary-unit-x eu) (canary-unit-y eu))) tempests)))
               (when (<= 9.4 md-cmd 13.9)
                 (hash-update! sst-w 'w42-viking-deadzone-cmd-violations add1 0))))
           ;; Wave 38 (a) Bio backward kite/retreat vs closing Chargelots under anchored SiegeTanks
           (when (and (>= (length tags) 4)
                      (for/or ([t (in-list tags)])
                        (define u0 (hash-ref unit-by-tag t #f))
                        (and u0 (memq (canary-unit-type u0) '(marine marauder))))
                      (for/or ([eu (in-list (canary-world-units w))])
                        (and (= (canary-unit-owner eu) 2) (> (canary-unit-hp eu) 0.0)
                             (eq? (canary-unit-type eu) 'zealot)
                             (for/or ([t (in-list tags)])
                               (define u0 (hash-ref unit-by-tag t #f))
                               (and u0 (<= (dist2d (canary-unit-x u0) (canary-unit-y u0)
                                                   (canary-unit-x eu) (canary-unit-y eu))
                                           5.5)
                                    (> (dist2d tx ty (canary-unit-x eu) (canary-unit-y eu))
                                       (+ (dist2d (canary-unit-x u0) (canary-unit-y u0)
                                                  (canary-unit-x eu) (canary-unit-y eu))
                                          0.5)))))))
             (hash-update! sst-w 'bio-kite-retreat-vs-chargelot-cmds add1 0)))
         (when (and (= ab-id 16) (eq? tk 'point))
           (define nova-us
             (filter-map (lambda (t)
                           (define u0 (hash-ref unit-by-tag t #f))
                           (and u0 (eq? (canary-unit-type u0) 'disruptor-phased) u0))
                         tags))
           (when (pair? nova-us)
             (if (< (length nova-us) (length tags))
                 (hash-update! sst-w 'nova-merged-with-army-cmds add1 0)
                 (let* ([nu0 (car nova-us)]
                        [nx0 (canary-unit-x nu0)]
                        [ny0 (canary-unit-y nu0)]
                        [ecands
                         (filter (lambda (eu)
                                   (and (= (canary-unit-owner eu) 2)
                                        (> (canary-unit-hp eu) 0.0)
                                        (<= (dist2d nx0 ny0 (canary-unit-x eu) (canary-unit-y eu)) 24.0)))
                                 (canary-world-units w))])
                   (when (pair? ecands)
                     (define en (exact->inexact (length ecands)))
                     (define ecx (/ (for/fold ([s 0.0]) ([eu (in-list ecands)]) (+ s (canary-unit-x eu))) en))
                     (define ecy (/ (for/fold ([s 0.0]) ([eu (in-list ecands)]) (+ s (canary-unit-y eu))) en))
                     (define d0 (dist2d nx0 ny0 ecx ecy))
                     (define d1 (dist2d tx ty ecx ecy))
                     (define min-enemy-d1
                       (apply min (map (lambda (eu) (dist2d tx ty (canary-unit-x eu) (canary-unit-y eu))) ecands)))
                     (cond
                       [(or (< d1 (- d0 0.25)) (<= d1 2.0) (<= min-enemy-d1 2.5))
                        (hash-update! sst-w 'nova-forward-steers add1 0)]
                       [(and (> d1 (+ d0 2.0))
                             (> min-enemy-d1 4.0)
                             (< (dist2d tx ty 32.5 32.5) (- (dist2d nx0 ny0 32.5 32.5) 1.5)))
                        (hash-update! sst-w 'nova-backward-pulls add1 0)])))))
           (when (for/or ([t (in-list tags)])
                   (define u0 (hash-ref unit-by-tag t #f))
                   (and u0 (memq (canary-unit-type u0) '(spine-crawler-uprooted spore-crawler-uprooted))))
             (hash-update! sst-w 'crawler-transit-moves add1 0))
           (when (for/or ([t (in-list tags)])
                   (define u0 (hash-ref unit-by-tag t #f))
                   (and u0 (eq? (canary-unit-type u0) 'overseer)))
             (define stealth-or-aa-enemies
               (filter (lambda (eu)
                         (and (= (canary-unit-owner eu) 2) (> (canary-unit-hp eu) 0.0)
                              (memq (canary-unit-type eu) '(widow-mine-burrowed viking-fighter viking))))
                       (canary-world-units w)))
             (define ally-front-units
               (filter (lambda (au)
                         (and (= (canary-unit-owner au) 1) (> (canary-unit-hp au) 0.0)
                              (memq (canary-unit-type au) '(roach ravager hydralisk zergling lurker lurker-burrowed queen))))
                       (canary-world-units w)))
             (when (and (pair? stealth-or-aa-enemies) (pair? ally-front-units))
               (define an (exact->inexact (length ally-front-units)))
               (define pcx (/ (for/fold ([s 0.0]) ([au (in-list ally-front-units)]) (+ s (canary-unit-x au))) an))
               (define pcy (/ (for/fold ([s 0.0]) ([au (in-list ally-front-units)]) (+ s (canary-unit-y au))) an))
               (define ne (argmin (lambda (eu) (dist2d pcx pcy (canary-unit-x eu) (canary-unit-y eu))) stealth-or-aa-enemies))
               (define ded (dist2d pcx pcy (canary-unit-x ne) (canary-unit-y ne)))
               (when (and (> ded 0.1) (<= ded 22.0))
                 (define ux0 (/ (- (canary-unit-x ne) pcx) ded))
                 (define uy0 (/ (- (canary-unit-y ne) pcy) ded))
                 (define front-proj
                   (for/fold ([mp 0.0]) ([au (in-list ally-front-units)])
                     (max mp (+ (* (- (canary-unit-x au) pcx) ux0) (* (- (canary-unit-y au) pcy) uy0)))))
                 (define cmd-proj (+ (* (- tx pcx) ux0) (* (- ty pcy) uy0)))
                 (hash-update! sst-w 'overseer-clamp-samples add1 0)
                 (when (> cmd-proj (+ front-proj 0.55))
                   (hash-update! sst-w 'overseer-clamp-violations add1 0)))))
           (when (and (= (length tags) 1)
                      (= (car tags) (hash-ref sst-w 'watchtower-arrived-tag -1))
                      (for/or ([nu (in-list (canary-world-units w))])
                        (and (= (canary-unit-owner nu) 3)
                             (eq? (canary-unit-type nu) 'xelnaga-tower)
                             (<= (dist2d tx ty (canary-unit-x nu) (canary-unit-y nu)) 5.0))))
             (hash-update! sst-w 'watchtower-post-arrival-move16-repeats add1 0))
           (when (and (for/or ([t (in-list tags)])
                        (define u0 (hash-ref unit-by-tag t #f))
                        (and u0 (memq (canary-unit-type u0) '(viking viking-fighter))))
                      (not (for/or ([t (in-list tags)])
                             (define u0 (hash-ref unit-by-tag t #f))
                             (and u0 (eq? (canary-unit-type u0) 'marine))))
                      (for/or ([eu (in-list (canary-world-units w))])
                        (and (= (canary-unit-owner eu) 2) (> (canary-unit-hp eu) 0.0)
                             (eq? (canary-unit-type eu) 'battlecruiser))))
             (hash-update! sst-w 'viking-separated-kite-moves add1 0))
           ;; Wave 38 (a) Bio backward kite/retreat vs closing Chargelots under anchored SiegeTanks
           (when (and (>= (length tags) 4)
                      (for/or ([t (in-list tags)])
                        (define u0 (hash-ref unit-by-tag t #f))
                        (and u0 (memq (canary-unit-type u0) '(marine marauder))))
                      (for/or ([eu (in-list (canary-world-units w))])
                        (and (= (canary-unit-owner eu) 2) (> (canary-unit-hp eu) 0.0)
                             (eq? (canary-unit-type eu) 'zealot)
                             (for/or ([t (in-list tags)])
                               (define u0 (hash-ref unit-by-tag t #f))
                               (and u0 (<= (dist2d (canary-unit-x u0) (canary-unit-y u0)
                                                   (canary-unit-x eu) (canary-unit-y eu))
                                           4.8)
                                    (> (dist2d tx ty (canary-unit-x eu) (canary-unit-y eu))
                                       (+ (dist2d (canary-unit-x u0) (canary-unit-y u0)
                                                  (canary-unit-x eu) (canary-unit-y eu))
                                          0.6)))))))
             (hash-update! sst-w 'bio-kite-retreat-vs-chargelot-cmds add1 0))
           ;; Wave 38 (b) 150e Viper backward-leash violation check + fogged 'base-expand pre-walk + 2-wing PsiStorm split
           (for ([t (in-list tags)])
             (define u0 (hash-ref unit-by-tag t #f))
             (when (and u0 (eq? (canary-unit-type u0) 'viper) (>= (canary-unit-energy u0) 125.0))
               (define near-e
                 (filter (lambda (eu) (and (= (canary-unit-owner eu) 2) (> (canary-unit-hp eu) 0.0)))
                         (canary-world-units w)))
               (when (and (pair? near-e)
                          (for/and ([eu (in-list near-e)])
                            (> (dist2d (canary-unit-x u0) (canary-unit-y u0)
                                       (canary-unit-x eu) (canary-unit-y eu))
                               6.8))
                          (for/or ([eu (in-list near-e)])
                            (define d0 (dist2d (canary-unit-x u0) (canary-unit-y u0)
                                               (canary-unit-x eu) (canary-unit-y eu)))
                            (and (<= 7.5 d0 14.0)
                                 (> (dist2d tx ty (canary-unit-x eu) (canary-unit-y eu)) (+ d0 1.2)))))
                 (hash-update! sst-w 'viper-150e-leash-retreat-violations add1 0)))
             (when (and u0 (memq (canary-unit-type u0) '(drone scv probe))
                        (= (world-vis-at w tx ty) 1)
                        (for/or ([pt (in-list (cdr PLAYER-BASE-SITES))])
                          (<= (dist2d tx ty (car pt) (cdr pt)) 4.5)))
               (hash-update! sst-w 'fogged-expand-prewalk-cmds add1 0)))
           (when (and (>= (length tags) 4)
                      (for/or ([eff (in-list (canary-world-effects w))])
                        (and (= (canary-effect-owner eff) 2)
                             (eq? (canary-effect-type eff) 'psi-storm)
                             (> (canary-effect-rem-sec eff) 0.0)
                             (<= (dist2d tx ty (canary-effect-x eff) (canary-effect-y eff)) 12.0))))
             (define prev-f (hash-ref sst-w 'last-psistorm-wing-frame -1))
             (define prev-y (hash-ref sst-w 'last-psistorm-wing-ty 0.0))
             (if (and (= prev-f (canary-world-frame w))
                      (> (abs (- ty prev-y)) 2.0))
                 (hash-update! sst-w 'psistorm-2wing-splits add1 0)
                 (begin
                   (hash-set! sst-w 'last-psistorm-wing-frame (canary-world-frame w))
                   (hash-set! sst-w 'last-psistorm-wing-ty ty))))
           ;; Wave 39 worker-rush weapon-off batch-move check + Nuke >= 11.5t batched evacuation check
           (when (and (hash-ref sst-w 'worker-rush-watch #f)
                      (>= (length tags) 2)
                      (null? (filter (lambda (eff)
                                       (and (> (canary-effect-rem-sec eff) 0.0)
                                            (eq? (canary-effect-type eff) 'nuke-dot)))
                                     (canary-world-effects w)))
                      (for/and ([t (in-list tags)])
                        (define u0 (hash-ref unit-by-tag t #f))
                        (and u0 (memq (canary-unit-type u0) '(drone scv probe))
                             (>= (canary-unit-hp u0) 16.0))))
             (hash-update! sst-w 'worker-rush-healthy-batch-move-retreats add1 0))
           (for ([eff (in-list (canary-world-effects w))]
                 #:when (and (> (canary-effect-rem-sec eff) 0.0)
                             (eq? (canary-effect-type eff) 'nuke-dot)))
             (when (and (for/or ([t (in-list tags)])
                          (define u0 (hash-ref unit-by-tag t #f))
                          (and u0 (<= (dist2d (canary-unit-x u0) (canary-unit-y u0)
                                              (canary-effect-x eff) (canary-effect-y eff))
                                      10.5)))
                        (>= (dist2d tx ty (canary-effect-x eff) (canary-effect-y eff)) 11.5))
               (hash-update! sst-w 'nuke-evac-ge11-5t-batches add1 0)
               (hash-set! sst-w 'nuke-evac-min-batch-tags
                          (min (length tags) (hash-ref sst-w 'nuke-evac-min-batch-tags 999))))))
         (when (memv ab-id '(16 18))
           (define col-us
             (filter-map (lambda (t)
                           (define u0 (hash-ref unit-by-tag t #f))
                           (and u0 (eq? (canary-unit-type u0) 'colossus) u0))
                         tags))
           (when (pair? col-us)
             (define art-es
               (filter (lambda (eu)
                         (and (= (canary-unit-owner eu) 2) (> (canary-unit-hp eu) 0.0)
                              (memq (canary-unit-type eu) '(siege-tank-sieged tempest))
                              (<= (dist2d (canary-unit-x (car col-us)) (canary-unit-y (car col-us))
                                          (canary-unit-x eu) (canary-unit-y eu))
                                  18.0)))
                       (canary-world-units w)))
             (when (pair? art-es)
               (define ae0 (car art-es))
               (define cu0 (car col-us))
               (define d0 (dist2d (canary-unit-x cu0) (canary-unit-y cu0)
                                  (canary-unit-x ae0) (canary-unit-y ae0)))
               (cond
                 [(and (= ab-id 16) (eq? tk 'point)
                       (< (dist2d tx ty (canary-unit-x ae0) (canary-unit-y ae0)) (- d0 0.5)))
                  (hash-update! sst-w 'colossus-inward-dive-violations add1 0)]
                 [(or (= ab-id 18)
                      (and (= ab-id 16) (eq? tk 'point)
                           (> (dist2d tx ty (canary-unit-x ae0) (canary-unit-y ae0)) (+ d0 0.25))))
                  (hash-update! sst-w 'colossus-rear-leash-holds add1 0)]))))
         (define queued-cmd? (fairplay-unit-cmd-queue? cmd))
         (for ([t (in-list tags)])
           (define u (hash-ref unit-by-tag t #f))
           (when (and u
                      (or (not queued-cmd?)
                          (not (hash-has-key? BUILD-SYM-BY-ID (canary-unit-order-ab-id u)))))
             (set-canary-unit-order-ab-id! u ab-id)
             (set-canary-unit-order-tgt-id! u (if (eq? tk 'unit) ttag 0))
             (set-canary-unit-order-tx! u (if (eq? tk 'point) tx #f))
             (set-canary-unit-order-ty! u (if (eq? tk 'point) ty #f))))]

        ;; 2. Rally Workers / Rally Units / Zerg Hatchery Combat Rally (3690 / 3673 / 211)
        [(memv ab-id '(3690 3673 211))
         (define rtxy (and (eq? tk 'unit) (> ttag 0) (lookup-entity-xy w ttag)))
         (when (= ab-id 211)
           (hash-update! (canary-world-script-state w) 'w46-hatch-rally-211-cmds add1 0))
         (for ([t (in-list tags)])
           (define b (hash-ref bldg-by-tag t #f))
           (when b
             (set-canary-bldg-rally-target-id! b (if (eq? tk 'unit) ttag 0))
             (set-canary-bldg-rally-x! b (cond [(eq? tk 'point) tx] [rtxy (car rtxy)] [else #f]))
             (set-canary-bldg-rally-y! b (cond [(eq? tk 'point) ty] [rtxy (cdr rtxy)] [else #f]))))]

        ;; 3. Build / Expand Structures
        [(hash-ref BUILD-SYM-BY-ID ab-id #f)
         => (lambda (bsym)
              (define w0 (and (pair? tags) (hash-ref unit-by-tag (car tags) #f)))
              (when (and w0 (memq (canary-unit-type w0) '(scv probe drone)))
                (define nd (lookup-sc2-tech-node bsym))
                (define prereqs-ok?
                  (or (not nd) (andmap (lambda (pr) (ally-has-prereq? w pr)) (sc2-tech-node-prereqs nd))))
                (define geyser-r
                  (and (memq bsym '(refinery assimilator extractor))
                       (findf (lambda (r) (and (eq? (canary-resource-kind r) 'geyser)
                                               (= (canary-resource-tag r) ttag)))
                              (canary-world-resources w))))
                (define eff-tx (if geyser-r (canary-resource-x geyser-r) tx))
                (define eff-ty (if geyser-r (canary-resource-y geyser-r) ty))
                (define power-ok?
                  (or (not (eq? (canary-world-race w) 'Protoss))
                      (not (protoss-bldg-needs-power? bsym))
                      (point-has-ally-pylon-power? w eff-tx eff-ty)))
                (define creep-ok?
                  (if (eq? (canary-world-race w) 'Zerg)
                      (or (memq bsym '(hatchery extractor))
                          (world-crept-at? w eff-tx eff-ty))
                      (or (memq bsym '(refinery assimilator))
                          (not (world-crept-at? w eff-tx eff-ty)))))
                (when (and (eq? bsym 'supply-depot)
                           (world-crept-at? w eff-tx eff-ty))
                  (hash-update! (canary-world-script-state w) 'crept-tile-depot-cmds add1 0))
                (define site-ok?
                  (or geyser-r
                      (and (world-buildable-at? w eff-tx eff-ty)
                           (not (for/or ([b (in-list (canary-world-buildings w))]
                                         #:when (and (> (canary-bldg-hp b) 0.0)
                                                     (not (canary-bldg-flying? b))))
                                  (< (dist2d eff-tx eff-ty (canary-bldg-x b) (canary-bldg-y b)) 2.2))))))
                (cond
                  [(not (and prereqs-ok? power-ok? creep-ok? site-ok?))
                   (push-action-error! w (canary-unit-tag w0) 45)]
                  [else
                   (define sst-b (canary-world-script-state w))
                   (when (and (eq? bsym 'supply-depot) (hash-ref sst-b 'watch-46-39-block #f))
                     (hash-update! sst-b 'replacement-depots-ordered-46-39 add1 0))
                   (when (and (eq? bsym 'supply-depot) (hash-ref sst-b 'w42-watch-safe-rear-depot #f))
                     (define min-ramp-ed
                       (for/fold ([md 99.0]) ([eu (in-list (canary-world-units w))]
                                              #:when (and (= (canary-unit-owner eu) 2) (> (canary-unit-hp eu) 0.0)))
                         (min md (dist2d eff-tx eff-ty (canary-unit-x eu) (canary-unit-y eu)))))
                     (if (or (>= eff-tx 40.0) (<= min-ramp-ed 13.5))
                         (hash-update! sst-b 'w42-front-ramp-depot-violations add1 0)
                         (hash-update! sst-b 'w42-safe-rear-depots add1 0)))
                   (when (and (eq? bsym 'cybernetics-core) (hash-ref sst-b 'w42-watch-recovery-cybercore #f))
                     (hash-update! sst-b 'w42-recovery-cybercore-894-cmds add1 0))
                   (when (and (memq bsym '(engineering-bay missile-turret))
                              (hash-ref sst-b 'w46-watch-proxy-sg-aa #f)
                              (= (hash-ref sst-b 'w46-proxy-sg-mobile-aa-trained 0) 0))
                     (hash-update! sst-b 'w46-proxy-sg-premature-turret-violations add1 0))
                   (when (and (eq? bsym 'extractor) (hash-ref sst-b 'w46-watch-zero-gas-extractor #f))
                     (hash-update! sst-b 'w46-zero-gas-extractor-cmds add1 0))
                   (when (hash-ref sst-b 'w47-watch-terran-outer-aa-addon #f)
                     (when (eq? bsym 'missile-turret)
                       (hash-update! sst-b 'w47-outer-turret-cmds add1 0))
                     (when (eq? bsym 'factory)
                       (hash-update! sst-b 'w47-deadlock-2nd-factory-cmds add1 0)))
                   (when (hash-ref sst-b 'w47-watch-pvz-charge-splash #f)
                     (when (eq? bsym 'twilight-council)
                       (hash-update! sst-b 'w47-pvz-twilight-cmds add1 0))
                     (when (memq bsym '(robotics-bay templar-archive templar-archives))
                       (hash-update! sst-b 'w47-pvz-splash-bldg-cmds add1 0)))
                   (when (and (eq? bsym 'spine-crawler)
                              (hash-ref sst-b 'w47-watch-z12p-no-home-spine #f)
                              (<= (dist2d eff-tx eff-ty 32.5 32.5) 44.0))
                     (hash-update! sst-b 'w47-z12p-home-spine-violations add1 0))
                   (when (hash-ref sst-b 'w48-watch-terran-post-fallback #f)
                     (when (eq? bsym 'factory)
                       (hash-update! sst-b 'w48-s35-t-factory-cmds add1 0))
                     (when (eq? bsym 'command-center)
                       (hash-update! sst-b 'w48-s35-t-cc-cmds add1 0)))
                   (when (and (eq? bsym 'spire)
                              (hash-ref sst-b 'w48-watch-zvp-air-harass #f))
                     (hash-update! sst-b 'w48-s36-zvp-spire-violations add1 0))
                   (when (hash-ref sst-b 'w48-watch-tvt-air-3cc #f)
                     (when (eq? bsym 'starport)
                       (hash-update! sst-b 'w48-s36-tvt-sp-cmds add1 0))
                     (when (eq? bsym 'command-center)
                       (hash-update! sst-b 'w48-s36-tvt-cc-cmds add1 0)))
                   (when (and (eq? bsym 'factory)
                              (hash-ref sst-b 'w48-watch-terran-heavy-fac #f))
                     (hash-update! sst-b 'w48-s36-heavy-fac-cmds add1 0))
                   (when (hash-ref sst-b 'w48-watch-protoss-anti-bc #f)
                     (when (eq? bsym 'stargate)
                       (hash-update! sst-b 'w48-s36-antibc-sg-cmds add1 0))
                     (when (eq? bsym 'fleet-beacon)
                       (hash-update! sst-b 'w48-s36-antibc-fb-cmds add1 0)))
                   (when (hash-ref sst-b 'w49-watch-p-thin-4th-and-gw #f)
                     (when (eq? bsym 'nexus)
                       (hash-update! sst-b 'w49-s38-p-thin-4th-nexus-violations add1 0))
                     (when (eq? bsym 'stargate)
                       (hash-update! sst-b 'w49-s38-p-thin-stargate-violations add1 0))
                     (when (eq? bsym 'gateway)
                       (hash-update! sst-b 'w49-s38-p-gw-foundation-cmds add1 0)))
                   (when (and (hash-ref sst-b 'w49-watch-pvp-robobay #f)
                              (eq? bsym 'robotics-bay))
                     (hash-update! sst-b 'w49-s38-pvp-robobay-cmds add1 0))
                   (when (hash-ref sst-b 'w49-watch-z-6m30-no-spore-no-bloat #f)
                     (when (eq? bsym 'spore-crawler)
                       (hash-update! sst-b 'w49-s38-z-blind-spore-violations add1 0))
                     (define ally-csup-z
                       (for/sum ([u (in-list (canary-world-units w))]
                                 #:when (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0)
                                             (not (memq (canary-unit-type u) '(drone overlord overseer larva egg queen)))))
                         (unit-supply-weight (canary-unit-type u))))
                     (when (< ally-csup-z 34.0)
                       (when (eq? bsym 'hatchery)
                         (hash-update! sst-b 'w49-s38-z-thin-4th-hatch-violations add1 0))
                       (define inprog-ztech
                         (count (lambda (b)
                                  (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                                       (< (canary-bldg-build-progress b) 1.0)
                                       (memq (canary-bldg-type b)
                                             '(roach-warren baneling-nest hydralisk-den lurker-den infestation-pit spire ultralisk-cavern))))
                                (canary-world-buildings w)))
                       (when (or (memq bsym '(infestation-pit ultralisk-cavern))
                                 (and (memq bsym '(roach-warren baneling-nest hydralisk-den lurker-den spire))
                                      (>= inprog-ztech 1)))
                         (hash-update! sst-b 'w49-s38-z-multi-tech-violations add1 0))))
                   (when (and (hash-ref sst-b 'w49-watch-tvz-3rd-cc #f)
                              (eq? bsym 'command-center))
                     (hash-update! sst-b 'w49-s38-tvz-3rd-cc-cmds add1 0))
                   (when (hash-ref sst-b 'w50-watch-4b-terran-scale #f)
                     (when (eq? bsym 'barracks)
                       (hash-update! sst-b 'w50-s40-rax-cmds add1 0))
                     (when (eq? bsym 'starport)
                       (hash-update! sst-b 'w50-s40-extra-sp-violations add1 0)))
                   (when (hash-ref sst-b 'w50-watch-pvp-robo-before-ht #f)
                     (when (eq? bsym 'templar-archive)
                       (hash-update! sst-b 'w50-s40-pvp-premature-ta-violations add1 0))
                     (when (eq? bsym 'robotics-bay)
                       (hash-update! sst-b 'w50-s40-pvp-robo-or-upg-cmds add1 0)))
                   (when (hash-ref sst-b 'w51-watch-upg-430-bay #f)
                     (when (memq bsym '(forge evolution-chamber engineering-bay))
                       (hash-update! sst-b 'w51-s41-bay-cmds add1 0)))
                   (when (and (hash-ref sst-b 'w51-watch-battery-cap #f)
                              (eq? bsym 'shield-battery))
                     (hash-update! sst-b 'w51-s41-p-excess-battery-violations add1 0))
                   (when (and (eq? bsym 'nexus) (hash-ref sst-b 'watch-4nexus-6fac #f))
                     (define cur-nxs
                       (count (lambda (b) (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                                               (eq? (canary-bldg-type b) 'nexus)))
                              (canary-world-buildings w)))
                     (define cur-facs
                       (count (lambda (b) (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                                               (memq (canary-bldg-type b)
                                                     '(gateway warp-gate robotics-facility stargate))))
                              (canary-world-buildings w)))
                     (when (and (>= cur-nxs 3) (< cur-facs 6) (< (canary-world-minerals w) 950))
                       (hash-update! sst-b 'nexus4-lt6-fac-violations add1 0)))
                   (when (and (eq? bsym 'shield-battery)
                              (<= (dist2d eff-tx eff-ty 56.5 34.5) 18.0))
                     (if (> (+ (- eff-tx 56.5) (- eff-ty 34.5)) -3.5)
                         (hash-update! (canary-world-script-state w) 'front-choke-shield-batteries add1 0)
                         (hash-update! (canary-world-script-state w) 'rear-pocket-shield-battery-violations add1 0)))
                   (when (and (eq? bsym 'pylon) (hash-ref sst-b 'watch-74-70-safe-pylon #f))
                     (hash-update! sst-b 'unblock-74-70-pylons-ordered add1 0)
                     (define near-hot-enemy?
                       (for/or ([eu (in-list (canary-world-units w))])
                         (and (= (canary-unit-owner eu) 2) (> (canary-unit-hp eu) 0.0)
                              (not (memq (canary-unit-type eu) '(scv probe drone overlord observer)))
                              (<= (dist2d eff-tx eff-ty (canary-unit-x eu) (canary-unit-y eu)) 14.0))))
                     (cond
                       [near-hot-enemy?
                        (hash-update! sst-b 'unblock-74-70-under-fire-repower-violations add1 0)]
                       [(> (dist2d eff-tx eff-ty 32.5 32.5) 44.0)
                        (hash-update! sst-b 'unblock-74-70-outer-th-violations add1 0)]
                       [else
                        (hash-update! sst-b 'unblock-74-70-safe-home-pylons add1 0)]))
                   (set-canary-unit-order-ab-id! w0 ab-id)
                   (set-canary-unit-order-tgt-id! w0 (if geyser-r ttag 0))
                   (set-canary-unit-order-tx! w0 eff-tx)
                   (set-canary-unit-order-ty! w0 eff-ty)])))]

        ;; 4. Terran Addon Construction
        [(hash-ref ADDON-SYM-BY-ID ab-id #f)
         => (lambda (asym)
              (for ([t (in-list tags)])
                (define b (hash-ref bldg-by-tag t #f))
                (when (and b
                           (>= (canary-bldg-build-progress b) 1.0)
                           (not (canary-bldg-flying? b))
                           (null? (canary-bldg-orders b))
                           (not (canary-bldg-addon-kind b)))
                  (define ptype (canary-bldg-type b))
                  (define full-sym
                    (case asym
                      [(techlab) (string->symbol (format "~a-techlab" ptype))]
                      [(reactor) (string->symbol (format "~a-reactor" ptype))]
                      [else asym]))
                  (define is-rx? (memq full-sym '(barracks-reactor factory-reactor starport-reactor)))
                  (define mcost 50)
                  (define gcost (if is-rx? 50 25))
                  (define bf (if is-rx? 800 400))
                  ;; Track FactoryTechLab stalling Hellion when < 2 Hellions produced
                  (when (and (eq? full-sym 'factory-techlab)
                             (< (hash-ref (canary-world-produced-counts w) 'hellion 0) 2))
                    (set-canary-world-factory-techlab-hellion-blocks!
                     w (add1 (canary-world-factory-techlab-hellion-blocks w))))
                  (when (deduct-cost! w mcost gcost)
                    (define ab (spawn-bldg! w 1 full-sym
                                            (+ (canary-bldg-x b) 2.5)
                                            (- (canary-bldg-y b) 0.5)
                                            #:ready? #f
                                            #:build-frames bf))
                    (set-canary-bldg-addon-tag! b (canary-bldg-tag ab))
                    (set-canary-bldg-addon-kind! b 'addon-building)
                    (set-canary-bldg-orders!
                     b (list (canary-order ab-id full-sym 'addon 0 0.0 0.0 0 bf)))
                    (when (and (eq? full-sym 'starport-reactor)
                               (hash-ref (canary-world-script-state w) 'w48-watch-tvt-air-3cc #f))
                      (hash-update! (canary-world-script-state w) 'w48-s36-tvt-sprx-cmds add1 0))))))]

        ;; 5. Structure Morphs (OC, PF, Lair, Hive, GreaterSpire, LurkerDen, WarpGate)
        [(hash-ref BLDG-MORPH-SYM-BY-ID ab-id #f)
         => (lambda (msym)
              (for ([t (in-list tags)])
                (define b (hash-ref bldg-by-tag t #f))
                (when (and b (>= (canary-bldg-build-progress b) 1.0) (null? (canary-bldg-orders b)))
                  (cond
                    [(eq? msym 'warp-gate)
                     (when (and (eq? (canary-bldg-type b) 'gateway)
                                (memq 'warp-gate-research (canary-world-researched-upgrades w)))
                       (set-canary-bldg-orders!
                        b (list (canary-order ab-id 'warp-gate 'morph-bldg 0 0.0 0.0 0 157))))]
                    [else
                     (define nd (lookup-sc2-tech-node msym))
                     (when (and nd
                                (andmap (lambda (pr) (ally-has-prereq? w pr)) (sc2-tech-node-prereqs nd))
                                (deduct-cost! w (sc2-tech-node-min-cost nd) (sc2-tech-node-gas-cost nd)))
                       (when (eq? msym 'greater-spire)
                         (hash-set! (canary-world-script-state w) 'w41-greater-spire-1220-started #t))
                       (when (eq? msym 'planetary-fortress)
                         (define d-main (dist2d (canary-bldg-x b) (canary-bldg-y b) 32.5 32.5))
                         (if (> d-main 42.0)
                             (hash-update! (canary-world-script-state w) 'outer-pf-1450-morphs add1 0)
                             (when (<= d-main 18.0)
                               (hash-update! (canary-world-script-state w) 'inner-pf-1450-violations add1 0))))
                       (set-canary-bldg-orders!
                        b (list (canary-order ab-id msym 'morph-bldg 0 0.0 0.0 0
                                              (sc2-tech-node-build-frames nd)))))]))))]

        ;; 6. Protoss Warp-In (1413..1419)
        [(hash-ref WARP-SYM-BY-ID ab-id #f)
         => (lambda (wsym)
              (define nd (lookup-sc2-tech-node wsym))
              (for ([t (in-list tags)])
                (define wg (hash-ref bldg-by-tag t #f))
                (define-values (su sc) (recompute-ally-supply w))
                (when (and wg nd
                           (eq? (canary-bldg-type wg) 'warp-gate)
                           (>= (canary-bldg-build-progress wg) 1.0)
                           (<= (canary-bldg-warp-cd-sec wg) 0.0)
                           (point-has-ally-pylon-power? w (canary-bldg-x wg) (canary-bldg-y wg))
                           (point-has-ally-pylon-power? w tx ty)
                           (andmap (lambda (pr) (ally-has-prereq? w pr)) (sc2-tech-node-prereqs nd))
                           (<= (+ su (sc2-tech-node-supply-cost nd)) sc)
                           (deduct-cost! w (sc2-tech-node-min-cost nd) (sc2-tech-node-gas-cost nd)))
                  (define cd-base (warpgate-cd-sec wsym))
                  (define cd (if (> (canary-bldg-chrono-rem-sec wg) 0.0) (* cd-base 0.67) cd-base))
                  (set-canary-bldg-warp-cd-sec! wg cd)
                  (when (and (eq? wsym 'high-templar)
                             (hash-ref (canary-world-script-state w) 'w42-watch-ht-safe-warp #f))
                    (define sst-hw (canary-world-script-state w))
                    (define min-ed
                      (for/fold ([md 99.0]) ([eu (in-list (canary-world-units w))]
                                             #:when (and (= (canary-unit-owner eu) 2) (> (canary-unit-hp eu) 0.0)
                                                         (not (memq (canary-unit-type eu) '(scv probe drone overlord observer)))))
                        (min md (dist2d tx ty (canary-unit-x eu) (canary-unit-y eu)))))
                    (if (>= min-ed 22.0)
                        (hash-update! sst-hw 'w42-ht-safe-rear-warps add1 0)
                        (hash-update! sst-hw 'w42-ht-unsafe-frontline-warp-violations add1 0)))
                  (when (hash-ref (canary-world-script-state w) 'w47-watch-pvp-sentry-oracle #f)
                    (when (eq? wsym 'sentry)
                      (hash-update! (canary-world-script-state w) 'w47-pvp-extra-sentry-violations add1 0))
                    (when (memq wsym '(stalker zealot))
                      (hash-update! (canary-world-script-state w) 'w47-pvp-dps-trained-cmds add1 0)))
                  (set-canary-world-pending-warps!
                   w (cons (vector wsym tx ty 112) (canary-world-pending-warps w))))))]

        ;; 7. Unit Morphs (Baneling 4121, Ravager 2330, Lurker 2332, BroodLord 1372, Overseer 1448, Archon 1766)
        [(hash-ref UNIT-MORPH-SYM-BY-ID ab-id #f)
         => (lambda (msym)
              (cond
                [(eq? msym 'archon)
                 (when (= (length tags) 2)
                   (define u1 (hash-ref unit-by-tag (car tags) #f))
                   (define u2 (hash-ref unit-by-tag (cadr tags) #f))
                   (when (and u1 u2
                              (memq (canary-unit-type u1) '(high-templar dark-templar))
                              (memq (canary-unit-type u2) '(high-templar dark-templar)))
                     (set-canary-unit-hp! u2 0.0)
                     (set-canary-unit-type! u1 'archon)
                     (set-canary-unit-hp! u1 10.0)
                     (set-canary-unit-max-hp! u1 10.0)
                     (set-canary-unit-shield! u1 350.0)
                     (set-canary-unit-max-shield! u1 350.0)
                     (hash-update! (canary-world-produced-counts w) 'archon add1 0)
                     (when (hash-ref (canary-world-script-state w) 'w48-watch-protoss-tank-ht #f)
                       (hash-update! (canary-world-script-state w) 'w48-s36-ht-premature-archon-merges add1 0))
                     (when (and (hash-ref (canary-world-script-state w) 'w51-watch-sentry-ht #f)
                                (= (hash-ref (canary-world-script-state w) 'w51-s42-ht-storm-casts 0) 0))
                       (hash-update! (canary-world-script-state w) 'w51-s42-ht-fb-or-archon-before-storm add1 0))))]
                [else
                 (define nd (lookup-sc2-tech-node msym))
                 (when (and nd (andmap (lambda (pr) (ally-has-prereq? w pr)) (sc2-tech-node-prereqs nd)))
                   (define parent-sym
                     (case msym
                       [(baneling) 'zergling]
                       [(ravager) 'roach]
                       [(lurker) 'hydralisk]
                       [(brood-lord) 'corruptor]
                       [(overseer overlord-transport) 'overlord]
                       [else 'zergling]))
                   (define cocoon-sym
                     (case msym
                       [(baneling) 'baneling-cocoon]
                       [(ravager) 'ravager-cocoon]
                       [(lurker) 'lurker-egg]
                       [(brood-lord) 'brood-lord-cocoon]
                       [else 'overseer-cocoon]))
                   (define net-sup-delta
                     (max 0.0 (- (unit-supply-weight msym) (unit-supply-weight parent-sym))))
                   (for ([t (in-list tags)])
                     (define u (hash-ref unit-by-tag t #f))
                     (define-values (su sc) (recompute-ally-supply w))
                     (when (and u
                                (eq? (canary-unit-type u) parent-sym)
                                (or (<= net-sup-delta 0.01)
                                    (<= (+ su net-sup-delta) sc))
                                (deduct-cost! w (sc2-tech-node-min-cost nd) (sc2-tech-node-gas-cost nd)))
                       (set-canary-unit-type! u cocoon-sym)
                       (set-canary-unit-morph-sym! u msym)
                       (set-canary-unit-morph-rem-frames! u (sc2-tech-node-build-frames nd))
                       (set-canary-unit-morph-tot-frames! u (sc2-tech-node-build-frames nd))
                       (set-canary-unit-order-ab-id! u ab-id)
                       (when (eq? msym 'brood-lord)
                         (hash-update! (canary-world-script-state w) 'brood-lord-1372-morphs add1 0))
                       (when (and (eq? msym 'overseer)
                                  (hash-ref (canary-world-script-state w) 'w46-watch-overseer-ttl #f))
                         (hash-update! (canary-world-script-state w) 'w46-overseer-1448-morphs add1 0))
                       (when (and (eq? msym 'overseer)
                                  (hash-ref (canary-world-script-state w) 'w48-watch-zvp-air-harass #f))
                         (hash-update! (canary-world-script-state w) 'w48-s36-zvp-overseer-morphs add1 0))
                       (when (and (memq msym '(ravager lurker brood-lord))
                                  (hash-ref (canary-world-script-state w) 'w49-watch-pf-no-wr-and-comp #f))
                         (hash-update! (canary-world-script-state w) 'w49-s37-pf-counter-orders add1 0))
                       (when (eq? msym 'baneling)
                         (define sst-bm (canary-world-script-state w))
                         (when (hash-ref sst-bm 'w49-watch-pf-no-wr-and-comp #f)
                           (hash-update! sst-bm 'w49-s37-pf-bane-violations add1 0))
                         (when (hash-ref sst-bm 'w51-watch-z-tank-bane #f)
                           (hash-update! sst-bm 'w51-s42-bane-morphs add1 0))
                         (when (and (hash-ref sst-bm 'w41-watch-150g-deadlock #f)
                                    (= (hash-ref sst-bm 'w41-ultralisk-1348-queued 0) 0)
                                    (< (canary-world-gas w) 200))
                           (hash-update! sst-bm 'w41-hive-sub200g-gas-flush-violations add1 0))
                         (set-canary-world-banelings-morphed!
                          w (add1 (canary-world-banelings-morphed w)))))))]))]

        ;; 8. Unit Training (Larva + TownHalls + Barracks/Factory/Starport + Gateway/Robo/Stargate)
        [(hash-ref TRAIN-SYM-BY-ID ab-id #f)
         => (lambda (tsym)
              (define nd (lookup-sc2-tech-node tsym))
              (when (and nd (andmap (lambda (pr) (ally-has-prereq? w pr)) (sc2-tech-node-prereqs nd)))
                (for ([t (in-list tags)])
                  (define-values (su sc) (recompute-ally-supply w))
                  (when (<= (+ su (sc2-tech-node-supply-cost nd)) sc)
                    (cond
                      [(eq? (sc2-tech-node-producer-slot nd) 'larva)
                       (define lu (hash-ref unit-by-tag t #f))
                       (when (and lu (eq? (canary-unit-type lu) 'larva)
                                  (deduct-cost! w (sc2-tech-node-min-cost nd) (sc2-tech-node-gas-cost nd)))
                         (define sst-lt (canary-world-script-state w))
                         (when (and (eq? tsym 'zergling)
                                    (hash-ref sst-lt 'w42-watch-2miner-zergling #f))
                           (hash-update! sst-lt 'w42-wr-zerglings-1343-queued add1 0))
                         (when (and (eq? tsym 'zergling)
                                    (hash-ref sst-lt 'w44-watch-splash-headroom #f))
                           (hash-update! sst-lt 'w44-splash-zergling-1343-flushes add1 0))
                         (when (and (eq? tsym 'corruptor)
                                    (hash-ref sst-lt 'w48-watch-zvp-air-harass #f))
                           (hash-update! sst-lt 'w48-s36-zvp-corruptor-violations add1 0))
                         (when (and (eq? tsym 'zergling)
                                    (hash-ref sst-lt 'w48-watch-zvp-cannon-wall #f))
                           (hash-update! sst-lt 'w48-s36-zvp-late-ling-violations add1 0))
                         (when (and (memq tsym '(roach hydralisk))
                                    (hash-ref sst-lt 'w49-watch-pf-no-wr-and-comp #f))
                           (hash-update! sst-lt 'w49-s37-pf-counter-orders add1 0))
                         (when (and (eq? tsym 'drone)
                                    (hash-ref sst-lt 'w50-watch-zerg-unpressured #f))
                           (hash-update! sst-lt 'w50-s39-z-drones-queued add1 0))
                         (when (eq? tsym 'ultralisk)
                           (hash-update! sst-lt 'w41-ultralisk-1348-queued add1 0))
                         (when (and (hash-ref sst-lt 'w41-watch-150g-deadlock #f)
                                    (= (hash-ref sst-lt 'w41-ultralisk-1348-queued 0) 0)
                                    (memq tsym '(roach hydralisk corruptor mutalisk))
                                    (< (canary-world-gas w) 200))
                           (hash-update! sst-lt 'w41-hive-sub200g-gas-flush-violations add1 0))
                         (set-canary-unit-type! lu 'egg)
                         (set-canary-unit-morph-sym! lu tsym)
                         (set-canary-unit-morph-rem-frames! lu (sc2-tech-node-build-frames nd))
                         (set-canary-unit-morph-tot-frames! lu (sc2-tech-node-build-frames nd))
                         (set-canary-unit-order-ab-id! lu ab-id)
                         (set-add! (canary-world-non-combat-tags-seen w) t))]
                      [else
                       (define pb (hash-ref bldg-by-tag t #f))
                       (when (and pb (>= (canary-bldg-build-progress pb) 1.0) (not (canary-bldg-flying? pb)))
                         (define ak (canary-bldg-addon-kind pb))
                         (define need-tl?
                           (memq tsym '(marauder ghost siege-tank cyclone thor banshee raven battlecruiser)))
                         (define max-q (if (and (eq? ak 'reactor) (not need-tl?)) 2 1))
                         (define powered?
                           (if (and (eq? (canary-world-race w) 'Protoss)
                                    (protoss-bldg-needs-power? (canary-bldg-type pb)))
                               (point-has-ally-pylon-power? w (canary-bldg-x pb) (canary-bldg-y pb))
                               #t))
                         (define pre-gas (canary-world-gas w))
                         (when (and powered?
                                    (or (not need-tl?) (eq? ak 'techlab))
                                    (< (length (canary-bldg-orders pb)) max-q)
                                    (deduct-cost! w (sc2-tech-node-min-cost nd) (sc2-tech-node-gas-cost nd)))
                           (when (and (eq? tsym 'immortal) (>= pre-gas 450))
                             (hash-update! (canary-world-script-state w) 'robo-gt450g-immortal-orders add1 0))
                           (when (hash-ref (canary-world-script-state w) 'w45-watch-bc-tl-swap #f)
                             (when (and (eq? (canary-bldg-type pb) 'starport) (eq? ak 'techlab)
                                        (memq tsym '(viking viking-fighter)))
                               (hash-update! (canary-world-script-state w) 'w45-bc-tl-viking-starve-violations add1 0))
                             (when (eq? tsym 'battlecruiser)
                               (hash-update! (canary-world-script-state w) 'w45-bc-trained-cmds add1 0)))
                           (when (and (hash-ref (canary-world-script-state w) 'w46-watch-proxy-sg-aa #f)
                                      (memq tsym '(cyclone widow-mine marine)))
                             (hash-update! (canary-world-script-state w) 'w46-proxy-sg-mobile-aa-trained add1 0))
                           (when (hash-ref (canary-world-script-state w) 'w46-watch-anti-tempest-comp #f)
                             (when (memq tsym '(void-ray stalker))
                               (hash-update! (canary-world-script-state w) 'w46-anti-tempest-vr-or-stalker-trained add1 0))
                             (when (eq? tsym 'carrier)
                               (hash-update! (canary-world-script-state w) 'w46-anti-tempest-carrier-trained add1 0)))
                           (when (hash-ref (canary-world-script-state w) 'w47-watch-terran-viking-parity #f)
                             (when (memq tsym '(viking viking-fighter))
                               (hash-update! (canary-world-script-state w) 'w47-parity-viking-violations add1 0))
                             (when (memq tsym '(marauder siege-tank))
                               (hash-update! (canary-world-script-state w) 'w47-parity-gnd-funded-cmds add1 0)))
                           (when (hash-ref (canary-world-script-state w) 'w47-watch-pvp-sentry-oracle #f)
                             (when (eq? tsym 'sentry)
                               (hash-update! (canary-world-script-state w) 'w47-pvp-extra-sentry-violations add1 0))
                             (when (eq? tsym 'oracle)
                               (hash-update! (canary-world-script-state w) 'w47-pvp-extra-oracle-violations add1 0))
                             (when (memq tsym '(stalker immortal))
                               (hash-update! (canary-world-script-state w) 'w47-pvp-dps-trained-cmds add1 0)))
                           (when (and (hash-ref (canary-world-script-state w) 'w48-watch-tvt-air-3cc #f)
                                      (memq tsym '(viking viking-fighter)))
                             (hash-update! (canary-world-script-state w) 'w48-s36-tvt-viking-cmds add1 0))
                           (when (and (hash-ref (canary-world-script-state w) 'w49-watch-ghost-no-deadlock #f)
                                      (memq tsym '(marine marauder siege-tank viking viking-fighter medivac)))
                             (hash-update! (canary-world-script-state w) 'w49-s38-ghost-bank-spend-cmds add1 0))
                           (when (and (hash-ref (canary-world-script-state w) 'w49-watch-pvp-robobay #f)
                                      (memq tsym '(colossus disruptor)))
                             (hash-update! (canary-world-script-state w) 'w49-s38-pvp-splash-unit-cmds add1 0))
                           (when (and (hash-ref (canary-world-script-state w) 'w50-watch-worker-sat #f)
                                      (memq tsym '(scv probe)))
                             (hash-update! (canary-world-script-state w) 'w50-s39-pt-workers-queued add1 0))
                           (when (and (hash-ref (canary-world-script-state w) 'w50-watch-4b-terran-scale #f)
                                      (eq? tsym 'medivac))
                             (hash-update! (canary-world-script-state w) 'w50-s40-excess-medivac-violations add1 0))
                           (when (hash-ref (canary-world-script-state w) 'w51-watch-robo-waste #f)
                             (when (eq? tsym 'warp-prism)
                               (hash-update! (canary-world-script-state w) 'w51-s42-excess-prism-violations add1 0))
                             (when (eq? tsym 'observer)
                               (hash-update! (canary-world-script-state w) 'w51-s42-excess-observer-violations add1 0))
                             (when (memq tsym '(immortal colossus disruptor))
                               (hash-update! (canary-world-script-state w) 'w51-s42-robo-combat-cmds add1 0)))
                           (set-canary-bldg-orders!
                            pb (append (canary-bldg-orders pb)
                                       (list (canary-order ab-id tsym 'train 0 0.0 0.0 0
                                                           (sc2-tech-node-build-frames nd)))))))])))))]

        ;; 9. Research Upgrades
        [(hash-ref RESEARCH-SYM-BY-ID ab-id #f)
         => (lambda (rsym)
              (define nd (lookup-sc2-tech-node rsym))
              (define prev-tier-ok?
                (case rsym
                  [(zerg-melee-weapons-2) (memq 'zerg-melee-weapons-1 (canary-world-researched-upgrades w))]
                  [(zerg-melee-weapons-3) (memq 'zerg-melee-weapons-2 (canary-world-researched-upgrades w))]
                  [(zerg-missile-weapons-2) (memq 'zerg-missile-weapons-1 (canary-world-researched-upgrades w))]
                  [(zerg-missile-weapons-3) (memq 'zerg-missile-weapons-2 (canary-world-researched-upgrades w))]
                  [(zerg-ground-armor-2) (memq 'zerg-ground-armor-1 (canary-world-researched-upgrades w))]
                  [(zerg-ground-armor-3) (memq 'zerg-ground-armor-2 (canary-world-researched-upgrades w))]
                  [(zerg-flyer-weapons-2) (memq 'zerg-flyer-weapons-1 (canary-world-researched-upgrades w))]
                  [(zerg-flyer-weapons-3) (memq 'zerg-flyer-weapons-2 (canary-world-researched-upgrades w))]
                  [(zerg-flyer-armor-2) (memq 'zerg-flyer-armor-1 (canary-world-researched-upgrades w))]
                  [(zerg-flyer-armor-3) (memq 'zerg-flyer-armor-2 (canary-world-researched-upgrades w))]
                  [(terran-infantry-weapons-2) (memq 'terran-infantry-weapons-1 (canary-world-researched-upgrades w))]
                  [(terran-infantry-weapons-3) (memq 'terran-infantry-weapons-2 (canary-world-researched-upgrades w))]
                  [(terran-infantry-armor-2) (memq 'terran-infantry-armor-1 (canary-world-researched-upgrades w))]
                  [(terran-infantry-armor-3) (memq 'terran-infantry-armor-2 (canary-world-researched-upgrades w))]
                  [(terran-vehicle-weapons-2) (memq 'terran-vehicle-weapons-1 (canary-world-researched-upgrades w))]
                  [(terran-vehicle-weapons-3) (memq 'terran-vehicle-weapons-2 (canary-world-researched-upgrades w))]
                  [(terran-ship-weapons-2) (memq 'terran-ship-weapons-1 (canary-world-researched-upgrades w))]
                  [(terran-ship-weapons-3) (memq 'terran-ship-weapons-2 (canary-world-researched-upgrades w))]
                  [(terran-vehicle-and-ship-plating-2) (memq 'terran-vehicle-and-ship-plating-1 (canary-world-researched-upgrades w))]
                  [(terran-vehicle-and-ship-plating-3) (memq 'terran-vehicle-and-ship-plating-2 (canary-world-researched-upgrades w))]
                  [(protoss-ground-weapons-2) (memq 'protoss-ground-weapons-1 (canary-world-researched-upgrades w))]
                  [(protoss-ground-weapons-3) (memq 'protoss-ground-weapons-2 (canary-world-researched-upgrades w))]
                  [(protoss-ground-armor-2) (memq 'protoss-ground-armor-1 (canary-world-researched-upgrades w))]
                  [(protoss-ground-armor-3) (memq 'protoss-ground-armor-2 (canary-world-researched-upgrades w))]
                  [(protoss-shields-2) (memq 'protoss-shields-1 (canary-world-researched-upgrades w))]
                  [(protoss-shields-3) (memq 'protoss-shields-2 (canary-world-researched-upgrades w))]
                  [(protoss-air-weapons-2) (memq 'protoss-air-weapons-1 (canary-world-researched-upgrades w))]
                  [(protoss-air-weapons-3) (memq 'protoss-air-weapons-2 (canary-world-researched-upgrades w))]
                  [(protoss-air-armor-2) (memq 'protoss-air-armor-1 (canary-world-researched-upgrades w))]
                  [(protoss-air-armor-3) (memq 'protoss-air-armor-2 (canary-world-researched-upgrades w))]
                  [else #t]))
              (define already-researching?
                (for/or ([b (in-list (canary-world-buildings w))]
                         #:when (= (canary-bldg-owner b) 1))
                  (ormap (lambda (o)
                           (and (eq? (canary-order-kind o) 'research)
                                (eq? (canary-order-sym o) rsym)))
                         (canary-bldg-orders b))))
              (when (and nd prev-tier-ok?
                         (not already-researching?)
                         (not (memq rsym (canary-world-researched-upgrades w)))
                         (andmap (lambda (pr) (ally-has-prereq? w pr)) (sc2-tech-node-prereqs nd)))
                (define want-slot (sc2-tech-node-producer-slot nd))
                (define (bldg-matches-research-slot? b)
                  (define bt (canary-bldg-type b))
                  (case want-slot
                    [(barracks-techlab barracks-techlab-research) (eq? bt 'barracks-techlab)]
                    [(factory-techlab factory-techlab-research) (eq? bt 'factory-techlab)]
                    [(starport-techlab starport-techlab-research) (eq? bt 'starport-techlab)]
                    [(lair) (memq bt '(lair hive))]
                    [(spire) (memq bt '(spire greater-spire))]
                    [else (eq? bt want-slot)]))
                (define b0
                  (for/or ([t (in-list tags)])
                    (define b (hash-ref bldg-by-tag t #f))
                    (and b
                         (>= (canary-bldg-build-progress b) 1.0)
                         (null? (canary-bldg-orders b))
                         (bldg-matches-research-slot? b)
                         b)))
                (when (and b0
                           (deduct-cost! w (sc2-tech-node-min-cost nd) (sc2-tech-node-gas-cost nd)))
                  (when (and (hash-ref (canary-world-script-state w) 'w50-watch-pvp-robo-before-ht #f)
                             (memq rsym '(blink charge)))
                    (hash-update! (canary-world-script-state w) 'w50-s40-pvp-robo-or-upg-cmds add1 0))
                  (when (hash-ref (canary-world-script-state w) 'w51-watch-wep1-first #f)
                    (define sst-w1 (canary-world-script-state w))
                    (cond
                      [(memq rsym '(protoss-ground-weapons-1 zerg-missile-weapons-1 zerg-melee-weapons-1
                                    terran-infantry-weapons-1 terran-vehicle-weapons-1))
                       (when (= (hash-ref sst-w1 'w51-s41-arm1-started-count 0) 0)
                         (hash-set! sst-w1 'w51-s41-wep1-first? #t))
                       (hash-update! sst-w1 'w51-s41-wep1-started-count add1 0)]
                      [(memq rsym '(protoss-ground-armor-1 zerg-ground-armor-1
                                    terran-infantry-armor-1 terran-vehicle-and-ship-plating-1))
                       (hash-update! sst-w1 'w51-s41-arm1-started-count add1 0)
                       (unless (hash-ref sst-w1 'w51-s41-wep1-first? #f)
                         (hash-update! sst-w1 'w51-s41-arm1-before-wep1-violations add1 0))]))
                  (set-canary-bldg-orders!
                   b0 (list (canary-order ab-id rsym 'research 0 0.0 0.0 0
                                          (sc2-tech-node-build-frames nd)))))))]

        ;; 10. Macro & Tactical Abilities (MULE 171, Scan 399, Chrono 3755, Inject 251,
        ;;     Creep Tumor 3691/1694/1733, Siege 388/390, Lurker Burrow 2108/2110,
        ;;     Liberator 2558/2560, Prism 1528/1530, Depot 556/558, Stim 3675/380/253,
        ;;     Blink 3687/1442, PsiStorm 1036, Bunker Load 407/3668, Lift/Land 3679/3678)
        [(= ab-id 171) ;; CALLDOWN_MULE
         (define sst-ml (canary-world-script-state w))
         (for ([t (in-list tags)])
           (define oc (hash-ref bldg-by-tag t #f))
           (when (and oc (eq? (canary-bldg-type oc) 'orbital-command)
                      (>= (canary-bldg-energy oc) 50.0) (> ttag 0))
             (when (hash-ref sst-ml 'watch-46-39-block #f)
               (hash-update! sst-ml 'mule-during-46-39-casts add1 0)
               (when (= (hash-ref sst-ml 'supply-drop-255-casts 0) 0)
                 (hash-update! sst-ml 'mule-before-supply-drop-violations add1 0)))
             (when (hash-ref sst-ml 'w50-watch-mule-first #f)
               (hash-update! sst-ml 'w50-s39-mule-171-casts add1 0))
             (set-canary-bldg-energy! oc (- (canary-bldg-energy oc) 50.0))
             (set-canary-world-mule-timers!
              w (cons (cons ttag 64.0) (canary-world-mule-timers w)))))]

        [(= ab-id 255) ;; CALLDOWN_EXTRA_SUPPLIES
         (define sst-sd (canary-world-script-state w))
         (define dep (hash-ref bldg-by-tag ttag #f))
         (define dropped (hash-ref sst-sd 'supply-dropped-depot-tags '()))
         (for ([t (in-list tags)])
           (define oc (hash-ref bldg-by-tag t #f))
           (when (and oc dep
                      (eq? (canary-bldg-type oc) 'orbital-command)
                      (>= (canary-bldg-energy oc) 50.0)
                      (memq (canary-bldg-type dep) '(supply-depot supply-depot-lowered))
                      (>= (canary-bldg-build-progress dep) 1.0)
                      (not (memv ttag dropped)))
             (set-canary-bldg-energy! oc (- (canary-bldg-energy oc) 50.0))
             (set! dropped (cons ttag dropped))
             (hash-set! sst-sd 'supply-dropped-depot-tags dropped)
             (hash-update! sst-sd 'supply-drop-255-casts add1 0)
             (when (= (hash-ref sst-sd 'mule-during-46-39-casts 0) 0)
               (hash-set! sst-sd 'supply-drop-ahead-of-mule #t))))]

        [(= ab-id 399) ;; SCANNER_SWEEP
         (define oc (and (pair? tags) (hash-ref bldg-by-tag (car tags) #f)))
         (when (and oc (eq? (canary-bldg-type oc) 'orbital-command) (>= (canary-bldg-energy oc) 50.0))
           (set-canary-bldg-energy! oc (- (canary-bldg-energy oc) 50.0))
           (define sst-sc (canary-world-script-state w))
           (when (for/or ([au (in-list (canary-world-units w))])
                   (and (= (canary-unit-owner au) 1) (> (canary-unit-hp au) 0.0)
                        (eq? (canary-unit-type au) 'raven)))
             (hash-update! sst-sc 'prepush-scan-399-with-raven add1 0))
           (for ([eff (in-list (canary-world-effects w))]
                 #:when (and (> (canary-effect-rem-sec eff) 0.0)
                             (eq? (canary-effect-type eff) 'nuke-dot)))
             (define nx0 (canary-effect-x eff))
             (define ny0 (canary-effect-y eff))
             (when (and (<= 2.5 (dist2d tx ty nx0 ny0) 11.5)
                        (> (+ (- tx nx0) (- ty ny0)) 2.0))
               (hash-update! sst-sc 'w41-nuke-ghost-cancel-scans-399 add1 0)))
           (when (and (hash-ref sst-sc 'w42-watch-uphill-fog-scan #f)
                      (for/or ([eb (in-list (canary-world-buildings w))])
                        (and (= (canary-bldg-owner eb) 2) (> (canary-bldg-hp eb) 0.0)
                             (>= (canary-bldg-z eb) 11.5)
                             (<= (dist2d tx ty (canary-bldg-x eb) (canary-bldg-y eb)) 13.0))))
             (hash-update! sst-sc 'w42-uphill-fog-scans-399 add1 0))
           (when (hash-ref sst-sc 'w50-watch-mule-first #f)
             (hash-update! sst-sc 'w50-s39-spec-scan-399-violations add1 0))
           (set-canary-world-effects!
            w (cons (canary-effect 'scanner-sweep 1 tx ty 13.0 0.0 12.3)
                    (canary-world-effects w))))]

        [(= ab-id 3755) ;; CHRONO_BOOST
         (define nx (and (pair? tags) (hash-ref bldg-by-tag (car tags) #f)))
         (define tgt (hash-ref bldg-by-tag ttag #f))
         (when (and nx tgt (eq? (canary-bldg-type nx) 'nexus) (>= (canary-bldg-energy nx) 50.0))
           (set-canary-bldg-energy! nx (- (canary-bldg-energy nx) 50.0))
           (set-canary-bldg-chrono-rem-sec! tgt 20.0)
           (define sst-cb (canary-world-script-state w))
           (define last-4126-f (hash-ref sst-cb 'last-4126-wire-frame -9999))
           (when (and (>= last-4126-f 0)
                      (< (- (canary-world-frame w) last-4126-f) 1344))
             (hash-update! sst-cb 'chrono-3755-during-4126-cd add1 0)))]

        [(= ab-id 251) ;; INJECT_LARVA
         (define q (and (pair? tags) (hash-ref unit-by-tag (car tags) #f)))
         (define h (hash-ref bldg-by-tag ttag #f))
         (when (and q h (eq? (canary-unit-type q) 'queen) (>= (canary-unit-energy q) 25.0)
                    (memq (canary-bldg-type h) '(hatchery lair hive))
                    (or (<= (canary-bldg-inject-rem-sec h) 0.0)
                        (and (fairplay-unit-cmd-queue? cmd)
                             (<= (canary-bldg-inject-rem-sec h) 58.0))))
           (define sst-ij (canary-world-script-state w))
           (define already-inj? (> (canary-bldg-inject-rem-sec h) 0.0))
           (when (hash-ref sst-ij 'w50-watch-zerg-inject-prio #f)
             (hash-update! sst-ij 'w50-s39-inject-251-casts add1 0)
             (when (or already-inj? (fairplay-unit-cmd-queue? cmd))
               (hash-update! sst-ij 'w50-s39-stacked-inject-251-casts add1 0)))
           (set-canary-unit-energy! q (- (canary-unit-energy q) 25.0))
           (set-canary-bldg-inject-rem-sec! h (+ (max 0.0 (canary-bldg-inject-rem-sec h)) 29.0)))]

        [(memv ab-id '(3691 1694)) ;; QUEEN SPAWN CREEP TUMOR
         (define q (and (pair? tags) (hash-ref unit-by-tag (car tags) #f)))
         (when (and q (eq? (canary-unit-type q) 'queen) (>= (canary-unit-energy q) 25.0))
           (cond
             [(and (world-buildable-at? w tx ty) (world-crept-at? w tx ty))
              (set-canary-unit-energy! q (- (canary-unit-energy q) 25.0))
              (set-canary-world-queen-tumors-spawned!
               w (add1 (canary-world-queen-tumors-spawned w)))
              (spawn-bldg! w 1 'creep-tumor-queen tx ty #:ready? #f #:build-frames 80)]
             [else (push-action-error! w (canary-unit-tag q) 47)]))]

        [(memv ab-id '(1733 3692)) ;; CREEP TUMOR SPREAD
         (define sst-ct (canary-world-script-state w))
         (for ([t (in-list tags)])
           (define tb (hash-ref bldg-by-tag t #f))
           (when (and tb (eq? (canary-bldg-type tb) 'creep-tumor-burrowed)
                      (not (canary-bldg-tumor-used? tb))
                      (<= (canary-bldg-tumor-cd-sec tb) 0.0))
             (cond
               [(and (= t (hash-ref sst-ct 'inject-1733-reject-tag -1))
                     (not (hash-ref sst-ct 'injected-1733-reject-done? #f)))
                ;; Simulate silent SC2 placement drop on 1st attempt (#5180696 repro)
                (hash-set! sst-ct 'injected-1733-reject-done? #t)
                (hash-set! sst-ct 'rejected-tumor-first-frame (canary-world-frame w))
                (hash-set! sst-ct 'rejected-tumor-first-xy (cons tx ty))]
               [(and (<= (dist2d (canary-bldg-x tb) (canary-bldg-y tb) tx ty) 10.5)
                     (world-buildable-at? w tx ty)
                     (world-crept-at? w tx ty))
                (when (and (= t (hash-ref sst-ct 'inject-1733-reject-tag -1))
                           (hash-ref sst-ct 'injected-1733-reject-done? #f))
                  (hash-set! sst-ct 'rejected-tumor-retry-dt
                             (- (canary-world-frame w) (hash-ref sst-ct 'rejected-tumor-first-frame 0)))
                  (hash-update! sst-ct 'rejected-tumor-clean-retries add1 0))
                (set-canary-bldg-tumor-used?! tb #t)
                (set-canary-world-child-tumors-spread!
                 w (add1 (canary-world-child-tumors-spread w)))
                (spawn-bldg! w 1 'creep-tumor tx ty #:ready? #f #:build-frames 80)]
               [else (push-action-error! w t 47)])))]

        [(memv ab-id '(388 390 2108 2110 2095 2097 2558 2560 1528 1530 403 405 1998 1978 2362 2364))
         (define sst-md (canary-world-script-state w))
         (for ([t (in-list tags)])
           (define u (hash-ref unit-by-tag t #f))
           (when u
             (define off-vp?
               (or (not (canary-in-viewport-24x16? pre-cam-x pre-cam-y
                                                   (canary-unit-x u) (canary-unit-y u)))
                   (not (canary-in-viewport-24x16? (canary-world-cam-x w) (canary-world-cam-y w)
                                                   (canary-unit-x u) (canary-unit-y u)))))
             (case ab-id
               [(388)
                (when (eq? (canary-unit-type u) 'siege-tank)
                  (define nd-e
                    (for/fold ([md 999.0]) ([eu (in-list (canary-world-units w))]
                                            #:when (and (= (canary-unit-owner eu) 2) (> (canary-unit-hp eu) 0.0)
                                                        (not (vector-ref (lookup-unit-stats (canary-unit-type eu)) 9))))
                      (min md (dist2d (canary-unit-x u) (canary-unit-y u)
                                      (canary-unit-x eu) (canary-unit-y eu)))))
                  (when (<= 10.2 nd-e 16.8)
                    (hash-update! sst-md 'tank-leapfrog-resiege-ge13t add1 0))
                  (when (and (hash-ref sst-md 'w50-watch-tvt-presiege #f) (<= 12.0 nd-e 17.5))
                    (hash-update! sst-md 'w50-s40-tvt-presiege-388-casts add1 0))
                  (when off-vp?
                    (hash-update! sst-md 'w45-offscreen-tank-388-sieges add1 0))
                  (set-canary-unit-type! u 'siege-tank-sieged))]
               [(390)
                (when (eq? (canary-unit-type u) 'siege-tank-sieged)
                  (define tot-tks
                    (count (lambda (au) (and (= (canary-unit-owner au) 1) (> (canary-unit-hp au) 0.0)
                                             (memq (canary-unit-type au) '(siege-tank siege-tank-sieged))))
                           (canary-world-units w)))
                  (define nd-e
                    (for/fold ([md 999.0]) ([eu (in-list (canary-world-units w))]
                                            #:when (and (= (canary-unit-owner eu) 2) (> (canary-unit-hp eu) 0.0)
                                                        (not (vector-ref (lookup-unit-stats (canary-unit-type eu)) 9))))
                      (min md (dist2d (canary-unit-x u) (canary-unit-y u)
                                      (canary-unit-x eu) (canary-unit-y eu)))))
                  (when (and (>= tot-tks 4) (<= 14.0 nd-e 25.5))
                    (define frac (/ (exact->inexact (length tags)) (exact->inexact tot-tks)))
                    (hash-update! sst-md 'tank-leapfrog-unsiege-events add1 0)
                    (when (> frac (hash-ref sst-md 'tank-leapfrog-max-unsiege-frac-at-20t 0.0))
                      (hash-set! sst-md 'tank-leapfrog-max-unsiege-frac-at-20t frac)))
                  (when off-vp?
                    (hash-update! sst-md 'offscreen-tank-390-unroots add1 0))
                  (when (for/or ([eff (in-list (canary-world-effects w))])
                          (and (> (canary-effect-rem-sec eff) 0.0)
                               (eq? (canary-effect-type eff) 'nuke-dot)
                               (<= (dist2d (canary-unit-x u) (canary-unit-y u)
                                           (canary-effect-x eff) (canary-effect-y eff))
                                   12.0)))
                    (hash-update! sst-md 'w41-nuke-tank-390-exits add1 0))
                  (when (hash-ref sst-md 'w42-watch-blind-cliff-tank-unsiege #f)
                    (hash-update! sst-md 'w42-blind-cliff-tank-390-unsieges add1 0))
                  (when (hash-ref sst-md 'w43-watch-tank-melee-unsiege #f)
                    (hash-update! sst-md 'w43-tank-melee-overrun-390 add1 0))
                  (when (hash-ref sst-md 'w43-watch-tank-18t-commit #f)
                    (hash-update! sst-md 'w43-tank-18t-commit-leapfrog-390 add1 0))
                  (when (hash-ref sst-md 'w46-watch-tank-403f-dwell #f)
                    (hash-update! sst-md 'w46-tank-premature-390-violations add1 0))
                  (when (hash-ref sst-md 'w50-watch-tvt-presiege #f)
                    (hash-update! sst-md 'w50-s40-tvt-churn-390-casts add1 0))
                  (set-canary-unit-type! u 'siege-tank))]
               [(2108) (when (eq? (canary-unit-type u) 'lurker)
                         (set-canary-unit-type! u 'lurker-burrowed)
                         (when off-vp?
                           (hash-update! sst-md 'offscreen-cg-lurker-burrows add1 0)))]
               [(2110) (when (eq? (canary-unit-type u) 'lurker-burrowed)
                         (set-canary-unit-type! u 'lurker)
                         (when off-vp?
                           (hash-update! sst-md 'offscreen-lurker-2110-unroots add1 0)))]
               [(2362) (when (eq? (canary-unit-type u) 'thor)
                         (set-canary-unit-type! u 'thor-ap)
                         (hash-update! sst-md 'thor-ap-2362-morphs add1 0)
                         (when off-vp?
                           (hash-update! sst-md 'offscreen-thor-ap-2362-morphs add1 0)))]
               [(2364) (when (eq? (canary-unit-type u) 'thor-ap) (set-canary-unit-type! u 'thor))]
               [(2095) (when (eq? (canary-unit-type u) 'widow-mine)
                         (set-canary-unit-type! u 'widow-mine-burrowed)
                         (when off-vp?
                           (hash-update! sst-md 'w45-offscreen-mine-2095-burrows add1 0)))]
               [(2097) (when (eq? (canary-unit-type u) 'widow-mine-burrowed)
                         (set-canary-unit-type! u 'widow-mine)
                         (when off-vp?
                           (hash-update! sst-md 'offscreen-mine-2097-unroots add1 0)))]
               [(2558) (when (eq? (canary-unit-type u) 'liberator) (set-canary-unit-type! u 'liberator-ag))]
               [(2560) (when (eq? (canary-unit-type u) 'liberator-ag)
                         (set-canary-unit-type! u 'liberator)
                         (when off-vp?
                           (hash-update! sst-md 'offscreen-lib-2560-unroots add1 0)))]
               [(1528)
                (when (eq? (canary-unit-type u) 'warp-prism)
                  (set-canary-unit-type! u 'warp-prism-phasing)
                  (hash-update! sst-md 'warp-prism-1528-phases add1 0)
                  (define teng-p (rt-tactics-engine-state (canary-world-runtime w)))
                  (when (tactics-engine-state? teng-p)
                    (define sreg-p (tactics-engine-state-registry teng-p))
                    (when (eq? (squad-registry-owner-of sreg-p t) 'main-army)
                      (define ma-us
                        (filter (lambda (au)
                                  (and (= (canary-unit-owner au) 1) (> (canary-unit-hp au) 0.0)
                                       (not (= (canary-unit-tag au) t))
                                       (not (memq (canary-unit-type au) '(warp-prism warp-prism-phasing)))
                                       (eq? (squad-registry-owner-of sreg-p (canary-unit-tag au)) 'main-army)))
                                (canary-world-units w)))
                      (when (pair? ma-us)
                        (define mn (exact->inexact (length ma-us)))
                        (define mcx (/ (for/fold ([s 0.0]) ([au (in-list ma-us)]) (+ s (canary-unit-x au))) mn))
                        (define mcy (/ (for/fold ([s 0.0]) ([au (in-list ma-us)]) (+ s (canary-unit-y au))) mn))
                        (when (<= 4.5 (dist2d (canary-unit-x u) (canary-unit-y u) mcx mcy) 9.5)
                          (hash-update! sst-md 'escort-prism-1528-phased-5to9t add1 0))))))]
               [(1530)
                (when (eq? (canary-unit-type u) 'warp-prism-phasing)
                  (when (for/or ([eff (in-list (canary-world-effects w))])
                          (and (> (canary-effect-rem-sec eff) 0.0)
                               (eq? (canary-effect-type eff) 'nuke-dot)
                               (<= (dist2d (canary-unit-x u) (canary-unit-y u)
                                           (canary-effect-x eff) (canary-effect-y eff))
                                   12.0)))
                    (hash-update! sst-md 'w41-nuke-prism-1530-exits add1 0))
                  (set-canary-unit-type! u 'warp-prism))]
               [(403)  (when (memq (canary-unit-type u) '(viking viking-fighter)) (set-canary-unit-type! u 'viking-assault))]
               [(405)  (when (eq? (canary-unit-type u) 'viking-assault) (set-canary-unit-type! u 'viking-fighter))]
               [(1998) (when (and (eq? (canary-unit-type u) 'hellion) (ally-has-prereq? w 'armory))
                         (set-canary-unit-type! u 'hellbat)
                         (set-canary-unit-max-hp! u 135.0))]
               [(1978) (when (eq? (canary-unit-type u) 'hellbat)
                         (set-canary-unit-type! u 'hellion)
                         (set-canary-unit-max-hp! u 90.0)
                         (set-canary-unit-hp! u (min 90.0 (canary-unit-hp u))))])))]

        [(memv ab-id '(556 558))
         (for ([t (in-list tags)])
           (define b (hash-ref bldg-by-tag t #f))
           (when (and b (memq (canary-bldg-type b) '(supply-depot supply-depot-lowered)))
             (set-canary-bldg-lowered?! b (= ab-id 556))
             (set-canary-bldg-type! b (if (= ab-id 556) 'supply-depot-lowered 'supply-depot))))]

        [(memv ab-id '(3675 380 253)) ;; STIMPACK
         (when (memq 'stimpack (canary-world-researched-upgrades w))
           (for ([t (in-list tags)])
             (define u (hash-ref unit-by-tag t #f))
             (when (and u (memq (canary-unit-type u) '(marine marauder))
                        (<= (canary-unit-stim-rem-sec u) 1.0)
                        (> (canary-unit-hp u) 15.0))
               (define cost (if (eq? (canary-unit-type u) 'marauder) 20.0 10.0))
               (set-canary-unit-hp! u (max 1.0 (- (canary-unit-hp u) cost)))
               (set-canary-unit-stim-rem-sec! u 11.0))))]

        [(memv ab-id '(3687 1442)) ;; BLINK
         (when (memq 'blink (canary-world-researched-upgrades w))
           (for ([t (in-list tags)])
             (define u (hash-ref unit-by-tag t #f))
             (when (and u (eq? (canary-unit-type u) 'stalker)
                        (<= (canary-unit-blink-cd-sec u) 0.0)
                        (world-pathable-at? w tx ty))
               (define d (dist2d (canary-unit-x u) (canary-unit-y u) tx ty))
               (define step (min 8.0 d))
               (when (> d 0.1)
                 (set-canary-unit-x! u (+ (canary-unit-x u) (* step (/ (- tx (canary-unit-x u)) d))))
                 (set-canary-unit-y! u (+ (canary-unit-y u) (* step (/ (- ty (canary-unit-y u)) d))))
                 (set-canary-unit-z! u (world-z-at w (canary-unit-x u) (canary-unit-y u)))
                 (set-canary-unit-blink-cd-sec! u 7.0)))))]

        [(= ab-id 1036) ;; PSI_STORM
         (when (memq 'psi-storm (canary-world-researched-upgrades w))
           (define ht (and (pair? tags) (hash-ref unit-by-tag (car tags) #f)))
           (when (and ht (eq? (canary-unit-type ht) 'high-templar) (>= (canary-unit-energy ht) 75.0))
             (set-canary-unit-energy! ht (- (canary-unit-energy ht) 75.0))
             (hash-update! (canary-world-script-state w) 'psi-storm-1036-casts add1 0)
             (when (hash-ref (canary-world-script-state w) 'w51-watch-sentry-ht #f)
               (hash-update! (canary-world-script-state w) 'w51-s42-ht-storm-casts add1 0))
             (set-canary-world-effects!
              w (cons (canary-effect 'psi-storm 1 tx ty 1.5 28.0 2.86)
                      (canary-world-effects w)))))]

        [(= ab-id 140) ;; FEEDBACK
         (define ht (and (pair? tags) (hash-ref unit-by-tag (car tags) #f)))
         (define eu (and (> ttag 0)
                         (findf (lambda (u0) (and (= (canary-unit-owner u0) 2) (> (canary-unit-hp u0) 0.0) (= (canary-unit-tag u0) ttag)))
                                (canary-world-units w))))
         (when (and ht eu (eq? (canary-unit-type ht) 'high-templar) (>= (canary-unit-energy ht) 50.0))
           (set-canary-unit-energy! ht (- (canary-unit-energy ht) 50.0))
           (define sst-fb (canary-world-script-state w))
           (hash-update! sst-fb 'ht-feedback-140-casts add1 0)
           (when (and (hash-ref sst-fb 'w51-watch-sentry-ht #f)
                      (= (hash-ref sst-fb 'w51-s42-ht-storm-casts 0) 0)
                      (eq? (canary-unit-type eu) 'medivac))
             (hash-update! sst-fb 'w51-s42-ht-fb-or-archon-before-storm add1 0)))]

        [(memv ab-id '(407 3668)) ;; BUNKER / TRANSPORT LOAD
         (define bk (and (pair? tags) (hash-ref bldg-by-tag (car tags) #f)))
         (define tr (and (pair? tags) (hash-ref unit-by-tag (car tags) #f)))
         (define bu (hash-ref unit-by-tag ttag #f))
         (cond
           [(and bk bu (eq? (canary-bldg-type bk) 'bunker)
                 (memq (canary-unit-type bu) '(marine marauder))
                 (< (length (canary-bldg-passengers bk)) 4)
                 (<= (dist2d (canary-bldg-x bk) (canary-bldg-y bk)
                             (canary-unit-x bu) (canary-unit-y bu))
                     14.0))
            (set-canary-unit-in-bunker-tag! bu (canary-bldg-tag bk))
            (set-canary-bldg-passengers! bk (cons ttag (canary-bldg-passengers bk)))]
           [(and tr bu (= ab-id 3668)
                 (memq (canary-unit-type tr) '(warp-prism medivac overlord-transport))
                 (not (vector-ref (lookup-unit-stats (canary-unit-type bu)) 9))
                 (<= (dist2d (canary-unit-x tr) (canary-unit-y tr)
                             (canary-unit-x bu) (canary-unit-y bu))
                     6.5))
            (set-canary-unit-in-bunker-tag! bu (canary-unit-tag tr))])]

        [(memv ab-id '(913 396 1408 3669)) ;; TRANSPORT UNLOAD_ALL_AT
         (define sst-tr (canary-world-script-state w))
         (when (= ab-id 3669)
           (hash-update! sst-tr 'generic-3669-unloads add1 0))
         (when (= ab-id 913)
           (hash-update! sst-tr 'warp-prism-913-unloads add1 0))
         (for ([t (in-list tags)])
           (define tr (hash-ref unit-by-tag t #f))
           (when (and tr (memq (canary-unit-type tr) '(warp-prism warp-prism-phasing medivac overlord-transport)))
             (define ux (if (eq? tk 'point) tx (canary-unit-x tr)))
             (define uy (if (eq? tk 'point) ty (canary-unit-y tr)))
             (for ([pu (in-list (canary-world-units w))]
                   #:when (and (= (canary-unit-owner pu) 1)
                               (> (canary-unit-hp pu) 0.0)
                               (eqv? (canary-unit-in-bunker-tag pu) t)))
               (set-canary-unit-in-bunker-tag! pu #f)
               (set-canary-unit-x! pu ux)
               (set-canary-unit-y! pu uy)
               (set-canary-unit-z! pu (world-z-at w ux uy)))))]

        [(= ab-id 3679) ;; LIFT
         (define sst-lf (canary-world-script-state w))
         (for ([t (in-list tags)])
           (define b (hash-ref bldg-by-tag t #f))
           (when (and b (memq (canary-bldg-type b)
                              '(barracks factory starport command-center orbital-command))
                      (null? (canary-bldg-orders b)))
             (when (and (hash-ref sst-lf 'w44-watch-last-grounded-rax #f)
                        (= t (hash-ref sst-lf 'w44-last-grounded-rax-tag -1)))
               (hash-update! sst-lf 'w44-last-rax-lift-violations add1 0))
             (when (and (eq? (canary-bldg-type b) 'barracks)
                        (> (dist2d (canary-bldg-x b) (canary-bldg-y b) 32.5 32.5) 40.0))
               (hash-update! sst-lf 'stranded-proxy-rax-lifted add1 0))
             (when (and (hash-ref sst-lf 'w45-watch-bc-tl-swap #f)
                        (memq (canary-bldg-type b) '(starport factory barracks)))
               (hash-update! sst-lf 'w45-swap-addon-lift-cmds add1 0))
             (when (and (hash-ref sst-lf 'w46-watch-1oc-float #f)
                        (memq (canary-bldg-type b) '(command-center orbital-command)))
               (hash-update! sst-lf 'w46-1oc-mined-out-lifts add1 0))
             (set-canary-bldg-flying?! b #t)
             (set-canary-bldg-addon-tag! b 0)
             (set-canary-bldg-addon-kind! b #f)))]

        [(= ab-id 3678) ;; LAND
         (define sst-ln (canary-world-script-state w))
         (for ([t (in-list tags)])
           (define b (hash-ref bldg-by-tag t #f))
           (when (and b (canary-bldg-flying? b) (world-buildable-at? w tx ty))
             (define pad-blocked?
               (or (world-crept-at? w tx ty)
                   (for/or ([ob (in-list (canary-world-buildings w))]
                            #:when (and (> (canary-bldg-hp ob) 0.0)
                                        (not (= (canary-bldg-tag ob) t))
                                        (not (canary-bldg-flying? ob))))
                     (< (dist2d tx ty (canary-bldg-x ob) (canary-bldg-y ob)) 2.2))))
             (cond
               [(and (= t (hash-ref sst-ln 'reland-test-rax-tag -1))
                     (not (hash-ref sst-ln 'reland-first-blocked? #f)))
                ;; Simulate 1st land-xy becoming blocked before arrival (#5180723 repro)
                (hash-set! sst-ln 'reland-first-blocked? #t)
                (hash-set! sst-ln 'reland-first-xy (cons tx ty))
                (set-canary-bldg-x! b tx)
                (set-canary-bldg-y! b ty)
                (spawn-bldg! w 1 'supply-depot tx ty #:ready? #t)]
               [(and (= t (hash-ref sst-ln 'w42-reland-test-oc-tag -1))
                     (not (hash-ref sst-ln 'w42-oc-first-crept? #f)))
                ;; Simulate 1st OC land pad becoming crept/rejected on arrival (W42-BUG-4B)
                (hash-set! sst-ln 'w42-oc-first-crept? #t)
                (hash-set! sst-ln 'w42-oc-first-xy (cons tx ty))
                (set-canary-bldg-x! b tx)
                (set-canary-bldg-y! b ty)
                (define ct-oc (spawn-bldg! w 2 'creep-tumor-burrowed (- tx 1.5) ty #:ready? #t))
                (hash-set! sst-ln 'w42-oc-block-tumor-tag (canary-bldg-tag ct-oc))
                (refresh-creep-grid! w)
                (push-action-error! w t 47)]
               [pad-blocked?
                (when (and (= t (hash-ref sst-ln 'w42-reland-test-oc-tag -1))
                           (hash-ref sst-ln 'w42-oc-first-crept? #f))
                  (define fxy0 (hash-ref sst-ln 'w42-oc-first-xy '(0.0 . 0.0)))
                  (when (<= (dist2d tx ty (car fxy0) (cdr fxy0)) 4.5)
                    (hash-update! sst-ln 'w42-oc-repeat-crept-pad-violations add1 0)))
                (push-action-error! w t 47)]
               [else
                (when (and (= t (hash-ref sst-ln 'reland-test-rax-tag -1))
                           (hash-ref sst-ln 'reland-first-blocked? #f))
                  (define fxy (hash-ref sst-ln 'reland-first-xy '(0.0 . 0.0)))
                  (when (> (dist2d tx ty (car fxy) (cdr fxy)) 1.5)
                    (hash-set! sst-ln 'reland-resolved-and-landed? #t)))
                (when (and (= t (hash-ref sst-ln 'w42-reland-test-oc-tag -1))
                           (hash-ref sst-ln 'w42-oc-first-crept? #f))
                  (define fxy-oc (hash-ref sst-ln 'w42-oc-first-xy '(0.0 . 0.0)))
                  (when (> (dist2d tx ty (car fxy-oc) (cdr fxy-oc)) 6.0)
                    (hash-set! sst-ln 'w42-oc-relanded-clean-pad? #t)))
                (when (memq (canary-bldg-type b)
                            '(barracks factory starport barracks-flying factory-flying starport-flying))
                  (when (and (hash-ref sst-ln 'w44-watch-flying-rax-dedup #f)
                             (memv t (hash-ref sst-ln 'w44-flying-rax-tags '())))
                    (define prev-pts (hash-ref sst-ln 'w44-flying-rax-land-pts '()))
                    (when (for/or ([pp (in-list prev-pts)])
                            (and (not (= (car pp) t))
                                 (< (dist2d tx ty (cadr pp) (cddr pp)) 2.8)))
                      (hash-update! sst-ln 'w44-duplicate-land-tile-violations add1 0))
                    (hash-set! sst-ln 'w44-flying-rax-land-pts
                               (cons (cons t (cons tx ty))
                                     (filter (lambda (pp) (not (= (car pp) t))) prev-pts))))
                  (if (<= (dist2d tx ty 32.5 32.5) 34.0)
                      (hash-update! sst-ln 'home-fac-landed-le34t add1 0)
                      (hash-update! sst-ln 'battlefield-gt34t-land-violations add1 0)))
                (when (eq? (canary-bldg-type b) 'barracks-flying) (set-canary-bldg-type! b 'barracks))
                (when (eq? (canary-bldg-type b) 'factory-flying) (set-canary-bldg-type! b 'factory))
                (when (eq? (canary-bldg-type b) 'starport-flying) (set-canary-bldg-type! b 'starport))
                (when (eq? (canary-bldg-type b) 'command-center-flying) (set-canary-bldg-type! b 'command-center))
                (when (eq? (canary-bldg-type b) 'orbital-command-flying) (set-canary-bldg-type! b 'orbital-command))
                (set-canary-bldg-x! b tx)
                (set-canary-bldg-y! b ty)
                (set-canary-bldg-z! b (world-z-at w tx ty))
                (set-canary-bldg-flying?! b #f)
                ;; Attach free addon if standing at (+ tx 2.5, - ty 0.5)
                (define free-ad
                  (findf (lambda (ab)
                           (and (= (canary-bldg-owner ab) 1)
                                (> (canary-bldg-hp ab) 0.0)
                                (>= (canary-bldg-build-progress ab) 1.0)
                                (memq (canary-bldg-type ab)
                                      '(barracks-techlab barracks-reactor
                                        factory-techlab factory-reactor
                                        starport-techlab starport-reactor))
                                (<= (dist2d (+ tx 2.5) (- ty 0.5)
                                            (canary-bldg-x ab) (canary-bldg-y ab))
                                    1.6)))
                         (canary-world-buildings w)))
                (when free-ad
                  (set-canary-bldg-addon-tag! b (canary-bldg-tag free-ad))
                  (set-canary-bldg-addon-kind!
                   b (if (memq (canary-bldg-type free-ad)
                               '(barracks-reactor factory-reactor starport-reactor))
                         'reactor
                         'techlab)))])))]

        [(= ab-id 76) ;; GUARDIAN_SHIELD
         (define sst-gs (canary-world-script-state w))
         (define s0
           (for/or ([t (in-list tags)])
             (define u0 (hash-ref unit-by-tag t #f))
             (and u0 (eq? (canary-unit-type u0) 'sentry) (>= (canary-unit-energy u0) 75.0) u0)))
         (when s0
           (when (hash-ref sst-gs 'w44-watch-preimpact-gs #f)
             (define min-md
               (for/fold ([best 999.0]) ([eu (in-list (canary-world-units w))]
                                         #:when (and (= (canary-unit-owner eu) 2)
                                                     (> (canary-unit-hp eu) 0.0)
                                                     (eq? (canary-unit-type eu) 'marine)))
                 (min best (dist2d (canary-unit-x s0) (canary-unit-y s0)
                                   (canary-unit-x eu) (canary-unit-y eu)))))
             (when (<= min-md 11.5)
               (hash-update! sst-gs 'w44-preimpact-gs-76-casts add1 0)
               (hash-set! sst-gs 'w44-preimpact-gs-cast-dist min-md)))
           (set-canary-unit-energy! s0 (- (canary-unit-energy s0) 75.0))
           (hash-update! sst-gs 'guardian-shield-casts add1 0)
           (when (hash-ref sst-gs 'w51-watch-sentry-ht #f)
             (hash-update! sst-gs 'w51-s42-sentry-gs-casts add1 0))
           (when (or (not (canary-in-viewport-24x16? pre-cam-x pre-cam-y
                                                     (canary-unit-x s0) (canary-unit-y s0)))
                     (not (canary-in-viewport-24x16? (canary-world-cam-x w) (canary-world-cam-y w)
                                                     (canary-unit-x s0) (canary-unit-y s0))))
             (hash-update! sst-gs 'w45-offscreen-sentry-76-casts add1 0))
           (set-canary-world-effects!
            w (cons (canary-effect 'guardian-shield 1 (canary-unit-x s0) (canary-unit-y s0) 4.5 0.0 11.0)
                    (canary-world-effects w))))]

        [(memv ab-id '(146 148 150 152 154 156 158 160 162 164 2114 2389 2391)) ;; HALLUCINATION_*
         (define sst-h (canary-world-script-state w))
         (define s0
           (for/or ([t (in-list tags)])
             (define u0 (hash-ref unit-by-tag t #f))
             (and u0 (eq? (canary-unit-type u0) 'sentry) (>= (canary-unit-energy u0) 75.0) u0)))
         (when s0
           (define pre-en (canary-unit-energy s0))
           (define gs-near?
             (for/or ([eff (in-list (canary-world-effects w))])
               (and (= (canary-effect-owner eff) 1)
                    (eq? (canary-effect-type eff) 'guardian-shield)
                    (> (canary-effect-rem-sec eff) 0.0)
                    (<= (dist2d (canary-unit-x s0) (canary-unit-y s0)
                                (canary-effect-x eff) (canary-effect-y eff))
                        4.5))))
           (define e-ranged-16?
             (for/or ([eu (in-list (canary-world-units w))])
               (and (= (canary-unit-owner eu) 2) (> (canary-unit-hp eu) 0.0)
                    (memq (canary-unit-type eu) '(stalker colossus marine marauder hydralisk roach immortal))
                    (<= (dist2d (canary-unit-x s0) (canary-unit-y s0)
                                (canary-unit-x eu) (canary-unit-y eu))
                        16.0))))
           (when (and (= ab-id 146) e-ranged-16? (not gs-near?) (< pre-en 150.0))
             (hash-update! sst-h 'halluc-before-gs-violations add1 0))
           (when (and (hash-ref sst-h 'w51-watch-sentry-ht #f)
                      (= (hash-ref sst-h 'w51-s42-sentry-gs-casts 0) 0))
             (hash-update! sst-h 'w51-s42-sentry-halluc-or-ff-before-gs add1 0))
           (set-canary-unit-energy! s0 (- pre-en 75.0))
           (hash-update! sst-h 'hallucination-casts add1 0)
           (when (= ab-id 154)
             (hash-update! sst-h 'hallucination-phoenix-154-casts add1 0))
           (when (= ab-id 2114)
             (hash-update! sst-h 'hallucination-oracle-2114-casts add1 0)
             (define hu (spawn-unit! w 1 'oracle (+ (canary-unit-x s0) 1.2) (+ (canary-unit-y s0) 1.2)))
             (set-canary-unit-energy! hu 0.0)
             (hash-set! (hash-ref! sst-h 'hallucinated-unit-expire-ht (lambda () (make-hasheqv)))
                        (canary-unit-tag hu) (+ (canary-world-frame w) 960))))]

        [(= ab-id 2346) ;; PURIFICATION_NOVA
         (define sst-n (canary-world-script-state w))
         (define cd-ht (hash-ref! sst-n 'disruptor-cd-ht (lambda () (make-hasheqv))))
         (define d0
           (for/or ([t (in-list tags)])
             (define u0 (hash-ref unit-by-tag t #f))
             (and u0 (eq? (canary-unit-type u0) 'disruptor)
                  (>= (- (canary-world-frame w) (hash-ref cd-ht t -9999)) 480)
                  u0)))
         (when d0
           (hash-set! cd-ht (canary-unit-tag d0) (canary-world-frame w))
           (hash-update! sst-n 'purification-novas-cast add1 0)
           (define nu (spawn-unit! w 1 'disruptor-phased (canary-unit-x d0) (canary-unit-y d0)
                                   #:order-ab 16 #:order-tx tx #:order-ty ty))
           (hash-set! (hash-ref! sst-n 'nova-expire-ht (lambda () (make-hasheqv)))
                      (canary-unit-tag nu) (+ (canary-world-frame w) 48)))]

        [(= ab-id 3757) ;; EFFECT_MASSRECALL_NEXUS
         (define sst-r (canary-world-script-state w))
         (define nx (and (pair? tags) (hash-ref bldg-by-tag (car tags) #f)))
         (when (and nx (eq? (canary-bldg-type nx) 'nexus)
                    (>= (canary-bldg-build-progress nx) 1.0)
                    (>= (canary-bldg-energy nx) 50.0))
           (set-canary-bldg-energy! nx (- (canary-bldg-energy nx) 50.0))
           (hash-update! sst-r 'nexus-recalls-executed add1 0)
           (when (memv (canary-bldg-tag nx) (vector-ref (canary-world-wire-cgs w) 4))
             (hash-update! sst-r 'nexus-recalls-cg4-bound add1 0))
           (for ([au (in-list (canary-world-units w))]
                 #:when (and (= (canary-unit-owner au) 1)
                             (> (canary-unit-hp au) 0.0)
                             (not (memq (canary-unit-type au) '(larva egg disruptor-phased adept-phase-shift)))
                             (<= (dist2d tx ty (canary-unit-x au) (canary-unit-y au)) 3.15)))
             (set-canary-unit-x! au (+ (canary-bldg-x nx) 2.5))
             (set-canary-unit-y! au (+ (canary-bldg-y nx) 2.5))
             (set-canary-unit-z! au (world-z-at w (canary-unit-x au) (canary-unit-y au)))
             (hash-update! sst-r 'units-recalled-saved add1 0)))]

        [(= ab-id 2544) ;; ADEPT_PHASE_SHIFT
         (define sst-a (canary-world-script-state w))
         (define acd-ht (hash-ref! sst-a 'adept-cd-ht (lambda () (make-hasheqv))))
         (define sh-ht (hash-ref! sst-a 'shade-parent-ht (lambda () (make-hasheqv))))
         (for ([t (in-list tags)])
           (define au (hash-ref unit-by-tag t #f))
           (when (and au (eq? (canary-unit-type au) 'adept)
                      (>= (- (canary-world-frame w) (hash-ref acd-ht t -9999)) 248))
             (hash-set! acd-ht t (canary-world-frame w))
             (hash-update! sst-a 'adept-shades-cast add1 0)
             (define su (spawn-unit! w 1 'adept-phase-shift (canary-unit-x au) (canary-unit-y au)
                                     #:order-ab 16 #:order-tx tx #:order-ty ty))
             (hash-set! sh-ht (canary-unit-tag su) (cons t (+ (canary-world-frame w) 160)))))]

        [(memv ab-id '(2594 2596)) ;; CANCEL_ADEPTPHASESHIFT
         (define sst-c (canary-world-script-state w))
         (define sh-ht (hash-ref! sst-c 'shade-parent-ht (lambda () (make-hasheqv))))
         (define cancelled-now 0)
         (for ([su (in-list (canary-world-units w))]
               #:when (and (= (canary-unit-owner su) 1) (> (canary-unit-hp su) 0.0)
                           (eq? (canary-unit-type su) 'adept-phase-shift)))
           (define pr (hash-ref sh-ht (canary-unit-tag su) #f))
           (when (and pr (memv (car pr) tags))
             (set-canary-unit-hp! su 0.0)
             (hash-remove! sh-ht (canary-unit-tag su))
             (set! cancelled-now (add1 cancelled-now))))
         (when (> cancelled-now 0)
           (hash-update! sst-c 'adept-shades-cancelled (lambda (v) (+ v cancelled-now)) 0)
           (when (for/or ([t (in-list tags)])
                   (define au (hash-ref unit-by-tag t #f))
                   (and au (not (canary-in-viewport-24x16? (canary-world-cam-x w) (canary-world-cam-y w)
                                                           (canary-unit-x au) (canary-unit-y au)))))
             (hash-update! sst-c 'adept-offscreen-cg-cancels add1 0)))]

        [(memv ab-id '(1725 1727)) ;; SPINE / SPORE CRAWLER UPROOT
         (define sst-u (canary-world-script-state w))
         (for ([t (in-list tags)])
           (define cb (hash-ref bldg-by-tag t #f))
           (when (and cb (>= (canary-bldg-build-progress cb) 1.0)
                      (eq? (canary-bldg-type cb) (if (= ab-id 1725) 'spine-crawler 'spore-crawler)))
             (define hp-save (canary-bldg-hp cb))
             (hash-set! (hash-ref! sst-u 'uprooted-bldg-tags (lambda () (make-hasheqv))) t #t)
             (set-canary-bldg-hp! cb 0.0)
             (define cu (spawn-unit! w 1 (if (= ab-id 1725) 'spine-crawler-uprooted 'spore-crawler-uprooted)
                                     (canary-bldg-x cb) (canary-bldg-y cb)))
             (set-canary-unit-hp! cu hp-save)
             (hash-update! sst-u 'crawlers-uprooted add1 0)))]

        [(memv ab-id '(1729 1731)) ;; SPINE / SPORE CRAWLER ROOT
         (define sst-rt (canary-world-script-state w))
         (for ([t (in-list tags)])
           (define cu (hash-ref unit-by-tag t #f))
           (when (and cu (eq? (canary-unit-type cu) (if (= ab-id 1729) 'spine-crawler-uprooted 'spore-crawler-uprooted))
                      (world-crept-at? w tx ty) (world-buildable-at? w tx ty)
                      (<= (dist2d (canary-unit-x cu) (canary-unit-y cu) tx ty) 4.0))
             (set-canary-unit-hp! cu 0.0)
             (spawn-bldg! w 1 (if (= ab-id 1729) 'spine-crawler 'spore-crawler) tx ty #:ready? #f #:build-frames 192)
             (when (> (dist2d tx ty 32.5 32.5) 26.0)
               (hash-update! sst-rt 'crawlers-rooted-forward add1 0))))]

        [(memv ab-id '(2069 2073)) ;; VIPER_CONSUME
         (define sst-vc (canary-world-script-state w))
         (for ([t (in-list tags)])
           (define vu (hash-ref unit-by-tag t #f))
           (define tb (hash-ref bldg-by-tag ttag #f))
           (when (and vu tb
                      (eq? (canary-unit-type vu) 'viper)
                      (>= (canary-bldg-build-progress tb) 1.0)
                      (> (canary-bldg-hp tb) 250.0)
                      (<= (dist2d (canary-unit-x vu) (canary-unit-y vu)
                                  (canary-bldg-x tb) (canary-bldg-y tb))
                          11.5))
             (set-canary-bldg-hp! tb (max 100.0 (- (canary-bldg-hp tb) 200.0)))
             (set-canary-unit-energy! vu (min 200.0 (+ (canary-unit-energy vu) 65.0)))
             (hash-update! sst-vc 'viper-consumes-cast add1 0)))]

        [(= ab-id 3747) ;; INTERFERENCE_MATRIX
         (define sst-im (canary-world-script-state w))
         (define rv
           (for/or ([t (in-list tags)])
             (define u0 (hash-ref unit-by-tag t #f))
             (and u0 (eq? (canary-unit-type u0) 'raven) (>= (canary-unit-energy u0) 75.0) u0)))
         (define eu
           (and (> ttag 0)
                (findf (lambda (u0)
                         (and (= (canary-unit-owner u0) 2) (> (canary-unit-hp u0) 0.0)
                              (= (canary-unit-tag u0) ttag)))
                       (canary-world-units w))))
         (when (and rv eu
                    (<= (dist2d (canary-unit-x rv) (canary-unit-y rv)
                                (canary-unit-x eu) (canary-unit-y eu))
                        10.5))
           (set-canary-unit-energy! rv (- (canary-unit-energy rv) 75.0))
           (hash-set! (hash-ref! sst-im 'matrix-until-ht (lambda () (make-hasheqv)))
                      ttag (+ (canary-world-frame w) 246))
           (hash-update! sst-im 'raven-matrix-3747-casts add1 0))]

        [(= ab-id 3753) ;; ANTI_ARMOR_MISSILE
         (define sst-aam (canary-world-script-state w))
         (define rv
           (for/or ([t (in-list tags)])
             (define u0 (hash-ref unit-by-tag t #f))
             (and u0 (eq? (canary-unit-type u0) 'raven) (>= (canary-unit-energy u0) 75.0) u0)))
         (define eu
           (and (> ttag 0)
                (findf (lambda (u0)
                         (and (= (canary-unit-owner u0) 2) (> (canary-unit-hp u0) 0.0)
                              (= (canary-unit-tag u0) ttag)))
                       (canary-world-units w))))
         (when (and rv eu
                    (<= (dist2d (canary-unit-x rv) (canary-unit-y rv)
                                (canary-unit-x eu) (canary-unit-y eu))
                        11.0))
           (set-canary-unit-energy! rv (- (canary-unit-energy rv) 75.0))
           (hash-update! sst-aam 'raven-aam-3753-casts add1 0))]

        [(= ab-id 2505) ;; STASIS_WARD
         (define sst-sw (canary-world-script-state w))
         (define oru
           (for/or ([t (in-list tags)])
             (define u0 (hash-ref unit-by-tag t #f))
             (and u0 (eq? (canary-unit-type u0) 'oracle) (>= (canary-unit-energy u0) 50.0) u0)))
         (when oru
           (define pre-en (canary-unit-energy oru))
           (set-canary-unit-energy! oru (- pre-en 50.0))
           (hash-update! sst-sw 'oracle-stasis-ward-2505-casts add1 0)
           (when (hash-ref sst-sw 'w42-watch-opening-oracle-raid #f)
             (hash-update! sst-sw 'w42-oracle-opening-stasis-2505-violations add1 0))
           (when (hash-ref sst-sw 'w46-watch-oracle-stasis-cap #f)
             (hash-update! sst-sw 'w46-oracle-stasis-casts add1 0)
             (when (< pre-en 100.0)
               (hash-update! sst-sw 'w46-oracle-low-energy-stasis-violations add1 0))
             (spawn-bldg! w 1 'oracle-stasis-trap tx ty #:ready? #t)))]

        [(= ab-id 1628) ;; EMP_ROUND
         (define sst-emp (canary-world-script-state w))
         (define gh
           (for/or ([t (in-list tags)])
             (define u0 (hash-ref unit-by-tag t #f))
             (and u0 (eq? (canary-unit-type u0) 'ghost) (>= (canary-unit-energy u0) 75.0) u0)))
         (when (and gh (<= (dist2d (canary-unit-x gh) (canary-unit-y gh) tx ty) 10.8))
           (set-canary-unit-energy! gh (- (canary-unit-energy gh) 75.0))
           (hash-update! sst-emp 'emp-round-1628-casts add1 0)
           (for ([eu (in-list (canary-world-units w))]
                 #:when (and (= (canary-unit-owner eu) 2) (> (canary-unit-hp eu) 0.0)
                             (<= (dist2d tx ty (canary-unit-x eu) (canary-unit-y eu)) 1.5)))
             (set-canary-unit-shield! eu (max 0.0 (- (canary-unit-shield eu) 100.0)))
             (set-canary-unit-energy! eu (max 0.0 (- (canary-unit-energy eu) 100.0)))))]

        [(= ab-id 2099) ;; WIDOW_MINE_ATTACK
         (define sst-wm (canary-world-script-state w))
         (for ([t (in-list tags)])
           (define wu (hash-ref unit-by-tag t #f))
           (when (and wu (eq? (canary-unit-type wu) 'widow-mine-burrowed) (> ttag 0))
             (set-canary-unit-order-tgt-id! wu ttag)
             (hash-update! sst-wm 'widow-mine-2099-retargets add1 0)))]

        [(memv ab-id '(2067 2063 2542 74)) ;; VIPER ABDUCT / BCLOUD / PBOMB & INFESTOR FUNGAL
         (define sst-zs (canary-world-script-state w))
         (define cu
           (for/or ([t (in-list tags)])
             (define u0 (hash-ref unit-by-tag t #f))
             (and u0 (memq (canary-unit-type u0) '(viper infestor)) u0)))
         (when cu
           (case ab-id
             [(2067)
              (define eu (findf (lambda (u0) (and (= (canary-unit-owner u0) 2) (> (canary-unit-hp u0) 0.0) (= (canary-unit-tag u0) ttag)))
                                (canary-world-units w)))
              (when (and eu (eq? (canary-unit-type cu) 'viper) (>= (canary-unit-energy cu) 75.0)
                         (<= (dist2d (canary-unit-x cu) (canary-unit-y cu) (canary-unit-x eu) (canary-unit-y eu)) 9.5))
                (set-canary-unit-energy! cu (- (canary-unit-energy cu) 75.0))
                (set-canary-unit-x! eu (canary-unit-x cu))
                (set-canary-unit-y! eu (canary-unit-y cu))
                (when (memq (canary-unit-type eu) '(siege-tank siege-tank-sieged))
                  (hash-update! sst-zs 'w41-viper-tank-abduct-2067 add1 0))
                (hash-update! sst-zs 'viper-abduct-2067-casts add1 0))]
             [(2063)
              (when (and (eq? (canary-unit-type cu) 'viper) (>= (canary-unit-energy cu) 100.0)
                         (<= (dist2d (canary-unit-x cu) (canary-unit-y cu) tx ty) 11.5))
                (set-canary-unit-energy! cu (- (canary-unit-energy cu) 100.0))
                (set-canary-world-effects! w (cons (canary-effect 'blinding-cloud 1 tx ty 2.0 0.0 5.7) (canary-world-effects w)))
                (when (for/or ([eu0 (in-list (canary-world-units w))])
                        (and (= (canary-unit-owner eu0) 2) (> (canary-unit-hp eu0) 0.0)
                             (memq (canary-unit-type eu0) '(siege-tank siege-tank-sieged))
                             (<= (dist2d tx ty (canary-unit-x eu0) (canary-unit-y eu0)) 3.0)))
                  (hash-update! sst-zs 'w41-viper-tank-bcloud-2063 add1 0))
                (hash-update! sst-zs 'viper-bcloud-2063-casts add1 0))]
             [(2542)
              (define eu (findf (lambda (u0) (and (= (canary-unit-owner u0) 2) (> (canary-unit-hp u0) 0.0) (= (canary-unit-tag u0) ttag)))
                                (canary-world-units w)))
              (when (and eu (eq? (canary-unit-type cu) 'viper) (>= (canary-unit-energy cu) 125.0)
                         (<= (dist2d (canary-unit-x cu) (canary-unit-y cu) (canary-unit-x eu) (canary-unit-y eu)) 8.8))
                (set-canary-unit-energy! cu (- (canary-unit-energy cu) 125.0))
                (apply-damage-to-unit! eu 90.0)
                (when (and (hash-ref sst-zs 'w41-watch-viper-anti-medivac #f)
                           (memq (canary-unit-type eu) '(medivac warp-prism warp-prism-phasing)))
                  (hash-update! sst-zs 'w41-viper-medivac-pbomb-violations add1 0))
                (hash-update! sst-zs 'viper-pbomb-2542-casts add1 0))]
             [(74)
              (when (and (eq? (canary-unit-type cu) 'infestor) (>= (canary-unit-energy cu) 75.0))
                (set-canary-unit-energy! cu (- (canary-unit-energy cu) 75.0))
                (hash-update! sst-zs 'infestor-fungal-74-casts add1 0))]))]

        [(= ab-id 1526) ;; FORCE_FIELD
         (define sst-ff (canary-world-script-state w))
         (define sn
           (for/or ([t (in-list tags)])
             (define u0 (hash-ref unit-by-tag t #f))
             (and u0 (eq? (canary-unit-type u0) 'sentry) (>= (canary-unit-energy u0) 50.0) u0)))
         (when (and sn (<= (dist2d (canary-unit-x sn) (canary-unit-y sn) tx ty) 9.5))
           (set-canary-unit-energy! sn (- (canary-unit-energy sn) 50.0))
           (set-canary-world-effects!
            w (cons (canary-effect 'force-field 1 tx ty 1.7 0.0 11.0) (canary-world-effects w)))
           (hash-update! sst-ff 'force-field-1526-casts add1 0)
           (when (and (hash-ref sst-ff 'w51-watch-sentry-ht #f)
                      (= (hash-ref sst-ff 'w51-s42-sentry-gs-casts 0) 0))
             (hash-update! sst-ff 'w51-s42-sentry-halluc-or-ff-before-gs add1 0))
           (when (or (<= (dist2d tx ty 32.5 32.5) 22.0)
                     (<= (dist2d tx ty 56.5 34.5) 22.0))
             (hash-update! sst-ff 'ramp-force-field-1526-casts add1 0)))]

        [(= ab-id 4126) ;; NEXUS_ENERGY_RECHARGE
         (define sst-er (canary-world-script-state w))
         (define nx (and (pair? tags) (hash-ref bldg-by-tag (car tags) #f)))
         (define tu (hash-ref unit-by-tag ttag #f))
         (define tb (and (not tu) (hash-ref bldg-by-tag ttag #f)))
         (define prev-4126-f (hash-ref sst-er 'last-4126-wire-frame -9999))
         (cond
           [(< (- (canary-world-frame w) prev-4126-f) 1344)
            (hash-update! sst-er 'energy-recharge-4126-cd-violations add1 0)]
           [(and nx (eq? (canary-bldg-type nx) 'nexus) (>= (canary-bldg-energy nx) 50.0)
                 (or tu tb))
            (define ex (if tu (canary-unit-x tu) (canary-bldg-x tb)))
            (define ey (if tu (canary-unit-y tu) (canary-bldg-y tb)))
            (when (<= (dist2d (canary-bldg-x nx) (canary-bldg-y nx) ex ey) 15.0)
              (set-canary-bldg-energy! nx (- (canary-bldg-energy nx) 50.0))
              (if tu
                  (set-canary-unit-energy! tu (min (canary-unit-max-energy tu) (+ (canary-unit-energy tu) 100.0)))
                  (set-canary-bldg-energy! tb (min (canary-bldg-max-energy tb) (+ (canary-bldg-energy tb) 100.0))))
              (hash-set! sst-er 'last-4126-wire-frame (canary-world-frame w))
              (hash-update! sst-er 'energy-recharge-4126-casts add1 0))])]

        [(= ab-id 2324) ;; CAUSTIC_SPRAY
         (define sst-cs (canary-world-script-state w))
         (define ccd-ht (hash-ref! sst-cs 'caustic-spray-cd-ht (lambda () (make-hasheqv))))
         (define eb
           (and (> ttag 0)
                (findf (lambda (b0)
                         (and (= (canary-bldg-owner b0) 2) (> (canary-bldg-hp b0) 0.0)
                              (= (canary-bldg-tag b0) ttag)))
                       (canary-world-buildings w))))
         (when eb
           (define sprayers
             (filter-map (lambda (t)
                           (define cu0 (hash-ref unit-by-tag t #f))
                           (and cu0 (eq? (canary-unit-type cu0) 'corruptor)
                                (>= (- (canary-world-frame w) (hash-ref ccd-ht t -9999)) 1008)
                                (<= (dist2d (canary-unit-x cu0) (canary-unit-y cu0)
                                            (canary-bldg-x eb) (canary-bldg-y eb))
                                    10.5)
                                cu0))
                         tags))
           (when (pair? sprayers)
             (for ([cu0 (in-list sprayers)])
               (hash-set! ccd-ht (canary-unit-tag cu0) (canary-world-frame w)))
             (apply-damage-to-bldg! eb (* 115.0 (length sprayers)))
             (hash-update! sst-cs 'caustic-spray-2324-casts add1 0)
             (hash-set! sst-cs 'caustic-spray-2324-max-batch
                        (max (length sprayers) (hash-ref sst-cs 'caustic-spray-2324-max-batch 0)))))]

        [(= ab-id 181) ;; SPAWN_CHANGELING
         (define sst-ch (canary-world-script-state w))
         (for ([t (in-list tags)])
           (define ov (hash-ref unit-by-tag t #f))
           (when (and ov (eq? (canary-unit-type ov) 'overseer) (>= (canary-unit-energy ov) 50.0))
             (set-canary-unit-energy! ov (- (canary-unit-energy ov) 50.0))
             (hash-update! sst-ch 'w45-overseer-181-casts add1 0)
             (when (or (not (canary-in-viewport-24x16? pre-cam-x pre-cam-y
                                                       (canary-unit-x ov) (canary-unit-y ov)))
                       (not (canary-in-viewport-24x16? (canary-world-cam-x w) (canary-world-cam-y w)
                                                       (canary-unit-x ov) (canary-unit-y ov))))
               (hash-update! sst-ch 'w45-offscreen-overseer-181-casts add1 0))))]

        [(= ab-id 2338) ;; CORROSIVE_BILE
         (define sst-bl (canary-world-script-state w))
         (define bcd-ht (hash-ref! sst-bl 'ravager-bile-cd-ht (lambda () (make-hasheqv))))
         (define rv
           (for/or ([t (in-list tags)])
             (define u0 (hash-ref unit-by-tag t #f))
             (and u0 (eq? (canary-unit-type u0) 'ravager)
                  (>= (- (canary-world-frame w) (hash-ref bcd-ht t -9999)) 156)
                  (<= (dist2d (canary-unit-x u0) (canary-unit-y u0) tx ty) 9.5)
                  u0)))
         (when rv
           (hash-set! bcd-ht (canary-unit-tag rv) (canary-world-frame w))
           (hash-update! sst-bl 'w45-ravager-bile-2338-casts add1 0)
           (when (hash-ref sst-bl 'w46-watch-bile-with-lings #f)
             (hash-update! sst-bl 'w46-ravager-bile-with-lings-casts add1 0))
           (for ([eu (in-list (canary-world-units w))]
                 #:when (and (= (canary-unit-owner eu) 2) (> (canary-unit-hp eu) 0.0)
                             (<= (dist2d tx ty (canary-unit-x eu) (canary-unit-y eu)) 1.5)))
             (apply-damage-to-unit! eu 60.0)))]

        [(= ab-id 2714) ;; STEADY_TARGETING (GHOST SNIPE)
         (define sst-sn (canary-world-script-state w))
         (define gh
           (for/or ([t (in-list tags)])
             (define u0 (hash-ref unit-by-tag t #f))
             (and u0 (eq? (canary-unit-type u0) 'ghost) (>= (canary-unit-energy u0) 50.0) u0)))
         (define eu
           (findf (lambda (u0) (and (= (canary-unit-owner u0) 2) (= (canary-unit-tag u0) ttag) (> (canary-unit-hp u0) 0.0)))
                  (canary-world-units w)))
         (when (and gh eu (<= (dist2d (canary-unit-x gh) (canary-unit-y gh) (canary-unit-x eu) (canary-unit-y eu)) 10.5))
           (set-canary-unit-energy! gh (- (canary-unit-energy gh) 50.0))
           (apply-damage-to-unit! eu 170.0)
           (hash-update! sst-sn 'w45-ghost-snipe-2714-casts add1 0))]

        [else (void)]))))

;; =============================================================================
;; 8. World Economy, Production, Movement & Combat Physics Tick
;; =============================================================================

(define (ally-weapon-upg-level w sym)
  (define upgs (canary-world-researched-upgrades w))
  (define (cnt s1 s2 s3)
    (+ (if (memq s1 upgs) 1 0) (if (memq s2 upgs) 1 0) (if (memq s3 upgs) 1 0)))
  (cond
    [(memq sym '(zergling baneling ultralisk))
     (cnt 'zerg-melee-weapons-1 'zerg-melee-weapons-2 'zerg-melee-weapons-3)]
    [(memq sym '(roach ravager hydralisk lurker lurker-burrowed queen))
     (cnt 'zerg-missile-weapons-1 'zerg-missile-weapons-2 'zerg-missile-weapons-3)]
    [(memq sym '(mutalisk corruptor brood-lord))
     (cnt 'zerg-flyer-weapons-1 'zerg-flyer-weapons-2 'zerg-flyer-weapons-3)]
    [(memq sym '(marine marauder reaper ghost))
     (cnt 'terran-infantry-weapons-1 'terran-infantry-weapons-2 'terran-infantry-weapons-3)]
    [(memq sym '(hellion hellbat widow-mine widow-mine-burrowed cyclone siege-tank siege-tank-sieged thor thor-ap viking-assault))
     (cnt 'terran-vehicle-weapons-1 'terran-vehicle-weapons-2 'terran-vehicle-weapons-3)]
    [(memq sym '(viking viking-fighter banshee liberator liberator-ag battlecruiser))
     (cnt 'terran-ship-weapons-1 'terran-ship-weapons-2 'terran-ship-weapons-3)]
    [(memq sym '(zealot stalker sentry adept high-templar dark-templar archon immortal colossus))
     (cnt 'protoss-ground-weapons-1 'protoss-ground-weapons-2 'protoss-ground-weapons-3)]
    [(memq sym '(phoenix void-ray oracle carrier tempest mothership))
     (cnt 'protoss-air-weapons-1 'protoss-air-weapons-2 'protoss-air-weapons-3)]
    [else 0]))

(define (ally-armor-upg-level w sym)
  (define upgs (canary-world-researched-upgrades w))
  (define (cnt s1 s2 s3)
    (+ (if (memq s1 upgs) 1 0) (if (memq s2 upgs) 1 0) (if (memq s3 upgs) 1 0)))
  (cond
    [(memq sym '(zergling baneling roach ravager hydralisk lurker lurker-burrowed ultralisk queen infestor swarm-host))
     (cnt 'zerg-ground-armor-1 'zerg-ground-armor-2 'zerg-ground-armor-3)]
    [(memq sym '(mutalisk corruptor brood-lord viper overlord overseer))
     (cnt 'zerg-flyer-armor-1 'zerg-flyer-armor-2 'zerg-flyer-armor-3)]
    [(memq sym '(marine marauder reaper ghost))
     (cnt 'terran-infantry-armor-1 'terran-infantry-armor-2 'terran-infantry-armor-3)]
    [(memq sym '(hellion hellbat widow-mine cyclone siege-tank siege-tank-sieged thor thor-ap viking viking-fighter liberator liberator-ag medivac banshee raven battlecruiser))
     (cnt 'terran-vehicle-and-ship-plating-1 'terran-vehicle-and-ship-plating-2 'terran-vehicle-and-ship-plating-3)]
    [(memq sym '(zealot stalker sentry adept high-templar dark-templar archon immortal colossus disruptor))
     (cnt 'protoss-ground-armor-1 'protoss-ground-armor-2 'protoss-ground-armor-3)]
    [(memq sym '(phoenix void-ray oracle carrier tempest mothership warp-prism observer))
     (cnt 'protoss-air-armor-1 'protoss-air-armor-2 'protoss-air-armor-3)]
    [else 0]))

(define (unit-effective-speed w u)
  (define sym (canary-unit-type u))
  (define base-spd (vector-ref (lookup-unit-stats sym) 3))
  (define upgs (if (= (canary-unit-owner u) 1)
                   (canary-world-researched-upgrades w)
                   (canary-world-enemy-upgrades w)))
  (define upg-mult
    (cond
      [(and (eq? sym 'zergling) (memq 'metabolic-boost upgs)) 1.40]
      [(and (eq? sym 'baneling) (memq 'centrifical-hooks upgs)) 1.30]
      [(and (eq? sym 'roach) (memq 'glial-reconstitution upgs)) 1.35]
      [(and (eq? sym 'hydralisk) (memq 'muscular-augments upgs)) 1.25]
      [(and (eq? sym 'zealot) (memq 'charge upgs)) 1.50]
      [(and (memq sym '(marine marauder)) (> (canary-unit-stim-rem-sec u) 0.0)) 1.50]
      [else 1.0]))
  (define creep-mult
    (cond
      [(and (memq sym '(spine-crawler-uprooted spore-crawler-uprooted))
            (world-crept-at? w (canary-unit-x u) (canary-unit-y u)))
       2.50]
      [(and (memq sym '(queen zergling baneling roach ravager hydralisk lurker ultralisk infestor))
            (world-crept-at? w (canary-unit-x u) (canary-unit-y u)))
       1.30]
      [else 1.0]))
  (define slow-mult (if (> (canary-unit-slow-rem-sec u) 0.0) 0.50 1.0))
  (* base-spd upg-mult creep-mult slow-mult))

(define (move-unit-toward! w u tx ty dt-sec)
  (define spd (unit-effective-speed w u))
  (when (> spd 0.01)
    (define ux (canary-unit-x u))
    (define uy (canary-unit-y u))
    (define crawler? (memq (canary-unit-type u) '(spine-crawler-uprooted spore-crawler-uprooted)))
    (define wp
      (cond
        [(and crawler? (<= 16.0 ux 47.0) (<= 16.0 uy 47.0)
              (not (and (<= 16.0 tx 46.0) (<= 16.0 ty 46.0))))
         (if (<= 31.5 uy 37.5) '(48.5 . 34.5) '(43.5 . 34.5))]
        [(and crawler? (> ux 47.0) (< uy 47.2) (< tx 46.5) (> ty 47.0))
         '(48.0 . 48.0)]
        [else (cons tx ty)]))
    (define wx (car wp))
    (define wy (cdr wp))
    (define d (dist2d ux uy wx wy))
    (when (> d 0.25)
      (define step (min d (* spd dt-sec)))
      (define nx (+ ux (* step (/ (- wx ux) d))))
      (define ny (+ uy (* step (/ (- wy uy) d))))
      (define st (lookup-unit-stats (canary-unit-type u)))
      (define fly? (vector-ref st 9))
      (define cliff-walk? (memq 'cliff-walk (vector-ref st 10)))
      (cond
        [(or fly? cliff-walk? (world-pathable-at? w nx ny))
         (set-canary-unit-x! u (max 5.0 (min 195.0 nx)))
         (set-canary-unit-y! u (max 5.0 (min 195.0 ny)))
         (unless fly?
           (set-canary-unit-z! u (world-z-at w (canary-unit-x u) (canary-unit-y u))))]
        [else
         ;; Ground unit blocked by cliff: route via nearest plateau ramp!
         (define ramp-pt
           (if (< (dist2d ux uy 45.5 34.0) (dist2d ux uy 154.0 165.0))
               '(45.5 . 34.0)
               '(154.0 . 165.0)))
         (define rd (dist2d ux uy (car ramp-pt) (cdr ramp-pt)))
         (when (> rd 0.25)
           (define rx (+ ux (* step (/ (- (car ramp-pt) ux) rd))))
           (define ry (+ uy (* step (/ (- (cdr ramp-pt) uy) rd))))
           (when (world-pathable-at? w rx ry)
             (set-canary-unit-x! u rx)
             (set-canary-unit-y! u ry)
             (set-canary-unit-z! u (world-z-at w rx ry))))]))))

(define (apply-damage-to-unit! u dmg)
  (define sh (canary-unit-shield u))
  (cond
    [(>= sh dmg)
     (set-canary-unit-shield! u (- sh dmg))]
    [else
     (define rem (- dmg sh))
     (set-canary-unit-shield! u 0.0)
     (set-canary-unit-hp! u (- (canary-unit-hp u) rem))])
  (set-canary-unit-out-of-combat-sec! u 0.0))

(define (apply-damage-to-bldg! b dmg)
  (define sh (canary-bldg-shield b))
  (cond
    [(>= sh dmg)
     (set-canary-bldg-shield! b (- sh dmg))]
    [else
     (define rem (- dmg sh))
     (set-canary-bldg-shield! b 0.0)
     (set-canary-bldg-hp! b (- (canary-bldg-hp b) rem))]))

(define (spawn-completed-ally-unit! w sym x y [rally-id 0] [rx #f] [ry #f])
  (define atk (ally-weapon-upg-level w sym))
  (define arm (ally-armor-upg-level w sym))
  (define oab (if (and (memq sym '(scv probe drone)) (> rally-id 0)) 3666 0))
  (define otgt (if (= oab 3666) rally-id 0))
  (define u (spawn-unit! w 1 sym x y #:atk-upg atk #:arm-upg arm #:order-ab oab #:order-tgt otgt))
  (when (and (not (memq sym '(scv probe drone larva egg overlord))) rx ry)
    (set-canary-unit-order-ab-id! u 23)
    (set-canary-unit-order-tx! u rx)
    (set-canary-unit-order-ty! u ry))
  (hash-update! (canary-world-produced-counts w) sym add1 0)
  u)

(define (advance-world-physics! w dt-frames)
  (define dt-sec (/ (exact->inexact dt-frames) SC2-FASTER-FPS))
  (define frame-next (+ (canary-world-frame w) dt-frames))
  (define creep-dirty? #f)

  ;; 1. Worker Movement to Build Sites, Construction Progress, Mining & MULEs
  (define bldg-by-tag (make-hasheqv))
  (for ([b (in-list (canary-world-buildings w))] #:when (> (canary-bldg-hp b) 0.0))
    (hash-set! bldg-by-tag (canary-bldg-tag b) b))
  (define res-by-tag (make-hasheqv))
  (for ([r (in-list (canary-world-resources w))])
    (hash-set! res-by-tag (canary-resource-tag r) r))

  ;; Repair tracking per step
  (define bunker-repairers-this-step 0)
  (define proactive-bunker-repairers-this-step 0)

  (for ([u (in-list (canary-world-units w))] #:when (> (canary-unit-hp u) 0.0))
    (set-canary-unit-stim-rem-sec! u (max 0.0 (- (canary-unit-stim-rem-sec u) dt-sec)))
    (set-canary-unit-slow-rem-sec! u (max 0.0 (- (canary-unit-slow-rem-sec u) dt-sec)))
    (set-canary-unit-blink-cd-sec! u (max 0.0 (- (canary-unit-blink-cd-sec u) dt-sec)))
    (set-canary-unit-out-of-combat-sec! u (+ (canary-unit-out-of-combat-sec u) dt-sec))
    (when (> (canary-unit-max-energy u) 0.0)
      (set-canary-unit-energy!
       u (min (canary-unit-max-energy u) (+ (canary-unit-energy u) (* 0.7875 dt-sec)))))
    ;; Reaper out-of-combat regeneration (15 HP/s after 5s out of combat)
    (when (and (eq? (canary-unit-type u) 'reaper)
               (>= (canary-unit-out-of-combat-sec u) 5.0))
      (set-canary-unit-hp! u (min (canary-unit-max-hp u) (+ (canary-unit-hp u) (* 15.0 dt-sec)))))
    ;; Protoss shield regeneration (2.8/s after 7s out of combat)
    (when (and (> (canary-unit-max-shield u) 0.0)
               (>= (canary-unit-out-of-combat-sec u) 7.0))
      (set-canary-unit-shield!
       u (min (canary-unit-max-shield u) (+ (canary-unit-shield u) (* 2.8 dt-sec)))))

    ;; Egg / Cocoon hatching
    (when (> (canary-unit-morph-rem-frames u) 0)
      (define rem (- (canary-unit-morph-rem-frames u) dt-frames))
      (set-canary-unit-morph-rem-frames! u (max 0 rem))
      (when (<= rem 0)
        (define msym (canary-unit-morph-sym u))
        (define ux (canary-unit-x u))
        (define uy (canary-unit-y u))
        (set-canary-unit-hp! u 0.0) ;; consume egg/cocoon
        (when msym
          (define cnt (if (eq? msym 'zergling) 2 1))
          ;; Pick default mineral patch if Drone hatched near Hatchery
          (define near-mp
            (and (eq? msym 'drone)
                 (for/first ([r (in-list (canary-world-resources w))]
                             #:when (and (eq? (canary-resource-kind r) 'mineral)
                                         (> (canary-resource-contents r) 1.0)
                                         (<= (dist2d ux uy (canary-resource-x r) (canary-resource-y r)) 12.0)))
                   (canary-resource-tag r))))
          (for ([k (in-range cnt)])
            (spawn-completed-ally-unit!
             w msym (+ ux (* 0.4 k)) uy (or near-mp 0))))))

    ;; Worker build arrival, SCV repair, gather walk, and scout/reveal movement
    (when (and (= (canary-unit-owner u) 1)
               (> (canary-unit-hp u) 0.0)
               (memq (canary-unit-type u) '(scv probe drone)))
      (define oab (canary-unit-order-ab-id u))
      (define bsym (hash-ref BUILD-SYM-BY-ID oab #f))
      (define active-b
        (and bsym
             (eq? (canary-unit-type u) 'scv)
             (for/or ([eb (in-hash-values bldg-by-tag)])
               (and (< (canary-bldg-build-progress eb) 1.0)
                    (= (canary-bldg-builder-tag eb) (canary-unit-tag u))
                    eb))))
      (cond
        [active-b
         ;; SCV is actively channeling construction on `active-b`; keep build order active
         (void)]
        [(and bsym
              (> (canary-unit-order-tgt-id u) 0)
              (not (hash-has-key? res-by-tag (canary-unit-order-tgt-id u))))
         ;; SCV's target building finished or was destroyed; release build order cleanly
         (set-canary-unit-order-ab-id! u 0)
         (set-canary-unit-order-tgt-id! u 0)
         (set-canary-unit-order-tx! u #f)
         (set-canary-unit-order-ty! u #f)]
        [bsym
         (define btx (or (canary-unit-order-tx u) (canary-unit-x u)))
         (define bty (or (canary-unit-order-ty u) (canary-unit-y u)))
         (cond
           [(> (dist2d (canary-unit-x u) (canary-unit-y u) btx bty) 2.6)
            (move-unit-toward! w u btx bty dt-sec)]
           [else
            (define nd (lookup-sc2-tech-node bsym))
            (define mcost (if nd (sc2-tech-node-min-cost nd) 100))
            (define gcost (if nd (sc2-tech-node-gas-cost nd) 0))
            (define bf (if nd (sc2-tech-node-build-frames nd) 480))
            (cond
              [(deduct-cost! w mcost gcost)
               (define sst-b (canary-world-script-state w))
               (when (eq? bsym 'roach-warren)
                 (hash-update! sst-b 'roach-warrens-built add1 0)
                 (hash-set! sst-b 'roach-warren-sites
                            (cons (cons btx bty) (hash-ref sst-b 'roach-warren-sites '()))))
               (when (eq? bsym 'gateway)
                 (if (> (dist2d btx bty 32.5 32.5) 40.0)
                     (hash-update! sst-b 'proxy-gateways-built add1 0)
                     (when (<= (dist2d btx bty 32.5 32.5) 28.0)
                       (hash-update! sst-b 'main-gateways-built add1 0))))
               (when (and (not (memq bsym '(photon-cannon shield-battery spine-crawler spore-crawler
                                            missile-turret bunker planetary-fortress
                                            hatchery command-center nexus extractor refinery assimilator)))
                          (for/or ([rec (in-list (hash-ref sst-b 'destroyed-ally-bldgs '()))])
                            (and (<= (- (canary-world-frame w) (vector-ref rec 2)) 2016)
                                 (<= (dist2d btx bty (vector-ref rec 0) (vector-ref rec 1)) 6.0)))
                          (for/or ([eu (in-list (canary-world-units w))])
                            (and (= (canary-unit-owner eu) 2)
                                 (> (canary-unit-hp eu) 0.0)
                                 (not (memq (canary-unit-type eu) '(scv probe drone larva egg overlord)))
                                 (<= (dist2d btx bty (canary-unit-x eu) (canary-unit-y eu)) 20.0))))
                 (hash-update! sst-b 'bldg-corpse-rebuilds add1 0))
               (define nb (spawn-bldg! w 1 bsym btx bty
                                       #:ready? #f
                                       #:build-frames bf
                                       #:builder-tag (if (eq? (canary-unit-type u) 'scv)
                                                         (canary-unit-tag u)
                                                         0)))
               (hash-set! bldg-by-tag (canary-bldg-tag nb) nb)
               (case (canary-unit-type u)
                 [(drone)
                  (when (and (memq bsym '(spore-crawler spine-crawler))
                             (hash-ref sst-b 'antilift-locked-200-initialized #f))
                    (hash-update! sst-b 'antilift-crawler-drone-morphs add1 0))
                  (set-canary-unit-hp! u 0.0)]
                 [(probe)
                  (set-canary-unit-order-ab-id! u 0)
                  (set-canary-unit-order-tx! u #f)
                  (set-canary-unit-order-ty! u #f)]
                 [(scv)
                  ;; Keep `oab` (`318..333`) + clear `tx/ty` so `in-transit-bldgs` stops escrowing once paid
                  (set-canary-unit-order-tx! u #f)
                  (set-canary-unit-order-ty! u #f)
                  (set-canary-unit-order-tgt-id! u (canary-bldg-tag nb))])]
              [else
               ;; SC2 cancels build order with CantAffordMinerals/Vespene when worker arrives short of cost
               (push-action-error! w (canary-unit-tag u) 45)
               (set-canary-unit-order-ab-id! u 0)
               (set-canary-unit-order-tgt-id! u 0)
               (set-canary-unit-order-tx! u #f)
               (set-canary-unit-order-ty! u #f)])])]
        ;; Resume halted Terran building via SMART (1)
        [(and (= oab 1) (> (canary-unit-order-tgt-id u) 0))
         (define hb (hash-ref bldg-by-tag (canary-unit-order-tgt-id u) #f))
         (cond
           [(or (not hb) (>= (canary-bldg-build-progress hb) 1.0))
            (set-canary-unit-order-ab-id! u 0)
            (set-canary-unit-order-tgt-id! u 0)]
           [(> (dist2d (canary-unit-x u) (canary-unit-y u)
                       (canary-bldg-x hb) (canary-bldg-y hb))
               2.8)
            (move-unit-toward! w u (canary-bldg-x hb) (canary-bldg-y hb) dt-sec)]
           [else
            (set-canary-bldg-halted?! hb #f)
            (set-canary-bldg-builder-tag! hb (canary-unit-tag u))])]
        ;; SCV Repair (168 / 316 / 3685)
        [(and (memv oab '(168 316 3685)) (eq? (canary-unit-type u) 'scv) (> (canary-unit-order-tgt-id u) 0))
         (define rtag (canary-unit-order-tgt-id u))
         (define rb (hash-ref bldg-by-tag rtag #f))
         (cond
           [(or (not rb) (<= (canary-bldg-hp rb) 0.0))
            (set-canary-unit-order-ab-id! u 0)
            (set-canary-unit-order-tgt-id! u 0)]
           [else
            (when (eq? (canary-bldg-type rb) 'missile-turret)
              (hash-update! (canary-world-script-state w) 'turret-repair-scv-ticks add1 0))
            (when (eq? (canary-bldg-type rb) 'bunker)
              (set! bunker-repairers-this-step (add1 bunker-repairers-this-step))
              (when (>= (/ (canary-bldg-hp rb) (max 1.0 (canary-bldg-max-hp rb))) 0.92)
                (set! proactive-bunker-repairers-this-step
                      (add1 proactive-bunker-repairers-this-step))))
            (cond
              [(> (dist2d (canary-unit-x u) (canary-unit-y u)
                          (canary-bldg-x rb) (canary-bldg-y rb))
                  2.9)
               (move-unit-toward! w u (canary-bldg-x rb) (canary-bldg-y rb) dt-sec)]
              [(< (canary-bldg-hp rb) (canary-bldg-max-hp rb))
               (set-canary-bldg-hp!
                rb (min (canary-bldg-max-hp rb) (+ (canary-bldg-hp rb) (* 25.0 dt-sec))))])
            (define enemy-near-rb?
              (for/or ([eu (in-list (canary-world-units w))])
                (and (= (canary-unit-owner eu) 2)
                     (> (canary-unit-hp eu) 0.0)
                     (<= (dist2d (canary-bldg-x rb) (canary-bldg-y rb)
                                 (canary-unit-x eu) (canary-unit-y eu))
                         15.0))))
            (when (and (>= (canary-bldg-hp rb) (canary-bldg-max-hp rb))
                       (not enemy-near-rb?))
              (set-canary-unit-order-ab-id! u 0)
              (set-canary-unit-order-tgt-id! u 0))])]
        ;; Worker Gather walk (3666)
        [(and (= oab 3666) (> (canary-unit-order-tgt-id u) 0))
         (define ttag (canary-unit-order-tgt-id u))
         (define mr (hash-ref res-by-tag ttag #f))
         (define gb (hash-ref bldg-by-tag ttag #f))
         (define tx0 (cond [mr (canary-resource-x mr)] [gb (canary-bldg-x gb)] [else #f]))
         (define ty0 (cond [mr (canary-resource-y mr)] [gb (canary-bldg-y gb)] [else #f]))
         (when (and tx0 ty0 (> (dist2d (canary-unit-x u) (canary-unit-y u) tx0 ty0) 3.5))
           (move-unit-toward! w u tx0 ty0 dt-sec))]
        ;; Worker Move / Patrol / Attack / Walk-to-Reveal (16, 17, 23, 3674, 3794, 3795)
        [(memv oab '(16 17 23 3674 3794 3795))
         (cond
           [(and (= oab 23) (> (canary-unit-order-tgt-id u) 0))
            (define txy (lookup-entity-xy w (canary-unit-order-tgt-id u)))
            (cond
              [(not txy)
               (set-canary-unit-order-ab-id! u 0)
               (set-canary-unit-order-tgt-id! u 0)]
              [(> (dist2d (canary-unit-x u) (canary-unit-y u) (car txy) (cdr txy)) 0.85)
               (move-unit-toward! w u (car txy) (cdr txy) dt-sec)])]
           [(and (canary-unit-order-tx u) (canary-unit-order-ty u))
            (move-unit-toward! w u (canary-unit-order-tx u) (canary-unit-order-ty u) dt-sec)
            (when (and (= oab 16)
                       (<= (dist2d (canary-unit-x u) (canary-unit-y u)
                                   (canary-unit-order-tx u) (canary-unit-order-ty u))
                           0.45))
              (set-canary-unit-order-ab-id! u 0)
              (set-canary-unit-order-tx! u #f)
              (set-canary-unit-order-ty! u #f))])])))

  (when (> bunker-repairers-this-step (canary-world-peak-bunker-repair-scvs w))
    (set-canary-world-peak-bunker-repair-scvs! w bunker-repairers-this-step))
  (when (> proactive-bunker-repairers-this-step (canary-world-proactive-bunker-repair-scvs w))
    (set-canary-world-proactive-bunker-repair-scvs! w proactive-bunker-repairers-this-step))

  ;; 2. Pending Protoss Warp-Ins
  (define rem-warps '())
  (for ([pw (in-list (canary-world-pending-warps w))])
    (define rem (- (vector-ref pw 3) dt-frames))
    (if (<= rem 0)
        (spawn-completed-ally-unit! w (vector-ref pw 0) (vector-ref pw 1) (vector-ref pw 2))
        (set! rem-warps (cons (vector (vector-ref pw 0) (vector-ref pw 1) (vector-ref pw 2) rem)
                              rem-warps))))
  (set-canary-world-pending-warps! w rem-warps)

  ;; 3. Building Construction, Production Queues, Research, Morphs, Cooldowns & Larva
  (define alive-unit-by-tag (make-hasheqv))
  (for ([u (in-list (canary-world-units w))] #:when (> (canary-unit-hp u) 0.0))
    (hash-set! alive-unit-by-tag (canary-unit-tag u) u))

  (for ([b (in-list (canary-world-buildings w))] #:when (> (canary-bldg-hp b) 0.0))
    (define bt (canary-bldg-type b))
    (when (> (canary-bldg-max-energy b) 0.0)
      (set-canary-bldg-energy!
       b (min (canary-bldg-max-energy b) (+ (canary-bldg-energy b) (* 0.7875 dt-sec)))))
    (set-canary-bldg-chrono-rem-sec! b (max 0.0 (- (canary-bldg-chrono-rem-sec b) dt-sec)))
    (define rate-mult (if (> (canary-bldg-chrono-rem-sec b) 0.0) 1.5 1.0))
    (define powered?
      (if (and (= (canary-bldg-owner b) 1)
               (eq? (canary-world-race w) 'Protoss)
               (protoss-bldg-needs-power? bt))
          (point-has-ally-pylon-power? w (canary-bldg-x b) (canary-bldg-y b))
          #t))
    (when powered?
      (set-canary-bldg-warp-cd-sec!
       b (max 0.0 (- (canary-bldg-warp-cd-sec b) (* rate-mult dt-sec)))))
    (set-canary-bldg-tumor-cd-sec! b (max 0.0 (- (canary-bldg-tumor-cd-sec b) dt-sec)))

    ;; Incomplete structure progress
    (when (< (canary-bldg-build-progress b) 1.0)
      ;; Terran non-addon buildings halt if SCV builder died or was pulled off construction
      (when (and (= (canary-bldg-owner b) 1)
                 (eq? (canary-world-race w) 'Terran)
                 (> (canary-bldg-builder-tag b) 0))
        (define b-scv (hash-ref alive-unit-by-tag (canary-bldg-builder-tag b) #f))
        (when (or (not b-scv)
                  (let ([soab (canary-unit-order-ab-id b-scv)])
                    (not (or (= soab 1) (hash-has-key? BUILD-SYM-BY-ID soab)))))
          (set-canary-bldg-halted?! b #t)
          (set-canary-bldg-builder-tag! b 0)))
      (unless (canary-bldg-halted? b)
        (define rem (- (canary-bldg-build-rem-frames b) dt-frames))
        (set-canary-bldg-build-rem-frames! b (max 0 rem))
        (define prog (- 1.0 (/ (exact->inexact (max 0 rem))
                               (exact->inexact (max 1 (canary-bldg-build-tot-frames b))))))
        (set-canary-bldg-build-progress! b (min 1.0 (max 0.05 prog)))
        (set-canary-bldg-hp!
         b (min (canary-bldg-max-hp b)
                (+ (canary-bldg-hp b)
                   (* 0.85 (canary-bldg-max-hp b)
                      (/ (exact->inexact dt-frames)
                         (exact->inexact (max 1 (canary-bldg-build-tot-frames b))))))))
        (when (<= rem 0)
          (set-canary-bldg-build-progress! b 1.0)
          (set-canary-bldg-hp! b (canary-bldg-max-hp b))
          (set-canary-bldg-shield! b (canary-bldg-max-shield b))
          (when (memq bt '(nexus shield-battery))
            (set-canary-bldg-energy! b 50.0))
          ;; Release Terran SCV builder
          (when (> (canary-bldg-builder-tag b) 0)
            (define scv (findf (lambda (u) (= (canary-unit-tag u) (canary-bldg-builder-tag b)))
                               (canary-world-units w)))
            (when scv
              (set-canary-unit-order-ab-id! scv 0)
              (set-canary-unit-order-tgt-id! scv 0))
            (set-canary-bldg-builder-tag! b 0))
          ;; Creep Tumor burrow maturation
          (when (memq bt '(creep-tumor creep-tumor-queen))
            (set-canary-bldg-type! b 'creep-tumor-burrowed)
            (set-canary-bldg-tumor-cd-sec! b 11.43)
            (set! creep-dirty? #t))
          (when (memq bt '(hatchery lair hive))
            (set! creep-dirty? #t))
          ;; Track Robo/Stargate completing off-screen outside 24x18 fairplay viewport
          (when (and (= (canary-bldg-owner b) 1)
                     (memq bt '(robotics-facility stargate))
                     (not (in-fairplay-viewport?
                           (canary-world-cam-x w) (canary-world-cam-y w)
                           (canary-bldg-x b) (canary-bldg-y b))))
            (set-add! (canary-world-offscreen-completed-robo-sg-tags w)
                      (canary-bldg-tag b))))))

    ;; Ready building orders (train, research, morph-bldg, addon)
    (when (and (>= (canary-bldg-build-progress b) 1.0)
               powered?
               (pair? (canary-bldg-orders b)))
      (define eff-df (inexact->exact (round (* rate-mult (exact->inexact dt-frames)))))
      (define next-ords '())
      (for ([o (in-list (canary-bldg-orders b))])
        (define el (+ (canary-order-elapsed-frames o) eff-df))
        (set-canary-order-elapsed-frames! o el)
        (cond
          [(< el (canary-order-total-frames o))
           (set! next-ords (cons o next-ords))]
          [else
           (define osym (canary-order-sym o))
           (case (canary-order-kind o)
             [(train)
              ;; Pick default mineral patch if worker trained with 0 rally
              (define r-id
                (if (and (memq osym '(scv probe)) (= (canary-bldg-rally-target-id b) 0))
                    (or (for/first ([r (in-list (canary-world-resources w))]
                                    #:when (and (eq? (canary-resource-kind r) 'mineral)
                                                (> (canary-resource-contents r) 1.0)
                                                (<= (dist2d (canary-bldg-x b) (canary-bldg-y b)
                                                            (canary-resource-x r) (canary-resource-y r))
                                                    12.0)))
                          (canary-resource-tag r))
                        0)
                    (canary-bldg-rally-target-id b)))
              (spawn-completed-ally-unit!
               w osym (+ (canary-bldg-x b) 2.5) (+ (canary-bldg-y b) 2.5)
               r-id (canary-bldg-rally-x b) (canary-bldg-rally-y b))]
             [(research)
              (unless (memq osym (canary-world-researched-upgrades w))
                (set-canary-world-researched-upgrades!
                 w (cons osym (canary-world-researched-upgrades w)))
                (when (eq? osym 'combat-shield)
                  (for ([mu (in-list (canary-world-units w))]
                        #:when (and (= (canary-unit-owner mu) 1)
                                    (eq? (canary-unit-type mu) 'marine)
                                    (> (canary-unit-hp mu) 0.0)))
                    (set-canary-unit-max-hp! mu 55.0)
                    (set-canary-unit-hp! mu (+ (canary-unit-hp mu) 10.0)))))]
             [(morph-bldg)
              (set-canary-bldg-type! b osym)
              (define hp+sh (lookup-bldg-hp-sh osym))
              (set-canary-bldg-max-hp! b (car hp+sh))
              (set-canary-bldg-hp! b (car hp+sh))
              (when (eq? osym 'orbital-command)
                (set-canary-bldg-max-energy! b 200.0)
                (set-canary-bldg-energy! b 50.0))
              (hash-update! (canary-world-produced-counts w) osym add1 0)]
             [(addon)
              (set-canary-bldg-addon-kind!
               b (if (memq osym '(barracks-reactor factory-reactor starport-reactor))
                     'reactor
                     'techlab))])]))
      (set-canary-bldg-orders! b (reverse next-ords)))

    ;; Zerg Hatchery Passive Larva + Queen Inject Yield
    (when (and (= (canary-bldg-owner b) 1)
               (>= (canary-bldg-build-progress b) 1.0)
               (memq (canary-bldg-type b) '(hatchery lair hive)))
      (define near-larva
        (count (lambda (u)
                 (and (= (canary-unit-owner u) 1)
                      (> (canary-unit-hp u) 0.0)
                      (eq? (canary-unit-type u) 'larva)
                      (<= (dist2d (canary-unit-x u) (canary-unit-y u)
                                  (canary-bldg-x b) (canary-bldg-y b))
                          7.5)))
               (canary-world-units w)))
      (when (< near-larva 3)
        (define acc (+ (canary-bldg-larva-acc-sec b) dt-sec))
        (cond
          [(>= acc 11.0)
           (set-canary-bldg-larva-acc-sec! b (- acc 11.0))
           (spawn-unit! w 1 'larva
                        (+ (canary-bldg-x b) (- (* 1.1 (modulo near-larva 3)) 1.1))
                        (- (canary-bldg-y b) 3.0))]
          [else (set-canary-bldg-larva-acc-sec! b acc)]))
      (when (> (canary-bldg-inject-rem-sec b) 0.0)
        (define irem (- (canary-bldg-inject-rem-sec b) dt-sec))
        (set-canary-bldg-inject-rem-sec! b (max 0.0 irem))
        (when (<= irem 0.0)
          (define add-n (min 3 (max 0 (- 19 near-larva))))
          (for ([k (in-range add-n)])
            (spawn-unit! w 1 'larva
                         (+ (canary-bldg-x b) (- (* 0.9 k) 0.9))
                         (- (canary-bldg-y b) 3.2)))))))

  (when creep-dirty?
    (refresh-creep-grid! w))

  ;; 4. Mineral & Gas Harvesting + MULEs
  (define ready-ally-ths
    (filter (lambda (b)
              (and (= (canary-bldg-owner b) 1)
                   (> (canary-bldg-hp b) 0.0)
                   (>= (canary-bldg-build-progress b) 1.0)
                   (not (canary-bldg-flying? b))
                   (memq (canary-bldg-type b)
                         '(hatchery lair hive command-center orbital-command planetary-fortress nexus))))
            (canary-world-buildings w)))

  (for ([th (in-list ready-ally-ths)])
    (define near-patches
      (filter (lambda (r)
                (and (eq? (canary-resource-kind r) 'mineral)
                     (> (canary-resource-contents r) 0.5)
                     (<= (dist2d (canary-bldg-x th) (canary-bldg-y th)
                                 (canary-resource-x r) (canary-resource-y r))
                         12.5)))
              (canary-world-resources w)))
    (when (pair? near-patches)
      (define miners
        (count (lambda (u)
                 (and (= (canary-unit-owner u) 1)
                      (> (canary-unit-hp u) 0.0)
                      (memq (canary-unit-type u) '(scv probe drone))
                      (= (canary-unit-order-ab-id u) 3666)
                      (<= (dist2d (canary-unit-x u) (canary-unit-y u)
                                  (canary-bldg-x th) (canary-bldg-y th))
                          13.5)
                      (let ([tr (hash-ref res-by-tag (canary-unit-order-tgt-id u) #f)])
                        (and tr (eq? (canary-resource-kind tr) 'mineral)))))
               (canary-world-units w)))
      (define np (length near-patches))
      (define opt (* 2 np))
      (define eff-w
        (+ (exact->inexact (min miners opt))
           (* 0.5 (exact->inexact (max 0 (- (min miners (* 3 np)) opt))))))
      (define yield (* eff-w (/ 58.0 60.0) dt-sec))
      (when (> yield 0.0)
        (define p0 (argmax canary-resource-contents near-patches))
        (define taken (min yield (canary-resource-contents p0)))
        (set-canary-resource-contents! p0 (- (canary-resource-contents p0) taken))
        (define mtot (+ (canary-world-min-frac w) taken))
        (define mwhole (inexact->exact (floor mtot)))
        (set-canary-world-minerals! w (+ (canary-world-minerals w) mwhole))
        (set-canary-world-min-frac! w (- mtot mwhole)))))

  ;; Active MULEs
  (define rem-mules '())
  (for ([mt (in-list (canary-world-mule-timers w))])
    (define ptag (car mt))
    (define rem (- (cdr mt) dt-sec))
    (define mr (hash-ref res-by-tag ptag #f))
    (when (and mr (> (canary-resource-contents mr) 0.5))
      (define taken (min (* (/ 210.0 60.0) dt-sec) (canary-resource-contents mr)))
      (set-canary-resource-contents! mr (- (canary-resource-contents mr) taken))
      (define mtot (+ (canary-world-min-frac w) taken))
      (define mwhole (inexact->exact (floor mtot)))
      (set-canary-world-minerals! w (+ (canary-world-minerals w) mwhole))
      (set-canary-world-min-frac! w (- mtot mwhole)))
    (when (> rem 0.0)
      (set! rem-mules (cons (cons ptag rem) rem-mules))))
  (set-canary-world-mule-timers! w rem-mules)

  ;; Gas structures
  (for ([gb (in-list (canary-world-buildings w))]
        #:when (and (= (canary-bldg-owner gb) 1)
                    (> (canary-bldg-hp gb) 0.0)
                    (>= (canary-bldg-build-progress gb) 1.0)
                    (> (canary-bldg-vespene-contents gb) 0)
                    (memq (canary-bldg-type gb) '(refinery assimilator extractor))))
    (define g-miners
      (min 3
           (count (lambda (u)
                    (and (= (canary-unit-owner u) 1)
                         (> (canary-unit-hp u) 0.0)
                         (memq (canary-unit-type u) '(scv probe drone))
                         (= (canary-unit-order-ab-id u) 3666)
                         (= (canary-unit-order-tgt-id u) (canary-bldg-tag gb))
                         (<= (dist2d (canary-unit-x u) (canary-unit-y u)
                                     (canary-bldg-x gb) (canary-bldg-y gb))
                             12.5)))
                  (canary-world-units w))))
    (when (> g-miners 0)
      (define gyield (min (exact->inexact (canary-bldg-vespene-contents gb))
                          (* (exact->inexact g-miners) (/ 54.0 60.0) dt-sec)))
      (set-canary-bldg-vespene-contents!
       gb (max 0 (exact-round (- (canary-bldg-vespene-contents gb) gyield))))
      (define gtot (+ (canary-world-gas-frac w) gyield))
      (define gwhole (inexact->exact (floor gtot)))
      (set-canary-world-gas! w (+ (canary-world-gas w) gwhole))
      (set-canary-world-gas-frac! w (- gtot gwhole))))

  ;; 5. Combat Unit Movement, Hazard Effects, Support Heals & Weapon Exchanges
  (define ally-units
    (filter (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0) (not (canary-unit-in-bunker-tag u))))
            (canary-world-units w)))
  (define enemy-units
    (filter (lambda (u) (and (= (canary-unit-owner u) 2) (> (canary-unit-hp u) 0.0) (not (canary-unit-in-bunker-tag u))))
            (canary-world-units w)))
  (define ally-bldgs
    (filter (lambda (b) (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)))
            (canary-world-buildings w)))
  (define enemy-bldgs
    (filter (lambda (b) (and (= (canary-bldg-owner b) 2) (> (canary-bldg-hp b) 0.0)))
            (canary-world-buildings w)))

  ;; Sync ally upgrade levels onto alive ally units
  (for ([u (in-list ally-units)])
    (set-canary-unit-atk-upg! u (ally-weapon-upg-level w (canary-unit-type u)))
    (set-canary-unit-arm-upg! u (ally-armor-upg-level w (canary-unit-type u))))

  ;; Move non-worker combat/scout units (plus enemy scout workers) toward active Move/Attack targets
  (for ([u (in-list (append ally-units enemy-units))])
    (define sym (canary-unit-type u))
    (unless (or (and (= (canary-unit-owner u) 1) (memq sym '(scv probe drone)))
                (memq sym '(larva egg baneling-cocoon ravager-cocoon lurker-egg brood-lord-cocoon)))
      (define oab (canary-unit-order-ab-id u))
      (define st (lookup-unit-stats sym))
      (define max-rng
        (let ([r0 (max (vector-ref st 4) (vector-ref st 5))])
          (cond
            [(and (eq? sym 'hydralisk) (= (canary-unit-owner u) 1)
                  (memq 'grooved-spines (canary-world-researched-upgrades w)))
             6.0]
            [(and (eq? sym 'lurker-burrowed) (= (canary-unit-owner u) 1)
                  (memq 'seismic-spines (canary-world-researched-upgrades w)))
             10.0]
            [else r0])))
      (define enemies-list (if (= (canary-unit-owner u) 1) enemy-units ally-units))
      (define enemy-b-list (if (= (canary-unit-owner u) 1) enemy-bldgs ally-bldgs))
      (define has-in-range-target?
        (and (not (= oab 16)) ;; pure MOVE (16) ignores targets and walks!
             (> max-rng 0.1)
             (or (for/or ([eu (in-list enemies-list)])
                   (define efly? (vector-ref (lookup-unit-stats (canary-unit-type eu)) 9))
                   (define wrng (if efly? (vector-ref st 5) max-rng))
                   (and (> wrng 0.1)
                        (<= (dist2d (canary-unit-x u) (canary-unit-y u)
                                    (canary-unit-x eu) (canary-unit-y eu))
                            wrng)))
                 (for/or ([eb (in-list enemy-b-list)])
                   (define wrng (if (canary-bldg-flying? eb) (vector-ref st 5) max-rng))
                   (and (> wrng 0.1)
                        (<= (dist2d (canary-unit-x u) (canary-unit-y u)
                                    (canary-bldg-x eb) (canary-bldg-y eb))
                            (+ wrng 1.5)))))))
      (when (not has-in-range-target?)
        (cond
          [(and (memv oab '(16 17 23 3674 3794 3795))
                (canary-unit-order-tx u) (canary-unit-order-ty u))
           (move-unit-toward! w u (canary-unit-order-tx u) (canary-unit-order-ty u) dt-sec)
           (when (and (= oab 16)
                      (memq sym '(spine-crawler-uprooted spore-crawler-uprooted))
                      (<= (dist2d (canary-unit-x u) (canary-unit-y u)
                                  (canary-unit-order-tx u) (canary-unit-order-ty u))
                          0.45))
             (set-canary-unit-order-ab-id! u 0)
             (set-canary-unit-order-tx! u #f)
             (set-canary-unit-order-ty! u #f))]
          [(and (= oab 23) (> (canary-unit-order-tgt-id u) 0))
           (define txy (lookup-entity-xy w (canary-unit-order-tgt-id u)))
           (when txy
             (move-unit-toward! w u (car txy) (cdr txy) dt-sec))]))))

  ;; Hazard Effects (Psionic Storm, Scanner Sweep, etc.)
  (define rem-effs '())
  (for ([eff (in-list (canary-world-effects w))])
    (define rem (- (canary-effect-rem-sec eff) dt-sec))
    (when (> (canary-effect-dps eff) 0.0)
      (define dmg (* (canary-effect-dps eff) dt-sec))
      (for ([u (in-list (append ally-units enemy-units))]
            #:when (and (> (canary-unit-hp u) 0.0)
                        (not (memq (canary-unit-type u) '(larva egg disruptor-phased adept-phase-shift)))
                        (<= (dist2d (canary-unit-x u) (canary-unit-y u)
                                    (canary-effect-x eff) (canary-effect-y eff))
                            (+ (canary-effect-radius eff) 0.5))))
        ;; Psionic Storm hits ALL biological/ground/air units inside its radius!
        (apply-damage-to-unit! u dmg)))
    (when (> rem 0.0)
      (set-canary-effect-rem-sec! eff rem)
      (set! rem-effs (cons eff rem-effs))))
  (set-canary-world-effects! w rem-effs)

  ;; Purification Nova (48f) detonation & Adept Shade (160f) teleport completion
  (let* ([sst-ns (canary-world-script-state w)]
         [n-ht (hash-ref sst-ns 'nova-expire-ht #f)]
         [s-ht (hash-ref sst-ns 'shade-parent-ht #f)])
    (when (hash? n-ht)
      (for ([nu (in-list ally-units)]
            #:when (and (eq? (canary-unit-type nu) 'disruptor-phased) (> (canary-unit-hp nu) 0.0)))
        (when (>= frame-next (hash-ref n-ht (canary-unit-tag nu) 0))
          (hash-remove! n-ht (canary-unit-tag nu))
          (for ([eu (in-list enemy-units)]
                #:when (and (> (canary-unit-hp eu) 0.0)
                            (not (vector-ref (lookup-unit-stats (canary-unit-type eu)) 9))
                            (<= (dist2d (canary-unit-x nu) (canary-unit-y nu)
                                        (canary-unit-x eu) (canary-unit-y eu))
                                1.65)))
            (apply-damage-to-unit! eu (+ 145.0 (if (> (canary-unit-shield eu) 0.0) 55.0 0.0)))
            (hash-update! sst-ns 'nova-enemy-hits add1 0))
          (set-canary-unit-hp! nu 0.0))))
    (when (hash? s-ht)
      (for ([su (in-list ally-units)]
            #:when (and (eq? (canary-unit-type su) 'adept-phase-shift) (> (canary-unit-hp su) 0.0)))
        (define pr (hash-ref s-ht (canary-unit-tag su) #f))
        (when (and pr (>= frame-next (cdr pr)))
          (hash-remove! s-ht (canary-unit-tag su))
          (define pau (findf (lambda (au) (and (= (canary-unit-tag au) (car pr)) (> (canary-unit-hp au) 0.0))) ally-units))
          (when pau
            (define sx (canary-unit-x su))
            (define sy (canary-unit-y su))
            (set-canary-unit-x! pau sx)
            (set-canary-unit-y! pau sy)
            (set-canary-unit-z! pau (world-z-at w sx sy))
            ;; Count only camped/lethal teleports into enemy combat threat (<=10.5t), not safe Mode A home escapes
            (when (for/or ([eu (in-list enemy-units)]
                           #:when (and (> (canary-unit-hp eu) 0.0)
                                       (<= (dist2d sx sy (canary-unit-x eu) (canary-unit-y eu)) 10.5)))
                    #t)
              (hash-update! sst-ns 'adept-shades-teleported add1 0)))
          (set-canary-unit-hp! su 0.0))))
    (define h-ht (hash-ref sst-ns 'hallucinated-unit-expire-ht #f))
    (when (hash? h-ht)
      (for ([hu (in-list ally-units)]
            #:when (and (> (canary-unit-hp hu) 0.0) (hash-has-key? h-ht (canary-unit-tag hu))))
        (when (>= frame-next (hash-ref h-ht (canary-unit-tag hu) 0))
          (hash-remove! h-ht (canary-unit-tag hu))
          (set-canary-unit-hp! hu 0.0))))
    (define wcd-ht (hash-ref sst-ns 'unit-weapon-cd-ht #f))
    (when (hash? wcd-ht)
      (for ([uid (in-list (hash-keys wcd-ht))])
        (define rem-cd (- (hash-ref wcd-ht uid 0) dt-frames))
        (if (<= rem-cd 0)
            (hash-remove! wcd-ht uid)
            (hash-set! wcd-ht uid rem-cd)))))

  ;; Medivac heal & Shield Battery restore
  (for ([med (in-list (append ally-units enemy-units))]
        #:when (and (eq? (canary-unit-type med) 'medivac) (> (canary-unit-energy med) 2.0)))
    (define pool (if (= (canary-unit-owner med) 1) ally-units enemy-units))
    (define wounded
      (findf (lambda (u)
               (and (< (canary-unit-hp u) (canary-unit-max-hp u))
                    (memq 'biological (vector-ref (lookup-unit-stats (canary-unit-type u)) 10))
                    (<= (dist2d (canary-unit-x med) (canary-unit-y med)
                                (canary-unit-x u) (canary-unit-y u))
                        4.5)))
             pool))
    (when wounded
      (define h-amt (* 12.6 dt-sec))
      (set-canary-unit-hp! wounded (min (canary-unit-max-hp wounded) (+ (canary-unit-hp wounded) h-amt)))
      (set-canary-unit-energy! med (max 0.0 (- (canary-unit-energy med) (* 4.2 dt-sec))))))

  (for ([sb (in-list ally-bldgs)]
        #:when (and (eq? (canary-bldg-type sb) 'shield-battery)
                    (>= (canary-bldg-build-progress sb) 1.0)
                    (> (canary-bldg-energy sb) 2.0)
                    (point-has-ally-pylon-power? w (canary-bldg-x sb) (canary-bldg-y sb))))
    (define wounded
      (findf (lambda (u)
               (and (< (canary-unit-shield u) (canary-unit-max-shield u))
                    (<= (dist2d (canary-bldg-x sb) (canary-bldg-y sb)
                                (canary-unit-x u) (canary-unit-y u))
                        6.0)))
             ally-units))
    (when wounded
      (define s-amt (* 50.4 dt-sec))
      (set-canary-unit-shield!
       wounded (min (canary-unit-max-shield wounded) (+ (canary-unit-shield wounded) s-amt)))
      (set-canary-bldg-energy! sb (max 0.0 (- (canary-bldg-energy sb) (* 16.8 dt-sec))))))

  ;; Bilateral Weapon Fire (Simultaneous Snapshot Evaluation)
  (define (resolve-attacker! u opp-units opp-bldgs)
    (define sym (canary-unit-type u))
    (define st (lookup-unit-stats sym))
    (define gnd-r0 (vector-ref st 4))
    (define air-r0 (vector-ref st 5))
    (define gnd-dps0 (vector-ref st 6))
    (define air-dps0 (vector-ref st 7))
    (define splash-r (vector-ref st 8))
    (define gnd-r
      (cond
        [(and (eq? sym 'hydralisk) (= (canary-unit-owner u) 1)
              (memq 'grooved-spines (canary-world-researched-upgrades w)))
         6.0]
        [(and (eq? sym 'lurker-burrowed) (= (canary-unit-owner u) 1)
              (memq 'seismic-spines (canary-world-researched-upgrades w)))
         10.0]
        [else gnd-r0]))
    (define air-r
      (if (and (eq? sym 'hydralisk) (= (canary-unit-owner u) 1)
               (memq 'grooved-spines (canary-world-researched-upgrades w)))
          6.0
          air-r0))
    (define sst-atk (canary-world-script-state w))
    (define hall-atk-ht (hash-ref sst-atk 'hallucinated-unit-expire-ht #f))
    (define mat-atk-ht (hash-ref sst-atk 'matrix-until-ht #f))
    (define wcd-atk-ht (hash-ref sst-atk 'unit-weapon-cd-ht #f))
    (when (and (> (+ gnd-dps0 air-dps0) 0.1)
               (not (= (canary-unit-order-ab-id u) 16))
               (not (and (memq sym '(scv probe drone)) (= (canary-unit-order-ab-id u) 3666)))
               (not (and (hash? wcd-atk-ht) (> (hash-ref wcd-atk-ht (canary-unit-tag u) 0) 0)))
               (not (and (hash? hall-atk-ht) (hash-has-key? hall-atk-ht (canary-unit-tag u))))
               (not (and (hash? mat-atk-ht) (< (canary-world-frame w) (hash-ref mat-atk-ht (canary-unit-tag u) -1))))) ;; pure Move / mining / cooling / hallucination / Matrix does not shoot
      ;; Baneling detonation on ground contact
      (cond
        [(eq? sym 'baneling)
         (define hit-enemies
           (filter (lambda (eu)
                     (and (> (canary-unit-hp eu) 0.0)
                          (not (vector-ref (lookup-unit-stats (canary-unit-type eu)) 9))
                          (<= (dist2d (canary-unit-x u) (canary-unit-y u)
                                      (canary-unit-x eu) (canary-unit-y eu))
                              2.2)))
                   opp-units))
         (when (pair? hit-enemies)
           (for ([eu (in-list hit-enemies)])
             (define attrs (vector-ref (lookup-unit-stats (canary-unit-type eu)) 10))
             (define bdmg (+ (if (memq 'light attrs) 35.0 16.0)
                             (* 2.0 (canary-unit-atk-upg u))))
             (apply-damage-to-unit! eu bdmg))
           (set-canary-unit-hp! u 0.0))]
        [else
         ;; SC2 weapon TargetPriority: combat threats (20) acquired ahead of passive harvesters/support (10)
         (define focus-tid
           (if (and (= (canary-unit-owner u) 1) (= (canary-unit-order-ab-id u) 23))
               (canary-unit-order-tgt-id u)
               0))
         (define best-eu #f)
         (define best-prio -1)
         (define best-d +inf.0)
         (for ([eu (in-list opp-units)] #:when (> (canary-unit-hp eu) 0.0))
           (define esym (canary-unit-type eu))
           (unless (memq esym '(larva egg disruptor-phased adept-phase-shift xelnaga-tower))
             (define efly? (vector-ref (lookup-unit-stats esym) 9))
             (define wrng (if efly? air-r gnd-r))
             (when (> wrng 0.1)
               (define d (dist2d (canary-unit-x u) (canary-unit-y u)
                                 (canary-unit-x eu) (canary-unit-y eu)))
               (define min-r (if (eq? sym 'siege-tank-sieged) 2.0 0.0))
               (define hg-ok?
                 (or (= (canary-unit-owner u) 2)
                     efly?
                     (ally-has-high-ground-vision-at? w (canary-unit-x eu) (canary-unit-y eu) (canary-unit-z eu))))
               (define prio
                 (cond
                   [(and (> focus-tid 0) (= (canary-unit-tag eu) focus-tid)) 30]
                   [(and (memq esym '(scv probe drone))
                         (not (= (canary-unit-order-ab-id eu) 23)))
                    10]
                   [(memq esym '(mule overlord overseer observer warp-prism)) 10]
                   [else 20]))
               (when (and (>= d min-r) (<= d wrng) hg-ok?
                          (or (> prio best-prio)
                              (and (= prio best-prio) (< d best-d))))
                 (set! best-prio prio)
                 (set! best-d d)
                 (set! best-eu eu)))))
         ;; Armed defensive structures (garrisoned Bunker, Cannon, Spine, Spore, Turret, PF) have SC2
         ;; TargetPriority = 20, so attackers engage them ahead of passive prio=10 workers/overlords.
         (define best-armed-eb
           (and (< best-prio 20) (> gnd-r 0.1)
                (let ([best-b #f] [best-bd +inf.0])
                  (for ([eb (in-list opp-bldgs)]
                        #:when (and (> (canary-bldg-hp eb) 0.0)
                                    (>= (canary-bldg-build-progress eb) 1.0)
                                    (or (and (eq? (canary-bldg-type eb) 'bunker)
                                             (pair? (canary-bldg-passengers eb)))
                                        (memq (canary-bldg-type eb)
                                              '(photon-cannon spine-crawler spore-crawler
                                                              missile-turret planetary-fortress)))))
                    (define wrng (if (canary-bldg-flying? eb) air-r (+ gnd-r 1.5)))
                    (define d (dist2d (canary-unit-x u) (canary-unit-y u)
                                      (canary-bldg-x eb) (canary-bldg-y eb)))
                    (when (and (> wrng 0.1) (<= d wrng) (< d best-bd))
                      (set! best-bd d)
                      (set! best-b eb)))
                  best-b)))
         (cond
           [best-armed-eb
            (when (= (canary-unit-owner u) 2)
              (hash-set! (canary-world-enemy-reveal-ht w)
                         (canary-unit-tag u)
                         (max (+ frame-next 45)
                              (hash-ref (canary-world-enemy-reveal-ht w) (canary-unit-tag u) 0))))
            (define stim-mult (if (> (canary-unit-stim-rem-sec u) 0.0) 1.50 1.0))
            (apply-damage-to-bldg! best-armed-eb (* gnd-dps0 stim-mult dt-sec))]
           [best-eu
            ;; Enemy firing reveals itself to ally for at least 45 frames without shortening active scan/script reveals
            (when (= (canary-unit-owner u) 2)
              (hash-set! (canary-world-enemy-reveal-ht w)
                         (canary-unit-tag u)
                         (max (+ frame-next 45)
                              (hash-ref (canary-world-enemy-reveal-ht w) (canary-unit-tag u) 0))))
            (define esym (canary-unit-type best-eu))
            (define est (lookup-unit-stats esym))
            (define efly? (vector-ref est 9))
            (define eattrs (vector-ref est 10))
            (define base-dps (if efly? air-dps0 gnd-dps0))
            (define stim-mult (if (> (canary-unit-stim-rem-sec u) 0.0) 1.50 1.0))
            ;; Upgrade & attribute bonus scaling
            (define attr-mult
              (cond
                [(and (memq sym '(marauder immortal siege-tank siege-tank-sieged void-ray corruptor stalker))
                      (or (memq 'armored eattrs) (memq 'massive eattrs)))
                 1.45]
                [(and (memq sym '(hellion hellbat colossus adept archon phoenix))
                      (memq 'light eattrs))
                 1.45]
                [else 1.0]))
            (define net-upg (- (canary-unit-atk-upg u)
                               (+ (vector-ref est 2) (canary-unit-arm-upg best-eu))))
            (define upg-mult (max 0.45 (+ 1.0 (* 0.12 net-upg))))
            (define dmg (* base-dps stim-mult attr-mult upg-mult dt-sec))
            (apply-damage-to-unit! best-eu dmg)
            (when (and (= (canary-unit-owner u) 1)
                       (memq sym '(viking viking-fighter))
                       (eq? (canary-world-scenario-id w) 'tvt_antibc_turret_matrix_and_pvt_observer_airshare))
              (hash-set! (hash-ref! sst-atk 'unit-weapon-cd-ht (lambda () (make-hasheqv)))
                         (canary-unit-tag u) 24))
            ;; Concussive Shells slow
            (when (and (eq? sym 'marauder)
                       (not (memq 'massive eattrs))
                       (memq 'concussive-shells
                             (if (= (canary-unit-owner u) 1)
                                 (canary-world-researched-upgrades w)
                                 (canary-world-enemy-upgrades w))))
              (set-canary-unit-slow-rem-sec! best-eu 3.0))
            ;; Splash damage (Sieged Tank 1.25t, Lurker 1.4t, Colossus 1.2t, Archon 1.0t)
            (when (> splash-r 0.1)
              (for ([su (in-list opp-units)]
                    #:when (and (not (eq? su best-eu))
                                (> (canary-unit-hp su) 0.0)
                                (eq? (vector-ref (lookup-unit-stats (canary-unit-type su)) 9) efly?)
                                (<= (dist2d (canary-unit-x best-eu) (canary-unit-y best-eu)
                                            (canary-unit-x su) (canary-unit-y su))
                                    splash-r)))
                (apply-damage-to-unit! su (* 0.55 dmg))))]
           [else
            ;; Shoot enemy buildings in range (using air weapon for lifted flying structures!)
            (when (> (+ gnd-r air-r) 0.1)
              (define best-eb #f)
              (define best-bd +inf.0)
              (for ([eb (in-list opp-bldgs)] #:when (> (canary-bldg-hp eb) 0.0))
                (define wrng (if (canary-bldg-flying? eb) air-r (+ gnd-r 1.5)))
                (when (> wrng 0.1)
                  (define d (dist2d (canary-unit-x u) (canary-unit-y u)
                                    (canary-bldg-x eb) (canary-bldg-y eb)))
                  (when (and (<= d wrng) (< d best-bd))
                    (set! best-bd d)
                    (set! best-eb eb))))
              (when best-eb
                (when (= (canary-unit-owner u) 2)
                  (hash-set! (canary-world-enemy-reveal-ht w)
                             (canary-unit-tag u)
                             (max (+ frame-next 45)
                                  (hash-ref (canary-world-enemy-reveal-ht w) (canary-unit-tag u) 0))))
                (define stim-mult (if (> (canary-unit-stim-rem-sec u) 0.0) 1.50 1.0))
                (define b-dps (if (canary-bldg-flying? best-eb) air-dps0 gnd-dps0))
                (apply-damage-to-bldg! best-eb (* b-dps stim-mult dt-sec)))
              (when (and (not best-eb) (= (canary-unit-owner u) 1) (> focus-tid 0))
                (define rock-u
                  (findf (lambda (nu)
                           (and (= (canary-unit-owner nu) 3)
                                (> (canary-unit-hp nu) 0.0)
                                (eq? (canary-unit-type nu) 'destructible-rock)
                                (= (canary-unit-tag nu) focus-tid)))
                         (canary-world-units w)))
                (when (and rock-u
                           (<= (dist2d (canary-unit-x u) (canary-unit-y u)
                                       (canary-unit-x rock-u) (canary-unit-y rock-u))
                               (+ gnd-r 1.5)))
                  (define stim-mult (if (> (canary-unit-stim-rem-sec u) 0.0) 1.50 1.0))
                  (apply-damage-to-unit! rock-u (* gnd-dps0 stim-mult dt-sec)))))])])))

  (for ([u (in-list ally-units)]) (resolve-attacker! u enemy-units enemy-bldgs))
  (for ([u (in-list enemy-units)]) (resolve-attacker! u ally-units ally-bldgs))

  ;; Static defense & garrisoned Bunker fire
  (for ([b (in-list (append ally-bldgs enemy-bldgs))]
        #:when (>= (canary-bldg-build-progress b) 1.0))
    (define bt (canary-bldg-type b))
    (define opp-u (if (= (canary-bldg-owner b) 1) enemy-units ally-units))
    (cond
      [(and (eq? bt 'bunker) (pair? (canary-bldg-passengers b)))
       (define n-pax (length (canary-bldg-passengers b)))
       (define tgt
         (findf (lambda (eu)
                  (and (> (canary-unit-hp eu) 0.0)
                       (<= (dist2d (canary-bldg-x b) (canary-bldg-y b)
                                   (canary-unit-x eu) (canary-unit-y eu))
                           7.85)))
                opp-u))
       (when tgt
         (apply-damage-to-unit! tgt (* n-pax 11.0 dt-sec)))]
      [(memq bt '(photon-cannon spine-crawler spore-crawler missile-turret planetary-fortress))
       (define powered?
         (or (not (eq? bt 'photon-cannon))
             (= (canary-bldg-owner b) 2)
             (point-has-ally-pylon-power? w (canary-bldg-x b) (canary-bldg-y b))))
       (when powered?
         (define-values (gr ar dps)
           (case bt
             [(photon-cannon) (values 8.0 8.0 22.4)]
             [(spine-crawler) (values 8.0 0.0 21.0)]
             [(spore-crawler) (values 0.0 8.0 25.0)]
             [(missile-turret) (values 0.0 8.0 28.0)]
             [(planetary-fortress) (values 8.5 0.0 32.0)]))
         (define tgt
           (findf (lambda (eu)
                    (and (> (canary-unit-hp eu) 0.0)
                         (let ([efly? (vector-ref (lookup-unit-stats (canary-unit-type eu)) 9)])
                           (and (> (if efly? ar gr) 0.1)
                                (<= (dist2d (canary-bldg-x b) (canary-bldg-y b)
                                            (canary-unit-x eu) (canary-unit-y eu))
                                    (if efly? ar gr))))))
                  opp-u))
         (when tgt
           (apply-damage-to-unit! tgt (* dps dt-sec))))]))

  ;; 6. Reap Dead Units & Buildings + Track Drip-Feed & Cliff-Chase Deaths
  (define dead-tags '())
  (define surviving-bldgs '())
  (for ([b (in-list (canary-world-buildings w))])
    (cond
      [(> (canary-bldg-hp b) 0.0)
       (set! surviving-bldgs (cons b surviving-bldgs))]
      [else
       (if (or (= (canary-bldg-owner b) 1)
               (= (world-vis-at w (canary-bldg-x b) (canary-bldg-y b)) 2))
           (set! dead-tags (cons (canary-bldg-tag b) dead-tags))
           (when (and (= (canary-bldg-owner b) 2) (canary-bldg-ever-seen-by-ally? b))
             (define sst-fs (canary-world-script-state w))
             (hash-set! sst-fs 'dead-fog-enemy-bldg-snaps
                        (cons b (hash-ref sst-fs 'dead-fog-enemy-bldg-snaps '())))))
       (when (= (canary-bldg-tag b) (hash-ref (canary-world-script-state w) 'corner-factory-flying-tag -1))
         (hash-set! (canary-world-script-state w) 'corner-factory-flying-destroyed? #t))
       (when (and (= (canary-bldg-owner b) 1)
                  (not (memq (canary-bldg-type b) '(creep-tumor creep-tumor-queen creep-tumor-burrowed)))
                  (not (let ([ubt (hash-ref (canary-world-script-state w) 'uprooted-bldg-tags #f)])
                         (and (hash? ubt) (hash-has-key? ubt (canary-bldg-tag b))))))
         (define sst-db (canary-world-script-state w))
         (hash-set! sst-db 'destroyed-ally-bldgs
                    (cons (vector (canary-bldg-x b) (canary-bldg-y b) frame-next)
                          (hash-ref sst-db 'destroyed-ally-bldgs '()))))
       (when (memq (canary-bldg-type b) '(hatchery lair hive creep-tumor creep-tumor-queen creep-tumor-burrowed))
         (set! creep-dirty? #t))
       ;; Unload surviving Bunker passengers when Bunker is destroyed!
       (when (pair? (canary-bldg-passengers b))
         (for ([ptag (in-list (canary-bldg-passengers b))])
           (define pu (findf (lambda (u) (= (canary-unit-tag u) ptag)) (canary-world-units w)))
           (when pu (set-canary-unit-in-bunker-tag! pu #f))))]))
  (set-canary-world-buildings! w (reverse surviving-bldgs))

  (define surviving-units '())
  (for ([u (in-list (canary-world-units w))])
    (cond
      [(> (canary-unit-hp u) 0.0)
       (set! surviving-units (cons u surviving-units))]
      [else
       (define ut (canary-unit-type u))
       (when (and (= (canary-unit-owner u) 3) (eq? ut 'destructible-rock))
         (hash-update! (canary-world-script-state w) 'rocks-destroyed add1 0))
       (when (and (= (canary-unit-owner u) 2)
                  (eq? ut 'probe)
                  (hash-ref (canary-world-script-state w) 'worker-rush-watch #f))
         (hash-update! (canary-world-script-state w) 'worker-rush-probes-killed add1 0))
       (unless (memq ut '(larva egg baneling-cocoon ravager-cocoon lurker-egg brood-lord-cocoon overseer-cocoon
                                disruptor-phased adept-phase-shift spine-crawler-uprooted spore-crawler-uprooted))
         (set! dead-tags (cons (canary-unit-tag u) dead-tags)))
       (when (and (= (canary-unit-owner u) 1)
                  (not (memq ut '(scv probe drone mule larva egg overlord overseer observer
                                      baneling-cocoon ravager-cocoon lurker-egg brood-lord-cocoon
                                      disruptor-phased adept-phase-shift spine-crawler-uprooted spore-crawler-uprooted))))
         (set-canary-world-total-combat-deaths!
          w (add1 (canary-world-total-combat-deaths w)))
         ;; Drip-feed death: combat unit died > 42t from own bases with < 5 pre-volley allied combat units within 15t
         (define min-own-th-d
           (if (pair? ready-ally-ths)
               (apply min (map (lambda (th)
                                 (dist2d (canary-unit-x u) (canary-unit-y u)
                                         (canary-bldg-x th) (canary-bldg-y th)))
                               ready-ally-ths))
               99.0))
         (define nearby-friends
           (count (lambda (fu)
                    (and (not (eq? fu u))
                         (not (memq (canary-unit-type fu) '(scv probe drone mule larva egg overlord overseer observer)))
                         (<= (dist2d (canary-unit-x u) (canary-unit-y u)
                                     (canary-unit-x fu) (canary-unit-y fu))
                             15.0)))
                  ally-units))
         (when (and (> min-own-th-d 42.0) (< nearby-friends 5))
           (set-canary-world-drip-feed-deaths!
            w (add1 (canary-world-drip-feed-deaths w))))
         ;; Cliff-chase Zergling death: Zergling ran off high-ground (< 11.5z) > 15t from Main chasing Reapers
         (when (and (eq? ut 'zergling)
                    (< (canary-unit-z u) 11.5)
                    (> (dist2d (canary-unit-x u) (canary-unit-y u) 32.5 32.5) 15.0)
                    (for/or ([eu (in-list enemy-units)])
                      (and (eq? (canary-unit-type eu) 'reaper)
                           (<= (dist2d (canary-unit-x u) (canary-unit-y u)
                                       (canary-unit-x eu) (canary-unit-y eu))
                               8.0))))
           (set-canary-world-cliff-chase-ling-deaths!
            w (add1 (canary-world-cliff-chase-ling-deaths w))))
         ;; Weapons-off dive-inward wipe: >=4 frontline shooters ordered pure MOVE (16) inward into siege/bio fire
         (when (and (= (canary-unit-order-ab-id u) 16)
                    (canary-unit-order-tx u)
                    (canary-unit-order-ty u)
                    (> (vector-ref (lookup-unit-stats ut) 4) 1.5)
                    (>= (count (lambda (fu)
                                 (and (not (eq? fu u))
                                      (> (vector-ref (lookup-unit-stats (canary-unit-type fu)) 4) 1.5)
                                      (= (canary-unit-order-ab-id fu) 16)
                                      (<= (dist2d (canary-unit-x u) (canary-unit-y u)
                                                  (canary-unit-x fu) (canary-unit-y fu))
                                          12.0)))
                               ally-units)
                        3)
                    (for/or ([eu (in-list enemy-units)])
                      (and (memq (canary-unit-type eu) '(siege-tank-sieged lurker-burrowed colossus tempest))
                           (let ([du (dist2d (canary-unit-x u) (canary-unit-y u)
                                             (canary-unit-x eu) (canary-unit-y eu))]
                                 [dtgt (dist2d (canary-unit-order-tx u) (canary-unit-order-ty u)
                                               (canary-unit-x eu) (canary-unit-y eu))])
                             (and (<= du 12.0) (< dtgt (- du 0.5)))))))
           (hash-update! (canary-world-script-state w) 'weapons-off-dive-deaths add1 0)))]))
  (set-canary-world-units! w (reverse surviving-units))
  (set-canary-world-dead-tags-step! w dead-tags)

  (when creep-dirty?
    (refresh-creep-grid! w))
  (set-canary-world-frame! w frame-next)
  (refresh-visibility-grid! w))

;; =============================================================================
;; 9. Division 1-4 Opponent Scenario Scripts (6 Canonical Stress Scenarios)
;; =============================================================================

(define (fire-once? sst key sec-now trigger-sec)
  (and (>= sec-now trigger-sec)
       (not (hash-ref sst key #f))
       (begin (hash-set! sst key #t) #t)))

(define (step-scenario-opponent! w)
  (define frame (canary-world-frame w))
  (define sec (/ (exact->inexact frame) SC2-FASTER-FPS))
  (define sst (canary-world-script-state w))
  (case (canary-world-scenario-id w)

    ;; -------------------------------------------------------------------------
    ;; 1. `zvt_210_marine_33_bane_lurker`: Zerg vs +3/+3 210-Marine/Medivac bio
    ;; -------------------------------------------------------------------------
    [(zvt_210_marine_33_bane_lurker)
     (when (fire-once? sst 'init sec 1.0)
       (set-canary-world-enemy-upgrades! w '(stimpack combat-shield))
       (spawn-bldg! w 2 'orbital-command 143.5 165.5 #:ready? #t)
       (for ([i (in-range 6)])
         (spawn-bldg! w 2 'barracks (- 162.0 (* i 3.5)) 160.0 #:ready? #t)))
     (when (fire-once? sst 'b3 sec 210.0)
       (spawn-bldg! w 2 'orbital-command 161.5 133.5 #:ready? #t)
       (spawn-bldg! w 2 'engineering-bay 165.0 156.0 #:ready? #t)
       (spawn-bldg! w 2 'engineering-bay 161.0 156.0 #:ready? #t)
       (spawn-bldg! w 2 'starport 156.0 156.0 #:ready? #t))
     (when (fire-once? sst 'b4 sec 360.0)
       (spawn-bldg! w 2 'planetary-fortress 117.5 161.5 #:ready? #t)
       (spawn-bldg! w 2 'armory 152.0 156.0 #:ready? #t))
     (when (fire-once? sst 'b5 sec 500.0)
       (spawn-bldg! w 2 'planetary-fortress 155.5 103.5 #:ready? #t))
     (define upg-lvl
       (cond [(>= sec 610.0) 3]
             [(>= sec 450.0) 2]
             [(>= sec 290.0) 1]
             [else 0]))
     ;; Cumulative 210+ Marines + 10 Medivacs across 5 bio timing waves
     (define waves
       '((w1 300.0 18 2)
         (w2 420.0 34 2)
         (w3 540.0 48 2)
         (w4 660.0 56 2)
         (w5 750.0 58 2)))
     (for ([wv (in-list waves)])
       (when (fire-once? sst (first wv) sec (second wv))
         (define n-mar (third wv))
         (define n-med (fourth wv))
         (for ([i (in-range n-mar)])
           (define u (spawn-unit! w 2 'marine
                                  (+ 138.0 (* 0.55 (modulo i 10)))
                                  (+ 156.0 (* 0.55 (quotient i 10)))
                                  #:atk-upg upg-lvl #:arm-upg upg-lvl
                                  #:order-ab 23 #:order-tx 56.5 #:order-ty 34.5))
           (set-canary-unit-max-hp! u 55.0)
           (set-canary-unit-hp! u 55.0)
           (set-canary-unit-stim-rem-sec! u 10.0))
         (for ([m (in-range n-med)])
           (spawn-unit! w 2 'medivac (+ 140.0 (* 1.5 m)) 158.0
                        #:arm-upg upg-lvl #:order-ab 16 #:order-tx 62.0 #:order-ty 40.0))))]

    ;; -------------------------------------------------------------------------
    ;; 2. `pvp_26_tempest_and_offscreen_robo`: Stalker poke @ Nat/3rd -> 26 Tempests
    ;; -------------------------------------------------------------------------
    [(pvp_26_tempest_and_offscreen_robo)
     (when (fire-once? sst 'init sec 1.0)
       (spawn-bldg! w 2 'gateway 162.0 162.0 #:ready? #t)
       (spawn-bldg! w 2 'cybernetics-core 159.0 162.0 #:ready? #t))
     (when (fire-once? sst 'nat sec 105.0)
       (spawn-bldg! w 2 'nexus 143.5 165.5 #:ready? #t))
     ;; Stalker poke at Natural (56.5, 34.5) & 3rd (38.5, 66.5) at 3:30..5:45
     ;; pulls Mothman's camera off Main while Main Robo & Stargate finish!
     (when (fire-once? sst 'poke1 sec 210.0)
       (for ([i (in-range 4)])
         (spawn-unit! w 2 'stalker (+ 72.0 (* 0.8 i)) 40.0
                      #:order-ab 23 #:order-tx 56.5 #:order-ty 34.5)))
     (when (fire-once? sst 'poke2 sec 285.0)
       (spawn-bldg! w 2 'nexus 161.5 133.5 #:ready? #t)
       (spawn-bldg! w 2 'stargate 164.0 158.0 #:ready? #t)
       (spawn-bldg! w 2 'stargate 160.0 158.0 #:ready? #t)
       (spawn-bldg! w 2 'fleet-beacon 156.0 158.0 #:ready? #t)
       (for ([i (in-range 4)])
         (spawn-unit! w 2 'stalker (+ 52.0 (* 0.8 i)) 74.0
                      #:order-ab 23 #:order-tx 38.5 #:order-ty 66.5))
       (spawn-unit! w 2 'oracle 64.0 52.0 #:order-ab 23 #:order-tx 56.5 #:order-ty 34.5))
     ;; Tempest waves building up to 26 Tempests (revealed on outer corridor so OWM tracks air-fleet!)
     (define twaves
       '((tw1 400.0 6  112.0 112.0)
         (tw2 500.0 7  104.0 100.0)
         (tw3 600.0 7   94.0  86.0)
         (tw4 700.0 6   84.0  72.0)))
     (for ([tw (in-list twaves)])
       (when (fire-once? sst (first tw) sec (second tw))
         (when (= (second tw) 400.0)
           (spawn-bldg! w 2 'nexus 117.5 161.5 #:ready? #t))
         (for ([i (in-range (third tw))])
           (define tu
             (spawn-unit! w 2 'tempest
                          (+ (fourth tw) (* 1.2 (modulo i 4)))
                          (+ (fifth tw) (* 1.2 (quotient i 4)))
                          #:atk-upg 2 #:arm-upg 1
                          #:order-ab 23 #:order-tx 56.5 #:order-ty 34.5))
           ;; Ensure forward Tempests are spotted on radar/vision like Canary #12
           (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag tu) (+ frame 900)))))]

    ;; -------------------------------------------------------------------------
    ;; 3. `tvt_8base_siege_tank_line`: Terran vs 16..24 Sieged Tanks + Marines
    ;; -------------------------------------------------------------------------
    [(tvt_8base_siege_tank_line)
     (when (fire-once? sst 'init sec 1.0)
       (spawn-bldg! w 2 'barracks 162.0 162.0 #:ready? #t)
       (spawn-bldg! w 2 'factory 158.0 162.0 #:ready? #t))
     (when (fire-once? sst 'nat sec 105.0)
       (spawn-bldg! w 2 'orbital-command 143.5 165.5 #:ready? #t))
     ;; Entrenched 13t Sieged Tank arc across mid-enemy corridor (118..134, 118..134)
     (when (fire-once? sst 'line1 sec 260.0)
       (spawn-bldg! w 2 'planetary-fortress 161.5 133.5 #:ready? #t)
       (for ([i (in-range 6)])
         (define tk (spawn-unit! w 2 'siege-tank-sieged
                                 (+ 124.0 (* 2.2 i)) (- 132.0 (* 1.4 i))
                                 #:atk-upg 1 #:arm-upg 1 #:order-ab 18))
         (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag tk) (+ frame 2400)))
       (for ([m (in-range 16)])
         (spawn-unit! w 2 'marine (+ 120.0 (* 0.6 m)) 124.0 #:atk-upg 1 #:order-ab 18)))
     (when (fire-once? sst 'line2 sec 440.0)
       (spawn-bldg! w 2 'planetary-fortress 117.5 161.5 #:ready? #t)
       (for ([i (in-range 6)])
         (define tk (spawn-unit! w 2 'siege-tank-sieged
                                 (+ 118.0 (* 2.2 i)) (- 128.0 (* 1.4 i))
                                 #:atk-upg 2 #:arm-upg 2 #:order-ab 18))
         (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag tk) (+ frame 2400)))
       (for ([m (in-range 16)])
         (spawn-unit! w 2 'marine (+ 116.0 (* 0.6 m)) 120.0 #:atk-upg 2 #:order-ab 18)))
     (when (fire-once? sst 'line3 sec 600.0)
       (for ([i (in-range 6)])
         (define tk (spawn-unit! w 2 'siege-tank-sieged
                                 (+ 114.0 (* 2.2 i)) (- 124.0 (* 1.4 i))
                                 #:atk-upg 3 #:arm-upg 2 #:order-ab 18))
         (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag tk) (+ frame 2400))))]

    ;; -------------------------------------------------------------------------
    ;; 4. `pvt_proxy_concussive_marauder`: P & T vs 2-Rax Proxy Concussive Marauder
    ;; -------------------------------------------------------------------------
    [(pvt_proxy_concussive_marauder)
     (when (fire-once? sst 'proxy sec 55.0)
       (set-canary-world-enemy-upgrades! w '(concussive-shells))
       (define r1 (spawn-bldg! w 2 'barracks 76.0 46.0 #:ready? #t))
       (define r2 (spawn-bldg! w 2 'barracks 76.0 50.0 #:ready? #t))
       (spawn-bldg! w 2 'barracks-techlab 78.5 45.5 #:ready? #t)
       (spawn-bldg! w 2 'barracks-techlab 78.5 49.5 #:ready? #t)
       (set-canary-bldg-ever-seen-by-ally?! r1 #t)
       (set-canary-bldg-ever-seen-by-ally?! r2 #t))
     ;; Continuous 2-Rax Concussive Marauder waves from 2:45 (165s) through 4:35 (275s)
     (for ([widx (in-range 6)])
       (define tsec (+ 165.0 (* 22.0 widx)))
       (when (fire-once? sst (string->symbol (format "mar-~a" widx)) sec tsec)
         (define cnt 2)
         (for ([k (in-range cnt)])
           (spawn-unit! w 2 'marauder (+ 73.0 (* 0.8 k)) 46.0
                        #:order-ab 23 #:order-tx 36.5 #:order-ty 34.5))))]

    ;; -------------------------------------------------------------------------
    ;; 5. `zvp_early_voidray_to_tempest`: Zerg vs 3 VoidRay @ 6:30 -> Tempest + Storm
    ;; -------------------------------------------------------------------------
    [(zvp_early_voidray_to_tempest)
     (when (fire-once? sst 'init sec 1.0)
       (spawn-bldg! w 2 'gateway 162.0 162.0 #:ready? #t)
       (spawn-bldg! w 2 'cybernetics-core 159.0 162.0 #:ready? #t))
     (when (fire-once? sst 'nat sec 105.0)
       (spawn-bldg! w 2 'nexus 143.5 165.5 #:ready? #t)
       (define sg (spawn-bldg! w 2 'stargate 162.0 157.0 #:ready? #t))
       (set-canary-bldg-ever-seen-by-ally?! sg #t))
     ;; 3 Void Rays arrive at Zerg Natural/3rd at 6:30 (390s)
     (when (fire-once? sst 'vr3 sec 390.0)
       (for ([i (in-range 3)])
         (spawn-unit! w 2 'void-ray (+ 68.0 (* 1.4 i)) 44.0
                      #:atk-upg 1 #:order-ab 23 #:order-tx 56.5 #:order-ty 34.5)))
     ;; Transition to Fleet Beacon + Tempests + High Templar Psi Storm hazards
     (when (fire-once? sst 'fb sec 455.0)
       (spawn-bldg! w 2 'nexus 161.5 133.5 #:ready? #t)
       (define fb (spawn-bldg! w 2 'fleet-beacon 156.0 157.0 #:ready? #t))
       (set-canary-bldg-ever-seen-by-ally?! fb #t))
     (for ([tw (in-list '((t1 520.0 5) (t2 610.0 6) (t3 700.0 6)))])
       (when (fire-once? sst (first tw) sec (second tw))
         (for ([i (in-range (third tw))])
           (define tu
             (spawn-unit! w 2 'tempest (+ 102.0 (* 1.3 i)) (+ 98.0 (* 0.8 i))
                          #:atk-upg 2 #:arm-upg 1
                          #:order-ab 23 #:order-tx 44.5 #:order-ty 66.5))
           (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag tu) (+ frame 900)))
         ;; Drop a hostile Psionic Storm on any clumped allied army within mid-map!
         (define ally-combat
           (filter (lambda (u)
                     (and (= (canary-unit-owner u) 1)
                          (> (canary-unit-hp u) 0.0)
                          (not (memq (canary-unit-type u) '(drone larva egg overlord queen)))))
                   (canary-world-units w)))
         (when (>= (length ally-combat) 6)
           (define u0 (car ally-combat))
           (set-canary-world-effects!
            w (cons (canary-effect 'psi-storm 2 (canary-unit-x u0) (canary-unit-y u0) 1.5 28.0 2.86)
                    (canary-world-effects w))))))]

    ;; -------------------------------------------------------------------------
    ;; 6. `all_mass_reaper_cliff_harass`: T, P, Z vs 24 cliff-jumping Reapers
    ;; -------------------------------------------------------------------------
    [(all_mass_reaper_cliff_harass)
     (when (fire-once? sst 'init sec 35.0)
       (for ([i (in-range 3)])
         (define rb (spawn-bldg! w 2 'barracks (- 162.0 (* 3.5 i)) 162.0 #:ready? #t))
         (set-canary-bldg-ever-seen-by-ally?! rb #t)))
     (when (fire-once? sst 'nat sec 150.0)
       (spawn-bldg! w 2 'orbital-command 143.5 165.5 #:ready? #t))
     ;; Spawn 24 cliff-jumping Reapers arriving after cross-map travel via Main/Natural cliff ledge
     (define rwaves
       '((rw1 155.0 2)
         (rw2 205.0 3)
         (rw3 260.0 4)
         (rw4 320.0 5)
         (rw5 385.0 5)
         (rw6 450.0 5)))
     (for ([rw (in-list rwaves)])
       (when (fire-once? sst (first rw) sec (second rw))
         (for ([i (in-range (third rw))])
           (spawn-unit! w 2 'reaper (+ 38.0 (* 0.9 i)) 49.0
                        #:order-ab 23 #:order-tx 36.5 #:order-ty 35.5))))
     ;; Active Reaper cliff-jump kiting AI: when wounded (< 55% HP), jump back down the cliff
     ;; to (39.0, 51.0) to regenerate; when healthy (>= 85% HP), jump up cliff into Main!
     (for ([u (in-list (canary-world-units w))]
           #:when (and (= (canary-unit-owner u) 2)
                       (> (canary-unit-hp u) 0.0)
                       (eq? (canary-unit-type u) 'reaper)))
       (define hpf (/ (canary-unit-hp u) (max 1.0 (canary-unit-max-hp u))))
       (cond
         [(< hpf 0.55)
          (set-canary-unit-order-ab-id! u 16)
          (set-canary-unit-order-tx! u 39.0)
          (set-canary-unit-order-ty! u 51.0)]
         [(>= hpf 0.85)
          (set-canary-unit-order-ab-id! u 23)
          (set-canary-unit-order-tx! u 36.5)
          (set-canary-unit-order-ty! u 35.5)]))]

    ;; -------------------------------------------------------------------------
    ;; 7. `all_scout_peel_and_poke_harvest_parity`: Circling lone scout + pokes
    ;; -------------------------------------------------------------------------
    [(all_scout_peel_and_poke_harvest_parity)
     (define erace (canary-world-enemy-race w))
     (when (fire-once? sst 'init sec 1.0)
       (case erace
         [(Zerg)    (spawn-bldg! w 2 'spawning-pool 162.0 162.0 #:ready? #t)]
         [(Terran)  (spawn-bldg! w 2 'barracks 162.0 162.0 #:ready? #t)]
         [else      (spawn-bldg! w 2 'gateway 162.0 162.0 #:ready? #t)
                    (spawn-bldg! w 2 'cybernetics-core 159.0 162.0 #:ready? #t)]))
     (when (fire-once? sst 'enat sec 105.0)
       (define nth (case erace [(Zerg) 'hatchery] [(Terran) 'orbital-command] [else 'nexus]))
       (spawn-bldg! w 2 nth 143.5 165.5 #:ready? #t))
     (when (fire-once? sst 'e3rd sec 240.0)
       (define nth (case erace [(Zerg) 'hatchery] [(Terran) 'orbital-command] [else 'nexus]))
       (spawn-bldg! w 2 nth 161.5 133.5 #:ready? #t))
     ;; 1:00..2:30 (60s..150s): 1 passive enemy worker scout circles Main mineral/tech pocket
     (when (fire-once? sst 'lone-scout sec 60.0)
       (define wsym (case erace [(Zerg) 'drone] [(Terran) 'scv] [else 'probe]))
       (define su (spawn-unit! w 2 wsym 38.0 34.0 #:order-ab 16 #:order-tx 27.0 #:order-ty 37.0))
       (hash-set! sst 'scout-tag (canary-unit-tag su))
       (hash-set! sst 'scout-wp-idx 0))
     (define sw-tag (hash-ref sst 'scout-tag 0))
     (when (> sw-tag 0)
       (define sw (findf (lambda (u) (and (= (canary-unit-tag u) sw-tag) (> (canary-unit-hp u) 0.0)))
                         (canary-world-units w)))
       (when sw
         (cond
           [(< sec 150.0)
            (define wps '#((27.0 . 37.0) (37.0 . 39.0) (39.0 . 27.0) (27.0 . 27.0)))
            (define idx (modulo (hash-ref sst 'scout-wp-idx 0) 4))
            (define wp (vector-ref wps idx))
            (when (<= (dist2d (canary-unit-x sw) (canary-unit-y sw) (car wp) (cdr wp)) 1.8)
              (define nidx (modulo (add1 idx) 4))
              (define nwp (vector-ref wps nidx))
              (hash-set! sst 'scout-wp-idx nidx)
              (set-canary-unit-order-ab-id! sw 16)
              (set-canary-unit-order-tx! sw (car nwp))
              (set-canary-unit-order-ty! sw (cdr nwp)))]
           [else
            (set-canary-unit-order-ab-id! sw 16)
            (set-canary-unit-order-tx! sw 165.0)
            (set-canary-unit-order-ty! sw 165.0)])))
     ;; 7:00..9:00 (420s..540s): single-enemy outer-base pokes at Natural & 3rd
     (define psym (case erace [(Zerg) 'zergling] [(Terran) 'marine] [else 'adept]))
     (for ([pk (in-list '((pk1 420.0 56.5 34.5) (pk2 465.0 38.5 66.5) (pk3 505.0 56.5 34.5)))])
       (when (fire-once? sst (first pk) sec (second pk))
         (spawn-unit! w 2 psym (+ (third pk) 9.0) (+ (fourth pk) 6.0)
                      #:order-ab 23 #:order-tx (third pk) #:order-ty (fourth pk))))]

    ;; -------------------------------------------------------------------------
    ;; 8. `zvz_roach_safe_pocket_and_weapons_on`: ZvZ Roach choke + Tank/Bio
    ;; -------------------------------------------------------------------------
    [(zvz_roach_safe_pocket_and_weapons_on)
     (cond
       [(eq? (canary-world-enemy-race w) 'Zerg)
        (when (fire-once? sst 'init sec 1.0)
          (define sp (spawn-bldg! w 2 'spawning-pool 162.0 162.0 #:ready? #t))
          (define rw (spawn-bldg! w 2 'roach-warren 158.0 162.0 #:ready? #t))
          (set-canary-bldg-ever-seen-by-ally?! sp #t)
          (set-canary-bldg-ever-seen-by-ally?! rw #t))
        (when (fire-once? sst 'nat sec 95.0)
          (define nh (spawn-bldg! w 2 'hatchery 143.5 165.5 #:ready? #t))
          (set-canary-bldg-ever-seen-by-ally?! nh #t))
        ;; Overlord pillar scout spots enemy Roach wall/staging continuously (#5177707 repro)
        (when (fire-once? sst 'scout-roaches sec 105.0)
          (for ([i (in-range 5)])
            (define sr (spawn-unit! w 2 'roach (+ 142.0 (* 0.8 i)) 162.5 #:order-ab 18))
            (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag sr) (+ frame 9500))))
        ;; 2-base Roach timing waves pushing Natural choke (#5177707 repro)
        (for ([rwv (in-list '((rw1 240.0 6) (rw2 292.0 7) (rw3 345.0 7) (rw4 400.0 8) (rw5 455.0 8) (rw6 510.0 8) (rw7 565.0 8)))])
          (when (fire-once? sst (first rwv) sec (second rwv))
            (for ([i (in-range (third rwv))])
              (define ru (spawn-unit! w 2 'roach (+ 92.0 (* 0.85 i)) (+ 58.0 (* 0.45 (modulo i 3)))
                                      #:atk-upg (if (>= sec 340.0) 1 0)
                                      #:order-ab 23 #:order-tx 56.5 #:order-ty 34.5))
              (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag ru) (+ frame 1200)))))]
       [else
        ;; Engaged Siege Tank + Bio contact (#5178463 repro)
        (when (fire-once? sst 'init sec 1.0)
          (set-canary-world-enemy-upgrades! w '(stimpack combat-shield))
          (spawn-bldg! w 2 'barracks 162.0 162.0 #:ready? #t)
          (spawn-bldg! w 2 'factory 158.0 162.0 #:ready? #t))
        (when (fire-once? sst 'nat sec 105.0)
          (spawn-bldg! w 2 'orbital-command 143.5 165.5 #:ready? #t))
        (for ([twv (in-list '((tb1 270.0 2 8) (tb2 355.0 2 10)))])
          (when (fire-once? sst (first twv) sec (second twv))
            (for ([k (in-range (third twv))])
              (define tk (spawn-unit! w 2 'siege-tank-sieged (+ 66.0 (* 1.8 k)) 37.5
                                      #:atk-upg 1 #:order-ab 18))
              (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag tk) (+ frame 1200)))
            (for ([m (in-range (fourth twv))])
              (spawn-unit! w 2 'marine (+ 63.0 (* 0.6 m)) 36.5
                           #:atk-upg 1 #:order-ab 23 #:order-tx 56.5 #:order-ty 34.5))))])]

    ;; -------------------------------------------------------------------------
    ;; 9. `pvp_robo_headroom_gs_nova_and_recall`: #5178582 full PvP repro
    ;; -------------------------------------------------------------------------
    [(pvp_robo_headroom_gs_nova_and_recall)
     (when (fire-once? sst 'init sec 1.0)
       (spawn-bldg! w 2 'gateway 162.0 162.0 #:ready? #t)
       (spawn-bldg! w 2 'cybernetics-core 159.0 162.0 #:ready? #t)
       (spawn-bldg! w 2 'robotics-facility 162.0 158.0 #:ready? #t)
       (spawn-bldg! w 2 'robotics-bay 158.0 158.0 #:ready? #t)
       ;; Mid-corridor Stalker screen denies early Probe scout so eB stays <= 1
       (spawn-unit! w 2 'stalker 132.0 132.0 #:order-ab 18)
       (spawn-unit! w 2 'stalker 134.0 132.0 #:order-ab 18))
     (when (fire-once? sst 'hidden-enat sec 185.0)
       (spawn-bldg! w 2 'nexus 143.5 165.5 #:ready? #t))
     ;; Stress >450G float + tight minerals as soon as RoboticsFacility finishes (#5178582 295..440s)
     (when (and (not (hash-ref sst 'robo-450g-stressed #f))
                (for/or ([b (in-list (canary-world-buildings w))])
                  (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                       (>= (canary-bldg-build-progress b) 1.0)
                       (eq? (canary-bldg-type b) 'robotics-facility))))
       (hash-set! sst 'robo-450g-stressed #t)
       (set-canary-world-gas! w (max 485 (canary-world-gas w)))
       (set-canary-world-minerals! w (min 240 (canary-world-minerals w))))
     ;; Re-top >450G once Immortal #1 finishes so Immortal #2 also queues under >450G
     (when (and (not (hash-ref sst 'robo-450g-stressed-2 #f))
                (>= (hash-ref (canary-world-produced-counts w) 'immortal 0) 1))
       (hash-set! sst 'robo-450g-stressed-2 #t)
       (set-canary-world-gas! w (max 475 (canary-world-gas w))))
     ;; 5:35 (335s): Sentry Guardian Shield > Hallucination + Disruptor Nova forward steering
     (when (fire-once? sst 'gs-nova-poke sec 335.0)
       (unless (for/or ([b (in-list (canary-world-buildings w))])
                 (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                      (eq? (canary-bldg-type b) 'robotics-bay)))
         (spawn-bldg! w 1 'robotics-bay 35.0 35.0 #:ready? #t))
       (for ([k (in-range 2)])
         (define su (spawn-unit! w 1 'sentry (+ 58.0 (* 0.8 k)) 36.0))
         (set-canary-unit-energy! su 95.0))
       (spawn-unit! w 1 'disruptor 57.5 35.5)
       (for ([au (in-list (canary-world-units w))]
             #:when (and (= (canary-unit-owner au) 1) (> (canary-unit-hp au) 0.0)
                         (memq (canary-unit-type au) '(stalker immortal zealot adept sentry))))
         (set-canary-unit-x! au (+ 58.0 (* 0.5 (modulo (canary-unit-tag au) 4))))
         (set-canary-unit-y! au (+ 36.0 (* 0.5 (modulo (canary-unit-tag au) 3))))
         (set-canary-unit-z! au (world-z-at w (canary-unit-x au) (canary-unit-y au))))
       (spawn-unit! w 2 'colossus 65.5 39.5 #:order-ab 23 #:order-tx 58.0 #:order-ty 36.0)
       (for ([i (in-range 5)])
         (spawn-unit! w 2 'stalker (+ 64.5 (* 0.7 i)) 38.8 #:order-ab 23 #:order-tx 58.0 #:order-ty 36.0)))
     ;; Enemy PvP clump kites 3.0t laterally when Purification Nova launches so active Nova steering fires
     (when (and (not (hash-ref sst 'enemy-dodged-nova #f))
                (for/or ([u (in-list (canary-world-units w))])
                  (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0)
                       (eq? (canary-unit-type u) 'disruptor-phased))))
       (hash-set! sst 'enemy-dodged-nova #t)
       (for ([eu (in-list (canary-world-units w))]
             #:when (and (= (canary-unit-owner eu) 2) (> (canary-unit-hp eu) 0.0)
                         (<= (dist2d (canary-unit-x eu) (canary-unit-y eu) 65.5 39.0) 6.0)))
         (set-canary-unit-x! eu (min 68.5 (+ (canary-unit-x eu) 1.0)))
         (set-canary-unit-y! eu (+ (canary-unit-y eu) 2.8))))
     ;; 6:38 (398s): Deep expeditionary army (>40t out, <0.45x outnumbered) triggers CG 4 Home Nexus Recall (3757)
     (when (fire-once? sst 'recall-ambush sec 398.0)
       (for ([eu (in-list (canary-world-units w))]
             #:when (and (= (canary-unit-owner eu) 2) (> (canary-unit-hp eu) 0.0)
                         (<= (dist2d (canary-unit-x eu) (canary-unit-y eu) 56.5 34.5) 30.0)))
         (set-canary-unit-hp! eu 0.0))
       (for ([b (in-list (canary-world-buildings w))]
             #:when (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                         (eq? (canary-bldg-type b) 'nexus)
                         (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) 32.5 32.5) 10.0)))
         (set-canary-bldg-energy! b (max 70.0 (canary-bldg-energy b))))
       (for ([nu (in-list (canary-world-units w))]
             #:when (and (= (canary-unit-owner nu) 1) (eq? (canary-unit-type nu) 'disruptor-phased)))
         (set-canary-unit-hp! nu 0.0))
       (for ([k (in-range 3)])
         (spawn-unit! w 1 'immortal (+ 111.5 (* 0.7 k)) 112.0))
       (for ([au (in-list (canary-world-units w))]
             #:when (and (= (canary-unit-owner au) 1) (> (canary-unit-hp au) 0.0)
                         (memq (canary-unit-type au) '(stalker immortal zealot adept sentry))))
         (set-canary-unit-x! au (+ 111.2 (* 0.5 (modulo (canary-unit-tag au) 4))))
         (set-canary-unit-y! au (+ 111.5 (* 0.5 (modulo (canary-unit-tag au) 3))))
         (set-canary-unit-z! au (world-z-at w (canary-unit-x au) (canary-unit-y au))))
       (for ([i (in-range 18)])
         (define cu (spawn-unit! w 2 'colossus (+ 120.5 (* 0.45 i)) 116.5 #:order-ab 18))
         (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag cu) (+ frame 600)))
       (for ([i (in-range 16)])
         (define su (spawn-unit! w 2 'stalker (+ 119.8 (* 0.4 i)) 115.5 #:order-ab 18))
         (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag su) (+ frame 600))))]

    ;; -------------------------------------------------------------------------
    ;; 10. `proxy_4gate_adept_cancel_uproot_and_rocks`: #5178523 + #5178517 + Pro ports
    ;; -------------------------------------------------------------------------
    [(proxy_4gate_adept_cancel_uproot_and_rocks)
     (cond
       [(eq? (canary-world-subrun-id w) 'pvt_proxy_4gate_and_adept_cancel)
        (when (fire-once? sst 'init sec 1.0)
          (spawn-bldg! w 2 'barracks 162.0 162.0 #:ready? #t))
        ;; At 172s: after proxy 4-Gate completes, test Adept Phase Shift (2544) + CG 2594 cancel
        (when (fire-once? sst 'adept-setup sec 172.0)
          (set-rt-cheese-mode?! (canary-world-runtime w) #f)
          (for ([au (in-list (canary-world-units w))]
                #:when (and (= (canary-unit-owner au) 1) (> (canary-unit-hp au) 0.0)
                            (eq? (canary-unit-type au) 'zealot)))
            (set-canary-unit-hp! au 0.0))
          (for ([k (in-range 4)])
            (spawn-unit! w 1 'adept (+ 97.5 (* 0.5 k)) (+ 98.0 (* 0.3 k))))
          (for ([m (in-range 4)])
            (define mu (spawn-unit! w 2 'marine (+ 106.5 (* 0.5 m)) 106.5 #:order-ab 18))
            (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag mu) (+ frame 900))))
        ;; When shade reaches age >= 92f (before 116..152f terminal window), camp shade with heavy Tanks
        ;; and shift 2 CG-bound parent Adepts 15t back so 2594 fires via CG hotkey!
        (when (not (hash-ref sst 'shade-camped #f))
          (define mature-sh
            (findf (lambda (u)
                     (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0)
                          (eq? (canary-unit-type u) 'adept-phase-shift)
                          (>= (- frame (canary-unit-spawn-frame u)) 92)))
                   (canary-world-units w)))
          (when mature-sh
            (hash-set! sst 'shade-camped #t)
            (define sx (canary-unit-x mature-sh))
            (define sy (canary-unit-y mature-sh))
            (for ([k (in-range 5)])
              (define tk (spawn-unit! w 2 'siege-tank-sieged (+ sx 2.5 (* 0.6 k)) (+ sy 2.5) #:order-ab 18))
              (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag tk) (+ frame 600)))
            (define adepts
              (filter (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0)
                                       (eq? (canary-unit-type u) 'adept)))
                      (canary-world-units w)))
            (for ([au (in-list (take adepts (min 2 (length adepts))))] [idx (in-naturals 0)])
              (set-canary-unit-x! au (+ 82.0 (* 0.6 idx)))
              (set-canary-unit-y! au 82.0)
              (set-canary-unit-z! au (world-z-at w (canary-unit-x au) (canary-unit-y au))))))]
       [else
        (when (fire-once? sst 'init sec 1.0)
          (spawn-bldg! w 1 'spine-crawler 36.0 35.0 #:ready? #t)
          (spawn-unit! w 3 'xelnaga-tower 74.0 58.0)
          (define rk (spawn-unit! w 3 'destructible-rock 63.5 39.5))
          (set-canary-unit-hp! rk 180.0))
        (when (fire-once? sst 'enat sec 90.0)
          (define nh (spawn-bldg! w 2 'hatchery 143.5 165.5 #:ready? #t))
          (define sp (spawn-bldg! w 2 'spawning-pool 162.0 162.0 #:ready? #t))
          (set-canary-bldg-ever-seen-by-ally?! nh #t)
          (set-canary-bldg-ever-seen-by-ally?! sp #t))])]

    ;; -------------------------------------------------------------------------
    ;; 11. `zvt_200cap_antilift_and_creep_retry`: #5180759 + #5180696 + #5181036
    ;; -------------------------------------------------------------------------
    [(zvt_200cap_antilift_and_creep_retry)
     (when (fire-once? sst 'init sec 1.0)
       (spawn-bldg! w 2 'barracks 162.0 162.0 #:ready? #t)
       (spawn-bldg! w 2 'factory 158.0 162.0 #:ready? #t))
     ;; (b) #5180696: Spawn ready frontier burrowed tumor on Natural creep at 95s and arm 1st-1733 drop
     (when (fire-once? sst 'arm-tumor-reject sec 95.0)
       (unless (for/or ([b (in-list (canary-world-buildings w))])
                 (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                      (memq (canary-bldg-type b) '(hatchery lair hive))
                      (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) 56.5 34.5) 8.0)))
         (spawn-bldg! w 1 'hatchery 56.5 34.5 #:ready? #t))
       (refresh-creep-grid! w)
       (define tb (spawn-bldg! w 1 'creep-tumor-burrowed 62.5 36.5 #:ready? #t))
       (set-canary-bldg-tumor-cd-sec! tb 0.0)
       (hash-set! sst 'inject-1733-reject-tag (canary-bldg-tag tb)))
     ;; (c) #5181036: At 185s, test Overseer clamp behind front_ally + 0.5t near Widow Mines + Vikings + Turret
     (when (fire-once? sst 'overseer-mine-viking sec 185.0)
       (define mt (spawn-bldg! w 2 'missile-turret 164.0 164.0 #:ready? #t))
       (set-canary-bldg-ever-seen-by-ally?! mt #t)
       (for ([k (in-range 8)])
         (spawn-unit! w 1 'roach (+ 60.0 (* 0.5 k)) 40.0))
       (spawn-unit! w 1 'overseer 55.0 37.0)
       (spawn-unit! w 1 'overseer 54.0 36.5)
       (for ([k (in-range 2)])
         (define wm (spawn-unit! w 2 'widow-mine-burrowed (+ 71.5 (* 1.2 k)) 44.5 #:order-ab 18))
         (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag wm) (+ frame 600)))
       (for ([k (in-range 2)])
         (define vk (spawn-unit! w 2 'viking-fighter (+ 73.0 (* 1.2 k)) 45.5 #:order-ab 18))
         (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag vk) (+ frame 600))))
     ;; (a) #5180759: At 362s (f >= 8064), clear all enemy ground buildings/units, max Zerg at 200/200
     ;; pure-ground supply (0 Corruptors/Mutalisks, Spire ready), and park lone FactoryFlying in dead air!
     (when (fire-once? sst 'lock-200-corner-float sec 362.0)
       (for ([eb (in-list (canary-world-buildings w))] #:when (= (canary-bldg-owner eb) 2))
         (set-canary-bldg-hp! eb 0.0))
       (for ([eu (in-list (canary-world-units w))] #:when (= (canary-unit-owner eu) 2))
         (set-canary-unit-hp! eu 0.0))
       (unless (ally-has-prereq? w 'lair)
         (spawn-bldg! w 1 'lair 32.5 36.5 #:ready? #t))
       (unless (ally-has-prereq? w 'spire)
         (spawn-bldg! w 1 'spire 28.5 34.5 #:ready? #t))
       (refresh-creep-grid! w)
       (for ([au (in-list (canary-world-units w))]
             #:when (and (= (canary-unit-owner au) 1)
                         (memq (canary-unit-type au) '(mutalisk corruptor brood-lord egg))))
         (set-canary-unit-hp! au 0.0))
       (for ([_ (in-range 24)]) (spawn-unit! w 1 'overlord 34.0 34.0))
       (define cur-drones
         (count (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0) (eq? (canary-unit-type u) 'drone)))
                (canary-world-units w)))
       (for ([i (in-range (max 0 (- 54 cur-drones)))])
         (spawn-unit! w 1 'drone (+ 31.0 (* 0.25 (modulo i 8))) (+ 31.0 (* 0.25 (quotient i 8)))))
       (let fill-200 ()
         (define-values (su _sc) (recompute-ally-supply w))
         (cond
           [(<= (- 200 su) 0) (void)]
           [(>= (- 200 su) 2) (spawn-unit! w 1 'roach 166.0 166.0) (fill-200)]
           [else (spawn-unit! w 1 'zergling 167.0 167.0) (spawn-unit! w 1 'zergling 167.5 167.5)]))
       (spawn-unit! w 1 'overseer 166.5 166.5)
       (for ([k (in-range 8)]) (spawn-unit! w 1 'larva (+ 31.0 (* 0.4 k)) 30.0))
       (set-canary-world-minerals! w (max 2200 (canary-world-minerals w)))
       (set-canary-world-gas! w (max 1100 (canary-world-gas w)))
       (define ff (spawn-bldg! w 2 'factory-flying 192.0 192.0 #:ready? #t))
       (set-canary-bldg-flying?! ff #t)
       (set-canary-bldg-hp! ff 280.0)
       (set-canary-bldg-ever-seen-by-ally?! ff #f)
       (define-values (su200 sc200) (recompute-ally-supply w))
       (hash-set! sst 'antilift-initial-supply su200)
       (hash-set! sst 'antilift-initial-cap sc200)
       (hash-set! sst 'antilift-pre-flyers
                  (+ (hash-ref (canary-world-produced-counts w) 'corruptor 0)
                     (hash-ref (canary-world-produced-counts w) 'mutalisk 0)))
       (hash-set! sst 'antilift-locked-200-initialized #t)
       (hash-set! sst 'corner-factory-flying-tag (canary-bldg-tag ff)))]

    ;; -------------------------------------------------------------------------
    ;; 12. `tvt_deepfog_upgs_reland_and_protoss_perf`: #5180723 + #5180609 + #5180030
    ;; -------------------------------------------------------------------------
    [(tvt_deepfog_upgs_reland_and_protoss_perf)
     (cond
       [(eq? (canary-world-subrun-id w) 'tvt_deepfog_upgs_and_reland)
        ;; (a1) Deep-fog 1-base 2-gas Terran seen early, expansion pads kept unscouted past f >= 8000
        (when (fire-once? sst 'init sec 1.0)
          (define em (findf (lambda (b) (and (= (canary-bldg-owner b) 2) (eq? (canary-bldg-type b) 'command-center)))
                            (canary-world-buildings w)))
          (when em (set-canary-bldg-ever-seen-by-ally?! em #t))
          (define rf1 (spawn-bldg! w 2 'refinery 161.0 172.0 #:ready? #t))
          (define rf2 (spawn-bldg! w 2 'refinery 172.0 161.0 #:ready? #t))
          (define rx1 (spawn-bldg! w 2 'barracks 162.0 162.0 #:ready? #t))
          (set-canary-bldg-ever-seen-by-ally?! rf1 #t)
          (set-canary-bldg-ever-seen-by-ally?! rf2 #t)
          (set-canary-bldg-ever-seen-by-ally?! rx1 #t)
          ;; Mid-map screen prevents early worker/Reaper scouts from reaching enemy Nat/3rd pads
          (spawn-unit! w 2 'siege-tank-sieged 122.0 122.0 #:order-ab 18)
          (for ([i (in-range 4)])
            (spawn-unit! w 2 'marine (+ 118.0 (* 0.8 i)) 118.0 #:order-ab 18)))
        ;; (a2) Blocked BarracksFlying at 150s re-solves land-xy + emits LAND (3678)
        (when (fire-once? sst 'spawn-blocked-rax-fly sec 150.0)
          (define frx (spawn-bldg! w 1 'barracks 35.5 35.5 #:ready? #t))
          (set-canary-bldg-flying?! frx #t)
          (hash-set! sst 'reland-test-rax-tag (canary-bldg-tag frx)))
        ;; (a3) Pin Terran on 2 saturated bases (48w, EBay + Armory ready) under defend-rush pressure
        (when (fire-once? sst 'pin-2base-defend-rush sec 245.0)
          (for ([b (in-list (canary-world-buildings w))]
                #:when (and (= (canary-bldg-owner b) 1)
                            (memq (canary-bldg-type b) '(command-center orbital-command planetary-fortress))
                            (> (dist2d (canary-bldg-x b) (canary-bldg-y b) 32.5 32.5) 12.0)
                            (> (dist2d (canary-bldg-x b) (canary-bldg-y b) 56.5 34.5) 12.0)))
            (set-canary-bldg-hp! b 0.0))
          (unless (for/or ([b (in-list (canary-world-buildings w))])
                    (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                         (memq (canary-bldg-type b) '(command-center orbital-command planetary-fortress))
                         (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) 56.5 34.5) 8.0)))
            (spawn-bldg! w 1 'orbital-command 56.5 34.5 #:ready? #t))
          (unless (ally-has-prereq? w 'engineering-bay)
            (spawn-bldg! w 1 'engineering-bay 27.5 35.5 #:ready? #t))
          (unless (ally-has-prereq? w 'armory)
            (spawn-bldg! w 1 'armory 27.5 31.5 #:ready? #t))
          (for ([k (in-range 8)]) (spawn-bldg! w 1 'supply-depot (+ 22.0 (* 2.2 k)) 22.0 #:ready? #t))
          (define cur-scvs
            (count (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0) (eq? (canary-unit-type u) 'scv)))
                   (canary-world-units w)))
          (for ([i (in-range (max 0 (- 48 cur-scvs)))])
            (spawn-unit! w 1 'scv (+ 54.5 (* 0.3 (modulo i 8))) (+ 33.5 (* 0.3 (quotient i 8)))))
          (for ([i (in-range 10)]) (spawn-unit! w 1 'marine (+ 57.0 (* 0.4 i)) 36.0))
          (for ([i (in-range 3)]) (spawn-unit! w 1 'siege-tank-sieged (+ 55.0 (* 1.2 i)) 37.0))
          (set-canary-world-minerals! w (max 950 (canary-world-minerals w)))
          (set-canary-world-gas! w (max 480 (canary-world-gas w)))
          (for ([i (in-range 5)])
            (define tk (spawn-unit! w 2 'siege-tank-sieged (+ 76.5 (* 1.2 i)) 45.5 #:order-ab 18))
            (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag tk) (+ frame 2200)))
          (for ([i (in-range 12)])
            (define mu (spawn-unit! w 2 'marine (+ 75.5 (* 0.5 i)) 44.5 #:order-ab 18))
            (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag mu) (+ frame 2200))))]
       [else
        ;; (b) #5180030 peaceful Pool-first (29s Pool + 77s Nat, 0 Lings) -> #5180609 8-base Protoss <12ms + Prism 913
        (when (fire-once? sst 'pool-first sec 29.0)
          (define em (findf (lambda (b) (and (= (canary-bldg-owner b) 2) (eq? (canary-bldg-type b) 'hatchery)))
                            (canary-world-buildings w)))
          (when em (set-canary-bldg-ever-seen-by-ally?! em #t))
          (define sp (spawn-bldg! w 2 'spawning-pool 162.0 162.0 #:ready? #f #:build-frames 1040))
          (set-canary-bldg-ever-seen-by-ally?! sp #t))
        (when (fire-once? sst 'peaceful-nat sec 77.0)
          (define nh (spawn-bldg! w 2 'hatchery 143.5 165.5 #:ready? #f #:build-frames 1600))
          (set-canary-bldg-ever-seen-by-ally?! nh #t))
        ;; At 205s: transition to 8-base late-game Protoss (3500M/1500G, 12 WGs, combat WarpPrism carrying 2 Immortals)
        (when (fire-once? sst 'protoss-8base-perf-and-prism sec 205.0)
          (set-rt-cheese-mode?! (canary-world-runtime w) #f)
          (set-canary-world-researched-upgrades!
           w '(warp-gate-research charge blink psi-storm protoss-ground-weapons-1 protoss-ground-armor-1))
          (for ([pt (in-list PLAYER-BASE-SITES)])
            (unless (for/or ([b (in-list (canary-world-buildings w))])
                      (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                           (eq? (canary-bldg-type b) 'nexus)
                           (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) (car pt) (cdr pt)) 6.0)))
              (spawn-bldg! w 1 'nexus (car pt) (cdr pt) #:ready? #t))
            (spawn-bldg! w 1 'pylon (+ (car pt) 4.5) (+ (cdr pt) 2.5) #:ready? #t)
            (spawn-bldg! w 1 'pylon (- (car pt) 2.5) (+ (cdr pt) 4.5) #:ready? #t))
          (for ([k (in-range 12)])
            (spawn-bldg! w 1 'warp-gate (+ 24.5 (* 3.2 (modulo k 4))) (+ 24.5 (* 3.2 (quotient k 4))) #:ready? #t))
          (for ([ts (in-list '((cybernetics-core 39.5 29.5) (forge 39.5 33.5) (twilight-council 39.5 37.5)
                               (templar-archive 29.5 40.5) (robotics-facility 34.5 40.5) (robotics-bay 25.5 40.5)))])
            (unless (ally-has-prereq? w (first ts))
              (spawn-bldg! w 1 (first ts) (second ts) (third ts) #:ready? #t)))
          (define cur-probes
            (count (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0) (eq? (canary-unit-type u) 'probe)))
                   (canary-world-units w)))
          (for ([i (in-range (max 0 (- 70 cur-probes)))])
            (define bp (list-ref PLAYER-BASE-SITES (modulo i 8)))
            (spawn-unit! w 1 'probe (+ (car bp) 1.5) (+ (cdr bp) 1.5)))
          (for ([i (in-range 10)]) (spawn-unit! w 1 'stalker (+ 114.0 (* 0.5 i)) 114.0))
          (for ([i (in-range 6)]) (spawn-unit! w 1 'zealot (+ 116.0 (* 0.5 i)) 116.0))
          (define prm (spawn-unit! w 1 'warp-prism 113.0 113.0))
          (define im1 (spawn-unit! w 1 'immortal 113.0 113.0))
          (define im2 (spawn-unit! w 1 'immortal 113.0 113.0))
          (set-canary-unit-in-bunker-tag! im1 (canary-unit-tag prm))
          (set-canary-unit-in-bunker-tag! im2 (canary-unit-tag prm))
          (for ([i (in-range 12)])
            (define er (spawn-unit! w 2 'roach (+ 121.0 (* 0.5 i)) 121.0 #:order-ab 23 #:order-tx 115.0 #:order-ty 115.0))
            (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag er) (+ frame 1500)))
          (set-canary-world-minerals! w 3500)
          (set-canary-world-gas! w 1500)
          (hash-set! sst 'protoss-8base-perf-armed #t))
        ;; Keep 3500M/1500G late-game spend stress active across 8-base perf steps
        (when (hash-ref sst 'protoss-8base-perf-armed #f)
          (set-canary-world-minerals! w (max 2500 (canary-world-minerals w)))
          (set-canary-world-gas! w (max 1000 (canary-world-gas w))))])]

    ;; -------------------------------------------------------------------------
    ;; 13. `zvp_v1parity_3hatch_lurker_burrow_and_fp8_watchtower`: #5181865 + #5181864 + #5181121
    ;; -------------------------------------------------------------------------
    [(zvp_v1parity_3hatch_lurker_burrow_and_fp8_watchtower)
     (when (fire-once? sst 'init sec 1.0)
       (spawn-unit! w 3 'xelnaga-tower 68.0 52.0)
       (spawn-bldg! w 2 'gateway 162.0 162.0 #:ready? #t)
       (spawn-bldg! w 2 'cybernetics-core 159.0 162.0 #:ready? #t))
     ;; Protoss normal 20-Nexus starts at 95s in fog of war (unseen until Overlord reaches Natural)
     (when (fire-once? sst 'enemy-nat-in-fog sec 95.0)
       (spawn-bldg! w 2 'nexus 143.5 165.5 #:ready? #f #:build-frames 1590))
     ;; (a) At 2:06..2:15: Overlord sees 2 enemy Zealots (200.0 val) on enemy's OWN half before seeing Nat Nexus
     (when (fire-once? sst 'enemy-ramp-zealots sec 126.0)
       (spawn-unit! w 1 'overlord 132.0 155.0)
       (for ([i (in-range 2)])
         (define ez (spawn-unit! w 2 'zealot (+ 136.0 (* 0.8 i)) 158.0 #:order-ab 18))
         (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag ez) (+ frame 2800))))
     ;; (b) At 248s (after 4:00 3-Hatch + >=30 Drone check): open-Evo Lurker upgrades, Bane cap, ViperConsume & CG1 Lurkers
     (when (fire-once? sst 'midgame-lurker-viper-setup sec 248.0)
       (define h0 (findf (lambda (b) (and (= (canary-bldg-owner b) 1) (memq (canary-bldg-type b) '(hatchery lair hive))))
                         (canary-world-buildings w)))
       (when h0 (set-canary-bldg-type! h0 'hive) (set-canary-bldg-max-hp! h0 2500.0) (set-canary-bldg-hp! h0 2500.0))
       (spawn-bldg! w 1 'hatchery 82.5 38.5 #:ready? #t)
       (for ([ts (in-list '((spawning-pool 28.5 34.5) (roach-warren 28.5 30.5) (baneling-nest 25.5 34.5)
                            (hydralisk-den 36.5 28.5) (lurker-den 36.5 24.5) (infestation-pit 32.5 25.5)
                            (evolution-chamber 25.5 30.5) (evolution-chamber 25.5 26.5)
                            (extractor 29.0 38.0) (extractor 53.0 38.0) (extractor 35.0 70.0)))])
         (spawn-bldg! w 1 (first ts) (second ts) (third ts) #:ready? #t))
       (refresh-creep-grid! w)
       (for ([_ (in-range 8)]) (spawn-unit! w 1 'overlord 34.0 34.0))
       (define cur-d (count (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0) (eq? (canary-unit-type u) 'drone)))
                            (canary-world-units w)))
       (for ([i (in-range (max 0 (- 56 cur-d)))])
         (spawn-unit! w 1 'drone (+ 55.0 (* 0.25 (modulo i 8))) (+ 33.5 (* 0.25 (quotient i 8)))))
       (set-canary-world-researched-upgrades!
        w '(metabolic-boost glial-reconstitution grooved-spines muscular-augments
            zerg-missile-weapons-1 zerg-ground-armor-1 zerg-missile-weapons-2 zerg-ground-armor-2 zerg-melee-weapons-1))
       (hash-set! sst 'pre-stalker-banelings (canary-world-banelings-morphed w))
       (for ([i (in-range 12)]) (spawn-unit! w 1 'zergling (+ 55.0 (* 0.35 (modulo i 6))) (+ 35.0 (* 0.35 (quotient i 6)))))
       (for ([i (in-range 6)]) (spawn-unit! w 1 'roach (+ 56.0 (* 0.5 i)) 35.5))
       (for ([i (in-range 6)]) (spawn-unit! w 1 'hydralisk (+ 56.0 (* 0.5 i)) 36.5))
       (define lk-cx (min 92.0 (max 28.0 (canary-world-cam-x w))))
       (define lk-cy (min 92.0 (max 28.0 (canary-world-cam-y w))))
       (define lk-tags (for/list ([i (in-range 3)]) (canary-unit-tag (spawn-unit! w 1 'lurker (+ lk-cx (* 0.6 i)) lk-cy))))
       (hash-set! sst 'zvp-lurker-tags lk-tags)
       (define vp (spawn-unit! w 1 'viper 85.0 58.0))
       (set-canary-unit-energy! vp 35.0)
       (set-canary-world-minerals! w 1500)
       (set-canary-world-gas! w 950)
       (spawn-bldg! w 2 'nexus 161.5 133.5 #:ready? #t)
       (for ([i (in-range 18)])
         (define es (spawn-unit! w 2 'stalker (+ 152.0 (* 0.45 (modulo i 6))) (+ 148.0 (* 0.45 (quotient i 6))) #:order-ab 18))
         (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag es) (+ frame 4500)))
       (for ([i (in-range 5)])
         (define ei (spawn-unit! w 2 'immortal (+ 151.0 (* 0.6 i)) 147.0 #:order-ab 18))
         (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag ei) (+ frame 4500))))
     (when (fire-once? sst 'reinforce-stalker-immortal sec 335.0)
       (for ([i (in-range 12)])
         (define es (spawn-unit! w 2 'stalker (+ 156.0 (* 0.45 (modulo i 6))) (+ 152.0 (* 0.45 (quotient i 6))) #:order-ab 18))
         (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag es) (+ frame 2500)))
       (for ([i (in-range 4)])
         (define ei (spawn-unit! w 2 'immortal (+ 155.0 (* 0.6 i)) 151.0 #:order-ab 18))
         (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag ei) (+ frame 2500))))
     (when (fire-once? sst 'reinforce-stalker-immortal-2 sec 368.0)
       (for ([i (in-range 10)])
         (define es (spawn-unit! w 2 'stalker (+ 161.0 (* 0.45 (modulo i 5))) (+ 158.0 (* 0.45 (quotient i 5))) #:order-ab 18))
         (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag es) (+ frame 2500)))
       (for ([i (in-range 4)])
         (define ei (spawn-unit! w 2 'immortal (+ 160.0 (* 0.6 i)) 157.0 #:order-ab 18))
         (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag ei) (+ frame 2500))))
     ;; At 291s: pull camera to Main, then at 296s shift CG1 Lurkers off-screen to (112, 74) with enemy ground at 5.7t -> Pass 0d 2108!
     (when (fire-once? sst 'pull-cam-main-pre-lurker sec 291.0)
       (for ([i (in-range 2)])
         (spawn-unit! w 2 'adept (+ 28.5 (* 0.6 i)) 29.0 #:order-ab 23 #:order-tx 32.5 #:order-ty 32.5)))
     (when (fire-once? sst 'offscreen-lurker-contact sec 296.0)
       (for ([lt (in-list (hash-ref sst 'zvp-lurker-tags '()))] [idx (in-naturals)])
         (define lu (findf (lambda (u) (and (= (canary-unit-tag u) lt) (> (canary-unit-hp u) 0.0))) (canary-world-units w)))
         (when lu
           (set-canary-unit-type! lu 'lurker)
           (set-canary-unit-x! lu (+ 112.0 (* 0.6 idx)))
           (set-canary-unit-y! lu 74.0)))
       (for ([i (in-range 4)])
         (define es (spawn-unit! w 2 'stalker (+ 116.2 (* 0.4 i)) 77.8 #:order-ab 18))
         (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag es) (+ frame 900))))]

    ;; -------------------------------------------------------------------------
    ;; 14. `tvt_antibc_turret_matrix_and_pvt_observer_airshare`: #5181131 + #5181132 + #5181135
    ;; -------------------------------------------------------------------------
    [(tvt_antibc_turret_matrix_and_pvt_observer_airshare)
     (case (canary-world-subrun-id w)
       [(tvt_antibc_turret_matrix_thor_viking)
        (when (fire-once? sst 'init sec 1.0)
          (spawn-bldg! w 2 'barracks 162.0 162.0 #:ready? #t)
          (spawn-bldg! w 2 'factory 158.0 162.0 #:ready? #t))
        ;; Pre-BC at 105s: spawn Thor on Natural so it binds into CG 1 before shifting off-screen
        (when (fire-once? sst 'pre-bc-thor-bind sec 105.0)
          (unless (for/or ([b (in-list (canary-world-buildings w))])
                    (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                         (memq (canary-bldg-type b) '(command-center orbital-command planetary-fortress))
                         (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) 56.5 34.5) 8.0)))
            (spawn-bldg! w 1 'orbital-command 56.5 34.5 #:ready? #t))
          (unless (ally-has-prereq? w 'engineering-bay)
            (spawn-bldg! w 1 'engineering-bay 27.5 35.5 #:ready? #t))
          (unless (ally-has-prereq? w 'armory)
            (spawn-bldg! w 1 'armory 27.5 31.5 #:ready? #t))
          (for ([k (in-range 9)]) (spawn-bldg! w 1 'supply-depot (+ 22.0 (* 2.2 k)) 22.0 #:ready? #t))
          (define th (spawn-unit! w 1 'thor 57.5 35.5))
          (hash-set! sst 'antibc-thor-tag (canary-unit-tag th)))
        ;; At 132s: shift CG1 Thor off-screen (84, 54) right before inbound Battlecruiser arrives at Natural (<42 SCVs)
        (when (fire-once? sst 'antibc-arrive sec 132.0)
          (define ttag (hash-ref sst 'antibc-thor-tag -1))
          (define tu (findf (lambda (u) (= (canary-unit-tag u) ttag)) (canary-world-units w)))
          (when tu (set-canary-unit-x! tu 84.0) (set-canary-unit-y! tu 54.0) (set-canary-unit-z! tu 8.0))
          (define sp1 (spawn-bldg! w 1 'starport 36.5 28.5 #:ready? #t))
          (define stl (spawn-bldg! w 1 'starport-techlab 39.0 28.0 #:ready? #t))
          (set-canary-bldg-addon-tag! sp1 (canary-bldg-tag stl))
          (set-canary-bldg-addon-kind! sp1 'techlab)
          (spawn-bldg! w 1 'refinery 29.0 38.0 #:ready? #t)
          (spawn-bldg! w 1 'refinery 53.0 38.0 #:ready? #t)
          (define mt0 (spawn-bldg! w 1 'missile-turret 55.0 33.5 #:ready? #t))
          (set-canary-bldg-hp! mt0 145.0)
          (hash-set! sst 'pre-bc-turrets
                     (count (lambda (b) (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0) (eq? (canary-bldg-type b) 'missile-turret)))
                            (canary-world-buildings w)))
          (set-canary-world-researched-upgrades! w '(stimpack combat-shield))
          (for ([i (in-range 8)]) (spawn-unit! w 1 'marine (+ 57.0 (* 0.35 i)) 35.0))
          (for ([i (in-range 4)]) (spawn-unit! w 1 'viking-fighter (+ 57.5 (* 0.45 i)) 35.8))
          (define rv (spawn-unit! w 1 'raven 56.8 35.2))
          (set-canary-unit-energy! rv 110.0)
          (define efc (spawn-bldg! w 2 'fusion-core 154.0 162.0 #:ready? #t))
          (define esp (spawn-bldg! w 2 'starport 158.0 158.0 #:ready? #t))
          (set-canary-bldg-ever-seen-by-ally?! efc #t)
          (set-canary-bldg-ever-seen-by-ally?! esp #t)
          (define bc (spawn-unit! w 2 'battlecruiser 64.0 37.5 #:order-ab 18))
          (set-canary-unit-max-hp! bc 1400.0)
          (set-canary-unit-hp! bc 1400.0)
          (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag bc) (+ frame 3600))
          (set-canary-world-minerals! w 1300)
          (set-canary-world-gas! w 550)
          (hash-set! sst 'antibc-active #t))
        ;; Keep SCVs < 42 (38 SCVs) & mineral surplus active so <42w Turret + 2-Starport + 0 10-Rax bloat are tested
        (when (hash-ref sst 'antibc-active #f)
          (define scvs (filter (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0) (eq? (canary-unit-type u) 'scv)))
                               (canary-world-units w)))
          (for ([su (in-list (drop scvs (min 38 (length scvs))))]) (set-canary-unit-hp! su 0.0))
          (set-canary-world-minerals! w (max 950 (canary-world-minerals w)))
          (set-canary-world-gas! w (max 350 (canary-world-gas w))))]

       [(tvp_observer_zero_airshare)
        (when (fire-once? sst 'init sec 1.0)
          (define emx (findf (lambda (b) (and (= (canary-bldg-owner b) 2) (eq? (canary-bldg-type b) 'nexus)))
                             (canary-world-buildings w)))
          (when emx (set-canary-bldg-ever-seen-by-ally?! emx #t))
          (define eg (spawn-bldg! w 2 'gateway 162.0 162.0 #:ready? #t))
          (define ec (spawn-bldg! w 2 'cybernetics-core 159.0 162.0 #:ready? #t))
          (set-canary-bldg-ever-seen-by-ally?! eg #t)
          (set-canary-bldg-ever-seen-by-ally?! ec #t))
        (when (fire-once? sst 'escout-main sec 92.0)
          (define tsc (spawn-unit! w 1 'scv 163.0 163.0))
          (hash-set! sst 'tvp-scout-scv-tag (canary-unit-tag tsc)))
        (when (fire-once? sst 'enat sec 95.0)
          (define en (spawn-bldg! w 2 'nexus 143.5 165.5 #:ready? #f #:build-frames 1590))
          (set-canary-bldg-ever-seen-by-ally?! en #t)
          (define tsc (findf (lambda (u) (= (canary-unit-tag u) (hash-ref sst 'tvp-scout-scv-tag -1))) (canary-world-units w)))
          (when tsc (set-canary-unit-x! tsc 145.0) (set-canary-unit-y! tsc 164.0)))
        (when (fire-once? sst 'retire-escout sec 99.0)
          (define tsc (findf (lambda (u) (= (canary-unit-tag u) (hash-ref sst 'tvp-scout-scv-tag -1))) (canary-world-units w)))
          (when tsc (set-canary-unit-hp! tsc 0.0)))
        (when (fire-once? sst 'post-2m55-robo-and-gnd sec 180.0)
          (define er (spawn-bldg! w 2 'robotics-facility 156.0 162.0 #:ready? #t))
          (set-canary-bldg-ever-seen-by-ally?! er #t)
          (for ([i (in-range 2)])
            (define ez (spawn-unit! w 2 'zealot (+ 145.0 (* 0.5 i)) 162.0 #:order-ab 18))
            (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag ez) (+ frame 300)))
          (define es (spawn-unit! w 2 'stalker 146.0 161.0 #:order-ab 18))
          (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag es) (+ frame 300)))
        ;; #5181132 repro: 2 hovering enemy Observers (0 other visible enemy units) + stranded mid-map idle Barracks
        (when (fire-once? sst 'two-observers-and-stranded-rax sec 186.0)
          (unless (for/or ([b (in-list (canary-world-buildings w))])
                    (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                         (memq (canary-bldg-type b) '(command-center orbital-command planetary-fortress))
                         (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) 56.5 34.5) 8.0)))
            (spawn-bldg! w 1 'orbital-command 56.5 34.5 #:ready? #t))
          (define sp1 (spawn-bldg! w 1 'starport 36.5 28.5 #:ready? #t))
          (define srx (spawn-bldg! w 1 'starport-reactor 39.0 28.0 #:ready? #t))
          (set-canary-bldg-addon-tag! sp1 (canary-bldg-tag srx))
          (set-canary-bldg-addon-kind! sp1 'reactor)
          (spawn-bldg! w 1 'barracks 95.0 95.0 #:ready? #t)
          (for ([k (in-range 6)]) (spawn-bldg! w 1 'supply-depot (+ 22.0 (* 2.2 k)) 22.0 #:ready? #t))
          (hash-set! sst 'pre-obs-vikings
                     (+ (hash-ref (canary-world-produced-counts w) 'viking-fighter 0)
                        (hash-ref (canary-world-produced-counts w) 'viking 0)))
          (for ([i (in-range 2)])
            (define ob (spawn-unit! w 2 'observer (+ 72.0 (* 1.8 i)) 48.0 #:order-ab 18))
            (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag ob) (+ frame 3200)))
          (set-canary-world-minerals! w 700)
          (set-canary-world-gas! w 550)
          (hash-set! sst 'observer-watch-active #t))]

       [(pvt_deescalate_convoy_and_oracle_recon)
        ;; #5181135 repro: Probe scouts 1b-2gas Factory @ 142s -> PvT-ANTI-1BASE-PROXY @ 145s -> 2nd CC @ 158s de-escalates -> 212s Oracle 2114 -> 232s Convoy
        (when (fire-once? sst 'enemy-1b2g sec 142.0)
          (define em (findf (lambda (b) (and (= (canary-bldg-owner b) 2) (eq? (canary-bldg-type b) 'command-center)))
                            (canary-world-buildings w)))
          (when em (set-canary-bldg-ever-seen-by-ally?! em #t))
          (for ([ts (in-list '((refinery 161.0 172.0) (refinery 172.0 161.0) (barracks 162.0 162.0) (factory 158.0 162.0)))])
            (define eb (spawn-bldg! w 2 (first ts) (second ts) (third ts) #:ready? #t))
            (set-canary-bldg-ever-seen-by-ally?! eb #t))
          (define psc (spawn-unit! w 1 'probe 164.0 164.0))
          (hash-set! sst 'pvt-scout-probe-tag (canary-unit-tag psc)))
        (when (fire-once? sst 'enemy-2nd-cc sec 158.0)
          (define ecc2 (spawn-bldg! w 2 'command-center 143.5 165.5 #:ready? #t))
          (set-canary-bldg-ever-seen-by-ally?! ecc2 #t)
          (define psc (findf (lambda (u) (= (canary-unit-tag u) (hash-ref sst 'pvt-scout-probe-tag -1))) (canary-world-units w)))
          (when psc (set-canary-unit-x! psc 145.0) (set-canary-unit-y! psc 164.0)))
        (when (fire-once? sst 'retire-scout-probe sec 166.0)
          (define psc (findf (lambda (u) (= (canary-unit-tag u) (hash-ref sst 'pvt-scout-probe-tag -1))) (canary-world-units w)))
          (when psc (set-canary-unit-hp! psc 0.0)))
        (when (fire-once? sst 'sentry-oracle-recon sec 212.0)
          (define s1 (spawn-unit! w 1 'sentry 33.5 33.5))
          (define s2 (spawn-unit! w 1 'sentry 55.5 34.5))
          (set-canary-unit-energy! s1 110.0)
          (set-canary-unit-energy! s2 110.0))
        (when (fire-once? sst 'stalker-immortal-convoy sec 232.0)
          (for ([au (in-list (canary-world-units w))]
                #:when (and (= (canary-unit-owner au) 1) (> (canary-unit-hp au) 0.0)
                            (memq (canary-unit-type au) '(stalker immortal zealot adept))))
            (set-canary-unit-hp! au 0.0))
          (for ([k (in-range 8)]) (spawn-bldg! w 1 'pylon (+ 22.0 (* 2.2 k)) 22.0 #:ready? #t))
          (define st-tags (for/list ([i (in-range 6)]) (canary-unit-tag (spawn-unit! w 1 'stalker (+ 66.0 (* 0.35 i)) 66.0))))
          (define im-tags (for/list ([i (in-range 3)]) (canary-unit-tag (spawn-unit! w 1 'immortal (+ 65.5 (* 0.45 i)) 65.5))))
          (for ([i (in-range 4)]) (spawn-unit! w 1 'zealot (+ 66.5 (* 0.35 i)) 66.5))
          (hash-set! sst 'convoy-stalker-tags st-tags)
          (hash-set! sst 'convoy-immortal-tags im-tags)
          (hash-set! sst 'convoy-start-imm-xy '(66.0 . 65.5))
          (hash-set! sst 'convoy-watch-active #t))]
       [else (void)])]

    ;; -------------------------------------------------------------------------
    ;; 15. `tvt_handoff_escape_leapfrog_and_tvp_ghost_emp_splashsafe`: #5181038 + #5181957
    ;; -------------------------------------------------------------------------
    [(tvt_handoff_escape_leapfrog_and_tvp_ghost_emp_splashsafe)
     (case (canary-world-subrun-id w)
       [(tvt_handoff_escape_leapfrog_scan_pf)
        (when (fire-once? sst 'enemy-1b2g-cloak sec 145.0)
          (define em (findf (lambda (b) (and (= (canary-bldg-owner b) 2) (eq? (canary-bldg-type b) 'command-center)))
                            (canary-world-buildings w)))
          (when em (set-canary-bldg-ever-seen-by-ally?! em #t))
          (for ([ts (in-list '((refinery 161.0 172.0) (refinery 172.0 161.0) (barracks 162.0 162.0)
                               (factory 158.0 162.0) (starport 158.0 158.0) (starport-techlab 160.5 157.5)))])
            (define eb (spawn-bldg! w 2 (first ts) (second ts) (third ts) #:ready? #t))
            (set-canary-bldg-ever-seen-by-ally?! eb #t)))
        (when (fire-once? sst 'reactor-lock-starport-cloak sec 185.0)
          (unless (for/or ([b (in-list (canary-world-buildings w))])
                    (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                         (memq (canary-bldg-type b) '(command-center orbital-command planetary-fortress))
                         (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) 56.5 34.5) 8.0)))
            (spawn-bldg! w 1 'orbital-command 56.5 34.5 #:ready? #t))
          (unless (ally-has-prereq? w 'engineering-bay) (spawn-bldg! w 1 'engineering-bay 27.5 35.5 #:ready? #t))
          (unless (ally-has-prereq? w 'armory) (spawn-bldg! w 1 'armory 27.5 31.5 #:ready? #t))
          (for ([k (in-range 11)]) (spawn-bldg! w 1 'supply-depot (+ 22.0 (* 2.1 k)) 22.0 #:ready? #t))
          (define sp1 (spawn-bldg! w 1 'starport 36.5 28.5 #:ready? #t))
          (define srx (spawn-bldg! w 1 'starport-reactor 39.0 28.0 #:ready? #t))
          (set-canary-bldg-addon-tag! sp1 (canary-bldg-tag srx))
          (set-canary-bldg-addon-kind! sp1 'reactor)
          (set-canary-world-enemy-upgrades! w '(cloaking-field))
          (for ([i (in-range 2)])
            (define bn (spawn-unit! w 2 'banshee (+ 72.0 (* 1.4 i)) 42.0 #:order-ab 18))
            (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag bn) (+ frame 900)))
          (set-canary-world-minerals! w 1500)
          (set-canary-world-gas! w 650)
          (hash-set! sst 'tvt-handoff-feed-active #t))
        (when (fire-once? sst 'enemy-macro-ccs sec 225.0)
          (for ([eu (in-list (canary-world-units w))] #:when (and (= (canary-unit-owner eu) 2) (eq? (canary-unit-type eu) 'banshee)))
            (set-canary-unit-hp! eu 0.0))
          (for ([pt (in-list '((143.5 . 165.5) (161.5 . 133.5)))])
            (define ecc (spawn-bldg! w 2 'command-center (car pt) (cdr pt) #:ready? #t))
            (set-canary-bldg-ever-seen-by-ally?! ecc #t)))
        (when (and (hash-ref sst 'tvt-handoff-feed-active #f) (< sec 320.0))
          (set-canary-world-minerals! w (max 950 (canary-world-minerals w)))
          (set-canary-world-gas! w (max 380 (canary-world-gas w))))
        ;; 332s: Outer 4th CC (82.5,38.5) + inner macro CC (35.5,27.5) PF morph + 6-Tank leapfrog + pre-push 399 with Raven
        (when (fire-once? sst 'tvt-leapfrog-scan-pf sec 332.0)
          (hash-set! sst 'tvt-handoff-feed-active #f)
          (unless (for/or ([b (in-list (canary-world-buildings w))])
                    (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                         (memq (canary-bldg-type b) '(command-center orbital-command planetary-fortress))
                         (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) 38.5 66.5) 8.0)))
            (spawn-bldg! w 1 'orbital-command 38.5 66.5 #:ready? #t))
          (for ([b (in-list (canary-world-buildings w))]
                #:when (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                            (eq? (canary-bldg-type b) 'command-center)
                            (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) 32.5 32.5) 40.0)))
            (set-canary-bldg-type! b 'orbital-command)
            (set-canary-bldg-max-energy! b 200.0)
            (set-canary-bldg-energy! b 135.0))
          (for ([b (in-list (canary-world-buildings w))]
                #:when (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0) (eq? (canary-bldg-type b) 'orbital-command)))
            (set-canary-bldg-energy! b 180.0))
          (spawn-bldg! w 1 'command-center 35.5 27.5 #:ready? #t)
          (unless (for/or ([b (in-list (canary-world-buildings w))])
                    (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                         (memq (canary-bldg-type b) '(command-center orbital-command planetary-fortress))
                         (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) 82.5 38.5) 8.0)))
            (spawn-bldg! w 1 'command-center 82.5 38.5 #:ready? #t))
          (for ([au (in-list (canary-world-units w))]
                #:when (and (> (canary-unit-hp au) 0.0)
                            (or (= (canary-unit-owner au) 2)
                                (not (memq (canary-unit-type au) '(scv mule))))))
            (set-canary-unit-hp! au 0.0))
          (for ([i (in-range 6)]) (spawn-unit! w 1 'siege-tank-sieged (+ 93.2 (* 0.95 i)) 95.5))
          (for ([i (in-range 22)]) (spawn-unit! w 1 'marine (+ 95.5 (* 0.35 (modulo i 6))) (+ 96.2 (* 0.42 (quotient i 6)))))
          (for ([i (in-range 8)]) (spawn-unit! w 1 'marauder (+ 95.8 (* 0.45 i)) 97.9))
          (for ([i (in-range 2)]) (spawn-unit! w 1 'medivac (+ 94.5 (* 0.8 i)) 95.8))
          (define rv (spawn-unit! w 1 'raven 95.5 96.0))
          (set-canary-unit-energy! rv 95.0)
          (for ([i (in-range 2)])
            (define etk (spawn-unit! w 2 'siege-tank-sieged (+ 110.2 (* 0.9 i)) 110.2 #:order-ab 18))
            (set-canary-unit-max-hp! etk 175.0)
            (set-canary-unit-hp! etk 175.0)
            (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag etk) (+ frame 32)))
          (set-canary-world-minerals! w 850)
          (set-canary-world-gas! w 480))
        (when (and (>= sec 332.0) (< sec 400.0))
          (for ([eu (in-list (canary-world-units w))]
                #:when (and (= (canary-unit-owner eu) 2) (> (canary-unit-hp eu) 0.0)
                            (eq? (canary-unit-type eu) 'siege-tank-sieged)))
            (set-canary-unit-hp! eu 175.0)))
        (when (fire-once? sst 'tvt-reveal-tanks-post-scan sec 340.0)
          (for ([eu (in-list (canary-world-units w))]
                #:when (and (= (canary-unit-owner eu) 2) (> (canary-unit-hp eu) 0.0)
                            (eq? (canary-unit-type eu) 'siege-tank-sieged)))
            (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag eu) (+ frame 1800))))
        (when (and (>= sec 344.0) (>= (hash-ref sst 'outer-pf-1450-morphs 0) 1))
          (set-canary-world-minerals! w 15)
          (set-canary-world-gas! w 5))]

       [(tvp_ghost_emp_splashsafe_and_kite)
        (when (fire-once? sst 'init sec 1.0)
          (define emx (findf (lambda (b) (and (= (canary-bldg-owner b) 2) (eq? (canary-bldg-type b) 'nexus)))
                             (canary-world-buildings w)))
          (when emx (set-canary-bldg-ever-seen-by-ally?! emx #t))
          (define ea1 (spawn-bldg! w 2 'assimilator 161.0 172.0 #:ready? #t))
          (set-canary-bldg-ever-seen-by-ally?! ea1 #t)
          (spawn-bldg! w 2 'pylon 147.0 163.5 #:ready? #t)
          (spawn-bldg! w 2 'gateway 148.5 162.5 #:ready? #t)
          (spawn-bldg! w 2 'cybernetics-core 145.5 162.5 #:ready? #t))
        (when (fire-once? sst 'scout-main-74s sec 74.0)
          (define sc (spawn-unit! w 1 'scv 165.0 165.0))
          (hash-set! sst 'tvp-fe-scout-tag (canary-unit-tag sc)))
        (when (fire-once? sst 'nat-nexus-82s sec 82.0)
          (spawn-bldg! w 2 'nexus 143.5 165.5 #:ready? #f #:build-frames 1590))
        (when (fire-once? sst 'scout-nat-86s sec 86.0)
          (define sc (findf (lambda (u) (= (canary-unit-tag u) (hash-ref sst 'tvp-fe-scout-tag -1))) (canary-world-units w)))
          (when sc (set-canary-unit-x! sc 145.5) (set-canary-unit-y! sc 164.5)))
        (when (fire-once? sst 'retire-scout-92s sec 92.0)
          (define sc (findf (lambda (u) (= (canary-unit-tag u) (hash-ref sst 'tvp-fe-scout-tag -1))) (canary-world-units w)))
          (when sc (set-canary-unit-hp! sc 0.0)))
        (when (fire-once? sst 'tvp-3base-chargelot-archon sec 180.0)
          (for ([pt (in-list '((56.5 . 34.5) (38.5 . 66.5)))])
            (unless (for/or ([b (in-list (canary-world-buildings w))])
                      (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                           (memq (canary-bldg-type b) '(command-center orbital-command planetary-fortress))
                           (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) (car pt) (cdr pt)) 8.0)))
              (spawn-bldg! w 1 'orbital-command (car pt) (cdr pt) #:ready? #t)))
          (for ([g (in-list (filter (lambda (r) (and (eq? (canary-resource-kind r) 'geyser) (<= (canary-resource-base-idx r) 2)))
                                    (canary-world-resources w)))])
            (unless (for/or ([b (in-list (canary-world-buildings w))])
                      (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0) (eq? (canary-bldg-type b) 'refinery)
                           (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) (canary-resource-x g) (canary-resource-y g)) 3.0)))
              (spawn-bldg! w 1 'refinery (canary-resource-x g) (canary-resource-y g) #:ready? #t)))
          (for ([k (in-range 14)]) (spawn-bldg! w 1 'supply-depot (+ 19.0 (* 1.9 k)) 21.0 #:ready? #t))
          (unless (ally-has-prereq? w 'engineering-bay) (spawn-bldg! w 1 'engineering-bay 27.5 35.5 #:ready? #t))
          (unless (ally-has-prereq? w 'factory)
            (define fc0 (spawn-bldg! w 1 'factory 30.0 21.5 #:ready? #t))
            (define ftl0 (spawn-bldg! w 1 'factory-techlab 32.5 21.0 #:ready? #t))
            (set-canary-bldg-addon-tag! fc0 (canary-bldg-tag ftl0))
            (set-canary-bldg-addon-kind! fc0 'techlab))
          (unless (ally-has-prereq? w 'starport)
            (define sp0 (spawn-bldg! w 1 'starport 36.5 21.5 #:ready? #t))
            (define srx0 (spawn-bldg! w 1 'starport-reactor 39.0 21.0 #:ready? #t))
            (set-canary-bldg-addon-tag! sp0 (canary-bldg-tag srx0))
            (set-canary-bldg-addon-kind! sp0 'reactor))
          (for ([rx-idx (in-range 4)])
            (define rb (spawn-bldg! w 1 'barracks (+ 24.0 (* 5.5 rx-idx)) 26.5 #:ready? #t))
            (define tl? (< rx-idx 2))
            (define ad (spawn-bldg! w 1 (if tl? 'barracks-techlab 'barracks-reactor) (+ 26.5 (* 5.5 rx-idx)) 26.0 #:ready? #t))
            (set-canary-bldg-addon-tag! rb (canary-bldg-tag ad))
            (set-canary-bldg-addon-kind! rb (if tl? 'techlab 'reactor)))
          (define cur-w (count (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0) (eq? (canary-unit-type u) 'scv)))
                               (canary-world-units w)))
          (for ([_ (in-range (max 0 (- 54 cur-w)))]) (spawn-unit! w 1 'scv 55.5 33.5))
          (for ([i (in-range 16)]) (spawn-unit! w 1 'marine (+ 58.0 (* 0.35 (modulo i 4))) (+ 36.0 (* 0.35 (quotient i 4)))))
          (for ([i (in-range 5)]) (spawn-unit! w 1 'marauder (+ 59.5 (* 0.4 i)) 36.8))
          (for ([i (in-range 2)]) (spawn-unit! w 1 'siege-tank-sieged (+ 57.5 (* 0.8 i)) 35.8))
          (for ([i (in-range 2)]) (spawn-unit! w 1 'medivac (+ 58.0 (* 0.8 i)) 35.5))
          (set-canary-world-researched-upgrades!
           w '(stimpack combat-shield concussive-shells terran-infantry-weapons-1 terran-infantry-armor-1))
          (hash-set! sst 'tvp-ghost-stage-ready #t))
        (when (fire-once? sst 'tvp-reveal-chargelot-archon-ht sec 182.0)
          (set-canary-world-enemy-upgrades! w '(charge psi-storm protoss-ground-weapons-2 protoss-ground-armor-2))
          (for ([ts (in-list '((twilight-council 156.0 162.0) (templar-archive 153.0 162.0) (nexus 161.5 133.5)))])
            (define eb (spawn-bldg! w 2 (first ts) (second ts) (third ts) #:ready? #t))
            (set-canary-bldg-ever-seen-by-ally?! eb #t))
          (for ([i (in-range 20)])
            (define ez (spawn-unit! w 2 'zealot (+ 156.0 (* 0.45 (modulo i 5))) (+ 154.0 (* 0.45 (quotient i 5))) #:order-ab 18))
            (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag ez) (+ frame 2200)))
          (for ([i (in-range 4)])
            (define ea (spawn-unit! w 2 'archon (+ 158.5 (* 0.7 i)) 155.0 #:order-ab 18))
            (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag ea) (+ frame 2200)))
          (for ([i (in-range 3)])
            (define eh (spawn-unit! w 2 'high-templar (+ 159.0 (* 0.6 i)) 156.2 #:order-ab 18))
            (set-canary-unit-energy! eh 110.0)
            (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag eh) (+ frame 2200)))
          (for ([i (in-range 2)])
            (define ei (spawn-unit! w 2 'immortal (+ 157.5 (* 0.7 i)) 155.8 #:order-ab 18))
            (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag ei) (+ frame 2200)))
          (set-canary-world-minerals! w 1400)
          (set-canary-world-gas! w 800))
        (when (and (hash-ref sst 'tvp-ghost-stage-ready #f) (< sec 374.0))
          (set-canary-world-minerals! w (max 900 (canary-world-minerals w)))
          (set-canary-world-gas! w (max 450 (canary-world-gas w))))
        (when (fire-once? sst 'tvp-prestage-army sec 375.0)
          (hash-set! sst 'tvp-ghost-stage-ready #f)
          (set-canary-world-minerals! w 25)
          (set-canary-world-gas! w 10)
          (for ([b (in-list (canary-world-buildings w))]
                #:when (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)))
            (cond
              [(<= (dist2d (canary-bldg-x b) (canary-bldg-y b) 86.0 78.0) 18.0)
               (set-canary-bldg-hp! b 0.0)]
              [(memq (canary-bldg-type b) '(barracks factory starport))
               (set-canary-bldg-orders! b '())]
              [else (void)]))
          (for ([u (in-list (canary-world-units w))]
                #:when (and (> (canary-unit-hp u) 0.0)
                            (or (= (canary-unit-owner u) 2)
                                (not (memq (canary-unit-type u) '(scv mule))))))
            (set-canary-unit-hp! u 0.0))
          (for ([i (in-range 3)]) (spawn-unit! w 1 'siege-tank-sieged 72.5 (+ 77.2 (* 0.8 i))))
          (for ([i (in-range 2)])
            (define gh (spawn-unit! w 1 'ghost 78.1 (+ 77.6 (* 0.8 i))))
            (set-canary-unit-energy! gh 135.0))
          (define bio-ts
            (append
             (for/list ([i (in-range 8)])
               (canary-unit-tag (spawn-unit! w 1 'marine (+ 77.6 (* 0.35 (modulo i 2))) (+ 76.8 (* 0.65 (quotient i 2))))))
             (for/list ([i (in-range 4)])
               (canary-unit-tag (spawn-unit! w 1 'marauder 78.0 (+ 77.0 (* 0.65 i)))))))
          (hash-set! sst 'tvp-bio-tags bio-ts)
          (define spot (spawn-unit! w 2 'stalker 89.5 78.0 #:order-ab 18))
          (set-canary-unit-max-hp! spot 900.0)
          (set-canary-unit-hp! spot 900.0)
          (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag spot) (+ frame 150)))
        (when (>= sec 375.0)
          (set-canary-world-minerals! w 10)
          (set-canary-world-gas! w 5))
        (when (fire-once? sst 'tvp-emp-splashsafe-clash sec 377.5)
          (for ([eu (in-list (canary-world-units w))] #:when (= (canary-unit-owner eu) 2)) (set-canary-unit-hp! eu 0.0))
          (define wcd-ht (hash-ref! sst 'unit-weapon-cd-ht (lambda () (make-hasheqv))))
          (for ([bt (in-list (hash-ref sst 'tvp-bio-tags '()))])
            (define bu (findf (lambda (u) (= (canary-unit-tag u) bt)) (canary-world-units w)))
            (when (and bu (> (canary-unit-hp bu) 0.0))
              (set-canary-unit-x! bu 77.8)
              (set-canary-unit-max-hp! bu 180.0)
              (set-canary-unit-hp! bu 180.0)
              (set-canary-unit-stim-rem-sec! bu 9.0)
              (hash-set! wcd-ht bt 24)))
          (for ([i (in-range 18)])
            (define hz (spawn-unit! w 2 'zealot (+ 79.2 (* 0.25 (modulo i 3))) (+ 76.2 (* 0.42 (quotient i 3))) #:order-ab 18))
            (set-canary-unit-max-hp! hz 250.0)
            (set-canary-unit-hp! hz 250.0)
            (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag hz) (+ frame 700)))
          (for ([i (in-range 4)])
            (define dz (spawn-unit! w 2 'zealot (+ 83.2 (* 0.35 i)) (+ 77.4 (* 0.25 i)) #:order-ab 18))
            (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag dz) (+ frame 700)))
          (for ([i (in-range 4)])
            (define da (spawn-unit! w 2 'archon (+ 83.4 (* 0.45 i)) 78.0 #:order-ab 18))
            (define dh (spawn-unit! w 2 'high-templar (+ 83.6 (* 0.4 i)) 78.5 #:order-ab 18))
            (set-canary-unit-energy! dh 110.0)
            (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag da) (+ frame 700))
            (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag dh) (+ frame 700))))
        (when (<= 377.5 sec 384.0)
          (define wcd-ht (hash-ref! sst 'unit-weapon-cd-ht (lambda () (make-hasheqv))))
          (for ([bt (in-list (hash-ref sst 'tvp-bio-tags '()))])
            (define bu (findf (lambda (u) (= (canary-unit-tag u) bt)) (canary-world-units w)))
            (when (and bu (> (canary-unit-hp bu) 0.0))
              (set-canary-unit-stim-rem-sec! bu 9.0)
              (hash-set! wcd-ht bt 24))))]
       [else (void)])]

    ;; -------------------------------------------------------------------------
    ;; 16. `zerg_6base_viper_broodlord_and_protoss_1base_choke_hold`: #5181122 + #5181120 + #5180949
    ;; -------------------------------------------------------------------------
    [(zerg_6base_viper_broodlord_and_protoss_1base_choke_hold)
     (case (canary-world-subrun-id w)
       [(zerg_6base_viper_broodlord_and_storm_split)
        (when (fire-once? sst 'zerg-4base-hive-vs-4base-mech sec 480.0)
          ;; Pre-explore 5th (44.5,96.5) and 6th (108.5,48.5) pads so visibility == 1 (Fogged) while off-screen
          (paint-circle-bytes! (canary-world-explored-bytes w) 44.5 96.5 9.0 1)
          (paint-circle-bytes! (canary-world-explored-bytes w) 108.5 48.5 9.0 1)
          (refresh-visibility-grid! w)
          (define mh (findf (lambda (b) (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                                             (memq (canary-bldg-type b) '(hatchery lair hive))
                                             (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) 32.5 32.5) 8.0)))
                            (canary-world-buildings w)))
          (when mh (set-canary-bldg-type! mh 'hive) (set-canary-bldg-max-hp! mh 2500.0) (set-canary-bldg-hp! mh 2500.0))
          (for ([pt (in-list '((56.5 . 34.5) (38.5 . 66.5) (82.5 . 38.5)))])
            (unless (for/or ([b (in-list (canary-world-buildings w))])
                      (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                           (memq (canary-bldg-type b) '(hatchery lair hive))
                           (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) (car pt) (cdr pt)) 8.0)))
              (spawn-bldg! w 1 'hatchery (car pt) (cdr pt) #:ready? #t)))
          (for ([b (in-list (canary-world-buildings w))]
                #:when (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                            (memq (canary-bldg-type b) '(hatchery lair hive))
                            (> (dist2d (canary-bldg-x b) (canary-bldg-y b) 32.5 32.5) 58.0)))
            (set-canary-bldg-hp! b 0.0))
          (for ([ts (in-list '((spawning-pool 28.0 34.0) (roach-warren 28.0 30.0) (hydralisk-den 30.5 28.0)
                               (lurker-den 33.5 28.0) (infestation-pit 36.5 28.0) (spire 36.5 31.5)
                               (evolution-chamber 25.5 32.0) (evolution-chamber 25.5 29.0)))])
            (unless (ally-has-prereq? w (first ts))
              (spawn-bldg! w 1 (first ts) (second ts) (third ts) #:ready? #t)))
          (for ([b (in-list (canary-world-buildings w))]
                #:when (and (= (canary-bldg-owner b) 1) (memq (canary-bldg-type b) '(ultralisk-cavern greater-spire))))
            (set-canary-bldg-hp! b 0.0))
          (for ([_ (in-range 20)]) (spawn-unit! w 1 'overlord 30.0 30.0))
          (define cur-d (count (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0) (eq? (canary-unit-type u) 'drone)))
                               (canary-world-units w)))
          (for ([i (in-range (max 0 (- 68 cur-d)))])
            (define pt (list-ref '((32.5 . 32.5) (56.5 . 34.5) (38.5 . 66.5) (82.5 . 38.5)) (modulo i 4)))
            (spawn-unit! w 1 'drone (+ (car pt) 1.5) (+ (cdr pt) 1.5)))
          (set-canary-world-researched-upgrades!
           w '(metabolic-boost glial-reconstitution grooved-spines muscular-augments seismic-spines
               zerg-missile-weapons-1 zerg-missile-weapons-2 zerg-ground-armor-1 zerg-ground-armor-2))
          (refresh-creep-grid! w))
        (when (fire-once? sst 'zerg-reveal-4base-mech sec 482.0)
          (for ([r (in-list (canary-world-resources w))] #:when (eq? (canary-resource-kind r) 'mineral))
            (set-canary-resource-contents! r (max 1500.0 (canary-resource-contents r))))
          (for ([pt (in-list '((167.5 . 167.5) (143.5 . 165.5) (161.5 . 133.5) (117.5 . 161.5)))])
            (define ex (or (findf (lambda (b) (and (= (canary-bldg-owner b) 2) (> (canary-bldg-hp b) 0.0)
                                                   (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) (car pt) (cdr pt)) 6.0)))
                                  (canary-world-buildings w))
                           (spawn-bldg! w 2 'command-center (car pt) (cdr pt) #:ready? #t)))
            (set-canary-bldg-max-hp! ex 80000.0)
            (set-canary-bldg-hp! ex 80000.0)
            (set-canary-bldg-ever-seen-by-ally?! ex #t))
          (set-canary-world-enemy-upgrades!
           w '(terran-vehicle-weapons-1 terran-vehicle-weapons-2 terran-vehicle-and-ship-plating-1 terran-vehicle-and-ship-plating-2))
          (for ([i (in-range 14)])
            (define tk (spawn-unit! w 2 'siege-tank-sieged (+ 161.0 (* 0.8 (modulo i 5))) (+ 161.0 (* 0.8 (quotient i 5)))
                                    #:atk-upg 2 #:arm-upg 2 #:order-ab 18))
            (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag tk) (+ frame 4200)))
          (for ([i (in-range 2)])
            (define th (spawn-unit! w 2 'thor (+ 164.0 (* 1.0 i)) 162.5 #:atk-upg 2 #:arm-upg 2 #:order-ab 18))
            (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag th) (+ frame 4200)))
          (for ([i (in-range 4)])
            (define vk (spawn-unit! w 2 'viking-fighter (+ 163.0 (* 0.7 i)) 164.0 #:atk-upg 2 #:arm-upg 2 #:order-ab 18))
            (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag vk) (+ frame 4200)))
          (set-canary-world-minerals! w 1450)
          (set-canary-world-gas! w 580)
          (hash-set! sst 'zerg-late-macro-watch #t))
        (when (and (>= sec 540.0)
                   (ally-has-prereq? w 'greater-spire)
                   (fire-once? sst 'zerg-safe-corruptor-staging sec 540.0))
          (for ([u (in-list (canary-world-units w))]
                #:when (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0)
                            (memq (canary-unit-type u) '(zergling roach baneling))))
            (set-canary-unit-hp! u 0.0))
          (for ([i (in-range 4)])
            (spawn-unit! w 1 'corruptor (+ 35.5 (* 0.6 i)) 31.5)))
        (when (and (hash-ref sst 'zerg-late-macro-watch #f) (< sec 662.0))
          (set-canary-world-minerals! w (max 950 (canary-world-minerals w)))
          (set-canary-world-gas! w (min 640 (max 380 (canary-world-gas w))))
          (when (< (count (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0) (eq? (canary-unit-type u) 'larva)))
                          (canary-world-units w)) 8)
            (for ([k (in-range 4)]) (spawn-unit! w 1 'larva (+ 31.0 (* 0.8 k)) 29.5))))
        (when (fire-once? sst 'zerg-150e-viper-standoff sec 665.0)
          (hash-set! sst 'zerg-late-macro-watch #f)
          (for ([u (in-list (canary-world-units w))]
                #:when (and (> (canary-unit-hp u) 0.0)
                            (or (= (canary-unit-owner u) 2)
                                (not (memq (canary-unit-type u) '(drone overlord overseer queen larva egg))))))
            (set-canary-unit-hp! u 0.0))
          (for ([i (in-range 12)]) (spawn-unit! w 1 'hydralisk (+ 94.6 (* 0.35 (modulo i 3))) (+ 93.8 (* 0.85 (quotient i 3)))))
          (for ([vy (in-list '(95.8 97.2))])
            (define vp (spawn-unit! w 1 'viper 96.4 vy))
            (set-canary-unit-energy! vp 155.0))
          (for ([ty (in-list '(95.5 96.2))])
            (define etk (spawn-unit! w 2 'siege-tank-sieged 107.6 ty #:order-ab 18))
            (set-canary-unit-max-hp! etk 1400.0) (set-canary-unit-hp! etk 1400.0)
            (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag etk) (+ frame 450)))
          (for ([i (in-range 3)])
            (define evk (spawn-unit! w 2 'viking-fighter (+ 105.6 (* 0.35 i)) 97.3 #:order-ab 18))
            (set-canary-unit-max-hp! evk 450.0) (set-canary-unit-hp! evk 450.0)
            (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag evk) (+ frame 450))))
        (when (fire-once? sst 'zerg-psistorm-2wing sec 684.0)
          (for ([eu (in-list (canary-world-units w))] #:when (= (canary-unit-owner eu) 2)) (set-canary-unit-hp! eu 0.0))
          (for ([au (in-list (canary-world-units w))]
                #:when (and (= (canary-unit-owner au) 1) (> (canary-unit-hp au) 0.0)
                            (not (memq (canary-unit-type au) '(drone larva egg overlord queen)))))
            (set-canary-unit-hp! au 0.0))
          (for ([i (in-range 5)])
            (define hy (spawn-unit! w 1 'hydralisk 95.4 (+ 95.4 (* 0.3 i))))
            (set-canary-unit-max-hp! hy 220.0)
            (set-canary-unit-hp! hy 220.0))
          (for ([y0 (in-list '(93.4 93.8 98.2 98.6))])
            (define hy (spawn-unit! w 1 'hydralisk 95.0 y0))
            (set-canary-unit-max-hp! hy 220.0)
            (set-canary-unit-hp! hy 220.0))
          (define est (spawn-unit! w 2 'stalker 103.5 96.0 #:order-ab 18))
          (set-canary-unit-max-hp! est 1200.0) (set-canary-unit-hp! est 1200.0)
          (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag est) (+ frame 500))
          (set-canary-world-effects!
           w (cons (canary-effect 'psi-storm 2 95.4 96.0 2.0 8.0 2.86) (canary-world-effects w))))
        (when (>= sec 684.0)
          (set-canary-world-minerals! w 15)
          (set-canary-world-gas! w 5))
        (when (fire-once? sst 'zerg-psistorm-2wing-recast sec 687.5)
          (define live-hys
            (filter (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0) (eq? (canary-unit-type u) 'hydralisk)))
                    (canary-world-units w)))
          (define nh (max 1 (length live-hys)))
          (define hcx (if (pair? live-hys) (/ (for/sum ([u (in-list live-hys)]) (canary-unit-x u)) (exact->inexact nh)) 95.4))
          (define hcy (if (pair? live-hys) (/ (for/sum ([u (in-list live-hys)]) (canary-unit-y u)) (exact->inexact nh)) 96.0))
          (set-canary-world-effects!
           w (cons (canary-effect 'psi-storm 2 hcx hcy 2.0 8.0 2.86) (canary-world-effects w))))]

       [(protoss_1base_ghost_nat_choke_ff_recharge)
        (when (fire-once? sst 'init-6rax-1base sec 1.0)
          (define em (findf (lambda (b) (and (= (canary-bldg-owner b) 2) (eq? (canary-bldg-type b) 'command-center)))
                            (canary-world-buildings w)))
          (when em (set-canary-bldg-ever-seen-by-ally?! em #t))
          (for ([ts (in-list '((refinery 161.0 172.0) (refinery 172.0 161.0)
                               (barracks 162.0 162.0) (barracks 159.0 162.0)
                               (barracks 162.0 159.0) (barracks 159.0 159.0)))])
            (spawn-bldg! w 2 (first ts) (second ts) (third ts) #:ready? #t)))
        (when (fire-once? sst 'fake-nat-cc-125s sec 125.0)
          (define fn (spawn-bldg! w 2 'command-center 143.5 165.5 #:ready? #f #:build-frames 99999))
          (hash-set! sst 'fake-nat-cc-tag (canary-bldg-tag fn))
          (define ps (spawn-unit! w 1 'probe 161.0 161.0))
          (hash-set! sst 'pvt-ghost-probe-tag (canary-unit-tag ps)))
        (when (fire-once? sst 'scout-fake-nat-128s sec 128.0)
          (define ps (findf (lambda (u) (= (canary-unit-tag u) (hash-ref sst 'pvt-ghost-probe-tag -1))) (canary-world-units w)))
          (when ps (set-canary-unit-x! ps 145.5) (set-canary-unit-y! ps 164.0)))
        (when (fire-once? sst 'retire-ghost-probe-130s sec 130.5)
          (define ps (findf (lambda (u) (= (canary-unit-tag u) (hash-ref sst 'pvt-ghost-probe-tag -1))) (canary-world-units w)))
          (when ps (set-canary-unit-hp! ps 0.0)))
        (when (fire-once? sst 'cancel-fake-nat-134s sec 134.5)
          (define fn (findf (lambda (b) (= (canary-bldg-tag b) (hash-ref sst 'fake-nat-cc-tag -1))) (canary-world-buildings w)))
          (when fn (set-canary-bldg-hp! fn 0.0))
          (for ([pt (in-list '((165.0 . 159.0) (156.0 . 159.0)))])
            (define rb (spawn-bldg! w 2 'barracks (car pt) (cdr pt) #:ready? #t))
            (set-canary-bldg-ever-seen-by-ally?! rb #t))
          (for ([i (in-range 24)])
            (define em (spawn-unit! w 2 'marine (+ 131.0 (* 0.45 (modulo i 6))) (+ 131.0 (* 0.45 (quotient i 6))) #:order-ab 18))
            (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag em) (+ frame 7500))))
        (when (fire-once? sst 'pvt-post-decay-1gate-hold sec 274.0)
          (for ([b (in-list (canary-world-buildings w))]
                #:when (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                            (or (memq (canary-bldg-type b) '(gateway warp-gate shield-battery))
                                (and (eq? (canary-bldg-type b) 'nexus)
                                     (> (dist2d (canary-bldg-x b) (canary-bldg-y b) 32.5 32.5) 30.0)))))
            (set-canary-bldg-hp! b 0.0))
          (unless (for/or ([b (in-list (canary-world-buildings w))])
                    (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0) (eq? (canary-bldg-type b) 'nexus)
                         (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) 56.5 34.5) 8.0)))
            (spawn-bldg! w 1 'nexus 56.5 34.5 #:ready? #t))
          (unless (ally-has-prereq? w 'cybernetics-core) (spawn-bldg! w 1 'cybernetics-core 35.5 34.5 #:ready? #t))
          (for ([k (in-range 8)]) (spawn-bldg! w 1 'pylon (+ 22.0 (* 2.2 k)) 22.0 #:ready? #t))
          (spawn-bldg! w 1 'pylon 58.5 36.5 #:ready? #t)
          (spawn-bldg! w 1 'pylon 62.5 38.0 #:ready? #t)
          (define gw1 (spawn-bldg! w 1 'gateway 53.5 33.5 #:ready? #t))
          (hash-set! sst 'pvt-1gate-tag (canary-bldg-tag gw1))
          (hash-set! sst 'front-choke-shield-batteries 0)
          (hash-set! sst 'rear-pocket-shield-battery-violations 0)
          (set-canary-world-minerals! w 720)
          (set-canary-world-gas! w 220)
          (hash-set! sst 'pvt-1base-post-decay-watch #t))
        (when (fire-once? sst 'pvt-4126-recharge-308s sec 308.0)
          (for ([b (in-list (canary-world-buildings w))]
                #:when (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0) (eq? (canary-bldg-type b) 'nexus)))
            (set-canary-bldg-energy! b 95.0))
          (define sn1 (spawn-unit! w 1 'sentry 59.5 36.8))
          (set-canary-unit-energy! sn1 30.0)
          (for ([i (in-range 4)]) (spawn-unit! w 1 'stalker (+ 58.5 (* 0.4 i)) 36.2))
          (for ([i (in-range 2)]) (spawn-unit! w 1 'zealot (+ 59.8 (* 0.5 i)) 37.2)))
        (when (fire-once? sst 'pvt-chrono-during-4126-cd-318s sec 318.0)
          (for ([b (in-list (canary-world-buildings w))]
                #:when (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0) (eq? (canary-bldg-type b) 'nexus)))
            (set-canary-bldg-energy! b 90.0))
          (define sn2 (spawn-unit! w 1 'sentry 57.5 35.5))
          (set-canary-unit-energy! sn2 30.0)
          (define gw
            (or (findf (lambda (b) (= (canary-bldg-tag b) (hash-ref sst 'pvt-1gate-tag -1)))
                       (canary-world-buildings w))
                (findf (lambda (b) (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                                        (memq (canary-bldg-type b) '(gateway cybernetics-core))))
                       (canary-world-buildings w))))
          (when gw
            (when (eq? (canary-bldg-type gw) 'warp-gate)
              (set-canary-bldg-type! gw 'gateway))
            (set-canary-bldg-chrono-rem-sec! gw 0.0)
            (when (null? (canary-bldg-orders gw))
              (set-canary-bldg-orders! gw (list (canary-order 917 'stalker 'train 0 0.0 0.0 0 600))))))
        (when (fire-once? sst 'pvt-ramp-ff-push-332s sec 332.0)
          (define sn-def (spawn-unit! w 1 'sentry 59.2 36.8))
          (set-canary-unit-energy! sn-def 135.0)
          (for ([i (in-range 5)]) (spawn-unit! w 1 'stalker (+ 58.2 (* 0.4 i)) 36.2))
          (for ([i (in-range 14)])
            (define em (spawn-unit! w 2 'marine (+ 64.2 (* 0.35 (modulo i 5))) (+ 37.4 (* 0.38 (quotient i 5)))
                                    #:order-ab 23 #:order-tx 56.5 #:order-ty 34.5))
            (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag em) (+ frame 700))))]
       [else (void)])]

    [(terran_cg8_upgs_supply255_creptdepot_home_land)
     (script-w39-scen17! w sst frame sec)]

    [(multiprong_35pct_peel_offscreen_unroot_vc_grad_nuke_workerrush)
     (script-w39-scen18! w sst frame sec)]

    [(protoss_5base_pvt_storm_colossus_prism_and_safe_pylon)
     (script-w40-scen19! w sst frame sec)]

    [(zerg_213tumor_perf_broodlord_causticspray_flyer_upgs)
     (script-w40-scen20! w sst frame sec)]

    [(w41_nuke_320f_keepout_mode_exit_cancel_scan_and_fp2_smart)
     (script-w41-scen21! w sst frame sec)]

    [(w41_zvt_hive_t3_ultralisk_viper_abduct_and_cg9_observer)
     (script-w41-scen22! w sst frame sec)]

    [(w42_cliff_geyser_stall_break_raven_vanguard_and_viking_15_5t_standoff)
     (script-w42-scen23! w sst frame sec)]

    [(w42_worker_rush_2miner_zergling_safe_rear_depot_and_oracle_ht_energy)
     (script-w42-scen24! w sst frame sec)]

    [(w43_fp4_relocated_cc_post_coalesce_guard_and_tank_melee_ff_18t_leapfrog)
     (script-w43-scen25! w sst frame sec)]

    [(w43_viper_75e_hold_corruptor_bl_staging_owm_lair_unlatch_and_endgame_sweep)
     (script-w43-scen26! w sst frame sec)]

    [(w44_cheese_fog_commit_addon_lift_guard_and_cg9_caster_no_amove)
     (script-w44-scen27! w sst frame sec)]

    [(w44_cliff_air_convoy_splash_headroom_camera_coframe_and_guardian_shield)
     (script-w44-scen28! w sst frame sec)]

    [(w45_pro_cg_egg_hotkey_urgent_retreat_and_prepool_kite_hp_norm)
     (script-w45-scen29! w sst frame sec)]

    [(w45_anti_tie_convoy_median_owm_causal_pad_bc_tl_swap_and_pro_spells)
     (script-w45-scen30! w sst frame sec)]

    [(w46_pass0d_recon_disjoint_zerg_speed_convoy_rally211_and_prepool_0miner_kite)
     (script-w46-scen31! w sst frame sec)]

    [(w46_anti_tempest_bl_unlock_turret_escrow_zero_gas_bile_and_1oc_float)
     (script-w46-scen32! w sst frame sec)]

    [(w47_prepool_cyclic_kite_raid_evac_and_iso2_muster_hold)
     (script-w47-scen33! w sst frame sec)]

    [(w47_terran_addon_deadlock_viking_cap_outer_aa_and_protoss_comp_spine)
     (script-w47-scen34! w sst frame sec)]

    [(w48_vc_cheese_commit_launch_no_early_fallback_and_ring_recon)
     (script-w48-scen35! w sst frame sec)]

    [(w48_anti_bc_stargate_focus_tvt_vikings_zvp_harass_and_tank_cannon_guard)
     (script-w48-scen36! w sst frame sec)]

    [(w49_worker_rush_cap_pf_discipline_and_endgame_sweep_progress)
     (script-w49-scen37! w sst frame sec)]

    [(w49_midgame_tech_floor_tvz_3rdcc_ghost_cap_runby_and_rally_muster)
     (script-w49-scen38! w sst frame sec)]

    [(w50_unclamped_worker_sat_mule_first_stacked_inject_and_terran_ring_recon)
     (script-w50-scen39! w sst frame sec)]

    [(w50_tvt_presiege_early_wipe_retreat_deathball_hold_rax_scale_and_zero_sav_archon)
     (script-w50-scen40! w sst frame sec)]

    [(w51_universal_weapons_first_upgrades_vc_bailout_gas_freeze_and_ghost_cap)
     (script-w51-scen41! w sst frame sec)]

    [(w51_mixed_anti_pf_tank_sentry_gs_ht_storm_robo_waste_and_biotank_sync)
     (script-w51-scen42! w sst frame sec)]

    [else (void)]))

(define (script-w39-scen17! w sst frame sec)
  ;; Window A (182s..230s): 46/39 supply block + crept Natural wall + lifted home Starport/Factory/Barracks
  (when (fire-once? sst 'w39-s17-win-a sec 182.0)
    (for ([b (in-list (canary-world-buildings w))]
          #:when (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)))
      (cond
        [(and (memq (canary-bldg-type b) '(command-center orbital-command planetary-fortress))
              (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) 32.5 32.5) 8.0))
         (set-canary-bldg-type! b 'orbital-command)
         (set-canary-bldg-max-energy! b 200.0)
         (set-canary-bldg-energy! b 68.0)
         (set-canary-bldg-orders! b '())]
        [(memq (canary-bldg-type b) '(command-center orbital-command planetary-fortress supply-depot supply-depot-lowered))
         (set-canary-bldg-hp! b 0.0)]
        [else (set-canary-bldg-orders! b '())]))
    (for ([k (in-range 3)])
      (spawn-bldg! w 1 'supply-depot-lowered (+ 24.5 (* 2.4 k)) 24.5 #:ready? #t))
    (for ([u (in-list (canary-world-units w))]
          #:when (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0)))
      (if (eq? (canary-unit-type u) 'scv)
          (when (= (canary-unit-order-ab-id u) 319)
            (set-canary-unit-order-ab-id! u 0)
            (set-canary-unit-order-tx! u #f)
            (set-canary-unit-order-ty! u #f))
          (set-canary-unit-hp! u 0.0)))
    (define cur-scvs
      (count (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0) (eq? (canary-unit-type u) 'scv)))
             (canary-world-units w)))
    (for ([_ (in-range (max 0 (- 28 cur-scvs)))]) (spawn-unit! w 1 'scv 31.5 31.5))
    (for ([i (in-range 18)]) (spawn-unit! w 1 'marine (+ 35.0 (* 0.3 (modulo i 6))) (+ 34.0 (* 0.35 (quotient i 6)))))
    ;; Paint creep over Natural wall & pad, spawn lifted home facilities + distant enemy Roach squad (> 65t)
    (define ct1 (spawn-bldg! w 2 'creep-tumor-burrowed 50.5 34.5 #:ready? #t))
    (define ct2 (spawn-bldg! w 2 'creep-tumor-burrowed 58.5 34.5 #:ready? #t))
    (hash-set! sst 'w39-nat-tumors (list (canary-bldg-tag ct1) (canary-bldg-tag ct2)))
    (refresh-creep-grid! w)
    (for ([fs (in-list '((barracks-flying 34.5 30.5) (factory-flying 37.5 30.5) (starport-flying 40.5 30.5)))])
      (define fb (spawn-bldg! w 1 (first fs) (second fs) (third fs) #:ready? #t))
      (set-canary-bldg-flying?! fb #t))
    (for ([i (in-range 6)])
      (define er (spawn-unit! w 2 'roach (+ 96.0 (* 0.5 i)) 62.0 #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag er) (+ frame 900)))
    (set-canary-world-minerals! w 340)
    (set-canary-world-gas! w 90)
    (hash-set! sst 'watch-46-39-block #t))
  (when (fire-once? sst 'w39-s17-clear-a sec 232.0)
    (hash-set! sst 'watch-46-39-block #f)
    (for ([b (in-list (canary-world-buildings w))]
          #:when (memv (canary-bldg-tag b) (hash-ref sst 'w39-nat-tumors '())))
      (set-canary-bldg-hp! b 0.0))
    (for ([eu (in-list (canary-world-units w))] #:when (= (canary-unit-owner eu) 2))
      (set-canary-unit-hp! eu 0.0))
    (refresh-creep-grid! w))
  ;; Window B (598s -> 602s..665s): 6 bases + contested outer 5th/6th + continuous front combat + unbound CG 8 EBay/Armory
  (when (fire-once? sst 'w39-s17-stage-6b sec 598.0)
    (for ([b (in-list (canary-world-buildings w))]
          #:when (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                      (memq (canary-bldg-type b) '(engineering-bay armory starport starport-flying starport-techlab starport-reactor fusion-core))))
      (set-canary-bldg-hp! b 0.0))
    (for ([idx (in-range 7)] [pt (in-list (take PLAYER-BASE-SITES 7))])
      (define want-t (if (< idx 3) 'orbital-command 'planetary-fortress))
      (define ex-b
        (findf (lambda (b) (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                                (memq (canary-bldg-type b) '(command-center orbital-command planetary-fortress))
                                (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) (car pt) (cdr pt)) 8.0)))
               (canary-world-buildings w)))
      (define tb (or ex-b (spawn-bldg! w 1 want-t (car pt) (cdr pt) #:ready? #t)))
      (set-canary-bldg-type! tb want-t)
      (when (eq? want-t 'planetary-fortress)
        (set-canary-bldg-max-hp! tb 5500.0)
        (set-canary-bldg-hp! tb 5500.0)))
    (for ([g (in-list (filter (lambda (r) (and (eq? (canary-resource-kind r) 'geyser) (<= (canary-resource-base-idx r) 3)))
                              (canary-world-resources w)))])
      (unless (for/or ([b (in-list (canary-world-buildings w))])
                (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0) (eq? (canary-bldg-type b) 'refinery)
                     (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) (canary-resource-x g) (canary-resource-y g)) 3.0)))
        (spawn-bldg! w 1 'refinery (canary-resource-x g) (canary-resource-y g) #:ready? #t)))
    (for ([k (in-range 16)]) (spawn-bldg! w 1 'supply-depot-lowered (+ 18.5 (* 1.6 k)) 19.5 #:ready? #t))
    (unless (ally-has-prereq? w 'factory)
      (define fc0 (spawn-bldg! w 1 'factory 24.5 22.0 #:ready? #t))
      (define ftl0 (spawn-bldg! w 1 'factory-techlab 27.0 21.5 #:ready? #t))
      (set-canary-bldg-addon-tag! fc0 (canary-bldg-tag ftl0))
      (set-canary-bldg-addon-kind! fc0 'techlab))
    (spawn-bldg! w 1 'fusion-core 31.5 22.0 #:ready? #t)
    (define sp1 (spawn-bldg! w 1 'starport 35.5 22.0 #:ready? #t))
    (define srx (spawn-bldg! w 1 'starport-reactor 38.0 21.5 #:ready? #t))
    (set-canary-bldg-addon-tag! sp1 (canary-bldg-tag srx))
    (set-canary-bldg-addon-kind! sp1 'reactor)
    (spawn-bldg! w 1 'starport 41.5 22.0 #:ready? #t)
    (set-canary-world-researched-upgrades! w '(stimpack combat-shield concussive-shells))
    (define cur-w (count (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0) (eq? (canary-unit-type u) 'scv)))
                         (canary-world-units w)))
    (for ([i (in-range (max 0 (- 66 cur-w)))])
      (define pt (list-ref (take PLAYER-BASE-SITES 4) (modulo i 4)))
      (spawn-unit! w 1 'scv (+ (car pt) 1.5) (+ (cdr pt) 1.5)))
    (for ([u (in-list (canary-world-units w))]
          #:when (and (> (canary-unit-hp u) 0.0) (or (= (canary-unit-owner u) 2) (not (eq? (canary-unit-type u) 'scv)))))
      (set-canary-unit-hp! u 0.0))
    (for ([i (in-range 18)])
      (define m (spawn-unit! w 1 'marine (+ 89.5 (* 0.35 (modulo i 6))) (+ 89.5 (* 0.35 (quotient i 6)))))
      (set-canary-unit-max-hp! m 320.0) (set-canary-unit-hp! m 320.0))
    (for ([i (in-range 5)])
      (define tk (spawn-unit! w 1 'siege-tank-sieged (+ 88.2 (* 0.7 i)) 88.2))
      (set-canary-unit-max-hp! tk 700.0) (set-canary-unit-hp! tk 700.0))
    (for ([i (in-range 6)]) (spawn-unit! w 1 'viking-fighter (+ 89.0 (* 0.5 i)) 90.5))
    (for ([pt (in-list '((143.5 . 165.5) (161.5 . 133.5) (117.5 . 161.5)))])
      (define eh (spawn-bldg! w 2 'hatchery (car pt) (cdr pt) #:ready? #t))
      (set-canary-bldg-ever-seen-by-ally?! eh #t))
    (for ([i (in-range 12)])
      (define er (spawn-unit! w 2 'roach (+ 95.5 (* 0.45 (modulo i 4))) (+ 95.5 (* 0.45 (quotient i 4))) #:order-ab 18))
      (set-canary-unit-max-hp! er 1200.0) (set-canary-unit-hp! er 1200.0)
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag er) (+ frame 2200)))
    (for ([i (in-range 3)])
      (define ebl (spawn-unit! w 2 'brood-lord (+ 96.5 (* 0.8 i)) 96.5 #:order-ab 18))
      (set-canary-unit-max-hp! ebl 900.0) (set-canary-unit-hp! ebl 900.0)
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag ebl) (+ frame 2200)))
    (for ([opt (in-list '((111.0 . 50.5) (60.5 . 126.5)))])
      (for ([i (in-range 5)])
        (define cr (spawn-unit! w 2 'roach (+ (car opt) (* 0.4 i)) (cdr opt) #:order-ab 18))
        (set-canary-unit-max-hp! cr 900.0) (set-canary-unit-hp! cr 900.0)
        (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag cr) (+ frame 2200))))
    (define mst0 (rt-macro-engine-state (canary-world-runtime w)))
    (when (macro-engine-state? mst0)
      (set-macro-engine-state-cap-air-latched?! mst0 #t)))
  (when (fire-once? sst 'w39-s17-spawn-unbound-cg8 sec 602.0)
    (define eb (spawn-bldg! w 1 'engineering-bay 25.5 29.5 #:ready? #t))
    (define ar (spawn-bldg! w 1 'armory 25.5 33.5 #:ready? #t))
    (hash-set! sst 'w39-unbound-ebay-tag (canary-bldg-tag eb))
    (hash-set! sst 'w39-unbound-armory-tag (canary-bldg-tag ar))
    (set-canary-world-minerals! w 1450)
    (set-canary-world-gas! w 850)
    (hash-set! sst 'watch-6b-cg8-crisis #t))
  (when (hash-ref sst 'watch-6b-cg8-crisis #f)
    (set-canary-world-minerals! w (max 950 (canary-world-minerals w)))
    (set-canary-world-gas! w (max 450 (canary-world-gas w)))))

(define (script-w39-scen18! w sst frame sec)
  (case (canary-world-subrun-id w)
    [(zerg_workerrush_nuke_peel_lurker_carrier)
     (when (fire-once? sst 'w39-wr-start sec 35.0)
       (for ([u (in-list (canary-world-units w))]
             #:when (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0)
                         (not (memq (canary-unit-type u) '(drone overlord larva egg)))))
         (set-canary-unit-hp! u 0.0))
       (define cur-d (count (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0) (eq? (canary-unit-type u) 'drone)))
                            (canary-world-units w)))
       (for ([_ (in-range (max 0 (- 15 cur-d)))]) (spawn-unit! w 1 'drone 33.8 33.8))
       (for ([i (in-range 8)])
         (define ep (spawn-unit! w 2 'probe (+ 35.6 (* 0.28 (modulo i 4))) (+ 34.4 (* 0.32 (quotient i 4)))
                                 #:order-ab 23 #:order-tx 33.5 #:order-ty 33.5))
         (when (= i 0) (set-canary-unit-shield! ep 6.0)))
       (hash-set! sst 'worker-rush-watch #t))
     (when (fire-once? sst 'w39-wr-end sec 82.0)
       (hash-set! sst 'worker-rush-watch #f)
       (for ([eu (in-list (canary-world-units w))] #:when (= (canary-unit-owner eu) 2))
         (set-canary-unit-hp! eu 0.0)))
     (when (fire-once? sst 'w39-nuke-prep sec 108.0)
       (unless (for/or ([b (in-list (canary-world-buildings w))])
                 (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                      (memq (canary-bldg-type b) '(hatchery lair hive))
                      (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) 56.5 34.5) 8.0)))
         (spawn-bldg! w 1 'hatchery 56.5 34.5 #:ready? #t))
       (define nat-mp
         (findf (lambda (r) (and (eq? (canary-resource-kind r) 'mineral) (= (canary-resource-base-idx r) 1)))
                (canary-world-resources w)))
       (for ([i (in-range 10)])
         (spawn-unit! w 1 'drone (+ 55.8 (* 0.3 (modulo i 5))) (+ 33.8 (* 0.4 (quotient i 5)))
                      #:order-ab (if nat-mp 3666 0) #:order-tgt (if nat-mp (canary-resource-tag nat-mp) 0)))
       (for ([i (in-range 6)]) (spawn-unit! w 1 'roach (+ 94.5 (* 0.4 i)) 94.5))
       (define est (spawn-unit! w 2 'stalker 99.0 99.0 #:order-ab 18))
       (set-canary-unit-max-hp! est 600.0) (set-canary-unit-hp! est 600.0)
       (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag est) (+ frame 400)))
     (when (fire-once? sst 'w39-nuke-drop sec 113.0)
       (set-canary-world-effects!
        w (cons (canary-effect 'nuke-dot 2 56.5 34.5 8.0 0.0 14.0)
                (canary-world-effects w))))
     (when (fire-once? sst 'w39-peel-stage-cg1 sec 150.0)
       (set-canary-world-effects! w '())
       (for ([pt (in-list '((56.5 . 34.5) (38.5 . 66.5)))])
         (unless (for/or ([b (in-list (canary-world-buildings w))])
                   (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                        (memq (canary-bldg-type b) '(hatchery lair hive))
                        (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) (car pt) (cdr pt)) 8.0)))
           (spawn-bldg! w 1 'hatchery (car pt) (cdr pt) #:ready? #t)))
       (for ([_ (in-range 16)]) (spawn-unit! w 1 'overlord 30.0 30.0))
       (for ([u (in-list (canary-world-units w))]
             #:when (and (> (canary-unit-hp u) 0.0)
                         (or (= (canary-unit-owner u) 2)
                             (not (memq (canary-unit-type u) '(drone overlord larva))))))
         (set-canary-unit-hp! u 0.0))
       (set-canary-world-researched-upgrades! w '(grooved-spines muscular-augments seismic-spines))
       (define vg-ts
         (append
          (for/list ([i (in-range 20)])
            (canary-unit-tag (spawn-unit! w 1 'hydralisk (+ 77.5 (* 0.35 (modulo i 5))) (+ 77.5 (* 0.35 (quotient i 5))))))
          (for/list ([i (in-range 6)])
            (canary-unit-tag (spawn-unit! w 1 'corruptor (+ 78.0 (* 0.45 i)) 79.0)))))
       (hash-set! sst 'w39-zerg-vg-tags vg-ts)
       (define lk-ts
         (for/list ([i (in-range 2)])
           (canary-unit-tag (spawn-unit! w 1 'lurker-burrowed (+ 76.5 (* 0.8 i)) 76.5))))
       (hash-set! sst 'w39-zerg-lurker-tags lk-ts)
       (define spot (spawn-unit! w 2 'stalker 84.5 84.5 #:order-ab 18))
       (set-canary-unit-max-hp! spot 900.0) (set-canary-unit-hp! spot 900.0)
       (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag spot) (+ frame 300)))
     (when (fire-once? sst 'w39-peel-unroot-carrier sec 164.0)
       (for ([eu (in-list (canary-world-units w))] #:when (= (canary-unit-owner eu) 2))
         (set-canary-unit-hp! eu 0.0))
       (for ([t (in-list (hash-ref sst 'w39-zerg-lurker-tags '()))] [k (in-naturals)])
         (define u (findf (lambda (x) (= (canary-unit-tag x) t)) (canary-world-units w)))
         (when (and u (> (canary-unit-hp u) 0.0))
           (set-canary-unit-type! u 'lurker-burrowed)
           (set-canary-unit-x! u (+ 76.5 (* 0.8 k)))
           (set-canary-unit-y! u 76.5)
           (set-canary-unit-order-ab-id! u 0)))
       (for ([t (in-list (hash-ref sst 'w39-zerg-vg-tags '()))] [k (in-naturals)])
         (define u (findf (lambda (x) (= (canary-unit-tag x) t)) (canary-world-units w)))
         (when (and u (> (canary-unit-hp u) 0.0))
           (set-canary-unit-x! u (+ 115.5 (* 0.35 (modulo k 6))))
           (set-canary-unit-y! u (+ 115.0 (* 0.4 (quotient k 6))))
           (set-canary-unit-max-hp! u 320.0) (set-canary-unit-hp! u 320.0)))
       (for ([i (in-range 2)])
         (define ec (spawn-unit! w 2 'carrier (+ 118.6 (* 0.7 i)) 115.8 #:order-ab 18))
         (set-canary-unit-max-hp! ec 1200.0) (set-canary-unit-hp! ec 1200.0)
         (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag ec) (+ frame 1500)))
       (for ([i (in-range 10)])
         (define ei (spawn-unit! w 2 'interceptor (+ 116.2 (* 0.22 (modulo i 5))) (+ 115.2 (* 0.4 (quotient i 5))) #:order-ab 18))
         (set-canary-unit-hp! ei 5.0) (set-canary-unit-shield! ei 0.0)
         (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag ei) (+ frame 1500)))
       (set-canary-world-minerals! w 15)
       (set-canary-world-gas! w 5))
     (when (fire-once? sst 'w39-peel-runby sec 174.0)
       (for ([i (in-range 4)])
         (define ez (spawn-unit! w 2 'zealot (+ 57.5 (* 0.35 i)) 35.5 #:order-ab 23 #:order-tx 56.5 #:order-ty 34.5))
         (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag ez) (+ frame 1500)))
       (hash-set! sst 'watch-35pct-peel #t))
     (when (>= sec 164.0)
       (set-canary-world-minerals! w 15)
       (set-canary-world-gas! w 5))]

    [(terran_offscreen_unroot_390_2560_2097)
     (when (fire-once? sst 'w39-t-stage-cg1 sec 45.0)
       (for ([k (in-range 8)]) (spawn-bldg! w 1 'supply-depot-lowered (+ 20.0 (* 1.9 k)) 21.0 #:ready? #t))
       (for ([u (in-list (canary-world-units w))]
             #:when (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0) (not (eq? (canary-unit-type u) 'scv))))
         (set-canary-unit-hp! u 0.0))
       (define tvg
         (append
          (for/list ([i (in-range 12)])
            (canary-unit-tag (spawn-unit! w 1 'marine (+ 75.0 (* 0.35 (modulo i 4))) (+ 75.0 (* 0.35 (quotient i 4))))))
          (for/list ([i (in-range 4)])
            (canary-unit-tag (spawn-unit! w 1 'marauder (+ 76.0 (* 0.4 i)) 76.2)))))
       (hash-set! sst 'w39-terran-vg-tags tvg)
       (define tks (for/list ([i (in-range 2)]) (canary-unit-tag (spawn-unit! w 1 'siege-tank-sieged (+ 73.5 (* 0.8 i)) 74.0))))
       (define lbs (for/list ([i (in-range 2)]) (canary-unit-tag (spawn-unit! w 1 'liberator-ag (+ 74.0 (* 0.8 i)) 75.2))))
       (define wms (for/list ([i (in-range 2)]) (canary-unit-tag (spawn-unit! w 1 'widow-mine-burrowed (+ 73.8 (* 0.8 i)) 73.2))))
       (hash-set! sst 'w39-terran-static-specs (list (cons 'siege-tank-sieged tks) (cons 'liberator-ag lbs) (cons 'widow-mine-burrowed wms)))
       (define sr (spawn-unit! w 2 'roach 83.0 83.0 #:order-ab 18))
       (set-canary-unit-max-hp! sr 900.0) (set-canary-unit-hp! sr 900.0)
       (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag sr) (+ frame 300)))
     (when (fire-once? sst 'w39-t-advance-vg sec 58.0)
       (for ([eu (in-list (canary-world-units w))] #:when (= (canary-unit-owner eu) 2))
         (set-canary-unit-hp! eu 0.0))
       (for ([sp (in-list (hash-ref sst 'w39-terran-static-specs '()))])
         (define rsym (car sp))
         (for ([t (in-list (cdr sp))] [k (in-naturals)])
           (define u (findf (lambda (x) (= (canary-unit-tag x) t)) (canary-world-units w)))
           (when (and u (> (canary-unit-hp u) 0.0))
             (set-canary-unit-type! u rsym)
             (set-canary-unit-x! u (+ 73.5 (* 0.8 k)))
             (set-canary-unit-y! u 74.0)
             (set-canary-unit-order-ab-id! u 0))))
       (for ([t (in-list (hash-ref sst 'w39-terran-vg-tags '()))] [k (in-naturals)])
         (define u (findf (lambda (x) (= (canary-unit-tag x) t)) (canary-world-units w)))
         (when (and u (> (canary-unit-hp u) 0.0))
           (set-canary-unit-x! u (+ 114.0 (* 0.35 (modulo k 4))))
           (set-canary-unit-y! u (+ 114.0 (* 0.4 (quotient k 4))))
           (set-canary-unit-max-hp! u 300.0) (set-canary-unit-hp! u 300.0)))
       (for ([i (in-range 6)])
         (define er (spawn-unit! w 2 'roach (+ 119.5 (* 0.45 i)) 119.5 #:order-ab 18))
         (set-canary-unit-max-hp! er 900.0) (set-canary-unit-hp! er 900.0)
         (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag er) (+ frame 1200)))
       (set-canary-world-minerals! w 15)
       (set-canary-world-gas! w 5))]

    [(protoss_vc_followup_grad_and_4nexus_6fac)
     (when (fire-once? sst 'w39-vc-commit sec 135.0)
       (spawn-bldg! w 1 'pylon 122.0 138.0 #:ready? #t)
       (for ([k (in-range 3)]) (spawn-bldg! w 1 'gateway (+ 120.0 (* 2.5 k)) 136.0 #:ready? #t))
       (for ([i (in-range 6)]) (spawn-unit! w 1 'zealot (+ 136.0 (* 0.4 i)) 156.0))
       (for ([eb (in-list (canary-world-buildings w))] #:when (= (canary-bldg-owner eb) 2))
         (set-canary-bldg-ever-seen-by-ally?! eb #t))
       (for ([pt (in-list '((163.0 . 163.0) (165.5 . 163.0)))])
         (define erx (spawn-bldg! w 2 'barracks (car pt) (cdr pt) #:ready? #t))
         (set-canary-bldg-ever-seen-by-ally?! erx #t))
       (define ecc (spawn-bldg! w 2 'command-center 143.5 165.5 #:ready? #t))
       (set-canary-bldg-max-hp! ecc 12000.0) (set-canary-bldg-hp! ecc 12000.0)
       (set-canary-bldg-ever-seen-by-ally?! ecc #t))
     (when (fire-once? sst 'w39-vc-followup sec 180.0)
       (set-canary-world-minerals! w 520))
     (when (fire-once? sst 'w39-stage-3nexus-5fac sec 200.0)
       (define l2s-p (rt-l2-scratch (canary-world-runtime w)))
       (when (hash? (hash-ref l2s-p 'v2-construction-table #f))
         (hash-clear! (hash-ref l2s-p 'v2-construction-table)))
       (hash-remove! l2s-p 'v2-pending-expand-escrow)
       (for ([u (in-list (canary-world-units w))]
             #:when (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0) (eq? (canary-unit-type u) 'probe)))
         (set-canary-unit-order-ab-id! u 0)
         (set-canary-unit-order-tx! u #f)
         (set-canary-unit-order-ty! u #f))
       (for ([b (in-list (canary-world-buildings w))] #:when (= (canary-bldg-owner b) 1))
         (set-canary-bldg-hp! b 0.0))
       (for ([pt (in-list (take PLAYER-BASE-SITES 3))])
         (spawn-bldg! w 1 'nexus (car pt) (cdr pt) #:ready? #t))
       (for ([g (in-list (filter (lambda (r) (and (eq? (canary-resource-kind r) 'geyser) (<= (canary-resource-base-idx r) 1)))
                                 (canary-world-resources w)))])
         (spawn-bldg! w 1 'assimilator (canary-resource-x g) (canary-resource-y g) #:ready? #t))
       (for ([k (in-range 10)]) (spawn-bldg! w 1 'pylon (+ 20.0 (* 2.4 k)) 21.5 #:ready? #t))
       (spawn-bldg! w 1 'pylon 35.0 35.0 #:ready? #t)
       (spawn-bldg! w 1 'pylon 58.5 36.5 #:ready? #t)
       (for ([ts (in-list '((cybernetics-core 34.5 29.0) (twilight-council 37.5 29.0) (forge 31.5 29.0) (robotics-bay 37.5 32.0)))])
         (spawn-bldg! w 1 (first ts) (second ts) (third ts) #:ready? #t))
       (for ([k (in-range 3)])
         (define wg (spawn-bldg! w 1 'warp-gate (+ 31.5 (* 3.0 k)) 37.5 #:ready? #t))
         (set-canary-bldg-warp-cd-sec! wg 22.0))
       (define rf (spawn-bldg! w 1 'robotics-facility 28.5 34.5 #:ready? #t))
       (set-canary-bldg-orders! rf (list (canary-order 978 'colossus 'train 0 0.0 0.0 0 1200)))
       (define sg (spawn-bldg! w 1 'stargate 28.5 31.5 #:ready? #t))
       (set-canary-bldg-orders! sg (list (canary-order 950 'void-ray 'train 0 0.0 0.0 0 1200)))
       (define cur-p (count (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0) (eq? (canary-unit-type u) 'probe)))
                            (canary-world-units w)))
       (for ([i (in-range (max 0 (- 52 cur-p)))])
         (define pt (list-ref (take PLAYER-BASE-SITES 3) (modulo i 3)))
         (spawn-unit! w 1 'probe (+ (car pt) 1.5) (+ (cdr pt) 1.5)))
       (for ([i (in-range 8)]) (spawn-unit! w 1 'stalker (+ 60.0 (* 0.4 i)) 38.0))
       (set-canary-world-researched-upgrades! w '(warp-gate-research blink))
       (define mstp (rt-macro-engine-state (canary-world-runtime w)))
       (when (macro-engine-state? mstp)
         (set-macro-engine-state-bo-handoff-active?! mstp #t))
       (set-canary-world-minerals! w 650)
       (set-canary-world-gas! w 260)
       (hash-set! sst 'watch-4nexus-6fac #t))
     (when (and (hash-ref sst 'watch-4nexus-6fac #f) (< sec 250.0))
       (set-canary-world-minerals! w (min 760 (max 520 (canary-world-minerals w))))
       (set-canary-world-gas! w (max 220 (canary-world-gas w))))]
    [else (void)]))

(define (script-w40-clear-combat-units! w)
  (for ([u (in-list (canary-world-units w))]
        #:when (and (> (canary-unit-hp u) 0.0)
                    (or (= (canary-unit-owner u) 2)
                        (not (memq (canary-unit-type u) '(scv probe drone mule larva egg overlord))))))
    (set-canary-unit-hp! u 0.0)))

(define (script-w40-scen19-pvt-phase1! w sst frame sec)
  (when (fire-once? sst 'w40-pvt-5b-stage sec 18.0)
    (for ([pt (in-list (take PLAYER-BASE-SITES 5))])
      (unless (for/or ([b (in-list (canary-world-buildings w))])
                (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0) (eq? (canary-bldg-type b) 'nexus)
                     (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) (car pt) (cdr pt)) 6.0)))
        (spawn-bldg! w 1 'nexus (car pt) (cdr pt) #:ready? #t)))
    (for ([g (in-list (filter (lambda (r) (and (eq? (canary-resource-kind r) 'geyser) (<= (canary-resource-base-idx r) 3)))
                              (canary-world-resources w)))])
      (spawn-bldg! w 1 'assimilator (canary-resource-x g) (canary-resource-y g) #:ready? #t))
    (for ([k (in-range 14)]) (spawn-bldg! w 1 'pylon (+ 18.0 (* 2.0 k)) 21.5 #:ready? #t))
    (spawn-bldg! w 1 'pylon 35.0 35.0 #:ready? #t)
    (spawn-bldg! w 1 'pylon 58.5 36.5 #:ready? #t)
    (for ([ts (in-list '((cybernetics-core 31.5 28.5) (twilight-council 34.5 28.5) (templar-archive 37.5 28.5)
                         (robotics-facility 28.5 31.5) (robotics-facility 28.5 34.5) (robotics-bay 25.5 31.5)
                         (stargate 25.5 34.5) (forge 40.5 28.5) (forge 40.5 31.5)))])
      (spawn-bldg! w 1 (first ts) (second ts) (third ts) #:ready? #t))
    (for ([k (in-range 8)])
      (spawn-bldg! w 1 'warp-gate (+ 24.5 (* 2.5 k)) 38.0 #:ready? #t))
    (define cur-p (count (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0) (eq? (canary-unit-type u) 'probe)))
                         (canary-world-units w)))
    (for ([i (in-range (max 0 (- 66 cur-p)))])
      (define pt (list-ref (take PLAYER-BASE-SITES 5) (modulo i 5)))
      (spawn-unit! w 1 'probe (+ (car pt) 1.5) (+ (cdr pt) 1.5)))
    (set-canary-world-researched-upgrades!
     w '(warp-gate-research charge blink psi-storm extended-thermal-lance protoss-ground-weapons-2 protoss-ground-armor-2))
    (define mstp (rt-macro-engine-state (canary-world-runtime w)))
    (when (macro-engine-state? mstp) (set-macro-engine-state-bo-handoff-active?! mstp #t))
    (script-w40-clear-combat-units! w)
    (for ([i (in-range 8)]) (spawn-unit! w 1 'zealot (+ 95.5 (* 0.35 (modulo i 4))) (+ 95.5 (* 0.35 (quotient i 4)))))
    (for ([i (in-range 8)]) (spawn-unit! w 1 'stalker (+ 96.0 (* 0.35 (modulo i 4))) (+ 96.0 (* 0.35 (quotient i 4)))))
    (for ([i (in-range 2)]) (spawn-unit! w 1 'archon (+ 96.2 (* 0.6 i)) 95.2))
    (for ([i (in-range 2)]) (spawn-unit! w 1 'colossus (+ 95.2 (* 0.6 i)) 96.2))
    (for ([i (in-range 2)]) (spawn-unit! w 1 'immortal (+ 95.8 (* 0.6 i)) 95.8))
    (define prm (spawn-unit! w 1 'warp-prism 91.0 91.0))
    (hash-set! sst 'w40-escort-prism-tag (canary-unit-tag prm))
    (for ([pt (in-list (take ENEMY-BASE-SITES 4))] [idx (in-naturals)])
      (define eb (spawn-bldg! w 2 (if (= idx 3) 'planetary-fortress 'orbital-command) (car pt) (cdr pt) #:ready? #t))
      (set-canary-bldg-ever-seen-by-ally?! eb #t))
    (for ([i (in-range 24)])
      (define em (spawn-unit! w 2 'marine (+ 156.0 (* 0.4 (modulo i 6))) (+ 156.0 (* 0.4 (quotient i 6))) #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag em) (+ frame 3200)))
    (for ([i (in-range 10)])
      (define emr (spawn-unit! w 2 'marauder (+ 158.0 (* 0.45 (modulo i 5))) (+ 158.0 (* 0.45 (quotient i 5))) #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag emr) (+ frame 3200)))
    (for ([i (in-range 8)])
      (define etk (spawn-unit! w 2 'siege-tank-sieged (+ 159.0 (* 0.7 (modulo i 4))) (+ 159.0 (* 0.7 (quotient i 4))) #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag etk) (+ frame 3200)))
    (set-canary-world-minerals! w 1600)
    (set-canary-world-gas! w 950)
    (hash-set! sst 'watch-pvt-5base-comp #t))
  (when (and (hash-ref sst 'watch-pvt-5base-comp #f) (< sec 79.0))
    (set-canary-world-minerals! w (max 900 (canary-world-minerals w)))
    (set-canary-world-gas! w (max 500 (canary-world-gas w)))))

(define (script-w40-scen19-pvt-phase2! w sst frame sec)
  (when (fire-once? sst 'w40-pvt-storm-col sec 80.0)
    (hash-set! sst 'watch-pvt-5base-comp #f)
    (set-canary-world-minerals! w 15)
    (set-canary-world-gas! w 5)
    (for ([b (in-list (canary-world-buildings w))] #:when (= (canary-bldg-owner b) 1))
      (set-canary-bldg-orders! b '()))
    (script-w40-clear-combat-units! w)
    (for ([i (in-range 8)])
      (define zl (spawn-unit! w 1 'zealot 100.8 (+ 98.4 (* 0.42 i))))
      (set-canary-unit-max-hp! zl 320.0) (set-canary-unit-hp! zl 320.0))
    (for ([i (in-range 3)]) (spawn-unit! w 1 'archon 100.3 (+ 99.0 (* 0.9 i))))
    (for ([i (in-range 6)]) (spawn-unit! w 1 'stalker 99.8 (+ 98.5 (* 0.55 i))))
    (for ([hy (in-list '(99.5 100.5))])
      (define ht (spawn-unit! w 1 'high-templar 99.4 hy))
      (set-canary-unit-energy! ht 135.0))
    (define col-ts
      (for/list ([i (in-range 4)])
        (define cu (spawn-unit! w 1 'colossus 100.0 (+ 98.8 (* 0.8 i))))
        (set-canary-unit-max-hp! cu 450.0) (set-canary-unit-hp! cu 450.0)
        (canary-unit-tag cu)))
    (hash-set! sst 'w40-cooling-colossus-tags col-ts)
    (for ([i (in-range 14)])
      (define em (spawn-unit! w 2 'marine (+ 104.8 (* 0.25 (modulo i 4))) (+ 99.0 (* 0.55 (quotient i 4))) #:order-ab 18))
      (set-canary-unit-max-hp! em 220.0) (set-canary-unit-hp! em 220.0)
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag em) (+ frame 900)))
    (for ([i (in-range 4)])
      (define etk (spawn-unit! w 2 'siege-tank-sieged 111.2 (+ 98.8 (* 0.8 i)) #:order-ab 18))
      (set-canary-unit-max-hp! etk 700.0) (set-canary-unit-hp! etk 700.0)
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag etk) (+ frame 900))))
  (when (<= 80.0 sec 112.0)
    (set-canary-world-minerals! w 15)
    (set-canary-world-gas! w 5)
    (define wcd-ht (hash-ref! sst 'unit-weapon-cd-ht (lambda () (make-hasheqv))))
    (for ([ct (in-list (hash-ref sst 'w40-cooling-colossus-tags '()))])
      (hash-set! wcd-ht ct 24)))
  (when (fire-once? sst 'w40-pvt-30sup-regroup sec 116.0)
    (script-w40-clear-combat-units! w)
    (for ([i (in-range 7)]) (spawn-unit! w 1 'stalker (+ 58.0 (* 0.4 i)) 44.0))
    (for ([i (in-range 8)]) (spawn-unit! w 1 'zealot (+ 58.5 (* 0.4 i)) 45.0))
    (for ([i (in-range 24)])
      (define em (spawn-unit! w 2 'marine (+ 152.0 (* 0.4 (modulo i 6))) (+ 152.0 (* 0.4 (quotient i 6))) #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag em) (+ frame 2400)))
    (for ([i (in-range 12)])
      (define emr (spawn-unit! w 2 'marauder (+ 154.0 (* 0.4 (modulo i 6))) (+ 154.0 (* 0.4 (quotient i 6))) #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag emr) (+ frame 2400)))
    (for ([i (in-range 10)])
      (define etk (spawn-unit! w 2 'siege-tank-sieged (+ 155.0 (* 0.6 (modulo i 5))) (+ 155.0 (* 0.6 (quotient i 5))) #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag etk) (+ frame 2400)))
    (hash-set! sst 'watch-30sup-regroup #t)))

(define (script-w40-scen19-pvt-phase3! w sst frame sec)
  (when (fire-once? sst 'w40-pvt-full-commit sec 148.0)
    (hash-set! sst 'watch-30sup-regroup #f)
    (script-w40-clear-combat-units! w)
    (for ([i (in-range 20)]) (spawn-unit! w 1 'stalker (+ 121.0 (* 0.35 (modulo i 5))) (+ 121.0 (* 0.35 (quotient i 5)))))
    (for ([i (in-range 14)]) (spawn-unit! w 1 'zealot (+ 122.0 (* 0.35 (modulo i 7))) (+ 122.0 (* 0.35 (quotient i 7)))))
    (for ([i (in-range 7)]) (spawn-unit! w 1 'archon (+ 121.5 (* 0.5 i)) 121.5))
    (for ([i (in-range 12)])
      (define em (spawn-unit! w 2 'marine (+ 136.0 (* 0.4 (modulo i 4))) (+ 136.0 (* 0.4 (quotient i 4))) #:order-ab 18))
      (set-canary-unit-max-hp! em 300.0) (set-canary-unit-hp! em 300.0)
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag em) (+ frame 900)))
    (hash-set! sst 'watch-cohesion-pullback #t))
  (when (fire-once? sst 'w40-pvt-casualty-drop sec 164.0)
    (script-w40-clear-combat-units! w)
    (define vg-ts
      (append
       (for/list ([i (in-range 8)]) (canary-unit-tag (spawn-unit! w 1 'stalker (+ 125.0 (* 0.35 (modulo i 4))) (+ 125.0 (* 0.35 (quotient i 4))))))
       (for/list ([i (in-range 8)]) (canary-unit-tag (spawn-unit! w 1 'zealot (+ 125.5 (* 0.35 (modulo i 4))) (+ 125.5 (* 0.35 (quotient i 4))))))))
    (define rear-ts
      (append
       (for/list ([i (in-range 18)]) (canary-unit-tag (spawn-unit! w 1 'stalker (+ 72.0 (* 0.35 (modulo i 6))) (+ 72.0 (* 0.35 (quotient i 6))))))
       (for/list ([i (in-range 8)]) (canary-unit-tag (spawn-unit! w 1 'archon (+ 73.0 (* 0.5 i)) 73.0)))))
    (hash-set! sst 'w40-vanguard-tags vg-ts)
    (hash-set! sst 'w40-rear-reinforce-tags rear-ts)
    (hash-set! sst 'watch-casualty-pullback-active #t)
    (for ([i (in-range 22)])
      (define em (spawn-unit! w 2 'marine (+ 139.0 (* 0.4 (modulo i 6))) (+ 139.0 (* 0.4 (quotient i 6))) #:order-ab 18))
      (set-canary-unit-max-hp! em 240.0) (set-canary-unit-hp! em 240.0)
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag em) (+ frame 2200)))
    (for ([i (in-range 10)])
      (define etk (spawn-unit! w 2 'siege-tank-sieged (+ 141.0 (* 0.6 (modulo i 5))) (+ 141.0 (* 0.6 (quotient i 5))) #:order-ab 18))
      (set-canary-unit-max-hp! etk 700.0) (set-canary-unit-hp! etk 700.0)
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag etk) (+ frame 2200))))
  (when (>= sec 116.0)
    (set-canary-world-minerals! w 15)
    (set-canary-world-gas! w 5)))

(define (script-w40-scen19-turtle-pylon! w sst frame sec)
  (when (fire-once? sst 'w40-turtle-setup sec 15.0)
    (for ([pt (in-list (take PLAYER-BASE-SITES 4))])
      (define exb (findf (lambda (b) (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0) (eq? (canary-bldg-type b) 'nexus)
                                          (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) (car pt) (cdr pt)) 6.0)))
                         (canary-world-buildings w)))
      (define nx (or exb (spawn-bldg! w 1 'nexus (car pt) (cdr pt) #:ready? #t)))
      (set-canary-bldg-energy! nx 110.0))
    (for ([g (in-list (filter (lambda (r) (and (eq? (canary-resource-kind r) 'geyser) (<= (canary-resource-base-idx r) 3)))
                              (canary-world-resources w)))])
      (spawn-bldg! w 1 'assimilator (canary-resource-x g) (canary-resource-y g) #:ready? #t))
    (for ([k (in-range 14)]) (spawn-bldg! w 1 'pylon (+ 18.0 (* 2.0 k)) 21.5 #:ready? #t))
    (spawn-bldg! w 1 'pylon 35.0 35.0 #:ready? #t)
    (for ([ts (in-list '((cybernetics-core 31.5 28.5) (twilight-council 34.5 28.5) (robotics-facility 28.5 31.5) (stargate 28.5 34.5)))])
      (spawn-bldg! w 1 (first ts) (second ts) (third ts) #:ready? #t))
    (for ([k (in-range 6)]) (spawn-bldg! w 1 'warp-gate (+ 25.5 (* 2.6 k)) 38.0 #:ready? #t))
    (define cur-p (count (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0) (eq? (canary-unit-type u) 'probe)))
                         (canary-world-units w)))
    (for ([i (in-range (max 0 (- 62 cur-p)))])
      (define pt (list-ref (take PLAYER-BASE-SITES 4) (modulo i 4)))
      (spawn-unit! w 1 'probe (+ (car pt) 1.5) (+ (cdr pt) 1.5)))
    (set-canary-world-researched-upgrades! w '(warp-gate-research blink charge))
    (define mstp (rt-macro-engine-state (canary-world-runtime w)))
    (when (macro-engine-state? mstp) (set-macro-engine-state-bo-handoff-active?! mstp #t))
    (script-w40-clear-combat-units! w)
    (for ([i (in-range 15)]) (spawn-unit! w 1 'stalker (+ 115.0 (* 0.35 (modulo i 5))) (+ 115.0 (* 0.35 (quotient i 5)))))
    (for ([i (in-range 6)]) (spawn-unit! w 1 'zealot (+ 116.0 (* 0.35 i)) 116.2))
    (for ([i (in-range 3)]) (spawn-unit! w 1 'archon (+ 115.5 (* 0.5 i)) 115.8))
    (define opy (spawn-bldg! w 2 'pylon 120.5 120.5 #:ready? #t))
    (set-canary-bldg-ever-seen-by-ally?! opy #t)
    (define enx (spawn-bldg! w 2 'nexus 139.5 139.5 #:ready? #t))
    (set-canary-bldg-energy! enx 120.0) (set-canary-bldg-ever-seen-by-ally?! enx #t)
    (for ([i (in-range 8)])
      (define cn (spawn-bldg! w 2 'photon-cannon (+ 136.5 (* 1.1 (modulo i 4))) (+ 136.5 (* 1.2 (quotient i 4))) #:ready? #t))
      (set-canary-bldg-ever-seen-by-ally?! cn #t))
    (for ([i (in-range 6)])
      (define sb (spawn-bldg! w 2 'shield-battery (+ 137.5 (* 1.2 (modulo i 3))) (+ 138.0 (* 1.2 (quotient i 3))) #:ready? #t))
      (set-canary-bldg-energy! sb 100.0) (set-canary-bldg-ever-seen-by-ally?! sb #t))
    (for ([i (in-range 4)])
      (define ec (spawn-unit! w 2 'carrier (+ 138.5 (* 0.9 i)) 139.0 #:order-ab 18))
      (define et (spawn-unit! w 2 'tempest (+ 138.5 (* 0.9 i)) 140.2 #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag ec) (+ frame 3600))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag et) (+ frame 3600)))
    (for ([i (in-range 12)])
      (define ei (spawn-unit! w 2 'interceptor (+ 125.5 (* 0.4 (modulo i 4))) (+ 125.5 (* 0.4 (quotient i 4))) #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag ei) (+ frame 3600)))
    (set-canary-world-minerals! w 1800)
    (set-canary-world-gas! w 1200)
    (hash-set! sst 'watch-turtle-standoff #t))
  (when (and (hash-ref sst 'watch-turtle-standoff #f) (< sec 132.0))
    (set-canary-world-minerals! w (max 950 (canary-world-minerals w)))
    (set-canary-world-gas! w (max 650 (canary-world-gas w))))
  (when (fire-once? sst 'w40-74-70-safe-pylon sec 134.0)
    (hash-set! sst 'watch-turtle-standoff #f)
    (hash-set! sst 'turtle-fleet-beacons
               (count (lambda (b) (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                                       (eq? (canary-bldg-type b) 'fleet-beacon)))
                      (canary-world-buildings w)))
    (hash-set! sst 'turtle-stargates
               (count (lambda (b) (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                                       (eq? (canary-bldg-type b) 'stargate)))
                      (canary-world-buildings w)))
    (define l2s-p (rt-l2-scratch (canary-world-runtime w)))
    (when (hash? (hash-ref l2s-p 'v2-construction-table #f))
      (hash-clear! (hash-ref l2s-p 'v2-construction-table)))
    (hash-remove! l2s-p 'v2-pending-build-escrow)
    (hash-remove! l2s-p 'v2-pending-expand-escrow)
    (set-canary-world-pending-warps! w '())
    (for ([b (in-list (canary-world-buildings w))]
          #:when (or (= (canary-bldg-owner b) 1)
                     (and (= (canary-bldg-owner b) 2) (> (dist2d (canary-bldg-x b) (canary-bldg-y b) 167.5 167.5) 8.0))))
      (set-canary-bldg-hp! b 0.0))
    (for ([u (in-list (canary-world-units w))]) (set-canary-unit-hp! u 0.0))
    ;; Exact 74/70 hard block: Main Nexus (+15) + besieged outer 3rd Nexus (82.5,38.5) (+15) + 5 Main Pylons (+40) = 70 cap,
    ;; PLUS incomplete Natural Nexus (pend-ths = 1) + unpowered frontline Gateway under enemy Colossus/Stalker fire!
    (spawn-bldg! w 1 'nexus 32.5 32.5 #:ready? #t)
    (spawn-bldg! w 1 'nexus 82.5 38.5 #:ready? #t)
    (spawn-bldg! w 1 'nexus 56.5 34.5 #:ready? #f #:build-frames 99999)
    (for ([k (in-range 5)]) (spawn-bldg! w 1 'pylon (+ 22.0 (* 2.4 k)) 22.0 #:ready? #t))
    (spawn-bldg! w 1 'cybernetics-core 24.5 25.5 #:ready? #t)
    (spawn-bldg! w 1 'gateway 79.5 38.5 #:ready? #t)
    (spawn-bldg! w 1 'gateway 39.5 35.5 #:ready? #t)
    (for ([i (in-range 42)])
      (spawn-unit! w 1 'probe (+ 30.5 (* 0.25 (modulo i 7))) (+ 30.5 (* 0.25 (quotient i 7)))))
    (for ([i (in-range 16)])
      (spawn-unit! w 1 'stalker (+ 41.0 (* 0.35 (modulo i 4))) (+ 33.5 (* 0.35 (quotient i 4)))))
    (define ecol (spawn-unit! w 2 'colossus 84.5 39.5 #:order-ab 18))
    (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag ecol) (+ frame 1800))
    (for ([i (in-range 5)])
      (define est (spawn-unit! w 2 'stalker (+ 83.5 (* 0.45 i)) 40.5 #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag est) (+ frame 1800)))
    (define-values (su74 sc70) (recompute-ally-supply w))
    (hash-set! sst 'block-74-70-init-used su74)
    (hash-set! sst 'block-74-70-init-cap sc70)
    (set-canary-world-minerals! w 360)
    (set-canary-world-gas! w 100)
    (hash-set! sst 'watch-74-70-safe-pylon #t)))

(define (script-w40-scen19! w sst frame sec)
  (case (canary-world-subrun-id w)
    [(protoss_5base_pvt_storm_colossus_prism_cohesion)
     (script-w40-scen19-pvt-phase1! w sst frame sec)
     (script-w40-scen19-pvt-phase2! w sst frame sec)
     (script-w40-scen19-pvt-phase3! w sst frame sec)]
    [(protoss_turtle_standoff_tempest_and_74_70_safe_pylon)
     (script-w40-scen19-turtle-pylon! w sst frame sec)]
    [else (void)]))

(define (script-w40-scen20-z213-phase1! w sst frame sec)
  (when (fire-once? sst 'w40-z213-init sec 16.0)
    (define mh (findf (lambda (b) (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                                       (memq (canary-bldg-type b) '(hatchery lair hive))
                                       (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) 32.5 32.5) 8.0)))
                      (canary-world-buildings w)))
    (when mh (set-canary-bldg-type! mh 'hive) (set-canary-bldg-max-hp! mh 2500.0) (set-canary-bldg-hp! mh 2500.0))
    (for ([pt (in-list (cdr PLAYER-BASE-SITES))])
      (unless (for/or ([b (in-list (canary-world-buildings w))])
                (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                     (memq (canary-bldg-type b) '(hatchery lair hive))
                     (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) (car pt) (cdr pt)) 8.0)))
        (spawn-bldg! w 1 'hatchery (car pt) (cdr pt) #:ready? #t)))
    (for ([g (in-list (filter (lambda (r) (and (eq? (canary-resource-kind r) 'geyser) (<= (canary-resource-base-idx r) 7)))
                              (canary-world-resources w)))])
      (spawn-bldg! w 1 'extractor (canary-resource-x g) (canary-resource-y g) #:ready? #t))
    (for ([ts (in-list '((spawning-pool 28.0 34.0) (roach-warren 28.0 30.0) (baneling-nest 25.5 35.0)
                         (hydralisk-den 30.5 28.0) (lurker-den 33.5 28.0) (infestation-pit 36.5 28.0)
                         (greater-spire 36.5 31.5) (evolution-chamber 25.5 32.0) (evolution-chamber 25.5 29.0)))])
      (spawn-bldg! w 1 (first ts) (second ts) (third ts) #:ready? #t))
    (for ([ti (in-range 213)])
      (define tx (+ 48.5 (* 4.2 (modulo ti 18))))
      (define ty (+ 48.5 (* 4.2 (quotient ti 18))))
      (define tb (spawn-bldg! w 1 'creep-tumor-burrowed tx ty #:ready? #t))
      (set-canary-bldg-tumor-cd-sec! tb 0.0)
      (when (< ti 150)
        (set-canary-bldg-tumor-used?! tb #t)
        (set-add! (live-bot-runtime-used-creep-tumors (canary-world-runtime w)) (canary-bldg-tag tb))))
    (refresh-creep-grid! w)
    (for ([_ (in-range 22)]) (spawn-unit! w 1 'overlord 30.0 30.0))
    (define cur-d (count (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0) (eq? (canary-unit-type u) 'drone)))
                         (canary-world-units w)))
    (for ([i (in-range (max 0 (- 74 cur-d)))])
      (define pt (list-ref PLAYER-BASE-SITES (modulo i 8)))
      (spawn-unit! w 1 'drone (+ (car pt) 1.5) (+ (cdr pt) 1.5)))
    (for ([i (in-range 8)])
      (define pt (list-ref PLAYER-BASE-SITES i))
      (spawn-unit! w 1 'queen (+ (car pt) 2.2) (+ (cdr pt) 2.2)))
    (set-canary-world-researched-upgrades!
     w '(metabolic-boost grooved-spines muscular-augments zerg-missile-weapons-2 zerg-ground-armor-2))
    (define mstz (rt-macro-engine-state (canary-world-runtime w)))
    (when (macro-engine-state? mstz) (set-macro-engine-state-bo-handoff-active?! mstz #t))
    (for ([i (in-range 14)]) (spawn-unit! w 1 'hydralisk (+ 106.0 (* 0.35 (modulo i 5))) (+ 106.0 (* 0.35 (quotient i 5)))))
    (for ([i (in-range 8)]) (spawn-unit! w 1 'corruptor (+ 107.0 (* 0.4 (modulo i 4))) (+ 107.0 (* 0.4 (quotient i 4)))))
    (for ([vy (in-list '(108.2 109.2))])
      (define vp (spawn-unit! w 1 'viper 108.5 vy))
      (set-canary-unit-energy! vp 185.0))
    (for ([i (in-range 3)])
      (define et (spawn-unit! w 2 'tempest (+ 115.2 (* 0.7 i)) (+ 108.5 (* 0.6 i)) #:order-ab 18))
      (set-canary-unit-max-hp! et 600.0) (set-canary-unit-hp! et 600.0)
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag et) (+ frame 1200)))
    (hash-set! sst 'pre-213-child-tumors (canary-world-child-tumors-spread w))
    (set-canary-world-minerals! w 1800)
    (set-canary-world-gas! w 1200)
    (hash-set! sst 'watch-zerg-cap-air-phase1 #t))
  (when (fire-once? sst 'w40-z213-arm-perf sec 38.0)
    (collect-garbage 'minor)
    (hash-set! sst 'zerg-213tumor-perf-armed #t)))

(define (script-w40-scen20-z213-phase2! w sst frame sec)
  (when (fire-once? sst 'w40-z213-clear-air-caustic-bl sec 70.0)
    (hash-set! sst 'watch-zerg-cap-air-phase1 #f)
    (hash-set! sst 'zerg-213tumor-perf-armed #f)
    (hash-set! sst 'post-213-excess-spreads
               (- (canary-world-child-tumors-spread w) (hash-ref sst 'pre-213-child-tumors 0)))
    (define mstz (rt-macro-engine-state (canary-world-runtime w)))
    (when (macro-engine-state? mstz) (set-macro-engine-state-cap-air-latched?! mstz #t))
    (define cleared-enemy-tags '())
    (for ([u (in-list (canary-world-units w))]
          #:when (and (> (canary-unit-hp u) 0.0)
                      (or (= (canary-unit-owner u) 2)
                          (not (memq (canary-unit-type u) '(drone overlord queen larva))))))
      (when (= (canary-unit-owner u) 2)
        (set! cleared-enemy-tags (cons (canary-unit-tag u) cleared-enemy-tags)))
      (set-canary-unit-hp! u 0.0))
    (set-canary-world-dead-tags-step! w (append cleared-enemy-tags (canary-world-dead-tags-step w)))
    ;; 8 front Corruptors within 6t of enemy Nexus + 2 PhotonCannons (1,600 EHP >> 672 threshold) + 4 safe staging Corruptors
    (for ([i (in-range 8)])
      (define cu (spawn-unit! w 1 'corruptor (+ 120.5 (* 0.35 (modulo i 4))) (+ 125.5 (* 0.5 (quotient i 4)))))
      (set-canary-unit-max-hp! cu 500.0) (set-canary-unit-hp! cu 500.0))
    (for ([i (in-range 4)]) (spawn-unit! w 1 'corruptor (+ 58.0 (* 0.5 i)) 36.0))
    (for ([i (in-range 22)]) (spawn-unit! w 1 'roach (+ 58.0 (* 0.35 (modulo i 6))) (+ 38.0 (* 0.35 (quotient i 6)))))
    (for ([k (in-range 10)]) (spawn-unit! w 1 'larva (+ 31.0 (* 0.4 k)) 30.0))
    (define enx (spawn-bldg! w 2 'nexus 126.5 126.5 #:ready? #t))
    (set-canary-bldg-max-hp! enx 3500.0) (set-canary-bldg-hp! enx 3500.0)
    (set-canary-bldg-ever-seen-by-ally?! enx #t)
    (for ([cy (in-list '(125.2 127.8))])
      (define cn (spawn-bldg! w 2 'photon-cannon 124.8 cy #:ready? #t))
      (set-canary-bldg-ever-seen-by-ally?! cn #t))
    (for ([i (in-range 12)])
      (define es (spawn-unit! w 2 'stalker (+ 154.0 (* 0.45 (modulo i 4))) (+ 154.0 (* 0.45 (quotient i 4))) #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag es) (+ frame 3200)))
    (for ([i (in-range 4)])
      (define ei (spawn-unit! w 2 'immortal (+ 156.0 (* 0.6 i)) 156.0 #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag ei) (+ frame 3200)))
    (set-canary-world-minerals! w 2800)
    (set-canary-world-gas! w 1800)
    (hash-set! sst 'watch-zerg-broodlord-headroom #t))
  (when (and (hash-ref sst 'watch-zerg-broodlord-headroom #f) (< sec 154.0))
    (set-canary-world-minerals! w (max 1400 (canary-world-minerals w)))
    (set-canary-world-gas! w (max 900 (canary-world-gas w))))
  (when (fire-once? sst 'w40-z213-200cap-check sec 155.0)
    (hash-set! sst 'watch-zerg-broodlord-headroom #f)
    (let fill200 ()
      (define-values (su _sc) (recompute-ally-supply w))
      (cond
        [(<= (- 200 su) 0) (void)]
        [(>= (- 200 su) 2) (spawn-unit! w 1 'roach 58.0 38.0) (fill200)]
        [else (spawn-unit! w 1 'zergling 58.5 38.5) (spawn-unit! w 1 'zergling 59.0 38.5)]))
    (for ([k (in-range 6)]) (spawn-unit! w 1 'larva (+ 31.0 (* 0.4 k)) 30.0))
    (set-canary-world-minerals! w 450)
    (set-canary-world-gas! w 450)
    (hash-set! sst 'watch-200cap-no-sav-muta #t)))

(define (script-w40-scen20-spire! w sst frame sec)
  (when (fire-once? sst 'w40-spire-init sec 15.0)
    (define mh (findf (lambda (b) (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                                       (memq (canary-bldg-type b) '(hatchery lair hive))
                                       (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) 32.5 32.5) 8.0)))
                      (canary-world-buildings w)))
    (when mh (set-canary-bldg-type! mh 'hive) (set-canary-bldg-max-hp! mh 2500.0) (set-canary-bldg-hp! mh 2500.0))
    (for ([pt (in-list (take (cdr PLAYER-BASE-SITES) 4))])
      (unless (for/or ([b (in-list (canary-world-buildings w))])
                (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                     (memq (canary-bldg-type b) '(hatchery lair hive))
                     (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) (car pt) (cdr pt)) 8.0)))
        (spawn-bldg! w 1 'hatchery (car pt) (cdr pt) #:ready? #t)))
    (for ([g (in-list (filter (lambda (r) (and (eq? (canary-resource-kind r) 'geyser) (<= (canary-resource-base-idx r) 4)))
                              (canary-world-resources w)))])
      (spawn-bldg! w 1 'extractor (canary-resource-x g) (canary-resource-y g) #:ready? #t))
    (for ([ts (in-list '((spawning-pool 28.0 34.0) (hydralisk-den 30.5 28.0) (lurker-den 33.5 28.0)
                         (infestation-pit 36.5 28.0) (spire 36.5 31.5) (spire 36.5 35.0)
                         (evolution-chamber 25.5 32.0) (evolution-chamber 25.5 29.0)))])
      (spawn-bldg! w 1 (first ts) (second ts) (third ts) #:ready? #t))
    (refresh-creep-grid! w)
    (for ([_ (in-range 20)]) (spawn-unit! w 1 'overlord 30.0 30.0))
    (define cur-d (count (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0) (eq? (canary-unit-type u) 'drone)))
                         (canary-world-units w)))
    (for ([i (in-range (max 0 (- 66 cur-d)))])
      (define pt (list-ref (take PLAYER-BASE-SITES 5) (modulo i 5)))
      (spawn-unit! w 1 'drone (+ (car pt) 1.5) (+ (cdr pt) 1.5)))
    (for ([i (in-range 6)]) (spawn-unit! w 1 'queen (+ 34.0 (* 0.5 i)) 34.0))
    (for ([i (in-range 8)]) (spawn-unit! w 1 'corruptor (+ 58.0 (* 0.45 i)) 36.0))
    (for ([i (in-range 12)]) (spawn-unit! w 1 'hydralisk (+ 58.0 (* 0.4 (modulo i 6))) (+ 38.0 (* 0.4 (quotient i 6)))))
    (for ([i (in-range 4)]) (spawn-unit! w 1 'lurker-burrowed (+ 57.5 (* 0.7 i)) 37.0))
    (for ([k (in-range 10)]) (spawn-unit! w 1 'larva (+ 31.0 (* 0.4 k)) 30.0))
    (set-canary-world-researched-upgrades! w '(metabolic-boost grooved-spines muscular-augments))
    (define mstz (rt-macro-engine-state (canary-world-runtime w)))
    (when (macro-engine-state? mstz) (set-macro-engine-state-bo-handoff-active?! mstz #t))
    (for ([pt (in-list (take ENEMY-BASE-SITES 3))])
      (define epf (spawn-bldg! w 2 'planetary-fortress (car pt) (cdr pt) #:ready? #t))
      (set-canary-bldg-ever-seen-by-ally?! epf #t))
    (for ([i (in-range 8)])
      (define wm (spawn-unit! w 2 'widow-mine-burrowed (+ 154.0 (* 0.6 i)) 154.0 #:order-ab 18))
      (define tk (spawn-unit! w 2 'siege-tank-sieged (+ 154.0 (* 0.6 i)) 156.0 #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag wm) (+ frame 5200))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag tk) (+ frame 5200)))
    (for ([i (in-range 10)])
      (define vk (spawn-unit! w 2 'viking-fighter (+ 155.0 (* 0.5 i)) 158.0 #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag vk) (+ frame 5200)))
    (for ([i (in-range 3)])
      (define bc (spawn-unit! w 2 'battlecruiser (+ 158.0 (* 1.0 i)) 160.0 #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag bc) (+ frame 5200)))
    (hash-set! sst 'pre-antimuta-mutalisks (hash-ref (canary-world-produced-counts w) 'mutalisk 0))
    (set-canary-world-minerals! w 2200)
    (set-canary-world-gas! w 1400)
    (hash-set! sst 'watch-spire-parallel-and-antimuta #t))
  (when (hash-ref sst 'watch-spire-parallel-and-antimuta #f)
    (set-canary-world-minerals! w (max 1200 (canary-world-minerals w)))
    (set-canary-world-gas! w (max 750 (canary-world-gas w)))))

(define (script-w40-scen20! w sst frame sec)
  (case (canary-world-subrun-id w)
    [(zerg_213tumor_perf_broodlord_causticspray_pbomb)
     (script-w40-scen20-z213-phase1! w sst frame sec)
     (script-w40-scen20-z213-phase2! w sst frame sec)]
    [(zerg_parallel_spire_flyer_upgs_and_antimuta_clamp)
     (script-w40-scen20-spire! w sst frame sec)]
    [else (void)]))

(define (script-w41-scen21! w sst frame sec)
  (case (canary-world-subrun-id w)
    [(terran_nuke_320f_keepout_tank_unsiege_scan_and_fp2_halted_smart)
     ;; Window A (14s..38s): FP2 MOVE (16) -> +16f halted-Refinery SMART (1) decel-skip guard
     (when (fire-once? sst 'w41-fp2-init sec 14.0)
       (for ([b (in-list (canary-world-buildings w))]
             #:when (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)))
         (cond
           [(memq (canary-bldg-type b) '(command-center orbital-command))
            (set-canary-bldg-type! b 'orbital-command)
            (set-canary-bldg-max-energy! b 200.0)
            (set-canary-bldg-energy! b 120.0)
            (set-canary-bldg-orders! b '())]
           [else (set-canary-bldg-hp! b 0.0)]))
       (for ([k (in-range 2)])
         (spawn-bldg! w 1 'supply-depot-lowered (+ 24.0 (* 2.5 k)) 24.0 #:ready? #t))
       (for ([u (in-list (canary-world-units w))] #:when (> (canary-unit-hp u) 0.0))
         (set-canary-unit-hp! u 0.0))
       (define scv0 (spawn-unit! w 1 'scv 33.8 33.8))
       (set-canary-unit-max-hp! scv0 250.0)
       (set-canary-unit-hp! scv0 250.0)
       (hash-set! sst 'w41-fp2-scv-tag (canary-unit-tag scv0))
       ;; Trigger immediate wire MOVE (16) on scv0 via brief 1-step red dot
       (set-canary-world-effects!
        w (list (canary-effect 'nuke-dot 2 33.5 33.5 8.0 0.0 0.8)))
       (set-canary-world-minerals! w 15)
       (set-canary-world-gas! w 0)
       (hash-set! sst 'w41-fp2-window-active #t))
     (when (hash-ref sst 'w41-fp2-window-active #f)
       (set-canary-world-minerals! w 15)
       (set-canary-world-gas! w 0)
       (define mf0 (hash-ref sst 'w41-fp2-scv-move-frame -1))
       (when (and (>= mf0 0) (not (hash-ref sst 'w41-fp2-cleared-brief-nuke #f)))
         (hash-set! sst 'w41-fp2-cleared-brief-nuke #t)
         (set-canary-world-effects! w '())
         (define l2s0 (rt-l2-scratch (canary-world-runtime w)))
         (hash-remove! l2s0 'v2-active-nuke-zones)
         (hash-remove! l2s0 'nuke-alert-active?)
         (hash-remove! l2s0 'v2-nuke-alert-until-frame)
         (when (hash? (hash-ref l2s0 'v2-nuke-evac-until-ht #f))
           (hash-clear! (hash-ref l2s0 'v2-nuke-evac-until-ht)))
         (when (hash? (hash-ref l2s0 'v2-nuke-evac-cmd-ht #f))
           (hash-clear! (hash-ref l2s0 'v2-nuke-evac-cmd-ht))))
       (when (and (>= mf0 0)
                  (>= (- frame mf0) 16)
                  (not (hash-ref sst 'w41-fp2-spawned-halted-ref #f)))
         (hash-set! sst 'w41-fp2-spawned-halted-ref #t)
         (hash-set! sst 'w41-fp2-halted-spawn-dt (- frame mf0))
         (define g0
           (findf (lambda (r) (and (eq? (canary-resource-kind r) 'geyser) (= (canary-resource-base-idx r) 0)))
                  (canary-world-resources w)))
         (define gx (if g0 (canary-resource-x g0) 36.5))
         (define gy (if g0 (canary-resource-y g0) 29.5))
         (define hb (spawn-bldg! w 1 'refinery gx gy #:ready? #f #:build-frames 160))
         (set-canary-bldg-halted?! hb #t)
         (set-canary-bldg-build-progress! hb 0.65)
         (set-canary-bldg-build-rem-frames! hb 48)
         (hash-set! sst 'w41-fp2-halted-ref-tag (canary-bldg-tag hb))))
     ;; Window B (40s..98s): Full-320f Nuke Keep-Out + SiegeTankSieged 390 Unsiege + Ghost-Cancel Scan 399
     (when (fire-once? sst 'w41-nuke-t-stage sec 40.0)
       (hash-set! sst 'w41-fp2-window-active #f)
       (for ([b (in-list (canary-world-buildings w))]
             #:when (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                         (eq? (canary-bldg-type b) 'orbital-command)))
         (set-canary-bldg-energy! b 150.0)
         (set-canary-bldg-orders! b '()))
       (for ([k (in-range 6)])
         (spawn-bldg! w 1 'supply-depot-lowered (+ 20.0 (* 2.0 k)) 21.0 #:ready? #t))
       (define pf (spawn-bldg! w 1 'planetary-fortress 56.5 34.5 #:ready? #t))
       (set-canary-bldg-hp! pf 850.0)
       (define bk (spawn-bldg! w 1 'bunker 58.5 35.5 #:ready? #t))
       (set-canary-bldg-hp! bk 210.0)
       (define nat-mp
         (findf (lambda (r) (and (eq? (canary-resource-kind r) 'mineral) (= (canary-resource-base-idx r) 1)))
                (canary-world-resources w)))
       (for ([i (in-range 12)])
         (spawn-unit! w 1 'scv (+ 55.4 (* 0.32 (modulo i 4))) (+ 33.6 (* 0.35 (quotient i 4)))
                      #:order-ab (if nat-mp 3666 0) #:order-tgt (if nat-mp (canary-resource-tag nat-mp) 0)))
       (define tks
         (for/list ([i (in-range 2)])
           (canary-unit-tag (spawn-unit! w 1 'siege-tank-sieged (+ 57.4 (* 0.8 i)) 34.8))))
       (hash-set! sst 'w41-nuke-tank-tags tks)
       (for ([i (in-range 10)])
         (spawn-unit! w 1 'marine (+ 58.0 (* 0.35 (modulo i 5))) (+ 36.2 (* 0.35 (quotient i 5)))))
       (for ([i (in-range 4)])
         (spawn-unit! w 1 'marauder (+ 58.5 (* 0.4 i)) 37.2))
       (define spot (spawn-unit! w 2 'marauder 66.0 41.0 #:order-ab 18))
       (set-canary-unit-max-hp! spot 800.0)
       (set-canary-unit-hp! spot 800.0)
       (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag spot) (+ frame 300))
       (set-canary-world-minerals! w 20)
       (set-canary-world-gas! w 10))
     (when (fire-once? sst 'w41-nuke-t-drop sec 46.0)
       (for ([eu (in-list (canary-world-units w))] #:when (= (canary-unit-owner eu) 2))
         (set-canary-unit-hp! eu 0.0))
       ;; Ensure both CG1-bound Siege Tanks are sieged inside <= 2.5t of (56.5, 34.5) when Nuke drops
       (for ([tt (in-list (hash-ref sst 'w41-nuke-tank-tags '()))] [k (in-naturals)])
         (define tu (findf (lambda (u) (= (canary-unit-tag u) tt)) (canary-world-units w)))
         (when (and tu (> (canary-unit-hp tu) 0.0))
           (set-canary-unit-type! tu 'siege-tank-sieged)
           (set-canary-unit-x! tu (+ 57.4 (* 0.8 k)))
           (set-canary-unit-y! tu 34.8)
           (set-canary-unit-order-ab-id! tu 0)))
       (set-canary-world-enemy-upgrades! w '(personal-cloaking))
       ;; Channelling Ghost outside Natural PF vision along enemy approach arc (167.5, 167.5)
       (spawn-unit! w 2 'ghost 68.5 46.5 #:order-ab 18)
       ;; Full 320f (14.3s) SC2 Nuke calldown laser dot on Natural PF + mineral line
       (set-canary-world-effects!
        w (list (canary-effect 'nuke-dot 2 56.5 34.5 8.0 0.0 14.3)))
       (hash-set! sst 'w41-nuke-start-frame frame)
       (hash-set! sst 'w41-nuke-xy '(56.5 . 34.5))
       (hash-set! sst 'w41-nuke-keepout-watch #t))
     (when (>= sec 40.0)
       (set-canary-world-minerals! w 20)
       (set-canary-world-gas! w 10))
     (when (fire-once? sst 'w41-nuke-t-end sec 63.0)
       (hash-set! sst 'w41-nuke-keepout-watch #f))]

    [(protoss_nuke_warp_prism_phasing_1530_mode_exit_and_keepout)
     (when (fire-once? sst 'w41-nuke-p-stage sec 18.0)
       (for ([pt (in-list (take ENEMY-BASE-SITES 2))])
         (define enx0 (spawn-bldg! w 2 'command-center (car pt) (cdr pt) #:ready? #t))
         (set-canary-bldg-ever-seen-by-ally?! enx0 #t))
       (for ([u (in-list (canary-world-units w))]
             #:when (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0) (eq? (canary-unit-type u) 'probe)
                         (> (dist2d (canary-unit-x u) (canary-unit-y u) 32.5 32.5) 8.0)))
         (set-canary-unit-x! u 31.5)
         (set-canary-unit-y! u 31.5)
         (set-canary-unit-z! u 12.0)
         (set-canary-unit-order-ab-id! u 0)
         (set-canary-unit-order-tx! u #f)
         (set-canary-unit-order-ty! u #f))
       (spawn-bldg! w 1 'nexus 56.5 34.5 #:ready? #t)
       (for ([k (in-range 5)]) (spawn-bldg! w 1 'pylon (+ 22.0 (* 2.2 k)) 22.0 #:ready? #t))
       (spawn-bldg! w 1 'cybernetics-core 28.5 28.5 #:ready? #t)
       (spawn-bldg! w 1 'robotics-facility 28.5 31.5 #:ready? #t)
       (define nat-mp
         (findf (lambda (r) (and (eq? (canary-resource-kind r) 'mineral) (= (canary-resource-base-idx r) 1)))
                (canary-world-resources w)))
       (for ([i (in-range 10)])
         (spawn-unit! w 1 'probe (+ 55.2 (* 0.30 (modulo i 5))) (+ 32.8 (* 0.30 (quotient i 5)))
                      #:order-ab (if nat-mp 3666 0) #:order-tgt (if nat-mp (canary-resource-tag nat-mp) 0)))
       (for ([i (in-range 8)])
         (spawn-unit! w 1 'stalker (+ 56.8 (* 0.35 (modulo i 4))) (+ 33.2 (* 0.35 (quotient i 4)))))
       (define wps
         (for/list ([i (in-range 2)])
           (canary-unit-tag (spawn-unit! w 1 'warp-prism-phasing (+ 57.2 (* 0.9 i)) 33.8))))
       (hash-set! sst 'w41-nuke-prism-tags wps)
       (define spot (spawn-unit! w 2 'marauder 65.5 34.5 #:order-ab 18))
       (set-canary-unit-max-hp! spot 800.0)
       (set-canary-unit-hp! spot 800.0)
       (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag spot) (+ frame 300))
       (set-canary-world-minerals! w 20)
       (set-canary-world-gas! w 10))
     (when (fire-once? sst 'w41-nuke-p-drop sec 25.0)
       (for ([eu (in-list (canary-world-units w))] #:when (= (canary-unit-owner eu) 2))
         (set-canary-unit-hp! eu 0.0))
       (for ([u (in-list (canary-world-units w))]
             #:when (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0) (eq? (canary-unit-type u) 'probe)
                         (canary-unit-order-tx u)
                         (> (canary-unit-order-tx u) 100.0)))
         (set-canary-unit-x! u 31.5)
         (set-canary-unit-y! u 31.5)
         (set-canary-unit-z! u 12.0)
         (set-canary-unit-order-ab-id! u 0)
         (set-canary-unit-order-tx! u #f)
         (set-canary-unit-order-ty! u #f))
       (for ([pt (in-list (hash-ref sst 'w41-nuke-prism-tags '()))] [k (in-naturals)])
         (define pu (findf (lambda (u) (= (canary-unit-tag u) pt)) (canary-world-units w)))
         (when (and pu (> (canary-unit-hp pu) 0.0))
           (set-canary-unit-type! pu 'warp-prism-phasing)
           (set-canary-unit-x! pu (+ 57.2 (* 0.9 k)))
           (set-canary-unit-y! pu 33.8)
           (set-canary-unit-order-ab-id! pu 0)))
       (set-canary-world-effects!
        w (list (canary-effect 'nuke-dot 2 56.5 34.5 8.0 0.0 14.3)))
       (hash-set! sst 'w41-nuke-start-frame frame)
       (hash-set! sst 'w41-nuke-xy '(56.5 . 34.5))
       (hash-set! sst 'w41-nuke-keepout-watch #t))
     (when (>= sec 18.0)
       (set-canary-world-minerals! w 20)
       (set-canary-world-gas! w 10))
     (when (fire-once? sst 'w41-nuke-p-end sec 43.0)
       (hash-set! sst 'w41-nuke-keepout-watch #f))]
    [else (void)]))

(define (script-w41-scen22! w sst frame sec)
  (case (canary-world-subrun-id w)
    [(zvt_hive_ultralisk_150g_unlock_greaterspire_and_viper_tank_abduct)
     ;; Phase A1 (15s..55s): Hive + UltraliskCavern [150G..199G] + <300M larva-flush deadlock break -> Ultralisk (1348)
     (when (fire-once? sst 'w41-zvt-hive-init sec 15.0)
       (define mh
         (findf (lambda (b) (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                                 (memq (canary-bldg-type b) '(hatchery lair hive))
                                 (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) 32.5 32.5) 8.0)))
                (canary-world-buildings w)))
       (when mh (set-canary-bldg-type! mh 'hive) (set-canary-bldg-max-hp! mh 2500.0) (set-canary-bldg-hp! mh 2500.0))
       (for ([pt (in-list (take (cdr PLAYER-BASE-SITES) 4))])
         (unless (for/or ([b (in-list (canary-world-buildings w))])
                   (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                        (memq (canary-bldg-type b) '(hatchery lair hive))
                        (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) (car pt) (cdr pt)) 8.0)))
           (spawn-bldg! w 1 'hatchery (car pt) (cdr pt) #:ready? #t)))
       (define exts
         (for/list ([g (in-list (filter (lambda (r) (and (eq? (canary-resource-kind r) 'geyser) (<= (canary-resource-base-idx r) 3)))
                                        (canary-world-resources w)))])
           (spawn-bldg! w 1 'extractor (canary-resource-x g) (canary-resource-y g) #:ready? #t)))
       (for ([ts (in-list '((spawning-pool 28.0 34.0) (roach-warren 28.0 30.0) (baneling-nest 25.5 35.0)
                            (hydralisk-den 30.5 28.0) (lurker-den 33.5 28.0) (infestation-pit 36.5 28.0)
                            (ultralisk-cavern 36.5 31.5) (evolution-chamber 25.5 32.0) (evolution-chamber 25.5 29.0)))])
         (spawn-bldg! w 1 (first ts) (second ts) (third ts) #:ready? #t))
       (for ([pt (in-list (take PLAYER-BASE-SITES 5))])
         (spawn-bldg! w 1 'spore-crawler (+ (car pt) 2.8) (- (cdr pt) 2.2) #:ready? #t))
       (refresh-creep-grid! w)
       (for ([_ (in-range 17)]) (spawn-unit! w 1 'overlord 30.0 30.0))
       (for ([i (in-range 4)]) (spawn-unit! w 1 'overseer (+ 56.0 (* 0.8 i)) 35.5))
       (for ([u (in-list (canary-world-units w))]
             #:when (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0) (eq? (canary-unit-type u) 'drone)))
         (set-canary-unit-hp! u 0.0))
       (define mps03
         (filter (lambda (r) (and (eq? (canary-resource-kind r) 'mineral) (<= (canary-resource-base-idx r) 3)))
                 (canary-world-resources w)))
       (for ([i (in-range 24)])
         (define exb (list-ref exts (modulo i (length exts))))
         (spawn-unit! w 1 'drone (+ (canary-bldg-x exb) 0.8) (+ (canary-bldg-y exb) 0.8)
                      #:order-ab 3666 #:order-tgt (canary-bldg-tag exb)))
       (for ([i (in-range 42)])
         (define mp (list-ref mps03 (modulo i (length mps03))))
         (spawn-unit! w 1 'drone (+ (canary-resource-x mp) 0.6) (+ (canary-resource-y mp) 0.6)
                      #:order-ab 3666 #:order-tgt (canary-resource-tag mp)))
       (for ([i (in-range 6)])
         (define pt (list-ref PLAYER-BASE-SITES i))
         (spawn-unit! w 1 'queen (+ (car pt) 2.2) (+ (cdr pt) 2.2)))
       (for ([k (in-range 10)]) (spawn-unit! w 1 'larva (+ 31.0 (* 0.4 k)) 30.0))
       (set-canary-world-researched-upgrades!
        w '(metabolic-boost centrifugal-hooks glial-reconstitution grooved-spines muscular-augments
            seismic-spines adaptive-talons chitinous-plating anabolic-synthesis
            zerg-melee-weapons-1 zerg-melee-weapons-2 zerg-melee-weapons-3
            zerg-missile-weapons-1 zerg-missile-weapons-2 zerg-missile-weapons-3
            zerg-ground-armor-1 zerg-ground-armor-2 zerg-ground-armor-3
            pneumatized-carapace))
       (define mstz (rt-macro-engine-state (canary-world-runtime w)))
       (when (macro-engine-state? mstz) (set-macro-engine-state-bo-handoff-active?! mstz #t))
       (for ([i (in-range 12)]) (spawn-unit! w 1 'zergling (+ 57.0 (* 0.3 (modulo i 6))) (+ 37.0 (* 0.35 (quotient i 6)))))
       (for ([i (in-range 8)]) (spawn-unit! w 1 'roach (+ 58.0 (* 0.4 (modulo i 4))) (+ 38.0 (* 0.4 (quotient i 4)))))
       (for ([i (in-range 8)]) (spawn-unit! w 1 'hydralisk (+ 59.0 (* 0.4 (modulo i 4))) (+ 38.0 (* 0.4 (quotient i 4)))))
       (for ([i (in-range 4)]) (spawn-unit! w 1 'lurker-burrowed (+ 57.5 (* 0.7 i)) 36.5))
       (for ([i (in-range 4)])
         (define vp0 (spawn-unit! w 1 'viper (+ 56.5 (* 0.6 i)) 36.0))
         (set-canary-unit-energy! vp0 140.0))
       (for ([pt (in-list (take ENEMY-BASE-SITES 3))])
         (define eb (spawn-bldg! w 2 'orbital-command (car pt) (cdr pt) #:ready? #t))
         (set-canary-bldg-ever-seen-by-ally?! eb #t))
       (for ([i (in-range 26)])
         (define em (spawn-unit! w 2 'marine (+ 154.0 (* 0.4 (modulo i 6))) (+ 154.0 (* 0.4 (quotient i 6))) #:order-ab 18))
         (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag em) (+ frame 3200)))
       (for ([i (in-range 10)])
         (define emr (spawn-unit! w 2 'marauder (+ 156.0 (* 0.45 (modulo i 5))) (+ 156.0 (* 0.45 (quotient i 5))) #:order-ab 18))
         (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag emr) (+ frame 3200)))
       (for ([i (in-range 2)])
         (define etk (spawn-unit! w 2 'siege-tank-sieged (+ 157.0 (* 0.7 i)) 157.0 #:order-ab 18))
         (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag etk) (+ frame 3200)))
       ;; Exact [150G..199G] + <300M larva-flush deadlock trap:
       (set-canary-world-minerals! w 240)
       (set-canary-world-gas! w 175)
       (hash-set! sst 'w41-watch-150g-deadlock #t))
     ;; Phase A2 (56s..92s): >=125e Viper casts Abduct/BlindingCloud on perimeter SiegeTankSieged, 0 ParasiticBomb on AA-screened Medivacs
     (when (fire-once? sst 'w41-zvt-viper-stage sec 56.0)
       (hash-set! sst 'w41-watch-150g-deadlock #f)
       (for ([u (in-list (canary-world-units w))]
             #:when (and (> (canary-unit-hp u) 0.0)
                         (or (= (canary-unit-owner u) 2)
                             (not (memq (canary-unit-type u) '(drone overlord queen larva egg ultralisk))))))
         (set-canary-unit-hp! u 0.0))
       (for ([i (in-range 10)])
         (define r0 (spawn-unit! w 1 'roach (+ 100.5 (* 0.35 (modulo i 5))) (+ 99.8 (* 0.45 (quotient i 5)))))
         (set-canary-unit-max-hp! r0 360.0) (set-canary-unit-hp! r0 360.0))
       (for ([i (in-range 10)])
         (define h0 (spawn-unit! w 1 'hydralisk (+ 100.2 (* 0.35 (modulo i 5))) (+ 100.8 (* 0.45 (quotient i 5)))))
         (set-canary-unit-max-hp! h0 260.0) (set-canary-unit-hp! h0 260.0))
       (for ([vy (in-list '(100.2 101.4))])
         (define vp (spawn-unit! w 1 'viper 99.8 vy))
         (set-canary-unit-energy! vp 165.0))
       (for ([ty (in-list '(99.8 101.0 102.2))])
         (define etk (spawn-unit! w 2 'siege-tank-sieged 107.6 ty #:order-ab 18))
         (set-canary-unit-max-hp! etk 650.0) (set-canary-unit-hp! etk 650.0)
         (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag etk) (+ frame 1200)))
       (for ([my (in-list '(100.4 101.6))])
         (define emv (spawn-unit! w 2 'medivac 107.9 my #:order-ab 18))
         (set-canary-unit-max-hp! emv 400.0) (set-canary-unit-hp! emv 400.0)
         (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag emv) (+ frame 1200)))
       (for ([i (in-range 12)])
         (define em (spawn-unit! w 2 'marine (+ 110.2 (* 0.35 (modulo i 4))) (+ 99.6 (* 0.55 (quotient i 4))) #:order-ab 18))
         (set-canary-unit-max-hp! em 220.0) (set-canary-unit-hp! em 220.0)
         (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag em) (+ frame 1200)))
       (set-canary-world-minerals! w 20)
       (set-canary-world-gas! w 10)
       (hash-set! sst 'w41-watch-viper-anti-medivac #t))
     (when (and (hash-ref sst 'w41-watch-viper-anti-medivac #f) (< sec 95.0))
       (set-canary-world-minerals! w 20)
       (set-canary-world-gas! w 10))
     ;; Phase B (96s..172s): Ready Hive + Spire vs entrenched PF/SiegeTank/Ghost/Mine fort line (<0.25 air) -> GreaterSpire (1220)
     (when (fire-once? sst 'w41-zvt-greaterspire-stage sec 96.0)
       (hash-set! sst 'w41-watch-viper-anti-medivac #f)
       (for ([b (in-list (canary-world-buildings w))]
             #:when (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                         (memq (canary-bldg-type b) '(ultralisk-cavern spire greater-spire))))
         (set-canary-bldg-hp! b 0.0))
       (spawn-bldg! w 1 'spire 36.5 31.5 #:ready? #t)
       (for ([u (in-list (canary-world-units w))]
             #:when (and (> (canary-unit-hp u) 0.0)
                         (or (= (canary-unit-owner u) 2)
                             (not (memq (canary-unit-type u) '(drone overlord queen larva))))))
         (set-canary-unit-hp! u 0.0))
       (for ([i (in-range 10)]) (spawn-unit! w 1 'hydralisk (+ 58.0 (* 0.4 (modulo i 5))) (+ 38.0 (* 0.4 (quotient i 5)))))
       (for ([i (in-range 4)]) (spawn-unit! w 1 'lurker-burrowed (+ 57.5 (* 0.7 i)) 36.8))
       (for ([i (in-range 4)]) (spawn-unit! w 1 'corruptor (+ 58.0 (* 0.5 i)) 36.0))
       (for ([i (in-range 2)]) (spawn-unit! w 1 'viper (+ 56.5 (* 0.8 i)) 36.0))
       (for ([pt (in-list (take ENEMY-BASE-SITES 4))])
         (define epf (spawn-bldg! w 2 'planetary-fortress (car pt) (cdr pt) #:ready? #t))
         (set-canary-bldg-ever-seen-by-ally?! epf #t))
       (for ([i (in-range 10)])
         (define etk (spawn-unit! w 2 'siege-tank-sieged (+ 152.0 (* 0.6 (modulo i 5))) (+ 152.0 (* 0.6 (quotient i 5))) #:order-ab 18))
         (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag etk) (+ frame 3200)))
       (for ([i (in-range 6)])
         (define ewm (spawn-unit! w 2 'widow-mine-burrowed (+ 150.5 (* 0.6 i)) 151.0 #:order-ab 18))
         (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag ewm) (+ frame 3200)))
       (for ([i (in-range 4)])
         (define egh (spawn-unit! w 2 'ghost (+ 153.0 (* 0.6 i)) 153.5 #:order-ab 18))
         (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag egh) (+ frame 3200)))
       (set-canary-world-minerals! w 1400)
       (set-canary-world-gas! w 950)
       (hash-set! sst 'w41-watch-greaterspire #t))
     (when (hash-ref sst 'w41-watch-greaterspire #f)
       (set-canary-world-minerals! w (max 800 (canary-world-minerals w)))
       (set-canary-world-gas! w (max 600 (canary-world-gas w))))]

    [(protoss_cg9_offscreen_observer_detector_bind_and_14t_escort)
     (when (fire-once? sst 'w41-obs-stage-army sec 16.0)
       (for ([pt (in-list (take PLAYER-BASE-SITES 3))])
         (unless (for/or ([b (in-list (canary-world-buildings w))])
                   (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0) (eq? (canary-bldg-type b) 'nexus)
                        (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) (car pt) (cdr pt)) 6.0)))
           (spawn-bldg! w 1 'nexus (car pt) (cdr pt) #:ready? #t)))
       (for ([k (in-range 8)]) (spawn-bldg! w 1 'pylon (+ 20.0 (* 2.2 k)) 22.0 #:ready? #t))
       (spawn-bldg! w 1 'cybernetics-core 31.5 28.5 #:ready? #t)
       (spawn-bldg! w 1 'robotics-facility 28.5 31.5 #:ready? #t)
       (for ([k (in-range 4)]) (spawn-bldg! w 1 'warp-gate (+ 26.0 (* 2.5 k)) 38.0 #:ready? #t))
       (define cur-p (count (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0) (eq? (canary-unit-type u) 'probe)))
                            (canary-world-units w)))
       (for ([i (in-range (max 0 (- 44 cur-p)))])
         (define pt (list-ref (take PLAYER-BASE-SITES 3) (modulo i 3)))
         (spawn-unit! w 1 'probe (+ (car pt) 1.5) (+ (cdr pt) 1.5)))
       (set-canary-world-researched-upgrades! w '(warp-gate-research blink charge))
       (define mstp (rt-macro-engine-state (canary-world-runtime w)))
       (when (macro-engine-state? mstp) (set-macro-engine-state-bo-handoff-active?! mstp #t))
       (script-w40-clear-combat-units! w)
       (for ([i (in-range 12)])
         (spawn-unit! w 1 'stalker (+ 104.0 (* 0.35 (modulo i 4))) (+ 104.0 (* 0.35 (quotient i 4)))))
       (for ([i (in-range 4)])
         (spawn-unit! w 1 'immortal (+ 105.0 (* 0.45 i)) 105.2))
       (spawn-unit! w 1 'warp-prism 102.5 102.5)
       (define spot (spawn-unit! w 2 'marauder 111.0 111.0 #:order-ab 18))
       (set-canary-unit-max-hp! spot 900.0) (set-canary-unit-hp! spot 900.0)
       (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag spot) (+ frame 300))
       (hash-set! sst 'w41-obs-temp-spotter-tag (canary-unit-tag spot))
       (for ([pt (in-list (take ENEMY-BASE-SITES 2))])
         (define eoc (spawn-bldg! w 2 'orbital-command (car pt) (cdr pt) #:ready? #t))
         (set-canary-bldg-ever-seen-by-ally?! eoc #t))
       (define ega (spawn-bldg! w 2 'ghost-academy 164.0 164.0 #:ready? #t))
       (set-canary-bldg-ever-seen-by-ally?! ega #t)
       (for ([i (in-range 4)])
         (define egh (spawn-unit! w 2 'ghost (+ 148.0 (* 0.6 i)) 148.0 #:order-ab 18))
         (define ewm (spawn-unit! w 2 'widow-mine-burrowed (+ 148.0 (* 0.6 i)) 149.2 #:order-ab 18))
         (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag egh) (+ frame 3200))
         (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag ewm) (+ frame 3200)))
       (for ([i (in-range 8)])
         (define emr (spawn-unit! w 2 'marauder (+ 149.5 (* 0.45 (modulo i 4))) (+ 149.5 (* 0.45 (quotient i 4))) #:order-ab 18))
         (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag emr) (+ frame 3200)))
       (set-canary-world-minerals! w 20)
       (set-canary-world-gas! w 10))
     (when (fire-once? sst 'w41-obs-clear-spotter sec 25.0)
       (define stg (hash-ref sst 'w41-obs-temp-spotter-tag -1))
       (for ([eu (in-list (canary-world-units w))] #:when (= (canary-unit-tag eu) stg))
         (set-canary-unit-hp! eu 0.0)))
     (when (fire-once? sst 'w41-obs-spawn-home sec 27.0)
       (define off-spawn?
         (not (canary-in-viewport-24x16? (canary-world-cam-x w) (canary-world-cam-y w) 28.5 31.5)))
       (define obs0 (spawn-unit! w 1 'observer 28.5 31.5))
       (hash-set! sst 'w41-obs-spawned-offscreen off-spawn?)
       (hash-set! sst 'w41-cg9-obs-tag (canary-unit-tag obs0))
       (hash-set! sst 'w41-watch-cg9-observer #t))
     (when (>= sec 16.0)
       (set-canary-world-minerals! w 20)
       (set-canary-world-gas! w 10))]
    [else (void)]))

(define (script-w42-scen23! w sst frame sec)
  (case (canary-world-subrun-id w)
    [(terran_cliff_geyser_lair_scan_blind_tank_unsiege_and_cc_land_blacklist)
     ;; Window A (14s..52s): Cliff-edge fog-snapshot Extractor + Lair prioritizes Lair, triggers uphill ScannerSweep (399),
     ;; and OrbitalCommandFlying blacklists crept/rejected LAND (3678) pad & relands on clean expansion pad.
     (when (fire-once? sst 'w42-s23-win-a sec 14.0)
       (for ([b (in-list (canary-world-buildings w))]
             #:when (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)))
         (cond
           [(memq (canary-bldg-type b) '(command-center orbital-command))
            (set-canary-bldg-type! b 'orbital-command)
            (set-canary-bldg-max-energy! b 200.0)
            (set-canary-bldg-energy! b 150.0)
            (set-canary-bldg-orders! b '())]
           [else (set-canary-bldg-hp! b 0.0)]))
       (for ([k (in-range 8)])
         (spawn-bldg! w 1 'supply-depot-lowered (+ 20.0 (* 2.0 k)) 21.5 #:ready? #t))
       (spawn-bldg! w 1 'barracks 28.5 36.5 #:ready? #t)
       (spawn-bldg! w 1 'factory 31.5 36.5 #:ready? #t)
       ;; Lifted OrbitalCommandFlying hovering near Natural (56.5, 34.5)
       (define foc (spawn-bldg! w 1 'orbital-command-flying 55.2 34.5 #:ready? #t))
       (set-canary-bldg-flying?! foc #t)
       (hash-set! sst 'w42-reland-test-oc-tag (canary-bldg-tag foc))
       (for ([u (in-list (canary-world-units w))]
             #:when (and (> (canary-unit-hp u) 0.0)
                         (or (= (canary-unit-owner u) 2)
                             (not (eq? (canary-unit-type u) 'scv)))))
         (set-canary-unit-hp! u 0.0))
       ;; Low-ground (z=8.0) Terran force outside Enemy Main cliff [154..183]x[154..183] (z=12.0):
       ;; Sight radius in Canary is 9.5t, so (154.5, 155.5) at 10.3t and (156.5, 159.5) at 12.9t are fog-snapshots (display-type=2)!
       (for ([i (in-range 12)])
         (define m (spawn-unit! w 1 'marine (+ 142.8 (* 0.3 (modulo i 4))) (+ 154.8 (* 0.35 (quotient i 4)))))
         (set-canary-unit-max-hp! m 200.0) (set-canary-unit-hp! m 200.0))
       (for ([i (in-range 4)])
         (spawn-unit! w 1 'marauder (+ 142.5 (* 0.35 i)) 156.4))
       (for ([i (in-range 2)])
         (spawn-unit! w 1 'siege-tank-sieged 144.2 (+ 155.5 (* 0.8 i))))
       ;; High-ground cliff-edge Extractor (closer: 10.3t) + core Lair (farther: 12.9t), both seen earlier (fog snapshots!)
       (define e-ext (spawn-bldg! w 2 'extractor 154.5 155.5 #:ready? #t))
       (set-canary-bldg-max-hp! e-ext 4000.0) (set-canary-bldg-hp! e-ext 4000.0)
       (set-canary-bldg-ever-seen-by-ally?! e-ext #t)
       (hash-set! sst 'w42-cliff-ext-tag (canary-bldg-tag e-ext))
       (define e-lair (spawn-bldg! w 2 'lair 156.5 159.5 #:ready? #t))
       (set-canary-bldg-max-hp! e-lair 4500.0) (set-canary-bldg-hp! e-lair 4500.0)
       (set-canary-bldg-ever-seen-by-ally?! e-lair #t)
       (hash-set! sst 'w42-cliff-lair-tag (canary-bldg-tag e-lair))
       (define mst-t (rt-macro-engine-state (canary-world-runtime w)))
       (when (macro-engine-state? mst-t) (set-macro-engine-state-bo-handoff-active?! mst-t #t))
       (set-canary-world-minerals! w 25)
       (set-canary-world-gas! w 10)
       (hash-set! sst 'w42-watch-uphill-fog-scan #t)
       (hash-set! sst 'w42-watch-lair-over-geyser #t))
     ;; Window B (54s..110s): No scan energy (<50e), 0 spotters, only cliff-edge fog-snapshot Extractor (154.5, 155.5) ->
     ;; snaps geyser objective inward (>= 2.2t off cliff rim) and blind SiegeTankSieged emits UNSIEGE (390) after >=160f!
     (when (fire-once? sst 'w42-s23-win-b sec 54.0)
       (hash-set! sst 'w42-watch-lair-over-geyser #f)
       (hash-set! sst 'w42-watch-uphill-fog-scan #f)
       (set-canary-world-effects! w '())
       (for ([b (in-list (canary-world-buildings w))])
         (when (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                    (eq? (canary-bldg-type b) 'orbital-command))
           (set-canary-bldg-energy! b 15.0))
         (when (= (canary-bldg-tag b) (hash-ref sst 'w42-cliff-lair-tag -1))
           (set-canary-bldg-hp! b 0.0)))
       ;; Remove enemy main Hatchery if present so ONLY the cliff-edge fog-snapshot Extractor at (154.5, 155.5) remains!
       (for ([eb (in-list (canary-world-buildings w))]
             #:when (and (= (canary-bldg-owner eb) 2) (> (canary-bldg-hp eb) 0.0)
                         (not (= (canary-bldg-tag eb) (hash-ref sst 'w42-cliff-ext-tag -1)))
                         (not (= (canary-bldg-tag eb) (hash-ref sst 'w42-oc-block-tumor-tag -1)))))
         (set-canary-bldg-hp! eb 0.0))
       (set-canary-world-dead-tags-step!
        w (cons (hash-ref sst 'w42-cliff-lair-tag -1) (canary-world-dead-tags-step w)))
       (hash-set! sst 'dead-fog-enemy-bldg-snaps '())
       (for ([u (in-list (canary-world-units w))]
             #:when (and (> (canary-unit-hp u) 0.0)
                         (or (= (canary-unit-owner u) 2)
                             (not (eq? (canary-unit-type u) 'scv)))))
         (set-canary-unit-hp! u 0.0))
       (for ([i (in-range 8)])
         (spawn-unit! w 1 'marine (+ 142.4 (* 0.3 (modulo i 4))) (+ 155.0 (* 0.35 (quotient i 4)))))
       (for ([i (in-range 2)])
         (spawn-unit! w 1 'siege-tank-sieged 143.8 (+ 155.5 (* 0.8 i))))
       ;; Refresh visibility so (154.5, 155.5) at 10.7t (>9.5t sight) downgrades to fog-snapshot (vis=1, display-type=2)
       (refresh-visibility-grid! w)
       (hash-set! sst 'w42-watch-geyser-inward-snap #t)
       (hash-set! sst 'w42-watch-blind-cliff-tank-unsiege #t))
     (when (>= sec 14.0)
       (set-canary-world-minerals! w 25)
       (set-canary-world-gas! w 10)
       (when (hash-ref sst 'w42-watch-blind-cliff-tank-unsiege #f)
         (for ([b (in-list (canary-world-buildings w))]
               #:when (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                           (eq? (canary-bldg-type b) 'orbital-command)))
           (set-canary-bldg-energy! b 15.0))))]

    [(terran_viking_15_5t_cannon_tempest_standoff_and_raven_vanguard_cast)
     ;; Window A (15s..56s): Sub-critical Vikings facing PhotonCannon-screened Tempests hold >= 15.5t standoff (0 dead-zone 9.4..13.9t!)
     (when (fire-once? sst 'w42-s23-vk-win-a sec 15.0)
       (for ([b (in-list (canary-world-buildings w))]
             #:when (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)))
         (when (memq (canary-bldg-type b) '(command-center orbital-command))
           (set-canary-bldg-type! b 'orbital-command)
           (set-canary-bldg-energy! b 30.0))
         (set-canary-bldg-orders! b '()))
       (for ([k (in-range 8)])
         (spawn-bldg! w 1 'supply-depot-lowered (+ 20.0 (* 2.0 k)) 21.5 #:ready? #t))
       (script-w40-clear-combat-units! w)
       ;; 5 sub-critical Vikings at ~18.4t from Tempest nest
       (for ([i (in-range 5)])
         (define vk (spawn-unit! w 1 'viking-fighter (+ 112.5 (* 0.45 i)) (+ 112.5 (* 0.35 i))))
         (set-canary-unit-max-hp! vk 260.0) (set-canary-unit-hp! vk 260.0))
       (define opy (spawn-bldg! w 2 'pylon 123.5 123.5 #:ready? #t))
       (set-canary-bldg-ever-seen-by-ally?! opy #t)
       ;; 6 PhotonCannons screening Tempests so no <=9.05t slot clears 7.4t Cannon AA
       (define cn-tags
         (for/list ([pt (in-list '((119.5 . 123.5) (119.5 . 126.0) (123.5 . 119.5)
                                   (126.0 . 119.5) (121.5 . 121.5) (124.2 . 124.2)))])
           (define cn (spawn-bldg! w 2 'photon-cannon (car pt) (cdr pt) #:ready? #t))
           (set-canary-bldg-ever-seen-by-ally?! cn #t)
           (hash-set! (canary-world-enemy-reveal-ht w) (canary-bldg-tag cn) (+ frame 2400))
           (paint-vis-circle! (canary-world-explored-bytes w) (canary-world-vis-bytes w) (car pt) (cdr pt) 2.0)
           (canary-bldg-tag cn)))
       (hash-set! sst 'w42-s23-cannon-tags cn-tags)
       (for ([pt (in-list '((126.0 . 126.0) (126.9 . 126.0) (126.0 . 126.9)))])
         (define et (spawn-unit! w 2 'tempest (car pt) (cdr pt) #:order-ab 18))
         (set-canary-unit-max-hp! et 500.0) (set-canary-unit-hp! et 500.0)
         (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag et) (+ frame 2400)))
       (define mst-t (rt-macro-engine-state (canary-world-runtime w)))
       (when (macro-engine-state? mst-t) (set-macro-engine-state-bo-handoff-active?! mst-t #t))
       (set-canary-world-minerals! w 20)
       (set-canary-world-gas! w 10)
       (hash-set! sst 'w42-watch-viking-standoff #t))
     ;; Keep front Cannons live-visible during Window A so frame-perception sees active Cannon screen
     (when (and (hash-ref sst 'w42-watch-viking-standoff #f) (< sec 56.0))
       (for ([ct (in-list (hash-ref sst 'w42-s23-cannon-tags '()))])
         (define cb (findf (lambda (b) (= (canary-bldg-tag b) ct)) (canary-world-buildings w)))
         (when (and cb (> (canary-bldg-hp cb) 0.0))
           (paint-vis-circle! (canary-world-explored-bytes w) (canary-world-vis-bytes w)
                              (canary-bldg-x cb) (canary-bldg-y cb) 2.5))))
     ;; Window B (58s..102s): Committed >= 75e Ravens ride ~1.5t behind Viking/BC vanguard to cast Matrix (3747) / AAM (3753)
     (when (fire-once? sst 'w42-s23-rv-win-b sec 58.0)
       (hash-set! sst 'w42-watch-viking-standoff #f)
       (for ([ct (in-list (hash-ref sst 'w42-s23-cannon-tags '()))])
         (define cb (findf (lambda (b) (= (canary-bldg-tag b) ct)) (canary-world-buildings w)))
         (when cb (set-canary-bldg-hp! cb 0.0)))
       (for ([k (in-range 10)])
         (spawn-bldg! w 1 'supply-depot-lowered (+ 18.0 (* 2.0 k)) 19.5 #:ready? #t))
       (script-w40-clear-combat-units! w)
       ;; Critical-mass committed air vanguard (10 Vikings + 4 BCs = 44 AA supply >= 12.0) + 2 >=75e Ravens starting behind
       (for ([i (in-range 10)])
         (define vk (spawn-unit! w 1 'viking-fighter (+ 108.0 (* 0.4 (modulo i 5))) (+ 108.0 (* 0.45 (quotient i 5)))))
         (set-canary-unit-max-hp! vk 300.0) (set-canary-unit-hp! vk 300.0))
       (for ([i (in-range 4)])
         (define bc (spawn-unit! w 1 'battlecruiser (+ 109.0 (* 0.7 i)) 109.2))
         (set-canary-unit-max-hp! bc 750.0) (set-canary-unit-hp! bc 750.0))
       (for ([ry (in-list '(101.0 102.0))])
         (define rv (spawn-unit! w 1 'raven 101.0 ry))
         (set-canary-unit-max-hp! rv 300.0) (set-canary-unit-hp! rv 300.0)
         (set-canary-unit-energy! rv 140.0))
       (for ([pt (in-list '((116.5 . 116.5) (117.3 . 116.5) (116.5 . 117.3)))])
         (define et (spawn-unit! w 2 'tempest (car pt) (cdr pt) #:order-ab 18))
         (set-canary-unit-max-hp! et 900.0) (set-canary-unit-hp! et 900.0)
         (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag et) (+ frame 2400)))
       (for ([pt (in-list '((117.5 . 117.5) (118.2 . 117.0)))])
         (define ec (spawn-unit! w 2 'carrier (car pt) (cdr pt) #:order-ab 18))
         (set-canary-unit-max-hp! ec 900.0) (set-canary-unit-hp! ec 900.0)
         (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag ec) (+ frame 2400)))
       (hash-set! sst 'w42-watch-raven-vanguard #t))
     (when (>= sec 15.0)
       (set-canary-world-minerals! w 20)
       (set-canary-world-gas! w 10))]
    [else (void)]))

(define (script-w42-scen24! w sst frame sec)
  (case (canary-world-subrun-id w)
    [(zerg_15probe_workerrush_2miner_50m_zergling_and_plateau_leash)
     (when (fire-once? sst 'w42-wr-init sec 16.0)
       (define l2s-z (rt-l2-scratch (canary-world-runtime w)))
       (when (hash? (hash-ref l2s-z 'v2-construction-table #f))
         (hash-clear! (hash-ref l2s-z 'v2-construction-table)))
       (hash-remove! l2s-z 'v2-pending-build-escrow)
       (hash-remove! l2s-z 'v2-pending-expand-escrow)
       (for ([b (in-list (canary-world-buildings w))]
             #:when (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                         (not (memq (canary-bldg-type b) '(hatchery spawning-pool)))))
         (set-canary-bldg-hp! b 0.0))
       (unless (ally-has-prereq? w 'spawning-pool)
         (spawn-bldg! w 1 'spawning-pool 29.5 34.5 #:ready? #t))
       (for ([u (in-list (canary-world-units w))]
             #:when (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0)
                         (not (memq (canary-unit-type u) '(drone overlord larva)))))
         (set-canary-unit-hp! u 0.0))
       ;; Ensure 2 Overlords (+16) + Main Hatchery (+6) = 22 supply cap so 12 Drones (12/22) have free supply for Zerglings!
       (define ov-cnt
         (count (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0) (eq? (canary-unit-type u) 'overlord)))
                (canary-world-units w)))
       (for ([_ (in-range (max 0 (- 2 ov-cnt)))])
         (spawn-unit! w 1 'overlord 34.0 34.0))
       (define main-mps
         (filter (lambda (r) (and (eq? (canary-resource-kind r) 'mineral) (= (canary-resource-base-idx r) 0)))
                 (canary-world-resources w)))
       (define cur-ds
         (filter (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0) (eq? (canary-unit-type u) 'drone)))
                 (canary-world-units w)))
       (for ([d (in-list cur-ds)] [i (in-naturals)])
         (if (>= i 12)
             (set-canary-unit-hp! d 0.0)
             (let ([mp (list-ref main-mps (modulo i (length main-mps)))])
               (set-canary-unit-x! d (+ (canary-resource-x mp) 0.5))
               (set-canary-unit-y! d (+ (canary-resource-y mp) 0.5))
               (set-canary-unit-z! d 12.0)
               (set-canary-unit-max-hp! d 75.0)
               (set-canary-unit-hp! d 75.0)
               (set-canary-unit-order-ab-id! d 3666)
               (set-canary-unit-order-tgt-id! d (canary-resource-tag mp))
               (set-canary-unit-order-tx! d #f)
               (set-canary-unit-order-ty! d #f))))
       (for ([k (in-range 4)]) (spawn-unit! w 1 'larva (+ 31.5 (* 0.6 k)) 30.5))
       ;; 15-Probe worker rush: 12 on Main plateau near mineral line + 1 on same plateau at 14.5t (|dz|<0.45) + 2 on ramp/low-ground (|dz|>=2.0)
       (for ([i (in-range 12)])
         (define ep (spawn-unit! w 2 'probe (+ 37.8 (* 0.32 (modulo i 4))) (+ 33.4 (* 0.36 (quotient i 4)))
                                 #:order-ab 23 #:order-tx 33.5 #:order-ty 33.5))
         (when (= i 0) (set-canary-unit-shield! ep 4.0)))
       (define ep-plat15 (spawn-unit! w 2 'probe 42.5 43.0 #:order-ab 18))
       (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag ep-plat15) (+ frame 1500))
       (for ([pt (in-list '((46.8 . 34.5) (48.4 . 34.5)))])
         (define ep-low (spawn-unit! w 2 'probe (car pt) (cdr pt) #:order-ab 18))
         (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag ep-low) (+ frame 1500)))
       ;; Exact <50M post-Pool trap: 2 retained miners must gather 30M -> 50M and queue Zerglings!
       (set-canary-world-minerals! w 30)
       (set-canary-world-min-frac! w 0.0)
       (set-canary-world-gas! w 0)
       (hash-set! sst 'worker-rush-watch #t)
       (hash-set! sst 'w42-watch-2miner-zergling #t))]

    [(terran_safe_rear_depot_under_ramp_marauder_fire)
     (when (fire-once? sst 'w42-rear-depot-init sec 14.0)
       (for ([b (in-list (canary-world-buildings w))]
             #:when (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)))
         (cond
           [(memq (canary-bldg-type b) '(command-center orbital-command))
            (set-canary-bldg-type! b 'orbital-command)
            (set-canary-bldg-energy! b 20.0)
            (set-canary-bldg-orders! b '())]
           [else (set-canary-bldg-hp! b 0.0)]))
       (spawn-bldg! w 1 'barracks 35.5 35.5 #:ready? #t)
       (for ([u (in-list (canary-world-units w))]
             #:when (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0)))
         (when (eq? (canary-unit-type u) 'scv)
           (set-canary-unit-x! u 30.5)
           (set-canary-unit-y! u 30.5)
           (set-canary-unit-z! u 12.0)
           (when (= (canary-unit-order-ab-id u) 319)
             (set-canary-unit-order-ab-id! u 0)
             (set-canary-unit-order-tx! u #f)
             (set-canary-unit-order-ty! u #f))))
       ;; 12 SCVs + 4 Marines = 16/15 supply block under ramp Marauder + SiegeTank fire!
       (for ([i (in-range 4)])
         (spawn-unit! w 1 'marine (+ 36.5 (* 0.35 i)) 34.5))
       (hash-set! sst 'destroyed-ally-bldgs
                  (cons (vector 43.0 33.0 frame) (hash-ref sst 'destroyed-ally-bldgs '())))
       (for ([i (in-range 4)])
         (define emr (spawn-unit! w 2 'marauder (+ 44.2 (* 0.35 i)) (+ 33.2 (* 0.4 i)) #:order-ab 18))
         (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag emr) (+ frame 1500)))
       (define etk (spawn-unit! w 2 'siege-tank-sieged 45.5 34.5 #:order-ab 18))
       (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag etk) (+ frame 1500))
       (set-canary-world-minerals! w 240)
       (set-canary-world-gas! w 0)
       (hash-set! sst 'w42-watch-safe-rear-depot #t))]

    [(protoss_oracle_50e_raid_ht_rear_pylon_no_psiblast_and_1x_cybercore)
     ;; Window A (10s..44s): Cheese-recovery handoff with 0 CyberneticsCore commits EXACTLY 1 CyberneticsCore (894)
     (when (fire-once? sst 'w42-p-win-a-cyber sec 10.0)
       (define rt0 (canary-world-runtime w))
       (define l2s0 (rt-l2-scratch rt0))
       (when (hash? (hash-ref l2s0 'v2-construction-table #f))
         (hash-clear! (hash-ref l2s0 'v2-construction-table)))
       (hash-remove! l2s0 'v2-pending-build-escrow)
       (hash-remove! l2s0 'v2-pending-expand-escrow)
       (for ([u (in-list (canary-world-units w))]
             #:when (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0) (eq? (canary-unit-type u) 'probe)))
         (when (not (= (canary-unit-order-ab-id u) 3666))
           (set-canary-unit-order-ab-id! u 0)
           (set-canary-unit-order-tx! u #f)
           (set-canary-unit-order-ty! u #f)))
       (set-rt-cheese-mode?! rt0 #t 'pvt-proxy-4gate-zealot-stalker)
       (hash-set! (rt-cheese-state rt0) 'cheese-phase 'follow-up)
       (for ([b (in-list (canary-world-buildings w))]
             #:when (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                         (not (eq? (canary-bldg-type b) 'nexus))))
         (set-canary-bldg-hp! b 0.0))
       ;; Full Pylon coverage across Main plateau so 1st CyberneticsCore (894) lands on a powered tile cleanly
       (for ([pt (in-list '((26.0 . 26.0) (33.0 . 26.0) (39.0 . 28.0)
                            (26.0 . 35.0) (35.0 . 33.0) (40.0 . 36.0)))])
         (spawn-bldg! w 1 'pylon (car pt) (cdr pt) #:ready? #t))
       (spawn-bldg! w 1 'gateway 34.5 35.5 #:ready? #t)
       (define g0 (findf (lambda (r) (and (eq? (canary-resource-kind r) 'geyser) (= (canary-resource-base-idx r) 0)))
                         (canary-world-resources w)))
       (when g0 (spawn-bldg! w 1 'assimilator (canary-resource-x g0) (canary-resource-y g0) #:ready? #t))
       (set-canary-world-minerals! w 500)
       (set-canary-world-gas! w 150)
       (hash-set! sst 'w42-watch-recovery-cybercore #t))
     ;; Window B (46s..80s): <6:00 50..85e Chrono Oracle on 2 Nexuses skips empty-air/home Stasis Wards (en >= 50e preserved for raid)
     (when (fire-once? sst 'w42-p-win-b-oracle sec 46.0)
       (hash-set! sst 'w42-watch-recovery-cybercore #f)
       (hash-set! sst 'w42-recovery-cybercore-total
                  (count (lambda (b) (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                                          (eq? (canary-bldg-type b) 'cybernetics-core)))
                         (canary-world-buildings w)))
       (set-rt-cheese-mode?! (canary-world-runtime w) #f)
       (define l2s-p (rt-l2-scratch (canary-world-runtime w)))
       (when (hash? (hash-ref l2s-p 'v2-construction-table #f))
         (hash-clear! (hash-ref l2s-p 'v2-construction-table)))
       (for ([u (in-list (canary-world-units w))]
             #:when (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0) (eq? (canary-unit-type u) 'probe)))
         (when (not (= (canary-unit-order-ab-id u) 3666))
           (set-canary-unit-order-ab-id! u 0)
           (set-canary-unit-order-tx! u #f)
           (set-canary-unit-order-ty! u #f)))
       (unless (for/or ([b (in-list (canary-world-buildings w))])
                 (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0) (eq? (canary-bldg-type b) 'nexus)
                      (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) 56.5 34.5) 6.0)))
         (spawn-bldg! w 1 'nexus 56.5 34.5 #:ready? #t))
       (unless (ally-has-prereq? w 'cybernetics-core)
         (spawn-bldg! w 1 'cybernetics-core 31.5 28.5 #:ready? #t))
       (spawn-bldg! w 1 'stargate 28.5 31.5 #:ready? #t)
       (define mstp (rt-macro-engine-state (canary-world-runtime w)))
       (when (macro-engine-state? mstp) (set-macro-engine-state-bo-handoff-active?! mstp #t))
       (script-w40-clear-combat-units! w)
       (for ([i (in-range 6)])
         (spawn-unit! w 1 'stalker (+ 56.0 (* 0.35 i)) 35.0))
       ;; Spawn opening Chrono Oracle on-screen at Main Stargate (30.5, 32.5) with 68.0e (50..85e)
       (define or0 (spawn-unit! w 1 'oracle 30.5 32.5))
       (set-canary-unit-energy! or0 68.0)
       (hash-set! sst 'w42-opening-oracle-tag (canary-unit-tag or0))
       (hash-set! sst 'w42-oracle-min-pre-raid-energy 68.0)
       (define ecc (spawn-bldg! w 2 'command-center 167.5 167.5 #:ready? #t))
       (set-canary-bldg-ever-seen-by-ally?! ecc #t)
       (set-canary-world-minerals! w 20)
       (set-canary-world-gas! w 10)
       (hash-set! sst 'w42-watch-opening-oracle-raid #t))
     (when (and (hash-ref sst 'w42-watch-opening-oracle-raid #f) (< sec 85.0))
       (set-canary-world-minerals! w 20)
       (set-canary-world-gas! w 10))
     ;; Window C1 (85s): Stage Main WarpGates + TemplarArchive + 48 Probes on-screen at Main so CG 5 binds WarpGates cleanly
     (when (fire-once? sst 'w42-p-win-c-prep sec 85.0)
       (hash-set! sst 'w42-watch-opening-oracle-raid #f)
       (for ([pt (in-list (take PLAYER-BASE-SITES 3))])
         (unless (for/or ([b (in-list (canary-world-buildings w))])
                   (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0) (eq? (canary-bldg-type b) 'nexus)
                        (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) (car pt) (cdr pt)) 6.0)))
           (spawn-bldg! w 1 'nexus (car pt) (cdr pt) #:ready? #t)))
       (for ([g (in-list (filter (lambda (r) (and (eq? (canary-resource-kind r) 'geyser) (<= (canary-resource-base-idx r) 2)))
                                 (canary-world-resources w)))])
         (unless (for/or ([b (in-list (canary-world-buildings w))])
                   (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0) (eq? (canary-bldg-type b) 'assimilator)
                        (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) (canary-resource-x g) (canary-resource-y g)) 3.0)))
           (spawn-bldg! w 1 'assimilator (canary-resource-x g) (canary-resource-y g) #:ready? #t)))
       (for ([b (in-list (canary-world-buildings w))]
             #:when (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                         (memq (canary-bldg-type b) '(stargate robotics-facility gateway warp-gate))))
         (set-canary-bldg-hp! b 0.0))
       (for ([k (in-range 10)]) (spawn-bldg! w 1 'pylon (+ 19.0 (* 2.1 k)) 22.0 #:ready? #t))
       (spawn-bldg! w 1 'twilight-council 34.5 28.5 #:ready? #t)
       (spawn-bldg! w 1 'templar-archive 37.5 28.5 #:ready? #t)
       (for ([k (in-range 6)])
         (spawn-bldg! w 1 'warp-gate (+ 24.5 (* 2.3 k)) 36.5 #:ready? #t))
       (define cur-p
         (count (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0) (eq? (canary-unit-type u) 'probe)))
                (canary-world-units w)))
       (for ([i (in-range (max 0 (- 48 cur-p)))])
         (define pt (list-ref (take PLAYER-BASE-SITES 3) (modulo i 3)))
         (spawn-unit! w 1 'probe (+ (car pt) 1.5) (+ (cdr pt) 1.5)))
       (set-canary-world-researched-upgrades! w '(warp-gate-research charge blink psi-storm))
       (script-w40-clear-combat-units! w)
       (set-canary-world-minerals! w 20)
       (set-canary-world-gas! w 10))
     ;; Window C2 (90s..108s): 0 live HighTemplars + high bank + unsafe frontline Pylon/Prism -> warps HighTemplar (1416) at safe rear Pylon (>=22t)!
     (when (fire-once? sst 'w42-p-win-c-ht sec 90.0)
       ;; Unsafe frontline Pylon + WarpPrismPhasing within 10..13t (<22t!) of armed ranged Terran army
       (spawn-bldg! w 1 'pylon 96.5 96.5 #:ready? #t)
       (spawn-unit! w 1 'warp-prism-phasing 98.0 98.0)
       (for ([i (in-range 10)])
         (define zl (spawn-unit! w 1 'zealot (+ 99.5 (* 0.35 (modulo i 5))) (+ 99.5 (* 0.35 (quotient i 5)))))
         (set-canary-unit-max-hp! zl 320.0) (set-canary-unit-hp! zl 320.0))
       (for ([i (in-range 8)])
         (define st (spawn-unit! w 1 'stalker (+ 98.5 (* 0.35 (modulo i 4))) (+ 98.5 (* 0.4 (quotient i 4)))))
         (set-canary-unit-max-hp! st 260.0) (set-canary-unit-hp! st 260.0))
       (for ([i (in-range 3)])
         (define im (spawn-unit! w 1 'immortal (+ 98.8 (* 0.45 i)) 99.0))
         (set-canary-unit-max-hp! im 360.0) (set-canary-unit-hp! im 360.0))
       (for ([i (in-range 24)])
         (define em (spawn-unit! w 2 'marine (+ 105.5 (* 0.35 (modulo i 6))) (+ 105.0 (* 0.4 (quotient i 6))) #:order-ab 18))
         (set-canary-unit-max-hp! em 220.0) (set-canary-unit-hp! em 220.0)
         (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag em) (+ frame 2400)))
       (for ([i (in-range 8)])
         (define emr (spawn-unit! w 2 'marauder (+ 107.0 (* 0.4 (modulo i 4))) (+ 106.5 (* 0.4 (quotient i 4))) #:order-ab 18))
         (set-canary-unit-max-hp! emr 240.0) (set-canary-unit-hp! emr 240.0)
         (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag emr) (+ frame 2400)))
       (for ([i (in-range 3)])
         (define etk (spawn-unit! w 2 'siege-tank-sieged (+ 109.0 (* 0.7 i)) 108.5 #:order-ab 18))
         (set-canary-unit-max-hp! etk 650.0) (set-canary-unit-hp! etk 650.0)
         (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag etk) (+ frame 2400)))
       (set-canary-world-minerals! w 1400)
       (set-canary-world-gas! w 950)
       (hash-set! sst 'w42-watch-ht-safe-warp #t)
       (hash-set! sst 'w42-watch-ht-psiblast #t))
     ;; Window C3 (108s..134s): 2 50e (<75e) HighTemplars placed near battle never issue 6.0t Psi Blast Attack (23) into armed ranged enemies
     (when (fire-once? sst 'w42-p-win-c3-psiblast sec 108.0)
       (define ht-tags
         (for/list ([hy (in-list '(98.2 99.0))])
           (define ht (spawn-unit! w 1 'high-templar 98.2 hy))
           (set-canary-unit-max-hp! ht 180.0) (set-canary-unit-hp! ht 180.0)
           (set-canary-unit-energy! ht 50.0)
           (canary-unit-tag ht)))
       (hash-set! sst 'w42-frontline-50e-ht-tags ht-tags)
       (set-canary-world-minerals! w 20)
       (set-canary-world-gas! w 10))
     (when (hash-ref sst 'w42-watch-ht-psiblast #f)
       (for ([htg (in-list (hash-ref sst 'w42-frontline-50e-ht-tags '()))])
         (define hu (findf (lambda (u) (= (canary-unit-tag u) htg)) (canary-world-units w)))
         (when (and hu (> (canary-unit-hp hu) 0.0))
           (set-canary-unit-energy! hu 52.0)))
       (when (and (< sec 108.0) (= (hash-ref sst 'w42-ht-safe-rear-warps 0) 0))
         (set-canary-world-minerals! w (max 1100 (canary-world-minerals w)))
         (set-canary-world-gas! w (max 800 (canary-world-gas w)))))]
    [else (void)]))

(define (script-w43-scen25! w sst frame sec)
  (case (canary-world-subrun-id w)
    [(terran_fp4_reloc_cc_25t_fog_pad_and_post_coalesce_fp4b)
     ;; Phase 0 (12s): Spawn 2nd OrbitalCommand grounded at birth pad (56.5, 34.5) so runtime & auditor pin birth xy!
     (when (fire-once? sst 'w43-s25-birth-oc sec 12.0)
       (for ([b (in-list (canary-world-buildings w))]
             #:when (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)))
         (cond
           [(memq (canary-bldg-type b) '(command-center orbital-command))
            (set-canary-bldg-type! b 'orbital-command)
            (set-canary-bldg-max-energy! b 200.0)
            (set-canary-bldg-energy! b 20.0)
            (set-canary-bldg-orders! b '())]
           [else (set-canary-bldg-hp! b 0.0)]))
       (for ([k (in-range 4)])
         (spawn-bldg! w 1 'supply-depot-lowered (+ 22.0 (* 2.2 k)) 22.0 #:ready? #t))
       (define oc2 (spawn-bldg! w 1 'orbital-command 56.5 34.5 #:ready? #t))
       (set-canary-bldg-energy! oc2 20.0)
       (hash-set! sst 'w43-reloc-oc-tag (canary-bldg-tag oc2))
       (define mstt (rt-macro-engine-state (canary-world-runtime w)))
       (when (macro-engine-state? mstt) (set-macro-engine-state-bo-handoff-active?! mstt #t))
       (set-canary-world-minerals! w 25)
       (set-canary-world-gas! w 10))
     ;; Window A (16s..42s): Relocated OrbitalCommand landed at (104.0, 107.0), 25.0t from fogged enemy expansion pad (104.0, 132.0)!
     (when (fire-once? sst 'w43-s25-reloc-oc sec 16.0)
       (hash-set! sst 'extra-expansion-pads '((104.0 . 107.0) (104.0 . 132.0)))
       ;; Spawn alive unspotted enemy CommandCenter on fogged neighbor pad (104.0, 132.0) (25.0t away > 11.0t OC sight)
       (define fog-ecc (spawn-bldg! w 2 'command-center 104.0 132.0 #:ready? #t))
       (set-canary-bldg-ever-seen-by-ally?! fog-ecc #f)
       ;; Add 4 safe south patches (~7.3t from (104,107), 32.1t from (104,132)) + 4 overlap north patches (~8.3t from (104,107), 16.7t <= 18.0t from (104,132))
       (define safe-reloc-mps
         (for/list ([pt (in-list '((101.0 . 100.0) (103.0 . 100.0) (105.0 . 100.0) (107.0 . 100.0)))])
           (define mt (alloc-tag! w))
           (set-add! (canary-world-mineral-tags-set w) mt)
           (define r (canary-resource mt 'mineral 90 (car pt) (cdr pt) 1500.0))
           (set-canary-world-resources! w (cons r (canary-world-resources w)))
           r))
       (hash-set! sst 'w43-safe-reloc-mp-tags (map canary-resource-tag safe-reloc-mps))
       (for ([pt (in-list '((101.0 . 115.0) (103.0 . 115.5) (105.0 . 115.5) (107.0 . 115.0)))])
         (define mt (alloc-tag! w))
         (set-add! (canary-world-mineral-tags-set w) mt)
         (set-canary-world-resources! w (cons (canary-resource mt 'mineral 91 (car pt) (cdr pt) 1500.0)
                                              (canary-world-resources w))))
       (define oc2
         (findf (lambda (b) (= (canary-bldg-tag b) (hash-ref sst 'w43-reloc-oc-tag -1)))
                (canary-world-buildings w)))
       (when oc2
         (set-canary-bldg-x! oc2 104.0)
         (set-canary-bldg-y! oc2 107.0)
         (set-canary-bldg-z! oc2 (world-z-at w 104.0 107.0)))
       (for ([i (in-range 6)])
         (define scv (spawn-unit! w 1 'scv (+ 102.5 (* 0.5 i)) 104.0))
         (set-canary-unit-order-ab-id! scv 0)
         (set-canary-unit-order-tgt-id! scv 0))
       (refresh-visibility-grid! w)
       (hash-set! sst 'w43-watch-fp4a-reloc #t))
     ;; Window B (42s..72s): 8 idle Main SCVs receive HARVEST_GATHER (3666), then 1 step later (dt=8 <= 16f) 8 enemy rushers hit Main!
     (when (fire-once? sst 'w43-s25-fp4b-prep sec 42.0)
       (define main-scvs
         (filter (lambda (u)
                   (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0)
                        (eq? (canary-unit-type u) 'scv)
                        (<= (dist2d (canary-unit-x u) (canary-unit-y u) 32.5 32.5) 16.0)))
                 (canary-world-units w)))
       (for ([u (in-list (take main-scvs (min 8 (length main-scvs))))] [i (in-naturals)])
         (set-canary-unit-x! u (+ 31.2 (* 0.45 (modulo i 4))))
         (set-canary-unit-y! u (+ 31.2 (* 0.45 (quotient i 4))))
         (set-canary-unit-z! u 12.0)
         (set-canary-unit-max-hp! u 90.0)
         (set-canary-unit-hp! u 90.0)
         (set-canary-unit-order-ab-id! u 0)
         (set-canary-unit-order-tgt-id! u 0)
         (set-canary-unit-order-tx! u #f)
         (set-canary-unit-order-ty! u #f))
       (hash-set! sst 'w43-main-gather-fired-frame -1)
       (hash-set! sst 'w43-watch-fp4b #t))
     (when (and (hash-ref sst 'w43-watch-fp4b #f)
                (>= (hash-ref sst 'w43-main-gather-fired-frame -1) 0)
                (not (hash-ref sst 'w43-fp4b-rush-spawned? #f)))
       (hash-set! sst 'w43-fp4b-rush-spawned? #t)
       (for ([i (in-range 8)])
         (define es (spawn-unit! w 2 'scv (+ 31.6 (* 0.35 (modulo i 4))) (+ 31.6 (* 0.35 (quotient i 4)))
                                 #:order-ab 23 #:order-tx 32.0 #:order-ty 32.0))
         (set-canary-unit-max-hp! es 95.0)
         (set-canary-unit-hp! es 95.0)))
     (when (>= sec 12.0)
       (set-canary-world-minerals! w 25)
       (set-canary-world-gas! w 10)
       (for ([b (in-list (canary-world-buildings w))]
             #:when (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                         (eq? (canary-bldg-type b) 'orbital-command)))
         (set-canary-bldg-energy! b 20.0)))]

    [(terran_tank_045_splash_redirect_melee_unsiege_and_18t_commit_leapfrog)
     ;; Window A (14s..38s): 2.0 == 2.0 Chargelots hugging Marauders + splash-safe enemy Pylon/Gateway within [2..13]t -> redirects to structure, 0 FF!
     (when (fire-once? sst 'w43-s25-tank-win-a sec 14.0)
       (for ([b (in-list (canary-world-buildings w))]
             #:when (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)))
         (cond
           [(memq (canary-bldg-type b) '(command-center orbital-command))
            (set-canary-bldg-type! b 'orbital-command)
            (set-canary-bldg-energy! b 20.0)
            (set-canary-bldg-orders! b '())]
           [else (set-canary-bldg-hp! b 0.0)]))
       (for ([k (in-range 8)])
         (spawn-bldg! w 1 'supply-depot-lowered (+ 20.0 (* 2.0 k)) 21.5 #:ready? #t))
       (script-w40-clear-combat-units! w)
       (define mstt (rt-macro-engine-state (canary-world-runtime w)))
       (when (macro-engine-state? mstt) (set-macro-engine-state-bo-handoff-active?! mstt #t))
       (define tk-tags
         (for/list ([i (in-range 3)])
           (define tk (spawn-unit! w 1 'siege-tank-sieged 96.0 (+ 96.0 (* 0.8 i))))
           (set-canary-unit-max-hp! tk 600.0) (set-canary-unit-hp! tk 600.0)
           (canary-unit-tag tk)))
       (hash-set! sst 'w43-ff-tank-tags tk-tags)
       (define mr-tags
         (for/list ([i (in-range 4)])
           (define mr (spawn-unit! w 1 'marauder 101.8 (+ 96.0 (* 0.55 i))))
           (set-canary-unit-max-hp! mr 600.0) (set-canary-unit-hp! mr 600.0)
           (canary-unit-tag mr)))
       (hash-set! sst 'w43-ff-marauder-tags mr-tags)
       (define zl-tags
         (for/list ([i (in-range 4)])
           (define zl (spawn-unit! w 2 'zealot 102.15 (+ 96.0 (* 0.55 i)) #:order-ab 18))
           (set-canary-unit-max-hp! zl 600.0) (set-canary-unit-hp! zl 600.0)
           (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag zl) (+ frame 3000))
           (canary-unit-tag zl)))
       (hash-set! sst 'w43-ff-zealot-tags zl-tags)
       (define epy (spawn-bldg! w 2 'pylon 105.0 100.8 #:ready? #t))
       (set-canary-bldg-max-hp! epy 3500.0) (set-canary-bldg-hp! epy 3500.0)
       (set-canary-bldg-ever-seen-by-ally?! epy #t)
       (define egw (spawn-bldg! w 2 'gateway 106.2 101.4 #:ready? #t))
       (set-canary-bldg-max-hp! egw 4000.0) (set-canary-bldg-hp! egw 4000.0)
       (set-canary-bldg-ever-seen-by-ally?! egw #t)
       (hash-set! sst 'w43-ff-safe-bldg-tags (list (canary-bldg-tag epy) (canary-bldg-tag egw)))
       (set-canary-world-minerals! w 25)
       (set-canary-world-gas! w 10)
       (hash-set! sst 'w43-watch-tank-ff #t))
     ;; Keep Chargelots hugging Marauders (2.0 == 2.0 supply within 0.35t <= 1.65t splash!) and safe structure live-visible during Window A & B
     (when (and (hash-ref sst 'w43-watch-tank-ff #f) (< sec 67.0))
       (define target-x (if (< sec 39.0) 101.6 100.0))
       (for ([mtg (in-list (hash-ref sst 'w43-ff-marauder-tags '()))]
             [ztg (in-list (hash-ref sst 'w43-ff-zealot-tags '()))]
             [i (in-naturals)])
         (define mu (findf (lambda (u) (= (canary-unit-tag u) mtg)) (canary-world-units w)))
         (define zu (findf (lambda (u) (= (canary-unit-tag u) ztg)) (canary-world-units w)))
         (when (and mu (> (canary-unit-hp mu) 0.0) zu (> (canary-unit-hp zu) 0.0))
           (define py (+ 96.0 (* 0.55 i)))
           (set-canary-unit-x! mu target-x)
           (set-canary-unit-y! mu py)
           (set-canary-unit-hp! mu 600.0)
           (set-canary-unit-x! zu (+ target-x 0.32))
           (set-canary-unit-y! zu py)
           (set-canary-unit-hp! zu 600.0)))
       (for ([btg (in-list (hash-ref sst 'w43-ff-safe-bldg-tags '()))])
         (define eb (findf (lambda (b) (= (canary-bldg-tag b) btg)) (canary-world-buildings w)))
         (when (and eb (> (canary-bldg-hp eb) 0.0))
           (paint-vis-circle! (canary-world-explored-bytes w) (canary-world-vis-bytes w)
                              (canary-bldg-x eb) (canary-bldg-y eb) 2.5))))
     ;; Window B (40s..66s): Remove safe enemy structures -> melee Chargelot overrun triggers MORPH_UNSIEGE (390) with 0 FF!
     (when (fire-once? sst 'w43-s25-tank-win-b sec 40.0)
       (for ([btg (in-list (hash-ref sst 'w43-ff-safe-bldg-tags '()))])
         (define eb (findf (lambda (b) (= (canary-bldg-tag b) btg)) (canary-world-buildings w)))
         (when eb
           (set-canary-bldg-hp! eb 0.0)
           (set-canary-world-dead-tags-step! w (cons btg (canary-world-dead-tags-step w)))))
       (hash-set! sst 'dead-fog-enemy-bldg-snaps '())
       (hash-set! sst 'w43-watch-tank-melee-unsiege #t))
     ;; Window C (68s..108s): 4 SiegeTankSieged at ~18.0t (14.5..26.5t commit dead-zone) leapfrog-unsiege (390) with 0 >13.0t point A-moves!
     (when (fire-once? sst 'w43-s25-tank-win-c sec 68.0)
       (hash-set! sst 'w43-watch-tank-ff #f)
       (hash-set! sst 'w43-watch-tank-melee-unsiege #f)
       (script-w40-clear-combat-units! w)
       (for ([i (in-range 16)])
         (define m (spawn-unit! w 1 'marine (+ 99.5 (* 0.35 (modulo i 4))) (+ 99.2 (* 0.4 (quotient i 4)))))
         (set-canary-unit-max-hp! m 55.0) (set-canary-unit-hp! m 55.0))
       (for ([i (in-range 6)])
         (define mr (spawn-unit! w 1 'marauder (+ 100.2 (* 0.35 (modulo i 3))) (+ 99.6 (* 0.5 (quotient i 3)))))
         (set-canary-unit-max-hp! mr 125.0) (set-canary-unit-hp! mr 125.0))
       (define mv (spawn-unit! w 1 'medivac 104.5 105.5))
       (set-canary-unit-max-hp! mv 150.0) (set-canary-unit-hp! mv 150.0)
       (for ([i (in-range 4)])
         (define tk (spawn-unit! w 1 'siege-tank-sieged 99.0 (+ 99.0 (* 0.75 i))))
         (set-canary-unit-max-hp! tk 175.0) (set-canary-unit-hp! tk 175.0))
       ;; Outpost at (111.7, 112.7): dist from (99.0, 100.0) = 17.96t (~18.0t inside 13.2..24.0t commit leapfrog band!)
       ;; Use normal SC2 unit/structure HP (topped up each step) so combat-sim decisively enters 'commit!
       (define enx (spawn-bldg! w 2 'nexus 112.4 113.4 #:ready? #t))
       (set-canary-bldg-ever-seen-by-ally?! enx #t)
       (define epy-c (spawn-bldg! w 2 'pylon 111.9 112.9 #:ready? #t))
       (set-canary-bldg-ever-seen-by-ally?! epy-c #t)
       (hash-set! sst 'w43-win-c-outpost-btags (list (canary-bldg-tag enx) (canary-bldg-tag epy-c)))
       (define st-tags
         (for/list ([pt (in-list '((111.7 . 112.7) (112.2 . 112.2)))])
           (define st0 (spawn-unit! w 2 'stalker (car pt) (cdr pt) #:order-ab 18))
           (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag st0) (+ frame 3000))
           (canary-unit-tag st0)))
       (hash-set! sst 'w43-win-c-outpost-utags st-tags)
       (hash-set! sst 'w43-watch-tank-18t-commit #t))
     (when (hash-ref sst 'w43-watch-tank-18t-commit #f)
       (paint-vis-circle! (canary-world-explored-bytes w) (canary-world-vis-bytes w) 112.0 112.8 3.5)
       (for ([utg (in-list (hash-ref sst 'w43-win-c-outpost-utags '()))]
             [pt (in-list '((111.7 . 112.7) (112.2 . 112.2)))])
         (define eu0 (findf (lambda (u) (= (canary-unit-tag u) utg)) (canary-world-units w)))
         (when (and eu0 (> (canary-unit-hp eu0) 0.0))
           (set-canary-unit-x! eu0 (car pt))
           (set-canary-unit-y! eu0 (cdr pt))
           (set-canary-unit-hp! eu0 (canary-unit-max-hp eu0))
           (set-canary-unit-shield! eu0 (canary-unit-max-shield eu0))))
       (for ([btg (in-list (hash-ref sst 'w43-win-c-outpost-btags '()))])
         (define eb0 (findf (lambda (b) (= (canary-bldg-tag b) btg)) (canary-world-buildings w)))
         (when (and eb0 (> (canary-bldg-hp eb0) 0.0))
           (set-canary-bldg-hp! eb0 (canary-bldg-max-hp eb0))
           (set-canary-bldg-shield! eb0 (canary-bldg-max-shield eb0)))))
     (when (>= sec 14.0)
       (set-canary-world-minerals! w 25)
       (set-canary-world-gas! w 10)
       (for ([b (in-list (canary-world-buildings w))]
             #:when (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                         (eq? (canary-bldg-type b) 'orbital-command)))
         (set-canary-bldg-energy! b 20.0)))]
    [else (void)]))

(define (script-w43-scen26! w sst frame sec)
  (case (canary-world-subrun-id w)
    [(zerg_viper_infestor_75e_hold_and_corruptor_broodlord_staging)
     ;; 50e Vipers & <75e Infestors hold out of 'main-army Attack-Move (0 Attack-23 orders!) while 3 Corruptors under GreaterSpire stage & morph BroodLord (1372)!
     (when (fire-once? sst 'w43-s26-zerg-init sec 14.0)
       (define mh
         (findf (lambda (b) (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                                 (memq (canary-bldg-type b) '(hatchery lair hive))
                                 (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) 32.5 32.5) 8.0)))
                (canary-world-buildings w)))
       (when mh
         (set-canary-bldg-type! mh 'hive)
         (set-canary-bldg-max-hp! mh 2500.0)
         (set-canary-bldg-hp! mh 2500.0))
       (for ([pt (in-list (take (cdr PLAYER-BASE-SITES) 2))])
         (unless (for/or ([b (in-list (canary-world-buildings w))])
                   (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                        (memq (canary-bldg-type b) '(hatchery lair hive))
                        (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) (car pt) (cdr pt)) 8.0)))
           (spawn-bldg! w 1 'hatchery (car pt) (cdr pt) #:ready? #t)))
       (for ([g (in-list (filter (lambda (r) (and (eq? (canary-resource-kind r) 'geyser) (<= (canary-resource-base-idx r) 2)))
                                 (canary-world-resources w)))])
         (spawn-bldg! w 1 'extractor (canary-resource-x g) (canary-resource-y g) #:ready? #t))
       (for ([ts (in-list '((spawning-pool 28.0 34.0) (roach-warren 28.0 30.0)
                            (hydralisk-den 30.5 28.0) (infestation-pit 36.5 28.0)
                            (greater-spire 36.5 31.5) (evolution-chamber 25.5 32.0)))])
         (spawn-bldg! w 1 (first ts) (second ts) (third ts) #:ready? #t))
       (refresh-creep-grid! w)
       (for ([_ (in-range 16)]) (spawn-unit! w 1 'overlord 30.0 30.0))
       (define mstz (rt-macro-engine-state (canary-world-runtime w)))
       (when (macro-engine-state? mstz) (set-macro-engine-state-bo-handoff-active?! mstz #t))
       (script-w40-clear-combat-units! w)
       ;; Active 'main-army forward ground engagement at (108, 108) vs ground-only Protoss (enemy-air-share = 0.0 < 0.25)
       (for ([i (in-range 12)])
         (define r (spawn-unit! w 1 'roach (+ 107.5 (* 0.35 (modulo i 4))) (+ 107.5 (* 0.4 (quotient i 4)))))
         (set-canary-unit-max-hp! r 360.0) (set-canary-unit-hp! r 360.0))
       (for ([i (in-range 12)])
         (define h (spawn-unit! w 1 'hydralisk (+ 106.5 (* 0.35 (modulo i 4))) (+ 106.5 (* 0.4 (quotient i 4)))))
         (set-canary-unit-max-hp! h 260.0) (set-canary-unit-hp! h 260.0))
       (for ([i (in-range 6)])
         (define es (spawn-unit! w 2 'stalker (+ 115.5 (* 0.45 (modulo i 3))) (+ 115.5 (* 0.45 (quotient i 3))) #:order-ab 18))
         (set-canary-unit-max-hp! es 800.0) (set-canary-unit-hp! es 800.0)
         (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag es) (+ frame 3000)))
       (for ([i (in-range 3)])
         (define ei (spawn-unit! w 2 'immortal (+ 116.5 (* 0.5 i)) 116.5 #:order-ab 18))
         (set-canary-unit-max-hp! ei 1200.0) (set-canary-unit-hp! ei 1200.0)
         (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag ei) (+ frame 3000)))
       ;; 2 fresh 50e Vipers + 2 fresh 50e Infestors at Main + 1 55e Infestor near forward army
       (define vp-tags
         (for/list ([vy (in-list '(33.2 34.0))])
           (define vp (spawn-unit! w 1 'viper 33.8 vy))
           (set-canary-unit-energy! vp 50.0)
           (canary-unit-tag vp)))
       (define inf-tags
         (append
          (for/list ([iy (in-list '(31.2 31.8))])
            (define inf (spawn-unit! w 1 'infestor 34.2 iy))
            (set-canary-unit-energy! inf 50.0)
            (canary-unit-tag inf))
          (list (let ([inf-f (spawn-unit! w 1 'infestor 103.5 103.5)])
                  (set-canary-unit-max-hp! inf-f 260.0) (set-canary-unit-hp! inf-f 260.0)
                  (set-canary-unit-energy! inf-f 55.0)
                  (canary-unit-tag inf-f)))))
       (hash-set! sst 'w43-sub75-viper-tags vp-tags)
       (hash-set! sst 'w43-sub75-infestor-tags inf-tags)
       ;; 3 morph-parent Corruptors (< 4 BroodLords) under active GreaterSpire at Main
       (define corr-tags
         (for/list ([i (in-range 3)])
           (define cr (spawn-unit! w 1 'corruptor (+ 35.0 (* 0.6 i)) 32.0))
           (canary-unit-tag cr)))
       (hash-set! sst 'w43-staged-corruptor-tags corr-tags)
       (set-canary-world-minerals! w 1200)
       (set-canary-world-gas! w 1200)
       (hash-set! sst 'w43-watch-viper-infestor-hold #t))
     (when (hash-ref sst 'w43-watch-viper-infestor-hold #f)
       (when (< (hash-ref sst 'brood-lord-1372-morphs 0) 2)
         (set-canary-world-minerals! w (max 900 (canary-world-minerals w)))
         (set-canary-world-gas! w (max 900 (canary-world-gas w)))))]

    [(protoss_owm_6m_zerg_nat_roach_hydra_lair_unlatch)
     ;; Early-scouted Zerg Natural (<=80s, progress >=0.30) + >3024f un-resighted fog + 6m Roach-Hydra + Lair (arm > 1,100) NEVER latches false b=1/1!
     (when (fire-once? sst 'w43-s26-owm-nat-scout sec 45.0)
       (define nat-h (spawn-bldg! w 2 'hatchery 143.5 165.5 #:ready? #f #:build-frames 700))
       (set-canary-bldg-build-progress! nat-h 0.45)
       (set-canary-bldg-build-rem-frames! nat-h 385)
       (set-canary-bldg-ever-seen-by-ally?! nat-h #t)
       (paint-vis-circle! (canary-world-explored-bytes w) (canary-world-vis-bytes w) 143.5 165.5 5.0)
       ;; Guard perimeter ahead of Enemy Nat so later random probes/observers never re-sight (143.5, 165.5) directly
       (for ([pt (in-list '((132.0 . 155.0) (134.0 . 153.0)))])
         (define q (spawn-unit! w 2 'queen (car pt) (cdr pt) #:order-ab 18))
         (set-canary-unit-max-hp! q 400.0) (set-canary-unit-hp! q 400.0))
       (spawn-bldg! w 2 'spore-crawler 133.0 154.0 #:ready? #t)
       (hash-set! sst 'w43-watch-owm-zerg-nat #t))
     ;; At ~292s (~5m52s): Upgrade Zerg Main to Lair (seen via brief scout) + reveal 8 Roaches + 8 Hydralisks (arm = 2,200 > 1,100)
     (when (fire-once? sst 'w43-s26-owm-6m-lair sec 292.0)
       (define emh
         (findf (lambda (b) (and (= (canary-bldg-owner b) 2) (> (canary-bldg-hp b) 0.0)
                                 (memq (canary-bldg-type b) '(hatchery lair hive))
                                 (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) 167.5 167.5) 8.0)))
                (canary-world-buildings w)))
       (when emh
         (set-canary-bldg-type! emh 'lair)
         (set-canary-bldg-ever-seen-by-ally?! emh #t))
       (for ([i (in-range 8)])
         (define er (spawn-unit! w 2 'roach (+ 118.0 (* 0.45 (modulo i 4))) (+ 118.0 (* 0.45 (quotient i 4))) #:order-ab 18))
         (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag er) (+ frame 900)))
       (for ([i (in-range 8)])
         (define eh (spawn-unit! w 2 'hydralisk (+ 120.0 (* 0.45 (modulo i 4))) (+ 120.0 (* 0.45 (quotient i 4))) #:order-ab 18))
         (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag eh) (+ frame 900))))]

    [(terran_zero_army_endgame_2688f_cleared_pad_expiry_and_convoy_bypass)
     ;; Zero-enemy-army endgame cleanup (>=40 ally army sup, <6 believed enemy army sup) expires >2688f 'cleared pads & bypasses 6.8t Tank convoy pacing!
     (when (fire-once? sst 'w43-s26-endgame-init sec 14.0)
       (hash-set! sst 'extra-expansion-pads ENEMY-BASE-SITES)
       (for ([b (in-list (canary-world-buildings w))]
             #:when (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)))
         (cond
           [(memq (canary-bldg-type b) '(command-center orbital-command))
            (set-canary-bldg-type! b 'orbital-command)
            (set-canary-bldg-energy! b 20.0)
            (set-canary-bldg-orders! b '())]
           [else (set-canary-bldg-hp! b 0.0)]))
       (for ([k (in-range 10)])
         (spawn-bldg! w 1 'supply-depot-lowered (+ 18.0 (* 2.0 k)) 21.0 #:ready? #t))
       ;; Destroy default Enemy Main at (167.5, 167.5) and sight-clear (167.5, 167.5) & (143.5, 165.5) so OWM knows 0 enemy bases/army remain there
       (for ([eb (in-list (canary-world-buildings w))]
             #:when (and (= (canary-bldg-owner eb) 2) (> (canary-bldg-hp eb) 0.0)))
         (set-canary-bldg-hp! eb 0.0)
         (set-canary-world-dead-tags-step! w (cons (canary-bldg-tag eb) (canary-world-dead-tags-step w))))
       (hash-set! sst 'dead-fog-enemy-bldg-snaps '())
       (paint-vis-circle! (canary-world-explored-bytes w) (canary-world-vis-bytes w) 167.5 167.5 10.0)
       (paint-vis-circle! (canary-world-explored-bytes w) (canary-world-vis-bytes w) 143.5 165.5 10.0)
       ;; Spawn 1 hidden unspotted enemy Hatchery in fog at Enemy 3rd (161.5, 133.5)
       (define hid-h (spawn-bldg! w 2 'hatchery 161.5 133.5 #:ready? #t))
       (set-canary-bldg-ever-seen-by-ally?! hid-h #f)
       (script-w40-clear-combat-units! w)
       ;; 48-supply Terran force: 20 Marines + 8 Marauders (36 Bio sup) forward at (98, 96) + 4 slow SiegeTanks (12 sup) 22.6t behind at (82, 80)
       (for ([i (in-range 20)])
         (spawn-unit! w 1 'marine (+ 97.5 (* 0.35 (modulo i 5))) (+ 95.5 (* 0.35 (quotient i 5)))))
       (for ([i (in-range 8)])
         (spawn-unit! w 1 'marauder (+ 98.2 (* 0.35 (modulo i 4))) (+ 96.2 (* 0.4 (quotient i 4)))))
       (for ([i (in-range 4)])
         (spawn-unit! w 1 'siege-tank (+ 81.5 (* 0.5 i)) 80.0))
       (define teng (rt-tactics-engine-state (canary-world-runtime w)))
       (define sreg (and (tactics-engine-state? teng) (tactics-engine-state-registry teng)))
       (when sreg
         (define v-ht (squad-registry-visited-sweep-pads sreg))
         (define stale-f (- frame 2720))
         (define bk-e3 (cons (exact-round (/ 161.5 6.0)) (exact-round (/ 133.5 6.0))))
         (define bk-e4 (cons (exact-round (/ 117.5 6.0)) (exact-round (/ 161.5 6.0))))
         (hash-set! v-ht (cons 'cleared bk-e3) stale-f)
         (hash-set! v-ht (cons 'cleared bk-e4) stale-f)
         ;; Freshly cleared marks on own half + Enemy Main & Nat so sweep targets the expired 2688f pads!
         (for ([pt (in-list PLAYER-BASE-SITES)])
           (hash-set! v-ht (cons 'cleared (cons (exact-round (/ (car pt) 6.0)) (exact-round (/ (cdr pt) 6.0)))) frame))
         (hash-set! v-ht (cons 'cleared (cons (exact-round (/ 167.5 6.0)) (exact-round (/ 167.5 6.0)))) frame)
         (hash-set! v-ht (cons 'cleared (cons (exact-round (/ 143.5 6.0)) (exact-round (/ 165.5 6.0)))) frame)
         (hash-set! sst 'w43-seeded-stale-cleared-frame stale-f))
       (define mstt (rt-macro-engine-state (canary-world-runtime w)))
       (when (macro-engine-state? mstt) (set-macro-engine-state-bo-handoff-active?! mstt #t))
       (set-canary-world-minerals! w 25)
       (set-canary-world-gas! w 10)
       (hash-set! sst 'w43-watch-zero-army-endgame-sweep #t))
     (when (>= sec 14.0)
       (set-canary-world-minerals! w 25)
       (set-canary-world-gas! w 10)
       (for ([b (in-list (canary-world-buildings w))]
             #:when (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                         (eq? (canary-bldg-type b) 'orbital-command)))
         (set-canary-bldg-energy! b 20.0)))]
    [else (void)]))

(define (script-w44-scen27! w sst frame sec)
  (case (canary-world-subrun-id w)
    [(zc_fog_roach_ravager_commit_and_cg9_viper_infestor_no_amove)
     (script-w44-scen27-zc! w sst frame sec)]
    [(pc_vs_random_safe_cheese_and_cg9_ht_no_amove)
     (script-w44-scen27-pc! w sst frame sec)]
    [(tc_proxy_2rax_reaper_abort_sync_and_addon_lift_pad_dedup)
     (script-w44-scen27-tc! w sst frame sec)]
    [else (void)]))

(define (script-w44-scen27-zc! w sst frame sec)
  (when (fire-once? sst 'w44-zc-scout-protoss-prod sec 60.0)
    (define enx2 (spawn-bldg! w 2 'nexus 143.5 165.5 #:ready? #t))
    (set-canary-bldg-ever-seen-by-ally?! enx2 #t)
    (for ([ts (in-list '((pylon 162.0 162.0) (pylon 146.0 162.0)
                         (gateway 160.0 160.0) (cybernetics-core 160.0 164.5)
                         (assimilator 161.0 172.0)))])
      (define eb (spawn-bldg! w 2 (first ts) (second ts) (third ts) #:ready? #t))
      (set-canary-bldg-ever-seen-by-ally?! eb #t))
    (for ([i (in-range 16)])
      (spawn-unit! w 2 'probe (+ 169.0 (* 0.3 (modulo i 4))) (+ 169.0 (* 0.3 (quotient i 4))) #:order-ab 18))
    (for ([eb (in-list (canary-world-buildings w))] #:when (= (canary-bldg-owner eb) 2))
      (set-canary-bldg-ever-seen-by-ally?! eb #t))
    (paint-vis-circle! (canary-world-explored-bytes w) (canary-world-vis-bytes w) 167.5 167.5 11.0)
    (paint-vis-circle! (canary-world-explored-bytes w) (canary-world-vis-bytes w) 143.5 165.5 8.0))
  (when (and (>= sec 95.0) (< sec 269.0))
    ;; Keep Overlords out of Enemy Main/Nat (>35t) so Protoss production stays in fog (0 live visible enemies, believed > 0)
    (for ([u (in-list (canary-world-units w))]
          #:when (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0)
                      (memq (canary-unit-type u) '(overlord overseer))))
      (when (> (canary-unit-x u) 115.0) (set-canary-unit-x! u 90.0))
      (when (> (canary-unit-y u) 115.0) (set-canary-unit-y! u 90.0))))
  (when (fire-once? sst 'w44-zc-stage-commit-spike sec 222.0)
    (unless (for/or ([b (in-list (canary-world-buildings w))])
              (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                   (memq (canary-bldg-type b) '(hatchery lair hive))
                   (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) 56.5 34.5) 8.0)))
      (spawn-bldg! w 1 'hatchery 56.5 34.5 #:ready? #t))
    (unless (ally-has-prereq? w 'spawning-pool)
      (spawn-bldg! w 1 'spawning-pool 28.0 34.0 #:ready? #t))
    (unless (ally-has-prereq? w 'roach-warren)
      (spawn-bldg! w 1 'roach-warren 28.0 30.0 #:ready? #t))
    (for ([_ (in-range 6)]) (spawn-unit! w 1 'overlord 30.0 30.0))
    (set-canary-world-researched-upgrades!
     w (remove-duplicates (cons 'metabolic-boost (canary-world-researched-upgrades w)) eq?))
    (for ([i (in-range 8)])
      (spawn-unit! w 1 'roach (+ 36.0 (* 0.35 (modulo i 4))) (+ 34.0 (* 0.35 (quotient i 4)))))
    (for ([i (in-range 3)])
      (spawn-unit! w 1 'ravager (+ 35.5 (* 0.4 i)) 35.2))
    (for ([i (in-range 10)])
      (spawn-unit! w 1 'zergling (+ 37.5 (* 0.3 (modulo i 5))) (+ 34.0 (* 0.3 (quotient i 5)))))
    (set-canary-world-minerals! w 180)
    (set-canary-world-gas! w 60)
    (hash-set! sst 'w44-watch-zc-fog-commit #t))
  (script-w44-scen27-zc-tail! w sst frame sec))

(define (script-w44-scen27-zc-tail! w sst frame sec)
  (when (and (hash-ref sst 'w44-watch-zc-fog-commit #f) (< sec 269.0))
    (set-canary-world-minerals! w (min 260 (canary-world-minerals w)))
    ;; Keep marching timing army in mid-map fog (> 26.0t outside Enemy Nat/Main) so 0 enemy units/bldgs are in live sight
    (for ([u (in-list (canary-world-units w))]
          #:when (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0)
                      (memq (canary-unit-type u) '(roach ravager zergling))))
      (when (> (canary-unit-x u) 104.0) (set-canary-unit-x! u 104.0))
      (when (> (canary-unit-y u) 104.0) (set-canary-unit-y! u 104.0))))
  (when (fire-once? sst 'w44-zc-cg9-window sec 270.0)
    (hash-set! sst 'w44-watch-zc-fog-commit #f)
    (set-rt-cheese-mode?! (canary-world-runtime w) #f)
    (define mstz (rt-macro-engine-state (canary-world-runtime w)))
    (when (macro-engine-state? mstz) (set-macro-engine-state-bo-handoff-active?! mstz #t))
    (for ([b (in-list (canary-world-buildings w))]
          #:when (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                      (memq (canary-bldg-type b) '(hatchery lair hive))
                      (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) 32.5 32.5) 8.0)))
      (set-canary-bldg-type! b 'hive)
      (set-canary-bldg-max-hp! b 2500.0) (set-canary-bldg-hp! b 2500.0))
    (spawn-bldg! w 1 'hydralisk-den 30.5 28.0 #:ready? #t)
    (spawn-bldg! w 1 'infestation-pit 36.5 28.0 #:ready? #t)
    (spawn-bldg! w 1 'greater-spire 36.5 31.5 #:ready? #t)
    (spawn-bldg! w 1 'evolution-chamber 26.0 30.0 #:ready? #t)
    (spawn-bldg! w 1 'evolution-chamber 26.0 33.0 #:ready? #t)
    (for ([_ (in-range 10)]) (spawn-unit! w 1 'overlord 30.0 30.0))
    (script-w40-clear-combat-units! w)
    (for ([i (in-range 12)])
      (spawn-unit! w 1 'roach (+ 84.0 (* 0.35 (modulo i 4))) (+ 84.0 (* 0.35 (quotient i 4)))))
    (for ([i (in-range 10)])
      (spawn-unit! w 1 'hydralisk (+ 83.0 (* 0.35 (modulo i 5))) (+ 83.0 (* 0.35 (quotient i 5)))))
    (define z-casters
      (append
       (for/list ([dx (in-list '(0.0 0.7))])
         (define vp (spawn-unit! w 1 'viper (+ 81.5 dx) 81.5))
         (set-canary-unit-energy! vp 125.0)
         (canary-unit-tag vp))
       (for/list ([dx (in-list '(0.0 0.7))])
         (define inf (spawn-unit! w 1 'infestor (+ 81.5 dx) 82.2))
         (set-canary-unit-energy! inf 115.0)
         (canary-unit-tag inf))))
    (hash-set! sst 'w44-cg9-caster-tags z-casters)
    (set-canary-world-minerals! w 800)
    (set-canary-world-gas! w 450)
    (hash-set! sst 'w44-watch-cg9-casters #t)))

(define (script-w44-scen27-pc! w sst frame sec)
  (when (< sec 19.0)
    (hash-set! sst 'w44-watch-pc-unknown-spec #t))
  (when (fire-once? sst 'w44-pc-reveal-terran sec 20.0)
    (hash-set! sst 'w44-watch-pc-unknown-spec #f)
    (define em (spawn-unit! w 2 'marine 39.5 34.5 #:order-ab 18))
    (hash-set! sst 'w44-pc-reveal-marine-tag (canary-unit-tag em))
    (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag em) (+ frame 240)))
  (when (fire-once? sst 'w44-pc-cg9-ht-window sec 26.0)
    (for ([eu (in-list (canary-world-units w))]
          #:when (= (canary-unit-tag eu) (hash-ref sst 'w44-pc-reveal-marine-tag -1)))
      (set-canary-unit-hp! eu 0.0))
    (set-rt-cheese-mode?! (canary-world-runtime w) #f)
    (define mstp (rt-macro-engine-state (canary-world-runtime w)))
    (when (macro-engine-state? mstp) (set-macro-engine-state-bo-handoff-active?! mstp #t))
    (for ([k (in-range 8)]) (spawn-bldg! w 1 'pylon (+ 20.0 (* 2.2 k)) 21.5 #:ready? #t))
    (spawn-bldg! w 1 'pylon 35.0 35.0 #:ready? #t)
    (for ([ts (in-list '((gateway 34.5 31.5) (cybernetics-core 34.5 28.5)
                         (twilight-council 37.5 28.5) (templar-archive 37.5 31.5)
                         (forge 26.0 30.0) (forge 26.0 33.0)))])
      (spawn-bldg! w 1 (first ts) (second ts) (third ts) #:ready? #t))
    (set-canary-world-researched-upgrades! w '(warp-gate-research psi-storm))
    (script-w40-clear-combat-units! w)
    (for ([i (in-range 10)])
      (spawn-unit! w 1 'stalker (+ 84.0 (* 0.35 (modulo i 5))) (+ 84.0 (* 0.35 (quotient i 5)))))
    (for ([i (in-range 4)])
      (spawn-unit! w 1 'zealot (+ 85.0 (* 0.35 i)) 85.0))
    (define ht-tags
      (for/list ([dx (in-list '(0.0 0.7))])
        (define ht (spawn-unit! w 1 'high-templar (+ 81.5 dx) 81.5))
        (set-canary-unit-energy! ht 120.0)
        (canary-unit-tag ht)))
    (hash-set! sst 'w44-cg9-caster-tags ht-tags)
    (set-canary-world-minerals! w 800)
    (set-canary-world-gas! w 450)
    (hash-set! sst 'w44-watch-cg9-casters #t)))

(define (script-w44-scen27-tc! w sst frame sec)
  (when (fire-once? sst 'w44-tc-abort-2rax-reaper sec 20.0)
    ;; Purge any partial proxy foundations before abort check so grounded-rax-cnt = 1 (with East pad blocked & 0 Factories!)
    (for ([b (in-list (canary-world-buildings w))]
          #:when (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                      (not (memq (canary-bldg-type b) '(command-center orbital-command refinery)))))
      (set-canary-bldg-hp! b 0.0))
    (spawn-bldg! w 1 'supply-depot-lowered 28.0 28.0 #:ready? #t)
    (define rx0 (spawn-bldg! w 1 'barracks 34.5 35.5 #:ready? #t))
    ;; Block East (+2.5, -0.5) addon pad at (37.0, 35.0)
    (spawn-bldg! w 1 'supply-depot-lowered 37.0 35.0 #:ready? #t)
    (hash-set! sst 'w44-last-grounded-rax-tag (canary-bldg-tag rx0))
    ;; Reveal rushing enemy Marauders near Natural so tvt-proxy-2rax-reaper aborts to defend-rush on the very next step
    (define rush-tags
      (for/list ([i (in-range 4)])
        (define emr (spawn-unit! w 2 'marauder (+ 52.0 (* 0.45 i)) 35.0 #:order-ab 18))
        (set-canary-unit-max-hp! emr 600.0) (set-canary-unit-hp! emr 600.0)
        (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag emr) (+ frame 600))
        (canary-unit-tag emr)))
    (hash-set! sst 'w44-tc-rush-tags rush-tags)
    (set-canary-world-minerals! w 220)
    (set-canary-world-gas! w 60)
    (hash-set! sst 'w44-watch-tc-abort-sync #t)
    (hash-set! sst 'w44-watch-last-grounded-rax #t))
  (when (and (hash-ref sst 'w44-watch-last-grounded-rax #f) (< sec 43.0))
    ;; Keep 0 ready Factories & 1 grounded Barracks while [(addon) runs every step
    (set-canary-world-minerals! w 120)
    (set-canary-world-gas! w 55))
  (when (fire-once? sst 'w44-tc-spawn-2-flying-rax sec 44.0)
    (hash-set! sst 'w44-watch-last-grounded-rax #f)
    (for ([eu (in-list (canary-world-units w))]
          #:when (memv (canary-unit-tag eu) (hash-ref sst 'w44-tc-rush-tags '())))
      (set-canary-unit-hp! eu 0.0))
    (define fr1 (spawn-bldg! w 1 'barracks-flying 35.5 29.5 #:ready? #t))
    (define fr2 (spawn-bldg! w 1 'barracks-flying 38.5 29.5 #:ready? #t))
    (set-canary-bldg-flying?! fr1 #t)
    (set-canary-bldg-flying?! fr2 #t)
    (hash-set! sst 'w44-flying-rax-tags (list (canary-bldg-tag fr1) (canary-bldg-tag fr2)))
    (hash-set! sst 'w44-watch-flying-rax-dedup #t)))

(define (script-w44-scen28! w sst frame sec)
  (case (canary-world-subrun-id w)
    [(zerg_cliff_broodlord_viper_convoy_pylon_leash_and_splash_headroom)
     (script-w44-scen28-zerg! w sst frame sec)]
    [(protoss_24x18_caster_coframe_preimpact_gs_and_2immortal_reinforce)
     (script-w44-scen28-protoss! w sst frame sec)]
    [else (void)]))

(define (script-w44-scen28-zerg! w sst frame sec)
  (when (fire-once? sst 'w44-s28-zerg-init sec 14.0)
    (for ([b (in-list (canary-world-buildings w))]
          #:when (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                      (memq (canary-bldg-type b) '(hatchery lair hive))
                      (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) 32.5 32.5) 8.0)))
      (set-canary-bldg-type! b 'hive)
      (set-canary-bldg-max-hp! b 2500.0) (set-canary-bldg-hp! b 2500.0))
    (for ([pt (in-list (take (cdr PLAYER-BASE-SITES) 3))])
      (spawn-bldg! w 1 'hatchery (car pt) (cdr pt) #:ready? #t))
    (define exts
      (for/list ([g (in-list (filter (lambda (r) (and (eq? (canary-resource-kind r) 'geyser) (<= (canary-resource-base-idx r) 1)))
                                     (canary-world-resources w)))])
        (spawn-bldg! w 1 'extractor (canary-resource-x g) (canary-resource-y g) #:ready? #t)))
    (for ([ts (in-list '((spawning-pool 28.0 34.0) (roach-warren 28.0 30.0)
                         (hydralisk-den 30.5 28.0) (lurker-den 33.5 28.0)
                         (infestation-pit 36.5 28.0) (greater-spire 36.5 31.5)
                         (ultralisk-cavern 36.5 35.0) (evolution-chamber 25.5 32.0)))])
      (spawn-bldg! w 1 (first ts) (second ts) (third ts) #:ready? #t))
    (refresh-creep-grid! w)
    (for ([_ (in-range 25)]) (spawn-unit! w 1 'overlord 30.0 30.0))
    (define cur-d (count (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0) (eq? (canary-unit-type u) 'drone)))
                         (canary-world-units w)))
    (for ([i (in-range (max 0 (- 62 cur-d)))])
      (define ex0 (and (< i 12) (pair? exts) (list-ref exts (modulo i (length exts)))))
      (spawn-unit! w 1 'drone
                   (if ex0 (+ (canary-bldg-x ex0) 0.5) 55.5)
                   (if ex0 (+ (canary-bldg-y ex0) 0.5) 33.5)
                   #:order-ab (if ex0 3666 0)
                   #:order-tgt (if ex0 (canary-bldg-tag ex0) 0)))
    (for ([k (in-range 10)])
      (spawn-unit! w 1 'larva (+ 31.0 (* 0.35 k)) 29.5))
    (define mstz (rt-macro-engine-state (canary-world-runtime w)))
    (when (macro-engine-state? mstz) (set-macro-engine-state-bo-handoff-active?! mstz #t))
    (script-w44-scen28-zerg-army! w sst frame))
  (when (and (hash-ref sst 'w44-watch-splash-headroom #f) (< sec 48.0))
    (set-canary-world-minerals! w (max 1450 (canary-world-minerals w)))
    (set-canary-world-gas! w 20)))

(define (script-w44-scen28-zerg-army! w sst frame)
  (script-w40-clear-combat-units! w)
  (for ([i (in-range 4)]) (spawn-unit! w 1 'queen (+ 33.0 (* 0.4 i)) 33.5))
  (for ([i (in-range 18)])
    (spawn-unit! w 1 'roach (+ 74.0 (* 0.35 (modulo i 6))) (+ 74.0 (* 0.35 (quotient i 6)))))
  (for ([i (in-range 14)])
    (spawn-unit! w 1 'hydralisk (+ 73.0 (* 0.35 (modulo i 7))) (+ 73.0 (* 0.35 (quotient i 7)))))
  (for ([i (in-range 4)])
    (spawn-unit! w 1 'lurker (+ 73.5 (* 0.5 i)) 72.5))
  (for ([i (in-range 32)])
    (spawn-unit! w 1 'zergling (+ 71.0 (* 0.28 (modulo i 8))) (+ 71.0 (* 0.28 (quotient i 8)))))
  (for ([i (in-range 4)])
    (spawn-unit! w 1 'brood-lord (+ 88.0 (* 0.7 i)) 88.0))
  (for ([i (in-range 2)])
    (define vp (spawn-unit! w 1 'viper (+ 87.5 (* 0.7 i)) 87.5))
    (set-canary-unit-energy! vp 125.0))
  ;; Unarmed enemy Pylon 8.5t ahead of cliff-flyers MUST NOT release the convoy leash!
  (define epy (spawn-bldg! w 2 'pylon 94.0 94.0 #:ready? #t))
  (set-canary-bldg-ever-seen-by-ally?! epy #t)
  ;; Heavy Protoss Archon + HighTemplar splash army at Enemy Natural (> 65t away)
  (for ([i (in-range 6)])
    (define ea (spawn-unit! w 2 'archon (+ 142.0 (* 0.6 i)) 164.0 #:order-ab 18))
    (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag ea) (+ frame 3000)))
  (for ([i (in-range 4)])
    (define eht (spawn-unit! w 2 'high-templar (+ 142.5 (* 0.6 i)) 165.5 #:order-ab 18))
    (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag eht) (+ frame 3000)))
  (for ([i (in-range 4)])
    (define est (spawn-unit! w 2 'stalker (+ 141.5 (* 0.5 i)) 162.5 #:order-ab 18))
    (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag est) (+ frame 3000)))
  (set-canary-world-minerals! w 1650)
  (set-canary-world-gas! w 20)
  (hash-set! sst 'w44-cliff-min-flyer-ground-sep 999.0)
  (hash-set! sst 'w44-watch-cliff-convoy #t)
  (hash-set! sst 'w44-watch-splash-headroom #t))

(define (script-w44-scen28-protoss! w sst frame sec)
  (when (fire-once? sst 'w44-s28-protoss-init sec 14.0)
    (for ([k (in-range 10)]) (spawn-bldg! w 1 'pylon (+ 19.5 (* 2.2 k)) 21.5 #:ready? #t))
    (spawn-bldg! w 1 'pylon 35.0 35.0 #:ready? #t)
    (for ([ts (in-list '((gateway 34.5 31.5) (cybernetics-core 34.5 28.5)
                         (twilight-council 37.5 28.5) (templar-archives 37.5 31.5)
                         (robotics-facility 29.0 31.5)))])
      (spawn-bldg! w 1 (first ts) (second ts) (third ts) #:ready? #t))
    (set-canary-world-researched-upgrades! w '(warp-gate-research psionic-storm))
    (define mstp (rt-macro-engine-state (canary-world-runtime w)))
    (when (macro-engine-state? mstp) (set-macro-engine-state-bo-handoff-active?! mstp #t))
    (script-w40-clear-combat-units! w)
    (define vg-tags
      (append
       (for/list ([i (in-range 8)])
         (define st (spawn-unit! w 1 'stalker (+ 95.3 (* 0.35 (modulo i 4))) (+ 99.8 (* 0.25 (quotient i 4)))))
         (set-canary-unit-max-hp! st 500.0) (set-canary-unit-hp! st 500.0)
         (canary-unit-tag st))
       (for/list ([i (in-range 4)])
         (define zl (spawn-unit! w 1 'zealot (+ 95.5 (* 0.35 i)) 100.2))
         (set-canary-unit-max-hp! zl 500.0) (set-canary-unit-hp! zl 500.0)
         (canary-unit-tag zl))))
    (define sn (spawn-unit! w 1 'sentry 96.0 97.5))
    (set-canary-unit-energy! sn 95.0)
    (set-canary-unit-max-hp! sn 400.0) (set-canary-unit-hp! sn 400.0)
    (define ht-tags
      (for/list ([dx (in-list '(-0.3 0.3))])
        (define ht (spawn-unit! w 1 'high-templar (+ 96.0 dx) 88.8))
        (set-canary-unit-energy! ht 120.0)
        (canary-unit-tag ht)))
    (define em-tags
      (for/list ([i (in-range 6)])
        (define em (spawn-unit! w 2 'marine (+ 95.4 (* 0.25 i)) 108.5 #:order-ab 18))
        (set-canary-unit-max-hp! em 900.0) (set-canary-unit-hp! em 900.0)
        (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag em) (+ frame 2400))
        (canary-unit-tag em)))
    (define imm-tags
      (for/list ([dx (in-list '(0.0 0.7))])
        (canary-unit-tag (spawn-unit! w 1 'immortal (+ 56.5 dx) 34.5))))
    (hash-set! sst 'w44-coframe-vg-tags vg-tags)
    (hash-set! sst 'w44-coframe-ht-tags ht-tags)
    (hash-set! sst 'w44-preimpact-marine-tags em-tags)
    (hash-set! sst 'w44-reinforce-imm-tags imm-tags)
    (set-canary-world-minerals! w 35)
    (set-canary-world-gas! w 15)
    (hash-set! sst 'w44-watch-coframe-24x18 #t)
    (hash-set! sst 'w44-watch-preimpact-gs #t)
    (hash-set! sst 'w44-watch-2immortal-reinforce #t))
  (script-w44-scen28-protoss-hold! w sst sec))

(define (script-w44-scen28-protoss-hold! w sst sec)
  (when (>= sec 14.0)
    (set-canary-world-minerals! w 35)
    (set-canary-world-gas! w 15))
  (when (and (hash-ref sst 'w44-watch-coframe-24x18 #f) (< sec 28.0))
    (for ([vt (in-list (hash-ref sst 'w44-coframe-vg-tags '()))])
      (define vu (findf (lambda (u) (= (canary-unit-tag u) vt)) (canary-world-units w)))
      (when (and vu (> (canary-unit-hp vu) 0.0) (> (canary-unit-y vu) 100.2))
        (set-canary-unit-y! vu 100.0)))
    (for ([ht (in-list (hash-ref sst 'w44-coframe-ht-tags '()))] [dx (in-list '(-0.3 0.3))])
      (define hu (findf (lambda (u) (= (canary-unit-tag u) ht)) (canary-world-units w)))
      (when (and hu (> (canary-unit-hp hu) 0.0))
        (set-canary-unit-x! hu (+ 96.0 dx))
        (set-canary-unit-y! hu 88.8)))
    (for ([mt (in-list (hash-ref sst 'w44-preimpact-marine-tags '()))] [i (in-naturals)])
      (define mu (findf (lambda (u) (= (canary-unit-tag u) mt)) (canary-world-units w)))
      (when (and mu (> (canary-unit-hp mu) 0.0))
        (set-canary-unit-x! mu (+ 95.4 (* 0.25 i)))
        (set-canary-unit-y! mu 108.5)
        (set-canary-unit-hp! mu 900.0)))))

(define (script-w45-scen29! w sst frame sec)
  (case (canary-world-subrun-id w)
    [(zerg_w45_prepool_10pct_kite_egg_hotkey_cg6_cg7_cg9_and_181)
     (script-w45-scen29-zerg! w sst frame sec)]
    [(terran_w45_offscreen_siege_388_mine_2095_and_urgent_retreat)
     (script-w45-scen29-terran! w sst frame sec)]
    [(protoss_w45_offscreen_cg6_sentry_gs76)
     (script-w45-scen29-protoss! w sst frame sec)]
    [else (void)]))

(define (script-w45-scen29-zerg! w sst frame sec)
  ;; Window A (10s..28s): newly started 10%-HP SpawningPool (#5184772) keeps pre-Pool Drone kite active
  (when (fire-once? sst 'w45-s29-zerg-prepool sec 10.0)
    (define sp (spawn-bldg! w 1 'spawning-pool 29.0 34.5 #:ready? #f #:build-frames 1456))
    (set-canary-bldg-build-progress! sp 0.10)
    (set-canary-bldg-hp! sp 100.0)
    (hash-set! sst 'w45-s29-pool-tag (canary-bldg-tag sp))
    (for ([i (in-range 10)])
      (define pr (spawn-unit! w 2 'probe (+ 35.2 (* 0.3 (modulo i 5))) (+ 32.5 (* 0.3 (quotient i 5)))
                              #:order-ab 23 #:order-tx 31.5 #:order-ty 32.5))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag pr) (+ frame 700)))
    (hash-set! sst 'w45-watch-prepool-kite #t))
  ;; Window B (30s..66s): CG 4 Larva egg-hotkey (CG 1 / CG 6), CG 6 Casters, CG 7 Overseer (181), CG 9 queued Recon
  (when (fire-once? sst 'w45-s29-zerg-cg sec 30.0)
    (hash-set! sst 'w45-watch-prepool-kite #f)
    (script-w40-clear-combat-units! w)
    (for ([b (in-list (canary-world-buildings w))] #:when (= (canary-bldg-owner b) 1))
      (when (eq? (canary-bldg-type b) 'spawning-pool)
        (set-canary-bldg-build-progress! b 1.0) (set-canary-bldg-hp! b 1000.0))
      (when (and (memq (canary-bldg-type b) '(hatchery lair hive))
                 (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) 32.5 32.5) 8.0))
        (set-canary-bldg-type! b 'hive) (set-canary-bldg-max-hp! b 2500.0) (set-canary-bldg-hp! b 2500.0)))
    (spawn-bldg! w 1 'hatchery 56.5 34.5 #:ready? #t)
    (for ([ts (in-list '((roach-warren 28.0 30.0) (hydralisk-den 30.5 28.0) (infestation-pit 34.5 28.0)))])
      (spawn-bldg! w 1 (first ts) (second ts) (third ts) #:ready? #t))
    (for ([_ (in-range 14)]) (spawn-unit! w 1 'overlord 30.0 30.0))
    (for ([k (in-range 8)]) (spawn-unit! w 1 'larva (+ 31.0 (* 0.35 k)) 29.5))
    (define mst (rt-macro-engine-state (canary-world-runtime w)))
    (when (macro-engine-state? mst) (set-macro-engine-state-bo-handoff-active?! mst #t))
    (for ([i (in-range 10)])
      (define rc (spawn-unit! w 1 'roach (+ 94.0 (* 0.35 (modulo i 5))) (+ 94.0 (* 0.35 (quotient i 5)))))
      (set-canary-unit-max-hp! rc 450.0) (set-canary-unit-hp! rc 450.0))
    (define vp (spawn-unit! w 1 'viper 90.0 90.0))
    (set-canary-unit-energy! vp 120.0)
    (define inf (spawn-unit! w 1 'infestor 90.8 90.0))
    (set-canary-unit-energy! inf 110.0)
    (define ov (spawn-unit! w 1 'overseer 91.5 91.5))
    (set-canary-unit-energy! ov 95.0)
    (define zl-rc (spawn-unit! w 1 'zergling 66.0 66.0))
    (for ([i (in-range 5)])
      (define est (spawn-unit! w 2 'stalker (+ 102.0 (* 0.4 i)) 102.0 #:order-ab 18))
      (set-canary-unit-max-hp! est 900.0) (set-canary-unit-hp! est 900.0)
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag est) (+ frame 2000)))
    (set-canary-world-minerals! w 1400) (set-canary-world-gas! w 700)
    (hash-set! sst 'w44-cg9-caster-tags (list (canary-unit-tag vp) (canary-unit-tag inf)))
    (hash-set! sst 'w44-watch-cg9-casters #t)
    (hash-set! sst 'w45-cg7-detector-tags (list (canary-unit-tag ov)))
    (hash-set! sst 'w45-cg9-recon-tags (list (canary-unit-tag zl-rc)))
    (hash-set! sst 'w45-watch-cg9-queue #t))
  ;; At 50s: clear front Stalkers so camera glances Main/recon & binds CG 9 Zergling + queues multi-pad waypoints
  (when (fire-once? sst 'w45-s29-zerg-recon-glance sec 50.0)
    (for ([eu (in-list (canary-world-units w))] #:when (= (canary-unit-owner eu) 2))
      (set-canary-unit-hp! eu 0.0)))
  (when (and (>= sec 32.0) (< sec 64.0))
    (set-canary-world-minerals! w (max 900 (canary-world-minerals w)))
    (set-canary-world-gas! w (max 500 (canary-world-gas w)))))

(define (script-w45-scen29-terran! w sst frame sec)
  ;; Window A (10s..32s): bind CG 7 Tank + CG 1 WidowMine, then pull cam to Main & verify off-screen 388 + 2095
  (when (fire-once? sst 'w45-s29-terran-init sec 10.0)
    (for ([k (in-range 10)]) (spawn-bldg! w 1 'supply-depot-lowered (+ 19.5 (* 2.2 k)) 21.5 #:ready? #t))
    (for ([ts (in-list '((barracks 36.0 30.0) (factory 36.0 26.0) (starport 39.5 26.0) (armory 39.5 30.0)))])
      (spawn-bldg! w 1 (first ts) (second ts) (third ts) #:ready? #t))
    (define mst (rt-macro-engine-state (canary-world-runtime w)))
    (when (macro-engine-state? mst) (set-macro-engine-state-bo-handoff-active?! mst #t))
    (script-w40-clear-combat-units! w)
    (define army-tags
      (append
       (for/list ([i (in-range 10)])
         (define m (spawn-unit! w 1 'marine (+ 106.0 (* 0.35 (modulo i 5))) (+ 106.0 (* 0.35 (quotient i 5)))))
         (set-canary-unit-max-hp! m 320.0) (set-canary-unit-hp! m 320.0)
         (canary-unit-tag m))
       (for/list ([i (in-range 2)])
         (define wm (spawn-unit! w 1 'widow-mine (+ 105.0 (* 0.8 i)) 105.0))
         (canary-unit-tag wm))
       (for/list ([i (in-range 2)])
         (define tk (spawn-unit! w 1 'siege-tank (+ 104.0 (* 0.9 i)) 104.0))
         (canary-unit-tag tk))))
    (hash-set! sst 'w45-retreat-army-tags army-tags)
    ;; Initial lone enemy Roach at (119,119) triggers first combat glance to bind CG 1 / CG 7 before off-screen test
    (define e0 (spawn-unit! w 2 'roach 119.0 119.0 #:order-ab 18))
    (set-canary-unit-max-hp! e0 180.0) (set-canary-unit-hp! e0 180.0)
    (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag e0) (+ frame 220))
    (set-canary-world-minerals! w 200) (set-canary-world-gas! w 100))
  ;; At 20s: harass at Main holds camera at (32.5, 32.5) while enemy Roaches close into 9t of off-screen CG 7 Tanks + CG 1 Mines
  (when (fire-once? sst 'w45-s29-terran-offscreen-siege sec 20.0)
    (for ([u (in-list (canary-world-units w))]
          #:when (and (= (canary-unit-owner u) 1) (eq? (canary-unit-type u) 'siege-tank-sieged)))
      (set-canary-unit-type! u 'siege-tank))
    (for ([u (in-list (canary-world-units w))]
          #:when (and (= (canary-unit-owner u) 1) (eq? (canary-unit-type u) 'widow-mine-burrowed)))
      (set-canary-unit-type! u 'widow-mine))
    (for ([i (in-range 2)])
      (define er (spawn-unit! w 2 'zergling (+ 34.5 (* 0.4 i)) 34.5 #:order-ab 23 #:order-tx 31.5 #:order-ty 32.5))
      (set-canary-unit-max-hp! er 400.0) (set-canary-unit-hp! er 400.0)
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag er) (+ frame 700)))
    (for ([i (in-range 5)])
      (define ro (spawn-unit! w 2 'roach (+ 112.5 (* 0.4 i)) 112.5 #:order-ab 18))
      (set-canary-unit-max-hp! ro 900.0) (set-canary-unit-hp! ro 900.0)
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag ro) (+ frame 420))))
  ;; Window B (36s..54s): off-screen main-army overwhelmed -> switches to 'retreat -> urgent-retreat MOVE <= 16f
  (when (fire-once? sst 'w45-s29-terran-urgent-retreat sec 36.0)
    (for ([i (in-range 2)])
      (define er (spawn-unit! w 2 'zergling (+ 34.5 (* 0.4 i)) 34.5 #:order-ab 23 #:order-tx 31.5 #:order-ty 32.5))
      (set-canary-unit-max-hp! er 500.0) (set-canary-unit-hp! er 500.0)
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag er) (+ frame 600)))
    (for ([i (in-range 14)])
      (define ul (spawn-unit! w 2 'ultralisk (+ 111.0 (* 0.5 (modulo i 7))) (+ 111.0 (* 0.5 (quotient i 7)))
                              #:order-ab 23 #:order-tx 106.0 #:order-ty 106.0))
      (set-canary-unit-max-hp! ul 1500.0) (set-canary-unit-hp! ul 1500.0)
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag ul) (+ frame 600)))
    (hash-set! sst 'w45-watch-urgent-retreat #t)))

(define (script-w45-scen29-protoss! w sst frame sec)
  (when (fire-once? sst 'w45-s29-protoss-init sec 10.0)
    (for ([k (in-range 8)]) (spawn-bldg! w 1 'pylon (+ 19.5 (* 2.2 k)) 21.5 #:ready? #t))
    (for ([ts (in-list '((gateway 34.5 31.5) (cybernetics-core 34.5 28.5) (twilight-council 37.5 28.5)))])
      (spawn-bldg! w 1 (first ts) (second ts) (third ts) #:ready? #t))
    (define mst (rt-macro-engine-state (canary-world-runtime w)))
    (when (macro-engine-state? mst) (set-macro-engine-state-bo-handoff-active?! mst #t))
    (script-w40-clear-combat-units! w)
    (for ([i (in-range 8)])
      (define st (spawn-unit! w 1 'stalker (+ 98.0 (* 0.35 (modulo i 4))) (+ 98.0 (* 0.35 (quotient i 4)))))
      (set-canary-unit-max-hp! st 450.0) (set-canary-unit-hp! st 450.0))
    (define sn1 (spawn-unit! w 1 'sentry 97.5 97.5))
    (set-canary-unit-energy! sn1 95.0)
    (define sn2 (spawn-unit! w 1 'sentry 98.5 97.5))
    (set-canary-unit-energy! sn2 95.0)
    (define ht1 (spawn-unit! w 1 'high-templar 97.0 96.5))
    (set-canary-unit-energy! ht1 110.0)
    (hash-set! sst 'w44-cg9-caster-tags (list (canary-unit-tag ht1) (canary-unit-tag sn1) (canary-unit-tag sn2)))
    (hash-set! sst 'w44-watch-cg9-casters #t))
  ;; At 24s: Main harass pulls camera to (32.5, 32.5); at 26s enemy Marines enter 10t of off-screen CG 6 Sentry
  (when (fire-once? sst 'w45-s29-protoss-cam-home sec 22.0)
    (for ([i (in-range 3)])
      (define rp (spawn-unit! w 2 'reaper (+ 34.5 (* 0.4 i)) 34.5 #:order-ab 23 #:order-tx 31.5 #:order-ty 32.5))
      (set-canary-unit-max-hp! rp 500.0) (set-canary-unit-hp! rp 500.0)
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag rp) (+ frame 700))))
  (when (fire-once? sst 'w45-s29-protoss-offscreen-gs sec 26.0)
    (for ([i (in-range 8)])
      (define em (spawn-unit! w 2 'marine (+ 97.5 (* 0.3 i)) 106.5 #:order-ab 18))
      (set-canary-unit-max-hp! em 700.0) (set-canary-unit-hp! em 700.0)
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag em) (+ frame 600)))))

(define (script-w45-scen30! w sst frame sec)
  (case (canary-world-subrun-id w)
    [(terran_w45_convoy_median_owm_bc_tl_swap_snipe_and_supply_cycle)
     (script-w45-scen30-terran! w sst frame sec)]
    [(zerg_w45_halluc_phoenix_no_stargate_and_ravager_bile_volleys)
     (script-w45-scen30-zerg! w sst frame sec)]
    [(protoss_w45_6plus_2wing_6_5t_precontact_concave)
     (script-w45-scen30-protoss! w sst frame sec)]
    [else (void)]))

(define (script-w45-scen30-terran! w sst frame sec)
  (when (fire-once? sst 'w45-s30-terran-init sec 10.0)
    (for ([pt (in-list (take (cdr PLAYER-BASE-SITES) 3))])
      (spawn-bldg! w 1 'orbital-command (car pt) (cdr pt) #:ready? #t))
    (for ([k (in-range 20)]) (spawn-bldg! w 1 'supply-depot-lowered (+ 18.5 (* 1.6 k)) 19.5 #:ready? #t))
    (for ([ts (in-list '((barracks 36.0 30.0) (ghost-academy 39.5 30.0) (armory 42.5 30.0) (fusion-core 32.0 24.0)))])
      (spawn-bldg! w 1 (first ts) (second ts) (third ts) #:ready? #t))
    (define fac (spawn-bldg! w 1 'factory 35.5 24.0 #:ready? #t))
    (define ftl (spawn-bldg! w 1 'factory-techlab 38.0 23.5 #:ready? #t))
    (set-canary-bldg-addon-tag! fac (canary-bldg-tag ftl))
    (set-canary-bldg-addon-kind! fac 'techlab)
    (define sp1 (spawn-bldg! w 1 'starport 41.5 24.0 #:ready? #t))
    (define stl (spawn-bldg! w 1 'starport-techlab 44.0 23.5 #:ready? #t))
    (set-canary-bldg-addon-tag! sp1 (canary-bldg-tag stl))
    (set-canary-bldg-addon-kind! sp1 'techlab)
    (spawn-bldg! w 1 'starport 47.5 24.0 #:ready? #t)
    (define mst (rt-macro-engine-state (canary-world-runtime w)))
    (when (macro-engine-state? mst)
      (set-macro-engine-state-bo-handoff-active?! mst #t)
      (set-macro-engine-state-cap-air-latched?! mst #t))
    (script-w40-clear-combat-units! w)
    ;; 2 wedged home Tanks/Thors (#5183677) + 16 mobile front units + 2 Ghosts (Snipe > EMP vs 0-shield heavy bio)
    (spawn-unit! w 1 'siege-tank 36.0 36.0)
    (spawn-unit! w 1 'thor 36.8 36.0)
    (for ([i (in-range 12)])
      (define m (spawn-unit! w 1 'marine (+ 96.0 (* 0.35 (modulo i 6))) (+ 96.0 (* 0.35 (quotient i 6)))))
      (set-canary-unit-max-hp! m 320.0) (set-canary-unit-hp! m 320.0))
    (for ([i (in-range 4)]) (spawn-unit! w 1 'siege-tank (+ 95.0 (* 0.7 i)) 94.5))
    (for ([i (in-range 2)])
      (define gh (spawn-unit! w 1 'ghost (+ 97.5 (* 0.6 i)) 97.5))
      (set-canary-unit-energy! gh 120.0))
    ;; 0-shield heavy bio targets for Ghost Snipe (2714) over EMP (1628) + air enemies for BC demand
    (for ([i (in-range 2)])
      (define vp (spawn-unit! w 2 'viper (+ 105.0 (* 0.8 i)) 97.5 #:order-ab 18))
      (set-canary-unit-energy! vp 150.0) (set-canary-unit-max-hp! vp 400.0) (set-canary-unit-hp! vp 400.0)
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag vp) (+ frame 900)))
    (for ([i (in-range 2)])
      (define bl (spawn-unit! w 2 'brood-lord (+ 142.0 (* 0.9 i)) 164.0 #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag bl) (+ frame 2400)))
    (set-canary-world-minerals! w 1400) (set-canary-world-gas! w 900)
    (hash-set! sst 'w45-watch-bc-tl-swap #t)
    (hash-set! sst 'w45-watch-convoy-median #t))
  ;; Window B (42s..78s): mined-out Main + >=160 supply worker cycle + OWM causal cleared-pad invariant
  (when (fire-once? sst 'w45-s30-terran-endgame sec 42.0)
    (for ([r (in-list (canary-world-resources w))]
          #:when (and (eq? (canary-resource-kind r) 'mineral) (= (canary-resource-base-idx r) 0)))
      (set-canary-resource-contents! r 0.0))
    (define cur-scvs (count (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0) (eq? (canary-unit-type u) 'scv)))
                            (canary-world-units w)))
    (for ([i (in-range (max 0 (- 72 cur-scvs)))])
      (define pt (list-ref (take PLAYER-BASE-SITES 4) (modulo i 4)))
      (spawn-unit! w 1 'scv (+ (car pt) 1.2) (+ (cdr pt) 1.2)))
    (for ([i (in-range 26)])
      (spawn-unit! w 1 'marauder (+ 98.0 (* 0.35 (modulo i 7))) (+ 98.0 (* 0.35 (quotient i 7)))))
    (hash-set! sst 'w45-s30-pre-cycle-workers 72)
    (hash-set! sst 'w45-watch-owm-causal-pads #t)))

(define (script-w45-scen30-zerg! w sst frame sec)
  ;; Window A (10s..26s): 2 enemy Sentry-Hallucinated Phoenixes (#5184775) MUST NOT latch stargate:1
  (when (fire-once? sst 'w45-s30-zerg-halluc sec 10.0)
    (define hht (hash-ref! sst 'hallucinated-unit-expire-ht (lambda () (make-hasheqv))))
    (define esen (spawn-unit! w 2 'sentry 72.0 72.0 #:order-ab 18))
    (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag esen) (+ frame 600))
    (for ([i (in-range 2)])
      (define hp (spawn-unit! w 2 'phoenix (+ 34.0 (* 1.2 i)) 34.0 #:order-ab 16 #:order-tx 32.5 #:order-ty 32.5))
      (hash-set! hht (canary-unit-tag hp) (+ frame 600))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag hp) (+ frame 600)))
    (hash-set! sst 'w45-watch-halluc-stargate #t))
  ;; Window B (28s..50s): 4 Ravagers + 8 Roaches fire cooldown-driven Corrosive Bile (2338) volleys
  (when (fire-once? sst 'w45-s30-zerg-bile sec 28.0)
    (script-w40-clear-combat-units! w)
    (for ([ts (in-list '((spawning-pool 28.0 34.0) (roach-warren 28.0 30.0)))])
      (spawn-bldg! w 1 (first ts) (second ts) (third ts) #:ready? #t))
    (for ([_ (in-range 10)]) (spawn-unit! w 1 'overlord 30.0 30.0))
    (define mst (rt-macro-engine-state (canary-world-runtime w)))
    (when (macro-engine-state? mst) (set-macro-engine-state-bo-handoff-active?! mst #t))
    (for ([i (in-range 4)])
      (define rv (spawn-unit! w 1 'ravager (+ 91.0 (* 0.5 i)) 91.5))
      (set-canary-unit-max-hp! rv 400.0) (set-canary-unit-hp! rv 400.0))
    (for ([i (in-range 8)])
      (define rc (spawn-unit! w 1 'roach (+ 90.0 (* 0.4 (modulo i 4))) (+ 90.0 (* 0.4 (quotient i 4)))))
      (set-canary-unit-max-hp! rc 400.0) (set-canary-unit-hp! rc 400.0))
    (spawn-bldg! w 2 'shield-battery 99.0 92.0 #:ready? #t)
    (for ([i (in-range 6)])
      (define est (spawn-unit! w 2 'stalker (+ 98.5 (* 0.35 (modulo i 3))) (+ 91.5 (* 0.35 (quotient i 3))) #:order-ab 18))
      (set-canary-unit-max-hp! est 900.0) (set-canary-unit-hp! est 900.0)
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag est) (+ frame 900)))))

(define (script-w45-scen30-protoss! w sst frame sec)
  (when (fire-once? sst 'w45-s30-protoss-concave sec 10.0)
    (for ([k (in-range 10)]) (spawn-bldg! w 1 'pylon (+ 19.5 (* 2.2 k)) 21.5 #:ready? #t))
    (for ([ts (in-list '((gateway 34.5 31.5) (cybernetics-core 34.5 28.5) (robotics-facility 37.5 31.5)))])
      (spawn-bldg! w 1 (first ts) (second ts) (third ts) #:ready? #t))
    (define mst (rt-macro-engine-state (canary-world-runtime w)))
    (when (macro-engine-state? mst) (set-macro-engine-state-bo-handoff-active?! mst #t))
    (script-w40-clear-combat-units! w)
    (for ([i (in-range 8)])
      (define st (spawn-unit! w 1 'stalker (+ 93.5 (* 0.35 (modulo i 4))) (+ 93.5 (* 0.35 (quotient i 4)))))
      (set-canary-unit-max-hp! st 450.0) (set-canary-unit-hp! st 450.0))
    (for ([i (in-range 10)])
      (define em (spawn-unit! w 2 'marine (+ 105.5 (* 0.35 (modulo i 5))) (+ 105.5 (* 0.35 (quotient i 5))) #:order-ab 18))
      (set-canary-unit-max-hp! em 900.0) (set-canary-unit-hp! em 900.0)
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag em) (+ frame 1200)))
    (for ([i (in-range 4)])
      (define mr (spawn-unit! w 2 'marauder (+ 106.5 (* 0.45 i)) 106.5 #:order-ab 18))
      (set-canary-unit-max-hp! mr 900.0) (set-canary-unit-hp! mr 900.0)
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag mr) (+ frame 1200)))
    (hash-set! sst 'w45-watch-concave #t)))

(define (script-w46-scen31! w sst frame sec)
  (case (canary-world-subrun-id w)
    [(zerg_w46_prepool_0miner_open_kite_pass0d_recon_disjoint_convoy_and_rally211)
     (script-w46-scen31-zerg! w sst frame sec)]
    [else (void)]))

(define (script-w46-scen31-zerg! w sst frame sec)
  ;; Window A (10s..28s): W46-OPEN-3 (#5184802) 12-Probe rush with Pool down & >=100M -> 0 stationary miners + open-side kite
  (when (fire-once? sst 'w46-s31-zerg-prepool sec 10.0)
    (define sp (spawn-bldg! w 1 'spawning-pool 29.0 35.0 #:ready? #f #:build-frames 1456))
    (set-canary-bldg-build-progress! sp 0.12)
    (set-canary-bldg-hp! sp 120.0)
    (set-canary-world-minerals! w 125)
    (for ([i (in-range 12)])
      (define pr (spawn-unit! w 2 'probe (+ 28.0 (* 0.35 (modulo i 4))) (+ 31.6 (* 0.35 (quotient i 4)))
                              #:order-ab 23 #:order-tx 29.5 #:order-ty 32.5))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag pr) (+ frame 600)))
    (hash-set! sst 'w46-prepool-min-stationary-miners 99)
    (hash-set! sst 'w46-watch-prepool-0miner-kite #t))
  ;; Window B (30s..64s): W46-OPEN-1 (#5184806) on-screen recon-scout Overseer >=50e + O1 speed-tier home-defense convoy + 211 rally
  (when (fire-once? sst 'w46-s31-zerg-convoy-disjoint sec 30.0)
    (hash-set! sst 'w46-watch-prepool-0miner-kite #f)
    (script-w40-clear-combat-units! w)
    (for ([b (in-list (canary-world-buildings w))] #:when (= (canary-bldg-owner b) 1))
      (when (eq? (canary-bldg-type b) 'spawning-pool)
        (set-canary-bldg-build-progress! b 1.0) (set-canary-bldg-hp! b 1000.0))
      (when (and (memq (canary-bldg-type b) '(hatchery lair hive))
                 (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) 32.5 32.5) 8.0))
        (set-canary-bldg-type! b 'lair) (set-canary-bldg-max-hp! b 2000.0) (set-canary-bldg-hp! b 2000.0)))
    (spawn-bldg! w 1 'hatchery 56.5 34.5 #:ready? #t)
    (for ([ts (in-list '((roach-warren 28.0 30.0) (baneling-nest 28.0 27.0) (hydralisk-den 31.0 27.0)))])
      (spawn-bldg! w 1 (first ts) (second ts) (third ts) #:ready? #t))
    (for ([_ (in-range 14)]) (spawn-unit! w 1 'overlord 30.0 30.0))
    (define mst (rt-macro-engine-state (canary-world-runtime w)))
    (when (macro-engine-state? mst) (set-macro-engine-state-bo-handoff-active?! mst #t))
    ;; Two Overseers with >=50e: Overseer #2 enters 'recon-scout right near active viewport so Pass 1+1b+0d disjointness is stress-tested
    (define ov1 (spawn-unit! w 1 'overseer 43.0 37.0))
    (set-canary-unit-energy! ov1 95.0)
    (define ov2 (spawn-unit! w 1 'overseer 54.0 43.0))
    (set-canary-unit-energy! ov2 95.0)
    ;; Slower ranged core (>=30% supply) at (42,37) + fast Ling/Bane vanguard >9.0t ahead at (55,44) vs enemies at (69,51) (>10t from Nat TH)
    (for ([i (in-range 4)]) (spawn-unit! w 1 'roach (+ 41.5 (* 0.4 i)) 37.0))
    (for ([i (in-range 2)]) (spawn-unit! w 1 'ravager (+ 41.5 (* 0.5 i)) 36.2))
    (for ([i (in-range 4)]) (spawn-unit! w 1 'hydralisk (+ 41.5 (* 0.4 i)) 37.8))
    (for ([i (in-range 6)]) (spawn-unit! w 1 'zergling (+ 54.5 (* 0.35 (modulo i 3))) (+ 43.5 (* 0.35 (quotient i 3)))))
    (for ([i (in-range 4)]) (spawn-unit! w 1 'baneling (+ 55.2 (* 0.35 i)) 44.5))
    (for ([i (in-range 4)])
      (define est (spawn-unit! w 2 'stalker (+ 68.5 (* 0.45 i)) 51.0 #:order-ab 18))
      (set-canary-unit-max-hp! est 900.0) (set-canary-unit-hp! est 900.0)
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag est) (+ frame 1200)))
    (for ([i (in-range 3)])
      (define ez (spawn-unit! w 2 'zealot (+ 67.5 (* 0.45 i)) 50.0 #:order-ab 18))
      (set-canary-unit-max-hp! ez 900.0) (set-canary-unit-hp! ez 900.0)
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag ez) (+ frame 1200)))
    (set-canary-world-minerals! w 600) (set-canary-world-gas! w 300)
    (hash-set! sst 'w46-watch-pass0d-recon-and-convoy #t)))

(define (script-w46-scen32! w sst frame sec)
  (case (canary-world-subrun-id w)
    [(terran_w46_proxy_sg_mobile_aa_tank_403f_dwell_and_1oc_float)
     (script-w46-scen32-terran! w sst frame sec)]
    [(protoss_w46_anti_tempest_voidray_over_carrier_and_oracle_stasis_cap)
     (script-w46-scen32-protoss! w sst frame sec)]
    [(zerg_w46_phoenix_8_5t_zero_gas_bl_unlock_overseer_ttl_and_bile_lings)
     (script-w46-scen32-zerg! w sst frame sec)]
    [else (void)]))

(define (script-w46-scen32-terran! w sst frame sec)
  ;; Window A (10s..24s): W46-OPEN-2 (#5184803) Early Proxy Stargate Oracle -> mobile AA (cyclone/widow-mine/marine) ahead of turret escrow
  (when (fire-once? sst 'w46-s32-terran-proxy-sg sec 10.0)
    (for ([k (in-range 4)]) (spawn-bldg! w 1 'supply-depot-lowered (+ 21.5 (* 2.2 k)) 22.5 #:ready? #t))
    (spawn-bldg! w 1 'barracks 36.0 30.0 #:ready? #t)
    (spawn-bldg! w 1 'factory 36.0 26.0 #:ready? #t)
    (define mst (rt-macro-engine-state (canary-world-runtime w)))
    (when (macro-engine-state? mst) (set-macro-engine-state-bo-handoff-active?! mst #t))
    (script-w40-clear-combat-units! w)
    (define psg (spawn-bldg! w 2 'stargate 78.0 54.0 #:ready? #t))
    (set-canary-bldg-ever-seen-by-ally?! psg #t)
    (define eor (spawn-unit! w 2 'oracle 40.5 35.5 #:order-ab 18))
    (set-canary-unit-max-hp! eor 600.0) (set-canary-unit-hp! eor 600.0)
    (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag eor) (+ frame 400))
    (set-canary-world-minerals! w 165) (set-canary-world-gas! w 80)
    (hash-set! sst 'w46-watch-proxy-sg-aa #t))
  ;; Window B (26s..44s): W46-OPEN-5d (#5184807) SiegeTank 403f/22t post-contact siege dwell (0 premature 390 unsieges)
  (when (fire-once? sst 'w46-s32-terran-tank-dwell sec 26.0)
    (hash-set! sst 'w46-watch-proxy-sg-aa #f)
    (script-w40-clear-combat-units! w)
    (for ([eb (in-list (canary-world-buildings w))]
          #:when (and (= (canary-bldg-owner eb) 2) (eq? (canary-bldg-type eb) 'stargate)))
      (set-canary-bldg-hp! eb 0.0))
    (spawn-unit! w 1 'marine 56.5 37.5)
    (for ([i (in-range 2)])
      (spawn-unit! w 1 'siege-tank-sieged 54.5 (+ 37.0 (* 0.9 i))))
    (for ([i (in-range 5)])
      (define est (spawn-unit! w 2 'stalker (+ 64.5 (* 0.45 i)) 37.5 #:order-ab 18))
      (set-canary-unit-max-hp! est 1200.0) (set-canary-unit-hp! est 1200.0)
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag est) (+ frame 500)))
    (hash-set! sst 'w46-watch-tank-403f-dwell #t))
  (when (fire-once? sst 'w46-s32-terran-tank-pull20 sec 31.0)
    (for ([eu (in-list (canary-world-units w))]
          #:when (and (= (canary-unit-owner eu) 2) (> (canary-unit-hp eu) 0.0) (eq? (canary-unit-type eu) 'stalker)))
      (set-canary-unit-x! eu 74.5)))
  (when (fire-once? sst 'w46-s32-terran-tank-clear sec 35.0)
    (for ([eu (in-list (canary-world-units w))] #:when (= (canary-unit-owner eu) 2))
      (set-canary-unit-hp! eu 0.0)))
  ;; Window C (46s -> fast-forward to 601s..620s): O7a (#5183106) 1-OC mined-out Terran floats to fresh minerals
  (when (fire-once? sst 'w46-s32-terran-1oc-float sec 46.0)
    (hash-set! sst 'w46-watch-tank-403f-dwell #f)
    (set-canary-world-frame! w 13464)
    (script-w40-clear-combat-units! w)
    (paint-circle-bytes! (canary-world-explored-bytes w) 56.5 34.5 12.0 1)
    (refresh-visibility-grid! w)
    (for ([b (in-list (canary-world-buildings w))] #:when (= (canary-bldg-owner b) 1))
      (cond
        [(and (memq (canary-bldg-type b) '(command-center orbital-command planetary-fortress))
              (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) 32.5 32.5) 8.0))
         (set-canary-bldg-type! b 'orbital-command)
         (set-canary-bldg-build-progress! b 1.0)
         (set-canary-bldg-orders! b '())]
        [(memq (canary-bldg-type b) '(command-center orbital-command planetary-fortress refinery))
         (set-canary-bldg-hp! b 0.0)]
        [else (void)]))
    (for ([r (in-list (canary-world-resources w))] #:when (= (canary-resource-base-idx r) 0))
      (set-canary-resource-contents! r 0.0))
    (set-canary-world-minerals! w 25) (set-canary-world-gas! w 0)
    (hash-set! sst 'w46-watch-1oc-float #t))
  (when (>= sec 600.0)
    (set-canary-world-minerals! w (min 35 (canary-world-minerals w)))))

(define (script-w46-scen32-protoss! w sst frame sec)
  ;; Window A (10s..28s): O2a (#5183222) Anti-Tempest VoidRay/Stalker over Carrier
  (when (fire-once? sst 'w46-s32-protoss-anti-tempest sec 10.0)
    (for ([pt (in-list (take (cdr PLAYER-BASE-SITES) 2))])
      (spawn-bldg! w 1 'nexus (car pt) (cdr pt) #:ready? #t))
    (for ([k (in-range 10)]) (spawn-bldg! w 1 'pylon (+ 19.5 (* 1.8 k)) 21.5 #:ready? #t))
    (for ([pt (in-list '((35.5 . 30.0) (39.5 . 30.0) (35.5 . 26.5) (39.5 . 26.5)))])
      (spawn-bldg! w 1 'pylon (car pt) (cdr pt) #:ready? #t))
    (for ([ts (in-list '((gateway 34.5 31.5) (gateway 37.5 31.5) (cybernetics-core 34.5 28.5)
                         (stargate 37.5 28.5) (stargate 40.5 28.5) (fleet-beacon 34.5 25.5)))])
      (spawn-bldg! w 1 (first ts) (second ts) (third ts) #:ready? #t))
    (define mst (rt-macro-engine-state (canary-world-runtime w)))
    (when (macro-engine-state? mst)
      (set-macro-engine-state-bo-handoff-active?! mst #t)
      (set-macro-engine-state-cap-air-latched?! mst #t))
    (script-w40-clear-combat-units! w)
    (for ([i (in-range 8)])
      (define et (spawn-unit! w 2 'tempest (+ 108.0 (* 0.8 (modulo i 4))) (+ 108.0 (* 0.8 (quotient i 4))) #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag et) (+ frame 700)))
    (set-canary-world-minerals! w 1600) (set-canary-world-gas! w 1100)
    (hash-set! sst 'w46-watch-anti-tempest-comp #t))
  ;; Window B (30s..56s): W46-OPEN-5e Oracle Stasis Ward 16t / 45s / 50e-reserve cap
  (when (fire-once? sst 'w46-s32-protoss-oracle-stasis sec 30.0)
    (hash-set! sst 'w46-watch-anti-tempest-comp #f)
    (script-w40-clear-combat-units! w)
    (define o1 (spawn-unit! w 1 'oracle 57.5 36.0))
    (set-canary-unit-energy! o1 130.0)
    (define o2 (spawn-unit! w 1 'oracle 58.5 36.5))
    (set-canary-unit-energy! o2 130.0)
    (define es (spawn-unit! w 2 'stalker 142.0 142.0 #:order-ab 18))
    (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag es) (+ frame 900))
    (hash-set! sst 'w46-watch-oracle-stasis-cap #t)))

(define (script-w46-scen32-zerg! w sst frame sec)
  ;; Window A (10s..22s): W46-OPEN-4a (#5184805) <=8.5t 2-frame Phoenix check blocks phantom stargate:1
  (when (fire-once? sst 'w46-s32-zerg-phoenix-85t sec 10.0)
    (spawn-bldg! w 1 'spawning-pool 29.0 34.5 #:ready? #t)
    (spawn-bldg! w 1 'spore-crawler 32.5 36.5 #:ready? #t)
    (define hht (hash-ref! sst 'hallucinated-unit-expire-ht (lambda () (make-hasheqv))))
    (define esen (spawn-unit! w 2 'sentry 72.0 72.0 #:order-ab 18))
    (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag esen) (+ frame 400))
    ;; Hover at (32.5, 46.2) -> 9.7t from Spore (>8.5t strict detector radius, inside 11t vision)
    (define hp (spawn-unit! w 2 'phoenix 32.5 46.2 #:order-ab 18))
    (hash-set! hht (canary-unit-tag hp) (+ frame 400))
    (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag hp) (+ frame 400))
    (hash-set! sst 'w46-watch-phoenix-8-5t #t))
  ;; Window B (24s..38s): O5 (#5183112/#5183218) 0-gas blackout allows emergency 25M Extractor
  (when (fire-once? sst 'w46-s32-zerg-zero-gas sec 24.0)
    (hash-set! sst 'w46-watch-phoenix-8-5t #f)
    (for ([eu (in-list (canary-world-units w))] #:when (= (canary-unit-owner eu) 2))
      (set-canary-unit-hp! eu 0.0))
    (for ([b (in-list (canary-world-buildings w))]
          #:when (and (= (canary-bldg-owner b) 1) (eq? (canary-bldg-type b) 'extractor)))
      (set-canary-bldg-hp! b 0.0))
    (define cur-drones
      (count (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0) (eq? (canary-unit-type u) 'drone)))
             (canary-world-units w)))
    (for ([i (in-range (max 0 (- 18 cur-drones)))])
      (spawn-unit! w 1 'drone (+ 30.5 (* 0.35 i)) 32.5))
    (define mst (rt-macro-engine-state (canary-world-runtime w)))
    (when (macro-engine-state? mst) (set-macro-engine-state-bo-handoff-active?! mst #t))
    (set-canary-world-minerals! w 55) (set-canary-world-gas! w 0)
    (hash-set! sst 'w46-watch-zero-gas-extractor #t))
  ;; Window C (40s..66s): O4 GreaterSpire BroodLord unlock + O6 32f Overseer morph TTL + W46-OPEN-5a Ravager Bile with Lings
  (when (fire-once? sst 'w46-s32-zerg-bl-ttl-bile sec 40.0)
    (hash-set! sst 'w46-watch-zero-gas-extractor #f)
    (script-w40-clear-combat-units! w)
    (for ([b (in-list (canary-world-buildings w))]
          #:when (and (= (canary-bldg-owner b) 1)
                      (memq (canary-bldg-type b) '(hatchery lair hive))
                      (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) 32.5 32.5) 8.0)))
      (set-canary-bldg-type! b 'hive) (set-canary-bldg-max-hp! b 2500.0) (set-canary-bldg-hp! b 2500.0))
    (spawn-bldg! w 1 'hatchery 56.5 34.5 #:ready? #t)
    (for ([ts (in-list '((roach-warren 28.0 30.0) (greater-spire 28.0 27.0) (infestation-pit 31.0 27.0)))])
      (spawn-bldg! w 1 (first ts) (second ts) (third ts) #:ready? #t))
    (for ([_ (in-range 14)]) (spawn-unit! w 1 'overlord 31.0 31.0))
    ;; 8 Corruptors cover 2 enemy VoidRays (AA parity >=0.85x) while heavy enemy Immortals+Colossi trigger GreaterSpire BroodLord morph
    (for ([i (in-range 8)]) (spawn-unit! w 1 'corruptor (+ 54.0 (* 0.5 i)) 35.5))
    (for ([i (in-range 2)])
      (define evr (spawn-unit! w 2 'void-ray (+ 114.0 (* 0.8 i)) 112.0 #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag evr) (+ frame 1200)))
    (for ([i (in-range 5)])
      (define eim (spawn-unit! w 2 'immortal (+ 110.0 (* 0.6 i)) 110.0 #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag eim) (+ frame 1200)))
    (for ([i (in-range 2)])
      (define eco (spawn-unit! w 2 'colossus (+ 111.0 (* 0.9 i)) 111.5 #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag eco) (+ frame 1200)))
    ;; Cloaked DarkTemplar at midmap triggers Overseer demand so 32f in-flight morph TTL is exercised (zero burst!)
    (define edt (spawn-unit! w 2 'dark-templar 108.0 108.0 #:order-ab 18))
    (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag edt) (+ frame 1200))
    ;; 4 Ravagers + 8 friendly Zerglings wrapping 4 moving Stalkers prove velocity-led CorrosiveBile with #:ignore-expendable-lings? #t
    (for ([i (in-range 4)])
      (define rv (spawn-unit! w 1 'ravager (+ 91.0 (* 0.5 i)) 91.5))
      (set-canary-unit-max-hp! rv 450.0) (set-canary-unit-hp! rv 450.0))
    (for ([i (in-range 8)])
      (define zl (spawn-unit! w 1 'zergling (+ 97.6 (* 0.25 (modulo i 4))) (+ 91.2 (* 0.25 (quotient i 4)))))
      (set-canary-unit-max-hp! zl 120.0) (set-canary-unit-hp! zl 120.0))
    (for ([i (in-range 4)])
      (define est (spawn-unit! w 2 'stalker (+ 98.0 (* 0.35 i)) 91.5 #:order-ab 16 #:order-tx 98.0 #:order-ty 96.0))
      (set-canary-unit-max-hp! est 900.0) (set-canary-unit-hp! est 900.0)
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag est) (+ frame 1200)))
    (set-canary-world-minerals! w 1800) (set-canary-world-gas! w 1400)
    (hash-set! sst 'w46-watch-overseer-ttl #t)
    (hash-set! sst 'w46-watch-bile-with-lings #t))
  (when (and (>= sec 42.0) (< sec 64.0))
    (set-canary-world-minerals! w (max 1200 (canary-world-minerals w)))
    (set-canary-world-gas! w (max 900 (canary-world-gas w)))))

(define (script-w47-scen33! w sst frame sec)
  (case (canary-world-subrun-id w)
    [(zerg_w47_prepool_cyclic_kite_and_own_base_no_retreat)
     (script-w47-scen33-zerg! w sst frame sec)]
    [(terran_w47_pf_oracle_raid_evac_and_resume)
     (script-w47-scen33-terran! w sst frame sec)]
    [(protoss_w47_iso2_muster_hold_rear_anchor)
     (script-w47-scen33-protoss! w sst frame sec)]
    [else (void)]))

(define (script-w47-scen33-zerg! w sst frame sec)
  ;; Window A (10s..28s): W47-OPEN-1 cyclic 8-waypoint open-side kite + low-HP Drone non-eviction + 6.8t Probe step-back hysteresis
  (when (fire-once? sst 'w47-s33-zerg-prepool sec 10.0)
    (define sp (spawn-bldg! w 1 'spawning-pool 29.0 35.0 #:ready? #f #:build-frames 1456))
    (set-canary-bldg-build-progress! sp 0.12)
    (set-canary-bldg-hp! sp 120.0)
    (set-canary-world-minerals! w 125)
    (define own-drones
      (filter (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0) (eq? (canary-unit-type u) 'drone)))
              (canary-world-units w)))
    (define inj-ds (take own-drones (min 4 (length own-drones))))
    (for ([d (in-list inj-ds)])
      (set-canary-unit-hp! d 14.0))
    (hash-set! sst 'w47-injured-drone-tags (map canary-unit-tag inj-ds))
    (for ([i (in-range 12)])
      (define pr (spawn-unit! w 2 'probe (+ 28.0 (* 0.35 (modulo i 4))) (+ 31.6 (* 0.35 (quotient i 4)))
                              #:order-ab 23 #:order-tx 29.5 #:order-ty 32.5))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag pr) (+ frame 600)))
    (hash-set! sst 'w47-watch-prepool-cyclic #t))
  ;; At 18s: Probes step 6.8t away from mineral centroid (outside 6.5t mineral pocket, inside 14t Main Hatchery)
  ;; to verify all-evac? stays latched with 0 worker-gather (3666) evictions back into Probes!
  (when (fire-once? sst 'w47-s33-zerg-probe-stepback sec 18.0)
    (for ([eu (in-list (canary-world-units w))]
          #:when (and (= (canary-unit-owner eu) 2) (> (canary-unit-hp eu) 0.0) (eq? (canary-unit-type eu) 'probe)))
      (set-canary-unit-x! eu 34.5)
      (set-canary-unit-y! eu 35.2)
      (set-canary-unit-order-ab-id! eu 18)))
  ;; Window B (30s..54s): W47-OPEN-6 winning Zerg army + Overseer <= 18t of own TH vs cloaked Banshees -> 0 false OWN_BASE_RETREAT
  (when (fire-once? sst 'w47-s33-zerg-own-base-no-retreat sec 30.0)
    (hash-set! sst 'w47-watch-prepool-cyclic #f)
    (script-w40-clear-combat-units! w)
    (for ([b (in-list (canary-world-buildings w))] #:when (= (canary-bldg-owner b) 1))
      (when (eq? (canary-bldg-type b) 'spawning-pool)
        (set-canary-bldg-build-progress! b 1.0) (set-canary-bldg-hp! b 1000.0))
      (when (and (memq (canary-bldg-type b) '(hatchery lair hive))
                 (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) 32.5 32.5) 8.0))
        (set-canary-bldg-type! b 'lair) (set-canary-bldg-max-hp! b 2000.0) (set-canary-bldg-hp! b 2000.0)))
    (spawn-bldg! w 1 'hatchery 56.5 34.5 #:ready? #t)
    (spawn-bldg! w 1 'hydralisk-den 30.0 28.0 #:ready? #t)
    (for ([_ (in-range 10)]) (spawn-unit! w 1 'overlord 30.0 30.0))
    (define mst (rt-macro-engine-state (canary-world-runtime w)))
    (when (macro-engine-state? mst) (set-macro-engine-state-bo-handoff-active?! mst #t))
    (set-canary-world-enemy-upgrades! w '(cloaking-field))
    (for ([i (in-range 8)])
      (define hy (spawn-unit! w 1 'hydralisk (+ 53.5 (* 0.45 (modulo i 4))) (+ 35.0 (* 0.45 (quotient i 4)))))
      (set-canary-unit-max-hp! hy 300.0) (set-canary-unit-hp! hy 300.0))
    (for ([i (in-range 4)])
      (define q (spawn-unit! w 1 'queen (+ 54.0 (* 0.5 i)) 34.0))
      (set-canary-unit-max-hp! q 350.0) (set-canary-unit-hp! q 350.0))
    (define ov (spawn-unit! w 1 'overseer 55.5 35.5))
    (set-canary-unit-energy! ov 90.0)
    (for ([i (in-range 3)])
      (define bn (spawn-unit! w 2 'banshee (+ 60.0 (* 0.6 i)) 37.5 #:order-ab 18))
      (set-canary-unit-max-hp! bn 900.0) (set-canary-unit-hp! bn 900.0)
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag bn) (+ frame 900)))
    (hash-set! sst 'w47-watch-own-base-no-retreat #t)))

(define (script-w47-scen33-terran! w sst frame sec)
  ;; Window A (10s..48s): W47-OPEN-2a runtime batched mineral-line worker evac on PF base (0 AA) under Oracle raid, then resume mining
  (when (fire-once? sst 'w47-s33-terran-pf-init sec 10.0)
    (for ([b (in-list (canary-world-buildings w))]
          #:when (and (= (canary-bldg-owner b) 1) (eq? (canary-bldg-type b) 'command-center)))
      (set-canary-bldg-type! b 'orbital-command))
    (spawn-bldg! w 1 'planetary-fortress 56.5 34.5 #:ready? #t)
    (spawn-bldg! w 1 'barracks 36.0 30.0 #:ready? #t)
    (for ([k (in-range 4)]) (spawn-bldg! w 1 'supply-depot-lowered (+ 21.5 (* 2.2 k)) 22.5 #:ready? #t))
    (define nat-mins
      (filter (lambda (r) (and (eq? (canary-resource-kind r) 'mineral) (= (canary-resource-base-idx r) 1)))
              (canary-world-resources w)))
    (define nat-scvs
      (for/list ([i (in-range 10)])
        (define mp (list-ref nat-mins (modulo i (length nat-mins))))
        (spawn-unit! w 1 'scv (+ 53.2 (* 0.35 (modulo i 5))) (+ 30.5 (* 0.35 (quotient i 5)))
                     #:order-ab 3666 #:order-tgt (canary-resource-tag mp))))
    (hash-set! sst 'w47-pf-nat-scv-tags (map canary-unit-tag nat-scvs))
    (define mst (rt-macro-engine-state (canary-world-runtime w)))
    (when (macro-engine-state? mst) (set-macro-engine-state-bo-handoff-active?! mst #t))
    ;; Spawn Oracle Pulsar Beam raider <= 9.5t of Nat mineral line with 0 AA at Nat PF
    (define eor (spawn-unit! w 2 'oracle 54.0 30.5 #:order-ab 18))
    (set-canary-unit-max-hp! eor 600.0) (set-canary-unit-hp! eor 600.0)
    (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag eor) (+ frame 700))
    (when (pair? nat-scvs)
      (set-canary-unit-hp! (car nat-scvs) 30.0))
    (hash-set! sst 'w47-watch-pf-raid-evac #t))
  ;; At 24s: Oracle is cleared -> after >= 48f hysteresis workers cleanly resume mining
  (when (fire-once? sst 'w47-s33-terran-pf-clear sec 24.0)
    (for ([eu (in-list (canary-world-units w))] #:when (= (canary-unit-owner eu) 2))
      (set-canary-unit-hp! eu 0.0))
    (hash-set! sst 'w47-watch-pf-raid-evac #f)
    (hash-set! sst 'w47-watch-pf-raid-resume #t)))

(define (script-w47-scen33-protoss! w sst frame sec)
  ;; Window A (10s..38s): W47-OPEN-6 outnumbered Protoss home-defense holds at rear-muster-anchor (0 suicide trickle commits)
  (when (fire-once? sst 'w47-s33-protoss-iso2 sec 10.0)
    (spawn-bldg! w 1 'nexus 56.5 34.5 #:ready? #t)
    (for ([k (in-range 6)]) (spawn-bldg! w 1 'pylon (+ 20.0 (* 2.0 k)) 22.0 #:ready? #t))
    (for ([pt (in-list '((35.5 . 30.0) (35.5 . 26.5)))])
      (spawn-bldg! w 1 'pylon (car pt) (cdr pt) #:ready? #t))
    (for ([ts (in-list '((gateway 34.5 31.5) (gateway 37.5 31.5) (gateway 37.5 28.5) (cybernetics-core 34.5 28.5)))])
      (spawn-bldg! w 1 (first ts) (second ts) (third ts) #:ready? #t))
    (define mst (rt-macro-engine-state (canary-world-runtime w)))
    (when (macro-engine-state? mst) (set-macro-engine-state-bo-handoff-active?! mst #t))
    (script-w40-clear-combat-units! w)
    ;; Outnumbered defenders: 2 Stalkers (4 sup) + 1 fresh Stalker at Main (2 sup) = 6 sup < 0.55x of 18-sup Roach/Ravager siege at Nat
    (spawn-unit! w 1 'stalker 48.0 34.0)
    (spawn-unit! w 1 'stalker 47.0 33.5)
    (spawn-unit! w 1 'stalker 33.5 33.5)
    (for ([i (in-range 6)])
      (define rc (spawn-unit! w 2 'roach (+ 61.5 (* 0.5 (modulo i 3))) (+ 36.0 (* 0.5 (quotient i 3))) #:order-ab 18))
      (set-canary-unit-max-hp! rc 800.0) (set-canary-unit-hp! rc 800.0)
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag rc) (+ frame 900)))
    (for ([i (in-range 2)])
      (define rv (spawn-unit! w 2 'ravager (+ 62.5 (* 0.6 i)) 37.5 #:order-ab 18))
      (set-canary-unit-max-hp! rv 800.0) (set-canary-unit-hp! rv 800.0)
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag rv) (+ frame 900)))
    (set-canary-world-minerals! w 120) (set-canary-world-gas! w 40)
    (hash-set! sst 'w47-watch-iso2-muster #t)))

(define (script-w47-scen34! w sst frame sec)
  (case (canary-world-subrun-id w)
    [(terran_w47_outer_aa_addon_deadlock_and_viking_cap)
     (script-w47-scen34-terran! w sst frame sec)]
    [(protoss_w47_pvp_sentry_cap_oracle_prune)
     (script-w47-scen34-pvp! w sst frame sec)]
    [(protoss_w47_pvz_roach_hydra_charge_splash)
     (script-w47-scen34-pvz! w sst frame sec)]
    [(zerg_w47_12pool_cheese_commit_zero_home_spine)
     (script-w47-scen34-zerg! w sst frame sec)]
    [else (void)]))

(define (script-w47-scen34-terran! w sst frame sec)
  ;; Window A (310s..338s): W47-OPEN-2a saturated outer base missile-turret + W47-OPEN-3 Reactor-Factory deadlock -> 2nd Factory
  (when (fire-once? sst 'w47-s34-terran-outer-aa-addon sec 310.0)
    (for ([b (in-list (canary-world-buildings w))] #:when (= (canary-bldg-owner b) 1))
      (cond
        [(and (memq (canary-bldg-type b) '(command-center orbital-command planetary-fortress))
              (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) 32.5 32.5) 8.0))
         (set-canary-bldg-type! b 'orbital-command) (set-canary-bldg-build-progress! b 1.0)]
        [(memq (canary-bldg-type b) '(barracks barracks-techlab barracks-reactor factory factory-techlab factory-reactor starport starport-techlab starport-reactor missile-turret))
         (set-canary-bldg-hp! b 0.0)]
        [else (void)]))
    (unless (for/or ([b (in-list (canary-world-buildings w))])
              (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                   (memq (canary-bldg-type b) '(command-center orbital-command planetary-fortress))
                   (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) 56.5 34.5) 8.0)))
      (spawn-bldg! w 1 'orbital-command 56.5 34.5 #:ready? #t))
    (for ([k (in-range 10)]) (spawn-bldg! w 1 'supply-depot-lowered (+ 19.5 (* 2.0 k)) 21.5 #:ready? #t))
    (unless (ally-has-prereq? w 'engineering-bay)
      (spawn-bldg! w 1 'engineering-bay 27.5 35.5 #:ready? #t))
    ;; Main has 1 Missile Turret; Nat (56.5, 34.5) has 0 Turrets and 16 SCVs -> uncovered saturated base!
    (spawn-bldg! w 1 'missile-turret 29.5 30.5 #:ready? #t)
    ;; All 3 production families have Reactors (0 bare Factories, 0 TechLab swap donors!) -> W47-OPEN-3 redirects factory-techlab to 2nd Factory!
    (define rax1 (spawn-bldg! w 1 'barracks 36.0 30.0 #:ready? #t))
    (define brx1 (spawn-bldg! w 1 'barracks-reactor 38.5 29.5 #:ready? #t))
    (set-canary-bldg-addon-tag! rax1 (canary-bldg-tag brx1))
    (set-canary-bldg-addon-kind! rax1 'reactor)
    (define fac1 (spawn-bldg! w 1 'factory 36.0 26.0 #:ready? #t))
    (define frx1 (spawn-bldg! w 1 'factory-reactor 38.5 25.5 #:ready? #t))
    (set-canary-bldg-addon-tag! fac1 (canary-bldg-tag frx1))
    (set-canary-bldg-addon-kind! fac1 'reactor)
    (define sp1 (spawn-bldg! w 1 'starport 30.0 26.0 #:ready? #t))
    (define srx1 (spawn-bldg! w 1 'starport-reactor 32.5 25.5 #:ready? #t))
    (set-canary-bldg-addon-tag! sp1 (canary-bldg-tag srx1))
    (set-canary-bldg-addon-kind! sp1 'reactor)
    (define nat-mins
      (filter (lambda (r) (and (eq? (canary-resource-kind r) 'mineral) (= (canary-resource-base-idx r) 1)))
              (canary-world-resources w)))
    (for ([i (in-range 16)])
      (define mp (list-ref nat-mins (modulo i (length nat-mins))))
      (spawn-unit! w 1 'scv (+ 53.0 (* 0.35 (modulo i 8))) (+ 30.2 (* 0.35 (quotient i 8)))
                   #:order-ab 3666 #:order-tgt (canary-resource-tag mp)))
    (script-w40-clear-combat-units! w)
    (for ([i (in-range 12)]) (spawn-unit! w 1 'marine (+ 44.0 (* 0.35 (modulo i 6))) (+ 34.0 (* 0.35 (quotient i 6)))))
    (for ([i (in-range 2)]) (spawn-unit! w 1 'marauder (+ 45.0 (* 0.5 i)) 35.5))
    (define mst (rt-macro-engine-state (canary-world-runtime w)))
    (when (macro-engine-state? mst) (set-macro-engine-state-bo-handoff-active?! mst #t))
    ;; Confirmed enemy Oracle + mass Stalkers (heavy armored ground -> wants Factory TechLab for Tanks + Nat Missile Turret)
    (define eor (spawn-unit! w 2 'oracle 116.0 116.0 #:order-ab 18))
    (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag eor) (+ frame 1800))
    (for ([i (in-range 12)])
      (define est (spawn-unit! w 2 'stalker (+ 112.0 (* 0.45 (modulo i 6))) (+ 112.0 (* 0.45 (quotient i 6))) #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag est) (+ frame 1800)))
    (set-canary-world-minerals! w 900) (set-canary-world-gas! w 450)
    (hash-set! sst 'w47-watch-terran-outer-aa-addon #t))
  ;; Window B (340s..360s): W47-OPEN-2b Terran at >= 1.25x AA parity stops spamming viking-fighter and funds Marauder/Tank
  (when (fire-once? sst 'w47-s34-terran-viking-parity sec 340.0)
    (hash-set! sst 'w47-watch-terran-outer-aa-addon #f)
    (define rax-tl-p (spawn-bldg! w 1 'barracks 30.0 34.0 #:ready? #t))
    (define btl (spawn-bldg! w 1 'barracks-techlab 32.5 33.5 #:ready? #t))
    (set-canary-bldg-addon-tag! rax-tl-p (canary-bldg-tag btl))
    (set-canary-bldg-addon-kind! rax-tl-p 'techlab)
    (define fac-tl-p (spawn-bldg! w 1 'factory 30.0 38.0 #:ready? #t))
    (define ftl (spawn-bldg! w 1 'factory-techlab 32.5 37.5 #:ready? #t))
    (set-canary-bldg-addon-tag! fac-tl-p (canary-bldg-tag ftl))
    (set-canary-bldg-addon-kind! fac-tl-p 'techlab)
    (for ([i (in-range 4)]) (spawn-unit! w 1 'viking-fighter (+ 46.0 (* 0.5 i)) 36.0))
    (set-canary-world-minerals! w 800) (set-canary-world-gas! w 400)
    (hash-set! sst 'w47-watch-terran-viking-parity #t))
  (when (>= sec 311.0)
    (set-canary-world-minerals! w (max 650 (canary-world-minerals w)))
    (set-canary-world-gas! w (max 320 (canary-world-gas w)))))

(define (script-w47-scen34-pvp! w sst frame sec)
  ;; Window A (10s..44s): W47-OPEN-4a Sentry cap under defend-rush + W47-OPEN-4c PvP Oracle pruning vs mass Stalkers
  (when (fire-once? sst 'w47-s34-pvp-init sec 10.0)
    (spawn-bldg! w 1 'nexus 56.5 34.5 #:ready? #t)
    (for ([k (in-range 8)]) (spawn-bldg! w 1 'pylon (+ 19.5 (* 2.0 k)) 21.5 #:ready? #t))
    (for ([pt (in-list '((35.5 . 30.0) (39.5 . 30.0) (35.5 . 26.5) (39.5 . 26.5)))])
      (spawn-bldg! w 1 'pylon (car pt) (cdr pt) #:ready? #t))
    (set-canary-world-researched-upgrades! w '(warp-gate-research))
    (for ([ts (in-list '((warp-gate 34.5 31.5) (warp-gate 37.5 31.5) (warp-gate 34.5 25.5) (cybernetics-core 34.5 28.5)
                         (robotics-facility 37.5 28.5) (stargate 40.5 28.5)))])
      (spawn-bldg! w 1 (first ts) (second ts) (third ts) #:ready? #t))
    (define mst (rt-macro-engine-state (canary-world-runtime w)))
    (when (macro-engine-state? mst) (set-macro-engine-state-bo-handoff-active?! mst #t))
    (script-w40-clear-combat-units! w)
    ;; Already have 2 Sentries + 2 Oracles + 2 Stalkers (plus 1 previously produced/lost Oracle) vs 10 enemy Stalkers pushing Nat
    (for ([i (in-range 2)]) (spawn-unit! w 1 'sentry (+ 42.0 (* 0.5 i)) 34.0))
    (for ([i (in-range 2)]) (spawn-unit! w 1 'oracle (+ 40.0 (* 0.6 i)) 32.0))
    (for ([i (in-range 2)]) (spawn-unit! w 1 'stalker (+ 44.0 (* 0.5 i)) 34.5))
    (hash-set! (canary-world-produced-counts w) 'oracle 3)
    (for ([i (in-range 10)])
      (define est (spawn-unit! w 2 'stalker (+ 65.0 (* 0.45 (modulo i 5))) (+ 36.0 (* 0.45 (quotient i 5))) #:order-ab 18))
      (set-canary-unit-max-hp! est 600.0) (set-canary-unit-hp! est 600.0)
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag est) (+ frame 900)))
    (set-canary-world-minerals! w 950) (set-canary-world-gas! w 550)
    (hash-set! sst 'w47-watch-pvp-sentry-oracle #t))
  (when (>= sec 12.0)
    (set-canary-world-minerals! w (max 700 (canary-world-minerals w)))
    (set-canary-world-gas! w (max 400 (canary-world-gas w)))))

(define (script-w47-scen34-pvz! w sst frame sec)
  ;; Window A (332s..360s): W47-OPEN-4b PvZ Roach/Hydra prioritizes Twilight/Charge + Splash tech
  (when (fire-once? sst 'w47-s34-pvz-init sec 332.0)
    (for ([b (in-list (canary-world-buildings w))]
          #:when (and (= (canary-bldg-owner b) 1)
                      (memq (canary-bldg-type b) '(twilight-council robotics-bay templar-archive templar-archives))))
      (set-canary-bldg-hp! b 0.0))
    (unless (for/or ([b (in-list (canary-world-buildings w))])
              (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                   (eq? (canary-bldg-type b) 'nexus)
                   (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) 56.5 34.5) 8.0)))
      (spawn-bldg! w 1 'nexus 56.5 34.5 #:ready? #t))
    (for ([pt (in-list '((35.5 . 30.0) (39.5 . 30.0) (35.5 . 26.5) (39.5 . 26.5)))])
      (spawn-bldg! w 1 'pylon (car pt) (cdr pt) #:ready? #t))
    (for ([ts (in-list '((gateway 34.5 31.5) (gateway 37.5 31.5) (gateway 34.5 25.5) (gateway 37.5 25.5)
                         (cybernetics-core 34.5 28.5) (robotics-facility 37.5 28.5) (stargate 40.5 28.5)))])
      (unless (ally-has-prereq? w (first ts))
        (spawn-bldg! w 1 (first ts) (second ts) (third ts) #:ready? #t)))
    (define mst (rt-macro-engine-state (canary-world-runtime w)))
    (when (macro-engine-state? mst) (set-macro-engine-state-bo-handoff-active?! mst #t))
    (script-w40-clear-combat-units! w)
    (spawn-unit! w 1 'oracle 40.0 34.0)
    (for ([i (in-range 6)]) (spawn-unit! w 1 'stalker (+ 44.0 (* 0.45 i)) 35.0))
    (for ([i (in-range 2)]) (spawn-unit! w 1 'immortal (+ 44.5 (* 0.6 i)) 36.0))
    ;; Enemy Zerg Roach/Hydra army (28 supply >= 10.0, 0% air) -> triggers PvZ Twilight/Charge + Splash priority!
    (for ([i (in-range 8)])
      (define rc (spawn-unit! w 2 'roach (+ 120.0 (* 0.5 (modulo i 4))) (+ 120.0 (* 0.5 (quotient i 4))) #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag rc) (+ frame 1200)))
    (for ([i (in-range 6)])
      (define hy (spawn-unit! w 2 'hydralisk (+ 122.0 (* 0.5 (modulo i 3))) (+ 122.0 (* 0.5 (quotient i 3))) #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag hy) (+ frame 1200)))
    (set-canary-world-minerals! w 1200) (set-canary-world-gas! w 650)
    (hash-set! sst 'w47-watch-pvz-charge-splash #t))
  (when (>= sec 333.0)
    (set-canary-world-minerals! w (max 900 (canary-world-minerals w)))
    (set-canary-world-gas! w (max 500 (canary-world-gas w)))))

(define (script-w47-scen34-zerg! w sst frame sec)
  ;; Window A (0s..130s): W47-OPEN-5 Zerg offensive 12-Pool cheese-commit builds 0 home SpineCrawlers when unbreached
  (when (fire-once? sst 'w47-s34-zerg-init sec 1.0)
    (spawn-bldg! w 2 'gateway 162.0 162.0 #:ready? #t)
    (spawn-bldg! w 2 'pylon 160.0 164.0 #:ready? #t)
    (for ([i (in-range 2)])
      (spawn-unit! w 2 'zealot (+ 161.0 (* 0.6 i)) 160.0 #:order-ab 18))
    (hash-set! sst 'w47-watch-z12p-no-home-spine #t)))

(define (script-w48-scen35! w sst frame sec)
  (case (canary-world-subrun-id w)
    [(protoss_w48_vc_proxy_stargate_and_ring_recon)
     (script-w48-scen35-protoss! w sst frame sec)]
    [(zerg_w48_12pool_commit_launch_and_ring_recon)
     (script-w48-scen35-zerg! w sst frame sec)]
    [(terran_w48_post_fallback_factory_expand_and_ring_recon)
     (script-w48-scen35-terran! w sst frame sec)]
    [else (void)]))

(define (script-w48-scen35-protoss! w sst frame sec)
  ;; Window A (0s..180s): W48-OPEN-1 (#5186054) vc Proxy Stargate does NOT prematurely :fallback at f=2736 while alive
  (when (fire-once? sst 'w48-s35-p-init sec 1.0)
    (spawn-bldg! w 2 'barracks 162.0 162.0 #:ready? #t)
    (spawn-bldg! w 2 'supply-depot 160.0 164.0 #:ready? #t)
    (hash-set! sst 'w48-watch-vc-proxy-sg #t))
  ;; Window B (212s..250s, >3:30 = 4704f): W48-OPEN-5 Protoss shift-queued CG 9 expansion-ring recon (2 Observers)
  (when (fire-once? sst 'w48-s35-p-ring sec 212.0)
    (hash-set! sst 'w48-watch-vc-proxy-sg #f)
    (define rt (canary-world-runtime w))
    (set-rt-cheese-mode?! rt #f)
    (define mst (rt-macro-engine-state rt))
    (when (macro-engine-state? mst) (set-macro-engine-state-bo-handoff-active?! mst #t))
    (define l2s (rt-l2-scratch rt))
    (hash-remove! l2s 'v2-last-ring-recon-frame)
    (hash-remove! l2s 'v2-last-ring-recon-eval-frame)
    (hash-remove! l2s 'v2-active-ring-scout-tag)
    (hash-remove! l2s 'v2-active-ring-scout-until-frame)
    (script-w40-clear-combat-units! w)
    (for ([i (in-range 4)]) (spawn-unit! w 1 'stalker (+ 38.0 (* 0.4 i)) 36.0))
    (define ob-main (spawn-unit! w 1 'observer 38.2 36.2))
    (define ob-spare (spawn-unit! w 1 'observer 45.0 42.0))
    (hash-set! sst 'w48-ring-keep-tag (canary-unit-tag ob-main))
    (hash-set! sst 'w48-ring-expected-tags (list (canary-unit-tag ob-main) (canary-unit-tag ob-spare)))
    (hash-set! sst 'w48-watch-ring-recon #t)))

(define (script-w48-scen35-zerg! w sst frame sec)
  ;; Window A (0s..185s): W48-OPEN-1 (#5186470) 12-Pool cheese-commit launches 'commit instead of pos=hold and stays active past 2:45
  (when (fire-once? sst 'w48-s35-z-init sec 1.0)
    (spawn-bldg! w 2 'gateway 162.0 162.0 #:ready? #t)
    (spawn-bldg! w 2 'pylon 160.0 164.0 #:ready? #t)
    (for ([i (in-range 2)])
      (spawn-unit! w 2 'zealot (+ 161.0 (* 0.6 i)) 160.0 #:order-ab 18))
    (hash-set! sst 'w48-watch-vc-12pool #t))
  ;; Window B (212s..250s, >3:30 = 4704f): W48-OPEN-5 Zerg shift-queued CG 9 expansion-ring recon (Speed Overlord)
  (when (fire-once? sst 'w48-s35-z-ring sec 212.0)
    (hash-set! sst 'w48-watch-vc-12pool #f)
    (define rt (canary-world-runtime w))
    (set-rt-cheese-mode?! rt #f)
    (define mst (rt-macro-engine-state rt))
    (when (macro-engine-state? mst) (set-macro-engine-state-bo-handoff-active?! mst #t))
    (define l2s (rt-l2-scratch rt))
    (hash-remove! l2s 'v2-last-ring-recon-frame)
    (hash-remove! l2s 'v2-last-ring-recon-eval-frame)
    (hash-remove! l2s 'v2-active-ring-scout-tag)
    (hash-remove! l2s 'v2-active-ring-scout-until-frame)
    (set-canary-world-researched-upgrades! w (cons 'pneumatized-carapace (canary-world-researched-upgrades w)))
    (script-w40-clear-combat-units! w)
    (define ov-sc (spawn-unit! w 1 'overlord 42.0 40.0))
    (define ov-tags
      (map canary-unit-tag
           (filter (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0)
                                    (memq (canary-unit-type u) '(overlord overseer zergling))))
                   (canary-world-units w))))
    (void ov-sc)
    (hash-set! sst 'w48-ring-expected-tags ov-tags)
    (hash-set! sst 'w48-watch-ring-recon #t)))

(define (script-w48-scen35-terran! w sst frame sec)
  ;; Window A (112s..205s): W48-OPEN-1 (#5185025) post-fallback Terran recovers 1st Factory & expands cleanly (0 sav=command-center deadlock)
  (when (fire-once? sst 'w48-s35-t-init sec 1.0)
    (spawn-bldg! w 2 'spawning-pool 162.0 162.0 #:ready? #t)
    (spawn-bldg! w 2 'hatchery 143.5 165.5 #:ready? #t))
  (when (fire-once? sst 'w48-s35-t-post-fb sec 112.0)
    (define rt (canary-world-runtime w))
    ;; Simulate wiped forward proxy -> clean fallback into macro recovery with 1 OC, 1 Barracks, 1 Refinery, 0 Factories
    (for ([b (in-list (canary-world-buildings w))] #:when (= (canary-bldg-owner b) 1))
      (cond
        [(and (memq (canary-bldg-type b) '(command-center orbital-command))
              (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) 32.5 32.5) 8.0))
         (set-canary-bldg-type! b 'orbital-command) (set-canary-bldg-build-progress! b 1.0)]
        [(or (> (dist2d (canary-bldg-x b) (canary-bldg-y b) 32.5 32.5) 26.0)
             (memq (canary-bldg-type b) '(factory factory-techlab factory-reactor starport)))
         (set-canary-bldg-hp! b 0.0)]
        [else (void)]))
    (for ([k (in-range 5)]) (spawn-bldg! w 1 'supply-depot-lowered (+ 21.0 (* 2.2 k)) 22.0 #:ready? #t))
    (unless (ally-has-prereq? w 'barracks)
      (spawn-bldg! w 1 'barracks 36.0 30.0 #:ready? #t))
    (for ([g (in-list (filter (lambda (r) (and (eq? (canary-resource-kind r) 'geyser) (= (canary-resource-base-idx r) 0)))
                              (canary-world-resources w)))])
      (unless (for/or ([b (in-list (canary-world-buildings w))])
                (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0) (eq? (canary-bldg-type b) 'refinery)
                     (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) (canary-resource-x g) (canary-resource-y g)) 3.0)))
        (spawn-bldg! w 1 'refinery (canary-resource-x g) (canary-resource-y g) #:ready? #t)))
    (define cur-w (count (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0) (eq? (canary-unit-type u) 'scv)))
                         (canary-world-units w)))
    (for ([_ (in-range (max 0 (- 22 cur-w)))]) (spawn-unit! w 1 'scv 31.0 31.0))
    (set-rt-cheese-mode?! rt #f)
    (define mst (rt-macro-engine-state rt))
    (when (macro-engine-state? mst) (set-macro-engine-state-bo-handoff-active?! mst #t))
    (set-canary-world-minerals! w 750) (set-canary-world-gas! w 220)
    (hash-set! sst 'w48-watch-terran-post-fallback #t))
  (when (and (hash-ref sst 'w48-watch-terran-post-fallback #f) (< sec 205.0))
    (set-canary-world-minerals! w (max 580 (canary-world-minerals w)))
    (set-canary-world-gas! w (max 160 (canary-world-gas w))))
  ;; Window B (212s..260s, >3:30 = 4704f): W48-OPEN-5 Terran shift-queued CG 9 expansion-ring recon (early Reaper)
  (when (fire-once? sst 'w48-s35-t-ring sec 212.0)
    (hash-set! sst 'w48-watch-terran-post-fallback #f)
    (define rt (canary-world-runtime w))
    (define l2s (rt-l2-scratch rt))
    (hash-remove! l2s 'v2-last-ring-recon-frame)
    (hash-remove! l2s 'v2-last-ring-recon-eval-frame)
    (hash-remove! l2s 'v2-active-ring-scout-tag)
    (hash-remove! l2s 'v2-active-ring-scout-until-frame)
    ;; Keep 1 Orbital (pre-2-Orbital O8b scans) + allow any live Reaper/Hellion ring scout
    (define rpr (spawn-unit! w 1 'reaper 40.0 38.0))
    (void rpr)
    (define t-scout-tags
      (map canary-unit-tag
           (filter (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0)
                                    (memq (canary-unit-type u) '(reaper hellion))))
                   (canary-world-units w))))
    (hash-set! sst 'w48-ring-expected-tags t-scout-tags)
    (hash-set! sst 'w48-watch-ring-recon #t)))

(define (script-w48-scen36! w sst frame sec)
  (case (canary-world-subrun-id w)
    [(zerg_w48_zvp_air_harass_no_panic_and_cannon_wall_guard)
     (script-w48-scen36-zerg! w sst frame sec)]
    [(terran_w48_tvt_viking_parity_and_3rd_cc)
     (script-w48-scen36-tvt! w sst frame sec)]
    [(terran_w48_heavy_roach_hydra_multi_factory)
     (script-w48-scen36-tvz! w sst frame sec)]
    [(protoss_w48_anti_bc_stargate_focus_tank_guard_and_ht_preserve)
     (script-w48-scen36-protoss! w sst frame sec)]
    [else (void)]))

(define (script-w48-scen36-zerg! w sst frame sec)
  ;; Window A (235s..275s): W48-OPEN-2A (#5185654) ZvP vs 2 Oracles + 85% ground avoids Spire/Corruptor/11-Overseer panic
  (when (fire-once? sst 'w48-s36-z-harass sec 235.0)
    (for ([b (in-list (canary-world-buildings w))] #:when (= (canary-bldg-owner b) 1))
      (cond
        [(and (memq (canary-bldg-type b) '(hatchery lair hive))
              (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) 32.5 32.5) 8.0))
         (set-canary-bldg-type! b 'lair) (set-canary-bldg-max-hp! b 2000.0) (set-canary-bldg-hp! b 2000.0)]
        [(memq (canary-bldg-type b) '(spire greater-spire))
         (set-canary-bldg-hp! b 0.0)]
        [else (void)]))
    (for ([pt (in-list '((56.5 . 34.5) (38.5 . 66.5)))])
      (unless (for/or ([b (in-list (canary-world-buildings w))])
                (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                     (memq (canary-bldg-type b) '(hatchery lair hive))
                     (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) (car pt) (cdr pt)) 8.0)))
        (spawn-bldg! w 1 'hatchery (car pt) (cdr pt) #:ready? #t)))
    (for ([ts (in-list '((spawning-pool 29.0 35.0) (roach-warren 29.0 31.0) (hydralisk-den 33.0 28.0)))])
      (unless (ally-has-prereq? w (first ts))
        (spawn-bldg! w 1 (first ts) (second ts) (third ts) #:ready? #t)))
    (for ([_ (in-range 12)]) (spawn-unit! w 1 'overlord 30.0 30.0))
    (for ([_ (in-range 2)]) (spawn-unit! w 1 'overseer 46.0 36.0))
    (for ([i (in-range 5)]) (spawn-unit! w 1 'queen (+ 35.0 (* 0.5 i)) 34.0))
    (for ([i (in-range 8)]) (spawn-unit! w 1 'roach (+ 48.0 (* 0.4 i)) 36.0))
    (for ([i (in-range 6)]) (spawn-unit! w 1 'hydralisk (+ 48.0 (* 0.4 i)) 38.0))
    (for ([k (in-range 8)]) (spawn-unit! w 1 'larva (+ 31.0 (* 0.4 k)) 30.0))
    (define mst (rt-macro-engine-state (canary-world-runtime w)))
    (when (macro-engine-state? mst) (set-macro-engine-state-bo-handoff-active?! mst #t))
    ;; Enemy: 2 Oracles (~15% air) + heavy ground (14 Zealots + 10 Stalkers + 3 Immortals = ~85% ground, 0 Fleet Beacon)
    (for ([i (in-range 2)])
      (define eor (spawn-unit! w 2 'oracle (+ 142.0 (* 0.8 i)) 142.0 #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag eor) (+ frame 1200)))
    (for ([i (in-range 14)])
      (define ez (spawn-unit! w 2 'zealot (+ 144.0 (* 0.4 (modulo i 5))) (+ 144.0 (* 0.4 (quotient i 5))) #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag ez) (+ frame 1200)))
    (for ([i (in-range 10)])
      (define es (spawn-unit! w 2 'stalker (+ 146.0 (* 0.4 (modulo i 5))) (+ 146.0 (* 0.4 (quotient i 5))) #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag es) (+ frame 1200)))
    (for ([i (in-range 3)])
      (define ei (spawn-unit! w 2 'immortal (+ 148.0 (* 0.6 i)) 148.0 #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag ei) (+ frame 1200)))
    (set-canary-world-minerals! w 1100) (set-canary-world-gas! w 650)
    (hash-set! sst 'w48-watch-zvp-air-harass #t))
  (when (and (hash-ref sst 'w48-watch-zvp-air-harass #f) (< sec 274.0))
    (set-canary-world-minerals! w (max 850 (canary-world-minerals w)))
    (set-canary-world-gas! w (max 450 (canary-world-gas w))))
  (when (fire-once? sst 'w48-s36-z-harass-end sec 275.0)
    (hash-set! sst 'w48-watch-zvp-air-harass #f))
  ;; Window B (486s..526s, >8:00): W48-OPEN-2B (#5186147) Cannon+Tempest wall cuts Lings and guards pure-Ling Cannon suicide
  (when (fire-once? sst 'w48-s36-z-cannon-wall sec 486.0)
    (hash-set! sst 'w48-watch-zvp-air-harass #f)
    (script-w40-clear-combat-units! w)
    (for ([b (in-list (canary-world-buildings w))]
          #:when (and (= (canary-bldg-owner b) 1) (memq (canary-bldg-type b) '(hatchery lair hive))
                      (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) 32.5 32.5) 8.0)))
      (set-canary-bldg-type! b 'hive) (set-canary-bldg-max-hp! b 2500.0) (set-canary-bldg-hp! b 2500.0))
    (unless (ally-has-prereq? w 'spire) (spawn-bldg! w 1 'spire 35.0 29.0 #:ready? #t))
    (unless (ally-has-prereq? w 'infestation-pit) (spawn-bldg! w 1 'infestation-pit 35.0 33.0 #:ready? #t))
    (for ([k (in-range 8)]) (spawn-unit! w 1 'larva (+ 31.0 (* 0.4 k)) 30.0))
    ;; Pure melee Zergling wave approaching 7 Photon Cannons + 4 Tempests + 2 Carriers at (138, 138)
    (for ([i (in-range 16)])
      (spawn-unit! w 1 'zergling (+ 122.0 (* 0.35 (modulo i 4))) (+ 137.0 (* 0.35 (quotient i 4)))))
    (define enx (spawn-bldg! w 2 'nexus 139.0 139.0 #:ready? #t))
    (set-canary-bldg-ever-seen-by-ally?! enx #t)
    (for ([i (in-range 7)])
      (define cn (spawn-bldg! w 2 'photon-cannon (+ 135.5 (* 1.1 (modulo i 4))) (+ 136.5 (* 1.2 (quotient i 4))) #:ready? #t))
      (set-canary-bldg-ever-seen-by-ally?! cn #t))
    (for ([i (in-range 4)])
      (define et (spawn-unit! w 2 'tempest (+ 138.0 (* 0.8 i)) 140.0 #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag et) (+ frame 1600)))
    (for ([i (in-range 2)])
      (define ec (spawn-unit! w 2 'carrier (+ 139.0 (* 0.9 i)) 141.5 #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag ec) (+ frame 1600)))
    (set-canary-world-minerals! w 1400) (set-canary-world-gas! w 900)
    (hash-set! sst 'w48-watch-zvp-cannon-wall #t))
  (when (hash-ref sst 'w48-watch-zvp-cannon-wall #f)
    (set-canary-world-minerals! w (max 900 (canary-world-minerals w)))
    (set-canary-world-gas! w (max 600 (canary-world-gas w)))))

(define (script-w48-scen36-tvt! w sst frame sec)
  ;; Window A (335s..395s, >=5:30): W48-OPEN-3 (#5185510) TvT Tank+9 Viking+6 Liberator war -> Starport Reactor, Vikings, & unbreached 3rd CC
  (when (fire-once? sst 'w48-s36-tvt-init sec 335.0)
    (for ([b (in-list (canary-world-buildings w))] #:when (= (canary-bldg-owner b) 1))
      (cond
        [(and (memq (canary-bldg-type b) '(command-center orbital-command))
              (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) 32.5 32.5) 8.0))
         (set-canary-bldg-type! b 'orbital-command) (set-canary-bldg-build-progress! b 1.0)]
        [(memq (canary-bldg-type b) '(command-center orbital-command planetary-fortress starport starport-reactor starport-techlab factory factory-techlab factory-reactor barracks barracks-techlab barracks-reactor))
         (set-canary-bldg-hp! b 0.0)]
        [else (void)]))
    (spawn-bldg! w 1 'orbital-command 56.5 34.5 #:ready? #t)
    (for ([g (in-list (filter (lambda (r) (and (eq? (canary-resource-kind r) 'geyser) (<= (canary-resource-base-idx r) 1)))
                              (canary-world-resources w)))])
      (unless (for/or ([b (in-list (canary-world-buildings w))])
                (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0) (eq? (canary-bldg-type b) 'refinery)
                     (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) (canary-resource-x g) (canary-resource-y g)) 3.0)))
        (spawn-bldg! w 1 'refinery (canary-resource-x g) (canary-resource-y g) #:ready? #t)))
    (for ([k (in-range 12)]) (spawn-bldg! w 1 'supply-depot-lowered (+ 19.0 (* 2.0 k)) 21.5 #:ready? #t))
    (define rx1 (spawn-bldg! w 1 'barracks 36.0 30.0 #:ready? #t))
    (define brx1 (spawn-bldg! w 1 'barracks-reactor 38.5 29.5 #:ready? #t))
    (set-canary-bldg-addon-tag! rx1 (canary-bldg-tag brx1)) (set-canary-bldg-addon-kind! rx1 'reactor)
    (define fc1 (spawn-bldg! w 1 'factory 36.0 26.0 #:ready? #t))
    (define ftl1 (spawn-bldg! w 1 'factory-techlab 38.5 25.5 #:ready? #t))
    (set-canary-bldg-addon-tag! fc1 (canary-bldg-tag ftl1)) (set-canary-bldg-addon-kind! fc1 'techlab)
    ;; Bare Starport #1 (needs Starport Reactor) + Starport #2 w/ Reactor ready for Viking production
    (spawn-bldg! w 1 'starport 30.0 26.0 #:ready? #t)
    (define sp2 (spawn-bldg! w 1 'starport 30.0 30.0 #:ready? #t))
    (define srx2 (spawn-bldg! w 1 'starport-reactor 32.5 29.5 #:ready? #t))
    (set-canary-bldg-addon-tag! sp2 (canary-bldg-tag srx2)) (set-canary-bldg-addon-kind! sp2 'reactor)
    (define cur-w (count (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0) (eq? (canary-unit-type u) 'scv)))
                         (canary-world-units w)))
    (for ([_ (in-range (max 0 (- 38 cur-w)))]) (spawn-unit! w 1 'scv 54.0 33.0))
    (script-w40-clear-combat-units! w)
    (for ([i (in-range 10)]) (spawn-unit! w 1 'marine (+ 46.0 (* 0.35 (modulo i 5))) (+ 34.0 (* 0.35 (quotient i 5)))))
    (for ([i (in-range 4)]) (spawn-unit! w 1 'siege-tank (+ 47.0 (* 0.6 i)) 36.0))
    (for ([i (in-range 2)]) (spawn-unit! w 1 'viking-fighter (+ 47.0 (* 0.6 i)) 37.5))
    (define mst (rt-macro-engine-state (canary-world-runtime w)))
    (when (macro-engine-state? mst) (set-macro-engine-state-bo-handoff-active?! mst #t))
    ;; Distant TvT enemy Tank + 9 Viking + 6 Liberator army (>60t away, home unbreached!)
    (for ([i (in-range 4)])
      (define etk (spawn-unit! w 2 'siege-tank-sieged (+ 126.0 (* 0.8 i)) 126.0 #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag etk) (+ frame 2000)))
    (for ([i (in-range 9)])
      (define evk (spawn-unit! w 2 'viking-fighter (+ 125.0 (* 0.5 (modulo i 3))) (+ 127.0 (* 0.5 (quotient i 3))) #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag evk) (+ frame 2000)))
    (for ([i (in-range 6)])
      (define elb (spawn-unit! w 2 'liberator (+ 128.0 (* 0.6 (modulo i 3))) (+ 128.0 (* 0.6 (quotient i 3))) #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag elb) (+ frame 2000)))
    (set-canary-world-minerals! w 1200) (set-canary-world-gas! w 650)
    (hash-set! sst 'w48-watch-tvt-air-3cc #t))
  (when (hash-ref sst 'w48-watch-tvt-air-3cc #f)
    (set-canary-world-minerals! w (max 850 (canary-world-minerals w)))
    (set-canary-world-gas! w (max 450 (canary-world-gas w)))))

(define (script-w48-scen36-tvz! w sst frame sec)
  ;; Window A (325s..365s): W48-OPEN-3 (#5185875) Terran 3-base vs heavy Roach/Hydra scales to 2nd/3rd Factory
  (when (fire-once? sst 'w48-s36-tvz-init sec 325.0)
    (for ([b (in-list (canary-world-buildings w))] #:when (= (canary-bldg-owner b) 1))
      (cond
        [(and (memq (canary-bldg-type b) '(command-center orbital-command))
              (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) 32.5 32.5) 8.0))
         (set-canary-bldg-type! b 'orbital-command) (set-canary-bldg-build-progress! b 1.0)]
        [(memq (canary-bldg-type b) '(factory factory-techlab factory-reactor starport starport-reactor starport-techlab barracks barracks-techlab barracks-reactor))
         (set-canary-bldg-hp! b 0.0)]
        [else (void)]))
    (for ([pt (in-list '((56.5 . 34.5) (38.5 . 66.5)))])
      (unless (for/or ([b (in-list (canary-world-buildings w))])
                (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                     (memq (canary-bldg-type b) '(command-center orbital-command planetary-fortress))
                     (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) (car pt) (cdr pt)) 8.0)))
        (spawn-bldg! w 1 'orbital-command (car pt) (cdr pt) #:ready? #t)))
    (for ([g (in-list (filter (lambda (r) (and (eq? (canary-resource-kind r) 'geyser) (<= (canary-resource-base-idx r) 2)))
                              (canary-world-resources w)))])
      (unless (for/or ([b (in-list (canary-world-buildings w))])
                (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0) (eq? (canary-bldg-type b) 'refinery)
                     (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) (canary-resource-x g) (canary-resource-y g)) 3.0)))
        (spawn-bldg! w 1 'refinery (canary-resource-x g) (canary-resource-y g) #:ready? #t)))
    (for ([k (in-range 14)]) (spawn-bldg! w 1 'supply-depot-lowered (+ 19.0 (* 1.9 k)) 21.5 #:ready? #t))
    (for ([k (in-range 3)])
      (define rx (spawn-bldg! w 1 'barracks (+ 24.0 (* 5.5 k)) 26.5 #:ready? #t))
      (define ad (spawn-bldg! w 1 (if (= k 0) 'barracks-techlab 'barracks-reactor) (+ 26.5 (* 5.5 k)) 26.0 #:ready? #t))
      (set-canary-bldg-addon-tag! rx (canary-bldg-tag ad)) (set-canary-bldg-addon-kind! rx (if (= k 0) 'techlab 'reactor)))
    (define fc1 (spawn-bldg! w 1 'factory 30.0 32.0 #:ready? #t))
    (define ftl1 (spawn-bldg! w 1 'factory-techlab 32.5 31.5 #:ready? #t))
    (set-canary-bldg-addon-tag! fc1 (canary-bldg-tag ftl1)) (set-canary-bldg-addon-kind! fc1 'techlab)
    (define sp1 (spawn-bldg! w 1 'starport 36.0 32.0 #:ready? #t))
    (define srx1 (spawn-bldg! w 1 'starport-reactor 38.5 31.5 #:ready? #t))
    (set-canary-bldg-addon-tag! sp1 (canary-bldg-tag srx1)) (set-canary-bldg-addon-kind! sp1 'reactor)
    (define cur-w (count (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0) (eq? (canary-unit-type u) 'scv)))
                         (canary-world-units w)))
    (for ([_ (in-range (max 0 (- 48 cur-w)))]) (spawn-unit! w 1 'scv 54.0 33.0))
    (script-w40-clear-combat-units! w)
    (for ([i (in-range 14)]) (spawn-unit! w 1 'marine (+ 46.0 (* 0.35 (modulo i 5))) (+ 34.0 (* 0.35 (quotient i 5)))))
    (for ([i (in-range 4)]) (spawn-unit! w 1 'marauder (+ 47.0 (* 0.4 i)) 36.0))
    (for ([i (in-range 2)]) (spawn-unit! w 1 'siege-tank (+ 46.0 (* 0.6 i)) 37.0))
    (define mst (rt-macro-engine-state (canary-world-runtime w)))
    (when (macro-engine-state? mst) (set-macro-engine-state-bo-handoff-active?! mst #t))
    ;; Heavy Zerg Roach/Hydra army (12 Roaches + 10 Hydralisks = 44 supply) -> scales to 2nd/3rd Factory!
    (for ([i (in-range 12)])
      (define rc (spawn-unit! w 2 'roach (+ 124.0 (* 0.5 (modulo i 4))) (+ 124.0 (* 0.5 (quotient i 4))) #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag rc) (+ frame 1600)))
    (for ([i (in-range 10)])
      (define hy (spawn-unit! w 2 'hydralisk (+ 126.0 (* 0.5 (modulo i 5))) (+ 126.0 (* 0.5 (quotient i 5))) #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag hy) (+ frame 1600)))
    (set-canary-world-minerals! w 1400) (set-canary-world-gas! w 700)
    (hash-set! sst 'w48-watch-terran-heavy-fac #t))
  (when (hash-ref sst 'w48-watch-terran-heavy-fac #f)
    (set-canary-world-minerals! w (max 950 (canary-world-minerals w)))
    (set-canary-world-gas! w (max 500 (canary-world-gas w)))))

(define (script-w48-scen36-protoss! w sst frame sec)
  ;; Window A (14s..54s): W48-OPEN-4A (#5186054) Protoss vs confirmed BCs scales to 2-3 Stargates & focus-fires lowest-HP injured BC
  (when (fire-once? sst 'w48-s36-p-antibc sec 14.0)
    (for ([pt (in-list '((56.5 . 34.5) (38.5 . 66.5)))])
      (spawn-bldg! w 1 'nexus (car pt) (cdr pt) #:ready? #t))
    (define assims
      (for/list ([g (in-list (filter (lambda (r) (and (eq? (canary-resource-kind r) 'geyser) (<= (canary-resource-base-idx r) 2)))
                                     (canary-world-resources w)))])
        (spawn-bldg! w 1 'assimilator (canary-resource-x g) (canary-resource-y g) #:ready? #t)))
    (for ([k (in-range 12)]) (spawn-bldg! w 1 'pylon (+ 19.0 (* 2.0 k)) 21.5 #:ready? #t))
    (for ([pt (in-list '((35.5 . 30.0) (39.5 . 30.0) (35.5 . 26.5) (39.5 . 26.5) (54.0 . 38.0) (60.0 . 38.0)))])
      (spawn-bldg! w 1 'pylon (car pt) (cdr pt) #:ready? #t))
    (for ([ts (in-list '((cybernetics-core 34.5 28.5) (stargate 37.5 28.5)
                         (gateway 34.5 31.5) (gateway 37.5 31.5) (gateway 40.5 31.5) (gateway 40.5 28.5)))])
      (spawn-bldg! w 1 (first ts) (second ts) (third ts) #:ready? #t))
    (define cur-p (count (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0) (eq? (canary-unit-type u) 'probe)))
                         (canary-world-units w)))
    (for ([i (in-range (max 0 (- 48 cur-p)))])
      (if (and (< i 12) (pair? assims))
          (let ([as (list-ref assims (modulo i (length assims)))])
            (spawn-unit! w 1 'probe (canary-bldg-x as) (canary-bldg-y as) #:order-ab 3666 #:order-tgt (canary-bldg-tag as)))
          (spawn-unit! w 1 'probe 55.0 33.0)))
    (define mst (rt-macro-engine-state (canary-world-runtime w)))
    (when (macro-engine-state? mst) (set-macro-engine-state-bo-handoff-active?! mst #t))
    (script-w40-clear-combat-units! w)
    ;; Confirmed 3 Battlecruisers scouted at (118, 118) -> immediately scales Protoss to 2-3 Stargates + Fleet Beacon!
    (for ([i (in-range 6)])
      (define sk (spawn-unit! w 1 'stalker 80.0 (+ 79.0 (* 0.35 i))))
      (set-canary-unit-max-hp! sk 400.0) (set-canary-unit-hp! sk 400.0))
    (for ([i (in-range 3)])
      (define vr (spawn-unit! w 1 'void-ray 80.5 (+ 79.2 (* 0.45 i))))
      (set-canary-unit-max-hp! vr 500.0) (set-canary-unit-hp! vr 500.0))
    (define bc1 (spawn-unit! w 2 'battlecruiser 117.5 117.5 #:order-ab 18))
    (define bc2 (spawn-unit! w 2 'battlecruiser 118.2 118.0 #:order-ab 18))
    (define bc3 (spawn-unit! w 2 'battlecruiser 118.8 117.2 #:order-ab 18))
    (set-canary-unit-max-hp! bc1 550.0) (set-canary-unit-hp! bc1 550.0)
    (set-canary-unit-max-hp! bc2 550.0) (set-canary-unit-hp! bc2 210.0)
    (set-canary-unit-max-hp! bc3 550.0) (set-canary-unit-hp! bc3 550.0)
    (for ([eb (in-list (list bc1 bc2 bc3))])
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag eb) (+ frame 1200)))
    (hash-set! sst 'w48-bc-tags (list (canary-unit-tag bc1) (canary-unit-tag bc2) (canary-unit-tag bc3)))
    (hash-set! sst 'w48-injured-bc-tag (canary-unit-tag bc2))
    (set-canary-world-minerals! w 1600) (set-canary-world-gas! w 900)
    (hash-set! sst 'w48-watch-protoss-anti-bc #t))
  ;; At 38s: 3 Battlecruisers Tactical-Jump onto our Stalker + Void Ray AA cohort at (80, 80) -> focus-fires injured BC #2!
  (when (fire-once? sst 'w48-s36-p-bc-jump sec 38.0)
    (for ([u (in-list (canary-world-units w))]
          #:when (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0)
                      (memq (canary-unit-type u) '(stalker void-ray))))
      (set-canary-unit-x! u 80.0) (set-canary-unit-y! u 79.8))
    (for ([bt (in-list (hash-ref sst 'w48-bc-tags '()))] [idx (in-naturals 0)])
      (define eb (findf (lambda (u) (= (canary-unit-tag u) bt)) (canary-world-units w)))
      (when eb
        (set-canary-unit-x! eb (+ 84.5 (* 0.6 idx)))
        (set-canary-unit-y! eb (+ 79.5 (* 0.3 idx)))
        (when (= idx 1) (set-canary-unit-hp! eb 210.0)))))
  (when (and (hash-ref sst 'w48-watch-protoss-anti-bc #f) (< sec 54.0))
    (set-canary-world-minerals! w (max 1100 (canary-world-minerals w)))
    (set-canary-world-gas! w (max 650 (canary-world-gas w)))
    ;; Keep injured BC #2 alive at 210 HP during focus window so repeated focus batches are observable cleanly
    (define ibc (findf (lambda (u) (= (canary-unit-tag u) (hash-ref sst 'w48-injured-bc-tag -1))) (canary-world-units w)))
    (when (and ibc (> (canary-unit-hp ibc) 0.0) (< (canary-unit-hp ibc) 160.0))
      (set-canary-unit-hp! ibc 210.0)))
  ;; Window B (58s..108s): W48-OPEN-4B (#5185911) 0 sav=archon deadlock, sub-parity Tank-line standoff, & >=40e Storm HT preservation
  (when (fire-once? sst 'w48-s36-p-tank-ht sec 58.0)
    (hash-set! sst 'w48-watch-protoss-anti-bc #f)
    (hash-set! sst 'w48-s36-antibc-stargates-total
               (count (lambda (b) (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                                       (eq? (canary-bldg-type b) 'stargate)))
                      (canary-world-buildings w)))
    (script-w40-clear-combat-units! w)
    (unless (ally-has-prereq? w 'twilight-council) (spawn-bldg! w 1 'twilight-council 31.5 28.5 #:ready? #t))
    (unless (ally-has-prereq? w 'templar-archive) (spawn-bldg! w 1 'templar-archive 31.5 31.5 #:ready? #t))
    (unless (ally-has-prereq? w 'robotics-facility) (spawn-bldg! w 1 'robotics-facility 28.5 31.5 #:ready? #t))
    (set-canary-world-researched-upgrades! w '(warp-gate-research blink charge psi-storm))
    ;; Sub-parity ground army (8 Stalkers + 6 Zealots + 2 Immortals) + 2 healthy 50e Storm HTs facing 8 Sieged Tanks + 6 Marauders
    (for ([i (in-range 8)]) (spawn-unit! w 1 'stalker (+ 99.0 (* 0.35 (modulo i 4))) (+ 99.5 (* 0.35 (quotient i 4)))))
    (for ([i (in-range 6)]) (spawn-unit! w 1 'zealot (+ 100.0 (* 0.35 (modulo i 3))) (+ 100.0 (* 0.35 (quotient i 3)))))
    (for ([i (in-range 2)]) (spawn-unit! w 1 'immortal (+ 98.5 (* 0.5 i)) 100.0))
    (for ([hy (in-list '(99.5 100.5))])
      (define ht (spawn-unit! w 1 'high-templar 95.5 hy))
      (set-canary-unit-energy! ht 50.0))
    (for ([i (in-range 8)])
      (define etk (spawn-unit! w 2 'siege-tank-sieged (+ 117.5 (* 0.8 (modulo i 4))) (+ 98.5 (* 1.0 (quotient i 4))) #:order-ab 18))
      (set-canary-unit-max-hp! etk 700.0) (set-canary-unit-hp! etk 700.0)
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag etk) (+ frame 1600)))
    (for ([i (in-range 6)])
      (define emr (spawn-unit! w 2 'marauder (+ 115.5 (* 0.5 (modulo i 3))) (+ 99.0 (* 0.6 (quotient i 3))) #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag emr) (+ frame 1600)))
    (define ecc (spawn-bldg! w 2 'command-center 121.5 100.0 #:ready? #t))
    (set-canary-bldg-ever-seen-by-ally?! ecc #t)
    (set-canary-world-minerals! w 140) (set-canary-world-gas! w 40)
    (hash-set! sst 'w48-watch-protoss-tank-ht #t)))

(define (script-w49-scen37! w sst frame sec)
  (case (canary-world-subrun-id w)
    [(zerg_w49_early_12probe_rush_still_triggers)
     (when (fire-once? sst 'w49-s37-real-wr sec 65.0)
       (script-w40-clear-combat-units! w)
       (define cur-d (count (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0) (eq? (canary-unit-type u) 'drone)))
                            (canary-world-units w)))
       (for ([_ (in-range (max 0 (- 14 cur-d)))]) (spawn-unit! w 1 'drone 31.5 32.0))
       (for ([i (in-range 12)])
         (spawn-unit! w 2 'probe (+ 35.5 (* 0.35 (modulo i 4))) (+ 33.5 (* 0.35 (quotient i 4)))
                      #:order-ab 23 #:order-tx 32.5 #:order-ty 32.5))
       (hash-set! sst 'w49-watch-real-wr #t))]
    [(zerg_w49_proxy_pf_no_wr_and_anti_pf_discipline)
     ;; Window A (366s = f=8198 .. 402s): W49-OPEN-1 (#5186380) proxy PF + 6 repairing SCVs at 6:06
     ;; NEVER triggers defend-worker-rush; Zerg favors Ravager/Roach/Lurker over Zergling/Baneling
     (when (fire-once? sst 'w49-s37-pf-init sec 366.0)
       (for ([b (in-list (canary-world-buildings w))] #:when (= (canary-bldg-owner b) 1))
         (cond
           [(and (memq (canary-bldg-type b) '(hatchery lair hive))
                 (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) 32.5 32.5) 8.0))
            (set-canary-bldg-type! b 'lair) (set-canary-bldg-max-hp! b 2000.0) (set-canary-bldg-hp! b 2000.0)]
           [(and (memq (canary-bldg-type b) '(hatchery lair hive))
                 (> (dist2d (canary-bldg-x b) (canary-bldg-y b) 56.5 34.5) 8.0))
            (set-canary-bldg-hp! b 0.0)]
           [else (void)]))
       (unless (for/or ([b (in-list (canary-world-buildings w))])
                 (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                      (memq (canary-bldg-type b) '(hatchery lair hive))
                      (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) 56.5 34.5) 8.0)))
         (spawn-bldg! w 1 'hatchery 56.5 34.5 #:ready? #t))
       (for ([g (in-list (filter (lambda (r) (and (eq? (canary-resource-kind r) 'geyser) (<= (canary-resource-base-idx r) 1)))
                                 (canary-world-resources w)))])
         (unless (for/or ([b (in-list (canary-world-buildings w))])
                   (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0) (eq? (canary-bldg-type b) 'extractor)
                        (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) (canary-resource-x g) (canary-resource-y g)) 3.0)))
           (spawn-bldg! w 1 'extractor (canary-resource-x g) (canary-resource-y g) #:ready? #t)))
       (for ([ts (in-list '((spawning-pool 29.0 35.0) (roach-warren 29.0 31.0) (baneling-nest 32.0 28.0)
                            (hydralisk-den 35.0 28.0) (lurker-den 38.0 28.0)
                            (evolution-chamber 26.0 31.0) (evolution-chamber 26.0 35.0)))])
         (unless (ally-has-prereq? w (first ts))
           (spawn-bldg! w 1 (first ts) (second ts) (third ts) #:ready? #t)))
       (for ([_ (in-range 12)]) (spawn-unit! w 1 'overlord 30.0 30.0))
       (define cur-d (count (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0) (eq? (canary-unit-type u) 'drone)))
                            (canary-world-units w)))
       (for ([i (in-range (max 0 (- 48 cur-d)))])
         (define pt (if (< i 18) '(31.5 . 31.5) '(55.0 . 33.5)))
         (spawn-unit! w 1 'drone (car pt) (cdr pt)))
       (script-w40-clear-combat-units! w)
       (for ([i (in-range 4)]) (spawn-unit! w 1 'queen (+ 35.0 (* 0.5 i)) 34.0))
       (for ([i (in-range 4)]) (spawn-unit! w 1 'roach (+ 47.0 (* 0.5 i)) 34.5))
       (for ([i (in-range 6)]) (spawn-unit! w 1 'zergling (+ 45.0 (* 0.35 i)) 36.0))
       (for ([k (in-range 6)]) (spawn-unit! w 1 'larva (+ 31.0 (* 0.4 k)) 30.0))
       (set-canary-world-researched-upgrades! w '(metabolic-boost))
       (define mst (rt-macro-engine-state (canary-world-runtime w)))
       (when (macro-engine-state? mst) (set-macro-engine-state-bo-handoff-active?! mst #t))
       ;; Enemy proxy PF + 6 repairing SCVs within 16t of Natural (< 30t!)
       (define epf (spawn-bldg! w 2 'planetary-fortress 72.0 34.5 #:ready? #t))
       (set-canary-bldg-ever-seen-by-ally?! epf #t)
       (define epf2 (spawn-bldg! w 2 'planetary-fortress 143.5 165.5 #:ready? #t))
       (set-canary-bldg-ever-seen-by-ally?! epf2 #t)
       (for ([i (in-range 6)])
         (define escv (spawn-unit! w 2 'scv (+ 70.0 (* 0.4 (modulo i 3))) (+ 33.5 (* 0.5 (quotient i 3))) #:order-ab 18))
         (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag escv) (+ frame 1600)))
       (for ([i (in-range 2)])
         (define em (spawn-unit! w 2 'marine (+ 73.5 (* 0.5 i)) 35.0 #:order-ab 18))
         (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag em) (+ frame 1600)))
       (for ([i (in-range 2)])
         (define etk (spawn-unit! w 2 'siege-tank-sieged (+ 142.0 (* 1.0 i)) 164.0 #:order-ab 18))
         (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag etk) (+ frame 1600)))
       (set-canary-world-minerals! w 560) (set-canary-world-gas! w 340)
       (hash-set! sst 'w49-watch-pf-no-wr-and-comp #t))
     (when (and (hash-ref sst 'w49-watch-pf-no-wr-and-comp #f) (< sec 402.0))
       (set-canary-world-minerals! w (max 460 (canary-world-minerals w)))
       (set-canary-world-gas! w (max 260 (canary-world-gas w))))
     ;; Window B (404s..430s): Pure melee Ling/Bane cohort does NOT suicide-charge enemy Planetary Fortress
     (when (fire-once? sst 'w49-s37-pf-melee sec 404.0)
       (hash-set! sst 'w49-watch-pf-no-wr-and-comp #f)
       (script-w40-clear-combat-units! w)
       (for ([eb (in-list (canary-world-buildings w))] #:when (= (canary-bldg-owner eb) 2))
         (set-canary-bldg-hp! eb 0.0))
       (define epf-m (spawn-bldg! w 2 'planetary-fortress 120.0 100.0 #:ready? #t))
       (set-canary-bldg-ever-seen-by-ally?! epf-m #t)
       (for ([i (in-range 6)])
         (define escv (spawn-unit! w 2 'scv (+ 121.0 (* 0.3 (modulo i 3))) (+ 99.5 (* 0.4 (quotient i 3))) #:order-ab 18))
         (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag escv) (+ frame 1200)))
       (for ([i (in-range 16)])
         (spawn-unit! w 1 'zergling (+ 105.5 (* 0.35 (modulo i 4))) (+ 99.5 (* 0.35 (quotient i 4)))))
       (for ([i (in-range 4)])
         (spawn-unit! w 1 'baneling (+ 104.5 (* 0.4 i)) 100.0))
       (hash-set! sst 'w49-watch-pf-melee-guard #t))]
    [(terran_w49_winning_endgame_sweep_progress)
     ;; Natural clock (20s..114s, 94s window): 199-sup winning Terran with 0 visible enemies for >= 25s
     (when (fire-once? sst 'w49-s37-sweep-init sec 20.0)
       (hash-set! sst 'extra-expansion-pads (cons '(34.0 . 74.0) ENEMY-BASE-SITES))
       ;; Remove ALL enemy units and buildings so 0 enemies are visible for the entire 94s window
       (for ([eu (in-list (canary-world-units w))] #:when (= (canary-unit-owner eu) 2))
         (set-canary-unit-hp! eu 0.0))
       (for ([eb (in-list (canary-world-buildings w))] #:when (= (canary-bldg-owner eb) 2))
         (set-canary-bldg-hp! eb 0.0))
       (for ([b (in-list (canary-world-buildings w))] #:when (= (canary-bldg-owner b) 1))
         (when (and (memq (canary-bldg-type b) '(command-center orbital-command))
                    (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) 32.5 32.5) 8.0))
           (set-canary-bldg-type! b 'orbital-command) (set-canary-bldg-build-progress! b 1.0)))
       (for ([pt (in-list (take (cdr PLAYER-BASE-SITES) 3))])
         (spawn-bldg! w 1 'orbital-command (car pt) (cdr pt) #:ready? #t))
       (for ([k (in-range 20)])
         (spawn-bldg! w 1 'supply-depot-lowered (+ 18.0 (* 1.3 k)) 20.5 #:ready? #t))
       (for ([i (in-range 4)]) (spawn-bldg! w 1 'barracks (+ 26.0 (* 3.2 i)) 25.0 #:ready? #t))
       (for ([i (in-range 2)]) (spawn-bldg! w 1 'factory (+ 26.0 (* 3.5 i)) 29.0 #:ready? #t))
       (spawn-bldg! w 1 'starport 35.0 29.0 #:ready? #t)
       (define cur-w (count (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0) (eq? (canary-unit-type u) 'scv)))
                            (canary-world-units w)))
       (for ([i (in-range (max 0 (- 58 cur-w)))])
         (define pt (list-ref (take PLAYER-BASE-SITES 4) (modulo i 4)))
         (spawn-unit! w 1 'scv (+ (car pt) 1.0) (+ (cdr pt) 1.0)))
       (script-w40-clear-combat-units! w)
       ;; 58 SCVs + 30 Marauders (60) + 30 Marines (30) + 10 Tanks (30) + 4 Medivacs (8) + 6 Vikings (12) = 198..199 sup!
       (for ([i (in-range 30)])
         (spawn-unit! w 1 'marauder (+ 132.0 (* 0.35 (modulo i 6))) (+ 158.0 (* 0.35 (quotient i 6)))))
       (for ([i (in-range 30)])
         (spawn-unit! w 1 'marine (+ 135.0 (* 0.35 (modulo i 6))) (+ 158.0 (* 0.35 (quotient i 6)))))
       (for ([i (in-range 10)])
         (spawn-unit! w 1 'siege-tank (+ 132.0 (* 0.6 (modulo i 5))) (+ 161.0 (* 0.6 (quotient i 5)))))
       (for ([i (in-range 4)])
         (spawn-unit! w 1 'medivac (+ 133.5 (* 0.6 i)) 160.0))
       (for ([i (in-range 6)])
         (spawn-unit! w 1 'viking-fighter (+ 134.0 (* 0.5 i)) 162.5))
       (define mst (rt-macro-engine-state (canary-world-runtime w)))
       (when (macro-engine-state? mst) (set-macro-engine-state-bo-handoff-active?! mst #t))
       (set-canary-world-minerals! w 1800) (set-canary-world-gas! w 900)
       (hash-set! sst 'w49-s37-sweep-active-wps (mutable-set))
       (hash-set! sst 'w49-s37-sweep-atk23-targets (mutable-set))
       (hash-set! sst 'w49-watch-endgame-sweep #t))]
    [else (void)]))

(define (script-w49-scen38! w sst frame sec)
  (case (canary-world-subrun-id w)
    [(protoss_w49_midgame_tech_floor_and_pvp_robobay)
     (script-w49-scen38-protoss! w sst frame sec)]
    [(zerg_w49_midgame_zero_blind_spores_tech_cap_and_runby_muster)
     (script-w49-scen38-zerg! w sst frame sec)]
    [(terran_w49_tvz_3rd_cc_unbreached)
     (script-w49-scen38-tvz-3cc! w sst frame sec)]
    [(terran_w49_ghost_no_sav_deadlock)
     (script-w49-scen38-ghost! w sst frame sec)]
    [else (void)]))

(define (script-w49-scen38-protoss! w sst frame sec)
  ;; Window A (natural 444s = 7:24 .. 466s): W49-OPEN-2 (#5186614) Protoss at 7:25 w/ thin 14-sup army
  ;; holds 4th Nexus & builds Gateways toward >= 6 instead of adding Stargate!
  (when (fire-once? sst 'w49-s38-p-thin sec 444.0)
    (for ([b (in-list (canary-world-buildings w))] #:when (= (canary-bldg-owner b) 1))
      (when (memq (canary-bldg-type b) '(nexus gateway warp-gate stargate robotics-facility robotics-bay twilight-council forge fleet-beacon templar-archive dark-shrine))
        (unless (and (eq? (canary-bldg-type b) 'nexus)
                     (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) 32.5 32.5) 8.0))
          (set-canary-bldg-hp! b 0.0))))
    (for ([pt (in-list '((56.5 . 34.5) (38.5 . 66.5)))])
      (spawn-bldg! w 1 'nexus (car pt) (cdr pt) #:ready? #t))
    (for ([g (in-list (filter (lambda (r) (and (eq? (canary-resource-kind r) 'geyser) (<= (canary-resource-base-idx r) 1)))
                              (canary-world-resources w)))])
      (unless (for/or ([b (in-list (canary-world-buildings w))])
                (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0) (eq? (canary-bldg-type b) 'assimilator)
                     (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) (canary-resource-x g) (canary-resource-y g)) 3.0)))
        (spawn-bldg! w 1 'assimilator (canary-resource-x g) (canary-resource-y g) #:ready? #t)))
    (for ([pt (in-list '((24.0 . 24.0) (28.0 . 24.0) (32.0 . 24.0) (36.0 . 24.0)
                         (24.0 . 29.0) (38.0 . 29.0) (52.0 . 30.0) (58.0 . 30.0) (35.0 . 62.0)))])
      (spawn-bldg! w 1 'pylon (car pt) (cdr pt) #:ready? #t))
    (for ([ts (in-list '((warp-gate 25.0 26.5) (warp-gate 28.0 26.5) (warp-gate 31.0 26.5) (warp-gate 34.0 26.5)
                         (cybernetics-core 36.5 26.5) (twilight-council 25.0 21.5)
                         (robotics-facility 28.5 21.5) (robotics-bay 32.0 21.5) (forge 35.5 21.5)))])
      (unless (and (eq? (first ts) 'cybernetics-core) (ally-has-prereq? w 'cybernetics-core))
        (spawn-bldg! w 1 (first ts) (second ts) (third ts) #:ready? #t)))
    (set-canary-world-researched-upgrades! w '(warp-gate-research))
    (define cur-p (count (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0) (eq? (canary-unit-type u) 'probe)))
                         (canary-world-units w)))
    (for ([i (in-range (max 0 (- 48 cur-p)))])
      (define pt (list-ref (take PLAYER-BASE-SITES 3) (modulo i 3)))
      (spawn-unit! w 1 'probe (+ (car pt) 1.0) (+ (cdr pt) 1.0)))
    (script-w40-clear-combat-units! w)
    ;; Thin army: 5 Stalkers + 1 Immortal = 14 combat supply
    (for ([i (in-range 5)]) (spawn-unit! w 1 'stalker (+ 46.0 (* 0.5 i)) 35.0))
    (spawn-unit! w 1 'immortal 48.5 35.5)
    (define mst (rt-macro-engine-state (canary-world-runtime w)))
    (when (macro-engine-state? mst) (set-macro-engine-state-bo-handoff-active?! mst #t))
    ;; Enemy Protoss 3-base ground army (0 air, strong ground) revealed far away
    (for ([pt (in-list '((143.5 . 165.5) (161.5 . 133.5)))])
      (define enx (spawn-bldg! w 2 'nexus (car pt) (cdr pt) #:ready? #t))
      (set-canary-bldg-ever-seen-by-ally?! enx #t))
    (for ([i (in-range 6)])
      (define egw (spawn-bldg! w 2 'gateway (+ 152.0 (* 1.5 (modulo i 3))) (+ 152.0 (* 1.5 (quotient i 3))) #:ready? #t))
      (set-canary-bldg-ever-seen-by-ally?! egw #t))
    (define erb (spawn-bldg! w 2 'robotics-facility 158.0 154.0 #:ready? #t))
    (set-canary-bldg-ever-seen-by-ally?! erb #t)
    (for ([i (in-range 10)])
      (define es (spawn-unit! w 2 'stalker (+ 142.0 (* 0.45 (modulo i 5))) (+ 142.0 (* 0.45 (quotient i 5))) #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag es) (+ frame 2400)))
    (for ([i (in-range 6)])
      (define ez (spawn-unit! w 2 'zealot (+ 145.0 (* 0.4 i)) 144.0 #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag ez) (+ frame 2400)))
    (for ([i (in-range 3)])
      (define ei (spawn-unit! w 2 'immortal (+ 144.0 (* 0.7 i)) 146.0 #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag ei) (+ frame 2400)))
    (set-canary-world-minerals! w 560) (set-canary-world-gas! w 240)
    (hash-set! sst 'w49-watch-p-thin-4th-and-gw #t))
  (when (and (hash-ref sst 'w49-watch-p-thin-4th-and-gw #f) (< sec 465.0))
    (set-canary-world-minerals! w (min 640 (max 500 (canary-world-minerals w))))
    (set-canary-world-gas! w (min 280 (max 180 (canary-world-gas w)))))
  ;; Window B (467s..492s): W49-OPEN-2 (#5185648) PvP midgame boosts RoboBay splash (Colossus/Disruptor)
  (when (fire-once? sst 'w49-s38-pvp-robobay sec 467.0)
    (hash-set! sst 'w49-watch-p-thin-4th-and-gw #f)
    (for ([b (in-list (canary-world-buildings w))]
          #:when (and (= (canary-bldg-owner b) 1) (eq? (canary-bldg-type b) 'robotics-bay)))
      (set-canary-bldg-hp! b 0.0))
    ;; Ensure >= 6 Gateways/WarpGates + healthy frontline army (46 sup) so RoboBay splash commits cleanly!
    (spawn-bldg! w 1 'warp-gate 53.0 31.0 #:ready? #t)
    (spawn-bldg! w 1 'warp-gate 56.5 31.0 #:ready? #t)
    (for ([i (in-range 6)]) (spawn-unit! w 1 'stalker (+ 47.0 (* 0.4 i)) 36.0))
    (for ([i (in-range 6)]) (spawn-unit! w 1 'zealot (+ 49.0 (* 0.4 i)) 36.5))
    (for ([i (in-range 3)]) (spawn-unit! w 1 'immortal (+ 48.0 (* 0.6 i)) 37.5))
    (for ([i (in-range 2)]) (spawn-unit! w 1 'archon (+ 50.0 (* 0.8 i)) 37.5))
    (set-canary-world-researched-upgrades! w '(warp-gate-research blink charge))
    (set-canary-world-minerals! w 560) (set-canary-world-gas! w 360)
    (hash-set! sst 'w49-watch-pvp-robobay #t))
  (when (hash-ref sst 'w49-watch-pvp-robobay #f)
    (set-canary-world-minerals! w (max 480 (canary-world-minerals w)))
    (set-canary-world-gas! w (max 280 (canary-world-gas w)))))

(define (script-w49-scen38-zerg! w sst frame sec)
  ;; Window A (fast-forward to 387.5s = f=8680 .. 421s): W49-OPEN-2 (#5185910) Zerg at 6:30 w/ thin 24-sup army
  ;; builds 0 blind Spores vs pure ground Terran Tanks+Medivacs, holds 4th Hatch, and avoids multi-tech bloat!
  (when (fire-once? sst 'w49-s38-z-6m30 sec 4.0)
    (set-canary-world-frame! w 8680)
    (hash-set! sst 'extra-expansion-pads ENEMY-BASE-SITES)
    (for ([b (in-list (canary-world-buildings w))] #:when (= (canary-bldg-owner b) 1))
      (when (and (memq (canary-bldg-type b) '(hatchery lair hive))
                 (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) 32.5 32.5) 8.0))
        (set-canary-bldg-type! b 'lair) (set-canary-bldg-max-hp! b 2000.0) (set-canary-bldg-hp! b 2000.0)))
    (for ([pt (in-list '((56.5 . 34.5) (38.5 . 66.5)))])
      (spawn-bldg! w 1 'hatchery (car pt) (cdr pt) #:ready? #t))
    (for ([g (in-list (filter (lambda (r) (and (eq? (canary-resource-kind r) 'geyser) (<= (canary-resource-base-idx r) 1)))
                              (canary-world-resources w)))])
      (spawn-bldg! w 1 'extractor (canary-resource-x g) (canary-resource-y g) #:ready? #t))
    (for ([ts (in-list '((spawning-pool 29.0 35.0) (roach-warren 29.0 31.0) (hydralisk-den 33.0 28.0)))])
      (spawn-bldg! w 1 (first ts) (second ts) (third ts) #:ready? #t))
    (for ([_ (in-range 14)]) (spawn-unit! w 1 'overlord 30.0 30.0))
    (define cur-d (count (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0) (eq? (canary-unit-type u) 'drone)))
                         (canary-world-units w)))
    (for ([i (in-range (max 0 (- 48 cur-d)))])
      (define pt (list-ref (take PLAYER-BASE-SITES 3) (modulo i 3)))
      (spawn-unit! w 1 'drone (+ (car pt) 1.0) (+ (cdr pt) 1.0)))
    (script-w40-clear-combat-units! w)
    (for ([i (in-range 4)]) (spawn-unit! w 1 'queen (+ 35.0 (* 0.5 i)) 34.0))
    (for ([i (in-range 16)]) (spawn-unit! w 1 'zergling (+ 47.0 (* 0.3 (modulo i 4))) (+ 35.0 (* 0.3 (quotient i 4)))))
    (for ([i (in-range 4)]) (spawn-unit! w 1 'roach (+ 49.0 (* 0.5 i)) 35.5))
    (for ([i (in-range 2)]) (spawn-unit! w 1 'hydralisk (+ 49.0 (* 0.5 i)) 37.0))
    (for ([k (in-range 6)]) (spawn-unit! w 1 'larva (+ 31.0 (* 0.4 k)) 30.0))
    (define mst (rt-macro-engine-state (canary-world-runtime w)))
    (when (macro-engine-state? mst) (set-macro-engine-state-bo-handoff-active?! mst #t))
    ;; Pure ground Terran Tanks + Marines + Hellions + 2 healing Medivacs (0 air combat, 0 cloak!)
    (for ([pt (in-list '((143.5 . 165.5) (161.5 . 133.5)))])
      (define ecc (spawn-bldg! w 2 'orbital-command (car pt) (cdr pt) #:ready? #t))
      (set-canary-bldg-ever-seen-by-ally?! ecc #t))
    (for ([i (in-range 4)])
      (define erx (spawn-bldg! w 2 'barracks (+ 152.0 (* 2.0 i)) 156.0 #:ready? #t))
      (set-canary-bldg-ever-seen-by-ally?! erx #t))
    (for ([i (in-range 2)])
      (define efc (spawn-bldg! w 2 'factory (+ 152.0 (* 2.5 i)) 152.0 #:ready? #t))
      (set-canary-bldg-ever-seen-by-ally?! efc #t))
    (define esp (spawn-bldg! w 2 'starport 158.0 152.0 #:ready? #t))
    (set-canary-bldg-ever-seen-by-ally?! esp #t)
    (for ([i (in-range 18)])
      (define em (spawn-unit! w 2 'marine (+ 118.0 (* 0.4 (modulo i 6))) (+ 118.0 (* 0.4 (quotient i 6))) #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag em) (+ 8680 1200)))
    (for ([i (in-range 8)])
      (define eh (spawn-unit! w 2 'hellion (+ 117.0 (* 0.5 (modulo i 4))) (+ 116.5 (* 0.5 (quotient i 4))) #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag eh) (+ 8680 1200)))
    (for ([i (in-range 4)])
      (define etk (spawn-unit! w 2 'siege-tank-sieged (+ 120.5 (* 0.8 i)) 120.0 #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag etk) (+ 8680 1200)))
    (for ([i (in-range 2)])
      (define emv (spawn-unit! w 2 'medivac (+ 119.0 (* 0.8 i)) 119.0 #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag emv) (+ 8680 1200)))
    (set-canary-world-minerals! w 560) (set-canary-world-gas! w 320)
    (hash-set! sst 'w49-watch-z-6m30-no-spore-no-bloat #t))
  (when (and (hash-ref sst 'w49-watch-z-6m30-no-spore-no-bloat #f) (< sec 421.0))
    (set-canary-world-minerals! w (min 620 (max 500 (canary-world-minerals w))))
    (set-canary-world-gas! w (min 360 (max 260 (canary-world-gas w)))))
  ;; Window B (423s..462s, 7:03..7:42 in 5:30-11:30): W49-OPEN-5 midgame >= 34-sup batched CG 2 runby prong
  (when (fire-once? sst 'w49-s38-z-runby sec 423.0)
    (hash-set! sst 'w49-watch-z-6m30-no-spore-no-bloat #f)
    (script-w40-clear-combat-units! w)
    (for ([i (in-range 16)])
      (spawn-unit! w 1 'roach (+ 61.0 (* 0.45 (modulo i 4))) (+ 35.5 (* 0.45 (quotient i 4)))))
    (for ([i (in-range 16)])
      (spawn-unit! w 1 'zergling (+ 63.5 (* 0.35 (modulo i 4))) (+ 37.5 (* 0.35 (quotient i 4)))))
    ;; Guard enemy Natural @(143.5, 165.5) with 10 Marines + 4 Marauders, leave enemy 3rd @(161.5, 133.5) exposed!
    (for ([i (in-range 10)])
      (define em (spawn-unit! w 2 'marine (+ 142.0 (* 0.4 (modulo i 5))) (+ 164.0 (* 0.4 (quotient i 5))) #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag em) (+ frame 1200)))
    (for ([i (in-range 4)])
      (define emr (spawn-unit! w 2 'marauder (+ 143.0 (* 0.5 i)) 166.0 #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag emr) (+ frame 1200)))
    ;; Reveal enemy 3rd base directly so OWM confirms enemy-third pad at (161.5, 133.5)
    (paint-vis-circle! (canary-world-explored-bytes w) (canary-world-vis-bytes w) 161.5 133.5 11.0)
    (for ([i (in-range 4)])
      (define escv3 (spawn-unit! w 2 'scv (+ 162.5 (* 0.4 i)) 133.5 #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag escv3) (+ frame 1200)))
    (hash-set! sst 'w49-watch-runby-prong #t))
  ;; Window C (465s..504s): W49-OPEN-5 offensive-rally-muster-hold? holds < 6.0-sup spawns in 'reinforce-staging
  (when (fire-once? sst 'w49-s38-z-rally-muster sec 465.0)
    (hash-set! sst 'w49-watch-runby-prong #f)
    (script-w40-clear-combat-units! w)
    (for ([u (in-list (canary-world-units w))]
          #:when (and (= (canary-unit-owner u) 1) (memq (canary-unit-type u) '(larva egg))))
      (set-canary-unit-hp! u 0.0))
    (define rt (canary-world-runtime w))
    (define teng (rt-tactics-engine-state rt))
    (define sreg (and (tactics-engine-state? teng) (tactics-engine-state-registry teng)))
    (define fwd-tags
      (for/list ([i (in-range 12)])
        (canary-unit-tag (spawn-unit! w 1 'roach (+ 118.0 (* 0.5 (modulo i 4))) (+ 118.0 (* 0.5 (quotient i 4)))))))
    (when sreg
      (for ([t (in-list fwd-tags)]) (hash-set! (squad-registry-tag-owner sreg) t 'main-army))
      (define msq (hash-ref (squad-registry-squads sreg) 'main-army #f))
      (when msq
        (set-squad-record-state! msq 'commit)))
    ;; Fresh < 6.0-sup spawns at home (2 Roaches = 4.0 sup < 6.0; avoids CG 9 ring-recon Zergling pick)
    (define fresh-ts
      (for/list ([i (in-range 2)])
        (canary-unit-tag (spawn-unit! w 1 'roach (+ 49.5 (* 0.6 i)) 34.0))))
    (set-canary-world-minerals! w 40) (set-canary-world-gas! w 10)
    (hash-set! sst 'w49-rally-fresh-tags fresh-ts)
    (hash-set! sst 'w49-watch-rally-muster #t))
  (when (hash-ref sst 'w49-watch-rally-muster #f)
    (set-canary-world-minerals! w (min 40 (canary-world-minerals w)))
    (set-canary-world-gas! w (min 10 (canary-world-gas w)))))

(define (script-w49-scen38-tvz-3cc! w sst frame sec)
  ;; Natural clock (365s = 6:05 .. 424s): W49-OPEN-4 (#5185024) unbreached TvZ Terran at 6:30 commits 3rd CC
  (when (fire-once? sst 'w49-s38-tvz-3cc-init sec 365.0)
    (paint-circle-bytes! (canary-world-explored-bytes w) 38.5 66.5 12.0 1)
    (refresh-visibility-grid! w)
    (for ([b (in-list (canary-world-buildings w))] #:when (= (canary-bldg-owner b) 1))
      (cond
        [(and (memq (canary-bldg-type b) '(command-center orbital-command))
              (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) 32.5 32.5) 8.0))
         (set-canary-bldg-type! b 'orbital-command) (set-canary-bldg-build-progress! b 1.0)]
        [(memq (canary-bldg-type b) '(command-center orbital-command planetary-fortress barracks barracks-techlab barracks-reactor factory factory-techlab factory-reactor starport starport-techlab starport-reactor))
         (set-canary-bldg-hp! b 0.0)]
        [else (void)]))
    (spawn-bldg! w 1 'orbital-command 56.5 34.5 #:ready? #t)
    (for ([g (in-list (filter (lambda (r) (and (eq? (canary-resource-kind r) 'geyser) (<= (canary-resource-base-idx r) 1)))
                              (canary-world-resources w)))])
      (unless (for/or ([b (in-list (canary-world-buildings w))])
                (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0) (eq? (canary-bldg-type b) 'refinery)
                     (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) (canary-resource-x g) (canary-resource-y g)) 3.0)))
        (spawn-bldg! w 1 'refinery (canary-resource-x g) (canary-resource-y g) #:ready? #t)))
    (for ([k (in-range 10)]) (spawn-bldg! w 1 'supply-depot-lowered (+ 19.0 (* 2.0 k)) 21.5 #:ready? #t))
    (define rx1 (spawn-bldg! w 1 'barracks 36.0 30.0 #:ready? #t))
    (define brx1 (spawn-bldg! w 1 'barracks-reactor 38.5 29.5 #:ready? #t))
    (set-canary-bldg-addon-tag! rx1 (canary-bldg-tag brx1)) (set-canary-bldg-addon-kind! rx1 'reactor)
    (define rx2 (spawn-bldg! w 1 'barracks 36.0 26.0 #:ready? #t))
    (define btl2 (spawn-bldg! w 1 'barracks-techlab 38.5 25.5 #:ready? #t))
    (set-canary-bldg-addon-tag! rx2 (canary-bldg-tag btl2)) (set-canary-bldg-addon-kind! rx2 'techlab)
    (define fc1 (spawn-bldg! w 1 'factory 29.5 26.0 #:ready? #t))
    (define ftl1 (spawn-bldg! w 1 'factory-techlab 32.0 25.5 #:ready? #t))
    (set-canary-bldg-addon-tag! fc1 (canary-bldg-tag ftl1)) (set-canary-bldg-addon-kind! fc1 'techlab)
    (spawn-bldg! w 1 'starport 29.5 30.0 #:ready? #t)
    (define cur-w (count (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0) (eq? (canary-unit-type u) 'scv)))
                         (canary-world-units w)))
    (for ([i (in-range (max 0 (- 38 cur-w)))])
      (spawn-unit! w 1 'scv 54.0 34.0))
    (script-w40-clear-combat-units! w)
    (for ([i (in-range 12)]) (spawn-unit! w 1 'marine (+ 49.0 (* 0.35 (modulo i 6))) (+ 34.0 (* 0.35 (quotient i 6)))))
    (for ([i (in-range 2)]) (spawn-unit! w 1 'marauder (+ 51.0 (* 0.6 i)) 35.5))
    (spawn-unit! w 1 'siege-tank 52.5 34.5)
    (define mst (rt-macro-engine-state (canary-world-runtime w)))
    (when (macro-engine-state? mst) (set-macro-engine-state-bo-handoff-active?! mst #t))
    ;; Distant 4-base Zerg (home unbreached!)
    (for ([pt (in-list '((143.5 . 165.5) (161.5 . 133.5) (117.5 . 161.5)))])
      (define eh (spawn-bldg! w 2 'hatchery (car pt) (cdr pt) #:ready? #t))
      (set-canary-bldg-ever-seen-by-ally?! eh #t))
    (for ([i (in-range 4)])
      (define er (spawn-unit! w 2 'roach (+ 132.0 (* 0.6 i)) 124.0 #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag er) (+ frame 1600)))
    (for ([i (in-range 8)])
      (define el (spawn-unit! w 2 'zergling (+ 134.0 (* 0.4 i)) 126.0 #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag el) (+ frame 1600)))
    (set-canary-world-minerals! w 620) (set-canary-world-gas! w 180)
    (hash-set! sst 'w49-watch-tvz-3rd-cc #t))
  (when (hash-ref sst 'w49-watch-tvz-3rd-cc #f)
    (set-canary-world-minerals! w (max 560 (canary-world-minerals w)))))

(define (script-w49-scen38-ghost! w sst frame sec)
  ;; Natural clock (335s .. 395s): W49-OPEN-4 (#5185023) Terran w/ high mineral bank + low gas
  ;; (< 125G Ghost cost) & Ghost Academy NEVER deadlocks sav=ghost and spends minerals immediately!
  (when (fire-once? sst 'w49-s38-ghost-init sec 335.0)
    (for ([b (in-list (canary-world-buildings w))] #:when (= (canary-bldg-owner b) 1))
      (cond
        [(and (memq (canary-bldg-type b) '(command-center orbital-command))
              (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) 32.5 32.5) 8.0))
         (set-canary-bldg-type! b 'orbital-command) (set-canary-bldg-build-progress! b 1.0)]
        [(memq (canary-bldg-type b) '(command-center orbital-command planetary-fortress barracks barracks-techlab barracks-reactor factory factory-techlab factory-reactor starport starport-techlab starport-reactor ghost-academy engineering-bay armory))
         (set-canary-bldg-hp! b 0.0)]
        [else (void)]))
    (for ([pt (in-list '((56.5 . 34.5) (38.5 . 66.5) (82.5 . 38.5)))])
      (spawn-bldg! w 1 'orbital-command (car pt) (cdr pt) #:ready? #t))
    (spawn-bldg! w 1 'planetary-fortress 44.5 96.5 #:ready? #t)
    (for ([g (in-list (filter (lambda (r) (and (eq? (canary-resource-kind r) 'geyser) (<= (canary-resource-base-idx r) 3)))
                              (canary-world-resources w)))])
      (unless (for/or ([b (in-list (canary-world-buildings w))])
                (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0) (eq? (canary-bldg-type b) 'refinery)
                     (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) (canary-resource-x g) (canary-resource-y g)) 3.0)))
        (spawn-bldg! w 1 'refinery (canary-resource-x g) (canary-resource-y g) #:ready? #t)))
    (for ([k (in-range 20)]) (spawn-bldg! w 1 'supply-depot-lowered (+ 18.0 (* 1.3 k)) 20.5 #:ready? #t))
    (for ([i (in-range 5)])
      (define rx (spawn-bldg! w 1 'barracks (+ 24.0 (* 3.2 i)) 24.5 #:ready? #t))
      (define brx (spawn-bldg! w 1 'barracks-reactor (+ 26.5 (* 3.2 i)) 24.0 #:ready? #t))
      (set-canary-bldg-addon-tag! rx (canary-bldg-tag brx)) (set-canary-bldg-addon-kind! rx 'reactor))
    (define rxtl (spawn-bldg! w 1 'barracks 24.0 28.5 #:ready? #t))
    (define btl (spawn-bldg! w 1 'barracks-techlab 26.5 28.0 #:ready? #t))
    (set-canary-bldg-addon-tag! rxtl (canary-bldg-tag btl)) (set-canary-bldg-addon-kind! rxtl 'techlab)
    (for ([i (in-range 2)])
      (define fc (spawn-bldg! w 1 'factory (+ 30.0 (* 3.5 i)) 28.5 #:ready? #t))
      (define ftl (spawn-bldg! w 1 'factory-techlab (+ 32.5 (* 3.5 i)) 28.0 #:ready? #t))
      (set-canary-bldg-addon-tag! fc (canary-bldg-tag ftl)) (set-canary-bldg-addon-kind! fc 'techlab))
    (for ([i (in-range 2)])
      (define sp (spawn-bldg! w 1 'starport (+ 37.5 (* 3.5 i)) 28.5 #:ready? #t))
      (define srx (spawn-bldg! w 1 'starport-reactor (+ 40.0 (* 3.5 i)) 28.0 #:ready? #t))
      (set-canary-bldg-addon-tag! sp (canary-bldg-tag srx)) (set-canary-bldg-addon-kind! sp 'reactor))
    (spawn-bldg! w 1 'ghost-academy 24.0 34.0 #:ready? #t)
    (spawn-bldg! w 1 'engineering-bay 27.5 34.0 #:ready? #t)
    (spawn-bldg! w 1 'engineering-bay 30.5 34.0 #:ready? #t)
    (spawn-bldg! w 1 'armory 33.5 34.0 #:ready? #t)
    (set-canary-world-researched-upgrades!
     w '(stimpack combat-shield concussive-shells terran-infantry-weapons-1 terran-infantry-armor-1))
    (define cur-w (count (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0) (eq? (canary-unit-type u) 'scv)))
                         (canary-world-units w)))
    (for ([i (in-range (max 0 (- 63 cur-w)))])
      (define pt (list-ref (take PLAYER-BASE-SITES 4) (modulo i 4)))
      (spawn-unit! w 1 'scv (+ (car pt) 1.0) (+ (cdr pt) 1.0)))
    (script-w40-clear-combat-units! w)
    (for ([i (in-range 26)]) (spawn-unit! w 1 'marine (+ 62.0 (* 0.35 (modulo i 6))) (+ 36.0 (* 0.35 (quotient i 6)))))
    (for ([i (in-range 8)]) (spawn-unit! w 1 'marauder (+ 65.0 (* 0.4 (modulo i 4))) (+ 36.0 (* 0.4 (quotient i 4)))))
    (for ([i (in-range 4)]) (spawn-unit! w 1 'siege-tank (+ 63.0 (* 0.7 i)) 39.0))
    (for ([i (in-range 4)]) (spawn-unit! w 1 'medivac (+ 63.0 (* 0.7 i)) 40.5))
    (for ([i (in-range 4)]) (spawn-unit! w 1 'viking-fighter (+ 63.0 (* 0.7 i)) 42.0))
    (for ([i (in-range 2)]) (spawn-unit! w 1 'ghost (+ 64.0 (* 0.6 i)) 38.0))
    (define mst (rt-macro-engine-state (canary-world-runtime w)))
    (when (macro-engine-state? mst) (set-macro-engine-state-bo-handoff-active?! mst #t))
    ;; Distant 6-base Zerg w/ Lurkers + Mutas + Roaches + Lings
    (for ([pt (in-list '((143.5 . 165.5) (161.5 . 133.5) (117.5 . 161.5) (155.5 . 103.5)))])
      (define eh (spawn-bldg! w 2 'hatchery (car pt) (cdr pt) #:ready? #t))
      (set-canary-bldg-ever-seen-by-ally?! eh #t))
    (define esp (spawn-bldg! w 2 'spire 164.0 164.0 #:ready? #t))
    (set-canary-bldg-ever-seen-by-ally?! esp #t)
    (define eld (spawn-bldg! w 2 'lurker-den 162.0 162.0 #:ready? #t))
    (set-canary-bldg-ever-seen-by-ally?! eld #t)
    (for ([i (in-range 6)])
      (define elk (spawn-unit! w 2 'lurker-burrowed (+ 136.0 (* 0.8 i)) 136.0 #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag elk) (+ frame 1600)))
    (for ([i (in-range 12)])
      (define emt (spawn-unit! w 2 'mutalisk (+ 138.0 (* 0.5 (modulo i 4))) (+ 138.0 (* 0.5 (quotient i 4))) #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag emt) (+ frame 1600)))
    (for ([i (in-range 10)])
      (define er (spawn-unit! w 2 'roach (+ 135.0 (* 0.5 (modulo i 5))) (+ 134.0 (* 0.5 (quotient i 5))) #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag er) (+ frame 1600)))
    ;; High mineral bank (960M) + sub-Ghost gas (75G < 125G) -> must NOT deadlock sav=ghost!
    (set-canary-world-minerals! w 960) (set-canary-world-gas! w 75)
    (hash-set! sst 'w49-watch-ghost-no-deadlock #t))
  (when (hash-ref sst 'w49-watch-ghost-no-deadlock #f)
    (set-canary-world-minerals! w (max 900 (canary-world-minerals w)))
    (set-canary-world-gas! w (min 85 (canary-world-gas w)))))

(define (script-w50-scen39! w sst frame sec)
  (case (canary-world-subrun-id w)
    [(terran_w50_unclamped_sat_mule_first_and_ring_recon)
     (script-w50-scen39-terran! w sst frame sec)]
    [(zerg_w50_unpressured_drones_and_stacked_inject_priority)
     (script-w50-scen39-zerg! w sst frame sec)]
    [(protoss_w50_unclamped_3b_7m_worker_sat)
     (script-w50-scen39-protoss! w sst frame sec)]
    [else (void)]))

(define (script-w50-scen39-terran! w sst frame sec)
  ;; Natural clock (300.0s = 5:00 .. 346.0s):
  ;; W50-P0-1 unclamped 2-3 base Terran W* >= 42 at 5:00 + W50-P0-2 MULE-first OC budget under
  ;; uphill-scan-reserve? (0 speculative <12m scan drain, priority-0 MULE unclobbered by TRAIN_SCV)
  ;; + W50-P1-4 spare Marine CG 9 shift-queued expansion-ring recon (0 Reaper/Hellion).
  (when (fire-once? sst 'w50-s39-t-defer-ring sec 180.0)
    (define l2s0 (rt-l2-scratch (canary-world-runtime w)))
    (hash-set! l2s0 'v2-last-ring-recon-frame 6720))
  (when (fire-once? sst 'w50-s39-t-init sec 300.0)
    (for ([b (in-list (canary-world-buildings w))] #:when (= (canary-bldg-owner b) 1))
      (cond
        [(and (memq (canary-bldg-type b) '(command-center orbital-command planetary-fortress))
              (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) 32.5 32.5) 8.0))
         (set-canary-bldg-type! b 'orbital-command)
         (set-canary-bldg-max-energy! b 200.0)
         (set-canary-bldg-energy! b 85.0)
         (set-canary-bldg-orders! b '())]
        [else (set-canary-bldg-hp! b 0.0)]))
    (define oc2 (spawn-bldg! w 1 'orbital-command 56.5 34.5 #:ready? #t))
    (set-canary-bldg-max-energy! oc2 200.0)
    (set-canary-bldg-energy! oc2 80.0)
    (define oc3 (spawn-bldg! w 1 'orbital-command 38.5 66.5 #:ready? #t))
    (set-canary-bldg-max-energy! oc3 200.0)
    (set-canary-bldg-energy! oc3 75.0)
    (for ([g (in-list (filter (lambda (r) (and (eq? (canary-resource-kind r) 'geyser) (<= (canary-resource-base-idx r) 1)))
                              (canary-world-resources w)))])
      (spawn-bldg! w 1 'refinery (canary-resource-x g) (canary-resource-y g) #:ready? #t))
    (for ([k (in-range 10)]) (spawn-bldg! w 1 'supply-depot-lowered (+ 19.0 (* 1.6 k)) 21.0 #:ready? #t))
    (for ([i (in-range 2)])
      (define rx (spawn-bldg! w 1 'barracks (+ 25.0 (* 3.2 i)) 25.5 #:ready? #t))
      (define brx (spawn-bldg! w 1 'barracks-reactor (+ 27.5 (* 3.2 i)) 25.0 #:ready? #t))
      (set-canary-bldg-addon-tag! rx (canary-bldg-tag brx)) (set-canary-bldg-addon-kind! rx 'reactor))
    (define fc (spawn-bldg! w 1 'factory 35.0 25.5 #:ready? #t))
    (define ftl (spawn-bldg! w 1 'factory-techlab 37.5 25.0 #:ready? #t))
    (set-canary-bldg-addon-tag! fc (canary-bldg-tag ftl)) (set-canary-bldg-addon-kind! fc 'techlab)
    (spawn-bldg! w 1 'starport 41.0 25.5 #:ready? #t)
    (define cur-w (count (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0) (eq? (canary-unit-type u) 'scv)))
                         (canary-world-units w)))
    (for ([i (in-range (max 0 (- 36 cur-w)))])
      (define pt (list-ref (take PLAYER-BASE-SITES 2) (modulo i 2)))
      (spawn-unit! w 1 'scv (+ (car pt) 1.0) (+ (cdr pt) 1.0)))
    (script-w40-clear-combat-units! w)
    ;; 13 Marines (0 Reaper/Hellion): 1 safe Marine at home (spare CG 9 expansion-ring recon) +
    ;; 12-Marine + 4-Marauder mid-map patrol engaging distant Marauders so batched combat commands dominate FP-8 ratio
    ;; while home stays completely unbreached (>55t away, ally army >> enemy).
    (define m-tags '())
    (let ([mu0 (spawn-unit! w 1 'marine 46.0 34.0)])
      (set! m-tags (cons (canary-unit-tag mu0) m-tags)))
    (define ma-tags '())
    (for ([i (in-range 12)])
      (define mu (spawn-unit! w 1 'marine (+ 86.0 (* 0.35 (modulo i 6))) (+ 86.0 (* 0.35 (quotient i 6)))))
      (set-canary-unit-max-hp! mu 300.0) (set-canary-unit-hp! mu 300.0)
      (set! m-tags (cons (canary-unit-tag mu) m-tags))
      (set! ma-tags (cons (canary-unit-tag mu) ma-tags)))
    (for ([i (in-range 4)])
      (define mr (spawn-unit! w 1 'marauder (+ 87.0 (* 0.4 i)) 88.0))
      (set-canary-unit-max-hp! mr 400.0) (set-canary-unit-hp! mr 400.0)
      (set! ma-tags (cons (canary-unit-tag mr) ma-tags)))
    (define teng39 (rt-tactics-engine-state (canary-world-runtime w)))
    (define sreg39 (and (tactics-engine-state? teng39) (tactics-engine-state-registry teng39)))
    (when sreg39
      (for ([t (in-list ma-tags)]) (hash-set! (squad-registry-tag-owner sreg39) t 'main-army))
      (define ma39 (hash-ref (squad-registry-squads sreg39) 'main-army #f))
      (when ma39 (set-squad-record-state! ma39 'commit)))
    (for ([i (in-range 4)])
      (define emr (spawn-unit! w 2 'marauder (+ 97.0 (* 0.6 i)) 95.0 #:order-ab 18))
      (set-canary-unit-max-hp! emr 125.0) (set-canary-unit-hp! emr 125.0)
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag emr) (+ frame 1600)))
    (paint-vis-circle! (canary-world-explored-bytes w) (canary-world-vis-bytes w) 97.0 95.0 16.0)
    ;; Distant uphill enemy Siege Tank (z=12.0) to exercise uphill-scan-reserve? without breaching home
    (define e-th (spawn-bldg! w 2 'orbital-command 143.5 165.5 #:ready? #t))
    (set-canary-bldg-ever-seen-by-ally?! e-th #t)
    (define etk (spawn-unit! w 2 'siege-tank-sieged 140.0 162.0 #:order-ab 18))
    (set-canary-unit-z! etk 12.0)
    (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag etk) (+ frame 1600))
    (define rt (canary-world-runtime w))
    (define mst (rt-macro-engine-state rt))
    (when (macro-engine-state? mst) (set-macro-engine-state-bo-handoff-active?! mst #t))
    (define l2s (rt-l2-scratch rt))
    (hash-remove! l2s 'v2-last-ring-recon-frame)
    (hash-remove! l2s 'v2-last-ring-recon-eval-frame)
    (hash-remove! l2s 'v2-active-ring-scout-tag)
    (hash-remove! l2s 'v2-active-ring-scout-until-frame)
    (set-canary-world-minerals! w 380) (set-canary-world-gas! w 140)
    (hash-set! sst 'w48-ring-expected-tags m-tags)
    (hash-set! sst 'w48-watch-ring-recon #t)
    (hash-set! sst 'w50-watch-worker-sat #t)
    (hash-set! sst 'w50-watch-mule-first #t))
  (when (fire-once? sst 'w50-s39-t-wave1b sec 306.0)
    (for ([i (in-range 4)])
      (define emr (spawn-unit! w 2 'marauder (+ 99.0 (* 0.6 i)) 97.0 #:order-ab 18))
      (set-canary-unit-max-hp! emr 125.0) (set-canary-unit-hp! emr 125.0)
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag emr) (+ frame 1200)))
    (paint-vis-circle! (canary-world-explored-bytes w) (canary-world-vis-bytes w) 99.0 97.0 16.0))
  (when (fire-once? sst 'w50-s39-t-wave2 sec 314.0)
    (define l2s-w2 (rt-l2-scratch (canary-world-runtime w)))
    (hash-remove! l2s-w2 'v2-last-ring-recon-eval-frame)
    (for ([i (in-range 4)])
      (define emr (spawn-unit! w 2 'marauder (+ 102.0 (* 0.6 i)) 100.0 #:order-ab 18))
      (set-canary-unit-max-hp! emr 125.0) (set-canary-unit-hp! emr 125.0)
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag emr) (+ frame 1200)))
    (paint-vis-circle! (canary-world-explored-bytes w) (canary-world-vis-bytes w) 102.0 100.0 16.0))
  (when (fire-once? sst 'w50-s39-t-wave3 sec 328.0)
    (for ([i (in-range 4)])
      (define emr (spawn-unit! w 2 'marauder (+ 106.0 (* 0.6 i)) 104.0 #:order-ab 18))
      (set-canary-unit-max-hp! emr 125.0) (set-canary-unit-hp! emr 125.0)
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag emr) (+ frame 1200)))
    (paint-vis-circle! (canary-world-explored-bytes w) (canary-world-vis-bytes w) 106.0 104.0 16.0))
  (when (fire-once? sst 'w50-s39-t-wave4 sec 342.0)
    (for ([i (in-range 4)])
      (define emr (spawn-unit! w 2 'marauder (+ 110.0 (* 0.6 i)) 108.0 #:order-ab 18))
      (set-canary-unit-max-hp! emr 125.0) (set-canary-unit-hp! emr 125.0)
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag emr) (+ frame 1200)))
    (paint-vis-circle! (canary-world-explored-bytes w) (canary-world-vis-bytes w) 110.0 108.0 16.0))
  (when (hash-ref sst 'w50-watch-worker-sat #f)
    (set-canary-world-minerals! w (max 280 (canary-world-minerals w)))
    (define live-m-tags
      (map canary-unit-tag
           (filter (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0)
                                    (eq? (canary-unit-type u) 'marine)))
                   (canary-world-units w))))
    (hash-set! sst 'w48-ring-expected-tags live-m-tags)
    (for ([eu (in-list (canary-world-units w))]
          #:when (and (= (canary-unit-owner eu) 2) (> (canary-unit-hp eu) 0.0)
                      (eq? (canary-unit-type eu) 'marauder)))
      (set-canary-unit-hp! eu 125.0))))

(define (script-w50-scen39-zerg! w sst frame sec)
  ;; Window A (fast-forward at 4s to f=6400 = 285.7s .. 308.0s):
  ;; W50-P0-1 unpressured 3b Zerg < 5:30 maintains W* >= 54 and trains Drones instead of cutting at 31.
  ;; Window B (310.0s .. 356.0s):
  ;; W50-P0-3 overdue uninjected Hatchery preempts Creep Tumor glance (1.05 > 0.90), 24t assist Queen,
  ;; and <= 2 stacked inject at >= 50e!
  (when (fire-once? sst 'w50-s39-z-init sec 4.0)
    (set-canary-world-frame! w 6400)
    (for ([b (in-list (canary-world-buildings w))] #:when (= (canary-bldg-owner b) 1))
      (unless (and (memq (canary-bldg-type b) '(hatchery lair hive))
                   (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) 32.5 32.5) 8.0))
        (set-canary-bldg-hp! b 0.0)))
    (spawn-bldg! w 1 'hatchery 56.5 34.5 #:ready? #t)
    (spawn-bldg! w 1 'hatchery 38.5 66.5 #:ready? #t)
    (spawn-bldg! w 1 'spawning-pool 29.0 35.0 #:ready? #t)
    (spawn-bldg! w 1 'roach-warren 29.0 31.0 #:ready? #t)
    (for ([g (in-list (filter (lambda (r) (and (eq? (canary-resource-kind r) 'geyser) (= (canary-resource-base-idx r) 0)))
                              (canary-world-resources w)))])
      (spawn-bldg! w 1 'extractor (canary-resource-x g) (canary-resource-y g) #:ready? #t))
    (for ([_ (in-range 10)]) (spawn-unit! w 1 'overlord 30.0 30.0))
    (define cur-d (count (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0) (eq? (canary-unit-type u) 'drone)))
                         (canary-world-units w)))
    (for ([i (in-range (max 0 (- 32 cur-d)))])
      (define pt (list-ref (take PLAYER-BASE-SITES 3) (modulo i 3)))
      (spawn-unit! w 1 'drone (+ (car pt) 1.0) (+ (cdr pt) 1.0)))
    (script-w40-clear-combat-units! w)
    (for ([i (in-range 4)]) (spawn-unit! w 1 'zergling (+ 45.0 (* 0.35 i)) 35.0))
    (for ([i (in-range 2)]) (spawn-unit! w 1 'roach (+ 47.0 (* 0.5 i)) 35.0))
    ;; Pinned Queens with >= 60e at Main & Nat, plus assist Queen 18t from 3rd Hatchery (<= 24t reach!)
    (define q1 (spawn-unit! w 1 'queen 34.0 33.0)) (set-canary-unit-energy! q1 85.0)
    (define q2 (spawn-unit! w 1 'queen 55.0 35.0)) (set-canary-unit-energy! q2 80.0)
    (define q3 (spawn-unit! w 1 'queen 44.0 52.0)) (set-canary-unit-energy! q3 60.0)
    (for ([k (in-range 6)]) (spawn-unit! w 1 'larva (+ 31.0 (* 0.35 k)) 30.0))
    (for ([k (in-range 4)]) (spawn-unit! w 1 'larva (+ 55.0 (* 0.35 k)) 32.0))
    ;; Ready burrowed Creep Tumor far from Hatcheries so creep wants a glance while Hatcheries are overdue
    (define ct (spawn-bldg! w 1 'creep-tumor-burrowed 66.0 42.0 #:ready? #t))
    (set-canary-bldg-tumor-cd-sec! ct 0.0)
    (refresh-creep-grid! w)
    ;; Distant passive Protoss opponent
    (define enx (spawn-bldg! w 2 'nexus 143.5 165.5 #:ready? #t))
    (set-canary-bldg-ever-seen-by-ally?! enx #t)
    (for ([i (in-range 2)])
      (define es (spawn-unit! w 2 'stalker (+ 144.0 (* 0.8 i)) 134.0 #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag es) (+ 6400 1800)))
    (define mst (rt-macro-engine-state (canary-world-runtime w)))
    (when (macro-engine-state? mst) (set-macro-engine-state-bo-handoff-active?! mst #t))
    (set-canary-world-minerals! w 380) (set-canary-world-gas! w 90)
    (hash-set! sst 'w50-watch-zerg-unpressured #t)
    (hash-set! sst 'w50-watch-zerg-inject-prio #t))
  (when (hash-ref sst 'w50-watch-zerg-unpressured #f)
    (set-canary-world-minerals! w (max 260 (canary-world-minerals w)))))

(define (script-w50-scen39-protoss! w sst frame sec)
  ;; Natural clock (420.0s = 7:00 .. 456.0s):
  ;; W50-P0-1 unbreached 3-base + 4-Assimilator PvP targets W* >= 60 and trains Probes continuously!
  (when (fire-once? sst 'w50-s39-p-init sec 420.0)
    (for ([b (in-list (canary-world-buildings w))] #:when (= (canary-bldg-owner b) 1))
      (unless (and (eq? (canary-bldg-type b) 'nexus)
                   (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) 32.5 32.5) 8.0))
        (set-canary-bldg-hp! b 0.0)))
    (spawn-bldg! w 1 'nexus 56.5 34.5 #:ready? #t)
    (spawn-bldg! w 1 'nexus 38.5 66.5 #:ready? #t)
    (for ([g (in-list (filter (lambda (r) (and (eq? (canary-resource-kind r) 'geyser) (<= (canary-resource-base-idx r) 1)))
                              (canary-world-resources w)))])
      (spawn-bldg! w 1 'assimilator (canary-resource-x g) (canary-resource-y g) #:ready? #t))
    (for ([pt (in-list '((24.0 . 24.0) (28.0 . 24.0) (32.0 . 24.0) (36.0 . 24.0)
                         (24.0 . 29.0) (38.0 . 29.0) (52.0 . 30.0) (58.0 . 30.0) (35.0 . 62.0) (42.0 . 62.0)))])
      (spawn-bldg! w 1 'pylon (car pt) (cdr pt) #:ready? #t))
    (for ([i (in-range 6)])
      (spawn-bldg! w 1 'warp-gate (+ 23.0 (* 2.6 i)) 26.5 #:ready? #t))
    (spawn-bldg! w 1 'cybernetics-core 25.0 21.5 #:ready? #t)
    (spawn-bldg! w 1 'robotics-facility 29.0 21.5 #:ready? #t)
    (spawn-bldg! w 1 'robotics-bay 33.0 21.5 #:ready? #t)
    (set-canary-world-researched-upgrades! w '(warp-gate-research))
    (define cur-p (count (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0) (eq? (canary-unit-type u) 'probe)))
                         (canary-world-units w)))
    (for ([i (in-range (max 0 (- 48 cur-p)))])
      (define pt (list-ref (take PLAYER-BASE-SITES 3) (modulo i 3)))
      (spawn-unit! w 1 'probe (+ (car pt) 1.0) (+ (cdr pt) 1.0)))
    (script-w40-clear-combat-units! w)
    (for ([i (in-range 10)]) (spawn-unit! w 1 'stalker (+ 47.0 (* 0.4 i)) 36.0))
    (for ([i (in-range 2)]) (spawn-unit! w 1 'immortal (+ 49.0 (* 0.6 i)) 37.0))
    (define enx (spawn-bldg! w 2 'nexus 143.5 165.5 #:ready? #t))
    (set-canary-bldg-ever-seen-by-ally?! enx #t)
    (define es (spawn-unit! w 2 'stalker 144.0 132.0 #:order-ab 18))
    (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag es) (+ frame 1600))
    (define mst (rt-macro-engine-state (canary-world-runtime w)))
    (when (macro-engine-state? mst) (set-macro-engine-state-bo-handoff-active?! mst #t))
    (set-canary-world-minerals! w 480) (set-canary-world-gas! w 200)
    (hash-set! sst 'w50-watch-worker-sat #t))
  (when (hash-ref sst 'w50-watch-worker-sat #f)
    (set-canary-world-minerals! w (max 320 (canary-world-minerals w)))))

(define (script-w50-scen40! w sst frame sec)
  (case (canary-world-subrun-id w)
    [(terran_w50_tvt_presiege_16_5t_dwell_and_no_churn)
     (script-w50-scen40-tvt-presiege! w sst frame sec)]
    [(terran_w50_4b_rax_scale_sp2_cap_medivac_ratio_and_viking_no_lock)
     (script-w50-scen40-4b-terran! w sst frame sec)]
    [(zerg_w50_early_wipe_6s_disengage_and_deathball_hold)
     (script-w50-scen40-zerg-wipe-deathball! w sst frame sec)]
    [(protoss_w50_pvp_robo_before_ht_and_zero_live_sav_archon)
     (script-w50-scen40-protoss-pvp-archon! w sst frame sec)]
    [else (void)]))

(define (script-w50-scen40-tvt-presiege! w sst frame sec)
  ;; Natural clock (152.0s prep -> 168.0s contact .. 210.0s):
  ;; Clear old units at 152s so the 6s early-wipe disengage window is completely clean before enemy contact!
  ;; W50-P1-4 TvT Siege Tank line proactively pre-sieges at 13..16.5t and holds dwell without churn (#5186369)
  (when (fire-once? sst 'w50-s40-tvt-prep sec 152.0)
    (for ([k (in-range 14)]) (spawn-bldg! w 1 'supply-depot-lowered (+ 18.0 (* 1.4 k)) 20.5 #:ready? #t))
    (unless (ally-has-prereq? w 'barracks) (spawn-bldg! w 1 'barracks 28.0 26.0 #:ready? #t))
    (unless (ally-has-prereq? w 'factory) (spawn-bldg! w 1 'factory 32.0 26.0 #:ready? #t))
    (unless (ally-has-prereq? w 'starport) (spawn-bldg! w 1 'starport 36.0 26.0 #:ready? #t))
    (script-w40-clear-combat-units! w)
    (define ma-tags '())
    (for ([i (in-range 6)])
      (define tk (spawn-unit! w 1 'siege-tank (+ 62.0 (* 0.5 (modulo i 3))) (+ 43.0 (* 0.8 (quotient i 3)))))
      (set! ma-tags (cons (canary-unit-tag tk) ma-tags)))
    (for ([i (in-range 20)])
      (define mu (spawn-unit! w 1 'marine (+ 63.0 (* 0.3 (modulo i 8))) (+ 42.5 (* 0.45 (quotient i 8)))))
      (set! ma-tags (cons (canary-unit-tag mu) ma-tags)))
    (for ([i (in-range 6)])
      (define mr (spawn-unit! w 1 'marauder (+ 63.0 (* 0.35 (modulo i 3))) (+ 45.0 (* 0.45 (quotient i 3)))))
      (set! ma-tags (cons (canary-unit-tag mr) ma-tags)))
    (define teng (rt-tactics-engine-state (canary-world-runtime w)))
    (define sreg (and (tactics-engine-state? teng) (tactics-engine-state-registry teng)))
    (when sreg
      (for ([t (in-list ma-tags)]) (hash-set! (squad-registry-tag-owner sreg) t 'main-army))
      (define ma (hash-ref (squad-registry-squads sreg) 'main-army #f))
      (when ma (set-squad-record-state! ma 'stage)))
    (define mst (rt-macro-engine-state (canary-world-runtime w)))
    (when (macro-engine-state? mst) (set-macro-engine-state-bo-handoff-active?! mst #t))
    (set-canary-world-minerals! w 400) (set-canary-world-gas! w 200))
  (when (fire-once? sst 'w50-s40-tvt-contact sec 168.0)
    ;; Spawn stationary enemy Sieged Tank line exactly 14.5t ahead of our settled Tank centroid!
    (define my-tks
      (filter (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0)
                               (memq (canary-unit-type u) '(siege-tank siege-tank-sieged))))
              (canary-world-units w)))
    (define tcx (if (pair? my-tks) (/ (for/sum ([u (in-list my-tks)]) (canary-unit-x u)) (exact->inexact (length my-tks))) 63.0))
    (define tcy (if (pair? my-tks) (/ (for/sum ([u (in-list my-tks)]) (canary-unit-y u)) (exact->inexact (length my-tks))) 43.0))
    (define ex (+ tcx 14.5))
    (define ey tcy)
    (define ecc-f (spawn-bldg! w 2 'orbital-command (+ ex 12.0) ey #:ready? #t))
    (set-canary-bldg-ever-seen-by-ally?! ecc-f #t)
    (for ([i (in-range 3)])
      (define etk (spawn-unit! w 2 'siege-tank-sieged ex (+ (- ey 1.2) (* 1.2 i)) #:order-ab 18))
      (set-canary-unit-max-hp! etk 175.0) (set-canary-unit-hp! etk 175.0)
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag etk) (+ frame 1800)))
    (for ([i (in-range 8)])
      (define em (spawn-unit! w 2 'marine (+ ex 1.0 (* 0.35 (modulo i 4))) (+ (- ey 1.0) (* 0.5 (quotient i 4))) #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag em) (+ frame 1800)))
    (paint-vis-circle! (canary-world-explored-bytes w) (canary-world-vis-bytes w) ex ey 18.0)
    (hash-set! sst 'w50-watch-tvt-presiege #t))
  (when (hash-ref sst 'w50-watch-tvt-presiege #f)
    (for ([eu (in-list (canary-world-units w))]
          #:when (and (= (canary-unit-owner eu) 2) (> (canary-unit-hp eu) 0.0)
                      (eq? (canary-unit-type eu) 'siege-tank-sieged)))
      (set-canary-unit-hp! eu 175.0))))

(define (script-w50-scen40-4b-terran! w sst frame sec)
  ;; Natural clock (365.0s = 6:05 .. 412.0s):
  ;; W50-P1-4 4-base Terran scales Barracks toward 8-10 while capping Starports <= 2 vs ground Protoss,
  ;; stops over-producing Medivacs past Bio-support ratio, and avoids sav=viking-fighter deadlock!
  (when (fire-once? sst 'w50-s40-4b-init sec 365.0)
    (for ([b (in-list (canary-world-buildings w))] #:when (= (canary-bldg-owner b) 1))
      (cond
        [(and (memq (canary-bldg-type b) '(command-center orbital-command))
              (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) 32.5 32.5) 8.0))
         (set-canary-bldg-type! b 'orbital-command)]
        [else (set-canary-bldg-hp! b 0.0)]))
    (spawn-bldg! w 1 'orbital-command 56.5 34.5 #:ready? #t)
    (spawn-bldg! w 1 'orbital-command 38.5 66.5 #:ready? #t)
    (spawn-bldg! w 1 'planetary-fortress 82.5 38.5 #:ready? #t)
    (for ([g (in-list (filter (lambda (r) (and (eq? (canary-resource-kind r) 'geyser) (<= (canary-resource-base-idx r) 2)))
                              (canary-world-resources w)))])
      (spawn-bldg! w 1 'refinery (canary-resource-x g) (canary-resource-y g) #:ready? #t))
    (for ([k (in-range 22)]) (spawn-bldg! w 1 'supply-depot-lowered (+ 18.0 (* 1.3 k)) 20.5 #:ready? #t))
    (for ([i (in-range 3)])
      (define rx (spawn-bldg! w 1 'barracks (+ 22.0 (* 3.2 i)) 24.5 #:ready? #t))
      (define brx (spawn-bldg! w 1 'barracks-reactor (+ 24.5 (* 3.2 i)) 24.0 #:ready? #t))
      (set-canary-bldg-addon-tag! rx (canary-bldg-tag brx)) (set-canary-bldg-addon-kind! rx 'reactor))
    (for ([i (in-range 2)])
      (define rx (spawn-bldg! w 1 'barracks (+ 32.0 (* 3.2 i)) 24.5 #:ready? #t))
      (define btl (spawn-bldg! w 1 'barracks-techlab (+ 34.5 (* 3.2 i)) 24.0 #:ready? #t))
      (set-canary-bldg-addon-tag! rx (canary-bldg-tag btl)) (set-canary-bldg-addon-kind! rx 'techlab))
    (for ([i (in-range 2)])
      (define fc (spawn-bldg! w 1 'factory (+ 24.0 (* 3.5 i)) 28.5 #:ready? #t))
      (define ftl (spawn-bldg! w 1 'factory-techlab (+ 26.5 (* 3.5 i)) 28.0 #:ready? #t))
      (set-canary-bldg-addon-tag! fc (canary-bldg-tag ftl)) (set-canary-bldg-addon-kind! fc 'techlab))
    (for ([i (in-range 2)])
      (define sp (spawn-bldg! w 1 'starport (+ 33.0 (* 3.5 i)) 28.5 #:ready? #t))
      (define srx (spawn-bldg! w 1 'starport-reactor (+ 35.5 (* 3.5 i)) 28.0 #:ready? #t))
      (set-canary-bldg-addon-tag! sp (canary-bldg-tag srx)) (set-canary-bldg-addon-kind! sp 'reactor))
    (spawn-bldg! w 1 'engineering-bay 24.0 34.0 #:ready? #t)
    (spawn-bldg! w 1 'engineering-bay 27.5 34.0 #:ready? #t)
    (spawn-bldg! w 1 'armory 31.0 34.0 #:ready? #t)
    (set-canary-world-researched-upgrades!
     w '(stimpack combat-shield concussive-shells terran-infantry-weapons-1 terran-infantry-armor-1
         terran-infantry-weapons-2 terran-infantry-armor-2))
    (define cur-w (count (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0) (eq? (canary-unit-type u) 'scv)))
                         (canary-world-units w)))
    (for ([i (in-range (max 0 (- 66 cur-w)))])
      (define pt (list-ref (take PLAYER-BASE-SITES 4) (modulo i 4)))
      (spawn-unit! w 1 'scv (+ (car pt) 1.0) (+ (cdr pt) 1.0)))
    (script-w40-clear-combat-units! w)
    (for ([i (in-range 20)]) (spawn-unit! w 1 'marine (+ 62.0 (* 0.35 (modulo i 5))) (+ 36.0 (* 0.35 (quotient i 5)))))
    (for ([i (in-range 8)]) (spawn-unit! w 1 'marauder (+ 65.0 (* 0.4 (modulo i 4))) (+ 36.0 (* 0.4 (quotient i 4)))))
    (for ([i (in-range 4)]) (spawn-unit! w 1 'siege-tank (+ 63.0 (* 0.7 i)) 39.0))
    ;; 8 Medivacs on 36 Bio supply (ratio 0.44 >> 0.185) -> 0 extra Medivacs should queue!
    (for ([i (in-range 8)]) (spawn-unit! w 1 'medivac (+ 62.0 (* 0.6 i)) 41.0))
    (for ([i (in-range 6)]) (spawn-unit! w 1 'viking-fighter (+ 62.0 (* 0.6 i)) 42.5))
    ;; Ground Protoss opponent (0 heavy air)
    (for ([pt (in-list '((143.5 . 165.5) (161.5 . 133.5) (117.5 . 161.5)))])
      (define enx (spawn-bldg! w 2 'nexus (car pt) (cdr pt) #:ready? #t))
      (set-canary-bldg-ever-seen-by-ally?! enx #t))
    (for ([i (in-range 10)])
      (define es (spawn-unit! w 2 'stalker (+ 140.0 (* 0.4 (modulo i 5))) (+ 142.0 (* 0.4 (quotient i 5))) #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag es) (+ frame 2000)))
    (for ([i (in-range 10)])
      (define ez (spawn-unit! w 2 'zealot (+ 143.0 (* 0.4 (modulo i 5))) (+ 142.0 (* 0.4 (quotient i 5))) #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag ez) (+ frame 2000)))
    (for ([i (in-range 3)])
      (define ec (spawn-unit! w 2 'colossus (+ 141.0 (* 0.8 i)) 145.0 #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag ec) (+ frame 2000)))
    (define mst (rt-macro-engine-state (canary-world-runtime w)))
    (when (macro-engine-state? mst) (set-macro-engine-state-bo-handoff-active?! mst #t))
    (set-canary-world-minerals! w 1150) (set-canary-world-gas! w 60)
    (hash-set! sst 'w50-watch-4b-terran-scale #t))
  (when (hash-ref sst 'w50-watch-4b-terran-scale #f)
    (set-canary-world-minerals! w (max 850 (canary-world-minerals w)))
    (set-canary-world-gas! w (min 65 (canary-world-gas w)))))

(define (script-w50-scen40-zerg-wipe-deathball! w sst frame sec)
  ;; Natural clock (18.0s .. 68.0s):
  ;; Window A (18.0s .. 38.0s):
  ;; W50-P1-5B Anti-Deathball Engagement Hold (#5186971): outnumbered (<0.75x) Zerg ground army
  ;; holds 'stage outside Protoss Colossus+Immortal+Archon deathball instead of suicide committing!
  (when (fire-once? sst 'w50-s40-z-db-init sec 18.0)
    (spawn-bldg! w 1 'spawning-pool 29.0 35.0 #:ready? #t)
    (spawn-bldg! w 1 'roach-warren 29.0 31.0 #:ready? #t)
    (spawn-bldg! w 1 'hydralisk-den 33.0 29.0 #:ready? #t)
    (for ([_ (in-range 14)]) (spawn-unit! w 1 'overlord 30.0 30.0))
    (script-w40-clear-combat-units! w)
    ;; Outnumbered Zerg ground force (~24 sup) at (90, 90) vs Protoss deathball (~64 sup) at (107, 90)
    (for ([i (in-range 8)])
      (spawn-unit! w 1 'roach (+ 89.0 (* 0.5 (modulo i 4))) (+ 89.0 (* 0.5 (quotient i 4)))))
    (for ([i (in-range 4)])
      (spawn-unit! w 1 'hydralisk (+ 88.0 (* 0.5 i)) 91.0))
    ;; Protoss splash deathball at (107, 90) (17t away, well outside home)
    (for ([i (in-range 3)])
      (define ec (spawn-unit! w 2 'colossus 108.0 (+ 88.5 (* 1.2 i)) #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag ec) (+ frame 2000)))
    (for ([i (in-range 4)])
      (define ei (spawn-unit! w 2 'immortal 107.0 (+ 88.0 (* 1.0 i)) #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag ei) (+ frame 2000)))
    (for ([i (in-range 2)])
      (define ea (spawn-unit! w 2 'archon 106.5 (+ 89.0 (* 1.5 i)) #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag ea) (+ frame 2000)))
    (for ([i (in-range 12)])
      (define es (spawn-unit! w 2 'stalker (+ 106.0 (* 0.4 (modulo i 6))) (+ 88.5 (* 0.5 (quotient i 6))) #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag es) (+ frame 2000)))
    (define mst (rt-macro-engine-state (canary-world-runtime w)))
    (when (macro-engine-state? mst) (set-macro-engine-state-bo-handoff-active?! mst #t))
    (set-canary-world-minerals! w 300) (set-canary-world-gas! w 150)
    (hash-set! sst 'w50-watch-deathball-hold #t))
  ;; Window B (40.0s .. 68.0s):
  ;; W50-P1-5A 6-second Early-Wipe Hard-Disengage (#5187141): committed squad loses >= 40% value in 3s
  ;; at < 0.50x exchange -> immediately transitions to 'retreat & emits pure Move (16) pullback!
  (when (fire-once? sst 'w50-s40-z-wipe-setup sec 40.0)
    (hash-set! sst 'w50-watch-deathball-hold #f)
    (script-w40-clear-combat-units! w)
    (define z-tags '())
    (for ([i (in-range 18)])
      (define ru (spawn-unit! w 1 'roach (+ 94.0 (* 0.45 (modulo i 6))) (+ 89.0 (* 0.45 (quotient i 6)))))
      (set! z-tags (cons (canary-unit-tag ru) z-tags)))
    (for ([i (in-range 14)])
      (define hu (spawn-unit! w 1 'hydralisk (+ 93.0 (* 0.45 (modulo i 7))) (+ 91.0 (* 0.45 (quotient i 7)))))
      (set! z-tags (cons (canary-unit-tag hu) z-tags)))
    ;; Strong enemy force at (102.5, 90.0) so enemy survives while squad is committed
    (for ([i (in-range 12)])
      (define es (spawn-unit! w 2 'stalker (+ 102.5 (* 0.4 (modulo i 4))) (+ 88.5 (* 0.5 (quotient i 4))) #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag es) (+ frame 1600)))
    (for ([i (in-range 3)])
      (define ec (spawn-unit! w 2 'colossus 104.0 (+ 88.5 (* 1.2 i)) #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag ec) (+ frame 1600)))
    (define teng (rt-tactics-engine-state (canary-world-runtime w)))
    (define sreg (and (tactics-engine-state? teng) (tactics-engine-state-registry teng)))
    (when sreg
      (for ([t (in-list z-tags)]) (hash-set! (squad-registry-tag-owner sreg) t 'main-army))
      (define ma (hash-ref (squad-registry-squads sreg) 'main-army #f))
      (when ma (set-squad-record-state! ma 'commit))))
  (when (fire-once? sst 'w50-s40-z-wipe-strike sec 43.0)
    ;; Inflict sudden 42% value loss inside 6s window -> triggers early-wipe hard-disengage!
    (define live-z
      (filter (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0)
                               (memq (canary-unit-type u) '(roach hydralisk))))
              (canary-world-units w)))
    (define kill-n (max 10 (inexact->exact (floor (* 0.45 (exact->inexact (length live-z)))))))
    (for ([u (in-list (take live-z (min kill-n (length live-z))))])
      (set-canary-unit-hp! u 0.0))
    (hash-set! sst 'w50-watch-early-wipe-retreat #t)))

(define (script-w50-scen40-protoss-pvp-archon! w sst frame sec)
  ;; Natural clock: Window A (300.0s .. 332.0s), Window B (334.0s .. 370.0s)
  ;; W50-P1-5 PvP < 10:00 prioritizes Charge/Blink + Robo ahead of Templar Archive.
  (when (fire-once? sst 'w50-s40-p-init sec 300.0)
    ;; Activate live SC2 UnitTypeData Archon composite cost 175M/275G/4sup!
    (register-sc2-live-unit-data! 'archon 175 275 4 268 0 #f 3.94 0.0 3.0 3.0 #f #f)
    (finalize-sc2-live-unit-costs!)
    (for ([b (in-list (canary-world-buildings w))] #:when (= (canary-bldg-owner b) 1))
      (unless (and (eq? (canary-bldg-type b) 'nexus)
                   (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) 32.5 32.5) 8.0))
        (set-canary-bldg-hp! b 0.0)))
    (spawn-bldg! w 1 'nexus 56.5 34.5 #:ready? #t)
    (for ([g (in-list (filter (lambda (r) (and (eq? (canary-resource-kind r) 'geyser) (<= (canary-resource-base-idx r) 1)))
                              (canary-world-resources w)))])
      (spawn-bldg! w 1 'assimilator (canary-resource-x g) (canary-resource-y g) #:ready? #t))
    (for ([pt (in-list '((24.0 . 24.0) (28.0 . 24.0) (32.0 . 24.0) (36.0 . 24.0)
                         (24.0 . 29.0) (38.0 . 29.0) (52.0 . 30.0) (58.0 . 30.0)))])
      (spawn-bldg! w 1 'pylon (car pt) (cdr pt) #:ready? #t))
    (for ([i (in-range 5)])
      (spawn-bldg! w 1 'warp-gate (+ 23.0 (* 2.6 i)) 26.5 #:ready? #t))
    (spawn-bldg! w 1 'cybernetics-core 25.0 21.5 #:ready? #t)
    (spawn-bldg! w 1 'twilight-council 29.0 21.5 #:ready? #t)
    (spawn-bldg! w 1 'robotics-facility 33.0 21.5 #:ready? #t)
    (set-canary-world-researched-upgrades! w '(warp-gate-research))
    (define cur-p (count (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0) (eq? (canary-unit-type u) 'probe)))
                         (canary-world-units w)))
    (for ([i (in-range (max 0 (- 42 cur-p)))])
      (define pt (list-ref (take PLAYER-BASE-SITES 2) (modulo i 2)))
      (spawn-unit! w 1 'probe (+ (car pt) 1.0) (+ (cdr pt) 1.0)))
    (script-w40-clear-combat-units! w)
    (for ([i (in-range 10)]) (spawn-unit! w 1 'stalker (+ 47.0 (* 0.4 i)) 36.0))
    (for ([i (in-range 6)]) (spawn-unit! w 1 'zealot (+ 49.0 (* 0.4 i)) 36.5))
    (for ([i (in-range 2)]) (spawn-unit! w 1 'immortal (+ 48.0 (* 0.6 i)) 37.5))
    ;; Ground PvP opponent (0 Archons/air)
    (define enx (spawn-bldg! w 2 'nexus 143.5 165.5 #:ready? #t))
    (set-canary-bldg-ever-seen-by-ally?! enx #t)
    (for ([i (in-range 10)])
      (define es (spawn-unit! w 2 'stalker (+ 142.0 (* 0.4 (modulo i 5))) (+ 142.0 (* 0.4 (quotient i 5))) #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag es) (+ frame 2200)))
    (for ([i (in-range 6)])
      (define ez (spawn-unit! w 2 'zealot (+ 145.0 (* 0.4 i)) 144.0 #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag ez) (+ frame 2200)))
    (define mst (rt-macro-engine-state (canary-world-runtime w)))
    (when (macro-engine-state? mst) (set-macro-engine-state-bo-handoff-active?! mst #t))
    (set-canary-world-minerals! w 480) (set-canary-world-gas! w 280)
    (hash-set! sst 'w50-watch-pvp-robo-before-ht #t))
  (when (and (hash-ref sst 'w50-watch-pvp-robo-before-ht #f) (< sec 332.0))
    (set-canary-world-minerals! w (max 380 (canary-world-minerals w)))
    (set-canary-world-gas! w (max 220 (canary-world-gas w))))
  ;; Window B (334.0s .. 370.0s):
  ;; With Templar Archive + 2 High Templars under live UnitTypeData 175M/275G Archon cost,
  ;; strictly 0 sav=archon reservations while bank is < 175M / < 275G!
  (when (fire-once? sst 'w50-s40-p-live-archon sec 334.0)
    (hash-set! sst 'w50-watch-pvp-robo-before-ht #f)
    (spawn-bldg! w 1 'templar-archive 37.0 21.5 #:ready? #t)
    (spawn-bldg! w 1 'robotics-bay 21.0 21.5 #:ready? #t)
    (set-canary-world-researched-upgrades! w '(warp-gate-research blink charge))
    (for ([i (in-range 2)])
      (define ht (spawn-unit! w 1 'high-templar (+ 46.0 (* 0.6 i)) 35.0))
      (set-canary-unit-energy! ht 20.0))
    (set-canary-world-minerals! w 110) (set-canary-world-gas! w 90)
    (hash-set! sst 'w50-watch-live-archon-zero-sav #t))
  (when (hash-ref sst 'w50-watch-live-archon-zero-sav #f)
    (set-canary-world-minerals! w (min 150 (max 90 (canary-world-minerals w))))
    (set-canary-world-gas! w (min 120 (max 70 (canary-world-gas w))))))

(define (script-w51-scen41! w sst frame sec)
  (case (canary-world-subrun-id w)
    [(protoss_w51_upg_430_weapons_first_gas_freeze_and_battery_cap)
     (script-w51-scen41-protoss! w sst frame sec)]
    [(protoss_w51_vc_proxy_robo_immortal_bailout)
     (script-w51-scen41-protoss-vc! w sst frame sec)]
    [(zerg_w51_upg_430_weapons_first_and_vc_bailout)
     (script-w51-scen41-zerg! w sst frame sec)]
    [(terran_w51_upg_430_weapons_first_and_zero_sav_ghost)
     (script-w51-scen41-terran! w sst frame sec)]
    [else (void)]))

(define (script-w51-scen41-protoss! w sst frame sec)
  ;; Jump at 4s to f=6048 (270.0s = 4:30):
  ;; Window A (270s..294s): W51-P0-1 Protoss 4:30 2b/36w schedules 1st Forge at 'T1-core without pruning,
  ;;   AND W51-P1-3 completed non-depleted Assimilator with 0 harvesters while gas < 300 is immediately
  ;;   re-staffed by wsat while depleted (0G) Assimilator receives 0 harvest commands!
  (when (fire-once? sst 'w51-s41-p-win-a sec 4.0)
    (set-canary-world-frame! w 6048)
    (for ([b (in-list (canary-world-buildings w))] #:when (= (canary-bldg-owner b) 1))
      (unless (and (eq? (canary-bldg-type b) 'nexus)
                   (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) 32.5 32.5) 8.0))
        (set-canary-bldg-hp! b 0.0)))
    (spawn-bldg! w 1 'nexus 56.5 34.5 #:ready? #t)
    ;; 2 non-depleted (2250G) Assimilators at Main with 0 harvesters + 1 depleted (0G) Assimilator at Nat!
    (for ([g (in-list (filter (lambda (r) (and (eq? (canary-resource-kind r) 'geyser) (= (canary-resource-base-idx r) 0)))
                              (canary-world-resources w)))])
      (spawn-bldg! w 1 'assimilator (canary-resource-x g) (canary-resource-y g) #:ready? #t))
    (define nat-g
      (findf (lambda (r) (and (eq? (canary-resource-kind r) 'geyser) (= (canary-resource-base-idx r) 1)))
             (canary-world-resources w)))
    (when nat-g
      (define dep-a (spawn-bldg! w 1 'assimilator (canary-resource-x nat-g) (canary-resource-y nat-g) #:ready? #t))
      (set-canary-bldg-vespene-contents! dep-a 0))
    (for ([pt (in-list '((24.0 . 24.0) (28.0 . 24.0) (32.0 . 24.0) (36.0 . 24.0)
                         (24.0 . 29.0) (38.0 . 29.0) (52.0 . 30.0) (58.0 . 30.0)))])
      (spawn-bldg! w 1 'pylon (car pt) (cdr pt) #:ready? #t))
    (for ([i (in-range 4)])
      (spawn-bldg! w 1 'warp-gate (+ 23.0 (* 2.8 i)) 26.5 #:ready? #t))
    (spawn-bldg! w 1 'cybernetics-core 25.0 21.5 #:ready? #t)
    (spawn-bldg! w 1 'robotics-facility 29.0 21.5 #:ready? #t)
    (set-canary-world-researched-upgrades! w '(warp-gate-research))
    ;; Ensure 36 Probes all mining minerals (0 gas harvesters initially -> triggers zero-gas-freeze-guard-sat?)
    (define main-mins
      (filter (lambda (r) (and (eq? (canary-resource-kind r) 'mineral) (<= (canary-resource-base-idx r) 1)))
              (canary-world-resources w)))
    (for ([u (in-list (canary-world-units w))]
          #:when (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0) (eq? (canary-unit-type u) 'probe)))
      (define mp (list-ref main-mins (modulo (canary-unit-tag u) (length main-mins))))
      (set-canary-unit-order-ab-id! u 3666)
      (set-canary-unit-order-tgt-id! u (canary-resource-tag mp)))
    (define cur-p (count (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0) (eq? (canary-unit-type u) 'probe)))
                         (canary-world-units w)))
    (for ([i (in-range (max 0 (- 36 cur-p)))])
      (define pt (list-ref (take PLAYER-BASE-SITES 2) (modulo i 2)))
      (define mp (list-ref main-mins (modulo i (length main-mins))))
      (spawn-unit! w 1 'probe (+ (car pt) 1.0) (+ (cdr pt) 1.0)
                   #:order-ab 3666 #:order-tgt (canary-resource-tag mp)))
    (script-w40-clear-combat-units! w)
    (for ([i (in-range 8)]) (spawn-unit! w 1 'stalker (+ 47.0 (* 0.4 i)) 36.0))
    (for ([i (in-range 4)]) (spawn-unit! w 1 'zealot (+ 49.0 (* 0.4 i)) 36.5))
    (for ([i (in-range 2)]) (spawn-unit! w 1 'immortal (+ 48.0 (* 0.6 i)) 37.5))
    ;; Peaceful distant 2-base Protoss opponent
    (define enx (spawn-bldg! w 2 'nexus 143.5 165.5 #:ready? #t))
    (set-canary-bldg-ever-seen-by-ally?! enx #t)
    (for ([i (in-range 4)])
      (define es (spawn-unit! w 2 'stalker (+ 142.0 (* 0.5 i)) 142.0 #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag es) (+ 6048 2400)))
    (define mst (rt-macro-engine-state (canary-world-runtime w)))
    (when (macro-engine-state? mst) (set-macro-engine-state-bo-handoff-active?! mst #t))
    (set-canary-world-minerals! w 540) (set-canary-world-gas! w 85)
    (hash-set! sst 'w51-watch-upg-430-bay #t)
    (hash-set! sst 'w51-watch-gas-freeze #t))
  (when (and (hash-ref sst 'w51-watch-upg-430-bay #f) (< sec 293.0))
    (set-canary-world-minerals! w (max 420 (canary-world-minerals w)))
    (set-canary-world-gas! w (min 180 (canary-world-gas w))))
  ;; Window B (294s..318s): Ready Forge starts +1 Ground Weapons STRICTLY before +1 Ground Armor
  (when (fire-once? sst 'w51-s41-p-win-b sec 294.0)
    (hash-set! sst 'w51-watch-upg-430-bay #f)
    (hash-set! sst 'w51-watch-gas-freeze #f)
    (for ([b (in-list (canary-world-buildings w))]
          #:when (and (= (canary-bldg-owner b) 1) (eq? (canary-bldg-type b) 'forge)))
      (set-canary-bldg-build-progress! b 1.0)
      (set-canary-bldg-orders! b '()))
    (unless (ally-has-prereq? w 'forge)
      (spawn-bldg! w 1 'forge 33.5 21.5 #:ready? #t))
    (set-canary-world-researched-upgrades! w '(warp-gate-research))
    (set-canary-world-minerals! w 500) (set-canary-world-gas! w 260)
    (hash-set! sst 'w51-watch-wep1-first #t))
  (when (and (hash-ref sst 'w51-watch-wep1-first #f) (< sec 317.0))
    (set-canary-world-minerals! w (max 400 (canary-world-minerals w)))
    (set-canary-world-gas! w (max 220 (canary-world-gas w))))
  ;; Window C (318s..342s): W51-P1-4 Shield Battery density cap on low Gateways (2 bases, 2 WGs, 2 Batteries -> 0 extra)
  (when (fire-once? sst 'w51-s41-p-win-c sec 318.0)
    (hash-set! sst 'w51-watch-wep1-first #f)
    ;; Trim to 2 Nexuses (Main + Nat), 3 WarpGates (#5186456), 0 Forge, and 3 Shield Batteries (at 2b max-pb=3)
    (define wgs-seen 0)
    (define nxs-seen 0)
    (for ([b (in-list (canary-world-buildings w))] #:when (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)))
      (cond
        [(eq? (canary-bldg-type b) 'nexus)
         (set! nxs-seen (add1 nxs-seen))
         (when (> nxs-seen 2) (set-canary-bldg-hp! b 0.0))]
        [(memq (canary-bldg-type b) '(gateway warp-gate))
         (set! wgs-seen (add1 wgs-seen))
         (when (> wgs-seen 3) (set-canary-bldg-hp! b 0.0))]
        [(memq (canary-bldg-type b) '(forge shield-battery photon-cannon))
         (set-canary-bldg-hp! b 0.0)]))
    (spawn-bldg! w 1 'shield-battery 30.0 29.0 #:ready? #t)
    (spawn-bldg! w 1 'shield-battery 54.0 31.5 #:ready? #t)
    (spawn-bldg! w 1 'shield-battery 57.5 31.5 #:ready? #t)
    (define eor (spawn-unit! w 2 'oracle 125.0 125.0 #:order-ab 18))
    (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag eor) (+ frame 1200))
    (set-canary-world-minerals! w 340) (set-canary-world-gas! w 160)
    (hash-set! sst 'w51-watch-battery-cap #t))
  (when (hash-ref sst 'w51-watch-battery-cap #f)
    (set-canary-world-minerals! w (min 360 (max 300 (canary-world-minerals w))))))

(define (script-w51-scen41-protoss-vc! w sst frame sec)
  ;; Natural clock (0s..272s): W51-P1-4 vc Protoss pvp-proxy-robo-immortal stays alive through
  ;; signature unit (preserving W48-OPEN-1) and graduates cleanly to 'follow-up by 3:45..4:15 (<= 4:25)!
  (when (fire-once? sst 'w51-s41-pvc-init sec 1.0)
    (spawn-bldg! w 2 'gateway 162.0 162.0 #:ready? #t)
    (spawn-bldg! w 2 'cybernetics-core 159.0 162.0 #:ready? #t)
    (hash-set! sst 'w51-watch-vc-bailout #t))
  (when (fire-once? sst 'w51-s41-pvc-enat sec 95.0)
    (spawn-bldg! w 2 'nexus 143.5 165.5 #:ready? #t))
  (when (fire-once? sst 'w51-s41-pvc-stabilize sec 210.0)
    (for ([eb (in-list (canary-world-buildings w))]
          #:when (and (= (canary-bldg-owner eb) 2) (eq? (canary-bldg-type eb) 'nexus)))
      (set-canary-bldg-ever-seen-by-ally?! eb #t))
    (for ([i (in-range 6)])
      (define es (spawn-unit! w 2 'stalker (+ 142.0 (* 0.5 i)) 160.0 #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag es) (+ frame 2400)))
    (for ([i (in-range 2)])
      (define ei (spawn-unit! w 2 'immortal (+ 143.0 (* 0.8 i)) 162.0 #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag ei) (+ frame 2400))))
  (when (fire-once? sst 'w51-s41-pvc-contact sec 224.0)
    ;; Ensure stabilized 2-base opponent + signature Immortal present at 3:45 so bailout graduates cleanly
    (unless (for/or ([u (in-list (canary-world-units w))])
              (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0) (eq? (canary-unit-type u) 'immortal)))
      (spawn-unit! w 1 'immortal 124.0 144.0))
    (for ([i (in-range 4)])
      (define es (spawn-unit! w 2 'stalker (+ 136.0 (* 0.5 i)) 154.0 #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag es) (+ frame 2000)))))

(define (script-w51-scen41-zerg! w sst frame sec)
  ;; Natural clock (0s..330s):
  ;; Window A (0s..268s): W51-P1-4 vc Zerg zvt-26d-roach-ravager-bust stays alive past 2:45 and graduates
  ;;   cleanly to 'follow-up by 3:45..4:15 (<= 4:25) against stabilized 2-base Terran!
  (when (fire-once? sst 'w51-s41-zvc-init sec 1.0)
    (spawn-bldg! w 2 'barracks 162.0 162.0 #:ready? #t)
    (spawn-bldg! w 2 'factory 158.0 162.0 #:ready? #t)
    (hash-set! sst 'w51-watch-vc-bailout #t))
  (when (fire-once? sst 'w51-s41-zvc-enat sec 95.0)
    (spawn-bldg! w 2 'orbital-command 143.5 165.5 #:ready? #t))
  (when (fire-once? sst 'w51-s41-zvc-stabilize sec 210.0)
    (for ([eb (in-list (canary-world-buildings w))]
          #:when (and (= (canary-bldg-owner eb) 2) (memq (canary-bldg-type eb) '(command-center orbital-command))))
      (set-canary-bldg-ever-seen-by-ally?! eb #t))
    (for ([i (in-range 8)])
      (define em (spawn-unit! w 2 'marine (+ 142.0 (* 0.45 i)) 160.0 #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag em) (+ frame 2400)))
    (for ([i (in-range 2)])
      (define etk (spawn-unit! w 2 'siege-tank-sieged (+ 143.0 (* 1.2 i)) 162.0 #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag etk) (+ frame 2400))))
  (when (fire-once? sst 'w51-s41-zvc-contact sec 224.0)
    (unless (for/or ([u (in-list (canary-world-units w))])
              (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0) (memq (canary-unit-type u) '(roach ravager))))
      (spawn-unit! w 1 'roach 124.0 144.0)
      (spawn-unit! w 1 'ravager 125.0 144.0)))
  ;; Window B (270s..298s = 4:30..4:58): W51-P0-1 Zerg 4:30 2b/36w schedules 1st Evolution Chamber at 'T1-core
  (when (fire-once? sst 'w51-s41-z-win-b sec 270.0)
    (hash-set! sst 'w51-watch-vc-bailout #f)
    (for ([b (in-list (canary-world-buildings w))]
          #:when (and (= (canary-bldg-owner b) 1) (eq? (canary-bldg-type b) 'evolution-chamber)))
      (set-canary-bldg-hp! b 0.0))
    (unless (for/or ([b (in-list (canary-world-buildings w))])
              (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                   (memq (canary-bldg-type b) '(hatchery lair hive))
                   (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) 56.5 34.5) 8.0)))
      (spawn-bldg! w 1 'hatchery 56.5 34.5 #:ready? #t))
    (unless (ally-has-prereq? w 'spawning-pool)
      (spawn-bldg! w 1 'spawning-pool 29.0 35.0 #:ready? #t))
    (unless (ally-has-prereq? w 'roach-warren)
      (spawn-bldg! w 1 'roach-warren 29.0 31.0 #:ready? #t))
    (refresh-creep-grid! w)
    (for ([_ (in-range 8)]) (spawn-unit! w 1 'overlord 30.0 30.0))
    (define cur-d (count (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0) (eq? (canary-unit-type u) 'drone)))
                         (canary-world-units w)))
    (for ([i (in-range (max 0 (- 36 cur-d)))])
      (define pt (list-ref (take PLAYER-BASE-SITES 2) (modulo i 2)))
      (spawn-unit! w 1 'drone (+ (car pt) 1.0) (+ (cdr pt) 1.0)))
    (for ([i (in-range 8)]) (spawn-unit! w 1 'roach (+ 47.0 (* 0.45 i)) 36.0))
    (define mst (rt-macro-engine-state (canary-world-runtime w)))
    (when (macro-engine-state? mst) (set-macro-engine-state-bo-handoff-active?! mst #t))
    (set-canary-world-minerals! w 560) (set-canary-world-gas! w 260)
    (hash-set! sst 'w51-watch-upg-430-bay #t))
  (when (and (hash-ref sst 'w51-watch-upg-430-bay #f) (< sec 297.0))
    (set-canary-world-minerals! w (max 420 (canary-world-minerals w)))
    (set-canary-world-gas! w (max 200 (canary-world-gas w))))
  ;; Window C (298s..328s): Ready Evolution Chamber starts +1 Missile/Melee Weapons STRICTLY before +1 Armor
  (when (fire-once? sst 'w51-s41-z-win-c sec 298.0)
    (hash-set! sst 'w51-watch-upg-430-bay #f)
    (for ([b (in-list (canary-world-buildings w))]
          #:when (and (= (canary-bldg-owner b) 1) (eq? (canary-bldg-type b) 'evolution-chamber)))
      (set-canary-bldg-build-progress! b 1.0)
      (set-canary-bldg-orders! b '()))
    (unless (ally-has-prereq? w 'evolution-chamber)
      (spawn-bldg! w 1 'evolution-chamber 35.0 29.0 #:ready? #t))
    (set-canary-world-researched-upgrades! w '(metabolic-boost))
    (set-canary-world-minerals! w 520) (set-canary-world-gas! w 280)
    (hash-set! sst 'w51-watch-wep1-first #t))
  (when (hash-ref sst 'w51-watch-wep1-first #f)
    (set-canary-world-minerals! w (max 420 (canary-world-minerals w)))
    (set-canary-world-gas! w (max 220 (canary-world-gas w)))))

(define (script-w51-scen41-terran! w sst frame sec)
  ;; Jump at 4s to f=6048 (270.0s = 4:30):
  ;; Window A (270s..294s): W51-P0-1 Terran 4:30 2b/36w schedules 1st Engineering Bay at 'T1-core
  (when (fire-once? sst 'w51-s41-t-win-a sec 4.0)
    (set-canary-world-frame! w 6048)
    (for ([b (in-list (canary-world-buildings w))] #:when (= (canary-bldg-owner b) 1))
      (cond
        [(and (memq (canary-bldg-type b) '(command-center orbital-command))
              (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) 32.5 32.5) 8.0))
         (set-canary-bldg-type! b 'orbital-command)]
        [else (set-canary-bldg-hp! b 0.0)]))
    (spawn-bldg! w 1 'orbital-command 56.5 34.5 #:ready? #t)
    (for ([g (in-list (filter (lambda (r) (and (eq? (canary-resource-kind r) 'geyser) (<= (canary-resource-base-idx r) 1)))
                              (canary-world-resources w)))])
      (spawn-bldg! w 1 'refinery (canary-resource-x g) (canary-resource-y g) #:ready? #t))
    (for ([k (in-range 12)]) (spawn-bldg! w 1 'supply-depot-lowered (+ 18.5 (* 1.6 k)) 21.0 #:ready? #t))
    (for ([i (in-range 2)])
      (define rx (spawn-bldg! w 1 'barracks (+ 24.0 (* 3.2 i)) 25.5 #:ready? #t))
      (define brx (spawn-bldg! w 1 'barracks-reactor (+ 26.5 (* 3.2 i)) 25.0 #:ready? #t))
      (set-canary-bldg-addon-tag! rx (canary-bldg-tag brx)) (set-canary-bldg-addon-kind! rx 'reactor))
    (define rx-tl (spawn-bldg! w 1 'barracks 31.0 25.5 #:ready? #t))
    (define btl (spawn-bldg! w 1 'barracks-techlab 33.5 25.0 #:ready? #t))
    (set-canary-bldg-addon-tag! rx-tl (canary-bldg-tag btl)) (set-canary-bldg-addon-kind! rx-tl 'techlab)
    (define fc (spawn-bldg! w 1 'factory 37.5 25.5 #:ready? #t))
    (define ftl (spawn-bldg! w 1 'factory-techlab 40.0 25.0 #:ready? #t))
    (set-canary-bldg-addon-tag! fc (canary-bldg-tag ftl)) (set-canary-bldg-addon-kind! fc 'techlab)
    (spawn-bldg! w 1 'starport 44.0 25.5 #:ready? #t)
    (define cur-w (count (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0) (eq? (canary-unit-type u) 'scv)))
                         (canary-world-units w)))
    (for ([i (in-range (max 0 (- 36 cur-w)))])
      (define pt (list-ref (take PLAYER-BASE-SITES 2) (modulo i 2)))
      (spawn-unit! w 1 'scv (+ (car pt) 1.0) (+ (cdr pt) 1.0)))
    (script-w40-clear-combat-units! w)
    (for ([i (in-range 14)]) (spawn-unit! w 1 'marine (+ 46.0 (* 0.35 (modulo i 7))) (+ 35.0 (* 0.4 (quotient i 7)))))
    (for ([i (in-range 4)]) (spawn-unit! w 1 'marauder (+ 47.0 (* 0.4 i)) 36.5))
    (define enx (spawn-bldg! w 2 'nexus 143.5 165.5 #:ready? #t))
    (set-canary-bldg-ever-seen-by-ally?! enx #t)
    (for ([i (in-range 6)])
      (define es (spawn-unit! w 2 'stalker (+ 142.0 (* 0.5 i)) 142.0 #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag es) (+ 6048 2400)))
    (define mst (rt-macro-engine-state (canary-world-runtime w)))
    (when (macro-engine-state? mst) (set-macro-engine-state-bo-handoff-active?! mst #t))
    (set-canary-world-minerals! w 560) (set-canary-world-gas! w 260)
    (hash-set! sst 'w51-watch-upg-430-bay #t))
  (when (and (hash-ref sst 'w51-watch-upg-430-bay #f) (< sec 293.0))
    (set-canary-world-minerals! w (max 420 (canary-world-minerals w)))
    (set-canary-world-gas! w (max 200 (canary-world-gas w))))
  ;; Window B (294s..316s): Ready EBay starts +1 Infantry Weapons STRICTLY before +1 Infantry Armor
  (when (fire-once? sst 'w51-s41-t-win-b sec 294.0)
    (hash-set! sst 'w51-watch-upg-430-bay #f)
    (for ([b (in-list (canary-world-buildings w))]
          #:when (and (= (canary-bldg-owner b) 1) (eq? (canary-bldg-type b) 'engineering-bay)))
      (set-canary-bldg-build-progress! b 1.0)
      (set-canary-bldg-orders! b '()))
    (unless (ally-has-prereq? w 'engineering-bay)
      (spawn-bldg! w 1 'engineering-bay 27.5 34.5 #:ready? #t))
    (set-canary-world-researched-upgrades! w '(stimpack combat-shield))
    (set-canary-world-minerals! w 520) (set-canary-world-gas! w 260)
    (hash-set! sst 'w51-watch-wep1-first #t))
  (when (and (hash-ref sst 'w51-watch-wep1-first #f) (< sec 315.0))
    (set-canary-world-minerals! w (max 420 (canary-world-minerals w)))
    (set-canary-world-gas! w (max 200 (canary-world-gas w))))
  ;; Window C (316s..338s): W51-P1-5 strictly 0 sav=ghost when gas < 125 or enemy HV caster sup < 10
  (when (fire-once? sst 'w51-s41-t-win-c sec 316.0)
    (hash-set! sst 'w51-watch-wep1-first #f)
    (spawn-bldg! w 1 'ghost-academy 24.0 34.5 #:ready? #t)
    ;; 6 enemy HTs (12 sup) while gas is kept at 95G (< 125G) -> strictly 0 sav=ghost!
    (for ([i (in-range 6)])
      (define eht (spawn-unit! w 2 'high-templar (+ 142.0 (* 0.5 i)) 145.0 #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag eht) (+ frame 1800)))
    (set-canary-world-minerals! w 520) (set-canary-world-gas! w 95)
    (hash-set! sst 'w51-watch-zero-sav-ghost #t))
  (when (hash-ref sst 'w51-watch-zero-sav-ghost #f)
    (set-canary-world-minerals! w (max 420 (canary-world-minerals w)))
    (set-canary-world-gas! w (min 100 (max 70 (canary-world-gas w))))))

(define (script-w51-scen42! w sst frame sec)
  (case (canary-world-subrun-id w)
    [(zerg_w51_mixed_anti_pf_tank_guard_and_bane_decay)
     (script-w51-scen42-zerg! w sst frame sec)]
    [(protoss_w51_sentry_gs_ht_storm_and_robo_waste_cap)
     (script-w51-scen42-protoss! w sst frame sec)]
    [(terran_w51_biotank_push_sync_tether)
     (script-w51-scen42-terran! w sst frame sec)]
    [else (void)]))

(define (script-w51-scen42-zerg! w sst frame sec)
  ;; Natural clock (16s..76s):
  ;; Window A (16s..42s): W51-P0-2 mixed Roach/Ling/Bane cohort holds standoff or redirects
  ;;   away from SCV-repaired Planetary Fortress (#5186464)
  (when (fire-once? sst 'w51-s42-z-win-a sec 16.0)
    (spawn-bldg! w 1 'hatchery 56.5 34.5 #:ready? #t)
    (spawn-bldg! w 1 'spawning-pool 29.0 35.0 #:ready? #t)
    (spawn-bldg! w 1 'roach-warren 29.0 31.0 #:ready? #t)
    (spawn-bldg! w 1 'baneling-nest 26.0 35.0 #:ready? #t)
    (spawn-bldg! w 1 'hydralisk-den 33.0 29.0 #:ready? #t)
    (for ([_ (in-range 14)]) (spawn-unit! w 1 'overlord 30.0 30.0))
    (refresh-creep-grid! w)
    (script-w40-clear-combat-units! w)
    (for ([eb (in-list (canary-world-buildings w))] #:when (= (canary-bldg-owner eb) 2))
      (set-canary-bldg-hp! eb 0.0))
    ;; SCV-repaired PF at (120, 100) + unprotected outer OC at (117.5, 161.5)
    (define epf (spawn-bldg! w 2 'planetary-fortress 120.0 100.0 #:ready? #t))
    (set-canary-bldg-ever-seen-by-ally?! epf #t)
    (define eoc (spawn-bldg! w 2 'orbital-command 117.5 161.5 #:ready? #t))
    (set-canary-bldg-ever-seen-by-ally?! eoc #t)
    (for ([i (in-range 5)])
      (define escv (spawn-unit! w 2 'scv (+ 121.0 (* 0.35 (modulo i 3))) (+ 99.5 (* 0.4 (quotient i 3))) #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag escv) (+ frame 1200)))
    (for ([i (in-range 3)])
      (define em (spawn-unit! w 2 'marine (+ 119.0 (* 0.4 i)) 101.5 #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag em) (+ frame 1200)))
    (paint-vis-circle! (canary-world-explored-bytes w) (canary-world-vis-bytes w) 120.0 100.0 16.0)
    ;; Mixed Roach/Ling/Bane cohort (8 Roaches + 12 Lings + 4 Banes = 24 sup, < 1.50x parity, 0 siege-breakers)
    (define z-tags '())
    (for ([i (in-range 8)])
      (define r (spawn-unit! w 1 'roach (+ 108.5 (* 0.4 (modulo i 4))) (+ 99.0 (* 0.4 (quotient i 4)))))
      (set! z-tags (cons (canary-unit-tag r) z-tags)))
    (for ([i (in-range 12)])
      (define l (spawn-unit! w 1 'zergling (+ 107.0 (* 0.35 (modulo i 6))) (+ 100.5 (* 0.35 (quotient i 6)))))
      (set! z-tags (cons (canary-unit-tag l) z-tags)))
    (for ([i (in-range 4)])
      (define b (spawn-unit! w 1 'baneling (+ 107.5 (* 0.4 i)) 98.2))
      (set! z-tags (cons (canary-unit-tag b) z-tags)))
    (define teng (rt-tactics-engine-state (canary-world-runtime w)))
    (define sreg (and (tactics-engine-state? teng) (tactics-engine-state-registry teng)))
    (when sreg
      (for ([t (in-list z-tags)]) (hash-set! (squad-registry-tag-owner sreg) t 'main-army))
      (define ma (hash-ref (squad-registry-squads sreg) 'main-army #f))
      (when ma (set-squad-record-state! ma 'stage)))
    (define mst (rt-macro-engine-state (canary-world-runtime w)))
    (when (macro-engine-state? mst) (set-macro-engine-state-bo-handoff-active?! mst #t))
    (set-canary-world-minerals! w 300) (set-canary-world-gas! w 180)
    (hash-set! sst 'w51-watch-z-pf-guard #t))
  ;; Window B (44s..76s): W51-P0-2 mixed Roach/Ling/Bane vs >= 6 Sieged Tanks (#5185904)
  ;;   holds >= 15.5t standoff/redirects AND macro solver decays Banelings vs >= 6 Tanks!
  (when (fire-once? sst 'w51-s42-z-win-b sec 44.0)
    (hash-set! sst 'w51-watch-z-pf-guard #f)
    (script-w40-clear-combat-units! w)
    (for ([eu (in-list (canary-world-units w))] #:when (= (canary-unit-owner eu) 2))
      (set-canary-unit-hp! eu 0.0))
    (for ([eb (in-list (canary-world-buildings w))] #:when (= (canary-bldg-owner eb) 2))
      (set-canary-bldg-hp! eb 0.0))
    ;; 6 visible Sieged Tanks + 10 Marines at (122, 100) + unprotected outer OC at (117.5, 161.5)
    (define eoc2 (spawn-bldg! w 2 'orbital-command 117.5 161.5 #:ready? #t))
    (set-canary-bldg-ever-seen-by-ally?! eoc2 #t)
    (for ([i (in-range 6)])
      (define etk (spawn-unit! w 2 'siege-tank-sieged (+ 122.0 (* 0.8 (modulo i 3))) (+ 98.5 (* 1.2 (quotient i 3))) #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag etk) (+ frame 2000)))
    (for ([i (in-range 10)])
      (define em (spawn-unit! w 2 'marine (+ 121.0 (* 0.4 (modulo i 5))) (+ 99.0 (* 0.5 (quotient i 5))) #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag em) (+ frame 2000)))
    (paint-vis-circle! (canary-world-explored-bytes w) (canary-world-vis-bytes w) 122.0 100.0 18.0)
    ;; Mixed Zerg cohort at (105, 100) (< 1.15x parity, 0 own Tanks) + home Zerglings/Larvae for macro Baneling decay check
    (define z-tags2 '())
    (for ([i (in-range 8)])
      (define r (spawn-unit! w 1 'roach (+ 105.0 (* 0.4 (modulo i 4))) (+ 99.0 (* 0.4 (quotient i 4)))))
      (set! z-tags2 (cons (canary-unit-tag r) z-tags2)))
    (for ([i (in-range 10)])
      (define l (spawn-unit! w 1 'zergling (+ 104.0 (* 0.35 (modulo i 5))) (+ 100.5 (* 0.35 (quotient i 5)))))
      (set! z-tags2 (cons (canary-unit-tag l) z-tags2)))
    (for ([i (in-range 6)]) (spawn-unit! w 1 'zergling (+ 34.0 (* 0.4 i)) 34.0))
    (for ([k (in-range 6)]) (spawn-unit! w 1 'larva (+ 31.0 (* 0.4 k)) 30.0))
    (define teng (rt-tactics-engine-state (canary-world-runtime w)))
    (define sreg (and (tactics-engine-state? teng) (tactics-engine-state-registry teng)))
    (when sreg
      (for ([t (in-list z-tags2)]) (hash-set! (squad-registry-tag-owner sreg) t 'main-army))
      (define ma (hash-ref (squad-registry-squads sreg) 'main-army #f))
      (when ma (set-squad-record-state! ma 'stage)))
    (set-canary-world-minerals! w 620) (set-canary-world-gas! w 420)
    (hash-set! sst 'w51-watch-z-tank-bane #t))
  (when (hash-ref sst 'w51-watch-z-tank-bane #f)
    (set-canary-world-minerals! w (max 500 (canary-world-minerals w)))
    (set-canary-world-gas! w (max 340 (canary-world-gas w)))))

(define (script-w51-scen42-protoss! w sst frame sec)
  ;; Natural clock (16s..76s):
  ;; Window A (16s..44s): W51-P1-3 Sentry 75e GS ahead of Hallucination/FF + HT 10.5t PsiStorm
  ;;   ahead of Medivac Feedback/Archon merge (#5186379)
  (when (fire-once? sst 'w51-s42-p-win-a sec 16.0)
    (spawn-bldg! w 1 'nexus 56.5 34.5 #:ready? #t)
    (spawn-bldg! w 1 'nexus 38.5 66.5 #:ready? #t)
    (for ([pt (in-list '((24.0 . 24.0) (28.0 . 24.0) (32.0 . 24.0) (36.0 . 24.0)
                         (24.0 . 29.0) (38.0 . 29.0) (52.0 . 30.0) (58.0 . 30.0)))])
      (spawn-bldg! w 1 'pylon (car pt) (cdr pt) #:ready? #t))
    (for ([i (in-range 5)])
      (spawn-bldg! w 1 'warp-gate (+ 23.0 (* 2.6 i)) 26.5 #:ready? #t))
    (spawn-bldg! w 1 'cybernetics-core 25.0 21.5 #:ready? #t)
    (spawn-bldg! w 1 'twilight-council 29.0 21.5 #:ready? #t)
    (spawn-bldg! w 1 'templar-archive 33.0 21.5 #:ready? #t)
    (spawn-bldg! w 1 'robotics-facility 37.0 21.5 #:ready? #t)
    (spawn-bldg! w 1 'robotics-facility 40.5 21.5 #:ready? #t)
    (spawn-bldg! w 1 'robotics-bay 21.0 21.5 #:ready? #t)
    (set-canary-world-researched-upgrades! w '(warp-gate-research blink charge psi-storm))
    (script-w40-clear-combat-units! w)
    ;; Protoss army at (92, 92) with 2 Sentries (85e) + 2 High Templars (90e, 9.8t from Bio cluster)
    (define ma-tags '())
    (for ([i (in-range 6)])
      (define st (spawn-unit! w 1 'stalker (+ 92.5 (* 0.45 (modulo i 3))) (+ 91.5 (* 0.45 (quotient i 3)))))
      (set-canary-unit-max-hp! st 260.0) (set-canary-unit-hp! st 260.0)
      (set! ma-tags (cons (canary-unit-tag st) ma-tags)))
    (for ([i (in-range 4)])
      (define zl (spawn-unit! w 1 'zealot (+ 93.8 (* 0.4 i)) 92.0))
      (set-canary-unit-max-hp! zl 220.0) (set-canary-unit-hp! zl 220.0)
      (set! ma-tags (cons (canary-unit-tag zl) ma-tags)))
    (for ([i (in-range 2)])
      (define sn (spawn-unit! w 1 'sentry (+ 91.8 (* 0.6 i)) 92.0))
      (set-canary-unit-energy! sn 85.0)
      (set! ma-tags (cons (canary-unit-tag sn) ma-tags)))
    (for ([i (in-range 2)])
      (define ht (spawn-unit! w 1 'high-templar (+ 91.5 (* 0.5 i)) 92.4))
      (set-canary-unit-energy! ht 90.0))
    ;; Tight Terran Bio cluster at (101.2, 92.0) (9.7t from HTs, inside 10.5t scan envelope!) + 2 high-energy Medivacs
    (for ([i (in-range 10)])
      (define em (spawn-unit! w 2 'marine (+ 101.0 (* 0.28 (modulo i 5))) (+ 91.7 (* 0.28 (quotient i 5))) #:order-ab 18))
      (set-canary-unit-max-hp! em 160.0) (set-canary-unit-hp! em 160.0)
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag em) (+ frame 1400)))
    (for ([i (in-range 4)])
      (define emr (spawn-unit! w 2 'marauder (+ 101.2 (* 0.35 i)) 92.4 #:order-ab 18))
      (set-canary-unit-max-hp! emr 240.0) (set-canary-unit-hp! emr 240.0)
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag emr) (+ frame 1400)))
    (for ([i (in-range 2)])
      (define emd (spawn-unit! w 2 'medivac (+ 101.8 (* 0.6 i)) 93.0 #:order-ab 18))
      (set-canary-unit-energy! emd 140.0)
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag emd) (+ frame 1400)))
    (paint-vis-circle! (canary-world-explored-bytes w) (canary-world-vis-bytes w) 97.0 92.0 20.0)
    (define teng (rt-tactics-engine-state (canary-world-runtime w)))
    (define sreg (and (tactics-engine-state? teng) (tactics-engine-state-registry teng)))
    (when sreg
      (for ([t (in-list ma-tags)]) (hash-set! (squad-registry-tag-owner sreg) t 'main-army))
      (define ma (hash-ref (squad-registry-squads sreg) 'main-army #f))
      (when ma (set-squad-record-state! ma 'commit)))
    (define mst (rt-macro-engine-state (canary-world-runtime w)))
    (when (macro-engine-state? mst) (set-macro-engine-state-bo-handoff-active?! mst #t))
    (set-canary-world-minerals! w 300) (set-canary-world-gas! w 200)
    (hash-set! sst 'w51-watch-sentry-ht #t))
  ;; Window B (46s..76s): W51-P1-3 Robo waste cap (#5186972): already 1 Warp Prism + 2 Observers (0 cloak)
  ;;   and Immortal/Colossus combat deficit -> queues 0 extra Warp Prisms or Observers, trains combat Robo units!
  (when (fire-once? sst 'w51-s42-p-win-b sec 46.0)
    (hash-set! sst 'w51-watch-sentry-ht #f)
    (script-w40-clear-combat-units! w)
    (for ([eu (in-list (canary-world-units w))] #:when (= (canary-unit-owner eu) 2))
      (set-canary-unit-hp! eu 0.0))
    (for ([i (in-range 10)]) (spawn-unit! w 1 'stalker (+ 46.0 (* 0.4 i)) 35.0))
    (for ([i (in-range 6)]) (spawn-unit! w 1 'zealot (+ 48.0 (* 0.4 i)) 36.0))
    (spawn-unit! w 1 'warp-prism 44.0 34.0)
    (spawn-unit! w 1 'observer 45.0 34.0)
    (spawn-unit! w 1 'observer 45.5 34.5)
    ;; Distant Terran Bio+Tank army (0 cloak, heavy ground -> high Immortal/Colossus combat deficit)
    (for ([i (in-range 14)])
      (define em (spawn-unit! w 2 'marine (+ 140.0 (* 0.4 (modulo i 7))) (+ 142.0 (* 0.4 (quotient i 7))) #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag em) (+ frame 1800)))
    (for ([i (in-range 6)])
      (define emr (spawn-unit! w 2 'marauder (+ 140.0 (* 0.45 i)) 144.0 #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag emr) (+ frame 1800)))
    (for ([i (in-range 4)])
      (define etk (spawn-unit! w 2 'siege-tank-sieged (+ 142.0 (* 0.9 i)) 146.0 #:order-ab 18))
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag etk) (+ frame 1800)))
    (set-canary-world-minerals! w 950) (set-canary-world-gas! w 550)
    (hash-set! sst 'w51-watch-robo-waste #t))
  (when (hash-ref sst 'w51-watch-robo-waste #f)
    (set-canary-world-minerals! w (max 800 (canary-world-minerals w)))
    (set-canary-world-gas! w (max 450 (canary-world-gas w)))))

(define (script-w51-scen42-terran! w sst frame sec)
  ;; Natural clock (16s..56s):
  ;; W51-P1-5 (#5185645/#5186376): Terran Bio + 6 Siege Tanks push tethers Bio advance/commit
  ;; within <= 10.5t of friendly Tank cluster centroid (inside 13.0t Tank fire umbrella)!
  (when (fire-once? sst 'w51-s42-t-init sec 16.0)
    (for ([k (in-range 14)]) (spawn-bldg! w 1 'supply-depot-lowered (+ 18.0 (* 1.4 k)) 20.5 #:ready? #t))
    (unless (ally-has-prereq? w 'barracks) (spawn-bldg! w 1 'barracks 28.0 26.0 #:ready? #t))
    (unless (ally-has-prereq? w 'factory) (spawn-bldg! w 1 'factory 32.0 26.0 #:ready? #t))
    (unless (ally-has-prereq? w 'starport) (spawn-bldg! w 1 'starport 36.0 26.0 #:ready? #t))
    (script-w40-clear-combat-units! w)
    (define ma-tags '())
    ;; 6 Siege Tanks (3 sieged + 3 unsieged) at (82, 82)
    (for ([i (in-range 3)])
      (define tk (spawn-unit! w 1 'siege-tank-sieged (+ 81.5 (* 0.8 i)) 82.0))
      (set! ma-tags (cons (canary-unit-tag tk) ma-tags)))
    (for ([i (in-range 3)])
      (define tk (spawn-unit! w 1 'siege-tank (+ 81.5 (* 0.8 i)) 83.2))
      (set! ma-tags (cons (canary-unit-tag tk) ma-tags)))
    ;; Bio (14 Marines + 6 Marauders) stretched 12.5t ahead of Tanks at (94.5, 82)
    (for ([i (in-range 14)])
      (define mu (spawn-unit! w 1 'marine (+ 94.0 (* 0.35 (modulo i 7))) (+ 81.5 (* 0.4 (quotient i 7)))))
      (set! ma-tags (cons (canary-unit-tag mu) ma-tags)))
    (for ([i (in-range 6)])
      (define mr (spawn-unit! w 1 'marauder (+ 94.5 (* 0.4 (modulo i 3))) (+ 82.8 (* 0.4 (quotient i 3)))))
      (set! ma-tags (cons (canary-unit-tag mr) ma-tags)))
    ;; Enemy Protoss force at (108, 82): 26t from Tanks (outside 13t Tank umbrella, <= 28t from vanguard)
    (define enx (spawn-bldg! w 2 'nexus 112.0 82.0 #:ready? #t))
    (set-canary-bldg-ever-seen-by-ally?! enx #t)
    (for ([i (in-range 6)])
      (define es (spawn-unit! w 2 'stalker (+ 107.5 (* 0.45 (modulo i 3))) (+ 81.5 (* 0.5 (quotient i 3))) #:order-ab 18))
      (set-canary-unit-max-hp! es 260.0) (set-canary-unit-hp! es 260.0)
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag es) (+ frame 2000)))
    (for ([i (in-range 4)])
      (define ez (spawn-unit! w 2 'zealot (+ 106.5 (* 0.4 i)) 82.0 #:order-ab 18))
      (set-canary-unit-max-hp! ez 220.0) (set-canary-unit-hp! ez 220.0)
      (hash-set! (canary-world-enemy-reveal-ht w) (canary-unit-tag ez) (+ frame 2000)))
    (paint-vis-circle! (canary-world-explored-bytes w) (canary-world-vis-bytes w) 100.0 82.0 24.0)
    (define teng (rt-tactics-engine-state (canary-world-runtime w)))
    (define sreg (and (tactics-engine-state? teng) (tactics-engine-state-registry teng)))
    (when sreg
      (for ([t (in-list ma-tags)]) (hash-set! (squad-registry-tag-owner sreg) t 'main-army))
      (define ma (hash-ref (squad-registry-squads sreg) 'main-army #f))
      (when ma (set-squad-record-state! ma 'commit)))
    (define mst (rt-macro-engine-state (canary-world-runtime w)))
    (when (macro-engine-state? mst) (set-macro-engine-state-bo-handoff-active?! mst #t))
    (set-canary-world-minerals! w 350) (set-canary-world-gas! w 150)
    (hash-set! sst 'w51-watch-biotank-sync #t)))

;; =============================================================================
;; 10. Closed-Loop Step & Subrun Runner
;; =============================================================================

(define (record-step-metrics! w step-res)
  (define frame (canary-world-frame w))
  (define sec (/ (exact->inexact frame) SC2-FASTER-FPS))
  (define tel (hash-ref step-res 'telemetry (hasheq)))
  (define rush-p (exact->inexact (hash-ref tel 'rush-posterior 0.0)))
  (when (> rush-p (canary-world-owm-rush-peak w))
    (set-canary-world-owm-rush-peak! w rush-p))

  (define w-tgt (hash-ref tel 'target-workers 0))
  (when (and (>= sec 240.0) (> w-tgt 0) (<= w-tgt 16))
    (set-canary-world-w16-freeze-frames-post4m!
     w (+ (canary-world-w16-freeze-frames-post4m w) 1)))

  (define-values (sup-used _sup-cap) (recompute-ally-supply w))
  (when (< sup-used 185)
    (define m (canary-world-minerals w))
    (when (> m (canary-world-peak-unspent-min-sub185 w))
      (set-canary-world-peak-unspent-min-sub185! w m))
    (set-canary-world-sum-unspent-min-sub185!
     w (+ (canary-world-sum-unspent-min-sub185 w) (exact->inexact m)))
    (set-canary-world-samples-sub185! w (add1 (canary-world-samples-sub185 w))))

  (define live-workers
    (count (lambda (u)
             (and (= (canary-unit-owner u) 1)
                  (> (canary-unit-hp u) 0.0)
                  (memq (canary-unit-type u) '(scv probe drone))))
           (canary-world-units w)))
  (define live-combat
    (count (lambda (u)
             (and (= (canary-unit-owner u) 1)
                  (> (canary-unit-hp u) 0.0)
                  (not (canary-unit-in-bunker-tag u))
                  (not (memq (canary-unit-type u)
                             '(scv probe drone mule larva egg overlord overlord-transport
                                   overseer observer medivac warp-prism warp-prism-phasing
                                   raven queen high-templar sentry oracle infestor viper
                                   disruptor disruptor-phased adept-phase-shift
                                   spine-crawler-uprooted spore-crawler-uprooted)))))
           (canary-world-units w)))
  (when (> live-combat (canary-world-peak-combat-cnt w))
    (set-canary-world-peak-combat-cnt! w live-combat))
  (set-canary-world-combat-tl-rev!
   w (cons (cons frame live-combat) (canary-world-combat-tl-rev w)))

  (define sst (canary-world-script-state w))
  (when (and (>= sec 360.0) (not (hash-ref sst 'sampled-6m00 #f)))
    (hash-set! sst 'sampled-6m00 #t)
    (set-canary-world-workers-at-6m00! w live-workers))
  (when (and (>= sec 405.0) (not (hash-ref sst 'sampled-6m45 #f)))
    (hash-set! sst 'sampled-6m45 #t)
    (set-canary-world-workers-at-6m45! w live-workers)
    (define q-cnt
      (max (hash-ref (canary-world-produced-counts w) 'queen 0)
           (count (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0) (eq? (canary-unit-type u) 'queen)))
                  (canary-world-units w))))
    (define sp-cnt
      (count (lambda (b) (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0) (eq? (canary-bldg-type b) 'spore-crawler)))
             (canary-world-buildings w)))
    (set-canary-world-queens-by-6m45! w (max (canary-world-queens-by-6m45 w) q-cnt))
    (set-canary-world-spores-by-6m45! w (max (canary-world-spores-by-6m45 w) sp-cnt)))
  (when (and (>= sec 450.0) (not (hash-ref sst 'sampled-7m30 #f)))
    (hash-set! sst 'sampled-7m30 #t)
    (set-canary-world-workers-at-7m30! w live-workers)
    (set-canary-world-worker-target-at-7m30! w w-tgt))
  (when (<= sec 660.0)
    (define upgs (canary-world-researched-upgrades w))
    (define has-w2?
      (or (memq 'zerg-melee-weapons-2 upgs)
          (memq 'zerg-missile-weapons-2 upgs)))
    (define has-a2? (memq 'zerg-ground-armor-2 upgs))
    (when (and has-w2? has-a2?)
      (set-canary-world-upg-22-by-11m?! w #t)))

  ;; Wave 34 Canary-8 metrics:
  ;; (a) Lone passive enemy scout worker inside Main (1:00..2:30): <= 1 peeled worker
  (when (and (>= sec 60.0) (< sec 150.0))
    (define leased-def (hash-ref tel 'leased-def-worker-tags '()))
    (define atk-workers
      (count (lambda (u)
               (and (= (canary-unit-owner u) 1)
                    (> (canary-unit-hp u) 0.0)
                    (memq (canary-unit-type u) '(scv probe drone))
                    (= (canary-unit-order-ab-id u) 23)))
             (canary-world-units w)))
    (define peeled-now (max (if (list? leased-def) (length leased-def) 0) atk-workers))
    (when (> peeled-now (hash-ref sst 'peak-lone-scout-peeled-workers 0))
      (hash-set! sst 'peak-lone-scout-peeled-workers peeled-now)))

  ;; (b) Unmerged 'reinforce-staging home units NEVER swept into CG 1
  (define reinf-tags (hash-ref tel 'reinforce-staging-tags '()))
  (when (and (list? reinf-tags) (pair? reinf-tags))
    (define cg1-set
      (list->seteqv (append (vector-ref (canary-world-wire-cgs w) 1)
                            (hash-ref (canary-world-ctrl-cgs w) 1 '()))))
    (define swept-cnt (count (lambda (t) (set-member? cg1-set t)) reinf-tags))
    (when (> swept-cnt 0)
      (hash-update! sst 'reinforce-swept-into-cg1 (lambda (v) (+ v swept-cnt)) 0)))

  ;; (c) 7:00..9:00 outer-base pokes: G* > 0 retained & W* >= 38 on 3+ bases
  (when (and (>= sec 420.0) (<= sec 540.0))
    (define rdy-ths
      (count (lambda (b)
               (and (= (canary-bldg-owner b) 1)
                    (> (canary-bldg-hp b) 0.0)
                    (>= (canary-bldg-build-progress b) 1.0)
                    (not (canary-bldg-flying? b))
                    (memq (canary-bldg-type b) '(hatchery lair hive command-center orbital-command planetary-fortress nexus))))
             (canary-world-buildings w)))
    (define rdy-gas
      (count (lambda (b)
               (and (= (canary-bldg-owner b) 1)
                    (> (canary-bldg-hp b) 0.0)
                    (>= (canary-bldg-build-progress b) 1.0)
                    (memq (canary-bldg-type b) '(extractor refinery assimilator))))
             (canary-world-buildings w)))
    (when (> rdy-ths (hash-ref sst 'peak-ready-bases-7to9m 0))
      (hash-set! sst 'peak-ready-bases-7to9m rdy-ths))
    (when (and (>= rdy-ths 3) (> w-tgt 0))
      (hash-set! sst 'min-wstar-3b-7to9m
                 (min w-tgt (hash-ref sst 'min-wstar-3b-7to9m 999))))
    (define g-star (hash-ref step-res 'desired-gas-workers #f))
    (when (and (real? g-star) (>= rdy-gas 1) (>= (canary-world-minerals w) 75))
      (hash-update! sst 'gstar-poke-samples add1 0)
      (hash-set! sst 'min-gstar-7to9m
                 (min (exact-round g-star) (hash-ref sst 'min-gstar-7to9m 999)))))

  ;; Wave 35 Canary-10 metrics:
  ;; (1) Unscouted PvP B* <= 2 while eB <= 1, army-supply < 28, and sec < 390.0
  (when (and (eq? (canary-world-race w) 'Protoss)
             (eq? (canary-world-enemy-race w) 'Protoss)
             (< sec 390.0))
    (define seen-eths
      (count (lambda (b)
               (and (= (canary-bldg-owner b) 2) (> (canary-bldg-hp b) 0.0)
                    (eq? (canary-bldg-type b) 'nexus)
                    (canary-bldg-ever-seen-by-ally? b)))
             (canary-world-buildings w)))
    (define hall-pvp-ht (hash-ref sst 'hallucinated-unit-expire-ht #f))
    (define army-sup
      (for/fold ([s 0.0]) ([u (in-list (canary-world-units w))]
                           #:when (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0)
                                       (not (and (hash? hall-pvp-ht) (hash-has-key? hall-pvp-ht (canary-unit-tag u))))
                                       (not (memq (canary-unit-type u) '(probe observer)))))
        (+ s (unit-supply-weight (canary-unit-type u)))))
    (define pline (hash-ref tel 'priority-log-line ""))
    (define m-bs (and (string? pline) (regexp-match #rx"B\\*=([0-9]+)" pline)))
    (define bstar (if m-bs (or (string->number (cadr m-bs)) 1) 1))
    (define own-nxs
      (count (lambda (b) (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0) (eq? (canary-bldg-type b) 'nexus)))
             (canary-world-buildings w)))
    (when (and (<= seen-eths 1) (< army-sup 28.0) (or (> bstar 2) (> own-nxs 2)))
      (hash-update! sst 'pvp-unscouted-bstar-gt2-violations add1 0)))

  ;; (2) Watchtower CG 9 scout hold & capture
  (define wt-u
    (findf (lambda (nu) (and (= (canary-unit-owner nu) 3) (eq? (canary-unit-type nu) 'xelnaga-tower)))
           (canary-world-units w)))
  (when wt-u
    (define cg9-tags (vector-ref (canary-world-wire-cgs w) 9))
    (when (for/or ([t (in-list cg9-tags)])
            (define au (findf (lambda (u) (= (canary-unit-tag u) t)) (canary-world-units w)))
            (and au (memq (canary-unit-type au) '(zergling marine reaper zealot adept))))
      (hash-set! sst 'watchtower-cg9-bound #t))
    (when (for/or ([au (in-list (canary-world-units w))])
            (and (= (canary-unit-owner au) 1) (> (canary-unit-hp au) 0.0)
                 (<= (dist2d (canary-unit-x au) (canary-unit-y au)
                             (canary-unit-x wt-u) (canary-unit-y wt-u))
                     2.5)))
      (hash-set! sst 'watchtower-captured #t))
    (when (< (hash-ref sst 'watchtower-arrived-tag -1) 0)
      (define arrived-u
        (for/or ([t (in-list cg9-tags)])
          (define au (findf (lambda (u) (= (canary-unit-tag u) t)) (canary-world-units w)))
          (and au (> (canary-unit-hp au) 0.0)
               (<= (dist2d (canary-unit-x au) (canary-unit-y au)
                           (canary-unit-x wt-u) (canary-unit-y wt-u))
                   2.6)
               au)))
      (when arrived-u
        (hash-set! sst 'watchtower-arrived-tag (canary-unit-tag arrived-u)))))

  ;; Wave 36 Canary-12 metrics:
  ;; (1) Rejected Creep Tumor 1733 is NOT bricked in used-tumors on 1st attempt
  (define rej-tid (hash-ref sst 'inject-1733-reject-tag -1))
  (when (and (> rej-tid 0)
             (hash-ref sst 'injected-1733-reject-done? #f)
             (not (hash-ref sst 'checked-rejected-tumor-unbricked? #f)))
    (hash-set! sst 'checked-rejected-tumor-unbricked? #t)
    (hash-set! sst 'rejected-tumor-not-bricked?
               (not (set-member? (live-bot-runtime-used-creep-tumors (canary-world-runtime w)) rej-tid))))
  ;; (2) Deep-fog 1-base 2-gas OWM eB at f >= 8000 & PvZ peaceful Pool-first latch clear < 4368f
  (define owm-inst (rt-opponent-world-model (canary-world-runtime w)))
  (when (and owm-inst (>= frame 8000))
    (define eb-now (owm-estimated-enemy-bases owm-inst))
    (when (> eb-now (hash-ref sst 'owm-deepfog-peak-eb-ge8000 0))
      (hash-set! sst 'owm-deepfog-peak-eb-ge8000 eb-now)))
  (when (and owm-inst (<= 1750 frame 4300) (hash-ref sst 'peaceful-nat #f))
    (unless (owm-early-pool-latched? owm-inst)
      (hash-set! sst 'pvz-peaceful-pool-cleared-early? #t)))
  ;; (3) 2-base >= 44w Terran under defend-rush starts Armory / EBay scaling upgrades
  (when (and (eq? (canary-world-race w) 'Terran)
             (eq? (hash-ref tel 'posture #f) 'defend-rush)
             (>= live-workers 44))
    (for* ([b (in-list (canary-world-buildings w))]
           #:when (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                       (memq (canary-bldg-type b) '(engineering-bay armory)))
           [o (in-list (canary-bldg-orders b))]
           #:when (eq? (canary-order-kind o) 'research))
      (hash-update! sst 'tvt-defend-rush-2b-upg-ticks add1 0)))

  ;; Wave 37 Canary-14 metrics:
  (define mst (rt-macro-engine-state (canary-world-runtime w)))
  (define act-pb (and (macro-engine-state? mst) (macro-engine-state-active-playbook mst)))
  (define act-pb-id (and (bo-playbook? act-pb) (bo-playbook-id act-pb)))
  (when (and (< sec 245.0) (eq? act-pb-id 'ZvX-ANTI-EARLY-RUSH))
    (hash-update! sst 'zvp-false-anti-early-rush-branches add1 0))
  (when (eq? act-pb-id 'PvT-ANTI-1BASE-PROXY)
    (hash-set! sst 'pvt-entered-anti-1base-proxy #t))
  (when (and (hash-ref sst 'pvt-entered-anti-1base-proxy #f)
             (eq? act-pb-id 'PvT-19-NEXUS-BLINK-COLOSSUS))
    (hash-set! sst 'pvt-deescalated-to-macro #t))
  (when (and (>= sec 240.0) (not (hash-ref sst 'sampled-4m00 #f)))
    (hash-set! sst 'sampled-4m00 #t)
    (define dr-eggs
      (count (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0)
                              (eq? (canary-unit-type u) 'egg) (eq? (canary-unit-morph-sym u) 'drone)))
             (canary-world-units w)))
    (hash-set! sst 'drones-at-4m00 (+ live-workers dr-eggs))
    (hash-set! sst 'hatcheries-at-4m00
               (count (lambda (b) (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                                       (memq (canary-bldg-type b) '(hatchery lair hive))))
                      (canary-world-buildings w))))
  (when (for*/or ([b (in-list (canary-world-buildings w))]
                  #:when (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0))
                  [o (in-list (canary-bldg-orders b))])
          (and (eq? (canary-order-kind o) 'research)
               (memq (canary-order-sym o) '(seismic-spines adaptive-talons))))
    (hash-set! sst 'lurker-upg-started #t))
  (when (and (hash-ref sst 'observer-watch-active #f) (macro-engine-state? mst))
    (define cmix (macro-engine-state-last-comp-mix mst))
    (define vw (+ (hash-ref cmix 'viking-fighter 0.0) (hash-ref cmix 'viking 0.0)))
    (when (> vw (hash-ref sst 'peak-observer-viking-weight 0.0))
      (hash-set! sst 'peak-observer-viking-weight vw)))
  (when (hash-ref sst 'convoy-watch-active #f)
    (define st-set (hash-ref sst 'convoy-stalker-tags '()))
    (define im-set (hash-ref sst 'convoy-immortal-tags '()))
    (define teng-cv (rt-tactics-engine-state (canary-world-runtime w)))
    (define sreg-cv (and (tactics-engine-state? teng-cv) (tactics-engine-state-registry teng-cv)))
    (define (in-main-convoy? tag)
      (or (not sreg-cv)
          (not (memq (squad-registry-owner-of sreg-cv tag) '(harass-prong-a harass-prong-b recon-scout)))))
    (define stks (filter (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0)
                                          (memv (canary-unit-tag u) st-set)
                                          (in-main-convoy? (canary-unit-tag u))))
                         (canary-world-units w)))
    (define imms (filter (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0)
                                          (memv (canary-unit-tag u) im-set)
                                          (in-main-convoy? (canary-unit-tag u))))
                         (canary-world-units w)))
    (when (and (pair? stks) (pair? imms))
      (define scx (/ (for/fold ([s 0.0]) ([u (in-list stks)]) (+ s (canary-unit-x u))) (exact->inexact (length stks))))
      (define scy (/ (for/fold ([s 0.0]) ([u (in-list stks)]) (+ s (canary-unit-y u))) (exact->inexact (length stks))))
      (define icx (/ (for/fold ([s 0.0]) ([u (in-list imms)]) (+ s (canary-unit-x u))) (exact->inexact (length imms))))
      (define icy (/ (for/fold ([s 0.0]) ([u (in-list imms)]) (+ s (canary-unit-y u))) (exact->inexact (length imms))))
      (define sep (dist2d scx scy icx icy))
      (when (and (> (dist2d icx icy 162.0 162.0) 20.0)
                 (> (dist2d scx scy 162.0 162.0) 16.0)
                 (> sep (hash-ref sst 'max-stalker-immortal-march-sep 0.0)))
        (hash-set! sst 'max-stalker-immortal-march-sep sep))
      (define sxy (hash-ref sst 'convoy-start-imm-xy '(66.0 . 65.5)))
      (define adv (dist2d icx icy (car sxy) (cdr sxy)))
      (when (> adv (hash-ref sst 'immortal-march-advance-tiles 0.0))
        (hash-set! sst 'immortal-march-advance-tiles adv))))

  ;; Wave 38 Canary-16 metrics:
  (when (and (macro-engine-state? mst) (macro-engine-state-bo-handoff-active? mst))
    (hash-set! sst 'tvt-handoff-unlatched #t))
  (when (and (<= 70.0 sec 92.0) (eq? act-pb-id 'TvX-ANTI-PROXY-BUNKER-TANK))
    (hash-update! sst 'tvp-false-anti-proxy-ticks add1 0))
  (when (and (hash-ref sst 'tvp-ghost-stage-ready #f) (macro-engine-state? mst))
    (define gw (hash-ref (macro-engine-state-last-comp-mix mst) 'ghost 0.0))
    (when (> gw (hash-ref sst 'peak-tvp-ghost-weight 0.0))
      (hash-set! sst 'peak-tvp-ghost-weight gw)))
  (when (hash-ref sst 'zerg-late-macro-watch #f)
    (when (and (> w-tgt 0) (<= 485.0 sec 572.0) (< sup-used 180))
      (hash-set! sst 'min-zerg-macro-wstar (min w-tgt (hash-ref sst 'min-zerg-macro-wstar 999))))
    (when (>= sup-used 185)
      (hash-set! sst 'peak-zerg-late-ground-sup (max sup-used (hash-ref sst 'peak-zerg-late-ground-sup 0))))
    (define l2s (rt-l2-scratch (canary-world-runtime w)))
    (define ctab (hash-ref l2s 'v2-construction-table #f))
    (when (or (vector? (hash-ref l2s 'v2-pending-expand-escrow #f))
              (and (hash? ctab)
                   (for/or ([(_k cr) (in-hash ctab)])
                     (and (vector? cr) (eq? (vector-ref cr 0) 'walking-to-reveal)
                          (eq? (vector-ref cr 2) 'expand) (>= (vector-ref cr 7) 300)))))
      (hash-update! sst 'fogged-expand-escrow-ticks add1 0))
    (define has-uc? (for/or ([b (in-list (canary-world-buildings w))])
                      (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0) (eq? (canary-bldg-type b) 'ultralisk-cavern))))
    (define has-gs? (for/or ([b (in-list (canary-world-buildings w))])
                      (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                           (or (eq? (canary-bldg-type b) 'greater-spire)
                               (ormap (lambda (o) (eq? (canary-order-sym o) 'greater-spire)) (canary-bldg-orders b))))))
    (define morphing-bls
      (count (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0) (eq? (canary-unit-type u) 'brood-lord-cocoon)))
             (canary-world-units w)))
    (define t3-born (+ (hash-ref (canary-world-produced-counts w) 'brood-lord 0)
                       (hash-ref (canary-world-produced-counts w) 'ultralisk 0)
                       morphing-bls))
    (when (and has-uc? has-gs? (< t3-born 3) (< (canary-world-gas w) 700))
      (hash-update! sst 'dual-t3-zero-unit-violations add1 0)))
  (when (and (hash-ref sst 'pvt-1base-post-decay-watch #f) owm-inst (>= sec 276.0))
    (define eb1 (owm-estimated-enemy-bases owm-inst))
    (hash-set! sst 'post-decay-owm-eb-max (max eb1 (hash-ref sst 'post-decay-owm-eb-max 0)))
    (define gws (count (lambda (b) (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                                        (memq (canary-bldg-type b) '(gateway warp-gate))))
                       (canary-world-buildings w)))
    (define nxs (count (lambda (b) (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0) (eq? (canary-bldg-type b) 'nexus)))
                       (canary-world-buildings w)))
    (when (and (<= eb1 1) (or (< gws 3) (> nxs 2)) (> nxs 2))
      (hash-update! sst 'protoss-3rd-nexus-under-1base-violations add1 0)))

  ;; Wave 39 Canary-18 metrics:
  (when (hash-ref sst 'watch-6b-cg8-crisis #f)
    (when (eq? (hash-ref tel 'posture #f) 'defend-rush)
      (hash-update! sst 'outer-6b-defend-rush-ticks add1 0))
    (define cg8 (vector-ref (canary-world-wire-cgs w) 8))
    (when (and (memv (hash-ref sst 'w39-unbound-ebay-tag -1) cg8)
               (memv (hash-ref sst 'w39-unbound-armory-tag -1) cg8))
      (hash-set! sst 'cg8-bound-ebay-and-armory #t))
    (define pline-w39 (hash-ref tel 'priority-log-line ""))
    (define armory-busy?
      (for*/or ([b (in-list (canary-world-buildings w))]
                #:when (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0) (eq? (canary-bldg-type b) 'armory))
                [o (in-list (canary-bldg-orders b))])
        (eq? (canary-order-kind o) 'research)))
    (when (and (string? pline-w39)
               (string-contains? pline-w39 "terran-vehicle-and-ship-plating-1")
               (not armory-busy?))
      (hash-update! sst 'sav-plating1-freeze-ticks add1 0))
    (for* ([b (in-list (canary-world-buildings w))]
           #:when (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0))
           [o (in-list (canary-bldg-orders b))]
           #:when (eq? (canary-order-kind o) 'research))
      (when (memq (canary-order-sym o)
                  '(terran-infantry-weapons-1 terran-infantry-armor-1
                    terran-infantry-weapons-2 terran-infantry-armor-2))
        (hash-set! sst 'w39-infantry-upg-started #t))
      (when (memq (canary-order-sym o)
                  '(terran-vehicle-weapons-1 terran-ship-weapons-1 terran-vehicle-and-ship-plating-1))
        (hash-set! sst 'w39-veh-ship-upg-started #t))))
  (when (eq? (canary-world-subrun-id w) 'protoss_vc_followup_grad_and_4nexus_6fac)
    (define rt0 (canary-world-runtime w))
    (when (eq? (live-bot-runtime-posture rt0) 'cheese-commit)
      (hash-set! sst 'vc-saw-cheese-commit #t))
    (when (and (< sec 198.0)
               (eq? (rt-cheese-phase rt0) 'follow-up)
               (eq? act-pb-id 'PvT-19-NEXUS-BLINK-COLOSSUS)
               (not (eq? (live-bot-runtime-posture rt0) 'cheese-commit)))
      (hash-set! sst 'vc-graduated-to-followup-pb #t)))
  (when (hash-ref sst 'watch-35pct-peel #f)
    (define teng (rt-tactics-engine-state (canary-world-runtime w)))
    (when (tactics-engine-state? teng)
      (define sreg (tactics-engine-state-registry teng))
      (define hd-ts (squad-registry-tags-for sreg 'home-defense))
      (define ma-ts (squad-registry-tags-for sreg 'main-army))
      (define (sup-of ts)
        (for/fold ([s 0.0]) ([u (in-list (canary-world-units w))]
                             #:when (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0)
                                         (memv (canary-unit-tag u) ts)))
          (+ s (unit-supply-weight (canary-unit-type u)))))
      (define hd-s (sup-of hd-ts))
      (define ma-s (sup-of ma-ts))
      (define tot-s (+ hd-s ma-s))
      (when (and (>= (length hd-ts) 4) (> tot-s 10.0))
        (hash-set! sst 'peel-peak-hd-count (max (length hd-ts) (hash-ref sst 'peel-peak-hd-count 0)))
        (hash-set! sst 'peel-max-hd-frac (max (/ hd-s tot-s) (hash-ref sst 'peel-max-hd-frac 0.0)))
        (hash-set! sst 'peel-min-ma-frac (min (/ ma-s tot-s) (hash-ref sst 'peel-min-ma-frac 1.0))))))
  (record-w40-step-metrics! w sst tel mst sup-used step-res)
  (record-w47-metrics! w sst step-res)
  (record-w48-metrics! w sst step-res))

(define (record-w40-step-metrics! w sst tel mst sup-used step-res)
  (define teng (rt-tactics-engine-state (canary-world-runtime w)))
  (define sreg (and (tactics-engine-state? teng) (tactics-engine-state-registry teng)))
  (define ma-sq (and sreg (hash-ref (squad-registry-squads sreg) 'main-army #f)))
  (define ma-st (and ma-sq (squad-record-state ma-sq)))
  (when (and (hash-ref sst 'watch-pvt-5base-comp #f) (macro-engine-state? mst))
    (define cmix (macro-engine-state-last-comp-mix mst))
    (when (> (hash-count cmix) 0)
      (define zs (+ (hash-ref cmix 'zealot 0.0) (hash-ref cmix 'stalker 0.0)))
      (define wp (hash-ref cmix 'warp-prism 0.0))
      (hash-update! sst 'pvt-5b-comp-samples add1 0)
      (hash-set! sst 'pvt-5b-min-zealot-stalker-share (min zs (hash-ref sst 'pvt-5b-min-zealot-stalker-share 1.0)))
      (hash-set! sst 'pvt-5b-max-warp-prism-share (max wp (hash-ref sst 'pvt-5b-max-warp-prism-share 0.0)))
      (when (> (hash-ref cmix 'high-templar 0.0) 0.0)
        (hash-set! sst 'pvt-5b-saw-ht-share #t)))
    (define ptag (hash-ref sst 'w40-escort-prism-tag -1))
    (when (and sreg (> ptag 0) (eq? (squad-registry-owner-of sreg ptag) 'main-army))
      (hash-set! sst 'escort-prism-attached-main-army #t)))
  (when (and (hash-ref sst 'watch-30sup-regroup #f) ma-st)
    (if (eq? ma-st 'commit)
        (hash-update! sst 'subparity-30sup-premature-commits add1 0)
        (hash-update! sst 'subparity-30sup-regroup-holds add1 0)))
  (when (and (hash-ref sst 'watch-cohesion-pullback #f) ma-st)
    (when (eq? ma-st 'commit) (hash-set! sst 'cohesion-saw-full-commit #t))
    (when (hash-ref sst 'watch-casualty-pullback-active #f)
      (when (memq ma-st '(regroup stage)) (hash-set! sst 'depleted-vanguard-pulled-back-regroup #t))
      (when (and (eq? ma-st 'commit) sreg)
        (for ([rtg (in-list (hash-ref sst 'w40-rear-reinforce-tags '()))])
          (define ru (findf (lambda (u) (and (= (canary-unit-tag u) rtg) (> (canary-unit-hp u) 0.0))) (canary-world-units w)))
          (when (and ru (eq? (squad-registry-owner-of sreg rtg) 'main-army)
                     (> (dist2d (canary-unit-x ru) (canary-unit-y ru) 125.0 125.0) 16.0))
            (hash-update! sst 'gt16t-midmap-commit-merge-violations add1 0))))))
  (when (and (hash-ref sst 'watch-turtle-standoff #f) ma-st)
    (if (eq? ma-st 'commit)
        (hash-update! sst 'turtle-losing-commit-violations add1 0)
        (hash-update! sst 'turtle-standoff-or-hold-ticks add1 0)))
  (when (and (hash-ref sst 'watch-zerg-cap-air-phase1 #f) (macro-engine-state? mst))
    (define cm1 (macro-engine-state-last-comp-mix mst))
    (when (>= (hash-ref cm1 'corruptor 0.0) 0.20)
      (hash-set! sst 'zerg-saw-cap-air-comp #t)))
  (when (and (hash-ref sst 'watch-zerg-broodlord-headroom #f) (macro-engine-state? mst))
    (define cm2 (macro-engine-state-last-comp-mix mst))
    (when (and (not (macro-engine-state-cap-air-latched? mst))
               (<= (hash-ref cm2 'corruptor 1.0) 0.15))
      (hash-set! sst 'zerg-unlatched-cap-air #t))
    (when (and (hash-ref sst 'zerg-saw-cap-air-comp #f)
               (<= (hash-ref cm2 'corruptor 1.0) 0.15)
               (> (hash-ref cm2 'brood-lord 0.0) 0.0))
      (hash-set! sst 'zerg-unlatched-cap-air #t))
    (define corr-now
      (count (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0)
                              (or (eq? (canary-unit-type u) 'corruptor)
                                  (and (eq? (canary-unit-type u) 'egg) (eq? (canary-unit-morph-sym u) 'corruptor)))))
             (canary-world-units w)))
    (hash-set! sst 'peak-corruptor-count-post-air (max corr-now (hash-ref sst 'peak-corruptor-count-post-air 0)))
    (when (and (> corr-now 12) (> sup-used 192) (= (hash-ref sst 'brood-lord-1372-morphs 0) 0))
      (hash-update! sst 'corruptor-gt190-headroom-violations add1 0)))
  (when (hash-ref sst 'watch-200cap-no-sav-muta #f)
    (define pl200 (hash-ref tel 'priority-log-line ""))
    (when (and (string? pl200) (string-contains? pl200 "sav=mutalisk"))
      (hash-update! sst 'sav-mutalisk-at-200-violations add1 0)))
  (when (and (hash-ref sst 'watch-spire-parallel-and-antimuta #f) (macro-engine-state? mst))
    (define cm-z (macro-engine-state-last-comp-mix mst))
    (hash-set! sst 'peak-antimuta-mutalisk-share
               (max (hash-ref cm-z 'mutalisk 0.0) (hash-ref sst 'peak-antimuta-mutalisk-share 0.0)))
    (define evo-r? (for*/or ([b (in-list (canary-world-buildings w))]
                             #:when (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0) (eq? (canary-bldg-type b) 'evolution-chamber))
                             [o (in-list (canary-bldg-orders b))]) (eq? (canary-order-kind o) 'research)))
    (define sp-sym (for*/or ([b (in-list (canary-world-buildings w))]
                             #:when (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0) (memq (canary-bldg-type b) '(spire greater-spire)))
                             [o (in-list (canary-bldg-orders b))])
                     (and (eq? (canary-order-kind o) 'research) (canary-order-sym o))))
    (when (and evo-r? sp-sym) (hash-set! sst 'parallel-evo-and-spire-research #t))
    (when (memq sp-sym '(zerg-flyer-weapons-1 zerg-flyer-armor-1)) (hash-set! sst 'spire-flyer-1-started #t))
    (when (memq sp-sym '(zerg-flyer-weapons-2 zerg-flyer-armor-2)) (hash-set! sst 'spire-flyer-2-started #t)))
  (record-w41-step-metrics! w sst step-res))

(define (record-w41-step-metrics! w sst step-res)
  (define rtag (hash-ref sst 'w41-fp2-halted-ref-tag -1))
  (when (> rtag 0)
    (define rb (findf (lambda (b) (= (canary-bldg-tag b) rtag)) (canary-world-buildings w)))
    (when (and rb (> (canary-bldg-hp rb) 0.0)
               (or (not (canary-bldg-halted? rb))
                   (>= (canary-bldg-build-progress rb) 1.0)))
      (hash-set! sst 'w41-halted-refinery-resumed #t)))
  (when (hash-ref sst 'w41-nuke-keepout-watch #f)
    (define nk-start (hash-ref sst 'w41-nuke-start-frame -9999))
    (define nk-xy (hash-ref sst 'w41-nuke-xy '(56.5 . 34.5)))
    (define dt-nk (- (canary-world-frame w) nk-start))
    (when (<= 164 dt-nk 316)
      (hash-update! sst 'w41-nuke-late-keepout-samples add1 0)
      (define inside-cnt
        (count (lambda (u)
                 (and (= (canary-unit-owner u) 1)
                      (> (canary-unit-hp u) 0.0)
                      (not (canary-unit-in-bunker-tag u))
                      (not (memq (canary-unit-type u) '(larva egg)))
                      (not (and (memq (canary-unit-type u) '(scv probe drone))
                                (canary-unit-order-tx u)
                                (> (canary-unit-order-tx u) 100.0)))
                      (<= (dist2d (canary-unit-x u) (canary-unit-y u)
                                  (car nk-xy) (cdr nk-xy))
                          9.5)))
               (canary-world-units w)))
      (when (> inside-cnt 0)
        (hash-update! sst 'w41-nuke-late-inside-unit-samples add1 0))))
  (when (hash-ref sst 'w41-watch-cg9-observer #f)
    (define fp-res (hash-ref step-res 'fairplay-step-result #f))
    (define fb (and fp-res (fairplay-step-result-feedback fp-res)))
    (when (and fb (eq? (attention-feedback-focused-region-id fb) 'detector-bind))
      (hash-update! sst 'w41-detector-bind-glances add1 0))
    (define otag (hash-ref sst 'w41-cg9-obs-tag -1))
    ;; Wave 45 Pro-parity CG 0..9: mobile Detectors bind to CG 7 (never CG 1)
    (when (memv otag (vector-ref (canary-world-wire-cgs w) 7))
      (hash-set! sst 'w41-observer-cg9-bound #t))
    (define ou (findf (lambda (u) (and (= (canary-unit-tag u) otag) (> (canary-unit-hp u) 0.0)))
                      (canary-world-units w)))
    (when ou
      (define trv (dist2d (canary-unit-x ou) (canary-unit-y ou) 28.5 31.5))
      (when (> trv (hash-ref sst 'w41-observer-max-travel-tiles 0.0))
        (hash-set! sst 'w41-observer-max-travel-tiles trv))
      (define teng (rt-tactics-engine-state (canary-world-runtime w)))
      (define sreg (and (tactics-engine-state? teng) (tactics-engine-state-registry teng)))
      (define ma-us
        (if sreg
            (filter (lambda (au)
                      (and (= (canary-unit-owner au) 1) (> (canary-unit-hp au) 0.0)
                           (eq? (squad-registry-owner-of sreg (canary-unit-tag au)) 'main-army)))
                    (canary-world-units w))
            '()))
      (when (pair? ma-us)
        (define mn (exact->inexact (length ma-us)))
        (define mcx (/ (for/fold ([s 0.0]) ([au (in-list ma-us)]) (+ s (canary-unit-x au))) mn))
        (define mcy (/ (for/fold ([s 0.0]) ([au (in-list ma-us)]) (+ s (canary-unit-y au))) mn))
        (when (<= (dist2d (canary-unit-x ou) (canary-unit-y ou) mcx mcy) 12.0)
          (hash-set! sst 'w41-observer-reached-army-escort #t)))))
  (record-w42-step-metrics! w sst step-res))

(define (record-w42-step-metrics! w sst _step-res)
  (define teng (rt-tactics-engine-state (canary-world-runtime w)))
  (define sreg (and (tactics-engine-state? teng) (tactics-engine-state-registry teng)))
  (define ma-sq (and sreg (hash-ref (squad-registry-squads sreg) 'main-army #f)))
  (when ma-sq
    (define ox (squad-record-objective-x ma-sq))
    (define oy (squad-record-objective-y ma-sq))
    (when (and (hash-ref sst 'w42-watch-lair-over-geyser #f) (real? ox) (real? oy))
      (when (< (dist2d ox oy 156.5 159.5) (dist2d ox oy 154.5 155.5))
        (hash-update! sst 'w42-cliff-lair-prioritized-ticks add1 0)))
    (when (and (hash-ref sst 'w42-watch-geyser-inward-snap #f) (real? ox) (real? oy))
      (when (and (>= (dist2d ox oy 154.5 155.5) 2.2) (>= ox 156.5))
        (hash-update! sst 'w42-cliff-geyser-inward-snap-ticks add1 0))))
  (when (and (hash-ref sst 'w42-oc-first-crept? #f)
             (hash-ref sst 'w42-oc-relanded-clean-pad? #f)
             (= (hash-ref sst 'w42-oc-repeat-crept-pad-violations 0) 0))
    (hash-set! sst 'w42-oc-crept-pad-blacklisted? #t))
  (when (and (hash-ref sst 'w42-watch-ht-psiblast #f) sreg)
    (for ([htg (in-list (hash-ref sst 'w42-frontline-50e-ht-tags '()))])
      (define hu (findf (lambda (u) (and (= (canary-unit-tag u) htg) (> (canary-unit-hp u) 0.0)))
                        (canary-world-units w)))
      (when hu
        (define min-ed
          (for/fold ([md 99.0]) ([eu (in-list (canary-world-units w))]
                                 #:when (and (= (canary-unit-owner eu) 2) (> (canary-unit-hp eu) 0.0)))
            (min md (dist2d (canary-unit-x hu) (canary-unit-y hu) (canary-unit-x eu) (canary-unit-y eu)))))
        (when (or (eq? (squad-registry-owner-of sreg htg) 'reinforce-staging)
                  (>= min-ed 9.8))
          (hash-update! sst 'w42-ht-rear-leash-holds add1 0)))))
  (when (hash-ref sst 'w42-watch-viking-standoff #f)
    (define vks
      (filter (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0)
                               (memq (canary-unit-type u) '(viking viking-fighter))))
              (canary-world-units w)))
    (define tmps
      (filter (lambda (u) (and (= (canary-unit-owner u) 2) (> (canary-unit-hp u) 0.0)
                               (eq? (canary-unit-type u) 'tempest)))
              (canary-world-units w)))
    (when (and (pair? vks) (pair? tmps))
      (hash-update! sst 'w42-viking-standoff-samples add1 0)
      (define min-d
        (for*/fold ([md 999.0]) ([vu (in-list vks)] [tu (in-list tmps)])
          (min md (dist2d (canary-unit-x vu) (canary-unit-y vu)
                          (canary-unit-x tu) (canary-unit-y tu)))))
      (hash-set! sst 'w42-viking-min-tempest-dist
                 (min min-d (hash-ref sst 'w42-viking-min-tempest-dist 999.0)))
      (when (<= 9.4 min-d 13.9)
        (hash-update! sst 'w42-viking-deadzone-pos-violations add1 0))))
  (when (hash-ref sst 'w42-watch-raven-vanguard #f)
    (define rvs
      (filter (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0)
                               (eq? (canary-unit-type u) 'raven)))
              (canary-world-units w)))
    (define vgs
      (filter (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0)
                               (memq (canary-unit-type u) '(viking viking-fighter battlecruiser))))
              (canary-world-units w)))
    (when (and (pair? rvs) (pair? vgs))
      (define front-vg-d
        (apply min (map (lambda (vu) (dist2d (canary-unit-x vu) (canary-unit-y vu) 116.8 116.8)) vgs)))
      (for ([rv (in-list rvs)])
        (define rv-d (dist2d (canary-unit-x rv) (canary-unit-y rv) 116.8 116.8))
        (when (<= rv-d (+ front-vg-d 3.2))
          (hash-update! sst 'w42-raven-vanguard-escort-samples add1 0)))))
  (when (hash-ref sst 'w42-watch-2miner-zergling #f)
    (define lings-now
      (+ (count (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0)
                                 (or (eq? (canary-unit-type u) 'zergling)
                                     (and (eq? (canary-unit-type u) 'egg)
                                          (eq? (canary-unit-morph-sym u) 'zergling)))))
                (canary-world-units w))
         (* 2 (hash-ref sst 'w42-wr-zerglings-1343-queued 0))))
    (when (and (< (canary-world-minerals w) 50) (< lings-now 2))
      (define active-miners
        (count (lambda (u)
                 (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0)
                      (eq? (canary-unit-type u) 'drone)
                      (= (canary-unit-order-ab-id u) 3666)
                      (<= (dist2d (canary-unit-x u) (canary-unit-y u) 32.5 32.5) 13.5)))
               (canary-world-units w)))
      (hash-update! sst 'w42-wr-sub50m-samples add1 0)
      (hash-set! sst 'w42-wr-min-retained-miners-sub50m
                 (min active-miners (hash-ref sst 'w42-wr-min-retained-miners-sub50m 99))))
    (for ([du (in-list (canary-world-units w))]
          #:when (and (= (canary-unit-owner du) 1) (> (canary-unit-hp du) 0.0)
                      (eq? (canary-unit-type du) 'drone)))
      (when (or (< (canary-unit-z du) 10.8) (> (canary-unit-x du) 46.2))
        (hash-update! sst 'w42-wr-ramp-descent-violations add1 0))))
  (when (hash-ref sst 'w42-watch-opening-oracle-raid #f)
    (define otag (hash-ref sst 'w42-opening-oracle-tag -1))
    (define oru (findf (lambda (u) (and (= (canary-unit-tag u) otag) (> (canary-unit-hp u) 0.0)))
                       (canary-world-units w)))
    (when oru
      (define trv (dist2d (canary-unit-x oru) (canary-unit-y oru) 54.5 35.5))
      (when (> trv (hash-ref sst 'w42-oracle-raid-travel-tiles 0.0))
        (hash-set! sst 'w42-oracle-raid-travel-tiles trv))
      (when (> (dist2d (canary-unit-x oru) (canary-unit-y oru) 167.5 167.5) 20.0)
        (hash-set! sst 'w42-oracle-min-pre-raid-energy
                   (min (canary-unit-energy oru)
                        (hash-ref sst 'w42-oracle-min-pre-raid-energy 200.0))))))
  (record-w43-step-metrics! w sst))

(define (record-w43-step-metrics! w sst)
  (define frame (canary-world-frame w))
  (define sec (/ (exact->inexact frame) SC2-FASTER-FPS))
  (define teng (rt-tactics-engine-state (canary-world-runtime w)))
  (define sreg (and (tactics-engine-state? teng) (tactics-engine-state-registry teng)))
  (when (and (hash-ref sst 'w43-watch-viper-infestor-hold #f) sreg)
    (for ([ctag (in-list (append (hash-ref sst 'w43-sub75-viper-tags '())
                                 (hash-ref sst 'w43-sub75-infestor-tags '())))])
      (define cu (findf (lambda (u) (and (= (canary-unit-tag u) ctag) (> (canary-unit-hp u) 0.0)))
                        (canary-world-units w)))
      (when (and cu (< (canary-unit-energy cu) 75.0))
        (define ow (squad-registry-owner-of sreg ctag))
        (if (eq? ow 'main-army)
            (hash-update! sst 'w43-sub75-caster-main-army-violations add1 0)
            (when (memq ow '(detectors-support reinforce-staging))
              (hash-update! sst 'w43-sub75-caster-hold-samples add1 0)))))
    (define bl-cnt
      (count (lambda (u)
               (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0)
                    (memq (canary-unit-type u) '(brood-lord brood-lord-cocoon))))
             (canary-world-units w)))
    (when (< bl-cnt 4)
      (for ([crtag (in-list (hash-ref sst 'w43-staged-corruptor-tags '()))])
        (define cru (findf (lambda (u) (and (= (canary-unit-tag u) crtag) (> (canary-unit-hp u) 0.0)))
                           (canary-world-units w)))
        (when (and cru (eq? (canary-unit-type cru) 'corruptor))
          (define ow (squad-registry-owner-of sreg crtag))
          (if (eq? ow 'reinforce-staging)
              (hash-update! sst 'w43-corruptor-staging-samples add1 0)
              (when (eq? ow 'main-army)
                (hash-update! sst 'w43-corruptor-premature-main-violations add1 0)))))))
  (when (hash-ref sst 'w43-watch-owm-zerg-nat #f)
    (define owm-inst (rt-opponent-world-model (canary-world-runtime w)))
    (when (and owm-inst (>= sec 185.0))
      (define eb (owm-estimated-enemy-bases owm-inst))
      (hash-update! sst 'w43-owm-nat-samples add1 0)
      (hash-set! sst 'w43-owm-min-bases-post185s
                 (min eb (hash-ref sst 'w43-owm-min-bases-post185s 99)))
      (when (<= eb 1)
        (hash-update! sst 'w43-owm-false-1b-violations add1 0))
      (when (>= sec 302.0)
        (hash-update! sst 'w43-owm-6m-lair-samples add1 0)
        (hash-set! sst 'w43-owm-6m-lair-min-bases
                   (min eb (hash-ref sst 'w43-owm-6m-lair-min-bases 99))))))
  (when (and (hash-ref sst 'w43-watch-zero-army-endgame-sweep #f) sreg)
    (define v-ht (squad-registry-visited-sweep-pads sreg))
    (define stale-f (hash-ref sst 'w43-seeded-stale-cleared-frame -99999))
    (define bk-e3 (cons (exact-round (/ 161.5 6.0)) (exact-round (/ 133.5 6.0))))
    (unless (equal? (hash-ref v-ht (cons 'cleared bk-e3) #f) stale-f)
      (hash-set! sst 'w43-expired-2688f-cleared-pad? #t))
    (for ([sid (in-list '(main-army harass-prong-a harass-prong-b))])
      (define sq (hash-ref (squad-registry-squads sreg) sid #f))
      (when sq
        (define ox (squad-record-objective-x sq))
        (define oy (squad-record-objective-y sq))
        (when (and (real? ox) (real? oy)
                   (or (<= (dist2d ox oy 161.5 133.5) 14.0)
                       (<= (dist2d ox oy 117.5 161.5) 14.0)))
          (hash-update! sst 'w43-swept-expired-pad-ticks add1 0))))
    (define bio-us
      (filter (lambda (u)
                (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0)
                     (memq (canary-unit-type u) '(marine marauder))))
              (canary-world-units w)))
    (when (pair? bio-us)
      (define bn (exact->inexact (length bio-us)))
      (define bcx (/ (for/fold ([s 0.0]) ([bu (in-list bio-us)]) (+ s (canary-unit-x bu))) bn))
      (define bcy (/ (for/fold ([s 0.0]) ([bu (in-list bio-us)]) (+ s (canary-unit-y bu))) bn))
      (define adv (dist2d bcx bcy 98.0 96.0))
      (when (> adv (hash-ref sst 'w43-endgame-bio-advance-tiles 0.0))
        (hash-set! sst 'w43-endgame-bio-advance-tiles adv))))
  (record-w44-scen27-metrics! w sst sec)
  (record-w44-scen28-metrics! w sst)
  (record-w45-metrics! w sst)
  (record-w46-metrics! w sst))

(define (record-w44-scen27-metrics! w sst sec)
  (define rt (canary-world-runtime w))
  (when (hash-ref sst 'w44-watch-zc-fog-commit #f)
    (define cph (rt-cheese-phase rt))
    (when (and (eq? cph 'commit) (< (hash-ref sst 'w44-zc-commit-sec -1.0) 0.0))
      (hash-set! sst 'w44-zc-commit-sec sec)
      (hash-set! sst 'w44-zc-committed? #t))
    (define csec (hash-ref sst 'w44-zc-commit-sec -1.0))
    (when (and (>= csec 0.0) (>= (- sec csec) 30.0) (<= (- sec csec) 44.0))
      (define owm0 (rt-opponent-world-model rt))
      (define bel-v (if owm0 (owm-upper-quantile-fog-army-value owm0) 0.0))
      (hash-update! sst 'w44-zc-post30-fog-samples add1 0)
      (hash-set! sst 'w44-zc-post30-max-owm-army
                 (max bel-v (hash-ref sst 'w44-zc-post30-max-owm-army 0.0)))
      (unless (and (eq? cph 'commit) (eq? (live-bot-runtime-posture rt) 'cheese-commit))
        (hash-update! sst 'w44-zc-premature-cancel-violations add1 0))))
  (when (hash-ref sst 'w44-watch-pc-unknown-spec #f)
    (define sp (rt-cheese-active-spec rt))
    (when (cheese-build-spec? sp)
      (if (and (eq? (cheese-build-spec-id sp) 'pvz-32p-8gate-chargelot-prism)
               (set-empty? (rt-cheese-proxy-worker-tags rt)))
          (hash-update! sst 'w44-pc-safe-unknown-spec-samples add1 0)
          (hash-update! sst 'w44-pc-unsafe-unknown-spec-violations add1 0))))
  (when (and (eq? (canary-world-subrun-id w) 'pc_vs_random_safe_cheese_and_cg9_ht_no_amove)
             (>= sec 20.0) (< sec 26.0) (eq? (rt-cheese-phase rt) 'fallback))
    (hash-set! sst 'w44-pc-random-mismatch-fallback? #t))
  (when (hash-ref sst 'w44-watch-tc-abort-sync #f)
    (define mst (rt-macro-engine-state rt))
    (define pb (and (macro-engine-state? mst) (macro-engine-state-active-playbook mst)))
    (define pbid (and (bo-playbook? pb) (bo-playbook-id pb)))
    (when (or (and (macro-engine-state? mst) (macro-engine-state-bo-handoff-active? mst))
              (and pbid (not (eq? pbid 'tvt-proxy-2rax-reaper))))
      (if (eq? (rt-cheese-phase rt) 'fallback)
          (hash-set! sst 'w44-tc-same-step-abort-sync? #t)
          (hash-update! sst 'w44-tc-abort-desync-violations add1 0))))
  (when (hash-ref sst 'w44-watch-last-grounded-rax #f)
    (define grax
      (count (lambda (b)
               (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                    (>= (canary-bldg-build-progress b) 1.0) (not (canary-bldg-flying? b))
                    (eq? (canary-bldg-type b) 'barracks)))
             (canary-world-buildings w)))
    (hash-set! sst 'w44-min-grounded-rax (min grax (hash-ref sst 'w44-min-grounded-rax 99))))
  (when (hash-ref sst 'w44-watch-cg9-casters #f)
    (define cgs (canary-world-wire-cgs w))
    (define live-ctags
      (filter (lambda (ct)
                (define cu (findf (lambda (u) (and (= (canary-unit-tag u) ct) (> (canary-unit-hp u) 0.0)))
                                  (canary-world-units w)))
                (and cu (memq (canary-unit-type cu) '(viper infestor infestor-burrowed high-templar))))
              (hash-ref sst 'w44-cg9-caster-tags '())))
    (for* ([g (in-range 4)] [ct (in-list live-ctags)])
      (when (memv ct (vector-ref cgs g))
        (hash-update! sst 'w44-cg1-caster-inclusion-violations add1 0)))
    ;; Wave 45 Pro-parity CG 0..9: dedicated Casters bind to CG 6 (never CG 0..3)
    (when (for/or ([ct (in-list live-ctags)]) (memv ct (vector-ref cgs 6)))
      (hash-set! sst 'w44-cg9-casters-bound? #t))))

(define (record-w44-scen28-metrics! w sst)
  (when (hash-ref sst 'w44-watch-cliff-convoy #f)
    (define g-us
      (filter (lambda (u)
                (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0)
                     (memq (canary-unit-type u) '(roach hydralisk lurker))))
              (canary-world-units w)))
    (define f-us
      (filter (lambda (u)
                (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0)
                     (memq (canary-unit-type u) '(brood-lord viper))))
              (canary-world-units w)))
    (when (and (pair? g-us) (pair? f-us))
      (define gn (exact->inexact (length g-us)))
      (define fn (exact->inexact (length f-us)))
      (define gcx (/ (for/fold ([s 0.0]) ([u0 (in-list g-us)]) (+ s (canary-unit-x u0))) gn))
      (define gcy (/ (for/fold ([s 0.0]) ([u0 (in-list g-us)]) (+ s (canary-unit-y u0))) gn))
      (define fcx (/ (for/fold ([s 0.0]) ([u0 (in-list f-us)]) (+ s (canary-unit-x u0))) fn))
      (define fcy (/ (for/fold ([s 0.0]) ([u0 (in-list f-us)]) (+ s (canary-unit-y u0))) fn))
      (hash-set! sst 'w44-cliff-min-flyer-ground-sep
                 (min (dist2d fcx fcy gcx gcy)
                      (hash-ref sst 'w44-cliff-min-flyer-ground-sep 999.0)))))
  (when (hash-ref sst 'w44-watch-splash-headroom #f)
    (define-values (su sc) (recompute-ally-supply w))
    (when (= sc 200)
      (hash-update! sst 'w44-splash-samples add1 0)
      (hash-set! sst 'w44-splash-max-supply-used
                 (max su (hash-ref sst 'w44-splash-max-supply-used 0)))))
  (when (hash-ref sst 'w44-watch-coframe-24x18 #f)
    (define cx (canary-world-cam-x w))
    (define cy (canary-world-cam-y w))
    (define hts
      (filter (lambda (u) (and (> (canary-unit-hp u) 0.0) (memv (canary-unit-tag u) (hash-ref sst 'w44-coframe-ht-tags '()))))
              (canary-world-units w)))
    (define vgs
      (filter (lambda (u) (and (> (canary-unit-hp u) 0.0) (memv (canary-unit-tag u) (hash-ref sst 'w44-coframe-vg-tags '()))))
              (canary-world-units w)))
    (when (and (pair? hts) (pair? vgs)
               (for/and ([hu (in-list hts)])
                 (and (<= (abs (- (canary-unit-x hu) cx)) 12.0)
                      (<= (abs (- (canary-unit-y hu) cy)) 9.0)))
               (for/or ([vu (in-list vgs)])
                 (and (>= (- (canary-unit-y vu) (canary-unit-y (car hts))) 10.5)
                      (<= (abs (- (canary-unit-x vu) cx)) 12.0)
                      (<= (abs (- (canary-unit-y vu) cy)) 9.0))))
      (hash-update! sst 'w44-coframe-24x18-samples add1 0)))
  (when (hash-ref sst 'w44-watch-2immortal-reinforce #f)
    (for ([it (in-list (hash-ref sst 'w44-reinforce-imm-tags '()))])
      (define iu (findf (lambda (u) (and (= (canary-unit-tag u) it) (> (canary-unit-hp u) 0.0)))
                        (canary-world-units w)))
      (when iu
        (hash-set! sst 'w44-2immortal-advance-tiles
                   (max (dist2d (canary-unit-x iu) (canary-unit-y iu) 56.8 34.5)
                        (hash-ref sst 'w44-2immortal-advance-tiles 0.0)))))))

(define (record-w45-metrics! w sst)
  (define rt (canary-world-runtime w))
  (define cgs (canary-world-wire-cgs w))
  (define owm (rt-opponent-world-model rt))
  (define teng (rt-tactics-engine-state rt))
  (when (pair? (hash-ref sst 'w45-cg7-detector-tags '()))
    (when (for/or ([dt (in-list (hash-ref sst 'w45-cg7-detector-tags '()))])
            (memv dt (vector-ref cgs 7)))
      (hash-set! sst 'w45-cg7-detectors-bound? #t)))
  (when (pair? (vector-ref cgs 9))
    (hash-set! sst 'w45-cg9-recon-bound? #t))
  (when (and (hash-ref sst 'w45-watch-urgent-retreat #f) (tactics-engine-state? teng))
    (define ma (hash-ref (squad-registry-squads (tactics-engine-state-registry teng)) 'main-army #f))
    (when (and ma (eq? (squad-record-state ma) 'retreat)
               (< (hash-ref sst 'w45-retreat-start-frame -1) 0))
      (define rf (canary-world-frame w))
      (hash-set! sst 'w45-retreat-start-frame rf)
      (when (and (< (hash-ref sst 'w45-urgent-retreat-move16-frame -1) 0)
                 (= (hash-ref sst 'w45-last-retreat-move16-frame -999) rf))
        (hash-set! sst 'w45-urgent-retreat-move16-frame rf))))
  (when (and (hash-ref sst 'w45-watch-halluc-stargate #f) owm)
    (hash-update! sst 'w45-halluc-owm-samples add1 0)
    (define ls (opponent-world-model-last-summary owm))
    (define sg-c (if (opponent-world-summary? ls)
                     (hash-ref (opponent-world-summary-known-bldg-counts ls) 'stargate 0)
                     0))
    (when (> sg-c 0)
      (hash-update! sst 'w45-halluc-stargate-violations add1 0)))
  (when (and (hash-ref sst 'w45-watch-owm-causal-pads #f) owm)
    (hash-update! sst 'w45-owm-causal-samples add1 0)
    (hash-set! sst 'w45-owm-causal-max-bases
               (max (owm-estimated-enemy-bases owm)
                    (hash-ref sst 'w45-owm-causal-max-bases 1))))
  (when (hash-ref sst 'w45-watch-convoy-median #f)
    (define front-us
      (filter (lambda (u)
                (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0)
                     (memq (canary-unit-type u) '(marine marauder siege-tank))
                     (> (canary-unit-x u) 70.0)))
              (canary-world-units w)))
    (when (pair? front-us)
      (define fn (exact->inexact (length front-us)))
      (define fx (/ (for/fold ([s 0.0]) ([u0 (in-list front-us)]) (+ s (canary-unit-x u0))) fn))
      (define fy (/ (for/fold ([s 0.0]) ([u0 (in-list front-us)]) (+ s (canary-unit-y u0))) fn))
      (hash-set! sst 'w45-convoy-max-front-x
                 (max fx (hash-ref sst 'w45-convoy-max-front-x 0.0)))
      (when (< (dist2d fx fy 36.0 36.0) 60.0)
        (hash-update! sst 'w45-convoy-backward-drag-violations add1 0)))))

(define (record-w46-metrics! w sst)
  (define rt (canary-world-runtime w))
  (define teng (rt-tactics-engine-state rt))
  (define owm (rt-opponent-world-model rt))
  (define mst (rt-macro-engine-state rt))
  (when (hash-ref sst 'w46-watch-prepool-0miner-kite #f)
    (define stat-miners
      (count (lambda (u)
               (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0)
                    (eq? (canary-unit-type u) 'drone)
                    (= (canary-unit-order-ab-id u) 3666)))
             (canary-world-units w)))
    (hash-set! sst 'w46-prepool-min-stationary-miners
               (min stat-miners (hash-ref sst 'w46-prepool-min-stationary-miners 99))))
  (when (and (hash-ref sst 'w46-watch-pass0d-recon-and-convoy #f) (tactics-engine-state? teng))
    (define sreg (tactics-engine-state-registry teng))
    (define rc-tags (squad-registry-tags-for sreg 'recon-scout))
    (for ([t (in-list rc-tags)])
      (define ov
        (findf (lambda (u) (and (= (canary-unit-tag u) t) (> (canary-unit-hp u) 0.0)
                                (eq? (canary-unit-type u) 'overseer)
                                (>= (canary-unit-energy u) 50.0)))
               (canary-world-units w)))
      (when (and ov (canary-in-viewport-24x16? (canary-world-cam-x w) (canary-world-cam-y w)
                                               (canary-unit-x ov) (canary-unit-y ov)))
        (hash-update! sst 'w46-pass0d-recon-overseer-onscreen-steps add1 0)))
    (define hd-sq (hash-ref (squad-registry-squads sreg) 'home-defense #f))
    (define hd-tags (squad-registry-tags-for sreg 'home-defense))
    (when (and hd-sq (pair? hd-tags))
      (define fp-last (rt-frame-perception rt))
      (when fp-last
        (define pace
          (compute-convoy-anchor-paced-target
           fp-last 'home-defense (squad-record-state hd-sq) hd-tags
           (squad-record-objective-x hd-sq) (squad-record-objective-y hd-sq)
           32.5 32.5))
        (when pace
          (hash-update! sst 'w46-zerg-hd-speed-convoy-activations add1 0)))))
  (when (hash-ref sst 'w46-watch-tank-403f-dwell #f)
    (define s-tks
      (count (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0)
                              (eq? (canary-unit-type u) 'siege-tank-sieged)))
             (canary-world-units w)))
    (when (>= s-tks 2)
      (hash-update! sst 'w46-tank-dwell-samples add1 0)))
  (when (and (hash-ref sst 'w46-watch-anti-tempest-comp #f) (macro-engine-state? mst))
    (define cm (macro-engine-state-last-comp-mix mst))
    (when (hash? cm)
      (define vr-sh (+ (exact->inexact (hash-ref cm 'void-ray 0.0))
                       (exact->inexact (hash-ref cm 'stalker 0.0))))
      (define cr-sh (exact->inexact (hash-ref cm 'carrier 0.0)))
      (hash-set! sst 'w46-anti-tempest-vr-share
                 (max vr-sh (hash-ref sst 'w46-anti-tempest-vr-share 0.0)))
      (hash-set! sst 'w46-anti-tempest-carrier-share
                 (max cr-sh (hash-ref sst 'w46-anti-tempest-carrier-share 0.0)))))
  (when (and (hash-ref sst 'w46-watch-phoenix-8-5t #f) owm)
    (hash-update! sst 'w46-phoenix-owm-samples add1 0)
    (define ls (opponent-world-model-last-summary owm))
    (define sg-c (if (opponent-world-summary? ls)
                     (hash-ref (opponent-world-summary-known-bldg-counts ls) 'stargate 0)
                     0))
    (when (> sg-c 0)
      (hash-update! sst 'w46-phoenix-phantom-stargate-violations add1 0))))

(define (record-w47-metrics! w sst step-res)
  (define rt (canary-world-runtime w))
  (define teng (rt-tactics-engine-state rt))
  (define tel (hash-ref step-res 'telemetry (hasheq)))
  (when (and (hash-ref sst 'w47-watch-own-base-no-retreat #f) (tactics-engine-state? teng))
    (define sreg (tactics-engine-state-registry teng))
    (define sqs (squad-registry-squads sreg))
    (hash-update! sst 'w47-own-base-samples add1 0)
    (for ([sid (in-list '(main-army home-defense))])
      (define sq (hash-ref sqs sid #f))
      (when (and sq (pair? (squad-registry-tags-for sreg sid)) (eq? (squad-record-state sq) 'retreat))
        (hash-update! sst 'w47-own-base-false-retreat-ticks add1 0))))
  (when (and (hash-ref sst 'w47-watch-iso2-muster #f) (tactics-engine-state? teng))
    (define sreg (tactics-engine-state-registry teng))
    (define sqs (squad-registry-squads sreg))
    (define hd (hash-ref sqs 'home-defense #f))
    (define rf (hash-ref sqs 'reinforce-staging #f))
    (define hd-tags (squad-registry-tags-for sreg 'home-defense))
    (define rf-tags (squad-registry-tags-for sreg 'reinforce-staging))
    (when (or (and hd (pair? hd-tags)
                   (memq (squad-record-state hd) '(regroup stage))
                   (<= (dist2d (squad-record-objective-x hd) (squad-record-objective-y hd) 32.5 32.5) 18.0))
              (and rf (pair? rf-tags)
                   (memq (squad-record-state rf) '(regroup stage))
                   (<= (dist2d (squad-record-objective-x rf) (squad-record-objective-y rf) 32.5 32.5) 18.0)))
      (hash-update! sst 'w47-iso2-muster-hold-samples add1 0))
    (when (and hd (pair? hd-tags) (eq? (squad-record-state hd) 'commit))
      (hash-update! sst 'w47-iso2-suicide-commit-violations add1 0)))
  (when (hash-ref sst 'w47-watch-terran-outer-aa-addon #f)
    (define pline (hash-ref tel 'priority-log-line ""))
    (when (and (string? pline) (regexp-match? #rx"sav=factory-techlab" pline))
      (hash-update! sst 'w47-sav-ftl-deadlock-ticks add1 0)))
  (when (hash-ref sst 'w47-watch-z12p-no-home-spine #f)
    (when (eq? (hash-ref tel 'posture #f) 'cheese-commit)
      (hash-set! sst 'w47-z12p-saw-cheese-commit? #t)))
  (when (hash-ref sst 'w47-watch-pf-raid-resume #f)
    (define nat-scvs (hash-ref sst 'w47-pf-nat-scv-tags '()))
    (define mining-again
      (count (lambda (u)
               (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0)
                    (memv (canary-unit-tag u) nat-scvs)
                    (= (canary-unit-order-ab-id u) 3666)))
             (canary-world-units w)))
    (when (> mining-again (hash-ref sst 'w47-raid-resume-mining-peak 0))
      (hash-set! sst 'w47-raid-resume-mining-peak mining-again))))

(define (record-w48-metrics! w sst step-res)
  (define rt (canary-world-runtime w))
  (define teng (rt-tactics-engine-state rt))
  (define tel (hash-ref step-res 'telemetry (hasheq)))
  (define frame (canary-world-frame w))
  (define pline (hash-ref tel 'priority-log-line ""))
  (when (hash-ref sst 'w48-watch-vc-proxy-sg #f)
    (when (for/or ([b (in-list (canary-world-buildings w))])
            (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                 (memq (canary-bldg-type b) '(pylon stargate))
                 (> (dist2d (canary-bldg-x b) (canary-bldg-y b) 32.5 32.5) 35.0)))
      (hash-set! sst 'w48-s35-sg-proxy-built? #t))
    (when (and (>= frame 2736) (<= frame 3200))
      (hash-update! sst 'w48-s35-sg-window-samples add1 0)
      (if (and (cheese-mode-active? rt) (not (eq? (rt-cheese-phase rt) 'fallback)))
          (hash-set! sst 'w48-s35-sg-alive-past-2736? #t)
          (hash-update! sst 'w48-s35-sg-premature-fallback-violations add1 0))))
  (when (hash-ref sst 'w48-watch-vc-12pool #f)
    (when (tactics-engine-state? teng)
      (define sreg (tactics-engine-state-registry teng))
      (define ma (hash-ref (squad-registry-squads sreg) 'main-army #f))
      (when (and ma (pair? (squad-registry-tags-for sreg 'main-army))
                 (eq? (squad-record-state ma) 'commit)
                 (> (squad-record-objective-x ma) 100.0))
        (hash-update! sst 'w48-s35-12p-commit-ticks add1 0)))
    (when (>= frame 3696)
      (when (and (cheese-mode-active? rt) (not (eq? (rt-cheese-phase rt) 'fallback)))
        (hash-set! sst 'w48-s35-12p-alive-past-3696? #t))))
  (when (hash-ref sst 'w48-watch-terran-post-fallback #f)
    (when (and (string? pline) (>= (canary-world-minerals w) 450)
               (regexp-match? #rx"sav=command-center" pline))
      (hash-update! sst 'w48-s35-t-sav-cc-deadlocks add1 0))
    (define fac-n (count (lambda (b) (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                                          (eq? (canary-bldg-type b) 'factory)))
                         (canary-world-buildings w)))
    (define cc-n (count (lambda (b) (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                                         (memq (canary-bldg-type b) '(command-center orbital-command planetary-fortress))))
                        (canary-world-buildings w)))
    (when (> fac-n (hash-ref sst 'w48-s35-t-peak-facs 0))
      (hash-set! sst 'w48-s35-t-peak-facs fac-n))
    (when (> cc-n (hash-ref sst 'w48-s35-t-peak-ccs 0))
      (hash-set! sst 'w48-s35-t-peak-ccs cc-n)))
  (when (hash-ref sst 'w48-watch-ring-recon #f)
    (when (pair? (vector-ref (canary-world-wire-cgs w) 9))
      (hash-set! sst 'w48-ring-cg9-bound? #t))
    (define fp-r (hash-ref step-res 'fairplay-step-result #f))
    (when (fairplay-step-result? fp-r)
      (define seen-nonq (mutable-seteqv))
      (for ([cmd (in-list (fairplay-step-result-wire-unit-commands fp-r))])
        (define ab (fairplay-unit-cmd-ability-id cmd))
        (unless (or (fairplay-unit-cmd-queue? cmd)
                    (memv ab '(195 196 197 198 211 3673 3674 3690)))
          (for ([t (in-list (fairplay-unit-cmd-unit-tags cmd))])
            (if (set-member? seen-nonq t)
                (hash-update! sst 'w48-ring-dup-tag-violations add1 0)
                (set-add! seen-nonq t)))))))
  (when (hash-ref sst 'w48-watch-zvp-air-harass #f)
    (when (and (string? pline) (regexp-match? #rx"sav=corruptor" pline))
      (hash-update! sst 'w48-s36-zvp-sav-corruptor-violations add1 0)))
  (when (and (hash-ref sst 'w48-watch-zvp-cannon-wall #f) (tactics-engine-state? teng))
    (define sreg (tactics-engine-state-registry teng))
    (define ma (hash-ref (squad-registry-squads sreg) 'main-army #f))
    (when (and ma (pair? (squad-registry-tags-for sreg 'main-army)))
      (define st (squad-record-state ma))
      (if (and (eq? st 'commit)
               (< (dist2d (squad-record-objective-x ma) (squad-record-objective-y ma) 138.0 138.0) 12.0))
          (hash-update! sst 'w48-s36-ling-cannon-suicide-violations add1 0)
          (hash-update! sst 'w48-s36-ling-cannon-guard-samples add1 0))))
  (when (hash-ref sst 'w48-watch-protoss-tank-ht #f)
    (when (and (string? pline) (regexp-match? #rx"sav=archon" pline))
      (hash-update! sst 'w48-s36-sav-archon-violations add1 0))
    (when (tactics-engine-state? teng)
      (define sreg (tactics-engine-state-registry teng))
      (define ma (hash-ref (squad-registry-squads sreg) 'main-army #f))
      (when (and ma (pair? (squad-registry-tags-for sreg 'main-army)))
        (define st (squad-record-state ma))
        (if (and (eq? st 'commit)
                 (< (dist2d (squad-record-objective-x ma) (squad-record-objective-y ma) 118.0 100.0) 14.0))
            (hash-update! sst 'w48-s36-tank-wall-suicide-commits add1 0)
            (hash-update! sst 'w48-s36-tank-wall-hold-samples add1 0)))))
  ;; Wave 49 Scenario 37 & 38 watchers
  (when (hash-ref sst 'w49-watch-real-wr #f)
    (when (or (eq? (live-bot-runtime-posture rt) 'defend-worker-rush)
              (and (string? pline) (regexp-match? #rx"post=defend-worker-rush" pline)))
      (hash-update! sst 'w49-s37-real-wr-triggers add1 0)))
  (when (hash-ref sst 'w49-watch-pf-no-wr-and-comp #f)
    (when (or (eq? (live-bot-runtime-posture rt) 'defend-worker-rush)
              (and (string? pline) (regexp-match? #rx"post=defend-worker-rush" pline)))
      (hash-update! sst 'w49-s37-pf-wr-violations add1 0))
    (define mst49 (rt-macro-engine-state rt))
    (when (macro-engine-state? mst49)
      (define cmix (macro-engine-state-last-comp-mix mst49))
      (when (hash? cmix)
        (define anti-pf-sh (+ (hash-ref cmix 'ravager 0.0)
                              (hash-ref cmix 'roach 0.0)
                              (hash-ref cmix 'lurker 0.0)
                              (hash-ref cmix 'brood-lord 0.0)))
        (define melee-sh (+ (hash-ref cmix 'zergling 0.0)
                            (hash-ref cmix 'baneling 0.0)))
        (when (> anti-pf-sh melee-sh)
          (hash-update! sst 'w49-s37-pf-siege-mix-samples add1 0)))))
  (when (and (hash-ref sst 'w49-watch-pf-melee-guard #f) (tactics-engine-state? teng))
    (define sreg (tactics-engine-state-registry teng))
    (define ma (hash-ref (squad-registry-squads sreg) 'main-army #f))
    (when (and ma (pair? (squad-registry-tags-for sreg 'main-army)))
      (define st (squad-record-state ma))
      (if (and (eq? st 'commit)
               (< (dist2d (squad-record-objective-x ma) (squad-record-objective-y ma) 120.0 100.0) 12.0))
          (hash-update! sst 'w49-s37-pf-melee-suicide-violations add1 0)
          (hash-update! sst 'w49-s37-pf-melee-guard-samples add1 0))))
  (when (hash-ref sst 'w49-watch-endgame-sweep #f)
    (define sw-st (rt-endgame-sweep-state rt))
    (when (and (hash? sw-st) (hash-ref sw-st 'sweep-active? #f))
      (hash-set! sst 'w49-s37-sweep-activated? #t)
      (define awp (hash-ref sw-st 'active-wp #f))
      (when (pair? awp)
        (define wset (hash-ref sst 'w49-s37-sweep-active-wps #f))
        (when (set-mutable? wset)
          (set-add! wset (cons (exact-round (car awp)) (exact-round (cdr awp)))))
        (when (and (not (hash-ref sst 'w49-s37-sweep-arrived-once? #f)) (>= frame 1120))
          ;; Move vanguard to first sweep waypoint to test <= 14t arrival advance, then let 20s dwell advance next ones
          (hash-set! sst 'w49-s37-sweep-arrived-once? #t)
          (define lead-m
            (findf (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0)
                                    (eq? (canary-unit-type u) 'marine)))
                   (canary-world-units w)))
          (when lead-m
            (set-canary-unit-x! lead-m (exact->inexact (car awp)))
            (set-canary-unit-y! lead-m (exact->inexact (cdr awp))))))))
  (when (hash-ref sst 'w49-watch-pvp-robobay #f)
    (define mst49p (rt-macro-engine-state rt))
    (when (macro-engine-state? mst49p)
      (define cmix (macro-engine-state-last-comp-mix mst49p))
      (when (hash? cmix)
        (define sp-sh (+ (hash-ref cmix 'colossus 0.0) (hash-ref cmix 'disruptor 0.0)))
        (when (> sp-sh (hash-ref sst 'w49-s38-pvp-splash-mix-peak 0.0))
          (hash-set! sst 'w49-s38-pvp-splash-mix-peak sp-sh))))
    (when (and (string? pline) (regexp-match? #rx"robotics-bay" pline))
      (hash-set! sst 'w49-s38-pvp-robobay-seen? #t)))
  (when (and (hash-ref sst 'w49-watch-runby-prong #f) (tactics-engine-state? teng))
    (define sreg (tactics-engine-state-registry teng))
    (define hp-ts (squad-registry-tags-for sreg 'harass-prong-a))
    (define hsq (hash-ref (squad-registry-squads sreg) 'harass-prong-a #f))
    (when (and hsq (>= (length hp-ts) 4))
      (hash-update! sst 'w49-s38-runby-detach-ticks add1 0)
      (when (< (dist2d (squad-record-objective-x hsq) (squad-record-objective-y hsq) 161.5 133.5) 14.0)
        (hash-update! sst 'w49-s38-runby-outer3rd-ticks add1 0))))
  (when (and (hash-ref sst 'w49-watch-rally-muster #f) (tactics-engine-state? teng))
    (define sreg (tactics-engine-state-registry teng))
    (define rsq (hash-ref (squad-registry-squads sreg) 'reinforce-staging #f))
    (define r-ts (squad-registry-tags-for sreg 'reinforce-staging))
    (define mh? (hash-ref (squad-registry-visited-sweep-pads sreg) 'offensive-rally-muster-hold? #f))
    (when (and rsq (pair? r-ts) (eq? (squad-record-state rsq) 'regroup) mh?)
      (hash-update! sst 'w49-s38-rally-muster-hold-ticks add1 0))
    (for ([ft (in-list (hash-ref sst 'w49-rally-fresh-tags '()))])
      (define fu (findf (lambda (u) (= (canary-unit-tag u) ft)) (canary-world-units w)))
      (when (and fu (> (canary-unit-hp fu) 0.0) (> (canary-unit-x fu) 86.0)
                 (not (eq? (squad-registry-owner-of sreg ft) 'recon-scout)))
        (hash-update! sst 'w49-s38-rally-solo-trickle-violations add1 0))))
  (when (hash-ref sst 'w49-watch-ghost-no-deadlock #f)
    (when (and (string? pline) (regexp-match? #rx"sav=ghost" pline))
      (hash-update! sst 'w49-s38-sav-ghost-violations add1 0)))
  ;; Wave 50 Scenario 39 & 40 watchers
  (when (or (hash-ref sst 'w50-watch-worker-sat #f)
            (hash-ref sst 'w50-watch-zerg-unpressured #f))
    (define wt50 (hash-ref tel 'target-workers 0))
    (when (> wt50 (hash-ref sst 'w50-s39-peak-w-star 0))
      (hash-set! sst 'w50-s39-peak-w-star wt50)))
  (when (hash-ref sst 'w50-watch-4b-terran-scale #f)
    (when (and (string? pline) (regexp-match? #rx"sav=viking-fighter" pline))
      (hash-update! sst 'w50-s40-sav-viking-violations add1 0)))
  (when (and (hash-ref sst 'w50-watch-tvt-presiege #f) (tactics-engine-state? teng))
    (define sreg (tactics-engine-state-registry teng))
    (define ma (hash-ref (squad-registry-squads sreg) 'main-army #f))
    (when (and ma (pair? (squad-registry-tags-for sreg 'main-army)))
      (define st (squad-record-state ma))
      (when (memq st '(stage commit))
        (hash-update! sst 'w50-s40-tvt-stage-hold-samples add1 0))))
  (when (and (hash-ref sst 'w50-watch-deathball-hold #f) (tactics-engine-state? teng))
    (define sreg (tactics-engine-state-registry teng))
    (define ma (hash-ref (squad-registry-squads sreg) 'main-army #f))
    (when (and ma (pair? (squad-registry-tags-for sreg 'main-army)))
      (define st (squad-record-state ma))
      (if (and (eq? st 'commit)
               (< (dist2d (squad-record-objective-x ma) (squad-record-objective-y ma) 107.0 90.0) 12.0))
          (hash-update! sst 'w50-s40-deathball-suicide-violations add1 0)
          (hash-update! sst 'w50-s40-deathball-hold-samples add1 0))))
  (when (and (hash-ref sst 'w50-watch-early-wipe-retreat #f) (tactics-engine-state? teng))
    (define sreg (tactics-engine-state-registry teng))
    (define ma (hash-ref (squad-registry-squads sreg) 'main-army #f))
    (when (and ma (eq? (squad-record-state ma) 'retreat))
      (hash-update! sst 'w50-s40-early-wipe-retreat-samples add1 0)))
  (when (hash-ref sst 'w50-watch-live-archon-zero-sav #f)
    (hash-update! sst 'w50-s40-live-archon-samples add1 0)
    (when (and (string? pline) (regexp-match? #rx"sav=archon" pline))
      (hash-update! sst 'w50-s40-live-sav-archon-violations add1 0)))
  ;; Wave 51 Scenario 41 & 42 watchers
  (when (hash-ref sst 'w51-watch-gas-freeze #f)
    (define live-gh
      (for/sum ([u (in-list (canary-world-units w))]
                #:when (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0)
                            (eq? (canary-unit-type u) 'probe)
                            (= (canary-unit-order-ab-id u) 3666)
                            (let ([gb (findf (lambda (b) (= (canary-bldg-tag b) (canary-unit-order-tgt-id u)))
                                             (canary-world-buildings w))])
                              (and gb (eq? (canary-bldg-type gb) 'assimilator)
                                   (> (canary-bldg-vespene-contents gb) 0)))))
        1))
    (when (> live-gh (hash-ref sst 'w51-s41-peak-gas-harvesters 0))
      (hash-set! sst 'w51-s41-peak-gas-harvesters live-gh)))
  (when (hash-ref sst 'w51-watch-battery-cap #f)
    (hash-update! sst 'w51-s41-battery-cap-samples add1 0)
    (when (and (string? pline) (regexp-match? #rx"sav=shield-battery" pline))
      (hash-update! sst 'w51-s41-p-sav-battery-violations add1 0)))
  (when (hash-ref sst 'w51-watch-vc-bailout #f)
    (when (and (>= frame 2600) (<= frame 4200))
      (hash-update! sst 'w51-s41-vc-early-window-samples add1 0)
      (if (and (cheese-mode-active? rt) (not (eq? (rt-cheese-phase rt) 'fallback)))
          (hash-set! sst 'w51-s41-vc-alive-mid-early? #t)
          (hash-update! sst 'w51-s41-vc-premature-fallback-violations add1 0)))
    (when (and (>= frame 5040) (<= frame 5936))
      (when (or (eq? (rt-cheese-phase rt) 'follow-up)
                (not (cheese-mode-active? rt)))
        (hash-set! sst 'w51-s41-vc-graduated-by-425? #t)
        (when (< (hash-ref sst 'w51-s41-vc-grad-frame -1) 0)
          (hash-set! sst 'w51-s41-vc-grad-frame frame)))))
  (when (hash-ref sst 'w51-watch-zero-sav-ghost #f)
    (hash-update! sst 'w51-s41-t-ghost-samples add1 0)
    (when (and (string? pline) (regexp-match? #rx"sav=ghost" pline))
      (hash-update! sst 'w51-s41-t-sav-ghost-violations add1 0)))
  (when (and (hash-ref sst 'w51-watch-z-pf-guard #f) (tactics-engine-state? teng))
    (define sreg (tactics-engine-state-registry teng))
    (define ma (hash-ref (squad-registry-squads sreg) 'main-army #f))
    (when (and ma (pair? (squad-registry-tags-for sreg 'main-army)))
      (define st (squad-record-state ma))
      (define ox (squad-record-objective-x ma))
      (define oy (squad-record-objective-y ma))
      (if (and (eq? st 'commit) (< (dist2d ox oy 120.0 100.0) 10.0))
          (hash-update! sst 'w51-s42-pf-suicide-violations add1 0)
          (hash-update! sst 'w51-s42-pf-guard-samples add1 0))))
  (when (and (hash-ref sst 'w51-watch-z-tank-bane #f) (tactics-engine-state? teng))
    (define sreg (tactics-engine-state-registry teng))
    (define ma (hash-ref (squad-registry-squads sreg) 'main-army #f))
    (when (and ma (pair? (squad-registry-tags-for sreg 'main-army)))
      (define st (squad-record-state ma))
      (define ox (squad-record-objective-x ma))
      (define oy (squad-record-objective-y ma))
      (if (and (eq? st 'commit) (< (dist2d ox oy 122.0 100.0) 14.5))
          (hash-update! sst 'w51-s42-tank-suicide-violations add1 0)
          (hash-update! sst 'w51-s42-tank-guard-samples add1 0)))
    (define mst51z (rt-macro-engine-state rt))
    (when (macro-engine-state? mst51z)
      (define cmix (macro-engine-state-last-comp-mix mst51z))
      (when (hash? cmix)
        (define bsh (hash-ref cmix 'baneling 0.0))
        (hash-update! sst 'w51-s42-bane-mix-samples add1 0)
        (when (> bsh (hash-ref sst 'w51-s42-bane-share-peak 0.0))
          (hash-set! sst 'w51-s42-bane-share-peak bsh)))))
  (when (and (hash-ref sst 'w51-watch-biotank-sync #f) (tactics-engine-state? teng))
    (define sreg (tactics-engine-state-registry teng))
    (define ma (hash-ref (squad-registry-squads sreg) 'main-army #f))
    (define ma-tag-set (list->seteq (squad-registry-tags-for sreg 'main-army)))
    (define ma-tks
      (filter (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0)
                               (set-member? ma-tag-set (canary-unit-tag u))
                               (memq (canary-unit-type u) '(siege-tank siege-tank-sieged))))
              (canary-world-units w)))
    (define live-enemy-combat
      (filter (lambda (eu) (and (= (canary-unit-owner eu) 2) (> (canary-unit-hp eu) 0.0)
                                (memq (canary-unit-type eu) '(stalker zealot))))
              (canary-world-units w)))
    (when (and ma (>= (length ma-tks) 2) (pair? live-enemy-combat) (eq? (squad-record-state ma) 'commit))
      (define ox (squad-record-objective-x ma))
      (define oy (squad-record-objective-y ma))
      (define lead-tk (argmin (lambda (u) (dist2d (canary-unit-x u) (canary-unit-y u) ox oy)) ma-tks))
      (define prim-tks
        (filter (lambda (u) (<= (dist2d (canary-unit-x u) (canary-unit-y u)
                                        (canary-unit-x lead-tk) (canary-unit-y lead-tk))
                                22.0))
                ma-tks))
      (define eff-tks (if (pair? prim-tks) prim-tks ma-tks))
      (define ntk (exact->inexact (length eff-tks)))
      (define tcx (/ (for/sum ([u (in-list eff-tks)]) (canary-unit-x u)) ntk))
      (define tcy (/ (for/sum ([u (in-list eff-tks)]) (canary-unit-y u)) ntk))
      (define d-obj (dist2d ox oy tcx tcy))
      (define enemy-in-13t?
        (for/or ([eu (in-list live-enemy-combat)])
          (<= (dist2d (canary-unit-x eu) (canary-unit-y eu) tcx tcy) 13.0)))
      (cond
        [(<= d-obj 10.6)
         (hash-update! sst 'w51-s42-biotank-tether-samples add1 0)]
        [(not enemy-in-13t?)
         (hash-update! sst 'w51-s42-biotank-overextend-violations add1 0)]))))

(define (world-has-active-combat-proximity? w)
  (define enemies
    (filter (lambda (u) (and (= (canary-unit-owner u) 2) (> (canary-unit-hp u) 0.0)))
            (canary-world-units w)))
  (and (pair? enemies)
       (or (for*/or ([eu (in-list enemies)]
                     [au (in-list (canary-world-units w))]
                     #:when (and (= (canary-unit-owner au) 1)
                                 (> (canary-unit-hp au) 0.0)
                                 (not (memq (canary-unit-type au) '(larva egg)))))
             (<= (dist2d (canary-unit-x eu) (canary-unit-y eu)
                         (canary-unit-x au) (canary-unit-y au))
                 18.0))
           (for*/or ([eu (in-list enemies)]
                     [ab (in-list (canary-world-buildings w))]
                     #:when (and (= (canary-bldg-owner ab) 1) (> (canary-bldg-hp ab) 0.0)))
             (<= (dist2d (canary-unit-x eu) (canary-unit-y eu)
                         (canary-bldg-x ab) (canary-bldg-y ab))
                 18.0)))))

(define (step-canary-world! w [dt-frames CANARY-DEFAULT-DT-FRAMES]
                            #:adaptive? [adaptive? #f])
  (step-scenario-opponent! w)
  (define obs (build-canary-obs-hash w))
  (define skip-p8? (and (hash-ref (canary-world-script-state w) 'protoss-8base-perf-armed #f) #t))
  (define skip-z213? (and (hash-ref (canary-world-script-state w) 'zerg-213tumor-perf-armed #f) #t))
  (define skip-sexp-now? (or skip-p8? skip-z213?))
  (define step-t0 (current-inexact-monotonic-milliseconds))
  (define step-res
    (parameterize ([current-error-port (open-output-nowhere)])
      (step-live-bot-runtime! (canary-world-runtime w) obs #:skip-sexp-roundtrip? skip-sexp-now?)))
  (define step-dt-ms (- (current-inexact-monotonic-milliseconds) step-t0))
  (let ([sst-p (canary-world-script-state w)])
    (when skip-p8?
      (define n-warm (add1 (hash-ref sst-p 'protoss-8base-warm-steps 0)))
      (hash-set! sst-p 'protoss-8base-warm-steps n-warm)
      (when (>= n-warm 3)
        (hash-update! sst-p 'protoss-8base-step-ms-cnt add1 0)
        (hash-update! sst-p 'protoss-8base-step-ms-sum (lambda (v) (+ v step-dt-ms)) 0.0)))
    (when skip-z213?
      (define nz-warm (add1 (hash-ref sst-p 'zerg-213tumor-warm-steps 0)))
      (hash-set! sst-p 'zerg-213tumor-warm-steps nz-warm)
      (when (>= nz-warm 4)
        (define nz-cnt (add1 (hash-ref sst-p 'zerg-213tumor-step-ms-cnt 0)))
        (hash-set! sst-p 'zerg-213tumor-step-ms-cnt nz-cnt)
        (hash-update! sst-p 'zerg-213tumor-step-ms-sum (lambda (v) (+ v step-dt-ms)) 0.0)
        (when (>= nz-cnt 32)
          (hash-set! sst-p 'zerg-213tumor-perf-armed #f)))))
  (define fp-res (hash-ref step-res 'fairplay-step-result #f))
  (define bot-acts
    (if (not skip-sexp-now?)
        (append (hash-ref step-res 'actions '())
                (hash-ref step-res 'mirror-actions '()))
        (if (not fp-res)
            '()
            (let* ([sst-cg (canary-world-script-state w)]
                   [prev-cg-ht (hash-ref! sst-cg 'wire-prev-cg-ht (lambda () (make-hasheqv)))]
                   [post-cg-ht (attention-feedback-bound-control-group-tags (fairplay-step-result-feedback fp-res))])
              (reverse
               (for/fold ([acc '()]) ([cg-idx (in-range 10)])
                 (define cur-tags (hash-ref post-cg-ht cg-idx '()))
                 (define prev-tags (hash-ref prev-cg-ht cg-idx '()))
                 (cond
                   [(equal? cur-tags prev-tags) acc]
                   [(null? cur-tags)
                    (hash-remove! prev-cg-ht cg-idx)
                    acc]
                   [(and (pair? prev-tags)
                         (for/and ([pt (in-list prev-tags)]) (memv pt cur-tags)))
                    (define added (filter (lambda (t) (not (memv t prev-tags))) cur-tags))
                    (define op (if (memv cg-idx '(0 1 2 3)) 'control-group-append-steal 'control-group-append))
                    (hash-set! prev-cg-ht cg-idx cur-tags)
                    (cons (list op cg-idx added) acc)]
                   [else
                    (define op (if (memv cg-idx '(0 1 2 3)) 'control-group-steal 'control-group-set))
                    (hash-set! prev-cg-ht cg-idx cur-tags)
                    (cons (list op cg-idx cur-tags) acc)])))))))

  (define pre-step-cam-x (canary-world-cam-x w))
  (define pre-step-cam-y (canary-world-cam-y w))
  (canary-verify-wire-step! w fp-res bot-acts)
  (execute-wire-commands! w fp-res #:pre-cam-x pre-step-cam-x #:pre-cam-y pre-step-cam-y)
  (record-step-metrics! w step-res)
  (define eff-dt
    (cond
      [skip-z213? 2]
      [(not adaptive?) dt-frames]
      [(and fp-res (fairplay-camera-move? (fairplay-step-result-wire-camera-action fp-res)))
       (min 4 dt-frames)]
      [(or (memq (canary-world-scenario-id w)
                 '(w41_nuke_320f_keepout_mode_exit_cancel_scan_and_fp2_smart
                   w41_zvt_hive_t3_ultralisk_viper_abduct_and_cg9_observer
                   w42_cliff_geyser_stall_break_raven_vanguard_and_viking_15_5t_standoff
                   w42_worker_rush_2miner_zergling_safe_rear_depot_and_oracle_ht_energy
                   w43_fp4_relocated_cc_post_coalesce_guard_and_tank_melee_ff_18t_leapfrog
                   w44_cliff_air_convoy_splash_headroom_camera_coframe_and_guardian_shield
                   w45_pro_cg_egg_hotkey_urgent_retreat_and_prepool_kite_hp_norm
                   w45_anti_tie_convoy_median_owm_causal_pad_bc_tl_swap_and_pro_spells
                   w46_pass0d_recon_disjoint_zerg_speed_convoy_rally211_and_prepool_0miner_kite
                   w46_anti_tempest_bl_unlock_turret_escrow_zero_gas_bile_and_1oc_float
                   w47_prepool_cyclic_kite_raid_evac_and_iso2_muster_hold))
           (memq (canary-world-subrun-id w)
                 '(zerg_viper_infestor_75e_hold_and_corruptor_broodlord_staging
                   terran_zero_army_endgame_2688f_cleared_pad_expiry_and_convoy_bypass
                   pc_vs_random_safe_cheese_and_cg9_ht_no_amove
                   tc_proxy_2rax_reaper_abort_sync_and_addon_lift_pad_dedup
                   protoss_w47_pvp_sentry_cap_oracle_prune
                   zerg_w47_12pool_cheese_commit_zero_home_spine
                   protoss_w48_vc_proxy_stargate_and_ring_recon
                   zerg_w48_12pool_commit_launch_and_ring_recon
                   terran_w48_post_fallback_factory_expand_and_ring_recon
                   protoss_w48_anti_bc_stargate_focus_tank_guard_and_ht_preserve
                   zerg_w49_early_12probe_rush_still_triggers
                   terran_w49_winning_endgame_sweep_progress
                   zerg_w49_midgame_zero_blind_spores_tech_cap_and_runby_muster
                   zerg_w50_unpressured_drones_and_stacked_inject_priority
                   zerg_w50_early_wipe_6s_disengage_and_deathball_hold
                   protoss_w51_upg_430_weapons_first_gas_freeze_and_battery_cap
                   terran_w51_upg_430_weapons_first_and_zero_sav_ghost
                   zerg_w51_mixed_anti_pf_tank_guard_and_bane_decay
                   protoss_w51_sentry_gs_ht_storm_and_robo_waste_cap
                   terran_w51_biotank_push_sync_tether))
           (and (eq? (canary-world-subrun-id w)
                     'terran_w50_tvt_presiege_16_5t_dwell_and_no_churn)
                (>= (/ (exact->inexact (canary-world-frame w)) SC2-FASTER-FPS) 164.0))
           (and (eq? (canary-world-subrun-id w)
                     'zc_fog_roach_ravager_commit_and_cg9_viper_infestor_no_amove)
                (>= (/ (exact->inexact (canary-world-frame w)) SC2-FASTER-FPS) 220.0)))
       dt-frames]
      [(and (memq (canary-world-scenario-id w)
                  '(tvt_handoff_escape_leapfrog_and_tvp_ghost_emp_splashsafe
                    zerg_6base_viper_broodlord_and_protoss_1base_choke_hold
                    terran_cg8_upgs_supply255_creptdepot_home_land
                    multiprong_35pct_peel_offscreen_unroot_vc_grad_nuke_workerrush
                    protoss_5base_pvt_storm_colossus_prism_and_safe_pylon
                    zerg_213tumor_perf_broodlord_causticspray_flyer_upgs))
            (world-has-active-combat-proximity? w))
       dt-frames]
      [(> (length (canary-world-buildings w)) 28)
       (* 4 dt-frames)]
      [(world-has-active-combat-proximity? w)
       (exact-round (* 1.5 dt-frames))]
      [else
       (* 2 dt-frames)]))
  (advance-world-physics! w eff-dt)
  (define alive-ally-set
    (SetUnion
     (for/seteqv ([u (in-list (canary-world-units w))] #:when (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0)))
       (canary-unit-tag u))
     (for/seteqv ([b (in-list (canary-world-buildings w))] #:when (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)))
       (canary-bldg-tag b))))
  (prune-dead-wire-cgs! w alive-ally-set)
  step-res)

(define (SetUnion a b)
  (set-union a b))

(define (round2 x)
  (/ (round (* 100.0 (exact->inexact x))) 100.0))

(define (run-canary-subrun scenario-id subrun-id race enemy-race horizon-sec
                           #:dt-frames [dt-frames CANARY-DEFAULT-DT-FRAMES])
  (random-seed 202633)
  (collect-garbage)
  (define t0 (current-inexact-monotonic-milliseconds))
  (define w (make-canary-world scenario-id subrun-id race enemy-race))
  (define horizon-frames (SC2-SECONDS->FRAMES horizon-sec))
  (dynamic-wind
    void
    (lambda ()
      (let loop ()
        (when (< (canary-world-frame w) horizon-frames)
          (step-canary-world! w dt-frames #:adaptive? #t)
          (loop))))
    (lambda ()
      (when (eq? subrun-id 'protoss_w50_pvp_robo_before_ht_and_zero_live_sav_archon)
        (reset-sc2-live-game-data!))))

  ;; Run trace fairplay audit (`tools/audit-human-fairplay.rkt`)
  (define trace-evs
    (controller-step-results->trace-events
     (reverse (canary-world-trace-step-results w))
     #:initial-cam-xy '(32.5 . 32.5)))
  (define fp-audit
    (audit-event-trace-fairplay
     trace-evs
     (canary-world-frame w)
     #:initial-cam-xy '(32.5 . 32.5)
     #:worker-tags (canary-world-worker-tags-seen w)
     #:non-combat-tags (canary-world-non-combat-tags-seen w)
     #:mineral-tags (canary-world-mineral-tags-set w)
     #:player-th-coords (canary-world-own-th-coords-seen w)
     #:enemy-th-coords (canary-world-enemy-th-coords-seen w)
     #:combat-army-count (canary-world-peak-combat-cnt w)
     #:combat-count-timeline (reverse (canary-world-combat-tl-rev w))
     #:min-fixation-dt 4
     #:strict-bot? #t))
  (define fp-metrics (hash-ref fp-audit 'metrics (hasheq)))

  ;; Summarize end-of-run structures, upgrades, units & checks
  (define ally-bldgs
    (filter (lambda (b) (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)))
            (canary-world-buildings w)))
  (define bldg-counts (make-hasheq))
  (define tot-bldg-counts (make-hasheq))
  (for ([b (in-list ally-bldgs)])
    (hash-update! tot-bldg-counts (canary-bldg-type b) add1 0)
    (when (>= (canary-bldg-build-progress b) 1.0)
      (hash-update! bldg-counts (canary-bldg-type b) add1 0)))

  (define outer-static-gt44
    (count (lambda (b)
             (and (>= (canary-bldg-build-progress b) 1.0)
                  (memq (canary-bldg-type b)
                        '(photon-cannon shield-battery bunker missile-turret
                                        planetary-fortress spine-crawler spore-crawler))
                  (> (dist2d (canary-bldg-x b) (canary-bldg-y b) 32.5 32.5) 44.0)))
           ally-bldgs))

  (define main-th-alive?
    (for/or ([b (in-list ally-bldgs)])
      (and (memq (canary-bldg-type b)
                 '(hatchery lair hive command-center orbital-command planetary-fortress nexus))
           (<= (dist2d (canary-bldg-x b) (canary-bldg-y b) 32.5 32.5) 10.0))))

  (define final-workers
    (count (lambda (u)
             (and (= (canary-unit-owner u) 1)
                  (> (canary-unit-hp u) 0.0)
                  (memq (canary-unit-type u) '(scv probe drone))))
           (canary-world-units w)))

  (define prod (canary-world-produced-counts w))
  (define upgs (canary-world-researched-upgrades w))
  (define-values (sup-used sup-cap) (recompute-ally-supply w))
  (define mean-float-sub185
    (if (> (canary-world-samples-sub185 w) 0)
        (round2 (/ (canary-world-sum-unspent-min-sub185 w)
                   (exact->inexact (canary-world-samples-sub185 w))))
        0.0))
  (define drip-ratio
    (if (> (canary-world-total-combat-deaths w) 0)
        (round2 (/ (exact->inexact (canary-world-drip-feed-deaths w))
                   (exact->inexact (canary-world-total-combat-deaths w))))
        0.0))
  (define q-produced (max 1 (hash-ref prod 'queen 0)))
  (define creep-child-per-queen
    (round2 (/ (exact->inexact (canary-world-child-tumors-spread w))
               (exact->inexact q-produced))))
  (define creep-child-per-root
    (round2 (/ (exact->inexact (canary-world-child-tumors-spread w))
               (exact->inexact (max 1 (canary-world-queen-tumors-spawned w))))))

  (define peak-60s-apm (hash-ref fp-metrics 'peak_60s_apm 0.0))
  (define peak-60s-spm (hash-ref fp-metrics 'peak_60s_spm 0.0))
  (define strict-wire-fp-ok?
    (and (hash-ref fp-audit 'pass #f)
         (= (canary-world-fixation-4f-violations w) 0)
         (= (canary-world-offscreen-28x22-violations w) 0)
         (= (canary-world-offscreen-missing-ctrl-cg w) 0)
         (<= peak-60s-apm 380.0)
         (<= peak-60s-spm 42.0)))

  (define sst-end (canary-world-script-state w))
  (define rw-sites (reverse (hash-ref sst-end 'roach-warren-sites '())))
  (define rw-safe-main?
    (and (pair? rw-sites)
         (for/and ([pt (in-list rw-sites)])
           (and (<= (dist2d (car pt) (cdr pt) 32.5 32.5) 16.5)
                (>= (dist2d (car pt) (cdr pt) 60.0 36.0) 18.0)))))
  (define elapsed-ms (round2 (- (current-inexact-monotonic-milliseconds) t0)))
  (hasheq
   'scenario_id (symbol->string scenario-id)
   'subrun_id (symbol->string subrun-id)
   'race (symbol->string race)
   'enemy_race (symbol->string enemy-race)
   'frames_simulated (canary-world-frame w)
   'minutes_simulated (round2 (/ (exact->inexact (canary-world-frame w)) 1344.0))
   'elapsed_ms elapsed-ms
   'final_minerals (canary-world-minerals w)
   'final_gas (canary-world-gas w)
   'final_supply_used sup-used
   'final_supply_cap sup-cap
   'final_workers final-workers
   'main_th_alive main-th-alive?
   'researched_upgrades (map symbol->string (reverse upgs))
   'ready_buildings (for/hasheq ([(k v) (in-hash bldg-counts)]) (values k v))
   'total_buildings (for/hasheq ([(k v) (in-hash tot-bldg-counts)]) (values k v))
   'produced_units (for/hasheq ([(k v) (in-hash prod)]) (values k v))
   'banelings_morphed (canary-world-banelings-morphed w)
   'queen_tumors_spawned (canary-world-queen-tumors-spawned w)
   'child_tumors_spread (canary-world-child-tumors-spread w)
   'creep_child_per_queen creep-child-per-queen
   'creep_child_per_root_tumor creep-child-per-root
   'peak_unspent_min_sub185 (canary-world-peak-unspent-min-sub185 w)
   'mean_unspent_min_sub185 mean-float-sub185
   'upg_22_by_11m (canary-world-upg-22-by-11m? w)
   'outer_static_gt_44t outer-static-gt44
   'offscreen_completed_robo_sg (set-count (canary-world-offscreen-completed-robo-sg-tags w))
   'wire_cg5_bound_robo_sg (set-count (canary-world-wire-cg5-bound-robo-sg-tags w))
   'ctrl_cg_bound_robo_sg (set-count (canary-world-ctrl-cg-bound-robo-sg-tags w))
   'factory_techlab_hellion_blocks (canary-world-factory-techlab-hellion-blocks w)
   'peak_bunker_repair_scvs (canary-world-peak-bunker-repair-scvs w)
   'proactive_bunker_repair_scvs (canary-world-proactive-bunker-repair-scvs w)
   'total_combat_deaths (canary-world-total-combat-deaths w)
   'drip_feed_deaths (canary-world-drip-feed-deaths w)
   'drip_feed_deaths_ratio drip-ratio
   'cliff_chase_ling_deaths (canary-world-cliff-chase-ling-deaths w)
   'owm_rush_peak (round2 (canary-world-owm-rush-peak w))
   'w16_freeze_frames_post4m (canary-world-w16-freeze-frames-post4m w)
   'workers_at_6m00 (canary-world-workers-at-6m00 w)
   'workers_at_6m45 (canary-world-workers-at-6m45 w)
   'workers_at_7m30 (canary-world-workers-at-7m30 w)
   'worker_target_at_7m30 (canary-world-worker-target-at-7m30 w)
   'queens_by_6m45 (canary-world-queens-by-6m45 w)
   'spores_by_6m45 (canary-world-spores-by-6m45 w)
   'peak_lone_scout_peeled_workers (hash-ref sst-end 'peak-lone-scout-peeled-workers 0)
   'clump_6plus_patch_evac_cmds (hash-ref sst-end 'clump-6plus-patch-evac-cmds 0)
   'min_gstar_7to9m (hash-ref sst-end 'min-gstar-7to9m 0)
   'gstar_poke_samples (hash-ref sst-end 'gstar-poke-samples 0)
   'min_wstar_3b_7to9m (hash-ref sst-end 'min-wstar-3b-7to9m 0)
   'peak_ready_bases_7to9m (hash-ref sst-end 'peak-ready-bases-7to9m 0)
   'roach_warrens_built (hash-ref sst-end 'roach-warrens-built 0)
   'roach_warren_safe_behind_main rw-safe-main?
   'bldg_corpse_rebuilds (hash-ref sst-end 'bldg-corpse-rebuilds 0)
   'engaged_attack_cmds (hash-ref sst-end 'engaged-attack-cmds 0)
   'weapons_off_dive_deaths (hash-ref sst-end 'weapons-off-dive-deaths 0)
   'reinforce_swept_into_cg1 (hash-ref sst-end 'reinforce-swept-into-cg1 0)
   'pvp_unscouted_bstar_gt2_violations (hash-ref sst-end 'pvp-unscouted-bstar-gt2-violations 0)
   'robo_gt450g_immortal_orders (hash-ref sst-end 'robo-gt450g-immortal-orders 0)
   'guardian_shield_casts (hash-ref sst-end 'guardian-shield-casts 0)
   'halluc_before_gs_violations (hash-ref sst-end 'halluc-before-gs-violations 0)
   'purification_novas_cast (hash-ref sst-end 'purification-novas-cast 0)
   'nova_forward_steers (hash-ref sst-end 'nova-forward-steers 0)
   'nova_merged_with_army_cmds (hash-ref sst-end 'nova-merged-with-army-cmds 0)
   'nova_backward_pulls (hash-ref sst-end 'nova-backward-pulls 0)
   'nexus_recalls_executed (hash-ref sst-end 'nexus-recalls-executed 0)
   'nexus_recalls_cg4_bound (hash-ref sst-end 'nexus-recalls-cg4-bound 0)
   'units_recalled_saved (hash-ref sst-end 'units-recalled-saved 0)
   'proxy_gateways_built (hash-ref sst-end 'proxy-gateways-built 0)
   'main_gateways_built (hash-ref sst-end 'main-gateways-built 0)
   'adept_shades_cast (hash-ref sst-end 'adept-shades-cast 0)
   'adept_shades_cancelled (hash-ref sst-end 'adept-shades-cancelled 0)
   'adept_offscreen_cg_cancels (hash-ref sst-end 'adept-offscreen-cg-cancels 0)
   'adept_shades_teleported (hash-ref sst-end 'adept-shades-teleported 0)
   'crawlers_uprooted (hash-ref sst-end 'crawlers-uprooted 0)
   'crawler_transit_moves (hash-ref sst-end 'crawler-transit-moves 0)
   'crawlers_rooted_forward (hash-ref sst-end 'crawlers-rooted-forward 0)
   'rock_clear_batches (hash-ref sst-end 'rock-clear-batches 0)
   'min_rock_clear_batch_tags (hash-ref sst-end 'min-rock-clear-batch-tags 0)
   'rocks_destroyed (hash-ref sst-end 'rocks-destroyed 0)
   'watchtower_cg9_bound (hash-ref sst-end 'watchtower-cg9-bound #f)
   'watchtower_captured (hash-ref sst-end 'watchtower-captured #f)
   'antilift_initial_supply (hash-ref sst-end 'antilift-initial-supply 0)
   'antilift_crawler_drone_morphs (hash-ref sst-end 'antilift-crawler-drone-morphs 0)
   'antilift_flyer_hunters_born
   (max 0 (- (+ (hash-ref prod 'corruptor 0) (hash-ref prod 'mutalisk 0))
             (hash-ref sst-end 'antilift-pre-flyers 0)))
   'corner_factory_flying_destroyed (hash-ref sst-end 'corner-factory-flying-destroyed? #f)
   'rejected_tumor_not_bricked (hash-ref sst-end 'rejected-tumor-not-bricked? #f)
   'rejected_tumor_clean_retries (hash-ref sst-end 'rejected-tumor-clean-retries 0)
   'rejected_tumor_retry_dt (hash-ref sst-end 'rejected-tumor-retry-dt 0)
   'overseer_clamp_samples (hash-ref sst-end 'overseer-clamp-samples 0)
   'overseer_clamp_violations (hash-ref sst-end 'overseer-clamp-violations 0)
   'owm_deepfog_peak_eb_ge8000 (hash-ref sst-end 'owm-deepfog-peak-eb-ge8000 0)
   'tvt_defend_rush_2b_upg_ticks (hash-ref sst-end 'tvt-defend-rush-2b-upg-ticks 0)
   'reland_resolved_and_landed (hash-ref sst-end 'reland-resolved-and-landed? #f)
   'pvz_peaceful_pool_cleared_early (hash-ref sst-end 'pvz-peaceful-pool-cleared-early? #f)
   'protoss_8base_mean_step_ms
   (if (> (hash-ref sst-end 'protoss-8base-step-ms-cnt 0) 0)
       (round2 (/ (hash-ref sst-end 'protoss-8base-step-ms-sum 0.0)
                  (exact->inexact (hash-ref sst-end 'protoss-8base-step-ms-cnt 1))))
       999.0)
   'protoss_8base_step_samples (hash-ref sst-end 'protoss-8base-step-ms-cnt 0)
   'warp_prism_913_unloads (hash-ref sst-end 'warp-prism-913-unloads 0)
   'generic_3669_unloads (hash-ref sst-end 'generic-3669-unloads 0)
   'zvp_false_anti_early_rush_branches (hash-ref sst-end 'zvp-false-anti-early-rush-branches 0)
   'drones_at_4m00 (hash-ref sst-end 'drones-at-4m00 0)
   'hatcheries_at_4m00 (hash-ref sst-end 'hatcheries-at-4m00 0)
   'lurker_upg_started (hash-ref sst-end 'lurker-upg-started #f)
   'banes_morphed_vs_stalker_immortal
   (max 0 (- (canary-world-banelings-morphed w) (hash-ref sst-end 'pre-stalker-banelings 0)))
   'offscreen_cg_lurker_burrows (hash-ref sst-end 'offscreen-cg-lurker-burrows 0)
   'viper_consumes_cast (hash-ref sst-end 'viper-consumes-cast 0)
   'watchtower_post_arrival_move16_repeats (hash-ref sst-end 'watchtower-post-arrival-move16-repeats 0)
   'turret_repair_scv_ticks (hash-ref sst-end 'turret-repair-scv-ticks 0)
   'raven_matrix_3747_casts (hash-ref sst-end 'raven-matrix-3747-casts 0)
   'offscreen_thor_ap_2362_morphs (hash-ref sst-end 'offscreen-thor-ap-2362-morphs 0)
   'cooling_viking_merged_into_marine_atk (hash-ref sst-end 'cooling-viking-merged-into-marine-atk 0)
   'viking_separated_kite_moves (hash-ref sst-end 'viking-separated-kite-moves 0)
   'peak_observer_viking_weight (round2 (hash-ref sst-end 'peak-observer-viking-weight 0.0))
   'vikings_ordered_under_observers
   (max 0 (- (+ (hash-ref prod 'viking-fighter 0) (hash-ref prod 'viking 0))
             (hash-ref sst-end 'pre-obs-vikings 0)))
   'stranded_proxy_rax_lifted (hash-ref sst-end 'stranded-proxy-rax-lifted 0)
   'pvt_entered_anti_1base_proxy (hash-ref sst-end 'pvt-entered-anti-1base-proxy #f)
   'pvt_deescalated_to_macro (hash-ref sst-end 'pvt-deescalated-to-macro #f)
   'hallucination_oracle_2114_casts (hash-ref sst-end 'hallucination-oracle-2114-casts 0)
   'hallucination_phoenix_154_casts (hash-ref sst-end 'hallucination-phoenix-154-casts 0)
   'max_stalker_immortal_march_sep (round2 (hash-ref sst-end 'max-stalker-immortal-march-sep 0.0))
   'immortal_march_advance_tiles (round2 (hash-ref sst-end 'immortal-march-advance-tiles 0.0))
   'tvt_handoff_unlatched (hash-ref sst-end 'tvt-handoff-unlatched #f)
   'tank_leapfrog_unsiege_events (hash-ref sst-end 'tank-leapfrog-unsiege-events 0)
   'tank_leapfrog_max_unsiege_frac_at_20t (round2 (hash-ref sst-end 'tank-leapfrog-max-unsiege-frac-at-20t 0.0))
   'tank_leapfrog_resiege_ge13t (hash-ref sst-end 'tank-leapfrog-resiege-ge13t 0)
   'prepush_scan_399_with_raven (hash-ref sst-end 'prepush-scan-399-with-raven 0)
   'outer_pf_1450_morphs (hash-ref sst-end 'outer-pf-1450-morphs 0)
   'inner_pf_1450_violations (hash-ref sst-end 'inner-pf-1450-violations 0)
   'tvp_false_anti_proxy_ticks (hash-ref sst-end 'tvp-false-anti-proxy-ticks 0)
   'peak_tvp_ghost_weight (round2 (hash-ref sst-end 'peak-tvp-ghost-weight 0.0))
   'emp_round_1628_casts (hash-ref sst-end 'emp-round-1628-casts 0)
   'tank_friendly_bio_focus_violations (hash-ref sst-end 'tank-friendly-bio-focus-violations 0)
   'tank_splashsafe_deep_focus_cmds (hash-ref sst-end 'tank-splashsafe-deep-focus-cmds 0)
   'bio_kite_retreat_vs_chargelot_cmds (hash-ref sst-end 'bio-kite-retreat-vs-chargelot-cmds 0)
   'min_zerg_macro_wstar (hash-ref sst-end 'min-zerg-macro-wstar 0)
   'fogged_expand_prewalk_cmds (hash-ref sst-end 'fogged-expand-prewalk-cmds 0)
   'fogged_expand_escrow_ticks (hash-ref sst-end 'fogged-expand-escrow-ticks 0)
   'dual_t3_zero_unit_violations (hash-ref sst-end 'dual-t3-zero-unit-violations 0)
   'viper_abduct_2067_casts (hash-ref sst-end 'viper-abduct-2067-casts 0)
   'viper_bcloud_2063_casts (hash-ref sst-end 'viper-bcloud-2063-casts 0)
   'viper_pbomb_2542_casts (hash-ref sst-end 'viper-pbomb-2542-casts 0)
   'viper_150e_leash_retreat_violations (hash-ref sst-end 'viper-150e-leash-retreat-violations 0)
   'psistorm_2wing_splits (hash-ref sst-end 'psistorm-2wing-splits 0)
   'post_decay_owm_eb_max (hash-ref sst-end 'post-decay-owm-eb-max 99)
   'protoss_3rd_nexus_under_1base_violations (hash-ref sst-end 'protoss-3rd-nexus-under-1base-violations 0)
   'front_choke_shield_batteries (hash-ref sst-end 'front-choke-shield-batteries 0)
   'rear_pocket_shield_battery_violations (hash-ref sst-end 'rear-pocket-shield-battery-violations 0)
   'ramp_force_field_1526_casts (hash-ref sst-end 'ramp-force-field-1526-casts 0)
   'energy_recharge_4126_casts (hash-ref sst-end 'energy-recharge-4126-casts 0)
   'energy_recharge_4126_cd_violations (hash-ref sst-end 'energy-recharge-4126-cd-violations 0)
   'chrono_3755_during_4126_cd (hash-ref sst-end 'chrono-3755-during-4126-cd 0)
   'supply_drop_255_casts (hash-ref sst-end 'supply-drop-255-casts 0)
   'supply_drop_ahead_of_mule (hash-ref sst-end 'supply-drop-ahead-of-mule #f)
   'mule_before_supply_drop_violations (hash-ref sst-end 'mule-before-supply-drop-violations 0)
   'crept_tile_depot_cmds (hash-ref sst-end 'crept-tile-depot-cmds 0)
   'replacement_depots_ordered_46_39 (hash-ref sst-end 'replacement-depots-ordered-46-39 0)
   'home_fac_landed_le34t (hash-ref sst-end 'home-fac-landed-le34t 0)
   'battlefield_gt34t_land_violations (hash-ref sst-end 'battlefield-gt34t-land-violations 0)
   'cg8_bound_ebay_and_armory (hash-ref sst-end 'cg8-bound-ebay-and-armory #f)
   'outer_6b_defend_rush_ticks (hash-ref sst-end 'outer-6b-defend-rush-ticks 0)
   'sav_plating1_freeze_ticks (hash-ref sst-end 'sav-plating1-freeze-ticks 0)
   'w39_infantry_upg_started (hash-ref sst-end 'w39-infantry-upg-started #f)
   'w39_veh_ship_upg_started (hash-ref sst-end 'w39-veh-ship-upg-started #f)
   'worker_rush_attack_cmds (hash-ref sst-end 'worker-rush-attack-cmds 0)
   'worker_rush_healthy_batch_move_retreats (hash-ref sst-end 'worker-rush-healthy-batch-move-retreats 0)
   'worker_rush_probes_killed (hash-ref sst-end 'worker-rush-probes-killed 0)
   'nuke_evac_ge11_5t_batches (hash-ref sst-end 'nuke-evac-ge11-5t-batches 0)
   'nuke_evac_min_batch_tags (hash-ref sst-end 'nuke-evac-min-batch-tags 0)
   'peel_peak_hd_count (hash-ref sst-end 'peel-peak-hd-count 0)
   'peel_max_hd_frac (round2 (hash-ref sst-end 'peel-max-hd-frac 0.0))
   'peel_min_ma_frac (round2 (hash-ref sst-end 'peel-min-ma-frac 0.0))
   'offscreen_tank_390_unroots (hash-ref sst-end 'offscreen-tank-390-unroots 0)
   'offscreen_lib_2560_unroots (hash-ref sst-end 'offscreen-lib-2560-unroots 0)
   'offscreen_lurker_2110_unroots (hash-ref sst-end 'offscreen-lurker-2110-unroots 0)
   'offscreen_mine_2097_unroots (hash-ref sst-end 'offscreen-mine-2097-unroots 0)
   'carrier_hull_focus_cmds (hash-ref sst-end 'carrier-hull-focus-cmds 0)
   'interceptor_focus_violations (hash-ref sst-end 'interceptor-focus-violations 0)
   'vc_saw_cheese_commit (hash-ref sst-end 'vc-saw-cheese-commit #f)
   'vc_graduated_to_followup_pb (hash-ref sst-end 'vc-graduated-to-followup-pb #f)
   'nexus4_lt6_fac_violations (hash-ref sst-end 'nexus4-lt6-fac-violations 0)
   'pvt_5b_comp_samples (hash-ref sst-end 'pvt-5b-comp-samples 0)
   'pvt_5b_min_zealot_stalker_share (round2 (hash-ref sst-end 'pvt-5b-min-zealot-stalker-share 0.0))
   'pvt_5b_max_warp_prism_share (round2 (hash-ref sst-end 'pvt-5b-max-warp-prism-share 9.0))
   'pvt_5b_saw_ht_share (hash-ref sst-end 'pvt-5b-saw-ht-share #f)
   'escort_prism_attached_main_army (hash-ref sst-end 'escort-prism-attached-main-army #f)
   'escort_prism_1528_phased_5to9t (hash-ref sst-end 'escort-prism-1528-phased-5to9t 0)
   'psi_storm_1036_casts (hash-ref sst-end 'psi-storm-1036-casts 0)
   'colossus_inward_dive_violations (hash-ref sst-end 'colossus-inward-dive-violations 0)
   'colossus_rear_leash_holds (hash-ref sst-end 'colossus-rear-leash-holds 0)
   'subparity_30sup_regroup_holds (hash-ref sst-end 'subparity-30sup-regroup-holds 0)
   'subparity_30sup_premature_commits (hash-ref sst-end 'subparity-30sup-premature-commits 0)
   'cohesion_saw_full_commit (hash-ref sst-end 'cohesion-saw-full-commit #f)
   'depleted_vanguard_pulled_back_regroup (hash-ref sst-end 'depleted-vanguard-pulled-back-regroup #f)
   'gt16t_midmap_commit_merge_violations (hash-ref sst-end 'gt16t-midmap-commit-merge-violations 0)
   'turtle_losing_commit_violations (hash-ref sst-end 'turtle-losing-commit-violations 0)
   'turtle_standoff_or_hold_ticks (hash-ref sst-end 'turtle-standoff-or-hold-ticks 0)
   'turtle_fleet_beacons (hash-ref sst-end 'turtle-fleet-beacons 0)
   'turtle_stargates (hash-ref sst-end 'turtle-stargates 0)
   'block_74_70_init_used (hash-ref sst-end 'block-74-70-init-used 0)
   'block_74_70_init_cap (hash-ref sst-end 'block-74-70-init-cap 0)
   'unblock_74_70_pylons_ordered (hash-ref sst-end 'unblock-74-70-pylons-ordered 0)
   'unblock_74_70_safe_home_pylons (hash-ref sst-end 'unblock-74-70-safe-home-pylons 0)
   'unblock_74_70_under_fire_repower_violations (hash-ref sst-end 'unblock-74-70-under-fire-repower-violations 0)
   'unblock_74_70_outer_th_violations (hash-ref sst-end 'unblock-74-70-outer-th-violations 0)
   'zerg_213tumor_mean_step_ms
   (if (> (hash-ref sst-end 'zerg-213tumor-step-ms-cnt 0) 0)
       (round2 (/ (hash-ref sst-end 'zerg-213tumor-step-ms-sum 0.0)
                  (exact->inexact (hash-ref sst-end 'zerg-213tumor-step-ms-cnt 1))))
       999.0)
   'zerg_213tumor_step_samples (hash-ref sst-end 'zerg-213tumor-step-ms-cnt 0)
   'post_213_excess_spreads (hash-ref sst-end 'post-213-excess-spreads 0)
   'zerg_unlatched_cap_air (hash-ref sst-end 'zerg-unlatched-cap-air #f)
   'peak_corruptor_count_post_air (hash-ref sst-end 'peak-corruptor-count-post-air 0)
   'corruptor_gt190_headroom_violations (hash-ref sst-end 'corruptor-gt190-headroom-violations 0)
   'brood_lord_1372_morphs (hash-ref sst-end 'brood-lord-1372-morphs 0)
   'caustic_spray_2324_casts (hash-ref sst-end 'caustic-spray-2324-casts 0)
   'caustic_spray_2324_max_batch (hash-ref sst-end 'caustic-spray-2324-max-batch 0)
   'sav_mutalisk_at_200_violations (hash-ref sst-end 'sav-mutalisk-at-200-violations 0)
   'peak_antimuta_mutalisk_share (round2 (hash-ref sst-end 'peak-antimuta-mutalisk-share 9.0))
   'mutalisks_trained_vs_antimuta
   (max 0 (- (hash-ref prod 'mutalisk 0) (hash-ref sst-end 'pre-antimuta-mutalisks 0)))
   'parallel_evo_and_spire_research (hash-ref sst-end 'parallel-evo-and-spire-research #f)
   'spire_flyer_1_started (hash-ref sst-end 'spire-flyer-1-started #f)
   'spire_flyer_2_started (hash-ref sst-end 'spire-flyer-2-started #f)
   'w41_fp2_scv_move_frame (hash-ref sst-end 'w41-fp2-scv-move-frame -1)
   'w41_fp2_halted_spawn_dt (hash-ref sst-end 'w41-fp2-halted-spawn-dt -1)
   'w41_fp2_smart1_dt (hash-ref sst-end 'w41-fp2-smart1-dt -1)
   'w41_halted_refinery_smart1_cmds (hash-ref sst-end 'w41-halted-refinery-smart1-cmds 0)
   'w41_halted_refinery_resumed (hash-ref sst-end 'w41-halted-refinery-resumed #f)
   'w41_nuke_tank_390_exits (hash-ref sst-end 'w41-nuke-tank-390-exits 0)
   'w41_nuke_prism_1530_exits (hash-ref sst-end 'w41-nuke-prism-1530-exits 0)
   'w41_nuke_ghost_cancel_scans_399 (hash-ref sst-end 'w41-nuke-ghost-cancel-scans-399 0)
   'w41_nuke_keepout_reentry_violations (hash-ref sst-end 'w41-nuke-keepout-reentry-violations 0)
   'w41_nuke_late_keepout_samples (hash-ref sst-end 'w41-nuke-late-keepout-samples 0)
   'w41_nuke_late_inside_unit_samples (hash-ref sst-end 'w41-nuke-late-inside-unit-samples 0)
   'w41_ultralisk_1348_queued (hash-ref sst-end 'w41-ultralisk-1348-queued 0)
   'w41_hive_sub200g_gas_flush_violations (hash-ref sst-end 'w41-hive-sub200g-gas-flush-violations 0)
   'w41_greater_spire_1220_started (hash-ref sst-end 'w41-greater-spire-1220-started #f)
   'w41_viper_tank_abduct_2067 (hash-ref sst-end 'w41-viper-tank-abduct-2067 0)
   'w41_viper_tank_bcloud_2063 (hash-ref sst-end 'w41-viper-tank-bcloud-2063 0)
   'w41_viper_medivac_pbomb_violations (hash-ref sst-end 'w41-viper-medivac-pbomb-violations 0)
   'w41_obs_spawned_offscreen (hash-ref sst-end 'w41-obs-spawned-offscreen #f)
   'w41_detector_bind_glances (hash-ref sst-end 'w41-detector-bind-glances 0)
   'w41_observer_cg9_bound (hash-ref sst-end 'w41-observer-cg9-bound #f)
   'w41_observer_max_travel_tiles (round2 (hash-ref sst-end 'w41-observer-max-travel-tiles 0.0))
   'w41_observer_reached_army_escort (hash-ref sst-end 'w41-observer-reached-army-escort #f)
   'w42_cliff_lair_prioritized_ticks (hash-ref sst-end 'w42-cliff-lair-prioritized-ticks 0)
   'w42_cliff_geyser_inward_snap_ticks (hash-ref sst-end 'w42-cliff-geyser-inward-snap-ticks 0)
   'w42_uphill_fog_scans_399 (hash-ref sst-end 'w42-uphill-fog-scans-399 0)
   'w42_blind_cliff_tank_390_unsieges (hash-ref sst-end 'w42-blind-cliff-tank-390-unsieges 0)
   'w42_oc_crept_pad_blacklisted (hash-ref sst-end 'w42-oc-crept-pad-blacklisted? #f)
   'w42_oc_relanded_clean_pad (hash-ref sst-end 'w42-oc-relanded-clean-pad? #f)
   'w42_viking_standoff_samples (hash-ref sst-end 'w42-viking-standoff-samples 0)
   'w42_viking_min_tempest_dist (round2 (hash-ref sst-end 'w42-viking-min-tempest-dist 999.0))
   'w42_viking_deadzone_violations (+ (hash-ref sst-end 'w42-viking-deadzone-cmd-violations 0)
                                      (hash-ref sst-end 'w42-viking-deadzone-pos-violations 0))
   'w42_raven_vanguard_escort_samples (hash-ref sst-end 'w42-raven-vanguard-escort-samples 0)
   'raven_aam_3753_casts (hash-ref sst-end 'raven-aam-3753-casts 0)
   'w42_wr_sub50m_samples (hash-ref sst-end 'w42-wr-sub50m-samples 0)
   'w42_wr_min_retained_miners_sub50m (hash-ref sst-end 'w42-wr-min-retained-miners-sub50m 0)
   'w42_wr_zerglings_1343_queued (hash-ref sst-end 'w42-wr-zerglings-1343-queued 0)
   'w42_wr_plateau_sticky_atks (hash-ref sst-end 'w42-wr-plateau-sticky-atks 0)
   'w42_wr_ramp_descent_violations (hash-ref sst-end 'w42-wr-ramp-descent-violations 0)
   'w42_safe_rear_depots (hash-ref sst-end 'w42-safe-rear-depots 0)
   'w42_front_ramp_depot_violations (hash-ref sst-end 'w42-front-ramp-depot-violations 0)
   'w42_recovery_cybercore_894_cmds (hash-ref sst-end 'w42-recovery-cybercore-894-cmds 0)
   'w42_recovery_cybercore_total (hash-ref sst-end 'w42-recovery-cybercore-total 0)
   'w42_oracle_opening_stasis_2505_violations (hash-ref sst-end 'w42-oracle-opening-stasis-2505-violations 0)
   'w42_oracle_min_pre_raid_energy (round2 (hash-ref sst-end 'w42-oracle-min-pre-raid-energy 0.0))
   'w42_oracle_raid_travel_tiles (round2 (hash-ref sst-end 'w42-oracle-raid-travel-tiles 0.0))
   'w42_ht_safe_rear_warps (hash-ref sst-end 'w42-ht-safe-rear-warps 0)
   'w42_ht_unsafe_frontline_warp_violations (hash-ref sst-end 'w42-ht-unsafe-frontline-warp-violations 0)
   'w42_ht_psiblast_attack23_violations (hash-ref sst-end 'w42-ht-psiblast-attack23-violations 0)
   'w42_ht_rear_leash_holds (hash-ref sst-end 'w42-ht-rear-leash-holds 0)
   'w43_reloc_safe_patch_gathers (hash-ref sst-end 'w43-reloc-safe-patch-gathers 0)
   'w43_reloc_hazard_fp4a_violations (hash-ref sst-end 'w43-reloc-hazard-fp4a-violations 0)
   'w43_fp4b_trimmed_atk_batches (hash-ref sst-end 'w43-fp4b-trimmed-atk-batches 0)
   'w43_fp4b_post20_full_atk_batches (hash-ref sst-end 'w43-fp4b-post20-full-atk-batches 0)
   'w43_fp4b_drill_violations (hash-ref sst-end 'w43-fp4b-drill-violations 0)
   'w43_tank_safe_struct_redirects (hash-ref sst-end 'w43-tank-safe-struct-redirects 0)
   'w43_tank_ff_2eq2_violations (hash-ref sst-end 'w43-tank-ff-2eq2-violations 0)
   'w43_tank_melee_overrun_390 (hash-ref sst-end 'w43-tank-melee-overrun-390 0)
   'w43_tank_18t_commit_leapfrog_390 (hash-ref sst-end 'w43-tank-18t-commit-leapfrog-390 0)
   'w43_rooted_tank_gt13t_amove_violations (hash-ref sst-end 'w43-rooted-tank-gt13t-amove-violations 0)
   'w43_viper_infestor_attack23_violations (hash-ref sst-end 'w43-viper-infestor-attack23-violations 0)
   'w43_viper_infestor_move_holds (hash-ref sst-end 'w43-viper-infestor-move-holds 0)
   'w43_sub75_caster_hold_samples (hash-ref sst-end 'w43-sub75-caster-hold-samples 0)
   'w43_sub75_caster_main_army_violations (hash-ref sst-end 'w43-sub75-caster-main-army-violations 0)
   'w43_corruptor_staging_samples (hash-ref sst-end 'w43-corruptor-staging-samples 0)
   'w43_corruptor_premature_main_violations (hash-ref sst-end 'w43-corruptor-premature-main-violations 0)
   'w43_owm_nat_samples (hash-ref sst-end 'w43-owm-nat-samples 0)
   'w43_owm_min_bases_post185s (hash-ref sst-end 'w43-owm-min-bases-post185s 0)
   'w43_owm_false_1b_violations (hash-ref sst-end 'w43-owm-false-1b-violations 0)
   'w43_owm_6m_lair_samples (hash-ref sst-end 'w43-owm-6m-lair-samples 0)
   'w43_owm_6m_lair_min_bases (hash-ref sst-end 'w43-owm-6m-lair-min-bases 0)
   'w43_expired_2688f_cleared_pad (hash-ref sst-end 'w43-expired-2688f-cleared-pad? #f)
   'w43_swept_expired_pad_ticks (hash-ref sst-end 'w43-swept-expired-pad-ticks 0)
   'w43_convoy_bypass_forward_cmds (hash-ref sst-end 'w43-convoy-bypass-forward-cmds 0)
   'w43_convoy_backward_leash_pulls (hash-ref sst-end 'w43-convoy-backward-leash-pulls 0)
   'w43_endgame_bio_advance_tiles (round2 (hash-ref sst-end 'w43-endgame-bio-advance-tiles 0.0))
   'w44_zc_committed (hash-ref sst-end 'w44-zc-committed? #f)
   'w44_zc_post30_fog_samples (hash-ref sst-end 'w44-zc-post30-fog-samples 0)
   'w44_zc_post30_max_owm_army (round2 (hash-ref sst-end 'w44-zc-post30-max-owm-army 0.0))
   'w44_zc_premature_cancel_violations (hash-ref sst-end 'w44-zc-premature-cancel-violations 0)
   'w44_pc_safe_unknown_spec_samples (hash-ref sst-end 'w44-pc-safe-unknown-spec-samples 0)
   'w44_pc_unsafe_unknown_spec_violations (hash-ref sst-end 'w44-pc-unsafe-unknown-spec-violations 0)
   'w44_pc_random_mismatch_fallback (hash-ref sst-end 'w44-pc-random-mismatch-fallback? #f)
   'w44_tc_same_step_abort_sync (hash-ref sst-end 'w44-tc-same-step-abort-sync? #f)
   'w44_tc_abort_desync_violations (hash-ref sst-end 'w44-tc-abort-desync-violations 0)
   'w44_min_grounded_rax (hash-ref sst-end 'w44-min-grounded-rax 0)
   'w44_last_rax_lift_violations (hash-ref sst-end 'w44-last-rax-lift-violations 0)
   'w44_duplicate_land_tile_violations (hash-ref sst-end 'w44-duplicate-land-tile-violations 0)
   'w44_cg9_casters_bound (hash-ref sst-end 'w44-cg9-casters-bound? #f)
   'w44_cg1_caster_inclusion_violations (hash-ref sst-end 'w44-cg1-caster-inclusion-violations 0)
   'w44_cg9_caster_attack23_violations (hash-ref sst-end 'w44-cg9-caster-attack23-violations 0)
   'w44_cg9_caster_move16_escorts (hash-ref sst-end 'w44-cg9-caster-move16-escorts 0)
   'w44_cg1_offscreen_attack23_cmds (hash-ref sst-end 'w44-cg1-offscreen-attack23-cmds 0)
   'w44_cliff_flyer_convoy_move16_cmds (hash-ref sst-end 'w44-cliff-flyer-convoy-move16-cmds 0)
   'w44_cliff_flyer_premature_attack23_violations (hash-ref sst-end 'w44-cliff-flyer-premature-attack23-violations 0)
   'w44_cliff_min_flyer_ground_sep (round2 (hash-ref sst-end 'w44-cliff-min-flyer-ground-sep 999.0))
   'w44_splash_samples (hash-ref sst-end 'w44-splash-samples 0)
   'w44_splash_max_supply_used (hash-ref sst-end 'w44-splash-max-supply-used 0)
   'w44_splash_zergling_1343_flushes (hash-ref sst-end 'w44-splash-zergling-1343-flushes 0)
   'w44_coframe_24x18_samples (hash-ref sst-end 'w44-coframe-24x18-samples 0)
   'w44_preimpact_gs_76_casts (hash-ref sst-end 'w44-preimpact-gs-76-casts 0)
   'w44_preimpact_gs_cast_dist (round2 (hash-ref sst-end 'w44-preimpact-gs-cast-dist 0.0))
   'w44_2immortal_batch_move_releases (hash-ref sst-end 'w44-2immortal-batch-move-releases 0)
   'w44_2immortal_advance_tiles (round2 (hash-ref sst-end 'w44-2immortal-advance-tiles 0.0))
   'w45_egg_hotkey_cg1_binds (hash-ref sst-end 'w45-egg-hotkey-cg1-binds 0)
   'w45_egg_hotkey_cg6_binds (hash-ref sst-end 'w45-egg-hotkey-cg6-binds 0)
   'w45_offscreen_egg_hotkey_binds (hash-ref sst-end 'w45-offscreen-egg-hotkey-binds 0)
   'w45_cg7_detectors_bound (hash-ref sst-end 'w45-cg7-detectors-bound? #f)
   'w45_cg9_recon_bound (hash-ref sst-end 'w45-cg9-recon-bound? #f)
   'w45_cg9_queued_move16_cmds (hash-ref sst-end 'w45-cg9-queued-move16-cmds 0)
   'w45_overseer_181_casts (hash-ref sst-end 'w45-overseer-181-casts 0)
   'w45_offscreen_overseer_181_casts (hash-ref sst-end 'w45-offscreen-overseer-181-casts 0)
   'w45_offscreen_tank_388_sieges (hash-ref sst-end 'w45-offscreen-tank-388-sieges 0)
   'w45_offscreen_mine_2095_burrows (hash-ref sst-end 'w45-offscreen-mine-2095-burrows 0)
   'w45_offscreen_sentry_76_casts (hash-ref sst-end 'w45-offscreen-sentry-76-casts 0)
   'w45_retreat_start_frame (hash-ref sst-end 'w45-retreat-start-frame -1)
   'w45_urgent_retreat_move16_frame (hash-ref sst-end 'w45-urgent-retreat-move16-frame -1)
   'w45_prepool_kite_move16_batches (hash-ref sst-end 'w45-prepool-kite-move16-batches 0)
   'w45_convoy_max_front_x (round2 (hash-ref sst-end 'w45-convoy-max-front-x 0.0))
   'w45_convoy_backward_drag_violations (hash-ref sst-end 'w45-convoy-backward-drag-violations 0)
   'w45_owm_causal_samples (hash-ref sst-end 'w45-owm-causal-samples 0)
   'w45_owm_causal_max_bases (hash-ref sst-end 'w45-owm-causal-max-bases 0)
   'w45_bc_tl_viking_starve_violations (hash-ref sst-end 'w45-bc-tl-viking-starve-violations 0)
   'w45_bc_trained_cmds (hash-ref sst-end 'w45-bc-trained-cmds 0)
   'w45_swap_addon_lift_cmds (hash-ref sst-end 'w45-swap-addon-lift-cmds 0)
   'w45_halluc_owm_samples (hash-ref sst-end 'w45-halluc-owm-samples 0)
   'w45_halluc_stargate_violations (hash-ref sst-end 'w45-halluc-stargate-violations 0)
   'w45_ravager_bile_2338_casts (hash-ref sst-end 'w45-ravager-bile-2338-casts 0)
   'w45_ghost_snipe_2714_casts (hash-ref sst-end 'w45-ghost-snipe-2714-casts 0)
   'w45_concave_max_wing_sep
   (let ([pts (hash-ref sst-end 'w45-concave-wing-targets '())])
     (round2
      (for*/fold ([md 0.0]) ([p1 (in-list pts)] [p2 (in-list pts)]
                             #:when (<= (abs (- (first p1) (first p2))) 16))
        (max md (dist2d (second p1) (third p1) (second p2) (third p2))))))
   'w46_hatch_rally_211_cmds (hash-ref sst-end 'w46-hatch-rally-211-cmds 0)
   'w46_prepool_open_kite_batches (hash-ref sst-end 'w46-prepool-open-kite-batches 0)
   'w46_prepool_min_stationary_miners (hash-ref sst-end 'w46-prepool-min-stationary-miners 99)
   'w46_pass0d_recon_overseer_onscreen_steps (hash-ref sst-end 'w46-pass0d-recon-overseer-onscreen-steps 0)
   'w46_zerg_hd_speed_convoy_activations (hash-ref sst-end 'w46-zerg-hd-speed-convoy-activations 0)
   'w46_proxy_sg_mobile_aa_trained (hash-ref sst-end 'w46-proxy-sg-mobile-aa-trained 0)
   'w46_proxy_sg_premature_turret_violations (hash-ref sst-end 'w46-proxy-sg-premature-turret-violations 0)
   'w46_tank_dwell_samples (hash-ref sst-end 'w46-tank-dwell-samples 0)
   'w46_tank_premature_390_violations (hash-ref sst-end 'w46-tank-premature-390-violations 0)
   'w46_1oc_mined_out_lifts (hash-ref sst-end 'w46-1oc-mined-out-lifts 0)
   'w46_anti_tempest_vr_share (round2 (hash-ref sst-end 'w46-anti-tempest-vr-share 0.0))
   'w46_anti_tempest_carrier_share (round2 (hash-ref sst-end 'w46-anti-tempest-carrier-share 0.0))
   'w46_anti_tempest_vr_or_stalker_trained (hash-ref sst-end 'w46-anti-tempest-vr-or-stalker-trained 0)
   'w46_anti_tempest_carrier_trained (hash-ref sst-end 'w46-anti-tempest-carrier-trained 0)
   'w46_oracle_stasis_casts (hash-ref sst-end 'w46-oracle-stasis-casts 0)
   'w46_oracle_low_energy_stasis_violations (hash-ref sst-end 'w46-oracle-low-energy-stasis-violations 0)
   'w46_phoenix_owm_samples (hash-ref sst-end 'w46-phoenix-owm-samples 0)
   'w46_phoenix_phantom_stargate_violations (hash-ref sst-end 'w46-phoenix-phantom-stargate-violations 0)
   'w46_zero_gas_extractor_cmds (hash-ref sst-end 'w46-zero-gas-extractor-cmds 0)
   'w46_overseer_1448_morphs (hash-ref sst-end 'w46-overseer-1448-morphs 0)
   'w46_ravager_bile_with_lings_casts (hash-ref sst-end 'w46-ravager-bile-with-lings-casts 0)
   'w47_prepool_distinct_waypoints (length (hash-ref sst-end 'w47-prepool-distinct-waypoints '()))
   'w47_prepool_lowhp_in_kite_batches (hash-ref sst-end 'w47-prepool-lowhp-in-kite-batches 0)
   'w47_prepool_gather_evict_violations (hash-ref sst-end 'w47-prepool-gather-evict-violations 0)
   'w47_own_base_samples (hash-ref sst-end 'w47-own-base-samples 0)
   'w47_own_base_false_retreat_ticks (hash-ref sst-end 'w47-own-base-false-retreat-ticks 0)
   'w47_raid_evac_move16_batches (hash-ref sst-end 'w47-raid-evac-move16-batches 0)
   'w47_raid_resume_gather_cmds (hash-ref sst-end 'w47-raid-resume-gather-cmds 0)
   'w47_raid_resume_mining_peak (hash-ref sst-end 'w47-raid-resume-mining-peak 0)
   'w47_iso2_muster_hold_samples (hash-ref sst-end 'w47-iso2-muster-hold-samples 0)
   'w47_iso2_suicide_commit_violations (hash-ref sst-end 'w47-iso2-suicide-commit-violations 0)
   'w47_outer_turret_cmds (hash-ref sst-end 'w47-outer-turret-cmds 0)
   'w47_deadlock_2nd_factory_cmds (hash-ref sst-end 'w47-deadlock-2nd-factory-cmds 0)
   'w47_sav_ftl_deadlock_ticks (hash-ref sst-end 'w47-sav-ftl-deadlock-ticks 0)
   'w47_parity_viking_violations (hash-ref sst-end 'w47-parity-viking-violations 0)
   'w47_parity_gnd_funded_cmds (hash-ref sst-end 'w47-parity-gnd-funded-cmds 0)
   'w47_pvp_extra_sentry_violations (hash-ref sst-end 'w47-pvp-extra-sentry-violations 0)
   'w47_pvp_extra_oracle_violations (hash-ref sst-end 'w47-pvp-extra-oracle-violations 0)
   'w47_pvp_dps_trained_cmds (hash-ref sst-end 'w47-pvp-dps-trained-cmds 0)
   'w47_pvz_twilight_cmds (hash-ref sst-end 'w47-pvz-twilight-cmds 0)
   'w47_pvz_splash_bldg_cmds (hash-ref sst-end 'w47-pvz-splash-bldg-cmds 0)
   'w47_z12p_saw_cheese_commit (hash-ref sst-end 'w47-z12p-saw-cheese-commit? #f)
   'w47_z12p_home_spine_violations (hash-ref sst-end 'w47-z12p-home-spine-violations 0)
   'w48_s35_sg_window_samples (hash-ref sst-end 'w48-s35-sg-window-samples 0)
   'w48_s35_sg_alive_past_2736 (hash-ref sst-end 'w48-s35-sg-alive-past-2736? #f)
   'w48_s35_sg_premature_fallback_violations (hash-ref sst-end 'w48-s35-sg-premature-fallback-violations 0)
   'w48_s35_sg_proxy_built (hash-ref sst-end 'w48-s35-sg-proxy-built? #f)
   'w48_s35_12p_commit_ticks (hash-ref sst-end 'w48-s35-12p-commit-ticks 0)
   'w48_s35_12p_alive_past_3696 (hash-ref sst-end 'w48-s35-12p-alive-past-3696? #f)
   'w48_s35_t_factory_cmds (hash-ref sst-end 'w48-s35-t-factory-cmds 0)
   'w48_s35_t_cc_cmds (hash-ref sst-end 'w48-s35-t-cc-cmds 0)
   'w48_s35_t_peak_facs (hash-ref sst-end 'w48-s35-t-peak-facs 0)
   'w48_s35_t_peak_ccs (hash-ref sst-end 'w48-s35-t-peak-ccs 0)
   'w48_s35_t_sav_cc_deadlocks (hash-ref sst-end 'w48-s35-t-sav-cc-deadlocks 0)
   'w48_ring_initial_moves (hash-ref sst-end 'w48-ring-initial-moves 0)
   'w48_ring_queued_moves (hash-ref sst-end 'w48-ring-queued-moves 0)
   'w48_ring_cg9_bound (hash-ref sst-end 'w48-ring-cg9-bound? #f)
   'w48_ring_dup_tag_violations (hash-ref sst-end 'w48-ring-dup-tag-violations 0)
   'w48_s36_zvp_spire_violations (hash-ref sst-end 'w48-s36-zvp-spire-violations 0)
   'w48_s36_zvp_corruptor_violations (hash-ref sst-end 'w48-s36-zvp-corruptor-violations 0)
   'w48_s36_zvp_overseer_morphs (hash-ref sst-end 'w48-s36-zvp-overseer-morphs 0)
   'w48_s36_zvp_sav_corruptor_violations (hash-ref sst-end 'w48-s36-zvp-sav-corruptor-violations 0)
   'w48_s36_zvp_late_ling_violations (hash-ref sst-end 'w48-s36-zvp-late-ling-violations 0)
   'w48_s36_ling_cannon_guard_samples (hash-ref sst-end 'w48-s36-ling-cannon-guard-samples 0)
   'w48_s36_ling_cannon_suicide_violations (hash-ref sst-end 'w48-s36-ling-cannon-suicide-violations 0)
   'w48_s36_tvt_sprx_cmds (hash-ref sst-end 'w48-s36-tvt-sprx-cmds 0)
   'w48_s36_tvt_sp_cmds (hash-ref sst-end 'w48-s36-tvt-sp-cmds 0)
   'w48_s36_tvt_viking_cmds (hash-ref sst-end 'w48-s36-tvt-viking-cmds 0)
   'w48_s36_tvt_cc_cmds (hash-ref sst-end 'w48-s36-tvt-cc-cmds 0)
   'w48_s36_heavy_fac_cmds (hash-ref sst-end 'w48-s36-heavy-fac-cmds 0)
   'w48_s36_antibc_sg_cmds (hash-ref sst-end 'w48-s36-antibc-sg-cmds 0)
   'w48_s36_antibc_fb_cmds (hash-ref sst-end 'w48-s36-antibc-fb-cmds 0)
   'w48_s36_antibc_stargates_total (hash-ref sst-end 'w48-s36-antibc-stargates-total 0)
   'w48_s36_injured_bc_focus_batches (hash-ref sst-end 'w48-s36-injured-bc-focus-batches 0)
   'w48_s36_sav_archon_violations (hash-ref sst-end 'w48-s36-sav-archon-violations 0)
   'w48_s36_tank_wall_hold_samples (hash-ref sst-end 'w48-s36-tank-wall-hold-samples 0)
   'w48_s36_tank_wall_suicide_commits (hash-ref sst-end 'w48-s36-tank-wall-suicide-commits 0)
   'w48_s36_ht_premature_archon_merges (hash-ref sst-end 'w48-s36-ht-premature-archon-merges 0)
   'w49_s37_real_wr_triggers (hash-ref sst-end 'w49-s37-real-wr-triggers 0)
   'w49_s37_pf_wr_violations (hash-ref sst-end 'w49-s37-pf-wr-violations 0)
   'w49_s37_pf_siege_mix_samples (hash-ref sst-end 'w49-s37-pf-siege-mix-samples 0)
   'w49_s37_pf_bane_violations (hash-ref sst-end 'w49-s37-pf-bane-violations 0)
   'w49_s37_pf_counter_orders (hash-ref sst-end 'w49-s37-pf-counter-orders 0)
   'w49_s37_pf_melee_guard_samples (hash-ref sst-end 'w49-s37-pf-melee-guard-samples 0)
   'w49_s37_pf_melee_suicide_violations (hash-ref sst-end 'w49-s37-pf-melee-suicide-violations 0)
   'w49_s37_sweep_activated (hash-ref sst-end 'w49-s37-sweep-activated? #f)
   'w49_s37_sweep_distinct_wps (let ([ws (hash-ref sst-end 'w49-s37-sweep-active-wps #f)]) (if (set-mutable? ws) (set-count ws) 0))
   'w49_s37_sweep_atk23_cmds (hash-ref sst-end 'w49-s37-sweep-atk23-cmds 0)
   'w49_s37_sweep_atk23_distinct_targets (let ([ts (hash-ref sst-end 'w49-s37-sweep-atk23-targets #f)]) (if (set-mutable? ts) (set-count ts) 0))
   'w49_s38_p_thin_4th_nexus_violations (hash-ref sst-end 'w49-s38-p-thin-4th-nexus-violations 0)
   'w49_s38_p_thin_stargate_violations (hash-ref sst-end 'w49-s38-p-thin-stargate-violations 0)
   'w49_s38_p_gw_foundation_cmds (hash-ref sst-end 'w49-s38-p-gw-foundation-cmds 0)
   'w49_s38_pvp_splash_mix_peak (round2 (hash-ref sst-end 'w49-s38-pvp-splash-mix-peak 0.0))
   'w49_s38_pvp_robobay_cmds (hash-ref sst-end 'w49-s38-pvp-robobay-cmds 0)
   'w49_s38_pvp_robobay_seen (hash-ref sst-end 'w49-s38-pvp-robobay-seen? #f)
   'w49_s38_pvp_splash_unit_cmds (hash-ref sst-end 'w49-s38-pvp-splash-unit-cmds 0)
   'w49_s38_z_blind_spore_violations (hash-ref sst-end 'w49-s38-z-blind-spore-violations 0)
   'w49_s38_z_thin_4th_hatch_violations (hash-ref sst-end 'w49-s38-z-thin-4th-hatch-violations 0)
   'w49_s38_z_multi_tech_violations (hash-ref sst-end 'w49-s38-z-multi-tech-violations 0)
   'w49_s38_runby_detach_ticks (hash-ref sst-end 'w49-s38-runby-detach-ticks 0)
   'w49_s38_runby_outer3rd_ticks (hash-ref sst-end 'w49-s38-runby-outer3rd-ticks 0)
   'w49_s38_runby_flank_moves (hash-ref sst-end 'w49-s38-runby-flank-moves 0)
   'w49_s38_runby_shift_atks (hash-ref sst-end 'w49-s38-runby-shift-atks 0)
   'w49_s38_runby_direct_atks (hash-ref sst-end 'w49-s38-runby-direct-atks 0)
   'w49_s38_rally_muster_hold_ticks (hash-ref sst-end 'w49-s38-rally-muster-hold-ticks 0)
   'w49_s38_rally_solo_trickle_violations (hash-ref sst-end 'w49-s38-rally-solo-trickle-violations 0)
   'w49_s38_tvz_3rd_cc_cmds (hash-ref sst-end 'w49-s38-tvz-3rd-cc-cmds 0)
   'w49_s38_sav_ghost_violations (hash-ref sst-end 'w49-s38-sav-ghost-violations 0)
   'w49_s38_ghost_bank_spend_cmds (hash-ref sst-end 'w49-s38-ghost-bank-spend-cmds 0)
   'w50_s39_peak_w_star (hash-ref sst-end 'w50-s39-peak-w-star 0)
   'w50_s39_pt_workers_queued (hash-ref sst-end 'w50-s39-pt-workers-queued 0)
   'w50_s39_z_drones_queued (hash-ref sst-end 'w50-s39-z-drones-queued 0)
   'w50_s39_mule_171_casts (hash-ref sst-end 'w50-s39-mule-171-casts 0)
   'w50_s39_spec_scan_399_violations (hash-ref sst-end 'w50-s39-spec-scan-399-violations 0)
   'w50_s39_inject_251_casts (hash-ref sst-end 'w50-s39-inject-251-casts 0)
   'w50_s39_stacked_inject_251_casts (hash-ref sst-end 'w50-s39-stacked-inject-251-casts 0)
   'w50_s40_tvt_presiege_388_casts (hash-ref sst-end 'w50-s40-tvt-presiege-388-casts 0)
   'w50_s40_tvt_churn_390_casts (hash-ref sst-end 'w50-s40-tvt-churn-390-casts 0)
   'w50_s40_tvt_stage_hold_samples (hash-ref sst-end 'w50-s40-tvt-stage-hold-samples 0)
   'w50_s40_rax_cmds (hash-ref sst-end 'w50-s40-rax-cmds 0)
   'w50_s40_extra_sp_violations (hash-ref sst-end 'w50-s40-extra-sp-violations 0)
   'w50_s40_excess_medivac_violations (hash-ref sst-end 'w50-s40-excess-medivac-violations 0)
   'w50_s40_sav_viking_violations (hash-ref sst-end 'w50-s40-sav-viking-violations 0)
   'w50_s40_deathball_hold_samples (hash-ref sst-end 'w50-s40-deathball-hold-samples 0)
   'w50_s40_deathball_suicide_violations (hash-ref sst-end 'w50-s40-deathball-suicide-violations 0)
   'w50_s40_early_wipe_retreat_samples (hash-ref sst-end 'w50-s40-early-wipe-retreat-samples 0)
   'w50_s40_early_wipe_move16_cmds (hash-ref sst-end 'w50-s40-early-wipe-move16-cmds 0)
   'w50_s40_pvp_premature_ta_violations (hash-ref sst-end 'w50-s40-pvp-premature-ta-violations 0)
   'w50_s40_pvp_robo_or_upg_cmds (hash-ref sst-end 'w50-s40-pvp-robo-or-upg-cmds 0)
   'w50_s40_live_archon_samples (hash-ref sst-end 'w50-s40-live-archon-samples 0)
   'w50_s40_live_sav_archon_violations (hash-ref sst-end 'w50-s40-live-sav-archon-violations 0)
   'w51_s41_bay_cmds (hash-ref sst-end 'w51-s41-bay-cmds 0)
   'w51_s41_wep1_first (hash-ref sst-end 'w51-s41-wep1-first? #f)
   'w51_s41_arm1_before_wep1_violations (hash-ref sst-end 'w51-s41-arm1-before-wep1-violations 0)
   'w51_s41_gas_refill_cmds (hash-ref sst-end 'w51-s41-gas-refill-cmds 0)
   'w51_s41_peak_gas_harvesters (hash-ref sst-end 'w51-s41-peak-gas-harvesters 0)
   'w51_s41_depleted_gas_violations (hash-ref sst-end 'w51-s41-depleted-gas-violations 0)
   'w51_s41_battery_cap_samples (hash-ref sst-end 'w51-s41-battery-cap-samples 0)
   'w51_s41_p_excess_battery_violations (hash-ref sst-end 'w51-s41-p-excess-battery-violations 0)
   'w51_s41_p_sav_battery_violations (hash-ref sst-end 'w51-s41-p-sav-battery-violations 0)
   'w51_s41_vc_early_window_samples (hash-ref sst-end 'w51-s41-vc-early-window-samples 0)
   'w51_s41_vc_alive_mid_early (hash-ref sst-end 'w51-s41-vc-alive-mid-early? #f)
   'w51_s41_vc_premature_fallback_violations (hash-ref sst-end 'w51-s41-vc-premature-fallback-violations 0)
   'w51_s41_vc_graduated_by_425 (hash-ref sst-end 'w51-s41-vc-graduated-by-425? #f)
   'w51_s41_vc_grad_frame (hash-ref sst-end 'w51-s41-vc-grad-frame -1)
   'w51_s41_t_ghost_samples (hash-ref sst-end 'w51-s41-t-ghost-samples 0)
   'w51_s41_t_sav_ghost_violations (hash-ref sst-end 'w51-s41-t-sav-ghost-violations 0)
   'w51_s42_pf_guard_samples (hash-ref sst-end 'w51-s42-pf-guard-samples 0)
   'w51_s42_pf_suicide_violations (hash-ref sst-end 'w51-s42-pf-suicide-violations 0)
   'w51_s42_tank_guard_samples (hash-ref sst-end 'w51-s42-tank-guard-samples 0)
   'w51_s42_tank_suicide_violations (hash-ref sst-end 'w51-s42-tank-suicide-violations 0)
   'w51_s42_bane_mix_samples (hash-ref sst-end 'w51-s42-bane-mix-samples 0)
   'w51_s42_bane_share_peak (round2 (hash-ref sst-end 'w51-s42-bane-share-peak 0.0))
   'w51_s42_bane_morphs (hash-ref sst-end 'w51-s42-bane-morphs 0)
   'w51_s42_sentry_gs_casts (hash-ref sst-end 'w51-s42-sentry-gs-casts 0)
   'w51_s42_sentry_halluc_or_ff_before_gs (hash-ref sst-end 'w51-s42-sentry-halluc-or-ff-before-gs 0)
   'w51_s42_ht_storm_casts (hash-ref sst-end 'w51-s42-ht-storm-casts 0)
   'w51_s42_ht_fb_or_archon_before_storm (hash-ref sst-end 'w51-s42-ht-fb-or-archon-before-storm 0)
   'w51_s42_excess_prism_violations (hash-ref sst-end 'w51-s42-excess-prism-violations 0)
   'w51_s42_excess_observer_violations (hash-ref sst-end 'w51-s42-excess-observer-violations 0)
   'w51_s42_robo_combat_cmds (hash-ref sst-end 'w51-s42-robo-combat-cmds 0)
   'w51_s42_biotank_tether_samples (hash-ref sst-end 'w51-s42-biotank-tether-samples 0)
   'w51_s42_biotank_overextend_violations (hash-ref sst-end 'w51-s42-biotank-overextend-violations 0)
   'fairplay
   (hasheq 'strict_wire_pass strict-wire-fp-ok?
           'trace_audit_pass (hash-ref fp-audit 'pass #f)
           'decel_skips (hash-ref fp-metrics 'decel_skips 0)
           'drill_stack_violations (hash-ref fp-metrics 'drill_stack_violations 0)
           'wire_cg_cmds_emitted (canary-world-wire-cg-cmds-emitted w)
           'fixation_4f_violations (canary-world-fixation-4f-violations w)
           'offscreen_24x16_violations (canary-world-offscreen-24x16-violations w)
           'offscreen_28x22_violations (canary-world-offscreen-28x22-violations w)
           'offscreen_missing_wire_cg (canary-world-offscreen-missing-wire-cg w)
           'offscreen_missing_ctrl_cg (canary-world-offscreen-missing-ctrl-cg w)
           'mean_apm (hash-ref fp-metrics 'mean_apm 0.0)
           'peak_60s_apm peak-60s-apm
           'mean_spm (hash-ref fp-metrics 'mean_spm 0.0)
           'peak_60s_spm peak-60s-spm
           'avg_combat_batch_tags (hash-ref fp-metrics 'avg_combat_batch_tags 0.0)
           'single_unit_combat_pct (hash-ref fp-metrics 'single_unit_combat_pct 0.0))))

;; =============================================================================
;; 11. Scenario Check Evaluator & Parallel Place Runner
;; =============================================================================

(define (scenario-subrun-specs scenario-id)
  (case scenario-id
    [(zvt_210_marine_33_bane_lurker)
     (list (list scenario-id 'zerg_vs_33_marine 'Zerg 'Terran 810.0))]
    [(pvp_26_tempest_and_offscreen_robo)
     (list (list scenario-id 'protoss_vs_26_tempest 'Protoss 'Protoss 810.0))]
    [(tvt_8base_siege_tank_line)
     (list (list scenario-id 'terran_vs_siege_line 'Terran 'Terran 810.0))]
    [(pvt_proxy_concussive_marauder)
     (list (list scenario-id 'protoss_vs_proxy_marauder 'Protoss 'Terran 720.0)
           (list scenario-id 'terran_vs_proxy_marauder 'Terran 'Terran 720.0))]
    [(zvp_early_voidray_to_tempest)
     (list (list scenario-id 'zerg_vs_voidray_tempest 'Zerg 'Protoss 780.0))]
    [(all_mass_reaper_cliff_harass)
     (list (list scenario-id 'terran_vs_24_reaper 'Terran 'Terran 720.0)
           (list scenario-id 'protoss_vs_24_reaper 'Protoss 'Terran 720.0)
           (list scenario-id 'zerg_vs_24_reaper 'Zerg 'Terran 720.0))]
    [(all_scout_peel_and_poke_harvest_parity)
     (list (list scenario-id 'terran_scout_peel_poke 'Terran 'Protoss 550.0)
           (list scenario-id 'protoss_scout_peel_poke 'Protoss 'Terran 550.0)
           (list scenario-id 'zerg_scout_peel_poke 'Zerg 'Zerg 550.0))]
    [(zvz_roach_safe_pocket_and_weapons_on)
     (list (list scenario-id 'zvz_vs_2base_roach_choke 'Zerg 'Zerg 630.0)
           (list scenario-id 'zvt_engaged_tank_bio_contact 'Zerg 'Terran 450.0))]
    [(pvp_robo_headroom_gs_nova_and_recall)
     (list (list scenario-id 'pvp_5178582_repro 'Protoss 'Protoss 450.0))]
    [(proxy_4gate_adept_cancel_uproot_and_rocks)
     (list (list scenario-id 'pvt_proxy_4gate_and_adept_cancel 'Protoss 'Terran 265.0)
           (list scenario-id 'zerg_uproot_rocks_and_watchtower 'Zerg 'Zerg 480.0))]
    [(zvt_200cap_antilift_and_creep_retry)
     (list (list scenario-id 'zvt_antilift_creep_and_overseer 'Zerg 'Terran 585.0))]
    [(tvt_deepfog_upgs_reland_and_protoss_perf)
     (list (list scenario-id 'tvt_deepfog_upgs_and_reland 'Terran 'Terran 430.0)
           (list scenario-id 'pvz_poolfirst_and_8base_prism_perf 'Protoss 'Zerg 295.0))]
    [(zvp_v1parity_3hatch_lurker_burrow_and_fp8_watchtower)
     (list (list scenario-id 'zvp_v1parity_3hatch_lurker_viper_watchtower 'Zerg 'Protoss 395.0))]
    [(tvt_antibc_turret_matrix_and_pvt_observer_airshare)
     (list (list scenario-id 'tvt_antibc_turret_matrix_thor_viking 'Terran 'Terran 295.0)
           (list scenario-id 'tvp_observer_zero_airshare 'Terran 'Protoss 245.0)
           (list scenario-id 'pvt_deescalate_convoy_and_oracle_recon 'Protoss 'Terran 290.0))]
    [(tvt_handoff_escape_leapfrog_and_tvp_ghost_emp_splashsafe)
     (list (list scenario-id 'tvt_handoff_escape_leapfrog_scan_pf 'Terran 'Terran 430.0)
           (list scenario-id 'tvp_ghost_emp_splashsafe_and_kite 'Terran 'Protoss 400.0))]
    [(zerg_6base_viper_broodlord_and_protoss_1base_choke_hold)
     (list (list scenario-id 'zerg_6base_viper_broodlord_and_storm_split 'Zerg 'Terran 705.0)
           (list scenario-id 'protoss_1base_ghost_nat_choke_ff_recharge 'Protoss 'Terran 375.0))]
    [(terran_cg8_upgs_supply255_creptdepot_home_land)
     (list (list scenario-id 'terran_6b_cg8_supply255_creptdepot_homeland 'Terran 'Zerg 685.0))]
    [(multiprong_35pct_peel_offscreen_unroot_vc_grad_nuke_workerrush)
     (list (list scenario-id 'zerg_workerrush_nuke_peel_lurker_carrier 'Zerg 'Protoss 235.0)
           (list scenario-id 'terran_offscreen_unroot_390_2560_2097 'Terran 'Zerg 105.0)
           (list scenario-id 'protoss_vc_followup_grad_and_4nexus_6fac 'Protoss 'Terran 252.0))]
    [(protoss_5base_pvt_storm_colossus_prism_and_safe_pylon)
     (list (list scenario-id 'protoss_5base_pvt_storm_colossus_prism_cohesion 'Protoss 'Terran 208.0)
           (list scenario-id 'protoss_turtle_standoff_tempest_and_74_70_safe_pylon 'Protoss 'Protoss 192.0))]
    [(zerg_213tumor_perf_broodlord_causticspray_flyer_upgs)
     (list (list scenario-id 'zerg_213tumor_perf_broodlord_causticspray_pbomb 'Zerg 'Protoss 192.0)
           (list scenario-id 'zerg_parallel_spire_flyer_upgs_and_antimuta_clamp 'Zerg 'Terran 205.0))]
    [(w41_nuke_320f_keepout_mode_exit_cancel_scan_and_fp2_smart)
     (list (list scenario-id 'terran_nuke_320f_keepout_tank_unsiege_scan_and_fp2_halted_smart 'Terran 'Terran 68.0)
           (list scenario-id 'protoss_nuke_warp_prism_phasing_1530_mode_exit_and_keepout 'Protoss 'Terran 48.0))]
    [(w41_zvt_hive_t3_ultralisk_viper_abduct_and_cg9_observer)
     (list (list scenario-id 'zvt_hive_ultralisk_150g_unlock_greaterspire_and_viper_tank_abduct 'Zerg 'Terran 172.0)
           (list scenario-id 'protoss_cg9_offscreen_observer_detector_bind_and_14t_escort 'Protoss 'Terran 96.0))]
    [(w42_cliff_geyser_stall_break_raven_vanguard_and_viking_15_5t_standoff)
     (list (list scenario-id 'terran_cliff_geyser_lair_scan_blind_tank_unsiege_and_cc_land_blacklist 'Terran 'Zerg 112.0)
           (list scenario-id 'terran_viking_15_5t_cannon_tempest_standoff_and_raven_vanguard_cast 'Terran 'Protoss 104.0))]
    [(w42_worker_rush_2miner_zergling_safe_rear_depot_and_oracle_ht_energy)
     (list (list scenario-id 'zerg_15probe_workerrush_2miner_50m_zergling_and_plateau_leash 'Zerg 'Protoss 74.0)
           (list scenario-id 'terran_safe_rear_depot_under_ramp_marauder_fire 'Terran 'Terran 56.0)
           (list scenario-id 'protoss_oracle_50e_raid_ht_rear_pylon_no_psiblast_and_1x_cybercore 'Protoss 'Terran 134.0))]
    [(w43_fp4_relocated_cc_post_coalesce_guard_and_tank_melee_ff_18t_leapfrog)
     (list (list scenario-id 'terran_fp4_reloc_cc_25t_fog_pad_and_post_coalesce_fp4b 'Terran 'Terran 72.0)
           (list scenario-id 'terran_tank_045_splash_redirect_melee_unsiege_and_18t_commit_leapfrog 'Terran 'Protoss 108.0))]
    [(w43_viper_75e_hold_corruptor_bl_staging_owm_lair_unlatch_and_endgame_sweep)
     (list (list scenario-id 'zerg_viper_infestor_75e_hold_and_corruptor_broodlord_staging 'Zerg 'Protoss 68.0)
           (list scenario-id 'protoss_owm_6m_zerg_nat_roach_hydra_lair_unlatch 'Protoss 'Zerg 325.0)
           (list scenario-id 'terran_zero_army_endgame_2688f_cleared_pad_expiry_and_convoy_bypass 'Terran 'Zerg 56.0))]
    [(w44_cheese_fog_commit_addon_lift_guard_and_cg9_caster_no_amove)
     (list (list scenario-id 'zc_fog_roach_ravager_commit_and_cg9_viper_infestor_no_amove 'Zerg 'Protoss 308.0)
           (list scenario-id 'pc_vs_random_safe_cheese_and_cg9_ht_no_amove 'Protoss 'Unknown 72.0)
           (list scenario-id 'tc_proxy_2rax_reaper_abort_sync_and_addon_lift_pad_dedup 'Terran 'Terran 66.0))]
    [(w44_cliff_air_convoy_splash_headroom_camera_coframe_and_guardian_shield)
     (list (list scenario-id 'zerg_cliff_broodlord_viper_convoy_pylon_leash_and_splash_headroom 'Zerg 'Protoss 62.0)
           (list scenario-id 'protoss_24x18_caster_coframe_preimpact_gs_and_2immortal_reinforce 'Protoss 'Terran 62.0))]
    [(w45_pro_cg_egg_hotkey_urgent_retreat_and_prepool_kite_hp_norm)
     (list (list scenario-id 'zerg_w45_prepool_10pct_kite_egg_hotkey_cg6_cg7_cg9_and_181 'Zerg 'Protoss 66.0)
           (list scenario-id 'terran_w45_offscreen_siege_388_mine_2095_and_urgent_retreat 'Terran 'Zerg 54.0)
           (list scenario-id 'protoss_w45_offscreen_cg6_sentry_gs76 'Protoss 'Terran 42.0))]
    [(w45_anti_tie_convoy_median_owm_causal_pad_bc_tl_swap_and_pro_spells)
     (list (list scenario-id 'terran_w45_convoy_median_owm_bc_tl_swap_snipe_and_supply_cycle 'Terran 'Zerg 78.0)
           (list scenario-id 'zerg_w45_halluc_phoenix_no_stargate_and_ravager_bile_volleys 'Zerg 'Protoss 52.0)
           (list scenario-id 'protoss_w45_6plus_2wing_6_5t_precontact_concave 'Protoss 'Terran 44.0))]
    [(w46_pass0d_recon_disjoint_zerg_speed_convoy_rally211_and_prepool_0miner_kite)
     (list (list scenario-id 'zerg_w46_prepool_0miner_open_kite_pass0d_recon_disjoint_convoy_and_rally211 'Zerg 'Protoss 64.0))]
    [(w46_anti_tempest_bl_unlock_turret_escrow_zero_gas_bile_and_1oc_float)
     (list (list scenario-id 'terran_w46_proxy_sg_mobile_aa_tank_403f_dwell_and_1oc_float 'Terran 'Protoss 620.0)
           (list scenario-id 'protoss_w46_anti_tempest_voidray_over_carrier_and_oracle_stasis_cap 'Protoss 'Protoss 56.0)
           (list scenario-id 'zerg_w46_phoenix_8_5t_zero_gas_bl_unlock_overseer_ttl_and_bile_lings 'Zerg 'Protoss 66.0))]
    [(w47_prepool_cyclic_kite_raid_evac_and_iso2_muster_hold)
     (list (list scenario-id 'zerg_w47_prepool_cyclic_kite_and_own_base_no_retreat 'Zerg 'Protoss 54.0)
           (list scenario-id 'terran_w47_pf_oracle_raid_evac_and_resume 'Terran 'Protoss 48.0)
           (list scenario-id 'protoss_w47_iso2_muster_hold_rear_anchor 'Protoss 'Zerg 38.0))]
    [(w47_terran_addon_deadlock_viking_cap_outer_aa_and_protoss_comp_spine)
     (list (list scenario-id 'terran_w47_outer_aa_addon_deadlock_and_viking_cap 'Terran 'Protoss 360.0)
           (list scenario-id 'protoss_w47_pvp_sentry_cap_oracle_prune 'Protoss 'Protoss 44.0)
           (list scenario-id 'protoss_w47_pvz_roach_hydra_charge_splash 'Protoss 'Zerg 360.0)
           (list scenario-id 'zerg_w47_12pool_cheese_commit_zero_home_spine 'Zerg 'Protoss 130.0))]
    [(w48_vc_cheese_commit_launch_no_early_fallback_and_ring_recon)
     (list (list scenario-id 'protoss_w48_vc_proxy_stargate_and_ring_recon 'Protoss 'Terran 248.0)
           (list scenario-id 'zerg_w48_12pool_commit_launch_and_ring_recon 'Zerg 'Protoss 248.0)
           (list scenario-id 'terran_w48_post_fallback_factory_expand_and_ring_recon 'Terran 'Zerg 256.0))]
    [(w48_anti_bc_stargate_focus_tvt_vikings_zvp_harass_and_tank_cannon_guard)
     (list (list scenario-id 'zerg_w48_zvp_air_harass_no_panic_and_cannon_wall_guard 'Zerg 'Protoss 526.0)
           (list scenario-id 'terran_w48_tvt_viking_parity_and_3rd_cc 'Terran 'Terran 395.0)
           (list scenario-id 'terran_w48_heavy_roach_hydra_multi_factory 'Terran 'Zerg 365.0)
           (list scenario-id 'protoss_w48_anti_bc_stargate_focus_tank_guard_and_ht_preserve 'Protoss 'Terran 108.0))]
    [(w49_worker_rush_cap_pf_discipline_and_endgame_sweep_progress)
     (list (list scenario-id 'zerg_w49_early_12probe_rush_still_triggers 'Zerg 'Protoss 80.0)
           (list scenario-id 'zerg_w49_proxy_pf_no_wr_and_anti_pf_discipline 'Zerg 'Terran 430.0)
           (list scenario-id 'terran_w49_winning_endgame_sweep_progress 'Terran 'Terran 114.0))]
    [(w49_midgame_tech_floor_tvz_3rdcc_ghost_cap_runby_and_rally_muster)
     (list (list scenario-id 'protoss_w49_midgame_tech_floor_and_pvp_robobay 'Protoss 'Protoss 492.0)
           (list scenario-id 'zerg_w49_midgame_zero_blind_spores_tech_cap_and_runby_muster 'Zerg 'Terran 504.0)
           (list scenario-id 'terran_w49_tvz_3rd_cc_unbreached 'Terran 'Zerg 424.0)
           (list scenario-id 'terran_w49_ghost_no_sav_deadlock 'Terran 'Zerg 395.0))]
    [(w50_unclamped_worker_sat_mule_first_stacked_inject_and_terran_ring_recon)
     (list (list scenario-id 'terran_w50_unclamped_sat_mule_first_and_ring_recon 'Terran 'Terran 360.0)
           (list scenario-id 'zerg_w50_unpressured_drones_and_stacked_inject_priority 'Zerg 'Protoss 336.0)
           (list scenario-id 'protoss_w50_unclamped_3b_7m_worker_sat 'Protoss 'Protoss 456.0))]
    [(w50_tvt_presiege_early_wipe_retreat_deathball_hold_rax_scale_and_zero_sav_archon)
     (list (list scenario-id 'terran_w50_tvt_presiege_16_5t_dwell_and_no_churn 'Terran 'Terran 210.0)
           (list scenario-id 'terran_w50_4b_rax_scale_sp2_cap_medivac_ratio_and_viking_no_lock 'Terran 'Protoss 446.0)
           (list scenario-id 'zerg_w50_early_wipe_6s_disengage_and_deathball_hold 'Zerg 'Protoss 68.0)
           (list scenario-id 'protoss_w50_pvp_robo_before_ht_and_zero_live_sav_archon 'Protoss 'Protoss 370.0))]
    [(w51_universal_weapons_first_upgrades_vc_bailout_gas_freeze_and_ghost_cap)
     (list (list scenario-id 'protoss_w51_upg_430_weapons_first_gas_freeze_and_battery_cap 'Protoss 'Protoss 344.0)
           (list scenario-id 'protoss_w51_vc_proxy_robo_immortal_bailout 'Protoss 'Protoss 272.0)
           (list scenario-id 'zerg_w51_upg_430_weapons_first_and_vc_bailout 'Zerg 'Terran 330.0)
           (list scenario-id 'terran_w51_upg_430_weapons_first_and_zero_sav_ghost 'Terran 'Protoss 340.0))]
    [(w51_mixed_anti_pf_tank_sentry_gs_ht_storm_robo_waste_and_biotank_sync)
     (list (list scenario-id 'zerg_w51_mixed_anti_pf_tank_guard_and_bane_decay 'Zerg 'Terran 76.0)
           (list scenario-id 'protoss_w51_sentry_gs_ht_storm_and_robo_waste_cap 'Protoss 'Terran 76.0)
           (list scenario-id 'terran_w51_biotank_push_sync_tether 'Terran 'Protoss 56.0))]
    [else (error 'scenario-subrun-specs "Unknown scenario: ~a" scenario-id)]))

(define (hget h k [def 0])
  (cond
    [(not (hash? h)) def]
    [(hash-has-key? h k) (hash-ref h k)]
    [(and (symbol? k) (hash-has-key? h (symbol->string k)))
     (hash-ref h (symbol->string k))]
    [(and (string? k) (hash-has-key? h (string->symbol k)))
     (hash-ref h (string->symbol k))]
    [else def]))

(define (evaluate-scenario-checks scenario-id subruns)
  (define checks '())
  (define (chk! name ok? detail)
    (set! checks (cons (hasheq 'check (symbol->string name)
                               'passed (and ok? #t)
                               'detail detail)
                       checks)))

  ;; Universal fair-play wire check across subruns
  (for ([sr (in-list subruns)])
    (define fp (hget sr 'fairplay (hasheq)))
    (define sname (hget sr 'subrun_id "subrun"))
    (chk! (string->symbol (format "~a_wire_fairplay" sname))
          (hget fp 'strict_wire_pass #f)
          (format "missing_cg=~a offscreen_28x22=~a fix4f=~a apm60=~a spm60=~a"
                  (hget fp 'offscreen_missing_ctrl_cg 0)
                  (hget fp 'offscreen_28x22_violations 0)
                  (hget fp 'fixation_4f_violations 0)
                  (hget fp 'peak_60s_apm 0.0)
                  (hget fp 'peak_60s_spm 0.0))))

  (case scenario-id
    [(zvt_210_marine_33_bane_lurker)
     (define sr (first subruns))
     (define rb (hget sr 'ready_buildings (hasheq)))
     (define banes (hget sr 'banelings_morphed 0))
     (define upg22? (hget sr 'upg_22_by_11m #f))
     (define hive? (> (hget rb 'hive 0) 0))
     (define cpq (hget sr 'creep_child_per_queen 0.0))
     (define pk-float (hget sr 'peak_unspent_min_sub185 0))
     (chk! 'banelings_morphed_ge_12 (>= banes 12) (format "banelings_morphed=~a" banes))
     (chk! 'plus_2_2_by_11m upg22? (format "upg_22_by_11m=~a upgs=~a" upg22? (hget sr 'researched_upgrades '())))
     (chk! 'hive_unlocked hive? (format "ready_hive=~a" (hget rb 'hive 0)))
     (chk! 'creep_child_per_queen_ge_1_4 (>= cpq 1.4)
           (format "creep_child_per_queen=~a (child=~a root=~a)"
                   cpq (hget sr 'child_tumors_spread 0) (hget sr 'queen_tumors_spawned 0)))
     (chk! 'unspent_float_lt_1200_sub185 (< pk-float 1200)
           (format "peak_unspent_min_sub185=~a mean=~a" pk-float (hget sr 'mean_unspent_min_sub185 0.0)))]

    [(pvp_26_tempest_and_offscreen_robo)
     (define sr (first subruns))
     (define prod (hget sr 'produced_units (hasheq)))
     (define upgs (hget sr 'researched_upgrades '()))
     (define robo-sg-units
       (+ (hget prod 'void-ray 0) (hget prod 'tempest 0)
          (hget prod 'phoenix 0) (hget prod 'oracle 0) (hget prod 'carrier 0)
          (hget prod 'immortal 0) (hget prod 'colossus 0) (hget prod 'disruptor 0)
          (hget prod 'warp-prism 0) (hget prod 'observer 0)))
     (define has-w2?
       (or (member "protoss-ground-weapons-2" upgs)
           (member "protoss-air-weapons-2" upgs)))
     (define out-st (hget sr 'outer_static_gt_44t 0))
     (define rb (hget sr 'ready_buildings (hasheq)))
     (define off-cnt (hget sr 'offscreen_completed_robo_sg 0))
     (define cg57-b (hget sr 'wire_cg5_bound_robo_sg 0))
     (define ctrl-b (hget sr 'ctrl_cg_bound_robo_sg 0))
     (define ready-robo-sg (+ (hget rb 'robotics-facility 0) (hget rb 'stargate 0)))
     (chk! 'offscreen_robo_stargate_bound_cg5
           (if (> off-cnt 0) (>= cg57-b off-cnt) (> ready-robo-sg 0))
           (format "offscreen_completed=~a cg57_bound=~a ctrl_cg_bound=~a ready_robo_sg=~a"
                   off-cnt cg57-b ctrl-b ready-robo-sg))
     (chk! 'robo_stargate_units_ge_4 (>= robo-sg-units 4)
           (format "robo_stargate_units=~a (vr=~a temp=~a imm=~a)"
                   robo-sg-units (hget prod 'void-ray 0) (hget prod 'tempest 0) (hget prod 'immortal 0)))
     (chk! 'plus_2_weapons has-w2? (format "upgs=~a" upgs))
     (chk! 'outer_static_gt_44t_ge_2 (>= out-st 2) (format "outer_static_gt_44t=~a" out-st))]

    [(tvt_8base_siege_tank_line)
     (define sr (first subruns))
     (define rb (hget sr 'ready_buildings (hasheq)))
     (define prod (hget sr 'produced_units (hasheq)))
     (define fac-tot (+ (hget rb 'barracks 0) (hget rb 'factory 0) (hget rb 'starport 0)))
     (define mar (hget prod 'marauder 0))
     (define libs (hget prod 'liberator 0))
     (define viks (+ (hget prod 'viking-fighter 0) (hget prod 'viking 0)))
     (define tanks (hget prod 'siege-tank 0))
     (define df-ratio (hget sr 'drip_feed_deaths_ratio 0.0))
     (chk! 'prod_facilities_ge_10 (>= fac-tot 10)
           (format "rax+fac+sp=~a (rax=~a fac=~a sp=~a)"
                   fac-tot (hget rb 'barracks 0) (hget rb 'factory 0) (hget rb 'starport 0)))
     (chk! 'marauders_ge_8 (>= mar 8) (format "marauders=~a" mar))
     (chk! 'combined_arms_lib_vik_tank (and (>= libs 1) (>= viks 1) (>= tanks 2))
           (format "lib=~a vik=~a tank=~a" libs viks tanks))
     (chk! 'drip_feed_deaths_ratio_lt_0_35 (< df-ratio 0.35)
           (format "drip_ratio=~a (~a/~a)"
                   df-ratio (hget sr 'drip_feed_deaths 0) (hget sr 'total_combat_deaths 0)))]

    [(pvt_proxy_concussive_marauder)
     (define sr-p (first subruns))
     (define sr-t (second subruns))
     (define prod-p (hget sr-p 'produced_units (hasheq)))
     (define rb-p (hget sr-p 'ready_buildings (hasheq)))
     (define rb-t (hget sr-t 'ready_buildings (hasheq)))
     (define st+imm (+ (hget prod-p 'stalker 0) (hget prod-p 'immortal 0)))
     (define zlts (hget prod-p 'zealot 0))
     (define batts (hget rb-p 'shield-battery 0))
     (define pk-rep (hget sr-t 'peak_bunker_repair_scvs 0))
     (define pro-rep (hget sr-t 'proactive_bunker_repair_scvs 0))
     (chk! 'protoss_stalker_immortal_and_battery
           (and (>= st+imm 4) (>= st+imm zlts) (>= batts 1))
           (format "stalker+immortal=~a zealot=~a battery=~a" st+imm zlts batts))
     (chk! 'protoss_holds_base
           (and (hget sr-p 'main_th_alive #f) (>= (hget sr-p 'workers_at_6m00 0) 16))
           (format "main_alive=~a workers@6m=~a" (hget sr-p 'main_th_alive #f) (hget sr-p 'workers_at_6m00 0)))
     (chk! 'terran_proactive_bunker_repair_ge_4_scvs
           (and (>= pk-rep 4) (>= pro-rep 4))
           (format "peak_repair_scvs=~a proactive_repair_scvs=~a bunkers=~a"
                   pk-rep pro-rep (hget rb-t 'bunker 0)))
     (chk! 'terran_holds_base
           (and (hget sr-t 'main_th_alive #f) (>= (hget sr-t 'workers_at_6m00 0) 16))
           (format "main_alive=~a workers@6m=~a" (hget sr-t 'main_th_alive #f) (hget sr-t 'workers_at_6m00 0)))]

    [(zvp_early_voidray_to_tempest)
     (define sr (first subruns))
     (define rb (hget sr 'ready_buildings (hasheq)))
     (define prod (hget sr 'produced_units (hasheq)))
     (define q645 (hget sr 'queens_by_6m45 0))
     (define sp645 (hget sr 'spores_by_6m45 0))
     (define spire? (> (+ (hget rb 'spire 0) (hget rb 'greater-spire 0)) 0))
     (define corr (hget prod 'corruptor 0))
     (chk! 'queens_ge_6_by_6m45 (>= q645 6) (format "queens@6:45=~a" q645))
     (chk! 'spore_crawler_by_6m45 (>= sp645 1) (format "spores@6:45=~a" sp645))
     (chk! 'spire_unlocked spire? (format "spire=~a greater_spire=~a" (hget rb 'spire 0) (hget rb 'greater-spire 0)))
     (chk! 'corruptors_ge_8 (>= corr 8)
           (format "corruptors=~a hydralisks=~a" corr (hget prod 'hydralisk 0)))]

    [(all_mass_reaper_cliff_harass)
     (define sr-t (first subruns))
     (define sr-p (second subruns))
     (define sr-z (third subruns))
     (define min-rush
       (min (hget sr-t 'owm_rush_peak 0.0)
            (hget sr-p 'owm_rush_peak 0.0)
            (hget sr-z 'owm_rush_peak 0.0)))
     (define prod-t (hget sr-t 'produced_units (hasheq)))
     (define hm-t (+ (hget prod-t 'hellion 0) (hget prod-t 'marauder 0)))
     (define ftl-blk (hget sr-t 'factory_techlab_hellion_blocks 0))
     (define p-w730 (hget sr-p 'workers_at_7m30 0))
     (define p-wtgt (hget sr-p 'worker_target_at_7m30 0))
     (define p-frz (hget sr-p 'w16_freeze_frames_post4m 0))
     (define z-w730 (hget sr-z 'workers_at_7m30 0))
     (define z-chase (hget sr-z 'cliff_chase_ling_deaths 0))
     (chk! 'owm_rush_ge_0_78 (>= min-rush 0.78)
           (format "rush_peaks=(T:~a P:~a Z:~a)"
                   (hget sr-t 'owm_rush_peak 0.0)
                   (hget sr-p 'owm_rush_peak 0.0)
                   (hget sr-z 'owm_rush_peak 0.0)))
     (chk! 'terran_hellion_marauder_zero_ftl_block
           (and (>= hm-t 4) (= ftl-blk 0))
           (format "hellion=~a marauder=~a ftl_blocks=~a"
                   (hget prod-t 'hellion 0) (hget prod-t 'marauder 0) ftl-blk))
     (chk! 'protoss_holds_probes_w_target_ge_36
           (and (>= p-w730 28) (>= p-wtgt 36) (= p-frz 0))
           (format "probes@7:30=~a W*@7:30=~a w16_freeze_steps=~a" p-w730 p-wtgt p-frz))
     (chk! 'zerg_holds_minerals_no_cliff_ling_feed
           (and (>= z-w730 28) (<= z-chase 12))
           (format "drones@7:30=~a cliff_chase_ling_deaths=~a" z-w730 z-chase))]

    [(all_scout_peel_and_poke_harvest_parity)
     (define sr-t (first subruns))
     (define sr-p (second subruns))
     (define sr-z (third subruns))
     (define max-peel
       (max (hget sr-t 'peak_lone_scout_peeled_workers 0)
            (hget sr-p 'peak_lone_scout_peeled_workers 0)
            (hget sr-z 'peak_lone_scout_peeled_workers 0)))
     (define tot-clumps
       (+ (hget sr-t 'clump_6plus_patch_evac_cmds 0)
          (hget sr-p 'clump_6plus_patch_evac_cmds 0)
          (hget sr-z 'clump_6plus_patch_evac_cmds 0)))
     (define min-gstar
       (min (hget sr-t 'min_gstar_7to9m 0)
            (hget sr-p 'min_gstar_7to9m 0)
            (hget sr-z 'min_gstar_7to9m 0)))
     (define min-gsamp
       (min (hget sr-t 'gstar_poke_samples 0)
            (hget sr-p 'gstar_poke_samples 0)
            (hget sr-z 'gstar_poke_samples 0)))
     (define min-bases
       (min (hget sr-t 'peak_ready_bases_7to9m 0)
            (hget sr-p 'peak_ready_bases_7to9m 0)
            (hget sr-z 'peak_ready_bases_7to9m 0)))
     (define min-wstar3b
       (min (hget sr-t 'min_wstar_3b_7to9m 0)
            (hget sr-p 'min_wstar_3b_7to9m 0)
            (hget sr-z 'min_wstar_3b_7to9m 0)))
     (chk! 'lone_passive_scout_peels_le_1_worker (<= max-peel 1)
           (format "peak_peeled=(T:~a P:~a Z:~a)"
                   (hget sr-t 'peak_lone_scout_peeled_workers 0)
                   (hget sr-p 'peak_lone_scout_peeled_workers 0)
                   (hget sr-z 'peak_lone_scout_peeled_workers 0)))
     (chk! 'zero_6plus_single_patch_evac_clumps (= tot-clumps 0)
           (format "clump_6plus_evac_cmds=~a" tot-clumps))
     (chk! 'g_star_gt_0_retained_under_poke (and (> min-gsamp 0) (> min-gstar 0))
           (format "min_gstar=(T:~a P:~a Z:~a)"
                   (hget sr-t 'min_gstar_7to9m 0)
                   (hget sr-p 'min_gstar_7to9m 0)
                   (hget sr-z 'min_gstar_7to9m 0)))
     (chk! 'w_star_ge_38_maintained_on_3_bases (and (>= min-bases 3) (>= min-wstar3b 38))
           (format "bases=(T:~a P:~a Z:~a) min_W*=(T:~a P:~a Z:~a)"
                   (hget sr-t 'peak_ready_bases_7to9m 0)
                   (hget sr-p 'peak_ready_bases_7to9m 0)
                   (hget sr-z 'peak_ready_bases_7to9m 0)
                   (hget sr-t 'min_wstar_3b_7to9m 0)
                   (hget sr-p 'min_wstar_3b_7to9m 0)
                   (hget sr-z 'min_wstar_3b_7to9m 0)))]

    [(zvz_roach_safe_pocket_and_weapons_on)
     (define sr-zvz (first subruns))
     (define sr-zvt (second subruns))
     (define prod-zvz (hget sr-zvz 'produced_units (hasheq)))
     (define rw-cnt (hget sr-zvz 'roach_warrens_built 0))
     (define rw-safe? (hget sr-zvz 'roach_warren_safe_behind_main #f))
     (define corpse-reb
       (+ (hget sr-zvz 'bldg_corpse_rebuilds 0)
          (hget sr-zvt 'bldg_corpse_rebuilds 0)))
     (define roaches (hget prod-zvz 'roach 0))
     (define atk-cmds
       (+ (hget sr-zvz 'engaged_attack_cmds 0)
          (hget sr-zvt 'engaged_attack_cmds 0)))
     (define dive-wipes
       (+ (hget sr-zvz 'weapons_off_dive_deaths 0)
          (hget sr-zvt 'weapons_off_dive_deaths 0)))
     (define reinf-cg1
       (+ (hget sr-zvz 'reinforce_swept_into_cg1 0)
          (hget sr-zvt 'reinforce_swept_into_cg1 0)))
     (chk! 'roach_warren_safe_behind_main_zero_corpse_rebuild
           (and (= rw-cnt 1) rw-safe? (= corpse-reb 0))
           (format "roach_warrens_built=~a safe_behind_main=~a corpse_rebuilds=~a"
                   rw-cnt rw-safe? corpse-reb))
     (chk! 'zvz_roaches_produced_ge_12 (>= roaches 12)
           (format "roaches_produced=~a" roaches))
     (chk! 'engaged_squad_fires_weapons_zero_dive_wipe
           (and (> atk-cmds 0) (= (hget sr-zvt 'engaged_attack_cmds 0) (max 1 (hget sr-zvt 'engaged_attack_cmds 0))) (= dive-wipes 0))
           (format "engaged_attack_cmds=(zvz:~a zvt:~a) weapons_off_dive_deaths=~a"
                   (hget sr-zvz 'engaged_attack_cmds 0)
                   (hget sr-zvt 'engaged_attack_cmds 0)
                   dive-wipes))
     (chk! 'reinforce_staging_never_swept_into_cg1 (= reinf-cg1 0)
           (format "reinforce_swept_into_cg1=~a" reinf-cg1))]

    [(pvp_robo_headroom_gs_nova_and_recall)
     (define sr (first subruns))
     (define prod (hget sr 'produced_units (hasheq)))
     (define imms (hget prod 'immortal 0))
     (define gt450-ord (hget sr 'robo_gt450g_immortal_orders 0))
     (define bs-viol (hget sr 'pvp_unscouted_bstar_gt2_violations 0))
     (define gs-cnt (hget sr 'guardian_shield_casts 0))
     (define h-viol (hget sr 'halluc_before_gs_violations 0))
     (define n-cast (hget sr 'purification_novas_cast 0))
     (define n-fwd (hget sr 'nova_forward_steers 0))
     (define n-mrg (hget sr 'nova_merged_with_army_cmds 0))
     (define n-bck (hget sr 'nova_backward_pulls 0))
     (define r-exec (hget sr 'nexus_recalls_executed 0))
     (define r-cg4 (hget sr 'nexus_recalls_cg4_bound 0))
     (define r-sav (hget sr 'units_recalled_saved 0))
     (chk! 'robo_headroom_gt450g_immortals_ge_2_and_bstar_le_2
           (and (>= imms 2) (>= gt450-ord 1) (= bs-viol 0))
           (format "immortals=~a robo_gt450g_orders=~a bstar_gt2_viol=~a" imms gt450-ord bs-viol))
     (chk! 'sentry_guardian_shield_before_hallucination
           (and (>= gs-cnt 1) (= h-viol 0))
           (format "guardian_shield_casts=~a halluc_before_gs_viol=~a" gs-cnt h-viol))
     (chk! 'disruptor_nova_ball_forward_zero_army_merge
           (and (>= n-cast 1) (>= n-fwd 1) (= n-mrg 0) (= n-bck 0))
           (format "novas_cast=~a fwd_steers=~a merged_cmds=~a backward_pulls=~a" n-cast n-fwd n-mrg n-bck))
     (chk! 'expeditionary_wipe_saved_by_cg4_nexus_mass_recall
           (and (>= r-exec 1) (>= r-cg4 1) (>= r-sav 4))
           (format "recalls=~a cg4_bound=~a units_saved=~a" r-exec r-cg4 r-sav))]

    [(proxy_4gate_adept_cancel_uproot_and_rocks)
     (define sr-p (first subruns))
     (define sr-z (second subruns))
     (define p-gates (hget sr-p 'proxy_gateways_built 0))
     (define m-gates (hget sr-p 'main_gateways_built 0))
     (define sh-cast (hget sr-p 'adept_shades_cast 0))
     (define sh-canc (hget sr-p 'adept_shades_cancelled 0))
     (define sh-cg (hget sr-p 'adept_offscreen_cg_cancels 0))
     (define sh-tp (hget sr-p 'adept_shades_teleported 0))
     (define c-up (hget sr-z 'crawlers_uprooted 0))
     (define c-mv (hget sr-z 'crawler_transit_moves 0))
     (define c-rt (hget sr-z 'crawlers_rooted_forward 0))
     (define rk-b (hget sr-z 'rock_clear_batches 0))
     (define rk-min (hget sr-z 'min_rock_clear_batch_tags 0))
     (define rk-d (hget sr-z 'rocks_destroyed 0))
     (define wt-cg9? (hget sr-z 'watchtower_cg9_bound #f))
     (define wt-cap? (hget sr-z 'watchtower_captured #f))
     (chk! 'proxy_4gate_waits_for_proxy_pylon_zero_main_gateways
           (and (>= p-gates 3) (= m-gates 0))
           (format "proxy_gateways=~a main_gateways=~a" p-gates m-gates))
     (chk! 'adept_phase_shift_terminal_cancel_via_cg_hotkey
           (and (>= sh-cast 1) (>= sh-canc 1) (>= sh-cg 1) (= sh-tp 0))
           (format "shades_cast=~a cancelled=~a cg_offscreen_cancels=~a teleported=~a"
                   sh-cast sh-canc sh-cg sh-tp))
     (chk! 'zerg_surplus_spine_uproot_move_forward_root
           (and (>= c-up 1) (>= c-mv 1) (>= c-rt 1))
           (format "uprooted=~a transit_moves=~a rooted_forward=~a" c-up c-mv c-rt))
     (chk! 'idle_staging_ge4_rock_clear_and_cg9_watchtower_hold
           (and (>= rk-b 1) (>= rk-min 4) (>= rk-d 1) wt-cg9? wt-cap?)
           (format "rock_batches=~a min_tags=~a destroyed=~a wt_cg9=~a wt_captured=~a"
                   rk-b rk-min rk-d wt-cg9? wt-cap?))]

    [(zvt_200cap_antilift_and_creep_retry)
     (define sr (first subruns))
     (define init-sup (hget sr 'antilift_initial_supply 0))
     (define cr-morphs (hget sr 'antilift_crawler_drone_morphs 0))
     (define fl-born (hget sr 'antilift_flyer_hunters_born 0))
     (define ff-dead? (hget sr 'corner_factory_flying_destroyed #f))
     (define t-unbricked? (hget sr 'rejected_tumor_not_bricked #f))
     (define t-retries (hget sr 'rejected_tumor_clean_retries 0))
     (define t-dt (hget sr 'rejected_tumor_retry_dt 0))
     (define ov-samp (hget sr 'overseer_clamp_samples 0))
     (define ov-viol (hget sr 'overseer_clamp_violations 0))
     (chk! 'zerg_200cap_morphs_crawlers_births_ge2_flyers_and_kills_corner_factory
           (and (= init-sup 200) (>= cr-morphs 2) (>= fl-born 2) ff-dead?)
           (format "init_sup=~a crawler_morphs=~a flyers_born=~a corner_ff_destroyed=~a"
                   init-sup cr-morphs fl-born ff-dead?))
     (chk! 'rejected_creep_tumor_1733_not_bricked_and_retries_after_48f
           (and t-unbricked? (>= t-retries 1) (>= t-dt 48))
           (format "not_bricked=~a clean_retries=~a retry_dt=~af" t-unbricked? t-retries t-dt))
     (chk! 'overseer_clamped_behind_front_ally_near_mines_and_vikings
           (and (>= ov-samp 1) (= ov-viol 0))
           (format "overseer_clamp_samples=~a forward_violations=~a" ov-samp ov-viol))]

    [(tvt_deepfog_upgs_reland_and_protoss_perf)
     (define sr-t (first subruns))
     (define sr-p (second subruns))
     (define eb8000 (hget sr-t 'owm_deepfog_peak_eb_ge8000 0))
     (define upg-ticks (hget sr-t 'tvt_defend_rush_2b_upg_ticks 0))
     (define reland-ok? (hget sr-t 'reland_resolved_and_landed #f))
     (define pool-ok? (hget sr-p 'pvz_peaceful_pool_cleared_early #f))
     (define p-ms (hget sr-p 'protoss_8base_mean_step_ms 999.0))
     (define p-n (hget sr-p 'protoss_8base_step_samples 0))
     (define p-913 (hget sr-p 'warp_prism_913_unloads 0))
     (define p-3669 (hget sr-p 'generic_3669_unloads 0))
     (chk! 'tvt_deepfog_1b2g_lifts_eb_ge_2_at_f8000
           (>= eb8000 2)
           (format "peak_eb_ge8000=~a" eb8000))
     (chk! 'tvt_2base_48w_defend_rush_researches_armory_ebay_and_relands_rax
           (and (>= upg-ticks 1) reland-ok?)
           (format "defend_rush_2b_upg_ticks=~a reland_resolved_and_landed=~a" upg-ticks reland-ok?))
     (chk! 'protoss_8base_step_lt_12ms_prism_913_and_peaceful_pool_clear
           (and pool-ok? (>= p-n 4) (< p-ms 12.0) (>= p-913 1) (= p-3669 0))
           (format "peaceful_pool_clear=~a mean_step_ms=~a (n=~a) prism_913=~a generic_3669=~a"
                   pool-ok? p-ms p-n p-913 p-3669))]

    [(zvp_v1parity_3hatch_lurker_burrow_and_fp8_watchtower)
     (define sr (first subruns))
     (define fp (hget sr 'fairplay (hasheq)))
     (define upgs (hget sr 'researched_upgrades '()))
     (define f-br (hget sr 'zvp_false_anti_early_rush_branches 0))
     (define h4 (hget sr 'hatcheries_at_4m00 0))
     (define d4 (hget sr 'drones_at_4m00 0))
     (define lk-upg? (or (hget sr 'lurker_upg_started #f)
                         (member "seismic-spines" upgs)
                         (member "adaptive-talons" upgs)))
     (define bn-vs-arm (hget sr 'banes_morphed_vs_stalker_immortal 0))
     (define lk-bur (hget sr 'offscreen_cg_lurker_burrows 0))
     (define vc-cnt (hget sr 'viper_consumes_cast 0))
     (define wt-cg9? (hget sr 'watchtower_cg9_bound #f))
     (define wt-cap? (hget sr 'watchtower_captured #f))
     (define wt-rep (hget sr 'watchtower_post_arrival_move16_repeats 0))
     (define pct1u (hget fp 'single_unit_combat_pct 0.0))
     (chk! 'zvp_no_false_2m10_rush_branch_3hatch_ge30_drones_at_4m00
           (and (= f-br 0) (>= h4 3) (>= d4 30))
           (format "false_anti_rush=~a hatch@4:00=~a drones@4:00=~a" f-br h4 d4))
     (chk! 'zerg_open_evo_unlocks_lurker_upgs_and_caps_banes_vs_stalker_immortal
           (and lk-upg? (<= bn-vs-arm 4))
           (format "lurker_upg=~a banes_vs_stalker_immortal=~a upgs=~a" lk-upg? bn-vs-arm upgs))
     (chk! 'offscreen_cg1_lurker_burrow_2108_and_low_energy_viper_consume_2073
           (and (>= lk-bur 1) (>= vc-cnt 1))
           (format "offscreen_cg_lurker_burrows=~a viper_consumes_cast=~a" lk-bur vc-cnt))
     (chk! 'watchtower_scout_latches_zero_move16_repeats_and_1u_le_10pct
           (and wt-cg9? wt-cap? (= wt-rep 0) (<= pct1u 10.0))
           (format "wt_cg9=~a wt_cap=~a post_arrival_repeats=~a 1u_pct=~a%" wt-cg9? wt-cap? wt-rep pct1u))]

    [(tvt_antibc_turret_matrix_and_pvt_observer_airshare)
     (define sr-bc (first subruns))
     (define sr-ob (second subruns))
     (define sr-pv (third subruns))
     (define tb-bc (hget sr-bc 'total_buildings (hasheq)))
     (define sp-cnt (hget tb-bc 'starport 0))
     (define mt-cnt (hget tb-bc 'missile-turret 0))
     (define rx-cnt (hget tb-bc 'barracks 0))
     (define rep-t (hget sr-bc 'turret_repair_scv_ticks 0))
     (define mat-c (hget sr-bc 'raven_matrix_3747_casts 0))
     (define th-off (hget sr-bc 'offscreen_thor_ap_2362_morphs 0))
     (define vk-mrg (hget sr-bc 'cooling_viking_merged_into_marine_atk 0))
     (define vk-kite (hget sr-bc 'viking_separated_kite_moves 0))
     (define ob-vw (hget sr-ob 'peak_observer_viking_weight 0.0))
     (define ob-vk (hget sr-ob 'vikings_ordered_under_observers 0))
     (define ob-sp (hget (hget sr-ob 'total_buildings (hasheq)) 'starport 0))
     (define rx-lf (hget sr-ob 'stranded_proxy_rax_lifted 0))
     (define pv-in? (hget sr-pv 'pvt_entered_anti_1base_proxy #f))
     (define pv-de? (hget sr-pv 'pvt_deescalated_to_macro #f))
     (define pv-nx (hget (hget sr-pv 'total_buildings (hasheq)) 'nexus 0))
     (define h2114 (hget sr-pv 'hallucination_oracle_2114_casts 0))
     (define h154 (hget sr-pv 'hallucination_phoenix_154_casts 0))
     (define c-sep (hget sr-pv 'max_stalker_immortal_march_sep 999.0))
     (define c-adv (hget sr-pv 'immortal_march_advance_tiles 0.0))
     (chk! 'tvt_antibc_lt42w_builds_turrets_2starports_zero_10rax_and_repairs_turret
           (and (>= sp-cnt 2) (>= mt-cnt 2) (<= rx-cnt 5) (>= rep-t 1))
           (format "starports=~a turrets=~a barracks=~a turret_repair_ticks=~a" sp-cnt mt-cnt rx-cnt rep-t))
     (chk! 'tvt_antibc_baseline_raven_matrix_3747_offscreen_thor_2362_and_viking_sep
           (and (>= mat-c 1) (>= th-off 1) (= vk-mrg 0) (>= vk-kite 1))
           (format "matrix_3747=~a offscreen_thor_2362=~a vk_merged_marine_atk=~a vk_kite_moves=~a"
                   mat-c th-off vk-mrg vk-kite))
     (chk! 'tvp_2_observers_zero_airshare_zero_viking_lock_and_proxy_rax_lift
           (and (= ob-vw 0.0) (= ob-vk 0) (<= ob-sp 1) (>= rx-lf 1))
           (format "peak_vk_weight=~a vikings_ordered=~a starports=~a stranded_rax_lifted=~a"
                   ob-vw ob-vk ob-sp rx-lf))
     (chk! 'pvt_deescalates_on_2nd_cc_convoy_le_9t_and_oracle_2114_recon
           (and pv-in? pv-de? (>= pv-nx 2) (>= h2114 1) (= h154 0) (<= c-sep 9.0) (>= c-adv 25.0))
           (format "entered_anti=~a deescalated=~a nexuses=~a h2114=~a h154=~a sep=~at adv=~at"
                   pv-in? pv-de? pv-nx h2114 h154 c-sep c-adv))]

    [(tvt_handoff_escape_leapfrog_and_tvp_ghost_emp_splashsafe)
     (define sr-tvt (first subruns))
     (define sr-tvp (second subruns))
     (define tb-t (hget sr-tvt 'total_buildings (hasheq)))
     (define pr-t (hget sr-tvt 'produced_units (hasheq)))
     (define ths-t (+ (hget tb-t 'command-center 0) (hget tb-t 'orbital-command 0) (hget tb-t 'planetary-fortress 0)))
     (define sp-t (hget tb-t 'starport 0))
     (define stl-t (hget tb-t 'starport-techlab 0))
     (define rv-t (hget pr-t 'raven 0))
     (define ref-t (hget tb-t 'refinery 0))
     (define rax-t (hget tb-t 'barracks 0))
     (define ho-ok? (hget sr-tvt 'tvt_handoff_unlatched #f))
     (define lf-ev (hget sr-tvt 'tank_leapfrog_unsiege_events 0))
     (define lf-fr (hget sr-tvt 'tank_leapfrog_max_unsiege_frac_at_20t 1.0))
     (define lf-rs (hget sr-tvt 'tank_leapfrog_resiege_ge13t 0))
     (define sc-rv (hget sr-tvt 'prepush_scan_399_with_raven 0))
     (define pf-out (hget sr-tvt 'outer_pf_1450_morphs 0))
     (define pf-in (hget sr-tvt 'inner_pf_1450_violations 0))
     (define tb-p (hget sr-tvp 'total_buildings (hasheq)))
     (define pr-p (hget sr-tvp 'produced_units (hasheq)))
     (define fp-ticks (hget sr-tvp 'tvp_false_anti_proxy_ticks 0))
     (define gh-wt (hget sr-tvp 'peak_tvp_ghost_weight 0.0))
     (define ga-cnt (hget tb-p 'ghost-academy 0))
     (define gh-cnt (hget pr-p 'ghost 0))
     (define emp-c (hget sr-tvp 'emp_round_1628_casts 0))
     (define tk-ff (hget sr-tvp 'tank_friendly_bio_focus_violations 0))
     (define tk-dp (hget sr-tvp 'tank_splashsafe_deep_focus_cmds 0))
     (define bio-kt (hget sr-tvp 'bio_kite_retreat_vs_chargelot_cmds 0))
     (chk! 'tvt_reactor_lock_escapes_handoff_unlocks_raven_3cc_4ref_4rax
           (and ho-ok? (>= sp-t 2) (>= stl-t 1) (>= rv-t 1) (>= ths-t 3) (>= ref-t 4) (>= rax-t 4))
           (format "handoff=~a sp=~a stl=~a raven=~a th=~a ref=~a rax=~a" ho-ok? sp-t stl-t rv-t ths-t ref-t rax-t))
     (chk! 'tvt_fractional_tank_leapfrog_prepush_scan_399_with_raven_and_outer_pf_1450
           (and (>= lf-ev 1) (< lf-fr 0.50) (>= lf-rs 1) (>= sc-rv 1) (>= pf-out 1) (= pf-in 0))
           (format "lf_ev=~a max_unsiege_frac=~a resiege_ge13t=~a scan399_with_raven=~a outer_pf=~a inner_pf_viol=~a"
                   lf-ev lf-fr lf-rs sc-rv pf-out pf-in))
     (chk! 'tvp_80s_natwall_fe_avoids_false_antiproxy_unlocks_ghost_ge014_and_casts_emp_1628
           (and (= fp-ticks 0) (>= gh-wt 0.14) (>= ga-cnt 1) (>= gh-cnt 1) (>= emp-c 1))
           (format "false_antiproxy=~a ghost_wt=~a ghost_acad=~a ghosts=~a emp_1628=~a"
                   fp-ticks gh-wt ga-cnt gh-cnt emp-c))
     (chk! 'tvp_zero_friendly_bio_tank_focus_and_bio_kites_retreats_vs_chargelots
           (and (= tk-ff 0) (>= tk-dp 1) (>= bio-kt 1))
           (format "friendly_bio_tank_viol=~a deep_safe_focus=~a bio_kite_retreat_cmds=~a" tk-ff tk-dp bio-kt))]

    [(zerg_6base_viper_broodlord_and_protoss_1base_choke_hold)
     (define sr-z (first subruns))
     (define sr-p (second subruns))
     (define tb-z (hget sr-z 'total_buildings (hasheq)))
     (define pr-z (hget sr-z 'produced_units (hasheq)))
     (define z-ths (+ (hget tb-z 'hatchery 0) (hget tb-z 'lair 0) (hget tb-z 'hive 0)))
     (define z-ws (hget sr-z 'min_zerg_macro_wstar 0))
     (define z-pw (hget sr-z 'fogged_expand_prewalk_cmds 0))
     (define z-es (hget sr-z 'fogged_expand_escrow_ticks 0))
     (define z-dt3 (hget sr-z 'dual_t3_zero_unit_violations 0))
     (define z-vp (hget pr-z 'viper 0))
     (define z-co (hget pr-z 'corruptor 0))
     (define z-bl (hget pr-z 'brood-lord 0))
     (define z-vc (+ (hget sr-z 'viper_abduct_2067_casts 0)
                     (hget sr-z 'viper_bcloud_2063_casts 0)
                     (hget sr-z 'viper_pbomb_2542_casts 0)))
     (define z-lv (hget sr-z 'viper_150e_leash_retreat_violations 0))
     (define z-ps (hget sr-z 'psistorm_2wing_splits 0))
     (define p-eb (hget sr-p 'post_decay_owm_eb_max 99))
     (define p-nxv (hget sr-p 'protoss_3rd_nexus_under_1base_violations 0))
     (define p-fsb (hget sr-p 'front_choke_shield_batteries 0))
     (define p-rsb (hget sr-p 'rear_pocket_shield_battery_violations 0))
     (define p-rff (hget sr-p 'ramp_force_field_1526_casts 0))
     (define p-4126 (hget sr-p 'energy_recharge_4126_casts 0))
     (define p-4126v (hget sr-p 'energy_recharge_4126_cd_violations 0))
     (define p-3755 (hget sr-p 'chrono_3755_during_4126_cd 0))
     (chk! 'zerg_no_false_timing_hold_wstar_ge66_fogged_prewalk_escrow_and_6hatch
           (and (>= z-ws 66) (>= z-pw 1) (>= z-es 1) (>= z-ths 6))
           (format "min_W*=~a fogged_prewalks=~a escrow_ticks=~a hatcheries=~a" z-ws z-pw z-es z-ths))
     (chk! 'zerg_single_t3_focus_190cap_fields_viper_corruptor_broodlord_casts_and_storm_splits
           (and (= z-dt3 0) (>= z-vp 1) (>= z-co 1) (>= z-bl 1) (>= z-vc 1) (= z-lv 0) (>= z-ps 1))
           (format "dual_t3_viol=~a viper=~a corr=~a bl=~a viper_casts=~a leash_viol=~a storm_2wing=~a"
                   z-dt3 z-vp z-co z-bl z-vc z-lv z-ps))
     (chk! 'protoss_decays_ghost_nat_eb_le1_holds_bstar_le2_and_places_front_choke_battery
           (and (<= p-eb 1) (= p-nxv 0) (>= p-fsb 1) (= p-rsb 0))
           (format "post_decay_eb_max=~a 3rd_nx_viol=~a front_choke_sb=~a rear_sb_viol=~a"
                   p-eb p-nxv p-fsb p-rsb))
     (chk! 'protoss_ramp_force_field_1526_and_1344f_energy_recharge_4126_cd_with_chrono_3755
           (and (>= p-rff 1) (>= p-4126 1) (= p-4126v 0) (>= p-3755 1))
           (format "ramp_ff_1526=~a recharge_4126=~a cd_viol=~a chrono_3755_in_cd=~a"
                   p-rff p-4126 p-4126v p-3755))]

    [(terran_cg8_upgs_supply255_creptdepot_home_land)
     (define sr (first subruns))
     (define tb (hget sr 'total_buildings (hasheq)))
     (define sd255 (hget sr 'supply_drop_255_casts 0))
     (define sd-first? (hget sr 'supply_drop_ahead_of_mule #f))
     (define m-viol (hget sr 'mule_before_supply_drop_violations 0))
     (define c-dep (hget sr 'crept_tile_depot_cmds 0))
     (define r-dep (hget sr 'replacement_depots_ordered_46_39 0))
     (define h-lnd (hget sr 'home_fac_landed_le34t 0))
     (define b-lnd (hget sr 'battlefield_gt34t_land_violations 0))
     (define cg8-ok? (hget sr 'cg8_bound_ebay_and_armory #f))
     (define dr-6b (hget sr 'outer_6b_defend_rush_ticks 0))
     (define sav-frz (hget sr 'sav_plating1_freeze_ticks 0))
     (define inf-u? (hget sr 'w39_infantry_upg_started #f))
     (define vs-u? (hget sr 'w39_veh_ship_upg_started #f))
     (define sp-cnt (hget tb 'starport 0))
     (define stl-cnt (hget tb 'starport-techlab 0))
     (chk! 'terran_6b_crisis_glances_cg8_ebay_armory_zero_defendrush_starts_upgs_and_post_fc_stl
           (and cg8-ok? (= dr-6b 0) (<= sav-frz 3) inf-u? vs-u? (>= sp-cnt 2) (>= stl-cnt 1))
           (format "cg8_bound=~a outer6b_defrush=~a sav_frz=~a inf_upg=~a veh_ship_upg=~a sp=~a stl=~a"
                   cg8-ok? dr-6b sav-frz inf-u? vs-u? sp-cnt stl-cnt))
     (chk! 'supply_46_39_crept_nat_rejects_creep_builds_ge2_depots_and_casts_255_ahead_of_mule
           (and (= c-dep 0) (>= r-dep 2) (>= sd255 1) sd-first? (= m-viol 0))
           (format "crept_depot_cmds=~a repl_depots=~a sd255=~a ahead_of_mule=~a mule_viol=~a"
                   c-dep r-dep sd255 sd-first? m-viol))
     (chk! 'lifted_home_starport_factory_barracks_land_le_34t_zero_battlefield_flyins
           (and (>= h-lnd 3) (= b-lnd 0))
           (format "home_landed_le34t=~a gt34t_violations=~a" h-lnd b-lnd))]

    [(multiprong_35pct_peel_offscreen_unroot_vc_grad_nuke_workerrush)
     (define sr-z (first subruns))
     (define sr-t (second subruns))
     (define sr-p (third subruns))
     (define tb-p (hget sr-p 'total_buildings (hasheq)))
     (define p-facs (+ (hget tb-p 'gateway 0) (hget tb-p 'warp-gate 0)
                       (hget tb-p 'robotics-facility 0) (hget tb-p 'stargate 0)))
     (define hd-cnt (hget sr-z 'peel_peak_hd_count 0))
     (define hd-fr (hget sr-z 'peel_max_hd_frac 1.0))
     (define ma-fr (hget sr-z 'peel_min_ma_frac 0.0))
     (define u390 (hget sr-t 'offscreen_tank_390_unroots 0))
     (define u2560 (hget sr-t 'offscreen_lib_2560_unroots 0))
     (define u2110 (hget sr-z 'offscreen_lurker_2110_unroots 0))
     (define u2097 (hget sr-t 'offscreen_mine_2097_unroots 0))
     (define c-foc (hget sr-z 'carrier_hull_focus_cmds 0))
     (define i-viol (hget sr-z 'interceptor_focus_violations 0))
     (define vc-cm? (hget sr-p 'vc_saw_cheese_commit #f))
     (define vc-gr? (hget sr-p 'vc_graduated_to_followup_pb #f))
     (define nx4-v (hget sr-p 'nexus4_lt6_fac_violations 0))
     (define wr-atk (hget sr-z 'worker_rush_attack_cmds 0))
     (define wr-mv (hget sr-z 'worker_rush_healthy_batch_move_retreats 0))
     (define wr-kl (hget sr-z 'worker_rush_probes_killed 0))
     (define nk-b (hget sr-z 'nuke_evac_ge11_5t_batches 0))
     (define nk-min (hget sr-z 'nuke_evac_min_batch_tags 0))
     (chk! 'peels_le35pct_ge4_keeps_ge65pct_main_offscreen_unroots_390_2560_2110_2097_and_carrier_focus
           (and (>= hd-cnt 4) (<= hd-fr 0.35) (>= ma-fr 0.65)
                (>= u390 1) (>= u2560 1) (>= u2110 1) (>= u2097 1)
                (>= c-foc 1) (= i-viol 0))
           (format "hd_cnt=~a hd_frac=~a ma_frac=~a unroot=(390:~a 2560:~a 2110:~a 2097:~a) carrier=~a int_viol=~a"
                   hd-cnt hd-fr ma-fr u390 u2560 u2110 u2097 c-foc i-viol))
     (chk! 'vc_followup_immediately_switches_playbook_releases_cheese_commit_and_4nexus_ge6_facs
           (and vc-cm? vc-gr? (>= p-facs 6) (= nx4-v 0))
           (format "saw_commit=~a graduated_followup_pb=~a p_facs=~a nx4_lt6_viol=~a"
                   vc-cm? vc-gr? p-facs nx4-v))
     (chk! 'worker_rush_sticky_attack_zero_batch_move_kills_probes_and_nuke_ge11_5t_evac
           (and (>= wr-atk 1) (= wr-mv 0) (>= wr-kl 4) (>= nk-b 1) (>= nk-min 4))
           (format "wr_atk=~a wr_batch_move=~a probes_killed=~a nuke_batches=~a nuke_min_tags=~a"
                   wr-atk wr-mv wr-kl nk-b nk-min))]

    [(protoss_5base_pvt_storm_colossus_prism_and_safe_pylon)
     (define sr-pvt (first subruns))
     (define sr-trt (second subruns))
     (define pr-pvt (hget sr-pvt 'produced_units (hasheq)))
     (define tb-trt (hget sr-trt 'total_buildings (hasheq)))
     (define pr-trt (hget sr-trt 'produced_units (hasheq)))
     (define zs-min (hget sr-pvt 'pvt_5b_min_zealot_stalker_share 0.0))
     (define wp-max (hget sr-pvt 'pvt_5b_max_warp_prism_share 9.0))
     (define ht-sh? (hget sr-pvt 'pvt_5b_saw_ht_share #f))
     (define ht-born (hget pr-pvt 'high-templar 0))
     (define st1036 (hget sr-pvt 'psi_storm_1036_casts 0))
     (define prm-att? (hget sr-pvt 'escort_prism_attached_main_army #f))
     (define prm-1528 (hget sr-pvt 'escort_prism_1528_phased_5to9t 0))
     (define col-dv (hget sr-pvt 'colossus_inward_dive_violations 0))
     (define col-rl (hget sr-pvt 'colossus_rear_leash_holds 0))
     (define rg30-h (hget sr-pvt 'subparity_30sup_regroup_holds 0))
     (define rg30-c (hget sr-pvt 'subparity_30sup_premature_commits 0))
     (define co-cm? (hget sr-pvt 'cohesion_saw_full_commit #f))
     (define co-pb? (hget sr-pvt 'depleted_vanguard_pulled_back_regroup #f))
     (define co-mv (hget sr-pvt 'gt16t_midmap_commit_merge_violations 0))
     (define tr-cv (hget sr-trt 'turtle_losing_commit_violations 0))
     (define tr-sh (hget sr-trt 'turtle_standoff_or_hold_ticks 0))
     (define fb-cnt (max (hget tb-trt 'fleet-beacon 0) (hget sr-trt 'turtle_fleet_beacons 0)))
     (define sg-cnt (max (hget tb-trt 'stargate 0) (hget sr-trt 'turtle_stargates 0)))
     (define tmp-cnt (hget pr-trt 'tempest 0))
     (define b74-u (hget sr-trt 'block_74_70_init_used 0))
     (define b74-c (hget sr-trt 'block_74_70_init_cap 0))
     (define py-safe (hget sr-trt 'unblock_74_70_safe_home_pylons 0))
     (define py-hot (hget sr-trt 'unblock_74_70_under_fire_repower_violations 0))
     (define py-out (hget sr-trt 'unblock_74_70_outer_th_violations 0))
     (chk! 'pvt_5base_zealot_stalker_ge024_prism_excluded_ht_storm_1036_escort_prism_1528_and_colossus_rear_leash
           (and (>= zs-min 0.24) (= wp-max 0.0) ht-sh? (>= ht-born 1) (>= st1036 1)
                prm-att? (>= prm-1528 1) (= col-dv 0) (>= col-rl 1))
           (format "zs_min=~a wp_max=~a ht_sh=~a ht_born=~a storm1036=~a prm_main=~a prm1528_5to9t=~a col_dive=~a col_leash=~a"
                   zs-min wp-max ht-sh? ht-born st1036 prm-att? prm-1528 col-dv col-rl))
     (chk! 'pvt_regroup_floor_gt24_holds_30sup_and_depleted_lt055x_vanguard_pulls_back_zero_gt16t_merge
           (and (>= rg30-h 2) (= rg30-c 0) co-cm? co-pb? (= co-mv 0))
           (format "30sup_holds=~a 30sup_commits=~a saw_commit=~a pulled_back=~a gt16t_merge_viol=~a"
                   rg30-h rg30-c co-cm? co-pb? co-mv))
     (chk! 'fortified_ge6_cannon_battery_carrier_tempest_holds_standoff_and_unlocks_fleetbeacon_tempest
           (and (= tr-cv 0) (>= tr-sh 4) (>= fb-cnt 1) (>= sg-cnt 2) (>= tmp-cnt 1))
           (format "turtle_commit_viol=~a standoff_ticks=~a fleet_beacon=~a stargates=~a tempests=~a"
                   tr-cv tr-sh fb-cnt sg-cnt tmp-cnt))
     (chk! 'hard_blocked_74_70_with_pending_nexus_and_besieged_3rd_builds_safe_home_pylons_zero_under_fire_feed
           (and (= b74-u 74) (= b74-c 70) (>= py-safe 2) (= py-hot 0) (= py-out 0))
           (format "init=~a/~a safe_home_pylons=~a under_fire_viol=~a outer_3rd_viol=~a"
                   b74-u b74-c py-safe py-hot py-out))]

    [(zerg_213tumor_perf_broodlord_causticspray_flyer_upgs)
     (define sr-213 (first subruns))
     (define sr-sp (second subruns))
     (define pr-213 (hget sr-213 'produced_units (hasheq)))
     (define upgs-sp (hget sr-sp 'researched_upgrades '()))
     (define z-ms (hget sr-213 'zerg_213tumor_mean_step_ms 999.0))
     (define z-n (hget sr-213 'zerg_213tumor_step_samples 0))
     (define z-ex (hget sr-213 'post_213_excess_spreads 0))
     (define z-unl? (hget sr-213 'zerg_unlatched_cap_air #f))
     (define z-pkc (hget sr-213 'peak_corruptor_count_post_air 99))
     (define z-hv (hget sr-213 'corruptor_gt190_headroom_violations 0))
     (define z-blm (hget sr-213 'brood_lord_1372_morphs 0))
     (define z-blb (hget pr-213 'brood-lord 0))
     (define z-sav (hget sr-213 'sav_mutalisk_at_200_violations 0))
     (define z-cs (hget sr-213 'caustic_spray_2324_casts 0))
     (define z-csb (hget sr-213 'caustic_spray_2324_max_batch 0))
     (define z-pb (hget sr-213 'viper_pbomb_2542_casts 0))
     (define z-par? (hget sr-sp 'parallel_evo_and_spire_research #f))
     (define z-f1? (or (hget sr-sp 'spire_flyer_1_started #f)
                       (member "zerg-flyer-weapons-1" upgs-sp)
                       (member "zerg-flyer-armor-1" upgs-sp)))
     (define z-f2? (or (hget sr-sp 'spire_flyer_2_started #f)
                       (member "zerg-flyer-weapons-2" upgs-sp)
                       (member "zerg-flyer-armor-2" upgs-sp)))
     (define z-ms-sh (hget sr-sp 'peak_antimuta_mutalisk_share 9.0))
     (define z-mborn (hget sr-sp 'mutalisks_trained_vs_antimuta 99))
     (chk! 'zerg_unlatches_cap_air_respects_le190_headroom_morphs_broodlords_1372_zero_sav_muta_deadlock
           (and z-unl? (<= z-pkc 16) (= z-hv 0) (>= z-blm 2) (>= z-blb 2) (= z-sav 0))
           (format "unlatched=~a peak_corr=~a gt190_viol=~a bl_1372=~a bl_born=~a sav_muta_200_viol=~a"
                   z-unl? z-pkc z-hv z-blm z-blb z-sav))
     (chk! 'coordinated_corruptor_caustic_spray_2324_on_nexus_cannon_and_viper_pbomb_2542_vs_tempests
           (and (>= z-cs 1) (>= z-csb 2) (>= z-pb 1))
           (format "caustic_2324_casts=~a max_batch=~a viper_pbomb_2542=~a" z-cs z-csb z-pb))
     (chk! 'parallel_spire_flyer_1_2_with_evo_ground_upgs_and_mutalisk_clamp_vs_mine_viking_bc
           (and z-par? z-f1? z-f2? (<= z-ms-sh 0.05) (= z-mborn 0))
           (format "parallel_evo_spire=~a flyer1=~a flyer2=~a peak_muta_share=~a mutas_born=~a upgs=~a"
                   z-par? z-f1? z-f2? z-ms-sh z-mborn upgs-sp))
     (chk! 'zerg_8base_213tumor_sustains_mean_step_le_6_5ms_and_caps_gt96_spread
           (and (>= z-n 6) (<= z-ms 6.5) (= z-ex 0))
           (format "mean_step_ms=~a (samples=~a) excess_213_spreads=~a" z-ms z-n z-ex))]

    [(w41_nuke_320f_keepout_mode_exit_cancel_scan_and_fp2_smart)
     (define sr-t (first subruns))
     (define sr-p (second subruns))
     (define fp-t (hget sr-t 'fairplay (hasheq)))
     (define fp-p (hget sr-p 'fairplay (hasheq)))
     (define nk-tk390 (hget sr-t 'w41_nuke_tank_390_exits 0))
     (define nk-wp1530 (hget sr-p 'w41_nuke_prism_1530_exits 0))
     (define nk-sc399 (hget sr-t 'w41_nuke_ghost_cancel_scans_399 0))
     (define nk-ev-t (hget sr-t 'nuke_evac_ge11_5t_batches 0))
     (define nk-ev-p (hget sr-p 'nuke_evac_ge11_5t_batches 0))
     (define nk-re-viol (+ (hget sr-t 'w41_nuke_keepout_reentry_violations 0)
                           (hget sr-p 'w41_nuke_keepout_reentry_violations 0)))
     (define nk-in-viol (+ (hget sr-t 'w41_nuke_late_inside_unit_samples 0)
                           (hget sr-p 'w41_nuke_late_inside_unit_samples 0)))
     (define nk-samp (+ (hget sr-t 'w41_nuke_late_keepout_samples 0)
                        (hget sr-p 'w41_nuke_late_keepout_samples 0)))
     (define mv-f (hget sr-t 'w41_fp2_scv_move_frame -1))
     (define h-dt (hget sr-t 'w41_fp2_halted_spawn_dt -1))
     (define sm-dt (hget sr-t 'w41_fp2_smart1_dt -1))
     (define sm-cnt (hget sr-t 'w41_halted_refinery_smart1_cmds 0))
     (define ref-ok? (hget sr-t 'w41_halted_refinery_resumed #f))
     (define dec-skips (+ (hget fp-t 'decel_skips 99) (hget fp-p 'decel_skips 99)))
     (chk! 'nuke_320f_keepout_holds_workers_repair_squads_outside_11_5t
           (and (>= nk-ev-t 1) (>= nk-ev-p 1) (>= nk-samp 16) (= nk-re-viol 0) (= nk-in-viol 0))
           (format "evac_batches=(T:~a P:~a) late_samples=~a reentry_viol=~a inside_10_5t_viol=~a"
                   nk-ev-t nk-ev-p nk-samp nk-re-viol nk-in-viol))
     (chk! 'nuke_unsieges_siegetank_390_unphases_warpprism_1530_and_scans_ghost_arc_399
           (and (>= nk-tk390 1) (>= nk-wp1530 1) (>= nk-sc399 1))
           (format "tank_390_exits=~a prism_1530_exits=~a ghost_arc_scans_399=~a"
                   nk-tk390 nk-wp1530 nk-sc399))
     (chk! 'fp2_move16_plus16f_halted_refinery_smart1_holds_ge32f_zero_decel_skips
           (and (>= mv-f 0) (<= 12 h-dt 24) (>= sm-cnt 1) (>= sm-dt 32) ref-ok? (= dec-skips 0))
           (format "move_f=~a halted_dt=~af smart1_cmds=~a smart1_dt=~af resumed=~a decel_skips=~a"
                   mv-f h-dt sm-cnt sm-dt ref-ok? dec-skips))]

    [(w41_zvt_hive_t3_ultralisk_viper_abduct_and_cg9_observer)
     (define sr-z (first subruns))
     (define sr-p (second subruns))
     (define pr-z (hget sr-z 'produced_units (hasheq)))
     (define ul-q (hget sr-z 'w41_ultralisk_1348_queued 0))
     (define ul-b (hget pr-z 'ultralisk 0))
     (define gf-viol (hget sr-z 'w41_hive_sub200g_gas_flush_violations 0))
     (define gs-ok? (or (hget sr-z 'w41_greater_spire_1220_started #f)
                        (> (hget (hget sr-z 'total_buildings (hasheq)) 'greater-spire 0) 0)))
     (define vp-abd (hget sr-z 'w41_viper_tank_abduct_2067 0))
     (define vp-bc (hget sr-z 'w41_viper_tank_bcloud_2063 0))
     (define vp-mv-viol (hget sr-z 'w41_viper_medivac_pbomb_violations 0))
     (define ob-off? (hget sr-p 'w41_obs_spawned_offscreen #f))
     (define ob-gl (hget sr-p 'w41_detector_bind_glances 0))
     (define ob-cg9? (hget sr-p 'w41_observer_cg9_bound #f))
     (define ob-trv (hget sr-p 'w41_observer_max_travel_tiles 0.0))
     (define ob-esc? (hget sr-p 'w41_observer_reached_army_escort #f))
     (chk! 'zvt_hive_breaks_150g_larva_flush_deadlock_queues_ultralisk_and_unlocks_greaterspire
           (and (>= ul-q 1) (>= ul-b 1) (= gf-viol 0) gs-ok?)
           (format "ultralisk_1348_queued=~a ultralisk_born=~a sub200g_flush_viol=~a greater_spire_1220=~a"
                   ul-q ul-b gf-viol gs-ok?))
     (chk! 'viper_ge125e_casts_abduct_or_bcloud_on_perimeter_tank_zero_aa_medivac_pbomb_dive
           (and (>= (+ vp-abd vp-bc) 1) (= vp-mv-viol 0))
           (format "tank_abduct_2067=~a tank_bcloud_2063=~a medivac_pbomb_dive_viol=~a"
                   vp-abd vp-bc vp-mv-viol))
     (chk! 'offscreen_home_observer_triggers_detector_bind_cg9_and_flies_past_14t_to_escort_army
           (and ob-off? (>= ob-gl 1) ob-cg9? (> ob-trv 35.0) ob-esc?)
           (format "spawned_offscreen=~a detector_bind_glances=~a cg9_bound=~a travel=~at reached_escort=~a"
                   ob-off? ob-gl ob-cg9? ob-trv ob-esc?))]

    [(w42_cliff_geyser_stall_break_raven_vanguard_and_viking_15_5t_standoff)
     (define sr-cl (first subruns))
     (define sr-vk (second subruns))
     (define cl-lair (hget sr-cl 'w42_cliff_lair_prioritized_ticks 0))
     (define cl-snap (hget sr-cl 'w42_cliff_geyser_inward_snap_ticks 0))
     (define cl-sc399 (hget sr-cl 'w42_uphill_fog_scans_399 0))
     (define cl-tk390 (hget sr-cl 'w42_blind_cliff_tank_390_unsieges 0))
     (define oc-blk? (hget sr-cl 'w42_oc_crept_pad_blacklisted #f))
     (define oc-lnd? (hget sr-cl 'w42_oc_relanded_clean_pad #f))
     (define vk-samp (hget sr-vk 'w42_viking_standoff_samples 0))
     (define vk-mind (hget sr-vk 'w42_viking_min_tempest_dist 0.0))
     (define vk-dz (hget sr-vk 'w42_viking_deadzone_violations 0))
     (define rv-esc (hget sr-vk 'w42_raven_vanguard_escort_samples 0))
     (define rv-casts (+ (hget sr-vk 'raven_matrix_3747_casts 0)
                         (hget sr-vk 'raven_aam_3753_casts 0)))
     (chk! 'cliff_fog_extractor_lair_prioritizes_lair_snaps_geyser_inward_scans_399_and_unsieges_blind_tank_390
           (and (>= cl-lair 2) (>= cl-snap 2) (>= cl-sc399 1) (>= cl-tk390 1))
           (format "lair_prio_ticks=~a geyser_snap_ticks=~a uphill_scans_399=~a blind_tank_390=~a"
                   cl-lair cl-snap cl-sc399 cl-tk390))
     (chk! 'orbital_command_flying_blacklists_crept_rejected_land_pad_and_relands_cleanly
           (and oc-blk? oc-lnd?)
           (format "crept_pad_blacklisted=~a relanded_clean_pad=~a" oc-blk? oc-lnd?))
     (chk! 'subcritical_vikings_hold_ge15_5t_cannon_tempest_standoff_and_committed_ravens_cast_behind_vanguard
           (and (>= vk-samp 6) (>= vk-mind 15.5) (= vk-dz 0) (>= rv-esc 1) (>= rv-casts 1))
           (format "vk_samples=~a min_tempest_d=~at deadzone_viol=~a rv_vanguard_samples=~a rv_casts=~a"
                   vk-samp vk-mind vk-dz rv-esc rv-casts))]

    [(w42_worker_rush_2miner_zergling_safe_rear_depot_and_oracle_ht_energy)
     (define sr-z (first subruns))
     (define sr-t (second subruns))
     (define sr-p (third subruns))
     (define pr-z (hget sr-z 'produced_units (hasheq)))
     (define wr-s50 (hget sr-z 'w42_wr_sub50m_samples 0))
     (define wr-min2 (hget sr-z 'w42_wr_min_retained_miners_sub50m 0))
     (define wr-zq (hget sr-z 'w42_wr_zerglings_1343_queued 0))
     (define wr-zb (hget pr-z 'zergling 0))
     (define wr-atk (hget sr-z 'w42_wr_plateau_sticky_atks 0))
     (define wr-kl (hget sr-z 'worker_rush_probes_killed 0))
     (define wr-rmp (hget sr-z 'w42_wr_ramp_descent_violations 0))
     (define dp-safe (hget sr-t 'w42_safe_rear_depots 0))
     (define dp-viol (hget sr-t 'w42_front_ramp_depot_violations 0))
     (define cy-cmds (hget sr-p 'w42_recovery_cybercore_894_cmds 0))
     (define cy-tot (hget sr-p 'w42_recovery_cybercore_total 0))
     (define or-swv (hget sr-p 'w42_oracle_opening_stasis_2505_violations 0))
     (define or-en (hget sr-p 'w42_oracle_min_pre_raid_energy 0.0))
     (define or-trv (hget sr-p 'w42_oracle_raid_travel_tiles 0.0))
     (define ht-rw (hget sr-p 'w42_ht_safe_rear_warps 0))
     (define ht-fwv (hget sr-p 'w42_ht_unsafe_frontline_warp_violations 0))
     (define ht-pbv (hget sr-p 'w42_ht_psiblast_attack23_violations 0))
     (define ht-rlh (hget sr-p 'w42_ht_rear_leash_holds 0))
     (chk! 'zerg_15probe_rush_retains_ge2_miners_reaches_50m_queues_zerglings_and_holds_plateau
           (and (>= wr-s50 2) (>= wr-min2 2) (>= wr-zq 1) (>= wr-zb 2)
                (>= wr-atk 2) (>= wr-kl 3) (= wr-rmp 0))
           (format "sub50m_samp=~a min_miners=~a lings_queued=~a lings_born=~a plateau_atks=~a probes_killed=~a ramp_viol=~a"
                   wr-s50 wr-min2 wr-zq wr-zb wr-atk wr-kl wr-rmp))
     (chk! 'in_main_safe_supply_depot_under_ramp_marauder_fire_picks_safe_rear_tile_zero_wall_depots
           (and (>= dp-safe 1) (= dp-viol 0))
           (format "safe_rear_depots=~a front_ramp_violations=~a" dp-safe dp-viol))
     (chk! 'opening_oracle_preserves_ge50e_ht_warps_rear_ge22t_zero_psiblast_and_recovery_commits_1x_cybercore
           (and (= cy-cmds 1) (= cy-tot 1) (= or-swv 0) (>= or-en 50.0) (>= or-trv 25.0)
                (>= ht-rw 1) (= ht-fwv 0) (= ht-pbv 0) (>= ht-rlh 1))
           (format "cyber_cmds=~a cyber_tot=~a oracle_sw_viol=~a oracle_min_en=~a travel=~at ht_rear_warps=~a ht_front_viol=~a ht_psiblast_viol=~a ht_leash=~a"
                   cy-cmds cy-tot or-swv or-en or-trv ht-rw ht-fwv ht-pbv ht-rlh))]

    [(w43_fp4_relocated_cc_post_coalesce_guard_and_tank_melee_ff_18t_leapfrog)
     (define sr-fp4 (first subruns))
     (define sr-tk (second subruns))
     (define fp-1 (hget sr-fp4 'fairplay (hasheq)))
     (define fp-2 (hget sr-tk 'fairplay (hasheq)))
     (define safe-g (hget sr-fp4 'w43_reloc_safe_patch_gathers 0))
     (define haz-v (hget sr-fp4 'w43_reloc_hazard_fp4a_violations 0))
     (define trim-b (hget sr-fp4 'w43_fp4b_trimmed_atk_batches 0))
     (define full-b (hget sr-fp4 'w43_fp4b_post20_full_atk_batches 0))
     (define fp4b-v (hget sr-fp4 'w43_fp4b_drill_violations 0))
     (define trace-dv (+ (hget fp-1 'drill_stack_violations 99)
                         (hget fp-2 'drill_stack_violations 99)))
     (define tk-red (hget sr-tk 'w43_tank_safe_struct_redirects 0))
     (define tk-ffv (hget sr-tk 'w43_tank_ff_2eq2_violations 0))
     (define tk-mu390 (hget sr-tk 'w43_tank_melee_overrun_390 0))
     (define tk-lf390 (hget sr-tk 'w43_tank_18t_commit_leapfrog_390 0))
     (define tk-amv (hget sr-tk 'w43_rooted_tank_gt13t_amove_violations 0))
     (chk! 'relocated_cc_25t_from_fog_pad_mines_safe_patches_zero_fp4a_and_trims_post_gather_worker_atks_zero_fp4b
           (and (>= safe-g 1) (= haz-v 0) (>= (+ trim-b full-b) 1) (= fp4b-v 0) (= trace-dv 0))
           (format "reloc_safe_gathers=~a fp4a_haz_viol=~a trimmed_atks=~a post20_full_atks=~a fp4b_viol=~a trace_drill_viol=~a"
                   safe-g haz-v trim-b full-b fp4b-v trace-dv))
     (chk! 'sieged_tank_2eq2_melee_hug_redirects_to_safe_struct_or_unsieges_390_zero_friendly_fire
           (and (>= tk-red 1) (>= tk-mu390 1) (= tk-ffv 0))
           (format "safe_struct_redirects=~a melee_overrun_390=~a friendly_fire_2eq2_viol=~a"
                   tk-red tk-mu390 tk-ffv))
     (chk! 'sieged_tank_18t_commit_deadzone_leapfrog_unsieges_390_zero_gt13t_point_amoves
           (and (>= tk-lf390 1) (= tk-amv 0))
           (format "commit_18t_leapfrog_390=~a gt13t_rooted_amove_viol=~a"
                   tk-lf390 tk-amv))]

    [(w43_viper_75e_hold_corruptor_bl_staging_owm_lair_unlatch_and_endgame_sweep)
     (define sr-z (first subruns))
     (define sr-p (second subruns))
     (define sr-t (third subruns))
     (define ca-atkv (hget sr-z 'w43_viper_infestor_attack23_violations 0))
     (define ca-hs (hget sr-z 'w43_sub75_caster_hold_samples 0))
     (define ca-mav (hget sr-z 'w43_sub75_caster_main_army_violations 0))
     (define vc-cnt (hget sr-z 'viper_consumes_cast 0))
     (define cr-ss (hget sr-z 'w43_corruptor_staging_samples 0))
     (define cr-mv (hget sr-z 'w43_corruptor_premature_main_violations 0))
     (define bl-1372 (hget sr-z 'brood_lord_1372_morphs 0))
     (define owm-ns (hget sr-p 'w43_owm_nat_samples 0))
     (define owm-mb (hget sr-p 'w43_owm_min_bases_post185s 0))
     (define owm-fv (hget sr-p 'w43_owm_false_1b_violations 0))
     (define owm-6s (hget sr-p 'w43_owm_6m_lair_samples 0))
     (define owm-6b (hget sr-p 'w43_owm_6m_lair_min_bases 0))
     (define eg-exp? (hget sr-t 'w43_expired_2688f_cleared_pad #f))
     (define eg-swp (hget sr-t 'w43_swept_expired_pad_ticks 0))
     (define eg-fwd (hget sr-t 'w43_convoy_bypass_forward_cmds 0))
     (define eg-bck (hget sr-t 'w43_convoy_backward_leash_pulls 0))
     (define eg-adv (hget sr-t 'w43_endgame_bio_advance_tiles 0.0))
     (chk! 'fresh_50e_viper_and_sub75e_infestor_hold_zero_attack_move_and_lt4_corruptors_stage_to_morph_broodlord
           (and (= ca-atkv 0) (>= ca-hs 4) (= ca-mav 0) (>= vc-cnt 1)
                (>= cr-ss 1) (= cr-mv 0) (>= bl-1372 1))
           (format "caster_atk23_viol=~a sub75_hold_samp=~a main_viol=~a consumes_2073=~a corr_stage_samp=~a corr_main_viol=~a bl_1372=~a"
                   ca-atkv ca-hs ca-mav vc-cnt cr-ss cr-mv bl-1372))
     (chk! 'early_scouted_zerg_natural_plus_6m_roach_hydra_lair_never_latches_false_1base
           (and (>= owm-ns 10) (>= owm-mb 2) (= owm-fv 0) (>= owm-6s 2) (>= owm-6b 2))
           (format "post185_samp=~a min_bases=~a false_1b_viol=~a lair_6m_samp=~a lair_6m_min_bases=~a"
                   owm-ns owm-mb owm-fv owm-6s owm-6b))
     (chk! 'zero_army_endgame_cleanup_expires_2688f_cleared_pads_and_bypasses_6_8t_tank_convoy_leash
           (and eg-exp? (>= eg-swp 2) (>= eg-fwd 1) (= eg-bck 0) (>= eg-adv 18.0))
           (format "expired_2688f=~a swept_ticks=~a fwd_bypass_cmds=~a back_leash_pulls=~a bio_advance=~at"
                   eg-exp? eg-swp eg-fwd eg-bck eg-adv))]

    [(w44_cheese_fog_commit_addon_lift_guard_and_cg9_caster_no_amove)
     (define sr-zc (first subruns))
     (define sr-pc (second subruns))
     (define sr-tc (third subruns))
     (define fp-ok?
       (and (hget (hget sr-zc 'fairplay (hasheq)) 'strict_wire_pass #f)
            (hget (hget sr-pc 'fairplay (hasheq)) 'strict_wire_pass #f)
            (hget (hget sr-tc 'fairplay (hasheq)) 'strict_wire_pass #f)))
     (define zc-cm? (hget sr-zc 'w44_zc_committed #f))
     (define zc-fs (hget sr-zc 'w44_zc_post30_fog_samples 0))
     (define zc-bel (hget sr-zc 'w44_zc_post30_max_owm_army 0.0))
     (define zc-cv (hget sr-zc 'w44_zc_premature_cancel_violations 0))
     (define pc-ss (hget sr-pc 'w44_pc_safe_unknown_spec_samples 0))
     (define pc-uv (hget sr-pc 'w44_pc_unsafe_unknown_spec_violations 0))
     (define pc-fb? (hget sr-pc 'w44_pc_random_mismatch_fallback #f))
     (define tc-sy? (hget sr-tc 'w44_tc_same_step_abort_sync #f))
     (define tc-dv (hget sr-tc 'w44_tc_abort_desync_violations 0))
     (define tc-gr (hget sr-tc 'w44_min_grounded_rax 0))
     (define tc-lv (hget sr-tc 'w44_last_rax_lift_violations 0))
     (define tc-dup (hget sr-tc 'w44_duplicate_land_tile_violations 0))
     (define tc-lnd (hget sr-tc 'home_fac_landed_le34t 0))
     (define cg9-z? (hget sr-zc 'w44_cg9_casters_bound #f))
     (define cg9-p? (hget sr-pc 'w44_cg9_casters_bound #f))
     (define cg1-cv (+ (hget sr-zc 'w44_cg1_caster_inclusion_violations 0)
                       (hget sr-pc 'w44_cg1_caster_inclusion_violations 0)))
     (define cas-av (+ (hget sr-zc 'w44_cg9_caster_attack23_violations 0)
                       (hget sr-pc 'w44_cg9_caster_attack23_violations 0)))
     (define cg1-atk (+ (hget sr-zc 'w44_cg1_offscreen_attack23_cmds 0)
                        (hget sr-pc 'w44_cg1_offscreen_attack23_cmds 0)))
     (define cas-mv (+ (hget sr-zc 'w44_cg9_caster_move16_escorts 0)
                       (hget sr-pc 'w44_cg9_caster_move16_escorts 0)))
     (chk! 'zc_fog_roach_ravager_holds_post30s_commit_and_pc_vs_random_picks_safe_unknown_cheese
           (and zc-cm? (>= zc-fs 4) (> zc-bel 0.0) (= zc-cv 0)
                (>= pc-ss 4) (= pc-uv 0) pc-fb? fp-ok?)
           (format "zc_cm=~a post30_samp=~a owm_army=~a cancel_viol=~a pc_safe_samp=~a pc_viol=~a pc_fb=~a fp=~a"
                   zc-cm? zc-fs zc-bel zc-cv pc-ss pc-uv pc-fb? fp-ok?))
     (chk! 'tc_proxy_2rax_abort_syncs_same_step_keeps_ge1_grounded_rax_and_zero_duplicate_land_tiles
           (and tc-sy? (= tc-dv 0) (>= tc-gr 1) (= tc-lv 0) (= tc-dup 0) (>= tc-lnd 2))
           (format "same_step_sync=~a desync_viol=~a min_grax=~a lift_viol=~a dup_land_viol=~a home_land=~a"
                   tc-sy? tc-dv tc-gr tc-lv tc-dup tc-lnd))
     (chk! 'ge75e_viper_infestor_ht_excluded_from_cg1_bound_to_cg9_zero_wire_amove_during_cg1_push
           (and cg9-z? cg9-p? (= cg1-cv 0) (= cas-av 0) (>= cg1-atk 2) (>= cas-mv 1))
           (format "cg9_z=~a cg9_p=~a cg1_caster_viol=~a caster_atk23_viol=~a cg1_off_atk=~a caster_mv16=~a"
                   cg9-z? cg9-p? cg1-cv cas-av cg1-atk cas-mv))]

    [(w44_cliff_air_convoy_splash_headroom_camera_coframe_and_guardian_shield)
     (define sr-z (first subruns))
     (define sr-p (second subruns))
     (define fp-ok?
       (and (hget (hget sr-z 'fairplay (hasheq)) 'strict_wire_pass #f)
            (hget (hget sr-p 'fairplay (hasheq)) 'strict_wire_pass #f)))
     (define cf-mv (hget sr-z 'w44_cliff_flyer_convoy_move16_cmds 0))
     (define cf-av (hget sr-z 'w44_cliff_flyer_premature_attack23_violations 0))
     (define cf-sep (hget sr-z 'w44_cliff_min_flyer_ground_sep 999.0))
     (define sp-n (hget sr-z 'w44_splash_samples 0))
     (define sp-max (hget sr-z 'w44_splash_max_supply_used 200))
     (define sp-lf (hget sr-z 'w44_splash_zergling_1343_flushes 0))
     (define cf-24x18 (hget sr-p 'w44_coframe_24x18_samples 0))
     (define gs-c (hget sr-p 'w44_preimpact_gs_76_casts 0))
     (define gs-d (hget sr-p 'w44_preimpact_gs_cast_dist 99.0))
     (define im-b (hget sr-p 'w44_2immortal_batch_move_releases 0))
     (define im-adv (hget sr-p 'w44_2immortal_advance_tiles 0.0))
     (chk! 'cliff_broodlord_viper_paces_to_ground_core_ignores_unarmed_pylon_and_reserves_splash_headroom
           (and (>= cf-mv 1) (= cf-av 0) (<= cf-sep 9.5)
                (>= sp-n 8) (<= sp-max 192) (= sp-lf 0) fp-ok?)
           (format "convoy_mv16=~a pylon_atk_viol=~a min_sep=~at splash_samp=~a max_sup=~a/200 ling_flush=~a fp=~a"
                   cf-mv cf-av cf-sep sp-n sp-max sp-lf fp-ok?))
     (chk! 'camera_coframes_11_2t_rear_casters_in_24x18_sentry_casts_preimpact_gs_le11_5t_and_2immortals_release
           (and (>= cf-24x18 2) (>= gs-c 1) (<= gs-d 11.5)
                (>= im-b 1) (>= im-adv 14.0) fp-ok?)
           (format "coframe_24x18_samp=~a preimpact_gs76=~a gs_dist=~at imm2_batch_mv=~a imm2_adv=~at fp=~a"
                   cf-24x18 gs-c gs-d im-b im-adv fp-ok?))]

    [(w45_pro_cg_egg_hotkey_urgent_retreat_and_prepool_kite_hp_norm)
     (define sr-z (first subruns))
     (define sr-t (second subruns))
     (define sr-p (third subruns))
     (define fp-ok?
       (and (hget (hget sr-z 'fairplay (hasheq)) 'strict_wire_pass #f)
            (hget (hget sr-t 'fairplay (hasheq)) 'strict_wire_pass #f)
            (hget (hget sr-p 'fairplay (hasheq)) 'strict_wire_pass #f)))
     (define egg-tot (+ (hget sr-z 'w45_egg_hotkey_cg1_binds 0) (hget sr-z 'w45_egg_hotkey_cg6_binds 0)))
     (define cg6-z? (hget sr-z 'w44_cg9_casters_bound #f))
     (define cg6-p? (hget sr-p 'w44_cg9_casters_bound #f))
     (define cg6-av (+ (hget sr-z 'w44_cg9_caster_attack23_violations 0)
                       (hget sr-p 'w44_cg9_caster_attack23_violations 0)))
     (define cg7-ok? (hget sr-z 'w45_cg7_detectors_bound #f))
     (define cg9-ok? (hget sr-z 'w45_cg9_recon_bound #f))
     (define cg9-q (hget sr-z 'w45_cg9_queued_move16_cmds 0))
     (define off-181 (hget sr-z 'w45_overseer_181_casts 0))
     (define off-388 (hget sr-t 'w45_offscreen_tank_388_sieges 0))
     (define off-2095 (hget sr-t 'w45_offscreen_mine_2095_burrows 0))
     (define off-76 (hget sr-p 'w45_offscreen_sentry_76_casts 0))
     (define r-st (hget sr-t 'w45_retreat_start_frame -1))
     (define r-mv (hget sr-t 'w45_urgent_retreat_move16_frame -1))
     (define r-dt (if (and (>= r-st 0) (>= r-mv r-st)) (- r-mv r-st) 999))
     (define pk-mv (hget sr-z 'w45_prepool_kite_move16_batches 0))
     (define dr-v (hget (hget sr-z 'fairplay (hasheq)) 'drill_stack_violations 99))
     (chk! 'pro_cg_egg_hotkey_cg6_cg7_cg9_queue_and_offscreen_388_2095_76_181
           (and (>= egg-tot 1) cg6-z? cg6-p? (= cg6-av 0) cg7-ok? cg9-ok? (>= cg9-q 1)
                (>= off-388 1) (>= off-2095 1) (>= off-76 1) (>= off-181 1) fp-ok?)
           (format "egg_binds=~a cg6=(~a,~a,atk_v=~a) cg7=~a cg9=(~a,q=~a) off=(388:~a 2095:~a 76:~a 181:~a) fp=~a"
                   egg-tot cg6-z? cg6-p? cg6-av cg7-ok? cg9-ok? cg9-q off-388 off-2095 off-76 off-181 fp-ok?))
     (chk! 'offscreen_urgent_retreat_le16f_and_prepool_10pct_pool_drone_kite_zero_fp4
           (and (<= r-dt 16) (>= pk-mv 1) (= dr-v 0) fp-ok?)
           (format "retreat_dt=~af (st=~a mv=~a) prepool_kite_mv16=~a fp4_drill_viol=~a fp=~a"
                   r-dt r-st r-mv pk-mv dr-v fp-ok?))]

    [(w45_anti_tie_convoy_median_owm_causal_pad_bc_tl_swap_and_pro_spells)
     (define sr-t (first subruns))
     (define sr-z (second subruns))
     (define sr-p (third subruns))
     (define fp-ok?
       (and (hget (hget sr-t 'fairplay (hasheq)) 'strict_wire_pass #f)
            (hget (hget sr-z 'fairplay (hasheq)) 'strict_wire_pass #f)
            (hget (hget sr-p 'fairplay (hasheq)) 'strict_wire_pass #f)))
     (define cv-x (hget sr-t 'w45_convoy_max_front_x 0.0))
     (define cv-v (hget sr-t 'w45_convoy_backward_drag_violations 0))
     (define owm-mb (hget sr-t 'w45_owm_causal_max_bases 9))
     (define bc-v (hget sr-t 'w45_bc_tl_viking_starve_violations 0))
     (define bc-tr (hget sr-t 'w45_bc_trained_cmds 0))
     (define sw-lf (hget sr-t 'w45_swap_addon_lift_cmds 0))
     (define hl-s (hget sr-z 'w45_halluc_owm_samples 0))
     (define hl-v (hget sr-z 'w45_halluc_stargate_violations 99))
     (define bl-c (hget sr-z 'w45_ravager_bile_2338_casts 0))
     (define sn-c (hget sr-t 'w45_ghost_snipe_2714_casts 0))
     (define cc-sep (hget sr-p 'w45_concave_max_wing_sep 0.0))
     (chk! 'convoy_median_no_home_drag_owm_causal_pads_and_bc_tl_swap_protection
           (and (>= cv-x 102.0) (= cv-v 0) (<= owm-mb 4) (= bc-v 0) (>= (+ bc-tr sw-lf) 1) fp-ok?)
           (format "convoy_max_x=~a drag_v=~a owm_max_b=~a bc_tl_v=~a bc_tr=~a swap_lift=~a fp=~a"
                   cv-x cv-v owm-mb bc-v bc-tr sw-lf fp-ok?))
     (chk! 'halluc_phoenix_no_stargate_ravager_bile_ghost_snipe_and_protoss_2wing_concave
           (and (>= hl-s 4) (= hl-v 0) (>= bl-c 2) (>= sn-c 1) (>= cc-sep 4.0) fp-ok?)
           (format "halluc_samp=~a sg_v=~a bile_2338=~a snipe_2714=~a concave_sep=~at fp=~a"
                   hl-s hl-v bl-c sn-c cc-sep fp-ok?))]

    [(w46_pass0d_recon_disjoint_zerg_speed_convoy_rally211_and_prepool_0miner_kite)
     (define sr-z (first subruns))
     (define fp-z (hget sr-z 'fairplay (hasheq)))
     (define fp-ok? (hget fp-z 'strict_wire_pass #f))
     (define dr-v (hget fp-z 'drill_stack_violations 99))
     (define open-k (hget sr-z 'w46_prepool_open_kite_batches 0))
     (define min-m (hget sr-z 'w46_prepool_min_stationary_miners 99))
     (define ov-st (hget sr-z 'w46_pass0d_recon_overseer_onscreen_steps 0))
     (define hd-cv (hget sr-z 'w46_zerg_hd_speed_convoy_activations 0))
     (define r211 (hget sr-z 'w46_hatch_rally_211_cmds 0))
     (chk! 'pass0d_recon_overseer_disjoint_zerg_hd_speed_convoy_and_hatch_rally_211
           (and (>= ov-st 1) (>= hd-cv 1) (>= r211 1) fp-ok?)
           (format "recon_ov_onscreen_steps=~a hd_speed_convoy=~a rally_211=~a fp=~a"
                   ov-st hd-cv r211 fp-ok?))
     (chk! 'prepool_12probe_rush_drops_miners_to_0_open_side_kite_zero_fp4
           (and (= min-m 0) (>= open-k 2) (= dr-v 0) fp-ok?)
           (format "min_stationary_miners=~a open_kite_batches=~a fp4_drill_viol=~a fp=~a"
                   min-m open-k dr-v fp-ok?))]

    [(w46_anti_tempest_bl_unlock_turret_escrow_zero_gas_bile_and_1oc_float)
     (define sr-t (first subruns))
     (define sr-p (second subruns))
     (define sr-z (third subruns))
     (define fp-ok?
       (and (hget (hget sr-t 'fairplay (hasheq)) 'strict_wire_pass #f)
            (hget (hget sr-p 'fairplay (hasheq)) 'strict_wire_pass #f)
            (hget (hget sr-z 'fairplay (hasheq)) 'strict_wire_pass #f)))
     (define sg-aa (hget sr-t 'w46_proxy_sg_mobile_aa_trained 0))
     (define sg-tv (hget sr-t 'w46_proxy_sg_premature_turret_violations 99))
     (define tk-ds (hget sr-t 'w46_tank_dwell_samples 0))
     (define tk-pv (hget sr-t 'w46_tank_premature_390_violations 99))
     (define oc1-l (hget sr-t 'w46_1oc_mined_out_lifts 0))
     (define vr-sh (hget sr-p 'w46_anti_tempest_vr_share 0.0))
     (define cr-sh (hget sr-p 'w46_anti_tempest_carrier_share 9.0))
     (define vr-tr (hget sr-p 'w46_anti_tempest_vr_or_stalker_trained 0))
     (define cr-tr (hget sr-p 'w46_anti_tempest_carrier_trained 99))
     (define or-sw (hget sr-p 'w46_oracle_stasis_casts 0))
     (define or-ev (hget sr-p 'w46_oracle_low_energy_stasis_violations 99))
     (define ph-s (hget sr-z 'w46_phoenix_owm_samples 0))
     (define ph-v (hget sr-z 'w46_phoenix_phantom_stargate_violations 99))
     (define zg-ex (hget sr-z 'w46_zero_gas_extractor_cmds 0))
     (define bl-m (hget sr-z 'brood_lord_1372_morphs 0))
     (define ov-m (hget sr-z 'w46_overseer_1448_morphs 99))
     (define bl-l (hget sr-z 'w46_ravager_bile_with_lings_casts 0))
     (chk! 'terran_proxy_sg_mobile_aa_ahead_of_turret_tank_403f_dwell_and_1oc_float
           (and (>= sg-aa 1) (= sg-tv 0) (>= tk-ds 6) (= tk-pv 0) (>= oc1-l 1) fp-ok?)
           (format "mobile_aa=~a turret_viol=~a tank_dwell_samp=~a tank_390_viol=~a oc1_lifts=~a fp=~a"
                   sg-aa sg-tv tk-ds tk-pv oc1-l fp-ok?))
     (chk! 'protoss_anti_tempest_voidray_over_carrier_and_oracle_stasis_16t_45s_50e_cap
           (and (> vr-sh cr-sh) (>= vr-tr 1) (= cr-tr 0) (= or-sw 1) (= or-ev 0) fp-ok?)
           (format "vr_st_sh=~a car_sh=~a vr_st_tr=~a car_tr=~a stasis_casts=~a low_en_viol=~a fp=~a"
                   vr-sh cr-sh vr-tr cr-tr or-sw or-ev fp-ok?))
     (chk! 'zerg_phoenix_8_5t_zero_gas_25m_bl_unlock_32f_overseer_ttl_and_bile_with_lings
           (and (>= ph-s 4) (= ph-v 0) (>= zg-ex 1) (>= bl-m 1) (<= ov-m 3) (>= bl-l 2) fp-ok?)
           (format "ph_samp=~a ph_sg_v=~a zero_gas_ex=~a bl_1372=~a ov_1448=~a bile_lings=~a fp=~a"
                   ph-s ph-v zg-ex bl-m ov-m bl-l fp-ok?))]

    [(w47_prepool_cyclic_kite_raid_evac_and_iso2_muster_hold)
     (define sr-z (first subruns))
     (define sr-t (second subruns))
     (define sr-p (third subruns))
     (define fp-z (hget sr-z 'fairplay (hasheq)))
     (define fp-t (hget sr-t 'fairplay (hasheq)))
     (define fp-p (hget sr-p 'fairplay (hasheq)))
     (define fp-ok?
       (and (hget fp-z 'strict_wire_pass #f)
            (hget fp-t 'strict_wire_pass #f)
            (hget fp-p 'strict_wire_pass #f)))
     (define wps (hget sr-z 'w47_prepool_distinct_waypoints 0))
     (define lhp (hget sr-z 'w47_prepool_lowhp_in_kite_batches 0))
     (define gev (hget sr-z 'w47_prepool_gather_evict_violations 99))
     (define dr-z (hget fp-z 'drill_stack_violations 99))
     (define dr-t (hget fp-t 'drill_stack_violations 99))
     (define ob-s (hget sr-z 'w47_own_base_samples 0))
     (define ob-f (hget sr-z 'w47_own_base_false_retreat_ticks 99))
     (define ev-b (hget sr-t 'w47_raid_evac_move16_batches 0))
     (define rs-g (hget sr-t 'w47_raid_resume_gather_cmds 0))
     (define rs-p (hget sr-t 'w47_raid_resume_mining_peak 0))
     (define mh-s (hget sr-p 'w47_iso2_muster_hold_samples 0))
     (define mh-v (hget sr-p 'w47_iso2_suicide_commit_violations 99))
     (chk! 'w47_prepool_cyclic_8wp_lowhp_non_evict_and_6_8t_hysteresis_zero_fp4
           (and (>= wps 2) (>= lhp 2) (= gev 0) (= dr-z 0) fp-ok?)
           (format "distinct_wps=~a lowhp_kite_batches=~a gather_evict_viol=~a fp4_drill=~a fp=~a"
                   wps lhp gev dr-z fp-ok?))
     (chk! 'w47_pf_oracle_raid_batched_move16_evac_and_clean_mining_resume_zero_fp4
           (and (>= ev-b 1) (>= (+ rs-g rs-p) 1) (= dr-t 0) fp-ok?)
           (format "evac_mv16_batches=~a resume_gather=~a resume_mining_peak=~a fp4_drill=~a fp=~a"
                   ev-b rs-g rs-p dr-t fp-ok?))
     (chk! 'w47_iso2_rear_muster_hold_and_own_base_overseer_zero_false_retreat
           (and (>= mh-s 4) (= mh-v 0) (>= ob-s 6) (= ob-f 0) fp-ok?)
           (format "muster_hold_samp=~a suicide_commit_v=~a own_base_samp=~a false_retreat_ticks=~a fp=~a"
                   mh-s mh-v ob-s ob-f fp-ok?))]

    [(w47_terran_addon_deadlock_viking_cap_outer_aa_and_protoss_comp_spine)
     (define sr-t (first subruns))
     (define sr-pvp (second subruns))
     (define sr-pvz (third subruns))
     (define sr-z (fourth subruns))
     (define fp-ok?
       (and (hget (hget sr-t 'fairplay (hasheq)) 'strict_wire_pass #f)
            (hget (hget sr-pvp 'fairplay (hasheq)) 'strict_wire_pass #f)
            (hget (hget sr-pvz 'fairplay (hasheq)) 'strict_wire_pass #f)
            (hget (hget sr-z 'fairplay (hasheq)) 'strict_wire_pass #f)))
     (define tur-c (hget sr-t 'w47_outer_turret_cmds 0))
     (define fac-c (hget sr-t 'w47_deadlock_2nd_factory_cmds 0))
     (define ftl-v (hget sr-t 'w47_sav_ftl_deadlock_ticks 99))
     (define vik-v (hget sr-t 'w47_parity_viking_violations 99))
     (define gnd-c (hget sr-t 'w47_parity_gnd_funded_cmds 0))
     (define sen-v (hget sr-pvp 'w47_pvp_extra_sentry_violations 99))
     (define ora-v (hget sr-pvp 'w47_pvp_extra_oracle_violations 99))
     (define dps-c (hget sr-pvp 'w47_pvp_dps_trained_cmds 0))
     (define tw-c (hget sr-pvz 'w47_pvz_twilight_cmds 0))
     (define sp-c (hget sr-pvz 'w47_pvz_splash_bldg_cmds 0))
     (define z-cm? (hget sr-z 'w47_z12p_saw_cheese_commit #f))
     (define z-spv (hget sr-z 'w47_z12p_home_spine_violations 99))
     (define z-lng (hget (hget sr-z 'produced_units (hasheq)) 'zergling 0))
     (chk! 'w47_terran_outer_turret_reactor_fac_redirect_2nd_factory_and_viking_parity_cap
           (and (>= tur-c 1) (>= fac-c 1) (= ftl-v 0) (= vik-v 0) (>= gnd-c 1) fp-ok?)
           (format "outer_turret=~a 2nd_fac=~a sav_ftl_ticks=~a parity_vik_v=~a gnd_funded=~a fp=~a"
                   tur-c fac-c ftl-v vik-v gnd-c fp-ok?))
     (chk! 'w47_protoss_sentry_cap_pvp_oracle_prune_and_pvz_roach_hydra_charge_splash
           (and (= sen-v 0) (= ora-v 0) (>= dps-c 2) (>= tw-c 1) (>= sp-c 1) fp-ok?)
           (format "extra_sentry_v=~a extra_oracle_v=~a dps_trained=~a pvz_twilight=~a pvz_splash=~a fp=~a"
                   sen-v ora-v dps-c tw-c sp-c fp-ok?))
     (chk! 'w47_zerg_12pool_cheese_commit_zero_home_spine_crawler_zero_fp
           (and z-cm? (= z-spv 0) (>= z-lng 8) fp-ok?)
           (format "saw_cheese_commit=~a home_spine_v=~a zerglings=~a fp=~a"
                   z-cm? z-spv z-lng fp-ok?))]

    [(w48_vc_cheese_commit_launch_no_early_fallback_and_ring_recon)
     (define sr-p (first subruns))
     (define sr-z (second subruns))
     (define sr-t (third subruns))
     (define fp-ok?
       (and (hget (hget sr-p 'fairplay (hasheq)) 'strict_wire_pass #f)
            (hget (hget sr-z 'fairplay (hasheq)) 'strict_wire_pass #f)
            (hget (hget sr-t 'fairplay (hasheq)) 'strict_wire_pass #f)))
     (define sg-samp (hget sr-p 'w48_s35_sg_window_samples 0))
     (define sg-al? (hget sr-p 'w48_s35_sg_alive_past_2736 #f))
     (define sg-fbv (hget sr-p 'w48_s35_sg_premature_fallback_violations 99))
     (define sg-prx? (hget sr-p 'w48_s35_sg_proxy_built #f))
     (define z12-cm (hget sr-z 'w48_s35_12p_commit_ticks 0))
     (define z12-al? (hget sr-z 'w48_s35_12p_alive_past_3696 #f))
     (define tf-cmds (hget sr-t 'w48_s35_t_factory_cmds 0))
     (define tf-pk (hget sr-t 'w48_s35_t_peak_facs 0))
     (define tcc-cmds (hget sr-t 'w48_s35_t_cc_cmds 0))
     (define tcc-pk (hget sr-t 'w48_s35_t_peak_ccs 0))
     (define tcc-sav (hget sr-t 'w48_s35_t_sav_cc_deadlocks 99))
     (define rp-i (hget sr-p 'w48_ring_initial_moves 0))
     (define rp-q (hget sr-p 'w48_ring_queued_moves 0))
     (define rz-i (hget sr-z 'w48_ring_initial_moves 0))
     (define rz-q (hget sr-z 'w48_ring_queued_moves 0))
     (define rt-i (hget sr-t 'w48_ring_initial_moves 0))
     (define rt-q (hget sr-t 'w48_ring_queued_moves 0))
     (define r-dup (+ (hget sr-p 'w48_ring_dup_tag_violations 99)
                      (hget sr-z 'w48_ring_dup_tag_violations 99)
                      (hget sr-t 'w48_ring_dup_tag_violations 99)))
     (chk! 'w48_vc_proxy_stargate_alive_past_2736_12pool_launches_commit_and_post_fallback_terran_recovers_factory_cc
           (and (>= sg-samp 4) sg-al? (= sg-fbv 0) sg-prx?
                (>= z12-cm 2) z12-al?
                (>= (+ tf-cmds tf-pk) 1) (>= (+ tcc-cmds tcc-pk) 2) (<= tcc-sav 2) fp-ok?)
           (format "sg=(samp:~a alive2736:~a fb_v:~a prx:~a) 12p=(commit_t:~a alive3696:~a) t_rec=(fac:~a/~a cc:~a/~a sav_cc:~a) fp=~a"
                   sg-samp sg-al? sg-fbv sg-prx? z12-cm z12-al? tf-cmds tf-pk tcc-cmds tcc-pk tcc-sav fp-ok?))
     (chk! 'w48_universal_midgame_shift_queued_cg9_ring_recon_across_3_races_zero_fp8_zero_dups
           (and (>= rp-i 1) (>= rp-q 1) (>= rz-i 1) (>= rz-q 1) (>= rt-i 1) (>= rt-q 1) (= r-dup 0) fp-ok?)
           (format "P=(init:~a q:~a) Z=(init:~a q:~a) T=(init:~a q:~a) dup_v=~a fp=~a"
                   rp-i rp-q rz-i rz-q rt-i rt-q r-dup fp-ok?))]

    [(w48_anti_bc_stargate_focus_tvt_vikings_zvp_harass_and_tank_cannon_guard)
     (define sr-z (first subruns))
     (define sr-tvt (second subruns))
     (define sr-tvz (third subruns))
     (define sr-p (fourth subruns))
     (define fp-ok?
       (and (hget (hget sr-z 'fairplay (hasheq)) 'strict_wire_pass #f)
            (hget (hget sr-tvt 'fairplay (hasheq)) 'strict_wire_pass #f)
            (hget (hget sr-tvz 'fairplay (hasheq)) 'strict_wire_pass #f)
            (hget (hget sr-p 'fairplay (hasheq)) 'strict_wire_pass #f)))
     (define z-spv (hget sr-z 'w48_s36_zvp_spire_violations 99))
     (define z-crv (hget sr-z 'w48_s36_zvp_corruptor_violations 99))
     (define z-ovm (hget sr-z 'w48_s36_zvp_overseer_morphs 99))
     (define z-scv (hget sr-z 'w48_s36_zvp_sav_corruptor_violations 99))
     (define z-llv (hget sr-z 'w48_s36_zvp_late_ling_violations 99))
     (define z-cgs (hget sr-z 'w48_s36_ling_cannon_guard_samples 0))
     (define z-csv (hget sr-z 'w48_s36_ling_cannon_suicide_violations 99))
     (define tvt-rx (hget sr-tvt 'w48_s36_tvt_sprx_cmds 0))
     (define tvt-sp (hget sr-tvt 'w48_s36_tvt_sp_cmds 0))
     (define tvt-vk (hget sr-tvt 'w48_s36_tvt_viking_cmds 0))
     (define tvt-cc (hget sr-tvt 'w48_s36_tvt_cc_cmds 0))
     (define tvt-ths (+ (hget (hget sr-tvt 'total_buildings (hasheq)) 'command-center 0)
                        (hget (hget sr-tvt 'total_buildings (hasheq)) 'orbital-command 0)
                        (hget (hget sr-tvt 'total_buildings (hasheq)) 'planetary-fortress 0)))
     (define tvz-fac (hget sr-tvz 'w48_s36_heavy_fac_cmds 0))
     (define tvz-ftot (hget (hget sr-tvz 'total_buildings (hasheq)) 'factory 0))
     (define p-sgc (hget sr-p 'w48_s36_antibc_sg_cmds 0))
     (define p-sgt (hget sr-p 'w48_s36_antibc_stargates_total 0))
     (define p-fbc (hget sr-p 'w48_s36_antibc_fb_cmds 0))
     (define p-bcf (hget sr-p 'w48_s36_injured_bc_focus_batches 0))
     (define p-sav (hget sr-p 'w48_s36_sav_archon_violations 99))
     (define p-tkh (hget sr-p 'w48_s36_tank_wall_hold_samples 0))
     (define p-tks (hget sr-p 'w48_s36_tank_wall_suicide_commits 99))
     (define p-htm (hget sr-p 'w48_s36_ht_premature_archon_merges 99))
     (chk! 'w48_zvp_air_harass_zero_spire_corruptor_panic_and_cannon_tempest_ling_cutoff_and_guard
           (and (= z-spv 0) (= z-crv 0) (<= z-ovm 2) (= z-scv 0)
                (= z-llv 0) (>= z-cgs 2) (= z-csv 0) fp-ok?)
           (format "spire_v=~a corr_v=~a ov_morphs=~a sav_corr_v=~a late_ling_v=~a cannon_guard_samp=~a cannon_suicide_v=~a fp=~a"
                   z-spv z-crv z-ovm z-scv z-llv z-cgs z-csv fp-ok?))
     (chk! 'w48_tvt_reactor_starport_viking_parity_unbreached_3rd_cc_and_heavy_roach_hydra_multi_factory
           (and (>= (+ tvt-rx tvt-sp) 1) (>= tvt-vk 2) (or (>= tvt-cc 1) (>= tvt-ths 3))
                (or (>= tvz-fac 1) (>= tvz-ftot 2)) fp-ok?)
           (format "tvt=(sprx:~a sp2:~a vik:~a cc3:~a ths:~a) tvz_heavy=(fac_cmds:~a fac_tot:~a) fp=~a"
                   tvt-rx tvt-sp tvt-vk tvt-cc tvt-ths tvz-fac tvz-ftot fp-ok?))
     (chk! 'w48_protoss_anti_bc_stargates_lowest_hp_focus_zero_sav_archon_tank_guard_and_40e_ht_preserve
           (and (or (>= p-sgc 1) (>= p-sgt 2)) (>= p-bcf 1)
                (= p-sav 0) (>= p-tkh 4) (= p-tks 0) (= p-htm 0) fp-ok?)
           (format "antibc=(sg_cmds:~a sg_tot:~a fb:~a bc_focus:~a) tank_ht=(sav_arch:~a tk_hold:~a tk_suic:~a ht_merge_v:~a) fp=~a"
                   p-sgc p-sgt p-fbc p-bcf p-sav p-tkh p-tks p-htm fp-ok?))]

    [(w49_worker_rush_cap_pf_discipline_and_endgame_sweep_progress)
     (define sr-wr (first subruns))
     (define sr-pf (second subruns))
     (define sr-sw (third subruns))
     (define fp-ok?
       (and (hget (hget sr-wr 'fairplay (hasheq)) 'strict_wire_pass #f)
            (hget (hget sr-pf 'fairplay (hasheq)) 'strict_wire_pass #f)
            (hget (hget sr-sw 'fairplay (hasheq)) 'strict_wire_pass #f)))
     (define real-wr (hget sr-wr 'w49_s37_real_wr_triggers 0))
     (define pf-wrv (hget sr-pf 'w49_s37_pf_wr_violations 99))
     (define pf-mix (hget sr-pf 'w49_s37_pf_siege_mix_samples 0))
     (define pf-bnv (hget sr-pf 'w49_s37_pf_bane_violations 99))
     (define pf-cnt (hget sr-pf 'w49_s37_pf_counter_orders 0))
     (define pf-mg (hget sr-pf 'w49_s37_pf_melee_guard_samples 0))
     (define pf-msv (hget sr-pf 'w49_s37_pf_melee_suicide_violations 99))
     (define sw-act? (hget sr-sw 'w49_s37_sweep_activated #f))
     (define sw-wps (hget sr-sw 'w49_s37_sweep_distinct_wps 0))
     (define sw-atk (hget sr-sw 'w49_s37_sweep_atk23_cmds 0))
     (define sw-tgt (hget sr-sw 'w49_s37_sweep_atk23_distinct_targets 0))
     (chk! 'w49_open1_proxy_pf_f8200_never_triggers_worker_rush_anti_pf_comp_no_melee_suicide_and_f1500_12probe_still_triggers
           (and (>= real-wr 1) (= pf-wrv 0) (>= pf-mix 2) (= pf-bnv 0) (>= pf-cnt 1)
                (>= pf-mg 2) (= pf-msv 0) fp-ok?)
           (format "real_wr_f1500=~a pf_wr_v=~a pf_siege_mix=~a pf_bane_v=~a pf_cnt=~a melee_guard=~a melee_suic_v=~a fp=~a"
                   real-wr pf-wrv pf-mix pf-bnv pf-cnt pf-mg pf-msv fp-ok?))
     (chk! 'w49_open3_winning_199sup_endgame_sweep_rotates_ge3_waypoints_and_emits_batched_atk23_zero_fp
           (and sw-act? (>= sw-wps 3) (>= sw-atk 2) (>= sw-tgt 2) fp-ok?)
           (format "sweep_active=~a distinct_wps=~a atk23_cmds=~a distinct_targets=~a fp=~a"
                   sw-act? sw-wps sw-atk sw-tgt fp-ok?))]

    [(w49_midgame_tech_floor_tvz_3rdcc_ghost_cap_runby_and_rally_muster)
     (define sr-p (first subruns))
     (define sr-z (second subruns))
     (define sr-cc (third subruns))
     (define sr-gh (fourth subruns))
     (define fp-ok?
       (and (hget (hget sr-p 'fairplay (hasheq)) 'strict_wire_pass #f)
            (hget (hget sr-z 'fairplay (hasheq)) 'strict_wire_pass #f)
            (hget (hget sr-cc 'fairplay (hasheq)) 'strict_wire_pass #f)
            (hget (hget sr-gh 'fairplay (hasheq)) 'strict_wire_pass #f)))
     (define p-nxv (hget sr-p 'w49_s38_p_thin_4th_nexus_violations 99))
     (define p-sgv (hget sr-p 'w49_s38_p_thin_stargate_violations 99))
     (define p-gwc (hget sr-p 'w49_s38_p_gw_foundation_cmds 0))
     (define p-spm (hget sr-p 'w49_s38_pvp_splash_mix_peak 0.0))
     (define p-rbc (hget sr-p 'w49_s38_pvp_robobay_cmds 0))
     (define p-rbs? (hget sr-p 'w49_s38_pvp_robobay_seen #f))
     (define p-rbt (hget (hget sr-p 'total_buildings (hasheq)) 'robotics-bay 0))
     (define z-spv (hget sr-z 'w49_s38_z_blind_spore_violations 99))
     (define z-h4v (hget sr-z 'w49_s38_z_thin_4th_hatch_violations 99))
     (define z-mtv (hget sr-z 'w49_s38_z_multi_tech_violations 99))
     (define rb-det (hget sr-z 'w49_s38_runby_detach_ticks 0))
     (define rb-3rd (hget sr-z 'w49_s38_runby_outer3rd_ticks 0))
     (define rb-flk (hget sr-z 'w49_s38_runby_flank_moves 0))
     (define rb-shq (hget sr-z 'w49_s38_runby_shift_atks 0))
     (define rm-hld (hget sr-z 'w49_s38_rally_muster_hold_ticks 0))
     (define rm-trv (hget sr-z 'w49_s38_rally_solo_trickle_violations 99))
     (define cc-cmd (hget sr-cc 'w49_s38_tvz_3rd_cc_cmds 0))
     (define cc-tot (+ (hget (hget sr-cc 'total_buildings (hasheq)) 'command-center 0)
                       (hget (hget sr-cc 'total_buildings (hasheq)) 'orbital-command 0)
                       (hget (hget sr-cc 'total_buildings (hasheq)) 'planetary-fortress 0)))
     (define gh-sav (hget sr-gh 'w49_s38_sav_ghost_violations 99))
     (define gh-spn (hget sr-gh 'w49_s38_ghost_bank_spend_cmds 0))
     (chk! 'w49_open2_protoss_7m25_holds_4th_builds_gw6_pvp_robobay_and_zerg_6m30_zero_blind_spores_no_bloat
           (and (= p-nxv 0) (= p-sgv 0) (>= p-gwc 1)
                (>= p-spm 0.12) (or (>= p-rbc 1) p-rbs? (>= p-rbt 1))
                (= z-spv 0) (= z-h4v 0) (= z-mtv 0) fp-ok?)
           (format "P=(nx4_v:~a sg_v:~a gw_c:~a pvp_sp:~a rbay:~a/~a/~a) Z=(spore_v:~a h4_v:~a mtech_v:~a) fp=~a"
                   p-nxv p-sgv p-gwc p-spm p-rbc p-rbs? p-rbt z-spv z-h4v z-mtv fp-ok?))
     (chk! 'w49_open4_unbreached_tvz_6m30_commits_3rd_cc_and_high_bank_zero_sav_ghost_deadlock
           (and (or (>= cc-cmd 1) (>= cc-tot 3)) (= gh-sav 0) (>= gh-spn 2) fp-ok?)
           (format "tvz_3cc=(cmds:~a ths:~a) ghost=(sav_v:~a spend_cmds:~a) fp=~a"
                   cc-cmd cc-tot gh-sav gh-spn fp-ok?))
     (chk! 'w49_open5_midgame_batched_cg2_outer_runby_flank_shiftqueue_and_lt6sup_rally_muster_hold_zero_fp
           (and (>= rb-det 1) (>= rb-3rd 1) (>= rb-flk 1) (>= rb-shq 1)
                (>= rm-hld 2) (= rm-trv 0) fp-ok?)
           (format "runby=(det:~a outer3:~a flank_mv:~a shift_atk:~a) rally_muster=(hold_t:~a solo_trickle_v:~a) fp=~a"
                   rb-det rb-3rd rb-flk rb-shq rm-hld rm-trv fp-ok?))]

    [(w50_unclamped_worker_sat_mule_first_stacked_inject_and_terran_ring_recon)
     (define sr-t (first subruns))
     (define sr-z (second subruns))
     (define sr-p (third subruns))
     (define fp-ok?
       (and (hget (hget sr-t 'fairplay (hasheq)) 'strict_wire_pass #f)
            (hget (hget sr-z 'fairplay (hasheq)) 'strict_wire_pass #f)
            (hget (hget sr-p 'fairplay (hasheq)) 'strict_wire_pass #f)))
     (define t-w (hget sr-t 'w50_s39_peak_w_star 0))
     (define t-wq (hget sr-t 'w50_s39_pt_workers_queued 0))
     (define t-ml (hget sr-t 'w50_s39_mule_171_casts 0))
     (define t-sv (hget sr-t 'w50_s39_spec_scan_399_violations 99))
     (define t-ri (hget sr-t 'w48_ring_initial_moves 0))
     (define t-rq (hget sr-t 'w48_ring_queued_moves 0))
     (define t-rd (hget sr-t 'w48_ring_dup_tag_violations 99))
     (define z-w (hget sr-z 'w50_s39_peak_w_star 0))
     (define z-dq (hget sr-z 'w50_s39_z_drones_queued 0))
     (define z-ij (hget sr-z 'w50_s39_inject_251_casts 0))
     (define z-st (hget sr-z 'w50_s39_stacked_inject_251_casts 0))
     (define p-w (hget sr-p 'w50_s39_peak_w_star 0))
     (define p-wq (hget sr-p 'w50_s39_pt_workers_queued 0))
     (chk! 'w50_p0_1_unclamped_worker_sat_terran_protoss_and_unpressured_zerg_drones
           (and (>= t-w 42) (>= t-wq 2) (>= p-w 60) (>= p-wq 2) (>= z-w 54) (>= z-dq 3) fp-ok?)
           (format "T=(W*:~a scv_q:~a) P=(W*:~a probe_q:~a) Z=(W*:~a drone_q:~a) fp=~a"
                   t-w t-wq p-w p-wq z-w z-dq fp-ok?))
     (chk! 'w50_p0_2_terran_mule_first_under_uphill_reserve_zero_spec_scan_and_spare_marine_cg9_recon
           (and (>= t-ml 2) (= t-sv 0) (>= t-ri 1) (>= t-rq 1) (= t-rd 0) fp-ok?)
           (format "mule_171=~a spec_scan_v=~a ring_marine=(init:~a q:~a dup_v:~a) fp=~a"
                   t-ml t-sv t-ri t-rq t-rd fp-ok?))
     (chk! 'w50_p0_3_zerg_overdue_inject_preempts_creep_24t_assist_and_stacked_inject_le2
           (and (>= z-ij 2) (>= z-st 1) fp-ok?)
           (format "inject_251=~a stacked_251=~a fp=~a" z-ij z-st fp-ok?))]

    [(w50_tvt_presiege_early_wipe_retreat_deathball_hold_rax_scale_and_zero_sav_archon)
     (define sr-tvt (first subruns))
     (define sr-4b (second subruns))
     (define sr-z (third subruns))
     (define sr-p (fourth subruns))
     (define fp-ok?
       (and (hget (hget sr-tvt 'fairplay (hasheq)) 'strict_wire_pass #f)
            (hget (hget sr-4b 'fairplay (hasheq)) 'strict_wire_pass #f)
            (hget (hget sr-z 'fairplay (hasheq)) 'strict_wire_pass #f)
            (hget (hget sr-p 'fairplay (hasheq)) 'strict_wire_pass #f)))
     (define tk-388 (hget sr-tvt 'w50_s40_tvt_presiege_388_casts 0))
     (define tk-390 (hget sr-tvt 'w50_s40_tvt_churn_390_casts 99))
     (define tk-hld (hget sr-tvt 'w50_s40_tvt_stage_hold_samples 0))
     (define rax-c (hget sr-4b 'w50_s40_rax_cmds 0))
     (define sp-v (hget sr-4b 'w50_s40_extra_sp_violations 99))
     (define med-v (hget sr-4b 'w50_s40_excess_medivac_violations 99))
     (define vik-v (hget sr-4b 'w50_s40_sav_viking_violations 99))
     (define db-h (hget sr-z 'w50_s40_deathball_hold_samples 0))
     (define db-v (hget sr-z 'w50_s40_deathball_suicide_violations 99))
     (define ew-r (hget sr-z 'w50_s40_early_wipe_retreat_samples 0))
     (define ew-m (hget sr-z 'w50_s40_early_wipe_move16_cmds 0))
     (define pvp-ta (hget sr-p 'w50_s40_pvp_premature_ta_violations 99))
     (define pvp-rb (hget sr-p 'w50_s40_pvp_robo_or_upg_cmds 0))
     (define la-s (hget sr-p 'w50_s40_live_archon_samples 0))
     (define la-v (hget sr-p 'w50_s40_live_sav_archon_violations 99))
     (chk! 'w50_p1_4_tvt_presiege_16_5t_no_churn_4b_rax_scale_sp2_cap_medivac_ratio_and_zero_sav_viking
           (and (>= tk-388 2) (<= tk-390 1) (>= tk-hld 4)
                (>= rax-c 2) (= sp-v 0) (= med-v 0) (= vik-v 0) fp-ok?)
           (format "tvt=(388:~a 390:~a hold:~a) 4b=(rax_c:~a sp_v:~a med_v:~a sav_vik_v:~a) fp=~a"
                   tk-388 tk-390 tk-hld rax-c sp-v med-v vik-v fp-ok?))
     (chk! 'w50_p1_5_early_wipe_6s_hard_disengage_deathball_hold_pvp_robo_before_ht_and_zero_live_sav_archon
           (and (>= db-h 4) (= db-v 0) (>= ew-r 1) (>= ew-m 1)
                (= pvp-ta 0) (>= pvp-rb 1) (>= la-s 4) (= la-v 0) fp-ok?)
           (format "db=(hold:~a suic_v:~a) wipe=(ret:~a mv16:~a) pvp=(ta_v:~a robo_upg:~a) arch=(samp:~a sav_v:~a) fp=~a"
                   db-h db-v ew-r ew-m pvp-ta pvp-rb la-s la-v fp-ok?))]

    [(w51_universal_weapons_first_upgrades_vc_bailout_gas_freeze_and_ghost_cap)
     (define sr-p (first subruns))
     (define sr-pvc (second subruns))
     (define sr-z (third subruns))
     (define sr-t (fourth subruns))
     (define fp-ok?
       (and (hget (hget sr-p 'fairplay (hasheq)) 'strict_wire_pass #f)
            (hget (hget sr-pvc 'fairplay (hasheq)) 'strict_wire_pass #f)
            (hget (hget sr-z 'fairplay (hasheq)) 'strict_wire_pass #f)
            (hget (hget sr-t 'fairplay (hasheq)) 'strict_wire_pass #f)))
     (define p-bay (hget sr-p 'w51_s41_bay_cmds 0))
     (define p-w1? (hget sr-p 'w51_s41_wep1_first #f))
     (define p-av (hget sr-p 'w51_s41_arm1_before_wep1_violations 99))
     (define z-bay (hget sr-z 'w51_s41_bay_cmds 0))
     (define z-w1? (hget sr-z 'w51_s41_wep1_first #f))
     (define z-av (hget sr-z 'w51_s41_arm1_before_wep1_violations 99))
     (define t-bay (hget sr-t 'w51_s41_bay_cmds 0))
     (define t-w1? (hget sr-t 'w51_s41_wep1_first #f))
     (define t-av (hget sr-t 'w51_s41_arm1_before_wep1_violations 99))
     (define pvc-al? (hget sr-pvc 'w51_s41_vc_alive_mid_early #f))
     (define pvc-fbv (hget sr-pvc 'w51_s41_vc_premature_fallback_violations 99))
     (define pvc-gr? (hget sr-pvc 'w51_s41_vc_graduated_by_425 #f))
     (define pvc-gf (hget sr-pvc 'w51_s41_vc_grad_frame -1))
     (define zvc-al? (hget sr-z 'w51_s41_vc_alive_mid_early #f))
     (define zvc-fbv (hget sr-z 'w51_s41_vc_premature_fallback_violations 99))
     (define zvc-gr? (hget sr-z 'w51_s41_vc_graduated_by_425 #f))
     (define zvc-gf (hget sr-z 'w51_s41_vc_grad_frame -1))
     (define bat-s (hget sr-p 'w51_s41_battery_cap_samples 0))
     (define bat-v (hget sr-p 'w51_s41_p_excess_battery_violations 99))
     (define bat-sv (hget sr-p 'w51_s41_p_sav_battery_violations 99))
     (define gas-rc (hget sr-p 'w51_s41_gas_refill_cmds 0))
     (define gas-pk (hget sr-p 'w51_s41_peak_gas_harvesters 0))
     (define gas-dv (hget sr-p 'w51_s41_depleted_gas_violations 99))
     (define gh-s (hget sr-t 'w51_s41_t_ghost_samples 0))
     (define gh-sv (hget sr-t 'w51_s41_t_sav_ghost_violations 99))
     (chk! 'w51_p0_1_universal_430_2b_36w_1st_upgrade_bay_and_weapons_first_across_pzt
           (and (>= p-bay 1) p-w1? (= p-av 0)
                (>= z-bay 1) z-w1? (= z-av 0)
                (>= t-bay 1) t-w1? (= t-av 0) fp-ok?)
           (format "P=(bay:~a wep1:~a arm_v:~a) Z=(bay:~a wep1:~a arm_v:~a) T=(bay:~a wep1:~a arm_v:~a) fp=~a"
                   p-bay p-w1? p-av z-bay z-w1? z-av t-bay t-w1? t-av fp-ok?))
     (chk! 'w51_p1_4_vc_protoss_zerg_alive_then_bailout_by_415_and_low_gw_battery_cap
           (and pvc-al? (= pvc-fbv 0) pvc-gr?
                zvc-al? (= zvc-fbv 0) zvc-gr?
                (>= bat-s 4) (= bat-v 0) (= bat-sv 0) fp-ok?)
           (format "Pvc=(alive:~a fb_v:~a grad:~a f=~a) Zvc=(alive:~a fb_v:~a grad:~a f=~a) bat=(s:~a ex_v:~a sav_v:~a) fp=~a"
                   pvc-al? pvc-fbv pvc-gr? pvc-gf zvc-al? zvc-fbv zvc-gr? zvc-gf bat-s bat-v bat-sv fp-ok?))
     (chk! 'w51_p1_3_zero_gas_freeze_refill_non_depleted_only_and_p1_5_zero_sav_ghost
           (and (>= gas-rc 1) (>= gas-pk 3) (= gas-dv 0)
                (>= gh-s 4) (= gh-sv 0) fp-ok?)
           (format "gas=(refill:~a peak_h:~a depl_v:~a) ghost=(s:~a sav_v:~a) fp=~a"
                   gas-rc gas-pk gas-dv gh-s gh-sv fp-ok?))]

    [(w51_mixed_anti_pf_tank_sentry_gs_ht_storm_robo_waste_and_biotank_sync)
     (define sr-z (first subruns))
     (define sr-p (second subruns))
     (define sr-t (third subruns))
     (define fp-ok?
       (and (hget (hget sr-z 'fairplay (hasheq)) 'strict_wire_pass #f)
            (hget (hget sr-p 'fairplay (hasheq)) 'strict_wire_pass #f)
            (hget (hget sr-t 'fairplay (hasheq)) 'strict_wire_pass #f)))
     (define pf-g (hget sr-z 'w51_s42_pf_guard_samples 0))
     (define pf-v (hget sr-z 'w51_s42_pf_suicide_violations 99))
     (define tk-g (hget sr-z 'w51_s42_tank_guard_samples 0))
     (define tk-v (hget sr-z 'w51_s42_tank_suicide_violations 99))
     (define bn-s (hget sr-z 'w51_s42_bane_mix_samples 0))
     (define bn-p (hget sr-z 'w51_s42_bane_share_peak 1.0))
     (define bn-m (hget sr-z 'w51_s42_bane_morphs 99))
     (define gs-c (hget sr-p 'w51_s42_sentry_gs_casts 0))
     (define gs-v (hget sr-p 'w51_s42_sentry_halluc_or_ff_before_gs 99))
     (define ht-s (hget sr-p 'w51_s42_ht_storm_casts 0))
     (define ht-v (hget sr-p 'w51_s42_ht_fb_or_archon_before_storm 99))
     (define rb-pv (hget sr-p 'w51_s42_excess_prism_violations 99))
     (define rb-ov (hget sr-p 'w51_s42_excess_observer_violations 99))
     (define rb-cc (hget sr-p 'w51_s42_robo_combat_cmds 0))
     (define bt-s (hget sr-t 'w51_s42_biotank_tether_samples 0))
     (define bt-v (hget sr-t 'w51_s42_biotank_overextend_violations 99))
     (chk! 'w51_p0_2_mixed_ground_anti_pf_and_ge3_tank_guard_plus_zerg_bane_decay_vs_6_tanks
           (and (>= pf-g 4) (= pf-v 0) (>= tk-g 4) (= tk-v 0)
                (>= bn-s 4) (<= bn-p 0.14) (<= bn-m 1) fp-ok?)
           (format "pf=(g:~a v:~a) tank=(g:~a v:~a) bane=(s:~a peak_sh:~a morphs:~a) fp=~a"
                   pf-g pf-v tk-g tk-v bn-s bn-p bn-m fp-ok?))
     (chk! 'w51_p1_3_sentry_75e_gs_priority_ht_10_5t_storm_ahead_of_fb_archon_and_robo_waste_cap
           (and (>= gs-c 1) (= gs-v 0) (>= ht-s 1) (= ht-v 0)
                (= rb-pv 0) (= rb-ov 0) (>= rb-cc 1) fp-ok?)
           (format "sentry=(gs:~a pre_v:~a) ht=(storm:~a pre_v:~a) robo=(prism_v:~a obs_v:~a combat:~a) fp=~a"
                   gs-c gs-v ht-s ht-v rb-pv rb-ov rb-cc fp-ok?))
     (chk! 'w51_p1_5_terran_biotank_push_sync_tethers_bio_within_10_5t_of_tank_umbrella
           (and (>= bt-s 4) (= bt-v 0) fp-ok?)
           (format "biotank=(tether_s:~a overextend_v:~a) fp=~a"
                   bt-s bt-v fp-ok?))])

  (define ordered (reverse checks))
  (define passed? (andmap (lambda (c) (hget c 'passed #f)) ordered))
  (hasheq 'scenario_id (symbol->string scenario-id)
          'passed passed?
          'checks_total (length ordered)
          'checks_passed (count (lambda (c) (hget c 'passed #f)) ordered)
          'checks ordered
          'subruns subruns))

(define (run-canary-scenario scenario-id #:dt-frames [dt-frames CANARY-DEFAULT-DT-FRAMES])
  (define specs (scenario-subrun-specs scenario-id))
  (define subruns
    (for/list ([sp (in-list specs)])
      (run-canary-subrun (first sp) (second sp) (third sp) (fourth sp) (fifth sp)
                         #:dt-frames dt-frames)))
  (evaluate-scenario-checks scenario-id subruns))

(define CANARY-WORKER-POOL-SIZE 2)

(define (canary-place-worker pch)
  (let loop ()
    (define msg (place-channel-get pch))
    (cond
      [(eq? msg 'done) (void)]
      [(eq? msg 'ping)
       (place-channel-put pch 'pong)
       (loop)]
      [else
       (with-handlers ([exn:fail?
                        (lambda (e)
                          (place-channel-put pch (cons 'error (exn-message e))))])
         (match-define (list scen-id sub-id race erace horizon-sec dt-frames) msg)
         (define res (run-canary-subrun scen-id sub-id race erace horizon-sec #:dt-frames dt-frames))
         (place-channel-put pch (jsexpr->string res)))
       (loop)])))

(define (run-closed-loop-canary-suite
         #:scenarios [scenarios CANONICAL-CANARY6-SCENARIOS]
         #:dt-frames [dt-frames CANARY-DEFAULT-DT-FRAMES]
         #:parallel? [parallel? #t])
  (define t0 (current-inexact-monotonic-milliseconds))
  (define all-specs
    (apply append (map scenario-subrun-specs scenarios)))
  (define subrun-by-id (make-hasheq))
  (cond
    [(and parallel? (place-enabled?) (> (length all-specs) 1))
     (define (perf-benchmark-subrun? sp)
       (memq (second sp)
             '(pvz_poolfirst_and_8base_prism_perf
               zerg_213tumor_perf_broodlord_causticspray_pbomb)))
     (define-values (perf-specs par-specs)
       (partition perf-benchmark-subrun? all-specs))
     (define max-workers (min CANARY-WORKER-POOL-SIZE (max 1 (length par-specs))))
     (define pending par-specs)
     (define active (make-hasheq))
     (define (spawn-next!)
       (when (and (pair? pending) (< (hash-count active) max-workers))
         (define sp (car pending))
         (set! pending (cdr pending))
         (define p (dynamic-place SELF-MODULE-PATH 'canary-place-worker))
         (place-channel-put p 'ping)
         (place-channel-get p)
         (hash-set! active p (second sp))
         (place-channel-put p (append sp (list dt-frames)))
         (spawn-next!)))
     (spawn-next!)
     (let drain ()
       (when (> (hash-count active) 0)
         (define done-pr
           (apply sync
                  (for/list ([(p sid) (in-hash active)])
                    (handle-evt p (lambda (raw) (list p sid raw))))))
         (match-define (list p sid raw) done-pr)
         (hash-remove! active p)
         (place-channel-put p 'done)
         (place-wait p)
         (when (and (pair? raw) (eq? (car raw) 'error))
           (for ([(wp _) (in-hash active)])
             (place-channel-put wp 'done))
           (error 'run-closed-loop-canary-suite "Worker place failed on ~a: ~a" sid (cdr raw)))
         (hash-set! subrun-by-id sid (string->jsexpr raw))
         (spawn-next!)
         (drain)))
     (for ([sp (in-list perf-specs)])
       (hash-set! subrun-by-id
                  (second sp)
                  (run-canary-subrun (first sp) (second sp) (third sp) (fourth sp) (fifth sp)
                                     #:dt-frames dt-frames)))]
    [else
     (for ([sp (in-list all-specs)])
       (hash-set! subrun-by-id
                  (second sp)
                  (run-canary-subrun (first sp) (second sp) (third sp) (fourth sp) (fifth sp)
                                     #:dt-frames dt-frames)))])

  (define scen-reports
    (for/list ([sc (in-list scenarios)])
      (define specs (scenario-subrun-specs sc))
      (define srs (for/list ([sp (in-list specs)]) (hash-ref subrun-by-id (second sp))))
      (evaluate-scenario-checks sc srs)))

  (define elapsed-ms (round2 (- (current-inexact-monotonic-milliseconds) t0)))
  (define n-pass (count (lambda (r) (hget r 'passed #f)) scen-reports))
  (define tot-checks (for/sum ([r (in-list scen-reports)]) (hget r 'checks_total 0)))
  (define pass-checks (for/sum ([r (in-list scen-reports)]) (hget r 'checks_passed 0)))
  (hasheq 'suite "closed_loop_canary42"
          'dt_frames dt-frames
          'elapsed_ms elapsed-ms
          'scenarios_run (length scen-reports)
          'scenarios_passed n-pass
          'scenarios_failed (- (length scen-reports) n-pass)
          'checks_total tot-checks
          'checks_passed pass-checks
          'checks_failed (- tot-checks pass-checks)
          'passed (= n-pass (length scen-reports))
          'scenarios scen-reports))

(define (format-canary-suite-report rep)
  (define out (open-output-string))
  (fprintf out "=== CLOSED-LOOP CANARY-42 RUNTIME & FAIRPLAY AUDIT (~a ms, dt=~af) ===\n"
           (hget rep 'elapsed_ms 0.0)
           (hget rep 'dt_frames CANARY-DEFAULT-DT-FRAMES))
  (fprintf out "Scenarios Passed: ~a / ~a | Checks Passed: ~a / ~a\n\n"
           (hget rep 'scenarios_passed 0)
           (hget rep 'scenarios_run 0)
           (hget rep 'checks_passed 0)
           (hget rep 'checks_total 0))
  (for ([sc (in-list (hget rep 'scenarios '()))])
    (fprintf out "[~a] ~a (~a/~a checks)\n"
             (if (hget sc 'passed #f) "PASS" "FAIL")
             (hget sc 'scenario_id "unknown")
             (hget sc 'checks_passed 0)
             (hget sc 'checks_total 0))
    (for ([c (in-list (hget sc 'checks '()))])
      (fprintf out "  ~a ~a: ~a\n"
               (if (hget c 'passed #f) "OK  " "FAIL")
               (hget c 'check "?")
               (hget c 'detail ""))))
  (get-output-string out))

;; =============================================================================
;; 12. CLI Entrypoint
;; =============================================================================

(module+ main
  (define json-out-path #f)
  (define scenarios-arg #f)
  (define dt-frames CANARY-DEFAULT-DT-FRAMES)
  (define parallel? #t)
  (define strict-exit? #f)

  (command-line
   #:program "closed-loop-canary-sim"
   #:once-each
   [("--json") p "Write structured JSON report to path"
               (set! json-out-path p)]
   [("--scenarios") s "Comma-separated scenario IDs"
                    (set! scenarios-arg s)]
   [("--dt-frames") df "Simulation step interval in Faster frames (default: 8)"
                    (set! dt-frames (max 1 (exact-round (or (string->number df) 8))))]
   [("--sequential") "Run subruns sequentially without racket/place"
                     (set! parallel? #f)]
   [("--strict") "Exit with code 1 when any scenario check fails"
                 (set! strict-exit? #t)])

  (define scen-list
    (if scenarios-arg
        (for/list ([tok (in-list (string-split scenarios-arg #rx"[, ]+"))]
                   #:when (not (string=? (string-trim tok) "")))
          (string->symbol (string-trim tok)))
        CANONICAL-CANARY6-SCENARIOS))

  (define rep
    (run-closed-loop-canary-suite
     #:scenarios scen-list
     #:dt-frames dt-frames
     #:parallel? parallel?))

  (display (format-canary-suite-report rep))
  (flush-output)

  (when json-out-path
    (define out-p (string->path json-out-path))
    (define parent-d (path-only out-p))
    (when parent-d
      (make-directory* parent-d))
    (call-with-output-file out-p
      (lambda (out)
        (write-json rep out)
        (newline out))
      #:exists 'replace))

  (when (and strict-exit? (not (hget rep 'passed #f)))
    (exit 1)))
