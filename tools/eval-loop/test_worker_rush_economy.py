import unittest
from unittest.mock import patch

from worker_rush_economy import measure


class WorkerRushEconomy(unittest.TestCase):
    def setUp(self):
        self.host = {
            "player_id": 2,
            "race": "Terran",
            "replay_path": "example.SC2Replay",
            "score": {"collected_minerals": 105},
        }
        self.game = {"born": [(0, 2, "SCV"), (7, 1, "Marine"), (11, 2, "Marine")]}
        self.scenario = {"front": [{"tick": 4}, {"tick": 16}]}
        self.frames = [
            {"tick": tick, "units": units}
            for tick, units in [
                (0, []),
                (4, [[1, False, 45]]),
                (8, [[2, True, 104]]),
                (12, []),
                (16, [[3, False, 45]]),
                (20, [[3, False, 45]]),
            ]
        ]

    def test_counter_reports_deposit_after_last_wave_and_worker_recovery(self):
        for frame, score in zip(self.frames, [80, 90, 95, 95, 95, 105], strict=True):
            frame["collected_minerals"] = score
        result = measure(self.host, self.game, self.frames, self.scenario)
        self.assertEqual(result["first_early_defender_born"], [11, "Marine"])
        self.assertEqual(result["defender_delay_from_first_wave"], 7)
        self.assertEqual(result["zero_worker_spans"], [[8, 12, 16]])
        self.assertEqual(result["collection_after_worker_return"], [20])
        self.assertEqual(
            result["collection"],
            {
                "source": "observation_score",
                "sample_loops": 4,
                "first_collection_sample_after_first_wave": 8,
                "first_collection_sample_after_last_wave": 20,
                "minerals_after_first_wave": 15,
                "minerals_after_last_wave": 10,
                "zero_collection_sample_spans": [[12, 16, 20]],
            },
        )

    def test_inconsistent_final_counter_rejects_observations(self):
        for frame in self.frames:
            frame["collected_minerals"] = 100
        with self.assertRaisesRegex(ValueError, "disagrees"):
            measure(self.host, self.game, self.frames, self.scenario)

    def test_another_wipe_cannot_credit_a_previous_replacement(self):
        self.frames[2]["units"] = []
        self.frames[3]["units"] = [[3, False, 45]]
        self.frames[4]["units"] = []
        for frame, score in zip(self.frames, [80, 90, 95, 95, 95, 105], strict=True):
            frame["collected_minerals"] = score
        result = measure(self.host, self.game, self.frames, self.scenario)
        self.assertEqual(result["zero_worker_spans"], [[8, 8, 12], [16, 16, 20]])
        self.assertEqual(result["collection_after_worker_return"], [None, None])

    @patch(
        "worker_rush_economy.tracker_rates", return_value=[(1, 50), (10, 25), (20, 0)]
    )
    def test_old_receipts_keep_rate_samples_and_open_gaps_separate(self, rates):
        self.frames[-2]["units"] = self.frames[-1]["units"] = []
        result = measure(self.host, self.game, self.frames, self.scenario)
        rates.assert_called_once_with(self.host["replay_path"], 2)
        self.assertEqual(result["zero_worker_spans"], [[8, 20, None]])
        self.assertEqual(
            result["collection"]["first_positive_rate_sample_after_first_wave"], 10
        )
        self.assertIsNone(
            result["collection"]["first_positive_rate_sample_after_last_wave"]
        )
        self.assertEqual(
            result["collection"]["zero_rate_sample_spans"], [[20, 20, None]]
        )
        self.assertNotIn("minerals_after_first_wave", result["collection"])
        self.assertNotIn("collection_after_worker_return", result)
