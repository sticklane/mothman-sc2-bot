import json
import unittest
from importlib.util import find_spec

from duel_advisor import command_pair, displacement, freeze, spatial, spatial_scores
from map_orders import motion, records
from motion_advisor import drill_rows, fit, metrics, predict, split_pro


class MotionTest(unittest.TestCase):
    def test_rotate_and_translate(self):
        sites = {1: [(0, (0, 0))], 2: [(0, (100, 0))]}
        a = motion((20, 15), (15, 10), (70, 30), 1, sites)
        self.assertEqual(a, motion((80, -15), (85, -10), (30, -30), 2, sites))
        rotated = {1: [(0, (5, 10))], 2: [(0, (5, 110))]}
        self.assertEqual(a, motion((-10, 30), (-5, 25), (-25, 80), 1, rotated))
        self.assertEqual(
            motion((0, 0), None, None, 1, sites)[2:8], (False, 0, 0, False, 0, 0)
        )

    def test_future_orders_and_positions_are_labels_only(self):
        units = {
            1: [1, 0, "Nexus", 0, 0, None, []],
            2: [2, 0, "Hatchery", 100, 0, None, []],
            3: [1, 0, "Zealot", 10, 10, None, []],
        }

        def row(end):
            data = {
                "units": units,
                "positions": [(0, 3, 20, 1), (240, 3, 30, 1), (480, 3, end, 1)],
            }
            orders = [
                (200, 1, [3], "move", None, (40, 1)),
                (270, 1, [3], "attack", None, (end, 1)),
            ]
            return next(
                r
                for r in records(data, orders, 1, 500, "PvZ", with_motion=True)
                if r[0][3] == 240
            )

        (a, x), (b, y) = row(90), row(30)
        self.assertNotEqual(a[-1]["arrival"], b[-1]["arrival"])
        self.assertEqual(x, y)
        self.assertEqual((x[3], x[6]), (0.1, 0.1))
        self.assertEqual(
            command_pair([(9, "move", [1, 2]), (10, "attack", [4, 5])], 10)[0][2],
            [1, 2],
        )
        self.assertEqual(displacement((0, 0), (1, 0), "a", "a"), "stationary sample")
        self.assertEqual(displacement((0, 0), (1, 0), "a", "b"), "cross")

    def test_point_order_conditions_destination_only(self):
        model = freeze(
            [
                ["order", ["TvZ", 0], {"move": 2}, 2],
                [
                    "order",
                    ["TvZ", "marine", "middle", "unknown", False],
                    {"move": 6},
                    6,
                ],
                ["destination", ["TvZ", 1, "move"], {"A": 1}, 1],
                ["destination", ["TvZ", 2, "attack"], {"B": 99}, 9],
                [
                    "destination",
                    ["TvZ", "marine", "middle center", "unknown", None, "move"],
                    {"A": 9},
                    5,
                ],
                ["arrival", ["TvZ", 1], {"B": 9}, 9],
                [
                    "arrival",
                    ["TvZ", "marine", "middle center", "unknown", None],
                    {"A": 99},
                    4,
                ],
            ]
        )
        context = ("TvZ", "marine", "middle center", "unknown", False)
        row = spatial(model, context, None, "move", "A", ("B", "cross"))
        self.assertIsNone(row["arrival"]["forecast"])
        self.assertEqual(row["destination"]["forecast"]["baseline"], "A")
        stats = spatial_scores([{"zone": "B", "spatial": row}])
        self.assertEqual(stats["destination"]["crossed_correct"], 1)
        self.assertEqual(stats["arrival"]["scored"], 0)
        self.assertEqual(spatial(model, context, None, None, None, None), {})

    def test_splits_and_denominators(self):
        with self.assertRaises(ValueError):
            split_pro([("train", "x"), ("validation", "x")])
        with self.assertRaises(ValueError):
            split_pro([("drill", "y")])
        with self.assertRaises(ValueError):
            list(drill_rows([{"replay": "x", "samples": []}] * 2))
        rows = [
            ("drill", "x", ("a",), [], None, "b"),
            ("drill", "x", ("a",), [], "move", None),
        ]
        scores = metrics(rows, [("attack", "b"), ("move", "a")])
        self.assertEqual(scores["order"], {"samples": 1, "correct": 1})
        self.assertEqual(scores["arrival"]["crossed_correct"], 1)

    @unittest.skipUnless(find_spec("torch"), "optional training dependency")
    def test_frozen_predictions_ignore_labels(self):
        row = ("train", "x", ("marine", "home center"), [0.0] * 9)
        rows = [
            (*row, "move", None),
            (*row, None, "far center"),
            (*row, "attack", "home center"),
        ]
        model = json.loads(json.dumps(fit(rows)))
        guesses = predict(model, rows)
        self.assertEqual(len(set(guesses)), 1)
