import copy
import unittest
from unittest.mock import patch

from tactical_advisor import fit
from tactical_advisor_drills import assess, score


def actors(row, front, side, tick):
    n = front["offset"]
    if side == 1:
        return {}, {n + 1: ("marine", n, 0)}
    return {}, {n + 2: ("zealot", n + 2, 0), n + 3: ("zealot", n + 5, 0)}


@patch("tactical_advisor_drills.actors", actors)
class DrillForecasts(unittest.TestCase):
    def setUp(self):
        self.clip = {"start": 10, "end": 300, "name": "drill", "sha": "test"}
        self.fights = [{"offset": 0}, {"offset": 40}]
        self.row = {"start_loop": 10, "concurrent": {"fights": self.fights}}
        self.data = {
            "units": {
                k: [s, 1, name, 0, 0, None, []]
                for f in self.fights
                for s in (1, 2)
                for k, (name, *_) in actors(None, f, s, 10)[1].items()
            },
            "events": [[100, "kill", 2, 2, 1], [101, "kill", 2, 42, 41]],
        }

    def test_parallel_orders_and_kills_stay_local(self):
        orders = [
            (11, 1, [1, 41], "move", None, (80, 80)),
            (12, 1, [41], "target", 2, None),
            (13, 1, [1], "target", 2, None),
            (14, 1, [41], "target", 43, None),
        ]
        rows, misses = assess(self.clip, self.row, self.data, orders)
        self.assertFalse(misses)
        self.assertEqual([r["front"] for r in rows], [1, 2])
        self.assertEqual([r["y"]["loss"] for r in rows], [True, False])
        self.assertEqual([r["y"]["nearest"] for r in rows], [True, False])
        self.assertNotIn("move_away", rows[0]["y"])
        weights = fit([])
        before = copy.deepcopy(weights)
        metrics = score(rows, weights)
        self.assertEqual(metrics["loss"]["brier"], 0.25)
        self.assertEqual(metrics["loss"]["games"], 1)
        self.assertEqual(weights, before)

    def test_short_front_and_missing_commands(self):
        self.fights[0]["end_loop"] = 89
        self.fights[1]["end_loop"] = 90
        rows, misses = assess(self.clip, self.row, self.data, None)
        self.assertEqual(misses, {"short": 1})
        self.assertEqual(rows[0]["y"], {"loss": False})

    def test_duplicate_and_mismatched_tags(self):
        self.data["units"][41][0] = 2
        _, misses = assess(self.clip, self.row, self.data, [])
        self.assertEqual(misses, {"tag_mismatch": 1})
        self.fights[1]["offset"] = 0
        rows, misses = assess(self.clip, self.row, self.data, [])
        self.assertFalse(rows)
        self.assertEqual(misses, {"duplicate_tag": 2})
