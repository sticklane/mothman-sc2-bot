import unittest

from formation_advisor import withdrawal_metadata
from withdrawal_advisor import (
    decision,
    evaluate_orders,
    examples,
    exposed_pair,
    features,
    fit,
    predict,
)


class WithdrawalAdvisorTest(unittest.TestCase):
    def setUp(self):
        self.actors = {
            1: ("Marine", (2, 0)),
            2: ("Marine", (3, 0)),
            3: ("Marauder", (3, 2)),
        }
        self.threats = [(0, 0)]
        self.actions = [
            (1, [1, 2], "move", (4, 0)),
            (3, [1], "attack", (0, 0)),
        ]

    def test_direction_is_per_unit_and_first_observed_order_only(self):
        a, b = examples(self.actors, self.threats, self.actions, {})
        self.assertTrue(a["away"])
        self.assertFalse(b["away"])
        self.assertEqual(b["features"]["ahead"], 1)
        self.assertEqual(b["features"]["packed"], 2)
        self.assertEqual(
            len(list(examples(self.actors, self.threats, self.actions, {1: 1}))), 1
        )

    def test_features_ignore_spawn_and_enemy_order(self):
        shifted = {
            k: (name, (x + 10, y - 5)) for k, (name, (x, y)) in self.actors.items()
        }
        self.assertEqual(
            features(self.actors, [(0, 0), (12, 3)], 2),
            features(shifted, [(22, -2), (10, -5)], 2),
        )

    def test_fit_excludes_whole_games_and_balances_large_selections(self):
        a, b = examples(self.actors, self.threats, self.actions, {})
        games = {"a": [a] * 10, "b": [b], "held": [b], "silent": []}
        model = fit(games, {"held"})
        self.assertEqual(model["train_games"], ["a", "b"])
        self.assertEqual(model["orders"], 11)
        self.assertAlmostEqual(model["base_rate"], 0.5)
        self.assertGreater(predict(model, a["features"]), predict(model, b["features"]))
        self.assertAlmostEqual(
            evaluate_orders(model, games, {"held", "silent"})["constant_brier"], 0.25
        )
        with self.assertRaisesRegex(ValueError, "training"):
            evaluate_orders(model, games, {"a"})
        with self.assertRaisesRegex(ValueError, "both order classes"):
            fit(games, {"b", "held"})

    def test_pair_needs_two_positive_forecasts_at_same_threat(self):
        model = {
            "intercept": 0,
            "units": ["Marine"],
            "coefficients": [0, 0, 0, 0, 0, 1],
        }
        self.assertEqual(exposed_pair(model, self.actors, self.threats), [1, 2])
        self.actors[2] = ("Marine", (8, 0))
        self.assertEqual(exposed_pair(model, self.actors, [(0, 0), (10, 0)]), [])
        self.actors[2] = ("Marine", (4, 0))
        self.assertEqual(exposed_pair(model, self.actors, [(0, 0), (10, 0)]), [1, 2])
        model["coefficients"][-1] = 0
        self.assertEqual(exposed_pair(model, self.actors, self.threats), [])
        self.assertTrue(exposed_pair(None, self.actors, self.threats))

    def test_decision_uses_only_start_and_rejects_changed_spawn(self):
        front = {
            "center": [0, 0],
            "guards": [1, 2, 3],
            "attackers": [4],
            "initial": [[48], [48], [51], [9]],
            "samples": [[4, [[1, 2, 0], [2, 3, 0], [3, 3, 2]], [[4, 0, 0]]]],
        }
        self.assertEqual(decision(None, [front]), [[1, 2]])
        changed = {**front, "center": [8, 4]}
        with self.assertRaisesRegex(ValueError, "spawn"):
            withdrawal_metadata(
                {},
                {"defend": {"fronts": [front]}, "arm": {"fronts": [changed]}},
                {"alternative": "arm"},
            )
