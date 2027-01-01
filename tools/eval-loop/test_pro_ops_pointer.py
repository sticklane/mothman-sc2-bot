"""Unit tests for Wave W09 Contract D Looped OpsPointer trainer and exporter."""

from __future__ import annotations

import copy
import json
import tempfile
import unittest
from pathlib import Path
from typing import Any

import numpy as np
import torch
import torch.nn.functional as F
from train_pro_ops_pointer import (
    DEFAULT_REINFORCE_NAMES,
    DEFAULT_TASK_NAMES,
    DEFAULT_TASK_NAMES_V2,
    GLOBAL_FEAT_DIM,
    GLOBAL_FEAT_DIM_V2,
    GLOBAL_FEAT_DIM_V3,
    MAX_NODES,
    NODE_FEAT_DIM,
    NODE_FEAT_DIM_V2,
    NODE_FEAT_DIM_V3,
    NUM_POINTER_TASKS,
    NUM_POINTER_TASKS_V2,
    NUM_POINTER_TASKS_V3,
    NUM_REINFORCE_MODES,
    SCHEMA_NAME,
    SCHEMA_NAME_V2,
    SCHEMA_NAME_V3,
    SCHEMA_VERSION,
    SCHEMA_VERSION_V2,
    SCHEMA_VERSION_V3,
    STEP_LOOPS,
    LoopedOpsPointerNet,
    _export_linear,
    _export_ln,
    _round_list,
    load_ops_net_from_bundle,
    reference_ops_forward,
    train_and_export,
    validate_ops_bundle,
)


def _make_bundle_from_net(net: LoopedOpsPointerNet) -> dict[str, Any]:
    return {
        "schema": SCHEMA_VERSION,
        "name": SCHEMA_NAME,
        "step_loops": STEP_LOOPS,
        "max_nodes": MAX_NODES,
        "node_feat_dim": NODE_FEAT_DIM,
        "global_feat_dim": GLOBAL_FEAT_DIM,
        "task_names": list(DEFAULT_TASK_NAMES),
        "reinforce_names": list(DEFAULT_REINFORCE_NAMES),
        "dims": {
            "d": net.d,
            "n_heads": net.n_heads,
            "ff_dim": net.ff_dim,
            "loop_steps": net.loop_steps,
            "reinforce_h": net.reinforce_h,
        },
        "norm": {
            "node_mean": _round_list(np.zeros(NODE_FEAT_DIM, dtype=np.float32), 6),
            "node_inv_std": _round_list(np.ones(NODE_FEAT_DIM, dtype=np.float32), 6),
            "global_mean": _round_list(np.zeros(GLOBAL_FEAT_DIM, dtype=np.float32), 6),
            "global_inv_std": _round_list(np.ones(GLOBAL_FEAT_DIM, dtype=np.float32), 6),
        },
        "weights": {
            "node_fc": _export_linear(net.node_fc, 6),
            "node_ln": _export_ln(net.node_ln, 6),
            "attn_ln": _export_ln(net.attn_ln, 6),
            "attn_qkv": _export_linear(net.attn_qkv, 6),
            "attn_proj": _export_linear(net.attn_proj, 6),
            "ffn_ln": _export_ln(net.ffn_ln, 6),
            "ffn_fc1": _export_linear(net.ffn_fc1, 6),
            "ffn_fc2": _export_linear(net.ffn_fc2, 6),
            "pointer_head": _export_linear(net.pointer_head, 6),
            "reinforce_fc": _export_linear(net.reinforce_fc, 6),
            "reinforce_ln": _export_ln(net.reinforce_ln, 6),
            "reinforce_head": _export_linear(net.reinforce_head, 6),
            **(
                {"step_emb": _round_list(net.step_emb.detach().cpu().numpy(), 6)}
                if net.step_emb is not None
                else {}
            ),
        },
        "calibration": {
            "pointer_temps": [1.05, 0.95, 1.10, 1.00, 0.90, 1.15],
            "reinforce_temp": 1.08,
        },
    }


def _write_synthetic_ops_dataset(
    path: Path,
    *,
    n_train: int = 180,
    n_val: int = 90,
    test_origins: int = 0,
    reserved_origins: int = 0,
) -> Path:
    rng = np.random.default_rng(99)
    total = n_train + n_val
    nf = rng.normal(0.0, 0.4, size=(total, MAX_NODES, NODE_FEAT_DIM)).astype(np.float32)
    gf = rng.normal(0.0, 0.4, size=(total, GLOBAL_FEAT_DIM)).astype(np.float32)
    nm = np.zeros((total, MAX_NODES), dtype=np.float32)
    y_node = np.full((total, NUM_POINTER_TASKS), -1, dtype=np.int64)
    y_nval = np.zeros((total, NUM_POINTER_TASKS), dtype=np.bool_)

    for i in range(total):
        k = int(rng.integers(10, MAX_NODES + 1))
        nm[i, :k] = 1.0
        nf[i, k:, :] = 0.0
        for t in range(NUM_POINTER_TASKS):
            if rng.random() < 0.75:
                y_node[i, t] = int(rng.integers(0, k))
                y_nval[i, t] = True

    y_reinf = rng.integers(0, NUM_REINFORCE_MODES, size=total, dtype=np.int64)
    y_rval = rng.random(total) < 0.80
    split = np.zeros(total, dtype=np.int8)
    split[n_train:] = 1

    np.savez_compressed(
        path,
        node_feats=nf,
        global_feats=gf,
        node_mask=nm,
        y_node_target=y_node,
        y_node_valid=y_nval,
        y_reinforce_mode=y_reinf,
        y_reinforce_valid=y_rval,
        split=split,
        task_names=np.asarray(DEFAULT_TASK_NAMES),
        reinforce_names=np.asarray(DEFAULT_REINFORCE_NAMES),
    )
    summary = {
        "total_rows": total,
        "leakage_audit": {
            "test_origins": test_origins,
            "reserved_origins": reserved_origins,
        },
    }
    summary_path = path.parent / "ops_pointer_v1_summary.json"
    summary_path.write_text(json.dumps(summary, indent=2) + "\n")
    return summary_path


class TestProOpsPointer(unittest.TestCase):
    def test_validate_ops_bundle_accepts_contract_d_and_rejects_malformed(self) -> None:
        torch.manual_seed(5)
        net = LoopedOpsPointerNet(
            d=16, n_heads=4, ff_dim=16, loop_steps=3, reinforce_h=12, dropout=0.0
        )
        bundle = _make_bundle_from_net(net)
        validate_ops_bundle(bundle)

        bad_schema = copy.deepcopy(bundle)
        bad_schema["schema"] = 9
        with self.assertRaises(ValueError):
            validate_ops_bundle(bad_schema)

        bad_heads = copy.deepcopy(bundle)
        bad_heads["dims"]["n_heads"] = 5
        with self.assertRaises(ValueError):
            validate_ops_bundle(bad_heads)

        bad_shape = copy.deepcopy(bundle)
        bad_shape["weights"]["pointer_head"]["w"] = bad_shape["weights"]["pointer_head"]["w"][:-1]
        with self.assertRaises(ValueError):
            validate_ops_bundle(bad_shape)

        bad_cal = copy.deepcopy(bundle)
        bad_cal["calibration"]["pointer_temps"][0] = 0.0
        with self.assertRaises(ValueError):
            validate_ops_bundle(bad_cal)

    def test_pytorch_numpy_exact_parity_with_masked_nodes_and_zero_nodes(self) -> None:
        torch.manual_seed(13)
        net = LoopedOpsPointerNet(
            d=24, n_heads=4, ff_dim=24, loop_steps=3, reinforce_h=16, use_step_emb=True, dropout=0.0
        ).eval()
        bundle = _make_bundle_from_net(net)
        reloaded = load_ops_net_from_bundle(bundle).eval()

        rng = np.random.default_rng(77)
        max_diff = 0.0
        pt_t = torch.tensor(bundle["calibration"]["pointer_temps"], dtype=torch.float32)
        rt = float(bundle["calibration"]["reinforce_temp"])

        for k in (16, 14, 11, 8, 1, 0):
            nf = rng.normal(0.0, 1.0, size=(MAX_NODES, NODE_FEAT_DIM)).astype(np.float32)
            gf = rng.normal(0.0, 1.0, size=(GLOBAL_FEAT_DIM,)).astype(np.float32)
            nm = np.zeros((MAX_NODES,), dtype=np.float32)
            if k > 0:
                nm[:k] = 1.0
            # Deliberately put non-zero garbage in masked slots to verify strict mask invariance!
            ref = reference_ops_forward(bundle, nf, gf, nm)
            with torch.no_grad():
                nm_t = torch.from_numpy(nm).unsqueeze(0)
                xn_t = torch.from_numpy(nf * nm[:, None]).unsqueeze(0)
                xg_t = torch.from_numpy(gf).unsqueeze(0)
                nl_p, rl_p = reloaded(xn_t, xg_t, nm_t)
                valid = nm > 0.5
                np_ref = np.asarray(ref["node_probs"], dtype=np.float32)
                if k > 0:
                    nl_ref = np.asarray(ref["node_logits"], dtype=np.float32)
                    max_diff = max(
                        max_diff, float(np.max(np.abs(nl_ref[:, valid] - nl_p[0, :, valid].numpy())))
                    )
                    scaled = (nl_p[0] / pt_t.unsqueeze(-1)).masked_fill(
                        nm_t[0].unsqueeze(0) <= 0.5, -1e9
                    )
                    probs_pt = F.softmax(scaled, dim=-1).numpy()
                    probs_pt[:, ~valid] = 0.0
                    max_diff = max(max_diff, float(np.max(np.abs(np_ref - probs_pt))))
                    # Masked slots must have strictly 0.0 probability
                    if k < MAX_NODES:
                        self.assertEqual(float(np.max(np.abs(np_ref[:, ~valid]))), 0.0)
                    # Valid slots sum to 1.0 per task
                    self.assertTrue(np.allclose(np_ref.sum(axis=1), 1.0, atol=1e-4))
                else:
                    self.assertEqual(float(np.max(np.abs(np_ref))), 0.0)
                max_diff = max(
                    max_diff,
                    float(np.max(np.abs(np.asarray(ref["reinforce_logits"]) - rl_p[0].numpy()))),
                    float(
                        np.max(
                            np.abs(
                                np.asarray(ref["reinforce_probs"])
                                - F.softmax(rl_p[0] / rt, dim=-1).numpy()
                            )
                        )
                    ),
                )
        self.assertLess(max_diff, 1e-5)

    def test_refuses_leaked_ops_dataset(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tdir = Path(tmp)
            npz = tdir / "ops_pointer_v1.npz"
            _write_synthetic_ops_dataset(npz, reserved_origins=1)
            with self.assertRaisesRegex(ValueError, "leaked"):
                train_and_export(npz, tdir / "out", epochs=1, device_str="cpu")

    def test_train_and_export_end_to_end_synthetic(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tdir = Path(tmp)
            npz = tdir / "ops_pointer_v1.npz"
            _write_synthetic_ops_dataset(npz, n_train=160, n_val=80)
            out_dir = tdir / "exported"
            report = train_and_export(
                npz,
                out_dir,
                d=16,
                n_heads=4,
                ff_dim=16,
                loop_steps=3,
                reinforce_h=12,
                epochs=2,
                batch_size=64,
                device_str="cpu",
            )
            m_path = out_dir / "ops_pointer_v1.json"
            g_path = out_dir / "golden_vectors.json"
            e_path = out_dir / "evaluation.json"
            self.assertTrue(m_path.is_file())
            self.assertTrue(g_path.is_file())
            self.assertTrue(e_path.is_file())

            m_text = m_path.read_text()
            g_text = g_path.read_text()
            home_prefix = str(Path.home())
            self.assertNotIn(home_prefix, m_text)
            self.assertNotIn(home_prefix, g_text)

            bundle = json.loads(m_text)
            validate_ops_bundle(bundle)
            golden = json.loads(g_text)
            self.assertEqual(len(golden["cases"]), 30)
            self.assertLess(report["golden_parity_max_abs_diff"], 1e-4)

            for case in golden["cases"]:
                ref = reference_ops_forward(
                    bundle, case["node_feats"], case["global_feats"], case["node_mask"]
                )
                diff = float(
                    np.max(
                        np.abs(
                            np.asarray(ref["node_probs"])
                            - np.asarray(case["expected"]["node_probs"])
                        )
                    )
                )
                self.assertLess(diff, 1e-5)

    def test_train_and_export_end_to_end_synthetic_v2(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tdir = Path(tmp)
            npz = tdir / "ops_pointer_v2.npz"
            rng = np.random.default_rng(109)
            n_train, n_val = 160, 80
            total = n_train + n_val
            nf = rng.normal(0.0, 0.4, size=(total, MAX_NODES, NODE_FEAT_DIM_V2)).astype(np.float32)
            gf = rng.normal(0.0, 0.4, size=(total, GLOBAL_FEAT_DIM_V2)).astype(np.float32)
            nm = np.zeros((total, MAX_NODES), dtype=np.float32)
            y_node = np.full((total, NUM_POINTER_TASKS_V2), -1, dtype=np.int64)
            y_nval = np.zeros((total, NUM_POINTER_TASKS_V2), dtype=np.bool_)
            for i in range(total):
                k = int(rng.integers(10, MAX_NODES + 1))
                nm[i, :k] = 1.0
                nf[i, k:, :] = 0.0
                for t in range(NUM_POINTER_TASKS_V2):
                    if rng.random() < 0.75:
                        y_node[i, t] = int(rng.integers(0, k))
                        y_nval[i, t] = True
            y_reinf = rng.integers(0, NUM_REINFORCE_MODES, size=total, dtype=np.int64)
            y_rval = rng.random(total) < 0.80
            split = np.zeros(total, dtype=np.int8)
            split[n_train:] = 1
            np.savez_compressed(
                npz,
                node_feats=nf,
                global_feats=gf,
                node_mask=nm,
                y_node_target=y_node,
                y_node_valid=y_nval,
                y_reinforce_mode=y_reinf,
                y_reinforce_valid=y_rval,
                split=split,
                task_names=np.asarray(DEFAULT_TASK_NAMES_V2),
                reinforce_names=np.asarray(DEFAULT_REINFORCE_NAMES),
            )
            (tdir / "ops_pointer_v2_summary.json").write_text(
                json.dumps(
                    {"total_rows": total, "leakage_audit": {"test_origins": 0, "reserved_origins": 0}}
                )
            )
            out_dir = tdir / "exported_v2"
            report = train_and_export(
                npz,
                out_dir,
                d=16,
                n_heads=4,
                ff_dim=16,
                loop_steps=3,
                reinforce_h=12,
                use_step_emb=True,
                epochs=2,
                batch_size=64,
                device_str="cpu",
            )
            m_path = out_dir / "ops_pointer_v2.json"
            self.assertTrue(m_path.is_file())
            bundle = json.loads(m_path.read_text())
            validate_ops_bundle(bundle)
            self.assertEqual(bundle["schema"], SCHEMA_VERSION_V2)
            self.assertEqual(bundle["name"], SCHEMA_NAME_V2)
            self.assertEqual(bundle["node_feat_dim"], NODE_FEAT_DIM_V2)
            self.assertEqual(bundle["global_feat_dim"], GLOBAL_FEAT_DIM_V2)
            self.assertEqual(len(bundle["task_names"]), NUM_POINTER_TASKS_V2)
            self.assertIn("step_emb", bundle["weights"])
            self.assertLess(report["golden_parity_max_abs_diff"], 1e-4)
            self.assertIn("stale_enemy_main_delta_p_recon_slot2", report["counterfactual_probes"])
            self.assertIn("fresh_exp_delta_p_next_expand_slot4", report["counterfactual_probes"])

    def test_train_and_export_end_to_end_synthetic_v3_and_rust_scramble_helper(self) -> None:
        import audit_w16_live_parity as ALP
        import pro_ops_extract as POE

        with tempfile.TemporaryDirectory() as tmp:
            tdir = Path(tmp)
            npz = tdir / "ops_pointer_v3.npz"
            rng = np.random.default_rng(303)
            n_train, n_val = 160, 80
            total = n_train + n_val
            nf = rng.uniform(0.0, 1.0, size=(total, MAX_NODES, NODE_FEAT_DIM_V3)).astype(np.float32)
            gf = rng.uniform(0.0, 1.0, size=(total, GLOBAL_FEAT_DIM_V3)).astype(np.float32)
            gf[:, 16] = 1.0
            nm = np.zeros((total, MAX_NODES), dtype=np.float32)
            y_node = np.full((total, NUM_POINTER_TASKS_V3), -1, dtype=np.int64)
            y_nval = np.zeros((total, NUM_POINTER_TASKS_V3), dtype=np.bool_)
            for i in range(total):
                k = int(rng.integers(10, MAX_NODES + 1))
                nm[i, :k] = 1.0
                nf[i, k:, :] = 0.0
                for t in range(NUM_POINTER_TASKS_V3):
                    if rng.random() < 0.75:
                        y_node[i, t] = int(rng.integers(0, k))
                        y_nval[i, t] = True
            y_reinf = rng.integers(0, NUM_REINFORCE_MODES, size=total, dtype=np.int64)
            y_rval = rng.random(total) < 0.80
            split = np.zeros(total, dtype=np.int8)
            split[n_train:] = 1
            np.savez_compressed(
                npz,
                node_feats=nf,
                global_feats=gf,
                node_mask=nm,
                y_node_target=y_node,
                y_node_valid=y_nval,
                y_reinforce_mode=y_reinf,
                y_reinforce_valid=y_rval,
                split=split,
                tick=rng.integers(1344, 25000, size=total, dtype=np.int32),
                matchup_id=rng.integers(0, 9, size=total, dtype=np.int8),
                own_strat_id=rng.integers(1, 5, size=total, dtype=np.int8),
                opp_strat_id=rng.integers(1, 5, size=total, dtype=np.int8),
                milestone_flags=rng.integers(0, 16, size=total, dtype=np.uint8),
                node_feature_names=np.asarray(POE.NODE_FEATURE_NAMES_V3),
                global_feature_names=np.asarray(POE.GLOBAL_FEATURE_NAMES_V3),
                task_names=np.asarray(DEFAULT_TASK_NAMES_V2),
                reinforce_names=np.asarray(DEFAULT_REINFORCE_NAMES),
                strategy_names=np.asarray(POE.PME.STRATEGY_ARCHETYPE_NAMES),
                matchup_names=np.asarray(POE.PME.MATCHUP_NAMES),
            )
            (tdir / "ops_pointer_v3_summary.json").write_text(
                json.dumps(
                    {
                        "total_rows": total,
                        "leakage_audit": {
                            "test_origins": 0,
                            "reserved_origins": 0,
                            "hsc28_origins": 0,
                            "year_2026_plus": 0,
                            "blind_origins": 0,
                        },
                    }
                )
            )
            out_dir = tdir / "exported_v3"
            report = train_and_export(
                npz,
                out_dir,
                d=16,
                n_heads=4,
                ff_dim=16,
                loop_steps=3,
                reinforce_h=12,
                use_step_emb=True,
                epochs=2,
                batch_size=64,
                enemy_race_mask_prob=0.15,
                reinforce_class_power=0.60,
                reinforce_max_weight=5.0,
                device_str="cpu",
                cpu_threads=2,
            )
            bundle = json.loads((out_dir / "ops_pointer_v3.json").read_text())
            validate_ops_bundle(bundle)
            self.assertEqual(bundle["schema"], SCHEMA_VERSION_V3)
            self.assertEqual(bundle["name"], SCHEMA_NAME_V3)
            self.assertEqual(bundle["node_feat_dim"], NODE_FEAT_DIM_V3)
            self.assertEqual(bundle["global_feat_dim"], GLOBAL_FEAT_DIM_V3)
            self.assertLess(report["golden_parity_max_abs_diff"], 1e-4)
            self.assertLessEqual(max(bundle["norm"]["global_inv_std"]), 50.0)
            self.assertAlmostEqual(bundle["norm"]["global_mean"][16], 0.5, places=4)
            self.assertAlmostEqual(bundle["norm"]["global_inv_std"][16], 2.0, places=4)
            self.assertIn("harass_minus_siege_delta_p_stream", report["counterfactual_probes"])
            self.assertIn("by_window", report["val_stratified"])

            # Verify Rust map_graph.rs v2 scramble helper preserves shapes & masks cleanly
            nf_s, gf_s = ALP.scramble_ops_for_rust_map_graph_v2(nf[:4], gf[:4], nm[:4])
            self.assertEqual(nf_s.shape, (4, MAX_NODES, NODE_FEAT_DIM_V2))
            self.assertEqual(gf_s.shape, (4, GLOBAL_FEAT_DIM_V2))
            self.assertTrue(np.isfinite(nf_s).all() and np.isfinite(gf_s).all())

    def test_train_and_export_end_to_end_synthetic_v4_edge_bias_and_audit(self) -> None:
        import pro_ops_audit as POA
        from train_pro_ops_pointer import (
            DEFAULT_EDGE_FEATURE_NAMES_V4,
            EDGE_FEAT_DIM_V4,
            GLOBAL_FEAT_DIM_V4,
            NODE_FEAT_DIM_V4,
            SCHEMA_NAME_V4,
            SCHEMA_VERSION_V4,
        )

        with tempfile.TemporaryDirectory() as tmp:
            tdir = Path(tmp)
            rng = np.random.default_rng(404)
            n_tr, n_va = 128, 64
            total = n_tr + n_va
            nf = rng.normal(0.0, 0.5, size=(total, MAX_NODES, NODE_FEAT_DIM_V4)).astype(np.float32)
            nm = np.zeros((total, MAX_NODES), dtype=np.float32)
            for i in range(total):
                k = 8 + (i % 8)
                nm[i, :k] = 1.0
            gf = rng.normal(0.0, 0.5, size=(total, GLOBAL_FEAT_DIM_V4)).astype(np.float32)
            gf[:, 0:3] = 0.0
            for i in range(total):
                gf[i, i % 3] = 1.0
            ticks = np.tile(np.array([2240, 9000, 16000, 23500], dtype=np.int32), total // 4)
            gf[:, 6] = (np.log1p(ticks.astype(np.float64) / 1344.0) / 3.0).astype(np.float32)
            gf[:, 16] = 1.0

            # Compact graph_edge_feats [G, 16, 16, 6] + graph_id [N]
            n_graphs = 8
            graph_edge_feats = rng.uniform(-0.5, 1.0, size=(n_graphs, MAX_NODES, MAX_NODES, EDGE_FEAT_DIM_V4)).astype(np.float32)
            graph_id = np.arange(total, dtype=np.int32) % n_graphs

            yt = np.zeros((total, 8), dtype=np.int64)
            for i in range(total):
                k = int(nm[i].sum())
                yt[i] = rng.integers(0, k, size=(8,), dtype=np.int64)
            yv = np.ones((total, 8), dtype=np.bool_)
            yr = rng.integers(0, 3, size=(total,), dtype=np.int64)
            yrv = np.ones((total,), dtype=np.bool_)
            split = np.array([0] * n_tr + [1] * n_va, dtype=np.int8)

            npz = tdir / "ops_pointer_v4.npz"
            np.savez_compressed(
                npz,
                node_feats=nf,
                node_mask=nm,
                global_feats=gf,
                graph_edge_feats=graph_edge_feats,
                graph_id=graph_id,
                y_node_target=yt,
                y_node_valid=yv,
                y_reinforce_mode=yr,
                y_reinforce_valid=yrv,
                split=split,
                tick=ticks,
                matchup_id=rng.integers(0, 9, size=(total,), dtype=np.int8),
                own_strat_id=rng.integers(0, 3, size=(total,), dtype=np.int8),
                opp_strat_id=rng.integers(0, 3, size=(total,), dtype=np.int8),
                milestone_flags=np.zeros((total,), dtype=np.uint8),
                strategy_names=np.asarray(["Unknown", "Stargate", "Ling-Bane-Hydra"]),
                matchup_names=np.asarray(["PvP", "PvT", "PvZ", "TvP", "TvT", "TvZ", "ZvP", "ZvT", "ZvZ"]),
                node_feature_names=np.asarray([f"nf_{i}" for i in range(NODE_FEAT_DIM_V4)]),
                global_feature_names=np.asarray([f"gf_{i}" for i in range(GLOBAL_FEAT_DIM_V4)]),
                edge_feature_names=np.asarray(DEFAULT_EDGE_FEATURE_NAMES_V4),
                task_names=np.asarray([
                    "main_push",
                    "flank_backstab",
                    "runby_target",
                    "rally_hub",
                    "defend_anchor",
                    "spot_target",
                    "active_recon_target",
                    "next_expand_or_anchor_target",
                ]),
                reinforce_names=np.asarray(["stream", "batch_hold", "divert_home"]),
            )
            summary_path = tdir / "ops_pointer_v4_summary.json"
            summary_path.write_text(
                json.dumps(
                    {
                        "total_rows": total,
                        "leakage_audit": {
                            "test_origins": 0,
                            "reserved_origins": 0,
                            "hsc28_origins": 0,
                            "year_2026_plus": 0,
                            "blind_origins": 0,
                        },
                    }
                )
            )
            out_dir = tdir / "exported_v4"
            report = train_and_export(
                npz,
                out_dir,
                summary_path=summary_path,
                d=16,
                n_heads=4,
                ff_dim=16,
                loop_steps=3,
                reinforce_h=12,
                edge_h=8,
                use_step_emb=True,
                epochs=1,
                batch_size=64,
                device_str="cpu",
                cpu_threads=2,
            )
            bundle_path = out_dir / "ops_pointer_v4.json"
            bundle = json.loads(bundle_path.read_text())
            validate_ops_bundle(bundle)
            self.assertEqual(bundle["schema"], SCHEMA_VERSION_V4)
            self.assertEqual(bundle["name"], SCHEMA_NAME_V4)
            self.assertEqual(bundle["node_feat_dim"], NODE_FEAT_DIM_V4)
            self.assertEqual(bundle["edge_feat_dim"], EDGE_FEAT_DIM_V4)
            self.assertEqual(bundle["dims"]["edge_h"], 8)
            self.assertIn("edge_fc1", bundle["weights"])
            self.assertIn("edge_fc2", bundle["weights"])
            self.assertEqual(np.asarray(bundle["calibration"]["phase_pointer_temps"]).shape, (4, 8))
            self.assertEqual(len(bundle["calibration"]["phase_reinforce_temps"]), 4)
            self.assertLess(report["golden_parity_max_abs_diff"], 1e-4)

            # Reject bad edge_fc2 shape
            bad_edge = copy.deepcopy(bundle)
            bad_edge["weights"]["edge_fc2"]["w"] = bad_edge["weights"]["edge_fc2"]["w"][:-1]
            with self.assertRaises(ValueError):
                validate_ops_bundle(bad_edge)

            # Verify full roundtrip through O1-O4 audit harness (30 golden vectors + parity <= 1e-4)
            ev = POA.evaluate_ops_bundle(bundle_path, npz, summary_json=summary_path)
            self.assertTrue(ev["all_finite"])
            self.assertTrue(ev["leakage"]["passed"])
            self.assertEqual(ev["parity"]["checked_golden_vectors"], 30)
            self.assertLessEqual(ev["parity"]["max_abs_diff"], 1e-4)

    def test_v6_matchup_onehot_and_per_matchup_calibration_roundtrip(self) -> None:
        import pro_ops_audit as POA
        import pro_ops_extract as POE
        from train_pro_ops_pointer import (
            DEFAULT_EDGE_FEATURE_NAMES_V4,
            EDGE_FEAT_DIM_V4,
            GLOBAL_FEAT_DIM_V4,
            GLOBAL_FEAT_DIM_V6,
            MATCHUP_NAMES_V6,
            NODE_FEAT_DIM_V6,
            SCHEMA_NAME_V6,
            SCHEMA_VERSION_V6,
        )

        with tempfile.TemporaryDirectory() as td:
            td_p = Path(td)
            rng = np.random.default_rng(606)
            n_tr, n_va = 180, 108
            total = n_tr + n_va
            nf = rng.normal(0.0, 0.5, size=(total, MAX_NODES, NODE_FEAT_DIM_V6)).astype(np.float32)
            nm = np.zeros((total, MAX_NODES), dtype=np.float32)
            for i in range(total):
                nm[i, : (8 + (i % 8))] = 1.0
            gf = rng.normal(0.0, 0.5, size=(total, GLOBAL_FEAT_DIM_V4)).astype(np.float32)
            gf[:, 0:6] = 0.0
            for i in range(total):
                gf[i, i % 3] = 1.0
                gf[i, 3 + ((i // 3) % 3)] = 1.0
            ticks = np.tile(np.array([2240, 9000, 16000, 23500], dtype=np.int32), total // 4)
            gf[:, 6] = (np.log1p(ticks.astype(np.float64) / 1344.0) / 3.0).astype(np.float32)
            gf[:, 16] = 1.0
            n_graphs = 8
            graph_edge_feats = rng.uniform(-0.5, 1.0, size=(n_graphs, MAX_NODES, MAX_NODES, EDGE_FEAT_DIM_V4)).astype(np.float32)
            graph_id = np.arange(total, dtype=np.int32) % n_graphs
            yt = np.zeros((total, 8), dtype=np.int64)
            for i in range(total):
                yt[i] = rng.integers(0, int(nm[i].sum()), size=(8,), dtype=np.int64)
            yv = np.ones((total, 8), dtype=np.bool_)
            yr = rng.integers(0, 3, size=(total,), dtype=np.int64)
            yrv = np.ones((total,), dtype=np.bool_)
            split = np.array([0] * n_tr + [1] * n_va, dtype=np.int8)

            npz_v5 = td_p / "ops_pointer_v5.npz"
            np.savez_compressed(
                npz_v5,
                node_feats=nf,
                node_mask=nm,
                global_feats=gf,
                graph_edge_feats=graph_edge_feats,
                graph_id=graph_id,
                y_node_target=yt,
                y_node_valid=yv,
                y_reinforce_mode=yr,
                y_reinforce_valid=yrv,
                split=split,
                tick=ticks,
                matchup_id=(np.arange(total, dtype=np.int8) % 9),
                own_strat_id=rng.integers(0, 3, size=(total,), dtype=np.int8),
                opp_strat_id=rng.integers(0, 3, size=(total,), dtype=np.int8),
                milestone_flags=np.zeros((total,), dtype=np.uint8),
                strategy_names=np.asarray(["Unknown", "Stargate", "Ling-Bane-Hydra"]),
                matchup_names=np.asarray(["PvP", "PvT", "PvZ", "TvP", "TvT", "TvZ", "ZvP", "ZvT", "ZvZ"]),
                node_feature_names=np.asarray(POE.NODE_FEATURE_NAMES_V5),
                global_feature_names=np.asarray(POE.GLOBAL_FEATURE_NAMES_V3),
                edge_feature_names=np.asarray(DEFAULT_EDGE_FEATURE_NAMES_V4),
                task_names=np.asarray(DEFAULT_TASK_NAMES_V2),
                reinforce_names=np.asarray(DEFAULT_REINFORCE_NAMES),
            )
            summary_v5 = td_p / "ops_pointer_v5_summary.json"
            summary_v5.write_text(
                json.dumps(
                    {
                        "total_rows": total,
                        "leakage_audit": {
                            "test_origins": 0,
                            "reserved_origins": 0,
                            "hsc28_origins": 0,
                            "year_2026_plus": 0,
                            "blind_origins": 0,
                        },
                    }
                )
            )
            npz_v6 = td_p / "ops_pointer_v6.npz"
            sum_v6 = td_p / "ops_pointer_v6_summary.json"
            POE.upgrade_ops_v5_to_v6_npz(npz_v5, npz_v6, v5_summary=summary_v5, v6_summary=sum_v6)

            out_dir = td_p / "out_v6"
            report = train_and_export(
                npz_v6,
                out_dir,
                summary_path=sum_v6,
                d=16,
                n_heads=4,
                ff_dim=16,
                loop_steps=3,
                reinforce_h=12,
                edge_h=8,
                use_step_emb=True,
                epochs=1,
                batch_size=64,
                device_str="cpu",
                cpu_threads=2,
            )
            bundle_path = out_dir / "ops_pointer_v6.json"
            bundle = json.loads(bundle_path.read_text())
            validate_ops_bundle(bundle)
            self.assertEqual(bundle["schema"], SCHEMA_VERSION_V6)
            self.assertEqual(bundle["name"], SCHEMA_NAME_V6)
            self.assertEqual(bundle["node_feat_dim"], NODE_FEAT_DIM_V6)
            self.assertEqual(bundle["global_feat_dim"], GLOBAL_FEAT_DIM_V6)
            self.assertEqual(bundle["matchup_names"], list(MATCHUP_NAMES_V6))
            cal = bundle["calibration"]
            self.assertEqual(np.asarray(cal["matchup_pointer_temps"]).shape, (9, 8))
            self.assertEqual(len(cal["matchup_reinforce_temps"]), 9)
            self.assertEqual(np.asarray(cal["matchup_pointer_calibrated_thresholds"]).shape, (9, 8))
            self.assertEqual(np.asarray(cal["matchup_reinforce_base_rates"]).shape, (9, 3))
            self.assertLess(report["golden_parity_max_abs_diff"], 1e-4)

            # Verify unrevealed Random (all-0 matchup cols) uses phase fallback cleanly
            gdoc = json.loads((out_dir / "golden_vectors.json").read_text())
            unk_cases = [c for c in gdoc["cases"] if c.get("source") == "random_unrevealed"]
            self.assertEqual(len(unk_cases), 2)
            self.assertEqual(sum(abs(v) for v in unk_cases[0]["global_feats"][22:31]), 0.0)
            ref_u = reference_ops_forward(
                bundle,
                unk_cases[0]["node_feats"],
                unk_cases[0]["global_feats"],
                unk_cases[0]["node_mask"],
                edge_feats_raw=unk_cases[0]["edge_feats"],
            )
            self.assertLess(
                float(np.max(np.abs(np.asarray(ref_u["node_probs"]) - np.asarray(unk_cases[0]["expected"]["node_probs"])))),
                1e-5,
            )

            ev = POA.evaluate_ops_bundle(bundle_path, npz_v6, summary_json=sum_v6)
            self.assertTrue(ev["all_finite"])
            self.assertTrue(ev["leakage"]["passed"])
            self.assertEqual(ev["parity"]["checked_golden_vectors"], len(gdoc["cases"]))
            self.assertLessEqual(ev["parity"]["max_abs_diff"], 1e-4)


if __name__ == "__main__":
    unittest.main()
