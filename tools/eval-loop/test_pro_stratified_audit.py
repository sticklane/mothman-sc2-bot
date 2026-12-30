"""Unit tests for tools/eval-loop/pro_stratified_audit.py."""

from __future__ import annotations

import json
import sys
import tempfile
import unittest
from collections import Counter
from pathlib import Path

HERE = Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

import pro_stratified_audit as PSA


def _fake_row(
    replay: str,
    matchup: str,
    own_strategy: str,
    opp_strategy: str,
    *,
    nat_sec: float = 95.0,
    g2_sec: float = 120.0,
    workers_5m: int = 44,
    w48_workers: float = 52.0,
    w48_army: float = 1800.0,
    w1218_workers: float = 70.0,
    w1218_army: float = 6500.0,
    w18_workers: float = 64.0,
    sec_3base: float = 280.0,
    top_unit_48: str = "Hellion",
    top_unit_1218: str = "Ghost",
) -> dict:
    return {
        "replay": replay,
        "side": 1,
        "our_race": PSA.RACE_LETTER_TO_NAME[matchup[0]],
        "opp_race": PSA.RACE_LETTER_TO_NAME[matchup[2]],
        "matchup": matchup,
        "own_strategy": own_strategy,
        "opp_strategy": opp_strategy,
        "result": "win",
        "duration_sec": 1200.0,
        "opening": {
            "nat_sec": nat_sec,
            "third_sec": sec_3base,
            "g1_sec": 45.0,
            "g2_sec": g2_sec,
            "gas_5m": 3,
            "workers_5m": workers_5m,
            "core_upgrades_sec": {"Stimpack": 370.0},
        },
        "windows": {
            "0-4m": {
                "workers": 26.0,
                "bases": 1.6,
                "active_gases": 1.5,
                "army_value": 400.0,
                "minerals_bank": 180.0,
                "gas_bank": 90.0,
                "static_defense": 0.0,
                "shield_batteries": 0.0,
                "unit_shares_pct": {"Reaper": 60.0, "Marine": 40.0},
            },
            "4-8m": {
                "workers": w48_workers,
                "bases": 2.5,
                "active_gases": 3.0,
                "army_value": w48_army,
                "minerals_bank": 320.0,
                "gas_bank": 180.0,
                "static_defense": 0.5,
                "shield_batteries": 0.0,
                "unit_shares_pct": {top_unit_48: 55.0, "Marine": 45.0},
            },
            "8-12m": {
                "workers": 66.0,
                "bases": 3.5,
                "active_gases": 5.5,
                "army_value": 4200.0,
                "minerals_bank": 450.0,
                "gas_bank": 280.0,
                "static_defense": 1.0,
                "shield_batteries": 0.0,
                "unit_shares_pct": {"Marine": 50.0, "SiegeTank": 50.0},
            },
            "12-18m": {
                "workers": w1218_workers,
                "bases": 4.5,
                "active_gases": 7.0,
                "army_value": w1218_army,
                "minerals_bank": 600.0,
                "gas_bank": 400.0,
                "static_defense": 3.0,
                "shield_batteries": 0.0,
                "unit_shares_pct": {top_unit_1218: 45.0, "Marine": 55.0},
            },
            "18m+": {
                "workers": w18_workers,
                "bases": 5.0,
                "active_gases": 8.0,
                "army_value": 7200.0,
                "minerals_bank": 900.0,
                "gas_bank": 700.0,
                "static_defense": 5.0,
                "shield_batteries": 0.0,
                "unit_shares_pct": {top_unit_1218: 60.0, "Liberator": 40.0},
            },
        },
        "milestones": {
            "at_2base": {"sec": nat_sec, "workers": 19.0, "bases": 2.0, "active_gases": 1.0, "army_value": 100.0, "minerals_bank": 50.0, "gas_bank": 40.0},
            "at_3base": {"sec": sec_3base, "workers": 40.0, "bases": 3.0, "active_gases": 2.0, "army_value": 900.0, "minerals_bank": 120.0, "gas_bank": 80.0},
            "at_180_supply": {"sec": 690.0, "workers": 72.0, "bases": 4.0, "active_gases": 7.0, "army_value": 5800.0, "minerals_bank": 350.0, "gas_bank": 220.0},
            "at_depleted_main": {"sec": 640.0, "workers": 68.0, "bases": 4.0, "active_gases": 6.0, "army_value": 5100.0, "minerals_bank": 400.0, "gas_bank": 200.0},
        },
    }


class TestProStratifiedAudit(unittest.TestCase):
    def test_strategy_archetype_classification_separates_strategies(self) -> None:
        self.assertEqual(
            PSA.classify_strategy_archetype("Terran", Counter({"Marine": 20, "SiegeTank": 3}), Counter({"Barracks": 5, "Factory": 1}), {"Stimpack"}, 100.0),
            "Bio-Tank-Mine",
        )
        self.assertEqual(
            PSA.classify_strategy_archetype("Terran", Counter({"Hellion": 12, "Cyclone": 6, "SiegeTank": 4}), Counter({"Barracks": 1, "Factory": 3}), set(), 105.0),
            "Mech",
        )
        self.assertEqual(
            PSA.classify_strategy_archetype("Terran", Counter({"Marine": 8, "Raven": 1, "SiegeTank": 2}), Counter({"Barracks": 1, "Factory": 1, "Starport": 1}), set(), 130.0),
            "1-1-1-Raven-Tank",
        )
        self.assertEqual(
            PSA.classify_strategy_archetype("Protoss", Counter({"Oracle": 2, "Stalker": 4}), Counter({"Stargate": 1}), {"WarpGateResearch"}, 95.0),
            "Stargate",
        )
        self.assertEqual(
            PSA.classify_strategy_archetype("Protoss", Counter({"Adept": 12}), Counter({"TwilightCouncil": 1}), {"AdeptPiercingAttack"}, 100.0),
            "Twilight-Adept",
        )
        self.assertEqual(
            PSA.classify_strategy_archetype("Protoss", Counter({"Stalker": 8}), Counter({"Gateway": 2}), set(), 260.0),
            "1-Base-Pressure",
        )
        self.assertEqual(
            PSA.classify_strategy_archetype("Zerg", Counter({"Zergling": 40, "Baneling": 10, "Hydralisk": 12}), Counter({"BanelingNest": 1, "HydraliskDen": 1}), {"zerglingmovementspeed"}, 48.0),
            "Ling-Bane-Hydra",
        )
        self.assertEqual(
            PSA.classify_strategy_archetype("Zerg", Counter({"Roach": 16, "Ravager": 4}), Counter({"RoachWarren": 1}), {"GlialReconstitution"}, 50.0),
            "Roach-Ravager",
        )

    def test_stratified_matching_never_pools_disparate_own_strategies(self) -> None:
        # 3 pro TvZ Bio-Tank-Mine vs Ling-Bane-Hydra games (workers 52, army 1800, 4-8m Hellion)
        # 3 pro TvZ Mech vs Roach-Ravager games (workers 60, army 3200, 4-8m Cyclone)
        pro_rows = [
            _fake_row(f"bio_{i}.SC2Replay", "TvZ", "Bio-Tank-Mine", "Ling-Bane-Hydra", w48_workers=52.0, w48_army=1800.0, top_unit_48="Hellion")
            for i in range(3)
        ] + [
            _fake_row(f"mech_{i}.SC2Replay", "TvZ", "Mech", "Roach-Ravager", w48_workers=60.0, w48_army=3200.0, top_unit_48="Cyclone")
            for i in range(3)
        ]
        pro_bench = PSA.summarize_stratified_pro_rows(pro_rows, pro_replays_parsed=6)
        self.assertEqual(pro_bench["progression_windows"], ["0-4m", "4-8m", "8-12m", "12-18m", "18m+"])
        self.assertEqual(pro_bench["state_milestones"], ["at_2base", "at_3base", "at_180_supply", "at_depleted_main"])

        # Bot Bio-Tank-Mine vs Ling-Bane-Hydra must match exact Bio-Tank-Mine cluster (1800 army, NOT pooled 2500!)
        bot_exact = _fake_row("bot_bio.SC2Replay", "TvZ", "Bio-Tank-Mine", "Ling-Bane-Hydra", w48_workers=46.0, w48_army=1500.0)
        # Bot Bio-Tank-Mine vs Spire-Muta (0 exact pro games) falls back strictly to Bio-Tank-Mine|vs|any (NEVER Mech!)
        bot_fb = _fake_row("bot_bio_muta.SC2Replay", "TvZ", "Bio-Tank-Mine", "Spire-Muta", w48_workers=45.0, w48_army=1400.0)

        cmp_res = PSA.compare_bot_vs_stratified_pro([bot_exact, bot_fb], pro_bench, min_exact_n=3)
        self.assertEqual(cmp_res["exact_cluster_matches"], 1)
        self.assertEqual(cmp_res["own_strategy_fallback_matches"], 1)
        by_opp = {c["opp_strategy"]: c for c in cmp_res["comparisons"]}
        self.assertEqual(by_opp["Ling-Bane-Hydra"]["match_level"], "exact")
        self.assertAlmostEqual(by_opp["Ling-Bane-Hydra"]["windows"]["4-8m"]["army_value"]["pro_median"], 1800.0, places=1)
        self.assertAlmostEqual(by_opp["Ling-Bane-Hydra"]["windows"]["4-8m"]["army_value"]["delta"], -300.0, places=1)
        self.assertIn("Hellion", by_opp["Ling-Bane-Hydra"]["windows"]["4-8m"]["pro_top_units"])
        self.assertNotIn("Cyclone", by_opp["Ling-Bane-Hydra"]["windows"]["4-8m"]["pro_top_units"])
        self.assertEqual(by_opp["Spire-Muta"]["match_level"], "own_strategy")
        self.assertAlmostEqual(by_opp["Spire-Muta"]["windows"]["4-8m"]["army_value"]["pro_median"], 1800.0, places=1)

        md = PSA.render_stratified_markdown(pro_bench, cmp_res)
        self.assertIn("Strategy- & Progression-Stratified Pro Benchmark Report", md)
        self.assertIn("12-18m", md)
        self.assertIn("18m+", md)
        self.assertIn("at_180_supply", md)
        self.assertIn("at_depleted_main", md)
        self.assertTrue(all(ord(ch) <= 127 for ch in md))

    def test_leakage_guard_rejects_test_reserved_and_hsc28(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tdir = Path(tmp)
            fake_rep = tdir / "ok.SC2Replay"
            fake_rep.write_bytes(b"")
            ec_p = tdir / "ec.json"
            ec_p.write_text(json.dumps({"scenarios": [{"origin_match_id": "sha_reserved"}]}))
            man_p = tdir / "pro.jsonl"
            rows = [
                {"sha": "sha_test", "split": "test", "cohort": "Dallas2025", "year": 2025, "side": 1, "race": "Terran", "path": str(fake_rep)},
                {"sha": "sha_reserved", "split": "train", "cohort": "Dallas2025", "year": 2025, "side": 1, "race": "Terran", "path": str(fake_rep)},
                {"sha": "sha_hsc28", "split": "validation", "cohort": "HSC28", "year": 2026, "side": 1, "race": "Protoss", "path": str(fake_rep)},
                {"sha": "sha_2026", "split": "train", "cohort": "Other2026", "year": 2026, "side": 1, "race": "Zerg", "path": str(fake_rep)},
            ]
            man_p.write_text("\n".join(json.dumps(r) for r in rows) + "\n")
            res = PSA.build_stratified_pro_benchmarks(
                man_p, expansion_contacts_path=ec_p, workers=1
            )
            self.assertEqual(res["pro_replays_parsed"], 0)
            self.assertEqual(res["leakage_audit"], {"test_origins": 0, "reserved_origins": 0, "hsc28_origins": 0, "year_2026_plus": 0})
            self.assertEqual(res["excluded_manifest_rows"]["non_train_val"], 1)
            self.assertEqual(res["excluded_manifest_rows"]["reserved"], 1)
            self.assertEqual(res["excluded_manifest_rows"]["hsc28_or_2026"], 2)


if __name__ == "__main__":
    unittest.main()
