import unittest
from unittest.mock import patch

import practice_learning as learning


class PracticeLearningTests(unittest.TestCase):
    def test_split_keeps_a_whole_batch_and_excludes_repeated_fixtures(self):
        games = {
            "a": ("001", ("bot", "opp", "map", 0), "train"),
            "b": ("002", ("bot", "opp", "map", 1), "train"),
            "c": ("002", ("bot", "opp", "map", 2), "train"),
            "d": ("003", ("bot", "opp", "map", 3), "train"),
            "e": ("004", ("bot", "opp", "map", 3), "validation"),
            "f": ("005", ("bot", "opp", "map", 4), "exclude"),
        }
        self.assertEqual(
            learning.partition(games, 1),
            {"a": "earlier", "b": "recent", "c": "recent", "e": "validation"},
        )
        for batches in (0, 2):
            with self.assertRaises(ValueError):
                learning.partition(games, batches)

    def test_per_game_weighting(self):
        def row(game, recent):
            return {
                "key": [game],
                "label": 0,
                "earlier": 0.5,
                "repeat": 0.5,
                "recent": recent,
            }

        s = learning.score([row("a", 0), row("a", 0), row("b", 1)])
        self.assertEqual(s["games"], 2)
        self.assertAlmostEqual(s["brier"]["recent"], 1 / 3)
        self.assertAlmostEqual(s["game_mean_gain"], -0.25)
        self.assertEqual(s["better_games"], 1)

    def test_same_validation_and_update_budget(self):
        try:
            import torch
        except ImportError:
            self.skipTest("offline training requires PyTorch")

        def case(game, split, feature, label):
            return (
                split,
                ("ZvT", "Marine"),
                (game, 1, 1),
                [0.2, feature, 0, 0, 1],
                label,
            )

        rows = [
            case("a", "earlier", 1, 1),
            case("b", "earlier", 2, 0),
            case("c", "recent", 3, 0),
            case("d", "validation", 3, 1),
            case("e", "validation", 4, 0),
        ]
        calls = []

        def fit(x, y, valid, *, seed):
            calls.append((seed, x[:, 1].tolist(), valid[:, 1].tolist()))
            return torch.tensor([0.4, 0.6]), {}

        with patch("decision_risk.fit", side_effect=fit):
            result = learning.compare(
                rows, [7, 8], {"d": "Mothman-X2", "e": "Mothman-Z"}
            )
        for i, seed in enumerate((7, 8)):
            before, repeat, new = calls[3 * i : 3 * i + 3]
            self.assertEqual(before, (seed, [1, 2], [3, 4]))
            self.assertEqual(new, (seed, [1, 2, 3], [3, 4]))
            self.assertEqual(repeat[2], new[2])
            self.assertEqual(len(repeat[1]), len(new[1]))
            self.assertTrue(set(repeat[1]) <= {1, 2})
        scores = result["scores"]
        self.assertEqual(scores["parallel"]["games"], 2)
        self.assertEqual(scores["Mothman-X2/ZvT"]["games"], 1)
        self.assertEqual(scores["recent"]["games"], 1)
        self.assertEqual(scores["unseen"]["games"], 1)
        self.assertEqual(scores["all"]["positive_seeds"], 0)
