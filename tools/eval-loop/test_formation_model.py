import json
import tempfile
import unittest
from pathlib import Path

from formation_model import choose, fit, report


class Decisions(unittest.TestCase):
    def setUp(self):
        self.f = {
            k: 1
            for k in (
                "range",
                "incoming",
                "cooldown",
                "enemy_shift",
                "range_gap",
                "spread",
                "eligible",
                "speed",
            )
        }
        self.row = {"nearest": "zergling", "features": self.f}
        self.model = {
            "pro": {"zergling": {"back": 3, "forward": 1}},
            "examples": [
                {
                    "features": self.f.copy(),
                    "values": {"control": 0, "forward": -1, "back": v},
                }
                for v in (5, 8)
            ],
        }

    def test_pro_and_both_pairs_must_support(self):
        self.assertEqual(choose(self.model, self.row)["agreement"], "back")
        self.model["examples"][1]["values"]["back"] = 0
        result = choose(self.model, self.row)
        self.assertEqual(result["learned"], "back")
        self.assertEqual(result["agreement"], "control")
        self.model["examples"][1]["values"]["back"] = -1
        self.assertEqual(choose(self.model, self.row)["learned"], "control")

    def test_prediction_excludes_trial_labels_and_rejects_extrapolation(self):
        out = choose(self.model, self.row)
        self.row.update(kite=True, winning_arm="forward", unit="Marine")
        self.assertEqual(choose(self.model, self.row), out)
        self.f["incoming"] = 20
        self.assertEqual(choose(self.model, self.row)["learned"], "control")

    def test_pro_validation_game_does_not_vote(self):
        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp)
            f = p / "orders.jsonl"
            f.write_text(
                json.dumps(
                    {
                        "method": "front",
                        "split": "validation",
                        "nearest": "zergling",
                        "angle": ["forward"],
                    }
                )
            )
            rows = {
                k: {"decision": self.row, "checks": {"48": {"net": v}}}
                for k, v in [("control", 10), ("forward", 2), ("back", 11)]
            }
            (p / "a.json").write_text(
                json.dumps({"rows": rows, "hashes": ["binary", "map"]})
            )
            result = fit(f, p)
            self.assertFalse(result["pro"])
            self.assertEqual(result["examples"][0]["values"]["back"], 1)

    def test_no_credit_for_changes_before_the_selected_action(self):
        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp)
            rows = {
                "control": {"orders": []},
                "learned": {"orders": [[4, []]], "decision": {"tick": 8}},
            }
            (p / "a.json").write_text(
                json.dumps({"rows": rows, "hashes": ["binary", "map"]})
            )
            with self.assertRaisesRegex(ValueError, "unexpected first change"):
                report(p)
