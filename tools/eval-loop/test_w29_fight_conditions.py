"""Unit & end-to-end synthetic tests for W29 fight-conditions schemas (ProCombat v5 & OpsPointer v5)."""

from __future__ import annotations

import hashlib
import json
import sys
import tempfile
import unittest
from pathlib import Path

import numpy as np
import torch

HERE = Path(__file__).resolve().parent
for _p in (HERE, HERE.parent):
    if str(_p) not in sys.path:
        sys.path.insert(0, str(_p))

import map_terrain_cache as MTC
import pro_combat_extract as PCE
import pro_combat_schema as PCS
import pro_ops_extract as POE
import train_pro_combat_v3 as TPC
import train_pro_ops_pointer as TOP


def _synthetic_terrain_64() -> MTC.MapTerrainGrid:
    """64x64 map: high ground y<30 (elev=159), narrow 3-tile ramp y=30..36 x=30..33, low ground y>=36 (143)."""
    h, w = 64, 64
    elev = np.full((h, w), 143, dtype=np.uint8)
    elev[:30, :] = 159
    pathable = np.ones((h, w), dtype=np.uint8)
    pathable[30:36, :] = 0
    pathable[30:36, 30:33] = 1
    for step, y in enumerate(range(30, 36)):
        elev[y, 30:33] = 159 - (step + 1) * 2
    ramp_u8 = MTC.compute_ramp_from_elev_pathable(elev, pathable)
    open_u8 = MTC.compute_openness_u8(pathable)
    return MTC.MapTerrainGrid(elev, pathable, ramp_u8, open_u8, (0, 0, w, h), "syn64")


class TestW29FightConditions(unittest.TestCase):
    def test_pro_combat_v5_feature_extraction_and_fog_purity(self) -> None:
        g = _synthetic_terrain_64()
        creep = MTC.CreepFieldTracker(terrain=g)
        # Mature Zerg Hatchery at low ground (31.5, 42.0) -> covers y=32..52 within r=10t.
        creep.on_unit_born(500, 2, "Hatchery", 31.5, 42.0, tick=0)

        actor = PCE.UnitState(1, 1, 48, 31.5, 26.0, 5000, 5000, None, False)
        ally_l = PCE.UnitState(2, 1, 48, 25.5, 30.0, 5000, 5000, None, False)
        ally_r = PCE.UnitState(3, 1, 48, 37.5, 30.0, 5000, 5000, None, False)
        bunker = PCE.UnitState(4, 1, 24, 31.5, 20.0, 5000, 5000, None, False)
        raven = PCE.UnitState(5, 1, 56, 31.5, 18.0, 5000, 5000, None, False)

        e_low = PCE.UnitState(10, 2, 74, 31.5, 38.0, 5000, 5000, None, False)
        e_dt = PCE.UnitState(11, 2, 76, 31.5, 34.0, 5000, 5000, None, False)
        e_spine = PCE.UnitState(12, 2, 98, 31.5, 35.5, 5000, 5000, None, False)
        e_flank_l = PCE.UnitState(13, 2, 105, 26.5, 26.0, 5000, 5000, None, False)
        e_flank_r = PCE.UnitState(14, 2, 105, 36.5, 26.0, 5000, 5000, None, False)
        # Undetected burrowed Zergling far from Raven (dist from Raven(31.5, 18.0) > 11.0t -> MUST be filtered!)
        e_burrow_hidden = PCE.UnitState(15, 2, 119, 31.5, 36.0, 5000, 5000, None, False)

        completed = {1, 2, 3, 4, 5, 10, 11, 12, 13, 14, 15}
        res = PCE.build_combat_features(
            actor,
            "TvP",
            "T",
            [actor, ally_l, ally_r, bunker, raven],
            [e_low, e_dt, e_spine, e_flank_l, e_flank_r, e_burrow_hidden],
            [(10.0, 10.0)],
            (51.5, 26.0),
            3,
            [0, 0, 0],
            12,
            set(),
            None,
            schema_version=5,
            now_tick=5000,
            terrain=g,
            creep=creep,
            completed_tags=completed,
        )
        self.assertIsNotNone(res)
        af, ek, em, ef, _, _, _, _, slot_tags = res
        self.assertEqual(af.shape, (PCS.ACTOR_FEAT_DIM_V5,))
        self.assertEqual(ef.shape, (PCS.K_ENEMIES, PCS.ENEMY_FEAT_DIM_V5))
        # Undetected burrowed Zergling (tag 15) MUST NOT appear in slot_tags (zero fog leakage)!
        self.assertNotIn(15, slot_tags)
        self.assertEqual(len(slot_tags), 5)

        # Verify exact fight-condition slots matching Rust unit test 1:1.
        self.assertAlmostEqual(float(af[41]), 0.0, places=4)
        self.assertEqual(float(af[50]), 0.0)
        self.assertEqual(float(af[51]), 0.0)
        self.assertGreater(float(af[52]), 0.3)
        self.assertLess(float(af[52]), 0.95)
        self.assertEqual(float(af[53]), 0.0)
        self.assertGreater(float(af[54]), 0.20)
        self.assertGreater(float(af[55]), 0.50)
        self.assertAlmostEqual(float(af[56]), 0.50, places=4)
        self.assertEqual(float(af[57]), 1.0)
        self.assertEqual(float(af[58]), 1.0)
        self.assertEqual(float(af[59]), 1.0)
        self.assertEqual(float(af[60]), 1.0)

        # Verify per-enemy slots [18=elev_delta, 19=cloak_or_burrow].
        dt_slot = slot_tags.index(11)
        low_slot = slot_tags.index(10)
        self.assertEqual(float(ef[dt_slot, 19]), 1.0)
        self.assertAlmostEqual(float(ef[low_slot, 18]), 0.50, places=4)
        self.assertEqual(float(ef[low_slot, 19]), 0.0)

        # Verify actor ON ramp + ON creep at (31.5, 33.0) with nearest enemy on creep.
        ramp_actor = PCE.UnitState(20, 1, 48, 31.5, 33.0, 5000, 5000, None, False)
        res_r = PCE.build_combat_features(
            ramp_actor,
            "TvZ",
            "T",
            [ramp_actor],
            [e_low],
            [(10.0, 10.0)],
            None,
            1,
            [0, 0, 0],
            12,
            set(),
            None,
            schema_version=5,
            now_tick=5000,
            terrain=g,
            creep=creep,
            completed_tags=completed,
        )
        self.assertIsNotNone(res_r)
        af_r = res_r[0]
        self.assertEqual(float(af_r[50]), 1.0)
        self.assertEqual(float(af_r[51]), 1.0)
        self.assertLess(float(af_r[52]), 0.65)
        self.assertEqual(float(af_r[53]), 1.0)
        self.assertEqual(float(af_r[56]), 1.0)

    def test_pro_combat_v5_train_col41_alive_probes_and_golden_export(self) -> None:
        rng = np.random.default_rng(29)
        n = 64
        af = rng.uniform(0.0, 1.0, size=(n, PCS.ACTOR_FEAT_DIM_V5)).astype(np.float32)
        af[:, 37:41] = 0.0  # Stage-2 live-only cols
        af[:, 41] = rng.choice([-0.5, 0.0, 0.5], size=n).astype(np.float32)
        af[:, 50] = (rng.random(n) > 0.5).astype(np.float32)
        af[:, 51] = af[:, 50]
        af[:, 53] = (rng.random(n) > 0.7).astype(np.float32)
        af[:, 59] = (rng.random(n) > 0.7).astype(np.float32)
        af[:, 60] = (rng.random(n) > 0.5).astype(np.float32)

        ef = rng.uniform(0.0, 0.5, size=(n, PCS.K_ENEMIES, PCS.ENEMY_FEAT_DIM_V5)).astype(np.float32)
        ef[:, :, 13:16] = 0.0
        em = np.zeros((n, PCS.K_ENEMIES), dtype=np.float32)
        em[:, :3] = 1.0

        val_data = {
            "race_idx": torch.from_numpy((np.arange(n) % 3).astype(np.int64)),
            "actor_kind_idx": torch.from_numpy(rng.integers(1, 20, size=n, dtype=np.int64)),
            "prev_orders": torch.from_numpy(rng.integers(0, PCS.PREV_VOCAB_SIZE, size=(n, 3), dtype=np.int64)),
            "actor_feats": torch.from_numpy(af),
            "enemy_kind_idx": torch.from_numpy(rng.integers(1, 20, size=(n, PCS.K_ENEMIES), dtype=np.int64)),
            "enemy_mask": torch.from_numpy(em),
            "enemy_feats": torch.from_numpy(ef),
            "ally_kind_idx": torch.from_numpy(rng.integers(1, 20, size=(n, PCS.K_ALLIES), dtype=np.int64)),
            "ally_mask": torch.ones((n, PCS.K_ALLIES), dtype=torch.float32),
            "ally_feats": torch.from_numpy(rng.uniform(0.0, 0.5, size=(n, PCS.K_ALLIES, PCS.ALLY_FEAT_DIM)).astype(np.float32)),
            "action_label": torch.from_numpy((np.arange(n) % PCS.NUM_ACTIONS).astype(np.int64)),
            "target_slot": torch.zeros((n,), dtype=torch.int64),
            "ability_label": torch.full((n,), -1, dtype=torch.int64),
            "weight": torch.ones((n,), dtype=torch.float32),
        }

        torch.manual_seed(29)
        net = TPC.ProCombatV3Net(
            dropout=0.0,
            num_abilities=PCS.NUM_ABILITIES,
            unit_vocab_size=PCS.UNIT_VOCAB_SIZE,
            actor_feat_dim=PCS.ACTOR_FEAT_DIM_V5,
            enemy_feat_dim=PCS.ENEMY_FEAT_DIM_V5,
        )
        net.zero_stage1_live_columns()
        actor_off = PCS.UNIT_EMB_DIM + PCS.PREV_HISTORY_LEN * PCS.PREV_EMB_DIM
        # Stage-2 live cols 37..40 MUST be zeroed; Stage-1 col 41 (high_ground_adv) & cols 50..60 MUST be alive!
        for c in (37, 38, 39, 40):
            self.assertEqual(float(net.fc0.weight[:, actor_off + c].detach().abs().max()), 0.0)
        self.assertGreater(float(net.fc0.weight[:, actor_off + 41].detach().norm()), 0.05)
        self.assertGreater(float(net.fc0.weight[:, actor_off + 50 : actor_off + 61].detach().norm()), 0.2)

        # Counterfactual probes cover ALL 5 required W29 axes + L2 norms.
        probes = TPC.probe_v5_fight_conditions(net, val_data, torch.device("cpu"))
        for key in (
            "creep_zerg_delta_p_fight",
            "creep_non_zerg_delta_p_fight",
            "high_ground_delta_p_fight",
            "open_vs_ramp_delta_p_fight",
            "concave_delta_p_fight",
            "surround_delta_p_retreat",
            "cloak_det_vs_nodet_delta_p_fight",
            "fc0_high_ground_col41_l2",
            "fc0_fight_cond_mean_l2",
        ):
            self.assertIn(key, probes, f"missing v5 probe {key}")
        self.assertGreater(probes["fc0_high_ground_col41_l2"], 0.05)

        cal = {r: {"temp": 1.0, "noop_bias": 0.0, "noop_after_order_bias": 0.0} for r in PCS.RACES}
        bundle = TPC.export_v3_bundle(net, cal, zero_stage1_live=True)
        TPC.validate_v3_bundle(bundle)
        self.assertEqual(bundle["schema"], 5)
        self.assertEqual(bundle["name"], "pro-combat-v5")
        self.assertEqual(bundle["actor_feat_dim"], 61)
        self.assertEqual(bundle["enemy_feat_dim"], 20)
        self.assertEqual(bundle["actor_live_cols"], [37, 38, 39, 40])

        golden = TPC.build_v3_golden_vectors(bundle, val_data)
        self.assertEqual(golden["schema"], 5)
        self.assertLess(golden["pytorch_numpy_max_abs_diff"], 1e-4)
        self.assertGreaterEqual(len(golden["combat_cases"]), 10)

    def test_ops_pointer_v5_extract_and_train_end_to_end(self) -> None:
        g = _synthetic_terrain_64()
        # Synthetic TvZ perspective: own main (16, 16) on high ground (159), enemy main (48, 48) on low ground (143).
        units = [
            (1, 1, 0, None, "CommandCenter", 16.0, 16.0, []),
            (2, 1, 1000, None, "SiegeTankSieged", 18.0, 16.0, []),
            (3, 1, 1000, None, "Marine", 46.0, 46.0, []),  # scouts enemy main -> explores creep & sees Lurker!
            (4, 2, 0, None, "Hatchery", 48.0, 48.0, []),
            (5, 2, 1200, None, "LurkerMPBurrowed", 49.0, 48.0, []),
        ]
        bases = [
            {"x": 16.0, "y": 16.0, "mineral_total": 8, "mineral_died_ticks": [], "geyser_total": 2},
            {"x": 31.0, "y": 28.0, "mineral_total": 8, "mineral_died_ticks": [], "geyser_total": 2},
            {"x": 48.0, "y": 48.0, "mineral_total": 8, "mineral_died_ticks": [], "geyser_total": 2},
        ]
        res = POE._extract_ops_perspective(
            units=units,
            pos_ticks_by_tag={},
            pos_xy_by_tag={},
            econ_by_side={},
            bases=bases,
            watchtowers=[],
            our_side=1,
            matchup="TvZ",
            end_tick=4000,
            terrain=g,
            schema_version=5,
        )
        nf = res[0]
        self.assertGreater(len(nf), 0)
        self.assertEqual(nf.shape[1:], (POE.MAX_NODES, POE.NODE_FEAT_DIM_V5))
        # Last snapshot: node 0=own_main (+0.5 elev above enemy_main node 2, own siege > 0),
        # node 1=near ramp (has_ramp=1), node 2=enemy_main (explored enemy creep > 0, seen Lurker siege > 0).
        last = nf[-1]
        self.assertAlmostEqual(float(last[0, 33] - last[2, 33]), 0.50, places=3)
        self.assertGreater(float(last[0, 37]), 0.15)
        self.assertEqual(float(last[1, 35]), 1.0)
        self.assertGreater(float(last[2, 32]), 0.25)
        self.assertGreater(float(last[2, 36]), 0.15)

        # Synthetic OpsPointer v5 train + export + validation + golden parity check.
        rng = np.random.default_rng(29)
        n_rows = 80
        n_tr = 56
        nf_all = rng.uniform(0.0, 1.0, size=(n_rows, TOP.MAX_NODES, TOP.NODE_FEAT_DIM_V5)).astype(np.float32)
        nm_all = np.zeros((n_rows, TOP.MAX_NODES), dtype=np.float32)
        nm_all[:, :6] = 1.0
        gf_all = rng.uniform(0.0, 1.0, size=(n_rows, TOP.GLOBAL_FEAT_DIM_V5)).astype(np.float32)
        ge_all = rng.uniform(0.0, 1.0, size=(4, TOP.MAX_NODES, TOP.MAX_NODES, TOP.EDGE_FEAT_DIM_V5)).astype(np.float32)
        gid_all = (np.arange(n_rows) % 4).astype(np.int32)
        yt_all = rng.integers(0, 6, size=(n_rows, TOP.NUM_POINTER_TASKS_V5), dtype=np.int64)
        yv_all = np.ones((n_rows, TOP.NUM_POINTER_TASKS_V5), dtype=np.bool_)
        yr_all = rng.integers(0, 3, size=(n_rows,), dtype=np.int64)
        yrv_all = np.ones((n_rows,), dtype=np.bool_)
        split = np.array([0] * n_tr + [1] * (n_rows - n_tr), dtype=np.int8)

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            npz_p = root / "ops_v5.npz"
            out_dir = root / "out_v5"
            np.savez_compressed(
                npz_p,
                node_feats=nf_all,
                node_mask=nm_all,
                global_feats=gf_all,
                graph_edge_feats=ge_all,
                graph_id=gid_all,
                y_node_target=yt_all,
                y_node_valid=yv_all,
                y_reinforce_mode=yr_all,
                y_reinforce_valid=yrv_all,
                split=split,
                tick=np.linspace(1500, 22000, n_rows, dtype=np.int32),
                node_feature_names=np.asarray(POE.NODE_FEATURE_NAMES_V5),
                global_feature_names=np.asarray(POE.GLOBAL_FEATURE_NAMES_V3),
                edge_feature_names=np.asarray(POE.EDGE_FEATURE_NAMES_V4),
                task_names=np.asarray(POE.TASK_NAMES_V2),
                reinforce_names=np.asarray(POE.REINFORCE_NAMES),
            )
            TOP.train_and_export(
                npz_p,
                out_dir,
                epochs=1,
                batch_size=32,
                d=16,
                n_heads=4,
                ff_dim=16,
                loop_steps=3,
                reinforce_h=8,
                edge_h=8,
                use_step_emb=True,
                seed=29,
                device_str="cpu",
            )
            model_p = out_dir / "ops_pointer_v5.json"
            self.assertTrue(model_p.is_file())
            bundle = json.loads(model_p.read_text(encoding="utf-8"))
            TOP.validate_ops_bundle(bundle)
            self.assertEqual(bundle["schema"], 5)
            self.assertEqual(bundle["name"], "pro-ops-pointer-v5")
            self.assertEqual(bundle["node_feat_dim"], 38)
            self.assertTrue((out_dir / "golden_vectors.json").is_file())

    def test_macro_meta_v8_fight_conditions_120s_lookahead_and_anti_stall(self) -> None:
        import pro_macro_audit as PMA
        import pro_macro_extract as PME
        import train_pro_macro_meta as TMM

        self.assertEqual(len(PME.MACRO_FEATURE_NAMES_V8), 114)
        self.assertEqual(
            PME.MACRO_FEATURE_NAMES_V8[109:114],
            (
                "front_on_own_creep_flag",
                "front_on_enemy_creep_flag",
                "own_creep_forward_reach_norm",
                "seen_enemy_creep_reach_norm",
                "front_high_ground_adv",
            ),
        )

        # Build synthetic map terrain: x < 45 high ground (elev 143), x >= 45 low ground (elev 127).
        w, h = 100, 100
        elev = np.full((h, w), 127, dtype=np.uint8)
        elev[:, :45] = 143
        pathable = np.ones((h, w), dtype=np.uint8)
        terrain = MTC.MapTerrainGrid(
            elev,
            pathable,
            MTC.compute_ramp_from_elev_pathable(elev, pathable),
            MTC.compute_openness_u8(pathable),
            playable=(0, 0, w, h),
            source_key="synthetic_mm8",
        )

        # ZvT scenario: own Hatch at (20,50) + tumor at (40,50), own Roaches at (40,50) (elev 143, on own creep),
        # seen enemy Marines at (50,50) (elev 127) within sight, plus Hatch #4 added at t=90s (2016L)
        # so v8 t+120s max captures it at t=112..672 while v7 t+60s misses it!
        units = [
            (1, 1, 0, None, "Hatchery", 20.0, 50.0, []),
            (2, 1, 0, None, "CreepTumorBurrowed", 40.0, 50.0, []),
            (3, 1, 0, None, "Roach", 40.0, 50.0, []),
            (4, 1, 0, None, "Roach", 41.0, 50.0, []),
            (5, 1, 0, None, "Drone", 21.0, 50.0, []),
            (6, 1, 2016, None, "Hatchery", 25.0, 45.0, []),
            (7, 1, 2016, None, "Queen", 21.0, 49.0, []),
            (10, 2, 0, None, "CommandCenter", 80.0, 50.0, []),
            (11, 2, 0, None, "Marine", 49.0, 50.0, []),
            (12, 2, 0, None, "SCV", 81.0, 50.0, []),
        ]
        ext8 = PME._extract_perspective_rows(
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
            end_tick=4032,
            terrain=terrain,
            is_pro_source=True,
            schema_version=8,
        )
        ext7 = PME._extract_perspective_rows(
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
            end_tick=4032,
            is_pro_source=True,
            schema_version=7,
        )
        X8 = ext8[0]
        y_eco8 = ext8[15]
        y_eco7 = ext7[15]
        self.assertEqual(X8.shape[1], 114)
        self.assertTrue(np.isfinite(X8).all())
        # Step 0 (tick=112): own front ~(40.5,50) is on own creep (tumor at 40,50), enemy is T (no enemy creep),
        # own creep forward reach ~ (40-20 + 10) / 60 = 0.5, high ground adv = (143-127)/32 = +0.5!
        self.assertAlmostEqual(float(X8[0, 109]), 1.0, places=5)
        self.assertAlmostEqual(float(X8[0, 110]), 0.0, places=5)
        self.assertGreater(float(X8[0, 111]), 0.35)
        self.assertAlmostEqual(float(X8[0, 112]), 0.0, places=5)
        self.assertAlmostEqual(float(X8[0, 113]), 0.5, places=4)

        # At step 0 (tick=112), Hatch #2 & Queen #1 spawn at tick=2016 (t+85s):
        # v7 (t+60s = 1456L) still sees 1 Hatch / 0 Queens, while v8 (t+120s max = 2800L) sees 2 Hatches / 1 Queen!
        self.assertAlmostEqual(float(y_eco7[0, 5]) * 8.0, 1.0, places=4)
        self.assertAlmostEqual(float(y_eco8[0, 5]) * 8.0, 2.0, places=4)
        self.assertAlmostEqual(float(y_eco7[0, 6]) * 12.0, 0.0, places=4)
        self.assertAlmostEqual(float(y_eco8[0, 6]) * 12.0, 1.0, places=4)

        # TvZ fog-purity check: unexplored Zerg creep far from Terran stays 0.0; explored enemy creep detected.
        units_tvz = [
            (1, 1, 0, None, "CommandCenter", 20.0, 50.0, []),
            (2, 1, 0, None, "Marine", 25.0, 50.0, []),
            (10, 2, 0, None, "Hatchery", 80.0, 50.0, []),
            (11, 2, 0, None, "CreepTumorBurrowed", 55.0, 50.0, []),
            (12, 2, 0, None, "Zergling", 79.0, 50.0, []),
        ]
        ext_tvz = PME._extract_perspective_rows(
            units=units_tvz,
            pos_ticks_by_tag={},
            pos_xy_by_tag={},
            econ_by_side={},
            upgrades_by_side={},
            our_side=1,
            matchup="TvZ",
            outcome=1.0,
            opp_posture_idx=2,
            is_rush_profile=False,
            end_tick=1344,
            terrain=terrain,
            is_pro_source=True,
            schema_version=8,
        )
        # Unexplored tumor at (55,50) is 30t from Marine at (25,50) -> seen_enemy_creep_reach MUST stay 0.0!
        self.assertAlmostEqual(float(ext_tvz[0][0, 112]), 0.0, places=5)
        self.assertAlmostEqual(float(ext_tvz[0][0, 113]), 0.0, places=5)  # no enemy seen -> 0.0

        # Anti-stall metric unit test on synthetic 5-10m ramp states
        x_m = np.zeros((4, 114), dtype=np.float32)
        x_m[:, 17] = 4.0 / 12.0   # 4 prod sites
        x_m[:, 99] = 3.0 / 8.0    # 3 hatches
        x_m[:, 98] = 4.0 / 12.0   # 4 queens
        y_true_m = np.zeros((4, 7), dtype=np.float32)
        y_true_m[:, 4] = 6.0 / 16.0  # pro ramps +2 prod sites
        y_true_m[:, 5] = 4.0 / 8.0   # pro ramps +1 hatch
        y_true_m[:, 6] = 5.0 / 12.0  # pro ramps +1 queen
        y_pred_m = np.zeros((4, 7), dtype=np.float32)
        y_pred_m[:, 4] = 5.0 / 16.0   # +1.0 > 0.35 -> hit
        y_pred_m[:, 5] = 3.45 / 8.0   # +0.45 > 0.35 -> hit (would fail round()!)
        y_pred_m[:, 6] = 4.10 / 12.0  # +0.10 <= 0.35 -> miss
        m_eco_m = np.ones((4, 7), dtype=np.bool_)
        tk_m = np.array([7000, 8000, 9000, 10000], dtype=np.int64)
        anti = TMM.compute_anti_stall_metrics(x_m, y_true_m, y_pred_m, m_eco_m, tk_m)
        self.assertAlmostEqual(anti["anti_stall_prod_ramp_rate"], 1.0, places=4)
        self.assertAlmostEqual(anti["anti_stall_hatch_ramp_rate"], 1.0, places=4)
        self.assertAlmostEqual(anti["anti_stall_queen_ramp_rate"], 0.0, places=4)
        self.assertAlmostEqual(anti["anti_stall_ramp_rate"], 2.0 / 3.0, places=4)
        self.assertAlmostEqual(anti["per_head"]["zerg_hatches"]["round_ramp_rate"], 0.0, places=4)

        # Synthetic MacroMeta v8 end-to-end train + export + audit check
        rng = np.random.default_rng(829)
        n_rows = 240
        n_tr = 160
        X_syn = rng.uniform(0.0, 1.0, size=(n_rows, 114)).astype(np.float32)
        X_syn[:, :6] = 0.0
        for i in range(n_rows):
            r_own = i % 3
            r_opp = (i // 3) % 3
            X_syn[i, r_own] = 1.0
            X_syn[i, 3 + r_opp] = 1.0
        X_syn[:, 103:109] = 0.0
        ticks_syn = np.tile(np.arange(112, 112 * 21, 112, dtype=np.int32), n_rows // 20)
        # Shift half of rows into 5-10m window so anti-stall metric populates
        ticks_syn[n_rows // 2 :] += 6720
        X_syn[:, 7] = (np.log1p(ticks_syn / 1344.0) / 3.0).astype(np.float32)
        done_syn = np.zeros((n_rows,), dtype=np.bool_)
        done_syn[19::20] = True
        next_syn = np.arange(n_rows, dtype=np.int64)
        next_syn[:-1] = np.where(done_syn[:-1], next_syn[:-1], next_syn[:-1] + 1)
        split_syn = np.array([0] * n_tr + [1] * (n_rows - n_tr), dtype=np.int8)
        src_syn = np.zeros((n_rows,), dtype=np.int8)
        mu_syn = np.array([((i % 3) * 3 + ((i // 3) % 3)) for i in range(n_rows)], dtype=np.int8)
        y_eco_syn = rng.uniform(0.2, 0.9, size=(n_rows, 7)).astype(np.float32)
        m_eco_syn = np.ones((n_rows, 7), dtype=np.bool_)

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            npz_p = root / "macro_meta_v8.npz"
            out_dir = root / "out_v8"
            np.savez_compressed(
                npz_p,
                X=X_syn,
                y_posture=rng.integers(0, 5, size=(n_rows,), dtype=np.int64),
                y_threats=rng.integers(0, 2, size=(n_rows, 2)).astype(np.float32),
                y_intent=rng.integers(0, 7, size=(n_rows,), dtype=np.int64),
                r_step=rng.uniform(-0.2, 0.2, size=(n_rows,)).astype(np.float32),
                done=done_syn,
                next_idx=next_syn,
                split=split_syn,
                source=src_syn,
                feature_names=np.asarray(PME.MACRO_FEATURE_NAMES_V8),
                posture_names=np.asarray(PME.POSTURE_NAMES),
                threat_names=np.asarray(PME.THREAT_NAMES),
                intent_names=np.asarray(PME.INTENT_NAMES),
                y_research=rng.integers(0, 2, size=(n_rows, 8)).astype(np.float32),
                y_research_valid=np.ones((n_rows,), dtype=np.bool_),
                y_research_mask=np.ones((n_rows, 8), dtype=np.bool_),
                y_comp=rng.integers(0, 2, size=(n_rows, 25)).astype(np.float32),
                y_comp_mask=np.ones((n_rows, 25), dtype=np.bool_),
                y_endgame=rng.integers(0, 2, size=(n_rows, 5)).astype(np.float32),
                y_endgame_mask=np.ones((n_rows,), dtype=np.bool_),
                sample_weight=np.ones((n_rows,), dtype=np.float32),
                research_names=np.asarray(PME.RESEARCH_NAMES_V5),
                comp_names=np.asarray(PME.COMP_COUNTER_NAMES_V5),
                endgame_names=np.asarray(PME.ENDGAME_INTENT_NAMES),
                y_intel=rng.integers(0, 2, size=(n_rows, 9)).astype(np.float32),
                y_intel_mask=np.ones((n_rows, 9), dtype=np.bool_),
                y_eco_targets=y_eco_syn,
                y_eco_target_mask=m_eco_syn,
                intel_names=np.asarray(PME.INTEL_NAMES_V5),
                eco_target_names=np.asarray(PME.ECO_TARGET_NAMES_V7),
                tick=ticks_syn,
                matchup_id=mu_syn,
                own_strat_id=np.zeros((n_rows,), dtype=np.int8),
                opp_strat_id=np.zeros((n_rows,), dtype=np.int8),
                milestone_flags=np.zeros((n_rows,), dtype=np.uint8),
                strategy_names=np.asarray(PME.STRATEGY_ARCHETYPE_NAMES),
                matchup_names=np.asarray(PME.MATCHUP_NAMES),
                y_harass_opener=rng.integers(0, 2, size=(n_rows,)).astype(np.float32),
            )
            rep = TMM.train_and_export(
                npz_p,
                out_dir,
                d=16,
                loop_mid_dim=12,
                max_loops=2,
                pol_h=8,
                strat_h=12,
                crit_h=8,
                belief_epochs=2,
                critic_epochs=2,
                awr_epochs=1,
                distill_epochs=2,
                batch_size=64,
                seed=29,
                device_str="cpu",
                cpu_threads=2,
            )
            model_p = out_dir / "macro_meta_v8.json"
            self.assertTrue(model_p.is_file())
            self.assertTrue((out_dir / "golden_vectors.json").is_file())
            self.assertEqual(rep["schema"], 8)
            self.assertEqual(rep["name"], "pro-macro-meta-v8")
            self.assertIn("anti_stall_metrics", rep)
            self.assertIn("front_hg_plus_minus_delta_v", rep["counterfactual_probes"])

            ev_audit = PMA.evaluate_macro_bundle(model_p, npz_p, device=torch.device("cpu"))
            self.assertEqual(ev_audit["schema"], 8)
            self.assertTrue(ev_audit["all_finite"])
            self.assertIsNotNone(ev_audit["anti_stall"])


if __name__ == "__main__":
    unittest.main()
