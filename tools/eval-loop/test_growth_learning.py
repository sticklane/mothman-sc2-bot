import json
import unittest
from unittest.mock import patch

import growth_learning as growth


def row(mid, *, side=1, minute=3, group="Rust standard", self_play=False):
    return {
        "id": mid,
        "side": side,
        "minute": minute,
        "group": group,
        "self": self_play,
        "bot": "sample",
        "mu": "PvT",
        "opening": "sample opening",
        "result": "win",
        "before": {"workers": 30, "minerals": 300, "production": 2},
        "label": mid % 2,
    }


class GrowthLearningTests(unittest.TestCase):
    def test_split_never_separates_sides_or_windows(self):
        rows = [
            row(mid, side=side, minute=minute, group=group)
            for mid in range(20)
            for side, group in ((1, "Rust standard"), (2, "Racket v2"))
            for minute in (3, 4, 5, 6)
        ]
        train, held = growth.split(rows)
        ids = {row["id"] for row in held}
        self.assertEqual(len(ids), 4)
        self.assertEqual(len(held), 4 * 2 * 4)
        self.assertFalse(ids & {row["id"] for row in train})
        self.assertEqual(ids, {row["id"] for row in growth.split(rows[::-1])[1]})

    def test_observable_features_only(self):
        sample = row(1)
        changed = {
            **sample,
            "mu": "PvZ",
            "opening": "other opening",
            "result": "loss",
            "label": 0,
            "after": {"workers": 40},
            "bot": "other bot",
            "self": True,
        }
        self.assertEqual(growth.features(sample), growth.features(changed))
        self.assertEqual(len(growth.features(sample)), len(growth.FEATURE_NAMES))
        zero = {**sample, "before": {**sample["before"], "gas": 0}}
        self.assertNotEqual(growth.features(sample), growth.features(zero))

    def test_training_baselines_use_only_training_replays(self):
        rows = [row(mid) for mid in range(10)] + [
            row(mid, group="Rust cheese") for mid in range(10, 20)
        ]
        training, held = growth.split(rows)
        weights = {"0.weight": [], "0.bias": [], "2.weight": [[]], "2.bias": [0]}
        with patch.object(growth, "_fit", return_value=weights) as fit:
            report = growth.train(rows[::-1])
        json.dumps(report, allow_nan=False)
        self.assertEqual(report["weights"], weights)
        self.assertEqual(fit.call_args.args[1], [r["label"] for r in training])
        self.assertEqual(len(fit.call_args.args[2]), len(held))
        self.assertEqual(report["held"]["all"]["games"], 4)
        self.assertEqual(report["held"]["external_rust_standard"]["games"], 2)
        prior = sum(r["label"] for r in training) / len(training)
        for example in report["held"]["examples"]:
            group = [
                r["label"] for r in training if (r["id"] < 10) == (example["id"] < 10)
            ]
            self.assertAlmostEqual(example["train_frequency"], prior)
            self.assertAlmostEqual(
                example["conditioned"], (sum(group) + 10 * prior) / (len(group) + 10)
            )
            self.assertEqual(example["neural"], 0.5)

    def test_game_weighted_brier_differs_from_window_weighted(self):
        examples = [
            {
                "id": mid,
                "label": label,
                "neural": 1,
                "train_frequency": 1,
                "conditioned": 1,
            }
            for mid, label in ((1, 0), (1, 0), (1, 0), (2, 1))
        ]
        report = growth.score(examples)
        self.assertEqual(report["brier"]["neural"], 0.5)
        self.assertEqual(report["window_brier"]["neural"], 0.75)

    def test_reports_degenerate_samples_without_fitting(self):
        self.assertEqual(growth.train([row(1)])["status"], "no held games")
        report = growth.train([{**row(mid), "label": 0} for mid in range(10)])
        self.assertEqual(report["status"], "training needs both labels")
        self.assertIsNone(report["weights"])
        self.assertIsNone(report["held"]["all"]["brier"]["neural"])
        self.assertEqual(report["held"]["all"]["brier"]["train_frequency"], 0)


if __name__ == "__main__":
    unittest.main()
