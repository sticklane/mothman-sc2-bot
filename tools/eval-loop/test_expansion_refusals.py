import json
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

from expansion_refusals import cases, review, staffed, validate


def base(tag, en_route=0):
    return {"base": tag, "assigned": 1, "in_transit": en_route}


def sample(tick, *bases):
    return {
        "tick": tick,
        "bases": list(bases),
        "army": 5,
        "used": tick,
        "workers": 9,
        "hidden_workers": 2,
    }


class ExpansionRefusals(unittest.TestCase):
    def setUp(self):
        self.case = cases()["rush-hidden"]
        self.game = {
            "map": self.case.map,
            "race": "Zerg",
            "opponent": "Zerg",
            "seed": self.case.seed,
            "caps": [540, 260, 900],
            "difficulty": 3,
            "loop_limit": 8064,
            "gas": True,
            "expand": True,
            "rush_goal": True,
            "siege": {"waves": list(self.case.waves)},
            "checkpoints": [sample(8, base(1)), sample(12, base(1), base(2))],
            "stats": {"expansion_complete": 12, "expansion_orders": 2},
            "binary_sha256": "a",
        }

    def test_local_workers_must_be_present_simultaneously(self):
        rows = [
            sample(4, base(1), base(2, 1)),
            sample(8, base(2), base(2)),
            sample(12, base(2), base(3)),
        ]
        self.assertIsNone(staffed(rows, 2, 8))
        self.assertEqual(staffed(rows, 2, 12), 12)
        self.assertIsNone(staffed(rows, 3, 12))

    def test_reject_the_old_siege_flag_and_wrong_blocker(self):
        validate(self.game, self.case)
        for wrong in [
            {"siege": {**self.game["siege"], "avoid_blocked_sites": True}},
            {"siege": {"waves": list(cases()["rush-depot"].waves)}},
            {"rush_goal": False},
            {"loop_limit": 17920},
        ]:
            with self.subTest(wrong=wrong), self.assertRaises(ValueError):
                validate(self.game | wrong, self.case)

    def test_use_last_shared_checkpoint_even_if_new_arm_runs_longer(self):
        with TemporaryDirectory() as tmp:
            paths = [Path(tmp) / name for name in ("a.json", "b.json")]
            paths[0].write_text(json.dumps(self.game))
            paths[1].write_text(paths[0].read_text())
            with self.assertRaisesRegex(ValueError, "different builds"):
                review(self.case, paths, 2)
            other = self.game | {
                "binary_sha256": "b",
                "checkpoints": [sample(8), sample(16, base(1), base(2))],
            }
            paths[1].write_text(json.dumps(other))
            pair = {"until": 12, "before": {"routes": []}, "after": {"routes": []}}
            with patch("expansion_refusals.compare", return_value=pair) as compare:
                report = review(self.case, paths, 2)
            compare.assert_called_once_with(*paths, release_pair=True)
            self.assertEqual(report["checkpoint"], 8)
            for side in ("before", "after"):
                self.assertIsNone(report[side]["first_staffed"])
                self.assertEqual(report[side]["workers"], 11)
                self.assertEqual(report[side]["supply"], 8)
