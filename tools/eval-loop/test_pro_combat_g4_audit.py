"""Unit tests for G1-G4 v3 offline gating and Rust-exact ProCombat v4 audit."""

from __future__ import annotations

import copy
import sys
import unittest
from pathlib import Path

import numpy as np

HERE = Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

import pro_combat_g4_audit as g4
import pro_combat_schema as pcs


def _make_passing_eval() -> dict:
    casters = {}
    for cname, _uids, _ru0, slot_abs, primary, extras in g4.CASTER_SPECS_G4_V2:
        rates = {primary: 0.45}
        for ex in extras:
            rates[ex] = 0.20
        r_ent = {
            "primary_ability": primary,
            "primary_fire_rate": 0.45,
            "ability_fire_rates": dict(rates),
            "any_cast_rate": 0.55,
        }
        m_ent = copy.deepcopy(r_ent)
        if cname == "HT_Storm":
            r_ent["fb_win_pct"] = 3.5
            r_ent["fb_steal_cond_pct"] = 4.0
            m_ent["fb_win_pct"] = 2.1
            m_ent["fb_steal_cond_pct"] = 1.9
        elif cname == "Viper_Abduct":
            r_ent["bc_win_pct"] = 32.0
            r_ent["bc_steal_cond_pct"] = 28.0
            m_ent["bc_win_pct"] = 26.0
            m_ent["bc_steal_cond_pct"] = 17.0
        entry = {"rows": 1000, "primary_ability": primary, "ratio": r_ent, "margin": m_ent}
        if 11 in slot_abs:
            entry["mean_p_self"] = 0.42
        casters[cname] = entry

    p14 = [0.49, 0.03, 0.16, 0.06, 0.08, 0.03, 0.08, 0.01, 0.01, 0.002, 0.003, 0.015, 0.02, 0.01]
    p10 = [0.10] * 10
    pick10_base = {
        "AttackPointNear": 0.08,
        "AttackPointAdvance": 0.34,
        "DirectTarget": 0.12,
        "MoveForward": 0.16,
        "MoveBackShort": 0.08,
        "MoveBackRetreat": 0.16,
        "MoveLeft": 0.02,
        "MoveRight": 0.02,
        "HoldPosition": 0.01,
        "Stop": 0.01,
    }
    by_race_pick10 = {r: dict(pick10_base) for r in pcs.RACES}
    by_race_p14 = {r: list(p14) for r in pcs.RACES}
    by_race_argmax14 = {r: list(p14) for r in pcs.RACES}
    kiting = {
        "rows": 10000,
        "mean_p14": list(p14),
        "by_race_p14": by_race_p14,
        "by_race_argmax14": by_race_argmax14,
        "pre_q": {
            "kite_wnd_pct": 40.5,
            "kite_cd_pct": 19.8,
            "apa_pct": 37.5,
            "mean_prob10": p10,
            "by_race_pick10": copy.deepcopy(by_race_pick10),
        },
        "post_q_rust": {
            "kite_wnd_pct": 40.8,
            "kite_cd_pct": 20.1,
            "apa_pct": 37.5,
            "mean_prob10": p10,
            "by_race_pick10": copy.deepcopy(by_race_pick10),
        },
    }
    worker_v2 = {
        "pro_val": {
            "per_class": {
                "ContinueMine": {"weight": 17848.0, "recall": 0.9635},
                "MineralStackDrill": {"weight": 121.5, "recall": 0.5267},
                "FleeAway": {"weight": 9000.0, "recall": 0.75},
                "MineralWalkEscape": {"weight": 2400.0, "recall": 0.47},
            }
        },
        "extra_wvw_val": {
            "per_class": {
                "ContinueMine": {"weight": 66.0, "recall": 0.803},
                "MineralStackDrill": {"weight": 33.0, "recall": 0.4242},
                "FleeAway": {"weight": 747.0, "recall": 0.1419},
                "MineralWalkEscape": {"weight": 3689.0, "recall": 0.3649},
            }
        },
    }
    return {
        "fixedpt_eps": 0.14,
        "live_weight_norms": {
            "fc0_actor_live_l2": 1.21,
            "enemy_fc1_live_l2": 0.62,
            "ally_fc1_live_l2": 0.215,
        },
        "q_rerank": {
            "beta": 3.0,
            "beta_by_race": [3.0, 3.0, 3.8],
            "min_pro_prob": 0.03,
            "q_clip": 1.0,
            "active_only": True,
        },
        "spell_thresholds": dict(pcs.DEFAULT_SPELL_THRESHOLDS),
        "casters": casters,
        "kiting_live_all": kiting,
        "worker_v2": worker_v2,
    }


class TestProCombatG4Audit(unittest.TestCase):
    def test_ht_and_viper_ratio_vs_margin_cross_slot_tiebreak(self) -> None:
        # HighTemplar: p_point=0.24 (PsiStorm tau=0.16 -> ratio 1.50, margin 0.08)
        #              p_unit=0.04  (Feedback tau=0.025 -> ratio 1.60, margin 0.015)
        # Under legacy ratio, Feedback steals PsiStorm; under W17 margin, PsiStorm wins.
        p13_ht = np.array([0.072] * 10 + [0.0, 0.24, 0.04], dtype=np.float32)
        logits_ht = np.zeros((1, 14), dtype=np.float32)
        logits_ht[0, 1:11] = np.log(p13_ht[:10])
        logits_ht[0, 11] = -1e9
        logits_ht[0, 12] = np.log(0.24)
        logits_ht[0, 13] = np.log(0.04)

        # Viper: p_unit=0.18 (Abduct tau=0.12 -> ratio 1.50, margin 0.06)
        #        p_point=0.04 (BlindingCloud tau=0.025 -> ratio 1.60, margin 0.015)
        p13_vp = np.array([0.078] * 10 + [0.0, 0.04, 0.18], dtype=np.float32)
        logits_vp = np.zeros((1, 14), dtype=np.float32)
        logits_vp[0, 1:11] = np.log(p13_vp[:10])
        logits_vp[0, 11] = -1e9
        logits_vp[0, 12] = np.log(0.04)
        logits_vp[0, 13] = np.log(0.18)

        cal_logits = np.vstack([logits_ht, logits_vp])
        ab_logits = np.zeros((2, pcs.NUM_ABILITIES), dtype=np.float32)
        ab_logits[1, 25] = 2.0  # Viper prefers Abduct over ParasiticBomb in slot 13
        ab_logits[1, 27] = -1.0
        uids = np.array([75, 499], dtype=np.int32)
        af = np.zeros((2, 50), dtype=np.float32)

        res = g4.evaluate_caster_triggers_np(
            cal_logits, ab_logits, uids, af, dict(pcs.DEFAULT_SPELL_THRESHOLDS)
        )
        ht = res["HT_Storm"]
        self.assertEqual(ht["ratio"]["primary_fire_rate"], 0.0)
        self.assertEqual(ht["ratio"]["fb_win_pct"], 100.0)
        self.assertEqual(ht["ratio"]["fb_steal_cond_pct"], 100.0)
        self.assertEqual(ht["margin"]["primary_fire_rate"], 1.0)
        self.assertEqual(ht["margin"]["fb_win_pct"], 0.0)
        self.assertEqual(ht["margin"]["fb_steal_cond_pct"], 0.0)

        vp = res["Viper_Abduct"]
        self.assertEqual(vp["ratio"]["primary_fire_rate"], 0.0)
        self.assertEqual(vp["ratio"]["bc_steal_cond_pct"], 100.0)
        self.assertEqual(vp["margin"]["primary_fire_rate"], 1.0)
        self.assertEqual(vp["margin"]["bc_steal_cond_pct"], 0.0)

    def test_apply_q_rerank_protoss_beta_clamp_and_support_gate(self) -> None:
        cal = np.zeros((3, 14), dtype=np.float32)
        cal[:, 1] = 2.0  # high prob action
        cal[:, 5] = 1.5  # supported action (>= 0.03)
        cal[:, 9] = -5.0  # unsupported action (< 0.03)
        q_vals = np.zeros((3, 14), dtype=np.float32)
        q_vals[:, 5] = 0.5
        q_vals[:, 9] = 1.0
        v_vals = np.zeros(3, dtype=np.float32)
        race = np.array([0, 1, 2], dtype=np.int64)
        qr = {"beta": 3.0, "beta_by_race": [3.0, 3.0, 3.8], "min_pro_prob": 0.03, "q_clip": 1.0, "active_only": True}

        out_rust = g4.apply_q_rerank_np(cal, q_vals, v_vals, race, qr, schema=4, clamp_protoss_beta=True)
        # Slot 5 (index 4 in active-10): T gets +3.0*0.5=1.5, P gets +1.25*0.5=0.625, Z gets +3.8*0.5=1.9
        self.assertAlmostEqual(float(out_rust[0, 4] - cal[0, 5]), 1.5, places=5)
        self.assertAlmostEqual(float(out_rust[1, 4] - cal[1, 5]), 0.625, places=5)
        self.assertAlmostEqual(float(out_rust[2, 4] - cal[2, 5]), 1.9, places=5)
        # Unsupported slot 9 (index 8 in active-10) must receive zero bonus
        self.assertAlmostEqual(float(out_rust[0, 8] - cal[0, 9]), 0.0, places=5)

    def test_score_g1_g4_v2_passes_self_and_catches_each_regression(self) -> None:
        ref = _make_passing_eval()
        self_res = g4.score_g1_g4_v2(ref, ref)
        self.assertTrue(self_res["all_passed"], self_res["failures"])
        self.assertTrue(self_res["g4_v2_passed"])

        # 1. HT feedback steal regression
        c_ht = copy.deepcopy(ref)
        c_ht["casters"]["HT_Storm"]["ratio"]["fb_win_pct"] = 6.1
        r_ht = g4.score_g1_g4_v2(c_ht, ref)
        self.assertFalse(r_ht["gates"]["G4v2_A_ht_fb_steal"])
        self.assertFalse(r_ht["g4_v2_passed"])

        # 2. Viper blinding cloud steal regression
        c_vp = copy.deepcopy(ref)
        c_vp["casters"]["Viper_Abduct"]["ratio"]["bc_steal_cond_pct"] = 47.4
        r_vp = g4.score_g1_g4_v2(c_vp, ref)
        self.assertFalse(r_vp["gates"]["G4v2_A_viper_bc_steal"])

        # 3. Lurker502 drop and Lurker503 spam regression
        c_lurk = copy.deepcopy(ref)
        c_lurk["casters"]["Lurker502_Burrow"]["mean_p_self"] = 0.29
        c_lurk["casters"]["Lurker503_Unburrow"]["ratio"]["primary_fire_rate"] = 0.65
        r_lurk = g4.score_g1_g4_v2(c_lurk, ref)
        self.assertFalse(r_lurk["gates"]["G4v2_A_lurker502_burrow"])
        self.assertFalse(r_lurk["gates"]["G4v2_A_lurker503_unburrow"])

        # 4. Kiting under-retreat + APA drift regression
        c_kite = copy.deepcopy(ref)
        c_kite["kiting_live_all"]["post_q_rust"]["kite_wnd_pct"] = 37.1
        c_kite["kiting_live_all"]["post_q_rust"]["kite_cd_pct"] = 17.2
        c_kite["kiting_live_all"]["post_q_rust"]["apa_pct"] = 40.6
        r_kite = g4.score_g1_g4_v2(c_kite, ref)
        self.assertFalse(r_kite["gates"]["G4v2_B_kite_wnd_ge_398"])
        self.assertFalse(r_kite["gates"]["G4v2_B_kite_cd_ge_195"])
        self.assertFalse(r_kite["gates"]["G4v2_B_apa_within_2pp"])

        # 5. Companion worker_policy_v2 FleeAway collapse
        c_wrk = copy.deepcopy(ref)
        c_wrk["worker_v2"]["extra_wvw_val"]["per_class"]["FleeAway"]["recall"] = 0.021
        r_wrk = g4.score_g1_g4_v2(c_wrk, ref)
        self.assertFalse(r_wrk["gates"]["G4v2_C_worker_v2_recall"])

        # 6. Live weight norm blow-up (G2)
        c_norm = copy.deepcopy(ref)
        c_norm["live_weight_norms"]["fc0_actor_live_l2"] = 1.88
        r_norm = g4.score_g1_g4_v2(c_norm, ref)
        self.assertFalse(r_norm["gates"]["G2_live_norms_in_090_115"])

    def test_clamp_live_columns_and_duel_slice_and_path_sanitize(self) -> None:
        import torch
        from pro_combat_iql import (
            _sanitize_paths_for_json,
            _slice_transitions_by_duels,
            clamp_live_columns_v3,
            live_column_norms_v3,
        )
        from train_pro_combat_v3 import ProCombatV3Net

        net = ProCombatV3Net(dropout=0.0, actor_feat_dim=50, enemy_feat_dim=18)
        ref_norms = {"fc0_actor_live_l2": 1.0, "enemy_fc1_live_l2": 0.5, "ally_fc1_live_l2": 0.2}
        # Inflate live weights well above cap, then clamp to 1.08x
        with torch.no_grad():
            net.fc0.weight.fill_(1.0)
            net.enemy_fc1.weight.fill_(1.0)
            net.ally_fc1.weight.fill_(1.0)
        clamp_live_columns_v3(net, ref_norms, max_ratio=1.08)
        clamped = live_column_norms_v3(net)
        self.assertAlmostEqual(clamped["fc0_actor_live_l2"], 1.08, places=4)
        self.assertAlmostEqual(clamped["enemy_fc1_live_l2"], 0.54, places=4)
        self.assertAlmostEqual(clamped["ally_fc1_live_l2"], 0.216, places=4)

        # Verify whole-duel slicing remaps next_idx cleanly
        trans = {
            "duel_id": torch.tensor([10, 10, 20, 20, 30, 30], dtype=torch.int64),
            "action_label": torch.tensor([1, 2, 3, 4, 5, 6], dtype=torch.int64),
            "next_idx": torch.tensor([1, 1, 3, 3, 5, 5], dtype=torch.int64),
            "n_step_next_idx": torch.tensor([1, 1, 3, 3, 5, 5], dtype=torch.int64),
        }
        sliced = _slice_transitions_by_duels(trans, [10, 30])
        self.assertEqual(sliced["action_label"].tolist(), [1, 2, 5, 6])
        self.assertEqual(sliced["next_idx"].tolist(), [1, 1, 3, 3])
        self.assertEqual(sliced["n_step_next_idx"].tolist(), [1, 1, 3, 3])

        # Verify /home/ path sanitization
        san = _sanitize_paths_for_json({"a": "/home/user/foo/bar.json", "b": ["ok", "/home/x/y.npz"]})
        self.assertEqual(san["a"], "<runtime>/bar.json")
        self.assertEqual(san["b"], ["ok", "<runtime>/y.npz"])

    def test_calibrate_spell_thresholds_vs_ref_matches_train_quantile(self) -> None:
        rng = np.random.default_rng(7)
        n = 400
        uids = np.full(n, 75, dtype=np.int32)  # HighTemplar
        af = np.zeros((n, 50), dtype=np.float32)
        # Reference has low Feedback prob (~0.015), candidate is sharper (~0.06)
        cal_ref = np.zeros((n, 14), dtype=np.float32)
        cal_cand = np.zeros((n, 14), dtype=np.float32)
        cal_ref[:, 12] = rng.normal(0.0, 0.5, size=n)
        cal_ref[:, 13] = rng.normal(-2.2, 0.4, size=n)
        cal_cand[:, 12] = cal_ref[:, 12]
        cal_cand[:, 13] = rng.normal(-1.0, 0.4, size=n)
        thr_ref = dict(pcs.DEFAULT_SPELL_THRESHOLDS)
        new_thr, changes = g4.calibrate_spell_thresholds_vs_ref(
            cal_cand, cal_ref, uids, af, thr_ref
        )
        self.assertIn("HT:Feedback", changes)
        self.assertGreater(new_thr["140"], thr_ref["140"])

    def test_calibrate_spell_thresholds_caps_upward_primary_spells(self) -> None:
        rng = np.random.default_rng(11)
        n = 400
        uids = np.full(n, 74, dtype=np.int32)  # Stalker (Blink, api=3687)
        af = np.zeros((n, 50), dtype=np.float32)
        af[:, 34] = 1.0  # Blink researched
        cal_ref = np.zeros((n, 14), dtype=np.float32)
        cal_cand = np.zeros((n, 14), dtype=np.float32)
        cal_ref[:, 12] = rng.normal(0.5, 0.4, size=n)
        cal_cand[:, 12] = rng.normal(1.8, 0.4, size=n)  # much sharper -> raw quantile >> 1.05x
        thr_ref = dict(pcs.DEFAULT_SPELL_THRESHOLDS)
        new_thr, changes = g4.calibrate_spell_thresholds_vs_ref(
            cal_cand, cal_ref, uids, af, thr_ref
        )
        self.assertIn("Stalker_Blink:Blink", changes)
        self.assertLessEqual(new_thr["3687"], round(thr_ref["3687"] * 1.05, 4) + 1e-6)

    def test_evaluate_kiting_np_emits_per_race_pick10_and_argmax14(self) -> None:
        n = 60
        race_idx = np.array([0] * 20 + [1] * 20 + [2] * 20, dtype=np.int64)
        af = np.zeros((n, 50), dtype=np.float32)
        af[:, 37] = 1.0
        cal = np.full((n, 14), -2.0, dtype=np.float32)
        cal[:20, 2] = 3.0  # Terran picks AttackPointAdvance
        cal[20:40, 6] = 3.0  # Protoss picks MoveBackRetreat
        cal[40:, 0] = 3.0  # Zerg argmax14 is NoOp, active-10 picks MoveForward
        cal[40:, 4] = 1.0
        res = g4.evaluate_kiting_np(cal, race_idx, af)
        self.assertEqual(set(res["by_race_argmax14"].keys()), {"T", "P", "Z"})
        self.assertAlmostEqual(res["by_race_argmax14"]["T"][2], 1.0, places=5)
        self.assertAlmostEqual(res["by_race_argmax14"]["P"][6], 1.0, places=5)
        self.assertAlmostEqual(res["by_race_argmax14"]["Z"][0], 1.0, places=5)
        pre_rp = res["pre_q"]["by_race_pick10"]
        self.assertAlmostEqual(pre_rp["T"]["AttackPointAdvance"], 1.0, places=5)
        self.assertAlmostEqual(pre_rp["P"]["MoveBackRetreat"], 1.0, places=5)
        self.assertAlmostEqual(pre_rp["Z"]["MoveForward"], 1.0, places=5)
        self.assertEqual(res["pre_q"]["by_race_back_to_push"]["T"], 0.0)
        self.assertGreater(res["pre_q"]["by_race_back_to_push"]["P"], 100.0)

    def test_score_g4_v3_catches_all_v44_regressions(self) -> None:
        ref = _make_passing_eval()
        self_res = g4.score_g1_g4_v3(ref, ref)
        self.assertTrue(self_res["all_passed"], self_res["failures"])
        self.assertTrue(self_res["g4_v3_passed"])

        # 1. Pillar B-v3: loosened fixedpt_eps (0.14 -> 0.19)
        c_eps = copy.deepcopy(ref)
        c_eps["fixedpt_eps"] = 0.19
        r_eps = g4.score_g1_g4_v3(c_eps, ref)
        self.assertFalse(r_eps["gates"]["G4v3_B_fixedpt_eps"])
        self.assertFalse(r_eps["g4_v3_passed"])

        # 2. Pillar B-v3: Terran KeepCurrent inflation (+1.75 pp) and Zerg drop (-1.89 pp)
        c_kc = copy.deepcopy(ref)
        c_kc["kiting_live_all"]["by_race_p14"]["T"][0] += 0.0175
        c_kc["kiting_live_all"]["by_race_p14"]["Z"][0] -= 0.0189
        r_kc = g4.score_g1_g4_v3(c_kc, ref)
        self.assertFalse(r_kc["gates"]["G4v3_B_race_keep_current_delta"])
        self.assertFalse(r_kc["g4_v3_passed"])

        # 3. Pillar B-v3: per-race greedy pick10 APA surge + MoveBackRetreat drop + back/push drop
        c_rp = copy.deepcopy(ref)
        c_rp["kiting_live_all"]["post_q_rust"]["by_race_pick10"]["T"]["AttackPointAdvance"] += 0.015
        c_rp["kiting_live_all"]["post_q_rust"]["by_race_pick10"]["T"]["MoveBackRetreat"] -= 0.010
        r_rp = g4.score_g1_g4_v3(c_rp, ref)
        self.assertFalse(r_rp["gates"]["G4v3_B_race_apa_delta"])
        self.assertFalse(r_rp["gates"]["G4v3_B_race_retreat_delta"])
        self.assertFalse(r_rp["gates"]["G4v3_B_race_back_to_push"])

        # 4. Pillar B-v3: per-race greedy argmax14 JSD drift
        c_a14 = copy.deepcopy(ref)
        c_a14["kiting_live_all"]["by_race_argmax14"]["P"][0] += 0.12
        c_a14["kiting_live_all"]["by_race_argmax14"]["P"][6] = max(
            0.0, c_a14["kiting_live_all"]["by_race_argmax14"]["P"][6] - 0.12
        )
        r_a14 = g4.score_g1_g4_v3(c_a14, ref)
        self.assertFalse(r_a14["gates"]["G4v3_B_race_argmax14_jsd"])

        # 5. Pillar A-v3: Zerg CastUnit slot drop (0.66x) and total cast mass drop
        c_cm = copy.deepcopy(ref)
        c_cm["kiting_live_all"]["by_race_p14"]["Z"][13] *= 0.66
        r_cm = g4.score_g1_g4_v3(c_cm, ref)
        self.assertFalse(r_cm["gates"]["G4v3_A_race_cast_mass"])

        # 6. Pillar A-v3: upward spell threshold drift on Blink (1.13x) while Feedback (3.57x) is allowed
        c_thr_ok = copy.deepcopy(ref)
        c_thr_ok["spell_thresholds"]["140"] = ref["spell_thresholds"]["140"] * 3.57
        r_thr_ok = g4.score_g1_g4_v3(c_thr_ok, ref)
        self.assertTrue(r_thr_ok["gates"]["G4v3_A_primary_spell_thr_cap"])

        c_thr_bad = copy.deepcopy(ref)
        c_thr_bad["spell_thresholds"]["3687"] = ref["spell_thresholds"]["3687"] * 1.13
        r_thr_bad = g4.score_g1_g4_v3(c_thr_bad, ref)
        self.assertFalse(r_thr_bad["gates"]["G4v3_A_primary_spell_thr_cap"])

        # 7. Pillar C-v3: extra_wvw_val MineralStackDrill collapse (0.07x) + FleeAway overshoot (1.64x)
        c_w_drill = copy.deepcopy(ref)
        c_w_drill["worker_v2"]["extra_wvw_val"]["per_class"]["MineralStackDrill"]["recall"] = 0.0303
        r_w_drill = g4.score_g1_g4_v3(c_w_drill, ref)
        self.assertFalse(r_w_drill["gates"]["G4v3_C_worker_v2_twosided"])

        c_w_flee_hi = copy.deepcopy(ref)
        c_w_flee_hi["worker_v2"]["extra_wvw_val"]["per_class"]["FleeAway"]["recall"] = 0.2329
        r_w_flee_hi = g4.score_g1_g4_v3(c_w_flee_hi, ref)
        self.assertFalse(r_w_flee_hi["gates"]["G4v3_C_worker_v2_twosided"])

        c_w_mine = copy.deepcopy(ref)
        c_w_mine["worker_v2"]["pro_val"]["per_class"]["ContinueMine"]["recall"] = 0.90
        r_w_mine = g4.score_g1_g4_v3(c_w_mine, ref)
        self.assertFalse(r_w_mine["gates"]["G4v3_C_worker_v2_twosided"])

        # 8. Fail-closed on missing G4 v3 fields when ref has them
        c_miss = copy.deepcopy(ref)
        del c_miss["fixedpt_eps"]
        del c_miss["spell_thresholds"]
        r_miss = g4.score_g1_g4_v3(c_miss, ref)
        self.assertFalse(r_miss["gates"]["G4v3_B_fixedpt_eps"])
        self.assertFalse(r_miss["gates"]["G4v3_A_primary_spell_thr_cap"])


if __name__ == "__main__":
    unittest.main()
