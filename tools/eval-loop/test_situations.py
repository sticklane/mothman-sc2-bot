import tempfile
import unittest
import zipfile
from pathlib import Path
from unittest.mock import patch

from play_library import import_packs
from play_review import encode, separate_warp_ins
from replay_archive import connect, inventory, load, migrate_warp_ins
from situations import describe, encounters, grade, index_pro


class SituationTests(unittest.TestCase):
    def setUp(self):
        self.game = {
            "end": 9000,
            "buildings": [
                [0, 1, "Nexus", 20, 20, 0, None, 1],
                [900, 1, "Nexus", 50, 20, 1700, None, 2],
            ],
            "positions": [
                [2400, 2, "Zergling", 20, 21, 3],
                [2401, 2, "Zergling", 50, 20, 4],
            ],
            "kills": [
                [2500, 1, "Probe", 20, 20, "Zergling", False],
                [2510, 2, "Zergling", 50, 20, "Zealot", False],
            ],
        }
        self.scenes = describe(self.game, encounters(self.game), 1)

    def test_warp_ins_are_not_buildings_and_cache_repair_is_repeatable(self):
        self.game["buildings"].extend(
            [
                [100, 1, "Adept", 20, 22, 180, 900, 10],
                [102, 1, "Zealot", 21, 21, None, 110, 11],
            ]
        )
        self.game["born"] = [[300, 1, "Probe", 19, 22, 44]]
        self.game["kills"].append([900, 1, "Adept", 34, 21, "Zergling", True])
        with tempfile.TemporaryDirectory() as folder:
            out = Path(folder)
            db = connect(out)
            db.execute("insert into games values('key', 'ready', '', 1)")
            (out / "key.js").write_text(f'storeGame("key",{encode(self.game)})')
            migrate_warp_ins(db, out)
            migrated = load(out, "key")
            db.close()
        self.assertTrue(separate_warp_ins(self.game))
        self.assertFalse(separate_warp_ins(self.game))
        self.assertEqual(migrated, self.game)
        self.assertEqual([b[2] for b in migrated["buildings"]], ["Nexus", "Nexus"])
        self.assertEqual([b[0] for b in migrated["born"]], [180, 300])
        self.assertFalse(migrated["kills"][-1][-1])

    def test_parallel(self):
        self.assertEqual(
            [(a["area"], a["w"], a["took"]) for a in self.scenes],
            [("Home main", 1, 0), ("Home expansion", 0, 1)],
        )
        self.assertEqual(len(describe(self.game, encounters(self.game), 2)), 2)

    def test_matched(self):
        a, b = self.scenes
        records = [
            ({"key": str(k), "side": 1, "match": "PvZ"}, [b, b]) for k in range(3)
        ]
        ix = index_pro(records)
        grade(ix, "PvZ", a)
        self.assertEqual(a["gap"], 1)
        self.assertEqual(len(a["peers"]), 3)
        for change in [
            {"complete": False},
            {"threat": "Reaper"},
            {"area": "Away main"},
            {"t": 8500},
        ]:
            row = dict(describe(self.game, encounters(self.game), 1)[0], **change)
            grade(ix, "PvZ", row)
            self.assertNotIn("gap", row)
        grade(ix, "PvZ", b, "0")
        self.assertEqual(len(b["peers"]), 2)
        self.assertNotIn("median", b)

    def test_inventory_changes(self):
        with tempfile.TemporaryDirectory() as d:
            p = Path(d)
            db = connect(p)
            for name in ["a.SC2Replay", "b.sc2replay"]:
                (p / name).write_bytes(b"one")
            self.assertEqual(len(inventory(db, [p])), 1)
            (p / "a.SC2Replay").write_bytes(b"another")
            self.assertEqual(len(inventory(db, [p])), 2)
            db.close()

    def test_pack(self):
        with tempfile.TemporaryDirectory() as d:
            folder = Path(d)
            with zipfile.ZipFile(folder / "tournament.zip", "w") as archive:
                archive.writestr("../../outside.SC2Replay", b"example")
                archive.writestr("copy.sc2replay", b"example")
                archive.writestr("ignore.sh", b"ignore")
            with patch(
                "play_library.parse",
                return_value={"speed": 4, "bases": {"1": [], "2": []}, "build": 75689},
            ):
                import_packs(folder)
            entries = list(folder.rglob("*.SC2Replay"))
            self.assertEqual(len(entries), 1)
            self.assertEqual(entries[0].parent, folder / "tournament")
            self.assertFalse(list(folder.rglob("*.sh")))
