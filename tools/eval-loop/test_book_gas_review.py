import copy
import unittest
from unittest.mock import patch

from book_gas_review import review

OPENING = "zvp-12pool-ling-flood"
COMMAND = {
    "source": 1,
    "ability": 1154,
    "queue": False,
    "tags": [9],
    "target": 200,
    "code": 1,
}


class BookGasReviewTest(unittest.TestCase):
    def setUp(self):
        self.control = {
            "seed": 32,
            "player_id": 1,
            "loop_limit": 8,
            "end_tick": 8,
            "result": "Limit",
            "map": "Map",
            "map_sha256": "m",
            "binary_sha256": "b",
            "replay_sha256": "r",
            "gas": True,
            "stats": {},
            "checkpoints": [],
            "opening_exit": None,
            "study": {
                "start": 4,
                "frames": [
                    {"tick": tick, "digest": "digest", "commands": [], "units": []}
                    for tick in (0, 4, 8)
                ],
            },
            "book_trace": [
                {
                    "id": OPENING,
                    "world": {"frame": tick, "minerals": 50, "gas": 0},
                    "front": {"active_id": OPENING, "steps": [4], "handoff": False},
                    "readiness": [[True, True] for _ in range(8)],
                    "orders": [],
                }
                for tick in (0, 4)
            ],
        }
        self.treatment = copy.deepcopy(self.control)
        self.treatment["book_gas"] = True
        self.set_change(COMMAND)
        self.game = {
            "kills": [],
            "untagged_losses": [],
            "result": [0, 0],
            "patch": "1",
            "build": 1,
            "map": "Map",
            "speed": 4,
            "names": ["Local", "AI"],
            "bases": {"1": ["Z", 1, 2], "2": ["P", 3, 4]},
            "born": [],
            "buildings": [],
            "upgrades": [],
        }

    def set_change(self, command):
        self.treatment["study"]["frames"][1]["commands"] = [command]
        self.treatment["book_trace"][1]["orders"] = [
            {k: command[k] for k in ("ability", "code", "tags", "queue")}
        ]

    def compare(self, treatment_game=None):
        with patch(
            "book_gas_review.replay",
            side_effect=[self.game, treatment_game or self.game],
        ):
            return review(self.control, self.treatment)

    def test_gas_change_and_neutral_digest_churn(self):
        self.treatment["study"]["frames"][0]["neutral_tags"] = "changed"
        game = {**self.game, "kills": [[5, 2, "Probe", 3, 4, "Zergling", False]]}
        result = self.compare(game)
        self.assertEqual(result["change"]["tick"], 4)
        self.assertEqual(result["change"]["book_step"], 4)
        self.assertEqual(result["cutoff_tick"], 8)
        self.assertEqual(result["prefix_neutral_digest_changes"], 1)
        self.assertEqual(result["treatment"]["enemy_losses"]["worker_losses"], 1)

    def test_no_intervention(self):
        self.treatment = {**copy.deepcopy(self.control), "book_gas": True}
        self.assertIsNone(self.compare()["change"])

    def test_earlier_observation_drift_and_different_model_are_rejected(self):
        self.treatment["study"]["frames"][0]["digest"] = "drift"
        with self.assertRaisesRegex(ValueError, "observations diverged"):
            self.compare()
        self.treatment["model_sha256"] = "different"
        with self.assertRaisesRegex(ValueError, "unmatched settings: model_sha256"):
            self.compare()

    def test_unapproved_first_command_and_prefix_replay_loss_are_rejected(self):
        self.set_change({**COMMAND, "ability": 1342})
        with self.assertRaisesRegex(ValueError, "not an approved gas purchase"):
            self.compare()
        self.set_change(COMMAND)
        game = {**self.game, "kills": [[4, 2, "Probe", 3, 4, "Zergling", False]]}
        with self.assertRaisesRegex(ValueError, "replay losses diverged"):
            self.compare(game)

    def test_rejected_or_not_ready_gas_cannot_explain_divergence(self):
        self.set_change({**COMMAND, "code": 3})
        with self.assertRaisesRegex(ValueError, "not an approved gas purchase"):
            self.compare()
        self.set_change(COMMAND)
        for report in (self.control, self.treatment):
            report["book_trace"][1]["readiness"][4] = [True, False]
        with self.assertRaisesRegex(ValueError, "not an approved gas purchase"):
            self.compare()
