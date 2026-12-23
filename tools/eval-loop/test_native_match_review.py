import unittest
from unittest.mock import patch

from native_match_review import review


class MatchReview(unittest.TestCase):
    def setUp(self):
        self.match = {
            "player_id": 2,
            "race": "Zerg",
            "requested": "Random",
            "opponent": "Random",
            "player_results": [
                {"player_id": 2, "outcome": "Victory"},
                {"player_id": 1, "outcome": "Defeat"},
            ],
            "result": "Victory",
            "end_tick": 4560,
            "replay_path": "trial.SC2Replay",
            "replay_sha256": "abc",
        }
        self.game = {
            "bases": {"1": ["T"], "2": ["Z"]},
            "result": [2, 1],
            "end": 4560,
            "patch": "test",
            "map": "Test",
        }
        for name, value in (("sha256", "abc"), ("parse_losses", self.game)):
            stub = patch("native_match_review." + name, return_value=value)
            stub.start()
            self.addCleanup(stub.stop)

    @patch("native_match_review.report", side_effect=lambda _, side: side)
    def test_random_uses_replay_sides_for_defense_and_offense(self, _report):
        summary = review(self.match)
        self.assertEqual(summary["matchup"], "ZvT")
        self.assertEqual((summary["losses"], summary["inflicted"]), (2, 1))

    def test_reject_mismatched_or_incomplete_game(self):
        for key, value in (
            ("race", "Terran"),
            ("opponent", "Protoss"),
            ("result", "Limit"),
            ("result", "Defeat"),
            ("end_tick", 4556),
            ("player_results", self.match["player_results"][:1] * 2),
            ("replay_sha256", "def"),
        ):
            with self.subTest(key=key), self.assertRaises(ValueError):
                review({**self.match, key: value})
