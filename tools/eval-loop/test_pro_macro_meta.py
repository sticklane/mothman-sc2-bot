"""Unit tests for Wave W08B Contract B Looped MacroMeta trainer and exporter."""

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
    FEATURE_DIM,
    NUM_INTENTS,
    NUM_POSTURES,
    SCHEMA_NAME,
    SCHEMA_VERSION,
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
    kl_thresh: float = 0.01,
    min_loops: int = 2,
) -> dict[str, Any]:
    mean = np.zeros(FEATURE_DIM, dtype=np.float32)
    inv_std = np.ones(FEATURE_DIM, dtype=np.float32)
    return {
        "schema": SCHEMA_VERSION,
        "name": SCHEMA_NAME,
        "step_loops": STEP_LOOPS,
        "feature_dim": FEATURE_DIM,
        "feature_names": [f"f{i}" for i in range(FEATURE_DIM)],
        "posture_names": [f"p{i}" for i in range(NUM_POSTURES)],
        "threat_names": ["cloak_or_burrow_threat", "air_tech_threat"],
        "intent_names": [f"i{i}" for i in range(NUM_INTENTS)],
        "dims": {
            "d": net.d,
            "loop_mid_dim": net.loop_mid_dim,
            "max_loops": net.max_loops,
            "pol_h": net.pol_h,
            "crit_h": net.crit_h,
        },
        "adaptive_exit": {
            "kl_thresh": kl_thresh,
            "min_loops": min_loops,
        },
        "norm": {
            "mean": _round_list(mean, 6),
            "inv_std": _round_list(inv_std, 6),
        },
        "weights": {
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
        },
        "calibration": {
            "posture_temp": 1.15,
            "threat_temps": [0.95, 1.05],
            "intent_temp": 1.10,
        },
        "q_rerank": {
            "beta": 0.5,
            "min_pro_prob": 0.03,
            "q_clip": 1.0,
        },
    }


def _write_synthetic_dataset(
    path: Path,
    *,
    n_train: int = 240,
    n_val: int = 120,
    cross_split_episode: bool = False,
    test_origins: int = 0,
    reserved_origins: int = 0,
) -> Path:
    rng = np.random.default_rng(42)
    total = n_train + n_val
    x = rng.normal(0.0, 0.5, size=(total, FEATURE_DIM)).astype(np.float32)
    x[:, 7] = rng.uniform(0.3, 1.2, size=total).astype(np.float32)
    x[:, 30] = rng.choice([0.0, 0.6], size=total, p=[0.6, 0.4]).astype(np.float32)
    x[:, 31] = rng.choice([0.0, 1.0], size=total, p=[0.7, 0.3]).astype(np.float32)
    x[:, 35] = rng.choice([-1.0, 0.0, 1.0], size=total, p=[0.25, 0.45, 0.30]).astype(np.float32)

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
        feature_names=np.asarray([f"f{i}" for i in range(FEATURE_DIM)]),
        posture_names=np.asarray([f"p{i}" for i in range(NUM_POSTURES)]),
        threat_names=np.asarray(["cloak_or_burrow_threat", "air_tech_threat"]),
        intent_names=np.asarray([f"i{i}" for i in range(NUM_INTENTS)]),
    )
    summary = {
        "feature_dim": FEATURE_DIM,
        "total_rows": total,
        "finite_check": True,
        "leakage_audit": {
            "test_origins": test_origins,
            "reserved_origins": reserved_origins,
        },
    }
    summary_path = path.parent / "macro_meta_v2_summary.json"
    summary_path.write_text(json.dumps(summary, indent=2) + "\n")
    return summary_path


class TestProMacroMeta(unittest.TestCase):
    def test_validate_bundle_accepts_contract_b_and_rejects_malformed(self) -> None:
        torch.manual_seed(7)
        net = LoopedMacroMetaNet(d=8, loop_mid_dim=6, max_loops=4, pol_h=6, crit_h=6, dropout=0.0)
        bundle = _make_bundle_from_net(net)
        validate_macro_bundle(bundle)

        bad_schema = copy.deepcopy(bundle)
        bad_schema["schema"] = 99
        with self.assertRaises(ValueError):
            validate_macro_bundle(bad_schema)

        bad_loops = copy.deepcopy(bundle)
        bad_loops["adaptive_exit"]["min_loops"] = 5
        with self.assertRaises(ValueError):
            validate_macro_bundle(bad_loops)

        bad_shape = copy.deepcopy(bundle)
        bad_shape["weights"]["core_fc1"]["w"] = bad_shape["weights"]["core_fc1"]["w"][:-1]
        with self.assertRaises(ValueError):
            validate_macro_bundle(bad_shape)

        bad_cal = copy.deepcopy(bundle)
        bad_cal["calibration"]["threat_temps"] = [1.0, 0.0]
        with self.assertRaises(ValueError):
            validate_macro_bundle(bad_cal)

        bad_qr = copy.deepcopy(bundle)
        bad_qr["q_rerank"]["beta"] = -0.1
        with self.assertRaises(ValueError):
            validate_macro_bundle(bad_qr)

    def test_pytorch_numpy_exact_parity_fixed_and_adaptive(self) -> None:
        torch.manual_seed(11)
        net = LoopedMacroMetaNet(
            d=12, loop_mid_dim=8, max_loops=4, pol_h=8, crit_h=8, dropout=0.0
        ).eval()
        bundle = _make_bundle_from_net(net, kl_thresh=0.01, min_loops=2)
        reloaded = load_macro_net_from_bundle(bundle).eval()

        rng = np.random.default_rng(123)
        max_diff = 0.0
        checked = 0
        for _ in range(30):
            x_raw = rng.normal(0.0, 1.0, size=(FEATURE_DIM,)).astype(np.float32)
            ref_fix = reference_macro_forward(bundle, x_raw, adaptive=False)
            ref_adp = reference_macro_forward(bundle, x_raw, adaptive=True)
            if any(abs(k - 0.01) <= 5e-4 for k in ref_fix["step_kls"]):
                continue
            with torch.no_grad():
                xn = torch.from_numpy(x_raw).unsqueeze(0)
                pl_f, tl_f, il_f, _, z_f = reloaded.forward_steps(xn, n_loops=4)[-1]
                qv_f, vv_f = reloaded.critic_from_z(z_f)
                pl_a, tl_a, il_a, z_a, la = _infer_adaptive_batch(
                    reloaded, xn, max_loops=4, kl_thresh=0.01, min_loops=2
                )
                qv_a, vv_a = reloaded.critic_from_z(z_a)

            self.assertEqual(ref_fix["loops_used"], 4)
            self.assertEqual(ref_adp["loops_used"], int(la[0].item()))
            diffs = [
                float(np.max(np.abs(np.asarray(ref_fix["posture_logits"]) - pl_f[0].numpy()))),
                float(np.max(np.abs(np.asarray(ref_fix["threat_logits"]) - tl_f[0].numpy()))),
                float(np.max(np.abs(np.asarray(ref_fix["intent_logits"]) - il_f[0].numpy()))),
                float(np.max(np.abs(np.asarray(ref_fix["q_values"]) - qv_f[0].numpy()))),
                abs(float(ref_fix["v_value"]) - float(vv_f[0].item())),
                float(
                    np.max(
                        np.abs(
                            np.asarray(ref_adp["posture_probs"])
                            - F.softmax(pl_a[0] / 1.15, dim=-1).numpy()
                        )
                    )
                ),
                float(
                    np.max(
                        np.abs(
                            np.asarray(ref_adp["threat_probs"])
                            - torch.sigmoid(
                                tl_a[0] / torch.tensor([0.95, 1.05], dtype=torch.float32)
                            ).numpy()
                        )
                    )
                ),
                float(
                    np.max(
                        np.abs(
                            np.asarray(ref_adp["intent_probs"])
                            - F.softmax(il_a[0] / 1.10, dim=-1).numpy()
                        )
                    )
                ),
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
        # Step 0: r0 + 0.5*r1 = 2.0, next=2, done=0, gam=0.25
        self.assertAlmostEqual(float(n_ret[0]), 2.0, places=5)
        self.assertEqual(int(n_nxt[0]), 2)
        self.assertEqual(float(n_done[0]), 0.0)
        self.assertAlmostEqual(float(n_gam[0]), 0.25, places=5)
        # Step 1: r1 + 0.5*r2 = 4.0, terminates at step 2 -> done=1, gam=0
        self.assertAlmostEqual(float(n_ret[1]), 4.0, places=5)
        self.assertEqual(int(n_nxt[1]), 2)
        self.assertEqual(float(n_done[1]), 1.0)
        self.assertAlmostEqual(float(n_gam[1]), 0.0, places=5)
        # Episode 1 MC does not bleed into Episode 2
        self.assertAlmostEqual(float(mc[2]), 4.0, places=5)
        self.assertAlmostEqual(float(mc[3]), 20.0, places=5)

    def test_refuses_leaked_dataset_and_split_crossing_transitions(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tdir = Path(tmp)
            leaked_npz = tdir / "leaked.npz"
            _write_synthetic_dataset(leaked_npz, test_origins=1)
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
            _write_synthetic_dataset(cross_npz, cross_split_episode=True)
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

    def test_train_and_export_end_to_end_synthetic(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tdir = Path(tmp)
            npz_path = tdir / "macro_meta_dataset_v2.npz"
            _write_synthetic_dataset(npz_path, n_train=240, n_val=120)
            out_dir = tdir / "exported"
            report = train_and_export(
                npz_path,
                out_dir,
                d=12,
                loop_mid_dim=8,
                max_loops=4,
                pol_h=8,
                crit_h=8,
                belief_epochs=2,
                critic_epochs=2,
                awr_epochs=1,
                distill_epochs=2,
                batch_size=64,
                device_str="cpu",
            )
            model_path = out_dir / "macro_meta_v1.json"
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
            self.assertGreaterEqual(len(golden["cases"]), 10)
            self.assertLess(report["golden_parity_max_abs_diff"], 1e-4)
            self.assertIn(
                "nat_absent_minus_present_delta_p_onebase",
                report["counterfactual_probes"],
            )

            for case in golden["cases"]:
                ref_fix = reference_macro_forward(bundle, case["x"], adaptive=False)
                ref_adp = reference_macro_forward(bundle, case["x"], adaptive=True)
                self.assertEqual(ref_fix["loops_used"], case["expected_fixed_max"]["loops_used"])
                self.assertEqual(ref_adp["loops_used"], case["expected_adaptive"]["loops_used"])
                diff = float(
                    np.max(
                        np.abs(
                            np.asarray(ref_adp["reranked_intent_probs"])
                            - np.asarray(case["expected_adaptive"]["reranked_intent_probs"])
                        )
                    )
                )
                self.assertLess(diff, 1e-5)


if __name__ == "__main__":
    unittest.main()
