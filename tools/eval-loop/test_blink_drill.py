"""Test the Blink drill's pairing and readback without starting SC2."""

import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import blink_drill as drill
from tools import native_register


def row(arm, candidate_position=2.0):
    seed, xy = drill.REFERENCE
    candidate = arm == "candidate"
    return {
        "id": drill.CASE, "challenger": arm, "opponent_mode": "dummy",
        "duel_seed": seed, "p1_start_xy": xy, "formation_check": {"center": drill.CENTER, "displaced": []},
        "opening_condition": {
            "p2_observed_loop": 192,
            "rosters": [[[74, candidate_position if candidate else 2.0]], [[110, 5.0]]],
        },
        "p1_start_types": {"stalker": 12}, "p2_start_types": {"roach": 16, "ravager": 3},
        "applied_p1_upgrade_ids": [87], "applied_p2_upgrade_ids": [2],
        "start_loop": 192, "end_loop": 592, "end_reason": "ko_eliminated",
        "p1_bot": arm, "winner": "Mothman" if candidate else "MicroDummy",
        "p1_alive_cnt": 5 if candidate else 0, "p2_alive_cnt": 0 if candidate else 3,
        "p1_lost_val": 1400 if candidate else 2400, "p2_lost_val": 2550 if candidate else 2000,
        "p1_ability_accepted": {"23": 40, "3674": 1, "1442": 2 if candidate else 0},
        "p1_ability_rejected": {"3687": 1},
        "p1_ability_reject_codes": {"3687": 9},
        "p2_ravager_bile": {"casts": [{"result": 1}], "effects": [{"point": [1, 2]}]},
    }


class BlinkDrillTest(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.arena = Path(scratch.name)
        (self.arena / "maps").mkdir()
        (self.arena / "maps" / drill.MAP).write_bytes(b"mock map")
        self.out = self.arena / "drill"

    def run_pair(self, candidate_position=2.0):
        def stage_folder(out, profile, arm, package):
            (out / profile / "bots" / arm).mkdir(parents=True)

        def play(directory, command, expected):
            self.assertEqual(expected, drill.REFERENCE[1])
            self.assertEqual(command[command.index("--opponent") + 1], "dummy")
            self.assertIn("--dummy-ravager-bile", command)
            (directory / "replays").mkdir(parents=True)
            (directory / "replays/result.SC2Replay").write_bytes(b"mock replay")
            return {"engine": "mock", "map": drill.MAP, "scenarios": [row(directory.name, candidate_position)]}

        archives = {arm: self.arena / f"{arm}.zip" for arm in drill.ARMS}
        with (patch.object(native_register, "verify_archive", side_effect=[b"control", b"candidate"]) as verify,
              patch.object(drill, "stage", side_effect=stage_folder) as stage,
              patch.object(drill, "play_side", side_effect=play)):
            report = drill.run(self.out, self.arena, archives, [drill.REFERENCE], bile=True)
            self.assertEqual([call.args for call in verify.call_args_list], [
                (archives[arm], drill.PROFILE) for arm in drill.ARMS
            ])
            self.assertEqual([call.args[2] for call in stage.call_args_list], list(drill.ARMS))
            return report

    def test_pairs_the_same_observation_and_preserves_signed_receipts(self):
        report = self.run_pair()
        self.assertEqual(json.loads((self.out / "summary.json").read_text()), report)
        (pair,) = report["pairs"]
        self.assertEqual(pair["control"]["orders"]["attack"]["accepted"], 41)
        self.assertEqual(pair["candidate"]["rejected_codes"], {"3687": 9})
        self.assertEqual(pair["change"]["net_trade"], 1550)
        self.assertEqual(pair["change"]["our_loss"], -1000)
        self.assertEqual(pair["change"]["p1_win"], 1)
        self.assertEqual(pair["change"]["orders"]["blink"], {"accepted": 2, "rejected": 0, "unconfirmed": 0})

    def test_rejects_even_a_small_initial_position_difference(self):
        with self.assertRaisesRegex(ValueError, "unmatched initial owner observations"):
            self.run_pair(candidate_position=2.125)
        self.assertFalse((self.out / "summary.json").exists())


if __name__ == "__main__":
    unittest.main()
