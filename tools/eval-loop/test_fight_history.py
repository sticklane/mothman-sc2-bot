"""Time boundaries and provenance for the historical combat benchmark."""

import hashlib
import json
import tempfile
import unittest
from collections import Counter
from pathlib import Path
from unittest.mock import patch

from fight_history import Replay, eligible, history, reconstruct


class FightHistoryTest(unittest.TestCase):
    def setUp(self):
        self.row = {
            "id": "fight",
            "terrain": "high-ground-ramp",
            "category": "skirmish",
            "start_loop": 20,
            "end_loop": 520,
            "race": "Terran",
            "enemy_race": "Zerg",
            "scoring_mode": "combat",
            "opponent_mode": "dummy",
            "winner": "Mothman",
            "win_type": "ko",
            "p1_start_xy": [33.5, 138.5],
            "p1_start_cnt": 1,
            "p2_start_cnt": 1,
            "p1_start_types": {"ghost": 1},
            "p2_start_types": {"viper": 1},
            "p1_upgrades": [],
            "p2_upgrades": [],
            "applied_p1_upgrade_ids": [],
            "applied_p2_upgrade_ids": [],
            "p1_alive_cnt": 1,
            "p2_alive_cnt": 0,
        }
        self.spec = {
            "id": "fight",
            "our_race": "Terran",
            "enemy_race": "Zerg",
            "p1_energy": {"ghost": 94},
        }
        self.game = Replay(
            Path("example"),
            520,
            "SC2_x64_Base75689",
            bases={1: ("Terran", 33, 138), 2: ("Zerg", 142, 33)},
            births={111: (18, 1, "ghost", 72, 88), 222: (18, 2, "viper", 84, 89)},
            deaths={222: 199, 111: 200},
        )

    def sample(self, estimate=False):
        return reconstruct(self.game, self.row, self.spec, estimate)

    def test_setup_attackers_must_be_gone_at_release(self):
        self.game.births[333] = (12, 2, "broodling", 79, 88)
        with self.assertRaisesRegex(ValueError, "Broodling alive"):
            self.sample()
        self.game.deaths[333] = self.row["start_loop"]
        self.game.births[444] = (21, 2, "broodling", 79, 88)
        self.assertEqual(self.sample()["start_loop"], 20)

    def test_boundary_and_estimates(self):
        self.assertIsNone(eligible(self.row, self.spec))
        self.game.changes.append((200, 111, "archon"))
        sample = self.sample()
        self.assertEqual(sample["start_loop"], 20)
        self.assertEqual(sample["loops"], 179)
        self.assertEqual(sample["p1"], [{"id": 111, "x": 72, "y": 88, "type": "ghost"}])
        self.assertEqual(sample["p1_dead"], [])
        self.assertEqual(sample["p2_dead"], [222])
        self.assertFalse(sample["energy_estimated"])
        enriched = self.sample(True)
        self.assertTrue(enriched["energy_estimated"])
        self.assertEqual(enriched["p1"][0]["energy"], 94)
        self.assertEqual(enriched["p2"][0]["energy"], 140)

    def test_early_ko_must_match_survivors(self):
        self.row.update(end_loop=105, win_type="timeout")
        self.assertEqual(eligible(self.row, self.spec), "short")
        self.row["win_type"] = "ko"
        with self.assertRaisesRegex(ValueError, "incomplete KO"):
            self.sample()
        self.game.deaths[222] = 105
        self.assertEqual(self.sample()["loops"], 85)

    def test_exclusions(self):
        for override in (
            {"allow_macro": True},
            {"opponent_mode": "self"},
            {"scoring_mode": "macro"},
            {"race": "Protoss"},
            {"p1_upgrades": ["stim"]},
            {"p2_start_cnt": 2},
        ):
            self.assertTrue(eligible(self.row | override, self.spec))
        self.assertEqual(
            eligible(self.row, self.spec | {"p2_loaded_transports": [1]}), "cargo"
        )

    def test_foreign_or_incomplete(self):
        for key, val in [
            ("bases", {}),
            ("births", {}),
            ("end", 519),
            ("transfers", [(119, 111)]),
            ("changes", [(26, 222, "archon")]),
        ]:
            with (
                self.subTest(key=key),
                patch.object(self.game, key, val),
                self.assertRaises(ValueError),
            ):
                self.sample()

    def test_merge_inside_label_window(self):
        self.game.births[333] = (199, 2, "archon", 84, 88)
        with self.assertRaisesRegex(ValueError, "merge"):
            self.sample()
        self.game.births[333] = (200, 2, "archon", 84, 88)
        self.assertEqual(self.sample()["p2_dead"], [222])

    def test_modes_do_not_change_start_type(self):
        self.game.births[111] = (18, 1, "siegetank", 72, 88)
        self.row["p1_start_types"] = {"siege-tank-sieged": 1}
        self.game.changes = [(20, 111, "siegetanksieged"), (23, 111, "siegetank")]
        self.assertEqual(self.sample()["p1"][0]["type"], "siege-tank-sieged")

    def test_archive_provenance(self):
        with (
            tempfile.TemporaryDirectory() as tmp,
            patch("fight_history.read_replay", return_value=self.game),
        ):
            root = Path(tmp)
            run = root / "test"
            folder = run / "baseline"
            replays = folder / "replays"
            replays.mkdir(parents=True)
            (replays / "arena_dummy_Terran_vs_Zerg_b0.SC2Replay").touch()
            (run / "job.json").write_text(json.dumps({"baseline": "a"}))
            report = {
                "mode": "duel",
                "opponent_mode": "dummy",
                "rev_id": "a",
                "engine": self.game.engine,
                "scenarios": [self.row],
            }

            def save(name, data):
                path = folder / name
                path.write_text(json.dumps(data))
                return hashlib.sha256(path.read_bytes()).hexdigest()

            save("arena.raw.json", report)
            save(
                "manifest.json",
                {
                    "status": "complete",
                    "runner_returncode": 0,
                    "missing_scenarios": [],
                    "fault_scenarios": [],
                    "snapshot_revision": {"rev_id": "a"},
                    "report_sha256": save("arena.json", report),
                    "catalog_sha256": save("catalog.json", {"scenarios": [self.spec]}),
                },
            )
            stats = Counter()
            (sample,) = history(root, stats)
            self.assertEqual(
                (sample["run"], sample["arm"], sample["revision"]),
                ("test", "baseline", "a"),
            )
            overlap = report | {"scenarios": [self.row, self.row | {"id": "duplicate"}]}
            with patch(
                "fight_history.report",
                return_value=(overlap, {"fight": self.spec, "duplicate": self.spec}),
            ):
                self.assertEqual(list(history(root, stats)), [])
                self.assertEqual(stats["overlap"], 2)
            (replays / "arena_dummy_Terran_vs_Zerg_b1.SC2Replay").touch()
            self.assertEqual(list(history(root, stats)), [])
            self.assertEqual(stats["ambiguous"], 1)
            save("catalog.json", {})
            with patch("sys.stderr"):
                self.assertEqual(list(history(root, stats)), [])
            self.assertEqual(stats["reports rejected"], 1)
