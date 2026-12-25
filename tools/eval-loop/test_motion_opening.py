import unittest
from unittest.mock import patch

from first_attack import checkpoints
from map_orders import click_direction, records
from motion_advisor import example
from motion_opening import forecast
from motion_opening_results import direction_vote, score, vote


class MotionOpeningTest(unittest.TestCase):
    def test_relative_click(self):
        self.assertEqual(click_direction((1, 2), (5, 2), [(0, 2), (3, 2)]), "back")
        self.assertEqual(click_direction((1, 2), (1, -2), [(1, 0)]), "forward")
        self.assertEqual(click_direction((1, 2), (1, 5), [(3, 2)]), "lateral")
        for enemies in ([], [(0, 0)], [(13, 0)]):
            self.assertIsNone(click_direction((0, 0), (1, 0), enemies))
        self.assertIsNone(click_direction((0, 0), [0, 0], [(3, 0)]))

    def test_click_is_only_a_label(self):
        data = {
            "units": {
                1: [1, 0, "Nexus", 0, 0, None, []],
                2: [2, 0, "Hatchery", 100, 0, None, []],
                3: [1, 0, "Stalker", 40, 10, None, []],
                4: [2, 0, "Roach", 45, 10, None, []],
            },
            "positions": [(240, 3, 40, 10), (240, 4, 45, 10)],
        }

        def sample(x):
            orders = [(260, 1, [3], "move", None, (x, 10))]
            row, vec = next(
                records(data, orders, 1, 340, "PvZ", with_motion=True, spawn_only=True)
            )
            return example("train", "sha", row, vec, contact=True)[:4], row[-1][
                "click_direction"
            ]

        a, b = sample(35), sample(48)
        self.assertEqual(a[0], b[0])
        self.assertEqual((a[1], b[1]), ("back", "forward"))

    def test_votes(self):
        self.assertEqual(vote([{"order": "move"}, {"order": "attack"}]), "abstain")
        self.assertEqual(vote([{"order": "blink"}]), "abstain")
        self.assertEqual(vote([{"order": "target"}]), "target")
        with patch(
            "motion_opening.infer",
            return_value=([("move", "far center")], [(0.4, 0.7)]),
        ):
            m = forecast(
                {"contact": True, "spawn_only": True},
                "PvZ",
                [(0, 0), (100, 0)],
                [(1, "stalker", (50, 0))],
                [("roach", (57, 0))],
            )
        self.assertEqual(m["arm"], "rank")
        self.assertEqual(vote(m["units"]), "move")
        with patch("motion_opening_results.predict", return_value=[("lateral",)]):
            self.assertEqual(
                direction_vote(
                    {},
                    {74: "stalker", 110: "roach"},
                    "PvZ",
                    m["spawns"],
                    [[1], [2], []],
                    {"1": [0, 0, 50, 0], "2": [0, 0, 57, 0]},
                ),
                "lateral",
            )

    def test_survivors_at_forecast_time_include_later_losses(self):
        self.assertEqual(max(checkpoints(True, True)), 480)
        self.assertEqual(max(checkpoints(True, False)), 240)
        self.assertEqual(max(checkpoints(False, False)), 160)
        end = {"lost": 1, "taken": 40, "net": None, "kills": 0}
        trial = {
            "groups": [[1, 2], [3], [4]],
            "checks": {"32": {"shots": 1}, "240": end, "480": dict(end, lost=2)},
            "frames": {"240": {"1": [10, 0, 50, 0]}},
            "deaths": {"1": 320, "2": 200},
        }
        units = [
            {"tag": i, "zone": "middle center", "arrival": "middle center"}
            for i in (1, 2)
        ]
        got = score(trial, {"units": units, "spawns": [(0, 0), (100, 0)]})
        self.assertEqual(
            (got["observed"], got["correct"], got["later_lost"]), (1, 1, 2)
        )
        self.assertEqual(got["unseen_enemy_end"], 1)
        self.assertEqual((got["wiped"], got["later_wiped"], got["cleared"]), (0, 1, 0))
