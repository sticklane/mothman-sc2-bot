import json
import tempfile
import unittest
from collections import Counter
from pathlib import Path

from fortified_contacts import export_game_fixtures, study, summarize


def game(*ticks):
    return {
        "end": 3000,
        "buildings": [[0, 2, "Nexus", 10, 15, 0, None, 24]],
        "positions": [
            p
            for t in ticks
            for p in (
                [t, 1, "Zergling", 10, 15, 30],
                [t, 2, "Zealot", 13, 15, 37],
            )
        ],
        "kills": [],
    }


class FortifiedTests(unittest.TestCase):
    def test_spatial_exposure_does_not_need_deaths(self):
        sample = game(240, 480, 1200)
        result = study(sample, 2)
        first, second = result["episodes"]
        self.assertEqual(
            (first["tick"], first["last_seen"], first["samples"]), (240, 480, 2)
        )
        self.assertEqual(second["tick"], 1200)
        self.assertEqual(first["attackers_at_start"], 1)
        self.assertEqual(summarize([result])["no_recorded_loss"], 2)

    def test_needs_fresh_opposing_positions_near_a_standing_building(self):
        sample = game(240, 480, 720)
        sample["buildings"][0][0] = 500
        sample["buildings"][0][5] = 800
        sample["positions"][-1][0] += 1
        sample["kills"].append([721, 1, "Zergling", 10, 15, "Zealot", False])
        self.assertEqual(study(sample, 2)["episodes"], [])
        sample["positions"][-1][0] = 720
        sample["positions"][-1][3] = 24
        self.assertEqual(study(sample, 2)["episodes"], [])
        sample["positions"][-1][3] = 13
        result = study(sample, 2)
        (event,) = result["episodes"]
        self.assertEqual(event["tick"], 720)
        self.assertFalse(event["building_completed"])

    def test_local_victim_counts_and_exact_building_death(self):
        sample = game(240, 720)
        sample["buildings"][0][6] = 720
        sample["kills"] = [
            [240, 1, "Zergling", 10, 15, "Zealot", False],
            [300, 1, "Zergling", 10, 15, "Probe", False],
            [400, 2, "Zealot", 13, 15, "Roach", False],
            [500, 2, "Probe", 15, 15, "Zergling", False],
            [600, 1, "Drone", 15, 15, "Zealot", False],
            [700, 2, "Probe", 40, 15, "Zergling", False],
            [720, 2, "Nexus", 10, 15, "Zergling", True],
            [756, 2, "Probe", 15, 15, "Zergling", False],
        ]
        (event,) = study(sample, 2)["episodes"]
        self.assertEqual(
            event["outcome"],
            {
                "through": 755,
                "complete": True,
                "building_removed": True,
                "building_destroyed": True,
                "attacker_losses": 1,
                "defender_losses": 1,
                "worker_kills": 1,
            },
        )

    def test_uncredited_removal_does_not_count_as_enemy_destruction(self):
        sample = game(240)
        sample["buildings"][0][5:7] = [None, 300]
        (event,) = study(sample, 2)["episodes"]
        self.assertFalse(event["building_completed"])
        self.assertTrue(event["outcome"]["building_removed"])
        self.assertFalse(event["outcome"]["building_destroyed"])

    def test_censored_followup_does_not_imply_no_losses(self):
        sample = game(2880)
        result = study(sample, 2)
        summary = summarize([result])
        self.assertEqual(summary["episodes"], 1)
        self.assertEqual(summary["incomplete_followup"], 1)
        self.assertNotIn("no_recorded_loss", summary)

    def test_export_uses_first_eligible_completed_and_all_eligible_unfinished(self):
        sample = game(240, 960, 1680, 2400)
        sample["patch"] = "5.0.15"
        sample["buildings"][0][5] = 1200
        sample["positions"].extend(
            [
                [240, 1, "Zergling", 13, 15, 55],
                [240, 2, "Stalker", 13, 16, 56],
                [240, 2, "Probe", 13, 17, 57],
                [240, 1, "Mutalisk", 13, 18, 58],
                [240, 2, "Zealot", 10, 16, 59],
            ]
        )
        for point in sample["positions"]:
            if point[2] == "Zergling" and point[-1] == 30:
                point[3] = 14
        sample["positions"].sort(key=lambda p: p[0])
        row = dict(
            study(sample, 2),
            side=2,
            key="proexample",
            map="Trace",
            name="Protoss player",
            opp="Zerg player",
        )
        for event in row["episodes"]:
            del event["outcome"]
        counts = Counter()
        with tempfile.TemporaryDirectory() as folder:
            export_game_fixtures(sample, row, Path(folder), counts)
            fixtures = sorted(
                (json.loads(path.read_text()) for path in Path(folder).glob("*.json")),
                key=lambda fixture: fixture["tick"],
            )
        self.assertEqual(
            [(f["tick"], f["contact"]["variant"]) for f in fixtures],
            [(240, "unfinished"), (960, "unfinished"), (1680, "completed")],
        )
        self.assertEqual(counts["completed_skipped_per_game_cap"], 1)
        first = fixtures[0]
        self.assertEqual(first["units"][0], [2, 59, 0, 0])
        self.assertIn([2, 74, 3, 1], first["units"])
        self.assertEqual(first["side"], 1)
        self.assertEqual(first["contact"]["provenance"]["replay_sha256"], "example")
        self.assertEqual(len(first["units"]), len(first["contact"]["roster"]))
        self.assertNotIn("structure_vitals", first)
        self.assertEqual(
            {e["type"] for e in first["contact"]["excluded_tracker_rows_within_12"]},
            {"Probe", "Mutalisk", "Zealot"},
        )

    def test_export_rejects_a_contact_outside_the_tight_radius(self):
        sample = game(240)
        sample["patch"] = "5.0.15"
        sample["positions"][0][3] = 16
        row = dict(study(sample, 2), side=2, key="proexample", map="Trace")
        counts = Counter()
        with tempfile.TemporaryDirectory() as folder:
            export_game_fixtures(sample, row, Path(folder), counts)
            self.assertEqual(list(Path(folder).iterdir()), [])
        self.assertEqual(counts["completed_without_usable_sample"], 1)


if __name__ == "__main__":
    unittest.main()
