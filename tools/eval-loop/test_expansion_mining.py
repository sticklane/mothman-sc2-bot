import unittest

from expansion_mining import deliveries, task


class ReturnTest(unittest.TestCase):
    def sample(self, tick, workers):
        return {"tick": tick, "workers": workers, "halls": [[7, 117.5, 28.5, 3, 16]]}

    def test_only_count_minerals_unloaded_at_the_original_hall(self):
        carried = self.sample(
            3800,
            [
                [1, 118, 26, 296, 7, [271]],
                [2, 118, 26, 296, 7, [273]],
                [3, 118, 26, 296, 8, [271]],
                [4, 118, 26, 296, 7, [271]],
                [5, 118, 26, 316, 7, [271]],
                [6, 118, 26, 296, 7, [271]],
                [7, 118, 26, 296, 7, [271]],
            ],
        )
        after = self.sample(
            3804,
            [
                [1, 118, 26, 295, 10, []],
                [2, 118, 26, 295, 9, []],
                [3, 118, 26, 295, 10, []],
                [4, 118, 26, 296, 7, [271]],
                [5, 118, 26, 316, 7, []],
                [6, 118, 37, 295, 10, []],
            ],
        )
        self.assertEqual(deliveries([carried, after], 7), [(3804, 1)])
        after["halls"] = [[9, 117.5, 28.5, 3, 16]]
        self.assertEqual(deliveries([carried, after], 7), [])

    def test_raid_uses_the_observed_hall_and_stops_before_the_game_limit(self):
        samples = [
            {"tick": 180, "workers": [[1, 96, 23, 296, 7, [271]]]},
            {"tick": 184, "workers": [[1, 96, 23, 295, 10, []]]},
        ]
        for f in samples:
            f["halls"] = [[7, 96.5, 25.5, 7, 16]]
        self.assertEqual(deliveries(samples, 7), [])
        self.assertEqual(deliveries(samples, 7, [96.5, 25.5]), [(184, 1)])
        host = {"player_id": 1, "replay_sha256": "a" * 64}
        job = task({"complete": 176, "limit": 188}, host)
        self.assertEqual(job["sample_ticks"], [176, 180, 184])

    def test_unfinished_site_has_no_returns_and_completion_rounds_forward(self):
        h = {"player_id": 1, "replay_sha256": "a" * 64}
        self.assertIsNone(task({"complete": None}, h))
        self.assertEqual(task({"complete": 5365}, h)["sample_ticks"], [5368, 5372])
