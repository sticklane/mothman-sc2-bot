"""Causal and availability checks for the second decision."""

import unittest
from copy import deepcopy
from importlib.util import find_spec

from test_recipient_policy import trial

if find_spec("numpy"):
    from recipient_q import study


def sample(first_number):
    # Opening with step is initially worse than holding. Only a later switch
    # can make it pay. Every terminal value covers the entire engagement.
    row = trial(str(first_number))
    row["tick"] = 40
    row["controller"] = deepcopy(row["outcomes"]["hold"])
    row["outcomes"]["step"]["final"]["net"] = 8
    row["outcomes"]["hold"]["final"]["net"] = 11
    branch = trial("child")
    branch["tick"] = 56
    for key, value in (("hold", 7), ("step", 6), ("switch", 30)):
        branch["outcomes"][key]["final"]["net"] = value
    row["continuations"] = {"step": branch}
    return row


def run(data):
    return study(data, context=False, weapons=False)


@unittest.skipUnless(find_spec("numpy"), "needs numpy")
class SequentialTest(unittest.TestCase):
    def setUp(self):
        self.data = {str(i): sample(i) for i in range(5)}

    def test_backup_changes_first_decision_and_counts_damage_once(self):
        report, model = run(self.data)
        self.assertEqual(model["second_formations"], 5)
        self.assertEqual(report["one_step"]["effects"]["net"], 1)
        self.assertEqual(report["two_step"]["effects"]["net"], 20)
        self.assertEqual(report["same_first_without_followup"]["effects"]["net"], -2)
        self.assertEqual(report["held_out"][0]["second_gain"], 22)
        self.assertEqual(report["fixed"]["step"]["default"]["net"], -2)
        self.assertEqual(report["fixed"]["step"]["hold"]["net"], -3)
        self.assertEqual(report["best_fixed_on_train"]["effects"]["net"], 20)
        self.assertTrue(
            all(
                (r["first"], r["second"]) == ("step", "switch")
                for r in report["held_out"]
            )
        )

    def test_missing_second_decision_falls_back_to_measured_continuation(self):
        original = run(self.data)[0]["held_out"][0]
        self.data["0"]["continuations"] = {}
        case = run(self.data)[0]["held_out"][0]
        self.assertEqual(original["q1_vs_controller"], case["q1_vs_controller"])
        self.assertIsNone(case["second"])
        self.assertEqual(case["net_vs_controller"], -2)

    def test_default_controller_and_no_second_support(self):
        for row in self.data.values():
            row["continuations"] = {}
            row["controller"]["final"]["net"] = 50
        out, model = run(self.data)
        self.assertIsNone(model["second"])
        self.assertTrue(all(r["first"] == "controller" for r in out["held_out"]))
        self.assertEqual(out["two_step"]["effects"]["net"], 0)
        self.assertEqual(out["fixed"]["step"]["switch"]["net"], -42)

    def test_never_train_on_a_sibling_branch_or_seed(self):
        self.data["seed"] = sample(0)
        prior = run(self.data)[0]["held_out"][0]
        self.data["seed"]["continuations"]["step"]["outcomes"]["switch"]["final"][
            "net"
        ] = 9999
        self.data["seed"]["continuations"]["step"]["features"][0]["hp"] = 500
        current = run(self.data)[0]["held_out"][0]
        self.assertEqual(prior, current)

    def test_reject_invalid_branches_and_exclude_missing_outcomes(self):
        item = self.data["0"]["continuations"]["step"]
        item["tick"] = 44
        with self.assertRaisesRegex(ValueError, "ineligible second"):
            run(self.data)
        item["tick"] = 52
        item["outcomes"]["step"]["final"]["net"] = None
        report, _ = run(self.data)
        self.assertEqual(report["excluded"], {"incomplete": 1})
        del item["outcomes"]["step"]
        with self.assertRaisesRegex(ValueError, "unmatched continuation"):
            run(self.data)
