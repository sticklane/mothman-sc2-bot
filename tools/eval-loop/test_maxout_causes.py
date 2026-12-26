import json
import tempfile
import unittest
from pathlib import Path

from maxout_causes import report
from maxout_review import production_readiness
from test_maxout_review import host


def fixture():
    game = host(
        {"used": 15},
        {"cap": 23},
        {"cap": 23},
        {"cap": 23},
        {"cap": 23},
        {"cap": 23},
        {"used": 23, "cap": 23, "worker_slots": 1},
        {"used": 23, "cap": 23},
        {"cap": 31},
    )
    game.update(race="Terran", seed=100)
    for frame in game["checkpoints"]:
        frame["minerals"] = 250
    game["mineral_ledger"] = [
        [0, 130, 0],
        [4, 125, 0],
        [8, 125, 0],
        [12, 125, 75],
        [16, 0, 0],
        [20, 125, 0],
        [24, 250, 0],
        [28, 250, 0],
    ]
    orders = [
        (0, 321, [1]),
        (4, 318, [2]),
        (8, 318, [3]),
        (12, 524, [4, 5]),
        (16, 322, [6]),
        (20, 319, [7]),
    ]
    game["purchases"] = [
        {"tick": tick, "ability": ability, "actors": actors, "result": 1}
        for tick, ability, actors in orders
    ]
    metadata = {
        "id": "test",
        "race": "Terran",
        "profile": "T",
        "opponent": "Zerg",
        "policy": {},
    }
    hashes = {"binary_sha256": "binary", "map_sha256": "map", "replay_sha256": "replay"}
    case = dict(
        metadata,
        **hashes,
        seed=game["seed"],
        end_tick=game["end_tick"],
        production_readiness=production_readiness(game),
        later_supply=[
            {
                "start": 24,
                "end": 32,
                "loops": 8,
                "cap": 23,
                "order": 20,
                "deadline": 12,
                "source": "SupplyDepot",
                "funding": {"cost": 125, "margin": -125, "tightest_tick": 16},
            },
        ],
    )
    trace = dict(case=metadata, host=game, **hashes)
    return case, trace


class MaxoutCausesTest(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.path = Path(self.directory.name) / "matrix.json"
        self.case, self.trace = fixture()

    def run_report(self):
        self.path.write_text(json.dumps([self.case]))
        self.path.with_name("test.json").write_text(json.dumps(self.trace))
        return report(self.path)

    def test_counts_ready_exposure_once_per_span_and_ability(self):
        # 321 is 5 minerals short, 524 has multiple actors and 322 is too late.
        # Two separate 318 receipts can each cover the 125-mineral shortfall.
        self.assertEqual(
            self.run_report(),
            [
                {
                    "race": "Terran",
                    "cap": 23,
                    "capped": 8,
                    "ready": 4,
                    "ready_cases": 1,
                    "ready_spans": 1,
                    "credit_ready": 4,
                    "abilities": [(318, 4)],
                },
            ],
        )

    def test_excludes_ambiguous_credits_but_ignores_rejected_receipts(self):
        purchases = self.trace["host"]["purchases"]
        purchases.append({"tick": 4, "ability": 560, "actors": [9], "result": 1})
        purchases.append({"tick": 8, "ability": 560, "actors": [10], "result": 2})
        self.assertEqual(self.run_report()[0]["abilities"], [(318, 4)])
        purchases[-1]["result"] = 1
        (row,) = self.run_report()
        self.assertEqual(row["abilities"], [])
        self.assertEqual(row["credit_ready"], 0)

    def test_previous_provider_cannot_pay_for_the_next_one(self):
        for order in self.trace["host"]["purchases"]:
            if order["ability"] == 318:
                order["ability"] = 319
        self.assertEqual(self.run_report()[0]["credit_ready"], 0)

    def test_checks_cap_intervals_and_provider_attribution(self):
        span = self.case["later_supply"][0]
        span["cap"] = 22
        with self.assertRaisesRegex(ValueError, "later supply intervals"):
            self.run_report()
        span["cap"] = 23
        self.trace["host"]["purchases"][-1]["ability"] = 321
        with self.assertRaisesRegex(ValueError, "provider funding"):
            self.run_report()

    def test_keeps_cap_exposure_when_provider_funding_is_unattributed(self):
        del self.case["later_supply"][0]["funding"]
        (row,) = self.run_report()
        self.assertEqual((row["ready"], row["credit_ready"]), (4, 0))
