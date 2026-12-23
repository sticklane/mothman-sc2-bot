import unittest
from unittest.mock import patch

from growth_drill import compare, economy


class GrowthReview(unittest.TestCase):
    def test_use_only_local_jobs_during_each_hall_lifetime(self):
        def checkpoint(tick, jobs):
            return {
                "tick": tick,
                "bases": [{"base": 4 << 18, "assigned": jobs, "in_transit": 1}],
                "workers": 12,
                "hidden_workers": 1,
                "army": 4,
                "minerals": 500,
            }

        match = {
            "race": "Zerg",
            "player_id": 1,
            "stats": {
                "expansion_ticks": [4, 24],
                "delayed_errors": {"44": 1},
                "rejected": {},
            },
            "checkpoints": [checkpoint(12, 1), checkpoint(16, 3), checkpoint(36, 5)],
            "binary_sha256": "host",
            "replay_sha256": "replay",
        }
        game = {
            "end": 36,
            "kills": [],
            "buildings": [
                [4, 1, "Hatchery", 12, 40, 12, 20, 4],
                [24, 1, "Hatchery", 60, 45, 32, None, 4],
                [16, 2, "Hatchery", 20, 60, 24, None, 5],
            ],
        }
        summary = economy(match, game)
        self.assertEqual(summary["workers"], 13)
        self.assertEqual(summary["delayed_errors"], {"44": 1})
        first, second = summary["halls"]
        self.assertEqual(first["first_sample_with_local_workers"], 16)
        self.assertIsNone(first["local_workers_at_cutoff"])
        self.assertEqual(second["first_sample_with_local_workers"], 36)
        self.assertEqual(second["local_workers_at_cutoff"], 4)
        match["checkpoints"][-1]["tick"] = 32
        with self.assertRaises(ValueError):
            economy(match, game)

    def test_reject_mismatched_drills_and_drift_before_intervention(self):
        match = {
            "race": "Terran",
            "expand": True,
            "map_sha256": "map",
            "binary_sha256": "old",
            "seed": 3,
            "result": "Limit",
            "end_tick": 8,
            "loop_limit": 8,
            "study": {
                "start": 4,
                "frames": [
                    {
                        "tick": tick,
                        "neutral_tags": "a",
                        "digest": "d",
                        "units": [],
                        "commands": [],
                    }
                    for tick in (0, 4, 8)
                ],
            },
        }
        other = {**match, "binary_sha256": "new"}
        for mismatch in (
            {"siege": {"waves": []}},
            {"seed": 4},
            {"binary_sha256": "old"},
            {"support_tech": {}},
            {"map_sha256": "other"},
        ):
            with self.assertRaisesRegex(ValueError, "settings"):
                compare(match, other | mismatch)
        with (
            patch("growth_drill.replay", side_effect=[{"map": "one"}, {"map": "two"}]),
            self.assertRaisesRegex(ValueError, "replay maps"),
        ):
            compare(match, other)
        other["study"] = {
            "start": 4,
            "frames": [dict(f, digest="changed") for f in match["study"]["frames"]],
        }
        with self.assertRaisesRegex(ValueError, "observation"):
            compare(match, other)
