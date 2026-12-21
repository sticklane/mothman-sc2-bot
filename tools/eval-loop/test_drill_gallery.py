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

    def test_views_keep_original_key_and_cover_each_position_once(self):
        for n in range(6):
            fronts = [
                {"xy": [i, 40], "first": i, "last": 90, "result": "win"}
                for i in range(n)
            ]
            if n:
                fronts[-1]["result"] = "loss"
            row = {"key": "f" * 24, "fronts": fronts}
            extra = list(gallery.additional_views(row))
            self.assertEqual(len(extra), max(0, n - 1))
            self.assertEqual([v["view"] for v in extra], list(range(n - 1)))
            self.assertEqual(
                [v["key"] for v in extra],
                [row["key"] + "-" + str(i) for i in range(1, n)],
            )
            self.assertNotIn("view", row)
            self.assertEqual(row["key"], "f" * 24)

    def test_upgrade_and_resume_require_contiguous_full_rate_media(self):
        row = {"start": 0, "end": 696}
        done = self.root / "fight.json"
        done.with_suffix(".jpg").write_bytes(b"poster")
        done.with_suffix(".webp").write_bytes(b"clip")
        valid = {"first": 24, "last": 695, "frames": 672, "step": 1, "bytes": 4}
        for edit in (
            {"step": 7, "frames": 96, "last": 689},
            {"first": 25},
            {"frames": 671},
            {"last": 690, "frames": 667},
            {"bytes": 5},
        ):
            gallery.save(done, valid | edit)
            self.assertFalse(gallery.full_rate(done, row))
        gallery.save(done, valid)
        self.assertTrue(gallery.full_rate(done, row))
        gallery.save(done, valid | {"site": 1})
        self.assertTrue(gallery.full_rate(done, row | {"view": 1}))
        self.assertFalse(gallery.full_rate(done, row | {"view": 0}))

    def test_long_clip_keeps_native_clock_and_focus(self):
        import sys
        from types import SimpleNamespace
        from unittest.mock import patch

        media = self.root / "media"
        media.mkdir()
        row = {
            "key": "fight",
            "name": "sample",
            "replay": str(self.replay),
            "sha": gallery.digest(self.replay),
            "start": 216,
            "end": 2456,
            "map": "Test.SC2Map",
            "center": [12, 16],
            "fronts": [],
        }
        calls = []

        def record(**kw):
            calls.append(kw)
            raise RuntimeError("stop before graphics")

        with (
            patch.dict(
                sys.modules,
                {"sc2_3d_renderer": SimpleNamespace(render_replay_clip_sync=record)},
            ),
            patch("builtins.print"),
        ):
            gallery.render_one(self.root, row)
            row["fronts"] = [
                {"xy": [i, 40], "first": i, "last": 90, "result": "win"}
                for i in range(5)
            ]
            for view in [row, *gallery.additional_views(row)]:
                gallery.render_one(self.root, view)
        call, *angles = calls
        self.assertEqual([a["focus_hint"] for a in angles], [(i, 40) for i in range(5)])
        self.assertEqual(len({a["out_webp"] for a in angles}), 5)
        for a in angles:
            for field in ("fps", "num_frames", "step", "replay_path", "start_loop"):
                self.assertEqual(a[field], call[field])
        self.assertEqual(
            (call["step"], call["fps"], call["num_frames"]), (1, 22.4, 2240)
        )
        self.assertEqual(call["focus_hint"], (12, 16))
        w, h = call["webp_size"]
        self.assertLess(w, 640)
        self.assertEqual(w * 3, h * 4)
        self.assertFalse((media / "fight.json").exists())
