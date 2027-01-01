"""Unit tests for tools/eval-loop/pro_macro_extract.py."""

from __future__ import annotations

import gzip
import json
import sys
import tempfile
import unittest
from pathlib import Path

import numpy as np

HERE = Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

import pro_macro_extract as PME


def _synthetic_game(sha: str, split_name: str, with_cloak: bool = True) -> dict:
    units = {
        "1": [1, 0, "Nexus", 30.0, 30.0, None, []],
        "2": [2, 0, "CommandCenter", 150.0, 150.0, None, []],
        # Own workers & tech
        "10": [1, 0, "Probe", 32.0, 30.0, None, []],
        "11": [1, 500, "Gateway", 36.0, 30.0, None, []],
        "12": [1, 1800, "Nexus", 42.0, 38.0, None, []],  # expands around 1800
        "13": [1, 2500, "RoboticsFacility", 38.0, 34.0, None, []],
        "14": [1, 3100, "Observer", 40.0, 34.0, None, []],
        "15": [1, 1500, "Stalker", 40.0, 35.0, None, []],
        "16": [1, 1600, "Stalker", 41.0, 35.0, None, []],
        # Enemy units (far away unscouted at first, then scouted at tick 3200)
        "20": [2, 0, "SCV", 148.0, 150.0, None, []],
        "21": [2, 1900, "CommandCenter", 140.0, 145.0, None, []],
        "22": [2, 2200, "Starport", 152.0, 148.0, None, []],
        "23": [2, 2900, "Banshee", 152.0, 148.0, None, []],
    }
    if not with_cloak:
        del units["22"]
        del units["23"]
    # Observer (tag 14) scouts near enemy Starport/Banshee at tick 3600 (NOT before!)
    positions = [
        [2000, 15, 42.0, 36.0],
        [3600, 14, 150.0, 148.0],
        [3600, 23, 152.0, 148.0],
    ]
    return {
        "sha": sha,
        "sides": [[1, "PvT", split_name, 4480], [2, "TvP", split_name, 4480]],
        "units": units,
        "positions": positions,
    }


class TestProMacroExtract(unittest.TestCase):
    def test_feature_schema_fog_of_war_and_split_isolation(self) -> None:
        self.assertEqual(len(PME.MACRO_FEATURE_NAMES), 48)
        self.assertEqual(len(PME.POSTURE_NAMES), 5)
        self.assertEqual(len(PME.INTENT_NAMES), 7)

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            sha_tr = "a" * 64
            sha_va = "b" * 64
            sha_te = "c" * 64
            sha_re = "d" * 64

            splits_p = root / "splits.json"
            splits_p.write_text(
                json.dumps({sha_tr: "train", sha_va: "validation", sha_te: "test", sha_re: "train"}),
                encoding="utf-8",
            )
            ec_p = root / "ec.json"
            ec_p.write_text(
                json.dumps({"scenarios": [{"id": "res-1", "origin_match_id": sha_re}]}),
                encoding="utf-8",
            )
            battles_p = root / "battles.json"
            battles_p.write_text(
                json.dumps([{"sha": sha_tr, "side": 1, "result": "win"}]),
                encoding="utf-8",
            )
            orders_p = root / "orders.gz"
            with gzip.open(orders_p, "wt", encoding="utf-8") as fh:
                for sha, sp in ((sha_tr, "train"), (sha_va, "validation"), (sha_te, "test"), (sha_re, "train")):
                    fh.write(json.dumps(_synthetic_game(sha, sp, with_cloak=(sha != sha_va))) + "\n")

            out_npz = root / "macro.npz"
            summary_p = root / "macro_summary.json"
            summary = PME.build_macro_dataset(
                orders_p,
                battles_p,
                splits_p,
                ec_p,
                None,
                out_npz,
                summary_out=summary_p,
                max_aiarena_replays=0,
            )
            # Only train (sha_tr) and validation (sha_va) parsed; test & reserved excluded!
            self.assertEqual(summary["pro_games_parsed"], 2)
            self.assertEqual(summary["pro_train_games"], 1)
            self.assertEqual(summary["pro_val_games"], 1)
            self.assertTrue(summary["finite_check"])

            data = np.load(out_npz)
            X = data["X"]
            y_threats = data["y_threats"]
            y_intent = data["y_intent"]
            done = data["done"]
            next_idx = data["next_idx"]
            split = data["split"]

            self.assertEqual(X.shape[1], 48)
            self.assertGreater(int((split == 0).sum()), 0)
            self.assertGreater(int((split == 1).sum()), 0)
            # Check fog-of-war honesty on train P1 perspective (first episode):
            # At tick 2240 (index 19), enemy Starport/Banshee exist in replay (privileged ROA-Star threat=1),
            # while P1 has NOT scouted yet (seen_cloak_burrow_flag col 31 == 0.0)!
            seen_cloak_col = PME.MACRO_FEATURE_NAMES.index("seen_cloak_burrow_flag")
            self.assertEqual(float(X[19, seen_cloak_col]), 0.0)
            self.assertEqual(float(y_threats[19, 0]), 1.0)  # privileged cloak threat active!
            self.assertEqual(float(y_threats[19, 1]), 1.0)  # privileged air threat active!
            # After Observer scouts at tick 3600 (e.g. index 33 -> tick 3808), seen_cloak becomes 1.0!
            self.assertEqual(float(X[33, seen_cloak_col]), 1.0)
            # Verify EXPAND_ECON (0) and DETECTION_PREP (3) labels appear cleanly
            self.assertIn(0, set(y_intent.tolist()))
            self.assertIn(3, set(y_intent.tolist()))
            # Verify next_idx never crosses episode terminal boundary
            for idx in np.where(done)[0]:
                self.assertEqual(int(next_idx[idx]), int(idx))

    def test_aiarena_split_determinism(self) -> None:
        s1 = PME._aiarena_split_id("QueenBot", False)
        s2 = PME._aiarena_split_id("queenbot ", False)
        self.assertEqual(s1, s2)
        self.assertEqual(PME._aiarena_split_id("AnyBot", True), 1)

    def test_tristate_natural_scouting_signal(self) -> None:
        nat_col = PME.MACRO_FEATURE_NAMES.index("seen_nat_by_3m_flag")

        # Case 1: 1-base opponent, scout arrives at enemy natural zone (25t from opp main) at tick 3800 (> 2:45).
        units_1base = [
            (1, 1, 0, None, "Nexus", 30.0, 30.0, []),
            (2, 2, 0, None, "CommandCenter", 150.0, 150.0, []),
            (10, 1, 0, None, "Probe", 32.0, 30.0, []),
        ]
        # Probe stays at home until tick 3800, then visits (130, 130) (~28.3t from enemy main <= 34.0)
        X1, _, _, _, _, _ = PME._extract_perspective_rows(
            units=units_1base,
            pos_ticks_by_tag={10: [0, 3800]},
            pos_xy_by_tag={10: [(32.0, 30.0), (130.0, 130.0)]},
            econ_by_side={},
            upgrades_by_side={},
            our_side=1,
            matchup="PvT",
            outcome=1.0,
            opp_posture_idx=0,
            is_rush_profile=False,
            end_tick=4480,
        )
        # Before scouting (tick 3696 -> idx 32): unscouted == 0.0
        self.assertEqual(float(X1[32, nat_col]), 0.0)
        # After scouting empty natural zone past 2:45 (tick 3808 -> idx 33): confirmed absent == -1.0
        self.assertEqual(float(X1[33, nat_col]), -1.0)

        # Case 2: 2-base opponent, scout sees ONLY enemy natural (126, 136, dist ~27.8t from main) at tick 3500
        # without ever seeing the enemy main TownHall -> must still flip to +1.0!
        units_2base = [
            (1, 1, 0, None, "Nexus", 30.0, 30.0, []),
            (2, 2, 0, None, "CommandCenter", 150.0, 150.0, []),
            (3, 2, 2200, None, "CommandCenter", 126.0, 136.0, []),
            (10, 1, 0, None, "Probe", 32.0, 30.0, []),
        ]
        X2, _, _, _, _, _ = PME._extract_perspective_rows(
            units=units_2base,
            pos_ticks_by_tag={10: [0, 3500]},
            pos_xy_by_tag={10: [(32.0, 30.0), (124.0, 136.0)]},
            econ_by_side={},
            upgrades_by_side={},
            our_side=1,
            matchup="PvT",
            outcome=1.0,
            opp_posture_idx=1,
            is_rush_profile=False,
            end_tick=4480,
        )
        # Before scouting (tick 3360 -> idx 29): unscouted == 0.0
        self.assertEqual(float(X2[29, nat_col]), 0.0)
        # After scouting natural (tick 3584 -> idx 31): confirmed present == +1.0
        self.assertEqual(float(X2[31, nat_col]), 1.0)
        self.assertEqual(float(X2[-1, nat_col]), 1.0)

    def test_v3_schema_upgrades_endgame_and_tactical_structures(self) -> None:
        self.assertEqual(len(PME.MACRO_FEATURE_NAMES_V3), 60)
        self.assertEqual(len(PME.RESEARCH_NAMES), 7)
        self.assertEqual(len(PME.COMP_COUNTER_NAMES), 8)
        self.assertEqual(len(PME.ENDGAME_INTENT_NAMES), 5)

        # Cosmetic upgrade filtering + tracker spelling parity
        self.assertFalse(PME.is_real_upgrade("GameHeartActive"))
        self.assertFalse(PME.is_real_upgrade("SprayTerran"))
        self.assertFalse(PME.is_real_upgrade("RewardDanceZerg"))
        self.assertTrue(PME.is_real_upgrade("CentrificalHooks"))
        self.assertEqual(PME._research_bucket_for_upgrade("Stimpack"), 0)
        self.assertEqual(PME._research_bucket_for_upgrade("TerranInfantryWeaponsLevel1"), 1)
        self.assertEqual(PME._research_bucket_for_upgrade("TerranInfantryWeaponsLevel2"), 2)
        self.assertEqual(PME._research_bucket_for_upgrade("PsiStormTech"), 3)
        self.assertEqual(PME._research_bucket_for_upgrade("LiberatorAGRangeUpgrade"), 4)
        self.assertEqual(PME._research_bucket_for_upgrade("ObserverGraviticBooster"), 5)
        self.assertEqual(PME._research_bucket_for_upgrade("BansheeCloak"), 5)
        self.assertEqual(PME._research_bucket_for_upgrade("ChitinousPlating"), 6)

        # Synthetic late-game Terran perspective (supply 196, worker trim, remax, static anchor, Ghost/Viking, SensorTower, Nydus seen)
        units = [
            (1, 1, 0, None, "CommandCenter", 30.0, 30.0, []),
            (2, 2, 0, None, "Hatchery", 150.0, 150.0, []),
            (3, 1, 1500, None, "PlanetaryFortress", 55.0, 45.0, []),
            (4, 1, 2000, None, "SensorTower", 54.0, 44.0, []),
            (5, 1, 2000, None, "MissileTurret", 56.0, 44.0, []),
            # 60 workers initially, 6 die at tick 20500 (simulating late worker trim)
            *[(100 + i, 1, 0, 20500 if i < 6 else None, "SCV", 32.0, 30.0, []) for i in range(60)],
            # Remax barracks + Ghost + Viking + static defense built in [20160, 21504]
            (300, 1, 20400, None, "Barracks", 38.0, 32.0, []),
            (301, 1, 20450, None, "Barracks", 40.0, 32.0, []),
            (302, 1, 20500, None, "MissileTurret", 50.0, 44.0, []),
            (303, 1, 20520, None, "Bunker", 51.0, 44.0, []),
            (304, 1, 20600, None, "Ghost", 42.0, 34.0, []),
            (305, 1, 20650, None, "VikingFighter", 42.0, 36.0, []),
            # Enemy NydusCanal pops near own base at tick 20300 (immediately visible!)
            (400, 2, 20300, None, "NydusCanal", 35.0, 32.0, []),
            (401, 2, 20300, None, "SpineCrawler", 36.0, 33.0, []),
        ]
        econ = {
            1: [
                (0, 50.0, 0.0, 600.0, 0.0, 12.0, 15.0),
                (20160, 2400.0, 900.0, 2000.0, 600.0, 196.0, 200.0),
            ],
        }
        upgs = {
            1: [
                (0, "GameHeartActive"),
                (20500, "TerranInfantryWeaponsLevel3"),
                (20600, "PersonalCloaking"),
            ],
        }
        res = PME._extract_perspective_rows(
            units=units,
            pos_ticks_by_tag={},
            pos_xy_by_tag={},
            econ_by_side=econ,
            upgrades_by_side={},
            our_side=1,
            matchup="TvZ",
            outcome=1.0,
            opp_posture_idx=2,
            is_rush_profile=False,
            end_tick=21840,
            upgrade_events_by_side=upgs,
            mineral_born_total=100,
            mineral_died_ticks=[10000 + i * 200 for i in range(40)],
            schema_version=3,
        )
        X, _, _, _, _, _, y_res, y_res_v, y_comp, y_comp_m, y_eg, y_eg_m, sw = res
        self.assertEqual(X.shape[1], 60)
        # Index at tick 20384 (= 182 * 112 -> idx 181)
        idx = (20384 // PME.STEP_LOOPS) - 1
        # Maxed >= 190 fix: floating_minerals_flag (44) and idle_prod_frac (46) must be 0.0!
        self.assertEqual(float(X[idx, PME.MACRO_FEATURE_NAMES_V3.index("floating_minerals_flag")]), 0.0)
        self.assertEqual(float(X[idx, PME.MACRO_FEATURE_NAMES_V3.index("idle_prod_frac")]), 0.0)
        # Map remaining resources: 40 of 100 depleted by tick 17800 -> 0.60
        self.assertAlmostEqual(float(X[idx, PME.MACRO_FEATURE_NAMES_V3.index("map_remaining_res_ratio")]), 0.60, places=3)
        # Tactical structures/transit slots 56..59 active
        self.assertGreater(float(X[idx, PME.MACRO_FEATURE_NAMES_V3.index("own_ground_sustain_static")]), 0.0)
        self.assertGreater(float(X[idx, PME.MACRO_FEATURE_NAMES_V3.index("own_aa_radar_static")]), 0.0)
        self.assertGreater(float(X[idx, PME.MACRO_FEATURE_NAMES_V3.index("seen_enemy_static_fort")]), 0.0)
        self.assertEqual(float(X[idx, PME.MACRO_FEATURE_NAMES_V3.index("seen_enemy_transit_tech")]), 1.0)
        # Heads: research atk_arm_2_3 (2) and detect/cloak (5) triggered, cosmetic ignored
        self.assertTrue(bool(y_res_v[idx]))
        self.assertEqual(float(y_res[idx, 2]), 1.0)
        self.assertEqual(float(y_res[idx, 5]), 1.0)
        # Terran race comp mask: slots 0,1,2 True, 3..7 False; Ghost (0) and Viking (1) triggered
        self.assertEqual(y_comp_m[idx].tolist(), [True, True, True, False, False, False, False, False])
        self.assertEqual(float(y_comp[idx, 0]), 1.0)
        self.assertEqual(float(y_comp[idx, 1]), 1.0)
        # Endgame mask + intents (TRIM_WORKERS=0, REMAX_INFRA=1, STATIC_ANCHOR=2) + sample_weight 2.5
        self.assertTrue(bool(y_eg_m[idx]))
        self.assertEqual(float(y_eg[idx, 0]), 1.0)
        self.assertEqual(float(y_eg[idx, 1]), 1.0)
        self.assertEqual(float(y_eg[idx, 2]), 1.0)
        self.assertAlmostEqual(float(sw[idx]), 2.5, places=4)

    def test_v4_schema_intel_freshness_eco_targets_and_enemy_comp(self) -> None:
        self.assertEqual(len(PME.MACRO_FEATURE_NAMES_V4), 74)
        self.assertEqual(len(PME.COMP_COUNTER_NAMES_V4), 17)
        self.assertEqual(len(PME.INTEL_NAMES), 8)
        self.assertEqual(len(PME.ECO_TARGET_NAMES), 4)

        # Terran vs Protoss: own main mined out at tick 5000, natural still active, 3 Refineries,
        # 2 Orbitals + 1 PF, info Scanner Sweep onto dark enemy main at tick 5600, SensorTower built at 5700,
        # Liberator + Raven built in 90s window, seen enemy Carrier + Stalkers, plus spotter Depot > 18t.
        mineral_patches = [
            *[(28.0 + 0.5 * i, 28.0, 5000) for i in range(6)],     # own main mined out at 5000
            *[(54.0 + 0.5 * i, 35.0, None) for i in range(6)],     # own natural active
            *[(124.0 + 0.5 * i, 144.0, None) for i in range(6)],   # opp natural
            *[(148.0 + 0.5 * i, 148.0, None) for i in range(6)],   # opp main
        ]
        units = [
            (1, 1, 0, None, "OrbitalCommand", 30.0, 30.0, []),
            (2, 1, 1500, None, "OrbitalCommand", 55.0, 35.0, []),
            (3, 1, 3000, None, "PlanetaryFortress", 75.0, 45.0, []),
            (4, 1, 800, None, "Refinery", 28.0, 32.0, []),
            (5, 1, 1600, None, "Refinery", 53.0, 37.0, []),
            (6, 1, 3200, None, "Refinery", 73.0, 47.0, []),
            (7, 1, 5700, None, "SensorTower", 72.0, 50.0, []),
            (8, 1, 5750, None, "SupplyDepot", 100.0, 80.0, []),  # perimeter spotter depot > 18t from halls
            (9, 1, 5900, None, "Liberator", 35.0, 35.0, []),
            (10, 1, 6000, None, "Raven", 35.0, 36.0, []),
            *[(100 + i, 1, 0, None, "SCV", 54.0, 35.0, []) for i in range(50)],
            # Enemy main + Carriers & Stalkers visible at tick 5600 via Scanner Sweep!
            (200, 2, 0, None, "Nexus", 150.0, 150.0, []),
            (201, 2, 2000, None, "Nexus", 125.0, 145.0, []),
            (202, 2, 4000, None, "Carrier", 148.0, 148.0, []),
            (203, 2, 4000, None, "Carrier", 149.0, 148.0, []),
            (204, 2, 4000, None, "Stalker", 147.0, 148.0, []),
        ]
        recon_cmds = {1: [(5600, "Scanner Sweep", 150.0, 150.0)], 2: []}
        res = PME._extract_perspective_rows(
            units=units,
            pos_ticks_by_tag={},
            pos_xy_by_tag={},
            econ_by_side={},
            upgrades_by_side={},
            our_side=1,
            matchup="TvP",
            outcome=1.0,
            opp_posture_idx=2,
            is_rush_profile=False,
            end_tick=6720,
            mineral_born_total=len(mineral_patches),
            mineral_died_ticks=[5000] * 6,
            mineral_patches=mineral_patches,
            recon_cmds_by_side=recon_cmds,
            is_pro_source=True,
            schema_version=4,
        )
        (
            X, _, _, _, _, _,
            _, _, y_comp, y_comp_m, _, _, _,
            y_intel, y_intel_m, y_eco, y_eco_m,
        ) = res
        self.assertEqual(X.shape[1], 74)
        self.assertEqual(y_comp.shape[1], 17)
        self.assertEqual(y_intel.shape[1], 8)
        self.assertEqual(y_eco.shape[1], 4)
        self.assertTrue(np.isfinite(X).all())
        self.assertTrue(np.isfinite(y_eco).all())

        # Before scan (tick 5376 -> idx 47): enemy_main_freshness == 0.0, orbital_info_scan (0) == 1.0,
        # sensor_tower_or_raven_vision (4) == 1.0, vision_perimeter_spread (7) == 1.0!
        idx_pre = (5376 // PME.STEP_LOOPS) - 1
        c_emf = PME.MACRO_FEATURE_NAMES_V4.index("enemy_main_freshness")
        c_depl = PME.MACRO_FEATURE_NAMES_V4.index("depleted_bases_frac")
        c_cap = PME.MACRO_FEATURE_NAMES_V4.index("seen_enemy_capital_air_frac")
        self.assertAlmostEqual(float(X[idx_pre, c_emf]), 0.0, places=3)
        self.assertGreater(float(X[idx_pre, c_depl]), 0.25)  # 1 of 3 bases depleted
        self.assertEqual(float(y_intel[idx_pre, 0]), 1.0)    # orbital_info_scan
        self.assertEqual(float(y_intel[idx_pre, 4]), 1.0)    # sensor_tower_or_raven_vision
        self.assertEqual(float(y_intel[idx_pre, 7]), 1.0)    # spotter depot > 18t
        self.assertEqual(float(y_comp[idx_pre, 8]), 1.0)     # liberator
        self.assertEqual(float(y_comp[idx_pre, 10]), 1.0)    # raven
        self.assertTrue(bool(y_comp_m[idx_pre, 8]))
        self.assertFalse(bool(y_comp_m[idx_pre, 14]))        # Zerg lurker masked out for Terran
        self.assertEqual(y_intel_m[idx_pre].tolist(), list(PME.INTEL_RACE_MASKS["T"]))
        self.assertEqual(y_eco_m[idx_pre].tolist(), [True, True, True, True])
        self.assertAlmostEqual(float(y_eco[idx_pre, 1]), 0.50, places=3)  # 50 SCVs / 100

        # Right after scan (tick 5600 -> idx 49): enemy_main_freshness == 1.0 AND seen Carriers populate slot 73!
        idx_scan = (5600 // PME.STEP_LOOPS) - 1
        self.assertAlmostEqual(float(X[idx_scan, c_emf]), 1.0, places=3)
        self.assertGreater(float(X[idx_scan, c_cap]), 0.70)

        # Verify AI Arena source (is_pro_source=False) sets ALL y_intel_mask and y_eco_target_mask to False!
        res_ai = PME._extract_perspective_rows(
            units=units,
            pos_ticks_by_tag={},
            pos_xy_by_tag={},
            econ_by_side={},
            upgrades_by_side={},
            our_side=1,
            matchup="TvP",
            outcome=1.0,
            opp_posture_idx=2,
            is_rush_profile=False,
            end_tick=6720,
            mineral_patches=mineral_patches,
            recon_cmds_by_side=recon_cmds,
            is_pro_source=False,
            schema_version=4,
        )
        self.assertFalse(bool(res_ai[14].any()))  # y_intel_mask all False
        self.assertFalse(bool(res_ai[16].any()))  # y_eco_target_mask all False

    def test_v5_schema_strategy_commit_new_heads_and_stratification(self) -> None:
        self.assertEqual(len(PME.MACRO_FEATURE_NAMES_V5), 90)
        self.assertEqual(len(PME.RESEARCH_NAMES_V5), 8)
        self.assertEqual(len(PME.COMP_COUNTER_NAMES_V5), 25)
        self.assertEqual(len(PME.INTEL_NAMES_V5), 9)
        self.assertEqual(len(PME.STRATEGY_ARCHETYPE_NAMES), 16)
        self.assertEqual(len(PME.MATCHUP_NAMES), 9)

        # Terran mech commitment (3 Factories, 1 Barracks, 1 Starport), Hellion + Cyclone + spotter Depot,
        # vs Protoss Stargate (seen via Scanner Sweep)
        mineral_patches = [
            *[(28.0 + 0.5 * i, 28.0, 5000) for i in range(6)],
            *[(54.0 + 0.5 * i, 35.0, None) for i in range(6)],
            *[(148.0 + 0.5 * i, 148.0, None) for i in range(6)],
        ]
        units = [
            (1, 1, 0, None, "OrbitalCommand", 30.0, 30.0, []),
            (2, 1, 1500, None, "OrbitalCommand", 55.0, 35.0, []),
            (3, 1, 900, None, "Barracks", 34.0, 32.0, []),
            (4, 1, 1400, None, "Factory", 36.0, 32.0, []),
            (5, 1, 2200, None, "Factory", 38.0, 32.0, []),
            (6, 1, 2600, None, "Factory", 40.0, 32.0, []),
            (7, 1, 2800, None, "Starport", 42.0, 32.0, []),
            (8, 1, 5750, None, "SupplyDepot", 100.0, 80.0, []),  # terran_spotter_depot (col 8)
            (9, 1, 5900, None, "Hellion", 38.0, 35.0, []),
            (10, 1, 5950, None, "Cyclone", 38.0, 36.0, []),
            (11, 1, 4500, None, "Hellion", 38.0, 37.0, []),
            (12, 1, 4600, None, "Hellion", 39.0, 37.0, []),
            (13, 1, 4700, None, "SiegeTank", 40.0, 37.0, []),
            (14, 1, 4800, None, "SiegeTank", 41.0, 37.0, []),
            *[(100 + i, 1, 0, None, "SCV", 54.0, 35.0, []) for i in range(44)],
            (200, 2, 0, None, "Nexus", 150.0, 150.0, []),
            (201, 2, 2400, None, "Stargate", 148.0, 149.0, []),
            (202, 2, 3200, None, "Phoenix", 149.0, 149.0, []),
        ]
        recon_cmds = {1: [(5600, "Scanner Sweep", 150.0, 150.0)], 2: []}
        res = PME._extract_perspective_rows(
            units=units,
            pos_ticks_by_tag={},
            pos_xy_by_tag={},
            econ_by_side={},
            upgrades_by_side={},
            our_side=1,
            matchup="TvP",
            outcome=1.0,
            opp_posture_idx=2,
            is_rush_profile=False,
            end_tick=6720,
            upgrade_events_by_side={1: [(5800, "HighCapacityBarrels")]},
            mineral_born_total=len(mineral_patches),
            mineral_died_ticks=[5000] * 6,
            mineral_patches=mineral_patches,
            recon_cmds_by_side=recon_cmds,
            is_pro_source=True,
            schema_version=5,
        )
        self.assertEqual(len(res), 23)
        X = res[0]
        y_comp = res[8]
        y_comp_m = res[9]
        y_intel = res[13]
        y_intel_m = res[14]
        y_res_m = res[17]
        ticks = res[18]
        mu_id = res[19]
        own_st = res[20]
        milestones = res[22]

        self.assertEqual(X.shape[1], 90)
        self.assertEqual(y_comp.shape[1], 25)
        self.assertEqual(y_intel.shape[1], 9)
        self.assertEqual(y_res_m.shape[1], 8)
        self.assertTrue(np.isfinite(X).all())
        self.assertEqual(int(mu_id[0]), PME.MATCHUP_TO_IDX["TvP"])
        self.assertEqual(int(own_st[0]), PME.STRATEGY_TO_IDX["Mech"])

        idx_pre = (5376 // PME.STEP_LOOPS) - 1
        idx_scan = (5600 // PME.STEP_LOOPS) - 1
        # Mech commitment dominates bio rax frac
        c_bio = PME.MACRO_FEATURE_NAMES_V5.index("own_bio_rax_frac")
        c_mech = PME.MACRO_FEATURE_NAMES_V5.index("own_mech_fac_frac")
        c_e_air = PME.MACRO_FEATURE_NAMES_V5.index("seen_opp_air_or_sg_commit")
        c_er_k = PME.MACRO_FEATURE_NAMES_V5.index("enemy_race_known_flag")
        c_pms = PME.MACRO_FEATURE_NAMES_V5.index("phase_norm_main_staleness")
        self.assertGreater(float(X[idx_pre, c_mech]), float(X[idx_pre, c_bio]))
        self.assertEqual(float(X[idx_pre, c_er_k]), 1.0)
        self.assertGreater(float(X[idx_pre, c_pms]), 0.90)
        self.assertEqual(float(X[idx_pre, c_e_air]), 0.0)
        # After scan sees Stargate + Phoenix, seen_opp_air_or_sg_commit flips to 1.0 and staleness drops to 0.0
        self.assertEqual(float(X[idx_scan, c_e_air]), 1.0)
        self.assertAlmostEqual(float(X[idx_scan, c_pms]), 0.0, places=3)
        # New heads: hellion (17) & cyclone (18) active, terran_spotter_depot (8) active, overlord_speed (7) masked False for Terran!
        self.assertEqual(float(y_comp[idx_pre, 17]), 1.0)
        self.assertEqual(float(y_comp[idx_pre, 18]), 1.0)
        self.assertTrue(bool(y_comp_m[idx_pre, 17]))
        self.assertFalse(bool(y_comp_m[idx_pre, 24]))  # hydralisk masked out for Terran
        self.assertEqual(float(y_intel[idx_pre, 8]), 1.0)
        self.assertTrue(bool(y_intel_m[idx_pre, 8]))
        self.assertFalse(bool(y_res_m[idx_pre, 7]))  # overlord_speed strictly Zerg-only
        self.assertEqual(int(ticks[idx_pre]), 5376)
        self.assertTrue(bool(milestones[idx_pre] & 8))  # at_depleted_main set after tick 5000!

    def test_v6_schema_posture_cliff_fix_intent_recovery_and_features(self) -> None:
        self.assertEqual(len(PME.MACRO_FEATURE_NAMES_V6), 98)

        # 1. PvT 9408L Stargate-into-3rd cliff fix: 3rd Nexus at 9385L vs 9430L MUST BOTH be macro-3base
        def _pvt_sg_units(third_tick: int) -> list:
            return [
                (1, 1, 0, None, "Nexus", 30.0, 30.0, []),
                (2, 1, 2200, None, "Nexus", 45.0, 35.0, []),
                (3, 1, 3500, None, "Stargate", 34.0, 32.0, []),
                (4, 1, 4400, None, "Oracle", 35.0, 32.0, []),
                (5, 1, third_tick, None, "Nexus", 60.0, 40.0, []),
            ]

        u_pre = _pvt_sg_units(9385)
        u_post = _pvt_sg_units(9430)
        # Legacy v5 flipped right at 9408L:
        self.assertEqual(PME._infer_posture(u_pre, 1), PME.POSTURE_TO_IDX["macro-3base"])
        self.assertEqual(PME._infer_posture(u_post, 1), PME.POSTURE_TO_IDX["tech-harass-expand"])
        # v6 removes the cliff while preserving explicit harass_opener signal:
        self.assertEqual(PME._infer_posture_v6(u_pre, 1, "P"), PME.POSTURE_TO_IDX["macro-3base"])
        self.assertEqual(PME._infer_posture_v6(u_post, 1, "P"), PME.POSTURE_TO_IDX["macro-3base"])
        self.assertEqual(PME._infer_harass_opener(u_post, 1), 1.0)

        # 2. True 2-base timing (heavy combat value, no 3rd by 10752) -> two-base-timing
        u_tbt = [
            (1, 1, 0, None, "Nexus", 30.0, 30.0, []),
            (2, 1, 2200, None, "Nexus", 45.0, 35.0, []),
            *[(10 + i, 1, 5000 + i * 100, None, "Stalker", 45.0, 36.0, []) for i in range(10)],
        ]
        self.assertEqual(PME._infer_posture_v6(u_tbt, 1, "P"), PME.POSTURE_TO_IDX["two-base-timing"])

        # 3. Defensive anti-allin (2+ static def <= 7500, no 3rd by cutoff) -> defensive-anti-allin
        u_def = [
            (1, 1, 0, None, "Nexus", 30.0, 30.0, []),
            (2, 1, 2200, None, "Nexus", 45.0, 35.0, []),
            (3, 1, 4500, None, "ShieldBattery", 46.0, 36.0, []),
            (4, 1, 4800, None, "ShieldBattery", 47.0, 36.0, []),
        ]
        self.assertEqual(PME._infer_posture_v6(u_def, 1, "P"), PME.POSTURE_TO_IDX["defensive-anti-allin"])

        # 4. Pro post-pressure recovery triggers intent==6 (no longer dead!) + 98 finite v6 features
        units_v6 = [
            (1, 1, 0, None, "Nexus", 30.0, 30.0, []),
            (2, 1, 2000, None, "Nexus", 45.0, 35.0, []),
            (3, 1, 1500, None, "Assimilator", 32.0, 28.0, []),
            (4, 1, 1800, None, "Gateway", 36.0, 30.0, []),
            (5, 1, 2500, None, "RoboticsFacility", 38.0, 32.0, []),
            # 4 Probes die at tick 5600 (pressure survived; no enemy at home) -> rebuilds Nexus at tick 6000!
            *[(20 + i, 1, 0, 5600, "Probe", 31.0, 31.0, []) for i in range(4)],
            (30, 1, 6000, None, "Nexus", 60.0, 40.0, []),
            (40, 2, 0, None, "CommandCenter", 150.0, 150.0, []),
            (41, 2, 3000, None, "Banshee", 148.0, 148.0, []),
        ]
        res = PME._extract_perspective_rows(
            units=units_v6,
            pos_ticks_by_tag={},
            pos_xy_by_tag={},
            econ_by_side={1: [(5712, 400.0, 600.0, 900.0, 300.0, 90.0, 110.0)]},
            upgrades_by_side={1: [4000, 5000]},
            our_side=1,
            matchup="PvT",
            outcome=1.0,
            opp_posture_idx=PME.POSTURE_TO_IDX["macro-3base"],
            is_rush_profile=False,
            end_tick=7500,
            mineral_born_total=16,
            mineral_died_ticks=[5000] * 8,
            mineral_patches=[(30.0, 30.0, 5000)] * 8 + [(45.0, 35.0, None)] * 8,
            is_pro_source=True,
            schema_version=6,
        )
        self.assertEqual(len(res), 24)
        X = res[0]
        y_intent = res[3]
        y_harass = res[23]
        self.assertEqual(X.shape[1], 98)
        self.assertTrue(np.isfinite(X).all())
        self.assertEqual(float(y_harass[0]), 1.0)  # enemy Banshee <= 8064
        # Tick 5712 (idx = 5712//112 - 1 = 50): 4 workers lost in last 30s, home safe, Nexus built in next 30s -> intent==6!
        idx_rec = (5712 // PME.STEP_LOOPS) - 1
        self.assertEqual(int(y_intent[idx_rec]), 6)
        c_mined = PME.MACRO_FEATURE_NAMES_V6.index("mined_out_bases_count_norm")
        c_gas_r = PME.MACRO_FEATURE_NAMES_V6.index("gas_bank_to_min_ratio")
        self.assertGreater(float(X[idx_rec, c_mined]), 0.0)
        self.assertAlmostEqual(float(X[idx_rec, c_gas_r]), 0.6, places=2)

    def test_v7_schema_prod_capacity_harass_outcomes_and_drone_morph_filter(self) -> None:
        self.assertEqual(len(PME.MACRO_FEATURE_NAMES_V7), 109)
        self.assertEqual(len(PME.ECO_TARGET_NAMES_V7), 7)
        self.assertEqual(PME.ECO_TARGET_RACE_MASKS_V7["T"], (True, True, True, True, True, False, False))
        self.assertEqual(PME.ECO_TARGET_RACE_MASKS_V7["P"], (True, True, True, False, True, False, False))
        self.assertEqual(PME.ECO_TARGET_RACE_MASKS_V7["Z"], (True, True, True, False, False, True, True))

        # Zerg (side 1) vs Terran (side 2): Zerg has 3 mining Hatcheries + 1 in-base macro Hatchery (4 total),
        # 6 Queens, kills 2 visible enemy SCVs + 1 visible enemy CommandCenter + 1 visible Marine at tick 5600,
        # while 1 unseen SCV dies in fog and 1 enemy Drone morph (killer=None) occurs at visible site.
        mineral_patches = [
            *[(30.0, 30.0, None)] * 6,
            *[(55.0, 35.0, None)] * 6,
            *[(75.0, 45.0, None)] * 6,
        ]
        units = [
            (1, 1, 0, None, "Hatchery", 30.0, 30.0, []),
            (2, 1, 1200, None, "Hatchery", 55.0, 35.0, []),
            (3, 1, 2400, None, "Hatchery", 75.0, 45.0, []),
            (4, 1, 3600, None, "Hatchery", 42.0, 12.0, []),  # in-base macro Hatchery (>12t from minerals)
            *[(10 + i, 1, 1500 + i * 200, None, "Queen", 31.0, 31.0, []) for i in range(6)],
            (50, 1, 4500, None, "Zergling", 148.0, 148.0, []),  # raiding unit inside enemy main
            # Enemy main + visible kills by side 1 + fog-hidden death + killer=None morph
            (100, 2, 0, None, "CommandCenter", 150.0, 150.0, []),
            (101, 2, 1800, 5600, "CommandCenter", 149.0, 149.0, []),   # killed visibly by side 1
            (102, 2, 0, 5600, "SCV", 148.5, 148.5, []),                # killed visibly by side 1
            (103, 2, 0, 5600, "SCV", 148.5, 148.5, []),                # killed visibly by side 1
            (104, 2, 0, 5600, "Drone", 148.5, 148.5, []),              # killer=None (morph!) -> excluded
            (105, 2, 0, 5600, "SCV", 10.0, 180.0, []),                 # in fog (unseen!) -> excluded
            (106, 2, 3000, 5600, "SiegeTank", 148.0, 149.0, []),       # killed visibly by side 1 (275 val)
        ]
        death_info = {
            101: (1, 149.0, 149.0),
            102: (1, 148.5, 148.5),
            103: (1, 148.5, 148.5),
            104: (None, 148.5, 148.5),
            105: (1, 10.0, 180.0),
            106: (1, 148.0, 149.0),
        }
        res_z = PME._extract_perspective_rows(
            units=units,
            pos_ticks_by_tag={},
            pos_xy_by_tag={},
            econ_by_side={},
            upgrades_by_side={},
            our_side=1,
            matchup="ZvT",
            outcome=1.0,
            opp_posture_idx=2,
            is_rush_profile=False,
            end_tick=7500,
            mineral_patches=mineral_patches,
            death_info_by_tag=death_info,
            is_pro_source=True,
            schema_version=7,
        )
        X_z, y_eco_z, y_eco_m_z = res_z[0], res_z[15], res_z[16]
        self.assertEqual(X_z.shape[1], 109)
        self.assertEqual(y_eco_z.shape[1], 7)
        self.assertEqual(y_eco_m_z[0].tolist(), [True, True, True, False, False, True, True])
        # Slots 103..108 strictly 0.0 on disk (no oracle future peeking!)
        self.assertTrue(np.all(X_z[:, 103:109] == 0.0))

        idx = (5600 // PME.STEP_LOOPS) - 1
        self.assertAlmostEqual(float(X_z[idx, 98]), 6.0 / 12.0, places=4)
        self.assertAlmostEqual(float(X_z[idx, 99]), 4.0 / 8.0, places=4)
        self.assertAlmostEqual(float(X_z[idx, 100]), 2.0 / 8.0, places=4)       # strictly 2 visible kills
        self.assertAlmostEqual(float(X_z[idx, 101]), 1.0 / 2.0, places=4)       # 1 visible base kill
        self.assertAlmostEqual(float(X_z[idx, 102]), 275.0 / 2000.0, places=4)  # 1 visible SiegeTank kill
        # Zerg 60s-ahead eco targets: 3 mining bases, 4 total Hatcheries, 6 Queens
        self.assertAlmostEqual(float(y_eco_z[idx, 0]), 3.0 / 8.0, places=4)
        self.assertAlmostEqual(float(y_eco_z[idx, 5]), 4.0 / 8.0, places=4)
        self.assertAlmostEqual(float(y_eco_z[idx, 6]), 6.0 / 12.0, places=4)

        # Terran side (2) mask checks target_prod_sites_norm=True and Zerg slots=False
        units_t = [
            *units,
            (200, 2, 1000, None, "Barracks", 145.0, 145.0, []),
            (201, 2, 2000, None, "Factory", 145.0, 143.0, []),
            (202, 2, 2500, None, "Starport", 145.0, 141.0, []),
        ]
        res_t = PME._extract_perspective_rows(
            units=units_t,
            pos_ticks_by_tag={},
            pos_xy_by_tag={},
            econ_by_side={},
            upgrades_by_side={},
            our_side=2,
            matchup="TvZ",
            outcome=-1.0,
            opp_posture_idx=2,
            is_rush_profile=False,
            end_tick=7500,
            mineral_patches=mineral_patches,
            death_info_by_tag=death_info,
            is_pro_source=True,
            schema_version=7,
        )
        y_eco_t, y_eco_m_t = res_t[15], res_t[16]
        self.assertEqual(y_eco_m_t[0].tolist(), [True, True, True, True, True, False, False])
        self.assertAlmostEqual(float(y_eco_t[idx, 4]), 3.0 / 16.0, places=4)


if __name__ == "__main__":
    unittest.main()
