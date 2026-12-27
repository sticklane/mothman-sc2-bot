import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import queen_defense as drill


class QueenDefenseTests(unittest.TestCase):
    def test_review_and_partial_trials_never_launch_or_overwrite(self):
        with (
            tempfile.TemporaryDirectory() as tmp,
            patch.object(drill, "run_match") as play,
        ):
            arm = Path(tmp)
            path = arm / "fast" / "trial.json"
            with self.assertRaises(FileNotFoundError):
                drill.trial((arm, "binary"), "fast", arm / drill.MAP, "map", True)
            self.assertFalse(path.parent.exists())
            path.parent.mkdir()
            replay = path.with_suffix(".SC2Replay")
            replay.write_bytes(b"incomplete trial")
            with self.assertRaises(FileNotFoundError):
                drill.trial((arm, "binary"), "fast", arm / drill.MAP, "map", False)
            self.assertEqual(replay.read_bytes(), b"incomplete trial")
            play.assert_not_called()

    def test_receipt_rejects_wave_and_replay_drift(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "trial.json"
            replay = path.with_suffix(".SC2Replay")
            replay.write_bytes(b"replay")
            _, _, waves = drill.setup("split")
            self.assertEqual(
                [(w["tick"], w["kind"]) for w in waves],
                [
                    (6792, drill.TEMPEST),
                    (7784, drill.TEMPEST),
                    (6792, drill.BANSHEE),
                ],
            )
            siege = {"home": drill.HOME, "waves": waves}
            game = {
                "binary_sha256": "binary",
                "study": {"start": 4},
                "replay_path": str(replay),
                "replay_sha256": drill.sha256(replay),
                "siege": siege,
            }
            path.write_text(json.dumps(game))
            self.assertEqual(
                drill.verify(path, {"binary_sha256": "binary"}, siege), game
            )
            with self.assertRaisesRegex(ValueError, "different siege"):
                drill.verify(path, {}, {**siege, "waves": waves[:-1]})
            replay.write_bytes(b"changed")
            with self.assertRaisesRegex(ValueError, "replay hash mismatch"):
                drill.verify(path, {}, siege)

    def test_readiness_and_losses_stay_within_common_tick(self):
        queen = [1, False, drill.QUEEN, 20, 30, 175]
        tempest = [2, True, drill.TEMPEST, 40, 30, 200]
        late_queen = [3, False, drill.QUEEN, 20, 30, 175]
        frames = [
            {"tick": 4, "units": [tempest], "commands": []},
            {
                "tick": 8,
                "units": [queen],
                "commands": [
                    {"ability": drill.TRAIN_QUEEN, "code": 1, "tags": [11]},
                    {"ability": drill.TRAIN_QUEEN, "code": 2, "tags": [12]},
                ],
            },
            {"tick": 12, "units": [queen, tempest], "commands": []},
            {"tick": 16, "units": [queen, late_queen], "commands": []},
        ]
        game = {
            "study": {"frames": frames},
            "stats": {"expansion_complete": 8},
            "siege": {"waves": [{"kind": drill.TEMPEST, "tick": 8}]},
        }
        outcome = {
            "ours": {"losses": {"Drone": 2}},
            "enemy": {"losses": {"Tempest": 1}},
            "trade": 10,
        }
        result = drill.evidence(game, outcome, 12)
        self.assertEqual(result["accepted_train_queen"], [{"tick": 8, "halls": [11]}])
        self.assertEqual(
            result["queen_ready"],
            [
                {
                    "tag": 1,
                    "tick": 8,
                    "ticks_after_natural": 0,
                    "ticks_before_contact": 4,
                }
            ],
        )
        self.assertEqual(
            result["first_visible_wave_type_at_or_after_arrival"]["tick"], 12
        )
        self.assertEqual(
            result["enemy_credited_losses"], {"Drone": 2, "Queen": 0, "Hatchery": 0}
        )
        self.assertEqual(result["wave_flyer_kills"], {"Tempest": 1})
