import unittest
from unittest.mock import patch

from maxout_ladder import STOP, ladder_side, phase_cell, report


def terran(sha, **fields):
    return dict(
        sha=sha,
        side=1,
        matchup="TvZ",
        year=2026,
        through=STOP + 1344,
        end=STOP + 1344,
        commands_available=True,
        mechanics_available=["scan", "mule"],
        opportunities=[{"tick": 0, "loops": {"orbital": 0}, "count": {"orbital": 1}}],
        events=[
            {"tick": STOP, "mechanic": "scan", "status": "attempt"},
            {"tick": STOP + 1, "mechanic": "mule", "status": "confirmed"},
            {"tick": STOP + 1, "mechanic": "mule", "status": "attempt"},
        ],
        **fields,
    )


class LadderMacro(unittest.TestCase):
    def test_first_phase_includes_boundary_and_partial_second_phase_uses_live_minutes(
        self,
    ):
        row = terran("a")
        self.assertEqual(phase_cell([row], "scan", 0), "0.200 (1 in 5.0, 1/1)")
        self.assertEqual(phase_cell([row], "scan", STOP), "0.000 (0 in 1.0, 0/1)")
        self.assertEqual(phase_cell([row], "mule", STOP), "1.000 (1 in 1.0, 1/1)")
        row["commands_available"] = False
        self.assertEqual(phase_cell([row], "scan", STOP), "n/a")
        row["opportunities"] = []
        self.assertEqual(phase_cell([row], "mule", STOP), "n/a")

    def test_rush_random_is_compared_as_terran_and_short_exports_are_rejected(self):
        pro = [terran("a", split="train"), terran("b", split="validation")]
        ladder = [terran("c", cohort="Mothman-XR")]
        text = report(pro, ladder, 2025)
        self.assertIn(
            "| TvZ | MULE | 1.000 (1 in 1.0, 1/1) | n/a | 1.000 (1 in 1.0, 1/1) |", text
        )
        ladder[0]["through"] = STOP
        with self.assertRaisesRegex(ValueError, "ten minutes"):
            report(pro, ladder, 2025)

    @patch("maxout_ladder.decode")
    def test_pin_requires_the_resolved_matchup(self, decode):
        decode.return_value = [terran("a")]
        pin = {
            "path": "replay",
            "sha": "a",
            "cohort": "Mothman-X",
            "side": 1,
            "matchup": "PvZ",
        }
        with self.assertRaisesRegex(ValueError, "mismatch"):
            ladder_side(pin)
        decode.assert_called_once_with("replay", expected_sha="a", through=2 * STOP)
        with self.assertRaisesRegex(ValueError, "digest"):
            ladder_side({**pin, "sha": None})
        with self.assertRaisesRegex(ValueError, "resolved race"):
            ladder_side({**pin, "cohort": "Mothman-T"})
