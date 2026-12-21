"""Check site identity, attribution and time boundaries after a retreat."""

import hashlib
import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from fight_history import Replay
from fight_outcomes import follow, outcomes


class OutcomeTests(unittest.TestCase):
    def setUp(self):
        self.replay = Replay(
            Path("duel.SC2Replay"),
            120,
            "SC2",
            bases={1: ("Terran", 33, 138), 2: ("Zerg", 142, 33)},
        )
        self.fronts = []
        for i, x in enumerate((40, 90)):
            a, b = 2 * i + 1, 2 * i + 2
            self.replay.births[a] = (18, 1, "marine", x, 20)
            self.replay.births[b] = (18, 2, "zergling", x + 2, 20)
            self.fronts.append(
                {
                    "starting_tags": [[2**32 + a], [2**32 + b]],
                    "positions": [[[48, x, 20]], [[105, x + 2, 20]]],
                    "site": [x, 20],
                }
            )
        self.fronts[0].update(end_loop=12, result="loss", reason="position conceded")
        self.game = {
            "engine": "SC2",
            "race": "Terran",
            "enemy_race": "Zerg",
            "start_loop": 20,
            "end_loop": 100,
            "p1_start_xy": [33.5, 138.5],
            "concurrent": {"valid": True, "fights": self.fronts},
        }

    def test_late_crossfire_does_not_rewrite_local_result(self):
        self.replay.deaths = {1: 100, 2: 32, 3: 101, 4: 75}
        self.replay.killers = {1: 4, 2: 1, 3: 4, 4: 1}
        first, second = outcomes(self.game, self.replay)
        before, after = json.loads(first["death_events"])
        self.assertEqual(
            (before["loop"], before["side"], before["late"]), (12, "enemy", False)
        )
        self.assertEqual((after["loop"], after["tag"], after["late"]), (80, 1, True))
        self.assertEqual((after["killer_site"], after["killer_side"]), (2, "enemy"))
        self.assertEqual(after["starting_killer"], "zergling")
        self.assertEqual(len(json.loads(second["death_events"])), 1)
        self.assertEqual(first["our_late_deaths"], 1)
        self.assertEqual(first["enemy_late_deaths"], 0)
        self.assertEqual(first["our_losses_to_other_sites"], 1)
        self.assertEqual(first["our_kills_elsewhere"], 1)
        self.assertEqual(first["our_kills_here"], 1)
        self.assertEqual(json.loads(first["our_losses_by_enemy_site"]), {"2": 1})
        self.assertEqual(first["loops_after_result"], 68)
        self.assertIsNone(second["loops_after_result"])
        self.assertEqual(second["our_deaths"], 0)
        self.assertEqual(second["enemy_deaths"], 1)
        self.assertEqual(self.fronts[0]["result"], "loss")

    def test_death_events_keep_starting_role_and_form_at_death(self):
        self.replay.births[1] = (18, 1, "hellion", 40, 20)
        self.replay.changes = [(30, 1, "hellbat"), (60, 1, "hellion")]
        self.replay.deaths = {1: 40}
        first, second = outcomes(self.game, self.replay)
        (dead,) = json.loads(first["death_events"])
        self.assertEqual((dead["starting_unit"], dead["unit"]), ("hellion", "hellbat"))
        self.assertIsNone(dead["starting_killer"])
        self.assertIsNone(dead["killer_site"])
        self.assertEqual(json.loads(second["death_events"]), [])

    def test_worker_death_requires_a_death_event_in_worker_form(self):
        self.replay.births[1] = (18, 1, "drone", 40, 20)
        self.replay.births[3] = (18, 1, "drone", 90, 20)
        self.replay.deaths = {1: 70, 3: 80}
        self.replay.killers = {1: 3, 3: 3}
        self.replay.changes = [(50, 1, "droneburrowed"), (77, 3, "extractor")]
        first, second = outcomes(self.game, self.replay)
        self.assertEqual(first["original_worker_deaths"], 1)
        self.assertEqual(first["our_friendly_fire_deaths"], 1)
        (hit,) = json.loads(first["friendly_fire_events"])
        self.assertEqual((hit["from_site"], hit["loop"]), (2, 50))
        self.assertEqual(second["our_friendly_fire_deaths"], 0)
        self.assertEqual(second["original_worker_deaths"], 0)
        del self.replay.deaths[1]
        self.assertEqual(
            outcomes(self.game, self.replay)[0]["original_worker_deaths"], 0
        )

    def test_missing_killer_and_unrelated_death(self):
        self.replay.deaths = {1: 50, 5: 51}
        self.replay.killers = {5: 3}
        first, second = outcomes(self.game, self.replay)
        self.assertEqual(first["our_deaths_unattributed"], 1)
        self.assertEqual(first["our_losses_to_other_sites"], 0)
        self.assertEqual(second["our_kills_elsewhere"], 0)

    def test_archive_requires_complete_start_from_both_players(self):
        for f in self.fronts:
            f.pop("starting_tags")
        snap = {"loop": 24, "p2_loop": 24, "p2_source": "owner"}
        for side in (1, 2):
            snap[f"p{side}"] = [
                {"tag": tag, "x": x, "y": y}
                for tag, (_, z, _, x, y) in self.replay.births.items()
                if z == side
            ]
        self.game["fight_snapshots"] = {"start": snap}
        self.assertEqual(len(outcomes(self.game, self.replay)), 2)
        snap["p2"].pop()
        with self.assertRaisesRegex(ValueError, "incomplete"):
            outcomes(self.game, self.replay)

    def test_missing_or_changed_replay_is_rejected(self):
        with tempfile.TemporaryDirectory() as folder:
            f = Path(folder) / "duel.SC2Replay"
            f.write_bytes(b"first")
            self.game.update(
                fight_replay=str(f),
                fight_replay_sha256=hashlib.sha256(b"first").hexdigest(),
            )
            with patch("fight_outcomes.read_replay", return_value=self.replay):
                follow(self.game, f.parent)
                self.assertTrue(self.fronts[0]["outcomes"]["checksum_verified"])
                f.write_bytes(b"replacement")
                with self.assertRaisesRegex(ValueError, "changed"):
                    follow(self.game, f.parent)

    def test_reject_group_overlap_truncation_and_transfer(self):
        self.replay.end = 99
        with self.assertRaises(ValueError):
            outcomes(self.game, self.replay)
        self.replay.end = 100
        self.replay.transfers = [(80, 2)]
        with self.assertRaises(ValueError):
            outcomes(self.game, self.replay)
        self.replay.transfers = []
        self.fronts[1]["starting_tags"][0] = [1]
        with self.assertRaises(ValueError):
            outcomes(self.game, self.replay)
