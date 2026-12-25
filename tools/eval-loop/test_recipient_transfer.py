import unittest
from importlib.util import find_spec

from test_recipient_policy import trial

if find_spec("numpy"):
    from recipient_policy import study
    from recipient_transfer import score


@unittest.skipUnless(find_spec("numpy"), "needs numpy")
class TransferTest(unittest.TestCase):
    def setUp(self):
        training = {str(i): trial(str(i), i % 2) for i in range(6)}
        _, model = study(training, "final")
        self.models = {"final": model}
        self.test = {str(i): trial(str(i), i % 2) for i in range(6, 10)}
        for row in self.test.values():
            row["controller"] = {
                "final": dict(row["outcomes"]["hold"]["final"], net=12)
            }

    def test_pairing_and_no_retraining(self):
        r = score(self.models, self.test)
        self.assertLess(r["model_mae"], r["no_change_mae"])
        self.assertEqual(
            r["bandit_greedy"]["versus"]["controller"]["net"]["mean_95"], [8, 8]
        )
        self.assertEqual(
            r["choose_by_estimate"]["versus"]["hold"]["net"]["median_95"], [10, 10]
        )
        self.assertEqual(r["bandit_greedy"]["versus"]["step"]["improved"], 2)
        self.test["7"]["outcomes"]["hold"]["final"]["net"] = 123456
        self.assertEqual(r["held_out"], score(self.models, self.test)["held_out"])

    def test_exclude_incomplete_and_resample_entire_formations(self):
        self.test["duplicate"] = self.test["6"]
        self.test["8"]["controller"]["final"]["net"] = None
        r = score(self.models, self.test)
        self.assertEqual(r["formations"], 3)
        self.assertEqual(r["starts"], 4)
        self.assertEqual(r["excluded"], {"incomplete": 1})
        delta = r["bandit_greedy"]["versus"]["switch"]
        self.assertAlmostEqual(delta["effects"]["net"], 20 / 3)
        self.assertEqual(delta["net"]["median"], 0)

    def test_reject_overlap_even_with_another_horizon(self):
        self.models["16"] = {"training_formations": ["9"]}
        with self.assertRaisesRegex(ValueError, "overlapping"):
            score(self.models, self.test)
