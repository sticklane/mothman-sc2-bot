import unittest
from copy import deepcopy
from unittest.mock import patch

from pull_review import review


def match():
    return {
        "player_id": 1,
        "end_tick": 8,
        "study": {
            "start": 4,
            "frames": [
                {"tick": 0, "digest": "a", "neutral_tags": "n", "commands": []},
                {
                    "tick": 4,
                    "digest": "b",
                    "neutral_tags": "n",
                    "commands": [
                        {
                            "tags": [1],
                            "target": 2,
                            "ability": 23,
                            "source": 2,
                            "code": 1,
                        }
                    ],
                    "units": [
                        [1, False, 105, 9, 9, 35, 0, 2],
                        [2, True, 59, 10, 10, 1243, 0, None],
                        [3, True, 84, 11, 11, 40, 0, 1],
                        [4, True, 73, 23, 23, 150, 0, None],
                    ],
                },
                {
                    "tick": 8,
                    "digest": "c",
                    "neutral_tags": "o",
                    "commands": [],
                    "units": [],
                },
            ],
        },
    }


class PullReviewTests(unittest.TestCase):
    def test_same_observation_before_diverging_commands(self):
        before = match()
        before["study"]["frames"][1]["queued"] = [[1, [23, 16]]]
        after = deepcopy(before)
        after["study"]["frames"][1]["commands"][0]["target"] = 3
        after["study"]["frames"][2]["digest"] = "changed"
        result = review(before, after, center=(10, 10), radius=4)
        changes = result["first_differences"]
        self.assertTrue(result["matched_through_first_command_change"])
        self.assertEqual(changes["commands"]["tick"], 4)
        self.assertEqual(changes["commands"]["after"][0]["prior_targets"], [2])
        self.assertEqual(changes["commands"]["after"][0]["observed_queues"], [[23, 16]])
        self.assertEqual(changes["digest"], 8)
        self.assertEqual(changes["commands"]["before"][0]["target_kind"], 59)
        self.assertEqual(changes["commands"]["after"][0]["target_kind"], 84)
        self.assertIsNone(result["before"]["replay_tracker"])
        sample = result["before"]["player_vision"][0]
        self.assertEqual(sample["visible_enemy_by_kind"], {59: 1, 84: 1})
        self.assertEqual(sample["town_halls"][0]["health_plus_shields"], 1243)
        self.assertEqual(
            sample["allied_unit_targets"],
            [{"kind": 105, "target_kind": 59, "count": 1}],
        )

    def test_different_setup_is_not_a_paired_command_trial(self):
        for field in (
            "seed",
            "map_sha256",
            "binary_sha256",
            "siege",
            "reinforce_models",
        ):
            with self.subTest(field=field), self.assertRaisesRegex(ValueError, field):
                review(match(), match() | {field: True}, center=(10, 10))

    def test_drift_precedes_sample_window(self):
        before = match()
        after = deepcopy(before)
        after["study"]["frames"][0]["neutral_tags"] = "changed"
        after["study"]["frames"][1]["commands"].clear()
        result = review(before, after, center=(10, 10), start=8)
        self.assertFalse(result["matched_through_first_command_change"])
        self.assertEqual(result["first_differences"]["neutral_tags"], 0)
        self.assertEqual(result["before"]["player_vision"][0]["tick"], 8)

    @patch("pull_review.replay")
    def test_replay_reports_gamewide_income_and_trade(self, replay):
        arm = {**match(), "replay_path": "fixture.SC2Replay"}
        replay.return_value = (
            {
                "kills": [
                    (4, 2, "Probe", 9, 9, 1, False),
                    (4, 2, "Probe", 40, 40, 1, False),
                ]
            },
            [
                {
                    "_gameloop": 8,
                    "_event": "NNet.Replay.Tracker.SPlayerStatsEvent",
                    "m_playerId": 2,
                    "m_stats": {"m_scoreValueMineralsCollectionRate": 100},
                }
            ],
        )
        result = review(arm, arm, center=(10, 10))
        self.assertIsNone(result["matched_through_first_command_change"])
        tracker = result["before"]["replay_tracker"]
        self.assertEqual(tracker["inflicted_gamewide"]["counts"], {"Probe": 2})
        self.assertEqual(tracker["inflicted_near_base"]["counts"], {"Probe": 1})
        self.assertEqual(tracker["net_known_replacement_value_gamewide"], 100)
        self.assertEqual(
            tracker["collection_rates_gamewide"]["opponent"][0][
                "mineral_collection_rate"
            ],
            100,
        )
