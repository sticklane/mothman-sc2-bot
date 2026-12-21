from collections import Counter
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest import TestCase

import drill_gallery as gallery


class GalleryTests(TestCase):
    def setUp(self):
        folder = TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.row = {
            "id": "archon",
            "race": "Protoss",
            "enemy_race": "Zerg",
            "start_loop": 80,
            "end_loop": 280,
            "winner": "Mothman",
        }
        self.replay = self.root / "arena_dummy_Protoss_vs_Zerg_b0.SC2Replay"
        self.replay.write_bytes(b"example")

    def test_unambiguous_matchup_and_clock(self):
        key = ("Protoss", "Zerg", 280)
        games = {key: [self.replay]}
        counts = Counter([key])

        def match():
            return gallery.recording(self.row, self.root, games, counts)

        self.assertEqual(match(), self.replay)
        counts[key] += 1
        self.assertIsNone(match())
        counts[key] -= 1
        games[key].append(self.root / "other.SC2Replay")
        self.assertIsNone(match())
        self.row.update(
            fight_replay=self.replay.name,
            fight_replay_sha256=gallery.digest(self.replay),
        )
        self.assertEqual(match(), self.replay)
        self.replay.write_bytes(b"changed")
        self.assertIsNone(match())
        games[key].pop()
        self.assertIsNone(
            match(), "A unique clock match cannot override a stale digest"
        )

    def test_map_specific_batch_and_standalone_map(self):
        f = Path("arena_dummy_PersephoneAIE_v4_Terran_vs_Zerg_b0.SC2Replay")
        default = "AcropolisAIE.SC2Map"
        self.assertEqual(gallery.map_name(f, default), "PersephoneAIE_v4.SC2Map")
        self.assertEqual(gallery.map_name(self.replay, default), default)
        (self.root / "TorchesAIE_v4.SC2Map").touch()
        self.assertEqual(
            gallery.recorded_map("Torches AIE", default, self.root),
            "TorchesAIE_v4.SC2Map",
        )
        (self.root / "TorchesAIE_v3.SC2Map").touch()
        self.assertEqual(
            gallery.recorded_map("Torches AIE", default, self.root), default
        )

    def test_notes_survive_reopen_without_attaching_to_another_run(self):
        def describe():
            return gallery.describe(
                self.root / "arena.json",
                {"map": "Test.SC2Map"},
                self.row,
                self.replay,
                set(),
            )

        row = describe()
        key = row["key"]
        rows = {key: row}
        request = {"clip": key, "loop": 156, "text": "  Keep the line together  "}
        gallery.add_note(self.root, rows, request)
        self.replay.write_bytes(b"second attempt")
        self.assertNotEqual(describe()["key"], key)
        self.row["end_loop"] += 4
        self.assertNotEqual(describe()["key"], key)
        for edit in (
            {"loop": 79},
            {"loop": 281},
            {"loop": True},
            {"text": "  "},
            {"text": "x" * 4001},
            {"clip": "unknown"},
        ):
            with self.assertRaises((ValueError, KeyError)):
                gallery.add_note(self.root, rows, request | edit)
        (note,) = gallery.notes(self.root)
        self.assertEqual(
            (note["clip"], note["loop"], note["body"]),
            (key, 156, "Keep the line together"),
        )

    def test_focus_active_fight_before_uncontested_loss(self):
        self.assertIsNone(gallery.focus({"fronts": []}))
        fights = [
            {"first": None, "last": None, "result": "loss"},
            {"first": 32, "last": 400, "result": "win"},
            {"first": 20, "last": 140, "result": "loss"},
        ]
        self.assertEqual(gallery.focus({"fronts": fights}), 2)
