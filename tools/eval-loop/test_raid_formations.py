import json
import tempfile
import unittest
from pathlib import Path

from raid_formations import formation
from study_formations import fixtures

PROVENANCE = {"report": "control.json", "report_sha256": "a" * 64}

NATURAL = [1, False, 59, 50.0, 50.0, 1980.0, 0.0, None]
MAIN = [2, False, 59, 70.0, 70.0, 2000.0, 0.0, None]
STALKERS = [
    [11, False, 74, 58.0, 51.0, 155.0, 3.5, 23],
    [10, False, 74, 63.5, 52.0, 160.0, 0.0, None],
]
REAPERS = [
    [23, True, 49, 52.0, 52.0, 54.0, 0.0, None],
    [22, True, 49, 52.0, 49.0, 60.0, 0.0, None],
    [21, True, 49, 50.5, 50.5, 60.0, 0.0, None],
]
OTHER_UNITS = [
    [3, False, 1910, 51.0, 51.0, 200.0, 0.0, None],
    [24, True, 49, 50.0, 50.0, 0.0, 0.0, None],
    [25, True, 49, 70.0, 70.0, 60.0, 0.0, None],
]


def capture():
    return {
        "race": "Protoss",
        "opponent": "Terran",
        "player_id": 2,
        "expansion_base": 1,
        "seed": 1,
        "study": {
            "frames": [
                {"tick": 0},
                {"tick": 104, "units": [NATURAL, *STALKERS, *REAPERS]},
                {
                    "tick": 100,
                    "units": [NATURAL, MAIN, *STALKERS, *REAPERS, *OTHER_UNITS],
                    "digest": "source frame",
                    "queued": [[11, [23, 16]], [25, [16]]],
                    "commands": [{"tags": [10], "ability": 23}, {"tags": [25]}],
                },
                {"tick": 96, "units": [NATURAL, STALKERS[0], REAPERS[0]]},
            ]
        },
    }


class RaidFormationsTest(unittest.TestCase):
    def test_first_qualifying_frame_retains_geometry_and_source_evidence(self):
        fixture = formation(capture(), PROVENANCE, "4.10.0")
        self.assertEqual(fixture["tick"], 100)
        self.assertEqual(fixture["side"], 2)
        self.assertEqual(fixture["matchup"], "PvT")
        self.assertEqual(fixture["contact"]["anchor"]["source_tag"], 1)
        self.assertEqual(fixture["contact"]["provenance"], {**PROVENANCE, "seed": 1})
        self.assertEqual(fixture["contact"]["frame_digest"], "source frame")
        self.assertEqual(fixture["contact"]["observed_queues"], [[11, [23, 16]]])
        self.assertEqual(
            fixture["contact"]["observed_commands"], [{"tags": [10], "ability": 23}]
        )
        self.assertEqual(
            fixture["units"],
            [
                [1, 74, 6.5, 1.5],
                [1, 74, 1.0, 0.5],
                [2, 49, -6.5, 0.0],
                [2, 49, -5.0, -1.5],
                [2, 49, -5.0, 1.5],
            ],
        )
        self.assertEqual(fixture["contact"]["origin_xy"], [57.0, 50.5])
        roster = fixture["contact"]["roster"]
        self.assertEqual([unit["source_tag"] for unit in roster], [10, 11, 21, 22, 23])
        self.assertEqual(roster[1]["observed_health_shield"], 155.0)
        self.assertEqual(roster[1]["observed_cooldown"], 3.5)
        self.assertEqual(roster[1]["observed_order_target"], 23)

        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory)
            (folder / "raid.json").write_text(json.dumps(fixture))
            selected, invalid = fixtures(folder, "PvT")
        self.assertEqual(invalid, [])
        self.assertEqual([entry["fixture"] for entry in selected.values()], [fixture])

    def test_override_requires_an_exact_observation_with_both_sides(self):
        fixture = formation(capture(), PROVENANCE, "4.10.0", tick=96)
        self.assertEqual(fixture["tick"], 96)
        self.assertEqual(len(fixture["units"]), 2)
        with self.assertRaisesRegex(ValueError, "at recorded tick 97"):
            formation(capture(), PROVENANCE, "4.10.0", tick=97)
        with self.assertRaisesRegex(ValueError, "at recorded tick 0"):
            formation(capture(), PROVENANCE, "4.10.0", tick=0)

    def test_native_offset_limits_reject_overwide_selection(self):
        report = capture()
        frame = next(
            frame for frame in report["study"]["frames"] if frame["tick"] == 100
        )
        frame["units"] = [*frame["units"], [26, True, 49, 36.5, 50.0, 60.0, 0.0, None]]
        with self.assertRaisesRegex(ValueError, "exceeds native offset limits"):
            formation(report, PROVENANCE, "4.10.0")

    def test_fails_if_only_the_main_nexus_is_seen(self):
        report = capture()
        report["expansion_base"] = 999
        with self.assertRaisesRegex(ValueError, "no natural contact"):
            formation(report, PROVENANCE, "4.10.0")
