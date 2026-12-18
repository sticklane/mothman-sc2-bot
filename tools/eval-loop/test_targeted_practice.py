import unittest
from unittest.mock import patch

import targeted_practice as practice


def case(game, i, label=0, *, main=False, busy=True):
    x = [0.0] * len(practice.risk.FEATURES)
    x[practice.MAIN] = main
    x[2] = i / 10
    x[-1] = float(busy)
    return ("ZvT", "Marine"), (game, 1, i), x, label


class TargetedTests(unittest.TestCase):
    def test_recurrent_games_distinct_inputs_and_label_independence(self):
        pool = [case("a", 1), case("a", 2), case("b", 1)]
        self.assertEqual(practice.select(pool, set(), 7), [])
        pool.extend([case("c", 3), case("d", 4, main=True)])
        known = {practice.signature(case("base", 3))}
        picks = practice.select(pool, known, 7)
        self.assertEqual(sorted(r[1][2] for r in picks), [1, 2])
        flipped = [(*r[:3], 1 - r[3]) for r in pool]
        self.assertEqual(
            [r[1] for r in picks], [r[1] for r in practice.select(flipped, known, 7)]
        )

    def test_measure_exact_and_broad_matches_separately(self):
        held = [("local", case("v", i, main=i == 4)) for i in range(1, 5)]
        held.append(("local", case("v", 5, busy=False)))
        known = {practice.signature(case("base", 1))}
        self.assertEqual(
            practice.coverage(held, known, [case("other", 2)]),
            {"local": {"local": 1, "new_exact": 1, "family_only": 1, "absent": 1}},
        )

    def test_same_budget_held_out_games_and_equal_game_weights(self):
        try:
            import torch
        except ImportError:
            self.skipTest("offline training requires PyTorch")

        local = [
            ("earlier", *case("old", 1)),
            ("recent", *case("new", 2, 1)),
            ("validation", *case("test", 3)),
        ]
        ladder = [("train", *case(k, i)) for i, k in enumerate("abc", 3)]
        ladder += [
            ("validation", *case("v", 3)),
            ("validation", *case("v", 5)),
            ("validation", *case("w", 4, 1)),
            ("exclude", *case("x", 6)),
        ]
        calls = []

        def fit(x, y, valid, *, seed):
            calls.append((len(x), len(y), valid.tolist(), seed))
            return torch.zeros(len(valid)), {}

        with patch.object(practice.risk, "fit", side_effect=fit):
            result = practice.experiment(local, ladder, 10, [7])
        self.assertEqual(result["budget"], 3)
        self.assertEqual(len(calls), 3)
        self.assertEqual(calls, [calls[0]] * 3)
        self.assertEqual(calls[0][0], 5)
        self.assertEqual(result["summary"]["ladder/busy"]["brier"]["targeted"], 0.5)
        self.assertEqual(result["summary"]["ladder"]["new_matches"]["targeted"], 3)
        self.assertEqual(
            {k[0] for k in result["runs"][0]["arms"]["targeted"]["draw"]}, set("abc")
        )
        for bad in ([], [1, 1]):
            with self.assertRaises(ValueError):
                practice.experiment(local, ladder, 2, bad)
        with self.assertRaisesRegex(ValueError, "validation replay"):
            practice.experiment(local, ladder + [("train", *case("test", 3))], 2, [7])
