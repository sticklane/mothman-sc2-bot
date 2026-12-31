"""Unit tests for tools/eval-loop/pro_macro_audit.py (M1-M4 offline promotion gates)."""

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

import pro_macro_audit as PMA
import train_pro_macro_meta as TMM


def _passing_macro_eval() -> dict:
    return {
        "model_path": "/tmp/macro_v6.json",
        "model_sha256": "deadbeef1234",
        "schema": 5,
        "bundle_kb": 180.0,
        "dataset_path": "/tmp/macro_v6.npz",
        "train_pro_rows": 240000,
        "val_pro_rows": 60000,
        "all_finite": True,
        "leakage": {
            "passed": True,
            "issues": [],
            "unique_splits": [0, 1],
            "val_pro_rows": 60000,
            "summary_path": "/tmp/macro_v6_summary.json",
            "summary_leakage_audit": {k: 0 for k in PMA.LEAKAGE_AUDIT_KEYS},
        },
        "overall": {"n": 60000},
        "by_time_bucket": {
            "0-5m": {"n": 20000, "intent_ece": 0.020},
            "5-10m": {"n": 20000, "intent_ece": 0.022},
            "10-15m": {
                "n": 11000,
                "intent_ece": 0.030,
                "research": {"macro_auc": 0.790, "mean_ece": 0.020},
            },
            "15m+": {
                "n": 9000,
                "intent_ece": 0.032,
                "comp": {
                    "macro_auc": 0.860,
                    "mean_ece": 0.028,
                    "per_head": {
                        "ht_storm_archon": {"ece": 0.041, "auc": 0.82},
                        "liberator": {"ece": 0.048, "auc": 0.79},
                    },
                },
                "eco": {
                    "mean_mae": 0.075,
                    "mean_r2": 0.82,
                    "per_head": {
                        "target_active_gas_geysers_norm": {"bias": -0.008, "mae": 0.06, "r2": 0.81}
                    },
                },
            },
        },
        "by_matchup": {
            "PvT": {"n": 7000, "posture_acc": 0.840, "intent_acc": 0.65},
            "PvP": {"n": 5000, "posture_acc": 0.815, "intent_acc": 0.64},
            "TvZ": {"n": 8000, "posture_acc": 0.930, "intent_acc": 0.66},
        },
        "posture_classes": {
            "one-base-pressure-or-cheese": {"train_n": 3000, "val_n": 700, "recall": 0.60},
            "two-base-timing": {"train_n": 4000, "val_n": 1000, "recall": 0.42},
            "macro-3base": {"train_n": 200000, "val_n": 50000, "recall": 0.94},
            "tech-harass-expand": {"train_n": 15000, "val_n": 4000, "recall": 0.55},
            "defensive-anti-allin": {"train_n": 8000, "val_n": 2000, "recall": 0.52},
        },
        "intent_classes": {
            f"INTENT_{i}": {"train_n": 5000, "val_n": 1000, "recall": 0.50} for i in range(7)
        },
        "rare_comp_aps": {
            "battlecruiser": 0.25,
            "disruptor": 0.42,
            "phoenix": 0.44,
            "broodlord": 0.46,
            "liberator": 0.55,
        },
        "rare_comp_macro_ap": 0.424,
        "strat_cells": [
            {
                "cell": "TvZ | Mech vs Roach-Ravager",
                "train_n": 2400,
                "val_n": 650,
                "val_games": 5,
                "comp_auc": 0.810,
                "comp_ece": 0.085,
            },
            {
                "cell": "PvP | Twilight-Adept vs Twilight-Blink",
                "train_n": 800,
                "val_n": 120,
                "val_games": 1,
                "comp_auc": 0.48,
                "comp_ece": 0.22,
            },
            {
                "cell": "ZvZ | 1-Base-Early-Pool vs Roach-Ravager",
                "train_n": 0,
                "val_n": 150,
                "val_games": 4,
                "comp_auc": 0.55,
                "comp_ece": 0.35,
            },
        ],
        "parity": {
            "checked_val_samples": 16,
            "checked_golden_vectors": 30,
            "golden_file_present": True,
            "golden_max_diff": 2.0e-6,
            "max_abs_diff": 3.0e-6,
            "worst_field": "sample.comp_logits",
        },
        "live_trace_parity": None,
    }


def _make_synthetic_macro_npz_and_bundle(root: Path) -> tuple[Path, Path, Path]:
    rng = np.random.default_rng(7)
    n_tr, n_va = 120, 80
    n = n_tr + n_va
    d_in = TMM.FEATURE_DIM_V5
    x = rng.normal(0.0, 1.0, size=(n, d_in)).astype(np.float32)
    ticks = np.tile(np.array([2000, 9000, 16000, 24000], dtype=np.int32), n // 4)
    split = np.array([0] * n_tr + [1] * n_va, dtype=np.int8)
    source = np.zeros((n,), dtype=np.int8)
    done = np.zeros((n,), dtype=np.bool_)
    done[n_tr - 1] = True
    done[-1] = True
    next_idx = np.arange(n, dtype=np.int64)
    next_idx[:-1] = np.where(done[:-1], next_idx[:-1], next_idx[:-1] + 1)

    npz_path = root / "macro_v5.npz"
    np.savez_compressed(
        npz_path,
        X=x,
        y_posture=rng.integers(0, 5, size=(n,), dtype=np.int64),
        y_threats=rng.integers(0, 2, size=(n, 2)).astype(np.float32),
        y_intent=rng.integers(0, 7, size=(n,), dtype=np.int64),
        r_step=rng.normal(0.0, 0.1, size=(n,)).astype(np.float32),
        done=done,
        next_idx=next_idx,
        split=split,
        source=source,
        feature_names=np.asarray([f"f_{i}" for i in range(d_in)]),
        posture_names=np.asarray([
            "one-base-pressure-or-cheese",
            "two-base-timing",
            "macro-3base",
            "tech-harass-expand",
            "defensive-anti-allin",
        ]),
        threat_names=np.asarray(["cloak_or_burrow_threat", "air_tech_threat"]),
        intent_names=np.asarray([f"INTENT_{i}" for i in range(7)]),
        y_research=rng.integers(0, 2, size=(n, 8)).astype(np.float32),
        y_research_valid=np.ones((n,), dtype=np.bool_),
        y_research_mask=np.ones((n, 8), dtype=np.bool_),
        y_comp=rng.integers(0, 2, size=(n, 25)).astype(np.float32),
        y_comp_mask=np.ones((n, 25), dtype=np.bool_),
        y_endgame=rng.integers(0, 2, size=(n, 5)).astype(np.float32),
        y_endgame_mask=(ticks >= 16128),
        sample_weight=np.ones((n,), dtype=np.float32),
        research_names=np.asarray(TMM.DEFAULT_RESEARCH_NAMES_V5),
        comp_names=np.asarray(TMM.DEFAULT_COMP_NAMES_V5),
        endgame_names=np.asarray(TMM.DEFAULT_ENDGAME_NAMES),
        y_intel=rng.integers(0, 2, size=(n, 9)).astype(np.float32),
        y_intel_mask=np.ones((n, 9), dtype=np.bool_),
        y_eco_targets=rng.uniform(0.1, 0.9, size=(n, 4)).astype(np.float32),
        y_eco_target_mask=np.ones((n, 4), dtype=np.bool_),
        intel_names=np.asarray(TMM.DEFAULT_INTEL_NAMES_V5),
        eco_target_names=np.asarray(TMM.DEFAULT_ECO_TARGET_NAMES),
        tick=ticks,
        matchup_id=rng.integers(0, 9, size=(n,), dtype=np.int8),
        own_strat_id=rng.integers(0, 4, size=(n,), dtype=np.int8),
        opp_strat_id=rng.integers(0, 4, size=(n,), dtype=np.int8),
        milestone_flags=np.zeros((n,), dtype=np.uint8),
        strategy_names=np.asarray(["Unknown", "Stargate", "Bio-Tank-Mine", "Roach-Ravager"]),
        matchup_names=np.asarray(["PvP", "PvT", "PvZ", "TvP", "TvT", "TvZ", "ZvP", "ZvT", "ZvZ"]),
    )
    summary_path = root / "macro_v5_summary.json"
    summary_path.write_text(
        json.dumps({"leakage_audit": {k: 0 for k in PMA.LEAKAGE_AUDIT_KEYS}}),
        encoding="utf-8",
    )

    out_dir = root / "model_v5"
    TMM.train_and_export(
        npz_path,
        out_dir,
        summary_path=summary_path,
        d=12,
        loop_mid_dim=8,
        max_loops=4,
        pol_h=8,
        strat_h=8,
        crit_h=8,
        belief_epochs=1,
        critic_epochs=1,
        awr_epochs=0,
        distill_epochs=1,
        batch_size=64,
        seed=7,
        device_str="cpu",
        cpu_threads=2,
    )
    return npz_path, out_dir / "macro_meta_v5.json", summary_path


class TestProMacroAudit(unittest.TestCase):
    def test_average_precision_exact(self) -> None:
        yt = np.array([1, 0, 1, 0], dtype=np.float32)
        ys = np.array([0.9, 0.4, 0.8, 0.1], dtype=np.float32)
        self.assertAlmostEqual(PMA.average_precision_score(yt, ys), 1.0, places=6)
        ys_rev = np.array([0.1, 0.8, 0.4, 0.9], dtype=np.float32)
        # Positives ranked 3rd (1/3) and 4th (2/4) -> mean = 5/12
        self.assertAlmostEqual(PMA.average_precision_score(yt, ys_rev), 5.0 / 12.0, places=6)
        self.assertEqual(PMA.average_precision_score(np.zeros(4), ys), 0.0)

    def test_leakage_guard_fail_closed(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            clean_data = {
                "split": np.array([0, 0, 1, 1], dtype=np.int8),
                "source": np.array([0, 0, 0, 0], dtype=np.int8),
            }
            s_ok = root / "ds_summary.json"
            s_ok.write_text(
                json.dumps({"leakage_audit": {k: 0 for k in PMA.LEAKAGE_AUDIT_KEYS}}),
                encoding="utf-8",
            )
            res_ok = PMA.verify_macro_dataset_leakage(clean_data, summary_json=s_ok)
            self.assertTrue(res_ok["passed"])

            # Split == 2 (test) fails closed
            bad_split = {"split": np.array([0, 1, 2], dtype=np.int8), "source": np.zeros(3, dtype=np.int8)}
            self.assertFalse(PMA.verify_macro_dataset_leakage(bad_split, summary_json=s_ok)["passed"])

            # Each leakage key > 0 fails closed
            for key in PMA.LEAKAGE_AUDIT_KEYS:
                la = {k: 0 for k in PMA.LEAKAGE_AUDIT_KEYS}
                la[key] = 1
                s_bad = root / f"bad_{key}.json"
                s_bad.write_text(json.dumps({"leakage_audit": la}), encoding="utf-8")
                res_bad = PMA.verify_macro_dataset_leakage(clean_data, summary_json=s_bad)
                self.assertFalse(res_bad["passed"], msg=f"expected fail for {key}=1")

            # Missing leakage_audit block fails closed
            s_miss = root / "missing.json"
            s_miss.write_text(json.dumps({"total_rows": 4}), encoding="utf-8")
            self.assertFalse(PMA.verify_macro_dataset_leakage(clean_data, summary_json=s_miss)["passed"])

    def test_m1_m4_gates_pass_and_fail_closed(self) -> None:
        base = _passing_macro_eval()
        scored = PMA.score_macro_gates(base)
        self.assertTrue(scored["all_passed"], msg=scored["failures"])
        self.assertEqual(scored["passed_count"], scored["total_gates"])

        # Reference bundle relative AP gain gate (M3c)
        ref = copy.deepcopy(base)
        ref["rare_comp_macro_ap"] = 0.390  # 0.424 < 0.390 + 0.060 -> FAIL
        self.assertFalse(PMA.score_macro_gates(base, ref_ev=ref)["gates"]["M3c_rare_comp_macro_ap"])
        ref["rare_comp_macro_ap"] = 0.350  # 0.424 >= 0.350 + 0.060 -> PASS
        self.assertTrue(PMA.score_macro_gates(base, ref_ev=ref)["gates"]["M3c_rare_comp_macro_ap"])

        # M1a, M1d, M2a, M2b, M2c, M3a, M4a, M4b individual fail-closed checks
        mutations = [
            ("M1a_15m_intent_ece", lambda e: e["by_time_bucket"]["15m+"].__setitem__("intent_ece", 0.085)),
            ("M1d_15m_eco_gas_bias", lambda e: e["by_time_bucket"]["15m+"]["eco"]["per_head"]["target_active_gas_geysers_norm"].__setitem__("bias", -0.032)),
            ("M2a_pvt_pvp_posture_acc", lambda e: e["by_matchup"]["PvT"].__setitem__("posture_acc", 0.502)),
            ("M2b_minority_posture_recall", lambda e: e["posture_classes"]["two-base-timing"].__setitem__("recall", 0.0)),
            ("M2c_zero_dead_classes", lambda e: e["intent_classes"]["INTENT_6"].update({"train_n": 0, "val_n": 0})),
            ("M3a_strat_cell_comp_ece", lambda e: e["strat_cells"][0].__setitem__("comp_ece", 0.19)),
            ("M4a_zero_leakage", lambda e: e["leakage"].update({"passed": False, "issues": ["hsc28=1"]})),
            ("M4b_bundle_size_and_parity", lambda e: e["parity"].__setitem__("max_abs_diff", 5e-4)),
            ("M4b_bundle_size_and_parity", lambda e: e["parity"].__setitem__("checked_golden_vectors", 0)),
        ]
        for gate_key, mutate in mutations:
            ev_bad = copy.deepcopy(base)
            mutate(ev_bad)
            sc = PMA.score_macro_gates(ev_bad)
            self.assertFalse(sc["all_passed"])
            self.assertFalse(sc["gates"][gate_key], msg=f"Expected {gate_key} to fail")

    def test_end_to_end_synthetic_bundle_and_phase_calibration(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            npz_path, bundle_path, summary_path = _make_synthetic_macro_npz_and_bundle(root)
            ev = PMA.evaluate_macro_bundle(bundle_path, npz_path, summary_json=summary_path)
            self.assertTrue(ev["all_finite"])
            self.assertTrue(ev["leakage"]["passed"])
            self.assertEqual(ev["parity"]["checked_golden_vectors"], 30)
            self.assertLessEqual(ev["parity"]["max_abs_diff"], 1e-4)

            # Verify phase-stratified calibration arrays apply cleanly without crash
            bdoc = json.loads(bundle_path.read_text(encoding="utf-8"))
            bdoc["calibration"]["phase_intent_temps"] = [1.0, 1.1, 1.2, 1.3]
            bdoc["calibration"]["phase_comp_temps"] = [[1.0] * 25 for _ in range(4)]
            bdoc["calibration"]["phase_comp_biases"] = [[0.0] * 25 for _ in range(4)]
            b_phase = root / "phase_bundle.json"
            b_phase.write_text(json.dumps(bdoc), encoding="utf-8")
            ev_ph = PMA.evaluate_macro_bundle(b_phase, npz_path, summary_json=summary_path)
            self.assertTrue(ev_ph["all_finite"])

            # Verify CLI --strict exits 2 on failing synthetic bundle
            proc = subprocess.run(
                [
                    sys.executable,
                    str(HERE / "pro_macro_audit.py"),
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
