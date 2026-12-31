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
    _aggregate_noncombat_objectives,
    _aggregate_side_fidelity,
    _audit_leakage,
    _collect_anomalies,
    _extrapolate_pos,
    classify_drill,
    collect_cells,
    compare_against_pro,
    compare_reports,
    direct_to_attack_ratio,
    is_thrash_reversal,
    js_divergence_bits,
    kl_divergence,
    main,
    queen_transfuse_eligible,
    render_compare_markdown,
    render_single_markdown,
    required_fronts,
    total_variation,
)
from spell_timeline import WIRE_ABILITY_NAMES, ability_catalog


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


class TestIteration5UnhackableScorecard(unittest.TestCase):
    def test_spell_timeline_base75689_snipe_and_worker_gather(self):
        cat_default = ability_catalog(75689)
        self.assertEqual(cat_default[708, 0].name, "Steady Targeting")
        self.assertEqual(cat_default[703, 0].name, "Steady Targeting")
        self.assertEqual(cat_default[713, 0].name, "Observer Mode")
        self.assertEqual(cat_default[128, 0].name, "Repair")
        self.assertEqual(cat_default[419, 0].name, "Revelation")
        self.assertEqual(cat_default[110, 0].name, "Neural Parasite")
        # Default catalog does not pollute full-game spell timelines with worker gather clicks.
        self.assertNotIn((119, 0), cat_default)
        self.assertNotIn((120, 0), cat_default)
        self.assertNotIn((184, 0), cat_default)

        cat_worker = ability_catalog(75689, include_worker_gather=True)
        self.assertEqual(cat_worker[119, 0].name, "MineralWalk/Gather")
        self.assertEqual(cat_worker[120, 0].name, "MineralWalk/Gather")
        self.assertEqual(cat_worker[184, 0].name, "MineralWalk/Gather")

        self.assertEqual(WIRE_ABILITY_NAMES[2714], "Steady Targeting")
        self.assertEqual(WIRE_ABILITY_NAMES[316], "Repair")
        self.assertEqual(WIRE_ABILITY_NAMES[3666], "MineralWalk/Gather")
        self.assertEqual(WIRE_ABILITY_NAMES[2146], "Revelation")
        self.assertEqual(WIRE_ABILITY_NAMES[249], "Neural Parasite")

    def test_required_fronts_excludes_beacons_and_uses_balanced_midpoint(self):
        # Pure worker-rush drill with 15 map Beacons at (87.5, 85.5) + Probes at (146.1, 30) & (138, 37.6).
        row_r06 = {
            "id": "sc2-reg-r06-pvp-probe-hold-vs-15probe-rush",
            "scoring_mode": "combat",
            "fight_snapshots": {
                "start": {
                    "p1": [{"type": "Probe", "x": 146.1, "y": 30.0, "tag": 100 + i} for i in range(16)],
                    "p2": [{"type": "Probe", "x": 138.0, "y": 37.6, "tag": 200 + i} for i in range(15)],
                }
            },
        }
        units = {
            500 + i: [1, 0, "BeaconArmy", 87.5, 85.5, None, []] for i in range(15)
        }
        units[600] = [1, 0, "Nexus", 150.0, 26.0, None, []]
        fronts = required_fronts(row_r06, units, start_loop=100)
        self.assertEqual(len(fronts), 1)
        self.assertTrue(fronts[0]["worker_front"])
        self.assertAlmostEqual(fronts[0]["center"][0], 142.05, places=2)
        self.assertAlmostEqual(fronts[0]["center"][1], 33.80, places=2)
        self.assertEqual(len(fronts[0]["p1_tags"]), 16)
        self.assertEqual(len(fronts[0]["p2_tags"]), 15)

        # Repair-hold drill: 1 PF + 12 SCVs at (72.2, 87.8) vs 34 Lings at (86.0, 88.0).
        row_t12 = {
            "id": "sc2-ab-t12-pf-scv-repair-hold-vs-ling-bane",
            "scoring_mode": "repair-hold",
            "fight_snapshots": {
                "start": {
                    "p1": [{"type": "PlanetaryFortress", "x": 72.2, "y": 87.8, "tag": 1}]
                    + [{"type": "SCV", "x": 72.2, "y": 87.8, "tag": 10 + i} for i in range(12)],
                    "p2": [{"type": "Zergling", "x": 86.0, "y": 88.0, "tag": 100 + i} for i in range(34)],
                }
            },
        }
        fronts_t12 = required_fronts(row_t12, {}, start_loop=100)
        self.assertAlmostEqual(fronts_t12[0]["center"][0], 79.1, places=2)
        self.assertAlmostEqual(fronts_t12[0]["center"][1], 87.9, places=2)
        self.assertTrue(classify_drill(row_t12)["is_repair_hold"])
        self.assertTrue(classify_drill(row_t12)["is_noncombat"])
        self.assertFalse(classify_drill({"id": "sc2-nc-06-drone-drill", "category": "noncombat"})["is_noncombat"])
        self.assertTrue(classify_drill({"id": "sc2-nc-01-mining", "scoring_mode": "non-combat"})["is_noncombat"])

    def test_macro_jsd_and_caster_red_gate(self):
        pro_rows = [
            make_contact_row("p1", "validation", "TvZ", 1, 1, 48, 105, 5 / 12, "attack"),
            make_contact_row("p1", "validation", "TvZ", 1, 2, 48, 105, 5 / 12, "attack"),
            make_contact_row("p2", "validation", "TvZ", 1, 3, 48, 105, 5 / 12, "attack"),
            make_contact_row("p2", "validation", "TvZ", 1, 4, 48, 105, 5 / 12, "attack"),
        ]
        pro_cells, pro_shas = collect_cells(pro_rows)
        big_good = make_synthetic_case(
            "big-bio",
            "s-big",
            p1_rows=[make_contact_row("s-big", "drill", "TvZ", 1, i, 48, 105, 5 / 12, "attack") for i in range(50)],
            p2_rows=[],
        )
        big_good["expected_casters"] = {
            1: [{"key": "terran_bio_stim", "label": "Marine/Marauder (Stimpack)", "unit_count": 10, "casts": 0}],
            2: [],
        }
        tiny_bad = make_synthetic_case(
            "tiny-afk",
            "s-tiny",
            p1_rows=[make_contact_row("s-tiny", "drill", "TvZ", 1, 1, 48, 105, 5 / 12, "target")],
            p2_rows=[],
        )
        tiny_bad["expected_casters"] = {
            1: [{"key": "ghost_snipe_emp", "label": "Ghost (Snipe / EMP)", "unit_count": 3, "casts": 6}],
            2: [],
        }
        fid = _aggregate_side_fidelity([big_good, tiny_bad], (1,), pro_cells, pro_shas)
        # Pooled JSD is heavily diluted by the 50-order drill (< 0.05), while Macro JSD exposes 0.5000!
        self.assertLess(fid["overall"]["js_divergence_bits"], 0.05)
        self.assertAlmostEqual(fid["macro_fidelity"]["macro_js_divergence_bits"], 0.5, places=4)
        self.assertEqual(
            fid["caster_spell_activation"]["red_gate_failures"],
            ["Marine/Marauder (Stimpack)"],
        )
        self.assertFalse(fid["caster_spell_activation"]["all_expected_casters_active"])

    def test_pillar_d_noncombat_hygiene_and_anomaly_detectors(self):
        # 1. Fake repair-hold win with 0 Repair cmds.
        repair_fake = make_synthetic_case("sc2-ab-t12", "s-t12", p1_rows=[], p2_rows=[])
        repair_fake["noncombat"] = True
        repair_fake["is_repair_hold"] = True
        repair_fake["scoring_mode"] = "repair-hold"
        repair_fake["repair_orders"] = {1: 0, 2: 0}
        repair_fake["proxy_p1"] = {"p1_receipts": {"accepted": 20, "rejected": 0}}
        repair_fake["expected_casters"] = {
            1: [{"key": "scv_repair", "label": "SCV (Repair on repair-hold)", "unit_count": 12, "casts": 0}],
            2: [],
        }

        # 2. Zero-order AFK non-combat objective pass.
        nc_zero = make_synthetic_case("sc2-nc-03", "s-nc03", p1_rows=[], p2_rows=[])
        nc_zero["noncombat"] = True
        nc_zero["scoring_mode"] = "non-combat"
        nc_zero["combat_orders"] = {1: 0, 2: 0}
        nc_zero["proxy_p1"] = {"p1_receipts": {"accepted": 0, "rejected": 0}}
        nc_zero["non_combat_objective"] = {"objective_type": "probe-harass-disrupt", "score": 85.0, "passed": True}

        # 3. Active healthy repair-hold pass (also tests raw string non_combat_objective handling).
        repair_ok = make_synthetic_case("sc2-ab-t11", "s-t11", p1_rows=[], p2_rows=[])
        repair_ok["noncombat"] = True
        repair_ok["is_repair_hold"] = True
        repair_ok["scoring_mode"] = "repair-hold"
        repair_ok["non_combat_objective"] = "repair-hold"
        repair_ok["combat_orders"] = {1: 20, 2: 10}
        repair_ok["thrash_events"] = {1: 1, 2: 0}
        repair_ok["repair_orders"] = {1: 6, 2: 0}
        repair_ok["proxy_p1"] = {"p1_receipts": {"accepted": 20, "rejected": 0}}
        self.assertTrue(classify_drill({"id": "nc25-01", "scoring_mode": "non-combat", "non_combat_objective": "repair-hold"})["is_repair_hold"])

        pillar_d = _aggregate_noncombat_objectives([repair_fake, nc_zero, repair_ok])
        self.assertEqual(pillar_d["cases_total"], 3)
        self.assertEqual(pillar_d["verified_passes"], 1)
        self.assertEqual(pillar_d["zero_order_failures"], 1)
        self.assertEqual(pillar_d["repair_zero_failures"], 1)

        # 4. Combat clip with AFK P1, pure-flee P2, low active fight %, zero-damage stalemate, lopsided Draw.
        bad_combat = make_synthetic_case("bad-film", "s-bad", p1_rows=[], p2_rows=[], p1_lost=0.0, p2_lost=0.0)
        bad_combat["combat_orders"] = {1: 1, 2: 36}
        bad_combat["active_fight_pct"] = 0.15
        bad_combat["fronts"][0].update({"p1_afk": True, "p2_flee_only": True, "p1_alive_loops": 300, "p2_alive_loops": 300})
        bad_combat["combat_outcome"].update({"winner": "Draw", "end_reason": "timeout", "arena_net_trade": 1200.0})
        bad_combat["expected_casters"] = {
            1: [{"key": "adept_shade", "label": "Adept (Psionic Transfer)", "unit_count": 2, "casts": 0}],
            2: [],
        }

        anom = _collect_anomalies([repair_fake, nc_zero, repair_ok, bad_combat])
        codes = anom["counts_by_code"]
        for expected_code in (
            "low_command_afk",
            "zero_offensive_flee",
            "expected_caster_zero_casts",
            "low_active_fight_pct",
            "zero_damage_stalemate",
            "lopsided_timeout_draw",
            "repair_hold_zero_repair",
            "noncombat_zero_orders",
        ):
            self.assertGreaterEqual(codes.get(expected_code, 0), 1, f"Missing anomaly code {expected_code}")
        self.assertIn("bad-film", anom["visual_signoff_required"])
        self.assertIn("sc2-ab-t12", anom["visual_signoff_required"])
        self.assertIn("sc2-nc-03", anom["visual_signoff_required"])
        self.assertNotIn("sc2-ab-t11", anom["visual_signoff_required"])

    def test_d3_per_context_divergence_catches_simpsons_paradox(self):
        # Appendix A D3 repro: Pro does 100% back at close range (band 0) and 100% attack at far range (band 2).
        pro_rows = [
            make_contact_row("p1", "validation", "TvZ", 1, 1, 48, 105, 2 / 12, "back"),
            make_contact_row("p1", "validation", "TvZ", 1, 2, 48, 105, 2 / 12, "back"),
            make_contact_row("p2", "validation", "TvZ", 1, 3, 48, 105, 2 / 12, "back"),
            make_contact_row("p2", "validation", "TvZ", 1, 4, 48, 105, 2 / 12, "back"),
            make_contact_row("p1", "validation", "TvZ", 1, 5, 48, 105, 10 / 12, "attack"),
            make_contact_row("p1", "validation", "TvZ", 1, 6, 48, 105, 10 / 12, "attack"),
            make_contact_row("p2", "validation", "TvZ", 1, 7, 48, 105, 10 / 12, "attack"),
            make_contact_row("p2", "validation", "TvZ", 1, 8, 48, 105, 10 / 12, "attack"),
        ]
        # Opposite bot: 100% attack at close range, 100% back at far range (equal votes).
        opp_rows = [
            make_contact_row("b1", "drill", "TvZ", 1, 1, 48, 105, 2 / 12, "attack"),
            make_contact_row("b1", "drill", "TvZ", 1, 2, 48, 105, 2 / 12, "attack"),
            make_contact_row("b1", "drill", "TvZ", 1, 3, 48, 105, 10 / 12, "back"),
            make_contact_row("b1", "drill", "TvZ", 1, 4, 48, 105, 10 / 12, "back"),
        ]
        # Identical bot: 100% back at close range, 100% attack at far range.
        same_rows = [
            make_contact_row("b2", "drill", "TvZ", 1, 1, 48, 105, 2 / 12, "back"),
            make_contact_row("b2", "drill", "TvZ", 1, 2, 48, 105, 2 / 12, "back"),
            make_contact_row("b2", "drill", "TvZ", 1, 3, 48, 105, 10 / 12, "attack"),
            make_contact_row("b2", "drill", "TvZ", 1, 4, 48, 105, 10 / 12, "attack"),
        ]
        pro_cells, _ = collect_cells(pro_rows)
        opp_cells, _ = collect_cells(opp_rows)
        same_cells, _ = collect_cells(same_rows)

        opp_res = compare_against_pro(sorted(opp_cells.keys()), pro_cells, opp_cells)
        same_res = compare_against_pro(sorted(same_cells.keys()), pro_cells, same_cells)

        # Merged action_mix_jsd collapses to 0.0 under Simpson's paradox, while per-context JSD = 1.0 bit!
        self.assertAlmostEqual(opp_res["action_mix_jsd"], 0.0, places=4)
        self.assertAlmostEqual(opp_res["per_context_js_divergence_bits"], 1.0, places=4)
        self.assertAlmostEqual(opp_res["js_divergence_bits"], 1.0, places=4)
        self.assertAlmostEqual(opp_res["per_context_tv"], 1.0, places=4)
        self.assertAlmostEqual(opp_res["context_coverage"], 1.0, places=4)
        self.assertEqual(opp_res["small_sample_contexts"], 2)  # 2 votes < MIN_VOTES=3

        # Identical bot achieves 0.0 on BOTH per-context and action-mix JSD.
        self.assertAlmostEqual(same_res["per_context_js_divergence_bits"], 0.0, places=4)
        self.assertAlmostEqual(same_res["js_divergence_bits"], 0.0, places=4)
        self.assertAlmostEqual(same_res["action_mix_jsd"], 0.0, places=4)
        self.assertAlmostEqual(same_res["per_context_tv"], 0.0, places=4)

    def test_d6_compare_reports_recomputes_strictly_over_paired_clean_cases(self):
        pro_rows = [
            make_contact_row("pr1", "validation", "TvZ", 1, 1, 48, 105, 5 / 12, "attack"),
            make_contact_row("pr1", "validation", "TvZ", 1, 2, 48, 105, 5 / 12, "back"),
            make_contact_row("pr2", "validation", "TvZ", 1, 3, 48, 105, 5 / 12, "attack"),
            make_contact_row("pr2", "validation", "TvZ", 1, 4, 48, 105, 5 / 12, "back"),
        ]
        pro_cells, pro_shas = collect_cells(pro_rows)

        c_base_ok = make_synthetic_case(
            "shared-ok",
            "sb1",
            p1_rows=[make_contact_row("sb1", "drill", "TvZ", 1, 1, 48, 105, 5 / 12, "target")],
            p2_rows=[],
            p1_lost=200.0,
            p2_lost=300.0,
        )
        c_cand_ok = make_synthetic_case(
            "shared-ok",
            "sc1",
            p1_rows=[make_contact_row("sc1", "drill", "TvZ", 1, 1, 48, 105, 5 / 12, "attack")],
            p2_rows=[],
            p1_lost=100.0,
            p2_lost=400.0,
        )
        extra_base = make_synthetic_case(
            "extra-base-only",
            "sb2",
            p1_rows=[make_contact_row("sb2", "drill", "TvZ", 1, 1, 48, 105, 5 / 12, "attack")],
            p2_rows=[],
            p1_engaged=False,
            p2_engaged=False,
            p1_lost=0.0,
            p2_lost=5000.0,
        )
        dirty_base = make_synthetic_case(
            "dirty-shared",
            "sb3",
            p1_rows=[],
            p2_rows=[],
            p1_lost=3000.0,
            p2_lost=0.0,
        )
        dirty_base["clean_setup"] = False
        dirty_cand = make_synthetic_case(
            "dirty-shared",
            "sc3",
            p1_rows=[],
            p2_rows=[],
            p1_lost=0.0,
            p2_lost=4000.0,
        )
        dirty_cand["clean_setup"] = True

        def wrap(label: str, cases: list[dict]) -> dict:
            return {
                "label": label,
                "run_dirs": [f"/tmp/{label}"],
                "leakage_audit": {"pro_fold": "validation", "unique_drill_origins": 1, "drill_origin_folds": {}, "reserved_catalog_origin_hits": [], "test_fold_warning": None},
                "pillar_a_engagement": _aggregate_engagement(cases),
                "pillar_b_pro_fidelity": {
                    "p1": _aggregate_side_fidelity(cases, (1,), pro_cells, pro_shas),
                    "p2": _aggregate_side_fidelity(cases, (2,), pro_cells, pro_shas),
                    "combined": _aggregate_side_fidelity(cases, (1, 2), pro_cells, pro_shas),
                },
                "pillar_c_combat_quality": _aggregate_combat_quality(cases) | {"determinism": None},
                "pillar_d_noncombat_objectives": _aggregate_noncombat_objectives(cases),
                "anomaly_report": _collect_anomalies(cases),
                "cases": cases,
            }

        comp_clean = compare_reports(
            wrap("base", [c_base_ok]),
            wrap("cand", [c_cand_ok]),
            pro_cells=pro_cells,
            pro_shas=pro_shas,
        )
        comp_noisy = compare_reports(
            wrap("base", [c_base_ok, extra_base, dirty_base]),
            wrap("cand", [c_cand_ok, dirty_cand]),
            pro_cells=pro_cells,
            pro_shas=pro_shas,
        )

        # Adding an extra baseline-only case and an unclean shared case leaves ALL paired deltas identical!
        self.assertEqual(comp_noisy["paired_clean_cases"], 1)
        self.assertEqual(comp_noisy["combat_quality"]["arena_net_trade_total"], comp_clean["combat_quality"]["arena_net_trade_total"])
        self.assertEqual(comp_noisy["engagement"]["both_sides_engaged_rate"], comp_clean["engagement"]["both_sides_engaged_rate"])
        self.assertEqual(comp_noisy["pro_fidelity"]["p1"]["per_context_js_divergence_bits"], comp_clean["pro_fidelity"]["p1"]["per_context_js_divergence_bits"])
        reasons = {e["case"]: e["reason"] for e in comp_noisy["excluded_cases"]}
        self.assertEqual(reasons, {"extra-base-only": "baseline_only", "dirty-shared": "baseline_unclean_setup"})
        md = render_compare_markdown(comp_noisy)
        self.assertIn("Excluded from paired deltas", md)
        self.assertTrue(all(ord(ch) < 128 for ch in md))

    def test_queen_transfuse_eligible_gates_off_creep_false_positives(self):
        # Corner-spawn Hatchery at (140, 35) while field-skirmish Queens fight at (80, 90) (> 75t away).
        off_creep_units = {
            1: [1, 0, "Hatchery", 140.0, 35.0, None, []],
            2: [1, 160, "Queen", 80.0, 90.0, 400, []],
            3: [2, 0, "Hatchery", 35.0, 140.0, None, []],
            4: [2, 160, "Queen", 86.0, 88.0, 400, []],
        }
        p1_no_1664 = {
            "p1_ability_windows": [
                {"loop": 220, "groups": [{"type": 126, "available": [1, 4, 16, 17, 18, 23, 251, 1694]}]}
            ]
        }
        # 1. Off-creep field skirmish (both P1 with windows lacking 1664 and P2 without windows) -> NOT eligible.
        self.assertFalse(queen_transfuse_eligible(1, p1_no_1664, off_creep_units, 168, 420))
        self.assertFalse(queen_transfuse_eligible(2, p1_no_1664, off_creep_units, 168, 420))

        # 2. On-creep mineral-defense (Queen 4.1t from Hatchery): eligible for P1 AND P2 (catches SpawnLarva energy burn).
        on_creep_units = {
            1: [1, 0, "Hatchery", 40.0, 40.0, None, []],
            2: [1, 200, "Queen", 44.0, 41.0, None, []],
            3: [2, 0, "Hatchery", 140.0, 130.0, None, []],
            4: [2, 200, "Queen", 137.0, 128.0, None, []],
        }
        self.assertTrue(queen_transfuse_eligible(1, p1_no_1664, on_creep_units, 200, 600))
        self.assertTrue(queen_transfuse_eligible(2, {}, on_creep_units, 200, 600))

        # 3. SC2 explicitly exposed Transfuse (1664) in available_abilities (e.g. Overlord creep) -> eligible even without Hatchery.
        p1_with_1664 = {
            "p1_ability_windows": [
                {"loop": 240, "groups": [{"type": 126, "available": [1, 16, 23, 1664]}]}
            ]
        }
        self.assertTrue(queen_transfuse_eligible(1, p1_with_1664, off_creep_units, 168, 420))

        # 4. Mid-fight CreepTumor spawned within 10t of a Queen -> eligible.
        tumor_units = dict(off_creep_units)
        tumor_units[5] = [2, 260, "CreepTumorBurrowed", 84.0, 82.0, None, []]
        self.assertTrue(queen_transfuse_eligible(2, {}, tumor_units, 168, 420))

        # 5. Actual Transfuse casts > 0 always counts as eligible.
        self.assertTrue(queen_transfuse_eligible(1, {}, off_creep_units, 168, 420, casts=2))


if __name__ == "__main__":
    unittest.main()
