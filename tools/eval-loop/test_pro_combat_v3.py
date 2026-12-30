"""Unit tests for Wave W10-v3.0 pro-combat-v3 schema, MAT-lite, VQ-BeT, looping, and Q-critic."""

from __future__ import annotations

import copy
import json
import math
import sys
import tempfile
import unittest
from pathlib import Path

import numpy as np
import torch

HERE = Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

import pro_combat_schema as pcs
from pro_combat_iql import (
    ExportQCriticNet,
    IQLConfig,
    build_live_transitions,
    extract_h2_backbone,
    load_q_critic_into_net,
    run_iql_pipeline,
)
from pro_combat_stage2 import discover_duels, load_split_guard, parse_traj_jsonl
from test_pro_combat_stage2 import _combat_row, _make_splits_and_reserved, _write_duel
from train_pro_combat_v3 import (
    ACTOR_FEAT_DIM_V4,
    ACTOR_HAZARD_COLS_V4,
    ANGLE_CENTERS_RAD,
    ENEMY_FEAT_DIM_V3,
    NUM_VQ_BINS,
    STRIDE_CENTERS_LOG,
    ProCombatV3Net,
    build_v3_golden_vectors,
    decode_vqbet_numpy,
    decode_vqbet_torch,
    encode_vqbet_targets,
    export_v3_bundle,
    load_combat_v3_tensors,
    load_v3_bundle,
    load_v3_net_from_bundle,
    reference_v3_forward,
    reference_v3_q_critic_from_h2,
    train_v3,
    validate_v3_bundle,
)


def _write_synthetic_v3_npz(
    data_dir: Path,
    shas: dict[str, str],
    *,
    n_train: int = 96,
    n_val: int = 48,
    schema_version: int = 3,
) -> None:
    data_dir.mkdir(parents=True, exist_ok=True)
    rng = np.random.default_rng(2026)
    a_dim = ACTOR_FEAT_DIM_V4 if schema_version >= 4 else pcs.ACTOR_FEAT_DIM

    def _mk(n: int, game_shas: list[str], out_path: Path) -> None:
        race_idx = (np.arange(n) % 3).astype(np.int8)
        actor_kind = (1 + (np.arange(n) % max(1, pcs.UNIT_VOCAB_SIZE - 1))).astype(np.int16)
        prev_orders = rng.integers(0, pcs.PREV_VOCAB_SIZE, size=(n, pcs.PREV_HISTORY_LEN), dtype=np.int8)
        actor_feats = rng.uniform(-0.5, 0.5, size=(n, a_dim)).astype(np.float32)
        actor_feats[:, list(pcs.ACTOR_LIVE_COLS)] = 0.0
        if a_dim >= ACTOR_FEAT_DIM_V4:
            actor_feats[:, 42:50] = 0.0
            for i in range(0, n, 4):
                cat = (i // 4) % 3
                actor_feats[i, 42] = 1.0 if cat != 2 else 0.0
                actor_feats[i, 43] = 0.20
                actor_feats[i, 44] = -0.10
                actor_feats[i, 45] = -0.12 if cat != 2 else 0.15
                actor_feats[i, 46] = 0.85
                actor_feats[i, 47 + cat] = 1.0

        enemy_kind = rng.integers(1, pcs.UNIT_VOCAB_SIZE, size=(n, pcs.K_ENEMIES), dtype=np.int16)
        enemy_mask = np.zeros((n, pcs.K_ENEMIES), dtype=np.float32)
        enemy_mask[:, :3] = 1.0
        enemy_feats = rng.uniform(-0.4, 0.4, size=(n, pcs.K_ENEMIES, ENEMY_FEAT_DIM_V3)).astype(np.float32)
        enemy_feats[:, :, [13, 14, 15]] = 0.0
        enemy_feats[:, 0, 16] = rng.uniform(0.0, 1.5, size=n).astype(np.float32)
        enemy_feats[:, 0, 17] = (np.arange(n) % 4 == 0).astype(np.float32)

        ally_kind = rng.integers(1, pcs.UNIT_VOCAB_SIZE, size=(n, pcs.K_ALLIES), dtype=np.int16)
        ally_mask = np.zeros((n, pcs.K_ALLIES), dtype=np.float32)
        ally_mask[:, :2] = 1.0
        ally_feats = rng.uniform(-0.3, 0.3, size=(n, pcs.K_ALLIES, pcs.ALLY_FEAT_DIM)).astype(np.float32)
        ally_feats[:, :, list(pcs.ALLY_LIVE_COLS)] = 0.0

        action_label = (np.arange(n) % pcs.NUM_ACTIONS).astype(np.int8)
        angles = rng.uniform(-math.pi, math.pi, size=n)
        strides = rng.uniform(1.0, 3.0, size=n)
        move_target = np.stack([np.cos(angles), np.sin(angles), strides], axis=1).astype(np.float32)
        move_mask = np.isin(action_label, [1, 2, 4, 5, 6, 7, 8, 12]).astype(np.float32)
        target_slot = np.where(action_label == 3, 0, -1).astype(np.int8)
        ability_label = np.where(
            action_label >= 11, (np.arange(n) % pcs.NUM_ABILITIES), -1
        ).astype(np.int16)
        weight = np.ones(n, dtype=np.float32)
        sample_weight = np.where(ability_label >= 0, 3.0, 1.0).astype(np.float32)
        game_idx = (np.arange(n) % len(game_shas)).astype(np.int32)
        tracker_lag = np.full(n, 16, dtype=np.int16)
        tick = (np.arange(n) * 8).astype(np.int32)

        np.savez_compressed(
            out_path,
            race_idx=race_idx,
            actor_kind_idx=actor_kind,
            prev_orders=prev_orders,
            actor_feats=actor_feats,
            enemy_kind_idx=enemy_kind,
            enemy_mask=enemy_mask,
            enemy_feats=enemy_feats,
            ally_kind_idx=ally_kind,
            ally_mask=ally_mask,
            ally_feats=ally_feats,
            action_label=action_label,
            move_target=move_target,
            move_mask=move_mask,
            target_slot=target_slot,
            ability_label=ability_label,
            weight=weight,
            sample_weight=sample_weight,
            game_idx=game_idx,
            tracker_lag=tracker_lag,
            tick=tick,
            game_shas=np.asarray(game_shas),
        )

    suffix = "v4" if schema_version >= 4 else "v3"
    _mk(n_train, [shas["train_a"], shas["train_b"]], data_dir / f"train_combat_{suffix}.npz")
    _mk(n_val, [shas["val_a"]], data_dir / f"validation_combat_{suffix}.npz")


class TestProCombatV3(unittest.TestCase):
    def test_vqbet_encode_decode_roundtrip(self) -> None:
        ang_c = torch.tensor(ANGLE_CENTERS_RAD, dtype=torch.float32)
        str_c = torch.tensor(STRIDE_CENTERS_LOG, dtype=torch.float32)
        thetas = torch.linspace(-math.pi + 0.05, math.pi - 0.05, 16)
        strides = torch.linspace(1.1, 3.0, 16)
        mv = torch.stack([torch.cos(thetas), torch.sin(thetas), strides], dim=-1)
        b_idx, d_th, d_st = encode_vqbet_targets(mv, ang_c, str_c)
        self.assertTrue(((b_idx >= 0) & (b_idx < NUM_VQ_BINS)).all())
        self.assertLessEqual(float(d_th.abs().max()), math.pi / 8.0 + 1e-4)
        self.assertLessEqual(float(d_st.abs().max()), 0.85 + 1e-4)

        # Peak bin logits at b_idx with zero offsets recover exact codebook centers
        bin_logits = torch.full((16, NUM_VQ_BINS), -10.0)
        bin_logits[torch.arange(16), b_idx] = 10.0
        off_raw = torch.zeros((16, NUM_VQ_BINS * 2))
        cx, cy, ls, b_hat = decode_vqbet_torch(bin_logits, off_raw, ang_c, str_c)
        self.assertTrue((b_hat == b_idx).all())

        cb = {
            "angle_centers_rad": list(ANGLE_CENTERS_RAD),
            "stride_centers_log": list(STRIDE_CENTERS_LOG),
            "dtheta_max": math.pi / 8.0,
            "dstride_max": 0.85,
            "min_stride_tiles": 1.0,
            "max_stride_tiles": 20.0,
        }
        dec0 = decode_vqbet_numpy(bin_logits[0].numpy(), off_raw[0].numpy(), cb, ux=0.0, uy=1.0)
        self.assertEqual(dec0["bin_idx"], int(b_hat[0].item()))
        self.assertAlmostEqual(dec0["cos_local"], float(cx[0].item()), places=5)
        self.assertAlmostEqual(dec0["sin_local"], float(cy[0].item()), places=5)
        self.assertAlmostEqual(dec0["log_stride"], float(ls[0].item()), places=5)

    def test_v3_parity_live_invariance_and_active_slots_16_17(self) -> None:
        torch.manual_seed(77)
        net = ProCombatV3Net(dropout=0.0, max_loops=4, loop_mid_dim=128, mat_d_attn=48, use_step_emb=True)
        cal = {r: {"temperature": 1.05, "noop_bias": -0.05, "cast_bias": -0.20} for r in pcs.RACES}
        bundle = export_v3_bundle(net, cal, fixedpt_eps=0.25, min_loops=2, zero_stage1_live=True)
        validate_v3_bundle(bundle)

        # Attach L=4 + step_emb q_critic & verify joint parity
        q_net = ExportQCriticNet(
            hidden_dim=48, n_bins=1, v_min=-1.0, v_max=1.0,
            loop_steps=4, loop_mid_dim=24, use_step_emb=True,
        ).eval()
        bundle["q_critic"] = q_net.export_dict()
        bundle["q_rerank"] = {
            "beta": 3.0, "beta_by_race": [3.0, 3.0, 5.0],
            "min_pro_prob": 0.03, "q_clip": 1.0, "active_only": True,
        }
        validate_v3_bundle(bundle)

        reloaded = load_v3_net_from_bundle(bundle, dropout=0.0).eval()
        reloaded_q = load_q_critic_into_net(bundle).eval()

        rng = np.random.default_rng(99)
        af = rng.uniform(-0.5, 0.5, size=pcs.ACTOR_FEAT_DIM).astype(np.float32)
        af[list(pcs.ACTOR_LIVE_COLS)] = 0.0
        ek = [1, 2, 3, 4, 0, 0, 0, 0]
        em = [1.0, 1.0, 1.0, 1.0, 0.0, 0.0, 0.0, 0.0]
        ef = rng.uniform(-0.4, 0.4, size=(pcs.K_ENEMIES, ENEMY_FEAT_DIM_V3)).astype(np.float32)
        ef[:, [13, 14, 15]] = 0.0
        ef[0, 16] = 0.20
        ef[0, 17] = 0.0
        fk = [5, 6, 0, 0, 0, 0, 0, 0]
        fm = [1.0, 1.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0]
        ff = rng.uniform(-0.3, 0.3, size=(pcs.K_ALLIES, pcs.ALLY_FEAT_DIM)).astype(np.float32)
        ff[:, list(pcs.ALLY_LIVE_COLS)] = 0.0
        prev = [2, 5, 0]

        for adaptive in (False, True):
            ref = reference_v3_forward(
                bundle, 1, 10, prev, af, ek, em, ef, fk, fm, ff,
                cond_action=7, ux=0.6, uy=0.8, adaptive=adaptive,
            )
            with torch.no_grad():
                pt = reloaded.forward_adaptive(
                    torch.tensor([1]),
                    torch.tensor([10]),
                    torch.tensor([prev]),
                    torch.from_numpy(af).unsqueeze(0),
                    torch.tensor([ek]),
                    torch.tensor([em], dtype=torch.float32),
                    torch.from_numpy(ef).unsqueeze(0),
                    torch.tensor([fk]),
                    torch.tensor([fm], dtype=torch.float32),
                    torch.from_numpy(ff).unsqueeze(0),
                    cond_action=torch.tensor([7]),
                    adaptive=adaptive,
                    fixedpt_eps=0.25,
                    min_loops=2,
                )
                q_pt, v_pt = reloaded_q(pt["h2"], torch.tensor([1]))
            self.assertEqual(ref["loops_used"], int(pt["loops_used"][0].item()))
            self.assertLess(float(np.max(np.abs(np.asarray(ref["action_logits_raw"]) - pt["action_logits"][0].numpy()))), 1e-5)
            self.assertLess(float(np.max(np.abs(np.asarray(ref["move_bin_logits"]) - pt["move_bin_logits"][0].numpy()))), 1e-5)
            self.assertLess(float(np.max(np.abs(np.asarray(ref["move_off"]) - pt["move_off"][0].numpy()))), 1e-5)
            self.assertLess(float(np.max(np.abs(np.asarray(ref["target_logits"]) - pt["target_logits"][0].numpy()))), 1e-5)
            self.assertLess(float(np.max(np.abs(np.asarray(ref["ability_logits"]) - pt["ability_logits"][0].numpy()))), 1e-5)
            self.assertLess(float(np.max(np.abs(np.asarray(ref["q_values"]) - q_pt[0].numpy()))), 1e-5)
            self.assertLess(abs(float(ref["v_value"]) - float(v_pt[0].item())), 1e-5)

            q_ref2 = reference_v3_q_critic_from_h2(bundle, 1, pt["h2"][0].numpy())
            assert q_ref2 is not None
            self.assertLess(float(np.max(np.abs(np.asarray(q_ref2[0]) - q_pt[0].numpy()))), 1e-5)

        # 1. Stage-1 live slots (actor 37..41, enemy 13..15, ally 8) MUST NOT change output!
        af_live = af.copy()
        af_live[list(pcs.ACTOR_LIVE_COLS)] = [1.0, 0.2, 0.9, 1.0, -0.5]
        ef_live = ef.copy()
        ef_live[:, [13, 14, 15]] = 0.77
        ff_live = ff.copy()
        ff_live[:, list(pcs.ALLY_LIVE_COLS)] = 0.55
        ref_base = reference_v3_forward(bundle, 1, 10, prev, af, ek, em, ef, fk, fm, ff, cond_action=7, adaptive=False)
        ref_live = reference_v3_forward(bundle, 1, 10, prev, af_live, ek, em, ef_live, fk, fm, ff_live, cond_action=7, adaptive=False)
        self.assertLess(float(np.max(np.abs(np.asarray(ref_base["action_logits_raw"]) - np.asarray(ref_live["action_logits_raw"])))), 1e-6)
        self.assertLess(float(np.max(np.abs(np.asarray(ref_base["target_logits"]) - np.asarray(ref_live["target_logits"])))), 1e-6)

        # 2. Causal enemy slots 16 & 17 MUST remain ACTIVE (non-zero effect on target_logits)!
        ef_s16 = ef.copy()
        ef_s16[0, 16] = 1.90
        ef_s16[0, 17] = 1.0
        ref_s16 = reference_v3_forward(bundle, 1, 10, prev, af, ek, em, ef_s16, fk, fm, ff, cond_action=7, adaptive=False)
        self.assertGreater(float(np.max(np.abs(np.asarray(ref_base["target_logits"]) - np.asarray(ref_s16["target_logits"])))), 1e-4)

        # 3. Masked enemy slots MUST NOT affect valid outputs, and 0 enemies MUST produce finite outputs!
        ef_msk = ef.copy()
        ef_msk[4:, :] = 99.0
        ref_msk = reference_v3_forward(bundle, 1, 10, prev, af, ek, em, ef_msk, fk, fm, ff, cond_action=7, adaptive=False)
        self.assertLess(float(np.max(np.abs(np.asarray(ref_base["target_logits"]) - np.asarray(ref_msk["target_logits"])))), 1e-6)

        ref_zero_e = reference_v3_forward(
            bundle, 1, 10, prev, af, [0] * 8, [0.0] * 8, np.zeros((8, ENEMY_FEAT_DIM_V3), dtype=np.float32),
            fk, fm, ff, cond_action=4, adaptive=True,
        )
        self.assertTrue(np.all(np.isfinite(ref_zero_e["action_logits_raw"])))
        self.assertTrue(np.all(np.isfinite(ref_zero_e["move_bin_logits"])))

        # 4. Reject invalid step_emb shapes
        bad_se = copy.deepcopy(bundle)
        bad_se["weights"]["step_emb"] = [[0.0] * 192] * 2
        with self.assertRaises(ValueError):
            validate_v3_bundle(bad_se)

        bad_qse = copy.deepcopy(bundle)
        bad_qse["q_critic"]["heads"][0]["step_emb"] = [[0.0] * 48] * 2
        with self.assertRaises(ValueError):
            validate_v3_bundle(bad_qse)

    def test_end_to_end_v3_train_and_iql_qcritic_export(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            sp, rp, shas = _make_splits_and_reserved(tmp)
            data_dir = tmp / "data_v3"
            _write_synthetic_v3_npz(data_dir, shas)

            s1_dir = tmp / "stage1"
            report = train_v3(
                data_dir,
                s1_dir,
                splits_path=sp,
                reserved_path=rp,
                epochs=2,
                batch_size=32,
                device_str="cpu",
            )
            self.assertEqual(report["schema"], 3)
            self.assertLess(report["golden_parity_max_abs_diff"], 1e-4)
            model_path = s1_dir / "pro_combat_v3.json"
            self.assertTrue(model_path.is_file())
            self.assertNotIn(str(Path.home()), model_path.read_text())

            bundle = load_v3_bundle(model_path)
            self.assertEqual(bundle["enemy_feat_dim"], ENEMY_FEAT_DIM_V3)
            self.assertEqual(bundle["dims"]["max_loops"], 4)
            self.assertIn("step_emb", bundle["weights"])
            self.assertIn("mat", bundle["weights"])

            # Verify extract_h2_backbone + full IQL L=4 + step_emb q_critic pipeline on schema=3!
            p1_rows = [
                _combat_row(tick=240, unit_tag=(1 << 32) | 101, unit_kind=74, race="P", hp_frac=1.0, x=20.0, y=20.0, chosen_action=3),
                _combat_row(tick=244, unit_tag=(1 << 32) | 101, unit_kind=74, race="P", hp_frac=0.9, x=20.0, y=20.0, chosen_action=5),
                _combat_row(tick=248, unit_tag=(1 << 32) | 101, unit_kind=74, race="P", hp_frac=0.9, x=20.0, y=20.0, chosen_action=0),
            ]
            p2_rows = [
                _combat_row(tick=240, unit_tag=(1 << 32) | 201, unit_kind=48, race="T", hp_frac=1.0, x=23.0, y=20.0, chosen_action=1),
                _combat_row(tick=244, unit_tag=(1 << 32) | 201, unit_kind=48, race="T", hp_frac=0.2, x=23.0, y=20.0, chosen_action=1),
            ]
            deaths = [{"tag": 201, "loop": 248, "owner": 2, "unit_id": 48, "x": 23.0, "y": 20.0, "value": 50.0}]
            _write_duel(
                tmp / "rollouts" / "d1",
                scenario_id="d1",
                origin_match_id=shas["train_a"],
                p1_rows=p1_rows,
                p2_rows=p2_rows,
                deaths=deaths,
            )

            q_out = tmp / "v3_qrerank"
            cfg = IQLConfig(
                hidden_dim=48,
                loop_steps=4,
                loop_mid_dim=24,
                use_step_emb=True,
                critic_epochs=2,
                distill_epochs=2,
                offline_critic_weight=0.0,
            )
            res = run_iql_pipeline(
                [tmp / "rollouts"],
                q_out,
                init_weights_path=model_path,
                offline_data_dir=data_dir,
                splits_path=sp,
                reserved_path=rp,
                config=cfg,
                device_str="cpu",
            )
            q_rep = res["qrerank"]
            self.assertEqual(q_rep["schema"], 3)
            self.assertLess(q_rep["golden_parity_max_abs_diff"], 1e-4)
            q_bundle = load_v3_bundle(q_out / "pro_combat_v3.json")
            self.assertEqual(q_bundle["q_critic"]["loop_steps"], 4)
            self.assertIn("step_emb", q_bundle["q_critic"]["heads"][0])

            # Check extract_h2_backbone directly returns 128d matching loaded v3 net
            v3_net = load_v3_net_from_bundle(q_bundle)
            val_t, _ = load_combat_v3_tensors(data_dir / "validation_combat_v3.npz")
            h2, act_l = extract_h2_backbone(v3_net, val_t, torch.device("cpu"), return_action_logits=True)
            self.assertEqual(tuple(h2.shape), (len(val_t["race_idx"]), pcs.HEAD_HIDDEN_DIM))
            assert act_l is not None
            self.assertEqual(tuple(act_l.shape), (len(val_t["race_idx"]), pcs.NUM_ACTIONS))

            # Build golden directly and ensure valid structure
            g = build_v3_golden_vectors(q_bundle, val_t)
            self.assertLess(g["pytorch_numpy_max_abs_diff"], 1e-4)
            self.assertGreater(len(g["combat_cases"]), 0)
            self.assertIn("q_values", g["combat_cases"][0]["expected_adaptive"])

    def test_v4_parity_hazard_cols_active_and_live_invariance(self) -> None:
        torch.manual_seed(101)
        net = ProCombatV3Net(
            dropout=0.0,
            actor_feat_dim=ACTOR_FEAT_DIM_V4,
            enemy_feat_dim=ENEMY_FEAT_DIM_V3,
            max_loops=4,
            loop_mid_dim=128,
            mat_d_attn=48,
            use_step_emb=True,
        )
        cal = {r: {"temperature": 1.0, "noop_bias": 0.0, "cast_bias": 0.0} for r in pcs.RACES}
        bundle = export_v3_bundle(net, cal, fixedpt_eps=0.25, min_loops=2, zero_stage1_live=True)
        validate_v3_bundle(bundle)
        self.assertEqual(bundle["schema"], 4)
        self.assertEqual(bundle["name"], "pro-combat-v4")
        self.assertEqual(bundle["actor_feat_dim"], ACTOR_FEAT_DIM_V4)
        self.assertEqual(bundle["dims"]["fusion_in"], 250)
        self.assertEqual(tuple(bundle["actor_hazard_cols"]), ACTOR_HAZARD_COLS_V4)
        self.assertEqual(bundle["enemy_slot_policy"], "threat_stratified_v4")

        reloaded = load_v3_net_from_bundle(bundle, dropout=0.0).eval()
        rng = np.random.default_rng(123)
        af = rng.uniform(-0.4, 0.4, size=ACTOR_FEAT_DIM_V4).astype(np.float32)
        af[list(pcs.ACTOR_LIVE_COLS)] = 0.0
        af[42:50] = [1.0, 0.25, -0.10, -0.15, 0.90, 1.0, 0.0, 0.0]
        ek = [1, 2, 3, 4, 24, 0, 0, 0]
        em = [1.0, 1.0, 1.0, 1.0, 1.0, 0.0, 0.0, 0.0]
        ef = rng.uniform(-0.4, 0.4, size=(pcs.K_ENEMIES, ENEMY_FEAT_DIM_V3)).astype(np.float32)
        ef[:, [13, 14, 15]] = 0.0
        fk = [5, 6, 0, 0, 0, 0, 0, 0]
        fm = [1.0, 1.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0]
        ff = rng.uniform(-0.3, 0.3, size=(pcs.K_ALLIES, pcs.ALLY_FEAT_DIM)).astype(np.float32)
        ff[:, list(pcs.ALLY_LIVE_COLS)] = 0.0
        prev = [1, 4, 0]

        ref = reference_v3_forward(bundle, 0, 12, prev, af, ek, em, ef, fk, fm, ff, cond_action=5, adaptive=True)
        with torch.no_grad():
            pt = reloaded.forward_adaptive(
                torch.tensor([0]),
                torch.tensor([12]),
                torch.tensor([prev]),
                torch.from_numpy(af).unsqueeze(0),
                torch.tensor([ek]),
                torch.tensor([em], dtype=torch.float32),
                torch.from_numpy(ef).unsqueeze(0),
                torch.tensor([fk]),
                torch.tensor([fm], dtype=torch.float32),
                torch.from_numpy(ff).unsqueeze(0),
                cond_action=torch.tensor([5]),
                adaptive=True,
                fixedpt_eps=0.25,
                min_loops=2,
            )
        self.assertEqual(ref["loops_used"], int(pt["loops_used"][0].item()))
        self.assertLess(
            float(np.max(np.abs(np.asarray(ref["action_logits_raw"]) - pt["action_logits"][0].numpy()))),
            1e-5,
        )

        # Stage-1 live slots must remain invariant, while hazard cols 42..49 MUST be active!
        af_live = af.copy()
        af_live[list(pcs.ACTOR_LIVE_COLS)] = [1.0, 0.25, 0.85, 0.0, 0.5]
        ref_live = reference_v3_forward(bundle, 0, 12, prev, af_live, ek, em, ef, fk, fm, ff, cond_action=5, adaptive=False)
        ref_base = reference_v3_forward(bundle, 0, 12, prev, af, ek, em, ef, fk, fm, ff, cond_action=5, adaptive=False)
        self.assertLess(
            float(np.max(np.abs(np.asarray(ref_base["action_logits_raw"]) - np.asarray(ref_live["action_logits_raw"])))),
            1e-6,
        )

        af_nohaz = af.copy()
        af_nohaz[42:50] = 0.0
        ref_nohaz = reference_v3_forward(bundle, 0, 12, prev, af_nohaz, ek, em, ef, fk, fm, ff, cond_action=5, adaptive=False)
        self.assertGreater(
            float(np.max(np.abs(np.asarray(ref_base["action_logits_raw"]) - np.asarray(ref_nohaz["action_logits_raw"])))),
            1e-4,
        )

        # Legacy 42-dim actor + 16-dim enemy auto-padding matches zero-hazard 50-dim + 18-dim exactly!
        ef16 = ef[:, :16].copy()
        ef18_zero = np.concatenate([ef16, np.zeros((pcs.K_ENEMIES, 2), dtype=np.float32)], axis=-1)
        ref_pad = reference_v3_forward(bundle, 0, 12, prev, af_nohaz[:42], ek, em, ef16, fk, fm, ff, cond_action=5, adaptive=False)
        ref_full = reference_v3_forward(bundle, 0, 12, prev, af_nohaz, ek, em, ef18_zero, fk, fm, ff, cond_action=5, adaptive=False)
        self.assertLess(
            float(np.max(np.abs(np.asarray(ref_pad["action_logits_raw"]) - np.asarray(ref_full["action_logits_raw"])))),
            1e-6,
        )

    def test_end_to_end_v4_stage1_and_stage2_live_obs_awr_and_qcritic(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            sp, rp, shas = _make_splits_and_reserved(tmp)
            data_dir = tmp / "data_v4"
            _write_synthetic_v3_npz(data_dir, shas, schema_version=4)

            s1_dir = tmp / "stage1_v4"
            report = train_v3(
                data_dir,
                s1_dir,
                splits_path=sp,
                reserved_path=rp,
                epochs=2,
                batch_size=32,
                device_str="cpu",
            )
            self.assertEqual(report["schema"], 4)
            self.assertEqual(report["name"], "pro-combat-v4")
            self.assertLess(report["golden_parity_max_abs_diff"], 1e-4)
            self.assertIn("dot_aoe_front_delta_p_move", report["v4_counterfactual_probes"])
            self.assertIn("backline_ht_slot4_target_logit_lift", report["v4_counterfactual_probes"])
            model_path = s1_dir / "pro_combat_v4.json"
            self.assertTrue(model_path.is_file())
            self.assertNotIn(str(Path.home()), model_path.read_text())

            p1_rows = [
                _combat_row(tick=240, unit_tag=(1 << 32) | 101, unit_kind=74, race="P", hp_frac=1.0, x=20.0, y=20.0, chosen_action=3),
                _combat_row(tick=244, unit_tag=(1 << 32) | 101, unit_kind=74, race="P", hp_frac=0.3, x=20.0, y=20.0, chosen_action=5),
                _combat_row(tick=248, unit_tag=(1 << 32) | 101, unit_kind=74, race="P", hp_frac=0.2, x=18.0, y=20.0, chosen_action=6),
                _combat_row(tick=252, unit_tag=(1 << 32) | 101, unit_kind=74, race="P", hp_frac=0.2, x=15.0, y=20.0, chosen_action=0),
            ]
            p2_rows = [
                _combat_row(tick=240, unit_tag=(1 << 32) | 201, unit_kind=48, race="T", hp_frac=1.0, x=23.0, y=20.0, chosen_action=1),
                _combat_row(tick=244, unit_tag=(1 << 32) | 201, unit_kind=48, race="T", hp_frac=0.2, x=23.0, y=20.0, chosen_action=1),
            ]
            deaths = [{"tag": 201, "loop": 248, "owner": 2, "unit_id": 48, "x": 23.0, "y": 20.0, "value": 50.0}]
            _write_duel(
                tmp / "rollouts" / "d1",
                scenario_id="d1",
                origin_match_id=shas["train_a"],
                p1_rows=p1_rows,
                p2_rows=p2_rows,
                deaths=deaths,
            )

            q_out = tmp / "v4_qrerank"
            s2_out = tmp / "v4_stage2"
            cfg = IQLConfig(
                hidden_dim=32,
                loop_steps=4,
                loop_mid_dim=16,
                use_step_emb=True,
                critic_epochs=2,
                distill_epochs=2,
                awr_epochs=2,
                awr_batch_size=32,
                awr_offline_batch_size=32,
                awr_lr=1e-3,
                awr_live_lr_mult=4.0,
                awr_max_val_jsd=0.05,
                offline_critic_weight=0.0,
            )
            res = run_iql_pipeline(
                [tmp / "rollouts"],
                q_out,
                awr_out_dir=s2_out,
                init_weights_path=model_path,
                offline_data_dir=data_dir,
                splits_path=sp,
                reserved_path=rp,
                config=cfg,
                device_str="cpu",
            )
            s2_rep = res["awr"]
            assert s2_rep is not None
            self.assertEqual(s2_rep["schema"], 4)
            self.assertEqual(s2_rep["name"], "pro-combat-v4")
            self.assertLess(s2_rep["golden_parity_max_abs_diff"], 1e-4)
            self.assertGreater(s2_rep["live_weight_norms"]["fc0_actor_live_l2"], 0.0)
            self.assertIn("wounded_delta_p_retreat", s2_rep["live_sensitivity_probes"])
            self.assertIn("dot_aoe_front_delta_p_move", s2_rep["v4_counterfactual_probes"])
            self.assertIn("stage2a_live_teacher_critic_metrics", s2_rep)

            s2_model = s2_out / "pro_combat_v4.json"
            self.assertTrue(s2_model.is_file())
            txt = s2_model.read_text()
            self.assertNotIn(str(Path.home()), txt)
            self.assertEqual(sum(1 for c in txt if ord(c) > 127), 0)
            s2_bundle = load_v3_bundle(s2_model)
            self.assertEqual(s2_bundle["q_critic"]["loop_steps"], 4)
            self.assertIn("step_emb", s2_bundle["q_critic"]["heads"][0])

    def test_w13_parse_traj_50d_causal_coord_and_allow_synthetic_guard(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            sp, rp, shas = _make_splits_and_reserved(tmp)
            splits, reserved, _ = load_split_guard(sp, rp)

            # 1. Native 50d actor + 16d enemy (v3.2 Rust logger) reconstructs causal cols 16..17 -> 50d/18d
            r1 = _combat_row(
                tick=240, unit_tag=(1 << 32) | 101, unit_kind=74, race="P", hp_frac=1.0,
                x=20.0, y=20.0, chosen_action=3, target_slot=0, target_unit_tag=501,
            )
            r1["actor_feats"] = list(r1["actor_feats"]) + [1.0, 0.25, -0.1, -0.1, 0.85, 1.0, 0.0, 0.0]
            r1["enemy_tags"] = [501, 502, 0, 0, 0, 0, 0, 0]
            r1["enemy_mask"] = [1.0, 1.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0]
            r1["enemy_idx"] = [pcs.unit_idx(48), pcs.unit_idx(48), 0, 0, 0, 0, 0, 0]

            # Same-tick AoE CastPoint (PsiStorm idx 17) aimed near enemy slot 1 (local dx=3.2, dy=0.0)
            r2 = _combat_row(
                tick=240, unit_tag=(1 << 32) | 102, unit_kind=75, race="P", hp_frac=1.0,
                x=20.0, y=20.0, chosen_action=12, ability_idx=17,
            )
            r2["actor_feats"] = list(r2["actor_feats"]) + [0.0] * 8
            r2["enemy_tags"] = [501, 502, 0, 0, 0, 0, 0, 0]
            r2["enemy_mask"] = [1.0, 1.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0]
            r2["enemy_idx"] = [pcs.unit_idx(48), pcs.unit_idx(48), 0, 0, 0, 0, 0, 0]
            ef2 = [list(row) for row in r2["enemy_feats"]]
            ef2[1][0] = 3.2 / 16.0
            ef2[1][1] = 0.0
            r2["enemy_feats"] = ef2
            r2["move_pred"] = [1.0, 0.0, math.log1p(3.2)]

            # Subsequent unit at tick 244 sees BOTH col 16 > 0 on tag 501 AND col 17 == 1.0 on tag 502!
            r3 = _combat_row(
                tick=244, unit_tag=(1 << 32) | 103, unit_kind=74, race="P", hp_frac=0.8,
                x=20.0, y=20.0, chosen_action=1,
            )
            r3["actor_feats"] = list(r3["actor_feats"]) + [0.0] * 8
            r3["enemy_tags"] = [501, 502, 0, 0, 0, 0, 0, 0]
            r3["enemy_mask"] = [1.0, 1.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0]
            r3["enemy_idx"] = [pcs.unit_idx(48), pcs.unit_idx(48), 0, 0, 0, 0, 0, 0]

            p_log = tmp / "p1_pro_traj.jsonl"
            p_log.write_text("\n".join(json.dumps(x) for x in (r1, r2, r3)) + "\n")
            recs, st = parse_traj_jsonl(p_log, side=1)
            self.assertEqual(st["malformed_skipped"], 0)
            self.assertEqual(len(recs), 3)
            self.assertEqual(recs[0]["actor_feats"].shape, (50,))
            self.assertEqual(recs[0]["enemy_feats"].shape, (8, 18))
            # Strict causality: r1 at tick 240 sees 0.0 focus; r2 sees r1's shot on 501; r3 sees both!
            self.assertEqual(float(recs[0]["enemy_feats"][0, 16]), 0.0)
            self.assertGreater(float(recs[1]["enemy_feats"][0, 16]), 0.1)
            self.assertEqual(float(recs[1]["enemy_feats"][1, 17]), 0.0)
            self.assertGreater(float(recs[2]["enemy_feats"][0, 16]), 0.1)
            self.assertEqual(float(recs[2]["enemy_feats"][1, 17]), 1.0)

            # 2. Native 50d + 18d passes through untouched
            r_nat = copy.deepcopy(r1)
            r_nat["enemy_feats"] = [list(row) + [0.77, 1.0] for row in r1["enemy_feats"]]
            p_nat = tmp / "p1_nat.jsonl"
            p_nat.write_text(json.dumps(r_nat) + "\n")
            recs_nat, st_nat = parse_traj_jsonl(p_nat, side=1)
            self.assertEqual(st_nat["malformed_skipped"], 0)
            self.assertAlmostEqual(float(recs_nat[0]["enemy_feats"][0, 16]), 0.77, places=5)
            self.assertAlmostEqual(float(recs_nat[0]["enemy_feats"][0, 17]), 1.0, places=5)

            # 3. Synthetic train duel accepted ONLY with allow_synthetic=True + source="synthetic-*"
            synth_dir = tmp / "rollouts_synth" / "hz-01"
            _write_duel(
                synth_dir,
                scenario_id="hz-01",
                origin_match_id=shas["train_a"],
                p1_rows=[r1, r2, r3],
                p2_rows=[],
                deaths=[],
            )
            for fn in ("case.json", "arena.json"):
                doc = json.loads((synth_dir / fn).read_text())
                doc["scenarios"][0].pop("origin_match_id", None)
                doc["scenarios"][0]["source"] = "synthetic-hazard-train"
                (synth_dir / fn).write_text(json.dumps(doc))

            with self.assertRaises(ValueError):
                discover_duels([tmp / "rollouts_synth"], splits, reserved, allow_synthetic=False)

            duels_ok = discover_duels([tmp / "rollouts_synth"], splits, reserved, allow_synthetic=True)
            self.assertEqual(len(duels_ok), 1)
            self.assertEqual(duels_ok[0]["origin_match_id"], "synthetic:hz-01")
            lt, lsum = build_live_transitions(
                [tmp / "rollouts_synth"], splits_path=sp, reserved_path=rp, allow_synthetic=True
            )
            self.assertEqual(tuple(lt["actor_feats"].shape), (3, 50))
            self.assertEqual(tuple(lt["enemy_feats"].shape), (3, 8, 18))
            self.assertEqual(lsum["feature_dims"]["actor_feat_dim"], 50)
            self.assertEqual(lsum["feature_dims"]["enemy_feat_dim"], 18)
            self.assertGreater(lsum["feature_dims"]["in_hazard_frac"], 0.0)
            self.assertGreater(lsum["feature_dims"]["slot16_focus_active_frac"], 0.0)
            self.assertGreater(lsum["feature_dims"]["slot17_aoe_marked_frac"], 0.0)

            # 4. Forbidden HSC28/val/RESERVED STILL hard-refused even with allow_synthetic=True!
            bad_dir = tmp / "rollouts_bad" / "hsc28-leak"
            _write_duel(bad_dir, scenario_id="hsc28-leak", origin_match_id=shas["train_a"], p1_rows=[r1], p2_rows=[], deaths=[])
            with self.assertRaises(ValueError):
                discover_duels([tmp / "rollouts_bad"], splits, reserved, allow_synthetic=True)

            val_dir = tmp / "rollouts_val" / "v1"
            _write_duel(val_dir, scenario_id="v1", origin_match_id=shas["val_a"], p1_rows=[r1], p2_rows=[], deaths=[])
            with self.assertRaises(ValueError):
                discover_duels([tmp / "rollouts_val"], splits, reserved, allow_synthetic=True)


if __name__ == "__main__":
    unittest.main()
