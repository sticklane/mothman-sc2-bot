import unittest
from unittest.mock import patch

from gas_review import review


class GasReview(unittest.TestCase):
    def setUp(self):
        self.match = {
            "gas": True,
            "player_id": 2,
            "race": "Protoss",
            "map": "map",
            "seed": 1,
            "result": "Limit",
            "end_tick": 2000,
            "loop_limit": 2000,
            "binary_sha256": "player",
            "replay_sha256": "evidence",
            "stats": {
                "gas_orders": 1,
                "peak_gas_workers": 3,
                "last_gas_order": 160,
                "first_advanced": 1540,
                "first_gas_income": 760,
                "army_by_kind": {"74": 2},
                "rejected": {},
                "delayed_errors": {},
                "first_contact": None,
            },
            "checkpoints": [{"tick": 2000, "workers": 18, "hidden_workers": 1}],
        }
        self.game = {
            "end": 2000,
            "buildings": [
                [200, 2, "Assimilator", 40, 52, 680],
                [600, 2, "CyberneticsCore", 43, 55, 1400],
            ],
            "born": [[1537, 2, "Stalker"], [1530, 1, "Stalker"]],
            "kills": [],
        }

    def test_keeps_accepted_training_separate_from_real_births(self):
        with patch("gas_review.replay", return_value=self.game):
            output = review(self.match)
        self.assertEqual(
            (output["ordered"], output["born"], output["workers"]), (2, 1, 19)
        )

    def test_reject_overassignment_missing_receipts_and_premature_income(self):
        for key, value in [
            ("gas_orders", 2),
            ("peak_gas_workers", 4),
            ("first_gas_income", 679),
            ("first_advanced", 1544),
            ("first_advanced", None),
            ("army_by_kind", {}),
            ("delayed_errors", {"bad": 1}),
        ]:
            with (
                self.subTest(key=key),
                patch.dict(self.match["stats"], {key: value}),
                patch("gas_review.replay", return_value=self.game),
                self.assertRaises(ValueError),
            ):
                review(self.match)

    def test_reject_foreign_prerequisite_or_birth(self):
        for key in ("buildings", "born"):
            with (
                patch.dict(self.game, {key: self.game[key][1:]}),
                patch("gas_review.replay", return_value=self.game),
                self.assertRaises(ValueError),
            ):
                review(self.match)
