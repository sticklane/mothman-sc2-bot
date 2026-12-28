"""Unit tests for the symmetric Pro-Realism Scorecard."""

import contextlib
import io
import json
import tempfile
import unittest
from pathlib import Path

from micro_imitation import ACTIONS
from pro_realism_scorecard import (
    MAX_DRIFT_TILES,
    _aggregate_combat_quality,
    _aggregate_engagement,
    _aggregate_side_fidelity,
    _audit_leakage,
    _extrapolate_pos,
    collect_cells,
    compare_against_pro,
    compare_reports,
    direct_to_attack_ratio,
    is_thrash_reversal,
    js_divergence_bits,
    kl_divergence,
    main,
    render_compare_markdown,
    render_single_markdown,
    total_variation,
)


def make_contact_row(
    sha: str,
    split: str,
    matchup: str,
    side: int,
    order_idx: int,
    actor: int,
    foe: int,
    dist_norm: float,
    action_name: str,
    weight: float = 1.0,
) -> list:
    return [
        sha,
        split,
        matchup,
        100,
        side,
        order_idx,
        actor,
        foe,
        0,
        [dist_norm, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0],
        ACTIONS.index(action_name),
        weight,
    ]


def make_synthetic_case(
    case_id: str,
    sha: str,
    *,
    p1_rows: list,
    p2_rows: list,
    p1_engaged: bool = True,
    p2_engaged: bool = True,
    p1_lost: float = 200.0,
    p2_lost: float = 350.0,
    origins: list[str] | None = None,
) -> dict:
    return {
        "case": case_id,
        "folder": f"/tmp/{case_id}",
        "replay_sha256": sha,
        "build": 75689,
        "origins": origins or ["orig-train-1"],
        "matchup_p1": "TvZ",
        "matchup_p2": "ZvT",
        "p1_bot": "Mothman-T",
        "p2_bot": "Mothman-Z",
        "start_loop": 100,
        "end_loop": 600,
        "active_loops": 500,
        "noncombat": False,
        "clean_setup": True,
        "interrupted": False,
        "broodlings_at_release": 0,
        "p1_all_fronts_engaged": p1_engaged,
        "p2_all_fronts_engaged": p2_engaged,
        "both_sides_engaged": p1_engaged and p2_engaged,
        "fronts": [
            {
                "front": "front-1",
                "p1_local_orders": 12 if p1_engaged else 0,
                "p2_local_orders": 10 if p2_engaged else 0,
                "p1_engaged": p1_engaged,
                "p2_engaged": p2_engaged,
                "p1_first_local_order_loop": 8 if p1_engaged else None,
                "p2_first_local_order_loop": 12 if p2_engaged else None,
                "p1_first_weapon_reset_loop": 24,
                "p1_starting_units": 8,
                "p2_starting_units": 12,
                "p1_leaked_units": 0,
                "p2_leaked_units": 1,
            }
        ],
        "strict_contact_counts": {"p1": 1, "p2": 1},
        "contact_rows": {1: p1_rows, 2: p2_rows},
        "combat_orders": {1: max(1, len(p1_rows)), 2: max(1, len(p2_rows))},
        "ability_counts": {1: {"Stimpack": 1}, 2: {}},
        "thrash_events": {1: 1, 2: 2},
        "disengage_ratios": {1: [0.35], 2: [0.42]},
        "apm": {
            1: {
                "replay_apm": 180.0,
                "active_orders_per_min": 60.0,
                "active_camera_per_min": 15.0,
                "peak_orders_5s": 8,
                "peak_orders_60s": 50,
            },
            2: {
                "replay_apm": 210.0,
                "active_orders_per_min": 75.0,
                "active_camera_per_min": 12.0,
                "peak_orders_5s": 10,
                "peak_orders_60s": 65,
            },
        },
        "proxy_p1": {
            "first_weapon_reset_loop": 24,
            "reload_intervals": 10,
            "kited_intervals": 4,
            "reload_step_rate": 0.4,
        },
        "combat_outcome": {
            "winner": "Mothman-P1",
            "win_type": "win",
            "end_reason": "normal",
            "defender_roster": "marine",
            "arena_p1_lost": p1_lost,
            "arena_p2_lost": p2_lost,
            "arena_net_trade": p2_lost - p1_lost,
            "tracker_p1_lost": p1_lost,
            "tracker_p2_lost": p2_lost,
            "tracker_net_trade": p2_lost - p1_lost,
            "econ": None,
        },
    }


class TestDivergenceMath(unittest.TestCase):
    def test_identity_symmetry_and_bounds(self):
        p = {a: 0.0 for a in ACTIONS}
        p["target"] = 0.7
        p["attack"] = 0.1
        p["back"] = 0.2
        q = {a: 0.0 for a in ACTIONS}
        q["target"] = 0.05
        q["attack"] = 0.55
        q["back"] = 0.40

        self.assertAlmostEqual(js_divergence_bits(p, p), 0.0, places=9)
        self.assertAlmostEqual(total_variation(p, p), 0.0, places=9)
        self.assertAlmostEqual(kl_divergence(p, p), 0.0, places=9)

        self.assertAlmostEqual(js_divergence_bits(p, q), js_divergence_bits(q, p), places=9)
        self.assertAlmostEqual(total_variation(p, q), total_variation(q, p), places=9)
        self.assertGreater(js_divergence_bits(p, q), 0.0)
        self.assertLessEqual(js_divergence_bits(p, q), 1.0)
        self.assertAlmostEqual(total_variation(p, q), 0.65, places=9)

        # Orthogonal distributions attain JSD = 1.0 bit and TV = 1.0.
        orth_a = {a: (1.0 if a == "target" else 0.0) for a in ACTIONS}
        orth_b = {a: (1.0 if a == "attack" else 0.0) for a in ACTIONS}
        self.assertAlmostEqual(js_divergence_bits(orth_a, orth_b), 1.0, places=9)
        self.assertAlmostEqual(total_variation(orth_a, orth_b), 1.0, places=9)

    def test_closer_distribution_reduces_jsd_and_tv(self):
        pro = {a: 0.0 for a in ACTIONS}
        pro["target"], pro["attack"], pro["back"] = 0.1, 0.5, 0.4
        far = {a: 0.0 for a in ACTIONS}
        far["target"], far["attack"], far["back"] = 0.8, 0.1, 0.1
        near = {a: 0.0 for a in ACTIONS}
        near["target"], near["attack"], near["back"] = 0.2, 0.45, 0.35

        self.assertLess(js_divergence_bits(near, pro), js_divergence_bits(far, pro))
        self.assertLess(total_variation(near, pro), total_variation(far, pro))
        self.assertLess(kl_divergence(near, pro), kl_divergence(far, pro))
        self.assertAlmostEqual(direct_to_attack_ratio(far), 8.0 / 9.0, places=6)
        self.assertAlmostEqual(direct_to_attack_ratio(pro), 1.0 / 6.0, places=6)


class TestCausalPositionAndMatching(unittest.TestCase):
    def test_extrapolate_clamps_to_goal_and_max_drift(self):
        # Never moves backwards in time.
        self.assertEqual(_extrapolate_pos([100, 10.0, 20.0, (50.0, 20.0)], 90, 0.25), (10.0, 20.0))
        # Advances at exact speed along axis.
        x, y = _extrapolate_pos([100, 10.0, 20.0, (50.0, 20.0)], 116, 0.25)
        self.assertAlmostEqual(x, 14.0, places=6)
        self.assertAlmostEqual(y, 20.0, places=6)
        # Caps drift at MAX_DRIFT_TILES.
        x2, _ = _extrapolate_pos([100, 10.0, 20.0, (100.0, 20.0)], 400, 0.5)
        self.assertAlmostEqual(x2, 10.0 + MAX_DRIFT_TILES, places=6)
        # Does not overshoot goal.
        x3, y3 = _extrapolate_pos([100, 10.0, 20.0, (12.0, 20.0)], 140, 0.5)
        self.assertAlmostEqual(x3, 12.0, places=6)
        self.assertAlmostEqual(y3, 20.0, places=6)

    def test_matched_context_reweighting_and_kiting_bands(self):
        # Pro cell in band 1 (dist 5t -> 5/12): 2 games, 4 votes (50% attack, 50% back).
        pro_rows = [
            make_contact_row("p1", "validation", "TvZ", 1, 1, 48, 105, 5 / 12, "attack"),
            make_contact_row("p1", "validation", "TvZ", 1, 2, 48, 105, 5 / 12, "back"),
            make_contact_row("p2", "validation", "TvZ", 1, 3, 48, 105, 5 / 12, "attack"),
            make_contact_row("p2", "validation", "TvZ", 1, 4, 48, 105, 5 / 12, "back"),
            # Band 2 cell (dist 10t -> 10/12): 2 games, 4 votes (100% attack) -- excluded from 0-8t kiting.
            make_contact_row("p1", "validation", "TvZ", 1, 5, 48, 105, 10 / 12, "attack"),
            make_contact_row("p1", "validation", "TvZ", 1, 6, 48, 105, 10 / 12, "attack"),
            make_contact_row("p2", "validation", "TvZ", 1, 7, 48, 105, 10 / 12, "attack"),
            make_contact_row("p2", "validation", "TvZ", 1, 8, 48, 105, 10 / 12, "attack"),
            # Under-threshold pro cell (only 1 game) -- must NOT match.
            make_contact_row("p1", "validation", "TvZ", 1, 9, 48, 9, 5 / 12, "back"),
        ]
        bot_rows = [
            make_contact_row("b1", "drill", "TvZ", 1, 1, 48, 105, 5 / 12, "target"),
            make_contact_row("b1", "drill", "TvZ", 1, 2, 48, 105, 5 / 12, "target"),
            make_contact_row("b1", "drill", "TvZ", 1, 3, 48, 105, 10 / 12, "attack"),
            make_contact_row("b1", "drill", "TvZ", 1, 4, 48, 9, 5 / 12, "target"),
        ]
        pro_cells, _ = collect_cells(pro_rows)
        bot_cells, _ = collect_cells(bot_rows)
        res = compare_against_pro(sorted(bot_cells.keys()), pro_cells, bot_cells)

        # 3 of 4 bot votes match (cell with enemy=9 has only 1 pro game).
        self.assertAlmostEqual(res["vote_coverage"], 0.75, places=4)
        self.assertEqual(res["matched_contexts"], 2)
        # Reweighted pro: 2 votes on band1 (0.5 attack, 0.5 back) + 1 vote on band2 (1.0 attack) -> 2/3 attack, 1/3 back.
        self.assertAlmostEqual(res["pro_shares_reweighted"]["attack"], 2.0 / 3.0, places=4)
        self.assertAlmostEqual(res["pro_shares_reweighted"]["back"], 1.0 / 3.0, places=4)
        # Kiting 0-8t uses ONLY band 0 and band 1: bot 0.0, pro 0.5.
        self.assertAlmostEqual(res["kiting_share_0_to_8"]["bot_matched"], 0.0, places=4)
        self.assertAlmostEqual(res["kiting_share_0_to_8"]["pro_reweighted"], 0.5, places=4)


class TestLeakageAndSymmetricScorecard(unittest.TestCase):
    def test_refuses_test_fold_without_explicit_flag(self):
        with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as ctx:
            main(["--pro-fold", "test", "/tmp/nonexistent"])
        self.assertNotEqual(ctx.exception.code, 0)

    def test_sha_collision_between_bot_and_pro_raises(self):
        pro_rows = [
            make_contact_row("shared-sha", "validation", "TvZ", 1, 1, 48, 105, 5 / 12, "attack"),
            make_contact_row("p2", "validation", "TvZ", 1, 2, 48, 105, 5 / 12, "attack"),
            make_contact_row("p2", "validation", "TvZ", 1, 3, 48, 105, 5 / 12, "back"),
        ]
        pro_cells, pro_shas = collect_cells(pro_rows)
        bad_case = make_synthetic_case(
            "leak-case",
            "shared-sha",
            p1_rows=[make_contact_row("shared-sha", "drill", "TvZ", 1, 1, 48, 105, 5 / 12, "target")],
            p2_rows=[],
        )
        with self.assertRaises(ValueError):
            _aggregate_side_fidelity([bad_case], (1,), pro_cells, pro_shas)

    def test_audit_leakage_reports_folds_and_reserved(self):
        with tempfile.TemporaryDirectory() as tmp:
            sp = Path(tmp) / "splits.json"
            sp.write_text(json.dumps({"orig-train": "train", "orig-test": "test"}))
            cases = [
                make_synthetic_case("c1", "s1", p1_rows=[], p2_rows=[], origins=["orig-train"]),
                make_synthetic_case("c2", "s2", p1_rows=[], p2_rows=[], origins=["orig-test"]),
            ]
            audit = _audit_leakage(cases, sp, "validation")
            self.assertEqual(audit["drill_origin_folds"], {"train": 1, "test": 1})
            self.assertIsNone(audit["test_fold_warning"])
            audit_test = _audit_leakage(cases, sp, "test")
            self.assertEqual(audit_test["test_fold_warning"], "BLIND_2026_TEST_FOLD_USED_FOR_EVALUATION")

    def test_quarantined_base75689_case_excluded_from_pro_fidelity(self):
        pro_rows = [
            make_contact_row("p1", "validation", "TvZ", 1, 1, 48, 105, 5 / 12, "attack"),
            make_contact_row("p1", "validation", "TvZ", 1, 2, 48, 105, 5 / 12, "back"),
            make_contact_row("p2", "validation", "TvZ", 1, 3, 48, 105, 5 / 12, "attack"),
            make_contact_row("p2", "validation", "TvZ", 1, 4, 48, 105, 5 / 12, "back"),
        ]
        pro_cells, pro_shas = collect_cells(pro_rows)
        clean_case = make_synthetic_case(
            "clean-1",
            "s-clean",
            p1_rows=[make_contact_row("s-clean", "drill", "TvZ", 1, 1, 48, 105, 5 / 12, "attack")],
            p2_rows=[],
        )
        quarantined_case = make_synthetic_case(
            "quarantined-1",
            "s-quar",
            p1_rows=[make_contact_row("s-quar", "drill", "TvZ", 1, 1, 48, 105, 5 / 12, "target")],
            p2_rows=[],
        )
        quarantined_case["base75689_compat"] = {
            "tier": "incompatible",
            "quarantine_pro_imitation": True,
        }
        fid = _aggregate_side_fidelity([clean_case, quarantined_case], (1,), pro_cells, pro_shas)
        self.assertAlmostEqual(fid["overall"]["matched_bot"]["votes"], 1.0, places=4)
        self.assertAlmostEqual(fid["overall"]["bot_shares_matched"]["attack"], 1.0, places=4)

    def test_symmetric_p1_p2_compare_and_ascii_markdown(self):
        pro_rows = [
            # TvZ Marine vs Zergling
            make_contact_row("pr1", "validation", "TvZ", 1, 1, 48, 105, 5 / 12, "attack"),
            make_contact_row("pr1", "validation", "TvZ", 1, 2, 48, 105, 5 / 12, "back"),
            make_contact_row("pr2", "validation", "TvZ", 1, 3, 48, 105, 5 / 12, "attack"),
            make_contact_row("pr2", "validation", "TvZ", 1, 4, 48, 105, 5 / 12, "back"),
            # ZvT Zergling vs Marine
            make_contact_row("pr1", "validation", "ZvT", 2, 5, 105, 48, 5 / 12, "attack"),
            make_contact_row("pr1", "validation", "ZvT", 2, 6, 105, 48, 5 / 12, "side"),
            make_contact_row("pr2", "validation", "ZvT", 2, 7, 105, 48, 5 / 12, "attack"),
            make_contact_row("pr2", "validation", "ZvT", 2, 8, 105, 48, 5 / 12, "back"),
        ]
        pro_cells, pro_shas = collect_cells(pro_rows)

        # Baseline: both P1 and P2 spam direct targets; one drill unengaged on P2.
        base_cases = [
            make_synthetic_case(
                "d1",
                "b1",
                p1_rows=[
                    make_contact_row("b1", "drill", "TvZ", 1, 1, 48, 105, 5 / 12, "target"),
                    make_contact_row("b1", "drill", "TvZ", 1, 2, 48, 105, 5 / 12, "target"),
                ],
                p2_rows=[
                    make_contact_row("b1", "drill", "ZvT", 2, 3, 105, 48, 5 / 12, "target"),
                    make_contact_row("b1", "drill", "ZvT", 2, 4, 105, 48, 5 / 12, "target"),
                ],
                p1_engaged=True,
                p2_engaged=False,
            )
        ]
        # Candidate: BOTH P1 and P2 shift toward attack+back/side and engage cleanly.
        cand_cases = [
            make_synthetic_case(
                "d1",
                "c1",
                p1_rows=[
                    make_contact_row("c1", "drill", "TvZ", 1, 1, 48, 105, 5 / 12, "attack"),
                    make_contact_row("c1", "drill", "TvZ", 1, 2, 48, 105, 5 / 12, "back"),
                ],
                p2_rows=[
                    make_contact_row("c1", "drill", "ZvT", 2, 3, 105, 48, 5 / 12, "attack"),
                    make_contact_row("c1", "drill", "ZvT", 2, 4, 105, 48, 5 / 12, "side"),
                ],
                p1_engaged=True,
                p2_engaged=True,
            )
        ]

        def wrap(label: str, cases: list[dict]) -> dict:
            return {
                "label": label,
                "run_dirs": [f"/tmp/{label}"],
                "leakage_audit": {
                    "pro_fold": "validation",
                    "splits_manifest": None,
                    "unique_drill_origins": 1,
                    "drill_origin_folds": {"train": 1},
                    "reserved_catalog_origin_hits": [],
                    "test_fold_warning": None,
                },
                "pillar_a_engagement": _aggregate_engagement(cases),
                "pillar_b_pro_fidelity": {
                    "p1": _aggregate_side_fidelity(cases, (1,), pro_cells, pro_shas),
                    "p2": _aggregate_side_fidelity(cases, (2,), pro_cells, pro_shas),
                    "combined": _aggregate_side_fidelity(cases, (1, 2), pro_cells, pro_shas),
                },
                "pillar_c_combat_quality": _aggregate_combat_quality(cases)
                | {"determinism": None},
                "cases": cases,
            }

        base_rep = wrap("baseline", base_cases)
        cand_rep = wrap("candidate", cand_cases)
        comp = compare_reports(base_rep, cand_rep)

        # Engagement improved from 0% to 100%; BOTH P1 and P2 JSD dropped substantially.
        self.assertEqual(comp["engagement"]["both_sides_engaged_rate"]["delta"], 1.0)
        self.assertLess(comp["pro_fidelity"]["p1"]["js_divergence_bits"]["delta"], -0.5)
        self.assertLess(comp["pro_fidelity"]["p2"]["js_divergence_bits"]["delta"], -0.5)
        self.assertAlmostEqual(comp["pro_fidelity"]["p1"]["js_divergence_bits"]["candidate"], 0.0, places=4)

        md_single = render_single_markdown(base_rep)
        md_comp = render_compare_markdown(comp)
        for text in (md_single, md_comp):
            self.assertNotIn("\u2014", text)
            self.assertNotIn("\u2013", text)
            self.assertTrue(all(ord(ch) < 128 for ch in text))

    def test_thrash_reversal_preserves_directional_history_and_median_case_rate(self):
        # Symmetric reversal detection: close<->back and attack/target<->back within THRASH_WINDOW.
        for prev_dir, cur_dir in (
            ("close", "back"),
            ("back", "close"),
            ("attack", "back"),
            ("back", "attack"),
            ("target", "back"),
            ("back", "target"),
        ):
            self.assertTrue(is_thrash_reversal(prev_dir, cur_dir, 8))
            self.assertTrue(is_thrash_reversal(prev_dir, cur_dir, 16))
            self.assertFalse(is_thrash_reversal(prev_dir, cur_dir, 20))
        self.assertFalse(is_thrash_reversal("side", "back", 4))
        self.assertFalse(is_thrash_reversal("back", "back", 4))
        self.assertFalse(is_thrash_reversal("move", "back", 4))

        # Median per-case thrash rate resists a single outlier drill.
        pro_rows = [
            make_contact_row("p1", "validation", "TvZ", 1, 1, 48, 105, 5 / 12, "attack"),
            make_contact_row("p2", "validation", "TvZ", 1, 2, 48, 105, 5 / 12, "attack"),
        ]
        pro_cells, pro_shas = collect_cells(pro_rows)
        cases = []
        for idx, th in enumerate((60, 0, 0, 0, 0)):
            c = make_synthetic_case(
                f"c{idx}",
                f"s{idx}",
                p1_rows=[make_contact_row(f"s{idx}", "drill", "TvZ", 1, 1, 48, 105, 5 / 12, "attack")],
                p2_rows=[],
            )
            c["active_loops"] = 1000
            c["thrash_events"] = {1: th, 2: 0}
            cases.append(c)
        fid = _aggregate_side_fidelity(cases, (1,), pro_cells, pro_shas)
        self.assertAlmostEqual(fid["command_thrash"]["thrash_per_100_loops"], 1.2, places=3)
        self.assertAlmostEqual(fid["command_thrash"]["median_case_thrash_per_100_loops"], 0.0, places=3)


if __name__ == "__main__":
    unittest.main()
