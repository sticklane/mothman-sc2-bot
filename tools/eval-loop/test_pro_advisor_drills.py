import unittest
from pathlib import Path
from unittest.mock import patch

from pro_advisor_drills import movement


class StudyMotion(unittest.TestCase):
    def setUp(self):
        self.run = {
            "replay_sha256": "abc",
            "end_tick": 480,
            "study": {"frames": [{"tick": t} for t in range(0, 481, 4)]},
        }
        self.model = {"train_games": [], "contact": True}

    def score(self):
        return movement(Path("test.json"), self.run, self.model)

    def test_reject_overlap_and_incomplete_logging(self):
        self.model["train_games"] = ["abc"]
        with self.assertRaisesRegex(ValueError, "Training replay"):
            self.score()
        self.model["train_games"] = []
        self.run["study"]["frames"].pop(10)
        with self.assertRaisesRegex(ValueError, "whole trial"):
            self.score()

    @patch("map_orders.drill", return_value=[])
    def test_no_positions_yield_no_score(self, _):
        self.assertIsNone(self.score()["scores"])

    @patch("motion_advisor.infer")
    @patch("map_orders.drill")
    def test_separate_order_and_arrival_denominators(self, drill, infer):
        context = ("ZvP", "roach", 0, 240, 1, 6)
        contact = ("zealot", 2, 0, 1)
        features = {"contact": contact, "location": "home left"}
        vector = [0] * 9
        drill.return_value = [
            ((*context, tick, "move", None, True, {**features, **labels}), vector)
            for tick, labels in (
                (260, {"order": "target"}),
                (None, {"arrival": "own base 2", "movement": "cross"}),
                (None, {}),
            )
        ]
        infer.return_value = ([("attack", "home left"), ("move", "own base 2")], None)
        report = self.score()
        rows = infer.call_args.args[1]
        self.assertEqual(len(rows), 2)
        self.assertEqual(rows[0][:4], rows[1][:4])
        self.assertEqual(rows[0][2][5:9], contact)
        self.assertEqual(report["scores"]["order"], {"correct": 0, "samples": 1})
        self.assertEqual(report["scores"]["arrival"]["crossed_correct"], 1)
        self.assertEqual(report["scores"]["arrival"]["samples"], 1)
        self.assertIsNone(report["samples"][0]["arrival"])
        self.assertEqual(report["by_unit"]["roach"]["games"], 1)
        self.assertEqual(report["by_unit"]["roach"]["order"]["samples"], 1)

    @patch("motion_advisor.infer", return_value=([("move", "home left")], None))
    @patch("map_orders.drill")
    def test_cutoff_masks_only_the_incomplete_forecast(self, drill, infer):
        labels = {
            "location": "home left",
            "order": "target",
            "arrival": "own base 2",
            "contact": ("roach", 2, 0, 1),
        }
        drill.return_value = [
            (("ZvZ", "roach", 0, 240, 1, 6, 260, "move", None, True, labels), [0] * 9)
        ]

        def forecast(at):
            return movement(Path("test.json"), self.run, self.model, until=at)

        self.assertIsNone(forecast(329)["scores"])
        self.assertEqual(forecast(330)["scores"]["order"]["samples"], 1)
        self.assertEqual(forecast(479)["scores"]["arrival"]["samples"], 0)
        self.assertEqual(forecast(480)["scores"]["arrival"]["samples"], 1)
