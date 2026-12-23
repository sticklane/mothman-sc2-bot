import unittest
from unittest.mock import patch

from growth_drill import compare, economy, run


class GrowthReview(unittest.TestCase):
    def test_cross_matchup_uses_distinct_opponent_and_departure_setting(self):
        import tempfile
        from pathlib import Path

        with (
            tempfile.TemporaryDirectory() as tmp,
            patch("growth_drill.resolve_map"),
            patch("growth_drill.run_match", return_value={}) as play,
        ):
            folder = Path(tmp)
            run(
                folder,
                folder / "arm",
                folder,
                "Zerg",
                8,
                True,
                opponent="Terran",
                wait=True,
            )
            self.assertEqual(play.call_args.args[2], "Zerg")
            self.assertEqual(play.call_args.args[5], "Terran")
            self.assertFalse(play.call_args.kwargs["support_tech"])
            self.assertTrue(play.call_args.kwargs["wait_for_support"])

    def test_win_uses_shared_clock_and_checks_replay(self):
        match = {
            "race": "Protoss",
            "expand": True,
            "map_sha256": "map",
            "player_id": 1,
            "binary_sha256": "old",
            "replay_sha256": "one",
            "seed": 1,
            "result": "Victory",
            "end_tick": 8,
            "loop_limit": 12,
            "study": {"start": 4},
        }
        other = dict(
            match, result="Limit", end_tick=12, binary_sha256="new", replay_sha256="two"
        )
        game = {
            "map": "one",
            "patch": "a",
            "build": "b",
            "bases": [],
            "end": 8,
            "result": [1, 2],
            "kills": [],
        }
        second = dict(
            game,
            end=12,
            result=[0, 0],
            kills=[
                [8, 1, "Probe", 0, 0, None, False],
                [12, 1, "Probe", 0, 0, None, False],
            ],
        )
        with (
            patch("growth_drill.trace_until_end", return_value=[{}, {}, {}]),
            patch("growth_drill.replay", side_effect=[game, second]),
            patch("growth_drill.first_change", return_value={"tick": 4}),
        ):
            review = compare(match, other, army=True)
            self.assertEqual(review["through"], 8)
            self.assertEqual(review["after"]["worker_losses"], 1)
            self.assertEqual(review["before"]["result"], "Victory")
            self.assertNotIn("workers", review["after"])
        with (
            patch("growth_drill.trace_until_end", return_value=[{}, {}, {}]),
            patch(
                "growth_drill.replay", side_effect=[dict(game, result=[2, 1]), second]
            ),
            patch("growth_drill.first_change", return_value={"tick": 4}),
            self.assertRaisesRegex(ValueError, "outcome"),
        ):
            compare(match, other, army=True)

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
        with (
            patch(
                "growth_drill.replay",
                return_value={
                    "map": "one",
                    "patch": "a",
                    "build": "b",
                    "bases": [],
                    "end": 8,
                },
            ),
            patch("growth_drill.economy"),
            patch("growth_drill.first_change") as first,
        ):
            self.assertEqual(compare(match, other, army=True)["command_source"], "army")
            self.assertEqual(first.call_args.kwargs["source"], 2)
            compare(match, other)
            self.assertEqual(first.call_args.kwargs["source"], 1)
        other["study"] = {
            "start": 4,
            "frames": [dict(f, digest="changed") for f in match["study"]["frames"]],
        }
        with self.assertRaisesRegex(ValueError, "observation"):
            compare(match, other)
