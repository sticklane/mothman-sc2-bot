"""Unit tests for tools/eval-loop/pro_ops_audit.py (O1-O4 offline promotion gates)."""

from __future__ import annotations

import copy
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

import numpy as np

HERE = Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

import pro_ops_audit as POA
import train_pro_ops_pointer as TOP


def _passing_ops_eval() -> dict:
    return {
        "model_path": "/tmp/ops_v4.json",
        "model_sha256": "cafebabe5678",
        "schema": 3,
        "bundle_kb": 135.0,
        "dataset_path": "/tmp/ops_v4.npz",
        "train_pro_rows": 440000,
        "val_pro_rows": 115000,
        "all_finite": True,
        "leakage": {
            "passed": True,
            "issues": [],
            "unique_splits": [0, 1],
            "val_pro_rows": 115000,
            "summary_path": "/tmp/ops_v4_summary.json",
            "summary_leakage_audit": {k: 0 for k in POA.LEAKAGE_AUDIT_KEYS},
        },
        "overall": {
            "n": 115000,
            "mean_top1": 0.56,
            "reinforce": {
                "n": 50000,
                "acc": 0.74,
                "macro_f1": 0.61,
                "ece": 0.024,
                "per_class": {
                    "stream": {"n": 8000, "pred_n": 7600, "recall": 0.45, "precision": 0.47, "f1": 0.46},
                    "batch_hold": {"n": 30000, "pred_n": 31000, "recall": 0.82, "precision": 0.80, "f1": 0.81},
                    "divert_home": {"n": 12000, "pred_n": 11400, "recall": 0.55, "precision": 0.58, "f1": 0.56},
                },
            },
        },
        "by_time_bucket": {
            "0-5m": {"n": 38000, "mean_top1": 0.61, "max_task_ece": 0.035},
            "5-10m": {"n": 41000, "mean_top1": 0.56, "max_task_ece": 0.030},
            "10-15m": {
                "n": 20000,
                "mean_top1": 0.53,
                "max_task_ece": 0.034,
                "reinforce": {"n": 9000, "acc": 0.71, "macro_f1": 0.58, "ece": 0.028},
            },
            "15m+": {
                "n": 16000,
                "mean_top1": 0.52,
                "max_task_ece": 0.039,
                "tasks": {
                    "next_expand_or_anchor_target": {"n": 7000, "top1": 0.465, "ece": 0.038},
                    "runby_target": {"n": 3200, "top1": 0.585, "ece": 0.034},
                    "flank_backstab": {"n": 2400, "top1": 0.555, "ece": 0.032},
                },
            },
        },
        "by_race": {"P": {"mean_top1": 0.55}, "T": {"mean_top1": 0.58}, "Z": {"mean_top1": 0.50}},
        "by_race_15m": {
            "Z": {"tasks": {"rally_hub": {"n": 2000, "top1": 0.515, "ece": 0.033}}}
        },
        "by_matchup": {
            "ZvT": {"mean_top1": 0.495},
            "ZvP": {"mean_top1": 0.502},
            "ZvZ": {"mean_top1": 0.510},
            "TvP": {"mean_top1": 0.580},
        },
        "strat_cells": [],
        "parity": {
            "checked_val_samples": 16,
            "checked_golden_vectors": 30,
            "golden_file_present": True,
            "golden_max_diff": 1.2e-6,
            "max_abs_diff": 2.4e-6,
            "worst_field": "sample.node_probs",
        },
    }


def _make_synthetic_ops_npz_and_bundle(root: Path) -> tuple[Path, Path, Path]:
    rng = np.random.default_rng(11)
    n_tr, n_va = 96, 64
    n = n_tr + n_va
    nf = rng.normal(0.0, 1.0, size=(n, TOP.MAX_NODES, TOP.NODE_FEAT_DIM_V3)).astype(np.float32)
    nm = np.zeros((n, TOP.MAX_NODES), dtype=np.float32)
    nm[:, :8] = 1.0
    gf = rng.normal(0.0, 1.0, size=(n, TOP.GLOBAL_FEAT_DIM_V3)).astype(np.float32)
    # Valid one-hot races in cols 0..2
    gf[:, :3] = 0.0
    for i in range(n):
        gf[i, i % 3] = 1.0
    yt = rng.integers(0, 8, size=(n, TOP.NUM_POINTER_TASKS_V3), dtype=np.int64)
    yv = np.ones((n, TOP.NUM_POINTER_TASKS_V3), dtype=np.bool_)
    yr = rng.integers(0, 3, size=(n,), dtype=np.int64)
    yrv = np.ones((n,), dtype=np.bool_)
    split = np.array([0] * n_tr + [1] * n_va, dtype=np.int8)
    ticks = np.tile(np.array([2000, 9000, 16000, 24000], dtype=np.int32), n // 4)

    npz_path = root / "ops_v3.npz"
    np.savez_compressed(
        npz_path,
        node_feats=nf,
        node_mask=nm,
        global_feats=gf,
        y_node_target=yt,
        y_node_valid=yv,
        y_reinforce_mode=yr,
        y_reinforce_valid=yrv,
        split=split,
        node_feature_names=np.asarray([f"nf_{i}" for i in range(TOP.NODE_FEAT_DIM_V3)]),
        global_feature_names=np.asarray([f"gf_{i}" for i in range(TOP.GLOBAL_FEAT_DIM_V3)]),
        task_names=np.asarray(TOP.DEFAULT_TASK_NAMES_V2),
        reinforce_names=np.asarray(TOP.DEFAULT_REINFORCE_NAMES),
        tick=ticks,
        matchup_id=rng.integers(0, 9, size=(n,), dtype=np.int8),
        own_strat_id=rng.integers(0, 3, size=(n,), dtype=np.int8),
        opp_strat_id=rng.integers(0, 3, size=(n,), dtype=np.int8),
        milestone_flags=np.zeros((n,), dtype=np.uint8),
        strategy_names=np.asarray(["Unknown", "Stargate", "Ling-Bane-Hydra"]),
        matchup_names=np.asarray(["PvP", "PvT", "PvZ", "TvP", "TvT", "TvZ", "ZvP", "ZvT", "ZvZ"]),
    )
    summary_path = root / "ops_v3_summary.json"
    summary_path.write_text(
        json.dumps({"leakage_audit": {k: 0 for k in POA.LEAKAGE_AUDIT_KEYS}}),
        encoding="utf-8",
    )

    out_dir = root / "model_v3"
    TOP.train_and_export(
        npz_path,
        out_dir,
        summary_path=summary_path,
        d=16,
        n_heads=4,
        ff_dim=16,
        loop_steps=3,
        reinforce_h=12,
        epochs=1,
        batch_size=32,
        seed=11,
        device_str="cpu",
        cpu_threads=2,
    )
    return npz_path, out_dir / "ops_pointer_v3.json", summary_path


class TestProOpsAudit(unittest.TestCase):
    def test_leakage_guard_fail_closed(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            clean_data = {"split": np.array([0, 0, 1, 1], dtype=np.int8)}
            s_ok = root / "ops_summary.json"
            s_ok.write_text(
                json.dumps({"leakage_audit": {k: 0 for k in POA.LEAKAGE_AUDIT_KEYS}}),
                encoding="utf-8",
            )
            self.assertTrue(POA.verify_ops_dataset_leakage(clean_data, summary_json=s_ok)["passed"])

            # Split == 2 fails closed
            bad_split = {"split": np.array([0, 1, 2], dtype=np.int8)}
            self.assertFalse(POA.verify_ops_dataset_leakage(bad_split, summary_json=s_ok)["passed"])

            # Every leakage key > 0 fails closed
            for key in POA.LEAKAGE_AUDIT_KEYS:
                la = {k: 0 for k in POA.LEAKAGE_AUDIT_KEYS}
                la[key] = 2
                s_bad = root / f"bad_{key}.json"
                s_bad.write_text(json.dumps({"leakage_audit": la}), encoding="utf-8")
                self.assertFalse(
                    POA.verify_ops_dataset_leakage(clean_data, summary_json=s_bad)["passed"],
                    msg=f"expected fail for {key}=2",
                )

    def test_o1_o4_gates_pass_and_fail_closed(self) -> None:
        base = _passing_ops_eval()
        scored = POA.score_ops_gates(base)
        self.assertTrue(scored["all_passed"], msg=scored["failures"])
        self.assertEqual(scored["passed_count"], scored["total_gates"])

        mutations = [
            ("O1a_15m_next_expand_t1", lambda e: e["by_time_bucket"]["15m+"]["tasks"]["next_expand_or_anchor_target"].__setitem__("top1", 0.356)),
            ("O1b_15m_runby_t1", lambda e: e["by_time_bucket"]["15m+"]["tasks"]["runby_target"].__setitem__("top1", 0.509)),
            ("O1c_15m_flank_t1", lambda e: e["by_time_bucket"]["15m+"]["tasks"]["flank_backstab"].__setitem__("top1", 0.479)),
            ("O1d_15m_max_task_ece", lambda e: e["by_time_bucket"]["15m+"].__setitem__("max_task_ece", 0.081)),
            ("O2a_zerg_matchup_mean_t1", lambda e: e["by_matchup"]["ZvT"].__setitem__("mean_top1", 0.407)),
            ("O2b_15m_zerg_rally_t1", lambda e: e["by_race_15m"]["Z"]["tasks"]["rally_hub"].__setitem__("top1", 0.358)),
            ("O3a_10_15m_reinf_acc", lambda e: e["by_time_bucket"]["10-15m"]["reinforce"].__setitem__("acc", 0.597)),
            ("O3b_10_15m_reinf_ece", lambda e: e["by_time_bucket"]["10-15m"]["reinforce"].__setitem__("ece", 0.077)),
            ("O3c_reinf_macro_f1_noncollapse", lambda e: e["overall"]["reinforce"]["per_class"]["stream"].__setitem__("recall", 0.020)),
            ("O4a_zero_leakage", lambda e: e["leakage"].update({"passed": False, "issues": ["blind_origins=1"]})),
            ("O4b_bundle_size_and_parity", lambda e: e.__setitem__("bundle_kb", 250.0)),
            ("O4b_bundle_size_and_parity", lambda e: e["parity"].__setitem__("checked_golden_vectors", 0)),
        ]
        for gate_key, mutate in mutations:
            ev_bad = copy.deepcopy(base)
            mutate(ev_bad)
            sc = POA.score_ops_gates(ev_bad)
            self.assertFalse(sc["all_passed"])
            self.assertFalse(sc["gates"][gate_key], msg=f"Expected {gate_key} to fail")

    def test_end_to_end_synthetic_bundle_and_phase_calibration(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            npz_path, bundle_path, summary_path = _make_synthetic_ops_npz_and_bundle(root)
            ev = POA.evaluate_ops_bundle(bundle_path, npz_path, summary_json=summary_path)
            self.assertTrue(ev["all_finite"])
            self.assertTrue(ev["leakage"]["passed"])
            self.assertEqual(ev["parity"]["checked_golden_vectors"], 30)
            self.assertLessEqual(ev["parity"]["max_abs_diff"], 1e-4)

            # Verify phase-stratified pointer & reinforce temperatures apply cleanly
            bdoc = json.loads(bundle_path.read_text(encoding="utf-8"))
            bdoc["calibration"]["phase_pointer_temps"] = [[1.0] * 8 for _ in range(4)]
            bdoc["calibration"]["phase_reinforce_temps"] = [0.9, 1.0, 1.1, 1.2]
            b_phase = root / "phase_ops.json"
            b_phase.write_text(json.dumps(bdoc), encoding="utf-8")
            ev_ph = POA.evaluate_ops_bundle(b_phase, npz_path, summary_json=summary_path)
            self.assertTrue(ev_ph["all_finite"])

            # Verify CLI --strict exits 2 on failing synthetic bundle
            proc = subprocess.run(
                [
                    sys.executable,
                    str(HERE / "pro_ops_audit.py"),
                    "--bundle",
                    str(bundle_path),
                    "--dataset",
                    str(npz_path),
                    "--cpu-threads",
                    "2",
                    "--strict",
                ],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(proc.returncode, 2, msg=proc.stdout + proc.stderr)


if __name__ == "__main__":
    unittest.main()
