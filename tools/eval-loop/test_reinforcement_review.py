import unittest
from copy import deepcopy
from unittest.mock import patch

from reinforcement_review import check_pair, review


class ReinforcementReview(unittest.TestCase):
    def setUp(self):
        digest = "a" * 64
        self.shadow = {
            "shadow_models": True,
            "binary_sha256": digest,
            "map_sha256": digest,
            "model_sha256": {"neural": digest, "owm": digest},
            "map": "AcropolisAIE.SC2Map",
            "seed": 1155284125,
            "player_id": 1,
            "loop_limit": 8,
            "difficulty": 7,
            "caps": [540, 260, 900],
            "race": "Zerg",
            "requested": "Zerg",
            "opponent": "Protoss",
            "twelve_pool": True,
            "expand": True,
            "gas": True,
            "neural": False,
            "end_tick": 8,
            "result": "Limit",
            "opening_exit": None,
            "stats": {
                "rejected": {},
                "delayed_errors": {},
                "first_contact": 4,
                "expansion_order": None,
                "expansion_complete": None,
                "cheese_launch": None,
            },
            "strategy": [{"tick": 4, "prefer_army": False}],
            "study": {
                "start": 4,
                "frames": [
                    {"tick": 0, "digest": "a", "neutral_tags": "a", "commands": []},
                    {
                        "tick": 4,
                        "digest": "b",
                        "neutral_tags": "b",
                        "commands": [
                            {
                                "ability": 1342,
                                "source": 1,
                                "code": 1,
                                "target": None,
                                "tags": [10],
                            }
                        ],
                    },
                    {"tick": 8, "digest": "c", "neutral_tags": "c", "commands": []},
                ],
            },
        }
        self.reinforce = deepcopy(self.shadow)
        del self.reinforce["shadow_models"]
        self.reinforce["reinforce_models"] = True
        self.reinforce["study"]["frames"][1]["commands"][0]["ability"] = 1343
        self.reinforce["strategy"][0].update(
            prefer_army=True, flow=[0.1, 0.0, 0.9], commitment_workers=14
        )
        self.reinforce["study"]["frames"][2]["digest"] = "changed"
        self.game = {
            "map": "Acropolis",
            "build": 75689,
            "bases": {"1": ["Z"], "2": ["P"]},
            "kills": [
                (3, 2, "Probe", 0, 0, "Zergling", False),
                (4, 1, "Zergling", 0, 0, "Probe", False),
                (8, 2, "Probe", 0, 0, "Zergling", False),
            ],
        }

    def test_accepts_one_replacement_and_scores_shared_interval(self):
        with patch("reinforcement_review.replay", return_value=(self.game, [])):
            report = review(self.shadow, self.reinforce)
        self.assertEqual(report["status"], "drone_replaced_by_zerglings")
        self.assertEqual(report["first_change"]["tick"], 4)
        self.assertEqual(report["reinforce"]["orders"][0]["order"], "Zergling")
        self.assertEqual(report["shadow"]["inflicted"]["counts"], {"Probe": 1})
        self.assertEqual(report["shadow"]["net_known_replacement_value"], 25)

    def test_potential_requires_matching_verified_hash_and_marker(self):
        for row in (self.shadow, self.reinforce):
            row["model_sha256"]["potential"] = "c" * 64
            row["potential_model"] = True
        check_pair(self.shadow, self.reinforce)
        del self.reinforce["potential_model"]
        with self.assertRaisesRegex(ValueError, "potential model marker"):
            check_pair(self.shadow, self.reinforce)
        self.reinforce["potential_model"] = True
        self.reinforce["model_sha256"]["potential"] = "d" * 64
        with self.assertRaisesRegex(ValueError, "model_sha256"):
            check_pair(self.shadow, self.reinforce)

    def test_identical_orders_have_no_treatment_effect(self):
        self.reinforce["study"] = deepcopy(self.shadow["study"])
        with patch("reinforcement_review.replay", return_value=(self.game, [])):
            result = review(self.shadow, self.reinforce)
        self.assertEqual(result["status"], "no_changed_order")
        self.assertIsNone(result["first_change"])

    def test_rejects_mismatched_settings_incomplete_trace_and_unmatched_change(self):
        for substitute, message in (
            (lambda b: b.update(shadow_models=True), "alone"),
            (lambda b: b.update(seed=5), "seed"),
            (lambda b: b["model_sha256"].update(owm="b" * 64), "model_sha256"),
            (lambda b: b["study"]["frames"].pop(0), "frames"),
            (lambda b: b["study"]["frames"][1].update(digest="bad"), "observations"),
            (
                lambda b: b["study"]["frames"][1]["commands"][0].update(tags=[11]),
                "same Larva",
            ),
            (
                lambda b: b["study"]["frames"][1]["commands"][0].update(code=2),
                "accepted",
            ),
        ):
            candidate = deepcopy(self.reinforce)
            substitute(candidate)
            with (
                self.subTest(message=message),
                self.assertRaisesRegex(ValueError, message),
            ):
                review(self.shadow, candidate)
