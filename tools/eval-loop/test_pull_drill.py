import json
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

from native_opening import sha256
from pull_drill import run


class PullDrillTests(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.arena = Path(tmp.name)
        (self.arena / "maps").mkdir()
        map_path = self.arena / "maps" / "fixture.SC2Map"
        map_path.write_bytes(b"map")
        self.binary = self.arena / "siege"
        self.binary.write_bytes(b"binary")
        self.output = self.arena / "pair"
        self.spec = {
            "map": map_path.name,
            "map_sha256": sha256(map_path),
            "race": "Zerg",
            "opponent": "Protoss",
            "seed": 99,
            "caps": [540, 260, 900],
            "difficulty": 7,
            "limit": 1200,
            "gas": True,
            "expand": True,
            "study_from": 4,
            "anchor": [15, 20],
            "waves": [
                {"ally": False, "dy": 3},
                {"ally": True, "dy": -4},
                {"ally": True, "dy": -5},
            ],
        }

    def match(self, *args, replay, **kwargs):
        return {
            "siege": {"anchor": [15, 20], "home": [70, 80]},
            "player_id": 1,
            "binary_sha256": sha256(args[0]),
            "map_sha256": sha256(args[1]),
            "replay_path": str(replay),
            "replay_sha256": "placeholder",
        }

    @patch("pull_drill.review", return_value={"test": True})
    @patch("pull_drill.run_match")
    def test_pair_freezes_settings_and_offsets_only_first_allied_wave(
        self, match, review
    ):
        match.side_effect = self.match
        result = run(self.spec, self.binary, self.arena, self.output, dy=1.25)
        self.assertEqual(result, {"test": True})
        self.assertEqual(match.call_count, 2)
        control, pursue = [call.kwargs for call in match.call_args_list]
        self.assertFalse(control.pop("pursue_worker"))
        self.assertTrue(pursue.pop("pursue_worker"))
        self.assertEqual(control.pop("replay"), self.output / "control.SC2Replay")
        self.assertEqual(pursue.pop("replay"), self.output / "pursue.SC2Replay")
        self.assertEqual(control, pursue)
        self.assertEqual([wave["dy"] for wave in control["waves"]], [3, -2.75, -5])
        self.assertEqual(self.spec["waves"][1]["dy"], -4)
        self.assertEqual(review.call_args.kwargs, {"center": self.spec["anchor"]})
        self.assertEqual(
            json.loads((self.output / "comparison.json").read_text()), result
        )

    @patch("pull_drill.review", return_value={})
    @patch("pull_drill.run_match")
    def test_solo_attack_policy_is_independent(self, match, review):
        with self.assertRaisesRegex(ValueError, "one movement policy"):
            run(
                self.spec,
                self.binary,
                self.arena,
                self.output,
                yield_ground=True,
                break_chase=True,
            )
        match.assert_not_called()
        match.side_effect = self.match
        run(self.spec, self.binary, self.arena, self.output, break_chase=True)
        self.assertEqual(
            [call.kwargs["break_chase"] for call in match.call_args_list], [False, True]
        )
        self.assertFalse(
            any(
                c.kwargs["yield_ground"] or c.kwargs["pursue_worker"]
                for c in match.call_args_list
            )
        )

    @patch("pull_drill.review", return_value={})
    @patch("pull_drill.run_match")
    def test_yield_runs_separately(self, match, review):
        match.side_effect = self.match
        # The computer supplies all defenders when the trace has workers only.
        self.spec["waves"] = self.spec["waves"][1:]
        run(self.spec, self.binary, self.arena, self.output, yield_ground=True)
        self.assertEqual(
            [call.kwargs["yield_ground"] for call in match.call_args_list],
            [False, True],
        )
        self.assertFalse(
            any(call.kwargs["pursue_worker"] for call in match.call_args_list)
        )
        self.assertTrue((self.output / "yield.json").is_file())

    @patch("pull_drill.run_match")
    def test_preserves_native_caps_without_rounding(self, match):
        self.spec["caps"][0] += 0.25
        with self.assertRaisesRegex(ValueError, "integral action caps"):
            run(self.spec, self.binary, self.arena, self.output)
        match.assert_not_called()

    @patch("pull_drill.run_match")
    def test_rejects_different_map_before_starting_sc2(self, match):
        self.spec["map_sha256"] = "wrong"
        with self.assertRaisesRegex(ValueError, "map hash"):
            run(self.spec, self.binary, self.arena, self.output)
        match.assert_not_called()

    @patch("pull_drill.run_match")
    def test_keeps_control_report_when_anchor_is_wrong(self, match):
        def off_anchor(*args, **kwargs):
            report = self.match(*args, **kwargs)
            report["siege"]["anchor"] = [10, 20]
            return report

        match.side_effect = off_anchor
        with self.assertRaisesRegex(ValueError, "control siege anchor"):
            run(self.spec, self.binary, self.arena, self.output)
        match.assert_called_once()
        self.assertTrue((self.output / "control.json").is_file())
        self.assertFalse((self.output / "comparison.json").exists())
