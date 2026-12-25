import json
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

from rust_outcome import compare_pair


def game(end=16, result="Limit", **settings):
    return {
        "binary_sha256": "binary",
        "replay_sha256": "replay",
        "replay_path": "game.SC2Replay",
        "map": "Test.SC2Map",
        "map_sha256": "map",
        "opponent": "Terran",
        "race": "Protoss",
        "player_id": 1,
        "seed": 8,
        "caps": [540, 260, 900],
        "end_tick": end,
        "loop_limit": 16,
        "result": result,
        "checkpoints": [
            {"tick": tick, "used": 12 + tick, "workers": 12, "army": 0}
            for tick in (0, 8, 16)
            if tick <= end
        ],
        "score": {"player_id": 1, "collected_minerals": 10},
        "study": {
            "start": 4,
            "frames": [
                {"tick": tick, "digest": "start", "units": [], "commands": []}
                for tick in range(0, end + 1, 4)
            ],
        },
        "stats": {"rejected": {}, "delayed_errors": {}, "first_army": 8},
        **settings,
    }


class RustOutcomeTests(unittest.TestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.before = Path(temp.name) / "before.json"
        self.after = Path(temp.name) / "after.json"

    def compare(self, before, after):
        self.before.write_text(json.dumps(before))
        self.after.write_text(json.dumps(after))
        return compare_pair(self.before, self.after)

    def test_terminal_game_bounds_scores_but_keeps_later_shared_order(self):
        before, after = (
            game(),
            game(12, "Victory", rush={"exit": {"launched": {"tick": 8}}}),
        )
        after["study"]["frames"][2]["commands"] = [{"source": 1, "code": 1}]
        before["stats"]["charged_events"] = 2
        deaths = [(8, 2, "SCV", 0, 0, None, False), (12, 1, "Probe", 0, 0, None, False)]
        with (
            patch("route_stalls.replay", return_value={"kills": deaths}),
            patch("rust_outcome._streams") as streams,
        ):
            archive = streams.return_value.__enter__.return_value
            archive.read_file.return_value = json.dumps(
                {"Players": [{"PlayerID": 2, "APM": 10}, {"PlayerID": 1, "APM": 20}]}
            ).encode()
            streams.return_value.__enter__.return_value = archive, None, None
            outcome = self.compare(before, after)
        self.assertEqual(outcome["comparison_tick"], 8)
        self.assertEqual(outcome["supply"], [20, 20])
        self.assertEqual(outcome["results"], ["Limit", "Victory"])
        self.assertEqual(outcome["mining"]["minerals"]["collected"], [None, None])
        self.assertEqual(outcome["change"]["tick"], 8)
        self.assertEqual(outcome["after"]["trade"], 50)
        self.assertEqual(outcome["after"]["ours"]["worker_losses"], 0)
        self.assertEqual(outcome["after"]["enemy"]["worker_losses"], 1)
        self.assertEqual(outcome["after"]["rush_exit"], {"launched": {"tick": 8}})
        self.assertEqual(outcome["before"]["first_army_seconds"], 0.36)
        self.assertEqual(outcome["before"]["apm"]["charged_events_per_minute"], 168)
        self.assertEqual(outcome["after"]["apm"]["replay_apm"], 20)
        self.assertEqual(
            outcome["after"]["apm"]["accepted_unit_orders_per_minute"], 112
        )

    def test_mismatched_settings_or_initial_observation(self):
        for field, value in (
            ("seed", 9),
            ("race", "Zerg"),
            ("map_sha256", "other"),
            ("loop_limit", 20),
        ):
            with self.subTest(field=field), self.assertRaisesRegex(ValueError, field):
                self.compare(game(), game(**{field: value}))
        after = game()
        after["study"]["frames"][1]["digest"] = "other"
        with self.assertRaisesRegex(ValueError, "state diverged before order at 4"):
            self.compare(game(), after)

    @patch("rust_outcome.action_rates", return_value={})
    @patch("route_stalls.replay")
    def test_cross_build_checks_shared_fields_and_spawn(self, replay, _rates):
        before, after = game(), game(binary_sha256="new")
        for row in (before, after):
            for frame in row["study"]["frames"]:
                frame.update(bank=[50, 0], digest=row["binary_sha256"])
        sample = {"bases": {"1": ["Nexus", 10, 20]}, "kills": []}
        replay.return_value = sample
        self.assertIsNone(self.compare(before, after)["change"])
        replay.side_effect = [sample, dict(sample, bases={"1": ["Nexus", 20, 10]})]
        with self.assertRaisesRegex(ValueError, "different starting bases"):
            self.compare(before, after)
        for key in ("bank", "units"):
            frame = after["study"]["frames"][1]
            with (
                patch.dict(frame, {key: [1]}),
                self.assertRaisesRegex(ValueError, "state diverged before order at 4"),
            ):
                self.compare(before, after)
