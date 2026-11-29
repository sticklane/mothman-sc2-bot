#!/usr/bin/env python3
"""
Unit tests for Loop 91 strategy-bucketed Pro & Mothman replay stratification:
  1. `tools/sc2_scenario_buckets.py`: pure-stdlib MPQ + S2Protocol decoder,
     9-matchup x 5-scenario physical classifier, and 1:00..14:00 (30s) band
     aggregation + Empirical Bayes regularization.
  2. `tools/extract-pro-comparison-curves.py`: `_parse_single_replay` stdlib
     fallback + `scenario_buckets` output in `aggregate_all`.
  3. `tools/pro-deep-comparison.py`: `by_scenario_bucket` stratification in
     `build_comparison_report` and Section 7 Markdown table rendering.
"""
from __future__ import annotations

import importlib.util
import json
import math
import unittest
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parent.parent


def _load_tool(rel_path: str, mod_name: str):
    p = REPO_ROOT / rel_path
    spec = importlib.util.spec_from_file_location(mod_name, str(p))
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


SCEN_MOD = _load_tool("tools/sc2_scenario_buckets.py", "sc2_scenario_buckets_test_mod")
CURVES_MOD = _load_tool("tools/extract-pro-comparison-curves.py", "extract_curves_test_mod")
DEEP_MOD = _load_tool("tools/pro-deep-comparison.py", "pro_deep_test_mod")


class TestScenarioClassifierAndStdlibDecoder(unittest.TestCase):
    def test_all_5_scenarios_across_protoss_terran_zerg(self) -> None:
        # Protoss PvZ / PvT / PvP
        self.assertEqual(
            SCEN_MOD.classify_strategic_scenario(
                "Protoss", "Zerg", time_or_dur_sec=420.0, nat_sec=88.0, third_sec=245.0,
                gases_at_150s=2, tech_first_sec={"Stargate": 145.0},
            ),
            "tech-harass-expand",
        )
        self.assertEqual(
            SCEN_MOD.classify_strategic_scenario(
                "Protoss", "Terran", time_or_dur_sec=480.0, nat_sec=92.0, third_sec=250.0,
                gases_at_150s=2, tech_first_sec={"RoboticsFacility": 180.0},
            ),
            "macro-3base",
        )
        self.assertEqual(
            SCEN_MOD.classify_strategic_scenario(
                "Protoss", "Terran", time_or_dur_sec=450.0, nat_sec=94.0, third_sec=None,
                gases_at_150s=2, tech_first_sec={"TwilightCouncil": 182.0, "Gateway4": 230.0},
            ),
            "two-base-timing",
        )
        self.assertEqual(
            SCEN_MOD.classify_strategic_scenario(
                "Protoss", "Protoss", time_or_dur_sec=240.0, nat_sec=None, third_sec=None,
                gases_at_150s=2, has_own_proxy=True,
            ),
            "one-base-pressure-or-cheese",
        )
        self.assertEqual(
            SCEN_MOD.classify_strategic_scenario(
                "Protoss", "Terran", time_or_dur_sec=300.0, nat_sec=95.0, third_sec=None,
                gases_at_150s=2, under_early_pressure=True,
            ),
            "defensive-anti-allin",
        )

        # Terran TvZ / TvP
        self.assertEqual(
            SCEN_MOD.classify_strategic_scenario(
                "Terran", "Zerg", time_or_dur_sec=500.0, nat_sec=102.0, third_sec=240.0,
                gases_at_150s=1, tech_first_sec={"Factory": 130.0, "Starport": 190.0},
            ),
            "macro-3base",
        )
        self.assertEqual(
            SCEN_MOD.classify_strategic_scenario(
                "Terran", "Zerg", time_or_dur_sec=500.0, nat_sec=102.0, third_sec=310.0,
                gases_at_150s=1, tech_first_sec={"Factory": 130.0, "Starport": 185.0},
            ),
            "tech-harass-expand",
        )
        self.assertEqual(
            SCEN_MOD.classify_strategic_scenario(
                "Terran", "Protoss", time_or_dur_sec=480.0, nat_sec=112.0, third_sec=None,
                gases_at_150s=2, tech_first_sec={"Barracks3": 205.0},
            ),
            "two-base-timing",
        )

        # Zerg ZvT / ZvZ
        self.assertEqual(
            SCEN_MOD.classify_strategic_scenario(
                "Zerg", "Terran", time_or_dur_sec=600.0, nat_sec=50.0, third_sec=175.0,
                gases_at_150s=1, tech_first_sec={"SpawningPool": 71.0},
            ),
            "macro-3base",
        )
        self.assertEqual(
            SCEN_MOD.classify_strategic_scenario(
                "Zerg", "Protoss", time_or_dur_sec=180.0, nat_sec=None, third_sec=None,
                gases_at_150s=1, tech_first_sec={"SpawningPool": 42.0},
            ),
            "one-base-pressure-or-cheese",
        )

    def test_stdlib_mpq_and_trajectory_extraction_on_real_replay(self) -> None:
        rp = REPO_ROOT / "replays" / "pro_corpus" / "Starcraft2Metrics_188cf9606fc7_2019-07-11_-__T_Zoom_VS__P_NULL.SC2Replay"
        if not rp.is_file():
            self.skipTest("Sample pro replay not present")
        recs = SCEN_MOD.parse_replay_scenario_trajectories((str(rp), "pro", None, 75.0))
        self.assertEqual(len(recs), 2)
        for r in recs:
            self.assertIn(r["scenario_bucket"], SCEN_MOD.SCENARIO_IDS)
            self.assertEqual(len(r["series"]["workers"]), len(SCEN_MOD.SCENARIO_T_SEC))
            self.assertEqual(len(r["series"]["bases"]), len(SCEN_MOD.SCENARIO_T_SEC))
            self.assertEqual(len(r["series"]["army_supply"]), len(SCEN_MOD.SCENARIO_T_SEC))

        agg = SCEN_MOD.aggregate_scenario_bucket_curves(recs)
        self.assertEqual(len(agg["matchups"]), 9)
        for mu in SCEN_MOD.MATCHUPS:
            mobj = agg["matchups"][mu]
            self.assertEqual(len(mobj["scenario_buckets"]), 5)
            for b in mobj["scenario_buckets"]:
                for mkey in ("workers", "bases", "army_supply"):
                    reg = b["curves"][mkey]["pro_regularized"]
                    for lo, mid, hi in zip(reg["p25"], reg["p50"], reg["p75"]):
                        self.assertFalse(math.isnan(lo) or math.isnan(mid) or math.isnan(hi))
                        self.assertLessEqual(lo, mid)
                        self.assertLessEqual(mid, hi)


class TestExtractCurvesAndDeepComparisonIntegration(unittest.TestCase):
    def test_extract_pro_comparison_curves_stdlib_and_scenarios(self) -> None:
        rp = REPO_ROOT / "replays" / "pro_corpus" / "Starcraft2Metrics_188cf9606fc7_2019-07-11_-__T_Zoom_VS__P_NULL.SC2Replay"
        if not rp.is_file():
            self.skipTest("Sample pro replay not present")
        buckets = list(range(0, 901, 30))
        recs = CURVES_MOD._parse_single_replay(
            (str(rp), "/nonexistent/pylibs", "pro", 60.0, buckets, 30, None)
        )
        self.assertEqual(len(recs), 2)
        for r in recs:
            self.assertIn(r["scenario_bucket"], SCEN_MOD.SCENARIO_IDS)
            self.assertEqual(len(r["workers_curve"]), len(buckets))

        out = CURVES_MOD.aggregate_all(recs, buckets, {"run_id": "unit_test"})
        self.assertEqual(out["schema_version"], 5)
        self.assertIn("scenario_buckets", out)
        sb = out["scenario_buckets"]
        self.assertEqual(sb["scenario_ids"], list(SCEN_MOD.SCENARIO_IDS))
        self.assertEqual(set(sb["by_matchup"].keys()), set(SCEN_MOD.MATCHUPS))
        tvp_total_p = sum(sb["by_matchup"]["TvP"][sc]["cohorts"]["pros"]["n"] for sc in SCEN_MOD.SCENARIO_IDS)
        self.assertEqual(tvp_total_p, 1)

    def test_pro_deep_comparison_scenario_stratification_and_markdown(self) -> None:
        rp = REPO_ROOT / "replays" / "pro_corpus" / "Starcraft2Metrics_188cf9606fc7_2019-07-11_-__T_Zoom_VS__P_NULL.SC2Replay"
        if not rp.is_file():
            self.skipTest("Sample pro replay not present")
        recs = DEEP_MOD._parse_single_pro_replay((str(rp), "/nonexistent/pylibs", 60.0, False, False))
        self.assertEqual(len(recs), 2)
        pro_by_mu: dict[str, list[dict[str, Any]]] = {mu: [] for mu in DEEP_MOD.MATCHUPS}
        mm_by_mu: dict[str, list[dict[str, Any]]] = {mu: [] for mu in DEEP_MOD.MATCHUPS}
        for r in recs:
            self.assertIn(r["scenario_bucket"], SCEN_MOD.SCENARIO_IDS)
            pro_by_mu[r["matchup"]].append(r)

        meta = {
            "pro_replays_scanned": 1,
            "pro_games_total": 2,
            "mothman_games_total": 0,
            "run_prefixes": ["unit_test"],
            "min_dur_sec": 60.0,
        }
        rep = DEEP_MOD.build_comparison_report(pro_by_mu, mm_by_mu, meta)
        for mu in DEEP_MOD.MATCHUPS:
            self.assertIn("by_scenario_bucket", rep["by_matchup"][mu])
            self.assertEqual(set(rep["by_matchup"][mu]["by_scenario_bucket"].keys()), set(SCEN_MOD.SCENARIO_IDS))

        md = DEEP_MOD.render_markdown(rep)
        self.assertIn("## 7. Strategy-Bucketed Scenario Stratification (All 9 Matchups)", md)

    def test_emitted_tmp_json_bundle_valid_when_present(self) -> None:
        bundle_p = Path("/tmp/pro_strategy_bucket_curves.json")
        if not bundle_p.is_file():
            self.skipTest("/tmp/pro_strategy_bucket_curves.json not yet generated")
        raw_txt = bundle_p.read_text(encoding="utf-8")
        self.assertNotIn("\u2014", raw_txt)
        self.assertNotIn("\u2013", raw_txt)
        data = json.loads(raw_txt)
        self.assertEqual(set(data["matchups"].keys()), set(SCEN_MOD.MATCHUPS))
        self.assertEqual(data["t_sec"][0], 60)
        self.assertEqual(data["t_sec"][-1], 840)
        for mu, mobj in data["matchups"].items():
            self.assertEqual(len(mobj["scenario_buckets"]), 5, mu)
            for b in mobj["scenario_buckets"]:
                for req_k in ("id", "label", "pro_n", "mothman_n", "description", "t_sec", "curves", "divergence_callouts"):
                    self.assertIn(req_k, b)
                for req_c in ("workers", "bases", "army_supply", "tech_upgrades"):
                    self.assertIn(req_c, b["curves"])


if __name__ == "__main__":
    unittest.main()
