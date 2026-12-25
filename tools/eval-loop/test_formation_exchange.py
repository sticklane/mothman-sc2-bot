import json
import tempfile
import unittest
from copy import deepcopy
from pathlib import Path
from unittest.mock import patch

from formation_exchange import analyze, by_source, exchange, observe, study_pairs


class ExchangeTest(unittest.TestCase):
    def setUp(self):
        self.front = {
            "orders": [[4, 23, [1, 2], 99, False]],
            "samples": [
                [4, [[1, 0, 0, 45, 0, None], [2, 1, 0, 45, 0, None]], []],
                [8, [[1, 0, 0, 25, 8, None], [2, 1, 0, 45, 8, None]], []],
                [12, [[1, 0, 0, 20, 4, None], [2, 1, 0, 45, 4, None]], []],
            ],
            "death_ticks": {},
        }

    def test_isolate_changed_actor_and_measure_same_tick_across_sites(self):
        self.front["samples"][0][1][0][-2:] = [2.8, [23, 99, None]]
        other = deepcopy(self.front)
        other["orders"] = [[4, 23, [2], 99, False], [4, 16, [1], [-1, 0], False]]
        other["samples"][1][1][0][4] = 0
        other["samples"][2][1].pop(0)
        other["death_ticks"] = {"1": 12}
        later = deepcopy(self.front)
        later["orders"].append([8, 23, [2], 100, False])
        trace = exchange([self.front] * 3, [other, later, other], 8)
        self.assertEqual(trace["tick"], 4)
        self.assertEqual([s["site"] for s in trace["sites"]], [1, 3])
        first = trace["sites"][0]
        self.assertEqual(first["actors"][0]["observed_order"], [23, 99, None])
        self.assertEqual(first["actors"][0]["cooldown"], 2.8)
        self.assertEqual([actor["tag"] for actor in first["actors"]], [1])
        self.assertEqual(
            first["defend"], {"cooldown_rises": 1, "deaths": 0, "hp_change": -25}
        )
        self.assertEqual(
            first["policy"], {"cooldown_rises": 0, "deaths": 1, "hp_change": -45}
        )

    def test_visibility_gap_and_short_horizon_are_unknown(self):
        self.front["samples"][1][1].pop(0)
        self.assertIsNone(observe(self.front, {1}, 4, 12))
        self.assertIsNone(observe(self.front, {2}, 4, 16))

    def test_group_order_only_and_queued_replacements(self):
        other = deepcopy(self.front)
        self.assertIsNone(exchange([self.front], [other], 8))
        other["orders"] = [[4, 23, [2], 99, False], [4, 23, [1], 99, False]]
        self.assertEqual(exchange([self.front], [other], 8)["sites"][0]["actors"], [])
        other["orders"][0][-1] = True
        self.assertEqual(
            exchange([self.front], [other], 8)["sites"][0]["actors"][0]["tag"], 2
        )

    def test_repeated_formations_count_as_one_replay(self):
        summary = by_source(
            [
                {"key": "a", "trade": -25},
                {"key": "a", "trade": 125},
                {"key": "b", "trade": 0},
            ]
        )
        self.assertEqual(len(summary), 2)
        self.assertEqual(
            summary["a"], {"pairs": 2, "mean": 50, "minimum": -25, "maximum": 125}
        )


class StudyPairTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.old, self.new = [Path(temp.name) / n for n in ["old", "new"]]
        for path in (self.old, self.new):
            path.write_text(
                json.dumps({"config": {"binary_sha256": path.name, "seed": 1}})
            )
        self.fixture = {"key": "a", "side": 1, "tick": 240}
        self.cfg = {"alternative": "split"}
        self.trial = {"defend": {"history": [0]}, "split": {"fronts": []}}
        self.entry = (
            self.fixture,
            self.trial,
            self.cfg,
            {"score": 0, "totals": {"guard_deaths": 0}},
        )

    def test_check_same_settings(self):
        self.old.write_text(json.dumps({"config": {"seed": 2}}))
        with self.assertRaisesRegex(ValueError, "settings"):
            list(study_pairs(self.new, self.old, []))

    @patch("formation_exchange.verified_trials")
    def test_reject_control_drift_and_report_unmatched_fixtures(self, verified):
        changed = deepcopy(self.entry)
        changed[1]["defend"]["history"] = [1]
        verified.side_effect = [[self.entry], [changed]]
        with self.assertRaisesRegex(ValueError, "control history"):
            list(study_pairs(self.new, self.old, []))
        changed[0]["tick"] = 244
        verified.side_effect = [[self.entry], [changed]]
        errors = []
        self.assertEqual(list(study_pairs(self.new, self.old, errors)), [])
        self.assertEqual(len(errors), 2)

    @patch("formation_exchange.check_prefix")
    @patch("formation_exchange.exchange", return_value={"tick": 4, "sites": []})
    @patch("formation_exchange.net_trade", side_effect=[20, 50])
    @patch("formation_exchange.verified_trials")
    def test_measure_relative_to_previous_arm_and_verify_prefix(
        self, verified, trade, first, prefix
    ):
        old = deepcopy(self.entry)
        old[3]["totals"]["guard_deaths"] = 2
        verified.side_effect = [[old], [self.entry]]
        prefix.return_value = {"coverage": "player_history"}
        report = analyze(self.new, 24, self.old)
        prefix.assert_called_once()
        self.assertEqual(report["summary"]["trade"], -30)
        self.assertEqual(report["summary"]["defenders_saved"], 2)
        self.assertEqual(report["summary"]["worse"], 1)
