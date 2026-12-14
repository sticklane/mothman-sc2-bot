"""Offline fixture coverage for archived replay cues."""

import json
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory

from clips import ReplayCueError, cues

ARCHIVED_REPLAY = (
    Path(__file__).resolve().parents[1]
    / "runs/20261127_193747_iter87g_ship27_full/replays"
    / "001_Mothman-P_vs_AxeFighter_PersephoneAIE_v4.SC2Replay"
)


class ClipCueTests(unittest.TestCase):
    @unittest.skipUnless(ARCHIVED_REPLAY.is_file(), "needs local archive")
    def test_archived_replay(self):
        worker, clash = cues(ARCHIVED_REPLAY)
        self.assertEqual(worker["kind"], "early_worker_loss")
        self.assertEqual(worker["focus_loop"], 4430)
        self.assertEqual((worker["x"], worker["y"]), (70, 43))
        self.assertIn("player 1's Probe", worker["description"])
        self.assertEqual(clash["kind"], "main_clash")
        self.assertEqual(clash["focus_loop"], 18435)
        self.assertEqual((clash["x"], clash["y"]), (68.1, 105.6))

        for cue in (worker, clash):
            self.assertLessEqual(0, cue["start_loop"])
            self.assertLessEqual(cue["start_loop"], cue["focus_loop"])
            self.assertLessEqual(cue["focus_loop"], cue["end_loop"])
            self.assertLessEqual(cue["end_loop"], 18646)
            flags = dict(zip(cue["render_args"][::2], cue["render_args"][1::2]))
            self.assertEqual(Path(flags["--replay"]), ARCHIVED_REPLAY)
            self.assertEqual(int(flags["--start-loop"]), cue["start_loop"])
            end_frame = cue["start_loop"] + int(flags["--step"]) * (
                int(flags["--frames"]) - 1
            )
            self.assertLessEqual(cue["focus_loop"], end_frame)
            self.assertLessEqual(end_frame, cue["end_loop"])
            self.assertEqual(json.loads(json.dumps(cue)), cue)

    def test_invalid_replay(self):
        with TemporaryDirectory() as directory:
            path = Path(directory) / "invalid.SC2Replay"
            path.write_bytes(b"invalid MPQ data")
            with self.assertRaisesRegex(
                ReplayCueError, "Could not decode invalid.SC2Replay"
            ):
                cues(path)


if __name__ == "__main__":
    unittest.main()
