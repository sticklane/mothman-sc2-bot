"""Unit tests for Looped MacroMeta trainer/exporter (Contract B v1 D=48 & Contract C v3 D=60)."""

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
from train_pro_macro_meta import (
    DEFAULT_COMP_NAMES,
    DEFAULT_COMP_NAMES_V4,
    DEFAULT_COMP_NAMES_V5,
    DEFAULT_ECO_TARGET_NAMES,
    DEFAULT_ENDGAME_NAMES,
    DEFAULT_INTEL_NAMES,
    DEFAULT_INTEL_NAMES_V5,
    DEFAULT_NUM_ECO_TARGETS_V4,
    DEFAULT_NUM_INTEL_V4,
    DEFAULT_NUM_INTEL_V5,
    DEFAULT_RESEARCH_NAMES,
    DEFAULT_RESEARCH_NAMES_V5,
    FEATURE_DIM_V1,
    FEATURE_DIM_V3,
    FEATURE_DIM_V4,
    FEATURE_DIM_V5,
    NUM_COMP,
    NUM_COMP_V4,
    NUM_COMP_V5,
    NUM_ENDGAME,
    NUM_INTENTS,
    NUM_POSTURES,
    NUM_RESEARCH,
    NUM_RESEARCH_V5,
    SCHEMA_NAME_V1,
    SCHEMA_NAME_V3,
    SCHEMA_NAME_V4,
    SCHEMA_NAME_V5,
    SCHEMA_VERSION_V1,
    SCHEMA_VERSION_V3,
    SCHEMA_VERSION_V4,
    SCHEMA_VERSION_V5,
    STEP_LOOPS,
    LoopedMacroMetaNet,
    _export_linear,
    _export_ln,
    _infer_adaptive_batch,
    _round_list,
    compute_nstep_and_mc_returns,
    load_macro_net_from_bundle,
    reference_macro_forward,
    train_and_export,
    validate_macro_bundle,
)


def _make_bundle_from_net(
    net: LoopedMacroMetaNet,
    *,
    is_v3: bool = False,
    kl_thresh: float = 0.01,
    fixedpt_eps: float = 0.0,
    min_loops: int = 2,
) -> dict[str, Any]:
    fdim = FEATURE_DIM_V3 if is_v3 else FEATURE_DIM_V1
    mean = np.zeros(fdim, dtype=np.float32)
    inv_std = np.ones(fdim, dtype=np.float32)
    weights: dict[str, Any] = {
        "pre_fc": _export_linear(net.pre_fc, 6),
        "pre_ln": _export_ln(net.pre_ln, 6),
        "core_ln": _export_ln(net.core_ln, 6),
        "core_fc1": _export_linear(net.core_fc1, 6),
        "core_fc2": _export_linear(net.core_fc2, 6),
        "posture_head": _export_linear(net.posture_head, 6),
        "threat_head": _export_linear(net.threat_head, 6),
        "policy_fc": _export_linear(net.policy_fc, 6),
        "policy_ln": _export_ln(net.policy_ln, 6),
        "intent_head": _export_linear(net.intent_head, 6),
        "critic_fc": _export_linear(net.critic_fc, 6),
        "critic_ln": _export_ln(net.critic_ln, 6),
        "q_head": _export_linear(net.q_head, 6),
        "v_head": _export_linear(net.v_head, 6),
    }
    if net.step_emb is not None:
        weights["step_emb"] = _round_list(net.step_emb.detach().cpu().numpy(), 6)
    dims: dict[str, Any] = {
        "d": net.d,
        "loop_mid_dim": net.loop_mid_dim,
        "max_loops": net.max_loops,
        "pol_h": net.pol_h,
        "crit_h": net.crit_h,
    }
    cal: dict[str, Any] = {
        "posture_temp": 1.15,
        "threat_temps": [0.95, 1.05],
        "intent_temp": 1.10,
    }
    if is_v3:
        assert (
            net.strat_fc is not None
            and net.strat_ln is not None
            and net.research_head is not None
            and net.comp_head is not None
            and net.endgame_head is not None
        )
        dims["strat_h"] = net.strat_h
        weights.update(
            {
                "strat_fc": _export_linear(net.strat_fc, 6),
                "strat_ln": _export_ln(net.strat_ln, 6),
                "research_head": _export_linear(net.research_head, 6),
                "comp_head": _export_linear(net.comp_head, 6),
                "endgame_head": _export_linear(net.endgame_head, 6),
            }
        )
        cal["research_temps"] = [1.05] * NUM_RESEARCH
        cal["comp_temps"] = [0.95] * NUM_COMP
        cal["endgame_temps"] = [1.10] * NUM_ENDGAME

    ae: dict[str, Any] = {"kl_thresh": kl_thresh, "min_loops": min_loops}
    if fixedpt_eps > 0.0:
        ae["fixedpt_eps"] = fixedpt_eps

    bundle: dict[str, Any] = {
        "schema": SCHEMA_VERSION_V3 if is_v3 else SCHEMA_VERSION_V1,
        "name": SCHEMA_NAME_V3 if is_v3 else SCHEMA_NAME_V1,
        "step_loops": STEP_LOOPS,
        "feature_dim": fdim,
        "feature_names": [f"f{i}" for i in range(fdim)],
        "posture_names": [f"p{i}" for i in range(NUM_POSTURES)],
        "threat_names": ["cloak_or_burrow_threat", "air_tech_threat"],
        "intent_names": [f"i{i}" for i in range(NUM_INTENTS)],
        "dims": dims,
        "adaptive_exit": ae,
        "norm": {
            "mean": _round_list(mean, 6),
            "inv_std": _round_list(inv_std, 6),
        },
        "weights": weights,
        "calibration": cal,
        "q_rerank": {
            "beta": 0.5,
            "min_pro_prob": 0.03,
            "q_clip": 1.0,
        },
    }
    if is_v3:
        bundle["research_names"] = list(DEFAULT_RESEARCH_NAMES)
        bundle["comp_names"] = list(DEFAULT_COMP_NAMES)
        bundle["endgame_names"] = list(DEFAULT_ENDGAME_NAMES)
    return bundle


def _write_synthetic_dataset(
    path: Path,
    *,
    is_v3: bool = False,
    n_train: int = 240,
    n_val: int = 120,
    cross_split_episode: bool = False,
    test_origins: int = 0,
    reserved_origins: int = 0,
) -> Path:
    rng = np.random.default_rng(42)
    total = n_train + n_val
    fdim = FEATURE_DIM_V3 if is_v3 else FEATURE_DIM_V1
    x = rng.normal(0.0, 0.5, size=(total, fdim)).astype(np.float32)
    x[:, 7] = rng.uniform(0.3, 1.2, size=total).astype(np.float32)
    x[:, 30] = rng.choice([0.0, 0.6], size=total, p=[0.6, 0.4]).astype(np.float32)
    x[:, 31] = rng.choice([0.0, 1.0], size=total, p=[0.7, 0.3]).astype(np.float32)
    x[:, 35] = rng.choice([-1.0, 0.0, 1.0], size=total, p=[0.25, 0.45, 0.30]).astype(np.float32)
    if is_v3:
        x[:, 55] = rng.choice([0.0, 0.5, 1.0], size=total, p=[0.6, 0.2, 0.2]).astype(np.float32)

    split = np.zeros(total, dtype=np.int8)
    split[n_train:] = 1
    src = np.zeros(total, dtype=np.int8)
    src[::2] = 1

    done = np.zeros(total, dtype=np.bool_)
    for ep_end in range(19, total, 20):
        done[ep_end] = True
    done[n_train - 1] = not cross_split_episode
    done[-1] = True

    r_step = rng.normal(0.0, 0.1, size=total).astype(np.float32)
    y_posture = np.where(x[:, 35] < -0.5, 0, rng.integers(1, NUM_POSTURES, size=total)).astype(
        np.int64
    )
    y_threats = np.stack(
        [
            (x[:, 31] > 0.5).astype(np.float32),
            (x[:, 30] > 0.2).astype(np.float32),
        ],
        axis=1,
    )
    y_intent = rng.integers(0, NUM_INTENTS, size=total, dtype=np.int64)

    arrays: dict[str, Any] = {
        "X": x,
        "split": split,
        "source": src,
        "done": done,
        "r_step": r_step,
        "y_posture": y_posture,
        "y_threats": y_threats,
        "y_intent": y_intent,
        "feature_names": np.asarray([f"f{i}" for i in range(fdim)]),
        "posture_names": np.asarray([f"p{i}" for i in range(NUM_POSTURES)]),
        "threat_names": np.asarray(["cloak_or_burrow_threat", "air_tech_threat"]),
        "intent_names": np.asarray([f"i{i}" for i in range(NUM_INTENTS)]),
    }
    if is_v3:
        arrays["y_research"] = (rng.random((total, NUM_RESEARCH)) < 0.25).astype(np.float32)
        arrays["y_research_valid"] = np.ones(total, dtype=np.bool_)
        arrays["y_comp"] = (rng.random((total, NUM_COMP)) < 0.20).astype(np.float32)
        comp_m = np.zeros((total, NUM_COMP), dtype=np.bool_)
        comp_m[0::3, 0:3] = True
        comp_m[1::3, 3:5] = True
        comp_m[2::3, 5:8] = True
        arrays["y_comp_mask"] = comp_m
        arrays["y_endgame"] = (rng.random((total, NUM_ENDGAME)) < 0.25).astype(np.float32)
        arrays["y_endgame_mask"] = x[:, 55] >= 0.5
        arrays["sample_weight"] = np.where(x[:, 55] >= 0.5, 2.5, 1.0).astype(np.float32)
        arrays["research_names"] = np.asarray(DEFAULT_RESEARCH_NAMES)
        arrays["comp_names"] = np.asarray(DEFAULT_COMP_NAMES)
        arrays["endgame_names"] = np.asarray(DEFAULT_ENDGAME_NAMES)

    np.savez_compressed(path, **arrays)
    summary = {
        "feature_dim": fdim,
        "total_rows": total,
        "finite_check": True,
        "leakage_audit": {
            "test_origins": test_origins,
            "reserved_origins": reserved_origins,
        },
    }
    fname = "macro_meta_v3_summary.json" if is_v3 else "macro_meta_v2_summary.json"
    summary_path = path.parent / fname
    summary_path.write_text(json.dumps(summary, indent=2) + "\n")
    return summary_path


class TestProMacroMeta(unittest.TestCase):
    def test_validate_bundle_accepts_v1_and_v3_and_rejects_malformed(self) -> None:
        torch.manual_seed(7)
        net_v1 = LoopedMacroMetaNet(
            feature_dim=FEATURE_DIM_V1, d=8, loop_mid_dim=6, max_loops=4, pol_h=6, crit_h=6, dropout=0.0
        )
        b_v1 = _make_bundle_from_net(net_v1, is_v3=False)
        validate_macro_bundle(b_v1)

        net_v3 = LoopedMacroMetaNet(
            feature_dim=FEATURE_DIM_V3,
            d=12,
            loop_mid_dim=8,
            max_loops=4,
            pol_h=8,
            strat_h=8,
            crit_h=8,
            use_step_emb=True,
            dropout=0.0,
        )
        b_v3 = _make_bundle_from_net(net_v3, is_v3=True)
        validate_macro_bundle(b_v3)

        bad_schema = copy.deepcopy(b_v3)
        bad_schema["schema"] = 99
        with self.assertRaises(ValueError):
            validate_macro_bundle(bad_schema)

        bad_strat = copy.deepcopy(b_v3)
        bad_strat["weights"]["comp_head"]["w"] = bad_strat["weights"]["comp_head"]["w"][:-1]
        with self.assertRaises(ValueError):
            validate_macro_bundle(bad_strat)

        bad_se = copy.deepcopy(b_v3)
        bad_se["weights"]["step_emb"] = bad_se["weights"]["step_emb"][:-1]
        with self.assertRaises(ValueError):
            validate_macro_bundle(bad_se)

    def test_pytorch_numpy_exact_parity_v3_fixed_and_adaptive(self) -> None:
        torch.manual_seed(11)
        net = LoopedMacroMetaNet(
            feature_dim=FEATURE_DIM_V3,
            d=12,
            loop_mid_dim=8,
            max_loops=4,
            pol_h=8,
            strat_h=8,
            crit_h=8,
            use_step_emb=True,
            dropout=0.0,
        ).eval()
        bundle = _make_bundle_from_net(net, is_v3=True, kl_thresh=0.01, min_loops=2)
        reloaded = load_macro_net_from_bundle(bundle).eval()

        rng = np.random.default_rng(123)
        max_diff = 0.0
        checked = 0
        for _ in range(30):
            x_raw = rng.normal(0.0, 1.0, size=(FEATURE_DIM_V3,)).astype(np.float32)
            ref_fix = reference_macro_forward(bundle, x_raw, adaptive=False)
            ref_adp = reference_macro_forward(bundle, x_raw, adaptive=True)
            if any(abs(k - 0.01) <= 5e-4 for k in ref_fix["step_kls"]):
                continue
            with torch.no_grad():
                xn = torch.from_numpy(x_raw).unsqueeze(0)
                pl_f, tl_f, il_f, _, z_f = reloaded.forward_steps(xn, n_loops=4)[-1]
                rl_f, cl_f, el_f = reloaded.strat_from_z(z_f)
                qv_f, vv_f = reloaded.critic_from_z(z_f)
                pl_a, tl_a, il_a, z_a, la = _infer_adaptive_batch(
                    reloaded, xn, max_loops=4, kl_thresh=0.01, min_loops=2
                )
                rl_a, cl_a, el_a = reloaded.strat_from_z(z_a)
                qv_a, vv_a = reloaded.critic_from_z(z_a)

            self.assertEqual(ref_fix["loops_used"], 4)
            self.assertEqual(ref_adp["loops_used"], int(la[0].item()))
            diffs = [
                float(np.max(np.abs(np.asarray(ref_fix["posture_logits"]) - pl_f[0].numpy()))),
                float(np.max(np.abs(np.asarray(ref_fix["threat_logits"]) - tl_f[0].numpy()))),
                float(np.max(np.abs(np.asarray(ref_fix["intent_logits"]) - il_f[0].numpy()))),
                float(np.max(np.abs(np.asarray(ref_fix["research_logits"]) - rl_f[0].numpy()))),
                float(np.max(np.abs(np.asarray(ref_fix["comp_logits"]) - cl_f[0].numpy()))),
                float(np.max(np.abs(np.asarray(ref_fix["endgame_logits"]) - el_f[0].numpy()))),
                float(np.max(np.abs(np.asarray(ref_fix["q_values"]) - qv_f[0].numpy()))),
                abs(float(ref_fix["v_value"]) - float(vv_f[0].item())),
                float(np.max(np.abs(np.asarray(ref_adp["posture_probs"]) - F.softmax(pl_a[0] / 1.15, dim=-1).numpy()))),
                float(np.max(np.abs(np.asarray(ref_adp["threat_probs"]) - torch.sigmoid(tl_a[0] / torch.tensor([0.95, 1.05])).numpy()))),
                float(np.max(np.abs(np.asarray(ref_adp["intent_probs"]) - F.softmax(il_a[0] / 1.10, dim=-1).numpy()))),
                float(np.max(np.abs(np.asarray(ref_adp["research_probs"]) - torch.sigmoid(rl_a[0] / 1.05).numpy()))),
                float(np.max(np.abs(np.asarray(ref_adp["comp_probs"]) - torch.sigmoid(cl_a[0] / 0.95).numpy()))),
                float(np.max(np.abs(np.asarray(ref_adp["endgame_probs"]) - torch.sigmoid(el_a[0] / 1.10).numpy()))),
                float(np.max(np.abs(np.asarray(ref_adp["q_values"]) - qv_a[0].numpy()))),
                abs(float(ref_adp["v_value"]) - float(vv_a[0].item())),
            ]
            max_diff = max(max_diff, max(diffs))
            checked += 1

        self.assertGreaterEqual(checked, 15)
        self.assertLess(max_diff, 1e-5)

    def test_compute_nstep_returns_respects_episode_boundaries(self) -> None:
        r = np.asarray([1.0, 2.0, 4.0, 10.0, 20.0], dtype=np.float32)
        done = np.asarray([False, False, True, False, True], dtype=np.bool_)
        n_ret, n_nxt, n_done, n_gam, mc = compute_nstep_and_mc_returns(
            r, done, gamma=0.5, n_step=2
        )
        self.assertAlmostEqual(float(n_ret[0]), 2.0, places=5)
        self.assertEqual(int(n_nxt[0]), 2)
        self.assertEqual(float(n_done[0]), 0.0)
        self.assertAlmostEqual(float(n_gam[0]), 0.25, places=5)
        self.assertAlmostEqual(float(n_ret[1]), 4.0, places=5)
        self.assertEqual(float(n_done[1]), 1.0)
        self.assertAlmostEqual(float(mc[2]), 4.0, places=5)
        self.assertAlmostEqual(float(mc[3]), 20.0, places=5)

    def test_refuses_leaked_dataset_and_split_crossing_transitions(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tdir = Path(tmp)
            leaked_npz = tdir / "leaked.npz"
            _write_synthetic_dataset(leaked_npz, is_v3=True, test_origins=1)
            with self.assertRaisesRegex(ValueError, "leaked"):
                train_and_export(
                    leaked_npz,
                    tdir / "out1",
                    belief_epochs=1,
                    critic_epochs=1,
                    awr_epochs=0,
                    distill_epochs=1,
                    device_str="cpu",
                )

        with tempfile.TemporaryDirectory() as tmp:
            tdir = Path(tmp)
            cross_npz = tdir / "cross.npz"
            _write_synthetic_dataset(cross_npz, is_v3=True, cross_split_episode=True)
            with self.assertRaisesRegex(ValueError, "split boundary"):
                train_and_export(
                    cross_npz,
                    tdir / "out2",
                    belief_epochs=1,
                    critic_epochs=1,
                    awr_epochs=0,
                    distill_epochs=1,
                    device_str="cpu",
                )

    def test_train_and_export_end_to_end_synthetic_v3(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tdir = Path(tmp)
            npz_path = tdir / "macro_meta_v3.npz"
            _write_synthetic_dataset(npz_path, is_v3=True, n_train=240, n_val=120)
            out_dir = tdir / "exported"
            report = train_and_export(
                npz_path,
                out_dir,
                d=12,
                loop_mid_dim=8,
                max_loops=4,
                pol_h=8,
                strat_h=8,
                crit_h=8,
                belief_epochs=2,
                critic_epochs=2,
                awr_epochs=1,
                distill_epochs=2,
                batch_size=64,
                device_str="cpu",
            )
            model_path = out_dir / "macro_meta_v3.json"
            golden_path = out_dir / "golden_vectors.json"
            eval_path = out_dir / "evaluation.json"
            self.assertTrue(model_path.is_file())
            self.assertTrue(golden_path.is_file())
            self.assertTrue(eval_path.is_file())

            model_text = model_path.read_text()
            golden_text = golden_path.read_text()
            home_prefix = str(Path.home())
            self.assertNotIn(home_prefix, model_text)
            self.assertNotIn(home_prefix, golden_text)

            bundle = json.loads(model_text)
            validate_macro_bundle(bundle)
            golden = json.loads(golden_text)
            self.assertGreaterEqual(len(golden["cases"]), 15)
            self.assertLess(report["golden_parity_max_abs_diff"], 1e-4)
            self.assertIn("research_head", report["val_all"])
            self.assertIn("comp_head", report["val_all"])
            self.assertIn("endgame_head", report["val_all"])
            self.assertIn("maxed_banked_delta_p_trim_workers", report["counterfactual_probes"])

            for case in golden["cases"]:
                ref_fix = reference_macro_forward(bundle, case["x"], adaptive=False)
                ref_adp = reference_macro_forward(bundle, case["x"], adaptive=True)
                self.assertEqual(ref_fix["loops_used"], case["expected_fixed_max"]["loops_used"])
                self.assertEqual(ref_adp["loops_used"], case["expected_adaptive"]["loops_used"])
                for key in ("reranked_intent_probs", "research_probs", "comp_probs", "endgame_probs"):
                    diff = float(
                        np.max(
                            np.abs(
                                np.asarray(ref_adp[key]) - np.asarray(case["expected_adaptive"][key])
                            )
                        )
                    )
                    self.assertLess(diff, 1e-5)

    def test_train_and_export_end_to_end_synthetic_v4(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tdir = Path(tmp)
            npz_path = tdir / "macro_meta_v4.npz"
            _write_synthetic_v4_dataset(npz_path, n_train=240, n_val=120)
            out_dir = tdir / "exported_v4"
            report = train_and_export(
                npz_path,
                out_dir,
                d=16,
                loop_mid_dim=12,
                max_loops=4,
                pol_h=8,
                strat_h=12,
                crit_h=8,
                use_step_emb=True,
                fixedpt_eps=0.25,
                belief_epochs=2,
                critic_epochs=2,
                awr_epochs=1,
                distill_epochs=2,
                batch_size=64,
                device_str="cpu",
            )
            model_path = out_dir / "macro_meta_v4.json"
            golden_path = out_dir / "golden_vectors.json"
            self.assertTrue(model_path.is_file())
            self.assertTrue(golden_path.is_file())

            model_text = model_path.read_text()
            home_prefix = str(Path.home())
            self.assertNotIn(home_prefix, model_text)

            bundle = json.loads(model_text)
            validate_macro_bundle(bundle)
            self.assertEqual(bundle["schema"], SCHEMA_VERSION_V4)
            self.assertEqual(bundle["name"], SCHEMA_NAME_V4)
            self.assertEqual(bundle["feature_dim"], FEATURE_DIM_V4)
            self.assertEqual(len(bundle["comp_names"]), NUM_COMP_V4)
            self.assertEqual(len(bundle["intel_names"]), DEFAULT_NUM_INTEL_V4)
            self.assertEqual(len(bundle["eco_target_names"]), DEFAULT_NUM_ECO_TARGETS_V4)
            self.assertLess(report["golden_parity_max_abs_diff"], 1e-4)
            self.assertIn("intel_head", report["val_pro"])
            self.assertIn("eco_head", report["val_pro"])
            self.assertIn("stale_delta_p_orbital_info_scan", report["counterfactual_probes"])
            self.assertIn("depleted_bases_delta_target_bases", report["counterfactual_probes"])

            golden = json.loads(golden_path.read_text())
            for case in golden["cases"]:
                ref_adp = reference_macro_forward(bundle, case["x"], adaptive=True)
                for key in ("intel_probs", "eco_targets", "comp_probs"):
                    diff = float(
                        np.max(
                            np.abs(
                                np.asarray(ref_adp[key]) - np.asarray(case["expected_adaptive"][key])
                            )
                        )
                    )
                    self.assertLess(diff, 1e-5)

            # Reject mismatched eco_head shape
            bad_eco = copy.deepcopy(bundle)
            bad_eco["weights"]["eco_head"]["w"] = bad_eco["weights"]["eco_head"]["w"][:-1]
            with self.assertRaises(ValueError):
                validate_macro_bundle(bad_eco)

    def test_train_and_export_end_to_end_synthetic_v5_pure_pro(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tdir = Path(tmp)
            npz_path = tdir / "macro_meta_v5.npz"
            rng = np.random.default_rng(155)
            n_train, n_val = 240, 120
            total = n_train + n_val
            x = rng.normal(0.0, 0.5, size=(total, FEATURE_DIM_V5)).astype(np.float32)
            x[:, 0:3] = 0.0
            for i in range(total):
                x[i, i % 3] = 1.0
            x[:, 7] = rng.uniform(0.3, 1.2, size=total).astype(np.float32)
            x[:, 30] = rng.choice([0.0, 0.6], size=total, p=[0.6, 0.4]).astype(np.float32)
            x[:, 31] = rng.choice([0.0, 1.0], size=total, p=[0.7, 0.3]).astype(np.float32)
            x[:, 35] = rng.choice([-1.0, 0.0, 1.0], size=total, p=[0.25, 0.45, 0.30]).astype(np.float32)
            x[:, 55] = rng.choice([0.0, 0.5, 1.0], size=total, p=[0.6, 0.2, 0.2]).astype(np.float32)
            x[:, 60:90] = rng.uniform(0.0, 1.0, size=(total, 30)).astype(np.float32)
            x[:, 88] = 1.0

            split = np.zeros(total, dtype=np.int8)
            split[n_train:] = 1
            src = np.zeros(total, dtype=np.int8)  # 100% pure pro (0 AI Arena rows!)
            done = np.zeros(total, dtype=np.bool_)
            for ep_end in range(19, total, 20):
                done[ep_end] = True
            done[n_train - 1] = True
            done[-1] = True

            y_res_m = np.ones((total, NUM_RESEARCH_V5), dtype=np.bool_)
            y_res_m[:, 7] = x[:, 2] > 0.5  # overlord_speed Zerg-only
            comp_m = np.zeros((total, NUM_COMP_V5), dtype=np.bool_)
            comp_m[np.ix_(x[:, 1] > 0.5, [0, 1, 2, 8, 9, 10, 17, 18, 19])] = True
            comp_m[np.ix_(x[:, 0] > 0.5, [3, 4, 11, 12, 13, 20, 21, 22, 23])] = True
            comp_m[np.ix_(x[:, 2] > 0.5, [5, 6, 7, 14, 15, 16, 24])] = True
            intel_m = np.ones((total, DEFAULT_NUM_INTEL_V5), dtype=np.bool_)
            intel_m[:, 8] = x[:, 1] > 0.5  # terran_spotter_depot Terran-only
            eco_m = np.ones((total, DEFAULT_NUM_ECO_TARGETS_V4), dtype=np.bool_)
            eco_m[:, 3] = x[:, 1] > 0.5

            np.savez_compressed(
                npz_path,
                X=x,
                split=split,
                source=src,
                done=done,
                r_step=rng.normal(0.0, 0.1, size=total).astype(np.float32),
                y_posture=rng.integers(0, NUM_POSTURES, size=total, dtype=np.int64),
                y_threats=np.stack(
                    [(x[:, 31] > 0.5).astype(np.float32), (x[:, 30] > 0.2).astype(np.float32)],
                    axis=1,
                ),
                y_intent=rng.integers(0, NUM_INTENTS - 1, size=total, dtype=np.int64),  # 0 rows of intent 6!
                y_research=(rng.random((total, NUM_RESEARCH_V5)) < 0.25).astype(np.float32),
                y_research_valid=np.ones(total, dtype=np.bool_),
                y_research_mask=y_res_m,
                y_comp=(rng.random((total, NUM_COMP_V5)) < 0.20).astype(np.float32),
                y_comp_mask=comp_m,
                y_endgame=(rng.random((total, NUM_ENDGAME)) < 0.25).astype(np.float32),
                y_endgame_mask=x[:, 55] >= 0.5,
                y_intel=(rng.random((total, DEFAULT_NUM_INTEL_V5)) < 0.25).astype(np.float32),
                y_intel_mask=intel_m,
                y_eco_targets=rng.uniform(0.1, 1.1, size=(total, DEFAULT_NUM_ECO_TARGETS_V4)).astype(np.float32),
                y_eco_target_mask=eco_m,
                sample_weight=np.where(x[:, 55] >= 0.5, 2.5, 1.0).astype(np.float32),
                tick=rng.integers(112, 26000, size=total, dtype=np.int32),
                matchup_id=rng.integers(0, 9, size=total, dtype=np.int8),
                own_strat_id=rng.integers(1, 5, size=total, dtype=np.int8),
                opp_strat_id=rng.integers(1, 5, size=total, dtype=np.int8),
                milestone_flags=rng.integers(0, 16, size=total, dtype=np.uint8),
                feature_names=np.asarray([f"f{i}" for i in range(FEATURE_DIM_V5)]),
                posture_names=np.asarray([f"p{i}" for i in range(NUM_POSTURES)]),
                threat_names=np.asarray(["cloak_or_burrow_threat", "air_tech_threat"]),
                intent_names=np.asarray([f"i{i}" for i in range(NUM_INTENTS)]),
                research_names=np.asarray(DEFAULT_RESEARCH_NAMES_V5),
                comp_names=np.asarray(DEFAULT_COMP_NAMES_V5),
                endgame_names=np.asarray(DEFAULT_ENDGAME_NAMES),
                intel_names=np.asarray(DEFAULT_INTEL_NAMES_V5),
                eco_target_names=np.asarray(DEFAULT_ECO_TARGET_NAMES),
                strategy_names=np.asarray([f"s{i}" for i in range(16)]),
                matchup_names=np.asarray(["PvP", "PvT", "PvZ", "TvP", "TvT", "TvZ", "ZvP", "ZvT", "ZvZ"]),
            )
            (tdir / "macro_meta_v5_summary.json").write_text(
                json.dumps(
                    {
                        "feature_dim": FEATURE_DIM_V5,
                        "total_rows": total,
                        "finite_check": True,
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
            out_dir = tdir / "exported_v5"
            report = train_and_export(
                npz_path,
                out_dir,
                d=16,
                loop_mid_dim=12,
                max_loops=4,
                pol_h=8,
                strat_h=12,
                crit_h=8,
                use_step_emb=True,
                fixedpt_eps=0.20,
                belief_epochs=2,
                critic_epochs=2,
                awr_epochs=1,
                distill_epochs=2,
                batch_size=64,
                device_str="cpu",
                cpu_threads=2,
            )
            bundle = json.loads((out_dir / "macro_meta_v5.json").read_text())
            validate_macro_bundle(bundle)
            self.assertEqual(bundle["schema"], SCHEMA_VERSION_V5)
            self.assertEqual(bundle["name"], SCHEMA_NAME_V5)
            self.assertEqual(bundle["feature_dim"], FEATURE_DIM_V5)
            self.assertEqual(len(bundle["research_names"]), NUM_RESEARCH_V5)
            self.assertEqual(len(bundle["comp_names"]), NUM_COMP_V5)
            self.assertEqual(len(bundle["intel_names"]), DEFAULT_NUM_INTEL_V5)
            self.assertEqual(report["val_aiarena"]["rows"], 0)
            self.assertGreaterEqual(report["golden_cases"], 25)
            self.assertLess(report["golden_parity_max_abs_diff"], 1e-4)
            self.assertLessEqual(max(bundle["norm"]["inv_std"]), 50.0)
            self.assertAlmostEqual(bundle["norm"]["mean"][88], 0.5, places=4)
            self.assertAlmostEqual(bundle["norm"]["inv_std"][88], 2.0, places=4)
            self.assertIn("by_window", report["val_stratified"])
            self.assertIn("terran_mech_minus_bio_delta_p_hellion", report["counterfactual_probes"])

    def test_train_and_export_end_to_end_synthetic_v6_with_phase_cal_and_audit(self) -> None:
        import pro_macro_audit as PMA
        from train_pro_macro_meta import FEATURE_DIM_V6, SCHEMA_NAME_V6, SCHEMA_VERSION_V6

        with tempfile.TemporaryDirectory() as tmp:
            tdir = Path(tmp)
            npz_path = tdir / "macro_meta_v6.npz"
            rng = np.random.default_rng(166)
            n_train, n_val = 240, 120
            total = n_train + n_val
            x = rng.normal(0.0, 0.5, size=(total, FEATURE_DIM_V6)).astype(np.float32)
            x[:, 0:3] = 0.0
            for i in range(total):
                x[i, i % 3] = 1.0
            # Exact log_tick matching tick buckets 0-5m, 5-10m, 10-15m, 15m+
            ticks = np.tile(np.array([2240, 9000, 16000, 23500], dtype=np.int32), total // 4)
            x[:, 7] = (np.log1p(ticks.astype(np.float64) / 1344.0) / 3.0).astype(np.float32)
            x[:, 30] = rng.choice([0.0, 0.6], size=total, p=[0.6, 0.4]).astype(np.float32)
            x[:, 31] = rng.choice([0.0, 1.0], size=total, p=[0.7, 0.3]).astype(np.float32)
            x[:, 35] = rng.choice([-1.0, 0.0, 1.0], size=total, p=[0.25, 0.45, 0.30]).astype(np.float32)
            x[:, 55] = (ticks >= 20160).astype(np.float32)
            x[:, 60:98] = rng.uniform(0.0, 1.0, size=(total, 38)).astype(np.float32)
            x[:, 88] = 1.0

            split = np.zeros(total, dtype=np.int8)
            split[n_train:] = 1
            src = np.zeros(total, dtype=np.int8)
            done = np.zeros(total, dtype=np.bool_)
            for ep_end in range(19, total, 20):
                done[ep_end] = True
            done[n_train - 1] = True
            done[-1] = True

            y_res_m = np.ones((total, NUM_RESEARCH_V5), dtype=np.bool_)
            y_res_m[:, 7] = x[:, 2] > 0.5
            comp_m = np.zeros((total, NUM_COMP_V5), dtype=np.bool_)
            comp_m[np.ix_(x[:, 1] > 0.5, [0, 1, 2, 8, 9, 10, 17, 18, 19])] = True
            comp_m[np.ix_(x[:, 0] > 0.5, [3, 4, 11, 12, 13, 20, 21, 22, 23])] = True
            comp_m[np.ix_(x[:, 2] > 0.5, [5, 6, 7, 14, 15, 16, 24])] = True
            intel_m = np.ones((total, DEFAULT_NUM_INTEL_V5), dtype=np.bool_)
            intel_m[:, 8] = x[:, 1] > 0.5
            eco_m = np.ones((total, DEFAULT_NUM_ECO_TARGETS_V4), dtype=np.bool_)
            eco_m[:, 3] = x[:, 1] > 0.5

            np.savez_compressed(
                npz_path,
                X=x,
                split=split,
                source=src,
                done=done,
                r_step=rng.normal(0.0, 0.1, size=total).astype(np.float32),
                y_posture=rng.integers(0, NUM_POSTURES, size=total, dtype=np.int64),
                y_threats=np.stack(
                    [(x[:, 31] > 0.5).astype(np.float32), (x[:, 30] > 0.2).astype(np.float32)],
                    axis=1,
                ),
                y_intent=rng.integers(0, NUM_INTENTS, size=total, dtype=np.int64),
                y_research=(rng.random((total, NUM_RESEARCH_V5)) < 0.25).astype(np.float32),
                y_research_valid=np.ones(total, dtype=np.bool_),
                y_research_mask=y_res_m,
                y_comp=(rng.random((total, NUM_COMP_V5)) < 0.20).astype(np.float32),
                y_comp_mask=comp_m,
                y_endgame=(rng.random((total, NUM_ENDGAME)) < 0.25).astype(np.float32),
                y_endgame_mask=(ticks >= 16128),
                y_intel=(rng.random((total, DEFAULT_NUM_INTEL_V5)) < 0.25).astype(np.float32),
                y_intel_mask=intel_m,
                y_eco_targets=rng.uniform(0.1, 1.1, size=(total, DEFAULT_NUM_ECO_TARGETS_V4)).astype(
                    np.float32
                ),
                y_eco_target_mask=eco_m,
                y_harass_opener=(rng.random(total) < 0.3).astype(np.float32),
                sample_weight=np.ones(total, dtype=np.float32),
                tick=ticks,
                matchup_id=rng.integers(0, 9, size=total, dtype=np.int8),
                own_strat_id=rng.integers(1, 5, size=total, dtype=np.int8),
                opp_strat_id=rng.integers(1, 5, size=total, dtype=np.int8),
                milestone_flags=np.zeros(total, dtype=np.uint8),
                strategy_names=np.asarray(["Unknown", "Stargate", "Mech", "Bio-Tank-Mine", "Roach-Ravager"]),
                matchup_names=np.asarray(["PvP", "PvT", "PvZ", "TvP", "TvT", "TvZ", "ZvP", "ZvT", "ZvZ"]),
                feature_names=np.asarray([f"f{i}" for i in range(FEATURE_DIM_V6)]),
                posture_names=np.asarray([f"p{i}" for i in range(NUM_POSTURES)]),
                threat_names=np.asarray(["cloak_or_burrow_threat", "air_tech_threat"]),
                intent_names=np.asarray([f"i{i}" for i in range(NUM_INTENTS)]),
                research_names=np.asarray(DEFAULT_RESEARCH_NAMES_V5),
                comp_names=np.asarray(DEFAULT_COMP_NAMES_V5),
                endgame_names=np.asarray(DEFAULT_ENDGAME_NAMES),
                intel_names=np.asarray(DEFAULT_INTEL_NAMES_V5),
                eco_target_names=np.asarray(DEFAULT_ECO_TARGET_NAMES),
            )
            summary_path = tdir / "macro_meta_v6_summary.json"
            summary_path.write_text(
                json.dumps(
                    {
                        "feature_dim": FEATURE_DIM_V6,
                        "total_rows": total,
                        "finite_check": True,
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
            out_dir = tdir / "exported_v6"
            report = train_and_export(
                npz_path,
                out_dir,
                summary_path=summary_path,
                d=16,
                loop_mid_dim=12,
                max_loops=4,
                pol_h=8,
                strat_h=12,
                crit_h=8,
                use_step_emb=True,
                belief_epochs=1,
                critic_epochs=1,
                awr_epochs=0,
                distill_epochs=1,
                batch_size=64,
                device_str="cpu",
                cpu_threads=2,
            )
            bundle_path = out_dir / "macro_meta_v6.json"
            bundle = json.loads(bundle_path.read_text())
            validate_macro_bundle(bundle)
            self.assertEqual(bundle["schema"], SCHEMA_VERSION_V6)
            self.assertEqual(bundle["name"], SCHEMA_NAME_V6)
            self.assertEqual(bundle["feature_dim"], FEATURE_DIM_V6)
            self.assertLess(report["golden_parity_max_abs_diff"], 1e-4)
            cal = bundle["calibration"]
            self.assertEqual(len(cal["phase_posture_temps"]), 4)
            self.assertEqual(len(cal["phase_intent_temps"]), 4)
            self.assertEqual(np.asarray(cal["phase_comp_temps"]).shape, (4, NUM_COMP_V5))
            self.assertEqual(np.asarray(cal["phase_comp_biases"]).shape, (4, NUM_COMP_V5))
            self.assertEqual(len(cal["comp_base_rates"]), NUM_COMP_V5)
            self.assertEqual(len(cal["comp_calibrated_thresholds"]), NUM_COMP_V5)
            self.assertEqual(len(cal["threat_base_rates"]), 2)

            # Reject bad phase calibration shape
            bad_ph = copy.deepcopy(bundle)
            bad_ph["calibration"]["phase_comp_temps"] = bad_ph["calibration"]["phase_comp_temps"][:-1]
            with self.assertRaises(ValueError):
                validate_macro_bundle(bad_ph)

            # Verify full roundtrip through M1-M4 audit harness (30 golden vectors + parity <= 1e-4)
            ev = PMA.evaluate_macro_bundle(bundle_path, npz_path, summary_json=summary_path)
            self.assertTrue(ev["all_finite"])
            self.assertTrue(ev["leakage"]["passed"])
            self.assertGreaterEqual(ev["parity"]["checked_golden_vectors"], 20)
            self.assertLessEqual(ev["parity"]["max_abs_diff"], 1e-4)

    def test_train_and_export_end_to_end_synthetic_v7_with_rollout_and_audit(self) -> None:
        import pro_macro_audit as PMA
        from train_pro_macro_meta import (
            DEFAULT_ECO_TARGET_NAMES_V7,
            DEFAULT_NUM_ECO_TARGETS_V7,
            FEATURE_DIM_V7,
            PREV_POSTURE_COL_END,
            PREV_POSTURE_COL_START,
            SCHEMA_NAME_V7,
            SCHEMA_VERSION_V7,
            rollout_prev_posture_features,
        )

        with tempfile.TemporaryDirectory() as tmp:
            tdir = Path(tmp)
            npz_path = tdir / "macro_meta_v7.npz"
            rng = np.random.default_rng(707)
            n_train, n_val = 240, 120
            total = n_train + n_val
            x = rng.normal(0.0, 0.5, size=(total, FEATURE_DIM_V7)).astype(np.float32)
            # Zero out stateful prev_posture + dwell slots on disk (exact v7 extractor contract)
            x[:, PREV_POSTURE_COL_START:PREV_POSTURE_COL_END] = 0.0
            ticks = np.zeros(total, dtype=np.int32)
            done = np.zeros(total, dtype=np.bool_)
            for ep_i, ep_start in enumerate(range(0, total, 20)):
                ep_end = min(total, ep_start + 20)
                base_t = 112 + (ep_i % 4) * 5600
                ticks[ep_start:ep_end] = base_t + np.arange(ep_end - ep_start) * 112
                done[ep_end - 1] = True
            x[:, 7] = (np.log1p(ticks.astype(np.float32) / 1344.0) / 3.0).astype(np.float32)
            x[:, 30] = rng.choice([0.0, 0.6], size=total, p=[0.6, 0.4]).astype(np.float32)
            x[:, 31] = rng.choice([0.0, 1.0], size=total, p=[0.7, 0.3]).astype(np.float32)
            x[:, 88] = 1.0
            x[:, 98:103] = rng.uniform(0.0, 1.0, size=(total, 5)).astype(np.float32)

            split = np.zeros(total, dtype=np.int8)
            split[n_train:] = 1
            src = np.zeros(total, dtype=np.int8)
            done[n_train - 1] = True
            done[-1] = True

            y_res_m = np.ones((total, NUM_RESEARCH_V5), dtype=np.bool_)
            comp_m = np.ones((total, NUM_COMP_V5), dtype=np.bool_)
            intel_m = np.ones((total, DEFAULT_NUM_INTEL_V5), dtype=np.bool_)
            eco_m = np.zeros((total, DEFAULT_NUM_ECO_TARGETS_V7), dtype=np.bool_)
            eco_m[:, :3] = True
            eco_m[0::3, [3, 4]] = True     # T
            eco_m[1::3, [4]] = True        # P
            eco_m[2::3, [5, 6]] = True     # Z

            np.savez_compressed(
                npz_path,
                X=x,
                split=split,
                source=src,
                done=done,
                r_step=rng.normal(0.0, 0.1, size=total).astype(np.float32),
                y_posture=rng.integers(0, NUM_POSTURES, size=total, dtype=np.int64),
                y_threats=np.stack(
                    [(x[:, 31] > 0.5).astype(np.float32), (x[:, 30] > 0.2).astype(np.float32)],
                    axis=1,
                ),
                y_intent=rng.integers(0, NUM_INTENTS, size=total, dtype=np.int64),
                y_research=(rng.random((total, NUM_RESEARCH_V5)) < 0.25).astype(np.float32),
                y_research_valid=np.ones(total, dtype=np.bool_),
                y_research_mask=y_res_m,
                y_comp=(rng.random((total, NUM_COMP_V5)) < 0.20).astype(np.float32),
                y_comp_mask=comp_m,
                y_endgame=(rng.random((total, NUM_ENDGAME)) < 0.25).astype(np.float32),
                y_endgame_mask=(ticks >= 16128),
                y_intel=(rng.random((total, DEFAULT_NUM_INTEL_V5)) < 0.25).astype(np.float32),
                y_intel_mask=intel_m,
                y_eco_targets=rng.uniform(0.1, 1.1, size=(total, DEFAULT_NUM_ECO_TARGETS_V7)).astype(
                    np.float32
                ),
                y_eco_target_mask=eco_m,
                y_harass_opener=(rng.random(total) < 0.3).astype(np.float32),
                sample_weight=np.ones(total, dtype=np.float32),
                tick=ticks,
                matchup_id=rng.integers(0, 9, size=total, dtype=np.int8),
                own_strat_id=rng.integers(1, 5, size=total, dtype=np.int8),
                opp_strat_id=rng.integers(1, 5, size=total, dtype=np.int8),
                milestone_flags=np.zeros(total, dtype=np.uint8),
                strategy_names=np.asarray(["Unknown", "Stargate", "Mech", "Bio-Tank-Mine", "Roach-Ravager"]),
                matchup_names=np.asarray(["PvP", "PvT", "PvZ", "TvP", "TvT", "TvZ", "ZvP", "ZvT", "ZvZ"]),
                feature_names=np.asarray([f"f{i}" for i in range(FEATURE_DIM_V7)]),
                posture_names=np.asarray([f"p{i}" for i in range(NUM_POSTURES)]),
                threat_names=np.asarray(["cloak_or_burrow_threat", "air_tech_threat"]),
                intent_names=np.asarray([f"i{i}" for i in range(NUM_INTENTS)]),
                research_names=np.asarray(DEFAULT_RESEARCH_NAMES_V5),
                comp_names=np.asarray(DEFAULT_COMP_NAMES_V5),
                endgame_names=np.asarray(DEFAULT_ENDGAME_NAMES),
                intel_names=np.asarray(DEFAULT_INTEL_NAMES_V5),
                eco_target_names=np.asarray(DEFAULT_ECO_TARGET_NAMES_V7),
            )
            summary_path = tdir / "macro_meta_v7_summary.json"
            summary_path.write_text(
                json.dumps(
                    {
                        "feature_dim": FEATURE_DIM_V7,
                        "total_rows": total,
                        "finite_check": True,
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
            out_dir = tdir / "exported_v7"
            report = train_and_export(
                npz_path,
                out_dir,
                summary_path=summary_path,
                d=16,
                loop_mid_dim=12,
                max_loops=4,
                pol_h=8,
                strat_h=12,
                crit_h=8,
                use_step_emb=True,
                belief_epochs=4,
                critic_epochs=1,
                awr_epochs=0,
                distill_epochs=1,
                batch_size=64,
                device_str="cpu",
                cpu_threads=2,
            )
            bundle_path = out_dir / "macro_meta_v7.json"
            bundle = json.loads(bundle_path.read_text())
            validate_macro_bundle(bundle)
            self.assertEqual(bundle["schema"], SCHEMA_VERSION_V7)
            self.assertEqual(bundle["name"], SCHEMA_NAME_V7)
            self.assertEqual(bundle["feature_dim"], FEATURE_DIM_V7)
            self.assertEqual(bundle["dims"]["num_eco_targets"], DEFAULT_NUM_ECO_TARGETS_V7)
            self.assertEqual(len(bundle["eco_target_names"]), DEFAULT_NUM_ECO_TARGETS_V7)
            # Identity normalization on stateful slots 103..108
            self.assertEqual(bundle["norm"]["mean"][PREV_POSTURE_COL_START:PREV_POSTURE_COL_END], [0.0] * 6)
            self.assertEqual(bundle["norm"]["inv_std"][PREV_POSTURE_COL_START:PREV_POSTURE_COL_END], [1.0] * 6)
            self.assertLess(report["golden_parity_max_abs_diff"], 1e-4)

            # Verify rollout populates 15s-lagged one-hot prev_posture + dwell strictly past step 3
            reloaded = load_macro_net_from_bundle(bundle).eval()
            x_roll = rollout_prev_posture_features(
                reloaded,
                x[n_train:],
                done[n_train:],
                ticks[n_train:],
                np.asarray(bundle["norm"]["mean"], dtype=np.float32),
                np.asarray(bundle["norm"]["inv_std"], dtype=np.float32),
                max_loops=4,
                kl_thresh=0.015,
                min_loops=2,
                device=torch.device("cpu"),
            )
            # First 3 steps of episode 0 are strictly cold-start zeros; step 3+ has valid one-hot + dwell > 0
            self.assertTrue(np.all(x_roll[:3, PREV_POSTURE_COL_START:PREV_POSTURE_COL_END] == 0.0))
            self.assertAlmostEqual(float(x_roll[3, PREV_POSTURE_COL_START : PREV_POSTURE_COL_START + 5].sum()), 1.0, places=5)
            self.assertGreater(float(x_roll[3, PREV_POSTURE_COL_END - 1]), 0.0)

            # Verify full roundtrip through M1-M4 audit harness (rollout + 7 eco heads + golden parity)
            ev = PMA.evaluate_macro_bundle(bundle_path, npz_path, summary_json=summary_path)
            self.assertTrue(ev["all_finite"])
            self.assertTrue(ev["leakage"]["passed"])
            self.assertGreaterEqual(ev["parity"]["checked_golden_vectors"], 20)
            self.assertLessEqual(ev["parity"]["max_abs_diff"], 1e-4)
            self.assertEqual(len(ev["overall"]["eco"]["per_head"]), DEFAULT_NUM_ECO_TARGETS_V7)

    def test_v9_matchup_onehot_and_per_matchup_calibration_roundtrip(self) -> None:
        import pro_macro_audit as PMA
        import pro_macro_extract as PME
        from train_pro_macro_meta import (
            FEATURE_DIM_V8,
            FEATURE_DIM_V9,
            MATCHUP_COL_END_V9,
            MATCHUP_COL_START_V9,
            MATCHUP_NAMES_V9,
            SCHEMA_NAME_V9,
            SCHEMA_VERSION_V9,
            reference_macro_forward,
        )

        with tempfile.TemporaryDirectory() as td:
            tdir = Path(td)
            npz_v4 = tdir / "v4.npz"
            _write_synthetic_v4_dataset(npz_v4, n_train=240, n_val=120)
            raw = np.load(npz_v4, allow_pickle=False)
            d8 = {k: raw[k] for k in raw.files}
            rng = np.random.default_rng(109)
            n_all = len(d8["X"])
            x8 = np.zeros((n_all, FEATURE_DIM_V8), dtype=np.float32)
            x8[:, : d8["X"].shape[1]] = d8["X"]
            x8[:, 88] = 1.0  # enemy_race_known_flag
            # Ensure all 9 matchups exist cleanly across rows
            own_r = np.arange(n_all) % 3
            en_r = (np.arange(n_all) // 3) % 3
            x8[:, 0:6] = 0.0
            x8[np.arange(n_all), own_r] = 1.0
            x8[np.arange(n_all), 3 + en_r] = 1.0
            d8["X"] = x8
            d8["feature_names"] = np.asarray(PME.MACRO_FEATURE_NAMES_V8)
            d8["y_research"] = rng.integers(0, 2, (n_all, 8)).astype(np.float32)
            d8["y_research_mask"] = np.ones((n_all, 8), dtype=np.bool_)
            d8["research_names"] = np.asarray(PME.RESEARCH_NAMES_V5)
            d8["y_comp"] = rng.integers(0, 2, (n_all, 25)).astype(np.float32)
            d8["y_comp_mask"] = np.ones((n_all, 25), dtype=np.bool_)
            d8["comp_names"] = np.asarray(PME.COMP_COUNTER_NAMES_V5)
            d8["y_intel"] = rng.integers(0, 2, (n_all, 9)).astype(np.float32)
            d8["y_intel_mask"] = np.ones((n_all, 9), dtype=np.bool_)
            d8["intel_names"] = np.asarray(PME.INTEL_NAMES_V5)
            d8["y_eco_targets"] = rng.uniform(0.1, 1.0, (n_all, 7)).astype(np.float32)
            d8["y_eco_target_mask"] = np.ones((n_all, 7), dtype=np.bool_)
            d8["eco_target_names"] = np.asarray(PME.ECO_TARGET_NAMES_V7)
            d8["tick"] = (np.arange(n_all, dtype=np.int32) % 30) * 112 + 224
            d8["matchup_id"] = (own_r * 3 + en_r).astype(np.int8)
            d8["matchup_names"] = np.asarray(PME.MATCHUP_NAMES)

            npz_v8 = tdir / "macro_meta_v8.npz"
            np.savez_compressed(npz_v8, **d8)
            sum_v8 = tdir / "macro_meta_v8_summary.json"
            sum_v8.write_text(
                json.dumps(
                    {
                        "feature_dim": FEATURE_DIM_V8,
                        "total_rows": n_all,
                        "finite_check": True,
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
            npz_v9 = tdir / "macro_meta_v9.npz"
            sum_v9 = tdir / "macro_meta_v9_summary.json"
            PME.upgrade_macro_v8_to_v9_npz(npz_v8, npz_v9, v8_summary=sum_v8, v9_summary=sum_v9)

            out_dir = tdir / "exported_v9"
            report = train_and_export(
                npz_v9,
                out_dir,
                summary_path=sum_v9,
                d=16,
                loop_mid_dim=12,
                max_loops=4,
                pol_h=8,
                strat_h=12,
                crit_h=8,
                use_step_emb=True,
                belief_epochs=4,
                critic_epochs=1,
                awr_epochs=0,
                distill_epochs=1,
                batch_size=64,
                device_str="cpu",
                cpu_threads=2,
            )
            bundle_path = out_dir / "macro_meta_v9.json"
            bundle = json.loads(bundle_path.read_text())
            validate_macro_bundle(bundle)
            self.assertEqual(bundle["schema"], SCHEMA_VERSION_V9)
            self.assertEqual(bundle["name"], SCHEMA_NAME_V9)
            self.assertEqual(bundle["feature_dim"], FEATURE_DIM_V9)
            self.assertEqual(bundle["matchup_names"], list(MATCHUP_NAMES_V9))
            self.assertEqual(bundle["norm"]["mean"][MATCHUP_COL_START_V9:MATCHUP_COL_END_V9], [0.0] * 9)
            self.assertEqual(bundle["norm"]["inv_std"][MATCHUP_COL_START_V9:MATCHUP_COL_END_V9], [1.0] * 9)
            cal = bundle["calibration"]
            self.assertEqual(len(cal["matchup_posture_temps"]), 9)
            self.assertEqual(np.asarray(cal["matchup_comp_temps"]).shape, (9, 25))
            self.assertEqual(np.asarray(cal["matchup_comp_biases"]).shape, (9, 25))
            self.assertEqual(np.asarray(cal["matchup_comp_base_rates"]).shape, (9, 25))
            self.assertEqual(np.asarray(cal["matchup_comp_calibrated_thresholds"]).shape, (9, 25))
            self.assertLess(report["golden_parity_max_abs_diff"], 1e-4)

            gdoc = json.loads((out_dir / "golden_vectors.json").read_text())
            unk_cases = [c for c in gdoc["cases"] if c.get("source") == "random_unrevealed"]
            self.assertGreaterEqual(len(unk_cases), 1)
            self.assertEqual(sum(abs(v) for v in unk_cases[0]["x"][MATCHUP_COL_START_V9:MATCHUP_COL_END_V9]), 0.0)
            ref_u = reference_macro_forward(bundle, unk_cases[0]["x"], adaptive=True)
            self.assertLess(
                float(np.max(np.abs(np.asarray(ref_u["comp_probs"]) - np.asarray(unk_cases[0]["expected_adaptive"]["comp_probs"])))),
                1e-5,
            )

            ev = PMA.evaluate_macro_bundle(bundle_path, npz_v9, summary_json=sum_v9)
            self.assertTrue(ev["all_finite"])
            self.assertTrue(ev["leakage"]["passed"])
            self.assertEqual(ev["parity"]["checked_golden_vectors"], len(gdoc["cases"]))
            self.assertLessEqual(ev["parity"]["max_abs_diff"], 1e-4)


def _write_synthetic_v4_dataset(
    path: Path,
    *,
    n_train: int = 240,
    n_val: int = 120,
) -> Path:
    rng = np.random.default_rng(71)
    total = n_train + n_val
    fdim = FEATURE_DIM_V4
    x = rng.normal(0.0, 0.5, size=(total, fdim)).astype(np.float32)
    x[:, 7] = rng.uniform(0.3, 1.2, size=total).astype(np.float32)
    x[:, 30] = rng.choice([0.0, 0.6], size=total, p=[0.6, 0.4]).astype(np.float32)
    x[:, 31] = rng.choice([0.0, 1.0], size=total, p=[0.7, 0.3]).astype(np.float32)
    x[:, 35] = rng.choice([-1.0, 0.0, 1.0], size=total, p=[0.25, 0.45, 0.30]).astype(np.float32)
    x[:, 55] = rng.choice([0.0, 0.5, 1.0], size=total, p=[0.6, 0.2, 0.2]).astype(np.float32)
    x[:, 60:68] = rng.uniform(0.0, 1.0, size=(total, 8)).astype(np.float32)
    x[:, 68:74] = rng.uniform(0.0, 0.5, size=(total, 6)).astype(np.float32)

    split = np.zeros(total, dtype=np.int8)
    split[n_train:] = 1
    src = np.zeros(total, dtype=np.int8)
    src[::3] = 1

    done = np.zeros(total, dtype=np.bool_)
    for ep_end in range(19, total, 20):
        done[ep_end] = True
    done[n_train - 1] = True
    done[-1] = True

    r_step = rng.normal(0.0, 0.1, size=total).astype(np.float32)
    y_posture = np.where(x[:, 35] < -0.5, 0, rng.integers(1, NUM_POSTURES, size=total)).astype(
        np.int64
    )
    y_threats = np.stack(
        [(x[:, 31] > 0.5).astype(np.float32), (x[:, 30] > 0.2).astype(np.float32)], axis=1
    )
    y_intent = rng.integers(0, NUM_INTENTS, size=total, dtype=np.int64)
    comp_m = np.zeros((total, NUM_COMP_V4), dtype=np.bool_)
    comp_m[0::3, [0, 1, 2, 8, 9, 10]] = True
    comp_m[1::3, [3, 4, 11, 12, 13]] = True
    comp_m[2::3, [5, 6, 7, 14, 15, 16]] = True

    pro_m = src == 0
    intel_m = np.zeros((total, DEFAULT_NUM_INTEL_V4), dtype=np.bool_)
    intel_m[pro_m, :] = True
    eco_m = np.zeros((total, DEFAULT_NUM_ECO_TARGETS_V4), dtype=np.bool_)
    eco_m[pro_m, :3] = True
    eco_m[pro_m & ((np.arange(total) % 3) == 0), 3] = True

    np.savez_compressed(
        path,
        X=x,
        split=split,
        source=src,
        done=done,
        r_step=r_step,
        y_posture=y_posture,
        y_threats=y_threats,
        y_intent=y_intent,
        y_research=(rng.random((total, NUM_RESEARCH)) < 0.25).astype(np.float32),
        y_research_valid=np.ones(total, dtype=np.bool_),
        y_comp=(rng.random((total, NUM_COMP_V4)) < 0.20).astype(np.float32),
        y_comp_mask=comp_m,
        y_endgame=(rng.random((total, NUM_ENDGAME)) < 0.25).astype(np.float32),
        y_endgame_mask=x[:, 55] >= 0.5,
        y_intel=(rng.random((total, DEFAULT_NUM_INTEL_V4)) < 0.25).astype(np.float32),
        y_intel_mask=intel_m,
        y_eco_targets=rng.uniform(0.1, 1.1, size=(total, DEFAULT_NUM_ECO_TARGETS_V4)).astype(
            np.float32
        ),
        y_eco_target_mask=eco_m,
        sample_weight=np.where(x[:, 55] >= 0.5, 2.5, 1.0).astype(np.float32),
        feature_names=np.asarray([f"f{i}" for i in range(fdim)]),
        posture_names=np.asarray([f"p{i}" for i in range(NUM_POSTURES)]),
        threat_names=np.asarray(["cloak_or_burrow_threat", "air_tech_threat"]),
        intent_names=np.asarray([f"i{i}" for i in range(NUM_INTENTS)]),
        research_names=np.asarray(DEFAULT_RESEARCH_NAMES),
        comp_names=np.asarray(DEFAULT_COMP_NAMES_V4),
        endgame_names=np.asarray(DEFAULT_ENDGAME_NAMES),
        intel_names=np.asarray(DEFAULT_INTEL_NAMES),
        eco_target_names=np.asarray(DEFAULT_ECO_TARGET_NAMES),
    )
    summary_path = path.parent / "macro_meta_v4_summary.json"
    summary_path.write_text(
        json.dumps(
            {
                "feature_dim": fdim,
                "total_rows": total,
                "finite_check": True,
                "leakage_audit": {"test_origins": 0, "reserved_origins": 0},
            },
            indent=2,
        )
        + "\n"
    )
    return summary_path


if __name__ == "__main__":
    unittest.main()
