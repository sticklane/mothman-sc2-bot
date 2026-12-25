import unittest
from unittest.mock import patch

from build_paths import BuildPaths, bucket, difference, distance, steps
from situations import WINDOW


def start():
    return {
        "tick": 2 * WINDOW,
        "prefix": [("Pylon",)],
        "anchor": ("Gateway",),
        "stock": {"Nexus": 1, "Gateway": 1, "pending Gateway": 1, "Pylon": 1},
        "bases": 1,
        "opening": ("Gateway first", "Hatchery first"),
        "next": ("Assimilator",),
        "following": [],
    }


class TestBuildPaths(unittest.TestCase):
    def test_simultaneous_starts_and_future_blindness(self):
        game = {
            "buildings": [
                [0, 1, "Nexus", 0, 0, 0, None],
                [50, 1, "Pylon", 0, 0, 90, None],
                [100, 1, "Gateway", 0, 0, 150, None],
                [100, 1, "Assimilator", 0, 0, 150, None],
                [120, 2, "SpawningPool", 0, 0, 300, None],
                [130, 1, "Nexus", 0, 0, 400, None],
                [150, 1, "CreepTumor", 0, 0, 151, None],
            ]
        }
        with patch("build_paths.opening_at", return_value=("Gateway first", "Unknown")):
            a, b, c = steps(game, 1)
        self.assertEqual(a["next"], ("Assimilator", "Gateway"))
        self.assertEqual(a["following"], [("Nexus",)])
        self.assertEqual(b["anchor"], a["next"])
        self.assertEqual(b["prefix"], [("Pylon",)])
        self.assertEqual(b["bases"], 1)
        self.assertEqual(c["next"], ())
        other = dict(b, next=("Pylon",), following=[("Nexus",)])
        self.assertEqual(bucket("PvZ", b), bucket("PvZ", other))
        self.assertEqual(distance(b, other), 0)

    def test_order_can_drift_but_rush_and_matchup_remain_distinct(self):
        a = start()
        self.assertGreater(distance(a, dict(a, tick=4 * WINDOW)), 0)
        self.assertIsNone(distance(a, dict(a, tick=7 * WINDOW)))
        self.assertNotEqual(bucket("PvZ", a), bucket("PvT", a))
        for change in (
            {"bases": 2},
            {"anchor": ("Nexus",)},
            {"opening": ("Gateway first", "Pool by 0:30")},
            {"opening": ("Forward Gateway", "Hatchery first")},
        ):
            self.assertNotEqual(bucket("PvZ", a), bucket("PvZ", dict(a, **change)))

    def test_choose_distinct_replays_before_reading_next_start(self):
        model = BuildPaths()
        a = start()
        rows = model.rows[bucket("PvZ", a)]
        rows.extend((sha, side, 1, a) for sha in ["self", "b", "c"] for side in (1, 2))
        self.assertFalse(model.find("self", "PvZ", 2, a))
        rows.append(("d", 1, 1, dict(a, next=())))
        self.assertEqual(
            [r["sha"] for r in model.find("self", "PvZ", 2, a)], list("bcd")
        )
        for sha in "efg":
            rows.append((sha, 1, 2, dict(a, tick=3 * WINDOW)))
        self.assertEqual(
            [r["sha"] for r in model.find("self", "PvZ", 2, a)], list("efg")
        )
        self.assertEqual(
            [r["sha"] for r in model.find("self", "PvZ", 2, a, exclude_patch=True)],
            list("bcd"),
        )

    def test_majority_respects_previous_starts_and_copy_number(self):
        step = dict(start(), following=[("Gateway",), ("Nexus",)])
        first = {"next": ("Gateway",), "copy": 1}
        second = dict(first, copy=2)
        third = dict(first, copy=3)
        self.assertEqual(difference(step, [first] * 5)["status"], "Already started")
        self.assertEqual(difference(step, [second] * 5)["status"], "Started later")
        self.assertEqual(
            difference(step, [third] * 5)["status"], "Outside next three starts"
        )
        self.assertEqual(
            difference(start(), [third] * 5)["status"], "Incomplete sequence"
        )
        self.assertIsNone(difference(step, [first] * 3 + [second] * 2))
        self.assertIsNone(difference(step, [first] * 4))
        self.assertIsNone(
            difference(dict(step, next=("Gateway", "Pylon")), [second] * 5)
        )
