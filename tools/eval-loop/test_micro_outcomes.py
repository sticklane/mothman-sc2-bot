"""Check common outcome, setup and receipt cohorts for three-arm summaries."""

from collections import Counter
from unittest import TestCase

from micro_outcomes import ARMS, summarize


def run(name, race="Protoss", weighted=None, setup="same", mineral=100, workers=3):
    return {
        "row": {"race": race, "workers_lost": workers},
        "outcome": {
            "map": "Arena.SC2Map",
            "replay_sha256": name,
            "result": "econ_pass",
            "minerals_gathered": mineral,
            "credited_losses": {
                "friendly": {
                    "known_value": 200,
                    "worker_losses": 2,
                    "losses": {"Probe": 2},
                },
                "foe": {"known_value": 350, "worker_losses": 1, "losses": {"SCV": 1}},
            },
            "replacement_cost_advantage": 150,
            "lines": {
                "main": {
                    "mining_uptime_pct": 75,
                    "workers_lost": 1,
                    "hall": [{"state": "grounded"}],
                },
                "natural": {
                    "mining_uptime_pct": 50,
                    "workers_lost": 2,
                    "hall": [{"state": "destroyed"}],
                },
            },
        },
        "receipts": Counter(weighted) if weighted is not None else None,
        "setup": setup,
    }


class OutcomesTest(TestCase):
    def test_shared_valid_outcomes_exclude_missing_invalid_and_inconsistent(self):
        arms = {name: {("PvT", 1): run(name)} for name in ARMS}
        arms["baseline"]["PvP", 3] = run("baseline-extra")
        arms["frozen"]["PvP", 3] = run("frozen-extra")
        arms["updated"]["ZvZ", 7] = run("only-updated", race="Zerg")
        for name in ARMS:
            arms[name]["changed-fixture", 1] = run(name + "-changed")
        arms["frozen"]["changed-fixture", 1]["row"]["p2_spec"] = "different"
        invalid = {name: {} for name in ARMS}
        invalid["updated"]["PvP", 3] = {"error": "missed attack"}
        data = summarize(arms, invalid, {})
        self.assertEqual(data["overall"]["common_valid_scenarios"], ["PvT@1"])
        self.assertEqual(
            data["by_defender_roster"]["unknown"]["common_valid_scenarios"], ["PvT@1"]
        )
        self.assertEqual(data["by_race"]["Zerg"]["common_valid_scenarios"], [])
        self.assertEqual(data["missing"]["baseline"], ["ZvZ@7"])
        self.assertEqual(data["missing"]["updated"], [])
        self.assertEqual(data["inconsistent_fixtures"], ["changed-fixture@1"])
        self.assertEqual(data["invalid"]["updated"]["PvP@3"]["error"], "missed attack")

    def test_defender_rosters_count_each_release_once_across_both_lines(self):
        arms = {name: {} for name in ARMS}
        for name in ARMS:
            for seed, counts in enumerate(
                [
                    {"probe": 20, "pylon": 1, "stalker": 4},
                    {"probe": 28, "stalker": 7},
                    {"probe": 28, "zealot": 2, "stalker": 4},
                    {"probe": 28, "shield-battery": 1},
                    {"probe": 28, "adept": 2},
                ]
            ):
                trial = run(f"{name}-{seed}", workers=seed)
                trial["row"]["p1_start_types"] = counts
                arms[name]["PvT", seed] = trial
        arms["updated"]["PvT", 4]["row"]["p1_start_types"] = {"probe": 28}
        arms["updated"]["PvT", 1]["setup"] = None
        snapshot = arms["frozen"]["PvT", 2]["row"]
        del snapshot["p1_start_types"]
        snapshot["fight_snapshots"] = {
            "start": {
                "p1": [{"type": kind} for kind in ("probe", "stalker", "zealot")],
                "p2": [{"type": "marine"}],
            }
        }
        report = summarize(arms, {name: {} for name in ARMS}, {})
        groups = report["by_defender_roster"]
        self.assertEqual(
            set(groups), {"stalker", "stalker + zealot", "no guards", "inconsistent"}
        )
        self.assertCountEqual(
            [
                key
                for group in groups.values()
                for key in group["common_valid_scenarios"]
            ],
            report["overall"]["common_valid_scenarios"],
        )
        self.assertEqual(groups["stalker"]["matched_recorded_setups"]["all_three"], 1)
        self.assertEqual(groups["stalker"]["totals"]["baseline"]["worker_losses"], 1)
        mixed = groups["stalker + zealot"]
        self.assertEqual(mixed["common_valid_scenarios"], ["PvT@2"])
        self.assertIs(type(mixed["totals"]["updated"]["economy_passes"]), int)
        self.assertEqual(mixed["totals"]["updated"]["credited_trade"], 150)
        self.assertEqual(mixed["totals"]["updated"]["minerals_gathered"], 100)
        self.assertEqual(
            mixed["totals"]["updated"]["hall_outcomes"]["natural"], {"destroyed": 1}
        )

    def test_weighted_commands_use_only_shared_receipt_coverage(self):
        arms = {
            name: {
                ("PvT", 1): run(name, weighted={"target": 0.25, "attack": 0.75}),
                ("PvT", 2): run(name + "-2", weighted={"target": 8}),
            }
            for name in ARMS
        }
        arms["updated"]["PvT", 2]["receipts"] = None
        out = summarize(arms, {name: {} for name in ARMS}, {})["overall"]
        self.assertEqual(out["common_valid_scenarios"], ["PvT@1", "PvT@2"])
        self.assertEqual(out["common_receipt_scenarios"], ["PvT@1"])
        self.assertEqual(
            out["accepted_command_distribution"]["baseline"]["weighted_commands"], 1
        )
        self.assertEqual(
            out["accepted_command_distribution"]["baseline"]["pct"]["target"], 25
        )

    def test_exact_match_counts_reject_shared_replays_and_missing_setups(self):
        arms = {
            name: {
                ("PvT", 1): run(name),
                ("PvT", 2): run(name + "-2"),
                ("PvT", 3): run(name + "-3"),
            }
            for name in ARMS
        }
        arms["updated"]["PvT", 2]["outcome"]["replay_sha256"] = "baseline-2"
        arms["frozen"]["PvT", 3]["setup"] = None
        pairs = summarize(arms, {name: {} for name in ARMS}, {})["overall"][
            "matched_recorded_setups"
        ]
        self.assertEqual(
            pairs,
            {
                "baseline_vs_frozen": 2,
                "baseline_vs_updated": 2,
                "frozen_vs_updated": 2,
                "all_three": 1,
            },
        )

    def test_reversed_starts_and_different_opponents_are_not_comparable(self):
        arms = {arm: {("a", 1): run(arm), ("b", 2): run(arm)} for arm in ARMS}
        empty = {arm: {} for arm in ARMS}
        for arm in ARMS:
            for row in arms[arm].values():
                row["row"].update(p1_start_xy=[4, 8], rival_sha256="same")
        arms["updated"]["a", 1]["row"]["p1_start_xy"] = [8, 4]
        arms["baseline"]["b", 2]["row"]["rival_sha256"] = "other"
        result = summarize(arms, empty, empty)
        self.assertEqual(result["inconsistent_fixtures"], ["a@1", "b@2"])
        self.assertEqual(result["overall"]["common_valid_scenarios"], [])

    def test_army_exchange_requires_complete_windows_for_all_arms(self):
        arms = {arm: {("a", 1): run(arm), ("b", 2): run(arm)} for arm in ARMS}
        empty = {arm: {} for arm in ARMS}
        for arm in ARMS:
            for row in arms[arm].values():
                row["outcome"]["army_exchange"] = {
                    "score": 5,
                    "at_5s": 50,
                    "at_10s": 0,
                    "at_end": -50,
                }
        arms["updated"]["b", 2]["outcome"]["army_exchange"] = None
        result = summarize(arms, empty, empty)
        self.assertEqual(result["overall"]["common_combat_scenarios"], ["a@1"])
        self.assertEqual(
            result["overall"]["army_exchange_totals"]["baseline"]["score"], 5
        )
        self.assertIsNone(result["by_race"]["Zerg"]["army_exchange_totals"])
        roster = result["by_defender_roster"]["unknown"]
        self.assertEqual(roster["common_combat_scenarios"], ["a@1"])
        self.assertEqual(roster["army_exchange_totals"]["baseline"]["score"], 5)

    def test_trade_does_not_charge_credited_worker_losses_twice(self):
        arms = {name: {("PvT", 1): run(name)} for name in ARMS}
        baseline = summarize(arms, {name: {} for name in ARMS}, {})["overall"][
            "outcomes"
        ]["baseline"]
        self.assertEqual(baseline["totals"]["worker_losses"], 3)
        self.assertEqual(
            baseline["totals"]["credited_trade_after_all_friendly_worker_costs"], 100
        )
        self.assertEqual(
            baseline["totals"]["credited_trade_excluding_both_worker_costs"], 200
        )
        self.assertEqual(baseline["lines"]["main"]["mean_mining_uptime_pct"], 75)
        self.assertEqual(
            baseline["lines"]["natural"]["hall_outcomes"], {"destroyed": 1}
        )
