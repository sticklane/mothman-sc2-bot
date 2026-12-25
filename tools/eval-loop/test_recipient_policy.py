"""Offline interventions must not learn from the evaluation formation."""

import json
import unittest
from copy import deepcopy
from importlib.util import find_spec

if find_spec("numpy"):
    from recipient_policy import COSTS, recommend, step_vector, study


def trial(name, far=False):
    features = {
        "hp": 35,
        "cooldown": 1,
        "target_hp": 40,
        "target_distance": 8 if far else 1,
        "nearest_enemy": 1,
        "others_on_target": 0,
        "allies": 3,
        "enemies": 4,
        "neighbors": [],
        "alternative_hp": 10,
        "alternative_distance": 3,
        "step_size": 1,
    }

    def branch(gain):
        return {
            "final": {
                "net": 10 + gain,
                "taken": 10,
                "lost": 0,
                "kills": 1,
                "minerals_lost": 0,
                "minerals_killed": 25 + gain,
                "gas_lost": 0,
                "gas_killed": 0,
            }
        }

    return {
        "formation": name,
        "changed": True,
        "features": [features],
        "outcomes": {
            "hold": branch(0),
            "switch": branch(10 if far else -10),
            "step": branch(-10 if far else 10),
        },
    }


@unittest.skipUnless(find_spec("numpy"), "offline policy training needs numpy")
class PairedPolicyTest(unittest.TestCase):
    def setUp(self):
        self.data = {str(i): trial(str(i), bool(i % 2)) for i in range(6)}

    def test_action_depends_on_observation_and_round_trips(self):
        report, model = study(self.data, "final")
        self.assertLess(report["model_mae"]["net"], report["no_change_mae"]["net"])
        self.assertEqual(report["bandit_greedy"]["effects"]["net"], 10)
        self.assertGreater(report["bandit_expected"]["net"], 0)
        self.assertEqual(report["always"]["switch"]["net"], 0)
        self.assertEqual(report["bandit_greedy"]["effects"]["minerals_killed"], 10)
        saved = json.loads(json.dumps(model))
        for row, action in [(self.data["0"], "step"), (self.data["1"], "switch")]:
            # Run on observation alone, without a paired trial present.
            response = recommend(saved, {"features": row["features"]})
            self.assertEqual(response["choice"], action)
            self.assertEqual(response["effects"]["hold"]["net"], 0)
            self.assertGreater(response["effects"][action]["dealt"], 0)
            self.assertAlmostEqual(sum(response["probabilities"].values()), 1)

    def test_all_variants_of_the_held_out_formation_are_unseen(self):
        data = self.data
        data["variant"] = trial("0")
        original = study(data, "final")[0]
        data["variant"]["outcomes"]["step"]["final"]["net"] = 99999
        data["variant"]["features"][0]["hp"] = 50000
        changed = study(data, "final")[0]
        # Its sibling's estimates, policy and feature bounds cannot change.
        for key in ("predicted", "probabilities"):
            self.assertEqual(original["held_out"][0][key], changed["held_out"][0][key])

    def test_training_and_evaluation_weight_each_formation_once(self):
        data = self.data
        original, model = study(data, "final")
        for i in range(6):
            data[f"variant{i}"] = deepcopy(data["0"])
        repeated, second = study(data, "final")
        self.assertAlmostEqual(
            original["always"]["step"]["net"], repeated["always"]["step"]["net"]
        )
        self.assertAlmostEqual(
            recommend(model, data["0"])["probabilities"]["step"],
            recommend(second, data["0"])["probabilities"]["step"],
        )

    def test_insufficient_pairs_and_mixed_actions(self):
        data = dict(list(self.data.items())[:3])
        data["skip"] = {"changed": False}
        data["0"]["outcomes"]["switch"]["final"]["net"] = None
        result, model = study(data, "final")
        self.assertIsNone(model)
        self.assertEqual(result["excluded"], {"unchanged": 1, "incomplete": 1})
        self.assertIn("abstained", result)
        del data["1"]["outcomes"]["switch"]
        with self.assertRaisesRegex(ValueError, "incompatible"):
            study(data, "final")

    def test_missing_prices_not_assumed_zero_and_no_invented_context(self):
        for row in self.data.values():
            for action in row["outcomes"].values():
                for key in COSTS:
                    action["final"].pop(key)
        self.assertNotIn("minerals_lost", study(self.data, "final")[0]["metrics"])
        with self.assertRaisesRegex(ValueError, "missing pre-command context"):
            study(self.data, "final", context=True)
        self.assertIsNone(study(self.data, "final", weapons=True)[1])

    def test_step_uses_straight_probe_and_preserves_unknown_terrain(self):
        actors = [
            {
                "visible_enemies_in_base_reach": 4,
                "steps": [
                    {"side": 1, "visible_blockers": 0},
                    {
                        "side": 0,
                        "visible_blockers": 3,
                        "terrain_blocked": None,
                        "target_in_base_reach": True,
                        "enemies_in_base_reach": 2,
                    },
                ],
            }
        ]
        self.assertEqual(step_vector(actors), [1, 3, 0, 0, 1, 1, 1, -2])
        self.assertEqual(step_vector([{}]), [0] * 8)

    def test_all_actions_identical_prefer_unmodified_policy(self):
        for row in self.data.values():
            for act in ("step", "switch"):
                row["outcomes"][act] = row["outcomes"]["hold"]
        report, _ = study(self.data, "final")
        self.assertEqual(report["bandit_greedy"]["choices"], {"hold": 6})
        self.assertEqual(report["model_mae"]["net"], 0)
