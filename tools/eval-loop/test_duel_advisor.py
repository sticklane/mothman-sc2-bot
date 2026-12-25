import unittest

from duel_advisor import forecast, freeze, history, score, window


class DuelAdvisorTest(unittest.TestCase):
    def test_command_on_observation_is_future(self):
        log = [
            (8, 23, 1, [1], [2, 3]),
            (9, 1, 1, [1], 6),
            (10, 16, 2, [1], [1, 2]),
            (10, 23, 1, [1, 2], 7),
            (10, 23, 1, [3], 6),
            (100, 1, 1, [3], [2, 3]),
        ]
        orders = history(log, lambda t: {7})
        self.assertEqual(window(orders[1], 10), ("attack", "target", 10))
        self.assertEqual(window(orders[2], 10), ("unknown", "target", 10))
        self.assertEqual(window(orders[3], 10), ("unknown", None, None))
        self.assertEqual(window(orders[3], 101), ("move", None, None))

    def test_pool_phases_and_reject_sparse_context(self):
        model = freeze(
            [
                ["order", ["TvZ", 0], {"move": 3}, 2],
                ["order", ["TvZ", 3], {"target": 7}, 8],
                ["order", ["TvZ", "marine", "middle", "move", True], {"attack": 10}, 5],
                [
                    "order",
                    ["TvZ", "marine", "middle", "move", False],
                    {"attack": 99},
                    4,
                ],
            ]
        )
        row = forecast(model, "TvZ", "marine", "middle left", "move", True)
        self.assertEqual((row["predicted"], row["baseline"]), ("attack", "target"))
        self.assertAlmostEqual(row["target_probability"], 0.35)
        self.assertIsNone(
            forecast(model, "TvZ", "marine", "middle right", "move", False)
        )

    def test_coverage_and_duplicates(self):
        game = {
            "replay": "a",
            "samples": [{"actual": None}, {"actual": "move", "forecast": None}],
        }
        self.assertEqual(score([game])["known"], 1)
        self.assertEqual(score([game])["scored"], 0)
        with self.assertRaises(ValueError):
            score([game, game])
