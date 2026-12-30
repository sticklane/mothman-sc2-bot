"""Unit tests for Experiment 8A IQL + HL-Gauss critic trainer and #309/#313 schema."""

from __future__ import annotations

import copy
import json
import sys
import tempfile
import unittest
from pathlib import Path

import numpy as np
import torch

HERE = Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

from pro_combat_iql import (
    ExportQCriticNet,
    IQLConfig,
    audit_q_rerank_beta_sweep,
    build_live_transitions,
    expectile_loss,
    extract_h2_backbone,
    extract_live_summary_features,
    hl_gauss_centers,
    hl_gauss_probs,
    load_q_critic_into_net,
    merge_transitions_caches,
    probe_q_critic_behavior,
    run_iql_pipeline,
    save_transitions_cache,
)
from pro_combat_schema import (
    ACTOR_FEAT_DIM,
    ALLY_FEAT_DIM,
    DEFAULT_SPELL_THRESHOLDS,
    ENEMY_FEAT_DIM,
    K_ALLIES,
    K_ENEMIES,
    NUM_ACTIONS,
    RACES,
    load_bundle,
    reference_forward,
    reference_q_forward,
    unit_idx,
    validate_bundle,
)
from pro_combat_stage2 import load_bundle_into_net
from test_pro_combat_stage2 import (
    _combat_row,
    _make_splits_and_reserved,
    _write_duel,
    _write_synthetic_offline_npz,
)
from train_pro_combat_v2 import (
    ProCombatV2Net,
    WorkerDefenseNet,
    WorkerPolicyV2Net,
    _export_linear,
    export_bundle,
)


def _make_v27_bundle(path: Path) -> dict:
    torch.manual_seed(321)
    net = ProCombatV2Net(dropout=0.0)
    wnet = WorkerDefenseNet()
    w2net = WorkerPolicyV2Net()
    cal = {r: {"temperature": 1.0, "noop_bias": 0.0, "cast_bias": 0.0} for r in RACES}
    bundle = export_bundle(net, cal, wnet, worker_v2_net=w2net)
    bundle["spell_thresholds"] = dict(DEFAULT_SPELL_THRESHOLDS)
    bundle["worker_policy_v2"] = {
        "fc1": _export_linear(w2net.fc1),
        "fc2": _export_linear(w2net.fc2),
        "out": _export_linear(w2net.out),
    }
    path.write_text(json.dumps(bundle))
    return bundle


class TestProCombatIQL(unittest.TestCase):
    def test_hl_gauss_probs_and_expectile_loss(self) -> None:
        targets = torch.tensor([-1.0, -0.5, 0.0, 0.37, 1.0], dtype=torch.float32)
        probs = hl_gauss_probs(targets, v_min=-1.0, v_max=1.0, n_bins=51, sigma_ratio=0.75)
        self.assertEqual(tuple(probs.shape), (5, 51))
        torch.testing.assert_close(probs.sum(dim=-1), torch.ones(5), atol=1e-5, rtol=0.0)
        centers = hl_gauss_centers(v_min=-1.0, v_max=1.0, n_bins=51)
        exp_val = (probs * centers.unsqueeze(0)).sum(dim=-1)
        # Interior points recover exact target value closely under Gaussian smoothing.
        for idx in (1, 2, 3):
            self.assertLess(abs(float(exp_val[idx] - targets[idx])), 0.005)

        # Expectile tau=0.70 must sit strictly above the mean on a symmetric two-point distribution.
        y = torch.tensor([-0.5, 0.5], dtype=torch.float32)
        v = torch.nn.Parameter(torch.zeros(()))
        opt = torch.optim.Adam([v], lr=0.05)
        for _ in range(200):
            loss = expectile_loss(y - v, tau=0.70)
            opt.zero_grad()
            loss.backward()
            opt.step()
        # Closed-form expectile of {-0.5, +0.5} at tau=0.7 is (0.7 - 0.3) / (0.7 + 0.3) * 0.5 = +0.20.
        self.assertAlmostEqual(float(v.item()), 0.20, places=2)

    def test_q_critic_schema_validation_and_parity_scalar_and_distributional(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            base = _make_v27_bundle(Path(td) / "base.json")
            b_net, _, _ = load_bundle_into_net(base, dropout=0.0)
            b_net.eval()

            af = np.zeros(ACTOR_FEAT_DIM, dtype=np.float32)
            af[4] = 1.0
            af[37:41] = [1.0, 0.75, 0.20, 1.0]
            ek = [unit_idx(48), unit_idx(130), 0, 0, 0, 0, 0, 0]
            em = [1.0, 1.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0]
            ef = np.zeros((K_ENEMIES, ENEMY_FEAT_DIM), dtype=np.float32)
            ef[0, :5] = [0.25, 0.0, 0.25, 0.4, 1.0]
            ef[1, :5] = [0.40, 0.1, 0.41, 0.6, 1.0]
            fk = [unit_idx(74)] + [0] * (K_ALLIES - 1)
            fm = [1.0] + [0.0] * (K_ALLIES - 1)
            ff = np.zeros((K_ALLIES, ALLY_FEAT_DIM), dtype=np.float32)
            prev = [1, 5, 0]

            single = {
                "race_idx": torch.tensor([1], dtype=torch.int64),
                "actor_kind_idx": torch.tensor([unit_idx(74)], dtype=torch.int64),
                "prev_orders": torch.tensor([prev], dtype=torch.int64),
                "actor_feats": torch.from_numpy(af).unsqueeze(0),
                "enemy_kind_idx": torch.tensor([ek], dtype=torch.int64),
                "enemy_mask": torch.tensor([em], dtype=torch.float32),
                "enemy_feats": torch.from_numpy(ef).unsqueeze(0),
                "ally_kind_idx": torch.tensor([fk], dtype=torch.int64),
                "ally_mask": torch.tensor([fm], dtype=torch.float32),
                "ally_feats": torch.from_numpy(ff).unsqueeze(0),
            }
            h2, _ = extract_h2_backbone(b_net, single, torch.device("cpu"), batch_size=1)

            for n_bins, h_dim, l_steps, l_mid in (
                (1, 64, 1, 0),
                (51, 64, 1, 0),
                (1, 48, 3, 24),
                (51, 48, 3, 24),
            ):
                torch.manual_seed(11 + n_bins + l_steps)
                q_net = ExportQCriticNet(
                    hidden_dim=h_dim,
                    n_bins=n_bins,
                    v_min=-1.0,
                    v_max=1.0,
                    loop_steps=l_steps,
                    loop_mid_dim=l_mid,
                ).eval()
                bundle = copy.deepcopy(base)
                bundle["q_critic"] = q_net.export_dict()
                bundle["q_rerank"] = {
                    "beta": 3.0,
                    "beta_by_race": [3.0, 3.0, 5.0],
                    "min_pro_prob": 0.03,
                    "q_clip": 1.0,
                    "active_only": True,
                }
                validate_bundle(bundle)
                if l_mid > 0:
                    self.assertEqual(bundle["q_critic"]["loop_steps"], l_steps)
                    self.assertEqual(bundle["q_critic"]["loop_mid_dim"], l_mid)
                    self.assertIn("loop_ln", bundle["q_critic"]["heads"][0])
                else:
                    self.assertNotIn("loop_ln", bundle["q_critic"]["heads"][0])

                reloaded_q = load_q_critic_into_net(bundle).eval()
                with torch.no_grad():
                    q_pt, v_pt = reloaded_q(h2, single["race_idx"])
                ref = reference_q_forward(bundle, 1, unit_idx(74), prev, af, ek, em, ef, fk, fm, ff)
                assert ref is not None
                q_ref, v_ref = ref
                assert v_ref is not None
                self.assertEqual(len(q_ref), NUM_ACTIONS)
                self.assertLess(float(np.max(np.abs(np.asarray(q_ref) - q_pt[0].numpy()))), 1e-5)
                self.assertLess(abs(float(v_ref) - float(v_pt[0].item())), 1e-5)

            # Partial looped head (missing loop_fc2) must be rejected
            bad_loop = copy.deepcopy(base)
            bad_loop["q_critic"] = ExportQCriticNet(
                hidden_dim=48, n_bins=1, loop_steps=3, loop_mid_dim=24
            ).export_dict()
            del bad_loop["q_critic"]["heads"][0]["loop_fc2"]
            with self.assertRaises(ValueError):
                validate_bundle(bad_loop)

            # Optional per-race beta_by_race ([T, P, Z]) validation
            good_bbr = copy.deepcopy(base)
            good_bbr["q_rerank"] = {
                "beta": 3.0,
                "beta_by_race": [3.0, 3.0, 5.0],
                "min_pro_prob": 0.03,
                "q_clip": 1.0,
                "active_only": True,
            }
            validate_bundle(good_bbr)

            # Invalid q_rerank / beta_by_race must be rejected
            for bad_qr in (
                {"beta": -0.1, "min_pro_prob": 0.03, "q_clip": 1.0, "active_only": True},
                {"beta": 3.0, "beta_by_race": [3.0, 5.0], "min_pro_prob": 0.03, "q_clip": 1.0, "active_only": True},
                {"beta": 3.0, "beta_by_race": [3.0, -1.0, 5.0], "min_pro_prob": 0.03, "q_clip": 1.0, "active_only": True},
                {"beta": 3.0, "beta_by_race": [3.0, float("nan"), 5.0], "min_pro_prob": 0.03, "q_clip": 1.0, "active_only": True},
                {"beta": 3.0, "beta_by_race": [True, 3.0, 5.0], "min_pro_prob": 0.03, "q_clip": 1.0, "active_only": True},
            ):
                bad = copy.deepcopy(base)
                bad["q_rerank"] = bad_qr
                with self.assertRaises((ValueError, TypeError)):
                    validate_bundle(bad)

    def test_pure_physics_telescoping_transitions_and_leakage_guard(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            sp, rp, shas = _make_splits_and_reserved(tmp)

            # Duel 1: P1 Stalker (tag 101) stays healthy and kills P2 Marine (tag 201) -> positive return!
            # P1 Marine (tag 102) drops 1.0 -> 0.4 -> dies at tick 252 -> negative return, no double count!
            p1_rows = [
                _combat_row(tick=240, unit_tag=(1 << 32) | 101, unit_kind=74, race="P", hp_frac=1.0, x=20.0, y=20.0, chosen_action=3),
                _combat_row(tick=244, unit_tag=(1 << 32) | 101, unit_kind=74, race="P", hp_frac=1.0, x=20.0, y=20.0, chosen_action=3),
                _combat_row(tick=248, unit_tag=(1 << 32) | 101, unit_kind=74, race="P", hp_frac=1.0, x=20.0, y=20.0, chosen_action=0),
                _combat_row(tick=240, unit_tag=(1 << 32) | 102, unit_kind=48, race="T", hp_frac=1.0, x=80.0, y=80.0, chosen_action=1),
                _combat_row(tick=244, unit_tag=(1 << 32) | 102, unit_kind=48, race="T", hp_frac=0.4, x=80.0, y=80.0, chosen_action=1),
            ]
            p2_rows = [
                _combat_row(tick=240, unit_tag=(1 << 32) | 201, unit_kind=74, race="P", hp_frac=1.0, x=23.0, y=20.0, chosen_action=1),
                _combat_row(tick=244, unit_tag=(1 << 32) | 201, unit_kind=74, race="P", hp_frac=0.2, x=23.0, y=20.0, chosen_action=1),
            ]
            deaths = [
                {"tag": 201, "loop": 248, "owner": 2, "unit_id": 74, "x": 23.0, "y": 20.0, "value": 175.0},
                {"tag": 102, "loop": 250, "owner": 1, "unit_id": 48, "x": 80.0, "y": 80.0, "value": 50.0},
            ]
            _write_duel(
                tmp / "arm" / "d_ok",
                scenario_id="d_ok",
                origin_match_id=shas["train_a"],
                p1_rows=p1_rows,
                p2_rows=p2_rows,
                deaths=deaths,
            )

            trans, summary = build_live_transitions(
                [tmp / "arm"], splits_path=sp, reserved_path=rp
            )
            self.assertEqual(summary["leakage_audit"]["test_origins_used"], 0)
            self.assertEqual(summary["leakage_audit"]["reserved_origins_used"], 0)
            self.assertEqual(summary["rows_total"], 7)

            # Tag 101 occupies indices 0, 1, 2 (healthy winner near dying enemy 201)
            self.assertEqual(int(trans["next_idx"][0]), 1)
            self.assertEqual(float(trans["done"][0]), 0.0)
            self.assertEqual(float(trans["done"][2]), 1.0)
            self.assertGreater(float(trans["mc_return"][0]), 0.05)

            # Tag 102 occupies indices 3, 4 (takes 0.6 hp loss at 244, dies with 0.4 hp left at 250)
            # Under Lanchester death-completion (0.5*dhp + 0.5*died), dying from 0.4 hp hurts strictly
            # more than surviving a 0.6 hp hit, while conserving exact total unit loss.
            self.assertEqual(int(trans["next_idx"][3]), 4)
            self.assertEqual(float(trans["done"][4]), 1.0)
            self.assertLess(float(trans["reward"][3]), -0.15)
            self.assertLess(float(trans["reward"][4]), float(trans["reward"][3]))
            self.assertLess(float(trans["mc_return"][3]), -0.40)
            self.assertEqual(float(trans["n_step_done"][3]), 1.0)
            self.assertAlmostEqual(
                float(trans["n_step_return"][3]), float(trans["mc_return"][3]), places=4
            )

            # Leakage guard must refuse test/RESERVED origin
            _write_duel(
                tmp / "bad_arm" / "d_bad",
                scenario_id="d_bad",
                origin_match_id=shas["test_2026"],
                p1_rows=p1_rows[:1],
                p2_rows=[],
                deaths=[],
            )
            with self.assertRaises(ValueError):
                build_live_transitions([tmp / "bad_arm"], splits_path=sp, reserved_path=rp)

    def test_end_to_end_iql_pipeline_exports_qrerank_and_awr(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            sp, rp, shas = _make_splits_and_reserved(tmp)
            offline_dir = tmp / "offline"
            _write_synthetic_offline_npz(offline_dir, shas)
            # Add tick field + synthetic pro_returns cache for 50/50 offline pro coverage
            tr_npz = dict(np.load(offline_dir / "train_combat.npz", allow_pickle=False))
            n_tr = len(tr_npz["action_label"])
            tr_npz["tick"] = np.arange(n_tr, dtype=np.int32) * 4
            np.savez_compressed(offline_dir / "train_combat.npz", **tr_npz)

            pro_ret_p = tmp / "train_combat_returns.npz"
            np.savez_compressed(
                pro_ret_p,
                pro_return=np.linspace(-0.5, 0.5, n_tr, dtype=np.float32),
                pro_valid=np.ones(n_tr, dtype=np.float32),
                game_shas=tr_npz["game_shas"],
            )
            pro_ret_p.with_suffix(".summary.json").write_text(json.dumps({"rows_valid": n_tr}))

            base_path = tmp / "v27c.json"
            base_bundle = _make_v27_bundle(base_path)

            # Build synthetic multi-step train rollouts across all 3 races
            p1_rows = []
            p2_rows = []
            for u_i in range(6):
                race = ["T", "P", "Z"][u_i % 3]
                uk = [48, 74, 110][u_i % 3]
                for step in range(4):
                    p1_rows.append(
                        _combat_row(
                            tick=220 + 4 * step,
                            unit_tag=(1 << 32) | (1000 + u_i),
                            unit_kind=uk,
                            race=race,
                            hp_frac=max(0.15, 0.95 - 0.25 * step) if u_i % 2 == 0 else 0.95,
                            chosen_action=6 if step >= 2 and u_i % 2 == 0 else 1,
                            x=20.0 + u_i,
                            y=20.0,
                        )
                    )
                    p2_rows.append(
                        _combat_row(
                            tick=220 + 4 * step,
                            unit_tag=(1 << 32) | (2000 + u_i),
                            unit_kind=uk,
                            race=race,
                            hp_frac=max(0.10, 0.90 - 0.25 * step),
                            chosen_action=2,
                            x=23.0 + u_i,
                            y=20.0,
                        )
                    )
            _write_duel(
                tmp / "rollouts" / "arm1" / "tr_1",
                scenario_id="tr_1",
                origin_match_id=shas["train_a"],
                p1_rows=p1_rows,
                p2_rows=p2_rows,
                deaths=[
                    {"tag": 2001, "loop": 236, "owner": 2, "unit_id": 74, "x": 24.0, "y": 20.0, "value": 175.0}
                ],
            )

            cfg = IQLConfig(
                critic_epochs=4,
                critic_batch_size=16,
                distill_epochs=6,
                distill_batch_size=16,
                awr_epochs=2,
                awr_batch_size=16,
                awr_offline_batch_size=32,
                awr_max_val_jsd=0.25,
                awr_max_val_ll_drift_pct=25.0,
            )
            qr_dir = tmp / "v28a_qrerank"
            awr_dir = tmp / "v28a_awr"
            res = run_iql_pipeline(
                [tmp / "rollouts" / "arm1"],
                qr_dir,
                awr_out_dir=awr_dir,
                init_weights_path=base_path,
                kl_anchor_path=base_path,
                offline_data_dir=offline_dir,
                splits_path=sp,
                reserved_path=rp,
                pro_returns_cache_path=pro_ret_p,
                config=cfg,
                device_str="cpu",
            )

            # 1. Verify v2.8a-qrerank preserves actor bit-for-bit + attaches valid #309 q_critic/q_rerank
            b_qr = load_bundle(qr_dir / "pro_combat_v2.json")
            validate_bundle(b_qr)
            self.assertEqual(b_qr["weights"], base_bundle["weights"])
            self.assertEqual(b_qr["worker_policy_v2"], base_bundle["worker_policy_v2"])
            self.assertEqual(b_qr["q_critic"]["n_bins"], 1)
            self.assertEqual(b_qr["q_critic"]["hidden_dim"], 64)
            self.assertEqual(b_qr["q_rerank"]["beta"], 0.5)
            self.assertTrue(b_qr["q_rerank"]["active_only"])
            self.assertLess(res["qrerank"]["golden_parity_max_abs_diff"], 1e-4)

            g_qr = json.loads((qr_dir / "golden_vectors.json").read_text())
            self.assertGreater(len(g_qr["combat_cases"]), 0)
            c0 = g_qr["combat_cases"][0]
            self.assertIn("q_values", c0["expected_raw"])
            self.assertIn("v_value", c0["expected_raw"])
            self.assertIn("q_values", c0["expected_calibrated"])
            self.assertEqual(len(c0["expected_raw"]["q_values"]), NUM_ACTIONS)
            # Re-verify golden parity via pure NumPy reference_forward & reference_q_forward
            rf = reference_forward(
                b_qr,
                c0["race_idx"],
                c0["actor_kind_idx"],
                c0["prev_orders"],
                c0["actor_feats"],
                c0["enemy_kind_idx"],
                c0["enemy_mask"],
                c0["enemy_feats"],
                c0["ally_kind_idx"],
                c0["ally_mask"],
                c0["ally_feats"],
            )
            self.assertLess(
                float(np.max(np.abs(np.asarray(rf["action_logits"]) - np.asarray(c0["expected_raw"]["action_logits"])))),
                1e-4,
            )
            rq = reference_q_forward(
                b_qr,
                c0["race_idx"],
                c0["actor_kind_idx"],
                c0["prev_orders"],
                c0["actor_feats"],
                c0["enemy_kind_idx"],
                c0["enemy_mask"],
                c0["enemy_feats"],
                c0["ally_kind_idx"],
                c0["ally_mask"],
                c0["ally_feats"],
            )
            assert rq is not None
            self.assertLess(
                float(np.max(np.abs(np.asarray(rq[0]) - np.asarray(c0["expected_raw"]["q_values"])))),
                1e-4,
            )

            # 2. Verify v2.8a-awr preserves unit_emb & worker_policy_v2 bit-for-bit + valid golden parity
            b_awr = load_bundle(awr_dir / "pro_combat_v2.json")
            validate_bundle(b_awr)
            self.assertEqual(b_awr["weights"]["unit_emb"], base_bundle["weights"]["unit_emb"])
            self.assertEqual(b_awr["worker_policy_v2"], base_bundle["worker_policy_v2"])
            self.assertEqual(b_awr["worker_policy"], base_bundle["worker_policy"])
            self.assertLess(res["awr"]["golden_parity_max_abs_diff"], 1e-4)
            g_awr = json.loads((awr_dir / "golden_vectors.json").read_text())
            self.assertIn("q_values", g_awr["combat_cases"][-1]["expected_raw"])

    def test_merge_transitions_caches_padding_disjoint_ids_and_leakage_guard(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)

            def _make_cache(name: str, n_duels: int, rows_per: int, af_d: int, ef_d: int, *, bad_hsc: bool = False) -> Path:
                n = n_duels * rows_per
                duel_id = np.repeat(np.arange(n_duels, dtype=np.int64), rows_per)
                nxt = np.arange(n, dtype=np.int64)
                for d_i in range(n_duels):
                    base = d_i * rows_per
                    for j in range(rows_per - 1):
                        nxt[base + j] = base + j + 1
                af = np.zeros((n, af_d), dtype=np.float32)
                af[:, 37] = 1.0
                af[:, 38] = 0.8
                af[:, 40] = 1.0
                if af_d >= 50:
                    af[:rows_per, 42] = 1.0
                ef = np.zeros((n, K_ENEMIES, ef_d), dtype=np.float32)
                if ef_d >= 18:
                    ef[:rows_per, 0, 16] = 0.5
                t = {
                    "race_idx": torch.tensor([i % 3 for i in range(n)], dtype=torch.int64),
                    "actor_kind_idx": torch.zeros(n, dtype=torch.int64),
                    "prev_orders": torch.zeros((n, 3), dtype=torch.int64),
                    "actor_feats": torch.from_numpy(af),
                    "enemy_kind_idx": torch.zeros((n, K_ENEMIES), dtype=torch.int64),
                    "enemy_mask": torch.ones((n, K_ENEMIES), dtype=torch.float32),
                    "enemy_feats": torch.from_numpy(ef),
                    "ally_kind_idx": torch.zeros((n, K_ALLIES), dtype=torch.int64),
                    "ally_mask": torch.zeros((n, K_ALLIES), dtype=torch.float32),
                    "ally_feats": torch.zeros((n, K_ALLIES, ALLY_FEAT_DIM), dtype=torch.float32),
                    "action_label": torch.ones(n, dtype=torch.int64),
                    "move_target": torch.zeros((n, 3), dtype=torch.float32),
                    "move_mask": torch.zeros(n, dtype=torch.float32),
                    "target_slot": torch.full((n,), -1, dtype=torch.int64),
                    "ability_label": torch.full((n,), -1, dtype=torch.int64),
                    "awr_eligible": torch.ones(n, dtype=torch.float32),
                    "duel_id": torch.from_numpy(duel_id),
                    "reward": torch.zeros(n, dtype=torch.float32),
                    "next_idx": torch.from_numpy(nxt),
                    "done": torch.zeros(n, dtype=torch.float32),
                    "gamma_step": torch.full((n,), 0.96, dtype=torch.float32),
                    "n_step_return": torch.zeros(n, dtype=torch.float32),
                    "n_step_next_idx": torch.from_numpy(nxt),
                    "n_step_done": torch.zeros(n, dtype=torch.float32),
                    "n_step_gamma": torch.full((n,), 0.96, dtype=torch.float32),
                    "mc_return": torch.zeros(n, dtype=torch.float32),
                }
                s = {
                    "leakage_audit": {
                        "duels_loaded": n_duels,
                        "arms": [name],
                        "validation_origins_used": 0,
                        "test_origins_used": 0,
                        "reserved_origins_used": 0,
                        "hsc28_origins_used": 1 if bad_hsc else 0,
                    }
                }
                p = tmp / f"{name}.npz"
                save_transitions_cache(p, t, s)
                return p

            p_prim = _make_cache("prim50", n_duels=3, rows_per=4, af_d=50, ef_d=18)
            p_ext = _make_cache("ext42", n_duels=5, rows_per=4, af_d=42, ef_d=16)
            p_bad = _make_cache("bad_hsc", n_duels=2, rows_per=4, af_d=50, ef_d=18, bad_hsc=True)

            merged, msum = merge_transitions_caches(p_prim, [p_ext], extra_max_rows=8, seed=7)
            self.assertEqual(tuple(merged["actor_feats"].shape), (20, 50))
            self.assertEqual(tuple(merged["enemy_feats"].shape), (20, K_ENEMIES, 18))
            # Extra rows must have exact zero hazard & v3 coord padding
            self.assertEqual(float(merged["actor_feats"][12:, 42:50].abs().max()), 0.0)
            self.assertEqual(float(merged["enemy_feats"][12:, :, 16:18].abs().max()), 0.0)
            # Every next_idx must stay within its own duel_id (never crossing caches or duels!)
            dids = merged["duel_id"].numpy()
            nxts = merged["next_idx"].numpy()
            for i in range(len(dids)):
                self.assertEqual(int(dids[i]), int(dids[nxts[i]]))
            self.assertEqual(msum["leakage_audit"]["duels_loaded"], 5)
            self.assertEqual(msum["leakage_audit"]["hsc28_origins_used"], 0)
            # Per-cache cap list support (e.g. [0, 8])
            merged2, _ = merge_transitions_caches(p_prim, [p_ext, p_ext], extra_max_rows=[0, 8], seed=13)
            self.assertEqual(tuple(merged2["actor_feats"].shape), (40, 50))
            with self.assertRaises(ValueError):
                merge_transitions_caches(p_prim, [p_ext], extra_max_rows=[0, 8])
            # Leakage guard rejects HSC28-tainted cache
            with self.assertRaises(ValueError):
                merge_transitions_caches(p_prim, [p_bad])

    def test_live_summary_18d_and_stratified_q_probes_and_beta_sweep(self) -> None:
        n = 60
        race_sorted = torch.tensor([0] * 20 + [1] * 20 + [2] * 20, dtype=torch.int64)
        af50 = torch.zeros((n, 50), dtype=torch.float32)
        af50[:, 37] = 1.0
        af50[:, 38] = 0.7
        af50[:, 40] = torch.tensor([1.0 if i % 2 == 0 else 0.0 for i in range(n)])
        af50[:, 42] = 0.5
        data = {
            "race_idx": race_sorted,
            "actor_kind_idx": torch.zeros(n, dtype=torch.int64),
            "prev_orders": torch.zeros((n, 3), dtype=torch.int64),
            "actor_feats": af50,
            "enemy_kind_idx": torch.zeros((n, K_ENEMIES), dtype=torch.int64),
            "enemy_mask": torch.ones((n, K_ENEMIES), dtype=torch.float32),
            "enemy_feats": torch.zeros((n, K_ENEMIES, ENEMY_FEAT_DIM), dtype=torch.float32),
            "ally_kind_idx": torch.zeros((n, K_ALLIES), dtype=torch.int64),
            "ally_mask": torch.zeros((n, K_ALLIES), dtype=torch.float32),
            "ally_feats": torch.zeros((n, K_ALLIES, ALLY_FEAT_DIM), dtype=torch.float32),
        }
        s18 = extract_live_summary_features(data)
        self.assertEqual(tuple(s18.shape), (n, 18))
        self.assertAlmostEqual(float(s18[0, 10].item()), 0.5, places=5)
        data42 = dict(data)
        data42["actor_feats"] = af50[:, :ACTOR_FEAT_DIM]
        s10 = extract_live_summary_features(data42)
        self.assertEqual(tuple(s10.shape), (n, 10))

        # Stratified Q-critic probe must cover all 3 races even when max_rows < n on race-sorted input!
        torch.manual_seed(9)
        net = ProCombatV2Net(dropout=0.0).eval()
        qn = ExportQCriticNet(hidden_dim=32, n_bins=1).eval()
        qp = probe_q_critic_behavior(net, qn, data42, torch.device("cpu"), max_rows=36)
        self.assertIn("q_kite_minus_atk_cd_delta", qp)
        self.assertEqual(set(qp["by_race"].keys()), {"T", "P", "Z"})

        h2, al = extract_h2_backbone(net, data42, torch.device("cpu"), return_action_logits=True)
        assert al is not None
        bsw = audit_q_rerank_beta_sweep(
            al, qn, h2, race_sorted, torch.device("cpu"), weapon_ready=af50[:, 40], betas=(2.0, 3.0)
        )
        self.assertEqual(set(bsw.keys()), {"T", "P", "Z"})
        for rn in ("T", "P", "Z"):
            entry = bsw[rn]["beta_2.0"]
            for k in ("flip_pct", "retreat_delta_pp", "attack_delta_pp", "dt_delta_pp", "fwd_delta_pp", "cast_delta_pp", "rdy_to_mv_delta_pp"):
                self.assertIn(k, entry)


if __name__ == "__main__":
    unittest.main()
